#!/bin/bash
# scripts/progress-data.sh -- the one read-only aggregator behind "what is done, what is left, where did the time go".
#   progress-data.sh [--epic <slug> | --run | --days N] [--card <id>] [--no-fetch] | --drift <alarms already heard>
# Prints TSV sections, each introduced by a "## <name>" line: meta, cfd (backlog, claimed, merge_queue, done per day),
# burnup (scope and done per day, plus a forecast labelled estimate), kind (cards and tokens per kind), stages (per card
# and median/p90 per stage, and the loop's idle time as a stage) and drift (how the fix cards pile up and come back; --drift prints that one only). Reads the
# value-stream and model-spend logs merged across actors, and the Issues' created/closed dates. --no-fetch makes no gh call
# and no vsm-sync fetch: the Issue dates are then absent and meta and drift say so. --run is the members of the latest swarm
# target. Aggregation: progress-data.awk. Exit 0, or 2 on a usage error.
# PROGRESS_NOW pins the clock (tests); the log paths take the same overrides as vsm-report.sh.
set -u

_pd_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pd_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_pd_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_pd_dir/kanban-issues-lib.sh"
_pd_root="$(_devloop_repo_root)"

epic=""; days=""; card=""; run=0; do_fetch=1; drift_only=0; spoke=""
usage() { echo "usage: progress-data.sh [--epic <slug> | --run | --days N] [--card <id>] [--no-fetch] | --drift <alarms already heard>" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --epic) [ $# -ge 2 ] || usage; epic="$2"; shift 2 ;;
        --run) run=1; shift ;;
        --days) [ $# -ge 2 ] || usage; days="$2"; shift 2 ;;
        --card) [ $# -ge 2 ] || usage; card="$2"; shift 2 ;;
        --no-fetch) do_fetch=0; shift ;;
        --drift) [ $# -ge 2 ] || usage; drift_only=1; spoke="${2//\\/}"; shift 2 ;; # awk -v would read a backslash as an escape
        *) usage ;;
    esac
done
case "$epic" in *[!A-Za-z0-9._-]*) usage ;; esac
case "$card" in *[!A-Za-z0-9._-]*) usage ;; esac
case "$days" in *[!0-9]*) usage ;; esac

vsm_log="${VSM_LOG:-$_pd_root/.claude/.vsm.jsonl}"
spend_log="${MODEL_SPEND_LOG:-$_pd_root/.claude/.model-spend.jsonl}"
loop_log="${LOOP_TELEMETRY_LOG:-$_pd_root/.claude/.loop-telemetry.jsonl}"

work=$(mktemp -d "${TMPDIR:-/tmp}/progress-data.XXXXXX") || exit 0
trap 'rm -rf "${work:?}"' EXIT
tab=$(printf '\t')
now="${PROGRESS_NOW:-$(date -u +%FT%TZ)}"
kind_source=$(_kanban_effective_source 2>/dev/null) || kind_source=""

# One tab-separated line per Issue: id, created, closed, found-in, a door: label, kind:fix.
_PD_DRIFT_JQ='([.labels[]?.name]) as $l | [(([$l[] | select(test("^id:[A-Za-z0-9._-]+$"))][0] // ("id:#" + (.number | tostring))) | ltrimstr("id:")), .created_at, (.closed_at // "-"), (([$l[] | select(test("^found-in:[A-Za-z0-9._-]+$"))][0] // "found-in:-") | ltrimstr("found-in:")), (if ([$l[] | select(startswith("door:"))] | length) > 0 then "1" else "0" end), (if ([$l[] | select(. == "kind:fix")] | length) > 0 then "1" else "0" end)] | join("\t")'

_pd_why() { # the last line of a failed read's stderr, as plain text
    local w
    w=$(sed -n '$p' "$work/why" 2>/dev/null | LC_ALL=C tr -cd ' -~' | tr -d '\\' | cut -c1-160)
    printf '%s' "${w:-the tracker read failed}"
}

