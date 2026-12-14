#!/bin/bash
# tests/check-merge-expansion-cmdword.sh -- selftest for the merge guard's variable command word: a pull-request
# merge whose command word is one plain variable reference ($GH, ${GH}, "$GH", "${GH}") at a command position is
# refused (reason=merge-not-own-command, the message names the variable), and every other command reads as it
# does on main. Covers plugins/maxine-agents/lib/merge-cmd.sh (devloop_merge_scan) through the in-process table
# (tests/lib/merge-cmd-table.sh, the guard's own steps) and a sample of real hooks/guard-risk-tier.sh runs.
# Side by side: the same rows are judged by refs/remotes/origin/main's libs (git archive into scratch) when
# that ref exists, in the caller's locale and under LC_ALL=C. Cost rows: a long command costs the head at most
# twice the CPU seconds it costs main, plus one second. Without that ref the side-by-side and cost rows are
# skipped, and the must-block and must-pass rows are still asserted.
# bash-3.2-safe; `set -u` only; no network.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/merge-cmd-table.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-merge-varword.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

main_root=""
mkdir -p "${tmp:?}/main"
if git -C "$repo_root" rev-parse -q --verify refs/remotes/origin/main >/dev/null 2>&1; then
    for mp in maxine-agents dev-loop; do
        git -C "$repo_root" archive refs/remotes/origin/main "plugins/$mp" 2>/dev/null | tar -x -C "${tmp:?}/main" 2>/dev/null
        if [ -f "${tmp:?}/main/plugins/$mp/lib/merge-cmd.sh" ]; then main_root="${tmp:?}/main/plugins/$mp"; break; fi
    done
fi
if [ -z "$main_root" ]; then
    echo "# origin/main has neither plugin path: side-by-side and cost rows skipped; must-block and must-pass rows asserted"
fi

nl='
'
p="pr"; m=merge   # the merge words, kept apart so no line of this file is itself a merge command
add_row() { printf '%s\0' "$2" >> "${tmp:?}/$1"; }

# --- must block: each variable spelling at each command position, behind each wrapper ---------------------
positions=(
    '@X@' 'true; @X@' 'true && @X@' 'false || @X@' 'true | @X@' "true${nl}@X@" 'true & @X@'
    '(@X@)' '( @X@ )' '{ @X@; }' 'if true; then @X@; fi' 'for i in 1; do @X@; done'
    'if false; then :; else @X@; fi' '! @X@' 'time @X@' 'if @X@; then :; fi' 'while @X@; do :; done'
    'A=1 @X@' 'A=1 B="x y" @X@' 'cd /x && @X@'
    'env @X@' 'command @X@' 'exec @X@' 'nohup @X@' 'nice @X@' 'stdbuf -oL @X@' 'timeout 60 @X@' 'sudo @X@'
    'builtin @X@' 'time -p @X@' 'env -u A @X@' 'env A=1 @X@' 'sudo -u root @X@' 'nice -n 5 @X@'
    'timeout -s KILL 60 @X@' 'exec -a name @X@' '/usr/bin/env @X@'
)
followups=(
    "@V@ $p $m 12 --squash" "@V@ $p $m" "@V@ -R o/r $p $m 12" "@V@ --repo o/r $p $m 12" "@V@ $p -R o/r $m 12"
    "@V@ \"$p\" $m 12" "@V@ '$p' '$m' 12" "@V@ $p \"$m\" 12 --squash"
    "@V@ api -X PUT repos/o/r/pulls/12/$m" "@V@ api repos/o/r/pulls/12/$m --method PUT"
    "@V@ api --method=PUT repos/o/r/pulls/12/$m"
)
vars=('$GH' '${GH}' '"$GH"' '"${GH}"')
named=('$GH' '${GH}' '$GH' '${GH}')    # the spelling the message names (the shell's quotes removed)
: > "${tmp:?}/block"; : > "${tmp:?}/block.names"; : > "${tmp:?}/literal"
nb=0
for pos in "${positions[@]}"; do
    for vi in 0 1 2 3; do
        r="${pos//@X@/${vars[$vi]} $p $m 12 --squash}"
        add_row block "$r"; printf '%s\n' "${named[$vi]}" >> "${tmp:?}/block.names"; nb=$((nb + 1))
    done
    add_row literal "${pos//@X@/gh $p $m 12 --squash}"
