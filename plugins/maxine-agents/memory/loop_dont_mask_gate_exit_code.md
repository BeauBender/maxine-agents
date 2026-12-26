---
name: loop_dont_mask_gate_exit_code
description: "Never pipe a gate through grep/head/tail and read the pipeline's exit code as the gate's result — a bash pipeline's exit status is the LAST command's."
metadata:
  tier: plugin
---

When running a gate script to decide whether to ship, do not pipe it through `grep`/`head`/`tail` and then trust the surrounding command's exit code as the verdict.

**Why:** in bash a pipeline's exit status is the *last* command's, not the first. `./gate.sh 2>&1 | grep foo | head` exits with `head`'s status (near-always 0) regardless of whether the gate passed — and `| head` can truncate the output before the real final verdict line ever prints. Observed in a consumer repo: a filtered capture showed a partial test bundle and no final verdict, leaving a large run's real result ambiguous.

**How to apply:** run the gate to a file and check `$?` separately — `./gate.sh > /tmp/gate.log 2>&1; echo "EXIT=$?"` — then grep the log for the final verdict line. Watch for false-positive matches too (a test *named* `test_failed_something` matches a bare `failed` grep). Only ship after both the real exit code and the final verdict line are confirmed green.

**Backgrounded-gate variant.** Running a gate as a background task with `./gate.sh > log 2>&1; echo "exit=$?"` reports the *shell's* exit (the `echo`'s, i.e. 0), not the gate's. A completion notice claiming "exit code 0" can still hide a real failure. **Rule: for a backgrounded gate, never trust a reported/echoed exit — read the log's own final verdict line, and if the workflow writes a freshness stamp/marker on success, confirm the stamp matches the current commit before believing it's green.** Don't append `; echo "exit=$?"` after a redirect when you actually need that exit code — it destroys the one signal you wanted.

**Set-command variant.** A command never reports success for a value that is not in force: after writing, it reads the effective value back, and when that differs it exits non-zero and names the value in force and why. A `set 6` that stored 6 under a limit of 3 and exited 0 was reported as "the cap is 6" while every spawn past 3 was refused.
