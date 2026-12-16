# Orchestrate step 5 — the review pass

Reference for step 5 of `${CLAUDE_PLUGIN_ROOT}/commands/orchestrate.md`. The review is the parity
mechanism: it is why quality holds while implementation moves down-tier, so it runs on every card.

## Diff via the persisted branch ref

Inspect the returned diff on the worktree branch, based on `origin/main` — not `git -C <worktree>`, and
not local `main`. A completed background implementer's worktree is auto-removed on agent completion, so
`git -C <worktree> diff …` fails with `cannot change to '<worktree>': No such file or directory`; and local
`main` is routinely stale (behind `origin/main`). Use `git diff origin/main...<worktree-agent-branch>`
from the main checkout — the `worktree-agent-*` branch survives as a recovery ref even after the worktree
is gone (`git branch --list 'worktree-agent-*'` finds it). When the worktree still exists (a live agent
mid-rework), `git -C <worktree> diff origin/main...HEAD` also works.

## The objective gates

Confirm the objective gates carried the mechanical 80%: the tests-green stamp
(`.claude/.pr-checks/sha-<head-sha>-tests-green.json`, sha matches the branch HEAD — written
automatically by the `stamp-tests-green` hook when a `gate.stampCommands` entry exits 0).

## Re-run the gate yourself

Independently re-run the gate against the worktree — use `EnterWorktree` and run it there, or
`(cd <worktree> && eval "$(devloop_config gate.test)")` in a subshell after sourcing `lib/config.sh`. Do
not use `git -C <worktree> <script>`: `git -C` only redirects git's own subcommands and does nothing for
an arbitrary script, so that invocation silently runs (or errors) against the wrong tree. The implementer's
self-report is not a substitute, and neither is the `check-pre-pr` hook firing later at `gh pr create`
time — that hook is a backstop, and PreToolUse hooks are inert for a spawned subagent's own tool calls
(they only fire for the parent session). A non-zero exit is a failing test: do not accept until it is
clean.

## The review panel

Run `/maxine-agents:review <branch> --card <ID>` (the contract: `${CLAUDE_PLUGIN_ROOT}/docs/review-contract.md`).
Three narrow, read-only reviewer agents (correctness, security, spec) run in parallel in fresh contexts,
retrieve past incidents first, and prove every finding; they cannot approve, merge or write, so the
change is never self-certified by the session that briefed it. Tier L with no card gets the correctness
pass alone; M/H always all three. Then spend top-tier judgment on the aggregated verdict — logic, security,
architecture, adherence to the card — not on style nits the gates already cover.

The panel is enforced, not advisory (LOOP128): its last act (`/maxine-agents:review` step 4) is
`review-stamp.sh write`, and the `check-pre-pr` and `guard-risk-tier` hooks refuse `gh pr create` and
`gh pr merge` for a head without a clean stamp (`gate.prRequires` lists `review-clean`).

## Briefing the panel (LOOP102)

Each reviewer brief is the static `${CLAUDE_PLUGIN_ROOT}/docs/reviewer-preamble.md` pasted byte-identical
first, then a per-review tail (card, base, head and `head7`, the checkout path, the risk verdict, the card
body or plan-anchor path, the declared touch-set), so the prompt cache hits on the preamble for every pass
and every change. Assemble it with `"${CLAUDE_PLUGIN_ROOT}/scripts/spawn-brief.sh" reviewer --tail-file <tail>`.
Nothing per-review goes before the preamble. `/maxine-agents:review` step 3 has the tail's shape.

## Specialized and structural reviewers

A repo's own specialized reviewer (an error-handling-heavy diff to a silent-failure-focused reviewer, a
test-heavy diff to a test-coverage-focused reviewer) runs in addition to the panel, never instead of it.
For a diff that crosses a module boundary or touches a composition root or shared abstraction, run the
structural reviewer maxine-agents ships — `/maxine-agents:arch-review` scoped to that concern (or a repo's own
structural reviewer where one exists) — it judges structural fit, which a defect-focused reviewer does
not; the full windowed pass also fires on its own cadence (`cadence.archReview.*`, see the cadence checks
in `${CLAUDE_PLUGIN_ROOT}/docs/orchestrate/pull-and-cadence.md`). The specialized reviewers augment your
judgment; you still own accept, rework and escalate (step 6). A small or trivial diff does not earn a
full panel spend.
