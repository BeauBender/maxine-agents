#!/bin/bash
# tests/check-merge-own-command.sh -- selftest for LOOP141: "merge must be its
# own command". Covers plugins/maxine-agents/lib/merge-cmd.sh (devloop_merge_scan's
# own-command shape scan: DL_MERGE_OWN_BAD / DL_MERGE_OWN_WHY) and the block in
# plugins/maxine-agents/hooks/guard-risk-tier.sh.
#
# The guard can reason about exactly ONE merge shape: a `gh pr merge` (or a REST
# PUT .../pulls/<n>/merge) at a command position of the top-level shell. A merge
# spelled any other way -- as the right-hand side of a pipe, inside $( ), backticks
# or ( ), or as text handed to an interpreter (`sh -c "gh pr merge 6"`, eval, a
# pipe into sh) -- is refused (reason=merge-not-own-command) instead of skipped.
# Quoted MENTIONS stay free: a commit message, an echo, a gh issue/pr body.
#
# LOOP346: the shape tables run IN-PROCESS: tbl <shape> sets rc/out from tests/lib/merge-cmd-table.sh
# (lib/merge-cmd.sh sourced once, the guard's own steps in the guard's order) instead of one guard-risk-tier.sh
# spawn per row. The hook wiring stays covered by the sampled end-to-end spawns in the "sampled hook spawns"
# section near the end of this file, at least one per shape class: pipe right-hand side, sh -c / eval / ssh /
# bash -lc wrapper, $( ) / backtick / ( ) nesting, here-string and pipe into an interpreter, wrapper words
# (env, sudo, timeout, xargs), gh flags before pr (-R, --repo), a path-prefixed gh, a REST PUT merge, a
# GraphQL merge (mutation, query file, command substitution, padded past 4096), and the free classes (quoted
# mention, filter pipeline, ordinary continuation). A shape over the guard's 32 KB scan cap is spawned too.
# MAXINE_AGENTS_TABLE_CROSSCHECK=1 spawns the hook for every table row as well and fails on any disagreement.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution.
# `set -u` only. No network; gh is absent (hermetic PATH).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/guard-risk-tier.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in
# MAXINE_AGENTS_SHADOW_LIST; the EXIT trap removes exactly those. The list is a
# file outside $tmp because the libs may run before $tmp exists. Set after
# the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars; exported so a
# child that sources a lib appends to the same file.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/no-gh-path.sh"
PATH="$MAXINE_AGENTS_PATH_SANS_GH"
# the tier/merge legs have their own selftests: pin them out of the way here
export MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' MAXINE_AGENTS_MERGE_REQUIRES='[]' MAXINE_AGENTS_MERGE_CICHECKS=off
export MAXINE_AGENTS_RISK_GATE=advisory

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-merge-own-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_contains() {
    case "$3" in *"$2"*) report "$1" 0 ;; *) report "$1 (expected [$2] in [$3])" 1 ;; esac
}
check_lacks() {
    case "$3" in *"$2"*) report "$1 (did not expect [$2] in [$3])" 1 ;; *) report "$1" 0 ;; esac
}

work="$tmp/work"
make_fixture_repo "$work" '{"enabled":true,"kanban":{"source":"files"}}'

jesc() { printf '%s' "$1" | perl -0777 -pe 's/\\/\\\\/g; s/"/\\"/g; s/\n/\\n/g; s/\t/\\t/g'; }
# run_hook <command> [env...] -> merged stdout+stderr; the caller reads $? of the $(...)
run_hook() {
    local c="$1"; shift
    printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$(jesc "$c")" "$work" \
        | (cd "$work" && env "$@" "$hook") 2>&1
}

# tbl <shape> -> rc and out as the hook gives them (in-process table; a shape over the guard's 32 KB scan cap
# only a real hook run can judge, so it is spawned). MAXINE_AGENTS_TABLE_CROSSCHECK=1 also spawns and compares.
. "$script_dir/lib/merge-cmd-table.sh"
mct_init "$plugin_root"
tbl() {
    local t_rc t_out
    mct_emulate "$1"
    if [ "$rc" -eq 3 ]; then out=$(run_hook "$1"); rc=$?; return 0; fi
    if [ "${MAXINE_AGENTS_TABLE_CROSSCHECK:-0}" = 1 ]; then
        t_rc=$rc; t_out=$out
        out=$(run_hook "$1"); rc=$?
        [ "$rc" -eq "$t_rc" ] || report "crosscheck: [$1] table rc=$t_rc hook rc=$rc" 1
        case "$t_out" in *"reason=merge-not-own-command"*) case "$out" in *"reason=merge-not-own-command"*) ;; *) report "crosscheck: [$1] table own-command, hook: $out" 1 ;; esac ;; esac
        case "$out" in *"reason=merge-not-own-command"*) case "$t_out" in *"reason=merge-not-own-command"*) ;; *) report "crosscheck: [$1] hook own-command, table: $t_out" 1 ;; esac ;; esac
    fi
}

