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
# orphan reaper sets it aside in the trash; nothing is committed anywhere and no line calls it kept.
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
    report "$label: the directory is in the trash with its file" "$(yes_if in_trash "$work9" "${wt##*/agent-}" work.txt)"
    report "$label: the log says the orphan reaper set it aside" "$(yes_if log_has "$work9" "set aside orphan: $wt — ")"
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
# has <repo> <id> <file>: the agent directory still holds the file. in_trash <repo> <id> <file>: it was renamed, whole,
# to one entry of the trash named <directory>.<epoch seconds>.
has() { [ -f "$1/.claude/worktrees/agent-$2/$3" ]; }
in_trash() {
    set -- "$1/.claude/worktrees/agent-$2" "$3" "$1/.claude/worktrees/.trash/agent-$2".[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]
    [ $# -eq 3 ] && [ ! -e "$1" ] && [ -f "$3/$2" ]
}
yes_if() { if "$@"; then echo 0; else echo 1; fi; }
log_has() { grep -qF "$2" "$1/.claude/.subagentstop.log" 2>/dev/null; }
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
#     unregistered agent-* directory with no .git is set aside without committing the main checkout's uncommitted file.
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
    report "$label: the unregistered agent-o directory is in the trash under that root" \
        "$([ ! -e "$work/$rel/agent-o" ] && [ "$(cat "$work/$rel/.trash"/agent-o.*/f.txt 2>/dev/null)" = orphan ] && echo 0 || echo 1)"
    git -C "$work" status --porcelain | grep -qx '?? owner-new.txt'
    report "$label: the main checkout's file is still uncommitted" "$?"
}
inside_case "default root" '{"enabled": true}' .claude/worktrees "$tmp/work12d"
inside_case "custom root inside" '{"enabled": true, "worktree": {"root": "build/wt"}}' build/wt "$tmp/work12e"
report "custom root inside: git status does not show the trash" \
    "$([ -z "$(git -C "$tmp/work12e" status --porcelain --untracked-files=all | grep -F .trash)" ] && echo 0 || echo 1)"

# ===========================================================================
# 13. The orphan reaper proves an orphan, it does not infer one. Each row runs the hook, then a copy of the plugin
#     without the one test that keeps the directory, which must delete it.
# ===========================================================================
# mutant <name> <sed edit>...: $tmp/<name> runs a copy of the plugin with the edits made in the hook and in the sweep
# lib; each must apply in one of them.
mutant() {
    local name="$1" m e f hit
    shift
    m="$tmp/mutants/$name"
    mkdir -p "$tmp/mutants"
    cp -R "$plugin_root" "$m"
    for e in "$@"; do
        hit=1
        for f in "$m/hooks/cleanup-agent-worktrees.sh" "$m/lib/worktree-sweep.sh"; do
            sed "$e" "$f" > "$tmp/mutants/edited"
            cmp -s "$tmp/mutants/edited" "$f" || hit=0
            cat "$tmp/mutants/edited" > "$f"
        done
        report "(mutant $name) the edit applies" "$hit"
    done
    recorded "$name" "$m/hooks/cleanup-agent-worktrees.sh"
}
no_claim='s/^\( *\)wts_may_be_someones "\$d" && continue$/\1:/'
no_brake='s/^\( *\)elif \[ -n "\$under" \].*; then$/\1elif false; then/'
no_unread='s/^\( *\)if \[ -n "\$unread" \]; then$/\1if false; then/'
no_match='s/^\( *\)(\*" \$id "\*) known=1 ;;$/\1(never) known=1 ;;/'
stat_fails_open='s/^\( *\)if ! id=.*"\$d"); then$/\1id=$(wts_stat "%d:%i" "%d:%i" "$d"); if false; then/'
no_look='s/^\( *\)look=:$/\1:/'
# add_wt <repo> <id> [<git worktree add option>]: a registered agent worktree.
add_wt() { git -C "$1" worktree add -q ${3:+"$3"} -b "worktree-agent-$2" "$1/.claude/worktrees/agent-$2" >/dev/null 2>&1; }
# add_orphan <repo> <id>: an agent-* directory git knows nothing about.
add_orphan() { mkdir -p "$1/.claude/worktrees/agent-$2"; printf 'data\n' > "$1/.claude/worktrees/agent-$2/f.txt"; }
# stop_with <hook> <repo>: another agent stops.
stop_with() { printf '{"agent_id":"nobody"}' | (cd "$2" && "$1") >/dev/null 2>&1; }

# a registered worktree git cannot drop (locked) and that has no .git to speak for it: only its identity keeps it
work13="$tmp/work13"
make_fixture_repo "$work13" '{"enabled": true}'
add_wt "$work13" l13 --lock; rm -f "$work13/.claude/worktrees/agent-l13/.git"
printf 'agent work\n' > "$work13/.claude/worktrees/agent-l13/work.txt"
add_orphan "$work13" o13
stop_with "$hook" "$work13"
report "a registered worktree without its .git is kept" "$(yes_if has "$work13" l13 work.txt)"
report "a real orphan beside it is in the trash, with its file" "$(yes_if in_trash "$work13" o13 f.txt)"
report "the log names the orphan and where it is now" \
    "$(yes_if log_has "$work13" "set aside orphan: $work13/.claude/worktrees/agent-o13 — to $work13/.claude/worktrees/.trash/agent-o13.")"
mutant m13id "$no_brake" "$no_match"
stop_with "$tmp/m13id" "$work13"
report "(mutant) without the identity match the registered worktree is deleted" \
    "$([ ! -e "$work13/.claude/worktrees/agent-l13" ] && echo 0 || echo 1)"

# a worktree of another repository, made under this one's root: this git does not list it, its .git file speaks for it
work14="$tmp/work14"
make_fixture_repo "$work14" '{"enabled": true}'
make_fixture_repo "$tmp/other14"
mkdir -p "$work14/.claude/worktrees"
wt14="$work14/.claude/worktrees/agent-c14"
git -C "$tmp/other14" worktree add -q -b c14 "$wt14" >/dev/null 2>&1
printf 'agent work\n' > "$wt14/work.txt"
git -C "$tmp/other14" worktree add -q -b r14 "$work14/.claude/worktrees/agent-r14" >/dev/null 2>&1
printf 'gitdir: %s\n' "../../../../other14/.git/worktrees/agent-r14" > "$work14/.claude/worktrees/agent-r14/.git"
add_orphan "$work14" d14; add_orphan "$work14" e14
printf 'gitdir: %s\n' "$work14/.git/worktrees/no-such" > "$work14/.claude/worktrees/agent-d14/.git"
printf 'gitdir: %s\n' "$tmp/gone14/.git/worktrees/no-such" > "$work14/.claude/worktrees/agent-e14/.git"
stop_with "$hook" "$work14"
report "an unlisted directory whose .git file names an admin directory is kept" "$(yes_if has "$work14" c14 work.txt)"
report "the log says its .git file is why" "$(yes_if log_has "$work14" "kept: $wt14 — its .git file")"
report "a relative path in the .git file is read from the directory it is in" "$(yes_if has "$work14" r14 .git)"
report "a .git file that names a registration this repository no longer has does not keep an orphan" \
    "$(yes_if in_trash "$work14" d14 f.txt)"
report "a .git file that names a missing directory anywhere else keeps it" "$(yes_if has "$work14" e14 f.txt)"
mutant m14 "$no_claim"
stop_with "$tmp/m14" "$work14"
report "(mutant) without the .git file check it is deleted" "$([ ! -e "$wt14" ] && echo 0 || echo 1)"

# the mass brake: git lists a worktree under the root, no agent-* directory there looks registered
work15="$tmp/work15"
make_fixture_repo "$work15" '{"enabled": true}'
git -C "$work15" worktree add -q --detach "$work15/.claude/worktrees/mq-15" >/dev/null 2>&1
add_orphan "$work15" a15; add_orphan "$work15" b15
stop_with "$hook" "$work15"
report "git lists a worktree under the root, every agent-* looks unregistered: nothing is removed" \
    "$(has "$work15" a15 f.txt && has "$work15" b15 f.txt && echo 0 || echo 1)"
report "one warning is logged" \
    "$([ "$(grep -c "kept: git lists a worktree under " "$work15/.claude/.subagentstop.log" 2>/dev/null)" = 1 ] && echo 0 || echo 1)"
mutant m15 "$no_brake"
stop_with "$tmp/m15" "$work15"
report "(mutant) without the brake both are deleted" \
    "$([ ! -e "$work15/.claude/worktrees/agent-a15" ] && [ ! -e "$work15/.claude/worktrees/agent-b15" ] && echo 0 || echo 1)"

# a stat that fails for one path: make_stat_wrapper <dir> <case pattern>
realstat=$(command -v stat)
make_stat_wrapper() {
    mkdir -p "$1"
    printf '#!/bin/sh\ncase "$*" in (%s) exit 1 ;; esac\nexec "%s" "$@"\n' "$2" "$realstat" > "$1/stat"
    chmod +x "$1/stat"
}
work16="$tmp/work16"
make_fixture_repo "$work16" '{"enabled": true}'
add_wt "$work16" r16; add_wt "$work16" s16; add_orphan "$work16" o16
make_stat_wrapper "$tmp/bin-stat-o" '*agent-o16*'
make_stat_wrapper "$tmp/bin-stat-r" '*agent-r16*'
(PATH="$tmp/bin-stat-o:$PATH"; stop_with "$hook" "$work16")
report "stat fails for an unregistered directory: it is kept" "$(yes_if has "$work16" o16 f.txt)"
report "the log says why" "$(yes_if log_has "$work16" "kept: $work16/.claude/worktrees/agent-o16 — cannot read")"
(PATH="$tmp/bin-stat-r:$PATH"; stop_with "$hook" "$work16")
report "stat fails for a worktree git lists: nothing is removed" \
    "$(has "$work16" o16 f.txt && has "$work16" r16 .git && has "$work16" s16 .git && echo 0 || echo 1)"
mutant m16r "$no_unread"
(PATH="$tmp/bin-stat-r:$PATH"; stop_with "$tmp/m16r" "$work16")
report "(mutant) without the check on the listed paths the directory is deleted" \
    "$([ ! -e "$work16/.claude/worktrees/agent-o16" ] && echo 0 || echo 1)"
# a name of its own, which bin-stat-o matches too: the first move's name in the trash may be from this second
add_orphan "$work16" o16b
mutant m16o "$stat_fails_open"
(PATH="$tmp/bin-stat-o:$PATH"; stop_with "$tmp/m16o" "$work16")
report "(mutant) with a failed stat read as unregistered the directory is deleted" \
    "$([ ! -e "$work16/.claude/worktrees/agent-o16b" ] && echo 0 || echo 1)"

# ===========================================================================
# 14. The session's cwd typed in another letter case than the directory's real name, on a volume that ignores case. The
#     worktrees are registered under a third spelling and under the real one.
# ===========================================================================
: > "$tmp/case-probe"
if [ -e "$tmp/CASE-PROBE" ]; then
    work17="$tmp/work17"
    make_fixture_repo "$work17" '{"enabled": true}'
    add_wt "$work17" idle17
    add_wt "$tmp/WORK17" dirty17
    add_wt "$work17" own17
    add_orphan "$work17" o17
    printf 'unsaved\n' > "$work17/.claude/worktrees/agent-dirty17/unsaved.txt"
    printf 'own work\n' > "$work17/.claude/worktrees/agent-own17/own.txt"
    printf '{"agent_id":"own17"}' | (cd "$tmp/Work17" && "$hook") >/dev/null 2>&1
    report "cwd in another letter case: a registered idle worktree is kept" "$(yes_if has "$work17" idle17 .git)"
    report "cwd in another letter case: a registered worktree keeps its uncommitted file" \
        "$(yes_if has "$work17" dirty17 unsaved.txt)"
    report "cwd in another letter case: the stopped agent's work is snapshotted" \
        "$([ "$(git -C "$work17" show worktree-agent-own17:own.txt 2>/dev/null)" = "own work" ] && echo 0 || echo 1)"
    report "cwd in another letter case: the stopped agent's worktree is removed, its registration too" \
        "$([ ! -e "$work17/.claude/worktrees/agent-own17" ] \
            && ! git -C "$work17" worktree list --porcelain | grep -q "agent-own17\$" && echo 0 || echo 1)"
    report "cwd in another letter case: a real orphan is still set aside, and nothing else is" \
        "$(in_trash "$work17" o17 f.txt && [ "$(grep -c 'set aside orphan: ' "$work17/.claude/.subagentstop.log")" = 1 ] && echo 0 || echo 1)"
    # without the system pwd the stopped agent is not recognised; without the identity match (and with the checks behind
    # it off) the registered ones are deleted
    add_wt "$work17" own18
    printf 'own work\n' > "$work17/.claude/worktrees/agent-own18/own.txt"
    mutant m17pwd
    sed 's#^WTS_PWD=/bin/pwd$#WTS_PWD=pwd#; s#^\[ -x "\$WTS_PWD" \].*#:#' "$plugin_root/lib/worktree-sweep.sh" \
        > "$tmp/mutants/m17pwd/lib/worktree-sweep.sh"
    ! cmp -s "$plugin_root/lib/worktree-sweep.sh" "$tmp/mutants/m17pwd/lib/worktree-sweep.sh"
    report "(mutant m17pwd) the edit applies" "$?"
    printf '{"agent_id":"own18"}' | (cd "$tmp/Work17" && "$tmp/m17pwd") >/dev/null 2>&1
    report "(mutant) with bash's own pwd -P the stopped agent's work is not snapshotted" \
        "$(git -C "$work17" cat-file -e worktree-agent-own18:own.txt 2>/dev/null; [ $? -ne 0 ] && echo 0 || echo 1)"
    mutant m17id "$no_claim" "$no_brake" "$no_match"
    stop_with "$tmp/m17id" "$tmp/Work17"
    report "(mutant) without the identity match both registered worktrees are deleted" \
        "$([ ! -e "$work17/.claude/worktrees/agent-idle17" ] && [ ! -e "$work17/.claude/worktrees/agent-dirty17" ] && echo 0 || echo 1)"
else
    echo "SKIP - the cwd in another letter case (this volume tells letter case apart)"
fi

# ===========================================================================
# 15. What may belong to someone stays where it is, with one log line that says why.
# ===========================================================================
unsaved() { printf 'unsaved\n' > "$1/.claude/worktrees/agent-$2/unsaved.txt"; }
kept_lines() { grep -cF "kept: $1/.claude/worktrees/agent-$2 — " "$1/.claude/.subagentstop.log" 2>/dev/null; }
# comes_back <repo> <id>: git worktree repair is enough to work in it again, so its registration was not dropped
comes_back() {
    git -C "$1" worktree repair "$1/.claude/worktrees/agent-$2" >/dev/null 2>&1 \
        && [ "$(git -C "$1/.claude/worktrees/agent-$2" status --porcelain 2>/dev/null)" = "?? unsaved.txt" ]
}

# the repository was renamed: every .git file names the registry at its old path
make_fixture_repo "$tmp/work18" '{"enabled": true}'
add_wt "$tmp/work18" u18; add_wt "$tmp/work18" k18 --lock
unsaved "$tmp/work18" u18; unsaved "$tmp/work18" k18
mv "$tmp/work18" "$tmp/moved18"; work18="$tmp/moved18"
add_orphan "$work18" o18
stop_with "$hook" "$work18"; stop_with "$hook" "$work18"
report "repository renamed: a worktree stays in place with its uncommitted file, after two stops" \
    "$(yes_if has "$work18" u18 unsaved.txt)"
report "repository renamed: so does a locked one" "$(yes_if has "$work18" k18 unsaved.txt)"
report "repository renamed: the log says why, one line at each stop" "$(yes_if test "$(kept_lines "$work18" u18)" = 2)"
report "repository renamed: a real orphan is still set aside" "$(yes_if in_trash "$work18" o18 f.txt)"
report "repository renamed: git worktree repair brings the worktree back" "$(yes_if comes_back "$work18" u18)"
mutant m18 's/^\( *\)elif \[ "\${g%.*" != "\$wts_common" \]; then$/\1elif false; then/'
stop_with "$tmp/m18" "$work18"
report "(mutant) with a dead path anywhere read as an orphan's, the locked one leaves its place" \
    "$(yes_if in_trash "$work18" k18 unsaved.txt)"

# one worktree was renamed inside the root: git still has it registered under the old name
work19="$tmp/work19"
make_fixture_repo "$work19" '{"enabled": true}'
add_wt "$work19" m19; add_wt "$work19" n19
unsaved "$work19" m19; unsaved "$work19" n19
mv "$work19/.claude/worktrees/agent-m19" "$work19/.claude/worktrees/agent-m19b"
stop_with "$hook" "$work19"; stop_with "$hook" "$work19"
report "worktree renamed: it stays in place with its uncommitted file, after two stops" "$(yes_if has "$work19" m19b unsaved.txt)"
report "worktree renamed: its neighbour is untouched" "$(yes_if has "$work19" n19 unsaved.txt)"
report "worktree renamed: the log says why its registration was not dropped" \
    "$(yes_if log_has "$work19" "registrations not pruned: $work19/.claude/worktrees/agent-m19b ")"
mutant m19g 's/^\( *\)elif \[ -d "\$g" \]; then$/\1elif false; then/'
stop_with "$tmp/m19g" "$work19"
report "(mutant) with a registration that exists not asked for, it leaves its place" "$(yes_if in_trash "$work19" m19b unsaved.txt)"
mv "$work19/.claude/worktrees/.trash"/agent-m19b.* "$work19/.claude/worktrees/agent-m19b"
report "worktree renamed: git worktree repair brings it back" "$(yes_if comes_back "$work19" m19b)"
mv "$work19/.claude/worktrees/agent-m19b" "$work19/.claude/worktrees/agent-m19c"
mutant m19p 's/^\( *\)wts_below "\$wt_root" wts_moved; rc=\$?$/\1:/'
stop_with "$tmp/m19p" "$work19"
report "(mutant) with registrations pruned all the same, it leaves its place" "$(yes_if in_trash "$work19" m19c unsaved.txt)"

# a registered worktree inside a directory git does not list
work20="$tmp/work20"
make_fixture_repo "$work20" '{"enabled": true}'
add_wt "$work20" n20; add_orphan "$work20" p20; add_orphan "$work20" p2
git -C "$work20" worktree add -q -b nested20 "$work20/.claude/worktrees/agent-p20/nested" >/dev/null 2>&1
printf 'unsaved\n' > "$work20/.claude/worktrees/agent-p20/nested/unsaved.txt"
stop_with "$hook" "$work20"
report "a registered worktree below an unlisted directory: both stay" "$(yes_if has "$work20" p20 nested/unsaved.txt)"
report "a registered worktree below an unlisted directory: the log says why" "$(yes_if test "$(kept_lines "$work20" p20)" = 1)"
report "a directory whose name only starts the same is no parent of it" "$(yes_if in_trash "$work20" p2 f.txt)"
mutant m20 's/why="git lists a worktree below it" ;;/;;/' "$no_look"
stop_with "$tmp/m20" "$work20"
report "(mutant) without the look below the directory, both leave their place" "$(yes_if in_trash "$work20" p20 nested/unsaved.txt)"

# the same, and then a rename: of the worktree, of the directory above it, of the repository
# nest <repo> <id>: a registered neighbour, and agent-p<id>, which git does not list, with the worktree nested<id> in it
nest() {
    make_fixture_repo "$1" '{"enabled": true}'
    add_wt "$1" "n$2"; add_orphan "$1" "p$2"
    git -C "$1" worktree add -q -b "nested$2" "$1/.claude/worktrees/agent-p$2/nested$2" >/dev/null 2>&1
    printf 'unsaved\n' > "$1/.claude/worktrees/agent-p$2/nested$2/unsaved.txt"
}
work29="$tmp/work29"; nest "$work29" 29
mv "$work29/.claude/worktrees/agent-p29/nested29" "$work29/.claude/worktrees/agent-p29/moved29"
stop_with "$hook" "$work29"; stop_with "$hook" "$work29"
report "a nested worktree renamed: it stays in place, after two stops" "$(yes_if has "$work29" p29 moved29/unsaved.txt)"
report "a nested worktree renamed: its registration is still there" "$(yes_if test -f "$work29/.git/worktrees/nested29/HEAD")"
report "a nested worktree renamed: the log says why its registration was not dropped" \
    "$(yes_if log_has "$work29" "registrations not pruned: $work29/.claude/worktrees/agent-p29/moved29 was moved")"
work30="$tmp/work30"; nest "$work30" 30
mv "$work30/.claude/worktrees/agent-p30" "$work30/.claude/worktrees/agent-q30"
stop_with "$hook" "$work30"; stop_with "$hook" "$work30"
report "the unlisted directory above it renamed: it stays in place, after two stops" "$(yes_if has "$work30" q30 nested30/unsaved.txt)"
report "the unlisted directory above it renamed: its registration is still there" \
    "$(yes_if test -f "$work30/.git/worktrees/nested30/HEAD")"
nest "$tmp/work31" 31; git -C "$tmp/work31" worktree remove --force "$tmp/work31/.claude/worktrees/agent-n31"
mv "$tmp/work31" "$tmp/moved31"; work31="$tmp/moved31"
stop_with "$hook" "$work31"; stop_with "$hook" "$work31"
report "repository renamed: a nested worktree stays in place, after two stops" "$(yes_if has "$work31" p31 nested31/unsaved.txt)"
report "repository renamed: a nested worktree's registration is still there" "$(yes_if test -f "$work31/.git/worktrees/nested31/HEAD")"

# what else can lie below: a clone, a link to one, and, below an orphan with a dead .git file of its own, a moved
# worktree or only a scratch repository and a submodule's .git file
work32="$tmp/work32"
make_fixture_repo "$work32" '{"enabled": true}'
wts32="$work32/.claude/worktrees"
add_wt "$work32" n32; add_wt "$work32" sub
for i in c l m s; do add_orphan "$work32" "${i}32"; done
git init -q "$wts32/agent-c32/deep/clone" >/dev/null 2>&1
ln -s "$wts32/agent-c32/deep/clone" "$wts32/agent-l32/link"
printf 'gitdir: %s\n' "$work32/.git/worktrees/gone32" > "$wts32/agent-m32/.git"
cp "$wts32/agent-m32/.git" "$wts32/agent-s32/.git"
git -C "$work32" worktree add -q -b nested32 "$wts32/agent-m32/nested32" >/dev/null 2>&1
mv "$wts32/agent-m32/nested32" "$wts32/agent-m32/moved32"
git init -q "$wts32/agent-s32/scratch" >/dev/null 2>&1; mkdir "$wts32/agent-s32/sub"
printf 'gitdir: %s\n' "$work32/.git/worktrees/gone32/modules/agent-sub" > "$wts32/agent-s32/sub/.git"
rm -rf "${wts32:?}/agent-sub"
stop_with "$hook" "$work32"
report "a clone below an unlisted directory: both stay" "$(yes_if has "$work32" c32 deep/clone/.git/HEAD)"
report "a clone below an unlisted directory: the log says why" "$(yes_if test "$(kept_lines "$work32" c32)" = 1)"
report "a link to a clone keeps nothing" "$(yes_if in_trash "$work32" l32 f.txt)"
report "a moved worktree below an orphan with a dead .git file: both stay" "$(yes_if has "$work32" m32 moved32/.git)"
report "a scratch repository and a submodule do not keep an orphan with a dead .git file" "$(yes_if in_trash "$work32" s32 f.txt)"
mv "$wts32/.trash"/agent-s32.* "$wts32/agent-s32"
mutant m32 's/^\( *\)\[ -n "\$why" \] || look=wts_moved$/\1look=:/'
stop_with "$tmp/m32" "$work32"
report "(mutant) with any .git below it a reason, that orphan stays for ever" "$(yes_if has "$work32" s32 f.txt)"

# the look below fails, or has no time left: nothing leaves its place and no registration is dropped
work33="$tmp/work33"
make_fixture_repo "$work33" '{"enabled": true}'
add_wt "$work33" n33; add_wt "$work33" d33; add_orphan "$work33" o33; mkdir "$work33/.claude/worktrees/agent-o33/shut"
rm -rf "${work33:?}/.claude/worktrees/agent-d33"
mutant m33 's/^WTS_LOOK_LEFT=10$/WTS_LOOK_LEFT=0/'
stop_with "$tmp/m33" "$work33"
report "no time left for the look below: an orphan stays" "$(yes_if has "$work33" o33 f.txt)"
report "no time left for the look below: no registration is dropped" "$(yes_if test -d "$work33/.git/worktrees/agent-d33")"
report "no time left for the look below: the log says both" \
    "$(log_has "$work33" "registrations not pruned: the look " && test "$(kept_lines "$work33" o33)" = 1 && echo 0 || echo 1)"
chmod 000 "$work33/.claude/worktrees/agent-o33/shut"
if [ -r "$work33/.claude/worktrees/agent-o33/shut" ]; then
    echo "SKIP - a directory that cannot be read (this user reads every directory)"
else
    stop_with "$hook" "$work33"
    report "a directory that cannot be read below an orphan: it stays" "$(yes_if has "$work33" o33 f.txt)"
    report "a directory that cannot be read: no registration is dropped" "$(yes_if test -d "$work33/.git/worktrees/agent-d33")"
fi
chmod 755 "$work33/.claude/worktrees/agent-o33/shut"

# a copy is no move: the worktree it was made from is still where git has it
cp -R "$work33/.claude/worktrees/agent-n33" "$work33/.claude/worktrees/agent-n33-copy"
add_wt "$work33" e33; rm -rf "${work33:?}/.claude/worktrees/agent-e33"
stop_with "$hook" "$work33"
report "a copy of a worktree stays" "$(yes_if has "$work33" n33-copy .git)"
report "a copy of a worktree does not keep a dead registration" \
    "$([ ! -e "$work33/.git/worktrees/agent-e33" ] && [ -d "$work33/.git/worktrees/agent-n33" ] && echo 0 || echo 1)"

# a clone, a .git that says nothing, a symlink, the session's own directory
work21="$tmp/work21"
make_fixture_repo "$work21" '{"enabled": true}'
mkdir -p "$work21/.claude/worktrees"
git clone -q "$work21" "$work21/.claude/worktrees/agent-c21" >/dev/null 2>&1
unsaved "$work21" c21
add_orphan "$work21" e21; : > "$work21/.claude/worktrees/agent-e21/.git"
add_orphan "$work21" r21; printf 'gitdir: %s\n' "$work21/.git/worktrees/gone" > "$work21/.claude/worktrees/agent-r21/.git"
chmod 000 "$work21/.claude/worktrees/agent-r21/.git"
mkdir -p "$tmp/target21"; printf 'data\n' > "$tmp/target21/f.txt"
ln -s "$tmp/target21" "$work21/.claude/worktrees/agent-s21"
stop_with "$hook" "$work21"
report "a full clone stays" "$(yes_if has "$work21" c21 unsaved.txt)"
report "a directory with an empty .git stays" "$(yes_if has "$work21" e21 f.txt)"
if [ -r "$work21/.claude/worktrees/agent-r21/.git" ]; then
    echo "SKIP - a .git that cannot be read (this user reads every file)"
else
    report "a directory whose .git cannot be read stays" "$(yes_if has "$work21" r21 f.txt)"
fi
report "a symlink stays, and what it leads to" "$([ -L "$work21/.claude/worktrees/agent-s21" ] && has "$work21" s21 f.txt && echo 0 || echo 1)"
for i in c21 e21 s21; do
    report "agent-$i: the log says why it was kept" "$(yes_if test "$(kept_lines "$work21" "$i")" = 1)"
done
add_orphan "$work21" w21
stop_with "$hook" "$work21/.claude/worktrees/agent-w21"
report "the directory the session is in stays" "$(yes_if has "$work21" w21 f.txt)"
mutant m21w 's/^    if wts_holds_cwd "\$1"; then$/    if false; then/'
stop_with "$tmp/m21w" "$work21/.claude/worktrees/agent-w21"
report "(mutant) without the look at its own cwd, that directory leaves its place" "$(yes_if in_trash "$work21" w21 f.txt)"
mutant m21s 's/^\( *\)elif \[ -L "\$1" \]; then$/\1elif false; then/'
stop_with "$tmp/m21s" "$work21"
report "(mutant) without the symlink check, the link leaves its place" "$(yes_if in_trash "$work21" s21 f.txt)"
mutant m21g 's/^\( *\)why="its .git cannot be read"$/\1:/' 's/^\( *\)why="it is a git repository of its own"$/\1:/'
stop_with "$tmp/m21g" "$work21"
report "(mutant) with a clone, or a .git that says nothing, not kept, both leave their place" \
    "$(in_trash "$work21" c21 unsaved.txt && in_trash "$work21" e21 f.txt && echo 0 || echo 1)"

# a newline in a path: the listing leaves such a worktree out and says so, and then nothing is an orphan
nl='
'
whole22="kept: git lists a worktree whose path cannot be read whole; the orphan reaper removes nothing"
work22="$tmp/work22"
make_fixture_repo "$work22" '{"enabled": true}'
add_wt "$work22" "x${nl}y" --lock; add_wt "$work22" b22
[ -d "$work22/.claude/worktrees/agent-x${nl}y" ] \
    || git -C "$work22" worktree add -q --lock --detach "$work22/.claude/worktrees/agent-x${nl}y" >/dev/null 2>&1
unsaved "$work22" "x${nl}y"; rm -f "$work22/.claude/worktrees/agent-x${nl}y/.git"
stop_with "$hook" "$work22"
report "a registered worktree with a newline in its name stays" "$(yes_if has "$work22" "x${nl}y" unsaved.txt)"
report "a registered worktree with a newline in its name: the log says nothing is removed because of it" \
    "$(yes_if log_has "$work22" "$whole22")"
# some awks refuse a newline in the path, and the process gate then keeps the directory: that check is off here
mutant m22 "$no_unread" 's/^    reap_proc_gate "\$1"$/    :/'
stop_with "$tmp/m22" "$work22"
report "(mutant) without that check it leaves its place" "$(yes_if in_trash "$work22" "x${nl}y" unsaved.txt)"
work23="$tmp/work${nl}23"
make_fixture_repo "$work23" '{"enabled": true}'
add_wt "$work23" u23 --lock; unsaved "$work23" u23; rm -f "$work23/.claude/worktrees/agent-u23/.git"
stop_with "$hook" "$work23"
report "a newline in the repository's own path: its worktree stays" "$(yes_if has "$work23" u23 unsaved.txt)"
report "a newline in the repository's own path: the log says so" "$(yes_if log_has "$work23" "$whole22")"
work24="$tmp/work24"
make_fixture_repo "$work24" '{"enabled": true}'
add_orphan "$work24" "o${nl}24"
stop_with "$hook" "$work24"
report "an orphan with a newline in its name stays or is set aside, whole" \
    "$(has "$work24" "o${nl}24" f.txt || in_trash "$work24" "o${nl}24" f.txt && echo 0 || echo 1)"

# a git without `worktree list -z`: a registered worktree whose .git is gone is still one git lists
work22b="$tmp/work22b"
make_fixture_repo "$work22b" '{"enabled": true}'
add_wt "$work22b" g22 --lock; add_wt "$work22b" h22; unsaved "$work22b" g22; rm -f "$work22b/.claude/worktrees/agent-g22/.git"
add_orphan "$work22b" o22
(PATH="$tmp/bin-nz:$PATH"; stop_with "$hook" "$work22b")
report "git without -z: a registered worktree without its .git stays" "$(yes_if has "$work22b" g22 unsaved.txt)"
report "git without -z: a real orphan is still set aside" "$(yes_if in_trash "$work22b" o22 f.txt)"

# git fills an empty directory while the process list is being read
fill_case() {
    local w="$tmp/$1"
    make_fixture_repo "$w" '{"enabled": true}'
    add_wt "$w" a25; mkdir "$w/.claude/worktrees/agent-f25"
    printf '#!/bin/bash\ngit -C "%s" worktree add -q --detach "%s" >/dev/null 2>&1\necho unsaved > "%s/unsaved.txt"\nprintf "p%%s\\ncstub\\nn/\\n" "$PPID"\n' \
        "$w" "$w/.claude/worktrees/agent-f25" "$w/.claude/worktrees/agent-f25" > "$tmp/fill-$1"
    chmod +x "$tmp/fill-$1"
    (export REAP_SNAPSHOT_CMD="$tmp/fill-$1"; stop_with "$2" "$w")
}
fill_case work25 "$hook"
report "a directory that became a worktree while the process list was read stays" "$(yes_if has "$tmp/work25" f25 .git)"
report "a directory that became a worktree while the process list was read keeps its file" \
    "$(yes_if has "$tmp/work25" f25 unsaved.txt)"
mutant m25 '/in which git may have made a worktree here$/{
n
s/.*/:/
}'
fill_case work25m "$tmp/m25"
report "(mutant) asked only once, it leaves its place" "$(yes_if in_trash "$tmp/work25m" f25 unsaved.txt)"

