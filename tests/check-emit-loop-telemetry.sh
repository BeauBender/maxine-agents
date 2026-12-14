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

if [ "$fail" -eq 0 ]; then
    echo "check-emit-loop-telemetry: ok"
    exit 0
fi
echo "check-emit-loop-telemetry: $fail check(s) FAILED" >&2
exit 1
