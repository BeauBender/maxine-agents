---
description: Run the adversarial architecture review over everything merged since the last one - triggered by the archReview cadence (every N merges OR N changed lines, never idle time) or on demand. Parallel adversarial auditors attack layering, trust boundaries, doc/code drift, and test-guard gaps in the window; top findings are live-verified; the artifact lands in docs/reviews/ and every Blocker/Major becomes a card or an owner decision.
argument-hint: "[optional focus, e.g. a subsystem name — omit to review the whole window]"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

Long-term architectural drift is invisible per-PR; it only shows over a
window. This command IS the repo's structural reviewer — the hook point
orchestrate step 5 and pre-PR both name. The trigger is deterministic
(`cadence.archReview.*` thresholds via `cadence-due.sh`); the review
itself is judgment, run adversarially. The artifact contract is
`${CLAUDE_PLUGIN_ROOT}/docs/arch-review-template.md` — follow it exactly
(stable `AR-##` ids, Severity/Verification/Remediation tags, prevention
ranking).

## 1. Fix the window (deterministic)

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" check archReview; DUE=$?
"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" claim archReview
DEFAULT_BRANCH=$("${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" default-branch)
[ -n "$DEFAULT_BRANCH" ] || DEFAULT_BRANCH=main
git fetch origin "$DEFAULT_BRANCH" -q
MARKER="$(git rev-parse --path-format=absolute --git-common-dir)/maxine-agents/cadence/archReview"
MARKER_SHA=$(sed -n 's/.*"sha":"\([^"]*\)".*/\1/p' "$MARKER" 2>/dev/null)
[ -n "$MARKER_SHA" ] || [ "$DUE" != 0 ] || MARKER_SHA=$(sed -n 's/.*"base_sha":"\([^"]*\)".*/\1/p' "$MARKER" 2>/dev/null)
[ -z "$MARKER_SHA" ] || git rev-parse --verify -q "${MARKER_SHA}^{commit}" >/dev/null || MARKER_SHA=
[ -n "$MARKER_SHA" ] || MARKER_SHA=$(git rev-list --max-parents=0 HEAD | head -1)
git log --oneline "${MARKER_SHA}..refs/remotes/origin/${DEFAULT_BRANCH}"
git diff --stat "${MARKER_SHA}..refs/remotes/origin/${DEFAULT_BRANCH}"
```

`claim` exit 10 means another session already owns this window's review
— stop and say so (proceed anyway only if the user explicitly wants a
duplicate pass). Exit 0 (or the loud offline notice) means the firing is
yours.

The window is `<marker-sha>..origin/<default-branch>` — reviews tile history with no
gaps. `<default-branch>` is read from origin's local refs the way
`cadence-due.sh` reads it (origin/HEAD, origin/main, origin/master, else
`main`), and a name git could take as an option falls back to `main`. Before the first recorded review, a cadence-fired run (check said
due) starts at the first-check baseline's `base_sha`; an on-demand run
starts at the root commit. Also gather the changed PUBLIC SURFACES in the window: hook
registrations, config keys/defaults, manifests, command docs, shipped
script entry points (whatever this repo's equivalents are).

## 2. Spawn 2–4 parallel adversarial auditors

One `Agent` per lens, in a single message, each briefed on the window's
diff summary + the surfaces list and told to REFUTE, not summarize:

- **Layering & seams** — do the window's changes respect the repo's
  stated module boundaries and config seams, or did convenience punch
  through? Where did a second copy of an existing mechanism appear?
- **Trust & failure surfaces** — new eval/exec of config-sourced
  strings, new fail-open paths, new state that can dirty a consumer,
  new unbounded waits. (In maxine-agents consumers this includes the MR-05
  eval class explicitly.)
- **Doc/code & contract drift** — do the contracts (config spec,
  schemas, templates) still match the code the window shipped?
- **Guard gaps** — which change classes in the window have NO
  deterministic test/hook that would catch their recurrence?

Each returns findings in the template's tag vocabulary with file:line
evidence. Cap each auditor's scope at the window — pre-existing sins are
only in scope when the window made them worse.

## 3. Live-verify, then write the artifact

Deduplicate across auditors. For every `Blocker`/`Major`, attempt the
verification yourself (run the command, trace the path) — promote to
`LIVE`/`READ` or demote to `NEEDS-VERIFY` with the exact experiment
stated. Then write `docs/reviews/<YYYY-MM-DD>-<slug>.md` per the
template, commit it path-scoped. A line that sets something aside names,
in the document's watch line, the file its reason rests on. When the
staleness check names the document, read those lines again; do not have
it rewritten.

## 4. Findings become work (never theater)

- Every `Blocker`/`Major` → a card via `/maxine-agents:file-card --origin arch-review` citing the
  `AR-##` id, or an explicit owner `decision` ask in the artifact.
- Prevention section: for each finding CLASS, propose the deterministic
  guard (a selftest, a hook, a lint rule) and card it — retiring classes
  outranks fixing instances.

## 5. Reset the cadence

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/cadence-due.sh" record archReview
```

Report: the verdict line, finding counts by severity, cards filed (ids),
decisions pending.
