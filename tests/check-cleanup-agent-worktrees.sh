#!/bin/bash
# tests/check-cleanup-agent-worktrees.sh -- selftest for
# plugins/maxine-agents/hooks/cleanup-agent-worktrees.sh (LOOP6, SubagentStop).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/cleanup-agent-worktrees.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-cleanup-agent-wt-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
        [ ! -f "$tmp/last-run" ] || sed 's/^/    /' "$tmp/last-run" >&2
    fi
}
# recorded <name> <command>: writes $tmp/<name>, which runs the command and keeps what it saw (exit code, output, the
# repository's sweep log) in $tmp/last-run, printed by a failing row.
recorded() {
    cat > "$tmp/$1" <<WRAPEOF
#!/bin/bash
log="\$(cd "\$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd -P)/.claude/.subagentstop.log"
f="$tmp/run.\$\$"
"$2" "\$@" > "\$f.out" 2> "\$f.err"
rc=\$?
cat "\$f.out"
cat "\$f.err" >&2
{ echo "last run: ${2##*/} \$* (exit \$rc)"; echo "output:"; cat "\$f.out" "\$f.err"; echo "log:"; tail -n 20 "\$log" 2>/dev/null; } > "\$f"
mv "\$f" "$tmp/last-run"
exit "\$rc"
WRAPEOF
    chmod +x "$tmp/$1"
}

[ -x "$hook" ] || report "cleanup-agent-worktrees.sh is executable" 1
recorded hook "$hook"; hook="$tmp/hook"

# ===========================================================================
# 1. On-switch: no maxine-agents.json -> exit 0, zero output, no worktree touched.
# ===========================================================================
work="$tmp/work"
make_fixture_repo "$work"
mkdir -p "$work/.claude/worktrees"
git -C "$work" worktree add -q -b worktree-agent-q1 "$work/.claude/worktrees/agent-q1" >/dev/null 2>&1
out=$(printf '{"agent_id":"q1"}' | (cd "$work" && "$hook") 2>&1)
rc=$?
report "on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"
report "on-switch: worktree left untouched" "$([ -d "$work/.claude/worktrees/agent-q1" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. Scoped teardown: agent_id in the payload matches a live worktree ->
#    it is removed; uncommitted work is snapshotted (branch survives) and
#    a termination record is written.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
wt2="$work2/.claude/worktrees/agent-q2"
git -C "$work2" worktree add -q -b worktree-agent-q2 "$wt2" >/dev/null 2>&1
echo "uncommitted" > "$wt2/dirty.txt"

out=$(printf '{"agent_id":"q2"}' | (cd "$work2" && "$hook") 2>&1)
rc=$?
report "scoped teardown: exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "scoped teardown: worktree dir removed" "$([ ! -d "$wt2" ] && echo 0 || echo 1)"
git -C "$work2" rev-parse --verify -q worktree-agent-q2 >/dev/null 2>&1
report "scoped teardown: branch SURVIVES (recovery net)" "$?"
git -C "$work2" log -1 --format=%s worktree-agent-q2 2>/dev/null | grep -q "auto-snapshot"
report "scoped teardown: tip is a WIP auto-snapshot commit (dirty.txt was captured)" "$?"
report "scoped teardown: termination JSONL written" "$([ -f "$work2/.claude/.agent-terminations.jsonl" ] && echo 0 || echo 1)"
grep -q '"agent":"agent-q2"' "$work2/.claude/.agent-terminations.jsonl" 2>/dev/null
report "scoped teardown: termination record names the right agent" "$?"

