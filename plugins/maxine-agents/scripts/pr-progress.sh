#!/bin/bash
# scripts/pr-progress.sh -- a card's progress as a collapsible section of its pull request body.
#   pr-progress.sh render <card>               print the <details> block from progress-data.sh --card (local logs only)
#   pr-progress.sh sync <card> <pr>            replace the text between the two marker comments in the PR body
#   pr-progress.sh sync-head <card> <sha>      the same for the one open PR whose head is <sha>; none or several is a no-op
#   pr-progress.sh finalize <card> <pr>        sync, read the body back, and sync once more if the block is missing
# Only the marker region changes; every other byte of the body is kept (CRLF, a missing final newline). With no markers
# the block is appended once. An unchanged block makes no write. A sync never fails its caller: a problem is logged as a
# progress_sync_failed telemetry event and the call exits 0. Usage errors exit 2. Writes no tracked file.
# One deadline (MAXINE_AGENTS_PR_PROGRESS_TIMEOUT seconds, default 10) bounds all the gh calls of one invocation.
set -u

_pp_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pp_dir/../lib/gh-pr-rest.sh"

_pp_start='<!-- maxine:progress:start -->'
_pp_end='<!-- maxine:progress:end -->'

_pp_usage() {
    sed -n 's/^#   \(pr-progress.sh .*\)$/\1/p' "$0" >&2
    exit 2
}

_pp_valid_card() { case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac; return 0; }
_pp_valid_sha() { case "$1" in *[!0-9a-f]*) return 1 ;; esac; [ "${#1}" -eq 40 ]; }
_pp_valid_pr() { case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac; return 0; }

# one deadline per invocation: every gh call gets what is left of it, so a slow host cannot be waited on once per call
_pp_deadline=0
_pp_arm() {
    local n="${MAXINE_AGENTS_PR_PROGRESS_TIMEOUT:-10}"
    case "$n" in ''|*[!0-9]*|0*|??????*) n=10 ;; esac
    _pp_deadline=$(( $(date +%s) + n ))
}
# _pp_t -- hand the time left to the gh library; non-zero when the deadline is spent. Runs in the caller's shell.
_pp_t() {
    local left=$(( _pp_deadline - $(date +%s) ))
    [ "$left" -ge 1 ] || return 1
    MAXINE_AGENTS_PR_TIMEOUT="$left"
    export MAXINE_AGENTS_PR_TIMEOUT
}

_pp_emit_failed() { # <card> <pr> <why>
    [ -f "$_pp_dir/loop-telemetry.sh" ] || return 0
    /bin/bash "$_pp_dir/loop-telemetry.sh" emit progress_sync_failed "card=$1" "pr=$2" "why=$3" >/dev/null 2>&1 </dev/null || true
    return 0
}

