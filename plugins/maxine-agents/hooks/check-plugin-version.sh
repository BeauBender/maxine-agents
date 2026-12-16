#!/bin/bash
# SessionStart hook: when the repo's minPluginVersion (.claude/maxine-agents.json; a
# string or a map per plugin) is above the installed plugin, print one
# update-and-reload line into the session's context:
#   this repo (minPluginVersion) needs maxine-agents>=0.6.0 (installed 0.5.0):
#   run `claude plugin update maxine-agents@<marketplace>` then `/reload-plugins`
# Once per session: the session id (payload session_id, else lib/session-id.sh) is
# recorded under <git-common-dir>/maxine-agents/plugin-version-notified, so a resume or
# /clear prints nothing. The Stop hook's state report repeats the line while the
# minimum is unmet; guard-risk-tier.sh and check-pre-pr.sh block a PR merge or
# create until it is met. On-switch: devloop_enabled. Always exits 0 (a notice,
# never a gate). Run with no --hook to print the line regardless of the marker.
set -uo pipefail

_cpv_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cpv_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_cpv_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_cpv_dir/../lib/plugin-version.sh"
# shellcheck source=/dev/null
. "$_cpv_dir/../lib/session-id.sh"

_cpv_payload=""
if [ "${1:-}" = "--hook" ]; then
    _cpv_payload=$(cat 2>/dev/null || true)
fi

devloop_enabled || exit 0
devloop_heartbeat "check-plugin-version.sh"

lines=$(devloop_repo_min_unmet) || exit 0
[ -n "$lines" ] || exit 0

if [ "${1:-}" = "--hook" ]; then
    sid=$(printf '%s' "$_cpv_payload" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9._-]*\)".*/\1/p' | head -n 1)
    [ -n "$sid" ] || sid=$(devloop_session_id 2>/dev/null) || sid=""
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || gc=""
    if [ -n "$sid" ] && [ -n "$gc" ] && [ -d "$gc" ]; then
        marker="$gc/maxine-agents/plugin-version-notified"
        if [ -f "$marker" ] && grep -qxF "$sid" "$marker" 2>/dev/null; then
            exit 0
        fi
        # keep the newest 100 session ids (one line each)
        if mkdir -p "$gc/maxine-agents" 2>/dev/null; then
            { tail -n 99 "$marker" 2>/dev/null; printf '%s\n' "$sid"; } > "$marker.tmp.$$" 2>/dev/null \
                && mv -f "$marker.tmp.$$" "$marker" 2>/dev/null
            rm -f "$marker.tmp.$$" 2>/dev/null
        fi
    fi
fi

echo "[maxine-agents] plugin below this repo's minimum -- update before pulling or shipping work:"
printf '%s\n' "$lines" | sed 's/^/  /'
exit 0
