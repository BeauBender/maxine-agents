#!/bin/bash
# tests/check-pr-rest.sh -- LOOP210 (#353): pull-request READS ride REST.
#
# A Claude Code cloud session refuses GraphQL ("403 ... GitHub GraphQL is not available from Claude
# Code sessions; use the REST API"), and `gh pr list|view --json` are GraphQL.
# plugins/maxine-agents/lib/gh-pr-rest.sh (and scripts/pr-read.sh, its CLI) read `gh api repos/<repo>/pulls`
# instead -- the PR twin of LOOP209's _issues_rest_list/_issues_rest_view.
#
# The gh on PATH (tests/lib/fake-gh-rest.sh) answers ONLY `gh api` REST from fixture JSON in the REST
# shape and exits 9 "GraphQL refused" for any `gh pr ...` / `gh issue ...`, and 403 for search/.
# Per-site selftests live with their scripts (check-claim-card, check-branch-prune, check-stack-pr incl.
# check-pre-pr, check-harvest-review-comments); this file covers the shared pieces:
#   1  row shape and the REST -> --json field mapping (state OPEN|CLOSED|MERGED, author, fork, oids)
#   2  head / base filters, find, view, branch
#   3  validation: repo (OWNER/REPO, HOST/OWNER/REPO + --hostname), state, number, branch names
#   4  paging: explicit page=N, never --paginate; limit counts rows; the updated-sort stop
#   5  failure modes: a failed page, a truncated page, a non-JSON answer, the deadline, the page cap
#      (strict refuses, partial returns rc 3), nothing on stdout on any failure
#   6  the framing cannot be forged by a title or body; the CLI (pr-read.sh)
#   7  the command-doc snippets that read Issues/PRs (plan's id mint) run on REST
#   8  no `gh pr` (GraphQL) call and no search/ call anywhere above
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/fake-gh-rest.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-pr-rest.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_eq() { # <label> <want> <got>
    if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (want [$(printf '%s' "$2" | tr '\n' '|')] got [$(printf '%s' "$3" | tr '\n' '|')])" 1; fi
}
nl='
'

if ! command -v jq >/dev/null 2>&1; then
    echo "ok - check-pr-rest: skipped (no system jq to back the stub gh)"
    exit 0
fi

bin="$tmp/bin"
make_fake_gh_rest "$bin"
export PATH="$bin:$PATH" FAKE_GH_LOG="$tmp/gh.log"
: > "$FAKE_GH_LOG"
pr="$plugin_root/scripts/pr-read.sh"

# lib <function> <args...> -- run a lib function in a fresh shell (the way a script sources it)
lib() { /bin/bash -c '. "$1/lib/gh-pr-rest.sh" && shift && "$@"' _ "$plugin_root" "$@"; }

# ---- fixtures -------------------------------------------------------------------------------------
# 1 open parent      2 open child (base = the parent's branch)    3 open FORK PR (same branch name)
# 4 merged           5 closed unmerged                            6 open, body mentions fix7
# 7 open, title carries the framing control characters
{ mk_rest_pr 1 "FIX1: parent" fix1-parent main loopbot open
  mk_rest_pr 2 "FIX2: child" fix2 fix1-parent loopbot open
  mk_rest_pr 3 "FIX1: from a fork" fix1-parent main loopbot open fork
  mk_rest_pr 4 "FIX0: landed" fix0 main loopbot closed x merged
  mk_rest_pr 5 "FIX9: abandoned" fix9 main loopbot closed
  mk_rest_pr 6 "Other work" other main bob open x x "depends on FIX7 landing"
  mk_rest_pr 7 "$(printf 'a\036b\035c')" forge main bob open x x "$(printf 'x\n\036\n\0351\nz')"
} | jq -s . > "$tmp/pulls.json"
export FAKE_GH_PULLS="$tmp/pulls.json"

# ---- 1. shape -------------------------------------------------------------------------------------
out=$(lib devloop_pr_rest_list o/r all "" "" 100 '"\(.number) \(.state) \(.headRefName) \(.baseRefName) \(.author.login) \(.isCrossRepository) \(.headRefOid) \(.isDraft) \(.mergedAt) [\(.body)]"' | sed -n 1,6p)
check_eq "list: row shape and the REST -> --json field mapping" \
"1 OPEN fix1-parent main loopbot false abc1 false null []${nl}2 OPEN fix2 fix1-parent loopbot false abc2 false null []${nl}3 OPEN fix1-parent main loopbot true abc3 false null []${nl}4 MERGED fix0 main loopbot false abc4 false 2026-10-20T00:00:00Z []${nl}5 CLOSED fix9 main loopbot false abc5 false null []${nl}6 OPEN other main bob false abc6 false null [depends on FIX7 landing]" "$out"
out=$(lib devloop_pr_rest_list o/r open "" "" 100 '.number' | tr '\n' ' ')
check_eq "list: state=open keeps the open PRs only" "1 2 3 6 7 " "$out"
out=$(lib devloop_pr_rest_list o/r closed "" "" 100 '.number' | tr '\n' ' ')
check_eq "list: state=closed holds the merged and the closed-unmerged PR" "4 5 " "$out"

