#!/bin/bash
# tests/check-merge-queue-ci.sh -- selftest for plugins/maxine-agents/lib/merge-queue-ci.sh (LOOP438).
# The merge queue's CI verdict, wait decision, knob normalisation and settled action, called directly on canned
# check rows: no repo, no git, no sleep, and a stub gh only for the rows on several runs of one check. The end-to-end rows that still run the real pipeline live in
# tests/check-merge-queue.sh. bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=../plugins/maxine-agents/lib/merge-queue-ci.sh
. "$repo_root/plugins/maxine-agents/lib/merge-queue-ci.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
eq() { if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected [$2], got [$3])" 1; fi; }

# verdict <name> <rc> <rows> <repo> <want-state> [want-failed] [want-detail]
verdict() {
    devloop_mq_ci_verdict "$2" "$3" "$4"
    eq "$1: state" "$5" "$ci_state"
    eq "$1: failed list" "${6:-}" "$ci_failed"
    eq "$1: detail" "${7:-}" "$ci_detail"
}
NL='
'
R=owner/repo

# --- verdict: a full read ----------------------------------------------------
verdict "red check" 0 "fail test-linux${NL}pass validate" $R fail "test-linux (fail)"
verdict "cancelled check" 0 "cancel build${NL}pass x" $R fail "build (cancel)"
verdict "two failures are joined" 0 "fail a${NL}cancel b" $R fail "a (fail), b (cancel)"
verdict "fail wins over pending" 0 "pending a${NL}fail b" $R fail "b (fail)"
verdict "pending row" 0 "pending test-linux" $R pending
verdict "pass and skipping rows" 0 "pass test-linux${NL}skipping validate" $R pass
verdict "no rows" 0 "" $R none
verdict "blank rows" 0 "${NL}  ${NL}" $R none
verdict "pending status row after a passing check run" 0 "pass ci/build${NL}pending ci/legacy" $R pending

# --- verdict: a failed or truncated read (LOOP214) ---------------------------
verdict "partial read + pending row" 1 "pending ci/build" $R pending
verdict "partial read + fail row" 1 "fail ci/build" $R fail "ci/build (fail)"
verdict "partial read + only pass rows is unavailable" 1 "pass ci/build" $R unavailable "" "REST checks read failed (rc=1)"
verdict "failed read, no rows: unavailable, never none" 1 "" $R unavailable "" "REST checks read failed (rc=1)"
verdict "failed read keeps its rc in the detail" 22 "" $R unavailable "" "REST checks read failed (rc=22)"
verdict "unresolvable repo carries its reason" 1 "cannot resolve the repository to read checks from" "" unavailable "" "cannot resolve the repository to read checks from"

# --- verdict: what the REST read hands over when a head carries several runs of one check ---------------------
# Only here is a gh needed: a stub that answers from canned files, with a system jq for the --jq
if command -v jq >/dev/null 2>&1; then
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-mq-ci.XXXXXX") || { echo "check-merge-queue-ci: mktemp failed" >&2; exit 1; }
    trap 'rm -rf "${tmp:?}"' EXIT
    mkdir -p "${tmp:?}/bin"
    cat > "${tmp:?}/bin/gh" <<'GHEOF'
#!/bin/bash
for a in "$@"; do case "$a" in repos/*) ep="$a" ;; esac; q="$a"; done
case "$ep" in
    */check-runs\?*) jq -s '{check_runs: .}' "$CANNED/checks" ;;
    */status\?*) echo '{"statuses": []}' ;;
    */actions/runs\?*) [ -s "$CANNED/workflows" ] || { echo "gh: HTTP 403" >&2; exit 1; }; jq -s '{workflow_runs: .}' "$CANNED/workflows" ;;
    */pulls\?state=all\&head=o%3Alane\&*) jq -s . "$CANNED/pulls" ;;
    *) exit 1 ;;
