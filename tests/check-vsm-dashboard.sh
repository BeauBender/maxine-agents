#!/bin/bash
# tests/check-vsm-dashboard.sh -- selftest for
# plugins/maxine-agents/scripts/vsm-dashboard.sh (LOOP66): the self-contained
# HTML value-stream dashboard, built entirely by shelling out to the
# already-shipped vsm-report.sh (--csv for per-card rows, text output for
# the global aggregates) -- this test never touches vsm-report.sh or
# vsm-report.awk, only vsm-dashboard.sh's own three new files.
#
# Fixture numbers (hand-computed, cross-checked against a real
# vsm-report.sh run before being pinned into check_contains below):
#   FIX1  pull 10:00 -> implement 10:10 -> review_start 10:40 ->
#         merge_queued 10:50 -> done 11:00. lead=3600s(1.0h),
#         implement=1800s(30.0m), review=600s(10.0m), merge_queued=600s
#         (10.0m) -> cycle=3000s(50.0m). rework=1, escalated=0, pr=101,
#         tokens=40000 (model sonnet).
#   FIX2  pull 12:00 -> implement 12:05 -> review_start 12:15 -> done
#         12:20 (no merge_queued phase at all). lead=1200s(20.0m),
#         implement=600s(10.0m), review=300s(5.0m), merge_queued=0 ->
#         cycle=900s(15.0m). rework=2, escalated=1, no merged mark (pr
#         column blank), tokens=15000 (model haiku).
#   FIX3  pull 13:00 -> implement 13:02 -> review_start 13:12 ->
#         merge_queued 13:14 -> done 13:44. lead=2640s(44.0m),
#         implement=600s(10.0m), review=120s(2.0m), merge_queued=1800s
#         (30.0m) -> cycle=2520s(42.0m). rework=0, escalated=0, pr=103,
#         tokens=60000 (model opus).
#   FIX4  pull only, nothing else -- incomplete: lead=0, cycle=0,
#         tokens=0 (no spend record), rework=0, escalated=0, no pr.
#
# Derived KPIs by hand from the four rows above:
#   cards seen: 4, completed: 3
#   lead times (completed only): 1200, 2640, 3600 -> median(p50, idx2)
#     =2640s=44.0m, p90(idx3)=3600s=1.0h (vsm-report.awk's OWN number --
#     parsed verbatim, never recomputed by vsm-dashboard.sh).
#   cycle times (completed only): 900, 2520, 3000 -> median(idx2)=2520s
#     =42.0m, p90(idx3)=3000s=50.0m (vsm-dashboard.sh's own derived
#     metric -- see its header for why the algorithm is a deliberate
#     independent copy of vsm-report.awk's isort/pctl/fmt_dur).
#   rework rate: 2 of 4 cards have rework_rounds>0 (FIX1, FIX2) -> 50.0%.
#   tokens by model: sonnet=40000, haiku=15000, opus=60000, total=115000.
#   loop-telemetry: wait_on_user x2, api_throttle count=4 + api_unavailable
#     count=2 -> throttle events=6; test_run x4 (3 pass, 1 fail) -> pass
#     rate 75%; card_filed reflect x3, friction x1.
#   review-feedback: 4 records, 2 distinct classes, 2 repeats -> 50.0%.
#   pricing (sonnet:3.0, haiku:0.8, opus:15.0): sonnet 40000tok*3.0/1e6=
#     $0.12, haiku 15000*0.8/1e6=$0.012->$0.01, opus 60000*15.0/1e6=$0.90,
#     total 0.12+0.012+0.9=1.032->$1.03.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Hermetic to operator gitconfig -- fixture
# repos come only from tests/lib/fixture-repo.sh's make_fixture_repo (git
# init + explicit user.email/user.name; no branch created or assumed, no
# remote configured -- the durable-fetch leg this exercises therefore hits
# its own "remote unreachable, degrade to local" path for free, with zero
# extra setup). set -u only (not set -e): a fail counter tracks the
# verdict so later checks still run after an earlier one fails.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
DASHBOARD_SH="$plugin_root/scripts/vsm-dashboard.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-vsm-dashboard.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
# 1. Main fixture: a real (git init) repo + crafted streams via env-path
#    overrides (VSM_LOG etc.) -- proves vsm-dashboard.sh honors the same
#    overrides vsm-report.sh honors, since it is literally just shelling
#    out to that script with them still exported.
# =============================================================================
work="$tmp/work"
make_fixture_repo "$work" '{"enabled":true}'

