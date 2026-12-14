#!/bin/bash
# scripts/vsm-dashboard.sh -- a glanceable, self-contained HTML dashboard over the value-stream telemetry vsm-report.sh aggregates. Like
# kanban-board.sh: one command, inline CSS/JS, zero network requests once written, works via file://, HTML-escapes every telemetry-derived
# string, exit 0 even with nothing to show.   Usage: vsm-dashboard.sh [--output <file>] [--days N]
#   --output <file>: where to write the HTML (default <git-common-dir>/maxine-agents/vsm-dashboard.html, never the work tree; root from lib/config.sh's _devloop_repo_root). --days N: passed through to vsm-report.sh.
# It does NOT parse JSONL itself: it is a thin aggregator over `vsm-report.sh --csv` (per-card rows: card,lead_s,implement_s,review_s,
# merge_queued_s,rework_rounds,escalated,pr,tokens,cost_usd; cost_usd is always empty, no per-card dollar figure exists upstream) and the
# `vsm-report.sh` text (the global aggregates; per-model cost only when vsm.pricing is set; the repeat-feedback rate is text-only).
# CYCLE TIME is this dashboard's own metric: implement_s + review_s + merge_queued_s per completed card (the active build/review/integrate
# span, excluding claim-to-start latency). Its percentiles use vsm-report.awk's isort/pctl algorithm and fmt_dur thresholds (a small, deliberate
# duplicate) so the numbers read consistently; lead time's median/p90 is parsed verbatim from vsm-report.sh, never recomputed.
# The rework rate, phase-residence bar, current-phase column and swarm targets are explained above the code that computes them.
# Zero/missing telemetry (cards seen: 0) -> a clean empty-state page, still exit 0. bash-3.2-safe; no system jq; BSD-portable awk.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../lib/config.sh"   # _devloop_repo_root -- same anchor vsm-report.sh/vsm-sync.sh use

die() { echo "vsm-dashboard: $*" >&2; exit 1; }

VSM_REPORT_SH="$SCRIPT_DIR/vsm-report.sh"
VSM_SYNC_SH="$SCRIPT_DIR/vsm-sync.sh"
[ -f "$VSM_REPORT_SH" ] || die "vsm-report.sh not found next to this script"

OUTPUT=""
DAYS=""
while [ $# -gt 0 ]; do
    case "$1" in
        --output) OUTPUT="$2"; shift 2 ;;
        --days)   DAYS="$2";   shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done

ROOT="$(_devloop_repo_root)"
if [ -z "$OUTPUT" ]; then
    _vd_gc=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || _vd_gc=""
    if [ -n "$_vd_gc" ]; then
        mkdir -p "$_vd_gc/maxine-agents"
        OUTPUT="$_vd_gc/maxine-agents/vsm-dashboard.html"
    else
        # Outside a repo there is no git dir to hold the file; never invent one.
        OUTPUT="$ROOT/vsm-dashboard.html"
    fi
fi

if [ -n "$DAYS" ]; then
    case "$DAYS" in
        ''|*[!0-9]*) die "--days wants a non-negative integer, got '$DAYS'" ;;
    esac
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# html_escape: print string with & < > " ' escaped for safe HTML inclusion
# (verbatim copy of kanban-board.sh's escaper -- same five entities, same
# sed pipeline, so the two dashboards' escaping discipline never diverges).
html_escape() {
    printf '%s' "$1" | sed \
        -e 's/&/\&amp;/g' \
        -e 's/</\&lt;/g'  \
        -e 's/>/\&gt;/g'  \
        -e 's/"/\&quot;/g' \
        -e "s/'/\&#39;/g"
}

# fmt_dur <seconds> -- mirrors vsm-report.awk's fmt_dur() thresholds/format
# exactly (>=3600s -> "%.1fh", >=60s -> "%.1fm", else "%ds"). A deliberate,
# tiny, independent copy: cycle time is THIS script's own derived metric
# (vsm-report.awk has no such field to format), so there is nothing in the
# owned-by-another-lane file to call instead.
fmt_dur() {
    awk -v s="$1" 'BEGIN {
        s = s + 0
        if (s >= 3600) { printf "%.1fh", s / 3600; exit }
        if (s >= 60)   { printf "%.1fm", s / 60; exit }
        printf "%ds", s
    }'
}

# ---------------------------------------------------------------------------
# Data: one durable fetch (best-effort, offline-tolerant -- degrades to
# local-only silently), then two --no-fetch reads off that SAME snapshot:
# --csv for per-card rows, text for the global tiles. --no-fetch on both
# avoids re-fetching twice AND keeps the csv view and text view describing
# the identical merged-stream snapshot instead of two moments apart.
# ---------------------------------------------------------------------------

