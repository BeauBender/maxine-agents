#!/bin/bash
# untracked-baseline.sh -- SessionStart hook: lists the untracked files already in the
# checkout, so check-still-actionable.sh does not count them as this session's uncommitted work.
# Only on startup or clear and only once per session id, so a resume or compaction never adds files
# made mid-session. Prints nothing. On-switch: devloop_enabled.
# Selftest: tests/check-still-actionable-stops.sh.
set -uo pipefail
_ub_payload=""
if [ "${1:-}" = "--hook" ]; then
    _ub_payload=$(cat 2>/dev/null || true)
fi
# shellcheck source=/dev/null
. "$(cd "$(dirname "$0")" && pwd)/../lib/config.sh"
devloop_enabled || exit 0
case "$(_devloop_getpath "$_ub_payload" source 2>/dev/null)" in startup|clear) ;; *) exit 0 ;; esac
_ub_sid=$(_devloop_getpath "$_ub_payload" session_id 2>/dev/null)
case "$_ub_sid" in ''|*[!A-Za-z0-9_-]*) exit 0 ;; esac
cd "$(_devloop_repo_root)" 2>/dev/null || exit 0
_ub_g=$(git rev-parse --git-common-dir 2>/dev/null) && [ -n "$_ub_g" ] || exit 0
[ "$(git config --get status.showUntrackedFiles 2>/dev/null)" = "no" ] && exit 0
_ub_d="$_ub_g/maxine-agents/untracked-baseline"
mkdir -p "$_ub_d" 2>/dev/null || exit 0
find "$_ub_d" -type f -mtime +7 -exec rm -f {} + >/dev/null 2>&1
_ub_l=$(git status --porcelain -uall 2>/dev/null | grep '^??' | grep -v '/"\{0,1\}$' | head -n 20001)
[ "$(printf '%s\n' "$_ub_l" | wc -l)" -le 20000 ] || exit 0 # too many to compare on every stop: no list, as before
set -C # an existing file or link is never written
{ printf '%s' "${_ub_l:+$_ub_l
}" > "$_ub_d/$_ub_sid"; } 2>/dev/null
exit 0
