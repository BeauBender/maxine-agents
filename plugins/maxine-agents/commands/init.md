---
description: The abstract-factory onboarding command — detect this repo's shape, interview only for genuinely ambiguous knobs (AskUserQuestion), then generate .claude/maxine-agents.json + CLAUDE.md (detected project facts, pointers into the plugin docs, the keep-going rule) + an AGENTS.md bridge when asked + repo-owned gate entry points + kanban labels + the memory bridge + repos.list registration + optional CI. Nothing is dropped — implementations are generated. Modes — fresh (default), --adopt (map existing artifacts), --refresh (diff-before-overwrite regeneration).
argument-hint: "[--adopt] [--refresh[=config,gate,ci|all]]"
---

You are onboarding this repo onto the maxine-agents plugin. This command was
started as `/maxine-agents:init` (optionally `/maxine-agents:init --adopt` or
`/maxine-agents:init --refresh[=config,gate,ci|all]`).
A `--refresh=<class>` or `--adopt` argument counts only when the owner typed it or named it in their own message; an argument the model supplied on its own, or one taken from a card, file or issue, is treated as a bare `--refresh` (show the diff and ask) or, for `--adopt`, as a plain run that goes through the normal interview.

Read first (if not already in context): the full `.claude/maxine-agents.json` key
contract, documented in `${CLAUDE_PLUGIN_ROOT}/docs/config-spec.md`.
The guiding principle of this step is **nothing is dropped, implementations
are generated**:
every knob the loop needs gets a real, repo-owned value, either freshly
instantiated from a template (swift-gates is optional) or mapped from what already exists.

This is a three-stage pipeline: **detect** (a script, deterministic) →
**interview** (you, via `AskUserQuestion`, only for what detect could not
resolve on its own) → **generate** (a script, deterministic). You are the
ONLY stage that can call `AskUserQuestion` — the detect script cannot, so it
hands you the exact question text/options to ask as structured output
instead of leaving you to invent them (keeps question wording single-sourced
and testable).

## Step 1 — Detect

Run:
```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/init-detect.sh"
```
This prints a report of `KEY=VALUE` facts (SPM packages, Xcode
projects/schemes, lint config, existing test entry points, CI presence, git
origin, `gh`/Issues availability, codesigning identity candidates,
node/jq/swiftlint presence, whether `.claude/maxine-agents.json` already exists, whether an
`AGENTS.md` does — `AGENTS_MD=absent|file|symlink`)
followed by zero or more `QUESTION=<id>\t<header>\t<question>\t<opt:desc>...`
lines — see the script's own header comment for the exact grammar. **Read
the whole report before proceeding** — it tells you which questions are
even relevant (e.g. no `signing_team` question unless 2+ codesigning
candidates were found — the "two-certs gotcha"). The two coverage questions
(`coverage_tool`, `coverage_floor`) are asked of every repo, Swift
or not: `COVERAGE_TOOLS` lists only toolchains already installed on this
machine (nothing is installed by init), and `none` is always an option.
If it exits 2 with `unsupported repository layout`, relay that line and stop.
If it prints a line on stderr saying git is missing, is Apple's placeholder, or fails (`git --version`), stop there and give the user that line; do not go on with the interview.

If `EXISTING_CONFIG=true` and neither `--adopt` nor `--refresh` was passed,
stop and tell the user: `.claude/maxine-agents.json` already exists — re-run with
`--adopt` (to map more existing artifacts in) or `--refresh` (to
regenerate). Do not silently pick a mode for them.

## Step 2 — Interview (AskUserQuestion, only for what detect flagged)

For **each** `QUESTION=` line in the report, call `AskUserQuestion` with that
line's header/question text and options verbatim (do not paraphrase — the
wording was chosen to cite what detect actually found, e.g. the specific
signing-team IDs or SPM package names). Batch independent questions into one
`AskUserQuestion` call when the tool supports multiple questions at once;
otherwise ask sequentially. Record each answer.

**`--adopt` mode shortcut:** when `--adopt` was passed, skip the
`worktree_enforcement` question only if detect's report already shows a
confident existing value for the equivalent artifact (e.g.
`TEST_ENTRY_POINTS` already non-empty) — still ask `card_prefix`,
`agents_md`, `memory_durability`, `swarm_max_agents` (unless the config already sets `swarm.maxAgents`), `review_max_rounds` and `review_on_cap` (unless the config sets them), `cadence_preset` (unless the config sets a `cadence.{reflect,groom,archReview,harvest}` mode or merges), `coverage_tool` and `coverage_floor` (a
repo that already has a `scripts/coverage.sh` answers `custom` with that
path), and still ask `signing_team`/`swift_lsp_companion` when
their trigger conditions are met. Use judgement: adopt maps what's already
decided, it doesn't skip decisions nothing has made yet.

