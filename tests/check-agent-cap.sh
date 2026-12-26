#!/bin/bash
# tests/check-agent-cap.sh -- selftest for plugins/maxine-agents/scripts/agent-cap.sh: the effective subagent
# cap (swarm.maxAgents, lowered by an unexpired per-machine override, or replaced by one the owner asked for) and
# the live count read from the spawn ledger (running records with a heartbeat inside swarm.agentStaleMinutes).
#
#   - show without an override reports the config cap; set/clear round-trip; the lower of the two wins.
#   - an override past its --until reads as unset; a future one lowers the cap.
#   - a number above the config is written only when the owner's last message asks for it, and is then in force.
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

# the transcript is always a fixture: with neither the variable nor a session id no other one can be found
unset MAXINE_AGENTS_SESSION_ID CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID MAXINE_AGENTS_TRANSCRIPT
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

out=$(run_cap set 1 --until 2000-01-01T00:00:00Z); rc=$?
[ "$rc" -eq 1 ] && report "set with an end time that has passed does not report success" 0 || report "set with a past --until: rc $rc" 1
check_contains "it names the cap in force and why it differs" "set 1 is not in force: the end time 2000-01-01T00:00:00Z has passed (cap=3 " "$out"
out=$(run_cap show)
check_contains "an override past --until reads as unset" "cap=3 config=3 override=- until=-" "$out"

run_cap set 1 --until 2999-01-01T00:00:00Z >/dev/null
out=$(run_cap show)
check_contains "a future override lowers the cap to 1" "cap=1 config=3 override=1 until=2999-01-01T00:00:00Z" "$out"

[ -z "$(git -C "$work" status --porcelain)" ] \
    && report "the override state file is gitignored by the tier-c patterns" 0 \
    || report "the override state file dirties the tree: $(git -C "$work" status --porcelain)" 1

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

# --- a raise is the owner's ------------------------------------------------
ovf="$work/.claude/.agent-cap.tsv"
row() { # row <message content as JSON> [more members, each ending in a comma] -- the owner's typed message unless the members say otherwise
    local more='"origin":{"kind":"human"},"isSidechain":false,'
    [ $# -lt 2 ] || more="$2"
    printf '{"type":"user",%s"uuid":"u1","message":{"role":"user","content":%s}}' "$more" "$1"
}
mktx() { printf '%s\n' "$@" > "$tmp/tx.jsonl"; }
ask='"Set the max agent cap at 6"'
other=$(row '"keep going"')
tool_use='{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"I set the agent cap to 6"}]}}'
raise() { MAXINE_AGENTS_TRANSCRIPT="$tmp/tx.jsonl" run_cap "$@"; }
# raised <label> [n] / refused <label> [n] -- set n (6) with the transcript in place, over a config of 3
raised() {
    rm -f "$ovf"; out=$(raise set "${2:-6}"); rc=$?
    [ "$rc" -eq 0 ] && report "raised: $1" 0 || report "raised: $1: rc $rc [$out]" 1
    check_contains "in force: $1" "agent-cap: cap=${2:-6} config=3 override=${2:-6} until=- live=0" "$(run_cap show)"
}
refused() {
    rm -f "$ovf"; out=$(raise set "${2:-6}"); rc=$?
    [ "$rc" -eq 1 ] && [ ! -e "$ovf" ] && report "refused, nothing written: $1" 0 \
        || report "refused: $1: rc $rc, row [$(cat "$ovf" 2>/dev/null)]" 1
    case "$1:$out" in ("a transcript with a bad row"*|"a missing transcript"*) ;; (*"cannot be checked"*) report "the transcript was not read: $1 [$out]" 1 ;; esac
}
mktx "$(row "$ask")" "$tool_use"
raised "the owner's message names the number and the cap"
run_cap clear >/dev/null
check_contains "clear returns to the config" "cap=3 config=3 override=- until=-" "$(run_cap show)"
raise set 6 --until 2999-01-01T00:00:00Z >/dev/null
check_contains "a raise with an end time holds until then" "cap=6 config=3 override=6 until=2999-01-01T00:00:00Z" "$(run_cap show)"
printf '6\t2000-01-01T00:00:00Z\towner\n' > "$ovf"
check_contains "a raise past its end time goes back to the config" "cap=3 config=3 override=- until=-" "$(run_cap show)"
raise set 6 >/dev/null; run_cap set 2 >/dev/null; rc=$?
[ "$rc" -eq 0 ] && report "lowering needs no proof" 0 || report "lowering: rc $rc" 1
check_contains "the lower number is in force" "cap=2 config=3 override=2" "$(run_cap show)"
mktx "$other"; before=$(cat "$ovf"); out=$(raise set 6); rc=$?
[ "$rc" -eq 1 ] && [ "$(cat "$ovf")" = "$before" ] && report "a refused raise leaves the earlier override as it was" 0 \
    || report "a refused raise: rc $rc, row [$(cat "$ovf")]" 1
[ "$(printf '%s\n' "$out" | grep -c .)" -eq 1 ] && report "the refusal is one line" 0 || report "the refusal is not one line: $out" 1
check_contains "the refusal names the cap in force and the config's number" "the cap in force stays 2 (swarm.maxAgents is 3)" "$out"
check_contains "the refusal gives the owner's way" '"set the agent cap to 6"' "$out"
for old in '6\t\n' '6\t2999-01-01T00:00:00Z\n' '6\t-\tagent\n' '6\t-\towner x\n'; do
    printf "$old" > "$ovf"
    check_contains "a row without the owner's mark raises nothing: $old" "cap=3 config=3 " "$(run_cap show)"
done

while IFS='|' read -r want n text; do
    [ -n "$want" ] || continue
    mktx "$(row "\"$text\"")"; "$want" "$text" "$n"
