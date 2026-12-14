#!/bin/bash
# scripts/redact.sh -- the redaction command: check or clean text against the SAME
# deny-list the guards enforce (lib/redact.sh), so cleanup and enforcement can never disagree.
#
#   redact.sh --check [--target <[host/]owner/repo>] <file|->...
#       Prints `<location>\t<token>` for every private identifier found. Without --target:
#       exit 1 on any hit. With --target: a hit blocks (exit 1) only when the target is not
#       private -- public, or a visibility that cannot be determined (fail closed); into a
#       private target it exits 0 and says so on stderr. `-` reads stdin. A target that is not
#       private while the private-repository list has never been fetched is exit 3.
#   redact.sh --apply <file>...
#       Rewrites every hit to `[redacted]` in place and prints `<file>\t<count>`. Run it only
#       on text you mean to clean; no guard ever rewrites silently.
#   redact.sh --list       print the compiled deny-list (kind, value...)
#   redact.sh --refresh    refetch the private-repository list now (time-boxed)
#
# Exit: 0 clean (or allowed), 1 hits, 2 usage, 3 cannot evaluate (no perl, unreadable file).
# Config: redact.owners, redact.terms, redact.cardPrefixes (docs/redaction.md).
# bash-3.2-safe; no process substitution.
set -u

_rd_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rd_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rd_dir/../lib/redact.sh"

usage() {
    sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

mode="${1:-}"
[ $# -gt 0 ] && shift
target=""
case "$mode" in
    --list) devloop_redact_entries; exit 0 ;;
    --refresh) devloop_redact_refresh --force; devloop_redact_entries | cut -f1 | sort | uniq -c; exit 0 ;;
    --check)
        if [ "${1:-}" = "--target" ]; then
            [ -n "${2:-}" ] || usage
            target="$2"; shift 2
        fi
        ;;
    --apply) ;;
    *) usage ;;
esac
[ $# -gt 0 ] || usage

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-redact.XXXXXX") || { echo "redact: mktemp failed" >&2; exit 3; }
trap 'rm -rf "${tmp:?}"' EXIT
entries="$tmp/entries"
devloop_redact_entries > "$entries" || { echo "redact: could not build the deny-list" >&2; exit 3; }

if [ "$mode" = "--apply" ]; then
    rc=0
    for f in "$@"; do
        if [ ! -f "$f" ]; then echo "redact: not a file: $f" >&2; rc=3; continue; fi
        [ -s "$entries" ] || { printf '%s\t0\n' "$f"; continue; }
        devloop_redact_apply "$entries" "$f" || { echo "redact: could not rewrite $f" >&2; rc=3; }
    done
    exit "$rc"
fi

# --check
hits="$tmp/hits"
: > "$hits"
if [ -n "$target" ] && ! devloop_redact_known; then
    vis=$(devloop_redact_visibility "$target")
    if [ "$vis" != "private" ]; then
        echo "redact: could not evaluate: $target is $vis and the private-repository list has never been fetched here (run --refresh, or write ~/.claude/maxine-agents/redact-extras.txt)" >&2
        exit 3
    fi
fi
devloop_redact_known || echo "redact: note: the private-repository list has never been fetched on this machine; only the configured extras are checked" >&2
[ -s "$entries" ] || exit 0
for f in "$@"; do
    label="$f"
    if [ "$f" = "-" ]; then
        cat > "$tmp/stdin" || exit 3
        f="$tmp/stdin"; label="stdin"
    fi
    [ -r "$f" ] || { echo "redact: cannot read $label" >&2; exit 3; }
    devloop_redact_scan "$entries" text "$label" "$f" >> "$hits"
    case "$?" in 0|1) ;; *) echo "redact: could not scan $label (perl missing?)" >&2; exit 3 ;; esac
done
[ -s "$hits" ] || exit 0

if [ -n "$target" ]; then
    vis=$(devloop_redact_visibility "$target")
    if [ "$vis" = "private" ]; then
        echo "redact: $(wc -l < "$hits" | tr -d ' ') hit(s) allowed: $target is private" >&2
        exit 0
    fi
    echo "redact: private identifier(s) headed for $target (visibility: $vis):" >&2
fi
cat "$hits"
exit 1
