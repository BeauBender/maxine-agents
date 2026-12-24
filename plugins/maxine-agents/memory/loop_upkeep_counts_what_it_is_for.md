---
name: loop_upkeep_counts_what_it_is_for
description: "A trigger for upkeep counts the thing that the upkeep is about, a postponed criterion carries its age and what will start it, and the size of a pull request is judged on the real diff. Leave tests and texts out of the architecture review's line count, and write a wait where the loop reads it."
metadata:
  tier: plugin
---

An upkeep rule that counts something near its subject fires at the wrong time, or never.

**The failure mode.** The architecture review was due after 3,000 changed lines of any kind. In one consumer it was called for 8 times in three days; one of those windows was filled by a single pull request, more than half of it tests and documents, and six of the reviews cost a pull request and a full CI run each. In the same repository, criteria that were closed as `moved to #N` made follow-up tickets that waited for a date or a measurement, and nothing showed their age or whether anything would start them. 12 of 59 pull requests were over the repository's own size limit, and nothing said so once the real diff existed.

**The rule.**
- Count what the work is about. `cadence.archReview.exclude` names the paths whose lines say nothing about the architecture (tests, documents, pins). A volume trigger still never fires on idle time.
- A follow-up that waits says for what, where the loop reads it: `depends_on:`, or a `gate:` of `not-before:<ISO time>` or `check:<script>`. A date in prose starts nothing. `kanban-groom.sh moved` lists each one with its age and flags those that nothing will start.
- Size is planned on the card and checked on the diff. `pr-advice.sh` says when a pull request is over `prs.adviseLines`; split it, or answer with a `Size:` line.

**How to apply:** when a reminder fires too often, look at what it counts before you raise its limit. When you close a criterion as moved, open the ticket it moved to and make sure that something there can start it.
