#!/bin/bash
# Stop hook: commit + push any changes in .claude/memory/ to the shared git-tracked store so every
# session/machine stays in sync. On-switch: devloop_enabled AND memory.shared = "true" (default false).
# Only acts when the current branch is one of guards.protectedBranches (default ["main"]): a worktree
# session does not push memory directly (ship such edits via PR; see the README / durability doc).
# A code-ahead origin does not defer: the memory change alone is pushed onto origin's tip (below).
# Failure reporting: every real failure leg (git status, add, commit, push, the pull --rebase retry) gets
# a one-line stderr notice prefixed "sync-shared-memory:" and a structured breadcrumb as the LAST line
# this invocation appends to .claude/.memory-sync.log: <ISO-ts> <leg> <ok|fail> <one-line detail>.
# devloop-doctor.sh's memory-durability check and check-plugin-infra.sh's consumer-enabled leg tail that
# log and surface a `fail` last line. A successful sync logs exactly one `ok` line, so the log stays
# greppable for recency (`tail -1`). Non-blocking: always exits 0. Bash-3.2-safe.
# Drift handling, silent legs and the redaction scan: the block after `set` below.
set -uo pipefail

# A rejected push never pulls unreviewed code into local main. The hook fetches first; if origin brings
# any change outside merge.allowedDrift (default .claude/memory/* -- memory-only, NOT gate.docOnlyGlobs: a
# docs/ or *.md change is still text nobody here pulled), it builds one commit on the fetched tip whose
# .claude/memory/ is a three-way merge (base: the local commit the last such push carried, named by its
# Memory-Of: line and vetted in _ssm_memory_base, else the merge base; then HEAD and that tip), content-merged per note where both sides
# changed it (MEMORY.md keeps both sides' lines), using a private index, and pushes it with a lease on the
# fetched sha. Nothing to add pushes nothing. A refused push gets one retry from a fresh fetch; then, or
# on a conflicting note, it keeps the memory commit local, prints one stderr line and logs a
# `pull-deferred fail` breadcrumb. Memory-only drift is rebased in and pushed.
# Legs that stay silent-but-logged on purpose (policy, not failure): devloop_enabled/memory.shared off (the
# on-switch), a non-protected branch (worktree sessions do not push memory directly by design), nothing
# dirty under .claude/memory/. `_devloop_repo_root` (lib/config.sh) always resolves to some path (falling
# back to plain `pwd`), so its own `|| exit 0` is unreachable in practice. The harness-symlink leg lives
# in the separate setup-shared-memory.sh and is surfaced loudly by devloop-doctor.sh's memory-chain WARN.
# Before committing into a repository whose origin is not private (public, or a visibility that cannot be
# determined), every dirty memory note is scanned against the redaction deny-list (lib/redact.sh,
# docs/redaction.md). On a hit nothing is committed or pushed: one stderr line per hit names the note, its
# line and the token to rewrite, and a `redact fail` breadcrumb is logged; the next Stop retries once the
# note is clean. Memory for a public repo is still synced when clean: the decision is "scan and hold",
# not "never commit memory to a public repo" (docs/redaction.md says why).

_ssm_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ssm_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_ssm_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_ssm_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_ssm_dir/../lib/redact.sh"

devloop_enabled || exit 0
devloop_heartbeat "sync-shared-memory.sh"
[ "$(devloop_config memory.shared false)" = "true" ] || exit 0

# Drain the unused hook payload only as a hook (hooks.json passes --hook);
# a direct call may hold stdin open forever.
if [ "${1:-}" = "--hook" ]; then
    cat >/dev/null 2>&1 || true
fi

main_root=$(_devloop_repo_root) || exit 0
[ -n "$main_root" ] || exit 0

log="$main_root/.claude/.memory-sync.log"

