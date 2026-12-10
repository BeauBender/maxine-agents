---
name: loop_pgrep_f_self_matches
description: "A lane-wait loop using `pgrep -f <pattern>` matches its OWN command line (and any sibling watcher's) if the pattern string appears in the loop's own argv — it can spin forever and report false BUSY. Probe the real binary name with `pgrep -x` instead."
metadata:
  tier: plugin
---

`pgrep -f <pattern>` matches against a process's *full command line*, not just its binary name. A background watcher shaped like `until ! pgrep -f mytool >/dev/null; do sleep 20; done` has the literal string `mytool` inside its own argv (the loop's own shell command line contains the pattern it's searching for) — so its own `pgrep -f mytool` matches *itself*, the loop never observes zero matches, and it spins forever without ever firing its intended action. Two such watchers running concurrently also match *each other*.

**Why this matters:** observed in a consumer repo — several stuck lane-watcher loops (plus other agents' identical wait-loops) kept a `pgrep -f`-based busy check permanently non-empty, so a coordinating process concluded a shared resource was busy when a name-exact probe showed nothing real was actually running. The re-gate could have started immediately; instead it waited on a phantom.

**How to apply:**
- To detect whether a specific real process is running, probe the binary by exact name — `pgrep -x <binary>` — never `pgrep -f <pattern>` for a busy/lane-gate check.
- If a wait-loop is unavoidable, make sure the loop's own command line does not contain the literal pattern being matched (e.g. build the pattern from concatenated pieces in a variable), or just switch to `-x`.
- When a "busy" state persists implausibly long, run `pgrep -fl <pattern>` and eyeball the matches — a self-match or sibling-watcher match is the tell. Kill the stray waiters and re-probe with `-x`.

The whole point of a busy/lane check is to avoid colliding with a real running process; a self-matching probe defeats that by never letting anything start.
