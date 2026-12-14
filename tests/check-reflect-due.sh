#!/bin/bash
# tests/check-reflect-due.sh -- selftest for plugins/maxine-agents/scripts/
# reflect-due.sh (LOOP5, ported from the upstream repository's scripts/check-reflect-due.sh).
#
# Asserts:
#   1. no marker recorded -> the first check writes a baseline marker keyed
#      base_ts (never "ts", so reflect.md's SINCE keeps its 48h fallback) and
#      is not due (exit 1); due again once a threshold passes that baseline.
#   2. `record` writes the `{"ts":...,"merge_count":N}` marker at the CURRENT
#      merge count (commits on the fixture's main-line ref).
#   3. shortly after a record, few commits, recent ts -> NOT due, exit 1.
#   4. >= --merge-cadence commits since the recorded count -> due, exit 0,
#      reason names the merge count.
#   5. `record` resets the clock (re-recording after the merge-cadence trigger
#      makes an immediate re-check NOT due again).
#   6. session-boundary (age) fallback: recent merge count but an old `--now`
#      relative to the recorded ts (>= --max-age-hours) -> due, exit 0, reason
#      names the age.
#   7. a malformed/unparseable marker is treated as never-reflected -> due.
#  10. an unwritable baseline answers not due, says "baseline NOT recorded"
#      and warns once on stderr.
#  11. a symlink at the marker path is refused by check and record, and its
#      target is never created.
#
# Pure bash + git against a throwaway `git init` fixture; every invocation
# passes `--repo`/`--now` overrides so hermetic timestamps never depend on
# wall-clock and the real repo's `.claude/.last-reflect` is never read or
# written. bash-3.2-safe.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
under_test="$repo_root/plugins/maxine-agents/scripts/reflect-due.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

scratch=$(mktemp -d -t check-reflect-due-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

fixture="$scratch/repo"
mkdir -p "$fixture"
( cd "$fixture" && git init -q -b main && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty ) >/dev/null 2>&1

marker="$fixture/.claude/.last-reflect"

# -- 1. no marker -> the first check records a baseline, not due -----------
out=$("$under_test" check --repo "$fixture" --now "2026-07-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "no marker -> first check not due, exit 1" 0 || report "no marker exited $rc (expected 1): $out" 1
case "$out" in *"not due: first check, baseline recorded"*) report "reason names the baseline" 0 ;; *) report "unexpected reason: $out" 1 ;; esac
content=$(cat "$marker" 2>/dev/null)
case "$content" in
    *'"ts":'*) report "the baseline marker uses a real pass's \"ts\" key: $content" 1 ;;
    *'"base_ts":"2026-07-01T00:00:00Z"'*'"merge_count":1'*) report "the first check writes the baseline marker {base_ts, merge_count:1}, no ts" 0 ;;
    *) report "expected a baseline marker at $marker, got: $content" 1 ;;
esac
# reflect.md's SINCE lines, extracted verbatim: a baseline is no prior pass, so the 48h fallback holds.
since_src=$(grep -E '^ *SINCE=\$\(sed |^ *\[ -n "\$SINCE" \] \|\| SINCE=' "$repo_root/plugins/maxine-agents/commands/reflect.md")
[ "$(printf '%s\n' "$since_src" | grep -c .)" = "2" ] \
    && report "reflect.md's two SINCE lines extracted" 0 \
    || report "could not extract reflect.md's SINCE lines: [$since_src]" 1
