# Agentic mechanisms catalogue

What makes a long-running autonomous coding session succeed, catalogued from primary guidance
(Anthropic, OpenAI), practitioner experience (Willison, Yegge, Huntley, Reed, Ronacher, Hashimoto,
Cherny, Beck, Böckeler, Ball, Karpathy, Horthy, Vincent, Manus, LangChain) and the wider tool
ecosystem, then turned into two measurable rubrics:

- **Repo side** — what the repository carries: `scripts/agentic-readiness.sh` scores it (the
  `agentic-readiness` skill is the judgment layer). Families A–H below, files
  [repo-instructions.md](repo-instructions.md), [repo-verification-enforcement.md](repo-verification-enforcement.md),
  [repo-tooling-state-collaboration.md](repo-tooling-state-collaboration.md).
- **User side** — what the person does, read from local Claude Code session transcripts:
  `scripts/session-proficiency.sh` scores it (the `agentic-proficiency` skill is the judgment layer).
  Dimensions P1–P12 in [user-practices.md](user-practices.md).

Every entry has a **stable id**: never renumbered, never reused (a retired entry keeps its id and a
`retired:` note). The id is the key a scanner line, a ledger row, a filed card and this catalogue share.

## How to read an entry

Each table row carries: **Id** · **Mechanism** (the claim, one line) · **Source** (tag from the table
below; `⚠` marks a source read through a search summary rather than fetched directly — treat the
wording as paraphrase) · **Measure** (`R` repo tree/git, `T` transcript, `N` neither) · **Status**
(`scored` = counted in the rubric, `info` = detected and printed but never scored, `judgment` = only
a reader can decide, `n/a` = catalogued for completeness) · **Probe / action** (the exact heuristic
the scanner runs, and what closes the gap).

A heuristic stated here is a contract: when the scanner is wrong, the row says exactly which grep
misfired, and the skill may waive the finding with a written reason.

## Sources

