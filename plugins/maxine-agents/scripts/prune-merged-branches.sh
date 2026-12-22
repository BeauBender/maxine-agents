#!/usr/bin/env bash
# scripts/prune-merged-branches.sh — delete REMOTE branches whose PR has merged (dry-run by default).
# Manual/capability-gated (needs an authenticated `gh`), never wired to a hook; does not gate on devloop_enabled.
# A remote branch is deleted iff: it is NOT a protected ref (the default branch, `claim/*`, `gate-clear/*`: kanban
# lock refs, deleting one silently releases a lock), it has NO open PR, AND it has a MERGED PR; with
# --include-closed, also branches whose PR was closed-unmerged.
# Usage: prune-merged-branches.sh [--apply] [--include-closed]   (--apply actually deletes)
set -uo pipefail

command -v gh >/dev/null 2>&1 || { echo "prune-merged-branches: needs the gh CLI" >&2; exit 2; }
gh auth status >/dev/null 2>&1 || { echo "prune-merged-branches: gh is not authenticated" >&2; exit 2; }

apply=0; include_closed=0
for arg in "$@"; do
    case "$arg" in
        --apply) apply=1 ;;
        --include-closed) include_closed=1 ;;
        *) echo "prune-merged-branches: unknown arg '$arg'" >&2; exit 2 ;;
    esac
done

# the repository whose remote branches get DELETED must be this
# checkout's own origin. On a fork gh's default is the PARENT (unless
# `gh repo set-default` ran), so unpinned calls would plan -- and with
# --apply, delete -- the parent's branches. Origin's owner/repo is
# authoritative and every call below pins it with -R; only an origin that
# names no owner/repo falls back to gh's own resolution.
_pmb_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pmb_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_pmb_dir/../lib/gh-pr-rest.sh"   # PR reads ride REST (GraphQL is refused in cloud sessions)
slug=$(devloop_origin_slug . 2>/dev/null) || slug=""
if [ -z "$slug" ]; then
    slug=$(gh api 'repos/{owner}/{repo}' --jq .full_name) || { echo "cannot resolve repo" >&2; exit 2; }
fi
# REST paths want owner/repo; a HOST/owner/repo slug (GitHub Enterprise) pins the host instead.
api_slug="$slug"
case "$slug" in
    */*/*) export GH_HOST="${slug%%/*}"; api_slug="${slug#*/}" ;;
esac
default_branch=$(gh api "repos/$api_slug" --jq .default_branch 2>/dev/null) || default_branch=""
[ -n "$default_branch" ] || default_branch=main

# the three sets come from REST (lib/gh-pr-rest.sh), one bounded read per set. A branch is
# deleted only when it has no open PR, so a failed or possibly truncated read of the OPEN set aborts
# the run; a failed read of the closed PRs only means fewer
# branches qualify, but it is still reported.
_pmb_fail() { echo "prune-merged-branches: cannot read the $1 pull requests of $slug -- nothing deleted" >&2; exit 2; }
export MAXINE_AGENTS_PR_TIMEOUT="${PRUNE_PR_TIMEOUT:-120}"
openpr=$(devloop_pr_rest_list "$slug" open "" "" 1000 '.headRefName') || _pmb_fail open
# (the read is bounded at 1000 PRs: a full 1000 may be truncated, and an open PR left out would
# let its branch be deleted)
[ "$(printf '%s\n' "$openpr" | grep -c .)" -lt 1000 ] || { echo "prune-merged-branches: $slug has 1000 or more open pull requests; the open set may be truncated -- nothing deleted" >&2; exit 2; }
openpr=$(printf '%s\n' "$openpr" | sort -u)
# closed PRs in one read (merged = closed with merged_at): "M <branch>" / "U <branch>" per row
closed_rows=$(devloop_pr_rest_list "$slug" closed "" "" 2000 'if .mergedAt != null then "M " + .headRefName else "U " + .headRefName end' partial); crc=$?
case "$crc" in 0|3) ;; *) _pmb_fail closed ;; esac
merged=$(printf '%s\n' "$closed_rows" | sed -n 's/^M //p' | sort -u)
closed=$(printf '%s\n' "$closed_rows" | sed -n 's/^U //p' | sort -u)

