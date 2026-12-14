#!/bin/bash
# tests/check-pre-pr-extract.sh -- selftest of lib/pre-pr-extract.sh, the REST create reader the pre-PR hook sources.
# Each case lexes one command with _jur_lex, feeds its records to _cpp_api_word / _cpp_api_end exactly as the hook's
# main loop does, and reads the verdict from _ca_ncmd (a top-level create), _ca_nment (a create behind an unread
# word) and _ca_head / _ca_base / _ca_rbad. The string readers (_cpp_api_str, _cpp_api_body, _cpp_api_sub, and through
# them _cpp_api_lines / _cpp_api_span) are driven directly on one string and judged by their return code (0 = a create).
# The hook is never sourced (it would run); the helpers the lib calls are read out of it by name.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
hook="$repo_root/plugins/maxine-agents/hooks/check-pre-pr.sh"
lib="$repo_root/plugins/maxine-agents/lib"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-pre-pr-extract.XXXXXX") || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
fail=0
report() { if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi; }

# (the helpers those call, down to _cpp_lockind, so a word over 1 KB runs what the hook runs)
fns="_cpp_bn _cpp_bn_c _cpp_unesc _cpp_unesc_c _cpp_dl1 _cpp_dq _cpp_subl _cpp_del1 _cpp_del1_cut _cpp_del1_cutb
_cpp_del1_cutu _cpp_del1_mb _cpp_del1_bytes _cpp_lockind _cpp_conv _cpp_c_slice _cpp_c_lastb _cpp_c_strip _cpp_c_units
_cpp_c_bytes _cpp_data_cw _cpp_seg_reset _cpp_hid_reset _cpp_hid_step _cpp_seg_step _cpp_shell_var"
: > "$tmp/fns.sh"
for f in $fns; do
    # a one-line function ends on its own first line
    awk -v f="$f" '$0 ~ "^" f "\\(\\) \\{" { p = 1; print; if ($0 ~ /; }$/) exit; next } p { print } p && /^}/ { exit }' "$hook" >> "$tmp/fns.sh"
    grep -q "^$f() {" "$tmp/fns.sh" || report "the hook defines $f" 1
done

grep '^_CPP_SAFE=' "$hook" >> "$tmp/fns.sh"
grep -q '^_CPP_SAFE=' "$tmp/fns.sh" || report "the hook defines _CPP_SAFE" 1
grep '^_CPP_BNL=' "$hook" >> "$tmp/fns.sh"
grep -q '^_CPP_BNL=' "$tmp/fns.sh" || report "the hook defines _CPP_BNL" 1

# one command -> "ncmd nment head base rbad" from a subshell holding only the lib and its helpers
read_cmd() {
    (
        . "$lib/jurisdiction.sh"
        . "$tmp/fns.sh"
        # shellcheck source=../plugins/maxine-agents/lib/pre-pr-extract.sh
        . "$lib/pre-pr-extract.sh"
        recs=$(_jur_lex "$1") || { echo "lexfail"; exit 0; }
        _cpp_api_reset
        while IFS=$'\t' read -r k a v; do
            case "$k" in o) _cpp_api_end ;; w) _cpp_api_word "$a" "$v" ;; esac
        done <<RECS
$recs
RECS
        echo "$_ca_ncmd $_ca_nment ${_ca_head:--} ${_ca_base:--} ${_ca_rbad:+bad}"
    )
}

# <reader> <text> -> "create" when the string reader returns 0, "none" otherwise
read_str() {
    (
        . "$lib/jurisdiction.sh"
        . "$tmp/fns.sh"
        . "$lib/pre-pr-extract.sh"
        _cpp_api_reset
        if "$1" "$2"; then echo create; else echo none; fi
    )
}
expect_str() { # <label> <reader> <text> <create|none>
    got=$(read_str "$2" "$3")
    if [ "$got" = "$4" ]; then report "$1" 0; else echo "  got: '$got' want: '$4'" >&2; report "$1" 1; fi
}

expect() { # <label> <command> <expected "ncmd nment head base rbad">
    got=$(read_cmd "$2")
    if [ "$got" = "$3" ]; then report "$1" 0; else echo "  got: '$got' want: '$3'" >&2; report "$1" 1; fi
}

expect "POST to repos/o/r/pulls is a create, head and base read" \
    'gh api -X POST repos/o/r/pulls -f head=feat -f base=main -f title=t' "1 0 feat main "
expect "a field with no method is a POST create" \
    'gh api repos/o/r/pulls -f head=feat -f base=main' "1 0 feat main "
expect "a GET of repos/o/r/pulls is not a create" \
    'gh api repos/o/r/pulls' "0 0 - - "
expect "a POST to repos/o/r/issues is not a create" \
    'gh api -X POST repos/o/r/issues -f title=t' "0 0 - - "
expect "a POST to pulls/<n>/comments is not a create" \
    'gh api -X POST repos/o/r/pulls/7/comments -f body=x' "0 0 - - "
expect "a quoted endpoint and method are still a create" \
    "gh api -X 'POST' \"repos/o/r/pulls\" -f 'head=feat' -f base=main" "1 0 feat main "
expect "a head that is an expansion is a create whose head cannot be told" \
    'gh api -X POST repos/o/r/pulls -f head=$B -f base=main' "1 0 \$B main bad"
expect "a create behind xargs is counted as one the gate cannot place" \
    'xargs gh api -X POST repos/o/r/pulls -f head=a -f base=b' "0 1 - - "
expect "echoed text is data, not a create" \
    'echo gh api -X POST repos/o/r/pulls' "0 0 - - "
