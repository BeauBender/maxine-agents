---
name: loop_git_stash_shared_across_worktrees
description: "git stash is ONE shared stack across every worktree of the same repo (they share .git) — a bare `stash pop` inside a worktree-agent can silently pop a DIFFERENT concurrent agent's entry."
metadata:
  tier: plugin
---

All worktrees that share one `.git` directory also share exactly one stash stack. There is no per-worktree isolation. If two agents are each working in their own linked worktree and both touch `git stash` at roughly the same time, a plain `git stash pop` in one of them can pop an entry that a *different* agent pushed — silently, with no conflict signal, if the popped files happen not to overlap with the popping agent's own changes.

**Why this matters for delegated/parallel work:** a worktree teardown with uncommitted changes present also creates an automatic stash-shaped entry (useful for recovery — see the incremental-commit lesson), which means the shared stack can already be accumulating entries from teardown alone, on top of anything an agent pushes deliberately. A bare `pop` in that environment is popping from a stack whose top entry you cannot be sure is yours.

**How to apply:**
- Agents working in an isolated worktree should avoid `git stash` entirely — commit a WIP checkpoint instead (see the incremental-commit lesson). A commit is namespaced to the agent's own branch; a stash entry is not namespaced to anything.
- If a stash operation is genuinely unavoidable, push with an identifying message (`git stash push -m "<tag>"`), locate your entry explicitly (`git stash list`), and apply it by reference (`git stash apply stash@{n}` or by the commit it created) — never a bare `pop`, which always targets the top of the shared stack regardless of who put it there.
- When recovering lost work after a worktree teardown, the same shared-stack property is the *recovery* mechanism: `git fsck --unreachable | grep "unreachable commit"` surfaces the "WIP on `<branch>`: `<sha>`" auto-entries; inspect with `git show <sha> --stat` before applying, since a single auto-stash can hold spillover from more than one concurrent agent's teardown.
