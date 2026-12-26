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

# Sections 1-9 run every off as the owner would: their transcript's last owner message is the typed
# `/maxine-agents:pull off`, which still works beside `/maxine-agents:pull-stop`. Section 10 covers the drain and proof rules an off now has to meet.
owner_off_row='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"<command-message>maxine-agents:pull</command-message>\n<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}}'
printf '%s\n' "$owner_off_row" > "${tmp:?}/owner-off.jsonl"
export MAXINE_AGENTS_TRANSCRIPT="$tmp/owner-off.jsonl"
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

# an old one-word file predates the armed marker the ons above left
rm -f "${w7:?}/.git/maxine-agents/pull-mode-armed"
printf 'off\n' > "$sf"; as sess-A status
want "old one-word file: read as before, provenance unknown" off "set by session unknown at unknown"
as sess-A on
want "old one-word file: on replaces the off, saying unknown" on "replaced the off set by session unknown at unknown"

as "" off
want "no session id: recorded as unknown" off "set by session unknown at "
as "" on
want "no session id: unknown is not this session, so on says it replaced the off" on "replaced the off set by session unknown at "

esc=$(printf '\033')
rm -f "${w7:?}/.git/maxine-agents/pull-mode-armed"
printf 'off\nsession: x%s[31m\n' "$esc" > "$sf"; as sess-A status
want "printed values are sanitized" off "set by session x31m at unknown"

# ===========================================================================
# 8. LOOP428: orchestrate and swarm-pull turn the mode on, once; swarm-pull
#    turns it off in its drain step; the Stop hook refuses a stop mid-command.
# ===========================================================================
for c in orchestrate swarm-pull; do
    n=$(grep -c 'pull-mode.sh" on' "$plugin_root/commands/$c.md")
    report "$c.md runs pull-mode.sh on" "$([ "$n" -eq 1 ] && echo 0 || echo 1)"
    grep -qF '`/maxine-agents:pull-stop` stands' "$plugin_root/commands/$c.md"
    report "$c.md: the call is once per invocation and pull-stop stands" $?
done
sed -n '/^## 4. Drain and report/,$p' "$plugin_root/commands/swarm-pull.md" | grep -q 'pull-mode.sh" off'
report "swarm-pull.md runs pull-mode.sh off in its drain step" $?
n=$(grep -c 'pull-mode.sh" off' "$plugin_root/commands/swarm-pull.md")
report "swarm-pull.md runs pull-mode.sh off exactly once" "$([ "$n" -eq 1 ] && echo 0 || echo 1)"
drain8=$(sed -n '/^## 4. Drain and report/,$p' "$plugin_root/commands/swarm-pull.md")
case "$drain8" in (*'bash -c'*|*'unattendedCap autoMergeCap'*) rc=1 ;; (*) rc=0 ;; esac
report "swarm-pull.md: the cap comparison lives in pull-mode.sh, not in the command file" "$rc"
case "$drain8" in (*'pull-mode.sh" off`'*'exit'*) rc=0 ;; (*) rc=1 ;; esac
report "swarm-pull.md: the drain step acts on pull-mode.sh off's exit" "$rc"
for c in swarm-pull pull-stop; do
    grep -qF 'only when the' "$plugin_root/commands/$c.md" && grep -qF 'read-back line `pull-mode: off (`' "$plugin_root/commands/$c.md"
    report "$c.md: the mode is off only after the read-back line; any other exit leaves it as it was" $?
    ! grep -qF -- '--transcript <path>' "$plugin_root/commands/$c.md"; report "$c.md: no --transcript option for off" $?
done
# the comparison as pull-mode.sh off runs it on a drained loop of a files-backed board; only the caps vary
w8c="${tmp:?}/caps"
capcmp() { # <label> <want rc> -- an on from sess-A, then off from sess-A with no owner proof
    (cd "$w8c" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session >/dev/null 2>&1)
    out=$(cd "$w8c" && env -u MAXINE_AGENTS_TRANSCRIPT CLAUDE_CONFIG_DIR="${tmp:?}/nocfg" CLAUDE_CODE_SESSION_ID=sess-A \
        "$helper" off 2>&1); rc=$?
    report "drain cap comparison: $1 (rc=$rc, want $2) $out" "$({ [ "$rc" -eq 0 ] && [ "$2" -eq 0 ]; } || { [ "$rc" -ne 0 ] && [ "$2" -ne 0 ]; } && echo 0 || echo 1)"
}
caps() { # <label> <want rc> <committed risk json> [working-tree risk json]
    rm -rf "${w8c:?}"
    make_fixture_repo "$w8c" "{\"enabled\": true, \"kanban\": {\"source\": \"files\"}, \"cardPrefixes\": [\"FIX\"], \"risk\": $3}"
    mkdir -p "$w8c/kanban/backlog"
    git -C "$w8c" commit -q -m config
    [ -z "${4:-}" ] || printf '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"], "risk": %s}' "$4" > "$w8c/.claude/maxine-agents.json"
    capcmp "$1" "$2"
}
same='{"unattendedCap": "H", "autoMergeCap": "H"}'; differ='{"unattendedCap": "L", "autoMergeCap": "H"}'
caps "equal caps" 0 "$same"
caps "different caps" 1 "$differ"
case "$out" in (*"merge caps"*) rc=0 ;; (*) rc=1 ;; esac
report "drain cap comparison: different caps are named in the refusal" "$rc"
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

# ===========================================================================
# 10. An off while an on is in force goes through only on the owner's typed command or a drained
#     loop; the on leaves an armed marker under .git, so a hand-written off is not trusted. The
#     readers are fakes in a copy of the plugin (FAKE_DIR/<script>.<verb>.out and .rc) except in
#     the two rows that run the real scheduler on a files-backed board.
# ===========================================================================
unset MAXINE_AGENTS_TRANSCRIPT
export LOOP_TELEMETRY_LOG="${tmp:?}/t10.jsonl"
mkdir -p "${tmp:?}/nocfg"
plug="${tmp:?}/plug"
cp -R "$plugin_root" "$plug"
fake_dir="${tmp:?}/fakes"
for s in swarm-scheduler swarm-lane agent-cap merge-queue claim-card; do
    printf '%s\n' '#!/bin/bash' 'n=$(basename "$0" .sh).${1:-}' 'printf "%s\n" "$*" >> "$FAKE_DIR/$n.args"' \
        '[ ! -f "$FAKE_DIR/$n.sleep" ] || sleep "$(cat "$FAKE_DIR/$n.sleep")"' \
        '[ ! -f "$FAKE_DIR/$n.out" ] || cat "$FAKE_DIR/$n.out"' \
        'exit "$(cat "$FAKE_DIR/$n.rc" 2>/dev/null || echo 0)"' > "$plug/scripts/$s.sh"
