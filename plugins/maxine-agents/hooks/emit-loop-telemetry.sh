#!/bin/bash
# PreToolUse hook: emit `wait_on_user` telemetry when the loop is about to block on
# the human: AskUserQuestion (a question) or ExitPlanMode (a plan approval). These
# tool calls are the loop going idle on the owner, so their invocation is the
# cleanest hook-observable signal of a wait.
#
# On-switch: devloop_enabled. When the telemetry helper (scripts/loop-telemetry.sh)
# is not present in a consumer, the hook is a documented no-op, not an error.
#
# Best-effort, never blocking: always exits 0 and never prints to stdout (a
# PreToolUse hook that exits non-zero or emits a decision could block the tool).
# A telemetry failure must never interfere with the user being asked.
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

helper="$_elt_dir/../scripts/loop-telemetry.sh"
[[ -f "$helper" ]] || exit 0
# shellcheck source=/dev/null
. "$helper" 2>/dev/null || exit 0

# emit_wait_on_user's 2nd arg is a REASON string (free text), not a path.
# An earlier version passed the repo root here, so every wait_on_user row
# carried "reason":"/abs/path/..." — fixed in AI-team V2; the kind alone is
# the signal, and no reason is better than a wrong one.
case "$tool" in
    AskUserQuestion) emit_wait_on_user "question" 2>/dev/null || true ;;
    ExitPlanMode)    emit_wait_on_user "approval" 2>/dev/null || true ;;
    *) : ;;
esac

exit 0