done
for f in "${followups[@]}"; do
    for pos in '@X@' 'true && @X@' 'timeout 60 @X@'; do
        for vi in 0 1 2 3; do
            r="${pos//@X@/${f//@V@/${vars[$vi]}}}"
            add_row block "$r"; printf '%s\n' "${named[$vi]}" >> "${tmp:?}/block.names"; nb=$((nb + 1))
        done
        add_row literal "${pos//@X@/${f//@V@/gh}}"
    done
done
# a wrapper option's value or timeout's duration that is itself a variable is not the command word
for r in "timeout \$T \$GH $p $m 1" "sudo -u \$U \$GH $p $m 1" "nice -n \$N \$GH $p $m 1" \
    "env -u \$V \$GH $p $m 1" "timeout -s \$S \$T \$GH $p $m 1" "\$GH \$FLAGS $p $m 1"
do add_row block "$r"; printf '%s\n' '$GH' >> "${tmp:?}/block.names"; nb=$((nb + 1)); done

# --- must pass as on main: variables that are arguments or quoted text, substitutions, reads, other tools ---
: > "${tmp:?}/pass"
for r in \
    "make \$t $p $m" "./run.sh \$x $p $m" "python3 tool.py \"\$f\" $p $m" "echo \"see \$x $p $m\"" \
    "git commit -m \"\$x $p $m flow\"" "\$GH $p view 12" "\$GH $p list" "\$GH issue list" \
    "\$GH api repos/o/r/pulls/12" "\"\$GH\" api repos/o/r/pulls/12/$m" "\$CC -o $m main.c" \
    "\"\$M/$m-queue.sh\" add X y" "\$PYTHON -m pytest tests/test_$m.py" "echo \$x $p $m" \
    "x=\$GH; echo $p $m" "export GH=gh" "'\$GH' $p $m 12" "\$(command -v gh) $p $m 12" \
    "\`command -v gh\` $p $m 12" "\"\$(command -v gh)\" $p $m 12" "\${GH:-gh} $p $m 12" \
    "bash -c \"\$GH $p $m 1\"" "eval \"\$GH $p $m 1\"" "echo $p $m \$GH" "\$EDITOR $m.txt" \
    "\$GIT $m main" "\$GIT pull && \$GIT $m --ff-only origin/main" "\$GH $p $m-queue 12" \
    "sudo -u \$GH $p $m 12" "for x in \$GH $p $m; do echo \$x; done" "[ -n \"\$GH\" ] && echo $p $m" \
    "\$GH" "\$GH $p" "\$GH $m 12" "echo hi${nl}make \$t $p $m" "\$w \$w \$w \$w" \
    "\$1 $p $m 12" "command -v \$GH $p $m" "\${GH}x $p $m 12"
do add_row pass "$r"; done
# rep <format> <n>: the format printed n times, %d the count (1..n)
rep() { awk -v n="$2" -v f="$1" 'BEGIN { for (i = 1; i <= n; i++) printf f, i }'; }
# a GraphQL call through a variable, and a variable followed by more flag-like words than the gap walk reads
# (the literal reader's guesses about gh: none of them may refuse another program)
for r in "\$GH api graphql --input q.json" "\$GH api graphql -F query=@q.graphql" \
    "\$GH api graphql -f query=\"\$(cat q)\"" "\$CXX -O2$(rep ' -I inc%d' 17) -o build/${m}_sort src/${m}_sort.cpp" \
    "\$CC$(rep ' -DX%d=1' 30) -o $m main.c" "\$CC$(rep ' -DX%d=1' 34) -c main.c; git $m main" \
    "\$RSYNC -a$(rep ' -DX%d=1' 33) src/ dst/ && git $m origin/main" "\$X$(rep ' $a%d' 33); echo Merge" \
    "\$GH$(rep ' -x%d' 40) $p $m 1"
