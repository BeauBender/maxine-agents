#!/bin/bash
# tests/check-branch-push.sh -- selftest for plugins/maxine-agents/scripts/branch-push.sh
# and plugins/maxine-agents/hooks/ensure-branch-push.sh (LOOP116).
#
# Hermetic: scratch bare remotes, a `git` shim on PATH that counts (and can hang
# or fail) push calls, no network. The clock, the interval and the idle limit
# are numbers handed in through env seams. The whole selftest bounds itself
# (540 s). It ends only processes it started, by pid -- never by name.
# Each guard (protected-branch skip, the lease, the own-sha rule, no adoption,
# the push-remote check, the worktree cwd, the per-pass config re-read, the
# timeout, the single loop) has a mutation probe: a scratch COPY of the script
# with that one guard removed, and a case that goes red on the copy.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
BP_REAL="$plugin_root/scripts/branch-push.sh"
HOOK="$plugin_root/hooks/ensure-branch-push.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-branch-push-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
export GIT_CEILING_DIRECTORIES="$tmp"

PIDS_TO_END=""
WD_PID=""
cleanup() {
    local p
    for p in $PIDS_TO_END; do { kill "$p"; wait "$p"; } 2>/dev/null; done
    [ -n "$WD_PID" ] && { kill "$WD_PID"; wait "$WD_PID"; } 2>/dev/null
    rm -rf "${tmp:?}"
}
trap cleanup EXIT

# whole-selftest bound: a watcher that ends this shell at 540 s (1 s sleeps, so
# it leaves nothing behind once this shell is gone)
self=$$
bash -c 'i=0; while [ $i -lt 540 ]; do sleep 1; i=$((i+1)); kill -0 '"$self"' 2>/dev/null || exit 0; done; echo "FAIL - selftest exceeded 540s" >&2; kill -TERM '"$self"'' </dev/null >/dev/null 2>&1 &
WD_PID=$!

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check() { if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (expected [$2], got [$3])" 1; fi; }
check_contains() { case "$3" in *"$2"*) report "$1" 0 ;; *) report "$1 (expected [$2] in [$3])" 1 ;; esac; }
check_empty() { if [ -z "$2" ]; then report "$1" 0; else report "$1 (expected empty, got [$2])" 1; fi; }

# wait_until <seconds> <cmd...> -- poll every 0.1 s; rc 0 as soon as cmd succeeds
wait_until() {
    local max=$(( $1 * 10 )) i=0
    shift
    while [ $i -lt $max ]; do
        "$@" && return 0
        sleep 0.1; i=$((i + 1))
    done
    return 1
}
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }

# --- git shim -----------------------------------------------------------------
REAL_GIT=$(command -v git)
SHIM="$tmp/shim"
mkdir -p "$SHIM" "$tmp/shimstate"
cat >"$SHIM/git" <<'EOF'
#!/bin/bash
case " $* " in
    *" push "*)
        echo "$*" >>"$SHIM_STATE/pushes"
        echo "tp=${GIT_TERMINAL_PROMPT:-} gcm=${GCM_INTERACTIVE:-} askpass=${SSH_ASKPASS_REQUIRE:-}" >>"$SHIM_STATE/pushenv"
        mode=$(cat "$SHIM_STATE/mode" 2>/dev/null || echo normal)
        case "$mode" in
            hang)
                sleep 300 &
                echo $! >"$SHIM_STATE/hang.child"
                echo $$ >"$SHIM_STATE/hang.self"
                wait
                exit 1
                ;;
            fail)
                echo "fatal: Authentication failed for 'origin'" >&2
                exit 128
                ;;
            netfail)
                echo "fatal: unable to access 'https://example.invalid/x.git/': Could not resolve host: example.invalid" >&2
                exit 128
                ;;
        esac
        ;;
esac
case " $* " in
    *" ls-remote "*)
        if [ "$(cat "$SHIM_STATE/mode" 2>/dev/null)" = hangls ]; then
            sleep 300 &
            echo $! >"$SHIM_STATE/hang.child"
            echo $$ >"$SHIM_STATE/hang.self"
            wait
            exit 1
        fi
        ;;
esac
exec "$SHIM_REAL_GIT" "$@"
EOF
chmod +x "$SHIM/git"
export SHIM_STATE="$tmp/shimstate" SHIM_REAL_GIT="$REAL_GIT"
echo normal >"$SHIM_STATE/mode"
export PATH="$SHIM:$PATH"
pushes() { wc -l <"$SHIM_STATE/pushes" 2>/dev/null | tr -d ' ' || echo 0; }
: >"$SHIM_STATE/pushes"
set_mode() { echo "$1" >"$SHIM_STATE/mode"; }

# --- fixtures -------------------------------------------------------------------
seq=0
mkrepo() { # name -> REPO, REMOTE
    local d="$tmp/$1"
    mkdir -p "$d"
    git init -q --bare "$d/remote.git"
    git init -q "$d/repo"
    (
        cd "$d/repo" || exit 1
        git commit -q --allow-empty -m init
        git remote add origin "$d/remote.git"
        git push -q origin main
        git remote set-head origin main >/dev/null
        mkdir .claude
        echo '{}' >.claude/maxine-agents.json
        echo '.claude/' >>.git/info/exclude
    )
    REPO="$d/repo"; REMOTE="$d/remote.git"
    # the first tick of a clone only records baselines (S8): take it now, so the
    # branches a case creates afterwards are "created after the baseline"
    [ -n "${NO_BASELINE:-}" ] || ( cd "$REPO" && "$BP_REAL" tick </dev/null >/dev/null 2>&1 )
}
commit_in() { # dir msg
    seq=$((seq + 1))
    echo "$seq $2" >"$1/f$seq.txt"
    git -C "$1" add "f$seq.txt"
    git -C "$1" commit -q -m "$2"
}
commit_dated() { # dir msg days-ago
    seq=$((seq + 1))
    echo "$seq $2" >"$1/f$seq.txt"
    git -C "$1" add "f$seq.txt"
    local ts=$(( $(date +%s) - $3 * 86400 ))
    GIT_COMMITTER_DATE="$ts +0000" GIT_AUTHOR_DATE="$ts +0000" git -C "$1" commit -q -m "$2"
}
wt() { # dir branch  (new worktree on a new branch with one commit)
    git -C "$REPO" worktree add -q "$1" -b "$2" main 2>/dev/null
    commit_in "$1" "work on $2"
}
tip() { git -C "$1" rev-parse HEAD; }
rsha() { git --git-dir="$REMOTE" rev-parse -q --verify "refs/heads/$1" 2>/dev/null; }
bp() { ( cd "$REPO" && "${BP:-$BP_REAL}" "$@" ); }
# shellcheck disable=SC2010 # the state directory holds only names this script writes
statefile_count() { ls "$REPO/.git/maxine-agents/branch-push/" 2>/dev/null | grep -c "^b\.$1\." ; }
other_clone() { # name -> dir of a second clone of REMOTE
    git clone -q "$REMOTE" "$tmp/$1" 2>/dev/null
    git -C "$tmp/$1" config user.email o@example.invalid; git -C "$tmp/$1" config user.name other
}
stop_pid() { # pid -- end a process this test started, then wait (bounded) until gone
    [ -n "$1" ] && { kill "$1"; wait "$1"; } 2>/dev/null
    wait_until 8 dead "$1"
}
loop_pid() { head -1 "$REPO/.git/maxine-agents/branch-push/loop.pid" 2>/dev/null; }
is_loop_cmd() { case "$(ps -p "$1" -o command= 2>/dev/null)" in *"branch-push.sh loop"*) return 0 ;; *) return 1 ;; esac; }

export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 MAXINE_AGENTS_BRANCHPUSH_TIMEOUTSECONDS=60
unset MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES BRANCH_PUSH_NOW BRANCH_PUSH_IDLE_EXIT_SECONDS BRANCH_PUSH_GCD

# the shipped defaults stay put; only this check exports the short overrides
grep -q 'branchPush.timeoutSeconds 60 3600' "$BP_REAL"; report "default branchPush.timeoutSeconds is still 60" $?
grep -q 'branchPush.hookTimeoutSeconds 900 86400' "$BP_REAL"; report "default branchPush.hookTimeoutSeconds is still 900" $?
[ -x "$BP_REAL" ] && report "branch-push.sh exists and is executable" 0 || report "branch-push.sh exists and is executable" 1
[ -x "$HOOK" ] && report "ensure-branch-push.sh exists and is executable" 0 || report "ensure-branch-push.sh exists and is executable" 1
bash -n "$BP_REAL" && bash -n "$HOOK"; report "both scripts pass bash -n" "$?"

# ===== 1. a new branch with one commit is pushed by one tick, record written =====
mkrepo main-repo
MAINREPO="$REPO"; MAINREMOTE="$REMOTE"
wt "$tmp/wt-a" feat1
bp tick; rc=$?
check "1 tick exits 0" 0 "$rc"
check "1 new branch is on the remote after one tick" "$(tip "$tmp/wt-a")" "$(rsha feat1)"
check "1 its record is written" 1 "$(statefile_count feat1)"

# ===== 2. nothing new -> no push call =====
before=$(pushes); bp tick
check "2 a second tick with nothing new makes no push call" "$before" "$(pushes)"

# ===== 3. new commit pushed; amended tip pushed with the lease =====
commit_in "$tmp/wt-a" "second"
bp tick
check "3 a new commit is pushed" "$(tip "$tmp/wt-a")" "$(rsha feat1)"
old=$(tip "$tmp/wt-a")
git -C "$tmp/wt-a" commit -q --amend -m "second, amended"
bp tick
check "3 an amended tip replaces the old one on the remote" "$(tip "$tmp/wt-a")" "$(rsha feat1)"
lastpush=$(tail -1 "$SHIM_STATE/pushes")
check_contains "3 the amended push carries the lease on the recorded sha" "--force-with-lease=refs/heads/feat1:$old" "$lastpush"
case "$(cat "$SHIM_STATE/pushes")" in *" --force "*|*" -f "*) report "3 no bare force was ever used" 1 ;; *) report "3 no bare force was ever used" 0 ;; esac
check_contains "3 (S1) the replaced tip is logged: replaced <old> with <new>" "replaced $old with $(tip "$tmp/wt-a")" "$(cat "$REPO/.git/maxine-agents/branch-push/log")"

# ===== 4. remote moved by someone else -> not overwritten, diverged, sticky =====
other_clone other4
git -C "$tmp/other4" checkout -q -b tmp4 origin/feat1
commit_in "$tmp/other4" "theirs"
git -C "$tmp/other4" push -q --force origin tmp4:feat1
theirs=$(rsha feat1)
commit_in "$tmp/wt-a" "mine after theirs"
bp tick
check "4 (F1d) a remote tip this clone never had is NOT overwritten" "$theirs" "$(rsha feat1)"
check_contains "4 the branch reads diverged" "state=diverged" "$(bp status)"
before=$(pushes)
bp tick
check "4 a diverged branch with an unchanged tip is skipped (no push call)" "$before" "$(pushes)"
commit_in "$tmp/wt-a" "mine again"
bp tick
check "4 (F1e) a new local commit on a diverged branch: one new attempt" "$((before + 1))" "$(pushes)"
check "4 (F1e) ... still not forced over the foreign tip" "$theirs" "$(rsha feat1)"
case "$(tail -1 "$SHIM_STATE/pushes")" in *force*) report "4 (F1e) the new attempt was a plain push" 1 ;; *) report "4 (F1e) the new attempt was a plain push" 0 ;; esac

