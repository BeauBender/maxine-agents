#!/bin/bash
# PreToolUse guard: all work must happen in a git worktree. On-switch: devloop_enabled (repo has
# .claude/maxine-agents.json, not disabled). Per-guard knob: worktree.required (default false: off until a
# consumer opts in; see docs/config-spec.md, missing-knob table, "ambient guard").
# Why: the single MAIN checkout is shared across concurrent autonomous sessions, and mutating repo files
# there causes real damage (a stray `git add` sweeping another session's uncommitted work into the wrong
# PR; commits landing on the wrong branch). What it blocks and allows: the block after `set` below.
# Fail open: any error, missing tool, or ambiguity exits 0. A guard hiccup must never wedge legitimate
# worktree work; it only blocks a clearly-identified main-checkout mutation.
set -uo pipefail

# BLOCKS a mutating repo-file op issued FROM the main checkout:
#   - Edit / Write / MultiEdit / NotebookEdit whose target path is inside the repo tree, and
#   - Bash running a `git commit`/`add`/`rm`/`mv`/`apply`/`restore`-class op.
# ALLOWS (tight exception list):
#   - the same ops from any worktree (the intended workflow);
#   - a Bash `git` mutation that explicitly targets a registered linked worktree via `-C <path>`
#     (canonicalized, matched against registered worktree roots, never a string-prefix match) and carries
#     no repo-redirect (`--git-dir`/`--work-tree`/env `GIT_DIR=`.../`-c core.gitdir=`...) and no shell
#     chaining;
#   - Edit/Write/NotebookEdit targets OUTSIDE the repo tree;
#   - Edit/Write/NotebookEdit targets whose RESOLVED path lies inside a registered linked worktree, even
#     when the payload's cwd is still pinned to the main checkout;
#   - Edit/Write/NotebookEdit targets whose fully resolved real location lies inside the repo's own
#     `.claude/memory/` (the memory bridge's sanctioned main-checkout write path; see
#     sync-shared-memory.sh);
#   - the `.claude/.iteration-blocked` escape-hatch sentinel;
#   - read-only Bash (git fetch/status/log, reads), `claim-card.sh`;
#   - this plugin's own kanban scripts (`kanban.sh`, matched by basename so it is caught whether invoked
#     via the plugin root or a repo-local shim);
#   - `git worktree` management;
#   - `gh issue`/`gh label` (the Issues-backed kanban path: same trust tier as kanban.sh, neither touches
#     a git-tracked path).

_rw_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rw_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rw_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_rw_dir/../lib/jurisdiction.sh"

devloop_enabled || exit 0
devloop_heartbeat "require-worktree.sh"
[ "$(devloop_config worktree.required false)" = "true" ] || exit 0

payload=$(cat 2>/dev/null) || exit 0
# No jq gate: _devloop_getpath below falls back to the bundled devloop-json.awk
# parser, which handles this payload (incl. nested tool_input.*), so an opted-in
# worktree.required guard stays enforced on machines without jq. git IS required.
command -v git >/dev/null 2>&1 || exit 0

tool=$(_devloop_getpath "$payload" tool_name)
cwd=$(_devloop_getpath "$payload" cwd)
[[ -n "$cwd" && -d "$cwd" ]] || exit 0
cd "$cwd" 2>/dev/null || exit 0

# Discriminator (symlink-robust): a linked worktree's git-dir is
# <main>/.git/worktrees/<name>; the main checkout's is <main>/.git.
git_dir=$(git rev-parse --git-dir 2>/dev/null) || exit 0
git_dir_abs=$(cd "$git_dir" 2>/dev/null && pwd -P) || exit 0
case "$git_dir_abs" in
  */worktrees/*) exit 0 ;;   # a linked worktree → allow (the intended workflow)
esac

# We ARE in the main checkout. Its root is the parent of the shared git dir.
main_root=$(cd "$git_dir_abs/.." 2>/dev/null && pwd -P) || exit 0

# --- target-path worktree membership --------------------------------------
# Print canonicalized roots of registered LINKED worktrees (never the main
# entry, which `git worktree list --porcelain` always lists first).
worktree_roots() {
    local first=1 line path listing
    listing=$(git worktree list --porcelain 2>/dev/null)
    while IFS= read -r line; do
        case "$line" in
            worktree\ *)
                path="${line#worktree }"
                if [[ "$first" -eq 1 ]]; then
                    first=0
                    continue
                fi
                (cd "$path" 2>/dev/null && pwd -P)
                ;;
        esac
    done <<EOF
$listing
EOF
}

# target_allowed_by_worktree <raw-path>: true iff the CANONICALIZED
# directory containing <raw-path> is a registered linked worktree root or
# lies under one.
target_allowed_by_worktree() {
    local raw="$1" abs dir canon root roots
    [[ -n "$raw" ]] || return 1
    if [[ "$raw" == /* ]]; then
        abs="$raw"
    else
        abs="$(pwd -P)/$raw"
    fi
    dir="${abs%/*}"
    [[ -n "$dir" ]] || dir="/"
    canon=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
    [[ -n "$canon" ]] || return 1
    roots=$(worktree_roots)
    while IFS= read -r root; do
        [[ -n "$root" ]] || continue
        case "$canon" in
            "$root"|"$root"/*) return 0 ;;
        esac
    done <<EOF
$roots
EOF
    return 1
}

# --- .claude/memory/** exemption (memory bridge sanctioned write path) ----
memory_dir_canon() {
    (cd "$main_root/.claude/memory" 2>/dev/null && pwd -P)
}

# _canon_full <path>: fully resolve <path> (dir AND leaf symlinks, bounded
# to 32 hops). Returns 1 (unresolvable) if any component can't be resolved —
# falls through to the ordinary block, never a false allow.
_canon_full() {
    local path="$1" dir base link hops=0
    while [[ -L "$path" ]]; do
        hops=$((hops + 1))
        [[ "$hops" -le 32 ]] || return 1
        link=$(readlink "$path") || return 1
        if [[ "$link" == /* ]]; then
            path="$link"
        else
            dir="${path%/*}"
            [[ -n "$dir" && "$dir" != "$path" ]] || dir="."
            path="$dir/$link"
        fi
    done
    if [[ -d "$path" ]]; then
        (cd "$path" 2>/dev/null && pwd -P)
    else
        dir="${path%/*}"
        base="${path##*/}"
        [[ -n "$dir" && "$dir" != "$path" ]] || dir="."
        dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
        [[ -n "$dir" ]] || return 1
        printf '%s/%s\n' "$dir" "$base"
    fi
}

