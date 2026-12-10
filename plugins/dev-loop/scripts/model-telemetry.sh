#!/bin/bash
# scripts/model-telemetry.sh -- per-spawn cost + escalation telemetry. Append-only JSONL; no `jq` dependency (a
# small bash escaper emits the JSON, so this stays Linux-clean and zero-dependency).
#
#   .claude/.model-spend.jsonl   one object per implementer spawn
#     Fields: ts, card, model, tokens, tool_uses, duration_ms, outcome, retries, and (OPTIONAL trailing field)
#     briefed_budget -- the `BUDGET: <n>` value the orchestrator embedded in the implementer brief, omitted
#     ENTIRELY (not emitted as null) when the caller does not pass it. It lets a reflect pass compute a
#     budget-adherence rate per model tier (join against scripts/detect-budget-blown.sh's per-spawn flag).
#   .claude/.escalations.jsonl   one object per cheap-model-thrash escalation
#   .claude/.interventions.jsonl one object per manual intervention: scripts/file-friction.sh (the `/friction`
#     command) writes it as its second act, after filing the prevention card. Fields: ts, kind
#     (owner-correction|post-block-workaround|manual-surgery|other), summary, carded (bool), card (the minted id, or
#     "" when carded is false), and (OPTIONAL trailing field) scope (repo|plugin-candidate), omitted ENTIRELY when
#     not passed. `plugin-candidate` marks an intervention generic enough for the shared plugin; scripts/file-friction.sh's
#     --scope flag is the one caller that sets it.
#
# All three paths are overridable (MODEL_SPEND_LOG / ESCALATIONS_LOG / INTERVENTIONS_LOG) so tests never touch the
# real logs. SOURCED for its functions, or run as a CLI:
#   scripts/model-telemetry.sh spend        <card> <model> <tokens> <tool_uses> <duration_ms> <outcome> [retries] [briefed_budget]
#       (outcome: implement|review|rework|plumbing; anything else exits 2 and writes nothing)
#   scripts/model-telemetry.sh escalation   <card> <model> <wip_branch> <reason>
#   scripts/model-telemetry.sh intervention <kind> <summary> <carded:true|false> [card] [scope]
#
# No `set -e` at file scope (sourced -- see model-routing.sh).

_mt_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_mt_dir/../lib/config.sh"   # _devloop_repo_root
_mt_root="$(_devloop_repo_root)"

# _mt_json_str <s> -- JSON-escaped string WITH surrounding quotes.
_mt_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"      # backslash first
    s="${s//\"/\\\"}"      # then double-quote
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

# _mt_int <n> -- a bare JSON integer (optionally signed); anything else
# becomes 0 so the line stays valid JSON regardless of caller hygiene.
_mt_int() {
    local n="$1" rest
    case "$n" in
        -*)
            rest="${n#-}"
            case "$rest" in
                ''|*[!0-9]*) printf '0'; return ;;
            esac
            ;;
        ''|*[!0-9]*) printf '0'; return ;;
    esac
    printf '%s' "$n"
}

_mt_now() { date -u +%FT%TZ; }

# log_spend <card> <model> <tokens> <tool_uses> <duration_ms> <outcome> [retries] [briefed_budget]
# briefed_budget is OPTIONAL -- when the caller omits it, the `briefed_budget`
# field is omitted from the emitted JSON entirely (old callers, old rows
# unaffected); when supplied it's emitted as an integer.
log_spend() {
    local card="$1" model="$2" tokens="$3" tools="$4" dur="$5" outcome="$6" retries="${7:-0}" budget="${8:-}"
    local f="${MODEL_SPEND_LOG:-$_mt_root/.claude/.model-spend.jsonl}"
    mkdir -p "$(dirname "$f")"
    local budget_field=""
    if [ -n "$budget" ]; then
        budget_field=",\"briefed_budget\":$(_mt_int "$budget")"
    fi
    printf '{"ts":%s,"card":%s,"model":%s,"tokens":%s,"tool_uses":%s,"duration_ms":%s,"outcome":%s,"retries":%s%s}\n' \
        "$(_mt_json_str "$(_mt_now)")" "$(_mt_json_str "$card")" "$(_mt_json_str "$model")" \
        "$(_mt_int "$tokens")" "$(_mt_int "$tools")" "$(_mt_int "$dur")" \
        "$(_mt_json_str "$outcome")" "$(_mt_int "$retries")" "$budget_field" >> "$f"
}

# log_escalation <card> <model> <wip_branch> <reason>
log_escalation() {
    local card="$1" model="$2" branch="$3" reason="$4"
    local f="${ESCALATIONS_LOG:-$_mt_root/.claude/.escalations.jsonl}"
    mkdir -p "$(dirname "$f")"
    printf '{"ts":%s,"card":%s,"model":%s,"wip_branch":%s,"reason":%s}\n' \
        "$(_mt_json_str "$(_mt_now)")" "$(_mt_json_str "$card")" "$(_mt_json_str "$model")" \
        "$(_mt_json_str "$branch")" "$(_mt_json_str "$reason")" >> "$f"
}

# log_intervention <kind> <summary> <carded:true|false> [card] [scope]
#
# The mechanical half of "every intervention is a failure to prevent -- TWO
# acts, every time." `carded` accepts true/false/1/0; anything else is
# treated as false (never silently drops the entry -- an unparsable carded
# value is itself worth a false-compliance signal in the log, not a script
# failure). `card` is optional (empty string when carded is false, or when
# the caller doesn't have an id yet). `scope` is optional and
# omit-when-absent, exactly like log_spend's briefed_budget.
log_intervention() {
    local kind="$1" summary="$2" carded="$3" card="${4:-}" scope="${5:-}"
    local f="${INTERVENTIONS_LOG:-$_mt_root/.claude/.interventions.jsonl}"
    mkdir -p "$(dirname "$f")"
    local carded_json="false"
    case "$carded" in
        true|1) carded_json="true" ;;
    esac
    local scope_field=""
    if [ -n "$scope" ]; then
        scope_field=",\"scope\":$(_mt_json_str "$scope")"
    fi
    printf '{"ts":%s,"kind":%s,"summary":%s,"carded":%s,"card":%s%s}\n' \
        "$(_mt_json_str "$(_mt_now)")" "$(_mt_json_str "$kind")" "$(_mt_json_str "$summary")" \
        "$carded_json" "$(_mt_json_str "$card")" "$scope_field" >> "$f"
}

# CLI dispatch -- only when executed directly, never when sourced.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    set -eu
    _cmd="${1:-}"; shift || true
    case "$_cmd" in
        spend)
            case "${6:-}" in
                (implement|review|rework|plumbing) ;;
                (*) echo "model-telemetry.sh spend: outcome must be implement|review|rework|plumbing (got '${6:-}')" >&2; exit 2 ;;
            esac
            log_spend "$@" ;;
        escalation)   log_escalation "$@" ;;
        intervention) log_intervention "$@" ;;
        *) echo "usage: model-telemetry.sh {spend ...|escalation ...|intervention ...}" >&2; exit 2 ;;
    esac
fi
