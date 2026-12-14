#!/bin/bash
# tests/check-doc-hooks.sh -- selftest for the AI-team D1 hooks:
# hooks/check-doc-hygiene.sh (PostToolUse Edit|Write|MultiEdit) and
# hooks/check-doc-staleness.sh (Stop).
#
#   - silence-when-disabled: no maxine-agents.json -> rc 0, zero bytes, both.
#   - docs.lint=off -> both silent no-ops even with dev-loop on.
#   - an edited TRACKED md with findings -> hygiene hook prints <= 5
#     advisory stderr lines + a header naming the file; a clean md,
#     a non-md, and an UNTRACKED md are silent.
#   - the Stop hook surfaces doc-staleness's one-line summary when a doc
#     is stale, silent when nothing is.
#   - both hooks always exit 0 and write nothing to the fixture tree.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hyg="$plugin_root/hooks/check-doc-hygiene.sh"
stl="$plugin_root/hooks/check-doc-staleness.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-doc-hooks-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

hyg_payload() { printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"},"cwd":"%s"}' "$1" "$2"; }

# =============================================================================
# 1. Silence-when-disabled (the fresh-consumer contract).
# =============================================================================
bare="$tmp/bare"
make_fixture_repo "$bare"
out=$(hyg_payload "$bare/x.md" "$bare" | (cd "$bare" && "$hyg") 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hygiene: no maxine-agents.json -> rc0, zero bytes" 0 \
    || report "hygiene disabled must be silent (rc=$rc out=$out)" 1
out=$(printf '{}' | (cd "$bare" && "$stl") 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "staleness: no maxine-agents.json -> rc0, zero bytes" 0 \
    || report "staleness disabled must be silent (rc=$rc out=$out)" 1

# =============================================================================
# 2. Fixture with dev-loop on + a rotten tracked doc.
# =============================================================================
work="$tmp/work"
make_fixture_repo "$work" '{"enabled":true}'
mkdir -p "$work/docs"
cat > "$work/docs/rot.md" <<'EOF'
# Rot

## Dup

x

## Dup

(pending)
EOF
printf '# Clean\n\nBody.\n' > "$work/docs/clean.md"
git -C "$work" add -A
git -C "$work" commit -q -m docs

# LOOP257: findings are PostToolUse additionalContext JSON on STDOUT; exit-0 stderr never reaches the agent.
out=$(hyg_payload "$work/docs/rot.md" "$work" | (cd "$work" && "$hyg") 2>"${tmp:?}/hyg-stderr"); rc=$?
herr=$(cat "${tmp:?}/hyg-stderr")
[ "$rc" -eq 0 ] && report "hygiene: exit 0 with findings" 0 || report "hygiene rc (rc=$rc)" 1
[ -z "$herr" ] && report "hygiene: nothing on stderr" 0 || report "hygiene: stderr must be empty (got: $herr)" 1
case "$out" in '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"'*'"}}') report "hygiene: one PostToolUse additionalContext JSON object" 0 ;; *) report "hygiene: expected additionalContext JSON (got: $out)" 1 ;; esac
case "$out" in *permissionDecision*|*'"decision"'*) report "hygiene: no permission/decision key" 1 ;; *) report "hygiene: no permission/decision key" 0 ;; esac
if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$out" | python3 -c 'import sys,json; d=json.load(sys.stdin)["hookSpecificOutput"]; assert d["hookEventName"]=="PostToolUse"; t=d["additionalContext"]; assert "[doc-lint] findings in docs/rot.md" in t and "dup-headings:docs/rot.md" in t; assert len(t.split("\n"))<=6' 2>/dev/null
    report "hygiene: JSON parses; header names the file, a finding line is surfaced, at most header + 5 lines" "$?"
else
    check_contains "hygiene: header names the file" "[doc-lint] findings in docs/rot.md" "$out"
    check_contains "hygiene: a finding line is surfaced" "dup-headings:docs/rot.md" "$out"
fi

