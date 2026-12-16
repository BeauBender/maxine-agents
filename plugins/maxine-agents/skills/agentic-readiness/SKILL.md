---
name: agentic-readiness
description: Score how ready a repository is for long-running autonomous Claude Code sessions across eight families (instructions, verification loop, deterministic enforcement, tooling, durable state, parallel isolation, git hygiene, self-improvement loop), list prioritized findings with the exact file or command that closes each gap, and track the score over time under a versioned rubric. Use this whenever the user asks if a repo is agent-ready, ready for Claude, set up for autonomous or long-running sessions, asks to audit, score, grade or improve agentic readiness, wants CLAUDE.md, AGENTS.md, hooks or rules reviewed, asks what would make sessions more reliable, or before adopting maxine-agents on a new repo. Works on any git repo with no maxine-agents config; read-only unless the user asks for the fixes.
---

Measurement is the scanner's job; judgment is yours. The scanner is
deterministic (bash, grep, git; no jq, no test execution, under two seconds)
and every criterion it scores is documented with its claim, source and exact
heuristic in the catalogue, so a wrong verdict is diagnosable rather than
mysterious. Your part is to read the report against the repo's actual shape
and turn it into a handful of actions the owner will take.

## Step 1 — Run the scanner

Run `${CLAUDE_PLUGIN_ROOT}/scripts/agentic-readiness.sh` from the repo:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/agentic-readiness.sh"
```

From a worktree it scores that worktree, and the report header names the tree
it scored. Add `--repo-root PATH` for another checkout, `--brief` when context is tight
(family scores, the score line and the findings only), `--json` when you are
building a table, `--trend` when the user asks about progress (it re-scores
release tags, or six evenly spaced commits, under the current rubric —
history is re-derived, never trusted from a ledger), `--no-harness` to see
what the repo scores without its pinned plugins, and `--gate` (or `--floor N`
/ `--require IDS`) when the score should fail a CI job or a hook instead of
advising (exit 1 on a violation; the floor and required ids come from
`readiness.floor` / `readiness.require` in `.claude/maxine-agents.json`).

The report prints one `ok`/`warn` line per criterion (`waived:` for a privacy-waived C7) (47 criteria, 49 points,
rubric 5), informational notes, the family scores, one score line —
`readiness score: 33/49 (67 %) rubric 5 -- nearly ready; rung: Instructed
(first gap: A5)` — and the findings by priority. Families are maturity rungs
in precedence order (A instructions → B verification → C enforcement →
D tooling → E durable state → F parallelism → G collaboration →
H self-improvement); the rung is the first family with a gap, and that is
where the first action belongs. D7 (a mod) is optional: it counts toward the
score but never sets the rung or the first gap.

## Step 2 — Fold in the loop-adoption probes when maxine-agents is configured

If `.claude/maxine-agents.json` exists the report ends with a note to also run:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/devloop-doctor.sh" --readiness
```

Doctor's R1–R5 are the loop-adoption view (gate wiring, tier-c gitignore,
board bootstrap); this skill's criteria are the generic view. Report both,
but never count the same gap twice — a missing test entry is one finding
whether it surfaces as B1 or R2.

## Step 3 — Interpret against the catalogue

Read `${CLAUDE_PLUGIN_ROOT}/docs/agentic-mechanisms/README.md` first (how
entries and scoring work), then the family file behind any finding you are
about to relay: `repo-instructions.md` (A), `repo-verification-enforcement.md`
(B, C), `repo-tooling-state-collaboration.md` (D–H). Each entry carries the
claim, the source, the exact probe and the action, so quote the source with
the advice.

Judgment the scanner cannot make, and where you may waive a finding with a
stated reason:

- **A3 "operational content"** counts keyword areas; open the file and apply
  the Claude Code best-practices include/exclude list (commands Claude cannot
  guess, testing instructions, repository etiquette, gotchas — not directory
  listings or standard conventions). A CLAUDE.md that scores 6/6 can still be
  a blurb; one that scores 3/6 can be excellent for a tiny library.
- **B1 false positives** — a Makefile `test:` target that only echoes is not
  a gate. Read the target before recommending it as the gate.
- **Monorepos** — nested CLAUDE.md files and path-scoped rules may already do
  what A4/A6 ask; say so instead of repeating the finding.
- **Libraries vs apps** — D3 (setup script), C5 (sandbox) and E2 (task graph)
  matter less for a small library than for an app with services; lower the
  priority in your narrative, do not hide the finding.
- **Language fit** — B4/B6 name generic configs; translate to the stack the
  repo actually uses (swiftlint + warnings-as-errors, ruff + `fail_under`,
  eslint + `coverageThreshold`). For C/C++: credit the style config the tree
  already has (`.clang-format`, `uncrustify.cfg`, `.astylerc`) and the CI
  linters (cppcheck, clang-tidy, CodeQL), and propose a config only when
  none exists (the closer writes a bug-finding `.clang-tidy` with no style
  rules; suggest `.clang-format` only for code that already conforms to
  it); the numeric gate is `-Werror` (or a warning count that
  must not rise) plus a sanitizer build (`ASAN=1`, `-fsanitize`) when the
  build offers one; the single check is one target or test named in the
  build file (`make <target>`, `cmake --build build --target <t>`,
  `ctest -R <name>`), never an invented one. On a fork or mirror of an
  upstream, format only the changed lines (`git clang-format`, or the
  generated `scripts/format-check.sh`): a tree-wide reformat breaks merges.
  The per-stack knowledge `readiness-apply.sh` uses is one table, the
  profiles in `${CLAUDE_PLUGIN_ROOT}/lib/stack-profile.sh`.
