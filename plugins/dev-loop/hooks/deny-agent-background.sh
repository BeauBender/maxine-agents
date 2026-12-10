#!/bin/bash
# PreToolUse guard: implementer sessions must run everything foreground. On-switch: devloop_enabled AND
# guards.agentBackground = "true" (default false: a fresh repo has not necessarily adopted the
# worktree-agent convention this guard assumes; see docs/config-spec.md, missing-knob table).
# Why: a worktree-isolated implementer that backgrounds its gate and then ends its turn leaves a dead
# wait (a backgrounded child dies with the turn and nothing detects the stall). The guard denies a Bash
# call with `run_in_background: true` and shell-level backgrounding in the command string (a trailing
# `&` that is not `&&`, `nohup `, `disown`, `setsid `) when issued from an implementer's isolated
# worktree (worktree.root/agent-*, where `Agent isolation:"worktree"` spawns). Other sessions are
# unaffected. Important: a spawned subagent's Bash calls do not run project PreToolUse hooks at all
# (harness behavior), so this fires only for the main session or a manually driven worktree: defense in
# depth, not a guard on implementers (the brief and the orchestrator's detection apply to them).
# Fail open: a malformed or missing payload field, or a missing jq/git, allows the call unexamined.
set -uo pipefail

_dab_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_dab_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_dab_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_dab_dir/../lib/jurisdiction.sh"

devloop_enabled || exit 0
devloop_heartbeat "deny-agent-background.sh"
[ "$(devloop_config guards.agentBackground false)" = "true" ] || exit 0

payload=$(cat 2>/dev/null) || exit 0

tool=$(_devloop_getpath "$payload" tool_name)
[[ "$tool" == "Bash" ]] || exit 0

cwd=$(_devloop_getpath "$payload" cwd)
[[ -n "$cwd" ]] || exit 0

run_bg=$(_devloop_getpath "$payload" tool_input.run_in_background)
cmd=$(_devloop_getpath "$payload" tool_input.command)

backgrounds=false
[[ "$run_bg" == "true" ]] && backgrounds=true

if [[ "$backgrounds" != true && -n "$cmd" ]]; then
    trimmed="$cmd"
    if [[ "$cmd" =~ ^(.*[^[:space:]])[[:space:]]*$ ]]; then
        trimmed="${BASH_REMATCH[1]}"
    fi
    case "$trimmed" in
        *'&&') ;;
        *'&') backgrounds=true ;;
    esac
    case "$cmd" in
        *'nohup '*) backgrounds=true ;;
    esac
    case "$cmd" in
        *' disown'*) backgrounds=true ;;
    esac
    case "$cmd" in
        *'setsid '*) backgrounds=true ;;
    esac
fi

[[ "$backgrounds" == true ]] || exit 0

hook_in_jurisdiction "$(hook_effective_target "$cmd" "$cwd")" || exit 0

deny() {
    {
        echo "[deny-agent-background] BLOCKED: implementers run everything"
        echo "FOREGROUND — a backgrounded child dies with your turn and its result is"
        echo "lost. Re-run foreground."
    } >&2
    exit 2
}

wt_root=$(devloop_config worktree.root ".claude/worktrees")

case "$cwd" in
    */"$wt_root"/agent-*) deny ;;
esac

if command -v git >/dev/null 2>&1 && [[ -d "$cwd" ]]; then
    toplevel=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || toplevel=""
    case "$toplevel" in
        */"$wt_root"/agent-*) deny ;;
    esac
fi

exit 0