do add_row pass "$r"; done
# not a plain variable at a command position: a bad assignment, a keyword behind a wrapper or an assignment,
# and the spellings whose $ or name is quoted or escaped apart
for r in "a-b=c \$GH $p $m 1" "env then \$GH $p $m 1" "A=1 then \$GH $p $m 1" "\\\$GH $p $m 1" \
    "'\$'GH $p $m 1" "\"\$\"GH $p $m 1" "\"\$a\"h $p $m 1" "\"\$G\"H $p $m 1" "\$\"\$GH\" $p $m 1"
do add_row pass "$r"; done
# main's verdict is known for these: unchanged rows that main refuses or counts, judged side by side only
: > "${tmp:?}/same"
for r in "\$SHELL -c \"gh $p $m 1\"" "\$GH/bin/gh $p $m 12" "gh $p $m 12; sh -c \"gh $p $m 13\"" \
    "\$X | gh $p $m 12"
do add_row same "$r"; done

# judge <plugin_root> <rows> <out> [LC_ALL]: one "verdict|why" line per row, the guard's steps in-process
judge() {
    (
        [ -z "${4:-}" ] || export LC_ALL="$4"
        export CLAUDE_PLUGIN_ROOT="$1"
        mct_init "$1"
        while IFS= read -r -d '' c; do
            DL_MERGE_OWN_WHY=""
            mct_verdict "$c"
            w=""; [ "$MCT_VERDICT" = own-command ] && w="${DL_MERGE_OWN_WHY//$nl/ }"
            printf '%s|%s\n' "$MCT_VERDICT" "$w"
        done < "$2"
    ) > "$3" 2>/dev/null
}
nth_row() { # nth_row <rows> <n> -> the row's text, newlines shown as ~
    local i=0 c
    while IFS= read -r -d '' c; do
        i=$((i + 1)); [ "$i" -eq "$2" ] && { printf '%s' "${c//$nl/~}"; return 0; }
    done < "$1"
}

for loc in "" C; do
    tag="locale ${loc:-caller}"
    for set in block literal pass same; do
        judge "$plugin_root" "${tmp:?}/$set" "${tmp:?}/$set.head$loc" "$loc"
        [ -z "$main_root" ] || judge "$main_root" "${tmp:?}/$set" "${tmp:?}/$set.main$loc" "$loc"
    done

    # every must-block row is refused as not its own command, naming the variable
    bad=0; i=0; red=0
    while IFS= read -r line; do
        i=$((i + 1))
        name=$(sed -n "${i}p" "${tmp:?}/block.names")
        case "$line" in
            "own-command|"*"command word $name is a variable"*) ;;
            *) bad=$((bad + 1)); echo "  [$(nth_row "${tmp:?}/block" "$i")] -> $line" >&2 ;;
        esac
    done < "${tmp:?}/block.head$loc"
    [ "$i" -eq "$nb" ] && [ "$bad" -eq 0 ] \
        && report "$tag: all $nb variable-command-word merges are refused, naming the variable" 0 \
        || report "$tag: $bad of $nb variable-command-word merges not refused as such (read $i)" 1
    if [ -n "$main_root" ]; then
        red=$(grep -c '^free|' "${tmp:?}/block.main$loc")
        echo "# $tag: main lets $red of $nb of these rows through"
    fi

    # the literal form of each must-block row, the pass rows and the unchanged refusals read as on main
    for set in literal pass same; do
        if [ -n "$main_root" ]; then
            if cmp -s "${tmp:?}/$set.head$loc" "${tmp:?}/$set.main$loc"; then
                report "$tag: every $set row has main's verdict and reason ($(wc -l < "${tmp:?}/$set.head$loc" | tr -d ' ') rows)" 0
            else
                i=0
                while IFS= read -r a && IFS= read -r b <&3; do
                    i=$((i + 1))
                    [ "$a" = "$b" ] || echo "  [$(nth_row "${tmp:?}/$set" "$i")] head=$a main=$b" >&2
                done < "${tmp:?}/$set.head$loc" 3< "${tmp:?}/$set.main$loc"
                report "$tag: a $set row reads differently from main" 1
            fi
        fi
    done
    n=$(grep -vc '^free|' "${tmp:?}/pass.head$loc")
    [ "$n" -eq 0 ] && report "$tag: every pass row passes the head" 0 || report "$tag: $n pass rows refused by the head" 1
