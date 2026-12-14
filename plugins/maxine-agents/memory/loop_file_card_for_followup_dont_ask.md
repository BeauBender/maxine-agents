---
name: loop_file_card_for_followup_dont_ask
description: "Spotted follow-up work after finishing a task? File a card (gated on review if needed) and keep going — never end a turn with \"want me to also do X?\" when X could just be carded."
metadata:
  tier: plugin
---

When you finish a piece of work and notice additional work that should happen — a natural next phase, an out-of-scope improvement you spotted, a deferred verification — do not stop and ask for approval before continuing. Instead, in the same turn:

1. **File a backlog card for it**, wired to whatever dependency/epic structure the project uses — keep a real dependency to a real blocker, not to some never-closing tracking epic (that just deadlocks the new card).
2. If it genuinely needs sign-off before being worked, **gate the card on review** rather than asking synchronously — that captures "block on me reviewing this" without stalling the current turn on a round-trip.
3. **Immediately pick up the next highest-value ready item** and keep going.

**Why:** asking for approval on every spotted follow-up stalls autonomous progress and forces a synchronous decision that a gated card handles asynchronously just as well. Observed in a consumer repo: a session ended a turn with "want me to file these follow-up items now, or leave it?" — the corrective was: file it, gate it if it needs sign-off, and continue. The card captures the work durably either way.

**How to apply:** spot a follow-up, file the (optionally gated) card, continue. Never end a turn with "want me to do X?" when X can be a card instead.