if [ -f "$VSM_SYNC_SH" ]; then
    /bin/bash "$VSM_SYNC_SH" fetch --quiet >/dev/null 2>&1 || true
fi

if [ -n "$DAYS" ]; then
    csv_out=$("$VSM_REPORT_SH" --no-fetch --days "$DAYS" --csv)
    text_out=$("$VSM_REPORT_SH" --no-fetch --days "$DAYS")
else
    csv_out=$("$VSM_REPORT_SH" --no-fetch --csv)
    text_out=$("$VSM_REPORT_SH" --no-fetch)
fi

# --- Global tiles the text report already carries verbatim -----------------

cards_seen=0
completed=0
_line=$(printf '%s\n' "$text_out" | grep '^cards seen:' | head -1)
if [ -n "$_line" ]; then
    cards_seen=$(printf '%s\n' "$_line" | sed -n 's/^cards seen: \([0-9][0-9]*\).*/\1/p')
    completed=$(printf '%s\n' "$_line" | sed -n 's/.*completed (pull->done): \([0-9][0-9]*\).*/\1/p')
fi
[ -n "$cards_seen" ] || cards_seen=0
[ -n "$completed" ] || completed=0

# ---------------------------------------------------------------------------
# Empty/missing telemetry -> a clean empty-state page, still exit 0.
# ---------------------------------------------------------------------------

TMPFILE="$(mktemp "${TMPDIR:-/tmp}/vsm-dashboard-XXXXXX.html")"

if [ "$cards_seen" -eq 0 ]; then
    {
cat << 'HTMLEMPTY'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Value-Stream Dashboard</title>
  <style>
    :root {
      --bg:       #0f1117;
      --surface:  #1a1d24;
      --text:     #e4e6ed;
      --muted:    #7b8191;
      --accent:   #4f8ef7;
      --r:        6px;
    }
    @media (prefers-color-scheme: light) {
      :root {
        --bg:      #f5f6f8;
        --surface: #ffffff;
        --text:    #12141a;
        --muted:   #55606e;
        --accent:  #1d4ed8;
      }
    }
    *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      background: var(--bg); color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
      min-height: 100vh; display: flex; align-items: center; justify-content: center;
    }
    #empty-state { text-align: center; max-width: 460px; padding: 24px; }
    #empty-state h1 { font-size: 18px; color: var(--accent); margin-bottom: 10px; }
    #empty-state p { font-size: 13px; color: var(--muted); line-height: 1.6; margin-top: 6px; }
    #empty-state code {
      background: var(--surface); border-radius: 4px; padding: 1px 6px;
      font-family: ui-monospace, "SF Mono", Menlo, Consolas, monospace; font-size: 12px;
    }
  </style>
</head>
<body>
  <div id="empty-state">
    <h1>Value-Stream Dashboard</h1>
    <p>No value-stream telemetry yet.</p>
    <p>Nothing has been recorded in <code>.claude/.vsm.jsonl</code> (or its
       durable per-actor copies) for this window. Run the loop for a
       while -- claim a card, move it through the board -- then
       regenerate this dashboard.</p>
  </div>
</body>
</html>
HTMLEMPTY
    } > "$TMPFILE"
    mv "$TMPFILE" "$OUTPUT"
    printf '%s\n' "$OUTPUT"
    exit 0
fi

# ---------------------------------------------------------------------------
# Non-empty path: parse the rest of the text report's global tiles.
# ---------------------------------------------------------------------------

lead_median="-"; lead_p90="-"
_line=$(printf '%s\n' "$text_out" | grep '^lead time: median' | head -1)
if [ -n "$_line" ]; then
    lead_median=$(printf '%s\n' "$_line" | sed -n 's/^lead time: median \([^ ]*\).*/\1/p')
    lead_p90=$(printf '%s\n' "$_line" | sed -n 's/.*p90 \(.*\)/\1/p')
fi

test_pass_disp="-"; test_runs_n=0
_line=$(printf '%s\n' "$text_out" | grep '^  test runs:' | head -1)
if [ -n "$_line" ]; then
    test_runs_n=$(printf '%s\n' "$_line" | sed -n 's/^  test runs: \([0-9][0-9]*\).*/\1/p')
    test_pass_pct=$(printf '%s\n' "$_line" | sed -n 's/.*pass rate \([0-9][0-9]*\)%.*/\1/p')
    [ -n "$test_pass_pct" ] && test_pass_disp="${test_pass_pct}%"
fi
[ -n "$test_runs_n" ] || test_runs_n=0

throttle_events=0; wait_events=0
_line=$(printf '%s\n' "$text_out" | grep '^  wait_on_user events:' | head -1)
if [ -n "$_line" ]; then
    wait_events=$(printf '%s\n' "$_line" | sed -n 's/^  wait_on_user events: \([0-9][0-9]*\).*/\1/p')
    throttle_events=$(printf '%s\n' "$_line" | sed -n 's/.*api backpressure count: \([0-9][0-9]*\).*/\1/p')
