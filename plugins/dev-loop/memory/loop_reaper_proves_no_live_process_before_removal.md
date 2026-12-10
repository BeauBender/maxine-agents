---
name: loop_reaper_proves_no_live_process_before_removal
description: "A worktree reaper must prove no live process is inside a worktree before removing it, and a liveness check it cannot answer means KEEP. An opt-in probe that is inert by default is not that proof."
metadata:
  tier: plugin
---

A reaper that deletes a worktree (SubagentStop hook, sweep, orphan cleaner) must first prove that no process other than its own ancestry has its cwd at or under that worktree. If it cannot prove it, because the snapshot failed, timed out, or the tool is missing, it keeps the worktree and writes one audit line. Removal is the irreversible side, and a kept worktree costs only disk until the next sweep.

**Why this matters:** two live cases from a consumer repo. A probe agent's worktree was removed while a `sleep` still had its cwd inside it. An implementer whose backgrounded >600 s selftest reached SubagentStop lost its worktree while a bash/sed process was still running in it; the work survived only through an auto-snapshot commit. The plugin's only liveness check was an opt-in build-process probe that is empty by default, so by default nothing was checked.

**How to apply:**
- Take one process-table snapshot (`lsof -d cwd -F pcn`) before the first removal decision. Bound it with a background-and-kill watchdog; stock macOS has no `timeout`.
- Resolve the worktree with `cd <p> && pwd -P` and compare against lsof's own spelling: equal, or starting with `<path>/`. `/tmp` vs `/private/tmp` and symlinked paths must not hide a match.
- Exclude only the hook's own ancestry (walk `ps -o ppid= -p` up from `$$`). Any other process counts, whatever it is.
- Put every removal path behind the same gate: scoped teardown, no-id sweep, orphan-directory sweep. A new removal path without the gate is the bug again.
- Sanity-check the snapshot itself (it must list the hook's own pid); an empty or garbled listing is "could not tell", not "nobody is inside".
- A consumer that runs its own reaper sets `worktree.reaper: "consumer"` so the plugin's hook removes nothing.
- Test it with a real `(cd "$wt" && exec sleep 60) &`, not a mocked lsof, plus a mutation probe with the gate neutralized.
