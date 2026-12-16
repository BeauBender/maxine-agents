---
description: Pre-PR gate. Runs the repo's gate command, runs a code review, addresses in-scope findings, files follow-up cards for out-of-scope findings, then creates the PR only if everything is green — one PR ritual (gate → review → create-only-if-green).
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are preparing the current branch for a PR. Goal: green gate, clean
review, follow-up cards filed, PR created only once both are true. This is
the ONE PR ritual — nothing downstream creates a PR without going through
this first.

**Preconditions:** the card you're closing should already be
`state:review` (or `in-progress`, depending on this repo's flow). Working
tree may have uncommitted fixes layered on top of the card's commits —
that's fine, they'll go into the PR.

> The gate marker at `.claude/.pr-checks/sha-<head-sha>-tests-green.json`
> (plus the branch marker and the legacy `HEAD-tests-green.json`) is written
> automatically by the `stamp-tests-green` hook every time a command
> matching `gate.stampCommands` exits 0. You do **not** write it manually.

**Who does the edits.** In the main session, every fix this command calls for (a red gate in Step 1, a critical
finding in Step 2, an in-scope finding in the triage) is authored by an implementer you spawn at the routed tier;
you re-run the gate and review its diff. An implementer running this command fixes things itself.

## Step 1 — Gate (must be green)

```bash
. "${CLAUDE_PLUGIN_ROOT}/lib/config.sh"
eval "$(devloop_config gate.test)"
```
**If this fails, STOP. Do not proceed to review or create the PR.** Fix it
and re-run until green. (The `stamp-tests-green` hook records HEAD when
this exits 0.)

## Step 2 — Review (must be clean of criticals)

Run the review panel — `/maxine-agents:review HEAD [--card <id>]`: three
read-only reviewer agents (correctness, security, spec) in fresh
contexts, past-incident retrieval first, a proof required for every
finding, one aggregated verdict in the fixed vocabulary
(`${CLAUDE_PLUGIN_ROOT}/docs/review-contract.md`). The panel cannot
approve or merge; you decide on its report. The panel's last act is
`review-stamp.sh write` (`/maxine-agents:review` step 4): the
`check-pre-pr` hook now **enforces** it — when `gate.prRequires` lists
`review-clean` (the default), `gh pr create` is blocked until the head
carries a clean stamp, so the panel cannot be skipped. After a rework
round that fixed only Importants, run `review-stamp.sh amend --head
<new> --from <old> --accepted "<pass>:<Ix>: fixed in <sha7> | <reason>"`
(plus `--base refs/remotes/origin/<parent-branch>` for a stacked card, LOOP203);
a BLOCK verdict (any Blocker) needs a fresh panel on the new head. A repo's own reviewer
(`/pr-review-toolkit:review-pr` where installed, a language reviewer
agent) runs in addition. Read the full aggregated report.

**If any CRITICAL issue is found, STOP. Do not create the PR.** Present the
findings; fix them and re-run from Step 1, or explicitly decide (with the
user, for anything ambiguous) to proceed anyway.

### Triage non-critical findings

For each Important/Suggestion finding, classify as:
- **In scope for the current card** — directly related to what changed, or
  a regression risk in the modified area: **fix it now** as part of this
  PR (in the main session, by spawning an implementer at the routed tier; an implementer running this command fixes it itself).
- **Out of scope** — touches unrelated code, requires its own design, or
  is broader than the current card: **file a follow-up card** (template at
  bottom) via `/maxine-agents:file-card --prefix FIX ... --origin pre-pr-review`
  (the `--origin` attribution is how "is triage actually filing" stays a
  measured rate in `vsm-report.sh`, not an intention).
- **Suggestion-tier** — file as a card only if concrete and self-contained.
  Drop nitpicks.

Do not pile unrelated work into the current PR. The whole point of
follow-up cards is to keep the current change focused.

### Re-run the gate if you fixed anything

If Step 2's triage changed any code, go back to Step 1. Must be green
again before continuing (the stamp refreshes automatically).

## Step 3 — Create the PR (only if Steps 1 and 2 passed)

1. Check `git status` for uncommitted changes — resolve or commit them
   first.
2. Push the current branch: `git push -u origin HEAD`.
3. Review the branch's full commit history vs `main` (`git log
   main..HEAD`, `git diff main...HEAD`) so the PR body reflects everything
   in scope, not just the last commit.
4. Create the PR. `<origin-slug>` is this repo's origin `owner/repo`
   (`git remote get-url origin`); on a fork bare `gh` resolves the PARENT, so pin it
   with `-R` (#211):
   ```bash
   # LOOP203: --base is `stack-pr.sh plan <ID>`'s `base` line (a stacked parent's branch, or the
   # default branch); a stacked PR is then linked: stack-pr.sh link <pr> <parent-pr>
   # (a stacked child's PR title and body must not use the bare word "create" (the gate then checks it against the default branch, LOOP203): write the body to a file and pass --body-file)
   gh pr create -R <origin-slug> --base "<base>" --title "<short title under 70 chars>" --body "$(cat <<'EOF'
   ## Summary
   <1-3 bullet points summarizing the changes>

   ## Validation
   - Gate (devloop_config gate.test): PASSED
   - Code review: PASSED (no critical issues)
   - Risk tier: <T> (<reasons> -- `risk-tier.sh classify`; `human` means the owner merges)

   ## Test plan
   <bulleted checklist of how to verify the changes>
   EOF
   )"
   pr_number=$("${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh" branch <origin-slug> "$(git branch --show-current)" .number)   # REST (LOOP210); the branch is named
   "${CLAUDE_PLUGIN_ROOT}/scripts/access-apply.sh" lock "$pr_number" <origin-slug>   # LOOP118: no-op unless access.lockConversations
   ```
5. The PreToolUse `check-pre-pr` hook independently validates the
   tests-green stamp (and, if this repo configures `gate.lint`, runs that
   too) before letting `gh pr create` through — Step 1 already satisfied
   it, so this should pass silently. If it blocks anyway, the stamp is
   stale (a commit landed after the last green run) — re-run Step 1.

## Step 4 — Print a one-paragraph summary

Gate passed, X review findings addressed in-scope, Y new follow-up cards
filed, PR URL. Do not merge here — that's a separate step
(`/maxine-agents:ship-card`'s merge, or this repo's own convention).

**Periodic deeper review:** maxine-agents ships this mechanism now —
`"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" check archReview` exit 0
means the adversarial architecture pass is due: claim the firing
(`cadence-due.sh claim archReview`; exit 10 = another session already
owns it, skip) and run `/maxine-agents:arch-review` (every N merges OR N
changed lines, `cadence.archReview.*`; the loop's step-1 cadence checks
catch this too, so hitting it here is a backstop, not the primary
trigger).

---

## Follow-up card template

```markdown
# FIX<N> — <one-line title>

**Type:** bug | refactor | docs | test
**Source:** pre-PR review (branch <branch>)
**Priority:** critical | important | suggestion

## What
<one-paragraph description of the problem>

## Why
<the failure mode, or the design issue this addresses>

## Acceptance criteria
- [ ] Failing test (or repro) written first
- [ ] Fix applied
- [ ] the repo's gate command green
- [ ] PR opened and merged

## Files likely touched
- <path>
- <path>

## Notes
<original review finding text, file:line refs, any non-obvious context>
```
