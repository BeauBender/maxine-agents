#!/bin/bash
# Stop hook: prune LOCAL branches whose work has merged, every time a session comes to
# rest. Keeps the shared checkout from accumulating the long tail of dead
# feature branches. Remote deletion is a separate, manual/capability-gated
# script (scripts/prune-merged-branches.sh) — not run from here.
#
# On-switch: devloop_enabled. Best-effort and non-blocking: resolves the
# repo root via the shared git-common-dir, delegates to the tested
# scripts/prune-local-branches.sh, and ALWAYS exits 0 so cleanup never
# blocks Stop.
set -uo pipefail

_cmb_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cmb_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_cmb_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "cleanup-merged-branches.sh"

# Drain the unused hook payload only as a hook (hooks.json passes --hook);
# a direct call may hold stdin open forever.
if [ "${1:-}" = "--hook" ]; then
    cat >/dev/null 2>&1 || true
fi

repo_root=$(_devloop_repo_root) || exit 0
[ -n "$repo_root" ] || exit 0
cd "$repo_root" 2>/dev/null || exit 0

pruner="$_cmb_dir/../scripts/prune-local-branches.sh"
[ -f "$pruner" ] || exit 0

log="$repo_root/.claude/.branch-prune.log"
{
    echo "=== $(date -u +%FT%TZ) prune ==="
    bash "$pruner" --apply 2>&1
} >> "$log" 2>&1 || true

exit 0
