---
description: File a single ad-hoc backlog card end-to-end. Takes a short spec (id-prefix, title, epic, requires, model, one-paragraph body), authors the card to a scratch path outside the repo, then calls scripts/file-card.sh to mint an ID, claim it, stage it via kanban.sh, and release the claim.
argument-hint: '--prefix <PREFIX> --origin <slug> --title "..." --epic <slug> [--requires "..."] [--model haiku|sonnet|opus] [--body "..."]'
---

**Precondition:** if the repo has no `.claude/maxine-agents.json`, stop and tell the user to run `/maxine-agents:init`; do not write anything.

You are filing ONE ad-hoc backlog card end-to-end. The user invoked
`/maxine-agents:file-card [args]`.

**Relationship to siblings:** `/maxine-agents:plan` = plan→batch (many
wired cards, one commit, used after a plan is approved). `/maxine-agents:
file-card` = one ad-hoc card now. `/maxine-agents:orchestrate` consumes
whatever lands in backlog. No overlap.

## Inputs

Collect from the user's invocation args or from context (ask only if
genuinely ambiguous):

| Field | Flag / natural language | Default |
|---|---|---|
| ID prefix | `--prefix FIX` or `--id CHORE-foo-bar` | Required |
| Title | `--title "..."` or first sentence | Required |
| Epic | `--epic <slug>` | Required |
| Requires | `--requires "label1 label2"` (space-separated labels) | `[]` |
| Model | `--model <haiku\|sonnet\|opus>` | `sonnet` |
| Kind | `--kind <feature\|fix\|harness\|docs\|chore\|decision>` | Required (`file-card.sh` refuses a card with none) |
| Origin | `--origin <slug>`: `owner` (a person asked for it), `work` (found while working on a card) or one that `file-card.sh` lists | Required |
| Finding | `--finding <pass>:<id>@<commit>` with the origin `review` or `pre-pr-review` (which get a card: the review contract) | none |
| Found in | `--found-in <ID>`: the card the fault was found in | none |
| Gate | `--gate "manual:<owner>"` or `not-before:<ISO>` | `""` (open) |
| Depends on | `--depends-on "ID1 ID2"` (space-separated ids) | `[]` |
| Body | everything else / `--body "..."` | Required |

**Prefix vs id:** Use `--prefix <PREFIX>` for a numeric-suffix id
(`<PREFIX>137`, `<PREFIX>138`, …) — the prefixes this repo recognizes are
`devloop_config cardPrefixes` (default `["FIX"]`). Use `--id CHORE-some-slug`
for a slug-style id that won't collide numerically.

**`requires:` labels:** use only labels documented in
`${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md` / this repo's own convention.
Empty = anyone can pull.

## Hard constraints (baked in — never work around them)

- **Never write into `kanban/` directly from the main checkout when
  `worktree.required` is on** — the `require-worktree` guard blocks
  Edit/Write and mutating Bash ops in the main checkout (see
  the configuration spec). Even with that guard off, author the card to a
  scratch path outside the repo (`mktemp` or the session scratchpad) — it's
  the safer default regardless, since it never touches a git-tracked file
  directly. `${CLAUDE_PLUGIN_ROOT}/scripts/kanban.sh stage` is always the
  right way in: by default (`--source=issues`) it upserts the card straight
  to a `state:backlog` GitHub Issue (no file, no commit); `--source=files`
  is how a file legitimately enters the `kanban/` tree instead.
- **Never `git add -A`.** `kanban.sh` is path-scoped (relevant to
  `--source=files` mode, which commits).
- **Claim before filing; release after.** `file-card.sh` handles both
  automatically.
- **No automatic dedup.** Look at the board (`kanban.sh list`) for an existing card first.

## Steps

### 1. Resolve inputs
Parse flags and fill in defaults. If `--prefix` is given, it's a
numeric-suffix run — `file-card.sh` mints the next free ID. If `--id` is
given, that exact id is used. Fail loud if neither is present.