vsm="$tmp/vsm.jsonl"
cat > "$vsm" <<'EOF'
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-08-27T10:10:00Z","event":"phase","card":"FIX1","phase":"implement","actor":"h/u/s1"}
{"ts":"2026-08-27T10:40:00Z","event":"phase","card":"FIX1","phase":"review_start","actor":"h/u/s1"}
{"ts":"2026-08-27T10:45:00Z","event":"mark","card":"FIX1","phase":"rework","actor":"h/u/s1","rounds":1}
{"ts":"2026-08-27T10:50:00Z","event":"phase","card":"FIX1","phase":"merge_queued","actor":"h/u/s1"}
{"ts":"2026-08-27T10:59:00Z","event":"mark","card":"FIX1","phase":"merged","actor":"h/u/s1","pr":101}
{"ts":"2026-08-27T11:00:00Z","event":"phase","card":"FIX1","phase":"done","actor":"h/u/s1"}
{"ts":"2026-08-27T12:00:00Z","event":"phase","card":"FIX2","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-08-27T12:05:00Z","event":"phase","card":"FIX2","phase":"implement","actor":"h/u/s1"}
{"ts":"2026-08-27T12:10:00Z","event":"mark","card":"FIX2","phase":"rework","actor":"h/u/s1","rounds":1}
{"ts":"2026-08-27T12:15:00Z","event":"phase","card":"FIX2","phase":"review_start","actor":"h/u/s1"}
{"ts":"2026-08-27T12:16:00Z","event":"mark","card":"FIX2","phase":"rework","actor":"h/u/s1","rounds":2}
{"ts":"2026-08-27T12:18:00Z","event":"mark","card":"FIX2","phase":"escalated","actor":"h/u/s1"}
{"ts":"2026-08-27T12:20:00Z","event":"phase","card":"FIX2","phase":"done","actor":"h/u/s1"}
{"ts":"2026-08-27T13:00:00Z","event":"phase","card":"FIX3","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-08-27T13:02:00Z","event":"phase","card":"FIX3","phase":"implement","actor":"h/u/s1"}
{"ts":"2026-08-27T13:12:00Z","event":"phase","card":"FIX3","phase":"review_start","actor":"h/u/s1"}
{"ts":"2026-08-27T13:14:00Z","event":"phase","card":"FIX3","phase":"merge_queued","actor":"h/u/s1"}
{"ts":"2026-08-27T13:44:00Z","event":"mark","card":"FIX3","phase":"merged","actor":"h/u/s1","pr":103}
{"ts":"2026-08-27T13:44:00Z","event":"phase","card":"FIX3","phase":"done","actor":"h/u/s1"}
{"ts":"2026-08-27T14:00:00Z","event":"phase","card":"FIX4","phase":"pull","actor":"h/u/s1"}
EOF

spend="$tmp/spend.jsonl"
cat > "$spend" <<'EOF'
{"ts":"2026-08-27T10:59:00Z","card":"FIX1","model":"sonnet","tokens":40000,"tool_uses":10,"duration_ms":1,"outcome":"merged","retries":0}
{"ts":"2026-08-27T12:19:00Z","card":"FIX2","model":"haiku","tokens":15000,"tool_uses":5,"duration_ms":1,"outcome":"escalated","retries":0}
{"ts":"2026-08-27T13:43:00Z","card":"FIX3","model":"opus","tokens":60000,"tool_uses":20,"duration_ms":1,"outcome":"merged","retries":0}
EOF

