---
name: loop_release_or_it_does_not_exist
description: "A version-current plugin install can still be a content skeleton: merging a fix to main is invisible to any consumer until a release actually bumps the version AND the cache is re-fetched. Verify installed CONTENT, not just the installed version number."
metadata:
  tier: plugin
---

Merging a fix to `main` does not make it real for a consumer. `claude plugin update` is a no-op unless the version was bumped — and a version that WAS bumped only proves a number changed, not that the files behind it are actually there.

**Why this matters:** LOOP15's first live E2E run against a real consumer repository failed in phase 2 — the generated gate wrapper resolved swift-gates' installed plugin path correctly, but found no executable `scripts/gate.sh`. The installed cache was still the day-one skeleton (a placeholder README); every real script had merged to `main` afterward, but the version was never bumped, so a purely version-level health check reported "current" the whole time. A version compare can only ever tell you two numbers match — never that the files those numbers are supposed to represent actually exist.

**How to apply:**
- Treat "merged to main, version not bumped" as equivalent to "does not exist yet" from any consumer's point of view — a release is the unit of delivery, not a merge.
- Ship a `manifest.txt` (repo-relative load-bearing paths, `:x` where the executable bit is part of the contract) alongside any plugin with hooks or entry-point scripts, and verify an INSTALLED CACHE's actual content against it, not just its reported version.
- Before calling something shipped, ask "is there a released version a consumer can pull right now?" If not, it doesn't exist yet, no matter how long it has been sitting on `main`.
- Since LOOP113 the release itself is automatic: the `release` job in this repo's CI ships every plugin whose files changed on each push to `main` (bump, dated CHANGELOG section, tag). "Merged" and "shipped" are one green CI run apart, not a maintainer's step — but a red release job, an entry filed under `(repo-level)`, or a consumer that never ran `claude plugin update` still leaves the fix unshipped. Check the tag and the installed content, not the merge.
