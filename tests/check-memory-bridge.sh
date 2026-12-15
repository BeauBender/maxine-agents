#!/bin/bash
# tests/check-memory-bridge.sh -- selftest for the memory durability bridge:
# plugins/maxine-agents/scripts/setup-shared-memory.sh (symlink self-heal) and
# plugins/maxine-agents/hooks/sync-shared-memory.sh (Stop-hook commit+push). LOOP6.
#
# NEVER touches the real $HOME/.claude/projects -- every invocation runs
# with HOME overridden to a scratch dir, per the fixture pattern.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
setup="$plugin_root/scripts/setup-shared-memory.sh"
sync="$plugin_root/hooks/sync-shared-memory.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-memory-bridge-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -x "$setup" ] || report "setup-shared-memory.sh is executable" 1
[ -x "$sync" ] || report "sync-shared-memory.sh is executable" 1

fake_home="$tmp/fakehome"
mkdir -p "$fake_home"

# ===========================================================================
# 1. On-switch: no maxine-agents.json -> no symlink created, zero output.
# ===========================================================================
work="$tmp/work"
make_fixture_repo "$work"
out=$( (cd "$work" && HOME="$fake_home" "$setup") 2>&1 )
rc=$?
report "setup on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "setup on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"
key=$(echo "$work" | sed 's/[^a-zA-Z0-9]/-/g')
report "setup on-switch: no symlink created" "$([ ! -e "$fake_home/.claude/projects/$key/memory" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. memory.shared=false (the default): with maxine-agents.json present, still
#    no symlink.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
out=$( (cd "$work2" && HOME="$fake_home" "$setup") 2>&1 )
key2=$(echo "$work2" | sed 's/[^a-zA-Z0-9]/-/g')
report "setup: memory.shared=false (default) -> no symlink" "$([ ! -e "$fake_home/.claude/projects/$key2/memory" ] && echo 0 || echo 1)"

# ===========================================================================
# 3. memory.shared=true: creates the symlink harness-memory -> repo's
#    .claude/memory.
# ===========================================================================
work3="$tmp/work3"
make_fixture_repo "$work3" '{"enabled": true, "memory": {"shared": true}}'
out=$( (cd "$work3" && HOME="$fake_home" "$setup") 2>&1 )
key3=$(echo "$work3" | sed 's/[^a-zA-Z0-9]/-/g')
link3="$fake_home/.claude/projects/$key3/memory"
report "setup: memory.shared=true -> symlink created" "$([ -L "$link3" ] && echo 0 || echo 1)"
target=$(readlink "$link3" 2>/dev/null || echo "")
report "setup: symlink points at <repo>/.claude/memory" "$([ "$target" = "$work3/.claude/memory" ] && echo 0 || echo 1)"

# Idempotent: a second run is a silent no-op ("ok").
out2=$( (cd "$work3" && HOME="$fake_home" "$setup") 2>&1 )
report "setup: idempotent re-run reports ok" "$(printf '%s' "$out2" | grep -q "ok" && echo 0 || echo 1)"

# ===========================================================================
# 4. sync-shared-memory: on-switch -- no maxine-agents.json -> exit 0, no commit.
# ===========================================================================
work4="$tmp/work4"
make_fixture_repo "$work4"
mkdir -p "$work4/.claude/memory"
echo "lesson" > "$work4/.claude/memory/foo.md"
before=$(git -C "$work4" rev-parse HEAD)
out=$( (cd "$work4" && "$sync" </dev/null) 2>&1 ); rc4=$?
after=$(git -C "$work4" rev-parse HEAD)
report "sync on-switch: no maxine-agents.json -> exit 0" "$([ "$rc4" -eq 0 ] && echo 0 || echo 1)"
report "sync on-switch: no commit created" "$([ "$before" = "$after" ] && echo 0 || echo 1)"

# ===========================================================================
# 5. memory.shared=true, on branch "main" (a protected branch), with a
#    dirty .claude/memory/ -> commits (best-effort; push will fail with no
#    remote, which the hook must swallow -- it always exits 0).
# ===========================================================================
work5="$tmp/work5"
make_fixture_repo "$work5" '{"enabled": true, "memory": {"shared": true}}'
mkdir -p "$work5/.claude/memory"
echo "lesson" > "$work5/.claude/memory/foo.md"
before5=$(git -C "$work5" rev-parse HEAD)
out=$( (cd "$work5" && "$sync" </dev/null) 2>&1 )
rc=$?
after5=$(git -C "$work5" rev-parse HEAD)
report "sync: memory.shared=true + dirty memory/ -> always exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "sync: memory.shared=true + dirty memory/ -> commits the change" "$([ "$before5" != "$after5" ] && echo 0 || echo 1)"
git -C "$work5" show --stat HEAD 2>/dev/null | grep -q "foo.md"
report "sync: commit touches .claude/memory/foo.md" "$?"

# ===========================================================================
# 6. memory.shared=true, on a non-protected branch -> does NOT commit.
# ===========================================================================
work6="$tmp/work6"
make_fixture_repo "$work6" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work6" checkout -q -b worktree-agent-xyz
mkdir -p "$work6/.claude/memory"
echo "lesson" > "$work6/.claude/memory/foo.md"
before6=$(git -C "$work6" rev-parse HEAD)
out=$( (cd "$work6" && "$sync" </dev/null) 2>&1 )
after6=$(git -C "$work6" rev-parse HEAD)
report "sync: non-protected branch -> no commit" "$([ "$before6" = "$after6" ] && echo 0 || echo 1)"