# ===========================================================================
# 16. The trash: an orphan is renamed into it or stays; an entry of the reaper's own naming goes after 7 days.
# ===========================================================================
now=$(date +%s)
old=$((now - 8 * 86400)); recent=$((now - 6 * 86400))
# trash_entry <trash directory> <name>
trash_entry() { mkdir -p "$1/$2"; printf 'data\n' > "$1/$2/f.txt"; }
fill_trash() {
    trash_entry "$1" "agent-old.$old"; trash_entry "$1" "agent-recent.$recent"
    trash_entry "$1" "notes.$old"; trash_entry "$1" "agent-notes"; trash_entry "$1" "agent-short.123"
    trash_entry "$1" "agent-tail.$old.keep"
    ln -s "$tmp/target26" "$1/agent-link.$old"
}
trash_entry "$tmp" target26
work26="$tmp/work26"; trash26="$work26/.claude/worktrees/.trash"
make_fixture_repo "$work26" '{"enabled": true}'
printf '.claude/worktrees/\n' > "$work26/.gitignore"
add_orphan "$work26" o26; fill_trash "$trash26"
stop_with "$hook" "$work26"
report "trash: an orphan is renamed into it" "$(yes_if in_trash "$work26" o26 f.txt)"
report "trash: an entry set aside 8 days ago is deleted" "$([ ! -e "$trash26/agent-old.$old" ] && echo 0 || echo 1)"
report "trash: one set aside 6 days ago stays" "$(yes_if test -f "$trash26/agent-recent.$recent/f.txt")"
report "trash: a directory by any other name stays" \
    "$([ -f "$trash26/notes.$old/f.txt" ] && [ -f "$trash26/agent-notes/f.txt" ] && [ -f "$trash26/agent-short.123/f.txt" ] \
        && [ -f "$trash26/agent-tail.$old.keep/f.txt" ] && echo 0 || echo 1)"
