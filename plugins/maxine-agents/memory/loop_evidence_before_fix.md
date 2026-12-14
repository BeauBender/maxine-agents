---
name: loop_evidence_before_fix
description: "Before shipping a fix to a flaky or non-deterministic failure, name the specific evidence that supports it. If the honest answer is \"best guess\", gather more evidence first."
metadata:
  tier: plugin
---

Before committing a fix to a failing or non-deterministic test, write down — in the commit message, PR body, or at minimum a comment — **"the evidence for this fix is X."** If X is "I'm guessing this might work" or "this is one of several plausible causes," don't ship yet. Gather more evidence first.

**Why:** observed in a consumer repo working through a flaky-test investigation: many PRs in a row poked at the same failure with speculative changes — bump a timeout, swap one API call for a similar one, try a different element query, poll longer. Each was "this might be the fix." Most weren't. The actual root cause was visible in a single screenshot or log capture the moment someone bothered to look for it.

**How to apply:**
- Before writing the fix, draft the commit message body first. If it reads "trying X to see if it helps," stop and gather more evidence (logs, screenshots, a state dump, a closer code read).
- The evidence bar scales with the cost of being wrong: for a *cheap* iteration loop (seconds to re-run), "tried X, didn't fix it, trying Y" is a fine commit trail. For an *expensive* one (a multi-minute run, or a PR visible to other reviewers), the message must cite what was actually verified — "confirmed X by Y," not "X seems likely."
- "Several plausible causes" is a red flag — don't pick one and ship; instrument, capture more evidence, or read the relevant code until you can name the actual cause.
- Exception: a fix that is genuinely cheap, defensive, and harmless either way can cite a symmetry argument as its evidence (e.g. "applies the same defensive pattern already used at a sibling call site") — but name that explicitly rather than silently skipping the evidence step.

This is the upstream discipline behind "one change per expensive test cycle" (see that lesson) — evidence-before-fix means not shipping the speculative change at all, rather than shipping it in isolation so you can at least tell if it worked.
