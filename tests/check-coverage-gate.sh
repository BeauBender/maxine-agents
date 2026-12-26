#!/bin/bash
# tests/check-coverage-gate.sh -- selftest for the generic coverage gate (LOOP127):
# plugins/maxine-agents/hooks/stamp-coverage.sh (the writer) and the coverage leg of
# plugins/maxine-agents/hooks/check-pre-pr.sh (the reader), plus loop-telemetry.sh's
# `coverage` event.
#
#   stamp: on-switch silence; command absent (the default) never stamps; a green
#     run of exactly gate.coverage.command with a percentage on its last stdout
#     line writes the sha/branch/HEAD markers with that total and emits one
#     `coverage` telemetry event; a trailing % is accepted; a NON-NUMERIC last
#     line is not a pass (no marker, a PostToolUse additionalContext note on
#     stdout, empty stderr); a non-zero exit, a non-matching command (`echo
#     scripts/coverage.sh`), a piped run and a run with no stdout in the payload
#     never stamp; a total under the floor is stamped and noted.
#   check-pre-pr: command absent -> the leg is skipped (floor null + reason too);
#     floor met -> ALLOWED; floor missed -> BLOCKED (exit 2, names the floor);
#     no stamp -> BLOCKED; a stale stamp (code commit after it) -> BLOCKED; a
#     doc-only commit after the stamp -> ALLOWED (grace); gate.coverage.scope:
#     a commit outside the scope keeps the stamp, one inside invalidates it; a
#     hand-written marker with no numeric total -> BLOCKED (fail closed).
#
# The hooks never reach gh: a stub `gh` that refuses every call sits first on
# PATH, and gate.prRequires is pinned to [tests-green] (the review-clean leg has
# its own selftest). bash-3.2-safe: no associative arrays, no mapfile, no
# process substitution, no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
stamp="$plugin_root/hooks/stamp-coverage.sh"
stamp_tg="$plugin_root/hooks/stamp-tests-green.sh"
prepr="$plugin_root/hooks/check-pre-pr.sh"
lt="$plugin_root/scripts/loop-telemetry.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
export MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]'

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-coverage-gate-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

# a gh that refuses: no hook under test may reach the real gh, mutating or not
mkdir -p "${tmp:?}/bin"
printf '#!/bin/bash\necho "gh $*" >> "%s/gh-called"\necho "check-coverage-gate: gh must not be called (gh $*)" >&2\nexit 97\n' "${tmp:?}" > "${tmp:?}/bin/gh"
chmod +x "${tmp:?}/bin/gh"
PATH="${tmp:?}/bin:$PATH"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$(printf '%s' "$3" | head -c 300)])" 1 ;;
    esac
}

[ -x "$stamp" ] || report "stamp-coverage.sh is executable" 1
[ -x "$prepr" ] || report "check-pre-pr.sh is executable" 1

