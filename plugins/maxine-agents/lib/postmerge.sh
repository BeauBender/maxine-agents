# shellcheck shell=bash
# lib/postmerge.sh -- run merge.postMerge: the shared engine behind hooks/post-merge-publish.sh (after a
# successful loop `gh pr merge`) and scripts/ship-finish.sh (backstop). There is deliberately NO session-start catch-up: nothing
# publishes unless a loop merge just landed. A PR merged on GitHub by hand is published by the next loop merge or by hand.
# SOURCED, not executed; requires lib/config.sh, lib/doc-only.sh and lib/committed-config.sh. bash 3.2 safe.
# CONTRACT: merge.postMerge must be IDEMPOTENT -- a no-op when nothing is pending, and releasing EVERYTHING on
# origin since the last release when something is, so each merge's publish covers every earlier one.
# TRUST BOUNDARY (nothing runs on a bare push to origin; the trusted head is the merged PR head the loop gated, confirmed against
# headRefOid; refs/heads/<default> is excluded because unattended pulls move it): (1) merge.postMerge is read from the TRUSTED HEAD's
# committed .claude/maxine-agents.json, never the working tree, a fetched origin or refs/heads/<default>
# (MAXINE_AGENTS_MERGE_POSTMERGE overrides; SET BUT EMPTY disables). (2) The release tooling runs from origin/<default>
# in a temp worktree, and that tree may differ from the trusted head only in merge.allowedDrift paths, else
# the run is skipped (PM_STATUS=untrusted). (3) The command runs through devloop_scrubbed_run.

# shellcheck source=/dev/null
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/worktree-sweep.sh"   # wts_mark

_pm_cfg_at() { # _pm_cfg_at <commit> <dotted.key> -> env override (even empty), else <commit>'s committed value
    local env_name json
    env_name="MAXINE_AGENTS_$(printf '%s' "$2" | tr '.' '_' | tr '[:lower:]' '[:upper:]')"
    if [ "${!env_name+x}" = "x" ]; then printf '%s' "${!env_name}"; return 0; fi
    [ -n "$1" ] || return 0
    json=$(git show "$1:.claude/maxine-agents.json" 2>/dev/null || git show "$1:.claude/dev-loop.json" 2>/dev/null || true)
    if [ -n "$json" ]; then _devloop_getpath "$json" "$2"; fi
    return 0
}

# devloop_postmerge_config <trusted-commit> -- set PM_DEF, PM_CMD. rc 2: the default branch could not be resolved (PM_FAIL says
# why; PM_CMD empty). Network only when origin/HEAD is unset on a fetched origin: `git ls-remote --symref origin HEAD`, 20 s box.
# PM_REMOTE is the remote the default branch lives on: origin, or the one non-origin remote lib/doc-only.sh chooses.
devloop_postmerge_config() {
    local base t rc
    base=""
    PM_DEF=""; PM_CMD=""; PM_REMOTE=origin
    # a default-branch lookup that FAILS (rc 2) dies here -- no merge.postMerge command, a message, rc 2 -- never
    # the guess "main" (the publish would fetch and run from a nonexistent origin/main); a positive "none" keeps main
    if command -v _devloop_default_base_resolve >/dev/null 2>&1; then
        _devloop_default_base_resolve; rc=$?
        if [ "$rc" -eq 2 ]; then
            PM_FAIL="cannot resolve the default branch: ${DL_DEFAULT_BASE_ERR:-git did not answer}"
            echo "post-merge: $PM_FAIL; merge.postMerge not run" >&2
            return 2
        fi
        [ "$rc" -ne 0 ] || base="$DL_DEFAULT_BASE"
        # the remote the default branch lives on -- origin, or the one non-origin remote the lookup chose
        [ -z "${DL_DEFAULT_REMOTE:-}" ] || PM_REMOTE="$DL_DEFAULT_REMOTE"
    fi
    PM_DEF="${base#"$PM_REMOTE"/}"; [ -n "$PM_DEF" ] || PM_DEF=main
    t=""
    [ -n "${1:-}" ] && t=$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null || true)
    PM_CMD=$(_pm_cfg_at "$t" merge.postMerge)
    return 0
}