| Tag | Source |
|---|---|
| CC-BP | Claude Code docs, Best practices — https://code.claude.com/docs/en/best-practices |
| CC-MEM | Claude Code docs, How Claude remembers your project (CLAUDE.md, rules, imports, auto memory) — https://code.claude.com/docs/en/memory |
| CC-HOOKS | Claude Code docs, Hooks reference + guide — https://code.claude.com/docs/en/hooks , https://code.claude.com/docs/en/hooks-guide |
| CC-SKILL | Claude Code docs, Skills — https://code.claude.com/docs/en/skills |
| CC-CTX | Claude Code docs, Context window (compaction survival, auto-compact) — https://code.claude.com/docs/en/context-window |
| CC-SUB | Claude Code docs, Subagents — https://code.claude.com/docs/en/sub-agents |
| CC-WORKTREES | Claude Code docs, Worktrees (`.worktreeinclude`, `worktree.baseRef`, isolation) — https://code.claude.com/docs/en/worktrees |
| CC-SANDBOX | Claude Code docs, Sandboxing — https://code.claude.com/docs/en/sandboxing |
| CC-GOAL | Claude Code docs, `/goal` — https://code.claude.com/docs/en/goal |
| CC-WF | Claude Code docs, Workflows + common workflows — https://code.claude.com/docs/en/workflows , https://code.claude.com/docs/en/common-workflows |
| CC-PLUGINS | Claude Code docs, Plugins + discovering plugins — https://code.claude.com/docs/en/plugins , https://code.claude.com/docs/en/discover-plugins |
| CC-MODS | Claude Code docs, Mods (overview, reference: files, hooks module, trust and admin controls) — https://code.claude.com/docs/en/plugins/mods/overview.md , https://code.claude.com/docs/en/plugins/mods/reference.md |
| AN-PROMPT | Claude prompting best practices (multi-context-window workflows, state management, autonomy vs safety) — https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/claude-prompting-best-practices |
| AN-SKILLBP | Skill authoring best practices (scripts for deterministic operations, plan-validate-execute, progressive disclosure) — https://platform.claude.com/docs/en/agents-and-tools/agent-skills/best-practices |
| AN-HARNESS ⚠ | Anthropic Engineering, Effective harnesses for long-running agents — https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents |
| AN-HARNESS2 ⚠ | Anthropic Engineering, Harness design for long-running application development — https://www.anthropic.com/engineering/harness-design-for-long-running-application-development |
| AN-CTX ⚠ | Anthropic Engineering, Effective context engineering for AI agents — https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents |
| AN-TOOLS ⚠ | Anthropic Engineering, Writing effective tools for agents — https://www.anthropic.com/engineering/writing-tools-for-agents |
| AN-BEA ⚠ | Anthropic Engineering, Building effective agents — https://www.anthropic.com/engineering/building-effective-agents |
| GPT5 ⚠ | OpenAI Cookbook, GPT-5 prompting guide (persistence, context-gathering budgets, tool preambles) — https://cookbook.openai.com/examples/gpt-5/gpt-5_prompting_guide |
| AGENTSMD | AGENTS.md specification and adopters — https://agents.md/ , https://github.com/openai/agents.md |
| GH-BLOG ⚠ | GitHub Blog, How to write a great agents.md: lessons from over 2,500 repositories — https://github.blog/ai-and-ml/github-copilot/how-to-write-a-great-agents-md-lessons-from-over-2500-repositories/ |
| CDX ⚠ | OpenAI Codex docs: AGENTS.md, PLANS.md / ExecPlans, best practices, long-horizon tasks — https://developers.openai.com/codex/guides/agents-md , https://developers.openai.com/cookbook/articles/codex_exec_plans |
| SW ⚠ | Simon Willison: Agentic engineering patterns guide, Designing agentic loops, Vibe engineering, Code proven to work — https://simonwillison.net/guides/agentic-engineering-patterns/ , https://simonwillison.net/2025/Sep/30/designing-agentic-loops/ , https://simonwillison.net/2025/Oct/7/vibe-engineering/ |
| SY | Steve Yegge: Beads, Gas Town — https://github.com/steveyegge/beads , https://github.com/steveyegge/gastown |
| GH | Geoffrey Huntley: how-to-ralph-wiggum — https://github.com/ghuntley/how-to-ralph-wiggum |
| HR ⚠ | Harper Reed: My LLM codegen workflow atm — https://harper.blog/2025/02/16/my-llm-codegen-workflow-atm/ |
| AR ⚠ | Armin Ronacher: Agentic coding recommendations; Tools: code is all you need — https://lucumr.pocoo.org/2025/6/12/agentic-coding/ , https://lucumr.pocoo.org/2025/7/3/tools/ |
| MH ⚠ | Mitchell Hashimoto: My AI adoption journey (harness engineering) — https://mitchellh.com/writing/my-ai-adoption-journey |
| BC ⚠ | Boris Cherny: Claude Code tips (worktrees, plan mode, promote every mistake into CLAUDE.md) — https://howborisusesclaudecode.com/ |
| KB ⚠ | Kent Beck: Augmented coding, beyond the vibes — https://newsletter.kentbeck.com/p/augmented-coding-beyond-the-vibes |
| BB ⚠ | Birgitta Böckeler: Harness engineering for coding agent users — https://martinfowler.com/articles/harness-engineering.html |
| AO ⚠ | Addy Osmani: The 70% problem — https://addyo.substack.com/p/the-70-problem-hard-truths-about |
| TB ⚠ | Thorsten Ball / Amp: AGENT.md, How to build an agent — https://ampcode.com/news/AGENT.md , https://ampcode.com/notes/how-to-build-an-agent |
| AK ⚠ | Andrej Karpathy: agent-optimized docs, autonomy slider — https://karpathy.bearblog.dev/year-in-review-2025/ |
| DH | Dex Horthy / HumanLayer: 12-factor agents, Advanced context engineering for coding agents — https://github.com/humanlayer/12-factor-agents , https://github.com/humanlayer/advanced-context-engineering-for-coding-agents |
| JV | Jesse Vincent: superpowers skills library — https://github.com/obra/superpowers |
| MANUS ⚠ | Manus: Context engineering for AI agents, lessons from building Manus — https://manus.im/blog/Context-Engineering-for-AI-Agents-Lessons-from-Building-Manus |
| LC ⚠ | LangChain: Context engineering for agents (write / select / compress / isolate) — https://www.langchain.com/blog/context-engineering-for-agents |
| JH | Jeremy Howard / Answer.AI: the /llms.txt proposal — https://www.answer.ai/posts/2024-09-03-llmstxt.html |
| AL | agents-lint (instruction-file liveness), agnix, cclint — https://github.com/giacomo/agents-lint , https://github.com/agent-sh/agnix , https://github.com/carlrannaberg/cclint |
| DOSU ⚠ | Dosu: A stale AGENTS.md is worse than no AGENTS.md; documentation freshness in CI — https://dosu.dev/blog/a-stale-agents-md-is-worse-than-no-agents-md |
| CF ⚠ | Cloudflare: internal AI engineering stack (regenerated AGENTS.md at fleet scale) — https://blog.cloudflare.com/internal-ai-engineering-stack/ |
| ECO | Ecosystem scorers and conventions: check-ai, agent-ready, kodus agent-readiness, cli-agent-lint, Keep a Changelog, pre-commit, Mergify test quarantine, lychee — https://github.com/f/check-ai , https://github.com/agent-next/agent-ready , https://github.com/kodustech/agent-readiness , https://github.com/Camil-H/cli-agent-lint |
| FIT ⚠ | InfoQ: agentic fitness functions for evolutionary architecture — https://www.infoq.com/articles/agentic-fitness-functions-evolutionary-architecture/ |