IFS= read -r -d '' _pp_summary_awk <<'AWK' || :
BEGIN { FS = "\t" }
/^## / { sec = substr($0, 4); next }
sec == "stages" && $1 == "row" && $2 != "card" {
    if ($5 + 0 > 0) total += $5 + 0
    if ($3 ~ /^review#/) rounds++
}
sec == "kind" && $1 != "kind" && $3 + 0 > 0 { kinds = kinds (kinds == "" ? "" : ", ") $1 " " tok($3) }
function tok(n) {
    if (n >= 1000000) return sprintf("%.1fM", n / 1000000)
    if (n >= 1000) return sprintf("%.0fk", n / 1000)
    return n
}
function dur(s,    h, m) {
    if (s <= 0) return "no data"
    if (s < 60) return s "s"
    if (s < 3600) return int(s / 60) "m"
    h = int(s / 3600); m = int((s - h * 3600) / 60)
    return h "h" (m < 10 ? "0" : "") m "m"
}
END { printf "%s\t%d\t%s\n", dur(total), rounds, (kinds == "" ? "no data" : kinds) }
AWK

# _pp_render <card> -- the marker-wrapped block on stdout; non-zero when the data cannot be read
_pp_render() {
    local card="$1" data chart sums dur_s rounds tokens
    data=$(/bin/bash "$_pp_dir/progress-data.sh" --card "$card" --no-fetch 2>/dev/null </dev/null) || return 1
    [ -n "$data" ] || return 1
    chart=$(/bin/bash "$_pp_dir/progress.sh" --card "$card" --no-fetch 2>/dev/null </dev/null | sed '1d') || return 1
    sums=$(printf '%s\n' "$data" | awk "$_pp_summary_awk")
    dur_s=$(printf '%s' "$sums" | cut -f1)
    rounds=$(printf '%s' "$sums" | cut -f2)
    tokens=$(printf '%s' "$sums" | cut -f3)
    printf '%s\n' "$_pp_start"
    printf '<details><summary>Progress: %s \xc2\xb7 stages %s \xc2\xb7 %s review rounds</summary>\n\n' "$card" "$dur_s" "$rounds"
    printf '```\n%s\ntokens by kind: %s\n```\n\n</details>\n' "$chart" "$tokens"
    printf '%s\n' "$_pp_end"
}

IFS= read -r -d '' _pp_splice_awk <<'AWK' || :
BEGIN { while ((getline l < blk) > 0) block = block l "\n" }
{ L[++n] = $0; t = $0; sub(/\r$/, "", t); gsub(/^[ \t]+|[ \t]+$/, "", t)
  if (!s && t == st) s = n
  else if (s && !e && t == en) e = n }
END {
    if (!s) exit 4
    if (!e) exit 3
    for (i = 1; i < s; i++) printf "%s\n", L[i]
    printf "%s", block
    for (i = e + 1; i <= n; i++) printf "%s\n", L[i]
}
AWK

# _pp_body_file <repo> <pr> <out> -- the PR body, byte for byte, into <out>
_pp_body_file() {
    local repo="$1" pr="$2" out="$3" t size
    _ghpr_repo_parse "$repo" || return 1
    _pp_t || return 1
    t=$(_ghpr_timeout)
    # shellcheck disable=SC2154 # set by lib/gh-pr-rest.sh
    _ghpr_gh_for "$t" "$t" api ${_ghpr_host:+--hostname "$_ghpr_host"} "repos/${_ghpr_slug}/pulls/${pr}" --jq '.body // ""' > "$out.raw" 2>/dev/null || return 1
    size=$(wc -c < "$out.raw" | tr -d ' ')
    # gh prints the string and one newline; that newline is not part of the body
    if [ "${size:-0}" -gt 0 ] && [ "$(tail -c 1 "$out.raw" | od -An -c | tr -d ' ')" = '\n' ]; then
        # BSD head rejects -c 0, so an empty body is written directly
        if [ "$size" -eq 1 ]; then : > "$out"; else head -c $((size - 1)) "$out.raw" > "$out"; fi
    else
        cat "$out.raw" > "$out"
    fi
}

_pp_repo() {
    local r="${MAXINE_AGENTS_PR_REPO:-${KANBAN_ISSUES_REPO:-}}"
    [ -n "$r" ] || { _pp_t && r=$(devloop_pr_rest_slug . 2>/dev/null); } || r=""
    printf '%s' "$r"
}

# _pp_build <dir> -- <dir>/body (current) + <dir>/block -> <dir>/new; rc 0 built, 3 start without end
_pp_build() {
    local d="$1" rc=0 size
    size=$(wc -c < "$d/body" | tr -d ' ')
    LC_ALL=C awk -v blk="$d/block" -v st="$_pp_start" -v en="$_pp_end" "$_pp_splice_awk" "$d/body" > "$d/new" || rc=$?
    case "$rc" in
        0)
            # awk ended every line with a newline; the body may not have
            if [ "$size" -gt 0 ] && [ "$(tail -c 1 "$d/body" | od -An -c | tr -d ' ')" != '\n' ]; then
                head -c $(( $(wc -c < "$d/new" | tr -d ' ') - 1 )) "$d/new" > "$d/new.t" && mv "$d/new.t" "$d/new"
            fi
            ;;
        4)
            cat "$d/body" > "$d/new"
            if [ "$size" -gt 0 ]; then
                if [ "$(tail -c 1 "$d/body" | od -An -c | tr -d ' ')" = '\n' ]; then printf '\n' >> "$d/new"; else printf '\n\n' >> "$d/new"; fi
            fi
            cat "$d/block" >> "$d/new"
            ;;
        *) return 3 ;;
    esac
    return 0
}

