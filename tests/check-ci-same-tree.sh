#!/bin/bash
# tests/check-ci-same-tree.sh -- selftest for plugins/maxine-agents/scripts/ci-same-tree.sh.
# A fake `gh` on PATH serves canned run, job, commit, PR and PR-event pages and logs every call. Exit 0 only for a
# completed, successful pull_request run whose head commit's tree is the pushed commit's tree, whose named job concluded
# success, and which is trusted (the one PR ever opened from its head branch, in this repository, based on --branch, no
# base-change event, still at the run's branch and sha, opened before the run); a later run on the tree counts when an
# earlier one does not, at most 5 runs are looked at. A different tree, the job skipped/cancelled/neutral/absent, another
# event, a fork run, a side-branch base, a retargeted PR, an API error, malformed JSON and a timeout exit 1; a malformed
# sha, workflow, job or branch exits 1 before any API call; a commit that is not local is read through the REST commit
# endpoint; names are compared as data, never run as jq.
# The mutants at the end each remove one guard from a scratch copy; the row that covers it must go red.
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
cst="${CST_SCRIPT:-$repo_root/plugins/maxine-agents/scripts/ci-same-tree.sh}"
cst_real="$cst"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/ci-same-tree-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
HOME="${tmp:?}/home"; mkdir -p "${HOME:?}"; export HOME

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else echo "not ok - $1"; fail=1; fi
}

bin="${tmp:?}/bin"; fix="${tmp:?}/fix"; repo="${tmp:?}/repo"
mkdir -p "${bin:?}" "${fix:?}" "${repo:?}"
git init -q "${repo:?}"
printf 'one\n' > "${repo:?}/f.txt"; git -C "${repo:?}" add f.txt; git -C "${repo:?}" commit -q -m one
SHA=$(git -C "${repo:?}" rev-parse HEAD); TREE=$(git -C "${repo:?}" rev-parse 'HEAD^{tree}')
printf 'two\n' > "${repo:?}/f.txt"; git -C "${repo:?}" commit -q -am two
OTHER_TREE=$(git -C "${repo:?}" rev-parse 'HEAD^{tree}')
REMOTE_SHA=3333333333333333333333333333333333333333   # a commit this clone does not have
PR_HEAD=4444444444444444444444444444444444444444

# fake gh: `gh api <endpoint> --jq <program>` (the program runs through jq, as gh's own does); jobs -> jobs-<id>.json,
# git/commits -> commit.json, pulls -> pulls.json, issues/<n>/events -> events-<n>.json, workflow runs -> runs.json.
# FAKE_FAIL fails every call, FAKE_SLEEP sleeps first.
printf '%s\n' '#!/bin/bash' \
 'printf "%s\n" "$*" >> "${FAKE_DIR:?}/calls"' \
 '[ -z "${FAKE_SLEEP:-}" ] || sleep "$FAKE_SLEEP"' \
 '[ -z "${FAKE_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }' \
 '[ "$1" = "api" ] || exit 9' \
 'ep="$2"' \
 'case "$ep" in' \
 '  (*/actions/runs/*/jobs*) id=${ep#*/actions/runs/}; id=${id%%/*}; f="${FAKE_DIR:?}/jobs-$id.json" ;;' \
 '  (*/git/commits/*) f="${FAKE_DIR:?}/commit.json" ;;' \
 '  (*/actions/workflows/*/runs*) f="${FAKE_DIR:?}/runs.json" ;;' \
 '  (*/pulls\?*) f="${FAKE_DIR:?}/pulls.json" ;;' \
 '  (*/issues/*/events*) n=${ep#*/issues/}; n=${n%%/*}; f="${FAKE_DIR:?}/events-$n.json" ;;' \
 '  (*) exit 9 ;;' \
 'esac' \
 '[ -f "$f" ] || { echo "HTTP 404" >&2; exit 1; }' \
 '[ "${3:-}" = "--jq" ] || exit 9' \
 'jq -r "$4" "$f"' > "${bin:?}/gh"
chmod +x "${bin:?}/gh"

