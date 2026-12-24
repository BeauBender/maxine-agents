# Kanban schema — the maxine-agents kanban/claims plane

The card schema, state model, and label vocabulary for `plugins/maxine-agents/scripts/`'s
kanban + claims plane (LOOP4). Repo-specific content (capability-tier
probing, model-routing, the historical Issues-migration narrative) is dropped;
everything else is portable as-is or as a `devloop_config` knob. See
`docs/config-spec.md` for the `kanban.*` key contract this doc assumes.

## Three backends, one contract

A card moves through the same five states — `backlog | staged | in-progress
| review | done` — regardless of backend. `kanban.source` (`devloop_config`)
picks which one is authoritative for a repo; `KANBAN_SOURCE` env overrides it
per-invocation; `--source=files|issues|refs` overrides both per-call.

- **`issues` (default).** A card is a GitHub Issue in `kanban.repo` (or
  `KANBAN_ISSUES_REPO`, which wins over config — see below). Identity and
  metadata are labels; the body is the Issue body, 1:1 with the card
  markdown after its closing front-matter `---`.
- **`files`.** A card is a markdown file under `<repo>/kanban/<state>/`.
  This is the **no-`gh`-required fallback**: it needs only git, so it is
  the operative mode whenever `gh` is absent OR `kanban.source` is
  explicitly `"files"`. State transitions are path-scoped git commits
  (`kanban.sh` commits only the card paths it touches, never `git add -A`).