target_allowed_by_memory_dir() {
    local raw="$1" abs canon mroot
    [[ -n "$raw" ]] || return 1
    mroot=$(memory_dir_canon) || return 1
    [[ -n "$mroot" ]] || return 1
    if [[ "$raw" == /* ]]; then
        abs="$raw"
    else
        abs="$(pwd -P)/$raw"
    fi
    canon=$(_canon_full "$abs") || return 1
    [[ -n "$canon" ]] || return 1
    case "$canon" in
        "$mroot"|"$mroot"/*) return 0 ;;
    esac
    return 1
}

# --- Bash `git` mutation — ALLOW-LIST, default BLOCK -----------------------
# A git-mutation-SHAPED command is BLOCKED BY DEFAULT and allowed ONLY when
# it matches the one strict, provably-safe shape:
#     [benign-env] {git|command git} -C <registered-worktree> [safe -c…] <verb>
# with NO repo-redirect and NO shell chaining. A block-list (detect `git`,
# block unless `-C` resolves into a worktree) cannot enumerate every
# invocation shape — `env … git`, `/usr/bin/git`, `sh -c '…'` all evade a
# leading-token parser. So instead: recognise the ONE safe shape; refuse
# (fail closed) everything else that merely LOOKS git-ish + mutating.
_parse_git_cmd() {
    _GIT_SUBCMD=""; _GIT_CPATH=""; _GIT_HAS_REDIRECT=0
    local cmd="$1"
    case "$cmd" in
        *'&&'*|*'||'*|*';'*|*'|'*|*'`'*|*'$('*|*$'\n'*) return 1 ;;
    esac
    local -a toks=()
    read -ra toks <<< "$cmd"
    local start=0 n="${#toks[@]}"
    while [[ "$start" -lt "$n" ]]; do
        case "${toks[$start]}" in
            GIT_DIR=*|GIT_WORK_TREE=*|GIT_COMMON_DIR=*|GIT_INDEX_FILE=*|GIT_OBJECT_DIRECTORY=*|GIT_ALTERNATE_OBJECT_DIRECTORIES=*) _GIT_HAS_REDIRECT=1; start=$((start + 1)) ;;
            [A-Za-z_][A-Za-z0-9_]*=*) start=$((start + 1)) ;;
            *) break ;;
        esac
    done
    if [[ "${toks[$start]:-}" == "command" ]]; then
        start=$((start + 1))
    fi
    [[ "${toks[$start]:-}" == "git" ]] || return 1
    local tok t lc expect_path=0 expect_skip=0 skip_c=0 idx=0
    for tok in "${toks[@]:$start}"; do
        idx=$((idx + 1))
        [[ "$idx" -eq 1 ]] && continue
        t="$tok"
        t="${t#[\"\']}"; t="${t%[\"\']}"
        if [[ "$expect_path" -eq 1 ]]; then
            _GIT_CPATH="$t"; expect_path=0; continue
        fi
        if [[ "$expect_skip" -eq 1 ]]; then
            if [[ "$skip_c" -eq 1 ]]; then
                lc=$(printf '%s' "$t" | tr '[:upper:]' '[:lower:]')
                case "$lc" in
                    core.gitdir=*|core.worktree=*) _GIT_HAS_REDIRECT=1 ;;
                esac
                skip_c=0
            fi
            expect_skip=0; continue
        fi
        case "$t" in
            -C) expect_path=1 ;;
            --git-dir|--work-tree) _GIT_HAS_REDIRECT=1; expect_skip=1 ;;
            --git-dir=*|--work-tree=*) _GIT_HAS_REDIRECT=1 ;;
            -c) expect_skip=1; skip_c=1 ;;
            --namespace|--super-prefix|--config-env) expect_skip=1 ;;
            -*) : ;;
            *)  _GIT_SUBCMD="$t"; break ;;
        esac
    done
    return 0
}

_is_mut_verb() {
    case "$1" in
        commit|add|rm|mv|apply|restore) return 0 ;;
    esac
    return 1
}

_looks_gitish_with_write_verb() {
    local cmd="$1" tok t has_git=0 has_verb=0
    local -a toks=()
    read -ra toks <<< "$cmd"
    [[ "${#toks[@]}" -gt 0 ]] || return 1
    for tok in "${toks[@]}"; do
        t="$tok"
        t="${t#[\"\']}"; t="${t%[\"\']}"
        case "$t" in
            git|*/git) has_git=1 ;;
        esac
        _is_mut_verb "$t" && has_verb=1
    done
    [[ "$has_git" -eq 1 && "$has_verb" -eq 1 ]]
}

_cpath_in_worktree() {
    local cpath="$1" abs canon root roots
    [[ -n "$cpath" ]] || return 1
    if [[ "$cpath" == /* ]]; then
        abs="$cpath"
    else
        abs="$(pwd -P)/$cpath"
    fi
    canon=$(cd "$abs" 2>/dev/null && pwd -P) || return 1
    [[ -n "$canon" ]] || return 1
    roots=$(worktree_roots)
    while IFS= read -r root; do
        [[ -n "$root" ]] || continue
        case "$canon" in
            "$root"|"$root"/*) return 0 ;;
        esac
    done <<EOF
$roots
EOF
    return 1
}

block() {
    local wt_root
    wt_root=$(devloop_config worktree.root ".claude/worktrees")
    {
        echo "[require-worktree] BLOCKED: all work must happen in a git worktree."
        echo "You're in the shared MAIN checkout ($main_root), used by concurrent sessions —"
        echo "a stray mutation here can sweep another session's uncommitted work into your PR."
        echo "Start a worktree first:  EnterWorktree"
        echo "  (or: git worktree add $wt_root/<name> -b <branch> origin/main )"
        echo "then retry there. Allowed in the main checkout: reads, git fetch/status/log,"
        echo "claim-card.sh, kanban.sh, gh issue/label, git worktree management,"
        echo "and Edit/Write into .claude/memory/**."
    } >&2
    exit 2
}

case "$tool" in
  Edit|Write|MultiEdit|NotebookEdit)
    if [[ "$tool" == "NotebookEdit" ]]; then
      fp=$(_devloop_getpath "$payload" tool_input.notebook_path)
    else
      fp=$(_devloop_getpath "$payload" tool_input.file_path)
    fi
    [[ -n "$fp" ]] || exit 0
    target_allowed_by_worktree "$fp" && exit 0
    target_allowed_by_memory_dir "$fp" && exit 0
    if [[ "$fp" == /* ]]; then
      abs="$fp"
    else
      abs="$(pwd -P)/$fp"
    fi
    case "$abs" in
      "$main_root"/*) ;;
      *) exit 0 ;;
    esac
    [[ "$abs" == "$main_root/.claude/.iteration-blocked" ]] && exit 0
    block
    ;;
  Bash)
    cmd=$(_devloop_getpath "$payload" tool_input.command)
    # Jurisdiction: skip entirely when the command's effective target (its
    # cd/-C, or cwd if neither) positively, cleanly resolves OUTSIDE this
    # repo (e.g. an agent working entirely in a foreign repo via
    # `cd <foreign> && git commit`). Fails OPEN (stays enforced) on any
    # ambiguity. See lib/jurisdiction.sh.
    hook_in_jurisdiction "$(hook_effective_target "$cmd" "$cwd")" || exit 0
    case "$cmd" in
      *"kanban.sh"*)     exit 0 ;;
      *"git worktree"*)  exit 0 ;;
      *"gh issue "*)     exit 0 ;;
      *"gh label "*)     exit 0 ;;
    esac
    is_git_mut=0
    strict_ok=0
    if _parse_git_cmd "$cmd"; then
      _is_mut_verb "$_GIT_SUBCMD" && is_git_mut=1
      if [[ "$is_git_mut" -eq 1 ]] && [[ "$_GIT_HAS_REDIRECT" -eq 0 ]] && _cpath_in_worktree "$_GIT_CPATH"; then
        strict_ok=1
      fi
    else
      _looks_gitish_with_write_verb "$cmd" && is_git_mut=1
    fi
    if [[ "$is_git_mut" -eq 1 ]]; then
      [[ "$strict_ok" -eq 1 ]] && exit 0
      block
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
exit 0