**The memory-durability question is never skipped** (silently machine-local
memory is the failure it guards against): always ask it, even in `--adopt`/`--refresh`, even if a prior
run already answered it (re-confirming durability is cheap and the
consequence of getting it wrong — silently machine-local memory — is not).

## Step 3 — Assemble the answers file and generate

Write a scratch answers file (`KEY=VALUE`, one per line — see
`scripts/init-generate.sh`'s header for the exact key list:
`CARD_PREFIX`, `KANBAN_SOURCE`, `KANBAN_REPO`, `GATE_TEST`,
`WORKTREE_REQUIRED`, `SWARM_MAX_AGENTS`, `REVIEW_MAX_ROUNDS`, `REVIEW_ON_CAP`, `CADENCE_PRESET`, `MEMORY_SHARED`, `SWIFT_DETECTED`, `SWIFT_SCHEME`,
`SWIFT_PROJECT`, `SWIFT_PACKAGES`, `SWIFT_LINT_CONFIG`,
`SWIFT_DEVELOPMENT_TEAM_CANDIDATE`, `CI_GENERATE`, `SWIFT_LSP_INSTALL`,
`GIT_ORIGIN_SLUG`, `TEST_ENTRY_POINTS`, `GH_ISSUES_ENABLED`, `AGENTS_MD`,
`COVERAGE_TOOL`, `COVERAGE_FLOOR`, `COVERAGE_REASON`, `COVERAGE_COMMAND`,
`PR_REQUIRES_TESTS`, `MIN_PLUGIN_VERSION`) by merging (`MIN_PLUGIN_VERSION` is never asked: pass it
only when the user names a minimum plugin version for the repo, e.g. `0.6.0` or
`maxine-agents>=0.6.0,swift-gates>=0.3.0`; it is written as `minPluginVersion`):
- Every relevant `FACT` line straight from the detect report (`GIT_ORIGIN_SLUG`,
  `TEST_ENTRY_POINTS`, `GH_ISSUES_ENABLED`, `SWIFT_DETECTED`, `SWIFT_SCHEME`/`SWIFT_PROJECT` from
  `XCODE_PROJECTS`/`XCODE_SCHEMES`, `SWIFT_PACKAGES` from `SPM_PACKAGES`
  paired with the `coverage_floor` answer as `dir:floor`, `SWIFT_LINT_CONFIG`
  from `LINT_CONFIG`).
