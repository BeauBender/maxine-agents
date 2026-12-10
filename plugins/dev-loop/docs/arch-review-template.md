# Adversarial architecture review — artifact template

The `/maxine-agents:arch-review` output contract (AI-team T2), codifying the
shape proven by the 2026-07-19 marketplace-readiness review: stable
finding ids a card can cite, severities a go/no-go can rank, explicit
verification honesty, and a prevention section that retires finding
CLASSES, not instances. The review artifact lands at
`docs/reviews/<YYYY-MM-DD>-<slug>.md` in the consumer repo.

## Required header

```markdown
# Architecture review — <slug>

Window: <marker-sha-short>..<head-sha-short> (<N> merges, <M> changed lines)
Trigger: cadence.archReview (<which leg fired>) | on-demand
Date: <YYYY-MM-DD>
```

The window ALWAYS comes from the cadence marker's recorded sha
(`cadence-due.sh` stores it at each `record`) — reviews tile the history
with no gaps and no re-review of already-reviewed drift. The first
cadence-fired run after a first-check baseline starts at the baseline's
`base_sha`; an on-demand run with no recorded run starts at the root commit.

## Required sections

1. **Executive summary & risk verdict** — 3–6 sentences; one overall
   line: `ARCHITECTURE: sound | drifting | action-required`.
2. **How to read the findings** — restate the tag vocabulary below (so
   the artifact is self-contained for a reader without this template).
3. **Findings by theme** — every finding gets:
   - a stable id `AR-<seq>` (monotonic within the artifact; a LOOP/FIX
     card created from it cites the id),
   - **Severity**: `Blocker` (ship-stopper / trust-boundary breach) |
     `Major` (structural drift that compounds) | `Minor` (hygiene),
   - **Verification**: `LIVE` (executed/observed) | `READ` (code-path
     traced, file:line cited) | `NEEDS-VERIFY` (unproven — the exact
     experiment that would prove it, stated),
   - **Remediation**: `this-review` (fixed while reviewing — doc-only) |
     `carded` (card id) | `decision` (owner call, question stated).
4. **Guidelines-compliance spot-check** — the repo's own stated
   non-negotiables (CLAUDE.md, config-spec) sampled against reality.
5. **What is genuinely sound (and why)** — load-bearing strengths, so a
   later refactor knows what NOT to break.
6. **Prevention mechanisms** — ranked by finding-classes retired: for
   each recurring class, the deterministic guard (a `tests/check-*.sh`,
   a hook, a lint rule) that makes the class impossible, not just fixed.
   "Every fix is undone by the next change unless a guard makes the
   class impossible."
7. **Remediation status** — an `AR-## → what happened` table, complete
   at publish time (cards filed with their ids; decisions asked).

## Rules

- Adversarial means adversarial: reviewers are briefed to REFUTE the
  architecture's claims, not summarize them.
- Every `Blocker`/`Major` MUST end as `carded` or `decision` — an
  artifact whose findings evaporate is theater. Cards cite the `AR-##`.
- `NEEDS-VERIFY` findings never rank above `READ` ones of the same
  severity when prioritizing.
- The artifact is append-only history once merged (a RECORD-class doc:
  doc-lint exempts it from max-lines; doc-staleness never watches it).