# ===========================================================================
# 7. LOOP30 (an upstream issue): refusing/unreachable origin -> the hook
#    STILL exits 0 (Stop hooks must never block) BUT (a) a one-line stderr
#    notice appears, prefixed "sync-shared-memory:", and (b) the log's LAST
#    line is a structured "<ISO-ts> <leg> fail <detail>" breadcrumb -- this
#    is the exact silent-for-a-day+ shape FIX229 closed upstream; a
#    remote that can't be reached at all (no bare repo behind "origin")
#    fails BOTH the initial push and the pull --rebase retry, landing on
#    the "pull-rebase fail" leg.
# ===========================================================================
work7="$tmp/work7"
make_fixture_repo "$work7" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work7" remote add origin "$tmp/does-not-exist-origin"
mkdir -p "$work7/.claude/memory"
echo "lesson" > "$work7/.claude/memory/foo.md"
(cd "$work7" && "$sync" </dev/null) >/dev/null 2>"$tmp/work7.stderr"
rc7=$?
err7=$(cat "$tmp/work7.stderr")
report "sync: refusing origin -> still exits 0 (never blocks)" "$([ "$rc7" -eq 0 ] && echo 0 || echo 1)"
report "sync: refusing origin -> stderr carries a 'sync-shared-memory:' notice" "$(printf '%s' "$err7" | grep -q '^sync-shared-memory: ' && echo 0 || echo 1)"
log7_last=$(tail -1 "$work7/.claude/.memory-sync.log" 2>/dev/null)
report "sync: refusing origin -> log's last line is a structured 'fail' breadcrumb" \
    "$(printf '%s' "$log7_last" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z [A-Za-z_-]+ fail ' && echo 0 || echo 1)"

# ===========================================================================
# 8. LOOP30: healthy sync (a real, writable bare "origin") -> the push
#    succeeds, the log's last line is a structured 'ok' breadcrumb, and
#    stderr stays completely silent (no notice on the happy path).
# ===========================================================================
work8="$tmp/work8"
bare8="$tmp/work8-origin.git"
git init -q --bare "$bare8"
make_fixture_repo "$work8" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work8" remote add origin "$bare8"
git -C "$work8" push -q -u origin main
mkdir -p "$work8/.claude/memory"
echo "lesson" > "$work8/.claude/memory/foo.md"
(cd "$work8" && "$sync" </dev/null) >/dev/null 2>"$tmp/work8.stderr"
rc8=$?
err8=$(cat "$tmp/work8.stderr")
report "sync: healthy push -> exits 0" "$([ "$rc8" -eq 0 ] && echo 0 || echo 1)"
report "sync: healthy push -> silent stderr (no notice)" "$([ -z "$err8" ] && echo 0 || echo 1)"
log8_last=$(tail -1 "$work8/.claude/.memory-sync.log" 2>/dev/null)
report "sync: healthy push -> log's last line is a structured 'ok' breadcrumb" \
    "$(printf '%s' "$log8_last" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z push ok ' && echo 0 || echo 1)"
git -C "$bare8" log --oneline -1 2>/dev/null | grep -q .
report "sync: healthy push -> the commit actually reached the bare origin" "$?"

# ===========================================================================
# 9. LOOP138: called as a plain script from a shell whose stdin is an open
#    pipe that never closes (an agent's Bash tool, init-generate.sh), setup
#    must not block draining stdin. `sleep | setup` keeps the pipe open for
#    the sleep's lifetime; a watchdog fails the case after 10s instead of
#    hanging the gate. As a hook (--hook), it still drains the payload.
#    The pipeline itself lives as long as the sleep, so the watchdog polls
#    for a marker written the moment setup returns.
# ===========================================================================
done9="$tmp/setup9.done"
(cd "$work3" && sleep 30 | { HOME="$fake_home" "$setup" >/dev/null 2>&1; : > "$done9"; }) &
pid9=$!
waited9=0
while [ ! -f "$done9" ] && [ "$waited9" -lt 10 ]; do
    sleep 1
    waited9=$((waited9 + 1))
done
report "setup: open, never-closing stdin -> returns without draining it" "$([ -f "$done9" ] && echo 0 || echo 1)"
pkill -P "$pid9" 2>/dev/null
kill "$pid9" 2>/dev/null
wait "$pid9" 2>/dev/null
out9=$( (cd "$work3" && printf '{"hook_event_name":"PreToolUse"}' | HOME="$fake_home" "$setup" --hook) 2>&1 )
rc9=$?
report "setup --hook: drains a hook payload and exits 0" "$([ "$rc9" -eq 0 ] && echo 0 || echo 1)"
report "setup --hook: still reports ok" "$(printf '%s' "$out9" | grep -q "ok" && echo 0 || echo 1)"

