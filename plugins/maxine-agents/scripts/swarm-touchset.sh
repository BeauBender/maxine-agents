#!/bin/bash
# scripts/swarm-touchset.sh -- machine-readable card touch-sets. The swarm scheduler admits cards in parallel ONLY when their
# file footprints cannot collide; the footprint is the card body's "## Exact files to touch" section (docs/kanban-schema.md),
# 1:1 across the kanban backends. Subcommands (details above each arm below); bash-3.2-safe; read-only everywhere:
#   extract <card-id>                   one entry per line from that section; exit 3 (undeclared) when empty or absent
#   overlap <set-file-a> <set-file-b>   exit 0 = provably disjoint; exit 1 = potential collision (the pair printed)
#   nonexempt <set-file>                exit 0 = the set holds an entry matching no swarm.overlapExempt glob; exit 1 = none
#   verify <card-id> <branch>           the branch's diff vs origin/main against the DECLARED set; out-of-set files printed, exit 1
#   body <card-id>                      the card body, backend-appropriate (files / refs / issues); exit 3 when unreadable
set -u

_st_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_st_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_st_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_st_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$_st_dir/kanban-refs-lib.sh"

die() { echo "swarm-touchset: $*" >&2; exit 2; }

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: swarm-touchset.sh {body <id>|extract <id>|overlap <set-file-a> <set-file-b>|nonexempt <set-file>|verify <id> <branch>}"

root=$(_kanban_repo_root) || die "not in a git repo"

_st_body() {
    # _st_body <id> -- card body, backend-appropriate.
    local id="$1" source_mode f
    source_mode=$(_kanban_effective_source "") || source_mode=files
    if [ "$source_mode" = refs ]; then
        refs_body_only "$id" 2>/dev/null && return 0
    fi
    if [ "$source_mode" = issues ] && command -v gh >/dev/null 2>&1; then
        issues_body_only "$id" 2>/dev/null && return 0
    fi
    f=$(card_file "$id" 2>/dev/null) || return 1
    [ -n "$f" ] || return 1
    cat "$f" 2>/dev/null
}