report "trash: a symlink stays, and what it leads to" \
    "$([ -L "$trash26/agent-link.$old" ] && [ -f "$tmp/target26/f.txt" ] && echo 0 || echo 1)"
report "trash: git status in the main checkout does not show it" \
    "$([ -z "$(git -C "$work26" status --porcelain --untracked-files=all | grep -F worktrees)" ] && echo 0 || echo 1)"
report "trash: worktree-sweep.sh status does not show it" \
    "$([ -z "$(cd "$work26" && REAP_STALE_HOURS=0 "$plugin_root/scripts/worktree-sweep.sh" status 2>&1 | grep -F .trash)" ] && echo 0 || echo 1)"
stop_with "$hook" "$work26"
report "trash: what was just set aside is still there after the next stop" "$(yes_if in_trash "$work26" o26 f.txt)"
add_orphan "$work26" u26; mv "$work26/.claude/.subagentstop.log" "$tmp/log26"; mkdir "$work26/.claude/.subagentstop.log"
stop_with "$hook" "$work26"
rmdir "$work26/.claude/.subagentstop.log"; mv "$tmp/log26" "$work26/.claude/.subagentstop.log"
report "trash: an orphan stays while the log cannot be written" "$(yes_if has "$work26" u26 f.txt)"
mutant m26d 's/^WTS_TRASH_DAYS=7$/WTS_TRASH_DAYS=5/'
stop_with "$tmp/m26d" "$work26"
report "(mutant) with 5 days the 6-day-old entry is deleted" "$([ ! -e "$trash26/agent-recent.$recent" ] && echo 0 || echo 1)"
mutant m26l 's/^\( *\)\[ -d "\$t" \] && \[ ! -L "\$t" \] || continue$/\1:/'
stop_with "$tmp/m26l" "$work26"
report "(mutant) without the symlink check the link is deleted" "$([ ! -L "$trash26/agent-link.$old" ] && echo 0 || echo 1)"
mutant m26n 's/"\$trash"\/agent-?\*\./"$trash"\/*./'
stop_with "$tmp/m26n" "$work26"
report "(mutant) with any name before the time, a person's directory is deleted" "$([ ! -e "$trash26/notes.$old" ] && echo 0 || echo 1)"

