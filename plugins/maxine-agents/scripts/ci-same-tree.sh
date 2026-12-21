#!/bin/bash
# scripts/ci-same-tree.sh -- a consumer's CI calls this on a push to the default branch to skip a full suite that a pull
# request already passed on the same tree. Usage: ci-same-tree.sh <sha> --workflow <file> --job <name> --branch <default>
# Exit 0 (skip the suite) only when a completed, successful pull_request run of <file> has a head commit whose tree is
# <sha>'s, its job <name> concluded success, and the run is trusted: its head repository is this repository, its head
# branch has exactly one PR (open or closed), that PR's base is <default>, and none of its events names a base change.
# Exit 1 (run the suite) for everything else, a bad argument, an API or parse error and a timeout included, with one line
# saying which. The job must test the PR head itself, as templates/workflows/ci-two-step.yml does. <sha>'s tree comes from
# git when the commit is local, else from the REST commit endpoint. REST only (`gh api`, no --paginate): one page of at
# most 100 runs, at most 5 runs on the tree looked at, each call bounded by CI_SAME_TREE_TIMEOUT seconds (default 30).
# Names (the job, the branches) are compared as data in the shell, never placed in a jq program.
# Selftest: tests/check-ci-same-tree.sh
set -u

run_suite() { printf 'ci-same-tree: run the suite: %s\n' "$*" >&2; exit 1; }

_cst_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cst_dir/../lib/bounded.sh" 2>/dev/null || run_suite "cannot load lib/bounded.sh"

_cst_is_sha() { case "$1" in (*[!0-9a-f]*) return 1 ;; esac; [ "${#1}" -eq 40 ]; }
_cst_ref_re='^[A-Za-z0-9._/-]+$'
_cst_is_ref() { [[ $1 =~ $_cst_ref_re ]] || return 1; case "$1" in (-*|*..*) return 1 ;; esac; }
_cst_repo_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'

usage="usage: ci-same-tree.sh <sha> --workflow <file> --job <name> --branch <default branch>"
[ $# -eq 7 ] || run_suite "$usage"
sha="$1"; wf=""; job=""; branch=""
shift
while [ $# -ge 2 ]; do
    case "$1" in
        (--workflow) wf="$2" ;;
        (--job) job="$2" ;;
        (--branch) branch="$2" ;;
        (*) run_suite "$usage" ;;
    esac
    shift 2
done
_cst_is_sha "$sha" || run_suite "<sha> must be 40 lowercase hex characters"
_cst_wf_re='^[A-Za-z0-9._-]+\.ya?ml$'
[[ $wf =~ $_cst_wf_re ]] || run_suite "--workflow must be a workflow file name (letters, digits, . _ - and a .yml or .yaml suffix)"
[ -n "$job" ] || run_suite "--job must name a job"
case "$job" in (*[[:cntrl:]]*) run_suite "--job must not hold a control character" ;; esac
_cst_is_ref "$branch" || run_suite "--branch must be a branch name (letters, digits, . _ / -)"

_cst_secs="${CI_SAME_TREE_TIMEOUT:-30}"
case "$_cst_secs" in (''|*[!0-9]*|0) _cst_secs=30 ;; esac

# _cst_api <endpoint> <jq program> <what>: one bounded REST page filtered by gh's own jq; on any failure the suite runs
_cst_api() {
    local out rc=0
    out=$(devloop_bounded "$_cst_secs" gh api "$1" --jq "$2" </dev/null 2>/dev/null) || rc=$?
    [ "$rc" -ne 124 ] || run_suite "$3 timed out after ${_cst_secs}s"
    [ "$rc" -eq 0 ] || run_suite "$3 failed (exit $rc)"
    printf '%s\n' "$out"
}

# _cst_trusted <repo> <head branch>: rc 0 when the run came from this repository (<repo> is "-" otherwise) and exactly one
# PR, open or closed, was opened from its head branch, with base <branch> and no event naming a base change. A PR never
# changes its head branch, so this holds whatever sha the branch or a closed PR names now. The run's own pull_requests
# list is not used: it names open PRs only, so it is empty once the PR has merged.
_cst_trusted() {
    local rows ev
    [[ $1 =~ $_cst_repo_re ]] && _cst_is_ref "$2" || return 1
    rows=$(_cst_api "repos/{owner}/{repo}/pulls?state=all&head=${1%%/*}:$2&per_page=100" \
        '.[]? | "\(.number)\t\(.base.ref // "-" | gsub("[\t\n\r]"; "?"))"' "the PR lookup for $2") || exit 1
    [ "$(printf '%s\n' "$rows" | grep -c .)" -eq 1 ] && [ "${rows#*	}" = "$branch" ] || return 1
    case "${rows%%	*}" in (''|*[!0-9]*) return 1 ;; esac
    ev=$(_cst_api "repos/{owner}/{repo}/issues/${rows%%	*}/events?per_page=100" '.[]? | .event // "-"' \
        "the event lookup for PR ${rows%%	*}") || exit 1
    [ "$(printf '%s\n' "$ev" | grep -c .)" -lt 100 ] || return 1
    ! printf '%s\n' "$ev" | grep -q 'base_'
}

tree=$(git rev-parse --verify -q "$sha^{tree}" 2>/dev/null) || tree=""
if [ -z "$tree" ]; then
    tree=$(_cst_api "repos/{owner}/{repo}/git/commits/$sha" '.tree.sha' "the commit lookup for $sha") || exit 1
fi
_cst_is_sha "$tree" || run_suite "no tree sha for $sha"

runs=$(_cst_api "repos/{owner}/{repo}/actions/workflows/$wf/runs?event=pull_request&status=success&per_page=100" \
    '.workflow_runs[]? | select(.event == "pull_request" and .status == "completed" and .conclusion == "success")
     | "\(.id)\t\(.head_commit.tree_id // "-")\t\(if (.head_repository.full_name // "") != "" and .head_repository.full_name == .repository.full_name then .repository.full_name | gsub("[\t\n\r]"; "?") else "-" end)\t\(.head_branch // "-" | gsub("[\t\n\r]"; "?"))"' \
    "the run lookup for $wf") || exit 1

n=0; why="no successful pull_request run of $wf on tree $tree"
while IFS='	' read -r id rtree repo hbranch; do
    case "$id" in (''|*[!0-9]*) continue ;; esac
    [ "$rtree" = "$tree" ] || continue
    n=$((n + 1))
    [ "$n" -le 5 ] || break
    jrows=$(_cst_api "repos/{owner}/{repo}/actions/runs/$id/jobs?per_page=100" \
        '.jobs[]? | "\(.conclusion // "none")\t\(.name // "" | gsub("[\t\n\r]"; " "))"' \
        "the job lookup for run $id") || exit 1
    found=0; ok=1
    while IFS='	' read -r concl jname; do
        [ "$jname" = "$job" ] || continue
        found=1
        [ "$concl" = success ] || ok=0
    done <<EOT
$jrows
EOT
    if [ "$found" -eq 0 ]; then why="run $id on tree $tree has no job named $job"; continue; fi
    if [ "$ok" -eq 0 ]; then why="run $id on tree $tree: job $job did not conclude success"; continue; fi
    _cst_trusted "$repo" "$hbranch" || { why="run $id on tree $tree is not from the one PR of its head branch in this repository into $branch, or that PR's base changed"; continue; }
    printf 'ci-same-tree: skip the suite: pull_request run %s of %s passed job %s on tree %s\n' "$id" "$wf" "$job" "$tree"
    exit 0
done <<EOT
$runs
EOT
run_suite "$why"
