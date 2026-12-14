#!/bin/bash
# tests/check-loop-telemetry.sh -- selftest for plugins/maxine-agents/scripts/
# loop-telemetry.sh (LOOP5, ported from the upstream repository's
# scripts/check-loop-telemetry.sh).
#
# Pure bash; no network, no writes outside a scratch dir (the emit helper
# honors LOOP_TELEMETRY_LOG so the real .claude log is never touched).
#
# NOT ported: the upstream original's second half asserted
# scripts/inner-loop/analyze.mjs's bucketTelemetry/percentile/scanApiMarkers
# functions against this same fixture log. analyze.mjs (the node-based
# health/inner-loop analyzer) is not part of this card's scope -- LOOP5 ports
# the EMIT side of loop telemetry only; the analyzer is a separate LOOP card.
# This file covers everything the emit helper itself is responsible for:
# JSONL validity, retention/rotation, the best-effort/never-blocking
# contract, and JSON-escaping robustness.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
helper="$repo_root/plugins/maxine-agents/scripts/loop-telemetry.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

scratch=$(mktemp -d -t check-loop-telemetry-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

validate_json() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys
[json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$1" 2>/dev/null
    elif command -v node >/dev/null 2>&1; then
        node -e 'const fs=require("fs");fs.readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).forEach(l=>JSON.parse(l));' "$1" 2>/dev/null
    else
        return 0
    fi
}

# -- emit helper: appends valid JSONL, honors the log override -------------
log="$scratch/loop.jsonl"
LOOP_TELEMETRY_LOG="$log" "$helper" test-run "unit:vmkit" 40 ok aaa1111
LOOP_TELEMETRY_LOG="$log" "$helper" test-run "unit:vmkit" 60 ok bbb2222
LOOP_TELEMETRY_LOG="$log" "$helper" test-run "ui"        300 failed ccc3333
LOOP_TELEMETRY_LOG="$log" "$helper" screen-locked-block "ui"
LOOP_TELEMETRY_LOG="$log" "$helper" wait-on-user question "scope unclear"
LOOP_TELEMETRY_LOG="$log" "$helper" wait-on-user approval ""
LOOP_TELEMETRY_LOG="$log" "$helper" permission-prompt 'git push --force-with-lease'
LOOP_TELEMETRY_LOG="$log" "$helper" bg-resume agent-xyz 90

if [ -f "$log" ] && [ "$(wc -l < "$log")" -eq 8 ]; then
    report "emit honors LOOP_TELEMETRY_LOG (8 lines)" 0
else
    report "expected 8 lines in override log" 1
fi
validate_json "$log" && report "telemetry log is valid one-object-per-line JSON" 0 || report "telemetry log invalid JSON" 1
grep -q '"event":"test_run"' "$log" && report "test_run event present" 0 || report "test_run missing" 1
grep -q '"event":"bg_resume".*"waited_s":90' "$log" && report "bg_resume carries a NUMERIC waited_s" 0 || report "bg_resume waited_s not numeric" 1

# A reason with a shell-special char stays valid JSON (escaping).
LOOP_TELEMETRY_LOG="$log" "$helper" wait-on-user question 'he said "stop" and \ paused'
validate_json "$log" && report "quotes/backslash in field stay valid JSON" 0 || report "escaping broke JSON" 1

# -- best-effort: an unwritable log is a silent no-op, exit 0 --------------
if LOOP_TELEMETRY_LOG="/proc/nonexistent-dir/cannot.jsonl" "$helper" test-run x 1 ok z >/dev/null 2>&1; then
    report "unwritable log -> no-op, exit 0 (best-effort)" 0
else
    report "emit to an unwritable log must NOT fail (best-effort guarantee)" 1
fi

# -- retention: an old-ts line is rotated out on the next emit -------------
rot="$scratch/rot.jsonl"
printf '{"ts":"2000-01-01T00:00:00Z","event":"test_run","suite":"ancient","duration_s":1,"outcome":"ok"}\n' > "$rot"
LOOP_TELEMETRY_LOG="$rot" "$helper" test-run "fresh" 5 ok now0000
if grep -q '"suite":"ancient"' "$rot"; then report "retention should drop the 2000-dated line" 1; else report "retention drops out-of-window lines" 0; fi
grep -q '"suite":"fresh"' "$rot" && report "retention keeps the in-window line" 0 || report "retention dropped the fresh line" 1

# --- AI-team V2: the tier-c coverage guard on the DEFAULT path. In a repo
# whose .gitignore does NOT cover .claude/.*.jsonl, a default-path emit is
# a silent no-op and the tree stays byte-clean (the LOOP25 class); adding
# the pattern turns emits on. LOOP_TELEMETRY_LOG (used by every case
# above) bypasses the guard by contract.
guard_repo="$scratch/guard-repo"
git init -q "$guard_repo"
git -C "$guard_repo" config user.email t@example.com
git -C "$guard_repo" config user.name "LT Guard Test"
: > "$guard_repo/.keep"
git -C "$guard_repo" add .keep
git -C "$guard_repo" commit -q -m init
before=$(git -C "$guard_repo" status --porcelain)
(cd "$guard_repo" && "$helper" emit guard_probe k=v); rc=$?
[ "$rc" -eq 0 ] && report "guard: unignored default-path emit still exits 0" 0 \
    || report "guard: unignored default-path emit rc (rc=$rc)" 1
[ ! -e "$guard_repo/.claude/.loop-telemetry.jsonl" ] \
    && report "guard: unignored default path -> NOTHING written" 0 \
    || report "guard: unignored default path must not be written" 1
after=$(git -C "$guard_repo" status --porcelain)
[ "$before" = "$after" ] && report "guard: tree byte-identical" 0 \
    || report "guard: tree changed ([$after] vs [$before])" 1
printf '.claude/.*.jsonl\n' >> "$guard_repo/.gitignore"
(cd "$guard_repo" && "$helper" emit guard_probe k=v)
grep -q '"event":"guard_probe"' "$guard_repo/.claude/.loop-telemetry.jsonl" 2>/dev/null \
    && report "guard: gitignored default path -> emit lands" 0 \
    || report "guard: gitignored default path should land the emit" 1

if [ "$fail" -eq 0 ]; then
    echo "check-loop-telemetry: ok"
else
    echo "check-loop-telemetry: $fail check(s) FAILED" >&2
    exit 1
fi