work27="$tmp/work27"
make_fixture_repo "$work27" '{"enabled": true}'
add_orphan "$work27" o27; fill_trash "$tmp/elsewhere27"
ln -s "$tmp/elsewhere27" "$work27/.claude/worktrees/.trash"
stop_with "$hook" "$work27"
report "trash is a symlink: the orphan stays where it is" "$(yes_if has "$work27" o27 f.txt)"
report "trash is a symlink: nothing is put or deleted where it leads" \
    "$([ -f "$tmp/elsewhere27/agent-old.$old/f.txt" ] && [ "$(find "$tmp/elsewhere27" -mindepth 1 -maxdepth 1 | grep -c .)" = 7 ] && echo 0 || echo 1)"
mutant m27e 's/^\( *\)\[ -d "\$trash" \] && \[ ! -L "\$trash" \] || return 0$/\1:/'
stop_with "$tmp/m27e" "$work27"
report "(mutant) emptied through the symlink, the old entry there is deleted" \
    "$([ ! -e "$tmp/elsewhere27/agent-old.$old" ] && echo 0 || echo 1)"
mutant m27r 's/^\( *\)if \[ ! -L "\$trash" \] \\$/\1if : \\/'
stop_with "$tmp/m27r" "$work27"
report "(mutant) renamed through the symlink, the orphan lands there" "$(yes_if in_trash "$work27" o27 f.txt)"

