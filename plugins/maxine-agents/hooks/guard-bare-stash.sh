#!/bin/bash
# PreToolUse guard: warns on a bare `git stash` / `git stash pop` in a repo that currently has 2+
# worktrees checked out. On-switch: devloop_enabled AND guards.stashInWorktrees = "true" (default false:
# off until a consumer opts in, the same ambient-guard rationale as deny-agent-background.sh).
# Why: `refs/stash` is ONE shared stack across every worktree of a repo (they share `.git`), so a bare
# `git stash pop` in one worktree can silently absorb an unrelated concurrent agent's uncommitted work
# with no conflict signal if the touched files do not overlap.
# Advisory only: warn, never block (a false positive costs one stderr line, never a stalled workflow).
# Fail open: a malformed or missing payload field, missing git, or ambiguity skips the warning
# unexamined (the opposite of require-worktree.sh's block-by-default, since this hook only warns).
set -uo pipefail

# Detection (a heuristic substring/case-glob scan, the same lightweight idiom as guard-commit-branch.sh
# and deny-agent-background.sh, not the full tokenizer require-worktree.sh needs for its
# allow-list-or-block contract; a warn-only guard does not need that precision):
#   - `git stash pop` (any form): always flagged, it drops the popped entry unconditionally, tagged or not.
#   - `git stash push` without a `-m`/`--message`: flagged (untagged, hard to identify later).
#   - a bare `git stash` with no recognized subcommand (the implicit-push shape, equally untagged): flagged.
#   - `git stash apply` (never drops or mutates the stack) and every other named subcommand (`list`,
#     `show`, `branch`, `drop`, `clear`, `save`, `store`, `create`, `export`, `import`) are sanctioned, no
#     warning; so is a `push -m`.
# Scope: fires only when the repo currently has 2+ worktrees registered (`git worktree list`: main plus
# at least one linked), i.e. the shared stash is actually at risk, whether the command runs from the main
# checkout or a linked worktree (both share the same stack).

_bs_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_bs_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_bs_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_bs_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_bs_dir/../lib/hook-advise.sh" 2>/dev/null || true

devloop_enabled || exit 0
devloop_heartbeat "guard-bare-stash.sh"
[ "$(devloop_config guards.stashInWorktrees false)" = "true" ] || exit 0

payload=$(cat 2>/dev/null) || exit 0

tool=$(_devloop_getpath "$payload" tool_name)
[ "$tool" = "Bash" ] || exit 0

cmd=$(_devloop_getpath "$payload" tool_input.command)
[ -n "$cmd" ] || exit 0

case "$cmd" in
    *stash*) ;;
    *) exit 0 ;;
esac

cwd=$(_devloop_getpath "$payload" cwd)

hook_in_jurisdiction "$(hook_effective_target "$cmd" "$cwd")" || exit 0

if [ -n "$cwd" ] && [ -d "$cwd" ]; then
    cd "$cwd" 2>/dev/null || exit 0   # unreadable cwd: fail open, like every other early exit here
fi

command -v git >/dev/null 2>&1 || exit 0
git rev-parse --show-toplevel >/dev/null 2>&1 || exit 0

# Only a "worktree-shared" repo (2+ worktrees registered right now) carries
# the risk this guard exists for.
wt_count=$(git worktree list --porcelain 2>/dev/null | grep -c '^worktree ')
case "$wt_count" in ''|*[!0-9]*) exit 0 ;; esac
[ "$wt_count" -ge 2 ] || exit 0

reason=""
case "$cmd" in
    *"stash pop"*)
        reason="bare 'git stash pop' -- drops the popped entry unconditionally, tagged or not"
        ;;
    *"stash push"*)
        case "$cmd" in
            *"-m "*|*"--message"*) ;;   # tagged push -- sanctioned
            *) reason="'git stash push' with no -m <tag> -- hard to identify later" ;;
        esac
        ;;
    *"stash apply"*|*"stash list"*|*"stash show"*|*"stash branch"*|*"stash drop"*|*"stash clear"*|*"stash save"*|*"stash store"*|*"stash create"*|*"stash export"*|*"stash import"*)
        ;;   # sanctioned / out of this guard's scope
    *"stash"*)
        reason="bare 'git stash' -- implicit untagged push"
        ;;
esac

[ -n "$reason" ] || exit 0

# The agent never sees stderr from an exit-0 hook; the advice goes out as PreToolUse
# additionalContext JSON on stdout (lib/hook-advise.sh), with no permission decision.
hook_advise PreToolUse "[guard-bare-stash] $reason. refs/stash is ONE shared stack across every worktree of this repo (they share .git) -- a bare pop/untagged push here can silently absorb (or later be mistaken for) another concurrent worktree-agent's uncommitted work. Prefer: git stash push -m <tag>  +  git stash apply <ref>, or just commit a WIP instead of stashing. (advisory, not blocking)" 2>/dev/null || true
exit 0
