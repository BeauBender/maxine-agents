#!/bin/bash
# scripts/stack-pr.sh -- where a card's PR goes, and linking it into a GitHub stack (docs/plans/stacked-prs.md D1-D3).
#   stack-pr.sh available       `stacking on` (rc 0) or `stacking off <reason>` (rc 1). Off when prs.stacking is `off`, there
#                               is no `gh` or origin slug, origin is not github.com (GHES is unsupported), or `GET
#                               repos/{o}/{r}/stacks` does not answer 200. Never builds an unlinked chain: off means a single PR.
#   stack-pr.sh plan <card-id>  where the card's branch is cut from and its PR targets (output lines: see the plan arm below)
#   stack-pr.sh link <child-pr> <parent-pr>   add <child-pr> to the stack holding <parent-pr>, or create one with both
# Every gh call is bounded (STACK_PR_TIMEOUT seconds, default 30) with stdin closed. PR lookups are REST reads of
# repos/{o}/{r}/pulls (lib/gh-pr-rest.sh): one open-PR list per lookup, matched on the title prefix here (no `gh pr list
# --json`: GraphQL; no search index: it refuses cloud sessions and lags a fresh PR). A failed, truncated or capped read is
# a failed lookup. bash 3.2; no eval.
set -u

_sp_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_sp_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_sp_dir/../lib/bounded.sh"
# shellcheck source=/dev/null
. "$_sp_dir/../lib/doc-only.sh"   # devloop_default_base_ref
# shellcheck source=/dev/null
. "$_sp_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_sp_dir/../lib/gh-pr-rest.sh"   # the PR reads ride REST (GraphQL is refused in cloud sessions)

die() { echo "stack-pr: $*" >&2; exit 2; }

_sp_timeout() {
    case "${STACK_PR_TIMEOUT:-}" in
        ''|*[!0-9]*|0*|??????*) echo 30 ;;
        *) echo "$STACK_PR_TIMEOUT" ;;
    esac
}
_sp_gh() { devloop_bounded "$(_sp_timeout)" gh "$@" </dev/null; }

_sp_default_branch() {
    local r
    r=$(devloop_default_base_ref) || r=""
    case "$r" in
        refs/remotes/origin/?*) printf '%s\n' "${r#refs/remotes/origin/}" ;;
        *) printf 'main\n' ;;
    esac
}

