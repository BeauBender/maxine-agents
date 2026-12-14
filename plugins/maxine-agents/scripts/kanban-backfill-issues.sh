#!/bin/bash
# scripts/kanban-backfill-issues.sh -- idempotent GitHub Issues backfill / reconcile for kanban/ cards. The BACKFILL
# TOOL only: it reuses issues_upsert_card (kanban-issues-lib.sh) for every create/update/label/body/open-close
# decision; its own job is enumeration (all five state dirs: backlog staged in-progress review done; `done` => a CLOSED
# Issue), dry-run planning, rate-limit resilience and progress. Idempotent and resumable: the mirror Issue is found by
# its `id:<ID>` label, so a re-run after an interruption, a backoff or a --limit rollout converges.
# Usage: kanban-backfill-issues.sh [--apply] [--drift-only --since <sha>] [--limit N] [--sleep S]
#   (no --apply) dry-run: print the per-card plan with ZERO gh invocations (safe cold: no auth, no network).
#   --apply: upsert each card via gh. --drift-only: only kanban/*.md changed since --since <sha>, skipping files already
#   reconciled at their CURRENT content hash. --limit N: the first N cards. --sleep S: seconds between MUTATING gh calls
#   (default 2; back-to-back creates trip GitHub's secondary rate limit).
# A rate-limited call backs off (KANBAN_BACKFILL_RATE_LIMIT_BACKOFF, default 60s) and retries once; any other failure prints the id + stderr and the run CONTINUES.
# Exit non-zero iff a card ultimately failed; the last stdout line is `backfill: N ok, M failed[, K skipped]` (K only when > 0).
set -eu

# an inherited root cache could name another repo; the opt-in guard resolves the root afresh
unset _MAXINE_AGENTS_ROOT_CACHE

_kbi_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_kbi_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_kbi_dir/kanban-issues-lib.sh"