# --- red before the fix: each shape is refused with the new reason ------------
for shape in \
    'true | gh pr merge 6 --squash' \
    'sh -c "gh pr merge 6 --squash"' \
    'gh pr merge 5 --squash ; echo $(gh pr merge 6 --squash)' \
    'echo $(gh pr merge 6 --squash)' \
    'echo `gh pr merge 6 --squash`' \
    '(gh pr merge 6 --squash)' \
    'x=$(gh pr merge 6 --squash)' \
    'bash -c '"'"'gh pr merge 6 --squash'"'" \
    'bash -lc "echo hi; gh pr merge 6"' \
    'eval "gh pr merge 6 --squash"' \
    'env sh -c "gh pr merge 6"' \
    'ssh host "gh pr merge 6"' \
    'git commit -m "$(gh pr merge 6 --squash)"' \
    'echo "gh pr merge 6 --squash" | sh' \
    'echo "gh pr merge 6 --squash" | xargs -0 bash -c' \
    'sh -c "gh api -X PUT repos/o/r/pulls/6/merge"' \
    'echo $(gh api -X PUT repos/o/r/pulls/6/merge)' \
    'true | gh api -X PUT repos/o/r/pulls/6/merge' \
    'bash <<< "gh pr merge 6"' \
    'echo "gh pr merge 6" | tee /dev/null | sh' \
    'echo "gh pr merge 6" | { sh; }' \
    'echo "gh pr merge 6" | (sh)' \
    'echo "gh pr merge 6" | nice -n 5 sh' \
    'echo "gh pr merge 6" | timeout 60 sh' \
    'git log -1 --format="gh pr merge 6" | tee /dev/null | bash' \
    'echo "gh pr merge 6" | tee /dev/null | env FOO=1 bash' \
    'echo "gh pr merge 6" | sudo -u root sh' \
    'echo "gh pr merge 6" | timeout -s KILL 60 bash' \
    'echo "gh pr merge 6" | (cat; sh)' \
    'echo "gh pr merge 6" | { tee /dev/null; bash; }' \
    'echo "gh pr merge 6" | cat | stdbuf -oL zsh' \
    'echo "gh pr merge 6" | nohup /bin/sh' \
    'echo "gh pr merge 6" | tee /dev/null | xargs -I{} echo {}' \
    'true | /opt/homebrew/bin/gh pr merge 6 --squash' \
    'echo "gh pr merge 6" | /usr/bin/env bash' \
    'echo "gh pr merge 6" | while read l; do eval "$l"; done' \
    'echo "gh pr merge 6" | awk "{system(\$0)}"' \
    'echo "gh pr merge 6" | tee >(sh)' \
    'echo "gh pr merge 6" | busybox sh' \
    'echo "gh pr merge 6" | env -S "bash -s"' \
    'echo "gh pr merge 6" | sudo -s' \
    'echo "gh pr merge 6" | sort --compress-program=sh' \
    'echo "gh pr merge 6" | rg --pre sh merge' \
    'echo "gh pr merge 6" | some-unknown-tool' \
    'echo "gh pr merge 6" 2>&1 | sh' \
    'echo "gh pr merge 6" >&2 | sh' \
    'echo "gh pr merge 6" &>/dev/null | sh' \
    'echo "gh pr merge 6" 2>&1 | cat | bash' \
    'echo "gh pr merge 6" | sort --compr=sh -S 1' \
    'echo "gh pr merge 6" | sort --co sh' \
    'echo "gh pr merge 6" | env -iS "sh -s /cat"' \
    'echo "gh pr merge 6" | env --split "sh -s /cat"' \
    'echo "gh pr merge 6" | exec -a cat sh' \
    'echo "gh pr merge 6" | sudo --user cat sh' \
    'echo "gh pr merge 6" | sudo -Es' \
    'gh -R o/r pr merge 6 --squash' \
    'gh --repo o/r pr merge 6 --squash' \
    'gh --repo=o/r pr merge 6 --squash' \
    'gh pr -R o/r merge 6 --squash' \
    'gh pr --repo=o/r merge 6' \
    'gh pr --match-head-commit abc merge 6' \
    'git push && gh -R o/r pr merge 6' \
    '/opt/homebrew/bin/gh -R o/r pr merge 6' \
    'x=$(gh -R o/r pr merge 6)' \
    'echo `gh --repo o/r pr merge 6`' \
    'sh -c "gh -R o/r pr merge 6"' \
    'gh $FLAGS pr merge 6' \
    'gh --subject pr pr merge 6' \
    'gh -t pr pr merge 6 --squash' \
    'gh -b pr pr merge 6' \
    'gh --match-head-commit pr pr merge 6' \
    'gh -t "pr" pr merge 6' \
    'x=$(gh --subject pr pr merge 6)' \
    "bash -c 'gh --subject pr pr merge 6'"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "[$shape] is refused (exit 2)" 0 || report "[$shape] is refused (rc=$rc out=$out)" 1
    check_contains "[$shape] says merge must be its own command" "merge must be its own command" "$out"
    check_contains "[$shape] reason=merge-not-own-command" "reason=merge-not-own-command" "$out"
done
# LOOP201 (#339): the wrapper and spelling shapes the card lists, in their merge form, each pinned as gated
# (all were already gated at 2fb08ef: refused as not its own command, or held unresolved since gh is absent),
# and their mentions (echo, a commit message, a data heredoc in one payload) still pass
for shape in \
    'env -C /x gh pr merge 6 --squash' \
    'env --chdir=/x gh pr merge 6 --squash' \
    'timeout 60 gh pr merge 6 --squash' \
    'nice gh pr merge 6 --squash' \
    'stdbuf -oL gh pr merge 6 --squash' \
    'sudo -u me gh pr merge 6 --squash' \
    '/usr/bin/env gh pr merge 6 --squash' \
    'xargs gh pr merge 6 --squash' \
    'gh -R o/r pr merge 6 --squash' \
    'gh --repo o/r pr merge 6 --squash' \
    "gh pr mer''ge 6 --squash" \
    "bash <<< 'gh pr merge 6 --squash'" \
    'gh api -X PUT repos/o/r/pulls/6/merge' \
    'gh api repos/o/r/pulls/6/merge --method PUT'
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP201: [$shape] is gated (exit 2)" 0 || report "LOOP201: [$shape] is gated (rc=$rc out=$out)" 1
done
nl201='
'
# (an unquoted `echo gh pr merge 6`, and a heredoc body LINE that starts with the merge, are refused as the guard's
# documented accepted false positives: the tokenizer counts the words, the raw reader sees a line start)
for shape in 'echo "gh pr merge 6 --squash"' 'git commit -m "gh pr merge 6 --squash"' "cat <<'EOF'${nl201}notes: gh pr merge 6 --squash${nl201}EOF"; do
    tbl "$shape"
    [ "$rc" -eq 0 ] && report "LOOP201: the mention [$shape] passes" 0 || report "LOOP201: the mention [$shape] passes (rc=$rc out=$out)" 1
