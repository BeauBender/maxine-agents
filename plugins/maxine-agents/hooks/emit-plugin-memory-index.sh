#!/bin/bash
# SessionStart hook: prints the plugin's tier-b memory index (../memory/MEMORY.md)
# into context every session, with every literal "${CLAUDE_PLUGIN_ROOT}" token
# expanded to the installed path so a printed pointer is directly Read-able.
# On-switch: devloop_enabled (first line): a repo that has not run /maxine-agents:init
# sees zero output. Output is the index body only, no wrapper commentary: a
# SessionStart hook's stdout (exit 0) reaches the model's context with no JSON
# envelope. Always exits 0: index recall is never a gate, and a missing or
# unreadable MEMORY.md degrades to silent no-output.
set -uo pipefail

_epmi_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_epmi_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_epmi_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "emit-plugin-memory-index.sh"

# Drain the unused hook payload only as a hook (hooks.json passes --hook);
# a direct call may hold stdin open forever.
if [ "${1:-}" = "--hook" ]; then
    cat >/dev/null 2>&1 || true
fi

# Prefer the harness-provided CLAUDE_PLUGIN_ROOT (authoritative — it names
# the actual installed copy running this hook); self-locate as a fallback
# for direct/manual invocation where that env var isn't set.
plugin_root="${CLAUDE_PLUGIN_ROOT:-}"
[ -z "$plugin_root" ] && plugin_root=$(cd "$_epmi_dir/.." && pwd)

index="$_epmi_dir/../memory/MEMORY.md"
[ -f "$index" ] || exit 0

sed "s|\${CLAUDE_PLUGIN_ROOT}|$plugin_root|g" "$index"
exit 0
