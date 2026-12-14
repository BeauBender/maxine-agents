#!/bin/bash
# tests/check-prune-card-branches.sh -- selftest for plugins/maxine-agents/scripts/prune-card-branches.sh and
# its call from ship-finish.sh: once a card's PR has merged, the card's other remote branches are deleted
# when the merge holds their work, and nothing else is.
#
# Hermetic: every scene is a bare fake remote plus a clone under the scratch dir, never a real origin. A
# stub gh (tests/lib/fake-gh-rest.sh) serves pulls/<pr> and the open-PR list from a REST array. Its
# wrapper can move a branch on the fake remote while the open-PR list is read, which the script does
# after it has read the remote's branches: that is the "moved between plan and delete" row.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fake-gh-rest.sh"

if ! command -v jq >/dev/null 2>&1; then
    echo "ok - check-prune-card-branches: skipped (no system jq to back the stub gh)"
    exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-prune-card-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"' EXIT

prune="$repo_root/plugins/maxine-agents/scripts/prune-card-branches.sh"
lane="$repo_root/plugins/maxine-agents/scripts/swarm-lane.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
yes_if() { if "$@" >/dev/null 2>&1; then echo 0; else echo 1; fi; }
no_if() { if "$@" >/dev/null 2>&1; then echo 1; else echo 0; fi; }

# --- stub gh: the REST double, behind a wrapper that can move a branch during the open-PR read ---
make_fake_gh_rest "${tmp:?}/gh-real"
mkdir -p "${tmp:?}/bin"
printf '%s\n' '#!/bin/bash' \
    'case "$*" in *"pulls?state=open"*)' \
    '    [ -z "${PRUNE_TEST_MOVE_GITDIR:-}" ] || git --git-dir="$PRUNE_TEST_MOVE_GITDIR" update-ref "refs/heads/$PRUNE_TEST_MOVE_REF" "$PRUNE_TEST_MOVE_SHA" ;;' \
    'esac' \
    'exec "$FAKE_GH_REAL_DIR/gh" "$@"' > "${tmp:?}/bin/gh"
chmod +x "${tmp:?}/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_GH_REAL_DIR="$tmp/gh-real" FAKE_GH_LOG="$tmp/gh-calls.log" MAXINE_AGENTS_PR_REPO=o/r
: > "${tmp:?}/gh-calls.log"

# mkscene <name> -- a bare remote $tmp/<name>.git and a clone $tmp/<name> with one base commit on main,
# configured for the LOOP card prefix.
mkscene() {
    local s="$tmp/$1"
    [ ! -e "$s" ] || { echo "mkscene: $1 reused" >&2; exit 1; }
    git init -q --bare "${s:?}.git"
    git clone -q "${s:?}.git" "${s:?}" 2>/dev/null || { echo "mkscene: clone of $1 failed" >&2; exit 1; }
    (
        cd "${s:?}" || exit 1
        printf 'base\n' > f
        git add f && git commit -q -m base && git push -q origin HEAD:main
        mkdir -p .claude
        printf '%s\n' '{"cardPrefixes": ["LOOP"]}' > .claude/maxine-agents.json
    )
}
# commit_on <scene> <branch> <start> <subject> <file> -- one commit on a new or existing local branch
commit_on() {
    (
        cd "$tmp/$1" || exit 1
        if git rev-parse -q --verify "refs/heads/$2" >/dev/null; then git checkout -q "$2"; else git checkout -q -b "$2" "$3"; fi
        printf '%s\n' "$4" >> "$5"
        git add "$5" && git commit -q -m "$4"
        git checkout -q main
    )
}
sha_of() { git -C "$tmp/$1" rev-parse "$2"; }
remote_has() { git --git-dir="$tmp/$1.git" rev-parse -q --verify "refs/heads/$2" >/dev/null; }
remote_sha() { git --git-dir="$tmp/$1.git" rev-parse -q --verify "refs/heads/$2"; }
# pulls_json <file> <merged-number> <merged-head-ref> <merged-head-sha> [<open-number> <open-head-ref> [<open-base-ref>]]
pulls_json() {
    {
        mk_rest_pr "$2" "LOOP386: change" "$3" main loopbot closed x merged | jq -c --arg h "$4" '.head.sha = $h'
        [ -z "${5:-}" ] || mk_rest_pr "$5" "LOOP386: follow-up" "$6" "${7:-main}" loopbot open
    } | jq -s . > "$1"
}

# ===== scene s1: the squash case, plus every keep row =====================================
mkscene s1
commit_on s1 worktree-agent-aaa main "LOOP386: red test" a
commit_on s1 worktree-agent-aaa main "LOOP386: fix" a
commit_on s1 worktree-agent-bbb worktree-agent-aaa "rework: address review" b
T1=$(git -C "$tmp/s1" rev-parse 'worktree-agent-bbb^{tree}')
H1=$(git -C "$tmp/s1" commit-tree "$T1" -p main -m "LOOP386: squash")
git -C "$tmp/s1" branch sq-LOOP386 "$H1"
# not a candidate although its tree is the merged tree: no card id, not a worktree-agent-* branch
git -C "$tmp/s1" branch topic-same-tree "$(git -C "$tmp/s1" commit-tree "$T1" -p main -m "unrelated")"
# the merged tree too, but the id in the name runs on into a digit or follows a letter: another card's branch
git -C "$tmp/s1" branch loop3860-x "$(git -C "$tmp/s1" commit-tree "$T1" -p main -m "LOOP3860: other")"
git -C "$tmp/s1" branch xloop386-y "$(git -C "$tmp/s1" commit-tree "$T1" -p main -m "xLOOP386: other")"
commit_on s1 worktree-agent-ccc main "LOOP999: another card" c
commit_on s1 loop386-old main "LOOP386: abandoned approach" d
commit_on s1 loop386-followup main "LOOP386: follow-up" e
git -C "$tmp/s1" branch claim/LOOP386 main
git -C "$tmp/s1" branch devloop/loop386-x main
# both ancestors of the head: the base of an open stacked PR, and a branch the config protects
git -C "$tmp/s1" branch loop386-stack main
git -C "$tmp/s1" branch loop386-release main
printf '%s\n' '{"cardPrefixes": ["LOOP"], "guards": {"protectedBranches": ["main", "loop386-release"]}}' > "$tmp/s1/.claude/maxine-agents.json"
git -C "$tmp/s1" push -q origin worktree-agent-aaa worktree-agent-bbb worktree-agent-ccc sq-LOOP386 topic-same-tree \
    loop3860-x xloop386-y loop386-old loop386-followup claim/LOOP386 devloop/loop386-x loop386-stack loop386-release
# the lane journal records the rework spawn's branch; the first lane stays checked out in a live worktree
(cd "$tmp/s1" && "$lane" set LOOP386 branch=worktree-agent-bbb >/dev/null)
git -C "$tmp/s1" worktree add -q "${tmp:?}/s1-wt" worktree-agent-aaa
pulls_json "$tmp/pulls-s1.json" 50 sq-LOOP386 "$H1" 51 loop386-followup loop386-stack
export FAKE_GH_PULLS="$tmp/pulls-s1.json"
before=$(git --git-dir="$tmp/s1.git" for-each-ref --format='%(objectname) %(refname)')

# Every row below holds one conjunct that a missing script, or a missing ship-finish call, fails.
remote_refs() { git --git-dir="$tmp/$1.git" for-each-ref --format='%(objectname) %(refname)'; }
printed() { grep -q "^$1" "$2"; }

(cd "$tmp/s1" && "$prune" LOOP386 50) > "$tmp/s1-dry.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$before" = "$(remote_refs s1)" ] || r=1
printed 'delete sq-LOOP386 (dry-run)' "$tmp/s1-dry.out" || r=1
git -C "$tmp/s1" rev-parse -q --verify refs/heads/worktree-agent-bbb >/dev/null || r=1
report "dry-run: lists the planned deletions and deletes nothing, remote or local" "$r"

(cd "$tmp/s1" && "$prune" FIX386 50 --apply) > "$tmp/s1-fix.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$before" = "$(remote_refs s1)" ] || r=1
printed 'prune-card-branches: FIX is not one of' "$tmp/s1-fix.out" || r=1
report "a card id outside cardPrefixes plans nothing and says why" "$r"

(cd "$tmp/s1" && "$prune" LOOP386 50 --apply) > "$tmp/s1.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
for b in worktree-agent-aaa worktree-agent-bbb sq-LOOP386; do
    ! remote_has s1 "$b" || r=1
    printed "delete $b" "$tmp/s1.out" || r=1
done
report "squash: the lane, the rework branch and sq-<card> are deleted on the remote and listed" "$r"
r=0; printed 'delete worktree-agent-bbb +local' "$tmp/s1.out" || r=1
! git -C "$tmp/s1" rev-parse -q --verify refs/heads/worktree-agent-bbb >/dev/null || r=1
report "squash: a local copy at the deleted sha is deleted too" "$r"
r=0; printed 'delete worktree-agent-aaa (local kept' "$tmp/s1.out" || r=1
git -C "$tmp/s1" rev-parse -q --verify refs/heads/worktree-agent-aaa >/dev/null || r=1
report "squash: a branch checked out in a live worktree loses its remote copy and keeps its local one" "$r"
r=0; remote_has s1 loop386-old || r=1; printed 'keep unproven loop386-old' "$tmp/s1.out" || r=1
report "keep: a candidate by name with another tree, not an ancestor of the head, is kept unproven" "$r"
r=0
for b in loop386-followup claim/LOOP386 devloop/loop386-x; do remote_has s1 "$b" || r=1; done
printed 'keep open-pr loop386-followup' "$tmp/s1.out" || r=1
printed 'keep protected claim/LOOP386' "$tmp/s1.out" || r=1
printed 'keep protected devloop/loop386-x' "$tmp/s1.out" || r=1
report "keep: an open PR's head, claim/<card> and devloop/* survive although they match by name" "$r"
r=0
for b in loop386-stack loop386-release; do remote_has s1 "$b" || r=1; done
printed 'keep open-pr loop386-stack' "$tmp/s1.out" || r=1
printed 'keep protected loop386-release' "$tmp/s1.out" || r=1
report "keep: an open PR's base and a guards.protectedBranches entry survive although the head holds them" "$r"
r=0
for b in main topic-same-tree worktree-agent-ccc; do remote_has s1 "$b" || r=1; done
! grep -qE 'topic-same-tree|worktree-agent-ccc' "$tmp/s1.out" || r=1
printed 'delete sq-LOOP386' "$tmp/s1.out" || r=1
report "keep: a branch that is no candidate is neither listed nor deleted" "$r"
r=0
for b in loop3860-x xloop386-y; do [ "$(remote_sha s1 "$b")" = "$(sha_of s1 "$b")" ] || r=1; done
! grep -qE 'loop3860-x|xloop386-y' "$tmp/s1.out" || r=1
printed 'delete sq-LOOP386' "$tmp/s1.out" || r=1
report "name boundary: loop3860-x and xloop386-y hold the merged tree but are no candidates: untouched and never printed" "$r"