- **Plugin-provided mechanisms** — a plugin pinned in `.claude/settings.json`
  (`enabledPlugins`) is resolved to its installed copy and its hooks, skills,
  commands and watchdogs are credited as a fallback; those lines end in
  `(via pinned plugin <name>)` and the `HARNESS` notes say what resolved. A
  pin that cannot be resolved on this machine earns nothing but a
  `claude plugin install` hint; a repo that runs maxine-agents without a pin gets
  a `C7` note — there the pin is the real gap, not the hooks.

## Step 4 — Report

Lead with the score line (score, percentage, rubric version, label, rung),
then the family scores, then at most five findings in priority order, each
with its evidence, the exact action and its source tag, then one paragraph
of judgment about what the repo is actually good at and what the next rung
would buy. Put the rest of the findings behind `--actions` (a markdown
checklist) rather than listing all forty.

Scores are comparable only within a rubric version. When the user asks
whether things improved, use `--trend`, or the `trend:` line the report
prints when a `.claude/.readiness.jsonl` ledger row exists (an older-rubric
row is compared on its own id subset, so a grown rubric never reads as a
regression).

## Step 5 — Offer follow-through, only on an explicit go-ahead

Never edit the repo as part of the report. Offer, and do only what the user
picks:

- **Close the file-shaped gaps mechanically** — dry run first, then apply,
  then re-run the scanner to show the new score:

  ```bash
  "${CLAUDE_PLUGIN_ROOT}/scripts/readiness-apply.sh"
  "${CLAUDE_PLUGIN_ROOT}/scripts/readiness-apply.sh" --apply
  ```

  It writes one deterministic artifact per criterion (the AGENTS.md
  symlink, the fenced readiness section in CLAUDE.md, lint config, the
  guards workflow, settings permissions and the plugin pin, setup and
  readiness scripts, a Makefile, the docs map, an ADR, a plan, a PR
  template, `.githooks/`, CODEOWNERS, a CHANGELOG), never clobbers an
  existing file, reports what only a human can close as `manual` items,
  and ratchets `readiness.floor` so the gate holds the new score.

  Review the apply output for each repo before it lands: it is a starting
  point, not a finished change. Read the dry run against the repo's stacks
  and conventions and drop what does not fit before applying. The stack line
  names the primary stack and its secondaries (a C repo with shell helpers
  is `stack=c secondary=shell`, one lint leg each); a C/C++ repo also gets a
  facts line (build file, targets, `-Werror` and sanitizer switches, style
  config, whole-file or changed-lines formatting) and its artifacts come from
  it: `.clang-tidy` only when no style config exists, a real target as the
  single check, `scripts/format-check.sh` for the house formatter (changed
  lines only in legacy-code mode, `readiness.legacyFormat`), path-scoped
  `.claude/rules/` stubs for serialization tables, interface headers,
  untrusted-input parsers and platform twins the existing rules do not
  already scope. Commands it documents exist (make verbs read statically;
  the Makefile and CMakeLists.txt are never run); a tool missing on this
  machine is a `manual TOOL-<tool>` item with its install line, never an install.
  Its "score before" is the scanner's own number; the as-pinned score is
  labelled beside it.

  Run it from the checkout you are changing. From a worktree, check that the
  report header names the worktree; if it does not (an older plugin), pass
  `--repo-root "$PWD"` to both the scanner and the closer.

  A pin is never written into a public repo for a private marketplace. The
  pin names the marketplace (and `extraKnownMarketplaces` its repository),
  so the closer writes it only when the repo is private or the marketplace
  public, as gh's REST visibility answer says; an unknown answer writes no
  pin. Then nothing generated names the marketplace or its repository, C7
  reads `waived: private marketplace` (0 of 1 point, no action), and the plugin runs from a user-scope
  install, which the scanner credits in its report but never under `--gate`
  (or `--no-user-scope`), so the ratcheted floor holds on every clone and in CI. `scripts/setup.sh` wires
  `.githooks/` only when run with `--hooks`, since `core.hooksPath` is
  shared by every worktree.
- **Seed the backlog** with the P1/P2 findings as cards through the adopt
  seeder — dry run first, then `--file`:

  ```bash
  "${CLAUDE_PLUGIN_ROOT}/scripts/adopt-scan.sh" --readiness
  "${CLAUDE_PLUGIN_ROOT}/scripts/adopt-scan.sh" --readiness --file
  ```

  Each card carries the criterion id, the evidence and an `ok: <id>`
  acceptance line; re-runs never file the same criterion twice.
- **Record a ledger row** (`--record`) so the next run can show the delta.

## Notes

- Read-only by default; the scanner writes nothing except the ledger row
  `--record` asks for, which the tier-c gitignore patterns already cover.
- No jq, no network, no test execution: it is safe to run on any checkout.
- Related: `/maxine-agents:adopt` (rollout intensity + backlog seeding),
  `/maxine-agents:doctor` (config diagnosis), and the `agentic-proficiency` skill
  (the same question asked of the user's own sessions rather than the repo).