# in_set <name> <one name per line> -- matched in the shell, never `printf | grep -q`: grep leaves at the match, and under
# pipefail a list longer than a pipe holds then reads as "not in it": a branch with an open PR would be deleted
in_set() { case $'\n'"$2"$'\n' in *$'\n'"$1"$'\n'*) return 0 ;; esac; return 1; }

planned=0; deleted=0
echo "repo: $slug   default branch: $default_branch   mode: $([[ $apply == 1 ]] && echo APPLY || echo dry-run)"
# the branch list is read ONE `gh api` per page (`per_page=100&page=N`), never `--paginate` (gh
# follows the Link header, a numeric-ID URL the cloud-session proxy refuses). Bounded like the PR reads: one
# PRUNE_PR_TIMEOUT deadline (MAXINE_AGENTS_PR_TIMEOUT, default 120s) and MAXINE_AGENTS_PR_MAXPAGES pages (default 100). A
# failing or short/partial page, the deadline or the cap aborts the run with nothing deleted: a branch list
# that may be incomplete is not a plan.
_pmb_branches() {
    local t start now left rc page_n=1 maxp page first nlines acc=""
    t=$(_ghpr_timeout); maxp=$(_ghpr_maxpages)
    start=$(date +%s)
    while :; do
        now=$(date +%s)
        left=$((t - (now - start)))
        [ "$left" -ge 1 ] || { echo "prune-merged-branches: reading the branches of $slug timed out after ${t}s" >&2; return 124; }
        rc=0
        page=$(devloop_bounded "$left" gh api "repos/$api_slug/branches?per_page=100&page=${page_n}" --jq '(length | tostring), (.[].name)' </dev/null) || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        first="${page%%$'\n'*}"
        case "$first" in ''|*[!0-9]*) echo "prune-merged-branches: unexpected branches page header from gh api" >&2; return 1 ;; esac
        if [ "$first" -eq 0 ]; then
            nlines=0
        else
            nlines=$(printf '%s\n' "$page" | sed 1d | grep -c '' || true)
        fi
        [ "$nlines" = "$first" ] || { echo "prune-merged-branches: incomplete branches page ${page_n} (${nlines} names for ${first} items)" >&2; return 1; }
        [ "$first" -eq 0 ] || acc="${acc}$(printf '%s\n' "$page" | sed 1d)
"
        [ "$first" -lt 100 ] && break
        [ "$page_n" -lt "$maxp" ] || { echo "prune-merged-branches: stopped after ${page_n} branch page(s) with the list unfinished" >&2; return 1; }
        page_n=$((page_n + 1))
    done
    printf '%s' "$acc"
}
all_branches=$(_pmb_branches) || { echo "prune-merged-branches: cannot read the branches of $slug -- nothing deleted" >&2; exit 2; }
all_branches=$(printf '%s\n' "$all_branches" | sort -u)
while IFS= read -r br; do
    [[ -z "$br" ]] && continue
    case "$br" in
        "$default_branch"|main|claim/*|gate-clear/*) continue ;;
    esac
    in_set "$br" "$openpr" && continue
    reason=""
    if in_set "$br" "$merged"; then
        reason="merged PR"
    elif [[ $include_closed == 1 ]] && in_set "$br" "$closed"; then
        reason="closed-unmerged PR"
    else
        continue
    fi
    planned=$((planned + 1))
    if [[ $apply == 1 ]]; then
        if gh api -X DELETE "repos/$api_slug/git/refs/heads/$br" >/dev/null 2>&1; then
            echo "deleted remote branch: $br  ($reason)"
            deleted=$((deleted + 1))
        else
            echo "FAILED to delete: $br  ($reason)" >&2
        fi
    else
        echo "would delete remote branch: $br  ($reason)"
    fi
done <<EOF
$all_branches
EOF

echo "----"
if [[ $apply == 1 ]]; then
    echo "deleted $deleted of $planned planned remote branch(es). Protected: $default_branch, claim/*, gate-clear/*."
else
    echo "$planned remote branch(es) would be deleted. Re-run with --apply to delete. Protected: $default_branch, claim/*, gate-clear/*."
fi
