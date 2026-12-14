#!/bin/bash
# tests/check-vsm-report.sh -- selftest for
# plugins/maxine-agents/scripts/vsm-report.sh + vsm-report.awk (AI-team V4):
# the value-stream reader over crafted fixture streams.
#
#   - lead time (pull->done) computed from transitions; per-phase
#     residence; rework marks; escalations; model-spend token join.
#   - waste signals: waits, api backpressure counts, test-run pass rate,
#     review-catch mix, cards-filed-by-origin.
#   - pricing: vsm.pricing set -> per-model dollars + total; empty ->
#     tokens-only notice.
#   - --card filters; --since drops older records; --csv emits rows.
#   - durable-first merge: a fetched actor-stream file under
#     .git/maxine-agents/vsm-fetch/ is merged in and exact-duplicate lines are
#     not double-counted.
#   - repeat-feedback rate (LOOP61/AR-13): total records, distinct
#     classes, repeat count/rate, top recurring classes with PR numbers;
#     ts+pr+normal dedupe across local+fetched copies (not just exact-line);
#     missing/empty feedback log -> one-line notice, no section garbage;
#     csv output stays byte-compatible (feedback is text-report-only).
#   - exit 0, or 2 on a usage error.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
reportsh="$plugin_root/scripts/vsm-report.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-vsm-report-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in output)" 1 ;;
    esac
}
check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (must NOT contain [$2])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

# =============================================================================
# Fixture repo + crafted streams (env-path overrides; --no-fetch first).
# =============================================================================
work="$tmp/work"
make_fixture_repo "$work" '{"enabled":true}'

vsm="$tmp/vsm.jsonl"
cat > "$vsm" <<'EOF'
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-08-27T10:01:00Z","event":"phase","card":"FIX1","phase":"implement","actor":"h/u/s1"}
{"ts":"2026-08-27T10:31:00Z","event":"phase","card":"FIX1","phase":"review_start","actor":"h/u/s1"}
{"ts":"2026-08-27T10:36:00Z","event":"mark","card":"FIX1","phase":"rework","actor":"h/u/s1","rounds":1}
{"ts":"2026-08-27T10:41:00Z","event":"mark","card":"FIX1","phase":"merged","actor":"h/u/s1","pr":42}
{"ts":"2026-08-27T10:42:00Z","event":"phase","card":"FIX1","phase":"done","actor":"h/u/s1"}
{"ts":"2026-08-27T11:00:00Z","event":"phase","card":"FIX2","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-08-27T11:30:00Z","event":"mark","card":"FIX2","phase":"escalated","actor":"h/u/s1"}
{"ts":"2026-08-20T09:00:00Z","event":"phase","card":"OLD1","phase":"pull","actor":"h/u/s1"}
EOF
spend="$tmp/spend.jsonl"
cat > "$spend" <<'EOF'
{"ts":"2026-08-27T10:40:00Z","card":"FIX1","model":"sonnet","tokens":50000,"tool_uses":40,"duration_ms":1,"outcome":"merged","retries":0}
{"ts":"2026-08-27T11:29:00Z","card":"FIX2","model":"haiku","tokens":20000,"tool_uses":10,"duration_ms":1,"outcome":"escalated","retries":0}
EOF
catch="$tmp/catch.jsonl"
cat > "$catch" <<'EOF'
{"ts":"2026-08-27T10:40:00Z","card":"FIX1","impl_model":"sonnet","tier":"standard","catch_type":"rework","severity":"minor","rounds":1,"description":"d","root_cause":"r","would_have_prevented":"better-brief"}
{"ts":"2026-08-27T10:41:00Z","card":"FIX1","impl_model":"sonnet","tier":"standard","catch_type":"clean-accept","severity":"none","rounds":0,"description":"d","root_cause":"n-a","would_have_prevented":"n-a"}
EOF
loop="$tmp/loop.jsonl"
cat > "$loop" <<'EOF'
{"ts":"2026-08-27T10:05:00Z","event":"wait_on_user","kind":"question","reason":""}
{"ts":"2026-08-27T10:05:30Z","event":"read_denied","tool":"Read","reason":"size","kb":300,"mode":"enforce"}
{"ts":"2026-08-27T10:05:40Z","event":"read_allowed_ranged","tool":"Read","kb":4}
{"ts":"2026-08-27T10:06:00Z","event":"api_throttle","count":3,"window":500}
{"ts":"2026-08-27T10:07:00Z","event":"test_run","suite":"run-all.sh","duration_s":60,"outcome":"pass","sha":"x"}
{"ts":"2026-08-27T10:08:00Z","event":"test_run","suite":"run-all.sh","duration_s":61,"outcome":"fail","sha":"y"}
{"ts":"2026-08-27T10:09:00Z","event":"card_filed","origin":"pre-pr-review"}
{"ts":"2026-08-27T10:10:00Z","event":"agent_stall","agent":"a1","card":"FIX1","verdict":"stalled","minutes":50}
{"ts":"2026-08-27T10:11:00Z","event":"agent_stall","agent":"a2","card":"FIX2","verdict":"never-started","minutes":11}
{"ts":"2026-08-27T10:12:00Z","event":"agent_stall","agent":"a3","card":"FIX2","verdict":"stalled","minutes":60}
{"ts":"2026-08-27T10:14:00Z","event":"coverage","total":"73.4","floor":"70","delta":"3.4","sha":"x","command":"scripts/coverage.sh"}
{"ts":"2026-08-27T10:13:00Z","event":"coverage","total":68,"floor":"70","delta":"-2.0","sha":"w","command":"scripts/coverage.sh"}
EOF
# Starts empty (missing/empty-log case, LOOP61/AR-13) -- section 6 below
# populates it once the missing-log behavior is exercised in section 1.
feedback="$tmp/feedback.jsonl"
: > "$feedback"

