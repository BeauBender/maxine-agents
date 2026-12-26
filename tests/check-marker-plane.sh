#!/bin/bash
# tests/check-marker-plane.sh -- selftest for the tests-green marker plane:
# plugins/maxine-agents/hooks/stamp-tests-green.sh (writer) and
# plugins/maxine-agents/hooks/check-pre-pr.sh (reader). LOOP6. Also covers
# LOOP60 AR-15: both hooks delegate their branch->slug naming to the ONE
# lib/branch-slug.sh, so they can never disagree on a marker's path.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
stamp="$plugin_root/hooks/stamp-tests-green.sh"
prepr="$plugin_root/hooks/check-pre-pr.sh"
branch_slug_lib="$plugin_root/lib/branch-slug.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# LOOP128: the shipped default gate.prRequires now includes review-clean.
# The pre-existing tests-green cases below predate it; pin the old set here
# and let the LOOP128 section at the bottom run with the pin removed.
export MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]'

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-marker-plane-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$stamp" ] || report "stamp-tests-green.sh is executable" 1
[ -x "$prepr" ] || report "check-pre-pr.sh is executable" 1

stamp_payload() { printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":%s},"cwd":"%s"}' "$1" "$2" "$3"; }
prepr_payload() { printf '{"tool_input":{"command":"gh pr create --title x --body y"},"cwd":"%s"}' "$1"; }

# ===========================================================================
# 1. On-switch: no maxine-agents.json -> both hooks exit 0, zero output.
# ===========================================================================
work="$tmp/work"
make_fixture_repo "$work"
out=$(stamp_payload "tests/run-all.sh" 0 "$work" | (cd "$work" && "$stamp") 2>&1)
rc=$?
report "stamp on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "stamp on-switch: zero stdout+stderr" "$([ -z "$out" ] && echo 0 || echo 1)"

out=$(prepr_payload "$work" | (cd "$work" && "$prepr") 2>&1)
report "check-pre-pr on-switch: no maxine-agents.json -> exit 0" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 2. gate.stampCommands=[] (the default): a green run never stamps.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
out=$(stamp_payload "tests/run-all.sh" 0 "$work2" | (cd "$work2" && "$stamp") 2>&1)
report "stamp: gate.stampCommands=[] (default) -> no marker written" "$([ ! -f "$work2/.claude/.pr-checks/HEAD-tests-green.json" ] && echo 0 || echo 1)"

# ===========================================================================
# 3. gate.stampCommands configured + matching green run -> marker written
#    with HEAD's sha.
# ===========================================================================
work3="$tmp/work3"
make_fixture_repo "$work3" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
head_sha3=$(git -C "$work3" rev-parse HEAD)
out=$(stamp_payload "tests/run-all.sh" 0 "$work3" | (cd "$work3" && "$stamp") 2>&1)
marker3="$work3/.claude/.pr-checks/HEAD-tests-green.json"
report "stamp: matching gate.stampCommands + exit 0 -> marker written" "$([ -f "$marker3" ] && echo 0 || echo 1)"
grep -q "\"sha\":\"$head_sha3\"" "$marker3" 2>/dev/null
report "stamp: marker records HEAD's sha" "$?"

# 4. Non-matching command -> no marker.
work3b="$tmp/work3b"
make_fixture_repo "$work3b" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
out=$(stamp_payload "some-other-command.sh" 0 "$work3b" | (cd "$work3b" && "$stamp") 2>&1)
report "stamp: non-matching command -> no marker" "$([ ! -f "$work3b/.claude/.pr-checks/HEAD-tests-green.json" ] && echo 0 || echo 1)"

# 5. Matching command but non-zero exit -> no marker.
work3c="$tmp/work3c"
make_fixture_repo "$work3c" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
out=$(stamp_payload "tests/run-all.sh" 1 "$work3c" | (cd "$work3c" && "$stamp") 2>&1)
report "stamp: matching command but exit 1 -> no marker" "$([ ! -f "$work3c/.claude/.pr-checks/HEAD-tests-green.json" ] && echo 0 || echo 1)"

# 5b. A run with no result yet (Claude Code moved it to the background) or none at all (interrupted) is neither
#     green nor red: no marker and no test_run event. A success that carries no exit code is stamped.
work3d="$tmp/work3d"
make_fixture_repo "$work3d" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
while IFS='|' read -r want label resp; do
    rm -rf "${work3d:?}/.claude/.pr-checks"; rm -f "${tmp:?}/runs.jsonl"
    out=$(printf '{"tool_input":{"command":"tests/run-all.sh"},"tool_response":%s,"cwd":"%s"}' "$resp" "$work3d" \
        | (cd "$work3d" && LOOP_TELEMETRY_LOG="$tmp/runs.jsonl" "$stamp") 2>&1)
    got=none
    [ ! -s "$tmp/runs.jsonl" ] || got=event
    [ ! -f "$work3d/.claude/.pr-checks/HEAD-tests-green.json" ] || got="$got+stamp"
    report "stamp: $label -> $want (got $got)" "$([ "$got" = "$want" ] && echo 0 || echo 1)"
done <<'ROWS'
none|moved to the background|{"stdout":"","stderr":"","interrupted":false,"backgroundTaskId":"b1x2"}
none|moved to the background, with an exit code|{"exit_code":0,"backgroundTaskId":"b1x2"}
none|interrupted|{"stdout":"","stderr":"","interrupted":true}
none|interrupted, with an exit code|{"exit_code":137,"interrupted":true}
event+stamp|a success without an exit code|{"stdout":"ok","stderr":"","interrupted":false}
event+stamp|an empty task id|{"stdout":"ok","interrupted":false,"backgroundTaskId":""}
event+stamp|a null task id|{"stdout":"ok","interrupted":false,"backgroundTaskId":null}
event|a red run|{"exit_code":1,"interrupted":false}
ROWS

# ===========================================================================
# 6. check-pre-pr: no marker at all -> gh pr create BLOCKED.
# ===========================================================================
out=$(prepr_payload "$work3b" | (cd "$work3b" && "$prepr") 2>&1)
rc=$?
report "check-pre-pr: no marker -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# 7. check-pre-pr: marker sha == HEAD -> ALLOWED.
out=$(prepr_payload "$work3" | (cd "$work3" && "$prepr") 2>&1)
report "check-pre-pr: marker sha == HEAD -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 8. check-pre-pr: gate.prRequires does NOT include "tests-green" -> the
#    marker leg is skipped entirely (allowed even with zero marker).
work8="$tmp/work8"
make_fixture_repo "$work8" '{"enabled": true, "gate": {"prRequires": ["something-else"]}}'
out=$(prepr_payload "$work8" | (cd "$work8" && env -u MAXINE_AGENTS_GATE_PRREQUIRES "$prepr") 2>&1)
report "check-pre-pr: tests-green not in gate.prRequires -> ALLOWED with no marker" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 9. check-pre-pr: doc-only grace. A commit landing AFTER the stamped sha
#    that touches only docs/*.md still passes.
# ===========================================================================
work9="$tmp/work9"
make_fixture_repo "$work9" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
# make_fixture_repo stages (but does not commit) maxine-agents.json -- commit it
# now so it never rides along inside the "doc-only" commit below (the
# config file doesn't match any doc glob, which would wrongly disqualify
# the grace).
git -C "$work9" commit -q -m "config"
(cd "$work9" && stamp_payload "tests/run-all.sh" 0 "$work9" | "$stamp") >/dev/null 2>&1
mkdir -p "$work9/docs"
echo "hello" > "$work9/docs/note.md"
git -C "$work9" add docs/note.md
git -C "$work9" commit -q -m "docs: note"
out=$(prepr_payload "$work9" | (cd "$work9" && "$prepr") 2>&1)
report "check-pre-pr: doc-only commit after stamp -> ALLOWED (grace)" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 10. Same but a NON-doc file changes -> BLOCKED (stale stamp).
echo 'print("x")' > "$work9/app.py"
git -C "$work9" add app.py
git -C "$work9" commit -q -m "feat: add app.py"
out=$(prepr_payload "$work9" | (cd "$work9" && "$prepr") 2>&1)
rc=$?
report "check-pre-pr: code commit after stamp -> BLOCKED (stale)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# ===========================================================================
# 11. gate.lint: absent (default) -> leg skipped entirely, no effect.
# ===========================================================================
report "gate.lint default (absent) already exercised by cases 7/9/10 passing with no lint configured" 0

# 12. gate.lint: configured to a failing command -> BLOCKED, even with a
#     fresh, matching marker.
work12="$tmp/work12"
make_fixture_repo "$work12" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "lint": "exit 1"}}'
(cd "$work12" && stamp_payload "tests/run-all.sh" 0 "$work12" | "$stamp") >/dev/null 2>&1
out=$(prepr_payload "$work12" | (cd "$work12" && "$prepr") 2>&1)
rc=$?
report "check-pre-pr: gate.lint failing -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"gate.lint"*) report "gate.lint failure message names the leg" 0 ;;
    *) report "gate.lint failure message names the leg" 1 ;;
esac

# 13. gate.lint: configured to a passing command -> allowed (with a fresh marker).
work13="$tmp/work13"
make_fixture_repo "$work13" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "lint": "exit 0"}}'
(cd "$work13" && stamp_payload "tests/run-all.sh" 0 "$work13" | "$stamp") >/dev/null 2>&1
out=$(prepr_payload "$work13" | (cd "$work13" && "$prepr") 2>&1)
report "check-pre-pr: gate.lint passing -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 14. Jurisdiction: stamping a green run whose command cd's to a FOREIGN
#     repo must not stamp THIS repo's HEAD.
# ===========================================================================
foreign="$tmp/foreign"
make_fixture_repo "$foreign"
work14="$tmp/work14"
make_fixture_repo "$work14" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
out=$(stamp_payload "cd $foreign && run-all.sh" 0 "$work14" | (cd "$work14" && "$stamp") 2>&1)
report "stamp: jurisdiction skips a foreign cd-target (no false stamp)" "$([ ! -f "$work14/.claude/.pr-checks/HEAD-tests-green.json" ] && echo 0 || echo 1)"

# ===========================================================================
# 15. AI-team V2: every finished stamp-command run emits a test_run
#     loop-telemetry event -- pass AND fail -- while the STAMP itself stays
#     green-run-only. Uses LOOP_TELEMETRY_LOG so nothing touches the
#     fixture tree (and the tier-c coverage guard keeps the default path
#     clean in the earlier sections' unignored fixtures).
# ===========================================================================
work15="$tmp/work15"
make_fixture_repo "$work15" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
tlog="$tmp/work15-telemetry.jsonl"

out=$(stamp_payload "tests/run-all.sh" 0 "$work15" | (cd "$work15" && LOOP_TELEMETRY_LOG="$tlog" "$stamp") 2>&1)
grep -q '"event":"test_run"' "$tlog" 2>/dev/null \
    && grep -q '"outcome":"pass"' "$tlog" 2>/dev/null \
    && grep -q '"suite":"tests/run-all.sh"' "$tlog" 2>/dev/null \
    && report "V2: a green stamp run emits test_run outcome=pass" 0 \
    || report "V2: expected a test_run pass event (got: $(cat "$tlog" 2>/dev/null))" 1
report "V2: the green run still stamped" "$([ -f "$work15/.claude/.pr-checks/HEAD-tests-green.json" ] && echo 0 || echo 1)"

rm -f "$work15/.claude/.pr-checks/HEAD-tests-green.json"
out=$(stamp_payload "tests/run-all.sh" 1 "$work15" | (cd "$work15" && LOOP_TELEMETRY_LOG="$tlog" "$stamp") 2>&1)
grep -q '"outcome":"fail"' "$tlog" 2>/dev/null \
    && report "V2: a RED stamp run emits test_run outcome=fail" 0 \
    || report "V2: expected a test_run fail event (got: $(cat "$tlog" 2>/dev/null))" 1
