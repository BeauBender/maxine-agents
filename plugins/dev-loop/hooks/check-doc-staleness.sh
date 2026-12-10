#!/bin/bash
# Stop hook (AI-team D1) — one-line doc-staleness summary at turn ends.
#
# On-switch: devloop_enabled, then docs.lint != "off". Runs the
# deterministic scripts/doc-staleness.sh --quiet: silent when nothing is
# stale; one advisory stderr line naming the count when docs have fallen
# >= docs.staleCommitThreshold commits behind their watched paths. Never
# blocks, never spends model tokens — regeneration is the explicit
# /maxine-agents:doc-regen command (D2), not a hook side effect.
set -uo pipefail

_cds_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cds_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_cds_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "check-doc-staleness.sh"

# Drain the unused hook payload only as a hook (hooks.json passes --hook);
# a direct call may hold stdin open forever.
if [ "${1:-}" = "--hook" ]; then
    cat >/dev/null 2>&1 || true
fi

[ "$(devloop_config docs.lint "advisory")" = "off" ] && exit 0

helper="$_cds_dir/../scripts/doc-staleness.sh"
[ -f "$helper" ] || exit 0
out=$(/bin/bash "$helper" check --quiet 2>/dev/null)
[ -n "$out" ] && printf '%s\n' "$out" >&2
exit 0
