#!/bin/bash
# PreToolUse hook: emit `wait_on_user` telemetry when the loop is about to block on
# the human: AskUserQuestion (a question) or ExitPlanMode (a plan approval). These
# tool calls are the loop going idle on the owner, so their invocation is the
# cleanest hook-observable signal of a wait.
# SubagentStop: hand the bounded end of the ended agent's transcript to the reader that the Stop hook uses for the
# main one (scripts/check-api-throttle.sh), for its rows only.
#
# On-switch: devloop_enabled. When the telemetry helper (scripts/loop-telemetry.sh)
# is not present in a consumer, the hook is a documented no-op, not an error.
#
# Best-effort, never blocking: always exits 0 and never prints to stdout (a hook that
# exits non-zero or emits a decision could block the tool or the agent's end).
set -uo pipefail

_elt_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_elt_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_elt_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "emit-loop-telemetry.sh"

payload=$(cat 2>/dev/null || true)
tool=$(_devloop_getpath "$payload" tool_name)

if [[ -z "$tool" && "$(_devloop_getpath "$payload" hook_event_name)" == "SubagentStop" ]]; then
    [[ "$(devloop_config probes.apiThrottle true)" != "false" ]] || exit 0
    transcript=$(_devloop_getpath "$payload" agent_transcript_path)
    [[ -z "$transcript" ]] || "$_elt_dir/../scripts/check-api-throttle.sh" --transcript "$transcript" >/dev/null 2>&1 </dev/null
    exit 0
fi

helper="$_elt_dir/../scripts/loop-telemetry.sh"
[[ -f "$helper" ]] || exit 0
# shellcheck source=/dev/null
. "$helper" 2>/dev/null || exit 0

# No reason is given: the kind alone is the signal. The id pairs this row with the wait_on_user_end row of the same call.
id=$(_devloop_getpath "$payload" tool_use_id)
[[ "$id" =~ ^toolu_[A-Za-z0-9_]{1,58}$ ]] || id=""
case "$tool" in
    AskUserQuestion) emit_wait_on_user "question" "" "$id" 2>/dev/null || true ;;
    ExitPlanMode)    emit_wait_on_user "approval" "" "$id" 2>/dev/null || true ;;
    *) : ;;
esac

exit 0
