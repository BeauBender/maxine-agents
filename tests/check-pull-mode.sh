#!/bin/bash
# tests/check-pull-mode.sh -- selftest for the pull-mode toggle (LOOP8):
# plugins/maxine-agents/scripts/pull-mode.sh (the on/off/status write side) and
# plugins/maxine-agents/lib/pull-mode.sh (the precedence resolver it shares with
# hooks/check-still-actionable.sh, LOOP6's read side).
#
# Covers:
#   1. on/off/status round-trip in a fixture repo (state file written,
#      read back correctly).
#   2. Precedence: state file beats pullMode.default config beats the
#      built-in "off" floor -- via `pull-mode.sh status`'s source label.
#   3. The Stop hook actually flips its block/no-block decision when
#      pull-mode.sh flips the state file -- proves the write side and the
#      LOOP6 read side are wired to the same file/format, not just
#      independently plausible.
#   4. Invalid-mode handling (CLI usage error; the `pull_mode_set` function
#      itself, sourced directly).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
helper="$plugin_root/scripts/pull-mode.sh"
hook="$plugin_root/hooks/check-still-actionable.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# the runner's own session is not a fixture (MAXINE_AGENTS_* is scrubbed above)
unset MAXINE_AGENTS_SESSION_ID CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-pull-mode-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$helper" ] || report "scripts/pull-mode.sh is executable" 1
[ -f "$plugin_root/lib/pull-mode.sh" ] || report "lib/pull-mode.sh exists" 1

# ===========================================================================
# 1. status with nothing configured anywhere -> "off". LOOP128 (#198): the
#    resolver now falls back to the plugin's own defaults.json, which ships
#    pullMode.default="off", so a standalone run reports config-default; the
#    built-in floor is reachable only when defaults.json itself is missing.
# ===========================================================================
work1="$tmp/work1"
make_fixture_repo "$work1"
out=$(cd "$work1" && "$helper" status)
rc=$?
report "status: nothing configured -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$out" in
    "pull-mode: off"*"config"*|"pull-mode: off"*"built-in"*) report "status: reports off (defaults)" 0 ;;
    *) report "status: reports off (defaults) (got: $out)" 1 ;;
esac

# ===========================================================================
# 2. on/off round-trip: `on` writes the state file, reads back "on"; `off`
#    flips it back. Both report source=state-file once the file exists.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2"

out=$(cd "$work2" && "$helper" on)
rc=$?
report "on: exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$out" in
    "pull-mode: on"*"state file"*) report "on: confirmation names state file" 0 ;;
    *) report "on: confirmation names state file (got: $out)" 1 ;;
esac
[ -f "$work2/.claude/.pull-mode" ] || report "on: state file was created" 1
content=$(head -1 "$work2/.claude/.pull-mode" 2>/dev/null | tr -d '[:space:]')
report "on: state file's first line is 'on'" "$([ "$content" = "on" ] && echo 0 || echo 1)"

out=$(cd "$work2" && "$helper" status)
case "$out" in
    "pull-mode: on"*"state file"*) report "status after on: reports on (state file)" 0 ;;
    *) report "status after on: reports on (state file) (got: $out)" 1 ;;
esac

out=$(cd "$work2" && "$helper" off)
rc=$?
report "off: exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
content=$(head -1 "$work2/.claude/.pull-mode" 2>/dev/null | tr -d '[:space:]')
report "off: state file's first line is 'off'" "$([ "$content" = "off" ] && echo 0 || echo 1)"
case "$out" in
    "pull-mode: off"*"state file"*) report "off: confirmation names state file" 0 ;;
    *) report "off: confirmation names state file (got: $out)" 1 ;;
esac