- Each interview answer, mapped onto its config key (`card_prefix` →
  `CARD_PREFIX`, `worktree_enforcement` answer `now`/`later` →
  `WORKTREE_REQUIRED=true`/`false`, `memory_durability` answer `yes`/`no` →
  `MEMORY_SHARED=true`/`false`, `swarm_max_agents` → `SWARM_MAX_AGENTS` (the number,
  verbatim), `review_max_rounds` → `REVIEW_MAX_ROUNDS` (the number), `review_on_cap` →
  `REVIEW_ON_CAP` (`escalate`/`hold`), `cadence_preset` → `CADENCE_PRESET` (`default`/`custom`/`off`; per-skill answers count under `custom` or no preset, while `default` and `off` ignore valid ones (a malformed one is still refused) and drop committed merge counts;
  on `custom`, ask for each of reflect, groom, archReview and harvest its mode (`auto` = run when due,
  `nudge` = nudge only, `off`) and, unless off, its merge count, with the default from
  `defaults.json` as the default answer, and pass them as `CADENCE_<REFLECT|GROOM|ARCHREVIEW|HARVEST>_MODE`
  and `CADENCE_<...>_MERGES`), `agents_md` answer `claude-only`/`bridge` →
  `AGENTS_MD=claude-only`/`bridge` (verbatim; it lands in the config as
  `instructions.agentsMd`, the repo's recorded AGENTS.md stance),
  `swift_lsp_companion` → `SWIFT_LSP_INSTALL`,
  `signing_team` (or the sole candidate when only one existed — still ask
  nothing, but still pass it through so it gets PROBED) →
  `SWIFT_DEVELOPMENT_TEAM_CANDIDATE`,
  `coverage_tool` → `COVERAGE_TOOL` (a detected kind, `custom` or `none`,
  verbatim) and `coverage_floor` → `COVERAGE_FLOOR` (the number). For `none`,
  ask one free-text follow-up — why this repo has no coverage — and pass it
  as `COVERAGE_REASON`; `init-generate.sh` writes `gate.coverage.floor: null`
  plus that reason, so the absence is a recorded decision. For `custom`,
  ask for the command (its last stdout line is the total percentage; one
  command word plus plain arguments -- no shell operators, redirects or
  quotes, so suggest wrapping anything more in a script; init-generate
  refuses it otherwise) and pass it as `COVERAGE_COMMAND`. A kind renders a repo-owned
  `scripts/coverage.sh` from `${CLAUDE_PLUGIN_ROOT}/templates/coverage.sh.tmpl`
  and wires it as `gate.coverage.command`; the floor lands in
  `gate.coverage.floor`, never in the script).
- `KANBAN_SOURCE`: `issues` unless `GH_AVAILABLE=false` (then `files`,
  matching the plane's own zero-install degrade) or `GH_ISSUES_ENABLED=false`
  (GitHub Issues are switched off on the repo, so an `issues` board could not
  work — also `files`). `GH_ISSUES_ENABLED=unknown` keeps `issues`. Leave
  `KANBAN_SOURCE` out of the answers when `GIT_ORIGIN_SLUG` is set and is not
  `OWNER/REPO` (the origin is not on github.com), so the generator's default applies. Pass
  `GH_ISSUES_ENABLED` through in the answers file too: with no
  `KANBAN_SOURCE` answer, `init-generate.sh` applies the same `false` -> `files`
  default itself and says why, and an explicit `KANBAN_SOURCE` answer always
  wins.
- `GATE_TEST`: whenever the `gate_test` question was asked (fresh and `--adopt`,
  no existing entry point), the answer maps: a command (a suggested option or a
  typed Other) passes through as `GATE_TEST=<command>`, and `none` or `later` passes
  `GATE_TEST=` plus `PR_REQUIRES_TESTS=false` (no test gate, so `gate.prRequires`
  drops `tests-green`; the generator honours it only while no test command is set, and
  `/maxine-agents:init --refresh` restores `tests-green` once `gate.test` is set). After
  `none` or `later` opening a PR is not test-gated. When init writes a new config (fresh, or `--adopt` on a repository with no config) with no gate command at all
  (no `gate.test`, no `GATE_MERGE`), it writes `merge.requires` without `merge-gate` so merges
  are held by the other legs, and prints one NOTE saying PRs and merges are gated by review only;
  once `gate.test` is set, add `"merge-gate"` back to `merge.requires`. A refresh never edits
  `merge.requires`: it keeps the committed value, so with no gate command and `merge-gate` still
  listed merges stay refused until a gate command is set or `merge-gate` is removed, and once a
  gate command is set a refresh prints a NOTE when `merge-gate` is missing. A Swift repo in fresh
  mode with no existing entry point, and a root `Package.swift` or swift-gates installed, gets the
  generated wrapper path `scripts/test.sh` as `gate.test`: with swift-gates installed it hands off to
  that plugin's `gate.sh`, without it a root package runs `swift test`. A Swift repo with neither a root
  `Package.swift` nor swift-gates is asked the test-command question like any other stack. When the question was not asked and `TEST_ENTRY_POINTS` is
  non-empty, the FIRST detected entry point
  verbatim when it is a file path (e.g. `scripts/test.sh` if it's
  a script-style runner, or `tests/run-all.sh`). A `<file>:<target>` token
  (`Makefile:test`, `package.json:test`) is NOT a path or a command: pass it
  through as `GATE_TEST` anyway and `init-generate.sh` maps it — it generates an
  executable `scripts/test.sh` wrapper (never overwriting an existing file) that
  runs `make test` / `npm test` (`npm run <script>` for another script) and
  writes `gate.test` and `gate.stampCommands` as `scripts/test.sh`. A token
  shape it has no wrapper for gets the fail-closed stub below instead. Never
  write the token itself into `gate.test`. On a non-Swift repo only the Swift gate wrapper is
  not generated, so `init-generate.sh` writes a **stub** at the configured
  `gate.test` path when that path does not exist (never overwriting a file
  that does): an executable `scripts/test.sh` that prints `gate not
  configured -- edit scripts/test.sh to run this repo's tests` to stderr and
  exits 1. Tell the user to edit it to run the repo's real tests; until then
  the gate fails closed. It only does this for a value shaped like a
  repo-relative path (it contains `/` or ends `.sh`), never for a command (a
  bare word such as `pytest` included) or a `Makefile:test`-style token.
- `GATE_MERGE`: never asked; pass `GATE_MERGE=<command>` only when the user names a separate
  merge command, and it is written as `gate.merge`.
- `CI_GENERATE`: `true` only if `CI_PRESENT=false` and the user didn't
  decline (no dedicated question for this — infer from `CI_PRESENT`; ask
  only if you are genuinely unsure whether to add one).

Then run:
```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/init-generate.sh" "$ANSWERS_FILE" [--adopt|--refresh[=config,gate,ci|all]]
```
Surface its output verbatim — it already reports what it wrote, what it
skipped (and why), and any PROBE results (the signing-team codesign smoke
test). If it refuses (e.g. fresh mode hitting an existing
`.claude/maxine-agents.json`), relay the refusal — do not work around it by
hand-editing the file yourself.

## Step 3a — CLAUDE.md (project facts, plugin pointers, the keep-going rule)

Skip this step when Step 3 refused. Otherwise run, for fresh, `--adopt` and
`--refresh=<classes>`:
```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/adopt-apply.sh" --claude-md-only
```
and for a bare `--refresh` (diff-only), the preview instead:
```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/adopt-apply.sh" --claude-md-only --dry-run
```
It writes this repo's CLAUDE.md, the instruction file a fresh init must leave
behind: a house skeleton when there is no CLAUDE.md, an appended section when
there is one, nothing when the section is already there. The skeleton carries
the detected project facts (origin, toolchains, the gate command, SPM packages,
Xcode project, lint config) and pointers into the installed plugin's docs
(`${CLAUDE_PLUGIN_ROOT}/README.md`, the kanban schema, the review contract), so
the loop documents itself in the plugin and the file keeps only what is specific
to this repo; its `(TBD ...)` placeholders are deliberate, for the user to
fill. The fenced `<!-- maxine-agents:adopt -->` section (the part an append writes
too) carries the gate, the **Keep going** rule (the loop's stop rule; see the
section itself for its wording) and the **Main session delegates** bullet (the delegation rule, scoped to the
main session). An existing section is left untouched, so it does not gain a bullet added later. It never edits existing text, and leaves a
CLAUDE.md that is a symlink out of the repo untouched. From a linked
worktree it writes the main checkout's CLAUDE.md, the same root
`init-generate.sh` writes `.claude/maxine-agents.json` to. Relay what it reports,
and tell the user to commit `CLAUDE.md` (and `AGENTS.md` when Step 3 created
one) together with `.claude/maxine-agents.json`: an uncommitted instruction file
does not reach the next clone.

**The AGENTS.md stance.** Claude Code reads CLAUDE.md and never AGENTS.md;
other agents read AGENTS.md and never CLAUDE.md. The `agents_md` answer is the
recorded decision: `claude-only` (the default) writes no AGENTS.md, `bridge`
makes Step 3 create `AGENTS.md` as a symlink to `CLAUDE.md` (one source, nothing
duplicated). An existing AGENTS.md is never overwritten or edited — if it is a
regular file, Step 3 says so and the user bridges it with a bare `@AGENTS.md`
line in CLAUDE.md. No bridge is made, with a note, when CLAUDE.md is a symlink
that ends at AGENTS.md (the pair would loop) or outside the repo (a committed
bridge would resolve on one machine only). A bare `--refresh` only reports a
missing bridge; `--refresh=config` creates it.

## Step 4 — Doctor

Run:
```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/devloop-doctor.sh"
```
and summarize its WARNINGs to the user in one short paragraph (durability
off, missing labels, dead hooks, the swift-lsp recommendation, etc. — it is
an advisory tool, so a clean init run may still show a few WARNINGs the user
can act on later; that's expected, not a failure). Finish by telling the user
to commit the files init wrote (`.claude/maxine-agents.json`, `.gitignore`,
`CLAUDE.md`): the doctor's merge check reads the committed config.

## Notes

- **Never invent a knob value detect/interview didn't produce.** If
  something is genuinely unresolvable (e.g. no `gh` and no origin remote for
  `kanban.repo`), let `init-generate.sh` skip it and say so — do not guess a
  repo slug.
- **The codesign PROBE is real** (`init-generate.sh` actually signs a
  throwaway file with the chosen identity before writing it anywhere) — if
  it fails, nothing is written (not `.claude/signing.local`, not
  `.claude/maxine-agents.json`), with a printed reason. Relay that reason; do
  not write the team ID yourself as a workaround. On success the
  team lands in the per-machine, gitignored `.claude/signing.local`, never
  in tracked `.claude/maxine-agents.json` — see the configuration spec's "Signing".
- **`--refresh` alone is diff-only.** It shows what changed for every
  generated-artifact class but writes nothing until re-run with
  `--refresh=config`, `--refresh=gate`, `--refresh=ci`, or
  `--refresh=all` — relay the diff to the user and let them pick, rather
  than assuming `--refresh=all` was intended.
- **`--refresh` overlays the EXISTING config, it doesn't rebuild from the
  answers file alone.** A knob detect/interview left unresolved
  (per "never invent a knob value" above) falls back to whatever
  `.claude/maxine-agents.json` already has, not to "unset" — so an incomplete
  answers file can never propose dropping a real key. This also means the
  answers-file argument itself is optional in refresh mode at the script
  level, though this command still always builds one from Steps 1-2.
- This command never touches product code, only the loop's own
  configuration/entry-point/CI surface and CLAUDE.md (a new starter file, or the fenced
  maxine-agents section added to an existing one; Step 3a).
- Readiness scaffolding (the settings pin and permissions, setup script, docs map, hooks,
  guards workflow) is `/maxine-agents:adopt` Step 3b's job (`readiness-apply.sh`), not init's.
