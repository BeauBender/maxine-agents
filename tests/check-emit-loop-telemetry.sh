#!/bin/bash
# tests/check-emit-loop-telemetry.sh -- selftest for
# plugins/maxine-agents/hooks/emit-loop-telemetry.sh (LOOP6, PreToolUse:
# AskUserQuestion|ExitPlanMode).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/emit-loop-telemetry.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-emit-telemetry-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$hook" ] || report "emit-loop-telemetry.sh is executable" 1

# 1. On-switch: no maxine-agents.json -> exit 0, zero output.
work="$tmp/work"
make_fixture_repo "$work"
out=$(printf '{"tool_name":"AskUserQuestion"}' | (cd "$work" && "$hook") 2>&1)
rc=$?
report "on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 2. maxine-agents.json present, but scripts/loop-telemetry.sh (LOOP5) hasn't
#    shipped yet -> documented graceful no-op, never a crash, never
#    non-zero, and NEVER prints to stdout (a PreToolUse hook that emits a
#    decision could block the tool).
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
out=$(printf '{"tool_name":"AskUserQuestion"}' | (cd "$work2" && "$hook") 2>&1)
rc=$?
report "missing loop-telemetry.sh helper: exits 0 (never crashes)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "missing loop-telemetry.sh helper: never prints to stdout" "$([ -z "$out" ] && echo 0 || echo 1)"

# 3. ExitPlanMode is handled the same way.
out=$(printf '{"tool_name":"ExitPlanMode"}' | (cd "$work2" && "$hook") 2>&1)
report "ExitPlanMode: exits 0 with the helper absent" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 4. The REAL helper wiring end-to-end (LOOP5 shipped, so assert against
#    it directly via LOOP_TELEMETRY_LOG): AskUserQuestion emits a
#    wait_on_user kind=question record — and (AI-team V2 regression) the
#    record does NOT carry the repo root as its "reason". An earlier
#    version passed $main_root as emit_wait_on_user's 2nd (reason) arg, so
#    every row read "reason":"/abs/path/..."; the old stub-based check
#    only asserted arg-1 and could not see it.
work4="$tmp/work4"
make_fixture_repo "$work4" '{"enabled": true}'
tlog="$tmp/telemetry.jsonl"
out=$(printf '{"tool_name":"AskUserQuestion"}' | (cd "$work4" && LOOP_TELEMETRY_LOG="$tlog" "$hook") 2>&1)
rc=$?
report "real helper: hook exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "real helper: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"
grep -q '"event":"wait_on_user"' "$tlog" 2>/dev/null \
    && grep -q '"kind":"question"' "$tlog" 2>/dev/null \
    && report "real helper: wait_on_user kind=question emitted" 0 \
    || report "real helper: expected a wait_on_user question record (got: $(cat "$tlog" 2>/dev/null))" 1
if grep -q "\"reason\":\"$work4\"" "$tlog" 2>/dev/null; then
    report "V2 regression: reason must NOT be the repo root path" 1
else
    report "V2 regression: reason is not the repo root path" 0
fi

out=$(printf '{"tool_name":"ExitPlanMode"}' | (cd "$work4" && LOOP_TELEMETRY_LOG="$tlog" "$hook") 2>&1)
grep -q '"kind":"approval"' "$tlog" 2>/dev/null \
    && report "real helper: ExitPlanMode emits kind=approval" 0 \
    || report "real helper: expected a kind=approval record" 1

# 5. The start of a wait carries the tool call's id, which its end row carries too; an id of another shape is left out.
is() { [ "$2" = "$3" ]; report "$1 (want [$3], got [$2])" $?; }
wlog="$tmp/wait.jsonl"
printf '{"tool_name":"AskUserQuestion","tool_use_id":"toolu_01a","tool_input":{"questions":["planted-question"]}}' | (cd "$work4" && LOOP_TELEMETRY_LOG="$wlog" "$hook")
is "wait: the start row" "$(sed 's/"ts":"[^"]*",//' "$wlog")" '{"event":"wait_on_user","kind":"question","reason":"","id":"toolu_01a"}'
printf '{"tool_name":"ExitPlanMode","tool_use_id":"/planted/path"}' | (cd "$work4" && LOOP_TELEMETRY_LOG="$wlog" "$hook")
printf '{"tool_name":"ExitPlanMode","tool_use_id":"planted-host"}' | (cd "$work4" && LOOP_TELEMETRY_LOG="$wlog" "$hook")
is "wait: an id that is not one is not stored" "$(grep -c planted "$wlog")" 0

# 6. The end of a subagent: the rows of its own transcript, through the reader that the Stop hook uses.
alog="$tmp/agent.jsonl"; at="$tmp/agent-transcript.jsonl"
now=$(date -u +%FT%TZ)
printf '{"isSidechain":true,"type":"assistant","uuid":"0a1b2c3d-0000-4000-8000-000000000001","timestamp":"%s","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$now" > "$at"
stop() { printf '{"hook_event_name":"SubagentStop","agent_id":"a1","agent_transcript_path":"%s","last_assistant_message":"m"}' "$1" | (cd "$2" && LOOP_TELEMETRY_LOG="${3-$alog}" "$hook" 2>&1); }
out=$(stop "$at" "$work4"); is "subagent: exit 0 and no output" "$?/$out" "0/"
stop "$at" "$work4" >/dev/null
is "subagent: a quota answer in its transcript is one row, once" "$(cat "$alog" 2>/dev/null)" "{\"ts\":\"$now\",\"event\":\"api_throttle\",\"id\":\"0a1b2c3d-0000-4000-8000-000000000001\"}"
out=$(stop "$tmp/none.jsonl" "$work4"); is "subagent: no transcript, exit 0 and no output" "$?/$out" "0/"
out=$(stop "$at" "$work4" "$at/x.jsonl"); is "subagent: a write that fails, exit 0 and no output" "$?/$out" "0/"
work6="$tmp/work6"
make_fixture_repo "$work6" '{"enabled": true, "probes": {"apiThrottle": false}}'
stop "$at" "$work6" "$tmp/off.jsonl" >/dev/null
is "subagent: probes.apiThrottle false reads no transcript" "$(cat "$tmp/off.jsonl" 2>/dev/null)" ""
out=$(stop "$at" "$work" ""); is "subagent: a repository without the config, exit 0 and no output" "$?/$out" "0/"
is "subagent: and no file" "$(ls -d "$work/.claude" 2>/dev/null)" ""
awk '/^    "[A-Za-z]+": \[/ { ev = $1 } ev ~ /SubagentStop/ && /emit-loop-telemetry\.sh/ { f = 1 } END { exit !f }' "$plugin_root/hooks/hooks.json"
report "subagent: the hook is registered for SubagentStop" $?

if [ "$fail" -eq 0 ]; then
    echo "check-emit-loop-telemetry: ok"
    exit 0
fi
echo "check-emit-loop-telemetry: $fail check(s) FAILED" >&2
exit 1