# cov_payload <command> <exit_code> <cwd> <stdout-with-literal-\n> -- a PostToolUse Bash payload
cov_payload() { printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":%s,"stdout":"%s"},"cwd":"%s"}' "$1" "$2" "$4" "$3"; }
tg_payload() { printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":%s},"cwd":"%s"}' "$1" "$2" "$3"; }
prepr_payload() { printf '{"tool_input":{"command":"gh pr create --title x --body y"},"cwd":"%s"}' "$1"; }
run_stamp() { # <dir> <command> <exit> <stdout> [tlog]
    cov_payload "$2" "$3" "$1" "$4" | (cd "$1" && LOOP_TELEMETRY_LOG="${5:-$tmp/unused.jsonl}" "$stamp")
}
green_tests() { tg_payload "tests/run-all.sh" 0 "$1" | (cd "$1" && "$stamp_tg") >/dev/null 2>&1; }
run_prepr() { prepr_payload "$1" | (cd "$1" && "$prepr") 2>&1; }
cfg_on='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 70}}}'

# ===========================================================================
# 1. On-switch: no maxine-agents.json -> exit 0, zero output.
# ===========================================================================
w1="$tmp/w1"; make_fixture_repo "$w1"
out=$(run_stamp "$w1" "scripts/coverage.sh" 0 '73.4\n' 2>&1); rc=$?
report "stamp on-switch: no maxine-agents.json -> exit 0, zero output (rc $rc, out [$out])" "$([ "$rc" -eq 0 ] && [ -z "$out" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. Command absent (the default): never stamps; the pre-PR leg is skipped.
# ===========================================================================
w2="$tmp/w2"; make_fixture_repo "$w2" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
out=$(run_stamp "$w2" "scripts/coverage.sh" 0 '73.4\n' 2>&1); rc=$?
report "stamp: gate.coverage.command empty (default) -> no marker, exit 0" "$([ "$rc" -eq 0 ] && [ ! -f "$w2/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
green_tests "$w2"
out=$(run_prepr "$w2"); rc=$?
report "check-pre-pr: command absent -> coverage leg skipped, ALLOWED (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
w2b="$tmp/w2b"; make_fixture_repo "$w2b" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"floor": null, "reason": "no tool"}}}'
green_tests "$w2b"
out=$(run_prepr "$w2b"); rc=$?
report "check-pre-pr: floor null + reason (a recorded none) -> ALLOWED (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 3. Floor met: a green run with 73.4% on the last line stamps and the PR is allowed.
# ===========================================================================
w3="$tmp/w3"; make_fixture_repo "$w3" "$cfg_on"
git -C "$w3" commit -q -m config
sha3=$(git -C "$w3" rev-parse HEAD)
tlog3="$tmp/w3-telemetry.jsonl"
out=$(run_stamp "$w3" "scripts/coverage.sh" 0 'running tests...\nok 12 tests\n73.4%\n' "$tlog3" 2>"$tmp/w3.err"); rc=$?
m3="$w3/.claude/.pr-checks/HEAD-coverage.json"
report "stamp: green run with a trailing-% total -> HEAD-coverage.json written (rc $rc)" "$([ "$rc" -eq 0 ] && [ -f "$m3" ] && echo 0 || echo 1)"
grep -q "\"sha\":\"$sha3\"" "$m3" 2>/dev/null; report "stamp: marker records HEAD's sha" "$?"
grep -q '"total":73.4,' "$m3" 2>/dev/null; report "stamp: marker records the total 73.4 (the % stripped)" "$?"
grep -q '"floor":70,' "$m3" 2>/dev/null; report "stamp: marker records the floor it was judged against" "$?"
grep -q '"command":"scripts/coverage.sh"' "$m3" 2>/dev/null; report "stamp: marker records the command" "$?"
report "stamp: sha-<sha>-coverage.json written too" "$([ -f "$w3/.claude/.pr-checks/sha-${sha3}-coverage.json" ] && echo 0 || echo 1)"
branch3=$(git -C "$w3" rev-parse --abbrev-ref HEAD)
# shellcheck disable=SC2010 # the marker directory holds only names the stamp writes
case "$branch3" in main) report "stamp: no branch marker on the protected default branch" "$([ -z "$(ls "$w3/.claude/.pr-checks/" | grep '^branch-')" ] && echo 0 || echo 1)" ;; *) report "stamp: branch marker written for $branch3" "$([ -n "$(ls "$w3/.claude/.pr-checks/" | grep '^branch-.*-coverage.json')" ] && echo 0 || echo 1)" ;; esac
check_contains "stamp: the success receipt is on stderr" "[stamp] coverage 73.4% (floor 70) for $sha3" "$(cat "$tmp/w3.err")"
# 73.4 is more than ratchetStep (1) above the floor 70: the ratchet note names the new floor
check_contains "stamp: a total past the floor by more than ratchetStep names the new floor (the ratchet)" "raise gate.coverage.floor to 73.4" "$out"
grep -q '"event":"coverage"' "$tlog3" 2>/dev/null && grep -q '"total":"73.4"' "$tlog3" && grep -Eq '"floor":"?70"?[,}]' "$tlog3" && grep -q '"delta":"3.4"' "$tlog3" \
    && report "telemetry: one coverage event with total, floor and delta" 0 \
    || report "telemetry: expected a coverage event (got: $(cat "$tlog3" 2>/dev/null))" 1
green_tests "$w3"
out=$(run_prepr "$w3"); rc=$?
report "check-pre-pr: floor met (73.4 >= 70) -> ALLOWED (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
# a bare integer and a plain decimal are accepted too
out=$(run_stamp "$w3" "scripts/coverage.sh" 0 '88\n' 2>/dev/null)
grep -q '"total":88,' "$m3"; report "stamp: a bare integer total is accepted" "$?"
out=$(run_stamp "$w3" "scripts/coverage.sh" 0 '  90.0  \n\n' 2>/dev/null)
grep -q '"total":90.0,' "$m3"; report "stamp: surrounding whitespace and trailing blank lines are tolerated" "$?"
# the accepted command shapes: args, ./ prefix, a leading cd chain
out=$(run_stamp "$w3" "./scripts/coverage.sh --fast" 0 '91\n' 2>/dev/null)
grep -q '"total":91,' "$m3"; report "stamp: ./<command> <args> matches" "$?"
# (the hook process runs in the session's project dir, where the config lives -- as
# stamp-tests-green.sh, config is read from there; the payload cwd is elsewhere, so only the
# cd chain can name the tree that was measured)
out=$(cov_payload "cd $w3 \&\& scripts/coverage.sh" 0 "$tmp" '92\n' | sed 's/\\&\\&/\&\&/' | (cd "$w3" && "$stamp") 2>/dev/null)
grep -q '"total":92,' "$m3"; report "stamp: a leading cd chain stamps the tree it names" "$?"