run_report() {
    (cd "$work" && VSM_LOG="$vsm" MODEL_SPEND_LOG="$spend" REVIEW_CATCH_LOG="$catch" \
        LOOP_TELEMETRY_LOG="$loop" REVIEW_FEEDBACK_LOG="$feedback" "$reportsh" --no-fetch "$@")
}

# =============================================================================
# 1. Core aggregation.
# =============================================================================
out=$(run_report); rc=$?
[ "$rc" -eq 0 ] && report "report exits 0" 0 || report "report exits 0 (rc=$rc)" 1
check_contains "completed count is 1 (FIX1 pull->done)" "completed (pull->done): 1" "$out"
check_contains "FIX1 lead time is 42m" "42.0m" "$out"
check_contains "FIX1 implement residence is 30m" "30.0m" "$out"
check_contains "FIX1 rework round counted" " 1 " "$out"
check_contains "FIX1 merged PR joined" "42" "$out"
check_contains "escalated cards counted" "escalated cards: 1" "$out"
check_contains "spend summary labels rework and drops escalated" "spawns logged: 2 (rework 0)" "$out"
check_contains "tokens joined from model-spend" "50000" "$out"
check_contains "waits surfaced" "wait_on_user events: 1" "$out"
check_contains "context-guard reads surfaced (LOOP169)" "main-thread reads: 1 refused or flagged (300 KB), 1 by line range (4 KB)" "$out"
check_contains "api backpressure count surfaced" "api backpressure count: 3" "$out"
check_contains "test-run pass rate surfaced" "test runs: 2 (pass rate 50%)" "$out"
# LOOP127: coverage events (stamp-coverage.sh) -- the run count and the LATEST (max ts) total/floor,
# whether the numbers travelled quoted (decimals) or bare (an integer total)
check_contains "coverage runs surfaced with the latest total, floor and delta" "coverage runs: 2 (latest total 73.4%, floor 70, delta +3.4)" "$out"
check_contains "agent stalls: one line with the count per verdict (LOOP112)" "agent stalls: 3 -- never-started=1 stalled=2" "$out"
check_contains "review-catch mix surfaced" "clean-accept=1" "$out"
check_contains "cards-filed-by-origin surfaced" "pre-pr-review=1" "$out"
check_contains "no pricing -> tokens-only notice" "tokens-only report" "$out"
check_contains "empty feedback log -> one-line notice, no section garbage" \
    "repeat-feedback: no records" "$out"
check_not_contains "empty feedback log -> no repeat-rate garbage" "repeat rate:" "$out"

# =============================================================================
# 2. Pricing.
# =============================================================================
printf '{"enabled":true,"vsm":{"pricing":["sonnet:3.0","haiku:0.8"]}}' > "$work/.claude/maxine-agents.json"
out=$(run_report)
check_contains "priced sonnet cost (50000 tokens @ 3.0/1M = \$0.15)" '$0.15' "$out"
check_contains "priced total" 'total: $0.17' "$out"
printf '{"enabled":true}' > "$work/.claude/maxine-agents.json"

# =============================================================================
# 3. Filters.
# =============================================================================
out=$(run_report --card FIX1)
check_contains "--card keeps FIX1" "FIX1" "$out"
check_not_contains "--card drops FIX2 from per-card rows" "FIX2 " "$out"

