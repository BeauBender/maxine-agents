#!/bin/bash
# scripts/kanban-groom.sh -- the deterministic half of backlog grooming. READ-ONLY: it only REPORTS; every mutation (close a dupe, upgrade a spec, re-triage a stale card) is /maxine-agents:groom's judgment call via kanban.sh/gh.
# Three probes over the OPEN backlog (both backends); `all` runs them in sequence:
#   dupes      pairwise normalized-title comparison (lib/normalize-title.sh, the SAME normalizer promote-card's dedup
#              guard uses): DUPE? <id-a> <id-b> <normalized title>
#   stale      cards untouched for >= team.cardStaleDays (default 30) days: STALE <id> <age-days>d (issues mode: the
#              Issue's updatedAt; files mode: the card file's last commit date; activity-based, not filed-date-based)
#   spec-gaps  backlog cards that are not spec-driven yet: GAP <id> no-acceptance (neither "## Acceptance criteria"
#              nor "## Acceptance test"); GAP <id> dead-anchor:<p> (a "Plan anchor: <p>" line, label at line start
#              only, whose path no longer exists; globbing is disabled, trailing punctuation, a #fragment and CR are
#              trimmed, control bytes stripped); GAP <id> bad-anchor:<p> (an absolute or ".."-segment anchor, never
#              tested for existence); GAP <id> no-anchor-path (no path-shaped token)
# Always exit 0 (a report, never a gate); empty output = clean backlog. bash-3.2-safe; gh only in issues mode.
set -u

_kg_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_kg_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_kg_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_kg_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$_kg_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_kg_dir/kanban-refs-lib.sh"
# shellcheck source=/dev/null
. "$_kg_dir/../lib/normalize-title.sh"

cmd="${1:-all}"
shift 2>/dev/null || true
stale_days=""
while [ $# -gt 0 ]; do
    case "$1" in
        --days) stale_days="$2"; shift 2 ;;
        --source=*) KANBAN_SOURCE="${1#--source=}"; export KANBAN_SOURCE; shift ;;
        *) echo "usage: kanban-groom.sh {dupes|stale|spec-gaps|all} [--days N] [--source=files|issues|refs]" >&2; exit 0 ;;
    esac
done
[ -n "$stale_days" ] || stale_days=$(devloop_config team.cardStaleDays "30")
case "$stale_days" in ''|*[!0-9]*) stale_days=30 ;; esac

root=$(_kanban_repo_root) || exit 0
source_mode=$(_kanban_effective_source "") || source_mode=files
now_epoch=$(date -u +%s)