work28="$tmp/work28"
make_fixture_repo "$work28" '{"enabled": true}'
add_orphan "$work28" o28; mkdir "$work28/.claude/worktrees/.trash"; chmod 555 "$work28/.claude/worktrees/.trash"
if [ -w "$work28/.claude/worktrees/.trash" ]; then
    echo "SKIP - a rename that fails (this user writes everywhere)"
else
    stop_with "$hook" "$work28"
    report "the rename fails: the orphan stays where it is" "$(yes_if has "$work28" o28 f.txt)"
    report "the rename fails: the log says so" "$(yes_if test "$(kept_lines "$work28" o28)" = 1)"
    mutant m28 's/^\( *\)wts_log .*it could not be renamed into.*$/\1rm -rf "$1"/'
    stop_with "$tmp/m28" "$work28"
    report "(mutant) with rm -rf as the way out, the orphan is gone" "$([ ! -e "$work28/.claude/worktrees/agent-o28" ] && echo 0 || echo 1)"
fi
chmod 755 "$work28/.claude/worktrees/.trash"

# the name in the trash is taken: `date +%s`, which makes that name, always prints the second the entry there has
work34="$tmp/work34"
make_fixture_repo "$work34" '{"enabled": true}'
add_orphan "$work34" o34; trash_entry "$work34/.claude/worktrees/.trash" "agent-o34.$now"
mkdir "$tmp/bin-date"
printf '#!/bin/sh\ncase "$*" in (+%%s) echo %s ;; (*) exec "%s" "$@" ;; esac\n' "$now" "$(command -v date)" > "$tmp/bin-date/date"
chmod +x "$tmp/bin-date/date"
(PATH="$tmp/bin-date:$PATH"; stop_with "$hook" "$work34")
report "the name in the trash is taken: the orphan stays where it is with its file, and the log says so" \
    "$(has "$work34" o34 f.txt && log_has "$work34" "kept: $work34/.claude/worktrees/agent-o34 — it could not be renamed into" \
        && echo 0 || echo 1)"