fi
[ -n "$wait_events" ] || wait_events=0
[ -n "$throttle_events" ] || throttle_events=0

filed_html=""
_line=$(printf '%s\n' "$text_out" | grep '^  cards filed by origin:' | head -1)
if [ -n "$_line" ]; then
    _pairs=$(printf '%s\n' "$_line" | sed 's/^  cards filed by origin://')
    for _pair in $_pairs; do
        [ -n "$_pair" ] || continue
        _forigin="${_pair%%=*}"
        _fcount="${_pair##*=}"
        _forigin_esc=$(html_escape "$_forigin")
        _fcount_esc=$(html_escape "$_fcount")
        filed_html="${filed_html}<span class=\"chip origin\">${_forigin_esc}: ${_fcount_esc}</span>"
    done
fi
[ -n "$filed_html" ] || filed_html='<span class="muted">(none recorded)</span>'

fb_total=0; fb_classes=0; fb_repeats=0; fb_rate_disp="-"
if ! printf '%s\n' "$text_out" | grep -q '^repeat-feedback: no records'; then
    _line=$(printf '%s\n' "$text_out" | grep 'total feedback records:' | head -1)
    if [ -n "$_line" ]; then
        fb_total=$(printf '%s\n' "$_line" | sed -n 's/.*total feedback records: \([0-9][0-9]*\).*/\1/p')
        fb_classes=$(printf '%s\n' "$_line" | sed -n 's/.*distinct classes: \([0-9][0-9]*\).*/\1/p')
        fb_repeats=$(printf '%s\n' "$_line" | sed -n 's/.*repeats: \([0-9][0-9]*\).*/\1/p')
        fb_rate_disp=$(printf '%s\n' "$_line" | sed -n 's/.*repeat rate: \([0-9.]*%\).*/\1/p')
    fi
fi
[ -n "$fb_total" ] || fb_total=0
[ -n "$fb_classes" ] || fb_classes=0
[ -n "$fb_repeats" ] || fb_repeats=0
[ -n "$fb_rate_disp" ] || fb_rate_disp="-"

pricing_configured=0
total_tokens=0
total_cost="-"
model_cost_html=""
if printf '%s\n' "$text_out" | grep -q 'tokens-only report'; then
    total_tokens=$(printf '%s\n' "$text_out" | sed -n 's/^cost: \([0-9][0-9]*\) tokens total.*/\1/p' | head -1)
    [ -n "$total_tokens" ] || total_tokens=0
else
    pricing_configured=1
    total_cost=$(printf '%s\n' "$text_out" | sed -n 's/^  total: \$\([0-9.]*\).*/\1/p' | head -1)
    [ -n "$total_cost" ] || total_cost="0.00"
    _model_lines=$(printf '%s\n' "$text_out" \
        | sed -n '/^cost (tokens x vsm.pricing/,/^  total:/p' \
        | sed -n 's/^  \(.*\): \([0-9][0-9]*\) tokens -> \(.*\)$/\1|\2|\3/p')
    if [ -n "$_model_lines" ]; then
        while IFS='|' read -r _mname _mtok _mamt; do
            [ -n "$_mname" ] || continue
            _mname_esc=$(html_escape "$_mname")
            _mamt_esc=$(html_escape "$_mamt")
            model_cost_html="${model_cost_html}<tr><td>${_mname_esc}</td><td>${_mtok}</td><td>${_mamt_esc}</td></tr>"
        done <<MODEL_EOF
$_model_lines
MODEL_EOF
    fi
fi

# ---------------------------------------------------------------------------
# Per-card rows (--csv) + this script's own derived metrics: cycle time,
# rework rate, phase-residence-bar percentages. One inline BSD-portable awk
# pass (mirrors vsm-report.awk's own isort/pctl -- see header for why this
# is a deliberate, independent copy, not a call into the owned-by-another-
# lane file). ROW lines stream per input row; STATS is the END-block
# summary, always last.
# ---------------------------------------------------------------------------

data_rows=$(printf '%s\n' "$csv_out" | tail -n +2)