# a quoted word over 1 KB holding a backslash is decoded and de-quoted in pieces; every helper that reaches is copied,
# so the run prints no error
long=$(LC_ALL=C awk 'BEGIN { for (i = 0; i < 1100; i++) printf "a" }')
got=$(read_cmd "gh api -X POST repos/o/r/pulls -f head=feat -f base=main -f \"title=${long}\\\\n\"" 2>"$tmp/err")
if [ "$got" = "1 0 feat main " ] && [ ! -s "$tmp/err" ]; then r=0; else r=1; echo "  got: '$got'; stderr: $(head -c 200 "$tmp/err")" >&2; fi
report "a create with a quoted 1100-character title is read, with no error from a missing helper" "$r"

# the string readers: the text a shell runs from a -c string, a heredoc body, a $( ) span
expect_str "a -c string holding a POST create is a create" _cpp_api_str \
    'gh api -X POST repos/o/r/pulls -f head=feat -f base=main' create
expect_str "a -c string holding a GET is not a create" _cpp_api_str 'gh api repos/o/r/pulls' none
expect_str "a heredoc body that POSTs with --input is a create" _cpp_api_body \
    'gh api -X POST repos/o/r/pulls --input -' create
expect_str "a heredoc body with no create is not one" _cpp_api_body 'echo hi' none
expect_str "a \$( ) span running a POST create is a create" _cpp_api_sub \
    'x=$(gh api -X POST repos/o/r/pulls -f head=a -f base=b)' create
expect_str "a \$( ) span that only GETs is not a create" _cpp_api_sub \
    'x=$(gh api repos/o/r/pulls --jq length)' none
expect_str "a heredoc body the lexer cannot read (a case arm) that POSTs is a create" _cpp_api_body \
    "case \$x in (a) gh api -X POST repos/o/r/pulls --input - ;; esac" create
expect_str "a heredoc body the lexer cannot read (a case arm) that only GETs is not a create" _cpp_api_body \
    "case \$x in (a) gh api repos/o/r/pulls --jq length ;; esac" none

# The bounded text helpers against the whole-text expressions they stand for, byte for byte, in locales where byte
# 0x5C can be the second byte of a character (bash then reads it as part of that character, not as a backslash), and
# in UTF-8 and C. Each text is a pad, a lead byte, 0x5C, one of n / newline / backquote / $, and a tail with or
# without a real backslash, at 9 and 1100 characters (over the helpers' 1 KB switch).
cat > "$tmp/loc.sh" <<'LOCEOF'
. "$1"; . "$2"
lead=$(printf "\\$3"); nl=$'\n'; bad=""; k=0; d=0
long=$(printf '%1092s' ''); long=${long// /a}
m_unesc() { local s="$1" so=$'\001'; s=${s//"\\\\"/$so}; s=${s//"\\n"/$'\n'}; s=${s//"\\t"/$'\t'}; m=${s//"$so"/"\\"}; }
m_dq() { case "$1" in *\\*) m=${1//"$_CPP_BNL"/} ;; *) m=$1 ;; esac; m=${m//\'/}; m=${m//\"/}; m=${m//\\/}; }
same() {
    k=$((k + 1)); [ "$2" != "$3" ] || return 0
    d=$((d + 1)); case " $bad " in *" $1 "*) ;; *) bad="$bad $1" ;; esac
}
for pad in a "$long"; do
    for f in n "$nl" '`' '$'; do
        for tail in "z'\"\\nq" "z'\"qqq"; do
            t="$pad$lead\\$f$tail"
            _cpp_unesc "$t"; m_unesc "$t"; same _cpp_unesc "$_cpp_u" "$m"
            _cpp_unesc_c "$t"; same _cpp_unesc_c "$_cpp_u" "$m"
            _cpp_subl '\`' "" "$t"; m=${t//\\\`/}; same _cpp_subl "$_cpp_sl" "$m"
            _cpp_subl '\$' "" "$t"; m=${t//\\\$/}; same _cpp_subl "$_cpp_sl" "$m"
            _cpp_subl "$_CPP_BNL" "" "$t"; m=${t//"$_CPP_BNL"/}; same _cpp_subl "$_cpp_sl" "$m"
            _cpp_dq "$t"; m_dq "$t"; same _cpp_dq "$_cpp_d1" "$m"
            _cpp_dl1 "'" "$t"; m=${t//\'/}; same _cpp_dl1 "$_cpp_d1" "$m"
            _cpp_dl1 '"' "$t"; m=${t//\"/}; same _cpp_dl1 "$_cpp_d1" "$m"
            _cpp_dl1 '\\' "$t"; m=${t//\\/}; same _cpp_dl1 "$_cpp_d1" "$m"
            _devloop_nl_semi "$t"; m=${t//"$nl"/;}; same _devloop_nl_semi "$_dl_norm" "$m"
        done
    done
done
echo "$k cases, $d differ${bad:+ (in$bad)}"
LOCEOF
have=$(locale -a 2>/dev/null)
for lc in ja_JP.SJIS:203 zh_TW.Big5:245 zh_CN.GBK:201 en_US.UTF-8:203 C:203; do
    L=${lc%:*}
    case "$L" in C) ;; *) case "$have" in *"$L"*) ;; *) echo "ok - skipped: no $L locale (locale -a)"; continue ;; esac ;; esac
    got=$(LC_ALL="$L" /bin/bash "$tmp/loc.sh" "$tmp/fns.sh" "$lib/command-shape.sh" "${lc#*:}" 2>&1)
    case "$got" in [0-9]*" cases, 0 differ") r=0 ;; *) r=1 ;; esac
    report "LC_ALL=$L: the bounded text helpers give the whole-text result ($got)" "$r"
done

[ "$fail" -eq 0 ] || { echo "check-pre-pr-extract: $fail failed" >&2; exit 1; }
echo "check-pre-pr-extract: ok"
