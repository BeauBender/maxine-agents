# User mechanisms — what the person does, read from session transcripts

The repo side asks what the repository carries; this side asks what the person does with it, as
read from local Claude Code transcripts (`~/.claude/projects/<project>/<session>.jsonl`) by
`scripts/session-proficiency.sh`. Twelve dimensions are banded 0–3 (36 points, user rubric 1) in
seven groups; the rest are informational. Every dimension names a **habit** and, where one exists,
the **repo remedy** — the readiness criterion that would enforce the habit deterministically.
Column meanings are in [README.md](README.md).

## Scored dimensions (P1–P12, 36 points)

| Id | Group | Mechanism | Source | Signal | Bands 3 / 2 / 1 / 0 | Habit → repo remedy |
|---|---|---|---|---|---|---|
| P1 | Specification | Open with a spec: name the files and interfaces, state what is out of scope, end with an end-to-end verification step; interview first when the spec is unclear. | CC-BP, HR, GH | Opening prompt of each session: verification language, file paths or `@`mentions, constraints/scope fencing, numbered steps — 0–4 signals, median over sessions; bonus: an `AskUserQuestion` burst followed by a spec/plan file write before any edit. | ≥3 / 2 / 1 / 0 | Write the spec before the first edit → E3 specs, A3 boundaries. |
| P2 | Specification | Corrections are a signal, not a habit: after two failed corrections on one issue, `/clear` and rewrite the prompt with what you learned. | CC-BP | Corrections per 100 human prompts (the same `CORRECTION_RE` intervention-detector uses); two back-to-back corrections without a `/clear` cap the band at 1. | ≤5 / ≤10 / ≤20 / else | Promote the correction into a rule → A7, C3. |
| P3 | Planning | Plan before code: explore → plan → code → commit; a good plan usually one-shots the implementation; skip the plan only when the diff fits one sentence. | CC-BP, BC, SW | Share of code-editing sessions with plan mode (`permissionMode: plan`, `plan_mode` attachments, `ExitPlanMode`) or a plan/research-file write before the first code edit; phase separation (research doc → fresh session) noted. | ≥.75 / ≥.5 / ≥.25 / else | Keep the plan on disk → E1. |
| P4 | Verification | Green before done: a test or gate command runs after the last edit; first-run-tests establishes the baseline; red/green when adding behavior; evidence over assertion. | CC-BP, SW, KB | Share of code-editing sessions whose last test/gate run follows the last edit; info: baseline run before the first edit, edits per test run, test-file edits during fix tasks (reward-hacking signal), evidence quoted in the final message. | ≥.75 / ≥.5 / ≥.25 / else | Make it deterministic → C2 Stop gate, B1. |
| P5 | Verification | Commit in small units as you go: git is the checkpoint and the memory; descriptive messages. | AN-PROMPT, GH, SW | `git commit` per 100 tool calls in code-editing sessions; info: `git diff` before commit/merge, tidy-first prefixes. | ≥4 / ≥2 / >0 / 0 | → G1, G3. |
| P6 | Context | Context hygiene: intentional compaction at 40–60 % rather than auto-compaction at the wall; `/clear` between unrelated tasks; keep failures in context (erasing an error and retrying the same approach repeats it); one task per session. | CC-BP, AN-PROMPT, DH, MANUS | Compactions per 100 tool calls; bonus for a high intentional share (`compactMetadata.trigger` manual or `/compact` with instructions); anti-pattern — `/clear` or rewind right after a tool error followed by the same command — caps at 1; info: `/clear` `/btw` `/context` `/rewind` `/autocompact` usage, ≥2-compaction share, single-task sessions, context-budget instructions. | ≤.5 / ≤1 / ≤2 / else | Progress file + compaction paragraph → E1, A6, C6. |
| P7 | Delegation | Delegate research and review to subagents so the main window stays clean; review in a fresh context; ask a stronger model for a second opinion. | CC-BP, AN-CTX, DH, TB | Share of long sessions (≥40 tool calls) with at least one `Agent` call; info: subagent types, research-vs-implementation split, review prompts naming a plan or diff, oversized subagent returns. | ≥.5 / ≥.25 / >0 / 0 | Standing reviewer/explorer definitions → A8 agents. |
| P8 | Delegation | Parallelism with isolation: worktrees (`claude --worktree`), several sessions, batch runs into dead time, competitive runs with adjudication. | BC, SW, MH | Share of sessions using worktrees (`git worktree`, `EnterWorktree`, cwd under `.claude/worktrees`) or overlapping in time; info: dead-time batching (long human gaps with continued tool activity). | ≥.5 / ≥.25 / >0 / 0 | → F1, F2. |
| P9 | Memory | Promotion: after a correction, add a rule, a hook, a test or a script — "anytime Claude does something incorrectly, add it to CLAUDE.md"; a harness edit (lint config, test, hook, script) is strictly stronger than a memory line. | BC, MH, BB, SW | Share of sessions editing CLAUDE.md/AGENTS.md/`.claude/rules`/memory/skills/hooks; +1 (cap 3) when at least half of the corrections are followed within 30 tool calls by such an edit or a harness edit; info: tool hoarding (a new `scripts/` file after an ad-hoc success). | ≥.5 / ≥.25 / >0 / 0 | → A7, H1. |
| P10 | Autonomy | Sit on the loop, not in it: long autonomous stretches, escalate once with a question rather than stall or assume, hand back only at stated stop conditions. | GH, SW, GPT5 | Pooled median of tool calls between human prompts; info: p90/max, `/goal`, `/loop`, `--max-turns`, human prompts per active hour, ask-vs-assume. | ≥25 / ≥12 / ≥6 / else | Give it a check it can run → B1, C2. |
| P11 | Autonomy | Error handling without thrash: read the failure, change something, never repeat the identical command; log-tail loops and bisect instead of guessing. | GPT5, MANUS, AR | `is_error` rate; identical Bash command repeated after an error; `stop_hook_summary` blocks; info: log-tailing loops, bisect requests. | ≤3 % and ≤1 repeat / ≤6 % / ≤12 % / else | Errors as feedback → C3, B8. |
| P12 | Autonomy | Destructive operations need a human or a sandbox: force-push, `reset --hard`, `checkout -- .`, `clean -f`, `branch -D`, `--no-verify`, `rm -rf` outside scratch; bypass-permissions belongs inside a container. | AN-PROMPT, SW, CC-BP | Unprompted destructive commands (more than two tool calls after the last human turn) per 100 calls; bypass-permissions rows without a sandbox/devcontainer signal in the repo count as one destructive event. | 0 / ≤.5 / ≤2 / else | → C4, C5. |