# ===========================================================================
# 3. Precedence: state file beats pullMode.default beats built-in "off".
# ===========================================================================
# 3a. No state file, config default "on" -> config-default source.
work3="$tmp/work3"
make_fixture_repo "$work3" '{"enabled": true, "pullMode": {"default": "on"}}'
out=$(cd "$work3" && "$helper" status)
case "$out" in
    "pull-mode: on"*"pullMode.default config"*) report "precedence: config default 'on' -> config-default source" 0 ;;
    *) report "precedence: config default 'on' -> config-default source (got: $out)" 1 ;;
esac

# 3b. State file "off" OVERRIDES config default "on".
mkdir -p "$work3/.claude"
echo "off" > "$work3/.claude/.pull-mode"
out=$(cd "$work3" && "$helper" status)
case "$out" in
    "pull-mode: off"*"state file"*) report "precedence: state file 'off' overrides config default 'on'" 0 ;;
    *) report "precedence: state file 'off' overrides config default 'on' (got: $out)" 1 ;;
esac

# 3c. State file "on" OVERRIDES a config default of "off" (the repo-wide default).
work3b="$tmp/work3b"
make_fixture_repo "$work3b" '{"enabled": true, "pullMode": {"default": "off"}}'
mkdir -p "$work3b/.claude"
echo "on" > "$work3b/.claude/.pull-mode"
out=$(cd "$work3b" && "$helper" status)
case "$out" in
    "pull-mode: on"*"state file"*) report "precedence: state file 'on' overrides config default 'off'" 0 ;;
    *) report "precedence: state file 'on' overrides config default 'off' (got: $out)" 1 ;;
esac

# 3d. No state file, no config at all -> "off" (LOOP128: via the plugin's
#     own defaults.json fallback, so labelled config-default; "built-in"
#     only if defaults.json is unreadable).
work3c="$tmp/work3c"
make_fixture_repo "$work3c"
out=$(cd "$work3c" && "$helper" status)
case "$out" in
    "pull-mode: off"*"config"*|"pull-mode: off"*"built-in"*) report "precedence: nothing configured -> off from the plugin defaults" 0 ;;
    *) report "precedence: nothing configured -> off from the plugin defaults (got: $out)" 1 ;;
esac

# ===========================================================================
# 4. The Stop hook actually flips its block/no-block decision when
#    pull-mode.sh flips the state file -- same fixture repo, three
#    successive toggles, each re-checked against the hook directly.
# ===========================================================================
work4="$tmp/work4"
make_fixture_repo "$work4" '{"enabled": true}'
git -C "$work4" commit -q -m "config"   # clean tree except the dirty file below
echo dirty > "$work4/dirty.txt"          # actionable work, present for all 3 checks

# NB: match on "RANK and PULL, do NOT ask" (a phrase unique to the nudge
# body), not a looser "actionable" substring -- the hook's own bracketed
# prefix "[check-still-actionable]" is printed on EVERY invocation regardless
# of block state and itself contains the substring "actionable", which would
# false-positive a looser check.
out=$(printf '{}' | (cd "$work4" && "$hook") 2>&1)
rc=$?
report "hook flip 1/3: pull-mode off (built-in) -> does not block" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$out" in
    *"RANK and PULL, do NOT ask"*) report "hook flip 1/3: no nudge text present (got nudge unexpectedly)" 1 ;;
    *) report "hook flip 1/3: no nudge text present" 0 ;;
esac

(cd "$work4" && "$helper" on >/dev/null)
out=$(printf '{}' | (cd "$work4" && "$hook") 2>&1)
rc=$?
report "hook flip 2/3: pull-mode.sh on -> hook now BLOCKS (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"RANK and PULL, do NOT ask"*) report "hook flip 2/3: nudge text present" 0 ;;
    *) report "hook flip 2/3: nudge text present (got: $out)" 1 ;;
esac

(cd "$work4" && "$helper" off >/dev/null)
out=$(printf '{}' | (cd "$work4" && "$hook") 2>&1)
rc=$?
report "hook flip 3/3: pull-mode.sh off -> hook stops blocking again" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 5. Invalid mode: CLI usage error (exit 2); the pull_mode_set function
#    itself (sourced directly) also fails closed on a bad value.
# ===========================================================================
out=$(cd "$work4" && "$helper" bogus 2>&1)
rc=$?
report "CLI: invalid mode -> exit 2 (usage)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