# ===== 5. no record, the name exists on the remote with other history (never adopted) =====
other_clone other5
git -C "$tmp/other5" checkout -q -b feat5
commit_in "$tmp/other5" "their feat5"
git -C "$tmp/other5" push -q origin feat5
theirs5=$(rsha feat5)
wt "$tmp/wt-5" feat5
bp tick
check "5 an existing remote name with other history is not overwritten" "$theirs5" "$(rsha feat5)"
check_contains "5 and the branch reads not-adopted" "state=not-adopted" "$(bp status | grep 'feat5 ')"

# ===== 6. protected, default, detached, nothing ahead =====
export MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["main","prot"]'
wt "$tmp/wt-prot" prot
git -C "$REPO" worktree add -q "$tmp/wt-empty" -b feat-empty main 2>/dev/null
commit_in "$REPO" "local commit on the default branch"
git -C "$REPO" worktree add -q --detach "$tmp/wt-det" main 2>/dev/null
commit_in "$tmp/wt-det" "detached work"
bp tick
check_empty "6 a protected branch is never pushed" "$(rsha prot)"
check "6 the default branch is never pushed" "$(git --git-dir="$REMOTE" rev-parse refs/heads/main)" "$(git -C "$REPO" rev-parse HEAD~1)"
check_empty "6 a branch with nothing ahead of the default is skipped" "$(rsha feat-empty)"
if git --git-dir="$REMOTE" cat-file -e "$(tip "$tmp/wt-det")" 2>/dev/null; then report "6 a detached worktree is skipped (its commit is not on the remote)" 1; else report "6 a detached worktree is skipped (its commit is not on the remote)" 0; fi
unset MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES

# ===== 7. main checkout + a linked worktree whose path has a space =====
git -C "$REPO" checkout -q -b feat7m
git -C "$REPO" worktree add -q "$tmp/wt with space" -b feat7w main 2>/dev/null
commit_in "$tmp/wt with space" "spaced work"
bp tick
check "7 the main checkout's branch is pushed" "$(tip "$REPO")" "$(rsha feat7m)"
check "7 the linked worktree (path with a space) is pushed too" "$(tip "$tmp/wt with space")" "$(rsha feat7w)"

# ===== 8. a hanging push is cut at the timeout, children gone, next tick succeeds =====
wt "$tmp/wt-8" feat8
set_mode hang
rm -f "$SHIM_STATE/hang.child" "$SHIM_STATE/hang.self"
MAXINE_AGENTS_BRANCHPUSH_TIMEOUTSECONDS=2 bp tick; rc=$?
check "8 tick returns 0 after cutting the push" 0 "$rc"
check_empty "8 the hung push left nothing on the remote" "$(rsha feat8)"
check_contains "8 the failure is recorded with its class" "timeout" "$(bp status)"
hc=$(cat "$SHIM_STATE/hang.child" 2>/dev/null); hs=$(cat "$SHIM_STATE/hang.self" 2>/dev/null)
if [ -n "$hc" ] && [ -n "$hs" ] && wait_until 5 dead "$hc" && wait_until 5 dead "$hs"; then report "8 the cut push's shim and its child are gone (by pid)" 0; else report "8 the cut push's shim and its child are gone (by pid)" 1; fi
set_mode normal
bp tick
check_empty "8 (S3) a tick inside the back-off window does not retry the failed tip" "$(rsha feat8)"
BRANCH_PUSH_NOW=$(( $(date +%s) + 2000 )) bp tick
check "8 the next tick after the back-off succeeds" "$(tip "$tmp/wt-8")" "$(rsha feat8)"

# ===== F1: plain push first; a lease only on a tip from this branch's own reflog =====
no_force_since() { # count-before -> rc 0 when no push line after it carries a force flag
    ! tail -n +"$(( $1 + 1 ))" "$SHIM_STATE/pushes" | grep -q -e '--force' -e ' -f '
}
wt "$tmp/wt-fa" feat-fa
bp tick
commit_in "$tmp/wt-fa" "fa second"
git -C "$tmp/wt-fa" push -q origin feat-fa
before=$(pushes)
bp tick
check "F1a someone else pushed the same branch to its current local tip: the next tick records it" "$(tip "$tmp/wt-fa")" "$(rsha feat-fa)"
check "F1a ... with exactly one plain push" "$((before + 1))" "$(pushes)"
no_force_since "$before"; report "F1a ... and no force call" "$?"
check_contains "F1a ... the record reads ok" "feat-fa tip=$(printf '%.9s' "$(tip "$tmp/wt-fa")") pushed=$(printf '%.9s' "$(tip "$tmp/wt-fa")")" "$(bp status)"
before=$(pushes)
bp tick
check "F1a ... and the tick after that makes no push call" "$before" "$(pushes)"

wt "$tmp/wt-fb" feat-fb
bp tick
commit_in "$tmp/wt-fb" "fb second"
git -C "$tmp/wt-fb" push -q origin feat-fb
commit_in "$tmp/wt-fb" "fb third"
before=$(pushes)
bp tick
check "F1b the remote holds an ancestor of the local tip: the next tick fast-forwards it" "$(tip "$tmp/wt-fb")" "$(rsha feat-fb)"
no_force_since "$before"; report "F1b ... without a force call" "$?"

wt "$tmp/wt-fc" feat-fc
git -C "$tmp/wt-fc" push -q origin feat-fc
fc1=$(tip "$tmp/wt-fc")
git -C "$tmp/wt-fc" commit -q --amend -m "fc amended"
before=$(pushes)
bp tick
check "F1c (S2) a locally created branch the user pushed first: an amended tip does not replace it" "$fc1" "$(rsha feat-fc)"
no_force_since "$before"; report "F1c ... and nothing was forced" "$?"
check_contains "F1c ... it reads diverged" "state=diverged" "$(bp status | grep 'feat-fc ')"

other_clone otherff
git -C "$tmp/otherff" checkout -q -b feat-ff
commit_in "$tmp/otherff" "their feat-ff"
git -C "$tmp/otherff" push -q origin feat-ff
theirsff=$(rsha feat-ff)
wt "$tmp/wt-ff" feat-ff
set_mode hangls
rm -f "$SHIM_STATE/hang.child" "$SHIM_STATE/hang.self"
MAXINE_AGENTS_BRANCHPUSH_TIMEOUTSECONDS=2 bp tick; rc=$?
check "F1f a hanging ls-remote: tick returns 0" 0 "$rc"
check "F1f ... the foreign tip is untouched" "$theirsff" "$(rsha feat-ff)"
check_contains "F1f ... the failure is recorded with class timeout" "feat-ff" "$(bp status | grep 'timeout')"
hc=$(cat "$SHIM_STATE/hang.child" 2>/dev/null); hs=$(cat "$SHIM_STATE/hang.self" 2>/dev/null)
if [ -n "$hc" ] && [ -n "$hs" ] && wait_until 5 dead "$hc" && wait_until 5 dead "$hs"; then report "F1f ... and the hung ls-remote and its child are gone (by pid)" 0; else report "F1f ... and the hung ls-remote and its child are gone (by pid)" 1; fi
set_mode normal