# FD 3: a duplicate of the REAL stderr, taken before the `{ ... } 2>&1`
# group below reassigns fd 2 into the log file. A bare `>&2` INSIDE that
# group would just become another log line, not a visible notice — that
# silent swallow would hide a push failure. Writes to
# `>&3` bypass the group's own redirect and reach the real stderr.
exec 3>&2

# _ssm_notice <leg> <detail> -- one-line, prefixed, to the real stderr (fd 3).
_ssm_notice() {
    printf 'sync-shared-memory: %s: %s\n' "$1" "$2" >&3
}
# _ssm_redact_hits -- the redaction scan of the dirty memory notes. Prints one
# `<note>:<line>\t<token>` per hit when origin is not private; nothing when it is private or
# the notes are clean. rc 3 when the scan cannot run (the caller then holds the sync).
_ssm_redact_hits() {
    local targets entries list rec f rc=0 skipnext=0
    [ "$(devloop_config redact.enabled true)" = "false" ] && return 0
    targets=$(devloop_redact_remote_slugs "$main_root" origin)
    [ -n "$targets" ] || targets="?origin"
    # shellcheck disable=SC2086 # one slug per word
    devloop_redact_all_private $targets && return 0
    # never fetched (gh offline or signed out): nothing proves the notes clean
    devloop_redact_known || return 4
    entries=$(mktemp "${TMPDIR:-/tmp}/devloop-ssm-redact.XXXXXX") || return 3
    list=$(mktemp "${TMPDIR:-/tmp}/devloop-ssm-list.XXXXXX") || { rm -f "$entries"; return 3; }
    devloop_redact_entries > "$entries" 2>/dev/null || { rm -f "$entries" "$list"; return 3; }
    # NUL-separated: a path git would quote (spaces, non-ASCII) is read exactly
    git status --porcelain -z -uall -- .claude/memory/ > "$list" 2>/dev/null || { rm -f "$entries" "$list"; return 3; }
    if [ -s "$entries" ]; then
        while IFS= read -r -d '' rec; do
            if [ "$skipnext" -eq 1 ]; then skipnext=0; continue; fi
            case "$rec" in R*|C*) skipnext=1 ;; esac
            case "$rec" in D*|?D*) continue ;; esac
            f="${rec:3}"
            [ -n "$f" ] || continue
            if [ ! -f "$f" ] || [ ! -r "$f" ]; then rc=3; continue; fi
            devloop_redact_scan "$entries" text "$f" "$f"
            [ "$?" -le 1 ] || rc=3
        done < "$list"
    fi
    rm -f "$entries" "$list"
    return "$rc"
}

# _ssm_mem_tree <commit> -- the .claude/memory tree of <commit>, or the empty tree when it has none.
_ssm_mem_tree() {
    local t
    git rev-parse -q --verify "$1^{commit}" >/dev/null 2>&1 || return 1
    t=$(git rev-parse -q --verify "$1:.claude/memory" 2>/dev/null) \
        && [ "$(git cat-file -t "$t" 2>/dev/null)" = "tree" ] && { printf '%s\n' "$t"; return 0; }
    git hash-object -t tree /dev/null
}

# _ssm_memory_base <merge-base> <fetched> -- the commit whose memory the next merge is based on.
# Local main stays diverged after a push onto origin, so the commit-graph merge base never moves;
# each pushed memory commit names the local HEAD it carried (Memory-Of:). Origin's commit text is
# untrusted, so a line counts only on a single-parent "memory: sync" commit that changes nothing
# outside .claude/memory/, naming an ancestor of HEAD that is past the merge base; of those, the one
# that descends from all the others is the base. Anything else falls back to the merge base.
_ssm_memory_base() {
    local commit line c best="" cands="" p
    for commit in $(git rev-list --no-merges --grep='^Memory-Of: ' "$1..$2" 2>/dev/null); do
        [ "$(git rev-list --parents -n 1 "$commit" 2>/dev/null | wc -w | tr -d ' ')" = "2" ] || continue
        git log -1 --format=%s "$commit" 2>/dev/null | grep -q '^memory: sync' || continue
        [ -z "$(git diff-tree --no-commit-id --name-only -r "$commit^" "$commit" -- . ':(exclude).claude/memory' 2>/dev/null)" ] || continue
        while IFS= read -r line; do
            case "$line" in "Memory-Of: "*) ;; *) continue ;; esac
            c="${line#Memory-Of: }"
            case "$c" in *[!0-9a-f]*|'') continue ;; esac
            git merge-base --is-ancestor "$c" HEAD 2>/dev/null || continue
            git merge-base --is-ancestor "$c" "$1" 2>/dev/null && continue
            cands="$cands $c"
            if [ -z "$best" ] || git merge-base --is-ancestor "$best" "$c" 2>/dev/null; then best="$c"; fi
        done <<EOF