done
# it also refuses in every gate mode but off (the review/merge legs are not tier logic)
out=$(run_hook 'sh -c "gh pr merge 6"' MAXINE_AGENTS_RISK_GATE=block); rc=$?
[ "$rc" -eq 2 ] && report "risk.gate=block: refused too" 0 || report "risk.gate=block: rc=$rc" 1
out=$(run_hook 'sh -c "gh pr merge 6"' MAXINE_AGENTS_RISK_GATE=off); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "risk.gate=off: silent (the whole guard is off)" 0 || report "risk.gate=off: rc=$rc out=$out" 1

# --- the scan itself: a merge in a pipeline is flagged; a head-of-pipeline one is not
scan() { # scan <command> -> "count|own_bad"
    (. "$plugin_root/lib/merge-cmd.sh"; devloop_merge_scan "$1"; printf '%s|%s' "$DL_MERGE_COUNT" "${DL_MERGE_OWN_BAD:-unset}")
}
check_contains "scan: 'gh pr merge 6' is one merge, own-command" "1|0" "$(scan 'gh pr merge 6 --squash')"
check_contains "scan: '... && gh pr merge 6' is one merge, own-command" "1|0" "$(scan 'git push && gh pr merge 6 --squash')"
check_contains "scan: 'gh pr merge 6 | cat' (head of the pipeline) is own-command" "1|0" "$(scan 'gh pr merge 6 --squash | cat')"
check_contains "scan: 'true | gh pr merge 6' is a merge, but not own-command" "1|1" "$(scan 'true | gh pr merge 6 --squash')"
check_contains "scan: '|| gh pr merge 6' is not a pipe" "1|0" "$(scan 'false || gh pr merge 6 --squash')"
check_contains "scan: 'true & gh pr merge' (background) is own-command" "1|0" "$(scan 'true & gh pr merge 6 --squash')"
check_contains "scan: 'gh pr merge 6 2>&1 | tee log' (merge heads the pipeline) is own-command" "1|0" "$(scan 'gh pr merge 6 --squash 2>&1 | tee log')"
# LOOP157 security round 2 (B3): only an UNQUOTED, unescaped > or < glues a following &;
# a quoted/escaped one is a plain word and the & still backgrounds it, so the merge is seen
check_contains "scan: 'true \">\"&gh pr merge 6' still sees the merge" "1|0" "$(scan 'true ">"&gh pr merge 6 --admin')"
check_contains "scan: 'true \\>&gh pr merge 6' still sees the merge" "1|0" "$(scan 'true \>&gh pr merge 6')"
check_contains "scan: 'x=\">\"&gh pr merge 6' still sees the merge" "1|0" "$(scan 'x=">"&gh pr merge 6')"
check_contains "scan: \"true '<'&gh pr merge 6\" still sees the merge" "1|0" "$(scan "true '<'&gh pr merge 6")"
check_contains "scan: 'echo a &>/dev/null; gh pr merge 6' (&> redirection) still sees the merge" "1|0" "$(scan 'echo a &>/dev/null; gh pr merge 6')"
check_contains "scan: 'if ..; then gh pr merge' is own-command" "1|0" "$(scan 'if true; then gh pr merge 6 --squash; fi')"
check_contains "scan: a quoted mention in git commit is inert" "0|0" "$(scan 'git commit -m "docs: gh pr merge notes"')"
# LOOP228 (#395): gh's flags before pr, or flags between pr and merge, are a merge the guard cannot read
# (its PR and pin are read after `gh pr merge`): flagged, never counted as a checkable merge
check_contains "scan: 'gh -R o/r pr merge 6' is flagged, not counted" "0|1" "$(scan 'gh -R o/r pr merge 6')"
check_contains "scan: 'gh pr --repo o/r merge 6' is flagged, not counted" "0|1" "$(scan 'gh pr --repo o/r merge 6')"
check_contains "scan: 'gh -R o/r pr list --search merge' is no merge" "0|0" "$(scan 'gh -R o/r pr list --search merge')"
check_contains "scan: 'gh -R o/r pr view 6' is no merge" "0|0" "$(scan 'gh -R o/r pr view 6')"
# the walk is capped at 32 words: past it a command that says merge is flagged, one that does not is not
pad228=""; n228=0; while [ "$n228" -lt 40 ]; do pad228="$pad228 -x v"; n228=$((n228 + 1)); done
check_contains "scan: gh with 40 flag pairs before pr merge is flagged (past the walk cap)" "0|1" "$(scan "gh$pad228 pr merge 6")"
check_contains "scan: gh with 40 flag pairs and no merge anywhere is not flagged" "0|0" "$(scan "gh$pad228 pr view 6")"
# past the cap, a merge quote-split or escaped (m'e'rge, me\rge) is still read as one (correctness I3)
pad228=""; n228=0; while [ "$n228" -lt 17 ]; do pad228="$pad228 -R o/r"; n228=$((n228 + 1)); done
check_contains "scan: gh with 17x -R o/r before pr m'e'rge 6 is flagged (past the walk cap)" "0|1" "$(scan "gh$pad228 pr m'e'rge 6")"
check_contains "scan: gh with 17x -R o/r before pr me\\rge 6 is flagged (past the walk cap)" "0|1" "$(scan "gh$pad228 pr me\\rge 6")"
# a pr value word: both readings (security B2)
check_contains "scan: 'gh --subject pr pr merge 6' is flagged, not counted" "0|1" "$(scan 'gh --subject pr pr merge 6')"
# ...and the cap keeps a padded `gh -x gh -x ...` (each gh a value of the flag before it) linear: uncapped,
# every gh walked to the end of the command. The bound is CPU time, not the clock
# cpu_s <cmd> [args...]: the user+sys seconds it takes; a busy machine makes it wait, not work
cpu_s() {
    local TIMEFORMAT='%U %S' LC_ALL=C
    { time "$@" >/dev/null 2>&1; } 2>&1 | awk '{ print $1 + $2 }'
}
pad228=""; n228=0; while [ "$n228" -lt 1500 ]; do pad228="$pad228 gh -x"; n228=$((n228 + 1)); done
t228=$(cpu_s scan "echo$pad228 merge")
perl -e 'exit($ARGV[0] > 0 && $ARGV[0] <= 8 ? 0 : 1)' "$t228" && report "scan: a padded gh -x gh -x ... command scans within 8 s CPU (${t228}s)" 0 || report "scan: padded gh -x run took ${t228}s CPU" 1

