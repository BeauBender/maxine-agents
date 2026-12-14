# shellcheck shell=bash
# lib/final-push.sh -- the ONE "publish before you hand off" step. SOURCED, not executed: no
# `set -e`/`set -u` here. bash-3.2 safe, no jq, no process substitution. A path that records a handoff or a
# park (kanban-recovery.sh handoff, escalate-card.sh, handoff-note.sh, pull-mode.sh off) calls this BEFORE it
# posts anything, so a named branch and every worktree branch holding session work has its tip on the remote,
# or the path refuses and names the branch and the unpushed commit count.
#   devloop_final_push [<branch>...]
#       Runs `scripts/branch-push.sh final --worktrees <branch>...` in the current directory's clone (never the
#       default/protected branch, never forced; push remotes and branchPush.localOnly respected). Sets:
#         MAXINE_AGENTS_FINAL_OUT    the script's lines (`ok:` / `skipped:` / `other-lane:` / `refused:`)
#         MAXINE_AGENTS_FINAL_LINKS  markdown bullets for a note: a branch URL and compare link per published branch
#       rc 0 = every named and swept branch is on the remote, local-only by the owner's list, or another
#       session's claimed lane (`other-lane:`); rc 1 = a `refused:` line, or a missing script (post nothing).

MAXINE_AGENTS_FINAL_OUT=""
MAXINE_AGENTS_FINAL_LINKS=""

devloop_final_push() {
    local _dfp_dir _dfp_script _dfp_rc=0
    _dfp_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    _dfp_script="$_dfp_dir/../scripts/branch-push.sh"
    MAXINE_AGENTS_FINAL_OUT=""; MAXINE_AGENTS_FINAL_LINKS=""
    if [ ! -x "$_dfp_script" ]; then
        MAXINE_AGENTS_FINAL_OUT="refused: scripts/branch-push.sh is missing; cannot verify that the work is on the remote"
        return 1
    fi
    MAXINE_AGENTS_FINAL_OUT=$(cd "${MAXINE_AGENTS_FINAL_DIR:-.}" 2>/dev/null && "$_dfp_script" final --worktrees "$@" 2>&1 </dev/null) || _dfp_rc=$?
    # shellcheck disable=SC2034 # read by the sourcing script
    MAXINE_AGENTS_FINAL_LINKS=$(printf '%s\n' "$MAXINE_AGENTS_FINAL_OUT" | awk '
        $1 == "ok:" {
            u = ""; c = ""
            for (i = 3; i <= NF; i++) {
                if (substr($i, 1, 4) == "url=") u = substr($i, 5)
                else if (substr($i, 1, 8) == "compare=") c = substr($i, 9)
            }
            if (u != "") { printf "- `%s`: %s", $2, u; if (c != "") printf " (compare: %s)", c; printf "\n" }
            else printf "- `%s`: on the remote (no web link: the remote is not a recognised host)\n", $2
        }
        $1 == "skipped:" { sub(/^skipped: /, ""); printf "- not pushed: %s\n", $0 }')
    [ "$_dfp_rc" -eq 0 ] || return 1
    case "$MAXINE_AGENTS_FINAL_OUT" in *"refused:"*) return 1 ;; esac
    return 0
}

# devloop_final_link_for <branch> -- "<url> (compare: <url>)" of one branch from the last
# devloop_final_push, empty when it has none (a local-only skip, or a remote with no web UI).
devloop_final_link_for() {
    printf '%s\n' "$MAXINE_AGENTS_FINAL_OUT" | awk -v b="${1:-}" '
        $1 == "ok:" && $2 == b {
            u = ""; c = ""
            for (i = 3; i <= NF; i++) {
                if (substr($i, 1, 4) == "url=") u = substr($i, 5)
                else if (substr($i, 1, 8) == "compare=") c = substr($i, 9)
            }
            if (u != "") { printf "%s", u; if (c != "") printf " (compare: %s)", c; printf "\n" }
            exit
        }'
}
