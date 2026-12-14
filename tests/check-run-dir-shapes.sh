#!/bin/bash
# tests/check-run-dir-shapes.sh -- LOOP198 (#331): the directory a merge runs in is read the way bash's
# cd reads it, by the guard's short path (lib/hook-eval.sh hook_resolve_run_dir / hook_onswitch_present /
# hook_cd_targets_judge) and by its over-cap path (hooks/guard-risk-tier.sh, over the 32 KB scan limit,
# via lib/merge-cmd.sh devloop_cmd_dir_targets / devloop_cmd_cdpath_values and the same judge).
#
# From an unadopted payload cwd, each of these merges runs in an adopted repository (or cannot be placed)
# and must block on both paths -- before LOOP198 every one exited 0:
#   1. textual `..`: `cd a/link/../sub` is a/sub to bash, while the kernel climbs out of the link's target;
#   2. cd options: `cd -P /a`, `cd -L /a`, `cd -- /a` (the target after the option was never examined);
#   3. CDPATH and tilde forms: `CDPATH=<parent> cd r`, `export CDPATH=...; cd r`, `cd ~root`, `cd ~+/..`,
#      `cd ~-` (a tilde form other than ~ and ~/ cannot be placed: fail closed);
#   4. a symlink to an adopted directory whose name ends in a newline ($( ) stripped it on the short path);
#   plus a `;` chain whose relative target resolves only after an earlier cd (the short path tried every
#   target from the payload cwd alone).
# Each runs three ways: short (under 4096 characters), mid (over 4096, under the scan limit: the same
# parse) and over-cap (over 32 KB: never parsed, judged by the linear pass). Controls: the same shapes
# into an unadopted repository still pass on both paths. gh is kept off PATH throughout.
# Fix round 1: a quoted target or CDPATH value the scan cuts (a space, a newline in a link's own name)
# blocks; a target that is not a literal path ($D, a quote or backslash inside it, a glob, '') blocks;
# `unset CDPATH` and CDPATH_X do not; the hook's inherited CDPATH counts; the short path's 64-target
# cap; check-pre-pr.sh shares the judge; and a huge CDPATH, or targets x CDPATH entries past the
# 1024-lookup cap, block in about a second instead of outlasting the hook timeout.
# Fix round 2: targets come only from real cd/pushd/-C words (lib/cd-words.awk over lib/shell-words.awk's
# tokens), unquoted as bash would; a $VAR the command assigns blocks, another $VAR or a $( ) is skipped;
# redirection words before the directory are skipped (short, mid, over and huge: past 64 KB the raw
# perl scan); an inherited CDPATH that cannot hold the name leaves a leading cd provable.
# Fix round 3: a trap, eval through a variable, an alias, a function and `builtin --`/`command --` cd
# reach the raw scan and block; the raw scan skips an unassigned $NAME as the words reader does (no
# false refusal for `timeout`, `( )`, `python3`, or past 64 KB); HOME, PWD, the positional parameters,
# select and ${D:=} assigned in the command block.
# Fix round 4: a nameref onto CDPATH, the shell's own result variables ($_, REPLY, BASH_REMATCH) and a
# command word built by an expansion block; prose assigns nothing in the words reader, and a shell or
# interpreter name counts only as a command word; without perl the raw scan blocks every $VAR, saying so.
# Fix round 5: a command word built by an expansion goes to the raw scan again (no refusal of "$PY",
# $MAKE, ${GIT:-git}...); a shell behind a wrapper's options or an unknown wrapper is read as code; a
# CDPATH named in prose is data.
# Fix round 6: for CDPATH / ${CDPATH:=} count; a quoted or expanded shell in a wrapper's segment and a
# shell's option values do not hide its code flag; which / command -v / type stay in the words reader.
# Fix round 7: one segment-wide code-flag rule (any quoting, or a word an expansion builds) replaces
# the wrapper lists; an expansion that only reads CDPATH is not an assignment of it.
# Fix round 8: a shell word with no code flag and no script file reads stdin (raw scan); the raw scan
# reads a quoted target whole, so a directory name with a space is no unpaired quote.
# Fix round 9: a base-equivalent literal scan always runs beside the reader -- a literal target base
# would judge is always judged (a group/loop redirect feeding a shell, /dev/stdin as the script, a
# quoted raw target swallowing a later cd).
# Fix round 10: the union reads base's pattern exactly and judges its targets as base did (payload cwd
# only on the short path); the reader skips option and redirection words on one line only.
# Fix round 11: a literal target that is there but cannot be entered blocks (run as uid 65534).
#
# LOOP346: guard_way runs the SHORT and MID ways in-process (tests/lib/merge-cmd-table.sh: lib/merge-cmd.sh's
# scan steps in the guard's order, then hook_resolve_run_dir + hook_onswitch_present for the directory the
# merge runs in); the over-cap, big and huge ways, the pre-pr hook rows, rows with env other than CDPATH and
# the message and CPU-time rows spawn the real hook. One row per shape class also spawns every way (spawn=1):
# textual `..` (a/link/../sub), cd options (-P), CDPATH forms (CDPATH=<parent> cd a, an inherited CDPATH,
# `for CDPATH in`, a nameref), a tilde form (cd ~root), a newline-named symlink, a `;` chain, a quoted target,
# a quote inside a word, a variable the command assigns (HOME=, $_), a function that cds, the 64/65-target cap,
# a prose `cd` in a body, and the controls (cd -P into an unadopted repo, unset CDPATH, `(cd "$WT" && make)`,
# grep bash, the payload-cwd-only judge). MAXINE_AGENTS_TABLE_CROSSCHECK=1 runs table and spawn for every row.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in MAXINE_AGENTS_SHADOW_LIST; the EXIT trap
# removes exactly those (set after the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars)
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
. "$script_dir/lib/no-gh-path.sh"
PATH="$MAXINE_AGENTS_PATH_SANS_GH"
export PATH
. "$script_dir/lib/no-tool-path.sh"   # fix round 4: a PATH with no perl
. "$script_dir/lib/merge-cmd-table.sh"   # LOOP346: the in-process short and mid ways of guard_way
mct_init "$plugin_root"