# ===========================================================================
# 3. A DIFFERENT sibling agent's worktree is left completely alone.
# ===========================================================================
work3="$tmp/work3"
make_fixture_repo "$work3" '{"enabled": true}'
wt3a="$work3/.claude/worktrees/agent-a"
wt3b="$work3/.claude/worktrees/agent-b"
git -C "$work3" worktree add -q -b worktree-agent-a "$wt3a" >/dev/null 2>&1
git -C "$work3" worktree add -q -b worktree-agent-b "$wt3b" >/dev/null 2>&1
out=$(printf '{"agent_id":"a"}' | (cd "$work3" && "$hook") 2>&1)
report "sibling isolation: stopped agent's worktree removed" "$([ ! -d "$wt3a" ] && echo 0 || echo 1)"
report "sibling isolation: sibling's worktree untouched" "$([ -d "$wt3b" ] && echo 0 || echo 1)"

# ===========================================================================
# 4. No-id stop: a FRESH agent worktree (well within REAP_STALE_HOURS) is
#    left in place -- never swept on an unidentifiable stop.
# ===========================================================================
work4="$tmp/work4"
make_fixture_repo "$work4" '{"enabled": true}'
wt4="$work4/.claude/worktrees/agent-fresh"
git -C "$work4" worktree add -q -b worktree-agent-fresh "$wt4" >/dev/null 2>&1
out=$(printf '{}' | (cd "$work4" && "$hook") 2>&1)
report "no-id stop: a fresh worktree is left in place" "$([ -d "$wt4" ] && echo 0 || echo 1)"

# ===========================================================================
# 5. No-id stop: a STALE agent worktree (both branch-tip age and dir mtime
#    older than REAP_STALE_HOURS) IS reaped.
# ===========================================================================
work5="$tmp/work5"
make_fixture_repo "$work5" '{"enabled": true}'
wt5="$work5/.claude/worktrees/agent-stale"
git -C "$work5" worktree add -q -b worktree-agent-stale "$wt5" >/dev/null 2>&1
out=$(printf '{}' | (cd "$work5" && REAP_STALE_HOURS=0 "$hook") 2>&1)
report "no-id stop: a stale worktree (REAP_STALE_HOURS=0) IS reaped" "$([ ! -d "$wt5" ] && echo 0 || echo 1)"

# ===========================================================================
# 6. worktree.root is config-driven, not hardcoded.
# ===========================================================================
work6="$tmp/work6"
make_fixture_repo "$work6" '{"enabled": true, "worktree": {"root": ".claude/agents"}}'
wt6="$work6/.claude/agents/agent-c1"
mkdir -p "$work6/.claude/agents"
git -C "$work6" worktree add -q -b worktree-agent-c1 "$wt6" >/dev/null 2>&1
out=$(printf '{"agent_id":"c1"}' | (cd "$work6" && "$hook") 2>&1)
report "worktree.root: custom root is honored (worktree removed)" "$([ ! -d "$wt6" ] && echo 0 || echo 1)"

# ===========================================================================
# 7. A stop that carries agent id A also sweeps a STALE agent-B worktree
#    (tip commit and directory backdated past REAP_STALE_HOURS), while a
#    fresh sibling stays.
# ===========================================================================
work7="$tmp/work7"
make_fixture_repo "$work7" '{"enabled": true}'
wt7a="$work7/.claude/worktrees/agent-a7"
wt7b="$work7/.claude/worktrees/agent-b7"
wt7c="$work7/.claude/worktrees/agent-c7"
git -C "$work7" worktree add -q -b worktree-agent-a7 "$wt7a" >/dev/null 2>&1
git -C "$work7" worktree add -q -b worktree-agent-b7 "$wt7b" >/dev/null 2>&1
git -C "$work7" worktree add -q -b worktree-agent-c7 "$wt7c" >/dev/null 2>&1
GIT_COMMITTER_DATE="2000-01-01T00:00:00Z" GIT_AUTHOR_DATE="2000-01-01T00:00:00Z" \
    git -C "$wt7b" commit -q --allow-empty -m "old work" >/dev/null 2>&1
