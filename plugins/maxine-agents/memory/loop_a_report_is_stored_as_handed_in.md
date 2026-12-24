---
name: loop_a_report_is_stored_as_handed_in
description: "Save a reviewer's report exactly as the agent handed it in before stamping it: a shortened, merged or retyped report is the orchestrator's text under the reviewer's name. `review-stamp.sh write` marks each pass handed-in, not-matched or unknown."
metadata:
  tier: plugin
---

A review stamp is evidence only when the report behind it is the reviewer's own text, so the orchestrator copies the report and does not write it.

**Why:** the stamp recorded a checksum of whatever file the orchestrator saved, so it proved that the file had not changed since, not that a reviewer wrote it. A reflection in a consumer repository named the gap: a report that the orchestrator shortened, merged or wrote from memory was stamped like the reviewer's own, and what it lost on the way (an older fault, a Note, a proof) reached neither the receipt nor the next panel, with nothing to show the loss.

**How to apply:**
- Save the whole report with the Write tool, first line to last, before you judge or summarize it. White space at the end of a line, empty lines before the first one and one indentation that every line shares do not matter; every other change does.
- On `not-matched`, save the report again from what the agent handed in and run `write` again. Never edit a report to make it stamp: when the report itself is wrong, ask the reviewer for a corrected one, and its second report counts as well.
- `unknown` means that this machine has no record for that pass and commit (an older client, a review outside the plugin, a reviewer started as a general agent and not as `review-<pass>`). It is not a fault.
- `review.reportSource: block` refuses a report that does not match. The mark shows a careless copy, not a hostile one: a session that means to deceive can write the record itself.
