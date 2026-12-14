#!/bin/bash
# scripts/handoff-note.sh -- park / hand off: publish the work, THEN post the note.
# Usage: handoff-note.sh [--card <id>] [--issue <n>] [--note "<text>"] [<branch>...]
# 1. Every named branch and every worktree branch holding session work is published first (lib/final-push.sh
#    -> branch-push.sh final: plain push, never the default or protected branch, never forced, localOnly respected).
# 2. If any cannot be, refusal lines (branch, unpushed count, why) go to stderr, NOTHING is posted, exit 1.
# 3. Otherwise the note (text, one bullet per published branch with its URL and compare link, then
#    local-only branches) goes to stdout; with --issue <n> it is also posted as an Issue comment
#    (repo: KANBAN_ISSUES_REPO, else kanban.repo, else the origin slug). A gh failure exits 1 AFTER the push.
# No credential is read here. bash-3.2-safe.
# Selftest: tests/check-handoff-push.sh
set -u

_hn_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_hn_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_hn_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_hn_dir/../lib/final-push.sh"

die() { echo "handoff-note: $*" >&2; exit 1; }

card=""; issue=""; note=""; branches=()
while [ $# -gt 0 ]; do
    case "$1" in
        --card)  [ $# -ge 2 ] || die "--card needs a value"; card="$2"; shift 2 ;;
        --issue) [ $# -ge 2 ] || die "--issue needs a value"; issue="$2"; shift 2 ;;
        --note)  [ $# -ge 2 ] || die "--note needs a value"; note="$2"; shift 2 ;;
        -*)      echo "usage: handoff-note.sh [--card <id>] [--issue <n>] [--note \"<text>\"] [<branch>...]" >&2; exit 2 ;;
        *)       branches[${#branches[@]}]="$1"; shift ;;
    esac
done
case "$issue" in ''|*[!0-9]*) [ -z "$issue" ] || die "--issue wants an Issue number, got '$issue'" ;; esac

root=$(_devloop_repo_root 2>/dev/null || true)
[ -n "$root" ] || die "not inside a git repo"
# shellcheck disable=SC2034 # read by lib/final-push.sh
MAXINE_AGENTS_FINAL_DIR="$root"
final_rc=0
# each branch is one quoted argument (no word-splitting, no globbing against the working
# tree); the ${a[@]+...} form keeps an empty array safe under `set -u` on bash 3.2
devloop_final_push ${branches[@]+"${branches[@]}"} || final_rc=$? # GUARD:notepush
if [ "$final_rc" -ne 0 ]; then
    printf '%s\n' "$MAXINE_AGENTS_FINAL_OUT" >&2
    die "refused: the work is not on the remote yet, so nothing was posted (the commits are untouched on the local branches)"
fi

text="**Handoff${card:+ for $card}**"
[ -z "$note" ] || text="$text

$note"
if [ -n "$MAXINE_AGENTS_FINAL_LINKS" ]; then
    text="$text

Branches on the remote:
$MAXINE_AGENTS_FINAL_LINKS"
fi
printf '%s\n' "$text"

if [ -n "$issue" ]; then
    repo="${KANBAN_ISSUES_REPO:-}"
    [ -n "$repo" ] || repo=$(devloop_config kanban.repo "" 2>/dev/null || true)
    [ -n "$repo" ] || repo=$(devloop_origin_slug "$root" 2>/dev/null || true)
    # mktemp: a fresh private file, never a predictable name a planted symlink could redirect
    bodyf=$(mktemp "${TMPDIR:-/tmp}/handoff-note.XXXXXX") || die "could not create a temporary file under ${TMPDIR:-/tmp}"
    printf '%s\n' "$text" > "$bodyf" || { rm -f "$bodyf"; die "could not write $bodyf"; }
    if ! gh issue comment "$issue" ${repo:+-R "$repo"} --body-file "$bodyf" >/dev/null; then
        rm -f "$bodyf"
        die "the branches are pushed, but gh could not post the comment on #$issue; the note above is ready to post by hand"
    fi
    rm -f "$bodyf"
fi
exit 0