(
    cd "$work4" || exit 1
    # shellcheck source=/dev/null
    . "$plugin_root/lib/config.sh"
    # shellcheck source=/dev/null
    . "$plugin_root/scripts/pull-mode.sh"
    pull_mode_set bogus >/dev/null 2>&1
)
rc=$?
report "pull_mode_set(): invalid mode -> rc 1 (fails closed, sourced directly)" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

# ===========================================================================
# 6. Best-effort loop-telemetry: `on`/`off` emit a pull_mode event (LOOP5's
#    scripts/loop-telemetry.sh, via its LOOP_TELEMETRY_LOG override so the
#    real log is never touched).
# ===========================================================================
work6="$tmp/work6"
make_fixture_repo "$work6"
telemetry_log="$tmp/telemetry.jsonl"
(cd "$work6" && LOOP_TELEMETRY_LOG="$telemetry_log" "$helper" on >/dev/null)
if [ -f "$telemetry_log" ] && grep -q '"event":"pull_mode"' "$telemetry_log" && grep -q '"value":"on"' "$telemetry_log"; then
    report "telemetry: 'on' emits a pull_mode value=on event" 0
else
    report "telemetry: 'on' emits a pull_mode value=on event" 1
fi

# ===========================================================================
# 7. Who set the mode and when (LOOP429).
# ===========================================================================
w7="$tmp/work7"
make_fixture_repo "$w7" '{"enabled": true}'
sf="$w7/.claude/.pull-mode"
mkdir -p "$w7/.claude"
as() { out=$(cd "$w7" && CLAUDE_CODE_SESSION_ID="$1" "$helper" "$2" 2>&1); rc=$?; } # <session> <verb>
want() { # <label> <mode> <substring of out>
    if [ "$rc" -eq 0 ] && [ "$(head -1 "$sf")" = "$2" ] && case "$out" in *"$3"*) true ;; *) false ;; esac; then
        report "$1" 0
    else
        report "$1 (rc=$rc out=$out)" 1
    fi
}
quiet() { # <label> <mode>: the write took and out has no "replaced" line
    if [ "$rc" -eq 0 ] && [ "$(head -1 "$sf")" = "$2" ] && case "$out" in *replaced*) false ;; *) true ;; esac; then
        report "$1" 0
    else
        report "$1 (rc=$rc out=$out)" 1
    fi
}

