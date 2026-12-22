#!/bin/bash
# tests/check-branch-prune.sh -- selftest for
# plugins/maxine-agents/scripts/prune-local-branches.sh and
# plugins/maxine-agents/hooks/cleanup-merged-branches.sh (LOOP6).
# scripts/prune-merged-branches.sh (the remote half) needs a real
# authenticated `gh` against a real GitHub repo and is a manual/
# capability-gated tool -- only its executability, usage/arg-parsing and (#211,
# against a fake gh that answers REST only, LOOP210) which repository it pins and how it reads
# the pull requests are checked here, not its real network path.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
prune_local="$plugin_root/scripts/prune-local-branches.sh"
prune_remote="$plugin_root/scripts/prune-merged-branches.sh"
cleanup_hook="$plugin_root/hooks/cleanup-merged-branches.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-branch-prune-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$prune_local" ] || report "prune-local-branches.sh is executable" 1
[ -x "$prune_remote" ] || report "prune-merged-branches.sh is executable" 1
[ -x "$cleanup_hook" ] || report "cleanup-merged-branches.sh is executable" 1

# ===========================================================================
# 1. prune-local-branches.sh: an "origin" remote with a branch fully merged
#    into origin/main (ff-contained) is reported for deletion (dry-run).
# ===========================================================================
origin="$tmp/origin.git"
git init -q --bare "$origin"
work="$tmp/work"
make_fixture_repo "$work"
git -C "$work" remote add origin "$origin"
git -C "$work" push -q origin main 2>&1
git -C "$work" checkout -q -b merged-feature
echo x > "$work/x.txt"
git -C "$work" add x.txt
git -C "$work" commit -q -m "feature commit"
git -C "$work" checkout -q main
git -C "$work" merge -q merged-feature --ff-only 2>/dev/null || git -C "$work" merge -q merged-feature -m merge
git -C "$work" push -q origin main
git -C "$work" fetch -q origin

out=$(cd "$work" && "$prune_local" --no-prune-remote 2>&1)
case "$out" in
    *"would delete local branch: merged-feature"*) report "prune-local (dry-run): merged branch flagged" 0 ;;
    *) report "prune-local (dry-run): merged branch flagged (got: $out)" 1 ;;
esac

# 2. --apply actually deletes it.
out=$(cd "$work" && "$prune_local" --apply --no-prune-remote 2>&1)
git -C "$work" rev-parse --verify -q merged-feature >/dev/null 2>&1
report "prune-local --apply: merged branch actually deleted" "$([ "$?" -ne 0 ] && echo 0 || echo 1)"

# 3. Protected refs (claim/*, gate-clear/*) are NEVER deleted, even when
#    fully merged into origin/main.
git -C "$work" branch claim/FIX1 main
git -C "$work" branch gate-clear/FIX2 main
out=$(cd "$work" && "$prune_local" --apply --no-prune-remote 2>&1)
git -C "$work" rev-parse --verify -q claim/FIX1 >/dev/null 2>&1
report "prune-local: claim/* is never deleted" "$?"
git -C "$work" rev-parse --verify -q gate-clear/FIX2 >/dev/null 2>&1
report "prune-local: gate-clear/* is never deleted" "$?"

# 3b. LOOP191: an unmerged branch under a local branch or tag named origin/main is still unmerged --
#     the short name resolves to that local ref first, which made the work look merged and deleted it
for kind in branch tag; do
    git -C "$work" checkout -q -b wip-191-$kind main
    echo "w $kind" > "$work/wip-$kind.txt"; git -C "$work" add "wip-$kind.txt"; git -C "$work" commit -q -m "unmerged work"
    git -C "$work" checkout -q main
    if [ "$kind" = branch ]; then git -C "$work" branch -q origin/main "wip-191-$kind"; else git -C "$work" tag origin/main "wip-191-$kind"; fi
    out=$(cd "$work" && "$prune_local" --apply --no-prune-remote 2>&1)
    git -C "$work" rev-parse --verify -q "refs/heads/wip-191-$kind" >/dev/null 2>&1
    report "prune-local: a local $kind origin/main over unmerged work does not get it deleted (LOOP191)" "$?"
    if [ "$kind" = branch ]; then git -C "$work" branch -q -D origin/main; else git -C "$work" tag -d origin/main >/dev/null; fi
    git -C "$work" branch -q -D "wip-191-$kind"
