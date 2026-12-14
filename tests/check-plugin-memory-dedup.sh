#!/bin/bash
# tests/check-plugin-memory-dedup.sh -- LOOP13. Fixture selftest for
# plugins/maxine-agents/scripts/check-memory-dedup.sh, the CONSUMER-facing
# collision check (a script a consumer wires into its own gate flow, not
# a hook this repo runs on itself). Exercises it against scratch fixture
# "consumer repos" -- never touches a real consumer or the real
# ~/.claude/plugins install.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
memory_dir="$plugin_root/memory"
dedup="$plugin_root/scripts/check-memory-dedup.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-memory-dedup-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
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

[ -x "$dedup" ] || report "scripts/check-memory-dedup.sh is executable" 1

# Pick one real shipped lesson name to collide with, so this test tracks
# real plugin content instead of a name that could drift out of sync.
sample_lesson=$(find "$memory_dir" -maxdepth 1 -type f -name 'loop_*.md' 2>/dev/null | LC_ALL=C sort | head -n 1)
sample_base=$(basename "$sample_lesson" .md)               # e.g. loop_dont_mask_gate_exit_code
sample_core="${sample_base#loop_}"                          # e.g. dont_mask_gate_exit_code

# ===========================================================================
# 1. No <repo>/.claude/memory/ at all -> ok, nothing to check.
# ===========================================================================
none="$tmp/no-memory-dir"
mkdir -p "$none"
out=$("$dedup" "$none" "$memory_dir" 2>&1)
rc=$?
report "no .claude/memory/ -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "no .claude/memory/ -> reports ok" "$(printf '%s' "$out" | grep -q "ok" && echo 0 || echo 1)"

# ===========================================================================
# 2. Plugin memory dir not found -> degrades gracefully, exit 0.
# ===========================================================================
missing_plugin="$tmp/consumer-a/.claude/memory"
mkdir -p "$missing_plugin"
cat > "$missing_plugin/feedback_whatever.md" <<'EOF'
---
name: feedback_whatever
---
body
EOF
out=$("$dedup" "$tmp/consumer-a" "$tmp/no-such-plugin-memory-dir" 2>&1)
rc=$?
report "plugin memory dir missing -> exit 0 (degrades, doesn't block)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 3. A consumer lesson whose name: collides (same core slug, different
#    tier prefix) with a real shipped plugin lesson -> FAILS.
# ===========================================================================
collide="$tmp/consumer-collide/.claude/memory"
mkdir -p "$collide"
cat > "$collide/feedback_${sample_core}.md" <<EOF
---
name: feedback_${sample_core}
description: "an independently-authored local copy of the same lesson"
---
This consumer repo re-derived the same lesson locally instead of relying
on the plugin's shipped tier-b copy.
EOF
out=$("$dedup" "$tmp/consumer-collide" "$memory_dir" 2>&1)
rc=$?
report "colliding name: -> exit 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
report "colliding name: -> names both files in the failure output" \
    "$(printf '%s' "$out" | grep -q "feedback_${sample_core}" && printf '%s' "$out" | grep -q "$sample_base" && echo 0 || echo 1)"

# ===========================================================================
# 4. A consumer lesson with a genuinely distinct name: -> passes clean.
# ===========================================================================
distinct="$tmp/consumer-distinct/.claude/memory"
mkdir -p "$distinct"
cat > "$distinct/project_totally_unrelated_repo_specific_thing.md" <<'EOF'
---
name: project_totally_unrelated_repo_specific_thing
description: "genuinely repo-specific, no plugin equivalent"
---
body
EOF
out=$("$dedup" "$tmp/consumer-distinct" "$memory_dir" 2>&1)
rc=$?
report "distinct name: -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "distinct name: -> reports ok" "$(printf '%s' "$out" | grep -q "check-memory-dedup: ok" && echo 0 || echo 1)"

# ===========================================================================
# 5. A consumer memory file with no name: front-matter at all is skipped,
#    not miscounted as a collision or a crash.
# ===========================================================================
noname="$tmp/consumer-noname/.claude/memory"
mkdir -p "$noname"
cat > "$noname/random.md" <<'EOF'
just some prose, no front matter at all
EOF
out=$("$dedup" "$tmp/consumer-noname" "$memory_dir" 2>&1)
rc=$?
report "consumer file with no name: -> exit 0, no crash" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 6. Default-args form (no args) must not crash outside a git repo /
#    without CLAUDE_PLUGIN_ROOT set -- degrades to "ok" rather than erroring.
# ===========================================================================
out=$(cd "$tmp" && env -u CLAUDE_PLUGIN_ROOT "$dedup" 2>&1)
rc=$?
report "no-args invocation outside a configured repo -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-plugin-memory-dedup: ok"
    exit 0
fi
echo "check-plugin-memory-dedup: $fail check(s) FAILED" >&2
exit 1
