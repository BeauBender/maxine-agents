#!/bin/bash
# tests/check-bash32-safety.sh — every script under plugins/**/*.sh (and every plugins/*/lib/gh-shim/* executable, e.g. the extension-less dev-loop lib/gh-shim/gh, LOOP170) and
# tests/**/*.sh must run under macOS's stock /bin/bash (3.2), per this
# repo's non-negotiable (CLAUDE.md). Scans comment-stripped lines (`#...`
# stripped first via sed, so prose explaining the banned constructs never
# reaches the grep step) for bash-4+ syntax: declare/local associative
# arrays, the mapfile/readarray builtins, upper/lowercase parameter
# expansion, negative array-index subscripts, and the ;;& case fallthrough
# terminator -- plus two constructs that PARSE fine on 3.2 but answer
# differently: a temporary PATH= prefix on the command/type builtins, and
# an IFS made of a \001/\177 control byte (see each rule's own comment).
#
# Self-reference-safe: this script scans its OWN directory tree (it lives
# under tests/), so every banned word/pattern below is assembled at RUNTIME
# from short fragments held in separate variables rather than spelled out
# contiguously in the script's own source text — a literal fixed string
# would otherwise match itself here and false-positive on this very check
# (same trick tests/check-no-procsub.sh uses, ported from the upstream repository's
# scripts/check-no-procsub-in-gates.sh).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

fail=0
fail_count=0
scanned=0

# --- Assemble banned words/patterns from split fragments (self-safety) -----
frag1="decl"; frag2="are"; word_declare="${frag1}${frag2}"
frag1="loc"; frag2="al"; word_local="${frag1}${frag2}"
frag1="map"; frag2="file"; word_mapfile="${frag1}${frag2}"
frag1="read"; frag2="array"; word_readarray="${frag1}${frag2}"
frag1=";;"; frag2="&"; word_fallthrough="${frag1}${frag2}"
frag1="comm"; frag2="and"; word_command="${frag1}${frag2}"
frag1="ty"; frag2="pe"; word_type="${frag1}${frag2}"

# declare -A / local -A: requiring whitespace+"-A" right after the word
# (not just the bare word) keeps this from matching this script's own
# "word_declare"/"word_local" identifiers.
pattern_assoc="(${word_declare}|${word_local})[[:space:]]+-A"
# ${v^^} / ${v,,}: the escaped \$\{ keeps this from containing a literal
# "${" anywhere in this file's own source.
pattern_upper='\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\^\^'
pattern_lower='\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?,,'
# [-N] negative array index subscript. No literal digit appears in the
# pattern itself, so it can't spell out e.g. "[-1]".
pattern_negidx='\[-[0-9]+\]'
# PATH=<value> <command> -v / PATH=<value> <type>: a temporary prefix
# assignment on the lookup builtins. bash answers both from its COMMAND
# HASH before walking PATH, and 3.2 does not flush the hash for a prefix
# assignment (4+ does) -- so a script that already ran the tool in its own
# shell sees it "resolve" under a PATH that no longer carries it. The first
# macOS run of tests/check-session-proficiency.sh failed exactly there
# (Linux/bash 5 green). Use tests/lib/no-tool-path.sh's
# devloop_path_has_tool, which evaluates hash-free in a subshell. The
# builtin names are assembled from fragments so this file never spells the
# construct out.
pattern_pathhash="(^|[[:space:];&|(])PATH=[^[:space:]]+[[:space:]]+(${word_command}[[:space:]]+-[vV]|${word_type}[[:space:]])"
# IFS=$'...\001...' (or \x01, \cA, \177, \x7f): parses on 3.2 but NEVER
# splits there -- 0x01/0x7f are bash's internal CTLESC/CTLNUL quoting bytes,
# so `IFS=<that> read -r a b c` puts the whole row in `a` (bash 5 splits
# fine, so a Linux-only CI stays green). talent-scout's collectors shipped
# exactly this and read every API row into its first field on macOS. Use
# \037 (ASCII unit separator). The ANSI-C quote is assembled from $q so this
# file never contains the construct itself.
q="'"
frag1="IF"; frag2="S="; word_ifs="${frag1}${frag2}"
pattern_ifsctl="${word_ifs}\\\$${q}[^${q}]*\\\\(001|01[^0-7]|1[^0-7]|x01|x1[^0-9A-Fa-f]|c[Aa]|177|x7[Ff])"

