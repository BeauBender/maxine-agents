# Orchestrate steps 2–3 — complexity, risk tier, and routing

Reference for steps 2 and 3 of `${CLAUDE_PLUGIN_ROOT}/commands/orchestrate.md`: how to judge a card's
complexity and risk, which model gets it, when to decompose, what the main session delegates, and the two special
shapes (a card that needs a privileged tool; a card whose work lives in another repo).

## Complexity

Judge the card as `trivial` | `standard` | `complex`. This is top-tier work — spend reasoning here, not on
implementation. A non-empty `model:` front-matter (`"${CLAUDE_PLUGIN_ROOT}/scripts/model-routing.sh"
card-model <file>`) overrides the heuristic and forces that model. `model: opus` means "top tier"
(whatever `devloop_config topTier` resolves to), not the literal Opus model.

Haiku-tier examples (trivial): doc and reference updates, comment and changelog edits, mechanical
renames, single-line and config fixes. Sending doc or mechanical work to `sonnet` when `haiku` suffices
gives up the primary cost lever for high-volume, low-judgment work.

## Risk tier

Risk tier is a separate axis from complexity: consequence, not difficulty — a one-line auth change
outranks a 2,000-line generated test. Tier the card at plan time from what it declares, so the brief and
the report say up front whether a human will merge it:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/swarm-touchset.sh" extract <ID> > "${TMPDIR:-/tmp}/touchset-<ID>" 2>/dev/null
"${CLAUDE_PLUGIN_ROOT}/scripts/risk-tier.sh" classify --files "${TMPDIR:-/tmp}/touchset-<ID>" --card <ID>
```

With no declared touch-set, skip the `--files` half; the card's own `Risk:` line still counts.
`${TMPDIR:-/tmp}` is safe here only because these commands *create* a path; an `rm`/`mv` target always
takes `${VAR:?}`. `merge=human` means: implement it exactly as usual, but the accept step ends at an open
PR for the owner, not a merge. The tier is re-computed from the real diff at accept time — a tier that
rose between plan and diff is scope creep, a review finding in itself.

## Route

```bash
read -r TIER DECOMPOSE < <("${CLAUDE_PLUGIN_ROOT}/scripts/model-routing.sh" route <complexity> \
    "$("${CLAUDE_PLUGIN_ROOT}/scripts/model-routing.sh" card-model <cardfile>)")
```

- `trivial` → spawn a **haiku** implementer.
- `standard` → spawn a **sonnet** implementer.
- `complex` (`DECOMPOSE=yes`) → decompose first (next section), then route each ready leaf (usually →
  sonnet).
- `model: opus` (= top tier) → spawn a topTier implementer; when the complexity is `complex`, decompose first
  and route each leaf. An escalation pickup card (`model: <topTier>`) is the same: spawn at topTier, never inline.
  A failed escalation pickup is not escalated again: its WIP branch stays, and the main
  session re-files the card at a smaller scope that can pass, or closes it with the reason, then pulls the next card.

## Decomposing a complex card

Write N *implementer-ready* child cards (the "Implementer-ready card" template in
`${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md`) — each with exact files, the exact acceptance test to
write first, expected behaviour, a not-to-touch list, and the gate command — so the implementer does no
scope reasoning. Draft and stage the children by following `${CLAUDE_PLUGIN_ROOT}/commands/plan.md` in
loop mode (read the file by path; do not start it as a command, because a command start lands in person mode and waits for an owner who is not there; the three conditions are in that file's step 1). If the card has a
`Plan anchor:` line (it came from `/maxine-agents:plan`), read that anchor doc for the full plan context and
decompose against it instead of re-deriving scope. The children are wired as a DAG via `depends_on`;
then route each ready leaf.

This command runs one lane: one fresh `Agent` per card, one card merged at a time, because the
tests-green stamp goes stale on the next branch and two agents on the same generated or manifest file
corrupt each other. When several leaves are ready and their file-sets are disjoint, the concurrent form
is `/maxine-agents:swarm-pull`, which declares and checks touch-sets and keeps the lane count under
`swarm.maxAgents`; a refactor interleaved with a content change on the same file or service in one window
is never a parallel candidate under either command.

## The delegation boundary

This is the load-bearing call, and the main session's rule in every repo: the main session plans,
decomposes, briefs, reviews, accepts and merges, and every authored code, test or doc change is a spawn at
the routed tier. That includes `model: opus` cards and escalation pickups (spawn at topTier), and a
`complex` card is decomposed first. Surveys, log reading and multi-call lookups also go to subagents, so the
main session's context holds conclusions rather than file dumps.

Classify by *edit shape*, not by "I could knock this out": logic, a test, more than one file or a TDD cycle
goes to the standard tier even at ~30 lines; doc, mechanical or single-line work goes to the trivial tier.

Exceptions, the only work the main session does itself:

- a conversational or planning turn, a single known-target lookup (one file, one command), and kanban, git
  and merge mechanics;
- the acceptance gate, and ranged diff reads for review;
- a privileged-tool step (next section);
- a session with no Agent tool (nothing to spawn through).

This rule governs what is delegated, not how many agents run at once: quota-aware batching still applies.
It binds the main session only; a subagent running a command does the work itself and does not spawn.

If you finish a run having shipped code PRs with a spawn count near zero, you defeated the cost goal:
that is the smell to catch *during* the run, not after. The orchestrator's value is concentrated in
steps 2, 3 (decomposition) and 5 (review).

## Privileged-tool cards

Some cards need an interactively-authenticated tool a headless subagent does not have (an OAuth-gated
MCP, an internal design tool, …). The subagent literally cannot run that step, so **you** run the
privileged step inline, then materialize a self-sufficient in-repo artifact (a plan anchor under the
repo's `docs/plans/` that an implementer can build from using only the repo — never an ephemeral or
expiring link), attach it to the card, move the privileged card to done, and route the *next* card (the
implementation) to a subagent against the anchor.

## Cross-repo implementers

`isolation: "worktree"` cannot target a foreign repo — it only creates a worktree inside the
orchestrator's own current one. For a card whose work lives elsewhere:

- The brief opens with `git worktree add <path> -b <branch>` **in the target repo**, as the implementer's
  own first action — never a bare `cd <target-repo>` left for it to remember isolation on its own.
- The orchestrator never mutates a checkout an implementer occupies — no commits, branch switches or
  kanban writes there while its branch could still be in flight (LOOP20: a near-miss caught only by timing
  luck, not a guarantee).
- `require-worktree.sh` / `guard-commit-branch.sh` backstop this mechanically only if the target repo also
  runs maxine-agents with `worktree.required` on — do not assume it does; the brief above is the only guard
  always present.
- Restate the harness-noise paragraph (`${CLAUDE_PLUGIN_ROOT}/docs/orchestrate/implementer-brief.md`)
  in a cross-repo brief too: it is hand-written prose, not a paste of
  `${CLAUDE_PLUGIN_ROOT}/docs/implementer-preamble.md`, which already carries it.