done

# 4. An UNMERGED branch (commit not in origin/main, upstream not gone) is
#    kept.
git -C "$work" checkout -q -b unmerged-work
echo y > "$work/y.txt"
git -C "$work" add y.txt
git -C "$work" commit -q -m "unmerged commit"
git -C "$work" checkout -q main
out=$(cd "$work" && "$prune_local" --no-prune-remote 2>&1)
case "$out" in
    *"unmerged-work"*) report "prune-local: unmerged branch is NOT flagged for deletion" 1 ;;
    *) report "prune-local: unmerged branch is NOT flagged for deletion" 0 ;;
esac

# ===========================================================================
# 4b. LOOP49: an upstream that is ': gone]' is NOT a merged signal (a remote branch deleted for any other
#     reason must not take unmerged local commits with it); only ancestry of origin/main deletes. The
#     `git remote prune` is time-boxed with prompts off.
# ===========================================================================
origin9="$tmp/origin9.git"
git init -q --bare "$origin9"
work9="$tmp/work9"
make_fixture_repo "$work9"
git -C "$work9" remote add origin "$origin9"
git -C "$work9" push -q origin main
git -C "$work9" checkout -q -b unmerged-gone
echo g > "$work9/g.txt"; git -C "$work9" add g.txt; git -C "$work9" commit -q -m "unmerged gone commit"
git -C "$work9" branch -q merged-gone main
git -C "$work9" push -q -u origin unmerged-gone merged-gone 2>/dev/null
git -C "$work9" checkout -q main
git -C "$origin9" branch -q -D unmerged-gone merged-gone
git -C "$work9" fetch -q --prune origin
vv9=$(git -C "$work9" branch -vv)
printf '%s\n' "$vv9" | grep -q '^[*+ ] unmerged-gone .*: gone\]'
report "LOOP49 fixture: unmerged-gone upstream reads gone" "$?"
printf '%s\n' "$vv9" | grep -q '^[*+ ] merged-gone .*: gone\]'
report "LOOP49 fixture: merged-gone upstream reads gone" "$?"
stub9="$tmp/stub9"; mkdir -p "$stub9"
real_git=$(command -v git)
printf '%s\n' '#!/bin/bash' \
    'if [ "$1 $2" = "remote prune" ]; then printf "%s\n" "${GIT_TERMINAL_PROMPT-unset}" "gcm=${GCM_INTERACTIVE-unset} remote=${3-} stdin=$(cat)" >> "$STUB_GIT_LOG"; sleep 60; exit 0; fi' \
    "exec \"$real_git\" \"\$@\"" > "$stub9/git"
