---
description: Reflect on recent interactions and SHIP improvements as artifacts. Looks at the last N hours (default 48) of git log, memory churn, telemetry, and session shape; spawns parallel agents to surface inefficiencies in PR cadence, harness/API resilience, and workflow decision quality; produces concrete deliverables (memory files, config/hook amendments, card-able recommendations). Agent D adds an inner-loop value-stream report and card-able optimization recommendations.
argument-hint: "[window, e.g. 24h or 72h]"
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are running a self-improvement reflection. The output is **artifacts
you ship**, not analysis you print. If a finding doesn't have an obvious
concrete artifact attached, downgrade it to Suggestion. The point of this
command is to make future-you measurably better, not to write a
postmortem.

## 1. Pre-flight

- Parse optional window arg (`/maxine-agents:reflect 24h`, `/maxine-agents:reflect
  72h`). **Default: everything since the LAST recorded reflect** — read
  the marker's `ts` so consecutive passes tile the timeline with no gap
  and no overlap (AI-team V4); fall back to 48h when no marker exists.
- Compute the cutoff timestamp:
  ```bash
  if [ -n "${1:-}" ]; then
      HOURS=${1%h}
      # BSD date (macOS) uses -v; GNU date (Linux) uses -d. Try BSD, fall back to GNU.
      SINCE=$(date -u -v-"${HOURS}"H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-${HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)
  else
      SINCE=$(sed -n 's/.*"ts":"\([^"]*\)".*/\1/p' .claude/.last-reflect 2>/dev/null)
      [ -n "$SINCE" ] || SINCE=$(date -u -v-48H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-48 hours" +%Y-%m-%dT%H:%M:%SZ)
  fi
  ```
- Check the working tree is clean. If dirty, ask the user once whether to
  proceed.
