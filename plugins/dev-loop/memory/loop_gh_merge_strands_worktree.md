---
name: loop_gh_merge_strands_worktree
description: "Merging a PR with --delete-branch, when that branch is checked out in a live worktree, moves the branchless worktree onto `main` and blocks the NEXT worktree's local merge step."
metadata:
  tier: plugin
---

In a multi-worktree workflow, `gh pr merge <N> --squash --delete-branch` does its remote merge first, then a local cleanup step (fast-forward local trunk, delete the local branch). Two failure modes follow from that ordering:

1. **Merging a worktree's own PR with `--delete-branch`** deletes that branch, but the worktree directory itself still exists — so git moves the now-branchless worktree onto the trunk branch (it shows as `[main]` in `git worktree list`). That worktree now "owns" the local trunk ref.
2. **The next `gh pr merge` from a *different* worktree** then fails its local step with an error like `'main' is already used by worktree at <path>` — because gh wants to touch local trunk, but the stranded worktree from step 1 holds it. **The remote merge itself still succeeded** — only gh's local bookkeeping failed. Don't re-run the merge; verify remote state first, then clean up.

**How to apply:** before merging a worktree's own PR, prefer to `git worktree remove <path>` first (the work is already pushed), *then* merge — this avoids the strand entirely. If you're already past that point and see the "already used by worktree" error: (a) confirm the PR actually merged on the remote (check its state via the hosting API, don't trust local state), (b) `git worktree remove` the stranded worktree(s) to free trunk, (c) a squash-merged local branch will refuse a safe delete (it looks unmerged to git even though it's merged as a squash) — force-delete only after confirming the remote trunk's HEAD is that squash commit. Leave any *other* session's worktrees untouched.

**Session-pinned variant — when "remove first" is impossible.** If the *current* session's own working directory is the worktree being merged (it was launched with that worktree as its primary directory), you cannot remove the worktree out from under yourself, and a generic "exit worktree" helper is a no-op for a worktree the session didn't create itself. In that case, **merge without `--delete-branch`** — no branch deletion means no branchless-worktree-on-trunk strand, full stop. The leftover remote branch is then cleaned up later by the repo's own automatic branch-deletion setting or a housekeeping pass. Do not attempt to remove the worktree you're currently standing in.