_pm_record_file() {
    local gc root
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
    root=$(cd "$gc" 2>/dev/null && cd .. && pwd) || return 1
    printf '%s/.claude/.pr-checks/postmerge-published' "$root"
}

# _pm_tags_on_origin <tag>... -- rc 0 when every tag exists on origin (time-boxed
# ls-remote; any doubt -- offline, a timeout -- is rc 1)
_pm_tags_on_origin() {
    local t
    [ $# -gt 0 ] || return 1
    for t in "$@"; do
        [ -n "$(perl -e 'alarm shift; exec @ARGV' 20 git ls-remote --tags -- "${PM_REMOTE:-origin}" "refs/tags/$t" 2>/dev/null)" ] || return 1
    done
    return 0
}

# PUBLISH RECORD: each successful run appends "<epoch> <trusted-head> <published-origin-sha>" to <main>/.claude/.pr-checks/postmerge-published
# (entries older than 30 days pruned). A command whose direct push to <default> was refused appends "pending-pr:<n> [<tags>]" to
# $MAXINE_AGENTS_POSTMERGE_PENDING_FILE and exits 0; that entry reads as PM_PENDING_PR until every tag it names exists on origin.
devloop_postmerge_published() { # devloop_postmerge_published <head> -- rc 0 when recorded
    # Sets PM_PENDING_PR (and PM_PENDING_TAGS) when the recorded entry is a PENDING
    # publish ("<epoch> <head> pending-pr:<n> <tags>"), else to "". A pending entry
    # whose tags all exist on origin by now -- a later run published them -- is a
    # finished publish: PM_PENDING_PR is cleared, so ship-finish does not report
    # PENDING for it forever.
    local h f e rest
    PM_PENDING_PR=""; PM_PENDING_TAGS=""
    h=$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null) || return 1
    f=$(_pm_record_file) || return 1
    [ -f "$f" ] || return 1
    e=$(grep "^[0-9][0-9]* $h " "$f" 2>/dev/null | tail -1)
    [ -n "$e" ] || return 1
    case "$e" in
        *" pending-pr:"[0-9]*)
            rest="${e##* pending-pr:}"
            PM_PENDING_PR="${rest%% *}"
            case "$rest" in *" "*) PM_PENDING_TAGS="${rest#* }" ;; esac
            # shellcheck disable=SC2086
            if [ -n "$PM_PENDING_TAGS" ] && _pm_tags_on_origin $PM_PENDING_TAGS; then
                PM_PENDING_PR=""; PM_PENDING_TAGS=""
            fi
            ;;
    esac
    return 0
}

_pm_record_published() { # _pm_record_published <trusted> <origin-sha>
    local f t now keep
    f=$(_pm_record_file) || return 0
    t=$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null) || return 0
    now=$(date +%s)
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    printf '%s %s %s\n' "$now" "$t" "$2" >> "$f" 2>/dev/null || return 0
    keep=$((now - 2592000))
    awk -v k="$keep" '$1 >= k' "$f" > "$f.tmp.$$" 2>/dev/null && mv "$f.tmp.$$" "$f" 2>/dev/null
    rm -f "$f.tmp.$$"
    return 0
}

_pm_fetch() { # _pm_fetch <seconds>
    perl -e 'alarm shift; exec @ARGV' "$1" git fetch -q -- "${PM_REMOTE:-origin}" "+refs/heads/$PM_DEF:refs/remotes/${PM_REMOTE:-origin}/$PM_DEF" >/dev/null 2>&1
}

