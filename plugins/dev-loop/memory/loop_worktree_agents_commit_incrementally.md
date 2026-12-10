---
name: loop_worktree_agents_commit_incrementally
description: "Brief worktree-isolated subagents to commit (not push) after each step. Uncommitted work is lost when the worktree is torn down; committed work is pushed by the branch-push timer, so a branch missing from the remote is evidence about work only within that timer's limits."
metadata:
  tier: plugin
---

When delegating work to a subagent in an isolated worktree, tell it to **commit on its worktree branch — but not push, and not open a PR** (those stay with the parent for sequential merge ordering).

**Why:** a worktree can be torn down between when an agent finishes and when the parent consolidates its work. If the agent never committed, the branch still exists but points at the same commit it started from — the diff is gone. Observed in a consumer repo: several agents were briefed "do the work, I'll handle git sequentially"; the work was done cleanly but the worktrees were torn down first, and only a `git stash` auto-entry (created automatically by worktree teardown when uncommitted changes are present) made recovery possible. It was a near miss, not a guarantee.

**How to apply:** replace any "don't commit" instruction with *"commit your work on the worktree branch with a descriptive message; do not push or open a PR — the parent handles those sequentially."* A commit serializes work into git's object database, which survives a worktree-teardown race that an uncommitted working-tree diff does not.

**Quota corollary.** A parallel batch shares one token budget across every agent — expect a meaningful fraction to hit it mid-flight (see the quota-aware batching lesson). Brief *incremental* commits, not just an end-of-task commit: "commit after each logical step, not only at the end; don't squash." A quota cut then leaves behind partial-but-real commits instead of nothing.

**Pushing is the timer's job (LOOP116).** `hooks/ensure-branch-push.sh` keeps one `scripts/branch-push.sh` loop per clone; every `branchPush.intervalSeconds` (300) it pushes each worktree's feature branch with no model tokens, so nobody has to remember to. A plain push is tried first; a remote tip is replaced (with a lease, and a `replaced <old> with <new>` log line) only when it is exactly the tip the script itself last pushed for that branch; otherwise the branch reads `diverged` and is tried again when its local tip changes. The first tick of a clone only records baselines (work that predates the timer is not pushed), and a branch name that already exists on the remote is never adopted (`not-adopted`). Never force a diverged branch by hand: that is the one overwrite the design exists to prevent.

**Before reading "no branch on the remote" as "no work":** run `branch-push.sh status` and `check` in the clone that holds the worktrees. Absence is evidence only when the work is older than twice the interval, the branch is not `diverged` and not recording a failure class (`auth`, `network`, `timeout`, `hook`, `rejected`), and the work was committed. A claim made on another machine is outside this clone's reach.

**Recovery, in order:** (1) if the worktree directory still exists on disk, `cd` in, `git status`, commit what's there. (2) If it's gone, `git fsck --unreachable | grep "unreachable commit"` — a worktree torn down with uncommitted changes leaves a `git stash`-shaped auto-commit ("WIP on `<branch>`: `<sha>`"); inspect with `git show <sha> --stat` and recover via `git stash apply <sha>` from a fresh branch. (3) Check the parent/shared checkout for spillover (`git status` — files you didn't touch showing as modified means a teardown spilled into it). (4) Validate recovered work before shipping it — it was never run through the gate in its final form.
