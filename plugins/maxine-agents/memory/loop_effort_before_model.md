---
name: loop_effort_before_model
description: "When a lane stalls or reworks, raise the SAME model's effort before raising the model tier; route small models to lookups (find files, run tests, read logs), never to writing code. A misread by a small model sends the main model on a detour it pays for."
metadata:
  tier: plugin
---

Effort is the first escalation rung, the model tier the second. A higher effort level buys more
verification, edge-case testing and independent judgement on the same model; a bigger model buys a
different approach. Most rework is a missed case, not a wrong approach, so the cheaper rung usually
clears it.

**Why this matters:** claude.dev (Sep 25, 2026, "What a task costs on Opus 5.5") puts it as "raise
effort before you change models": high effort adds roughly 20K thinking tokens to a task, which
costs about what one ten-turn retry loop costs, so high pays for itself whenever it saves a single
retry. The same post warns against routing code-writing to a small model: "move down to Sonnet or
Haiku for lookups, not for writing code; for a mechanical edit across many files keep the main
model and set effort to low." A small model that misreads a search result sends the main model
after the wrong file, and the main model pays for the detour. The companion post on effort
("Using Claude Code: Spending your effort") shows the same curve on Terminal-Bench 3.0: more effort
removes "missed a case" failures, not "made the wrong call" failures.

**How to apply:**
- Rework round 1: re-brief the same model one effort level up. Round 2: the next model tier. Record
  the rung taken (LOOP94).
- Spawn the implementer at the routed tier: low effort for trivial cards, the standard tier at
  medium for well-scoped cards with a way to check the result, the top tier at high for judgement
  work; keep haiku-class models for lookups inside briefs (LOOP93, LOOP95).
- Fix effort per agent at spawn; never toggle it inside a running agent, since a top-level effort
  change between requests invalidates the prompt cache on the API.
- Before raising effort, check that the lane has a way to check its own work: a test run costs one
  turn, more effort adds thinking to every turn.