# _pm_flock <wait-seconds|0> -- 0: non-blocking attempt; N: block up to N seconds
_pm_flock() {
    local w="${1:-0}" rc
    exec 9>>"$PM_LOCKF" || return 2
    if [ "$w" -gt 0 ] 2>/dev/null; then
        # waiting happens in a background perl so a TERM to us is acted on at
        # once (DL_RUN_PID is killed by _pm_cleanup)
        perl -e 'use Fcntl ":flock"; open(my $f, ">&=", 9) or exit 2; $SIG{ALRM} = sub { exit 1 }; alarm shift; flock($f, LOCK_EX) or exit 1; exit 0' "$w" &
        DL_RUN_PID=$!
        wait "$DL_RUN_PID"; rc=$?
        DL_RUN_PID=""
    else
        perl -e 'use Fcntl ":flock"; open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX | LOCK_NB) or exit 1; exit 0'
        rc=$?
    fi
    if [ "$rc" -eq 0 ]; then PM_LOCKHELD=1; return 0; fi
    exec 9>&-
    return 1
}

_pm_flock_release() {
    exec 9>&-
    PM_LOCKHELD=""
}

_pm_cleanup() {
    [ -n "${DL_RUN_PID:-}" ] && kill -TERM "$DL_RUN_PID" 2>/dev/null
    [ -n "${PM_WT:-}" ] && git worktree remove --force "$PM_WT" >/dev/null 2>&1
    [ -n "${PM_TMPD:-}" ] && rm -rf "$PM_TMPD"
    [ -n "${PM_LOCKHELD:-}" ] && _pm_flock_release
    PM_WT=""; PM_TMPD=""; PM_LOCKHELD=""
    return 0
}

_pm_traps_restore() {
    trap - INT TERM HUP
    [ -z "${PM_OLD_TRAPS:-}" ] || eval "$PM_OLD_TRAPS"
    PM_OLD_TRAPS=""
    return 0
}

_pm_on_signal() { _pm_cleanup; _pm_traps_restore; exit 130; }

# _pm_trust <trusted-commit> <origin-sha> -- rc 0 when that origin sha differs
# from the trusted head only in merge.allowedDrift paths; else prints the one-line skip
# and rc 1 (PM_UNTRUSTED_WHY = notrusted | moved)
_pm_trust() {
    local t="$1" sha="$2" tc miss
    tc=""
    [ -n "$t" ] && tc=$(git rev-parse --verify -q "$t^{commit}" 2>/dev/null || true)
    if [ -z "$tc" ]; then
        PM_UNTRUSTED_WHY=notrusted
        PM_UNTRUSTED_MSG="post-merge: skipped: no trusted tree to compare ${PM_REMOTE:-origin}/$PM_DEF against (${t:-no merged head given}); merge through the loop (pinned --match-head-commit)"
        echo "$PM_UNTRUSTED_MSG"
        return 1
    fi
    miss=$(devloop_first_non_allowed_path "$tc" "$sha")
    if [ -n "$miss" ]; then
        PM_UNTRUSTED_WHY=moved
        # the path comes from origin: it goes to the log only, never into the notice/status text
        [ -z "${PM_LOGFILE:-}" ] || printf '%s untrusted: first path outside merge.allowedDrift: %s (merged head %s)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$miss" "${tc:0:7}" >> "$PM_LOGFILE" 2>/dev/null
        PM_UNTRUSTED_MSG="post-merge: skipped: ${PM_REMOTE:-origin}/$PM_DEF has changes beyond this merge (a path outside merge.allowedDrift, first one logged in ${PM_LOGFILE:-the post-merge log}, differs from the merged head ${tc:0:7}); review them and run the release by hand from a clean checkout of ${PM_REMOTE:-origin}/$PM_DEF"
        echo "$PM_UNTRUSTED_MSG"
        return 1
    fi
    return 0
}

