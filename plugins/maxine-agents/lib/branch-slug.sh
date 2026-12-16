# shellcheck shell=bash
# lib/branch-slug.sh — the ONE branch->marker-slug transform.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe.
# maxine-agents-only (reached cross-plugin via `devloop_plugin_root maxine-agents`).
# hooks/stamp-tests-green.sh (marker writer), hooks/check-pre-pr.sh (reader) and scripts/merge-queue.sh
# (marker cleanup) all source it, so they can never disagree about the filename a branch maps to:
# "/" -> "__", every other byte outside [A-Za-z0-9._-] -> "_".
#   devloop_branch_slug "feature/x-fix"  ->  "feature__x-fix"

devloop_branch_slug() {
    printf '%s' "${1:-}" | sed 's|/|__|g; s|[^A-Za-z0-9._-]|_|g'
}
