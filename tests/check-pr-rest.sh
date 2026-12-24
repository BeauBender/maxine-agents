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
#   9  the newest run of each check: who made it, which is newer, what a cut or refused read leaves standing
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
# ---- the newest run of each check ------------------------------------------------------------------
# A gh in front of the shared fake: it answers the head's list of workflow runs from $FAKE_GH_WFRUNS (a REST-shaped
# array; none = the shared fake's 404), and breaks the calls whose endpoint holds $FAKE_GH_BREAK, in the way
# $FAKE_GH_BREAK_HOW says: fail (the default), refuse, truncate, html or slow.
mkdir -p "${tmp:?}/wfbin"
cat > "${tmp:?}/wfbin/gh" <<'GHEOF'
#!/bin/bash
ep=""; q="."; pg=1; how=""
for a in "$@"; do case "$a" in repos/*) ep="$a" ;; esac; done
if [ -n "${FAKE_GH_BREAK:-}" ]; then case "$ep" in *"$FAKE_GH_BREAK"*) how="${FAKE_GH_BREAK_HOW:-fail}" ;; esac; fi
[ -z "$how" ] || [ "$how" = truncate ] || printf '%s\n' "$*" >> "$FAKE_GH_LOG"
case "$how" in
    fail) echo "gh: HTTP 502 (canned)" >&2; exit 1 ;;
    refuse) echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2; exit 1 ;;
    html) echo "<html>not json at all</html>"; exit 0 ;;
    slow) sleep 60; exit 0 ;;
esac
if [ "$how" = truncate ]; then FAKE_GH_BREAK="" "$0" "$@" | sed '$d'; exit 0; fi
case "$ep" in
    repos/*/*/actions/runs\?*) [ -n "${FAKE_GH_WFRUNS:-}" ] || exec "$FAKE_GH_SHARED" "$@" ;;
    *) exec "$FAKE_GH_SHARED" "$@" ;;
esac
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
while [ $# -gt 0 ]; do case "$1" in --jq) q="$2"; shift ;; esac; shift; done
case "$ep" in *"&page="*) pg="${ep##*&page=}" ;; esac
jq -c --argjson pg "$pg" '{workflow_runs: .[(($pg - 1) * 100):($pg * 100)]}' "$FAKE_GH_WFRUNS" | jq -r "$q"
GHEOF
chmod +x "${tmp:?}/wfbin/gh"
# run <id> <suite> <name> <status> <conclusion|-> <started_at|-> [app-id] -- one check run, a job of workflow run 5000 + suite
run() {
    jq -n -c --argjson id "$1" --argjson s "$2" --arg n "$3" --arg st "$4" --arg c "$5" --arg t "$6" --argjson a "${7:-15368}" \
        '{id: $id, name: $n, status: $st, conclusion: (if $c == "-" then null else $c end), started_at: (if $t == "-" then null else $t end), app: {id: $a}, check_suite: {id: $s},
          details_url: "https://github.com/o/r/actions/runs/\(5000 + $s)/job/\($id)"}'
}
# wf <suite> <workflow> [event] [head-branch] [head-repository] [run-number] -- workflow run 5000 + suite
wf() {
    jq -n -c --argjson s "$1" --argjson w "$2" --arg e "${3:-pull_request}" --arg b "${4:-lane}" --arg r "${5:-o/r}" --argjson n "${6:-$1}" \
        '{check_suite_id: $s, id: (5000 + $s), run_number: $n, workflow_id: $w, event: $e, head_branch: $b, head_repository: {full_name: $r}}'
}
# prs <name> <"number state head-branch [fork]">... -- the pull request list of the fake in the file <name>
prs() {
    pf="${tmp:?}/prs-$1"; shift
    for p in "$@"; do
        # shellcheck disable=SC2086 # the words of one pull request
        set -- $p; mk_rest_pr "$1" t "$3" main bob "$2" "${4:-}"
    done | jq -s -c . > "$pf"
}
# newest <run-json-lines> <workflow-run-json-lines|-> [pull-request-list] [lib-root] -- "<rc>:<rows joined by |>" for a head with these runs
newest() {
    printf '%s\n' "$1" | jq -s -c . > "${tmp:?}/nr.json"
    if [ "$2" = - ]; then wfr=""; else printf '%s\n' "$2" | jq -s -c . > "${tmp:?}/nw.json"; wfr="$tmp/nw.json"; fi
    : > "$FAKE_GH_LOG"
    nout=$(PATH="$tmp/wfbin:$PATH" FAKE_GH_SHARED="$bin/gh" FAKE_GH_CHECKRUNS="$tmp/nr.json" FAKE_GH_WFRUNS="$wfr" FAKE_GH_PULLS="$tmp/prs-${3:-one}" \
        /bin/bash -c '. "$1/lib/gh-pr-rest.sh" && devloop_pr_rest_checks "$3" "$2"' _ "${4:-$plugin_root}" $CSHA "${NEWEST_REPO:-o/r}" 2>"$tmp/nr.err")
    nrc=$?
    printf '%s:%s' "$nrc" "$(printf '%s' "$nout" | tr '\n' '|')"
}
# calls [endpoint-start] -- how many calls the last newest made, all or those of one endpoint
calls() { grep -c "^api .*repos/o/r/${1:-}" "$FAKE_GH_LOG" || true; }
prs one "1 open lane"
prs two "1 open lane" "2 open lane"
prs closed "1 open lane" "2 closed lane"
prs none "3 open other"
prs twins "1 open lane" "2 open lane2"
prs forks "1 open lane" "2 open lane fork"
prs fork "2 open lane fork"
prs mixed "1 open lane" "2 open lane2" "3 closed lane2"
T1=2026-12-04T10:00:00Z; T2=2026-12-04T10:05:00Z; T3=2026-12-04T10:10:00Z
same="$(wf 1 7)$nl$(wf 2 7)$nl$(wf 3 7)"      # suites 1, 2 and 3 are runs 1, 2 and 3 of one workflow for one pull request
old_cancel=$(run 100 1 v completed cancelled $T1)
old_fail=$(run 100 1 v completed failure $T1)
old_going=$(run 100 1 v in_progress - $T1)
new_pass=$(run 200 2 v completed success $T2)
both="0:cancel v|pass v"