fb_before=$(date -u -v-48H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-48 hours" +%Y-%m-%dT%H:%M:%SZ)
since=$(cd "$fixture" && eval "$since_src" && printf '%s' "$SINCE")
fb_after=$(date -u -v-48H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-48 hours" +%Y-%m-%dT%H:%M:%SZ)
if [ -n "$since" ] && ! [ "$since" \< "$fb_before" ] && ! [ "$since" \> "$fb_after" ]; then
    report "after a baseline, reflect.md's SINCE is the 48h fallback ($since)" 0
else
    report "after a baseline, reflect.md's SINCE is [$since], expected the 48h fallback [$fb_before..$fb_after]" 1
fi
out=$("$under_test" check --repo "$fixture" --max-age-hours 24 --now "2026-07-01T01:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "1h after the baseline -> still not due" 0 || report "expected exit 1 after the baseline, got $rc: $out" 1
out=$("$under_test" check --repo "$fixture" --max-age-hours 24 --now "2026-07-02T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "24h past the baseline (>= max-age 24h) -> due again" 0 || report "expected exit 0 past the baseline, got $rc: $out" 1
case "$out" in *"session boundary -- 24h"*) report "the due verdict is the age leg, counted from base_ts" 0 ;; *) report "expected the age leg from base_ts: $out" 1 ;; esac
rm -f "${marker:?}"

# -- 2. record writes {"ts":...,"merge_count":N} at the current count ------
out=$("$under_test" record --repo "$fixture" --now "2026-07-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "record exits 0" 0 || report "record exited $rc (expected 0): $out" 1
[ -f "$marker" ] && report "record creates the marker file" 0 || report "marker was not created at $marker" 1
content=$(cat "$marker" 2>/dev/null)
case "$content" in
    *'"ts":"2026-07-01T00:00:00Z"'*'"merge_count":1'*) report 'marker content matches {ts, merge_count:1} (1 seed commit)' 0 ;;
    *) report "unexpected marker content: $content" 1 ;;
esac

# -- 3. shortly after, 0 new commits, recent ts -> not due ------------------
out=$("$under_test" check --repo "$fixture" --now "2026-07-01T02:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "0 merges since + 2h age -> not due, exit 1" 0 || report "expected exit 1, got $rc: $out" 1
case "$out" in *"not due"*) report "reason says 'not due'" 0 ;; *) report "unexpected reason: $out" 1 ;; esac

# -- 4. merge-cadence trigger: >= --merge-cadence commits since record -----
for i in 1 2 3 4 5 6 7 8 9 10; do
    ( cd "$fixture" && git -c user.email=t@t.com -c user.name=t commit -q -m "c$i" --allow-empty ) >/dev/null 2>&1
done
out=$("$under_test" check --repo "$fixture" --merge-cadence 10 --now "2026-07-01T03:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "10 merges since last reflect (>= cadence 10) -> due, exit 0" 0 || report "expected exit 0, got $rc: $out" 1
case "$out" in *"10 merges"*"cadence 10"*) report "reason names the merge count + cadence" 0 ;; *) report "unexpected reason: $out" 1 ;; esac

