---
name: loop_a_handoff_publishes_before_it_posts
description: "A handoff, park or session stop must put every branch it names (and every worktree branch holding the session's commits) on the remote BEFORE the note is posted; a branch name in a comment is not a backup."
metadata:
  tier: plugin
---

**What happened.** An orchestrator parked two gated batches at the owner's "stop pulling and prepare to exit" and posted handoff comments naming the branches. Neither branch was on the remote: the work existed only on one machine's disk, and the comments pointed at nothing a colleague or a fresh session could fetch. The periodic branch-push timer (LOOP116) narrows that window but cannot close it at the moment of handoff.

**The rule.** Publishing comes first, posting second, and the post carries the proof. Before any handoff, park or stop, run `scripts/branch-push.sh final --worktrees <branch>...` (or let the path do it: `kanban-recovery.sh handoff`, `escalate-card.sh`, `handoff-note.sh`, `pull-mode.sh off` all call it). It pushes with a plain push, never the default or a protected branch, never forced; a non-fast-forward is reported, not overwritten. When it prints `refused:` lines (each names the branch and the unpushed commit count), post nothing and fix them first. When it succeeds, paste the `url=` and `compare=` links into the note: a reader should click, not reconstruct.

**How to apply.** Never post a branch name you have not seen on the remote. Do not work around a refusal by forcing; a diverged branch means somebody else's commits are there, so merge or rebase and push it yourself. A branch the owner keeps local on purpose goes in `branchPush.localOnly`: it is then named in the note as not pushed, and the Stop hook stops listing it as a problem. The Stop hook lists `unpushed: <branch> +N` on every stop and, in pull-mode on, refuses the stop until they are published; that is a backstop, not the plan.
