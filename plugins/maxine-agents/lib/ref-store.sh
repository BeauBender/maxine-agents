# shellcheck shell=bash
# lib/ref-store.sh — durable, cross-VM state on plain git refs. SOURCED, not executed: no `set -e`/`set -u` here.
# bash-3.2 safe: no `declare -A`, no `mapfile`, no `${var^^}`, no process substitution. maxine-agents-only (reached
# via `devloop_plugin_root maxine-agents`, never vendored).
# Why: telemetry streams, cadence markers and run-state files are otherwise machine-local and gone on another VM.
# State as a git ref pushed to origin is cross-machine, found with `ls-remote` (no checkout or pull), plain git only.
# Ref layout: refs/maxine-agents/<plane>/<key> on the store remote (`origin`, or REFSTORE_REMOTE, read live per call).
# Commits are PARENTLESS with the empty tree (the MESSAGE carries the state) or a single-blob tree (`payload`), so publish
# needs no fetch of main; refstore_publish_chained is the exception (it parents on the previous tip, for history planes).
# Publish REPLACES (last-writer-wins force push); create-only mutual exclusion is refstore_acquire (a non-force push of a
# parentless commit). All functions return an honest rc; nothing prints to stdout except the documented outputs.
# Public API (plane/key must satisfy git check-ref-format; keys MAY contain "/"): the refstore_* functions below,
# contracts above each definition.

_refstore_ref() {
    # _refstore_ref <plane> <key> — print the full ref name, rc 1 on a
    # name git itself would reject (fail closed: never push a mangled ref).
    local plane="$1" key="$2" ref
    [ -n "$plane" ] && [ -n "$key" ] || return 1
    ref="refs/maxine-agents/${plane}/${key}"
    git check-ref-format "$ref" >/dev/null 2>&1 || return 1
    printf '%s\n' "$ref"
}

# _refstore_remote — the git remote all ref-store traffic targets.
# Read live per call so a caller can retarget mid-process.
_refstore_remote() {
    printf '%s' "${REFSTORE_REMOTE:-origin}"
}

# _refstore_git <git-args...> — EVERY network call in this lib goes through
# here, so a wedged remote (black-holed IP, stalled proxy, credential
# prompt with no TTY) can never hang a Stop hook or a loop step. perl's
# alarm is the portable time-box: macOS ships no GNU `timeout`, which is
# exactly why kanban-lib.sh's _kanban_git_tb uses the same idiom. Without
# perl we degrade to a plain call rather than refusing to work.
# REFSTORE_TIMEOUT (seconds, default 15) tunes it for slow links.
_refstore_git() {
    local secs="${REFSTORE_TIMEOUT:-15}"
    case "$secs" in ''|*[!0-9]*) secs=15 ;; esac
    if command -v perl >/dev/null 2>&1; then
        perl -e 'alarm shift; exec @ARGV' "$secs" git "$@"
    else
        git "$@"
    fi
}

# _refstore_commit <message> [<file>] [<parent-sha>] — print the sha of a
# fresh commit (empty tree, or a single-blob "payload" tree when a file
# is given); parentless unless a parent sha is passed. Shared by publish,
# publish_chained, and acquire (acquire MUST stay parentless — its mutex
# depends on unrelated histories).
_refstore_commit() {
    local msg="$1" file="${2:-}" parent="${3:-}" tree blob commit
    [ -n "$msg" ] || return 1
    if [ -n "$file" ]; then
        [ -f "$file" ] || return 1
        blob=$(git hash-object -w "$file" 2>/dev/null) || return 1
        tree=$(printf '100644 blob %s\tpayload\n' "$blob" | git mktree 2>/dev/null) || return 1
    else
        tree=$(git mktree </dev/null 2>/dev/null) || return 1
    fi
    if [ -n "$parent" ]; then
        commit=$(git commit-tree "$tree" -p "$parent" -m "$msg" 2>/dev/null) || return 1
    else
        commit=$(git commit-tree "$tree" -m "$msg" 2>/dev/null) || return 1
    fi
    [ -n "$commit" ] || return 1
    printf '%s\n' "$commit"
}