# ===========================================================================
# 4. Floor missed: stamped (the total is a fact) + noted; the PR is BLOCKED.
# ===========================================================================
w4="$tmp/w4"; make_fixture_repo "$w4" "$cfg_on"
git -C "$w4" commit -q -m config
out=$(run_stamp "$w4" "scripts/coverage.sh" 0 '61.0\n' 2>"$tmp/w4.err"); rc=$?
grep -q '"total":61.0,' "$w4/.claude/.pr-checks/HEAD-coverage.json" 2>/dev/null; report "stamp: a run under the floor is still stamped with its total" "$?"
check_contains "stamp: a run under the floor is noted as additionalContext JSON on stdout" '"hookEventName":"PostToolUse"' "$out"
check_contains "stamp: the note names the floor" "61.0% is below gate.coverage.floor (70)" "$out"
report "stamp: the note is not on stderr (only the receipt is)" "$([ "$(grep -c 'below' "$tmp/w4.err")" -eq 0 ] && echo 0 || echo 1)"
green_tests "$w4"
out=$(run_prepr "$w4"); rc=$?
report "check-pre-pr: floor missed (61.0 < 70) -> BLOCKED (exit 2; rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: the block names the total and the floor" "coverage 61.0% is below gate.coverage.floor (70%)" "$out"
# exactly at the floor passes
out=$(run_stamp "$w4" "scripts/coverage.sh" 0 '70\n' 2>/dev/null)
out=$(run_prepr "$w4"); rc=$?
report "check-pre-pr: a total exactly at the floor -> ALLOWED (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 5. Non-numeric last line: not a pass. No marker, a note, empty stderr.
# ===========================================================================
w5="$tmp/w5"; make_fixture_repo "$w5" "$cfg_on"
git -C "$w5" commit -q -m config
out=$(run_stamp "$w5" "scripts/coverage.sh" 0 'TOTAL lines: 73.4% of 1200\n' 2>"$tmp/w5.err"); rc=$?
report "stamp: a non-numeric last line -> exit 0, NO marker" "$([ "$rc" -eq 0 ] && [ ! -f "$w5/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
check_contains "stamp: ...with a PostToolUse note naming the contract" "is not a single percentage" "$out"
check_contains "stamp: ...as additionalContext JSON" '"additionalContext"' "$out"
report "stamp: ...and an empty stderr (exit-0 stderr is never seen)" "$([ ! -s "$tmp/w5.err" ] && echo 0 || echo 1)"
out=$(run_stamp "$w5" "scripts/coverage.sh" 0 '73.4\nall done\n' 2>/dev/null)
report "stamp: a percentage NOT on the last line is not a pass either" "$([ ! -f "$w5/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
out=$(run_stamp "$w5" "scripts/coverage.sh" 0 '73.4.1\n' 2>/dev/null)
report "stamp: 73.4.1 is not a number" "$([ ! -f "$w5/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
out=$(run_stamp "$w5" "scripts/coverage.sh" 0 '' 2>/dev/null)
check_contains "stamp: a payload with no stdout cannot be stamped and says so" "carries no stdout" "$out"
report "stamp: ...and writes nothing" "$([ ! -f "$w5/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
green_tests "$w5"
out=$(run_prepr "$w5"); rc=$?
report "check-pre-pr: no coverage stamp at all -> BLOCKED (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: the block names the missing stamp and the command" "no coverage stamp" "$out"
check_contains "check-pre-pr: ...and the command to run" "scripts/coverage.sh" "$out"

# ===========================================================================
# 6. Never stamped: a red run, a non-matching command, a piped run, a backgrounded run.
# ===========================================================================
w6="$tmp/w6"; make_fixture_repo "$w6" "$cfg_on"
out=$(run_stamp "$w6" "scripts/coverage.sh" 1 '73.4\n' 2>/dev/null)
report "stamp: exit 1 -> no marker" "$([ ! -f "$w6/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
check_contains "stamp: exit 1 -> a note saying why" "exited 1" "$out"
out=$(run_stamp "$w6" "echo scripts/coverage.sh" 0 '73.4\n' 2>/dev/null)
report "stamp: 'echo scripts/coverage.sh' is not a run -> no marker" "$([ ! -f "$w6/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
out=$(run_stamp "$w6" "scripts/coverage.sh | tail -1" 0 '73.4\n' 2>/dev/null)
report "stamp: a piped run (exit code swallowed) -> no marker" "$([ ! -f "$w6/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
out=$(run_stamp "$w6" "scripts/coverage.sh; echo rc=0" 0 '73.4\n' 2>/dev/null)
report "stamp: a run that is not the last command -> no marker" "$([ ! -f "$w6/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
out=$(run_stamp "$w6" "scripts/other.sh" 0 '73.4\n' 2>/dev/null)
report "stamp: another command -> no marker" "$([ ! -f "$w6/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
for more in '"backgroundTaskId":"b1x2"' '"interrupted":true'; do
    cov_payload "scripts/coverage.sh" 0 "$w6" '73.4\n' | sed "s/\"tool_response\":{/&$more,/" | (cd "$w6" && LOOP_TELEMETRY_LOG="$tmp/unused.jsonl" "$stamp") >/dev/null 2>&1
    report "stamp: a run that has not finished ($more) -> no marker" "$([ ! -f "$w6/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
    rm -rf "${w6:?}/.claude/.pr-checks"
done