loop="$tmp/loop.jsonl"
cat > "$loop" <<'EOF'
{"ts":"2026-08-27T10:05:00Z","event":"wait_on_user","kind":"question","reason":""}
{"ts":"2026-08-27T10:06:00Z","event":"wait_on_user","kind":"question","reason":""}
{"ts":"2026-08-27T10:07:00Z","event":"api_throttle","count":4,"window":500}
{"ts":"2026-08-27T10:08:00Z","event":"api_unavailable","count":2,"window":500}
{"ts":"2026-08-27T10:09:00Z","event":"test_run","suite":"run-all.sh","duration_s":60,"outcome":"pass","sha":"a"}
{"ts":"2026-08-27T10:10:00Z","event":"test_run","suite":"run-all.sh","duration_s":60,"outcome":"pass","sha":"b"}
{"ts":"2026-08-27T10:11:00Z","event":"test_run","suite":"run-all.sh","duration_s":60,"outcome":"pass","sha":"c"}
{"ts":"2026-08-27T10:12:00Z","event":"test_run","suite":"run-all.sh","duration_s":60,"outcome":"fail","sha":"d"}
{"ts":"2026-08-27T10:13:00Z","event":"card_filed","origin":"reflect"}
{"ts":"2026-08-27T10:14:00Z","event":"card_filed","origin":"reflect"}
{"ts":"2026-08-27T10:15:00Z","event":"card_filed","origin":"reflect"}
{"ts":"2026-08-27T10:16:00Z","event":"card_filed","origin":"friction"}
EOF

feedback="$tmp/feedback.jsonl"
cat > "$feedback" <<'EOF'
{"ts":"2026-08-27T09:00:00Z","pr":201,"author":"a","path":"a.go","line":1,"comment":"missing null check","normal":"missing null check","repeat":false}
{"ts":"2026-08-27T09:05:00Z","pr":202,"author":"b","path":"b.go","line":2,"comment":"missing null check again","normal":"missing null check","repeat":true}
{"ts":"2026-08-27T09:10:00Z","pr":203,"author":"c","path":"c.go","line":3,"comment":"unused import","normal":"unused import","repeat":false}
{"ts":"2026-08-27T09:15:00Z","pr":204,"author":"d","path":"d.go","line":4,"comment":"unused import again","normal":"unused import","repeat":true}
EOF

catch="$tmp/catch-missing.jsonl"   # deliberately never created (missing-file path)

run_dashboard() {
    (cd "$work" && VSM_LOG="$vsm" MODEL_SPEND_LOG="$spend" LOOP_TELEMETRY_LOG="$loop" \
        REVIEW_FEEDBACK_LOG="$feedback" REVIEW_CATCH_LOG="$catch" \
        "$DASHBOARD_SH" "$@")
}

out1="$tmp/dashboard1.html"
rc=0
run_dashboard --output "$out1" >/dev/null || rc=$?
report "dashboard exits 0 (unpriced)" "$rc"
report "output file is non-empty" "$([ -s "$out1" ] && echo 0 || echo 1)"
html=$(cat "$out1")

# --- KPI tiles: exact values, hand-computed above ---------------------------
check_contains "Cards tile: 4 seen" \
    'Cards</div><div class="kpi-value">4</div><div class="kpi-sub">3 completed' "$html"
check_contains "Lead Time tile: median 44.0m p90 1.0h (vsm-report.awk's own number)" \
    'Lead Time</div><div class="kpi-value">44.0m</div><div class="kpi-sub">p90 1.0h' "$html"
check_contains "Cycle Time tile: median 42.0m p90 50.0m (this script's derived metric)" \
    'Cycle Time</div><div class="kpi-value">42.0m</div><div class="kpi-sub">p90 50.0m' "$html"
check_contains "Rework Rate tile: 50.0% (2 of 4 cards)" \
    'Rework Rate</div><div class="kpi-value">50.0%</div><div class="kpi-sub">2 / 4 cards' "$html"
check_contains "Repeat-Feedback Rate tile: 50.0% (2 of 4 records)" \
    'Repeat-Feedback Rate</div><div class="kpi-value">50.0%</div><div class="kpi-sub">2 / 4 records' "$html"