chmod +x "$stub9/git"
printf '%s\n' LEAK > "$tmp/stdin9"
t0=$(date +%s)
out=$(cd "$work9" && STUB_GIT_LOG="$tmp/stub9.log" PATH="$stub9:$PATH" "$prune_local" --apply < "$tmp/stdin9" 2>&1)
t1=$(date +%s)
git -C "$work9" rev-parse --verify -q refs/heads/unmerged-gone >/dev/null 2>&1
report "prune-local --apply: an unmerged branch whose upstream is gone is kept (LOOP49)" "$?"
case "$out" in *"unmerged-gone"*) report "prune-local: nothing is said about deleting the unmerged gone branch" 1 ;; *) report "prune-local: nothing is said about deleting the unmerged gone branch" 0 ;; esac
git -C "$work9" rev-parse --verify -q refs/heads/merged-gone >/dev/null 2>&1
report "prune-local --apply: an ancestor-of-origin/main gone branch is deleted" "$([ "$?" -ne 0 ] && echo 0 || echo 1)"
report "prune-local: a stalled 'git remote prune' is bounded (took $((t1 - t0))s)" "$([ $((t1 - t0)) -lt 15 ] && echo 0 || echo 1)"
report "prune-local: the remote prune runs with GIT_TERMINAL_PROMPT=0" "$([ "$(head -1 "$tmp/stub9.log" 2>/dev/null)" = 0 ] && echo 0 || echo 1)"
report "prune-local: the remote prune names origin, sets GCM_INTERACTIVE=never and gets no stdin" "$([ "$(sed -n 2p "$tmp/stub9.log" 2>/dev/null)" = "gcm=never remote=origin stdin=" ] && echo 0 || echo 1)"

# ===========================================================================
# 4c. A branch is also kept when it tracks a live upstream, matches guards.protectedBranches, or is
#     just created (no commit of its own, never pushed). Gone upstream and merged own commits still prune.
# ===========================================================================
origin10="$tmp/origin10.git"
git init -q --bare "$origin10"
work10="$tmp/work10"
make_fixture_repo "$work10" '{"guards": {"protectedBranches": ["main", "release/1"]}}'
git -C "$work10" remote add origin "$origin10"
git -C "$work10" push -q origin main
git -C "$work10" branch later main
git -C "$work10" branch stable main
git -C "$work10" push -q -u origin stable 2>/dev/null
git -C "$work10" branch --track fresh-tracked origin/main
git -C "$work10" branch gone-up main
git -C "$work10" push -q -u origin gone-up 2>/dev/null
for nb in release/1 own-unpushed tracked-own; do
    git -C "$work10" checkout -q -b "$nb" main
    echo "$nb" > "$work10/${nb//\//_}.txt"; git -C "$work10" add -A; git -C "$work10" commit -q -m "own commit $nb"
    git -C "$work10" checkout -q main
    git -C "$work10" merge -q "$nb" --ff-only
done
git -C "$work10" push -q origin main
git -C "$work10" branch -q --set-upstream-to=refs/remotes/origin/main tracked-own
git -C "$origin10" branch -q -D gone-up
git -C "$work10" fetch -q --prune origin
out=$(cd "$work10" && "$prune_local" --apply --no-prune-remote 2>&1)
for kept in later stable release/1 fresh-tracked; do
    git -C "$work10" rev-parse --verify -q "refs/heads/$kept" >/dev/null 2>&1
    report "prune-local --apply: '$kept' survives (fresh unpushed / live upstream / protected name)" "$?"
done
for gone in gone-up own-unpushed tracked-own; do
    git -C "$work10" rev-parse --verify -q "refs/heads/$gone" >/dev/null 2>&1
    report "prune-local --apply: merged '$gone' (gone upstream / own commits, unpushed) is still deleted" "$([ "$?" -ne 0 ] && echo 0 || echo 1)"
done

# 4d. The registration of a worktree somebody renamed survives the run: git holds nothing else that knows its index.
git -C "$work" worktree add -q -b moved-lane "$work/.claude/worktrees/agent-one" 2>/dev/null
mv "$work/.claude/worktrees/agent-one" "$work/.claude/worktrees/agent-one-moved"
(cd "$work" && "$prune_local" --apply --no-prune-remote >/dev/null 2>&1)
git -C "$work" worktree list --porcelain | grep -q '^branch refs/heads/moved-lane$'
report "prune-local --apply: a renamed worktree keeps its registration" "$?"

