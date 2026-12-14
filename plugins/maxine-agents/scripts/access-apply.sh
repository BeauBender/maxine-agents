#!/bin/bash
# scripts/access-apply.sh -- hold a consumer repo's access policy.
#
# GitHub can restrict who CREATES issues and pull requests permanently, but has no permanent setting
# for who may comment or react. Two mechanisms cover that: locking each conversation (permanent;
# lib/access.sh locks what the loop creates, `--sweep` below locks the rest) and a repository
# interaction limit, which expires after six months at most. This script renews the limit before it
# lapses, so a consumer that wants "collaborators only" keeps it without a person.
#
#   access-apply.sh [apply]   With access.interactionLimit set (existing_users | contributors_only |
#                             collaborators_only): GET repos/<repo>/interaction-limits; when no limit
#                             is set, a different one is, or it expires within
#                             access.interactionLimitRenewDays days (default 30), PUT the limit with
#                             expiry=six_months and report (and emit to loop telemetry) the new
#                             expires_at. Otherwise no write. "off" (the default): nothing, no gh call.
#   access-apply.sh --sweep   Lock every unlocked issue and pull request of <repo> (the one-time
#                             backfill on adoption), whatever access.lockConversations says.
#                             Exit 1 when any lock failed.
#   access-apply.sh status    One line for devloop-doctor: the limit, its expires_at and lock
#                             coverage (locked/total). Read-only.
#   access-apply.sh lock <n> [<owner/repo>]
#                             Lock one PR the loop just opened (orchestrate, pre-pr and ship-card
#                             call it after `gh pr create`), in the repo given, else the
#                             origin remote's -- where the PR lives, never kanban.repo. A no-op
#                             unless access.lockConversations.
#
# <repo> (apply, --sweep, status) is KANBAN_ISSUES_REPO, else kanban.repo, else the origin remote's
# owner/repo. Every slug must be owner/name of [A-Za-z0-9_.-] with no `.`/`..` segment, or gh's
# literal {owner}/{repo} (lib/access.sh devloop_access_repo_ok); anything else is refused before any
# gh call.
#
# Never blocks the loop: apply, status and lock always exit 0. An interaction limit is an owner
# action on GitHub (administration permission); a token without it gets ONE warning line and exit 0
# -- this script never suggests adding a collaborator or a bot to obtain a permission. Interaction
# limits do not exist for private repositories (GitHub answers 405); that is reported, not warned.
#
# bash 3.2 (macOS stock), no process substitution. Selftest: tests/check-access-apply.sh.
set -u

_aa_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_aa_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_aa_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_aa_dir/../lib/access.sh"

say() { echo "access: $*"; }
warn() { echo "access: WARNING: $*" >&2; }

_aa_repo() {
    local v root
    v="${KANBAN_ISSUES_REPO:-}"
    [ -n "$v" ] || v=$(devloop_config kanban.repo 2>/dev/null) || v=""
    if [ -z "$v" ]; then
        root=$(_devloop_repo_root 2>/dev/null) || return 1
        v=$(devloop_origin_slug "$root" 2>/dev/null) || return 1
    fi
    [ -n "$v" ] || return 1
    # spliced into a REST path: only an owner/name slug (lib/access.sh devloop_access_repo_ok)
    if ! devloop_access_repo_ok "$v"; then
        echo "access: WARNING: '$v' is not an owner/name repo slug (kanban.repo / origin) -- nothing done" >&2
        return 1
    fi
    printf '%s\n' "$v"
}

# _aa_due <expires_at> <renew-days> -- prints "renew" when expires_at is within renew-days of now
# (or already past), "keep" otherwise, "unparsed" when it is not an ISO-8601 timestamp
_aa_due() {
    perl -e '
use Time::Local;
my ($e, $d) = @ARGV;
if ($e !~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d+)?(Z|([+-])(\d\d):?(\d\d))$/) { print "unparsed"; exit 0 }
my $t = timegm($6, $5, $4, $3, $2 - 1, $1);
if ($7 ne "Z") { my $o = ($9 * 3600 + $10 * 60); $t -= ($8 eq "+") ? $o : -$o }
print(($t - time) <= $d * 86400 ? "renew" : "keep");' "$1" "$2" 2>/dev/null || echo unparsed
}

