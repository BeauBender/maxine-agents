#!/bin/bash
# scripts/vsm-report.sh -- the value-stream READER. Joins the streams the emitters write into a lean report: per-card
# lead time (pull->done), per-phase residence, review/rework cycles, escalations, tokens (model-spend join), waste
# signals (waits, backpressure, conflicts, test-run pass rate, cards-filed-by-origin), the repeat-feedback rate off
# .review-feedback.jsonl (a rising rate means a lesson is not sticking) and dollar costs from vsm.pricing.
#   vsm-report.sh [--since ISO8601 | --days N] [--card ID] [--csv | --swarms] [--no-fetch]
# DURABLE-FIRST: unless --no-fetch it runs `vsm-sync.sh fetch --quiet` and merges EVERY actor's streams with this
# machine's, de-duplicated by exact line, so a report on any VM covers the team; the repeat-feedback stream is also
# de-duped by ts+pr+normal (vsm-report.awk): two actors can harvest the same PR comment at different times.
# --swarms prints one tab-separated line per swarm_target / swarm_actual mark (swarm-target.sh), oldest first:
# <event>\t<ts>\t<swarm>\t<kind>\t<number>\t<cards>\t<members>\t<seq>; the latest row per swarm wins (max ts, then
# seq; actual rows leave cards/members empty); vsm-dashboard.sh is the reader. --csv is per-card rows only.
# Path overrides mirror the emitters'. Dollars come from `vsm.pricing` at report time (empty = tokens-only + a notice). Aggregation: vsm-report.awk; BSD-awk portable; exit 0, or 2 on a usage error.
set -u

_vr_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_vr_dir/../lib/config.sh"
_vr_root="$(_devloop_repo_root)"
_vr_awk="$_vr_dir/vsm-report.awk"

_vr_usage() { echo "usage: vsm-report.sh [--since ISO8601 | --days N] [--card ID] [--csv | --swarms] [--no-fetch]" >&2; exit 2; }
since=""
days=""
card=""
mode="text"
do_fetch=1
while [ $# -gt 0 ]; do
    case "$1" in
        --since) [ $# -ge 2 ] || _vr_usage; since="$2"; shift 2 ;;
        --days) [ $# -ge 2 ] || _vr_usage; days="$2"; shift 2 ;;
        --card) [ $# -ge 2 ] || _vr_usage; card="$2"; shift 2 ;;
        --csv) mode="csv"; shift ;;
        --swarms) mode="swarms"; shift ;;
        --no-fetch) do_fetch=0; shift ;;
        *) _vr_usage ;;
    esac
done

if [ -n "$days" ] && [ -z "$since" ]; then
    case "$days" in
        ''|*[!0-9]*) ;;
        *) since=$(date -u -d "-${days} days" +%FT%TZ 2>/dev/null \
               || date -u -v "-${days}d" +%FT%TZ 2>/dev/null) || since="" ;;
    esac
fi

vsm_log="${VSM_LOG:-$_vr_root/.claude/.vsm.jsonl}"
spend_log="${MODEL_SPEND_LOG:-$_vr_root/.claude/.model-spend.jsonl}"
catch_log="${REVIEW_CATCH_LOG:-$_vr_root/.claude/.review-catches.jsonl}"
loop_log="${LOOP_TELEMETRY_LOG:-$_vr_root/.claude/.loop-telemetry.jsonl}"
feedback_log="${REVIEW_FEEDBACK_LOG:-$_vr_root/.claude/.review-feedback.jsonl}"

work=$(mktemp -d "${TMPDIR:-/tmp}/vsm-report.XXXXXX") || exit 0
trap 'rm -rf "$work"' EXIT

# Durable-first merge: local + every fetched actor-stream, exact-line dedupe.
fetch_dir=""
if [ "$do_fetch" -eq 1 ] && [ -f "$_vr_dir/vsm-sync.sh" ]; then
    /bin/bash "$_vr_dir/vsm-sync.sh" fetch --quiet >/dev/null 2>&1 || true
fi
gc=$(git -C "$_vr_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
[ -n "$gc" ] && [ -d "$gc/maxine-agents/vsm-fetch" ] && fetch_dir="$gc/maxine-agents/vsm-fetch"

_vr_merge() {
    # _vr_merge <out> <local-file> <fetch-glob-suffix>
    local out="$1" localf="$2" suffix="$3" f
    : > "$out"
    [ -f "$localf" ] && cat "$localf" >> "$out" 2>/dev/null
    if [ -n "$fetch_dir" ]; then
        for f in "$fetch_dir"/*__"$suffix".jsonl; do
            [ -f "$f" ] && cat "$f" >> "$out" 2>/dev/null
        done
    fi
    sort -u -o "$out" "$out" 2>/dev/null || true
}

_vr_merge "$work/vsm.jsonl" "$vsm_log" "vsm"
_vr_merge "$work/spend.jsonl" "$spend_log" "model-spend"
_vr_merge "$work/catch.jsonl" "$catch_log" "review-catches"
_vr_merge "$work/feedback.jsonl" "$feedback_log" "review-feedback"
# loop-telemetry stays local-only today (its fetch suffix still merges if
# a future sync publishes it -- harmless when absent).
_vr_merge "$work/loop.jsonl" "$loop_log" "loop-telemetry"

if [ "$mode" = "swarms" ]; then
    grep -E '"phase":"swarm_(target|actual)"' "$work/vsm.jsonl" 2>/dev/null | awk -v since="$since" '
        function f(line, key,   re, v) {
            re = "\"" key "\":(\"[^\"]*\"|[-0-9.]+)"
            if (!match(line, re)) return ""
            v = substr(line, RSTART + length(key) + 3, RLENGTH - length(key) - 3)
            gsub(/^"|"$/, "", v)
            return v
        }
        {
            ts = f($0, "ts")
            if (since != "" && ts != "" && ts < since) next
            ev = f($0, "phase")
            if (ev == "swarm_target")
                printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", ev, ts, f($0, "swarm"), f($0, "kind"), f($0, "target"), f($0, "cards"), f($0, "members"), (f($0, "seq") == "" ? 0 : f($0, "seq"))
            else
                printf "%s\t%s\t%s\t%s\t%s\t\t\t\n", ev, ts, f($0, "swarm"), "", f($0, "value")
        }' | sort -s -t"$(printf '\t')" -k2,2
    exit 0
fi

pricing_raw=$(devloop_config vsm.pricing 2>/dev/null) || pricing_raw=""
pricing_csv=$(printf '%s' "$pricing_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//' | paste -sd, - 2>/dev/null)
[ -n "$pricing_csv" ] || pricing_csv=""

awk -f "$_vr_awk" \
    -v f_vsm="$work/vsm.jsonl" -v f_spend="$work/spend.jsonl" \
    -v f_catch="$work/catch.jsonl" -v f_loop="$work/loop.jsonl" \
    -v f_feedback="$work/feedback.jsonl" \
    -v since="$since" -v card_filter="$card" -v pricing="$pricing_csv" -v mode="$mode" \
    "$work/vsm.jsonl" "$work/spend.jsonl" "$work/catch.jsonl" "$work/loop.jsonl" \
    "$work/feedback.jsonl" 2>/dev/null

exit 0