check_contains "Test Pass Rate tile: 75% (4 runs)" \
    'Test Pass Rate</div><div class="kpi-value">75%</div><div class="kpi-sub">4 runs' "$html"
check_contains "Throttle Events tile: 6 (4 api_throttle + 2 api_unavailable), 2 wait_on_user" \
    'Throttle Events</div><div class="kpi-value">6</div><div class="kpi-sub">2 wait_on_user' "$html"
check_contains "cards filed by origin: reflect chip shows 3" '<span class="chip origin">reflect: 3</span>' "$html"
check_contains "cards filed by origin: friction chip shows 1" '<span class="chip origin">friction: 1</span>' "$html"
check_contains "cost: unpriced total is 115000 tokens (40000+15000+60000)" '115000 tokens' "$html"
check_contains "cost: unpriced notice matches vsm-report.sh's own wording" 'tokens-only' "$html"
check_not_contains "cost: no per-model breakdown when pricing is not configured" '<table class="cost-table">' "$html"

# --- Per-card rows -----------------------------------------------------------
check_contains "FIX1 row present" 'data-card="FIX1"' "$html"
check_contains "FIX1 tokens (40000)" '40000' "$html"
check_contains "FIX1 PR (101)" '<td class="col-num">101</td>' "$html"
check_contains "FIX1 lead 1.0h, cycle 50.0m in its row" \
    '<td class="col-num">1.0h</td><td class="col-num">50.0m</td></tr>' "$html"
check_contains "FIX2 row present" 'data-card="FIX2"' "$html"
check_contains "FIX2 shows the escalated badge" 'ESC</span>' "$html"
check_contains "FIX2 lead 20.0m, cycle 15.0m in its row" \
    '<td class="col-num">20.0m</td><td class="col-num">15.0m</td></tr>' "$html"
check_contains "FIX3 row present" 'data-card="FIX3"' "$html"
check_contains "FIX3 PR (103)" '<td class="col-num">103</td>' "$html"
check_contains "FIX4 (incomplete) row present" 'data-card="FIX4"' "$html"
check_contains "FIX4 (incomplete) shows In Progress status" \
    '<td class="col-status status-inprogress">In Progress</td>' "$html"
check_contains "FIX4 (incomplete) phase bar shows not-started placeholder" \
    '<span class="bar-empty">not started</span>' "$html"

# --- No network requests -----------------------------------------------------
if printf '%s' "$html" | grep -qE 'https?://'; then
    printf 'check-vsm-dashboard: FAIL -- output contains an http(s):// URL (network dependency)\n' >&2
    fail=$((fail + 1))
else
    report "no http(s):// URL anywhere in the generated HTML" 0
fi

# --- Theme-aware light/dark (rework round 1): dark stays the default, one
#     prefers-color-scheme:light block redefines the custom properties to
#     an accessible palette. Cheap string asserts, no new fixture: the
#     dark accent's default value staying present proves requirement (1)
#     (dark unchanged as default); the light block's marker plus one of
#     its OWN redefined values (a hex this dashboard never uses in dark
#     mode) proves both the media query exists AND that at least one
#     custom property is redefined inside it, without parsing CSS. -----
check_contains "dark palette stays the default (--accent unchanged)" '--accent:   #4f8ef7;' "$html"
check_contains "a prefers-color-scheme: light media query is present" 'prefers-color-scheme: light' "$html"
check_contains "the light block redefines --accent to a light-mode value" '--accent:   #1d4ed8;' "$html"

# =============================================================================
# 2. Pricing configured -- dollars appear (same contract as vsm-report.sh:
#    dollars only once vsm.pricing is set).
# =============================================================================
printf '{"enabled":true,"vsm":{"pricing":["sonnet:3.0","haiku:0.8","opus:15.0"]}}' > "$work/.claude/maxine-agents.json"
out2="$tmp/dashboard2.html"
rc=0
run_dashboard --output "$out2" >/dev/null || rc=$?
report "dashboard exits 0 (priced)" "$rc"
html2=$(cat "$out2")

