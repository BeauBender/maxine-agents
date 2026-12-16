---
name: loop_inert_enforcement_carries_an_expiry
description: "An enforcement mechanism shipped inert (hook present, never wired, opt-in flag never created) must carry an expiry, or it silently becomes permanent: an allow-list with no expiry turns the dead-hook detector into a rubber stamp."
metadata:
  tier: plugin
---

**What happened.** In a consumer repository an enforcement hook shipped registered-in-code but never wired: the script sat in the hooks dir, it was never registered, and the opt-in flag that would turn it on was never created. The orphan-infra / dead-hook detector did flag it, so someone allow-listed it as "not yet enabled". That entry had no expiry. From then on the gap produced no signal at all, and the enforcement the hook was meant to give did not exist.

**The rule.** Shipping an enforcement mechanism inert is a loan, not a state. Every "not yet enabled" exemption carries a dated `not-after`, and the check that honours the exemption fails once the date has passed. An exemption with no date is itself a failure, so a permanent entry cannot be added by accident. When the date arrives there are two outcomes: wire it, or retire it. Re-dating is a deliberate edit that has to be reviewed.

**How to apply.** When you add anything that suppresses a health signal (an allow-list line, a skip flag, a "known gap" note), give it an owner-visible expiry in the same change, and make the suppressor reject the undated form. In maxine-agents this is `scripts/health/orphan-infra-allow.txt`: `<basename> not-yet-enabled not-after: YYYY-MM-DD`, checked by `check-orphan-infra.sh` (`MAXINE_AGENTS_TODAY` is the test seam). Whether to wire or retire a particular hook is an owner decision; the mechanism only makes sure someone has to take it.
