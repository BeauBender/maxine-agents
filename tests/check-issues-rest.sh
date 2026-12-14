#!/bin/bash
# tests/check-issues-rest.sh -- LOOP209: every Issues READ in the dev-loop scripts rides REST.
#
# A Claude Code cloud session refuses GraphQL ("403 ... GitHub GraphQL is not available from Claude
# Code sessions; use the REST API"), and `gh issue list|view` are GraphQL. kanban-issues-lib.sh's
# _issues_rest_list / _issues_rest_view read `gh api repos/<repo>/issues` instead.
#
# The gh on PATH here (tests/lib/fake-gh-rest.sh) answers ONLY `gh api repos/...` from fixture JSON
# in the REST shape (a pull_request entry the reads must drop, a 230-row three-page closed list) and
# exits 9 "GraphQL refused" for any `gh issue ...` / `gh pr ...`. With kanban.source: issues:
#   1  the helpers: row shape, PR dropped, label filter, limit counted in rows, paging, a 404
#   2  claim-card.sh ready   3  kanban.sh show   4  swarm-scheduler.sh stacks / cards / lint
#   5  kanban-groom.sh       6  kanban-board.sh  7  promote-card.sh's dedup read, adopt-scan.sh's two reads
#   8  the audit and the id enumeration (file-card.sh's mint safety)
#   9  no GraphQL call was made by any of it, and --paginate never was
#  10  the grep guard: no `gh issue list` / `gh issue view` on an executable line of
#      plugins/maxine-agents/scripts, hooks, lib or lib/gh-shim (comments and readiness-apply.sh's generated prose
#      excepted); LOOP210 adds `gh pr list` / `gh pr view` (the PR reads ride REST too, see
#      tests/check-pr-rest.sh), with the merge-path debt listed below, and the same for the snippets in
#      commands/*.md (a line that says why the command is NOT used -- it names GraphQL -- is prose)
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
. "$script_dir/lib/fixture-repo.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/fake-gh-rest.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-issues-rest.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
    # the stub gh evaluates --jq with a system jq (the scripts under test never do)
    echo "ok - check-issues-rest: skipped (no system jq to back the stub gh)"
    exit 0
fi

# ---- fixture: REST-shaped issues ------------------------------------------------------------------
# 1 FIX1 backlog (ready)      2 FIX2 backlog, depends FIX1 (dep-blocked)   3 FIX0 done (closed)
# 4 FIX3 backlog, depends FIX0 (ready)   5 a PULL REQUEST labeled id:PRX/state:backlog (must vanish)
# 6 FIX4 in-progress   7.. 230 closed fillers (three pages of closed rows with FIX0 at the far end)
json="$tmp/issues.json"
jq -n '
  def lbl(a): [a[] | {name: .}];
  [ {number: 1, title: "First card", body: "BODY-ONE\n\nsecond line", state: "open", labels: lbl(["id:FIX1","state:backlog","epic:alpha"])},
    {number: 2, title: "Second card", body: null, state: "open", labels: lbl(["id:FIX2","state:backlog","epic:alpha","depends:FIX1"])},
    {number: 4, title: "Third card", body: "b3", state: "open", labels: lbl(["id:FIX3","state:backlog","depends:FIX0"])},
    {number: 5, title: "A pull request", body: "pr", state: "open", pull_request: {url: "x"}, labels: lbl(["id:PRX","state:backlog"])},
    {number: 6, title: "In progress card", body: "b6", state: "open", labels: lbl(["id:FIX4","state:in-progress","epic:alpha"])}
  ]
  + [range(7; 230) | {number: ., title: ("filler " + tostring), body: "", state: "closed", labels: lbl(["state:done","id:OLD\(.)"])}]
  + [{number: 3, title: "Done card", body: "b0", state: "closed", labels: lbl(["id:FIX0","state:done"])}]
' > "$json"

bin="$tmp/bin"
make_fake_gh_rest "$bin"
export FAKE_GH_JSON="$json"
export FAKE_GH_LOG="$tmp/gh.log"
: > "$FAKE_GH_LOG"

root="$tmp/repo"
make_fixture_repo "$root" '{"enabled": true, "kanban": {"source": "issues", "repo": "o/r"}, "cardPrefixes": ["FIX"]}'
mkdir -p "$root/.claude"
unset KANBAN_ISSUES_REPO CLAIM_GH_REPO
export KANBAN_ROOT="$root"
export PATH="$bin:$PATH"