# ===========================================================================
# 5. cleanup-merged-branches.sh: on-switch -- no maxine-agents.json -> exit 0,
#    zero output, no branch mutation. The hook drains its stdin payload,
#    so it is fed /dev/null explicitly: under a runner whose stdin is an
#    open socket (a detached CI/harness shell) a bare invocation blocks in
#    `cat` forever -- observed 2026-09-27 while the suite ran detached.
# ===========================================================================
work5="$tmp/work5"
make_fixture_repo "$work5"
out=$( (cd "$work5" && "$cleanup_hook" </dev/null) 2>&1 )
rc=$?
report "cleanup-merged-branches on-switch: exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "cleanup-merged-branches on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 6. With maxine-agents.json present, it delegates to prune-local-branches.sh
#    --apply and logs to .claude/.branch-prune.log.
work6="$tmp/work6"
git init -q --bare "$tmp/origin6.git"
make_fixture_repo "$work6" '{"enabled": true}'
git -C "$work6" remote add origin "$tmp/origin6.git"
git -C "$work6" push -q origin main
out=$( (cd "$work6" && "$cleanup_hook" </dev/null) 2>&1 )
rc=$?
report "cleanup-merged-branches: maxine-agents.json present -> exit 0 (never blocks Stop)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "cleanup-merged-branches: writes .claude/.branch-prune.log" "$([ -f "$work6/.claude/.branch-prune.log" ] && echo 0 || echo 1)"

# ===========================================================================
# 7. prune-merged-branches.sh: usage/arg-parsing sanity (no network).
# ===========================================================================
out=$("$prune_remote" --bogus-arg 2>&1)
rc=$?
report "prune-merged-branches: unknown arg fails closed (rc != 0)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 8. #211 + LOOP210: the remote prune DELETES branches, so on a fork it must act on the checkout's own
#    origin, never on the PARENT gh resolves by default -- and it reads the PRs over REST (a Claude Code
#    cloud session refuses GraphQL). The gh here answers `gh api` REST only (tests/lib/fake-gh-rest.sh,
#    plus a wrapper for auth/branches/DELETE/repo reads); any `gh pr ...` exits 9 "GraphQL refused".
# ===========================================================================
if ! command -v jq >/dev/null 2>&1; then
    echo "ok - prune-merged-branches REST legs skipped: no jq on PATH (the gh stub applies --jq with it)"
else
. "$script_dir/lib/fake-gh-rest.sh"
gh8="$tmp/gh8-bin"; mkdir -p "$gh8"
make_fake_gh_rest "$gh8/rest"
cat > "$gh8/gh" <<'GHEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
case "$1 $2" in
    "auth status") exit 0 ;;
    "api -X")
        # DELETE of a ref: recorded, succeeds
        exit 0 ;;
    "api repos/fork-owner/proj/branches?"*|"api repos/upstream-owner/proj/branches?"*)
        # LOOP214: explicit pages only. The page's --jq output is "<count>" then the names; the names come from
        # $FAKE_BR_FILE (one per line) when set. FAKE_BR_FAILPAGE=N fails page N; FAKE_BR_SHORT=1 drops each page's last name
        bpg="${2##*page=}"
        [ "${FAKE_BR_FAILPAGE:-}" = "$bpg" ] && { echo "gh: HTTP 502 (canned branches failure)" >&2; exit 1; }
        if [ -n "${FAKE_BR_FILE:-}" ]; then bbody=$(sed -n "$(( (bpg - 1) * 100 + 1 )),$(( bpg * 100 ))p" "$FAKE_BR_FILE")
        elif [ "$bpg" = 1 ]; then bbody=$(printf 'main\ndone-branch\nopen-branch\nclosed-branch\nclaim/FIX1\n'); else bbody=""; fi
        bcnt=0; [ -z "$bbody" ] || bcnt=$(printf '%s\n' "$bbody" | grep -c '')
        printf '%s\n' "$bcnt"
        if [ -n "${FAKE_BR_SHORT:-}" ]; then [ -z "$bbody" ] || printf '%s\n' "$bbody" | sed '$d'; else [ -z "$bbody" ] || printf '%s\n' "$bbody"; fi
        exit 0 ;;
    "api repos/fork-owner/proj/branches"|"api repos/upstream-owner/proj/branches")
        echo "stub gh: an unpaged branches read (--paginate is refused by the cloud proxy)" >&2; exit 1 ;;
    "api repos/fork-owner/proj"|"api repos/upstream-owner/proj")
        echo main; exit 0 ;;
    "api repos/{owner}/{repo}") echo "upstream-owner/proj"; exit 0 ;;