done
fakes() { # every reader says the loop is drained
    rm -rf "${fake_dir:?}"; mkdir -p "${fake_dir:?}"
    printf '# cap=3 active=0 throttle=0 load=ok picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"
    printf 'agent-cap: cap=3 config=3 override=- until=- live=0\n' > "$fake_dir/agent-cap.show.out"
    printf 'queue empty\nlock: free\n' > "$fake_dir/merge-queue.status.out"
}
w10="${tmp:?}/work10"
make_fixture_repo "$w10" '{"enabled": true}'
git -C "$w10" commit -q -m config
sf10="$w10/.claude/.pull-mode"; mk10="$w10/.git/maxine-agents/pull-mode-armed"
fh="$plug/scripts/pull-mode.sh"
# transcript rows in the shapes the client writes
tx="${tmp:?}/tx"; mkdir -p "$tx"
cmd_new='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"<command-message>maxine-agents:pull</command-message>\n<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}}'
cmd_old='{"type":"user","isSidechain":false,"userType":"external","message":{"role":"user","content":"<command-name>/maxine-agents:pull</command-name>\n<command-message>maxine-agents:pull</command-message>\n<command-args>off</command-args>"}}'
expansion='{"type":"user","isMeta":true,"isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"You are toggling pull-mode."}]}}'
tool_use='{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"pull-mode.sh off"}}]}}'
swarm='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"<command-message>maxine-agents:swarm-pull</command-message>\n<command-name>/maxine-agents:swarm-pull</command-name>"}}'
in_result='{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}]}}'
in_note='{"type":"user","origin":{"kind":"task-notification"},"isSidechain":false,"message":{"role":"user","content":"<command-message>maxine-agents:pull</command-message>\n<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}}'
in_note_old='{"type":"user","isSidechain":false,"message":{"role":"user","content":"<task-notification>\n<result><command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args></result>\n</task-notification>"}}'
in_text='{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}]}}'
in_hook='{"type":"user","isMeta":true,"isSidechain":false,"message":{"role":"user","content":"<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}}'
in_side='{"type":"user","origin":{"kind":"human"},"isSidechain":true,"message":{"role":"user","content":"<command-message>maxine-agents:pull</command-message>\n<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}}'
later='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"keep pulling"}}'
mktx() { local f="$tx/$1.jsonl"; shift; printf '%s\n' "$@" > "$f"; printf '%s' "$f"; }
in_tool='{"type":"user","isSidechain":false,"sourceToolUseID":"toolu_1","message":{"role":"user","content":"<command-message>maxine-agents:pull</command-message>\n<command-name>/maxine-agents:pull</command-name>\n<command-args>off</command-args>"}}'
no_off_tx=$(mktx no-off "$swarm" "$tool_use")
arm() { fakes; rm -f "${sf10:?}" "${mk10:?}"; (cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session >/dev/null 2>&1); }
off10() { # [transcript] -- off from sess-A; the transcript's last owner message is not the typed off unless given
    out=$(cd "$w10" && FAKE_DIR="$fake_dir" MAXINE_AGENTS_TRANSCRIPT="${1:-$no_off_tx}" CLAUDE_CODE_SESSION_ID=sess-A \
        CLAUDE_CONFIG_DIR="$tmp/nocfg" "$fh" off 2>&1); rc=$?
}
refused() { # <label> <substring of the refusal>
    if [ "$rc" -ne 0 ] && [ "$(head -1 "$sf10")" = on ] && [ -f "$mk10" ] \
        && case "$out" in *"$2"*) true ;; *) false ;; esac \
        && case "$out" in *"type /maxine-agents:pull-stop"*) true ;; *) false ;; esac; then
        report "$1" 0
    else
        report "$1 (rc=$rc out=$out)" 1
    fi
}
unchecked() { # <label> <substring of why> -- refused, saying why the proof cannot be checked, with the owner's way out
    if [ "$rc" -ne 0 ] && [ "$(head -1 "$sf10")" = on ] && [ -f "$mk10" ] \
        && case "$out" in *"cannot be checked here: "*"$2"*) true ;; *) false ;; esac \
        && case "$out" in *"owner's step, never the agent's"*"rm -f '$mk10' '$sf10' && "*"pull-mode.sh' off"*) true ;; *) false ;; esac \
        && case "$out" in *"type /maxine-agents:pull-stop"*) false ;; *) true ;; esac; then
        report "$1" 0
    else
        report "$1 (rc=$rc out=$out)" 1
    fi
}
allowed() { # <label> <by>
    if [ "$rc" -eq 0 ] && [ "$(head -1 "$sf10")" = off ] && grep -qx "by: $2" "$sf10" && [ ! -e "$mk10" ]; then
        report "$1" 0
    else
        report "$1 (rc=$rc out=$out file=$(tr '\n' '|' < "$sf10" 2>/dev/null))" 1
    fi
}
spawn1() { printf 'spawn LOOP7\n# cap=3 active=0 throttle=0 load=ok picked=1 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; }

arm
[ -f "$mk10" ] && grep -qx 'session: sess-A' "$mk10" && grep -qx 'scope: session' "$mk10" && grep -q '^at: ' "$mk10"
report "on writes the armed marker under .git with the session, time and scope" $?

# the incident, on the real readers: one ready card the scheduler would spawn, nothing else
wi="${tmp:?}/incident"
make_fixture_repo "$wi" '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"]}'
mkdir -p "$wi/kanban/backlog" "$wi/kanban/in-progress" "$wi/kanban/review" "$wi/kanban/done"
printf '%s\n' '---' 'id: FIX1' 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' '# FIX1 -- fixture' '' \
    '## Exact files to touch' '- `src/a.sh`' > "$wi/kanban/backlog/FIX1-x.md"
git -C "$wi" add -A; git -C "$wi" commit -q -m board
(cd "$wi" && CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session >/dev/null 2>&1)
out=$(cd "$wi" && CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" "$helper" off 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(head -1 "$wi/.claude/.pull-mode")" = on ] && case "$out" in *FIX1*) true ;; *) false ;; esac
report "the incident: on for the session, one ready card, an agent's off is refused, the file says on, the card is named (rc=$rc out=$out)" $?
git -C "$wi" mv kanban/backlog/FIX1-x.md kanban/done/FIX1-x.md; git -C "$wi" commit -q -m "done"
out=$(cd "$wi" && CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" "$helper" off 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(head -1 "$wi/.claude/.pull-mode")" = off ] && grep -qx 'by: drained' "$wi/.claude/.pull-mode" \
    && [ ! -e "$wi/.git/maxine-agents/pull-mode-armed" ]
report "drained, on the real readers: off succeeds, records drained, removes the marker (rc=$rc out=$out)" $?

arm; spawn1; off10; refused "a card the scheduler would spawn refuses off, naming it" LOOP7
arm; printf '{"card":"LOOP8","state":"implementing"}\n' > "$fake_dir/swarm-lane.active.out"; off10
refused "an active lane refuses off, naming it" LOOP8
arm; printf 'agent-cap: cap=3 config=3 override=- until=- live=2\n' > "$fake_dir/agent-cap.show.out"; off10
refused "a live subagent refuses off" "live subagent"
arm; printf 'queue (head first):\n  LOOP9 swarm/LOOP9\nlock: free\n' > "$fake_dir/merge-queue.status.out"; off10
refused "a queued merge refuses off, naming it" LOOP9
# a hold refuses only while a ready card waits behind it
ready7() { printf 'LOOP7\n' > "$fake_dir/claim-card.ready.out"; }
arm; ready7; printf '# hold: at-cap\n# cap=3 active=0 throttle=0 load=ok picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; off10
refused "a hold at the cap with a card ready refuses off" "hold: at-cap"
case "$out" in (*"ready behind it: LOOP7"*) rc=0 ;; (*) rc=1 ;; esac; report "... naming the card behind the hold ($out)" "$rc"
arm; ready7; printf '# hold: load (1m loadavg over ncpu*2)\n# cap=3 active=0 throttle=0 load=high picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; off10
refused "a hold for load with a card ready refuses off" "hold: load"
arm; ready7; printf '# hold: at-cap\n# cap=1 active=0 throttle=1 load=ok picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; off10
refused "a hold under the api throttle with a card ready refuses off" "throttle=1"
arm; printf '# hold: load (1m loadavg over ncpu*2)\n# cap=3 active=0 throttle=0 load=high picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; off10
allowed "a hold with nothing ready is drained" drained
arm; echo 1 > "$fake_dir/claim-card.ready.rc"; printf '# hold: at-cap\n# cap=3 active=0 throttle=0 load=ok picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; off10
refused "a hold over a ready list that cannot be read refuses off" "hold: at-cap"
arm; echo 1 > "$fake_dir/claim-card.ready.rc"; off10
refused "a backlog that cannot be read refuses off" "ready list"
arm; echo 3 > "$fake_dir/swarm-scheduler.next.rc"; off10
refused "a scheduler that fails refuses off" "swarm-scheduler.sh next"
arm; echo 1 > "$fake_dir/swarm-lane.active.rc"; off10
refused "a lane journal that cannot be read refuses off" "swarm-lane.sh active"
arm; : > "$fake_dir/agent-cap.show.out"; off10
refused "a spawn ledger that cannot be read refuses off" "agent-cap.sh show"
arm; echo 1 > "$fake_dir/merge-queue.status.rc"; off10
refused "a merge queue that cannot be read refuses off" "merge-queue.sh status"
arm; printf '# undeclared: LOOP10 (no touch-set)\n# conflict: LOOP11 LOOP12\n# cap=3 active=0 throttle=0 load=ok picked=0 live=0\n' > "$fake_dir/swarm-scheduler.next.out"; off10
allowed "cards skipped only as undeclared or conflict do not refuse" drained
case "$out" in *LOOP10*LOOP11*) rc=0 ;; *) rc=1 ;; esac
report "the skipped cards are listed ($out)" "$rc"
arm; off10; allowed "drained (nothing to spawn, nothing active, queue empty, caps equal): off records drained" drained