report "V2: the red run did NOT stamp" "$([ ! -f "$work15/.claude/.pr-checks/HEAD-tests-green.json" ] && echo 0 || echo 1)"

out=$(stamp_payload "some-other-cmd.sh" 1 "$work15" | (cd "$work15" && LOOP_TELEMETRY_LOG="$tlog" "$stamp") 2>&1)
count=$(grep -c '"event":"test_run"' "$tlog" 2>/dev/null)
[ "$count" = "2" ] \
    && report "V2: a non-stamp command emits NO test_run (still exactly 2)" 0 \
    || report "V2: expected exactly 2 test_run events, got $count" 1

# ===========================================================================
# 16. AI-team F4: the PER-BRANCH marker plane. A lane branch's green run
#     writes branch-<slug>-tests-green.json at the MAIN root; the reader
#     admits `gh pr create` on that branch even when the legacy HEAD
#     marker belongs to ANOTHER lane (the one-card-at-a-time constraint
#     this retires). Protected branches and detached HEAD keep pure
#     legacy semantics; stale branch markers fall through to legacy; old
#     markers are mtime-pruned.
# ===========================================================================
work16="$tmp/work16"
make_fixture_repo "$work16" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
wt16="$tmp/wt16"
make_fixture_worktree "$work16" "$wt16" "lane/one"
wt16_sha=$(git -C "$wt16" rev-parse HEAD)

out=$(stamp_payload "tests/run-all.sh" 0 "$wt16" | (cd "$wt16" && "$stamp") 2>&1)
bm="$work16/.claude/.pr-checks/branch-lane__one-tests-green.json"
[ -f "$bm" ] && report "F4: a lane-branch green run writes the per-branch marker at the MAIN root" 0 \
    || report "F4: expected $bm" 1
grep -q "\"sha\":\"$wt16_sha\"" "$bm" 2>/dev/null \
    && grep -q '"branch":"lane/one"' "$bm" 2>/dev/null \
    && report "F4: branch marker carries the lane's sha + branch name" 0 \
    || report "F4: branch marker malformed: $(cat "$bm" 2>/dev/null)" 1

# LOOP289 (#514 N4): the branch name is a JSON string in the marker; a `"` in it (git allows one in a
# ref name) must be escaped, not close the string and let a later duplicate key win
wt16q="$tmp/wt16q"
make_fixture_worktree "$work16" "$wt16q" 'lane/q"x'
out=$(stamp_payload "tests/run-all.sh" 0 "$wt16q" | (cd "$wt16q" && "$stamp") 2>&1)
# shellcheck disable=SC2010 # the marker directory holds only names the stamp writes
bmq=$(ls "$work16/.claude/.pr-checks/" 2>/dev/null | grep '^branch-lane__q_x-tests-green.json$')
grep -qF '"branch":"lane/q\"x"}' "$work16/.claude/.pr-checks/$bmq" 2>/dev/null \
    && report "LOOP289: a double quote in the branch name is escaped in the tests-green marker" 0 \
    || report "LOOP289: tests-green marker branch field unescaped: $(cat "$work16/.claude/.pr-checks/$bmq" 2>/dev/null)" 1

# Another lane stamps afterwards, going through the LEGACY marker too —
# the reader must still admit lane/one via its own branch marker.
printf '{"sha":"%s","suite":"run-all.sh","timestamp":"2026-01-01T00:00:00Z"}\n' "otherlanesha000" \
    > "$work16/.claude/.pr-checks/HEAD-tests-green.json"
out=$(prepr_payload "$wt16" | (cd "$wt16" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "F4: reader admits the lane via its branch marker despite a foreign legacy stamp" 0 \
    || report "F4: expected rc0 via branch marker (rc=$rc, out=$out)" 1

# Stale branch marker (sha mismatch) falls through to legacy — which is
# also stale here — so the gate blocks exactly as before F4.
# (#250: the per-sha marker the same stamp wrote would admit it first -- drop it
# so this case still exercises the branch-marker -> legacy fall-through.)
rm -f "$work16/.claude/.pr-checks/sha-$wt16_sha-tests-green.json"
printf '{"sha":"stale000","suite":"run-all.sh","timestamp":"2026-01-01T00:00:00Z","branch":"lane/one"}\n' > "$bm"
out=$(prepr_payload "$wt16" | (cd "$wt16" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 2 ] && report "F4: a stale branch marker falls through to legacy (blocks)" 0 \
    || report "F4: expected rc2 fall-through (rc=$rc)" 1

# Protected branch (main): green run writes NO branch marker.
out=$(stamp_payload "tests/run-all.sh" 0 "$work16" | (cd "$work16" && "$stamp") 2>&1)
main_bms=$(find "$work16/.claude/.pr-checks" -name 'branch-main-*' 2>/dev/null)
[ -z "$main_bms" ] && report "F4: a protected-branch (main) run writes no branch marker" 0 \
    || report "F4: main must not get a branch marker (got: $main_bms)" 1

# Prune: an old branch marker disappears on the next green stamp.
old_bm="$work16/.claude/.pr-checks/branch-old__lane-tests-green.json"
printf '{"sha":"x","suite":"s","timestamp":"2020-01-01T00:00:00Z","branch":"old/lane"}\n' > "$old_bm"
touch -t 202001010000 "$old_bm" 2>/dev/null
out=$(stamp_payload "tests/run-all.sh" 0 "$wt16" | (cd "$wt16" && "$stamp") 2>&1)
[ ! -f "$old_bm" ] && report "F4: an old (mtime>7d) branch marker is pruned by the next stamp" 0 \
    || report "F4: expected $old_bm pruned" 1

# =============================================================================
# 17. AR-15 (pre-merge review): stamp-tests-green.sh (writer) and
# check-pre-pr.sh (reader) must NEVER disagree on a branch's slug -- both
# now delegate to lib/branch-slug.sh's devloop_branch_slug instead of each
# carrying its own copy-pasted sed. A branch name exercising BOTH transform
# rules ("/" -> "__" and an out-of-alphabet byte -> "_") proves the writer
# and the reader still land on the exact same marker path.
# =============================================================================
[ -f "$branch_slug_lib" ] || report "lib/branch-slug.sh exists" 1
# shellcheck source=/dev/null
. "$branch_slug_lib"
tricky_branch="feature/LOOP60+fix#7"
expected_slug=$(devloop_branch_slug "$tricky_branch")
[ "$expected_slug" = "feature__LOOP60_fix_7" ] \
    && report "devloop_branch_slug: / -> __, out-of-alphabet bytes -> _ (unchanged transform)" 0 \
    || report "expected slug feature__LOOP60_fix_7, got $expected_slug" 1

work17="$tmp/work17"
make_fixture_repo "$work17" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
wt17="$tmp/wt17"
make_fixture_worktree "$work17" "$wt17" "$tricky_branch"
wt17_sha=$(git -C "$wt17" rev-parse HEAD)

out=$(stamp_payload "tests/run-all.sh" 0 "$wt17" | (cd "$wt17" && "$stamp") 2>&1)
bm17="$work17/.claude/.pr-checks/branch-${expected_slug}-tests-green.json"
[ -f "$bm17" ] \
    && report "AR-15: the writer names the branch marker using the shared lib's slug" 0 \
    || report "AR-15: expected $bm17 from the writer (got: $(ls "$work17/.claude/.pr-checks" 2>/dev/null))" 1
grep -q "\"sha\":\"$wt17_sha\"" "$bm17" 2>/dev/null \
    && report "AR-15: the writer's marker carries the tricky branch's sha" 0 \
    || report "AR-15: marker malformed or missing: $(cat "$bm17" 2>/dev/null)" 1

out=$(prepr_payload "$wt17" | (cd "$wt17" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 0 ] \
    && report "AR-15: the reader finds the SAME marker path the writer computed -- writer and reader agree" 0 \
    || report "AR-15: expected rc0 (reader should find $bm17); got rc=$rc out=$out" 1

# =============================================================================
# 18. LOOP128 (#196): stamp-tests-green matches the WHOLE command, not a
# substring. `cat scripts/test.sh` must not stamp; real invocations must.
# =============================================================================
work18="$tmp/work18"
make_fixture_repo "$work18" '{"enabled": true, "gate": {"stampCommands": ["scripts/test.sh"]}}'
m18="$work18/.claude/.pr-checks/HEAD-tests-green.json"
stamps_for() { # stamps_for <command> -> 0 when the command stamped
    rm -f "$m18"
    stamp_payload "$1" 0 "$work18" | (cd "$work18" && "$stamp") >/dev/null 2>&1
    [ -f "$m18" ] && echo 0 || echo 1
}
nostamp_for() { [ "$(stamps_for "$1")" = 1 ] && echo 0 || echo 1; }
report "stamp (#196): bare entry stamps" "$(stamps_for 'scripts/test.sh')"
report "stamp (#196): entry with args stamps" "$(stamps_for 'scripts/test.sh --fast')"
report "stamp (#196): ./ prefix stamps" "$(stamps_for './scripts/test.sh')"
report "stamp (#196): bash prefix stamps" "$(stamps_for 'bash scripts/test.sh')"
report "stamp (#196): sh prefix stamps" "$(stamps_for 'sh scripts/test.sh')"
report "stamp (#196): /bin/bash prefix stamps" "$(stamps_for '/bin/bash scripts/test.sh')"
mkdir -p "$work18/x"   # LOOP161: a leading cd into a directory that does not exist no longer stamps
report "stamp (#196): after && stamps" "$(stamps_for 'cd x && scripts/test.sh')"
report "stamp (LOOP161): cd into a missing directory does NOT stamp (no fallback to the payload cwd)" "$(nostamp_for 'cd nosuchdir && scripts/test.sh')"
report "stamp (#196): after ; stamps" "$(stamps_for 'echo hi; scripts/test.sh -v')"
report "stamp (R3): piped (cmd | tail) does NOT stamp (exit code swallowed)" "$(nostamp_for 'scripts/test.sh 2>&1 | tail -5')"
report "stamp (R3): cmd | tee log does NOT stamp" "$(nostamp_for 'scripts/test.sh | tee log')"
report "stamp (R3): last pipe stage stamps (echo x | scripts/test.sh)" "$(stamps_for 'echo x | scripts/test.sh')"
report "stamp (R3): trailing & (backgrounded) does NOT stamp" "$(nostamp_for 'scripts/test.sh &')"
report "stamp (R3): 'cmd >/dev/null 2>&1 &' does NOT stamp" "$(nostamp_for 'scripts/test.sh >/dev/null 2>&1 &')"
report "stamp (R3): 'cmd & other' does NOT stamp" "$(nostamp_for 'scripts/test.sh & echo hi')"
report "stamp (R3): 2>&1 redirection alone still stamps" "$(stamps_for 'scripts/test.sh 2>&1')"
report "stamp (R2): double-quoted multi-line commit message naming the entry does NOT stamp" "$(nostamp_for 'git commit -qam \"fix\nscripts/test.sh\nwas flaky\"')"
report "stamp (R2): single-quoted multi-line message does NOT stamp" "$(nostamp_for "git commit -qam 'fix\\nscripts/test.sh\\nwas flaky'")"
report "stamp (R2): odd-quote printf spanning the entry line does NOT stamp" "$(nostamp_for 'printf \"%s\\n\" \"x\" \"\nscripts/test.sh\n\"')"
report "stamp (R2): FOO=\"a b\" scripts/test.sh stamps" "$(stamps_for 'FOO=\"a b\" scripts/test.sh')"
report "stamp (#196): cat scripts/test.sh does NOT stamp" "$(nostamp_for 'cat scripts/test.sh')"
report "stamp (#196): echo scripts/test.sh does NOT stamp" "$(nostamp_for 'echo scripts/test.sh')"
report "stamp (#196): grep x scripts/test.sh does NOT stamp" "$(nostamp_for 'grep x scripts/test.sh')"
report "stamp (#196): a longer path (myscripts/test.sh) does NOT stamp" "$(nostamp_for 'myscripts/test.sh')"
report "stamp (I5): 'true || scripts/test.sh' does NOT stamp" "$(nostamp_for 'true || scripts/test.sh')"
report "stamp (I5): 'scripts/test.sh || true' does NOT stamp" "$(nostamp_for 'scripts/test.sh || true')"
report "stamp (I5): 'scripts/test.sh || echo failed' does NOT stamp" "$(nostamp_for 'scripts/test.sh || echo failed')"
report "stamp (I5): data heredoc mentioning scripts/test.sh does NOT stamp" "$(nostamp_for 'cat <<EOF\nscripts/test.sh\nEOF')"
report "stamp (I5): quoted-delimiter data heredoc does NOT stamp" "$(nostamp_for 'cat > notes.txt <<\"EOF\"\nscripts/test.sh --all\nEOF')"
report "stamp (I5): real run after a data heredoc still stamps" "$(stamps_for 'cat <<EOF\nhello\nEOF\nscripts/test.sh')"
report "stamp (I5): VAR=value prefix stamps" "$(stamps_for 'CI=1 scripts/test.sh')"
report "stamp (I5): two VAR=value prefixes stamp" "$(stamps_for 'CI=1 FOO=bar scripts/test.sh --fast')"
report "stamp (I5): env prefix stamps" "$(stamps_for 'env scripts/test.sh')"
report "stamp (I5): env VAR=value prefix stamps" "$(stamps_for 'env CI=1 scripts/test.sh')"
report "stamp (I5): time prefix stamps" "$(stamps_for 'time scripts/test.sh')"
report "stamp (I5): nohup prefix stamps" "$(stamps_for 'nohup scripts/test.sh')"
report "stamp (I5): bash -x prefix stamps" "$(stamps_for 'bash -x scripts/test.sh')"
report "stamp (I5): time bash scripts/test.sh stamps" "$(stamps_for 'time bash scripts/test.sh')"
report "stamp (I5): env cat scripts/test.sh does NOT stamp" "$(nostamp_for 'env cat scripts/test.sh')"
report "stamp (I5): X=1 echo scripts/test.sh does NOT stamp" "$(nostamp_for 'X=1 echo scripts/test.sh')"
report "stamp (I5): time grep x scripts/test.sh does NOT stamp" "$(nostamp_for 'time grep x scripts/test.sh')"
# lib/command-shape.sh (strip_data_heredocs) directly
(
    . "$plugin_root/lib/command-shape.sh"
    o=$(strip_data_heredocs "$(printf 'cat <<EOF\nscripts/test.sh\nEOF\nreal-cmd')")
    case "$o" in *scripts/test.sh*) exit 1 ;; *real-cmd*) exit 0 ;; *) exit 1 ;; esac
); report "lib/command-shape.sh: strip_data_heredocs drops a data body, keeps later commands" "$?"
(
    . "$plugin_root/lib/command-shape.sh"
    o=$(strip_data_heredocs "$(printf 'bash <<EOF\nscripts/test.sh\nEOF')")
    case "$o" in *scripts/test.sh*) exit 0 ;; *) exit 1 ;; esac
); report "lib/command-shape.sh: strip_data_heredocs keeps a body fed to an interpreter" "$?"
# ...but a closed `[ ]`, `${...}` or `$((...))` before a real heredoc does not keep its body
for hd in '[ -d . ] && cat <<X' 'echo ${B:-main} && cat <<X' 'echo $((1+2)) a[0]=1 <<X'; do
    (
        . "$plugin_root/lib/command-shape.sh"
        o=$(strip_data_heredocs "$(printf '%s\nbody-line\nX\nlast' "$hd")")
        case "$o" in *body-line*) exit 1 ;; *last*) exit 0 ;; *) exit 1 ;; esac
    ); report "lib/command-shape.sh: strip_data_heredocs strips the body after $hd" "$?"
