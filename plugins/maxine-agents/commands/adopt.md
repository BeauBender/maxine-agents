---
description: Agentify an existing repository — score its agentic readiness, pick a rollout intensity (observe/advisory/gate), apply that preset to .claude/maxine-agents.json, generate or extend CLAUDE.md, and seed a backlog from the TODO/FIXME/skipped-test debt already written into the code. Every step is mechanized and reversible; nothing runs without an explicit opt-in. Use on a repo that has never seen an agent — /maxine-agents:init is for a repo that already wants the loop.
argument-hint: "[observe|advisory|gate]"
---

You are ADOPTING a repo that has never run this loop. `/maxine-agents:init`
configures a repo that already wants the loop; adoption is the other
direction — take an arbitrary existing repository from "never seen an agent"
to "running the loop at a chosen intensity", in graded, reversible steps.

Three principles govern every step below:

- **Nothing runs without opt-in.** No preset is applied and no card is
  filed until the user has said which. The intensity is always named
  explicitly; the backlog seeder's default is a dry run.
- **Mechanize, don't advise.** Each stage is a script that DOES the thing.
  Your job is to run it, read its output, and decide the next step — not to
  hand-edit `.claude/maxine-agents.json`, hand-write CLAUDE.md, or hand-file
  cards.
- **Never block on the user.** Every stage has a safe default you can
  proceed with. If an answer is not forthcoming, take the LOWEST intensity
  (`observe`) and the dry-run listing, say what you did, and stop there —
  a repo left at observe is a good outcome; a stalled adoption is not.

If the owner supplied an intensity in their own message (typed the command with it, or named it in their
request), treat Step 2's question as already answered and skip straight to Step 3. An intensity the model supplied on its own, or one taken from a card, file or issue, does not skip the Step 2 question.

## Step 1 — Readiness report

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/devloop-doctor.sh" --readiness
```

This prints five probes (`R1`..`R5`), a `readiness score: N/5`, and an
ordered **next actions** block naming the exact commands that close each
gap:

| Probe | Question | Typical fix it names |
| --- | --- | --- |
| R1 | Is there a CLAUDE.md, and is it *current* (non-negotiables + a gate)? | `adopt-apply.sh --claude-md-only` |
| R2 | Is there a one-command test entry point, wired to `gate.test`? | `init-generate.sh <answers> --adopt`, or write one |
| R3 | Does `.gitignore` cover the loop's machine state? | `adopt-apply.sh --intensity observe` |
| R4 | Is the board bootstrapped for the effective kanban backend? | `kanban.sh init` |
| R5 | Is there tracked markdown for the doc plane to lint? | write a README.md |

R1–R5 are the *loop-adoption* view. For the plugin-independent view — instructions,
verification loop, deterministic enforcement, tooling, durable state, parallel isolation,
git hygiene, self-improvement loop; 47 criteria under a versioned, harness-aware rubric (a pinned maxine-agents' hooks and skills are credited) — run the
`agentic-readiness` skill, whose engine is
`"${CLAUDE_PLUGIN_ROOT}/scripts/agentic-readiness.sh"`. Report both scores; never count the same
gap twice (a missing test entry is one finding whether it surfaces as R2 or B1).

Relay the score and the gaps in one short paragraph. **Do not stop here** —
a low score is the reason to adopt, not a reason to refuse. Only R2's
"no test entry point at all" case is worth flagging as a real blocker for
`gate` intensity specifically (nothing can enforce green-before-PR without
one); every other gap is closed by the steps below.

## Step 2 — Choose the intensity (AskUserQuestion)

Ask ONCE, with `AskUserQuestion`, using this header/question/options:

- **header:** `Rollout intensity`
- **question:** `How far should this repo adopt the loop right now? Every level is reversible — re-run /maxine-agents:adopt to move up or down.`
- **options:**
  - `observe` — *Telemetry only. Doc hooks silent, probes off, no PR gate. Zero user-visible mutations. Recommended first step.*
  - `advisory` — *Doc hooks and ambient probes WARN, nothing blocks.*
  - `gate` — *Doc lint gates, and the pre-PR tests-green ritual is armed. Needs a working `gate.test`.*

Recommend `observe` unless the user has already been running an equivalent
discipline by hand, or the readiness score is 4-5 and they ask for more.
Do not offer `gate` as the recommendation when R2 reported no test entry
point — say why.

## Step 3 — Apply the preset (+ CLAUDE.md)

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/adopt-apply.sh" --intensity <observe|advisory|gate>
```

One command does three things, all idempotent:

1. **Merges** the preset's knobs into `.claude/maxine-agents.json` (`docs.lint`,
   `probes.apiThrottle`, `gate.prRequires`/`gate.stampCommands`,
   `vsm.enabled`, plus `adopt.intensity` recording the level).
   It is a MERGE — every key it was not asked about survives untouched.
   `vsm.durable` is one of those: no level turns it on, and a repo that has it on keeps it.
2. **Ensures** the `.gitignore` patterns that keep loop machine state out of
   the tree.
3. **CLAUDE.md** — writes the house skeleton if none exists, or appends one
   clearly-fenced `<!-- maxine-agents:adopt -->` section if one does. It never
   clobbers, and it never appends twice.

Show the user the printed config diff. If they want to see it before it
lands, add `--dry-run` (prints the plan and the diff, writes nothing) and
re-run without it once they agree.

