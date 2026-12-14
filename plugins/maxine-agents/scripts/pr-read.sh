#!/bin/bash
# scripts/pr-read.sh -- read pull requests over REST, from a command doc or a shell. The CLI face of
# lib/gh-pr-rest.sh (its header has the row shape, bounds and failure modes): `gh pr list|view --json`
# ride GraphQL, which a Claude Code cloud session refuses.
#
#   pr-read.sh list   <repo> <open|closed|all> <limit> <filter> [--head BRANCH] [--base BRANCH] [--partial]
#   pr-read.sh find   <repo> <open|closed|all> <text> <limit> <filter> [--partial]
#   pr-read.sh view   <repo> <number> <filter>
#   pr-read.sh branch <repo> <branch> <filter>
# <repo> is [HOST/]OWNER/REPO. <filter> is a per-row jq expression over the gh --json field names (number,
# title, body, url, headRefName, headRefOid, author.login, mergedAt, state ...), e.g. `.number`. `find`
# matches <text> in title, body or head ref; `branch` prints the newest OPEN PR's row, else the newest PR's.
# Exit: 0; 1 failed/refused read or `branch` found no PR; 2 usage; 3 --partial hit the page cap; 124 timeout.
set -u

_prr_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_prr_dir/../lib/gh-pr-rest.sh"

_prr_usage() {
    sed -n 's/^#   \(pr-read.sh .*\)$/\1/p' "$0" >&2
    exit 2
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
list)
    [ $# -ge 4 ] || _prr_usage
    repo="$1"; state="$2"; limit="$3"; filt="$4"; shift 4
    head=""; base=""; mode=strict
    while [ $# -gt 0 ]; do
        case "$1" in
            --head) [ $# -ge 2 ] || _prr_usage; head="$2"; shift 2 ;;
            --base) [ $# -ge 2 ] || _prr_usage; base="$2"; shift 2 ;;
            --partial) mode=partial; shift ;;
            *) _prr_usage ;;
        esac
    done
    devloop_pr_rest_list "$repo" "$state" "$head" "$base" "$limit" "$filt" "$mode"
    ;;
find)
    [ $# -ge 5 ] || _prr_usage
    repo="$1"; state="$2"; text="$3"; limit="$4"; filt="$5"; shift 5
    mode=strict
    while [ $# -gt 0 ]; do
        case "$1" in
            --partial) mode=partial; shift ;;
            *) _prr_usage ;;
        esac
    done
    devloop_pr_rest_find "$repo" "$state" "$text" "$limit" "$filt" "$mode"
    ;;
view)
    [ $# -eq 3 ] || _prr_usage
    devloop_pr_rest_view "$1" "$2" "$3"
    ;;
branch)
    [ $# -eq 3 ] || _prr_usage
    devloop_pr_rest_branch "$1" "$2" "$3"
    ;;
*) _prr_usage ;;
esac
