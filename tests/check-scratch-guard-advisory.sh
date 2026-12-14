#!/bin/bash
# tests/check-scratch-guard-advisory.sh -- selftest for plugins/maxine-agents/hooks/scratch-guard-advisory.sh
# (LOOP254, #448): the PreToolUse Bash advisory that flags an unguarded scratch-variable path.
#
#   - guarded forms (${T:?}, ${TMPDIR:-/tmp}) are silent
#   - an unguarded redirect, mkdir, git init and cd target are each flagged, naming the ${VAR:?} form
#   - a $T/ inside single quotes is silent (documented choice: not expanded at hook time)
#   - a variable outside the list is silent; a custom agentSafety.scratchVars replaces the list
#   - malformed JSON and a non-Bash tool are silent; EVERY case exits 0
#
# The warning is JSON on stdout (hookSpecificOutput.additionalContext, no permissionDecision); stderr stays empty.
#
# bash-3.2-safe; `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/scratch-guard-advisory.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-scratch-guard-advisory-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -x "$hook" ] || report "scratch-guard-advisory.sh is executable" 1

make_fixture_repo "${tmp:?}/def" '{"enabled": true}'
make_fixture_repo "${tmp:?}/custom" '{"enabled": true, "agentSafety": {"scratchVars": ["W", "bad-name", "1x"]}}'
make_fixture_repo "${tmp:?}/glob" '{"enabled": true, "agentSafety": {"scratchVars": ["*", "W"]}}'
make_fixture_repo "${tmp:?}/long" '{"enabled": true, "agentSafety": {"scratchVars": ["ABCDEFGHIJKLMNOPQRSTUVWXYZ012345", "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456"]}}'
make_fixture_repo "${tmp:?}/off"

# bash_payload <tool> <command> -- JSON-escape backslashes, double quotes and newlines; the text stays inert.
bash_payload() {
    esc=$(printf '%s' "$2" | awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); if (NR > 1) printf "\\n"; print }')
    printf '{"tool_name":"%s","tool_input":{"command":"%s"}}' "$1" "$esc"
}

# run_hook <repo> <payload> -- sets out (stdout), err (stderr) and rc.
run_hook() {
    out=$(printf '%s' "$2" | (cd "$1" && "$hook") 2>"${tmp:?}/err")
    rc=$?
    err=$(cat "${tmp:?}/err")
}

# expect_silent <label> <repo> <tool> <command>
expect_silent() {
    run_hook "$2" "$(bash_payload "$3" "$4")"
    report "$1: exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
    report "$1: no output at all" "$([ -z "$out" ] && [ -z "$err" ] && echo 0 || echo 1)"
}

# expect_flag <label> <repo> <command> <substring>  (the warning is JSON on stdout, never a decision)
expect_flag() {
    run_hook "$2" "$(bash_payload Bash "$3")"
    report "$1: exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
    case "$out" in
        *'"hookEventName":"PreToolUse"'*'"additionalContext":"scratch-guard:'*"$4"*) report "$1: flagged in additionalContext" 0 ;;
        *) report "$1: expected additionalContext with [$4], got: $out" 1 ;;
    esac
    case "$out" in
        *permissionDecision*) report "$1: no permissionDecision key" 1 ;;
        *) report "$1: no permissionDecision key" 0 ;;
    esac
    report "$1: stderr empty" "$([ -z "$err" ] && echo 0 || echo 1)"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$out" | jq -e '.hookSpecificOutput | (.hookEventName == "PreToolUse") and (.additionalContext | type == "string")' >/dev/null 2>&1
        report "$1: stdout is valid JSON of the documented shape" "$?"
    fi
}

d="${tmp:?}/def"
nl=$(printf '\nx'); nl=${nl%x}