# ===========================================================================
# 10. #195: a real harness memory dir is MIGRATED into .claude/memory/, not
#    just backed up. Pre-existing memories (MEMORY.md + topic files) must
#    land in the shared store without overwriting same-name files already
#    there, the index line is appended exactly once, a re-run (and a second
#    backup of the same content) never duplicates it, and the backup stays.
# ===========================================================================
home9="$tmp/home9"
work9="$tmp/work9"
make_fixture_repo "$work9" '{"enabled": true, "memory": {"shared": true}}'
key9=$(echo "$work9" | sed 's/[^a-zA-Z0-9]/-/g')
harness9="$home9/.claude/projects/$key9/memory"
mkdir -p "$harness9"
printf '%s\n' "# Memory index" "" "- [Foo](foo.md) — a lesson about foo" "- [Bar](bar.md) — a lesson about bar" > "$harness9/MEMORY.md"
printf 'foo body from harness\n' > "$harness9/foo.md"
printf 'bar body from harness\n' > "$harness9/bar.md"
# init seeds the index and (here) a same-name topic file BEFORE running setup.
mkdir -p "$work9/.claude/memory"
printf '%s\n' "# Memory index — seed" "" "(seeded by /maxine-agents:init)" > "$work9/.claude/memory/MEMORY.md"
printf 'bar body ALREADY in the shared store\n' > "$work9/.claude/memory/bar.md"
out9=$( (cd "$work9" && HOME="$home9" "$setup" </dev/null) 2>&1 )
rc9=$?
mem9="$work9/.claude/memory"
report "migrate: exits 0" "$([ "$rc9" -eq 0 ] && echo 0 || echo 1)"
report "migrate: harness path is now a symlink to the shared store" "$([ "$(readlink "$harness9" 2>/dev/null)" = "$mem9" ] && echo 0 || echo 1)"
report "migrate: foo.md copied into .claude/memory/" "$([ "$(cat "$mem9/foo.md" 2>/dev/null)" = "foo body from harness" ] && echo 0 || echo 1)"
report "migrate: pre-existing same-name bar.md NOT overwritten" "$([ "$(cat "$mem9/bar.md" 2>/dev/null)" = "bar body ALREADY in the shared store" ] && echo 0 || echo 1)"
report "migrate: index line for foo.md present exactly once" "$([ "$(grep -cF -- '- [Foo](foo.md) — a lesson about foo' "$mem9/MEMORY.md")" = "1" ] && echo 0 || echo 1)"
report "migrate: seed header kept exactly once, no duplicated header" "$([ "$(grep -c '^# Memory index' "$mem9/MEMORY.md")" = "1" ] && echo 0 || echo 1)"
report "migrate: prints 'migrated N file(s) from <bak>'" "$(printf '%s' "$out9" | grep -Eq '^setup-shared-memory: migrated [0-9]+ file\(s\) from .*\.bak\.' && echo 0 || echo 1)"
bak9=$(ls -d "$harness9".bak.* 2>/dev/null | head -1)
report "migrate: backup dir still exists with its files" "$([ -n "$bak9" ] && [ -f "$bak9/foo.md" ] && [ -f "$bak9/MEMORY.md" ] && echo 0 || echo 1)"

# Re-run (fast path) must not duplicate the index line.
(cd "$work9" && HOME="$home9" "$setup" </dev/null) >/dev/null 2>&1
report "migrate: re-run does not duplicate the index line" "$([ "$(grep -cF -- '- [Foo](foo.md)' "$mem9/MEMORY.md")" = "1" ] && echo 0 || echo 1)"

# A second backup carrying the same content (symlink removed, real dir
# recreated) also must not duplicate, and must not collide with the first
# backup even inside the same second.
rm "$harness9"
mkdir -p "$harness9"
printf '%s\n' "# Memory index" "- [Foo](foo.md) — a lesson about foo" > "$harness9/MEMORY.md"
printf 'foo body from harness\n' > "$harness9/foo.md"
(cd "$work9" && HOME="$home9" "$setup" </dev/null) >/dev/null 2>&1
rc9b=$?
report "migrate: second backup exits 0" "$([ "$rc9b" -eq 0 ] && echo 0 || echo 1)"
report "migrate: second backup does not duplicate the index line" "$([ "$(grep -cF -- '- [Foo](foo.md)' "$mem9/MEMORY.md")" = "1" ] && echo 0 || echo 1)"
report "migrate: two distinct backups kept" "$([ "$(ls -d "$harness9".bak.* 2>/dev/null | wc -l | tr -d ' ')" = "2" ] && echo 0 || echo 1)"

# Standalone run, no seeded index in the target: MEMORY.md itself migrates.
home9c="$tmp/home9c"
work9c="$tmp/work9c"
make_fixture_repo "$work9c" '{"enabled": true, "memory": {"shared": true}}'
key9c=$(echo "$work9c" | sed 's/[^a-zA-Z0-9]/-/g')
mkdir -p "$home9c/.claude/projects/$key9c/memory"
printf '%s\n' "# Memory index" "- [Baz](baz.md) — baz" > "$home9c/.claude/projects/$key9c/memory/MEMORY.md"
printf 'baz\n' > "$home9c/.claude/projects/$key9c/memory/baz.md"
(cd "$work9c" && HOME="$home9c" "$setup" </dev/null) >/dev/null 2>&1
report "migrate: no target index -> MEMORY.md and topic file both arrive" "$([ -f "$work9c/.claude/memory/baz.md" ] && grep -qF -- '- [Baz](baz.md)' "$work9c/.claude/memory/MEMORY.md" && echo 0 || echo 1)"

