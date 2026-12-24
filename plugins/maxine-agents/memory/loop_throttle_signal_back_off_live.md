---
name: loop_throttle_signal_back_off_live
description: "Repeated \"hit your limit\"/429/overloaded responses mean the API is throttling THIS session right now — stop launching fan-out, drop concurrent agents to 1-2, serialize, tighten calls. React to the live signal, not just a static pre-flight rule."
metadata:
  tier: plugin
---

When the harness returns repeated throttle/overload responses mid-session — usage-limit messages, rate-limit errors, "too many requests," "overloaded," or a stream error — the API is rate-limiting or shedding load *for this session right now*. Treat it as live backpressure and immediately reduce spend rate, instead of retrying into the same wall.

**Concrete response, in order:**
1. **Stop launching new fan-out.** Don't start a new parallel-agent batch while throttle responses are landing. Let in-flight agents finish; don't add more.
2. **Drop concurrent agent count to 1–2.** If running several parallel isolated-worktree subagents, finish the current batch and run the next items serially until it subsides.
3. **Serialize heavy tool/MCP calls too.** Throttling is per-session spend across everything — parallel agents, large tool responses, and wide fan-outs all count. Use fewer, more targeted calls; don't re-read what's already in context.
4. **On a transient server-side overload specifically** (not a usage cap): a short pause then retry is reasonable — but don't *increase* concurrency into it.
5. **Don't burn budget on speculation while throttled.** This is exactly when expensive verification cycles and one-change-at-a-time discipline matter most — each retry into a throttle is wasted spend.

**Why:** observed in a consumer repo — a retrospective transcript scan found hundreds of throttle/overload events across a heavy work window, detected only after the fact. The Stop hook now reads the session's record and prints a line that says to back off, but only at the end of a turn. Within a turn it is still the model that has to notice the signal and change posture in the moment.

**How to apply:** this is the *live, in-flight* reaction, complementary to a pre-flight quota-aware batching rule (see that lesson) — that one sets expectations before a batch starts; this one is the moment throttle responses start landing, decrease spend now rather than continuing to fire at a static ceiling.