# _pd_drift_awk <awk args...> -- progress-data.awk over the drift rows alone.
_pd_drift_awk() {
    awk -F"$tab" -f "$_pd_dir/progress-data.awk" -v drift_only=1 -v f_drift="$work/drift.tsv" -v now="$now" -v pile_days="$pile_days" \
        -v family_max="$family_max" -v spoke="$spoke" -v drift_why="$drift_why" -v family_why="$family_why" "$@" "$work/drift.tsv"
}

# _pd_drift_read -- the fix cards into drift.tsv, one call per 100 of them, then one call for each card of another kind
# that a new fix card's found-in: chain names. drift_why says why nothing is known, family_why why the chains are not.
_pd_drift_read() {
    local repo t start left id row
    : > "$work/drift.tsv"
    drift_why=""; family_why=""
    [ "$do_fetch" -eq 1 ] || { drift_why="the tracker was not read (--no-fetch)"; return; }
    command -v gh >/dev/null 2>&1 || { drift_why="gh is not installed"; return; }
    [ "$kind_source" = "issues" ] || { drift_why="the cards are not GitHub Issues (kanban.source is ${kind_source:-not valid})"; return; }
    repo=$(_kanban_issues_repo 2>/dev/null) || { drift_why="no repository for the Issues (kanban.repo)"; return; }
    # the list helper hands its filter a card without dates; the raw Issue has them
    _ISSUES_REST_PROJ=.
    t=$(_issues_read_timeout); start=$(date +%s)
    _issues_rest_list "$repo" all kind:fix "$(_issues_rest_all_limit)" "$_PD_DRIFT_JQ" > "$work/drift.tsv" 2> "$work/why" || { drift_why=$(_pd_why); return; }
    while _pd_drift_awk -v ask=1 > "$work/ask" && [ -s "$work/ask" ]; do
        while IFS= read -r id; do
            left=$((t - ($(date +%s) - start)))
            [ "$left" -ge 1 ] || { family_why="the read took over ${t}s (ISSUES_TIMEOUT)"; return; }
            row=$(ISSUES_TIMEOUT="$left" _issues_rest_list "$repo" all "id:$id" 1 "$_PD_DRIFT_JQ" 2> "$work/why") || { family_why=$(_pd_why); return; }
            printf '%s\n' "$id" "$row" >> "$work/drift.tsv"
        done < "$work/ask"
    done
}
pile_days=$(devloop_config cadence.drift.pileDays 10)
case "$pile_days" in ''|*[!0-9]*) pile_days=10 ;; esac
family_max=$(devloop_config cadence.drift.family 5)
case "$family_max" in ''|*[!0-9]*) family_max=5 ;; esac
_pd_drift_read
if [ "$drift_only" -eq 1 ]; then _pd_drift_awk; exit 0; fi

fetch_dir=""
if [ "$do_fetch" -eq 1 ] && [ -f "$_pd_dir/vsm-sync.sh" ]; then
    /bin/bash "$_pd_dir/vsm-sync.sh" fetch --quiet >/dev/null 2>&1 || true