# in the repo, through the stub, with the libs sourced; argv after the dir is the command to run
inlib() {
    (cd "$root" && /bin/bash -c '. "$1/scripts/kanban-lib.sh" && . "$1/scripts/kanban-issues-lib.sh" && shift && "$@"' _ "$plugin_root" "$@")
}

# ---- 1. the helpers -------------------------------------------------------------------------------
out=$(inlib _issues_rest_list o/r open "" 100 '"\(.number) \(.state) \(.title) \([.labels[].name] | join(","))"')
check_eq "list: row shape (number, state upper-case, title, labels as {name}); the PR is dropped" \
    "1 OPEN First card id:FIX1,state:backlog,epic:alpha${nl}2 OPEN Second card id:FIX2,state:backlog,epic:alpha,depends:FIX1${nl}4 OPEN Third card id:FIX3,state:backlog,depends:FIX0${nl}6 OPEN In progress card id:FIX4,state:in-progress,epic:alpha" "$out"
out=$(inlib _issues_rest_list o/r open "state:backlog" 100 '.number' | tr '\n' ' ')
check_eq "list: the label filter (':' encoded as %3A) narrows on the server" "1 2 4 " "$out"
grep -q 'labels=state%3Abacklog' "$FAKE_GH_LOG"; report "list: the label reaches the URL percent-encoded" $?
out=$(inlib _issues_rest_list o/r closed "" 1000 '.number' | grep -c .)
check_eq "list: three pages of closed rows are all read (224 = 223 fillers + FIX0)" "224" "$out"
grep -q 'page=3' "$FAKE_GH_LOG"; report "list: the third page was requested" $?
out=$(inlib _issues_rest_list o/r closed "" 150 '.number' | grep -c .)
check_eq "list: --limit counts rows (150 of 224)" "150" "$out"
out=$(inlib _issues_rest_list o/r closed "" 3 '.number, .title' | grep -c .)
check_eq "list: the limit counts ROWS, not output lines (3 rows x 2 lines)" "6" "$out"
out=$(inlib _issues_rest_list o/r all "id:FIX0" 1 '.number')
check_eq "list: id lookup on the far page of a long closed list (limit 1)" "3" "$out"
out=$(inlib _issues_rest_list o/r open "" 10 'select(.number == 99) | .number')
check_eq "list: a filter that matches nothing prints nothing" "" "$out"
out=$(inlib _issues_rest_view o/r 1 '.body')
check_eq "view: the body, verbatim" "BODY-ONE${nl}${nl}second line" "$out"
out=$(inlib _issues_rest_view o/r 2 '"[" + .body + "]"')
check_eq "view: a null body reads as an empty string" "[]" "$out"
out=$(inlib _issues_rest_view o/r 1 '[.labels[].name] | join(",")')
check_eq "view: labels as {name}" "id:FIX1,state:backlog,epic:alpha" "$out"
out=$(inlib _issues_rest_view o/r 3 '.state')
check_eq "view: a closed issue is CLOSED" "CLOSED" "$out"
inlib _issues_rest_view o/r 777 '.number' >/dev/null 2>"$tmp/v404.err"; rc=$?
{ [ "$rc" -ne 0 ] && grep -q '404' "$tmp/v404.err"; }; report "view: a missing issue fails with gh's own message (rc $rc)" $?

# ---- 2. claim-card.sh ready -----------------------------------------------------------------------
out=$(cd "$root" && /bin/bash "$plugin_root/scripts/claim-card.sh" ready --source=issues 2>"$tmp/ready.err"); rc=$?
check_eq "ready: exit 0 with GraphQL refused" "0" "$rc"
check_eq "ready: lists the ready backlog cards (the PR's id:PRX never appears)" "FIX1${nl}FIX3" "$out"
grep -q 'drift' "$tmp/ready.err" && report "ready: no stale-cache drift warning (got: $(cat "$tmp/ready.err"))" 1 || report "ready: no stale-cache drift warning" 0

# ---- 3. kanban.sh show ----------------------------------------------------------------------------
out=$(cd "$root" && /bin/bash "$plugin_root/scripts/kanban.sh" show FIX1 --source=issues 2>&1); rc=$?
check_eq "show: the Issue body" "BODY-ONE${nl}${nl}second line" "$out"
out=$(cd "$root" && /bin/bash "$plugin_root/scripts/kanban.sh" show NOPE --source=issues 2>&1); rc=$?
{ [ "$rc" -ne 0 ] && case "$out" in *"no Issue found for id:NOPE"*) true ;; *) false ;; esac; }; report "show: an unknown id fails plainly (rc $rc: $out)" $?