## Scoring

**Repo rubric, version 5** — 47 scored criteria, 49 points, in eight families that double as
maturity rungs in precedence order. The rung a repo stands on is the first family with a gap, and
that is where its first action belongs. D7 (a mod) is optional: it counts toward the score but never
sets the rung or the first gap.

| Family | Rung | Criteria | Points |
|---|---|---|---|
| A instructions & knowledge | Instructed | A1–A10 | 12 (A3 is worth 3) |
| B verification loop | Verifiable | B1–B8 | 8 |
| C deterministic enforcement | Enforced | C1–C8 | 8 |
| D deterministic tooling over prose | Tooled | D1–D7 | 7 |
| E durable state & memory | Durable | E1–E5 | 5 |
| F parallelism & isolation | Parallel | F1–F2 | 2 |
| G git & collaboration hygiene | Collaborative | G1–G5 | 5 |
| H self-improvement loop | Self-improving | H1–H2 | 2 |

Labels by percentage: under 30 % *not ready*, under 55 % *partially ready*, under 80 % *nearly
ready*, else *ready*. Five criteria are **granted when their problem is absent** (A7 and G1 on a
repo too young to judge, A9 when no cross-tool files exist, D6 when there is no dependency manifest,
F2 when nothing gitignored needs propagating), so a bare repo scores 5/49, not 0.

