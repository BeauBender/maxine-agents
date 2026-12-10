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
hook="$repo_root/plugins/dev-loop/hooks/check-pre-pr.sh"
lib="$repo_root/plugins/dev-loop/lib"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-pre-pr-extract.XXXXXX") || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
fail=0
report() { if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi; }

fns="_cpp_bn _cpp_bn_c _cpp_unesc _cpp_data_cw _cpp_seg_reset _cpp_hid_reset _cpp_hid_step _cpp_seg_step _cpp_shell_var"
: > "$tmp/fns.sh"
for f in $fns; do
    awk -v f="$f" '$0 ~ "^" f "\\(\\) \\{" { p = 1 } p { print } p && /^}/ { exit }' "$hook" >> "$tmp/fns.sh"
    grep -q "^$f() {" "$tmp/fns.sh" || report "the hook defines $f" 1
done

grep '^_CPP_SAFE=' "$hook" >> "$tmp/fns.sh"
grep -q '^_CPP_SAFE=' "$tmp/fns.sh" || report "the hook defines _CPP_SAFE" 1

# one command -> "ncmd nment head base rbad" from a subshell holding only the lib and its helpers
read_cmd() {
    (
        . "$lib/jurisdiction.sh"
        . "$tmp/fns.sh"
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

[ "$fail" -eq 0 ] || { echo "check-pre-pr-extract: $fail failed" >&2; exit 1; }
echo "check-pre-pr-extract: ok"