$(git log -1 --format=%B "$commit" 2>/dev/null)
EOF
    done
    for p in $cands; do
        git merge-base --is-ancestor "$p" "$best" 2>/dev/null || { best=""; break; }
    done
    printf '%s\n' "${best:-$1}"
}

# _ssm_merge_note <path> <base-blob> <ours-blob> <theirs-blob> <mode> -- content-merges one note
# left unmerged by read-tree into the private index at stage 0. MEMORY.md is an index of lines,
# so both sides' lines are kept (--union); any other note must merge clean. rc 1 on a conflict.
_ssm_merge_note() {
    local opt="" sha
    [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] && [ -n "$5" ] || return 1
    git cat-file blob "$2" > "$_ssm_idx.b" 2>/dev/null || return 1
    git cat-file blob "$3" > "$_ssm_idx.o" 2>/dev/null || return 1
    git cat-file blob "$4" > "$_ssm_idx.t" 2>/dev/null || return 1
    case "${1##*/}" in MEMORY.md) opt="--union" ;; esac
    # shellcheck disable=SC2086 # empty or one flag
    git merge-file -p $opt "$_ssm_idx.o" "$_ssm_idx.b" "$_ssm_idx.t" > "$_ssm_idx.m" 2>/dev/null || return 1
    sha=$(git hash-object -w --no-filters "$_ssm_idx.m" 2>/dev/null) || return 1
    GIT_INDEX_FILE="$_ssm_idx" git update-index --cacheinfo "$5" "$sha" "$1" >/dev/null 2>&1
}

# _ssm_merge_unmerged -- runs _ssm_merge_note on every path the private index holds unmerged.
_ssm_merge_unmerged() {
    local rec meta path prev="" b="" o="" t="" om="" tab
    tab=$(printf '\t')
    GIT_INDEX_FILE="$_ssm_idx" git ls-files -u -z > "$_ssm_idx.u" 2>/dev/null || return 1
    while IFS= read -r -d '' rec; do
        meta="${rec%%"$tab"*}"
        path="${rec#*"$tab"}"
        if [ -n "$prev" ] && [ "$path" != "$prev" ]; then
            _ssm_merge_note "$prev" "$b" "$o" "$t" "$om" || return 1
            b=""; o=""; t=""; om=""
        fi
        prev="$path"
        # shellcheck disable=SC2086 # "<mode> <sha> <stage>"
        set -- $meta
        case "$3" in 1) b="$2" ;; 2) o="$2"; om="$1" ;; 3) t="$2" ;; esac
    done < "$_ssm_idx.u"
    [ -z "$prev" ] || _ssm_merge_note "$prev" "$b" "$o" "$t" "$om"
}