# ===========================================================================
# 7. Stale stamp + the graces: doc-only commits and gate.coverage.scope.
# ===========================================================================
w7="$tmp/w7"; make_fixture_repo "$w7" "$cfg_on"
git -C "$w7" commit -q -m config
out=$(run_stamp "$w7" "scripts/coverage.sh" 0 '80\n' 2>/dev/null)
green_tests "$w7"
mkdir -p "$w7/docs"; echo hello > "$w7/docs/note.md"; git -C "$w7" add docs/note.md; git -C "$w7" commit -q -m "docs: note"
green_tests "$w7"   # tests-green re-stamped so only the coverage leg decides
out=$(run_prepr "$w7"); rc=$?
report "check-pre-pr: doc-only commit after the coverage stamp -> ALLOWED (grace; rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: the grace is told as additionalContext" "coverage stamp still valid" "$out"
printf 'int x;\n' > "$w7/app.c"; git -C "$w7" add app.c; git -C "$w7" commit -q -m "feat: code"
green_tests "$w7"
out=$(run_prepr "$w7"); rc=$?
report "check-pre-pr: code commit after the coverage stamp -> BLOCKED (stale; rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: the block says the coverage stamp is stale" "coverage stamp is stale" "$out"
out=$(run_stamp "$w7" "scripts/coverage.sh" 0 '81\n' 2>/dev/null)
out=$(run_prepr "$w7"); rc=$?
report "check-pre-pr: a fresh coverage run clears the stale block (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
# scope: only src/* counts; a tools/ change keeps the stamp, a src/ change does not
w8="$tmp/w8"; make_fixture_repo "$w8" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 70, "scope": ["src/*"]}}}'
git -C "$w8" commit -q -m config
mkdir -p "$w8/src" "$w8/tools"; printf 'int a;\n' > "$w8/src/a.c"; git -C "$w8" add src; git -C "$w8" commit -q -m "src"
out=$(run_stamp "$w8" "scripts/coverage.sh" 0 '75\n' 2>/dev/null)
printf 'x = 1\n' > "$w8/tools/x.py"; git -C "$w8" add tools; git -C "$w8" commit -q -m "tools"
green_tests "$w8"
out=$(run_prepr "$w8"); rc=$?
report "check-pre-pr: a commit outside gate.coverage.scope keeps the stamp -> ALLOWED (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: the scope grace is told" "no intervening commit touches a gate.coverage.scope path" "$out"
printf 'int b;\n' > "$w8/src/b.c"; git -C "$w8" add src; git -C "$w8" commit -q -m "src again"
green_tests "$w8"
out=$(run_prepr "$w8"); rc=$?
report "check-pre-pr: a commit inside gate.coverage.scope invalidates the stamp -> BLOCKED (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# ===========================================================================
# 8. Fail closed: a marker with no numeric total blocks; the sha marker is looked up first.
# ===========================================================================
w9="$tmp/w9"; make_fixture_repo "$w9" "$cfg_on"
git -C "$w9" commit -q -m config
sha9=$(git -C "$w9" rev-parse HEAD)
green_tests "$w9"
mkdir -p "$w9/.claude/.pr-checks"
printf '{"sha":"%s","total":"n/a","floor":70,"command":"scripts/coverage.sh","timestamp":"t"}\n' "$sha9" > "$w9/.claude/.pr-checks/HEAD-coverage.json"
out=$(run_prepr "$w9"); rc=$?
report "check-pre-pr: a marker with a non-numeric total -> BLOCKED (fail closed; rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: ...and says the stamp carries no numeric total" "carries no numeric total" "$out"
# the same bad marker under a report-only floor (0): "n/a" reads as 0 to awk and would clear a
# 0 floor, so only the strict parse can block it
w9b="$tmp/w9b"; make_fixture_repo "$w9b" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 0}}}'
git -C "$w9b" commit -q -m config
sha9b=$(git -C "$w9b" rev-parse HEAD)
green_tests "$w9b"
mkdir -p "$w9b/.claude/.pr-checks"
printf '{"sha":"%s","total":"n/a","floor":0,"command":"scripts/coverage.sh","timestamp":"t"}\n' "$sha9b" > "$w9b/.claude/.pr-checks/HEAD-coverage.json"
out=$(run_prepr "$w9b"); rc=$?
report "check-pre-pr: a non-numeric total is BLOCKED even under a report-only floor 0 (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
printf '{"sha":"%s","total":95,"floor":70,"command":"scripts/coverage.sh","timestamp":"t"}\n' "$sha9" > "$w9/.claude/.pr-checks/sha-${sha9}-coverage.json"
out=$(run_prepr "$w9"); rc=$?
report "check-pre-pr: the sha marker is read first (a good sha marker beats a bad HEAD marker; rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 10. Fix round 1. Forged totals (review security I1, correctness N5): the stamp reads the tool
#     call's whole stdout, so only `[cd <dir> &&] <command> [args]` with stdout left alone counts.
# ===========================================================================
w10="$tmp/w10"; make_fixture_repo "$w10" "$cfg_on"
git -C "$w10" commit -q -m config
m10="$w10/.claude/.pr-checks/HEAD-coverage.json"
for forge in "echo 99 && scripts/coverage.sh >/dev/null" \
             "echo 99; scripts/coverage.sh 2>&1 >/dev/null" \
             "COVERAGE_TEST_COMMAND=true scripts/coverage.sh" \
             "env scripts/coverage.sh" \
             "scripts/coverage.sh > out.txt" \
             "scripts/coverage.sh 1>out.txt" \
             "scripts/coverage.sh >> out.txt" \
             "scripts/coverage.sh &> out.txt" \
             "scripts/coverage.sh >&2" \
             "cd . && echo 99 && scripts/coverage.sh >/dev/null" \
             "scripts/coverage.sh & echo 99" \
             "echo 99 && scripts/coverage.sh" \
             "true && scripts/coverage.sh"; do
    rm -f "$m10"
    out=$(run_stamp "$w10" "$forge" 0 '99\n' 2>/dev/null)
    report "stamp: forged/non-plain run [$forge] -> no marker" "$([ ! -f "$m10" ] && echo 0 || echo 1)"