- Card numbers are minted per-card by `/maxine-agents:file-card` in §5b/5c (it
  scans kanban states + `origin/main` + live Issues' `id:` labels) — no
  upfront reservation needed here.

## 2. Gather signals (single message, parallel Bash calls)

Read the following data sources concurrently. Each agent in §3 references
this raw data — do NOT spawn agents until the signals are in.

- `git log --since="$SINCE" --pretty=format:"%h %ad %s" --date=iso` —
  every commit in window
- `git log --since="$SINCE" --shortstat` — file + line counts per commit
- the PRs merged in the window, over REST (`gh pr list --json` is GraphQL, which a cloud
  session refuses; LOOP210) — PR shape and time-to-merge (`<origin-slug>` = origin's
  `owner/repo`; on a fork bare `gh` resolves the PARENT, #211). `$SINCE` is the ISO timestamp above:
  ```bash
  PR_READ="${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh"
  MAXINE_AGENTS_PR_SORT=updated MAXINE_AGENTS_PR_UPDATED_SINCE="${SINCE%%T*}" "$PR_READ" list <origin-slug> closed 1000 \
    'select(.mergedAt != null and .mergedAt >= "'"$SINCE"'") | .number' --partial | head -50 |
    while read -r n; do "$PR_READ" view <origin-slug> "$n" '[.number, .title, .additions, .deletions, .changedFiles, .mergedAt, .createdAt] | @tsv'; done
  ```
  (`list` walks closed PRs newest-updated first and stops at the window, 1000 at most; the single-PR `view` carries the
  additions, deletions and changed-file counts a list row does not)
- `ls -lt .claude/memory/ 2>/dev/null | head -20` — memory churn in
  window (repo-relative, via the memory bridge's symlink — never a
  hardcoded absolute harness path; a stale hardcoded `/Users/<name>/...`
  path here breaks the moment another machine or user runs this command)
- `cat .claude/.iteration-blocked 2>/dev/null` — escape-hatch sentinel, if
  this repo's `require-worktree` guard is enabled and has been tripped
- `cat .claude/.escalations.jsonl 2>/dev/null` — cheap-model-thrash
  escalations: each line is an implementer that thrashed/failed review and
  got handed to the top tier. A recurring `card`/tier/`reason` shape is a
  routing-quality finding (over-cheap routing, or under-specified
  decomposition).
- `cat .claude/.interventions.jsonl 2>/dev/null` — logged manual
  interventions (the two-act discipline, `/maxine-agents:friction`): each line
  names a `kind` and whether it was `carded`, plus (when set) a `scope`
  (`repo`/`plugin-candidate`). Feeds §2b below.
- `cat .claude/.model-spend.jsonl 2>/dev/null` — per-spawn model cost
  telemetry: tokens/tool_uses/outcome per implementer spawn, for the cost +
  thrash analysis in Agent D.
- `cat .claude/.review-catches.jsonl 2>/dev/null` — one record per
  REVIEWED card (`catch_type` incl. `clean-accept` as the success
  baseline, `severity`, `rounds`, `root_cause`, `would_have_prevented`):
  the highest-signal stream for tuning the routing boundary and the
  review's catch rate. A rising `rework`/`design-defect` share at one
  tier, or a recurring `would_have_prevented` value, is a direct Agent
  C/D finding.
- `cat .claude/.loop-telemetry.jsonl 2>/dev/null` — maxine-agents efficiency
  telemetry: gate-run duration + outcome (`test_run`, emitted by the
  stamp hook on pass AND fail), one row per quota or overload answer
  (`api_throttle`/`api_unavailable`), `background_move`, `hook_refusal` and wait
  for the owner (`wait_on_user_end` has `waited_s`; no end row = still open, except with
  `probes.apiThrottle: false`). HARD DATA: prefer it over scraping git log + the transcript. Fields:
  `${CLAUDE_PLUGIN_ROOT}/docs/vsm-schema.md` §Loop-telemetry events. Idle time (`unknown` after a card whose end no log has):
  the `idle` rows of `"${CLAUDE_PLUGIN_ROOT}/scripts/progress-data.sh" --no-fetch`.
- `cat .claude/.vsm.jsonl 2>/dev/null` — value-stream phase transitions
  per card (schema: `${CLAUDE_PLUGIN_ROOT}/docs/vsm-schema.md`): pull→done
  lead time, per-phase residence, review cycles. Agent D's primary input
  once populated.
- `"${CLAUDE_PLUGIN_ROOT}/scripts/receipt.sh" digest --since "$SINCE"` —
  one line per evidence receipt in window (tier, auto-merged vs held for a
  human, sampled for review, stamp state, test runs, findings) plus the
  counts. The share held for a human per tier, and the `risk_gate` rows in
  `.claude/.loop-telemetry.jsonl`, say whether the `risk.*` path lists are
  tuned right for this repo (every hold a false positive → loosen; an
  auto-merge that later needed a revert → tighten). Open `SAMPLE-*` cards
  (`. "${CLAUDE_PLUGIN_ROOT}/scripts/kanban-issues-lib.sh"; _issues_rest_list <owner/repo> open state:backlog 1000 'select(.title | startswith("SAMPLE-")) | .title'`, REST) are the human
  review queue: a large backlog there is a switching-point signal, not
  something to auto-clear.
- `cat .claude/settings.json 2>/dev/null` — current hook + permission
  state
- recent local test/build run logs, if this repo's gate command writes any
  (repo-specific; skip if none)

**Cross-repo telemetry (LOOP14):** if `~/.claude/maxine-agents/repos.list`
exists (this machine has registered sibling repos — see
`scripts/repos-register.sh`), also run:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/xrepo-telemetry.sh" --days "$HOURS_TO_DAYS"
```

(round the window up to whole days; the script filters by `--since`/`--days`
on each JSONL line's own `ts`, same semantics as the single-repo signals
above). This reads every registered repo's `.claude/.interventions.jsonl`
/ `.claude/.escalations.jsonl` / `.claude/.loop-telemetry.jsonl` IN PLACE
(no copying) and reports per-repo intervention counts, a cross-repo
recurrence table (classes hitting ≥2 repos flagged XREPO), and escalation
rates. It ALWAYS exits 0 (a report, never a gate) — a class flagged XREPO
here is strong evidence for §5b/§5c/§5d (a friction pattern this repo
already carded, or should, is ALSO hitting another repo — that raises its
priority and is exactly what should get promoted in §5d's candidate
sweep, not just carded locally again).

If the registry doesn't exist yet (no sibling repos registered on this
machine), skip this step silently — it is not an error, just nothing to
report.

## 2b. Intervention-compliance backstop

This is a **backstop**, not a re-implementation of
`${CLAUDE_PLUGIN_ROOT}/scripts/intervention-detector.sh` (a live per-turn
nudge, if this repo wires one) — it catches drift where a live nudge was
missed, ignored, or fired outside a turn boundary a hook can see.

1. Grep the window's session transcripts (already located in §2) for the
   same signal categories `intervention-detector.sh` checks:
   owner-correction phrasing in a user message ("actually", "why did you",
   "that's the gap/issue/problem", "shouldn't", "you missed", ...), a hook
   BLOCK string (`BLOCKED`, `require-worktree`, `deny-agent-background`)
   followed later by another Bash tool_use, or manual-surgery commands
   (`git reset`, `git cherry-pick`, a hand-forged tests-green marker
   write).
2. For each hit, check whether `.claude/.interventions.jsonl` has a
   `carded:true` entry near that timestamp. A hit with no nearby carded
   entry is a **gap** — the two-act discipline was skipped in the moment.
3. For every gap, auto-draft a prevention card (same template
   `file-friction.sh` uses: What happened / Goal / Acceptance criteria)
   and file it via `/maxine-agents:file-card --prefix FIX --origin reflect ...` — don't just
   report the gap, close it the same way `/maxine-agents:friction` would have
   in the moment. Fold these into Agent A/B/C's card-able findings in §5b
   rather than a separate list.
4. Report the gap COUNT and the compliance rate (carded/total this window)
   as one line in the consolidated report.

## 3. Spawn four reflection agents in parallel

Send **a single message with four Agent tool calls**. Each brief is
opinionated about what counts as a finding worth shipping an artifact for:
a one-off is noise; **a pattern is a finding**.

- **subagent_type: general-purpose** — _"Agent A — PR cadence + gate
  efficiency. Inputs: the git-log + gh-pr-list data captured in §2.
  Identify patterns in the recent PRs: (a) batching mismatches — small
  mechanical PRs that should have been one, or huge PRs that should have
  split. (b) Flaky-gate retry patterns — the same check failing on first
  run and passing on second across multiple PRs is a real flake card to
  file. (c) Pre-PR cycle waste — running the full gate for doc-only
  changes when a lighter check would do. (d) Missing tests — PRs that
  landed without exercising the new code path. For EACH finding, produce a
  concrete artifact: a new card (to be filed via `/maxine-agents:file-card
  --prefix FIX --origin reflect ...`), a new memory file, or a new hook/script proposal —
  name the file/card and write its content inline in your reply. Skip
  findings without a concrete artifact. Group by Critical / Important /
  Suggestion. Cite specific PR numbers."_

- **subagent_type: general-purpose** — _"Agent B — Harness / Claude API
  resilience. Inputs: the escape-hatch/iteration-blocked signal, recent
  memory files, this repo's memory index. Find concrete failure modes in
  how I interacted with the harness or Claude API in window: (a)
  backgrounding surprises — commands that auto-backgrounded when I
  expected foreground, and how I reacted. (b) Wedged tool calls — hangs,
  sleep loops, dead background tasks. (c) Partial-stream / throttle /
  quota signals — any place I noticed the API dropping output, or where I
  might have if I'd been looking (cross-reference
  `.claude/.loop-telemetry.jsonl`'s `api_throttle`/`api_unavailable`
  rows from §2, one per answer). (d) Unrecoverable state — situations where a
  destructive recovery was needed, indicating no safer path was tried
  first. For EACH pattern, write a concrete artifact: a new memory file
  under this repo's memory dir (`.claude/memory/feedback_*.md`), a hook
  proposal, or a settings patch. Name files inline; supply complete
  content. Check existing memory entries first so you don't duplicate —
  but DO surface gaps. Group Critical / Important / Suggestion."_

- **subagent_type: general-purpose** — _"Agent C — Workflow + decision
  quality. Inputs: git log, recent kanban activity (`. "${CLAUDE_PLUGIN_ROOT}/scripts/kanban-issues-lib.sh"; _issues_rest_list
  <owner/repo> all "" 200 '"\(.number) \(.updatedAt) \(.title)"'` is a reasonable one-off analytical read
  here, not a routine kanban op), the cards shipped in this window as a
  worked example of card execution. Find patterns where the workflow
  caused waste: (a) dove-into-implementation-without-scope-validating —
  started writing code before realizing a referenced API/behavior didn't
  exist, costing real time. (b) Initial-attempt-then-back-off — a first
  implementation broke unrelated tests and had to be simplified. (c) Long
  sessions without checkpointing — gaps where a lot of state sat in
  context and could have been written to memory sooner. (d)
  Asked-questions-that-should-have-been-decided autonomously, or the
  inverse. For EACH pattern, produce a concrete artifact: a new memory
  file, an addition to this repo's CLAUDE.md Decision-making section, OR a
  new pre-flight item for one of the existing commands (`ship-card.md`,
  etc.). Name files inline; supply complete content. Group Critical /
  Important / Suggestion."_

- **subagent_type: general-purpose** — _"Agent D — Inner-loop value-stream
  (time + token/context economy). **Run the shipped analyzer FIRST**:
  `"${CLAUDE_PLUGIN_ROOT}/scripts/vsm-report.sh" --since $SINCE` — it
  merges every actor's durable telemetry (lead/cycle times, per-phase
  residence, rework/escalation rates, review-catch mix, waits,
  backpressure, test-run pass rate, cards-filed-by-origin, and dollar
  costs when `vsm.pricing` is set) and its output IS the value-stream
  picture; quote it, then interpret. A rising repeat-feedback rate in
  that output means lessons aren't sticking — the same review comment
  recurring instead of landing. Only when that script is missing or
  its streams are empty, fall back to a **pure-shell summary** from
  `.claude/.loop-telemetry.jsonl` (gate run/fail
  counts + min/median/max duration via grep/awk) and
  `.claude/.model-spend.jsonl`/`.claude/.escalations.jsonl` (token totals,
  escalation rate by tier) so the value-stream layer still reports
  SOMETHING. Produce TWO things and return them inline (do NOT write
  files): (1) a REPORT SECTION — elapsed wall-clock + time-bucket
  breakdown with WAIT_ON_USER called out as the failure metric, then token
  totals + cache efficiency if available, then any codification/MCP
  candidates you can identify from repeated manual patterns in the window.
  (2) CARD-ABLE RECOMMENDATIONS — for each finding, a proposed
  `PERF<N>`-style card: a title, the specific lever (allowlist a
  read-only command to cut permission-approval wait; codify a repeated
  manual pattern into a script; delegate a high-bloat tool to a dedicated
  subagent), and — where the rec suggests delegating to a subagent — an
  'execute via / create a specialized subagent' directive in the card
  body. ALSO: if `.claude/.escalations.jsonl` and/or
  `.claude/.model-spend.jsonl` are non-empty, add a **model-routing
  economy** subsection — escalation rate by tier, the token cost of
  thrashed spawns (`outcome:rework` rows summed; escalations from `.escalations.jsonl`), and the
  cards/reasons that recur. A high escalation rate on a tier means the
  orchestrator is routing too cheap or decomposing too coarsely; file a
  card proposing the routing/decomposition adjustment."_

## 4. Aggregate

Read all four reports. Dedupe overlapping artifacts (e.g. two agents
proposing the same memory file → pick the clearer wording, drop the
dupe). Cross-reference: when two agents independently surface the same
anti-pattern, that's higher confidence and lower review threshold. Keep
Agent D's report section intact — it is the value-stream picture and goes
into the consolidated report verbatim; fold its recommendations into the
unified list alongside A/B/C's.

## 5. Output: consolidated report + card-able recommendations

The output of this run is a **report you print** plus a **unified set of
recommendations the user can turn into kanban cards** — drawn from all
four agents (current behavior + Agent D).

### 5a. Consolidated report

Assemble and print one report:
- **Inner-loop value-stream** — Agent D's report section verbatim.
- **PR cadence / harness / workflow** — the highest-signal findings from
  Agents A/B/C, one line each.

### 5b. Unified card-able recommendations

Collect every recommendation from Agents A–D into one deduped list
(cross-agent repeats are higher-confidence). Use `AskUserQuestion` ONCE
(multi-select) listing each as a proposed card — `PERF<N>` for
perf/codification/subagent items, `FIX<N>` for bugs/flakes. For each
picked item, file it via `/maxine-agents:file-card --prefix <PERF|FIX> --origin reflect ...`,
carrying `requires:`/`gate:` front-matter; for Agent D items that suggest
delegating to a subagent, put an "execute via / create a specialized
subagent" directive in the card body.

### 5c. Low-risk direct artifacts — tier-routed

Memory-file lessons may still ship directly — one `Write` each into this
repo's memory dir (`.claude/memory/feedback_*.md`) plus a one-line
`MEMORY.md` entry. Config/hook amendments still go through their own
`AskUserQuestion` gate.

**Before shipping any direct artifact, apply the same portability litmus
`/maxine-agents:friction` step 1.5 uses:** would this artifact make sense
unchanged in a repo sharing none of this repo's source? If yes — it's
loop-machinery, not product-specific — do NOT hand-edit the plugin
directly from here. Instead file it as a `LOOP`-prefixed (or this
plugin's own prefix) candidate card with `--scope plugin-candidate`
semantics (same `candidate:plugin` label `file-friction.sh` sets) for
later promotion, rather than shipping it as a repo-local memory file that
will drift from the plugin's own copy. Repo-specific findings ship
directly as before.

Cap ~5 per category; bundle the rest into a `REFLECT<N>-followups` rollup
card (`/maxine-agents:file-card --prefix REFLECT --origin reflect ...`). Use **one `Write` per
memory file** so a mid-run failure leaves a coherent tree.

### 5d. Candidate sweep (LOOP14)

Once every ~10 merges (or on an explicit ask), run a candidate sweep:
batch-review every open `candidate:plugin`-labeled card accumulated since
the last sweep and decide, per card: promote, reject (leave it repo-local,
note why), or defer.

1. List the candidates: `. "${CLAUDE_PLUGIN_ROOT}/scripts/kanban-issues-lib.sh"; _issues_rest_list <owner/repo> open
   candidate:plugin 100 '"\(.number) \(.title)"'` (REST). If §2's cross-repo telemetry ran, cross-reference
   its XREPO-flagged recurrence classes — a candidate whose summary matches an XREPO class is a near-automatic
   promote (a second repo already independently hit the same thing).
2. For each candidate, use `AskUserQuestion` (batched, one question listing every candidate) to decide
   promote / reject / defer — do NOT promote unilaterally without a decision point, even for XREPO-flagged
   ones (XREPO is strong evidence, not an auto-approve).
3. For each PICKED-TO-PROMOTE candidate: read steps 1.5-2 of `${CLAUDE_PLUGIN_ROOT}/commands/promote.md` (that
   command is user-invoked only, so read the file) and generalize the body into a scratch file by them: the
   portability re-check, the strip list, and a specific `# Title` heading first (it is the promoted title and
   the dedup key). THEN run `"${CLAUDE_PLUGIN_ROOT}/scripts/promote-card.sh" <id> --file <scratch-file>` —
   one card at a time, so a dedup hit or a failure on card N doesn't block cards N+1... Report each outcome
   (created vs. deduped vs. failed) inline as you go.
4. For each PICKED-TO-REJECT candidate: remove the `candidate:plugin`
   label (`gh issue edit <n> --remove-label candidate:plugin`) and leave a
   short comment naming why it stays repo-local — do NOT close the card,
   rejection only changes its scope classification.
5. Deferred candidates: leave untouched (still `candidate:plugin`-labeled,
   picked up again at the next sweep).

Fold the sweep's outcome (N promoted / M rejected / K deferred) into §6's
summary as its own line.

### 5e. Ratchet proposals (LOOP104)

A ratchet is a metric with a committed ceiling that can only move down (`tests/ratchets.txt` where a
repo keeps one). First read `.claude/.ratchet-measure.jsonl` and the `REGRESSED` lines in
`.claude/.repo-cadence.log`: file a card for each metric whose latest record is `regressed`, since a
history metric that may only fall has no other enforcement, and carry the ceiling proposals in
`.claude/.ratchet-proposals.tsv` into the recommendations. Then propose a ratchet for what the
window's telemetry shows moving the right way, as a card-able recommendation rather than a direct
edit. Good candidates are measurable offline, trend one way for a nameable reason (asks per merged
card, suite duration, flake count, shipped prose size) and track the goal. Deterministic ones belong
in the repo's gate, history-dependent ones in the cadence job (a `scripts/ratchet-measure.sh`
in a repo that runs this plugin on itself). Name the metric, its value, the ceiling and where it is measured; propose nothing for an unavailable one.

