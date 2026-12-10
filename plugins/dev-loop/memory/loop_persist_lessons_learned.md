---
name: loop_persist_lessons_learned
description: "The moment \"lesson learned\" (or \"next time I'll...\") appears in a turn, the memory file must already be written — not narrated, not deferred to a later tool call."
metadata:
  tier: plugin
---

If a turn-end summary contains *"lesson learned,"* *"next time I'll…,"* or *"for the next round I'd…,"* the corresponding memory entry must already be persisted before that summary is sent — not a follow-up tool call later, not a TODO.

**Why:** observed in a consumer repo — a session closed out a multi-agent round with a "lesson learned: tell agents to commit" line in its summary, but hadn't actually saved anything. The owner had to ask "did you persist that?" A learning that lives only in the conversation transcript dies with the session; it teaches nothing to the next one.

**How to apply:** treat the words "lesson learned" / "next time" / "for the next round" as commitments, not narration. Before they appear in a final summary, the corresponding memory file (or equivalent durable doc) change must already be on disk. If the learning is general enough to apply beyond one project, write it as a general-purpose memory; if it's specific to the current project's workflow, extend that project's own instructions doc instead. Both, when the audience genuinely overlaps.

**Counter-example:** not every retrospective observation is worth persisting. "The run took longer than expected" or "the request got clarified" is turn-local context, not durable guidance. The signal is durability — if applying the lesson would change a default decision in a similar future situation, it belongs in memory; if not, it's just narration.