# Below-cadence boundary: a cadence of 11 should NOT trigger on the same 10 commits.
out=$("$under_test" check --repo "$fixture" --merge-cadence 11 --now "2026-07-01T03:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "10 merges since last reflect (< cadence 11) -> not due, exit 1" 0 || report "expected exit 1, got $rc: $out" 1

# -- 5. record resets the clock ---------------------------------------------
"$under_test" record --repo "$fixture" --now "2026-07-01T03:00:00Z" >/dev/null 2>&1
out=$("$under_test" check --repo "$fixture" --merge-cadence 10 --now "2026-07-01T03:05:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "re-record resets the clock -- immediate re-check is not due" 0 || report "expected exit 1 right after record, got $rc: $out" 1

# -- 6. session-boundary (age) fallback --------------------------------------
out=$("$under_test" check --repo "$fixture" --max-age-hours 24 --now "2026-07-02T10:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "31h since last reflect (>= max-age 24h), 0 new merges -> due (session boundary), exit 0" 0 || report "expected exit 0, got $rc: $out" 1
case "$out" in *"session boundary"*"31h"*) report "reason names the session boundary + age" 0 ;; *) report "unexpected reason: $out" 1 ;; esac

# Below the age boundary: 23h should NOT trigger.
out=$("$under_test" check --repo "$fixture" --max-age-hours 24 --now "2026-07-02T02:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "23h since last reflect (< max-age 24h) -> not due, exit 1" 0 || report "expected exit 1, got $rc: $out" 1

# -- 7. malformed marker -> treated as never-reflected -> due --------------
echo 'not-json-at-all' > "$marker"
out=$("$under_test" check --repo "$fixture" --now "2026-07-01T03:06:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "unparseable marker -> due, exit 0" 0 || report "expected exit 0 on unparseable marker, got $rc: $out" 1
case "$out" in *"unparseable"*) report "reason names the marker as unparseable" 0 ;; *) report "unexpected reason: $out" 1 ;; esac

# -- 8. counting basis is origin/main, not local main (an upstream issue) -------
# The /orchestrate worktree-ships-via-`gh pr merge` pattern: local `main` in
# a session's checkout never advances even as origin/main races ahead. Prove
# the fix counts origin/main by simulating exactly that -- an "other clone"
# pushes merges straight to a shared bare "origin" while this fixture's own
# local `main` never moves.
origin_bare="$scratch/origin.git"
git init -q --bare -b main "$origin_bare" >/dev/null 2>&1

fixture2="$scratch/repo2"
mkdir -p "$fixture2"
( cd "$fixture2" && git init -q -b main \
    && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty \
    && git remote add origin "$origin_bare" \
    && git push -q origin main ) >/dev/null 2>&1

"$under_test" record --repo "$fixture2" --now "2026-07-01T00:00:00Z" >/dev/null 2>&1

other_clone="$scratch/other-clone"
git clone -q "$origin_bare" "$other_clone" >/dev/null 2>&1
( cd "$other_clone" \
    && for i in 1 2 3 4 5 6 7 8 9 10 11; do git -c user.email=t@t.com -c user.name=t commit -q -m "o$i" --allow-empty; done \
    && git push -q origin main ) >/dev/null 2>&1

local_main_count=$(git -C "$fixture2" rev-list --count main 2>/dev/null)
[ "$local_main_count" = "1" ] && report "local main did NOT advance (still 1 commit -- the worktree-orchestration pattern)" 0 || report "fixture setup bug: local main count is $local_main_count, expected 1" 1

out=$("$under_test" check --repo "$fixture2" --merge-cadence 10 --now "2026-07-01T01:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "origin/main ahead of local main by 11 (>= cadence 10) -> due, exit 0 (an upstream issue)" 0 || report "expected exit 0 counting origin/main, got $rc: $out" 1
case "$out" in *"11 merges"*"cadence 10"*) report "reason names the origin/main-derived merge count" 0 ;; *) report "unexpected reason (still counting local main?): $out" 1 ;; esac

# -- 9. a local branch named "origin/main" must not stand in for the remote one (LOOP200) ----
# Park a decoy branch literally named origin/main on fixture2's own (1-commit) main: counted by short
# name it would read as 1 merge (not due); the exact remote-tracking ref still says 11.
git -C "$fixture2" update-ref refs/heads/origin/main "$(git -C "$fixture2" rev-parse refs/heads/main)"
out=$("$under_test" check --repo "$fixture2" --merge-cadence 10 --now "2026-07-01T01:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "a local branch named origin/main does not change the count (still due) (LOOP200)" 0 || report "decoy origin/main branch hid the due state, rc=$rc: $out" 1
case "$out" in *"11 merges"*) report "decoy branch: count still derived from the remote (11 merges)" 0 ;; *) report "decoy branch changed the merge count: $out" 1 ;; esac
git -C "$fixture2" update-ref -d refs/heads/origin/main

# -- 10. an unwritable baseline says so, warns once on stderr, stays not due -----------------
fixture3="$scratch/repo3"
git clone -q "$origin_bare" "$fixture3" >/dev/null 2>&1
: > "$fixture3/.claude"
refs_before=$(git ls-remote "$origin_bare")
out=$("$under_test" check --repo "$fixture3" --now "2026-07-01T00:00:00Z" 2>"$scratch/uw-err.txt"); rc=$?
[ "$rc" -eq 1 ] && report "unwritable .claude -> first check not due, exit 1" 0 || report "unwritable .claude exited $rc (expected 1): $out" 1
case "$out" in
    *"not due: first check, baseline NOT recorded ("*"/.claude/.last-reflect unwritable)"*) report "unwritable .claude: the verdict says the baseline was NOT recorded" 0 ;;
    *) report "unwritable .claude: unexpected verdict: $out" 1 ;;