touch -t 200001010000 "$wt7b"
out=$(printf '{"agent_id":"a7"}' | (cd "$work7" && "$hook") 2>&1)
report "id A: agent A's own worktree removed" "$([ ! -d "$wt7a" ] && echo 0 || echo 1)"
report "id A: the stale agent-B worktree is swept too" "$([ ! -d "$wt7b" ] && echo 0 || echo 1)"
report "id A: a fresh sibling agent worktree is kept" "$([ -d "$wt7c" ] && echo 0 || echo 1)"
grep -q "removed (stale agent): .*agent-b7" "$work7/.claude/.subagentstop.log" 2>/dev/null
report "id A: the sweep logs the stale removal" "$?"

# ===========================================================================
# 8. A git without `worktree list -z` (older than 2.36): the stopped agent's worktree is still torn down. A git that
#    cannot list at all: nothing is removed, the orphan reaper included, and the log says so once.
# ===========================================================================
realgit=$(command -v git)
make_git_wrapper() {
    mkdir -p "$1"
    cat > "$1/git" <<WRAPEOF
#!/bin/sh
case "\$*" in
    ($2) echo "error: unknown switch" >&2; exit 129 ;;
esac
exec "$realgit" "\$@"
WRAPEOF
    chmod +x "$1/git"
}
make_git_wrapper "$tmp/bin-nz" '*"worktree list"*-z*'
make_git_wrapper "$tmp/bin-nolist" '*"worktree list"*'
work8="$tmp/work8"
make_fixture_repo "$work8" '{"enabled": true}'
wt8="$work8/.claude/worktrees/agent-q8"
git -C "$work8" worktree add -q -b worktree-agent-q8 "$wt8" >/dev/null 2>&1
echo "uncommitted" > "$wt8/dirty.txt"
out=$(printf '{"agent_id":"q8"}' | (cd "$work8" && PATH="$tmp/bin-nz:$PATH" "$hook") 2>&1)
report "git without -z: the stopped agent's worktree is removed" "$([ ! -d "$wt8" ] && echo 0 || echo 1)"
git -C "$work8" log -1 --format=%s worktree-agent-q8 2>/dev/null | grep -q "auto-snapshot"
report "git without -z: its uncommitted work is snapshotted first" "$?"
wt8b="$work8/.claude/worktrees/agent-q9"
git -C "$work8" worktree add -q -b worktree-agent-q9 "$wt8b" >/dev/null 2>&1
echo "uncommitted" > "$wt8b/dirty.txt"
out=$(printf '{"agent_id":"q9"}' | (cd "$work8" && PATH="$tmp/bin-nolist:$PATH" "$hook") 2>&1)
report "git that cannot list: the stopped agent's worktree is kept" "$([ -f "$wt8b/dirty.txt" ] && echo 0 || echo 1)"
report "git that cannot list: the log says so once" \
    "$([ "$(grep -c "kept: cannot list worktrees" "$work8/.claude/.subagentstop.log" 2>/dev/null)" = 1 ] && echo 0 || echo 1)"