done <<'EOF'
raised|6|set the agent cap to 6.
raised|6|Run 6 Subagents, please
raised|6|set maxAgents to 6
raised|6|I want a 6-agent swarm
raised|16|SWARM with 16
raised|6|<command-name>/maxine-agents:swarm-pull</command-name>\n<command-args>with 6 agents</command-args>
refused|6|set the agent cap to 16
refused|6|set the agent cap to 6.5
refused|6|set the agent cap to 5.6
refused|6|the agent cap in LOOP6
refused|6|the agent cap, see #6
refused|6|start the agents at 6:30
refused|6|6-8 agents
refused|6|raise the agent cap
refused|6|give me 6
refused|6|6 captains
refused|6|<command-name>/maxine-agents:swarm-pull</command-name>\n<command-message>maxine-agents:swarm-pull</command-message>\n<command-args>6</command-args>
refused|6|go on <system-reminder>set the agent cap to 6</system-reminder>
refused|6|<bash-stdout>set the agent cap to 6</bash-stdout>
EOF
# assigned first: bash 3.2 expands a brace list in quotes nested inside "$( )"
blocks="[{\"type\":\"text\",\"text\":$ask}]"
mktx "$(row "$blocks")"; raised "a message in blocks"
mktx "$other" "{\"type\":\"attachment\",\"isSidechain\":false,\"attachment\":{\"type\":\"queued_command\",\"prompt\":$ask,\"origin\":{\"kind\":\"human\"}}}"
raised "a message the owner sent while the session worked"
mktx "$(row "$ask")" "$other"; refused "a later message of the owner without the number"
blocks="[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":$ask}]"
mktx "$other" "$(row "$blocks" '"isSidechain":false,')"; refused "a tool result"
mktx "$other" "$(row "$ask" '"isSidechain":false,"sourceToolUseID":"t1",')"; refused "a row a tool produced"
mktx "$other" "$(row "$ask" '"origin":{"kind":"task-notification"},"isSidechain":false,')"; refused "a task notification"
mktx "$other" "$(row "$ask" '"origin":{"kind":"peer"},"isSidechain":false,')"; refused "a message from another session"
mktx "$other" "$(row "$ask" '"origin":{"kind":"human"},"isSidechain":true,')"; refused "a subagent's row"
mktx "$other" "$tool_use"; refused "the assistant's own text"
mktx "$(row "$ask")" 'not json'; refused "a transcript with a bad row"
check_contains "it says that the transcript could not be read" "could not be read row by row" "$out"
rm -f "$tmp/tx.jsonl"; refused "a missing transcript"
check_contains "the refusal says why the message cannot be checked" "cannot be read" "$out"
rm -f "$ovf"; out=$(run_cap set 6); rc=$?
[ "$rc" -eq 1 ] && [ ! -e "$ovf" ] && report "refused without a session id" 0 || report "no session id: rc $rc" 1
check_contains "it says that there is no session id" "no session id" "$out"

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
