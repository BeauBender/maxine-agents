#!/bin/bash
# scripts/log-review-catch.sh -- structured orchestrator review-catch telemetry: one gitignored, append-only JSONL
# stream (.claude/.review-catches.jsonl, one object per reviewed card) an /orchestrate-style review step writes
# for EVERY reviewed card (clean-accept included, as the success baseline so rates have a denominator).
# Zero-dependency like scripts/model-telemetry.sh (pure bash printf + a small JSON escaper, no `jq`); the log path
# resolves via the shared _devloop_repo_root (lib/config.sh), so a worktree-isolated orchestrator session still
# writes to the ONE log in the MAIN checkout. REVIEW_CATCH_LOG overrides it so tests never touch the real log.
#
# SCHEMA (one JSON object per line):
#   ts                    ISO8601 UTC timestamp
#   card                  card id
#   impl_model            implementer model, e.g. "sonnet" | "haiku" | "opus"
#   tier                  routing tier at spawn time, e.g. "standard" | "trivial" | "complex" | "top"
#   catch_type            see CATCH_TYPES below
#   severity              free-form, e.g. "none" | "minor" | "major" | "critical"
#   rounds                integer -- rework rounds before accept (0 for a clean first-pass accept)
#   description           free-form summary of what was found
#   root_cause            free-form -- why it happened ("n-a" for clean-accept)
#   would_have_prevented  see PREVENTED_VALUES below
#
# catch_type enum (unknown -> exit 2, so a typo can't silently corrupt the denominator the rates are computed against):
#   design-defect | rework | tautological-test | scope-creep | security-gap |
#   escalation | wrong-root-cause | orchestrator-false-positive | clean-accept
# `clean-accept` is the SUCCESS baseline row (first-pass accept, zero rework): without it, rates like "rework per
# model" have no denominator.
#
# would_have_prevented enum (not validated strictly -- free text is accepted, but these are the house values so
# aggregation buckets cleanly):
#   better-brief | higher-tier | explicit-test-spec | specialized-reviewer |
#   decompose-further | verify-against-record | nothing-genuine-judgment | n-a
#
# SOURCED for its `log_review_catch` function, or run as a CLI with positional args (one action, no subcommand verb):
#   scripts/log-review-catch.sh <card> <impl_model> <tier> <catch_type> \
#       <severity> <rounds> <description> <root_cause> <would_have_prevented>
#
# BEST-EFFORT ON I/O (never blocks the caller): an unwritable log directory is a silent no-op, exit 0. The ONLY
# validation that exits non-zero is a malformed `catch_type` (exit 2), since an unrecognized one would silently
# corrupt the aggregate. No `set -e` at file scope (sourced -- see model-telemetry.sh / model-routing.sh).

_rc_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/config.sh"   # _devloop_repo_root
_rc_root="$(_devloop_repo_root)"

_RC_CATCH_TYPES="design-defect rework tautological-test scope-creep security-gap escalation wrong-root-cause orchestrator-false-positive clean-accept"

# _rc_json_str <s> -- JSON-escaped string WITH surrounding quotes.
_rc_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"      # backslash first
    s="${s//\"/\\\"}"      # then double-quote
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

# _rc_int <n> -- a bare JSON integer (optionally signed); anything else
# becomes 0 so the line stays valid JSON regardless of caller hygiene.
_rc_int() {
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

_rc_now() { date -u +%FT%TZ 2>/dev/null || printf '1970-01-01T00:00:00Z'; }

_rc_log_path() { printf '%s' "${REVIEW_CATCH_LOG:-$_rc_root/.claude/.review-catches.jsonl}"; }

# _rc_valid_catch_type <t> -- 0 iff <t> is one of the house catch_type values.
_rc_valid_catch_type() {
    local t="$1" want
    for want in $_RC_CATCH_TYPES; do
        [ "$t" = "$want" ] && return 0
    done
    return 1
}

# log_review_catch <card> <impl_model> <tier> <catch_type> <severity> <rounds> \
#                  <description> <root_cause> <would_have_prevented>
#
# Returns 2 on an unrecognized catch_type (bad-args -- the one case worth
# failing loudly, since a typo'd catch_type would silently corrupt the
# aggregate). Every other failure mode (unwritable log, missing dir) is
# best-effort: exit 0, no output.
log_review_catch() {
    if [ $# -lt 9 ]; then
        echo "log-review-catch: usage: <card> <impl_model> <tier> <catch_type> <severity> <rounds> <description> <root_cause> <would_have_prevented>" >&2
        return 2
    fi
    local card="$1" model="$2" tier="$3" catch_type="$4" severity="$5" rounds="$6" description="$7" root_cause="$8" prevented="$9"

    if ! _rc_valid_catch_type "$catch_type"; then
        echo "log-review-catch: unrecognized catch_type '$catch_type' (want one of: $_RC_CATCH_TYPES)" >&2
        return 2
    fi

    local f; f="$(_rc_log_path)"
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    printf '{"ts":%s,"card":%s,"impl_model":%s,"tier":%s,"catch_type":%s,"severity":%s,"rounds":%s,"description":%s,"root_cause":%s,"would_have_prevented":%s}\n' \
        "$(_rc_json_str "$(_rc_now)")" "$(_rc_json_str "$card")" "$(_rc_json_str "$model")" \
        "$(_rc_json_str "$tier")" "$(_rc_json_str "$catch_type")" "$(_rc_json_str "$severity")" \
        "$(_rc_int "$rounds")" "$(_rc_json_str "$description")" "$(_rc_json_str "$root_cause")" \
        "$(_rc_json_str "$prevented")" >> "$f" 2>/dev/null || return 0
    return 0
}

# CLI dispatch -- only when executed directly, never when sourced. No
# subcommand verb: this script has exactly one action, so all 9 positional
# args pass straight through.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    # NB: no `set -e` -- the CLI must also be best-effort on I/O; only a bad
    # catch_type (validated inside log_review_catch) exits non-zero.
    log_review_catch "$@"
    exit $?
fi