n_total=0; rework_cards=0; cycle_n=0; cycle_p50_s=0; cycle_p90_s=0
row_lines=""
if [ -n "$data_rows" ]; then
    csv_processed=$(printf '%s\n' "$data_rows" | awk -F, '
        function isort(arr, n,   i, j, t) {
            for (i = 2; i <= n; i++) {
                t = arr[i]; j = i - 1
                while (j >= 1 && arr[j] > t) { arr[j + 1] = arr[j]; j-- }
                arr[j + 1] = t
            }
        }
        function pctl(arr, n, p,   idx) {
            if (n == 0) return 0
            idx = int((p * (n - 1)) / 100 + 0.5) + 1
            if (idx > n) idx = n
            return arr[idx]
        }
        NF < 9 || $0 == "" { next }
        {
            card = $1; lead = $2 + 0; impl = $3 + 0; rev = $4 + 0; mq = $5 + 0
            rr = $6 + 0; esc = $7 + 0; prn = $8; tok = $9 + 0
            n_total++
            if (rr > 0) rework_cards++
            cyc = impl + rev + mq
            total = (lead > 0) ? lead : cyc
            pullplan = (lead > 0) ? lead - cyc : 0
            if (pullplan < 0) pullplan = 0
            if (lead > 0) { n_cyc++; cycles[n_cyc] = cyc }
            if (total > 0) {
                pp = int(pullplan * 100 / total + 0.5)
                pi = int(impl * 100 / total + 0.5)
                pv = int(rev * 100 / total + 0.5)
                pm = int(mq * 100 / total + 0.5)
            } else { pp = 0; pi = 0; pv = 0; pm = 0 }
            printf "ROW|%s|%d|%d|%d|%d|%d|%d|%d|%s|%d|%d|%d|%d|%d|%d\n", \
                card, lead, pullplan, impl, rev, mq, rr, esc, prn, tok, cyc, pp, pi, pv, pm
        }
        END {
            isort(cycles, n_cyc)
            printf "STATS|%d|%d|%d|%d|%d\n", n_total, rework_cards, n_cyc, pctl(cycles, n_cyc, 50), pctl(cycles, n_cyc, 90)
        }
    ')
    if [ -n "$csv_processed" ]; then
        _stats_line=$(printf '%s\n' "$csv_processed" | grep '^STATS|')
        row_lines=$(printf '%s\n' "$csv_processed" | grep '^ROW|' | sort -t'|' -k2,2)
        if [ -n "$_stats_line" ]; then
            IFS='|' read -r _tag n_total rework_cards cycle_n cycle_p50_s cycle_p90_s << STATS_EOF
$_stats_line
STATS_EOF
        fi
    fi
fi

# REWORK RATE: cards with rework_rounds > 0 as a percentage of every card carrying ANY telemetry this window (the --csv row count), not just
# completed cards: a card mid-flight that already needed rework is exactly the signal this tile surfaces.
rework_rate=$(awk -v a="$rework_cards" -v b="$n_total" 'BEGIN { printf "%.1f", (b > 0 ? a * 100 / b : 0) }')

cycle_median_disp="-"; cycle_p90_disp="-"
if [ "$cycle_n" -gt 0 ]; then
    cycle_median_disp=$(fmt_dur "$cycle_p50_s")
    cycle_p90_disp=$(fmt_dur "$cycle_p90_s")
fi

# --- Build the per-card table body ------------------------------------------
# PHASE-RESIDENCE BAR: --csv exposes residence for implement/review_start/merge_queued only, not "pull" or "plan_start" individually, and this
# script must not add a column. The leftmost segment is therefore one derived "pull+plan" bucket = lead_s - (implement_s+review_s+merge_queued_s),
# clamped at 0, labelled as such in its tooltip and legend; never presented as a real "pull" or "plan" number.
# CURRENT PHASE: neither --csv nor the text report exposes a card's LATEST phase; only completed-vs-not is derivable (lead_s > 0), so the
# table shows a Completed/In-Progress status, not a phase name.

rows_html=""
if [ -n "$row_lines" ]; then
    while IFS='|' read -r _tag card lead_s pullplan_s impl_s rev_s mq_s rework_rounds escalated prn tokens cycle_s pct_pull pct_impl pct_review pct_merge; do
        [ "$_tag" = "ROW" ] || continue
        card_esc=$(html_escape "$card")
        prn_disp="-"
        [ -n "$prn" ] && prn_disp=$(html_escape "$prn")

        status="In Progress"; status_class="status-inprogress"
        lead_disp="-"; cycle_disp="-"
        if [ "$lead_s" -gt 0 ]; then
            status="Completed"; status_class="status-done"
            lead_disp=$(fmt_dur "$lead_s")
            cycle_disp=$(fmt_dur "$cycle_s")
        fi

        esc_badge=""
        [ "$escalated" = "1" ] && esc_badge='<span class="badge escalated" title="Escalated">ESC</span>'

        total_known=$((impl_s + rev_s + mq_s + pullplan_s))
        if [ "$total_known" -eq 0 ]; then
            bar_html='<span class="bar-empty">not started</span>'
        else
            bar_html='<div class="bar">'
            [ "$pct_pull" -gt 0 ] && bar_html="${bar_html}<span class=\"seg seg-pull\" style=\"width:${pct_pull}%\" title=\"pull+plan: $(fmt_dur "$pullplan_s")\"></span>"
            [ "$pct_impl" -gt 0 ] && bar_html="${bar_html}<span class=\"seg seg-impl\" style=\"width:${pct_impl}%\" title=\"implement: $(fmt_dur "$impl_s")\"></span>"
            [ "$pct_review" -gt 0 ] && bar_html="${bar_html}<span class=\"seg seg-review\" style=\"width:${pct_review}%\" title=\"review: $(fmt_dur "$rev_s")\"></span>"
            [ "$pct_merge" -gt 0 ] && bar_html="${bar_html}<span class=\"seg seg-merge\" style=\"width:${pct_merge}%\" title=\"merge queue: $(fmt_dur "$mq_s")\"></span>"
            bar_html="${bar_html}</div>"
        fi

        rows_html="${rows_html}<tr data-card=\"${card_esc}\">"
        rows_html="${rows_html}<td class=\"col-card\"><code>${card_esc}</code> ${esc_badge}</td>"
        rows_html="${rows_html}<td class=\"col-bar\">${bar_html}</td>"
        rounds_disp="$rework_rounds"
        [ "$rework_rounds" -eq 0 ] && [ "$impl_s" -eq 0 ] && [ "$rev_s" -eq 0 ] && rounds_disp="-"
        rows_html="${rows_html}<td class=\"col-num\">${rounds_disp}</td>"
        rows_html="${rows_html}<td class=\"col-status ${status_class}\">${status}</td>"
        rows_html="${rows_html}<td class=\"col-num\">${prn_disp}</td>"
        rows_html="${rows_html}<td class=\"col-num\">${tokens}</td>"
        rows_html="${rows_html}<td class=\"col-num\">${lead_disp}</td>"
        rows_html="${rows_html}<td class=\"col-num\">${cycle_disp}</td>"
        rows_html="${rows_html}</tr>"
    done << ROWS_EOF
$row_lines
ROWS_EOF
fi

# --- Swarm target vs actual --------------------------------------------------
# SWARM TARGETS: swarm-target.sh records one swarm_target mark per planned swarm (and swarm_actual marks for metric:<name> swarms);
# `vsm-report.sh --swarms` returns them from the merged durable stream, the latest target per swarm winning. ACTUAL is never estimated here:
#   cycle_hours   sum of the member cards' lead_s (pull->done, --csv) / 3600
#   tokens        sum of the member cards' --csv tokens
#   metric:<name> the latest swarm_actual mark for the swarm
# A swarm shows "pending" until every member card has completed (or, for a metric, until a swarm_actual exists): a partial sum would read as a
# win. Gap = actual - target (positive = over target).

swarm_rows_html=""
# --days windows which swarms show (by plan time), not what their members did: a member that
# finished before the window must still count, or a swarm planned inside it reads pending for
# good. So the member lookup reads the unwindowed rows.
member_rows="$data_rows"
if [ -n "$DAYS" ]; then
    member_rows=$("$VSM_REPORT_SH" --no-fetch --csv | tail -n +2)
fi
if [ -n "$DAYS" ]; then
    swarm_raw=$("$VSM_REPORT_SH" --no-fetch --days "$DAYS" --swarms)
else
    swarm_raw=$("$VSM_REPORT_SH" --no-fetch --swarms)
fi
swarm_latest=$(printf '%s\n' "$swarm_raw" | awk -F'\t' '
    $1 == "swarm_target" && $3 != "" {
        if (!($3 in order)) { order[$3] = ++n; names[n] = $3 }
        if (!($3 in t) || $2 > bts[$3] || ($2 == bts[$3] && $8 + 0 >= bseq[$3])) { t[$3] = $0; bts[$3] = $2; bseq[$3] = $8 + 0 }
    }
    $1 == "swarm_actual" && $3 != "" && $5 ~ /^[0-9]+(\.[0-9]+)?$/ { a[$3] = $5 }
    END { for (i = 1; i <= n; i++) printf "%s\t%s\n", t[names[i]], a[names[i]] }
')
if [ -n "$swarm_latest" ]; then
    _tab=$(printf '\t')
    # shellcheck disable=SC2034 # the read names every field of the record; sw_cards is not used here
    while IFS="$_tab" read -r _ev _ts sw_id sw_kind sw_target sw_cards sw_members _sw_seq sw_metric; do
        [ -n "$sw_id" ] || continue
        sw_done=0; sw_total=0; sw_sum=0; sw_actual=""
        _old_ifs="$IFS"; IFS=','
        set -f   # members come from the stream: never glob-expand them
        for _m in $sw_members; do
            sw_total=$((sw_total + 1))
            _col=2
            [ "$sw_kind" = "tokens" ] && _col=9
            _lead=$(printf '%s\n' "$member_rows" | awk -F, -v c="$_m" '$1 == c { print $2 + 0; exit }')
            [ -n "$_lead" ] || _lead=0
            if [ "$_lead" -gt 0 ]; then
                sw_done=$((sw_done + 1))
                _v=$(printf '%s\n' "$member_rows" | awk -F, -v c="$_m" -v k="$_col" '$1 == c { print $k + 0; exit }')
                sw_sum=$((sw_sum + ${_v:-0}))
            fi
        done
        set +f
        IFS="$_old_ifs"
        sw_div=1
        [ "$sw_kind" = "cycle_hours" ] && sw_div=3600
        if [ "$sw_kind" = "cycle_hours" ] || [ "$sw_kind" = "tokens" ]; then
            if [ "$sw_total" -gt 0 ] && [ "$sw_done" -eq "$sw_total" ]; then
                sw_actual=$(awk -v s="$sw_sum" -v d="$sw_div" 'BEGIN { printf "%.2f", s / d }')
            fi
        else
            sw_actual="$sw_metric"
        fi
        if [ -n "$sw_actual" ]; then
            sw_gap=$(awk -v a="$sw_actual" -v t="$sw_target" 'BEGIN { printf "%+.2f", a - t }')
            sw_actual=$(awk -v a="$sw_actual" 'BEGIN { printf "%.2f", a }')
            sw_actual_disp=$(html_escape "$sw_actual")
        else
            sw_gap="pending"; sw_actual_disp="pending"
        fi
        swarm_rows_html="${swarm_rows_html}<tr data-swarm=\"$(html_escape "$sw_id")\">"
        swarm_rows_html="${swarm_rows_html}<td class=\"col-card\"><code>$(html_escape "$sw_id")</code></td>"
        swarm_rows_html="${swarm_rows_html}<td>$(html_escape "$sw_kind")</td>"
        swarm_rows_html="${swarm_rows_html}<td class=\"col-num\">$(html_escape "$sw_target")</td>"
        swarm_rows_html="${swarm_rows_html}<td class=\"col-num\">${sw_actual_disp}</td>"
        swarm_rows_html="${swarm_rows_html}<td class=\"col-num\">$(html_escape "$sw_gap")</td>"
        swarm_rows_html="${swarm_rows_html}<td class=\"col-num\">${sw_done} / ${sw_total} done</td>"
        swarm_rows_html="${swarm_rows_html}</tr>
"
    done << SWARM_EOF
$swarm_latest
SWARM_EOF
fi

# --- Cost tile body ----------------------------------------------------------

if [ "$pricing_configured" -eq 1 ]; then
    cost_tile_body="<div class=\"kpi-value\">\$${total_cost}</div><table class=\"cost-table\"><thead><tr><th>Model</th><th>Tokens</th><th>Cost</th></tr></thead><tbody>${model_cost_html}</tbody></table>"
else
    cost_tile_body="<div class=\"kpi-value\">${total_tokens} tokens</div><div class=\"kpi-sub\">set <code>vsm.pricing</code> for dollars -- tokens-only</div>"
fi

window_note="all recorded history"
[ -n "$DAYS" ] && window_note="last ${DAYS} day(s)"
generated_at="$(date -u +'%Y-%m-%d %H:%M:%SZ' 2>/dev/null || echo '')"

# ---------------------------------------------------------------------------
# Assemble the page.
# ---------------------------------------------------------------------------

{
cat << 'HTMLHEAD'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Value-Stream Dashboard</title>
  <style>
    :root {
      --bg:       #0f1117;
      --surface:  #1a1d24;
      --surface2: #22262f;
      --border:   #2e3340;
      --text:     #e4e6ed;
      --muted:    #7b8191;
      --accent:   #4f8ef7;
      --green:    #22c55e;
      --amber:    #f59e0b;
      --grey:     #4b5563;
      --red:      #ef4444;
      --on-red:   #fff;
      --r:        6px;
    }
    /* Dark (above) stays the default -- kanban-board.sh's own palette, kept
       byte-for-byte so the two dashboards still read as one visual family.
       Light overrides ONLY the custom properties, chosen for readable
       contrast on a light ground (WCAG AA: >=4.5:1 for the text roles --
       text/muted/accent/green/amber against surface/surface2 -- and the
       bar-segment fills stay clearly distinct against the light track).
       Nothing else in the CSS below needs to change: every color already
       flows through one of these tokens. */
    @media (prefers-color-scheme: light) {
      :root {
        --bg:       #f5f6f8;
        --surface:  #ffffff;
        --surface2: #eef0f3;
        --border:   #d7dbe3;
        --text:     #12141a;
        --muted:    #55606e;
        --accent:   #1d4ed8;
        --green:    #166534;
        --amber:    #92400e;
        --grey:     #6b7280;
        --red:      #b91c1c;
      }
    }
    *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
      font-size: 13px;
      line-height: 1.45;
      min-height: 100vh;
    }
    #toolbar {
      position: sticky; top: 0; z-index: 100;
      display: flex; align-items: center; gap: 10px; flex-wrap: wrap;
      padding: 8px 14px;
      background: var(--surface);
      border-bottom: 1px solid var(--border);
    }
    #toolbar-title { font-weight: 700; font-size: 13px; color: var(--accent); white-space: nowrap; }
    #toolbar-sub { color: var(--muted); font-size: 11px; white-space: nowrap; }
    #search {
      margin-left: auto; min-width: 160px;
      padding: 5px 10px;
      background: var(--surface2); border: 1px solid var(--border);
      border-radius: var(--r); color: var(--text); font-size: 12px;
    }
    #search::placeholder { color: var(--muted); }
    #search:focus { outline: none; border-color: var(--accent); }
    #content { padding: 14px; }
    .kpi-grid {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(170px, 1fr));
      gap: 10px; margin-bottom: 16px;
    }
    .kpi-tile {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: var(--r);
      padding: 10px 12px;
      min-width: 0;
    }
    .kpi-wide { grid-column: span 2; }
    @media (max-width: 700px) { .kpi-wide { grid-column: span 1; } }
    .kpi-label {
      font-size: 10px; font-weight: 700; text-transform: uppercase;
      letter-spacing: .06em; color: var(--muted); margin-bottom: 4px;
    }
    .kpi-value { font-size: 20px; font-weight: 700; color: var(--text); }
    .kpi-sub { font-size: 11px; color: var(--muted); margin-top: 2px; }
    .kpi-sub code {
      background: var(--surface2); border-radius: 3px; padding: 0 4px;
      font-family: ui-monospace, "SF Mono", Menlo, Consolas, monospace;
    }
    .kpi-chips { display: flex; flex-wrap: wrap; gap: 5px; margin-top: 2px; }
    .chip.origin {
      font-size: 11px; background: var(--surface2); color: var(--text);
      border: 1px solid var(--border); border-radius: 4px; padding: 2px 7px;
    }
    .muted { color: var(--muted); }
    .cost-table { width: 100%; border-collapse: collapse; margin-top: 6px; font-size: 11px; }
    .cost-table th, .cost-table td { text-align: left; padding: 3px 6px; border-bottom: 1px solid var(--border); }
    .cost-table th { color: var(--muted); font-weight: 600; text-transform: uppercase; font-size: 10px; }
    table.cards {
      width: 100%; border-collapse: collapse;
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--r);
      overflow: hidden;
    }
    table.cards th, table.cards td {
      padding: 7px 10px; border-bottom: 1px solid var(--border);
      font-size: 12px; text-align: left; vertical-align: middle;
    }
    table.cards th {
      background: var(--surface2); color: var(--muted);
      font-size: 10px; font-weight: 700; text-transform: uppercase; letter-spacing: .05em;
    }
    table.cards tr:last-child td { border-bottom: none; }
    table.cards tr[hidden] { display: none; }
    .col-num { text-align: right; white-space: nowrap; font-variant-numeric: tabular-nums; }
    .col-card code {
      font-family: ui-monospace, "SF Mono", Menlo, Consolas, monospace;
      font-size: 11px; font-weight: 700; color: var(--accent);
    }
    .col-status { white-space: nowrap; font-size: 11px; }
    .status-done { color: var(--green); }
    .status-inprogress { color: var(--amber); }
    .badge.escalated {
      display: inline-block; margin-left: 4px;
      background: var(--red); color: var(--on-red); font-size: 9px; font-weight: 700;
      padding: 1px 5px; border-radius: 3px; vertical-align: middle;
    }
    .bar {
      display: flex; width: 140px; height: 10px;
      border-radius: 3px; overflow: hidden; background: var(--surface2);
    }
    .bar-empty { color: var(--muted); font-size: 11px; }
    .seg { height: 100%; display: inline-block; }
    .seg-pull   { background: var(--grey); }
    .seg-impl   { background: var(--accent); }
    .seg-review { background: var(--amber); }
    .seg-merge  { background: var(--green); }
    #legend { display: flex; gap: 14px; flex-wrap: wrap; margin: 8px 0 12px; font-size: 11px; color: var(--muted); }
    #legend span { display: inline-flex; align-items: center; gap: 5px; }
    #legend i { width: 9px; height: 9px; border-radius: 2px; display: inline-block; }
    #table-wrap { overflow-x: auto; }
    h2.section-title {
      font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: .06em;
      color: var(--muted); margin: 4px 0 8px;
    }
  </style>