# ---- 4. swarm-scheduler.sh ------------------------------------------------------------------------
sched="$plugin_root/scripts/swarm-scheduler.sh"
out=$(cd "$root" && /bin/bash "$sched" cards 2>&1)
check_eq "cards: every open id: Issue, one line each (PR skipped, epic first word, deps)" \
    "FIX1 alpha ${nl}FIX2 alpha FIX1${nl}FIX3 - FIX0${nl}FIX4 alpha " "$out"
out=$(cd "$root" && /bin/bash "$sched" stacks 2>&1)
check_eq "stacks: FIX1 -> FIX2 stack in epic alpha; FIX3 and FIX4 stand alone" "stack FIX1 FIX2${nl}single FIX3${nl}single FIX4" "$out"
out=$(cd "$root" && /bin/bash "$sched" lint 2>&1); rc=$?
check_eq "lint: exit 0 on the backlog (state:backlog only)" "0" "$rc"
case "$out" in *"3 card(s)"*) report "lint: counts the 3 backlog cards" 0 ;; *) report "lint: counts the 3 backlog cards (got [$out])" 1 ;; esac

# ---- 5. kanban-groom.sh ---------------------------------------------------------------------------
out=$(cd "$root" && /bin/bash "$plugin_root/scripts/kanban-groom.sh" 2>&1); rc=$?
check_eq "groom: exit 0 reading the backlog over REST" "0" "$rc"
case "$out" in *"GraphQL"*) report "groom: no GraphQL error in the output ($out)" 1 ;; *) report "groom: no GraphQL error in the output" 0 ;; esac

# ---- 6. the board ---------------------------------------------------------------------------------
: > "$FAKE_GH_LOG"
(cd "$root" && /bin/bash "$plugin_root/scripts/kanban-board.sh" --source=issues --output "$tmp/board.html") >/dev/null 2>"$tmp/board.err"; rc=$?
check_eq "board: exit 0" "0" "$rc"
for want in FIX1 FIX2 FIX3 FIX4 "Third card" "In progress card"; do
    grep -q "$want" "$tmp/board.html" 2>/dev/null; report "board: shows $want" $?
done
grep -q 'PRX' "$tmp/board.html" 2>/dev/null && report "board: the pull request is not a card" 1 || report "board: the pull request is not a card" 0
check_eq "board: one REST read per column (4 calls, closed column is a single page of 100 + 100 + 24 rows = 3)" "6" "$(grep -c . "$FAKE_GH_LOG")"

# ---- 7. promote-card.sh's dedup read, adopt-scan.sh's two reads ----------------------------------
out=$(inlib _issues_rest_list o/r all "" 200 'select(((.body // "") | contains("b3")) or ((.title // "") == "Third card")) | .number' 2>&1 | head -1)
check_eq "promote dedup shape: a streaming select over body/title returns the matching number" "4" "$out"
out=$(inlib _issues_rest_list o/r all "" 300 '.title' | grep -c .)
check_eq "adopt-scan title read: every title, PRs excluded, state all (228 = 4 cards + fillers + FIX0, PR dropped)" "228" "$out"
out=$(inlib _issues_rest_list o/r open "" 200 '"\(.number)\t\(.title)"' | head -1)
check_eq "adopt-scan open read: number TAB title" "1	First card" "$out"

# ---- 8. audit + id enumeration --------------------------------------------------------------------
out=$(inlib _issues_all_card_ids | sort | head -3 | tr '\n' ' ')
case "$out" in *FIX0*FIX1*) report "ids: every id: label over state all (head: $out)" 0 ;; *) report "ids: every id: label over state all (head: $out)" 1 ;; esac
inlib _issues_all_card_ids | grep -qx 'PRX' && report "ids: the PR's label is not an id" 1 || report "ids: the PR's label is not an id" 0
out=$(inlib issues_audit_dependency_labels 2>&1); rc=$?
check_eq "audit: runs clean over REST (rc 0)" "0" "$rc"
case "$out" in *"audit clean -- 4 open id-labeled issue(s)"*) report "audit: 4 open id-labeled issues checked" 0 ;; *) report "audit: 4 open id-labeled issues checked (got [$out])" 1 ;; esac
out=$(inlib _issues_labels_csv_for_id FIX3)
check_eq "labels csv for an id (view path)" "id:FIX3,state:backlog,depends:FIX0" "$out"

