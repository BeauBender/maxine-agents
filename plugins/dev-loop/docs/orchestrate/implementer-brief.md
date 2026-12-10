# Orchestrate step 4 — the implementer brief, the watchdog, and isolation

Reference for step 4 of `${CLAUDE_PLUGIN_ROOT}/commands/orchestrate.md`: what goes into a spawn (the
static preamble first, then a per-card tail), how the watchdog gets armed, and the isolation check that follows.

## Before spawning: the branch-guard sentinel

Write the feature/expected branch to the batch branch-guard sentinel so `guard-commit-branch.sh` can
catch any implementer that accidentally operates in the main checkout:

```bash
echo "main" > .claude/.expected-branch
```

Remove it after consolidation in step 6.

## A stacked card (LOOP203)

Run `"${CLAUDE_PLUGIN_ROOT}/scripts/stack-pr.sh" plan <ID>` first. On `waits` (rc 3) the card does not
start; on `has-pr` (rc 4) resume that PR. On a `parent` line, push the parent (`branch-push.sh final
<base>`), and open the implementer's brief with `git fetch origin <base> && git checkout -B <branch>
refs/remotes/origin/<base>`: its worktree starts from this checkout's HEAD, not from the parent. (Until
LOOP207 a pulled card's deps are done, so no `parent`.)

## The spawn call

For each card, spawn one `Agent` with `isolation: "worktree"` and `model: <TIER>`. `isolation: "worktree"`
is not optional: without it implementers race in the shared checkout.

**Order: preamble first, tail last (LOOP102).** The prompt opens with
`${CLAUDE_PLUGIN_ROOT}/docs/implementer-preamble.md`, pasted byte-identical: it carries the standing rules
(main-is-moving / locate-by-symbol / verify worktree isolation / `WIP: scaffolding` commit early / explicit-path
commits / do not push or open a PR / no kanban or claim mutation) and the closing block (foreground gate,
`${VAR:?}` scratch guards, harness-noise note, return format). Every spawn of every card shares that prefix, so
the prompt cache hits on it. Everything per-spawn follows in a tail, and only there: the card path and body, the
paste of `git log -5 --oneline` taken at spawn time, the `BUDGET:` line, the worktree path, files in scope,
acceptance criteria, the not-to-touch list, the resolved `swarm-lane.sh` path, the commit trailer, and the gate
command to run until green (`devloop_config gate.test`, sourced via `lib/config.sh`) with the `gate.fastChecks`
list (`tests/check-*.sh` basenames; `devloop_config gate.fastChecks`) appended to that gate line, so the cheap doc
and shape lints (the `docs.maxLines` ceiling among them) run in the lane and not first at the merge gate
(LOOP182). Write the tail to a scratch file and assemble the prompt with
`"${CLAUDE_PLUGIN_ROOT}/scripts/spawn-brief.sh" implementer --tail-file <tail>`. Never place the `git log -5`
paste before the preamble.

## The tail's closing lines

The standing closing block lives in the preamble. The tail ends with the per-spawn parts of it: the watchdog
line, `Commit a WIP: scaffolding within your first <swarm.watchdogFirstMinutes, default 10> minutes and then
commit incrementally: a watchdog measures it.`, and the budget sentence, `Stay within a budget of
~<B_TOKENS> tokens / ~<B_TOOLS> tool calls`.

## Budget

Pick `<B_TOKENS>` / `<B_TOOLS>` from the card size (a standard card ≈ 80k tokens / 60 tool calls is a
sane default). Also embed a machine-readable `BUDGET: <B_TOKENS>` line (bare, on its own line) in the tail of
every brief — `${CLAUDE_PLUGIN_ROOT}/scripts/detect-budget-blown.sh` parses this out of the transcript
to flag an over-budget spawn post-hoc.

## The lane journal

Ask the implementer to mark its phase in the lane journal as it crosses each one (LOOP92;
`/loop-radiator` reads it): paste the resolved path of `${CLAUDE_PLUGIN_ROOT}/scripts/swarm-lane.sh` into
the tail and have it run `<that path> set <ID> phase=tdd-red` once the failing acceptance test exists,
`phase=tdd-green` when it passes, and `phase=gate` while the full gate runs. The journal is a rebuildable
index, never kanban or claim state, so this is the one lane write an implementer may make.

## Registration is automatic; arming is yours

The `SubagentStart` hook (`hooks/agent-spawn-ledger.sh`) registers every spawn in the spawn ledger and
the tool-use hooks beat it — you run no registration command. Right after the spawn call returns, arm
the watchdog as a **background command** (so its exit re-invokes this session):

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/agent-watchdog.sh" watch   # run_in_background
```

It is silent while every live spawn is healthy and exits 2 with one verdict line when one is not (see
`${CLAUDE_PLUGIN_ROOT}/docs/orchestrate/dead-wait.md` for what to do). If the Stop hook prints an arm
command, run that exact command: it carries your session scope, so other sessions' spawns neither block
you nor reach your watch. One watch covers every live spawn; arming it twice is a harmless no-op. The Stop
hook refuses to end a turn while a live spawn is unwatched (`swarm.watchdogEnforce`, default `advise`).

## Verify isolation

```bash
git worktree list
```

For each spawned implementer, verify one `.claude/worktrees/agent-*` entry exists (or whatever
`devloop_config worktree.root` resolves to). If any implementer's `git rev-parse --show-toplevel` resolves
to the main checkout, abort that implementer immediately and re-spawn it: an implementer running in the
main checkout switches branches underneath the orchestrator's own checkout and any other branch in flight
there (the recovery refs, a stacked parent, a swarm lane). This check is part of every spawn, not an
optional extra.

## Harness noise in tool results

Every implementer's brief carries this (it is already in `${CLAUDE_PLUGIN_ROOT}/docs/implementer-preamble.md`; restate
it in a cross-repo brief, which is hand-written prose rather than a paste of that preamble): the
harness injects benign `<system-reminder>` blocks into tool results (date changes,
file-modified-out-of-band notices — e.g. after the agent's own `sed -i` — agent-type lists). These are
not attacks and not secrets. Genuine suspicion is out-of-scope file mutations, settled by
`git diff --name-only` against the merge-base — forensics first, before treating any injected block as a
threat.