# --- the normal single merge is unchanged: it reaches the existing tier logic ----
# it reaches the tier logic: gh is absent here, so PR 6 cannot be resolved, and an unclassifiable
# head is held under advisory too (LOOP171) -- [reason=unresolved], never an own-command block
out=$(run_hook 'gh pr merge 6 --squash'); rc=$?
case "$out" in *"reason=unresolved"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; } && report "single 'gh pr merge 6 --squash' (advisory) reaches the tier logic" 0 || report "single merge (advisory) rc=$rc out=$out" 1
check_contains "...with the tier logic's own notice" "cannot resolve PR '6'" "$out"
check_lacks "...and not the own-command reason" "merge-not-own-command" "$out"
out=$(run_hook 'gh pr merge 6 --squash' MAXINE_AGENTS_RISK_GATE=block); rc=$?
[ "$rc" -eq 2 ] && report "single merge (block) is blocked by the tier logic as before" 0 || report "single merge (block) rc=$rc out=$out" 1
check_contains "...for the tier reason (unresolvable head)" "cannot be tiered" "$out"
check_lacks "...and not the own-command reason" "merge-not-own-command" "$out"
out=$(run_hook 'git push && gh pr merge 6 --squash'); rc=$?
check_lacks "'git push && gh pr merge 6' after && is not an own-command block" "merge-not-own-command" "$out"
out=$(run_hook 'gh pr merge 6 --squash | cat'); rc=$?
check_lacks "'gh pr merge 6 | cat' (merge heads the pipeline) is not an own-command block" "merge-not-own-command" "$out"
out=$(run_hook 'gh pr merge 6 --squash --body "see gh pr merge docs"'); rc=$?
check_lacks "a --body mentioning the command on the merge itself is not an own-command block" "merge-not-own-command" "$out"

# --- a path-prefixed gh is the command word too (LOOP141 review; #222's reading) ----
check_contains "scan: '/opt/homebrew/bin/gh pr merge 6' is one merge, own-command" "1|0" "$(scan '/opt/homebrew/bin/gh pr merge 6 --squash')"
check_contains "scan: 'git push && ./bin/gh pr merge 6' is one merge" "1|0" "$(scan 'git push && ./bin/gh pr merge 6 --squash')"
check_contains "scan: a path-prefixed gh api PUT merge is a merge" "1|0" "$(scan '/usr/local/bin/gh api -X PUT repos/o/r/pulls/6/merge')"
out=$(run_hook '/opt/homebrew/bin/gh pr merge 6 --squash'); rc=$?
case "$out" in *"reason=unresolved"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; } && report "path-prefixed gh merge (advisory) reaches the tier logic" 0 || report "path-prefixed merge (advisory) rc=$rc out=$out" 1
check_contains "...with the tier logic's own notice" "cannot resolve PR '6'" "$out"
out=$(run_hook '/opt/homebrew/bin/gh pr merge 6 --squash' MAXINE_AGENTS_RISK_GATE=block); rc=$?
[ "$rc" -eq 2 ] && report "path-prefixed gh merge (block) is blocked by the tier logic" 0 || report "path-prefixed merge (block) rc=$rc out=$out" 1
check_contains "...for the tier reason (unresolvable head)" "cannot be tiered" "$out"
. "$plugin_root/lib/merge-cmd.sh"
devloop_is_pr_merge_cmd '/opt/homebrew/bin/gh pr merge 6 --squash' && report "devloop_is_pr_merge_cmd sees a path-prefixed gh" 0 || report "devloop_is_pr_merge_cmd missed a path-prefixed gh" 1
devloop_is_pr_merge_cmd 'git push && /usr/bin/gh pr merge 6' && report "devloop_is_pr_merge_cmd sees a path-prefixed gh after &&" 0 || report "devloop_is_pr_merge_cmd missed it after &&" 1
# LOOP157 review: a word after a redirection operator is never taken for the PR (a here-string
# is stdin: `gh pr merge <<< 7` merges the current branch's PR, not 7); the operator itself is
# returned, which never resolves, so the guard fails closed
[ "$(devloop_merge_pr_arg 'gh pr merge 6 --squash 2>&1')" = "6" ] && report "pr arg: '6 ... 2>&1' gives 6" 0 || report "pr arg: '6 ... 2>&1' gave '$(devloop_merge_pr_arg 'gh pr merge 6 --squash 2>&1')'" 1
for prshape in 'gh pr merge <<< 7 --squash' 'gh pr merge --squash <<< 7' 'gh pr merge >& 7' 'gh pr merge <> 7'; do
    [ "$(devloop_merge_pr_arg "$prshape")" != "7" ] && report "pr arg: [$prshape] does not read 7 as the PR" 0 || report "pr arg: [$prshape] read 7 as the PR" 1
