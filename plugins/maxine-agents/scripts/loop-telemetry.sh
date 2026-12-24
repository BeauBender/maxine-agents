#!/bin/bash
# scripts/loop-telemetry.sh -- maxine-agents efficiency telemetry: one gitignored, append-only JSONL stream
# (.claude/.loop-telemetry.jsonl, one {ts, event, ...} object per line) a reflect pass reads to reason from HARD
# DATA about loop inefficiency (test/build timing, quota stops, refusals, waits for the owner, background moves)
# instead of scraping git log and the transcript. docs/vsm-schema.md lists every event with its writer.
# Mirrors scripts/model-telemetry.sh: zero-dependency (pure bash printf + a small JSON escaper, no `jq` in the
# emit path), SOURCED for its functions or run as a CLI. LOOP_TELEMETRY_LOG overrides the log path for tests.
# BEST-EFFORT, NEVER BLOCKING: an emit failure must never fail or slow the wrapped command. Every public function
# returns 0 regardless and an unwritable log is a silent no-op; callers still append `|| true` as a guard.
# The repo root comes from the shared _devloop_repo_root (lib/config.sh), anchored on the caller's cwd, not the
# script's own directory: $_lt_dir is the plugin's INSTALLED cache path, never the consumer repo.
# No `set -e` at file scope (sourced -- see model-routing.sh / model-telemetry.sh).

_lt_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_lt_dir/../lib/config.sh"   # _devloop_repo_root
_lt_root="$(_devloop_repo_root)"

# Keep the log bounded: drop lines older than this many days on each emit
# (cheap, dependency-free rotation so the stream can't grow unbounded).
_LT_RETAIN_DAYS="${LOOP_TELEMETRY_RETAIN_DAYS:-14}"

# _lt_json_str <s> -- JSON-escaped string WITH surrounding quotes.
_lt_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"      # backslash first
    s="${s//\"/\\\"}"      # then double-quote
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

# _lt_int <n> -- a bare JSON integer (optionally signed); anything else
# becomes 0.
_lt_int() {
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

_lt_now() { date -u +%FT%TZ 2>/dev/null || printf '1970-01-01T00:00:00Z'; }

_lt_log_path() { printf '%s' "${LOOP_TELEMETRY_LOG:-$_lt_root/.claude/.loop-telemetry.jsonl}"; }

# _lt_writable -- the tier-c coverage guard (mirrors vsm.sh's):
# on the DEFAULT in-repo path, an emit only writes when `git check-ignore`
# confirms the destination is actually gitignored, so an emit call site
# reached inside a consumer repo (or test fixture) that hasn't run
# /maxine-agents:init can never dirty its working tree. An explicit LOOP_TELEMETRY_LOG override bypasses the guard --
# the caller took responsibility for the destination.
_lt_writable() {
    [ -n "${LOOP_TELEMETRY_LOG:-}" ] && return 0
    git -C "$_lt_root" check-ignore -q ".claude/.loop-telemetry.jsonl" 2>/dev/null
}

# _lt_cutoff -- the oldest "ts" the stream keeps; rc 1 when date cannot tell.
_lt_cutoff() {
    local c
    # GNU date (-d) then BSD date (-v)
    c="$(date -u -d "-${_LT_RETAIN_DAYS} days" +%FT%TZ 2>/dev/null \
        || date -u -v "-${_LT_RETAIN_DAYS}d" +%FT%TZ 2>/dev/null)" || return 1
    case "$c" in
        [0-9][0-9][0-9][0-9]-*) printf '%s' "$c" ;;
        *) return 1 ;;
    esac
}

# _lt_rotate <file> -- best-effort: keep only lines whose "ts" is within the
# retention window. ISO8601 UTC timestamps are fixed-width, so a LEXICAL `>=`
# comparison against an ISO cutoff string is order-preserving (no epoch math /
# no GNU-vs-BSD date-parse needed). Silently skips on any error so rotation can
# never break an emit. Lines without a parseable "ts" are kept, and so is the
# newest pull_mode row before the window: it says which mode the window began in.
_lt_rotate() {
    local f="$1"
    [ -f "$f" ] || return 0
    local cutoff_iso
    cutoff_iso=$(_lt_cutoff) || return 0
    local tmp="${f%.jsonl}.rot.$$.jsonl"   # a killed process leaves it: git ignores .claude/.*.jsonl
    awk -v cut="$cutoff_iso" '
        {
            ts=""
            if (match($0, /"ts":"[^"]*"/)) { ts=substr($0, RSTART+6, RLENGTH-7) }
            old = (ts != "" && ts < cut)
        }
        index($0, "\"event\":\"pull_mode\"") {
            if (old) { mode = $0; next }
            if (mode != "") { print mode; mode = "" }
        }
        !old
        END { if (mode != "") print mode }' "$f" > "$tmp" 2>/dev/null && mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    return 0
}

# emit <event> [k=v ...] -- append one JSON object. Extra k=v pairs become
# JSON fields; a value that is a bare integer is emitted as a JSON number,
# otherwise as a JSON string. Never fails (best-effort).
emit() {
    local event="$1"; shift || true
    _lt_writable || return 0
    local f; f="$(_lt_log_path)"
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    local line; line="{\"ts\":$(_lt_json_str "$(_lt_now)"),\"event\":$(_lt_json_str "$event")"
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
                    ''|*[!0-9]*) line+=",$(_lt_json_str "$k"):$(_lt_json_str "$v")" ;;
                    *) line+=",$(_lt_json_str "$k"):$(_lt_int "$v")" ;;
                esac
                ;;
            ''|*[!0-9]*) line+=",$(_lt_json_str "$k"):$(_lt_json_str "$v")" ;;
            *) line+=",$(_lt_json_str "$k"):$(_lt_int "$v")" ;;
        esac
    done
    line+="}"
    printf '%s\n' "$line" >> "$f" 2>/dev/null || return 0
    _lt_rotate "$f"
    return 0
}

