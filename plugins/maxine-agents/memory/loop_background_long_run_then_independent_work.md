---
name: loop_background_long_run_then_independent_work
description: "A long build/test/gate run: launch it as a background task, do work that touches neither the run's tool nor its shared state while it runs, resume on the completion notice. Never poll, never start a second colliding run. A hang sends no notice: the run carries a wall ceiling and the wait a progress check-in."
metadata:
  tier: plugin
---

The positive counterpart to "don't run two of these at once": when a run will take minutes, do this instead of waiting idle.

1. **Launch it as a background task.** Note its task id.
2. **Do work that touches neither the run's tool nor any state it shares.** Safe: editing cards, writing memory, reading source, drafting a PR body, docs updates. Not safe: a second invocation of the same build/test tool (shared build cache or shared runtime state corrupts both), any operation on the same shared external resource the run is exercising, or launching a process the run itself manages.
3. **Resume on the completion notification — do not poll.** The harness re-invokes you when the background task exits; that is the signal to read the result and continue. Spending tool calls on status checks or sleep-loops to babysit a healthy run is wasted.

**Why:** observed in a consumer repo — many "waiting: run in progress" checkpoints landed across a working window, each one correctly parking a background run instead of either colliding a second run or burning calls polling. The failure mode this prevents on both sides: starting concurrent work that corrupts shared state, or sitting idle when there's disjoint work available.

**One nuance — the task's own stdout may stay empty mid-run.** Some long-running scripts redirect their tool's output to a log file and only surface it at the very end, so the task-level output looks blank until completion. If you genuinely need a progress peek (confirming a run isn't wedged), tail the log file directly — don't conclude "nothing is happening" from an empty task output. If a run exceeds its expected envelope, peek the log once to distinguish healthy-long from wedged; don't kill it blindly.

**Foreground-timeout trap.** A run that legitimately takes longer than your tool's foreground timeout cap will be killed mid-run if you foreground it with a timeout — even if it was passing. A truncated log from a killed-but-passing run looks like a failure when it isn't. Always background a run that can plausibly exceed the cap; reserve foreground-with-timeout for genuinely short gates.

**A hang never sends the completion notice.** Rule 3 trusts the notice, and a run that spins forever never exits, so an orchestrator that ends its turn "waiting" with no deadline waits forever. Every wait therefore carries two bounds:

1. **The run has its own wall ceiling**, so a hang becomes a named failure instead of silence: the plugins repo's `tests/run-all.sh` kills a check past `RUN_ALL_CHECK_TIMEOUT` (`FAIL  <check>  (TIMEOUT after Ns)`; a consumer's own runner has no such ceiling unless it adds one), merge-gate boxes the suite with `MERGE_GATE_TIMEOUT`, and a one-off command goes through `devloop_bounded` (lib/bounded.sh), never bare.
2. **The wait has a check-in sized to the run's expected duration**, armed before the turn ends. It inspects progress, not liveness: the log still growing, the current check's name changing, no child stuck at high CPU with a long elapsed time. A live process is not a working one.

**Incident (LOOP335):** a hook spun at 100% CPU on a 70 KB input (a quadratic bash 3.2 substitution); an unattended gate run sat on it for about 8 hours, and two agents reported "waiting on own background work" the whole time, until the owner asked.
