#!/bin/bash
# tests/check-review-stamp-stacked.sh -- selftest for plugins/maxine-agents/scripts/review-stamp.sh
# with a stacked card (LOOP204, part of LOOP149; design docs/plans/stacked-prs.md D4):
# main <- parent <- child, the child stamped against its parent's branch.
#   1. check --base <parent> passes; check against the default branch refuses (the LOOP155
#      fork leg: the fork is the parent's tip, which descends from the default branch);
#   2. a rework amend (Importants fixed) carries with --base <parent> and refuses without;
#   3. amend --rebased --base <parent>: the parent gained a commit, the child replayed onto
#      it unchanged -> carried; replayed with a changed patch -> refused;
#   4. amend --rebased --old-base <fork> --base <parent>: the parent was rewritten (amended)
#      and the child replayed with the same patch -> carried;
#   5. the parent squash-merged into main and the child rebased onto main (what GitHub does,
#      D5): amend --rebased --old-base <fork> with no --base -> carried, and check against
#      the default branch then passes;
#   6. a non-default --base must be a real open parent (not on the default branch, not
#      containing the head), and the recorded default-branch fork (dfork) still catches a
#      rewrite of the default branch whatever --base says; the stamp's tier is the child's own;
#   7. an unresolvable --base refuses in check and in amend;
#   8. a refused amend without --base names the base the stamp records, and the tier and passes of the child's own diff; once the
#      child no longer stands on that parent, or the parent is on the default branch, it says so and names no base (LOOP709).
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
rs="$repo_root/plugins/maxine-agents/scripts/review-stamp.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-review-stamp-stacked.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

# no fixture call may leave the machine: a gh shim answers every call for the whole test, and no repository override leaks in
unset KANBAN_ISSUES_REPO MAXINE_AGENTS_PR_REPO GH_REPO
mkdir -p "$tmp/ghbin" "$tmp/ghstate"
cat > "$tmp/ghbin/gh" <<'GHSHIM'
#!/bin/bash
printf '%s\n' "$*" >> "${GH_LOG:-/dev/null}"
[ -z "${GH_HANG:-}" ] || sleep "$GH_HANG"
[ -z "${GH_FAIL:-}" ] || { echo "gh: HTTP 502" >&2; exit 1; }
case "$*" in
    *"-X PATCH"*)
        for a in "$@"; do
            case "$a" in body=@*) f="${a#body=@}" ;; repos/*/pulls/*) n="${a##*/}" ;; esac
        done
        cp "$f" "${GH_STATE:?}/body-$n"
        echo "$n" ;;
    *"repos/{owner}/{repo}"*) echo "https://github.com/o/r" ;;
    *"pulls?"*)
        while [ $# -gt 0 ]; do case "$1" in --jq) q="$2"; shift 2 ;; *) shift ;; esac; done
        [ -f "${GH_STATE:?}/pulls.json" ] || exit 1
        jq -r "$q" "$GH_STATE/pulls.json" ;;
    *"pulls/"*)
        for a in "$@"; do case "$a" in repos/*/pulls/*) n="${a##*/}" ;; esac; done
        [ -f "${GH_STATE:?}/body-$n" ] && cat "$GH_STATE/body-$n"
        printf '\n' ;;
    *) exit 1 ;;
esac
GHSHIM
chmod +x "$tmp/ghbin/gh"
PATH="$tmp/ghbin:$PATH"
export GH_LOG="$tmp/gh.log" GH_STATE="$tmp/ghstate"
: > "$GH_LOG"

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
ok_rc() { # <label> <want rc> <got rc> <output>
    if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (want rc=$2, got rc=$3: $4)" 1; fi
}
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

mkreport() { # <file> <pass> <head7> <verdict> [important-ids]
    local f="$1" pass="$2" h7="$3" v="$4" ids="${5:-}" i
    {
        echo "## review-$pass -- LOOP204 @ $h7"
        echo "Verdict: $v"
        echo "### Blockers"
        echo "### Important"
        for i in $ids; do echo "- $i wrong path -- a.c:2 -- Proof: x -- Fix: y"; done
        echo "### Notes (max 5)"
        echo "Counted: 0 notes total, 0 unproven observations dropped"
    } > "$f"
}
R="$tmp/reports"; mkdir -p "$R"
stamp_all() { # <head> <base> [important-ids for correctness]
    local h="$1" b="$2" h7
    h7=$(printf '%s' "$h" | cut -c1-7)
    if [ -n "${3:-}" ]; then mkreport "$R/c.md" correctness "$h7" ACCEPT-WITH-FINDINGS "$3"; else mkreport "$R/c.md" correctness "$h7" CLEAN; fi
    mkreport "$R/s.md" security "$h7" CLEAN
    mkreport "$R/p.md" spec "$h7" CLEAN
    "$rs" write --head "$h" --base "$b" --card LOOP204 --pass correctness="$R/c.md" --pass security="$R/s.md" --pass spec="$R/p.md" >/dev/null 2>&1
}

