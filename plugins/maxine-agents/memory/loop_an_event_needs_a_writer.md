---
name: loop_an_event_needs_a_writer
description: "A telemetry event that is documented but that nothing writes reads as 'none happened'. A list of events needs a test that each one has a writer and each writer a row in the list, and a start row needs its end row."
metadata:
  tier: plugin
---

**What happened.** The loop's telemetry had helper functions for two events, a permission prompt and a resumed background task, and the reflect pass was told to look for them. No hook or script ever called either function. A count of zero for them read as "none happened". A third event, the start of a wait for the owner, did have a writer, but nothing wrote the end, so an answer after eleven hours left the same row as one after a minute. Five reflections in a consumer repository could not say where the time had gone.

**The rule.** A count of zero is evidence only when something would have written a one. An event belongs in the list when a script writes it, and leaves the list when its last writer goes. An event that stands for a stretch of time is two rows with one shared id; a start without its end is "still open", never "zero seconds". Where a stream cannot see something, its documentation says so, and a reader prints "unknown" instead of a zero.

**How to apply.** Keep one table of events that names the writer of each, and a test that compares it with the scripts in both directions: a listed event that its writer does not write fails, and so does a writer whose event is not listed. Do not count the emit helper itself as a writer, since a helper that nobody calls is exactly the fault. Plant one false event and one false writer in the test, so that both directions are shown to bite. In maxine-agents the table is in `docs/vsm-schema.md` ("Loop-telemetry events") and the test is `tests/check-loop-telemetry.sh`.