# telemetry: a refused off says why; a proven off says by whom
arm; spawn1; printf '{"card":"LOOP8","state":"implementing"}\n' > "$fake_dir/swarm-lane.active.out"; : > "$LOOP_TELEMETRY_LOG"; off10
grep '"event":"pull_mode_off_refused"' "$LOOP_TELEMETRY_LOG" | grep -q '"reason":"ready,lane"'; rc=$?
tl=$(cat "$LOOP_TELEMETRY_LOG")
report "a refused off emits one pull_mode_off_refused event with its reasons ($tl)" "$rc"
[ "$(grep -c '"event":"pull_mode_off_refused"' "$LOOP_TELEMETRY_LOG")" -eq 1 ]; report "exactly one refusal event" $?
arm; : > "$LOOP_TELEMETRY_LOG"; off10
grep '"event":"pull_mode"' "$LOOP_TELEMETRY_LOG" | grep '"value":"off"' | grep -q '"by":"drained"'
report "a drained off records by=drained in its pull_mode event" $?

# the owner path: the typed command as the last owner message, whatever work remains

arm; spawn1; off10 "$(mktx new "$swarm" "$cmd_new" "$expansion" "$tool_use")"
allowed "the owner's typed /maxine-agents:pull off with work remaining: off records owner" owner
arm; spawn1; : > "$LOOP_TELEMETRY_LOG"; f=$(mktx old "$swarm" "$cmd_old" "$expansion" "$tool_use")
out=$(cd "$w10" && FAKE_DIR="$fake_dir" MAXINE_AGENTS_TRANSCRIPT="$f" CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" "$fh" off 2>&1); rc=$?
allowed "the origin-less slash-command row, found through MAXINE_AGENTS_TRANSCRIPT, is the owner's" owner
grep '"event":"pull_mode"' "$LOOP_TELEMETRY_LOG" | grep -q '"by":"owner"'; report "an owner off records by=owner in its pull_mode event" $?
arm; spawn1; mkdir -p "$tmp/cfg/projects/some-project"; mktx glob "$swarm" "$cmd_new" "$tool_use" >/dev/null
cp "$tx/glob.jsonl" "$tmp/cfg/projects/some-project/sess-A.jsonl"
out=$(cd "$w10" && FAKE_DIR="$fake_dir" CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/cfg" "$fh" off 2>&1); rc=$?
allowed "the session's own transcript is found under the config dir by its session id" owner
arm; spawn1; off10 "$(mktx result "$swarm" "$tool_use" "$in_result")"
refused "the command's text in a tool result is not the owner's" LOOP7
arm; spawn1; off10 "$(mktx note "$swarm" "$in_note")"
refused "the command's text in a task notification is not the owner's" LOOP7
arm; spawn1; off10 "$(mktx noteold "$swarm" "$in_note_old")"
refused "the command's text inside an origin-less task notification is not the owner's" LOOP7
arm; spawn1; off10 "$(mktx text "$swarm" "$in_text")"
refused "the command's text in assistant text is not the owner's" LOOP7
arm; spawn1; off10 "$(mktx hook "$swarm" "$in_hook")"
refused "the command's text in a hook or meta message is not the owner's" LOOP7
arm; spawn1; off10 "$(mktx side "$swarm" "$in_side")"
refused "the command in a sidechain row is not the owner's" LOOP7
arm; spawn1; off10 "$(mktx later "$cmd_new" "$tool_use" "$later")"
refused "an owner message after the typed off means the off is not the latest word" LOOP7
arm; spawn1; off10 "$(mktx toolrow "$swarm" "$in_tool")"
refused "an origin-less command row a tool produced (sourceToolUseID) is not the owner's" LOOP7
arm; spawn1; off10 "$tmp/no-such.jsonl"
unchecked "a missing transcript: the proof cannot be checked, and the refusal says so" "cannot be read"
arm; spawn1
out=$(cd "$w10" && FAKE_DIR="$fake_dir" CLAUDE_CONFIG_DIR="$tmp/nocfg" env -u CLAUDE_CODE_SESSION_ID "$fh" off 2>&1); rc=$?
unchecked "no session id: the refusal says the transcript cannot be found" "no session id"
arm; spawn1
out=$(cd "$w10" && FAKE_DIR="$fake_dir" CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" "$fh" off 2>&1); rc=$?
unchecked "no transcript under the config dir: the refusal says none was found" "0 transcripts named sess-A.jsonl"
# jq hidden from a PATH that keeps every other tool
nojq="${tmp:?}/nojq"; mkdir -p "$nojq"
oifs=$IFS; IFS=:
for d in $PATH; do
    [ -d "$d" ] || continue
    for x in "$d"/*; do
        b=${x##*/}; [ "$b" != jq ] && [ ! -e "$nojq/$b" ] && [ -x "$x" ] && ln -s "$x" "$nojq/$b"
    done
done
IFS=$oifs
arm; spawn1; f=$(mktx nojq "$swarm" "$cmd_new")
out=$(cd "$w10" && PATH="$nojq" FAKE_DIR="$fake_dir" MAXINE_AGENTS_TRANSCRIPT="$f" CLAUDE_CODE_SESSION_ID=sess-A "$fh" off 2>&1); rc=$?
unchecked "jq missing: even the owner's typed off cannot be checked, and the refusal says so" "jq is not installed"
rm -f "${mk10:?}" "${sf10:?}"
out=$(cd "$w10" && PATH="$nojq" FAKE_DIR="$fake_dir" CLAUDE_CODE_SESSION_ID=sess-A "$fh" off 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(head -1 "$sf10")" = off ]
report "the owner's way out (remove the marker and the state file, then off) writes off (rc=$rc out=$out)" $?

# every drain read is bounded: a reader that hangs is unreadable, and the line says it timed out
arm; echo 20 > "$fake_dir/merge-queue.status.sleep"; t0=$(date +%s); off10; t1=$(date +%s)
refused "a merge queue that hangs refuses off, naming the timeout" "merge-queue.sh status, timed out after 10s"
report "the hung read is cut at its bound ($((t1 - t0))s)" "$([ $((t1 - t0)) -lt 18 ] && echo 0 || echo 1)"

# the marker's edge cases
arm; printf 'on\nsession: sess-B\nat: x\n' > "$sf10"
# shellcheck disable=SC1090 # fixture hook path is a runtime variable
( . "$fh" && _pmw_disarm "$sf10" "$mk10" ); [ -f "$mk10" ]
report "a proven off leaves the marker when the state file says on again" $?
printf 'off\nsession: sess-A\nat: x\nby: owner\n' > "$sf10"
# shellcheck disable=SC1090 # fixture hook path is a runtime variable
( . "$fh" && _pmw_disarm "$sf10" "$mk10" ); [ ! -e "$mk10" ]
report "a proven off removes the marker when the state file still says off" $?
printf 'on\nsession: old\nat: x\n' > "$sf10"; rm -f "${mk10:?}"
out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -f "$mk10" ] && case "$out" in *"left machine-wide"*) true ;; *) false ;; esac
report "the already-on-for-every-session path arms a missing marker ($out)" $?
sep="${tmp:?}/sep"; mkdir -p "$sep"
git init -q --separate-git-dir "$sep/gitdir" "$sep/wt"
out=$(cd "$sep/wt" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" on 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c 'cannot arm the marker')" -eq 1 ] \
    && case "$out" in *"hand-written off would be trusted"*) true ;; *) false ;; esac