grt="$plugin_root/hooks/guard-risk-tier.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-run-dir-shapes.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

# --- the linear passes the over-cap path reads targets with ------------------------------------
(
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/merge-cmd.sh"
    tg=$(devloop_cmd_dir_targets "cd -P /a; cd -L -- b && cd -; pushd -n c; cd -e" | tr '\n' ' ')
    [ "$tg" = "/a b - c -e" ]; ok=$?
    report "dir-targets: option words after cd/pushd are skipped to the directory (got '$tg')" "$ok"
    cp=$(devloop_cmd_cdpath_values "CDPATH=/x cd r; export CDPATH='/y:/z'; read CDPATH; CDPATH_X=1; unset CDPATH;CDPATH=/w; echo \$CDPATH" | tr '\n' ' ')
    [ "$cp" = "/x '/y:/z' ? /w ?" ]; ok=$?
    report "cdpath-values: each assignment's value, '?' for a mention that assigns none, nothing for CDPATH_X or unset CDPATH (got '$cp')" "$ok"
    # fix round 9/10: base's own reading, for the literal union (the whitespace-delimited word right after
    # cd, exactly as base 299d454: no option skipping, quotes not followed)
    tg=$(devloop_cmd_literal_targets "cd /a; cd -P b; cd \"c d\"" | tr '\n' ' ')
    [ "$tg" = '/a -P "c' ]; ok=$?
    report "literal-targets: base's whitespace-delimited word after cd, nothing skipped (got '$tg')" "$ok"
    tg=$(devloop_cmd_dir_targets "$(printf 'cd -P\ncd /a; cd 2>/dev/null\ncd /b; pushd -n\ncd /c')" | tr '\n' ' ')
    [ "$tg" = '-P /a 2>/dev/null /b -n /c' ]; ok=$?
    report "dir-targets: an option or redirection word ending a line does not take the next line's cd (got '$tg')" "$ok"
    # lib/cd-words.awk (fix round 2): only real cd/pushd/-C words, unquoted as bash would
    words() { printf '%s' "$1" | awk -f "$plugin_root/lib/shell-words.awk" | awk -v mode=tok -f "$plugin_root/lib/cd-words.awk" | tr '\t\n' ':|'; }
    got=$(HOME=/h words "cd 2>/dev/null \"/a b\"/'c'; echo \"run cd /q\"; echo cd /r; cd \"\$HOME\"/x; git -C \"\$PWD\" st; make -C /m; cd \"\$(pwd)\"; cd \"\$U\"")
    [ "$got" = "T:/a b/c|T:/h/x|T:.|" ]; ok=$?
    report "cd-words.awk: targets from real cd/-C words only, joined and expanded; \$( ) and an unassigned \$U skipped (got '$got')" "$ok"
    got=$(words "D=/x; cd \"\$D\"; cd \\a; cd [a]; cd ~root; cd -; export CDPATH=\"/p q\":/r; unset CDPATH; read CDPATH")
    case "$got" in "B:cds to '\"\$D\"', which has \$D, a variable the command assigns"*"B:cds to '\\a', which has a backslash"*"B:cds to '[a]', which has an unquoted glob"*"B:cds to '~root'"*"B:cds to '-'"*"C:/p q:/r|C:?|") ok=0 ;; *) ok=1 ;; esac
    report "cd-words.awk: an assigned \$VAR, a backslash, a glob, ~user and cd - fail closed; CDPATH values unquoted (got '$got')" "$ok"
    got=$(words "bash -c 'cd /x'")
    [ "$got" = "F|" ]; ok=$?
    report "cd-words.awk: a command word that runs a string as code asks for the raw scan (got '$got')" "$ok"
    exit "$fail"
) || fail=$((fail + 1))   # the subshell's own count does not reach this shell

# --- fixtures -----------------------------------------------------------------------------------
adopted="$tmp/a"                   # the adopted repository
make_fixture_repo "$adopted" '{}'; git -C "$adopted" commit -q -m "dev-loop config"
mkdir -p "$adopted/sub" "$tmp/elsewhere/deep"
ln -s "$tmp/elsewhere/deep" "$adopted/link"     # a/link/../sub is a/sub to cd, elsewhere/sub to the kernel
plain="$tmp/plain"                 # the unadopted repository the payload names
make_fixture_repo "$plain"
plain2="$tmp/plain2"               # an unadopted target for the controls
make_fixture_repo "$plain2"
mkdir -p "$plain2/sub"
ln -s "$tmp/elsewhere/deep" "$plain2/link"
nla="$tmp/nlrepo"$'\n'             # an adopted repository whose name ends in a newline (not $(printf): it strips it)
make_fixture_repo "$nla" '{}'; git -C "$nla" commit -q -m "dev-loop config"
ln -s "$nla" "$tmp/nllink"
nlb="$tmp/lnk"$'\n'                # fix round 1: a link whose OWN name ends in a newline, to the adopted repo
ln -s "$adopted" "$nlb"
mkdir -p "$tmp/my dir"             # an adopted repository under a CDPATH entry that holds a space
make_fixture_repo "$tmp/my dir/a" '{}'; git -C "$tmp/my dir/a" commit -q -m "dev-loop config"
mkdir -p "$plain/sub" "$tmp/home/x"   # a HOME of the test's own, for the ~ and ~/x controls
legs="MAXINE_AGENTS_GATE_PRREQUIRES=[] MAXINE_AGENTS_MERGE_CICHECKS=off"
w=merge                            # never a literal merge command in this file's own text
mg="gh pr $w 5 --squash"
mid_pad="#$(printf '%6000s' '' | tr ' ' x)"
over_pad="#$(printf '%40000s' '' | tr ' ' x)"
big_pad="#$(printf '%60000s' '' | tr ' ' x)"     # still under the words reader's 64 KB
huge_pad="#$(printf '%70000s' '' | tr ' ' x)"   # past the 64 KB the words reader takes: the raw perl scan

