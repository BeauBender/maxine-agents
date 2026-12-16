---
description: "Turn pull-mode on, off, or report it: on|off|status. On makes the Stop hook nudge continuation and card-pulling; off leaves it reporting safety state only. Writes the gitignored per-machine .claude/.pull-mode state file; overrides pullMode.default for this machine until toggled."
argument-hint: "on|off|status"
---

You are toggling pull-mode. This command was started with `/maxine-agents:pull [args]`; the first argument is `on`, `off` or `status` (none: run `status`). Any other argument: print `Usage: /maxine-agents:pull on|off|status` and change nothing. Run it only when the owner invoked this command, typed or named in their own words; a run the session entered on its own leaves the mode as it is.

**What pull-mode is:** maxine-agents' Stop hook (`hooks/check-still-actionable.sh`) always reports safety state (uncommitted work, held claims) on every Stop. Whether it goes further, BLOCKING the stop and nudging continuation, is gated by pull-mode, which defaults to **off** (owner-corrected design: continuous pull is a deliberate work-block mode you enter, not ambient behavior, so a plain conversational turn never gets an uninvited "pull the next card" nudge). `/maxine-agents:orchestrate` and `/maxine-agents:swarm-pull` also turn it on at the start of an invocation. `/maxine-agents:pull on` is machine-wide (every session in this checkout); the loops' own on (`pull-mode.sh on --session`) applies only to the session that ran it, and `off` clears either.

## `on`

1. Run the toggle helper:
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/pull-mode.sh" on
   ```
   This writes `on` as the first line, and the session id and time on the next two (LOOP429), of `<repo-root>/.claude/.pull-mode` (the git-common-dir-anchored consumer-repo root — resolves correctly even from a worktree), creating `.claude/` if it doesn't exist yet. The file is gitignored and per-machine — it never commits. The helper also best-effort emits a `pull_mode` loop-telemetry event (`value=on`) and prints a read-back confirmation (the mode it just wrote and who set it when, read back from disk).

   Then check the installed plugin against the repo's minimum before any card is pulled (LOOP129):
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/plugin-update.sh" check
   ```
   Exit 1 prints one update-and-reload line per unmet minimum: run `"${CLAUDE_PLUGIN_ROOT}/scripts/plugin-update.sh"`, and tell the user to run `/reload-plugins` (a session cannot reload itself); pull nothing until the check passes.

2. If the helper exits non-zero, surface its stderr verbatim (e.g. the repo root couldn't be resolved, or `.claude/` isn't writable) — do NOT report success.

3. Otherwise, confirm the new mode to the user in one sentence: **"Pull-mode is now ON — the Stop hook will nudge continuation and card-pulling until you run /maxine-agents:pull off."** (`/maxine-agents:orchestrate` and `/maxine-agents:swarm-pull` also turn it on at the start of an invocation.) Include the helper's `set by` line, and any `replaced the off set by` line, in the reply.

## `off`

1. Run the toggle helper:
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/pull-mode.sh" off
   ```
   This writes `off` as the first line, and the session id and time on the next two (LOOP429), of `<repo-root>/.claude/.pull-mode` (the git-common-dir-anchored consumer-repo root — resolves correctly even from a worktree), creating `.claude/` if it doesn't exist yet. The file is gitignored and per-machine — it never commits. The helper also best-effort emits a `pull_mode` loop-telemetry event (`value=off`) and prints a read-back confirmation (the mode it just wrote and who set it when, read back from disk).

   Turning pull-mode off is also how an owner parks a session ("stop pulling and prepare to exit"), so the helper then publishes every worktree branch holding commits this session made (`branch-push.sh final --worktrees`: plain push, never the default/protected branch, never forced; branches in `branchPush.localOnly` are skipped and named) and prints one `ok:` / `skipped:` / `other-lane:` / `refused:` line per branch, with the remote branch URL and compare link. An `other-lane:` line is a swept lane of a card another session claims (LOOP158): it is not this session's to publish and does not fail the helper. If any line says `refused:` the helper exits non-zero: the mode is off, but the work is NOT safe to leave. Fix the refusal (or push that branch yourself) before telling the owner the session is ready to exit.

   If you post a handoff or park comment on a card, use `"${CLAUDE_PLUGIN_ROOT}/scripts/handoff-note.sh" --card <id> --issue <n> --note "<text>" <branch>...` — it pushes first, refuses (and posts nothing) if a branch is not on the remote, and puts the branch links in the comment. Never type a branch name into a comment that is not on the remote.

2. If the helper exits non-zero, surface its stderr and its `refused:` lines verbatim (e.g. the repo root couldn't be resolved, `.claude/` isn't writable, or a branch could not be pushed) — do NOT report success.

3. Otherwise, confirm the new mode to the user in one sentence: **"Pull-mode is now OFF — the Stop hook reports safety state only — no auto-pull."** Include the helper's `set by` line in the reply.

## `status`

Run `"${CLAUDE_PLUGIN_ROOT}/scripts/pull-mode.sh" status` and report it: the effective mode and which precedence tier won (state file / `pullMode.default` config / built-in `off`), without toggling anything. Useful to sanity-check before `on`.

## Notes

- When to stop: the **Keep going** rule in this repo's CLAUDE.md (the
  `<!-- maxine-agents:adopt -->` section that `/maxine-agents:init` and
  `/maxine-agents:adopt` write). The Stop-hook nudge carries its own stop list for
  ranking the next card, so a repo whose CLAUDE.md predates the rule is still
  covered.
- The state file **wins over** `pullMode.default` in `.claude/maxine-agents.json` (precedence: state file → `pullMode.default` → built-in `off`): the toggle overrides the repo-wide default for this machine until `/maxine-agents:pull` flips it, orchestrate or swarm-pull turn it on, swarm-pull's drain turns it off when both merge caps are the same tier, or a manual edit changes it. At merge time the toggle counts only when no checked-out branch could have planted it (see the `risk.unattendedCap` row of the maxine-agents config spec).
