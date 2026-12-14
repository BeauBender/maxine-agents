#!/bin/bash
# tests/check-prepr-fastpaths.sh -- the bounded-time helpers of hooks/check-pre-pr.sh and lib/jurisdiction.sh give
# exactly what the slow forms they replace give (LOOP335). Each is a differential against bash's (or awk's) own result
# on a fixed table, in en_US.UTF-8 (when the host has it) and in C:
#   1. _cpp_del1 <pattern> <text> == ${text//<pattern>/} for the seven patterns the hook passes, over ASCII text, valid
#      multibyte text (é, NBSP, an em space, CJK, an emoji next to every pattern character), invalid bytes (0x80, 0xFF,
#      a lone lead byte, a truncated sequence, an overlong form, a surrogate) at the start, middle and end, and texts
#      over 32 bytes so the piece cuts, the not-converting part and the byte-mode tail all run;
#   2. _cpp_bn <word> == ${word##*/}, including words over 1024 bytes with slashes (the sliced branch) and multibyte ones;
#   3. _jur_lex <ascii command> (lexed with LC_ALL=C) == the lexer in the caller's locale.
# The functions are read out of the hook by name (the hook itself is never sourced: it would run). The reference side
# is bash's own slow expansion, so the table keeps the non-ASCII texts short.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
hook="$repo_root/plugins/maxine-agents/hooks/check-pre-pr.sh"
lib="$repo_root/plugins/maxine-agents/lib"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-prepr-fastpaths.XXXXXX") || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
nlc='
'
fail=0
report() { if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi; }

if ! command -v perl >/dev/null 2>&1; then echo "ok - skipped: no perl (the table is generated with it)"; echo "check-prepr-fastpaths: ok"; exit 0; fi

# the helpers, by name, from the hook
fns="_cpp_lockind _cpp_del1_cut _cpp_del1_cutb _cpp_del1_cutu _cpp_c_slice _cpp_c_lastb _cpp_c_strip _cpp_c_units _cpp_c_bytes _cpp_conv _cpp_del1_mb _cpp_del1 _cpp_del1_bytes _cpp_bn _cpp_bn_c"
: > "$tmp/fns.sh"
for f in $fns; do
    awk -v f="$f" '$0 ~ "^" f "\\(\\) \\{" { p = 1 } p { print } p && /^}/ { exit } p && /\}$/ && $0 ~ "^" f "\\(\\)" { exit }' "$hook" >> "$tmp/fns.sh"
    grep -q "^$f() {" "$tmp/fns.sh" || { report "the hook defines $f" 1; }
done

# the table: hex texts, fixed seed. Units are ASCII pattern characters, valid multibyte characters and invalid bytes.
cat > "$tmp/gen.pl" <<'GEN'
my ($n, $seed) = @ARGV; srand($seed);
my @asc = ("a","Z","9"," ","\t",";","|","&","=","\x27","\"","\$","`","(",")","{","}","[","]","*","?","!","~","\\","-","/","x","\n");
my @mb = ("\xc3\xa9","\xc2\xa0","\xe2\x80\x83","\xd0\x96","\xe4\xb8\xad","\xf0\x9f\x98\x80","\xe2\x82\xac");
my @bad = ("\x80","\xbf","\xff","\xfe","\xc3","\xe2\x82","\xf0\x9f","\xed\xa0\x80","\xc0\xaf","\xc3\xa9\xa9");
# every pattern character next to every multibyte character, both orders
for my $a (@asc) { for my $m (@mb) { print unpack("H*", "$a$m$a"), "\n"; } }
for my $k (1..$n) {
    my $len = 2 + int(rand(70)); my $s = ""; my $mode = $k % 4;
    for (1..$len) { my $r = rand();
        if ($mode == 0) { $s .= $r < 0.6 ? $asc[int rand @asc] : ($r < 0.92 ? $mb[int rand @mb] : $bad[int rand @bad]) }
        elsif ($mode == 1) { $s .= $r < 0.15 ? $asc[int rand @asc] : $mb[int rand @mb] }
        elsif ($mode == 2) { $s .= $r < 0.5 ? $mb[int rand @mb] : $asc[int rand @asc] }
        else { $s .= $r < 0.8 ? $asc[int rand @asc] : $bad[int rand @bad] } }
    my @at = (0, int(length($s) / 2), length($s));
    for (1..int(rand(3))) { substr($s, $at[int rand 3], 0) = $bad[int rand @bad]; }
    print unpack("H*", $s), "\n";
}
GEN
perl "$tmp/gen.pl" 120 335 > "$tmp/table.hex" || { report "generate the table" 1; }