# ===========================================================================
# 9. The teardown never writes outside the stopped agent's own worktree, never while another process holds its lock,
#    and keeps it when the snapshot cannot commit.
# ===========================================================================
work9="$tmp/work9"
make_fixture_repo "$work9" '{"enabled": true}'
wt9g="$work9/.claude/worktrees/agent-g9"
# A registered agent-* directory whose .git is gone is not a worktree any more: once git drops its registration the
# orphan reaper deletes it; nothing is committed anywhere and no line calls it kept.
no_git_case() {
    local label="$1" wt="$2" id="$3" main idx st tip
    git -C "$work9" worktree add -q -b "worktree-${wt##*/}" "$wt" >/dev/null 2>&1
    printf 'agent work\n' > "$wt/work.txt"
    rm -f "${wt:?}/.git"
    main=$(git -C "$work9" rev-parse HEAD)
    tip=$(git -C "$work9" rev-parse "worktree-${wt##*/}")
    st=$(git -C "$work9" status --porcelain | grep -v ' \.claude/')
    idx=$(cksum < "$work9/.git/index")
    out=$(printf '{"agent_id":"%s"}' "$id" | (cd "$work9" && "$hook") 2>&1)
    report "$label: the directory is gone" "$([ ! -e "$wt" ] && echo 0 || echo 1)"
    sed -n 's/.*reaped orphan: //p' "$work9/.claude/.subagentstop.log" 2>/dev/null | grep -qxF "$wt"
    report "$label: the log says the orphan reaper deleted it" "$?"
    grep -qF "kept: $wt " "$work9/.claude/.subagentstop.log" 2>/dev/null
    report "$label: no log line calls it kept" "$([ $? -ne 0 ] && echo 0 || echo 1)"
    report "$label: the main checkout's branch tip, index and status are unchanged" \
        "$([ "$(git -C "$work9" rev-parse HEAD)" = "$main" ] && [ "$(cksum < "$work9/.git/index")" = "$idx" ] \
            && [ "$(git -C "$work9" status --porcelain | grep -v ' \.claude/')" = "$st" ] && echo 0 || echo 1)"
    report "$label: the agent's own branch tip is unchanged" \
        "$([ -n "$tip" ] && [ "$(git -C "$work9" rev-parse "worktree-${wt##*/}")" = "$tip" ] && echo 0 || echo 1)"
    grep -F "\"agent\":\"${wt##*/}\"" "$work9/.claude/.agent-terminations.jsonl" 2>/dev/null \
        | grep -qvF '"snapshot":"none"'
    report "$label: no termination record names a snapshot" "$([ $? -ne 0 ] && echo 0 || echo 1)"
}
printf 'owner new\n' > "$work9/owner-new.txt"
no_git_case "no .git in the stopped agent's worktree" "$wt9g" g9
no_git_case "no .git in a fresh agent worktree, another agent stopped" "$work9/.claude/worktrees/agent-n9" zz9
git -C "$work9" status --porcelain | grep -qx '?? owner-new.txt'
report "no .git: the main checkout's file is still uncommitted" "$?"

wt9l="$work9/.claude/worktrees/agent-l9"
git -C "$work9" worktree add -q -b worktree-agent-l9 "$wt9l" >/dev/null 2>&1
echo "uncommitted" > "$wt9l/dirty.txt"
tip9l=$(git -C "$work9" rev-parse worktree-agent-l9)
mkdir "$(git -C "$wt9l" rev-parse --absolute-git-dir)/devloop-sweep.lock"
out=$(printf '{"agent_id":"l9"}' | (cd "$work9" && "$hook") 2>&1)
report "lock held: the stopped agent's worktree is kept with its file" \
    "$([ -f "$wt9l/dirty.txt" ] && echo 0 || echo 1)"
report "lock held: no commit on the stopped agent's branch" \
    "$([ "$(git -C "$work9" rev-parse worktree-agent-l9)" = "$tip9l" ] && echo 0 || echo 1)"
grep -qF "kept: $wt9l — another sweep is working on it" "$work9/.claude/.subagentstop.log" 2>/dev/null
report "lock held: the log says why" "$?"

wt9i="$work9/.claude/worktrees/agent-i9"
git -C "$work9" worktree add -q -b worktree-agent-i9 "$wt9i" >/dev/null 2>&1
echo "unsaved" > "$wt9i/unsaved.txt"
i9_admin=$(git -C "$wt9i" rev-parse --absolute-git-dir)
: > "$i9_admin/index.lock"
out=$(printf '{"agent_id":"i9"}' | (cd "$work9" && "$hook") 2>&1)
report "index.lock held: the stopped agent's worktree and its file survive" "$([ -f "$wt9i/unsaved.txt" ] && echo 0 || echo 1)"
grep -qF "kept: $wt9i — snapshot commit failed" "$work9/.claude/.subagentstop.log" 2>/dev/null
report "index.lock held: the log says the snapshot commit failed" "$?"
grep -q '"agent":"agent-i9"' "$work9/.claude/.agent-terminations.jsonl" 2>/dev/null
report "index.lock held: no termination record claims a snapshot" "$([ $? -ne 0 ] && echo 0 || echo 1)"
rm -f "${i9_admin:?}/index.lock"

