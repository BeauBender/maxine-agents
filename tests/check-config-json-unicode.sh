#!/bin/bash
# tests/check-config-json-unicode.sh -- selftest for the no-jq JSON reader's \uXXXX decoding
# (LOOP258, #454). lib/config.sh's _devloop_getpath uses jq when it is on PATH and falls back to the
# awk reader lib/devloop-json.awk when not. The awk reader used to reject (or, for a hook payload, lose)
# any string carrying a \uXXXX escape, while jq decodes it. This check runs _devloop_getpath with NO jq
# on PATH (tests/lib/no-tool-path.sh) over escaped payloads and asserts the exact bytes:
#   - U+0000 is dropped; U+001B is ESC; U+00E9 / U+20AC are 2- / 3-byte UTF-8;
#   - a surrogate pair is the 4-byte UTF-8 of the astral character;
#   - a lone surrogate (high alone, high + non-low, low alone) is U+FFFD;
#   - the other escapes (\n \t \" \\ \/ \b \f \r) still decode, mixed with \u ones;
#   - a malformed \u (fewer than 4 hex digits) is a loud failure, not a silent empty.
# Where jq is installed the awk output is also compared with jq's for the same input, NUL removed.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd) || exit 1
repo_root=$(cd "${script_dir:?}/.." && pwd) || exit 1
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/no-tool-path.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-config-json-unicode.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# The shadow list lives outside $tmp (the libs may run before $tmp exists); set after
# hermetic-git.sh, which scrubs inherited MAXINE_AGENTS_* vars.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

CONFIG_LIB="$repo_root/plugins/maxine-agents/lib/config.sh"
export CONFIG_LIB

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

nojq=$(devloop_path_sans_tool jq)
if devloop_path_has_tool "$nojq" jq; then
    echo "${0##*/}: could not build a jq-free PATH" >&2
    exit 1
fi
devloop_path_has_tool "$nojq" awk || { echo "${0##*/}: no awk on the jq-free PATH" >&2; exit 1; }
has_jq=0
command -v jq >/dev/null 2>&1 && has_jq=1

# getpath_nojq <json-file> <out-file>: _devloop_getpath "a" with jq absent; the rc is printed.
getpath_nojq() {
    PATH="$nojq" /bin/bash -c '. "$CONFIG_LIB" && _devloop_has_jq && exit 99; _devloop_getpath "$(cat "$1")" a > "$2"' _ "$1" "$2"
}

# row <label> <json> <expected-printf-format>: the reader's bytes must equal the expectation
# (the reader prints one trailing newline).
n=0
row() {
    n=$((n + 1))
    printf '%s' "$2" > "${tmp:?}/in$n.json"
    printf "$3"'\n' > "${tmp:?}/want$n"
    getpath_nojq "${tmp:?}/in$n.json" "${tmp:?}/got$n"
    rc=$?
    if [ "$rc" -eq 0 ] && cmp -s "${tmp:?}/want$n" "${tmp:?}/got$n"; then
        report "no-jq reader: $1" 0
    else
        report "no-jq reader: $1 (rc=$rc, want $(od -An -c "${tmp:?}/want$n" | tr -s ' ' | tr -d '\n'), got $(od -An -c "${tmp:?}/got$n" 2>/dev/null | tr -s ' ' | tr -d '\n'))" 1
    fi
    if [ "$has_jq" -eq 1 ]; then
        # jq 1.7 rejects a high surrogate not followed by a low one (newer jq: U+FFFD); the
        # comparison only makes sense where this jq accepts the input at all.
        if jq -r .a "${tmp:?}/in$n.json" > "${tmp:?}/jq$n.raw" 2>/dev/null; then
            tr -d '\000' < "${tmp:?}/jq$n.raw" > "${tmp:?}/jq$n"
            if cmp -s "${tmp:?}/jq$n" "${tmp:?}/got$n"; then
                report "no-jq reader matches jq (NUL removed): $1" 0
            else
                report "no-jq reader matches jq (NUL removed): $1" 1
            fi
        else
            echo "skip - jq rejects this input, no comparison: $1"
        fi
    fi
}

