---
name: loop_pull_mode_is_a_toggle
description: "Continuous-pull / \"keep going, don't stop\" nudging is a deliberate, opt-in work-block mode you enter — never an ambient default. An unconditional nag has, in practice, pulled unrelated work into a session that had just finished a conversational turn."
metadata:
  tier: plugin
---

This is a design-rationale lesson, not an incident report: it documents *why* the maxine-agents plugin's own continuation-nudge behavior defaults off, so the default doesn't get "fixed" back into the bug it was designed to avoid.

**The bug this prevents.** An earlier, unconditional version of a Stop-hook nudge always pushed "don't stop — pull the next card" regardless of context. That produced a real failure: an owner asked a question, got the answer, and the session then pulled unrelated backlog work uninvited — because the hook couldn't distinguish "genuinely idle, should keep going" from "just finished answering a question, this is a natural stopping point."

**The fix — precedence, with off as the floor.** Continuation nudging resolves in this order: a per-machine, session-visible, gitignored state file (instant toggle, never committed) → a repo-level config default → the built-in floor, which is **off**. When off, a *safety half* still runs and still reports state (uncommitted work, held claims) — visibility is never suppressed — but the hook never blocks stopping or nudges continuation. When on, it behaves like a genuine work-block mode: it will block a stop and push continuation if there's uncommitted work or an unresolved advisory signal.

**Why default off, specifically:** continuous pull is a mode you deliberately enter for a focused work block, not ambient background behavior. The conversational-turn bug class — a nudge firing after a question-and-answer exchange that was never meant to open a work block — is structurally impossible when the default is off; a project that wants the old always-on feel can still opt in via its own repo-level config, and a session can always flip the state-file toggle on or off directly regardless of that repo default.

**How to apply when building or consuming a similar Stop-hook nudge:** keep the safety-reporting half unconditional (visibility is cheap and never wrong to show), but gate the actual "block and nudge" half behind an explicit, session-visible toggle whose floor is off — never let a nudge default to firing on every stop.

**Recognize the owner's stop by the command, not by an exact argument string.** An owner typed `/maxine-agents:pull off` and, on the next line, another request. The check wanted the arguments to equal `off`, so it refused the stop while work remained. The stop now has a command of its own, `/maxine-agents:pull-stop`, and whatever follows it is the owner's next request, never a reason to ignore the stop. The same holds for any code that reads what a person typed: match the command, and expect more text after it.
