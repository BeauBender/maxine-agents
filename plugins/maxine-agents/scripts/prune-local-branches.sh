#!/usr/bin/env bash
# scripts/prune-local-branches.sh — delete LOCAL branches whose work has merged (dry-run by default).
# Run by the Stop hook hooks/cleanup-merged-branches.sh with --apply; safe by hand. Not gated on
# devloop_enabled (a deliberate run goes ahead; the hook wrapper is config-gated).
# Deleted iff: not main, the checked-out branch, or one checked out in another worktree; not claim/*,
# gate-clear/* or a worktree auto-snapshot tip; every commit is an ancestor of origin/main; AND it has no
# live upstream (one other than the default branch's tracking ref or a local ref), is not named exactly
# in guards.protectedBranches, and is not just created. The fresh keep lasts only while the branch's
# reflog is the creation entry. An upstream marked ': gone]' is NOT a merged signal (the remote branch
# may vanish for other reasons), so a squash-merged branch is kept: delete it by hand.
# Usage: prune-local-branches.sh [--apply] [--no-prune-remote]   (default: dry-run)
set -uo pipefail

_plb_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$_plb_dir/../lib/bounded.sh"
# shellcheck source=/dev/null
. "$_plb_dir/../lib/config.sh"

apply=0
prune_remote=1
for arg in "$@"; do
    case "$arg" in
        --apply) apply=1 ;;
        --no-prune-remote) prune_remote=0 ;;
        *) echo "prune-local-branches: unknown arg '$arg'" >&2; exit 2 ;;
    esac
done

git rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repo" >&2; exit 0; }

if [[ "$prune_remote" == "1" ]]; then
    GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never devloop_bounded 10 git remote prune origin </dev/null >/dev/null 2>&1 || true
fi

# the remote-tracking ref as a FULL ref: a short "origin/main" resolves to a local branch or tag of that
# name first, and branches "merged" into that would be deleted
git show-ref --verify -q refs/remotes/origin/main 2>/dev/null || { echo "no origin/main — nothing to do"; exit 0; }

current=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")

# bash-3.2 has no associative arrays: newline-delimited strings + grep -Fxq.
_in_list() {  # _in_list "<newline-list>" "<item>" -> 0 iff item is a whole line
    [[ -n "$1" ]] && printf '%s\n' "$1" | grep -Fxq -- "$2"
}

# guards.protectedBranches entries are exact branch names, the reading the push guards use
protected_raw=$(devloop_config guards.protectedBranches '["main"]')
protected=$(printf '%s' "$protected_raw" | tr -d '[]"' | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$' || true)
_is_protected() {
    local pat
    while IFS= read -r pat; do
        [[ -n "$pat" && "$1" == "$pat" ]] && return 0
    done <<EOF2
$protected
EOF2
    return 1
}

# a live upstream is a remote branch other than the default branch's tracking ref; a local ref or the
# default branch itself says nothing about whether the work was pushed
_up_is_live() {  # _up_is_live "<upstream full ref>"
    [[ -n "$1" && "$1" != "refs/remotes/origin/main" && "$1" != refs/heads/* ]] || return 1
    git show-ref --verify -q "$1" 2>/dev/null
}

# Just created: its reflog holds only the creation entry and it was never pushed, so it has no work
# of its own to be "merged" and is not a leftover. A branch cut from origin/main or a local ref counts.
_is_fresh() {  # _is_fresh "<branch>" "<upstream full ref>"
    if [[ -n "$(git config "branch.$1.remote" 2>/dev/null)" ]]; then
        [[ "$2" == "refs/remotes/origin/main" || "$2" == refs/heads/* ]] || return 1
    fi
    git show-ref --verify -q "refs/remotes/origin/$1" 2>/dev/null && return 1
    local log
    log=$(git reflog show --format='%gs' "refs/heads/$1" 2>/dev/null)
    [[ -n "$log" && "$log" != *$'\n'* && "$log" == "branch: Created from"* ]]
}

checked_out=$(git worktree list --porcelain 2>/dev/null | sed -n 's#^branch refs/heads/##p')

deleted=0
branches=$(git for-each-ref --format='%(refname:short)' refs/heads/ 2>/dev/null)
while IFS= read -r b; do
    [[ -z "$b" ]] && continue
    [[ "$b" == "main" || "$b" == "$current" ]] && continue
    _in_list "$checked_out" "$b" && continue
    case "$b" in
        claim/*|gate-clear/*) continue ;;   # kanban locks — never touch
    esac
    subject=$(git log -1 --format='%s' "$b" 2>/dev/null || echo "")
    [[ "$subject" == WIP:\ auto-snapshot* ]] && continue
    author=$(git log -1 --format='%an' "$b" 2>/dev/null || echo "")
    [[ "$author" == "Worktree auto-snapshot" ]] && continue

    [[ "$(git rev-list --count "refs/remotes/origin/main..$b" 2>/dev/null || echo 1)" == "0" ]] || continue

    up=$(git for-each-ref --format='%(upstream)' "refs/heads/$b" 2>/dev/null)
    _up_is_live "$up" && continue
    _is_protected "$b" && continue
    _is_fresh "$b" "$up" && continue

    if [[ "$apply" == "1" ]]; then
        if git branch -D "$b" >/dev/null 2>&1; then
            echo "deleted local branch: $b"
            deleted=$((deleted + 1))
        fi
    else
        echo "would delete local branch: $b"
        deleted=$((deleted + 1))
    fi
done <<EOF
$branches
EOF

git worktree prune >/dev/null 2>&1 || true

[[ "$deleted" == "0" ]] && echo "no merged local branches to prune"
exit 0