# guard_way <short|mid|over|big|huge> <command> [env...] -- run the guard (or $hook) on <command> (padded
# for mid/over/huge) from the payload cwd ($pcwd, else the unadopted one), hook process there too,
# under HOME=$tmp/home and [env...]; sets rc and out
guard_way() {
    local way="$1" c="$2" c0="$2"   # c0: the unpadded command, for the crosscheck recursion
    shift 2
    case "$way" in
        mid) c="$mid_pad
$c" ;;
        over) c="$over_pad
$c" ;;
        big) c="$big_pad
$c" ;;
        huge) c="$huge_pad
$c" ;;
    esac
    # LOOP346: the short and mid ways of the guard run IN-PROCESS (tests/lib/merge-cmd-table.sh: the guard's scan
    # steps, then its on-switch for the directory the merge runs in) -- a sampled row (spawn=1), a row with env
    # other than CDPATH, a pre-pr hook row and the over-cap ways spawn the real hook. MAXINE_AGENTS_TABLE_CROSSCHECK=1
    # runs both and fails on a disagreement.
    local _inproc=0 _a
    if [ -z "${hook:-}" ] && [ "${spawn:-0}" != 2 ] && { [ "${spawn:-0}" != 1 ] || [ "$way" = mid ]; }; then   # a sampled row spawns short (and over), not mid
        case "$way" in short|mid) _inproc=1 ;; esac
        for _a in "$@"; do case "$_a" in CDPATH=*) ;; *) _inproc=0 ;; esac; done
    fi
    if [ "$_inproc" -eq 1 ]; then
        mct_verdict "$c"
        case "$MCT_VERDICT" in
            free) rc=0; out="" ;;
            merge)
                # shellcheck disable=SC2163 # each argument is a NAME=value pair to export
                ( export HOME="$tmp/home"; for _a in "$@"; do export "$_a"; done; mct_rundir "$c" "${pcwd:-$plain}"; exit "$rc" ); rc=$?
                if [ "$rc" -eq 1 ]; then rc=0; out=""; else rc=2; out="[guard-risk-tier] BLOCKED: the on-switch judged an adopted tree, or could not tell (in-process table)"; fi ;;
            *) rc=2; out="[guard-risk-tier] BLOCKED: merge gate: $MCT_VERDICT (in-process table)" ;;
        esac
        [ "${MAXINE_AGENTS_TABLE_CROSSCHECK:-0}" = 1 ] || return 0
        local _trc=$rc
        spawn=2 guard_way "$way" "$c0" "$@"
        [ "$rc" -eq "$_trc" ] || report "crosscheck: ($way) [${c0:0:80}] table rc=$_trc hook rc=$rc" 1
        return 0
    fi
    python3 -c 'import json,sys; sys.stdout.write(json.dumps({"tool_input": {"command": sys.argv[1]}, "cwd": sys.argv[2]}))' "$c" "${pcwd:-$plain}" > "$tmp/payload.json"
    # shellcheck disable=SC2086 # $legs is a list of env assignments
    out=$(cd "${pcwd:-$plain}" && env $legs HOME="$tmp/home" "$@" /bin/bash "${hook:-$grt}" < "$tmp/payload.json" 2>&1); rc=$?
}
blocks() { # blocks <label> <command> [env...] -- BLOCKED on every path
    local way ok l="$1" c="$2"
    shift 2
    for way in ${ways:-short mid over}; do
        guard_way "$way" "$c" "$@"
        ok=1
        [ "$rc" -eq 2 ] && case "$out" in *BLOCKED*|*"could not evaluate"*) ok=0 ;; esac
        report "${hook:+pre-pr }guard ($way): $l blocks (rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-150))" "$ok"
    done
}
passes() { # passes <label> <command> [env...] -- exits 0 silently on every path
    local way ok l="$1" c="$2"
    shift 2
    for way in ${ways:-short mid over}; do
        guard_way "$way" "$c" "$@"
        ok=1
        [ "$rc" -eq 0 ] && [ -z "$out" ] && ok=0
        report "${hook:+pre-pr }guard ($way): control: $l passes (rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-150))" "$ok"
    done
}

# --- a failed reader (LOOP336) -------------------------------------------------------------------
# Z: the target reader itself failed, so the judge blocks (fail closed), alone or beside an unadopted U target
(
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/merge-cmd.sh"
    . "$plugin_root/lib/hook-eval.sh"
    z="Z	could not be read"
    hook_cd_targets_judge "U	$plain2" "$plain"; c=$?
    hook_cd_targets_judge "$z" "$plain"; a=$?; aw="$HOOK_CD_WHY"
    hook_cd_targets_judge "$z
U	$plain2" "$plain"; b=$?; bw="$HOOK_CD_WHY"
    [ "$c" -eq 0 ] && [ "$a:$aw" = "1:could not be read" ] && [ "$b:$bw" = "1:could not be read" ]; ok=$?
    report "judge: a failed reader (Z) blocks, alone (rc $a) and with an unadopted U target (rc $b); control: U alone passes (rc $c)" "$ok"
    exit "$ok"
) || fail=$((fail + 1))   # the subshell's own count does not reach this shell

# --- 1. textual `..` ----------------------------------------------------------------------------
spawn=1 blocks "a leading cd through a link and back up, a/link/../sub (textually a/sub, adopted)" "cd $adopted/link/../sub && $mg"
blocks "the same target in an unprovable chain" "echo hi; cd $adopted/link/../sub; $mg"

# --- 2. cd options ------------------------------------------------------------------------------
spawn=1 blocks "cd -P into the adopted repo" "cd -P $adopted && $mg"
blocks "cd -L into the adopted repo" "cd -L $adopted && $mg"
blocks "cd -- into the adopted repo" "cd -- $adopted && $mg"

# --- 3. CDPATH and tilde forms ------------------------------------------------------------------
spawn=1 blocks "CDPATH=<parent> cd a" "CDPATH=$tmp cd a && $mg"
blocks "export CDPATH=<parent>; cd a" "export CDPATH=$tmp; cd a && $mg"
blocks "a CDPATH it cannot read (CDPATH=\$X) before a relative cd" "CDPATH=\$X cd a && $mg"
spawn=1 blocks "cd ~root (a ~user form)" "cd ~root && $mg"
blocks "cd ~+/../a (a ~+ form)" "cd ~+/../a && $mg"
blocks "cd ~- (a ~- form)" "cd ~- && $mg"

