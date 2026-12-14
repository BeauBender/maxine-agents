#!/bin/bash
# tests/check-handoff-push.sh -- selftest for LOOP146 (#236): a handoff or a session stop
# never leaves agent work only on the local disk.
#
# Scripts under test: plugins/maxine-agents/lib/final-push.sh (the shared publish step),
# scripts/handoff-note.sh, scripts/branch-push.sh (final, unpushed, localOnly),
# scripts/kanban-recovery.sh, scripts/escalate-card.sh, scripts/pull-mode.sh,
# hooks/check-still-actionable.sh.
#
# Covers, against scratch bare origins (no network, no real gh):
#   - branch-push.sh `final` (named branches + --worktrees): pushes through the timer's own
#     push path, prints ok:/skipped:/refused: lines with the remote branch URL and compare
#     link, never pushes the default/protected branch, never forces, reports a
#     non-fast-forward instead of overwriting, honours branchPush.localOnly (and so does the
#     timer), leaves the work in place on an auth / offline failure and says so;
#   - the handoff paths: kanban-recovery.sh handoff, escalate-card.sh, handoff-note.sh and
#     pull-mode.sh off refuse (naming the branch and the unpushed commit count) until the tip
#     is on the remote, and post/stage only after;
#   - the Stop hook: `unpushed: <branch> +N` is listed in pull-mode off (verdict unchanged),
#     blocks in pull-mode on (bounded by the LOOP135 cap, never an idle re-stop), and
#     local-only branches never block;
#   - LOOP158: a swept branch that is another session's claimed lane prints `other-lane:` and
#     does not refuse; this session's own lanes (and unclaimed ones) still refuse;
#   - origin-slug web links (github.com and GHE) are covered in check-origin-slug.sh.
# Mutation probes: a scratch copy of the plugin with ONE guard removed, and the case that
# must go red on it (skipping the push in the handoff path turns the first case red).
#
# HANDOFF_TEST_PLUGIN_ROOT points the whole selftest at another copy of the plugin (a red
# run against the code before the change; the mutation probes use it too).
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# LOOP361: the published identity is <machine token>/agent/<id>, never host/user.
devloop_machine_token() ( . "$repo_root/plugins/maxine-agents/lib/session-id.sh"; devloop_machine_token )
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
REAL_PLUGIN="${HANDOFF_TEST_PLUGIN_ROOT:-$repo_root/plugins/maxine-agents}"
PR="$REAL_PLUGIN"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-handoff-push-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# LOOP361: the machine token lives under HOME; keep it (and its mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
export GIT_CEILING_DIRECTORIES="$tmp"
trap 'rm -rf "${tmp:?}"' EXIT
unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES BRANCH_PUSH_NOW BRANCH_PUSH_GCD

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
# A case sets cf=1 on any failed assertion and returns it.
cf=0
expect() { if [ "$2" -ne 0 ]; then echo "  assert failed: $1" >&2; cf=1; fi; }
has() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
expect_has() { has "$2" "$3"; expect "$1 (wanted [$2] in [$3])" $?; }
expect_not() { if has "$2" "$3"; then expect "$1 (did not want [$2] in [$3])" 1; fi; }
expect_eq() { [ "$2" = "$3" ]; expect "$1 (wanted [$2], got [$3])" $?; }

# --- git shim: logs every push, can fail pushes ---------------------------------------
REAL_GIT=$(command -v git)
SHIM="$tmp/shim"
mkdir -p "$SHIM" "$tmp/shimstate"
cat >"$SHIM/git" <<'EOF'
#!/bin/bash
case " $* " in
    *" push "*)
        echo "$*" >>"$SHIM_STATE/pushes"
        if [ "$(cat "$SHIM_STATE/mode" 2>/dev/null)" = fail ]; then
            echo "fatal: Authentication failed for 'origin'" >&2
            exit 128
        fi
        ;;
esac
exec "$SHIM_REAL_GIT" "$@"
EOF
chmod +x "$SHIM/git"
export SHIM_STATE="$tmp/shimstate" SHIM_REAL_GIT="$REAL_GIT"
echo normal >"$SHIM_STATE/mode"
: >"$SHIM_STATE/pushes"
export PATH="$SHIM:$PATH"
set_mode() { echo "$1" >"$SHIM_STATE/mode"; }
pushes_now() { wc -l <"$SHIM_STATE/pushes" | tr -d ' '; }

# --- fixtures ---------------------------------------------------------------------------
seq=0
mkcard() { # path id epic requires
    {
        echo '---'; echo "id: $2"; echo "epic: $3"; echo 'depends_on: []'; echo 'gate: ""'
        echo "requires: [$4]"; echo 'model: sonnet'; echo '---'; echo "# $2 -- fixture card"; echo; echo "Original body line."
    } >"$1"
}
CFG_DEFAULT='{"enabled": true}'
# mkrepo <name> [config-json] -> REPO, REMOTE. The origin URL reads as github.com/acme/widgets
# (insteadOf maps it to the scratch bare repo), the first tick baselines the clone.
mkrepo() {
    local d="$tmp/$1" cfg="${2:-$CFG_DEFAULT}"
    mkdir -p "$d"
    git init -q --bare "$d/remote.git"
    git init -q "$d/repo"
    (
        cd "$d/repo" || exit 1
        mkdir -p kanban/backlog kanban/in-progress kanban/review kanban/done kanban/staged
        mkcard kanban/in-progress/FIX900-demo.md FIX900 demo-epic macos
        git add kanban
        git commit -q -m init
        git remote add origin "$d/remote.git"
        git push -q origin main
        git remote set-head origin main >/dev/null
        mkdir -p .claude
        printf '%s\n' "$cfg" >.claude/maxine-agents.json
        echo '.claude/' >>.git/info/exclude
        git remote set-url origin https://github.com/acme/widgets.git
        git config "url.$d/remote.git.insteadOf" https://github.com/acme/widgets.git
    )
    REPO="$d/repo"; REMOTE="$d/remote.git"
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
}
commit_in() { # dir msg
    seq=$((seq + 1))
    echo "$seq $2" >"$1/f$seq.txt"
    git -C "$1" add "f$seq.txt"
    git -C "$1" commit -q -m "$2"
}
# wt <dir> <branch> <ncommits> -- a worktree on a new branch with n commits (made AFTER the baseline)
wt() {
    local i=0
    git -C "$REPO" worktree add -q "$1" -b "$2" main 2>/dev/null
    while [ "$i" -lt "$3" ]; do commit_in "$1" "work $2 $i"; i=$((i + 1)); done
}
rsha() { git --git-dir="$REMOTE" rev-parse -q --verify "refs/heads/$1" 2>/dev/null; }
tip() { git -C "$1" rev-parse HEAD; }
bp() { ( cd "$REPO" && "$PR/scripts/branch-push.sh" "$@" 2>&1 </dev/null ); }
all_pushes() { cat "$SHIM_STATE/pushes"; }
no_force_ever() { case "$(all_pushes)" in *"--force "*|*"--force="*|*" -f "*|*"--mirror"*|*"--delete"*) return 1 ;; *) return 0 ;; esac; }

# =============================================================================================
# Cases. Each returns 0 when its rules held (cf=0).
# =============================================================================================

case_final_named_pushes_with_links() {
    cf=0
    mkrepo c-final
    wt "$tmp/c-final-wt" feat-a 2
    out=$(bp final feat-a); rc=$?
    expect_eq "final exits 0" 0 "$rc"
    expect_eq "the tip is on the remote" "$(tip "$tmp/c-final-wt")" "$(rsha feat-a)"
    expect_has "ok line names the branch" "ok: feat-a" "$out"
    expect_has "ok line carries the remote branch URL" "url=https://github.com/acme/widgets/tree/feat-a" "$out"
    expect_has "ok line carries the compare link" "compare=https://github.com/acme/widgets/compare/main...feat-a" "$out"
    out2=$(bp final feat-a); rc=$?
    expect_eq "a second final is a no-op that still answers ok" 0 "$rc"
    expect_has "already there" "already there" "$out2"
    return $cf
}

