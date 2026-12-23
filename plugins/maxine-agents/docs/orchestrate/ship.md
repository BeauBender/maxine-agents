# Orchestrate steps 6–7 — accept, rework, escalate, log

Reference for steps 6 and 7 of `${CLAUDE_PLUGIN_ROOT}/commands/orchestrate.md`: the merge sequence and
its guards, who merges by risk tier, the rework and escalation paths, the telemetry each card leaves
behind, and what to do when PRs are disabled.

## Rework and the stamp

A rework round that addressed only Importants does not need a new panel: after the fix commit,
`"${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" amend --head <new-sha> --from <old-sha> --accepted
"<pass>:<Ix>: fixed in <sha7> | <reason>"` carries the stamp to the new head (it records the amend
diffstat); for a stacked card add `--base refs/remotes/origin/<parent-branch>` (LOOP203). A BLOCK verdict
(any Blocker) needs a fresh panel on the new head — `amend` refuses it. Without a stamp for the pushed
head the PR step below is blocked by the hook.

## Accept: the merge sequence

Review clean and gates green means merge it, one card at a time so the tests-green stamp does not go
stale on the next branch. `<origin-slug>` is this repo's origin `owner/repo` (`git remote get-url
origin`); on a fork bare `gh` resolves the parent, so every `gh pr` call pins it with `-R` (#211)
(`receipt.sh`, `ship-finish.sh` and `merge-queue.sh` already do).

```bash
git push -u origin "<branch>"
# LOOP203: <base> is `stack-pr.sh plan <ID>`'s `base` line (the default branch, or a stacked
# parent's branch, which the implementer's branch was cut from in step 4)
# (a stacked child's PR title and body must not use the bare word "create" (the gate then checks it against the default branch, LOOP203): write the body to a file and pass --body-file)
gh pr create -R <origin-slug> --base "<base>" --title "<ID>: <title>" --body "<summary>"
pr_number=$("${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh" branch <origin-slug> "<branch>" .number)
"${CLAUDE_PLUGIN_ROOT}/scripts/access-apply.sh" lock "$pr_number" <origin-slug>   # LOOP118: no-op unless access.lockConversations
# a stacked card (the plan printed `parent <pid> <ppr>`): link it into the parent's stack
# "${CLAUDE_PLUGIN_ROOT}/scripts/stack-pr.sh" link "$pr_number" <ppr>
"${CLAUDE_PLUGIN_ROOT}/scripts/risk-tier.sh" classify --head "<branch>" --card <ID>
gh pr edit "$pr_number" -R <origin-slug> --add-label "risk:<T>" 2>/dev/null || true
"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" build <ID> --pr "$pr_number" --branch "<branch>" --check "gate=pass" --check "review=<clean|reworked-N>"   # the Checks row quotes the review stamp itself when one exists; --check is kept for compatibility
"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" attach <ID> "$pr_number"
gh api repos/<origin-slug>/commits/<sha>/check-runs --jq '.check_runs[] | "\(.status) \(.conclusion // "-") \(.name)"'   # the PR head's checks over REST (a cloud session refuses gh pr checks, which is GraphQL); merge.ciChecks: red = test-red, never merge over it; pending = do other work and come back (never --watch inside one tool call: its own timeout kills the wait); empty output (no check runs) alone proceeds under wait
# (<sha> in the commands here = the literal full sha of the head you just gated: `git rev-parse HEAD`, pasted -- the hook compares it to the checked head and the recovery message prints it)
# LOOP136 merge gate: head must contain fresh origin/<default-branch>, the full local gate must pass on exactly this head (clean tree), then pin the head
# LOOP203: a STACKED card whose parent PR is still open is not merged here -- it lands after its
# parent (bottom-up, LOOP205); a rebase meanwhile is onto refs/remotes/origin/<parent-branch>, with
# `amend --rebased ... --base refs/remotes/origin/<parent-branch>` (LOOP204)
old_head=$(git rev-parse HEAD); git fetch origin <default-branch> && git rebase refs/remotes/origin/<default-branch>
"${CLAUDE_PLUGIN_ROOT}/scripts/merge-gate.sh" <sha>   # runs gate.merge (else gate.test, from the default branch's committed config) in a clean detached worktree at exactly <sha> and writes the merge stamp; <sha> = the literal full sha of the head you are about to merge
[ "$(git rev-parse HEAD)" = "$old_head" ] || { "${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" amend --rebased --from "$old_head" --head "$(git rev-parse HEAD)"; git push --force-with-lease; }
gh pr merge "$pr_number" -R <origin-slug> --squash --match-head-commit <sha>   # unpinned/stale/behind-main/ungated merges are blocked by guard-risk-tier
"${CLAUDE_PLUGIN_ROOT}/scripts/ship-finish.sh" "$pr_number" <ID>
"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" sample <ID> --head "<branch>" && "${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" file-sample <ID> "$pr_number"
```

## The PR is the audit record

The PR body also carries the card's progress (stage waterfall, review and rework rounds, tokens) as a collapsible section between two marker comments; `merge-queue.sh`, `review-stamp.sh` and `ship-finish.sh` keep it current through `pr-progress.sh`, so no step here writes it.

`receipt.sh build` assembles the evidence receipt (tier verdict, tests-green stamp vs head, test runs, review-catch
findings, cost, approver, rollback, and the reviewers' older faults and Notes, with credential shapes replaced;
unless the repository is known to be private, private names are replaced too and the security pass's items are only
counted) from what is already logged and `attach` posts it as the PR comment — before the merge
decision, so a held PR carries it for the owner and a merged one carries it as the record. `sample` is the
platform-side human-review sample (`risk.sampleRate.<T>`): a hit files `SAMPLE-<ID>`, owner-gated, so a person reviews
a risk-weighted slice of the loop's own approvals, forever. None of these gate the merge; all are best-effort.

## The tier decides who merges

`merge=auto` (at or under `risk.autoMergeCap`) → merge as above.

`merge=human` (tier above the cap — under the shipped default cap M: the config seam, CI, hooks,
auth/secret/payment paths, a weakened invariant test, a secret-shaped line, `risk.*` in the configuration
spec; a repo that sets the cap to H auto-merges these too, except a secret-shaped line, which is held for
a person whatever the cap (LOOP171); at merge time the cap and tier criteria are read from the default
branch's committed config) → what happens next follows `risk.gate`:

- Under the shipped default, `advisory`: label the PR, attach the receipt, say in the summary that this
  was an above-cap merge, and merge — the owner sees the share of these in the digest and flips the repo
  to `block` when the tier lists are tuned.
- Under `block`: stop after `gh pr create` + the label: `kanban.sh move <ID> review`, keep the claim (its
  lease expires on its own), report the PR as **HELD FOR A HUMAN** with the reasons, and pull the next
  card; the owner merges on GitHub, and on a later iteration (or session) `verify-merged.sh "$pr_number"`
  then `ship-finish.sh` finalize it.

The `guard-risk-tier` hook enforces the same rule mechanically (a notice in `advisory`, a block in
`block`), so forgetting this step is caught, not fatal — but never route around a block (that is logged
as friction). Exception (LOOP171): a `secret-hold` reason, or a head that cannot be classified, is held
for a human in every `risk.gate` mode but `off` — the `block` path above, plus an escalation to the
owner; the hook blocks it even in `advisory`.

## ship-finish.sh is the one finalize step

It replaces a hand-chained `gh pr merge …; kanban.sh move <ID> done; claim-card.sh release <ID>`. Joined
with `;` (not `&&`), a failed or conflicting merge would fall through to the done-move and the release
anyway, closing the card and dropping the claim on unmerged work. `ship-finish.sh` gates a hard
`verify-merged.sh` check before either mutation runs, so a non-merged PR aborts before any state change.
If it fails, treat it like a red gate: do not hand-run `kanban.sh move` / `claim-card.sh release` to force
the finalize — resolve why the merge is not verified MERGED (`"${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh"
view <origin-slug> "$pr_number" .state`) and re-run `ship-finish.sh`.

`ship-finish.sh` deletes the card's merged branches with a proof (when `branchPrune.afterMerge` is on, the
default), so the merge command never passes gh's branch-delete flag (it would strand a live worktree on the default branch).

## Rework

For fixable findings, spawn a fresh implementer in a new worktree, briefed with the specific findings. Never
re-brief the old agent through `SendMessage`: with the default `reaper: "plugin"`,
`cleanup-agent-worktrees.sh` removes its worktree when the subagent stops, so the revived agent has nowhere to
work. A fresh `isolation: "worktree"` spawn works on its own `worktree-agent-*` branch, and subagents never push,
so the parent carries the branch both ways:

- Before the spawn, the parent makes sure the lane branch on origin holds everything the previous agent
  committed. The reaper keeps the old local branch and snapshots uncommitted work as a WIP commit; if that local
  branch is ahead of origin, the parent pushes it first.
- The fresh implementer is briefed to `git fetch` and `git reset --hard refs/remotes/origin/<branch>` as its
  first step, and works and commits on its own branch.
- When it returns, the parent publishes its work onto the lane branch with
  `git push origin <its-worktree-agent-branch>:<branch>` (a fast-forward, since it started from that tip), then
  reviews and ships `<branch>` as before.

The rework brief tells the fresh implementer to start every commit subject with `<card id>: ` and to commit only on the worktree branch it was given.

Bounded by `swarm.reworkRounds` (fix rounds per panel); `review.maxRounds` bounds the panels with findings per card, and at the cap the table in /maxine-agents:review step 4 applies. The fresh brief needs the foreground-only / commit-incrementally rules asserted
explicitly.

## Escalate

Trigger when the returned `usage` (tokens/tool_uses) blew the per-spawn budget, or `swarm.reworkRounds` is
exhausted, or the table in /maxine-agents:review step 4 calls for a pickup, or the implementer self-reports "stuck". Leave the implementer's committed WIP branch in place
and file the top-tier-only pickup card with `escalate-card.sh` and record it with `model-telemetry.sh
escalation` (the exact invocations are in the command body). `escalate-card.sh` stages the pickup card
onto the live board itself (`kanban.sh stage` under the effective backend — files, issues or refs; LOOP58)
and prints the staged card's path (files) or id (issues/refs); its output is not staged again. The card
carries `model: <topTier>`, the original epic and host `requires:`, and the WIP branch and findings linked.
It is ready immediately, so a later iteration spawns a topTier implementer for it; escalation never waits on the
user — it is how the loop stays autonomous when a cheap model cannot finish
(an escalation pickup is not escalated again: re-file it smaller or close it with the reason, routing.md).

## Out-of-scope findings become cards

A review finding real-but-broader than this card is never dropped and never widens the diff — file it on
the spot: `/maxine-agents:file-card --prefix FIX ... --origin review` (the `--origin` label/telemetry keeps "is
review triage actually filing" a measured rate in `vsm-report.sh`).

## Review-catch telemetry

Log every reviewed card, not just the rocky ones: a clean first-pass accept is the success baseline the
rework and escalation rates need as a denominator.

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/log-review-catch.sh" <ID> <TIER> <complexity> <catch_type> <severity> <rounds> "<description>" "<root_cause>" "<would_have_prevented>"
```

The schema and the full enum lists live in the script's own header. `catch_type=clean-accept`
(`severity=none rounds=0 root_cause=n-a would_have_prevented=n-a`) for a first-pass accept. For a rework
or escalation, pick the catch_type that fits and fill in real `root_cause` / `would_have_prevented`
values — never leave those "n-a" when something actually went wrong.

## Step 7: log and loop

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/model-telemetry.sh" spend <ID> <TIER> <tokens> <tool_uses> <duration_ms> <outcome> <retries>
```

`outcome` ∈ `implement|review|rework|plumbing` (one row per spawn by its role); the numbers come from the Agent call's returned `usage`. Then
return to step 1 until ready cards are exhausted or the run scope is done. End with a one-line-per-card
summary and a roll-up of escalations.

## When PRs are disabled

If PRs are disabled for the session (the parent task says so), substitute "push to the feature branch +
`kanban.sh move <ID> review`" for the `gh pr ...` / `move … done` lines above.
