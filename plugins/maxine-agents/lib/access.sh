# shellcheck shell=bash
# lib/access.sh -- lock a conversation the loop just created.
# SOURCED, not executed; requires lib/config.sh (devloop_config); sources lib/bounded.sh
# (devloop_bounded) when it is not loaded yet. bash 3.2 safe, no process substitution.
# GitHub has a permanent setting for who may CREATE issues and pull requests, but none for who may
# comment or react: the only permanent mechanism is locking each conversation (an interaction limit
# lasts six months at most -- scripts/access-apply.sh renews it). So with access.lockConversations
# true, every card the loop files and every PR it opens is locked right after creation.
#   devloop_access_lock <owner/repo> <number>
#       With access.lockConversations true: lock it (below). A failure warns on stderr and returns
#       0: a lock never fails the card or the PR. With the default false: nothing, no gh call.

command -v devloop_bounded >/dev/null 2>&1 \
    || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bounded.sh"

MAXINE_AGENTS_ACCESS_ERR=""

# devloop_access_repo_ok <slug> -- rc 0 for an `owner/name` slug of [A-Za-z0-9_.-] with no `.` or
# `..` segment (or gh's literal `{owner}/{repo}` placeholder): the slug is spliced into a REST path,
# and `o/r/../../orgs/x` would aim a PUT at another endpoint.
devloop_access_repo_ok() {
    local s="$1" o n x
    [ "$s" = "{owner}/{repo}" ] && return 0
    case "$s" in */*) ;; *) return 1 ;; esac
    o="${s%%/*}"; n="${s#*/}"
    for x in "$o" "$n"; do
        case "$x" in ""|.|..|*[!A-Za-z0-9_.-]*) return 1 ;; esac
    done
    return 0
}

# devloop_access_lock_now <owner/repo> <number>: the lock itself, whatever the knob: PUT
# repos/<owner/repo>/issues/<number>/lock (REST; covers PRs), no reason, bounded at 30 s. rc 0 locked;
# 1 failed, gh's last stderr line in MAXINE_AGENTS_ACCESS_ERR; a bad slug or non-digit number is refused first.
devloop_access_lock_now() {
    local repo="$1" num="$2" err
    MAXINE_AGENTS_ACCESS_ERR=""
    if [ -z "$repo" ] || [ -z "$num" ]; then
        MAXINE_AGENTS_ACCESS_ERR="no repo or number (repo='$repo' number='$num')"
        return 1
    fi
    if ! devloop_access_repo_ok "$repo"; then
        MAXINE_AGENTS_ACCESS_ERR="'$repo' is not an owner/name repo slug"
        return 1
    fi
    case "$num" in ""|*[!0-9]*) MAXINE_AGENTS_ACCESS_ERR="'$num' is not an issue or PR number"; return 1 ;; esac
    if ! err=$(devloop_bounded 30 gh api -X PUT "repos/$repo/issues/$num/lock" --silent 2>&1 </dev/null); then
        MAXINE_AGENTS_ACCESS_ERR=$(printf '%s' "$err" | tail -1)
        [ -n "$MAXINE_AGENTS_ACCESS_ERR" ] || MAXINE_AGENTS_ACCESS_ERR="gh api failed"
        return 1
    fi
    return 0
}

devloop_access_lock() {
    local on
    on=$(devloop_config access.lockConversations false 2>/dev/null) || on=false
    [ "$on" = "true" ] || return 0
    devloop_access_lock_now "$1" "$2" \
        || echo "access: could not lock $1#$2 (access.lockConversations): $MAXINE_AGENTS_ACCESS_ERR" >&2
    return 0
}