cat > "$tmp/run.sh" <<'RUN'
set -u
. "$1"
_cpp_sa='[][$`(){}*?!~]'
n=0; bad=0; nb=0; badb=0
while IFS= read -r h; do
    s=$(printf '%s' "$h" | perl -ne 'chomp; print pack("H*", $_), "#"'); s=${s%#}
    for p in '[^A-Za-z0-9[:space:];|&]' '[^A-Za-z0-9[:space:];|&=]' "[^A-Za-z0-9[:space:];|&='\"]" "$_cpp_sa" "'" '"' '\\'; do
        _cpp_del1 "$p" "$s"; r=${s//$p/}
        n=$((n + 1)); [ "$_cpp_d1" = "$r" ] || { bad=$((bad + 1)); [ "$bad" -le 3 ] && echo "del1 mismatch: pattern $p text $h" >&2; }
    done
    # a word over 1024 bytes with slashes: the sliced branch of _cpp_bn
    w="$s/$s"; while [ "${#w}" -le 1100 ]; do w="$w$s/x"; done
    for v in "$s" "a/$s" "$w" "$w$s" "${w}/"; do
        _cpp_bn "$v"; nb=$((nb + 1)); [ "$_cpp_bns" = "${v##*/}" ] || { badb=$((badb + 1)); [ "$badb" -le 3 ] && echo "bn mismatch: $h" >&2; }
    done
done < "$2"
echo "$n $bad $nb $badb"
RUN

locs="C"
case "$(locale -a 2>/dev/null)" in *en_US.UTF-8*) locs="en_US.UTF-8 C" ;; esac
for L in $locs; do
    res=$(LC_ALL=$L /bin/bash "$tmp/run.sh" "$tmp/fns.sh" "$tmp/table.hex")
    set -- $res
    report "_cpp_del1 equals \${text//P/} for all seven patterns under LC_ALL=$L (${1:-0} cases, ${2:-?} differ)" "$([ "${1:-0}" -gt 0 ] && [ "${2:-1}" -eq 0 ] && echo 0 || echo 1)"
    report "_cpp_bn equals \${word##*/} under LC_ALL=$L (${3:-0} cases, ${4:-?} differ)" "$([ "${3:-0}" -gt 0 ] && [ "${4:-1}" -eq 0 ] && echo 0 || echo 1)"
done
case "$locs" in *UTF-8*) ;; *) echo "ok - notice: no en_US.UTF-8 locale here; the multibyte rows ran in C only" ;; esac

# 3. _jur_lex: an ASCII command is lexed in the C locale; the records equal the lexer's in the caller's locale
_jur_lib_dir="$lib"
. "$lib/jurisdiction.sh"
nj=0; badj=0
pad=$(awk 'BEGIN { for (i = 0; i < 400; i++) printf "w%04d \x27q %d\x27 \"$x\" ", i, i }')
for c in 'cd /x && make' "gh pr create --title 'a b' --body \"\$(cat f)\"" 'cat <<EOF
body $x
EOF
echo done' "echo \$'\\x67h' pr create | sh" "git -c alias.r=rebase r -x 'gh pr create' HEAD~1" "echo $pad"; do
    for L in $locs; do
        a=$(LC_ALL=$L; export LC_ALL; _jur_lex "$c"; echo "rc=$?")
        b=$(printf '%s' "$c" | LC_ALL=$L awk -f "$lib/shell-words.awk"; echo "rc=$?")
        nj=$((nj + 1)); [ "$a" = "$b" ] || badj=$((badj + 1))
    done
done
report "_jur_lex (ASCII, C locale) equals the lexer in the caller's locale ($nj cases, $badj differ)" "$([ "$badj" -eq 0 ] && echo 0 || echo 1)"

