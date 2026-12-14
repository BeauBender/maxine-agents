#!/bin/bash
# tests/check-still-actionable-reStop.sh -- selftest for the re-stop rules of
# plugins/maxine-agents/hooks/check-still-actionable.sh (LOOP135, #220). Fast
# companion to tests/check-still-actionable.sh (which takes minutes).
#
# In pull-mode the Stop hook refused every stop while work was ready, and never
# read the payload's stop_hook_active. One consumer session got dozens of
# consecutive refusals, each answered with "still waiting" text and each
# reprinting ~30 lines; a model making one tool call per round could be refused
# forever. Two rules now bound that:
#   IDLE  stop_hook_active=true and the transcript shows no tool_use after the
#         LAST refusal feedback record (found by a whole-file fixed-string
#         search for the hook's own refusal line) -> one short line, stop
#         allowed. A tool_use since the refusal keeps today's refusal.
#   CAP   pullMode.maxRefusalsPerTurn (default 30): a turn's refusals are
#         counted in .claude/.stop-refusals.log; at the cap the stop is allowed
#         with a line saying so. stop_hook_active=false (a new turn) resets it.
# An unreadable, missing or marker-less transcript keeps today's behaviour
# (refuse). Uncommitted work is never an idle re-stop (refused as before, the
# cap still bounds it).
#
# Each rule is a function in the hook; every case is run against the real hook
# (must pass) and against a copy with that one rule neutralized (must FAIL),
# so a case that cannot detect its rule's removal is itself a failure.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-restop-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

SESS="sessR"
CFG_ON='{"enabled": true, "pullMode": {"default": "on"}, "probes": {"stillActionable": ["echo ready-card-exists"]}}'

# --- transcript fixtures ----------------------------------------------------
FB='{"type":"user","message":{"role":"user","content":"Stop hook feedback:\n[check-still-actionable] pull-mode is ON and there is still actionable work.\nYou are the orchestrator"}}'
TXT='{"type":"assistant","message":{"content":[{"type":"text","text":"still waiting on the background agent"}]}}'
TOOL='{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}]}}'
RES='{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"ok"}]}}'
# prose that merely quotes a tool_use block (escaped quotes) is not a call
QUOTED='{"type":"assistant","message":{"content":[{"type":"text","text":"the record {\"type\":\"tool_use\"} is what I would look for"}]}}'
HONOURED='{"type":"attachment","attachment":{"content":"[check-still-actionable] pull-mode is ON; stop honoured: a declared wait"}}'

# tr <file> <record>... -- write a transcript
tr_write() { local f="$1"; shift; printf '%s\n' "$@" > "$f"; }

# --- hook copies ------------------------------------------------------------
REAL_HOOK="$plugin_root/hooks/check-still-actionable.sh"
# mutant <name> <function> [rc] -- copy the plugin and make <function> return
# <rc> at once (default 1 = "rule does not apply"; 0 = "rule always applies").
# Prints the mutated hook's path.
mutant() {
    local d="$tmp/mut-$1"
    mkdir -p "$d"
    cp -R "$plugin_root"/. "$d"/
    sed "s/^$2() {/$2() { return ${3:-1};/" "$d/hooks/check-still-actionable.sh" > "$d/hooks/check-still-actionable.sh.new"
    mv "$d/hooks/check-still-actionable.sh.new" "$d/hooks/check-still-actionable.sh"
    chmod +x "$d/hooks/check-still-actionable.sh"
    if cmp -s "$plugin_root/hooks/check-still-actionable.sh" "$d/hooks/check-still-actionable.sh"; then
        echo "FAIL - mutant $1: function $2 not found in the hook (cannot neutralize it)" >&2
        fail=$((fail + 1))
    fi
    printf '%s\n' "$d/hooks/check-still-actionable.sh"
}

# --- fixture ----------------------------------------------------------------
n=0
# mkrepo [config] -- a committed clean fixture repo; prints its path
mkrepo() {
    n=$((n + 1))
    local d="$tmp/repo$n"
    make_fixture_repo "$d" "${1:-$CFG_ON}" >/dev/null 2>&1
    git -C "$d" add -A >/dev/null 2>&1
    git -C "$d" commit -q -m config >/dev/null 2>&1
    printf '%s\n' "$d"
}
# stop <hook> <dir> <payload-json> -- run the hook; sets $out and $rc
stop() {
    out=$(printf '%s' "$3" | (cd "$2" && "$1") 2>&1)
    rc=$?
}
payload() { # payload <active:true|false|none> <transcript|none>
    local a="" t=""
    case "$1" in none) ;; *) a=",\"stop_hook_active\":$1" ;; esac
    case "$2" in none) ;; *) t=",\"transcript_path\":\"$2\"" ;; esac
    printf '{"session_id":"%s"%s%s}' "$SESS" "$a" "$t"
}
nlines() { printf '%s\n' "$1" | grep -c .; }