# refstore_publish <plane> <key> <message> [<file>] -- force-set the ref to a fresh commit: message = <message>; tree = empty, or a
# single blob "payload" holding <file>'s bytes. rc 0 on push success.
refstore_publish() {
    local ref commit
    ref=$(_refstore_ref "$1" "$2") || return 1
    commit=$(_refstore_commit "$3" "${4:-}") || return 1
    _refstore_git push --force "$(_refstore_remote)" "${commit}:${ref}" >/dev/null 2>&1
}

# refstore_publish_chained <plane> <key> <message> [<file>] -- like publish, but the commit's parent is the ref's current remote tip
# (absent => a parentless first commit), so the ref accumulates per-key history. Still a force push (last writer wins). rc 1 rather
# than orphaning history when the tip cannot be fetched. NEVER use for locks: refstore_acquire's mutex needs parentless histories.
refstore_publish_chained() {
    local ref commit parent line
    ref=$(_refstore_ref "$1" "$2") || return 1
    # Resolve the current tip to chain onto. Unreachable remote => rc 1
    # (writes refuse loudly); existing-but-unfetchable tip => rc 1 rather
    # than force-pushing a parentless commit that would orphan history.
    line=$(_refstore_git ls-remote "$(_refstore_remote)" "$ref" 2>/dev/null) || return 1
    parent=""
    if [ -n "$line" ]; then
        parent="${line%%$'\t'*}"
        [ -n "$parent" ] || return 1
        git rev-parse --verify --quiet "${parent}^{commit}" >/dev/null 2>&1 \
            || _refstore_git fetch "$(_refstore_remote)" "$ref" --quiet 2>/dev/null \
            || return 1
    fi
    commit=$(_refstore_commit "$3" "${4:-}" "$parent") || return 1
    _refstore_git push --force "$(_refstore_remote)" "${commit}:${ref}" >/dev/null 2>&1
}

# refstore_acquire <plane> <key> <message> [<file>] -- create-only publish (no --force): rc 0 acquired (the ref did not exist); rc 10
# held (the push was rejected and the ref verifiably exists); rc 1 cannot say (bad name, commit construction failed, remote unreachable).
refstore_acquire() {
    local ref commit
    ref=$(_refstore_ref "$1" "$2") || return 1
    commit=$(_refstore_commit "$3" "${4:-}") || return 1
    if _refstore_git push "$(_refstore_remote)" "${commit}:${ref}" >/dev/null 2>&1; then
        return 0
    fi
    # Push rejected. "Held" only when the ref verifiably exists on the
    # remote; anything else (unreachable, transient) is "cannot say".
    _refstore_git ls-remote "$(_refstore_remote)" "$ref" 2>/dev/null | grep -q . && return 10
    return 1
}

# _refstore_sha <plane> <key> — resolve the ref's remote sha and make the
# object locally readable (fetch is cheap: parentless commit + tiny tree,
# or a short per-key chain for chained planes).
_refstore_sha() {
    local ref sha line
    ref=$(_refstore_ref "$1" "$2") || return 1
    line=$(_refstore_git ls-remote "$(_refstore_remote)" "$ref" 2>/dev/null) || return 1
    [ -n "$line" ] || return 1
    sha="${line%%$'\t'*}"
    [ -n "$sha" ] || return 1
    git rev-parse --verify --quiet "${sha}^{commit}" >/dev/null 2>&1 \
        || _refstore_git fetch "$(_refstore_remote)" "$ref" --quiet 2>/dev/null \
        || return 1
    printf '%s\n' "$sha"
}

# refstore_sha <plane> <key> — print the ref's current remote sha (fetching the object if needed); rc 1 if
# absent/unreachable. Callers pair it with refstore_steal.
refstore_sha() {
    _refstore_sha "$1" "$2"
}

