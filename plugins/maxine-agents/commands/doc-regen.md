---
description: Regenerate stale docs with a haiku-tier implementer, validated deterministically. Runs the doc-staleness detector, builds a deterministic regeneration brief per stale doc (heading skeleton + watched-path drift commits + hard doc-lint constraints), spawns a cheap implementer to rewrite, then judges the result with doc-lint in gate mode — model tokens are spent only here, explicitly, never from hooks.
argument-hint: "[repo-relative doc path — omit to sweep every stale doc]"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

Model-regenerated docs are an explicit, budgeted act (owner decision):
hooks only FLAG staleness deterministically; this command is the one
place tokens are spent fixing it. Validation is deterministic before and
after — the model writes, `doc-lint` judges.

## 1. Find the work

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/doc-staleness.sh" check
```

With an argument, restrict to that doc. No stale docs → report "docs
current" and stop.

## 2. Brief per stale doc (deterministic)

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/doc-regen-brief.sh" <doc-relpath>
```

The brief IS the implementer card body: current heading skeleton, the
exact drift commits the doc slept through, watch list, and the
acceptance criteria (skeleton preserved, `docs.maxLines` respected,
gate-mode doc-lint green on the file, watches directive kept verbatim).
Do not restate or improvise scope beyond it.

## 3. Spawn the implementer

One `Agent` per doc, `model: haiku` (doc regeneration is the canonical
haiku-tier shape: mechanical rewriting against explicit inputs). The
prompt is the brief verbatim plus: "Edit ONLY `<doc>`. Read the watched
paths' current state before writing. Return a 3-line summary of what
changed." Doc edits in the shared checkout are fine — this is exactly
the doc/mechanical spawn class orchestrate's delegation boundary
names; no worktree isolation needed unless the repo enforces
`worktree.required`.

## 4. Validate deterministically, then land

```bash
MAXINE_AGENTS_DOCS_LINT=gate "${CLAUDE_PLUGIN_ROOT}/scripts/doc-lint.sh" --paths <doc>
git diff -- <doc>
```

- Gate red → one rework round with the findings pasted verbatim; still
  red → revert the file and file a FIX card instead (never ship rot to
  fix rot).
- Gate green → show the diff, commit path-scoped
  (`git commit -m "docs: regenerate <doc> (doc-regen)" -- <doc>`), and
  note that the doc's fresh commit resets its staleness clock.

## In the loop (auto-carding, no tokens)

The orchestrate/swarm step-1 cadence block does NOT run this command
directly — it files idempotent regen cards instead, so the work enters
the normal pull queue priced and visible:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/doc-regen-brief.sh" <stale-doc> --file-card
```

Card ids are `DOCS-regen-<slug>-<doc_sha8>` — the doc's last-commit sha
is part of the identity, so one staleness epoch never files twice, and a
regenerated doc mints a fresh card on its next drift.
