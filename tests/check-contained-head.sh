#!/bin/bash
# tests/check-contained-head.sh -- lib/doc-only.sh devloop_contained_head <base-ref> <head>: rc 0 only when
# `git merge-tree --write-tree <base> <head>` exits 0 AND prints <head>'s own tree (merging the base into the
# head changes nothing). Every other shape is rc 1: the base adds a file the head lacks, a clean merge of edits
# to different parts of one file (a different tree), a conflict (exit 1), a failing or unreadable merge-tree
# (a PATH-shimmed git), unrelated histories, an unresolvable ref. It never fetches and writes no ref.
# devloop_contained_tip prints the commit a contained head is measured from (its tree on the base tip).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$plugin_root/lib/config.sh"
# shellcheck source=/dev/null
. "$plugin_root/lib/doc-only.sh"

T=$(mktemp -d "${TMPDIR:-/tmp}/devloop-contained-head.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
T=$(cd "${T:?}" && pwd -P) || exit 1
trap 'rm -rf "${T:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
real_git=$(command -v git)

# contained <label> <want-rc> <base> <head>: run the test inside $r
contained() {
    local got
    (cd "$r" && devloop_contained_head "$3" "$4"); got=$?
    [ "$got" -eq "$2" ]; report "$1 (rc $got, want $2)" $?
}

r="$T/r"
git init -q "${r:?}"
cmt() { # cmt <path> <content> <msg>
    mkdir -p "$r/$(dirname "$1")"; printf '%s' "$2" > "$r/$1"
    git -C "$r" add -- "$1"; git -C "$r" commit -q -m "$3"
}
cmt shared.txt "$(printf 'top\n1\n2\n3\n4\n5\n6\n7\nbottom\n')" "m0"
M0=$(git -C "$r" rev-parse HEAD)

# the head: two commits of its own on M0
git -C "$r" checkout -q -b lane
cmt src/one.txt "one\n" "f1"
cmt src/two.txt "two\n" "f2"
H=$(git -C "$r" rev-parse HEAD)

# main: a squash of f1 (the same tree as M0+f1, a different commit), so main is not an ancestor of the head
git -C "$r" checkout -q -b main-squash "$M0"
cmt src/one.txt "one\n" "squash of f1"
SQ=$(git -C "$r" rev-parse HEAD)
git -C "$r" merge-base --is-ancestor "$SQ" "$H"; report "fixture: the squash is not an ancestor of the head" "$([ $? -ne 0 ] && echo 0 || echo 1)"

refs_before=$(git -C "$r" for-each-ref; git -C "$r" rev-parse HEAD)
contained "contained: main is a squash of changes the head holds" 0 "$SQ" "$H"
contained "contained: main is an ancestor of the head" 0 "$M0" "$H"
contained "contained: main is the head itself" 0 "$H" "$H"
refs_after=$(git -C "$r" for-each-ref; git -C "$r" rev-parse HEAD)
[ "$refs_before" = "$refs_after" ]; report "the test writes no ref and moves no HEAD" $?

# main adds a file the head lacks
git -C "$r" checkout -q -b main-adds "$SQ"
cmt src/new.txt "new\n" "main adds a file"
contained "not contained: main adds a file the head lacks" 1 "main-adds" "$H"

# main and the head edit different parts of one file: merge-tree exits 0 with a tree that differs
git -C "$r" checkout -q -b head-top "$H"
cmt shared.txt "$(printf 'TOP\n1\n2\n3\n4\n5\n6\n7\nbottom\n')" "head edits the top"
git -C "$r" checkout -q -b main-bottom "$SQ"
cmt shared.txt "$(printf 'top\n1\n2\n3\n4\n5\n6\n7\nBOTTOM\n')" "main edits the bottom"
(cd "$r" && git merge-tree --write-tree main-bottom head-top >/dev/null 2>&1); mt=$?
report "fixture: the edits to different parts merge cleanly (merge-tree rc $mt)" "$([ "$mt" -eq 0 ] && echo 0 || echo 1)"
contained "not contained: a clean merge that changes the tree" 1 "main-bottom" "head-top"

# a conflict: both edit the same line
git -C "$r" checkout -q -b main-top "$SQ"
cmt shared.txt "$(printf 'Top!\n1\n2\n3\n4\n5\n6\n7\nbottom\n')" "main edits the top too"
(cd "$r" && git merge-tree --write-tree main-top head-top >/dev/null 2>&1); mt=$?
report "fixture: the same-line edits conflict (merge-tree rc $mt)" "$([ "$mt" -eq 1 ] && echo 0 || echo 1)"
contained "not contained: a conflict (merge-tree exit 1)" 1 "main-top" "head-top"

# unrelated histories
git -C "$r" checkout -q --orphan lonely
git -C "$r" rm -rq --cached . >/dev/null 2>&1
cmt other.txt "x\n" "unrelated root"
git -C "$r" rev-parse --verify -q lonely >/dev/null; report "fixture: the unrelated root resolves" $?
contained "not contained: unrelated histories" 1 "lonely" "$H"

# refs that do not resolve, and missing arguments
contained "not contained: an unresolvable base" 1 "refs/remotes/nowhere/main" "$H"
contained "not contained: an unresolvable head" 1 "$SQ" "0000000000000000000000000000000000000000"
contained "not contained: no arguments" 1 "" ""

# merge-tree faults through a PATH-shimmed git: every other git call reaches the real one
stub="$T/stub"
mkdir -p "$stub"
printf '%s\n' '#!/bin/bash' \
    'printf "%s\n" "$*" >> "${STUB_LOG:?}"' \
    'mt=0; last=""; for a in "$@"; do [ "$a" = merge-tree ] && mt=1; last="$a"; done' \
    'if [ "$mt" -eq 1 ]; then' \
    '    case "${STUB_MT:-}" in' \
    '        (fail) echo "fatal: canned merge-tree failure" >&2; exit 128 ;;' \
    '        (usage) echo "usage: git merge-tree <base-tree> <branch1> <branch2>" >&2; exit 129 ;;' \
    '        (headtree-rc1) "$REAL_GIT" rev-parse "$last^{tree}"; exit 1 ;;' \
    '        (empty) exit 0 ;;' \
    '        (garbage) echo "not a tree id"; exit 0 ;;' \
    '    esac' \
    'fi' \
    'exec "$REAL_GIT" "$@"' > "$stub/git"
chmod +x "$stub/git"
export REAL_GIT="$real_git" STUB_LOG="$T/stub.log"
: > "$STUB_LOG"
shim() { # shim <label> <mode>
    local got
    (cd "$r" && STUB_MT="$2" PATH="$stub:$PATH" devloop_contained_head "$SQ" "$H"); got=$?
    [ "$got" -eq 1 ]; report "not contained: $1 (rc $got)" $?
}
shim "merge-tree fails (exit 128)" fail
shim "a git without --write-tree (usage, exit 129)" usage
shim "merge-tree prints the head's own tree but exits 1" headtree-rc1
shim "merge-tree exits 0 and prints nothing" empty
shim "merge-tree exits 0 and prints no tree id" garbage
grep -q 'merge-tree' "$STUB_LOG"; report "the shim saw the merge-tree calls" $?
grep -qE '(^| )(fetch|pull|ls-remote)( |$)' "$STUB_LOG"; report "the test never fetches" "$([ $? -ne 0 ] && echo 0 || echo 1)"
# the same shim, passing merge-tree through, still finds the contained head (the shim alone does not refuse)
(cd "$r" && STUB_MT=pass PATH="$stub:$PATH" devloop_contained_head "$SQ" "$H"); got=$?
report "the shim passing merge-tree through: contained (rc $got)" "$([ "$got" -eq 0 ] && echo 0 || echo 1)"

# devloop_contained_tip <base> <head>: a contained head is printed as a commit with its tree on the base tip (parents:
# the base, the head), so base...<it> is the head's own change only; a head that descends from the base, or that is
# not contained, is printed as given
ct=$(cd "$r" && devloop_contained_tip "$SQ" "$H")
{ [ "$(git -C "$r" rev-parse "$ct^{tree}")" = "$(git -C "$r" rev-parse "$H^{tree}")" ] && [ "$(git -C "$r" rev-parse "$ct^1")" = "$SQ" ] \
    && [ "$(git -C "$r" rev-parse "$ct^2")" = "$H" ]; }; report "contained_tip: a contained head -> its tree on the base tip" $?
[ "$(git -C "$r" diff --name-only "$SQ...$ct")" = "src/two.txt" ]; report "contained_tip: ...so base...tip is the head's own change only" $?
[ "$(cd "$r" && devloop_contained_tip "$M0" "$H")" = "$H" ]; report "contained_tip: a head that descends from the base is printed as given" $?
git -C "$r" checkout -q -b l675-past "$SQ"
cmt src/past.txt "past\n" "main moves past the head"
[ "$(cd "$r" && devloop_contained_tip "$(git -C "$r" rev-parse HEAD)" "$H")" = "$H" ]; report "contained_tip: a head that is not contained is printed as given" $?

if [ "$fail" -gt 0 ]; then
    echo "check-contained-head: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-contained-head: ok"
