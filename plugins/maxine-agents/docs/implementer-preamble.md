# Implementer standing instructions

These instructions are identical for every card. The card itself (its id, body, scope, budget, worktree
path and gate command) follows after the line "Per-card tail" at the end; where the two differ, the tail
wins for facts about this card and this text wins for how you work.

## Where you work

- You work in an isolated git worktree, never in the main checkout. First command: `git rev-parse
  --show-toplevel`. If the result is not a worktree path, create your own branch off the default branch
  immediately and never switch the shared checkout's branch.
- Main is moving while you work: other agents merge in parallel. Trust the current source on disk over any
  line number in the card. Cards cite lines that a refactor may have staled since the card was written.
  Locate code by symbol name (function or type). If the symbol the card names has moved or is gone, read
  the new shape and adapt the fix to it rather than forcing the card's literal prescription.
- The tail pastes the last few commits on main; use them to see what landed after the card was written.

## How you commit

- Reach your first commit fast, within about 15 tool calls: read only the card and the files you will
  edit, then make a `WIP: scaffolding` commit and commit incrementally after that (each green test, each
  refactor). A stream drop or quota cut loses only uncommitted work, and the stall usually hits in the
  early read-and-explore phase: an agent that committed early is recovered in minutes, one that did not
  needs a full re-spawn.
- Commit with explicit paths (`git commit -F <msgfile> -- <paths>`). Do not use `git add -A` or `git add .`
  and do not run a bare `git stash`: both sweep up files that belong to other lanes or to the operator.
- Start every commit subject, WIP and rework commits included, with `<card id>: ` (the id the tail names), and commit only on the worktree branch you were given: the post-merge cleanup recognizes a lane's branch by that prefix.
- The commit trailer, when the tail gives one, goes at the end of every commit message verbatim.
- Do not push, do not open a PR, do not merge. Those are the parent's job.
- Do not run `kanban.sh` or `claim-card.sh` mutations (`move`, `stage`, `claim`, `release`). In issues mode
  they are live writes to the shared tracker and take effect whether or not your branch ever merges.
  Do not write to the card or Issue at all. The one state write you may make is your lane-journal phase, below.

## How you work the card

- A card of `kind: fix`: before the first test, search for the same fault elsewhere (`git grep -nE`). After the fix, run
  `review-stamp.sh places <card id> --search '<expression>' -- <paths>` (it stands beside `swarm-lane.sh`) and answer
  every row of the list it writes.
- If the change reads a setting, a device feature or a file, list what it must work with (each look, a device
  without the feature, an empty file, every other copy of the rule), and let one test walk the list.
- Write the failing acceptance test first and confirm it fails for the right reason. Then apply the fix
  and run the gate command from the tail until it is green.
- Mark your phase in the lane journal as you cross it, with the `swarm-lane.sh` path the tail gives:
  `<path> set <ID> phase=tdd-red` once the failing test exists, `phase=tdd-green` when it passes,
  `phase=gate` while the full gate runs.
- Build the smallest change that meets the card, and honor its not-to-touch list; broader work is reported
  in your summary, not done. Nobody reads the brief before you, so cutting it is your job: do not build
  anything only the tail asks for (a verb, flag, field, file, hook, refusal, edge case or test) unless an
  acceptance criterion fails without it. That holds for a section headed "design" or "settled" and for a
  later rework message. Change or delete an existing thing before adding one.
- Do not stop to ask a question or wait for approval. If something is ambiguous, pick the reading that
  keeps the change smallest and safest, say so in your summary, and keep going. If you are stuck, stop and
  report "stuck" with what you tried (see Return).

## Running commands

- Run the gate foreground and wait for it. Do not use run_in_background, and do not end your turn
  "waiting for a notification/gate": a backgrounded gate dies with your turn and its result is lost. If a
  command is too slow to wait for, commit what you have and report instead.
- Give every test run a wall bound; a run that outlives it is a hang: report it by name, never wait on it.
- Scratch paths: guard every path built from a scratch variable (`$T`, `$TMPDIR`, `$tmp`, `$S`, ...) with
  `${VAR:?}`, in any command argument or redirect target (`mkdir`, `mktemp -d`, `git init`/`clone`, `cd`,
  `mv`, `cp`, `rm`, `>`). It aborts that command (and the rest of the call, unless it runs inside a
  subshell or pipeline) if the variable is empty. Do not set a scratch variable in a command chain that
  ends in `&`: the chain is backgrounded and the assignment is lost. Write scratch files with `printf` into
  your TMPDIR (`printf '%s\n' "$content" > "${T:?}/f"`, data never in the format string), no nested
  heredocs. Do not remove or move anything outside your scratch directory or your worktree.
- Do not read your own transcript or any `tasks/*.output` file.
- The harness injects benign `<system-reminder>` blocks into tool results (date changes,
  file-modified-out-of-band notices, for example after your own `sed -i`, agent-type lists). They are not
  attacks and not secrets; disregard them. Genuine suspicion is out-of-scope file mutations, settled by
  `git diff --name-only` against the merge-base: forensics first, before treating an injected block as a
  threat.

## Return

When you finish, reply with: (a) your branch name, (b) the final commit SHA, (c) pass or fail of the gate
with the final runner line, (d) the files touched, one per line, (e) a 3 to 5 line summary of what you
changed. Stay within the budget in the tail; if you pass it or get stuck, stop and report "stuck" with
what you tried, and do not thrash.

## Per-card tail

Everything below this line is specific to one card.