**Harness credit (rubric 2).** A plugin's hooks, skills and commands live under
`~/.claude/plugins`, never in the project tree, so a tree scan under-reports a repo that runs them:
a repo that runs this plugin on itself measured 31/48 (rubric 2) as is and 23/48 with `plugins/` removed from its tree. The scanner now
resolves every plugin pinned in `.claude/settings.json` (`enabledPlugins`, value `true`) to its
installed directory — its own plugin first (the scanner ships inside maxine-agents, so the running copy is
the pinned copy, in a dev checkout and in the install cache alike), then `installed_plugins.json`,
the plugin cache (`CLAUDE_CODE_PLUGIN_CACHE_DIR`, highest version), then a `directory` marketplace —
and credits that plugin's files as a **fallback** on the criteria that measure runtime mechanisms:
A4, A8, D2 (skills), C1, C2, C3, C6, H2 (hooks), H1 (reflect/friction commands), B8 (watchdogs); since rubric 3 also D7 (a pinned plugin that declares a mod).
Repo evidence always wins; a credited line ends in `(via pinned plugin <name>)`, the `HARNESS`
notes say what resolved, and `--json` carries `harness{pinned,resolved,unresolved,credited}`. A pin
that cannot be resolved on this machine earns nothing but the `claude plugin install` hint (the
normal fresh-clone state: a project pin does not auto-install). `--no-harness` scores the bare tree;
`--assume-pin NAME@MARKETPLACE` scores as if the pin existed (what `readiness-apply.sh` uses, so a
dry run sees the findings the pin will leave — C7 still warns, except as a privacy waiver, LOOP151, and
a waived assumed pin earns no harness credit). A maxine-agents repo without a pin gets a
`C7` note: there the pin is the gap, not the hooks. LOOP151: a pin names its marketplace, so when the
project pins nothing and a pin is assumed (or the scanner's own plugin is enabled at user scope), one
cached REST visibility lookup (`lib/redact.sh`) asks whether the pin may be written at all; when the
repo is not provably private and the marketplace not provably public, C7 reads `waived: private
marketplace`: scored exactly like a warn (not passed, 0 of 1 point) but printed as a `waived:` line
with no finding and no action, so the score, maximum, percentage, label, `--require`, first gap and
rung never depend on whether gh answered; the
user-scope install is credited like a pin. `--no-user-scope` drops that user-scope credit and gives
the score any clone and CI reach; `--gate` implies it. The scan scores the checkout it runs
in (`git rev-parse --show-toplevel`), so a worktree scores itself; the header names the tree.

**The gate (rubric 2).** `--gate` enforces `readiness.floor` and `readiness.require` from
`.claude/maxine-agents.json` (`--floor N` / `--require IDS` set them for one run); a violation prints
`gate: FAIL -- …` and exits 1, so the score can hold a CI job or a pre-commit hook. Without an armed
gate the tool stays advisory (exit 0). `--trend` ignores the gate.

**Findings.** Every failed or partial criterion is a finding: priority (`P1` removes the agent's
ability to verify itself — no instructions, dead instructions, no test entry; `P2` removes
enforcement, isolation or durability; `P3` hygiene and ergonomics), effort (`S`/`M`/`L`), evidence
(the measurement), the exact action with its expected effect (`+1 A5`), sources. `--actions` prints
them as a checklist; `--tsv` feeds `adopt-scan.sh --readiness`, which files one card per finding
with a line-free, rubric-stable fingerprint.

**Tracking over time.** Scores are comparable only within a rubric version. `--record` appends a
ledger row carrying the per-criterion vector (`"criteria":{"A1":1,…}`), so any later run can
re-score an older row on the id subset that existed then and print `on the rubric-N subset: x/y
(was a/b on <date>)`. `--trend` re-scores release tags (or six evenly spaced commits) under the
current rubric — history is re-derived from git, never trusted from the ledger.

**User rubric, version 1** — 12 dimensions banded 0–3 (36 points) in seven groups; see
[user-practices.md](user-practices.md). Same rules: stable ids, ledger vectors, bucketed trend.

### Rubric changelog

- **Repo rubric 1** (2026-09, LOOP76): the initial 46 criteria / 48 points. Adding a criterion,
  retiring one, or changing a threshold or heuristic bumps `RUBRIC_VERSION` in
  `scripts/agentic-readiness.sh` and `RUBRIC_MAX` with it; `tests/check-agentic-readiness.sh` pins
  both and the id set, so an unrecorded change fails the suite.
- **Repo rubric 2** (2026-09, LOOP78): same 46 ids and 48 points; four heuristic changes and the
  harness credit above. (1) The instruction set is `CLAUDE.md` plus every `@import` it reaches
  (depth ≤ 4, inside the repo) — A3, A6, A9, A10, B2, B3 and D4 read the whole set, since imports load
  at launch; A5's bridge check stays on the root file. (2) B3 also accepts "invoked/run standalone"
  and "tests individually / on their own / in isolation" phrasing. (3) B6 also accepts a shell gate
  that runs `shellcheck` at `-S`/`--severity` `warning` or `error` (warnings-as-errors for a bash
  codebase) under `tests/`, `scripts/`, a Makefile/justfile, `.githooks/` or a workflow. (4) G3 also
  accepts a `.githooks/` directory, but only when something sets `core.hooksPath` (a setup script,
  Makefile, README or the instructions) — a hook nobody installs is prose. Older ledger rows are
  compared on the same id set; only the version line changes. `--trend` resolves the harness from
  the scanner's own plugin, not from the historical revision.
- **Repo rubric 3** (2026-11, LOOP111): one new criterion, **D7** (ships or uses a Claude Code mod),
  so 47 criteria / 49 points; every other id, point value and threshold is unchanged. A ledger row
  written under rubric 1 or 2 has no D7 in its vector, so the cross-rubric line compares it on the ids
  it has (`on the rubric-2 subset: x/48`), and `--trend` re-scores history under rubric 3. Raw totals
  of rubric 2 and 3 are not comparable by one point; the subset line is. A repo that ships no mod loses
  that one point: D7 is not an absence-is-fine criterion. D7 is the one **optional** criterion: it
  counts toward the score but never decides the rung or `first_gap`, so a repo whose only gap is a mod
  is at the top rung and `readiness-apply.sh` never makes it the plan's `Next:`.
- **Repo rubric 4** (2026-11, LOOP151): same 47 ids and 49 points; five heuristic changes, so raw
  totals of rubric 3 and 4 do not compare (rows of both carry the same ids, so the cross-rubric
  line compares on that set). (1) A10 skips a path git ignores. (2) B4 also credits uncrustify,
  astyle, clang-format, clang-tidy and cppcheck configs anywhere in the tree, and a linter step in a
  CI workflow (comments stripped). (3) B7 counts only executable `tests/check-*.sh` /
  `*invariant*.sh` scripts a gate file names or globs (three, or one the instructions name), never
  one `readiness-apply.sh` generated, and no longer any file merely named `*invariant*`. (4) C7 is
  `waived: private marketplace` (0 of 1 point, no finding, no action; the maximum stays 49) when
  the project pins nothing and a pin may
  not be written there;
  a waived plugin enabled at user scope is credited, but never under `--gate` or
  `--no-user-scope`. (5) G5 also accepts a changelog of any common name that the instructions say
  is updated per release. The scan scores the checkout it runs in, and `--record` writes the main
  checkout's ledger.
- **Repo rubric 5** (2026-11, LOOP152): same 47 ids and 49 points; one heuristic change, so raw
  totals of rubric 4 and 5 do not compare (the cross-rubric line compares on the shared id set).
  B6 also reads the C/C++ build files `CMakeLists.txt`, `meson.build` and `meson_options.txt`, and
  accepts CMake's `COMPILE_WARNING_AS_ERROR` and meson's `werror=true` beside `-Werror`, so a CMake
  or meson tree with warnings-as-errors earns B6 the way a Makefile already did. The B4 and B6
  advice now name the C/C++ tools (text only).
- **User rubric 1** (LOOP77): the initial 12 dimensions / 36 points.

## Prior art and what this pair adds

| Tool | Scores | Gap this catalogue closes |
|---|---|---|
| check-ai (66 checks / 8 categories), agent-ready (9 categories, CI-gating), kodus agent-readiness (39 criteria) | Presence of files: agent configs for ~20 tools, linters, CI, devcontainer, docs, security | Presence only. No operational quality (is the gate one command, is the instruction file a contract), no freshness against code churn, no join to session behavior. |
| agents-lint, agnix, cclint, AgentLint | Instruction-file validity: dead paths, stale commands, frontmatter, hook syntax | Single-file lint; no rubric, no trend, no action plan. A10 (liveness) adopts their core finding. |
| vibe-log, claude-session-analyzer, cc-analyzer | Transcript metrics: prompt quality, thinking depth, tool ratios, cost | Per-session dashboards; no practice rubric, no repo remedy for a user-side gap. |

This pair scores operational quality with stated heuristics, versions the rubric so the ceiling can
move without erasing history, and joins the two views: a user-side habit gap names the repo-side
criterion that would enforce it.

## Limitations

- Heuristics are keyword and path based; the skill's judgment step exists to overrule them, and
  every row here states the exact probe so a misfire is diagnosable.
- Plugin-provided mechanisms are credited only when the project pins the plugin (`enabledPlugins`,
  C7) and the pin resolves on the scanning machine, or when the pin is waived for privacy and the
  plugin is enabled at user scope (LOOP151); an unresolved pin is noted with the install
  command, and a maxine-agents repo without a pin gets the `C7` note. Only runtime mechanisms are
  credited (hooks, skills, commands, watchdogs), never repo-shaped files.
- The transcript scanner sees only the sessions on the machine it runs on; sessions run on
  claude.ai/code live on their own container. Subagent transcripts are not scored.
- Bands and thresholds start from one calibration data point and are marked `# calibration:` in the
  scripts; re-tuning bumps the rubric version.