esac
exec "$(dirname "$0")/rest/gh" "$@"
GHEOF
chmod +x "$gh8/gh"
gh8_pulls="$tmp/gh8-pulls.json"
{ mk_rest_pr 1 "done" done-branch main bot closed x merged
  mk_rest_pr 2 "wip" open-branch main bot open
  mk_rest_pr 3 "abandoned" closed-branch main bot closed
  mk_rest_pr 4 "claim lock merged" claim/FIX1 main bot closed x merged
} | jq -s . > "$gh8_pulls"
work8="$tmp/work8"
git init -q "$work8"
git -C "$work8" remote add origin "https://github.com/fork-owner/proj.git"
gh8_log="$tmp/gh8.log"; : > "$gh8_log"
p8() { (cd "$work8" && FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" "$@" 2>&1); }
out=$(p8 --apply); rc=$?
report "prune-merged-branches (fork): exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$out" in *"repo: fork-owner/proj"*) report "prune-merged-branches (fork): acts on origin's repo, not the parent" 0 ;; *) report "prune-merged-branches (fork): expected 'repo: fork-owner/proj' (got: $out)" 1 ;; esac
grep -q '^api repos/fork-owner/proj/pulls?state=open&per_page=100&page=1 ' "$gh8_log" && grep -q '^api repos/fork-owner/proj/pulls?state=closed&per_page=100&page=1 ' "$gh8_log" \
    && report "prune-merged-branches (fork): the PR reads are REST pulls of fork-owner/proj (open, closed)" 0 \
    || report "prune-merged-branches (fork): pulls reads not pinned (calls: $(tr '\n' '|' < "$gh8_log"))" 1
grep -q '^pr ' "$gh8_log" && report "prune-merged-branches: no gh pr call (GraphQL) was made" 1 || report "prune-merged-branches: no gh pr call (GraphQL) was made" 0
printf '%s' "$out" | grep -q 'GraphQL refused' && report "prune-merged-branches: no GraphQL refusal surfaced" 1 || report "prune-merged-branches: no GraphQL refusal surfaced" 0
grep -q '^api -X DELETE repos/fork-owner/proj/git/refs/heads/done-branch' "$gh8_log" \
    && report "prune-merged-branches (fork): the delete targets fork-owner/proj's merged branch" 0 \
    || report "prune-merged-branches (fork): expected DELETE on repos/fork-owner/proj (calls: $(tr '\n' '|' < "$gh8_log"))" 1
grep -q 'DELETE.*open-branch\|DELETE.*closed-branch\|DELETE.*claim' "$gh8_log" \
    && report "prune-merged-branches: an open-PR branch, a closed-unmerged one (no --include-closed) and claim/* are kept" 1 \
    || report "prune-merged-branches: an open-PR branch, a closed-unmerged one (no --include-closed) and claim/* are kept" 0