case_final_sweep_and_baseline() {
    cf=0
    mkrepo c-sweep
    # work that predates the baseline: a branch made BEFORE the timer's first tick
    git -C "$REPO" branch old-work main
    git -C "$REPO" worktree add -q "$tmp/c-sweep-old" old-work 2>/dev/null
    commit_in "$tmp/c-sweep-old" "old work"
    # re-baseline the clone with that old work in place (a fresh clone state)
    rm -rf "${REPO:?}/.git/maxine-agents"
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
    wt "$tmp/c-sweep-new" feat-new 1
    out=$(bp final --worktrees); rc=$?
    expect_eq "sweep exits 0" 0 "$rc"
    expect_eq "work made after the baseline is pushed" "$(tip "$tmp/c-sweep-new")" "$(rsha feat-new)"
    [ -z "$(rsha old-work)" ]; expect "work that predates the baseline is NOT published by a sweep" $?
    # naming it is consent: the baseline hold is lifted for a named branch only
    out=$(bp final old-work); rc=$?
    expect_eq "a named branch is published" "$(tip "$tmp/c-sweep-old")" "$(rsha old-work)"
    expect_has "and answered ok" "ok: old-work" "$out"
    return $cf
}

case_default_and_protected_never() {
    cf=0
    mkrepo c-default
    commit_in "$REPO" "commit on the default branch"
    before=$(rsha main)
    out=$(bp final main); rc=$?
    expect_eq "final main is refused" 1 "$rc"
    expect_has "the refusal names the branch and the count" "refused: main +1 unpushed commit(s)" "$out"
    expect_eq "the remote default branch is untouched" "$before" "$(rsha main)"
    out=$(bp final --worktrees); rc=$?
    expect_eq "a sweep does not push the default branch either" "$before" "$(rsha main)"
    # a protected name other than the default
    git -C "$REPO" branch rel main
    git -C "$REPO" worktree add -q "$tmp/c-default-rel" rel 2>/dev/null
    commit_in "$tmp/c-default-rel" "release work"
    out=$(MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["main","rel"]' bp final rel); rc=$?
    expect_eq "a protected branch is refused" 1 "$rc"
    [ -z "$(rsha rel)" ]; expect "a protected branch never reaches the remote" $?
    case "$(all_pushes)" in *"refs/heads/main"*) expect "no push ever targeted main" 1 ;; esac
    return $cf
}

case_never_force_nonff_reported() {
    cf=0
    mkrepo c-nonff
    wt "$tmp/c-nonff-wt" feat-d 1
    # somebody else pushed a different feat-d first
    git clone -q "$REMOTE" "$tmp/c-nonff-other" 2>/dev/null
    git -C "$tmp/c-nonff-other" config user.email o@example.invalid
    git -C "$tmp/c-nonff-other" config user.name other
    git -C "$tmp/c-nonff-other" checkout -q -b feat-d
    commit_in "$tmp/c-nonff-other" "theirs"
    git -C "$tmp/c-nonff-other" push -q origin feat-d
    theirs=$(rsha feat-d)
    out=$(bp final feat-d); rc=$?
    expect_eq "a non-fast-forward is refused" 1 "$rc"
    expect_has "the refusal says it was not overwritten" "non-fast-forward" "$out"
    expect_has "and names the branch and count" "refused: feat-d +1" "$out"
    expect_eq "the foreign tip is intact" "$theirs" "$(rsha feat-d)"
    expect_eq "the local commit is intact" 1 "$(git -C "$REPO" rev-list --count main..feat-d)"
    no_force_ever; expect "no push of this selftest ever carried a force/mirror/delete flag" $?
    return $cf
}

case_failure_leaves_work() {
    cf=0
    mkrepo c-fail
    wt "$tmp/c-fail-wt" feat-f 2
    set_mode fail
    out=$(bp final feat-f); rc=$?
    set_mode normal
    expect_eq "an auth failure refuses" 1 "$rc"
    expect_has "names branch and count" "refused: feat-f +2 unpushed commit(s)" "$out"
    expect_has "says why" "authentication failed" "$out"
    expect_has "says the commits stay" "stay on the local branch" "$out"
    [ -z "$(rsha feat-f)" ]; expect "nothing reached the remote" $?
    expect_eq "the commits are still on the local branch" 2 "$(git -C "$REPO" rev-list --count main..feat-f)"
    # offline: the origin URL points at nothing
    git -C "$REPO" config "url.$tmp/nowhere.git.insteadOf" https://github.com/acme/widgets.git
    git -C "$REPO" config --unset "url.$REMOTE.insteadOf"
    out=$(bp final feat-f); rc=$?
    expect_eq "offline refuses" 1 "$rc"
    expect_has "offline is said as such" "unreachable (offline?)" "$out"
    expect_eq "offline: the commits are still on the local branch" 2 "$(git -C "$REPO" rev-list --count main..feat-f)"
    return $cf
}

case_local_only() {
    cf=0
    mkrepo c-local '{"enabled": true, "branchPush": {"localOnly": ["scratch/*", "keepme"]}}'
    wt "$tmp/c-local-wt1" scratch/x 1
    wt "$tmp/c-local-wt2" keepme 1
    wt "$tmp/c-local-wt3" shipme 1
    out=$( ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick 2>&1 </dev/null ) )
    [ -z "$(rsha scratch/x)" ] && [ -z "$(rsha keepme)" ]; expect "the timer does not push local-only branches" $?
    expect_eq "the timer still pushes the others" "$(tip "$tmp/c-local-wt3")" "$(rsha shipme)"
    st=$( ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" status 2>&1 </dev/null ) )
    expect_has "status says local-only" "scratch/x" "$st"
    expect_has "status names the reason" "local-only (branchPush.localOnly)" "$st"
    out=$(bp final scratch/x keepme); rc=$?
    expect_eq "final on local-only branches exits 0" 0 "$rc"
    expect_has "the glob-matched branch is skipped and named" "skipped: scratch/x +1 local-only" "$out"
    expect_has "the listed branch is skipped and named" "skipped: keepme +1 local-only" "$out"
    [ -z "$(rsha scratch/x)" ] && [ -z "$(rsha keepme)" ]; expect "final never pushes them" $?
    out=$(bp final --worktrees); rc=$?
    expect_eq "a sweep with only local-only work left exits 0" 0 "$rc"
    expect_has "the sweep names them too" "skipped: keepme" "$out"
    up=$(bp unpushed); rc=$?
    expect_has "unpushed names them as local-only" "local-only: keepme +1" "$up"
    expect_not "unpushed does not call them unpushed" "unpushed: keepme" "$up"
    return $cf
}

# kanban fixtures for the handoff paths: a branch with WIP, clean tree
mk_handoff_repo() { # name -> REPO REMOTE, on branch feat-h with 2 commits
    mkrepo "$1"
    git -C "$REPO" checkout -q -b feat-h
    commit_in "$REPO" "wip one"
    commit_in "$REPO" "wip two"
}
handoff() { ( cd "$REPO" && "$PR/scripts/kanban-recovery.sh" handoff FIX900 --branch feat-h --add-requires linux --note "blocked on linux" --source=files 2>&1 </dev/null ); }

case_handoff_pushes_then_posts() {
    cf=0
    mk_handoff_repo c-handoff
    out=$(handoff); rc=$?
    expect_eq "handoff exits 0" 0 "$rc"
    [ -n "$(rsha feat-h)" ]; expect "the handoff's branch is on the remote" $?
    card="$REPO/kanban/backlog/HANDOFF-FIX900.md"
    [ -f "$card" ]; expect "HANDOFF-FIX900 was posted" $?
    body=$(cat "$card" 2>/dev/null)
    expect_has "the card carries the remote branch URL" "https://github.com/acme/widgets/tree/feat-h" "$body"
    expect_has "the card carries the compare link" "https://github.com/acme/widgets/compare/main...feat-h" "$body"
    orig=$(cat "$REPO"/kanban/done/FIX900-demo.md 2>/dev/null)
    expect_has "the original's superseded note carries the URL" "Remote branch: https://github.com/acme/widgets/tree/feat-h" "$orig"
    return $cf
}