done
out=$(run_stamp "$w10" "echo 99 && scripts/coverage.sh >/dev/null" 0 '99\n' 2>/dev/null)
check_contains "stamp: a refused run that names the command says why" "not stamping coverage" "$out"
out=$(run_stamp "$w10" "scripts/coverage.sh 2>/dev/null" 0 '77\n' 2>/dev/null)
grep -q '"total":77,' "$m10" 2>/dev/null; report "stamp: a 2>file redirect leaves stdout to the tool call -> stamped" "$?"
out=$(run_stamp "$w10" "bash scripts/coverage.sh --fast" 0 '78\n' 2>/dev/null)
grep -q '"total":78,' "$m10" 2>/dev/null; report "stamp: bash <command> <args> -> stamped" "$?"

# ===========================================================================
# 11. The floor as committed (review security I2, correctness I4): null = the leg is off;
#     present but not a number = blocked, never read as 0.
# ===========================================================================
w11="$tmp/w11"; make_fixture_repo "$w11" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": null}}}'
git -C "$w11" commit -q -m config
out=$(run_stamp "$w11" "scripts/coverage.sh" 0 '50\n' 2>/dev/null)
report "stamp: floor null (the leg off) -> no marker" "$([ ! -f "$w11/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
green_tests "$w11"
out=$(run_prepr "$w11"); rc=$?
report "check-pre-pr: command set + floor null -> leg off, ALLOWED with no coverage stamp (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
w12="$tmp/w12"; make_fixture_repo "$w12" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": "80%"}}}'
git -C "$w12" commit -q -m config
out=$(run_stamp "$w12" "scripts/coverage.sh" 0 '50\n' 2>/dev/null)
grep -q '"total":50,"floor":null' "$w12/.claude/.pr-checks/HEAD-coverage.json" 2>/dev/null; report "stamp: a non-numeric floor is stamped as floor null, not 0" "$?"
check_contains "stamp: ...and the note says the floor is not a number" "is not a number" "$out"
green_tests "$w12"
out=$(run_prepr "$w12"); rc=$?
report "check-pre-pr: floor \"80%\" -> BLOCKED (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: ...saying the floor is not a number" "gate.coverage.floor is not a number" "$out"
w13="$tmp/w13"; make_fixture_repo "$w13" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh"}}}'
git -C "$w13" commit -q -m config
green_tests "$w13"
out=$(run_prepr "$w13"); rc=$?
report "check-pre-pr: an absent floor is the default 0 (report-only) -- a stamp is still required (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
out=$(run_stamp "$w13" "scripts/coverage.sh" 0 '0.5\n' 2>/dev/null)
out=$(run_prepr "$w13"); rc=$?
report "check-pre-pr: ...and any stamped total passes it (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 12. A compound or quoted gate.coverage.command never stamps -- and says so (correctness I2).
# ===========================================================================
w14="$tmp/w14"; make_fixture_repo "$w14" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "make cov && scripts/total.sh", "floor": 10}}}'
git -C "$w14" commit -q -m config
out=$(run_stamp "$w14" "make cov && scripts/total.sh" 0 '80\n' 2>/dev/null)
report "stamp: a compound gate.coverage.command -> no marker" "$([ ! -f "$w14/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
check_contains "stamp: ...with a note naming the contract" "is not one command word plus plain arguments" "$out"

# ===========================================================================
# 13. Grace path 2 (review correctness I1): a doc-only (or out-of-scope) BRANCH is allowed without
#     reading another lane's HEAD-coverage.json; a code branch with only that stamp is stale.
# ===========================================================================
w15="$tmp/w15"; make_fixture_repo "$w15" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 70, "scope": ["src/*"]}}}'
git -C "$w15" commit -q -m config
git -C "$w15" checkout -q -b lane-a
mkdir -p "$w15/src"; printf 'int a;\n' > "$w15/src/a.c"; git -C "$w15" add src; git -C "$w15" commit -q -m "lane-a code"
out=$(run_stamp "$w15" "scripts/coverage.sh" 0 '50\n' 2>/dev/null)   # lane-a's 50 now sits in HEAD-coverage.json
git -C "$w15" checkout -q main
git -C "$w15" checkout -q -b lane-b
mkdir -p "$w15/docs"; echo n > "$w15/docs/n.md"; git -C "$w15" add docs; git -C "$w15" commit -q -m "docs only"
green_tests "$w15"
out=$(run_prepr "$w15"); rc=$?
report "check-pre-pr: a doc-only branch is ALLOWED despite another lane's 50% HEAD stamp (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: ...told as the branch grace" "no code to measure; coverage leg allows" "$out"
git -C "$w15" checkout -q main
git -C "$w15" checkout -q -b lane-c
mkdir -p "$w15/tools"; echo x > "$w15/tools/x.sh"; git -C "$w15" add tools; git -C "$w15" commit -q -m "tools, outside scope"
green_tests "$w15"
out=$(run_prepr "$w15"); rc=$?
report "check-pre-pr: a branch touching no scoped path is ALLOWED despite another lane's stamp (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
git -C "$w15" checkout -q main
git -C "$w15" checkout -q -b lane-d
mkdir -p "$w15/src"; printf 'int d;\n' > "$w15/src/d.c"; git -C "$w15" add src; git -C "$w15" commit -q -m "lane-d code"
green_tests "$w15"
out=$(run_prepr "$w15"); rc=$?
report "check-pre-pr: a code branch whose only stamp is another lane's -> BLOCKED stale (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "check-pre-pr: ...as a stale stamp, not as a floor miss" "coverage stamp is stale" "$out"