# _ssm_memory_commit <base> <fetched> -- builds, with a private index and without touching the
# working tree, the index or any ref, a commit on <fetched> whose tree is <fetched>'s with
# .claude/memory/ three-way merged (<base>, HEAD, <fetched>), tagged Memory-Of: <HEAD>. Prints its
# sha. rc 1: <fetched> already holds this memory; rc 2: the notes conflict or a plumbing step failed.
_ssm_memory_commit() {
    local base_m head_m fetched_m mem_m root sha head
    head=$(git rev-parse -q --verify HEAD 2>/dev/null) || return 2
    base_m=$(_ssm_mem_tree "$1") && head_m=$(_ssm_mem_tree "$head") && fetched_m=$(_ssm_mem_tree "$2") || return 2
    rm -f "$_ssm_idx"
    GIT_INDEX_FILE="$_ssm_idx" git read-tree -i -m --aggressive "$base_m" "$head_m" "$fetched_m" >/dev/null 2>&1 || return 2
    _ssm_merge_unmerged || return 2
    mem_m=$(GIT_INDEX_FILE="$_ssm_idx" git write-tree 2>/dev/null) || return 2
    [ "$mem_m" = "$fetched_m" ] && return 1
    rm -f "$_ssm_idx"
    GIT_INDEX_FILE="$_ssm_idx" git read-tree "$2" >/dev/null 2>&1 || return 2
    GIT_INDEX_FILE="$_ssm_idx" git rm -r -q -f --cached --ignore-unmatch -- .claude/memory >/dev/null 2>&1 || return 2
    GIT_INDEX_FILE="$_ssm_idx" git read-tree -i --prefix=.claude/memory/ "$mem_m" >/dev/null 2>&1 || return 2
    root=$(GIT_INDEX_FILE="$_ssm_idx" git write-tree 2>/dev/null) || return 2
    rm -f "$_ssm_idx"
    sha=$(git commit-tree "$root" -p "$2" -m "memory: sync $(date -u +%FT%TZ)" -m "Memory-Of: $head" 2>/dev/null) || return 2
    printf '%s\n' "$sha"
}

# _ssm_log_line <leg> <ok|fail> <detail> -- the structured breadcrumb
# doctor/infra parse (`<ISO-ts> <leg> <ok|fail> <detail>`). Prints to
# stdout; the caller decides where that lands (inside the group below,
# stdout already flows to $log — outside it, redirect explicitly).
_ssm_log_line() {
    printf '%s %s %s %s\n' "$(date -u +%FT%TZ)" "$1" "$2" "$3"
}

if ! cd "$main_root" 2>/dev/null; then
    _ssm_notice "cd" "cannot cd into $main_root -- skipping this sync attempt"
    _ssm_log_line "cd" "fail" "cannot cd into $main_root" >> "$log" 2>/dev/null || true
    exec 3>&-
    exit 0
fi