# _pm_tags_cleanup <before-list> -- delete new tags whose target no branch or
# remote-tracking ref contains. A tag whose commit is on a PUSHED release branch
# (refs/remotes/origin/release/pending, a release PR the command opened after the
# host refused the direct push) is contained in a remote-tracking
# ref and so stays; only a commit on no pushed ref is an unpublished leftover.
_pm_tags_cleanup() {
    local before="$1" t
    _pm_fetch 20 || return 0
    for t in $(git tag -l); do
        case "
$before
" in *"
$t
"*) continue ;; esac
        if [ -z "$(git for-each-ref --contains "$t^{commit}" refs/heads refs/remotes 2>/dev/null)" ]; then
            git tag -d "$t" >/dev/null 2>&1 && echo "post-merge: removed unpushed tag $t (its release commit is on no branch)"
        fi
    done
    return 0
}

_pm_run_inner() {
    local trusted="$1" nowait="$2" gc root tags_before pline
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || return 0
    root=$(cd "$gc" 2>/dev/null && cd .. && pwd) || return 0
    devloop_postmerge_config "$trusted" || return 1   # PM_FAIL names the unresolved default branch
    [ -n "$PM_CMD" ] || return 0

    mkdir -p "$root/.claude/.pr-checks" 2>/dev/null || true
    PM_LOGFILE="$root/.claude/.pr-checks/postmerge-last.log"
    PM_LOCKF="$root/.claude/.pr-checks/postmerge.lock"
    PM_OLD_TRAPS=$(trap -p INT TERM HUP)
    trap '_pm_on_signal' INT TERM HUP
    if ! _pm_flock 0; then
        if [ "$nowait" = "1" ]; then PM_STATUS=busy; return 0; fi
        echo "post-merge: another publish is running; waiting up to ${PM_WAIT:-3600}s for it to finish"
        if ! _pm_flock "${PM_WAIT:-3600}"; then
            PM_FAIL="timed out waiting for the running publish"
            return 1
        fi
    fi

    # the lock is ours: everything below sees origin AFTER the previous publish.
    # Exit 75 (EX_TEMPFAIL) from the command means "superseded, retry": the
    # engine re-fetches, re-resolves the sha, re-runs the trust check against
    # the SAME trusted head and runs once more in a fresh worktree; a second 75
    # is a loud failure -- nothing is recorded as published either time.
    local attempt=1 cmd_rc
    while :; do
        if ! _pm_fetch 60; then
            PM_FAIL="git fetch ${PM_REMOTE:-origin} $PM_DEF failed or timed out"
            return 1
        fi
        PM_SHA=$(git rev-parse --verify -q "refs/remotes/${PM_REMOTE:-origin}/$PM_DEF^{commit}" 2>/dev/null || true)   # full ref
        [ -n "$PM_SHA" ] || { PM_FAIL="${PM_REMOTE:-origin}/$PM_DEF does not resolve after the fetch"; return 1; }
        # ONE sha for the check and the checkout: the ref is never re-read by name
        if ! _pm_trust "$trusted" "$PM_SHA"; then PM_STATUS=untrusted; return 0; fi

        PM_TMPD=$(mktemp -d "${TMPDIR:-/tmp}/devloop-postmerge.XXXXXX") || {
            PM_TMPD=""; PM_FAIL="could not create a temporary directory"; return 1
        }
        PM_WT="$PM_TMPD/wt"
        if ! git worktree add -q --detach "$PM_WT" "$PM_SHA" >/dev/null 2>&1; then
            PM_WT=""; PM_FAIL="could not create a detached worktree at ${PM_SHA:0:7}"; return 1
        fi
        wts_mark "$PM_WT" || true   # the sweep reclaims a marked worktree a SIGKILL left behind

        tags_before=$(git tag -l)
        PM_STATUS=ran
        # PENDING-PUBLISH CHANNEL: a command whose direct push to <default>
        # was refused and that proposed the release through a PR appends
        # "pending-pr:<n> [<tags>]" to this file; the engine records that as a
        # pending publish (not a failure, not a finished publish)
        : > "$PM_TMPD/pending" 2>/dev/null || true
        MAXINE_AGENTS_POSTMERGE_PENDING_FILE="$PM_TMPD/pending"
        export MAXINE_AGENTS_POSTMERGE_PENDING_FILE
        echo "post-merge: running merge.postMerge in a detached worktree at ${PM_REMOTE:-origin}/$PM_DEF (${PM_SHA:0:7}): $PM_CMD"
        devloop_scrubbed_run "$PM_WT" "${PM_TIMEOUT:-1200}" "$PM_CMD"
        cmd_rc=$?
        unset MAXINE_AGENTS_POSTMERGE_PENDING_FILE
        if [ "$cmd_rc" -eq 75 ]; then
            _pm_tags_cleanup "$tags_before"
            if [ "$attempt" -ge 2 ]; then
                PM_FAIL="merge.postMerge exited 75 (superseded) twice; nothing was published"
                return 1
            fi
            echo "post-merge: merge.postMerge exited 75 (superseded); re-fetching and retrying once."
            git worktree remove --force "$PM_WT" >/dev/null 2>&1
            rm -rf "$PM_TMPD"
            PM_WT=""; PM_TMPD=""
            attempt=2
            continue
        fi
        if [ "$cmd_rc" -ne 0 ]; then
            PM_FAIL="merge.postMerge exited non-zero or timed out"
            _pm_tags_cleanup "$tags_before"
            return 1
        fi
        break
    done
    pline=$(grep -E '^pending-pr:[0-9]+( |$)' "$PM_TMPD/pending" 2>/dev/null | tail -1)
    PM_PENDING_PR=$(printf '%s' "$pline" | sed -E 's/^pending-pr:([0-9]+).*/\1/')
    PM_PENDING_TAGS=$(printf '%s' "$pline" | sed -E 's/^pending-pr:[0-9]+ *//' | tr -cd 'A-Za-z0-9._ +-')
    _pm_tags_cleanup "$tags_before"
    if [ -n "$PM_PENDING_PR" ]; then
        _pm_record_published "$trusted" "pending-pr:$PM_PENDING_PR${PM_PENDING_TAGS:+ $PM_PENDING_TAGS}"
    else
        _pm_record_published "$trusted" "$PM_SHA"
    fi
    return 0
}

