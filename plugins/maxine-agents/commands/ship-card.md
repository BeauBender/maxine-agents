---
description: Ship a single FIX card end-to-end. Locate the card, branch, write the failing test, fix, commit, push, open PR, merge.
argument-hint: "<card-number-or-id>"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are shipping a single card from backlog (`state:backlog`) end-to-end.
The user invoked `/maxine-agents:ship-card <N>` (e.g. `/maxine-agents:ship-card 27`).

Goal: one card → one branch → one green gate run → one PR → one merge →
card lands at `state:done`. Do not stop short of merge unless a test fails
or scope is unclear.

## Conventions

- Commit with your normal git identity — no override needed unless this
  repo's config specifies one.
- Branch name: `fix<N>-<short-kebab-from-title>` (or the equivalent for
  this repo's `cardPrefixes`).
- The `stamp-tests-green` hook auto-writes
  `.claude/.pr-checks/sha-<head-sha>-tests-green.json` (plus the branch
  marker and the legacy `HEAD-tests-green.json`) after any command matching
  `gate.stampCommands` exits 0 — you do **not** write it manually.

## Who does the edits

In the main session, spawn an implementer at the routed tier for steps 3 to 4 (the failing test and the fix) and
review its diff; the claim, branch, gate, PR and merge mechanics stay with you. An implementer running this
command does those steps itself.

## Gate rule

Run this repo's configured gate command — `devloop_config gate.test`
(source `lib/config.sh` first: `. "${CLAUDE_PLUGIN_ROOT}/lib/config.sh"`).
If this repo defines a faster subset for quick iteration and a fuller
suite for higher-risk changes, follow its own convention for when to
escalate between them; this generic flow only knows the one configured
gate.

## Steps

### 1. Locate, CLAIM, and read the card

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/kanban.sh" show FIX<N>          # confirms the card exists; prints its body
"${CLAUDE_PLUGIN_ROOT}/scripts/claim-card.sh" claim FIX<N>
```

**The claim must succeed before any further work.** Other autonomous
sessions share this kanban; a failed claim means another session holds the
card — stop, report "claimed by another session" (the script prints holder
+ age), and pick different work. After the shipping PR merges (step 7), the
release happens as part of `ship-finish.sh` — **not** a bare `claim-card.sh
release FIX<N>` call (a hand-chained `merge; move done; release` let a
failed/conflicting merge fall through to the done-move + release anyway;
`ship-finish.sh` closes that gap mechanically).

**Capability check.** The claim also refuses a card whose `requires:`
exceeds your tier with `missing capability: <label>` (NOT a lost race). If
you're choosing a card autonomously rather than handed a number, compare
`$CLAUDE_AGENT_CAPS` against the card, then `claim-card.sh ready` — it
lists only cards you can do, rarest-capability-first — and claim the top
one. If you later discover mid-flight you can't finish, don't abandon it:
commit your WIP and run `kanban-recovery.sh handoff FIX<N> --add-requires
"<label>"`. If you finish but can't run the higher-tier verification, merge
what you can and `kanban-recovery.sh verify-card FIX<N> --requires "<higher
labels>" --suites "<suites>"`.

Read the matched card. Note the title for the branch slug.

### 2. Branch and move the card to in-progress

```bash
slug="<short-kebab-from-title>"
# LOOP203: where the branch is cut from and the PR targets. Run the plan and READ its lines: `base
# <branch>` is the default branch, or a stacked parent's branch (then `parent <id> <pr>` follows);
# rc 3 + `waits <ids>` means the card is not ready (stop, pick another); rc 4 + `has-pr <n>` means it
# already has a PR (resume that one). Until LOOP207 a pulled card's deps are done, so no `parent`.
"${CLAUDE_PLUGIN_ROOT}/scripts/stack-pr.sh" plan FIX<N>
```

Run the plan on its own first and read it; then, with `<base>` filled in from its `base` line:

```bash
# a stacked parent's local commits must be on origin before the child is cut from it:
#   "${CLAUDE_PLUGIN_ROOT}/scripts/branch-push.sh" final <base>   (only for a `parent` line)
git fetch origin "<base>"
git checkout -b "fix<N>-${slug}" "refs/remotes/origin/<base>"
"${CLAUDE_PLUGIN_ROOT}/scripts/kanban.sh" move FIX<N> in-progress
```

`kanban.sh move` is a state mutation (a `gh` label change in issues mode, a
path-scoped commit in files mode) — either way it has nothing to do with
your feature branch.

### 3a. Scope-validate against current code (BEFORE writing the test)

Open every file the card references at the cited line numbers. For each
prescribed change, answer in one sentence each:

1. **Is the API/state the card depends on actually present in the current
   code?** If a "should-exist" API search takes more than 5–10 minutes, the
   card is misframed — stop and ask (or `AskUserQuestion`) with
   implementable shapes rather than guessing.
2. **If the change introduces a runtime-derived default** (disk space,
   host resources, current time, network reachability), does the formula
   hold for fixture/CI/low-spec hardware, not just your dev machine?
3. **Will the change break tests outside the card's stated scope?** Grep
   for callers of any function whose contract is tightening. If yes,
   expect those tests to fail and budget for fixing them in this PR —
   they're in scope.

If any answer surfaces a card-vs-reality gap, update the card's `## Notes`
with the discrepancy and surface it (via `AskUserQuestion` for
architectural mismatches; via a one-line note + continued work for
fixture-scale issues you can resolve yourself).

### 3b. Read referenced source and write the failing test

Open every file referenced by the card. Write the failing test the card
prescribes. Confirm it fails for the right reason — run only the new test
(scoped, not the whole suite) to keep the loop fast.

### 4. Apply the fix

Make the minimal change. Re-run the targeted test until green, then run
the full gate command.

### 5. (auto) Stamp tests-green

The `stamp-tests-green` hook writes the marker automatically when the gate
command exits 0. Nothing to do here.

### 6. Record results

The card body lives on the Issue in issues mode — `kanban.sh stage` only
does a full-body upsert (it needs the card's front-matter to resolve
`id:`), so don't hand-edit it for a partial append. Instead fold the
test-runner line and the files-touched list into the PR body in step 7 —
that's the durable record.

**Do NOT move the card to `done` or release the claim here.** Both happen
only in step 7, as part of `ship-finish.sh`, gated on a confirmed merge.

### 7. Commit, push, PR, merge

`<origin-slug>` below is this repo's origin `owner/repo` (`git remote get-url origin`).
On a fork bare `gh` resolves the PARENT repo, so every `gh pr` call pins it with `-R`
(#211); `receipt.sh`, `ship-finish.sh` and `merge-queue.sh` already do.

```bash
git add -A
git commit -m "$(cat <<'EOF'
FIX<N>: <one-line summary from card title>

<one-paragraph why, lifted from the card>
EOF
)"

git push -u origin "fix<N>-${slug}"

# (a stacked child's PR title and body must not use the bare word "create" (the gate then checks it against the default branch, LOOP203): write the body to a file and pass --body-file)
gh pr create -R <origin-slug> --base "<base>" --title "FIX<N>: <title>" --body "$(cat <<'EOF'
## Summary
<bulleted what changed>

## Test plan
- [x] Gate command green (`devloop_config gate.test`)
- Final test-runner line: <paste it — the durable "Test results" record>

## Files touched
- <path>
- <path>
EOF
)"

pr_number=$("${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh" branch <origin-slug> "fix<N>-${slug}" .number)
"${CLAUDE_PLUGIN_ROOT}/scripts/access-apply.sh" lock "$pr_number" <origin-slug>   # LOOP118: no-op unless access.lockConversations
# LOOP203: a stacked card (the plan printed `parent <id> <ppr>`) joins its parent's GitHub stack;
# a failure here leaves an unlinked chain, so stop and fix it rather than carry on
#   "${CLAUDE_PLUGIN_ROOT}/scripts/stack-pr.sh" link "$pr_number" <ppr>
"${CLAUDE_PLUGIN_ROOT}/scripts/risk-tier.sh" classify --head HEAD --card FIX<N>
gh pr edit "$pr_number" -R <origin-slug> --add-label "risk:<T>" 2>/dev/null || true
"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" build FIX<N> --pr "$pr_number" --branch "fix<N>-${slug}" --check "gate=pass"
"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" attach FIX<N> "$pr_number"
gh api repos/<origin-slug>/commits/<sha>/check-runs --jq '.check_runs[] | "\(.status) \(.conclusion // "-") \(.name)"'   # the PR head's checks over REST (a cloud session refuses gh pr checks, which is GraphQL); merge.ciChecks: red = test-red, never merge over it; pending = do other work and come back (never --watch inside one tool call: its own timeout kills the wait); empty output (no check runs) alone proceeds under wait
# (<sha> in the commands here = the literal full sha of the head you just gated: `git rev-parse HEAD`, pasted -- the hook compares it to the checked head and the recovery message prints it)
# LOOP136 merge gate: head must contain fresh origin/<default-branch>, the full local gate must pass on exactly this head (clean tree), then pin the head
# LOOP203: a STACKED card whose parent PR is still open is not merged here -- it lands after its
# parent (bottom-up, LOOP205); a rebase meanwhile is onto refs/remotes/origin/<parent-branch>, with
# `amend --rebased ... --base refs/remotes/origin/<parent-branch>` (LOOP204)
old_head=$(git rev-parse HEAD); git fetch origin <default-branch> && git rebase refs/remotes/origin/<default-branch>
"${CLAUDE_PLUGIN_ROOT}/scripts/merge-gate.sh" <sha>   # runs gate.merge (else gate.test, from the default branch's committed config) in a clean detached worktree at exactly <sha> and writes the merge stamp; <sha> = the literal full sha of the head you are about to merge
[ "$(git rev-parse HEAD)" = "$old_head" ] || { "${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" amend --rebased --from "$old_head" --head "$(git rev-parse HEAD)"; git push --force-with-lease; }
gh pr merge "$pr_number" -R <origin-slug> --squash --match-head-commit <sha>   # merge.postMerge then publishes automatically (post-merge-publish hook)
"${CLAUDE_PLUGIN_ROOT}/scripts/ship-finish.sh" "$pr_number" FIX<N>
"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" sample FIX<N> && "${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" file-sample FIX<N> "$pr_number"
```

> **The PR is the audit record.** `receipt.sh build` + `attach` post the
> evidence receipt (tier, stamp, test runs, findings, cost, approver,
> rollback) as a PR comment before the merge decision; `sample` is the
> platform-side human-review sample (`risk.sampleRate.<T>`) — a hit files
> the owner-gated `SAMPLE-FIX<N>` card. Best-effort, never a gate.

> **The risk tier decides who merges.** `risk-tier.sh classify` prints
> `merge=auto` or `merge=human`. On `human` (the tier is above
> `risk.autoMergeCap` — CI, hooks, the config seam, auth/secret/payment
> paths, a weakened invariant test, a secret-shaped added line) follow
> `risk.gate`: under the shipped default `advisory`, label + receipt,
> say so in the summary, and merge; under `block`, stop after `gh pr
> create` + the label: `kanban.sh move FIX<N> review`, keep the claim,
> and report the PR as HELD FOR A HUMAN with the reasons — the owner
> merges on GitHub and `ship-finish.sh` runs once `verify-merged.sh` sees
> MERGED. The `guard-risk-tier` hook enforces the same (a notice in
> `advisory`, a block in `block`). **Exception (LOOP171): a `secret-hold`
> reason** (a secret-shaped added line, whatever the cap) or a head that
> cannot be classified is HELD FOR A HUMAN in every `risk.gate` mode but
> `off` — take the `block` path above and escalate to the owner; the hook
> blocks it (`[reason=secret-hold]`, `merge-cannot-evaluate`, or for an
> unresolved head the first leg that needs it: `review-head-unresolved`,
> `merge-head-unresolved` or `unresolved`) even in `advisory`.

> **Why `ship-finish.sh`, not separate commands.** A hand-chained `gh pr
> merge …; kanban.sh move FIX<N> done; claim-card.sh release FIX<N>`
> (`;`-joined) falls through to the done-move + release even when the
> merge FAILED (out-of-date or conflicting PR) — closing the card and
> dropping the claim on unmerged work. `ship-finish.sh` gates a hard
> `verify-merged.sh` check before either mutation, so a non-merged PR
> aborts before any state change. If it fails, treat it exactly like a red
> test: do not hand-run `kanban.sh move`/`claim-card.sh release` to
> "finish the job" — resolve why the merge isn't verified MERGED, then
> re-run `ship-finish.sh`.

> `ship-finish.sh` deletes the card's merged branches with a proof (when
> `branchPrune.afterMerge` is on, the default), so the merge command never passes
> gh's branch-delete flag (it would strand a live worktree).

### 8. Return to the default branch

```bash
git checkout <default-branch>
git pull
```

Print a one-line summary: `FIX<N> shipped: <PR URL>`.

## Failure modes

- Test stays red after a reasonable attempt → stop, report the diagnostic,
  leave the branch in place. Do **not** force-merge. Step 2's `kanban.sh
  move ... in-progress` already happened (live in issues mode); leave the
  card `state:in-progress` and say so in your report.
- Card scope is unclear after reading it → report the question in your
  summary (don't hand-edit the Issue body for a partial note) and stop.
- `gh pr merge` blocked (required check failing): inspect with `gh pr
  checks`. If it's the pre-PR gate, the stamp file is stale or missing —
  re-run the gate command. If it's a real CI failure, treat as test-red.