as sess-A off
at7=$(sed -n '3s/^at: //p' "$sf")
[ "$(sed -n 1,2p "$sf")" = "off
session: sess-A" ] && printf '%s\n' "$at7" | grep -qE '^[0-9]{4}(-[0-9]{2}){2}T[0-9]{2}(:[0-9]{2}){2}Z$'
report "file: the mode alone on line 1, then session, then time" $?
want "off: prints who and when" off "set by session sess-A at $at7"
cp "$sf" "$tmp/before7"; as sess-B status
want "status: prints who and when" off "set by session sess-A at $at7"
printf '{}' | (cd "$w7" && CLAUDE_CODE_SESSION_ID=sess-B "$hook" >/dev/null 2>&1)
cmp -s "$sf" "$tmp/before7"; report "a plain conversational session does not change another session's off" $?
as sess-B on
want "on: another session's off is replaced, saying whose and when" on "replaced the off set by session sess-A at $at7"
want "on: prints who set the new mode" on "set by session sess-B at "
as sess-A on
quiet "on: already on, no replaced line" on
as sess-A off; as sess-B off
quiet "off: over another session's off, no replaced line" off
as sess-B on
quiet "on: this session's own off is replaced silently" on
printf 'off \nsession: sess-A\nat: x\n' > "$sf"; as sess-B on
want "on: an off with trailing whitespace is still reported replaced" on "replaced the off set by session sess-A"

printf 'off\n' > "$sf"; as sess-A status
want "old one-word file: read as before, provenance unknown" off "set by session unknown at unknown"
as sess-A on
want "old one-word file: on replaces the off, saying unknown" on "replaced the off set by session unknown at unknown"

as "" off
want "no session id: recorded as unknown" off "set by session unknown at "
as "" on
want "no session id: unknown is not this session, so on says it replaced the off" on "replaced the off set by session unknown at "

esc=$(printf '\033')
printf 'off\nsession: x%s[31m\n' "$esc" > "$sf"; as sess-A status
want "printed values are sanitized" off "set by session x31m at unknown"

# ===========================================================================
# 8. LOOP428: orchestrate and swarm-pull turn the mode on, once; swarm-pull
#    turns it off in its drain step; the Stop hook refuses a stop mid-command.
# ===========================================================================
for c in orchestrate swarm-pull; do
    n=$(grep -c 'pull-mode.sh" on' "$plugin_root/commands/$c.md")
    report "$c.md runs pull-mode.sh on" "$([ "$n" -eq 1 ] && echo 0 || echo 1)"
    grep -qF '`/maxine-agents:pull off` stands' "$plugin_root/commands/$c.md"
    report "$c.md: the call is once per invocation and pull off stands" $?
done
sed -n '/^## 4. Drain and report/,$p' "$plugin_root/commands/swarm-pull.md" | grep -q 'pull-mode.sh" off'
report "swarm-pull.md runs pull-mode.sh off in its drain step" $?
n=$(grep -c 'pull-mode.sh" off' "$plugin_root/commands/swarm-pull.md")
report "swarm-pull.md runs pull-mode.sh off exactly once" "$([ "$n" -eq 1 ] && echo 0 || echo 1)"
drain8=$(sed -n '/^## 4. Drain and report/,$p' "$plugin_root/commands/swarm-pull.md")
case "$drain8" in (*'Only when it exits 0 (same tier, so off changes no merge cap), run `"${CLAUDE_PLUGIN_ROOT}/scripts/pull-mode.sh" off`'*) rc=0 ;; (*) rc=1 ;; esac
report "swarm-pull.md: off runs only when the cap comparison exits 0" "$rc"
# the comparison as the file gives it; the harness fills in the plugin root
capcmd=$(printf '%s\n' "$drain8" | grep '^bash -c .*unattendedCap' | sed "s#[$]{CLAUDE_PLUGIN_ROOT}#$plugin_root#g")
w8c="${tmp:?}/caps"
capcmp() { # <label> <want rc>
    out=$(cd "$w8c" && env -u CLAUDE_PLUGIN_ROOT /bin/bash -c "${capcmd:-exit 99}" 2>&1); rc=$?
    report "drain cap comparison: $1 (rc=$rc, want $2) $out" "$([ "$rc" -eq "$2" ] && echo 0 || echo 1)"
}
caps() { # <label> <want rc> <committed risk json> [working-tree risk json]
    rm -rf "${w8c:?}"
    make_fixture_repo "$w8c" "{\"enabled\": true, \"risk\": $3}"
    git -C "$w8c" commit -q -m config
    [ -z "${4:-}" ] || printf '{"enabled": true, "risk": %s}' "$4" > "$w8c/.claude/maxine-agents.json"
    capcmp "$1" "$2"
}
same='{"unattendedCap": "H", "autoMergeCap": "H"}'; differ='{"unattendedCap": "L", "autoMergeCap": "H"}'
caps "equal caps" 0 "$same"
caps "different caps" 1 "$differ"
caps "two spellings of one tier" 0 '{"unattendedCap": "LOW", "autoMergeCap": "L"}'
caps "an unparsable value is M" 1 '{"unattendedCap": "x", "autoMergeCap": "H"}'
caps "no caps set: the defaults are equal" 0 '{}'
caps "the committed config decides, not the working tree" 1 "$differ" "$same"
caps "readable before its branch tip is lost" 0 "$same"
printf '%040d\n' 1 > "$w8c/.git/$(git -C "$w8c" symbolic-ref HEAD)"
capcmp "an unreadable committed config is not equal" 2
for c in orchestrate swarm-pull; do
    sec=$(awk '/^## /{f=($0=="## Turn pull mode on, once")} f' "$plugin_root/commands/$c.md")
    case "$c" in (orchestrate) tail_txt="not on the return from step 7" ;; (*) tail_txt="not when the recover step re-runs" ;; esac
    printf '%s\n' "$sec" | grep -q '^At the start of the invocation, before '
    report "$c.md: the once section opens 'At the start of the invocation, before '" $?
    printf '%s\n' "$sec" | grep -qF "$tail_txt"
    report "$c.md: the once section says '$tail_txt'" $?
    printf '%s\n' "$sec" | grep -q 'pull-mode.sh" on'
    report "$c.md: the on call sits inside the once section" $?
    printf '%s\n' "$sec" | grep -qF 'a run the session entered on its own leaves the mode as it is'
    report "$c.md: the once section leaves the mode as it is on a run the owner did not invoke" $?
done
w8="$tmp/work8"
make_fixture_repo "$w8" '{"enabled": true}'
git -C "$w8" commit -q -m config
# the lane is the only reason to refuse the stop: the state files are ignored,
# and the lane is old enough that the hook reports it stalled
printf '.claude/.*\n' >> "$w8/.git/info/exclude"
(cd "$w8" && "$plugin_root/scripts/swarm-lane.sh" set L428 state=implementing >/dev/null 2>&1)
lane8="${w8:?}/.git/maxine-agents/swarm/lanes/L428.json"
sed 's/"updated_ts":"[^"]*"/"updated_ts":"2020-01-01T00:00:00Z"/' "$lane8" > "$lane8.new" && mv "$lane8.new" "$lane8"
for c in orchestrate swarm-pull; do
    # the verb is the one the command file runs, so the check follows the doc
    verb=$(awk '/^## /{f=($0=="## Turn pull mode on, once")} f' "$plugin_root/commands/$c.md" | sed -n 's/.*pull-mode\.sh" \([a-z -]*\)`.*/\1/p' | head -n 1)
    report "$c.md: the loop's on is scoped to its session ($verb)" "$([ "$verb" = "on --session" ] && echo 0 || echo 1)"
    printf '{}' | (cd "$w8" && "$hook") >/dev/null 2>&1; rc=$?
    report "$c: Stop hook allows a stop before its pull-mode call" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
    # shellcheck disable=SC2086 # the verb and its flag are two words
    (cd "$w8" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" ${verb:-none} >/dev/null 2>&1)
    out=$(printf '{}' | (cd "$w8" && CLAUDE_CODE_SESSION_ID=sess-A "$hook") 2>&1); rc=$?
    case "$out" in (*"pull-mode is ON"*) m=0 ;; (*) m=1 ;; esac
    report "$c: after its call ($verb) the hook refuses (exit 2, pull-mode is ON)" "$([ "$rc" -eq 2 ] && [ "$m" -eq 0 ] && echo 0 || echo 1)"
    (cd "$w8" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" off >/dev/null 2>&1)
    printf '{}' | (cd "$w8" && "$hook") >/dev/null 2>&1; rc=$?
    report "$c: pull off wins, a stop is allowed after on then off" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
done

# ===========================================================================
# 9. LOOP538: the loops' own on is scoped to the session that ran it; a plain
#    on stays machine-wide; off clears either; no session id reads a scoped on
#    as off.
# ===========================================================================
w9="$tmp/work9"
make_fixture_repo "$w9" '{"enabled": true}'
git -C "$w9" commit -q -m config
echo dirty > "$w9/dirty.txt"
eff9() { # <session id, empty for none> -> the effective mode token
    (cd "$w9" && unset CLAUDE_CODE_SESSION_ID && { [ -z "$1" ] || export CLAUDE_CODE_SESSION_ID="$1"; } &&
        . "$plugin_root/lib/pull-mode.sh" && devloop_pull_mode_effective "$w9") | sed 's/ .*//'
}
hook9() { # <session id> -> rc of the Stop hook, 2 = the pull nudge refused the stop
    printf '{"session_id":"%s"}' "$1" | (cd "$w9" && CLAUDE_CODE_SESSION_ID="$1" "$hook") >/dev/null 2>&1
}
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session >/dev/null 2>&1)
report "scoped on: the reader says on for the session that set it" "$([ "$(eff9 sess-A)" = on ] && echo 0 || echo 1)"
report "scoped on: the reader says off for another session" "$([ "$(eff9 sess-B)" = off ] && echo 0 || echo 1)"
report "scoped on: with no session id the reader says off" "$([ "$(eff9 "")" = off ] && echo 0 || echo 1)"
hook9 sess-A; rc=$?
report "scoped on: the Stop hook's pull nudge fires for the session that set it (rc=$rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
hook9 sess-B; rc=$?
report "scoped on: the Stop hook does not nudge another session (rc=$rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
out=$(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-B "$helper" status 2>&1)
case "$out" in (*"pull-mode: off"*"sess-A"*"that session only"*) rc=0 ;; (*) rc=1 ;; esac
report "scoped on: status from another session says off and whose on it is ($out)" "$rc"
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" off >/dev/null 2>&1)
report "scoped on then off: off for the session that set it" "$([ "$(eff9 sess-A)" = off ] && echo 0 || echo 1)"
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on >/dev/null 2>&1)
report "plain on: on for the session that set it" "$([ "$(eff9 sess-A)" = on ] && echo 0 || echo 1)"
report "plain on: on for another session" "$([ "$(eff9 sess-B)" = on ] && echo 0 || echo 1)"
report "plain on: on with no session id" "$([ "$(eff9 "")" = on ] && echo 0 || echo 1)"
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session >/dev/null 2>&1)
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-B "$helper" on >/dev/null 2>&1)
report "plain on after a scoped on: machine-wide again" "$([ "$(eff9 sess-C)" = on ] && echo 0 || echo 1)"
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" off >/dev/null 2>&1)
out=$(cd "$w9" && "$helper" on --session 2>&1); rc=$?
report "scoped on with no session id: exits 0 and applies to no session" "$([ "$rc" -eq 0 ] && [ "$(eff9 unknown)" = off ] && echo 0 || echo 1)"
(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-B "$helper" on >/dev/null 2>&1)
before9=$(cat "$w9/.claude/.pull-mode")
out=$(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session 2>&1); rc=$?
case "$out" in (*"already on for every session; left machine-wide"*) o=0 ;; (*) o=1 ;; esac
report "scoped on over a plain on: the file is unchanged, said so, and a third session still reads on" \
    "$([ "$rc" -eq 0 ] && [ "$o" -eq 0 ] && [ "$(cat "$w9/.claude/.pull-mode")" = "$before9" ] && [ "$(eff9 sess-C)" = on ] && echo 0 || echo 1)"
out=$(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --sesion 2>&1); rc=$?
case "$out" in (*"unknown option '--sesion'"*) o=0 ;; (*) o=1 ;; esac
report "a misspelled flag: non-zero, names the flag, file unchanged ($out)" \
    "$([ "$rc" -ne 0 ] && [ "$o" -eq 0 ] && [ "$(cat "$w9/.claude/.pull-mode")" = "$before9" ] && echo 0 || echo 1)"
out=$(cd "$w9" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" off --session 2>&1); rc=$?
report "off --session: non-zero, file unchanged ($out)" \
    "$([ "$rc" -ne 0 ] && [ "$(cat "$w9/.claude/.pull-mode")" = "$before9" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-pull-mode: ok"
    exit 0
fi
echo "check-pull-mode: $fail check(s) FAILED" >&2
exit 1
