#!/bin/bash
# scripts/kanban-groom.sh -- the deterministic half of backlog grooming. READ-ONLY: it only REPORTS; every mutation (close a dupe, upgrade a spec, re-triage a stale card) is /maxine-agents:groom's judgment call via kanban.sh/gh.
# Four probes over the OPEN backlog (issues and files backends; all but `moved` read refs too); `all` runs them in sequence:
#   dupes      pairwise normalized-title comparison (lib/normalize-title.sh, promote-card's normalizer): DUPE? <id-a> <id-b> <normalized title>
#   stale      cards untouched for >= team.cardStaleDays (default 30) days: STALE <id> <age-days>d (issues mode: the
#              Issue's updatedAt; files mode: the card file's last commit date; activity-based, not filed-date-based)
#   spec-gaps  backlog cards that are not spec-driven yet: GAP <id> no-acceptance (neither "## Acceptance criteria"
#              nor "## Acceptance test"); GAP <id> dead-anchor:<p> (a "Plan anchor: <p>" line, label at line start
#              only, whose path no longer exists; globbing is disabled, trailing punctuation, a #fragment and CR are
#              trimmed, control bytes stripped); GAP <id> bad-anchor:<p> (an absolute or ".."-segment anchor, never
#              tested for existence); GAP <id> no-anchor-path (no path-shaped token)
#   moved      open tickets that a closed card's criteria name in `moved to #N`: MOVED <id> <age>d from <card> start=<..> [FORGOTTEN], see run_moved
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
        *) echo "usage: kanban-groom.sh {dupes|stale|spec-gaps|moved|all} [--days N] [--source=files|issues|refs]" >&2; exit 0 ;;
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

backlog=""
[ "$cmd" = moved ] || backlog=$(_kg_backlog)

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

