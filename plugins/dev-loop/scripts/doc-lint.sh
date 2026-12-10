#!/bin/bash
# scripts/doc-lint.sh -- deterministic markdown hygiene linter.
#
# "Never rely on guidance when something can be codified": the doc-shape
# rules that would otherwise stay prose become machine checks. Runs over
# the repo's TRACKED *.md files (kanban/ and .claude/ excluded -- cards
# and machine state are not documentation), or an explicit --paths list.
#
# Usage: doc-lint.sh [--repo R] [--paths f1 f2 ...] [--list-rules]
# bash-3.2-safe; git + awk only. Always exit 0 except gate-mode findings.
# Selftest: tests/check-doc-lint.sh
set -u

_dl_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_dl_dir/../lib/config.sh"

repo=""
list_rules=0
paths_mode=0
paths=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --list-rules) list_rules=1; shift ;;
        --paths) paths_mode=1; shift
                 while [ $# -gt 0 ]; do paths="$paths$1
"; shift; done ;;
        *) echo "usage: doc-lint.sh [--repo R] [--paths f1 f2 ...] [--list-rules]" >&2; exit 0 ;;
    esac
done

ALL_RULES="max-lines single-h1 skeleton dup-headings dead-links orphans stale-markers"
if [ "$list_rules" -eq 1 ]; then
    printf '%s\n' $ALL_RULES
    exit 0
fi

[ -n "$repo" ] || repo=$(git rev-parse --show-toplevel 2>/dev/null) || repo=$(pwd)
[ -n "$repo" ] || repo=$(pwd)

mode=$(devloop_config docs.lint "advisory")
case "$mode" in
    off) exit 0 ;;
    advisory|gate) ;;
    *) mode="advisory" ;;
esac

max_lines=$(devloop_config docs.maxLines "400")
case "$max_lines" in ''|*[!0-9]*) max_lines=400 ;; esac

