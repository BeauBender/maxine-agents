#!/bin/bash
# scripts/spawn-brief.sh -- print a spawn brief as the static preamble
# (docs/implementer-preamble.md or docs/reviewer-preamble.md) byte-for-byte,
# then the per-spawn tail. Every brief of a role shares the preamble as its
# prefix, so the prompt cache hits on it; everything that varies per spawn
# (card, git log paste, BUDGET: line, worktree path, fastChecks) belongs in the tail.
#
# usage: spawn-brief.sh implementer|reviewer --tail-file <file|->
# rc 0 ok; 2 usage, a failed stdin buffer write, or a tail that is not a readable non-empty file (nothing is printed then). bash-3.2-safe.
set -u
here=$(cd "$(dirname "$0")" && pwd)
docs="$here/../docs"
usage="usage: spawn-brief.sh implementer|reviewer --tail-file <file|->"
role="${1:-}"
case "$role" in
  implementer) pre="$docs/implementer-preamble.md" ;;
  reviewer) pre="$docs/reviewer-preamble.md" ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
if [ "${2:-}" != "--tail-file" ] || [ -z "${3:-}" ]; then echo "$usage" >&2; exit 2; fi
tail_file="$3"
[ -r "$pre" ] || { echo "spawn-brief.sh: preamble not readable: $pre" >&2; exit 2; }
# validate the tail before printing anything: a brief is never half-printed
scratch=""
if [ "$tail_file" = "-" ]; then
  scratch=$(mktemp "${TMPDIR:-/tmp}/spawn-brief-XXXXXX") || exit 2
  trap 'rm -f "${scratch:?}"' EXIT
  cat > "${scratch:?}" || { echo "spawn-brief.sh: cannot buffer the stdin tail" >&2; exit 2; }
  tail_file="$scratch"
fi
if [ ! -f "$tail_file" ] || [ ! -r "$tail_file" ] || [ ! -s "$tail_file" ]; then
  echo "spawn-brief.sh: tail must be a readable, non-empty file: $3" >&2; exit 2
fi
cat "$pre" "$tail_file"