# ---- 8b. rework: argument validation, failure paths, framing -------------------------------------
# S1 -- the repo value reaches the API path only as OWNER/REPO; the label is encoded byte by byte
: > "$FAKE_GH_LOG"
for bad in 'o/r/../../orgs/x/members?x=' '{owner}/{repo}' 'o/..' '../r' 'o' 'o/r/s/t' 'o/r
x' ''; do
    inlib _issues_rest_list "$bad" open "" 5 '.number' >/dev/null 2>"$tmp/s1.err"; rc=$?
    { [ "$rc" -ne 0 ] && grep -q 'refusing repo' "$tmp/s1.err"; }; s1ok=$?
    s1shown=$(printf '%s' "$bad" | tr '\n' '|')
    report "S1 list: a bad repo is refused ($s1shown)" "$s1ok"
done
inlib _issues_rest_view 'o/r/../../x' 1 '.number' >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; report "S1 view: a bad repo is refused" $?
inlib _issues_rest_view o/r '1/../../x' '.number' >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; report "S1 view: a non-numeric issue number is refused" $?
inlib _issues_rest_list o/r 'open&per_page=1' "" 5 '.number' >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; report "S1 list: a state outside open|closed|all is refused" $?
check_eq "S1: no gh call was made by any refused read" "0" "$(grep -c . "$FAKE_GH_LOG")"
out=$(inlib _issues_urlenc "$(printf 'a,b=c;d"e\nf g:h/é')")
check_eq "S1: urlenc encodes every byte outside [A-Za-z0-9._~-] (, = ; \" newline space : / and UTF-8)" 'a%2Cb%3Dc%3Bd%22e%0Af%20g%3Ah%2F%C3%A9' "$out"

# [HOST/]OWNER/REPO: a GitHub Enterprise slug is split and sent as --hostname (as gh -R took it)
: > "$FAKE_GH_LOG"
out=$(inlib _issues_rest_list ghe.example.com/o/r open "" 5 '.number' | tr '\n' ' ')
check_eq "host form: the rows come back for ghe.example.com/o/r" "1 2 4 6 " "$out"
{ grep -q -e '^api --hostname ghe.example.com repos/o/r/issues?state=open' "$FAKE_GH_LOG" && ! grep -q 'repos/ghe' "$FAKE_GH_LOG"; }; hostok=$?
hostlog=$(head -c 120 "$FAKE_GH_LOG")
report "host form: the stub saw --hostname ghe.example.com and repos/o/r/issues (log: $hostlog)" "$hostok"
out=$(inlib _issues_rest_view ghe.example.com:8443/o/r 1 '.number')
check_eq "host form: a view takes the host (with a port) too" "1" "$out"
grep -q -e '--hostname ghe.example.com:8443 repos/o/r/issues/1' "$FAKE_GH_LOG"; report "host form: view sends --hostname ghe.example.com:8443" $?
: > "$FAKE_GH_LOG"
for bad in a/b/c/d /o/r h/o/ h//r ghe..example.com/o/r ghe_x.com/o/r -h.com/o/r h.com./o/r h.com:/o/r h.com:x/o/r h.com/../r h.com/o/. ; do
    inlib _issues_rest_list "$bad" open "" 5 '.number' >/dev/null 2>&1; rc=$?
    [ "$rc" -ne 0 ]; report "host form: '$bad' is refused" $?
done
check_eq "host form: no gh call for the refused slugs" "0" "$(grep -c . "$FAKE_GH_LOG")"

# S2 -- a clean-exit short or partial page fails the whole read
out=$(FAKE_GH_TRUNCATE=1 inlib _issues_rest_list o/r open "" 100 '.number' 2>"$tmp/s2.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'incomplete REST page' "$tmp/s2.err"; }; report "S2: a page missing its end marker refuses (rc $rc, stdout empty)" $?
rm -f "$root/.claude/.issues-ready-cache.tsv"
out=$(FAKE_GH_TRUNCATE=1 /bin/bash -c 'cd "$1" && /bin/bash "$2/scripts/claim-card.sh" ready --source=issues' _ "$root" "$plugin_root" 2>"$tmp/s2r.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'no cached snapshot' "$tmp/s2r.err"; }; report "S2: claim-card.sh ready decides on no partial list (rc $rc, no cache: fails loudly)" $?
# the header path
out=$(FAKE_GH_BADHEADER=1 inlib _issues_rest_list o/r open "" 100 '.number' 2>"$tmp/hdr.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'unexpected REST page header' "$tmp/hdr.err"; }; report "unexpected REST page header: refuses (rc $rc)" $?

# C3 -- a failing page 2 of the 224-row closed list: empty stdout, non-zero rc, gh's own message
out=$(FAKE_GH_FAILPAGE=2 inlib _issues_rest_list o/r closed "" 1000 '.number' 2>"$tmp/p2.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q '502' "$tmp/p2.err"; }; report "failing page 2: nothing on stdout, rc $rc, gh's message passed through" $?
# the page cap (ISSUES_REST_MAXPAGES=2 over 224 closed rows): strict refuses and prints nothing,
# partial prints what it read and warns, raw items are what the message counts
out=$(ISSUES_REST_MAXPAGES=2 inlib _issues_rest_list o/r closed "" 1000 '.number' 2>"$tmp/cap.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'raw items' "$tmp/cap.err" && grep -q 'refusing a truncated list' "$tmp/cap.err"; }; report "cap, strict: refuses a truncated list, stdout empty (rc $rc)" $?
out=$(ISSUES_REST_MAXPAGES=2 inlib _issues_rest_list o/r closed "" 1000 '.number' partial 2>"$tmp/cap2.err"); rc=$?
{ [ "$rc" -eq 3 ] && [ "$(printf '%s\n' "$out" | grep -c .)" = 200 ] && grep -q 'warning' "$tmp/cap2.err"; }; report "cap, partial: the 200 rows read come back with a stderr warning and rc 3 (rc $rc)" $?
out=$(ISSUES_REST_MAXPAGES=1 inlib _issues_all_card_ids 2>"$tmp/cap3.err"); rc=$?
{ [ "$rc" -ne 0 ] && [ -z "$out" ]; }; report "cap: the id-mint enumeration fails hard (rc $rc, stdout empty)" $?
# the audit at the cap: 150 open id-labelled issues, one page allowed -- the enumeration is cut, the
# warning must stay out of the issue numbers, and the audit ends INCOMPLETE (never clean), rc nonzero
many="$tmp/many.json"
jq -n '[range(1; 151) | {number: ., title: ("t\(.)"), body: "", state: "open", labels: [{name: "id:M\(.)"}]}]' > "$many"
out=$(FAKE_GH_JSON="$many" ISSUES_REST_MAXPAGES=1 inlib issues_audit_dependency_labels 2>&1); rc=$?
{ [ "$rc" -ne 0 ] && case "$out" in *"INCOMPLETE, not clean"*) true ;; *) false ;; esac; }; report "cap: the audit over a capped enumeration ends INCOMPLETE with rc nonzero (rc $rc)" $?
case "$out" in *"issue #kanban"*|*"issue #warning"*|*"could not fetch issue #"[!0-9]*) report "cap: the cap warning is never read as an issue number" 1 ;; *) report "cap: the cap warning is never read as an issue number" 0 ;; esac
case "$out" in *"warning -- stopped after 1 page"*) report "cap: the enumeration's warning is re-printed" 0 ;; *) report "cap: the enumeration's warning is re-printed" 1 ;; esac
case "$out" in *"audit clean"*) report "cap: never reported clean" 1 ;; *) report "cap: never reported clean" 0 ;; esac
case "$out" in *"could not be fetched"*) report "cap: no issue counted as unfetchable (100 of 100 fetched)" 1 ;; *) report "cap: no issue counted as unfetchable (100 of 100 fetched)" 0 ;; esac
# C2 -- ONE deadline per read: three 1 s pages exceed ISSUES_TIMEOUT=2 although each page is under it
SECONDS=0
out=$(ISSUES_TIMEOUT=2 FAKE_GH_SLEEP=1 inlib _issues_rest_list o/r closed "" 1000 '.number' 2>"$tmp/dl.err"); rc=$?
took=$SECONDS
{ [ "$rc" -eq 124 ] && [ -z "$out" ] && grep -q 'timed out after 2s (ISSUES_TIMEOUT)' "$tmp/dl.err" && [ "$took" -le 5 ]; }; report "deadline: the whole read is bounded by ISSUES_TIMEOUT, not each page (rc $rc, ${took}s)" $?

