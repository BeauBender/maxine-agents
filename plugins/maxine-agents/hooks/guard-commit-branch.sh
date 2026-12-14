#!/bin/bash
# PreToolUse hook for `git commit` and `git checkout`/`git switch`. During a parallel-agent batch the
# shared main checkout can silently end up on an agent's branch; advisory briefing does not prevent it,
# so this makes the check mechanical at the moment of damage: the commit or the branch switch.
# On-switch: devloop_enabled. Knob: guards.protectedBranches (default ["main"]); an empty or unresolved
# list degrades to "no branch is protected", a safe no-op. The protected-branch commit leg is off unless
# worktree.required is true; the sentinel legs run whatever it says.
# Note for agents in their own worktrees: the branch is resolved from the command's cwd, so an agent
# inside a linked worktree is on its own branch there; the block applies only when the cwd's repo
# toplevel is the MAIN checkout, so agent commits keep flowing.
# What it blocks: the block after `set` below.
set -uo pipefail

# What it does:
#   - Inspects commands containing `git commit`, `git checkout`, or `git switch`.
#   - BLOCKS `git commit`, only when worktree.required is true, when the current branch is NOT one of
#     guards.protectedBranches: the main checkout must be on a protected branch to commit. With
#     worktree.required unset or false this leg is off and a commit on any branch passes it.
#   - BLOCKS `git commit` when `.claude/.expected-branch` exists and the current branch differs from its
#     first line (unconditional: a self-gating sentinel file, not knob-driven).
#   - BLOCKS `git checkout -b <branch>`, `git switch -c <branch>`, plain `git checkout <branch>`, and
#     `git switch <branch>` FROM the main checkout when `.claude/.expected-branch` EXISTS and the target
#     branch differs (unconditional, same sentinel).
#   - No sentinel and (current branch IS protected, or worktree.required is not true): exit 0, zero
#     friction outside batches and off the protected-branch discipline.

_gcb_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/jurisdiction.sh"

devloop_enabled || exit 0
devloop_heartbeat "guard-commit-branch.sh"

payload=$(cat)
cmd=$(_devloop_getpath "$payload" tool_input.command)

is_commit=0
is_branch_op=0
case "$cmd" in
    *"git commit"*) is_commit=1 ;;
    *"git checkout"*|*"git switch"*) is_branch_op=1 ;;
    *) exit 0 ;;
esac