check_eq "newest: a cancelled run and a later successful one of the same check count as passed" "0:pass v" "$(newest "$old_cancel$nl$new_pass" "$same")"
check_eq "newest: a failed run and a later successful one count as passed" "0:pass v" "$(newest "$old_fail$nl$new_pass" "$same")"
check_eq "newest: the same for pull_request_target" "0:pass v" "$(newest "$old_fail$nl$new_pass" "$(wf 1 7 pull_request_target)$nl$(wf 2 7 pull_request_target)")"
check_eq "newest: of three runs only the last one counts" "0:pass v" "$(newest "$old_cancel$nl$(run 200 2 v completed failure $T2)$nl$(run 300 3 v completed success $T3)" "$same")"
check_eq "newest: a cancelled run that is the newest is red" "0:pass v|cancel v" "$(newest "$(run 100 1 v completed success $T1)$nl$(run 200 2 v completed cancelled $T2)" "$same")"
check_eq "newest: a failed run that is the newest is red, the cancelled one before it is gone" "0:fail v" "$(newest "$old_cancel$nl$(run 200 2 v completed failure $T2)" "$same")"
check_eq "newest: a newest run that is still going is pending, whatever the older one said" "0:pending v" "$(newest "$old_fail$nl$(run 200 2 v in_progress - $T2)" "$same")"
check_eq "newest: a queued newest run is pending (GitHub gives it the time it was queued)" "0:pending v" "$(newest "$old_cancel$nl$(run 200 2 v queued - $T2)" "$same")"
unbegun="$old_cancel$nl$(run 200 2 v queued - -)"
check_eq "newest: a queued newest run without a start time is pending too" "0:pending v" "$(newest "$unbegun" "$same")"
check_eq "newest: an older run still going gives way to a newer finished one" "0:pass v" "$(newest "$old_going$nl$new_pass" "$same")"
check_eq "newest: an older run still queued has no start to compare, so it counts" "0:pending v|pass v" "$(newest "$(run 100 1 v queued - $T1)$nl$new_pass" "$same")"
skipped="$old_fail$nl$(run 200 2 v completed skipped $T2)"
check_eq "newest: a later skipped run judged nothing and hides no failure" "0:fail v|skipping v" "$(newest "$skipped" "$same")"