case_handoff_refuses_on_push_failure() {
    cf=0
    mk_handoff_repo c-handoff-fail
    set_mode fail
    out=$(handoff); rc=$?
    set_mode normal
    [ "$rc" -ne 0 ]; expect "handoff refuses when the push fails (rc=$rc)" $?
    expect_has "the refusal names the branch and the count" "refused: feat-h +2 unpushed commit(s)" "$out"
    [ ! -f "$REPO/kanban/backlog/HANDOFF-FIX900.md" ]; expect "no HANDOFF card was posted" $?
    [ -f "$REPO"/kanban/in-progress/FIX900-demo.md ]; expect "the original card was not moved" $?
    expect_eq "the work is still local" 2 "$(git -C "$REPO" rev-list --count main..feat-h)"
    return $cf
}

case_handoff_sweeps_other_worktrees() {
    cf=0
    mk_handoff_repo c-handoff-sweep
    wt "$tmp/c-handoff-sweep-wt" feat-other 1
    out=$(handoff); rc=$?
    expect_eq "handoff exits 0" 0 "$rc"
    expect_eq "another worktree branch's tip is pushed too" "$(tip "$tmp/c-handoff-sweep-wt")" "$(rsha feat-other)"
    # and a sibling that cannot be pushed refuses the whole handoff
    mk_handoff_repo c-handoff-sweep2
    wt "$tmp/c-handoff-sweep2-wt" blocked-one 3
    printf '#!/bin/sh\nwhile read o n r; do case "$r" in refs/heads/blocked*) echo "no" >&2; exit 1 ;; esac; done\nexit 0\n' >"$REMOTE/hooks/pre-receive"
    chmod +x "$REMOTE/hooks/pre-receive"
    out=$(handoff); rc=$?
    [ "$rc" -ne 0 ]; expect "a sibling worktree branch that cannot be pushed refuses the handoff" $?
    expect_has "and is named with its count" "refused: blocked-one +3 unpushed commit(s)" "$out"
    [ ! -f "$REPO/kanban/backlog/HANDOFF-FIX900.md" ]; expect "nothing was posted" $?
    return $cf
}

case_handoff_local_only_named() {
    cf=0
    mkrepo c-handoff-local '{"enabled": true, "branchPush": {"localOnly": ["feat-h"]}}'
    git -C "$REPO" checkout -q -b feat-h
    commit_in "$REPO" "wip one"
    out=$(handoff); rc=$?
    expect_eq "handoff of a local-only branch exits 0" 0 "$rc"
    [ -z "$(rsha feat-h)" ]; expect "the local-only branch was not pushed" $?
    body=$(cat "$REPO/kanban/backlog/HANDOFF-FIX900.md" 2>/dev/null)
    expect_has "the card says it is NOT pushed" "NOT pushed" "$body"
    expect_not "and carries no remote URL for it" "tree/feat-h" "$body"
    return $cf
}

case_escalate() {
    cf=0
    mkrepo c-esc
    wt "$tmp/c-esc-wt" feat-e 1
    out=$( ( cd "$REPO" && "$PR/scripts/escalate-card.sh" FIX900 feat-e "thrashed" --source=files 2>&1 </dev/null ) ); rc=$?
    expect_eq "escalate exits 0" 0 "$rc"
    expect_eq "the WIP branch is on the remote" "$(tip "$tmp/c-esc-wt")" "$(rsha feat-e)"
    body=$(cat "$REPO"/kanban/backlog/ESCALATE-FIX900-pickup.md 2>/dev/null)
    expect_has "the pickup card carries the branch URL" "https://github.com/acme/widgets/tree/feat-e" "$body"
    mkrepo c-esc2
    wt "$tmp/c-esc2-wt" feat-e2 2
    set_mode fail
    out=$( ( cd "$REPO" && "$PR/scripts/escalate-card.sh" FIX900 feat-e2 "thrashed" --source=files 2>&1 </dev/null ) ); rc=$?
    set_mode normal
    [ "$rc" -ne 0 ]; expect "escalate refuses when the WIP branch cannot be pushed" $?
    expect_has "naming the branch and count" "refused: feat-e2 +2 unpushed commit(s)" "$out"
    [ ! -f "$REPO"/kanban/backlog/ESCALATE-FIX900-pickup.md ]; expect "no pickup card was staged" $?
    return $cf
}

# a gh stand-in: records its arguments and the comment body
mk_fake_gh() {
    mkdir -p "$tmp/gh-bin"
    cat >"$tmp/gh-bin/gh" <<'EOF'
#!/bin/bash
echo "$*" >>"$FAKE_GH_LOG"
prev=""
for a in "$@"; do
    if [ "$prev" = "--body-file" ]; then cat "$a" >>"$FAKE_GH_LOG"; fi
    prev="$a"
done
exit 0
EOF
    chmod +x "$tmp/gh-bin/gh"
    export FAKE_GH_LOG="$tmp/gh.log"
}

case_handoff_note() {
    cf=0
    mk_fake_gh
    : >"$FAKE_GH_LOG"
    mkrepo c-note
    wt "$tmp/c-note-wt" feat-n 2
    set_mode fail
    out=$( ( cd "$REPO" && PATH="$tmp/gh-bin:$PATH" "$PR/scripts/handoff-note.sh" --card FIX900 --issue 12 --note "parked" feat-n 2>&1 </dev/null ) ); rc=$?
    set_mode normal
    [ "$rc" -ne 0 ]; expect "the note path refuses when the push fails" $?
    expect_has "names the branch and the count" "refused: feat-n +2 unpushed commit(s)" "$out"
    expect_eq "nothing was posted to gh" "" "$(cat "$FAKE_GH_LOG")"
    out=$( ( cd "$REPO" && PATH="$tmp/gh-bin:$PATH" "$PR/scripts/handoff-note.sh" --card FIX900 --issue 12 --note "parked" feat-n 2>&1 </dev/null ) ); rc=$?
    expect_eq "the note path succeeds once the push can happen" 0 "$rc"
    expect_eq "the branch is on the remote" "$(tip "$tmp/c-note-wt")" "$(rsha feat-n)"
    log=$(cat "$FAKE_GH_LOG")
    expect_has "gh posted a comment on the Issue" "issue comment 12" "$log"
    expect_has "the comment carries the branch URL" "https://github.com/acme/widgets/tree/feat-n" "$log"
    expect_has "the comment carries the compare link" "https://github.com/acme/widgets/compare/main...feat-n" "$log"
    return $cf
}

case_pull_stop() {
    cf=0
    mkrepo c-stop
    wt "$tmp/c-stop-wt" feat-s 1
    out=$( ( cd "$REPO" && "$PR/scripts/pull-mode.sh" off 2>&1 </dev/null ) ); rc=$?
    expect_eq "pull-mode off exits 0" 0 "$rc"
    expect_has "it toggled" "pull-mode: off" "$out"
    expect_eq "and published the session's branch" "$(tip "$tmp/c-stop-wt")" "$(rsha feat-s)"
    mkrepo c-stop2
    wt "$tmp/c-stop2-wt" feat-s2 1
    set_mode fail
    out=$( ( cd "$REPO" && "$PR/scripts/pull-mode.sh" off 2>&1 </dev/null ) ); rc=$?
    set_mode normal
    expect_eq "pull-mode off reports failure when work could not be published" 1 "$rc"
    expect_has "naming the branch" "refused: feat-s2 +1" "$out"
    expect_eq "the mode itself is still off" "off" "$(head -1 "$REPO/.claude/.pull-mode")"
    return $cf
}

# --- the Stop hook --------------------------------------------------------------------
HOOK_PAYLOAD='{"session_id":"sessH"}'
stop_hook() { # <payload> -> out, rc
    out=$(printf '%s' "$1" | (cd "$REPO" && CLAUDE_PLUGIN_ROOT="$PR" "$PR/hooks/check-still-actionable.sh") 2>&1)
    rc=$?
}

