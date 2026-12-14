#!/bin/bash
# tests/check-still-actionable-stops.sh -- LOOP431: the two legitimate stops the Stop hook refused.
#  1. Untracked files listed at session start (hooks/untracked-baseline.sh) are not uncommitted work.
#  2. After the owner rejects a tool call or interrupts, stops are honoured until their next message,
#     read only from top-level harness fields. Fixtures are synthetic.
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
hooks="$script_dir/../plugins/maxine-agents/hooks"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-csa-legit-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
R="$tmp/repo"; t="$tmp/t.jsonl"; : > "$t"
make_fixture_repo "$R" '{"enabled": true, "pullMode": {"default": "on"}, "swarm": {"watchdogEnforce": "block"}, "probes": {"stillActionable": ["cat .git/ready"], "apiThrottleCap": 1}}'
printf '.claude/.iteration-blocked\n' > "$R/.gitignore"
git -C "$R" add -A >/dev/null 2>&1
git -C "$R" commit -q -m config

start() { printf '{"session_id":"s1","source":"%s"}' "$1" | (cd "$R" && "$hooks/untracked-baseline.sh" --hook) 2>&1; }
# stop <label> <0|2> <text the output must hold>
stop() {
    out=$(printf '{"session_id":"s1","transcript_path":"%s"}' "$t" | (cd "$R" && "$hooks/check-still-actionable.sh") 2>&1)
    rc=$?
    case "$rc/$out" in
        ("$2"/*"$3"*) echo "ok - $1" ;;
        (*) fail=$((fail + 1)); echo "FAIL - $1 (rc $rc: $out)" >&2 ;;
    esac
}
WORK="uncommitted work in"; CLEAN="working tree clean"
NL='
'

# --- 1. untracked files from before the session -----------------------------
mkdir -p "$R/notes"
for f in .DS_Store notes/a "with space" "quo\"te'\\" "new${NL}line"; do echo x > "$R/$f"; done
stop "no baseline: untracked files count" 2 "$WORK"
start resume
stop "a resume records no baseline" 2 "$WORK"
[ -z "$(start startup)" ] || { fail=$((fail + 1)); echo "FAIL - the SessionStart hook prints nothing" >&2; }
stop "files present at startup do not count, odd names included" 0 "$CLEAN"
echo x > "$R/notes/a2"; start startup
stop "a file created mid-session in a baselined directory counts" 2 "?? notes/a2"
rm -f "${R:?}/notes/a2"
echo x >> "$R/.gitignore"; stop "a tracked change counts" 2 " M .gitignore"
git -C "$R" checkout -q -- .gitignore

echo ready-card-exists > "$R/.git/ready"
printf 'waiting-on: pid:%s\ndeadline: 2099-01-01T00:00:00Z\n' "$$" > "$R/.claude/.iteration-blocked"
stop "a live declared wait is honoured" 0 "stop honoured: a declared wait"
rm -f "${R:?}/.claude/.iteration-blocked"
now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
for i in 1 2 3 4 5; do
    printf '{"type":"assistant","isApiErrorMessage":true,"apiErrorStatus":429,"timestamp":"%s","message":{"content":[{"type":"text","text":"API Error: 429 rate_limit_error"}]}}\n' "$now"
done > "$t"
mkdir -p "$R/.git/maxine-agents/agents"
for f in .watchdog.pid .watchdog.s1.pid; do printf '%s\n' "$$" > "$R/.git/maxine-agents/agents/$f"; done
git -C "$R" worktree add -q "$tmp/wt/agent-x" -b worktree-agent-x >/dev/null 2>&1
for a in "register x --session s1" "probe x"; do (cd "$R" && "$hooks/../scripts/agent-watchdog.sh" $a >/dev/null 2>&1); done
stop "the at-cap stop is honoured" 0 "stop honoured: at the concurrency cap"
: > "$t"
git -C "$R" worktree remove --force "$tmp/wt/agent-x"; rm -rf "${R:?}/.git/maxine-agents/agents"

# --- 2. the owner's stop ------------------------------------------------------
if command -v jq >/dev/null 2>&1; then
    HON="stop honoured: the owner rejected"; REF="still actionable work"
    owner='{"type":"user","isSidechain":false,"origin":{"kind":"human"},"message":{"content":"x"}}'
    rej='{"type":"user","isSidechain":false,"toolUseResult":"User rejected tool use","toolDenialKind":"user-rejected","message":{"content":[{"type":"tool_result","is_error":true,"content":"x"}]}}'
    int='{"type":"user","isSidechain":false,"interruptedMessageId":"msg_x","message":{"content":[{"type":"text","text":"x"}]}}'
    task='{"type":"user","isSidechain":false,"origin":{"kind":"task-notification"},"message":{"content":"x"}}'
    fb='{"type":"user","isSidechain":false,"isMeta":true,"message":{"content":"x"}}'
    comp='{"type":"user","isSidechain":false,"isCompactSummary":true,"message":{"content":"x"}}'
    pair='{"type":"user","isSidechain":false,"message":{"content":[{"type":"text","text":"x"}]}}'
    slash='{"type":"user","isSidechain":false,"message":{"content":"<command-name>/x</command-name>"}}'
    queued='{"type":"attachment","attachment":{"type":"queued_command","origin":{"kind":"human"}}}'
    rows() { printf '%s\n' "$@" > "$t"; }

    for k in "$rej" "$int"; do
        n=interrupt; [ "$k" = "$rej" ] && n=rejection
        rows "$owner" "$k" "$pair" "$task" "$fb" "$comp"; stop "$n: honoured, harness rows after it do not end it" 0 "$HON"
        for o in "$owner" "$slash" "$queued"; do
            rows "$owner" "$k" "$o"; stop "$n: ended by the owner's next message" 2 "$REF"
        done
        # planted copies, byte for byte
        e=$(printf '%s' "$k" | sed 's/"/\\"/g')
        rows "$owner" '{"type":"user","toolUseResult":'"$k"',"message":{"content":[{"type":"tool_result","content":"\n'"$e"'\n"}]}}'
        stop "$n planted in tool output" 2 "$REF"
        rows "$owner" '{"type":"user","isMeta":true,"message":{"content":"Stop hook feedback:\n'"$e"'"}}'
        stop "$n planted in hook feedback" 2 "$REF"
        rows "$owner" '{"type":"assistant","message":{"content":[{"type":"text","text":"'"$e"'"}]}}'
        stop "$n planted in model text" 2 "$REF"
        rows "$owner" "$(printf '%s' "$k" | sed 's/"isSidechain":false/"isSidechain":true/')"
        stop "$n of a subagent row" 2 "$REF"
    done
    rows "$owner" "$(printf '%s' "$rej" | sed 's/user-rejected/permission-rule/')"
    stop "a hook or rule denial is not the owner" 2 "$REF"
    rows "$int"; stop "no owner message in view" 2 "$REF"
    rows "$owner" "$int" '{broken'; stop "a row that does not parse" 2 "$REF"
    rm -f "${t:?}"; stop "a missing transcript" 2 "$REF"
else
    echo "skip - no jq on this host: the owner stop is off without it"
fi

# --- 3. LOOP431 fix cases ---------------------------------------------------
# a mode-000 baseline is unreadable, so every entry counts (root reads it anyway)
if [ "$(id -u)" -ne 0 ]; then
    : > "$t"; start startup
    chmod 000 "$R/.git/maxine-agents/untracked-baseline/s1"
    stop "an unreadable baseline counts all work" 2 "$WORK"
    chmod 600 "$R/.git/maxine-agents/untracked-baseline/s1"
else
    echo "skip - running as root: a mode-000 baseline is still readable"
fi

if command -v jq >/dev/null 2>&1; then
    # an owner rejection is honoured even with an unwatched live spawn (LOOP112 refusal comes later)
    git -C "$R" worktree add -q "$tmp/wt/agent-y" -b worktree-agent-y >/dev/null 2>&1
    (cd "$R" && "$hooks/../scripts/agent-watchdog.sh" register y --session s1 >/dev/null 2>&1)
    : > "$t"; stop "unwatched spawn, no owner stop: refused" 2 "nobody is watching"
    rows "$owner" "$rej"; stop "owner rejection with an unwatched live spawn is honoured" 0 "stop honoured: the owner rejected"
    echo off > "$R/.claude/.pull-mode"
    stop "the same with pull mode off" 0 "stop honoured: the owner rejected"
    rm -f "${R:?}/.claude/.pull-mode"
    git -C "$R" worktree remove --force "$tmp/wt/agent-y"; rm -rf "${R:?}/.git/maxine-agents/agents"

    # an 18 MB transcript ending owner, interrupt: the tail read still sees both
    pad=$(head -c 1000000 /dev/zero | tr '\0' a)
    { printf '%s\n' "$owner"; i=0
      while [ "$i" -lt 18 ]; do printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$pad"; i=$((i + 1)); done
      printf '%s\n%s\n' "$owner" "$int"; } > "$t"
    stop "an 18 MB transcript ending owner, interrupt is honoured" 0 "$HON"
    : > "$t"
fi

# an empty or missing list subtracts nothing (the filter itself; the hook also falls back without one)
R0=$R; R="$tmp/repo6"
make_fixture_repo "$R" '{"enabled": true, "pullMode": {"default": "on"}, "swarm": {"watchdogEnforce": "block"}}'
git -C "$R" commit -q -m config; mkdir -p "$R/.git/maxine-agents/untracked-baseline"; printf '.claude/.*\n' >> "$R/.git/info/exclude"
: > "$R/.git/maxine-agents/untracked-baseline/s1"; echo x > "$R/new"; : > "$t"
stop "an empty baseline counts all work" 2 "?? new"
rm -f "${R:?}/.git/maxine-agents/untracked-baseline/s1" "${R:?}/new"
# git prints an untracked nested repository as one directory line, so the baseline must not list it
make_fixture_repo "$R/nest" '{}'; git -C "$R/nest" commit -q -m config; start startup; echo x > "$R/nest/later"
stop "a file created in a nested repository present at session start counts" 2 "?? nest/"
rm -rf "${R:?}/nest" "${R:?}/.git/maxine-agents/untracked-baseline/s1"
# 5000 untracked files: the filter costs CPU seconds in the low single digits, not quadratic time
pre=$(head -c 150 /dev/zero | tr '\0' p); mkdir "$R/many"
many() { awk -v d="$R/many/$pre" -v a="$1" -v b="$2" 'BEGIN { for (i = a; i < b; i++) { f = d i; printf "" > f; close(f) } }'; }
many 0 5000; start startup
[ "$(wc -l < "$R/.git/maxine-agents/untracked-baseline/s1")" -eq 5000 ] || { fail=$((fail + 1)); echo "FAIL - 5000 untracked files are not all listed" >&2; }
echo x > "$R/many/new"
stop_cpu() { # the stop in a child whose CPU time is capped, so a quadratic filter is killed
    out=$(printf '{"session_id":"s1","transcript_path":"%s"}' "$t" | (cd "$R" && ulimit -t "$1" && "$hooks/check-still-actionable.sh") 2>&1); rc=$?
}
stop_cpu 2
case "$rc/$out" in
    (2/*"?? many/new"*) case "$out" in (*"?? many/ppp"*) rc=1 ;; esac ;;
    (*) rc=1 ;;
esac
[ "$rc" -eq 2 ] && echo "ok - 5000 baselined files: only the new one counts, under 2 s of CPU per process" || { fail=$((fail + 1)); echo "FAIL - 5000 baselined files (under 2 s of CPU per process): $(printf '%s' "$out" | head -c 300)" >&2; }
# one file over the bound writes no list; the bound itself does
rm -f "${R:?}/.git/maxine-agents/untracked-baseline/s1"; many 5000 19999; start startup
[ "$(wc -l < "$R/.git/maxine-agents/untracked-baseline/s1")" -eq 20000 ] && echo "ok - 20000 untracked files are listed" || { fail=$((fail + 1)); echo "FAIL - 20000 untracked files are listed" >&2; }
rm -f "${R:?}/.git/maxine-agents/untracked-baseline/s1"; echo x > "$R/one-more"; start startup
[ ! -e "$R/.git/maxine-agents/untracked-baseline/s1" ] && echo "ok - 20001 untracked files write no baseline" || { fail=$((fail + 1)); echo "FAIL - 20001 untracked files write no baseline" >&2; }
stop "without a baseline every entry counts as before" 2 "?? many/"
R=$R0

# the SessionStart hook outside a git repo writes nothing and never builds a path from an empty answer
ng="$tmp/nogit"; mkdir -p "$ng/.claude" "$tmp/stub"
printf '{"enabled": true}\n' > "$ng/.claude/maxine-agents.json"
printf '#!/bin/bash\necho "$@" >> "%s/mkdir.log"\nexit 1\n' "$tmp/stub" > "$tmp/stub/mkdir"; chmod +x "$tmp/stub/mkdir"
printf '{"session_id":"s9","source":"startup"}' | (cd "$ng" && GIT_CEILING_DIRECTORIES="$tmp" PATH="$tmp/stub:$PATH" "$hooks/untracked-baseline.sh" --hook) >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$tmp/stub/mkdir.log" ] && [ -z "$(find "$ng" -name devloop 2>/dev/null)" ]; then
    echo "ok - SessionStart hook in a non-git directory writes nothing"
else
    fail=$((fail + 1)); echo "FAIL - non-git SessionStart hook (rc $rc, mkdir: $(cat "$tmp/stub/mkdir.log" 2>/dev/null))" >&2
fi

[ "$fail" -eq 0 ] && { echo "check-still-actionable-stops: ok"; exit 0; }
echo "check-still-actionable-stops: $fail check(s) FAILED" >&2
exit 1