# ===========================================================================
# 17. A worktree git lists below the stopped agent's own keeps that one: the agent's work is saved, nothing is deleted,
#     and it goes at a later stop, when nothing is nested in it any more.
# ===========================================================================
# own_nest <repo> <id> [<name> [<git worktree add option>]]: agent-<id> with work of its own, and in it, where git's
# status does not look, a worktree with an unsaved file.
own_nest() {
    local n="$1/.claude/worktrees/agent-$2/.claude/worktrees/${3:-agent-inner}"
    make_fixture_repo "$1" '{"enabled": true}'
    printf '.claude/worktrees/\n' >> "$1/.git/info/exclude"
    add_wt "$1" "$2"; printf 'work\n' > "$1/.claude/worktrees/agent-$2/work.txt"
    git -C "$1" worktree add -q ${4:+"$4"} -b "inner-$2" "$n" >/dev/null 2>&1
    printf 'unsaved\n' > "$n/unsaved.txt"
}
# stop_own <repo> <id>: that agent stops.
stop_own() { printf '{"agent_id":"%s"}' "$2" | (cd "$1" && "$hook") >/dev/null 2>&1; }
inner=.claude/worktrees/agent-inner
work35="$tmp/work35"; own_nest "$work35" o35; add_wt "$work35" o3
wt35="$work35/.claude/worktrees/agent-o35"
stop_own "$work35" o35
report "a worktree inside the stopped agent's: its unsaved file is still there" "$(yes_if has "$work35" o35 "$inner/unsaved.txt")"
report "a worktree inside the stopped agent's: the log names both and says why" \
    "$(yes_if log_has "$work35" "kept: $wt35 — git lists a worktree below it: $wt35/$inner")"
