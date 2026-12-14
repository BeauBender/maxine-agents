---
name: loop_batch_and_isolate_fixes
description: "Two complementary rules: batch every site of one firm diagnosis into a single PR; but between EXPENSIVE test cycles, change exactly one thing at a time."
metadata:
  tier: plugin
---

## Batch related fixes when the diagnosis is firm

When you've diagnosed a single root cause that affects N call sites, ship ONE PR that fixes all of them — don't fragment into N PRs with near-identical commit messages.

**Why:** each PR has fixed overhead (gate run, push, open, merge, sync) independent of its size. Observed in a consumer repo: the same alert-handling pattern was needed at two call sites in one file and got shipped as two separate PRs with the same diagnosis restated twice — that should have been a one-line addition to the first PR.

**How to apply:** after diagnosing a root cause, grep for the failing pattern across the whole codebase and fix every site in one PR, citing each in the commit body. Splitting is justified only when fixes are genuinely independent (different diagnoses, or one might be wrong without invalidating the other) — or when the *next* verification step is itself expensive enough that you want a green checkpoint before continuing (see below). Heuristic: if two PRs would have nearly-identical bodies, merge them.

## One change per cycle when the test loop is expensive

When a test cycle costs more than roughly two minutes (integration, UI, or end-to-end runs), change exactly one thing between runs. Don't bundle a second speculative fix "while you're in there," even if it seems likely to also be needed.

**Why:** observed in a consumer repo: an expensive end-to-end test was re-run over a dozen times because each cycle bundled 2–3 speculative changes at once. When a run failed, it was impossible to tell which change caused or fixed what — every unproductive bundle cost a full cycle for nothing.

**How to apply:** after a failure, name the *single* observable failure mode (the specific assertion or log line, not "it failed"). Make the smallest change that addresses only that mode. Run. Bundling a second, genuinely independent fix is fine only when you're confident it cannot interact with the first — when in doubt, take two cycles instead of one.

**Reconciling the two:** batch across *call sites* of one diagnosis; isolate across *diagnoses* between expensive runs. A single root cause touching five files in one PR is right. Guessing at two unrelated root causes in the same expensive run is wrong.