# ===========================================================================
# 14. Fix round 2. Substitutions inside double quotes forge a total (review security I1): any `$`
#     or backquote outside single quotes refuses; `2>&1` is allowed (N2).
# ===========================================================================
w16="$tmp/w16"; make_fixture_repo "$w16" "$cfg_on"
git -C "$w16" commit -q -m config
m16="$w16/.claude/.pr-checks/HEAD-coverage.json"
for forge in 'scripts/coverage.sh \"$( (exec 7>>/proc/$$/fd/1; sleep 1; echo 99 >&7) >/dev/null 2>&1 & )\"' \
             'scripts/coverage.sh \"$(echo 99 >>/proc/$$/fd/1)\"' \
             'scripts/coverage.sh \"`echo 99`\"' \
             'scripts/coverage.sh $HOME' \
             'scripts/coverage.sh <<EOF\n$(echo 99)\nEOF' \
             'scripts/coverage.sh \\'"'"' \"$( (exec 7>>/proc/$$/fd/1; sleep 1; echo 99 >&7) >/dev/null 2>&1 & )\" \\'"'"'' \
             'scripts/coverage.sh \\$HOME'; do
    rm -f "$m16"
    out=$(run_stamp "$w16" "$forge" 0 '99\n' 2>/dev/null)
    report "stamp: substitution/expansion run [$forge] -> no marker" "$([ ! -f "$m16" ] && echo 0 || echo 1)"
    check_contains "stamp: ...refused by the shape rules, with a note (not a payload that failed to parse)" "not stamping coverage" "$out"
done
out=$(run_stamp "$w16" "scripts/coverage.sh 'src/\$x'" 0 '66\n' 2>/dev/null)
grep -q '"total":66,' "$m16" 2>/dev/null; report "stamp: a \$ inside single quotes is inert -> stamped" "$?"
rm -f "$m16"
out=$(run_stamp "$w16" "scripts/coverage.sh 2>&1" 0 'log line\n67\n' 2>/dev/null)
grep -q '"total":67,' "$m16" 2>/dev/null; report "stamp: 2>&1 (stderr merged, total still last) -> stamped" "$?"
rm -f "$m16"
out=$(cov_payload "cd $w16 \&\& scripts/coverage.sh 2>&1" 0 "$tmp" '68\n' | sed 's/\\&\\&/\&\&/' | (cd "$w16" && "$stamp") 2>/dev/null)
grep -q '"total":68,' "$m16" 2>/dev/null; report "stamp: cd <dir> && <command> 2>&1 -> stamped" "$?"
for forge in "scripts/coverage.sh 2>&1 >/dev/null" "scripts/coverage.sh >/dev/null 2>&1"; do
    rm -f "$m16"
    out=$(run_stamp "$w16" "$forge" 0 '99\n' 2>/dev/null)
    report "stamp: 2>&1 beside a stdout redirect [$forge] -> no marker" "$([ ! -f "$m16" ] && echo 0 || echo 1)"
done

