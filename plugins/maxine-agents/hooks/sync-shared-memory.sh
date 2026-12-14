#!/bin/bash
# Stop hook: commit + push any changes in .claude/memory/ to the shared git-tracked store so every
# session/machine stays in sync. On-switch: devloop_enabled AND memory.shared = "true" (default false).
# Only acts when the current branch is one of guards.protectedBranches (default ["main"]): a worktree
# session does not push memory directly (ship such edits via PR; see the README / durability doc).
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
# docs/ or *.md change is still text nobody here pulled), it keeps the memory commit local, prints one
# stderr line, logs a `pull-deferred fail` breadcrumb, exits 0, and the next Stop's push attempt is the
# retry. Memory-only drift is rebased in and pushed.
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
        # Fetch first and look at what origin would bring in
        # BEFORE integrating. Only memory-only drift (merge.allowedDrift,
        # default .claude/memory/*) is rebased in unattended; anything else is
        # unreviewed code that would land in local main with no human in the
        # loop (the merge gates read the newer of local main and origin/main,
        # and integrating unreviewed code locally must not change that). So:
        # keep the memory commit local, say so, and
        # let the next Stop's push attempt retry. The integration below
        # rebases onto the exact sha that was checked, not a re-fetched tip.
        fetched=""
        if git fetch origin "$branch" >/dev/null 2>&1; then
            fetched=$(git rev-parse --verify -q "FETCH_HEAD^{commit}" 2>/dev/null) || fetched=""
        fi
        if [ -n "$fetched" ]; then
            merge_base=$(git merge-base HEAD "$fetched" 2>/dev/null) || merge_base=""
            if [ -n "$merge_base" ]; then
                unpulled=$(devloop_first_non_allowed_path "$merge_base" "$fetched")
            else
                unpulled="(no common base with origin/$branch)"
            fi
            if [ -n "$unpulled" ]; then
                echo "deferred: origin/$branch has a non-memory change not pulled here (first: $unpulled) -- keeping the memory commit local"
                _ssm_notice "pull-deferred" "$branch has unpulled code changes; pull after reviewing, memory sync deferred"
                _ssm_log_line "pull-deferred" "fail" "origin/$branch has unpulled non-memory change ($unpulled); memory commit kept local, retries next Stop"
                exit 0
            fi
        else
            # The drift could not be checked, so nothing is integrated: an
            # unchecked `git pull` is exactly what this guard exists to stop.
            echo "fetch of origin/$branch failed -- keeping the memory commit local"
            _ssm_notice "git-fetch" "could not fetch origin/$branch to check its drift -- memory commit kept local, will retry next Stop; see $log"
            _ssm_log_line "git-fetch" "fail" "fetch of origin/$branch failed; memory commit kept local, retries next Stop"
            exit 0
        fi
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