# --- 4. a newline that ends a directory's name --------------------------------------------------
spawn=1 blocks "a leading cd through a symlink to an adopted repo whose name ends in a newline" "cd $tmp/nllink && $mg"

# --- a ; chain whose relative target resolves only after an earlier cd ---------------------------
spawn=1 blocks "cd <parent>; cd a (a ; chain)" "cd $tmp; cd a; $mg"

# --- controls: the same shapes into an unadopted repository pass ----------------------------------
spawn=1 passes "cd -P into an unadopted repo" "cd -P $plain2 && $mg"
passes "CDPATH=<parent> cd plain2" "CDPATH=$tmp cd plain2 && $mg"
passes "a textual .. that stays in an unadopted repo" "cd $plain2/link/../sub && $mg"
passes "a ; chain that stays in unadopted repos" "cd $tmp; cd plain2; $mg"

# --- fix round 1 ---------------------------------------------------------------------------------
# B1: a quoted word holding whitespace or a newline is cut by the scan: a quote it cannot pair blocks
spawn=1 blocks "a quoted cd target through a link whose own name ends in a newline (leading)" "cd \"$nlb\" && $mg"
blocks "the same quoted target in a ; chain" "echo hi; cd \"$nlb\"; $mg"
blocks "CDPATH=\"<dir with a space>\" cd a" "CDPATH=\"$tmp/my dir\" cd a; $mg"
blocks "export CDPATH=\"<dir with a space>\"; cd a" "export CDPATH=\"$tmp/my dir\"; cd a; $mg"
# I2: a target that is not a literal path blocks instead of being skipped
spawn=1 blocks "cd <dir>/'a' (a quote inside the word)" "cd $tmp/'a' && $mg"
blocks "cd <dir>/\\a (a backslash)" "cd $tmp/\\a && $mg"
blocks "cd <dir>/[a] (a glob)" "cd $tmp/[a] && $mg"
blocks "D=<dir>/a; cd \"\$D\" (a variable)" "D=$tmp/a; cd \"\$D\" && $mg"
blocks "cd '' (an empty word)" "cd '' && $mg"
passes "cd ~ (HOME, unadopted)" "echo hi; cd ~; $mg"
passes "cd ~/x (under HOME, unadopted)" "echo hi; cd ~/x; $mg"
passes "a non-literal cd in a command that is no merge" "cd $tmp/'a'; echo hi"
# I1: no false refusal for `unset CDPATH` or a variable whose name starts with CDPATH
spawn=1 passes "unset CDPATH; cd sub" "unset CDPATH; cd sub && $mg"
passes "CDPATH_X=1; cd sub" "CDPATH_X=1; cd sub; $mg"
# I3: the hook's inherited CDPATH counts, and makes a relative leading cd unprovable
spawn=1 blocks "an inherited CDPATH=<parent>, cd a" "cd a && $mg" CDPATH="$tmp"
passes "an inherited CDPATH=<parent>, cd plain2" "cd plain2 && $mg" CDPATH="$tmp"
# spec I1: the short path's 64-target cap (the over-cap pass already had it)
t64=""; i=1; while [ "$i" -le 64 ]; do t64="${t64}cd n$i; "; i=$((i + 1)); done
passes "64 distinct cd targets that reach nothing" "$t64$mg"
spawn=1 blocks "65 distinct cd targets" "${t64}cd n65; $mg"
# spec I2: check-pre-pr.sh judges by the same functions
cr="gh pr cr""eate --fill"
hook="$plugin_root/hooks/check-pre-pr.sh" ways=short blocks "cd ~- before a create" "cd ~-; $cr"
hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "a create with no cd" "$cr"
# security B1: the judge is bounded -- a CDPATH of thousands of entries, and targets x CDPATH entries
# past the lookup cap, block fast (one unbounded run took 862 s against the 600 s hook timeout)
# LOOP336: the budget is the USER CPU of the guard run (the hook and everything it waited for), read from
# the times builtin in this shell (no subshell, whose child times start at zero), not the wall clock: a
# loaded Mac took 14.5 s of wall clock for the 3000-entry row. The unbounded judge (862 s) is user time.
# now: this shell's children's user CPU so far, as "<minutes> <seconds>"
now() { times > "$tmp/times.out"; { read -r _tl; read -r _tu _ts; } < "$tmp/times.out"; _tm=${_tu%%m*}; _tx=${_tu#*m}; t_now="$_tm ${_tx%s}"; }
under() { perl -e 'my ($a, $b, $c, $d, $s) = @ARGV; exit(($c * 60 + $d) - ($a * 60 + $b) < $s ? 0 : 1)' $1 $2 "$3"; }   # under <t0> <t1> <secs>
bigcp=""; i=1; while [ "$i" -le 3000 ]; do bigcp="$bigcp:/x/$i"; i=$((i + 1)); done
fewcp=""; i=1; while [ "$i" -le 40 ]; do fewcp="$fewcp:/x/$i"; i=$((i + 1)); done
tg40=""; i=1; while [ "$i" -le 40 ]; do tg40="${tg40}cd n$i; "; i=$((i + 1)); done
for way in short over; do
    now; t0=$t_now; spawn=1 guard_way "$way" "CDPATH=${bigcp#:} cd a; $mg"; now; t1=$t_now
    { [ "$rc" -eq 2 ] && case "$out" in *"more than 256 directories"*) true ;; *) false ;; esac && under "$t0" "$t1" 10; }
    ok=$?; report "guard ($way): a ${#bigcp}-byte CDPATH of 3000 entries blocks fast (user CPU $t0 -> $t1; rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-120))" "$ok"
    now; t0=$t_now; spawn=1 guard_way "$way" "CDPATH=${fewcp#:} true; $tg40$mg"; now; t1=$t_now
    { [ "$rc" -eq 2 ] && case "$out" in *"more than 1024 directory lookups"*) true ;; *) false ;; esac && under "$t0" "$t1" 30; }
    ok=$?; report "guard ($way): 40 targets x 41 bases pass the 1024-lookup cap and block in bounded time (user CPU $t0 -> $t1; rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-120))" "$ok"
