#!/bin/bash
# tests/check-default-branch-local.sh -- selftest for devloop_default_branch_local (lib/doc-only.sh) and
# the callers that share it: one local-refs-only default-branch resolver.
#
#   - origin/main, origin/master, a named origin/HEAD, a dangling origin/HEAD and no origin all resolve;
#   - a dash-led name or one holding `$`, a backtick, `;` or `@` falls back to main;
#   - every row also asserts no ls-remote or network verb in a GIT_TRACE of the call;
#   - cadence-due.sh default-branch prints the same answer, and no script or command keeps its own copy.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$plugin_root/lib/doc-only.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-defbranch-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

# every fixture's origin is unreachable, so a network call shows in the trace of each row
unreachable="ssh://127.0.0.1:9/none.git"

# new_repo <name> -- a repo with one commit and an origin remote whose refs are written by hand
new_repo() {
    local d="${tmp:?}/$1"
    git init -q "$d" >/dev/null 2>&1 || return 1
    git -C "$d" commit -q --allow-empty -m init >/dev/null 2>&1 || return 1
    printf '%s\n' "$d"
}
add_origin_ref() { git -C "$1" update-ref "refs/remotes/origin/$2" HEAD; }

# row <label> <expected> <repo> -- also asserts the call ran no ls-remote, fetch or remote helper
row() {
    local got trace_log="${tmp:?}/git-trace.log"
    : > "$trace_log"
    got=$(GIT_TRACE="$trace_log" devloop_default_branch_local "$3")
    if [ "$got" = "$2" ]; then report "$1" 0; else report "$1: want '$2', got '$got'" 1; fi
    if grep -q -e 'ls-remote' -e 'fetch' -e 'git-remote-' "$trace_log"; then
        report "no network verb: $1" 1
    else
        report "no network verb: $1" 0
    fi
}

r=$(new_repo none); row "no origin: main" main "$r"

r=$(new_repo main); git -C "$r" remote add origin "$unreachable"; add_origin_ref "$r" main
row "origin/main only: main" main "$r"

r=$(new_repo master); git -C "$r" remote add origin "$unreachable"; add_origin_ref "$r" master
row "origin/master only: master" master "$r"

r=$(new_repo both); git -C "$r" remote add origin "$unreachable"; add_origin_ref "$r" master; add_origin_ref "$r" main
row "origin/main and origin/master: main" main "$r"

r=$(new_repo named); git -C "$r" remote add origin "$unreachable"; add_origin_ref "$r" main; add_origin_ref "$r" release/x
git -C "$r" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/release/x
row "origin/HEAD names release/x: release/x" release/x "$r"

r=$(new_repo dangle); git -C "$r" remote add origin "$unreachable"; add_origin_ref "$r" main
git -C "$r" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone
row "dangling origin/HEAD, origin/main exists: main" main "$r"

r=$(new_repo dangle-master); git -C "$r" remote add origin "$unreachable"; add_origin_ref "$r" master
git -C "$r" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone
row "dangling origin/HEAD, only origin/master: master" master "$r"

hostile_i=0
for name in '-dash' 'a$b' 'a`b' 'a;b' 'a@b' '@x'; do
    hostile_i=$((hostile_i + 1))
    r=$(new_repo "hostile$hostile_i"); git -C "$r" remote add origin "$unreachable"
    add_origin_ref "$r" main
    if git -C "$r" update-ref "refs/remotes/origin/$name" HEAD 2>/dev/null \
        && git -C "$r" symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/$name" 2>/dev/null; then
        row "hostile origin/HEAD name '$name': main" main "$r"
    else
        report "hostile fixture '$name' could not be created" 1
    fi
done

# the entry point and the callers share the one function
out=$("$plugin_root/scripts/cadence-due.sh" default-branch --repo "${tmp:?}/master" 2>/dev/null)
[ "$out" = "master" ] && report "cadence-due.sh default-branch prints master" 0 \
    || report "cadence-due.sh default-branch prints master (got '$out')" 1

copies=$(grep -l 'refs/remotes/origin/HEAD' "$plugin_root"/scripts/cadence-due.sh "$plugin_root"/scripts/reflect-due.sh \
    "$plugin_root"/scripts/doc-staleness.sh "$plugin_root"/scripts/doc-regen-brief.sh "$plugin_root"/commands/arch-review.md 2>/dev/null)
[ -z "$copies" ] && report "no caller keeps an inline origin/HEAD chain" 0 \
    || report "inline origin/HEAD chain left in: $copies" 1

grep -q 'devloop_bounded' "$plugin_root/scripts/reflect-due.sh" && ! grep -q 'command -v timeout' "$plugin_root/scripts/reflect-due.sh" \
    && report "reflect-due.sh times its fetch with devloop_bounded" 0 \
    || report "reflect-due.sh times its fetch with devloop_bounded" 1

[ "$fail" -eq 0 ] || { echo "${0##*/}: $fail failure(s)" >&2; exit 1; }
echo "${0##*/}: all passed"