fi
gc=$(git -C "$_pd_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
[ -n "$gc" ] && [ -d "$gc/maxine-agents/vsm-fetch" ] && fetch_dir="$gc/maxine-agents/vsm-fetch"

_pd_merge() {
    local out="$1" localf="$2" suffix="$3" f
    : > "$out"
    [ -f "$localf" ] && cat "$localf" >> "$out" 2>/dev/null
    if [ -n "$fetch_dir" ]; then
        for f in "$fetch_dir"/*__"$suffix".jsonl; do
            [ -f "$f" ] && cat "$f" >> "$out" 2>/dev/null
        done
    fi
    sort -u -o "$out" "$out" 2>/dev/null || true
}
_pd_merge "$work/vsm.jsonl" "$vsm_log" "vsm"
_pd_merge "$work/spend.jsonl" "$spend_log" "model-spend"
# in the order it was written: the last pull_mode event before a moment says which mode it was in
grep '"event":"pull_mode"' "$loop_log" > "$work/loop.jsonl" 2>/dev/null

# One tab-separated line per card Issue: id, created, closed, done flag, epic, the labels card_kind_from reads, and the
# first word of the body's **Type:** line (what card_kind_from reads before the legacy labels).
# Pull requests are dropped; a page of fewer than 100 raw items is the last.
_PD_JQ='. as $a | ($a | length), ($a[] | select(.pull_request | not) | ([.labels[]?.name] // []) as $l | [(([$l[] | select(startswith("id:"))][0] // "") | ltrimstr("id:")), .created_at, (.closed_at // ""), (if .state == "closed" and ([$l[] | select(. == "state:done")] | length) > 0 then "1" else "0" end), (([$l[] | select(startswith("epic:"))][0] // "") | ltrimstr("epic:")), ([$l[] | select(test("^(kind:|feature$|fix$|harness$|docs$|chore$|decision$|bug$|review$|test$|hardening$|perf$|prevention$|refactor$|doc$)"))] | join(",")), ((([(.body // "") | split("\n")[] | select(test("^[[:space:]]*\\**Type:"))][0]) // "") | sub("^[[:space:]]*\\**Type:\\**[[:space:]]*\\**[[:space:]]*"; "") | sub("[^A-Za-z-].*$"; ""))] | join("\t"))'
issues_state="skipped"
: > "$work/issues.tsv"
if [ "$kind_source" = "files" ]; then
    issues_state="files"
elif [ "$do_fetch" -eq 1 ]; then
    issues_state="unavailable"
    repo=$(_kanban_issues_repo 2>/dev/null) || repo=""
    if [ -n "$repo" ] && _issues_repo_parse "$repo"; then
        page=1; ok=1; t=$(_issues_read_timeout); start=$(date +%s)
        while [ "$page" -le 30 ]; do
            left=$((t - ($(date +%s) - start)))
            [ "$left" -ge 1 ] || { ok=0; break; }
            # shellcheck disable=SC2154 # set by kanban-issues-lib.sh
            out=$(_issues_gh_read_for "$left" "$t" api ${_issues_ir_host:+--hostname "$_issues_ir_host"} "repos/${_issues_ir_slug}/issues?state=all&per_page=100&page=${page}" --jq "$_PD_JQ" 2>/dev/null) || { ok=0; break; }
            raw="${out%%$'\n'*}"
            case "$raw" in ''|*[!0-9]*) ok=0; break ;; esac
            case "$out" in *$'\n'*) printf '%s\n' "${out#*$'\n'}" | sed '/^$/d' >> "$work/issues.tsv" ;; esac
            [ "$raw" -lt 100 ] && break
            page=$((page + 1))
        done
        if [ "$ok" -eq 1 ]; then issues_state="fetched"; else : > "$work/issues.tsv"; fi
    fi
fi

# card_kind_from per distinct (kind labels, Type word, id class): the mapping stays in kanban-lib.sh, not copied. The
# four bare id classes are always keyed, so a card with no Issue still gets the id-prefix rule.
: > "$work/kmap.tsv"; : > "$work/idkind.tsv"
{
    printf -- '-\t-\tB\n-\t-\tC\n-\t-\tD\n-\t-\tO\n'
    awk -F"$tab" '{ id = $1; c = "O"; if (id ~ /^BUG[0-9-]/) c = "B"; else if (id ~ /^CHORE/) c = "C"; else if (id ~ /^DOC/) c = "D"; print ($6 == "" ? "-" : $6) "\t" ($7 == "" ? "-" : $7) "\t" c }' "$work/issues.tsv"
} | sort -u > "$work/kkeys.tsv"
while IFS="$tab" read -r kl ty cls; do
    case "$cls" in (B) rep=BUG1 ;; (C) rep=CHORE1 ;; (D) rep=DOC1 ;; (*) rep=OTHER1 ;; esac
    [ "$kl" = "-" ] && lbl="" || lbl="$kl"
    [ "$ty" = "-" ] && body="" || body="**Type:** $ty"
    printf '%s\t%s\t%s\t%s\n' "$kl" "$ty" "$cls" "$(card_kind_from "$lbl" "$body" "$rep")" >> "$work/kmap.tsv"
done < "$work/kkeys.tsv"

# A files-backend repo keeps the kind in the card file. One awk pass reads every card file (the set card_file walks,
# first match per id wins) and a second joins the logged ids to it; card_kind_from stays the only kind mapping.
if [ "$kind_source" = "files" ]; then
    cat "$work/vsm.jsonl" "$work/spend.jsonl" | sed -n 's/.*"card":"\([A-Za-z0-9._-]*\)".*/\1/p' | sort -u > "$work/ids.txt"
    kroot=$(_kanban_repo_root 2>/dev/null) || kroot=""
    cfiles=(); nf=0
    for d in backlog staged in-progress review "done"; do
        [ -d "$kroot/kanban/$d" ] || continue
        for f in "$kroot/kanban/$d"/*.md; do
            [ -e "$f" ] || continue
            cfiles[nf]="$f"; nf=$((nf + 1))
        done
    done
    : > "$work/cardinfo.tsv"
    if [ "$nf" -gt 0 ]; then
        awk '
            FNR == 1 { infm = 0; started = 0; fid = ""; fkind = ""; ftype = ""; fidx++ }
            FNR == 1 && $0 == "---" { infm = 1; started = 1; next }
            FNR == 1 { started = 1 }
            infm && $0 == "---" { infm = 0; next }
            infm {
                i = index($0, ":")
                if (i > 0) {
                    k = substr($0, 1, i - 1); gsub(/^[ \t]+|[ \t]+$/, "", k)
                    v = substr($0, i + 1); gsub(/^[ \t]+|[ \t]+$/, "", v); gsub(/^["\047]|["\047]$/, "", v)
                    if (k == "id" && fid == "") fid = v
                    if (k == "kind" && fkind == "") fkind = v
                }
            }
            ftype == "" && /^[ \t]*\**Type:/ {
                t = $0; sub(/^[ \t]*\**Type:\**[ \t]*\**[ \t]*/, "", t); sub(/[^A-Za-z-].*$/, "", t)
                ftype = (t == "" ? "-" : t)
            }
            { id_of[fidx] = fid; kind_of[fidx] = fkind; type_of[fidx] = ftype }
            END {
                for (j = 1; j <= fidx; j++) {
                    id = id_of[j]; if (id == "" || (id in seen)) continue
                    seen[id] = 1; gsub(/\t/, " ", kind_of[j])
                    printf "%s\t%s\t%s\n", id, (kind_of[j] == "" ? "-" : kind_of[j]), (type_of[j] == "" ? "-" : type_of[j])
                }
            }
        ' "${cfiles[@]}" > "$work/cardinfo.tsv" 2>/dev/null
    fi
    awk -F"$tab" 'NR == FNR { ci[$1] = $2 "\t" $3; next } { print $1 "\t" (($1 in ci) ? ci[$1] : "~\t-") }' "$work/cardinfo.tsv" "$work/ids.txt" > "$work/idjoin.tsv"
    while IFS="$tab" read -r id fk ty; do
        if [ "$fk" = "~" ]; then k=$(card_kind_from "" "" "$id")
        elif card_kind_valid "$fk"; then k="$fk"
        else
            [ "$ty" = "-" ] && body="" || body="**Type:** $ty"
            k=$(card_kind_from "" "$body" "$id")
        fi
        printf '%s\t%s\n' "$id" "$k"
    done < "$work/idjoin.tsv" > "$work/idkind.tsv"
fi

awk -F"$tab" -f "$_pd_dir/progress-data.awk" \
    -v f_vsm="$work/vsm.jsonl" -v f_spend="$work/spend.jsonl" -v f_loop="$work/loop.jsonl" -v f_issues="$work/issues.tsv" -v f_kmap="$work/kmap.tsv" -v f_idkind="$work/idkind.tsv" \
    -v now="$now" -v days="$days" -v epic="$epic" -v card_filter="$card" -v run="$run" -v issues="$issues_state" \
    -v f_drift="$work/drift.tsv" -v pile_days="$pile_days" -v family_max="$family_max" -v drift_why="$drift_why" -v family_why="$family_why" \
    "$work/drift.tsv" "$work/kmap.tsv" "$work/idkind.tsv" "$work/issues.tsv" "$work/loop.jsonl" "$work/vsm.jsonl" "$work/spend.jsonl" 2>/dev/null

exit 0
