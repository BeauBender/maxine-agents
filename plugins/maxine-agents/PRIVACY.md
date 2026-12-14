# Privacy

This note covers the `maxine-agents` plugin (the `plugins/maxine-agents/` directory of the `BeauBender/maxine-agents` repository).

- **What it reads and writes.** It reads the repo you opt in and its git and GitHub state, and writes the
  files and remote refs listed in the README under "Network" and "Settings and files it writes". Nothing
  there is repeated here.
- **No personal data, no telemetry endpoint.** The plugin collects no personal data and runs no server of
  its own. It sends nothing to the plugin's authors.
- **Where data goes.** Only to your own git remotes and to GitHub through `gh`: the hosts named by
  `kanban.repo`, `tracker.remote` and the promotion target in `.claude/maxine-agents.json`. That file is
  committed by the repo and can name any host (see [the README's "Config that runs commands" section](README.md#config-that-runs-commands)).
  Issue, pull request, label and ref writes go there and nowhere else.
- **Telemetry.** It is written to local files under `.claude/`, the git directory and
  `~/.claude/maxine-agents/`. It leaves the machine in two ways. Every accepted card's pull request gets a
  receipt comment on GitHub (`receipt.sh`), even with `vsm.durable` off: the session identity, the
  test-run pass and fail counts, the review-catch summary, and a cost row of tokens, tool uses,
  milliseconds and escalations. And with `vsm.durable` on, the Stop hook pushes the metrics refs to the
  tracker remote by itself. `vsm.durable` is off by default, and `/maxine-agents:adopt` turns it on at
  the advisory and gate levels.
- **Retention and removal.** `.claude/.loop-telemetry.jsonl` keeps 14 days
  (`LOOP_TELEMETRY_RETAIN_DAYS`). The merge and review stamps under `.claude/.pr-checks/`, and the review
  reports saved with them, are deleted after 7 days, as are finished agent-ledger records. Everything else
  stays until you delete it; the README's "Uninstall" section lists each file and ref to remove.

Questions go through the README's "Support" section.