# a repo with an origin whose default branch is main
rem="$tmp/origin.git"; git init -q --bare "$rem"
w="$tmp/work"
make_fixture_repo "$w" '{"enabled": true}'
cd "$w" || exit 1
git commit -q -m "config"
git branch -M main
git remote add origin "$rem"
git push -q origin main 2>/dev/null
git remote set-head origin main >/dev/null 2>&1
put() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; git add "$1"; git commit -q -m "$3"; }

git checkout -q -b parent
put src/p.c "int p;" "parent"
put hooks/guard.sh "echo guard" "parent touches an H path"
P1=$(git rev-parse HEAD)
git checkout -q -b child
put src/c.c "int c;" "child"
C1=$(git rev-parse HEAD)

# next_line <plugin> <base> <tier> <passes> <head> <amend arguments...>: that amend refuses, and what it prints to run has these
next_line() {
    local want="write --head $5 --base $2 --card LOOP204" p rs1="$1/scripts/review-stamp.sh" tier="$3" need="$4"
    for p in $(printf '%s' "$need" | tr ',' ' '); do want="$want --pass $p=REPORT-$p"; done
    shift 4
    out=$("$rs1" amend --head "$@" 2>&1); [ $? -eq 2 ] || return 1
    has "$out" "is tier $tier and needs the passes $need" && printf '%s\n' "$out" | sed 's/^  .*review-stamp.sh //' | grep -qxF -- "$want"
}
mp="$tmp/mutant"; cp -R "$repo_root/plugins/maxine-agents" "$mp"
# next_row <row> <label> <sed program>: the row is green on the shipped script and red on its mutant
next_row() {
    if "$1" "$repo_root/plugins/maxine-agents"; then report "$2" 0; else report "$2 (got: $out)" 1; fi
    sed "$3" "$rs" > "$mp/scripts/review-stamp.sh"
    if cmp -s "$rs" "$mp/scripts/review-stamp.sh"; then report "the mutant of $1 changes the script" 1
    elif "$1" "$mp"; then report "$1 goes red on its mutant" 1; else report "$1 goes red on its mutant" 0; fi
}

# 1. check against the parent vs the default branch
stamp_all "$C1" "$P1" || report "write the child's stamp against its parent" 1
out=$("$rs" check --head "$C1" --base "$P1" --tier H 2>&1); rc=$?
ok_rc "check --base <parent> passes for a stacked child" 0 "$rc" "$out"
out=$("$rs" check --head "$C1" --base refs/remotes/origin/main --tier H 2>&1); rc=$?
ok_rc "check against the default branch refuses (the fork is the parent's tip)" 1 "$rc" "$out"
has "$out" "fork moved" && report "the refusal is the fork leg" 0 || report "the refusal is the fork leg (got: $out)" 1
out=$("$rs" check --head "$C1" --tier H 2>&1); rc=$?
ok_rc "check with no --base measures against the default branch, as before" 1 "$rc" "$out"
has "$out" "fork moved" && report "...refused by the fork leg" 0 || report "...refused by the fork leg (got: $out)" 1
# the tier is the child's own diff: the parent's H path does not count against it
j=$(cat "$w/.claude/.pr-checks/review-$C1.json")
has "$j" '"tier": "L"' && report "the stamp's tier is the child's own diff (L), not the parent's H path" 0 || report "stamp tier should be L (got: $j)" 1
has "$j" '"dfork": "' && report "the stamp records its default-branch fork" 0 || report "the stamp records dfork (got: $j)" 1
out=$("$rs" check --head "$C1" --base "$P1" 2>&1); rc=$?
ok_rc "an untiered check --base <parent> classifies only the child's diff" 0 "$rc" "$out"
has "$out" "tier L" && report "...as tier L" 0 || report "...as tier L (got: $out)" 1