done
devloop_is_pr_merge_cmd 'echo /opt/gh pr merge' && report "devloop_is_pr_merge_cmd: an argument ending in /gh is not the command word" 1 || report "devloop_is_pr_merge_cmd ignores a mention" 0

# --- a pipeline stage that is not an interpreter stays free, wrappers and groups included
for shape in \
    'echo "gh pr merge 6" | tee /dev/null | cat' \
    'echo "gh pr merge 6" | nice -n 5 cat' \
    'echo "gh pr merge 6" | timeout 60 grep merge' \
    'echo "gh pr merge 6" | { cat; }' \
    'echo "gh pr merge 6" | (grep merge)' \
    'echo "gh pr merge 6" | env LC_ALL=C sort | uniq' \
    'git log -1 --format="gh pr merge 6" | tee /dev/null | wc -l' \
    'echo "gh pr merge 6" | sort -u | uniq -c' \
    'echo "gh pr merge 6" | /usr/bin/grep -c merge | wc -l' \
    'echo "gh pr merge 6" | cut -d" " -f1 | tr a-z A-Z' \
    'echo "{}" | jq . | head -1' \
    'echo "gh pr merge 6" | tee /tmp/x.log | cat' \
    'echo "gh pr merge 6" 2>&1 | cat' \
    'echo "gh pr merge 6" | sudo -u root cat' \
    'echo "gh pr merge 6" | env -i LC_ALL=C sort' \
    'echo "gh pr merge 6" | stdbuf -oL grep merge'
do
    tbl "$shape"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "mention [$shape] is not blocked" 0 || report "mention [$shape] blocked or noisy (rc=$rc out=$out)" 1
done

# --- quoted mentions stay unblocked (silent exit 0) ------------------------------
for shape in \
    'git commit -m "docs: mention gh pr merge in the README"' \
    "git commit -m 'docs: gh pr merge is wrapped by the guard'" \
    'echo "run gh pr merge later"' \
    'printf "%s\n" "then gh pr merge 6"' \
    'gh issue comment 5 --body "when green: gh pr merge 6 --squash"' \
    'gh pr create --title t --body "do not gh pr merge yet"' \
    'git tag -a v1 -m "gh pr merge was used"' \
    'grep -rn "gh pr merge" docs' \
    "git commit -m 'docs: use \`gh pr merge\` (single-quoted, so the backticks are literal)'" \
    'git commit -m "fix: pulls/6/merge path"' \
    'echo "gh pr merge 6" | grep merge' \
    'gh api repos/o/r/pulls/5/merge' \
    'echo "gh pr merge 6" > notes.txt' \
    'echo "then gh -R o/r pr merge 6"' \
    'git commit -m "docs: gh --repo o/r pr merge"' \
    'gh -R o/r pr view 6 --json state' \
    'gh -R o/r pr list --search merge' \
    'git commit -m "$(cat <<'"'"'EOF'"'"'
LOOP141: gh pr merge must be its own command
EOF
)"'
do
    tbl "$shape"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "mention [$shape] is not blocked" 0 || report "mention [$shape] blocked or noisy (rc=$rc out=$out)" 1
done

# a quoted `gh api -X PUT .../pulls/<n>/merge` mention is the one innocuous shape that fails
# closed (the raw detector has always matched the REST form anywhere in the text): pinned
out=$(run_hook 'rg "gh api -X PUT repos/o/r/pulls/6/merge" docs'); rc=$?
[ "$rc" -eq 2 ] && report "quoted 'gh api -X PUT .../pulls/6/merge' mention fails closed (pinned false positive)" 0 || report "quoted REST mention rc=$rc out=$out" 1
check_contains "...as merge-unparsed" "reason=merge-unparsed" "$out"

# --- the pinned, accepted false positive (existing O5/S1): a quoted ';  gh pr merge' fails
# CLOSED with merge-unparsed, not silently passed and not the own-command reason
out=$(run_hook "git commit -m 'x; gh pr merge 1'"); rc=$?
[ "$rc" -eq 2 ] && report "quoted '; gh pr merge' mention still fails closed (pinned false positive)" 0 || report "quoted '; gh pr merge' rc=$rc out=$out" 1
check_contains "...as merge-unparsed" "reason=merge-unparsed" "$out"
out=$(run_hook 'echo "see gh pr merge docs" && gh pr merge 5 --squash'); rc=$?
[ "$rc" -eq 2 ] && report "a real merge next to a quoted mention still refused (pinned)" 0 || report "mention + merge rc=$rc out=$out" 1
check_contains "...as merge-unparsed" "reason=merge-unparsed" "$out"

# --- LOOP197: a line continuation between `$` and the quote does not hide $'...' / $"..." ---
# bash removes the backslash-newline first, so `$\<nl>'\x6derge'` decodes to `merge`
NL='
'
for shape in \
    "gh pr \$\\${NL}'\\x6derge' 1" \
    "gh pr \$\\${NL}\\${NL}'\\x6derge' 1" \
    "gh pr \$\\${NL}\"merge\" 1"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "continuation before a \$-quote is refused [$(printf '%s' "$shape" | tr '\n' '~')]" 0 || report "continuation \$-quote [$(printf '%s' "$shape" | tr '\n' '~')] rc=$rc out=$out" 1