expect_silent "guarded \${T:?}/x" "$d" Bash 'echo hi > "${T:?}/x"'
expect_silent "\${TMPDIR:-/tmp}/x" "$d" Bash 'mkdir -p ${TMPDIR:-/tmp}/x'
expect_silent "\${T:=/tmp/w}/x" "$d" Bash 'cp a "${T:=/tmp/w}/x"'
expect_flag "unguarded redirect" "$d" 'echo hi > "$T/x"' '${T:?}/x'
expect_flag "mkdir -p \$tmp/a" "$d" 'mkdir -p "$tmp/a"' '${tmp:?}/a'
expect_flag "git init \$S/r" "$d" 'git init "$S/r"' '${S:?}/r'
expect_flag "cd \$T" "$d" 'cd "$T"' '${T:?}'
expect_flag "bare rm -rf \$T" "$d" 'rm -rf "$T"' 'rm'
expect_flag "bare mkdir \$T" "$d" 'mkdir "$T"' 'mkdir'
expect_flag "sudo rm -rf \$T" "$d" 'sudo rm -rf "$T"' 'rm'
expect_flag "env/nice/assignment prefixes" "$d" 'X=1 env nice rm -rf "$T"' 'rm'
expect_flag "braced \${T}/x" "$d" 'cp a ${T}/x' '${T:?}/x'
expect_flag "empty-default \${TMPDIR:-}/x is unguarded" "$d" 'mkdir -p "${TMPDIR:-}/x"' '${TMPDIR:?}/x'
expect_flag "empty-default \${T-}/x is unguarded" "$d" 'mkdir -p "${T-}/x"' '${T:?}/x'
expect_flag "\${T:+\$T}/x is unguarded" "$d" 'cp a "${T:+$T}/x"' '${T:?}/x'
expect_flag "apostrophe in a # comment does not hide the scan" "$d" "# don't${nl}rm -rf \$T/x" '${T:?}/x'
expect_flag "apostrophe in an unquoted heredoc body does not hide the scan" "$d" "cat <<EOF${nl}it's${nl}EOF${nl}rm -rf \"\$T/x\"" '${T:?}/x'
expect_flag "unquoted heredoc body is scanned" "$d" "cat <<EOF${nl}cp a \$T/x${nl}EOF" '${T:?}/x'
expect_flag "quoted path in an unquoted heredoc body" "$d" "bash <<EOF${nl}rm -rf \"\$T/x\"${nl}EOF" '${T:?}/x'
expect_flag "arithmetic << is not a heredoc" "$d" "x=\$((1<<2))${nl}rm -rf \"\$T/x\"" '${T:?}/x'
expect_silent "quoted-delimiter heredoc body is literal" "$d" Bash "cat <<'EOF'${nl}echo \$T/x${nl}EOF"
expect_silent "\$T/ inside single quotes (documented: not expanded at hook time)" "$d" Bash "echo '\$T/x'"
expect_silent "variable not in the list" "$d" Bash 'echo hi > "$FOO/x"'
expect_silent "no dollar at all" "$d" Bash 'ls -la'
expect_silent "non-Bash tool" "$d" Edit 'echo hi > "$T/x"'
expect_silent "no maxine-agents.json (on-switch)" "${tmp:?}/off" Bash 'echo hi > "$T/x"'

# custom knob: only W is listed (the invalid entries are dropped)
expect_flag "custom knob flags \$W/x" "${tmp:?}/custom" 'echo hi > "$W/x"' '${W:?}/x'
expect_silent "custom knob ignores \$T/x" "${tmp:?}/custom" Bash 'echo hi > "$T/x"'
# a 32-character name is kept; a 33-character name is dropped
expect_flag "32-char scratch var name is kept" "${tmp:?}/long" 'cp a $ABCDEFGHIJKLMNOPQRSTUVWXYZ012345/x' '${ABCDEFGHIJKLMNOPQRSTUVWXYZ012345:?}/x'
expect_silent "33-char scratch var name is dropped" "${tmp:?}/long" Bash 'cp a $ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456/x'
# a "*" entry must not glob against the cwd (a file named T there would add T to the list)
: > "${tmp:?}/glob/T"
expect_silent "a \"*\" entry is not globbed into the cwd's file names" "${tmp:?}/glob" Bash 'echo hi > "$T/x"'

# malformed JSON and an empty payload: fail open
run_hook "$d" '{"tool_name":"Bash","tool_input":{"command":'
report "malformed JSON: exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "malformed JSON: silent" "$([ -z "$out" ] && [ -z "$err" ] && echo 0 || echo 1)"
run_hook "$d" ''
report "empty payload: exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "empty payload: silent" "$([ -z "$out" ] && [ -z "$err" ] && echo 0 || echo 1)"

# at most 3 lines, one per distinct finding
run_hook "$d" "$(bash_payload Bash 'cp a "$T/1"; cp a "$S/2"; cp a "$tmp/3"; cp a "$TMPDIR/4"')"
lines=$(printf '%s' "$out" | grep -o 'scratch-guard:' | wc -l | tr -d ' ')
report "capped at 3 findings" "$([ "$lines" -eq 3 ] && [ "$rc" -eq 0 ] && echo 0 || echo 1)"

# parse-only: the command text is never executed
run_hook "$d" "$(bash_payload Bash 'touch "$T/pwned" ; echo $(touch pwned2)')"
report "parse-only: nothing executed" "$([ ! -e "${tmp:?}/def/pwned2" ] && [ ! -e "${tmp:?}/def/pwned" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-scratch-guard-advisory: ok"
    exit 0
fi
echo "check-scratch-guard-advisory: $fail check(s) FAILED" >&2
exit 1