row 'u0000 is dropped' '{"a":"x\u0000y"}' 'xy'
row 'u001b gives ESC' '{"a":"[\u001b[31mred"}' '[\033[31mred'
row 'u00e9 gives 2-byte e-acute' '{"a":"caf\u00e9"}' 'caf\303\251'
row 'u20ac gives 3-byte euro' '{"a":"\u20ac5"}' '\342\202\2545'
row 'uppercase hex digits' '{"a":"\u00E9\u20AC"}' '\303\251\342\202\254'
row 'u007f and u0080 edges' '{"a":"\u007f|\u0080|\u07ff|\u0800"}' '\177|\302\200|\337\277|\340\240\200'
row 'surrogate pair gives 4-byte emoji' '{"a":"\ud83d\ude00"}' '\360\237\230\200'
row 'surrogate pair, upper-case hex' '{"a":"<\uD83D\uDE00>"}' '<\360\237\230\200>'
row 'highest pair gives U+10FFFF' '{"a":"\udbff\udfff"}' '\364\217\277\277'
row 'lone high surrogate gives U+FFFD' '{"a":"a\ud83db"}' 'a\357\277\275b'
row 'high surrogate then a plain u escape' '{"a":"\ud83d\u0041"}' '\357\277\275A'
row 'two high surrogates in a row' '{"a":"\ud83d\ud83d\ude00"}' '\357\277\275\360\237\230\200'
row 'high surrogate at end of string' '{"a":"z\ud83d"}' 'z\357\277\275'
row 'lone low surrogate gives U+FFFD' '{"a":"\ude00x"}' '\357\277\275x'
row 'u escapes mixed with n and quote escapes' '{"a":"l1\nl2\t\"q\"\u001b\\\\ \/ \u00e9\r\b\f"}' 'l1\nl2\t"q"\033\\\\ / \303\251\r\b\f'
row 'escaped backslash before u is literal' '{"a":"\\u0041"}' '\\u0041'
row 'literal UTF-8 input passes through' "{\"a\":\"caf$(printf '\303\251 \342\202\254')\"}" 'caf\303\251 \342\202\254'

# The payload shape the hook readers see: a nested key, a command with an escape sequence.
printf '%s' '{"tool_input":{"command":"echo \u001b[0m > $TMPDIR/x \u0000\u00e9"},"other":"é"}' > "${tmp:?}/hook.json"
PATH="$nojq" /bin/bash -c '. "$CONFIG_LIB" && _devloop_getpath "$(cat "$1")" tool_input.command > "$2"' _ "${tmp:?}/hook.json" "${tmp:?}/hook.got"
printf 'echo \033[0m > $TMPDIR/x \303\251\n' > "${tmp:?}/hook.want"
cmp -s "${tmp:?}/hook.want" "${tmp:?}/hook.got" && report "no-jq reader: nested hook-payload command" 0 || report "no-jq reader: nested hook-payload command" 1

# A malformed \u is a loud failure (stderr diagnostic, nothing on stdout), never a silent empty success.
printf '%s' '{"a":"\u12"}' > "${tmp:?}/bad.json"
PATH="$nojq" /bin/bash -c '. "$CONFIG_LIB" && awk -v key=a -v mode=getpath -f "$(_devloop_awk_json_path)" < "$1" > "$2" 2> "$3"' _ "${tmp:?}/bad.json" "${tmp:?}/bad.out" "${tmp:?}/bad.err"
rc=$?
if [ "$rc" -eq 2 ] && [ ! -s "${tmp:?}/bad.out" ] && grep -q 'invalid .u escape' "${tmp:?}/bad.err"; then
    report "malformed u escape fails loudly (rc 2, diagnostic)" 0
else
    report "malformed u escape fails loudly (rc=$rc)" 1
fi

# Guard: the rows above must carry real backslash-u escapes. An editor or tool that turns an escape into
# the character it names would leave every row passing while the decoder goes untested (LOOP258 review).
bs=$(printf '\134')
for tok in 'u00e9' 'u20ac' 'u00E9\u20AC' 'ud83d\ude00' 'uD83D\uDE00' 'udbff\udfff' 'u07ff' 'u0800'; do
    grep -qF "${bs}${tok}" "$0" || report "row escape ${tok} is present as a backslash escape" 1
done

if [ "$fail" -eq 0 ]; then
    echo "check-config-json-unicode: ok ($n payloads, jq comparison: $([ "$has_jq" -eq 1 ] && echo on || echo skipped))"
    exit 0
fi
echo "check-config-json-unicode: $fail check(s) failed" >&2
exit 1
