---
description: Hand off a card you can't finish (capability gap) — push WIP, file a HANDOFF card for a capable agent, resolve the original, release the claim.
argument-hint: "<card-id>"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You hold a claimed card but discovered **mid-flight that you cannot finish
it** — a requirement surfaced that your tier can't satisfy (e.g. you lack a
platform, a specific runtime, or an SDK the work needs). The user invoked
`/maxine-agents:handoff-card <id>` (e.g. `/maxine-agents:handoff-card FIX110`).

This is the **right** move when you're genuinely blocked by capability —
never silently abandon the card or force a green by skipping the part you
can't verify. If instead you *finished* the code and only lack the
higher-tier *verification*, do NOT hand off — merge what you can and file a
verify-card (see below).

## Steps

1. **Confirm it's truly a capability gap**, not a solvable problem. Name
   the missing capability label — compare `$CLAUDE_AGENT_CAPS` (your
   capability labels; see `${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md`)
   against what the card's `requires:` needs. If it's not a capability
   issue, fix it instead.

2. **Commit your WIP.** The handoff requires a clean tree so nothing is
   swept or lost (no `git add -A` of the shared checkout). Stage exactly
   your work:
   ```bash
   git add <your changed paths>
   git commit -m "WIP: <what's done> (handing off <id>)"
   ```

3. **Run the handoff:**
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/kanban-recovery.sh" handoff <id> \
       --add-requires "<the missing label>" \
       --note "<one line: what's done, what's blocking>"
   ```
   This first publishes your dev branch **and every other worktree branch
   holding commits this session made** (`branch-push.sh final`: plain push,
   never the default/protected branch, never forced). If any of them cannot
   be pushed it prints `refused: <branch> +<n> unpushed commit(s): <why>`,
   exits non-zero and posts nothing — fix that first (the commits stay on
   your local branch). On success it files
   `HANDOFF-<id>` (with the remote branch URL and a compare link) in
   backlog (carrying the original `requires:` plus the
   label you added, so only a capable agent pulls it), resolves the
   original → `done` with a "Superseded by HANDOFF-<id>" forward-link, and
   **releases your claim**. Works against either kanban backend
   (`--source=files|issues`, same resolution as every other kanban
   wrapper — see the configuration spec).

4. **Report** the HANDOFF card id and the branch name, then pick different
   work you *can* do (`"${CLAUDE_PLUGIN_ROOT}/scripts/claim-card.sh" ready`).

## Related — finished but can't verify

If the code is done and merged but the full verification exceeds your
tier:
```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/kanban-recovery.sh" verify-card <id> \
    --requires "<higher labels>" --suites "<e.g. unit, integration, e2e>"
```
This files `VERIFY-<id>` (`depends_on: [<id>]`) for a capable agent to run
the full gate — no handoff, no claim release needed.