# A case sets cf=1 on any failed assertion; returns 0 when all held.
cf=0
expect() { # expect <label> <0|1 ok>
    if [ "$2" -ne 0 ]; then echo "  assert failed: $1" >&2; cf=1; fi
}
rc_is() { [ "$rc" -eq "$2" ]; expect "$1 (rc=$rc, want $2)" $?; }

# ===========================================================================
# Cases. Each takes the hook to run and returns 0 when its rule held.
# ===========================================================================

case_idle() { # IDLE: no tool_use after the last refusal -> one line, allowed
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/idle.jsonl"
    tr_write "$t" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "idle re-stop is let through" 0
    [ "$(nlines "$out")" -le 1 ]; r=$?; expect "at most one output line (got $(nlines "$out"))" $r
    [ "${#out}" -le 240 ]; expect "the line is short (${#out} chars)" $?
    printf '%s' "$out" | grep -qi 'idle'; expect "the line says it was an idle re-stop" $?
    # a tool_use BEFORE the last refusal does not count: search is whole-file, last record wins
    tr_write "$t" "$FB" "$TOOL" "$RES" "$FB" "$TXT" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a tool_use before the LAST refusal does not make the re-stop productive" 0
    # an escaped (quoted) tool_use in prose is not a call
    tr_write "$t" "$FB" "$QUOTED"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a quoted tool_use string in prose is not a call" 0
    # an earlier honoured-stop line is not a refusal record: the real refusal is the last one
    tr_write "$t" "$FB" "$TOOL" "$HONOURED" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a stop-honoured record does not reset the idle window (tool_use came after the real refusal -> refused)" 2
    return "$cf"
}

case_productive() { # a tool call since the last refusal -> refused as today
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/prod.jsonl"
    tr_write "$t" "$FB" "$TXT" "$TOOL" "$RES" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "productive re-stop is refused" 2
    printf '%s' "$out" | grep -qF 'still actionable work'; expect "the full nudge is printed" $?
    tr_write "$t" "$FB" "$TOOL" "$RES" "$FB" "$TOOL"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a tool_use after the last of several refusals is refused" 2
    # the first stop of a turn (stop_hook_active false / absent) is never idle
    tr_write "$t" "$FB" "$TXT"
    stop "$h" "$d" "$(payload false "$t")"
    rc_is "stop_hook_active=false is refused whatever the transcript" 2
    stop "$h" "$d" "$(payload none "$t")"
    rc_is "no stop_hook_active field is refused" 2
    return "$cf"
}

case_unreadable() { # missing / unreadable / marker-less transcript -> today's behaviour
    local h="$1" d t; cf=0
    d=$(mkrepo)
    stop "$h" "$d" "$(payload true "$tmp/does-not-exist.jsonl")"
    rc_is "missing transcript file keeps the refusal" 2
    stop "$h" "$d" "$(payload true none)"
    rc_is "no transcript_path keeps the refusal" 2
    t="$tmp/nomarker.jsonl"
    tr_write "$t" "$TXT" "$TOOL" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a transcript with no refusal record keeps the refusal" 2
    t="$tmp/empty.jsonl"; : > "$t"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "an empty transcript keeps the refusal" 2
    t="$tmp/locked.jsonl"
    tr_write "$t" "$FB" "$TXT"; chmod 000 "$t"
    if [ -r "$t" ]; then
        : # running as a user that reads anything (root): the unreadable arm cannot be built here
    else
        stop "$h" "$d" "$(payload true "$t")"
        rc_is "an unreadable transcript keeps the refusal" 2
    fi
    chmod 644 "$t"
    t="$tmp/dir.jsonl"; mkdir -p "$t"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a transcript path that is a directory keeps the refusal" 2
    return "$cf"
}

case_uncommitted() { # uncommitted work: not an idle re-stop
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/unc.jsonl"
    tr_write "$t" "$FB" "$TXT"
    echo dirty > "$d/untracked-work.txt"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "an idle re-stop WITH uncommitted work is still refused" 2
    printf '%s' "$out" | grep -qF 'untracked-work.txt'; expect "the uncommitted file is still reported" $?
    return "$cf"
}

