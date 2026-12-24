---
name: loop_a_lane_belongs_to_its_claim_holder
description: "Before a spawn, a move to in-progress, a queue add or a push, ask who holds the card's claim and whose commits are on its branch, and ask again after every long step: the answer can change while a gate runs."
metadata:
  tier: plugin
---

Two sessions that work one backlog collide where a step trusts an answer from earlier. One session started an agent on a branch another session was working on, and hours of work were thrown away. One session merged a card while another still held its claim. Only the claim itself had looked at who held the card; the steps after it assumed nothing had changed.

**The rule.** The card belongs to the holder of its live claim, and the branch to whoever put the last commit on it. Both are read from the remote, at the step that acts on them, never remembered.

**How to apply:**
- Before a spawn, a move to in-progress, a queue add or a push, run `claim-card.sh guard <id> [<branch>]`. Exit 0: go on. `19`: another session holds the card, or its commit is the branch's head. `14`: it cannot be read, which is not a yes.
- Ask again after every long step. A gate runs for an hour, a CI wait for longer, and the claim or the branch can change hands meanwhile. The queue asks once more directly before it pushes and before it merges.
- The answer is about now, and what you are about to push was built earlier. A commit taken into the local branch while the gate ran counts as yours, but it is not in the head that passed the gate: compare the branch with the tip the run was built from, and start again when it moved.
- Lease every push and every delete on the exact sha you judged. A plain `--force-with-lease` compares with the remote-tracking ref, and any fetch moves that ref to the commit you have not looked at.
- A fetch is no evidence that a commit is yours. Your own pushes are: record a rewritten head before you push it, because a connection that drops after the remote took it leaves nothing else to say so.
- To carry on the work of a session that is gone, first keep its commit: fetch it, bring it into the local branch, ask again. `--adopt` goes on without it and says so in the record.
- "Cannot tell" stops the step but is never reported as "held by another", and a session's own earlier claim is not a stranger's. A check that keeps a session from its own work gets switched off.
