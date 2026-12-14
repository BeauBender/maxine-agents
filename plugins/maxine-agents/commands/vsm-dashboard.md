---
description: Generate the self-contained HTML value-stream dashboard.
---

Run the value-stream dashboard generator and open the result:

```bash
out=$("${CLAUDE_PLUGIN_ROOT}/scripts/vsm-dashboard.sh") && { open "$out" 2>/dev/null || xdg-open "$out" 2>/dev/null || echo "Dashboard written to $out — open it in a browser."; }
```

Generates a fully self-contained, read-only `vsm-dashboard.html` under
`<git-common-dir>/maxine-agents/` (never the repo root, so no untracked file) —
the same one-command, zero-network HTML artifact
`kanban-board.sh` produces for the kanban plane, applied to the value
stream. It shells out to `vsm-report.sh` (never parses `.vsm.jsonl`
itself) for two views of the same durably-synced snapshot: `--csv` for
per-card rows, the text report for the global aggregates.

**KPI tiles**: cards seen/completed, lead time median/p90 (pull→done, read
verbatim off the text report), cycle time median/p90 (this dashboard's own
derived metric — see below), rework rate, repeat-feedback rate, test pass
rate, throttle events (API backpressure), cards filed by origin, and cost
— tokens by model with dollars once `vsm.pricing` is configured, a
tokens-only total and notice otherwise (identical contract to
`vsm-report.sh`).

**Per-card table**: a phase-residence bar (pull+plan → implement → review
→ merge queue), review-round count, an escalation flag, PR, tokens, lead
time, and cycle time. The bar's leftmost segment is a derived remainder
(lead time minus the other three) — `vsm-report.sh --csv` has no separate
pull/plan residence column, so pull and plan render as one bucket. A card
that hasn't reached `done` yet shows as "In Progress" with a dash for
lead/cycle, not a current-phase name (neither `--csv` nor the text report
exposes a card's latest phase).

**Options** (pass through to the script):
- `--output <path>` — write the HTML somewhere other than
  `<git-common-dir>/maxine-agents/vsm-dashboard.html`.
- `--days N` — restrict to the last N days (passed straight through to
  `vsm-report.sh --days`).

Zero or missing telemetry renders a clean empty-state page (still exit 0)
instead of an empty table. No network access is needed once the file is
generated — it works via `file://` in any browser. Self-test:
`tests/check-vsm-dashboard.sh`.