done
# padded past 4096 chars the perl prefilter decides first: it must see the same $-continuation-quote
pad=$(printf '%5000s' '' | tr ' ' x)
for shape in \
    "gh pr \$\\${NL}'\\x6derge' 1; echo $pad" \
    "gh pr \$\\${NL}\"merge\" 1; echo $pad"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "padded continuation before a \$-quote is refused" 0 || report "padded continuation \$-quote rc=$rc out=${out:0:200}" 1
done
# an undecodable $'...' behind a continuation fails closed exactly like the plain one (guard text check)
out=$(run_hook "echo \$\\${NL}'\\cA'"); rc=$?
[ "$rc" -eq 2 ] && report "an undecodable \$'...' behind a continuation fails closed like \$'\\cA'" 0 || report "continuation + undecodable \$-quote rc=$rc out=${out:0:200}" 1
# ordinary continuations stay free (a dollar variable, a continued flag line)
for shape in \
    "echo \$\\${NL}HOME" \
    "gh pr view 6 \\${NL}  --json state" \
    "echo \$'a\\tb' \\${NL}  done"
do
    tbl "$shape"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "ordinary continuation not blocked [$(printf '%s' "$shape" | tr '\n' '~')]" 0 || report "ordinary continuation [$(printf '%s' "$shape" | tr '\n' '~')] rc=$rc out=$out" 1
done

# --- LOOP199 (#334): every form that merges with words between gh, pr and merge, and a GraphQL
# merge mutation, is refused in an adopted tree. The words are built by concatenation (m199, q199)
# so this file never spells a merge the live guard would read in a Bash call that edits it.
m199=merge; q199=mergePullRequest; a199=enablePullRequestAutoMerge
mut199="mutation { $q199(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }"
for shape in \
    "gh -R o/adopted pr $m199 5" \
    "gh pr -R o/adopted $m199 5" \
    "gh --repo o/adopted pr $m199 5" \
    "gh --repo=o/adopted pr $m199 5" \
    "gh pr --repo o/adopted $m199 5" \
    "gh pr --repo=o/adopted $m199 5" \
    "gh api graphql -f query='$mut199'" \
    "gh api graphql --raw-field query='$mut199'" \
    "gh api graphql -F query='$mut199'" \
    "gh api -X POST https://api.github.com/graphql -f query='$mut199'" \
    "gh api graphql -f query='mutation { $a199(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }'" \
    "gh api graphql -F query=@merge.graphql -F id=PR_x" \
    "gh api graphql --input body.json" \
    "git push && gh api graphql -f query='$mut199'" \
    "x=\$(gh api graphql -f query='$mut199')" \
    "sh -c \"gh api graphql -f query='$mut199'\"" \
    "echo \"gh api graphql -f query='$mut199'\" | sh"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP199: [$shape] is refused (exit 2)" 0 || report "LOOP199: [$shape] is refused (rc=$rc out=$out)" 1
    check_contains "LOOP199: [$shape] reason=merge-not-own-command" "reason=merge-not-own-command" "$out"
done
out=$(run_hook "gh api graphql -f query='$mut199'"); rc=$?
check_contains "LOOP199: a GraphQL merge says why" "GraphQL $q199" "$out"
# the scan: a GraphQL merge is flagged, never counted as a merge the guard can check
check_contains "scan: a gh api graphql $q199 mutation is flagged, not counted" "0|1" "$(scan "gh api graphql -f query='$mut199'")"
check_contains "scan: a gh api graphql read is no merge" "0|0" "$(scan "gh api graphql -f query='query { viewer { login } }'")"
# fix round 1: the raw reader leaves GraphQL to the tokenizer (a raw reader also sees it in prose lines)
ok=0; devloop_is_pr_merge_cmd "gh api graphql -f query='$mut199'" && ok=1
report "devloop_is_pr_merge_cmd leaves a gh api graphql mutation to the tokenizer (DL_MERGE_OWN_BAD)" "$ok"
ok=0; devloop_is_pr_merge_cmd "gh pr create --title t --body 'we call $q199 through gh api graphql'" && ok=1
report "devloop_is_pr_merge_cmd: a PR body naming the mutation is no merge" "$ok"
ok=0; devloop_is_pr_merge_cmd "gh api graphql -f query='query { viewer { login } }' && gh pr create --body '$q199'" && ok=1
report "devloop_is_pr_merge_cmd: a mutation name in another command's text does not make a graphql read a merge" "$ok"
# ordinary commands stay free: reads with -R between the words, a GraphQL query, prose that names the mutation
for shape in \
    'gh pr view -R o/r 5' \
    'gh -R o/r pr list' \
    'gh --repo o/r pr view 5' \
    "gh api graphql -f query='query { viewer { login } }'" \
    "gh api graphql -f query='query(\$n: Int!) { repository(owner: \"o\", name: \"r\") { pullRequest(number: \$n) { state } } }' -F n=5" \
    "gh pr create --title t --body 'the guard refuses $q199 mutations'" \
    "gh issue comment 5 --body 'gh api graphql with $q199 is refused by the guard'" \
    "git commit -m 'LOOP199: refuse gh api graphql $q199'" \
    "rg $q199 plugins"
do
    tbl "$shape"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP199: [$shape] is not blocked" 0 || report "LOOP199: [$shape] blocked or noisy (rc=$rc out=$out)" 1
done

