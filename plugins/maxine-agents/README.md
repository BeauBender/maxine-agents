# maxine-agents

A language-agnostic, self-improving development loop for Claude Code: an Issues-backed kanban with
git-ref claims, orchestrate/plan/friction/reflect commands, model routing + telemetry, a durable
cross-machine memory bridge, worktree guards, infra-rot alerting, a pull-mode toggle, and cross-repo
card promotion.

## Install

The plugin supports normal clones and their linked worktrees; in a bare-repo, submodule or separate-git-dir layout it stays inert, and `/maxine-agents:init` refuses to run there.

From the Anthropic plugin directory: once `maxine-agents` is added from the directory on claude.ai, it loads in Claude Code as `maxine-agents@synced`, with no marketplace to add. This needs a claude.ai sign-in and Claude Code 2.1.273 or later; Claude Code syncs it in the background each time it starts, then asks you to run `/reload-plugins` to activate it.
A copy added this way has no install record and updates by account sync, so
`scripts/plugin-update.sh` and the minimum-version notices say that instead of naming a `claude plugin update` command.

From the marketplace, for a session on an API key, Bedrock or Vertex:

```
/plugin marketplace add BeauBender/maxine-agents
/plugin install maxine-agents@maxine-agents
```

The commands and hooks run in Claude Code; the plugin does nothing in claude.ai or Cowork.

## First run

The plugin is inert until you opt a repo in. Run:

```
/maxine-agents:init
```

`init` interviews the repo, writes `.claude/maxine-agents.json` (the config seam — see
`${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md` and `docs/config-spec.md` in this plugin (`${CLAUDE_PLUGIN_ROOT}/docs/config-spec.md`) for
the full key reference), appends a handful of `.gitignore` patterns for its per-machine state, and —
when `gh` is available and the remote is GitHub — bootstraps the kanban labels on your Issues board.

Until `.claude/maxine-agents.json` exists, every hook exits immediately with no output, so installing the
plugin costs nothing on repos you have not opted in. The exceptions are named under Hooks; the reviewer guard `deny-reviewer-mutation.sh`
guards any agent named `review-correctness`, `review-security`, `review-spec` or `plan-critic`, bare or with any plugin prefix, wherever it runs (see Hooks).

**Every repo gets a coverage decision.** `init` asks two questions of every repo, whatever
its language: which already-installed coverage toolchain to use (`c-make`, `swift-spm`, `go`,
`cargo-llvm-cov`, `pytest-cov`, `kcov`, `bashcov` -- detected, never installed -- or a repo-supplied
command, or `none` with a reason) and the floor. A chosen toolchain renders a repo-owned
`scripts/coverage.sh` whose last stdout line is the total percentage and wires it as
`gate.coverage.command`; the `stamp-coverage.sh` hook records each run, `gh pr create` is blocked
below `gate.coverage.floor` (doc-only commits after the stamp are still allowed), `doctor` nags when
the knob is missing on a repo with a gate or when the measured total has outgrown the floor (the
ratchet), and lowering the floor classifies the change H. `none` writes `gate.coverage.floor: null`
plus `gate.coverage.reason`, so the absence is a recorded decision and nothing blocks. Keys:
`gate.coverage.*` in `docs/config-spec.md` in this plugin (`${CLAUDE_PLUGIN_ROOT}/docs/config-spec.md`).

## Requirements

