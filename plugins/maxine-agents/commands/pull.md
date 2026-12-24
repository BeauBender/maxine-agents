---
description: "Turn pull-mode on, off, or report it: on|off|status. On makes the Stop hook nudge continuation and card-pulling; off leaves it reporting safety state only. Writes the gitignored per-machine .claude/.pull-mode state file; overrides pullMode.default for this machine until toggled."
argument-hint: "on|off|status"
---

You are toggling pull-mode. This command was started with `/maxine-agents:pull [args]`; the first argument is `on`, `off` or `status` (none: run `status`). Any other argument: print `Usage: /maxine-agents:pull on|off|status` and change nothing. Run it only when the owner invoked this command, typed or named in their own words; a run the session entered on its own leaves the mode as it is. While work remains, an off goes through only when the owner typed `/maxine-agents:pull off` (otherwise only once the loop is drained); see `off` below.

**What pull-mode is:** maxine-agents' Stop hook (`hooks/check-still-actionable.sh`) reports safety state (uncommitted work, held claims) on every Stop: in full when it changes and at least once an hour while something is held, else in one line. Whether it goes further, BLOCKING the stop and nudging continuation, is gated by pull-mode, which defaults to **off** (owner-corrected design: continuous pull is a deliberate work-block mode you enter, not ambient behavior, so a plain conversational turn never gets an uninvited "pull the next card" nudge). `/maxine-agents:orchestrate` and `/maxine-agents:swarm-pull` also turn it on at the start of an invocation. `/maxine-agents:pull on` is machine-wide (every session in this checkout); the loops' own on (`pull-mode.sh on --session`) applies only to the session that ran it, and `off` clears either. With pull mode on, a card `swarm-scheduler.sh next` would start is itself a reason the Stop hook refuses a stop (LOOP430). The loops' on can carry `--scope "<card ids and epic:<name> items>"` when the owner limited the run, and then only those cards count, for the Stop hook and for the drained check of `off`; the machine-wide on has no scope, so every ready card counts.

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

   While an on is in force (the state file says `on`, or the on left its armed marker at `.git/maxine-agents/pull-mode-armed`), the helper writes `off` only in one of two cases, and records which as a fourth line (LOOP663):
   - **The owner typed `/maxine-agents:pull off`** (`by: owner`), whatever work remains: the last owner message in this session's transcript is that command. The helper reads the one `<session id>.jsonl` under `${CLAUDE_CONFIG_DIR:-~/.claude}/projects/`. The same text in a tool result, a row a tool produced, a task notification, an agent's own text or a hook message is not the owner's.
   - **The loop is drained** (`by: drained`): `swarm-scheduler.sh next` has no card to spawn and no hold (at cap, load or throttle) with a ready card in the run scope waiting behind it, no lane is active, no subagent is live, the merge queue is empty, and `risk.unattendedCap` and `risk.autoMergeCap` resolve to the same tier. Cards the scheduler skips as undeclared or conflicting do not count; the helper lists them.

   Otherwise it refuses: exit 1, nothing written, and on stderr `pull-mode: refused:` with what remains (the cards ready to spawn, the hold, the active lanes, the live subagents, the queued merges, different merge caps, or a reader that could not be read) and the line that the owner can type `/maxine-agents:pull off` to stop anyway. When the owner's command cannot be checked at all (jq is not installed, the process has no session id, or there is not exactly one transcript for it), the refusal says which, and instead of asking for the command it prints the owner's own way out: from the owner's own terminal, remove the armed marker and the state file (their paths are printed) and run `pull-mode.sh off`. That step is the owner's, never the agent's. Each read is time-boxed (the ready list and the scheduler 40 s each, the lanes, the spawn ledger, the merge queue and the caps 10 s each); a read that times out counts as unreadable and its line says so. A refused off emits a `pull_mode_off_refused` telemetry event with its reasons. A repository that never turned pull mode on, or an old one-word `off` file with no on before it, writes `off` as before.

   Turning pull-mode off is also how an owner parks a session ("stop pulling and prepare to exit"), so the helper then publishes every worktree branch holding commits this session made (`branch-push.sh final --worktrees`: plain push, never the default/protected branch, never forced; branches in `branchPush.localOnly` are skipped and named) and prints one `ok:` / `skipped:` / `other-lane:` / `refused:` line per branch, with the remote branch URL and compare link. An `other-lane:` line is a swept lane of a card another session claims (LOOP158): it is not this session's to publish and does not fail the helper. If any line says `refused:` the helper exits non-zero: the mode is off, but the work is NOT safe to leave. Fix the refusal (or push that branch yourself) before telling the owner the session is ready to exit.

   If you post a handoff or park comment on a card, use `"${CLAUDE_PLUGIN_ROOT}/scripts/handoff-note.sh" --card <id> --issue <n> --note "<text>" <branch>...` — it pushes first, refuses (and posts nothing) if a branch is not on the remote, and puts the branch links in the comment. Never type a branch name into a comment that is not on the remote.

2. The mode is off only when the helper printed its read-back line `pull-mode: off (`. If it exits non-zero after that line, the off took but its branch sweep refused a branch: surface the `refused:` branch lines verbatim; the mode is off, but the work is not safe to leave. Any other non-zero exit (no read-back line: the off was refused and what remains, the repo root couldn't be resolved, `.claude/` isn't writable) leaves the mode as it was: surface the helper's stderr verbatim — do NOT report success, and never write `.claude/.pull-mode` another way (a hook refuses it, and the Stop hook ignores an off without its proof line).

3. Otherwise, confirm the new mode to the user in one sentence: **"Pull-mode is now OFF — the Stop hook reports safety state only — no auto-pull."** Include the helper's `set by` line in the reply.

## `status`

Run `"${CLAUDE_PLUGIN_ROOT}/scripts/pull-mode.sh" status` and report it: the effective mode and which precedence tier won (state file / `pullMode.default` config / built-in `off`), without toggling anything. Useful to sanity-check before `on`.

## Notes

- When to stop: the **Keep going** rule in this repo's CLAUDE.md (the
  `<!-- maxine-agents:adopt -->` section that `/maxine-agents:init` and
  `/maxine-agents:adopt` write). The Stop-hook nudge carries its own stop list for
  ranking the next card, so a repo whose CLAUDE.md predates the rule is still
  covered.
- The state file **wins over** `pullMode.default` in `.claude/maxine-agents.json` (precedence: state file → `pullMode.default` → built-in `off`): the toggle overrides the repo-wide default for this machine until `/maxine-agents:pull` flips it, orchestrate or swarm-pull turn it on, or swarm-pull's drain turns it off once `pull-mode.sh off` finds the loop drained. An off written by hand over an armed on is not trusted (see `hooks/README.md`). At merge time the toggle counts only when no checked-out branch could have planted it (see the `risk.unattendedCap` row of the maxine-agents config spec).
