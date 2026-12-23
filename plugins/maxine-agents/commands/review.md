---
description: Run the maxine-agents review panel on a change - three narrow, read-only reviewer agents (correctness, security, spec) in parallel and in fresh contexts, each retrieving past incidents first and proving every finding, aggregated into one verdict with the fixed severity vocabulary. Composes into orchestrate step 5, pre-pr step 2 and swarm-pull; usable on demand for any branch or PR. The reviewers cannot approve or merge - you keep accept/rework/escalate.
argument-hint: "[<branch>|<pr-number>|<sha>] [--card <id>] [--passes correctness,security,spec]"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are running the **review panel** on one change. Read
`${CLAUDE_PLUGIN_ROOT}/docs/review-contract.md` — it is the contract
every pass follows and the vocabulary you aggregate with. The panel
informs; **you** still own accept / rework / escalate.

## 1. Resolve the change (deterministic)

```bash
git fetch origin -q
# the remote's default branch as a FULL ref: a short "origin/main" resolves to a local branch or tag
# of that name first (LOOP191)
BASE=$(git symbolic-ref -q refs/remotes/origin/HEAD || echo refs/remotes/origin/main)
# LOOP203: a STACKED card is reviewed against its parent's branch, so tier, diff and stamp cover only
# its own change; pass the same BASE to every later review-stamp.sh write / amend / check for it.
# stack-pr.sh plan's `base` line names it: the parent's branch before the card's PR exists (rc 0),
# or that PR's own base once it does (rc 4, `has-pr`)
if [ -n "${CARD:-}" ]; then
  p=$("${CLAUDE_PLUGIN_ROOT}/scripts/stack-pr.sh" plan "$CARD" 2>/dev/null); prc=$?
  b=$(printf '%s\n' "$p" | sed -n 's/^base //p')
  if { [ "$prc" -eq 0 ] || [ "$prc" -eq 4 ]; } && [ -n "$b" ] && [ "refs/remotes/origin/$b" != "$BASE" ]; then
    BASE="refs/remotes/origin/$b"
  fi
fi
# <origin-slug> = origin's owner/repo (a fork's bare gh resolves the PARENT, #211)
HEAD=<branch | sha | $("${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh" view <origin-slug> <n> .headRefOid)>
git diff --stat "$BASE...$HEAD"
"${CLAUDE_PLUGIN_ROOT}/scripts/risk-tier.sh" classify --base "$BASE" --head "$HEAD" ${CARD:+--card "$CARD"}
```

Give every pass **its own detached scratch worktree of `$HEAD`** as its cwd
so proofs can be run. Never the lane's live
worktree, and never one shared between passes: any change to a tree while a
test runs from it (an author's edit, a reviewer reproducing on a copy it
placed there) makes that run execute a reverted or half-written file -- a
hook read mid-write is an empty script that exits 0 (LOOP175). Make them with
`worktree-sweep.sh make-review`, never a hand-written `git worktree add`: it
marks each worktree as the loop's own (only a marked one is ever removed),
and copies the gitignored prior-catches log in, since the reviewers read it
by relative path (never through a symlink the head tracks):

```bash
WT_correctness=$("${CLAUDE_PLUGIN_ROOT}/scripts/worktree-sweep.sh" make-review correctness "$HEAD")
WT_security=$("${CLAUDE_PLUGIN_ROOT}/scripts/worktree-sweep.sh" make-review security "$HEAD")
WT_spec=$("${CLAUDE_PLUGIN_ROOT}/scripts/worktree-sweep.sh" make-review spec "$HEAD")
```

Gather the card when there is one: `kanban.sh show <id>`, its `Plan
anchor:` doc, `swarm-touchset.sh extract <id>` (the declared set), and the
plan-time tier if the card carries a `Risk:` line.

## 2. Pick the passes

| Change | Passes |
|---|---|
| tier L, no card | `review-correctness` |
| tier L, with a card | `review-correctness`, `review-spec` |
| tier M or H (or `--passes` given) | all three |

Never fewer than the table says; more is allowed when the diff's shape
calls for it (a repo's own specialized reviewer runs **in addition**, never
instead).

With a card, run `"${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" rounds "$CARD"` before spawning: it prints
`round <n> of <cap>, uncounted <u> of <refresh>`. Among the stamps on this machine (kept 7 days) written since the
card's last commit on the default branch, `<n>` counts the panels that found a Blocker or an Important (against
`review.maxRounds`) and `<u>` the clean and notes-only ones (against `review.maxRefresh`); an `amend` is neither. An
escalation pickup (`ESCALATE-<id>`) always has a cap of 1. Exit 0: spawn the panel. Exit 3: the cap is reached; apply
the table in step 4 ("At the cap"), which may still call for one panel. Exit 4: hold the card (step 4) and spawn
nothing. Any other nonzero exit (not in a git repo, bad usage) means spawn no panel.

## 3. Spawn the panel — one `Agent` per pass, in parallel as the agent cap allows

Each pass is its own `Agent` call (`subagent_type: maxine-agents:review-<pass>`),
**all in the same message** so they run in parallel and never share a
context. Brief each with the artifact and nothing else, in this order
(LOOP102, prompt-cache-stable): the static
`${CLAUDE_PLUGIN_ROOT}/docs/reviewer-preamble.md` **first and byte-identical**
(read-only role, the contract, proof rule, scratch-path guards, no transcript
reads, report shape), then a per-review tail **last**. Write the tail to a
scratch file and assemble the prompt with
`"${CLAUDE_PLUGIN_ROOT}/scripts/spawn-brief.sh" reviewer --tail-file <tail>`.
The tail:

