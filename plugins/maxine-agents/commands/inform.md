---
description: Record a low-confidence decision you're not sure about — file an owner-gated INFORM card capturing context / options / decision / rationale / reversibility, then KEEP MOVING. The third path between waiting on the owner (stalls the loop) and deciding silently (undocumented). Use whenever the top tier makes a genuine judgment call it wants the owner to be able to catch or reverse.
argument-hint: '--desc "<the decision>" [--owner <name>] [--context "..."] [--options "..."] [--rationale "..."] [--reversibility "..."]'
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are recording ONE low-confidence decision as an owner-gated **INFORM
card**. The user (or you, noticing it yourself) invoked `/maxine-agents:inform
[args]`.

**Principle.** When the top tier makes a **low-confidence decision** — a
genuine judgment call (a default value, a drop-vs-cache trade-off, a scope
narrowing, a design fork) — the two obvious paths are both bad:
- **WAIT on the owner** — burns their time and STALLS the loop (the exact
  friction the never-wait-on-owner guidance corrects).
- **Decide silently** — the decision and its rationale go undocumented, so
  the owner cannot easily catch or reverse a wrong call.

`/maxine-agents:inform` is the **third path**: document the decision + rationale
in a card, gate it on the owner, and **keep moving**. The loop never stalls,
and the decision is legible and reversible.

## When to use it
- You picked one option over another and you're **genuinely unsure** it's
  right (a real coin-flip, not a preference call — for an obvious call, just
  proceed; for a true one-way door, still pause and ask).
- The decision has **non-trivial blast radius** if wrong (a default that many
  callers inherit, a data-shape choice, an API contract).
- You want an **audit trail** the owner can review asynchronously on GitHub.

Do NOT use it as a way to avoid thinking: an INFORM card states a decision
you've ALREADY made and are proceeding on — it is not "please decide for me."

## Inputs

| Field | Flag / natural language | Default |
|---|---|---|
| Decision | `--desc "..."` or the rest of the invocation text | Required |
| Owner | `--owner <name>` (who the card is gated on) | `pullMode.owner` config, else prompt once |
| Context | `--context "what prompted this / where it arose"` | derived from the turn |
| Options | `--options "A vs B vs C considered"` | Required if non-obvious |
| Rationale | `--rationale "why the chosen option"` | Required |
| Reversibility | `--reversibility "how expensive to change later"` | Required |
| Prefix | `--prefix INFORM` | `INFORM` |
| Epic | `--epic <slug>` | `inner-loop-optimization` |

## Steps

### 1. Resolve inputs
Parse `--desc` (or the remaining free text) and the optional fields. Resolve
the owner from `--owner`, else `devloop_config pullMode.owner`, else ask once
("who should this decision be gated on?") — the owner is who the `manual:`
gate names.

### 2. Author the INFORM card to a scratch path
Use the **Bash tool** (NOT Edit/Write) to write the card outside the repo —
`file-card.sh` authors into `kanban/` legitimately; a direct main-checkout
write is blocked by `require-worktree`:

```bash
SCRATCH=$(mktemp -t inform-card-XXXXXX.md)
cat > "$SCRATCH" <<EOF
---
epic: <epic>
depends_on: []
gate: "manual:<owner>"
requires: []
model: opus
kind: decision
type: inform
---

# INFORM: <one-line decision>

**Type:** decision record (owner-gated; NOT implementer work)

## Context
<what was being decided and where it arose>

## Options considered
<A vs B vs C, briefly>

## Decision
<the option chosen — stated as already made, proceeding on it>

## Rationale
<why this option over the others>

## Reversibility / blast radius
<how expensive to change later if the owner redirects; what inherits it>

## Notes
Filed via /maxine-agents:inform. Owner-gated (\`manual:<owner>\`): never enters the
implementer-ready queue. Two exits, either fine — (1) owner reviews on
GitHub: close = accept, a comment = redirect (top tier picks it up and
adjusts); (2) the top tier pulls its open INFORM cards for a batched review
WITH the owner when it has no other ready work.
EOF
```

### 3. File it (owner-gated)

```bash
cd <repo-root>
"${CLAUDE_PLUGIN_ROOT}/scripts/file-card.sh" \
    --prefix INFORM --origin inform \
    --file "$SCRATCH" \
    [--kebab short-slug]
```

`file-card.sh` mints the next `INFORM<N>` id, claims it race-safely, stages
it as a `state:backlog` Issue with the `manual:<owner>` gate (+ the
`type: inform` front-matter carried through), and releases the claim. The
`manual:<owner>` gate means **no implementer ever pulls it as work** —
`claim-card.sh ready` filters gated cards out. That is exactly the
"documented, never blocks the queue" property this card type exists for.

### 4. Report, then continue

Print the card id and go straight back to work — `/maxine-agents:inform` is a
**checkpoint, not a stopping point**. Filing the decision record is the whole
obligation; do not pause to ask the owner to review it now (that would
re-introduce the wait this command exists to avoid).

## Lifecycle — two exits, either fine
1. **Owner reviews on GitHub, asynchronously:** closing the Issue = the
   decision is accepted; a comment = a redirect (the top tier pulls it and
   adjusts the decision).
2. **Top tier reviews when out of work:** when `claim-card.sh ready` is empty
   of implementer work, the loop surfaces its own open INFORM cards for a
   batched decision-review WITH the owner — the "review when out of work"
   path — instead of stopping.

Either way the decision is documented, reversible, and the loop never stalled
waiting on it.

## Relationship to siblings
- `/maxine-agents:file-card` — one ad-hoc *work* card for the implementer queue.
- `/maxine-agents:friction` — one *prevention* card + an intervention-log entry.
- `/maxine-agents:inform` — one *decision record*, owner-gated, that NEVER enters
  the work queue. It is the mechanism that makes "never wait on the owner to
  prioritize / decide" safe: instead of waiting OR guessing silently,
  document + proceed.

## Notes
- The `manual:<owner>` gate is load-bearing — it is what keeps an INFORM card
  out of the implementer-ready queue. Do not file a decision record without
  it (an ungated INFORM card would be pulled as work).
- Keep the body honest: state the decision as ALREADY MADE and being acted
  on. If you are actually blocked and cannot proceed without the answer,
  that is not an INFORM — pause and ask directly.
