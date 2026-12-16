#!/bin/bash
# hook-advise.sh -- the one way a maxine-agents hook tells the AGENT something without blocking.
# Why: Claude never sees stderr from a hook that exits 0, and plain stdout from a PreToolUse / PostToolUse
# hook is not added to the model's context. The documented channel is JSON on stdout, exit 0:
#   {"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"..."}}
# Print exactly ONE JSON object: collect advisories with hook_advice_add, emit once with hook_advice_emit.
# Tool events only, NOT Stop / SubagentStop (there additionalContext "continues the conversation"). It never
# sets a permission decision; blocking stays exit 2 + stderr. No jq: the text is escaped with POSIX awk in the
# C locale (control chars as \u00XX, bytes >= 0x80 as "?"). bash 3.2 safe.
# API (all return 0 on success, 1 on a bad event name; none exits the calling hook):
#   hook_advise <event> <text>     print the JSON object for one text; nothing when text is empty
#   hook_advice_add <text>         append a text to the pending advice (joined with a newline)
#   hook_advice_emit <event>       hook_advise of the pending advice, then clear it

HOOK_ADVICE=""

_hook_advise_escape() {
    # $1 = text. The "X" sentinel keeps a trailing newline from being dropped by awk's record reader.
    printf '%sX' "$1" | LC_ALL=C awk '
        BEGIN {
            for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = sprintf("\\u%04x", i)
            ctl["\t"] = "\\t"; ctl["\r"] = "\\r"; ctl["\b"] = "\\b"; ctl["\f"] = "\\f"
            out = ""
        }
        {
            line = $0; esc = ""
            n = length(line)
            for (k = 1; k <= n; k++) {
                c = substr(line, k, 1)
                if (c == "\\") esc = esc "\\\\"
                else if (c == "\"") esc = esc "\\\""
                else if (c in ctl) esc = esc ctl[c]
                else if (c >= "\200") esc = esc "?"
                else esc = esc c
            }
            out = (NR == 1 ? esc : out "\\n" esc)
        }
        END { sub(/X$/, "", out); printf "%s", out }
    '
}

hook_advise() {
    local _ha_event="${1:-}" _ha_text="${2:-}" _ha_esc
    case "$_ha_event" in
        ''|*[!A-Za-z]*) return 1 ;;
    esac
    [ -n "$_ha_text" ] || return 0
    _ha_esc=$(_hook_advise_escape "$_ha_text") || return 0
    printf '{"hookSpecificOutput":{"hookEventName":"%s","additionalContext":"%s"}}\n' "$_ha_event" "$_ha_esc"
    return 0
}

hook_advice_add() {
    [ -n "${1:-}" ] || return 0
    if [ -n "$HOOK_ADVICE" ]; then
        HOOK_ADVICE="$HOOK_ADVICE
$1"
    else
        HOOK_ADVICE="$1"
    fi
    return 0
}

hook_advice_emit() {
    local _ha_pending="$HOOK_ADVICE"
    HOOK_ADVICE=""
    [ -n "$_ha_pending" ] || return 0
    hook_advise "${1:-}" "$_ha_pending"
}
