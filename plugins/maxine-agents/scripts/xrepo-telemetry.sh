#!/bin/bash
# scripts/xrepo-telemetry.sh -- cross-repo telemetry report: reads every registered sibling repo's gitignored JSONL
# telemetry IN PLACE (no copying, no central store) and reports per-repo intervention counts by kind + carded-rate;
# a cross-repo recurrence table (interventions grouped by a normalized "class" of their summary; a class seen in >= 2
# DISTINCT repos is flagged XREPO, a promotion candidate); and escalation rates (escalations / test_run events per repo).
# Registry: ~/.claude/maxine-agents/repos.list (one absolute repo-root path per line; scripts/repos-register.sh); a missing
# registry is a one-line notice, exit 0. Per root it reads (best-effort, a missing file = zero counts):
# <root>/.claude/.interventions.jsonl, .escalations.jsonl and .loop-telemetry.jsonl (event=="test_run" is the
# escalation-rate denominator); field shapes: scripts/model-telemetry.sh / scripts/loop-telemetry.sh.
# Usage: xrepo-telemetry.sh [--since ISO8601] [--days N] [--repos-list PATH]. --since/--days keep lines with "ts" >=
# the cutoff (lexical comparison of fixed-width UTC timestamps); neither given => no filter.
# ALWAYS EXITS 0 -- a report, never a gate; an unreadable input file degrades that repo's counts toward zero.
# JSONL parsing: jq fast path + a grep/sed fallback for the SPECIFIC fields read (not a general JSON parser); on the no-jq path an ESCAPED embedded quote in a free-text field can truncate it. bash-3.2-safe.
set -u

_xt_dir=$(cd "$(dirname "$0")" && pwd)

# ── CLI ──────────────────────────────────────────────────────────────────
since_arg=""
days_arg=""
# shellcheck source=/dev/null
. "$_xt_dir/../lib/home-dir.sh"
repos_list="${MAXINE_AGENTS_REPOS_LIST:-$(devloop_home_dir)/repos.list}"

while [ $# -gt 0 ]; do
    case "$1" in
        --since)       since_arg="${2:-}"; shift 2 ;;
        --since=*)     since_arg="${1#--since=}"; shift ;;
        --days)        days_arg="${2:-}"; shift 2 ;;
        --days=*)      days_arg="${1#--days=}"; shift ;;
        --repos-list)  repos_list="${2:-}"; shift 2 ;;
        --repos-list=*) repos_list="${1#--repos-list=}"; shift ;;
        -h|--help)
            echo "usage: xrepo-telemetry.sh [--since ISO8601] [--days N] [--repos-list PATH]"
            exit 0
            ;;
        *) echo "xrepo-telemetry: unknown argument: $1 (ignored)" >&2; shift ;;
    esac
done

# ── cutoff resolution (mirrors loop-telemetry.sh's _lt_rotate) ────────────
cutoff=""
if [ -n "$since_arg" ]; then
    case "$since_arg" in
        [0-9][0-9][0-9][0-9]-*) cutoff="$since_arg" ;;
        *) echo "xrepo-telemetry: --since '$since_arg' doesn't look like ISO8601 (YYYY-MM-...) -- ignoring, no time filter applied" >&2 ;;
    esac
elif [ -n "$days_arg" ]; then
    case "$days_arg" in
        ''|*[!0-9]*) echo "xrepo-telemetry: --days '$days_arg' is not a positive integer -- ignoring, no time filter applied" >&2 ;;
        *)
            cutoff=$(date -u -d "-${days_arg} days" +%FT%TZ 2>/dev/null \
                || date -u -v "-${days_arg}d" +%FT%TZ 2>/dev/null || true)
            ;;
    esac
fi

# ── field extraction: jq fast path / grep-sed fallback ────────────────────
# devloop-jq-fastpath: BEGIN -- xrepo-telemetry parses this MACHINE's own
# gitignored JSONL telemetry across registered sibling repos, which is
# neither devloop_config's config-JSON nor gh Issues-plane output -- neither
# existing exemption applies, so this is its own declared, probed
# accelerator (same shape as scripts/detect-dead-wait.sh's transcript
# parsing). See the header comment above for the no-jq fallback's known
# imprecision.
_xt_has_jq() { command -v jq >/dev/null 2>&1; }

