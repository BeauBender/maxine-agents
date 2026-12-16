#!/bin/bash
# scripts/vsm.sh -- value-stream telemetry emitter: one gitignored, append-only JSONL stream capturing PHASE
# TRANSITIONS per card (.claude/.vsm.jsonl, one {ts, event, card, phase, actor, ...} per line), so lead/cycle time,
# per-phase residence, review cycles and waste (queue time, rework, conflicts) come from hard data, not git log.
# Records are TRANSITIONS, not durations: emitters stay stateless and the reader (vsm-report.sh) computes durations
# as deltas, so a crash mid-phase loses nothing. Two event kinds:
#   phase  -- the card ENTERED this phase now (pull, implement, review_start, done, ...); residence in a phase =
#             this ts to the card's next transition.
#   mark   -- a point-in-time fact that does not change residence (merged, released, escalated, conflict, gate_run, ...).
# The phase vocabulary and full record shape are contracted in ${CLAUDE_PLUGIN_ROOT}/docs/vsm-schema.md: extend it
# there first. actor = devloop_session_identity (lib/session-id.sh): <machine token>/agent/<sid>.
# Mirrors loop-telemetry.sh / model-telemetry.sh: zero-dependency (pure bash printf + a small JSON escaper, no jq on
# the emit path), SOURCED for its functions or run as a CLI; VSM_LOG overrides the log path (tests); retention-rotated
# on each emit (VSM_RETAIN_DAYS, default 90: lead-time analysis needs a quarter). BEST-EFFORT, NEVER BLOCKING: every
# public function returns 0 regardless. Two silent write-guards: vsm.enabled (default true; "false" disables every
# emit), and the TIER-C COVERAGE GUARD: on the default in-repo path an emit only writes when `git check-ignore`
# confirms the path is gitignored, since instrumented scripts run inside repos that may not carry the
# .claude/.*.jsonl pattern and writing there would dirty their tree (init-generate.sh ensures the pattern in real
# consumers). An EXPLICIT VSM_LOG override bypasses the guard. No `set -e` at file scope (sourced); set -u clean.

_vsm_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_vsm_dir/../lib/config.sh"       # _devloop_repo_root, devloop_config
# shellcheck source=/dev/null
. "$_vsm_dir/../lib/session-id.sh"   # devloop_session_identity
_vsm_root="$(_devloop_repo_root)"

_VSM_RETAIN_DAYS="${VSM_RETAIN_DAYS:-90}"

_vsm_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

_vsm_int() {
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

_vsm_now() { date -u +%FT%TZ 2>/dev/null || printf '1970-01-01T00:00:00Z'; }

_vsm_log_path() { printf '%s' "${VSM_LOG:-$_vsm_root/.claude/.vsm.jsonl}"; }

_vsm_enabled() {
    # File presence is the per-repo on-switch (house rule): a repo that
    # never opted into maxine-agents gets zero telemetry, everywhere.
    devloop_enabled || return 1
    [ "$(devloop_config vsm.enabled "true")" != "false" ]
}

# _vsm_writable -- the tier-c coverage guard (see header). rc 0 = go ahead.
_vsm_writable() {
    [ -n "${VSM_LOG:-}" ] && return 0
    git -C "$_vsm_root" check-ignore -q ".claude/.vsm.jsonl" 2>/dev/null
}

_vsm_rotate() {
    local f="$1"
    [ -f "$f" ] || return 0
    local cutoff_iso
    cutoff_iso="$(date -u -d "-${_VSM_RETAIN_DAYS} days" +%FT%TZ 2>/dev/null \
        || date -u -v "-${_VSM_RETAIN_DAYS}d" +%FT%TZ 2>/dev/null)" || return 0
    case "$cutoff_iso" in
        [0-9][0-9][0-9][0-9]-*) ;;
        *) return 0 ;;
    esac
    local tmp="$f.rot.$$"
    awk -v cut="$cutoff_iso" '
        {
            ts=""
            if (match($0, /"ts":"[^"]*"/)) { ts=substr($0, RSTART+6, RLENGTH-7) }
            if (ts == "" || ts >= cut) print
        }' "$f" > "$tmp" 2>/dev/null && mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    return 0
}

# _vsm_emit <event> <card> <phase> [k=v ...] -- append one record. A value
# that is a bare (optionally signed) integer becomes a JSON number, else a
# JSON string; splitting is on the FIRST '=' so values may contain '='.
_vsm_emit() {
    local event="$1" card="$2" phase="$3"
    shift 3 2>/dev/null || return 0
    [ -n "$event" ] && [ -n "$card" ] && [ -n "$phase" ] || return 0
    _vsm_enabled || return 0
    _vsm_writable || return 0
    local f; f="$(_vsm_log_path)"
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    local line
    line="{\"ts\":$(_vsm_json_str "$(_vsm_now)"),\"event\":$(_vsm_json_str "$event")"
    line+=",\"card\":$(_vsm_json_str "$card"),\"phase\":$(_vsm_json_str "$phase")"
    local who
    who=$(devloop_session_identity 2>/dev/null) || who=""   # no machine token: still log, never fail
    [ -n "$who" ] || who="unknown"
    line+=",\"actor\":$(_vsm_json_str "$who")"
    local kv k v
    for kv in "$@"; do
        case "$kv" in
            *=*) ;;
            *) continue ;;
        esac
        k="${kv%%=*}"; v="${kv#*=}"
        case "$v" in
            -*)
                case "${v#-}" in
                    ''|*[!0-9]*) line+=",$(_vsm_json_str "$k"):$(_vsm_json_str "$v")" ;;
                    *) line+=",$(_vsm_json_str "$k"):$(_vsm_int "$v")" ;;
                esac
                ;;
            ''|*[!0-9]*) line+=",$(_vsm_json_str "$k"):$(_vsm_json_str "$v")" ;;
            *) line+=",$(_vsm_json_str "$k"):$(_vsm_int "$v")" ;;
        esac
    done
    line+="}"
    printf '%s\n' "$line" >> "$f" 2>/dev/null || return 0
    _vsm_rotate "$f"
    return 0
}

# vsm_phase <card> <phase> [k=v ...] -- the card entered <phase> now.
vsm_phase() {
    local card="${1:-}" phase="${2:-}"
    shift 2 2>/dev/null || return 0
    _vsm_emit phase "$card" "$phase" "$@"
    return 0
}

# vsm_mark <card> <phase> [k=v ...] -- a point-in-time fact (no residence).
vsm_mark() {
    local card="${1:-}" phase="${2:-}"
    shift 2 2>/dev/null || return 0
    _vsm_emit mark "$card" "$phase" "$@"
    return 0
}

# CLI dispatch -- only when executed directly, never when sourced.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    set -u
    _cmd="${1:-}"; shift || true
    case "$_cmd" in
        phase) vsm_phase "$@" ;;
        mark)  vsm_mark "$@" ;;
        *) echo "usage: vsm.sh {phase|mark} <card> <phase> [k=v ...]   (schema: docs/vsm-schema.md)" >&2; exit 2 ;;
    esac
fi
