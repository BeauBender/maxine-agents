---
name: progress
description: Show what is done, what is left and where the effort went on the kanban backlog (cards, epics, swarm runs), as text charts in the conversation. Use this whenever the owner asks for progress on the cards, "what is done and what is left", "summarize what you have completed", "where did the effort go", how long cards take, or how the backlog is burning down. Not for a test run, build or install progress. Read-only.
---

Run the renderer and paste its stdout verbatim in one fenced block:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/progress.sh"
```

Pass `--epic <slug>`, `--run` (the latest swarm target) or `--days N` to narrow the window, `--card <id>` for one
card with one bar per round, and `--no-fetch` to make no network call.

After the block add at most two sentences: the one thing the owner should look at, and, when the header says
"charts start at 5 done cards", that history is still thin. Do not restate the figures, do not rewrite the charts
as prose, and do not edit, claim or move any card.
