---
name: loop_trust_recalled_memory_recipe_with_never
description: "A memory that hands you an exact recipe plus an explicit NEVER was written from a burned cycle. Treat the NEVER as binding, not as a starting point to improve on."
metadata:
  tier: plugin
---

A memory store exists so a lesson is paid for once. When a recalled lesson gives you a **specific recipe** (exact flags or commands) plus an explicit **NEVER** (a named anti-pattern), the NEVER is not a suggestion — it is the scar from the cycle that produced the recipe. Treating it as a starting point to "improve on" re-spends the cycle it exists to save.

**Why:** observed in a consumer repo: a flaky-suite investigation re-derived a "smarter" retry approach that was the *exact* flag a recalled memory had already ruled out with a NEVER. The memory was present and recalled, but its NEVER wasn't trusted, so a verification cycle was burned re-confirming what the memory already recorded — that the "smarter" variant made things measurably worse.

**How to apply:** the trigger is — you've fetched a topic memory whose body contains an exact recipe and an explicit NEVER, and you're tempted toward a variant of it. The action is — use the recipe verbatim first. If you genuinely believe the NEVER is now wrong (new evidence, changed environment), don't silently re-derive against it: cite the new evidence directly in that memory file (strike through the old guidance, write the replacement) so the next reader inherits the correction instead of re-running the same experiment. Re-running an experiment a memory already ran, to reach the conclusion it already recorded, is exactly the waste this store exists to prevent.
