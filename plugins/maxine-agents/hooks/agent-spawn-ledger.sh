#!/bin/bash
# Spawn-ledger hook: registered for SubagentStart, SubagentStop,
# PreToolUse and PostToolUse (no matcher). Feeds scripts/agent-watchdog.sh:
#   SubagentStart -> register     SubagentStop -> complete --reason <stop_reason>
#   PreToolUse    -> beat start   PostToolUse  -> beat end
#   A review report at SubagentStop -> report <id>, too: `reports` in the record gains <pass>@<commit>=<sha256>, which
#   review-stamp.sh write reads; without the record (it is cleaned up after 7 days) the stamp says `unknown`.
# The tool-use events fire for EVERY tool call of the main session too, so
# that path is cheap: stdin is read once and the hook exits 0 BEFORE sourcing
# any lib when the payload carries no agent_id. Best-effort: always exit 0,
# never print to stdout, never block. Register this BEFORE
# cleanup-agent-worktrees.sh in the SubagentStop list so the completion is
# recorded before the worktree is removed (else it reads as worktree-gone).
set -uo pipefail

payload=$(cat 2>/dev/null || echo "")
case "$payload" in
    *'"agent_id"'*|*'"agentId"'*) ;;
    *) exit 0 ;;
esac

_asl_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_asl_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_asl_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "agent-spawn-ledger.sh"

agent_id=$(_devloop_getpath "$payload" agent_id)
[ -n "$agent_id" ] || agent_id=$(_devloop_getpath "$payload" agentId)
[ -n "$agent_id" ] || exit 0

event=$(_devloop_getpath "$payload" hook_event_name)
wd="$_asl_dir/../scripts/agent-watchdog.sh"
[ -x "$wd" ] || exit 0

case "$event" in
    SubagentStart)
        atype=$(_devloop_getpath "$payload" agent_type)
        sess=$(_devloop_getpath "$payload" session_id)
        set -- register "$agent_id"
        [ -n "$atype" ] && set -- "$@" --type "$atype"
        [ -n "$sess" ] && set -- "$@" --session "$sess"
        "$wd" "$@" >/dev/null 2>&1
        ;;
    SubagentStop)
        reason=$(_devloop_getpath "$payload" stop_reason)
        if [ -n "$reason" ]; then
            "$wd" complete "$agent_id" --reason "$reason" >/dev/null 2>&1
        else
            "$wd" complete "$agent_id" >/dev/null 2>&1
        fi
        # a review report: its checksum joins the record, after the completion so that nothing here can cost that one;
        # the text goes over a pipe, never into an argument
        case "$payload" in *'## review-'*)
            _devloop_getpath "$payload" last_assistant_message 2>/dev/null | "$wd" report "$agent_id" >/dev/null 2>&1 ;;
        esac
        ;;
    PreToolUse|PostToolUse)
        tool=$(_devloop_getpath "$payload" tool_name)
        kind=start
        [ "$event" = "PostToolUse" ] && kind=end
        "$wd" beat "$agent_id" "$kind" "$tool" >/dev/null 2>&1
        ;;
esac
exit 0
