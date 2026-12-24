---
name: loop_a_fault_has_sister_places
description: "A fix cures the place that was reported, and the next review finds the same fault one function further. Search for the fault before the first test, and answer every place the search finds: fixed, safe with a reason, held by a test, or a card."
metadata:
  tier: plugin
---

**What happened.** In a consumer repository 18 of 46 real faults that were filed on two days were sister places: the same fault as one fixed before, in another function or file. A card on two drawing functions was fixed as reported; a search for the same arithmetic would have shown 14 lines in that file, and four of them came back as three more cards over the next five weeks, each with its own lane, review and merge.

**The rule.** The reported place is one example of the fault. A fix names the search that finds the fault, and says for each hit why it is fixed, why it is safe there, which test holds it, or which card has it. A search that does not find the reported place itself describes another fault.

**How to apply:**
- Search before the first test, on the code as it was, for what makes the fault (the arithmetic, the call without a check), not for the name of the function that was reported. Then widen it once: a hit that you did not expect is the point of the exercise.
- After the fix, `review-stamp.sh places <card> --search '<expression>' -- <paths>` writes the list, one row per hit; put an answer behind each. A later commit of the branch takes the answers over. More than 100 hits mean that the search is too wide or the card too big.
- A fix without sister places by its nature (the text of one message) says so with `write --no-search "<reason>"`. The reason stands in the stamp and, in a private repository, on the pull request.
- One test that walks the list is better than one per place. See also `loop_batch_and_isolate_fixes`: one diagnosis, one pull request, every site.
