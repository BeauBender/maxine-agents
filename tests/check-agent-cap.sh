#!/bin/bash
# tests/check-agent-cap.sh -- selftest for plugins/maxine-agents/scripts/agent-cap.sh: the effective subagent
# cap (the lower of swarm.maxAgents and an unexpired per-machine override) and the live count read from the
# spawn ledger (running records with a heartbeat inside swarm.agentStaleMinutes).
#
#   - show without an override reports the config cap; set/clear round-trip; the lower of the two wins.
#   - an override past its --until reads as unset; a future one lowers the cap.
#   - a bad count or a malformed --until is refused and leaves the state alone.
#   - the state file sits under a tier-c .gitignore pattern (a consumer tree stays clean).
#   - live: fresh running records count; stale, finished and malformed ones do not; a missing ledger is 0.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
cap_sh="$plugin_root/scripts/agent-cap.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$plugin_root/lib/gitignore-ensure.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-agent-cap-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_contains() {
    case "$3" in *"$2"*) report "$1" 0 ;; *) report "$1 (expected [$2] in [$3])" 1 ;; esac
}

work="$tmp/work"
git init -q "${work:?}"
mkdir -p "$work/.claude"
printf '{"enabled":true,"swarm":{"maxAgents":3}}\n' > "$work/.claude/maxine-agents.json"
devloop_ensure_gitignore "$work" >/dev/null
git -C "$work" add -A
git -C "$work" commit -q -m fixture
ledger="$work/.git/maxine-agents/agents"

run_cap() { (cd "$work" && unset _MAXINE_AGENTS_ROOT_CACHE && "$cap_sh" "$@" 2>&1); }

now=$(date +%s)
rec() { # rec <id> <state> <beat_ts>
    mkdir -p "$ledger"
    printf '{"agent":"%s","type":"t","state":"%s","spawn_ts":%s,"beat_ts":%s,"beat":"end"}\n' \
        "$1" "$2" "$3" "$3" > "$ledger/$1.json"
}

# --- the cap ---------------------------------------------------------------
out=$(run_cap show)
check_contains "no override: cap is swarm.maxAgents" "cap=3 config=3 override=- until=- live=0" "$out"

run_cap set 1 --until 2000-01-01T00:00:00Z >/dev/null
out=$(run_cap show)
check_contains "an override past --until reads as unset" "cap=3 config=3 override=- until=-" "$out"

run_cap set 1 --until 2999-01-01T00:00:00Z >/dev/null
out=$(run_cap show)
check_contains "a future override lowers the cap to 1" "cap=1 config=3 override=1 until=2999-01-01T00:00:00Z" "$out"

[ -z "$(git -C "$work" status --porcelain)" ] \
    && report "the override state file is gitignored by the tier-c patterns" 0 \
    || report "the override state file dirties the tree: $(git -C "$work" status --porcelain)" 1

run_cap set 5 >/dev/null
out=$(run_cap show)
check_contains "an override above the config leaves the config cap" "cap=3 config=3 override=5 until=-" "$out"

run_cap set 2 >/dev/null
out=$(run_cap show)
check_contains "an override with no --until holds" "cap=2 config=3 override=2 until=-" "$out"

run_cap set abc >/dev/null; rc=$?
[ "$rc" -ne 0 ] && report "set refuses a non-number" 0 || report "set accepted a non-number" 1
run_cap set 0 >/dev/null; rc=$?
[ "$rc" -ne 0 ] && report "set refuses 0" 0 || report "set accepted 0" 1
run_cap set 1 --until tomorrow >/dev/null; rc=$?
[ "$rc" -ne 0 ] && report "set refuses a malformed --until" 0 || report "set accepted a malformed --until" 1
out=$(run_cap show)
check_contains "a refused set leaves the override alone" "cap=2 config=3 override=2" "$out"

run_cap clear >/dev/null
out=$(run_cap show)
check_contains "clear removes the override" "cap=3 config=3 override=- until=-" "$out"

# --- the live count --------------------------------------------------------
out=$(run_cap show)
check_contains "a missing ledger counts 0" "live=0" "$out"

rec a1 running "$now"
rec a2 running "$now"
out=$(run_cap show)
check_contains "two fresh running records count 2" "live=2" "$out"

rec a3 running $((now - 3600))
out=$(run_cap show)
check_contains "a record with no heartbeat past the stale window does not count" "live=2" "$out"

rec a4 "done" "$now"
printf 'not json\n' > "$ledger/a5.json"
out=$(run_cap show)
check_contains "finished and malformed records do not count" "live=2" "$out"

printf '{"enabled":true,"swarm":{"maxAgents":3,"agentStaleMinutes":90}}\n' > "$work/.claude/maxine-agents.json"
out=$(run_cap show)
check_contains "swarm.agentStaleMinutes widens the window" "live=3" "$out"

ovf="$work/.claude/.agent-cap.tsv"
for row in '2\tzzz cap=0 x' '1\tgarbage' '1\t2026-' '1\tnever'; do
    printf "$row\n" > "$ovf"
    out=$(run_cap show)
    check_contains "a malformed override row reads as unset: $row" "cap=3 config=3 override=- until=-" "$out"
done
rm -f "$ovf"

printf '{"enabled":true,"swarm":{"maxAgents":0}}\n' > "$work/.claude/maxine-agents.json"
out=$(run_cap show)
check_contains "a configured cap of 0 reads as 1" "cap=1 config=1" "$out"
out=$(cd "$work" && unset _MAXINE_AGENTS_ROOT_CACHE && MAXINE_AGENTS_SWARM_MAXAGENTS=0 "$cap_sh" show 2>&1)
check_contains "an env cap of 0 reads as 1" "cap=1 config=1" "$out"

printf '{"enabled":true,"swarm":{"maxAgents":3,"agentStaleMinutes":0}}\n' > "$work/.claude/maxine-agents.json"
out=$(run_cap show)
check_contains "an agentStaleMinutes of 0 reads as 1: fresh records still count" "live=2" "$out"

if [ "$fail" -eq 0 ]; then echo "check-agent-cap: all checks passed"; exit 0; fi
echo "check-agent-cap: $fail check(s) failed" >&2
exit 1