done

# --- fix round 2 ---------------------------------------------------------------------------------
# I1: targets come only from real cd/pushd/-C words, unquoted as bash would; a $VAR the command does
# not assign and a $( ) substitution are skipped -- no false refusal in a repo that never adopted
passes "cd \"\$(git rev-parse --show-toplevel)\" && <merge>" "cd \"\$(git rev-parse --show-toplevel)\" && $mg"
passes "git -C \"\$PWD\" status && <merge>" "git -C \"\$PWD\" status && $mg"
passes "prose in a quoted --subject (\`cd docs\`)" "$mg --subject \"run \\\`cd docs\\\` first\""
passes "prose in a quoted --subject (cd - and cd ~root)" "$mg --subject 'then cd - and cd ~root'"
passes "cd \"\$HOME\"/x (under HOME, unadopted)" "cd \"\$HOME\"/x && $mg"
passes "a quoted piece joined to a literal one, into an unadopted repo" "echo hi; cd $tmp/'plain2'; $mg"
hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "cd \"\$(git rev-parse --show-toplevel)\" before a create" "cd \"\$(git rev-parse --show-toplevel)\" && $cr"
spawn=1 blocks "a \$VAR the command assigns, after export" "export D=$tmp/a; cd \"\$D\"/sub; $mg"
blocks "a \$VAR the command reads (read D)" "read -r D < /dev/null; cd \"\$D\"; $mg"
# I2: an inherited CDPATH whose entries do not hold the name leaves a relative leading cd provable
pcwd="$adopted" hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "in an adopted repo, cd sub before a create under CDPATH=/nonexistent" "cd sub && $cr" CDPATH=/nonexistent
# N5: a chain that already starts with cd is told to spell that cd plainly, not to put one first
spawn=1 guard_way short "cd -P $adopted && $mg"
ok=1; [ "$rc" -eq 2 ] && case "$out" in *"spell its directory literally"*) ok=0 ;; esac
report "guard (short): a leading cd -P is told to spell its directory literally (rc $rc; $(printf '%s' "$out" | head -1 | cut -c150-330))" "$ok"
# security I1: a redirection word between cd and its directory does not hide it
for rcmd in "cd 2>/dev/null $tmp/a; $mg" "cd 0</dev/null $tmp/a; $mg" "cd -P 2>&1 $tmp/a; $mg" "cd 2> /dev/null $tmp/a; $mg" "cd 2>/dev/null $tmp/a && $mg"; do
    ways="short mid over huge" blocks "a redirection before the directory: ${rcmd//$tmp/<tmp>}" "$rcmd"
done

# --- fix round 3 ---------------------------------------------------------------------------------
# B1: code the shell runs other than as a command word reaches the raw scan, which reads the cd inside
ways="short over" blocks "trap 'cd <adopted>' DEBUG" "trap 'cd $adopted' DEBUG; $mg"
ways="short over" blocks "x=eval; \$x 'cd <adopted>'" "x=eval; \$x 'cd $adopted'; $mg"
ways="short over" blocks "an alias that cds" "shopt -s expand_aliases; alias go='cd $adopted'
go; $mg"
spawn=1 ways="short over big" blocks "function f { cd <adopted>; }; f" "function f { cd $adopted; }; f; $mg"
ways="short over" blocks "function f { cd <adopted>; } && f && <merge>" "function f { cd $adopted; } && f && $mg"
ways="short over" blocks "builtin -- cd <adopted>" "builtin -- cd $adopted; $mg"
ways="short over" blocks "command -- cd <adopted>" "command -- cd $adopted; $mg"
# I1: the raw scan skips a \$NAME the command does not assign, as the words reader does
passes "cd \"\$WT\" && timeout 600 make test" "cd \"\$WT\" && timeout 600 make test; $mg"
spawn=1 passes "(cd \"\$WT\" && make) && <merge>" "(cd \"\$WT\" && make) && $mg"
passes "cd \"\$WT\" && python3 x.py" "cd \"\$WT\" && python3 x.py; $mg"
ways="huge" passes "cd \"\$WT\" && make test past the words reader's 64 KB" "cd \"\$WT\" && make test; $mg"
hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "cd \"\$WT\" && timeout 60 true before a create" "cd \"\$WT\" && timeout 60 true && $cr"
# I2 + security I1: a variable the command sets -- HOME and PWD included, the positional parameters,
# select, \${D:=} -- blocks
spawn=1 ways="short over" blocks "HOME=<adopted>; cd \"\$HOME\"" "HOME=$adopted; cd \"\$HOME\"; $mg"
ways="short over" blocks "HOME=<adopted>; cd ~" "HOME=$adopted; cd ~; $mg"
ways="short over" blocks "PWD=<adopted>; git -C \"\$PWD\" status" "PWD=$adopted; git -C \"\$PWD\" status; $mg"
ways="short over" blocks "set -- <adopted>; cd \"\$1\"" "set -- $adopted; cd \"\$1\"; $mg"
ways="short over" blocks "select d in <adopted>; do cd \"\$d\"" "select d in $adopted; do cd \"\$d\"; break; done; $mg"
ways="short over" blocks ": \${D:=<adopted>}; cd \$D" ": \${D:=$adopted}; cd \$D; $mg"