esac
err_lines=$(grep -c . "$scratch/uw-err.txt")
[ "$err_lines" = "1" ] && grep -q "WARNING" "$scratch/uw-err.txt" \
    && report "unwritable .claude: stderr carries the one warning and nothing else" 0 \
    || report "unwritable .claude: expected exactly one WARNING line on stderr, got [$(cat "$scratch/uw-err.txt")]" 1
[ "$refs_before" = "$(git ls-remote "$origin_bare")" ] \
    && report "unwritable .claude: no ref is written on origin" 0 \
    || report "unwritable .claude: origin's refs changed" 1

# -- 11. a symlink at the marker path is refused by check and record; its target is never created --
fixture4="$scratch/repo4"
git clone -q "$origin_bare" "$fixture4" >/dev/null 2>&1
mkdir -p "$fixture4/.claude" "$scratch/outside"
planted="$scratch/outside/planted"
ln -s "$planted" "$fixture4/.claude/.last-reflect"
out=$("$under_test" check --repo "$fixture4" --now "2026-07-01T00:00:00Z" 2>/dev/null); rc=$?
[ "$rc" -eq 1 ] && report "symlinked marker: check is not due, exit 1" 0 || report "symlinked marker: check exited $rc (expected 1): $out" 1
case "$out" in *"baseline NOT recorded"*"symlink"*) report "symlinked marker: check says the baseline was NOT recorded" 0 ;; *) report "symlinked marker: unexpected verdict: $out" 1 ;; esac
out=$("$under_test" record --repo "$fixture4" --now "2026-07-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "symlinked marker: record fails loudly, exit 1" 0 || report "symlinked marker: record exited $rc (expected 1): $out" 1
[ -e "$planted" ] \
    && report "symlinked marker: the symlink's target was created: $(cat "$planted")" 1 \
    || report "symlinked marker: neither check nor record created the symlink's target" 0

# -- 11. a repo whose default branch is master (origin HEAD set): fetch and count follow master ---------
morigin="$scratch/morigin.git"
git init -q --bare -b master "$morigin" >/dev/null 2>&1
mfix="$scratch/mrepo"
mkdir -p "$mfix"
( cd "$mfix" && git init -q -b master \
    && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty \
    && git remote add origin "$morigin" \
    && git push -q origin master \
    && git remote set-head origin master ) >/dev/null 2>&1
"$under_test" record --repo "$mfix" --now "2026-07-01T00:00:00Z" >/dev/null 2>&1
mother="$scratch/mother-clone"
git clone -q "$morigin" "$mother" >/dev/null 2>&1
( cd "$mother" \
    && for i in 1 2 3 4 5 6 7 8 9 10 11; do git -c user.email=t@t.com -c user.name=t commit -q -m "m$i" --allow-empty; done \
    && git push -q origin master ) >/dev/null 2>&1
merr=$("$under_test" check --repo "$mfix" --merge-cadence 10 --now "2026-07-01T01:00:00Z" 2>&1 >/dev/null)
mout=$("$under_test" check --repo "$mfix" --merge-cadence 10 --now "2026-07-01T01:00:00Z" 2>/dev/null)
case "$merr" in *"fetch origin/main failed"*) report "master repo: false 'fetch origin/main failed' line: $merr" 1 ;; *) report "master repo: no false 'fetch origin/main failed' line" 0 ;; esac
case "$mout" in *"11 merges"*) report "master repo: the count reads refs/remotes/origin/master after fetching it (11 merges)" 0 ;; *) report "master repo: expected 11 merges from origin/master: $mout" 1 ;; esac

# -- 12. no origin, one unreachable remote with a master branch and no HEAD: origin's local refs only, no wait ----
ufix="$scratch/urepo"
mkdir -p "$ufix"
( cd "$ufix" && git init -q -b master \
    && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty \
    && git remote add upstream ssh://example.invalid/x \
    && git update-ref refs/remotes/upstream/master HEAD ) >/dev/null 2>&1
