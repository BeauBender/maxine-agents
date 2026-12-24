#!/bin/bash
# scripts/pr-advice.sh -- advice on a pull request that is about to be made; it never refuses, and always exits 0.
# Usage: pr-advice.sh <file with the text of the pull request> [--base <ref>]   (--base as for risk-tier.sh classify)
#   size:    HEAD changes more lines than prs.adviseLines (default 1000, 0 = off) and no line of the text starts with "Size:"
#   tickets: the text closes two or more tickets, and one of them neither names another of them (by number, card id or
#            depends: label) nor is named by one. Each closed ticket is then read once, over REST.
# One line for each on stdout. What cannot be read (the diff, the repository, a ticket) gives no advice; the reason is on stderr.
# Not part of a hook: the pre-PR hook runs on every command and must stay fast.
set -u

_pa_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pa_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_pa_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_pa_dir/../lib/gh-pr-rest.sh"

text="${1:-}"
[ -r "$text" ] || { echo "pr-advice.sh: cannot read '$text' -- usage: pr-advice.sh <text-file> [--base <ref>]" >&2; exit 0; }
shift

limit=$(devloop_config prs.adviseLines 1000)
case "$limit" in ''|*[!0-9]*) limit=1000 ;; esac
if [ "$limit" -gt 0 ] && ! grep -q '^Size:' "$text"; then
    lines=$("$_pa_dir/risk-tier.sh" classify "$@")
    lines="${lines#* lines=}"; lines="${lines%% *}"
    case "$lines" in ''|*[!0-9]*) lines=0 ;; esac
    [ "$lines" -le "$limit" ] || echo "size: this pull request changes $lines lines, over the limit of $limit (prs.adviseLines): split it, or say why it is one change on a line that starts with \"Size:\""
fi

closed=$(grep -oiE '(^|[^[:alnum:]_])(close[sd]?|fix(e[sd])?|resolve[sd]?):? +#[0-9]+' "$text" | sed 's/.*#//' | awk '!seen[$0]++')
[ "$(printf '%s\n' "$closed" | grep -c .)" -ge 2 ] || exit 0
repo=$(devloop_pr_rest_slug) || { echo "pr-advice.sh: the repository cannot be resolved -- no advice on the tickets" >&2; exit 0; }
rows=""
for n in $closed; do
    row=$(_issues_rest_view "$repo" "$n" '[.labels[].name] as $l | [.number, ([$l[] | select(startswith("id:")) | ltrimstr("id:")][0] // ""), .body + " " + ($l | join(" "))] | @tsv') || exit 0
    rows="$rows$row
"
done
printf '%s' "$rows" | LC_ALL=C awk -F'\t' '
    function names(t, w,   p, at) {   # t holds w as a whole word
        if (w == "") return 0
        for (at = 0; (p = index(substr(t, at + 1), w)) > 0; ) {
            at += p
            if ((at == 1 || substr(t, at - 1, 1) !~ /[A-Za-z0-9_]/) && substr(t, at + length(w), 1) !~ /[A-Za-z0-9_]/) return 1
        }
        return 0
    }
    { num[NR] = "#" $1; id[NR] = $2; gsub(/\\[nrt]/, " ", $3); text[NR] = $3; all = all (NR > 1 ? " " : "") "#" $1 }
    END {
        for (i = 1; i <= NR; i++) {
            linked = 0
            for (j = 1; j <= NR; j++)
                if (j != i && (names(text[i], num[j]) || names(text[i], id[j]) || names(text[j], num[i]) || names(text[j], id[i]))) linked = 1
            if (linked) continue
            print "tickets: this pull request closes " all ", and " num[i] " neither names another of them nor is named by one: one pull request per ticket, or say in the ticket why they belong together"
            exit
        }
    }'
exit 0
