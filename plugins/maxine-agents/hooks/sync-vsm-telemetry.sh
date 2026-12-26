#!/bin/bash
# Stop hook: best-effort durable telemetry publish. On-switch: devloop_enabled,
# then vsm.durable exactly true (default false). Runs `scripts/vsm-sync.sh publish --quiet` so
# this machine's telemetry window reaches refs/maxine-agents/vsm/<actor>/<stream>
# at every turn boundary. The sync script's per-stream size stamps make the
# common no-new-telemetry case a no-push no-op, so this stays cheap on origin.
#
# Always silent, always exit 0: an offline machine keeps its local cache
# authoritative and publishes on a later Stop; a Stop hook that nagged every turn
# would be noise (devloop-doctor.sh is where persistent sync failure surfaces).
set -uo pipefail

_svt_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_svt_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_svt_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "sync-vsm-telemetry.sh"

# Drain the unused hook payload only as a hook (hooks.json passes --hook);
# a direct call may hold stdin open forever.
if [ "${1:-}" = "--hook" ]; then
    cat >/dev/null 2>&1 || true
fi

[ "$(devloop_config vsm.durable "false")" = "true" ] || exit 0

helper="$_svt_dir/../scripts/vsm-sync.sh"
[ -f "$helper" ] || exit 0
/bin/bash "$helper" publish --quiet >/dev/null 2>&1 || true

exit 0