esac | jq -r "$q"
exit "${PIPESTATUS[0]}"
GHEOF
    chmod +x "${tmp:?}/bin/gh"
    # shellcheck source=../plugins/maxine-agents/lib/gh-pr-rest.sh
    . "$repo_root/plugins/maxine-agents/lib/gh-pr-rest.sh"
    # canned <id> <suite> <status> <conclusion> <started_at> -- one run of the check "Acceptance verdicts"
    canned() { printf '{"id":%s,"name":"Acceptance verdicts","status":"%s","conclusion":"%s","started_at":"%s","app":{"id":15368},"check_suite":{"id":%s},"details_url":"https://github.com/o/r/actions/runs/500%s/job/%s"}\n' "$1" "$3" "$4" "$5" "$2" "$2" "$1"; }
    # canned_run <suite> <workflow> -- workflow run 500<suite> of the branch lane
    canned_run() { printf '{"check_suite_id":%s,"id":500%s,"run_number":%s,"workflow_id":%s,"event":"pull_request","head_branch":"lane","head_repository":{"full_name":"o/r"}}\n' "$1" "$1" "$1" "$2"; }
    canned_pr='{"head":{"ref":"lane","repo":{"full_name":"o/r"}}}'
    printf '%s\n' "$canned_pr" > "${tmp:?}/pulls"
    # head_verdict <name> <workflow of suite 1> <workflow of suite 2, "" = the list is refused> <want-state> [want-failed]
    head_verdict() {
        : > "${tmp:?}/workflows"
        [ -z "$3" ] || { canned_run 1 "$2"; canned_run 2 "$3"; } > "${tmp:?}/workflows"
        hv_rc=0
        hv_rows=$(CANNED="$tmp" PATH="$tmp/bin:$PATH" devloop_pr_rest_checks $R 0123456789abcdef0123456789abcdef01234567 2>/dev/null) || hv_rc=$?
        verdict "$1" "$hv_rc" "$hv_rows" $R "$4" "${5:-}"
    }
    { canned 100 1 completed cancelled 2026-12-04T10:00:00Z; canned 200 2 completed success 2026-12-04T10:05:00Z; } > "${tmp:?}/checks"
    head_verdict "a cancelled run, then a passed one of the same check" 7 7 pass
    head_verdict "a cancelled run, then a passed one of another workflow" 7 8 fail "Acceptance verdicts (cancel)"
    head_verdict "a cancelled run, then a passed one, workflows unreadable" 7 "" fail "Acceptance verdicts (cancel)"
    printf '%s\n%s\n' "$canned_pr" "$canned_pr" > "${tmp:?}/pulls"
    head_verdict "a cancelled run, then a passed one, of two pull requests" 7 7 fail "Acceptance verdicts (cancel)"
    printf '%s\n' "$canned_pr" > "${tmp:?}/pulls"
    { canned 100 1 completed success 2026-12-04T10:00:00Z; canned 200 2 completed cancelled 2026-12-04T10:05:00Z; } > "${tmp:?}/checks"
    head_verdict "a passed run, then a cancelled one of the same check" 7 7 fail "Acceptance verdicts (cancel)"
    { canned 100 1 completed failure 2026-12-04T10:00:00Z; canned 200 2 in_progress "" 2026-12-04T10:05:00Z; } > "${tmp:?}/checks"
    head_verdict "a failed run, then one still going of the same check" 7 7 pending
else
    echo "ok - rows on several runs of one check: skipped (no system jq to back the stub gh)"
fi

# --- action: what the queue does with the settled state ----------------------
eq "action pass+wait" merge "$(devloop_mq_ci_action pass wait)"
eq "action pass+require" merge "$(devloop_mq_ci_action pass require)"
eq "action fail" fail "$(devloop_mq_ci_action fail wait)"
eq "action pending" pending "$(devloop_mq_ci_action pending wait)"
eq "action pending+require" pending "$(devloop_mq_ci_action pending require)"
eq "action none+wait merges with a notice" notice "$(devloop_mq_ci_action none wait)"
eq "action none+require holds (exit 17)" hold "$(devloop_mq_ci_action none require)"
eq "action unavailable+wait merges with a notice" notice "$(devloop_mq_ci_action unavailable wait)"
eq "action unavailable+require holds (exit 17)" hold "$(devloop_mq_ci_action unavailable require)"