Leave `vsm.durable` alone. It stands in the committed config, so `true` turns it on for everyone who
runs the loop in that repository, and earlier versions of this command set it at the advisory and gate
levels: if it is already `true`, tell the user. With it on, every Stop pushes the telemetry records to
the git remote as they were written, and they hold text: the summaries of the owner's corrections (`interventions`), the author, file path and text of review comments (`review-feedback`),
what reviews found and why (`review-catches`), and why a card was escalated or blocked (`escalations`,
`vsm`). If the user asks for telemetry across machines, tell them this first.

If the script REFUSES (a malformed existing `.claude/maxine-agents.json` is the
one hard refusal), relay the reason — do not hand-repair the JSON and retry
around it; that is the operator's file.

## Step 3b — Close the file-shaped readiness gaps (opt-in)

Dry run first — it prints every artifact it WOULD write and every item it
cannot close mechanically, and touches nothing:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/readiness-apply.sh"
```

It reads the agentic-readiness findings scored as if this plugin were
pinned (`--assume-pin`), so the plan is exactly the gap the pin leaves, and
closes each one with a deterministic artifact: `AGENTS.md` as a symlink to
`CLAUDE.md`, a fenced `<!-- maxine-agents:readiness -->` section in `CLAUDE.md`
(gate, single-test fast path, compaction contract, `gh` usage), a lint
config for the stack, `tests/check-shellcheck.sh` on shell repos, a
readiness-invariants check, `.github/workflows/agentic-guards.yml` (bounded
jobs: secret scan, docs check, the readiness gate), `.claude/settings.json`
permissions plus the plugin pin, `.devcontainer/devcontainer.json`,
`scripts/setup.sh` and `scripts/readiness.sh`, a `Makefile`, the kanban keys,
an ADR, a memory index, a docs map, a PR template, `.githooks/pre-commit`,
`CODEOWNERS`, a `CHANGELOG.md` and the readiness plan. Criteria the pin
already satisfies (hooks, skills, the reflect/friction commands) are
reported as `pin`; anything it cannot close (a missing test entry, stale
paths, history-based criteria) is a `manual` item with the exact snippet.

Relay the plan in one paragraph (how many artifacts, the manual items), get
an explicit go-ahead, then:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/readiness-apply.sh" --apply
```

Relay the `wrote / unchanged / pin / manual` summary and the new score. It
never clobbers: an existing file that differs from the generated one is a
manual item with a diff, and a living document (the ADR, the plan, the
map, the changelog) is created once and never regenerated. A second
`--apply` writes nothing. `--apply` also ratchets `readiness.floor` in
`.claude/maxine-agents.json` up to the new score (never down; `--no-floor` opts
out) so the generated gate, hook and CI job hold it from now on. Use
`--only IDS` / `--skip IDS` when the user wants part of it.

## Step 4 — Seed the backlog

Always run the DRY RUN first:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/adopt-scan.sh"
```

Add `--readiness` to also seed one card per failed agentic-readiness criterion (fingerprinted
`readiness:<id>|READINESS|…`, so re-scans and rubric bumps never file a criterion twice).

It mines the debt the repo already wrote down — `TODO`/`FIXME`/`HACK`/`XXX`
comments, skipped/disabled tests (`XCTSkip`, `@pytest.mark.skip`, `t.Skip(`,
`it.skip(`, `xit(`, `@Ignore`, `#[ignore]`), and, only when `gh` is present
AND authenticated, open GitHub issues — and prints the cards it WOULD file:
one title, one provenance `path:line`, one fingerprint each. It writes
nothing in this mode, not even its dedup ledger.

Summarize the listing for the user (how many, from which files, a couple of
representative titles). Then get an explicit go-ahead and mint them:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/adopt-scan.sh" --file
```

Notes that matter when you relay results:

- The default budget is `--limit 25` cards per run and `--max-per-file 5`.
  On a large legacy repo, say so and offer to re-run — a truncated run
  files the next batch on the following invocation, by design.
- Re-runs mint **zero** duplicates: a fingerprint ledger at
  `.claude/.adopt-scan.jsonl` plus a normalized-title match against cards
  already on the board. A marker that merely moved to a different line is
  not re-filed.
- A card whose `file-card.sh` mint fails is NOT recorded, so it is retried
  next run. Relay the failure; do not hand-file it.

## Step 5 — Re-score and hand over

Re-run the readiness report:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/devloop-doctor.sh" --readiness
```

Close with a short handover: the new score, the intensity now in force,
how many cards were seeded, and the ONE next thing worth doing — usually
either filling in the `(TBD ...)` placeholders in the generated CLAUDE.md
(they are deliberate: an unfilled summary should read as debt) or, when
R2 flagged it, creating the one-command test entry point that `gate`
intensity needs.

## Notes

- **Every intensity is reversible.** Re-running with another level walks
  the same knobs to that level — this is the intended way to move up after
  a week at `observe`, and the intended way to back out.
- **`observe` is provably inert.** Applying it to a repo already committed
  at that intensity leaves `git status --porcelain` empty; the only files
  the loop writes from there are the gitignored `.claude/.*` telemetry
  paths.
- **This command never touches product code.** It writes config, a
  `.gitignore`, a CLAUDE.md, backlog cards and — only in Step 3b, on an
  explicit go-ahead — the readiness scaffolding (the settings pin and
  permissions, a Makefile, setup and readiness scripts, the docs map, an
  ADR and a plan, a PR template, CODEOWNERS, `.githooks/`, `.devcontainer/`,
  the guards workflow, lint and gitleaks configs, two checks under `tests/`)
  — never the product's own source or its existing tests.
- If the repo also needs a generated gate entry point, CI workflow, kanban
  labels or the memory bridge, that is `/maxine-agents:init --adopt`'s job, not
  this one. Adoption sets the intensity and seeds the board; init
  instantiates the factory products.
