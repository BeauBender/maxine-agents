#!/bin/bash
# scripts/check-memory-dedup.sh -- consumer-side tier-a/tier-b collision check, run from a consumer's own
# gate flow (not a hook). Fails when a consumer's <repo>/.claude/memory/*.md `name:` collides with a lesson
# shipped in this plugin's memory/loop_*.md; delete the local copy and rely on the shipped one.
# Matching: each `name:` is normalized by stripping ONE leading tier prefix (feedback_ / project_ /
# loop_candidate_ / loop_); a literal slug match, free-form prose never collides.
# Usage: check-memory-dedup.sh [<consumer-repo-root>] [<plugin-memory-dir>]
#   defaults: the main checkout root; ${CLAUDE_PLUGIN_ROOT}/memory (else ../memory).
# Exit codes: 0 no collision (or nothing to check), 1 at least one collision.
# bash-3.2-safe.
# Selftest: tests/check-plugin-memory-dedup.sh
set -u

_cmd_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cmd_dir/../lib/config.sh"

consumer_root="${1:-}"
plugin_memory_dir="${2:-}"

if [ -z "$consumer_root" ]; then
    consumer_root=$(_devloop_repo_root) || consumer_root=""
fi
if [ -z "$consumer_root" ]; then
    echo "check-memory-dedup: could not resolve a consumer repo root" >&2
    exit 0
fi

if [ -z "$plugin_memory_dir" ]; then
    if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ]; then
        plugin_memory_dir="${CLAUDE_PLUGIN_ROOT}/memory"
    else
        plugin_memory_dir=$(cd "$_cmd_dir/.." && pwd)/memory
    fi
fi

consumer_memory_dir="$consumer_root/.claude/memory"

if [ ! -d "$consumer_memory_dir" ]; then
    echo "check-memory-dedup: ok — no $consumer_memory_dir, nothing to check"
    exit 0
fi
if [ ! -d "$plugin_memory_dir" ]; then
    echo "check-memory-dedup: notice — plugin memory dir not found ($plugin_memory_dir), skipping" >&2
    exit 0
fi

# _cmd_name <file> — print the first `name:` front-matter value, stripped
# of surrounding quotes/whitespace. Empty if the file has none.
_cmd_name() {
    sed -n 's/^name:[[:space:]]*//p' "$1" 2>/dev/null | head -n 1 | sed 's/^"//; s/"$//'
}

# _cmd_normalize <name> — strip exactly one leading known tier-prefix.
_cmd_normalize() {
    printf '%s' "$1" | sed -E 's/^(feedback_|project_|loop_candidate_|loop_)//'
}

plugin_files=$(find "$plugin_memory_dir" -maxdepth 1 -type f -name 'loop_*.md' 2>/dev/null | LC_ALL=C sort)
consumer_files=$(find "$consumer_memory_dir" -maxdepth 1 -type f -name '*.md' 2>/dev/null | LC_ALL=C sort)

fail=0
checked=0

for cfile in $consumer_files; do
    [ -f "$cfile" ] || continue
    cname=$(_cmd_name "$cfile")
    [ -z "$cname" ] && continue
    checked=$((checked + 1))
    cslug=$(_cmd_normalize "$cname")
    [ -z "$cslug" ] && continue

    for pfile in $plugin_files; do
        [ -f "$pfile" ] || continue
        pname=$(_cmd_name "$pfile")
        [ -z "$pname" ] && continue
        pslug=$(_cmd_normalize "$pname")
        [ -z "$pslug" ] && continue

        if [ "$cslug" = "$pslug" ]; then
            fail=$((fail + 1))
            echo "FAIL - $cfile (name: $cname) collides with plugin lesson $pfile (name: $pname)" >&2
            echo "       same core lesson under two tiers — remove the local copy and rely on the" >&2
            echo "       plugin's shipped tier-b lesson (SessionStart index / point-of-use), or" >&2
            echo "       rename the local name: if this is genuinely a different lesson." >&2
        fi
    done
done

plugin_count=0
[ -n "$plugin_files" ] && plugin_count=$(printf '%s\n' "$plugin_files" | grep -c .)
echo "check-memory-dedup: checked $checked consumer memory file(s) against $plugin_count plugin lesson(s)"

if [ "$fail" -eq 0 ]; then
    echo "check-memory-dedup: ok"
    exit 0
fi
echo "check-memory-dedup: $fail collision(s) FAILED" >&2
exit 1