rules_raw=$(devloop_config docs.rules 2>/dev/null) || rules_raw=""
if [ -n "$rules_raw" ]; then
    enabled=$(printf '%s' "$rules_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//' | tr '\n' ' ')
else
    enabled="$ALL_RULES"
fi
rule_on() { case " $enabled " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# Structure rules (single-h1, skeleton, dup-headings, orphans) do not
# apply to PROMPT and LESSON files: plugins/*/commands/*.md are model
# prompts (front matter + numbered steps, deliberately no H1 document
# shape) and plugins/*/memory/*.md carry their own stricter contract
# (tests/check-plugin-memory-budget.sh). Content rules (max-lines except
# memory, dead-links, stale-markers) still apply everywhere.
_dl_structure_exempt() {
    case "$1" in
        plugins/*/commands/*.md|plugins/*/memory/*.md|*/commands/*.md) return 0 ;;
        plugins/*/skills/*|plugins/*/agents/*) return 0 ;;
        *) return 1 ;;
    esac
}

# Missing-H1 is only demanded of DOCUMENT-class files (repo root, docs/,
# plugin roots and plugin docs/); a deep per-directory README is an index
# stub by house convention and needs no title. A SECOND H1 stays a
# finding everywhere structure rules apply. NB: bash case-globs let `*`
# cross `/`, so segment depth is counted explicitly.
_dl_wants_h1() {
    local f="$1" depth
    depth=$(printf '%s' "$f" | tr -cd '/' | wc -c | tr -d ' ')
    case "$f" in
        docs/*) return 0 ;;
        plugins/*/docs/*) return 0 ;;
    esac
    [ "$depth" -eq 0 ] && return 0
    if [ "$depth" -eq 2 ]; then
        case "$f" in plugins/*) return 0 ;; esac
    fi
    return 1
}

markers_raw=$(devloop_config docs.staleMarkers '["(pending)","TBD"]')
stale_markers=$(printf '%s' "$markers_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')

# Target files.
if [ "$paths_mode" -eq 1 ]; then
    files="$paths"
else
    files=$(git -C "$repo" ls-files '*.md' 2>/dev/null \
        | grep -v '^kanban/' | grep -v '^\.claude/' || true)
fi
[ -n "$files" ] || exit 0

work=$(mktemp -d "${TMPDIR:-/tmp}/doc-lint.XXXXXX") || exit 0
trap 'rm -rf "$work"' EXIT
findings="$work/findings.txt"
: > "$findings"

# _dl_stripped <file> -> path of a fence/front-matter-blanked copy
# (line numbers preserved: stripped lines become empty lines).
_dl_stripped() {
    # Blanked lines become "." (not empty): a section whose whole body is
    # a code fence still HAS content -- the empty-section rule must not
    # false-positive on it -- while "." can never look like a heading,
    # a stale marker, or a link.
    local f="$1" out="$work/stripped.tmp"
    awk '
        NR == 1 && $0 == "---" { in_fm = 1; print "."; next }
        in_fm { if ($0 == "---") in_fm = 0; print "."; next }
        /^([[:space:]]*)(```|~~~)/ { in_fence = !in_fence; print "."; next }
        in_fence { print "."; next }
        { print }
    ' "$f" > "$out" 2>/dev/null
    printf '%s' "$out"
}

emit() { printf '%s\n' "$1" >> "$findings"; }

# Pre-pass for orphans: every link/backtick target any tracked md mentions.
linkmap="$work/linkmap.txt"
if rule_on orphans && [ "$paths_mode" -eq 0 ]; then
    : > "$linkmap"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        [ -f "$repo/$f" ] || continue
        fdir=$(dirname "$f")
        # ](target) links + `path` backticks, resolved repo-relative.
        grep -oE '\]\([^)]*\)|`[A-Za-z0-9_./-]*\.md`' "$repo/$f" 2>/dev/null \
            | sed 's/^](\(.*\))$/\1/; s/^`\(.*\)`$/\1/' \
            | while IFS= read -r tgt; do
                case "$tgt" in
                    ''|\#*|*://*|mailto:*) continue ;;
                    *'$'*|*'<'*|*'*'*|*'{'*) continue ;;
                esac
                tgt="${tgt%%#*}"
                [ -n "$tgt" ] || continue
                if [ -e "$repo/$fdir/$tgt" ]; then
                    (cd "$repo/$fdir" 2>/dev/null && cd "$(dirname "$tgt")" 2>/dev/null \
                        && printf '%s/%s\n' "$(pwd)" "$(basename "$tgt")") >> "$linkmap" 2>/dev/null
                elif [ -e "$repo/$tgt" ]; then
                    (cd "$repo" && cd "$(dirname "$tgt")" 2>/dev/null \
                        && printf '%s/%s\n' "$(pwd)" "$(basename "$tgt")") >> "$linkmap" 2>/dev/null
                fi
            done
    done <<EOF
$files
EOF
fi

while IFS= read -r f; do
    [ -n "$f" ] || continue
    full="$repo/$f"
    [ -f "$full" ] || continue

    # --- max-lines ---------------------------------------------------------
    if rule_on max-lines; then
        case "$f" in
            plugins/*/memory/*|CHANGELOG.md|docs/plans/*|docs/reviews/*) ;;
            *)
                nl=$(wc -l < "$full" | tr -d ' ')
                [ "$nl" -gt "$max_lines" ] \
                    && emit "max-lines:$f:1: $nl lines (> docs.maxLines $max_lines) -- split via progressive disclosure"
                ;;
        esac
    fi

    stripped=$(_dl_stripped "$full")

    # --- single-h1 / skeleton / dup-headings (one awk pass) ---------------
    if ! _dl_structure_exempt "$f" && { rule_on single-h1 || rule_on skeleton || rule_on dup-headings; }; then
        awk -v file="$f" \
            -v r_h1="$(rule_on single-h1 && echo 1 || echo 0)" \
            -v want_h1="$(_dl_wants_h1 "$f" && echo 1 || echo 0)" \
            -v r_skel="$(rule_on skeleton && echo 1 || echo 0)" \
            -v r_dup="$(rule_on dup-headings && echo 1 || echo 0)" '
        function level(s,   n) { n = 0; while (substr(s, n + 1, 1) == "#") n++; return n }
        /^#+ / {
            lv = level($0)
            txt = substr($0, lv + 2)
            if (lv == 1) { h1++; if (r_h1 && h1 == 2) printf "single-h1:%s:%d: second top-level heading (one # per doc)\n", file, NR }
            if (r_h1 && h1 == 0 && lv > 1 && !warned_before_h1) { }
            if (r_skel && prev_lv > 0 && lv > prev_lv + 1)
                printf "skeleton:%s:%d: heading level skips %d -> %d\n", file, NR, prev_lv, lv
            if (r_skel && prev_lv > 0 && lv <= prev_lv && !content_since)
                printf "skeleton:%s:%d: empty section (heading at line %d has no content)\n", file, prev_nr, prev_nr
            # Duplicates only matter at H1/H2 -- the same H3+ under two
            # DIFFERENT parents (e.g. "### Interactions" per platform
            # section) is idiomatic structure, not rot.
            key = lv ":" txt
            if (r_dup && lv <= 2 && (key in seen))
                printf "dup-headings:%s:%d: duplicate heading (level %d) \"%s\" (first at line %d)\n", file, NR, lv, txt, seen[key]
            else if (!(key in seen)) seen[key] = NR
            prev_lv = lv; prev_nr = NR; content_since = 0
            next
        }
        /[^[:space:]]/ { content_since = 1 }
        END {
            if (r_h1 && want_h1 && h1 == 0) printf "single-h1:%s:1: no top-level # heading\n", file
            if (r_skel && prev_lv > 0 && !content_since)
                printf "skeleton:%s:%d: empty section (heading at line %d has no content)\n", file, prev_nr, prev_nr
        }' "$stripped" >> "$findings" 2>/dev/null
    fi

    # --- stale-markers -----------------------------------------------------
    # Inline `code` spans are stripped first: a doc MENTIONING a marker
    # token as code (this repo's own config-spec documents the default
    # list) is not rot.
    if rule_on stale-markers && [ -n "$stale_markers" ]; then
        nomk="$work/nomk.tmp"
        sed 's/`[^`]*`//g' "$stripped" > "$nomk" 2>/dev/null
        while IFS= read -r mk; do
            [ -n "$mk" ] || continue
            hit=$(grep -nF "$mk" "$nomk" 2>/dev/null | head -1)
            [ -n "$hit" ] && emit "stale-markers:$f:${hit%%:*}: contains \"$mk\""
        done <<EOF
$stale_markers
EOF
    fi

    # --- dead-links --------------------------------------------------------
    if rule_on dead-links; then
        fdir=$(dirname "$f")
        grep -noE '\]\([^)]*\)' "$full" 2>/dev/null \
            | sed 's/^\([0-9]*\):](\(.*\))$/\1 \2/' \
            | while read -r lnum tgt; do
                [ -n "${tgt:-}" ] || continue
                case "$tgt" in
                    \#*|*://*|mailto:*) continue ;;
                    *'$'*|*'<'*|*'*'*|*'{'*|*' '*) continue ;;
                esac
                tgt="${tgt%%#*}"
                [ -n "$tgt" ] || continue
                if [ ! -e "$repo/$fdir/$tgt" ] && [ ! -e "$repo/$tgt" ]; then
                    emit "dead-links:$f:$lnum: target does not resolve: $tgt"
                fi
            done
    fi

    # --- orphans -----------------------------------------------------------
    if rule_on orphans && [ "$paths_mode" -eq 0 ] && ! _dl_structure_exempt "$f"; then
        base=$(basename "$f")
        fdir=$(dirname "$f")
        if [ "$base" != "README.md" ] && [ -f "$repo/$fdir/README.md" ]; then
            abs=$(cd "$repo/$fdir" && printf '%s/%s' "$(pwd)" "$base")
            grep -qxF "$abs" "$linkmap" 2>/dev/null \
                || emit "orphans:$f:1: not linked from any tracked .md (its directory has a README index)"
        fi
    fi
done <<EOF
$files
EOF

if [ -s "$findings" ]; then
    sort "$findings"
    n=$(grep -c . "$findings")
    echo "doc-lint: $n finding(s) [mode: $mode]" >&2
    [ "$mode" = "gate" ] && exit 1
fi
exit 0