# _sp_available -- prints the reason it is off and returns 1, or returns 0. Reads SP_SLUG
# (resolved once below, in the main shell: this runs inside $(...), so it cannot set it)
_sp_available() {
    local mode slug="$SP_SLUG"
    mode=$(devloop_config prs.stacking auto 2>/dev/null) || mode=auto
    case "$mode" in
        off) echo "prs.stacking is off"; return 1 ;;
        auto|always) ;;
        *) echo "prs.stacking is '$mode' (want auto, always or off)"; return 1 ;;
    esac
    command -v gh >/dev/null 2>&1 || { echo "no gh on PATH"; return 1; }
    [ -n "$slug" ] || { echo "no origin slug"; return 1; }
    # a three-segment slug is a host other than github.com (GHES): treated as unsupported (plan E4)
    case "$slug" in */*/*) echo "origin is not on github.com ($slug)"; return 1 ;; esac
    _sp_gh api "repos/$slug/stacks?per_page=1" >/dev/null 2>&1 \
        || { echo "GET repos/$slug/stacks did not answer 200 (stacked PRs not enabled, no access, or no network)"; return 1; }
    return 0
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
SP_SLUG=$(devloop_origin_slug 2>/dev/null) || SP_SLUG=""

case "$cmd" in
available)
    if why=$(_sp_available); then echo "stacking on"; exit 0; fi
    echo "stacking off $why"; exit 1
    ;;

# plan <card-id> prints where the card's branch is cut from and its PR targets:
#   base <branch>            cut from origin/<branch> and open the PR against it
#   parent <id> <pr-number>  present when <branch> is a stacked parent's
#   waits <id> ...           do not start: these must merge first (rc 3)
#   has-pr <number>          the card already has an open PR by the loop's own gh identity: open no second one (rc 4);
#                            a `base` line then names that PR's base, for a review of it
#   notice <text>            why it fell back to the default branch, or an advisory (an open PR titled for the card by
#                            someone else); may come before any other line, under any exit code
# The stack predecessor comes from `swarm-scheduler.sh stacks` (prs.stacking). The parent's branch is the head of its open
# PR: the one titled "<parent-id>: ..." on origin itself (a fork's PR is never a parent) and authored by the loop's own gh
# identity (`gh api user`), so a branch someone else pushed cannot pose as the parent; an open PR means the branch is
# pushed. A predecessor with no such PR, or a `waits` line for the card, means the card waits. Two such PRs for the
# parent refuse (rc 2). The card's own depends_on is re-checked against the open cards (`swarm-scheduler.sh cards`): any
# dep still open, other than the stack parent, means it waits. A dep that is no open card is taken as done; readiness
# checked it when the card was claimed (claim-card.sh).
plan)
    [ $# -eq 1 ] || die "usage: plan <card-id>"
    id="$1"
    case "$id" in ''|*[!A-Za-z0-9_-]*) die "card id '$id' is not [A-Za-z0-9_-]" ;; esac
    def=$(_sp_default_branch)
    if ! why=$(_sp_available); then
        printf 'base %s\nnotice stacking off: %s\n' "$def" "$why"; exit 0
    fi
    me=$(_sp_gh api user --jq .login 2>/dev/null) || me=""
    # a user login, or a GitHub App's `name[bot]`
    case "${me%\[bot\]}" in ''|*[!A-Za-z0-9-]*) printf 'base %s\nnotice could not read the gh identity (gh api user): no stacking\n' "$def"; exit 0 ;; esac
    # the card's own open PR: never open a second one. One read of the open PRs titled "<id>:", classified
    # here: own = on origin itself (not a fork's) and by the gh identity; foreign = by anyone else
    rows=$(MAXINE_AGENTS_PR_TIMEOUT=$(_sp_timeout) devloop_pr_rest_list "$SP_SLUG" open "" "" "$(devloop_pr_rest_all_limit)" \
        "select(.title | startswith(\"$id:\")) | \"\\(.number) \\(.baseRefName) \\(.isCrossRepository) \\(.author.login)\"" 2>/dev/null) \
        || { printf 'base %s\nnotice could not list the open PRs for %s: no stacking\n' "$def" "$id"; exit 0; }
    own=""; foreign=""
    while read -r rn rb rc rl; do
        [ -n "${rn:-}" ] || continue
        if [ "$rl" = "$me" ]; then
            [ -n "$own" ] || [ "$rc" != false ] || own="$rn $rb"
        else
            [ -n "$foreign" ] || foreign="$rn"
        fi
    done <<EOF
$rows
EOF
    case "$foreign" in ''|*[!0-9]*) foreign="" ;; esac
    # a PR titled for the card by someone else does not take the card's slot (that would let anyone
    # stall it), but it is named so the loop does not open a second one unseen
    [ -z "$foreign" ] || printf 'notice an open PR #%s titled "%s: ..." is not by %s: check it is not this card before opening another\n' "$foreign" "$id" "$me"
    if [ -n "$own" ]; then
        onum="${own%% *}"; obase="${own#* }"
        case "$onum" in ''|*[!0-9]*) die "unexpected PR number '$onum' for $id" ;; esac
        git check-ref-format --branch "$obase" >/dev/null 2>&1 || die "$id's PR base '$obase' is not a valid branch name"
        # its base is what a review of it measures against (a stacked parent's branch, or the default)
        printf 'has-pr %s\nbase %s\n' "$onum" "$obase"; exit 4
    fi
    # the read's own stderr is kept: exit 3 is a failed backlog read, not a cycle, and its
    # reason goes into the notice. Flattened to one line, since the caller reads notice lines
    sp_err=$(mktemp "${TMPDIR:-/tmp}/stack-pr-stacks.XXXXXX" 2>/dev/null) || sp_err=/dev/null
    stacks=$("$_sp_dir/swarm-scheduler.sh" stacks 2>"$sp_err"); sp_rc=$?
    # every non-printable byte (CR, ESC, ...) becomes a space, whitespace is squeezed, and the reason is
    # capped at 300 characters: it is another process's stderr and goes into a notice line
    sp_reason=$(LC_ALL=C tr -c '[:print:]' ' ' < "$sp_err" 2>/dev/null | sed 's/  */ /g; s/^ //; s/ $//')
    if [ "${#sp_reason}" -gt 300 ]; then sp_reason="$(printf '%s' "$sp_reason" | cut -c1-300)..."; fi
    [ "$sp_err" = /dev/null ] || rm -f "$sp_err"
    if [ "$sp_rc" -eq 3 ]; then
        printf 'base %s\nnotice the backlog read for the stack plan failed (swarm-scheduler stacks: %s): no stacking\n' "$def" "${sp_reason:-no reason given}"; exit 0
    fi
    [ "$sp_rc" -eq 0 ] || { printf 'base %s\nnotice the stack plan failed (a depends_on cycle?): no stacking\n' "$def"; exit 0; }
    # a waits line for this card: it does not start
    w=$(printf '%s\n' "$stacks" | awk -v id="$id" '$1 == "waits" && $2 == id { $1 = ""; $2 = ""; sub(/^ +/, ""); print; exit }')
    if [ -n "$w" ]; then printf 'waits %s\n' "$w"; exit 3; fi
    # the stack predecessor
    parent=$(printf '%s\n' "$stacks" | awk -v id="$id" '$1 == "stack" { for (i = 3; i <= NF; i++) if ($i == id) { print $(i - 1); exit } }')
    # the card's own deps, re-checked (the plan only counts some edges -- same epic under auto):
    # any dep that is still an open card, other than the stack parent, must merge first
    cards=$("$_sp_dir/swarm-scheduler.sh" cards 2>/dev/null) || cards=""
    # the card itself is open, so an empty listing means it could not be read: do not stack blind
    printf '%s\n' "$cards" | awk -v id="$id" '$1 == id { f = 1 } END { exit !f }' \
        || { printf 'base %s\nnotice could not read the open cards (or %s is not one): no stacking\n' "$def" "$id"; exit 0; }
    ow=$(printf '%s\n' "$cards" | awk -v id="$id" -v par="$parent" '
        { open[$1] = 1; if ($1 == id) { for (i = 3; i <= NF; i++) d[++nd] = $i } }
        END { w = ""; for (j = 1; j <= nd; j++) if ((d[j] in open) && d[j] != par && d[j] != id) w = w " " d[j]; sub(/^ /, "", w); print w }')
    if [ -n "$ow" ]; then printf 'waits %s\n' "$ow"; exit 3; fi
    if [ -z "$parent" ]; then printf 'base %s\n' "$def"; exit 0; fi
    case "$parent" in *[!A-Za-z0-9_-]*) die "parent id '$parent' is not [A-Za-z0-9_-]" ;; esac
    prs=$(MAXINE_AGENTS_PR_TIMEOUT=$(_sp_timeout) devloop_pr_rest_list "$SP_SLUG" open "" "" "$(devloop_pr_rest_all_limit)" \
        "select(.isCrossRepository | not) | select(.author.login == \"$me\") | select(.title | startswith(\"$parent:\")) | \"\\(.number) \\(.headRefName)\"" 2>/dev/null) \
        || { printf 'base %s\nnotice could not list the open PRs for parent %s: no stacking\n' "$def" "$parent"; exit 0; }
    n=$(printf '%s\n' "$prs" | grep -c .)
    if [ "$n" -eq 0 ]; then printf 'waits %s\n' "$parent"; exit 3; fi
    [ "$n" -eq 1 ] || die "parent $parent has $n open PRs titled '$parent: ...' by $me; cannot tell which branch to stack on"
    pnum="${prs%% *}"; pbranch="${prs#* }"
    case "$pnum" in ''|*[!0-9]*) die "unexpected PR number '$pnum' for parent $parent" ;; esac
    case "$pbranch" in ''|-*|*[!A-Za-z0-9_./-]*|*..*) die "parent $parent's branch name '$pbranch' is not a plain ref" ;; esac
    git check-ref-format --branch "$pbranch" >/dev/null 2>&1 || die "parent $parent's branch name '$pbranch' is not a valid branch name"
    printf 'base %s\nparent %s %s\n' "$pbranch" "$parent" "$pnum"
    exit 0
    ;;