report "with no .git directory at the root, on says once that the marker cannot be armed ($out)" $?
out=$(cd "$w10" && "$fh" off --transcript /tmp/x 2>&1); rc=$?
case "$out" in (*"unknown option '--transcript'"*) o=0 ;; (*) o=1 ;; esac
report "off takes no --transcript option ($out)" "$([ "$rc" -ne 0 ] && [ "$o" -eq 0 ] && echo 0 || echo 1)"

# nothing armed: off writes as it always has
wn="${tmp:?}/never"
make_fixture_repo "$wn" '{"enabled": true}'
fakes; spawn1
out=$(cd "$wn" && FAKE_DIR="$fake_dir" CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" "$fh" off 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(head -1 "$wn/.claude/.pull-mode")" = off ] && ! grep -q '^by: ' "$wn/.claude/.pull-mode"
report "a repository that never turned pull mode on: off writes as before, with work listed (rc=$rc out=$out)" $?
printf 'off\n' > "$wn/.claude/.pull-mode"
out=$(cd "$wn" && FAKE_DIR="$fake_dir" CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" "$fh" off 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(head -1 "$wn/.claude/.pull-mode")" = off ]
report "an old one-word off file with no on before it: off writes as before" $?
printf 'off\n' > "$wn/.claude/.pull-mode"
eff() { # <repo> <session> -> devloop_pull_mode_effective's line
    (cd "$1" && unset CLAUDE_CODE_SESSION_ID && { [ -z "$2" ] || export CLAUDE_CODE_SESSION_ID="$2"; } &&
        . "$plugin_root/lib/pull-mode.sh" && devloop_pull_mode_effective "$1")
}
mrg() { (cd "$1" && . "$plugin_root/lib/pull-mode.sh" && devloop_pull_mode_merge); }
report "an old one-word off with no marker reads off from the state file ($(eff "$wn" sess-A))" "$([ "$(eff "$wn" sess-A)" = "off state-file" ] && echo 0 || echo 1)"
report "an old one-word off with no marker: the merge reads off ($(mrg "$wn"))" "$([ "$(mrg "$wn")" = "off state-file" ] && echo 0 || echo 1)"
wc10="${tmp:?}/clone"
git clone -q "$wn" "$wc10" 2>/dev/null
report "a fresh clone reads off ($(eff "$wc10" sess-A))" "$([ "$(eff "$wc10" sess-A | sed 's/ .*//')" = off ] && echo 0 || echo 1)"

# an off written by hand over an armed on is not trusted, by any reader
arm; printf 'off\n' > "$sf10"
report "a hand-written bare off over an armed on reads on for that session ($(eff "$w10" sess-A))" "$([ "$(eff "$w10" sess-A)" = "on unproven-off" ] && echo 0 || echo 1)"
report "the same file reads off for another session, as a scoped on does ($(eff "$w10" sess-B))" "$([ "$(eff "$w10" sess-B | sed 's/ .*//')" = off ] && echo 0 || echo 1)"
report "the merge judges a hand-written off by the stricter cap ($(mrg "$w10"))" "$([ "$(mrg "$w10")" = "off,on unproven-off" ] && echo 0 || echo 1)"
out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" status 2>&1)
case "$out" in (*"pull-mode: on"*"without proof"*) rc=0 ;; (*) rc=1 ;; esac
report "status says the off was ignored ($out)" "$rc"
rm -f "${sf10:?}"
report "a deleted state file over an armed on reads on ($(eff "$w10" sess-A))" "$([ "$(eff "$w10" sess-A)" = "on unproven-off" ] && echo 0 || echo 1)"
: > "$sf10"
report "an emptied state file over an armed on reads on ($(eff "$w10" sess-A))" "$([ "$(eff "$w10" sess-A)" = "on unproven-off" ] && echo 0 || echo 1)"
arm; spawn1; off10 "$(mktx new2 "$cmd_new")"
report "a proven off reads off ($(eff "$w10" sess-A))" "$([ "$(eff "$w10" sess-A)" = "off state-file" ] && echo 0 || echo 1)"
report "a proven off: the merge reads off ($(mrg "$w10"))" "$([ "$(mrg "$w10")" = "off state-file" ] && echo 0 || echo 1)"
# lib/owner-rows.sh, the reader shared with the Stop hook's owner-stop check, called directly
or_call() { /bin/bash -c '. "$1/lib/owner-rows.sh" && "$2" "$3"' _ "$plugin_root" "$1" "$2"; }
intr='{"type":"user","isSidechain":false,"interruptedMessageId":"msg_x","message":{"content":[{"type":"text","text":"x"}]}}'
or_call devloop_owner_pull_off "$tx/new.jsonl"; report "owner-rows.sh: the typed off is the owner's last word" $?
or_call devloop_owner_pull_off "$tx/later.jsonl"; rc=$?
report "owner-rows.sh: a later owner message ends it" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
or_call devloop_owner_stop "$tx/new.jsonl"; rc=$?
report "owner-rows.sh: no interrupt, no owner stop" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
f=$(mktx intr "$cmd_new" "$tool_use" "$intr")
or_call devloop_owner_stop "$f"; report "owner-rows.sh: an interrupt after the owner's message is an owner stop" $?
or_call devloop_owner_pull_off "$f"; report "owner-rows.sh: an interrupt row leaves the typed off standing" $?

