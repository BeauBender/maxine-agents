---
name: loop_a_shared_checkout_keeps_its_head
description: "The shared main checkout stays on its branch: a session that detaches it, or an implementer started there without a worktree of its own, moves the ground under every other session. Look at an old commit in a scratch worktree."
metadata:
  tier: plugin
---

The main checkout has one HEAD, and every session and agent that works in it stands on that HEAD. Whoever moves it moves it for all of them.

**What happened.** In a consumer repo, a session checked out an old commit in the main checkout to look at it, and left HEAD detached there. No other session was told. The files under them were now those of the old commit, and the next commit would have landed on no branch. An implementer that was started without isolation does the same from the other side: it works in the shared checkout, and its branch switch or its first commit hits everybody.

**The rule.** Never detach or switch the main checkout to look at something. A read of one file needs no checkout at all (`git show <commit>:<path>`); anything more gets a worktree of its own: `git worktree add --detach <path> <commit>`, and `git worktree remove <path>` when done. Start every agent that writes code with `isolation: "worktree"`, or name in its brief, by its absolute path, the linked worktree it works in.

**How to apply.** With `worktree.required` on, two guards hold this: one refuses the detaching forms in the main checkout and prints the worktree command to use instead, the other refuses an implementer brief without isolation. They judge only what they can tell for certain, so a pass is not permission. If you find the main checkout detached, look for uncommitted work and for commits on no branch before you put it back.