- `git` and `bash` (macOS's stock bash 3.2 is enough).
- An `origin` remote that you can push to. The loop keeps its claims there as git refs, so without one
  no card can be claimed, whichever kanban you use.
- `perl` is recommended. Without it, the time box around the plugin's network git calls does not
  apply and a call to an unreachable remote can wait without limit, the redaction guard cannot
  read a command, and the SubagentStop hook leaves every orphaned agent directory where it is instead
  of moving it to the trash. `/maxine-agents:doctor` prints whether it is present.
- `gh`, `jq` and `node` are optional. The Issues-backed kanban needs the GitHub `gh` CLI
  authenticated against a GitHub remote; without it the loop falls back to the files-backed kanban.
  The refs-backed kanban (`kanban.source: "refs"`) needs only git: cards live as refs on any bare git
  repo (`tracker.remote` — GitHub, GitLab, a NAS, ssh), which also covers repo-less codebases. (One
  tracker shared by SEVERAL code repos is not concurrency-safe yet — claims still live on each repo's
  own `origin`; see the kanban-schema doc.) Without `jq`, a bundled awk parser reads the config.

## Examples

### First run on a repo

```
/maxine-agents:init
/maxine-agents:doctor
```

`init` asks only the questions it cannot detect, then writes `.claude/maxine-agents.json`, `CLAUDE.md`, the
gate entry points, the ignore lines, the kanban labels, the memory bridge and a `repos.list` entry.
`doctor` then prints one OK, WARN or FAIL line per check (config keys, gate entry point, labels, hooks,
memory bridge) and changes nothing.

### File and pull one card

```
/maxine-agents:file-card --prefix FIX --origin owner --title "Fix the flaky test" --epic tests
/maxine-agents:orchestrate
```

`file-card` mints an id and stages the card in the backlog.

The orchestrator ranks the ready cards, claims the top one, routes it to the cheapest adequate model in a
worktree, and shows you the diff, the review verdict and the gate result before it opens and merges the PR.
By default (`risk.gate: "advisory"`) a change whose risk tier is above `risk.autoMergeCap` is merged with a
warning; set `risk.gate` to `"block"` in `.claude/maxine-agents.json` to hold it for a human. It takes effect once committed on the default branch (the guard reads the default branch's committed config).

### Review a branch

```
/maxine-agents:review
```

Up to three read-only reviewers (correctness, security, spec) run in parallel and in fresh contexts (all
three for medium- and high-risk changes). You get one
verdict with findings graded Blocker, Important or lower, each with its proof.

## Troubleshooting

- Run `/maxine-agents:doctor` first: it is read-only and names the knob, file or label that is missing.
- The Stop hook keeps nudging you to pull the next card: run `/maxine-agents:pull-stop`. It also pushes this
  session's worktree branches to the remote.
- A hook blocks `gh pr create` or a merge: read the reason on stderr. It names the missing gate stamp,
  review verdict or coverage floor; satisfy it (run the gate, run `/maxine-agents:review`) and retry.
  Under `risk.gate: "block"` a merge is also held when the change's risk tier is above
  `risk.autoMergeCap` (a human merges it); under the default `"advisory"` it only warns, and a secret-shaped
  added line is held in every mode but `"off"`. `gh pr create` is also refused on a failing `gate.lint` or a `minPluginVersion` the install does not
  meet. Re-running does not fix those.
- Turn the plugin off in this repo: set `"enabled": false` in `.claude/maxine-agents.json`. The merge guard
  reads `enabled` from the config committed on the default branch, so turning it off takes effect for
  merges only once that change is merged.
- Nothing happens in a repo: the plugin is inert until `.claude/maxine-agents.json` exists; run
  `/maxine-agents:init`.
- To remove the plugin and its files, follow "Uninstall" below.

## Support

Report problems as issues on this plugin's repository (the `repository` URL in its `plugin.json`). Report
a security problem privately as `SECURITY.md` describes. What the plugin sends where is in
[`PRIVACY.md`](PRIVACY.md).

## Commands

| Command | What it does |
|---|---|
| `/maxine-agents:init` | Interview the repo and generate `.claude/maxine-agents.json`, a `CLAUDE.md` (detected project facts, pointers into this plugin's docs, the keep-going rule) and the recorded AGENTS.md stance (`instructions.agentsMd`: `claude-only` by default, or `bridge` for an `AGENTS.md` symlinked to `CLAUDE.md`). |
| `/maxine-agents:adopt` | Agentify an existing repo: readiness score, a rollout intensity (observe/advisory/gate), a CLAUDE.md skeleton, and a backlog seeded from TODO/FIXME/skipped-test debt (and, with `--readiness`, from the `agentic-readiness` skill's findings). Step 3b (`readiness-apply.sh`, opt-in) closes the file-shaped readiness gaps mechanically and ratchets `readiness.floor`. |
| `/maxine-agents:doctor` | Diagnose a repo's setup: every config knob, the gate entry point, kanban labels, the gh default repository (a fork resolves its parent), hooks, the memory bridge. Read-only. |
| `/maxine-agents:plan` | Decompose a plan, epic or card ids into wired, touch-set-declaring backlog cards; drafts in scratch and asks before anything is staged. |
| `/maxine-agents:orchestrate` | Pull ready cards and drive them to ship. |
| `/maxine-agents:file-card` | Mint a single backlog card. |
| `/maxine-agents:friction` | Log a friction event (owner correction, manual surgery, …). |
| `/maxine-agents:reflect` | Summarize a recent window of loop telemetry. |
| `/maxine-agents:promote` | Promote a card to another repo in the fleet. |
| `/maxine-agents:pull` | Toggle continuation-nudge pull mode (`on\|status`; `on` then checks the installed plugin against the repo's `minPluginVersion`, `scripts/plugin-update.sh check`). `/maxine-agents:orchestrate` and `/maxine-agents:swarm-pull` turn it on for their own session only; `/maxine-agents:pull on` is machine-wide. |
| `/maxine-agents:pull-stop` | Turn pull mode off, whatever work remains, then do what the rest of your message asks. |
| `/maxine-agents:kanban-board` | Render a local HTML kanban board. |
| `/maxine-agents:vsm-dashboard` | Render a local HTML value-stream dashboard (KPIs, phase residence, cost). |
| `/maxine-agents:swarm-pull` | Run the concurrent pull loop over touch-set-disjoint lanes (plan them with `/maxine-agents:plan`). |
| `/maxine-agents:groom` | Deterministic backlog probes (dupes, stale, spec gaps) + the judgment pass. |
| `/maxine-agents:arch-review` | Adversarial architecture review of everything merged since the last one. |
| `/maxine-agents:review` | (stamps the head; `gate.prRequires: review-clean` makes `gh pr create`/`merge` require it) The per-change review panel: three read-only reviewer agents (correctness, security, spec) in parallel, past-incident retrieval first, proof required for every finding, one aggregated verdict. |
| `/maxine-agents:harvest-feedback` | Turn PR review feedback into durable lessons (never the same note twice). |
| `/maxine-agents:doc-regen` | Regenerate a doc the staleness probe flagged. |
| `/maxine-agents:ship-card` / `handoff-card` / `inform` / `pre-pr` | Card lifecycle helpers. |

## Skills

Model-invocable skills (they trigger on a matching ask; each is also callable by name). Each runs a
deterministic scanner under `scripts/` and then applies judgment to its output; both are read-only
unless you ask for the fixes.

| Skill | What it does |
|---|---|
| `agentic-readiness` | Score a repo's readiness for long-running autonomous sessions — 47 criteria across 8 families (instructions, verification loop, deterministic enforcement, tooling, durable state, parallel isolation, git hygiene, self-improvement loop), rubric-versioned — list prioritized findings with the exact fix, seed them as cards via `adopt-scan.sh --readiness`, and track the score over time (`--trend`, `--record`). Engine: `scripts/agentic-readiness.sh`; `devloop-doctor.sh --readiness` remains the loop-adoption view. Catalogue: `docs/agentic-mechanisms/`. Harness-aware since rubric 2: a plugin pinned in `.claude/settings.json` is resolved to its installed copy and its hooks, skills and commands are credited; `--gate` (readiness.floor / readiness.require) turns the score into a CI or pre-commit gate. |
| `agentic-proficiency` | Score your own practices from the Claude Code transcripts on your machine (this repo's sessions by default) — 12 dimensions banded 0–3 (36 points, rubric-versioned): spec quality, corrections, plan-before-code, green-before-done, commit cadence, context hygiene, delegation, parallelism, promotion of corrections, autonomy, error handling, safety — then the next habits with sources, the repo-side mechanism that enforces each, exemplar pointers (never prompt text) and a trend (`--trend`, `--record`). Engine: `scripts/session-proficiency.sh` (needs `jq`; local only). |
| `progress` | What is done, what is left and where the time went, as text charts in the conversation: a header, the drift of the fix cards, a cumulative flow, a burn-up, effort by kind and a cycle-time waterfall (`--card <id>` draws one bar per round, without the drift). Read-only; under 5 done cards it prints the header, the drift of the fix cards and the card ids. Engine: `scripts/progress.sh`, which renders `scripts/progress-data.sh`. |

## Hooks

Every hook first checks that the repo opted in: with no `.claude/maxine-agents.json`, or with
`"enabled": false` in it, a hook exits 0 without output and without writing anything, except
`check-pre-pr.sh` and `guard-risk-tier.sh`, which match a `gh pr create` or a PR merge first and so
read the config of the repo the command runs in, and `deny-reviewer-mutation.sh`, which reads no
config: it acts only inside any agent named `review-correctness`, `review-security`, `review-spec` or `plan-critic`, bare or with any plugin prefix (this plugin's own four, and any other agent that uses one of those names), wherever it runs.
Setting `"enabled": false` turns off every other hook at once. A hook that can block refuses the tool call or the stop with exit code 2 and a reason on
stderr. Every opted-in hook except `ensure-branch-push.sh`, `untracked-baseline.sh`, `idle-pull-nudge.sh` and
`setup-shared-memory.sh` also appends one line to `.claude/.plugin-hook-heartbeat.jsonl`, which
`/maxine-agents:doctor` reads. In the table, `<git-dir>` is the repository's shared git directory.

| Script | Event | Can block | Network | Writes | Turn off |
|---|---|---|---|---|---|
| `emit-plugin-memory-index.sh` | SessionStart | no | no | nothing | `"enabled": false` |
| `ensure-branch-push.sh` | SessionStart, SubagentStart, PostToolUse | no | yes, when started: pushes feature branches to the remote | pid file under `<git-dir>/maxine-agents/branch-push/` | `branchPush.intervalSeconds` set to 0 (the default) |
| `check-plugin-version.sh` | SessionStart | no | no | `<git-dir>/maxine-agents/plugin-version-notified` | leave `minPluginVersion` unset |
| `worktree-sweep.sh` (in `scripts/`) | SessionStart | no | no | removes the loop's own worktrees once stale (tip commit and directory both 6 hours old) and no process has its cwd inside. A review or integration worktree (detached `review-*` scratch, `mq-*` under `worktree.root`, the merge gate's, post-merge's and `agentic-readiness --trend`'s temp worktrees) counts as the loop's own only if the loop marked it when it made it (a marker file in that worktree's git admin directory), wherever the worktree sits, so a person's own `review-*` checkout is never removed. Any worktree named `agent-*` directly under `worktree.root` is treated as an agent lane whoever made it, on a branch or detached: the sweep never commits, so it is removed (even under a `git worktree lock`) only when it holds no uncommitted work, untracked files included, and a branch, remote branch or tag holds its HEAD; one that holds work, holds commits on no branch, or whose status git cannot read is kept and listed by `worktree-sweep.sh status`. A worktree of any of these kinds is also kept while another one is registered below it; the log says so, `status` does not give that reason. Its status read takes no optional lock. One that is not a complete worktree (this repository's worktree registry names no admin directory for it, or its `.git` is gone) is left for the SubagentStop hook's orphan reaper, and `status` says so (when git holds its registration locked, `status` says to unlock it first). Every git call about a worktree is pinned to the admin directory the registry names for it (`--git-dir`, `--work-tree`), never found through the worktree's own `.git` or its parent directories. A stale marked review or integration worktree is removed with its uncommitted files. One process at a time works on a worktree: a lock directory in its git admin directory, released on exit; a worktree another process holds is skipped. Runs `probes.buildProcess` and can send SIGTERM to a build under a stale agent worktree. Prints only its own removal lines; `.claude/.subagentstop.log` | `worktree.reaper` set to `consumer` |
| `untracked-baseline.sh` | SessionStart | no | no | `<git-dir>/maxine-agents/untracked-baseline` | `"enabled": false` |
| `context-guard.sh` | SessionStart, PreToolUse, Stop | yes, only when `contextGuard.mode` is `enforce` (the default is `advisory`) | no | `<git-dir>/maxine-agents/context-guard/`, `.claude/.context-guard.log`, `.claude/.loop-telemetry.jsonl` | `contextGuard.mode` set to `off` |
| `agent-spawn-ledger.sh` | SubagentStart, SubagentStop, PreToolUse, PostToolUse | no | no | `<git-dir>/maxine-agents/agents/` | `"enabled": false` |
| `guard-agent-cap.sh` | PreToolUse | yes: an `Agent` call when the live subagents in the spawn ledger fill the cap (`swarm.maxAgents`, or the `scripts/agent-cap.sh` override: a lower one, or a higher one that you asked for in a message). With `worktree.required` true, also an `Agent` call whose prompt starts with the implementer's standing text and that has no `isolation` | no | nothing | `"enabled": false` |
| `setup-shared-memory.sh` | PreToolUse | no | no | the `~/.claude/projects/<project>/memory` symlink | `memory.shared` false (the default) |
| `check-pre-pr.sh` | PreToolUse | yes: `gh pr create` without the checks `gate.prRequires` names | yes, a GitHub read when the PR is stacked on another | nothing | `"enabled": false`. `gate.prRequires` set to `[]` (with `gate.lint`, `gate.coverage.command` and `minPluginVersion` unset) stops the checks, but a `--head` that does not resolve, a conflicting head and a command the hook cannot evaluate are still refused |
| `guard-commit-branch.sh` | PreToolUse | yes, in the main checkout: with `worktree.required` true, `git commit` on a branch that `guards.protectedBranches` does not list; while a `.claude/.expected-branch` file exists, `git commit` on a branch that the file does not list, and `git checkout <branch>`, `git checkout -b <branch>`, `git switch <branch>` and `git switch -c <branch>` to one. It is a check of the command's text, not a sandbox: it reads these plain spellings only, so `git -C <dir> commit` or an option in front of the subcommand gets past it, and a command that only quotes one of them can be refused. With `worktree.required` true, also `git checkout --detach`, `git switch --detach` and the plain form `git checkout <commit>` there | no | nothing | `worktree.required` false (the default) and no `.claude/.expected-branch` file |
| `require-worktree.sh` | PreToolUse | yes: an edit or write in the main checkout | no | nothing | `worktree.required` false (the default) |
| `deny-agent-background.sh` | PreToolUse | yes: a background agent run | no | nothing | `guards.agentBackground` false (the default) |
| `guard-bare-stash.sh` | PreToolUse | no, it advises | no | nothing | `guards.stashInWorktrees` false (the default) |
| `scratch-guard-advisory.sh` | PreToolUse | no, it advises | no | nothing | `"enabled": false` |
| `guard-risk-tier.sh` | PreToolUse | yes: a PR merge without a clean review, a secret-shaped added line (every mode but `off`), or above the risk cap under `risk.gate: "block"` (the default `advisory` only warns) | yes: reads the PR through GitHub, fetches the default branch | a line in `.claude/.pr-checks/` when a merge is blocked, `.claude/.loop-telemetry.jsonl` | `"enabled": false`. `risk.gate` set to `off` (in the committed config) stops the tier and review checks, but a command the hook cannot evaluate is still refused |
| `guard-push-protected.sh` | PreToolUse | yes: a force-push, deletion or mirror of a protected branch | no | `.claude/.loop-telemetry.jsonl` when it refuses a push | `guards.protectedBranches` set to `[]` |
| `deny-reviewer-mutation.sh` | PreToolUse | yes: inside any agent named `review-correctness`, `review-security`, `review-spec` or `plan-critic`, bare or with any plugin prefix (the payload's `agent_type`; this plugin's own four, and any other agent that uses one of those names), a Bash command that commits, pushes, merges, approves, edits in place, moves cards, runs `review-stamp.sh` (all but its `check`, `show`, `heading` and `rounds`), or writes outside scratch (`$TMPDIR`, `/tmp`), in their common spellings (a deny list over command text, not a sandbox: `git --no-pager push`, an absolute path to git or a subshell gets past it). Bash calls from an agent with any other name, and from the main session, pass untouched | no | nothing (a heartbeat line only in an opted-in repo) | cannot be turned off on its own; it never acts outside those four agents |
| `guard-pull-mode-state.sh` | PreToolUse | yes: a shell or edit-tool write to or deletion of `.claude/.pull-mode` or `.git/maxine-agents/pull-mode-armed` (`scripts/pull-mode.sh` is the way to change the mode) | no | nothing | `"enabled": false` |
| `guard-redact.sh` | PreToolUse | yes: a command that would put text about a private repository into a public one | yes: reads repository visibility through `gh` | cache files under `~/.claude/maxine-agents/redact/`, which the receipt uses too (see Network) | `redact.enabled` false (the default) |
| `emit-loop-telemetry.sh` | PreToolUse, SubagentStop | no | no | `.claude/.loop-telemetry.jsonl` | `"enabled": false` |
| `check-doc-hygiene.sh` | PostToolUse | no, it advises | no | nothing | `docs.lint` set to `off` |
| `stamp-tests-green.sh` | PostToolUse | no | no | `.claude/.pr-checks/`, `.claude/.loop-telemetry.jsonl` | `"enabled": false` |
| `stamp-coverage.sh` | PostToolUse | no | no | `.claude/.pr-checks/`, `.claude/.loop-telemetry.jsonl` | leave `gate.coverage.command` unset |
| `post-merge-publish.sh` | PostToolUse | no | yes: fetches the default branch and runs `merge.postMerge` | `.claude/.pr-checks/postmerge-last.*` | leave `merge.postMerge` unset (the default) |
| `cleanup-agent-worktrees.sh` | SubagentStop | no | no | removes the stopped agent's worktree, saving its uncommitted work first (the only save anywhere; a save that cannot be proven keeps the worktree, and so does another worktree registered below it; the snapshot commit skips the repository's commit hooks, so `risk-tier.sh classify` scans it instead, and a secret-shaped line outside `risk.secretAllowPaths`, or a scan that cannot run, undoes the commit, leaves the files on disk and keeps the worktree; the scan runs after the snapshot commit, so a hook that is killed during the scan leaves that commit on the stopped agent's local branch), then runs the same stale sweep as `worktree-sweep.sh`, which never commits. At every stop the orphan reaper then looks at each `agent-*` directory under `worktree.root` that git does not list (only for a relative root that resolves strictly inside the repository; otherwise it touches nothing and logs why). It deletes none of them. One that may belong to someone stays where it is, with a line in the log that says why: a moved worktree (also after the whole repository was moved), a clone, a worktree of another repository, a symlink, a directory with a registered or moved worktree below it, one with no `.git` of its own that holds any repository, one whose `.git` cannot be read, one a process is inside, one the hook cannot read through in time. Any other is renamed to `<worktree.root>/.trash/<name>.<epoch seconds>` (default `.claude/worktrees/.trash/`), and stays where it is when the rename fails or the log cannot be written. What has been in the trash for 7 days is deleted at the next stop; to keep something, move it out of `worktree.root` before then. No commit is made and no git command runs in such a directory. A registered worktree whose `.git` file is gone is treated the same way once git drops its registration. Runs `probes.buildProcess` and can send SIGTERM to the build process it finds; `.claude/.subagentstop.log`, `.claude/.agent-terminations.jsonl`, and the stopped agent's snapshot commit: on its branch, or, for a detached worktree, a commit whose sha is recorded in `.claude/.agent-terminations.jsonl` | `worktree.reaper` set to `consumer` stops the removals, but the hook still appends one audit line to `.claude/.subagentstop.log` |
| `idle-pull-nudge.sh` | Notification | no, it wakes the session | yes: lists ready cards through the tracker | `.claude/.idle-nudge.log` | pull mode off (the default; `/maxine-agents:pull-stop`) |
| `sync-shared-memory.sh` | Stop | no | yes: pushes the memory branch to `origin` | `.claude/.memory-sync.log` and a commit of the memory files | `memory.shared` false (the default) |
| `check-still-actionable.sh` | Stop | yes: ending a turn while pull mode is on and work is left, or with an unwatched background agent when `swarm.watchdogEnforce` is anything but `advise` or `off` | yes: reads claims and branch state from the remote, pushes branches only through `branch-push.sh` | `.claude/.stop-refusals.log`, `<git-dir>/maxine-agents/stop-state/`, `.claude/.loop-telemetry.jsonl` | pull mode off (the default; `/maxine-agents:pull-stop`) and `swarm.watchdogEnforce` at `advise` (the default) or `off` |
| `cleanup-merged-branches.sh` | Stop | no | no | deletes local branches whose work has merged; `.claude/.branch-prune.log` | `"enabled": false` |
| `sync-vsm-telemetry.sh` | Stop | no | yes, when `vsm.durable` is true: pushes metrics refs | refs under the tracker remote | `vsm.durable` false (the default) |
| `check-doc-staleness.sh` | Stop | no, it advises | no | nothing | `docs.lint` set to `off` |

## Network

The plugin talks to GitHub through `gh` and `git` only, and only to the repo's own remotes and to the
hosts named by `kanban.repo`, `tracker.remote` and the promotion target in `.claude/maxine-agents.json`.
It has no telemetry endpoint: the loop's telemetry is written to local files. It leaves the machine in
two ways: every accepted card's pull request gets a receipt comment (session identity, test-run counts,
review-catch summary, a cost row of tokens, tool uses, milliseconds and escalations, the reviewers'
older faults and Notes, and for a fix the number of places with the same fault and of each kind of answer, with
the search or the reason for having none, with credential shapes replaced; unless the repository is known to be private,
private names are replaced too, the security review's items are only counted, and neither the search, its paths
nor the reason is shown; all of this text is left out when these checks cannot be made; to tell, the receipt reads repository visibility and your list of private
repositories through `gh`, also with `redact.enabled` false), even with `vsm.durable` off; and with `vsm.durable` on, the Stop hook pushes
the metrics refs by itself. It is off by default, and on for everyone who runs the loop in a repository whose committed config sets it
(see "Config that runs commands").
The pushed records hold text, listed under "Durable telemetry sync" below. Hooks that reach the network are marked
in the table above; the commands that do (`/maxine-agents:orchestrate`, `/maxine-agents:promote` and the
kanban scripts) read and write issues, pull requests, labels and refs on those remotes.

## Settings and files it writes

- The project's `.claude/settings.json`: `/maxine-agents:adopt` and the fix step of the
  `agentic-readiness` skill merge a fragment into it through `scripts/readiness-apply.sh --apply`,
  and only when you choose to apply it. The merge adds `permissions.allow` entries (read-only git
  commands and the gate and readiness commands) and `permissions.deny` entries (force-push forms),
  an `enabledPlugins` pin, and an `extraKnownMarketplaces` entry with a GitHub source, so every
  clone fetches that marketplace. No hook writes to the file.
- `.claude/maxine-agents.json`, written by `/maxine-agents:init` and `/maxine-agents:adopt`.
- Per-machine state files named `.claude/.*` (heartbeat, telemetry, pull-mode, claims log, stop
  refusals, `.pr-checks/` stamps), with the matching patterns appended to `.gitignore`.
- `<git-dir>/maxine-agents/`: the agent ledger (`agents/`, with the checksum of each review report an agent
  handed in, never its text), the context-guard totals (`context-guard/`), the state of each session's last stop
  (`stop-state/`), the paths of the untracked files at each session's start (`untracked-baseline/`), the ids of
  the sessions told that the plugin is too old (`plugin-version-notified`), a copy of `.claude/.pull-mode` while
  pull mode is on (`pull-mode-armed`), the lane journal, the merge queue and its gate output (`swarm/`), the
  branch-push pid file, records and log (`branch-push/`), the clone's id (`session-nonce`), the last run of each
  periodic job (`cadence/`), the marker for GitHub access without GraphQL (`gh-transport-rest`), the size of each
  metrics file when it was last published (`vsm-published/`), the metrics fetched from the remote (`vsm-fetch/`),
  the value-stream dashboard (`vsm-dashboard.html`), and temporary files while one of these is written.
- `~/.claude/maxine-agents/`: machine-wide state shared by all your repos.
- The `~/.claude/projects/<project>/memory` symlink that `scripts/setup-shared-memory.sh` creates
  when `memory.shared` is true.
- On the remote: kanban labels, and refs under `refs/maxine-agents/`, outside the branch list: claims
  under `refs/maxine-agents/claim/*`, gate signals under `refs/maxine-agents/gate-clear/*`, and the
  cards, cadence markers and metrics under `refs/maxine-agents/<plane>/*`. After a
  card's PR merges, `scripts/ship-finish.sh` deletes the card's other remote branches whose work the
  merged head holds exactly: the head or an ancestor of it; a branch forked inside the head's history
  whose tree is the head's, or whose own work replayed onto the head's base writes exactly the head's
  tree; or an ancestor of such a branch (`scripts/prune-card-branches.sh`). A config file that does not
  parse deletes nothing; set `branchPrune.afterMerge` to `false` to keep them.
- Files `/maxine-agents:init` generates in your repository, which you commit or delete as you like: the
  plugin's sections in `CLAUDE.md`, `scripts/test.sh` (the gate entry point), `scripts/coverage.sh` (when
  you choose a coverage toolchain) and `.claude/memory/` (the repository's durable memory notes). The CI
  guard workflow `.github/workflows/agentic-guards.yml` comes from `/maxine-agents:adopt`, which writes it
  through `scripts/readiness-apply.sh --apply` when you choose to apply it.
- In your repository: when a helper agent stops, the SubagentStop hook commits its uncommitted work
  to that helper's branch (scanned for secret-shaped lines, and undone when one is found or the scan
  cannot run), then removes the helper's worktree (kept when the commit is undone, when the save cannot be
  proven, while a process is still inside it, or while git lists another worktree below it); stale loop worktrees are removed too. An orphan
  `agent-*` folder under `worktree.root` is moved to `<worktree.root>/.trash/`, a directory the hook
  creates with a `.gitignore` of its own, and deleted 7 days later. `worktree.reaper: "consumer"`
  turns the removals, the moves and the commit off.

## Config that runs commands

`probes.*`, `gate.*` and `merge.postMerge` in a committed `.claude/maxine-agents.json` are shell
commands. The Stop and SubagentStop hooks run `probes.*` from the working tree (the SubagentStop
reaper also sends SIGTERM to a build process it finds in a finished agent's worktree), and so does
the SessionStart worktree sweep, which runs `probes.buildProcess` (and can send that SIGTERM) only
when a stale agent worktree is about to be removed. Only the SubagentStop hook's teardown of the agent that stopped
takes a snapshot commit; no sweep commits. That commit skips the repository's commit hooks on purpose, so a
pre-commit secret scanner does not see it; the hook scans the commit itself and undoes it on a secret-shaped line, or when the scan cannot run. A clean or process filter named in the repository's git config (Git LFS,
for example) still runs: the sweep's status reads re-hash changed files through it, at session start, at every stop
and whenever the doctor or `worktree-sweep.sh status` runs, and the snapshot stages files through it. Those status
reads and the stop hook's snapshot also start git inside a populated submodule of an agent worktree, or inside a
repository a helper created inside its worktree, which the stop hook's save stages as a submodule, so a clean or
process filter named in that repository's own git config runs too; anything that ran in that worktree can write
that config.
`check-pre-pr` runs `gate.lint` from the working tree on `gh pr create`. The merge gate and the
merge queue run `gate.merge` (else `gate.test`) from the default branch's committed config. The
post-merge hook runs `merge.postMerge` from the merged change's committed config. A
`.claude/maxine-agents.json` committed to a repo can therefore run commands on your machine when you
start a session or end a turn there, open a PR or drive its loop. Treat that file like a Makefile, and do not opt an
untrusted clone in without reading it first. Leave `merge.postMerge` unset in a repo you do not
trust. The merge queue trusts `merge-<sha>.json` under `.claude/.pr-checks/`, so anything that can
write that directory can skip the merge gate. Two more keys are not
commands but name a destination: `kanban.repo` and, for the refs backend, **`tracker.remote`**, the
git remote every kanban card write is pushed to. A `maxine-agents.json` shipping a `tracker.remote` you
do not recognize sends that repo's card titles, bodies and state history to that host.
`vsm.durable` is a switch of the same kind: `true` in the committed file makes every Stop push the telemetry
records of everyone who runs the loop in that repository, whoever committed it. `/maxine-agents:adopt` no longer
sets it, but earlier versions did at the advisory and gate levels, so look at the file before you start the loop.

## Uninstall

Run `/plugin uninstall maxine-agents@maxine-agents` (a directory install loads as `maxine-agents@synced`, so run `/plugin uninstall maxine-agents@synced` instead). That removes the hooks and commands. The files
listed under "Settings and files it writes" stay until you delete them: the entries
`scripts/readiness-apply.sh` merged into `.claude/settings.json` (permission rules, the plugin pin
and the marketplace entry), `.claude/maxine-agents.json`, the
`.claude/.*` state files and the `.gitignore` lines, `<git-dir>/maxine-agents/`,
`~/.claude/maxine-agents/`, the memory symlink, the helper worktrees and `.trash/` left under `worktree.root`, the generated files (the plugin's sections in `CLAUDE.md`,
`scripts/test.sh`, `scripts/coverage.sh`, `.github/workflows/agentic-guards.yml` and `.claude/memory/`), and, on the remote, the labels and the `refs/maxine-agents/*` refs.
List those refs with `git ls-remote origin 'refs/maxine-agents/*'` and delete them with
`git ls-remote origin 'refs/maxine-agents/*' | awk '$2 ~ /^refs\/maxine-agents\// {print ":" $2}' | xargs -r git push origin`.
When `tracker.remote` names another remote, the cards are there: run both commands with it in place of `origin` too.
In your clone, delete the local copies of claims and cards with
`git for-each-ref --format='delete %(refname)' refs/maxine-agents-cache/ | git update-ref --stdin`.
An install from before the move to `refs/maxine-agents/` also left `claim/*`, `gate-clear/*` and `devloop/*`
branches. The filter below matches only the plugin's own names, never a branch of yours such as
`feature/claim/x`. List them with
`git ls-remote --heads origin 'claim/*' 'gate-clear/*' 'devloop/*' | awk '$2 ~ /^refs\/heads\/(claim|gate-clear)\/[^\/]+$|^refs\/heads\/devloop\/(kanban|vsm|cadence|cadence-lock)\/./ {print $2}'`
and delete them with
`git ls-remote --heads origin 'claim/*' 'gate-clear/*' 'devloop/*' | awk '$2 ~ /^refs\/heads\/(claim|gate-clear)\/[^\/]+$|^refs\/heads\/devloop\/(kanban|vsm|cadence|cadence-lock)\/./ {print ":" $2}' | xargs -r git push origin`.

## Session-end (Stop) behaviors to know about

Once a repo is opted in, maxine-agents' `Stop` hooks do a little housekeeping when you
end a turn. All of it is logged and scoped, but it is worth knowing:

- **Memory sync (opt-in via `memory.shared`).** If you enabled durable shared memory
  during `/maxine-agents:init`, dirty files under `.claude/memory/` are committed and
  **pushed to your default branch** on Stop. Turn it off by setting
  `"memory": { "shared": false }` in `.claude/maxine-agents.json`.
- **Merged-branch pruning.** Only a local branch whose commits are all on the
  default branch is removed; a squash-merged branch is kept, so delete it by hand.
  Your current branch, checked-out worktrees, `claim/*`/`gate-clear/*` locks,
  and WIP auto-snapshots are always excluded, and deletions are reflog-recoverable and
  logged to `.claude/.branch-prune.log`.
- **Durable telemetry sync (opt-in via `vsm.durable`).** Value-stream telemetry
  (phase transitions, model spend, escalations, interventions, review catches and
  review feedback) is published on Stop to `refs/maxine-agents/vsm/<machine token>/agent/<clone nonce>/<stream>`
  (one set per clone, LOOP162; each record's `actor` field names the session that wrote it).
  The identity is in the REF NAME, so `git ls-remote` shows every contributing clone's
  machine token and nonce without reading a single object; neither is your host or user name.
  The records hold card ids, phases, model names, times, counts and branch names, and also text, pushed as it
  was written: the summaries of your corrections and other steps by hand (`interventions`); of each review
  comment on a merged pull request the author, the file path and the first 400 characters (`review-feedback`);
  what a review of a card found, its cause and what would have prevented it (`review-catches`); why a card went
  to a stronger model (`escalations`); and why a card is blocked (`vsm`). Everyone who can read the remote can
  read them. It is off by default. `"vsm": { "durable": true }` in the committed `.claude/maxine-agents.json` turns
  it on for everyone who runs the loop in that repository; no level of `/maxine-agents:adopt` sets it any more, but
  earlier versions did at two levels. Turn it back off with `"vsm": { "durable": false }`.
- **Claim attribution.** Kanban claim refs pushed to your remote embed
  `<machine token>/agent/<session-id>` so a human can see which machine — and which
  session on it — holds a card; visible to anyone with read access to the repo. The token is
  random: it lives in `~/.claude/maxine-agents/machine-token` (mode 600, minted on first use) and is
  never derived from your host or user name. Deleting that file makes this machine a new
  identity, and its old claims expire by lease. The file is the machine's identity: never copy it to another machine or bake it into an image. (Git's own author and committer fields on the
  loop's commits are separate and follow your git config.)

## Handoffs and parking: nothing lives only on the local disk

A handoff, a park or a stop used to name branches that were only on one machine's disk. Now
every path that records one publishes first and posts second (LOOP146):

- `scripts/branch-push.sh final [--worktrees] [<branch>...]` is the one "push now" entry point. It goes
  through the same push code as the branch-push timer: a plain push, never the default or a protected
  branch, never forced (a non-fast-forward is reported, not overwritten), push remotes respected. A
  branch you name is published even if it predates the timer's baseline (naming it is the consent);
  `--worktrees` adds every other worktree branch holding commits made after that baseline. It prints
  `ok:` lines with the remote branch URL and a compare link, `skipped:` lines for branches in
  `branchPush.localOnly`, and `refused:` lines that name the branch and its unpushed commit count.
  A branch whose remote copy was deleted is never pushed back: `merged:` (its commits are in the
  default branch), `published:` (the timer pushed this tip and nothing is left unpushed) or
  `remote-deleted:` (deleted before reaching the default branch; the commits may exist only
  locally). An auth or offline failure leaves the commits where they are and says so. A swept branch
  that cannot be published but is another session's lane (its card, named in the branch or recorded
  for it in the swarm journal, holds a live claim of another session of this machine, first made before
  the branch was) prints `other-lane:` and does not refuse; that session's `unpushed` (the Stop hook's list)
  then reports the tip as `other-lane:` too, not as a blocking `unpushed:`. Only card ids count (one of
  `cardPrefixes`, then digits). This session's own lanes, lanes tied to no claimed card, and anything
  less certain still refuse (LOOP158). It needs an explicit session id: the harness's
  `CLAUDE_CODE_SESSION_ID` (one per conversation, LOOP162), or `MAXINE_AGENTS_SESSION_ID` /
  `CLAUDE_SESSION_ID` (distinct per session -- a project-level `env` gives every session of the
  checkout the same id); a run with none uses the clone's shared nonce and demotes nothing. `claim-card.sh heartbeat` carries a claim's first time
  forward as `[since:<ts>]`.