# ===========================================================================
# 11. A run scope: `on --session --scope "<ids and epic:<name>>"` records one run-scope line after lines 2-4, and the
#     owner's turn that set it (scope-turn); the drain check (and the Stop hook) count only the ready cards in it.
#     Only a widening goes through in the same owner turn.
# ===========================================================================
# owner rows with the uuid the scope-turn records; a row a tool produced is never the owner's
own_a='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"uuid":"u-own-a","message":{"role":"user","content":"<command-message>maxine-agents:swarm-pull</command-message>\n<command-name>/maxine-agents:swarm-pull</command-name>\n<command-args>LOOP7 LOOP8</command-args>"}}'
own_b='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"uuid":"u-own-b","message":{"role":"user","content":"<command-message>maxine-agents:swarm-pull</command-message>\n<command-name>/maxine-agents:swarm-pull</command-name>\n<command-args>ZZZ1</command-args>"}}'
tool_c='{"type":"user","isSidechain":false,"uuid":"u-tool-c","sourceToolUseID":"toolu_1","message":{"role":"user","content":"<command-name>/maxine-agents:swarm-pull</command-name>\n<command-args>ZZZ1</command-args>"}}'
tx_a=$(mktx own-a "$own_a" "$tool_use")
tx_b=$(mktx own-b "$own_a" "$tool_use" "$own_b")
tx_c=$(mktx own-c "$own_a" "$tool_use" "$tool_c")
tx_none=$(mktx own-none "$tool_use")
lastrow() { /bin/bash -c '. "$1/lib/owner-rows.sh"; devloop_owner_last_row "$2"' _ "$plugin_root" "$1"; }
side_d=$(printf '%s' "$own_b" | sed 's/"isSidechain":false/"isSidechain":true/')
v=$(lastrow "$(mktx lr1 "$own_a" "$tool_c" "$side_d" "$tool_use")"); rc=$?
[ "$rc" -eq 0 ] && [ "$v" = u-own-a ]; report "devloop_owner_last_row skips a tool's row and a sidechain row (got '$v', rc=$rc)" $?
v=$(lastrow "$tx_none"); rc=$?; [ "$rc" -eq 1 ] && [ -z "$v" ]; report "devloop_owner_last_row: no owner message is rc 1 (rc=$rc)" $?
v=$(lastrow "$tmp/no-such.jsonl"); rc=$?; [ "$rc" -eq 2 ]; report "devloop_owner_last_row: an unreadable transcript is rc 2 (rc=$rc)" $?
# the older row shapes: an origin-less task notification or Stop-hook feedback row is not the owner speaking
note_u='{"type":"user","isSidechain":false,"uuid":"u-note","message":{"role":"user","content":"<task-notification>\n<task-id>bjob1</task-id>\n<status>completed</status>\n</task-notification>"}}'
note_ws='{"type":"user","isSidechain":false,"uuid":"u-note-ws","message":{"role":"user","content":" \n<task-notification>\n<task-id>bjob2</task-id>\n</task-notification>"}}'
fb_u='{"type":"user","isSidechain":false,"uuid":"u-fb","message":{"role":"user","content":"Stop hook feedback:\n[check-still-actionable] pull-mode is ON and there is still actionable work."}}'
plain_u='{"type":"user","isSidechain":false,"uuid":"u-plain","message":{"role":"user","content":"keep going"}}'
intr_u='{"type":"user","isSidechain":false,"interruptedMessageId":"msg_x","message":{"content":[{"type":"text","text":"x"}]}}'
v=$(lastrow "$(mktx lr2 "$own_a" "$note_u" "$note_ws" "$fb_u")"); rc=$?
[ "$rc" -eq 0 ] && [ "$v" = u-own-a ]; report "devloop_owner_last_row skips an origin-less task notification (leading whitespace too) and Stop-hook feedback (got '$v')" $?
v=$(lastrow "$(mktx lr3 "$own_a" "$plain_u")"); rc=$?
[ "$rc" -eq 0 ] && [ "$v" = u-plain ]; report "devloop_owner_last_row still takes an origin-less owner message (got '$v')" $?
ownstop() { /bin/bash -c '. "$1/lib/owner-rows.sh"; devloop_owner_stop "$2"' _ "$plugin_root" "$1"; }
ownoff() { /bin/bash -c '. "$1/lib/owner-rows.sh"; devloop_owner_pull_off "$2"' _ "$plugin_root" "$1"; }
ownstop "$(mktx st1 "$plain_u" "$intr_u")"; report "devloop_owner_stop: an interrupt after an origin-less owner message still ends the turn" $?
ownstop "$(mktx st2 "$plain_u" "$intr_u" "$plain_u")"; rc=$?; [ "$rc" -ne 0 ]; report "devloop_owner_stop: a later owner message still clears it (rc=$rc)" $?
ownoff "$(mktx po1 "$cmd_old")"; report "devloop_owner_pull_off: the origin-less typed off is still the owner's" $?
ownoff "$(mktx po2 "$cmd_old" "$plain_u")"; rc=$?; [ "$rc" -ne 0 ]; report "devloop_owner_pull_off: a later origin-less owner message still clears it (rc=$rc)" $?
ownoff "$(mktx po3 "$cmd_old" "$fb_u" "$note_u")"; report "devloop_owner_pull_off: Stop-hook feedback or a notification after the typed off is not an owner message" $?
# harness-written text: reminder blocks are removed first; what is left must be non-empty and not open with a harness tag
rem_u='{"type":"user","isSidechain":false,"uuid":"u-rem","message":{"role":"user","content":"<system-reminder>\nTodo list changed.\n</system-reminder>"}}'
cav_u='{"type":"user","isSidechain":false,"uuid":"u-cav","message":{"role":"user","content":"<local-command-caveat>Caveat: the messages below were generated by the user while running local commands.</local-command-caveat>"}}'
out_u='{"type":"user","isSidechain":false,"uuid":"u-out","message":{"role":"user","content":"<system-reminder>x</system-reminder>\n<local-command-stdout>done</local-command-stdout>"}}'
typed_rem='{"type":"user","isSidechain":false,"uuid":"u-typed-rem","message":{"role":"user","content":"keep going on LOOP9\n\n<system-reminder>\nTodo list changed.\n</system-reminder>"}}'
rem_typed='{"type":"user","isSidechain":false,"uuid":"u-rem-typed","message":{"role":"user","content":"<system-reminder>x</system-reminder>\n  pull LOOP9 next"}}'
v=$(lastrow "$(mktx lr4 "$own_a" "$rem_u" "$cav_u" "$out_u")"); rc=$?
[ "$rc" -eq 0 ] && [ "$v" = u-own-a ]; report "devloop_owner_last_row skips a reminder-only row, a local-command caveat and local-command output (got '$v')" $?
v=$(lastrow "$(mktx lr5 "$own_a" "$typed_rem")"); rc=$?
[ "$rc" -eq 0 ] && [ "$v" = u-typed-rem ]; report "devloop_owner_last_row: typed text with a reminder appended is the owner's (got '$v')" $?
v=$(lastrow "$(mktx lr6 "$own_a" "$rem_typed")"); rc=$?
[ "$rc" -eq 0 ] && [ "$v" = u-rem-typed ]; report "devloop_owner_last_row: typed text after a reminder is the owner's (got '$v')" $?
ownoff "$(mktx po4 "$cmd_old" "$rem_u" "$cav_u")"; report "devloop_owner_pull_off: a reminder or caveat row after the typed off leaves it standing" $?
ownoff "$(mktx po5 "$cmd_new")"; report "devloop_owner_pull_off: the typed /maxine-agents:pull off command row is still accepted" $?
# the command row in both tag orders, by command name and arguments (JSON text; "-" leaves the arguments tag out)
row_new() { local a="\\n<command-args>$2</command-args>"; [ "$2" != - ] || a=""
    printf '{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"<command-message>maxine-agents:%s</command-message>\\n<command-name>/maxine-agents:%s</command-name>%s"}}' "$1" "$1" "$a"; }
row_old() { local a="\\n<command-args>$2</command-args>"; [ "$2" != - ] || a=""
    printf '{"type":"user","isSidechain":false,"message":{"role":"user","content":"<command-name>/maxine-agents:%s</command-name>\\n<command-message>maxine-agents:%s</command-message>%s"}}' "$1" "$1" "$a"; }
for o in new old; do
    while IFS='|' read -r want c a; do
        ownoff "$(mktx po6 "$swarm" "$("row_$o" "$c" "$a")" "$tool_use")"; rc=$?
        if [ "$want" = yes ]; then [ "$rc" -eq 0 ]; else [ "$rc" -ne 0 ]; fi
        report "devloop_owner_pull_off ($o tag order): $c '$a' is the owner's stop: $want (rc=$rc)" $?
    done <<'ROWS'