# _kg_moved_rows <closed|open> [<ids and numbers that are named>] -- the tickets run_moved reads, tab-separated:
#   closed: <number> <id> <body, a line break as \n; empty when it names no ticket>
#   open:   <number> <id> <epoch it was filed> <ids it depends on> <gate>
# Issues: one bounded list read per state, the newest $_kg_window tickets. Files: every card, no number; the filing date
# is the card file's first commit and is looked up only for a card that is named.
_kg_window=500
_kg_moved_rows() {
    local state="$1" named="${2:-}" d f id ep
    if [ "$source_mode" = issues ]; then
        local repo_slug label="" jq='[.labels[].name] as $l | def of($k): [$l[] | select(startswith($k)) | ltrimstr($k)]; [.number, (of("id:")[0] // "")] + '
        # the list helper hands its filter a card without dates; the raw Issue has them
        local _ISSUES_REST_PROJ=.
        repo_slug=$(_kanban_issues_repo) || return 1
        if [ "$state" = closed ]; then
            label="state:done"
            jq="$jq"'[(.body // "" | if test("moved\\s+to\\s+#"; "i") then . else "" end)] | @tsv'
        else
            jq="$jq"'[(.created_at | fromdate? // 0), (of("depends:") | join(" ")), (of("gate:")[0] // "")] | @tsv'
        fi
        _issues_rest_list "$repo_slug" "$state" "$label" "$_kg_window" "$jq"
        return
    fi
    if [ "$state" = closed ]; then
        for f in "$root"/kanban/done/*.md; do
            [ -e "$f" ] && grep -qi 'moved' "$f" || continue
            printf '\t%s\t' "$(_kanban_card_id "$f")"
            tr '\t\r' '  ' < "$f" | awk '{ printf "%s\\n", $0 } END { print "" }'
        done
        return 0
    fi
    for d in backlog staged in-progress review; do
        for f in "$root/kanban/$d"/*.md; do
            [ -e "$f" ] || continue
            id=$(_kanban_card_id "$f"); ep=""
            if printf '%s\n' "$named" | grep -qixF -e "$id"; then
                ep=$(git -C "$root" log --follow --diff-filter=A --format=%ct -- "${f#"$root"/}" 2>/dev/null | tail -1)
            fi
            printf '\t%s\t%s\t%s\t%s\n' "$id" "${ep:-$now_epoch}" "$(card_deps "$f" | tr '\n' ' ')" "$(card_field "$f" gate)"
        done
    done
}

# run_moved -- MOVED <id> <age>d from <closed card>[,<..>] start=<dependency:<id>|date:<day>|check:<script>|none>[ FORGOTTEN]
#   One line per open ticket named by `moved to #N` or `moved to #N, #M and #O` (N: the Issue number or the card id) in
#   the acceptance criteria of a closed card (issues mode: closed with the label state:done). The criteria are the text
#   under a level 2 to 4 heading that begins with Acceptance criteria or Acceptance test, as in spec-gaps, or is
#   Acceptance, alone or with a suffix in parentheses, up to the next heading or ---, fenced code left out. The age
#   counts from the day the ticket was filed, which no comment or label moves. What starts it is only what the loop
#   itself acts on: an open depends_on card, a gate of not-before with a day still to come, or a check: gate (a script
#   that counts). FORGOTTEN: older than 14 days, none of those, and no claim; claims that cannot be read flag nothing.
#   When a list read stops at its window, a MOVED-CUT line says so.
run_moved() {
    local closed open="" named="" cut id age src start flag unread=""
    if [ "$source_mode" = refs ]; then
        echo "kanban-groom: moved: not read, the probe knows the issues and files backends only" >&2
        return 0
    fi
    closed=$(_kg_moved_rows closed) || { echo "kanban-groom: moved: the closed cards could not be read" >&2; return 0; }
    # every line of a card is lower-cased, so an id is compared without regard to case from here on
    named=$(printf '%s\n' "$closed" | LC_ALL=C awk -F'\t' '{
        n = split($3, line, /\\n/); inside = fence = 0; text = ""
        for (i = 1; i <= n; i++) {
            l = tolower(line[i]); gsub(/\\[rt]/, " ", l)
            if (l ~ /^ *(```|~~~)/) { fence = !fence; continue }
            if (fence) continue
            if (l ~ /^#+ / || l ~ /^---+ *$/) inside = (l ~ /^###?#? +acceptance( criteria| test|:? *$| *\()/)
            else if (inside) text = text " " l
        }
        while (match(text, /[^a-z0-9]moved +to +#[a-z0-9_-]+(( *, *(and +)?| +and +)#[a-z0-9_-]+)*/)) {
            m = split(substr(text, RSTART, RLENGTH), ref, "#"); text = substr(text, RSTART + RLENGTH)
            for (i = 2; i <= m; i++) {
                sub(/[^a-z0-9_-].*/, "", ref[i]); sub(/[_-]+$/, "", ref[i])
                print ref[i] "\t" ($2 == "" ? "#" $1 : $2)
            }
        }
    }')
    if [ -n "$named" ]; then
        open=$(_kg_moved_rows open "$(printf '%s\n' "$named" | cut -f1)") \
            || { echo "kanban-groom: moved: the open tickets could not be read" >&2; return 0; }
    fi
    # one read of all the claims, whichever way they were made: the refs are the same. A failed read leaves an empty
    # table too, so an empty one is read once more; without an origin nobody else can hold a claim.
    [ -z "$named" ] || _kanban_ref_table_load
    if [ -n "$named" ] && [ -z "$_KANBAN_REF_TABLE" ] && git remote get-url origin >/dev/null 2>&1; then
        _KANBAN_REF_TABLE=$(_kanban_git_tb ls-remote origin 'refs/maxine-agents/claim/*') || unread=1
        [ -z "$unread" ] || echo "kanban-groom: moved: the claims could not be read" >&2
    fi
    { printf '%s\n' "$named" | sed 's/^/N\t/'; printf '%s\n' "$open" | sed 's/^/O\t/'; } | LC_ALL=C awk -F'\t' -v now="$now_epoch" -v today="$(date -u +%F)" '
        function clean(s) { gsub(/[^A-Za-z0-9_.:,\/#-]/, "", s); return s }
        function source(k) { return (k in from) ? from[k] : "" }
        $1 == "N" && $2 != "" { if (index("," from[$2] ",", "," $3 ",") == 0) from[$2] = from[$2] (from[$2] == "" ? "" : ",") $3 }
        $1 == "O" && NF > 3 { row[++n] = $0; if ($3 != "") isopen[tolower($3)] = 1 }
        END {
            for (i = 1; i <= n; i++) {
                split(row[i], f, "\t")
                src = source(f[2]); if (src == "" && f[3] != "") src = source(tolower(f[3]))
                if (src == "") continue
                start = "none"
                m = split(f[5], dep, " ")
                for (j = m; j >= 1; j--) if (tolower(dep[j]) in isopen) start = "dependency:" dep[j]
                if (start == "none" && f[6] ~ /^not-before:/ && match(f[6], /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/) \
                    && substr(f[6], RSTART, 10) >= today) start = "date:" substr(f[6], RSTART, 10)
                if (start == "none" && f[6] ~ /^check:./) start = f[6]
                print clean(f[3] == "" ? "#" f[2] : f[3]) "\t" int((now - f[4]) / 86400) "\t" clean(src) "\t" clean(start)
            }
        }' | while IFS=$'\t' read -r id age src start; do
            flag=""
            [ "$start" = none ] && [ "$age" -gt 14 ] && [ -z "$unread" ] && ! CLAIM_GH_REPO="" _kanban_claimed "$id" && flag=" FORGOTTEN"
            printf 'MOVED %s %sd from %s start=%s%s\n' "$id" "$age" "$src" "$start" "$flag"
        done
    if [ "$source_mode" = issues ]; then
        cut=$(printf '%s\n' "$closed" | grep -c .); [ "$cut" -ge "$_kg_window" ] || cut=$(printf '%s\n' "$open" | grep -c .)
        [ "$cut" -lt "$_kg_window" ] \
            || echo "MOVED-CUT only the newest $_kg_window closed cards and the newest $_kg_window open tickets were read"
    fi
    return 0
}

case "$cmd" in
    dupes)     run_dupes ;;
    stale)     run_stale ;;
    spec-gaps) run_spec_gaps ;;
    moved)     run_moved ;;
    all)       run_dupes
               run_stale
               run_spec_gaps
               run_moved ;;
    *)         echo "usage: kanban-groom.sh {dupes|stale|spec-gaps|moved|all} [--days N] [--source=files|issues|refs]" >&2 ;;
esac
exit 0