# 2. a rework amend
stamp_all "$C1" "$P1" "I1"
put src/c.c "int c2;" "child rework"
C2=$(git rev-parse HEAD)
out=$("$rs" amend --head "$C2" --from "$C1" --accepted "correctness:I1: fixed in $(printf '%s' "$C2" | cut -c1-7)" 2>&1); rc=$?
ok_rc "a rework amend without --base refuses (default-branch fork leg)" 2 "$rc" "$out"
row_next_parent() { next_line "$1" "$P1" L correctness,spec "$C2" --from "$C1" --accepted "correctness:I1: fixed"; }
next_row row_next_parent "...and prints the base of the stamp, the tier of the child's own diff and its two passes" 's/"$fork" != "$dfork"/"$fork" != "$fork"/'
out=$("$rs" amend --head "$C2" --from "$C1" --base "$P1" --accepted "correctness:I1: fixed in $(printf '%s' "$C2" | cut -c1-7)" 2>&1); rc=$?
ok_rc "a rework amend with --base <parent> carries" 0 "$rc" "$out"
out=$("$rs" check --head "$C2" --base "$P1" --tier H 2>&1); rc=$?
ok_rc "the carried rework stamp checks against the parent" 0 "$rc" "$out"

# 3. the parent gained a commit; the child replayed onto it
git checkout -q -B child "$C1"
stamp_all "$C1" "$P1"
git checkout -q parent
put src/p2.c "int p2;" "parent more"
P2=$(git rev-parse HEAD)
git checkout -q -b child3 "$P2"
git cherry-pick "$C1" >/dev/null
C3=$(git rev-parse HEAD)
out=$("$rs" amend --rebased --from "$C1" --head "$C3" --base parent 2>&1); rc=$?
ok_rc "amend --rebased --base <parent>: an unchanged patch onto the grown parent carries" 0 "$rc" "$out"
out=$("$rs" check --head "$C3" --base parent --tier H 2>&1); rc=$?
ok_rc "the rebased stamp checks against the parent" 0 "$rc" "$out"
git checkout -q -b child3b "$P2"
put src/c.c "int c-changed;" "child changed"
C3B=$(git rev-parse HEAD)
out=$("$rs" amend --rebased --from "$C1" --head "$C3B" --base parent 2>&1); rc=$?
ok_rc "amend --rebased --base <parent>: a changed patch refuses" 2 "$rc" "$out"
next_line "$repo_root/plugins/maxine-agents" "$P2" L correctness,spec "$C3B" --rebased --from "$C1" --base parent \
    && report "...and prints the parent it was given as the base, with the tier and the passes" 0 || report "...and prints the parent it was given as the base (got: $out)" 1

# 4. the parent was rewritten; the child replayed with the same patch
git checkout -q -b parent4 "$P1"
git commit -q --amend -m "parent, reworded"
P4=$(git rev-parse HEAD)
git checkout -q -b child4 "$P4"
git cherry-pick "$C1" >/dev/null
C4=$(git rev-parse HEAD)
out=$("$rs" amend --rebased --from "$C1" --head "$C4" --base parent4 2>&1); rc=$?
ok_rc "a rewritten parent without --old-base refuses (the fork moved)" 2 "$rc" "$out"
out=$("$rs" amend --rebased --old-base "$P1" --from "$C1" --head "$C4" --base parent4 2>&1); rc=$?
ok_rc "amend --rebased --old-base <fork> --base <rewritten parent> carries the same patch" 0 "$rc" "$out"

# 5. the parent squash-merged into main; the child rebased onto main (GitHub's job, D5)
git checkout -q main
git merge -q --squash parent
git commit -q -m "parent (squash)"
git push -q origin main 2>/dev/null
git fetch -q origin
S=$(git rev-parse HEAD)
git checkout -q -b child5 "$S"
git cherry-pick "$C1" >/dev/null
C5=$(git rev-parse HEAD)
out=$("$rs" amend --rebased --old-base "$P1" --from "$C1" --head "$C5" 2>&1); rc=$?
ok_rc "after the parent's squash merge, the child's rebase onto main carries (no --base)" 0 "$rc" "$out"
out=$("$rs" check --head "$C5" --tier H 2>&1); rc=$?
ok_rc "the carried child stamp then checks against the default branch" 0 "$rc" "$out"

# the child was moved off its parent with another change: the parent the stamp records is no base for it any more
git checkout -q -b child5b "$S"
put src/c.c "int c-after-squash;" "child changed"
C5B=$(git rev-parse HEAD)
row_next_moved() {
    next_line "$1" BASE-SHA H correctness,security,spec "$C5B" --rebased --old-base "$P1" --from "$C1" && has "$out" "was reviewed against a parent"
}
next_row row_next_moved "a child moved off its parent gets no base in the line, and is told why" 's/ \&\& git merge-base --is-ancestor "$fork" "$h" 2>\/dev\/null//'

