#!/bin/bash
# tests/check-plugin-memory-budget.sh -- LOOP13. Static content-lint over
# plugins/maxine-agents/memory/: the MEMORY.md index stays glance-able (<=25
# non-blank lines, excluding its own H1 title line), every
# ${CLAUDE_PLUGIN_ROOT}/memory/<file>.md pointer in it resolves to a real
# file, every loop_*.md lesson carries "tier: plugin" front-matter and
# stays under a 60-line ceiling, and every shipped lesson file is actually
# indexed (no orphan a session could never recall).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
memory_dir="$plugin_root/memory"
index="$memory_dir/MEMORY.md"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

if [ ! -f "$index" ]; then
    echo "FAIL - $index does not exist" >&2
    echo "check-plugin-memory-budget: 1 check(s) FAILED" >&2
    exit 1
fi

# ===========================================================================
# 1. Index budget: <=25 non-blank lines, excluding the H1 title (line 1).
# ===========================================================================
body_lines=0
tail_nonblank=$(tail -n +2 "$index" | grep -c '[^[:space:]]')
[ -n "$tail_nonblank" ] && body_lines="$tail_nonblank"
report "MEMORY.md index is <=25 non-blank lines excluding its title (got $body_lines)" \
    "$([ "$body_lines" -le 25 ] && echo 0 || echo 1)"

# ===========================================================================
# 2. Every ${CLAUDE_PLUGIN_ROOT}/memory/<file>.md pointer resolves.
# ===========================================================================
pointers=$(grep -o '\${CLAUDE_PLUGIN_ROOT}/memory/[A-Za-z0-9_.-]*\.md' "$index" 2>/dev/null | LC_ALL=C sort -u)
pointer_count=0
if [ -n "$pointers" ]; then
    while IFS= read -r ptr; do
        [ -z "$ptr" ] && continue
        pointer_count=$((pointer_count + 1))
        rel="${ptr#\$\{CLAUDE_PLUGIN_ROOT\}/}"
        target="$plugin_root/$rel"
        if [ -f "$target" ]; then
            echo "ok - pointer resolves: $ptr"
        else
            fail=$((fail + 1))
            echo "FAIL - pointer does not resolve: $ptr -> $target" >&2
        fi
    done <<EOF
$pointers
EOF
fi
report "MEMORY.md has at least one lesson pointer" "$([ "$pointer_count" -gt 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 3. Every loop_*.md lesson: "tier: plugin" front-matter, <=60 lines, and
#    referenced by at least one pointer in the index (no orphans).
# ===========================================================================
lessons=$(find "$memory_dir" -maxdepth 1 -type f -name 'loop_*.md' 2>/dev/null | LC_ALL=C sort)
lesson_count=0
for lf in $lessons; do
    [ -f "$lf" ] || continue
    lesson_count=$((lesson_count + 1))
    base=$(basename "$lf")

    # Front matter = the text between the first two "---" lines.
    fm=$(awk '/^---$/{n++; next} n==1' "$lf")
    tierline=$(printf '%s\n' "$fm" | grep -E '^[[:space:]]*tier:[[:space:]]*plugin[[:space:]]*$')
    report "$base has metadata.tier: plugin front-matter" "$([ -n "$tierline" ] && echo 0 || echo 1)"

    lines=$(wc -l < "$lf" | tr -d '[:space:]')
    report "$base is <=60 lines (got $lines)" "$([ "$lines" -le 60 ] && echo 0 || echo 1)"

    printf '%s\n' "$pointers" | grep -qF "memory/$base"
    report "$base is referenced by the MEMORY.md index" "$?"
done
report "at least one loop_*.md lesson file exists" "$([ "$lesson_count" -gt 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-plugin-memory-budget: ok ($lesson_count lesson(s), $pointer_count pointer(s))"
    exit 0
fi
echo "check-plugin-memory-budget: $fail check(s) FAILED" >&2
exit 1