case_stop_hook() {
    cf=0
    mkrepo c-hook
    wt "$tmp/c-hook-wt" feat-u 2
    git -C "$REPO" branch predates main
    echo off >"$REPO/.claude/.pull-mode"
    stop_hook "$HOOK_PAYLOAD"
    expect_eq "pull-mode off: the verdict is unchanged (exit 0)" 0 "$rc"
    expect_has "pull-mode off: the unpushed branch is listed" "unpushed: feat-u +2" "$out"
    echo on >"$REPO/.claude/.pull-mode"
    stop_hook "$HOOK_PAYLOAD"
    expect_eq "pull-mode on: the stop is blocked" 2 "$rc"
    expect_has "the block lists the branch" "unpushed: feat-u +2" "$out"
    expect_has "the block says how to publish" "branch-push.sh\" final --worktrees" "$out"
    expect_has "the block opens with the refusal tag the re-stop rules key on" "[check-still-actionable] pull-mode is ON" "$out"
    # LOOP135: an idle re-stop never lets unpushed work through
    printf '%s\n' '{"type":"user","message":{"role":"user","content":"Stop hook feedback:\n[check-still-actionable] pull-mode is ON and branch(es)"}}' \
        '{"type":"assistant","message":{"content":[{"type":"text","text":"waiting"}]}}' >"$tmp/hook-transcript.jsonl"
    stop_hook "{\"session_id\":\"sessH\",\"stop_hook_active\":true,\"transcript_path\":\"$tmp/hook-transcript.jsonl\"}"
    expect_eq "an idle re-stop does not let unpushed work through" 2 "$rc"
    # LOOP135: the refusal cap still bounds it
    printf 'sessH 30\n' >"$REPO/.claude/.stop-refusals.log"
    stop_hook '{"session_id":"sessH","stop_hook_active":true}'
    expect_eq "the refusal cap still releases the stop" 0 "$rc"
    expect_has "and says so" "maxRefusalsPerTurn=30 reached" "$out"
    rm -f "$REPO/.claude/.stop-refusals.log"
    # publishing clears it
    bp final --worktrees >/dev/null
    stop_hook "$HOOK_PAYLOAD"
    expect_eq "once pushed the stop is allowed" 0 "$rc"
    expect_not "and nothing is listed" "unpushed:" "$out"
    return $cf
}

case_stop_hook_local_only() {
    cf=0
    mkrepo c-hook-local '{"enabled": true, "branchPush": {"localOnly": ["scratch/*"]}}'
    wt "$tmp/c-hook-local-wt" scratch/y 1
    echo on >"$REPO/.claude/.pull-mode"
    stop_hook "$HOOK_PAYLOAD"
    expect_eq "a local-only branch never blocks" 0 "$rc"
    expect_has "it is listed as kept local" "local-only: scratch/y +1" "$out"
    return $cf
}

# LOOP146 B1: a squash merge deletes the remote branch while the lane worktree is alive. The
# tip the timer itself pushed counts as published: not "unpushed", never pushed back. (The tip
# is not an ancestor of main, so it also prints the non-blocking `remote-deleted:` line, as a
# prune would; see case 18.)
case_deleted_after_merge_not_republished() {
    cf=0
    mkrepo c-merged
    wt "$tmp/c-merged-wt" lane 1
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
    [ -n "$(rsha lane)" ]; expect "the timer pushed the lane" $?
    # the remote squash-merges it (main moves) and deletes the branch; the clone prunes
    git clone -q "$REMOTE" "$tmp/c-merged-other" 2>/dev/null
    git -C "$tmp/c-merged-other" config user.email o@example.invalid
    git -C "$tmp/c-merged-other" config user.name other
    commit_in "$tmp/c-merged-other" "squash of lane"
    git -C "$tmp/c-merged-other" push -q origin main
    git --git-dir="$REMOTE" update-ref -d refs/heads/lane
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    git -C "$REPO" show-ref --verify -q refs/remotes/origin/lane; [ $? -ne 0 ]; expect "fixture: the tracking ref is gone" $?
    before=$(pushes_now)
    up=$(bp unpushed); rc=$?
    expect_not "unpushed does not call it unpushed" "unpushed: lane" "$up"
    expect_eq "unpushed exits 0" 0 "$rc"
    out=$(bp final --worktrees); rc=$?
    expect_eq "final --worktrees exits 0" 0 "$rc"
    expect_not "final --worktrees makes no ok: push claim" "ok: lane" "$out"
    out=$(bp final lane); rc=$?
    expect_eq "final lane (named) exits 0" 0 "$rc"
    expect_not "final lane does not claim it is on the remote" "ok: lane" "$out"
    expect_eq "no push at all was made" "$before" "$(pushes_now)"
    [ -z "$(rsha lane)" ]; expect "the remote branch stays deleted" $?
    note=$( ( cd "$REPO" && "$PR/scripts/handoff-note.sh" --card FIX900 --note parked lane 2>&1 </dev/null ) ); rc=$?
    expect_eq "handoff-note exits 0" 0 "$rc"
    expect_not "the note does not list the deleted branch under the remote" "tree/lane" "$note"
    expect_eq "handoff-note made no push" "$before" "$(pushes_now)"
    return $cf
}

# review (correctness I1, final round): a NAMED branch the timer pushed that the remote merged by
# fast-forward (nothing left unpushed, n = 0) and then deleted is not re-created by `final`.
case_named_ff_merged_deleted_not_recreated() {
    cf=0
    mkrepo c-ffmerged
    wt "$tmp/c-ffmerged-wt" lane2 1
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
    tip=$(rsha lane2)
    [ -n "$tip" ]; expect "the timer pushed lane2" $?
    # the remote fast-forwards main onto lane2 and deletes the branch; the clone prunes
    git --git-dir="$REMOTE" update-ref refs/heads/main "$tip"
    git --git-dir="$REMOTE" update-ref -d refs/heads/lane2
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    git -C "$REPO" show-ref --verify -q refs/remotes/origin/lane2; [ $? -ne 0 ]; expect "fixture: the tracking ref is gone" $?
    before=$(pushes_now)
    out=$(bp final lane2); rc=$?
    expect_eq "final lane2 (named) exits 0" 0 "$rc"
    expect_not "final lane2 does not claim a push" "ok: lane2" "$out"
    expect_eq "no push at all was made" "$before" "$(pushes_now)"
    [ -z "$(rsha lane2)" ]; expect "the merged, deleted branch stays deleted" $?
    return $cf
}

# LOOP157 (#254 item 2): a NAMED branch the timer never pushed (pushed by hand) that the
# remote merged into main and then deleted is not re-created by `final` either.
case_named_merged_by_hand_not_recreated() {
    cf=0
    mkrepo c-handmerged
    wt "$tmp/c-handmerged-wt" lane3 1
    git -C "$tmp/c-handmerged-wt" push -q origin lane3 2>/dev/null
    tip=$(rsha lane3)
    [ -n "$tip" ]; expect "fixture: lane3 was pushed by hand" $?
    git --git-dir="$REMOTE" update-ref refs/heads/main "$tip"
    git --git-dir="$REMOTE" update-ref -d refs/heads/lane3
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    git -C "$REPO" show-ref --verify -q refs/remotes/origin/lane3; [ $? -ne 0 ]; expect "fixture: the tracking ref is gone" $?
    before=$(pushes_now)
    out=$(bp final lane3); rc=$?
    expect_eq "final lane3 (named) exits 0" 0 "$rc"
    expect_has "final lane3 says it is merged" "merged: lane3" "$out"
    expect_not "final lane3 does not claim a push" "ok: lane3" "$out"
    expect_eq "no push at all was made" "$before" "$(pushes_now)"
    [ -z "$(rsha lane3)" ]; expect "the merged, deleted branch stays deleted" $?
    # a handoff of such a branch says so, not "pushed, not merged" (LOOP157 review I4)
    mk_handoff_repo c-handmerged-h
    git -C "$REPO" push -q origin feat-h 2>/dev/null
    git --git-dir="$REMOTE" update-ref refs/heads/main "$(rsha feat-h)"
    git --git-dir="$REMOTE" update-ref -d refs/heads/feat-h
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    out=$(handoff); rc=$?
    expect_eq "handoff of a merged, deleted branch exits 0" 0 "$rc"
    body=$(cat "$REPO/kanban/backlog/HANDOFF-FIX900.md" 2>/dev/null)
    expect_has "the card says it is already in the default branch" "already in the default branch" "$body"
    expect_not "and does not say pushed, not merged" "pushed, not merged" "$body"
    [ -z "$(rsha feat-h)" ]; expect "the handoff did not re-create the branch" $?
    # a `published:` tip (timer-pushed, remote branch gone) is NOT claimed to be in the default
    # branch: here the remote moved it to another branch, not into main (LOOP157 review round 2)
    mk_handoff_repo c-pubother-h
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
    ptip=$(rsha feat-h)
    [ -n "$ptip" ]; expect "fixture: the timer pushed feat-h" $?
    git --git-dir="$REMOTE" update-ref refs/heads/other "$ptip"
    git --git-dir="$REMOTE" update-ref -d refs/heads/feat-h
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    out=$(handoff); rc=$?
    expect_eq "handoff of a timer-published, deleted branch exits 0" 0 "$rc"
    body=$(cat "$REPO/kanban/backlog/HANDOFF-FIX900.md" 2>/dev/null)
    expect_has "the card says the timer pushed it" "pushed by the timer" "$body"
    expect_not "and does not claim it is in the default branch" "already in the default branch" "$body"
    return $cf
}

