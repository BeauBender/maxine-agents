---
name: loop_merged_tree_is_the_tested_tree
description: "The merge guard's invariant is that the merged tree is the tested tree; main being an ancestor of the head is only one proof of it. A head that already holds everything main has needs no new rebase, gate or CI run, and after a squash the merged tree is compared to the tested one."
metadata:
  tier: plugin
---

Judge a merge by the tree it lands, not by the shape of the history. The tree that lands must be the tree the gate proved green.

**Why:** with several lanes ready, every merge to main made every other ready lane "behind": main was no longer an ancestor of its head, so each lane merged main again, ran the full gate again and ran CI again, although main's new commit was a squash of changes the head already held and merging it changed nothing. On one consumer that cost about 2.5 full gates per merge, one merge every 53 minutes, and 15 of 33 PR CI runs cancelled by a re-push mid-run. Ancestry of main is a sufficient proxy for "the merged tree is the tested tree", not the invariant itself.

**How to apply:**
- A head is current when `git merge-tree --write-tree <main> <head>` exits 0 and prints the head's own tree: merging main into it changes nothing. Every other outcome (a conflict, an error, an unreadable or a different tree, unrelated histories) is not current and fails closed.
- A current head keeps its gate stamp and its pushed tip: no rebase, no new gate run, no push.
- The proxy can still be wrong at merge time (main moves between the check and the merge), so after a squash compare the squash commit's tree to the tested head's. A mismatch, or a squash that cannot be read, finishes nothing: check main's tree, gate it, then finish the card by hand.
- A drift allowance (paths main may change without making a head stale, such as a memory sync landing between the check and the squash) is the one difference the comparison tolerates; read the squash once more after a short pause before calling it a mismatch.
- A head built on top of lanes still waiting on CI passes every tree test while they are unmerged (main is still its ancestor), and merging it would land their commits too: record what such a head carries, and merge it, or hold it for a person, only once main holds every lane under it; rebuild it from its own tip when one of them leaves without merging.
