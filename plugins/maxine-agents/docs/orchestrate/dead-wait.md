# Waiting on an implementer — probe, recover, never wait blind

Reference for the "Waiting on an implementer" section of `${CLAUDE_PLUGIN_ROOT}/commands/orchestrate.md`
(AI-team S3). The failure this retires is "the orchestrator patiently waited for days": every wait on an
implementer is bounded and probed, and waiting longer is never one of the options.

## Register the lane, then probe instead of waiting

While a spawned implementer is running, register its lane once:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/swarm-lane.sh" set <ID> state=implementing branch=<branch> worktree=<path> transcript=<tasks/*.output path> agent_id=<the worktree suffix after agent-> "touches=<comma-joined output of swarm-touchset.sh extract ID>"
```

On any pause where you would otherwise "wait for it", run
`"${CLAUDE_PLUGIN_ROOT}/scripts/agent-liveness.sh" probe <ID>` instead of waiting blind. The probe reads
only the honest signals — lane-branch tip age and transcript byte-size growth since the last probe (file
mtime is a documented liar: a real one-hour stall advanced mtime with zero new bytes) — and its exit code
is your dispatch table:

- `fresh` (0) — progress observed; keep working on something else.
- `quiet` (10, past `swarm.stallSoftMinutes`) — one nudge via `SendMessage` ("deliver your current state
  now, abbreviated"), then `agent-liveness.sh note-nudge <ID>`; never a second nudge in the same quiet
  spell.
- `stalled` (11, past `swarm.stallHardMinutes`) / `dead` (12) — stand it down now: run the post-mortem
  diagnostics below over its transcript, snapshot its WIP (the branch-push timer has normally pushed it
  already; `"${CLAUDE_PLUGIN_ROOT}/scripts/branch-push.sh" tick` pushes every worktree's branch right
  now), then follow the resume tree at the end of this doc (revive / respawn-from-WIP).

## Mirror the lane as a Task

The lane journal is the record, but the harness's own task list (the `TaskCreate` / `TaskUpdate` /
`TaskList` tools, shown in the status area) cannot see it, so every lane is also one Task: one row per
lane, its state in the subject (LOOP110). `"${CLAUDE_PLUGIN_ROOT}/scripts/lane-task.sh" payload <ID>`
prints the payload from the lane record (`status=`, `subject=`, `activeForm=`, `description=` lines), so the
mirror is deterministic and needs no judgement:

- **Create** right after the first `swarm-lane.sh set <ID> ...` of a lane: `TaskCreate` with the payload's
  `subject`, `description` and `activeForm`. No journal field holds the task id; `TaskList` finds the row
  again by its subject prefix `<ID> lane:`.
- **Update** on every later `swarm-lane.sh set <ID> ... state=<S>`: `TaskUpdate` of that row with the
  payload's new `status`, `subject` and `activeForm` (`lane-task.sh status <S>` alone gives the status
  word).
- **Complete** when the lane's work in this loop is over: `merged` (the PR merged), `pushed` (PR-less
  consumers: the branch is up and the card is in review) and `escalated` (the pickup card carries on as a
  lane of its own) read as `completed`. `human-gate`, `ci-wait` and `failed` stay `in_progress`: the lane
  still needs an action on a later pass. `swarm-lane.sh clear <ID>` changes no Task.

| lane state (swarm-lane.sh) | Task status |
|---|---|
| `spawned` | `pending` |
| `implementing`, `reviewing`, `rework`, `queued`, `merging`, `ci-wait`, `human-gate`, `failed` | `in_progress` |
| `merged`, `pushed`, `escalated` | `completed` |

The tools are not in every session: the harness provides them by default only on some models and
elsewhere on an opt-in (`CLAUDE_CODE_ENABLE_TODO_TOOLS=1`, or a tool named in `--allowedTools`; the current
list and flags: <https://code.claude.com/docs/en/tools-reference#task-tool-availability>); background and
cloud sessions have them on every model. Without them, skip the mirror: the journal and `swarm-lane.sh
list` remain the record, and nothing asks anyone to turn the tools on. The mirror is a view. It gates no
step and is never a reason to pause.

## The spawn watchdog

The watchdog is the mechanical half of this protocol (LOOP112). An orchestrator that ends its turn
waiting on a background subagent is never woken when that subagent stalls, so `agent-watchdog.sh watch`
(armed in step 4, background) polls every registered spawn and exits 2 with a verdict line when one needs
you; the line carries the card, age, quiet time and the action. Per verdict:

- `never-started` / `quiet` — nudge it once (`SendMessage`, identity check first), then
  `"${CLAUDE_PLUGIN_ROOT}/scripts/agent-watchdog.sh" ack <agent-id> nudged`.
- `stalled` — respawn from the WIP branch (per the resume tree below), then
  `... ack <agent-id> took-over`.
- `worktree-gone` — no completion was recorded; review its branch, then `... ack <agent-id> took-over`.
- `expired` — decide (respawn from the WIP branch or let it run), then `ack`.

Re-arm the background `watch` after every ack while spawns are still live. A paused host looks like a
stall; the watchdog re-baselines on a clock jump and reports nothing for that pass, so a verdict right
after a resume is real.

## Foreground gates

Implementers run every gate foreground and never end their turn waiting on a backgrounded command — a
backgrounded child dies with the turn, and nothing can detect the stall until you look. Two mechanical
backstops exist (both config-gated, see the configuration spec): `deny-agent-background.sh` (blocks a
`run_in_background` / shell-`&` call from an implementer's own worktree, when `guards.agentBackground` is
on) and `check-still-actionable.sh`'s liveness reporting on Stop. Neither is a substitute for the brief's
own no-backgrounding line (step 4) — a `SendMessage`-revived implementer is not reliably backstopped by
the hook, only by the brief text you re-assert on every revive.

## The orchestrator-side tell

A final report containing "waiting for the monitor/notification/gate" (or the report arrives but the
card's gate never ran) means the implementer is dormant, not done — stand it down and respawn: a fresh
implementer recovers its committed WIP branch immediately (the escalation path in step 6), never wait for a notification that
structurally cannot fire.

## Post-hoc diagnostics

`${CLAUDE_PLUGIN_ROOT}/scripts/detect-dead-wait.sh <transcript-path>` and
`detect-budget-blown.sh <transcript-path>` are post-hoc diagnostics over an agent transcript JSONL —
best-effort checks a SubagentStop-style hook (or you, by hand) can run to flag either failure mode after
the fact.

## Resuming a dead or stalled agent's WIP

`isolation:"worktree"` has no base-branch parameter — a fresh spawn always starts from `main`. Decision
tree:

- Worktree still alive (`git worktree list` shows it) → `SendMessage`-revive (preserves everything,
  cheapest, but re-assert the brief as above). Not once the agent is 24 h past its first spawn and quiet: a
  nudge does not end its `expired`, only new activity of the agent does, so ack it `took-over` / `abandoned`
  and spawn fresh (LOOP266).
- Worktree reaped but the branch survives → fresh spawn, explicitly briefed to `git fetch` and
  `git reset --hard refs/heads/<b>` (`refs/remotes/origin/<b>` when only the remote has the branch) as its
  first step, then verify `git branch --show-current` matches before doing anything else.
- Either way the fresh brief tells the agent to start every commit subject with `<card id>: ` and to commit only on the worktree branch it was given.

Never merge a "resumed" agent's result without confirming it actually built on the WIP branch, not a
fresh `main`.