</head>
<body>
HTMLHEAD

printf '  <div id="toolbar">\n'
printf '    <span id="toolbar-title">Value-Stream Dashboard</span>\n'
printf '    <span id="toolbar-sub">window: %s' "$(html_escape "$window_note")"
if [ -n "$generated_at" ]; then
    printf ' -- generated %s' "$(html_escape "$generated_at")"
fi
printf '</span>\n'
printf '    <input id="search" type="search" placeholder="Filter cards...">\n'
printf '  </div>\n'
printf '  <div id="content">\n'

printf '    <div class="kpi-grid">\n'
printf '      <div class="kpi-tile"><div class="kpi-label">Cards</div><div class="kpi-value">%d</div><div class="kpi-sub">%d completed</div></div>\n' \
    "$cards_seen" "$completed"
printf '      <div class="kpi-tile"><div class="kpi-label">Lead Time</div><div class="kpi-value">%s</div><div class="kpi-sub">p90 %s</div></div>\n' \
    "$lead_median" "$lead_p90"
printf '      <div class="kpi-tile"><div class="kpi-label">Cycle Time</div><div class="kpi-value">%s</div><div class="kpi-sub">p90 %s</div></div>\n' \
    "$cycle_median_disp" "$cycle_p90_disp"
printf '      <div class="kpi-tile"><div class="kpi-label">Rework Rate</div><div class="kpi-value">%s%%</div><div class="kpi-sub">%d / %d cards</div></div>\n' \
    "$rework_rate" "$rework_cards" "$n_total"