# the pull request, the branch and the repository a run was for
check_eq "head: two pull requests on one head, the older run red: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$same" two)"
check_eq "head: two pull requests on one head, the older run still going: both count" "0:pending v|pass v" "$(newest "$old_going$nl$new_pass" "$same" two)"
# the same once no file can be written after the workflow runs are read: bash 3.2 keeps a here-string in a temporary file
no_file='s/^    runs="\$acc"$/&; trap "" XFSZ; ulimit -f 0/'
mkdir -p "${tmp:?}/nofile/lib" && cp "$plugin_root"/lib/*.sh "$tmp/nofile/lib/" && sed "$no_file" "$plugin_root/lib/gh-pr-rest.sh" > "${tmp:?}/nofile/lib/gh-pr-rest.sh"
check_eq "head: two pull requests on one head, and the loop that asks for them gets no input: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$same" two "$tmp/nofile")"
check_eq "head: two pull requests, one of them closed, the older run red: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$same" closed)"
check_eq "head: two pull requests, one of them closed, the older run still going: both count" "0:pending v|pass v" "$(newest "$old_going$nl$new_pass" "$same" closed)"
check_eq "head: no pull request is listed for the head: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$same" none)"
branches="$(wf 1 7)$nl$(wf 2 7 pull_request lane2)"
check_eq "head: pull requests from two branches on one commit: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$branches" twins)"
repos="$(wf 1 7)$nl$(wf 2 7 pull_request lane mallory/r)"
check_eq "head: pull requests from two repositories with one branch name: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$repos" forks)"
fork="$(wf 1 7 pull_request lane mallory/r)$nl$(wf 2 7 pull_request lane mallory/r)"
check_eq "head: a fork's only pull request: the newest run counts" "0:pass v" "$(newest "$old_fail$nl$new_pass" "$fork" fork)"
check_eq "head: and its list is asked for by the fork's owner, open and closed" 1 "$(calls 'pulls?state=all&head=mallory%3Alane&per_page=100&page=1 ')"
slash="$(wf 1 7 pull_request feat/x-1)$nl$(wf 2 7 pull_request feat/x-1)"; prs slash "1 open feat/x-1"
check_eq "head: a branch name with a slash is found" "0:pass v" "$(newest "$old_fail$nl$new_pass" "$slash" slash)"
heads2="$(wf 1 7)$nl$(wf 2 7)$nl$(wf 3 8 pull_request lane2)$nl$(wf 4 8 pull_request lane2)"
two_heads="$old_cancel$nl$new_pass$nl$(run 300 3 w completed failure $T1)$nl$(run 400 4 w completed success $T2)"
check_eq "head: replaced runs of two heads with one pull request each: the newest run of each counts" "0:pass v|pass w" "$(newest "$two_heads" "$heads2" twins)"
check_eq "head: one of the two heads has two pull requests: every run of the commit counts" "0:cancel v|pass v|fail w|pass w" "$(newest "$two_heads" "$heads2" mixed)"
for ev in push workflow_dispatch repository_dispatch issue_comment merge_group schedule workflow_run dynamic; do
    check_eq "event: two runs for $ev: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$(wf 1 7 $ev)$nl$(wf 2 7 $ev)")"
done
check_eq "event: one commit pushed to two branches: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$new_pass" "$(wf 1 7 push main)$nl$(wf 2 7 push release)")"

# the producer: app, workflow and event, and the workflow run that the job names
apps="$old_cancel$nl$(run 200 2 v completed success $T2 99)"
check_eq "producer: a red check is not hidden by a later green one of another app" "$both" "$(newest "$apps" "$same")"
flows="$(wf 1 7)$nl$(wf 2 8)"
check_eq "producer: nor by one of another workflow of the same app" "$both" "$(newest "$old_cancel$nl$new_pass" "$flows")"
events="$(wf 1 7 pull_request)$nl$(wf 2 7 pull_request_target)"
check_eq "producer: nor by a run of the same workflow for another event" "$both" "$(newest "$old_cancel$nl$new_pass" "$events")"
check_eq "producer: a workflow run that is not in the list: both count" "$both" "$(newest "$old_cancel$nl$new_pass" "$(wf 2 7)")"
check_eq "producer: a workflow run listed twice with two workflows: both count" "$both" "$(newest "$old_cancel$nl$new_pass" "$same$nl$(wf 1 8)$nl$(wf 1 7)")"
check_eq "producer: a workflow run listed twice alike is one" "0:pass v" "$(newest "$old_cancel$nl$new_pass" "$same$nl$(wf 1 7)")"
for miss in 'del(.check_suite_id)' 'del(.id)' 'del(.run_number)' '.run_number = "1"' 'del(.workflow_id)' 'del(.event)' '.event = "pull_request\nx"' 'del(.head_repository)' '.head_repository = "o/r"' \
    '.head_repository.full_name = "r"' '.head_branch = null' '.head_branch = "a b"' '.head_branch = "lane\t"'; do
    check_eq "producer: workflow runs with $miss: both count, rc 0" "$both" "$(newest "$old_cancel$nl$new_pass" "$(printf '%s\n' "$same" | jq -c "$miss")")"
done
for miss in '.app = null' 'del(.check_suite)' '.check_suite = "x"' '.app = {id: "15368"}' 'del(.id)' '.id = 1.5' '.status = null'; do
    r=$(newest "$(printf '%s' "$old_cancel" | jq -c "$miss")$nl$new_pass" "$same")
    case "$miss" in .status*) want="0:pending v|pass v" ;; *) want="$both" ;; esac
    check_eq "producer: a run with $miss: both count" "$want" "$r"
done
# a check that a script made through the API sits in a suite of another workflow; only a job's own address says whose it is
api_made=$(printf '%s' "$old_cancel" | jq -c '.details_url = "https://github.com/o/r/runs/100"')
check_eq "address: a check made through the API counts, whatever workflow its suite belongs to" "$both" "$(newest "$api_made$nl$new_pass" "$same")"
for u in 'null' '""' '5' '"https://example.com/o/r/actions/runs/5001/job/100"' '"http://github.com/o/r/actions/runs/5001/job/100"' '"https://githubxcom/o/r/actions/runs/5001/job/100"' \
    '"https://github.com/o/r/actions/runs/5001/job/100?pr=1"' '"https://github.com/o/r/actions/runs/5001/job/100\n"' '"x https://github.com/o/r/actions/runs/5001/job/100"' \
    '"https://github.com/o/r/actions/runs/5001"' '"https://github.com/o/r/actions/runs/05001/job/100"'; do
    check_eq "address: $u names no job: both count" "$both" "$(newest "$(printf '%s' "$old_cancel" | jq -c ".details_url = $u")$nl$new_pass" "$same")"
done
other_job=$(printf '%s' "$old_cancel" | jq -c '.details_url = "https://github.com/o/r/actions/runs/5001/job/101"')
check_eq "address: the address of another job (the one that made the check): both count" "$both" "$(newest "$other_job$nl$new_pass" "$same")"
other_suite=$(printf '%s' "$old_cancel" | jq -c '.check_suite.id = 9')
check_eq "address: a workflow run of another suite: both count" "$both" "$(newest "$other_suite$nl$new_pass" "$same")"
ghe=$(printf '%s\n' "$old_cancel$nl$new_pass" | jq -c '.details_url |= sub("github.com"; "ghe.example.com")')
check_eq "address: on another host the jobs of that host count as jobs" "0:pass v" "$(NEWEST_REPO=ghe.example.com/o/r newest "$ghe" "$same")"
check_eq "address: and those of github.com do not" "$both" "$(NEWEST_REPO=ghe.example.com/o/r newest "$old_cancel$nl$new_pass" "$same")"

# the two extra reads: refused, failed, cut, malformed or slow, and every run counts with the rc of the checks
check_eq "reads: the workflow-run list is not served: both count, rc 0" "$both" "$(newest "$old_cancel$nl$new_pass" -)"
for what in actions/runs pulls; do
    for how in refuse fail truncate html; do
        check_eq "reads: $what, $how: both count, rc 0" "$both" "$(FAKE_GH_BREAK="o/r/$what" FAKE_GH_BREAK_HOW=$how newest "$old_cancel$nl$new_pass" "$same")"
        grep -q 'every run of a repeated check counts' "$tmp/nr.err"; report "reads: $what, $how: said on stderr" $?
    done
    check_eq "reads: $what slower than the deadline: both count, rc 0" "$both" "$(MAXINE_AGENTS_PR_TIMEOUT=8 FAKE_GH_BREAK="o/r/$what" FAKE_GH_BREAK_HOW=slow newest "$old_cancel$nl$new_pass" "$same")"
done
many=$(jq -n -c 'range(1; 131) | {check_suite_id: ., id: (5000 + .), run_number: ., workflow_id: 7, event: "pull_request", head_branch: "lane", head_repository: {full_name: "o/r"}}')
check_eq "reads: a workflow run on the second page is found" "0:pass v" "$(newest "$old_cancel$nl$(run 200 130 v completed success $T2)" "$many")"
check_eq "reads: a workflow-run list cut off at the page cap: both count, rc 0" "$both" "$(MAXINE_AGENTS_PR_MAXPAGES=1 newest "$old_cancel$nl$new_pass" "$many")"

# the order: a newer workflow run AND a higher id AND a later start
again="$(run 200 2 v completed failure $T2)$nl$(run 300 1 v completed success $T3)"
check_eq "order: an older workflow run started again does not hide the failure of the newer one" "0:fail v|pass v" "$(newest "$again" "$same")"
check_eq "order: nor does one that is still going" "0:fail v|pending v" "$(newest "$(run 200 2 v completed failure $T2)$nl$(run 300 1 v in_progress - $T3)" "$same")"
alike="$(wf 1 7)$nl$(wf 2 7 pull_request lane o/r 1)"
check_eq "order: equal run numbers: both count" "0:pass v|cancel v" "$(newest "$new_pass$nl$old_cancel" "$alike")"
equal_start="$old_cancel$nl$(run 200 2 v completed success $T1)"
check_eq "order: equal start times: both count" "$both" "$(newest "$equal_start" "$same")"
equal_id="$old_cancel$nl$(run 100 2 v completed success $T2)"
check_eq "order: equal ids: both count" "$both" "$(newest "$equal_id" "$same")"
check_eq "order: a job a re-run carried over (new id, old start) does not hide a later failure" "0:fail v|pass v" "$(newest "$(run 200 2 v completed failure $T2)$nl$(run 300 1 v completed success $T1)" "$same")"
check_eq "order: a newer workflow run whose job has the lower id: both count" "0:fail v|pass v" "$(newest "$(run 200 1 v completed failure $T1)$nl$(run 100 2 v completed success $T2)" "$same")"
check_eq "order: a newer workflow run whose job started earlier: both count" "0:fail v|pass v" "$(newest "$(run 100 1 v completed failure $T2)$nl$(run 200 2 v completed success $T1)" "$same")"
for bad in - "" "2026-12-04 10:00:00" "2026-12-04T10:00:00+09:00" "0001-01-01T00:00:00Z" "$T1$nl"; do
    check_eq "order: a finished run whose start is '$(printf '%s' "$bad" | tr '\n' '~')': both count" "$both" "$(newest "$(run 100 1 v completed cancelled "$bad")$nl$new_pass" "$same")"
done
check_eq "order: one workflow run that lists a name twice has two jobs of that name: both count" "0:fail v|pass v" "$(newest "$old_fail$nl$(run 200 1 v completed success $T2)" "$same")"
twice="$old_fail$nl$(run 101 1 v completed success $T1)$nl$new_pass"
check_eq "order: and a newer run that lists only one of them so far does not say which: all count" "0:fail v|pass v|pass v" "$(newest "$twice" "$same")"

# listing order and pages
check_eq "listing: the newest run listed first gives the same answer" "0:pass v" "$(newest "$new_pass$nl$old_cancel" "$same")"
check_eq "listing: a red newest run listed first stays red" "$both" "$(newest "$(run 200 2 v completed cancelled $T2)$nl$(run 100 1 v completed success $T1)" "$same")"
fill=$(jq -n -c 'range(0; 120) | {id: (1000 + .), name: "f\(.)", status: "completed", conclusion: "success", started_at: "2026-12-04T10:00:00Z", app: {id: 15368}, check_suite: {id: 3}}')
for ends in "$old_cancel|$new_pass" "$new_pass|$old_cancel"; do
    r=$(newest "${ends%%|*}$nl$fill$nl${ends##*|}" "$same")
    check_eq "listing: the two runs on different pages, $(printf '%s' "${ends%%|*}" | jq -r .conclusion) first: one row each check, none red" "121:0" "$(printf '%s' "$r" | tr '|' '\n' | grep -c .):$(printf '%s' "$r" | tr '|' '\n' | grep -c 'cancel' || true)"
done

# a cut read of the checks drops nothing
cut="$old_cancel$nl$new_pass$nl$fill"
check_eq "cut: a failed second page of check runs drops nothing, rc 1" "1:cancel v|pass v" "$(FAKE_GH_BREAK='check-runs?per_page=100&page=2' newest "$cut" "$same" | cut -d'|' -f1-2)"
check_eq "cut: and asks for neither workflow runs nor pull requests" 0:0 "$(calls actions/runs):$(calls pulls)"
check_eq "cut: a failed read of the statuses drops nothing, rc 1" "1:cancel v|pass v" "$(FAKE_GH_BREAK=/status newest "$old_cancel$nl$new_pass" "$same")"

# an awk that fails or loses lines loses no row, and the rc stays that of the read
real_awk=$(command -v awk)
mkdir -p "${tmp:?}/awkbin"
cat > "${tmp:?}/awkbin/awk" <<'AWKEOF'
#!/bin/bash
case "$FAKE_AWK:$*" in
    dead:*) exit 127 ;;
    ask-only:*mode=ask*) exit 0 ;;
    ask-only:*) exit 2 ;;
    no-end:*mode=rows*) "$REAL_AWK" "$@" | sed '$d'; exit 0 ;;
    no-first:*mode=rows*) "$REAL_AWK" "$@" | sed 1d; exit 0 ;;
    nothing:*mode=rows*) exit 0 ;;
    killed:*mode=rows*) "$REAL_AWK" "$@"; exit 137 ;;
esac
exec "$REAL_AWK" "$@"
AWKEOF
chmod +x "${tmp:?}/awkbin/awk"
three="$old_cancel$nl$new_pass$nl$(run 201 2 w completed success $T2)"
check_eq "awk: the stand-in that breaks nothing gives the filtered rows" "0:pass v|pass w" "$(PATH="$tmp/awkbin:$PATH" REAL_AWK="$real_awk" FAKE_AWK=whole newest "$three" "$same")"
for how in dead ask-only no-end no-first nothing killed; do
    check_eq "awk: $how: every row as it was read, rc 0" "0:cancel v|pass v|pass w" "$(PATH="$tmp/awkbin:$PATH" REAL_AWK="$real_awk" FAKE_AWK=$how newest "$three" "$same")"
done

# a status and a check run of one name are two checks
printf '[{"context": "v", "state": "failure"}]' > "${tmp:?}/nst.json"
check_eq "status: a red status is not hidden by a green check run of its name" "0:pass v|fail v" "$(FAKE_GH_STATUSES="$tmp/nst.json" newest "$new_pass" "$same")"
printf '[{"context": "v", "state": "success"}]' > "${tmp:?}/nst.json"
check_eq "status: a red check run is not hidden by a green status of its name" "$both" "$(FAKE_GH_STATUSES="$tmp/nst.json" newest "$old_cancel" "$same")"

# an extra read is made only while it can change the answer: "<all calls>:<workflow runs>:<pull requests>"
counted() { newest "$@" >/dev/null; printf '%s:%s:%s' "$(calls)" "$(calls 'actions/runs?')" "$(calls 'pulls?')"; }
check_eq "calls: no repeated name: the two reads of the checks" 2:0:0 "$(counted "$old_cancel$nl$(run 200 2 w completed success $T2)" "$same")"
check_eq "calls: a repeated name with green runs only: the same two" 2:0:0 "$(counted "$(run 100 1 v completed success $T1)$nl$new_pass" "$same")"
check_eq "calls: a red run that is the newest of its name: the same two" 2:0:0 "$(counted "$(run 100 1 v completed success $T1)$nl$(run 200 2 v completed failure $T2)" "$same")"
check_eq "calls: a red run whose name two workflows share: one more, no pull requests" 3:1:0 "$(counted "$old_cancel$nl$new_pass" "$flows")"
check_eq "calls: a red run that a newer one replaced: two more" 4:1:1 "$(counted "$old_cancel$nl$new_pass" "$same")"
check_eq "calls: the workflow runs are those of this head" 1 "$(calls "actions/runs?head_sha=$CSHA&per_page=100&page=1 ")"
check_eq "calls: two replaced runs of one head ask for its pull requests once" 4:1:1 "$(counted "$old_cancel$nl$new_pass$nl$(run 101 1 w completed cancelled $T1)$nl$(run 201 2 w completed success $T2)" "$same")"

# names are data
long=$(printf '%05000d' 0)
check_eq "names: a tab and a blank print alike but are two names" "0:cancel a b|pass a b" "$(newest "$(run 100 1 "$(printf 'a\tb')" completed cancelled $T1)$nl$(run 200 2 'a b' completed success $T2)" "$same")"
check_eq "names: a name of control characters is compared as it is" "0:pass x  y" "$(newest "$(run 100 1 "$(printf 'x\n\ty')" completed cancelled $T1)$nl$(run 200 2 "$(printf 'x\n\ty')" completed success $T2)" "$same")"
check_eq "names: names that look like a bucket" "0:pass fail v|cancel pass" "$(newest "$(run 100 1 'fail v' completed cancelled $T1)$nl$(run 200 2 'fail v' completed success $T2)$nl$(run 201 2 pass completed cancelled $T2)" "$same")"
check_eq "names: an empty name names no check: both count" "0:cancel |pass " "$(newest "$(run 100 1 '' completed cancelled $T1)$nl$(run 200 2 '' completed success $T2)" "$same")"
check_eq "names: a 5000-character name is compared to its end" "0:cancel ${long}a|pass ${long}b" "$(newest "$(run 100 1 "${long}a" completed cancelled $T1)$nl$(run 200 2 "${long}b" completed success $T2)" "$same")"
check_eq "names: and replaced when it is the same" "0:pass ${long}a" "$(newest "$(run 100 1 "${long}a" completed cancelled $T1)$nl$(run 200 2 "${long}a" completed success $T2)" "$same")"

# mutants: a copy of the library with one decision changed must answer a row above wrongly
# mutant <name> <sed-expression> <right> <wrong> <runs> <workflow-runs> [pull-request-list]
mutant() {
    m="${tmp:?}/m-$1"
    mkdir -p "$m/lib" && cp "$plugin_root"/lib/*.sh "$m/lib/" && sed "$2" "$plugin_root/lib/gh-pr-rest.sh" > "$m/lib/gh-pr-rest.sh"
    ! cmp -s "$plugin_root/lib/gh-pr-rest.sh" "$m/lib/gh-pr-rest.sh" && /bin/bash -n "$m/lib/gh-pr-rest.sh"
    report "mutant $1: the edit applies" $?
    check_eq "mutant $1: the library is right" "$3" "$(newest "$5" "$6" "${7:-one}")"
    check_eq "mutant $1: the copy is wrong" "$4" "$(newest "$5" "$6" "${7:-one}" "$m")"
}
fp="$old_fail$nl$new_pass"; hidden="0:pass v"; shown="0:fail v|pass v"
key='app\[i\] FS r\[4\] FS r\[5\] FS head\[i\] FS name\[i\]'
mutant names-only "s/$key/name[i]/" "$shown" "$hidden" "$fp" "$flows"
mutant no-app "s/$key/r[4] FS r[5] FS head[i] FS name[i]/; s/key\[i\] = app\[i\] FS name\[i\]/key[i] = name[i]/" "$both" "$hidden" "$apps" "$same"
mutant no-workflow "s/$key/app[i] FS r[5] FS head[i] FS name[i]/" "$shown" "$hidden" "$fp" "$flows"
mutant no-event "s/$key/app[i] FS r[4] FS head[i] FS name[i]/" "$shown" "$hidden" "$fp" "$events"
mutant no-head-repository "s/$key/app[i] FS r[4] FS r[5] FS r[7] FS name[i]/" "$shown" "$hidden" "$fp" "$repos" one
mutant no-head-branch "s/$key/app[i] FS r[4] FS r[5] FS r[6] FS name[i]/" "$shown" "$hidden" "$fp" "$branches" twins
mutant any-event '/r\[5\] != "pull_request" &&/d' "$shown" "$hidden" "$fp" "$(wf 1 7 workflow_dispatch)$nl$(wf 2 7 workflow_dispatch)"
mutant any-number-of-pull-requests '/^        \[ "\$acc" = /d' "$shown" "$hidden" "$fp" "$same" two
if /bin/bash -c 'trap "" XFSZ; ulimit -f 0; read -r x <<< a' 2>/dev/null; then
    echo "ok - mutant heads-loop-that-did-not-run: skipped (this bash needs no file for a here-string)"
else
    mutant heads-loop-that-did-not-run "$no_file"'; s/ <<< "\$heads" || return 1$/ <<< "$heads"/' "$shown" "$hidden" "$fp" "$same" two
fi
mutant open-pull-requests-only 's/pulls?state=all/pulls?state=open/' "$shown" "$hidden" "$fp" "$same" closed
mutant order-by-id 's/number\[i\] = r\[3\] + 0/number[i] = id[i]/' "$shown" "$hidden" "$again" "$same"
mutant equal-run-numbers 's/number\[t\] > number\[i\]/number[t] >= number[i]/' "0:pass v|cancel v" "$hidden" "$new_pass$nl$old_cancel" "$alike"
mutant equal-ids 's/> id\[i\]/>= id[i]/g' "$both" "$hidden" "$equal_id" "$same"
mutant equal-starts 's/> start\[i\]/>= start[i]/g' "$both" "$hidden" "$equal_start" "$same"
mutant keep-the-oldest 's/number\[i\] > number\[top/number[i] < number[top/; s/\([a-z]*\[[a-z]\]\) > \([a-z]*\[i\]\)/\1 < \2/g' "$hidden" "$both" "$old_cancel$nl$new_pass" "$same"
mutant skipped-counts 's/ && \$8 !~ [^)]*)/)/' "0:fail v|skipping v" "0:skipping v" "$skipped" "$same"
mutant no-mark-for-a-run-not-begun 's/(\$6 == "0") ? "~" : \$5/$5/' "0:pending v" "0:cancel v|pending v" "$unbegun" "$same"
mutant two-jobs-of-one-name 's/ || jobs\[suite\[i\] FS name\[i\]\] > 1//' "0:fail v|pass v|pass v" "0:pass v|pass v" "$twice" "$same"
mutant any-job-address 's/ and \.job == \$id//' "$both" "$hidden" "$other_job$nl$new_pass" "$same"
mutant any-suite 's/r\[1\] != suite\[i\] || //' "$both" "$hidden" "$other_suite$nl$new_pass" "$same"
# the question whether to read at all must be broader than the decision: the highest id of the name may be another workflow's
broad="$(run 100 1 v completed failure $T2)$nl$(run 200 2 v completed success $T3)$nl$(run 300 3 v completed success $T1)"
mutant asks-too-little 's/if (start\[i\] > topstart\[k\]) topstart\[k\] = start\[i\]/if (id[i] == topid[k]) topstart[k] = start[i]/' "0:pass v|pass v" "0:fail v|pass v|pass v" "$broad" "$(wf 1 7)$nl$(wf 2 7)$nl$(wf 3 8)"
export FAKE_GH_BREAK=/status
mutant filters-after-a-cut 's/\[ "\$rc" -eq 0 \] && kept=/kept=/' "1:cancel v|pass v" "1:pass v" "$old_cancel$nl$new_pass" "$same"
unset FAKE_GH_BREAK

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