# S3 -- a title that is a bare separator or holds separator lines cannot forge the framing
forged="$tmp/forged.json"
jq -n '[ {number: 1, title: "\u001e", body: "", state: "open", labels: []},
         {number: 2, title: "\u001d", body: "", state: "open", labels: []},
         {number: 3, title: "a\n\u001e\nb", body: "x\n\u001d9\ny", state: "open", labels: []},
         {number: 4, title: "plain", body: "", state: "open", labels: []},
         {number: 5, title: "5", state: "open", pull_request: {url: "x"}, labels: []} ]' > "$forged"
out=$(FAKE_GH_JSON="$forged" inlib _issues_rest_list o/r open "" 100 '.number' | tr '\n' ' ')
check_eq "S3: forged-separator titles keep every row (1 2 3 4, PR dropped)" "1 2 3 4 " "$out"
out=$(FAKE_GH_JSON="$forged" inlib _issues_rest_list o/r open "" 100 '.title' | tr '\n' '|')
check_eq "S3: the separator characters are deleted from string output, the text around them stays" "||a||b|plain|" "$out"
out=$(FAKE_GH_JSON="$forged" inlib _issues_rest_list o/r open "" 2 '.number' | tr '\n' ' ')
check_eq "S3: a limit of 2 still counts rows, not forged lines" "1 2 " "$out"

