dev-loop skills (model-invocable prompt packages; each pairs a deterministic engine under
`../scripts/` with a judgment layer in `SKILL.md`).

- `agentic-readiness/` (LOOP76) — score a repository's readiness for long-running autonomous
  sessions: 47 criteria / 49 points across eight families that double as maturity rungs, rubric
  version 2 (harness-aware: a pinned plugin\'s hooks, skills and commands are credited; `--gate` turns the score into a CI or hook gate). `SKILL.md` runs `scripts/agentic-readiness.sh`, folds in `devloop-doctor.sh
  --readiness` when dev-loop is configured, interprets findings against the shared catalogue
  (`../docs/agentic-mechanisms/`), and offers the follow-through (apply small actions, seed cards
  through `adopt-scan.sh --readiness`, `--record` a ledger row). `evals/evals.json` holds its three
  eval prompts. Selftest: `tests/check-agentic-readiness.sh`.

- `agentic-proficiency/` (LOOP77) — score the user's own practices from local Claude Code
  transcripts: 12 dimensions banded 0–3 (36 points, user rubric 1) in seven groups. `SKILL.md` runs
  `scripts/session-proficiency.sh` (jq behind the sanctioned fastpath marker; this repo's sessions
  by default, aggregates + `file:line` pointers, never prompt text), interprets against
  `../docs/agentic-mechanisms/user-practices.md`, asks before quoting an exemplar, and names the
  repo-side criterion that would enforce each habit. Selftest: `tests/check-session-proficiency.sh`.

- `progress/` — what is done, what is left and where the time went, as text charts in the conversation.
  `SKILL.md` runs `scripts/progress.sh` (renders `scripts/progress-data.sh`; 80 columns, no colour) and
  pastes it verbatim. Selftest: `tests/check-progress.sh`.

Everything else on the orchestrate/plan/friction/reflect/pre-pr surface stays a command under
`../commands/` (see `docs/plans/dev-loop-plugin.md` §Part 1 for the skill-packaging slot that is still
open).