# ===== scene s2: the default branch named by the journal, and a branch moved between plan and delete =====
mkscene s2
H2=$(git -C "$tmp/s2" commit-tree "$(git -C "$tmp/s2" rev-parse 'main^{tree}')" -p main -m "LOOP386: squash")
git -C "$tmp/s2" branch sq-LOOP386 "$H2"
MOVED=$(git -C "$tmp/s2" commit-tree "$(git -C "$tmp/s2" rev-parse 'main^{tree}')" -p "$H2" -m "LOOP386: late push")
git -C "$tmp/s2" push -q origin sq-LOOP386 "$MOVED:refs/heads/park"
(cd "$tmp/s2" && "$lane" set LOOP386 branch=main >/dev/null)
pulls_json "$tmp/pulls-s2.json" 60 sq-LOOP386 "$H2"
main2=$(remote_sha s2 main)
(cd "$tmp/s2" && FAKE_GH_PULLS="$tmp/pulls-s2.json" PRUNE_TEST_MOVE_GITDIR="$tmp/s2.git" PRUNE_TEST_MOVE_REF=sq-LOOP386 \
    PRUNE_TEST_MOVE_SHA="$MOVED" "$prune" LOOP386 60 --apply) > "$tmp/s2.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; printed 'skip moved sq-LOOP386' "$tmp/s2.out" || r=1
[ "$(remote_sha s2 sq-LOOP386)" = "$MOVED" ] || r=1
report "moved: a branch moved between plan and delete is skipped and its remote copy is unchanged" "$r"
r=0; [ "$(remote_sha s2 main)" = "$main2" ] || r=1; printed 'keep default-branch main' "$tmp/s2.out" || r=1
report "default branch: kept although the journal names it and it is an ancestor of the head" "$r"

# ===== scene s3: a remote that refuses deletes ===============================================
mkscene s3
git --git-dir="$tmp/s3.git" config receive.denyDeletes true
H3=$(git -C "$tmp/s3" commit-tree "$(git -C "$tmp/s3" rev-parse 'main^{tree}')" -p main -m "LOOP386: squash")
git -C "$tmp/s3" branch sq-LOOP386 "$H3"
git -C "$tmp/s3" push -q origin sq-LOOP386
pulls_json "$tmp/pulls-s3.json" 70 sq-LOOP386 "$H3"
(cd "$tmp/s3" && FAKE_GH_PULLS="$tmp/pulls-s3.json" "$prune" LOOP386 70 --apply) > "$tmp/s3.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; printed 'skip refused sq-LOOP386' "$tmp/s3.out" || r=1
remote_has s3 sq-LOOP386 || r=1
report "refused: exits 0 with the refusal line, the branch still on the remote" "$r"

# A merge queue that finds main moved rebases the queued branch onto it and force-pushes the rebased head under the
# same name, so the merged head H shares no ancestry and no tree with the lane's earlier tips.
# deleted_line <file> <branch> -- the output names the branch as a whole word after "delete "
deleted_line() { grep -qE "^delete $2( |\$)" "$1"; }
# squash_main <scene> <head> -- the PR at <head> merged as one commit on main, on the fake remote too
squash_main() {
    git -C "$tmp/$1" checkout -q main
    git -C "$tmp/$1" reset -q --hard "$(git -C "$tmp/$1" commit-tree "$(git -C "$tmp/$1" rev-parse "$2^{tree}")" -p main -m "LOOP386: squash")"
    git -C "$tmp/$1" push -q origin main
}

# run_prune <scene> <pr> [VAR=value ...] -- an --apply run in the scene's clone, its output in $tmp/<scene>.out
run_prune() {
    local s="$1" n="$2"
    shift 2
    (cd "$tmp/$s" && env FAKE_GH_PULLS="$tmp/pulls-$s.json" "$@" "$prune" LOOP386 "$n" --apply) > "$tmp/$s.out" 2>&1
}

# ===== scene s9: a branch that differs from the merged head only in indentation ================
mkscene s9
(
    cd "$tmp/s9" || exit 1
    git checkout -q -b sq-LOOP386 main && printf 'if x:\n    y()\nz()\n' > a.py && git add a.py && git commit -q -m "LOOP386: squash"
    git checkout -q -b loop386-rework main && printf 'if x:\n    y()\n    z()\n' > a.py && git add a.py && git commit -q -m "LOOP386: z only when x"
    git checkout -q main && git push -q origin sq-LOOP386 loop386-rework
)
pulls_json "$tmp/pulls-s9.json" 95 sq-LOOP386 "$(sha_of s9 sq-LOOP386)"
run_prune s9 95; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s9 loop386-rework || r=1; printed 'keep unproven loop386-rework' "$tmp/s9.out" || r=1
git -C "$tmp/s9" rev-parse -q --verify refs/heads/loop386-rework >/dev/null || r=1
report "whitespace: a branch that differs from the merged head only in indentation is kept unproven, remote and local" "$r"

# rebase_scene <scene> <pr> -- lane A (two commits), rework B = A plus a commit that rewrites a line A added; main moves,
# B is rebased onto it and force-pushed as H, and H merges. A conflicts with H; only the pre-rebase B merges into H
# unchanged. Sets Q to the pre-rebase B and rb_setup to 0 when the scene holds those facts.
rebase_scene() {
    local s="$1"
    mkscene "$s"
    (
        cd "$tmp/$s" || exit 1
        git checkout -q -b worktree-agent-ra main
        printf 'LOOP386: red test\n' > a && git add a && git commit -q -m "LOOP386: red test"
        printf 'LOOP386: red test\nLOOP386: fix\n' > a && git commit -q -am "LOOP386: fix"
        git checkout -q -b worktree-agent-rb
        printf 'LOOP386: red test\nLOOP386: fix, reworked\n' > a && git commit -q -am "LOOP386: address review"
        git push -q origin worktree-agent-ra worktree-agent-rb
        git checkout -q main
        printf 'moved\n' > m && git add m && git commit -q -m "unrelated: main moves" && git push -q origin main
    )
    Q=$(sha_of "$s" worktree-agent-rb)
    git -C "$tmp/$s" rebase -q main worktree-agent-rb >/dev/null 2>&1
    git -C "$tmp/$s" push -q --force-with-lease=worktree-agent-rb origin worktree-agent-rb
    rb_h=$(sha_of "$s" worktree-agent-rb)
    rb_setup=0
    git -C "$tmp/$s" merge-base --is-ancestor "$(sha_of "$s" worktree-agent-ra)" "$rb_h" && rb_setup=1
    git -C "$tmp/$s" merge-tree --write-tree "$rb_h" worktree-agent-ra >/dev/null 2>&1 && rb_setup=1
    [ "$(git -C "$tmp/$s" merge-tree --write-tree "$rb_h" "$Q" 2>/dev/null)" = "$(git -C "$tmp/$s" rev-parse "$rb_h^{tree}")" ] || rb_setup=1
    squash_main "$s" "$rb_h"
    pulls_json "$tmp/pulls-$s.json" "$2" worktree-agent-rb "$rb_h"
}

# ===== scene s5: the journal holds the queued tip the merge queue rebased ==========================
rebase_scene s5 80
(cd "$tmp/s5" && "$lane" set LOOP386 branch=worktree-agent-rb "queued_tip=$Q" >/dev/null)
run_prune s5 80; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$rb_setup" -eq 0 ] || r=1
for b in worktree-agent-ra worktree-agent-rb; do
    ! remote_has s5 "$b" || r=1
    deleted_line "$tmp/s5.out" "$b" || r=1
done
[ "$(grep -c . "$tmp/s5.out")" -eq 2 ] || r=1
report "rebase: the journal's queued tip proves the first round's lane, which is deleted with the merged head" "$r"

# ===== scene s7: the same rebase with no queued tip in the journal ================================
rebase_scene s7 85
(cd "$tmp/s7" && "$lane" set LOOP386 branch=worktree-agent-rb >/dev/null)
run_prune s7 85; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$rb_setup" -eq 0 ] || r=1
remote_has s7 worktree-agent-ra || r=1; printed 'keep unproven worktree-agent-ra' "$tmp/s7.out" || r=1
deleted_line "$tmp/s7.out" worktree-agent-rb || r=1
report "rebase: with no queued tip, the first round's lane, which conflicts with the head, is kept unproven" "$r"

# ===== scene s8: the pre-rebase tip is still on the remote as a candidate =========================
rebase_scene s8 88
git -C "$tmp/s8" push -q origin "$Q:refs/heads/loop386-pre-rebase"
run_prune s8 88; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$rb_setup" -eq 0 ] || r=1
for b in worktree-agent-ra loop386-pre-rebase worktree-agent-rb; do
    ! remote_has s8 "$b" || r=1
    deleted_line "$tmp/s8.out" "$b" || r=1
done
report "rebase: a candidate that merges into the head unchanged is deleted, and so is the lane it descends from" "$r"

# ===== scene s6: a rebase whose conflict resolution changed a line of the replayed commits ===============
mkscene s6
commit_on s6 worktree-agent-ca main "LOOP386: clean part" a
commit_on s6 worktree-agent-cb worktree-agent-ca "LOOP386: conflicting part" f
git -C "$tmp/s6" push -q origin worktree-agent-ca worktree-agent-cb
commit_on s6 main main "unrelated: main edits the same file" f
git -C "$tmp/s6" push -q origin main
git -C "$tmp/s6" branch worktree-agent-cq worktree-agent-cb
setup6=0
(
    cd "$tmp/s6" || exit 1
    git rebase -q main worktree-agent-cq >/dev/null 2>&1 && exit 1
    printf 'base\nresolved\n' > f
    git add f && GIT_EDITOR=true git rebase --continue >/dev/null 2>&1
) || setup6=1
H6=$(sha_of s6 worktree-agent-cq)
git -C "$tmp/s6" push -q origin worktree-agent-cq
squash_main s6 "$H6"
pulls_json "$tmp/pulls-s6.json" 90 worktree-agent-cq "$H6"
(cd "$tmp/s6" && FAKE_GH_PULLS="$tmp/pulls-s6.json" "$prune" LOOP386 90 --apply) > "$tmp/s6.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$setup6" -eq 0 ] || r=1
remote_has s6 worktree-agent-cb || r=1; printed 'keep unproven worktree-agent-cb' "$tmp/s6.out" || r=1
# the first part's replay writes only part of T, and the one tip it is an ancestor of does not prove
remote_has s6 worktree-agent-ca || r=1; printed 'keep unproven worktree-agent-ca' "$tmp/s6.out" || r=1
! remote_has s6 worktree-agent-cq || r=1; deleted_line "$tmp/s6.out" worktree-agent-cq || r=1
report "conflict: a tip with a commit the resolution changed is kept unproven, and so is its ancestor that holds part of the work" "$r"