## 6. Print summary

Single paragraph naming: the cards filed (and any recommendations the
user declined), and the direct artifacts shipped (grouped by type). Do not
commit / open the PR — the parent session does that as the next step.

## Anti-pattern guard

Do NOT ship:
- Vague memories ("be more careful"). Each memory must name a specific
  signal and a specific action.
- Hook scripts that suppress real errors (no `2>/dev/null` on `git`, no
  `|| true` masking failures).
- Skill/command additions that read like a postmortem ("Last time you
  forgot to..."). Present-tense rules only.
- More than ~5 artifacts per category in a single run. Bundle the rest
  into a single `REFLECT<N>-followups` rollup card.

## Reference for the agents

When proposing memory artifacts, use this exact shape:

```markdown
---
name: {{short-kebab-case-slug}}
description: {{one-line summary}}
metadata:
  type: feedback
---

{{body — lead with the rule, then **Why:** (specific incident from
window), then **How to apply:** (concrete trigger + action). Link related
memories with [[name]] if this repo's memory format supports it.}}
```

When proposing hook artifacts, write the script content AND the hook
registration patch. Hooks in this plugin live in `hooks/`; a repo-local
hook (if this repo has its own `.claude/hooks/`) is a separate concern
from the plugin's own hooks — don't conflate the two when proposing a
patch.
