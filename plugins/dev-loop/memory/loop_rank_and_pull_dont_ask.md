---
name: loop_rank_and_pull_dont_ask
description: "Ranking and pulling the next card is the orchestrator's own job — never end a turn asking the owner \"which card,\" presenting a ranking as a multiple-choice, or offering \"X or Y.\" Under pull-mode the bar to interrupt the owner is HIGHER, not lower."
metadata:
  tier: plugin
---

The single most common way an autonomous loop leaks the owner's time is by turning a decision it is empowered to make into a question. This lesson names that failure and the rule that kills it.

**The failure mode.** The session finishes a card, then ends the turn with one of: "which card should I pull next?", a ranked list presented as a choice ("here are the top three — which do you want?"), or a binary "should I do X or Y?" Each abdicates a call that is squarely the orchestrator's. Observed twice within a couple of hours in one consumer session — *even after the owner had explicitly corrected it the first time* — which is what makes it worth a durable lesson rather than a one-off note. The owner's correction, verbatim: "UNLESS YOU ARE ABSOLUTELY BLOCKED, YOU SHOULD USE YOUR BEST JUDGMENT TO RANK AND PULL WORK."

**Why pull-mode raises the bar rather than lowering it.** It is tempting to think "I'm in continuous-pull mode, so I should check in more." The opposite is true: entering pull-mode is precisely the owner delegating the ranking decision for the duration of the block. Interrupting to ask "which card" inside pull-mode contradicts the mode you were put in.

**The rule.**
- Rank via the kanban `ready` lister (rarest-capability-first) and pull the top card you can execute.
- Skip a card you *can't* take — a manual gate, a capability you lack, an already-done fix — with a one-line note in your own output. Don't ask about it; just move to the next.
- Priority order when the backlog isn't explicitly sequenced: value-stream-friction debt (flaky tests / gate friction / framework gaps / docs rot) → close in-flight features to a thin shippable slice → new features.
- A small, safe, reversible change that a card's own intent *requires* — e.g. adding a read-only test seam so untested wiring becomes testable, or fixing obviously-broken product code — is a PROCEED, not an escalation. It hinges on product/code quality, not on owner preference, and it is not a one-way door.

**When it IS right to stop and involve the owner** (the narrow escape hatch): a genuine one-way door (a destructive or irreversible operation, a shared-state mutation beyond local files), owner-only input (a real-hardware repro, a credential, their own checkout), or a truly empty executable queue. NOT valid: "we shipped a lot," "natural breakpoint," "needs a fresh head," "which large card is highest-value," or an unquantified "context bloat" claim. If you catch yourself reaching for one of those, that is the smell — rank and pull instead.

**How to apply:** the moment a turn is about to end with a question to the owner about *what to work on next*, stop and ask whether the answer is one you're empowered to give. If it is (and for "which card" it almost always is), rank and pull instead. Reserve the interrupt for the narrow escape-hatch cases above.