# _pp_sync <card> <pr> -- 0 done or unchanged, 1 failed (already logged)
_pp_sync() {
    local card="$1" pr="$2" d repo t rc=0
    d=$(mktemp -d "${TMPDIR:-/tmp}/pr-progress.XXXXXX") || return 1
    repo=$(_pp_repo)
    if [ -z "$repo" ]; then _pp_emit_failed "$card" "$pr" "no repository"; rm -rf "${d:?}"; return 1; fi
    if ! _pp_render "$card" > "$d/block"; then _pp_emit_failed "$card" "$pr" "no progress data"; rm -rf "${d:?}"; return 1; fi
    if ! _pp_body_file "$repo" "$pr" "$d/body"; then _pp_emit_failed "$card" "$pr" "body read failed"; rm -rf "${d:?}"; return 1; fi
    if ! _pp_build "$d"; then _pp_emit_failed "$card" "$pr" "start marker without an end marker"; rm -rf "${d:?}"; return 1; fi
    if cmp -s "$d/body" "$d/new"; then rm -rf "${d:?}"; return 0; fi
    if ! _pp_t; then _pp_emit_failed "$card" "$pr" "deadline spent"; rm -rf "${d:?}"; return 1; fi
    t=$(_ghpr_timeout)
    _ghpr_gh_for "$t" "$t" api ${_ghpr_host:+--hostname "$_ghpr_host"} -X PATCH "repos/${_ghpr_slug}/pulls/${pr}" -F "body=@$d/new" --jq .number >/dev/null 2>&1 || rc=1
    [ "$rc" -eq 0 ] || _pp_emit_failed "$card" "$pr" "body write failed"
    rm -rf "${d:?}"
    return "$rc"
}

# _pp_current <card> <pr> -- 0 when the PR body already holds the block as rendered now, 1 when it does not, 2 when it
# could not be read (an unreadable body is not evidence of a missing block)
_pp_current() {
    local card="$1" pr="$2" d repo ok=2
    d=$(mktemp -d "${TMPDIR:-/tmp}/pr-progress.XXXXXX") || return 2
    repo=$(_pp_repo)
    if [ -n "$repo" ] && _pp_render "$card" > "$d/block" && _pp_body_file "$repo" "$pr" "$d/body" && _pp_build "$d"; then
        if cmp -s "$d/body" "$d/new"; then ok=0; else ok=1; fi
    fi
    rm -rf "${d:?}"
    return "$ok"
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
render)
    [ $# -eq 1 ] && _pp_valid_card "$1" || _pp_usage
    _pp_render "$1" || { echo "pr-progress: no progress data for $1" >&2; exit 1; }
    ;;
sync)
    [ $# -eq 2 ] && _pp_valid_card "$1" && _pp_valid_pr "$2" || _pp_usage
    _pp_arm
    _pp_sync "$1" "$2" || true
    ;;
sync-head)
    [ $# -eq 2 ] && _pp_valid_card "$1" && _pp_valid_sha "$2" || _pp_usage
    _pp_arm
    repo=$(_pp_repo)
    [ -n "$repo" ] || exit 0
    # the sync below reuses the slug just resolved instead of asking the host again
    MAXINE_AGENTS_PR_REPO="$repo"
    export MAXINE_AGENTS_PR_REPO
    _pp_t || exit 0
    # every open PR as "<fork flag> <head sha> <number>"; a fork PR can carry the same sha but is not the lane's PR
    rows=$(devloop_pr_rest_list "$repo" open "" "" 1000 '(.isCrossRepository | tostring) + " " + .headRefOid + " " + (.number | tostring)' 2>/dev/null </dev/null) || exit 0
    hits=$(printf '%s\n' "$rows" | awk -v s="$2" '$1 == "false" && $2 == s { print $3 }')
    [ "$(printf '%s\n' "$hits" | grep -c .)" -eq 1 ] && _pp_valid_pr "$hits" || exit 0
    _pp_sync "$1" "$hits" || true
    ;;
finalize)
    [ $# -eq 2 ] && _pp_valid_card "$1" && _pp_valid_pr "$2" || _pp_usage
    _pp_arm
    # a failed first sync is already logged; reading back and writing again would only wait on the same host twice
    if _pp_sync "$1" "$2"; then
        cur=0
        _pp_current "$1" "$2" || cur=$?
        if [ "$cur" -ne 0 ]; then
            [ "$cur" -ne 1 ] || _pp_emit_failed "$1" "$2" "block missing or stale after merge"
            _pp_sync "$1" "$2" || true
        fi
    fi
    ;;
*) _pp_usage ;;
esac
exit 0