# B -- a failed Issues read is never an empty backlog: lint, stacks and cards exit nonzero (3) and say so
for sc in lint stacks cards; do
    out=$(cd "$root" && FAKE_GH_FAILPAGE=1 /bin/bash "$sched" "$sc" 2>&1); rc=$?
    { [ "$rc" -eq 3 ] && case "$out" in *"$sc: backlog read failed -- not an empty backlog"*) true ;; *) false ;; esac; }; report "swarm-scheduler $sc: a failing read exits 3 and says so (rc $rc)" $?
    case "$out" in *"empty backlog -- nothing"*|*"no open cards"*) report "swarm-scheduler $sc: no empty-backlog message on a failed read" 1 ;; *) report "swarm-scheduler $sc: no empty-backlog message on a failed read" 0 ;; esac
done
# the genuine empty backlog is still rc 0
empty="$tmp/empty.json"; printf '[]\n' > "$empty"
out=$(cd "$root" && FAKE_GH_JSON="$empty" /bin/bash "$sched" lint 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && case "$out" in *"empty backlog -- nothing to validate"*) true ;; *) false ;; esac; }; report "swarm-scheduler lint: a genuinely empty backlog is still rc 0" $?
out=$(cd "$root" && ISSUES_REST_MAXPAGES=1 FAKE_GH_JSON="$many" /bin/bash "$sched" cards 2>&1); rc=$?
{ [ "$rc" -eq 3 ] && case "$out" in *"backlog read failed"*) true ;; *) false ;; esac; }; report "swarm-scheduler cards: a capped strict read exits 3, it is not a short list (rc $rc)" $?
# C -- partial mode signals the cap by return code 3, rows still printed
out=$(ISSUES_REST_MAXPAGES=1 FAKE_GH_JSON="$many" inlib _issues_rest_list o/r open "" 500 '.number' partial 2>/dev/null); rc=$?
{ [ "$rc" -eq 3 ] && [ "$(printf '%s\n' "$out" | grep -c .)" = 100 ]; }; report "cap, partial: rc 3 with the 100 rows still printed (rc $rc)" $?
out=$(inlib _issues_rest_list o/r open "" 500 '.number' partial 2>/dev/null); rc=$?
check_eq "partial without the cap: rc 0" "0" "$rc"

# ---- 9. no GraphQL, no --paginate ----------------------------------------------------------------
grep -q 'GraphQL refused' "$tmp/ready.err" "$tmp/board.err" 2>/dev/null && report "no script tripped the GraphQL refusal" 1 || report "no script tripped the GraphQL refusal" 0
# a call to gh issue ... is what the stub refuses; prove the refusal itself is real so the
# checks above are not vacuous
gh issue list -R o/r >/dev/null 2>"$tmp/refusal.err"; rc=$?
{ [ "$rc" -eq 9 ] && grep -q 'GraphQL refused' "$tmp/refusal.err"; }; report "stub: gh issue list is refused (exit 9)" $?