# ===== scene s10: merge commits that resolved a conflict with main, one as the head did and one otherwise =====
# Main moves again after the merges and the head is built on that, so neither merge commit has the head's tree or is its
# ancestor: only the replay decides.
mkscene s10
setup10=0
(
    cd "$tmp/s10" || exit 1
    git checkout -q -b lane main && printf 'base\nlane\n' > f && git commit -q -am "LOOP386: lane edit"
    git checkout -q main && printf 'base\nmain\n' > f && git commit -q -am "unrelated: main edits f" && git push -q origin main
    for v in x y; do
        git checkout -q -b "loop386-merge-$v" lane
        git merge -q main >/dev/null 2>&1 && exit 1
        if [ "$v" = x ]; then printf 'base\nlane and main, resolved otherwise\n' > f; else printf 'base\nlane and main\n' > f; fi
        printf 'more\n' > g
        git add f g && git commit -q --no-edit || exit 1
    done
    git checkout -q main && printf 'moved\n' > h && git add h && git commit -q -m "unrelated: main moves" && git push -q origin main
    git checkout -q -b sq-LOOP386 main && printf 'base\nlane and main\n' > f && printf 'more\n' > g && git add f g \
        && git commit -q -m "LOOP386: squash"
    git checkout -q main && git push -q origin sq-LOOP386 loop386-merge-x loop386-merge-y
) || setup10=1
pulls_json "$tmp/pulls-s10.json" 97 sq-LOOP386 "$(sha_of s10 sq-LOOP386)"
run_prune s10 97; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$setup10" -eq 0 ] || r=1
remote_has s10 loop386-merge-x || r=1; printed 'keep unproven loop386-merge-x' "$tmp/s10.out" || r=1
report "merge commit: a conflict resolution that differs from the head's is kept unproven" "$r"
r=0; [ "$setup10" -eq 0 ] || r=1
! remote_has s10 loop386-merge-y || r=1; deleted_line "$tmp/s10.out" loop386-merge-y || r=1
report "merge commit: one whose resolution the head holds byte for byte is deleted" "$r"

# ===== scene s11: a PR read that fails, under --apply, deletes nothing ===========================
mkscene s11
commit_on s11 worktree-agent-fc main "LOOP386: fix" a
git -C "$tmp/s11" branch sq-LOOP386 "$(git -C "$tmp/s11" commit-tree "$(git -C "$tmp/s11" rev-parse 'worktree-agent-fc^{tree}')" \
    -p worktree-agent-fc -m "LOOP386: squash")"
git -C "$tmp/s11" push -q origin worktree-agent-fc sq-LOOP386
pulls_json "$tmp/pulls-s11.json" 99 sq-LOOP386 "$(sha_of s11 sq-LOOP386)"
before11=$(remote_refs s11)
cp -R "$tmp/s11.git" "${tmp:?}/s11-snap.git"
# each run starts from the same remote, so a row that fails open cannot fail the rows after it
reset11() { rm -rf "${tmp:?}/s11.git" && cp -R "$tmp/s11-snap.git" "$tmp/s11.git"; }
for knob in FAKE_GH_FAILPAGE=1 FAKE_GH_TRUNCATE=1 FAKE_GH_BADHEADER=1 FAKE_GH_VIEWEMPTY=1 FAKE_GH_FAILVIEW=1; do
    reset11
    run_prune s11 99 "$knob"; rc=$?
    case "$knob" in
        *VIEW*) want='PR #99 is not confirmed merged -- nothing deleted' ;;
        *) want='cannot read the open pull requests -- nothing deleted' ;;
    esac
    r=0; [ "$rc" -eq 0 ] || r=1; [ "$before11" = "$(remote_refs s11)" ] || r=1
    grep -qxF "prune-card-branches: $want" "$tmp/s11.out" || r=1
    report "fail closed: $knob under --apply prints the nothing-deleted line and leaves the remote refs unchanged" "$r"
done
reset11
run_prune s11 99; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
for b in worktree-agent-fc sq-LOOP386; do ! remote_has s11 "$b" || r=1; deleted_line "$tmp/s11.out" "$b" || r=1; done
report "fail closed: the same scene with a healthy gh deletes both, so the rows above prove the guard" "$r"

# ===== a config file that does not parse deletes nothing; with no config file the defaults apply ==========
reset11
printf '%s\n' '{"branchPrune": {"afterMerge": false},}' > "$tmp/s11/.claude/maxine-agents.json"
run_prune s11 99; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$before11" = "$(remote_refs s11)" ] || r=1
grep -qxF 'prune-card-branches: .claude/maxine-agents.json does not parse -- nothing deleted' "$tmp/s11.out" || r=1
report "malformed config: a trailing comma prints the nothing-deleted line and leaves the remote refs unchanged" "$r"
# the whole object set to false: without jq both readers would answer afterMerge from the defaults
printf '%s\n' '{"cardPrefixes": ["LOOP"], "branchPrune": false}' > "$tmp/s11/.claude/maxine-agents.json"
r=0
for v in 0 1; do
    reset11
    run_prune s11 99 "_MAXINE_AGENTS_HAS_JQ=$v"; rc=$?
    [ "$rc" -eq 0 ] || r=1; [ "$before11" = "$(remote_refs s11)" ] || r=1
    grep -qxF 'prune-card-branches: branchPrune in .claude/maxine-agents.json is not an object -- nothing deleted' "$tmp/s11.out" || r=1
done
report "branchPrune false: a branchPrune that is no object prints the nothing-deleted line, with jq and without, remote unchanged" "$r"
mkscene s16
rm -rf "${tmp:?}/s16/.claude"
commit_on s16 worktree-agent-nc main "FIX386: fix" a
git -C "$tmp/s16" branch sq-FIX386 "$(git -C "$tmp/s16" commit-tree "$(git -C "$tmp/s16" rev-parse 'worktree-agent-nc^{tree}')" \
    -p worktree-agent-nc -m "FIX386: squash")"
git -C "$tmp/s16" push -q origin worktree-agent-nc sq-FIX386
pulls_json "$tmp/pulls-s16.json" 116 sq-FIX386 "$(sha_of s16 sq-FIX386)"
(cd "$tmp/s16" && FAKE_GH_PULLS="$tmp/pulls-s16.json" "$prune" FIX386 116 --apply) > "$tmp/s16.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
for b in worktree-agent-nc sq-FIX386; do ! remote_has s16 "$b" || r=1; deleted_line "$tmp/s16.out" "$b" || r=1; done
report "no config file: the defaults apply and the card's branches are deleted" "$r"

# ===== fork point: a branch cut from main after the merge proves nothing through H's tree or a replay =====
mkscene s12
commit_on s12 worktree-agent-ra main "LOOP386: fix" a
commit_on s12 worktree-agent-ra main "LOOP386: more" b
git -C "$tmp/s12" push -q origin worktree-agent-ra
squash_main s12 worktree-agent-ra
(cd "$tmp/s12" && git checkout -q -b revert-12-loop386 main && git rm -q b && git commit -q -m "Revert part of LOOP386" \
    && git checkout -q main && git push -q origin revert-12-loop386)
pulls_json "$tmp/pulls-s12.json" 112 worktree-agent-ra "$(sha_of s12 worktree-agent-ra)"
run_prune s12 112; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s12 revert-12-loop386 || r=1; printed 'keep unproven revert-12-loop386' "$tmp/s12.out" || r=1
! remote_has s12 worktree-agent-ra || r=1; deleted_line "$tmp/s12.out" worktree-agent-ra || r=1
report "fork point: a branch cut from the merged main that backs out part of the card is kept unproven" "$r"

mkscene s13
commit_on s13 sq-LOOP386 main "LOOP386: squash" a
git -C "$tmp/s13" push -q origin sq-LOOP386
squash_main s13 sq-LOOP386
(cd "$tmp/s13" && git checkout -q -b revert-50-sq-LOOP386 main && git revert --no-edit HEAD >/dev/null 2>&1 \
    && git checkout -q main && git push -q origin revert-50-sq-LOOP386)
pulls_json "$tmp/pulls-s13.json" 50 sq-LOOP386 "$(sha_of s13 sq-LOOP386)"
run_prune s13 50; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s13 revert-50-sq-LOOP386 || r=1; printed 'keep unproven revert-50-sq-LOOP386' "$tmp/s13.out" || r=1
! remote_has s13 sq-LOOP386 || r=1; deleted_line "$tmp/s13.out" sq-LOOP386 || r=1
report "fork point: a full revert of the squash, cut from the merged main, is kept unproven" "$r"

# another card's commit lands after the head forked; the branch drops that card's file, so its tree is T
mkscene s14
commit_on s14 sq-LOOP386 main "LOOP386: squash" a
git -C "$tmp/s14" push -q origin sq-LOOP386
commit_on s14 main main "LOOP999: another card" x
(cd "$tmp/s14" && git merge -q --squash sq-LOOP386 >/dev/null 2>&1 && git commit -q -m "LOOP386: squash (#60)" \
    && git push -q origin main && git checkout -q -b loop386-drop-x && git rm -q x && git commit -q -m "LOOP386: drop x" \
    && git checkout -q main && git push -q origin loop386-drop-x)
pulls_json "$tmp/pulls-s14.json" 60 sq-LOOP386 "$(sha_of s14 sq-LOOP386)"
p14=0
[ "$(git -C "$tmp/s14" rev-parse 'loop386-drop-x^{tree}')" = "$(git -C "$tmp/s14" rev-parse 'sq-LOOP386^{tree}')" ] || p14=1
run_prune s14 60; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p14" -eq 0 ] || r=1
remote_has s14 loop386-drop-x || r=1; printed 'keep unproven loop386-drop-x' "$tmp/s14.out" || r=1
report "fork point: a branch with the merged tree that drops another card's file from main is kept unproven" "$r"

# the head forked at base; main gains x and z, then the squash; a branch cut from that main redoes the card and drops x.
# Its tree is not T, but replayed onto the head's base from its own fork point it writes T
mkscene s15
commit_on s15 sq-LOOP386 main "LOOP386: squash" w
git -C "$tmp/s15" push -q origin sq-LOOP386
commit_on s15 main main "LOOP998: one card" x
commit_on s15 main main "LOOP999: another card" z
(cd "$tmp/s15" && git checkout -q -b loop386-redo main && git checkout -q sq-LOOP386 -- w && git rm -q x \
    && git commit -q -m "LOOP386: redo on a newer main" && git checkout -q main \
    && git merge -q --squash sq-LOOP386 >/dev/null 2>&1 && git commit -q -m "LOOP386: squash (#61)" \
    && git push -q origin main loop386-redo)