check_contains "priced total (0.12+0.012+0.9=1.032 -> \$1.03)" '<div class="kpi-value">$1.03</div>' "$html2"
check_contains "priced sonnet row (40000 tok @ 3.0/1M = \$0.12)" '<td>sonnet</td><td>40000</td><td>$0.12</td>' "$html2"
check_contains "priced haiku row (15000 tok @ 0.8/1M = \$0.012 -> \$0.01)" '<td>haiku</td><td>15000</td><td>$0.01</td>' "$html2"
check_contains "priced opus row (60000 tok @ 15.0/1M = \$0.90)" '<td>opus</td><td>60000</td><td>$0.90</td>' "$html2"
check_not_contains "priced output carries no tokens-only notice" 'tokens-only' "$html2"

printf '{"enabled":true}' > "$work/.claude/maxine-agents.json"

# =============================================================================
# 3. --days passthrough: a window too narrow to cover the fixture's
#    2026-08-27 timestamps degrades to the SAME clean empty state as truly
#    missing telemetry (still exit 0) -- proves the flag actually reaches
#    vsm-report.sh's own --days/--since computation rather than being a
#    silent no-op.
# =============================================================================
out3="$tmp/dashboard3.html"
rc=0
run_dashboard --output "$out3" --days 1 >/dev/null || rc=$?
report "--days 1 (older-than-window fixture) still exits 0" "$rc"
check_contains "--days 1 narrows to nothing -> empty-state page" \
    'No value-stream telemetry yet.' "$(cat "$out3")"

out3b="$tmp/dashboard3b.html"
rc=0
run_dashboard --output "$out3b" --days 3650 >/dev/null || rc=$?
report "--days 3650 (wide window) exits 0" "$rc"
check_contains "--days 3650 keeps the fixture's cards (window note + Cards tile)" \
    'window: last 3650 day(s)' "$(cat "$out3b")"
check_contains "--days 3650 keeps FIX1's data" 'data-card="FIX1"' "$(cat "$out3b")"

# =============================================================================
# 4. Zero/missing telemetry -> clean empty-state page, exit 0. A separate,
#    untouched fixture repo with env paths pointing at files that were
#    never created.
# =============================================================================
empty_work="$tmp/empty-work"
make_fixture_repo "$empty_work" '{"enabled":true}'
out4="$tmp/dashboard-empty.html"
rc=0
(cd "$empty_work" && VSM_LOG="$tmp/nope-vsm.jsonl" MODEL_SPEND_LOG="$tmp/nope-spend.jsonl" \
    LOOP_TELEMETRY_LOG="$tmp/nope-loop.jsonl" REVIEW_FEEDBACK_LOG="$tmp/nope-fb.jsonl" \
    REVIEW_CATCH_LOG="$tmp/nope-catch.jsonl" "$DASHBOARD_SH" --output "$out4") >/dev/null || rc=$?
report "empty/missing telemetry: exits 0" "$rc"
report "empty/missing telemetry: output file is non-empty" "$([ -s "$out4" ] && echo 0 || echo 1)"
empty_html=$(cat "$out4")
check_contains "empty/missing telemetry: clean empty-state message" 'No value-stream telemetry yet.' "$empty_html"
check_contains "empty/missing telemetry: valid HTML doctype present" '<!DOCTYPE html>' "$empty_html"
check_not_contains "empty/missing telemetry: no KPI grid rendered" 'kpi-grid' "$empty_html"
check_not_contains "empty/missing telemetry: no per-card table rendered" 'table class="cards"' "$empty_html"
check_contains "empty-state page is ALSO theme-aware (own prefers-color-scheme: light block)" \
    'prefers-color-scheme: light' "$empty_html"
# make_fixture_repo stages (never commits) .claude/maxine-agents.json -- see its
# own doc comment in tests/lib/fixture-repo.sh -- so the pre-existing
# baseline is that one staged line, not a fully empty status. --output
# pointed outside the repo (into $tmp), so nothing else should ever move.
empty_status=$(cd "$empty_work" && git status --porcelain)
case "$empty_status" in
    'A  .claude/maxine-agents.json') report "empty/missing telemetry: fixture repo's working tree stays byte-clean" 0 ;;
    *) report "empty/missing telemetry: fixture repo's working tree stays byte-clean (got: $empty_status)" 1 ;;