# _kg_backlog -- one "<id>TAB<title>TAB<updated-epoch>" line per open
# backlog card, backend-appropriate.
_kg_backlog() {
    if [ "$source_mode" = refs ]; then
        refs_backlog_rows 2>/dev/null
        return 0
    fi
    if [ "$source_mode" = issues ]; then
        command -v gh >/dev/null 2>&1 || return 0
        repo_slug=$(_kanban_issues_repo) || return 0
        _issues_rest_list "$repo_slug" open "state:backlog" 500 \
            '[( [.labels[].name | select(startswith("id:")) | ltrimstr("id:")][0] // "" ), .title, .updatedAt] | @tsv' \
            | while IFS=$'\t' read -r id title updated; do
                [ -n "$id" ] || continue
                ep=$(date -u -d "$updated" +%s 2>/dev/null \
                    || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$updated" +%s 2>/dev/null || echo 0)
                printf '%s\t%s\t%s\n' "$id" "$title" "$ep"
            done
    else
        local f id title ep
        for f in "$root"/kanban/backlog/*.md; do
            [ -e "$f" ] || continue
            id=$(_kanban_card_id "$f")
            [ -n "$id" ] || continue
            title=$(card_title_file "$f" 2>/dev/null)
            [ -n "$title" ] || title="$id"
            ep=$(git -C "$root" log -1 --format=%ct -- "${f#"$root"/}" 2>/dev/null)
            case "$ep" in ''|*[!0-9]*) ep=0 ;; esac
            printf '%s\t%s\t%s\n' "$id" "$title" "$ep"
        done
    fi
}

# _kg_body <id> -- the card body, backend-appropriate.
_kg_body() {
    if [ "$source_mode" = refs ]; then
        refs_body_only "$1" 2>/dev/null
    elif [ "$source_mode" = issues ]; then
        issues_body_only "$1" 2>/dev/null
    else
        local f
        f=$(card_file "$1" 2>/dev/null) || return 1
        [ -n "$f" ] || return 1
        cat "$f" 2>/dev/null
    fi
}

backlog=$(_kg_backlog)
[ -n "$backlog" ] || exit 0

run_dupes() {
    # Normalization goes through the ONE shared lib function (never a
    # local mirror -- the whole point of lib/normalize-title.sh); awk only
    # pairs the pre-normalized lines with its own arrays.
    local id title ep norm idlow pairs
    pairs=$(while IFS=$'\t' read -r id title ep; do
        [ -n "$id" ] || continue
        norm=$(devloop_normalize_title "$title")
        # Card titles lead with their own id ("# ABC12 -- <title>"), which
        # would make every title globally unique -- strip the card's OWN
        # id token from the front so only the human title is compared.
        idlow=$(devloop_normalize_title "$id")
        # bash-3.2 trap: this
        # whole loop runs inside `pairs=$( ... )`, and bash 3.2 delimits a
        # $( ... ) by COUNTING PARENS (the grammar-aware parse_comsub only
        # arrived in 4.0). An ordinary case arm `pattern)` is an unbalanced
        # close paren, so 3.2 ends the substitution right there and the
        # arm's `;;` lands outside it: "syntax error near unexpected token
        # ;;" -- on that line, whatever the arm's body says. The POSIX
        # balanced form `(pattern)` keeps 3.2's count straight. Nothing
        # about the body ever mattered; the offset strip stays simple.
        idlen=$(( ${#idlow} + 1 ))
        strip_id=0
        case "$norm" in
            ("$idlow "*) strip_id=1 ;;
            ("$idlow")   norm="" ;;
        esac
        [ "$strip_id" -eq 1 ] && norm="${norm:$idlen}"
        [ -n "$norm" ] || continue
        printf '%s\t%s\n' "$id" "$norm"
    done <<EOF
$backlog
EOF
)
    [ -n "$pairs" ] || return 0
    printf '%s\n' "$pairs" | awk -F'\t' '
        { if ($2 in first) printf "DUPE? %s %s %s\n", first[$2], $1, $2
          else first[$2] = $1 }'
}

run_stale() {
    local id title ep age_d
    while IFS=$'\t' read -r id title ep; do
        [ -n "$id" ] || continue
        [ "$ep" -gt 0 ] || continue
        age_d=$(( (now_epoch - ep) / 86400 ))
        [ "$age_d" -ge "$stale_days" ] && printf 'STALE %s %sd\n' "$id" "$age_d"
    done <<EOF
$backlog
EOF
    return 0
}

run_spec_gaps() {
    local id title ep body anchor anchor_line anchor_rest tok kg_had_f
    while IFS=$'\t' read -r id title ep; do
        [ -n "$id" ] || continue
        body=$(_kg_body "$id") || continue
        [ -n "$body" ] || continue
        case "$body" in
            *"## Acceptance criteria"*|*"## Acceptance test"*) ;;
            *) printf 'GAP %s no-acceptance\n' "$id" ;;
        esac
        # The label counts only at line start (after optional blockquote /
        # list / emphasis markers) with its colon inside or right after the
        # emphasis; prose that merely mentions "Plan anchor" is not an anchor.
        anchor_line=$(printf '%s\n' "$body" | tr -d '\r' | grep -m1 -E \
            '^[[:space:]>*_-]*(\*\*|__)?Plan anchor(\*\*|__)?[[:space:]]*:|^[[:space:]>*_-]*(\*\*|__)?Plan anchor:' || true)
        if [ -n "$anchor_line" ]; then
            # Text after the label; drop the label's emphasis/colon/space run
            # (`**Plan anchor:** p`, `**Plan anchor**: p`, `Plan anchor: p`).
            anchor_rest=$(printf '%s\n' "$anchor_line" | sed -E 's/^[[:space:]>*_-]*(\*\*|__)?Plan anchor//; s/^[*_` :]*//')
            anchor=""
            # Issue text is untrusted: no pathname expansion of the tokens.
            case $- in *f*) kg_had_f=1 ;; *) kg_had_f=0 ;; esac
            set -f
            for tok in $anchor_rest; do
                # Control bytes out; trailing punctuation, leading ([, then
                # emphasis/backticks off the edges (a `_` inside a name survives).
                tok=$(printf '%s' "$tok" | tr -d '[:cntrl:]' | sed \
                    -e 's/[.,;:)]*$//' -e 's/^[([]*//' \
                    -e 's/^[*_`]*//' -e 's/[*_`]*$//' -e 's/[.,;:)]*$//')
                tok=${tok%%#*}
                case "$tok" in
                    */*|*.md) anchor="$tok"; break ;;
                esac
            done
            [ "$kg_had_f" = 1 ] || set +f
            if [ -z "$anchor" ]; then
                printf 'GAP %s no-anchor-path\n' "$id"
            else
                case "$anchor" in
                    /*|..|../*|*/..|*/../*) printf 'GAP %s bad-anchor:%s\n' "$id" "$anchor" ;;
                    *) [ -e "$root/$anchor" ] || printf 'GAP %s dead-anchor:%s\n' "$id" "$anchor" ;;
                esac
            fi
        fi
    done <<EOF
$backlog
EOF
    return 0
}

case "$cmd" in
    dupes)     run_dupes ;;
    stale)     run_stale ;;
    spec-gaps) run_spec_gaps ;;
    all)       run_dupes
               run_stale
               run_spec_gaps ;;
    *)         echo "usage: kanban-groom.sh {dupes|stale|spec-gaps|all} [--days N] [--source=files|issues|refs]" >&2 ;;
esac
exit 0
