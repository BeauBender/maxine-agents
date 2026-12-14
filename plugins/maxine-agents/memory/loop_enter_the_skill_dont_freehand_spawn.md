---
name: loop_enter_the_skill_dont_freehand_spawn
description: "Once a task warrants delegated implementation, invoke the orchestration skill itself — don't freehand an isolated-worktree agent spawn from the outer session. Freehanding skips routing, telemetry, isolation-verify, and the review-accept-escalate parity."
metadata:
  tier: plugin
---

## Why

A session can *appear* to delegate correctly — spawning an isolated-worktree subagent on a cheaper model directly — without actually entering the orchestration loop that makes that delegation safe. Freehanding the spawn skips:

- Model/complexity routing (the mapping from task shape to the right implementer tier).
- Spend and escalation telemetry.
- The mandatory isolation-verify step — confirming the agent is truly working in an isolated worktree, not the shared checkout.
- The structured review-then-accept-or-escalate step that is the actual safety mechanism behind cost-optimized delegation: every diff gets reviewed by the tier that decided to delegate it, and review catches what fast/cheap gates miss.

**The tell:** if you're reading source files to assemble an implementation brief, or about to spawn an isolated-worktree agent with a hand-written prompt, and you are *not* currently inside the orchestration skill (which scaffolds the structured loop), you are about to freehand a spawn. Stop and invoke the skill instead.

The decomposition and file-mapping work you're tempted to do up front is a *step of* the orchestration loop — the loop expects that assembly to happen *inside* the skill, at pull time, not pre-built in the outer session and then handed to a raw spawn call.

## How to apply

1. Read the task/card spec.
2. Assess: is this a conversational or planning turn, a single known-target lookup, kanban/git/merge mechanics, the acceptance gate, a ranged diff read, a privileged-tool step, or a session with no Agent tool (the canonical list is routing.md's delegation boundary)? Only then do it directly. Anything that authors code, a test or a doc, and any survey, log read or multi-call lookup, is delegated: the main session plans, briefs, reviews, accepts and merges, and subagents do the tool work and the implementation at the routed tier (`model: opus` means a topTier spawn). The rule binds the main session, never a subagent.
3. **Invoke the orchestration skill immediately** — don't start reading source files in the outer session first.
4. Let the skill's own steps run: decompose into file-level scope, assemble the implementer brief, spawn the cheaper-tier implementer in an isolated worktree, review the diff, accept or escalate.

**Pre-flight checkpoint:** if you're two or three turns into a session, have already read several source files, and have drafted a mental implementer brief without having invoked the skill yet — pause and invoke it now. The analysis already done isn't wasted; it becomes the brief inside the loop.
