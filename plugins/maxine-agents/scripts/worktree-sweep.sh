#!/bin/bash
# worktree-sweep.sh -- front end of lib/worktree-sweep.sh, which holds the removal contract.
#   run [--hook]       remove every stale loop-owned worktree no live process is inside; one line per removal, silent
#                      otherwise. --hook (SessionStart): time-boxed by devloop_bounded, stderr dropped, exit always 0.
#   status             read-only: one "<shape> <path>[<TAB><reason>]" line per worktree older than the stale window;
#                      "other" is one the sweep never removes (no loop shape, or not marked); a reason (lib's
#                      wts_why_kept) follows a loop-owned one it keeps or leaves to the stop hook's orphan reaper;
#                      "error: ..." when git cannot list. Unprintable bytes: ?.
#   make-review <pass> <head>   make a marked, detached review-<pass>-XXXXXX worktree of <head> in the temp dir, copy
#                      in the prior-catches log (never through a symlink), print its path. Exit 1 when that fails.
#   remove-review-at <sha>      remove the marked review worktrees at <sha> (review-stamp.sh write calls it).
# run, status and remove-review-at are inert without .claude/maxine-agents.json or with "enabled": false; reaper=consumer:
# nothing removed. No run commits; one process at a time per worktree (a lock in its admin directory). Usage error: 2.
set -uo pipefail
# the sweep acts on the repository the cwd is in: an inherited GIT_DIR or object directory would point its git calls
# somewhere else, so every repository-local variable git lists is dropped
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars 2>/dev/null)

_wsw_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_wsw_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_wsw_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_wsw_dir/../lib/bounded.sh"
# shellcheck source=/dev/null
. "$_wsw_dir/../lib/worktree-sweep.sh"
trap 'wts_unlock' EXIT

_wsw_usage() {
    echo "usage: worktree-sweep.sh run [--hook] | status | make-review <pass> <head> | remove-review-at <sha>" >&2
    exit 2
}

# _wsw_make_review <pass> <head>: every step that can fail leaves no worktree behind.
_wsw_make_review() {
    local pass="$1" head="$2" sha d m log
    case "$pass" in (""|-*|*[!A-Za-z0-9_-]*) _wsw_usage ;; esac
    case "$head" in (""|-*) _wsw_usage ;; esac
    sha=$(git rev-parse --verify -q "$head^{commit}" 2>/dev/null) || {
        echo "worktree-sweep: make-review: $head is not a commit" >&2; return 1
    }
    d=$(mktemp -d "${TMPDIR:-/tmp}/review-$pass-XXXXXX") || { echo "worktree-sweep: make-review: mktemp failed" >&2; return 1; }
    if ! git worktree add -q --detach "${d:?}" "$sha" >/dev/null 2>&1 </dev/null; then
        rmdir "$d" 2>/dev/null
        echo "worktree-sweep: make-review: could not create a worktree at $sha" >&2
        return 1
    fi
    if ! wts_mark "$d"; then
        git worktree remove --force "$d" >/dev/null 2>&1 </dev/null
        echo "worktree-sweep: make-review: could not mark $d" >&2
        return 1
    fi
    # the reviewers read the gitignored log by relative path; a head may track .claude/ or the log as a symlink
    m=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd) || m=""
    log="$m/.claude/.review-catches.jsonl"
    if [ -n "$m" ] && [ -f "$log" ] && [ ! -L "$log" ] && [ ! -L "$m/.claude" ] && [ ! -L "$d/.claude" ]; then
        mkdir -p "$d/.claude" && rm -f "$d/.claude/.review-catches.jsonl" && cp "$log" "$d/.claude/"
    fi
    printf '%s\n' "$d"
}

case "${1:-}" in
    (run)
        devloop_enabled || exit 0
        if [ "${2:-}" = "--hook" ]; then
            [ $# -eq 2 ] || _wsw_usage
            devloop_heartbeat "worktree-sweep.sh"
            # SessionStart stdout is session context: only the sweep's own removal lines may reach it
            devloop_bounded 60 "$0" run </dev/null 2>/dev/null
            exit 0
        fi
        [ $# -eq 1 ] || _wsw_usage
        wts_init || exit 0
        # shellcheck disable=SC2034 # read by lib/worktree-sweep.sh
        WTS_ECHO=1
        wts_sweep
        exit 0
        ;;
    (status)
        [ $# -eq 1 ] || _wsw_usage
        devloop_enabled || exit 0
        wts_init || exit 0
        wts_status
        exit 0
        ;;
    (make-review)
        [ $# -eq 3 ] || _wsw_usage
        _wsw_make_review "$2" "$3"
        exit $?
        ;;
    (remove-review-at)
        [ $# -eq 2 ] || _wsw_usage
        devloop_enabled || exit 0
        wts_init || exit 0
        wts_remove_review_at "$2"
        exit 0
        ;;
    (*)
        _wsw_usage
        ;;
esac