done
# LOOP159 review: a `<<` in a comment, in arithmetic or in a ${...} expansion opens no heredoc
for hd in 'true # <<X' 'echo $((1<<X))' '(( y = 1<<X ))' 'echo ${x:-<<X}' 'echo $[1<<X]' \
    'echo $(( ((1))<<X ))' 'echo ${x:-${y}<<X}' 'a[1<<X]=1' 'let a[1<<X]=1' 'echo $[ [1]<<X ]' \
    'echo $((1+~1<<X))' 'echo ${x:-~<<X}' 'a[~1<<X]=1' '(( 1 +~1<<X ))' '[[ 1 -eq~1<<X ]]' \
    'echo $(( (1+(2)) <<X ))' 'echo ${x:-$(echo })<<X}' 'echo ${x:-{a}<<X}' \
    'echo `cat <<X`' 'cat <<X\'; do
    (
        . "$plugin_root/lib/command-shape.sh"
        o=$(strip_data_heredocs "$(printf '%s\nreal-cmd\nX\nlast' "$hd" | tr '~' '\n')")
        case "$o" in *real-cmd*) exit 0 ;; *) exit 1 ;; esac
    ); report "lib/command-shape.sh: strip_data_heredocs keeps the lines after $hd" "$?"
done
# LOOP208: lib/shell-words.awk carries the raw text of A and X words and each heredoc body (an h record),
# backslash doubled, tab and newline written as \t and \n, one record per line
lexraw=$(printf 'X=$(a b) c "$y\tz"\nd <<E\nline \\1\n\tt\nE\n' | awk -f "$plugin_root/lib/shell-words.awk")
wantraw=$(printf 'w\tA\tX=$(a b)\nw\tL\tc\nw\tX\t"$y\\tz"\no\tnl\nw\tL\td\no\tnl\nh\tu\tline \\\\1\\n\\tt\no\tend')
[ "$lexraw" = "$wantraw" ] && report "LOOP208: lib/shell-words.awk carries A/X raw text and heredoc bodies, escaped" 0 \
    || report "LOOP208: lib/shell-words.awk raw records differ: $(printf '%s' "$lexraw" | tr '\n\t' '|:')" 1
lexraw=$(printf 'x "$(cat <<B\nbody\nB\n)"\n' | awk -f "$plugin_root/lib/shell-words.awk")
wantraw=$(printf 'w\tL\tx\nh\tu\tbody\nw\tX\t"$(cat <<B\\n)"\no\tnl\no\tend')
[ "$lexraw" = "$wantraw" ] && report "LOOP208: a heredoc body inside \$( ) is its own h record, not part of the word" 0 \
    || report "LOOP208: shell-words \$( ) heredoc records differ: $(printf '%s' "$lexraw" | tr '\n\t' '|:')" 1
lexraw=$(printf 'a 2>"$(b c)" <<< x >o <<'"'"'Q'"'"'\nq\nQ\n' | awk -f "$plugin_root/lib/shell-words.awk")
wantraw=$(printf 'w\tL\ta\nr\t"$(b c)"\nr\tx\nr\to\no\tnl\nh\tq\tq\no\tend')
[ "$lexraw" = "$wantraw" ] && report "LOOP208: redirection targets are r records; a quoted heredoc's h record says q" 0 \
    || report "LOOP208: jur-lex r/q records differ: $(printf '%s' "$lexraw" | tr '\n\t' '|:')" 1

# =============================================================================
# 19. LOOP128: check-pre-pr's review-clean leg (gate.prRequires membership).
# =============================================================================
rs="$plugin_root/scripts/review-stamp.sh"
prepr_nopin() { prepr_payload "$1" | (cd "$1" && env -u MAXINE_AGENTS_GATE_PRREQUIRES "$prepr") 2>&1; }
work19="$tmp/work19"
make_fixture_repo "$work19" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "prRequires": ["tests-green", "review-clean"]}}'
git -C "$work19" commit -q -m "config"
stamp_payload "tests/run-all.sh" 0 "$work19" | (cd "$work19" && "$stamp") >/dev/null 2>&1
out=$(prepr_nopin "$work19"); rc=$?
report "check-pre-pr: review-clean required, no review stamp -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in *"review panel not clean for"*"no review stamp for"*) report "check-pre-pr: block names the reason line" 0 ;; *) report "check-pre-pr: block message ($out)" 1 ;; esac
case "$out" in *"/maxine-agents:review"*) report "check-pre-pr: block hints at /maxine-agents:review" 0 ;; *) report "check-pre-pr: missing hint" 1 ;; esac
h19=$(git -C "$work19" rev-parse HEAD)
printf '## review-correctness -- x @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "$(printf '%s' "$h19" | cut -c1-7)" > "$tmp/r19.md"
(cd "$work19" && "$rs" write --head "$h19" --base "$h19" --pass correctness="$tmp/r19.md") >/dev/null 2>&1
out=$(prepr_nopin "$work19"); rc=$?
report "check-pre-pr: review-clean required, clean stamp -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
# prRequires without review-clean -> the leg is skipped
work19b="$tmp/work19b"
make_fixture_repo "$work19b" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "prRequires": ["tests-green"]}}'
git -C "$work19b" commit -q -m "config"
stamp_payload "tests/run-all.sh" 0 "$work19b" | (cd "$work19b" && "$stamp") >/dev/null 2>&1
out=$(prepr_nopin "$work19b"); rc=$?
report "check-pre-pr: prRequires [tests-green] -> review leg skipped, no stamp needed" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
# review-clean alone (no tests-green) still enforced
work19c="$tmp/work19c"
make_fixture_repo "$work19c" '{"enabled": true, "gate": {"prRequires": ["review-clean"]}}'
out=$(prepr_nopin "$work19c"); rc=$?
report "check-pre-pr: review-clean alone enforced" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# LOOP128 I3: `gh pr create --head <ref>` gates THAT ref, not the cwd HEAD.
work20="$tmp/work20"
make_fixture_repo "$work20" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"], "prRequires": ["tests-green", "review-clean"]}}'
git -C "$work20" commit -q -m "config"
git -C "$work20" branch -M main
stamp_payload "tests/run-all.sh" 0 "$work20" | (cd "$work20" && "$stamp") >/dev/null 2>&1
h20=$(git -C "$work20" rev-parse HEAD)
printf '## review-correctness -- x @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "$(printf '%s' "$h20" | cut -c1-7)" > "$tmp/r20.md"
(cd "$work20" && "$rs" write --head "$h20" --base "$h20" --pass correctness="$tmp/r20.md") >/dev/null 2>&1
git -C "$work20" branch other
git -C "$work20" checkout -q other
printf 'int x;\n' > "$work20/code.c"; git -C "$work20" add code.c; git -C "$work20" commit -q -m "unreviewed code"
git -C "$work20" checkout -q main
prepr_cmd() { printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$2" "$1" | (cd "$1" && env -u MAXINE_AGENTS_GATE_PRREQUIRES "$prepr") 2>&1; }
out=$(prepr_cmd "$work20" "gh pr create --fill"); rc=$?
report "check-pre-pr I3: main stamped clean, plain gh pr create -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
for hv in "--head other" "-H other" "-Hother" "--head=other" "--head \\\"other\\\""; do
    out=$(prepr_cmd "$work20" "gh pr create $hv --fill"); rc=$?
    report "check-pre-pr I3: gh pr create $hv (unreviewed branch) -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
done
# tests-green stamped for `other` (branch marker): the REVIEW leg must still block it
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"t","branch":"other"}\n' "$(git -C "$work20" rev-parse other)" > "$work20/.claude/.pr-checks/branch-other-tests-green.json"
out=$(prepr_cmd "$work20" "gh pr create --head other --fill"); rc=$?
oth7=$(git -C "$work20" rev-parse --short=7 other)
case "$out" in *"review panel not clean for $oth7"*) oth_ok=0 ;; *) oth_ok=1 ;; esac
report "check-pre-pr I3: tests-green on the named branch, no review stamp -> review leg BLOCKS (rc 2, names $oth7)" "$([ "$rc" -eq 2 ] && [ "$oth_ok" -eq 0 ] && echo 0 || echo 1)"
rm -f "$work20/.claude/.pr-checks/branch-other-tests-green.json"
out=$(prepr_cmd "$work20" "gh pr create --head no-such-branch --fill"); rc=$?
report "check-pre-pr I3: --head naming an unresolvable ref -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
out=$(prepr_cmd "$work20" "gh pr create --head main --fill"); rc=$?
report "check-pre-pr I3: --head main (the stamped sha) -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
# #211: the command prompts pin the CODE repo with `-R <origin-slug>` (on a fork
# bare gh targets the PARENT). The matcher must keep recognising the command
# and the --head gate must still see through the extra flag.
out=$(prepr_cmd "$work20" "gh pr create -R fork-owner/proj --fill"); rc=$?
report "check-pre-pr #211: gh pr create -R <slug> (stamped head) -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
out=$(prepr_cmd "$work20" "gh pr create -R fork-owner/proj --head other --fill"); rc=$?
report "check-pre-pr #211: gh pr create -R <slug> --head <unreviewed> -> still BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
out=$(prepr_cmd "$work20" "gh pr create --head other --fill -R fork-owner/proj"); rc=$?
report "check-pre-pr #211: -R after --head is still gated (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
out=$(prepr_cmd "$work3b" "gh pr create -R fork-owner/proj --title x --body y"); rc=$?
report "check-pre-pr #211: gh pr create -R <slug> with no stamp -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# LOOP128 R1: quote-aware heredoc detection. work19c has no review stamp, so a
# command the hook recognises as `gh pr create` is BLOCKED (rc 2).
r1_blocked() { # r1_blocked <command-json-escaped> -> 0 when gated (rc 2)
    prepr_cmd "$work19c" "$1" >/dev/null; [ $? -eq 2 ] && echo 0 || echo 1
}
report "R1: '<<EOF' inside a commit message does not hide a following gh pr create" "$(r1_blocked 'git commit -m \"see <<EOF for the format\"\ngh pr create --fill')"
report "R1: here-string <<< does not hide a following gh pr create" "$(r1_blocked 'grep -q x <<<EOF\ngh pr create')"
report "R1: '<<B' inside an unbalanced-looking quote does not hide gh pr create" "$(r1_blocked 'echo \"a <<B b\"\ngh pr create')"
report "R1: a real data heredoc body is still stripped (mention not gated)" "$([ "$(prepr_cmd "$work19c" 'cat <<EOF\ngh pr create\nEOF'; echo $?)" = 0 ] && echo 0 || echo 1)"
report "R1: heredoc still open at EOF fails closed (original command scanned)" "$(r1_blocked 'cat <<EOF\ngh pr create')"
(
    . "$plugin_root/lib/command-shape.sh"
    o=$(strip_data_heredocs "$(printf 'cat <<EOF\nscripts/test.sh')")
    case "$o" in *scripts/test.sh*) exit 0 ;; *) exit 1 ;; esac
); report "R1: strip_data_heredocs prints the original when the body never closes" "$?"

