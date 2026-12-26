# Value-stream telemetry — the `.vsm.jsonl` contract

The schema for `scripts/vsm.sh`'s stream (AI-team V1). **Doc-as-contract**
(same rule as the marketplace repo's `docs/config-spec.md`): a new phase
word, field, or event kind lands HERE in the same PR that emits it —
undocumented telemetry is a bug.

## Purpose

Lean value-stream measurement per card: when work was pulled and by whom,
time in each phase, how many review/rework cycles it took, where queue
time and waste accumulate, and what each phase cost (via the join with
`.model-spend.jsonl`). The reader is `scripts/vsm-report.sh`; `/maxine-agents:reflect`
consumes its output for longer-horizon reflection.

## Stream

`<repo>/.claude/.vsm.jsonl` — tier-c (machine-local, gitignored),
append-only, one JSON object per line, retention-rotated on each emit
(`VSM_RETAIN_DAYS`, default 90). `VSM_LOG` overrides the path (tests).
Only with `vsm.durable` on (off by default), a durable cross-VM copy is published per-actor via `vsm-sync.sh` onto
`refs/maxine-agents/vsm/<actor>/<stream>` — one ref per actor AND stream; the actor is the
clone's `<machine token>/agent/<nonce>` (LOOP162: one set per clone, not per conversation), or an
explicit `MAXINE_AGENTS_SESSION_ID`
(lib/ref-store.sh) — the local file is a
write-through cache, never the system of record for reflection.

Two silent write-guards: the `vsm.enabled` knob (default `true`), and the
tier-c coverage guard — on the default path an emit only writes when
`git check-ignore` confirms the path is ignored, so instrumented scripts
can never dirty a consumer tree that hasn't run `/maxine-agents:init` yet
(the LOOP25 incident class). An explicit `VSM_LOG` bypasses the guard.

## Record shape

```json
{"ts":"2026-08-27T18:00:00Z","event":"phase","card":"LOOP42","phase":"implement",
 "actor":"a1b2c3d4e5f60718/agent/ab12cd34","via":"kanban.sh","model":"sonnet","tokens":81234}
```

Required: `ts` (ISO8601 UTC), `event`, `card`, `phase`, `actor`
(`devloop_session_identity` — `<machine token>/agent/<sid>`, lib/session-id.sh).
Everything else is optional `k=v` context; bare-integer values are JSON
numbers, all else strings. Common optional fields: `via` (the emitting
script/command), `model`, `tokens`, `tool_uses`, `rounds`, `pr`, `branch`,
`reason`.

## Event kinds

- **`phase`** — the card ENTERED this phase now. Residence in a phase =
  this record's `ts` to the card's next `phase` record. Emitters are
  stateless; durations are computed by the reader, so a crash mid-phase
  loses nothing.
- **`mark`** — a point-in-time fact that does not change residence
  (a merge landing, an escalation, a conflict, a gate run).

## Phase vocabulary

| Phase | Kind | Emitted by | Meaning |
|---|---|---|---|
| `pull` | phase | `claim-card.sh` (claim success) | Card claimed — work started; queue time = filed→pull. |
| `plan_start` / `plan_end` | phase | command prose (orchestrate/plan) | Decomposition/planning window. |
| `spawn` | mark | command prose | An implementer was spawned (`model=`). |
| `implement` | phase | `kanban.sh move <id> in-progress` | Implementation residence. |
| `review_start` / `review_end` | phase | `kanban.sh move <id> review` / command prose (`rounds=`, `tokens=`) | Review window; cycles via `rework` marks. |
| `rework` | mark | command prose | One rework round sent back (`rounds=`). |
| `pr_open` | mark | command prose / merge-queue | PR opened (`pr=`). |
| `rebase` / `conflict` | mark | `merge-queue.sh` (S4) | Integration rebase ran / hit conflicts. A rebase onto the pushed head of a lane waiting on CI (`merge.speculationDepth`) carries `on=<card>` (LOOP675). |
| `merge_queued` | phase | `merge-queue.sh add` (S4) | Waiting in the integration queue. |
| `gate_start` | mark | `merge-queue.sh` | The merge gate is about to run on the rebased head; gate time = `gate_start` to `ci_pass` or `gate_fail`, queue wait = `merge_queued` to `gate_start`. |
| `ci_pass` | mark | `merge-queue.sh` (S4) | Integration gate green on the rebased head. |
| `gate_fail` | mark | `merge-queue.sh` | The merge gate was red on the rebased head (exit 11); not emitted when the gate could not run (exit 14). |
| `risk_tier` | mark | `merge-queue.sh` (FSD-1) | The change's risk tier on the rebased head (`tier=L\|M\|H`, `merge=auto\|human`); `human` means the queue held it for a person (exit 16). |
| `ci_checks` | mark | `merge-queue.sh` (FSD D1 follow-up) | The PR's own checks as read before the merge (`state=pass\|fail\|pending\|none\|unavailable`, `pr=`); `fail` → exit 18, `pending` past `merge.ciTimeoutMinutes` → exit 17. |
| `ci_reentry` | mark | `merge-queue.sh` (FSD D1 follow-up) | A `ci-wait` lane re-added with its local tip and pushed head unchanged and its base unchanged, or moved with the pushed head contained in it (LOOP670: merging the base changes nothing): the run skipped rebase, gate, push, PR lookup and receipt and went straight to the checks read (`pr=`). |
| `merged` | mark | `ship-finish.sh` (post verify-merged) | PR confirmed merged (`pr=`). |
| `done` | phase | `kanban.sh move <id> done` | Terminal residence; lead time = pull→done. |
| `released` | mark | `ship-finish.sh` (post claim release) | Claim released — lane fully closed. |
| `escalated` | mark | `escalate-card.sh` | Thrash escalation filed (`wip_branch=`). |
| `blocked` | mark | command prose | Externally blocked (`reason=`). |
| `swarm_target` | mark | `swarm-target.sh plan` (LOOP105) | One swarm's aggregated impact target, anchored on the swarm's first card (`swarm=`, `kind=cycle_hours\|tokens\|metric:<name>`, `target=` a two-decimal sum, `cards=`, `members=` comma-separated ids, `seq=` the re-plan counter). The latest event per `swarm=` wins. |
| `swarm_actual` | mark | `swarm-target.sh actual` (LOOP105) | A measured value for a `metric:<name>` swarm (`swarm=`, `value=` a positive decimal of at most 2 places, anchored on a card id matching `[A-Z]+[0-9]+`); `cycle_hours` and `tokens` swarms take their actual from the member cards' own `done` events and `tokens`, never from this mark. |
| `backlog` / `staged` | phase | `kanban.sh move` to those states | Re-filed / staged residence. |

Script-side emits above are deterministic instrumentation (already wired);
"command prose" rows are called out explicitly in the owning command doc.
`.model-spend.jsonl` (model-telemetry.sh) stays authoritative for spend —
`vsm-report.sh` joins the two on `card`. Where a card has no `implement` or
`review_start` phase residence (the loop does not move cards through
in-progress or review), the report takes the stage time from the card's spend
rows instead: the summed `duration_ms` of rows with `outcome` `implement` or
`review`, and rework rounds from `rework` marks, else from the count of spend
rows with `outcome` `rework`. A stage with data from neither source prints `-`.
`model-telemetry.sh spend` accepts only `implement|review|rework|plumbing`.

## Loop-telemetry events

The second stream, `<repo>/.claude/.loop-telemetry.jsonl` (`scripts/loop-telemetry.sh`): machine-local,
gitignored, 14 days (`LOOP_TELEMETRY_RETAIN_DAYS`; the newest older `pull_mode` row stays, so that the mode at their
start is known), one `{"ts":...,"event":...}` object per line. No event of this
table is in `.vsm.jsonl`; `vsm-report.sh` joins the two. `tests/check-loop-telemetry.sh` fails for an event here that
its writer does not write, and for a writer whose event is not here.

| Event | Writer | Fields and meaning |
|---|---|---|
| `test_run` | `stamp-tests-green.sh` | A gate or test run finished (`suite=`, `duration_s=`, `outcome=pass\|fail`, `sha=`). |
| `coverage` | `stamp-coverage.sh` | A coverage run was stamped (`total=`, `floor=`, `delta=`, `sha=`, `command=`). |
| `api_throttle` | `check-api-throttle.sh` | One quota or rate-limit answer of the API (`id=`). |
| `api_unavailable` | `check-api-throttle.sh` | One overload, 5xx or stream error of the API (`id=`). |
| `background_move` | `check-api-throttle.sh` | The harness moved a running command to the background (`id=`, `kind=time_limit\|message`, `gate=yes\|no\|unknown`: whether the command holds `gate.test`, `gate.merge` or `merge-gate.sh`). |
| `hook_refusal` | `check-api-throttle.sh` | A hook refused a tool call or a stop (`id=`, `hook=` one of this plugin's hooks or `other`, `class=pr\|merge\|branch\|worktree\|agents\|reviewer\|redact\|pull_mode\|context\|stop\|other`). |
| `wait_on_user` | `emit-loop-telemetry.sh` | The loop began to wait for the owner (`kind=question\|approval`, `reason=`, `id=`). |
| `wait_on_user_end` | `check-api-throttle.sh` | The owner answered or turned the call down (`id=` of the start row, `kind=`, `waited_s=`). A start row whose `id` has no end row is a wait that is still open, never one of zero seconds. |
| `pull_mode` | `pull-mode.sh` | Pull mode was set (`value=on\|off`, `by=`). |
| `pull_mode_off_refused` | `pull-mode.sh` | An off was refused because work remains (`reason=`). |
| `pull_mode_unproven_off` | `check-still-actionable.sh` | A stop found an off without proof over an armed on. |
| `stop_refusal_cap` | `check-still-actionable.sh` | A stop was let through at `pullMode.maxRefusalsPerTurn` (`refusals=`, `cards=`, `lanes=`). |
| `agent_stall` | `agent-watchdog.sh` | A verdict on a quiet agent (`agent=`, `card=`, `verdict=`, `minutes=`). |
| `risk_gate` | `guard-risk-tier.sh` | A pull request merge was judged (tier and answer). |
| `push_guard` | `guard-push-protected.sh` | A push to a protected branch was blocked. |
| `read_denied` | `context-guard.sh` | A whole read was over the limit (`tool=`, `reason=`, `kb=`, `mode=`); written in advisory mode too. |
| `read_allowed_ranged` | `context-guard.sh` | A range read of a large file passed (`tool=`, `kb=`). |
| `card_filed` | `file-card.sh` | A card was filed (`card=`, `origin=`). |
| `card_door` | `file-card.sh` | The door for review findings answered (`answer=`, `reason=`, `mode=`, `origin=`, `finding=`). |
| `progress_sync_failed` | `pr-progress.sh` | A PR progress sync could not finish (`card=`, `pr=`, `why=`: no repository, no progress data, body read or write failed, deadline spent, start marker without an end marker, block missing or stale after merge). The sync never fails its caller. |
| `access_limit` | `access-apply.sh` | An interaction limit was set or renewed (`repo=`, `limit=`, `expires_at=`, `reason=`). |

`screen_locked_block` has no writer in the plugin: a repository's own gate script may write it
(`loop-telemetry.sh screen-locked-block <suite>`), so a count of zero says nothing. `gate_stall` (`cause=`, `gate=`,
`elapsed_s=`) comes from another plugin: `lib/with-stall-watchdog.sh` of `swift-gates` writes it when the gate script that
uses it has loaded `loop-telemetry.sh`.

The rows of `check-api-throttle.sh` are read from the end of a transcript (at most 4 MiB, for at most 5 seconds): the
session's at every stop, a subagent's when it ends. `ts` is the event's own time, and `id` (the row's uuid or the tool
call's id in the transcript) is what keeps an event that is read again, or by a second session, from a second row. The
row holds nothing else of the transcript, and the counts are not proof against a hostile tool, whose answer can imitate
a refusal or a move. One reader writes at a time; another one that comes meanwhile writes nothing and leaves its events to the
next stop. What it does not see: an event further back than 4 MiB at the next stop, an agent that ended without its stop
hook or while another reader was writing (a killed one counts for up to two minutes), an agent whose record takes longer
than the 5 seconds to read, everything while `probes.apiThrottle` is false, and a `background_move` of a client that sets
neither `timedOutAfterMs` nor `backgroundedToDeliverMessage: true`.

`<repo>/.claude/.agent-terminations.jsonl` gets one row per ended agent whose worktree is removed (`lib/worktree-sweep.sh`): `agent`, `branch`,
`commits_ahead`, `dirty_files`, `snapshot`, `head` (the branch's tip, after the snapshot) and `pushed` (`yes`, `no` or
`unknown`: whether a remote-tracking ref on this machine holds `head`; no network call is made).

## Swarm targets (LOOP105)

`/maxine-agents:plan` step 3 puts `impact: <kind>=<number>` on each leaf card
(see kanban-schema.md §Impact estimate) and `swarm-target.sh plan` records the
sum as a `swarm_target` mark. `vsm-report.sh --swarms` lists the marks
(tab-separated, oldest first); `vsm-dashboard.sh` shows per swarm the target,
the actual and the gap (actual - target). Actual is summed from recorded events
only: `cycle_hours` = the members' pull->done lead time in hours, `tokens` = the
members' recorded tokens, `metric:<name>` = the latest `swarm_actual`. It reads
`pending` until every member card is done (or a metric actual exists). A re-plan carries an increasing `seq`, and the latest (`ts`, `seq`) per swarm wins even within one second. A non-numeric `swarm_actual` value is ignored. `--days N` drops targets planned before the window, so a swarm planned earlier does not appear; a swarm planned inside the window reads its members' full history, so members that finished before the window still count: with `--days` the member values (lead time, tokens) come from full history, not the window (LOOP275).

`plan` runs under one lock for all swarms: the directory `.swarm-target.lock/` beside the vsm log (`.claude/.swarm-target.lock/` on the default path), holding the holder's PID in `owner`. It is released on exit, INT and TERM, a holder removes it only while it still carries that PID, and a lock older than a minute (a kill -9) is broken in place by the next plan. Known limit: two plans that see the same stale lock can both break it, and the worst case is a duplicate `seq` after a lock has already gone stale. `plan` refuses a relative `VSM_LOG`, one with `.` or `..` segments, one whose directory resolves (symlinks followed) to `/`, and a lock path that is a symlink or not a real directory (never followed), and with vsm off or the log not ignored it records nothing and creates no directory. Consumer `.gitignore` guidance: besides `.claude/.*.jsonl`, ignore `.claude/.swarm-target.lock/`.

## See also

- `${CLAUDE_PLUGIN_ROOT}/scripts/loop-telemetry.sh` — the emitter of the loop-telemetry events.
- `${CLAUDE_PLUGIN_ROOT}/scripts/vsm.sh` — the emitter (header carries the CLI contract).
- `${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md` — the card/state model these phases track.