# ===== F2: default-branch resolution =====
mkrepo f2a
git -C "$REPO" remote set-head origin -d >/dev/null 2>&1
wt "$tmp/f2a/wt" feat-f2a
bp tick
check "F2a no refs/remotes/origin/HEAD, protected name exists on the remote: the feature branch is pushed" "$(tip "$tmp/f2a/wt")" "$(rsha feat-f2a)"
mkrepo f2b
git -C "$REPO" remote set-head origin -d >/dev/null 2>&1
wt "$tmp/f2b/wt" feat-f2b
out=$(MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["nothing"]' bp check); rc=$?
check "F2b no HEAD and no protected name on the remote: check exits 1" 1 "$rc"
check_contains "F2b ... with one line and the set-head hint" "git remote set-head origin -a" "$out"
check "F2b ... exactly one line" 1 "$(printf '%s\n' "$out" | grep -c .)"
MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["nothing"]' bp tick
check_empty "F2b ... and nothing is pushed" "$(rsha feat-f2b)"
mkrepo f2c
git -C "$REPO" remote remove origin
wt "$tmp/f2c/wt" feat-f2c 2>/dev/null
out=$(bp check); rc=$?
check "F2c no such remote: check stays silent (exit 0)" 0 "$rc"
check_empty "F2c ... and prints nothing" "$out"

# ===== F3: old, never-pushed branches are ignored =====
mkrepo f3
git -C "$REPO" worktree add -q "$tmp/f3/wt-old" -b feat-old main 2>/dev/null
commit_dated "$tmp/f3/wt-old" "ancient work" 10
bp tick
check_empty "F3a an old never-pushed branch is not pushed" "$(rsha feat-old)"
out=$(bp check); rc=$?
check "F3a ... and not reported by check (exit 0)" 0 "$rc"
check_empty "F3a ... nothing printed" "$out"
check_contains "F3a ... status lists it as ignored: old tip" "feat-old" "$(bp status | grep 'ignored: old tip')"
commit_in "$tmp/f3/wt-old" "fresh commit"
bp tick
check "F3b the same branch after a fresh commit is pushed" "$(tip "$tmp/f3/wt-old")" "$(rsha feat-old)"
commit_dated "$tmp/f3/wt-old" "old-dated follow-up" 5
bp tick
check "F3c an old tip on a branch that has an ok record is still handled" "$(tip "$tmp/f3/wt-old")" "$(rsha feat-old)"

# ===== F5: protected names are exact =====
mkrepo f5
export MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["main","rel"]'
git -C "$REPO" worktree add -q "$tmp/f5/wt-rel" -b rel main 2>/dev/null
commit_in "$tmp/f5/wt-rel" "on the protected rel"
git -C "$REPO" worktree add -q "$tmp/f5/wt-rel1" -b rel-1 main 2>/dev/null
commit_in "$tmp/f5/wt-rel1" "on rel-1"
git -C "$REPO" worktree add -q "$tmp/f5/wt-mf" -b main-fix main 2>/dev/null
commit_in "$tmp/f5/wt-mf" "on main-fix"
bp tick
check_empty "F5 the protected name 'rel' is never pushed" "$(rsha rel)"
check "F5 'rel-1' (the protected name is only a prefix) is pushed" "$(tip "$tmp/f5/wt-rel1")" "$(rsha rel-1)"
check "F5 'main-fix' (the protected name is only a prefix) is pushed" "$(tip "$tmp/f5/wt-mf")" "$(rsha main-fix)"
unset MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"

# ===== 9. off switches =====
wt "$tmp/wt-9" feat9
before=$(pushes)
MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=0 bp tick
check_empty "9 interval 0: tick pushes nothing" "$(rsha feat9)"
check "9 interval 0: no push call" "$before" "$(pushes)"
rm -f "$REPO/.git/maxine-agents/branch-push/loop.pid"
MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=0 bp ensure
[ -f "$REPO/.git/maxine-agents/branch-push/loop.pid" ] && report "9 interval 0: ensure starts no loop" 1 || report "9 interval 0: ensure starts no loop" 0
out=$( (cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=0 "$HOOK" full) 2>&1); rc=$?
check "9 interval 0: the hook exits 0" 0 "$rc"
check_empty "9 interval 0: the hook prints nothing" "$out"
[ -f "$REPO/.git/maxine-agents/branch-push/loop.pid" ] && report "9 interval 0: the hook starts no loop" 1 || report "9 interval 0: the hook starts no loop" 0
NO_BASELINE=1 mkrepo off-repo
echo '{"enabled": false}' >"$REPO/.claude/maxine-agents.json"
out=$( (cd "$REPO" && "$HOOK" full) 2>&1); rc=$?
check "9 loop disabled for the repo: the hook exits 0" 0 "$rc"
check_empty "9 loop disabled for the repo: the hook prints nothing" "$out"
[ -d "$REPO/.git/maxine-agents" ] && report "9 loop disabled for the repo: nothing created" 1 || report "9 loop disabled for the repo: nothing created" 0
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"
bp tick
check "9 (interval restored) the pending branch is pushed" "$(tip "$tmp/wt-9")" "$(rsha feat9)"

# ===== 10. ensure: one loop, stale records replaced =====
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=60
bp ensure
p1=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $p1"
if [ -n "$p1" ] && alive "$p1" && is_loop_cmd "$p1"; then report "10 ensure starts a loop whose command line is the script's loop" 0; else report "10 ensure starts a loop whose command line is the script's loop (pid [$p1])" 1; fi
bp ensure
check "10 a second ensure starts none" "$p1" "$(loop_pid)"
stop_pid "$p1"
( : ) & deadpid=$!; wait "$deadpid" 2>/dev/null
echo "$deadpid" >"$REPO/.git/maxine-agents/branch-push/loop.pid"
bp ensure
p2=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $p2"
if [ "$p2" != "$deadpid" ] && [ -n "$p2" ] && alive "$p2" && is_loop_cmd "$p2"; then report "10 a record naming a dead pid is replaced by a real loop" 0; else report "10 a record naming a dead pid is replaced by a real loop (pid [$p2])" 1; fi
stop_pid "$p2"
# shellcheck disable=SC2217 # the background sleep is detached from the check's stdin
sleep 300 </dev/null >/dev/null 2>&1 & notloop=$!
PIDS_TO_END="$PIDS_TO_END $notloop"
echo "$notloop" >"$REPO/.git/maxine-agents/branch-push/loop.pid"
bp ensure
p3=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $p3"
if [ "$p3" != "$notloop" ] && [ -n "$p3" ] && alive "$p3" && is_loop_cmd "$p3"; then report "10 a record naming a live pid that is not the loop is replaced" 0; else report "10 a record naming a live pid that is not the loop is replaced (pid [$p3])" 1; fi
alive "$notloop" && report "10 the unrelated live process was left alone" 0 || report "10 the unrelated live process was left alone" 1
stop_pid "$notloop"
stop_pid "$p3"

# ===== 11. the loop pushes with no tick call and exits when idle =====
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=1 BRANCH_PUSH_IDLE_EXIT_SECONDS=6
rm -f "$REPO/.git/maxine-agents/branch-push/loop.pid"
bp ensure
p4=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $p4"
commit_in "$tmp/wt-8" "made after ensure"
newtip=$(tip "$tmp/wt-8")
remote_has() { [ "$(rsha feat8)" = "$newtip" ]; }
if wait_until 30 remote_has; then report "11 a commit made after ensure reaches the remote with no tick call" 0; else report "11 a commit made after ensure reaches the remote with no tick call" 1; fi
if wait_until 40 dead "$p4"; then report "11 the loop exits after the idle limit" 0; else report "11 the loop exits after the idle limit" 1; stop_pid "$p4"; fi
[ -f "$REPO/.git/maxine-agents/branch-push/loop.pid" ] && report "11 and removes its record" 1 || report "11 and removes its record" 0
unset BRANCH_PUSH_IDLE_EXIT_SECONDS
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300

# ===== 12. nothing dirty in any worktree =====
dirty=""
for d in "$REPO" "$tmp/wt-a" "$tmp/wt-5" "$tmp/wt-prot" "$tmp/wt-det" "$tmp/wt-empty" "$tmp/wt with space" "$tmp/wt-8" "$tmp/wt-9"; do
    s=$(git -C "$d" status --porcelain 2>/dev/null)
    [ -n "$s" ] && dirty="$dirty [$d: $s]"
done
check_empty "12 git status --porcelain is empty in every worktree" "$dirty"

# ===== 13. check =====
mkrepo check-repo
wt "$tmp/wt-13" feat13
out=$(bp check); rc=$?
# no tick yet, commit is fresh (under twice the interval)
check "13 a fresh unpushed commit is not stale: exit 0" 0 "$rc"
check_empty "13 and says nothing" "$out"
set_mode fail
bp tick
set_mode normal
out=$(bp check); rc=$?
check "13 a failed push inside twice the interval is silent (exit 0)" 0 "$rc"
check_empty "13 and prints nothing" "$out"
real_now=$(date +%s)
out=$(BRANCH_PUSH_NOW=$((real_now + 700)) bp check); rc=$?
check "13 failed for more than twice the interval: exit 1" 1 "$rc"
check "13 exactly one line" 1 "$(printf '%s\n' "$out" | grep -c .)"
check_contains "13 the line names the branch and the failure class" "feat13" "$out"
check_contains "13 and the class" "auth" "$out"
BRANCH_PUSH_NOW=$((real_now + 700)) bp tick
out=$(BRANCH_PUSH_NOW=$((real_now + 700)) bp check); rc=$?
check "13 after the push succeeds check is silent again: exit 0" 0 "$rc"
check_empty "13 and prints nothing" "$out"
out=$(cd "$REPO" && chmod 000 .git/maxine-agents/branch-push 2>/dev/null; "$BP_REAL" check 2>&1); rc=$?
chmod 755 "$REPO/.git/maxine-agents/branch-push" 2>/dev/null
if [ "$(id -u)" != "0" ]; then check "13 an unwritable state dir is reported by check (exit 1)" 1 "$rc"; fi
# no remote at all: nothing to do, check silent
mkrepo noremote-repo
git -C "$REPO" remote remove origin
wt "$tmp/wt-nr" feat-nr 2>/dev/null
out=$(bp check); rc=$?
check "13 no such remote: check silent, exit 0" 0 "$rc"
check_empty "13 and prints nothing" "$out"
check_contains "13 status says why" "no remote named" "$(bp status)"
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"

# ===== 14. the hook =====
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=60
rm -f "$REPO/.git/maxine-agents/branch-push/loop.pid"
bounded() { perl -e 'alarm 10; exec @ARGV' "$@"; }
out=$( (cd "$REPO" && bounded "$HOOK" full) 2>&1); rc=$?
check "14 SessionStart: the hook returns (does not hang on the loop's streams), exit 0" 0 "$rc"
check_empty "14 and prints nothing on either stream" "$out"
hp=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $hp"
if [ -n "$hp" ] && alive "$hp" && is_loop_cmd "$hp"; then report "14 the loop the hook started is still alive after the hook returned" 0; else report "14 the loop the hook started is still alive after the hook returned (pid [$hp])" 1; fi
out=$( (cd "$REPO" && bounded "$HOOK") 2>&1); rc=$?
check "14 PostToolUse with the loop alive: exit 0" 0 "$rc"
check_empty "14 and prints nothing" "$out"
check "14 and the same loop is still the only one" "$hp" "$(loop_pid)"
# fast path: with the loop alive the hook never starts the script (stub plugin tree)
stub="$tmp/stubplug"
mkdir -p "$stub/hooks" "$stub/lib" "$stub/scripts"
cp "$plugin_root/hooks/ensure-branch-push.sh" "$stub/hooks/"
cp "$plugin_root"/lib/*.sh "$plugin_root"/lib/*.awk "$stub/lib/" 2>/dev/null
printf '#!/bin/bash\necho "$*" >>"%s/stub.calls"\n' "$tmp" >"$stub/scripts/branch-push.sh"
chmod +x "$stub/scripts/branch-push.sh"
: >"$tmp/stub.calls"
(cd "$REPO" && "$stub/hooks/ensure-branch-push.sh") >/dev/null 2>&1
check_empty "14 PostToolUse with a live loop pid: the script is not started" "$(cat "$tmp/stub.calls")"
(cd "$REPO" && "$stub/hooks/ensure-branch-push.sh" full) >/dev/null 2>&1
check "14 'full' (SessionStart/SubagentStart) always calls the full ensure" "ensure" "$(cat "$tmp/stub.calls")"
: >"$tmp/stub.calls"
stop_pid "$hp"
(cd "$REPO" && "$stub/hooks/ensure-branch-push.sh") >/dev/null 2>&1
check "14 PostToolUse with no live loop: ensure is called" "ensure" "$(cat "$tmp/stub.calls")"
# F4: the fast path runs one process (git) -- cat/sed/jq/python/perl/dirname never
procshim="$tmp/procshim"; procs="$tmp/procs.log"
mkdir -p "$procshim"; : >"$procs"
for tool in cat sed jq python python3 perl dirname grep awk tr head ps; do
    real=$(command -v "$tool" 2>/dev/null) || continue
    printf '#!/bin/bash\necho "%s" >>"%s"\nexec "%s" "$@"\n' "$tool" "$procs" "$real" >"$procshim/$tool"
    chmod +x "$procshim/$tool"
done
# shellcheck disable=SC2217 # the background sleep is detached from the check's stdin
sleep 300 </dev/null >/dev/null 2>&1 & fastpid=$!
PIDS_TO_END="$PIDS_TO_END $fastpid"
mkdir -p "$REPO/.git/maxine-agents/branch-push"
echo "$fastpid" >"$REPO/.git/maxine-agents/branch-push/loop.pid"
(cd "$REPO" && PATH="$procshim:$PATH" "$HOOK") >/dev/null 2>&1
check_empty "14 (F4) fast path with a live pid: no cat/sed/jq/python/perl/dirname/grep/awk/tr/head/ps ran" "$(cat "$procs")"
(cd "$REPO" && PATH="$procshim:$PATH" "$HOOK" full) >/dev/null 2>&1
if [ -s "$procs" ]; then report "14 (F4) non-vacuous: the 'full' path does run helper processes" 0; else report "14 (F4) non-vacuous: the 'full' path does run helper processes" 1; fi
stop_pid "$fastpid"
rm -f "$REPO/.git/maxine-agents/branch-push/loop.pid"
# script missing
rm -f "$stub/scripts/branch-push.sh"
out=$( (cd "$REPO" && "$stub/hooks/ensure-branch-push.sh" full) 2>&1); rc=$?
check "14 script missing: the hook exits 0" 0 "$rc"
check_empty "14 and prints nothing" "$out"
# a foreign repo (outside this repo's jurisdiction): nothing started
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300

# ===== 14b. review fixes (LOOP116) =====
log_of() { cat "$REPO/.git/maxine-agents/branch-push/log" 2>/dev/null; }
past() { echo $(( $(date +%s) + $1 )); }

# --- S8: first tick of a clone records baselines and pushes nothing --------------
NO_BASELINE=1 mkrepo s8
git -C "$REPO" worktree add -q "$tmp/s8/wt-old" -b s8-pre main 2>/dev/null
commit_in "$tmp/s8/wt-old" "work that predates the timer"
before=$(pushes)
bp tick
check_empty "S8 the first tick pushes nothing of what already sat in the clone" "$(rsha s8-pre)"
check "S8 ... and makes no push call" "$before" "$(pushes)"
check_contains "S8 ... status shows the baseline" "state=baseline" "$(bp status | grep 's8-pre ')"
out=$(BRANCH_PUSH_NOW=$(past 100000) bp check); rc=$?
check "S8 ... a baselined branch is not reported by check (exit 0)" 0 "$rc"
bp tick
check_empty "S8 a later tick with the tip unchanged still pushes nothing" "$(rsha s8-pre)"
commit_in "$tmp/s8/wt-old" "new commit after the timer was installed"
bp tick
check "S8 a commit made after the baseline is pushed" "$(tip "$tmp/s8/wt-old")" "$(rsha s8-pre)"
git -C "$REPO" worktree add -q "$tmp/s8/wt-new" -b s8-new main 2>/dev/null
commit_in "$tmp/s8/wt-new" "branch created after the baseline"
bp tick
check "S8 a branch created after the baseline is pushed" "$(tip "$tmp/s8/wt-new")" "$(rsha s8-new)"

# --- S1: the lease replaces only the tip this script itself pushed ----------------
mkrepo s1
wt "$tmp/s1/wt" feat-s1
bp tick
other_clone s1c
git -C "$tmp/s1c" checkout -q feat-s1
commit_in "$tmp/s1c" "collaborator work"
git -C "$tmp/s1c" push -q origin feat-s1
collab=$(git -C "$tmp/s1c" rev-parse HEAD)
git -C "$tmp/s1/wt" pull -q --ff-only origin feat-s1
git -C "$tmp/s1/wt" reset -q --hard main
commit_in "$tmp/s1/wt" "my own, after dropping the pulled commit"
bp tick
if git --git-dir="$REMOTE" merge-base --is-ancestor "$collab" refs/heads/feat-s1 2>/dev/null; then report "S1 a collaborator's commit pulled and dropped locally is still on the remote" 0; else report "S1 a collaborator's commit pulled and dropped locally is still on the remote" 1; fi
check_contains "S1 ... and the branch reads diverged" "state=diverged" "$(bp status | grep 'feat-s1 ')"
mkrepo s1b
git -C "$REPO" config core.logAllRefUpdates false
wt "$tmp/s1b/wt" feat-nolog
bp tick
nolog1=$(tip "$tmp/s1b/wt")
git -C "$tmp/s1b/wt" commit -q --amend -m "amended with the reflog off"
bp tick
check "S1 reflog off: nothing proves the branch is the one the script pushed, so no lease (safe)" "$nolog1" "$(rsha feat-nolog)"
check_contains "S1 ... and the branch reads diverged" "state=diverged" "$(bp status | grep 'feat-nolog ')"

# --- S2: effective push remote; no adoption of existing remote branches ------------
mkrepo s2
git init -q --bare "$tmp/s2/fork.git"
git -C "$REPO" remote add fork "$tmp/s2/fork.git"
wt "$tmp/s2/wt-a" s2-pushremote
git -C "$REPO" config branch.s2-pushremote.pushRemote fork
wt "$tmp/s2/wt-b" s2-upstream
git -C "$REPO" config branch.s2-upstream.remote fork
bp tick
check_empty "S2 a branch whose pushRemote is another remote is not pushed to origin" "$(rsha s2-pushremote)"
check_empty "S2 a branch whose upstream remote is another remote is not pushed to origin" "$(rsha s2-upstream)"
check_contains "S2 ... status says where it would go" "ignored: pushes to 'fork'" "$(bp status | grep 's2-pushremote ')"
git -C "$REPO" config remote.pushDefault fork
wt "$tmp/s2/wt-c" s2-default
wt "$tmp/s2/wt-d" s2-explicit
git -C "$REPO" config branch.s2-explicit.pushRemote origin
bp tick
check_empty "S2 remote.pushDefault elsewhere: the branch is not pushed to origin" "$(rsha s2-default)"
check "S2 an explicit branch.<b>.pushRemote=origin beats remote.pushDefault" "$(tip "$tmp/s2/wt-d")" "$(rsha s2-explicit)"
git -C "$REPO" config --unset remote.pushDefault
mkrepo s2b
git -C "$REPO" push -q origin main:develop
git -C "$REPO" fetch -q origin
git -C "$REPO" worktree add -q --track -b develop "$tmp/s2b/wt-dev" origin/develop 2>/dev/null
commit_in "$tmp/s2b/wt-dev" "unreviewed local commit on a tracked shared branch"
devtip=$(rsha develop)
before=$(pushes)
bp tick
check "S2 a branch that already exists on the remote and was never pushed here is not published" "$devtip" "$(rsha develop)"
check "S2 ... with no push call" "$before" "$(pushes)"
check_contains "S2 ... status names it not-adopted" "state=not-adopted" "$(bp status | grep 'develop ')"
out=$(BRANCH_PUSH_NOW=$(past 7200) bp check); rc=$?
check "NS2 ... check is not silent about a not-adopted branch ahead of the remote (exit 1)" 1 "$rc"
check_contains "NS2 ... one line naming the branch" "develop" "$out"
check_contains "NS2 ... and not-adopted" "not-adopted" "$out"
commit_in "$tmp/s2b/wt-dev" "and another one"
bp tick
check "S2 ... a new local commit does not adopt it either" "$devtip" "$(rsha develop)"

# --- B2: pushes run in the branch's worktree, so the repo's pre-push hooks run ----
# (ticked from the git dir: that is the cwd of the detached loop)
bp_gitdir() { ( cd "$REPO/.git" && "${BP:-$BP_REAL}" "$@" ); }
mkrepo b2
mkdir -p "$REPO/.githooks"
printf '#!/bin/sh\necho "cwd=$(pwd -P)" >>"%s/b2-hook-ran"\necho "secret scanner: BLOCK" >&2\nexit 1\n' "$tmp" >"$REPO/.githooks/pre-push"
chmod +x "$REPO/.githooks/pre-push"
git -C "$REPO" add .githooks
git -C "$REPO" commit -q -m "tracked hooks"
git -C "$REPO" push -q --no-verify origin main
git -C "$REPO" remote set-head origin main >/dev/null
git -C "$REPO" config core.hooksPath .githooks
rm -f "$tmp/b2-hook-ran"
wt "$tmp/b2/wt" feat-b2
bp_gitdir tick
check_contains "B2 a relative core.hooksPath pre-push hook runs under the timer, in the worktree" "cwd=$tmp/b2/wt" "$(cat "$tmp/b2-hook-ran" 2>/dev/null)"
check_empty "B2 ... and a blocking hook keeps the branch off the remote" "$(rsha feat-b2)"
check_contains "B2 (N3) a failing pre-push hook is classified hook" "fail=hook@" "$(bp status | grep 'feat-b2 ')"
case "$(tail -1 "$SHIM_STATE/pushes")" in *--no-verify*) report "B2 hooks are never bypassed by default" 1 ;; *) report "B2 hooks are never bypassed by default" 0 ;; esac
mkrepo b2b
printf '#!/bin/sh\necho "cwd=$(pwd -P) top=$(git rev-parse --show-toplevel 2>&1)" >>"%s/b2b-hook-ran"\nexit 0\n' "$tmp" >"$REPO/.git/hooks/pre-push"
chmod +x "$REPO/.git/hooks/pre-push"
wt "$tmp/b2b/wt" feat-b2b
bp_gitdir tick
check_contains "B2 an absolute-path hook in .git/hooks runs with the worktree as its cwd" "cwd=$tmp/b2b/wt top=$tmp/b2b/wt" "$(cat "$tmp/b2b-hook-ran" 2>/dev/null)"
check "B2 ... and its push goes through" "$(tip "$tmp/b2b/wt")" "$(rsha feat-b2b)"

# --- S3: failures on one tip back off, stall after three, never count as activity --
mkrepo s3
wt "$tmp/s3/wt" feat-s3
set_mode fail
bp tick
before=$(pushes)
bp tick
check "S3 a failed tip is not retried inside the back-off window" "$before" "$(pushes)"
BRANCH_PUSH_NOW=$(past 700) bp tick
check "S3 ... it is retried once the back-off has passed" "$((before + 1))" "$(pushes)"
BRANCH_PUSH_NOW=$(past 2000) bp tick
check "S3 ... the third attempt is made" "$((before + 2))" "$(pushes)"
check_contains "S3 ... and the branch is now stalled" "state=stalled" "$(bp status | grep 'feat-s3 ')"
BRANCH_PUSH_NOW=$(past 90000) bp tick
check "S3 a stalled branch with an unchanged tip is never retried" "$((before + 2))" "$(pushes)"
set_mode normal
commit_in "$tmp/s3/wt" "tip changed"
bp tick
check "S3 a changed tip is tried again (and goes through)" "$(tip "$tmp/s3/wt")" "$(rsha feat-s3)"
check_contains "S3 pushes never prompt: GIT_TERMINAL_PROMPT=0" "tp=0" "$(tail -1 "$SHIM_STATE/pushenv")"
check_contains "S3 ... GCM_INTERACTIVE=never" "gcm=never" "$(tail -1 "$SHIM_STATE/pushenv")"
check_contains "S3 ... SSH_ASKPASS_REQUIRE=never" "askpass=never" "$(tail -1 "$SHIM_STATE/pushenv")"
# a loop whose only work is a failing push idles out
mkrepo s3b
wt "$tmp/s3b/wt" feat-s3b
set_mode fail
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=1 BRANCH_PUSH_IDLE_EXIT_SECONDS=5
bp ensure
lp=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $lp"
if wait_until 25 dead "$lp"; then report "S3 a loop whose only work is a failing push exits at the idle limit (retries are not activity)" 0; else report "S3 a loop whose only work is a failing push exits at the idle limit (retries are not activity)" 1; stop_pid "$lp"; fi
unset BRANCH_PUSH_IDLE_EXIT_SECONDS
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300
set_mode normal

# --- S4: tags and submodules are never published by the timer --------------------
mkrepo s4
wt "$tmp/s4/wt" feat-s4
git -C "$tmp/s4/wt" tag -a s4-private-tag -m "local only"
git -C "$REPO" config push.followTags true
bp tick
check "S4 the branch is pushed" "$(tip "$tmp/s4/wt")" "$(rsha feat-s4)"
check_empty "S4 push.followTags=true does not publish a local tag" "$(git --git-dir="$REMOTE" tag)"
check_contains "S4 every push carries --no-follow-tags" "--no-follow-tags" "$(tail -1 "$SHIM_STATE/pushes")"
check_contains "S4 ... and --recurse-submodules=no" "--recurse-submodules=no" "$(tail -1 "$SHIM_STATE/pushes")"

# --- S5: a stale lock is taken whatever its pid; one taker wins -------------------
mkrepo s5
wt "$tmp/s5/wt" feat-s5
mkdir -p "$REPO/.git/maxine-agents/branch-push/tick.lock"
# shellcheck disable=SC2217 # the background sleep is detached from the check's stdin
sleep 600 </dev/null >/dev/null 2>&1 & reused=$!
PIDS_TO_END="$PIDS_TO_END $reused"
echo "$reused" >"$REPO/.git/maxine-agents/branch-push/tick.lock/pid"
bp tick
check_empty "S5 a lock held by a live pid and touched just now still blocks a tick" "$(rsha feat-s5)"
touch -t 200001010000 "$REPO/.git/maxine-agents/branch-push/tick.lock"
bp tick
check "S5 the same lock, untouched for longer than the bound, is taken over although its pid is alive" "$(tip "$tmp/s5/wt")" "$(rsha feat-s5)"
stop_pid "$reused"
[ -d "$REPO/.git/maxine-agents/branch-push/tick.lock" ] && report "S5 the lock is released after the tick" 1 || report "S5 the lock is released after the tick" 0
# shellcheck disable=SC2010 # the state directory holds only names this script writes
ls "$REPO/.git/maxine-agents/branch-push/" | grep -q 'tick.lock.stale' && report "S5 no stale-lock leftovers" 1 || report "S5 no stale-lock leftovers" 0

# --- S6: the detached loop holds none of its starter's file descriptors ------------
mkrepo s6
mkfifo "$tmp/s6.fifo"
rm -f "$tmp/s6.done"
( cat "$tmp/s6.fifo" >/dev/null; echo "done" >"$tmp/s6.done" ) &
s6rd=$!
PIDS_TO_END="$PIDS_TO_END $s6rd"
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=60
( cd "$REPO" && "$BP_REAL" ensure 3>"$tmp/s6.fifo" )
lp=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $lp"
s6_done() { [ -f "$tmp/s6.done" ]; }
if wait_until 8 s6_done; then report "S6 the loop inherited no fd 3 from its starter (a reader of fd 3 saw EOF)" 0; else report "S6 the loop inherited no fd 3 from its starter (a reader of fd 3 saw EOF)" 1; fi
stop_pid "$lp"
wait_until 5 s6_done
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300

# --- S7: a dangling origin/HEAD is not a default branch ---------------------------
mkrepo s7
git --git-dir="$REMOTE" branch -m main trunk
git --git-dir="$REMOTE" symbolic-ref HEAD refs/heads/trunk
git -C "$REPO" fetch -q --prune origin
git -C "$REPO" worktree add -q "$tmp/s7/wt" -b feat-s7 main 2>/dev/null
commit_in "$tmp/s7/wt" "work"
bp tick
check_empty "S7 a dangling origin/HEAD: nothing is pushed" "$(rsha feat-s7)"
out=$(bp check); rc=$?
check "S7 ... and check says so (exit 1)" 1 "$rc"
check_contains "S7 ... with the set-head hint" "git remote set-head origin -a" "$out"

# --- S9: other selftests start no detached loops -----------------------------------
got=$(env -u MAXINE_AGENTS_HERMETIC_GIT -u MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS /bin/bash -c '. "$1"; printf %s "${MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS-unset}"' _ "$script_dir/lib/hermetic-git.sh")
check "S9 tests/lib/hermetic-git.sh switches the timer off for every selftest" "0" "$got"

# --- N1: numbers with a leading zero or too large -----------------------------------
mkrepo n1
wt "$tmp/n1/wt" feat-n1
err=$( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_MAXTIPAGEDAYS=09 MAXINE_AGENTS_BRANCHPUSH_TIMEOUTSECONDS=99999999999999999999 "$BP_REAL" tick 2>&1 >/dev/null ); rc=$?
check "N1 maxTipAgeDays=09 and an enormous timeout: tick exits 0" 0 "$rc"
check_empty "N1 ... with no arithmetic error" "$err"
check "N1 ... and pushes" "$(tip "$tmp/n1/wt")" "$(rsha feat-n1)"
commit_in "$tmp/n1/wt" "again"
err=$( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=08 BRANCH_PUSH_NOW=$(past 100000) "$BP_REAL" check 2>&1 ); rc=$?
case "$err" in *"too great"*|*"syntax error"*|*"value"*) report "N1 intervalSeconds=08: check has no arithmetic error ([$err])" 1 ;; *) report "N1 intervalSeconds=08: check has no arithmetic error" 0 ;; esac
check_contains "N1 ... and reports the stale branch" "feat-n1" "$err"

# --- N2: a newline in a worktree path cannot forge a worktree entry -------------------
mkrepo n2
wt "$tmp/n2/wt-real" feat-n2
orphan=$(git -C "$REPO" commit-tree -p main -m "dangling local-only commit" "$(git -C "$REPO" rev-parse 'main^{tree}')")
nl='
'
git -C "$REPO" worktree add -q -b n2-nl "$tmp/n2/wt${nl}HEAD $orphan${nl}branch refs/heads/n2-injected${nl}${nl}worktree zz" main 2>/dev/null
commit_in "$tmp/n2/wt${nl}HEAD $orphan${nl}branch refs/heads/n2-injected${nl}${nl}worktree zz" "work in the odd worktree"
bp tick
check_empty "N2 a worktree path that spells out an entry does not inject a branch" "$(rsha n2-injected)"
check "N2 ... the real worktree is still pushed" "$(tip "$tmp/n2/wt-real")" "$(rsha feat-n2)"

# --- B1: the detached loop re-reads the config on every pass --------------------------
cfg_loop() { # json -> starts a loop through the hook (which exports the config cache)
    printf '%s\n' "$1" >"$REPO/.claude/maxine-agents.json"
    ( unset MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS; export BRANCH_PUSH_IDLE_EXIT_SECONDS=60; cd "$REPO" && "$HOOK" full </dev/null >/dev/null 2>&1 )
    CFGLP=$(loop_pid)
    PIDS_TO_END="$PIDS_TO_END $CFGLP"
}
loop_at() { alive "$CFGLP" && is_loop_cmd "$CFGLP"; }
mkrepo b1
wt "$tmp/b1/wt-ok" b1-ok
wt "$tmp/b1/wt-sec" b1-secret
git -C "$tmp/b1/wt-sec" reset -q --hard main
cfg_loop '{"branchPush":{"intervalSeconds":1}}'
if loop_at; then report "B1 the hook started a loop" 0; else report "B1 the hook started a loop" 1; fi
remote_ok() { [ -n "$(rsha b1-ok)" ]; }
wait_until 6 remote_ok
echo '{"branchPush":{"intervalSeconds":1},"guards":{"protectedBranches":["main","b1-secret"]}}' >"$REPO/.claude/maxine-agents.json"
sleep 2.5
commit_in "$tmp/b1/wt-sec" "work on a branch protected after the loop started"
commit_in "$tmp/b1/wt-ok" "ok follow-up"
okt=$(tip "$tmp/b1/wt-ok")
ok_follow() { [ "$(rsha b1-ok)" = "$okt" ]; }
if wait_until 8 ok_follow; then report "B1 control: the running loop still pushes an unprotected branch" 0; else report "B1 control: the running loop still pushes an unprotected branch" 1; fi
sleep 3 # whole passes after the unprotected branch went out (branches are pushed in worktree order)
check_empty "B1 a branch protected after the loop started is not pushed by it" "$(rsha b1-secret)"
stop_pid "$CFGLP"
mkrepo b1b
wt "$tmp/b1b/wt" b1b-feat
cfg_loop '{"branchPush":{"intervalSeconds":1}}'
remote_b1b() { [ -n "$(rsha b1b-feat)" ]; }
wait_until 6 remote_b1b
echo '{"branchPush":{"intervalSeconds":0}}' >"$REPO/.claude/maxine-agents.json"
sleep 2.5
commit_in "$tmp/b1b/wt" "after the off switch"
if wait_until 8 dead "$CFGLP"; then report "B1 intervalSeconds set to 0 stops a running loop" 0; else report "B1 intervalSeconds set to 0 stops a running loop" 1; stop_pid "$CFGLP"; fi
check "B1 ... and the commit made after the switch is not pushed" "$(git -C "$tmp/b1b/wt" rev-parse HEAD~1)" "$(rsha b1b-feat)"
mkrepo b1c
wt "$tmp/b1c/wt" b1c-feat
cfg_loop '{"branchPush":{"intervalSeconds":1}}'
remote_b1c() { [ -n "$(rsha b1c-feat)" ]; }
wait_until 6 remote_b1c
echo '{"enabled":false,"branchPush":{"intervalSeconds":1}}' >"$REPO/.claude/maxine-agents.json"
sleep 2.5
commit_in "$tmp/b1c/wt" "after enabled:false"
if wait_until 8 dead "$CFGLP"; then report "B1 enabled:false stops a running loop" 0; else report "B1 enabled:false stops a running loop" 1; stop_pid "$CFGLP"; fi
check "B1 ... and the commit made after it is not pushed" "$(git -C "$tmp/b1c/wt" rev-parse HEAD~1)" "$(rsha b1c-feat)"
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"

# ===== 14c. review round 2 (LOOP116) =====
# --- NB1: a reused branch name does not inherit the old incarnation's lease -------
mkrepo nb1
git -C "$REPO" worktree add -q "$tmp/nb1/wt1" -b fix-42 main 2>/dev/null
commit_in "$tmp/nb1/wt1" "first attempt"
nb1x=$(tip "$tmp/nb1/wt1")
bp tick
check "NB1 the first attempt is pushed" "$nb1x" "$(rsha fix-42)"
git -C "$REPO" worktree remove --force "$tmp/nb1/wt1"
git -C "$REPO" branch -q -D fix-42
git -C "$REPO" worktree add -q "$tmp/nb1/wt2" -b fix-42 main 2>/dev/null
commit_in "$tmp/nb1/wt2" "second attempt"
bp tick
check "NB1 branch -D and the same name again: the old tip is NOT replaced on the remote" "$nb1x" "$(rsha fix-42)"
check_contains "NB1 ... the branch reads diverged" "state=diverged" "$(bp status | grep 'fix-42 ')"
case "$(cat "$REPO/.git/maxine-agents/branch-push/log")" in *"replaced $nb1x"*) report "NB1 ... and nothing was logged as replaced" 1 ;; *) report "NB1 ... and nothing was logged as replaced" 0 ;; esac

# --- NS1: the first-tick baseline covers every local branch ------------------------
NO_BASELINE=1 mkrepo ns1
git -C "$REPO" branch -q private-exp main
git -C "$REPO" worktree add -q "$tmp/ns1/wt-tmp" private-exp 2>/dev/null
commit_in "$tmp/ns1/wt-tmp" "yesterday's local-only commit"
git -C "$REPO" worktree remove --force "$tmp/ns1/wt-tmp"
git -C "$REPO" worktree add -q "$tmp/ns1/wt-feat" -b ns1-feat main 2>/dev/null
commit_in "$tmp/ns1/wt-feat" "work in a worktree"
bp tick
check_empty "NS1 the first tick pushes neither the worktree branch" "$(rsha ns1-feat)"
check_empty "NS1 ... nor the local branch that is not checked out" "$(rsha private-exp)"
git -C "$REPO" checkout -q private-exp
bp tick
check_empty "NS1 checking the old local-only branch out later publishes nothing (no new commit)" "$(rsha private-exp)"
commit_in "$REPO" "a new commit on it"
bp tick
check "NS1 ... a new commit on it is pushed" "$(tip "$REPO")" "$(rsha private-exp)"
git -C "$REPO" checkout -q main

# --- NS2: a branch created here that its owner pushed first is adopted as a fast-forward
mkrepo ns2
git -C "$REPO" worktree add -q "$tmp/ns2/wt" -b agent-work main 2>/dev/null
commit_in "$tmp/ns2/wt" "agent first commit"
git -C "$tmp/ns2/wt" push -q -u origin agent-work
bp tick
commit_in "$tmp/ns2/wt" "agent second commit"
bp tick
check "NS2 a branch created in this clone and pushed by its owner first is adopted: later commits are pushed" "$(tip "$tmp/ns2/wt")" "$(rsha agent-work)"
check_contains "NS2 ... reads ok" "state=ok" "$(bp status | grep 'agent-work ')"
out=$(BRANCH_PUSH_NOW=$(past 7200) bp check); rc=$?
check "NS2 ... and check is silent (exit 0)" 0 "$rc"

# --- NS3: a pre-push hook gets its own bound and learns it is a timer push ----------
mkrepo ns3
mkdir -p "$REPO/.githooks"
printf '#!/bin/sh\nsleep 4\necho "timer=$MAXINE_AGENTS_BRANCH_PUSH" >>"%s/ns3-hook-ran"\nexit 0\n' "$tmp" >"$REPO/.githooks/pre-push"
chmod +x "$REPO/.githooks/pre-push"
git -C "$REPO" add .githooks
git -C "$REPO" commit -q -m "tracked hooks"
git -C "$REPO" push -q --no-verify origin main
git -C "$REPO" remote set-head origin main >/dev/null
git -C "$REPO" config core.hooksPath .githooks
rm -f "$tmp/ns3-hook-ran"
wt "$tmp/ns3/wt" feat-ns3
MAXINE_AGENTS_BRANCHPUSH_TIMEOUTSECONDS=2 MAXINE_AGENTS_BRANCHPUSH_HOOKTIMEOUTSECONDS=30 bp_gitdir tick
check "NS3 a slow pre-push hook is bounded by branchPush.hookTimeoutSeconds, not timeoutSeconds: the push goes through" "$(tip "$tmp/ns3/wt")" "$(rsha feat-ns3)"
check_contains "NS3 ... the hook sees MAXINE_AGENTS_BRANCH_PUSH=1" "timer=1" "$(cat "$tmp/ns3-hook-ran" 2>/dev/null)"
wt "$tmp/ns3/wt2" feat-ns3b
base=$(date +%s)
MAXINE_AGENTS_BRANCHPUSH_HOOKTIMEOUTSECONDS=2 bp_gitdir tick
BRANCH_PUSH_NOW=$((base + 700)) MAXINE_AGENTS_BRANCHPUSH_HOOKTIMEOUTSECONDS=2 bp_gitdir tick
BRANCH_PUSH_NOW=$((base + 1900)) MAXINE_AGENTS_BRANCHPUSH_HOOKTIMEOUTSECONDS=2 bp_gitdir tick
check_contains "NS3 a hook that keeps running past its bound is stalled after three tries (not retried forever)" "state=stalled" "$(bp status | grep 'feat-ns3b ')"

# --- J4: network failures back off (capped) and are never stalled ---------------------
mkrepo j4
wt "$tmp/j4/wt" feat-j4
set_mode netfail
base=$(date +%s)
bp tick
before=$(pushes)
BRANCH_PUSH_NOW=$((base + 700)) bp tick
BRANCH_PUSH_NOW=$((base + 1900)) bp tick
BRANCH_PUSH_NOW=$((base + 3100)) bp tick
check "J4 a network failure is retried after every capped back-off (no stall after three)" "$((before + 3))" "$(pushes)"
check_contains "J4 ... and still reads failed" "state=failed" "$(bp status | grep 'feat-j4 ')"
BRANCH_PUSH_NOW=$((base + 3200)) bp tick
check "J4 ... the back-off is capped at four intervals: not retried sooner" "$((before + 3))" "$(pushes)"
set_mode normal
BRANCH_PUSH_NOW=$((base + 4300)) bp tick
check "J4 ... and it goes through once the network is back" "$(tip "$tmp/j4/wt")" "$(rsha feat-j4)"

# --- NS4: a loop exits when its script changes; ensure replaces a loop of another script ---
mkrepo ns4
for v in a b; do
    mkdir -p "$tmp/ns4$v/scripts" "$tmp/ns4$v/lib"
    cp "$plugin_root/scripts/branch-push.sh" "$tmp/ns4$v/scripts/"
    cp "$plugin_root"/lib/*.sh "$plugin_root"/lib/*.awk "$tmp/ns4$v/lib/" 2>/dev/null
    cp "$plugin_root/defaults.json" "$tmp/ns4$v/"
done
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=1
( cd "$REPO" && "$tmp/ns4a/scripts/branch-push.sh" ensure )
n4a=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $n4a"
( cd "$REPO" && "$tmp/ns4b/scripts/branch-push.sh" ensure )
n4b=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $n4b"
if [ "$n4a" != "$n4b" ] && [ -n "$n4b" ] && alive "$n4b" && wait_until 8 dead "$n4a"; then report "NS4 ensure from another script replaces the running loop (the old one is gone)" 0; else report "NS4 ensure from another script replaces the running loop (a [$n4a] b [$n4b])" 1; stop_pid "$n4a"; fi
echo "# updated" >>"$tmp/ns4b/scripts/branch-push.sh"
if wait_until 10 dead "$n4b"; then report "NS4 a loop whose script file changed exits at the top of its next pass" 0; else report "NS4 a loop whose script file changed exits at the top of its next pass" 1; stop_pid "$n4b"; fi
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300

# --- nit: the lock carries its holder's bound ---------------------------------------
mkrepo lk
wt "$tmp/lk/wt" feat-lk
mkdir -p "$REPO/.git/maxine-agents/branch-push/tick.lock"
# shellcheck disable=SC2217 # the background sleep is detached from the check's stdin
sleep 600 </dev/null >/dev/null 2>&1 & lkpid=$!
PIDS_TO_END="$PIDS_TO_END $lkpid"
echo "$lkpid" >"$REPO/.git/maxine-agents/branch-push/tick.lock/pid"
echo 99999999999 >"$REPO/.git/maxine-agents/branch-push/tick.lock/bound"
touch -t 200001010000 "$REPO/.git/maxine-agents/branch-push/tick.lock"
bp tick
check_empty "lock: an old lock whose HOLDER's recorded bound is not over is respected" "$(rsha feat-lk)"
echo 60 >"$REPO/.git/maxine-agents/branch-push/tick.lock/bound"
touch -t 200001010000 "$REPO/.git/maxine-agents/branch-push/tick.lock"
bp tick
check "lock: ... and taken over once that bound has passed" "$(tip "$tmp/lk/wt")" "$(rsha feat-lk)"
stop_pid "$lkpid"
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"

# ===== 14d. review round 3 (LOOP116) =====
# --- NS2 hardening: no way of landing a local branch on somebody else's remote tip is adopted ---
mkrepo r3a
other_clone r3acol
for i in 1 6 7 8 11 12 13 14 15; do
    git -C "$tmp/r3acol" checkout -q -b "d$i" main
    commit_in "$tmp/r3acol" "theirs-$i"
    git -C "$tmp/r3acol" push -q origin "d$i"
done
git -C "$tmp/r3acol" tag t11 d11
git -C "$tmp/r3acol" push -q origin t11
git -C "$REPO" fetch -q origin --tags
W="$tmp/r3a/w"; mkdir -p "$W"
git -C "$REPO" worktree add -q --detach "$W/1" main 2>/dev/null; git -C "$W/1" checkout -q --detach origin/d1; git -C "$W/1" checkout -q -b d1
git -C "$REPO" worktree add -q --detach "$W/6" origin/d6 2>/dev/null; git -C "$W/6" checkout -q -b d6
git -C "$REPO" worktree add -q -b d7 "$W/7" "$(git -C "$REPO" rev-parse origin/d7)" 2>/dev/null
git -C "$REPO" branch -q tmp8 origin/d8; git -C "$REPO" worktree add -q -b d8 "$W/8" tmp8 2>/dev/null
git -C "$REPO" worktree add -q -b d11 "$W/11" t11 2>/dev/null
git -C "$REPO" fetch -q origin d12; git -C "$REPO" worktree add -q -b d12 "$W/12" FETCH_HEAD 2>/dev/null
git -C "$REPO" worktree add -q --detach "$W/13" origin/d13 2>/dev/null; git -C "$W/13" checkout -q -b d13
git -C "$REPO" worktree add -q -b d14 "$W/14" main 2>/dev/null; git -C "$W/14" merge -q --ff-only origin/d14
git -C "$REPO" worktree add -q -b d15 "$W/15" main 2>/dev/null; git -C "$W/15" pull -q --ff-only origin d15 2>/dev/null
r3theirs=""
for i in 1 6 7 8 11 12 13 14 15; do
    r3theirs="$r3theirs $i:$(rsha "d$i")"
    commit_in "$W/$i" "mine-unreviewed-$i"
done
bp tick
r3bad=""
for i in 1 6 7 8 11 12 13 14 15; do
    t=$(rsha "d$i")
    [ "$t" = "$(tip "$W/$i")" ] && r3bad="$r3bad d$i"
done
check_empty "R3 no way of getting a local branch onto somebody else's remote tip is adopted (adopted+pushed:)" "$r3bad"
for i in 1 8 12 15; do
    check_contains "R3 d$i reads not-adopted" "state=not-adopted" "$(bp status | grep "d$i ")"
done

# a shared branch checked out from the remote, then a local commit the user pushed themselves: still never adopted
mkrepo r3b
git -C "$REPO" push -q origin main:develop
git -C "$REPO" fetch -q origin
git -C "$REPO" worktree add -q --track -b develop "$tmp/r3b/wt" origin/develop 2>/dev/null
commit_in "$tmp/r3b/wt" "my reviewed commit"
git -C "$tmp/r3b/wt" push -q origin develop
r3b1=$(rsha develop)
commit_in "$tmp/r3b/wt" "my next, unreviewed"
bp tick
check "R3 a branch checked out from a remote ref is not adopted even after its owner pushed a local commit" "$r3b1" "$(rsha develop)"

# --- R3-S1: a branch cut from baselined work publishes nothing until it has a commit of its own ---
NO_BASELINE=1 mkrepo r3s1
git -C "$REPO" worktree add -q "$tmp/r3s1/wt-s" -b secret main 2>/dev/null
commit_in "$tmp/r3s1/wt-s" "private pre-install work"
bp tick
git -C "$REPO" worktree add -q "$tmp/r3s1/wt-a" -b agent-7 secret 2>/dev/null
git -C "$REPO" branch -q old-work "$(tip "$tmp/r3s1/wt-s")"
git -C "$REPO" worktree add -q "$tmp/r3s1/wt-o" old-work 2>/dev/null
bp tick
check_empty "R3-S1 a new branch cut from a baselined branch publishes nothing (agent-7)" "$(rsha agent-7)"
check_empty "R3-S1 ... nor a new name on a baselined sha (old-work)" "$(rsha old-work)"
check_contains "R3-S1 ... status names it baseline-only" "state=baseline-only" "$(bp status | grep 'agent-7 ')"
out=$(BRANCH_PUSH_NOW=$(past 100000) bp check); rc=$?
check "R3-S1 ... check does not report it" 0 "$rc"
commit_in "$tmp/r3s1/wt-a" "agent work on top"
bp tick
check "R3-S1 ... a commit of its own gets it pushed" "$(tip "$tmp/r3s1/wt-a")" "$(rsha agent-7)"

# --- R3-S2: a loop of another clone is neither trusted nor killed ----------------------
mkrepo r3s2a
R3A="$REPO"
mkrepo r3s2b
R3B="$REPO"
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=30
REPO="$R3B"; bp ensure
r3pb=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $r3pb"
mkdir -p "$R3A/.git/maxine-agents/branch-push"
echo "$r3pb" >"$R3A/.git/maxine-agents/branch-push/loop.pid"
printf '/old/plugin/version/branch-push.sh\n123\n' >"$R3A/.git/maxine-agents/branch-push/loop.script"
REPO="$R3A"; bp ensure
r3pa=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $r3pa"
sleep 1
alive "$r3pb" && report "R3-S2 a stale record naming another clone's loop does not get that loop killed by ensure" 0 || report "R3-S2 a stale record naming another clone's loop does not get that loop killed by ensure" 1
if [ -n "$r3pa" ] && [ "$r3pa" != "$r3pb" ] && alive "$r3pa"; then report "R3-S2 ... and clone A starts a loop of its own" 0; else report "R3-S2 ... and clone A starts a loop of its own (pid [$r3pa])" 1; fi
stop_pid "$r3pa"; stop_pid "$r3pb"
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"

# ===== 14e. review round 4 (LOOP116) =====
# --- adoption needs the remote tip to be the OWNER's commit, not just a local reflog entry for it ---
mkrepo r4a
other_clone r4acol
for i in 5 6; do
    git -C "$tmp/r4acol" checkout -q -b "e$i" main
    commit_in "$tmp/r4acol" "theirs-$i"
    git -C "$tmp/r4acol" push -q origin "e$i"
done
git -C "$REPO" fetch -q origin
W="$tmp/r4a/w"; mkdir -p "$W"
git -C "$REPO" worktree add -q -b e5 "$W/5" main 2>/dev/null
git -C "$W/5" cherry-pick --ff "$(git -C "$REPO" rev-parse origin/e5)" >/dev/null 2>&1
git -C "$REPO" worktree add -q -b e6 "$W/6" main 2>/dev/null
r4x6=$(git -C "$REPO" rev-parse origin/e6)
GIT_SEQUENCE_EDITOR="perl -pi -e 's/^noop.*/pick $r4x6/'" git -C "$W/6" rebase -q -i main >/dev/null 2>&1 || git -C "$W/6" rebase --abort 2>/dev/null
r4t5=$(rsha e5); r4t6=$(rsha e6)
check "R4 setup: cherry-pick --ff landed exactly on the colleague's commit" "$r4t5" "$(tip "$W/5")"
check "R4 setup: rebase -i with a fast-forwarded pick landed exactly on the colleague's commit" "$r4t6" "$(tip "$W/6")"
commit_in "$W/5" "mine-5"
commit_in "$W/6" "mine-6"
bp tick
check "R4 cherry-pick --ff of a colleague's commit does not adopt their branch" "$r4t5" "$(rsha e5)"
check "R4 a fast-forwarded rebase pick of a colleague's commit does not adopt their branch" "$r4t6" "$(rsha e6)"

# --- the baseline set failing closed: marker present, baseline.shas gone ----------------
mkrepo r4b
rm -f "$REPO/.git/maxine-agents/branch-push/baseline.shas"
git -C "$REPO" worktree add -q "$tmp/r4b/wt" -b r4b-new main 2>/dev/null
commit_in "$tmp/r4b/wt" "work that predates the re-baseline"
bp tick
check_empty "R4 a lost baseline.shas is rebuilt, and nothing never-pushed is published on that pass" "$(rsha r4b-new)"
[ -s "$REPO/.git/maxine-agents/branch-push/baseline.shas" ] && report "R4 ... baseline.shas exists again" 0 || report "R4 ... baseline.shas exists again" 1
commit_in "$tmp/r4b/wt" "after the re-baseline"
bp tick
check "R4 ... and a commit made after it is pushed" "$(tip "$tmp/r4b/wt")" "$(rsha r4b-new)"

# --- the hook path does not wait for the loop it replaces ----------------------------------
mkrepo r4c
printf '#!/bin/sh\necho started >>"%s/r4c-hook"\nsleep 7\n' "$tmp" >"$REPO/.git/hooks/pre-push"
chmod +x "$REPO/.git/hooks/pre-push"
rm -f "$tmp/r4c-hook"
mkdir -p "$tmp/r4c-old/scripts" "$tmp/r4c-old/lib"
cp "$plugin_root/scripts/branch-push.sh" "$tmp/r4c-old/scripts/"
cp "$plugin_root"/lib/*.sh "$plugin_root"/lib/*.awk "$tmp/r4c-old/lib/" 2>/dev/null
cp "$plugin_root/defaults.json" "$tmp/r4c-old/"
echo "# an older version" >>"$tmp/r4c-old/scripts/branch-push.sh"
wt "$tmp/r4c/wt" feat-r4c
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=1
( cd "$REPO" && "$tmp/r4c-old/scripts/branch-push.sh" ensure )
r4old=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $r4old"
r4_hook_started() { [ -f "$tmp/r4c-hook" ]; }
wait_until 8 r4_hook_started
s=$(date +%s)
( cd "$REPO" && "$HOOK" full </dev/null >/dev/null 2>&1 )
e=$(date +%s)
r4new=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $r4new"
if [ $((e - s)) -le 2 ]; then report "R4 the hook path replaces a loop in the middle of a push without waiting for it (took $((e - s))s)" 0; else report "R4 the hook path replaces a loop in the middle of a push without waiting for it (took $((e - s))s)" 1; fi
if [ -n "$r4new" ] && [ "$r4new" != "$r4old" ] && alive "$r4new" && is_loop_cmd "$r4new"; then report "R4 ... and the new loop is running" 0; else report "R4 ... and the new loop is running (old [$r4old] new [$r4new])" 1; fi
stop_pid "$r4new"; stop_pid "$r4old"
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300
REPO="$MAINREPO"; REMOTE="$MAINREMOTE"

# ===== 15. mutation probes: one guard removed from a scratch copy, a case goes red =====
make_probe() { # name sed-expr -> BPP (path of the mutated copy)
    local d="$tmp/probe-$1"
    mkdir -p "$d/scripts" "$d/lib"
    cp "$BP_REAL" "$d/scripts/branch-push.sh"
    cp "$plugin_root"/lib/*.sh "$plugin_root"/lib/*.awk "$d/lib/" 2>/dev/null
    chmod +x "$d/scripts/branch-push.sh"
    sed "$2" "$BP_REAL" >"$d/scripts/branch-push.sh"
    BPP="$d/scripts/branch-push.sh"
    if cmp -s "$BP_REAL" "$BPP"; then report "probe $1: the mutation changed the copy" 1; else report "probe $1: the mutation changed the copy" 0; fi
}

# protected-branch skip
make_probe protected '/# GUARD:protected$/d'
mkrepo pr-prot
export MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["main","prot"]'
wt "$tmp/pr-prot/wt" prot
BP="$BPP" bp tick
if [ -n "$(rsha prot)" ]; then report "probe protected: without the guard a protected branch IS pushed (case 6 goes red)" 0; else report "probe protected: without the guard a protected branch IS pushed (case 6 goes red)" 1; fi
BP="$BP_REAL" bp tick
unset MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES

# the lease
make_probe lease 's/^\( *\)lease=.*# GUARD:lease$/\1lease="--force"/'
mkrepo pr-lease
wt "$tmp/pr-lease/wt" featl
BP="$BPP" bp tick
oldl=$(tip "$tmp/pr-lease/wt")
git -C "$tmp/pr-lease/wt" commit -q --amend -m "amended"
BP="$BPP" bp tick
case "$(tail -1 "$SHIM_STATE/pushes")" in
    *"--force-with-lease=refs/heads/featl:$oldl"*) report "probe lease: without the lease the amended push no longer carries it (case 3 goes red)" 1 ;;
    *) report "probe lease: without the lease the amended push no longer carries it (case 3 goes red)" 0 ;;
esac

# the plain-first push, the own-sha rule and no adoption
foreign_overwritten() { # probe-name sed-expr mode -- foreign history on a name, then a tick
    make_probe "$1" "$2"
    mkrepo "pr-$1"
    other_clone "pr$1"
    if [ "$3" = known ]; then
        # the script pushed the name itself; somebody else then force-moved it
        wt "$tmp/pr-$1/wt" featn
        BP="$BPP" bp tick
        git -C "$tmp/pr$1" fetch -q origin
        git -C "$tmp/pr$1" checkout -q -b featn origin/featn
        git -C "$tmp/pr$1" reset -q --hard main
        commit_in "$tmp/pr$1" "theirs"
        git -C "$tmp/pr$1" push -q --force origin featn
        commit_in "$tmp/pr-$1/wt" "mine, after theirs"
    else
        git -C "$tmp/pr$1" checkout -q -b featn
        commit_in "$tmp/pr$1" "theirs"
        git -C "$tmp/pr$1" push -q origin featn
        wt "$tmp/pr-$1/wt" featn
    fi
    BP="$BPP" bp tick
    [ "$(rsha featn)" = "$(tip "$tmp/pr-$1/wt")" ]
}
if foreign_overwritten plain 's/plain="" # GUARD:plain/plain="--force"/' known; then report "probe plain: a forced first push IS overwriting a foreign tip (case 4 goes red)" 0; else report "probe plain: a forced first push IS overwriting a foreign tip (case 4 goes red)" 1; fi
if foreign_overwritten ownsha 's/^\( *\)elif .*# GUARD:ownsha$/\1elif [ -n "$LS_X" ]; then/' known; then report "probe ownsha: without the own-sha rule a foreign tip IS replaced (case 4 / S1 goes red)" 0; else report "probe ownsha: without the own-sha rule a foreign tip IS replaced (case 4 / S1 goes red)" 1; fi
# a fast-forward onto an existing remote branch the script never pushed (develop)
make_probe adopt 's/^\( *\)if .*# GUARD:adopt$/\1if false; then/'
mkrepo pr-adopt
git -C "$REPO" push -q origin main:develop
git -C "$REPO" fetch -q origin
git -C "$REPO" worktree add -q --track -b develop "$tmp/pr-adopt/wt" origin/develop 2>/dev/null
commit_in "$tmp/pr-adopt/wt" "unreviewed"
BP="$BPP" bp tick
if [ "$(rsha develop)" = "$(tip "$tmp/pr-adopt/wt")" ]; then report "probe adopt: without the guard a tracked shared branch IS published (S2 case goes red)" 0; else report "probe adopt: without the guard a tracked shared branch IS published (S2 case goes red)" 1; fi

# a develop-style branch checked out from the remote is never adopted, whatever the reflog says
make_probe adoptorigin '/# GUARD:adoptorigin$/d'
mkrepo pr-adoptorigin
git -C "$REPO" push -q origin main:develop
git -C "$REPO" fetch -q origin
git -C "$REPO" worktree add -q --track -b develop "$tmp/pr-adoptorigin/wt" origin/develop 2>/dev/null
commit_in "$tmp/pr-adoptorigin/wt" "unreviewed"
git -C "$tmp/pr-adoptorigin/wt" push -q origin develop
commit_in "$tmp/pr-adoptorigin/wt" "unreviewed, second"
BP="$BPP" bp tick
if [ "$(rsha develop)" = "$(tip "$tmp/pr-adoptorigin/wt")" ]; then report "probe adoptorigin: without the remote-tracking-start rule a tracked shared branch IS adopted and published (S2 / NS2 go red)" 0; else report "probe adoptorigin: without the remote-tracking-start rule a tracked shared branch IS adopted and published (S2 / NS2 go red)" 1; fi

# the lease needs the CURRENT branch's reflog to hold the recorded sha (branch -D + same name)
make_probe reflog 's/ && reflog_has "$b" "$R_SHA"; then/; then/'
mkrepo pr-reflog
git -C "$REPO" worktree add -q "$tmp/pr-reflog/wt1" -b fix-42 main 2>/dev/null
commit_in "$tmp/pr-reflog/wt1" "first attempt"
BP="$BPP" bp tick
nbx=$(tip "$tmp/pr-reflog/wt1")
git -C "$REPO" worktree remove --force "$tmp/pr-reflog/wt1"; git -C "$REPO" branch -q -D fix-42
git -C "$REPO" worktree add -q "$tmp/pr-reflog/wt2" -b fix-42 main 2>/dev/null
commit_in "$tmp/pr-reflog/wt2" "second attempt"
BP="$BPP" bp tick
if [ "$(rsha fix-42)" != "$nbx" ]; then report "probe reflog: without the reflog test a reused branch name IS replaced over the old tip (NB1 goes red)" 0; else report "probe reflog: without the reflog test a reused branch name IS replaced over the old tip (NB1 goes red)" 1; fi

# the baseline covers every local branch, not only worktree branches
make_probe baselineall '/GUARD:baselineall/s|refs/heads/ >|refs/heads/NONE >|'
NO_BASELINE=1 mkrepo pr-base
git -C "$REPO" branch -q private-exp main
git -C "$REPO" worktree add -q "$tmp/pr-base/wt-tmp" private-exp 2>/dev/null
commit_in "$tmp/pr-base/wt-tmp" "local-only"
git -C "$REPO" worktree remove --force "$tmp/pr-base/wt-tmp"
BP="$BPP" bp tick
git -C "$REPO" checkout -q private-exp
BP="$BPP" bp tick
if [ -n "$(rsha private-exp)" ]; then report "probe baselineall: with a worktree-only baseline a local-only branch IS published when checked out later (NS1 goes red)" 0; else report "probe baselineall: with a worktree-only baseline a local-only branch IS published when checked out later (NS1 goes red)" 1; fi
git -C "$REPO" checkout -q main

# adoption needs a LOCAL commit-creating reflog entry at the remote tip (not just "the tip is in the reflog")
make_probe adoptcommit 's/^\( *\)reflog_local_commit .*# GUARD:adoptcommit$/\1reflog_has "$b" "$x" || return 1/'
mkrepo pr-adoptcommit
git -C "$REPO" worktree add -q -b tmpd1 "$tmp/pr-adoptcommit/w0" main 2>/dev/null
commit_in "$tmp/pr-adoptcommit/w0" "own commit, pushed under another name"
git -C "$tmp/pr-adoptcommit/w0" push -q origin tmpd1:d1
git -C "$REPO" fetch -q origin
git -C "$REPO" worktree add -q --detach "$tmp/pr-adoptcommit/wt" main 2>/dev/null
git -C "$tmp/pr-adoptcommit/wt" checkout -q --detach origin/d1
git -C "$tmp/pr-adoptcommit/wt" checkout -q -b d1
commit_in "$tmp/pr-adoptcommit/wt" "mine, unreviewed"
BP="$BPP" bp tick
if [ "$(rsha d1)" = "$(tip "$tmp/pr-adoptcommit/wt")" ]; then report "probe adoptcommit: with the first-entry rule only, a branch detached-checked-out at the remote tip IS adopted and pushed (R3 case goes red)" 0; else report "probe adoptcommit: with the first-entry rule only, a branch detached-checked-out at the remote tip IS adopted and pushed (R3 case goes red)" 1; fi

# a new branch cut from baselined work
make_probe baselinecov '/GUARD:baselinecov/s/if .*; then/if false; then/'
NO_BASELINE=1 mkrepo pr-cov
git -C "$REPO" worktree add -q "$tmp/pr-cov/wt-s" -b secret main 2>/dev/null
commit_in "$tmp/pr-cov/wt-s" "private pre-install work"
BP="$BPP" bp tick
git -C "$REPO" worktree add -q "$tmp/pr-cov/wt-a" -b agent-7 secret 2>/dev/null
BP="$BPP" bp tick
if [ -n "$(rsha agent-7)" ]; then report "probe baselinecov: without the ancestry test a branch cut from baselined work IS published (R3-S1 goes red)" 0; else report "probe baselinecov: without the ancestry test a branch cut from baselined work IS published (R3-S1 goes red)" 1; fi

# the adopted tip must be the owner's own commit (committer email = this clone's user.email)
make_probe adoptcommitter 's/^\( *\)\[ -n "$ue" ].* # GUARD:adoptcommitter$/\1true/'
mkrepo pr-committer
other_clone prcommitter
git -C "$tmp/prcommitter" checkout -q -b e6 main
commit_in "$tmp/prcommitter" "theirs"
git -C "$tmp/prcommitter" push -q origin e6
git -C "$REPO" fetch -q origin
git -C "$REPO" worktree add -q -b e6 "$tmp/pr-committer/wt" main 2>/dev/null
prx=$(git -C "$REPO" rev-parse origin/e6)
GIT_SEQUENCE_EDITOR="perl -pi -e 's/^noop.*/pick $prx/'" git -C "$tmp/pr-committer/wt" rebase -q -i main >/dev/null 2>&1 || git -C "$tmp/pr-committer/wt" rebase --abort 2>/dev/null
commit_in "$tmp/pr-committer/wt" "mine, unreviewed"
BP="$BPP" bp tick
if [ "$(rsha e6)" = "$(tip "$tmp/pr-committer/wt")" ]; then report "probe adoptcommitter: without the committer check a fast-forwarded rebase pick of a colleague's commit IS adopted and pushed (R4 case goes red)" 0; else report "probe adoptcommitter: without the committer check a fast-forwarded rebase pick of a colleague's commit IS adopted and pushed (R4 case goes red)" 1; fi

# the push-remote check
make_probe pushremote 's/^\( *\)if \[ "$pr" != "$REMOTE" ]; then # GUARD:pushremote$/\1if false; then/'
mkrepo pr-pr
git init -q --bare "$tmp/pr-pr/fork.git"
git -C "$REPO" remote add fork "$tmp/pr-pr/fork.git"
wt "$tmp/pr-pr/wt" featpr
git -C "$REPO" config branch.featpr.pushRemote fork
BP="$BPP" bp tick
if [ -n "$(rsha featpr)" ]; then report "probe pushremote: without the check a fork-bound branch IS pushed to origin (S2 case goes red)" 0; else report "probe pushremote: without the check a fork-bound branch IS pushed to origin (S2 case goes red)" 1; fi

# pushes run in the branch's worktree
make_probe wtcwd 's/git -C "$WTP" "$@" # GUARD:wtcwd/git --git-dir="$GCD" "$@"/'
mkrepo pr-wt
mkdir -p "$REPO/.githooks"
printf '#!/bin/sh\necho ran >>"%s/pr-wt-hook"\nexit 1\n' "$tmp" >"$REPO/.githooks/pre-push"
chmod +x "$REPO/.githooks/pre-push"
git -C "$REPO" add .githooks; git -C "$REPO" commit -q -m hooks
git -C "$REPO" push -q --no-verify origin main; git -C "$REPO" remote set-head origin main >/dev/null
git -C "$REPO" config core.hooksPath .githooks
rm -f "$tmp/pr-wt-hook"
wt "$tmp/pr-wt/wt" featwt
BP="$BPP" bp_gitdir tick
if [ -n "$(rsha featwt)" ] && [ ! -f "$tmp/pr-wt-hook" ]; then report "probe wtcwd: run from the git dir, the relative-path hook is skipped and the push goes through (B2 case goes red)" 0; else report "probe wtcwd: run from the git dir, the relative-path hook is skipped and the push goes through (B2 case goes red)" 1; fi

# the per-pass config re-read
make_probe cfgreload '/# GUARD:cfgreload$/d'
mkrepo pr-cfg
wt "$tmp/pr-cfg/wt" featcfg
echo '{"branchPush":{"intervalSeconds":1}}' >"$REPO/.claude/maxine-agents.json"
(
    unset MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS; export BRANCH_PUSH_IDLE_EXIT_SECONDS=60
    cd "$REPO" && . "$plugin_root/lib/config.sh" && devloop_enabled && "$BPP" ensure </dev/null >/dev/null 2>&1
)
cfglp=$(loop_pid)
PIDS_TO_END="$PIDS_TO_END $cfglp"
pr_cfg_remote() { [ -n "$(rsha featcfg)" ]; }
wait_until 6 pr_cfg_remote
echo '{"enabled":false,"branchPush":{"intervalSeconds":0}}' >"$REPO/.claude/maxine-agents.json"
if wait_until 6 dead "$cfglp"; then report "probe cfgreload: without the per-pass re-read the loop does NOT stop on the off switch (B1 cases go red)" 1; else report "probe cfgreload: without the per-pass re-read the loop does NOT stop on the off switch (B1 cases go red)" 0; fi
stop_pid "$cfglp"

# the timeout
make_probe timeout 's/^run_bounded() {$/run_bounded() { shift 3; "$@"; return $?;/'
mkrepo pr-time
wt "$tmp/pr-time/wt" featt
set_mode hang
rm -f "$SHIM_STATE/hang.child" "$SHIM_STATE/hang.self"
( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_TIMEOUTSECONDS=2 "$BPP" tick </dev/null >/dev/null 2>&1 ) &
tp=$!
PIDS_TO_END="$PIDS_TO_END $tp"
sleep 1
tick_gone() { dead "$tp"; }
if wait_until 6 tick_gone; then report "probe timeout: without the bound the hung push is NOT cut (case 8 goes red)" 1; else report "probe timeout: without the bound the hung push is NOT cut (case 8 goes red)" 0; fi
for f in hang.child hang.self; do stop_pid "$(cat "$SHIM_STATE/$f" 2>/dev/null)"; done
stop_pid "$tp"
set_mode normal

# the single loop
make_probe singleloop 's/^loop_alive() {$/loop_alive() { return 1;/'
mkrepo pr-loop
export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=60
BP="$BPP" bp ensure
l1=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $l1"
BP="$BPP" bp ensure
l2=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $l2"
if [ "$l1" != "$l2" ] && alive "$l1" && alive "$l2"; then report "probe singleloop: without the liveness check TWO loops run (case 10 goes red)" 0; else report "probe singleloop: without the liveness check TWO loops run (case 10 goes red) ([$l1] [$l2])" 1; fi
stop_pid "$l1"; stop_pid "$l2"
BP="$BP_REAL" bp ensure
g1=$(loop_pid); PIDS_TO_END="$PIDS_TO_END $g1"
BP="$BP_REAL" bp ensure
check "probe singleloop: the real script keeps exactly one loop" "$g1" "$(loop_pid)"
stop_pid "$g1"

echo
if [ "$fail" -eq 0 ]; then echo "check-branch-push: all checks passed"; exit 0; fi
echo "check-branch-push: $fail check(s) FAILED" >&2
exit 1