# ---- 9b. LOOP213: the strict read-everything limit is derived from the cap at every caller -----------------
# the id mint in commands/plan.md: the REAL snippet line, run against 230 issues with a one-page cap, stops
# the mint (it must not read a short list as "no ids"); with the default cap it reads them all
snip=$(grep -A1 'issue_ids=\$(_issues_rest_list' "$plugin_root/commands/plan.md" | sed 's/^  //')
case "$snip" in *'_issues_rest_all_limit'*) report "plan.md: the mint's limit comes from _issues_rest_all_limit" 0 ;; *) report "plan.md: the mint's limit comes from _issues_rest_all_limit (snippet: $snip)" 1 ;; esac
mint() { FAKE_GH_JSON="$many" /bin/bash -c '. "$1/scripts/kanban-issues-lib.sh"; repo=o/r; '"$snip"'; printf "%s\n" "$issue_ids" | grep -c .' _ "$plugin_root" 2>&1; }
out=$(ISSUES_REST_MAXPAGES=1 mint); rc=$?
case "$out" in *"cannot enumerate Issues to mint safely"*) report "plan.md mint: a one-page cap with 230 issues stops the mint (strict read fails at the cap)" 0 ;; *) report "plan.md mint: capped read (got: $out)" 1 ;; esac
out=$(mint)
case "$out" in *"cannot enumerate"*) report "plan.md mint: the default cap reads the 230 issues whole" 1 ;; *) report "plan.md mint: the default cap reads the issues whole" 0 ;; esac
# and no strict caller spells the limit as a number: 10000 / 10001 literals are what this replaces
lit=""
for f in "$plugin_root"/scripts/*.sh "$plugin_root"/hooks/* "$plugin_root"/lib/* "$plugin_root"/commands/*.md; do
    [ -f "$f" ] || continue
    hit=$(grep -nE '(devloop_pr_rest_(list|find)|_issues_rest_list)[^#]* 1000[01]([^0-9]|$)' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
    [ -n "$hit" ] && lit="$lit ${f#"$repo_root"/}:$(printf '%s' "$hit" | cut -d: -f1 | tr '\n' ',')"
done
[ -z "$lit" ]; report "no PR/Issues list call passes a literal 10000/10001 limit (use devloop_pr_rest_all_limit / _issues_rest_all_limit)${lit:+ (found:$lit)}" $?
for f in scripts/claim-card.sh scripts/stack-pr.sh; do
    n=$(grep -c 'devloop_pr_rest_list .*\$(devloop_pr_rest_all_limit)' "$plugin_root/$f")
    case "$f" in scripts/stack-pr.sh) want=2 ;; *) want=1 ;; esac
    check_eq "$f: its strict read-everything call sites take the limit from devloop_pr_rest_all_limit" "$want" "$n"
done

# ---- 10. grep guard -------------------------------------------------------------------------------
# no `gh issue list|view` and no `gh pr list|view` on an executable line of scripts, hooks, lib or lib/gh-shim: skip
# comment lines and readiness-apply.sh's one generated-prose line; a line that only names the command inside
# a quoted message is NOT excepted (reword it)
#
# LOOP210 DEBT, paid by LOOP213: five merge-path files used to read one PR through `gh pr view` (the pinned
# head, the MERGED confirmation, the lane's PR number); they are on REST now (lib/gh-pr-rest.sh) and the
# list is EMPTY. The ratchet stays: a file named here must still carry the call (checked below), and no
# other file may add one -- so nothing may be put back on this list.
pr_debt=""
# LOOP213 adds the repository-level GraphQL reads: `gh repo view ... --json` and `gh label list`
re_gh_read_md='gh[[:space:]]+(issue|pr)[[:space:]]+(list|view)|gh[[:space:]]+repo[[:space:]]+view[^#]*--json|gh[[:space:]]+label[[:space:]]+list'
# LOOP214 adds `gh pr checks` (GraphQL) and `--paginate` (gh follows a numeric-ID Link URL the cloud proxy refuses) for the executable lines
re_gh_read="$re_gh_read_md|gh[[:space:]]+pr[[:space:]]+checks|--paginate"
guard=""
debt_seen=""
for f in "$plugin_root"/scripts/*.sh "$plugin_root"/hooks/* "$plugin_root"/lib/* "$plugin_root"/lib/gh-shim/*; do
    [ -f "$f" ] || continue
    case "$f" in *.md) continue ;; esac   # (hooks/README.md is prose; the command docs are checked below)
    hit=$(grep -nE "$re_gh_read" "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
    # readiness-apply.sh writes `gh issue list` into a generated AGENTS/CLAUDE prose line -- that one
    # line (the GitHub CLI bullet) is exempt, nothing else in the file
    case "$f" in
        */readiness-apply.sh) hit=$(printf '%s\n' "$hit" | grep -vF -e '- **GitHub CLI:** issues and pull requests go through' || true) ;;
    esac
    [ -n "$hit" ] || continue
    rel="${f#"$plugin_root"/}"
    case " $pr_debt " in
        *" $rel "*)
            # the debt files may carry `gh pr view` -- and nothing else from the pattern
            debt_seen="$debt_seen $rel"
            hit=$(printf '%s\n' "$hit" | grep -vE 'gh[[:space:]]+pr[[:space:]]+view' || true) ;;
    esac
    [ -n "$hit" ] && guard="$guard ${f#"$repo_root"/}:$(printf '%s' "$hit" | cut -d: -f1 | tr '\n' ',')"
