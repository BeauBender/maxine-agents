#!/bin/bash
# Branch-push ensure hook: keeps exactly one scripts/branch-push.sh loop running per clone so every
# feature branch is pushed on a timer, with no model tokens. Registered for SessionStart and
# SubagentStart (`ensure-branch-push.sh full`) and for PostToolUse with no matcher (no argument, every
# tool call): tool-use hooks have not always fired for a subagent's own calls, so nothing depends on one.
# Never reads stdin. Fast path (no argument): before sourcing anything, one `git rev-parse
# --git-common-dir`, the pid file read with `read` and one `kill -0`; a live pid means exit 0.
# Everything else (libraries, enabled, jurisdiction, interval, `ensure`, which also checks the pid's
# command line) runs on `full` or when no live pid was found. Jurisdiction uses the process cwd. The
# detached loop holds none of this hook's streams or config cache (it re-reads the config each pass).
# `ensure` runs with BRANCH_PUSH_HOOK=1 so replacing another version's loop never waits. Never prints,
# never blocks, always exits 0.
set -uo pipefail

_ebp_gcd=$(git rev-parse --git-common-dir 2>/dev/null) || exit 0
[ -n "$_ebp_gcd" ] || exit 0

if [ "${1:-}" != "full" ]; then
    _ebp_pid=""
    [ -r "$_ebp_gcd/maxine-agents/branch-push/loop.pid" ] && read -r _ebp_pid <"$_ebp_gcd/maxine-agents/branch-push/loop.pid"
    case "$_ebp_pid" in ''|*[!0-9]*) ;; *) kill -0 "$_ebp_pid" 2>/dev/null && exit 0 ;; esac
fi

_ebp_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ebp_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_ebp_dir/../lib/jurisdiction.sh"

devloop_enabled || exit 0
# A session working in a foreign repo must not start a loop for this one.
hook_in_jurisdiction "$(pwd)" || exit 0
_ebp_interval=$(devloop_config branchPush.intervalSeconds 300 2>/dev/null || true)
case "$_ebp_interval" in ''|*[!0-9]*) _ebp_interval=300 ;; esac
[ "$_ebp_interval" -gt 0 ] || exit 0

_ebp_script="$_ebp_dir/../scripts/branch-push.sh"
[ -x "$_ebp_script" ] || exit 0

BRANCH_PUSH_HOOK=1 "$_ebp_script" ensure </dev/null >/dev/null 2>&1
exit 0