esac

# =============================================================================
# 5. Hostile telemetry values (a card id and an origin each containing
#    <script>) render escaped everywhere, never raw -- own minimal fixture
#    so the XSS assertions never entangle with section 1's exact numbers.
# =============================================================================
xss_work="$tmp/xss-work"
make_fixture_repo "$xss_work" '{"enabled":true}'
xss_vsm="$tmp/xss-vsm.jsonl"
cat > "$xss_vsm" <<'EOF'
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"XSS<script>alert(1)</script>","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-08-27T10:05:00Z","event":"phase","card":"XSS<script>alert(1)</script>","phase":"implement","actor":"h/u/s1"}
{"ts":"2026-08-27T10:10:00Z","event":"phase","card":"XSS<script>alert(1)</script>","phase":"done","actor":"h/u/s1"}
EOF
xss_loop="$tmp/xss-loop.jsonl"
cat > "$xss_loop" <<'EOF'
{"ts":"2026-08-27T10:01:00Z","event":"card_filed","origin":"evil<script>bad()</script>"}
EOF
out5="$tmp/dashboard-xss.html"
rc=0
(cd "$xss_work" && VSM_LOG="$xss_vsm" MODEL_SPEND_LOG="$tmp/xss-nospend.jsonl" \
    LOOP_TELEMETRY_LOG="$xss_loop" REVIEW_FEEDBACK_LOG="$tmp/xss-nofb.jsonl" \
    REVIEW_CATCH_LOG="$tmp/xss-nocatch.jsonl" "$DASHBOARD_SH" --output "$out5") >/dev/null || rc=$?
report "hostile-value fixture: exits 0" "$rc"
xss_html=$(cat "$out5")

if printf '%s' "$xss_html" | grep -qF '<script>alert(1)'; then
    printf 'check-vsm-dashboard: FAIL -- raw <script> from a card id leaked unescaped\n' >&2
    fail=$((fail + 1))
else
    report "hostile card id: raw <script> does NOT appear" 0
fi
if printf '%s' "$xss_html" | grep -qF '<script>bad()'; then
    printf 'check-vsm-dashboard: FAIL -- raw <script> from an origin leaked unescaped\n' >&2
    fail=$((fail + 1))
else
    report "hostile origin: raw <script> does NOT appear" 0
fi
check_contains "hostile card id renders HTML-escaped" '&lt;script&gt;alert(1)&lt;/script&gt;' "$xss_html"
check_contains "hostile origin renders HTML-escaped" '&lt;script&gt;bad()&lt;/script&gt;' "$xss_html"

# =============================================================================
# 6. Default --output convention: no --output flag -> <git-common-dir>/maxine-agents/
#    vsm-dashboard.html, so the run leaves the work tree clean. Run
#    from a THIRD fixture (never touched by any other section) so this is
#    the only thing that can dirty it, then assert the tree is byte-clean
#    apart from that one new file.
# =============================================================================
default_work="$tmp/default-work"
make_fixture_repo "$default_work" '{"enabled":true}'
rc=0
dash_path=$(cd "$default_work" && VSM_LOG="$vsm" MODEL_SPEND_LOG="$spend" LOOP_TELEMETRY_LOG="$loop" \
    REVIEW_FEEDBACK_LOG="$feedback" REVIEW_CATCH_LOG="$catch" "$DASHBOARD_SH") || rc=$?