# ===========================================================================
# 10. A teardown that keeps the stopped agent releases its lock before the sweep claims another worktree.
# ===========================================================================
work10="$tmp/work10"
make_fixture_repo "$work10" '{"enabled": true}'
wt10a="$work10/.claude/worktrees/agent-a10"
wt10b="$work10/.claude/worktrees/agent-b10"
git -C "$work10" worktree add -q -b worktree-agent-a10 "$wt10a" >/dev/null 2>&1
git -C "$work10" worktree add -q -b worktree-agent-b10 "$wt10b" >/dev/null 2>&1
echo "unsaved" > "$wt10a/unsaved.txt"
a10_admin=$(git -C "$wt10a" rev-parse --absolute-git-dir)
: > "$a10_admin/index.lock"
GIT_COMMITTER_DATE="2000-01-01T00:00:00Z" GIT_AUTHOR_DATE="2000-01-01T00:00:00Z" \
    git -C "$wt10b" commit -q --allow-empty -m "old work" >/dev/null 2>&1
touch -t 200001010000 "$wt10b"
out=$(printf '{"agent_id":"a10"}' | (cd "$work10" && "$hook") 2>&1)
report "teardown keeps A: A's worktree is kept" "$([ -f "$wt10a/unsaved.txt" ] && echo 0 || echo 1)"
report "teardown keeps A: A's lock is released" "$([ -d "$a10_admin" ] && [ ! -e "$a10_admin/devloop-sweep.lock" ] && echo 0 || echo 1)"
report "teardown keeps A: the stale clean B is removed" "$([ ! -d "$wt10b" ] && echo 0 || echo 1)"
rm -f "${a10_admin:?}/index.lock"

# ===========================================================================
# 11. The snapshot never commits a secret-shaped line: the plugin's own scan (risk-tier.sh classify) judges the
#     snapshot; a hit, or a scan that cannot run, undoes it and keeps the worktree. An allowed path is saved.
# ===========================================================================
work11="$tmp/work11"
make_fixture_repo "$work11" '{"enabled": true}'
secret_case() {
    local label="$1" id="$2" rel="$3" binpath="$4" why="$5" wt tip
    wt="$work11/.claude/worktrees/agent-$id"
    git -C "$work11" worktree add -q -b "worktree-agent-$id" "$wt" >/dev/null 2>&1
    mkdir -p "$(dirname "$wt/$rel")"
    printf 'aws_key = %s%s\n' AKIA ABCDEFGHIJKLMNOP > "$wt/$rel"
    tip=$(git -C "$work11" rev-parse "worktree-agent-$id")
    out=$(printf '{"agent_id":"%s"}' "$id" | (cd "$work11" && PATH="$binpath" "$hook") 2>&1)
    report "$label: the branch tip is unchanged" \
        "$([ -n "$tip" ] && [ "$(git -C "$work11" rev-parse "worktree-agent-$id")" = "$tip" ] && echo 0 || echo 1)"
    report "$label: the file is still on disk, uncommitted" \
        "$([ -f "$wt/$rel" ] && git -C "$wt" status --porcelain -z --untracked-files=all | tr '\0' '\n' | grep -qxF "?? $rel" && echo 0 || echo 1)"
    grep -qF "kept: $wt — $why, not committed" "$work11/.claude/.subagentstop.log" 2>/dev/null
    report "$label: the log says why" "$?"
    grep -q "\"agent\":\"agent-$id\"" "$work11/.claude/.agent-terminations.jsonl" 2>/dev/null
    report "$label: no termination record" "$([ $? -ne 0 ] && echo 0 || echo 1)"
}
secret_case "secret-shaped untracked file" s11 creds.cfg "$PATH" "secret-shaped content"
secret_case "a path that spells secrets=0" p11 "creds secrets=0 x.cfg" "$PATH" "secret-shaped content"
make_git_wrapper "$tmp/bin-nodiff" '*"diff --numstat"*'
secret_case "secret scan cannot run" f11 notes.txt "$tmp/bin-nodiff:$PATH" "secret scan could not run"
wt11a="$work11/.claude/worktrees/agent-a11"
git -C "$work11" worktree add -q -b worktree-agent-a11 "$wt11a" >/dev/null 2>&1
mkdir -p "$wt11a/tests"
printf 'aws_key = %s%s\n' AKIA ABCDEFGHIJKLMNOP > "$wt11a/tests/creds.cfg"
out=$(printf '{"agent_id":"a11"}' | (cd "$work11" && "$hook") 2>&1)
report "secret under risk.secretAllowPaths: the worktree is removed" "$([ ! -d "$wt11a" ] && echo 0 || echo 1)"
git -C "$work11" show --name-only --format=%s worktree-agent-a11 2>/dev/null | grep -qx 'tests/creds.cfg'
report "secret under risk.secretAllowPaths: the snapshot holds the file" "$?"

