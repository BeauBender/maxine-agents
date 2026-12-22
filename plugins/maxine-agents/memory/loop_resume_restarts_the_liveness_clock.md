---
name: loop_resume_restarts_the_liveness_clock
description: "A resumed agent (SendMessage on a finished subagent) is a new run: its never-started and quiet clocks start at the resume, not at its first spawn. A liveness check that keys on first-spawn time reports a working second round as never-started."
metadata:
  tier: plugin
---

Resuming a finished subagent (a reviewer's second round, an implementer sent back with feedback) starts a new run on an old ledger row. Any liveness judgment has to treat it as one.

1. **A resume is a new run.** `SubagentStart` re-registers the terminal row: state goes back to `running`, and the first run's beats, nudges and verdicts are cleared. The row's `spawn_ts` stays (age and the cap are real age), so the clocks that judge liveness must restart from a separate resume stamp. `agent-watchdog.sh register` writes `resume_ts` on a resumed row, the same field a paused host uses, and the never-started and quiet clocks measure from the newer of `spawn_ts` and `resume_ts`.
2. **Evidence is judged per run.** A read-only reviewer writes no commit and no changed file; its only evidence is tool-call beats. After the first run's beats are cleared, a row judged from its first spawn has no evidence at all and reads never-started the moment it is running again, minutes into a healthy round.
3. **A finished agent that was not resumed stays finished.** A terminal row is reported `already done` and is not live; only a re-register (or a tool-call beat, which also revives a row, except the end beat of `SubagentHandback`, which finishes it) makes it live again. Do not "fix" a stale verdict by treating every finished row as alive.
4. **When you hit it anyway,** `agent-watchdog.sh ack <id> nudged` and re-arm the watch; it is a false verdict, not a stuck agent.

**Why:** a `maxine-agents:review-security` agent finished a report and was resumed for a second round; `watch` reported it never-started and exited 2 while it was working, and the orchestrator had to ack it and restart the watch.