pulls_json "$tmp/pulls-s15.json" 61 sq-LOOP386 "$(sha_of s15 sq-LOOP386)"
p15=0
T15=$(git -C "$tmp/s15" rev-parse 'sq-LOOP386^{tree}')
[ "$(git -C "$tmp/s15" merge-tree --write-tree --merge-base=main~1 main~3 loop386-redo 2>/dev/null)" = "$T15" ] || p15=1
run_prune s15 61; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p15" -eq 0 ] || r=1
remote_has s15 loop386-redo || r=1; printed 'keep unproven loop386-redo' "$tmp/s15.out" || r=1
report "fork point: a branch from a newer main whose replay writes T but drops another card's file is kept unproven" "$r"

# ===== merge drivers: only a driver that cannot drop the candidate's change takes part in the replay ==========
# drv_scene <scene> <mode> -- the lane loop386-cut deletes entry B of CHANGELOG.md and edits code; main then rewords
# entry B (another card); the head is main plus the lane's code edit, squash-landed. The plain text driver conflicts on
# entry B; a driver that keeps main's side swallows the deletion and writes exactly T. <mode> says where that driver
# comes from: union (committed), union-wt (only the checked-out tree), info ($GIT_DIR/info/attributes), committed
# (.gitattributes on main), text (a configured driver named text, which merge.default=text would pick).
drv_scene() {
    local s="$1" m="$2"
    mkscene "$s"
    (
        cd "$tmp/$s" || exit 1
        printf -- '- entry A\n- entry B\n- entry C\n' > CHANGELOG.md
        printf 'code 0\n' > code.txt
        git add CHANGELOG.md code.txt
        case "$m" in
            union) printf '/CHANGELOG.md merge=union\n' > .gitattributes && git add .gitattributes ;;
            committed) printf '/CHANGELOG.md merge=keepours\n' > .gitattributes && git add .gitattributes ;;
        esac
        git commit -q -m "setup" && git push -q origin main
        case "$m" in
            info|committed) git config merge.keepours.driver true ;;
            text) git config merge.text.driver true ;;
        esac
        [ "$m" != info ] || printf 'CHANGELOG.md merge=keepours\n' > .git/info/attributes
        git checkout -q -b loop386-cut main
        printf -- '- entry A\n- entry C\n' > CHANGELOG.md && printf 'code 1\n' > code.txt && git commit -q -am "LOOP386: drop entry B"
        git checkout -q main
        printf -- '- entry A\n- entry B, reworded\n- entry C\n' > CHANGELOG.md && git commit -q -am "LOOP999: reword entry B"
        git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am "LOOP386: squash"
        git checkout -q main && git push -q origin main loop386-cut sq-LOOP386
        [ "$m" != union-wt ] || printf '/CHANGELOG.md merge=union\n' > .gitattributes
    )
    squash_main "$s" sq-LOOP386
    pulls_json "$tmp/pulls-$s.json" 120 sq-LOOP386 "$(sha_of "$s" sq-LOOP386)"
}
for m in union union-wt info committed text; do
    s="sd-$m"
    drv_scene "$s" "$m"
    # the premise: under that driver the lane's replay writes T
    pd=0
    [ "$(git -C "$tmp/$s" -c merge.default=text merge-tree --write-tree --merge-base=main~2 main~1 loop386-cut 2>/dev/null)" \
        = "$(git -C "$tmp/$s" rev-parse 'sq-LOOP386^{tree}')" ] || pd=1
    run_prune "$s" 120; rc=$?
    r=0; [ "$rc" -eq 0 ] || r=1; [ "$pd" -eq 0 ] || r=1
    remote_has "$s" loop386-cut || r=1; printed 'keep unproven loop386-cut' "$tmp/$s.out" || r=1
    ! remote_has "$s" sq-LOOP386 || r=1; deleted_line "$tmp/$s.out" sq-LOOP386 || r=1
    report "merge driver ($m): a deletion the driver would swallow is kept unproven" "$r"
done

# ===== the common case: union CHANGELOG entries on a moved main, a rework round, the queue's rebase ==========
# common_scene <scene> <rework-on-remote> -- CHANGELOG.md merge=union committed; lane A adds an entry at the top of
# [Unreleased] and a code line; rework B rewords both; main moves by another card's entry at the same place. sq-<card> is
# one squash commit of B, rebased with plain git rebase onto the moved main and squash-landed. With <rework-on-remote> 1
# the remote also holds B and the pre-rebase copy, and the journal's queued_tip is B; with 0 it holds A and the head only.
common_scene() {
    local s="$1"
    mkscene "$s"
    cs_setup=0
    (
        cd "$tmp/$s" || exit 1
        printf '/CHANGELOG.md merge=union\n' > .gitattributes
        printf '# Changelog\n\n## [Unreleased]\n\n- older entry\n' > CHANGELOG.md
        printf 'code 0\n' > code.txt
        git add .gitattributes CHANGELOG.md code.txt && git commit -q -m "setup" && git push -q origin main
        git checkout -q -b worktree-agent-ca main
        printf '# Changelog\n\n## [Unreleased]\n\n- LOOP386: first entry\n- older entry\n' > CHANGELOG.md
        printf 'code 0\nlane a\n' > code.txt && git commit -q -am "LOOP386: lane A"
        git checkout -q -b worktree-agent-cb
        printf '# Changelog\n\n## [Unreleased]\n\n- LOOP386: reworded entry\n- older entry\n' > CHANGELOG.md
        printf 'code 0\nlane b\n' > code.txt && git commit -q -am "LOOP386: rework"
        git checkout -q main
        printf '# Changelog\n\n## [Unreleased]\n\n- LOOP999: other card\n- older entry\n' > CHANGELOG.md
        printf 'other\n' > other.txt && git add other.txt && git commit -q -am "LOOP999: other card" && git push -q origin main
        git branch sq-LOOP386 "$(git commit-tree 'worktree-agent-cb^{tree}' -p main~1 -m "LOOP386: squash")"
        git branch loop386-pre-rebase sq-LOOP386
        git rebase -q main sq-LOOP386 >/dev/null 2>&1 || exit 1
        git checkout -q main
        if [ "$2" -eq 1 ]; then
            git push -q origin worktree-agent-ca worktree-agent-cb loop386-pre-rebase sq-LOOP386
        else
            git push -q origin worktree-agent-ca sq-LOOP386
        fi
    ) || cs_setup=1
    if [ "$2" -eq 1 ]; then
        (cd "$tmp/$s" && "$lane" set LOOP386 branch=worktree-agent-cb "queued_tip=$(sha_of "$s" worktree-agent-cb)" >/dev/null)
    else
        (cd "$tmp/$s" && "$lane" set LOOP386 branch=sq-LOOP386 >/dev/null)
    fi
    # the rework's tree is not the head's: only the replay can prove it
    [ "$(git -C "$tmp/$s" rev-parse 'worktree-agent-cb^{tree}')" != "$(git -C "$tmp/$s" rev-parse 'sq-LOOP386^{tree}')" ] || cs_setup=1
    squash_main "$s" sq-LOOP386
    pulls_json "$tmp/pulls-$s.json" 130 sq-LOOP386 "$(sha_of "$s" sq-LOOP386)"
}
common_scene sc1 1
run_prune sc1 130; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$cs_setup" -eq 0 ] || r=1
for b in worktree-agent-ca worktree-agent-cb loop386-pre-rebase sq-LOOP386; do
    ! remote_has sc1 "$b" || r=1
    deleted_line "$tmp/sc1.out" "$b" || r=1
done
report "common case: the rework lane and the pre-rebase copy replay to T, the first round goes as their ancestor" "$r"
common_scene sc2 0
run_prune sc2 130; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$cs_setup" -eq 0 ] || r=1
remote_has sc2 worktree-agent-ca || r=1; printed 'keep unproven worktree-agent-ca' "$tmp/sc2.out" || r=1
! remote_has sc2 sq-LOOP386 || r=1; deleted_line "$tmp/sc2.out" sq-LOOP386 || r=1
report "common case: with no queued tip and no rework branch, the first round, whose entry the rework changed, is kept" "$r"

# ===== renames: the replay follows none, so a rename into a union path cannot carry a deletion past drivers_ok =====
mkscene s17
(cd "$tmp/s17" || exit 1
 printf '/CHANGELOG.md merge=union\n' > .gitattributes
 printf -- '- entry A\n- entry B\n- entry C\n- entry D\n- entry E\n- entry F\n' > notes.md; printf 'code 0\n' > code.txt
 git add -A && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-cut main
 printf -- '- entry A\n- entry C\n- entry D\n- entry E\n- entry F\n' > notes.md; printf 'code 1\n' > code.txt
 git commit -q -am 'LOOP386: drop entry B'
 git checkout -q main && git mv notes.md CHANGELOG.md
 printf -- '- entry A\n- entry B, reworded\n- entry C\n- entry D\n- entry E\n- entry F\n' > CHANGELOG.md
 git commit -q -am 'LOOP999: notes become the changelog'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-cut sq-LOOP386)
squash_main s17 sq-LOOP386
pulls_json "$tmp/pulls-s17.json" 117 sq-LOOP386 "$(sha_of s17 sq-LOOP386)"
run_prune s17 117; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s17 loop386-cut || r=1; printed 'keep unproven loop386-cut' "$tmp/s17.out" || r=1
report "rename: a deletion that main's rename carries into a union path is kept unproven" "$r"

# the tip-side mirror: the lane renames a.txt into the union glob and drops the entry main reworded in a.txt
mkscene s18
(cd "$tmp/s18" || exit 1
 printf '*.md merge=union\n' > .gitattributes
 printf -- '- entry A\n- entry B\n- entry C\n- entry D\n- entry E\n- entry F\n' > a.txt; printf 'code 0\n' > code.txt
 git add .gitattributes a.txt code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-move main && git mv a.txt a.md
 printf -- '- entry A\n- entry C\n- entry D\n- entry E\n- entry F\n' > a.md; printf 'code 1\n' > code.txt
 git add a.md code.txt && git commit -q -m 'LOOP386: a.txt becomes a.md without entry B'
 git checkout -q main
 printf -- '- entry A\n- entry B, reworded\n- entry C\n- entry D\n- entry E\n- entry F\n' > a.txt
 git commit -q -am 'LOOP999: reword entry B'
 git checkout -q -b sq-LOOP386 main && git mv a.txt a.md && printf 'code 1\n' > code.txt
 git add a.md code.txt && git commit -q -m 'LOOP386: lane head'
 git checkout -q main && git push -q origin main loop386-move sq-LOOP386)
