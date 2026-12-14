#!/bin/bash
# PreToolUse guard on the Agent tool: refuses a spawn once the live subagents in the spawn ledger fill the
# effective cap (scripts/agent-cap.sh: the lower of swarm.maxAgents and an unexpired per-machine override).
# A ledger entry with no heartbeat for swarm.agentStaleMinutes does not count.
# Fail open: a missing payload field, an unreadable ledger or a failing agent-cap.sh allows the spawn, so a
# broken ledger never wedges the loop. The hook counts whatever Agent call it sees; the loop's spawns come
# from the main session, and the brief rule covers any subagent spawn the hook does not see.
# Selftest: tests/check-guard-agent-cap.sh
set -uo pipefail

_gac_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_gac_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_gac_dir/../lib/heartbeat.sh"

payload=$(cat 2>/dev/null) || exit 0
devloop_enabled || exit 0
devloop_heartbeat "guard-agent-cap.sh"

[ "$(_devloop_getpath "$payload" tool_name)" = "Agent" ] || exit 0

line=$("$_gac_dir/../scripts/agent-cap.sh" show 2>/dev/null) || exit 0
cap=$(printf '%s' "$line" | sed -n 's/^agent-cap: cap=\([0-9][0-9]*\) .*/\1/p')
live=$(printf '%s' "$line" | sed -n 's/^agent-cap: cap=[0-9]* .* live=\([0-9][0-9]*\)$/\1/p')
case "$cap" in ''|*[!0-9]*) exit 0 ;; esac
case "$live" in ''|*[!0-9]*) exit 0 ;; esac
[ "$live" -ge "$cap" ] || exit 0

src="swarm.maxAgents in the config"
ov=$(printf '%s' "$line" | sed -n 's/^agent-cap: cap=[0-9]* config=[0-9]* override=\([0-9][0-9]*\) until=.*/\1/p')
until=$(printf '%s' "$line" | sed -n 's/^agent-cap: cap=[0-9]* config=[0-9]* override=[0-9][0-9]* until=\([^ ]*\) live=.*/\1/p')
[ -n "$ov" ] && [ "$ov" = "$cap" ] && src="a per-machine override until $until"

echo "[guard-agent-cap] BLOCKED: agent cap $cap reached ($live live subagents; cap from $src, see scripts/agent-cap.sh show); wait for a running agent to finish, then spawn." >&2
exit 2