# _aa_get -- sets AA_RC (0 ok, 2 not available for a private repo, 1 unreadable), AA_LIMIT,
# AA_EXPIRES and AA_ERR from GET repos/<repo>/interaction-limits
_aa_get() {
    local out errf
    AA_RC=0; AA_LIMIT=""; AA_EXPIRES=""; AA_ERR=""
    errf=$(mktemp "${TMPDIR:-/tmp}/access-apply.XXXXXX") || { AA_RC=1; AA_ERR="no temp file"; return; }
    if ! out=$(devloop_bounded 30 gh api "repos/$1/interaction-limits" 2>"$errf" </dev/null); then
        # stdout may hold gh's JSON error body; its own `gh: ...` line on stderr reads better: last
        AA_ERR="$out
$(cat "$errf" 2>/dev/null)"
        rm -f "$errf"
        case "$AA_ERR" in
            *"not available for private repositories"*) AA_RC=2 ;;
            *) AA_RC=1; AA_ERR=$(printf '%s\n' "$AA_ERR" | grep -v '^[[:space:]]*$' | tail -1) ;;
        esac
        return
    fi
    rm -f "$errf"
    # no limit set: an empty body or {}
    AA_LIMIT=$(_devloop_getpath "$out" limit 2>/dev/null) || AA_LIMIT=""
    AA_EXPIRES=$(_devloop_getpath "$out" expires_at 2>/dev/null) || AA_EXPIRES=""
}

cmd_apply() {
    local limit renew repo why="" due out new_exp
    limit=$(devloop_config access.interactionLimit off)
    case "$limit" in
        off|"") say "interaction limit off (access.interactionLimit)"; return 0 ;;
        existing_users|contributors_only|collaborators_only) ;;
        *) warn "access.interactionLimit '$limit' is not off|existing_users|contributors_only|collaborators_only -- nothing applied"; return 0 ;;
    esac
    renew=$(devloop_config access.interactionLimitRenewDays 30)
    case "$renew" in ''|*[!0-9]*) renew=30 ;; esac
    command -v gh >/dev/null 2>&1 || { warn "gh not found -- the interaction limit was not checked"; return 0; }
    repo=$(_aa_repo) || { warn "cannot resolve the repo (set kanban.repo or an origin remote) -- the interaction limit was not checked"; return 0; }

    _aa_get "$repo"
    case "$AA_RC" in
        2) say "interaction limits are not available for private repositories ($repo) -- nothing to apply"; return 0 ;;
        1) warn "cannot read the interaction limit of $repo (an owner action: the token needs administration permission): $AA_ERR"; return 0 ;;
    esac
    if [ -z "$AA_LIMIT" ]; then
        why="no limit set"
    elif [ "$AA_LIMIT" != "$limit" ]; then
        why="the limit is $AA_LIMIT"
    else
        due=$(_aa_due "$AA_EXPIRES" "$renew")
        case "$due" in
            keep) say "$repo: $limit until $AA_EXPIRES (more than $renew days left) -- nothing to do"; return 0 ;;
            renew) why="it expires $AA_EXPIRES, within $renew days" ;;
            *) why="its expiry '$AA_EXPIRES' is unreadable" ;;
        esac
    fi
    if ! out=$(devloop_bounded 30 gh api -X PUT "repos/$repo/interaction-limits" -f "limit=$limit" -f expiry=six_months 2>&1 </dev/null); then
        warn "could not set the interaction limit of $repo to $limit (an owner action: the token needs administration permission): $(printf '%s' "$out" | tail -1)"
        return 0
    fi
    new_exp=$(_devloop_getpath "$out" expires_at 2>/dev/null) || new_exp=""
    say "$repo: set $limit for six months ($why); expires ${new_exp:-unknown}"
    [ -x "$_aa_dir/loop-telemetry.sh" ] \
        && "$_aa_dir/loop-telemetry.sh" emit access_limit "repo=$repo" "limit=$limit" "expires_at=${new_exp:-unknown}" "reason=$why" >/dev/null 2>&1
    return 0
}

# _aa_locks <repo> -- one "true"/"false" per issue and pull request (the issues endpoint lists both)
#   ONE `gh api` per page (`per_page=100&page=N`), never `--paginate` (gh follows the Link header, a
#   numeric-ID URL the cloud-session proxy refuses). The whole read is boxed at one deadline (AA_LOCKS_TIMEOUT
#   seconds, default 120) and at AA_LOCKS_MAXPAGES pages (default 100 = 10000 items). Each page prints its raw
#   item count, then one line per item; a page whose line count differs, a failing page, the deadline or the page
#   cap FAILS the whole read (rc != 0, nothing printed): the sweep never decides on a partial list.
_aa_locks() {
    local t start now left page_n=1 maxp page first nlines acc="" rc
    case "${AA_LOCKS_TIMEOUT:-}" in ''|*[!0-9]*|0*|??????*) t=120 ;; *) t="$AA_LOCKS_TIMEOUT" ;; esac
    case "${AA_LOCKS_MAXPAGES:-}" in ''|*[!0-9]*|0*) maxp=100 ;; *) maxp="$AA_LOCKS_MAXPAGES" ;; esac
    start=$(date +%s)
    while :; do
        now=$(date +%s)
        left=$((t - (now - start)))
        [ "$left" -ge 1 ] || { echo "access: the issue list timed out after ${t}s" >&2; return 124; }
        rc=0
        page=$(devloop_bounded "$left" gh api "repos/$1/issues?state=all&per_page=100&page=${page_n}" \
            --jq '(length | tostring), (.[] | "\(.number) \(.locked)")' </dev/null) || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        first="${page%%$'\n'*}"
        case "$first" in ''|*[!0-9]*) echo "access: unexpected issues page header from gh api" >&2; return 1 ;; esac
        if [ "$first" -eq 0 ]; then
            nlines=0
        else
            nlines=$(printf '%s\n' "$page" | sed 1d | grep -c '' || true)
        fi
        [ "$nlines" = "$first" ] || { echo "access: incomplete issues page ${page_n} (${nlines} rows for ${first} items) -- refusing a partial list" >&2; return 1; }
        [ "$first" -eq 0 ] || acc="${acc}$(printf '%s\n' "$page" | sed 1d)
