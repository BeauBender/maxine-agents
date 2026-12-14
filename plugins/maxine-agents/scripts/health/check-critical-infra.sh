#!/bin/bash
# scripts/health/check-critical-infra.sh -- verifies the plugin's
# own critical infra is alive: core libs present, hooks/hooks.json
# structurally sound with every registered command resolving to an
# existing, executable file, and (best-effort) the same liveness check
# against a CONSUMER repo's .claude/settings.json project-hook
# registrations, if one is reachable. Command strings are grep/sed-extracted, not JSON-parsed.
#
# Usage: check-critical-infra.sh [consumer-repo-root]
#   consumer-repo-root defaults to the resolved main checkout
#   (_devloop_repo_root) when omitted; pass "-" to skip that leg entirely.
set -uo pipefail

_cci_dir=$(cd "$(dirname "$0")" && pwd)
plugin_root=$(cd "$_cci_dir/../.." && pwd)
# shellcheck source=/dev/null
. "$plugin_root/lib/config.sh"

FAIL=0
red() { echo "[check-critical-infra] RED: $1" >&2; FAIL=1; }
note() { echo "[check-critical-infra] note: $1"; }

extract_commands() {  # extract_commands <json-file> -> one "command" value per line
    grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$1" 2>/dev/null \
        | sed -E 's/.*"command"[[:space:]]*:[[:space:]]*"(.*)"$/\1/; s/^\\"//; s/\\"$//; s/\\"[[:space:]]+.*$//'
}

# --- 1. core libs ------------------------------------------------------------
for f in lib/config.sh lib/devloop-json.awk lib/deps.sh lib/jurisdiction.sh lib/hook-eval.sh defaults.json; do
    [ -f "$plugin_root/$f" ] || red "missing $f"
done

# --- 2. hooks/hooks.json: structural + per-command liveness ----------------
hooks_json="$plugin_root/hooks/hooks.json"
if [ ! -f "$hooks_json" ]; then
    red "missing hooks/hooks.json"
else
    commands=$(extract_commands "$hooks_json")
    if [ -z "$commands" ]; then
        red "hooks/hooks.json has zero \"command\" entries — looks malformed or empty"
    fi
    while IFS= read -r cmd; do
        [ -z "$cmd" ] && continue
        resolved="${cmd/\$\{CLAUDE_PLUGIN_ROOT\}/$plugin_root}"
        if [ ! -f "$resolved" ]; then
            red "hooks.json command not found on disk: $cmd -> $resolved"
        elif [ ! -x "$resolved" ]; then
            red "hooks.json command not executable: $resolved"
        fi
    done <<EOF
$commands
EOF
fi

# --- 3. best-effort: a reachable consumer's .claude/settings.json ----------
consumer_root="${1:-}"
if [ "$consumer_root" = "-" ]; then
    consumer_root=""
elif [ -z "$consumer_root" ]; then
    consumer_root=$(_devloop_repo_root 2>/dev/null || true)
fi

if [ -n "$consumer_root" ] && [ -f "$consumer_root/.claude/settings.json" ]; then
    settings_json="$consumer_root/.claude/settings.json"
    commands=$(extract_commands "$settings_json")
    while IFS= read -r cmd; do
        [ -z "$cmd" ] && continue
        resolved="${cmd/\$CLAUDE_PROJECT_DIR/$consumer_root}"
        case "$resolved" in
            /*) [ -f "$resolved" ] || red "settings.json command not found on disk: $cmd -> $resolved" ;;
            *) : ;;   # not a path-shaped command (e.g. a bare binary name) — not our concern
        esac
    done <<EOF
$commands
EOF
else
    note "no consumer .claude/settings.json reachable — skipping that leg"
fi

if [ "$FAIL" -eq 0 ]; then
    echo "check-critical-infra: ok"
    exit 0
fi
echo "check-critical-infra: FAILED (see RED lines above)" >&2
exit 1