report "a worktree inside the stopped agent's: the agent's own work is saved on its branch" \
    "$(yes_if test "$(git -C "$work35" show worktree-agent-o35:work.txt 2>/dev/null)" = work)"
stop_own "$work35" o3
report "an agent whose name only starts the same has nothing nested in it: its worktree goes" \
    "$([ ! -e "$work35/.claude/worktrees/agent-o3" ] && echo 0 || echo 1)"
git -C "$work35" worktree remove --force "$wt35/$inner"
stop_own "$work35" o35
report "nothing is nested any more: the agent's worktree goes at the next stop" "$([ ! -e "$wt35" ] && echo 0 || echo 1)"

work36="$tmp/work36"; own_nest "$work36" o36 agent-inner --lock
stop_own "$work36" o36
report "a locked worktree inside the stopped agent's: its unsaved file is still there" \
    "$(yes_if has "$work36" o36 "$inner/unsaved.txt")"

# registered under another spelling of the same path, one with a symlink in it
work37="$tmp/work37"; own_nest "$work37" o37; ln -s "$work37" "$tmp/link37"
printf '%s\n' "$tmp/link37/.claude/worktrees/agent-o37/$inner/.git" > "$work37/.git/worktrees/agent-inner/gitdir"
report "(fixture) git lists it under the symlink" \
    "$(git -C "$work37" worktree list --porcelain | grep -qF "worktree $tmp/link37/" && echo 0 || echo 1)"