done

# a name with a non-ASCII letter is not a plain variable reference, in a UTF-8 locale and in C alike
e=$(printf '\303\251')
: > "${tmp:?}/nonascii"
for r in "\$$e $p $m 1" "\$a$e $p $m 1" "\${$e} $p $m 1" "\"\$G$e\" $p $m 1"; do add_row nonascii "$r"; done
for loc in en_US.UTF-8 C; do
    judge "$plugin_root" "${tmp:?}/nonascii" "${tmp:?}/nonascii.head" "$loc"
    n=$(grep -vc '^free|' "${tmp:?}/nonascii.head")
    [ "$n" -eq 0 ] && report "locale $loc: a non-ASCII variable name passes the head (4 rows)" 0 \
        || report "locale $loc: $n non-ASCII variable names refused by the head" 1
    if [ -n "$main_root" ]; then
        judge "$main_root" "${tmp:?}/nonascii" "${tmp:?}/nonascii.main" "$loc"
        cmp -s "${tmp:?}/nonascii.head" "${tmp:?}/nonascii.main" \
            && report "locale $loc: the non-ASCII rows have main's verdict" 0 \
            || report "locale $loc: a non-ASCII row reads differently from main" 1
    fi
done

# --- the real hook: a sample of each kind ---------------------------------------------------------------------
work="${tmp:?}/work"
make_fixture_repo "$work" '{"enabled":true,"kanban":{"source":"files"}}'
# the origin/main plugin may still read the old config file name: give it the same config under that name
old_cfg=".claude/dev-""loop.json"
cp "$work/.claude/maxine-agents.json" "$work/$old_cfg"
export MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' MAXINE_AGENTS_MERGE_REQUIRES='[]' MAXINE_AGENTS_MERGE_CICHECKS=off
export MAXINE_AGENTS_RISK_GATE=advisory
jesc() { printf '%s' "$1" | perl -0777 -pe 's/\\/\\\\/g; s/"/\\"/g; s/\n/\\n/g; s/\t/\\t/g'; }
# run_hook <plugin_root> <command> -> merged stdout+stderr; the caller reads $? of the $(...)
run_hook() {
    printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$(jesc "$2")" "$work" \
        | (cd "$work" && env CLAUDE_PLUGIN_ROOT="$1" "$1/hooks/guard-risk-tier.sh") 2>&1
}
for vi in 0 1 2 3; do
    c="${vars[$vi]} $p $m 12 --squash"
    out=$(run_hook "$plugin_root" "$c"); rc=$?
    case "$rc:$out" in
        2:*"reason=merge-not-own-command"*"command word ${named[$vi]} is a variable"*|2:*"command word ${named[$vi]} is a variable"*"reason=merge-not-own-command"*)
            report "hook: [$c] is refused, naming the variable" 0 ;;
        *) report "hook: [$c] is refused, naming the variable (rc=$rc out=$out)" 1 ;;
    esac