ustart=$(date +%s)
GIT_SSH_COMMAND='sleep 25 #' "$under_test" check --repo "$ufix" --now "2026-07-01T00:00:00Z" >/dev/null 2>&1
uelapsed=$(( $(date +%s) - ustart ))
[ "$uelapsed" -lt 5 ] \
    && report "no origin, unreachable upstream: check finishes in under 5 s (${uelapsed}s)" 0 \
    || report "no origin, unreachable upstream: check took ${uelapsed}s (asked a remote?)" 1

# -- 13. origin/HEAD names a branch that does not exist: fetch and count follow origin/main --------------
dorigin="$scratch/dorigin.git"
git init -q --bare -b main "$dorigin" >/dev/null 2>&1
dfix="$scratch/drepo"
mkdir -p "$dfix"
( cd "$dfix" && git init -q -b main \
    && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty \
    && git remote add origin "$dorigin" \
    && git push -q origin main \
    && git fetch -q origin \
    && git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master ) >/dev/null 2>&1
"$under_test" record --repo "$dfix" --now "2026-07-01T00:00:00Z" >/dev/null 2>&1
dother="$scratch/dother-clone"
git clone -q "$dorigin" "$dother" >/dev/null 2>&1
( cd "$dother" \
    && for i in 1 2 3 4 5 6 7 8 9 10 11; do git -c user.email=t@t.com -c user.name=t commit -q -m "m$i" --allow-empty; done \
    && git push -q origin main ) >/dev/null 2>&1
derr=$("$under_test" check --repo "$dfix" --merge-cadence 10 --now "2026-07-01T01:00:00Z" 2>&1 >/dev/null)
dout=$("$under_test" check --repo "$dfix" --merge-cadence 10 --now "2026-07-01T01:00:00Z" 2>/dev/null)
case "$derr" in *"fetch origin/master failed"*) report "dangling origin/HEAD: 'fetch origin/master failed' line: $derr" 1 ;; *) report "dangling origin/HEAD: no 'fetch origin/master failed' line" 0 ;; esac
case "$dout" in *"11 merges"*) report "dangling origin/HEAD: the count reads refs/remotes/origin/main after fetching it (11 merges)" 0 ;; *) report "dangling origin/HEAD: expected 11 merges from origin/main: $dout" 1 ;; esac

# -- 14. cadence.reflect.{merges,mode} from config; flags still win ---------------------------------------
cfix="$scratch/cfg"
mkdir -p "$cfix/.claude"
( cd "$cfix" && git init -q -b main && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty ) >/dev/null 2>&1
printf '%s\n' '{"cadence":{"reflect":{"merges":3}}}' > "$cfix/.claude/maxine-agents.json"
rd() { ( cd "$cfix" && env -u _MAXINE_AGENTS_ROOT_CACHE -u _MAXINE_AGENTS_CFG_LOADED "$under_test" "$@" --repo "$cfix" --now "2026-07-01T01:00:00Z" ); }
rd record >/dev/null 2>&1
for i in 1 2 3; do ( cd "$cfix" && git -c user.email=t@t.com -c user.name=t commit -q -m "m$i" --allow-empty ) >/dev/null 2>&1; done
out=$(rd check 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "cadence.reflect.merges=3 with 3 merges -> due" 0 || report "merges=3 knob ignored (rc $rc): $out" 1
out=$(rd check --merge-cadence 10 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "--merge-cadence flag wins over the knob" 0 || report "flag did not win (rc $rc): $out" 1
printf '%s\n' '{"cadence":{"reflect":{"merges":3,"mode":"nudge"}}}' > "$cfix/.claude/maxine-agents.json"
out=$(rd check 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "mode nudge: due check exits 1" 0 || report "mode nudge rc $rc: $out" 1
case "$out" in "nudge: reflect -- "*) report "mode nudge prints the nudge line" 0 ;; *) report "mode nudge line missing: $out" 1 ;; esac
printf '%s\n' '{"cadence":{"reflect":{"merges":3,"mode":"off"}}}' > "$cfix/.claude/maxine-agents.json"
out=$(rd check 2>&1); rc=$?
[ "$rc" -eq 1 ] && [ -z "$out" ] && report "mode off: silent, exit 1" 0 || report "mode off rc $rc out: $out" 1
printf '%s\n' '{"cadence":{"reflect":{"merges":3,"mode":"bogus"}}}' > "$cfix/.claude/maxine-agents.json"
out=$(rd check 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "unknown mode reads as auto (due)" 0 || report "unknown mode rc $rc: $out" 1
case "$out" in *"unknown cadence.reflect.mode"*) report "unknown mode warns" 0 ;; *) report "unknown mode no warning: $out" 1 ;; esac