out=$(run_report --since 2026-08-27T00:00:00Z)
check_not_contains "--since drops the old card" "OLD1" "$out"
out=$(run_report)
check_contains "no --since keeps the old card" "OLD1" "$out"

# =============================================================================
# 4. CSV.
# =============================================================================
out=$(run_report --csv)
check_contains "csv header" "card,lead_s,implement_s" "$out"
check_contains "csv FIX1 row (lead 2520s, implement 1800s)" "FIX1,2520,1800" "$out"

# =============================================================================
# 5. Durable-first merge + exact-line dedupe.
# =============================================================================
gc="$work/.git"
mkdir -p "$gc/maxine-agents/vsm-fetch"
cat > "$gc/maxine-agents/vsm-fetch/other__actor__vsm.jsonl" <<'EOF'
{"ts":"2026-08-27T12:00:00Z","event":"phase","card":"FIX9","phase":"pull","actor":"other/actor/x"}
{"ts":"2026-08-27T12:30:00Z","event":"phase","card":"FIX9","phase":"done","actor":"other/actor/x"}
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s1"}
EOF
out=$(run_report)
check_contains "a fetched actor's card appears in the merged report" "FIX9" "$out"
check_contains "merged completed count is 2 (dupe pull line NOT double-counted)" "completed (pull->done): 2" "$out"

# =============================================================================
# 6. Repeat-feedback stream (LOOP61 / AR-13): total, distinct classes,
#    repeat count/rate, top-3 recurring classes with PR numbers, and the
#    ts+pr+normal aggregation-layer dedupe across local+fetched copies.
# =============================================================================
cat > "$feedback" <<'EOF'
{"ts":"2026-08-27T09:00:00Z","pr":41,"author":"alice","path":"a.go","line":10,"comment":"nil check missing on optional unwrap","normal":"nil check missing on optional unwrap","repeat":false}
{"ts":"2026-08-27T09:05:00Z","pr":42,"author":"bob","path":"b.go","line":20,"comment":"nil check missing on optional unwrap again","normal":"nil check missing on optional unwrap","repeat":true}
{"ts":"2026-08-27T09:10:00Z","pr":45,"author":"carol","path":"c.go","line":5,"comment":"nil check missing on optional unwrap yet again","normal":"nil check missing on optional unwrap","repeat":true}
{"ts":"2026-08-27T09:15:00Z","pr":42,"author":"dave","path":"d.go","line":8,"comment":"add test for edge case","normal":"add test for edge case","repeat":false}
{"ts":"2026-08-27T09:20:00Z","pr":44,"author":"erin","path":"e.go","line":2,"comment":"add test for edge case please","normal":"add test for edge case","repeat":true}
{"ts":"2026-08-27T09:25:00Z","pr":40,"author":"frank","path":"f.go","line":1,"comment":"docstring missing","normal":"docstring missing","repeat":false}
{"ts":"2026-08-27T09:30:00Z","pr":46,"author":"grace","path":"g.go","line":3,"comment":"unused import","normal":"unused import","repeat":false}
EOF

out=$(run_report); rc=$?
[ "$rc" -eq 0 ] && report "populated feedback log still exits 0" 0 || report "populated feedback log still exits 0 (rc=$rc)" 1
check_contains "feedback total records is 7" "total feedback records: 7" "$out"
check_contains "feedback distinct classes is 4" "distinct classes: 4" "$out"
check_contains "feedback repeat count is 3" "repeats: 3" "$out"
check_contains "feedback repeat rate is 3/7 = 42.9%" "repeat rate: 42.9%" "$out"
check_contains "top recurring class #1 (nil-check, 3x, PR 41/42/45)" \
    "nil check missing on optional unwrap: 3x (PR 41, 42, 45)" "$out"
check_contains "top recurring class #2 (add-test, 2x, PR 42/44)" \
    "add test for edge case: 2x (PR 42, 44)" "$out"
check_not_contains "non-recurring class is not in the top-recurring list" "docstring missing:" "$out"

csvout=$(run_report --csv)
check_contains "csv columns stay byte-compatible with feedback data present" \
    "card,lead_s,implement_s,review_s,merge_queued_s,rework_rounds,escalated,pr,tokens,cost_usd" "$csvout"
check_not_contains "csv mode carries no repeat-feedback text (global aggregate, per-card only)" \
    "repeat-feedback" "$csvout"