run_row() { # <id> <event> <conclusion> <tree> [head repository]: one workflow run object of repository o/r
    printf '{"id":%s,"event":"%s","status":"completed","conclusion":"%s","created_at":"2026-01-02T00:00:00Z","head_sha":"%s","head_branch":"lane-x","head_commit":{"id":"%s","tree_id":"%s"},"repository":{"full_name":"o/r"},"head_repository":{"full_name":"%s"}}' \
        "$1" "$2" "$3" "$PR_HEAD" "$PR_HEAD" "$4" "${5:-o/r}"
}
runs_json() { # <run object>...: the runs page
    local IFS=,
    printf '{"total_count":%s,"workflow_runs":[%s]}' "$#" "$*"
}
jobs_json() { # <full-suite conclusion>: a jobs page
    printf '{"total_count":3,"jobs":[{"name":"cheap","conclusion":"success"},{"name":"full-suite","conclusion":"%s"},{"name":"ci-ok","conclusion":"success"}]}' "$1"
}
pr_row() { # <number> <head sha> <base> [head branch] [opened at]: one PR, opened a day before run_row's runs by default
    printf '{"number":%s,"created_at":"%s","head":{"ref":"%s","sha":"%s"},"base":{"ref":"%s"}}' "$1" "${5:-2026-01-01T00:00:00Z}" "${4:-lane-x}" "$2" "$3"
}
reset() {
    rm -f "${fix:?}"/*
    runs_json "$(run_row 7 pull_request success "$OTHER_TREE")" "$(run_row 8 pull_request success "$TREE")" > "${fix:?}/runs.json"
    jobs_json success > "${fix:?}/jobs-8.json"
    jobs_json success > "${fix:?}/jobs-7.json"
    printf '{"sha":"%s","tree":{"sha":"%s"}}' "$REMOTE_SHA" "$TREE" > "${fix:?}/commit.json"
    printf '[%s]' "$(pr_row 12 "$PR_HEAD" main)" > "${fix:?}/pulls.json"
    printf '[{"event":"labeled"},{"event":"merged"},{"event":"closed"}]' > "${fix:?}/events-12.json"
    : > "${fix:?}/calls"
}
run() { # <sha> [workflow] [job] [branch] -- sets rc and out; extra env goes in through RUN_ENV (space-separated assignments)
    # shellcheck disable=SC2086
    out=$(cd "${repo:?}" && env PATH="${bin:?}:$PATH" FAKE_DIR="${fix:?}" ${RUN_ENV:-} "$cst" "$1" --workflow "${2-ci.yml}" --job "${3-full-suite}" --branch "${4-main}" 2>&1)
    rc=$?
}
expect() { # <label> <rc>
    [ "$rc" -eq "$2" ] && report "$1" 0 || report "$1 (rc=$rc, want $2: $out)" 1
}
no_calls() { # <label>
    [ ! -s "${fix:?}/calls" ] && report "$1" 0 || report "$1 ($(tr '\n' ';' < "${fix:?}/calls"))" 1
}

# rows the mutants at the end run again
_row_job_skipped() { reset; jobs_json skipped > "${fix:?}/jobs-8.json"; run "$SHA"; expect "equal tree, run success, job skipped -> run (1)" 1; }
_row_jobs_lookup_fails() { reset; rm -f "${fix:?}/jobs-8.json"; run "$SHA"; expect "the jobs lookup failing -> run (1)" 1; }
_row_fork() {
    reset; runs_json "$(run_row 8 pull_request success "$TREE" someone/r)" > "${fix:?}/runs.json"; run "$SHA"
    expect "equal tree, job success, but a run from a fork -> run (1)" 1
}
_row_pr() { # <label> <head sha> [head branch] [opened at]: the one PR the lookup returns, into main
    reset; printf '[%s]' "$(pr_row 12 "$2" main "${3:-}" "${4:-}")" > "${fix:?}/pulls.json"; run "$SHA"; expect "$1" 1
}
_row_head_branch() { _row_pr "the PR's head branch is not the run's -> run (1)" "$PR_HEAD" lane-y; }
_row_head_sha() { _row_pr "the PR's head sha is not the run's -> run (1)" 5555555555555555555555555555555555555555; }
_row_opened_after() { _row_pr "the PR was opened after the run (its head branch renamed and made again) -> run (1)" "$PR_HEAD" "" 2026-01-03T00:00:00Z; }
_row_opened_unknown() { _row_pr "the PR's opening time cannot be read -> run (1)" "$PR_HEAD" "" -; }

RUN_ENV=""
reset; run "$SHA"; expect "equal tree, run success, job success, own PR into main -> skip (0)" 0
case "$out" in (*"skip the suite"*"8"*) report "the skip line names the run" 0 ;; (*) report "the skip line names the run ($out)" 1 ;; esac
grep -q 'git/commits' "${fix:?}/calls" && report "a local commit's tree is read from git, not the API" 1 || report "a local commit's tree is read from git, not the API" 0
grep -q 'pulls?state=all&head=o:lane-x&per_page=100' "${fix:?}/calls" && report "the PR lookup names the run's head branch in this repository, closed PRs included" 0 \
    || report "the PR lookup names the run's head branch in this repository ($(tr '\n' ';' < "${fix:?}/calls"))" 1
grep -q 'issues/12/events' "${fix:?}/calls" && report "the PR's events are read" 0 || report "the PR's events are read" 1

reset; runs_json "$(run_row 7 pull_request success "$OTHER_TREE")" > "${fix:?}/runs.json"; run "$SHA"
expect "only a run on a different tree -> run (1)" 1
case "$out" in (*"run the suite"*) report "the run-the-suite line is printed" 0 ;; (*) report "the run-the-suite line is printed ($out)" 1 ;; esac

_row_job_skipped
for c in cancelled neutral failure; do
    reset; jobs_json "$c" > "${fix:?}/jobs-8.json"; run "$SHA"; expect "equal tree, run success, job $c -> run (1)" 1
done
reset; printf '{"total_count":2,"jobs":[{"name":"cheap","conclusion":"success"},{"name":"full-suite","conclusion":null}]}' > "${fix:?}/jobs-8.json"; run "$SHA"
expect "equal tree, the job with no conclusion -> run (1)" 1
reset; printf '{"total_count":1,"jobs":[{"name":"cheap","conclusion":"success"}]}' > "${fix:?}/jobs-8.json"; run "$SHA"
expect "equal tree, no job of that name -> run (1)" 1
reset; printf '{"total_count":2,"jobs":[{"name":"full-suite","conclusion":"success"},{"name":"full-suite","conclusion":"skipped"}]}' > "${fix:?}/jobs-8.json"; run "$SHA"
expect "equal tree, two jobs of that name and one skipped -> run (1)" 1

# several runs on the tree: every pull-request run of a head the queue did not gate skips the full suite
reset; runs_json "$(run_row 9 pull_request success "$TREE")" "$(run_row 8 pull_request success "$TREE")" > "${fix:?}/runs.json"
jobs_json skipped > "${fix:?}/jobs-9.json"; run "$SHA"
expect "two runs on the tree, the newer skipped full-suite, the older passed it -> skip (0)" 0
reset; for i in 21 22 23 24 25 26 27; do jobs_json skipped > "${fix:?}/jobs-$i.json"; done
jobs_json success > "${fix:?}/jobs-27.json"
runs_json "$(run_row 21 pull_request success "$TREE")" "$(run_row 22 pull_request success "$TREE")" "$(run_row 23 pull_request success "$TREE")" \
    "$(run_row 24 pull_request success "$TREE")" "$(run_row 25 pull_request success "$TREE")" "$(run_row 26 pull_request success "$TREE")" \
    "$(run_row 27 pull_request success "$TREE")" > "${fix:?}/runs.json"
run "$SHA"; expect "seven runs on the tree, only the seventh passed full-suite -> run (1): at most 5 are looked at" 1
n_jobs=$(grep -c '/jobs' "${fix:?}/calls")
[ "$n_jobs" -le 5 ] && report "...with at most 5 job lookups ($n_jobs)" 0 || report "...with at most 5 job lookups ($n_jobs)" 1

reset; runs_json "$(run_row 8 push success "$TREE")" > "${fix:?}/runs.json"; run "$SHA"
expect "equal tree but a push run -> run (1)" 1
reset; runs_json "$(run_row 8 pull_request failure "$TREE")" > "${fix:?}/runs.json"; run "$SHA"
expect "equal tree but the run failed -> run (1)" 1
reset; printf '{"total_count":1,"workflow_runs":[{"id":8,"event":"pull_request","status":"completed","conclusion":"success","head_sha":"%s"}]}' "$PR_HEAD" > "${fix:?}/runs.json"; run "$SHA"
expect "a run with no head commit tree -> run (1)" 1
reset; runs_json > "${fix:?}/runs.json"; run "$SHA"
expect "no run at all -> run (1)" 1

# trust: the one PR ever opened from the run's head branch, in this repository, into --branch, with no base-change event,
# at the run's branch and sha, opened before the run
_row_fork
reset; printf '[%s]' "$(pr_row 12 "$PR_HEAD" side)" > "${fix:?}/pulls.json"; run "$SHA"
expect "the PR at the head is based on a side branch -> run (1)" 1
reset; printf '[%s,%s]' "$(pr_row 12 "$PR_HEAD" main)" "$(pr_row 13 "$PR_HEAD" side)" > "${fix:?}/pulls.json"; run "$SHA"
expect "a second PR at the same head into a side branch -> run (1)" 1
reset; printf '[%s,%s]' "$(pr_row 12 "$PR_HEAD" main)" "$(pr_row 11 5555555555555555555555555555555555555555 side)" > "${fix:?}/pulls.json"; run "$SHA"
expect "an earlier PR from the same head branch, now at another sha, into a side branch -> run (1)" 1
reset; printf '[]' > "${fix:?}/pulls.json"; run "$SHA"
expect "no PR from the run's head branch -> run (1)" 1
reset; printf '[{"event":"base_ref_changed"},{"event":"merged"}]' > "${fix:?}/events-12.json"; run "$SHA"
expect "the PR's base was changed -> run (1)" 1
reset; printf '[{"event":"merged"},{"event":"automatic_base_change_succeeded"}]' > "${fix:?}/events-12.json"; run "$SHA"
expect "GitHub changed the PR's base itself (automatic_base_change_succeeded) -> run (1)" 1
_row_head_branch
_row_head_sha
_row_opened_after
_row_opened_unknown
reset; run "$SHA" ci.yml full-suite develop; expect "--branch names another branch than the PR's base -> run (1)" 1
reset; runs_json "$(run_row 8 pull_request success "$TREE" | sed 's/"head_branch":"lane-x"/"head_branch":"lane x\&y"/')" > "${fix:?}/runs.json"; run "$SHA"
expect "a run whose head branch is not a plain branch name -> run (1)" 1
grep -q 'pulls?' "${fix:?}/calls" && report "...and its head branch never reaches a URL" 1 || report "...and its head branch never reaches a URL" 0

reset; RUN_ENV="FAKE_FAIL=1"; run "$SHA"; RUN_ENV=""
expect "gh failing -> run (1)" 1
reset; printf 'not json' > "${fix:?}/runs.json"; run "$SHA"; expect "malformed run JSON -> run (1)" 1
reset; printf 'not json' > "${fix:?}/jobs-8.json"; run "$SHA"; expect "malformed jobs JSON -> run (1)" 1
_row_jobs_lookup_fails
reset; rm -f "${fix:?}/pulls.json"; run "$SHA"; expect "the PR lookup failing -> run (1)" 1
reset; rm -f "${fix:?}/events-12.json"; run "$SHA"; expect "the PR event lookup failing -> run (1)" 1
reset; RUN_ENV="FAKE_SLEEP=20 CI_SAME_TREE_TIMEOUT=1"; t0=$(date +%s); run "$SHA"; t1=$(date +%s); RUN_ENV=""
expect "a gh call past the bound -> run (1)" 1
[ $((t1 - t0)) -lt 15 ] && report "the bound ends the call ($((t1 - t0))s)" 0 || report "the bound ends the call ($((t1 - t0))s)" 1
case "$out" in (*"timed out"*) report "the line says it timed out" 0 ;; (*) report "the line says it timed out ($out)" 1 ;; esac

reset; run "$REMOTE_SHA"; expect "a commit that is not local: its tree from the REST commit endpoint -> skip (0)" 0
grep -q "git/commits/$REMOTE_SHA" "${fix:?}/calls" && report "the REST commit endpoint was read" 0 || report "the REST commit endpoint was read ($(tr '\n' ';' < "${fix:?}/calls"))" 1
reset; rm -f "${fix:?}/commit.json"; run "$REMOTE_SHA"; expect "the commit read failing -> run (1)" 1
reset; printf '{"tree":{"sha":"$(x)"}}' > "${fix:?}/commit.json"; run "$REMOTE_SHA"; expect "a commit read answering no tree sha -> run (1)" 1

reset; run "abc"; expect "short sha -> run (1)" 1; no_calls "short sha: no API call"
reset; run "ZZZZ111111111111111111111111111111111111"; expect "non-hex sha -> run (1)" 1; no_calls "non-hex sha: no API call"
reset; run '$(x)1111111111111111111111111111111111'; expect "shell-shaped sha -> run (1)" 1; no_calls "shell-shaped sha: no API call"
reset; run "$SHA" "a/ci.yml"; expect "workflow name with a slash -> run (1)" 1; no_calls "workflow name with a slash: no API call"
reset; run "$SHA" "ci.txt"; expect "workflow name without .yml -> run (1)" 1; no_calls "workflow name without .yml: no API call"
reset; run "$SHA" "ci.yml?x=1"; expect "workflow name with a query -> run (1)" 1; no_calls "workflow name with a query: no API call"
reset; run "$SHA" ci.yml ""; expect "empty job name -> run (1)" 1; no_calls "empty job name: no API call"
reset; run "$SHA" ci.yml "full
suite"; expect "job name with a newline -> run (1)" 1; no_calls "job name with a newline: no API call"
for b in "" "-x" "a b" "a..b" "main&x=1"; do
    reset; run "$SHA" ci.yml full-suite "$b"; expect "branch '$b' -> run (1)" 1; no_calls "branch '$b': no API call"
done
reset; out=$(cd "${repo:?}" && env PATH="${bin:?}:$PATH" FAKE_DIR="${fix:?}" "$cst" "$SHA" --workflow ci.yml --job full-suite 2>&1); rc=$?
expect "missing --branch -> run (1)" 1; no_calls "missing --branch: no API call"

# the job name is data: a jq-shaped name matches no job, it never widens the filter
reset; run "$SHA" ci.yml 'x" or true or .name == "y'; expect "a jq-shaped job name is compared as data -> run (1)" 1
reset; printf '%s' '{"total_count":1,"jobs":[{"name":"full \"suite\" (1)","conclusion":"success"}]}' > "${fix:?}/jobs-8.json"; run "$SHA" ci.yml 'full "suite" (1)'
expect "a job name with quotes and parentheses matches exactly -> skip (0)" 0

# --- mutants: one guard removed from a scratch copy of the script; the row that covers it must go red ----------------
_cst_mutant() { # _cst_mutant <name> <sed-expr>: cst_mut, a copy of the script under test with one guard changed
    cst_mut="$tmp/mut-$1"
    rm -rf "${cst_mut:?}"
    mkdir -p "${cst_mut:?}/scripts" "${cst_mut:?}/lib"
    cp "$(dirname "$cst_real")/../lib/bounded.sh" "${cst_mut:?}/lib/bounded.sh"
    sed "$2" "$cst_real" > "${cst_mut:?}/scripts/ci-same-tree.sh"
    chmod +x "${cst_mut:?}/scripts/ci-same-tree.sh"
    ! cmp -s "$cst_real" "${cst_mut:?}/scripts/ci-same-tree.sh"; report "mutant $1: the sed changes the script" $?
}
_cst_probe() { # _cst_probe <name> <row>: the row, run against the mutant, must go red
    local r
    ( fail=0; cst="$cst_mut/scripts/ci-same-tree.sh"; "$2" >/dev/null 2>&1; [ "$fail" -eq 0 ] ); r=$?
    [ "$r" -ne 0 ]; report "mutant $1: $2 goes red" $?
}
_cst_mutant job-conclusion 's/^        \[ "\$concl" = success \] || ok=0$/        :/'
_cst_probe job-conclusion _row_job_skipped
_cst_mutant error-as-match 's/"the job lookup for run \$id") || exit 1$/"the job lookup for run $id") || exit 0/'
_cst_probe error-as-match _row_jobs_lookup_fails
_cst_mutant trust '/^    _cst_trusted "\$repo" "\$hbranch" /d'
_cst_probe trust _row_fork
_cst_mutant head-branch '/^    \[ "\$pref" = "\$2" \] || return 1$/d'
_cst_probe head-branch _row_head_branch
_cst_mutant head-sha '/^    \[ "\$psha" = "\$3" \] || return 1$/d'
_cst_probe head-sha _row_head_sha
_cst_mutant opened-after '/^    \[\[ \$4 > \$opened \]\] || return 1$/d'
_cst_probe opened-after _row_opened_after
_cst_mutant opened-unknown '/^    \[\[ "\$4 \$opened" =~ \$_cst_times_re \]\] || return 1$/d'
_cst_probe opened-unknown _row_opened_unknown

if [ "$fail" -eq 0 ]; then
    echo "check-ci-same-tree: ok (all checks passed)"
    exit 0
fi
echo "check-ci-same-tree: FAILED" >&2
exit 1