printf '      <div class="kpi-tile"><div class="kpi-label">Repeat-Feedback Rate</div><div class="kpi-value">%s</div><div class="kpi-sub">%d / %d records</div></div>\n' \
    "$fb_rate_disp" "$fb_repeats" "$fb_total"
printf '      <div class="kpi-tile"><div class="kpi-label">Test Pass Rate</div><div class="kpi-value">%s</div><div class="kpi-sub">%d runs</div></div>\n' \
    "$test_pass_disp" "$test_runs_n"
printf '      <div class="kpi-tile"><div class="kpi-label">Throttle Events</div><div class="kpi-value">%d</div><div class="kpi-sub">%d wait_on_user</div></div>\n' \
    "$throttle_events" "$wait_events"
printf '      <div class="kpi-tile kpi-wide"><div class="kpi-label">Cards Filed by Origin</div><div class="kpi-chips">%s</div></div>\n' \
    "$filed_html"
printf '      <div class="kpi-tile kpi-wide"><div class="kpi-label">Cost</div>%s</div>\n' \
    "$cost_tile_body"
printf '    </div>\n'

if [ -n "$swarm_rows_html" ]; then
    printf '    <h2 class="section-title">Swarm Target vs Actual</h2>\n'
    printf '    <table class="cards swarms">\n'
    printf '      <thead><tr><th>Swarm</th><th>Kind</th><th>Target</th><th>Actual</th><th>Gap (actual - target)</th><th>Cards</th></tr></thead>\n'
    printf '      <tbody>\n%s\n      </tbody>\n    </table>\n' "$swarm_rows_html"
