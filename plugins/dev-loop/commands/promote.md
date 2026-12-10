---
description: Promote a candidate:plugin-labeled local card into a real card on the plugin (target) repo — generalize the body, then hand off to promote-card.sh for the mechanical part (dedup guard, provenance footer, cross-repo labeling, back-link + terminal state on the local card).
argument-hint: "<LOCAL-ID> [--to owner/repo] [--force]"
disable-model-invocation: true
---

You are promoting ONE local card — already flagged `candidate:plugin` by
`/maxine-agents:friction`'s step 1.5 or `/maxine-agents:reflect`'s §5c/§5d — into a
real card on the repository named by `promotion.repo` (or an explicit
`--to`, which overrides it). Never fill `--to` from where the plugin was
installed; if neither is set, stop and report. This is the second of the loop's two cross-repo
choke points (the first is `claim-card.sh`'s `CLAIM_GH_REPO` backend); see
`${CLAUDE_PLUGIN_ROOT}/docs/config-spec.md` "## Cross-repo promotion" for how the target resolves.

## The split: you generalize, the script does the mechanics

`scripts/promote-card.sh` (LOOP14) owns everything MECHANICAL: resolving
the local Issue, requiring the `candidate:plugin` label (or `--force`),
appending the `Promoted-From:` provenance footer, the cross-repo DEDUP
GUARD (comment + label on a match instead of creating a duplicate), filing
via `file-card.sh` against the target repo, labeling, back-linking, and
closing the local card. It does **not** generalize the body — that is
YOUR job, because it needs judgment the script can't apply: deciding what
is genuinely loop-machinery versus what is this repo's own product
specifics.

## Steps

### 1. Resolve inputs

`LOCAL-ID` (required) — the local card's own id (e.g. `FIX37`). Optional
`--to owner/repo` (overrides `promotion.repo` — see
the configuration spec's "Cross-repo promotion") and `--force` (promote
without the `candidate:plugin` label — use sparingly; the label exists so
promotion is a deliberate act, not an accident).

### 1.5. The re-litmus (before generalizing anything)

Re-apply the SAME portability question `/maxine-agents:friction` step 1.5 and
`/maxine-agents:reflect` §5c already asked when this card got the
`candidate:plugin` label: **would this make sense unchanged in a repo
sharing NONE of this repo's source?** A card can drift out of scope
between filing and promotion (e.g. it turned out to need a repo-specific
fix after all) — if the answer is now clearly "no", stop here and tell the
user instead of promoting; de-label it (`gh issue edit --remove-label
candidate:plugin`) rather than forcing a bad promotion.

If genuinely unsure and the card is otherwise ready, promoting is cheap to
undo (a plugin-side PR that never merges) — bias toward promoting rather
than let a real cross-repo pattern rot unpromoted in one repo's backlog.

### 2. Read the local card, then generalize

Read the local Issue's body over REST (`gh issue view --json` is GraphQL, refused in a cloud
session): `. "${CLAUDE_PLUGIN_ROOT}/scripts/kanban-issues-lib.sh";
_issues_rest_view <owner/repo> <num> .body`, or just the local kanban view if this repo
happens to have one.
Write a NEW scratch file containing the GENERALIZED version:

- **Strip repo-specifics**: file paths, stack traces, product/feature
  names, repo-local script names, absolute paths, anything that would
  read as gibberish to a maintainer of a completely different codebase.
- **Recast in loop-machinery terms**: describe the underlying MECHANISM
  gap (a watchdog's polling window, a claim race, a config-resolution
  edge case, a test-harness fixture pattern) — not the local symptom.
- **Keep the acceptance shape**: what would prove this fixed, expressed
  generically (a selftest assertion, a documented invariant) — not "run
  `scripts/my-repo-specific-thing.sh`".
- **Start with a `# Title` heading** — this becomes both the promoted
  Issue's title AND the string the dedup guard normalizes for matching,
  so make it a specific, greppable description of the mechanism, not a
  generic one ("stall watchdog misses a brief CPU dip", not "test
  flake").

Save this to a scratch path (same convention as `/maxine-agents:friction`'s
card authoring — outside the repo, e.g. `mktemp`).

**Skip this step only when the local Issue's body is ALREADY fully
generalized** (rare) — omitting `--file` falls back to a verbatim copy of
the local body, which is almost never what you want (it still carries
whatever repo-specific framing prompted the card in the first place).

### 3. Run the script

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/promote-card.sh" <LOCAL-ID> \
    --file <path-to-generalized-scratch-file> \
    [--to owner/repo] [--force]
```

This is ATOMIC from your perspective — either it reports the promoted
target (`promoted <LOCAL-ID> (...) -> <target-repo>#<n>`), or it reports
a DEDUP hit (an existing target card already covers this — it still
back-links and closes the local card, it just didn't create a duplicate),
or it fails loudly (missing `candidate:plugin`, unresolvable target repo,
a `gh` error) and touches NOTHING.

### 4. Report

Print what happened: which local card, which target repo/card (new or
deduped), and — if this was a DEDUP hit — that the recurrence is now
visible cross-repo (which is itself useful signal; a repeated dedup hit
on the same target card is exactly what `xrepo-telemetry.sh`'s XREPO flag
would ALSO have surfaced at the next `/maxine-agents:reflect`, so seeing it
here isn't a wasted trip).

## Hard constraints (baked in — never work around them)

- **Never hand-edit Issues directly** (`gh issue edit`/`close` by hand)
  to "promote" a card — that skips the dedup guard and the provenance
  footer, both of which exist specifically to prevent silent duplicate
  cards accumulating across consumers.
- **Never promote without generalizing** unless the body is already
  generic — a verbatim repo-specific card landing in the plugin repo is
  worse than not promoting at all (it pollutes the plugin's own backlog
  with noise a maintainer has to triage).
- **`--force` is an override of the LABEL check, not of your own
  judgment** — re-run the step 1.5 litmus regardless of whether you plan
  to pass `--force`.

## When to promote (the litmus, restated)

Don't wait for a fixed cadence — promote as soon as a card is clearly
generic AND you're about to (or just did) fix it, so the fix + a plugin
selftest + a tier-b memory lesson can ship together (one PR carrying all three;
the target repo's own rules say how it receives a promoted card). The batch alternative is `/maxine-agents:reflect` §5d's
candidate sweep — a periodic backstop for candidates that slipped past
this in-the-moment path, not the primary route.

## Relationship to siblings

`/maxine-agents:friction --scope plugin-candidate` = the FIRST choke point
(marks a card as a promotion candidate at filing time, doesn't move
anything). `/maxine-agents:promote` = the SECOND choke point (actually moves
it). `/maxine-agents:reflect` §5d = the batch backstop that sweeps
`candidate:plugin`-labeled cards and calls this same script per-candidate.

## Notes

- The dedup guard matches on a normalized title OR a `Promoted-From:`
  line for the exact same source — it does not (and cannot) catch a
  near-miss with substantially different wording. If you suspect a prior
  promotion covered this under different phrasing, search the target
  repo's Issues yourself before running this command.
- The self-test is `tests/check-promote-card.sh` (hermetic, fake `gh`, no
  network).