# --- fix round 4 ---------------------------------------------------------------------------------
# B1: a nameref onto CDPATH, and the shell's own result variables (BASH_REMATCH, $_, REPLY)
spawn=1 ways="short over" blocks "declare -n x=CDPATH; x=<parent>; cd a" "declare -n x=CDPATH; x=$tmp; cd a; $mg"
ways="short mid over huge" blocks "[[ <adopted> =~ (.*) ]]; cd \"\${BASH_REMATCH[1]}\"" "[[ $adopted =~ (.*) ]]; cd \"\${BASH_REMATCH[1]}\"; $mg"
spawn=1 ways="short over" blocks "echo <adopted>; cd \$_" "echo $adopted; cd \$_; $mg"
ways="short over" blocks "read <<< <adopted>; cd \$REPLY" "read <<< $adopted; cd \$REPLY; $mg"
# (round 4 made a command word built by an expansion block; round 5 reverted that -- see below --
# and `x=cd; $x <dir>`, `$'\x63d' <dir>`, which no text shows as a cd, are LOOP319)
passes "a command word that is a path built from \$( ) runs a program" "\"\$(git rev-parse --show-toplevel)\"/scripts/check.sh && $mg"
# correctness I1: prose in a quoted argument assigns nothing in the words reader
passes "cd \"\$WT\" with --subject \"fix for WT\"" "cd \"\$WT\" && make; $mg --subject \"fix for WT\""
passes "cd \"\$WT\" with --subject \"read WT from config\"" "cd \"\$WT\" && make; $mg --subject \"read WT from config\""
passes "cd \"\$dir\" with --subject \"use a temp dir for dir tests\"" "cd \"\$dir\" && make; $mg --subject \"use a temp dir for dir tests\""
passes "cd \"\$1\" with --subject \"set up CI\"" "cd \"\$1\" && make; $mg --subject \"set up CI\""
hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "cd \"\$WT\" before a create with --milestone \"fix for WT\"" "cd \"\$WT\" && make && $cr --milestone \"fix for WT\""
# correctness I2: a shell or interpreter name counts only as a command word
passes "grep -rn source . before a cd-like body" "cd \"\$WT\" && grep -rn source .; $mg --body 'then run cd -'"
passes "echo find | cat before a cd-like body" "cd \"\$WT\" && echo find | cat; $mg --body 'then run cd -'"
# N5: the intent for prose in the words reader -- nothing in a quoted body is a cd or an assignment
passes "a body of cd-like and assignment-like prose" "cd \"\$WT\" && make test; $mg --body 'set up CI: read WT, then cd - and cd [x], for dir in a b'"
# spec I1: without perl the raw scan cannot read assignments, so every \$VAR there blocks, and says so;
# the words reader needs no perl
noperl=$(devloop_path_sans_tool perl)
if devloop_path_has_tool "$noperl" perl || ! devloop_path_has_tool "$noperl" awk; then
    report "no-perl PATH: perl is gone and awk is not (vacuity guard)" 1
else
    guard_way short "(cd \"\$WT\" && make) && $mg" PATH="$noperl"
    ok=1; [ "$rc" -eq 2 ] && case "$out" in *"a variable it cannot check without perl"*) ok=0 ;; esac
    report "guard (short, no perl): the raw scan blocks an unassigned \$WT, naming perl (rc $rc; $(printf '%s' "$out" | head -1 | cut -c150-360))" "$ok"
    guard_way short "cd \"\$WT\" && make; $mg" PATH="$noperl"
    ok=1; [ "$rc" -eq 0 ] && [ -z "$out" ] && ok=0
    report "guard (short, no perl): control: the words reader passes an unassigned \$WT (rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-150))" "$ok"
fi

# --- fix round 5 ---------------------------------------------------------------------------------
# 1: a command word built by an expansion goes to the raw scan, as 8139d9a did, and passes when the
# text shows no cd -- no refusal of ordinary commands in any repo
for ecmd in '"$PY" -m pytest' '$MAKE test' '${GIT:-git} push' '"$EDITOR" notes.md' '$GH pr view 5' '"$(command -v python3)" x.py'; do
    ways="short over" passes "$ecmd before a merge" "$ecmd && $mg"
    hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "$ecmd before a create" "$ecmd && $cr"
done
# 2: a shell behind a wrapper's options (or an unknown wrapper) runs its string: the raw scan reads it
for wcmd in "timeout -s KILL 9 bash -c 'cd $adopted && $mg'" "stdbuf -o L bash -c 'cd $adopted && $mg'" \
    "flock -w 5 $tmp/lk bash -c 'cd $adopted && $mg'" "ionice -c3 bash -c 'cd $adopted && $mg'" "taskset 1 bash -c 'cd $adopted && $mg'"; do
    # (over and huge: on the short path the leading parse calls these provable and the cd inside the
    # bash -c string is not read -- base does the same; that is LOOP317)
    ways="over huge" blocks "${wcmd%% bash*} bash -c 'cd <adopted> && <merge>'" "$wcmd"
done
# 3: CDPATH named in prose is data; only a command that can assign it counts
passes "--body \"unset CDPATH first\" before a relative cd" "echo hi; cd sub; $mg --body \"unset CDPATH first\""
passes "--label \"unset CDPATH first\" before a relative cd" "echo hi; cd sub; $mg --label \"unset CDPATH first\""
ways="short over" blocks "declare -n x=CDPATH (block control)" "declare -n x=CDPATH; x=$tmp; cd a; $mg"

# --- fix round 6 ---------------------------------------------------------------------------------
# 1: any real word naming CDPATH counts again (for, ${CDPATH:=}); a quoted plain-text argument of a
# command that cannot assign it stays data (the round-5 prose controls above still pass)
spawn=1 ways="short over" blocks "for CDPATH in <parent>; do cd a" "for CDPATH in $tmp; do cd a; done; $mg"
ways="short over" blocks ": \${CDPATH:=<parent>}; cd a" ": \${CDPATH:=$tmp}; cd a; $mg"
# 2: inside a wrapper's segment every argument type counts, an expanded one may be a shell, and a
# shell's options and their values do not hide its code flag
for wcmd in "timeout 9 \"bash\" -c 'cd $adopted && $mg'" "nice -n 5 \$SHELL -c 'cd $adopted && $mg'" \
    "setarch x86_64 bash -l -c 'cd $adopted && $mg'" "setarch x86_64 bash -o pipefail -c 'cd $adopted && $mg'"; do
    ways="over huge" blocks "${wcmd%% -c*} -c 'cd <adopted> && <merge>'" "$wcmd"
done
# 3: a lookup never runs its argument: which / command -v / type python3 stay in the words reader
passes "which python3 before a cd-like body" "cd \"\$WT\" && which python3 && make; $mg --body 'then run cd -'"
passes "command -v python3 before a cd-like body" "cd \"\$WT\" && command -v python3 && make; $mg --body 'then run cd -'"
passes "type python3 before a cd-like body" "cd \"\$WT\" && type python3 && make; $mg --body 'then run cd -'"