- The paths that call it before they post: `kanban-recovery.sh handoff` (`/maxine-agents:handoff-card`),
  `escalate-card.sh`, `handoff-note.sh` (the way to post a park/handoff comment on an Issue:
  `handoff-note.sh --card <id> --issue <n> --note "..." <branch>...`) and `pull-mode.sh off`
  (`/maxine-agents:pull-stop`, the "stop pulling and prepare to exit" act). On a refusal nothing is posted
  and the command exits non-zero. The posted note carries the remote branch URL and the compare link
  for each `ok:` branch only; a `merged:`, `published:` or `remote-deleted:` branch has no remote
  branch to link and is left out of the note.
- The Stop hook is the backstop: it lists `unpushed: <branch> +N` for every worktree branch with commits
  not on the remote. With pull-mode off that is information only; with pull-mode on the stop is refused
  like uncommitted work (bounded by `pullMode.maxRefusalsPerTurn`, never an idle re-stop) until
  `branch-push.sh final --worktrees` ran or you list the branch in `branchPush.localOnly`. It also
  relays `remote-deleted: <branch> +N` lines (a timer-pushed branch deleted on the remote before it
  reached the default branch); those never block a stop.

## Cross-plugin

Other plugins can read the same `.claude/maxine-agents.json` file this plugin generates.
