---
name: loop_orchestrator_owns_the_slow_gate
description: "Implementer briefs run only FAST, hermetic checks. The orchestrator alone runs the one authoritative SLOW gate, once, post-rebase. Never ask a subagent to run the full slow suite — it invites a backgrounded, unrecoverable dead-wait."
metadata:
  tier: plugin
---

**The recurring failure this prevents.** The single most common recovery need in a delegated-implementation loop is an implementer backgrounding its own slow gate (a full test/lint suite) and ending its turn — then getting reaped while "waiting" on a notification that can never fire, because the harness only resumes a subagent on an explicit revive, not on a background task completing inside it. Strengthening the brief's wording ("please don't background the gate") tends not to fix this reliably: an agent backgrounds a slow gate *because* it's slow, and it reads as the helpful, non-blocking choice.

**The structural fix — remove the temptation, don't police it.** An implementer's own gate stamp is worthless to the orchestrator anyway: the orchestrator rebases the branch onto the latest trunk before merging, which invalidates any stamp the implementer produced. The orchestrator has to run the authoritative slow gate itself, post-rebase, regardless. So asking the implementer to *also* run it is pure waste that additionally manufactures the backgrounding hazard. Two tiers, cleanly separated:

- **FAST = implementer tier**, all foreground, all fast enough that backgrounding is never tempting: a scoped/diff-aware lint pass (only what the diff could plausibly have broken), a build/compile check, a narrow unit-test slice relevant to the change, and any near-instant static check. These catch the overwhelming majority of defects cheaply.
- **SLOW = orchestrator tier**, run once, post-rebase, in the orchestrator's own session: the full lint sweep and the full test suite — the run that actually stamps the mainline commit as green.

**How to apply.** Every implementer brief names the fast tier explicitly and says outright: *"do not run the full gate — the orchestrator runs the authoritative slow gate after review."* Exception: a card whose entire deliverable IS a full gate/smoke run legitimately runs the slow suite — but then it's the deliverable itself, done in the foreground, not a pre-report check the agent squeezes in before signing off.

Related: point-of-use inside the orchestration skill's implementer-brief and review steps; a mechanical backstop can scan a subagent's final message for the "backgrounded + now waiting" pattern and flag it before the turn ends.