# ===========================================================================
# 11. A rejected memory push must not pull unreviewed code into local main.
#     Allowance: MEMORY-ONLY drift (merge.allowedDrift, default
#     .claude/memory/*), not gate.docOnlyGlobs.
#     (a) origin gained a code commit AND another session's memory commit ->
#         the hook builds one memory commit on origin's tip with plumbing and
#         pushes it: origin keeps its code and the other memory, gains this
#         session's memory; local main's ref, index and working tree are
#         untouched and nothing from origin lands here.
#     (b) origin gained only memory commits -> rebase + push as today.
# ===========================================================================
ssm_origin_clone() {
    # <bare> <clone-dir>: a second clone with its own identity.
    git clone -q "$1" "$2" 2>/dev/null
    git -C "$2" config user.email other@example.com
    git -C "$2" config user.name "Other Session"
}

work11="$tmp/work11"
bare11="$tmp/work11-origin.git"
git init -q --bare "$bare11"
make_fixture_repo "$work11" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work11" remote add origin "$bare11"
git -C "$work11" push -q -u origin main
other11="$tmp/work11-other"
ssm_origin_clone "$bare11" "$other11"
mkdir -p "$other11/src" "$other11/.claude/memory"
echo "unreviewed code" > "$other11/src/new.sh"
git -C "$other11" add src/new.sh
git -C "$other11" commit -q -m "feat: code nobody here reviewed"
echo "other lesson" > "$other11/.claude/memory/other.md"
git -C "$other11" add .claude/memory/other.md
git -C "$other11" commit -q -m "memory: sync (other session)"
git -C "$other11" push -q origin main
origin_head11=$(git -C "$bare11" rev-parse main)
before11=$(git -C "$work11" rev-parse HEAD)
status11=$(git -C "$work11" diff HEAD --name-status)
mkdir -p "$work11/.claude/memory"
echo "lesson" > "$work11/.claude/memory/foo.md"
(cd "$work11" && "$sync" </dev/null) >"$tmp/work11.stdout" 2>"$tmp/work11.stderr"
rc11=$?
report "code-ahead origin: exits 0, silent stderr" "$([ "$rc11" -eq 0 ] && [ ! -s "$tmp/work11.stderr" ] && echo 0 || echo 1)"
report "code-ahead origin: origin is its old tip plus exactly one memory commit" \
    "$([ "$(git -C "$bare11" rev-parse main~1)" = "$origin_head11" ] && git -C "$bare11" log -1 --format=%s main | grep -q '^memory: sync ' && echo 0 || echo 1)"
report "code-ahead origin: that commit changes only this session's memory note" \
    "$([ "$(git -C "$bare11" diff --name-only "$origin_head11" main)" = ".claude/memory/foo.md" ] && echo 0 || echo 1)"
report "code-ahead origin: origin keeps its code and the other session's memory" \
    "$(git -C "$bare11" show main:src/new.sh >/dev/null 2>&1 && [ "$(git -C "$bare11" show main:.claude/memory/other.md 2>/dev/null)" = "other lesson" ] && [ "$(git -C "$bare11" show main:.claude/memory/foo.md 2>/dev/null)" = "lesson" ] && echo 0 || echo 1)"
report "code-ahead origin: local main is base + its own memory commit (ref not moved)" \
    "$([ "$(git -C "$work11" rev-parse HEAD~1)" = "$before11" ] && git -C "$work11" log -1 --format=%s | grep -q '^memory: sync ' && [ "$(git -C "$work11" rev-parse HEAD)" != "$(git -C "$bare11" rev-parse main)" ] && echo 0 || echo 1)"
report "code-ahead origin: nothing from origin landed in the working tree" \
    "$([ ! -e "$work11/src/new.sh" ] && [ ! -e "$work11/.claude/memory/other.md" ] && echo 0 || echo 1)"
report "code-ahead origin: index and working tree hold nothing beyond the hook's own commit" \
    "$([ "$(git -C "$work11" diff HEAD --name-status)" = "$status11" ] && [ -z "$(git -C "$work11" ls-files src .claude/memory/other.md)" ] && echo 0 || echo 1)"
report "code-ahead origin: no temporary index left in the git dir" \
    "$(set -- "$work11"/.git/*[sS][sS][mM]*; [ ! -e "$1" ] && echo 0 || echo 1)"
report "code-ahead origin: no rebase left half-done" "$([ ! -d "$work11/.git/rebase-merge" ] && [ ! -d "$work11/.git/rebase-apply" ] && echo 0 || echo 1)"
log11_last=$(tail -1 "$work11/.claude/.memory-sync.log" 2>/dev/null)
report "code-ahead origin: log's last line is the 'push ok' breadcrumb" \
    "$(printf '%s' "$log11_last" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z push ok ' && echo 0 || echo 1)"

