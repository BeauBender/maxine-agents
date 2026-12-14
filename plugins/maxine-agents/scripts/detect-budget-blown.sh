#!/bin/bash
# scripts/detect-budget-blown.sh -- reads a Claude Code AGENT transcript JSONL and flags when the agent's
# ACTUAL output-token spend exceeded the BRIEFED budget (the first `BUDGET: <n>` line in a user message).
# A heuristic diagnostic: only output_tokens are summed; malformed lines are skipped.
# Usage: detect-budget-blown.sh <transcript-path> | --transcript <transcript-path>
# Output contract: silent exit 0 for under budget, no or unparsable marker, missing jq, an empty or
# unreadable transcript, or no arguments. Over budget: ONE stderr line
#   BUDGET-BLOWN: spent <actual> vs briefed <budget> output tokens -- review scope/brief quality
# and still exit 0 (never a blocking check). Called best-effort from a SubagentStop-style hook.
# bash-3.2-safe (no associative arrays, no mapfile).
# Selftest: tests/check-detect-budget-blown.sh
set -u

transcript=""
while [ $# -gt 0 ]; do
    case "$1" in
        --transcript) transcript="${2:-}"; shift 2 ;;
        *) transcript="$1"; shift ;;
    esac
done

# devloop-jq-fastpath: BEGIN -- accelerator-tier jq usage, tests/check-no-
# system-jq.sh-sanctioned: this parses arbitrary Claude Code TRANSCRIPT
# JSONL, which is neither this plugin's own config (devloop_config) nor
# Issues-plane output (gh --jq) -- neither exemption applies, so this is its
# own declared, probed accelerator. Gated by the `command -v jq` probe right
# below; when jq is absent the whole script silently no-ops (exit 0, no
# fallback parser -- this is a best-effort diagnostic nudge, not a load-
# bearing gate, so "skip entirely without jq" is an acceptable degrade).
command -v jq >/dev/null 2>&1 || exit 0
[ -n "$transcript" ] || exit 0
[ -f "$transcript" ] || exit 0
[ -r "$transcript" ] || exit 0

budget=""
total=0

# Line-by-line so one malformed JSON line never aborts the whole scan (jq's
# default multi-value stream parsing stops dead on the FIRST parse error --
# fine for detect-dead-wait.sh's "only the final line might be truncated"
# case, not fine here where a malformed line can sit anywhere).
while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue

    role=$(printf '%s' "$line" | jq -r '.message.role // empty' 2>/dev/null) || continue

    if [ "$role" = "user" ] && [ -z "$budget" ]; then
        text=$(printf '%s' "$line" | jq -r '
            (.message.content // empty) as $c
            | if ($c | type) == "array" then
                ([$c[] | select(.type == "text") | .text] | join("\n"))
              elif ($c | type) == "string" then
                $c
              else
                empty
              end
        ' 2>/dev/null)
        marker=$(printf '%s' "$text" | grep -oiE 'BUDGET:[[:space:]]*[0-9]+k?' | head -1)
        if [ -n "$marker" ]; then
            num=$(printf '%s' "$marker" | grep -oE '[0-9]+')
            if printf '%s' "$marker" | grep -qiE 'k[[:space:]]*$'; then
                budget=$((num * 1000))
            else
                budget="$num"
            fi
        fi
    elif [ "$role" = "assistant" ]; then
        out_tok=$(printf '%s' "$line" | jq -r '.message.usage.output_tokens // 0' 2>/dev/null)
        case "$out_tok" in
            ''|*[!0-9]*) out_tok=0 ;;
        esac
        total=$((total + out_tok))
    fi
done < "$transcript"
# devloop-jq-fastpath: END

[ -n "$budget" ] || exit 0

if [ "$total" -gt "$budget" ] 2>/dev/null; then
    printf 'BUDGET-BLOWN: spent %s vs briefed %s output tokens -- review scope/brief quality\n' "$total" "$budget" >&2
fi

exit 0