squash_main s18 sq-LOOP386
pulls_json "$tmp/pulls-s18.json" 118 sq-LOOP386 "$(sha_of s18 sq-LOOP386)"
# the premise: a replay that follows the rename merges a.md under union and writes T
p18=0
[ "$(git -C "$tmp/s18" -c merge.default=text merge-tree --write-tree --merge-base=main~2 main~1 loop386-move 2>/dev/null)" \
    = "$(git -C "$tmp/s18" rev-parse 'sq-LOOP386^{tree}')" ] || p18=1
run_prune s18 118; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p18" -eq 0 ] || r=1
remote_has s18 loop386-move || r=1; printed 'keep unproven loop386-move' "$tmp/s18.out" || r=1
! remote_has s18 sq-LOOP386 || r=1; deleted_line "$tmp/s18.out" sq-LOOP386 || r=1
report "rename: a lane that renames a file into a union glob and drops a line main edited is kept unproven" "$r"

# both sides make the same rename into the union glob: main keeps entry B reworded, the lane drops it. With renames off
# a.md is an add/add merge from an empty base, where union keeps main's line
mkscene s18b
(cd "$tmp/s18b" || exit 1
 printf '*.md merge=union\n' > .gitattributes
 printf -- '- entry A\n- entry B\n- entry C\n- entry D\n- entry E\n- entry F\n' > a.txt; printf 'code 0\n' > code.txt
 git add .gitattributes a.txt code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-move main && git mv a.txt a.md
 printf -- '- entry A\n- entry C\n- entry D\n- entry E\n- entry F\n' > a.md; printf 'code 1\n' > code.txt
 git add a.md code.txt && git commit -q -m 'LOOP386: a.txt becomes a.md without entry B'
 git checkout -q main && git mv a.txt a.md
 printf -- '- entry A\n- entry B, reworded\n- entry C\n- entry D\n- entry E\n- entry F\n' > a.md
 git add a.md && git commit -q -m 'LOOP999: a.txt becomes a.md, entry B reworded'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: lane head'
 git checkout -q main && git push -q origin main loop386-move sq-LOOP386)
squash_main s18b sq-LOOP386
pulls_json "$tmp/pulls-s18b.json" 128 sq-LOOP386 "$(sha_of s18b sq-LOOP386)"
p18b=0
[ "$(git -C "$tmp/s18b" -c merge.default=text -c merge.renames=false merge-tree --write-tree --merge-base=main~2 main~1 \
    loop386-move 2>/dev/null)" = "$(git -C "$tmp/s18b" rev-parse 'sq-LOOP386^{tree}')" ] || p18b=1
run_prune s18b 128; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p18b" -eq 0 ] || r=1
remote_has s18b loop386-move || r=1; printed 'keep unproven loop386-move' "$tmp/s18b.out" || r=1
! remote_has s18b sq-LOOP386 || r=1; deleted_line "$tmp/s18b.out" sq-LOOP386 || r=1
report "rename: the same rename on both sides, the lane dropping a line main kept, is kept unproven" "$r"

# ===== diff.relative: a user setting and a cwd in a subdirectory must not hide a root-level union path ==========
mkscene s19
(cd "$tmp/s19" || exit 1
 mkdir -p sub
 printf '/CHANGELOG.md merge=union\n' > .gitattributes
 printf -- '- entry A\n- entry B\n- entry C\n' > CHANGELOG.md; printf 'code 0\n' > sub/code.txt
 git add .gitattributes CHANGELOG.md sub/code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-wip main
 printf -- '- entry A\n- entry C\n' > CHANGELOG.md; printf 'code 1\n' > sub/code.txt
 git commit -q -am 'LOOP386: drop entry B'
 git checkout -q main
 printf -- '- entry A\n- entry B, reworded\n- entry C\n' > CHANGELOG.md && git commit -q -am 'LOOP999: reword entry B'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > sub/code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-wip sq-LOOP386
 git config diff.relative true)
squash_main s19 sq-LOOP386
pulls_json "$tmp/pulls-s19.json" 119 sq-LOOP386 "$(sha_of s19 sq-LOOP386)"
(cd "$tmp/s19/sub" && env FAKE_GH_PULLS="$tmp/pulls-s19.json" "$prune" LOOP386 119 --apply) > "$tmp/s19.out" 2>&1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s19 loop386-wip || r=1; printed 'keep unproven loop386-wip' "$tmp/s19.out" || r=1
! remote_has s19 sq-LOOP386 || r=1; deleted_line "$tmp/s19.out" sq-LOOP386 || r=1
report "diff.relative: run from a subdirectory, a union deletion at the root is kept unproven" "$r"

# ===== two fork bases: loop386-tidy merged the unmerged z then dropped z.txt; main merged z with a merge commit =====
mkscene s20
(cd "$tmp/s20" || exit 1
 d() { GIT_COMMITTER_DATE="2026-12-01T0$1:00:00 +0000"; GIT_AUTHOR_DATE="$GIT_COMMITTER_DATE"; export GIT_COMMITTER_DATE GIT_AUTHOR_DATE; }
 d 1; git checkout -q -b z main && printf 'z\n' > z.txt && git add z.txt && git commit -q -m 'LOOP700: add z'
 d 2; git checkout -q main && printf 'o\n' > other.txt && git add other.txt && git commit -q -m 'LOOP800: other'
 p1=$(git rev-parse HEAD)
 d 3; git checkout -q -b sq-LOOP386 main && printf 'card\n' > code.txt && git add code.txt && git commit -q -m 'LOOP386: change'
 d 4; git checkout -q -b loop386-tidy "$p1" && git merge -q --no-ff -m 'LOOP386: take z' z \
     && printf 'card\n' > code.txt && git add code.txt && git commit -q -m 'LOOP386: change' \
     && git rm -q z.txt && git commit -q -m 'LOOP386: drop z after all'
 d 5; git checkout -q main && git merge -q --no-ff -m 'Merge z' z && git merge -q --squash sq-LOOP386 >/dev/null 2>&1 \
     && git commit -q -m 'LOOP386: change (#140)' && git push -q origin main sq-LOOP386 loop386-tidy z)
pulls_json "$tmp/pulls-s20.json" 140 sq-LOOP386 "$(sha_of s20 sq-LOOP386)"
# the premise: two fork points, the tip holds the merged tree, and main still holds z.txt
p20=0
[ "$(git -C "$tmp/s20" merge-base --all loop386-tidy main | grep -c .)" -eq 2 ] || p20=1
[ "$(git -C "$tmp/s20" rev-parse 'loop386-tidy^{tree}')" = "$(git -C "$tmp/s20" rev-parse 'sq-LOOP386^{tree}')" ] || p20=1
git -C "$tmp/s20" cat-file -e main:z.txt 2>/dev/null || p20=1
run_prune s20 140; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p20" -eq 0 ] || r=1
remote_has s20 loop386-tidy || r=1; printed 'keep unproven loop386-tidy' "$tmp/s20.out" || r=1
! remote_has s20 sq-LOOP386 || r=1; deleted_line "$tmp/s20.out" sq-LOOP386 || r=1
report "fork point: a branch with a second fork point outside the head (main merged z, the tip dropped it) is kept unproven" "$r"

# ===== overlap: a path both sides changed passes only as identical, or as an insert into a union file all three hold =====
# replay_premise <scene> <branch> -- the renames-off text replay of <branch> onto main~1 from main~2 writes the head's tree
replay_premise() {
    [ "$(git -C "$tmp/$1" -c merge.default=text -c merge.renames=false merge-tree --write-tree --merge-base=main~2 main~1 \
        "$2" 2>/dev/null)" = "$(git -C "$tmp/$1" rev-parse 'sq-LOOP386^{tree}')" ] \
        && [ "$(git -C "$tmp/$1" rev-parse "$2^{tree}")" != "$(git -C "$tmp/$1" rev-parse 'sq-LOOP386^{tree}')" ]
}
mkscene s21
(cd "$tmp/s21" || exit 1
 printf 'line 1\nline 2\nline 3\n' > p.txt; printf 'code 0\n' > code.txt
 git add p.txt code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-rm main && git rm -q p.txt && printf 'code 1\n' > code.txt && git add code.txt
 git commit -q -m 'LOOP386: drop p.txt'
 git checkout -q main && git mv p.txt q.txt && git commit -q -m 'LOOP999: p becomes q'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-rm sq-LOOP386)
squash_main s21 sq-LOOP386
pulls_json "$tmp/pulls-s21.json" 121 sq-LOOP386 "$(sha_of s21 sq-LOOP386)"
p21=0; replay_premise s21 loop386-rm || p21=1
run_prune s21 121; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p21" -eq 0 ] || r=1
remote_has s21 loop386-rm || r=1; printed 'keep unproven loop386-rm' "$tmp/s21.out" || r=1
! remote_has s21 sq-LOOP386 || r=1; deleted_line "$tmp/s21.out" sq-LOOP386 || r=1
report "rename: a file the lane deleted that main renamed is kept unproven" "$r"

mkscene s22
(cd "$tmp/s22" || exit 1
 printf 'line 1\nline 2\nline 3\n' > p.txt; printf 'code 0\n' > code.txt
 git add p.txt code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-rm main && git rm -q p.txt && printf 'code 1\n' > code.txt && git add code.txt
 git commit -q -m 'LOOP386: drop p.txt'
 git checkout -q main && git rm -q p.txt && printf 'other\n' > other.txt && git add other.txt
 git commit -q -m 'LOOP999: drop p.txt too, add other'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-rm sq-LOOP386)
squash_main s22 sq-LOOP386
pulls_json "$tmp/pulls-s22.json" 122 sq-LOOP386 "$(sha_of s22 sq-LOOP386)"
p22=0; replay_premise s22 loop386-rm || p22=1
run_prune s22 122; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p22" -eq 0 ] || r=1
remote_has s22 loop386-rm || r=1; printed 'keep unproven loop386-rm' "$tmp/s22.out" || r=1
! remote_has s22 sq-LOOP386 || r=1; deleted_line "$tmp/s22.out" sq-LOOP386 || r=1
report "overlap: both sides deleted the same file, no rename, which is an overlap and no identical change, is kept unproven" "$r"

