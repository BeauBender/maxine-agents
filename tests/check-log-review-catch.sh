#!/bin/bash
# tests/check-log-review-catch.sh -- selftest for plugins/maxine-agents/scripts/
# log-review-catch.sh (LOOP5, ported from the upstream repository's
# scripts/check-log-review-catch.sh).
#
# Asserts:
#   1. valid append -- a well-formed call appends exactly one valid JSONL line
#      with every field round-tripping correctly (incl. quote/backslash
#      escaping in free-form description/root_cause text).
#   2. bad catch_type -- an unrecognized catch_type is REJECTED (exit 2, log
#      untouched) so a typo can never silently corrupt the aggregate the
#      whole feature exists to produce.
#   3. missing args -- too few positional args is also exit 2.
#   4. IO-failure best-effort -- an unwritable log directory is a silent
#      no-op, exit 0 (never fails the caller's turn over a telemetry hiccup).
#
# NOT ported: the upstream original's section 5 proved an end-to-end round
# trip through scripts/health/health-loop.sh's `review_catches` aggregation
# metric. health-loop.sh is not part of this card's scope (a separate LOOP
# card) -- this file covers everything log-review-catch.sh itself is
# responsible for.
#
# Pure bash + jq (jq only for assertions/fixture setup, not in the script
# under test's emit path). Fixture tree under `mktemp -d`; every invocation of
# the script under test uses REVIEW_CATCH_LOG so the real
# .claude/.review-catches.jsonl is never touched. bash-3.2-safe.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
helper="$repo_root/plugins/maxine-agents/scripts/log-review-catch.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

scratch=$(mktemp -d -t check-log-review-catch-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

have_jq=0; command -v jq >/dev/null 2>&1 && have_jq=1

# -- 1. valid append ---------------------------------------------------------
log="$scratch/catches.jsonl"
REVIEW_CATCH_LOG="$log" "$helper" HEALTH5 sonnet top clean-accept none 0 \
    'zero rework -- "quoted" and a \backslash in the description' n-a n-a
rc1=$?
[ "$rc1" -eq 0 ] && report "valid append exits 0" 0 || report "valid append exited $rc1 (expected 0)" 1
[ -f "$log" ] && [ "$(wc -l < "$log")" -eq 1 ] && report "log has exactly 1 line" 0 || report "expected 1 line in $log" 1

if [ $have_jq -eq 1 ]; then
    jq -e . "$log" >/dev/null 2>&1 && report "appended line is valid JSON" 0 || report "appended line is not valid JSON" 1
    v=$(jq -r '.card' "$log"); [ "$v" = "HEALTH5" ] && report "card field round-trips" 0 || report "card == $v (expected HEALTH5)" 1
    v=$(jq -r '.impl_model' "$log"); [ "$v" = "sonnet" ] && report "impl_model field round-trips" 0 || report "impl_model == $v" 1
    v=$(jq -r '.tier' "$log"); [ "$v" = "top" ] && report "tier field round-trips" 0 || report "tier == $v" 1
    v=$(jq -r '.catch_type' "$log"); [ "$v" = "clean-accept" ] && report "catch_type field round-trips" 0 || report "catch_type == $v" 1
    v=$(jq -r '.rounds' "$log"); [ "$v" = "0" ] && report "rounds is a JSON number (0)" 0 || report "rounds == $v (expected 0)" 1
    v=$(jq -r '.root_cause' "$log"); [ "$v" = "n-a" ] && report "root_cause field round-trips" 0 || report "root_cause == $v" 1
    v=$(jq -r '.would_have_prevented' "$log"); [ "$v" = "n-a" ] && report "would_have_prevented field round-trips" 0 || report "would_have_prevented == $v" 1
    v=$(jq -r '.description' "$log")
    case "$v" in
        *'"quoted"'*'\backslash'*) report "description preserves embedded quotes/backslash" 0 ;;
        *) report "description escaping broke: '$v'" 1 ;;
    esac
else
    report "jq absent -- JSON-shape assertions skipped (append/exit-code checks still ran)" 0
fi

# a second, non-clean-accept append with real root_cause/would_have_prevented
REVIEW_CATCH_LOG="$log" "$helper" HEALTH6 sonnet top orchestrator-false-positive minor 1 \
    "orchestrator wrongly flagged a lint-required change as out-of-scope" \
    "orchestrator did not check the lint rule set" verify-against-record
[ "$(wc -l < "$log")" -eq 2 ] && report "second valid append brings the log to 2 lines" 0 || report "expected 2 lines after second append" 1

# -- 2. bad catch_type -- rejected, log untouched ---------------------------
lines_before=$(wc -l < "$log")
REVIEW_CATCH_LOG="$log" "$helper" BADCARD sonnet standard bogus-catch-type none 0 "d" "d" "d" 2>"$scratch/err1.txt"
rc2=$?
[ "$rc2" -eq 2 ] && report "unrecognized catch_type exits 2" 0 || report "unrecognized catch_type exited $rc2 (expected 2)" 1
grep -qi "catch_type" "$scratch/err1.txt" && report "stderr names the bad catch_type" 0 || report "stderr did not mention catch_type: $(cat "$scratch/err1.txt")" 1
lines_after=$(wc -l < "$log")
[ "$lines_before" -eq "$lines_after" ] && report "bad catch_type does NOT append to the log" 0 || report "log grew on a rejected catch_type ($lines_before -> $lines_after)" 1

# -- 3. missing args -- also exit 2 -----------------------------------------
REVIEW_CATCH_LOG="$log" "$helper" ONLYCARD sonnet standard clean-accept >/dev/null 2>"$scratch/err2.txt"
rc3=$?
[ "$rc3" -eq 2 ] && report "too-few args exits 2" 0 || report "too-few args exited $rc3 (expected 2)" 1
[ "$(wc -l < "$log")" -eq "$lines_after" ] && report "too-few args does NOT append to the log" 0 || report "log grew on a too-few-args call" 1

# -- 4. IO-failure best-effort -- unwritable log dir is a silent no-op -----
if REVIEW_CATCH_LOG="/proc/nonexistent-dir/cannot.jsonl" "$helper" X sonnet standard clean-accept none 0 d n-a n-a >/dev/null 2>&1; then
    report "unwritable log dir -> no-op, exit 0 (best-effort)" 0
else
    report "an unwritable log dir must NOT fail the caller (best-effort guarantee)" 1
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "check-log-review-catch: ALL OK"
    exit 0
else
    echo "check-log-review-catch: $fail FAILURE(S)"
    exit 1
fi