# --- fix round 7 ---------------------------------------------------------------------------------
# 1: one segment-wide rule, no wrapper list: a shell or interpreter word of any quoting, or a word an
# expansion builds, followed by a code flag runs a string -- the raw scan reads it
for wcmd in "uv run \"\$SHELL\" -c 'cd $adopted && $mg'" "chronic \$SHELL -c 'cd $adopted && $mg'" \
    "trickle -d 100 \"bash\" -c 'cd $adopted && $mg'" "env \"bash\" -c 'cd $adopted && $mg'" "xargs \$SHELL -c 'cd $adopted && $mg'"; do
    ways="over huge" blocks "${wcmd%% -c*} -c 'cd <adopted> && <merge>'" "$wcmd"
done
spawn=1 passes "grep bash file before a cd-like body" "cd \"\$WT\" && grep bash file; $mg --body 'then run cd -'"
# 2: an expansion that only reads CDPATH, or a quoted argument naming it, changes nothing
passes "--body \"CDPATH was \$X\" before a relative cd" "echo hi; cd sub; $mg --body \"CDPATH was \$X\""
passes "echo \"CDPATH is \$CDPATH\"; cd sub" "echo \"CDPATH is \$CDPATH\"; cd sub; $mg"
passes "echo \$CDPATH; cd sub" "echo \$CDPATH; cd sub; $mg"
ways="short over" blocks "read CDPATH; cd a (block control)" "read CDPATH < /dev/null; cd a; $mg"

