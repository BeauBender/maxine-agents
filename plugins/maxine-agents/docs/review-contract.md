# Review contract — the multi-reviewer, proof-of-finding review

The contract every maxine-agents reviewer pass follows (FSD audit,
`docs/reviews/2026-09-27-fsd-audit.md`, rubric rows 3 and 4). Three narrow
reviewers examine a change from different angles, each in a fresh context
that never sees the author's transcript, each unable to write, approve or
merge, each required to PROVE a finding before it counts. The orchestrator
owns accept / rework / escalate; the reviewers only inform it.

## Who reviews

| Pass | Agent | Mandate |
|---|---|---|
| correctness | `agents/review-correctness.md` | Behavior breaks, wrong logic, unhandled failure paths, races, tests that do not test what they claim, exit codes and error paths that lie. |
| security | `agents/review-security.md` | Trust boundaries: new `eval`/exec of config- or content-sourced strings, secrets, injection, fail-open paths, privilege or tenant leaks, unbounded waits, new state that can dirty a consumer tree. |
| spec | `agents/review-spec.md` | Compliance to the card and its plan anchor: acceptance criteria met, scope respected (touch-set, NOT-to-touch list), the gate actually run, docs/contracts (config-spec, schemas, README tables, CHANGELOG) updated where the repo requires it, the risk tier not raised silently, and -- when `gate.coverage.command` is set and the configured floor is not null (LOOP127) -- coverage not lowered (the head's coverage stamp at or above `gate.coverage.floor`, the floor itself not lowered in the diff, nor the command emptied or the scope narrowed) and the floor ratcheted when the stamped total exceeds it by more than `gate.coverage.ratchetStep`. |

Every pass runs as its own `Agent` invocation, in parallel as far as the agent
cap allows and the rest as slots free — never one agent wearing three hats (shared blind spots are the failure
mode). A tier-L diff with no card gets the correctness pass alone; a card
adds the spec pass; tier M/H always gets all three. Never downgrade the
reviewer model below the orchestrator's own (`model: inherit`) to save
tokens: the published measurement is that a cheaper reviewer lost most of
the gain.

## What a reviewer receives

Only the artifact — never the author's reasoning:

- the diff, by ref: `git diff <base>...<head>` (base is `origin/main`,
  head the lane branch or a sha), plus a checkout of `<head>` as the cwd
  (a detached scratch worktree per pass from `worktree-sweep.sh make-review
  <pass> <head>`, never the lane's live worktree -- LOOP175) so proofs can be
  RUN; nobody removes it by hand: `review-stamp.sh write` removes the ones at
  the stamped head and the worktree sweep removes any left once stale;
- the card (`kanban.sh show <id>`) and its `Plan anchor:` doc when it has
  one; the declared touch-set (`swarm-touchset.sh extract <id>`);
- the risk verdict (`risk-tier.sh classify --base <base> --head <head>
  --card <id>`) — tier, reasons, secrets count;
- what past incidents and lessons to retrieve (below).

## Retrieval before reading the diff

A reviewer that has not looked at what went wrong before reviews from
scratch every time. Before the first line of the diff, each pass runs:

```bash
git diff --name-only <base>...<head>                       # the touched paths
grep -F -f <(basenames of touched paths) .claude/.review-catches.jsonl   # past catches on these files
grep -il "<subsystem words>" docs/reviews/*.md               # prior architecture findings (AR-##)
cat .claude/memory/MEMORY.md                                  # repo lessons (tier a)
```

(process substitution is shown for brevity; use a temp file in bash 3.2)
plus the plugin's tier-b index the SessionStart hook already printed. Cite
what was consulted in the report's `Retrieval:` line — "no prior incident
on these paths" is a valid, useful answer.

## Proof of finding

A finding counts only with a proof attached, one of:

- **a failing test** — the test body, written into the report (the
  reviewer cannot write the tree), that fails on `<head>` for the stated
  reason;
- **a reproduction command** — run on the head checkout, with the observed
  output quoted;
- **a traced path** — `file:line` → `file:line` through the code, naming
  the exact input that reaches the bad state.

An observation on the change without one of these is a **Note**, never a
Blocker or an Important; unproven observations are counted and dropped.

## Severity vocabulary (fixed, small)

| Severity | Reserved for | What the orchestrator does |
|---|---|---|
| **Blocker** | A behavior break, data or secret exposure, a trust-boundary breach, a policy breach (a skipped gate, a weakened invariant, an unreviewed H-tier surface) — proven. | Rework. Never accept. |
| **Important** | A proven defect that will bite but is not a break today: a wrong error path, a missing test for new logic, a contract drift (doc says X, code does Y). | Rework, or an explicit accept with the reason written into the receipt (`--check review=accepted-important:<n>`). |
| **Note** | Everything else worth a line: style with a reason, a smell, a suggestion. **At most five reported**; the rest are counted, not listed. | Carry into the next push that already touches those files. Never a reason to hold a merge. |

An **older fault** (`O1`, `O2`, under `### Older faults`) is one the change neither made nor made worse: give it a proof like any finding. It is never a Note and leaves the verdict as it is; without a proof, drop it and count it as unproven.

Generated files and anything a deterministic gate already proves (lint,
formatting, shellcheck, the tests-green stamp) are out of scope.

## What a reviewer never does

Structurally (the `tools:` list removes Edit/Write, and
`hooks/deny-reviewer-mutation.sh`, registered in the plugin's `hooks/hooks.json`,
blocks the Bash side of a call whose payload `agent_type` names a reviewer or the
plan critic), and by contract. The
hook parses the command line only: it denies the write verbs above, a
redirect outside scratch, and, since LOOP220, any file verb (`rm`, `mv`,
`cp`, `ln`, `truncate`, `chmod`, ...) aimed at a `/dev/*` path; only `>` /
`>>` (or `tee`, or a read-write `<>`) into `/dev/null`, `/dev/stdout`, `/dev/stderr` and `/dev/fd/N`
stays allowed. Every non-flag argument of a file verb is judged, sources included
(a link makes a source a write path); only a redirect word in the argument list
(`2>/dev/null`, `>f`, `< f`) is skipped, since its target is checked by the redirect
scan. A `..` segment is never scratch however it is quoted, fd-numbered and `&>`
redirects are checked like `>`, and a verb behind `env`/`sudo`/`nice`/`command`/
`nohup`/`time` is seen (LOOP221). It cannot see inside a script: an `rm` buried in a mutated copy the
reviewer then runs is caught only by the read-before-run rule below. It
likewise cannot see `sh -c` / `bash -c` strings, `xargs`, `find -delete`,
`unlink`, `shred`, `mknod` or interpreter one-liners (`python3 -c`,
`perl -e`), so the read-before-run rule remains the main defence.

- never edits the tree, commits, pushes, rebases or switches branches;
- never merges, approves (`gh pr review`), comments on, or labels a PR;
- never moves a card, claims, releases, escalates, or files a card —
  findings that deserve a card go in the report; the orchestrator files;
- never reads the author's transcript or a `tasks/*.output` file;
- never removes, moves, replaces, truncates or chmods a path outside its
  private `$TMPDIR` (system paths such as `/dev/null`, `/dev/*`, `/etc/*`
  above all); writing INTO `/dev/null` with `>` is fine. A mutation that
  points a variable at a system path which later code may `rm`/`mv` must be
  rejected before it runs: the reviewer reads every `rm`, `mv` and redirect
  target a mutated copy can reach first (LOOP220: a revert proof once
  deleted the container's `/dev/null` as root);
- every command that relies on a private `$TMPDIR` exports it on the same command line (`T=$(mktemp -d) && export TMPDIR=$T && ...`, or the prefix form `TMPDIR=$T cmd`; a bare `TMPDIR=$T` does not reach child processes);
  it never assumes a TMPDIR from an earlier call, because shell state does not carry over between tool calls
  (LOOP221: a repro set `TMPDIR` in one call, the next call had it unset, and `mkdir -p "$TMPDIR/x"` created
  a world-writable directory at the filesystem root);
- never spawns further agents.

If a reviewer finds itself needing any of these to make its point, the
point goes into the report as text (a diff, a test, a command) instead.

## Report shape (every pass, verbatim headings)

```markdown
## review-<pass> -- <card> @ <head7>
Verdict: BLOCK | ACCEPT-WITH-FINDINGS | CLEAN
### Blockers
- B1 <title> -- <file:line> -- Proof: <test | command + output | trace> -- Fix: <one line>
### Important
- I1 ...
### Older faults
- O1 <title> -- <file:line> -- Proof: <as above> -- Fix: <one line>
### Notes (max 5)
- N1 ...
Counted: <n> notes total, <m> unproven observations dropped
Retrieval: <what was consulted; hits or "no prior incident on these paths">
Coverage: <what was read and run; what could not be run and why>
```

## What the orchestrator does with three reports

1. Deduplicate across passes (the same defect found twice is one finding,
   higher confidence).
2. Any Blocker → rework (`SendMessage` the implementer with the proofs);
   bounded by `swarm.reworkRounds` fix rounds per panel; `review.maxRounds` bounds the panels with
   findings per card (`review-stamp.sh rounds <card>`; an `amend` is not one). At the cap, the table in
   /maxine-agents:review step 4 decides. A card with an open Blocker is never merged.
3. Important → rework, or accept with the reason recorded in the receipt.
4. Log one `log-review-catch.sh` row per reviewed card (clean accepts
   included) and pass the review outcome into the receipt:
   `receipt.sh build <id> ... --check "review=blockers:<b>,important:<i>,notes:<n>,passes:<k>"`.
5. **Which findings get a card.** Only the heading that holds the finding decides: an older fault gets one; a Blocker or
   an Important is fixed in this change, and gets one only when `review-stamp.sh rounds <card>` allows no further round;
   a Note gets none, the pull request holds its text. File it with `file-card.sh --origin review --finding
   <pass>:<id>@<head>`; `--override "<reason>"` files a refused one (`review.findingDoor`: `docs/config-spec.md`).
6. Name each older fault of an earlier panel that is still open (its report is in `.claude/.pr-checks/reviews/`)
   in the next panel's brief, and that panel repeats it: only the reports of the stamped head reach the receipt.

## Output: the review stamp

The panel's durable output is a **review stamp**, written by
`scripts/review-stamp.sh write` as the last act of `/maxine-agents:review`
(the orchestrator, never a reviewer). It lives in the main checkout:
`.claude/.pr-checks/review-<head-sha>.json`, with each pass's report saved
at `.claude/.pr-checks/reviews/<head-sha>-<pass>.md` (both gitignored), word for word: only white
space at the end of a line or of the text, empty lines before its first line, NUL bytes and an indentation that all its
lines share are taken off.

Fields: `head`, `base`, `card`, `ts`, `plugin_version`, `passes[]` (per
pass: `name`, `verdict`, `blockers`, `important`, `notes`, `older` (older
faults, never an open finding), `report`, `sha256` of the saved report, `source`: `handed-in`, `not-matched` or
`unknown`, see `review.reportSource` in `docs/config-spec.md`; a stamp without it reads as `unknown`), for a card whose fix shows
its search for the same fault elsewhere `places` (`rows`, the counts `fixed`, `safe`, `test`, `card`, `not_checked` and `open`,
`searched`: `false` when the search was not run again for this head, `report` and `sha256` of the list) or `no_search` (the
reason given for having none; see `review.samePlaces` in `docs/config-spec.md`), `tier`, `fork` (see the amend rule), `dfork`
(the head's fork from the default branch, LOOP204), `dtip` (LOOP156: the
default branch's tip at write, plus each earlier recorded tip an amend found
it no longer contains, space-separated; a stamp without it still checks),
`accepted[]` (the raw
`<pass>:<Ix>: <reason>` strings), `blockers_open`, `important_open`
(Importants minus accepted ones; an accepted id that matches no Important
in that pass's report is rejected). A report is bound to its head: its
first line must end `@ <head7>`, so a report from another head cannot be
stamped. Under `### Older faults` stands `none`, or `- O<n>` items with a proof
each; text there that belongs to no item is refused, and its line named. So is an `O<n>` item behind a `# ` or closing
line (`Counted:`, `Retrieval:`, `Coverage:`) that ended the section.

Readers: `hooks/check-pre-pr.sh` (`gh pr create`) and
`hooks/guard-risk-tier.sh` (`gh pr merge`, in every `risk.gate` mode but
`off`) call `review-stamp.sh check`, active when `gate.prRequires` lists
`review-clean`. It passes only for a stamp on exactly the head (or on a
doc-only ancestor, the tests-green grace) whose recorded reports still
hash-match, that covers the passes the tier requires (L: correctness, plus
spec with a card; M/H: all three), with no open Blocker and no unaccepted
Important, and whose recorded `fork` has not moved (see the fork point below). `receipt.sh` quotes the stamp in the
Checks row and prints every older fault and Note below the table (`review-stamp.sh show --head <sha> --findings`),
or one line that says the head has no stamp. The counts of `places` stand there too, with the search and its paths, or the
reason in `no_search`, only when the repository is known to be private. Unless the repository is known to be private, the receipt only counts the
security pass's items and names the command that prints them. For a head the queue built on another lane waiting for
CI, which has none yet, it prints those of the reviewed commit and names it (`receipt.sh build --reviewed-head <sha>`).

The tier is the HIGHER of the tier recorded in the stamp at `write` time
(`tier` field) and a fresh classification at check time, so repointing
`origin/HEAD` or passing another base cannot lower it; a base that does not
resolve, or a diff `risk-tier.sh` cannot classify, is tier H. Stamps
(`review-<sha>.json`) are pruned after 7 days by `write`; the saved reports
live under `.claude/.pr-checks/reviews/` and are pruned only once their stamp
is gone (`amend` re-copies the reports it carries to the new head's name).
The list of places with the same fault stands beside them as `<head>-places.tsv`. Its answers are written by
hand and before the stamp, so it has rules of its own: `write` prunes it once it is older than 7 days, has no
stamp and the branch it was made on is gone (a list made on no branch goes without that last condition). When
answers cannot be taken over into a new list of a head, the list as it was is kept as `<head>-places.tsv.old`,
further copies as `.old2`, `.old3` and so on, and the copies are pruned with it. A damaged list is named and left as it is, and the stamp is written without it.

**The amend rule.** A rework round that fixed only Importants carries the
stamp forward with `review-stamp.sh amend --head <new> --from <old>
--accepted "<pass>:<Ix>: fixed in <sha7> | <reason>"` (the new stamp
records `amended_from` and the `git diff --shortstat`). `amend` refuses a
stamp with `blockers_open > 0`: a BLOCK verdict needs a fresh panel on the
new head. Both forms of `amend` take the branch's newest list of places along and look at its answers again (`searched` is
`false`, since the search is not run), or the reason in `no_search`; with `review.samePlaces` `off` they take neither. Each refusal of `amend` also names the passes that the change at the new
head needs and prints the `write` line for their reports. For a card reviewed against a parent, called without
`--base`, that line has the base its stamp records, or `BASE-SHA` once the parent is merged or no longer under the head.
A reason in `no_search` stands in that line too.

**The fork point.** `write` records `fork`, the merge-base of the head and
the base the panel reviewed against. A rework `amend` moves it to the new
head's merge-base when the old fork is an ancestor of that (a rework that
merged the default branch), and refuses otherwise (LOOP155). `check` refuses
a stamp whose recorded fork is not an ancestor of the head's merge-base with
the default branch ("fork moved"): the default branch was rewritten at or
before the reviewed fork, and the head's diff can re-add what the rewrite
purged. With no resolvable default branch, a stamp that records a fork does
not check clean. A rewrite of commits after the fork keeps the fork, so
`check` (the doc-only ancestor grace included) and both `amend` forms also
refuse a head that reaches purged history ("purged history", LOOP156): a
commit that a tip the default branch once had reaches and its current tip
does not, brought back by merging a stale ref (a local branch not updated
since the rewrite). "Once had" is read from two places: the stamp's `dtip`,
which needs no reflog and covers a later rewrite of commits the default
branch held when the stamp was written or last amended, and the
default ref's reflog, both its new and its old column (a fresh clone logs
no entry for its clone-time tip; the first fetch after a rewrite logs it as
the old value). A `dtip` token that is not a 40- or 64-hex commit id
refuses, as a bad reflog line does. The purged set is empty unless the default branch was
rewritten, so merging the advanced default branch, a stacked parent's branch
or unpushed local commits is unaffected. A reflog line that is not a commit
id, or a git that fails while computing the set, refuses. A fresh review
does not clear the refusal: `check` refuses whatever the stamp says, so the
lane must be rebuilt on the default branch (new commits that do not reach
the purged ones). Limits: the rule matches commit ids, not content (a
cherry-pick or a hand copy of purged content passes, as any edit would);
for a rewrite before the review, for a commit that landed on the default
branch after the stamp was written or last amended and was purged later,
and for a stamp without `dtip`, the reflog is the only evidence, and it is gone when the clone never held the purged
tip, when `core.logAllRefUpdates` is false, when the tracking ref was
deleted and fetched again (its reflog goes with it), or once gc expires the
entries: `gc.reflogExpireUnreachable`, 30 days by default, counted from the
fetch that logged them. Repointing `origin/HEAD` with `git remote set-head`
changes which ref is read, as it does for the fork leg (a local, hostile
action, outside what the stamp guards). **A stacked card** (LOOP204, `docs/plans/stacked-prs.md` D4) is
written with `--base <its parent's branch>`, so its fork is the parent's tip.
`check`, a rework `amend` and `amend --rebased` then take the same `--base`:
the fork leg, the replay and the "sits on the tip" rule are measured against
the parent's branch, while union-merge attributes are still read from the
default branch. Without `--base` every one of them measures against the default
branch, as before. For a stamp that records a fork, a non-default `--base`
must be a real open parent: it may not be
on the default branch already, and may not contain the head. `write` also records
`dfork`, the head's fork from the default branch, and every non-default `--base`
path requires it to still be an ancestor of the head's merge-base with the default
branch. So a `--base` of the caller's choosing can never hide a rewrite of the
default branch (the LOOP155 rule), and a stamp without `dfork` fails closed there.
guard-risk-tier passes the default branch. check-pre-pr passes `refs/remotes/origin/<b>`
for `gh pr create --base <b>` only when <b> is the head of exactly one open PR on
origin (a stacked parent, LOOP203), and the default branch otherwise. `amend --rebased` with a non-default `--base` also needs the head to sit on
that base's tip (a stacked child is rebased onto its parent). `amend --rebased`
(LOOP136) carries a clean stamp across a rebase when the old change replays
onto the new base as exactly the new head's tree (a union-merged file, one the
default branch's `.gitattributes` marks `merge=union` such as `CHANGELOG.md`,
is compared as a line multiset, same lines, same counts and same mode on both
sides, because `git merge` and `git merge-tree` order union entries
differently; the attribute is read from the default branch's tree with the
global and system attributes files off, and the file must also be doc-only
(`gate.docOnlyGlobs`), which backstops `.git/info/attributes`, the one source
that cannot be switched off; every other path must be byte-identical and a
refusal names the first such path), carries a replay whose only conflict is
the `version` line of a `.claude-plugin/plugin.json`, when the change left
that line alone and the new base changed it: the line is resolved to the new
base's value, and the new head must still equal that replay (LOOP565; the
stamp's `amend_diffstat` names the manifests). Any other conflict refuses.
This needs git 2.45 or later; an older git refuses as before. It also refuses when the
recorded fork point moved, which means the default branch was rewritten.
After a rewrite, `amend --rebased --old-base <fork>` (LOOP150) carries it only
when `<fork>` is the recorded fork, the new head sits on the current default
tip, and the branch patch is byte-identical (diff config pinned, blob ids
dropped). A stamp written before LOOP150 has no `fork`; one that no amend has
carried derives it from its base sha, any other needs a fresh panel.

## Honest limits

- The stamp stops forgetting, not a hostile session. The cheapest
  circumvention: an orchestrator can write three two-line `Verdict: CLEAN`
  reports itself and call `review-stamp.sh write`. `write` does compare each
  report with the checksums of the reports that agents of the type `review-<pass>` handed in on this machine, so a report that
  was shortened, merged or written from memory shows as `not-matched` (`review.reportSource: block`
  refuses it). That is no proof: a session that means to deceive can write the record itself or have such an agent
  hand in the text, and `unknown`, which `block` does not refuse, says only that there is no record: a reviewer that
  was started as a general agent leaves none that counts. Only branch protection
  and required checks stop a hostile writer.
- Grace path 2 of the tests-green gate (a whole-branch doc-only diff
  accepted without any stamp) is deliberately **not** offered for review
  stamps: only the doc-only-ancestor grace (a stamp on an ancestor, every
  later commit doc-only) applies. A branch with no stamp at all is
  unreviewed, whatever it touches.

- Separation of duties here is as strong as the harness makes it: tool
  lists and the reviewer guard hook stop a well-behaved reviewer; only branch
  protection and required checks stop a hostile one (readiness G4 probes
  for them; the receipt records `branch_protection: unknown`). The guard
  matches command text, so it is a deny list, not a sandbox: `git --no-pager
  push`, an absolute path to git (`/usr/bin/git push`) and a subshell or group
  (`(git push)`) get past it, as does a command inside an `sh -c` string or a
  script.
- The reviewers see the artifact, not the intent behind it; a card with
  no acceptance criteria gives the spec pass nothing to check against —
  that is a finding about the card.
- Three parallel passes cost roughly a third more tokens per accepted
  change. The published trade is +6 % accuracy for +32 % tokens; scale the
  panel by tier (above), not by mood.