# ---- 2. filters, find, view, branch ---------------------------------------------------------------
: > "$FAKE_GH_LOG"
out=$(lib devloop_pr_rest_list o/r open fix1-parent "" 5 '.number' | tr '\n' ' ')
check_eq "list --head: only the PR whose head is o:fix1-parent (the fork's same-named branch is another owner's)" "1 " "$out"
grep -q 'head=o%3Afix1-parent' "$FAKE_GH_LOG"; report "list --head: sent as head=<owner>:<branch>, percent-encoded" $?
out=$(lib devloop_pr_rest_list o/r open "" fix1-parent 5 '.number' | tr '\n' ' ')
check_eq "list --base: only PRs targeting that base" "2 " "$out"
out=$(lib devloop_pr_rest_find o/r open "fix7" 5 '.number' | tr '\n' ' ')
check_eq "find: a case-insensitive substring of the body matches" "6 " "$out"
out=$(lib devloop_pr_rest_find o/r open "FIX1:" 5 '.number' | tr '\n' ' ')
check_eq "find: matches the title (and not FIX10's) " "1 3 " "$out"
out=$(lib devloop_pr_rest_find o/r all "fix9" 5 '.number')
check_eq "find: matches the head ref, in any state" "5" "$out"
out=$(lib devloop_pr_rest_find o/r open 'a"b\c' 5 '.number'); rc=$?
check_eq "find: a quote and a backslash in the text are escaped, not injected (no match, rc 0)" "0:" "$rc:$out"
out=$(lib devloop_pr_rest_find o/r open "FIX1" 1 '.number')
check_eq "find: the limit counts matches" "1" "$out"
out=$(lib devloop_pr_rest_view o/r 4 '"\(.state) \(.mergedAt) \(.headRefName)"')
check_eq "view: a merged PR is MERGED with its merged_at" "MERGED 2026-10-20T00:00:00Z fix0" "$out"
out=$(lib devloop_pr_rest_view o/r 99 '.state' 2>"$tmp/v404.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q '404' "$tmp/v404.err"; }; report "view: a missing PR fails with gh's own message, nothing on stdout (rc $rc)" $?
out=$(lib devloop_pr_rest_branch o/r fix2 '.number')
check_eq "branch: the open PR of a branch" "2" "$out"
out=$(lib devloop_pr_rest_branch o/r fix0 '"\(.number) \(.state)"')
check_eq "branch: falls back to the newest PR of any state" "4 MERGED" "$out"
out=$(lib devloop_pr_rest_branch o/r nosuch '.number' 2>/dev/null); rc=$?
check_eq "branch: no PR for the branch is rc 1" "1:" "$rc:$out"

# ---- 3. validation --------------------------------------------------------------------------------
: > "$FAKE_GH_LOG"
bad=0
for r in '' o o/ /r o//r 'o/r;x' 'o/r x' '{owner}/{repo}' o/.. ../r o/r/x/y 'h/o/r?x' 'bad_host.com/o/r' 'a..b.com/o/r' 'h.com:/o/r'; do
    lib devloop_pr_rest_list "$r" open "" "" 5 .number >/dev/null 2>"$tmp/ref.err" && bad=$((bad + 1))
    grep -q 'refusing repo' "$tmp/ref.err" || bad=$((bad + 1))
done
check_eq "validation: malformed repos are refused with a reason" "0" "$bad"
bad=0
lib devloop_pr_rest_list o/r merged "" "" 5 .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_list o/r open -x "" 5 .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_list o/r open 'a..b' "" 5 .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_list o/r open 'a b' "" 5 .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_list o/r open "" '$(x)' 5 .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_view o/r 'x;1' .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_view o/r '' .number >/dev/null 2>&1 && bad=$((bad + 1))
lib devloop_pr_rest_find o/r open '' 5 .number >/dev/null 2>&1 && bad=$((bad + 1))
check_eq "validation: a state other than open|closed|all, a non-plain branch, a non-numeric PR and empty find text are refused" "0" "$bad"
check_eq "validation: no gh call was made by any refused read" "0" "$(grep -c . "$FAKE_GH_LOG")"
: > "$FAKE_GH_LOG"
lib devloop_pr_rest_list ghe.example.com/o/r open "" "" 5 .number >/dev/null 2>&1
lib devloop_pr_rest_view ghe.example.com:8443/o/r 4 .state >/dev/null 2>&1
{ grep -q -e '^api --hostname ghe.example.com repos/o/r/pulls?state=open' "$FAKE_GH_LOG" && grep -q -e '^api --hostname ghe.example.com:8443 repos/o/r/pulls/4' "$FAKE_GH_LOG" && ! grep -q 'repos/ghe' "$FAKE_GH_LOG"; }
report "host form: HOST/OWNER/REPO sends --hostname HOST and repos/OWNER/REPO" $?

# ---- 4. paging ------------------------------------------------------------------------------------
many() { # <count> -- N open PRs, newest-updated first when sorted by updated; updated_at falls with the number
    jq -n -c --argjson n "$1" '[range(1; $n + 1) | {number: ., title: ("pr \(.)"), body: null, state: "open", merged_at: null, draft: false, html_url: "u", user: {login: "x"}, head: {ref: ("b\(.)"), sha: "a", user: {login: "o"}, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "d", repo: {full_name: "o/r"}}, created_at: "2026-01-01T00:00:00Z", updated_at: "2026-01-01T00:00:00Z"}]'
}
many 230 > "$tmp/many.json"
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_PULLS="$tmp/many.json" lib devloop_pr_rest_list o/r open "" "" 1000 '.number' | grep -c .)
check_eq "paging: 230 rows come back over three pages" "230" "$out"
{ grep -q 'page=1 ' "$FAKE_GH_LOG" && grep -q 'page=3 ' "$FAKE_GH_LOG" && ! grep -q 'page=4 ' "$FAKE_GH_LOG" && ! grep -q -e '--paginate' "$FAKE_GH_LOG"; }; report "paging: explicit page=1..3 were requested, no page 4, never --paginate" $?
out=$(FAKE_GH_PULLS="$tmp/many.json" lib devloop_pr_rest_list o/r open "" "" 150 '.number' | grep -c .)
check_eq "paging: the limit counts rows (150 of 230)" "150" "$out"
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_PULLS="$tmp/many.json" lib devloop_pr_rest_list o/r open "" "" 3 '.number' | tr '\n' ' ')
check_eq "paging: a small limit stops after page one (3 rows, one call)" "1 2 3  1" "$out $(grep -c . "$FAKE_GH_LOG")"
# newest-updated first with a window: the read stops at the first page that ends before the window
jq -c '[.[] | if .number <= 10 then .updated_at = "2026-10-30T00:00:00Z" else . end]' "$tmp/many.json" > "$tmp/many-upd.json"
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_PULLS="$tmp/many-upd.json" MAXINE_AGENTS_PR_SORT=updated MAXINE_AGENTS_PR_UPDATED_SINCE=2026-10-01 lib devloop_pr_rest_list o/r open "" "" 1000 '.number' | grep -c .)
{ [ "$out" = 100 ] && grep -q 'sort=updated&direction=desc&page=1 ' "$FAKE_GH_LOG" && ! grep -q 'page=2 ' "$FAKE_GH_LOG"; }; report "sort=updated with a window: stops after the page that ends before it (rows $out)" $?
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_PULLS="$tmp/many-upd.json" MAXINE_AGENTS_PR_SORT=updated lib devloop_pr_rest_list o/r open "" "" 1000 '.number' | grep -c .)
check_eq "sort=updated without a window reads everything" "230" "$out"
# a UTF-8 byte is one %XX under bash 3.2 too (its printf "'c" is signed: %FFFFFFFFFFFFFFC3 unmasked)
out=$(lib _ghpr_urlenc "$(printf 'a/b c:é')")
check_eq "urlenc: every byte outside [A-Za-z0-9._~-] is one %XX, UTF-8 included" 'a%2Fb%20c%3A%C3%A9' "$out"