_xt_field_jq() {
    # <json-line> <field> -- prints the field's value (string/bool/number
    # rendered as text), nothing if null/absent. `if $v == null then empty`
    # (not `//`) so a `false` boolean prints "false", not "" -- same
    # deliberate choice as lib/config.sh's _devloop_jq_getpath.
    printf '%s' "$1" | jq -r --arg f "$2" '(.[$f]) as $v | if $v == null then empty else $v end' 2>/dev/null
}
# devloop-jq-fastpath: END

_xt_field_fallback() {
    # <json-line> <field> -- string-valued field: "field":"value" (value is
    # inside a marked-field of the escaper's own output -- see header note
    # on embedded-escaped-quote imprecision).
    printf '%s' "$1" | sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p"
}

_xt_field_bare_fallback() {
    # <json-line> <field> -- bare (unquoted) value: bool/number, e.g.
    # "carded":true or "duration_s":40.
    printf '%s' "$1" | sed -n "s/.*\"$2\":\\([a-zA-Z0-9_.]*\\).*/\\1/p"
}

# _xt_field <json-line> <field> <string|bare> -- dispatch jq vs. fallback.
_xt_field() {
    local line="$1" field="$2" kind="${3:-string}"
    if _xt_has_jq; then
        _xt_field_jq "$line" "$field"
    elif [ "$kind" = "bare" ]; then
        _xt_field_bare_fallback "$line" "$field"
    else
        _xt_field_fallback "$line" "$field"
    fi
}

# _xt_ts_ok <ts> -- true iff no cutoff is set, or <ts> is empty (keep on
# uncertainty, same bias as _lt_rotate), or <ts> >= cutoff (bash `test`'s
# lexical string > / = -- fixed-width ISO8601 UTC sorts correctly as text).
_xt_ts_ok() {
    local ts="$1"
    [ -z "$cutoff" ] && return 0
    [ -z "$ts" ] && return 0
    [ "$ts" '>' "$cutoff" ] && return 0
    [ "$ts" = "$cutoff" ]
}

# _xt_normalize <summary> -- lowercase; strip digits/ids/paths (every
# non-alphanumeric byte -- including '/', so a path's segments scatter into
# plain word tokens instead of surviving as one repo-specific high-entropy
# string -- and every digit, which neuters card ids like "ABC12" down to
# "abc", still a token but no longer instance-unique); collapse whitespace;
# keep the first 8 tokens. This is a deliberately simple, documented
# heuristic (not general NLP normalization) -- good enough to GROUP
# repeated friction, not to produce pretty labels.
_xt_normalize() {
    printf '%s' "$1" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -d '0-9' \
        | tr -c 'a-z' ' ' \
        | tr -s ' ' \
        | awk '{ out=""; for (i=1;i<=NF && i<=8;i++) { out = out (i>1?" ":"") $i } print out }' \
        | sed 's/^ *//;s/ *$//'
}

# ── repos.list ──────────────────────────────────────────────────────────
if [ ! -f "$repos_list" ]; then
    echo "xrepo-telemetry: no registry at $repos_list -- nothing to report (register a repo with scripts/repos-register.sh)"
    exit 0
fi

roots=$(grep -v '^[[:space:]]*$' "$repos_list" 2>/dev/null || true)
if [ -z "$roots" ]; then
    echo "xrepo-telemetry: registry at $repos_list is empty -- nothing to report"
    exit 0
fi

class_hits="$(mktemp "${TMPDIR:-/tmp}/xrepo-classhits.XXXXXX" 2>/dev/null)" \
    || { echo "xrepo-telemetry: cannot create a private temp file (mktemp); report skipped (this script never gates)" >&2; exit 0; }
trap 'rm -f "$class_hits"' EXIT

echo "xrepo-telemetry report${cutoff:+ (since ${cutoff})}"
echo "registry: $repos_list"
echo ""
echo "## Per-repo intervention counts (by kind)"

repo_count=0
esc_report=""