# A second Stop before any pull: origin already has the first note, so only the new one is added.
echo "lesson 1b" > "$work11/.claude/memory/baz.md"
origin_mid11=$(git -C "$bare11" rev-parse main)
(cd "$work11" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11b2.stderr"
report "code-ahead origin: a second Stop adds only its new note onto origin" \
    "$([ ! -s "$tmp/work11b2.stderr" ] && [ "$(git -C "$bare11" rev-parse main~1)" = "$origin_mid11" ] && [ "$(git -C "$bare11" diff --name-only "$origin_mid11" main)" = ".claude/memory/baz.md" ] && echo 0 || echo 1)"

# A third Stop re-edits a note an earlier Stop already pushed: local main is still diverged, so the
# merge must be based on the memory that push carried, not on the commit-graph merge base.
printf -- '- [Baz](baz.md)\n' >> "$work11/.claude/memory/foo.md"
origin_mid11b=$(git -C "$bare11" rev-parse main)
(cd "$work11" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11b3.stderr"
report "code-ahead origin: a third Stop that re-edits a pushed note still pushes" \
    "$([ ! -s "$tmp/work11b3.stderr" ] && [ "$(git -C "$bare11" rev-parse main~1)" = "$origin_mid11b" ] && git -C "$bare11" show main:.claude/memory/foo.md | grep -qF 'Baz' && echo 0 || echo 1)"

# A later pull has nothing to resolve in .claude/memory/, and the next Stop pushes plainly.
git -C "$work11" pull -q --rebase --autostash origin main >/dev/null 2>&1
report "code-ahead origin: a later pull --rebase is clean" \
    "$([ ! -d "$work11/.git/rebase-merge" ] && [ ! -d "$work11/.git/rebase-apply" ] && [ "$(git -C "$work11" rev-parse HEAD)" = "$(git -C "$bare11" rev-parse main)" ] && echo 0 || echo 1)"
echo "lesson 2" > "$work11/.claude/memory/bar.md"
(cd "$work11" && "$sync" </dev/null) >/dev/null 2>&1
report "code-ahead origin: after the pull, the next memory commit reaches origin" \
    "$([ "$(git -C "$bare11" rev-parse main)" = "$(git -C "$work11" rev-parse HEAD)" ] && git -C "$bare11" show main:.claude/memory/bar.md >/dev/null 2>&1 && git -C "$bare11" show main:src/new.sh >/dev/null 2>&1 && echo 0 || echo 1)"

# (a2) origin has code and already holds this session's memory -> no push.
work11d="$tmp/work11d"
bare11d="$tmp/work11d-origin.git"
git init -q --bare "$bare11d"
make_fixture_repo "$work11d" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work11d" remote add origin "$bare11d"
git -C "$work11d" push -q -u origin main
other11d="$tmp/work11d-other"
ssm_origin_clone "$bare11d" "$other11d"
mkdir -p "$other11d/src" "$other11d/.claude/memory"
echo "unreviewed code" > "$other11d/src/new.sh"
echo "lesson" > "$other11d/.claude/memory/foo.md"
git -C "$other11d" add src/new.sh .claude/memory/foo.md
git -C "$other11d" commit -q -m "feat: code plus the same note"
git -C "$other11d" push -q origin main
origin_head11d=$(git -C "$bare11d" rev-parse main)
mkdir -p "$work11d/.claude/memory"
echo "lesson" > "$work11d/.claude/memory/foo.md"
(cd "$work11d" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11d.stderr"
rc11d=$?
report "memory already on origin: exits 0, silent stderr" "$([ "$rc11d" -eq 0 ] && [ ! -s "$tmp/work11d.stderr" ] && echo 0 || echo 1)"
report "memory already on origin: nothing pushed" "$([ "$(git -C "$bare11d" rev-parse main)" = "$origin_head11d" ] && echo 0 || echo 1)"
report "memory already on origin: log's last line is a 'push ok' breadcrumb" \
    "$(tail -1 "$work11d/.claude/.memory-sync.log" 2>/dev/null | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z push ok ' && echo 0 || echo 1)"

# (a2b) two sessions each append a different line to MEMORY.md (one already on a code-ahead origin,
#       one local) -> both lines reach origin. A note both sides changed on the same line -> defer.
ssm_index_repo() {
    # <name>: a fixture with a committed MEMORY.md and note.md on origin, plus a second clone.
    git init -q --bare "$tmp/$1-origin.git"
    make_fixture_repo "$tmp/$1" '{"enabled": true, "memory": {"shared": true}}'
    mkdir -p "$tmp/$1/.claude/memory"
    printf -- '# Memory\n- [A](a.md)\n' > "$tmp/$1/.claude/memory/MEMORY.md"
    printf 'one\ntwo\nthree\n' > "$tmp/$1/.claude/memory/note.md"
    git -C "$tmp/$1" add .claude/memory
    git -C "$tmp/$1" commit -q -m "memory: seed"
    git -C "$tmp/$1" remote add origin "$tmp/$1-origin.git"
    git -C "$tmp/$1" push -q -u origin main
    ssm_origin_clone "$tmp/$1-origin.git" "$tmp/$1-other"
    mkdir -p "$tmp/$1-other/src"
    echo "unreviewed code" > "$tmp/$1-other/src/new.sh"
}
ssm_index_repo work11g
printf -- '- [O](o.md)\n' >> "$tmp/work11g-other/.claude/memory/MEMORY.md"
git -C "$tmp/work11g-other" add src/new.sh .claude/memory/MEMORY.md
git -C "$tmp/work11g-other" commit -q -m "feat: code, plus the other session's index line"
git -C "$tmp/work11g-other" push -q origin main
origin_head11g=$(git -C "$tmp/work11g-origin.git" rev-parse main)
printf -- '- [L](l.md)\n' >> "$tmp/work11g/.claude/memory/MEMORY.md"
(cd "$tmp/work11g" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11g.stderr"
idx11g=$(git -C "$tmp/work11g-origin.git" show main:.claude/memory/MEMORY.md 2>/dev/null)
report "index appends: both sessions' MEMORY.md lines reach origin" \
    "$([ ! -s "$tmp/work11g.stderr" ] && [ "$(git -C "$tmp/work11g-origin.git" rev-parse main~1)" = "$origin_head11g" ] && printf '%s\n' "$idx11g" | grep -qxF -- '- [O](o.md)' && printf '%s\n' "$idx11g" | grep -qxF -- '- [L](l.md)' && printf '%s\n' "$idx11g" | grep -qxF -- '- [A](a.md)' && echo 0 || echo 1)"

ssm_index_repo work11h
printf 'one\nTWO-other\nthree\n' > "$tmp/work11h-other/.claude/memory/note.md"
git -C "$tmp/work11h-other" add src/new.sh .claude/memory/note.md
git -C "$tmp/work11h-other" commit -q -m "feat: code, plus a rewrite of the same note line"
git -C "$tmp/work11h-other" push -q origin main
origin_head11h=$(git -C "$tmp/work11h-origin.git" rev-parse main)
printf 'one\nTWO-local\nthree\n' > "$tmp/work11h/.claude/memory/note.md"
(cd "$tmp/work11h" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11h.stderr"
report "same-line conflict: origin untouched" "$([ "$(git -C "$tmp/work11h-origin.git" rev-parse main)" = "$origin_head11h" ] && echo 0 || echo 1)"
report "same-line conflict: defers with one pull-deferred line and breadcrumb" \
    "$([ "$(wc -l < "$tmp/work11h.stderr" | tr -d ' ')" = "1" ] && grep -q '^sync-shared-memory: pull-deferred: ' "$tmp/work11h.stderr" && tail -1 "$tmp/work11h/.claude/.memory-sync.log" | grep -q ' pull-deferred fail ' && echo 0 || echo 1)"
report "same-line conflict: no temporary file left in the git dir" \
    "$(set -- "$tmp/work11h"/.git/*[sS][sS][mM]*; [ ! -e "$1" ] && echo 0 || echo 1)"

# (a2c) a forged Memory-Of: line on origin cannot pull the merge base back: another clone deletes a
#       note this clone already pulled, in a code commit whose body names the seed commit.
ssm_index_repo work11i
printf 'x\n' > "$tmp/work11i-other/.claude/memory/x.md"
git -C "$tmp/work11i-other" add .claude/memory/x.md
git -C "$tmp/work11i-other" commit -q -m "memory: sync (other session)"
git -C "$tmp/work11i-other" push -q origin main
git -C "$tmp/work11i" pull -q --ff-only origin main >/dev/null 2>&1
seed11i=$(git -C "$tmp/work11i" rev-list --max-parents=0 HEAD)
git -C "$tmp/work11i-other" rm -q .claude/memory/x.md
git -C "$tmp/work11i-other" add src/new.sh
git -C "$tmp/work11i-other" commit -q -m "feat: code, and x.md removed" -m "Memory-Of: $seed11i"
git -C "$tmp/work11i-other" push -q origin main
printf 'local\n' > "$tmp/work11i/.claude/memory/foo.md"
(cd "$tmp/work11i" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11i.stderr"
report "forged Memory-Of: the sync still pushes" \
    "$([ ! -s "$tmp/work11i.stderr" ] && git -C "$tmp/work11i-origin.git" show main:.claude/memory/foo.md >/dev/null 2>&1 && echo 0 || echo 1)"
report "forged Memory-Of: a note origin deleted stays deleted" \
    "$(git -C "$tmp/work11i-origin.git" show main:.claude/memory/x.md >/dev/null 2>&1 && echo 1 || echo 0)"

# (a2d) two diverged machines, both with memory.shared, both behind a code-ahead origin, take
#       turns: each run pushes exactly one memory commit and origin's index keeps both machines' lines.
ssm_index_repo work11j
ssm_origin_clone "$tmp/work11j-origin.git" "$tmp/work11j-b"
mkdir -p "$tmp/work11j-b/.claude"
printf '%s' '{"enabled": true, "memory": {"shared": true}}' > "$tmp/work11j-b/.claude/maxine-agents.json"
git -C "$tmp/work11j-other" add src/new.sh
git -C "$tmp/work11j-other" commit -q -m "feat: code neither machine pulled"
git -C "$tmp/work11j-other" push -q origin main
ssm_turn() {
    # <checkout> <label> <line to append to MEMORY.md>
    local before after rc
    before=$(git -C "$tmp/work11j-origin.git" rev-parse main)
    printf -- '%s\n' "$3" >> "$1/.claude/memory/MEMORY.md"
    (cd "$1" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11j.stderr"
    rc=$?
    after=$(git -C "$tmp/work11j-origin.git" rev-parse main)
    report "two machines, $2: exits 0, silent, origin grows by one memory commit" \
        "$([ "$rc" -eq 0 ] && [ ! -s "$tmp/work11j.stderr" ] && [ "$(git -C "$tmp/work11j-origin.git" rev-parse main~1)" = "$before" ] && [ "$after" != "$before" ] && git -C "$tmp/work11j-origin.git" log -1 --format=%s main | grep -q '^memory: sync ' && echo 0 || echo 1)"
}
ssm_turn "$tmp/work11j" "A appends" '- [LA](la.md)'
ssm_turn "$tmp/work11j-b" "B appends" '- [LB](lb.md)'
ssm_turn "$tmp/work11j" "A appends again" '- [LA2](la2.md)'
idx11j=$(git -C "$tmp/work11j-origin.git" show main:.claude/memory/MEMORY.md 2>/dev/null)
report "two machines: origin's MEMORY.md holds both machines' lines" \
    "$(for l in '- [A](a.md)' '- [LA](la.md)' '- [LB](lb.md)' '- [LA2](la2.md)'; do printf '%s\n' "$idx11j" | grep -qxF -- "$l" || { echo 1; exit; }; done; echo 0)"

# (a3) origin moves between the fetch and the push: fetches come from a stale
#      copy, pushes go to the real origin, so the lease refuses every time.
#      One retry from a fresh fetch, then defer.
work11e="$tmp/work11e"
bare11e="$tmp/work11e-origin.git"
stale11e="$tmp/work11e-stale.git"
git init -q --bare "$bare11e"
make_fixture_repo "$work11e" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work11e" remote add origin "$bare11e"
git -C "$work11e" push -q -u origin main
other11e="$tmp/work11e-other"
ssm_origin_clone "$bare11e" "$other11e"
mkdir -p "$other11e/src"
echo "unreviewed code" > "$other11e/src/new.sh"
git -C "$other11e" add src/new.sh
git -C "$other11e" commit -q -m "feat: code nobody here reviewed"
git -C "$other11e" push -q origin main
git clone -q --bare "$bare11e" "$stale11e" 2>/dev/null
echo "more code" > "$other11e/src/more.sh"
git -C "$other11e" add src/more.sh
git -C "$other11e" commit -q -m "feat: origin moved again"
git -C "$other11e" push -q origin main
origin_head11e=$(git -C "$bare11e" rev-parse main)
git -C "$work11e" config remote.origin.pushurl "$bare11e"
git -C "$work11e" config remote.origin.url "$stale11e"
before11e=$(git -C "$work11e" rev-parse HEAD)
mkdir -p "$work11e/.claude/memory"
echo "lesson" > "$work11e/.claude/memory/foo.md"
(cd "$work11e" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11e.stderr"
rc11e=$?
report "origin moves under the lease: exits 0" "$([ "$rc11e" -eq 0 ] && echo 0 || echo 1)"
report "origin moves under the lease: origin untouched" "$([ "$(git -C "$bare11e" rev-parse main)" = "$origin_head11e" ] && echo 0 || echo 1)"
report "origin moves under the lease: exactly one retry (two refused pushes)" \
    "$([ "$(grep -c '^lease refused' "$work11e/.claude/.memory-sync.log" 2>/dev/null)" = "2" ] && echo 0 || echo 1)"
report "origin moves under the lease: one deferral line on stderr" \
    "$([ "$(wc -l < "$tmp/work11e.stderr" | tr -d ' ')" = "1" ] && grep -q '^sync-shared-memory: pull-deferred: ' "$tmp/work11e.stderr" && echo 0 || echo 1)"
report "origin moves under the lease: memory commit kept local, nothing pulled" \
    "$([ "$(git -C "$work11e" rev-parse HEAD~1)" = "$before11e" ] && [ ! -e "$work11e/src/new.sh" ] && echo 0 || echo 1)"
report "origin moves under the lease: log's last line is a 'pull-deferred fail' breadcrumb" \
    "$(tail -1 "$work11e/.claude/.memory-sync.log" 2>/dev/null | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z pull-deferred fail ' && echo 0 || echo 1)"

# (a4) a redaction hold still wins over a code-ahead origin: a non-private
#      origin whose private-repository list was never fetched -> nothing
#      committed or pushed.
work11f="$tmp/work11f"
bare11f="$tmp/work11f-origin.git"
git init -q --bare "$bare11f"
make_fixture_repo "$work11f" '{"enabled": true, "memory": {"shared": true}, "redact": {"enabled": true}}'
git -C "$work11f" remote add origin git@github.com:acme/pubrepo.git
git -C "$work11f" config "url.$bare11f.insteadOf" git@github.com:acme/pubrepo.git
git -C "$work11f" push -q -u origin main 2>/dev/null
other11f="$tmp/work11f-other"
ssm_origin_clone "$bare11f" "$other11f"
mkdir -p "$other11f/src"
echo "unreviewed code" > "$other11f/src/new.sh"
git -C "$other11f" add src/new.sh
git -C "$other11f" commit -q -m "feat: code nobody here reviewed"
git -C "$other11f" push -q origin main
origin_head11f=$(git -C "$bare11f" rev-parse main)
before11f=$(git -C "$work11f" rev-parse HEAD)
mkdir -p "$work11f/.claude/memory" "$tmp/redact-never"
echo "lesson" > "$work11f/.claude/memory/foo.md"
(cd "$work11f" && MAXINE_AGENTS_REDACT_HOME="$tmp/redact-never" MAXINE_AGENTS_REDACT_GH=devloop-no-gh-here "$sync" </dev/null) >/dev/null 2>&1
report "redaction hold: nothing pushed" "$([ "$(git -C "$bare11f" rev-parse main)" = "$origin_head11f" ] && echo 0 || echo 1)"
report "redaction hold: nothing committed" "$([ "$(git -C "$work11f" rev-parse HEAD)" = "$before11f" ] && echo 0 || echo 1)"
report "redaction hold: log's last line is a 'redact fail' breadcrumb" \
    "$(tail -1 "$work11f/.claude/.memory-sync.log" 2>/dev/null | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z redact fail ' && echo 0 || echo 1)"

# (b) memory-only drift still integrates.
work11b="$tmp/work11b"
bare11b="$tmp/work11b-origin.git"
git init -q --bare "$bare11b"
make_fixture_repo "$work11b" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work11b" remote add origin "$bare11b"
git -C "$work11b" push -q -u origin main
other11b="$tmp/work11b-other"
ssm_origin_clone "$bare11b" "$other11b"
mkdir -p "$other11b/.claude/memory"
echo "other lesson" > "$other11b/.claude/memory/other.md"
git -C "$other11b" add .claude/memory/other.md
git -C "$other11b" commit -q -m "memory: sync (other session)"
git -C "$other11b" push -q origin main
mkdir -p "$work11b/.claude/memory"
echo "lesson" > "$work11b/.claude/memory/foo.md"
(cd "$work11b" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11b.stderr"
rc11b=$?
report "memory-only drift: exits 0, silent stderr" "$([ "$rc11b" -eq 0 ] && [ ! -s "$tmp/work11b.stderr" ] && echo 0 || echo 1)"
report "memory-only drift: other session's memory was integrated" "$([ -f "$work11b/.claude/memory/other.md" ] && echo 0 || echo 1)"
report "memory-only drift: both memory files reached origin" \
    "$([ "$(git -C "$bare11b" rev-parse main)" = "$(git -C "$work11b" rev-parse HEAD)" ] && git -C "$bare11b" show main:.claude/memory/foo.md >/dev/null 2>&1 && git -C "$bare11b" show main:.claude/memory/other.md >/dev/null 2>&1 && echo 0 || echo 1)"
log11b_last=$(tail -1 "$work11b/.claude/.memory-sync.log" 2>/dev/null)
report "memory-only drift: log's last line is the 'push ok' breadcrumb" \
    "$(printf '%s' "$log11b_last" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z push ok ' && echo 0 || echo 1)"

# (c) the push is rejected but the fetch fails: the drift cannot be checked,
#     so nothing is integrated (no fallback to an unchecked `git pull`).
#     Push goes to the real bare (rejected: origin moved), fetch to a path
#     that does not exist.
work11c="$tmp/work11c"
bare11c="$tmp/work11c-origin.git"
git init -q --bare "$bare11c"
make_fixture_repo "$work11c" '{"enabled": true, "memory": {"shared": true}}'
git -C "$work11c" remote add origin "$bare11c"
git -C "$work11c" push -q -u origin main
other11c="$tmp/work11c-other"
ssm_origin_clone "$bare11c" "$other11c"
mkdir -p "$other11c/src"
echo "unreviewed code" > "$other11c/src/new.sh"
git -C "$other11c" add src/new.sh
git -C "$other11c" commit -q -m "feat: code nobody here reviewed"
git -C "$other11c" push -q origin main
git -C "$work11c" config remote.origin.pushurl "$bare11c"
git -C "$work11c" config remote.origin.url "$tmp/no-such-origin.git"
before11c=$(git -C "$work11c" rev-parse HEAD)
mkdir -p "$work11c/.claude/memory"
echo "lesson" > "$work11c/.claude/memory/foo.md"
(cd "$work11c" && "$sync" </dev/null) >/dev/null 2>"$tmp/work11c.stderr"
rc11c=$?
report "fetch fails: exits 0" "$([ "$rc11c" -eq 0 ] && echo 0 || echo 1)"
report "fetch fails: memory commit kept local on top of the old base" \
    "$([ "$(git -C "$work11c" rev-parse HEAD~1)" = "$before11c" ] && echo 0 || echo 1)"
report "fetch fails: nothing from origin landed" "$([ ! -e "$work11c/src/new.sh" ] && echo 0 || echo 1)"
report "fetch fails: says so on stderr" "$(grep -qF 'could not fetch origin/main' "$tmp/work11c.stderr" && echo 0 || echo 1)"
log11c_last=$(tail -1 "$work11c/.claude/.memory-sync.log" 2>/dev/null)
report "fetch fails: log's last line is a 'git-fetch fail' breadcrumb" \
    "$(printf '%s' "$log11c_last" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z git-fetch fail ' && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-memory-bridge: ok"
    exit 0
fi
echo "check-memory-bridge: $fail check(s) FAILED" >&2
exit 1
