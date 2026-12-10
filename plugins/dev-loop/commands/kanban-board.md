---
description: Generate and open the read-only HTML kanban board.
---

Run the kanban board generator and open the result:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/kanban-board.sh" && { open kanban-board.html 2>/dev/null || xdg-open kanban-board.html 2>/dev/null || echo "Board written to kanban-board.html — open it in a browser."; }
```

Generates a fully self-contained, read-only `kanban-board.html` at the repo
root — four columns (Backlog, In Progress, Review, Done), each with a live
card count; per card: `id`, title, epic badge, `model` badge, `requires`
chips, `gate` chip (when set), and — for backlog cards — a claim dot and a
ready/blocked dot. Top bar: text search, epic filter, state filter, and a
"Ready only" toggle. No network access is needed once the file is
generated — it works via `file://` in any browser.

**Options** (pass through to the script):
- `--source=issues|files` — which backend to render from. Resolved the same
  way every other kanban wrapper resolves it: explicit flag >
  `KANBAN_SOURCE` env > `devloop_config kanban.source` > `issues` (the
  built-in default), with a gh-absent auto-degrade to `files` and a stderr
  notice.
- `--no-ready-check` — skip the per-card claim/ready computation for faster
  offline generation (backlog status dots are omitted). In `--source=files`
  this is the fully offline path; in `--source=issues` the board's own `gh`
  fetch (its data source) still happens — this flag only skips the *extra*
  ready-check calls on top of that.
- `--kanban-dir <dir>` — point at a custom `kanban/` tree (files mode only;
  meaningful mostly for testing).
- `--output <path>` — write the HTML somewhere other than
  `kanban-board.html`.

The generated file is typically gitignored — run it fresh whenever you want
a current snapshot. Self-test: `tests/check-kanban-board.sh`.
