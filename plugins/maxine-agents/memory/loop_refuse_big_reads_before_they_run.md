---
name: loop_refuse_big_reads_before_they_run
description: "Keep big file and log reads out of the main session's context by refusing them BEFORE the read (contextGuard hook), not by counting after it. Main thread only (a payload with agent_id is a subagent), ranged reads always pass, plain-worded texts, a counter that resets at compaction and survives parallel Reads, fail open."
metadata:
  tier: plugin
---

An after-the-fact read counter plus a Stop line ("session Read volume ~9797KB into main context")
changed nothing in a consumer repo: the line was jargon with card ids, repeated on every stop with
the same number for 16 hours (the counter froze while Reads continued and never reset at compaction,
so "into main context" was false), and advice after a read cannot un-read it.

**Rule:** enforce before the read, in plain words, with honest state (`hooks/context-guard.sh`,
`contextGuard.*`, `docs/context-guard.md`):
- main thread only: a hook payload from inside a subagent (Explore included) carries `agent_id`;
  gate it and delegation breaks;
- refuse a whole read of a log-shaped path or an over-size file; always allow a line range (a ranged
  `Read` still satisfies read-before-edit); say what to do: an Explore agent for a conclusion,
  offset and limit for lines to edit; images and paged PDFs are not text and are not judged;
- the counter counts main-thread reads only, resets at SessionStart `compact`, advances on every
  read after the first (a freeze test), and is an append per read summed on read, because Claude
  Code fires parallel Reads and a read-modify-write loses most of them;
- measuring a ranged read is capped (lines x 4096 bytes), or one huge single-line file stalls every read;
- the Stop notice prints once per threshold crossing and goes to the user (systemMessage), not the model;
- every error path allows the read and logs it; the guard refuses a read, it never blocks a session;
- close the shell back door too (cat/head/tail/sed -n of one file) and allow any shape the parser
  cannot follow.
