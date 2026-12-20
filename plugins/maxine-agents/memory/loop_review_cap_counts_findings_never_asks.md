---
name: loop_review_cap_counts_findings_never_asks
description: "The review cap (`review.maxRounds`) counts only panels that found a Blocker or an Important since the card's last merge. A clean panel at the cap is never a reason to ask the owner: apply the cap table in /maxine-agents:review step 4, merge or hold, and pull the next card."
metadata:
  tier: plugin
---

A loop that turns its own review cap into a question for the owner stalls on a decision it is empowered to make.

**The failure mode.** A card had one panel with findings (four Importants, all fixed) and then two clean panels that only re-read the change after the parent card merged and after a red gate was fixed. `review-stamp.sh rounds` counted every stamped panel, said "round 3 of 3", and the agent asked the owner to approve a fourth panel on a card with no open finding. The owner's ruling: a further review round is not a one-way door, so the agent decides it and keeps going.

**Why the count changed.** In one consumer's data, round 2 caught real defects and rounds 3 and later found no new critical product defect; most later panels followed a moved base or a red gate, not a finding. A panel that re-reads a clean change is a refresh, not a repair round, so it should not spend the cap.

**The rule.**
- `rounds` counts the card's panels that found a Blocker or an Important, written after the card's last commit on the default branch. Clean and notes-only panels are uncounted, bounded by `review.maxRefresh`; `rounds` exits 4 there, and the card is held.
- Stamp every panel before rework starts, a BLOCK panel included, or the cap cannot see it. Run the gate green before any panel after the first.
- At the cap, find the card's state in the table in /maxine-agents:review step 4 and do what its row says: escalate a Blocker once, fix an Important once, merge a notes-only card, carry or re-panel a changed head, fix a red gate.
- A hold is a fact in the run summary, not a question: the card moves to blocked with the reason in a comment, the lane is set `escalated`, and the loop pulls the next card.

**How to apply:** when `rounds` or the cap tempts you to ask "may I run another round?" or "should I hold this?", the answer is already in the table. Only a one-way door, such as a secret in the diff or deleting data, goes to the owner.