"
        [ "$first" -lt 100 ] && break
        [ "$page_n" -lt "$maxp" ] || { echo "access: stopped after ${page_n} issue page(s) with the list unfinished -- refusing a truncated list" >&2; return 1; }
        page_n=$((page_n + 1))
    done
    printf '%s' "$acc"
}

cmd_sweep() {
    local repo list n num st locked=0 failed=0
    command -v gh >/dev/null 2>&1 || { warn "gh not found"; return 1; }
    repo=$(_aa_repo) || { warn "cannot resolve the repo (set kanban.repo or an origin remote)"; return 1; }
    list=$(_aa_locks "$repo" 2>/dev/null) || { warn "cannot list the issues and pull requests of $repo"; return 1; }
    n=0
    while read -r num st; do
        [ -n "$num" ] || continue
        n=$((n + 1))
        [ "$st" = "false" ] || continue
        if devloop_access_lock_now "$repo" "$num"; then
            locked=$((locked + 1))
        else
            failed=$((failed + 1))
            warn "could not lock $repo#$num: $MAXINE_AGENTS_ACCESS_ERR"
        fi
    done <<EOF
$list
EOF
    say "$repo: swept $n conversation(s): locked $locked, failed $failed, $((n - locked - failed)) already locked"
    [ "$failed" -eq 0 ]
}

# cmd_lock <n> [<owner/repo>] -- lock one PR the loop just opened (the PR commands, after
# `gh pr create -R <origin-slug>`): a no-op unless access.lockConversations is true; never fails the
# caller. The repo is the one given, else the origin remote's -- where the PR lives -- never
# kanban.repo, which may be a different tracker repo (merge-queue.sh does the same)
cmd_lock() {
    local repo root
    [ "$(devloop_config access.lockConversations false 2>/dev/null)" = "true" ] || return 0
    case "${1:-}" in ""|*[!0-9]*) warn "lock: '${1:-}' is not an issue or PR number"; return 0 ;; esac
    repo="${2:-}"
    if [ -z "$repo" ]; then
        root=$(_devloop_repo_root 2>/dev/null) && repo=$(devloop_origin_slug "$root" 2>/dev/null) || repo=""
    fi
    [ -n "$repo" ] || { warn "lock: cannot resolve the origin repo -- #$1 not locked"; return 0; }
    devloop_access_lock "$repo" "$1"
    return 0
}

cmd_status() {
    local repo list total=0 locked=0 num st lim="off" exp="-"
    repo=$(_aa_repo) || { say "repo unresolved"; return 0; }
    command -v gh >/dev/null 2>&1 || { say "$repo: gh not found"; return 0; }
    _aa_get "$repo"
    case "$AA_RC" in
        0) lim="${AA_LIMIT:-none}"; exp="${AA_EXPIRES:--}" ;;
        2) lim="n/a (private repository)" ;;
        *) lim="unreadable"; exp="-" ;;
    esac
    if list=$(_aa_locks "$repo" 2>/dev/null); then
        while read -r num st; do
            [ -n "$num" ] || continue
            total=$((total + 1))
            [ "$st" = "true" ] && locked=$((locked + 1))
        done <<EOF
$list
EOF
        say "$repo: interaction limit $lim, expires $exp; conversations locked $locked/$total"
    else
        say "$repo: interaction limit $lim, expires $exp; conversations locked ?/? (list failed)"
    fi
    return 0
}

case "${1:-apply}" in
    apply) cmd_apply; exit 0 ;;
    --sweep|sweep) cmd_sweep; exit $? ;;
    status) cmd_status; exit 0 ;;
    lock) cmd_lock "${2:-}" "${3:-}"; exit 0 ;;
    -h|--help) sed -n '2,37p' "$0"; exit 0 ;;
    *) echo "usage: access-apply.sh [apply] | --sweep | status | lock <n> [<owner/repo>]" >&2; exit 64 ;;
esac