# 6. --base must be a real open parent, and dfork still catches a default-branch rewrite
out=$("$rs" check --head "$C1" --base "$C1" --tier H 2>&1); rc=$?
ok_rc "check --base <the head itself> refuses (it would make the fork leg trivial)" 1 "$rc" "$out"
has "$out" "contains the head" && report "...naming why" 0 || report "...naming why (got: $out)" 1
M0=$(git rev-parse "$P1~2")
out=$("$rs" check --head "$C1" --base "$M0" --tier H 2>&1); rc=$?
ok_rc "check --base <a commit already on the default branch> refuses" 1 "$rc" "$out"
has "$out" "already on" && report "...naming why" 0 || report "...naming why (got: $out)" 1
# correctness I1 repro: a stamp written against main, then main gains Y; a head that reverts Y
# replayed with --base <old main> must not carry
git checkout -q -b f6 "$S"
put src/a6.c "int a6;" "feat a6"
F6=$(git rev-parse HEAD)
stamp_all "$F6" refs/remotes/origin/main
git checkout -q main
put src/y.c "int y;" "main gains y"
git push -q origin main 2>/dev/null; git fetch -q origin
git checkout -q -b f6b main
git rm -q src/y.c; git commit -q -m "revert y"
git cherry-pick "$F6" >/dev/null
F6B=$(git rev-parse HEAD)
out=$("$rs" amend --rebased --from "$F6" --head "$F6B" --base "$S" 2>&1); rc=$?
ok_rc "amend --rebased --base <an old default-branch commit> refuses (it would hide a revert)" 2 "$rc" "$out"
has "$out" "already on" && report "...naming why" 0 || report "...naming why (got: $out)" 1
# correctness repro3: a planted off-main branch (the old fork plus one unrelated commit) as --base
git branch -f planted6 "$S"
git checkout -q planted6; put doc/z.md "z" "unrelated z"
git checkout -q f6b
out=$("$rs" amend --rebased --from "$F6" --head "$F6B" --base planted6 2>&1); rc=$?
ok_rc "amend --rebased --base <a planted off-main branch the head does not sit on> refuses" 2 "$rc" "$out"
has "$out" "does not sit on the tip" && report "...naming why" 0 || report "...naming why (got: $out)" 1
# security I1 repro: the default branch rewritten under a stamp with an accepted Important;
# a rework amend with --base <a branch planted at the old fork> must not carry
git checkout -q -b f7 main
put src/r7.c "int r7;" "R7 (to be purged)"
R7=$(git rev-parse HEAD)
git checkout -q main; git merge -q --ff-only f7; git push -q origin main 2>/dev/null; git fetch -q origin
git checkout -q -b f7b main
put src/b7.c "int b7;" "feat b7"
B7=$(git rev-parse HEAD)
stamp_all "$B7" refs/remotes/origin/main "I1"
put src/b7.c "int b7b;" "feat b7 rework"
B7B=$(git rev-parse HEAD)
git checkout -q main; git reset -q --hard "$R7~1"; git push -q -f origin main 2>/dev/null; git fetch -q origin
git branch -f planted7 "$R7"
out=$("$rs" amend --head "$B7B" --from "$B7" --base planted7 --accepted "correctness:I1: fixed in $(printf '%s' "$B7B" | cut -c1-7)" 2>&1); rc=$?
ok_rc "a rework amend with --base <a branch planted at the pre-rewrite fork> refuses" 2 "$rc" "$out"
has "$out" "rewritten" && report "...because the default branch was rewritten (dfork)" 0 || report "...because the default branch was rewritten (got: $out)" 1
out=$("$rs" amend --head "$C2" --from "$C1" --base no-such-ref --accepted "correctness:I1: fixed" 2>&1); rc=$?
ok_rc "a rework amend with an unresolvable --base refuses" 2 "$rc" "$out"

# 7. an unresolvable --base
out=$("$rs" check --head "$C1" --base no-such-ref --tier H 2>&1); rc=$?
ok_rc "check with an unresolvable --base refuses" 1 "$rc" "$out"
out=$("$rs" amend --rebased --from "$C1" --head "$C3" --base no-such-ref 2>&1); rc=$?
ok_rc "amend --rebased with an unresolvable --base refuses" 2 "$rc" "$out"

# 8. the parent is merged as it is, so the commit it was reviewed against is on the default branch now
git checkout -q main
git merge -q --no-edit "$P1" >/dev/null
git push -q origin main 2>/dev/null; git fetch -q origin
row_next_merged() {
    next_line "$1" BASE-SHA H correctness,security,spec "$C2" --from "$C1" && has "$out" "was reviewed against a parent"
}
next_row row_next_merged "a parent that is on the default branch by now is no base either" 's/! git merge-base --is-ancestor "$b" "$(devloop_default_base_ref)" 2>\/dev\/null/true/'

if [ "$fail" -eq 0 ]; then
    echo "check-review-stamp-stacked: ok"
    exit 0
fi
echo "check-review-stamp-stacked: $fail check(s) FAILED" >&2
exit 1