{
    echo "=== $(date -u +%FT%TZ) memory-sync ==="

    branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || { echo "skip: not in git"; exit 0; }
    protected_raw=$(devloop_config guards.protectedBranches '["main"]')
    if [ -n "$protected_raw" ] && ! printf '%s' "$protected_raw" | grep -qF "\"$branch\""; then
        echo "skip: branch=$branch (not a protected branch)"
        exit 0
    fi

    status_out=$(git status --porcelain -- .claude/memory/ 2>&1)
    status_rc=$?
    if [ "$status_rc" -ne 0 ]; then
        echo "fail: git status failed (rc=$status_rc): $status_out"
        _ssm_notice "git-status" "git status failed (rc=$status_rc) -- see $log"
        _ssm_log_line "git-status" "fail" "git status failed (rc=$status_rc)"
        exit 0
    fi
    dirty="$status_out"
    if [ -z "$dirty" ]; then
        echo "skip: .claude/memory/ unchanged"
        exit 0
    fi

    echo "dirty files:"
    echo "$dirty"

    redact_hits=$(_ssm_redact_hits)
    redact_rc=$?
    if [ "$redact_rc" -eq 4 ]; then
        echo "fail: origin is not private and the private-repository list has never been fetched -- memory not committed"
        _ssm_notice "redact" "origin is not private and the private-repository list was never fetched here (gh offline or signed out?) -- memory not committed or pushed; run scripts/redact.sh --refresh"
        _ssm_log_line "redact" "fail" "private-repository list never fetched; memory not committed"
        exit 0
    fi
    if [ "$redact_rc" -ne 0 ]; then
        echo "fail: redaction scan could not run (rc=$redact_rc) -- memory not committed"
        _ssm_notice "redact" "could not scan every memory note for private identifiers (perl missing, or a listed note is not a readable file) -- memory not committed or pushed; see $log"
        _ssm_log_line "redact" "fail" "redaction scan could not run; memory not committed"
        exit 0
    fi
    if [ -n "$redact_hits" ]; then
        echo "fail: memory notes name private identifiers and origin is not private -- not committed:"
        echo "$redact_hits"
        while IFS="$(printf '\t')" read -r where tok; do
            [ -n "$where" ] || continue
            _ssm_notice "redact" "rewrite $where: \"$tok\" names a private repository and origin is not private -- memory not committed or pushed"
        done <<EOF
$redact_hits
EOF
        _ssm_log_line "redact" "fail" "memory notes name private identifiers (first: $(printf '%s' "$redact_hits" | head -1 | cut -f1)); not committed, retries next Stop"
        exit 0
    fi

    if ! add_out=$(git add -- .claude/memory/ 2>&1); then
        echo "fail: git add failed: $add_out"
        _ssm_notice "git-add" "git add .claude/memory/ failed -- see $log"
        _ssm_log_line "git-add" "fail" "git add .claude/memory/ failed"
        exit 0
    fi

    commit_out=$(git commit -m "memory: sync $(date -u +%FT%TZ)" -- .claude/memory/ 2>&1)
    commit_rc=$?
    if [ "$commit_rc" -ne 0 ]; then
        echo "$commit_out"
        if printf '%s' "$commit_out" | grep -qi "nothing to commit"; then
            echo "skip: commit produced nothing (race?)"
            exit 0
        fi
        echo "fail: git commit failed (rc=$commit_rc)"
        _ssm_notice "git-commit" "git commit failed (rc=$commit_rc) -- local memory changes are UNCOMMITTED, see $log"
        _ssm_log_line "git-commit" "fail" "git commit failed (rc=$commit_rc)"
        exit 0
    fi

    if push_out=$(git push origin "$branch" 2>&1); then
        echo "pushed memory to origin/$branch"
        echo "$push_out"
        _ssm_log_line "push" "ok" "pushed to origin/$branch"
    else
        echo "push failed; pull-rebase + retry"
        echo "$push_out"
        # Fetch first and look at what origin would bring in BEFORE integrating. Only memory-only
        # drift (merge.allowedDrift, default .claude/memory/*) is rebased in; anything else is
        # unreviewed code that must not land in local main (the merge gates read the newer of local
        # main and origin/main). For that case the memory change alone is pushed as a commit on
        # origin's tip, leaving the local ref, index and working tree as they are. The push leases
        # the exact sha that was checked; a refused lease gets one retry from a fresh fetch.
        _ssm_gd=$(git rev-parse --absolute-git-dir 2>/dev/null) || _ssm_gd=""
        if [ -z "$_ssm_gd" ]; then
            echo "deferred: git dir not resolvable -- keeping the memory commit local"
            _ssm_notice "pull-deferred" "cannot resolve the git dir for a private index; memory sync deferred"
            _ssm_log_line "pull-deferred" "fail" "git dir not resolvable; memory commit kept local, retries next Stop"
            exit 0
        fi
        _ssm_idx="$_ssm_gd/ssm-index.$$"
        trap 'rm -f "$_ssm_idx" "$_ssm_idx.u" "$_ssm_idx.b" "$_ssm_idx.o" "$_ssm_idx.t" "$_ssm_idx.m"' EXIT
        attempt=0
        while :; do
            attempt=$((attempt + 1))
            fetched=""
            if git fetch origin "$branch" >/dev/null 2>&1; then
                fetched=$(git rev-parse --verify -q "FETCH_HEAD^{commit}" 2>/dev/null) || fetched=""
            fi
            if [ -z "$fetched" ]; then
                # The drift could not be checked, so nothing is integrated: an
                # unchecked `git pull` is exactly what this guard exists to stop.
                echo "fetch of origin/$branch failed -- keeping the memory commit local"
                _ssm_notice "git-fetch" "could not fetch origin/$branch to check its drift -- memory commit kept local, will retry next Stop; see $log"
                _ssm_log_line "git-fetch" "fail" "fetch of origin/$branch failed; memory commit kept local, retries next Stop"
                exit 0
            fi
            merge_base=$(git merge-base HEAD "$fetched" 2>/dev/null) || merge_base=""
            if [ -z "$merge_base" ]; then
                echo "deferred: no common base with origin/$branch -- keeping the memory commit local"
                _ssm_notice "pull-deferred" "$branch has no common base with origin; memory sync deferred"
                _ssm_log_line "pull-deferred" "fail" "no common base with origin/$branch; memory commit kept local, retries next Stop"
                exit 0
            fi
            unpulled=$(devloop_first_non_allowed_path "$merge_base" "$fetched")
            [ -n "$unpulled" ] || break
            echo "origin/$branch has a non-memory change not pulled here (first: $unpulled) -- pushing the memory change alone onto it"
            mem_sha=$(_ssm_memory_commit "$(_ssm_memory_base "$merge_base" "$fetched")" "$fetched")
            mem_rc=$?
            if [ "$mem_rc" -eq 1 ]; then
                echo "origin/$branch already holds this memory -- nothing to push"
                _ssm_log_line "push" "ok" "origin/$branch already holds this memory"
                exit 0
            fi
            if [ "$mem_rc" -ne 0 ] || [ -z "$mem_sha" ]; then
                echo "deferred: could not build the memory commit on origin/$branch (conflicting notes?) -- keeping the memory commit local"
                _ssm_notice "pull-deferred" "memory notes conflict with origin/$branch or could not be merged; memory sync deferred"
                _ssm_log_line "pull-deferred" "fail" "memory commit could not be built on origin/$branch; kept local, retries next Stop"
                exit 0
            fi
            if lease_out=$(git push --force-with-lease="$branch:$fetched" origin "$mem_sha:refs/heads/$branch" 2>&1); then
                echo "$lease_out"
                _ssm_log_line "push" "ok" "pushed memory onto origin/$branch (code there not pulled here)"
                exit 0
            fi
            echo "lease refused or push failed (attempt $attempt): $lease_out"
            if [ "$attempt" -ge 2 ]; then
                _ssm_notice "pull-deferred" "origin/$branch moved during the memory push; memory sync deferred, retries next Stop"
                _ssm_log_line "pull-deferred" "fail" "push onto origin/$branch refused twice; memory commit kept local, retries next Stop"
                exit 0
            fi
        done
        if rebase_out=$(git rebase --autostash "$fetched" 2>&1); then
            echo "$rebase_out"
            if retry_out=$(git push origin "$branch" 2>&1); then
                echo "retry push succeeded"
                echo "$retry_out"
                _ssm_log_line "push" "ok" "pushed to origin/$branch after pull --rebase retry"
            else
                echo "retry push failed — will sync next session"
                echo "$retry_out"
                _ssm_notice "git-push" "push failed even after pull --rebase retry -- commit is local-only, will retry next session; see $log"
                _ssm_log_line "git-push" "fail" "push failed after pull --rebase retry"
            fi
        else
            echo "pull --rebase failed (conflict or fetch/network error) — aborting rebase"
            echo "$rebase_out"
            git rebase --abort 2>/dev/null || true
            echo "sync deferred — will retry next session"
            _ssm_notice "pull-rebase" "pull --rebase failed (conflict or network) -- commit is local-only, will retry next session; see $log"
            _ssm_log_line "pull-rebase" "fail" "pull --rebase failed after initial push rejection"
        fi
    fi
} >> "$log" 2>&1 || true

exec 3>&-
exit 0
