# shellcheck shell=bash
# lib/gitignore-ensure.sh — the ONE tier-c .gitignore pattern list.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe.
# maxine-agents-only (reached via each caller's own ../lib resolution).
# Every path the plugin's hooks OR its command docs write under .claude/ must be gitignored in a consumer,
# or the loop dirties the tree it runs in. scripts/init-generate.sh and scripts/adopt-apply.sh both call
# devloop_ensure_gitignore, so the list lives here once. PATTERNS, not enumerated filenames, where a pattern
# fits (.claude/.*.log covers every hook log present and future); literal entries for the one-line,
# extension-less sentinels. Selftest: tests/check-tierc-gitignore-coverage.sh (the list covers every hook-
# and doc-written .claude/ path), tests/check-init-generate.sh and tests/check-adopt-apply.sh (callers land it).

MAXINE_AGENTS_TIERC_GITIGNORE_PATTERNS='.claude/.pull-mode
.claude/.last-reflect
.claude/.expected-branch
.claude/.iteration-blocked
.claude/worktrees/
.claude/.*.log
.claude/.*.jsonl
.claude/.*.tsv
.claude/.pr-checks/
.claude/.receipts/
.claude/signing.local'

# devloop_ensure_gitignore <repo-root> [dry-run]
#   Appends every missing pattern to <repo-root>/.gitignore (creating it),
#   grep-idempotent: a second run appends nothing. Prints the number of
#   patterns added on stdout. With a second argument of "dry-run" nothing is
#   written; instead each missing pattern is printed as
#   "would add to .gitignore: <pattern>" and the count is still printed last.
devloop_ensure_gitignore() {
    local root="$1" mode="${2:-}" gi line added=0
    gi="$root/.gitignore"
    [ "$mode" = "dry-run" ] || touch "$gi"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        if ! grep -qxF "$line" "$gi" 2>/dev/null; then
            if [ "$mode" = "dry-run" ]; then
                echo "would add to .gitignore: $line"
            else
                printf '%s\n' "$line" >> "$gi"
            fi
            added=$((added + 1))
        fi
    done <<EOF2
$MAXINE_AGENTS_TIERC_GITIGNORE_PATTERNS
EOF2
    echo "$added"
}
