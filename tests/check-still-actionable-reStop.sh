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
#         counted in .claude/.stop-refusals.log, one line per session (at most
#         50); at the cap the stop is allowed with a line saying so.
#         stop_hook_active=false (a new turn) resets it.
# An unreadable, missing or marker-less transcript keeps today's behaviour
# (refuse). Uncommitted work is never an idle re-stop (refused as before, the
# cap still bounds it). An idle re-stop is allowed only when something will wake
# the session: here a background task it started that has not ended (a finished
# or stopped one does not count), or, with no wake source, when the cap cannot
# end the turn (it is 0, or the count cannot be saved).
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
# a background command this session started (the result names its task id), its end, and a TaskStop of it
BG='{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_9","content":"Command running in background with ID: bjob1"}]},"toolUseResult":{"stdout":"","stderr":"","interrupted":false,"isImage":false,"noOutputExpected":false,"backgroundTaskId":"bjob1"}}'
BGDONE='{"type":"user","isSidechain":false,"origin":{"kind":"task-notification","producer":"session-task"},"message":{"role":"user","content":"<task-notification>\n<task-id>bjob1</task-id>\n<status>completed</status>\n</task-notification>"}}'
BGSTOP='{"type":"assistant","isSidechain":false,"message":{"content":[{"type":"tool_use","id":"toolu_10","name":"TaskStop","input":{"task_id":"bjob1"}}]}}'
AGENT='{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_8","content":"launched"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"aag1"}}'
AGDONE='{"type":"attachment","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"task-notification","origin":{"kind":"task-notification"},"prompt":"<task-notification>\n<task-id>aag1</task-id>\n<status>completed</status>\n</task-notification>"}}'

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
    rm -rf "${d:?}/.git/maxine-agents/stop-state" # the directory is reused: no case has read another case's report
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

case_idle() { # IDLE with a wake source (an unfinished background task): no tool_use after the last refusal -> one line, allowed
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/idle.jsonl"
    tr_write "$t" "$BG" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "idle re-stop with a running background task is let through" 0
    [ "$(nlines "$out")" -le 1 ]; r=$?; expect "at most one output line (got $(nlines "$out"))" $r
    [ "${#out}" -le 240 ]; expect "the line is short (${#out} chars)" $?
    printf '%s' "$out" | grep -qi 'idle'; expect "the line says it was an idle re-stop" $?
    printf '%s' "$out" | grep -qF 'background task'; expect "the line names the wake source" $?
    # a tool_use BEFORE the last refusal does not count: search is whole-file, last record wins
    tr_write "$t" "$BG" "$FB" "$TOOL" "$RES" "$FB" "$TXT" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a tool_use before the LAST refusal does not make the re-stop productive" 0
    # an escaped (quoted) tool_use in prose is not a call
    tr_write "$t" "$BG" "$FB" "$QUOTED"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a quoted tool_use string in prose is not a call" 0
    # an earlier honoured-stop line is not a refusal record: the real refusal is the last one
    tr_write "$t" "$BG" "$FB" "$TOOL" "$HONOURED" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a stop-honoured record does not reset the idle window (tool_use came after the real refusal -> refused)" 2
    # an async subagent whose notification has not come is a wake source too
    tr_write "$t" "$AGENT" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "idle re-stop with an async subagent still running is let through" 0
    return "$cf"
}

case_idle_nowake() { # IDLE with nothing to wake the session -> refused and counted
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/nowake.jsonl"
    tr_write "$t" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "idle re-stop with no wake source is refused" 2
    printf '%s' "$out" | grep -qF 'nothing will wake this session'; expect "the refusal says nothing will wake the session" $?
    [ "$(cat "$d/.claude/.stop-refusals.log" 2>/dev/null)" = "$SESS 1" ]; r=$?; expect "the refusal is counted ($(cat "$d/.claude/.stop-refusals.log" 2>/dev/null))" $r
    tr_write "$t" "$BG" "$BGDONE" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a background task that finished is not a wake source" 2
    tr_write "$t" "$BG" "$BGSTOP" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a background task stopped with TaskStop is not a wake source" 2
    tr_write "$t" "$AGENT" "$AGDONE" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "an async subagent whose notification arrived is not a wake source" 2
    tr_write "$t" "$(printf '%s' "$BG" | sed 's/"isSidechain":false/"isSidechain":true/')" "$FB" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a subagent's own background task is not this session's" 2
    return "$cf"
}

case_idle_exception() { # the recorded exception: no wake source, but the cap cannot end the turn -> allowed
    local h="$1" d t; cf=0
    t="$tmp/exc.jsonl"; tr_write "$t" "$FB" "$TXT"
    d=$(mkrepo '{"enabled": true, "pullMode": {"default": "on", "maxRefusalsPerTurn": 0}, "probes": {"stillActionable": ["echo ready-card-exists"]}}')
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "cap 0: an idle re-stop with no wake source is let through" 0
    printf '%s' "$out" | grep -qF 'cannot end this turn'; expect "the line says why" $?
    d=$(mkrepo)
    rm -f "${d:?}/.claude/.stop-refusals.log"; mkdir -p "$d/.claude/.stop-refusals.log"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a refusal count that cannot be saved: an idle re-stop with no wake source is let through" 0
    printf '%s' "$out" | grep -qF 'cannot end this turn'; expect "the line says why" $?
    rmdir "$d/.claude/.stop-refusals.log"
    return "$cf"
}

