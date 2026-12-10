#!/bin/bash
# scripts/doc-staleness.sh -- deterministic doc-staleness detector: a doc is STALE when at least
# docs.staleCommitThreshold (default 5) commits touched its WATCHED paths on origin's default branch since it last changed.
# Watches: a `<!-- devloop:watches scripts/ hooks/hooks.json -->` directive (accumulates); else a README.md
# watches its own directory; docs/plans/*.md without a directive and any doc watching nothing are exempt.
# Usage: doc-staleness.sh check [--quiet] [--repo R] [--threshold N]
#        doc-staleness.sh info <doc> [--repo R]
#   check: one `stale: <doc> -- <n> commits behind (watches: ...)` line per hit; --quiet prints only the summary
#   line, and only when N > 0. ALWAYS exit 0 (a report, never a gate). Spends no model tokens.
#   info: one line `<doc_sha>TAB<behind>TAB<watches>` (rc 1 when exempt or unwatched), read by doc-regen-brief.sh.
# bash-3.2-safe; git only.
# Selftest: tests/check-doc-staleness.sh
set -u

# _ds_timebox <secs> <cmd...> -- portable time box (perl alarm first: the
# macOS floor ships no GNU `timeout`, so guarding on it degrades to
# unbounded exactly where a wedged remote would hang the loop).
_ds_timebox() {
    local secs="$1"; shift
    if command -v perl >/dev/null 2>&1; then
        perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
    elif command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        "$@"
    fi
}

_ds_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ds_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_ds_dir/../lib/doc-only.sh"

cmd="${1:-check}"
info_doc=""
case "$cmd" in
    check) shift ;;
    info)  shift; info_doc="${1:-}"; [ -n "$info_doc" ] || { echo "doc-staleness.sh: info requires a doc path" >&2; exit 2; }; shift ;;
    --*)   cmd="check" ;;
    *)     shift ;;
esac

quiet=0
repo=""
threshold=""
while [ $# -gt 0 ]; do
    case "$1" in
        --quiet) quiet=1; shift ;;
        --repo) repo="$2"; shift 2 ;;
        --threshold) threshold="$2"; shift 2 ;;
        *) echo "usage: doc-staleness.sh check [--quiet] [--repo R] [--threshold N]" >&2; exit 0 ;;
    esac
done

[ -n "$repo" ] || repo=$(git rev-parse --show-toplevel 2>/dev/null) || repo=$(pwd)
[ -n "$repo" ] || repo=$(pwd)

[ -n "$threshold" ] || threshold=$(devloop_config docs.staleCommitThreshold "5")
case "$threshold" in ''|*[!0-9]*) threshold=5 ;; esac

# Mainline resolution (fetch-tolerant, same posture as cadence-due.sh).
default_branch=$(devloop_default_branch_local "$repo")
if git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    _ds_timebox 10 git -C "$repo" fetch origin "$default_branch" -q 2>/dev/null || true
fi
merge_ref="refs/remotes/origin/$default_branch"   # full ref: a short "origin/main" resolves to a local branch or tag first
git -C "$repo" rev-parse --verify -q "$merge_ref" >/dev/null 2>&1 || merge_ref="refs/heads/$default_branch"
git -C "$repo" rev-parse --verify -q "$merge_ref" >/dev/null 2>&1 || merge_ref="HEAD"

if [ "$cmd" = "info" ]; then
    f="$info_doc"
    full="$repo/$f"
    [ -f "$full" ] || exit 1
    watches=$(grep -o '<!-- devloop:watches [^>]*-->' "$full" 2>/dev/null \
        | sed 's/<!-- devloop:watches //; s/ *-->//' | tr '\n' ' ')
    if [ -z "$watches" ]; then
        case "$f" in docs/plans/*) exit 1 ;; esac
        case "$(basename "$f")" in
            README.md) watches=$(dirname "$f") ;;
            *) exit 1 ;;
        esac
    fi
    doc_sha=$(git -C "$repo" log -1 --format=%H "$merge_ref" -- "$f" 2>/dev/null)
    [ -n "$doc_sha" ] || exit 1
    # shellcheck disable=SC2086
    behind=$(git -C "$repo" rev-list --count "${doc_sha}..${merge_ref}" -- $watches 2>/dev/null)
    case "$behind" in ''|*[!0-9]*) behind=0 ;; esac
    printf '%s\t%s\t%s\n' "$doc_sha" "$behind" "$watches"
    exit 0
fi

files=$(git -C "$repo" ls-files '*.md' 2>/dev/null | grep -v '^kanban/' | grep -v '^\.claude/' || true)
[ -n "$files" ] || exit 0

stale_count=0

while IFS= read -r f; do
    [ -n "$f" ] || continue
    full="$repo/$f"
    [ -f "$full" ] || continue

    watches=$(grep -o '<!-- devloop:watches [^>]*-->' "$full" 2>/dev/null \
        | sed 's/<!-- devloop:watches //; s/ *-->//' | tr '\n' ' ')

    if [ -z "$watches" ]; then
        case "$f" in
            docs/plans/*) continue ;;   # plan anchors: historical records
        esac
        case "$(basename "$f")" in
            README.md) watches=$(dirname "$f") ;;
            *) continue ;;
        esac
    fi

    doc_sha=$(git -C "$repo" log -1 --format=%H "$merge_ref" -- "$f" 2>/dev/null)
    [ -n "$doc_sha" ] || continue

    # shellcheck disable=SC2086 # watches is a deliberate word list
    behind=$(git -C "$repo" rev-list --count "${doc_sha}..${merge_ref}" -- $watches 2>/dev/null)
    case "$behind" in ''|*[!0-9]*) continue ;; esac

    if [ "$behind" -ge "$threshold" ]; then
        stale_count=$((stale_count + 1))
        [ "$quiet" -eq 1 ] || echo "stale: $f -- $behind commits behind (watches: $watches)"
    fi
done <<EOF
$files
EOF

if [ "$stale_count" -gt 0 ] && [ "$quiet" -eq 1 ]; then
    echo "doc-staleness: $stale_count stale doc(s) -- run doc-staleness.sh check for the list, /maxine-agents:doc-regen to refresh"
fi
exit 0