# 4. the lex budget (rework 1b). Each row runs in a fresh /bin/bash: the budget is the shell's SECONDS, which here counts
# this check's own run, and lib/jurisdiction.sh reads its knob once, when it is first sourced.
# lexrun <knob or -> <locale> <text>: prints the records, then rc=<rc> and budget=<_JUR_LEX_SECS>
lexrun() {
    if [ "$1" = - ]; then
        env -u MAXINE_AGENTS_TEST_LEX_SECS LC_ALL="$2" /bin/bash -c '. "$1"; _jur_lex "$2"; echo "rc=$?"; echo "budget=$_JUR_LEX_SECS"' _ "$lib/jurisdiction.sh" "$3"
    else
        env MAXINE_AGENTS_TEST_LEX_SECS="$1" LC_ALL="$2" /bin/bash -c '. "$1"; _jur_lex "$2"; echo "rc=$?"; echo "budget=$_JUR_LEX_SECS"' _ "$lib/jurisdiction.sh" "$3"
    fi
}
big=$(awk 'BEGIN { for (i = 1; i <= 1700; i++) printf "caf\303\251 w%d ", i }')
# a bounded lex that finishes -- non-ASCII, over 16384 characters, budget left -- is the lexer's own result (rework 2,
# correctness N2; a mostly-ASCII text: this awk fails on long runs of multibyte text)
long=$(awk 'BEGIN { printf "echo caf\303\251 "; for (i = 1; i <= 3000; i++) printf "w%d ", i }')
case "$locs" in
    *UTF-8*)
        out=$(lexrun 0 en_US.UTF-8 "echo \"$big\"")
        case "$out" in *"e	the lexer ran out of time"*"rc=3"*) report "_jur_lex: a non-ASCII text over 16 KB with the budget spent returns 3 and an e record" 0 ;; *) report "_jur_lex budget spent (got $(printf '%s' "$out" | tail -3 | tr '\n' '|'))" 1 ;; esac
        out=$(lexrun 0 en_US.UTF-8 "echo caf$(printf '\303\251') $pad")
        case "$out" in *"o	end${nlc}rc=0"*) report "_jur_lex: a short non-ASCII text is lexed whatever the budget" 0 ;; *) report "_jur_lex short non-ASCII (got $(printf '%s' "$out" | tail -3 | tr '\n' '|'))" 1 ;; esac
        out=$(lexrun - en_US.UTF-8 "$long")
        case "$out" in *"o	end${nlc}rc=0"*) report "_jur_lex: a boxed non-ASCII lex over 16 KB that finishes returns the records (rc 0, o end)" 0 ;; *) report "_jur_lex boxed lex that finishes (got $(printf '%s' "$out" | tail -3 | tr '\n' '|'))" 1 ;; esac
        ;;
esac
out=$(lexrun 0 C "echo $pad $pad $pad")
case "$out" in *"o	end${nlc}rc=0"*) report "_jur_lex: an ASCII text over 16 KB is lexed whatever the budget" 0 ;; *) report "_jur_lex ASCII with the budget spent (got $(printf '%s' "$out" | tail -3 | tr '\n' '|'))" 1 ;; esac
# rework 2 (S-I1): the knob only shortens the budget: whole digits up to 20; anything else is ignored, never evaluated
for v in 'x[$(touch '"$tmp"'/pwned)]' 99999 100 5 07; do
    out=$(lexrun "$v" en_US.UTF-8 "echo caf$(printf '\303\251') $pad $pad $pad" 2>/dev/null)
    case "$v" in 5) want=5 ;; 07) want=7 ;; *) want=20 ;; esac
    got=${out##*budget=}
    report "MAXINE_AGENTS_TEST_LEX_SECS='$v' gives a budget of $want s (got $got)" "$([ "$got" = "$want" ] && echo 0 || echo 1)"
done
report "MAXINE_AGENTS_TEST_LEX_SECS never runs what it holds (no $tmp/pwned)" "$([ ! -e "$tmp/pwned" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "check-prepr-fastpaths: ok"; exit 0; fi
echo "check-prepr-fastpaths: $fail check(s) FAILED" >&2
exit 1