report "default --output: dashboard exits 0" "$rc"
default_gc=$(git -C "$default_work" rev-parse --path-format=absolute --git-common-dir)
report "default --output: vsm-dashboard.html landed under <git-common-dir>/maxine-agents/" "$([ -f "$default_gc/maxine-agents/vsm-dashboard.html" ] && [ "$dash_path" = "$default_gc/maxine-agents/vsm-dashboard.html" ] && echo 0 || echo 1)"
report "default --output: no vsm-dashboard.html at the repo root" "$([ ! -e "$default_work/vsm-dashboard.html" ] && echo 0 || echo 1)"
# make_fixture_repo stages but never commits .claude/maxine-agents.json: that is the one baseline line.
status=$(cd "$default_work" && git status --porcelain)
line_count=$(printf '%s\n' "$status" | grep -c .)
if [ "$line_count" -eq 1 ] && printf '%s\n' "$status" | grep -qxF 'A  .claude/maxine-agents.json'; then
    report "default --output: the dashboard leaves no untracked file" 0
else
    report "default --output: the dashboard leaves no untracked file (got: $status)" 1
fi

# =============================================================================
# 7. Stage times and rounds derived from spend rows reach the dashboard; a card
#    with no data shows a dash for rounds.
# =============================================================================
sp_work="$tmp/spend-work"
make_fixture_repo "$sp_work" '{"enabled":true}'
sp_vsm="$tmp/sp-vsm.jsonl"
sp_spend="$tmp/sp-spend.jsonl"
cat > "$sp_vsm" <<'XEOF'
{"ts":"2026-09-01T10:00:00Z","event":"phase","card":"SPN1","phase":"pull","actor":"h/u/s1"}
{"ts":"2026-09-01T12:00:00Z","event":"phase","card":"SPN1","phase":"done","actor":"h/u/s1"}
{"ts":"2026-09-01T10:00:00Z","event":"phase","card":"SPN2","phase":"pull","actor":"h/u/s1"}
XEOF
cat > "$sp_spend" <<'XEOF'
{"ts":"2026-09-01T10:30:00Z","card":"SPN1","model":"sonnet","tokens":10,"tool_uses":1,"duration_ms":1800000,"outcome":"implement","retries":0}
{"ts":"2026-09-01T11:20:00Z","card":"SPN1","model":"sonnet","tokens":10,"tool_uses":1,"duration_ms":600000,"outcome":"rework","retries":0}
XEOF
sp_out="$tmp/sp-dashboard.html"
(cd "$sp_work" && VSM_LOG="$sp_vsm" MODEL_SPEND_LOG="$sp_spend" LOOP_TELEMETRY_LOG="$tmp/sp-nl" \
    REVIEW_FEEDBACK_LOG="$tmp/sp-nf" REVIEW_CATCH_LOG="$tmp/sp-nc" "$DASHBOARD_SH" --output "$sp_out") >/dev/null
sp_html=$(cat "$sp_out" 2>/dev/null)
check_contains "spend-derived implement time reaches the phase bar" 'title="implement: 30.0m"' "$sp_html"
sp_row1=$(printf '%s\n' "$sp_html" | grep 'data-card="SPN1"')
sp_row2=$(printf '%s\n' "$sp_html" | grep 'data-card="SPN2"')
check_contains "spend-derived rework round shows in the rounds column" '<td class="col-num">1</td>' "$sp_row1"
check_contains "a card with no data shows a dash for rounds" 'not started</span></td><td class="col-num">-</td>' "$sp_row2"

# 8. Outside a git repo the default output is a file in the cwd, never a new .git/.
ng="$tmp/nogit"; mkdir -p "$ng"
(cd "$ng" && GIT_CEILING_DIRECTORIES="$tmp" VSM_LOG="$tmp/ng-v" MODEL_SPEND_LOG="$tmp/ng-s" LOOP_TELEMETRY_LOG="$tmp/ng-l" \
    REVIEW_FEEDBACK_LOG="$tmp/ng-f" REVIEW_CATCH_LOG="$tmp/ng-c" "$DASHBOARD_SH") >/dev/null 2>&1
[ ! -e "$ng/.git" ] && [ -f "$ng/vsm-dashboard.html" ]
report "outside a repo the dashboard lands in the cwd and creates no .git" "$?"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-vsm-dashboard: ok (all checks passed)"
    exit 0
fi
echo "check-vsm-dashboard: $fail check(s) failed" >&2
exit 1
