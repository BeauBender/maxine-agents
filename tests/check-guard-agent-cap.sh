#!/bin/bash
# tests/check-guard-agent-cap.sh -- selftest for plugins/maxine-agents/hooks/guard-agent-cap.sh, the PreToolUse
# guard on the Agent tool that refuses a spawn once the live subagents in the spawn ledger fill the cap.
#
#   - cap 2 with 2 live records: the Agent call is denied (exit 2, one line naming the cap, the live count
#     and "wait for a running agent to finish"); with 1 live it is allowed.
#   - a record with no heartbeat past swarm.agentStaleMinutes does not count.
#   - a missing, malformed or unreadable ledger allows the spawn (fail open).
#   - a temporary override below the config cap is enforced; one past --until is not.
#   - another tool at the cap, and a repo without .claude/maxine-agents.json, pass silently.
#   - hooks.json registers the guard on PreToolUse for the Agent tool.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/guard-agent-cap.sh"
cap_sh="$plugin_root/scripts/agent-cap.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-guard-agent-cap-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
cleanup() { chmod -R u+rwx "${tmp:?}" 2>/dev/null; rm -rf "${tmp:?}"; }
trap cleanup EXIT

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
printf '{"enabled":true,"swarm":{"maxAgents":2}}\n' > "$work/.claude/maxine-agents.json"
ledger="$work/.git/maxine-agents/agents"

now=$(date +%s)
rec() { # rec <id> <state> <beat_ts>
    mkdir -p "$ledger"
    printf '{"agent":"%s","type":"t","state":"%s","spawn_ts":%s,"beat_ts":%s,"beat":"end"}\n' \
        "$1" "$2" "$3" "$3" > "$ledger/$1.json"
}
reset_ledger() { rm -rf "${ledger:?}"; }

# run_hook <dir> <tool> -> HOOK_RC, HOOK_ERR, HOOK_OUT
run_hook() {
    local payload
    payload=$(printf '{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"%s","tool_input":{"description":"x","prompt":"y"},"cwd":"%s"}' "$2" "$1")
    HOOK_OUT=$(cd "$1" && unset _MAXINE_AGENTS_ROOT_CACHE && printf '%s' "$payload" | "$hook" 2>"$tmp/err")
    HOOK_RC=$?
    HOOK_ERR=$(cat "$tmp/err")
}

rec a1 running "$now"
rec a2 running "$now"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 2 ] && report "cap 2, 2 live: the Agent call is denied" 0 \
    || report "cap 2, 2 live: expected exit 2, got $HOOK_RC" 1
check_contains "the denial names the cap" "cap 2" "$HOOK_ERR"
check_contains "the denial names the live count" "2 live" "$HOOK_ERR"
check_contains "the denial says what to do" "wait for a running agent to finish" "$HOOK_ERR"
[ "$(printf '%s\n' "$HOOK_ERR" | grep -c .)" -eq 1 ] && report "the denial is one line" 0 \
    || report "the denial is not one line: $HOOK_ERR" 1

run_hook "$work" Bash
[ "$HOOK_RC" -eq 0 ] && [ -z "$HOOK_ERR" ] && report "another tool at the cap passes" 0 \
    || report "another tool at the cap: rc $HOOK_RC err [$HOOK_ERR]" 1

rm -f "$ledger/a2.json"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "cap 2, 1 live: allowed" 0 || report "cap 2, 1 live: rc $HOOK_RC" 1

rec a3 running $((now - 3600))
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "a record with no heartbeat past the stale window does not count" 0 \
    || report "a stale record counted: rc $HOOK_RC" 1

reset_ledger
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "a missing ledger allows the spawn" 0 || report "missing ledger: rc $HOOK_RC" 1

mkdir -p "$ledger"
printf 'garbage\n' > "$ledger/b1.json"
printf '{"agent":"b2","state":"running","spawn_ts":"x"\n' > "$ledger/b2.json"
printf '{"enabled":true,"swarm":{"maxAgents":1}}\n' > "$work/.claude/maxine-agents.json"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "a malformed ledger allows the spawn" 0 || report "malformed ledger: rc $HOOK_RC" 1

reset_ledger
rec c1 running "$now"
chmod 000 "$ledger"
if [ -r "$ledger" ]; then
    echo "note - running as a user that reads mode-000 directories; skipping the unreadable-ledger row"
else
    run_hook "$work" Agent
    [ "$HOOK_RC" -eq 0 ] && report "an unreadable ledger allows the spawn" 0 || report "unreadable ledger: rc $HOOK_RC" 1
fi
chmod 755 "$ledger"