stop_own "$work37" o37
report "a nested worktree registered through a symlink: its unsaved file is still there" \
    "$(yes_if has "$work37" o37 "$inner/unsaved.txt")"

# git's list cannot be read: it leaves a path out, or it fails after the agent's work was saved
work38="$tmp/work38"; own_nest "$work38" o38 "x${nl}y"
stop_own "$work38" o38
report "a nested worktree with a newline in its name: its unsaved file is still there" \
    "$(yes_if has "$work38" o38 ".claude/worktrees/x${nl}y/unsaved.txt")"
work39="$tmp/work39"; own_nest "$work39" o39
mkdir "$tmp/bin-late"
cat > "$tmp/bin-late/git" <<WRAPEOF
#!/bin/sh
case "\$*" in
    (*" commit "*) : > "$tmp/committed39" ;;
    (*"worktree list"*) [ ! -e "$tmp/committed39" ] || exit 129 ;;
esac
exec "$realgit" "\$@"
WRAPEOF
chmod +x "$tmp/bin-late/git"
(PATH="$tmp/bin-late:$PATH"; stop_own "$work39" o39)
report "git stops listing after the save: the nested worktree's unsaved file is still there" \
    "$([ -e "$tmp/committed39" ] && has "$work39" o39 "$inner/unsaved.txt" && echo 0 || echo 1)"
report "git stops listing after the save: the log says why the agent's worktree stays" \
    "$(yes_if log_has "$work39" "kept: $work39/.claude/worktrees/agent-o39 — cannot tell whether a worktree lies below it")"

if [ "$fail" -eq 0 ]; then
    echo "check-cleanup-agent-worktrees: ok"
    exit 0
fi
echo "check-cleanup-agent-worktrees: $fail check(s) FAILED" >&2
exit 1