grep -q 'upstream-owner' "$gh8_log" && report "prune-merged-branches (fork): nothing may touch the parent" 1 || report "prune-merged-branches (fork): nothing touches the parent" 0
# --include-closed adds the closed-unmerged branch (dry-run: only said, nothing deleted)
: > "$gh8_log"
out=$(p8 --include-closed)
case "$out" in *"would delete remote branch: closed-branch  (closed-unmerged PR)"*"would delete remote branch: done-branch"*|*"would delete remote branch: done-branch"*"would delete remote branch: closed-branch  (closed-unmerged PR)"*) report "prune-merged-branches --include-closed: plans the merged and the closed-unmerged branch" 0 ;; *) report "prune-merged-branches --include-closed: (got: $out)" 1 ;; esac
case "$out" in *"open-branch"*) report "prune-merged-branches --include-closed: the open-PR branch is never planned" 1 ;; *) report "prune-merged-branches --include-closed: the open-PR branch is never planned" 0 ;; esac
grep -q 'DELETE' "$gh8_log" && report "prune-merged-branches: a dry run deletes nothing" 1 || report "prune-merged-branches: a dry run deletes nothing" 0
# a failed read of the OPEN set must not read as "no open PRs": the run aborts and deletes nothing
: > "$gh8_log"
out=$(cd "$work8" && FAKE_GH_FAILPAGE=1 FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'cannot read the open pull requests' && ! grep -q 'DELETE' "$gh8_log"; }; report "prune-merged-branches: a failed open-PR read aborts (rc $rc) and deletes nothing" $?
# a truncated page (clean exit, end marker lost) is a failed read too
: > "$gh8_log"
out=$(cd "$work8" && FAKE_GH_TRUNCATE=1 FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'incomplete REST page' && ! grep -q 'DELETE' "$gh8_log"; }; report "prune-merged-branches: a truncated open-PR page aborts (rc $rc) and deletes nothing" $?
# 1000 or more open PRs: the bounded read may have left one out -- abort
jq -n -c '[range(1; 1001) | {number: ., title: "t", body: null, state: "open", merged_at: null, user: {login: "bot"}, head: {ref: ("b\(.)"), sha: "a", user: {login: "o"}, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "d", repo: {full_name: "o/r"}}, created_at: "2026-10-01T00:00:00Z", updated_at: "2026-10-01T00:00:00Z"}]' > "$tmp/gh8-many.json"
: > "$gh8_log"
out=$(cd "$work8" && FAKE_GH_PULLS="$tmp/gh8-many.json" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'may be truncated' && ! grep -q 'DELETE' "$gh8_log"; }; report "prune-merged-branches: 1000 open PRs may be a truncated set: aborts (rc $rc), deletes nothing" $?
# LOOP214: the branch list is read page by page (per_page=100&page=N), never --paginate
: > "$gh8_log"
out=$(p8 --apply)
grep -q '^api repos/fork-owner/proj/branches?per_page=100&page=1 ' "$gh8_log" && ! grep -q -e '--paginate' "$gh8_log"
report "prune-merged-branches: the branches are read with explicit per_page=100&page=N, no --paginate" $?
# 230 branches = three pages: a merged branch on page 3 is still found and deleted
{ echo main; i=1; while [ "$i" -le 229 ]; do echo "b$i"; i=$((i + 1)); done; echo done-branch; } > "$tmp/gh8-branches.txt"
: > "$gh8_log"
out=$(cd "$work8" && FAKE_BR_FILE="$tmp/gh8-branches.txt" FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && grep -q '&page=3 ' "$gh8_log" && grep -q '^api -X DELETE repos/fork-owner/proj/git/refs/heads/done-branch' "$gh8_log"; }; report "prune-merged-branches: three branch pages are read and a page-3 merged branch is deleted (rc $rc)" $?
# a failing branches page, a truncated page or the page cap aborts with nothing deleted
: > "$gh8_log"
out=$(cd "$work8" && FAKE_BR_FILE="$tmp/gh8-branches.txt" FAKE_BR_FAILPAGE=2 FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'cannot read the branches' && ! grep -q 'DELETE' "$gh8_log"; }; report "prune-merged-branches: a failing branches page aborts (rc $rc) and deletes nothing" $?
: > "$gh8_log"
out=$(cd "$work8" && FAKE_BR_SHORT=1 FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'incomplete branches page' && ! grep -q 'DELETE' "$gh8_log"; }; report "prune-merged-branches: a truncated branches page aborts (rc $rc) and deletes nothing" $?
: > "$gh8_log"
out=$(cd "$work8" && MAXINE_AGENTS_PR_MAXPAGES=2 FAKE_BR_FILE="$tmp/gh8-branches.txt" FAKE_GH_PULLS="$gh8_pulls" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$prune_remote" --apply 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'stopped after 2 branch page' && ! grep -q 'DELETE' "$gh8_log"; }; report "prune-merged-branches: the page cap aborts (rc $rc) and deletes nothing" $?
# an origin that names no repo falls back to gh's own resolution (today's behaviour), now REST
git -C "$work8" remote set-url origin "$tmp/not-a-url.git"
: > "$gh8_log"
out=$(p8)
case "$out" in *"repo: upstream-owner/proj"*) report "prune-merged-branches: no origin slug -> gh's own resolution (unchanged)" 0 ;; *) report "prune-merged-branches: expected the gh fallback (got: $out)" 1 ;; esac
# more branch names than a pipe holds, the wanted one first: a search that leaves at its match breaks the pipe it reads
# from, pipefail makes that a miss, and a missed open PR deletes its branch. a-reused is first of the open names and last
# of the merged ones; 1-done is first of the merged ones
jq -n -c '("w" * 150) as $w | def pr($n; $ref; $st; $mat): {number: $n, title: "t", body: null, state: $st, merged_at: $mat, user: {login: "bot"}, head: {ref: $ref, sha: "a", user: {login: "o"}, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "d", repo: {full_name: "o/r"}}, created_at: "2026-10-01T00:00:00Z", updated_at: "2026-10-01T00:00:00Z"};
    def open($n; $ref): pr($n; $ref; "open"; null); def merged($n; $ref): pr($n; $ref; "closed"; "2026-10-01T00:00:00Z");
    [open(1; "a-reused"), merged(2; "a-reused"), merged(3; "1-done"), (range(10; 810) | open(.; "\($w)\(.)"), merged(. + 1000; "5\($w)\(.)"))]' > "$tmp/gh8-long.json"