# LOOP157 review I5: a NAMED branch with no commits of its own (made at the default tip) is
# still published, so a handoff can link it -- the merged guard needs the branch's reflog to
# show commits of its own.
E16D_N=0
case_named_empty_branch_published() {
    cf=0
    # a fresh fixture per run: the mutation probe runs this case a second time
    E16D_N=$((E16D_N + 1))
    mkrepo "c-empty$E16D_N"
    git -C "$REPO" fetch -q origin 2>/dev/null
    git -C "$REPO" show-ref --verify -q refs/remotes/origin/main; expect "fixture: origin/main is tracked" $?
    git -C "$REPO" worktree add -q "$tmp/c-empty$E16D_N-wt" -b empty1 origin/main 2>/dev/null
    out=$(bp final empty1); rc=$?
    expect_eq "final empty1 exits 0" 0 "$rc"
    expect_has "an empty named branch is published for a link" "ok: empty1" "$out"
    [ -n "$(rsha empty1)" ]; expect "empty1 is on the remote" $?
    return $cf
}

# LOOP146 N1 (review): a tip the timer pushed whose remote branch was deleted WITHOUT reaching
# the remote default branch (prune --include-closed, a manual delete) is still never pushed back,
# but it is no longer silent: `unpushed` prints a non-blocking `remote-deleted:` line, `final`
# prints `remote-deleted:` instead of `published:`, the Stop hook relays it without blocking, and
# a handoff does not say "pushed, not merged".
case_deleted_unmerged_says_so() {
    cf=0
    mkrepo c-delun
    wt "$tmp/c-delun-wt" lane 1
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
    [ -n "$(rsha lane)" ]; expect "the timer pushed the lane" $?
    git --git-dir="$REMOTE" update-ref -d refs/heads/lane # deleted, main never got the work
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    git -C "$REPO" show-ref --verify -q refs/remotes/origin/lane; [ $? -ne 0 ]; expect "fixture: the tracking ref is gone" $?
    before=$(pushes_now)
    up=$(bp unpushed); rc=$?
    expect_has "unpushed names the remote-deleted branch" "remote-deleted: lane +1" "$up"
    expect_not "and does not call it unpushed" "unpushed: lane" "$up"
    expect_eq "unpushed stays non-blocking (rc 0)" 0 "$rc"
    out=$(bp final --worktrees); rc=$?
    expect_eq "final --worktrees exits 0" 0 "$rc"
    expect_has "final --worktrees prints remote-deleted:" "remote-deleted: lane " "$out"
    expect_not "and no refusal" "refused:" "$out"
    out=$(bp final lane); rc=$?
    expect_eq "final lane (named) exits 0" 0 "$rc"
    expect_has "final lane prints remote-deleted:" "remote-deleted: lane " "$out"
    expect_not "instead of published:" "published:" "$out"
    expect_not "and claims no ok: link" "ok: lane" "$out"
    expect_eq "final made zero pushes" "$before" "$(pushes_now)"
    [ -z "$(rsha lane)" ]; expect "the remote branch stays deleted" $?
    # the Stop hook relays it and never blocks, in pull-mode on either
    echo on >"$REPO/.claude/.pull-mode"
    stop_hook "$HOOK_PAYLOAD"
    expect_eq "pull-mode on: a remote-deleted branch never blocks the stop" 0 "$rc"
    expect_has "the Stop report relays it" "remote-deleted: lane +1" "$out"
    # a handoff of such a branch does not claim "pushed, not merged"
    mk_handoff_repo c-delun-h
    ( cd "$REPO" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$PR/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1 )
    [ -n "$(rsha feat-h)" ]; expect "the timer pushed feat-h" $?
    git --git-dir="$REMOTE" update-ref -d refs/heads/feat-h
    git -C "$REPO" fetch -q --prune origin 2>/dev/null
    before=$(grep -c 'refs/heads/feat-h' "$SHIM_STATE/pushes" 2>/dev/null)
    out=$(handoff); rc=$?
    expect_eq "handoff exits 0" 0 "$rc"
    body=$(cat "$REPO/kanban/backlog/HANDOFF-FIX900.md" 2>/dev/null)
    expect_has "the card says the remote branch was deleted" "remote branch deleted" "$body"
    expect_not "and does not say pushed, not merged" "pushed, not merged" "$body"
    expect_eq "the handoff pushed the branch again zero times" "$before" "$(grep -c 'refs/heads/feat-h' "$SHIM_STATE/pushes" 2>/dev/null)"
    return $cf
}

# LOOP146 N1: handoff-note.sh passes each branch argument literally (no word-splitting, no
# globbing of `zz*` against the working tree) and posts its body through a mktemp file, not a
# predictable ${TMPDIR}/handoff-note.$$.md that a planted symlink could redirect.
case_handoff_note_args_and_tmp() {
    cf=0
    mk_fake_gh
    : >"$FAKE_GH_LOG"
    mkrepo c-note2
    wt "$tmp/c-note2-wt" feat-g 1
    : >"$REPO/zzfile"
    mkdir -p "$tmp/hntmp"
    out=$( ( cd "$REPO" && TMPDIR="$tmp/hntmp" PATH="$tmp/gh-bin:$PATH" "$PR/scripts/handoff-note.sh" --card FIX900 --note x 'zz*' 2>&1 </dev/null ) ); rc=$?
    [ "$rc" -ne 0 ]; expect "a glob-character branch argument does not publish (rc=$rc)" $?
    expect_has "the argument reaches branch-push literally" "refused: zz* " "$out"
    expect_not "and was not expanded against the working tree" "zzfile" "$out"
    out=$( ( cd "$REPO" && TMPDIR="$tmp/hntmp" PATH="$tmp/gh-bin:$PATH" "$PR/scripts/handoff-note.sh" --card FIX900 --issue 12 --note x 'a b' 2>&1 </dev/null ) ); rc=$?
    expect_has "a branch name with a space stays one argument" "refused: a b " "$out"
    : >"$FAKE_GH_LOG"
    ( cd "$REPO" && TMPDIR="$tmp/hntmp" PATH="$tmp/gh-bin:$PATH" "$PR/scripts/handoff-note.sh" --card FIX900 --issue 12 --note x feat-g >/dev/null 2>&1 </dev/null ); rc=$?
    expect_eq "the note posts once the branch is pushed" 0 "$rc"
    p1=$(sed -n 's/.*--body-file \([^ ]*\).*/\1/p' "$FAKE_GH_LOG" | head -1)
    : >"$FAKE_GH_LOG"
    ( cd "$REPO" && TMPDIR="$tmp/hntmp" PATH="$tmp/gh-bin:$PATH" "$PR/scripts/handoff-note.sh" --card FIX900 --issue 12 --note x feat-g >/dev/null 2>&1 </dev/null )
    p2=$(sed -n 's/.*--body-file \([^ ]*\).*/\1/p' "$FAKE_GH_LOG" | head -1)
    case "$p1" in "$tmp/hntmp/handoff-note."*) ;; *) expect "the body file lives under TMPDIR as handoff-note.* (got '$p1')" 1 ;; esac
    case "$p1" in *.md) expect "the body file name is not the predictable handoff-note.<pid>.md (got '$p1')" 1 ;; esac
    [ -n "$p1" ] && [ "$p1" != "$p2" ]; expect "two runs use two different body files ('$p1' vs '$p2')" $?
    expect_eq "no body file is left behind" "" "$(ls "$tmp/hntmp" 2>/dev/null)"
    return $cf
}

