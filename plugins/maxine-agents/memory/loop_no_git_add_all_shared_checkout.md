---
name: loop_no_git_add_all_shared_checkout
description: "In a checkout shared by multiple sessions, `git add -A`/`git add .` sweeps THEIR uncommitted edits into YOUR commit. Stage explicit paths only."
metadata:
  tier: plugin
---

In a working tree that more than one session (or a torn-down agent worktree) can touch, never `git add -A` or `git add .` when committing.

**Why:** other sessions can leave uncommitted edits sitting in the same shared tree — a tracked-file edit (config, docs) or an untracked new file (a deliverable in progress). `git add -A` stages all of it into your commit indiscriminately. Observed in a consumer repo: shipping an unrelated fix, a broad `git add -A && git commit` swept another session's already-approved config change and an entire in-progress deliverable (a proposal doc plus several new cards) into the wrong PR, which then merged to main. The other session's work landed with no attribution and no separate review.

**How to apply:** stage the exact files you changed — `git add path/to/file1 path/to/file2 ...`. Before every commit in a shared checkout, run `git status` first and confirm only your intended files are staged. This is stricter than "assume a clean state before starting" — a worktree teardown or a concurrent session can spill uncommitted changes into the shared tree at any point, not just at session start.

Related: worktree-isolated agents committing on their own branch avoid this entirely (see the incremental-commit lesson) — the hazard is specific to the *shared* checkout, not to worktrees in general.
