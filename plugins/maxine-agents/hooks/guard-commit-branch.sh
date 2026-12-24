#!/bin/bash
# PreToolUse hook for `git commit` and `git checkout`/`git switch`. During a parallel-agent batch the
# shared main checkout can silently end up on an agent's branch; advisory briefing does not prevent it,
# so this makes the check mechanical at the moment of damage: the commit or the branch switch.
# On-switch: devloop_enabled. Knob: guards.protectedBranches (default ["main"]); an empty or unresolved
# list degrades to "no branch is protected", a safe no-op. The protected-branch commit leg is off unless
# worktree.required is true, and so is the detach leg; the sentinel legs run whatever it says.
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
#   - BLOCKS, only when worktree.required is true, a command that would detach HEAD in the MAIN checkout:
#     `git checkout --detach`, `git switch --detach`, and `git checkout <word>` where git says the word is a
#     commit and no branch. A linked worktree may be detached; a directory or word that cannot be told passes.
#   - The text of the command decides the commit and switch legs, so a command that only quotes such words is
#     refused like one that runs them: a text does not tell whether some program will run it.
#   - No sentinel, no detaching command and (current branch IS protected, or worktree.required is not true):
#     exit 0, zero friction outside batches and off the protected-branch discipline.

_gcb_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_gcb_dir/../lib/bounded.sh"

devloop_enabled || exit 0
devloop_heartbeat "guard-commit-branch.sh"

payload=$(cat)
cmd=$(_devloop_getpath "$payload" tool_input.command)

is_commit=0
is_branch_op=0
may_detach=0
case "$cmd" in
    *"git commit"*) is_commit=1 ;;
    *"git checkout"*|*"git switch"*) is_branch_op=1 ;;
esac
# Each word has a pattern of its own: *git*switch* costs the square of a long text with many "git" and no "switch".
# The reader does not report a repository or directory named by GIT_DIR or by an option of env or sudo, so such a
# command is not judged.
case "$cmd" in
    *GIT_DIR=*|*"env -"*|*"sudo -"*|*--chdir*) ;;
    *checkout*|*switch*) [[ "$cmd" != *git* || "$(devloop_config worktree.required false)" != true ]] || may_detach=1 ;;
esac
[[ "$is_commit$is_branch_op$may_detach" != 000 ]] || exit 0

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

# --- reading the command -----------------------------------------------------
tab=$'\t'
# _gcb_fits <text> -- takes the text's cost off budget, which bounds the time the reader takes: one for a word, ten
# more for a line, a command or a redirection. rc 1 when it is spent, when the text or a line of it is too long, or
# when awk refuses its bytes.
_gcb_fits() {
    local n
    [[ "${#1}" -le 131072 ]] || return 1
    n=$(printf '%s\n' "$1" | awk '
        length > 16384 { n += 1000000 }
        { n += 10 + 10 * gsub(/[;&|<>()]+/, " "); n += NF }
        END { print n }' 2>/dev/null) || return 1
    budget=$((budget - n))
    [[ "$budget" -ge 0 ]]
}
# _gcb_walk <command> <directory it starts in, empty when that cannot be told> -- sets detach_ref for the first command
# that would, also in a string that a shell or git runs; what cannot be read is not judged
_gcb_walk() {
    local dir="$2" recs line k a cw=""
    local -a args=()
    case "$1" in *checkout*|*switch*) ;; *) return 0 ;; esac
    _gcb_fits "$1" && recs=$(sw_commands "$1" 2>/dev/null) || return 0
    while IFS= read -r line; do
        case "$line" in
            "c$tab"*) _gcb_command; cw="${line#??}"; args=() ;;
            "g$tab"*|"u$tab"*) args[${#args[@]}]="$line" ;;
            "n$tab"*) # <kind> <index> <a string some shell runs>; git may run its string in another repository
                IFS="$tab" read -r _ k _ a _ <<< "$line"
                case "$k" in
                    gh-*|git-*|eval) ;; # _gcb_command joins the words of an eval
                    *) _gcb_walk "$(printf '%b' "$a")" "$dir" ;;
                esac ;;
        esac
    done <<GCB_EOF
