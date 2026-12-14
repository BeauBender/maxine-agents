#!/bin/bash
# scripts/harvest-review-comments.sh -- deterministic PR-review-feedback collection: every review comment and
# non-empty review body on PRs merged since the last harvest, one JSONL record each in
# .claude/.review-feedback.jsonl: {"ts","pr","author","path","line","comment","normal","repeat"}.
# normal = devloop_normalize_title over the first 160 chars; repeat = an earlier record has this normal (the
# "lesson did not stick" signal /maxine-agents:harvest-feedback turns into a FIX card; vsm-report.sh reads it back).
# Window: --since ISO8601, else the harvest cadence marker's ts, else 7 days back. Routing is not this
# script's job. Degrades: no gh or an unresolvable repo -> one notice, exit 0. REVIEW_FEEDBACK_LOG overrides
# the log path and bypasses the tier-c coverage guard. bash-3.2-safe; gh --jq only (never system jq).
# Selftest: tests/check-harvest-review-comments.sh
set -u

_hr_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_hr_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_hr_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_hr_dir/../lib/normalize-title.sh"
# shellcheck source=/dev/null
. "$_hr_dir/../lib/gh-pr-rest.sh"   # the merged-PR list rides REST (GraphQL is refused in cloud sessions)

since=""
while [ $# -gt 0 ]; do
    case "$1" in
        --since) since="${2:-}"; shift 2 ;;
        *) echo "usage: harvest-review-comments.sh [--since ISO8601]" >&2; exit 0 ;;
    esac
done

command -v gh >/dev/null 2>&1 || { echo "harvest: skipped (gh absent -- the PR plane needs it)"; exit 0; }
root=$(_kanban_repo_root) || { echo "harvest: skipped (not a git repo)"; exit 0; }
repo_slug=$(_kanban_issues_repo 2>/dev/null) || repo_slug=""
[ -n "$repo_slug" ] || { echo "harvest: skipped (no resolvable owner/repo -- set kanban.repo)"; exit 0; }

log="${REVIEW_FEEDBACK_LOG:-$root/.claude/.review-feedback.jsonl}"
_hr_writable() {
    [ -n "${REVIEW_FEEDBACK_LOG:-}" ] && return 0
    git -C "$root" check-ignore -q ".claude/.review-feedback.jsonl" 2>/dev/null
}
_hr_writable || { echo "harvest: skipped (.claude/.review-feedback.jsonl is not gitignored here -- run /maxine-agents:init)"; exit 0; }

if [ -z "$since" ]; then
    gc=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
    [ -n "$gc" ] && [ -f "$gc/maxine-agents/cadence/harvest" ] \
        && since=$(sed -n 's/.*"ts":"\([^"]*\)".*/\1/p' "$gc/maxine-agents/cadence/harvest" 2>/dev/null)
fi
[ -n "$since" ] || since=$(date -u -d "-7 days" +%FT%TZ 2>/dev/null || date -u -v -7d +%FT%TZ 2>/dev/null || echo "1970-01-01T00:00:00Z")

_hr_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

# The PRs merged since the window, over REST: closed PRs newest-updated first (a merged PR's
# updated_at is never before its merged_at, so paging stops at the first page that ends before the
# window), keeping those with merged_at on or after the window's date (`merged:>=DATE`, as before),
# the 50 newest merges, handled oldest first (so a later PR's repeated comment is the repeat). Best effort: a page-cap stop (rc 3) still uses what was read; any
# other failure ends the harvest quietly (exit 0), saying so.
hr_since_date="${since%%T*}"
case "$hr_since_date" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) hr_since_date="1970-01-01" ;; esac
hr_rows=$(MAXINE_AGENTS_PR_TIMEOUT="${HARVEST_PR_TIMEOUT:-60}" MAXINE_AGENTS_PR_SORT=updated MAXINE_AGENTS_PR_UPDATED_SINCE="$hr_since_date" \
    devloop_pr_rest_list "$repo_slug" closed "" "" 1000 \
    "select(.mergedAt != null and .mergedAt >= \"${hr_since_date}\") | \"\\(.mergedAt) \\(.number)\"" partial 2>/dev/null); hr_rc=$?
case "$hr_rc" in
    0|3) ;;
    *) echo "harvest: skipped (could not read the merged PRs of $repo_slug over REST, rc $hr_rc)"; exit 0 ;;
esac
prs=$(printf '%s\n' "$hr_rows" | sort -r | head -50 | sort | awk 'NF { print $2 }')
[ -n "$prs" ] || { echo "harvest: 0 merged PRs since $since -- nothing to collect"; exit 0; }

new_count=0
repeat_count=0
now=$(date -u +%FT%TZ)
mkdir -p "$(dirname "$log")" 2>/dev/null || true

while IFS= read -r prn; do
    [ -n "$prn" ] || continue
    case "$prn" in *[!0-9]*) continue ;; esac
    # Review comments (inline) + review bodies (top-level), one TSV row
    # each: author<TAB>path<TAB>line<TAB>body-with-encoded-newlines.
    rows=$(gh api "repos/${repo_slug}/pulls/${prn}/comments" \
        --jq '.[] | [.user.login, (.path // "-"), (.line // 0), (.body | gsub("\n"; "\\n") | gsub("\t"; " "))] | @tsv' 2>/dev/null)
    rrows=$(gh api "repos/${repo_slug}/pulls/${prn}/reviews" \
        --jq '.[] | select((.body // "") != "") | [.user.login, "-", 0, (.body | gsub("\n"; "\\n") | gsub("\t"; " "))] | @tsv' 2>/dev/null)
    all_rows="$rows
$rrows"
    while IFS=$'\t' read -r author path line body; do
        [ -n "${author:-}" ] || continue
        [ -n "${body:-}" ] || continue
        # Already harvested this exact PR+author+body? (idempotent re-runs)
        if [ -f "$log" ] && grep -qF "\"pr\":${prn},\"author\":$(_hr_json_str "$author"),\"path\":$(_hr_json_str "$path")" "$log" 2>/dev/null \
            && grep -qF "$(_hr_json_str "$body")" "$log" 2>/dev/null; then
            continue
        fi
        normal=$(devloop_normalize_title "$(printf '%s' "$body" | cut -c1-160)")
        [ -n "$normal" ] || continue
        repeat=false
        if [ -f "$log" ] && grep -qF "\"normal\":$(_hr_json_str "$normal")" "$log" 2>/dev/null; then
            repeat=true
            repeat_count=$((repeat_count + 1))
        fi
        case "$line" in ''|*[!0-9]*) line=0 ;; esac
        printf '{"ts":%s,"pr":%s,"author":%s,"path":%s,"line":%s,"comment":%s,"normal":%s,"repeat":%s}\n' \
            "$(_hr_json_str "$now")" "$prn" "$(_hr_json_str "$author")" "$(_hr_json_str "$path")" \
            "$line" "$(_hr_json_str "$(printf '%s' "$body" | cut -c1-400)")" \
            "$(_hr_json_str "$normal")" "$repeat" >> "$log" 2>/dev/null || true
        new_count=$((new_count + 1))
    done <<ROWEOF
$all_rows
ROWEOF
done <<EOF
$prs
EOF

echo "harvest: $new_count new record(s), $repeat_count repeat(s) since $since -> $log"
exit 0