# -- 15. 0 disables a leg; both 0 never fires; an escape byte in a mode is cleaned in the warning; mode off writes no marker --
zfix="$scratch/zero"
mkdir -p "$zfix/.claude"
( cd "$zfix" && git init -q -b main && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty ) >/dev/null 2>&1
"$under_test" record --repo "$zfix" --now "2026-07-01T00:00:00Z" >/dev/null 2>&1
for i in 1 2 3; do ( cd "$zfix" && git -c user.email=t@t.com -c user.name=t commit -q -m "m$i" --allow-empty ) >/dev/null 2>&1; done
out=$("$under_test" check --repo "$zfix" --merge-cadence 0 --max-age-hours 0 --now "2026-08-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "both legs 0: never due (rc 1)" 0 || report "both legs 0 rc $rc: $out" 1
out=$("$under_test" check --repo "$zfix" --merge-cadence 0 --max-age-hours 24 --now "2026-08-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "merges 0: the age leg still fires" 0 || report "merges 0 rc $rc: $out" 1
out=$("$under_test" check --repo "$zfix" --merge-cadence 2 --max-age-hours 0 --now "2026-08-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "age 0: the merges leg still fires" 0 || report "age 0 rc $rc: $out" 1
out=$("$under_test" check --repo "$zfix" --merge-cadence 0 --max-age-hours 24 --now "2026-07-01T01:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "merges 0 and a young marker: not due" 0 || report "merges 0 young rc $rc: $out" 1
printf '%s\n' '{"cadence":{"reflect":{"merges":0,"maxAgeHours":0}}}' > "$zfix/.claude/maxine-agents.json"
out=$(cd "$zfix" && env -u _MAXINE_AGENTS_ROOT_CACHE -u _MAXINE_AGENTS_CFG_LOADED "$under_test" check --repo "$zfix" --now "2026-08-01T00:00:00Z" 2>&1); rc=$?
[ "$rc" -eq 1 ] && report "both knobs 0: never due" 0 || report "both knobs 0 rc $rc: $out" 1
printf '%s\n' '{"cadence":{"reflect":{"mode":"bad\u001b[31mX"}}}' > "$zfix/.claude/maxine-agents.json"
out=$(cd "$zfix" && env -u _MAXINE_AGENTS_ROOT_CACHE -u _MAXINE_AGENTS_CFG_LOADED "$under_test" check --repo "$zfix" --now "2026-08-01T00:00:00Z" 2>&1 >/dev/null)
case "$out" in
    *"$(printf '\033')"*) report "unknown mode warning carries an escape byte: $out" 1 ;;
    *"unknown cadence.reflect.mode 'bad31mX'"*) report "unknown mode warning prints the cleaned value" 0 ;;
    *) report "unknown mode warning unexpected: $out" 1 ;;
esac
nfix="$scratch/nomarker"
mkdir -p "$nfix/.claude"
( cd "$nfix" && git init -q -b main && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty ) >/dev/null 2>&1
printf '%s\n' '{"cadence":{"reflect":{"mode":"off"}}}' > "$nfix/.claude/maxine-agents.json"
out=$(cd "$nfix" && env -u _MAXINE_AGENTS_ROOT_CACHE -u _MAXINE_AGENTS_CFG_LOADED "$under_test" check --repo "$nfix" --now "2026-08-01T00:00:00Z" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && [ -z "$out" ] && [ ! -e "$nfix/.claude/.last-reflect" ]; then report "mode off, no marker: silent, rc 1, no marker written" 0; else report "mode off no-marker rc $rc out: $out" 1; fi

echo
if [ "$fail" -eq 0 ]; then
    echo "check-reflect-due: ALL OK"
    exit 0
else
    echo "check-reflect-due: $fail FAILURE(S)"
    exit 1
fi
