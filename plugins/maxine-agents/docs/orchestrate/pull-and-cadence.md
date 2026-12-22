# Orchestrate step 1 — pull, rank, and the cadence checks

Reference for step 1 of `${CLAUDE_PLUGIN_ROOT}/commands/orchestrate.md`. The command body carries the
doctrine (rank and pull, never ask; the one-way-door exception; stop before anything destructive); this
doc carries the procedure and the reasons behind it. Read it when you are at step 1 and want the detail.

## Pulling and claims

```bash
echo "${CLAUDE_AGENT_CAPS:-<unset>}"                        # your capability labels (see ${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md)
"${CLAUDE_PLUGIN_ROOT}/scripts/claim-card.sh" ready          # ready cards, rarest-capability-first
"${CLAUDE_PLUGIN_ROOT}/scripts/claim-card.sh" claim <ID>     # you hold the claim; subagents never push
```

A failed claim means another session has the card: drop it and pick the next one. The parent session
holds every claim for the whole iteration and releases it only after the merge (step 6, through
`ship-finish.sh`), so a subagent never pushes and never owns board state.

## Ranking is the orchestrator's call

You are the top tier; prioritizing the next card is exactly the decision you are there to make. Ending a
turn by asking the user which card to pull, presenting a ranking as a multiple choice, or offering
"X or Y" hands back a decision that is yours — and under pull mode the bar for interrupting the owner is
higher, not lower.

- Rank with `claim-card.sh ready` (rarest-capability-first) and pull the top card you can execute.
- Skip a card you cannot take (`gate:manual`, a capability you lack, already done) with a one-line note
  rather than a question.
- Priority order: value-stream-friction debt (flaky tests, gate friction, framework gaps, docs rot) →
  close in-flight features to a thin shippable slice → new features.
- Escalate to the owner (the `.iteration-blocked` sentinel, or a direct question) only for a genuine
  one-way door, owner-only input (a real-VM repro, a credential, their checkout), or a truly empty
  executable queue. "Which large card is highest-value," an obvious product-quality fix, or an
  unquantified "context bloat" are your calls.
- Stop before anything destructive. The full text is the **Keep going** rule in this repo's CLAUDE.md;
  the list in the command body is its fallback for a CLAUDE.md that predates the rule.
- A small, safe, reversible change that a card's own intent requires (a read-only test seam that makes
  untested wiring testable, for instance) is a proceed, not an escalation.

## Epic switches and context hygiene

A new epic is never a reason to stop. Pull the next ready card whether or not its `epic:` differs from
what this session already worked. Context hygiene is structural, not manual: the implementer runs in a
fresh subagent context (its transcript never enters yours), and the harness auto-compacts a long session
on its own — neither needs a manual compact, and "context bloat" is not a reason to end a run.

## Cadence checks

Run these at the top of step 1 (or on a session start):

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/reflect-due.sh" check
"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" all
"${CLAUDE_PLUGIN_ROOT}/scripts/doc-staleness.sh" check --quiet
"${CLAUDE_PLUGIN_ROOT}/scripts/access-apply.sh"
```

A due cadence is loop work, not optional: treat it like a ready card that outranks feature pulls.

A `due:` line runs the skill. A `nudge:` line (the cadence's `cadence.<name>.mode` is `nudge`) is reported in the run summary and not run; a cadence in mode `off` prints nothing.

- `reflect-due check` exit 0 (due) means run `/maxine-agents:reflect` before pulling the next card, then
  `"${CLAUDE_PLUGIN_ROOT}/scripts/reflect-due.sh" record` to reset the clock. `/maxine-agents:reflect` mines
  the review-catch log and the telemetry and ships or cards the top structural fix — the mechanism by
  which the loop proposes its own next improvement instead of waiting for a human to spot the pattern.
- `cadence-due all` prints one `due: <name>` line per due team cadence (AI-team T-phases; every threshold
  is a `cadence.*` knob, `0` disables; markers are durable refs, so the cadence state survives any VM).
  For each due name, first take the firing lock — `"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" claim
  <name>` — exit 0 means this session owns the firing: run the named command, then
  `cadence-due.sh record <name>`; exit 10 means another session is already running it — skip it this
  pass, no work lost. (Check → work → record is minutes wide; the claim is what stops two orchestrators in
  the same due window from both firing.) The names: `groom` → `/maxine-agents:groom` (dedupe, stale triage,
  spec upgrades); `archReview` → `/maxine-agents:arch-review` (the every-N-merges / N-lines adversarial
  architecture pass); `harvest` → `/maxine-agents:harvest-feedback` (PR review comments → durable lessons).
- `drift` runs no command. Claim it, do what the lines that `claim` prints ask for, then record it (exit 3: not
  known now, so there is nothing to do or to record this pass):
  - **pile**: take the finished fix cards through the last test run and the merge, oldest first, before you
    start a new card. Record a long run before `cadence.lockStaleMinutes` is over, so that no second session takes
    the alarm.
  - **family**: file one card for the whole family, with the open members, the thing they share and a search
    that finds more, and do it next. Members that nobody has started wait for it.
  - A card for a fault that harms a user now is never held, in either case.
  - A line that starts with `drift:` (not known, nothing to count) is neither an alarm nor an all-clear: put it
    in the run summary.
- `access-apply` keeps the repository interaction limit that `access.interactionLimit` names, renewing it
  before GitHub's six-month expiry (LOOP118). It prints one line and always exits 0; with the default `off`
  it makes no gh call. Nothing to act on: a WARNING line (a token without the owner's administration
  permission) is reported, never a stop.
- `doc-staleness --quiet` naming stale docs means file their regen cards now, at zero model cost:
  `"${CLAUDE_PLUGIN_ROOT}/scripts/doc-regen-brief.sh" <stale-doc> --file-card` per doc — the
  `DOCS-regen-*` cards then enter the ordinary ready queue (they route to haiku).

## Repo-level cadence runners

A consumer repo may name its own cadence runner for this step in its CLAUDE.md (a repo that runs this plugin on itself runs `scripts/repo-cadence.sh run` next to `cadence-due.sh all`: it fires the weekly claim
reap and the live talent-scout probe when their `cadence.*` knobs say due, claims and records through
`cadence-due.sh`, and never fails the session). Run whatever the repo's CLAUDE.md names here, the same way
you run the plugin's own cadences: it is loop work that replaced a disabled scheduled job.