# link <child-pr> <parent-pr> adds <child-pr> to the stack that holds <parent-pr> (`POST .../stacks/{n}/add`), or creates
# one with both (`POST .../stacks`). A no-op with a `notice` when stacking is off.
link)
    [ $# -eq 2 ] || die "usage: link <child-pr> <parent-pr>"
    child="$1"; par="$2"
    case "$child" in ''|*[!0-9]*) die "the child PR number '$child' is not numeric" ;; esac
    case "$par" in ''|*[!0-9]*) die "the parent PR number '$par' is not numeric" ;; esac
    [ "$child" != "$par" ] || die "a PR cannot stack on itself"
    if ! why=$(_sp_available); then printf 'notice stacking off: %s (nothing linked)\n' "$why"; exit 0; fi
    sn=$(_sp_gh api "repos/$SP_SLUG/stacks?pull_request=$par" --jq '.[0].number // empty' 2>/dev/null) \
        || die "could not read the stack of PR #$par"
    if [ -n "$sn" ]; then
        case "$sn" in *[!0-9]*) die "unexpected stack number '$sn'" ;; esac
        _sp_gh api -X POST "repos/$SP_SLUG/stacks/$sn/add" -F "pull_requests[]=$child" >/dev/null \
            || die "could not add PR #$child to stack $sn"
        printf 'linked #%s onto stack %s (after #%s)\n' "$child" "$sn" "$par"
    else
        out=$(_sp_gh api -X POST "repos/$SP_SLUG/stacks" -F "pull_requests[]=$par" -F "pull_requests[]=$child" --jq '.number' 2>/dev/null) \
            || die "could not create a stack of #$par and #$child"
        printf 'linked #%s and #%s as stack %s\n' "$par" "$child" "$out"
    fi
    exit 0
    ;;

*) die "unknown subcommand '${cmd:-}' (want available|plan|link)" ;;
esac
