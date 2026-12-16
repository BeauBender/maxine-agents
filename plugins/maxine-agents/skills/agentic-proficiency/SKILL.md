---
name: agentic-proficiency
description: Score the user's own agentic-coding practices from the Claude Code session transcripts on their machine (opening-prompt spec quality, plan-before-code, tests after edits, correction rate, context hygiene, delegation to subagents, worktree parallelism, promotion of corrections into rules and tools, autonomy stretch, error handling, destructive-command posture, commit cadence), then recommend the next habits with sources, the repo-side mechanism that would enforce each one, and a trend over time. Use this whenever the user asks how they are doing with Claude Code, wants their sessions or prompting reviewed, scored or coached, asks whether they use plan mode, subagents, worktrees or context well, asks what to do differently to make autonomous sessions succeed, or wants to see progress since last month. Read-only, local transcripts only, aggregates and pointers never prompt text.
---

This is coaching, so two things matter more than the numbers: the report
must never surprise the user with their own words, and the advice must be
few and concrete. The scanner is deterministic and prints aggregates plus
`file:line` pointers; you turn that into two or three habits worth adopting
next, each tied to the repo-side mechanism that would enforce it.

## Step 1 — Run the scanner

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/session-proficiency.sh"
```

Defaults: the transcripts under `~/.claude/projects` whose own `cwd` is this
repository, the last 30 days, the 25 most recently modified. Widen with
`--days N`, `--sessions 0`, or `--all-projects` for a cross-repo profile;
`--brief` prints only the score, the group scores and the next habits;
`--json` when you need the per-session facts; `--trend` when the user asks
about progress (ISO-week buckets, month buckets beyond 120 days, and a
first-half versus second-half delta).

Two notices to relay verbatim when they appear: the scanner needs `jq`
(it prints one line and exits 0 without it), and zero matching sessions
usually means the sessions ran on claude.ai/code, whose transcripts live on
their own container, not on this machine.

## Step 2 — Interpret against the catalogue

Read `${CLAUDE_PLUGIN_ROOT}/docs/agentic-mechanisms/user-practices.md` for
the claim, source, signal, bands and habit behind each dimension (P1–P12)
and the informational signals. Then apply judgment the scanner cannot:

- **Sample size.** Fewer than three sessions is a sketch; say so and do not
  rank habits from it.
- **Session kind.** Question-and-answer sessions score low on the edit-gated
  dimensions (P3, P4, P5) by design — the scanner marks those as neutral
  when there are no code edits at all, but a mix of chat and code sessions
  still pulls shares down. Read the per-session facts before blaming the
  habit.
- **Mobile and remote openers** are short by nature; a low P1 on those is
  not a spec problem.
- **Corrections** are the intervention-detector's regex; a "no," that was a
  genuine answer to a question is counted too. Look at one pointer before
  calling P2 a habit.
- **Destructive commands** are flagged only when unprompted (more than two
  tool calls after the last human turn) and outside scratch paths; a
  bypass-permissions session counts as one event only when the repo shows
  no sandbox or devcontainer.

Pick two or three habits, not twelve. Prefer the ones whose repo remedy is
cheap (a Stop hook, a plan file, a `.worktreeinclude`) because those turn a
habit into a mechanism — the point of the whole exercise.

## Step 3 — Exemplars, with consent

The report ends with pointers (`transcript.jsonl:line`) to the user's own
prompts: the lowest-spec openers, corrections, destructive commands. Before
opening one, ask with `AskUserQuestion` whether they want a prompt quoted
back. Quote at most one, and never paste transcript text into files,
issues, PRs or commit messages.

## Step 4 — Report

Lead with the score line (score, percentage, rubric version, label), then
the group scores, then the two or three habits with their source tags and
repo remedies, then one paragraph on what the user is already doing well
(the bands at 3 are real strengths — say so). Offer `--actions` for the
full checklist and `--trend` for progress. If the user wants to track
progress, run with `--record` (numbers only, into
`.claude/.proficiency.jsonl`, already gitignored by maxine-agents' tier-c
patterns); the next run prints the delta, and an older-rubric row is
compared on its own dimension subset.

## Notes

- Read-only: the scanner writes nothing except the ledger row `--record`
  asks for; nothing is synced anywhere.
- Subagent transcripts are not scored — their tool calls are the agent's,
  not the user's.
- Related: the `agentic-readiness` skill (the same question asked of the
  repository), and `/maxine-agents:friction` / `/maxine-agents:reflect` for the loop's
  own telemetry.
