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
The durable cross-VM copy is published per-actor via `vsm-sync.sh` onto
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
| `test_run` | loop-telemetry event, NOT a vsm mark | `stamp-tests-green.sh` (V2) | A gate/test run finished (`suite=`, `outcome=pass\|fail`, `sha=`). It lands in `.claude/.loop-telemetry.jsonl`, which `vsm-report.sh` joins alongside this stream — so the pass-rate is reported, but do not look for it in `.vsm.jsonl`. |
| `progress_sync_failed` | loop-telemetry event, NOT a vsm mark | `pr-progress.sh` | A PR progress sync could not finish (`card=`, `pr=`, `why=`: no repository, no progress data, body read or write failed, deadline spent, start marker without an end marker, block missing or stale after merge). It lands in `.claude/.loop-telemetry.jsonl`; the sync never fails its caller. |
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

- `${CLAUDE_PLUGIN_ROOT}/scripts/vsm.sh` — the emitter (header carries the CLI contract).
- `${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md` — the card/state model these phases track.