mkscene s23
(cd "$tmp/s23" || exit 1
 printf 'shared 0\n' > shared.txt; printf 'code 0\n' > code.txt
 git add shared.txt code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-same main && printf 'shared 1\n' > shared.txt && printf 'code 1\n' > code.txt
 git commit -q -am 'LOOP386: shared and code'
 git checkout -q main && printf 'shared 1\n' > shared.txt && printf 'other\n' > other.txt && git add shared.txt other.txt
 git commit -q -m 'LOOP999: the same shared edit, and other'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-same sq-LOOP386)
squash_main s23 sq-LOOP386
pulls_json "$tmp/pulls-s23.json" 123 sq-LOOP386 "$(sha_of s23 sq-LOOP386)"
p23=0; replay_premise s23 loop386-same || p23=1
run_prune s23 123; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p23" -eq 0 ] || r=1
for b in loop386-same sq-LOOP386; do ! remote_has s23 "$b" || r=1; deleted_line "$tmp/s23.out" "$b" || r=1; done
report "overlap: the identical edit on both sides to a non-union file, the rest taken whole, is deleted" "$r"

mkscene s24
(cd "$tmp/s24" || exit 1
 printf '1\n2\n3\n4\n5\n6\n7\n8\n' > code.txt
 git add code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-hunk main && printf '1 lane\n2\n3\n4\n5\n6\n7\n8\n' > code.txt && git commit -q -am 'LOOP386: line 1'
 git checkout -q main && printf '1\n2\n3\n4\n5\n6\n7\n8 main\n' > code.txt && git commit -q -am 'LOOP999: line 8'
 git checkout -q -b sq-LOOP386 main && printf '1 lane\n2\n3\n4\n5\n6\n7\n8 main\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-hunk sq-LOOP386)
squash_main s24 sq-LOOP386
pulls_json "$tmp/pulls-s24.json" 124 sq-LOOP386 "$(sha_of s24 sq-LOOP386)"
p24=0; replay_premise s24 loop386-hunk || p24=1
run_prune s24 124; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p24" -eq 0 ] || r=1
remote_has s24 loop386-hunk || r=1; printed 'keep unproven loop386-hunk' "$tmp/s24.out" || r=1
! remote_has s24 sq-LOOP386 || r=1; deleted_line "$tmp/s24.out" sq-LOOP386 || r=1
report "overlap: a non-union file both sides changed in different hunks, which a text merge combines cleanly, is kept unproven (the price of the rule)" "$r"

# the diff.relative pin on its own: the same union deletion as s19, run from the top level
mkscene s25
(cd "$tmp/s25" || exit 1
 printf '/CHANGELOG.md merge=union\n' > .gitattributes
 printf -- '- entry A\n- entry B\n- entry C\n' > CHANGELOG.md; printf 'code 0\n' > code.txt
 git add .gitattributes CHANGELOG.md code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-wip main
 printf -- '- entry A\n- entry C\n' > CHANGELOG.md; printf 'code 1\n' > code.txt
 git commit -q -am 'LOOP386: drop entry B'
 git checkout -q main
 printf -- '- entry A\n- entry B, reworded\n- entry C\n' > CHANGELOG.md && git commit -q -am 'LOOP999: reword entry B'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-wip sq-LOOP386
 git config diff.relative true)
squash_main s25 sq-LOOP386
pulls_json "$tmp/pulls-s25.json" 125 sq-LOOP386 "$(sha_of s25 sq-LOOP386)"
run_prune s25 125; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s25 loop386-wip || r=1; printed 'keep unproven loop386-wip' "$tmp/s25.out" || r=1
! remote_has s25 sq-LOOP386 || r=1; deleted_line "$tmp/s25.out" sq-LOOP386 || r=1
report "diff.relative: run from the top level with diff.relative=true, a union deletion at the root is kept unproven" "$r"

# ===== precompose: a name stored decomposed (NFD) reaches git as the tree's bytes under core.precomposeUnicode=true =====
nfd_txt=$(printf 'cafe\314\201.txt'); nfd_md=$(printf 'cafe\314\201.md')
mkscene s26
(cd "$tmp/s26" || exit 1
 git config core.precomposeUnicode false
 printf 'line 1\nline 2\nline 3\n' > "$nfd_txt"; printf 'code 0\n' > code.txt
 git add -- "$nfd_txt" code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-rm main && git rm -q -- "$nfd_txt" && printf 'code 1\n' > code.txt && git add code.txt
 git commit -q -m 'LOOP386: drop the module'
 git checkout -q main && git mv -- "$nfd_txt" q.txt && git commit -q -m 'LOOP999: it becomes q'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-rm sq-LOOP386)
squash_main s26 sq-LOOP386
git -C "$tmp/s26" config core.precomposeUnicode true
pulls_json "$tmp/pulls-s26.json" 126 sq-LOOP386 "$(sha_of s26 sq-LOOP386)"
p26=0; replay_premise s26 loop386-rm || p26=1
run_prune s26 126; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p26" -eq 0 ] || r=1
remote_has s26 loop386-rm || r=1; printed 'keep unproven loop386-rm' "$tmp/s26.out" || r=1
! remote_has s26 sq-LOOP386 || r=1; deleted_line "$tmp/s26.out" sq-LOOP386 || r=1
report "precompose: an NFD-named file the lane deleted that main renamed is kept unproven (trivial where git does not precompose)" "$r"

mkscene s27
(cd "$tmp/s27" || exit 1
 git config core.precomposeUnicode false
 printf '*.md merge=union\n' > .gitattributes
 printf 'line 1\nline 2\nline 3\n' > "$nfd_md"; printf 'code 0\n' > code.txt
 git add -- .gitattributes "$nfd_md" code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-u main && printf 'line 1\nline 2\n' > "$nfd_md" && printf 'code 1\n' > code.txt
 git commit -q -am 'LOOP386: drop line 3'
 git checkout -q main && printf 'line 4\n' >> "$nfd_md" && git commit -q -am 'LOOP999: add line 4'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git commit -q -am 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-u sq-LOOP386)
squash_main s27 sq-LOOP386
git -C "$tmp/s27" config core.precomposeUnicode true
pulls_json "$tmp/pulls-s27.json" 127 sq-LOOP386 "$(sha_of s27 sq-LOOP386)"
p27=0; replay_premise s27 loop386-u || p27=1
run_prune s27 127; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p27" -eq 0 ] || r=1
remote_has s27 loop386-u || r=1; printed 'keep unproven loop386-u' "$tmp/s27.out" || r=1
! remote_has s27 sq-LOOP386 || r=1; deleted_line "$tmp/s27.out" sq-LOOP386 || r=1
report "precompose: a union deletion in an NFD-named file main also changed is kept unproven (trivial where git does not precompose)" "$r"

# ===== gitlinks: a submodule entry is never a union text file, and a hidden submodule change is still listed =====
mkscene s28
(cd "$tmp/s28" || exit 1
 x=$(git rev-parse HEAD)
 printf '*.md merge=union\n' > .gitattributes; printf 'code 0\n' > code.txt
 git add .gitattributes code.txt && git update-index --add --cacheinfo "160000,$x,mod.md" && git commit -q -m setup
 a=$(git rev-parse HEAD)
 git checkout -q -b loop386-link main && git update-index --cacheinfo "160000,$a,mod.md" && printf 'code 1\n' > code.txt
 git add code.txt && git commit -q -m 'LOOP386: mod.md moves to a'
 git checkout -q main && git update-index --cacheinfo "160000,$(git rev-parse loop386-link),mod.md"
 git commit -q -m 'LOOP999: mod.md moves elsewhere'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git add code.txt && git commit -q -m 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-link sq-LOOP386)
squash_main s28 sq-LOOP386
pulls_json "$tmp/pulls-s28.json" 128 sq-LOOP386 "$(sha_of s28 sq-LOOP386)"
run_prune s28 128; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s28 loop386-link || r=1; printed 'keep unproven loop386-link' "$tmp/s28.out" || r=1
! remote_has s28 sq-LOOP386 || r=1; deleted_line "$tmp/s28.out" sq-LOOP386 || r=1
report "gitlink: both sides moving a gitlink at a path marked union is kept unproven" "$r"

# a real submodule, so merge-ort can fast-forward the gitlink: main's commit descends from the tip's
sub29="$tmp/s29-sub"
git init -q "$sub29"
for c in x a b; do git -C "$sub29" commit -q --allow-empty -m "$c"; done
mkscene s29
(cd "$tmp/s29" || exit 1
 git -c protocol.file.allow=always submodule add -q "$sub29" sub >/dev/null 2>&1 || exit 1
 printf 'code 0\n' > code.txt
 git update-index --cacheinfo "160000,$(git -C "$sub29" rev-parse HEAD~2),sub"
 git add .gitmodules code.txt && git commit -q -m setup && git push -q origin main
 git checkout -q -b loop386-sub main && git update-index --cacheinfo "160000,$(git -C "$sub29" rev-parse HEAD~1),sub"
 printf 'code 1\n' > code.txt && git add code.txt && git commit -q -m 'LOOP386: sub to a'
 git checkout -q main && git update-index --cacheinfo "160000,$(git -C "$sub29" rev-parse HEAD),sub"
 git commit -q -m 'LOOP999: sub to b'
 git checkout -q -b sq-LOOP386 main && printf 'code 1\n' > code.txt && git add code.txt && git commit -q -m 'LOOP386: squash'
 git checkout -q main && git push -q origin main loop386-sub sq-LOOP386
 git config diff.ignoreSubmodules all; git config fetch.recurseSubmodules false)
squash_main s29 sq-LOOP386
pulls_json "$tmp/pulls-s29.json" 129 sq-LOOP386 "$(sha_of s29 sq-LOOP386)"
p29=0; replay_premise s29 loop386-sub || p29=1
run_prune s29 129; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p29" -eq 0 ] || r=1
remote_has s29 loop386-sub || r=1; printed 'keep unproven loop386-sub' "$tmp/s29.out" || r=1
! remote_has s29 sq-LOOP386 || r=1; deleted_line "$tmp/s29.out" sq-LOOP386 || r=1
report "gitlink: with diff.ignoreSubmodules=all, a gitlink the tip and main both moved is kept unproven" "$r"

# ===== the merged PR's base: a PR of the card squash-merged into another of the card's branches, main untouched =====
mkscene s30
(cd "$tmp/s30" || exit 1
 git checkout -q -b loop386-a main && printf 'part a\n' > a.txt && git add a.txt && git commit -q -m 'LOOP386: part a'
 git checkout -q -b loop386-b loop386-a && printf 'part b\n' > b.txt && git add b.txt && git commit -q -m 'LOOP386: part b'
 git checkout -q loop386-a
 git reset -q --hard "$(git commit-tree "$(git rev-parse 'loop386-b^{tree}')" -p loop386-a -m 'LOOP386: part b (#130)')"
 git checkout -q main && git push -q origin loop386-a loop386-b)
mk_rest_pr 130 "LOOP386: part b" loop386-b loop386-a loopbot closed x merged \
    | jq -c --arg h "$(sha_of s30 loop386-b)" '.head.sha = $h' | jq -s . > "$tmp/pulls-s30.json"
run_prune s30 130; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
remote_has s30 loop386-a || r=1; printed 'keep merged-pr-base loop386-a' "$tmp/s30.out" || r=1
! remote_has s30 loop386-b || r=1; deleted_line "$tmp/s30.out" loop386-b || r=1
report "merged PR's base: a PR merged into another card branch keeps that base although its tree is T, and deletes the head" "$r"

# ===== a lookup must answer for the path asked: a tree entry `..` makes the pathspec x/../y read y =====
mkscene s31
(cd "$tmp/s31" || exit 1
 bA=$(printf 'A\n' | git hash-object -w --stdin); bB=$(printf 'B\n' | git hash-object -w --stdin)
 c0=$(printf 'code 0\n' | git hash-object -w --stdin); c1=$(printf 'code 1\n' | git hash-object -w --stdin)
 dd=$(printf '040000 tree %s\t..\n' "$(printf '100644 blob %s\ty\n' "$bB" | git mktree)" | git mktree) || exit 1
 mk() {
     { git ls-tree main; printf '100644 blob %s\tcode.txt\n100644 blob %s\ty\n' "$1" "$bA"
       [ -z "$2" ] || printf '040000 tree %s\tx\n' "$2"; [ -z "$3" ] || printf '100644 blob %s\tq.txt\n' "$3"; } | git mktree
 }
 Fc=$(git commit-tree "$(mk "$c0" "$dd" "")" -p main -m setup)
 Lc=$(git commit-tree "$(mk "$c1" "" "")" -p "$Fc" -m 'LOOP386: drop the module at x/../y')
 Mc=$(git commit-tree "$(mk "$c0" "" "$bB")" -p "$Fc" -m 'LOOP999: x/../y becomes q.txt')
 Sc=$(git commit-tree "$(mk "$c1" "" "$bB")" -p "$Mc" -m 'LOOP386: squash')
 git reset -q --hard "$Mc" && git branch loop386-rm "$Lc" && git branch sq-LOOP386 "$Sc"
 git push -q origin main loop386-rm sq-LOOP386)
squash_main s31 sq-LOOP386
pulls_json "$tmp/pulls-s31.json" 131 sq-LOOP386 "$(sha_of s31 sq-LOOP386)"
p31=0; replay_premise s31 loop386-rm || p31=1
git -C "$tmp/s31" diff --name-only --no-renames main~2 loop386-rm 2>/dev/null | grep -qxF 'x/../y' || p31=1
run_prune s31 131; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; [ "$p31" -eq 0 ] || r=1
remote_has s31 loop386-rm || r=1; printed 'keep unproven loop386-rm' "$tmp/s31.out" || r=1
! remote_has s31 sq-LOOP386 || r=1; deleted_line "$tmp/s31.out" sq-LOOP386 || r=1
report "dot-dot: a lane that deleted x/../y, which main renamed, is kept unproven although ls-tree answers for y" "$r"

# ===== scene s4: ship-finish calls it with --apply unless branchPrune.afterMerge is false ========
sdir="$tmp/sf/scripts"
mkdir -p "${sdir:?}" "${tmp:?}/sf/lib"
cp "$repo_root/plugins/maxine-agents/scripts/ship-finish.sh" "$repo_root/plugins/maxine-agents/scripts/verify-merged.sh" "$sdir/"
cp "$repo_root/plugins/maxine-agents/lib/bounded.sh" "$repo_root/plugins/maxine-agents/lib/origin-slug.sh" \
    "$repo_root/plugins/maxine-agents/lib/gh-pr-rest.sh" "$repo_root/plugins/maxine-agents/lib/config.sh" \
    "$repo_root/plugins/maxine-agents/lib/devloop-json.awk" "$tmp/sf/lib/"
for s in kanban claim-card; do
    printf '%s\n' '#!/bin/bash' "echo \"$s:\$*\" >> \"\${SF_LOG:?}\"" > "$sdir/$s.sh"
done
printf '%s\n' '#!/bin/bash' 'echo "prune:$*" >> "${SF_LOG:?}"' 'exit "${SF_PRUNE_RC:-0}"' > "$sdir/prune-card-branches.sh"
chmod +x "$sdir"/*.sh
mk_rest_pr 7 "LOOP386: lane" sq-LOOP386 main loopbot closed x merged | jq -s . > "$tmp/pulls-sf.json"
mkscene s4
sf() { (cd "$tmp/s4" && FAKE_GH_PULLS="$tmp/pulls-sf.json" SF_LOG="$tmp/sf-$1.log" SF_PRUNE_RC="$2" "$sdir/ship-finish.sh" 7 LOOP386) > "$tmp/sf-$1.out" 2>&1; }

sf default 0; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; grep -qx 'prune:LOOP386 7 --apply' "$tmp/sf-default.log" || r=1
awk '/^kanban:move/ { k = NR } /^prune:/ { p = NR } END { exit !(k && p && k < p) }' "$tmp/sf-default.log" || r=1
report "ship-finish: calls it with --apply once the card moved" "$r"

sf failing 1; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; grep -q '^prune:' "$tmp/sf-failing.log" || r=1; grep -q 'warning' "$tmp/sf-failing.out" || r=1
report "ship-finish: a failing prune prints a warning and never fails it" "$r"

printf '%s\n' '{"cardPrefixes": ["LOOP"], "branchPrune": {"afterMerge": false}}' > "$tmp/s4/.claude/maxine-agents.json"
sf off 0; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; ! grep -q '^prune:.*--apply' "$tmp/sf-off.log" || r=1
grep -q '^prune:.*--apply' "$tmp/sf-default.log" || r=1
report "ship-finish: branchPrune.afterMerge false turns the --apply call off" "$r"

printf '%s\n' '{"branchPrune": {"afterMerge": false},}' > "$tmp/s4/.claude/maxine-agents.json"
sf malformed 0; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; ! grep -q '^prune:' "$tmp/sf-malformed.log" || r=1
grep -q 'warning -- .claude/maxine-agents.json does not parse' "$tmp/sf-malformed.out" || r=1
report "ship-finish: a config file that does not parse skips the prune with a warning" "$r"

rm -f "$tmp/s4/.claude/maxine-agents.json"
sf nofile 0; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; grep -qx 'prune:LOOP386 7 --apply' "$tmp/sf-nofile.log" || r=1
report "ship-finish: with no config file the default runs the prune with --apply" "$r"

printf '%s\n' '{"cardPrefixes": ["LOOP"], "branchPrune": false}' > "$tmp/s4/.claude/maxine-agents.json"
r=0
for v in 0 1; do
    (export _MAXINE_AGENTS_HAS_JQ="$v"; sf "notobj$v" 0); rc=$?
    [ "$rc" -eq 0 ] || r=1; ! grep -q '^prune:' "$tmp/sf-notobj$v.log" || r=1
    grep -q 'warning -- branchPrune in .claude/maxine-agents.json is not an object' "$tmp/sf-notobj$v.out" || r=1
done
report "ship-finish: branchPrune set to false, no object, skips the prune with a warning, with jq and without" "$r"

printf '%s\n' '{"cardPrefixes": ["LOOP"]}' > "$tmp/s4/.claude/maxine-agents.json"
mv "$tmp/sf/lib/config.sh" "$tmp/sf/lib/config.sh.off"
sf noconfig 0; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1; ! grep -q '^prune:' "$tmp/sf-noconfig.log" || r=1
grep -q 'cannot read branchPrune.afterMerge' "$tmp/sf-noconfig.out" || r=1
report "ship-finish: a config it cannot read skips the prune with a warning" "$r"

# The scenes below are named m20 and up: mkscene clones into a fresh directory, so a name used above would reuse its clone.
# merged_head <scene> <model> <lane-branch> -- the head sha the merged PR read reports. sq: the squash commit on main, as
# every scene above has it. tip: the PR branch's own tip, the sha GitHub reports for a squash-merged PR, and merge-queue.sh
# opens the PR from the lane branch
merged_head() { if [ "$2" = tip ]; then sha_of "$1" "$3"; else sha_of "$1" main; fi; }
# lane_merged <scene> <model> <lane-branch> <pr> -- squash the lane branch onto main, write the PR read, run the prune
lane_merged() {
    local h
    squash_main "$1" "$3"
    h=$(merged_head "$1" "$2" "$3")
    pulls_json "$tmp/pulls-$1.json" "$4" "$3" "$h"
    run_prune "$1" "$4"
}

# ===== scene m20: an agent branch with mixed commit subjects is a candidate when any commit names the card =====
mkscene m20
commit_on m20 worktree-agent-mx main "LOOP386: fix" a
commit_on m20 worktree-agent-mx main "tweak the listing" a
commit_on m20 worktree-agent-my worktree-agent-mx "unrelated work" z
commit_on m20 worktree-agent-mz main "no card id here" y
git -C "$tmp/m20" push -q origin worktree-agent-mx worktree-agent-my worktree-agent-mz
lane_merged m20 sq worktree-agent-mx 200; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
! remote_has m20 worktree-agent-mx || r=1; deleted_line "$tmp/m20.out" worktree-agent-mx || r=1
report "mixed subjects: a branch with one card-named commit whose work the merge holds is deleted" "$r"
r=0; remote_has m20 worktree-agent-my || r=1; printed 'keep unproven worktree-agent-my' "$tmp/m20.out" || r=1
report "mixed subjects: a branch that also holds an unmerged change is kept" "$r"
r=0; remote_has m20 worktree-agent-mz || r=1; ! grep -q worktree-agent-mz "$tmp/m20.out" || r=1
report "mixed subjects: a branch with no commit naming the card is not a candidate" "$r"

# ===== scene m21: a lane whose branch was set twice has both branches checked =====
mkscene m21
commit_on m21 worktree-agent-j1 main "first pass" a
commit_on m21 worktree-agent-j2 worktree-agent-j1 "second pass" a
git -C "$tmp/m21" push -q origin worktree-agent-j1 worktree-agent-j2
(cd "$tmp/m21" && "$lane" set LOOP386 branch=worktree-agent-j1 >/dev/null && "$lane" set LOOP386 branch=worktree-agent-j2 >/dev/null)
lane_merged m21 sq worktree-agent-j2 210; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
! remote_has m21 worktree-agent-j2 || r=1; deleted_line "$tmp/m21.out" worktree-agent-j2 || r=1
remote_has m21 worktree-agent-j1 || r=1; printed 'keep unproven worktree-agent-j1' "$tmp/m21.out" || r=1
report "journal: the later branch is deleted; the earlier one, with a commit not naming the card, is kept as an ancestor" "$r"

# ===== scene m23: an earlier lane branch that forked independently and holds unmerged work is kept =====
mkscene m23
commit_on m23 worktree-agent-j1 main "first try" q
commit_on m23 worktree-agent-j2 main "second try" a
git -C "$tmp/m23" push -q origin worktree-agent-j1 worktree-agent-j2
(cd "$tmp/m23" && "$lane" set LOOP386 branch=worktree-agent-j1 >/dev/null && "$lane" set LOOP386 branch=worktree-agent-j2 >/dev/null)
lane_merged m23 sq worktree-agent-j2 230; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
! remote_has m23 worktree-agent-j2 || r=1; deleted_line "$tmp/m23.out" worktree-agent-j2 || r=1
remote_has m23 worktree-agent-j1 || r=1; printed 'keep unproven worktree-agent-j1' "$tmp/m23.out" || r=1
report "journal: an earlier branch that forked from main and holds unmerged work is kept" "$r"

# In the scenes below the merged tree has no x, and every weak earlier branch holds it: each runs with H the squash
# commit and again with H the PR branch's tip, where the earlier branch is an ancestor of H.

# dropx_scene <scene> <model> <pr> <journal: 0|1> -- worktree-agent-b holds "LOOP386: start" and another card's x;
# worktree-agent-a, cut from b, drops x and is merged. With 1 the journal records b, then a
dropx_scene() {
    mkscene "$1"
    commit_on "$1" worktree-agent-b main "LOOP386: start" a
    commit_on "$1" worktree-agent-b main "add x for another card" x
    git -C "$tmp/$1" branch worktree-agent-a worktree-agent-b
    (
        cd "$tmp/$1" && git checkout -q worktree-agent-a && git rm -q x && git commit -q -m "LOOP386: finish, drop x" \
            && git checkout -q main
    )
    git -C "$tmp/$1" push -q origin worktree-agent-a worktree-agent-b
    [ "$4" -eq 0 ] || (cd "$tmp/$1" && "$lane" set LOOP386 branch=worktree-agent-b >/dev/null \
        && "$lane" set LOOP386 branch=worktree-agent-a >/dev/null)
    lane_merged "$1" "$2" worktree-agent-a "$3"
}
for m in sq tip; do
    # scene m22: another card's work on an ancestor that a descendant dropped is kept
    dropx_scene "m22$m" "$m" 220 0; rc=$?
    r=0; [ "$rc" -eq 0 ] || r=1
    ! remote_has "m22$m" worktree-agent-a || r=1; deleted_line "$tmp/m22$m.out" worktree-agent-a || r=1
    remote_has "m22$m" worktree-agent-b || r=1; printed 'keep unproven worktree-agent-b' "$tmp/m22$m.out" || r=1
    report "mixed subjects ($m head): an ancestor holding another card's work that the proven descendant dropped is kept" "$r"

    # scene m24: the same with both branches in the journal
    dropx_scene "m24$m" "$m" 240 1; rc=$?
    r=0; [ "$rc" -eq 0 ] || r=1
    ! remote_has "m24$m" worktree-agent-a || r=1; deleted_line "$tmp/m24$m.out" worktree-agent-a || r=1
    remote_has "m24$m" worktree-agent-b || r=1; printed 'keep unproven worktree-agent-b' "$tmp/m24$m.out" || r=1
    report "journal ($m head): an earlier branch with another card's commit is not deleted as an ancestor of the later one" "$r"

    # scene m25: a mixed-subject branch is no anchor for another candidate's ancestry
    s="m25$m"; mkscene "$s"
    commit_on "$s" loop386-s main "add x for another card" x
    git -C "$tmp/$s" branch worktree-agent-w loop386-s
    (
        cd "$tmp/$s" && git checkout -q worktree-agent-w && echo y > y && git add y && git commit -q -m "unrelated tidy" \
            && git rm -q x && git commit -q -m "LOOP386: work, drop x" && git checkout -q main
    )
    git -C "$tmp/$s" push -q origin loop386-s worktree-agent-w
    lane_merged "$s" "$m" worktree-agent-w 250; rc=$?
    r=0; [ "$rc" -eq 0 ] || r=1
    ! remote_has "$s" worktree-agent-w || r=1; deleted_line "$tmp/$s.out" worktree-agent-w || r=1
    remote_has "$s" loop386-s || r=1; printed 'keep unproven loop386-s' "$tmp/$s.out" || r=1
    report "mixed subjects ($m head): a branch with another card's work is kept though it is an ancestor of the proven mixed branch" "$r"

    # scene e8: an own commit with a blank subject cannot show it names the card, so it is weak
    s="e8$m"; mkscene "$s"
    (cd "$tmp/$s" && git checkout -q -b loop386-s main && echo x >> x && git add x && git commit -q --allow-empty-message -m "" \
        && git checkout -q main)
    git -C "$tmp/$s" branch worktree-agent-w loop386-s
    (
        cd "$tmp/$s" && git checkout -q worktree-agent-w && echo y > y && git add y && git commit -q -m "unrelated tidy" \
            && git rm -q x && git commit -q -m "LOOP386: work, drop x" && git checkout -q main
    )
    git -C "$tmp/$s" push -q origin loop386-s worktree-agent-w
    lane_merged "$s" "$m" worktree-agent-w 290; rc=$?
    r=0; [ "$rc" -eq 0 ] || r=1
    remote_has "$s" loop386-s || r=1; printed 'keep unproven loop386-s' "$tmp/$s.out" || r=1
    report "blank subject ($m head): a branch whose only own commit has an empty subject is weak and kept" "$r"

    # scene j: a rework that adds only an empty commit leaves the earlier journal branch holding exactly the merged tree
    s="j$m"; mkscene "$s"
    commit_on "$s" worktree-agent-j1 main "first try" a
    git -C "$tmp/$s" branch worktree-agent-j2 worktree-agent-j1
    (cd "$tmp/$s" && git checkout -q worktree-agent-j2 && git commit -q --allow-empty -m "LOOP386: reword" && git checkout -q main)
    git -C "$tmp/$s" push -q origin worktree-agent-j1 worktree-agent-j2
    (cd "$tmp/$s" && "$lane" set LOOP386 branch=worktree-agent-j1 >/dev/null && "$lane" set LOOP386 branch=worktree-agent-j2 >/dev/null)
    lane_merged "$s" "$m" worktree-agent-j2 300; rc=$?
    r=0; [ "$rc" -eq 0 ] || r=1
    ! remote_has "$s" worktree-agent-j2 || r=1; deleted_line "$tmp/$s.out" worktree-agent-j2 || r=1
    ! remote_has "$s" worktree-agent-j1 || r=1; deleted_line "$tmp/$s.out" worktree-agent-j1 || r=1
    report "journal ($m head): an earlier branch whose tree is the merged tree is deleted" "$r"
done
# worktree-agent-a holds "add x for another card" through b, so it is weak too; its tip is H and its tree is T
r=0; deleted_line "$tmp/m24tip.out" worktree-agent-a || r=1; ! remote_has m24tip worktree-agent-a || r=1
h=$(jq -r '.[0].head.sha' "$tmp/pulls-m24tip.json")
[ "$(git -C "$tmp/m24tip" rev-parse "$h^{tree}")" = "$(git -C "$tmp/m24tip" rev-parse 'main^{tree}')" ] || r=1
[ "$(git -C "$tmp/m24tip" log --format=%s "main~1..$h" | grep -vc '^LOOP386')" -ge 1 ] || r=1
report "tip head: a weak branch whose tip is the merged head is deleted, its tree being the merged tree" "$r"

# ===== scene m26: the earlier journal branch holds only another card's commit; the merged branch drops it =====
mkscene m26
commit_on m26 worktree-agent-b main "add x for another card" x
git -C "$tmp/m26" branch worktree-agent-a worktree-agent-b
(
    cd "$tmp/m26" && git checkout -q worktree-agent-a && git rm -q x && printf 'w\n' > a && git add a \
        && git commit -q -m "LOOP386: work, drop x" && git checkout -q main
)
git -C "$tmp/m26" push -q origin worktree-agent-a worktree-agent-b
(cd "$tmp/m26" && "$lane" set LOOP386 branch=worktree-agent-b >/dev/null && "$lane" set LOOP386 branch=worktree-agent-a >/dev/null)
lane_merged m26 tip worktree-agent-a 260; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
! remote_has m26 worktree-agent-a || r=1; deleted_line "$tmp/m26.out" worktree-agent-a || r=1
remote_has m26 worktree-agent-b || r=1; printed 'keep unproven worktree-agent-b' "$tmp/m26.out" || r=1
report "journal (tip head): an earlier branch holding only another card's commit, an ancestor of the merged tip, is kept" "$r"

# ===== scene m27: no branches field; the rework branch grew from a lane branch with a WIP commit for another card =====
mkscene m27
commit_on m27 worktree-agent-old main "LOOP386: start" a
commit_on m27 worktree-agent-old main "WIP: other card work" x
git -C "$tmp/m27" branch worktree-agent-new worktree-agent-old
(cd "$tmp/m27" && git checkout -q worktree-agent-new && git rm -q x && git commit -q -m "LOOP386: drop stray file" && git checkout -q main)
git -C "$tmp/m27" push -q origin worktree-agent-old worktree-agent-new
(cd "$tmp/m27" && "$lane" set LOOP386 branch=worktree-agent-new >/dev/null)
lane_merged m27 tip worktree-agent-new 270; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
! remote_has m27 worktree-agent-new || r=1; deleted_line "$tmp/m27.out" worktree-agent-new || r=1
remote_has m27 worktree-agent-old || r=1; printed 'keep unproven worktree-agent-old' "$tmp/m27.out" || r=1
report "mixed subjects (tip head): an earlier agent branch whose WIP commit the merged tip dropped is kept" "$r"

# ===== scene m28: a branch named for the card with no commit of its own, at the pre-merge main, is not weak =====
mkscene m28
commit_on m28 worktree-agent-p main "LOOP386: work" a
git -C "$tmp/m28" branch loop386-idle main
git -C "$tmp/m28" push -q origin worktree-agent-p loop386-idle
lane_merged m28 tip worktree-agent-p 280; rc=$?
r=0; [ "$rc" -eq 0 ] || r=1
! remote_has m28 loop386-idle || r=1; deleted_line "$tmp/m28.out" loop386-idle || r=1
report "tip head: a card-named branch with no own commits is not weak and is deleted" "$r"

if [ "$fail" -ne 0 ]; then
    echo "check-prune-card-branches: $fail check(s) failed" >&2
    exit 1
fi
echo "check-prune-card-branches: all checks passed"
