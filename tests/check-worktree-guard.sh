#!/bin/bash
# tests/check-worktree-guard.sh -- selftest for
# plugins/maxine-agents/hooks/require-worktree.sh + lib/jurisdiction.sh (LOOP6).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only (not `-e`).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/require-worktree.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-worktree-guard-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$hook" ] || report "require-worktree.sh is executable" 1

edit_payload() {  # edit_payload <file-path> <cwd>
    printf '{"tool_name":"Write","tool_input":{"file_path":"%s"},"cwd":"%s"}' "$1" "$2"
}
bash_payload() {  # bash_payload <command> <cwd>
    printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"
}

# ===========================================================================
# 1. On-switch: no .claude/maxine-agents.json -> exits 0, zero output, even for a
#    payload that would otherwise clearly be blocked.
# ===========================================================================
work="$tmp/work"
make_fixture_repo "$work"
out=$(edit_payload "$work/foo.swift" "$work" | (cd "$work" && "$hook") 2>&1)
rc=$?
report "on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "on-switch: no maxine-agents.json -> zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. worktree.required=false (the default) -> no-op even WITH maxine-agents.json.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
out=$(edit_payload "$work2/foo.txt" "$work2" | (cd "$work2" && "$hook") 2>&1)
rc=$?
report "worktree.required=false (default) -> exit 0 even with config present" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 3. worktree.required=true: Edit targeting a repo file from the MAIN
#    checkout is BLOCKED.
# ===========================================================================
work3="$tmp/work3"
make_fixture_repo "$work3" '{"enabled": true, "worktree": {"required": true}}'
out=$(edit_payload "$work3/foo.txt" "$work3" | (cd "$work3" && "$hook") 2>&1)
rc=$?
report "worktree.required=true: Edit from main checkout -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"BLOCKED"*) report "block message present" 0 ;;
    *) report "block message present" 1 ;;
esac

# ===========================================================================
# 4. worktree.required=true: the SAME edit from inside a registered linked
#    worktree is ALLOWED.
# ===========================================================================
wt3="$tmp/work3-wt"
make_fixture_worktree "$work3" "$wt3" "devloop-wt-guard-test"
out=$(edit_payload "$wt3/foo.txt" "$wt3" | (cd "$wt3" && "$hook") 2>&1)
rc=$?
report "worktree.required=true: Edit from a linked worktree -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 5. worktree.required=true: a Bash `git commit` from the main checkout is
#    BLOCKED; the same targeted at the worktree via `-C` is ALLOWED.
# ===========================================================================
out=$(bash_payload "git commit -m x" "$work3" | (cd "$work3" && "$hook") 2>&1)
rc=$?
report "worktree.required=true: bare 'git commit' in main checkout -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

out=$(bash_payload "git -C $wt3 commit -m x" "$work3" | (cd "$work3" && "$hook") 2>&1)
rc=$?
report "worktree.required=true: 'git -C <worktree> commit' -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# --- kanban.sh / git worktree / gh issue are exempt even from the main checkout
out=$(bash_payload "kanban.sh move FIX1 done" "$work3" | (cd "$work3" && "$hook") 2>&1)
report "kanban.sh exempt from the main-checkout block" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 6. Jurisdiction: a command whose cd-target resolves OUTSIDE this repo is
#    never blocked, even though it's a plain git-commit-shaped command run
#    from the main checkout.
# ===========================================================================
foreign="$tmp/foreign"
make_fixture_repo "$foreign"
out=$(bash_payload "cd $foreign && git commit -m x" "$work3" | (cd "$work3" && "$hook") 2>&1)
rc=$?
report "jurisdiction: cd-target outside this repo -> ALLOWED (skip enforcement)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 7. lib/jurisdiction.sh unit-level: hook_effective_target / hook_in_jurisdiction
# ===========================================================================
(
    cd "$work3" || exit 1
    export CLAUDE_PLUGIN_ROOT="$plugin_root"
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/jurisdiction.sh"
    t=$(hook_effective_target "cd $foreign && git status" "$work3")
    [ "$t" = "$foreign" ]
)
report "hook_effective_target extracts a leading cd target" "$?"

(
    cd "$work3" || exit 1
    export CLAUDE_PLUGIN_ROOT="$plugin_root"
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/jurisdiction.sh"
    hook_in_jurisdiction "$foreign"
)
rc=$?
report "hook_in_jurisdiction: a foreign repo resolves OUT of jurisdiction (rc 1)" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

(
    cd "$work3" || exit 1
    export CLAUDE_PLUGIN_ROOT="$plugin_root"
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/jurisdiction.sh"
    hook_in_jurisdiction "$work3/some/sub/dir/../../sub"
)
report "hook_in_jurisdiction: ambiguous/unresolvable target fails OPEN (rc 0)" "$?"

# --- LOOP15 E2E run-6 regression: an OUT-OF-TREE linked worktree of the ---
# same repo (mktemp location — canonical path NOT under the repo root) is
# IN jurisdiction: same git identity (common-dir), different path prefix.
# Pre-fix, the prefix-only test judged it foreign and every hook
# fail-opened — the pre-PR merge gate silently disabled itself in exactly
# the worktrees the loop tells implementers to use.
oot_wt=$(mktemp -d "${TMPDIR:-/tmp}/jur-oot-wt-XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
rmdir "$oot_wt"
git -C "$work3" worktree add -q -b jur-oot-test "$oot_wt" >/dev/null 2>&1
(
    cd "$oot_wt" || exit 1
    export CLAUDE_PLUGIN_ROOT="$plugin_root"
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/jurisdiction.sh"
    hook_in_jurisdiction "$oot_wt"
)
report "hook_in_jurisdiction: out-of-tree linked worktree of the SAME repo is IN jurisdiction (rc 0)" "$?"
git -C "$work3" worktree remove --force "$oot_wt" >/dev/null 2>&1
git -C "$work3" branch -D jur-oot-test >/dev/null 2>&1

if [ "$fail" -eq 0 ]; then
    echo "check-worktree-guard: ok"
    exit 0
fi
echo "check-worktree-guard: $fail check(s) FAILED" >&2
exit 1
