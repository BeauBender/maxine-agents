# Parallel lanes: the worktree spawn shape and the subagent preamble

Read by `/maxine-agents:orchestrate` when it spawns implementers in isolated worktrees. The ship half (push, PR, merge) is in `ship.md`.

## Phase 0 — Claim the batch

Before spawning ANY agent, set the branch guard. The caller already holds
every claim (orchestrate's step 1) and must not claim again: a second claim
of an id the session holds fails. Agents don't push and don't touch kanban
state either, so the parent drives every state move.

```bash
echo "main" > .claude/.expected-branch
```

Release each claim as its PR merges (`ship.md`); remove
`.claude/.expected-branch` when the batch is done.

## Phase 1 — Parallel work in worktrees

For each `<card>` argument, spawn one Subagent via the Agent tool with
**`isolation: "worktree"`** (MANDATORY — omitting it makes implementers
race in the shared checkout). Each Subagent runs steps 1–6 of
`/maxine-agents:ship-card` ONLY (skip step 1's claim — the parent already holds
it).

**Build every subagent prompt as preamble first, tail last** (LOOP102), so the prompt cache hits on the
preamble. The preamble is `${CLAUDE_PLUGIN_ROOT}/docs/implementer-preamble.md`, pasted byte-identical and
first: main-is-moving, locate-by-symbol, the worktree-isolation check, the early `WIP: scaffolding` commit,
explicit-path commits, no push, no kanban or claim mutation, the foreground gate, the `${VAR:?}` scratch
guards, the harness-noise note and the return format. Everything that varies per spawn goes after it, in
a per-card tail: the card id and body, the paste of `git log -5 --oneline` taken at spawn time (so each
agent anchors on the same main you will merge onto), the `BUDGET: <B_TOKENS>` line, the worktree path, the
resolved path of `${CLAUDE_PLUGIN_ROOT}/scripts/swarm-lane.sh` (phases `tdd-red`, `tdd-green`, `gate`: the
one lane-journal write an implementer may make, LOOP92), the gate command with `gate.fastChecks`, the commit trailer, the
watchdog line (`Commit a WIP: scaffolding within your first <swarm.watchdogFirstMinutes, default 10> minutes and
then commit incrementally: a watchdog measures it.`) and the budget sentence (`Stay within a budget of
~<B_TOKENS> tokens / ~<B_TOOLS> tool calls`). Write the tail to a scratch file and let the script assemble the prompt, so the order
cannot drift:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/spawn-brief.sh" implementer --tail-file "${T:?}/tail-<ID>.md"
```

Never put the `git log -5` paste (or anything else per-spawn) before the preamble: one differing byte
there and no two briefs share a cached prefix.

Steps per Subagent:

1. Read the card with `"${CLAUDE_PLUGIN_ROOT}/scripts/kanban.sh" show
   <ID>` (the parent already claimed it and moved it to in-progress in
   Phase 0 — the subagent does not touch kanban state at all).
2. `git checkout -b <card-id>-<slug>`.
3. Read referenced source. Write the failing test. Confirm it fails for
   the right reason.
4. Apply the fix. Run the repo's gate command (`devloop_config gate.test`)
   until green.
5. (auto) Stamp tests-green via the PostToolUse hook.
6. Report the final gate-runner line and the list of files touched in your
   summary — this becomes the PR body's `## Test plan`/`## Files touched`
   sections at ship time. Do not write to the card/Issue at all.

Subagents must **NOT** push, open a PR, merge, or run any
`kanban.sh`/`claim-card.sh` mutation. `kanban.sh move`/`stage` in issues
mode are LIVE `gh` mutations against the shared Issue tracker — if a
subagent ran one, it would take effect immediately regardless of whether
its branch ever merges. That is exactly the kind of shared-state mutation
subagents are barred from; state moves stay parent-side (Phase 0 and `ship.md`).
They report back: branch name, final commit SHA, whether tests passed, the
gate-runner line, and files touched.

Wait for **all** subagents to complete before continuing. If any subagent
reports failure, do not abort the others — collect results and decide
per-branch at ship time.