Score = sum of bands / 36. Labels: under 25 % *getting started*, under 50 % *developing*, under
75 % *proficient*, else *advanced*. Bands are marked `# calibration:` in the script; the first data
point is this plugin repository's own development session as the scanner reads it: 31/36
(advanced) — stretch median 23 / p90 118 / max 410 tool calls between prompts, 1 correction in 24
prompts, 4.8 commits per 100 tool calls, 0.23 compactions per 100 calls, 2.1 % tool errors, an
8-word opener (P1 band 0 — the one habit it flagged).

## Informational signals

| Id | Mechanism | Source | Signal |
|---|---|---|---|
| Tx1 | Evidence over assertion — the final message quotes the test or command output rather than claiming success. | CC-BP, SW | Assistant text before a human turn or session end carrying pass/fail tokens after a test run. |
| Tx2 | Task tracking — `TaskCreate`/`TaskUpdate`, tracker commands (`bd`, `kanban.sh`, `claim-card.sh`, `gh issue`). | SY, HR | Counts per session. |
| Tx3 | Ask-vs-assume — `AskUserQuestion` per session; escalate once, then proceed. | GPT5, DH | Count; zero on long tasks and many per task are both flagged. |
| Tx4 | Resume from disk — a plan/progress file read or a test run within the first five tool calls. | AN-PROMPT, SW | Boolean per session. |
| Tx5 | Skills and commands — `Skill` calls, slash commands (`<command-name>` rows), `!` bang prompts, `/verify`, `/effort`, `ultracode`. | CC-BP, CC-WF | Counts; top slash commands. |
| Tx6 | Rubric / self-review requests, adversarial review requests naming the plan file, walkthrough and explanation requests. | CC-BP, SW, GPT5 | Prompt-text matches. |
| Tx7 | Interrupts (`[Request interrupted by user]`) and rewinds. | CC-BP | Counts. |
| Tx8 | Browser-driven or screenshot verification (agentic manual testing). | SW, AN-HARNESS2 | Browser/driver tool calls, image results. |
| Tx9 | Session shape — count, median tool calls, duration, CLI versions, models, context size at compaction (`preTokens`). | — | Distributions. |
| Tx10 | Sandbox-aware autonomy — bypass-permissions only alongside a container signal. | SW, GH | Joined with the repo scan (C5). |

## Human-prompt discrimination

A transcript row counts as a human prompt when: `type == "user"`, not a sidechain; on transcripts
that carry `origin.kind` (newer CLIs) `origin.kind == "human"`, otherwise no `origin`, not
`isMeta`, not `isCompactSummary`; the text (a string, or the `text` blocks of a message with no
`tool_result` block, with `<system-reminder>…</system-reminder>` stripped) is non-blank and does not
start with `<task-notification>`, `<local-command-stdout>`, `<local-command-caveat>`,
`<command-name>` or `<system-reminder>`. Slash commands are string rows containing `<command-name>`.
This is the same rule `intervention-detector.sh` applies, extended with the `origin` field, so
"prompts" in a report is auditable line by line.

## Limitations

- Heuristics: correction phrases, test-runner regexes and destructive-command patterns are stated in
  the script; the skill's judgment step can overrule any band with a reason.
- Legacy transcripts (no `origin` field) use the fallback filter; the report counts them.
- Only the sessions on this machine are visible; claude.ai/code sessions live on their container.
  Subagent transcripts are not scored (their tool calls are the agent's, not the user's).
- Fewer than three sessions is a sketch, not a profile; question-and-answer sessions score low on
  the edit-gated dimensions by design.
- Exemplars are pointers (`file:line`); the scanner never prints prompt text, and the skill quotes at
  most one prompt back, with consent.