yes|pull-stop|-
yes|pull-stop|
yes|pull-stop|and file a card for the bug
yes|pull-stop|\nthen file a card\nand report
yes|pull-stop|when a < b, or <b>now</b>
yes|pull|off
yes|pull|off\nthen file a card
yes|pull|off and explain a < b
yes|pull|off, then x
no|pull|offline
no|pull|off-line
no|pull|on
no|pull|on\noff
no|pull|status
no|pull|-
no|pull-stopper|off
no|swarm-pull|off
ROWS
done
quote_u='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"why did this row not count?\n<command-name>/maxine-agents:pull-stop</command-name>\n<command-args></command-args>"}}'
ownoff "$(mktx po7 "$quote_u")"; rc=$?; [ "$rc" -ne 0 ]; report "devloop_owner_pull_off: a typed message that quotes the pull-stop tags after some words is not a stop (rc=$rc)" $?
tail_u='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"<command-name>/maxine-agents:pull-stop</command-name>\n<command-args></command-args>\nwhy did this row not count?"}}'
ownoff "$(mktx po11 "$tail_u")"; rc=$?; [ "$rc" -ne 0 ]; report "devloop_owner_pull_off: a typed message that opens with the complete pull-stop tags and goes on is not a stop (rc=$rc)" $?
stop_tool=$(row_old pull-stop - | sed 's/"isSidechain":false/"isSidechain":false,"sourceToolUseID":"toolu_1"/')
ownoff "$(mktx po8 "$swarm" "$stop_tool")"; rc=$?; [ "$rc" -ne 0 ]; report "devloop_owner_pull_off: a pull-stop row a tool produced (sourceToolUseID) is not the owner's (rc=$rc)" $?
ownoff "$(mktx po9 "$(row_new pull-stop -)" "$later")"; rc=$?; [ "$rc" -ne 0 ]; report "devloop_owner_pull_off: a later owner message clears a pull-stop (rc=$rc)" $?
arm; spawn1; off10 "$(mktx po10 "$swarm" "$(row_new pull-stop '\nthen file a card')" "$expansion" "$tool_use")"
allowed "the owner's /maxine-agents:pull-stop with a second line, with work remaining: off records owner" owner
# a typed stop that waits in the session's queue: the Stop hook reads it, pull-mode.sh off does not
qrow() { # <operation> [content, JSON text]
    printf '{"type":"queue-operation","operation":"%s"%s,"sessionId":"sess-A","timestamp":"2026-12-25T00:00:00Z"}' "$1" "${2:+,\"content\":\"$2\"}"; }
sent_row() { # <origin kind> <text> -- a queued entry of another sender, as the row that runs it
    printf '{"type":"user","origin":{"kind":"%s"},"isMeta":true,"isSidechain":false,"message":{"role":"user","content":"%s"}}' "$1" "$2"; }
waits() { # <yes|no> <label> <row>... -- no is rc 1, the reader's own answer
    local want="$1" label="$2"; shift 2
    /bin/bash -c '. "$1/lib/owner-rows.sh"; devloop_owner_stop_waiting "$2"' _ "$plugin_root" "$(mktx qw "$swarm" "$@")" 2>/dev/null; rc=$?
    if [ "$want" = yes ]; then [ "$rc" -eq 0 ]; else [ "$rc" -eq 1 ]; fi
    report "devloop_owner_stop_waiting: $label: $want (rc=$rc)" $?
}
while IFS='|' read -r want c; do
    waits "$want" "queued '$c'" "$tool_use" "$(qrow enqueue "$c")" "$tool_use"
done <<'ROWS'
yes|/maxine-agents:pull-stop
yes| \n/maxine-agents:pull-stop and file a card for the bug
yes|/maxine-agents:pull-stop\nthen file a card
yes|/maxine-agents:pull off
yes|/maxine-agents:pull off and explain a < b
no|/maxine-agents:pull offline
no|/maxine-agents:pull off-line
no|/maxine-agents:pull on
no|/maxine-agents:pull
no|/maxine-agents:pull-stopper
no|/maxine-agents:swarm-pull off
no|keep going
no|<task-notification>\n<task-id>bjob1</task-id>\n<summary>/maxine-agents:pull-stop</summary>\n</task-notification>
no|what does it do when I type\n/maxine-agents:pull-stop
ROWS
q_stop=$(qrow enqueue /maxine-agents:pull-stop)
q_run=$(qrow dequeue) # comes directly before the row of the entry that runs
r_stop=$(row_new pull-stop '')
waits no "nothing queued" "$tool_use"
waits no "the command has run" "$q_stop" "$tool_use" "$q_run" "$r_stop"
waits no "the command has run, an entry of a closed session still in the record" "$(qrow enqueue 'old entry')" "$q_stop" "$q_run" "$r_stop"
waits no "taken out of the queue" "$q_stop" "$(qrow remove /maxine-agents:pull-stop)"
waits yes "another entry taken out of the queue" "$q_stop" "$(qrow remove 'keep going')"
waits yes "two equal stops, one taken out" "$q_stop" "$q_stop" "$(qrow remove /maxine-agents:pull-stop)"
waits no "a message typed at an idle prompt" "$q_stop" "$later"
waits yes "Stop-hook feedback after it" "$q_stop" "$fb_u"
waits yes "an interrupt after it" "$q_stop" "$(printf '%s' "$intr_u" | sed 's/"isSidechain":false/"isSidechain":false,"origin":{"kind":"human"}/')"
waits yes "a command row a tool produced after it" "$q_stop" "$stop_tool"
# an entry queued before the stop runs first
set -- "$(qrow enqueue '/maxine-agents:pull status')" "$q_stop" "$tool_use" "$q_run" "$(row_new pull status)"
waits yes "a command queued before it has run" "$@"
waits yes "... and the Stop hook has refused since" "$@" "$expansion" "$tool_use" "$fb_u"
waits no "... and then the stop has run" "$@" "$expansion" "$tool_use" "$fb_u" "$q_run" "$r_stop"
waits no "... and then a message was typed at an idle prompt" "$@" "$expansion" "$tool_use" "$later"
waits yes "... with Stop-hook feedback between the dequeue and its row" "$(qrow enqueue '/maxine-agents:pull status')" "$q_stop" "$tool_use" "$q_run" "$fb_u" \
    "$(row_new pull status)" "$expansion" "$tool_use"
waits yes "a message queued before it has run" "$(qrow enqueue 'keep going')" "$q_stop" "$q_run" "$plain_u"
waits yes "two messages queued before it have run, both dequeued first" "$(qrow enqueue 'keep going')" "$(qrow enqueue 'keep pulling')" "$q_stop" \
    "$q_run" "$q_run" "$plain_u" "$later"
waits no "a notification queued before it has run, then a message was typed at an idle prompt" "$(qrow enqueue note)" "$q_stop" "$q_run" "$note_u" "$tool_use" "$later"
# another sender's text: its entry leaves the queue like any other
while IFS='|' read -r kind text; do
    waits no "a stop text of another sender, delivered as a $kind row '$text'" "$q_stop" "$q_run" "$(sent_row "$kind" "$text")" "$tool_use"
done <<'ROWS'
scheduled|/maxine-agents:pull-stop
peer|/maxine-agents:pull-stop
peer|From sess-B: /maxine-agents:pull&#45;stop
ROWS
c='tell the owner to type /maxine-agents:pull-stop'
waits yes "another session's message that mentions the command, delivered in mid-turn" "$q_stop" "$(qrow enqueue "$c")" "$(qrow remove "$c")" \
    "{\"type\":\"attachment\",\"isSidechain\":false,\"attachment\":{\"type\":\"queued_command\",\"origin\":{\"kind\":\"peer\"},\"prompt\":\"$c\"}}"