# --- knobs: decimal, capped, floored (LOOP243 / LOOP245 / LOOP249) -----------
big=999999999999999999999999999999
eq "knob 08 reads as decimal 8, not octal" 8 "$(devloop_mq_ci_knob 08 0 1440 0)"
eq "knob 09 reads as decimal 9" 9 "$(devloop_mq_ci_knob 09 90 3600 0)"
eq "knob 00 is 0" 0 "$(devloop_mq_ci_knob 00 0 1440 0)"
eq "knob 00 on a poll is floored at 1" 1 "$(devloop_mq_ci_knob 00 30 3600 1)"
eq "poll 0 is floored at 1" 1 "$(devloop_mq_ci_knob 0 30 3600 1)"
eq "knob non-digits fall back to the default" 30 "$(devloop_mq_ci_knob abc 30 3600 1)"
eq "knob empty falls back to the default" 90 "$(devloop_mq_ci_knob '' 90 3600 0)"
eq "knob negative falls back to the default" 90 "$(devloop_mq_ci_knob -5 90 3600 0)"
eq "30-digit timeout is capped to 1440" 1440 "$(devloop_mq_ci_knob $big 0 1440 0)"
eq "30-digit poll is capped to 3600" 3600 "$(devloop_mq_ci_knob $big 30 3600 1)"
eq "30-digit grace is capped to 3600" 3600 "$(devloop_mq_ci_knob $big 90 3600 0)"
eq "a leading-zero 30-digit value is still capped" 3600 "$(devloop_mq_ci_knob 0$big 90 3600 0)"
if [ "$(devloop_mq_cap 1440 1440)" = 1440 ] && [ "$(devloop_mq_cap 1441 1440)" = 1440 ] && [ "$(devloop_mq_cap 1439 1440)" = 1439 ] \
    && [ "$(devloop_mq_cap 0 1440)" = 0 ] && [ "$(devloop_mq_cap 3601 3600)" = 3600 ] && [ "$(devloop_mq_cap 99999 3600)" = 3600 ] \
    && [ "$(devloop_mq_cap $big 3600)" = 3600 ]; then report "devloop_mq_cap clamps at, below and above the cap" 0; else report "devloop_mq_cap boundary values" 1; fi
# merge.speculationDepth (LOOP675): default 1, at most 2, 0 off -- the queue reads it as devloop_mq_ci_knob <raw> 1 2 0
for _sd in '0:0' '1:1' '2:2' '3:2' '02:2' "$big:2" 'abc:1' ':1' '-1:1' '1.5:1'; do
    eq "speculation depth '${_sd%%:*}' reads as ${_sd#*:}" "${_sd#*:}" "$(devloop_mq_ci_knob "${_sd%%:*}" 1 2 0)"
done
if [ "$(devloop_mq_decimal 08)" = 8 ] && [ "$(devloop_mq_decimal 00)" = 0 ] && [ "$(devloop_mq_decimal 0)" = 0 ] && [ "$(devloop_mq_decimal 120)" = 120 ]; then
    report "devloop_mq_decimal strips leading zeros only" 0; else report "devloop_mq_decimal" 1; fi

# --- wait decision: sleep <state> <mode> <now> <start> <deadline> <grace> <poll>
# pending
s=$(devloop_mq_ci_sleep pending wait 100 100 100 90 30); rc=$?
eq "pending at the deadline (timeout 0, look once): stop" 1 "$rc"; eq "pending at the deadline prints no sleep" "" "$s"
s=$(devloop_mq_ci_sleep pending wait 100 100 160 90 30); rc=$?
eq "pending before the deadline: read again" 0 "$rc"; eq "pending sleeps the poll" 30 "$s"
s=$(devloop_mq_ci_sleep pending wait 161 100 160 90 30); rc=$?
eq "pending past the deadline: stop" 1 "$rc"
s=$(devloop_mq_ci_sleep pending wait 100 100 160 90 1); eq "poll floored at 1 sleeps 1" 1 "$s"
s=$(devloop_mq_ci_sleep pending wait 100 100 99999999 90 3600); eq "a capped 3600 poll sleeps 3600 while pending" 3600 "$s"
# terminal states never wait
for st in pass fail unavailable; do
    s=$(devloop_mq_ci_sleep $st wait 100 100 99999 90 30); rc=$?
    eq "$st never waits" 1 "$rc"