case_productive() { # a tool call since the last refusal -> refused as today
    local h="$1" d t; cf=0
    d=$(mkrepo); t="$tmp/prod.jsonl"
    tr_write "$t" "$BG" "$FB" "$TXT" "$TOOL" "$RES" "$TXT"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "productive re-stop is refused, even with a background task running" 2
    printf '%s' "$out" | grep -qF 'still actionable work'; expect "the full nudge is printed" $?
    tr_write "$t" "$BG" "$FB" "$TOOL" "$RES" "$FB" "$TOOL"
    stop "$h" "$d" "$(payload true "$t")"
    rc_is "a tool_use after the last of several refusals is refused" 2
    # the first stop of a turn (stop_hook_active false / absent) is never idle
    tr_write "$t" "$BG" "$FB" "$TXT"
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
    tr_write "$t" "$BG" "$TXT" "$TOOL" "$TXT"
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
    [ "$(printf '%s\n' "$out" | grep -c 'stop allowed: pullMode.maxRefusalsPerTurn')" = 1 ] \
        && printf '%s\n' "$out" | tail -n 1 | grep -qF 'stop allowed: pullMode.maxRefusalsPerTurn'; r=$?
    expect "the cap note is one line, after the state report" $r
    printf '%s' "$out" | grep -qF 'state (pull-mode=on)'; expect "the state is printed before the cap note" $?
    printf '%s' "$out" | grep -qF 'work left behind: advisory: ready-card-exists'; expect "the cap note names the advisory line" $?
    printf '%s' "$out" | grep -qF 'maxRefusalsPerTurn'; expect "the line names pullMode.maxRefusalsPerTurn" $?
    printf '%s' "$out" | grep -qF '3'; expect "the line names the cap" $?
    # a new turn (stop_hook_active=false) starts counting again
    stop "$h" "$d" "$(payload false "$t")"
    rc_is "a new turn is refused again (the count reset)" 2
    # the state file is not read back as uncommitted work in a repo that does not ignore it
    rm -rf "${d:?}/.git/maxine-agents/stop-state"; stop "$h" "$d" "$(payload false "$t")"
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

case_sessions() { # one count per session: interleaved idle refusals of two sessions each still reach the cap
    local h="$1" d t s i saved; cf=0
    d=$(mkrepo '{"enabled": true, "pullMode": {"default": "on", "maxRefusalsPerTurn": 3}, "probes": {"stillActionable": ["echo ready-card-exists"]}}')
    t="$tmp/sess.jsonl"; tr_write "$t" "$FB" "$TXT"
    rm -f "${d:?}/.claude/.stop-refusals.log"
    saved="$SESS"
    for i in 1 2 3; do
        for s in sessA sessB; do
            SESS="$s"; stop "$h" "$d" "$(payload true "$t")"; rc_is "$s: idle refusal $i of 3, interleaved with the other session" 2
        done
    done
    for s in sessA sessB; do
        SESS="$s"; stop "$h" "$d" "$(payload true "$t")"; rc_is "$s: the 4th stop reaches the cap" 0
        printf '%s' "$out" | grep -qF 'maxRefusalsPerTurn=3'; expect "$s: the line names the cap" $?
    done
    SESS="$saved"
    [ "$(grep -c . "$d/.claude/.stop-refusals.log")" = 2 ]; r=$?; expect "one line per session ($(tr '\n' '|' < "$d/.claude/.stop-refusals.log"))" $r
    # at most 50 lines: the oldest other sessions drop first, this session's line is kept
    i=1; : > "$d/.claude/.stop-refusals.log"
    while [ "$i" -le 60 ]; do printf 'old%s 1\n' "$i" >> "$d/.claude/.stop-refusals.log"; i=$((i + 1)); done
    stop "$h" "$d" "$(payload true "$t")"; rc_is "a 60-line log: this session's idle refusal is still counted" 2
    [ "$(grep -c . "$d/.claude/.stop-refusals.log")" = 50 ]; r=$?; expect "the log keeps 50 lines ($(grep -c . "$d/.claude/.stop-refusals.log"))" $r
    grep -qx "$SESS 1" "$d/.claude/.stop-refusals.log" && grep -qx 'old60 1' "$d/.claude/.stop-refusals.log" \
        && ! grep -qx 'old11 1' "$d/.claude/.stop-refusals.log"; expect "the oldest lines are the ones dropped" $?
    [ -z "$(find "$d/.claude" -maxdepth 1 -name '.stop-refusals.log.*')" ] && [ -z "$(find "$d/.git/maxine-agents" -maxdepth 1 -name 'stop-refusals.*' 2>/dev/null)" ]
    expect "no temp file is left behind, in the tree or under .git" $?
    ! git -C "$d" status --porcelain -uall | grep -v '^.. \.claude/\.stop-refusals\.log$' | grep -q 'stop-refusals'; r=$?
    expect "the only stop-refusals file in the tree is the log itself ($(git -C "$d" status --porcelain -uall | grep stop-refusals | tr '\n' '|'))" $r
    # where the temp file is made: a logging mv first on PATH records the source of the mv onto the log
    mkdir -p "$tmp/mvlog-bin"; : > "$tmp/mvlog.txt"
    printf '#!/bin/bash\nprintf "%%s|" "$@" >> "%s"; printf "\\n" >> "%s"\nexec /bin/mv "$@"\n' "$tmp/mvlog.txt" "$tmp/mvlog.txt" > "$tmp/mvlog-bin/mv"
    chmod +x "$tmp/mvlog-bin/mv"
    rm -f "${d:?}/.claude/.stop-refusals.log"
    out=$(printf '%s' "$(payload true "$t")" | (cd "$d" && PATH="$tmp/mvlog-bin:$PATH" "$h") 2>&1); rc=$?
    rc_is "with a logging mv on PATH: one idle refusal is counted" 2
    [ "$(cat "$d/.claude/.stop-refusals.log" 2>/dev/null)" = "$SESS 1" ]; r=$?; expect "... as this session's line ($(tr '\n' '|' < "$d/.claude/.stop-refusals.log" 2>/dev/null))" $r
    s=$(grep -F "|$d/.claude/.stop-refusals.log|" "$tmp/mvlog.txt" | head -1)
    case "$s" in "-f|$d/.git/maxine-agents/stop-refusals."??????"|$d/.claude/.stop-refusals.log|") r=0 ;; *) r=1 ;; esac
    expect "the mv onto the log moves a temp file from .git/maxine-agents/stop-refusals.* (logged: ${s:-no mv onto the log})" $r
    # with no .git directory at the repo root the log is rewritten in place
    git -C "$d" worktree add -q --detach "$tmp/sess-wt" >/dev/null 2>&1
    mkdir -p "$tmp/sess-wt/.claude"; printf 'otherwt 2\n' > "$tmp/sess-wt/.claude/.stop-refusals.log"
    out=$(printf '%s' "$(payload true "$t")" | (cd "$tmp/sess-wt" && _MAXINE_AGENTS_ROOT_CACHE="$tmp/sess-wt" "$h") 2>&1); rc=$?
    rc_is "a root whose .git is a file: the idle refusal is still counted" 2
    [ "$(cat "$tmp/sess-wt/.claude/.stop-refusals.log")" = "$(printf 'otherwt 2\n%s 1' "$SESS")" ]; r=$?
    expect "... in place, keeping the other session's line ($(tr '\n' '|' < "$tmp/sess-wt/.claude/.stop-refusals.log"))" $r
    git -C "$d" worktree remove --force "$tmp/sess-wt" >/dev/null 2>&1
    # a symlinked or unwritable log is a count that cannot be saved
    rm -f "${d:?}/.claude/.stop-refusals.log"; printf '%s 0\n' "$SESS" > "$tmp/elsewhere.log"
    ln -s "$tmp/elsewhere.log" "$d/.claude/.stop-refusals.log"
    stop "$h" "$d" "$(payload true "$t")"; rc_is "a symlinked log: an idle re-stop with no wake source is let through" 0
    printf '%s' "$out" | grep -qF 'cannot end this turn'; expect "the line says why" $?
    [ "$(cat "$tmp/elsewhere.log")" = "$SESS 0" ]; expect "the link's target is not written" $?
    rm -f "${d:?}/.claude/.stop-refusals.log"; printf '%s 0\n' "$SESS" > "$d/.claude/.stop-refusals.log"
    chmod 444 "$d/.claude/.stop-refusals.log"
    if [ -w "$d/.claude/.stop-refusals.log" ]; then
        echo "note - running as a user that can write a 0444 file; skipping the unwritable-log row"
    else
        stop "$h" "$d" "$(payload true "$t")"; rc_is "an unwritable log: an idle re-stop with no wake source is let through" 0
        [ "$(cat "$d/.claude/.stop-refusals.log")" = "$SESS 0" ]; expect "the unwritable log is left as it was" $?
    fi
    chmod 644 "$d/.claude/.stop-refusals.log"
    return "$cf"
}

# --- the real hook: every case must pass -------------------------------------
for c in idle idle_nowake idle_exception productive unreadable uncommitted cap cap_default sessions; do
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
probe wake-off idle _csa_wake_source 1 "wake-source rule removed (nothing ever wakes)"
probe wake-always idle_nowake _csa_wake_source 0 "every idle re-stop treated as woken"

if [ "$fail" -ne 0 ]; then
    echo "check-still-actionable-reStop: $fail failure(s)" >&2
    exit 1
fi
echo "check-still-actionable-reStop: all checks passed"
