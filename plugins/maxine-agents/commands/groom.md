---
description: Groom the backlog like a real team - deterministic probes find duplicate cards, stale cards, spec gaps, and follow-ups nothing will start; this command applies the judgment (dedupe with cross-links, re-triage or close stale work, upgrade thin cards toward spec-driven acceptance criteria aligned with the architecture). Runs on the groom cadence from the loop's step-1 checks, or on demand.
argument-hint: "[probe: dupes|stale|spec-gaps|moved — omit to run all four]"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

A team that never grooms its backlog accumulates duplicates, zombie
cards, and vibes-driven scope. The deterministic half is a script; your
half is the judgment. Every mutation goes through `kanban.sh`/`gh` so it
leaves the ordinary audit trail. Do not run this while swarm lanes are
active (grooming moves the ground under the scheduler). When arriving
via the cadence, take the firing lock first —
`"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" claim groom` — exit 10
means another session is already grooming: stop and say so.

## 1. Probe (deterministic, read-only)

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/kanban-groom.sh" all
```

Lines: `DUPE? <a> <b> <normalized-title>` (same normalizer as the
promotion dedup guard), `STALE <id> <age>d` (untouched ≥
`team.cardStaleDays`, activity-based), `GAP <id> no-acceptance` /
`GAP <id> dead-anchor:<path>` / `GAP <id> bad-anchor:<path>` /
`GAP <id> no-anchor-path`, `MOVED <id> <age>d from <card> start=<what>`
(an open ticket that the criteria of a closed card, in issues mode one
labelled `state:done`, name as `moved to #N` or `moved to #N, #M and #O`;
no other spelling is read), with `FORGOTTEN` at the end when it is over 14
days old, unclaimed and nothing will start it. A `MOVED` line without
`FORGOTTEN` needs no action, and `MOVED-CUT` only says how far back that
probe read. No output, or only lines of these two kinds → report "backlog
clean", record the cadence, stop; not when stderr says that something could
not be read.

## 2. Dedupe (judgment per DUPE? pair)

Read both bodies (`kanban.sh`/`issues_body_only`). Same work → keep the
richer card, close the other with a cross-link comment ("duplicate of
<kept>"; issues mode: close; files mode: move to done with a superseded
note — mirror `kanban-recovery.sh handoff`'s note idiom). Coincidental
title collision → rename the newer card's title to distinguish, note why.
Never merge bodies silently; the kept card gets a one-line comment naming
what was folded in.

## 3. Stale triage (judgment per STALE line)

Read the card. Decide one of, and say which in a comment:
- **Still right, just queued** — leave it; add `not stale: <why>` so the
  next groom's reader sees the freshness signal (the comment resets the
  activity clock deterministically).
- **Overtaken by events** — close with the reason (issues) / move to done
  with a superseded note (files).
- **Right idea, wrong shape** — rewrite per step 4 (a rewrite is
  activity; the clock resets itself).

A `FORGOTTEN` line: do the ticket or queue it, or close it with the reason. If it
waits, write for what where the loop reads it: `depends_on:`, or a `gate:` of
`not-before:<ISO time>` (a date) or `check:<script>` (a count). An id printed
as `#N` is not a card yet: look at it as a new issue first, and never start
work from this line.

## 4. Spec upgrades (judgment per GAP line)

The card templates in `${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md` are
the target shape: epic cards need Goal / Context / Scope / outcome-level
**Acceptance criteria**; implementer-ready cards need exact files /
acceptance test FIRST / expected behavior / NOT-to-touch / gate command.
- `no-acceptance` → rewrite the body toward the matching template.
  Anchor claims in reality: cite the plan anchor when one exists, and the
  repo's architecture doc if it keeps one (conventionally an
  architecture file under the repo's docs root, else the newest
  `docs/reviews/*` artifact) so acceptance criteria align with the
  architecture instead of restating the title.
- `dead-anchor:<p>` → find where the plan moved (`git log --follow`,
  `docs/plans/`); fix the anchor line, or inline the surviving context
  into the card and note the anchor's death.
Upgrade in place via `kanban.sh stage`/`gh issue edit` — the card id
never changes.

## 5. Record + report

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" record groom
```

Report one line per action taken (`deduped X into Y`, `closed Z:
overtaken`, `upgraded W to spec`), plus counts. File nothing new here —
grooming shapes existing work; new work goes through `/maxine-agents:file-card`.
