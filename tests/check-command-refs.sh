#!/bin/bash
# tests/check-command-refs.sh -- LOOP7 (+ LOOP76 skills/agents scope).
# Every `${CLAUDE_PLUGIN_ROOT}/...` path referenced in a plugin COMPONENT
# doc -- plugins/*/commands/*.md, plugins/*/skills/*/SKILL.md,
# plugins/*/agents/*.md -- must resolve to a real, existing path inside
# that SAME plugin's tree. Auto-discovered by tests/run-all.sh (any
# tests/check-*.sh). Guards against a component doc citing a script that
# was never actually shipped (or got renamed/removed) in the plugin it
# lives in.
#
# LOOP76 widened the scope from commands/*.md only: the marketplace
# readiness review (MR-32) recorded that skill bodies carrying
# ${CLAUDE_PLUGIN_ROOT} refs went unchecked, and dev-loop's first skills
# reference their scanner scripts exactly that way. The plugin root is now
# found by walking up to the directory holding .claude-plugin/plugin.json
# (commands/ sits one level below it, skills/<name>/ two), so every
# component kind resolves against the right tree.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

fail=0
checked=0
doc_count=0
skill_docs=0

docs=$(find "$repo_root/plugins" -type f \
    \( -path '*/commands/*.md' -o -name 'SKILL.md' -o -path '*/agents/*.md' \) \
    2>/dev/null | LC_ALL=C sort)

# _cr_plugin_root <doc> -- nearest ancestor directory carrying
# .claude-plugin/plugin.json; empty when none is found before the repo root.
_cr_plugin_root() {
    _cr_d=$(cd "$(dirname "$1")" && pwd)
    while [ -n "$_cr_d" ] && [ "$_cr_d" != "/" ]; do
        if [ -f "$_cr_d/.claude-plugin/plugin.json" ]; then
            printf '%s\n' "$_cr_d"
            return 0
        fi
        _cr_d=$(dirname "$_cr_d")
    done
    return 1
}

for doc in $docs; do
    [ -f "$doc" ] || continue
    doc_count=$((doc_count + 1))
    case "$doc" in
        */SKILL.md) skill_docs=$((skill_docs + 1)) ;;
    esac

    plugin_root=$(_cr_plugin_root "$doc") || {
        fail=$((fail + 1))
        echo "FAIL - ${doc#$repo_root/}: no enclosing .claude-plugin/plugin.json (component outside any plugin?)" >&2
        continue
    }

    refs=$(grep -o '\${CLAUDE_PLUGIN_ROOT}/[A-Za-z0-9_./-]*' "$doc" 2>/dev/null | sort -u)
    [ -z "$refs" ] && continue

    while IFS= read -r ref; do
        [ -z "$ref" ] && continue
        checked=$((checked + 1))
        rel="${ref#\$\{CLAUDE_PLUGIN_ROOT\}/}"
        target="$plugin_root/$rel"
        # A reference may legitimately name a directory (e.g. a prose
        # mention of "${CLAUDE_PLUGIN_ROOT}/scripts/" as a whole), not just
        # a file -- accept either, reject only a genuinely missing path.
        if [ -e "$target" ]; then
            echo "ok - ${doc#$repo_root/plugins/}: $ref"
        else
            fail=$((fail + 1))
            echo "FAIL - ${doc#$repo_root/plugins/}: $ref -> $target (missing)" >&2
        fi
    done <<EOF2
$refs
EOF2
done

echo "checked $checked \${CLAUDE_PLUGIN_ROOT}/... reference(s) across $doc_count component doc(s) ($skill_docs SKILL.md)"

if [ "$doc_count" -eq 0 ]; then
    echo "check-command-refs: no plugin component docs found yet, ok"
    exit 0
fi

if [ "$fail" -eq 0 ]; then
    echo "check-command-refs: ok"
    exit 0
fi
echo "check-command-refs: $fail reference(s) FAILED" >&2
exit 1
