---
description: "Turn PR review feedback into durable lessons so no agent gets the same feedback twice. Runs the deterministic harvester over PRs merged since the last pass, then routes each NEW feedback class through the tier litmus - repo-specific memory, plugin-candidate card, or (best) a card proposing the deterministic guard that retires the class. Every REPEAT is treated as a failure signal: a lesson that did not stick becomes a FIX card. Runs on the harvest cadence or on demand."
argument-hint: "[optional --since ISO8601 override]"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

A team that re-receives the same review feedback is not learning.
Collection is deterministic (the script); distillation is judgment
(you); "never twice" is MEASURED (the repeat rate in `vsm-report.sh`),
not asserted. When arriving via the cadence, take the firing lock first
— `"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" claim harvest` — exit
10 means another session is already harvesting: stop and say so.

## 1. Harvest (deterministic)

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/harvest-review-comments.sh"
```

Appends `{ts, pr, author, path, line, comment, normal, repeat}` records
to `.claude/.review-feedback.jsonl` for every review comment/body on PRs
merged since the last harvest (window = the harvest cadence marker).
Zero new records → record the cadence, report "no feedback", stop.

## 2. Route each NEW class (judgment, tier litmus)

Group the new `repeat:false` records by `normal`. Skip pure bot noise
(lint bots restating a rule a linter already enforces) and pleasantries.
For each substantive class, apply the SAME portability litmus
`/maxine-agents:friction` uses, in this order of preference:

1. **Mechanizable — the best outcome.** If a deterministic guard could
   retire the class (a lint rule, a hook, a `tests/check-*.sh`), file a
   card proposing exactly that guard:
   `/maxine-agents:file-card` with `--origin harvest` — deterministic-over-
   guidance applied to feedback itself. ("didn't check for nil" → a
   lint/reviewer-agent rule, not a memory that hopes.)
2. **Loop-generic but not mechanizable** → a `--scope plugin-candidate`
   card (the promotion flow carries it to the plugin as a tier-b lesson).
3. **Repo-specific judgment** → a tier-a memory file
   (`.claude/memory/feedback_<slug>.md`, the reflect §5c format + one
   MEMORY.md index line) — agents recall it every session.

## 3. Repeats are failure signals

For each `repeat:true` record: the class was harvested before and came
back — the lesson didn't stick. File a FIX card (`--origin harvest`)
naming (a) the recurring feedback, (b) where the existing lesson/guard
lives, and (c) why it failed to prevent this (wrong tier? unenforced?
brief never surfaces it?). Escalate tier per step 2's ladder — a
repeated memory-tier lesson usually wants the mechanized tier.

## 4. Record + report

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" record harvest
```

Report: new classes by route (mechanized/candidate/memory), repeat count
+ cards filed, and the current repeat rate from
`"${CLAUDE_PLUGIN_ROOT}/scripts/vsm-report.sh"` if telemetry is present.