done
[ -z "$guard" ]; report "no executable gh issue list|view / gh pr list|view / gh repo view --json / gh label list / gh pr checks / --paginate in plugins/maxine-agents scripts, hooks, lib or lib/gh-shim (the LOOP210 merge-path debt is paid)${guard:+ (found:$guard)}" $?
[ -z "$(printf '%s' "$pr_debt" | tr -d ' ')" ]; report "the LOOP210 merge-path debt list is empty (LOOP213)" $?
stale=""
for d in $pr_debt; do
    case " $debt_seen " in *" $d "*) ;; *) stale="$stale $d" ;; esac
done
[ -z "$stale" ]; report "the LOOP210 debt list only names files that still call gh pr view${stale:+ (remove:$stale)}" $?
# the command docs: the snippets read over REST (pr-read.sh, the issues lib); a line that explains why
# `gh pr list --json` is not used names GraphQL and is prose
mdguard=""
# LOOP101: orchestrate's merge-sequence snippets live in docs/orchestrate/ship.md now -- the on-demand
# reference docs carry runnable snippets, so the guard reads them with the command docs
for f in "$plugin_root"/commands/*.md "$plugin_root"/docs/orchestrate/*.md; do
    [ -f "$f" ] || continue
    # prose that says why the command is not used names GraphQL BEFORE the command ("GraphQL ... `gh pr list`")
    # or is the explaining clause "(`gh pr list --json` is GraphQL"; a trailing "# GraphQL" comment on a real command is not prose
    hit=$(grep -nE "$re_gh_read_md" "$f" | grep -vE 'GraphQL.*gh[[:space:]]+(issue|pr)[[:space:]]+(list|view)|`gh[[:space:]]+(issue|pr)[[:space:]]+(list|view)[^`]*`[^#]*GraphQL' || true)
    [ -n "$hit" ] && mdguard="$mdguard ${f#"$repo_root"/}:$(printf '%s' "$hit" | cut -d: -f1 | tr '\n' ',')"
done
[ -z "$mdguard" ]; report "no gh issue|pr list|view in the plugins/maxine-agents/commands or docs/orchestrate snippets${mdguard:+ (found:$mdguard)}" $?
# the guard sees what it should: a sample line is caught, a comment is not
printf '%s\n' '# gh issue list in a comment' '  out=$(gh issue view 3 --json body)' '  x=$(gh pr list --state open --json number)' '  y=$(gh  pr   view 4 --json state)' '  z=$(gh pr create --title t)' '  r=$(gh repo view o/r --json hasIssuesEnabled)' '  l=$(gh label list -R o/r --limit 200)' '  q=$(gh repo set-default --view)' '  c=$(gh pr checks 41 --json bucket)' '  p=$(gh api --paginate repos/o/r/issues)' '  # gh pr checks 41 and --paginate in a comment' > "$tmp/guard-probe.sh"
n=$(grep -nE "$re_gh_read" "$tmp/guard-probe.sh" | grep -cvE '^[0-9]+:[[:space:]]*#')
printf '%s\n' 'x=$(gh pr list --json number)  # GraphQL is refused' '(`gh pr list --json` is GraphQL, refused)' > "$tmp/guard-md.md"
nmd=$(grep -nE "$re_gh_read_md" "$tmp/guard-md.md" | grep -cvE 'GraphQL.*gh[[:space:]]+(issue|pr)[[:space:]]+(list|view)|`gh[[:space:]]+(issue|pr)[[:space:]]+(list|view)[^`]*`[^#]*GraphQL')
check_eq "md guard: a real command with a trailing GraphQL comment is caught, the explaining prose is not" "1" "$nmd"
check_eq "guard: catches the executable gh issue/pr list|view, gh repo view --json, gh label list, gh pr checks and --paginate lines, skips the comments, gh pr create and gh repo set-default" "7" "$n"

if [ "$fail" -eq 0 ]; then
    echo "check-issues-rest: ok"
    exit 0
fi
echo "check-issues-rest: $fail check(s) FAILED" >&2
exit 1