# _lt_unseen -- a filter for the rows of emit_once: those that the stream does not hold (by event and id) and that are
# not older than it keeps. An older one is dropped because nothing would remember, once it rotated, that it was counted.
_lt_unseen() {
    local cutoff
    cutoff=$(_lt_cutoff) || return 0
    LT_FILE="$(_lt_log_path)" LC_ALL=C awk -F'\t' -v cut="$cutoff" '
        function val(s, k) { return match(s, "\"" k "\":\"[^\"]*\"") ? substr(s, RSTART + length(k) + 4, RLENGTH - length(k) - 5) : "" }
        BEGIN { f = ENVIRON["LT_FILE"]; while ((getline line < f) > 0) if (index(line, "\"id\":\"")) had[val(line, "event"), val(line, "id")] = 1 }
        NF >= 3 && $3 >= cut && !(($1, $2) in had) { had[$1, $2] = 1; print }' 2>/dev/null
}

# _lt_lock <dir> -- rc 0 for the one process that may look events up and append them. It never waits. One that is over a
# minute old was left by a process that was killed, and is taken over.
_lt_lock() {
    mkdir "$1" 2>/dev/null && return 0
    [ -n "$(find "$1" -maxdepth 0 -type d -mmin +1 2>/dev/null)" ] && rmdir "$1" 2>/dev/null && mkdir "$1" 2>/dev/null
}

# emit_once -- rows on stdin, "<event>\t<id>\t<ts>[\t<k>=<v>...]": each that _lt_unseen lets through is appended with
# its own time. No value is escaped: the caller passes letters, digits, - and _ only. One process at a time: a second one
# writes nothing, and its caller's next reading finds the events again.
emit_once() {
    local f new lock
    _lt_writable || return 0
    f="$(_lt_log_path)"; lock="${f%.jsonl}.lock.jsonl"
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    _lt_lock "$lock" || return 0
    new=$(_lt_unseen | awk -F'\t' '{
            out = "{\"ts\":\"" $3 "\",\"event\":\"" $1 "\",\"id\":\"" $2 "\""
            for (i = 4; i <= NF; i++) {
                k = substr($i, 1, index($i, "=") - 1); v = substr($i, length(k) + 2)
                out = out ",\"" k "\":" (v ~ /^[0-9]+$/ ? v : "\"" v "\"")
            }
            print out "}"
        }' 2>/dev/null)
    [ -n "$new" ] && { printf '%s\n' "$new" >> "$f"; } 2>/dev/null && _lt_rotate "$f"
    rmdir "$lock" 2>/dev/null
    return 0
}

# emit_test_run <suite> <duration_s> <outcome> [sha] -- timing for a build/test run.
emit_test_run() {
    local suite="$1" dur="$2" outcome="$3" sha="${4:-}"
    [ -n "$sha" ] || sha="$(git -C "$_lt_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    emit test_run "suite=$suite" "duration_s=$(_lt_int "$dur")" "outcome=$outcome" "sha=$sha"
}

# emit_coverage <total> <floor> [sha] [command] -- one gate.coverage run: the measured
# total, the floor it was judged against and their difference (delta = total - floor, one decimal,
# computed here so the reader never has to). Percentages are decimals, so they travel as strings;
# vsm-report.awk reads them as numbers either way. Emitted by hooks/stamp-coverage.sh.
emit_coverage() {
    local total="$1" floor="${2:-0}" sha="${3:-}" cmd="${4:-}" delta
    [ -n "$sha" ] || sha="$(git -C "$_lt_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    delta=$(awk -v t="$total" -v f="$floor" 'BEGIN { printf "%.1f", (t + 0) - (f + 0) }' 2>/dev/null) || delta=0
    emit coverage "total=$total" "floor=$floor" "delta=$delta" "sha=$sha" "command=$cmd"
}

# emit_screen_locked_block <suite> -- an exit-code-75-style pre-flight aborted here.
emit_screen_locked_block() {
    emit screen_locked_block "suite=${1:-unknown}"
}

# emit_wait_on_user <kind> [reason] [id] -- the loop went idle on the human.
#   kind in question|approval|permission|exhausted-queue; id is the tool call's, which the wait_on_user_end row of
#   check-api-throttle.sh carries too: a wait whose id has no end row is still open.
emit_wait_on_user() {
    emit wait_on_user "kind=${1:-unknown}" "reason=${2:-}" ${3:+"id=$3"}
}

# CLI dispatch -- only when executed directly, never when sourced.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    # NB: no `set -e` -- the CLI must also be best-effort (a wrapping script
    # that calls this inline must never be killed by a telemetry hiccup).
    set -u
    _cmd="${1:-}"; shift || true
    case "$_cmd" in
        emit)                 emit "$@" ;;
        test-run)             emit_test_run "$@" ;;
        coverage)             emit_coverage "$@" ;;
        screen-locked-block)  emit_screen_locked_block "$@" ;;
        wait-on-user)         emit_wait_on_user "$@" ;;
        *) echo "usage: loop-telemetry.sh {emit <event> [k=v...]|test-run <suite> <dur_s> <outcome> [sha]|coverage <total> <floor> [sha] [command]|screen-locked-block <suite>|wait-on-user <kind> [reason] [id]}" >&2; exit 2 ;;
    esac
fi