_st_extract() {
    # List items under "## Exact files to touch", until the next heading.
    # A leading backticked span is taken exactly (trimmed of surrounding
    # whitespace); otherwise the first token with trailing .,;:) stripped.
    # Later literal-path backticked spans on the line are emitted too.
    # A span holding an INTERIOR control character (a tab would split
    # numstat records) is dropped; leading/trailing whitespace is trimmed first. Blank/prose lines ignored.
    local id="$1" body
    body=$(_st_body "$id") || return 3
    [ -n "$body" ] || return 3
    printf '%s\n' "$body" | awk '
        # A later span (after the line'"'"'s first entry) is kept only when it is a
        # LITERAL path: no whitespace/control char, no leading "-"
        # (a flag), none of  * ? [ ] " '"'"' \ , ( ) $ = ; < > | { } #  or a backtick
        # (a glob, call, or prose would become an entry that makes verify accept
        # everything or the journal readback truncate), not absolute, and no
        # ".", ".." or empty segment. No dot-or-slash requirement: Makefile and
        # LICENSE are paths. Globs stay possible only as a line'"'"'s FIRST entry.
        function literal_path(span,   i, bad, padded) {
            if (span == "" || span ~ /[[:space:]]/ || span ~ /[[:cntrl:]]/) return 0
            if (substr(span, 1, 1) == "-" || substr(span, 1, 1) == "/") return 0
            bad = "*?[]\"\047\\,()$=;<>|{}#`"
            for (i = 1; i <= length(bad); i++)
                if (index(span, substr(bad, i, 1)) > 0) return 0
            if (span !~ /[[:alnum:]]/) return 0   # "_" is no name
            padded = "/" span
            if (substr(span, length(span)) != "/") padded = padded "/"   # dir entry: one trailing "/" is fine
            if (index(padded, "/./") > 0 || index(padded, "/../") > 0 || index(padded, "//") > 0) return 0
            return 1
        }
        function emit(p) {
            if (p in seen) return
            seen[p] = 1
            print p
        }
        function emit_spans(rest,   s, e, span) {
            while ((s = index(rest, "`")) > 0) {
                rest = substr(rest, s + 1)
                e = index(rest, "`")
                if (e == 0) break
                span = substr(rest, 1, e - 1)
                rest = substr(rest, e + 1)
                sub(/^[[:space:]]+/, "", span)
                sub(/[[:space:]]+$/, "", span)
                if (literal_path(span)) emit(span)
            }
        }
        /^## Exact files to touch/ { in_sec = 1; next }
        /^#/ { in_sec = 0 }
        in_sec && /^[[:space:]]*[-*] / {
            line = $0
            sub(/^[[:space:]]*[-*][[:space:]]*/, "", line)
            rest = ""
            if (substr(line, 1, 1) == "`" && (e = index(substr(line, 2), "`")) > 0) {
                rest = substr(line, e + 2)
                line = substr(line, 2, e - 1)   # backticked first token: exactly the span
                sub(/^[[:space:]]+/, "", line)    # ...minus surrounding whitespace
                sub(/[[:space:]]+$/, "", line)
            } else {
                tok = line
                sub(/[[:space:]].*$/, "", tok)
                rest = substr(line, length(tok) + 1)   # spans after the first token
                line = tok
                gsub(/`/, "", line)               # first token only: "path -- why" prose tails drop
                sub(/[.,;:)]+$/, "", line)        # sentence punctuation is not part of the path
            }
            if (line !~ /[[:cntrl:]]/ && line != "") emit(line)   # tab/control char: unusable as a path
            emit_spans(rest)
        }'
}

_st_exempt_globs() {
    devloop_config swarm.overlapExempt '[]' 2>/dev/null \
        | grep -o '"[^"]*"' | sed 's/^"//; s/"$//'
}

_st_is_exempt() {
    # _st_is_exempt <entry> <globs-newline-list>
    local entry="$1" globs="$2" g
    [ -n "$globs" ] || return 1
    while IFS= read -r g; do
        [ -n "$g" ] || continue
        # shellcheck disable=SC2254 # $g is an exemption glob by design
        case "$entry" in
            $g) return 0 ;;
        esac
    done <<EOF
$globs
EOF
    return 1
}

_st_prefix() {
    # Truncate at the first glob metacharacter (* ? [) or backslash: an escaped entry
    # (`\s\r\c/*`) would otherwise keep a literal prefix that matches no real path while
    # verify's unquoted `case` pattern still matches the tree. An entry that is
    # absolute, starts with ./, is ., or contains a ., .. or empty (//) segment gets an empty prefix too: such a
    # path never names a repo-relative file, so it conflicts with everything (fail closed).
    case "$1" in
        /*|.|./*|*/.|*/./*|*//*|..|../*|*/..|*/../*) return 0 ;;
    esac
    printf '%s' "$1" | sed 's/[*?[\\].*$//'
}

case "$cmd" in
# extract: a leading backticked span is taken exactly (leading/trailing whitespace, tabs included, trimmed; a span with an
# INTERIOR tab/control character is dropped), else the first token with trailing `.,;:)` stripped. Every further backticked span on the
# same bullet line is extracted too when it is a LITERAL path: no whitespace/control char, no leading `-` or `/`, none of
# `* ? [ ] " ' \ , ( ) $ = ; < > | { } #` or backtick, no `.`/`..`/empty segment; dotless names (Makefile) count. Globs are possible
# only as a line's FIRST entry. Duplicates collapse (first kept). An EMPTY/ABSENT section => exit 3: the card is "undeclared" and the
# scheduler treats it as conflicts-with-everything (the safe default; follow the plugin's commands/plan.md by path to decompose).
extract)
    id="${2:-}"; [ -n "$id" ] || die "extract requires a card id"
    out=$(_st_extract "$id") || exit 3
    [ -n "$out" ] || { echo "swarm-touchset: $id declares no touch-set (no '## Exact files to touch' entries) -- undeclared cards conflict with everything; decompose: follow the plugin's commands/plan.md by path" >&2; exit 3; }
    printf '%s\n' "$out"
    ;;
# overlap: entries are compared as LITERAL PREFIXES (each truncated at its first glob metacharacter): P and Q collide iff one is a
# string-prefix of the other, deliberately conservative (over-conflict costs throughput, never correctness). An entry with an EMPTY
# prefix (`*`, `**`, `*.md`, or one cut at its first character by a backslash: `\s\r\c/*`) conflicts with everything, like an undeclared
# card (fail closed); so does one that is absolute (`/x`), starts with `./`, is `.`, has a `/./` segment or a `//`, or has a `..` segment
# (`..`, `../x`, `a/../b`): never a clean repo-relative path. Names that merely contain dots (`a..b.md`, `.github/`, `x/..y/z`, `...md`)
# keep their prefix. Entries matching a swarm.overlapExempt glob (default []) are excluded first: expected-shared files (a changelog)
# the merge queue resolves serially. Known gap: brace and case spellings (`{src,x}/a.c`, `SRC/a.c`) are literal text here, so they read
# as disjoint from `src/a.c`; `verify` catches them as out-of-set one stage later (the diff is truth).
overlap)
    fa="${2:-}"; fb="${3:-}"
    [ -n "$fa" ] && [ -n "$fb" ] && [ -f "$fa" ] && [ -f "$fb" ] \
        || die "overlap requires two readable set files (one entry per line)"
    exempts=$(_st_exempt_globs)
    rc=0
    while IFS= read -r ea; do
        [ -n "$ea" ] || continue
        _st_is_exempt "$ea" "$exempts" && continue
        # An empty prefix (`*`, `**`, `*.md`) matches the case arms below
        # against everything: it conflicts with every entry (fail closed,
        # like an undeclared card).
        pa=$(_st_prefix "$ea")
        while IFS= read -r eb; do
            [ -n "$eb" ] || continue
            _st_is_exempt "$eb" "$exempts" && continue
            pb=$(_st_prefix "$eb")
            case "$pa" in
                "$pb"*) echo "overlap: $ea <-> $eb"; rc=1 ;;
                *) case "$pb" in
                       "$pa"*) echo "overlap: $ea <-> $eb"; rc=1 ;;
                   esac ;;
            esac
            [ "$rc" -eq 1 ] && break
        done <<EOFB
$(cat "$fb")
EOFB
        [ "$rc" -eq 1 ] && break
    done <<EOFA
$(cat "$fa")
EOFA
    exit "$rc"
    ;;
# body: the card body, backend-appropriate; exit 3 when unreadable. Shared with swarm-target.sh so card-body reads have one
# backend-selection path.
body)
    [ -n "${2:-}" ] || die "body requires <card-id>"
    _st_body "$2" || exit 3
    exit 0
    ;;
# nonexempt: exit 0 = the set holds at least one entry matching no swarm.overlapExempt glob; exit 1 = none (empty or exempt-only). The
# scheduler treats exit 1 as undeclared, since `overlap` skips exempt entries and would report such a set disjoint from everything.
nonexempt)
    fa="${2:-}"
    [ -n "$fa" ] && [ -f "$fa" ] || die "nonexempt requires a readable set file (one entry per line)"
    exempts=$(_st_exempt_globs)
    while IFS= read -r ea; do
        [ -n "$ea" ] || continue
        _st_is_exempt "$ea" "$exempts" || exit 0
    done <<EOFN
$(cat "$fa")
EOFN
    exit 1
    ;;
# verify: ground truth at review time, the branch's actual diff vs origin/main against the DECLARED set. Out-of-set files (matching no
# declared entry and no exempt glob) are printed, exit 1: a review finding (rework it out, or accept and re-check the now-real
# footprint). Declared sets are admission control; the diff is truth.
verify)
    id="${2:-}"; branch="${3:-}"
    [ -n "$id" ] && [ -n "$branch" ] || die "verify requires <card-id> <branch>"
    declared=$(_st_extract "$id") || declared=""
    [ -n "$declared" ] || { echo "swarm-touchset: $id is undeclared -- verify has nothing to check against" >&2; exit 3; }
    git -C "$root" rev-parse --verify -q "$branch" >/dev/null 2>&1 \
        || die "verify: branch '$branch' does not resolve"
    _kanban_default_branch >/dev/null
    base="refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH"
    git -C "$root" rev-parse --verify -q "$base" >/dev/null 2>&1 || base="refs/heads/$_KANBAN_DEFAULT_BRANCH"
    changed=$(git -C "$root" diff --name-only "${base}...${branch}" 2>/dev/null)
    [ -n "$changed" ] || exit 0
    exempts=$(_st_exempt_globs)
    rc=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        _st_is_exempt "$f" "$exempts" && continue
        ok=0
        while IFS= read -r e; do
            [ -n "$e" ] || continue
            # shellcheck disable=SC2254 # $e is a touch-set glob; the quoted arm below is the literal match
            case "$f" in
                $e) ok=1 ;;
                "$e") ok=1 ;;
            esac
            case "$e" in
                */) case "$f" in "$e"*) ok=1 ;; esac ;;
            esac
            [ "$ok" -eq 1 ] && break
        done <<EOFD
$declared
EOFD
        if [ "$ok" -eq 0 ]; then
            echo "out-of-set: $f"
            rc=1
        fi
    done <<EOFC
$changed
EOFC
    exit "$rc"
    ;;
*)
    die "unknown command '$cmd'"
    ;;
esac