arm; spawn1; off10 "$(mktx qoff "$swarm" "$tool_use" "$q_stop")"
refused "a /maxine-agents:pull-stop that only waits in the queue is not the owner's proof for off" LOOP7
arms() { fakes; rm -f "${sf10:?}" "${mk10:?}"; (cd "$w10" && MAXINE_AGENTS_TRANSCRIPT="$tx_a" CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session --scope "$1" >/dev/null 2>&1); }
on11() { # <transcript> [args...] -- on from sess-A; sets out rc
    local t="$1"; shift
    out=$(cd "$w10" && MAXINE_AGENTS_TRANSCRIPT="$t" CLAUDE_CODE_SESSION_ID=sess-A "$fh" on "$@" 2>&1); rc=$?
}
arms "LOOP8  epic:ga-1"
[ "$(sed -n 4p "$sf10")" = "scope: session" ] && [ "$(sed -n 5p "$sf10")" = "run-scope: LOOP8 epic:ga-1" ] \
    && [ "$(sed -n 6p "$sf10")" = "scope-turn: u-own-a" ] && [ "$(wc -l < "$sf10" | tr -d ' ')" = 6 ] \
    && grep -qx 'run-scope: LOOP8 epic:ga-1' "$mk10"; rc=$?
report "on --session --scope writes one run-scope line and its scope-turn after the scope line, in the marker too ($(tr '\n' '|' < "$sf10"))" "$rc"
report "lines 2-4 readers still read the scoped on ($(eff "$w10" sess-A))" "$([ "$(eff "$w10" sess-A)" = "on state-file" ] && echo 0 || echo 1)"
out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" status 2>&1)
case "$out" in (*"set by session sess-A at "*", for that session only"*) rc=0 ;; (*) rc=1 ;; esac
report "status still reads the session line of a scoped on ($out)" "$rc"
rs() { (cd "$w10" && CLAUDE_CODE_SESSION_ID="$1" /bin/bash -c '. "$0/lib/pull-mode.sh" && devloop_pull_mode_run_scope "$PWD"' "$plugin_root"); }
report "the run scope reads back for the session ($(rs sess-A))" "$([ "$(rs sess-A)" = "LOOP8 epic:ga-1" ] && echo 0 || echo 1)"
report "another session has no run scope ($(rs sess-B))" "$([ -z "$(rs sess-B)" ] && echo 0 || echo 1)"
before11=$(cat "$sf10")
for bad in "" "loop8" "LOOP8;id" "epic:" "epic:a/b" "LOOP8 *" "--session"; do
    out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session --scope "$bad" 2>&1); rc=$?
    [ "$rc" -ne 0 ] && [ "$(cat "$sf10")" = "$before11" ]
    report "--scope '$bad' is refused and nothing is written ($out)" $?