# --- durable-fetch merge: a fetched actor's new record is counted, and a
# record sharing ts+pr+normal with a local one (but NOT byte-identical --
# different author/path/comment) is deduped at the aggregation layer, not
# just by sort -u's exact-line dedupe. ---
cat > "$gc/maxine-agents/vsm-fetch/other__actor__review-feedback.jsonl" <<'EOF'
{"ts":"2026-08-27T09:40:00Z","pr":47,"author":"heidi","path":"h.go","line":1,"comment":"missing test coverage","normal":"missing test coverage","repeat":false}
{"ts":"2026-08-27T09:00:00Z","pr":41,"author":"alice-mirror","path":"a-mirror.go","line":99,"comment":"nil check missing on optional unwrap (mirrored copy)","normal":"nil check missing on optional unwrap","repeat":false}
EOF
out=$(run_report)
check_contains "fetched actor's new feedback record is counted (total 7+1=8)" "total feedback records: 8" "$out"
check_contains "fetched actor's new class counted (distinct classes 4+1=5)" "distinct classes: 5" "$out"
check_contains "ts+pr+normal dup from fetch NOT double-counted (repeats stays 3)" "repeats: 3" "$out"
check_contains "repeat rate recomputed after merge (3/8 = 37.5%)" "repeat rate: 37.5%" "$out"

# --- stage times and rounds from spend rows when no vsm phase exists ---
vsm2="$tmp/vsm2.jsonl"
spend2="$tmp/spend2.jsonl"
cat > "$vsm2" <<'XEOF'
{"ts":"2026-09-01T10:00:00Z","event":"phase","card":"SPN1","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-09-01T12:00:00Z","event":"phase","card":"SPN1","phase":"merge_queued","actor":"h/u/s1"}
{"ts":"2026-09-01T12:10:00Z","event":"phase","card":"SPN1","phase":"done","actor":"h/u/s1"}
{"ts":"2026-09-01T10:00:00Z","event":"phase","card":"SPN2","phase":"pull","actor":"h/u/s1"}
XEOF
cat > "$spend2" <<'XEOF'
{"ts":"2026-09-01T10:30:00Z","card":"SPN1","model":"sonnet","tokens":10,"tool_uses":1,"duration_ms":1800000,"outcome":"implement","retries":0}
{"ts":"2026-09-01T11:00:00Z","card":"SPN1","model":"opus","tokens":10,"tool_uses":1,"duration_ms":300000,"outcome":"review","retries":0}
{"ts":"2026-09-01T11:20:00Z","card":"SPN1","model":"sonnet","tokens":10,"tool_uses":1,"duration_ms":600000,"outcome":"rework","retries":0}
{"ts":"2026-09-01T11:40:00Z","card":"SPN1","model":"opus","tokens":10,"tool_uses":1,"duration_ms":120000,"outcome":"review","retries":0}
XEOF
run_report2() {
    (cd "$work" && VSM_LOG="$vsm2" MODEL_SPEND_LOG="$spend2" REVIEW_CATCH_LOG="$tmp/none-c" \
        LOOP_TELEMETRY_LOG="$tmp/none-l" REVIEW_FEEDBACK_LOG="$tmp/none-f" "$reportsh" --no-fetch "$@")
}
out=$(run_report2 --csv)
check_contains "phases-from-spend: implement_s 1800, review_s 420, rework rounds 1" "SPN1,7800,1800,420,600,1," "$out"
out=$(run_report2)
spn1=$(printf '%s\n' "$out" | grep '^  SPN1 ')
check_contains "phases-from-spend: text row shows 30.0m implement" "30.0m" "$spn1"
check_contains "phases-from-spend: text row shows 7.0m review" "7.0m" "$spn1"
spn2=$(printf '%s\n' "$out" | grep '^  SPN2 ')
check_not_contains "no-data-dash: a card with no source for a stage never prints 0" " 0 " "$spn2"
check_not_contains "no-data-dash: no zero seconds either" "0s" "$spn2"
check_contains "no-data-dash: rounds print a dash" " - " "$spn2"

# value flags with no value exit 2 at once instead of spinning; an unknown flag is a usage error
for fl in --since --days --card; do
    (cd "$work" && perl -e 'alarm 5; exec @ARGV' /bin/bash "$reportsh" --no-fetch "$fl" >/dev/null 2>&1); rc=$?
    [ "$rc" -eq 2 ] && report "flag-needs-value: $fl with no value exits 2" 0 || report "flag-needs-value: $fl with no value exits 2 (rc=$rc)" 1
done
(cd "$work" && /bin/bash "$reportsh" --bogus >/dev/null 2>&1); rc=$?
[ "$rc" -eq 2 ] && report "usage-error: an unknown flag exits 2" 0 || report "usage-error: an unknown flag exits 2 (rc=$rc)" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-vsm-report: ok (all checks passed)"
    exit 0
fi
echo "check-vsm-report: $fail check(s) failed" >&2
exit 1