# ---- 5. failure modes -----------------------------------------------------------------------------
out=$(FAKE_GH_PULLS="$tmp/many.json" FAKE_GH_FAILPAGE=2 lib devloop_pr_rest_list o/r open "" "" 1000 '.number' 2>"$tmp/p2.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q '502' "$tmp/p2.err"; }; report "failing page 2: nothing on stdout, gh's message passed through (rc $rc)" $?
out=$(FAKE_GH_TRUNCATE=1 lib devloop_pr_rest_list o/r open "" "" 100 '.number' 2>"$tmp/s2.err"); rc=$?
{ [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q 'incomplete REST page' "$tmp/s2.err"; }; report "a page missing its end marker refuses (rc $rc, stdout empty)" $?
out=$(FAKE_GH_BADHEADER=1 lib devloop_pr_rest_list o/r open "" "" 100 '.number' 2>"$tmp/hdr.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'unexpected REST page header' "$tmp/hdr.err"; }; report "a non-JSON answer refuses (rc $rc)" $?
out=$(FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 lib devloop_pr_rest_list o/r open "" "" 1000 '.number' 2>"$tmp/cap.err"); rc=$?
{ [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q 'refusing a truncated list' "$tmp/cap.err"; }; report "cap, strict: refuses a truncated list, stdout empty (rc $rc)" $?
out=$(FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 lib devloop_pr_rest_list o/r open "" "" 1000 '.number' partial 2>"$tmp/cap2.err"); rc=$?
{ [ "$rc" -eq 3 ] && [ "$(printf '%s\n' "$out" | grep -c .)" = 200 ] && grep -q 'warning' "$tmp/cap2.err"; }; report "cap, partial: the 200 rows read come back with a stderr warning and rc 3 (rc $rc)" $?
# a limit AT the cap ends the read quietly when reached (rc 0); one above it leaves the unfinished read to fail strict
out=$(FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 lib devloop_pr_rest_list o/r open "" "" 200 '.number' 2>/dev/null); rc=$?
check_eq "cap: a limit equal to the cap's rows stops at the limit with rc 0 (why 'read everything' callers pass cap+1)" "0:200" "$rc:$(printf '%s\n' "$out" | grep -c .)"
out=$(FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 lib devloop_pr_rest_list o/r open "" "" 201 '.number' 2>/dev/null); rc=$?
check_eq "cap: a limit one above the cap's rows fails strict on the unfinished read (rc 1, nothing printed)" "1:" "$rc:$out"
out=$(FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 lib devloop_pr_rest_list o/r open "" "" 150 '.number' 2>/dev/null); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c .)" = 150 ]; }; report "cap: a limit reached inside the cap is not a truncation (rc $rc)" $?
t0=$(date +%s)
out=$(FAKE_GH_PULLS="$tmp/many.json" FAKE_GH_SLEEP=2 MAXINE_AGENTS_PR_TIMEOUT=2 lib devloop_pr_rest_list o/r open "" "" 1000 '.number' 2>"$tmp/dl.err"); rc=$?
took=$(( $(date +%s) - t0 ))
{ [ "$rc" -eq 124 ] && [ -z "$out" ] && grep -q 'timed out after 2s (MAXINE_AGENTS_PR_TIMEOUT)' "$tmp/dl.err" && [ "$took" -le 5 ]; }; report "deadline: the whole read is bounded by MAXINE_AGENTS_PR_TIMEOUT, not each page (rc $rc, ${took}s)" $?
out=$(FAKE_GH_SLEEP=2 MAXINE_AGENTS_PR_TIMEOUT=1 lib devloop_pr_rest_view o/r 4 .state 2>"$tmp/dv.err"); rc=$?
{ [ "$rc" -eq 124 ] && [ -z "$out" ] && grep -q 'timed out after 1s' "$tmp/dv.err"; }; report "deadline: a view is bounded too (rc $rc)" $?
bad=0
for t in 0 007 abc -1 123456 ''; do
    out=$(MAXINE_AGENTS_PR_TIMEOUT="$t" lib _ghpr_timeout)
    [ "$out" = 30 ] || bad=$((bad + 1))
done
check_eq "MAXINE_AGENTS_PR_TIMEOUT: 0, a leading zero, junk, negative, huge and empty mean the default 30" "0" "$bad"

# ---- 6. framing, CLI ------------------------------------------------------------------------------
out=$(lib devloop_pr_rest_list o/r open "" "" 100 '.number, .title, .body' 2>&1)
want="1${nl}FIX1: parent${nl}${nl}2${nl}FIX2: child${nl}${nl}3${nl}FIX1: from a fork${nl}${nl}6${nl}Other work${nl}depends on FIX7 landing${nl}7${nl}abc${nl}x"
case "$out" in
    "${want}"*) report "framing: a title carrying U+001E/U+001D has them deleted, and the PR's own multi-line body cannot add or hide a row" 0 ;;
    *) report "framing: forged control characters changed the output (got [$(printf '%s' "$out" | tr '\n' '|')])" 1 ;;
esac
out=$(lib devloop_pr_rest_list o/r open "" "" 100 '.number' | tr '\n' ' ')
check_eq "framing: the row count survives the forged title and body" "1 2 3 6 7 " "$out"
out=$("$pr" list o/r open 100 '.number' --head fix2 | tr '\n' ' ')
check_eq "CLI list --head" "2 " "$out"
out=$("$pr" list o/r open 100 '.number' --base fix1-parent); check_eq "CLI list --base" "2" "$out"
out=$("$pr" find o/r open fix7 5 '.number'); check_eq "CLI find" "6" "$out"
out=$("$pr" view o/r 4 .state); check_eq "CLI view" "MERGED" "$out"
out=$("$pr" branch o/r fix2 .number); check_eq "CLI branch" "2" "$out"
"$pr" >/dev/null 2>"$tmp/usage.err"; rc=$?; check_eq "CLI: no subcommand is usage, rc 2" "2" "$rc"
"$pr" list o/r open >/dev/null 2>&1; rc=$?; check_eq "CLI: too few arguments is usage, rc 2" "2" "$rc"
"$pr" branch o/r nosuch .number >/dev/null 2>&1; rc=$?; check_eq "CLI branch: no PR is rc 1" "1" "$rc"
out=$(FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 "$pr" list o/r open 1000 .number --partial 2>/dev/null | grep -c .); check_eq "CLI list --partial returns the rows read at the cap" "200" "$out"
FAKE_GH_PULLS="$tmp/many.json" MAXINE_AGENTS_PR_MAXPAGES=2 "$pr" list o/r open 1000 .number --partial >/dev/null 2>&1; rc=$?; check_eq "CLI list --partial at the cap exits 3" "3" "$rc"

# ---- 7. the command-doc snippets ------------------------------------------------------------------
# plan.md step 7's id-mint scan is run as written (its fenced block), on a stub that answers REST only
mintdir="$tmp/mint"; mkdir -p "$mintdir"
awk '/git fetch -q origin main/ { p = 1 } p { print } p && /tail -1/ { exit }' "$plugin_root/commands/plan.md" | sed 's/<PREFIX>/FIX/g' > "$mintdir/snippet.sh"
jq -n -c '[range(1; 131) | {number: ., title: "t", body: null, state: "closed", labels: [{name: "id:FIX\(.)"}], updated_at: "2026-01-01T00:00:00Z"}]' > "$tmp/issues.json"
export FAKE_GH_JSON="$tmp/issues.json"
: > "$FAKE_GH_LOG"
out=$(cd "$mintdir" && KANBAN_ISSUES_REPO=o/r /bin/bash "$mintdir/snippet.sh" 2>"$mintdir/err"); rc=$?
check_eq "plan mint snippet: the highest live id over two REST pages of Issues" "0:130" "$rc:$out"
out=$(cd "$mintdir" && KANBAN_ISSUES_REPO=o/r FAKE_GH_FAILPAGE=2 /bin/bash "$mintdir/snippet.sh" 2>"$mintdir/err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'cannot enumerate Issues' "$mintdir/err"; }; report "plan mint snippet: a failed page stops the mint, nothing minted (rc $rc)" $?
out=$(cd "$mintdir" && KANBAN_ISSUES_REPO=o/r FAKE_GH_TRUNCATE=1 /bin/bash "$mintdir/snippet.sh" 2>"$mintdir/err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ]; }; report "plan mint snippet: a truncated page stops the mint (rc $rc)" $?
out=$(cd "$mintdir" && KANBAN_ISSUES_REPO=o/r ISSUES_REST_MAXPAGES=1 /bin/bash "$mintdir/snippet.sh" 2>"$mintdir/err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ]; }; report "plan mint snippet: the strict page cap stops the mint (rc $rc)" $?
# the Issues twin: a limit one above the cap fails strict where a limit at the cap would not
jq -n -c '[range(1; 231) | {number: ., title: "t", body: null, state: "open", labels: [{name: "id:Z\(.)"}], updated_at: "x"}]' > "$tmp/issues-many.json"
out=$(FAKE_GH_JSON="$tmp/issues-many.json" ISSUES_REST_MAXPAGES=1 /bin/bash -c '. "$CLAUDE_PLUGIN_ROOT/scripts/kanban-issues-lib.sh"; _issues_rest_list o/r all "" 100 .number' 2>/dev/null | grep -c .)
check_eq "issues cap: a limit equal to the cap's rows stops at the limit (100 rows, rc 0)" "100" "$out"
out=$(FAKE_GH_JSON="$tmp/issues-many.json" ISSUES_REST_MAXPAGES=1 /bin/bash -c '. "$CLAUDE_PLUGIN_ROOT/scripts/kanban-issues-lib.sh"; _issues_rest_list o/r all "" 101 .number' 2>/dev/null); rc=$?
check_eq "issues cap: a limit one above the cap fails strict (rc 1, nothing printed)" "1:" "$rc:$out"
# promote.md's body read
jq -n -c '[{number: 7, title: "wip", body: "BODY", state: "open", labels: [{name: "state:in-progress"}], updated_at: "x"}, {number: 8, title: "b", body: null, state: "open", labels: [{name: "state:backlog"}], updated_at: "x"}]' > "$tmp/issues2.json"
out=$(FAKE_GH_JSON="$tmp/issues2.json" /bin/bash -c '. "$CLAUDE_PLUGIN_ROOT/scripts/kanban-issues-lib.sh"; _issues_rest_view o/r 7 .body')
check_eq "promote: the Issue body is read over REST" "BODY" "$out"

# ---- 7. LOOP213: the strict read-everything limit, the code repo's slug, the repository reads ---------
out=$(lib devloop_pr_rest_all_limit)
check_eq "all_limit: the default cap of 100 pages is a limit of 10001 rows" "10001" "$out"
out=$(MAXINE_AGENTS_PR_MAXPAGES=3 lib devloop_pr_rest_all_limit)
check_eq "all_limit: derived from MAXINE_AGENTS_PR_MAXPAGES (3 pages -> 301)" "301" "$out"
out=$(MAXINE_AGENTS_PR_MAXPAGES=250 lib devloop_pr_rest_all_limit)
check_eq "all_limit: raising the cap raises the limit with it (250 pages -> 25001)" "25001" "$out"
out=$(MAXINE_AGENTS_PR_MAXPAGES=0 lib devloop_pr_rest_all_limit)$(MAXINE_AGENTS_PR_MAXPAGES=abc lib devloop_pr_rest_all_limit)$(MAXINE_AGENTS_PR_MAXPAGES=07 lib devloop_pr_rest_all_limit)
check_eq "all_limit: a junk cap (0, abc, 07) falls back to the default, as the pager does" "100011000110001" "$out"
# the property the limit exists for: at ANY cap, a list longer than the cap fails strict, while a limit AT the cap's rows ends quietly
jq -n -c '[range(1; 251) | {number: ., title: "t\(.)", body: null, state: "open", merged_at: null, user: {login: "x"}, head: {ref: "h\(.)", sha: "a", user: {login: "o"}, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "b", repo: {full_name: "o/r"}}, updated_at: "2026-10-01T00:00:00Z"}]' > "$tmp/pulls-250.json"
for mp in 1 2; do
    out=$(MAXINE_AGENTS_PR_MAXPAGES=$mp FAKE_GH_PULLS="$tmp/pulls-250.json" /bin/bash -c '. "$1/lib/gh-pr-rest.sh"; devloop_pr_rest_list o/r open "" "" "$(devloop_pr_rest_all_limit)" .number' _ "$plugin_root" 2>/dev/null); rc=$?
    check_eq "all_limit: a strict read of 250 PRs at a $mp-page cap fails (rc 1, nothing printed)" "1:" "$rc:$out"
    out=$(MAXINE_AGENTS_PR_MAXPAGES=$mp FAKE_GH_PULLS="$tmp/pulls-250.json" /bin/bash -c '. "$1/lib/gh-pr-rest.sh"; devloop_pr_rest_list o/r open "" "" "$((100 * $2))" .number' _ "$plugin_root" "$mp" 2>/dev/null | grep -c .); rc=$?
    check_eq "all_limit: ...whereas a limit AT the cap's rows ends quietly with $((100 * mp)) rows (the bug the helper prevents)" "$((100 * mp))" "$out"
done
out=$(MAXINE_AGENTS_PR_MAXPAGES=3 FAKE_GH_PULLS="$tmp/pulls-250.json" /bin/bash -c '. "$1/lib/gh-pr-rest.sh"; devloop_pr_rest_list o/r open "" "" "$(devloop_pr_rest_all_limit)" .number' _ "$plugin_root" 2>/dev/null | grep -c .)
check_eq "all_limit: 250 PRs fit a 3-page cap and are read whole" "250" "$out"
# the Issues twin
out=$(/bin/bash -c '. "$1/scripts/kanban-issues-lib.sh"; _issues_rest_all_limit; ISSUES_REST_MAXPAGES=7 _issues_rest_all_limit; ISSUES_REST_MAXPAGES=x _issues_rest_all_limit' _ "$plugin_root" | tr '\n' ' ')
check_eq "_issues_rest_all_limit: 10001 by default, derived from ISSUES_REST_MAXPAGES, junk falls back" "10001 701 10001 " "$out"
# devloop_pr_rest_slug: origin first, then gh's own {owner}/{repo} resolution, else nothing
sl="$tmp/slugrepo"; git init -q "$sl"; git -C "$sl" remote add origin https://github.com/fork-owner/proj.git
out=$(cd "$sl" && lib devloop_pr_rest_slug .)
check_eq "slug: origin's owner/repo wins" "fork-owner/proj" "$out"
git -C "$sl" remote set-url origin "$tmp/no-slug-origin.git"
: > "$FAKE_GH_LOG"
out=$(cd "$sl" && FAKE_GH_SLUG=resolved/byGh lib devloop_pr_rest_slug .)
check_eq "slug: an origin that names no repo falls back to gh's own resolution (one bounded REST call)" "resolved/byGh" "$out"
case "$(cat "$FAKE_GH_LOG")" in "api repos/{owner}/{repo} --jq .html_url // empty") report "slug: ...it is gh api repos/{owner}/{repo}, not gh repo view" 0 ;; *) report "slug: fallback call (log: $(cat "$FAKE_GH_LOG"))" 1 ;; esac
out=$(cd "$sl" && FAKE_GH_NOSLUG=1 lib devloop_pr_rest_slug . 2>/dev/null); rc=$?
check_eq "slug: no origin slug and gh cannot resolve one -> rc 1, nothing printed" "1:" "$rc:$out"
out=$(cd "$sl" && FAKE_GH_SLUG='not a slug' lib devloop_pr_rest_slug . 2>/dev/null); rc=$?
check_eq "slug: a resolved value that is not OWNER/REPO is refused" "1:" "$rc:$out"

# devloop_repo_normalize / the -R URL spellings (gh accepts http(s)://HOST/OWNER/REPO[.git])
out=$(lib devloop_repo_normalize https://github.com/o/r.git; lib devloop_repo_normalize http://github.com/o/r/; lib devloop_repo_normalize https://www.github.com/o/r; lib devloop_repo_normalize https://ghe.example.com/o/r.git; lib devloop_repo_normalize o/r; lib devloop_repo_normalize ghe.example.com/o/r | tr '\n' ' ')
check_eq "normalize: URL forms become [HOST/]OWNER/REPO, plain slugs are unchanged" "o/r o/r o/r ghe.example.com/o/r o/r ghe.example.com/o/r " "$(printf '%s ' $out)"
for bad in https://github.com/o/r/extra https://github.com/o/r/extra.git https://ghe.example.com/o/r/pull/7 https://github.com/o https://github.com/ https://github.com; do
    out=$(lib devloop_repo_normalize "$bad" 2>/dev/null); rc=$?
    check_eq "normalize: $bad (not exactly OWNER/REPO after the host) is refused" "1" "$rc"
    out=$(FAKE_GH_PULLS="$tmp/pulls-250.json" lib devloop_pr_rest_view "$bad" 7 .number 2>/dev/null); rc=$?
    check_eq "view: -R $bad is refused, nothing read" "1:" "$rc:$out"
done
out=$(lib devloop_repo_normalize https://github.com/o/r.git/ 2>/dev/null)
check_eq "normalize: a trailing .git and / are still fine" "o/r" "$out"
out=$(lib devloop_repo_normalize https://user@github.com/o/r 2>/dev/null); rc=$?
check_eq "normalize: a URL with userinfo is refused" "1" "$rc"
out=$(FAKE_GH_PULLS="$tmp/pulls-250.json" lib devloop_pr_rest_view https://github.com/o/r.git 7 .number 2>/dev/null)
check_eq "view: -R as an https URL is read like OWNER/REPO" "7" "$out"
out=$(FAKE_GH_PULLS="$tmp/pulls-250.json" lib devloop_pr_rest_view 'https://github.com/o/r;x' 7 .number 2>/dev/null); rc=$?
check_eq "view: a URL whose path is not OWNER/REPO is still refused" "1:" "$rc:$out"
# devloop_pr_rest_gh_slug: gh's own resolution only (origin never consulted), the host kept
out=$(cd "$sl" && git remote set-url origin https://github.com/fork-owner/proj.git && FAKE_GH_SLUG=parent/x lib devloop_pr_rest_gh_slug .)
check_eq "gh_slug: what gh resolves (the parent), not origin's slug" "parent/x" "$out"
out=$(cd "$sl" && FAKE_GH_SLUG=ent/proj FAKE_GH_HTMLURL=https://ghe.example.com/ent/proj lib devloop_pr_rest_gh_slug .)
check_eq "gh_slug: a non-github.com host is kept (HOST/OWNER/REPO)" "ghe.example.com/ent/proj" "$out"
out=$(cd "$sl" && FAKE_GH_NOSLUG=1 lib devloop_pr_rest_gh_slug . 2>/dev/null); rc=$?
check_eq "gh_slug: unresolvable -> rc 1, nothing printed" "1:" "$rc:$out"
git -C "$sl" remote set-url origin "$tmp/no-slug-origin.git"
out=$(cd "$sl" && FAKE_GH_SLUG=resolved/byGh FAKE_GH_HTMLURL=https://ghe.example.com/resolved/byGh lib devloop_pr_rest_slug .)
check_eq "slug: the gh fallback keeps a GHE host too" "ghe.example.com/resolved/byGh" "$out"
# devloop_pr_rest_checks: the REST twin of `gh pr checks --json bucket,name`
CSHA=0123456789abcdef0123456789abcdef01234567
jq -n -c '[{name: "build", status: "completed", conclusion: "failure"}, {name: "lint", status: "completed", conclusion: "success"}, {name: "slow", status: "in_progress", conclusion: null}, {name: "doc", status: "completed", conclusion: "skipped"}, {name: "x", status: "completed", conclusion: "cancelled"}, {name: "weird\nname", status: "completed", conclusion: "timed_out"}]' > "$tmp/cr.json"
jq -n -c '[{context: "ci/a", state: "success"}, {context: "ci/b", state: "pending"}, {context: "ci/c", state: "error"}]' > "$tmp/st.json"
out=$(FAKE_GH_CHECKRUNS="$tmp/cr.json" FAKE_GH_STATUSES="$tmp/st.json" lib devloop_pr_rest_checks o/r $CSHA | tr '\n' '|')
check_eq "checks: runs and statuses become '<bucket> <name>' rows (pass/fail/pending/skipping/cancel)" "fail build|pass lint|pending slow|skipping doc|cancel x|fail weird name|pass ci/a|pending ci/b|fail ci/c|" "$out"
out=$(lib devloop_pr_rest_checks o/r $CSHA); rc=$?
check_eq "checks: a commit with no checks is rc 0 and no rows" "0:" "$rc:$out"
out=$(FAKE_GH_CHECKS_FAIL=1 FAKE_GH_CHECKRUNS="$tmp/cr.json" lib devloop_pr_rest_checks o/r $CSHA 2>/dev/null); rc=$?
check_eq "checks: a failing read is rc != 0 and prints nothing" "1:" "$rc:$out"
jq -n -c '[range(0; 130) | {name: "c\(.)", status: "completed", conclusion: "success"}]' > "$tmp/cr130.json"
out=$(FAKE_GH_CHECKRUNS="$tmp/cr130.json" lib devloop_pr_rest_checks o/r $CSHA | grep -c .)
check_eq "checks: 130 check runs over two pages are all read" "130" "$out"
out=$(MAXINE_AGENTS_PR_MAXPAGES=1 FAKE_GH_CHECKRUNS="$tmp/cr130.json" lib devloop_pr_rest_checks o/r $CSHA 2>/dev/null); rc=$?
check_eq "checks: more runs than the page cap is rc != 0 (unavailable), the rows read so far still printed" "1:100" "$rc:$(printf '%s\n' "$out" | grep -c .)"
check_eq "checks: a bad sha is refused" "1" "$(lib devloop_pr_rest_checks o/r 'zz;1' >/dev/null 2>&1; echo $?)"
# repository reads
out=$(lib devloop_repo_rest_get o/r '.full_name + " " + (.has_issues | tostring) + " " + .default_branch')
check_eq "repo get: full_name, has_issues, default_branch from repos/o/r" "o/r true main" "$out"
out=$(FAKE_GH_REPO_FAIL=1 lib devloop_repo_rest_get o/r .has_issues 2>/dev/null); rc=$?
check_eq "repo get: a failed read prints nothing and fails" "1:" "$rc:$out"
out=$(lib devloop_repo_rest_get 'o/r;x' .has_issues 2>"$tmp/rg.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'refusing repo' "$tmp/rg.err"; }; report "repo get: a malformed repo is refused with a reason" $?
out=$(lib devloop_repo_rest_get o/r '' 2>/dev/null); rc=$?
check_eq "repo get: an empty filter is refused" "1:" "$rc:$out"
jq -n -c '[range(1; 131) | {name: "l\(.)"}]' > "$tmp/labels-130.json"
export FAKE_GH_LABELS="$tmp/labels-130.json"
out=$(lib devloop_repo_rest_labels o/r | grep -c .)
check_eq "labels: 130 labels over two pages are all read" "130" "$out"
out=$(lib devloop_repo_rest_labels o/r | sed -n '1p;101p;130p' | tr '\n' ' ')
check_eq "labels: in order, across the page boundary" "l1 l101 l130 " "$out"
out=$(FAKE_GH_FAILPAGE=2 lib devloop_repo_rest_labels o/r 2>/dev/null); rc=$?
check_eq "labels: a failing second page fails the whole read, nothing printed" "1:" "$rc:$out"
out=$(FAKE_GH_TRUNCATE=1 lib devloop_repo_rest_labels o/r 2>"$tmp/lb.err"); rc=$?
{ [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q 'incomplete REST labels page' "$tmp/lb.err"; }; report "labels: a truncated page fails the whole read (rc 1, nothing printed)" $?
out=$(MAXINE_AGENTS_PR_MAXPAGES=1 lib devloop_repo_rest_labels o/r 2>/dev/null); rc=$?
check_eq "labels: more labels than the page cap fails, never a short vocabulary" "1:" "$rc:$out"
printf '[]' > "$tmp/labels-0.json"
out=$(FAKE_GH_LABELS="$tmp/labels-0.json" lib devloop_repo_rest_labels o/r); rc=$?
check_eq "labels: a repository with no labels is rc 0 and empty" "0:" "$rc:$out"
out=$(lib devloop_repo_rest_labels 'bad repo' 2>/dev/null); rc=$?
check_eq "labels: a malformed repo is refused" "1:" "$rc:$out"
{ ! grep -q -e '--paginate' "$FAKE_GH_LOG" && ! grep -qE '^(repo|label) ' "$FAKE_GH_LOG"; }; report "slug/repo reads made no --paginate and no gh repo|label (GraphQL) call" $?
unset FAKE_GH_LABELS

# ---- 8. nothing above reached GraphQL or search ---------------------------------------------------
: > "$FAKE_GH_LOG"
"$pr" view o/r 4 .state >/dev/null 2>&1
lib devloop_pr_rest_find o/r open FIX1 5 .number >/dev/null 2>&1
lib devloop_pr_rest_branch o/r fix2 .number >/dev/null 2>&1
{ ! grep -q '^pr ' "$FAKE_GH_LOG" && ! grep -q 'search/' "$FAKE_GH_LOG" && ! grep -q -e '--paginate' "$FAKE_GH_LOG"; }; report "view, find and branch made no gh pr, no search/ and no --paginate call" $?
gh pr list --json number >/dev/null 2>"$tmp/refusal.err"; rc=$?
{ [ "$rc" -eq 9 ] && grep -q 'GraphQL refused' "$tmp/refusal.err"; }; report "stub: gh pr list is refused (exit 9)" $?
gh api search/issues >/dev/null 2>"$tmp/search.err"; rc=$?
{ [ "$rc" -ne 0 ] && grep -q 'bound to their configured repositories' "$tmp/search.err"; }; report "stub: search/ is refused like the cloud proxy" $?

if [ "$fail" -eq 0 ]; then
    echo "check-pr-rest: ok"
    exit 0
fi
echo "check-pr-rest: $fail check(s) FAILED" >&2
exit 1