done
for c in "\$GH $p view 12" "make \$t $p $m" "echo \"see \$x $p $m\""; do
    out=$(run_hook "$plugin_root" "$c"); rc=$?
    [ "$rc" -eq 0 ] && report "hook: [$c] passes" 0 || report "hook: [$c] passes (rc=$rc out=$out)" 1
done

# --- cost: a long command costs the head at most 2x main's CPU seconds + 1 s ----------------------------------
# CPU is the shell's children's user+sys from `times` (run in this shell, not a $( ) subshell, whose own
# children start at zero). A head run past a generous wall-clock cap is killed (SIGALRM) and reported slow.
cpu_since() { awk 'FNR == 2 { split($0, a, /[ ms]+/); v[++f] = a[1] * 60 + a[2] + a[3] * 60 + a[4] } END { printf "%.2f", v[2] - v[1] }' "$1" "$2"; }
run_capped() { # run_capped <plugin_root> <command> <wall cap s>: rc of the hook, output dropped
    printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$(jesc "$2")" "$work" \
        | (cd "$work" && env CLAUDE_PLUGIN_ROOT="$1" perl -e 'alarm shift; exec @ARGV or exit 127' "$3" "$1/hooks/guard-risk-tier.sh") >/dev/null 2>&1
}
big=$(rep 'lorem merge ' 640)
mixed="$(rep 'if then ! ' 200)$(rep ' A%d=1' 1000)$(rep ' env -i nice -n 5 timeout -s KILL 30 sudo -u u B%d=1' 125)"
cost_rows=(
    "echo$(rep ' w%d' 3000) $p $m"
    "git diff --$(rep ' src/file%d' 3000)"
    "echo \"$big\""
    "$(rep '$w ' 800)"
    "env$(rep ' -i' 100)$(rep ' $w%d' 100); gh $p $m 1 --squash"
    "env$(rep ' -i' 100)$(rep ' $w%d' 100)"
    "env$(rep ' -i' 400)$(rep ' $w%d' 400); gh $p $m 1 --squash"
    "env$(rep ' -i' 400)$(rep ' $w%d' 400)"
    "$mixed \$w; echo $m"
)
cost_names=("3000-word echo" "git diff with 3000 paths" "8 KB quoted word" "800 \$w words"
    "env, 100 -i, 100 \$w, a merge" "env, 100 -i, 100 \$w" "env, 400 -i, 400 \$w, a merge" "env, 400 -i, 400 \$w"
    "3000 prefix words, then \$w")
if [ -n "$main_root" ]; then
    ci=0
    while [ "$ci" -lt "${#cost_rows[@]}" ]; do
        c="${cost_rows[$ci]}"
        times > "${tmp:?}/t0"; run_capped "$main_root" "$c" 600; rm=$?; times > "${tmp:?}/t1"
        cm=$(cpu_since "${tmp:?}/t0" "${tmp:?}/t1")
        cap=$(awk -v m="$cm" 'BEGIN { printf "%d", 5 * (2 * m + 1) + 20 }')
        times > "${tmp:?}/t0"; run_capped "$plugin_root" "$c" "$cap"; rh=$?; times > "${tmp:?}/t1"
        ch=$(cpu_since "${tmp:?}/t0" "${tmp:?}/t1")
        line="${cost_names[$ci]} (head=${ch}s main=${cm}s CPU, rc head=$rh main=$rm)"
        if [ "$rh" -eq 142 ]; then report "cost: $line: killed at the ${cap}s wall-clock cap" 1
        elif ! awk -v h="$ch" -v m="$cm" 'BEGIN { exit !(h <= 2 * m + 1) }'; then report "cost: $line: slow" 1
        elif [ "$rh" -ne "$rm" ]; then report "cost: $line: head rc is not main's" 1
        else report "cost: $line" 0; fi
        ci=$((ci + 1))
    done
fi

if [ "$fail" -eq 0 ]; then echo "PASS: merge variable command word"; exit 0; fi
echo "FAIL: $fail merge variable command word check(s)" >&2
exit 1