# --- LOOP199 fix round 1 ---------------------------------------------------------------------------
e199=enqueuePullRequest
pad5k=$(printf '%5000s' '' | tr ' ' x); pad40k=$(printf '%40000s' '' | tr ' ' x)
# (B1) a query read from a file, padded past the 4096-byte prefilter and past the scan cap, is still refused
for shape in \
    "gh api graphql -F query=@q.graphql -f pad=$pad5k" \
    "gh api graphql --input body.json -f pad=$pad5k" \
    "gh api graphql -F query=@q.graphql -f pad=$pad40k" \
    "gh api graphql --input body.json -f pad=$pad40k" \
    "gh api graphql -f query=\"\$(cat q.graphql)\" -f pad=$pad5k" \
    "gh api graphql -f query='mutation { $e199(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }' -f pad=$pad5k"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP199 r1: padded [${shape:0:60}...] (${#shape} bytes) is refused" 0 || report "LOOP199 r1: padded [${shape:0:60}...] (${#shape} bytes) rc=$rc out=${out:0:200}" 1
done
# (I2) endpoint spellings, (I2 sec) a query read through a command substitution, (I3) the merge queue
for shape in \
    "gh api 'graphql?x=1' -f query='$mut199'" \
    "gh api graphql/ -f query='$mut199'" \
    "gh api https://api.github.com/graphql?x=1 -f query='$mut199'" \
    "gh api https://api.github.com/graphql/ -f query='$mut199'" \
    "gh api graphql -f query=\"\$(cat q.graphql)\"" \
    "gh api graphql -f query=\"\$(< q.graphql)\"" \
    "gh api graphql -f query=\"\`cat q.graphql\`\"" \
    "gh api graphql -f query=\$(cat q.graphql)" \
    "gh api graphql -F query=\"\$(cat q.graphql)\" -F id=PR_x" \
    "bash -c 'gh api graphql -f query=\"\$(cat q.graphql)\"'" \
    "gh api graphql -f query='mutation { $e199(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }'" \
    "sh -c \"gh api graphql -f query='mutation { $e199(input: {}) { clientMutationId } }'\""
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP199 r1: [$shape] is refused (exit 2)" 0 || report "LOOP199 r1: [$shape] is refused (rc=$rc out=$out)" 1
    check_contains "LOOP199 r1: [$shape] reason=merge-not-own-command" "reason=merge-not-own-command" "$out"
done
# (B1 correctness) prose that starts a line with `gh api graphql ... mergePullRequest` is no merge: a heredoc PR
# body (how the loop opens PRs), a multi-line commit message, a quoted `; gh api graphql`, a trailing comment
for shape in \
    "gh pr create --title t --body \"\$(cat <<'EOF'
Summary
gh api graphql -f query='$mut199' is now refused
EOF
)\"" \
    "git commit -m \"LOOP199: refuse GraphQL merges

gh api graphql -f query='$mut199' is refused now\"" \
    "git commit -m 'note; gh api graphql $q199'" \
    "gh api graphql -f query='{ viewer { login } }' # $q199" \
    "gh api graphql -f query=\"\$Q\"" \
    "gh api graphql -f query='query { viewer { login } }' -f day=\"\$(date +%F)\"" \
    "gh api repos/o/r/contents/graphql.md"
do
    tbl "$shape"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP199 r1: prose/read [$(printf '%s' "$shape" | tr '\n' '~')] is not blocked" 0 || report "LOOP199 r1: prose/read [$(printf '%s' "$shape" | tr '\n' '~')] blocked or noisy (rc=$rc out=$out)" 1
done

# --- LOOP199 fix round 2 ---------------------------------------------------------------------------
# (I1) the prefilter stays linear: ~200 KB of `query=` after a graphql word (quadratic before: 160 s at
# 480 KB). Timed with perl Time::HiRes, not whole seconds (LOOP320); the bound is generous.
hr_now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
qpad=$(printf 'query=%.0s' $(seq 1 34000))
t0=$(hr_now); devloop_merge_cannot_spell "echo graphql $qpad" >/dev/null; t1=$(hr_now)
dt=$(perl -e 'printf "%.3f", $ARGV[1] - $ARGV[0]' "$t0" "$t1")
ok=1; perl -e 'exit($ARGV[0] <= 10 ? 0 : 1)' "$dt" && ok=0
report "devloop_merge_cannot_spell: graphql + ${#qpad} bytes of query= answers in bounded time (${dt}s)" "$ok"
# (N2) a field that merely ends in query is not the query field: a read stays free
for shape in \
    "gh api graphql -F searchquery=\"\$(cat terms)\" -f query='{ viewer { login } }'" \
    "gh api graphql -f subquery=@notes.txt -f query='{ viewer { login } }'"
do
    tbl "$shape"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP199 r2: [$shape] is not blocked" 0 || report "LOOP199 r2: [$shape] blocked or noisy (rc=$rc out=$out)" 1
done
# ...while the query field itself, glued to its flag or after it, is still read
for shape in \
    "gh api graphql -Fquery=@q.graphql" \
    "gh api graphql --field=query=@q.graphql" \
    "gh api graphql --raw-field=query=\"\$(cat q.graphql)\"" \
    "gh api graphql -f query=\"\$(cat q.graphql)\" -F searchquery=x"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP199 r2: [$shape] is refused (exit 2)" 0 || report "LOOP199 r2: [$shape] is refused (rc=$rc out=$out)" 1
done

# --- LOOP199 fix round 3: pflag's shorthand-with-= spelling (-F=query=...) and a shorthand cluster
# ending in -f/-F (-iF query..., -iF=query...) are the query field too, short and padded past 4096
for shape in \
    "gh api graphql -F=query=@q.graphql" \
    "gh api graphql -f=query=\"\$(cat q.graphql)\"" \
    "gh api graphql -F=query=@q.graphql -f pad=$pad5k" \
    "gh api graphql -f=query=\"\$(cat q.graphql)\" -f pad=$pad5k" \
    "gh api graphql -iF=query=@q.graphql" \
    "gh api graphql -iFquery=@q.graphql"
do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP199 r3: [${shape:0:70}] (${#shape} bytes) is refused (exit 2)" 0 || report "LOOP199 r3: [${shape:0:70}] (${#shape} bytes) rc=$rc out=${out:0:200}" 1
done
out=$(run_hook "gh api graphql -F=searchquery=@terms -f query='{ viewer { login } }'"); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP199 r3: -F=searchquery=@terms is not the query field" 0 || report "LOOP199 r3: -F=searchquery=@terms rc=$rc out=$out" 1

# --- LOOP199 fix round 4: the glued cluster in text handed to a shell
for shape in "sh -c \"gh api graphql -iFquery=@q.graphql\"" "sh -c 'gh api graphql -iFquery=\"\$(cat q)\"'"; do
    tbl "$shape"
    [ "$rc" -eq 2 ] && report "LOOP199 r4: [$shape] is refused (exit 2)" 0 || report "LOOP199 r4: [$shape] rc=$rc out=$out" 1
    check_contains "LOOP199 r4: [$shape] reason=merge-not-own-command" "reason=merge-not-own-command" "$out"
done
out=$(run_hook "sh -c \"gh api graphql -F subquery=@q -f query=x\""); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP199 r4: sh -c with -F subquery=@q is not blocked" 0 || report "LOOP199 r4: sh -c with -F subquery=@q rc=$rc out=$out" 1

# --- LOOP346: sampled hook spawns, one end-to-end guard run per shape class -------------------------------------
# The tables above judge each shape in-process; these keep the hook wiring (payload, on-switch, exit code, the
# reason line) covered for every class the header names.
for shape in \
    'true | gh pr merge 6 --squash' \
    'sh -c "gh pr merge 6 --squash"' \
    'echo $(gh pr merge 6 --squash)' \
    'echo `gh pr merge 6 --squash`' \
    '(gh pr merge 6 --squash)' \
    'eval "gh pr merge 6 --squash"' \
    'ssh host "gh pr merge 6"' \
    'bash <<< "gh pr merge 6"' \
    'echo "gh pr merge 6 --squash" | sh' \
    'env sh -c "gh pr merge 6"' \
    'echo "gh pr merge 6" | sudo -u root sh' \
    'echo "gh pr merge 6" | timeout 60 sh' \
    'echo "gh pr merge 6" | xargs -0 bash -c' \
    'gh -R o/r pr merge 6 --squash' \
    'gh pr --repo=o/r merge 6' \
    '/opt/homebrew/bin/gh -R o/r pr merge 6' \
    'true | gh api -X PUT repos/o/r/pulls/6/merge' \
    "gh api graphql -f query='$mut199'" \
    'gh api graphql -F query=@merge.graphql -F id=PR_x' \
    "gh api graphql -f query=\"\$(cat q.graphql)\"" \
    "gh api graphql -F query=@q.graphql -f pad=$pad5k" \
    "sh -c \"gh api graphql -iFquery=@q.graphql\""
do
    out=$(run_hook "$shape"); rc=$?
    [ "$rc" -eq 2 ] && report "sampled spawn: [${shape:0:70}] is refused (exit 2)" 0 || report "sampled spawn: [${shape:0:70}] rc=$rc out=${out:0:200}" 1
    check_contains "sampled spawn: [${shape:0:70}] reason=merge-not-own-command" "reason=merge-not-own-command" "$out"
done
for shape in \
    'echo "gh pr merge 6 --squash"' \
    'echo "gh pr merge 6" | nice -n 5 cat' \
    'echo "gh pr merge 6" | env LC_ALL=C sort | uniq' \
    'gh issue comment 5 --body "when green: gh pr merge 6 --squash"' \
    "gh pr view -R o/r 5" \
    "gh api graphql -f query='query { viewer { login } }'" \
    "echo \$\\${NL}HOME"
do
    out=$(run_hook "$shape"); rc=$?
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "sampled spawn: [${shape:0:70}] is not blocked" 0 || report "sampled spawn: [${shape:0:70}] blocked or noisy (rc=$rc out=$out)" 1
done
# (the $'...' continuation class: refused, by the unparsed or the own-command reason)
out=$(run_hook "gh pr \$\\${NL}'\\x6derge' 1"); rc=$?
[ "$rc" -eq 2 ] && report "sampled spawn: a continuation before a \$-quote is refused (exit 2)" 0 || report "sampled spawn: continuation rc=$rc out=${out:0:200}" 1
# (the gated class: a wrapper word before a merge reaches the tier logic or is refused, never free)
out=$(run_hook 'timeout 60 gh pr merge 6 --squash'); rc=$?
[ "$rc" -eq 2 ] && report "sampled spawn: a wrapper word before a merge is gated (exit 2)" 0 || report "sampled spawn: wrapper rc=$rc out=$out" 1
# (the unpiped REST PUT merge: its own command, so it reaches the tier logic and is held, not the own-command path)
out=$(run_hook 'gh api -X PUT repos/o/r/pulls/6/merge'); rc=$?
[ "$rc" -eq 2 ] && report "sampled spawn: an unpiped REST PUT merge is gated (exit 2)" 0 || report "sampled spawn: REST PUT rc=$rc out=${out:0:200}" 1

if [ "$fail" -eq 0 ]; then echo "check-merge-own-command: ok"; exit 0; fi
echo "check-merge-own-command: $fail check(s) FAILED" >&2
exit 1