done
out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --scope LOOP8 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(cat "$sf10")" = "$before11" ] && case "$out" in (*"only to on --session"*) true ;; (*) false ;; esac
report "--scope without --session is refused: a machine-wide on has no scope ($out)" $?
out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session --scope 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(cat "$sf10")" = "$before11" ]; report "--scope with no items is refused ($out)" $?
out=$(cd "$w10" && CLAUDE_CODE_SESSION_ID=sess-A "$fh" off --scope LOOP8 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(cat "$sf10")" = "$before11" ]; report "off --scope is refused ($out)" $?
arms "$(printf 'LOOP7\tLOOP8')"
grep -qx 'run-scope: LOOP7 LOOP8' "$sf10" && grep -qx 'run-scope: LOOP7 LOOP8' "$mk10"; report "a tab in --scope is stored as a space, in the marker too" $?
spawn1; off10; refused "... and the scope it stores still counts LOOP7 for off" LOOP7
grep -qx -- 'next --only LOOP7 LOOP8' "$fake_dir/swarm-scheduler.next.args" 2>/dev/null; report "... and reaches next --only with spaces" $?
on11 "$tx_b" --scope LOOP9 --session
[ "$rc" -eq 0 ] && grep -qx 'run-scope: LOOP9' "$sf10"; report "--scope before --session is read the same ($out)" $?

# a scope is bound to the owner's turn: the turn that set it is recorded, and only a widening goes through in that turn
arms "LOOP7 LOOP8"
grep -qx 'scope-turn: u-own-a' "$sf10" && grep -qx 'scope-turn: u-own-a' "$mk10"; report "the owner's latest message is recorded as scope-turn, in the marker too" $?
before11=$(cat "$sf10"); beforem11=$(cat "$mk10")
on11 "$tx_a" --session --scope ZZZ1
[ "$rc" -ne 0 ] && [ "$(cat "$sf10")" = "$before11" ] && [ "$(cat "$mk10")" = "$beforem11" ]
report "a different scope in the same owner turn is refused and nothing is written (rc=$rc)" $?
case "$out" in (*"run scope is LOOP7 LOOP8"*"re-invoke the loop"*"/maxine-agents:pull-stop"*) rc=0 ;; (*) rc=1 ;; esac
report "... the refusal names the current scope and the owner's two ways on ($out)" "$rc"
on11 "$tx_a" --session --scope LOOP8; [ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"
report "a narrower scope in the same owner turn is refused (rc=$rc)" $?
on11 "$tx_c" --session --scope ZZZ1; [ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"
report "a row a tool produced is not a new owner turn: still refused (rc=$rc)" $?
on11 "$(mktx own-note "$own_a" "$tool_use" "$note_u")" --session --scope ZZZ1; [ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"
report "an origin-less task notification is not a new owner turn: narrowing refused (rc=$rc)" $?
on11 "$(mktx own-fb "$own_a" "$tool_use" "$fb_u")" --session --scope ZZZ1; [ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"
report "an origin-less Stop-hook feedback row is not a new owner turn: narrowing refused (rc=$rc)" $?
on11 "$(mktx own-rem "$own_a" "$tool_use" "$rem_u")" --session --scope ZZZ1; [ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"
report "a reminder-only row is not a new owner turn: narrowing to ZZZ1 refused, LOOP7 LOOP8 kept (rc=$rc)" $?
on11 "$(mktx own-cav "$own_a" "$tool_use" "$cav_u")" --session --scope ZZZ1; [ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"
report "a local-command caveat row is not a new owner turn: narrowing refused (rc=$rc)" $?
on11 "$tx_a" --session --scope "LOOP7 LOOP8 LOOP9"; [ "$rc" -eq 0 ] && grep -qx 'run-scope: LOOP7 LOOP8 LOOP9' "$sf10"
report "a widening (every armed item kept) goes through in the same owner turn (rc=$rc)" $?
on11 "$tx_a" --session; [ "$rc" -eq 0 ] && ! grep -q '^run-scope:' "$sf10" && ! grep -q '^run-scope:' "$mk10"
report "on --session with no scope drops the scope in the same owner turn (rc=$rc)" $?
on11 "$tx_a" --session --scope LOOP7; [ "$rc" -ne 0 ] && ! grep -q '^run-scope:' "$sf10"
report "adding a scope to an armed unscoped on in the same owner turn is refused (rc=$rc)" $?
arms "LOOP7 LOOP8"; on11 "$tx_b" --session --scope ZZZ1
[ "$rc" -eq 0 ] && grep -qx 'run-scope: ZZZ1' "$sf10" && grep -qx 'scope-turn: u-own-b' "$sf10" && grep -qx 'scope-turn: u-own-b' "$mk10"
report "a new owner message lets a different scope through and records its turn (rc=$rc out=$out)" $?
rm -f "${sf10:?}" "${mk10:?}"; on11 "$tx_none" --session --scope LOOP7
[ "$rc" -ne 0 ] && [ "$(head -1 "$sf10")" = on ] && ! grep -q '^run-scope:' "$sf10" \
    && case "$out" in (*"holds no message from the owner"*"no run scope"*) true ;; (*) false ;; esac
report "the first scope with no owner message is refused, and pull mode is on with no scope (rc=$rc out=$out)" $?
rm -f "${sf10:?}" "${mk10:?}"
out=$(cd "$w10" && PATH="$nojq" MAXINE_AGENTS_TRANSCRIPT="$tx_a" CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session --scope LOOP7 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(head -1 "$sf10")" = on ] && ! grep -q '^run-scope:' "$sf10" \
    && case "$out" in (*"jq is not installed"*"no run scope"*) true ;; (*) false ;; esac
report "no jq: the first scope is refused, saying why, and pull mode is on with no scope (rc=$rc out=$out)" $?
arms "LOOP7 LOOP8"
out=$(cd "$w10" && PATH="$nojq" MAXINE_AGENTS_TRANSCRIPT="$tx_b" CLAUDE_CODE_SESSION_ID=sess-A "$fh" on --session --scope ZZZ1 2>&1); rc=$?
[ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$sf10"; report "no jq: a different scope over an armed one is refused (rc=$rc out=$out)" $?
# a machine-wide on has no scope, and says so when one was asked for
rm -f "${sf10:?}" "${mk10:?}"; (cd "$w10" && "$fh" on >/dev/null 2>&1)
on11 "$tx_a" --session --scope LOOP7
case "$out" in (*"left machine-wide"*"the run scope was not recorded: a machine-wide on has no scope (every ready card counts)"*) rc=0 ;; (*) rc=1 ;; esac
[ "$rc" -eq 0 ] && ! grep -q '^run-scope:' "$sf10"; report "a scope asked for over a machine-wide on is not recorded, and the read-back says so ($out)" $?

# the drain check hands the scope to the scheduler as next --only and believes its answer
arms "LOOP8"; ready7; off10
allowed "a ready card outside an id scope does not refuse off (the scheduler spawns nothing in it)" drained
grep -qx -- 'next --only LOOP8' "$fake_dir/swarm-scheduler.next.args" 2>/dev/null; report "the drain check calls next --only with the run scope" $?
case "$out" in (*"this run's scope: LOOP8"*) rc=0 ;; (*) rc=1 ;; esac
report "the drain report names the run scope ($out)" "$rc"
arms "LOOP7"; spawn1; off10; refused "a ready card in an id scope refuses off" LOOP7
arms "LOOP7 epic:ga"; printf '%s\n' '# scope: the card epics could not be read; only the ids --only lists count' \
    '# cap=3 active=0 throttle=0 load=ok picked=0 live=0' > "$fake_dir/swarm-scheduler.next.out"; off10
refused "an epic scope whose card epics cannot be read refuses off" "could not read: the card epics"
arms "LOOP7 epic:ga"; printf '%s\n' '# scope: the card epics could not be read; only the ids --only lists count' 'spawn LOOP7' \
    '# cap=3 active=0 throttle=0 load=ok picked=1 live=0' > "$fake_dir/swarm-scheduler.next.out"; off10
refused "an id the scope lists still counts when the epics cannot be read" "ready to spawn: LOOP7"
arm; spawn1; off10; refused "an on with no scope counts every ready card" LOOP7
grep -qx -- 'next' "$fake_dir/swarm-scheduler.next.args" 2>/dev/null; report "an on with no scope calls next with no --only" $?
# a hold under a scope: only a ready card inside the scope keeps it a reason
hold11() { printf '%s\n' '# hold: load (1m loadavg over ncpu*2)' '# cap=3 active=0 throttle=0 load=high picked=0 live=0' \
    > "$fake_dir/swarm-scheduler.next.out"; }
arms "LOOP8"; ready7; hold11; off10
allowed "a load hold with nothing ready in the scope is drained" drained
arms "LOOP7"; ready7; hold11; off10
refused "a load hold with a ready card in the scope refuses off" "ready behind it: LOOP7"
cards11() { printf '%s\n' "$@" > "$fake_dir/swarm-scheduler.cards.out"; }
arms "epic:ga"; ready7; hold11; cards11 "LOOP7 ga" "LOOP8 other"; off10
refused "a load hold with a ready card of the scoped epic refuses off" "ready behind it: LOOP7"
arms "epic:other"; ready7; hold11; cards11 "LOOP7 ga" "LOOP8 other"; off10
allowed "a load hold with only another epic's card ready is drained" drained
arms "epic:ga"; ready7; hold11; echo 3 > "$fake_dir/swarm-scheduler.cards.rc"; off10
refused "a load hold whose scope's card epics cannot be read refuses off" "card epics (swarm-scheduler.sh cards"

# the real scheduler at cap 1: the scope acts before the budget, so an out-of-scope card ranked first does not hide LOOP8
wq="${tmp:?}/scoped"
make_fixture_repo "$wq" '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["LOOP"]}'
mkdir -p "$wq/kanban/backlog" "$wq/kanban/in-progress" "$wq/kanban/review" "$wq/kanban/done"
for c in "LOOP7 src/a.sh" "LOOP8 src/b.sh"; do
    set -- $c
    printf '%s\n' '---' "id: $1" 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' "# $1 -- fixture" '' \
        '## Exact files to touch' "- \`$2\`" > "$wq/kanban/backlog/$1-x.md"
done
git -C "$wq" add -A; git -C "$wq" commit -q -m board
out=$(cd "$wq" && MAXINE_AGENTS_SWARM_MAXAGENTS=1 "$plugin_root/scripts/swarm-scheduler.sh" next 2>/dev/null)
[ "$(printf '%s\n' "$out" | grep '^spawn')" = "spawn LOOP7" ]; report "control: unscoped at cap 1 the scheduler spawns only LOOP7 ($out)" $?
(cd "$wq" && MAXINE_AGENTS_TRANSCRIPT="$tx_a" CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session --scope LOOP8 >/dev/null 2>&1)
out=$(cd "$wq" && MAXINE_AGENTS_SWARM_MAXAGENTS=1 CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" \
    MAXINE_AGENTS_TRANSCRIPT="$no_off_tx" "$helper" off 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(head -1 "$wq/.claude/.pull-mode")" = on ] && case "$out" in (*"ready to spawn: LOOP8"*) true ;; (*) false ;; esac
report "ready LOOP7 LOOP8 at cap 1, scope LOOP8: off is refused and names LOOP8 (rc=$rc out=$out)" $?
# the reviewer's sequence on the real readers: a scope narrowed in the same owner turn cannot drain the loop
rm -f "${wq:?}/.claude/.pull-mode" "${wq:?}/.git/maxine-agents/pull-mode-armed"
(cd "$wq" && MAXINE_AGENTS_TRANSCRIPT="$tx_a" CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session --scope "LOOP7 LOOP8" >/dev/null 2>&1)
out=$(cd "$wq" && MAXINE_AGENTS_TRANSCRIPT="$tx_a" CLAUDE_CODE_SESSION_ID=sess-A "$helper" on --session --scope ZZZ1 2>&1); rc=$?
[ "$rc" -ne 0 ] && grep -qx 'run-scope: LOOP7 LOOP8' "$wq/.claude/.pull-mode"; report "the agent's narrowing to ZZZ1 in the owner's turn is refused (rc=$rc out=$out)" $?
out=$(cd "$wq" && CLAUDE_CODE_SESSION_ID=sess-A CLAUDE_CONFIG_DIR="$tmp/nocfg" MAXINE_AGENTS_TRANSCRIPT="$no_off_tx" "$helper" off 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ "$(head -1 "$wq/.claude/.pull-mode")" = on ] && case "$out" in (*"ready to spawn: LOOP7"*) true ;; (*) false ;; esac
report "... and off is still refused, naming LOOP7 (rc=$rc out=$out)" $?
unset LOOP_TELEMETRY_LOG

if [ "$fail" -eq 0 ]; then
    echo "check-pull-mode: ok"
    exit 0
fi
echo "check-pull-mode: $fail check(s) FAILED" >&2
exit 1
