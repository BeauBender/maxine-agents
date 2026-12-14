#!/bin/bash
# tests/check-repos-register.sh -- selftest for plugins/maxine-agents/scripts/
# repos-register.sh (LOOP14): idempotent append of a repo root into the
# per-machine ~/.claude/maxine-agents/repos.list registry (MAXINE_AGENTS_REPOS_LIST
# override throughout -- the real registry is never touched).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e` -- `set -u` still
# catches unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
register="$repo_root/plugins/maxine-agents/scripts/repos-register.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

[ -x "$register" ] || { echo "check-repos-register: FAIL -- $register missing or not executable" >&2; exit 1; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-repos-register-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# -P (physical, symlink-resolved): macOS's $TMPDIR is itself a symlink
# (/var/folders/... -> /private/var/folders/...) -- T6 below compares a
# fixture path against _devloop_repo_root's git-resolved (already-
# canonical) output, so this must be canonical from the start too, or the
# same physical directory compares unequal in its two textual forms.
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

list="$tmp/repos.list"
repo_x="$tmp/repo-x"
repo_y="$tmp/repo-y"
mkdir -p "$repo_x" "$repo_y"

# T1 -- explicit PATH arg, fresh registry (dir + file auto-created)
out=$(MAXINE_AGENTS_REPOS_LIST="$list" "$register" "$repo_x" 2>&1); rc=$?
report "T1: exits 0" "$rc"
report "T1: registry file created" "$([ -f "$list" ] && echo 0 || echo 1)"
report "T1: repo-x appended" "$(grep -qxF "$repo_x" "$list" && echo 0 || echo 1)"
case "$out" in
    *registered*) report "T1: reports 'registered'" 0 ;;
    *) report "T1: reports 'registered' -- got: $out" 1 ;;
esac

# T2 -- idempotent re-run: no duplicate line, "already registered" notice
out2=$(MAXINE_AGENTS_REPOS_LIST="$list" "$register" "$repo_x" 2>&1); rc2=$?
report "T2: re-run exits 0" "$rc2"
count=$(grep -cxF "$repo_x" "$list")
report "T2: still exactly one line for repo-x (idempotent)" "$([ "$count" -eq 1 ] && echo 0 || echo 1)"
case "$out2" in
    *"already registered"*) report "T2: reports 'already registered'" 0 ;;
    *) report "T2: reports 'already registered' -- got: $out2" 1 ;;
esac

# T3 -- a second, different repo appends a second line (both survive)
MAXINE_AGENTS_REPOS_LIST="$list" "$register" "$repo_y" >/dev/null 2>&1
lines=$(grep -c . "$list")
report "T3: two distinct repos == two lines" "$([ "$lines" -eq 2 ] && echo 0 || echo 1)"
report "T3: repo-y present" "$(grep -qxF "$repo_y" "$list" && echo 0 || echo 1)"
report "T3: repo-x still present" "$(grep -qxF "$repo_x" "$list" && echo 0 || echo 1)"

# T4 -- a trailing-slash / relative-path variant of an already-registered
# repo normalizes to the SAME absolute path (no duplicate line).
(MAXINE_AGENTS_REPOS_LIST="$list" "$register" "$repo_x/" 2>&1) >/dev/null; rc4=$?
report "T4: trailing-slash variant exits 0" "$rc4"
count4=$(grep -cxF "$repo_x" "$list")
report "T4: trailing-slash variant normalizes -- still exactly one line" "$([ "$count4" -eq 1 ] && echo 0 || echo 1)"

# T5 -- non-directory PATH argument fails loudly
(MAXINE_AGENTS_REPOS_LIST="$list" "$register" "$tmp/does-not-exist" 2>&1) >/dev/null; rc5=$?
report "T5: a nonexistent PATH arg fails (nonzero exit)" "$([ "$rc5" -ne 0 ] && echo 0 || echo 1)"

# T6 -- LOOP19 (an upstream issue-class audit, closing the xrepo-telemetry
# "registered roots are main checkouts" claim with a fixture case, per the
# original card's ask): no explicit PATH arg, invoked from a LINKED
# WORKTREE -- must register the MAIN checkout's root (via
# _kanban_repo_root -> _devloop_repo_root's git-common-dir anchor), never
# the worktree's own root. If this ever regressed to a bare `pwd`/
# `--show-toplevel` default, xrepo-telemetry would silently read an
# unpopulated per-worktree path instead of the shared telemetry log.
wt_main="$tmp/wt-main"
make_fixture_repo "$wt_main"
wt_linked="$tmp/wt-linked"
make_fixture_worktree "$wt_main" "$wt_linked"
list6="$tmp/repos6.list"
(cd "$wt_linked" && MAXINE_AGENTS_REPOS_LIST="$list6" "$register" 2>&1) >/dev/null; rc6=$?
report "T6: no-arg register from a linked worktree exits 0" "$rc6"
report "T6: registers the MAIN checkout root, not the worktree root" "$(grep -qxF "$wt_main" "$list6" && echo 0 || echo 1)"
report "T6: does NOT register the worktree's own root" "$(grep -qxF "$wt_linked" "$list6" && echo 1 || echo 0)"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-repos-register: ok (all checks passed)"
    exit 0
fi
echo "check-repos-register: $fail check(s) FAILED" >&2
exit 1