# LOOP158: `final --worktrees` sweeps every worktree branch of the clone, including another
# session's lanes. One that cannot be published (its name exists on the remote and the timer
# did not create it) refuses only when it is this session's: a lane whose card another session
# of this machine claimed before the branch was made prints a non-blocking `other-lane:` line
# instead. The card is found in the branch name or in the swarm journal. Everything short of
# that evidence still refuses: a card this session holds (also under a drifted session id), a
# holder of another host, a claim newer than the branch (a reclaim), a non-card-shaped id.
# mkclaim <card> <holder> [<at> [<suffix>]] -- a claim ref on the scratch origin, claim-card.sh's
# shape. By default a LIVE claim (at = now) first made long ago (` [since:2000-...]`, as a
# heartbeat writes it), so it predates every fixture branch.
mkclaim() {
    local t c
    t=$(git --git-dir="$REMOTE" hash-object -t tree -w /dev/null)
    c=$(git --git-dir="$REMOTE" commit-tree "$t" -m "claim $1 by $2 at ${3:-$(date -u +%FT%TZ)} (lease 6h)${4- [since:2000-01-01T00:00:00Z]}")
    git --git-dir="$REMOTE" update-ref "refs/maxine-agents/claim/$1" "$c"
}
foreign_branch() { # <branch> -- somebody else creates <branch> on the remote first
    local o="$tmp/foreign-$seq"
    seq=$((seq + 1))
    rm -rf "${o:?}"
    git clone -q "$REMOTE" "$o" 2>/dev/null
    git -C "$o" config user.email o@example.invalid
    git -C "$o" config user.name other
    git -C "$o" checkout -q -b "$1"
    commit_in "$o" "theirs $1"
    git -C "$o" push -q origin "$1"
}
stuck_lane() { # <dir> <branch> -- a worktree lane with one commit whose name is taken on the remote
    wt "$1" "$2" 1
    foreign_branch "$2"
}
drop_lane() { # <dir> <branch>
    git -C "$REPO" worktree remove --force "$1"
    git -C "$REPO" branch -D -q "$2"
}
# Case 19 is split into small sub-cases, each with its own fixture (one repo, the one or two
# lanes its assertions need), so a mutation probe reruns only the sub-case it targets.
c19_hu() { echo "$(devloop_machine_token)/agent"; }
# c19_repo <name> -- a repo with the LOOP card prefix
c19_repo() { mkrepo "$1" '{"enabled": true, "cardPrefixes": ["LOOP"]}'; }
# c19_theirs <name> -- another session's stuck lane LOOP901, claimed by sess-other
c19_theirs() {
    c19_repo "$1"
    stuck_lane "$tmp/$1-a" lane/LOOP901-theirs
    mkclaim LOOP901 "$(c19_hu)/sess-other"
}
# c19_mine <name> -- a stuck lane of card LOOP902 (this session's unless a claim says otherwise)
c19_mine() {
    c19_repo "$1"
    stuck_lane "$tmp/$1-c" lane/loop902-mine
}
case_19_other_lane_named() {
    cf=0
    local hu other up
    hu=$(c19_hu); other="$hu/sess-other"
    c19_theirs c19-named${C19_TAG:-}
    # LOOP162: the harness's own id is enough (the default two-conversations-one-clone setup)
    out=$(CLAUDE_CODE_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "under the harness's session id another session's lane does not refuse" 0 "$rc"
    expect_has "it is named" "other-lane: lane/LOOP901-theirs +1" "$out"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "another session's lane does not refuse this session's sweep" 0 "$rc"
    expect_has "it is named in a non-blocking line" "other-lane: lane/LOOP901-theirs +1" "$out"
    expect_has "with the claim holder" "claimed by $other" "$out"
    expect_not "and no refusal" "refused:" "$out"
    up=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp unpushed); rc=$?
    expect_has "unpushed reports that tip as other-lane" "other-lane: lane/LOOP901-theirs +1" "$up"
    expect_not "not as a blocking unpushed line" "unpushed: lane/LOOP901-theirs" "$up"
    expect_eq "and stays non-blocking (rc 0)" 0 "$rc"
    return $cf
}
case_19_holder_unpushed_blocks() {
    cf=0
    c19_theirs c19-holder${C19_TAG:-}
    MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees >/dev/null
    # the record is the clone's, the demotion is the writer's: the holder session itself
    # still sees its own lane as a blocking unpushed line
    up=$(MAXINE_AGENTS_SESSION_ID=sess-other bp unpushed); rc=$?
    expect_has "the holder's own unpushed still blocks on its lane" "unpushed: lane/LOOP901-theirs +1" "$up"
    expect_eq "with rc 1" 1 "$rc"
    return $cf
}
case_19_no_session_id_refuses() {
    cf=0
    c19_theirs c19-nosid${C19_TAG:-}
    # with no explicit session id (the clone's shared nonce) nothing is demoted: the session
    # cannot tell itself from another session of the clone, nor from an id it claimed under
    out=$(bp final --worktrees); rc=$?
    expect_eq "without an explicit session id the sweep refuses" 1 "$rc"
    expect_has "and names the lane" "refused: lane/LOOP901-theirs +1" "$out"
    return $cf
}
case_19_heartbeat_since_demotes() {
    cf=0
    c19_theirs c19-since${C19_TAG:-}
    # a heartbeat re-stamps `at`; the claim's first time rides along as [since:], which counts
    mkclaim LOOP901 "$(c19_hu)/sess-other" 2099-01-01T00:00:00Z " [since:2000-01-01T00:00:00Z]"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a heartbeated claim first made before the branch still demotes" 0 "$rc"
    expect_has "named" "other-lane: lane/LOOP901-theirs +1" "$out"
    return $cf
}
case_19_journal_mapped_lane() {
    cf=0
    c19_repo c19-journal${C19_TAG:-}
    # a lane of another session found through the swarm journal (no card id in the name)
    stuck_lane "$tmp/c19-journal${C19_TAG:-}-b" worktree-agent-x1
    mkclaim LOOP903 "$(c19_hu)/sess-other"
    mkdir -p "$REPO/.git/maxine-agents/swarm/lanes"
    printf '{"card":"LOOP903","branch":"worktree-agent-x1","state":"implementing"}\n' >"$REPO/.git/maxine-agents/swarm/lanes/LOOP903.json"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a journal-mapped lane of another session does not refuse either" 0 "$rc"
    expect_has "it is named too" "other-lane: worktree-agent-x1 +1" "$out"
    return $cf
}
case_19_journal_invalid_byte() {
    cf=0
    c19_repo c19-utf${C19_TAG:-}
    # LOOP236: the journal reader runs in the C locale. Under a UTF-8 locale GNU sed's . and
    # [^"] do not match an invalid byte, so a \377 in the lane's progress made the lookup miss
    # and the other session's lane refused instead of being named.
    local utf="" l
    for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
        if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
    done
    if [ -n "$utf" ]; then
        stuck_lane "$tmp/c19-utf${C19_TAG:-}-j" worktree-agent-j1
        mkclaim LOOP904 "$(c19_hu)/sess-other"
        mkdir -p "$REPO/.git/maxine-agents/swarm/lanes"
        { printf '{"card":"LOOP904","branch":"worktree-agent-j1","state":"implementing","progress":"p\377"}\n'; } >"$REPO/.git/maxine-agents/swarm/lanes/LOOP904.json"
        out=$(export LC_ALL="$utf"; MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
        expect_eq "LOOP236: invalid byte under $utf: a journal-mapped lane of another session does not refuse" 0 "$rc"
        expect_has "LOOP236: invalid byte under $utf: it is named" "other-lane: worktree-agent-j1 +1" "$out"
    else
        echo "note - no UTF-8 locale on this host; skipping the LOOP236 invalid-byte row"
    fi
    return $cf
}
case_19_whole_token_id() {
    cf=0
    c19_theirs c19-token${C19_TAG:-}
    # LOOP90 is not LOOP901: an id is matched as a whole token only
    mkclaim LOOP90 "$(c19_hu)/sess-mine"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a shorter id this session holds does not claim the other lane" 0 "$rc"
    return $cf
}
case_19_own_lane_refuses() {
    cf=0
    c19_theirs c19-own${C19_TAG:-}
    # this session's own lane still refuses
    stuck_lane "$tmp/c19-own${C19_TAG:-}-c" lane/loop902-mine
    mkclaim LOOP902 "$(c19_hu)/sess-mine"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "this session's own lane still refuses" 1 "$rc"
    expect_has "and names it" "refused: lane/loop902-mine +1" "$out"
    expect_has "the other lane is still non-blocking" "other-lane: lane/LOOP901-theirs" "$out"
    return $cf
}
case_19_nonce_claim_refuses() {
    cf=0
    c19_mine c19-nonce${C19_TAG:-}
    # ...and so it does when the session id drifted from the one that claimed (the clone's nonce)
    mkdir -p "$REPO/.git/maxine-agents"; echo nonce42 >"$REPO/.git/maxine-agents/session-nonce"
    mkclaim LOOP902 "$(c19_hu)/nonce42"
    out=$(CLAUDE_SESSION_ID=drifted bp final --worktrees); rc=$?
    expect_eq "a lane claimed under the clone's nonce refuses under a drifted session id" 1 "$rc"
    expect_has "named" "refused: lane/loop902-mine +1" "$out"
    return $cf
}
case_19_other_host_refuses() {
    cf=0
    c19_mine c19-host${C19_TAG:-}
    # ...and when the holder is another host (a reclaim, or a drifted host name)
    mkclaim LOOP902 "elsewhere/agent/sess-x"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a holder of another host does not demote the lane" 1 "$rc"
    return $cf
}
case_19_newer_claim_refuses() {
    cf=0
    c19_mine c19-newer${C19_TAG:-}
    # ...and when the claim is newer than the branch (this session's lane, card reclaimed)
    mkclaim LOOP902 "$(c19_hu)/sess-other" 2099-01-01T00:00:00Z ""
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a claim newer than the branch does not demote the lane" 1 "$rc"
    expect_has "named" "refused: lane/loop902-mine +1" "$out"
    return $cf
}
case_19_expired_claim_refuses() {
    cf=0
    c19_mine c19-expired${C19_TAG:-}
    # ...and when the claim's lease ran out (a dead session; this one may have taken over)
    mkclaim LOOP902 "$(c19_hu)/sess-other" 2000-01-02T00:00:00Z
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "an expired claim does not demote the lane" 1 "$rc"
    return $cf
}
case_19_malformed_claim_time_refuses() {
    cf=0
    c19_mine c19-malformed${C19_TAG:-}
    # ...and when the claim's first time is malformed (parseable by date, not claim-card's shape)
    mkclaim LOOP902 "$(c19_hu)/sess-other" "" " [since:2000-1-1T0:0:0Z]"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a malformed claim time does not demote the lane" 1 "$rc"
    up=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp unpushed)
    expect_has "this session's own lane stays a blocking unpushed line" "unpushed: lane/loop902-mine +1" "$up"
    return $cf
}
case_19_non_card_claims_demote_nothing() {
    cf=0
    c19_repo c19-noncard${C19_TAG:-}
    local other; other="$(c19_hu)/sess-other"
    # a claim id that is not a card id (a reserved word, a number, another prefix) demotes nothing
    stuck_lane "$tmp/c19-noncard${C19_TAG:-}-e" fix/null-deref
    mkclaim fix "$other"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a claim on a non-card id does not demote a branch" 1 "$rc"
    expect_has "named" "refused: fix/null-deref +1" "$out"
    drop_lane "$tmp/c19-noncard${C19_TAG:-}-e" fix/null-deref
    stuck_lane "$tmp/c19-noncard${C19_TAG:-}-f" release/v2-notes
    mkclaim v2 "$other"
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "a claim on an id outside cardPrefixes does not demote a branch" 1 "$rc"
    expect_has "named" "refused: release/v2-notes +1" "$out"
    return $cf
}
case_19_unclaimed_and_named() {
    cf=0
    c19_theirs c19-unclaimed${C19_TAG:-}
    # a lane tied to no claimed card is this session's (nothing proves otherwise)
    stuck_lane "$tmp/c19-unclaimed${C19_TAG:-}-d" lane/LOOP999-unclaimed
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final --worktrees); rc=$?
    expect_eq "an unclaimed lane still refuses" 1 "$rc"
    expect_has "and names it" "refused: lane/LOOP999-unclaimed +1" "$out"
    drop_lane "$tmp/c19-unclaimed${C19_TAG:-}-d" lane/LOOP999-unclaimed
    # naming another session's lane is this session's ask: it refuses
    out=$(MAXINE_AGENTS_SESSION_ID=sess-mine bp final lane/LOOP901-theirs); rc=$?
    expect_eq "a named lane of another session refuses" 1 "$rc"
    expect_has "with a refused: line" "refused: lane/LOOP901-theirs +1" "$out"
    no_force_ever; expect "no push ever carried a force flag" $?
    return $cf
}

