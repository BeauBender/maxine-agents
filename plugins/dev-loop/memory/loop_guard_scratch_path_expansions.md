---
name: loop_guard_scratch_path_expansions
description: "A scratch variable that expands empty turns `>> \"$T/x\"` into a write at `/x` (and an unguarded glob under `$T/` into one at `/`). Guard every scratch-path expansion with `${VAR:?}`, never set the variable in a chain ending in `&`, and write files with printf, not nested heredocs."
metadata:
  tier: plugin
---

A path built from a scratch variable (`"$T/x"`, `"$tmp/x"`) is only as safe as the variable is set. Unset or empty, it collapses to `/x`: a redirect writes at the filesystem root, and an unguarded glob under `$T/` reaches every entry at `/` (`--preserve-root` stops only a bare `/`).

**Two incidents, one session, both subagents in their own worktrees:**
- An implementer's python heredoc failed on an EOF-delimiter clash, so the leftover heredoc body ran as shell lines with `$tmp` never set; the redirect wrote `/rs.log`.
- A reviewer ran `mktemp -d ... && export T=... &`. The trailing `&` backgrounded the whole chain, so `$T` was set in a subshell that the foreground never saw; `>> "$T/rev.out"` wrote `/rev.out`.

Neither stray file did harm, and neither agent may remove a path outside its TMPDIR, so both were left for the owner. The same slip aimed at an `rm -rf` would have been a disaster.

**How to apply (the three rules):**
- Guard every path built from a scratch variable (`$T`, `$TMPDIR`, `$tmp`, `$S`, ...) with `${VAR:?}`, in any command argument or redirect target: `mkdir`, `mktemp -d`, `git init`/`clone`, `cd`, `mv`, `cp`, `rm`, `>`. For example `>> "${T:?}/x"`, `rm -rf "${T:?}/dir"`. An empty or unset variable aborts that command (and the rest of the call, unless it runs inside a subshell or pipeline) instead of resolving to `/`.
- Never set a scratch variable in a command chain that ends in `&`. The chain is backgrounded as a unit, so the assignment is lost. Set it on its own line, in the foreground, then background only the command that uses it.
- Write scratch files with `printf` (or the Write tool) into your TMPDIR, with data as an argument and never in the format string: `printf '%s\n' "$content" > "${T:?}/f"`. Do not nest heredocs: a delimiter clash silently turns file content into shell commands that run with whatever variables happen to be set.

The shell state of one tool call does not carry into the next, so re-establish and re-check `T` in each call that uses it.
