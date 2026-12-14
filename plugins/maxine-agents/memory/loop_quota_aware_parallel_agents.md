---
name: loop_quota_aware_parallel_agents
description: "A parallel-agent batch shares one token quota across every agent — expect ~30-60% of a large batch to hit it mid-flight. Brief incremental commits and bias toward fewer, smaller agents when the quota matters."
metadata:
  tier: plugin
---

When launching N parallel subagents (each in its own worktree or otherwise), the same token quota is shared across all of them. With a large batch on a non-trivial codebase, expect a meaningful fraction — observed in the 30–60% range in a consumer repo — to hit a usage limit mid-flight. Work is recoverable if the agent reached its commit step; otherwise it's a recovery exercise.

**How to apply when batching parallel work:**

1. **Bias toward fewer, smaller agents.** A large batch means a large number of tool calls in flight simultaneously; a smaller batch with tighter scope keeps the quota envelope manageable. Don't max out concurrency unless the work is genuinely independent and time-sensitive.
2. **Brief incremental commits, not just end-of-task commits.** "Commit on your worktree branch" alone only saves work that finished. Add: *"commit after each logical step (each finding, each unit landed) rather than only at the end. Don't squash — the parent will fix up history."* A mid-flight quota cut then leaves behind partial-but-real commits that can be recovered.
3. **If quota is already tight, serialize.** When the session has clearly been working hard already (a large number of prior tool calls), don't open with a big parallel batch — open with 2–3 agents in serial rounds, even if the cards are independent.
4. **Pre-flight escape plan.** Before kicking off a batch, note which agent touches which files, and where recovery comes from if one dies. Two agents both needing stash-based recovery on overlapping files is much harder to untangle than splitting their work up front.
5. **Watch for spilled work in the parent checkout** after a parallel batch returns. Run `git status` before assuming a clean state — a worktree teardown can deposit uncommitted changes into the shared tree.

**Counter-example:** when each agent's task is inherently small, or quota headroom is generous and time pressure is high, maxing concurrency is fine. This is about expectation calibration, not "always serialize."