die() { echo "kanban-backfill-issues: $*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
usage: kanban-backfill-issues.sh [--apply] [--drift-only --since <sha>] [--limit N] [--sleep S]

  (no --apply)  dry-run (default): print the per-card plan; ZERO gh calls.
  --apply       upsert each card via gh for real.
  --drift-only  scope enumeration to only kanban/*.md files changed since
                --since <sha> (a reconcile, not a full-tree pass). Requires
                --since.
  --since SHA   the commit to diff against for --drift-only.
  --limit N     process only the first N cards (fixed enumeration order:
                backlog, staged, in-progress, review, done; or git-diff
                order under --drift-only).
  --sleep S     seconds between MUTATING gh calls (default 2).
USAGE
}

apply=0
drift_only=0
since_sha=""
limit=""
sleep_secs=2
backoff_secs="${KANBAN_BACKFILL_RATE_LIMIT_BACKOFF:-60}"

while [ $# -gt 0 ]; do
    case "$1" in
        --apply) apply=1 ;;
        --dry-run) apply=0 ;;
        --drift-only) drift_only=1 ;;
        --since) shift; since_sha="${1:-}" ;;
        --since=*) since_sha="${1#--since=}" ;;
        --limit) shift; limit="${1:-}" ;;
        --limit=*) limit="${1#--limit=}" ;;
        --sleep) shift; sleep_secs="${1:-2}" ;;
        --sleep=*) sleep_secs="${1#--sleep=}" ;;
        -h | --help) usage; exit 0 ;;
        *) die "unknown argument '$1' (see --help)" ;;
    esac
    shift
done
case "$limit" in
    '') ;;
    *[!0-9]*) die "--limit needs a non-negative integer, got '$limit'" ;;
esac
if [ "$drift_only" = 1 ] && [ -z "$since_sha" ]; then
    die "--drift-only requires --since <sha>"
fi

# Same worktree pin as kanban.sh -- reconcile whatever kanban/ tree this
# worktree actually has checked out, not silently the main checkout.
export KANBAN_ROOT="${KANBAN_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
root=$(_kanban_repo_root) || die "not inside a git repo"

# --apply writes Issues, so a repo that has not opted in is refused before the first call; a dry run writes nothing.
if [ "$apply" = 1 ]; then _kanban_require_optin; fi

# is_rate_limited <stderr-text> -- loose, case-insensitive match for the
# GitHub secondary-rate-limit / abuse-detection error shapes.
is_rate_limited() {
    local low
    low=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$low" in
        *"rate limit"* | *"was submitted too quickly"* | *"abuse"*) return 0 ;;
        *) return 1 ;;
    esac
}

# card_verb <state> <issues-last-action> -- the human-facing progress verb.
# `done` always reports "closed" regardless of whether the mirror was
# freshly created or updated-then-closed; every other state reports
# ISSUES_LAST_ACTION ("created"/"updated") verbatim.
card_verb() {
    local state="$1" action="$2"
    if [ "$state" = "done" ]; then
        echo "closed"
    else
        echo "$action"
    fi
}

ok_count=0
fail_count=0
skip_count=0
processed=0

# record_drift_reconciled_if_applicable <file> -- after a card upsert
# SUCCEEDS under --drift-only --apply specifically, record <file> into the
# reconciled-drift sidecar so a later --drift-only run against the same
# --since stops re-upserting it. Best-effort: any recording failure is
# swallowed by _kanban_drift_record_reconciled itself (fail-open), never
# surfacing here -- a sidecar write hiccup must not fail the backfill run.
record_drift_reconciled_if_applicable() {
    local f="$1"
    [ "$drift_only" = 1 ] || return 0
    _kanban_drift_record_reconciled "$root" "${f#"$root"/}"
}

# process_card <file> <state> -- the per-card plan/upsert behavior, shared
# by BOTH enumeration modes below (full-tree and --drift-only) so they can
# never diverge in what actually happens to a given card. Mutates the
# ok/fail/skip counters (globals, no subshell -- called directly from the
# loops, never through a pipe or `$(...)`).
process_card() {
    local f="$1" state="$2" id verb err1

    id=$(_kanban_card_id "$f")
    if [ -z "$id" ]; then
        echo "kanban-backfill-issues: warning -- card with no resolvable id skipped: $f" >&2
        skip_count=$((skip_count + 1))
        return
    fi

    if [ "$apply" = 0 ]; then
        if [ "$state" = "done" ]; then
            echo "${id}: would-close (${state})"
        else
            echo "${id}: would-create (${state})"
        fi
        ok_count=$((ok_count + 1))
        return
    fi

    if issues_upsert_card "$f" "$state"; then
        verb=$(card_verb "$state" "$ISSUES_LAST_ACTION")
        echo "${id}: ${verb} (${state})"
        ok_count=$((ok_count + 1))
        record_drift_reconciled_if_applicable "$f"
    else
        err1="$ISSUES_LAST_ERROR"
        if is_rate_limited "$err1"; then
            echo "kanban-backfill-issues: ${id}: rate-limited (${err1}) -- backing off ${backoff_secs}s and retrying once" >&2
            sleep "$backoff_secs"
            if issues_upsert_card "$f" "$state"; then
                verb=$(card_verb "$state" "$ISSUES_LAST_ACTION")
                echo "${id}: ${verb} (${state})"
                ok_count=$((ok_count + 1))
                record_drift_reconciled_if_applicable "$f"
            else
                echo "kanban-backfill-issues: FAILED ${id}: ${ISSUES_LAST_ERROR}" >&2
                echo "${id}: failed"
                fail_count=$((fail_count + 1))
            fi
        else
            echo "kanban-backfill-issues: FAILED ${id}: ${err1}" >&2
            echo "${id}: failed"
            fail_count=$((fail_count + 1))
        fi
    fi
    sleep "$sleep_secs"
}

if [ "$drift_only" = 1 ]; then
    # ---- drift-scoped enumeration: only cards whose FILES changed since
    # --since <sha>.
    changed=$(_kanban_changed_files_since "$root" "$since_sha")
    if [ -z "$changed" ]; then
        echo "backfill --drift-only: no kanban/*.md drift since ${since_sha} -- nothing to reconcile"
        exit 0
    fi

    while IFS= read -r relpath; do
        [ -n "$relpath" ] || continue
        if [ -n "$limit" ] && [ "$processed" -ge "$limit" ]; then
            break
        fi

        state=""
        case "$relpath" in
            kanban/backlog/*)     state=backlog ;;
            kanban/staged/*)      state=staged ;;
            kanban/in-progress/*) state=in-progress ;;
            kanban/review/*)      state=review ;;
            kanban/done/*)        state="done" ;;
        esac
        [ -n "$state" ] || continue   # defensive; the helper already scopes to these 5 dirs

        f="$root/$relpath"
        processed=$((processed + 1))
        if [ ! -e "$f" ]; then
            echo "kanban-backfill-issues: warning -- drifted path no longer exists (deleted/renamed since ${since_sha}), skipped: $relpath" >&2
            skip_count=$((skip_count + 1))
            continue
        fi
        if _kanban_drift_is_reconciled "$root" "$relpath"; then
            echo "${relpath}: already reconciled since ${since_sha} -- skipped"
            skip_count=$((skip_count + 1))
            continue
        fi
        process_card "$f" "$state"
    done <<EOF
$changed
EOF
else
    # ---- full-tree enumeration.
    for state in backlog staged in-progress review "done"; do
        dir="$root/kanban/$state"
        [ -d "$dir" ] || continue
        for f in "$dir"/*.md; do
            [ -e "$f" ] || continue
            if [ -n "$limit" ] && [ "$processed" -ge "$limit" ]; then
                break 2
            fi
            processed=$((processed + 1))
            process_card "$f" "$state"
        done
    done
fi

summary="backfill: ${ok_count} ok, ${fail_count} failed"
[ "$skip_count" -gt 0 ] && summary="${summary}, ${skip_count} skipped"
echo "$summary"
[ "$fail_count" -eq 0 ]
