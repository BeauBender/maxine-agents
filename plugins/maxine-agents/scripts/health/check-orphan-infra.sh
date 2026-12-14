#!/bin/bash
# scripts/health/check-orphan-infra.sh -- inverse of check-critical-infra.sh: flags a hooks/*.sh script on
# disk that no command in hooks/hooks.json references (dead code that silently stopped firing), and
# best-effort the mirror check against a reachable consumer's .claude/settings.json. jq-free (grep/sed).
# Allow-list: scripts/health/orphan-infra-allow.txt, one hook basename per line (# comments, blanks ignored).
# A hook shipped but not yet wired needs an expiry: `<basename> not-yet-enabled not-after: YYYY-MM-DD`. It
# fails once MAXINE_AGENTS_TODAY (default `date +%Y-%m-%d`, the test seam) is later, or when the date is missing
# or malformed; wire or retire the hook, re-dating is a reviewed edit.
# Usage: check-orphan-infra.sh [consumer-repo-root]
set -uo pipefail

_coi_dir=$(cd "$(dirname "$0")" && pwd)
plugin_root=$(cd "$_coi_dir/../.." && pwd)
# shellcheck source=/dev/null
. "$plugin_root/lib/config.sh"

FAIL=0
red() { echo "[check-orphan-infra] ORPHAN: $1" >&2; FAIL=1; }
note() { echo "[check-orphan-infra] note: $1"; }

allowlist="$_coi_dir/orphan-infra-allow.txt"

# The first whitespace-separated field of an entry line is the hook basename;
# the rest (if any) are category fields.
is_allowlisted() {
    local name="$1" line first rest
    [ -f "$allowlist" ] || return 1
    while IFS= read -r line; do
        case "$line" in
            ''|'#'*) continue ;;
        esac
        read -r first rest <<EOF_ENTRY
$line
EOF_ENTRY
        [ "$first" = "$name" ] && return 0
    done < "$allowlist"
    return 1
}

# --- "not yet enabled" entries must carry a not-after date ------------------
# YYYY-MM-DD strings compare lexically, which is portable to bash 3.2.
is_ymd() {
    case "$1" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) return 0 ;;
    esac
    return 1
}

check_not_yet_enabled() {
    local today line first rest tok na prev
    today="${MAXINE_AGENTS_TODAY:-$(date +%Y-%m-%d)}"
    if ! is_ymd "$today"; then
        red "MAXINE_AGENTS_TODAY='$today' is not YYYY-MM-DD"
        return 0
    fi
    [ -f "$allowlist" ] || return 0
    while IFS= read -r line; do
        case "$line" in
            ''|'#'*) continue ;;
        esac
        read -r first rest <<EOF_ENTRY
$line
EOF_ENTRY
        case " $rest " in
            *" not-yet-enabled "*|*" not-after:"*) ;;
            *) continue ;;
        esac
        # The date is the field after "not-after:" or glued to it.
        na="" prev=""
        for tok in $rest; do
            case "$tok" in
                not-after:) prev=1; continue ;;
                not-after:*) na="${tok#not-after:}" ;;
                *) [ -n "$prev" ] && na="$tok" ;;
            esac
            prev=""
        done
        if [ -z "$na" ]; then
            red "$first is allow-listed as not-yet-enabled with no 'not-after: YYYY-MM-DD' date -- date it, wire it, or retire it"
        elif ! is_ymd "$na"; then
            red "$first is allow-listed as not-yet-enabled with a malformed not-after date '$na' (want YYYY-MM-DD)"
        elif [ "$today" \> "$na" ]; then
            red "$first is allow-listed as not-yet-enabled and its not-after date $na has passed (today $today) -- wire it or retire it"
        fi
    done < "$allowlist"
    return 0
}

check_not_yet_enabled

extract_commands() {
    grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$1" 2>/dev/null \
        | sed -E 's/.*"command"[[:space:]]*:[[:space:]]*"(.*)"$/\1/; s/^\\"//; s/\\"$//; s/\\"[[:space:]]+.*$//'
}

# --- plugin hooks/*.sh vs hooks/hooks.json registrations --------------------
hooks_json="$plugin_root/hooks/hooks.json"
registered=""
[ -f "$hooks_json" ] && registered=$(extract_commands "$hooks_json")

for f in "$plugin_root"/hooks/*.sh; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    is_allowlisted "$base" && continue
    if ! printf '%s\n' "$registered" | grep -q "$base"; then
        red "hooks/$base exists on disk but is not referenced by any hooks/hooks.json command"
    fi
done

# --- best-effort: a reachable consumer's registered-but-missing scripts ----
consumer_root="${1:-}"
if [ "$consumer_root" = "-" ]; then
    consumer_root=""
elif [ -z "$consumer_root" ]; then
    consumer_root=$(_devloop_repo_root 2>/dev/null || true)
fi

if [ -n "$consumer_root" ] && [ -f "$consumer_root/.claude/settings.json" ]; then
    settings_json="$consumer_root/.claude/settings.json"
    consumer_registered=$(extract_commands "$settings_json")
    if [ -d "$consumer_root/.claude/hooks" ]; then
        for f in "$consumer_root"/.claude/hooks/*.sh; do
            [ -f "$f" ] || continue
            base=$(basename "$f")
            is_allowlisted "$base" && continue
            if ! printf '%s\n' "$consumer_registered" | grep -q "$base"; then
                red ".claude/hooks/$base exists on disk but is not referenced by any .claude/settings.json command"
            fi
        done
    fi
else
    note "no consumer .claude/settings.json reachable — skipping that leg"
fi

if [ "$FAIL" -eq 0 ]; then
    echo "check-orphan-infra: ok"
    exit 0
fi
echo "check-orphan-infra: FAILED (see ORPHAN lines above)" >&2
exit 1
