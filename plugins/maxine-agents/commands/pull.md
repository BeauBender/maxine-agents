---
description: "Turn pull-mode on, or report it: on|status. On makes the Stop hook nudge continuation and card-pulling; /maxine-agents:pull-stop turns it off. Writes the gitignored per-machine .claude/.pull-mode state file; overrides pullMode.default for this machine until toggled."
argument-hint: "on|status"
---

You are toggling pull-mode. This command was started with `/maxine-agents:pull [args]`; the first argument is `on` or `status` (none: run `status`). Any other argument but `off`: print `Usage: /maxine-agents:pull on|status` and change nothing. Run it only when the owner invoked this command, typed or named in their own words; a run the session entered on its own leaves the mode as it is.

`off` still works and does what `/maxine-agents:pull-stop` does: follow `"${CLAUDE_PLUGIN_ROOT}/commands/pull-stop.md"`.

**What pull-mode is:** maxine-agents' Stop hook (`hooks/check-still-actionable.sh`) reports safety state (uncommitted work, held claims) on every Stop: in full when it changes and at least once an hour while something is held, else in one line. Whether it goes further, BLOCKING the stop and nudging continuation, is gated by pull-mode, which defaults to **off** (owner-corrected design: continuous pull is a deliberate work-block mode you enter, not ambient behavior, so a plain conversational turn never gets an uninvited "pull the next card" nudge). `/maxine-agents:orchestrate` and `/maxine-agents:swarm-pull` also turn it on at the start of an invocation. `/maxine-agents:pull on` is machine-wide (every session in this checkout); the loops' own on (`pull-mode.sh on --session`) applies only to the session that ran it, and `/maxine-agents:pull-stop` clears either. With pull mode on, a card `swarm-scheduler.sh next` would start is itself a reason the Stop hook refuses a stop (LOOP430). The loops' on can carry `--scope "<card ids and epic:<name> items>"` when the owner limited the run, and then only those cards count, for the Stop hook and for the drained check of `off`; the machine-wide on has no scope, so every ready card counts.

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

3. Otherwise, confirm the new mode to the user in one sentence: **"Pull-mode is now ON — the Stop hook will nudge continuation and card-pulling until you run /maxine-agents:pull-stop."** (`/maxine-agents:orchestrate` and `/maxine-agents:swarm-pull` also turn it on at the start of an invocation.) Include the helper's `set by` line, and any `replaced the off set by` line, in the reply.

## `status`

Run `"${CLAUDE_PLUGIN_ROOT}/scripts/pull-mode.sh" status` and report it: the effective mode and which precedence tier won (state file / `pullMode.default` config / built-in `off`), without toggling anything. Useful to sanity-check before `on`.

## Notes

- When to stop: the **Keep going** rule in this repo's CLAUDE.md (the
  `<!-- maxine-agents:adopt -->` section that `/maxine-agents:init` and
  `/maxine-agents:adopt` write). The Stop-hook nudge carries its own stop list for
  ranking the next card, so a repo whose CLAUDE.md predates the rule is still
  covered.
- The state file **wins over** `pullMode.default` in `.claude/maxine-agents.json` (precedence: state file → `pullMode.default` → built-in `off`): the toggle overrides the repo-wide default for this machine until `/maxine-agents:pull on` or `/maxine-agents:pull-stop` flips it, orchestrate or swarm-pull turn it on, or swarm-pull's drain turns it off once `pull-mode.sh off` finds the loop drained. An off written by hand over an armed on is not trusted (see `hooks/README.md`). At merge time the toggle counts only when no checked-out branch could have planted it (see the `risk.unattendedCap` row of the maxine-agents config spec).