> Review `<card>` (or "an uncarded change"): base `<BASE>`, head `<HEAD>`
> (`<head7>`), cwd `<WT_pass>` is your own checkout of the head. Pass:
> `<pass>`. Risk verdict: `<the classify line>`. Card body / plan anchor
> path / declared touch-set: `<paths or "none">`.

Nothing per-review (head, card, verdict) goes before the preamble.

The passes count against `swarm.maxAgents` like every subagent
(`"${CLAUDE_PLUGIN_ROOT}/scripts/agent-cap.sh" show`: `cap` minus `live`
is the free slots). Spawn as many passes in that one message as slots
are free, and each remaining pass, same brief, as a slot frees; the
`guard-agent-cap.sh` hook denies a spawn past the cap.

Do NOT paste the implementer's summary, its transcript, or your own
opinion of the change into the brief — the value of the panel is that it
looks at the artifact cold.

## 4. Aggregate (judgment)

Leave the scratch worktrees: `review-stamp.sh write` removes the ones `make-review` made at the stamped head, and the worktree sweep (SessionStart, SubagentStop) removes any of them left once stale. Then:

1. Deduplicate across the reports; a defect two passes found independently
   is one finding with higher confidence.
2. Verify every Blocker's proof yourself — re-run the command or read the
   test — before acting on it (a reviewer told to find gaps will find
   some; the proof rule is what keeps that honest). At the cap, apply the
   table under "At the cap" below.
3. Decide with the contract's table: any Blocker → **rework**; Important →
   rework or an explicit accept with the reason; Notes ride the next push.
   After the first panel, run the gate green before any further panel.
4. **Stamp it**, every panel, before any rework starts, a BLOCK panel included:
   `write` accepts a BLOCK report, and `rounds` counts from the stamps. Save each pass's report **verbatim** to a scratch
   file (its first line is `## review-<pass> -- <card> @ <head7>`; the
   stamp refuses a report not bound to the head; save the text only through the
   Write tool, never inline in a shell string, since a report is untrusted
   model output and a quote or `$(...)` in it would run; if a shell route is
   unavoidable, use only a quoted heredoc whose delimiter does not appear in
   the text) and write the stamp:
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/review-stamp.sh" write --head "$HEAD" --base "$BASE" ${CARD:+--card "$CARD"} \
     --pass correctness=<f1> --pass security=<f2> --pass spec=<f3> \
     [--accepted "<pass>:<Ix>: <reason>" ...]
   ```
   (only the passes that ran; one `--accepted` per Important you
   explicitly accept, id matching a bullet in that pass's report). **This
   stamp is what `hooks/check-pre-pr.sh` (`gh pr create`) and
   `hooks/guard-risk-tier.sh` (`gh pr merge`) read** when `gate.prRequires`
   lists `review-clean`: no clean stamp for the head, no PR and no merge.
   A rework round that fixes only Importants does not need a new panel:
   `review-stamp.sh amend` (see the review contract).
5. Record it:
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/log-review-catch.sh" <ID> <impl-model> <tier> <catch_type> <severity> <rounds> "<what>" "<root_cause>" "<would_have_prevented>"
   ```
   (`clean-accept` for a clean panel), and carry the outcome into the
   receipt when you build it: `--check "review=blockers:<b>,important:<i>,notes:<n>,passes:<k>"`.
6. File a card only for a finding that the contract gives one (point 5 of the orchestrator's list).

### At the cap

The cap is reached when `rounds` exits 3, or when this panel was the last one `rounds` allowed. Exit 4 wins over exit 3:
a card at both caps is held, even with a Blocker open. When `rounds` prints a counted number above the cap, the one
panel after the cap has been used: an Important still open is accepted with a reason and filed as a card, a Blocker
goes to the Blocker row, and there is no further fix and panel. Find the card's state:

| State at the cap | Action | Who | Ends as |
|---|---|---|---|
| Blocker open | `review.onCap` `escalate` (default): one top-tier pickup through `escalate-card.sh`, with each open Blocker and its proof in the reason, which fixes the Blocker or cuts that part out of the change for a new card; its one panel decides (`rounds ESCALATE-<id>` has a cap of 1). `hold`: hold now. | Fresh top-tier agent | Merged; held if still blocked, with the blocked part filed as a smaller card |
| Important open | One fix, then one panel. An Important still open after it is accepted with a reason (`--accepted`) and filed as a card. | Implementer, reviewers, orchestrator | Merged, or the Blocker row |
| Only notes | Merge. | Orchestrator | Merged |
| No findings, head changed | `amend --rebased` when the change replays exactly; otherwise one panel. | Orchestrator, reviewers | Merged, or the row for what it finds |
| Gate red after a clean panel | Fix, run the gate, then the row above. At most `swarm.reworkRounds` fixes. | Implementer | Merged or held |

To hold: move the card to blocked, leave an open PR open and unmerged, comment on the card with the reason (each open
Blocker with its proof, when there is one), set its lane `escalated`, keep the WIP branch, and pull the next card. The
run summary lists a hold as a fact, not a question. `rounds` exit 4 holds the same way. A card with an open Blocker
never merges, whatever the setting. Never ask the owner for another round or to approve a hold. Only a one-way door,
such as a secret in the diff or deleting data, goes to the owner.

Print the aggregated verdict (one line), the Blockers and Importants with
their proofs, the note count, and what each pass retrieved.

## Relationship to siblings

- `/maxine-agents:arch-review` — the WINDOWED structural review on a cadence
  (layering, seams, drift across many merges). This panel is PER CHANGE.
- `/maxine-agents:pre-pr` step 2 and `/maxine-agents:orchestrate` step 5 call this
  panel; `/maxine-agents:swarm-pull` runs it per lane as lanes complete.
- `/maxine-agents:harvest-feedback` — the loop that turns what humans said in
  PR reviews into lessons; this panel's own repeated findings should end
  up there as mechanized guards.
