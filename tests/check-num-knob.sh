#!/bin/bash
# tests/check-num-knob.sh -- selftest for plugins/maxine-agents/lib/num-knob.sh (LOOP252):
# devloop_num_knob <value> <default> <ceiling>. bash-3.2-safe; no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
. "$repo_root/plugins/maxine-agents/lib/num-knob.sh"

fail=0
chk() { # chk <label> <expected> <value> <default> <ceiling>
    got=$(devloop_num_knob "$3" "$4" "$5")
    if [ "$got" = "$2" ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1 (expected [$2], got [$got])" >&2; fi
}
chk "plain value passes" 30 30 15 1440
chk "empty -> default" 15 "" 15 1440
chk "non-digit -> default" 15 abc 15 1440
chk "negative -> default" 15 -5 15 1440
chk "decimal point -> default" 15 1.5 15 1440
chk "leading zero stripped" 8 08 15 1440
chk "several leading zeros" 12 0012 15 1440
chk "all zeros -> 0" 0 000 15 1440
chk "at the ceiling" 1440 1440 15 1440
chk "above the ceiling clamps" 1440 1441 15 1440
chk "99999 clamps" 1440 99999 15 1440
chk "9 digits clamps" 1440 999999999 15 1440
chk "10 digits -> ceiling" 1440 1234567890 15 1440
chk "long zero-padded small value survives" 5 00000000000005 15 1440
chk "no ceiling: 10 digits -> default" 15 1234567890 15 ""
chk "no ceiling: large 9-digit passes" 999999999 999999999 15 ""

if [ "$fail" -eq 0 ]; then echo "check-num-knob: all ok"; exit 0; fi
echo "check-num-knob: $fail failure(s)" >&2; exit 1