# --- fix round 8 ---------------------------------------------------------------------------------
# 1: a shell or interpreter word with no code flag and no script file after it reads its code from
# stdin (a here-string, a pipe, a heredoc, -s): the raw scan reads the text
for scmd in "uv run bash <<< 'cd $adopted && $mg'" "echo 'cd $adopted && $mg' | uv run bash" "uv run bash <<E
cd $adopted && $mg
E" "uv run bash -s <<< 'cd $adopted && $mg'"; do
    ways="over huge" blocks "a stdin-fed shell: $(printf '%s' "${scmd//$adopted/<adopted>}" | tr '\n' ' ' | sed "s/$w/<merge>/g")" "$scmd"
done
# (addendum) a shell named by an expansion reads stdin too, when the segment's stdin is fed (a pipe,
# <<<, <<, <); an `echo "$X"` ending an unfed segment stays in the words reader
for scmd in "echo 'cd $adopted && $mg' | uv run \"\$SHELL\"" "uv run \"\$SHELL\" <<< 'cd $adopted && $mg'"; do
    ways="over huge" blocks "a stdin-fed shell by expansion: $(printf '%s' "${scmd//$adopted/<adopted>}" | sed "s/$w/<merge>/g")" "$scmd"
done
passes "echo \"\$X\" ending a segment" "cd \"\$WT\" && echo \"\$X\"; $mg"
passes "cat \"\$F\" | grep \"\$P\"" "cd \"\$WT\" && cat \"\$F\" | grep \"\$P\"; $mg"
passes "sort < \"\$F\"" "cd \"\$WT\" && sort < \"\$F\"; $mg"
passes "mywrap bash s.sh (a script file) before a cd-like body" "cd \"\$WT\" && mywrap bash s.sh; $mg --body 'then run cd -'"
# 2: the raw scan reads a quoted target whole: a directory name with a space is no unpaired quote
mkdir -p "$tmp/pl dir"
passes "(cd \"<dir with a space>\" && make)" "(cd \"$tmp/pl dir\" && make); $mg"
passes "python3 x.py; cd \"<dir with a space>\"" "python3 x.py; cd \"$tmp/pl dir\"; $mg"
passes "grep \"\$PAT\" -e x f; cd \"<dir with a space>\"" "grep \"\$PAT\" -e x f; cd \"$tmp/pl dir\"; $mg"
passes "sort \"\$F\" -c; cd \"<dir with a space>\"" "sort \"\$F\" -c; cd \"$tmp/pl dir\"; $mg"
ways="huge" passes "(cd \"<dir with a space>\" && make) past 64 KB" "(cd \"$tmp/pl dir\" && make); $mg"
ways="huge" passes "python3 x.py; cd \"<dir with a space>\" past 64 KB" "python3 x.py; cd \"$tmp/pl dir\"; $mg"
ways="huge" passes "grep \"\$PAT\" -e x f; cd \"<dir with a space>\" past 64 KB" "grep \"\$PAT\" -e x f; cd \"$tmp/pl dir\"; $mg"
ways="huge" passes "sort \"\$F\" -c; cd \"<dir with a space>\" past 64 KB" "sort \"\$F\" -c; cd \"$tmp/pl dir\"; $mg"
# ...and the round-1 blocks hold there too: the newline-named link and CDPATH="<dir with a space>"
ways="huge" blocks "the quoted newline-named link past 64 KB" "echo hi; cd \"$nlb\"; $mg"
ways="huge" blocks "CDPATH=\"<dir with a space>\" cd a past 64 KB" "CDPATH=\"$tmp/my dir\" cd a; $mg"
ways="short over huge" blocks "an unpaired quote in a raw-scanned target" "(cd \"$tmp/a); $mg"

# --- fix round 9 ---------------------------------------------------------------------------------
# the invariant: a literal target base would judge is always judged, whatever the reader made of the
# command -- a group, loop or if whose redirection feeds a shell, stdin named as the script, and a
# quoted raw target that would swallow a later real cd
for ucmd in "{ uv run \"\$SHELL\"; } <<< 'cd $adopted && $mg'" \
    "for i in 1; do uv run \"\$SHELL\"; done <<< 'cd $adopted && $mg'" \
    "if true; then uv run \"\$SHELL\"; fi <<< 'cd $adopted && $mg'" \
    "while read -r l; do uv run \"\$SHELL\"; done <<E
cd $adopted && $mg
E" \
    "echo \"cd 'x\"; cd $adopted; $mg; echo \"y'\""; do
    ways="short over huge" blocks "$(printf '%s' "${ucmd//$adopted/<adopted>}" | tr '\n' ' ' | sed "s/$w/<merge>/g")" "$ucmd"
done
# stdin named as the script file (/dev/stdin, /dev/fd/0, -) keeps the watch open: over and huge (on the
# short path the leading parse calls `uv run bash ...` provable and no scan runs, as on base: LOOP317)
for ucmd in "uv run bash /dev/stdin <<< 'cd $adopted && $mg'" "uv run bash /dev/fd/0 <<< 'cd $adopted && $mg'" "uv run bash - <<< 'cd $adopted && $mg'"; do
    ways="over huge" blocks "$(printf '%s' "${ucmd//$adopted/<adopted>}" | sed "s/$w/<merge>/g")" "$ucmd"
done

# --- fix round 10 --------------------------------------------------------------------------------
# 1: an option or redirection word ending a line never takes the next line's cd as its directory --
# the union reads base's own pattern exactly, and the reader skips such words on one line only
for ncmd in "cd -P
cd $adopted; $mg" "cd 2>/dev/null
cd $adopted; $mg" "pushd -n
cd $adopted; $mg"; do
    ways="short over huge" blocks "$(printf '%s' "${ncmd//$adopted/<adopted>}" | tr '\n' ' ' | sed "s/$w/<merge>/g")" "$ncmd"
done
# 2: the union's targets are judged as base judged them: on the short path from the payload cwd only,
# never from a directory the reader's real cd reached -- prose naming `a` after `cd <parent>` passes,
# as on base; over the cap base tried later targets from earlier ones, and so does the union
spawn=1 ways="short mid" passes "cd <parent>; <merge> --body \"then cd a to test\"" "cd $tmp; $mg --body \"then cd a to test\""
ways="over" blocks "cd <parent>; <merge> --body \"then cd a to test\" over the cap, as base did" "cd $tmp; $mg --body \"then cd a to test\""
hook="$plugin_root/hooks/check-pre-pr.sh" ways=short passes "cd <parent>; make; <create> --body 'then cd a/sub and run'" "cd $tmp; make; $cr --body 'then cd a/sub and run'"

# --- fix round 11 --------------------------------------------------------------------------------
# a literal target that is there but cannot be entered blocks (base's hook_config_present answered
# "maybe" for it). Root can enter a mode-000 directory, so the guard runs as uid 65534 (setpriv), in a
# private scratch dir owned by it; skipped, with a note, without root or setpriv.
# It runs only when TMPDIR's parents are searchable by others; the guard runs from a copy of the plugin in
# that scratch dir, so where the checkout lives does not matter.
noacc_ok=1
if [ "$(id -u)" -ne 0 ] || ! command -v setpriv >/dev/null 2>&1; then
    noacc_ok=0; echo "ok - skipped: a cd into a directory it cannot enter (needs root and setpriv to run the guard as uid 65534)"
fi
if [ "$noacc_ok" -eq 1 ]; then
    ptmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-noacc.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
    trap 'chmod -R u+rwx "$ptmp" 2>/dev/null; rm -rf "${ptmp:?}"; rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
    chmod 755 "$ptmp" && chown 65534:65534 "$ptmp" || noacc_ok=0
    # uid 65534 must reach the private dir and read the plugin: every parent searchable by others
    d="$ptmp"; while [ "$noacc_ok" -eq 1 ] && [ "$d" != "/" ] && [ -n "$d" ]; do
        d="${d%/*}"; [ -n "$d" ] || d=/
        case "$(ls -ld "$d" 2>/dev/null)" in d????????[xt]*) ;; *) noacc_ok=0 ;; esac
    done
    [ "$noacc_ok" -eq 1 ] || echo "ok - skipped: a cd into a directory it cannot enter (the scratch dir's parents are not searchable by uid 65534)"
fi
if [ "$noacc_ok" -eq 1 ]; then
    cp -R "$plugin_root" "$ptmp/plugin" && chmod -R a+rX "$ptmp/plugin" || noacc_ok=0
    [ "$noacc_ok" -eq 1 ] || echo "ok - skipped: a cd into a directory it cannot enter (the plugin could not be copied for uid 65534)"
fi
if [ "$noacc_ok" -eq 1 ]; then
    grt65534="$ptmp/plugin/hooks/guard-risk-tier.sh"
    asnobody() { setpriv --reuid=65534 --regid=65534 --clear-groups env HOME="$ptmp" TMPDIR="$ptmp" GIT_CONFIG_GLOBAL=/dev/null "$@"; }
    asnobody /bin/bash -c 'mkdir -p "$1/T/plain" "$1/T/noacc" "$1/T/acc" && git init -q "$1/T/plain" && chmod 000 "$1/T/noacc"' _ "$ptmp"
    noacc_way() { # noacc_way <short|over> <dir> -- the guard, as uid 65534, from T/plain; sets rc and out
        local c="echo x; cd $ptmp/T/$2; $mg"
        [ "$1" = over ] && c="$over_pad
$c"
        python3 -c 'import json,sys; sys.stdout.write(json.dumps({"tool_input": {"command": sys.argv[1]}, "cwd": sys.argv[2]}))' "$c" "$ptmp/T/plain" > "$ptmp/payload.json"
        chmod 644 "$ptmp/payload.json"
        # shellcheck disable=SC2086 # $legs is a list of env assignments
        out=$(cd "$ptmp/T/plain" && asnobody $legs /bin/bash "$grt65534" < "$ptmp/payload.json" 2>&1); rc=$?
    }
    for way in short over; do
        noacc_way "$way" noacc
        ok=1; [ "$rc" -eq 2 ] && case "$out" in *BLOCKED*) ok=0 ;; esac
        report "guard ($way, uid 65534): a cd into a directory it cannot enter blocks (rc $rc; $(printf '%s' "$out" | head -1 | cut -c150-330))" "$ok"
        noacc_way "$way" acc
        ok=1; [ "$rc" -eq 0 ] && [ -z "$out" ] && ok=0
        report "guard ($way, uid 65534): control: the same cd into an enterable unadopted directory passes (rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-150))" "$ok"
    done
fi

[ "$fail" -eq 0 ] || { echo "check-run-dir-shapes: $fail FAILED" >&2; exit 1; }
echo "check-run-dir-shapes: all passed"
