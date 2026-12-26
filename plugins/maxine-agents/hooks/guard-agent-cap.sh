#!/bin/bash
# PreToolUse guard on the Agent tool: refuses a spawn once the live subagents in the spawn ledger fill the
# effective cap (scripts/agent-cap.sh: swarm.maxAgents, or an unexpired per-machine override: a lower one, or a higher one the owner asked for).
# A ledger entry with no heartbeat for swarm.agentStaleMinutes does not count.
# Fail open: a missing payload field, an unreadable ledger or a failing agent-cap.sh allows the spawn, so a
# broken ledger never wedges the loop. The hook counts whatever Agent call it sees; the loop's spawns come
# from the main session, and the brief rule covers any subagent spawn the hook does not see.
# Also refuses, with worktree.required true, a prompt that starts with the implementer's standing text when the
# call gives the agent no worktree of its own.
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

# The first line of docs/implementer-preamble.md at the start of the prompt is the one sign read: a prompt that only
# names or quotes a brief passes, and so does a type whose tools or isolation its own definition sets.
_gac_needs_worktree() {
    local head="" prompt k path first=1
    [ "$(devloop_config worktree.required false)" = true ] || return 1
    IFS= read -r head 2>/dev/null < "$_gac_dir/../docs/implementer-preamble.md"
    [ -n "$head" ] || return 1
    prompt=$(_devloop_getpath "$payload" tool_input.prompt)
    case "${prompt:0:300}" in "$head"*) ;; *) return 1 ;; esac
    for k in isolation resume; do [ -z "$(_devloop_getpath "$payload" "tool_input.$k")" ] || return 1; done
    case "$(_devloop_getpath "$payload" tool_input.subagent_type)" in ''|general-purpose|claude|fork) ;; *) return 1 ;; esac
    case "$prompt" in *[Dd]"o not commit"*|*"DO NOT COMMIT"*|*[Dd]"on't commit"*) return 1 ;; esac
    # git lists the main checkout first, and a /tmp or /var path under /private
    while IFS= read -r path; do
        case "$path" in "worktree "*) path="${path#worktree }" ;; *) continue ;; esac
        if [ "$first" -eq 1 ]; then first=0; continue; fi
        case "$prompt" in *"${path#/private}"*) return 1 ;; esac
    done <<GAC_EOF
$(git worktree list --porcelain 2>/dev/null)
GAC_EOF
    return 0
}
if _gac_needs_worktree; then
    echo "[guard-agent-cap] BLOCKED: this prompt starts with the implementer's standing instructions, but the call has no isolation parameter, so the agent would work in the shared checkout and its first commit would be refused (worktree.required is true). Add isolation: \"worktree\" to the call; or name in the prompt, by its absolute path, the existing linked worktree the agent works in, or say \"do not commit\"." >&2
    exit 2
fi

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

echo "[guard-agent-cap] BLOCKED: agent cap $cap reached ($live live subagents; cap from $src, see scripts/agent-cap.sh show); wait for a running agent to finish, then spawn. Only the owner can raise the cap, by asking for it with the number in a message, for example \"set the agent cap to $((cap + 1))\"; then run $(cd "$_gac_dir/.." && pwd)/scripts/agent-cap.sh set <n>." >&2
exit 2
