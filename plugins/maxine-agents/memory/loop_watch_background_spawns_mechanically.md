---
name: loop_watch_background_spawns_mechanically
description: "Ending your turn to wait on a background subagent means nothing wakes you if it stalls. Spawns are registered by a hook and watched by agent-watchdog.sh; arm it, and never read a transcript's size or mtime as proof of life."
metadata:
  tier: plugin
---

A background implementer can stall, never start, or lose its worktree, and an orchestrator that has ended its turn "to wait" is not re-invoked by any of those. The only things that wake a session are a background command exiting and a hook firing.

1. **Registration is mechanical.** The `SubagentStart` hook (`hooks/agent-spawn-ledger.sh`) writes every spawn into a ledger inside the git dir, and tool-use events beat it. You never register a spawn by hand and cannot forget to.
2. **Arming is yours, and the Stop hook enforces it.** Right after spawning, run `agent-watchdog.sh watch` as a background command. It is silent while spawns are healthy and exits 2 with one verdict line when one is not, which re-invokes you. While a live spawn has no watchdog (or an un-acked verdict), `check-still-actionable.sh` refuses to end the turn, with pull mode on or off (`swarm.watchdogEnforce`).
3. **Act on the verdict, then ack it.** Nudge once for `never-started`/`quiet` (`ack ... nudged`); respawn from the WIP branch on `stalled` or review the branch on `worktree-gone` (`ack ... took-over`). Re-arm the watch afterwards.
4. **A paused host looks exactly like a stall.** When the machine is suspended, every process freezes while the wall clock jumps, so the first pass afterwards sees an hour of silence from a healthy agent. The watchdog re-baselines on a clock jump (a gap far larger than its poll interval), reports nothing for that pass, and measures quiet time from the resume. Any liveness check of your own must do the same.
5. **A transcript's size or mtime is not a liveness signal.** An mtime can advance while the content is frozen, and a frozen size says nothing while the agent is busy writing files. Honest signals are commits ahead of base, changed-file times in the worktree, tool-call beats, and a live process working inside the worktree.

**Why:** a background implementer went quiet while its orchestrator had ended the turn waiting for it; nothing woke the session. Separately, a host pause twice produced false stall verdicts on healthy agents until the watchdog learned to re-baseline.