case_cap() { # CAP: pullMode.maxRefusalsPerTurn
    local h="$1" d t; cf=0
    d=$(mkrepo '{"enabled": true, "pullMode": {"default": "on", "maxRefusalsPerTurn": 3}, "probes": {"stillActionable": ["echo ready-card-exists"]}}')
    t="$tmp/cap.jsonl"
    tr_write "$t" "$FB" "$TOOL"
    stop "$h" "$d" "$(payload false "$t")"; rc_is "cap=3: refusal 1 (new turn)" 2
    stop "$h" "$d" "$(payload true "$t")";  rc_is "cap=3: refusal 2" 2
    stop "$h" "$d" "$(payload true "$t")";  rc_is "cap=3: refusal 3" 2
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "cap=3: the 4th stop of the turn is let through" 0
    [ "$(nlines "$out")" -le 1 ]; r=$?; expect "cap line is a single line (got $(nlines "$out"))" $r
    printf '%s' "$out" | grep -qF 'maxRefusalsPerTurn'; expect "the line names pullMode.maxRefusalsPerTurn" $?
    printf '%s' "$out" | grep -qF '3'; expect "the line names the cap" $?
    # a new turn (stop_hook_active=false) starts counting again
    stop "$h" "$d" "$(payload false "$t")"
    rc_is "a new turn is refused again (the count reset)" 2
    # the state file is not read back as uncommitted work in a repo that does not ignore it
    printf '%s' "$out" | grep -qF 'working tree clean'; expect "the state file is not reported as uncommitted work" $?
    # uncommitted work does not exempt a turn from the cap
    d=$(mkrepo '{"enabled": true, "pullMode": {"default": "on", "maxRefusalsPerTurn": 2}, "probes": {"stillActionable": ["echo ready-card-exists"]}}')
    echo dirty > "$d/untracked-work.txt"
    stop "$h" "$d" "$(payload false "$t")"; rc_is "uncommitted, cap=2: refusal 1" 2
    stop "$h" "$d" "$(payload true "$t")";  rc_is "uncommitted, cap=2: refusal 2" 2
    stop "$h" "$d" "$(payload true "$t")";  rc_is "uncommitted, cap=2: the 3rd stop is let through" 0
    return "$cf"
}

case_cap_default() { # CAP default 30; a non-numeric value falls back to it
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/capd.jsonl"
    tr_write "$t" "$FB" "$TOOL"
    mkdir -p "$d/.claude"
    printf '%s 29\n' "$SESS" > "$d/.claude/.stop-refusals.log"
    stop "$h" "$d" "$(payload true "$t")"; rc_is "default cap: the 30th refusal is still a refusal" 2
    stop "$h" "$d" "$(payload true "$t")"; rc_is "default cap: the 31st stop is let through" 0
    printf '%s' "$out" | grep -qF '30'; expect "the line names the default cap 30" $?
    d=$(mkrepo '{"enabled": true, "pullMode": {"default": "on", "maxRefusalsPerTurn": "lots"}, "probes": {"stillActionable": ["echo ready-card-exists"]}}')
    mkdir -p "$d/.claude"
    printf '%s 29\n' "$SESS" > "$d/.claude/.stop-refusals.log"
    stop "$h" "$d" "$(payload true "$t")"; rc_is "non-numeric cap falls back to 30 (refusal 30)" 2
    stop "$h" "$d" "$(payload true "$t")"; rc_is "non-numeric cap falls back to 30 (stop 31 allowed)" 0
    # another session's count is not this session's
    d=$(mkrepo)
    mkdir -p "$d/.claude"
    printf 'othersess 500\n' > "$d/.claude/.stop-refusals.log"
    stop "$h" "$d" "$(payload true "$t")"; rc_is "another session's count is ignored" 2
    return "$cf"
}

# --- the real hook: every case must pass -------------------------------------
for c in idle productive unreadable uncommitted cap cap_default; do
    "case_$c" "$REAL_HOOK"; report "$c: real hook" $?
done

# --- mutation probes: neutralizing a rule must make ITS case fail -------------
probe() { # probe <label> <case> <function> <rc> <description>
    local m
    m=$(mutant "$1" "$3" "$4")
    "case_$2" "$m" >/dev/null 2>&1
    if [ $? -ne 0 ]; then
        report "mutation: $5 -> the $2 case fails" 0
    else
        report "mutation: $5 -> the $2 case STILL PASSES (the case cannot see the rule)" 1
    fi
}
probe idle-off idle _csa_idle_restop 1 "idle rule removed"
probe cap-off cap _csa_refusal_cap_hit 1 "cap rule removed"
probe capd-off cap_default _csa_refusal_cap_hit 1 "cap rule removed (default/fallback case)"
probe idle-always productive _csa_idle_restop 0 "every re-stop treated as idle"
probe idle-always2 unreadable _csa_idle_restop 0 "every re-stop treated as idle (unreadable transcript)"
probe idle-always3 uncommitted _csa_idle_restop 0 "every re-stop treated as idle (uncommitted work)"

if [ "$fail" -ne 0 ]; then
    echo "check-still-actionable-reStop: $fail failure(s)" >&2
    exit 1
fi
echo "check-still-actionable-reStop: all checks passed"