$recs
GCB_EOF
    _gcb_command
}
_gcb_command() { # one simple command of _gcb_walk, which holds its cw, args and dir
    case "$cw" in
        "R${tab}git"|"R$tab"*/git) _gcb_git "$dir" ${args[@]+"${args[@]}"} ;;
        "R${tab}cd"|"R${tab}pushd") _gcb_enter "$dir" ${args[@]+"${args[@]}"} ;;
        "R${tab}eval") cw=$(printf '%b ' ${args[@]+"${args[@]#??}"}); _gcb_walk "${cw#-- }" "$dir"; dir="" ;;
        "R${tab}gh") moves=$((moves + 1)) ;; # gh pr checkout
        "R${tab}popd"|"R${tab}source"|"R${tab}."|"U$tab"*"(function)") dir="" ;;
    esac
}
_gcb_enter() { # <directory> <word records> -- sets the caller's dir to where a cd to them leads, empty when unknown
    local from="$1" w
    local -a to=()
    shift
    for w in "$@"; do
        case "$w" in "g$tab~"*) w="u${w#?}" ;; esac
        to[${#to[@]}]="$w"
    done
    dir=""
    [[ -n "$from" ]] && sw_cd_target -w "$from" cd ${to[@]+"${to[@]}"} >/dev/null 2>&1 && dir="$SW_CD_DIR"
}
_gcb_git() { # <directory> <argument records> -- one git command
    local dir="$1" v sub="" word="" words=0 det=0 other=0 dashes=0
    local -a at=()
    shift
    while [[ "$#" -gt 0 ]]; do
        v="${1#??}"; shift
        case "$v" in
            -C) CDPATH='' _gcb_enter "$dir" "${1:-}"; shift ;;
            --git-dir) v="${1:-}"; at=("--git-dir=${v#??}"); shift ;;
            --git-dir=*) at=("$v") ;;
            -c|--work-tree) shift ;;
            -*) ;;
            checkout|switch) sub="$v"; moves=$((moves + 1)); break ;;
            # the directory of a later command may be a repository that does not exist yet
            init|clone|submodule) judged=20; return 0 ;;
            *) return 0 ;;
        esac
    done
    [[ -n "$sub" && -n "$dir" && -z "$detach_ref" ]] || return 0
    for v in "$@"; do
        if [[ "$dashes" -eq 1 ]]; then words=2; continue; fi
        case "${v#??}" in
            --) dashes=1 ;;
            --detach|-d) det=1 ;;
            -q|--quiet|-f|--force|-m|--merge|--progress|--no-progress) ;;
            -?*) other=1 ;;
            *) words=$((words + 1)); [[ "$words" -gt 1 ]] || word="$v" ;;
        esac
    done
    at=(-C "$dir" ${at[@]+"${at[@]}"})
    [[ "$det" -eq 1 || "$sub" = checkout && "$words" -eq 1 && "$other" -eq 0 ]] || return 0
    # git is asked about 20 commands and for 20 seconds at most: a hook that runs into its time limit refuses nothing
    [[ "$judged" -lt 20 && "$SECONDS" -lt 20 ]] || return 0
    judged=$((judged + 1))
    [[ "$judged" -gt 1 ]] || main_git=$(git -C "$(_devloop_repo_root)" rev-parse --absolute-git-dir 2>/dev/null)
    # the main checkout only: no other repository is asked about the word
    v=$(git "${at[@]}" rev-parse --absolute-git-dir 2>/dev/null)
    [[ -n "$v" && "$v" = "$main_git" ]] || return 0
    [[ "$det" -eq 1 ]] || _gcb_is_commit "$dir" "$dashes" "$word" "${at[@]}" || return 0
    v="${word#??}"
    case "$word" in "u$tab"*) printf -v detach_ref '%b' "$v" ;; *) printf -v detach_ref '%q' "${v:-HEAD}" ;; esac
}
# _gcb_is_commit <directory> <1 when -- follows> <word record> <git options that name the repository> -- rc 0 when
# `git checkout <word>` detaches HEAD there: git finds a commit under the word, and no branch. HEAD stays where it
# is; a word that is also a file is ambiguous to git, which refuses it unless -- follows. In a partial clone git would
# fetch an object that is not there: the variable forbids it, and the time box ends it for a git that ignores that.
_gcb_is_commit() {
    local dir="$1" dashes="$2" word="${3#??}" name
    local -x GIT_NO_LAZY_FETCH=1
    case "$3" in "u$tab"*|"g${tab}HEAD"|"g$tab@") return 1 ;; esac
    shift 3
    [[ "$word" != - ]] || word='@{-1}'
    name="$word"
    # @{-<n>} is the n-th branch before this one, or the commit when HEAD was detached; an earlier switch changes it
    case "$word" in '@{-'*)
        [[ "$moves" -eq 1 ]] || return 1
        name=$(git "$@" check-ref-format --branch "$word" 2>/dev/null) || name="$word" ;;
    esac
    devloop_bounded 3 git "$@" rev-parse --verify --quiet --end-of-options "$word^{commit}" >/dev/null 2>&1 </dev/null
    case "$?" in 0) ;; 124) judged=20; return 1 ;; *) return 1 ;; esac # 124: it would stall again
    devloop_bounded 3 git "$@" show-ref --verify --quiet "refs/heads/$name" 2>/dev/null </dev/null
    [[ "$?" -eq 1 ]] || return 1 # 1 is git's "no such branch"; any other failure tells nothing
    [[ "$dashes" -eq 1 ]] || [[ ! -e "$dir/$word" && ! -L "$dir/$word" ]]
}

payload_cwd=$(_devloop_getpath "$payload" cwd)

# --- detach guard: the main checkout stays on a branch ----------------------
# In a subshell, so that a walk that fails leaves the command to the legs below. detach_ref is ready to be pasted.
detach_ref=""; budget=2000; judged=0; moves=0; main_git=""; SECONDS=0
[[ "$may_detach" -eq 0 ]] || detach_ref=$(_gcb_walk "$cmd" "${payload_cwd:-$PWD}" >/dev/null; printf '%s' "$detach_ref")
if [[ -n "$detach_ref" ]]; then
    root=$(_devloop_repo_root)
    {
        echo "[guard-commit-branch] BLOCKED: this command would detach HEAD at '$detach_ref' in the MAIN checkout,"
        echo "which every session and agent of this checkout shares. Look at that commit in a scratch worktree:"
        printf '  git -C %q worktree add --detach %q %s\n' "$root" "$root/$(devloop_config worktree.root .claude/worktrees)/scratch-$$" "$detach_ref"
        echo "This check is on because worktree.required is true."
    } >&2
    exit 2
fi
[[ "$is_commit$is_branch_op" != 00 ]] || exit 0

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