Format `depends_on` and `requires` as YAML lists: `[FIX133, FIX134]` and
`[label1, label2]`.

### 2. Author the card to a scratch path

Use the **Bash tool** (NOT Edit/Write) to write the card to a temp file
outside the repo:

```bash
SCRATCH=$(mktemp -t file-card-XXXXXX.md)
cat > "$SCRATCH" << 'EOF'
---
epic: <epic>
depends_on: [<depends_on_ids>]
gate: "<gate>"
requires: [<requires_labels>]
model: <model>
kind: <feature | fix | harness | docs | chore | decision>
---

# <TITLE>

## Goal
<one-paragraph body>

## Acceptance criteria
- [ ] <observable outcome, or a stated design / code-quality property>
- [ ] the repo's gate command green (`devloop_config gate.test`)

## Approach (not binding)
<function names, code shapes>

## Notes
<any relevant context, constraints, or links>
EOF
echo "$SCRATCH"
```

A finding's proposed fix goes under Approach; the criterion is the outcome
the fix must produce, so it survives a redesign.

For an **implementer-ready card** (one you or the orchestrator has fully
decomposed), use the implementer-ready template from
`${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md` instead (with `## Exact files
to touch`, `## Acceptance test to write FIRST`, etc.).

### 3. Invoke `file-card.sh`

```bash
cd <repo-root>   # must be inside the repo so git rev-parse works
"${CLAUDE_PLUGIN_ROOT}/scripts/file-card.sh" \
    --prefix FIX --origin <slug> \   # OR: --id CHORE-foo-bar
    --file "$SCRATCH" \
    [--kebab short-slug] # optional; derived from card title if omitted
```

`file-card.sh` will:
1. Validate the card's front-matter and origin, and judge a review finding.
2. Mint the next free `<PREFIX><N>` id (scanning all kanban states +
   `origin/main` + live Issues' `id:` labels), claiming it race-safely via
   `claim-card.sh`. On a collision it renumbers up to 10 times. A
   `--prefix` mint hard-refuses if Issues can't be enumerated (fail-closed:
   a blind mint could silently overwrite a different live Issue).
3. Inject `id: <minted-id>` into the card's front-matter.
4. Stage the card via `kanban.sh stage` — default: a `gh` upsert straight
   to a new `state:backlog` Issue, no file, no commit. `--source=files`
   preserves the file-tree path (`kanban/backlog/<id>-<kebab>.md`,
   committed).
5. Issues mode: nothing to push — skip. Files mode only: pull-rebase +
   push to land the kanban-plane commit.
6. Release the claim (card is filed, not being worked — immediately
   pullable).

### 4. Report

Print the card id and where it landed:
```
filed FIX137 → a GitHub Issue (state:backlog)        # --source=issues (default)
filed FIX137 → kanban/backlog/FIX137-short-slug.md   # --source=files
```

If `file-card.sh` fails, surface the error verbatim. Common causes:
- Missing required front-matter field or origin → add it and re-run.
- `refused:` a finding that gets no card → do what the message says.
- Claim collision exhausted retries → a burst of simultaneous filing; just
  re-run.
- Issues unreachable during a `--prefix` mint → fix network/`gh` auth, or
  fall back to `--source=files` if you deliberately want the file-tree
  path.
- Push rejected (`--source=files` only) → `git pull --rebase origin main`
  manually, then re-run.

## Notes

- Keep cards **coarse but detail-complete** for work that will go through
  `/maxine-agents:orchestrate` (directional scope, not line-pinned). For work
  an implementer will be spawned to build directly, use the
  implementer-ready template.
- Set `model: opus` on a card you want `/maxine-agents:orchestrate` to decompose
  at pull time (each leaf is then spawned at its routed tier;
  a card that needs no decomposition is spawned at topTier).
- Set `model: haiku` for doc/reference/mechanical work.
- Add `gate: "manual:<owner>"` if the card needs explicit owner sign-off
  before it can be pulled.
- The `requires:` list gates which agents can pull the card (host
  capabilities). Leave empty if any agent can do it.