# --- multi-line sentinel helpers ---------------------------------------------
# .claude/.expected-branch may hold SEVERAL allowed branches (one per
# line; blank lines + #-comments ignored) so a swarm can express "these N
# branches are legitimately in flight". A single-line file holds one allowed
# branch, the original format.
_gcb_branch_allowed() {
    # _gcb_branch_allowed <sentinel> <branch> -- rc 0 iff listed.
    local sentinel="$1" branch="$2" line
    while IFS= read -r line; do
        line=$(printf '%s' "$line" | tr -d '[:space:]')
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == "$branch" ]] && return 0
    done < "$sentinel"
    return 1
}
_gcb_sentinel_summary() {
    # First allowed entry, "+N more" when several -- for block messages.
    local sentinel="$1" first="" n=0 line
    while IFS= read -r line; do
        line=$(printf '%s' "$line" | tr -d '[:space:]')
        [[ -z "$line" || "$line" == \#* ]] && continue
        n=$((n + 1))
        [[ -z "$first" ]] && first="$line"
    done < "$sentinel"
    [[ -z "$first" ]] && return 0
    if [[ "$n" -gt 1 ]]; then
        printf '%s (+%d more)' "$first" $((n - 1))
    else
        printf '%s' "$first"
    fi
}

payload_cwd=$(_devloop_getpath "$payload" cwd)

hook_in_jurisdiction "$(hook_effective_target "$cmd" "$payload_cwd")" || exit 0

if [[ -n "$payload_cwd" && -d "$payload_cwd" ]]; then
    cd "$payload_cwd" || exit 0
fi

toplevel=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
git_common=$(git rev-parse --git-common-dir 2>/dev/null) || exit 0
git_common_abs=$(cd "$git_common" 2>/dev/null && pwd) || exit 0
main_root=$(dirname "$git_common_abs")

# Only police ops made FROM the main checkout. An agent operating inside its
# own worktree (toplevel != main_root) is the intended workflow.
if [[ "$toplevel" != "$main_root" ]]; then
    exit 0
fi

cur=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")

# --- commit guard: current branch must be a protected branch --------------
# Part of the worktree.required discipline: it runs only when that knob is
# true, so a repo that never asked for the worktree workflow can commit on any
# branch. The sentinel leg below runs whatever the knob says.
if [[ $is_commit -eq 1 ]]; then
    protected_raw=$(devloop_config guards.protectedBranches '["main"]')
    if [[ "$(devloop_config worktree.required false)" = true ]] \
        && [[ -n "$protected_raw" ]] && ! printf '%s' "$protected_raw" | grep -qF "\"$cur\""; then
        {
            echo "[guard-commit-branch] BLOCKED: the main checkout is on branch '$cur',"
            echo "which is not in guards.protectedBranches ($protected_raw)."
            echo "A commit here would land on the wrong branch (this class of bug needed"
            echo "cherry-pick recovery before). Check out a protected branch first, or"
            echo "commit from inside a worktree."
            echo "This check is on because worktree.required is true; set guards.protectedBranches to the branches you commit on."
        } >&2
        exit 2
    fi

    sentinel="$main_root/.claude/.expected-branch"
    if [[ -f "$sentinel" ]]; then
        want=$(_gcb_sentinel_summary "$sentinel")
        if [[ -n "$want" ]] && ! _gcb_branch_allowed "$sentinel" "$cur"; then
            {
                echo "[guard-commit-branch] BLOCKED: a parallel batch is in flight (.claude/.expected-branch"
                echo "allows '$want') but the main checkout is on '$cur'. An agent may have switched"
                echo "the branch underneath you. Verify with 'git branch --show-current', switch"
                echo "back (or update/remove the sentinel if the change is intentional), then retry."
            } >&2
            exit 2
        fi
    fi
fi

# --- branch create/switch guard --------------------------------------------
# During an orchestrated run (.expected-branch exists), block any
# checkout/switch that would land the MAIN checkout on a non-expected
# branch. Implementers must operate in isolated worktrees.
if [[ $is_branch_op -eq 1 ]]; then
    sentinel="$main_root/.claude/.expected-branch"
    if [[ -f "$sentinel" ]]; then
        want=$(_gcb_sentinel_summary "$sentinel")
        target_branch=""
        if [[ "$cmd" =~ git[[:space:]]+checkout[[:space:]]+-b[[:space:]]+([^[:space:]]+) ]]; then
            target_branch="${BASH_REMATCH[1]}"
        elif [[ "$cmd" =~ git[[:space:]]+switch[[:space:]]+-c[[:space:]]+([^[:space:]]+) ]]; then
            target_branch="${BASH_REMATCH[1]}"
        elif [[ "$cmd" =~ git[[:space:]]+checkout[[:space:]]+([^[:space:]-][^[:space:]]*) ]]; then
            target_branch="${BASH_REMATCH[1]}"
        elif [[ "$cmd" =~ git[[:space:]]+switch[[:space:]]+([^[:space:]-][^[:space:]]*) ]]; then
            target_branch="${BASH_REMATCH[1]}"
        fi

        if [[ -n "$target_branch" && -n "$want" ]] && ! _gcb_branch_allowed "$sentinel" "$target_branch"; then
            {
                echo "[guard-commit-branch] BLOCKED: implementer git op in the MAIN checkout during an"
                echo "orchestrated run (.claude/.expected-branch allows '$want') — tried to checkout/switch"
                echo "to '$target_branch' in the main checkout. Implementers MUST run in isolated"
                echo "worktrees (isolation: \"worktree\"). Re-spawn this implementer with isolation: \"worktree\"."
            } >&2
            exit 2
        fi
    fi
fi

exit 0