printf 'main\na-reused\n1-done\n' > "$tmp/gh8-long-branches.txt"
# p8_long <script> -- its --apply over those lists; the calls land in $gh8_log
p8_long() { : > "$gh8_log"; (cd "$work8" && FAKE_BR_FILE="$tmp/gh8-long-branches.txt" FAKE_GH_PULLS="$tmp/gh8-long.json" FAKE_GH_LOG="$gh8_log" PATH="$gh8:$PATH" "$1" --apply 2>&1); }
out=$(p8_long "$prune_remote"); rc=$?
{ [ "$rc" -eq 0 ] && ! grep -q 'DELETE.*a-reused' "$gh8_log"; }; report "prune-merged-branches: a branch with an open PR is kept when the open list is longer than a pipe holds (rc $rc)" $?
grep -q 'DELETE.*1-done' "$gh8_log"; report "prune-merged-branches: a merged branch is still found in a merged list that long" $?
mut8="$tmp/mut8"; cp -R "$plugin_root" "$mut8"
sed "s/^in_set() .*/in_set() { printf '%s\\\\n' \"\$2\" | grep -qxF -- \"\$1\"; }/" "$prune_remote" > "$mut8/scripts/prune-merged-branches.sh"
! cmp -s "$prune_remote" "$mut8/scripts/prune-merged-branches.sh" && out=$(p8_long "$mut8/scripts/prune-merged-branches.sh") && grep -q 'DELETE.*a-reused' "$gh8_log"; report "prune-merged-branches: a mutant that searches through a pipe deletes the branch with the open PR" $?
fi

if [ "$fail" -eq 0 ]; then
    echo "check-branch-prune: ok"
    exit 0
fi
echo "check-branch-prune: $fail check(s) FAILED" >&2
exit 1