done
# none under require waits to the deadline, whatever the grace
s=$(devloop_mq_ci_sleep none require 100 100 100 0 30); rc=$?
eq "none+require at the deadline: stop" 1 "$rc"
s=$(devloop_mq_ci_sleep none require 100 100 160 0 30); rc=$?
eq "none+require before the deadline: read again" 0 "$rc"; eq "none+require sleeps the full poll" 30 "$s"
s=$(devloop_mq_ci_sleep none require 100 0 160 90 3600); eq "none+require is not clipped by the grace" 3600 "$s"
# none under wait waits for the grace (LOOP249 / LOOP251)
s=$(devloop_mq_ci_sleep none wait 100 100 100 0 1); rc=$?
eq "none+wait with grace 0: stop at once" 1 "$rc"
s=$(devloop_mq_ci_sleep none wait 190 100 100 90 30); rc=$?
eq "none+wait with the grace spent: stop" 1 "$rc"
s=$(devloop_mq_ci_sleep none wait 100 100 100 90 30); rc=$?
eq "none+wait inside the grace: read again" 0 "$rc"; eq "none+wait sleeps the poll when the grace is longer" 30 "$s"
s=$(devloop_mq_ci_sleep none wait 100 100 100 90 3600); eq "LOOP251: a 3600 poll never sleeps past the 90 s grace left" 90 "$s"
s=$(devloop_mq_ci_sleep none wait 130 100 100 90 3600); eq "LOOP251: the sleep is the grace still left (60)" 60 "$s"
s=$(devloop_mq_ci_sleep none wait 189 100 100 90 3600); eq "LOOP251: one second of grace left sleeps 1" 1 "$s"
s=$(devloop_mq_ci_sleep none wait 100 100 100 3600 3600); eq "LOOP249: a capped 3600 grace runs the wait (sleeps)" 3600 "$s"
if [ "$s" -ge 1 ]; then report "LOOP249: the grace wait never sleeps 0" 0; else report "LOOP249: the grace wait never sleeps 0" 1; fi

# static pins on the call sites in merge-queue.sh: the lib is only as good as the arguments the script passes it (LOOP438 rework)
mqs="$repo_root/plugins/maxine-agents/scripts/merge-queue.sh"
pin() { if grep -qF -- "$2" "$mqs"; then report "merge-queue.sh pins: $1" 0; else report "merge-queue.sh pins: $1 (missing: $2)" 1; fi; }
pin "timeout knob call" 'devloop_mq_ci_knob "$ci_timeout_min" 0 1440 0'
pin "poll knob call" 'devloop_mq_ci_knob "$ci_poll" 30 3600 1'
pin "grace knob call" 'devloop_mq_ci_knob "$ci_grace" 90 3600 0'
pin "the speculation depth is read through devloop_mq_ci_knob with default 1, cap 2, floor 0" 'devloop_mq_ci_knob "$(devloop_committed_config merge.speculationDepth 1)" 1 2 0'
pin "sleep call argument order" 'devloop_mq_ci_sleep "$ci_state" "$ci_mode" "$ci_now" "$ci_start" "$ci_deadline" "$ci_grace" "$ci_poll"'
pin "sourcing the lib is guarded" 'merge-queue-ci.sh" || {'
pin "unknown ci action refuses" 'die "unknown ci action for PR'
pin "the drain's bound: default 60, at most 600, 0 read as the default" 'dr_max=$(devloop_mq_ci_knob "$dr_max" 60 600 0); [ "$dr_max" -gt 0 ] || dr_max=60'
pin "the drain's poll: default 60, at most 3600, at least 1" 'dr_poll=$(devloop_mq_ci_knob "$dr_poll" 60 3600 1)'
for _db in '0:60' '60:60' '600:600' '601:600' "$big:600" 'abc:60' ':60' '07:7'; do
    _dv=$(devloop_mq_ci_knob "${_db%%:*}" 60 600 0); [ "$_dv" -gt 0 ] || _dv=60
    eq "drain bound '${_db%%:*}' reads as ${_db#*:} minutes" "${_db#*:}" "$_dv"
done

if [ "$fail" -eq 0 ]; then echo "check-merge-queue-ci: all checks passed"; exit 0; fi
echo "check-merge-queue-ci: $fail check(s) failed" >&2
exit 1