# ===========================================================================
# 15. Fix round 2 (review correctness B1, security I2): the floor is read jq-free. A nested
#     "floor":null under another key does not turn the leg off; and the same cases hold on a
#     PATH with no jq at all (the zero-dependency floor is git + bash).
# ===========================================================================
cfg_nested='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 80, "notes": {"floor": null}}}}'
cfg_null='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": null, "reason": "a, b"}}}'
cfg_pct='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": "80%"}}}'
cfg_80='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 80}}}'
# round 3 (security I2): duplicate keys -- one reader answers both "is it null" and "what is it",
# first occurrence wins on every host (the awk reader's rule); an unreadable floor blocks
cfg_dup1='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": 80, "floor": null}}}'
cfg_dup2='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": null, "floor": 80}}}'
cfg_unread='{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "coverage": {"command": "scripts/coverage.sh", "floor": {"min": 80}}}}'
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/no-tool-path.sh"
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"; export MAXINE_AGENTS_SHADOW_LIST
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
nojq_path="${tmp:?}/bin:$(devloop_path_sans_tool jq)"
devloop_path_has_tool "$nojq_path" jq && report "sans-jq: vacuity -- jq still resolves" 1
for arm in jq nojq; do
    if [ "$arm" = "nojq" ]; then armpath="$nojq_path"; else armpath="$PATH"; fi
    wa="$tmp/w17-$arm-80"; make_fixture_repo "$wa" "$cfg_80"; git -C "$wa" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$wa" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$wa")
    grep -q '"total":5,"floor":80,' "$wa/.claude/.pr-checks/HEAD-coverage.json" 2>/dev/null; report "[$arm] stamp: floor 80 recorded as 80 (not 0)" "$?"
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$wa"); rc=$?
    report "[$arm] check-pre-pr: 5 < floor 80 -> BLOCKED (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
    wb="$tmp/w17-$arm-pct"; make_fixture_repo "$wb" "$cfg_pct"; git -C "$wb" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$wb" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$wb")
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$wb"); rc=$?
    report "[$arm] check-pre-pr: floor \"80%\" -> BLOCKED as not a number (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
    check_contains "[$arm] check-pre-pr: ...saying so" "gate.coverage.floor is not a number" "$out"
    wc_="$tmp/w17-$arm-null"; make_fixture_repo "$wc_" "$cfg_null"; git -C "$wc_" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$wc_" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$wc_")
    report "[$arm] stamp: floor null -> the leg off, no marker" "$([ ! -f "$wc_/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$wc_"); rc=$?
    report "[$arm] check-pre-pr: floor null -> the leg off, ALLOWED with no stamp (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
    wd="$tmp/w17-$arm-nested"; make_fixture_repo "$wd" "$cfg_nested"; git -C "$wd" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$wd" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$wd")
    grep -q '"total":5,"floor":80,' "$wd/.claude/.pr-checks/HEAD-coverage.json" 2>/dev/null; report "[$arm] stamp: a nested \"floor\":null under another key does not turn the leg off" "$?"
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$wd"); rc=$?
    report "[$arm] check-pre-pr: nested \"floor\":null, real floor 80, total 5 -> BLOCKED (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
    we="$tmp/w17-$arm-dup1"; make_fixture_repo "$we" "$cfg_dup1"; git -C "$we" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$we" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$we")
    grep -q '"total":5,"floor":80,' "$we/.claude/.pr-checks/HEAD-coverage.json" 2>/dev/null; report "[$arm] stamp: \"floor\":80,\"floor\":null -> the first (80) is the floor, not 0" "$?"
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$we"); rc=$?
    report "[$arm] check-pre-pr: \"floor\":80,\"floor\":null, total 5 -> BLOCKED against 80 (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
    check_contains "[$arm] check-pre-pr: ...the floor it names is 80" "below gate.coverage.floor (80%)" "$out"
    wf="$tmp/w17-$arm-dup2"; make_fixture_repo "$wf" "$cfg_dup2"; git -C "$wf" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$wf" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$wf")
    report "[$arm] stamp: \"floor\":null,\"floor\":80 -> the first (null) turns the leg off, no marker" "$([ ! -f "$wf/.claude/.pr-checks/HEAD-coverage.json" ] && echo 0 || echo 1)"
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$wf"); rc=$?
    report "[$arm] check-pre-pr: \"floor\":null,\"floor\":80 -> the leg off, the same answer as the stamp (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
    wg="$tmp/w17-$arm-unread"; make_fixture_repo "$wg" "$cfg_unread"; git -C "$wg" commit -q -m config
    (PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_stamp "$wg" "scripts/coverage.sh" 0 '5\n' >/dev/null 2>&1; green_tests "$wg")
    grep -q '"total":5,"floor":null' "$wg/.claude/.pr-checks/HEAD-coverage.json" 2>/dev/null; report "[$arm] stamp: an unreadable floor ({\"min\": 80}) is stamped as floor null, not 0" "$?"
    out=$(PATH="$armpath"; unset _MAXINE_AGENTS_HAS_JQ; run_prepr "$wg"); rc=$?
    report "[$arm] check-pre-pr: an unreadable floor -> BLOCKED (rc $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
    check_contains "[$arm] check-pre-pr: ...saying it cannot be read" "gate.coverage.floor cannot be read" "$out"
    case "$out" in *devloop-awk-config*) report "[$arm] check-pre-pr: no raw awk-reader diagnostic ahead of its own message (LOOP289)" 1 ;; *) report "[$arm] check-pre-pr: no raw awk-reader diagnostic ahead of its own message (LOOP289)" 0 ;; esac
    errg=$(cov_payload "scripts/coverage.sh" 0 "$wg" '5\n' | (cd "$wg" && PATH="$armpath" LOOP_TELEMETRY_LOG="$tmp/unused.jsonl" "$stamp" 2>&1 >/dev/null))
    case "$errg" in *devloop-awk-config*) report "[$arm] stamp: no raw awk-reader diagnostic on an object floor (LOOP289)" 1 ;; *) report "[$arm] stamp: no raw awk-reader diagnostic on an object floor (LOOP289)" 0 ;; esac
done

# ===========================================================================
# LOOP289 (#514 N4): the coverage marker's branch field is escaped like its command field -- a `"`
# in the branch name (git allows one) must not close the JSON string.
# ===========================================================================
wq="$tmp/wq"; make_fixture_repo "$wq" "$cfg_on"; git -C "$wq" commit -q -m config
wtq="$tmp/wtq"; make_fixture_worktree "$wq" "$wtq" 'lane/q"x'
run_stamp "$wtq" "scripts/coverage.sh" 0 '73.4\n' >/dev/null 2>&1
# shellcheck disable=SC2010 # the marker directory holds only names the stamp writes
bmq=$(ls "$wq/.claude/.pr-checks/" 2>/dev/null | grep '^branch-lane__q_x-coverage.json$')
grep -qF '"branch":"lane/q\"x"}' "$wq/.claude/.pr-checks/$bmq" 2>/dev/null; report "stamp: a double quote in the branch name is escaped in the coverage marker" "$?"

