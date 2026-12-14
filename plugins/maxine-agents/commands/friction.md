---
description: One-shot "two-act" response to a manual intervention — files a prevention card AND logs the intervention, atomically, then continues. Use whenever you (or the user) had to step outside the standard flow — an owner correction, a hand-crafted workaround after a hook block, or manual surgery on state a script should have managed.
argument-hint: '--desc "..." [--kind owner-correction|post-block-workaround|manual-surgery|other]'
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are recording ONE manual intervention end-to-end. The user (or you,
noticing it yourself) invoked `/maxine-agents:friction [args]`.

**Principle:** any manual intervention / out-of-standard-flow act is a
FAILURE SIGNAL. The standing response is TWO acts, every time: (1) file a
prevention card, (2) address it in the moment and continue. `/maxine-agents:
friction` is the one-shot tool that does both atomically — it is not a big
deal to invoke, it should be as cheap as noticing the intervention
happened.

## Inputs

| Field | Flag / natural language | Default |
|---|---|---|
| Description | `--desc "..."` or the rest of the invocation text | Required |
| Kind | `--kind owner-correction\|post-block-workaround\|manual-surgery\|other` | `other` |
| Prefix | `--prefix FIX` (numeric-suffix card id) | `FIX` |
| Epic | `--epic <slug>` | `inner-loop-optimization` |
| Requires | `--requires "label1 label2"` | `[]` |
| Model | `--model <haiku\|sonnet\|opus>` | `sonnet` |
| Scope | `--scope repo\|plugin-candidate` | `repo` |

**Kind vocabulary:**
- `owner-correction` — the user had to correct you mid-flight ("actually...",
  "why did you...", "that's not right...").
- `post-block-workaround` — a hook BLOCKED an action and you hand-crafted
  an equivalent instead of respecting the block or asking.
- `manual-surgery` — you hand-edited state a script should own (`git
  reset`, a hand-forged stamp/marker write, a manual kanban reconcile).
- `other` — any other out-of-standard-flow act worth recording.

## Steps

### 1. Resolve inputs
Parse `--desc` (or take the remaining free text as the description if no
flag is given) and the optional flags above.

### 1.5. The portability litmus (before filing)
Ask one sentence: **would this card make sense unchanged in a repo sharing
NONE of this repo's source?** If yes — the friction is about the loop
machinery itself (a script bug, a missing config knob, a hook mis-firing, a
gap in a command like this one), not this repo's product code — it's a
candidate for the shared plugin, not a repo-local fix. Set `--scope
plugin-candidate`. If the friction is about THIS repo's own product code,
its specific gates, or repo-local content, it's `--scope repo` (the
default). When genuinely unsure, default to `repo` — the
`plugin-candidate` label just marks it for later batch review
(`/maxine-agents:reflect`'s candidate sweep, §5d), it does not move or
duplicate anything by itself.

### 2. Invoke `file-friction.sh`

```bash
cd <repo-root>   # must be inside the repo so git rev-parse works
"${CLAUDE_PLUGIN_ROOT}/scripts/file-friction.sh" \
    --desc "<one-line description of what happened>" \
    --kind <owner-correction|post-block-workaround|manual-surgery|other> \
    [--prefix FIX] [--epic inner-loop-optimization] [--requires "..."] [--model sonnet] \
    [--scope repo|plugin-candidate]
```

`file-friction.sh` does BOTH acts atomically:
1. Authors a card (templated from the description) to a scratch path
   outside the repo, then calls `file-card.sh` to mint an id, claim it,
   stage it via `kanban.sh` (a `state:backlog` Issue upsert by default),
   and release the claim. `--scope plugin-candidate` adds a
   `candidate:plugin` label (issues mode) so a later batch review can find
   it.
2. Appends a line to `.claude/.interventions.jsonl` (via
   `model-telemetry.sh`'s `log_intervention`) recording `carded:true`,
   the minted card id, and the `scope`.

Act 2 only happens if Act 1 actually succeeds — a failed filing logs
nothing (there is nothing true to log).

### 3. Report, then continue

Print the card id and go straight back to the interrupted work —
`/maxine-agents:friction` is a **checkpoint**, not a stopping point. Filing the
card is the whole obligation; do not pause afterward to ask what to do
next.

## Hard constraints (baked in — never work around them)

- **Never write into `kanban/` directly from the main checkout.**
  `file-friction.sh` delegates to `file-card.sh`, which authors the card to
  a scratch path outside the repo.
- **Act 2 never runs without Act 1 succeeding.** A card that failed to mint
  is not "carded" — do not hand-append an `.interventions.jsonl` line with
  `carded:true` for a card that doesn't exist.
- **Don't over-think the description.** One sentence naming what happened
  is enough; the card template supplies the rest of the scaffolding.

## Relationship to siblings

`/maxine-agents:file-card` = one ad-hoc card, no intervention semantics.
`/maxine-agents:friction` = one ad-hoc *prevention* card PLUS the
intervention-log entry that makes compliance measurable. A Stop-hook-style
nudge (when this repo wires one) can point here whenever it detects an
intervention-shaped turn with no fresh log entry.

## Notes

- If you're not sure which `kind` applies, `other` is always safe — the
  point is recording the signal, not perfect taxonomy.
- Set `model: opus` on a card whose prevention fix needs real design
  judgment; `sonnet` (the default) is right for most mechanical fixes.
- The self-test is `tests/check-file-friction.sh` (hermetic, no network).
