#!/bin/bash
# scripts/verify-merged.sh -- DETECTION check that a PR is MERGED before any downstream finalize step (kanban
# state advance, claim release) proceeds. Companion to scripts/ship-finish.sh: hand-chaining `gh pr merge N;
# kanban.sh move ID done; claim-card.sh release ID` with `;` runs the done-move and release even when the merge
# FAILS, closing the card on UNMERGED work. This reads the PR's real state over REST (lib/gh-pr-rest.sh; `gh pr
# view` is GraphQL, which a cloud session refuses) and exits non-zero on anything but MERGED.
#   scripts/verify-merged.sh <PR-number> [-R <owner/repo>]
# Repo: explicit -R -> $MAXINE_AGENTS_PR_REPO -> $KANBAN_ISSUES_REPO -> origin's owner/repo (a fork's gh default is the
# PARENT) -> gh's cwd resolution; without the env fallbacks a cross-repo finalize queries the wrong repo's numbering.
# Exit 0 -- the PR's state is MERGED. Safe to advance kanban state / release the claim.
# Exit 1 -- a real (non-empty) state that is NOT MERGED (OPEN, CLOSED, ...), printed on stderr: do not advance.
# Exit 2 -- usage error, `gh` not on PATH, or the REST PR read failed/returned empty (network, auth, bad PR
#   number). Treated as "not proven merged" by any caller -- fail closed.
set -eu

pr="${1:-}"
if [ -z "$pr" ]; then
    echo "usage: verify-merged.sh <PR-number> [-R <owner/repo>]" >&2
    exit 2
fi
repo=""
if [ "${2:-}" = "-R" ]; then
    repo="${3:-}"
    [ -n "$repo" ] || { echo "usage: verify-merged.sh <PR-number> [-R <owner/repo>]" >&2; exit 2; }
fi
[ -z "$repo" ] && repo="${MAXINE_AGENTS_PR_REPO:-${KANBAN_ISSUES_REPO:-}}"

command -v gh >/dev/null 2>&1 || {
    echo "verify-merged: FAIL -- 'gh' is not on PATH. Cannot confirm merge -- treating as NOT merged." >&2
    exit 2
}

# the state is read over REST (lib/gh-pr-rest.sh), not `gh pr view --json` (GraphQL, refused in
# cloud sessions). No lib is a failed read: not proven merged. The -r test comes first: under set -e,
# bash 3.2 exits the whole script (rc 1, no message) when `.` cannot find its file, even inside `if !`.
_vm_lib="$(dirname "$0")/../lib/gh-pr-rest.sh"
# shellcheck source=../lib/gh-pr-rest.sh
if [ ! -r "$_vm_lib" ] || ! . "$_vm_lib" 2>/dev/null; then
    echo "verify-merged: FAIL -- lib/gh-pr-rest.sh is missing, so the PR state cannot be read. Cannot confirm merge -- treating as NOT merged." >&2
    exit 2
fi
# with none of those, pin the CODE repo (origin), not whatever gh resolves -- on a fork that is
# the PARENT; no slug -> gh's own cwd resolution names the repo ({owner}/{repo}).
[ -n "$repo" ] || repo=$(devloop_pr_rest_slug . 2>/dev/null) || repo=""

state=""
if [ -z "$repo" ] || ! state=$(devloop_pr_rest_view "$repo" "$pr" '.state' 2>/dev/null </dev/null); then
    echo "verify-merged: FAIL -- the REST read of PR ${pr}${repo:+ in $repo} (gh api repos/<repo>/pulls/${pr}) failed (network, auth, no repository, or bad PR number). Cannot confirm merge -- treating as NOT merged." >&2
    exit 2
fi

if [ -z "$state" ]; then
    echo "verify-merged: FAIL -- the REST read of PR ${pr} returned an empty state. Cannot confirm merge -- treating as NOT merged." >&2
    exit 2
fi

if [ "$state" = "MERGED" ]; then
    echo "verify-merged: OK -- PR #${pr} is MERGED."
    exit 0
fi

cat >&2 <<EOF
verify-merged: FAIL -- PR #${pr} is NOT merged (actual state: ${state}).
  A finalize step (kanban state advance, claim release) must NEVER run on an
  unmerged PR -- a ';'-chained finalize that runs the done-move + release
  anyway after a failed/conflicting merge is exactly the bug this guard
  exists to catch. Resolve the PR (rebase/resync, re-run 'gh pr merge'),
  then re-run:
    scripts/ship-finish.sh ${pr} <CARD-ID>
EOF
exit 1