# ===========================================================================
# 9. loop-telemetry.sh's CLI: `coverage <total> <floor> [sha] [command]`.
# ===========================================================================
tlog9="$tmp/cli.jsonl"
(cd "$w9" && LOOP_TELEMETRY_LOG="$tlog9" "$lt" coverage 66.5 70 deadbeef "make cov") >/dev/null 2>&1
grep -q '"event":"coverage"' "$tlog9" 2>/dev/null && grep -q '"total":"66.5"' "$tlog9" && grep -q '"delta":"-3.5"' "$tlog9" && grep -q '"command":"make cov"' "$tlog9" \
    && report "telemetry CLI: coverage 66.5 70 -> total, a negative delta, the command" 0 \
    || report "telemetry CLI: expected a coverage event (got: $(cat "$tlog9" 2>/dev/null))" 1

# ===========================================================================
# 10. The rendered swift-spm coverage script totals only the package's Sources/.
# ===========================================================================
spm="$tmp/spm"; mkdir -p "$spm/scripts" "$spm/fakebin"
sed -e 's/{{COVERAGE_KIND}}/swift-spm/g' -e "s/{{TEST_COMMAND}}/'true'/" -e "s/{{SPM_PACKAGE_DIR}}/''/" \
    "$plugin_root/templates/coverage.sh.tmpl" > "$spm/scripts/coverage.sh"
chmod +x "$spm/scripts/coverage.sh"
printf '#!/bin/bash\n[ "$2" = "--show-codecov-path" ] && printf "%%s\\n" "$FAKE_CODECOV_JSON"\nexit 0\n' > "$spm/fakebin/swift"
chmod +x "$spm/fakebin/swift"
spm_pkg=$(cd "${spm:?}" && pwd -P) || exit 1
# Two llvm-cov exports, written here (the public copy ships no tests/fixtures/): one with a generated entry point, a
# dependency checkout, one source and one test file; one with only the dependency and the test file.
spm_entry="{\"filename\":\"$spm_pkg/.build/out/DerivedSources/test_entry_point.swift\",\"segments\":[[1,1,0,true,true,false]],\"summary\":{\"functions\":{\"count\":1,\"covered\":1,\"percent\":100},\"lines\":{\"count\":28,\"covered\":16,\"percent\":57.142857142857139}}}"
spm_dep="{\"filename\":\"$spm_pkg/.build/checkouts/dep/Sources/Dep/D.swift\",\"segments\":[],\"summary\":{\"lines\":{\"count\":10,\"covered\":0,\"percent\":0}}}"
spm_src="{\"filename\":\"$spm_pkg/Sources/Pkg/A.swift\",\"segments\":[[1,1,3,true,true,false]],\"summary\":{\"lines\":{\"count\":3,\"covered\":3,\"percent\":100}}}"
spm_test="{\"filename\":\"$spm_pkg/Tests/PkgTests/ATests.swift\",\"segments\":[],\"summary\":{\"lines\":{\"count\":18,\"covered\":18,\"percent\":100}}}"
spm_doc() { printf '{"data":[{"files":[%s],"totals":{"lines":{"count":%s,"covered":%s,"percent":%s}}}],"type":"llvm.coverage.json.export","version":"2.0.1"}' "$1" "$2" "$3" "$4"; }
spm_doc "$spm_entry,$spm_dep,$spm_src,$spm_test" 59 37 62.711864406779661 > "${spm:?}/sources-and-tests.json"
spm_doc "$spm_dep,$spm_test" 28 18 64.285714285714292 > "${spm:?}/tests-only.json"
for loc in C en_US.UTF-8; do
    out=$(cd "$spm" && LC_ALL=$loc FAKE_CODECOV_JSON="$spm/sources-and-tests.json" PATH="$spm/fakebin:$PATH" ./scripts/coverage.sh 2>/dev/null); rc=$?
    last=$(printf '%s\n' "$out" | tail -n 1)
    case "$last" in (100|100.0) [ "$rc" -eq 0 ] && report "swift-spm ($loc): only files under Sources/ count -> 100" 0 || report "swift-spm ($loc): rc=$rc" 1 ;; (*) report "swift-spm ($loc): expected 100, got '$last'" 1 ;; esac
done
err=$(cd "$spm" && FAKE_CODECOV_JSON="$spm/tests-only.json" PATH="$spm/fakebin:$PATH" ./scripts/coverage.sh 2>&1 >/dev/null); rc=$?
[ "$rc" -ne 0 ] && report "swift-spm: no file under Sources/ exits non-zero" 0 || report "swift-spm: no file under Sources/ exits non-zero" 1
check_contains "swift-spm: the error names Sources/" "Sources/" "$err"

# the stub gh was never reached by any hook above
report "no hook under test reached gh" "$([ ! -s "$tmp/gh-called" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-coverage-gate: ok"
    exit 0
fi
echo "check-coverage-gate: $fail check(s) FAILED" >&2
exit 1