run_case() { # <label> <function>
    "$2"; report "$1" $?
}
PROBE_N=0
probe() { # <label> <function>  -- the case must go RED against the mutated plugin
    local keep="$PR" quiet
    PR="$MUT"
    PROBE_N=$((PROBE_N + 1)); C19_TAG="-mut-$PROBE_N" # a fresh fixture per probe run
    quiet=$("$2" 2>&1)
    local r=$?
    PR="$keep"; C19_TAG=""
    if [ "$r" -ne 0 ]; then report "probe $1" 0; else report "probe $1: the case stayed green without the guard" 1; fi
}
probe_control() { # <label> <function> -- the same probe path against the UNMUTATED plugin: must stay green
    local keep="$PR" quiet
    PROBE_N=$((PROBE_N + 1)); C19_TAG="-mut-$PROBE_N"
    # shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the status
    quiet=$("$2" 2>&1)
    local r=$?
    PR="$keep"; C19_TAG=""
    if [ "$r" -eq 0 ]; then report "probe control $1" 0; else report "probe control $1: the unmutated case went red through the probe path" 1; fi
}
mutant() { # <name> <relative file> <sed-expr> -> MUT
    MUT="$tmp/mut-$1"
    rm -rf "${MUT:?}"; mkdir -p "$MUT"
    cp -R "$REAL_PLUGIN"/. "$MUT"/
    sed "$3" "$REAL_PLUGIN/$2" >"$MUT/$2.new" && mv "$MUT/$2.new" "$MUT/$2"
    chmod +x "$MUT/$2"
    if cmp -s "$REAL_PLUGIN/$2" "$MUT/$2"; then echo "FAIL - mutant $1 changed nothing" >&2; fail=$((fail + 1)); fi
}

[ -x "$PR/scripts/branch-push.sh" ] && [ -x "$PR/scripts/kanban-recovery.sh" ]; report "plugin copy under test exists" $?
[ -x "$PR/scripts/handoff-note.sh" ]; report "scripts/handoff-note.sh exists and is executable" $?