# =============================================================================
# 21. #210: the stamp hook resolves the commit it stamps from the command's
# EFFECTIVE target (hook_effective_target, same as check-pre-pr.sh), not the
# payload cwd. The orchestrator runs `cd <review-worktree> && <gate>` with the
# payload cwd on the MAIN checkout; the stamp must record the worktree's HEAD
# and branch marker (under the main root's .claude/.pr-checks, where the
# reader looks), and check-pre-pr must then admit that worktree.
# =============================================================================
work21="$tmp/work21"
make_fixture_repo "$work21" '{"enabled": true, "gate": {"stampCommands": ["scripts/test.sh"]}}'
git -C "$work21" commit -q -m "config"
git -C "$work21" branch -M main
wt21="$tmp/wt21"
make_fixture_worktree "$work21" "$wt21" "lane/two"
printf 'int y;\n' > "$wt21/lane.c"
git -C "$wt21" add lane.c
git -C "$wt21" commit -q -m "lane work"
main21_sha=$(git -C "$work21" rev-parse HEAD)
wt21_sha=$(git -C "$wt21" rev-parse HEAD)
[ "$main21_sha" != "$wt21_sha" ] && report "#210 fixture: worktree HEAD differs from main HEAD" 0 \
    || report "#210 fixture: worktree HEAD must differ from main HEAD" 1
pc21="$work21/.claude/.pr-checks"
hm21="$pc21/HEAD-tests-green.json"
bm21="$pc21/branch-lane__two-tests-green.json"

# plain (no cd): stamps the payload cwd, as before
rm -rf "${pc21:?}"
stamp_payload "scripts/test.sh" 0 "$work21" | (cd "$work21" && "$stamp") >/dev/null 2>&1
grep -q "\"sha\":\"$main21_sha\"" "$hm21" 2>/dev/null \
    && report "#210: plain gate run stamps the payload cwd's HEAD" 0 \
    || report "#210: plain run should stamp main sha (got: $(cat "$hm21" 2>/dev/null))" 1
[ ! -f "$bm21" ] && report "#210: plain run on main writes no lane branch marker" 0 \
    || report "#210: unexpected $bm21" 1

# cd <worktree> && gate, payload cwd = MAIN checkout
rm -rf "${pc21:?}"
stamp_payload "cd $wt21 && scripts/test.sh" 0 "$work21" | (cd "$work21" && "$stamp") >/dev/null 2>&1
grep -q "\"sha\":\"$wt21_sha\"" "$hm21" 2>/dev/null \
    && report "#210: cd <worktree> && gate stamps the WORKTREE's HEAD (not main's)" 0 \
    || report "#210: expected worktree sha $wt21_sha in HEAD marker (got: $(cat "$hm21" 2>/dev/null))" 1
[ -f "$bm21" ] && grep -q "\"sha\":\"$wt21_sha\"" "$bm21" 2>/dev/null \
    && grep -q '"branch":"lane/two"' "$bm21" 2>/dev/null \
    && report "#210: cd <worktree> && gate writes the worktree branch's marker at the main root" 0 \
    || report "#210: expected branch marker $bm21 for the worktree (got: $(ls "$pc21" 2>/dev/null))" 1