fi

printf '    <h2 class="section-title">Per-Card Phase Residence</h2>\n'
printf '    <div id="legend">\n'
printf '      <span><i style="background:var(--grey)"></i>pull+plan</span>\n'
printf '      <span><i style="background:var(--accent)"></i>implement</span>\n'
printf '      <span><i style="background:var(--amber)"></i>review</span>\n'
printf '      <span><i style="background:var(--green)"></i>merge queue</span>\n'
printf '    </div>\n'
printf '    <div id="table-wrap">\n'
printf '    <table class="cards">\n'
printf '      <thead><tr><th>Card</th><th>Phase Residence</th><th>Rounds</th><th>Status</th><th>PR</th><th>Tokens</th><th>Lead</th><th>Cycle</th></tr></thead>\n'
printf '      <tbody>\n'
printf '%s\n' "$rows_html"
printf '      </tbody>\n'
printf '    </table>\n'
printf '    </div>\n'
printf '  </div>\n'

cat << 'HTMLFOOT'
  <script>
    (function () {
      var search = document.getElementById('search');
      if (!search) { return; }
      search.addEventListener('input', function () {
        var q = search.value.toLowerCase();
        document.querySelectorAll('table.cards:not(.swarms) tbody tr').forEach(function (row) {
          var id = (row.getAttribute('data-card') || '').toLowerCase();
          if (!q || id.indexOf(q) >= 0) { row.removeAttribute('hidden'); }
          else { row.setAttribute('hidden', ''); }
        });
      });
    })();
  </script>
</body>
</html>
HTMLFOOT
} > "$TMPFILE"

mv "$TMPFILE" "$OUTPUT"
printf '%s\n' "$OUTPUT"
exit 0