for root in $roots; do
    [ -n "$root" ] || continue
    repo_count=$((repo_count + 1))
    label=$(basename "$root")

    if [ ! -d "$root" ]; then
        echo "${label}: SKIPPED -- registered root no longer exists ($root)"
        continue
    fi

    ivn="$root/.claude/.interventions.jsonl"
    esc="$root/.claude/.escalations.jsonl"
    lt="$root/.claude/.loop-telemetry.jsonl"

    total=0; carded_n=0; oc=0; pbw=0; ms=0; other=0

    if [ -f "$ivn" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            ts=$(_xt_field "$line" ts)
            _xt_ts_ok "$ts" || continue
            total=$((total + 1))
            kind=$(_xt_field "$line" kind)
            carded=$(_xt_field "$line" carded bare)
            [ "$carded" = "true" ] && carded_n=$((carded_n + 1))
            case "$kind" in
                owner-correction)       oc=$((oc + 1)) ;;
                post-block-workaround)  pbw=$((pbw + 1)) ;;
                manual-surgery)         ms=$((ms + 1)) ;;
                *)                      other=$((other + 1)) ;;
            esac
            summary=$(_xt_field "$line" summary)
            [ -n "$summary" ] || continue
            class=$(_xt_normalize "$summary")
            [ -n "$class" ] || continue
            printf '%s\t%s\n' "$label" "$class" >> "$class_hits"
        done < "$ivn"
    fi

    if [ "$total" -gt 0 ]; then
        carded_pct=$(( (carded_n * 100) / total ))
    else
        carded_pct=0
    fi
    printf '%s: owner-correction=%d post-block-workaround=%d manual-surgery=%d other=%d total=%d carded-rate=%d%% (%d/%d)\n' \
        "$label" "$oc" "$pbw" "$ms" "$other" "$total" "$carded_pct" "$carded_n" "$total"

    esc_n=0
    if [ -f "$esc" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            ts=$(_xt_field "$line" ts)
            _xt_ts_ok "$ts" || continue
            esc_n=$((esc_n + 1))
        done < "$esc"
    fi

    tr_n=0
    if [ -f "$lt" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            ts=$(_xt_field "$line" ts)
            _xt_ts_ok "$ts" || continue
            event=$(_xt_field "$line" event)
            [ "$event" = "test_run" ] && tr_n=$((tr_n + 1))
        done < "$lt"
    fi

    if [ "$tr_n" -gt 0 ]; then
        esc_pct=$(( (esc_n * 100) / tr_n ))
        esc_report="${esc_report}${label}: ${esc_n} escalation(s) / ${tr_n} test_run event(s) = ${esc_pct}%
"
    else
        esc_report="${esc_report}${label}: ${esc_n} escalation(s) / 0 test_run event(s) = n/a
"
    fi
done

echo ""
echo "## Cross-repo recurrence (normalized intervention class, first 8 tokens)"
if [ -s "$class_hits" ]; then
    # awk's OWN associative arrays (not bash's) compute, per class: the
    # count of DISTINCT repos that hit it (repocount) and the total
    # occurrence count (total) -- see header comment on why this is not a
    # bash-3.2 violation. SUBSEP-joined composite key is the standard awk
    # idiom for a 2D "seen" set.
    awk -F'\t' '
        {
            repo=$1; class=$2
            key = class SUBSEP repo
            if (!(key in seen)) { seen[key]=1; repocount[class]++ }
            total[class]++
            if (!(class in order)) { order[class]=++n; classlist[n]=class }
        }
        END {
            for (i=1;i<=n;i++) {
                c=classlist[i]
                xrepo = (repocount[c] >= 2) ? "XREPO" : ""
                printf "%d\t%d\t%s\t%s\n", repocount[c], total[c], xrepo, c
            }
        }
    ' "$class_hits" | sort -t "$(printf '\t')" -k1,1nr -k2,2nr | awk -F'\t' '
        BEGIN { printf "%-6s %-6s %-6s %s\n", "REPOS", "COUNT", "FLAG", "CLASS" }
        { printf "%-6s %-6s %-6s %s\n", $1, $2, ($3=="" ? "-" : $3), $4 }
    '
else
    echo "(no intervention summaries in window)"
fi

echo ""
echo "## Escalation rates (escalations / test_run events)"
if [ -n "$esc_report" ]; then
    printf '%s' "$esc_report"
else
    echo "(no repos reporting)"
fi

echo ""
echo "xrepo-telemetry: done ($repo_count repo(s) in registry)."
exit 0