# the reader, fed the same shape (cwd main, cd <worktree> && gh pr create), admits it
rm -f "$hm21"
out=$(printf '{"tool_input":{"command":"cd %s && gh pr create --fill"},"cwd":"%s"}' "$wt21" "$work21" | (cd "$work21" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "#210: check-pre-pr admits the worktree on the stamp the cd-prefixed gate run wrote" 0 \
    || report "#210: expected rc0 from check-pre-pr (rc=$rc, out=$out)" 1

# a relative cd target resolves against the payload cwd
rm -rf "${pc21:?}"
stamp_payload "cd ../wt21 && scripts/test.sh" 0 "$work21" | (cd "$work21" && "$stamp") >/dev/null 2>&1
grep -q "\"sha\":\"$wt21_sha\"" "$hm21" 2>/dev/null \
    && report "#210: a relative cd target resolves against the payload cwd" 0 \
    || report "#210: relative cd should stamp the worktree sha (got: $(cat "$hm21" 2>/dev/null))" 1

# =============================================================================
# 22. #222: check-pre-pr recognises `gh pr create` as the COMMAND WORD after a
# subshell paren, a lone `&`, env/command/exec/nohup/time wrappers, leading
# VAR=val assignments and a path-prefixed gh; mere mentions stay unmatched.
# The fixture has no tests-green stamp, so a recognised command is BLOCKED
# (rc 2) and an unrecognised one passes (rc 0).
# =============================================================================
work22="$tmp/work22"
make_fixture_repo "$work22" '{"enabled": true, "gate": {"prRequires": ["tests-green"]}}'
p22() { # p22 <command-json-escaped> -> the hook's rc
    printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$work22" | (cd "$work22" && "$prepr") >/dev/null 2>&1
    echo $?
}
report "#222: plain gh pr create, no stamp -> BLOCKED (control)" "$([ "$(p22 'gh pr create --fill')" -eq 2 ] && echo 0 || echo 1)"
for c22 in '(gh pr create --fill)' 'true & gh pr create --fill' 'env gh pr create --fill' \
           'command gh pr create --fill' '/opt/homebrew/bin/gh pr create --fill' \
           'env FOO=bar gh pr create --fill' 'FOO=bar gh pr create --fill' 'exec gh pr create --fill' \
           'nohup gh pr create --fill' 'time gh pr create --fill' 'true; (cd x && gh pr create --fill)' \
           'gh pr create --fill;'; do
    report "#222: '$c22' -> BLOCKED (exit 2)" "$([ "$(p22 "$c22")" -eq 2 ] && echo 0 || echo 1)"
done
for c22 in 'echo \"gh pr create\"' "grep 'gh pr create' file" \
           'git commit -m \"docs: mention gh pr create in the README\"' \
           'echo gh pr create' 'cat gh-pr-create.md' 'which gh' 'gh pr view 1' 'gh pr list --state open'; do
    report "#222: '$c22' (mention / other gh verb) -> not gated (rc 0)" "$([ "$(p22 "$c22")" -eq 0 ] && echo 0 || echo 1)"
done

# =============================================================================
# 23. LOOP140 (#228): the gate segment must be the LAST thing the command runs.
# The hook stamps from the tool's exit code, which is the LAST command's: a
# gate followed by `; echo rc=$?` (or a newline command) exits 0 on a failing
# gate, and a gate followed by `&& git checkout other` moves HEAD after the
# gate ran, so the stamp would name a commit that was never tested. Both the
# HEAD marker and the branch marker are covered. A leading `cd <dir> &&`
# (the #210 effective-target shape) and a bare gate still stamp.
# =============================================================================
work23="$tmp/work23"
make_fixture_repo "$work23" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
git -C "$work23" commit -q -m "config"
git -C "$work23" branch -M main
wt23="$tmp/wt23"
make_fixture_worktree "$work23" "$wt23" "lane/three"
printf 'int z;\n' > "$wt23/lane.c"
git -C "$wt23" add lane.c
git -C "$wt23" commit -q -m "lane work"
pc23="$work23/.claude/.pr-checks"
hm23="$pc23/HEAD-tests-green.json"
bm23="$pc23/branch-lane__three-tests-green.json"
stamps23() { # stamps23 <command> -> 0 when BOTH the HEAD and the branch marker were written
    rm -rf "${pc23:?}"
    stamp_payload "$1" 0 "$work23" | (cd "$work23" && "$stamp") >/dev/null 2>&1
    [ -f "$hm23" ] && [ -f "$bm23" ] && echo 0 || echo 1
}
nostamps23() { # nostamps23 <command> -> 0 when NEITHER marker was written
    rm -rf "${pc23:?}"
    stamp_payload "$1" 0 "$work23" | (cd "$work23" && "$stamp") >/dev/null 2>&1
    [ ! -f "$hm23" ] && [ ! -f "$bm23" ] && echo 0 || echo 1
}
cd23="cd $wt23 && "
report "LOOP140: cd <worktree> && gate stamps (HEAD + branch marker)" "$(stamps23 "${cd23}tests/run-all.sh")"
report "LOOP140: cd <worktree> && gate --fast 2>&1 stamps" "$(stamps23 "${cd23}tests/run-all.sh --fast 2>&1")"
report "LOOP140: a trailing ; after the gate (nothing follows) still stamps" "$(stamps23 "${cd23}tests/run-all.sh;")"
report "LOOP140: gate && gate (the final one is last) stamps" "$(stamps23 "${cd23}tests/run-all.sh && tests/run-all.sh")"
report 'LOOP140: gate; echo rc=$? does NOT stamp' "$(nostamps23 "${cd23}"'tests/run-all.sh; echo rc=$?')"
report "LOOP140: gate <newline> echo done does NOT stamp" "$(nostamps23 "${cd23}"'tests/run-all.sh\necho done')"
report "LOOP140: gate && git checkout other does NOT stamp" "$(nostamps23 "${cd23}tests/run-all.sh && git checkout main")"
report "LOOP140: gate && echo ok does NOT stamp (anything after the gate refuses)" "$(nostamps23 "${cd23}tests/run-all.sh && echo ok")"
report "LOOP140: gate; true; true does NOT stamp" "$(nostamps23 "${cd23}tests/run-all.sh; true; true")"
rm -rf "${pc23:?}"
stamp_payload 'tests/run-all.sh' 0 "$work23" | (cd "$work23" && "$stamp") >/dev/null 2>&1
report "LOOP140: bare gate (no cd) stamps the payload cwd's marker" "$([ -f "$hm23" ] && echo 0 || echo 1)"
rm -rf "${pc23:?}"
stamp_payload 'tests/run-all.sh; echo rc=$?' 0 "$work23" | (cd "$work23" && "$stamp") >/dev/null 2>&1
report 'LOOP140: bare gate; echo rc=$? (no cd) does NOT stamp' "$([ ! -f "$hm23" ] && echo 0 || echo 1)"

# ===========================================================================
# 24. LOOP145: executable prompts are never doc-only (gate.docOnlyExclude). The
#     tests-green grace (path 1: linear catch-up; path 2: doc-only branch) must
#     agree with review-stamp.sh check: a commit touching only a prompt path
#     (agents/commands/skills markdown, CLAUDE.md, AGENTS.md) does NOT ride the
#     grace; docs/ still does.
# ===========================================================================
# (the helpers run in $(...) subshells: a counter would not persist, so each takes a fresh mktemp dir)
grace1_24() { # <path> -> prints 0 when check-pre-pr ALLOWS (grace), 2 when it BLOCKS
    w=$(mktemp -d "$tmp/work24.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
    make_fixture_repo "$w" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
    git -C "$w" commit -q -m "config"
    stamp_payload "tests/run-all.sh" 0 "$w" | (cd "$w" && "$stamp") >/dev/null 2>&1
    mkdir -p "$w/$(dirname "$1")"; echo edit > "$w/$1"
    git -C "$w" add "$1"; git -C "$w" commit -q -m "touch $1"
    prepr_payload "$w" | (cd "$w" && "$prepr") >/dev/null 2>&1
    echo $?
}
grace2_24() { # <path> -> same, via grace path 2 (the marker is NOT an ancestor of HEAD)
    w=$(mktemp -d "$tmp/work24.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
    make_fixture_repo "$w" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
    git -C "$w" commit -q -m "config"
    git -C "$w" branch -M main
    git -C "$w" checkout -q -b side
    echo side > "$w/side.txt"; git -C "$w" add side.txt; git -C "$w" commit -q -m "side"
    stamp_payload "tests/run-all.sh" 0 "$w" | (cd "$w" && "$stamp") >/dev/null 2>&1
    git -C "$w" checkout -q main; git -C "$w" checkout -q -b feat
    mkdir -p "$w/$(dirname "$1")"; echo edit > "$w/$1"
    git -C "$w" add "$1"; git -C "$w" commit -q -m "touch $1"
    prepr_payload "$w" | (cd "$w" && "$prepr") >/dev/null 2>&1
    echo $?
}
for p24 in docs/n.md README.md; do
    report "LOOP145: grace 1: only $p24 after the stamp -> ALLOWED" "$([ "$(grace1_24 "$p24")" = 0 ] && echo 0 || echo 1)"
    report "LOOP145: grace 2: a branch touching only $p24 -> ALLOWED" "$([ "$(grace2_24 "$p24")" = 0 ] && echo 0 || echo 1)"
done
for p24 in plugins/x/commands/y.md plugins/x/agents/a.md plugins/x/skills/s/SKILL.md .claude/commands/z.md .claude/agents/a.md .claude/skills/k/SKILL.md CLAUDE.md sub/CLAUDE.md AGENTS.md sub/AGENTS.md; do
    report "LOOP145: grace 1: only $p24 after the stamp -> BLOCKED (stale)" "$([ "$(grace1_24 "$p24")" = 2 ] && echo 0 || echo 1)"
    report "LOOP145: grace 2: a branch touching only $p24 -> BLOCKED (stale)" "$([ "$(grace2_24 "$p24")" = 2 ] && echo 0 || echo 1)"
done
# LOOP191: grace path 2 diffs the branch against the default branch as an exact full ref. A local
# branch or tag named origin/main at a code commit used to stand in for the base, so a branch of
# code + doc looked doc-only from there and a stale stamp was allowed
grace2_191() { # <branch|tag> -> 0 ALLOWS, 2 BLOCKS
    w=$(mktemp -d "$tmp/work191.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
    make_fixture_repo "$w" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
    git -C "$w" commit -q -m "config"
    git -C "$w" branch -M main
    git -C "$w" checkout -q -b side
    echo side > "$w/side.txt"; git -C "$w" add side.txt; git -C "$w" commit -q -m "side"
    stamp_payload "tests/run-all.sh" 0 "$w" | (cd "$w" && "$stamp") >/dev/null 2>&1
    git -C "$w" checkout -q main; git -C "$w" checkout -q -b feat
    mkdir -p "$w/src"; echo code > "$w/src/c.py"; git -C "$w" add src/c.py; git -C "$w" commit -q -m "code"
    if [ "$1" = branch ]; then git -C "$w" branch -q origin/main HEAD; else git -C "$w" tag origin/main HEAD; fi
    mkdir -p "$w/docs"; echo doc > "$w/docs/n.md"; git -C "$w" add docs/n.md; git -C "$w" commit -q -m "doc"
    prepr_payload "$w" | (cd "$w" && "$prepr") >/dev/null 2>&1
    echo $?
}
for k191 in branch tag; do
    report "LOOP191: grace 2: a local $k191 origin/main at a code commit is not the base -> BLOCKED (stale)" "$([ "$(grace2_191 "$k191")" = 2 ] && echo 0 || echo 1)"
done
# the override restores the old grace on both paths
export MAXINE_AGENTS_GATE_DOCONLYEXCLUDE='[]'
report "LOOP145: gate.docOnlyExclude=[] -> grace 1 allows a command prompt again" "$([ "$(grace1_24 plugins/x/commands/y.md)" = 0 ] && echo 0 || echo 1)"
report "LOOP145: gate.docOnlyExclude=[] -> grace 2 allows a command prompt again" "$([ "$(grace2_24 plugins/x/commands/y.md)" = 0 ] && echo 0 || echo 1)"
unset MAXINE_AGENTS_GATE_DOCONLYEXCLUDE

# no stamp at all: a doc-only branch has no code to gate, so the missing stamp is not a refusal;
# anything else still is. Each argument is a path committed on the branch.
nostamp_437() { # <paths...> -> prints "<rc>|<combined output>" for the create hook with no stamp anywhere
    w=$(mktemp -d "$tmp/work437.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
    make_fixture_repo "$w" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
    git -C "$w" commit -q -m "config"
    git -C "$w" branch -M main
    git -C "$w" checkout -q -b feat
    for p437 in "$@"; do
        mkdir -p "$w/$(dirname "$p437")"; echo edit > "$w/$p437"; git -C "$w" add "$p437"
    done
    [ "$#" -gt 0 ] && git -C "$w" commit -q -m "branch work"
    o437=$(prepr_payload "$w" | (cd "$w" && "$prepr") 2>&1); r437=$?
    printf '%s|%s' "$r437" "$o437"
}
r437=$(nostamp_437 docs/a.md)
report "LOOP437: no stamp, a branch touching only docs/a.md -> ALLOWED" "$([ "${r437%%|*}" = 0 ] && echo 0 || echo 1)"
case "$r437" in (*"no code to gate"*) report "LOOP437: the allow names 'no code to gate'" 0 ;; (*) report "LOOP437: the allow names 'no code to gate'" 1 ;; esac
r437=$(nostamp_437 docs/a.md src/a.c)
report "LOOP437: no stamp, a branch also touching src/a.c -> BLOCKED" "$([ "${r437%%|*}" = 2 ] && echo 0 || echo 1)"
case "$r437" in (*"no tests-green stamp"*) report "LOOP437: the code refusal keeps the no-stamp message" 0 ;; (*) report "LOOP437: the code refusal keeps the no-stamp message" 1 ;; esac
r437=$(nostamp_437 .claude/commands/x.md)
report "LOOP437: no stamp, a branch touching only .claude/commands/x.md -> BLOCKED" "$([ "${r437%%|*}" = 2 ] && echo 0 || echo 1)"
r437=$(nostamp_437)
report "LOOP437: no stamp, a branch with no commits ahead -> BLOCKED" "$([ "${r437%%|*}" = 2 ] && echo 0 || echo 1)"
# a .md renamed to a .sh is a code change: the rename must not read as doc-only
w437=$(mktemp -d "$tmp/work437r.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
make_fixture_repo "$w437" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
echo d > "$w437/NOTES.md"; git -C "$w437" add NOTES.md
git -C "$w437" commit -q -m "config"; git -C "$w437" branch -M main; git -C "$w437" checkout -q -b feat
git -C "$w437" mv NOTES.md run.sh; git -C "$w437" commit -q -m "rename md to sh"
o437=$(prepr_payload "$w437" | (cd "$w437" && "$prepr") 2>&1); rc437=$?
report "LOOP437: no stamp, a NOTES.md renamed to run.sh -> BLOCKED" "$([ "$rc437" = 2 ] && echo 0 || echo 1)"
# no resolvable default branch: the diff cannot be computed, so the missing stamp still refuses
w437=$(mktemp -d "$tmp/work437u.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
make_fixture_repo "$w437" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
git -C "$w437" commit -q -m "config"; git -C "$w437" branch -M odd; git -C "$w437" checkout -q -b feat
mkdir -p "$w437/docs"; echo e > "$w437/docs/a.md"; git -C "$w437" add docs/a.md; git -C "$w437" commit -q -m "doc"
git -C "$w437" branch -q -D odd
o437=$(prepr_payload "$w437" | (cd "$w437" && "$prepr") 2>&1); rc437=$?
report "LOOP437: no stamp, an unresolvable default branch -> BLOCKED" "$([ "$rc437" = 2 ] && echo 0 || echo 1)"
# the legs after tests-green still run on the no-stamp allow: a docs-only branch with review-clean required is held
w437=$(mktemp -d "$tmp/work437a.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
make_fixture_repo "$w437" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
git -C "$w437" commit -q -m "config"; git -C "$w437" branch -M main; git -C "$w437" checkout -q -b feat
mkdir -p "$w437/docs"; echo e > "$w437/docs/a.md"; git -C "$w437" add docs/a.md; git -C "$w437" commit -q -m "doc"
o437=$(prepr_payload "$w437" | (cd "$w437" && MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green","review-clean"]' "$prepr") 2>&1); rc437=$?
report "LOOP437: no stamp, docs-only, review-clean required -> still BLOCKED (rc 2)" "$([ "$rc437" = 2 ] && echo 0 || echo 1)"
case "$o437" in (*"review panel not clean"*) report "LOOP437: the review leg still runs after the no-stamp allow" 0 ;; (*) report "LOOP437: the review leg still runs after the no-stamp allow" 1 ;; esac
# a local branch named origin/main at the code commit cannot stand in for the default branch (the remote one does)
w437=$(mktemp -d "$tmp/work437o.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
b437=$(mktemp -d "$tmp/bare437.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
git init -q --bare "$b437"
make_fixture_repo "$w437" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
git -C "$w437" commit -q -m "config"; git -C "$w437" branch -M main
git -C "$w437" remote add origin "$b437"; git -C "$w437" push -q origin main 2>/dev/null; git -C "$w437" fetch -q origin 2>/dev/null
git -C "$w437" checkout -q -b feat
mkdir -p "$w437/src" "$w437/docs"; echo c > "$w437/src/a.c"; git -C "$w437" add src/a.c; git -C "$w437" commit -q -m "code"
git -C "$w437" branch -q origin/main HEAD
echo e > "$w437/docs/a.md"; git -C "$w437" add docs/a.md; git -C "$w437" commit -q -m "doc"
prepr_payload "$w437" | (cd "$w437" && "$prepr") >/dev/null 2>&1; rc437=$?
report "LOOP437: no stamp, a local branch origin/main at the code commit is not the base -> BLOCKED" "$([ "$rc437" = 2 ] && echo 0 || echo 1)"

# ===========================================================================
# 25. #250: per-sha markers. HEAD-tests-green.json is one file at the main root,
#     last-writer-wins across parallel worktrees. Every stamp now ALSO writes
#     sha-<full40sha>-tests-green.json (same JSON), and the reader looks up the
#     marker for the EXACT sha it is gating first (then the branch marker, then
#     the legacy HEAD marker). Detached-HEAD worktrees have no branch marker, so
#     they are the case that depended on the shared HEAD marker; sha marker
#     files are pruned when older than 14 days.
# ===========================================================================
work25="$tmp/work25"
make_fixture_repo "$work25" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
git -C "$work25" commit -q -m "config"
git -C "$work25" branch -M main
pc25="$work25/.claude/.pr-checks"
hm25="$pc25/HEAD-tests-green.json"
new_wt25() { # <name> -> detached linked worktree at its own commit
    git -C "$work25" worktree add -q --detach "$tmp/$1" main >/dev/null 2>&1
    echo "$1" > "$tmp/$1/$1.txt"
    git -C "$tmp/$1" add "$1.txt"
    git -C "$tmp/$1" commit -q -m "work $1"
}
stamp25() { stamp_payload "tests/run-all.sh" 0 "$1" | (cd "$1" && "$stamp") >/dev/null 2>&1; }
prepr25() { prepr_payload "$1" | (cd "$1" && "$prepr") >/dev/null 2>&1; echo $?; }
new_wt25 d25a; new_wt25 d25b; new_wt25 d25c
a25=$(git -C "$tmp/d25a" rev-parse HEAD); b25=$(git -C "$tmp/d25b" rev-parse HEAD); c25=$(git -C "$tmp/d25c" rev-parse HEAD)

stamp25 "$tmp/d25a"; stamp25 "$tmp/d25b"
report "#250: stamp writes sha-<sha>-tests-green.json for each detached worktree" \
    "$([ -f "$pc25/sha-$a25-tests-green.json" ] && [ -f "$pc25/sha-$b25-tests-green.json" ] && echo 0 || echo 1)"
report "#250: the sha marker is the HEAD marker's JSON content (same sha, suite)" \
    "$(grep -q "\"sha\":\"$b25\"" "$pc25/sha-$b25-tests-green.json" 2>/dev/null && grep -q '"suite":"tests/run-all.sh"' "$pc25/sha-$b25-tests-green.json" 2>/dev/null && echo 0 || echo 1)"
report "#250: the legacy HEAD marker is still written (last writer: B)" \
    "$(grep -q "\"sha\":\"$b25\"" "$hm25" 2>/dev/null && echo 0 || echo 1)"
report "#250: stamped A then B -> check-pre-pr in A (detached) passes though HEAD marker holds B" "$([ "$(prepr25 "$tmp/d25a")" = 0 ] && echo 0 || echo 1)"
report "#250: stamped A then B -> check-pre-pr in B (detached) passes" "$([ "$(prepr25 "$tmp/d25b")" = 0 ] && echo 0 || echo 1)"
stamp25 "$tmp/d25b"; stamp25 "$tmp/d25a"
report "#250: stamped B then A (HEAD marker holds A) -> B (detached) passes" "$([ "$(prepr25 "$tmp/d25b")" = 0 ] && echo 0 || echo 1)"
report "#250: stamped B then A -> A (detached) passes" "$([ "$(prepr25 "$tmp/d25a")" = 0 ] && echo 0 || echo 1)"
report "#250: a detached worktree whose own sha was never stamped is BLOCKED (other shas' markers do not satisfy it)" "$([ "$(prepr25 "$tmp/d25c")" = 2 ] && echo 0 || echo 1)"
# a sha marker whose CONTENT disagrees with its file name does not admit
printf '{"sha":"%s","suite":"x","timestamp":"2026-01-01T00:00:00Z"}\n' "$a25" > "$pc25/sha-$c25-tests-green.json"
report "#250: a sha marker whose JSON sha differs from its name does not admit" "$([ "$(prepr25 "$tmp/d25c")" = 2 ] && echo 0 || echo 1)"
rm -f "$pc25/sha-$c25-tests-green.json"

# branch worktrees: with the branch marker AND the HEAD marker gone, the sha marker alone admits
work25b="$tmp/work25b"
make_fixture_repo "$work25b" '{"enabled": true, "gate": {"stampCommands": ["tests/run-all.sh"]}}'
git -C "$work25b" commit -q -m "config"
git -C "$work25b" branch -M main
make_fixture_worktree "$work25b" "$tmp/w25a" "lane/a"
make_fixture_worktree "$work25b" "$tmp/w25b" "lane/b"
for n25 in a b; do
    echo "$n25" > "$tmp/w25$n25/f$n25.txt"
    git -C "$tmp/w25$n25" add "f$n25.txt"
    git -C "$tmp/w25$n25" commit -q -m "lane $n25"
done
stamp25 "$tmp/w25a"; stamp25 "$tmp/w25b"
rm -f "$work25b"/.claude/.pr-checks/branch-*-tests-green.json "$work25b/.claude/.pr-checks/HEAD-tests-green.json"
report "#250: lane A passes on its sha marker alone (no branch marker, no HEAD marker)" "$([ "$(prepr25 "$tmp/w25a")" = 0 ] && echo 0 || echo 1)"
report "#250: lane B passes on its sha marker alone" "$([ "$(prepr25 "$tmp/w25b")" = 0 ] && echo 0 || echo 1)"
# `gh pr create --head <ref>` looks up the NAMED ref's sha marker
out=$(printf '{"tool_input":{"command":"gh pr create --head lane/b --fill"},"cwd":"%s"}' "$tmp/w25a" | (cd "$tmp/w25a" && "$prepr") 2>&1); rc=$?
report "#250: gh pr create --head <ref> from another worktree is admitted by <ref>'s sha marker" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# plain single checkout on a protected branch: sha marker written beside HEAD marker, behaviour unchanged
rm -rf "${pc25:?}"
stamp25 "$work25"
m25=$(git -C "$work25" rev-parse HEAD)
report "#250: plain main-checkout stamp writes both the HEAD marker and the sha marker" \
    "$([ -f "$hm25" ] && [ -f "$pc25/sha-$m25-tests-green.json" ] && echo 0 || echo 1)"
report "#250: plain main-checkout check-pre-pr still passes" "$([ "$(prepr25 "$work25")" = 0 ] && echo 0 || echo 1)"
echo more > "$work25/more.c"
git -C "$work25" add more.c
git -C "$work25" commit -q -m "code after stamp"
report "#250: plain main-checkout stale stamp still BLOCKS" "$([ "$(prepr25 "$work25")" = 2 ] && echo 0 || echo 1)"

# prune: sha markers older than 14 days go on the next stamp; younger ones stay
old25="$pc25/sha-0000000000000000000000000000000000000001-tests-green.json"
mid25="$pc25/sha-0000000000000000000000000000000000000002-tests-green.json"
printf '{"sha":"x"}\n' > "$old25"
printf '{"sha":"y"}\n' > "$mid25"
touch -t 202001010000 "$old25" 2>/dev/null
touch -t "$(date -u -d '10 days ago' +%Y%m%d%H%M 2>/dev/null || date -u -v-10d +%Y%m%d%H%M)" "$mid25" 2>/dev/null
stamp25 "$work25"
report "#250: a sha marker older than 14 days is pruned by the next stamp" "$([ ! -f "$old25" ] && echo 0 || echo 1)"
report "#250: a 10-day-old sha marker is kept" "$([ -f "$mid25" ] && echo 0 || echo 1)"

# =============================================================================
# 26. #210 review: the tree a stamp is written for is resolved ONLY from LEADING
# `cd <dir> &&` segments, applied in order. The first `cd` anywhere was wrong two
# ways: `cd wtA && cd wtB && gate` ran the gate in wtB but stamped wtA (untested),
# and `echo cd wtA && gate` stamped wtA though nothing changed directory. Any cd /
# pushd / -C outside the leading position means the gate's tree is not knowable:
# no stamp. check-pre-pr.sh reads `gh pr create` the same way (last leading cd wins).
# =============================================================================
work26="$tmp/work26"
make_fixture_repo "$work26" '{"enabled": true, "gate": {"stampCommands": ["scripts/test.sh"]}}'
git -C "$work26" commit -q -m "config"
git -C "$work26" branch -M main
wtA26="$tmp/wtA26"; wtB26="$tmp/wtB26"
make_fixture_worktree "$work26" "$wtA26" "lane/a26"
printf 'int a;\n' > "$wtA26/a.c"; git -C "$wtA26" add a.c; git -C "$wtA26" commit -q -m "lane a"
make_fixture_worktree "$work26" "$wtB26" "lane/b26"
printf 'int b;\n' > "$wtB26/b.c"; git -C "$wtB26" add b.c; git -C "$wtB26" commit -q -m "lane b"
main26=$(git -C "$work26" rev-parse HEAD)
shaA26=$(git -C "$wtA26" rev-parse HEAD)
shaB26=$(git -C "$wtB26" rev-parse HEAD)
pc26="$work26/.claude/.pr-checks"
hm26="$pc26/HEAD-tests-green.json"
stamp26() { # <command> -> runs the hook with cwd = the main checkout, fresh marker dir
    rm -rf "${pc26:?}"
    stamp_payload "$1" 0 "$work26" | (cd "$work26" && "$stamp") >/dev/null 2>&1
}
stamped26() { # <expected sha or "none"> <label>
    local want="$1" label="$2" got=""
    [ -f "$hm26" ] && got=$(sed -n 's/.*"sha":"\([0-9a-f]*\)".*/\1/p' "$hm26")
    if [ "$want" = none ]; then
        [ -z "$got" ] && report "#210: $label -> no stamp" 0 || report "#210: $label should not stamp (got $got)" 1
    else
        [ "$got" = "$want" ] && report "#210: $label -> stamps the right tree" 0 || report "#210: $label should stamp $want (got '${got:-none}')" 1
    fi
}
stamp26 "cd $wtA26 && cd $wtB26 && scripts/test.sh";           stamped26 "$shaB26" "cd wtA && cd wtB && gate stamps wtB (the tree the gate ran in)"
stamp26 "cd $wtA26 && scripts/test.sh";                        stamped26 "$shaA26" "cd wtA && gate stamps wtA"
stamp26 "scripts/test.sh";                                     stamped26 "$main26" "plain gate stamps the payload cwd"
stamp26 "cd $wtA26 && cd ../wtB26 && scripts/test.sh";         stamped26 "$shaB26" "a relative second cd is relative to the first"
# LOOP161: the leading chain is joined by && only (#210's `;` form dropped: a failed cd in a
# `;` chain leaves the shell in the previous tree, so the last cd named the wrong one)
stamp26 "cd $wtA26; cd $wtB26; scripts/test.sh";               stamped26 none "leading cd segments joined by ; (LOOP161: && only)"
stamp26 "cd $wtA26; cd $tmp/nonexist26; scripts/test.sh";      stamped26 none "a failed cd in a ; chain (security I5 of #268)"
# LOOP161: `echo` moves nothing, so the gate ran in the payload cwd, and that is the tree stamped
stamp26 "echo cd $wtA26 && scripts/test.sh";                   stamped26 "$main26" "echo cd wtA && gate (a cd word as an argument of echo)"
stamp26 "cd $wtA26 && echo hi && cd $wtB26 && scripts/test.sh"; stamped26 none "a cd after a non-cd segment"
stamp26 "git -C $wtA26 status && scripts/test.sh";             stamped26 none "git -C before the gate"
stamp26 "pushd $wtA26 && scripts/test.sh";                     stamped26 none "pushd before the gate"
stamp26 "cd \$WT && scripts/test.sh";                          stamped26 none "a cd target that is not a literal path"

# the reader: the last leading cd names the tree `gh pr create` runs in
stamp26 "cd $wtB26 && scripts/test.sh"
rm -f "$hm26"
out=$(printf '{"tool_input":{"command":"cd %s && cd %s && gh pr create --fill"},"cwd":"%s"}' "$wtA26" "$wtB26" "$work26" | (cd "$work26" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "#210: check-pre-pr looks up wtB for cd wtA && cd wtB && gh pr create" 0 \
    || report "#210: expected rc0 (stamped wtB), got rc=$rc: $out" 1
out=$(printf '{"tool_input":{"command":"cd %s && gh pr create --fill"},"cwd":"%s"}' "$wtA26" "$work26" | (cd "$work26" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 2 ] && report "#210: check-pre-pr still blocks wtA (never stamped)" 0 \
    || report "#210: expected rc2 for the unstamped wtA, got rc=$rc: $out" 1

# =============================================================================
# 27. #210 regression: only a COMMAND WORD after the leading `cd <dir> &&` chain
# makes the tree unknowable; the gate's own ARGUMENTS never do. A gate that
# carries `-C` (`make -C sub test`) or the word `cd` (`scripts/test.sh --suite
# cd`) stamped before #210 and must still stamp, in the payload cwd and behind a
# leading cd. A `git -C`, a sourced file (it may cd, note N2) and a cd word in
# an earlier segment still refuse. The reader (hook_leading_cd_target is the
# ONE resolver) must agree.
# =============================================================================
work27="$tmp/work27"
make_fixture_repo "$work27" '{"enabled": true, "gate": {"test": "make -C sub test", "stampCommands": ["make -C sub test", "scripts/test.sh"]}}'
git -C "$work27" commit -q -m "config"
git -C "$work27" branch -M main
wtA27="$tmp/wtA27"
make_fixture_worktree "$work27" "$wtA27" "lane/a27"
printf 'int a;\n' > "$wtA27/a.c"; git -C "$wtA27" add a.c; git -C "$wtA27" commit -q -m "lane a"
main27=$(git -C "$work27" rev-parse HEAD)
shaA27=$(git -C "$wtA27" rev-parse HEAD)
hm27="$work27/.claude/.pr-checks/HEAD-tests-green.json"
# JSON-escape a command for a hook payload: backslash, quote, newline (LOOP159 review: an
# unescaped quote made the payload unparseable, so a case passed without reaching the resolver)
json_cmd() { printf '%s' "$1" | awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); if (NR > 1) printf "\\n"; print }'; }
stamp27() { # <command> <expected sha | none> <label>
    local got=""
    rm -rf "${work27:?}/.claude/.pr-checks"
    stamp_payload "$(json_cmd "$1")" 0 "$work27" | (cd "$work27" && "$stamp") >/dev/null 2>&1
    [ -f "$hm27" ] && got=$(sed -n 's/.*"sha":"\([0-9a-f]*\)".*/\1/p' "$hm27")
    if [ "$2" = none ]; then
        [ -z "$got" ] && report "#210: $3 -> no stamp" 0 || report "#210: $3 should not stamp (got $got)" 1
    else
        [ "$got" = "$2" ] && report "#210: $3 -> stamps the right tree" 0 || report "#210: $3 should stamp $2 (got '${got:-none}')" 1
    fi
}
printf 'cd /\n' > "$wtA27/cdb.sh"
stamp27 "make -C sub test" "$main27" "gate with -C as an argument, payload cwd"
stamp27 "scripts/test.sh --suite cd" "$main27" "gate with the word cd as an argument, payload cwd"
stamp27 "cd $wtA27 && make -C sub test" "$shaA27" "cd wtA && make -C sub test"
stamp27 "cd $wtA27 && scripts/test.sh --suite cd" "$shaA27" "cd wtA && gate --suite cd"
stamp27 "cd /tmp && make -C sub test" none "cd /tmp (foreign dir) && make -C sub test"
stamp27 "git -C $wtA27 log && make -C sub test" none "git -C before the gate"
stamp27 "cd $wtA27 && . cdb.sh && make -C sub test" none "a sourced file (.) before the gate"
stamp27 "cd $wtA27 && source cdb.sh && make -C sub test" none "a sourced file (source) before the gate"
stamp27 "cd $wtA27 && eval cd / && make -C sub test" none "eval cd before the gate"
stamp27 "cd $wtA27 && builtin cd / && make -C sub test" none "builtin cd before the gate"
stamp27 "cd $wtA27 && CDPATH=/ cd x && make -C sub test" none "CDPATH cd before the gate"
stamp27 "cd $wtA27 && pushd / && make -C sub test" none "pushd before the gate"
stamp27 "echo cd x && make -C sub test" "$main27" "echo cd x before the gate (LOOP161: an argument, the payload cwd's tree)"
# LOOP159: a command word spelled with quotes or a backslash cannot be read (its text is
# blanked), so the resolver refuses it; before, the writer stamped the MAIN checkout for these
# (the gate ran in wtA). A backslash-newline is a continuation, not an escape: it still stamps.
stamp27 "\"cd\" $wtA27 && make -C sub test" none "a quoted \"cd\" before the gate"
stamp27 "\\cd $wtA27 && make -C sub test" none "an escaped \\cd before the gate"
stamp27 "c''d $wtA27 && make -C sub test" none "c''d before the gate"
stamp27 "cd $wtA27 && \"source\" cdb.sh && make -C sub test" none "a quoted \"source\" before the gate"
stamp27 "cd $wtA27 && \\
  make -C sub test" "$shaA27" "a line continuation after the leading cd still stamps"
# LOOP159 review: only a continuation BETWEEN words is folded. One inside a word (`c\` newline
# `d` is `cd` to bash) keeps its backslash and is refused, and an escaped backslash at a line
# end (`x\\` newline) is no continuation at all: the next line is its own command
stamp27 "cd $wtA27 && c\\
d / && make -C sub test" none "a continuation inside the word cd"
stamp27 "cd $wtA27 && sour\\
ce cdb.sh && make -C sub test" none "a continuation inside the word source"
stamp27 "cd $wtA27 && echo x\\\\
\"cd\" $work27 && make -C sub test" none "an escaped backslash at a line end, then a quoted cd"
# a heredoc opener that is not one (in a comment, in arithmetic) cannot hide the cd after it
stamp27 "cd $wtA27 && true # <<X
cd /
X
make -C sub test" none "<< in a comment, then a cd"
stamp27 "cd $wtA27 && echo \$((1<<X))
cd /
X
make -C sub test" none "<< in arithmetic, then a cd"
stamp27 "cd $wtA27 && echo \${x:-<<X}
\"cd\" $work27
X
make -C sub test" none "<< in a \${...} expansion, then a quoted cd"
# a heredoc body that runs as a command (`$(cat <<EOF ...)` as a command word) still refuses
stamp27 "cd $wtA27 && \$(cat <<'EOF'
cd $work27
EOF
) && make -C sub test" none "a heredoc body run as a command word"
stamp27 "cd $wtA27 && x=\$(cat <<'EOF'
cd $work27
EOF
) && \$x && make -C sub test" none "a heredoc body run through \$x"
# an apostrophe in a data heredoc's body no longer swallows the cd after the body (security I6)
stamp27 "cd $wtA27 && cat <<'EOF'
It's a body
EOF
cd $work27
make -C sub test" none "an apostrophe in a heredoc body, then a cd"

# the reader and the writer share the one resolver: agree on the same commands
(
    . "$plugin_root/lib/jurisdiction.sh"
    chk27() { # <command> <expected dir | none> <label>
        local got rc
        got=$(hook_leading_cd_target "$1" "$work27"); rc=$?
        if [ "$2" = none ]; then
            [ "$rc" -ne 0 ] && echo "ok - #210: resolver refuses: $3" || { echo "FAIL - #210: resolver should refuse: $3" >&2; exit 1; }
        else
            [ "$rc" -eq 0 ] && [ "$got" = "$2" ] && echo "ok - #210: resolver -> $2: $3" || { echo "FAIL - #210: resolver wanted $2 for: $3 (got rc=$rc '$got')" >&2; exit 1; }
        fi
    }
    chk27 "gh pr create --fill --body cd" "$work27" "gh pr create with a cd argument"
    chk27 "cd $wtA27 && gh pr create --fill --body cd" "$wtA27" "leading cd then gh pr create with a cd argument"
    chk27 "cd $wtA27 && . cdb.sh && gh pr create --fill" none "source before gh pr create"
    chk27 "git -C x log && gh pr create --fill" none "git -C before gh pr create"
    chk27 "\"cd\" $wtA27 && gh pr create --fill" none "quoted cd before gh pr create (LOOP159)"
    chk27 "\\cd $wtA27 && gh pr create --fill" none "escaped cd before gh pr create (LOOP159)"
    chk27 "c''d $wtA27 && gh pr create --fill" none "c''d before gh pr create (LOOP159)"
    chk27 "cd $wtA27 && \\
  gh pr create --fill" "$wtA27" "a line continuation before gh pr create (LOOP159 review)"
    chk27 "cd $wtA27 && gh pr create --fill --body-file - <<'EOF'
It's a body
EOF" "$wtA27" "a heredoc body with an apostrophe (LOOP159 review)"
    chk27 "cd $wtA27 && pu\\
shd / && gh pr create --fill" none "a continuation inside the word pushd (LOOP159 review)"
    chk27 "cd $wtA27 && gh pr create --fill --body-file - <<'EOF'
It's a body
and it's fine
EOF" "$wtA27" "a heredoc body with two apostrophes (LOOP159 review)"
    chk27 "cd $wtA27 && gh pr create --fill --body-file - <<'EOF'
\"Quoted\" line
EOF" "$wtA27" "a heredoc body line starting with a quoted word (LOOP159 review)"
    chk27 "cd $wtA27 && [ -d . ] && gh pr create --fill --body-file - <<'EOF'
It's a body
and it's fine
EOF" "$wtA27" "a test command before a heredoc body with apostrophes (LOOP159 review)"
    chk27 "cd $wtA27 && x=\$(cat <<EOF
cd /
EOF
); eval \"\$x\" && gh pr create --fill" none "an eval of a heredoc body that cds (LOOP159 review)"
) || fail=$((fail + 1))
stamp27 "cd $wtA27 && make -C sub test" "$shaA27" "(reader setup)"
out=$(printf '{"tool_input":{"command":"cd %s && gh pr create --fill --body cd"},"cwd":"%s"}' "$wtA27" "$work27" | (cd "$work27" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "#210: check-pre-pr admits the worktree stamped by a -C gate (cd as a gh argument)" 0 \
    || report "#210: expected rc0 from check-pre-pr (rc=$rc, out=$out)" 1

# =============================================================================
# 28. LOOP161: the resolver is an allowlist. Every shape the LOOP159 security pass proved
# (#268 I1-I7) stamped the wrong tree under the old denylist; each is refused by the writer
# and by the resolver the reader shares, and check-pre-pr BLOCKS what the resolver refuses
# instead of falling back to a first-cd regex. The plain shapes still resolve, heredocs too.
# =============================================================================
q28="'"
shapes28=""
for c28 in \
    "x=cd; \$x $wtA27 && make -C sub test" \
    "c\${x}d $wtA27 && make -C sub test" \
    "c\$()d $wtA27 && make -C sub test" \
    "{cd,} $wtA27 && make -C sub test" \
    "\$(printf c)d $wtA27 && make -C sub test" \
    "x=c; y=d; eval \$x\$y $wtA27; make -C sub test" \
    "time -p source cdb.sh; make -C sub test" \
    "command -p source cdb.sh; make -C sub test" \
    "command -- . cdb.sh; make -C sub test" \
    "if false; then :; elif source cdb.sh; then :; fi; make -C sub test" \
    "trap ${q28}cd $wtA27${q28} DEBUG; make -C sub test" \
    "shopt -s expand_aliases
alias g=${q28}cd $wtA27${q28}
g
make -C sub test" \
    "echo \$${q28}\\${q28}${q28}; cd $wtA27; echo \$${q28}\\${q28}${q28}; make -C sub test" \
    "cd $wtA27; cd $tmp/nonexist28; make -C sub test" \
    "true # it${q28}s
cd $wtA27
make -C sub test" \
    "cd $wtA27 && x=(a <<X
make -C sub test
X" \
    "(cd $wtA27; make -C sub test)" \
    "{ cd $wtA27; make -C sub test; }" \
    "f() { cd $wtA27; }; f; make -C sub test" \
    "cat <<true
true\\

cd $wtA27
true
make -C sub test" \
    "echo \$(echo \$(true)# )
cd $wtA27
make -C sub test
)" \
    "cd $wtA27 && exit 0; make -C sub test" \
    "cd \"~\" && make -C sub test" \
    "echo \$(echo a\\ #b)
cd $wtA27
case a in a) esac
make -C sub test" \
    "echo \$(echo a\\
#b)
cd $wtA27
case a in a) esac
make -C sub test"
do
    stamp27 "$c28" none "LOOP161 shape: $(printf '%s' "$c28" | head -n 1 | cut -c1-60)"
    shapes28="$shapes28$c28$(printf '\036')"
done
stamp27 "cd\$IFS$wtA27 && make -C sub test" none "LOOP161 shape: cd\$IFS<dir> (an expansion in the command word)"
shapes28="${shapes28}cd\$IFS$wtA27 && make -C sub test$(printf '\036')"
# the stamp refusal names the command-word case
rm -rf "${work27:?}/.claude/.pr-checks"
# LOOP257: the refusal is PostToolUse additionalContext JSON on STDOUT (exit-0 stderr never reaches the agent)
msg28=$(stamp_payload "$(json_cmd "\"cd\" $wtA27 && make -C sub test")" 0 "$work27" | (cd "$work27" && "$stamp") 2>"${tmp:?}/stamp28-err")
err28=$(cat "${tmp:?}/stamp28-err")
[ -z "$err28" ] && report "LOOP257: the stamp refusal leaves stderr empty" 0 || report "LOOP257: the stamp refusal wrote to stderr (got: $err28)" 1
case "$msg28" in
    '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"[stamp] not stamping: '*'"}}') report "LOOP257: the stamp refusal is one PostToolUse additionalContext JSON object" 0 ;;
    *) report "LOOP257: the stamp refusal should be additionalContext JSON (got: $msg28)" 1 ;;
esac
case "$msg28" in
    *"no quote, backslash, line continuation inside the word or expansion"*) report "LOOP161: the stamp refusal names the quoted/escaped/continued command word" 0 ;;
    *) report "LOOP161: the stamp refusal should name the command-word case (got: $msg28)" 1 ;;
esac
# the strippers follow $'...' and comments: a gate that is not the last command does not stamp
stamp27 "make -C sub test \$${q28}\\${q28}${q28}; true; echo \$${q28}\\${q28}${q28}" none "an ANSI-C quote cannot hide the commands after the gate"
stamp27 "make -C sub test # it${q28}s
true" none "an apostrophe in a comment cannot hide the command after the gate"
# heredoc bodies stay data: the plain shapes still stamp and resolve
stamp27 "cd $wtA27 && make -C sub test <<${q28}EOF${q28}
It${q28}s \"quoted\" and \$(cd /) and ) (
EOF" "$shaA27" "cd wtA && gate with a heredoc body"
(
    . "$plugin_root/lib/jurisdiction.sh"
    body28="cd $wtA27 && gh pr create --title \"t\" --body \"\$(cat <<${q28}EOF${q28}
It${q28}s a \"body\" with \$(stuff), \`ticks\`, ) and ( and # marks
EOF
)\""
    got=$(hook_leading_cd_target "$body28" "$work27"); rc=$?
    [ "$rc" -eq 0 ] && [ "$got" = "$wtA27" ] && echo "ok - LOOP161: cd wtA && gh pr create --body \"\$(cat <<'EOF' ...)\" resolves to wtA" \
        || { echo "FAIL - LOOP161: the heredoc PR body shape should resolve to $wtA27 (rc=$rc '$got')" >&2; exit 1; }
    for r28 in "\"cd\" $wtA27 && gh pr create --fill" "c''d $wtA27 && gh pr create --fill" "cd $wtA27; gh pr create --fill" \
        "cd \"$wtA27\" && cd -P x && gh pr create --fill" "gh pr create --fill & cd /" \
        "env -C $wtA27 gh pr create --fill" "env --chdir=$wtA27 make -C sub test" "time -- make -C sub test" \
        "echo \$(echo \$(true)# )
cd $wtA27
gh pr create --fill
)" "cd \"~\" && gh pr create --fill"; do
        hook_leading_cd_target "$r28" "$work27" >/dev/null && { echo "FAIL - LOOP161: resolver should refuse: $r28" >&2; exit 1; }
    done
    echo "ok - LOOP161: the resolver refuses quoted/escaped cd, a ; chain, cd -P, a backgrounded command, env -C, # after ) and a quoted ~"
) || fail=$((fail + 1))
# lib/shell-words.awk directly: the record stream, a refusal record, and failing closed without it
lex28=$(printf '%s' "cd ${q28}/a b${q28} && FOO=1 echo \"x\" 2>&1 # it${q28}s" | awk -f "$plugin_root/lib/shell-words.awk")
want28=$(printf 'w\tL\tcd\nw\tS\t/a b\no\t&&\nw\tA\tFOO=1\nw\tL\techo\nw\tS\tx\nr\t1\no\tnl\no\tend')
[ "$lex28" = "$want28" ] && report "LOOP161: lib/shell-words.awk prints the top-level records (quotes removed, a redirection target as an r record, comment consumed)" 0 \
    || report "LOOP161: lib/shell-words.awk records differ: $(printf '%s' "$lex28" | tr '\n\t' '|:')" 1
lex28=$(printf '%s' "echo \$(( 1 ; 2 ))" | awk -f "$plugin_root/lib/shell-words.awk")
case "$(printf '%s\n' "$lex28" | tail -n 1)" in
    e*) report "LOOP161: lib/shell-words.awk refuses what it cannot follow (an e record ends the stream)" 0 ;;
    *) report "LOOP161: lib/shell-words.awk should refuse a ; inside \$(( )) (got: $lex28)" 1 ;;
esac
(
    . "$plugin_root/lib/jurisdiction.sh"
    _jur_lib_dir="$tmp/no-such-lib"
    hook_leading_cd_target "scripts/test.sh" "$work27" >/dev/null && { echo "FAIL - LOOP161: a missing shell-words.awk must refuse" >&2; exit 1; }
    echo "ok - LOOP161: a missing lib/shell-words.awk refuses (fails closed)"
) || fail=$((fail + 1))
# the reader BLOCKS what the resolver refuses, even when the payload cwd carries a valid stamp
stamp27 "make -C sub test" "$main27" "(reader setup: the payload cwd is stamped)"
for r28 in "\"cd\" $wtA27 && gh pr create --fill" "c''d $wtA27 && gh pr create --fill"; do
    out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$(json_cmd "$r28")" "$work27" | (cd "$work27" && "$prepr") 2>&1); rc=$?
    case "$rc:$out" in
        2:*"find the tree gh pr create runs in"*) report "LOOP161: check-pre-pr blocks $r28" 0 ;;
        *) report "LOOP161: check-pre-pr should block $r28 (rc=$rc: $out)" 1 ;;
    esac
done
# every card shape, with gh pr create in place of the gate, is blocked by the reader too
# (acceptance criterion 1: refused by the writer AND the reader), on a stamped payload cwd
stamp27 "make -C sub test" "$main27" "(reader setup: the payload cwd is stamped again)"
bad28=0; n28=0
while IFS= read -r -d "$(printf '\036')" c28; do
    [ -n "$c28" ] || continue
    g28=$(printf '%s' "$c28" | sed 's/make -C sub test/gh pr create --fill/g')
    out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$(json_cmd "$g28")" "$work27" | (cd "$work27" && "$prepr") 2>&1); rc=$?
    n28=$((n28 + 1))
    if [ "$rc" -ne 2 ]; then bad28=1; echo "  reader admitted (rc=$rc): $(printf '%s' "$g28" | tr '\n' '|')" >&2; fi
done <<SHAPES28EOF
$shapes28
SHAPES28EOF
[ "$bad28" -eq 0 ] && [ "$n28" -ge 20 ] && report "LOOP161: check-pre-pr blocks all $n28 card shapes in their gh pr create form" 0 \
    || report "LOOP161: check-pre-pr admitted a card shape (see above; $n28 run)" 1
# an ANSI-C quote cannot fake a heredoc opener that hides gh pr create from the matcher
rm -rf "${work27:?}/.claude/.pr-checks"
fake28="echo \$${q28}\\${q28}${q28} ${q28}<<X${q28}
gh pr create --fill
X"
out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$(json_cmd "$fake28")" "$work27" | (cd "$work27" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 2 ] && report "LOOP161: a \$'...' quote cannot fake a heredoc that hides gh pr create" 0 \
    || report "LOOP161: expected the hidden gh pr create to be gated (rc=$rc: $out)" 1
# LOOP161 review: a `#` glued after `$(...)` opens no comment for the stamp matcher (the quote
# after it opens, as bash reads it), and a heredoc the strippers cannot end as bash does fails
# closed: neither hides a gh pr create from the matcher
stamp27 "make -C sub test \$(echo a)#x; true" none "a # glued after \$(...) hides no command after the gate"
stamp27 "echo \$(echo \$(echo a)#b)
cd $wtA27
case a in a) esac
make -C sub test" none "a # glued after \$(...) inside a substitution hides no cd"
stamp27 "make -C sub test a\\
#x; true" none "a # after a backslash-newline inside a word hides no command after the gate"
stamp27 "make -C sub test a\\ #x; true" none "a # after an escaped blank hides no command after the gate"
stamp27 "echo \$(true)#${q28}
make -C sub test ${q28}" none "a quote glued after \$(...)# is still a quote"
for g28 in "cat <<X
X\\

gh pr create --fill
X
true" "(true)# <<X
gh pr create --fill
X"; do
    out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$(json_cmd "$g28")" "$work27" | (cd "$work27" && "$prepr") 2>&1); rc=$?
    [ "$rc" -eq 2 ] && report "LOOP161: a heredoc the matcher cannot end as bash does still gates gh pr create ($(printf '%s' "$g28" | head -n 1))" 0 \
        || report "LOOP161: expected gh pr create gated for $(printf '%s' "$g28" | head -n 1) (rc=$rc: $out)" 1
done
# and the plain heredoc PR shape is admitted once its tree is stamped
stamp27 "cd $wtA27 && make -C sub test" "$shaA27" "(reader setup: wtA stamped)"
out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$(json_cmd "cd $wtA27 && gh pr create --title t --body \"\$(cat <<${q28}EOF${q28}
It${q28}s \"done\"
EOF
)\"")" "$work27" | (cd "$work27" && "$prepr") 2>&1); rc=$?
[ "$rc" -eq 0 ] && report "LOOP161: check-pre-pr admits cd wtA && gh pr create with a heredoc body" 0 \
    || report "LOOP161: expected rc0 for the stamped heredoc PR shape (rc=$rc: $out)" 1

if [ "$fail" -eq 0 ]; then
    echo "check-marker-plane: ok"
    exit 0
fi
echo "check-marker-plane: $fail check(s) FAILED" >&2
exit 1
