#!/bin/bash
# tests/check-emit-plugin-memory-index.sh -- behavioral selftest for
# plugins/maxine-agents/hooks/emit-plugin-memory-index.sh, the SessionStart tier-b
# memory index (MR-30 -- this hook previously had only the generic off-switch
# smoke). Covers: the ON path prints ../memory/MEMORY.md with every
# ${CLAUDE_PLUGIN_ROOT} token expanded to the installed root (so a printed
# pointer is directly Read-able), and the off-switch prints nothing.
#
# bash-3.2-safe. Auto-discovered by tests/run-all.sh.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
hook="$repo_root/plugins/maxine-agents/hooks/emit-plugin-memory-index.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-emit-memory-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() { if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi; }

[ -x "$hook" ] && report "hook is executable" 0 || report "hook is executable" 1

fakeroot="/fake/installed/maxine-agents"

# ON: an enabled repo prints the index with tokens expanded.
on="$tmp/on"; make_fixture_repo "$on" '{"enabled": true, "cardPrefix": "X"}'
out=$( (cd "$on" && CLAUDE_PLUGIN_ROOT="$fakeroot" "$hook" </dev/null) 2>/dev/null ); rc=$?
[ "$rc" -eq 0 ] && report "ON: exits 0" 0 || report "ON: exits 0 (got $rc)" 1
[ -n "$out" ] && report "ON: prints the memory index (non-empty)" 0 || report "ON: index is empty" 1
printf '%s' "$out" | grep -qF "$fakeroot" \
    && report "ON: \${CLAUDE_PLUGIN_ROOT} expanded to the installed root" 0 \
    || report "ON: expected the token expanded to $fakeroot" 1
if printf '%s' "$out" | grep -qF '${CLAUDE_PLUGIN_ROOT}'; then
    report "ON: no literal \${CLAUDE_PLUGIN_ROOT} left unexpanded" 1
else
    report "ON: no literal \${CLAUDE_PLUGIN_ROOT} left unexpanded" 0
fi

# OFF: no maxine-agents.json -> zero output, exit 0 (the universal on-switch).
off="$tmp/off"; make_fixture_repo "$off"
out=$( (cd "$off" && CLAUDE_PLUGIN_ROOT="$fakeroot" "$hook" </dev/null) 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && report "OFF: exits 0" 0 || report "OFF: exits 0 (got $rc)" 1
[ -z "$out" ] && report "OFF: zero output when no maxine-agents.json" 0 || report "OFF: unexpected output: $out" 1

if [ "$fail" -eq 0 ]; then echo "check-emit-plugin-memory-index: ok"; exit 0; fi
echo "check-emit-plugin-memory-index: $fail check(s) FAILED" >&2; exit 1