- **`refs`** (tracker proposal option C, refs-kanban R2/R3;
  `scripts/kanban-refs-lib.sh`). A card is a git ref
  `refs/maxine-agents/kanban/<id>` on the **tracker remote**
  (`tracker.remote`, default `origin` — a remote name, path, or URL; any
  bare git repo works, which is how repo-less codebases and multi-repo
  fleets share one tracker). The ref's `payload` blob is the card `.md`
  **verbatim, front-matter included** (so `card_field`/`card_deps`/
  `card_requires` and these templates apply unchanged); the commit message
  line is `{"id","state","ts","actor"}` — state lives ONLY there
  (front-matter has no state key), and the title is always derived from
  the payload's first `# ` heading, never round-tripped through JSON.
  Every write **chains to the previous tip**, and every UPDATE is
  **compare-and-swap** against the tip the writing session observed
  (`refstore_publish_cas`; creation is create-only via
  `refstore_acquire`), so `git log` on a card ref is its audit trail in
  the literal sense: every accepted move with actor + timestamp, and a
  concurrent losing writer is refused loudly (re-sync and retry), never
  silently orphaned (AR-08, decided 2026-08-28). Discovery is ONE prune-fetch
  into the local cache namespace `refs/maxine-agents-cache/kanban/*`; all reads
  are then local. Offline: reads serve the stale cache with a loud
  notice; **writes refuse** (never fabricate); id minting fails closed.
  Upsert refuses to clobber a different card owning the id (the issues
  title-mismatch guard's analogue). Dependencies resolve against THIS
  plane (a dep is done iff its card ref says `state:done`); claims,
  gates (`gate-clear/<id>` refs), and capability checks are the shared
  planes all three backends read — note claims and gate refs live on
  `origin` even when `tracker.remote` points elsewhere. **Consequence, and
  the current limit of the shared-tracker idea:** the mutex is per code
  repo, so two DIFFERENT repos pointed at one tracker can each claim the
  same card successfully. A shared tracker is safe for a single repo (or
  for humans coordinating by hand); routing claims through the tracker is
  future work, not shipped.

**Auto-degrade:** if the resolved source is `issues` but `gh` is not on
`PATH`, every wrapper degrades to `files` and prints one stderr notice
(`# kanban: gh not found — degrading to --source=files`). This is the
zero-install floor: the kanban plane always works with git alone. `refs`
needs no `gh` at all, so the degrade rule never touches it.

**Repo resolution (`issues` mode):** `KANBAN_ISSUES_REPO` env (if set) wins
outright; else `devloop_config kanban.repo`; else derive `owner/repo` from
`git remote get-url origin`. A repo with no `kanban.repo` config and no
`origin` remote gets a clear error naming what's missing, not a crash.

**Empty/uninitialized repo:** `claim-card.sh ready` on a repo with no `gh`
available AND no `kanban/<state>/` directories yet (files mode, never
initialized) exits 0 with an empty ready list and one notice line — never an
error spew. Same for a fresh Issues-mode repo with zero cards.

## Card front-matter

Fenced by `---` at the top of the markdown. Every key is optional; a card
with none behaves as before (actionable iff unclaimed).

```markdown
---
id: FIX42                        # authoritative card ID (else derived from the filename)
epic: some-grouping              # optional grouping for reporting
kind: fix                        # required by file-card.sh: feature | fix | harness | docs | chore | decision
workstream: ""                   # optional parallel-track label — organizational only, not a readiness input
depends_on: [FIX40, FIX41]       # card IDs that must be done first (a DAG)
gate: ""                         # optional non-card blocker; grammar below
requires: []                     # optional capability labels this card needs (see below)
model: ""                        # optional orchestrator routing hint (haiku|sonnet|opus|<topTier>)
minPlugin: maxine-agents>=0.6.0       # optional minimum plugin version(s); list form [maxine-agents>=0.6.0, swift-gates>=0.3.0]
---

# FIX42 — <title>
...
```

In `issues` mode this maps onto labels (`scripts/kanban-issues-lib.sh`,
`_issues_labels_for` / `_issues_card_body`):

| Concern | Encoding |
|---|---|
| id | label `id:<ID>` |
| state | label `state:<state>`, **plus** open/closed — `state:done` ⇒ closed, anything else ⇒ open |
| `epic:` | label `epic:<slug>` |
| `kind:` | label `kind:<k>` (one of `feature`, `fix`, `harness`, `docs`, `chore`, `decision`; `file-card.sh` refuses a card with none or another value) |
| `gate:` | label `gate:<value>` — **display only**; the real gate-open signal is always the shared `refs/maxine-agents/gate-clear/<id>` git ref (both backends read the same ref) |
| `requires:` | one `requires:<label>` label per entry |
| `depends_on:` | one `depends:<id>` label per entry |
| `model:` | label `model:<tier>` |
| `minPlugin:` | one `min:<plugin>>=<version>` label per entry (LOOP129) |
| body | Issue body, verbatim, 1:1 with the markdown after front-matter |

**Filename convention (files mode / card authoring):** `<id>-<short-kebab>.md`
or `<id>.md`. Once a card lives only as an Issue, its identity is the `id:`
label — there is no filename.

**Parity guard (LOOP21, Issue #39):** `scripts/kanban.sh audit` (issues mode
only — files mode is a no-op there, since front-matter already IS the
source of truth in that backend) is a read-only cross-check, independent of
the write path above: for every open `id:`-labeled Issue, it looks for a
`depends_on:` line stranded in the Issue *body* — the signature of a card
whose front-matter fence broke, or one hand-crafted straight via `gh issue
create`, either of which bypasses `_issues_labels_for`'s label derivation
entirely — and flags any disagreement against that Issue's `depends:<id>`
labels. Exits non-zero (naming each mismatch) when drift is found, 0 when
clean; never mutates anything.

## Readiness

A card is **ready** iff all of:

1. it is in `backlog` (open, not staged/in-progress/review/done),
2. it is **unclaimed** — no `refs/maxine-agents/claim/<id>` git ref, or one that is a release tombstone (see Claims below),
3. every `depends_on` id is **done** on the authoritative remote state,
4. its `gate` is clear (see Gate grammar), and
5. its `requires:` labels are a subset of the pulling agent's capabilities
   (agent-relative; see Capability requirements), and
6. every `minPlugin:` entry is met by the installed plugin (see Minimum plugin version).

Readiness is **computed**, never a stored field —
`scripts/kanban-lib.sh::card_ready`/`list_ready` (files mode) or
`scripts/kanban-issues-lib.sh::issues_card_ready_verdict`/`issues_list_ready`
(issues mode). Claim-checking, gate evaluation, and capability matching are
the **same shared functions in either mode**, so the two backends can never
disagree on those three questions — only "which cards exist and what state
are they in" differs by backend. `scripts/claim-card.sh ready` is the one
CLI surface for "what can I pull right now," regardless of backend.

Network reads degrade safely offline. git reads are time-boxed (a few seconds,
`perl alarm`). The issues-mode reads (REST `gh api repos/<repo>/issues`, through
`_issues_rest_list`/`_issues_rest_view` in `kanban-issues-lib.sh`, LOOP209) run under `lib/bounded.sh`'s `devloop_bounded`, since `gh` ignores a
plain alarm: `ISSUES_TIMEOUT` seconds per read, one deadline across all its pages (1-99999, default 30; LOOP163). A read cut by
the bound is a failed read whose error says `gh timed out after Ns (ISSUES_TIMEOUT)`. A list stops at
`ISSUES_REST_MAXPAGES` pages (default 100 = 10000 raw items, PRs included): strict readers fail, best-effort
ones warn and use what they read. Issues reads take `owner/repo` or `host/owner/repo` (GitHub Enterprise, sent as
`gh api --hostname host`); anything else is refused. `swarm-scheduler.sh lint|stacks|cards` exit 3 when the
read itself fails: a failed or capped read is never an empty backlog.
When the readiness read fails, issues mode replays the
last cached snapshot (`.claude/.issues-ready-cache.tsv`) with a `# drift:`
warning (no snapshot: it fails); the board has no snapshot and fails; the id lookups
and enumerations fail like any other gh error (the id mint and the issue writers stop;
best-effort callers such as the claim's already-done advisory and `doc-regen-brief.sh`'s
idempotency check go on as if no issue were found). Files mode reads the last-known state it can see locally.

## Claims (`scripts/claim-card.sh`)

The claim lock is a **git ref**, `refs/maxine-agents/claim/<id>`, independent of
which kanban backend is active — Issues and files both read the same ref to
answer "is this claimed." Two backends create that ref:

- **git-push (default).** `git push origin <new-commit>:refs/maxine-agents/claim/<id>`.
  Atomic: git only accepts the push if the ref doesn't already exist, so a
  losing race is a plain rejected push. Requires push access to `origin`,
  nothing else — no `gh`, no extra config.
- **`CLAIM_GH_REPO` (gh-api backend, opt-in).** When this env var names a
  `owner/repo`, claims are created/read/released via GitHub's Git Data API
  (`gh api repos/<R>/git/refs`, `--jq` throughout — never a raw payload
  piped to system `jq`) instead of a local git push. Same arbitration
  semantics: `POST .../git/refs` creating `refs/maxine-agents/claim/<id>` succeeds
  (2xx) or fails (422 = the ref already exists = lost race); `DELETE
  .../git/refs/maxine-agents/claim/<id>` releases. Useful when the working repo
  doesn't have push access to wherever claims should live, or claims should
  be centralized somewhere other than the kanban repo itself.

`CLAIM_GH_REPO` is opt-in only — unset means the git-push backend, always
(no auto-derivation the way `kanban.repo` derives from `origin`).

```
scripts/claim-card.sh ready                       # bare ids, rarest-capability-first
scripts/claim-card.sh claim   <id>                 # atomically claim (exit 1 = lost race / not ready)
scripts/claim-card.sh claim   <id> --mint          # the id-mint's claim: a minted tombstone counts as taken (LOOP186, below)
scripts/claim-card.sh check   <id>                 # holder + age; exit 0 iff claimed
scripts/claim-card.sh release <id> [--force]         # delete the claim ref (a refused delete leaves a tombstone, below); another session's live claim needs --force
scripts/claim-card.sh release <id> --minted <n>      # file-card's release: never a delete, leaves a minted tombstone (LOOP186, below)
scripts/claim-card.sh list                         # every current claim, with holder/age
scripts/claim-card.sh heartbeat <id>                # refresh this session's own claim's lease clock
scripts/claim-card.sh adopt <id>                    # take a gone session's claim of this machine token over (LOOP162)
scripts/claim-card.sh reap [--apply]                # release provably-stale claims (dry-run by default)
scripts/claim-card.sh guard <id> [<branch>|-] [--adopt]  # may this session work on the card? 0 yes, 19 another session's claim or commit, 14 cannot tell
```

### Lease → heartbeat → reap

A claim is advisory-stale after `CLAIM_LEASE_HOURS` (default 6) with no
activity. `heartbeat` re-stamps a claim this session holds (refuses to touch
another holder's claim). A session is `<machine token>/agent/<sid>` (`lib/session-id.sh`;
under Claude Code the sid is the conversation's `CLAUDE_CODE_SESSION_ID`, LOOP162),
and a claim held under the clone's nonce (minted with no harness id) counts as
every session's of the clone -- a `heartbeat` refreshes it under that nonce, never
handing it to one conversation. `adopt` re-stamps a claim of another session under this
machine token to this one -- for a session that is gone (a crash, or a `/clear` that
started a new conversation); it checks no liveness. A claim that changes hands starts
its `[since:]` (the first-claimed time `heartbeat` carries forward) over. `reap` releases a claim only when it is **both**
lease-expired **and** shows no activity (no matching remote branch, no open
PR) — conservative by construction; any check failing (e.g. `gh`
unavailable) leaves the claim alone. `--apply` actually deletes; the
default is a dry-run. Every applied reap, and every `guard --adopt` that went on past something, is logged to
`.claude/.claim-reap.log`.

`guard` is asked by `kanban.sh move <id> in-progress`, by `merge-queue.sh` and by the loop before it starts an implementer.
`CLAIM_READ_TIMEOUT` (seconds, default 30) limits each of its reads of the remote, and 12 times that the `adopt` that
`--adopt` runs; raise it when a slow link ends in exit 14. A head that `--adopt` set aside stays set aside in this clone, also
when somebody pushes the same commit again.

### Tombstones (a host that refuses ref deletes)

Some hosts — the git proxy of a Claude Code cloud session — refuse a push that
**deletes** a remote ref while creating and force-updating refs works, so a plain
`release` would fail after every merge and the claims would pile up. `release`
therefore tries the delete first and, only when that is refused, force-updates the
claim ref to a **tombstone**: a commit whose message starts
`released <id> by <releaser> at <ISO-UTC>` (plus ` (was <holder>)` when it ends
another session's claim: `release <id> --force` or a reap), on the empty tree where
the host accepts one (git-push: always, with no parent), else the default branch's
tree. Where deletes work no tombstone is ever written.

`release <id> [--force]` also checks the holder: a ref holding another session's
**live** claim is refused with `not your claim: held by <holder> (use --force)`, exit 1,
the ref untouched; `--force` (anywhere after the verb) ends it, as a delete or as a
tombstone naming `(was <holder>)`. A claim of this session — or of its clone's nonce or a
legacy 2-part holder, which every session of the clone may refresh — releases without it,
and `reap --apply` forces the stale claims it has proven dead. Nothing readable (no
message, an unparseable one) means no holder to check.

| Who | What it does with a tombstone |
|---|---|
| `release` | writes it, leased on the claim it read: git-push pushes with `--force-with-lease=<ref>:<claim-sha>` (a parentless commit), and the delete it tries first is leased on the same sha; the gh backend first takes the claim's **turn** on the sha it read (below), then deletes or tombstones the ref. Either way a release never clobbers a claim it did not read; if the tombstone write is refused too it reports both errors, exits 1, and leaves the claim in place |
| `claim` | takes it over: git-push force-updates it with `--force-with-lease` on the tombstone's sha, the gh backend takes the tombstone's **turn**, then moves the ref to a claim commit whose parent is the tombstone, so two claimers racing over one tombstone get one winner and a `LOST RACE or already claimed` for the other; a gh failure that is not a lost race is reported as a backend error |
| `check`, `list`, `ready`, the Stop-hook summary, `swarm-lane.sh recover` | read it as **unclaimed** (`check` exits 1 and prints nothing; `list` and the summary omit it; `ready` lists the card as pullable; no `release-candidate`) |
| `heartbeat`, `adopt` | refuse with one line, `not claimed`, exit 1 — a tombstone is not a claim to renew or take over |
| `reap` | a dry run lists tombstones under their own heading; `--apply` deletes each leased on the sha the scan read (`reaped <n> tombstone(s)`), leaves a tombstone a rival re-claimed since (`<n> tombstone(s) kept: moved since it was read`) and, where deletes are refused, leaves them and says so once (`<n> tombstone(s) kept: delete refused`); a stale live claim whose delete is refused is tombstoned |

**The turn (gh backend).** GitHub enforces `force=false` on a `PATCH` only for branches: outside
`refs/heads/` a `PATCH` overwrites the ref, and a `DELETE` never has a precondition. The one write it does
guard is a create (`POST git/refs` answers 422 when the ref exists). So before the gh backend moves or
deletes `claim/<id>` off a sha it read (release, reap, a tombstone, a claim over a tombstone, heartbeat,
adopt), it creates `refs/maxine-agents/claim-turn/<id>/<sha>`: one session wins it, every other gets 422 and
writes nothing. The winner re-reads the claim, writes only if it still points at that sha, and deletes its
turn afterwards. A commit sha never comes back, so a session that wins a turn given up since reads a newer
sha and stops. The turn ref points at a commit whose message is `turn <id> <sha> at <epoch seconds>` (the
API gives a ref no date), so a turn a stopped session left expires: `reap --apply` deletes a turn on the
claim's current sha once it is older than five minutes, and one on a sha the claim has left once it predates
reap's claim listing. A turn that cannot record its time is never made: when that commit fails the write is
refused and can be retried. Reap judges turns only on reads that answered: when the claim listing fails it
checks no turn, and a turn whose time cannot be read is kept and reported. The git-push backend needs no turn: git
enforces `--force-with-lease` on every ref, heartbeat and adopt included. The gh backend must not share a
claim plane with git-push writers: a gh write can overwrite a git-push move that lands in the round trip
between its re-read and its write.

A claim ref is classified by the first word of its commit message
(`lib/claim-tombstone.sh`, the one classifier): `claim` = held, `released` = tombstone =
unclaimed, anything else = held (the fail-safe side). A tombstone is the only ref state
besides "absent" that means unclaimed. The gh backend asks for the empty tree with
`POST .../git/trees` and the body `{"tree":[]}`; where the API does not accept that (its
acceptance is unverified) it uses the base tree of the default branch's head — the
message, not the tree, marks a tombstone. The Git Data API has no precondition for a
`DELETE`, so on the gh backend a delete of a ref the caller read (`reap`'s tombstone
delete, a stale claim) re-reads the ref right before it and skips it if it moved; a claim
that lands in the one round trip between that read and the `DELETE` is still lost, and a
`release` of a gh ref that read as absent deletes with no precondition at all (the API cannot
tell a 404 from a failed read, so an unreadable gh ref counts as absent).

`release` never mistakes a **failed read** for "nothing there": on git-push a failed
`ls-remote` stops it (`release: cannot read claim/<id> on origin: <git's reason>`); a claim
whose holder cannot be read is refused without `--force` (`release: cannot read the holder
of claim/<id> (use --force)`); and a ref that read as absent is deleted with
`--force-with-lease=<ref>:` (expect absent), so a claim that lands before the push is kept
(a release of a claim that is simply not there is a no-op, `released <id> (was not claimed)`).
A ref that vanished between a read and a leased delete is reported as moved
(conservative). The
live claim's commit message is unchanged, and so are the lease semantics.

### Minted tombstones (the id-mint, LOOP186)

`file-card.sh` mints `<PREFIX><N>` from a scan (files, `origin/main`, the `id:*` labels) and then
claims `claim/<id>` as the collision guard. A release that *deletes* that ref, or a plain
tombstone, guards nothing afterwards, and the label index can lag a filing by minutes — so two
sessions minting within minutes used to file the same id (`LOOP184`, 2026-10-30). The claim-ref
vocabulary therefore has one more state, a **minted tombstone**:

```
released <id> by <releaser> at <ISO-UTC> (minted <issue-number>)
```

It is written by `claim-card.sh release <id> --minted <issue-number>` — which never deletes, even
where the host allows deletes — and `file-card.sh` makes that its last step, printing
`released <id> (minted <issue-number>)`. (`(was <holder>)`, when present, comes first;
`(minted N)` is always last.) `devloop_claim_minted_number` in `lib/claim-tombstone.sh` is the one
reader.

| Who | What it does with a minted tombstone |
|---|---|
| `claim <id>` (ordinary) | treats it as **free** — it is a tombstone (first word `released`) — and takes it over as above; exits 3 when the repo has not opted in |
| `claim --mint <id>` (the id-mint) | treats it as **taken**: exits 1, `<id> was already minted (issue #<n>)`, the ref untouched; `file-card.sh` then tries the next number |
| `check`, `list`, `ready`, `heartbeat`, `adopt` | exactly as for any tombstone |
| `release <id> --minted <n>` | over a live claim writes it; over a plain tombstone upgrades it; over a minted one leaves it |
| `reap` | keeps a minted tombstone for `CLAIM_MINTED_KEEP_HOURS` (default 48) after its `at <ISO>` time, then reaps it like any tombstone; one whose time cannot be read is reaped like a plain tombstone |

If the re-label succeeds but the index never shows the Issue under its new label, `file-card.sh`
dies with `not re-staging`; both claims then end `(minted …)`, and the card copy (a private
`mktemp` file) is kept and its path printed in the hint — on every other exit it is removed. (If
that copy cannot be made, the hint names the original card file, which carries no `id:` yet: add the
printed id to its front-matter before re-running.) A re-mint that cannot claim any id dies with
`could not claim an ID`, leaves the Issue labeled as filed and never releases the old id as its own. After a collision re-mint (LOOP212) that die's message also ends `; issue #N still carries id:<old>, shared with #W -- re-label it by hand`, naming the Issue that must be re-labeled. A second collision round that dies before its re-label now frees the new id plainly (LOOP212), so no minted tombstone is left for an Issue that does not carry that id yet.

Under `--mint` a tombstone whose message cannot be re-read (gh backend) counts as taken, never as
free. The minted tombstone is written **only by issues-mode prefix mints**; files and refs modes
(and `--id` mode) keep their scan-based guard and release as before.

`file-card.sh` also never trusts a snapshot: the `id:*` label scan is a **live** strict REST read
(a failed or capped read aborts the mint with `cannot enumerate Issues to mint safely`; the ready
cache is never consulted), and after filing it re-reads the label index once more. If another
Issue carries the same `id:<id>` label, the lowest Issue number keeps the id; the later filer
re-mints, re-labels its own Issue (`id:<old>` → `id:<new>`), re-stages the card, and releases the
old id's claim as `(minted <winner's number>)`.

## Gate grammar

`gate:` expresses a non-card blocker. Empty ⇒ open. **Unknown grammar fails
closed** (blocked) — an unrecognized gate string must never silently open.

| Gate | Open when | Cleared by |
|---|---|---|
| `manual:<owner>` | `refs/maxine-agents/gate-clear/<id>` exists | `scripts/kanban.sh gate-clear <id>` |
| `check:<script>` | `<repo>/<script>` exits 0 (time-boxed) | the probe passing |
| `not-before:<ISO8601>` | wall clock ≥ the timestamp | time passing |

`scripts/kanban.sh gate-status <id>` reports open/blocked and why. The gate
ref push is the same shared signal in both backends; issues mode
additionally does a best-effort `gate:*` label sync so a card's displayed
labels don't lie about an already-clear gate (never blocks the ref push
itself — the actual mutation — on that sync failing).

## Capability requirements

`requires:` is a flat list of capability labels the pulling agent must have.
An agent's capability set comes from the `CLAUDE_AGENT_CAPS` env var
(comma/space-separated labels) — this plugin ships no capability-probing
script of its own (tier-probing is repo-specific VZ/macOS tooling, out of
scope for a language-agnostic plugin). A consumer that wants live-probed capabilities
sets `CLAUDE_AGENT_CAPS` from its own probe before calling these scripts.

**Safe degrade:** empty `requires:` ⇒ anyone can pull it; unknown agent caps
(nothing set) ⇒ treated as capable — a card is never accidentally
unclaimable because no probe layer is wired up.

**Rarest-first ordering:** `list_ready`/`issues_list_ready` sort ready cards
by descending "specificity" (sum of a static per-label weight), so a
capability-constrained agent is offered the card that most needs it first.
A repo-specific weighting would encode VZ/macOS tiers
(`neural-engine`=5, `macos-baremetal`=4, …); this plugin uses a
uniform weight of 1 per label (specificity = count of `requires:` labels).
A consumer with real capability tiers can override `_label_weight` locally.

## Minimum plugin version (LOOP129)

`minPlugin:` names the plugin version a card needs: `maxine-agents>=0.6.0`, or a
list `[maxine-agents>=0.6.0, swift-gates>=0.3.0]` (a bare version means maxine-agents),
always on the key's own line: a multi-line YAML list is not read, and `file-card.sh`
refuses a `minPlugin:` key with no value on its line.
A running session does not pick up a plugin update by itself, so a card that
relies on a newer plugin (a guard, a script) is withheld from older copies:
`claim-card.sh ready` hides it and prints one line per hidden card on stderr,
and `claim` refuses it with the same line (in issues mode `claim` reads the card's
labels first: an id with no Issue is a number reservation and is allowed, while a
lookup or label read that fails refuses the claim, since it cannot show the card
demands no minimum; so does an explicit `KANBAN_ISSUES_REPO` / `kanban.repo` that is not
`[HOST/]OWNER/REPO`, and only a local-path origin with no explicit repo skips the check):

```
LOOP9 needs maxine-agents>=0.6.0 (installed 0.5.0): run `claude plugin update maxine-agents@<marketplace>` then `/reload-plugins`
```

The installed version is the running copy's (`${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json`,
else `installed_plugins.json`; `lib/plugin-version.sh`). Versions compare as
semver; one that does not parse (a commit hash) is unknown and never meets a
minimum, so a card that demands one stays hidden (fail closed). `file-card.sh`
refuses an entry that does not parse, `kanban.sh stage` writes the `min:` labels,
and the hidden line is printed only for a card that is otherwise ready. The
repo-level counterpart is `minPluginVersion` in `.claude/maxine-agents.json`
(docs/config-spec.md); `scripts/plugin-update.sh` runs the update.

## Model routing hint

`model:` (`haiku|sonnet|opus|<topTier>`) is read by a card but **not
resolved** by this plane — model routing (the `topTier` config knob,
`route_model`-style complexity assessment, the orchestrator-routing
reminder on claim) is `maxine-agents`'s model-routing surface, a separate card's
scope. This plane only stores/mirrors the field.

`kind:` records where the work went. `card_kind <id>` (`kanban-lib.sh`) prints the recorded kind bare: the
front-matter `kind:` or the `kind:<k>` label. A card filed before `kind:` existed gets a derived one, printed
`<kind> derived`: the body's `**Type:**` line (bug/fix/review map to fix; test/hardening/perf/prevention to
harness; refactor to chore; doc/docs to docs), then a legacy label, then a specific id prefix (BUG, CHORE,
DOC; never the generic FIX), else `unclassified`. A kind is never guessed from the card's prose.

## Card templates

### Epic-card (coarse)

```markdown
---
id: <PREFIX><N>
epic: <epic-slug>
kind: <feature | fix | harness | docs | chore | decision>
workstream: <track-name>
depends_on: [<ids that must land first>]
gate: ""
requires: [<capability labels>]
model: ""
---

# <ID> — <one-line title>

## Goal
## Context / rationale
## Scope (directional, not line-pinned)
## Acceptance criteria (outcome-level)
- [ ] <observable outcome, or a stated design / code-quality property>
## Approach (not binding)
<function names, code shapes, a finding's proposed fix>
```

### Implementer-ready card (decomposed, zero-scope-reasoning-required)

```markdown
---
id: <PARENT>-a
epic: <parent epic>
depends_on: [<sibling ids that must land first>]
gate: ""
requires: [<capability labels>]
model: sonnet
kind: <feature | fix | harness | docs | chore | decision>
---

# <PARENT>-a — <one-line imperative title>

## Exact files to touch
## Acceptance test to write FIRST (red → green)
## Acceptance criteria
- [ ] <observable outcome, or a stated design / code-quality property such as "process control lives only in the supervisor">
## Approach (not binding)
<function names, code shapes, a finding's proposed fix>
## Expected behavior
## NOT to touch
## Test / gate command
```

## Risk line (FSD audit, row 1)

A card may declare its PLANNED tier in the body -- `Risk: H` or `**Risk:** H` at
the start of a line, or a bold `**Risk:** H` label mid-line (the template's
`**Type:** bug (x) · **Risk:** M`); values `L`/`M`/`H` or `low`/`med`/`medium`/`high`;
the highest declared wins (LOOP271) -- backend-agnostic prose, not front-matter, so it survives
every backend unchanged (issues mode maps front-matter to labels and drops
unknown keys). `scripts/risk-tier.sh classify --card <id>` reads it; the
computed tier of the actual diff can only be RAISED by it, never lowered
(`planned=` vs `computed=` in the verdict shows the disagreement). Write it
at breakdown/decomposition time when the work is known to touch a
consequential surface; leave it out otherwise -- the diff is tiered at
merge time regardless (`hooks/guard-risk-tier.sh`, `merge-queue.sh`).

Two card types ride on this plane without ever entering the implementer
queue: `SAMPLE-<card>` (filed by `scripts/receipt.sh file-sample` when the
platform-side sample picks an auto-merged change for a human look -- gated
`manual:<owner>`, cleared with `kanban.sh gate-clear`) and the human-merged
PR itself (a `human-gate` lane, finalized by `ship-finish.sh` once
`verify-merged.sh` sees MERGED). Both carry the change's **evidence
receipt** (`.claude/.receipts/<card>-<sha7>.json` + `.md`, tier-c; also
posted to the PR as a comment) so the reviewer decides from a record, not
a transcript.

## Impact estimate (LOOP105)

A planned leaf may carry one line in its body, starting at column 0:
`impact: <kind>=<number>`. `<kind>` is `cycle_hours`, `tokens` or
`metric:<name>` (`[a-z][a-z0-9_]*`); `<number>` is a positive decimal of at
most 12 characters with at most 2 decimal places (the target prints with 2, so
a finer estimate would read as 0.00). The orchestrator writes it during
`/maxine-agents:plan` (step 3, recorded in step 8), and `scripts/swarm-target.sh` sums a swarm's
estimates into one target (docs/vsm-schema.md §Swarm targets). Anything else
after `impact:` (zero, negative, an unknown kind, a second `impact:` line) is
rejected, never read as zero; a card with no line is unestimated. The match is
purely textual: a quoted `impact:` at column 0 (including inside a code fence)
is read as the estimate (beside a real line it fails as a second line), and a
prose line that starts with `impact:` fails closed, making the card unplannable
until it is indented or reworded.

## Touch-sets (AI-team S1)

The implementer-ready template's `## Exact files to touch` list doubles
as the card's MACHINE-READABLE touch-set — the swarm scheduler's
admission input. `scripts/swarm-touchset.sh extract <id>` parses it
(list items until the next heading; a leading backticked span is taken
exactly, trimmed of leading/trailing whitespace (tabs included) — a span with an
interior tab or other control character is dropped — otherwise the first token with
trailing `.,;:)` stripped); every further backticked span on the same
bullet line is extracted too when it is a LITERAL path: no whitespace or control character, no leading `-`
or `/`, none of ``* ? [ ] " ' \ , ( ) $ = ; < > | { } #`` or a backtick, no `.`/`..`/empty segment, at least one
letter or digit; dotless names such as `Makefile` count, so a prose code word may also land in the set (that only
over-conflicts). Globs are honoured only as a line's FIRST entry. Duplicates collapse. Existing cards may gain
later prose paths in their set; entries may be exact paths, `dir/` prefixes, or globs.

- A card with NO such section is **undeclared** (`extract` exits 3): the
  scheduler treats it as conflicting with everything — the safe default;
  `/maxine-agents:plan` decomposition is what declares sets.
- `overlap` compares two sets as literal prefixes (glob-truncated),
  deliberately conservative: over-conflict costs throughput, never
  correctness. An entry whose literal prefix is empty (`*`, `**`,
  `*.md`) conflicts with everything, like an undeclared card. The prefix stops at the first `*`, `?`, `[` or
  backslash, and an absolute, `.`, `./`-led, `/./`-bearing, `//`-bearing or `..`-segment entry also has an empty
  prefix (names that merely contain dots, such as `a..b.md`, `.github/` or `x/..y/z`, keep theirs).
  `swarm.overlapExempt` globs (e.g. a changelog every card
  appends to) are excluded — the merge queue resolves those serially.
  An append-only table that many lanes add rows to (a runbook index, say),
  guarded by a check that catches a duplicate row, can take `merge=union` in the
  consumer's `.gitattributes`, so two lanes' rows merge without a conflict.
  Never use it for a file whose rows are edited in place.
- Declared sets are **admission control, not law**: at review time
  `verify <id> <branch>` diffs the branch against the declared set; an
  out-of-set file is a review finding (rework it out, or accept and
  re-admit against the now-real footprint). The diff is the truth.

## Self-tests

`tests/check-kanban-lib.sh` (files-mode readiness engine),
`tests/check-kanban-issues-lib.sh` (issues-mode read/write, mocked `gh`),
`tests/check-kanban-sh.sh` (the `kanban.sh` CLI dispatcher),
`tests/check-claim-card.sh` (claims — both the git-push and `CLAIM_GH_REPO`
backends, plus the empty-repo/no-`gh` degrade paths).