run_case "1 handoff: the branch is pushed, THEN the card is posted with the URL and compare link" case_handoff_pushes_then_posts
run_case "2 final <branch>: push, ok line with url= and compare=" case_final_named_pushes_with_links
run_case "3 final --worktrees: only work after the baseline; a named branch lifts the baseline hold" case_final_sweep_and_baseline
run_case "4 the default / a protected branch is never pushed" case_default_and_protected_never
run_case "5 a non-fast-forward is reported, never forced; no force flag ever" case_never_force_nonff_reported
run_case "6 an auth or offline failure leaves the work in place and says so" case_failure_leaves_work
run_case "7 branchPush.localOnly: skipped and named, timer honours it" case_local_only
run_case "8 handoff refuses on a push failure, names branch + count, posts nothing" case_handoff_refuses_on_push_failure
run_case "9 handoff publishes sibling worktree branches; one that cannot be pushed refuses" case_handoff_sweeps_other_worktrees
run_case "10 handoff of a local-only branch says NOT pushed" case_handoff_local_only_named
run_case "11 escalate-card publishes its WIP branch first" case_escalate
run_case "12 handoff-note.sh pushes, then posts through gh" case_handoff_note
run_case "13 pull-mode off publishes the session's branches" case_pull_stop
run_case "14 Stop hook: listed in pull-mode off, blocks in pull-mode on, bounded by the cap" case_stop_hook
run_case "15 Stop hook: local-only never blocks" case_stop_hook_local_only
run_case "16 a branch the remote deleted after a merge is not unpushed and not pushed back" case_deleted_after_merge_not_republished
run_case "16b a named branch the remote fast-forward-merged and deleted is not re-created" case_named_ff_merged_deleted_not_recreated
run_case "16c a named branch merged by hand and deleted is not re-created" case_named_merged_by_hand_not_recreated
run_case "16d a named branch with no commits of its own is still published" case_named_empty_branch_published
run_case "17 handoff-note.sh: branch arguments are passed literally; the body goes through mktemp" case_handoff_note_args_and_tmp
run_case "18 a timer-pushed tip whose remote branch was deleted unmerged says remote-deleted, never blocks, never pushes" case_deleted_unmerged_says_so
run_case "19a final --worktrees: another session's lane is named, not refused" case_19_other_lane_named
run_case "19b final --worktrees: the holder's own unpushed still blocks" case_19_holder_unpushed_blocks
run_case "19c final --worktrees: no explicit session id: the sweep refuses" case_19_no_session_id_refuses
run_case "19d final --worktrees: a heartbeated claim (since) still demotes" case_19_heartbeat_since_demotes
run_case "19e final --worktrees: a journal-mapped lane of another session is named" case_19_journal_mapped_lane
run_case "19f final --worktrees: LOOP236: invalid byte in the journal" case_19_journal_invalid_byte
run_case "19g final --worktrees: a shorter id is not a whole-token match" case_19_whole_token_id
run_case "19h final --worktrees: this session's own lane still refuses" case_19_own_lane_refuses
run_case "19i final --worktrees: a lane claimed under the clone's nonce refuses" case_19_nonce_claim_refuses
run_case "19j final --worktrees: a holder of another host does not demote" case_19_other_host_refuses
run_case "19k final --worktrees: a claim newer than the branch does not demote" case_19_newer_claim_refuses
run_case "19l final --worktrees: an expired claim does not demote" case_19_expired_claim_refuses
run_case "19m final --worktrees: a malformed claim time does not demote" case_19_malformed_claim_time_refuses
run_case "19n final --worktrees: a non-card or out-of-prefix claim id demotes nothing" case_19_non_card_claims_demote_nothing
run_case "19o final --worktrees: an unclaimed lane refuses; a named lane of another session refuses; no force" case_19_unclaimed_and_named

# --- mutation probes: one guard removed, the case must go red ---------------------------------
# both guards stop the re-creation (LOOP157's catches any merged tip), so the 16b probe drops both
mutant timerpublishedmerged scripts/branch-push.sh '/# GUARD:timerpublishedmerged$/,+3d; /# GUARD:mergednotrecreated$/,+3d'
probe "named final without the merged-and-deleted guards (case 16b goes red)" case_named_ff_merged_deleted_not_recreated
mutant mergednotrecreated scripts/branch-push.sh '/# GUARD:mergednotrecreated$/,+3d'
probe "named final without the merged-by-hand guard (case 16c goes red)" case_named_merged_by_hand_not_recreated
mutant mergednoreflog scripts/branch-push.sh 's/\[ -n "\$created" \] && \[ "\$created" != "\$sha" \] && //'
probe "the merged guard without its own-commits clause (case 16d goes red)" case_named_empty_branch_published
mutant handoffpush scripts/kanban-recovery.sh '/# GUARD:handoffpush$/d'
probe "handoff without the final push (case 1 goes red)" case_handoff_pushes_then_posts
mutant notepush scripts/handoff-note.sh '/# GUARD:notepush$/d'
probe "handoff-note without the final push (case 12 goes red)" case_handoff_note
mutant escalatepush scripts/escalate-card.sh '/# GUARD:escalatepush$/d'
probe "escalate-card without the final push (case 11 goes red)" case_escalate
mutant localonlyfinal scripts/branch-push.sh '/# GUARD:localonlyfinal$/,+3d'
probe "final ignoring branchPush.localOnly (case 7 goes red)" case_local_only
mutant localonlyskip scripts/branch-push.sh '/# GUARD:localonlyskip$/,+3d'
probe "timer ignoring branchPush.localOnly (case 7 goes red)" case_local_only
mutant finalprotected scripts/branch-push.sh '/# GUARD:finalprotected$/,+3d'
probe "final without the protected/default refusal (case 4 goes red)" case_default_and_protected_never
mutant timerpublished scripts/branch-push.sh '/# GUARD:timerpublished$/,+12d'
probe "final pushing a tip the timer already pushed (case 16 goes red)" case_deleted_after_merge_not_republished
mutant unpushedblock hooks/check-still-actionable.sh 's/\[ -n "\$_csa_unpushed_lines" \] \&\& has_unpushed=1.*/true/'
probe "hook that only lists unpushed branches (case 14 goes red)" case_stop_hook
probe_control "an unmutated sub-case stays green through the probe path (case 19h)" case_19_own_lane_refuses
mutant ownlane scripts/branch-push.sh 's/) return 1 ;; # GUARD:ownlane$/) ;;/'
probe "a lane of a card this session holds demoted to other-lane (case 19h goes red)" case_19_own_lane_refuses
mutant envid scripts/branch-push.sh '/# GUARD:envid$/d'
probe "demoting under the clone's shared nonce (case 19c goes red)" case_19_no_session_id_refuses
mutant otherfor scripts/branch-push.sh 's/ \&\& \[ "\$R_OTHER_FOR" = "\$me" \]; then # GUARD:otherfor/; then # GUARD:otherfor/'
probe "unpushed demoting for a session that did not decide it (case 19b goes red)" case_19_holder_unpushed_blocks
mutant noncesid scripts/branch-push.sh '/# GUARD:noncesid$/d'
probe "the clone's nonce not read as this session (case 19i goes red)" case_19_nonce_claim_refuses
mutant otherhost scripts/branch-push.sh 's/\*) return 1 ;; # GUARD:otherhost/*) ;; # GUARD:otherhost/'
probe "a holder of another host demotes (case 19j goes red)" case_19_other_host_refuses
mutant isiso scripts/branch-push.sh 's/^is_iso() {$/is_iso() { return 0/'
probe "a malformed claim time counted (case 19m goes red)" case_19_malformed_claim_time_refuses
mutant liveclaim scripts/branch-push.sh 's/|| continue # GUARD:liveclaim$/|| : # GUARD:liveclaim/'
probe "an expired or malformed claim counted (case 19l goes red)" case_19_expired_claim_refuses
# (the guard's `if` goes, its assignment stays: a deleted assignment leaves the variable unset, which
# bash 4.3+ under set -u aborts on, so the case stayed green there for the wrong reason)
mutant createdafter scripts/branch-push.sh '/# GUARD:createdafter/{n;n;d;}'
probe "a claim newer than the branch demotes (case 19k goes red)" case_19_newer_claim_refuses
mutant remotedeleted scripts/branch-push.sh 's/^remote_deleted_unmerged() {$/remote_deleted_unmerged() { return 1/'
probe "remote-deleted never reported (case 18 goes red)" case_deleted_unmerged_says_so

# --- nothing left running -----------------------------------------------------------------
left=$(ps -eo command 2>/dev/null | grep -F "branch-push.sh loop" | grep -F "$tmp" | grep -v grep || true)
[ -z "$left" ]; report "no branch-push loop is left running" $?

echo "check-handoff-push: $fail failed"
[ "$fail" -eq 0 ] && exit 0
exit 1
