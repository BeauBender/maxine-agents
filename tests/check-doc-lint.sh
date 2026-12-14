#!/bin/bash
# tests/check-doc-lint.sh -- selftest for
# plugins/maxine-agents/scripts/doc-lint.sh (AI-team D1): red/green per rule,
# fence + inline-code immunity, the structure carve-outs, docs.rules
# subsetting, and the off/advisory/gate mode exits.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
lint="$plugin_root/scripts/doc-lint.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-doc-lint-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2])" 1 ;;
    esac
}
check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (must NOT contain [$2])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

# =============================================================================
# Fixture repo with one specimen per rule + clean controls.
# =============================================================================
work="$tmp/work"
make_fixture_repo "$work" '{"enabled":true}'

mkdir -p "$work/docs" "$work/plugins/demo/commands" "$work/sub"

# Clean control.
cat > "$work/docs/clean.md" <<'EOF'
# Clean doc

Intro prose.

## Section

Body.
EOF

# dup-headings + stale-markers specimen (the live rot classes).
cat > "$work/docs/rotten.md" <<'EOF'
# Rotten doc

## Verification

Body one.

## Verification

(pending)
EOF

# single-h1 violations: none, then two.
cat > "$work/docs/no-h1.md" <<'EOF'
## Only a section

Prose.
EOF
cat > "$work/docs/two-h1.md" <<'EOF'
# First

Prose.

# Second

Prose.
EOF

# skeleton: level skip + empty section; fenced-body section is NOT empty.
cat > "$work/docs/skeleton.md" <<'EOF'
# Skeleton

## Empty one

## After empty

#### Skipped here

Body.

## Fenced body

```
code only
```
EOF

# dead-links: one broken relative link, one good, one templated (skipped).
cat > "$work/docs/links.md" <<'EOF'
# Links

[good](clean.md) and [broken](missing-target.md) and
[templated](${CLAUDE_PLUGIN_ROOT}/x.md) and [web](https://example.com/x.md).
EOF

# orphans: dir with README index; linked.md is linked, orphan.md is not.
cat > "$work/sub/README.md" <<'EOF'
Index stub table.

- [linked](linked.md)
EOF
printf '# Linked\n\nBody.\n' > "$work/sub/linked.md"
printf '# Orphan\n\nBody.\n' > "$work/sub/orphan.md"

# structure carve-out: a command prompt with no H1 + dup H2s must be quiet.
cat > "$work/plugins/demo/commands/do-thing.md" <<'EOF'
---
description: prompt file
---

## 1. Step

x

## 1. Step

x
EOF

# max-lines specimen (60 lines, threshold override 50 below).
seq 1 60 | sed 's/^/line /' > "$work/docs/long.md"

# fence + inline-code immunity: markers/headings inside code never flag.
cat > "$work/docs/fenced.md" <<'EOF'
# Fenced

Mentioning `(pending)` as inline code is fine.

```
# not a heading
(pending)
TBD
```

Real body.
EOF

git -C "$work" add -A
git -C "$work" commit -q -m fixtures

run_lint() { (cd "$work" && "$lint" 2>/dev/null); }

# =============================================================================
# 1. Rule red/green.
# =============================================================================
out=$(cd "$work" && MAXINE_AGENTS_DOCS_MAXLINES=50 "$lint" 2>/dev/null)
check_contains "dup-headings flags the duplicate H2" "dup-headings:docs/rotten.md" "$out"
check_contains "stale-markers flags (pending)" 'stale-markers:docs/rotten.md:9: contains "(pending)"' "$out"
check_contains "single-h1 flags a missing H1 in docs/" "single-h1:docs/no-h1.md" "$out"
check_contains "single-h1 flags a second H1" "single-h1:docs/two-h1.md:5" "$out"
check_contains "skeleton flags the empty section" "skeleton:docs/skeleton.md:3" "$out"
check_contains "skeleton flags the level skip" "level skips 2 -> 4" "$out"
check_contains "dead-links flags the broken relative link" "dead-links:docs/links.md" "$out"
check_not_contains "dead-links skips the good link" "clean.md" "$out"
check_not_contains "dead-links skips templated targets" "CLAUDE_PLUGIN_ROOT" "$out"
check_contains "orphans flags the unlinked doc under a README dir" "orphans:sub/orphan.md" "$out"
check_not_contains "orphans passes the linked doc" "orphans:sub/linked.md" "$out"
check_not_contains "README itself is never an orphan" "orphans:sub/README.md" "$out"
check_contains "max-lines flags past the (env-overridden) ceiling" "max-lines:docs/long.md" "$out"
check_not_contains "a fenced-only section is NOT empty" "skeleton:docs/skeleton.md:12" "$out"
check_not_contains "fence content never flags markers/headings" "fenced.md" "$out"
check_not_contains "command prompts are structure-exempt" "do-thing.md" "$out"
check_not_contains "the clean doc is clean" "clean.md:" "$out"

# =============================================================================
# 2. docs.rules subsetting.
# =============================================================================
out=$(cd "$work" && MAXINE_AGENTS_DOCS_RULES='["stale-markers"]' "$lint" 2>/dev/null)
check_contains "subset keeps the chosen rule" "stale-markers:" "$out"
check_not_contains "subset drops the others (dup)" "dup-headings:" "$out"
check_not_contains "subset drops the others (h1)" "single-h1:" "$out"

# =============================================================================
# 3. Modes.
# =============================================================================
(cd "$work" && MAXINE_AGENTS_DOCS_LINT=off "$lint") >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && report "mode off: exit 0" 0 || report "mode off rc (rc=$rc)" 1
out=$(cd "$work" && MAXINE_AGENTS_DOCS_LINT=off "$lint" 2>/dev/null)
[ -z "$out" ] && report "mode off: no output at all" 0 || report "mode off must be silent" 1

run_lint >/dev/null; rc=$?
[ "$rc" -eq 0 ] && report "mode advisory (default): findings but exit 0" 0 \
    || report "advisory must exit 0 (rc=$rc)" 1

(cd "$work" && MAXINE_AGENTS_DOCS_LINT=gate "$lint") >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && report "mode gate: findings -> exit 1" 0 || report "gate must exit 1 (rc=$rc)" 1

rm -f "$work/docs/rotten.md" "$work/docs/no-h1.md" "$work/docs/two-h1.md" \
      "$work/docs/skeleton.md" "$work/docs/links.md" "$work/sub/orphan.md" "$work/docs/long.md"
git -C "$work" add -A && git -C "$work" commit -q -m clean
(cd "$work" && MAXINE_AGENTS_DOCS_LINT=gate "$lint") >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && report "mode gate: clean tree -> exit 0" 0 || report "gate clean must exit 0 (rc=$rc)" 1

# =============================================================================
# 4. --paths restricts scope; --list-rules prints ids.
# =============================================================================
printf '# T\n\n(pending)\n' > "$work/docs/clean.md"
git -C "$work" add -A && git -C "$work" commit -q -m re-rot
out=$(cd "$work" && "$lint" --paths docs/clean.md 2>/dev/null)
check_contains "--paths lints the named file" "stale-markers:docs/clean.md" "$out"
out=$("$lint" --list-rules)
check_contains "--list-rules names every rule" "dup-headings" "$out"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-doc-lint: ok (all checks passed)"
    exit 0
fi
echo "check-doc-lint: $fail check(s) failed" >&2
exit 1