printf '{"enabled":true,"swarm":{"maxAgents":3}}\n' > "$work/.claude/maxine-agents.json"
(cd "$work" && unset _MAXINE_AGENTS_ROOT_CACHE && "$cap_sh" set 1 --until 2999-01-01T00:00:00Z) >/dev/null 2>&1
run_hook "$work" Agent
[ "$HOOK_RC" -eq 2 ] && report "a future override of 1 under config 3 denies at 1 live" 0 \
    || report "future override: expected exit 2, got $HOOK_RC" 1
check_contains "the denial names the effective cap" "cap 1" "$HOOK_ERR"
(cd "$work" && unset _MAXINE_AGENTS_ROOT_CACHE && "$cap_sh" set 1 --until 2000-01-01T00:00:00Z) >/dev/null 2>&1
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "an expired override is ignored" 0 || report "expired override: rc $HOOK_RC" 1

ovf="$work/.claude/.agent-cap.tsv"
rec c2 running "$now"
printf '2\tzzz cap=0 x\n' > "$ovf"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "a malformed override (until holds cap=0) reads as unset, cap 3, 2 live: allowed" 0 \
    || report "malformed override cap=0: rc $HOOK_RC err [$HOOK_ERR]" 1
printf '1\tzzz cap=99 x\n' > "$ovf"
printf '{"enabled":true,"swarm":{"maxAgents":2}}\n' > "$work/.claude/maxine-agents.json"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 2 ] && report "a malformed override (until holds cap=99) does not lift the cap: 2 live at cap 2 denied" 0 \
    || report "malformed override cap=99: rc $HOOK_RC" 1
check_contains "the denial reads the real cap" "cap 2" "$HOOK_ERR"
check_contains "the denial names the config as the source" "swarm.maxAgents" "$HOOK_ERR"
check_contains "the denial names agent-cap.sh show" "agent-cap.sh show" "$HOOK_ERR"
printf '1\tgarbage\n' > "$ovf"
printf '{"enabled":true,"swarm":{"maxAgents":3}}\n' > "$work/.claude/maxine-agents.json"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "a garbage until reads as unset (cap 3, 2 live: allowed)" 0 || report "garbage until: rc $HOOK_RC" 1
printf '1\t2999-01-01T00:00:00Z\n' > "$ovf"
run_hook "$work" Agent
check_contains "the denial names the override and its until" "override until 2999-01-01T00:00:00Z" "$HOOK_ERR"
rm -f "$ovf"

printf '{"enabled":true,"swarm":{"maxAgents":0}}\n' > "$work/.claude/maxine-agents.json"
rm -f "$ledger/c1.json" "$ledger/c2.json"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 0 ] && report "maxAgents 0 reads as 1: an empty ledger allows a spawn" 0 || report "maxAgents 0, empty ledger: rc $HOOK_RC err [$HOOK_ERR]" 1
rec c3 running "$now"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 2 ] && report "maxAgents 0 reads as 1: 1 live is denied" 0 || report "maxAgents 0, 1 live: rc $HOOK_RC" 1

printf '{"enabled":true,"swarm":{"maxAgents":1,"agentStaleMinutes":0}}\n' > "$work/.claude/maxine-agents.json"
run_hook "$work" Agent
[ "$HOOK_RC" -eq 2 ] && report "agentStaleMinutes 0 reads as 1: a fresh record still counts" 0 || report "stale window 0: rc $HOOK_RC" 1
rm -f "$ledger/c3.json"

bare="$tmp/bare"
git init -q "${bare:?}"
mkdir -p "$bare/.git/maxine-agents/agents"
printf '{"agent":"d1","state":"running","spawn_ts":%s}\n' "$now" > "$bare/.git/maxine-agents/agents/d1.json"
run_hook "$bare" Agent
[ "$HOOK_RC" -eq 0 ] && [ -z "$HOOK_ERR$HOOK_OUT" ] && report "a repo without maxine-agents.json passes silently" 0 \
    || report "unadopted repo: rc $HOOK_RC out [$HOOK_OUT] err [$HOOK_ERR]" 1

wired=$(jq -r '.hooks.PreToolUse[] | select(.matcher == "Agent") | .hooks[].command' "$plugin_root/hooks/hooks.json" 2>/dev/null)
check_contains "hooks.json registers the guard on PreToolUse for Agent" "hooks/guard-agent-cap.sh" "$wired"

if [ "$fail" -eq 0 ]; then echo "check-guard-agent-cap: all checks passed"; exit 0; fi
echo "check-guard-agent-cap: $fail check(s) failed" >&2
exit 1