# devloop_postmerge_run <trusted-commit> [nowait] -- takes a kernel flock on <main>/.claude/.pr-checks/postmerge.lock (fd 9; freed if
# the holder dies); a caller that cannot take it WAITS (PM_WAIT s, default 3600), or with nowait=1 returns PM_STATUS=busy. Then: fetch,
# resolve origin/<default> to ONE sha, trust-check it, worktree --detach, run (PM_TIMEOUT, default 1200 s), delete new unreferenced
# tags. Exit 75 (EX_TEMPFAIL, superseded) is retried once from a fresh fetch; a second 75 fails. Sets PM_STATUS = ran | busy |
# untrusted | nothing and PM_SHA; rc 0 ok/busy/untrusted/nothing, rc 1 failure (one loud stderr line naming the command to re-run).
# shellcheck disable=SC2034 # the PM_* variables are this function's results; the caller reads PM_STATUS and PM_UNTRUSTED_MSG
devloop_postmerge_run() {
    local trusted="${1:-}" nowait="${2:-0}" rc
    PM_STATUS=nothing; PM_FAIL=""; PM_SHA=""; PM_UNTRUSTED_WHY=""; PM_UNTRUSTED_MSG=""; PM_PENDING_PR=""; PM_PENDING_TAGS=""
    PM_WT=""; PM_TMPD=""; PM_LOCKHELD=""; PM_OLD_TRAPS=""
    _pm_run_inner "$trusted" "$nowait"
    rc=$?
    _pm_cleanup
    _pm_traps_restore
    if [ -n "${PM_FAIL:-}" ]; then
        echo "post-merge: FAILED ($PM_FAIL). The merge is done but the publish is not. Re-run from a clean ${PM_REMOTE:-origin}/${PM_DEF:-main} checkout: ${PM_CMD:-the merge.postMerge command}" >&2
        return 1
    fi
    return "$rc"
}
