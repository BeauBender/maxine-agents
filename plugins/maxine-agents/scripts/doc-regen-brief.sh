#!/bin/bash
# scripts/doc-regen-brief.sh -- deterministic regeneration brief for one stale doc: a complete
# implementer-ready card body (heading skeleton, watch list, the drift commits, and the validation
# constraints: doc-lint gate-mode passes, docs.maxLines holds). A haiku-tier implementer executes it.
# Usage: doc-regen-brief.sh <doc-relpath>              brief to stdout
#        doc-regen-brief.sh <doc-relpath> --file-card  file it as a kanban card
# --file-card mints the idempotent id DOCS-regen-<slug>-<doc_sha8>: the same staleness epoch never files
# twice, a regenerated doc (new sha) mints a fresh card. Cards carry `model: haiku`, `epic: doc-hygiene`.
# Exit 0 on success or an idempotent skip; 1 when the doc is exempt or unwatched; 2 usage. bash-3.2-safe.
# Selftest: tests/check-doc-regen-brief.sh
set -u

_drb_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_drb_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_drb_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_drb_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$_drb_dir/kanban-refs-lib.sh"

doc="${1:-}"
[ -n "$doc" ] || { echo "usage: doc-regen-brief.sh <doc-relpath> [--file-card]" >&2; exit 2; }
file_card=0
[ "${2:-}" = "--file-card" ] && file_card=1

repo=$(_kanban_repo_root) || { echo "doc-regen-brief: not in a git repo" >&2; exit 1; }
[ -f "$repo/$doc" ] || { echo "doc-regen-brief: no such doc: $doc" >&2; exit 1; }

info=$("$_drb_dir/doc-staleness.sh" info "$doc" --repo "$repo") \
    || { echo "doc-regen-brief: $doc watches nothing (exempt or directive-less) -- nothing to brief" >&2; exit 1; }
doc_sha="${info%%$'\t'*}"
rest="${info#*$'\t'}"
behind="${rest%%$'\t'*}"
watches="${rest#*$'\t'}"

max_lines=$(devloop_config docs.maxLines "400")
skeleton=$(grep -E '^#{1,6} ' "$repo/$doc" 2>/dev/null | head -40)
default_branch=$(devloop_default_branch_local "$repo")
drift=$(git -C "$repo" log --oneline "${doc_sha}..refs/remotes/origin/${default_branch}" -- $watches 2>/dev/null | head -30)
[ -n "$drift" ] || drift=$(git -C "$repo" log --oneline "${doc_sha}..HEAD" -- $watches 2>/dev/null | head -30)

slug=$(printf '%s' "$doc" | sed 's/\.md$//; s|/|-|g; s/[^A-Za-z0-9._-]/-/g')
card_id="DOCS-regen-${slug}-$(printf '%s' "$doc_sha" | cut -c1-8)"

brief() {
    cat <<EOF
---
epic: doc-hygiene
depends_on: []
gate: ""
requires: []
model: haiku
kind: docs
---

# ${card_id} -- regenerate stale doc \`${doc}\`

**Type:** doc regeneration (filed by doc-regen-brief.sh; deterministic
staleness: ${behind} commits touched the watched paths since this doc
last changed).

## The doc and what it watches

- Doc: \`${doc}\` (last changed at \`${doc_sha}\`)
- Watches: \`${watches}\`

## Drift to fold in (commits the doc slept through)

\`\`\`
${drift:-<none listed -- diff the watched paths against the doc yourself>}
\`\`\`

## Current heading skeleton (keep unless the drift demands a new section)

\`\`\`
${skeleton:-<no headings>}
\`\`\`

## Acceptance criteria

- [ ] The doc accurately reflects the watched paths at current origin/${default_branch}
      (walk the drift commits above; verify claims against the code).
- [ ] Heading skeleton preserved except where drift demands additions.
- [ ] <= ${max_lines} lines (docs.maxLines).
- [ ] \`MAXINE_AGENTS_DOCS_LINT=gate doc-lint.sh --paths ${doc}\` exits 0.
- [ ] The devloop:watches directive (if any) is preserved verbatim.

## NOT to touch

Anything other than \`${doc}\`.
EOF
}

if [ "$file_card" -eq 0 ]; then
    brief
    exit 0
fi

# --- idempotent filing -----------------------------------------------------
source_mode=$(_kanban_effective_source "") || source_mode=files
exists=0
if [ "$source_mode" = issues ] && command -v gh >/dev/null 2>&1; then
    num=$(_issues_number_for_id "$card_id" 2>/dev/null) || num=""
    [ -n "$num" ] && exists=1
elif [ "$source_mode" = refs ]; then
    refs_card_exists "$card_id" 2>/dev/null && exists=1
else
    hit=$(card_file "$card_id" 2>/dev/null) || hit=""
    [ -n "$hit" ] && exists=1
fi
if [ "$exists" -eq 1 ]; then
    echo "doc-regen-brief: ${card_id} already filed -- skipping (idempotent; a regenerated doc mints a fresh id on its next drift)"
    exit 0
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/doc-regen.XXXXXX") || exit 1
trap 'rm -rf "$scratch"' EXIT
brief > "$scratch/${card_id}.md"
"$_drb_dir/file-card.sh" --id "$card_id" --file "$scratch/${card_id}.md" --origin doc-regen
