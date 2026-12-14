#!/bin/bash
# tests/check-model-telemetry.sh -- selftest for the `spend` verb of plugins/maxine-agents/scripts/model-telemetry.sh:
# the outcome is one of implement|review|rework|plumbing; anything else exits 2 and writes nothing.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
telemetry="$repo_root/plugins/maxine-agents/scripts/model-telemetry.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-model-telemetry-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

log="$tmp/spend.jsonl"
spend() { MODEL_SPEND_LOG="$log" "$telemetry" spend "$@"; }

spend LOOPX sonnet 1 1 1 reviewed >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && report "outcome 'reviewed' exits 2" 0 || report "outcome 'reviewed' exits 2 (rc=$rc)" 1
[ ! -e "$log" ] && report "outcome 'reviewed' writes nothing" 0 || report "outcome 'reviewed' writes nothing" 1

spend LOOPX sonnet 1 1 1 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && report "a missing outcome exits 2" 0 || report "a missing outcome exits 2 (rc=$rc)" 1

for o in implement review rework plumbing; do
    spend LOOPX sonnet 1 1 1 "$o" >/dev/null 2>&1; rc=$?
    [ "$rc" -eq 0 ] && report "outcome '$o' is accepted" 0 || report "outcome '$o' is accepted (rc=$rc)" 1
done
n=$(grep -c '"card":"LOOPX"' "$log" 2>/dev/null)
[ "$n" = "4" ] && report "the four valid outcomes wrote four rows" 0 || report "the four valid outcomes wrote four rows (got ${n:-0})" 1

if [ "$fail" -eq 0 ]; then
    echo "check-model-telemetry: ok (all checks passed)"
    exit 0
fi
echo "check-model-telemetry: $fail check(s) failed" >&2
exit 1
