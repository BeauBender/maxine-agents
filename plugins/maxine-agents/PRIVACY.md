# Privacy

This note covers the `maxine-agents` plugin (the `plugins/maxine-agents/` directory of the `BeauBender/maxine-agents` repository).

- **What it reads and writes.** It reads the repo you opt in and its git and GitHub state, and writes the
  files and remote refs listed in the README under "Network" and "Settings and files it writes". Nothing
  there is repeated here.
  It also reads session records, the files in which Claude Code keeps your conversations on this machine.
  The Stop hook, the lane scheduler and the pull-mode switch read the current session's record, for API limit
  and overload errors, commands that Claude Code moved to the background, refusals by hooks, whether a tool
  ran after the Stop hook's last refusal, your answers, interrupts and refusals, your last message,
  a stop command of yours that waits in the queue, background tasks that still run, and whether the
  conversation was compacted.
  `agent-cap.sh set` with a number above the configured cap reads your last message there, to see whether you
  asked for that number of agents.
  When an agent ends, a hook reads that agent's record for the same errors,
  moved commands, refusals by hooks and answers, and the checks for a stuck agent read it too. The
  `agentic-proficiency` skill and `/maxine-agents:reflect` read the records of a period, and
  `intervention-detector.sh`, which no hook runs by itself, reads the current turn.
  What the scripts keep from a record stays in files on this machine: `.claude/.loop-telemetry.jsonl` holds
  one row per such error, moved command, refusal by a hook and answer, with its time, its id, values from
  fixed lists and, for an answer, the seconds you took, but no text of the record; that file and
  `.claude/.pull-mode` hold whether you typed the stop command yourself; `.claude/.agent-cap.tsv` holds the
  number of agents you asked for, the end time and the word `owner`, and nothing else of that message is kept
  or sent; `.claude/.pull-mode` and its copy in
  the git directory, which exists only while pull mode is on, can hold the id of your last message; the lane
  journal in the git directory holds a record's path and size, and `.claude/.idle-nudge.log` its time of last
  change; `maxine-agents/stop-state/` in the git directory holds one line per session, in a file named by the
  session's id: a checksum of the Stop hook's last report, when that report was last printed in full and since
  when it is unchanged, whether a refusal printed it, whether the rule text was printed, and the record's size,
  but no text of the conversation; and `.claude/.proficiency.jsonl` holds the skill's scores, when you ask for
  that with `--record`.
  At the start of a session a hook also saves the paths of the files that git neither tracks nor ignores, never
  their content, in `maxine-agents/untracked-baseline/` in the git directory, in a file named by the session's id.
  What `/maxine-agents:reflect` finds can leave the machine: it has Claude file a GitHub Issue for a
  correction, a refused call or a repair by hand that has no card yet, and such an Issue, or a memory note
  once it is pushed (by you, or by the Stop hook when `memory.shared` is on), can describe what happened.
  The cost numbers under "Telemetry" are what Claude Code reports when an agent ends; no script takes those
  from a record. One of the checks for a stuck agent, `detect-budget-blown.sh`, adds up the output tokens in
  the agent's record and prints the sum when it is over the agent's budget; it stores nothing.
- **No personal data, no telemetry endpoint.** The plugin collects no personal data and runs no server of
  its own. It sends nothing to the plugin's authors.
- **Where data goes.** Only to your own git remotes and to GitHub through `gh`: the hosts named by
  `kanban.repo`, `tracker.remote` and the promotion target in `.claude/maxine-agents.json`. That file is
  committed by the repo and can name any host (see [the README's "Config that runs commands" section](README.md#config-that-runs-commands)).
  Issue, pull request, label and ref writes go there and nowhere else.
- **Telemetry.** It is written to local files under `.claude/`, the git directory and
  `~/.claude/maxine-agents/`. It leaves the machine in two ways. Every accepted card's pull request gets a
  receipt comment on GitHub (`receipt.sh`), even with `vsm.durable` off: the session identity, the
  test-run pass and fail counts, the review-catch summary, a cost row of tokens, tool uses, milliseconds
  and escalations, the text of the reviewers' older faults and Notes, and, for a fix, how many places with the
  same fault its search found and how many of them have each kind of answer. When the repository is known to be
  private, the search expression and its paths are posted too, or the reason given with `--no-search`; otherwise
  the receipt only says that they stand in the stamp on the machine that wrote it. In all this text, a private
  key and whatever matches `risk.secretPatterns` (credential shapes) become `[redacted]` for every repository. Unless the repository is
  known to be private, the text is checked further, also with `redact.enabled` off: what the rules in
  [docs/redaction.md](docs/redaction.md) match (names and checkout paths of your private repositories, and
  the terms and card prefixes you list) becomes `[redacted]`, your home directory becomes `~`, and of the
  security review's items only the number is posted. If the checks cannot be made, the text and the counts are
  left out and the receipt says so. And with `vsm.durable` on, the Stop
  hook pushes the metrics refs to the tracker remote by itself. `vsm.durable` is off by default.
  It stands in the repository's committed `.claude/maxine-agents.json`: where that file sets it to `true`, it is on
  for everyone who runs the loop in that repository, whoever committed it. `/maxine-agents:adopt` no longer sets it,
  but earlier versions did at the advisory and gate levels, so look at the file before you start the loop. These records hold text, and
  it is pushed as it was written, without the checks that the receipt makes: the summaries of your corrections
  and other steps by hand (`interventions`); of each review comment on a merged pull request the author, the
  file path and the first 400 characters (`review-feedback`); what a review of a card found, its cause and what
  would have prevented it (`review-catches`); why a card went to a stronger model, with the branch
  (`escalations`); and branch names and why a card is blocked (`vsm`). The rest is card ids, session
  identities, phases, model names, times and counts. Everyone who can read the remote can read them, and
  switching `vsm.durable` off again does not delete what was pushed: the README's "Uninstall" section says how.
- **Retention and removal.** `.claude/.loop-telemetry.jsonl` keeps 14 days
  (`LOOP_TELEMETRY_RETAIN_DAYS`) and the last older pull-mode switch. The merge and review stamps under `.claude/.pr-checks/`, and the review
  reports saved with them, are deleted after 7 days, as are finished agent-ledger records. The test and coverage
  stamps in that folder are deleted after 14 days for a commit and after 7 for a branch; the latest one of each
  (`HEAD-*.json`) stays until the next one replaces it. A fix's list of places
  with the same fault (`reviews/<head>-places.tsv` there: lines of your code, the search and the answers) and the
  copies kept beside it (`.old`, `.old2` and so on) stay on this machine, except for what the receipt posts of them (see
  "Telemetry"); they are deleted after 7 days too, but not while their stamp or the branch they were made on exists. A session's
  files under `stop-state/`, `context-guard/` and `untracked-baseline/` in the git directory's `maxine-agents/` are
  deleted once they are unchanged for more than 7 days and another session writes its first one there. All these
  removals happen only while the loop runs in the repository. When the merge queue's gate fails, its output, with
  whatever the repository's own test command printed, stays in `maxine-agents/swarm/gate-<card>.log` in the git
  directory, readable only by your user account. Everything else stays until a later step of the loop replaces or
  clears it, and what no later step touches stays until you delete it. The README says when helper worktrees,
  `.trash/` and merged branches are removed, and its "Uninstall" section lists each file and ref to remove.

Questions go through the README's "Support" section.
