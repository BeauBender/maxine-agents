---
name: loop_one_gate_run_per_head
description: "A merge runs the full gate once per head: never a second copy of the same suite on the same sha, and a stamp for exactly that sha and committed config is reused, never re-earned; a new head with the same files needs a proof."
metadata:
  tier: plugin
---

A merge path proves a head green with ONE full gate run on that exact sha, keeps that run's output, and on re-entry reuses the stamp it wrote instead of running the suite again.

**Why:** in a consumer repository whose gate took about 10 minutes, every merge-queue pass ran the full gate twice on one head (once in the integration worktree as "fast feedback", then again in merge-gate.sh's clean worktree at the same sha), and a pass that parked on pending CI ran both again on an unchanged head. One merge held the host for 21 to 32 minutes, about 20 of them the same suite twice; the doubled load made a timing-sensitive selftest flake, and because the red run's output was discarded, each failure cost another full run just to read it. Measured again on a 42-minute suite: about 85 minutes per merge.

**How to apply:**
- One writer, one run: the clean detached-worktree gate (merge-gate.sh) is the gate. Do not add a second in-place run of the same suite "for feedback"; if early feedback is wanted, run only the cheap fast checks.
- Reuse only an exact stamp: the same full sha AND the fingerprint of the committed config (suite, fast checks, committed config and defaults) the stamp was written under. Another sha, another config, or a stamp without the fingerprint runs the gate, and an older stamp of the head is removed before that run: a red run that leaves it in place lets the head merge on it. A reused stamp must never let a head merge whose files no gate ran on.
- One other head may use a stamp, and only where `merge.reuseSameTree` is on: a merge of the default branch that keeps the gated lane's own files (the cure for a lane whose lower lane landed as a squash). The same files are not enough: such a merge can throw away what has landed, so git must also prove that the lane was built on exactly the files the default branch has now, and that no file in which the default branch now differs from the merge base is back at the merge base's version. What the lane changes after that is its own diff, for the review to read. Keep the lane's files only then; when the gate says the default branch holds something the lane never had, merge that in.
- Keep a red gate's output in a file and name the file in the failure message, so reading the failure never costs a re-run.