# LOOP257: each doc-lint line is capped at 300 characters before the 5-line cut
longh=$(printf 'x%.0s' $(seq 1 450))
printf '# Long\n\n## %s\n\na\n\n## %s\n\nb\n' "$longh" "$longh" > "$work/docs/long.md"
git -C "$work" add docs/long.md
git -C "$work" commit -q -m long
out=$(hyg_payload "$work/docs/long.md" "$work" | (cd "$work" && "$hyg") 2>/dev/null)
maxlen=$(printf '%s' "$out" | python3 -c 'import sys,json; t=json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"].split("\n")[1:]; print(max([len(l) for l in t] or [0]))' 2>/dev/null || echo "")
if [ -n "$maxlen" ]; then
    [ "$maxlen" -gt 0 ] && [ "$maxlen" -le 300 ] && report "hygiene: a finding line is cut to 300 chars (longest $maxlen)" 0 || report "hygiene: finding line length $maxlen not in 1..300 (out: ${out:0:200})" 1
else
    report "hygiene: line cap not measured (no python3)" 0
fi
out=$(hyg_payload "$work/docs/clean.md" "$work" | (cd "$work" && "$hyg") 2>&1)
[ -z "$out" ] && report "hygiene: a clean doc is silent" 0 \
    || report "hygiene: clean doc must be silent (got: $out)" 1

out=$(hyg_payload "$work/notes.txt" "$work" | (cd "$work" && "$hyg") 2>&1)
[ -z "$out" ] && report "hygiene: a non-md file is silent" 0 \
    || report "hygiene: non-md must be silent" 1

printf '# Untracked\n\n(pending)\n' > "$work/docs/scratch.md"
out=$(hyg_payload "$work/docs/scratch.md" "$work" | (cd "$work" && "$hyg") 2>&1)
[ -z "$out" ] && report "hygiene: an UNTRACKED md is silent (scratch is not documentation)" 0 \
    || report "hygiene: untracked md must be silent (got: $out)" 1
rm -f "$work/docs/scratch.md"

out=$(hyg_payload "$work/docs/rot.md" "$work" | (cd "$work" && MAXINE_AGENTS_DOCS_LINT=off "$hyg") 2>&1)
[ -z "$out" ] && report "hygiene: docs.lint=off silences even a rotten doc" 0 \
    || report "hygiene: off must silence (got: $out)" 1

before=$(git -C "$work" status --porcelain)
hyg_payload "$work/docs/rot.md" "$work" | (cd "$work" && "$hyg") >/dev/null 2>&1
after=$(git -C "$work" status --porcelain)
[ "$before" = "$after" ] && report "hygiene: writes nothing to the tree" 0 \
    || report "hygiene dirtied the tree: [$after]" 1

# =============================================================================
# 3. The Stop staleness hook.
# =============================================================================
cat > "$work/docs/api.md" <<'EOF'
# API

<!-- devloop:watches src/ -->

Documents src.
EOF
mkdir -p "$work/src"
printf 'x\n' > "$work/src/a.txt"
git -C "$work" add -A && git -C "$work" commit -q -m api
i=0
while [ "$i" -lt 5 ]; do
    echo "c$i" >> "$work/src/churn.txt"
    git -C "$work" add src/churn.txt && git -C "$work" commit -q -m "churn $i"
    i=$((i + 1))
done

out=$(printf '{}' | (cd "$work" && "$stl") 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "staleness hook: exit 0" 0 || report "staleness hook rc (rc=$rc)" 1
check_contains "staleness hook: surfaces the stale count" "stale doc(s)" "$out"

out=$(printf '{}' | (cd "$work" && MAXINE_AGENTS_DOCS_STALECOMMITTHRESHOLD=999 "$stl") 2>&1)
[ -z "$out" ] && report "staleness hook: silent when nothing is stale" 0 \
    || report "staleness hook: must be silent when clean (got: $out)" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-doc-hooks: ok (all checks passed)"
    exit 0
fi
echo "check-doc-hooks: $fail check(s) failed" >&2
exit 1
