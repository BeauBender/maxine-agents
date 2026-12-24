---
name: loop_a_nudge_never_contradicts_its_own_advisory
description: "A Stop-hook nudge that blocks on 'any advisory line' must not let a back-off advisory become the reason to demand more work; at the cap it prints, or on a declared live wait, the stop is honoured with its reason."
metadata:
  tier: plugin
---

**What happened.** In pull-mode, the maxine-agents Stop hook blocked a stop whenever any advisory line fired. The api-backpressure probe is one of those lines. Its text says "back off NOW: drop to 1-2 concurrent", so the hook printed that advice, then refused the stop and told the session to pull another card. In one consumer, sessions already at two live agents had their stops refused seven times in 20 minutes on one day and more than six times in a row on another. Each refused stop cost a model turn and pushed toward the fan-out the advisory forbids. A declared wait (a sentinel naming the live agents and a deadline) changed nothing, because the hook never read it.

**The rule.** A blocking nudge must not use a signal that says *do less* as its reason to demand *more*. When the session is at the cap the advisory prints, with live, registered agents, or has a declared wait whose targets are all live, honour the stop and print why. Keep refusing for the real reasons: uncommitted work, a stalled lane, a dead or expired wait.

**Say it once.** A report that is repeated word for word at every stop is no longer read, and it costs a model turn's context each time: in one consumer the same alarm about a working agent came back at each start of the watch. Print a state in full when it changes and as one line while it stands, but keep the refusal, its reason and the next step in that line, and print everything again after a compaction, when the session has lost the text. Shorten the text only; the verdict and the count stay as they are.

**How to apply.** When adding an advisory to a hook that blocks on advisories, ask whether the advisory recommends doing less. If it does, give it its own disposition instead of folding it into "actionable work". Have a relaxation only ever turn a refusal into an allow, and fail toward refusing on anything it cannot verify: an unknown wait target, a linked sentinel, a missing deadline, a spawn whose worktree is gone, a record from another session. Test with real processes and worktrees, and pair every refusal case with an allow case. In LOOP117 the refusal cases first passed only because the fixtures had been deleted, and the allow cases showed it.