# ===========================================================================
# 12. The orphan reaper deletes only inside the repository: a worktree.root that resolves outside it (a parent path, an
#     absolute path, a symlink that leads out) keeps every agent-* directory there and logs one kept line. Inside, an
#     unregistered agent-* directory with no .git is deleted without committing the main checkout's uncommitted file.
# ===========================================================================
outside_case() {
    local label="$1" root="$2" out_dir="$3" work="$4" n
    mkdir -p "${out_dir:?}/agent-x"
    printf 'sibling project\n' > "${out_dir:?}/agent-x/keep.txt"
    out=$(printf '{}' | (cd "$work" && "$hook") 2>&1)
    report "$label: the agent-x directory outside the repository is untouched" \
        "$([ -f "$out_dir/agent-x/keep.txt" ] && echo 0 || echo 1)"
    n=$(grep -c "kept: worktree.root .* is outside the repository" "$work/.claude/.subagentstop.log" 2>/dev/null)
    report "$label: the log has one kept line ($root)" "$([ "$n" = 1 ] && echo 0 || echo 1)"
}
mkdir -p "$tmp/p12"
work12a="$tmp/p12/work"
make_fixture_repo "$work12a" '{"enabled": true, "worktree": {"root": ".."}}'
outside_case "root .." ".." "$tmp/p12" "$work12a"
work12b="$tmp/work12b"
make_fixture_repo "$work12b" "{\"enabled\": true, \"worktree\": {\"root\": \"$tmp/out12b\"}}"
outside_case "absolute root" "$tmp/out12b" "$tmp/out12b" "$work12b"
work12c="$tmp/work12c"
make_fixture_repo "$work12c" '{"enabled": true, "worktree": {"root": ".claude/link"}}'
mkdir -p "$tmp/out12c" "$work12c/.claude"
ln -s "$tmp/out12c" "$work12c/.claude/link"
outside_case "symlinked root" ".claude/link" "$tmp/out12c" "$work12c"

inside_case() {
    local label="$1" cfg="$2" rel="$3" work="$4"
    make_fixture_repo "$work" "$cfg"
    mkdir -p "$work/$rel/agent-o"
    printf 'orphan\n' > "$work/$rel/agent-o/f.txt"
    printf 'owner new\n' > "$work/owner-new.txt"
    out=$(printf '{}' | (cd "$work" && "$hook") 2>&1)
    report "$label: the unregistered agent-o directory is deleted" "$([ ! -e "$work/$rel/agent-o" ] && echo 0 || echo 1)"
    git -C "$work" status --porcelain | grep -qx '?? owner-new.txt'
    report "$label: the main checkout's file is still uncommitted" "$?"
}
inside_case "default root" '{"enabled": true}' .claude/worktrees "$tmp/work12d"
inside_case "custom root inside" '{"enabled": true, "worktree": {"root": "build/wt"}}' build/wt "$tmp/work12e"

if [ "$fail" -eq 0 ]; then
    echo "check-cleanup-agent-worktrees: ok"
    exit 0
fi
echo "check-cleanup-agent-worktrees: $fail check(s) FAILED" >&2
exit 1