# A heredoc opened inside a command substitution on the same line (`$(cat <<'X'`, `x=$( awk <<X`): bash 3.2 scans the
# heredoc body inside $( ) for quotes and parentheses, so an apostrophe or a stray paren in the body is a syntax error on
# 3.2 alone and the whole file stops parsing (LOOP335: three hook libs). Use `IFS= read -r -d '' VAR <<'X' || :`. Scoped
# to shipped and executable shell (plugins, scripts, .githooks, tests/run-all.sh, tests/lib), not the check-*.sh
# fixtures; whole-line comments, here-strings (`<<<`) and an arithmetic shift (`$((1 << n))`: no paren may sit between
# the `$(` and the `<<`) are not flagged. Assembled from fragments.
frag1="\\\$\\("; frag2="[^()]*<<";frag3="-?[[:space:]]*[\"']?[A-Za-z_]"; pattern_hdoc="${frag1}${frag2}${frag3}"
hdoc_in_scope() {
    case "$1" in
        "$repo_root"/plugins/*.sh|"$repo_root"/plugins/*/lib/gh-shim/*|"$repo_root"/scripts/*.sh|"$repo_root"/.githooks/*|"$repo_root"/tests/run-all.sh|"$repo_root"/tests/lib/*.sh) return 0 ;;
    esac
    return 1
}
hdoc_hits() { sed 's/^[[:space:]]*#.*$//' "$1" | grep -nE "$pattern_hdoc"; }

# An array declared with no value (`local -a out`, or a bare name on a multi-name `-a` line): bash 3.2 makes it a set,
# empty array, but bash 5 leaves it unset, so under `set -u` the first `${#out[@]}` or `out[${#out[@]}]=` is an
# unbound-variable error that abandons the whole top-level command and lets the script carry on. In the pre-PR hook
# that skipped the backslash-newline join and let a create through ungated on bash 5 alone. Every name on the line
# needs its own `=()` (or another value). Scoped to the dev-loop plugin's shipped shell; the awk program is below.
arrdecl_in_scope() {
    case "$1" in
        "$repo_root"/plugins/maxine-agents/*.sh|"$repo_root"/plugins/maxine-agents/lib/gh-shim/*) return 0 ;;
    esac
    return 1
}
arrdecl_hits() { sed 's/#.*$//' "$1" | awk -v kw="${word_local}|${word_declare}" "$awk_arrdecl"; }

# A mktemp template with characters after its X's (`a.XXXXXX.log`): BSD mktemp replaces only trailing X's, so every run
# asks for the same literal path, and two runs at once, or a leftover file, make it fail. Scoped to shipped shell.
frag1="mk"; frag2="temp"; word_mkt="${frag1}${frag2}"
pattern_mktsuffix="(^|[^[:alnum:]_-])${word_mkt}[[:space:]][^;|&]*XXX+[\"']?[^]X\"'[:space:])};|&<>\`]"
mktsuffix_hits() { sed -E 's/(^|[[:space:]])#.*$//' "$1" | grep -nE "$pattern_mktsuffix"; }

# report_hits <file> <description> <grep -n output, possibly multi-line>
# Iterates hit lines via a heredoc (not a stdin-sharing pipe) — the house
# convention already used by tests/check-defaults-complete.sh for exactly
# this "line-iterate a captured multi-line var" case, keeping this loop
# stdin-safe regardless of what runs around it.
report_hits() {
    local f="$1" desc="$2" hits="$3" hitline lineno
    [ -z "$hits" ] && return 0
    fail=1
    while IFS= read -r hitline; do
        [ -z "$hitline" ] && continue
        fail_count=$((fail_count + 1))
        lineno="${hitline%%:*}"
        echo "check-bash32-safety: FAIL — $f:$lineno — $desc" >&2
    done <<EOF
$hits
EOF
}

check_file() {
    local f="$1" stripped stripped_fullline
    scanned=$((scanned + 1))
    stripped=$(sed 's/#.*$//' "$f")
    # The prefix-strip rule below looks for a "#" INSIDE an expansion, which
    # the trailing-comment strip above would erase -- so that one rule scans
    # a variant with only whole-line comments removed.
    stripped_fullline=$(sed 's/^[[:space:]]*#.*$//' "$f")

    report_hits "$f" "${word_declare}/${word_local} -A (bash 4+ associative array)" \
        "$(printf '%s\n' "$stripped" | grep -nE "$pattern_assoc")"

    report_hits "$f" "${word_mapfile} (bash 4+ builtin)" \
        "$(printf '%s\n' "$stripped" | grep -nEw "$word_mapfile")"

    report_hits "$f" "${word_readarray} (bash 4+ builtin)" \
        "$(printf '%s\n' "$stripped" | grep -nEw "$word_readarray")"

    report_hits "$f" "uppercase parameter expansion (bash 4+)" \
        "$(printf '%s\n' "$stripped" | grep -nE "$pattern_upper")"

    report_hits "$f" "lowercase parameter expansion (bash 4+)" \
        "$(printf '%s\n' "$stripped" | grep -nE "$pattern_lower")"

    report_hits "$f" "negative array index subscript (bash 4+)" \
        "$(printf '%s\n' "$stripped" | grep -nE "$pattern_negidx")"

    report_hits "$f" "case fallthrough terminator (bash 4+/ksh)" \
        "$(printf '%s\n' "$stripped" | grep -nF "$word_fallthrough")"

    report_hits "$f" "temporary PATH= prefix on ${word_command} -v / ${word_type} (bash 3.2 answers from the command hash; use devloop_path_has_tool from tests/lib/no-tool-path.sh)" \
        "$(printf '%s\n' "$stripped" | grep -nE "$pattern_pathhash")"

    if hdoc_in_scope "$f"; then
        report_hits "$f" "a heredoc opened inside a \$( ... ) on the same line (bash 3.2 scans its body for quotes and parens; use IFS= read -r -d '' VAR <<'X' || :)" \
            "$(hdoc_hits "$f")"
    fi

    report_hits "$f" "IFS set to a \\001/\\177 control byte (bash 3.2 never splits on its internal quoting bytes; use \\037)" \
        "$(printf '%s\n' "$stripped" | grep -nE "$pattern_ifsctl")"

    if arrdecl_in_scope "$f"; then
        report_hits "$f" "an array declared with no value (bash 5 leaves it unset: a length read or an append under set -u aborts the command; give each name =())" \
            "$(arrdecl_hits "$f")"
    fi

    case "$f" in
        "$repo_root"/plugins/*)
            report_hits "$f" "a ${word_mkt} template with characters after its X's (macOS replaces only trailing X's, so every run gets the same path; end it in X's and add a suffix by rename)" \
                "$(mktsuffix_hits "$f")" ;;
    esac

    # Unbalanced case arms inside a multi-line $( ... ): bash 3.2 delimits a
    # command substitution by COUNTING PARENS (grammar-aware parse_comsub
    # arrived in 4.0), so an ordinary `pattern)` arm closes the substitution
    # early and its `;;` lands outside -- "syntax error near unexpected
    # token ;;" on the arm line, whatever the body says (LOOP74: three real
    # macOS runs to pin down). The POSIX balanced form `(pattern)` keeps the
    # count straight. Tracked per file: a line opening a $( that stays open
    # (more "(" than ")") starts a block; inside it, after a `case`, an arm
    # line whose first non-blank char is not "(" is flagged. Whole-line
    # comments are already stripped from the scanned text. Backslash-escaped
    # parens/dollars (`\(`, `\)`, `\$` -- regex literals) are dropped before
    # counting: an escaped `\(` is not a paren bash counts, and LOOP69's lane
    # found it leaking a phantom open depth for the rest of a file.
    report_hits "$f" "unbalanced 'pattern)' case arm inside a \$( ... ) -- bash 3.2 ends the substitution at that paren; use '(pattern)'" \
        "$(printf '%s\n' "$stripped_fullline" | awk "$awk_case_arms")"
}

# The case-arm scanner's awk program lives in a top-level variable, NOT
# inline inside the $( ... ) above: its regexes carry bare parens and a
# "$(" literal, and bash 3.2's paren-counting comsub parser (the very hazard
# this rule hunts) aborted on it with "bad substitution" at the first file --
# the loop died, the tail still printed "ok (1 script(s) scanned)", and the
# whole check was a silent no-op on macOS while Linux/bash 5 stayed green.
awk_case_arms='
    { line=$0; gsub(/\\[()$]/,"",line); o=gsub(/\(/,"(",line); c=gsub(/\)/,")",line) }
    depth>0 && incase && $0 ~ /^[[:space:]]*[^()#[:space:]][^()]*\)([[:space:]]|$)/ { print NR": "$0 }
    depth>0 && $0 ~ /^[[:space:]]*case[[:space:]]/ { incase=1 }
    depth>0 && $0 ~ /^[[:space:]]*esac([[:space:]]|$)/ { incase=0 }
    { if (index(line,"$(")>0 || depth>0) { depth+=o-c; if (depth<0) depth=0; if (depth==0) incase=0 } }
'

# The no-value array scanner: after each declaration word with an option group holding "a", the words up to the
# command's end are read with every =(...) value folded to one word; a bare name among them is a hit (one per line).
awk_arrdecl='
    {
        line=$0; hit=0
        while (!hit && match(line, "(^|[;&|({[:space:]])(" kw ")[[:space:]]+-")) {
            rest=substr(line, RSTART+RLENGTH-1); line=substr(line, RSTART+RLENGTH)
            if (match(rest, /[;&|]/)) rest=substr(rest, 1, RSTART-1)
            gsub(/=\([^)]*\)/, "=V", rest)
            n=split(rest, w, /[[:space:]]+/); arr=0
            for (i=1; i<=n; i++) {
                t=w[i]; if (t=="") continue
                if (t ~ /^-/) { if (t ~ /^-[A-Za-z]*a/) arr=1; continue }
                if (!arr) break
                if (t ~ /^[A-Za-z_][A-Za-z0-9_]*$/) { hit=1; break }
            }
        }
        if (hit) print NR": "$0
    }
'

files=$(find "$repo_root/plugins" "$repo_root/tests" "$repo_root/scripts" "$repo_root/.githooks" -type f \( -name '*.sh' -o -path '*/plugins/*/lib/gh-shim/*' -o \( -path '*/.githooks/*' ! -name '*.md' \) \) 2>/dev/null | LC_ALL=C sort)
# Counted up front, outside the loop: an abort ends the loop itself.
expected=$(printf '%s\n' "$files" | grep -c .)

for f in $files; do
    [ -f "$f" ] || continue
    check_file "$f"
done

# The heredoc rule proves itself on fixtures (written with printf, so this file holds no hazard): the two same-line forms
# are flagged; the read form, a whole-line comment, a here-string and two arithmetic shifts are not.
hd_tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-bash32-hdoc.XXXXXX") || exit 1
q="'"; d="\$"
printf '%s\n' "x=${d}(cat <<${q}X${q}" "it${q}s here" 'X' ')' "y=${d}( awk -f - <<X" 'X' ')' > "${hd_tmp:?}/bad.sh"
printf '%s\n' "IFS= read -r -d ${q}${q} x <<${q}X${q} || :" 'X' "# z=${d}(cat <<${q}X${q}" "w=${d}(cat <<< \"${d}v\")" "mask=${d}((1 << bits))" "n=${d}(( flags<<shift ))" > "${hd_tmp:?}/good.sh"
n_bad=$(hdoc_hits "$hd_tmp/bad.sh" | grep -c .); n_good=$(hdoc_hits "$hd_tmp/good.sh" | grep -c .)
rm -rf "${hd_tmp:?}"
if [ "$n_bad" -ne 2 ] || [ "$n_good" -ne 0 ]; then
    fail=1; fail_count=$((fail_count + 1))
    echo "check-bash32-safety: FAIL — the heredoc rule flagged $n_bad of 2 hazard lines and $n_good of 0 safe ones on its fixtures" >&2
fi

# The no-value array rule on its fixtures: a lone name and a bare name after a valued one are flagged; valued names
# (one or several, empty or not, with other options or after a semicolon), a scalar, an -A line and a comment are not.
ad_tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-bash32-arrdecl.XXXXXX") || exit 1
L="$word_local"; D="$word_declare"
printf '%s\n' 'f() {' "    $L -a out" "    $L -a K=() A V=()" '}' > "${ad_tmp:?}/bad.sh"
printf '%s\n' 'f() {' "    $L -a out=()" "    $L -a K=() A=() V=()" "    $L -a x=(one two) y=()" "    $D -ga g=()" \
    "    n=0; $L -a z=(); $L s" "    $L n" "    $L -A m" "    # $L -a c" '}' > "${ad_tmp:?}/good.sh"
n_bad=$(arrdecl_hits "$ad_tmp/bad.sh" | grep -c .); n_good=$(arrdecl_hits "$ad_tmp/good.sh" | grep -c .)
rm -rf "${ad_tmp:?}"
if [ "$n_bad" -ne 2 ] || [ "$n_good" -ne 0 ]; then
    fail=1; fail_count=$((fail_count + 1))
    echo "check-bash32-safety: FAIL — the no-value array rule flagged $n_bad of 2 hazard lines and $n_good of 0 safe ones on its fixtures" >&2
fi

# The template rule on its fixtures: a suffix inside the quotes, after them, after -t, or from a variable is flagged; a
# trailing-X template (quoted, bare, -d with a path after the substitution) and both kinds of comment are not.
mt_tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-bash32-mktsuffix.XXXXXX") || exit 1
M="$word_mkt"
printf '%s\n' "a=${d}($M \"${d}t/a.XXXXXX.log\") || exit 0" "b=${d}($M ${d}t/b-XXXXXX\"${d}ext\")" "c=${d}($M -t c-XXXXXX.md)" \
    "e=${d}($M \"${d}{t#x}/e.XXXXXX${d}ext\")" > "${mt_tmp:?}/bad.sh"
printf '%s\n' "a=${d}($M \"${d}t/a.XXXXXX\" 2>/dev/null) || exit 0" "b=${d}($M ${d}t/b-XXXXXX)" "c=${d}($M -d \"${d}t/c.XXXXXX\")/c.html" \
    "# $M \"${d}t/a.XXXXXX.log\"" "e=${d}($M \"${d}t/e.XXXXXX\") # not e.XXXXXX.log" > "${mt_tmp:?}/good.sh"
n_bad=$(mktsuffix_hits "$mt_tmp/bad.sh" | grep -c .); n_good=$(mktsuffix_hits "$mt_tmp/good.sh" | grep -c .)
rm -rf "${mt_tmp:?}"
if [ "$n_bad" -ne 4 ] || [ "$n_good" -ne 0 ]; then
    fail=1; fail_count=$((fail_count + 1))
    echo "check-bash32-safety: FAIL — the template rule flagged $n_bad of 4 hazard lines and $n_good of 0 safe ones on its fixtures" >&2
fi

# Coverage guard: a shell-level abort inside check_file (as above) ends the
# loop early without tripping `fail` -- never report ok on a partial scan.
if [ "$scanned" -ne "$expected" ] || [ "$scanned" -eq 0 ]; then
    echo "check-bash32-safety: FAILED — scanned $scanned of $expected script(s); the scan aborted early (a bash 3.2 parse error above?)" >&2
    exit 1
fi

if [ "$fail" -eq 0 ]; then
    echo "check-bash32-safety: ok ($scanned script(s) scanned)"
    exit 0
fi
echo "check-bash32-safety: FAILED — bash 4+ construct(s) found: $fail_count hit(s) across $scanned script(s) scanned (see FAIL lines above)." >&2
exit 1