# refstore_publish_cas <plane> <key> <expected-sha> <message> [<file>] -- chained publish with COMPARE-AND-SWAP: parented on <expected-sha>
# and pushed with --force-with-lease, so it lands only while the ref still points where the caller last looked. rc 0 landed; rc 10 the tip
# moved (a concurrent writer won: re-read and retry); rc 1 cannot say (bad name, absent ref, unfetchable expected commit, unreachable remote).
refstore_publish_cas() {
    local ref commit expected="$3"
    ref=$(_refstore_ref "$1" "$2") || return 1
    [ -n "$expected" ] || return 1
    # The expected commit must exist locally to parent onto; a cheap
    # targeted fetch covers a fresh clone (same idiom as _refstore_sha).
    git rev-parse --verify --quiet "${expected}^{commit}" >/dev/null 2>&1 \
        || _refstore_git fetch "$(_refstore_remote)" "$ref" --quiet 2>/dev/null \
        || return 1
    git rev-parse --verify --quiet "${expected}^{commit}" >/dev/null 2>&1 || return 1
    commit=$(_refstore_commit "$4" "${5:-}" "$expected") || return 1
    if _refstore_git push --force-with-lease="${ref}:${expected}" \
        "$(_refstore_remote)" "${commit}:${ref}" >/dev/null 2>&1; then
        return 0
    fi
    # Rejected: a lost race only if the ref verifiably exists (moved tip);
    # anything else is "cannot say".
    _refstore_git ls-remote "$(_refstore_remote)" "$ref" 2>/dev/null | grep -q . && return 10
    return 1
}

# refstore_steal <plane> <key> <expected-sha> <message> [<file>] -- compare-and-swap: replace the ref ONLY if it still points at
# <expected-sha>; the atomic primitive a lock STEAL needs (delete-then-acquire lets two stealers both win). rc 0 stolen; rc 10 lost the
# race; rc 1 cannot say.
refstore_steal() {
    local ref commit expected="$3"
    ref=$(_refstore_ref "$1" "$2") || return 1
    [ -n "$expected" ] || return 1
    commit=$(_refstore_commit "$4" "${5:-}") || return 1
    # --force-with-lease is the compare-and-swap: the remote applies the
    # update only while the ref still holds <expected-sha>, so exactly one
    # of N concurrent stealers can win.
    if _refstore_git push --force-with-lease="${ref}:${expected}" \
        "$(_refstore_remote)" "${commit}:${ref}" >/dev/null 2>&1; then
        return 0
    fi
    _refstore_git ls-remote "$(_refstore_remote)" "$ref" 2>/dev/null | grep -q . && return 10
    return 1
}

# refstore_read <plane> <key> -- print the ref's full commit message. rc 1 if absent/unreachable.
refstore_read() {
    local sha
    sha=$(_refstore_sha "$1" "$2") || return 1
    git log -1 --format=%B "$sha" 2>/dev/null
}

# refstore_read_file <plane> <key> -- print the ref's `payload` blob. rc 1 if absent or the ref carries no file payload.
refstore_read_file() {
    local sha
    sha=$(_refstore_sha "$1" "$2") || return 1
    git show "${sha}:payload" 2>/dev/null || return 1
}

# refstore_list <plane> -- one "<key><TAB><sha>" line per ref under the plane. rc 0 even when empty; rc 1 only when the remote cannot be queried.
refstore_list() {
    # Heredoc-off-a-variable, never a pipe into `while read` (the
    # stdin-eating-subshell hazard in the bash-3.2 checklist).
    local plane="$1" out prefix sha ref
    [ -n "$plane" ] || return 1
    prefix="refs/maxine-agents/${plane}/"
    out=$(_refstore_git ls-remote "$(_refstore_remote)" "${prefix}*" 2>/dev/null) || return 1
    [ -n "$out" ] || return 0
    while IFS=$'\t' read -r sha ref; do
        [ -n "$sha" ] || continue
        printf '%s\t%s\n' "${ref#"$prefix"}" "$sha"
    done <<EOF
$out
EOF
    return 0
}

# refstore_delete <plane> <key> -- delete the ref. rc 0 if gone (including already absent).
refstore_delete() {
    local ref
    ref=$(_refstore_ref "$1" "$2") || return 1
    _refstore_git push "$(_refstore_remote)" ":${ref}" >/dev/null 2>&1 && return 0
    # Deleting an already-absent ref: git errors — treat "gone" as success.
    _refstore_git ls-remote "$(_refstore_remote)" "$ref" 2>/dev/null | grep -q . && return 1
    return 0
}
