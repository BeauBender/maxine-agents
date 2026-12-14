#!/bin/bash
# tests/check-run-all-jobs.sh -- RUN_ALL_JOBS of tests/run-all.sh (LOOP490): checks run several at a time,
# each one's output printed whole, and a failure is re-run alone before the run calls it red. Runs run-all.sh
# against fixture checks dirs (RUN_ALL_CHECKS_DIR), never the real suite.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
. "$repo_root/plugins/maxine-agents/lib/bounded.sh" || { echo "${0##*/}: cannot source bounded.sh" >&2; exit 1; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/run-all-jobs-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# a marker unique to this run, carried in the argv of the fixture that hangs (the pgrep pattern below is built
# so it never matches the pgrep itself)
mark="ralj$$x${RANDOM}"
cleanup() { pkill -KILL -f "$mark" 2>/dev/null; rm -rf "${tmp:?}"; }
trap cleanup EXIT

# the rows that mean the default job count leave RUN_ALL_JOBS unset; every other row sets it itself
unset RUN_ALL_JOBS

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

if ! grep -q 'RUN_ALL_CHECKS_DIR' "$repo_root/tests/run-all.sh"; then
    echo "FAIL - tests/run-all.sh has no RUN_ALL_CHECKS_DIR seam; refusing to run it" >&2
    echo "check-run-all-jobs: 1 check(s) FAILED" >&2
    exit 1
fi

run_all() { # <dir> [VAR=value ...]: run-all against a fixture dir; output in $out, exit code in $rc
    _d=$1; shift
    out="$tmp/out"
    devloop_bounded 200 env RUN_ALL_CHECKS_DIR="$_d" "$@" /bin/bash "$repo_root/tests/run-all.sh" > "$out" 2>&1 </dev/null
    rc=$?
}

# --- four checks that each sleep 2 s, each printing three lines
fx="$tmp/sleepers"
mkdir -p "${fx:?}"
for n in a b c d; do
    printf '#!/bin/bash\necho "%s start"\nsleep 2\necho "%s middle"\necho "%s end"\n' "$n" "$n" "$n" > "$fx/check-$n.sh"
done

t0=$SECONDS
run_all "$fx" RUN_ALL_JOBS=4
dt4=$((SECONDS - t0))
cp "$out" "$tmp/out-par"; rc_par=$rc
# (concurrency is proven by a rendezvous, not by a wall time a loaded host could stretch: each check marks
# itself started and passes only once it has seen all four marks, polling with its own 30 s bound)
fxr="$tmp/rendezvous"
mkdir -p "${fxr:?}" "${tmp:?}/rdv-marks"
for n in a b c d; do
    printf '#!/bin/bash\n: > "%s/%s"\nk=0\nwhile [ "$k" -lt 300 ]; do\n  [ "$(ls "%s" | wc -l)" -ge 4 ] && exit 0\n  sleep 0.1; k=$((k + 1))\ndone\nexit 1\n' "$tmp/rdv-marks" "$n" "$tmp/rdv-marks" > "$fxr/check-$n.sh"
done
run_all "$fxr" RUN_ALL_JOBS=4
report "at RUN_ALL_JOBS=4 four checks run at once: each sees all four started (rc $rc; the sleepers took ${dt4}s)" "$([ "$rc" -eq 0 ] && grep -qx '4 checks, 0 failed' "$out" && ! grep -q 're-running' "$out" && echo 0 || echo 1)"
# the same rendezvous, in a fresh marks dir, with RUN_ALL_JOBS unset: the default runs all four at once (at a
# default of 1 three of the four would fail their first pass and be re-run)
fxd="$tmp/rendezvous-default"
mkdir -p "${fxd:?}" "${tmp:?}/rdv-marks-default"
for n in a b c d; do
    printf '#!/bin/bash\n: > "%s/%s"\nk=0\nwhile [ "$k" -lt 300 ]; do\n  [ "$(ls "%s" | wc -l)" -ge 4 ] && exit 0\n  sleep 0.1; k=$((k + 1))\ndone\nexit 1\n' "$tmp/rdv-marks-default" "$n" "$tmp/rdv-marks-default" > "$fxd/check-$n.sh"
done
run_all "$fxd"
report "with RUN_ALL_JOBS unset four checks run at once (rc $rc)" "$([ "$rc" -eq 0 ] && grep -qx '4 checks, 0 failed' "$out" && ! grep -q 're-running' "$out" && echo 0 || echo 1)"
t0=$SECONDS
run_all "$fx" RUN_ALL_JOBS=1
dt1=$((SECONDS - t0))
cp "$out" "$tmp/out-ser"; rc_ser=$rc
report "the same four at RUN_ALL_JOBS=1 take about 8 s (${dt1}s)" "$([ "$dt1" -ge 8 ] && echo 0 || echo 1)"

# each check's block is whole: its three lines are adjacent, between its running line and its PASS line
whole=0
for n in a b c d; do
    grep -A4 "^-- running check-$n.sh\$" "$tmp/out-par" | tr '\n' '|' | grep -Fq "$n start|$n middle|$n end|PASS  check-$n.sh" || whole=1
done
report "at RUN_ALL_JOBS=4 each check's output is printed whole, never interleaved" "$whole"
report "parallel and serial runs agree on the exit code (0) and the summary line" "$([ "$rc_par" -eq 0 ] && [ "$rc_ser" -eq 0 ] && grep -qx '4 checks, 0 failed' "$tmp/out-par" && grep -qx '4 checks, 0 failed' "$tmp/out-ser" && echo 0 || echo 1)"
report "a serial run prints the checks in name order" "$([ "$(grep '^-- running' "$tmp/out-ser" | tr '\n' ' ')" = "-- running check-a.sh -- running check-b.sh -- running check-c.sh -- running check-d.sh " ] && echo 0 || echo 1)"

# --- a check that fails only while a sibling holds a marker: re-run alone, green
fx2="$tmp/flaky"
mkdir -p "${fx2:?}"
held="$tmp/held"
printf '#!/bin/bash\ntouch "%s"\nsleep 2\nrm -f "%s"\n' "$held" "$held" > "$fx2/check-a-holder.sh"
printf '#!/bin/bash\nsleep 1\n[ ! -e "%s" ] || { echo "sibling is running"; exit 1; }\n' "$held" > "$fx2/check-b-flaky.sh"
run_all "$fx2" RUN_ALL_JOBS=4
report "a check that fails only beside a sibling is green after the serial re-run (rc $rc)" "$([ "$rc" -eq 0 ] && grep -qx '2 checks, 0 failed' "$out" && echo 0 || echo 1)"
report "a line names it as passed on the serial re-run" "$(grep -qx 'passed only on the serial re-run: check-b-flaky.sh' "$out" && echo 0 || echo 1)"

# --- a check that always fails stays red
fx3="$tmp/red"
mkdir -p "${fx3:?}"
printf '#!/bin/bash\nexit 3\n' > "$fx3/check-always-fails.sh"
printf '#!/bin/bash\nexit 0\n' > "$fx3/check-fine.sh"
run_all "$fx3" RUN_ALL_JOBS=4
report "an always-failing check is still red after the re-run (exit 1)" "$([ "$rc" -eq 1 ] && grep -qx '2 checks, 1 failed' "$out" && grep -qx 'failed: check-always-fails.sh' "$out" && ! grep -q 'passed only on the serial re-run' "$out" && echo 0 || echo 1)"
rc_red4=$rc
sum_red4=$(grep -E '^[0-9]+ checks, |^failed:' "$out")
# T7: the same red set one at a time ends the same way
run_all "$fx3" RUN_ALL_JOBS=1
sum_red1=$(grep -E '^[0-9]+ checks, |^failed:' "$out")
report "the red set at RUN_ALL_JOBS=1 gives the same exit code and summary lines as at 4 (rc $rc vs $rc_red4)" "$([ "$rc" -eq "$rc_red4" ] && [ "$sum_red1" = "$sum_red4" ] && [ -n "$sum_red1" ] && echo 0 || echo 1)"

# --- T1: a leading-zero ceiling is read as decimal, never as octal (08 aborted the polling loop into a green summary)
fxz="$tmp/lz"
mkdir -p "${fxz:?}"
printf '#!/bin/bash\nsleep 1\nexit 3\n' > "$fxz/check-fail.sh"
run_all "$fxz" RUN_ALL_JOBS=2 RUN_ALL_CHECK_TIMEOUT=08
report "a leading-zero ceiling still reports the failing check (rc $rc)" "$([ "$rc" -eq 1 ] && grep -qx '1 checks, 1 failed' "$out" && echo 0 || echo 1)"

# --- T2: a knob above its bound is a usage error and nothing runs (a huge ceiling wrapped ceiling + grace)
for kv in RUN_ALL_CHECK_TIMEOUT=86401 RUN_ALL_CHECK_TIMEOUT=9223372036854775807 RUN_ALL_JOBS=65; do
    run_all "$fx3" "$kv"
    report "$kv is a usage error and starts no check (exit 2, got $rc)" "$([ "$rc" -eq 2 ] && ! grep -q '^-- started' "$out" && echo 0 || echo 1)"
done

# --- T3: a check that removes the runner's scratch dir stops the run red, by name, within a bound
fxs="$tmp/sweep"
mkdir -p "${fxs:?}" "${tmp:?}/td-sweep"
printf '#!/bin/bash\nrm -rf "$TMPDIR"/run-all.*\nexit 1\n' > "$fxs/check-a-sweeps.sh"
printf '#!/bin/bash\nexit 0\n' > "$fxs/check-b-ok.sh"
t0=$SECONDS
devloop_bounded 30 env RUN_ALL_CHECKS_DIR="$fxs" RUN_ALL_JOBS=1 RUN_ALL_CHECK_TIMEOUT=1 TMPDIR="$tmp/td-sweep" /bin/bash "$repo_root/tests/run-all.sh" > "$tmp/o-sweep" 2>&1 </dev/null
rc=$?
dt=$((SECONDS - t0))
report "a removed scratch dir ends the run red and names it (rc $rc, ${dt}s)" "$([ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$dt" -lt 30 ] && grep -q 'scratch dir' "$tmp/o-sweep" && ! grep -Eq '^[0-9]+ checks, (0 failed|ok)$' "$tmp/o-sweep" && echo 0 || echo 1)"

# --- a timeout is still a TIMEOUT failure
fx4="$tmp/slow"
mkdir -p "${fx4:?}"
printf '#!/bin/bash\nsleep 20\n' > "$fx4/check-hangs.sh"
run_all "$fx4" RUN_ALL_JOBS=2 RUN_ALL_CHECK_TIMEOUT=1
report "a check at the ceiling is reported as a TIMEOUT failure" "$([ "$rc" -eq 1 ] && grep -Eq '^FAIL  check-hangs\.sh  \(TIMEOUT after [0-9]+s\)$' "$out" && echo 0 || echo 1)"

# --- a bad RUN_ALL_JOBS is a usage error
for bad in 0 abc 2x; do
    run_all "$fx" RUN_ALL_JOBS="$bad"
    report "RUN_ALL_JOBS=$bad is a usage error (exit 2, got $rc)" "$([ "$rc" -eq 2 ] && grep -q 'RUN_ALL_JOBS' "$out" && echo 0 || echo 1)"
done
run_all "$fx" RUN_ALL_JOBS=
report "RUN_ALL_JOBS empty is a usage error (exit 2, got $rc)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# --- a green run signals no pid at exit: a finished slot's pid was reaped and may be another process's now
fx5="$tmp/green"
mkdir -p "${fx5:?}"
for n in a b c; do printf '#!/bin/bash\nexit 0\n' > "$fx5/check-$n.sh"; done
devloop_bounded 200 env RUN_ALL_CHECKS_DIR="$fx5" RUN_ALL_JOBS=2 /bin/bash -x "$repo_root/tests/run-all.sh" > "$tmp/o-x" 2> "$tmp/xtrace" </dev/null
rc_x=$?
report "a green run under -x traces no kill command (rc $rc_x)" "$([ "$rc_x" -eq 0 ] && grep -qx '3 checks, 0 failed' "$tmp/o-x" && ! grep -Eq '^\++ kill ' "$tmp/xtrace" && echo 0 || echo 1)"

# --- green only by count: a copy of the runner whose polling loop ends early (an arithmetic error before
# progressed=0 discards the loop in bash 3.2, as a failed fork does) judges no check and must exit 1
inj="$tmp/inj"
mkdir -p "${inj:?}/tests" "${inj:?}/plugins/maxine-agents/lib"
cp -R "$repo_root/tests/lib" "${inj:?}/tests/lib"
cp "$repo_root/plugins/maxine-agents/lib/bounded.sh" "${inj:?}/plugins/maxine-agents/lib/"
awk '{ if ($0 == "    progressed=0") print "    : $((08))"; print }' "$repo_root/tests/run-all.sh" > "${inj:?}/tests/run-all.sh"
devloop_bounded 60 env RUN_ALL_CHECKS_DIR="$fx5" RUN_ALL_JOBS=2 /bin/bash "$inj/tests/run-all.sh" > "$tmp/o-inj" 2>&1 </dev/null
rc=$?
report "a polling loop that ends early is red by count (rc $rc)" "$(grep -q '08))' "$inj/tests/run-all.sh" && [ "$rc" -eq 1 ] && grep -q 'never judged$' "$tmp/o-inj" && echo 0 || echo 1)"

# --- a re-run whose result file is missing fails closed, never with the previous check's verdict
fx6="$tmp/lostrerun"
mkdir -p "${fx6:?}"
rm -f "$tmp/a-count"
printf '#!/bin/bash\necho "a: a real failure"\nif [ -e "%s/a-count" ]; then gp=$(ps -o ppid= -p "$PPID"); kill -9 $gp; sleep 3; fi\n: > "%s/a-count"\nexit 1\n' "$tmp" "$tmp" > "$fx6/check-a-fails.sh"
printf '#!/bin/bash\nsleep 1\nexit 0\n' > "$fx6/check-z-pass.sh"
run_all "$fx6" RUN_ALL_JOBS=2
report "a re-run with no result is a FAIL, not the last check's PASS (rc $rc)" "$([ "$rc" -eq 1 ] && grep -qx '2 checks, 1 failed' "$out" && grep -Eq '^FAIL  check-a-fails\.sh  \(no result recorded\)$' "$out" && ! grep -q 'passed only on the serial re-run' "$out" && echo 0 || echo 1)"
# T4: the same run under -x signals no pid at exit: the re-run's subshell was waited, so its pid is off the list
rm -f "$tmp/a-count"
devloop_bounded 200 env RUN_ALL_CHECKS_DIR="$fx6" RUN_ALL_JOBS=2 /bin/bash -x "$repo_root/tests/run-all.sh" > "$tmp/o-x6" 2> "$tmp/xtrace6" </dev/null
rc_x=$?
report "a run whose re-run subshell died traces no kill command under -x (rc $rc_x)" "$([ "$rc_x" -eq 1 ] && grep -qx '2 checks, 1 failed' "$tmp/o-x6" && grep -q '^+* wait ' "$tmp/xtrace6" && ! grep -Eq '^\++ kill ' "$tmp/xtrace6" && echo 0 || echo 1)"

# --- a slot still marked running whose subshell is dead and reaped is never signalled: the check kills its
# launch subshell (recording that pid first), the runner reaps it, then the runner is sent TERM under -x
fxk="$tmp/lostterm"
mkdir -p "${fxk:?}"
printf '#!/bin/bash\ngp=$(ps -o ppid= -p "$PPID")\necho $gp > "%s/lost-gp.t"\nmv "%s/lost-gp.t" "%s/lost-gp"\nkill -9 $gp\nperl -e "sleep 30" %s\n' "$tmp" "$tmp" "$tmp" "$mark" > "$fxk/check-a.sh"
env RUN_ALL_CHECKS_DIR="$fxk" RUN_ALL_JOBS=1 RUN_ALL_CHECK_TIMEOUT=30 /bin/bash -x "$repo_root/tests/run-all.sh" > "$tmp/o-lt" 2> "$tmp/x-lt" </dev/null &
rpid=$!
# (poll, up to 30 s, until the recorded subshell pid is gone from the process table: dead and reaped by the
# runner, so bash no longer lists it as a running job)
gp=""
k=0
while [ "$k" -lt 150 ]; do
    [ -s "$tmp/lost-gp" ] && gp=$(tr -d ' ' < "$tmp/lost-gp")
    [ -n "$gp" ] && [ -z "$(ps -o pid= -p "$gp" 2>/dev/null)" ] && break
    sleep 0.2; k=$((k + 1))
done
kill -TERM "$rpid"
k=0
while [ "$k" -lt 50 ] && kill -0 "$rpid" 2>/dev/null; do sleep 0.2; k=$((k + 1)); done
kill -0 "$rpid" 2>/dev/null && kill -KILL "$rpid" 2>/dev/null
wait "$rpid"
rc=$?
report "a runner TERMed while a dead slot is still marked running signals nothing (rc $rc)" "$([ "$rc" -eq 143 ] && [ -n "$gp" ] && ! grep -Eq '^\++ kill ' "$tmp/x-lt" && echo 0 || echo 1)"

# --- a slot whose subshell dies without writing its result is a failure after the ceiling, and the run goes on
fx8="$tmp/dies"
mkdir -p "${fx8:?}"
printf '#!/bin/bash\ngp=$(ps -o ppid= -p "$PPID")\nkill -9 $gp\nsleep 5\nexit 0\n' > "$fx8/check-a-dies.sh"
printf '#!/bin/bash\nexit 0\n' > "$fx8/check-b-ok.sh"
t0=$SECONDS
run_all "$fx8" RUN_ALL_JOBS=1 RUN_ALL_CHECK_TIMEOUT=2
dt=$((SECONDS - t0))
report "a slot with no result is FAIL (no result recorded) and the run goes on (rc $rc, ${dt}s)" "$([ "$rc" -eq 1 ] && [ "$dt" -lt 60 ] && grep -qx '2 checks, 1 failed' "$out" && grep -Eq '^FAIL  check-a-dies\.sh  \(no result recorded\)$' "$out" && grep -Eq '^PASS  check-b-ok\.sh  ' "$out" && echo 0 || echo 1)"
# T5: a slot lost in the parallel pass is red at once, like a TIMEOUT: it is not re-run
report "a slot lost in the parallel pass is not re-run" "$([ "$rc" -eq 1 ] && ! grep -q 're-running' "$out" && grep -qx 'failed: check-a-dies.sh' "$out" && echo 0 || echo 1)"

# --- T6: the summary arithmetic on a mixed set (one pass, one plain failure, one TIMEOUT, one lost slot)
fx13="$tmp/mixed"
mkdir -p "${fx13:?}"
printf '#!/bin/bash\nexit 0\n' > "$fx13/check-a-pass.sh"
printf '#!/bin/bash\nexit 1\n' > "$fx13/check-b-fail.sh"
printf '#!/bin/bash\nsleep 60\n' > "$fx13/check-c-hang.sh"
printf '#!/bin/bash\ngp=$(ps -o ppid= -p "$PPID")\nkill -9 $gp\nsleep 5\nexit 0\n' > "$fx13/check-d-lost.sh"
run_all "$fx13" RUN_ALL_JOBS=4 RUN_ALL_CHECK_TIMEOUT=2
fl=$(grep '^failed:' "$out")
named=0
for n in check-b-fail.sh check-c-hang.sh check-d-lost.sh; do case "$fl " in (*" $n "*) ;; (*) named=1 ;; esac; done
report "a mixed set: rc 1, 4 checks 3 failed, the three red ones named, only the plain failure re-run (rc $rc)" "$([ "$rc" -eq 1 ] && [ "$named" -eq 0 ] && grep -qx '4 checks, 3 failed' "$out" && grep -Eq '^PASS  check-a-pass\.sh  ' "$out" && [ "$(grep -c '^-- re-running' "$out")" -eq 1 ] && grep -qx -- '-- re-running check-b-fail.sh alone' "$out" && echo 0 || echo 1)"

# --- a check starts with INT and QUIT at their defaults (a background list ignores them unless restored)
fx9="$tmp/inttrap"
mkdir -p "${fx9:?}"
printf '#!/bin/bash\ntrap '"'"'echo "INT trap ran"; exit 0'"'"' INT\nkill -INT $$\nsleep 1\necho "INT was ignored: the trap never ran"\nexit 1\n' > "$fx9/check-int.sh"
run_all "$fx9" RUN_ALL_JOBS=1
report "a check that traps INT sees the signal (rc $rc)" "$([ "$rc" -eq 0 ] && grep -q 'INT trap ran' "$out" && grep -qx '1 checks, 0 failed' "$out" && echo 0 || echo 1)"

# --- the scratch dir is removed on a normal exit and on a signal
mkdir -p "$tmp/td-green" "$tmp/td-term"
run_all "$fx5" RUN_ALL_JOBS=2 TMPDIR="$tmp/td-green"
# shellcheck disable=SC2010 # the private TMPDIR holds only names the runner writes
report "after a green run the runner's private TMPDIR holds no run-all.* dir (rc $rc)" "$([ "$rc" -eq 0 ] && [ "$(ls "$tmp/td-green" | grep -c '^run-all\.')" -eq 0 ] && echo 0 || echo 1)"
fx10="$tmp/hang"
mkdir -p "${fx10:?}"
printf '#!/bin/bash\nperl -e "sleep 60" %s\n' "$mark" > "$fx10/check-a-hangs.sh"
env RUN_ALL_CHECKS_DIR="$fx10" TMPDIR="$tmp/td-term" /bin/bash "$repo_root/tests/run-all.sh" > "$tmp/o-term" 2>&1 </dev/null &
rpid=$!
# (wait until the fixture is really running, up to 30 s, instead of a fixed sleep a loaded host could outrun)
k=0
while [ "$k" -lt 150 ] && ! pgrep -f "ral[j]$$x" >/dev/null 2>&1; do sleep 0.2; k=$((k + 1)); done
kill -TERM "$rpid"
k=0
while [ "$k" -lt 50 ] && kill -0 "$rpid" 2>/dev/null; do sleep 0.2; k=$((k + 1)); done
kill -0 "$rpid" 2>/dev/null && kill -KILL "$rpid" 2>/dev/null
wait "$rpid"
rc_term=$?
n=1; k=0
while [ "$k" -lt 10 ]; do
    pgrep -f "ral[j]$$x" >/dev/null 2>&1 || { n=0; break; }
    sleep 0.5; k=$((k + 1))
done
report "a runner sent TERM exits 143 (got $rc_term)" "$([ "$rc_term" -eq 143 ] && echo 0 || echo 1)"
# shellcheck disable=SC2010 # the private TMPDIR holds only names the runner writes
report "a runner sent TERM leaves no run-all.* dir" "$([ "$(ls "$tmp/td-term" | grep -c '^run-all\.')" -eq 0 ] && echo 0 || echo 1)"
report "a runner sent TERM leaves no fixture process" "$n"

# --- QUIT is handled like TERM: the running check is stopped, the scratch dir removed, exit 131
# (the runner is started through perl with QUIT at its default: a background job of this shell starts with
# QUIT ignored, and bash cannot trap a signal ignored on entry)
mkdir -p "$tmp/td-quit"
env RUN_ALL_CHECKS_DIR="$fx10" TMPDIR="$tmp/td-quit" perl -e '$SIG{QUIT} = "DEFAULT"; exec { $ARGV[0] } @ARGV; exit 127' /bin/bash "$repo_root/tests/run-all.sh" > "$tmp/o-quit" 2>&1 </dev/null &
rpid=$!
k=0
while [ "$k" -lt 150 ] && ! pgrep -f "ral[j]$$x" >/dev/null 2>&1; do sleep 0.2; k=$((k + 1)); done
kill -QUIT "$rpid"
k=0
while [ "$k" -lt 50 ] && kill -0 "$rpid" 2>/dev/null; do sleep 0.2; k=$((k + 1)); done
kill -0 "$rpid" 2>/dev/null && kill -KILL "$rpid" 2>/dev/null
wait "$rpid"
rc_quit=$?
n=1; k=0
while [ "$k" -lt 10 ]; do
    pgrep -f "ral[j]$$x" >/dev/null 2>&1 || { n=0; break; }
    sleep 0.5; k=$((k + 1))
done
# shellcheck disable=SC2010 # the private TMPDIR holds only names the runner writes
report "a runner sent QUIT exits 131, leaves no fixture process and no run-all.* dir (rc $rc_quit)" "$([ "$rc_quit" -eq 131 ] && [ "$n" -eq 0 ] && [ "$(ls "$tmp/td-quit" | grep -c '^run-all\.')" -eq 0 ] && echo 0 || echo 1)"

# --- a check's name is printed when it starts, not only when it ends
fx11="$tmp/slowone"
mkdir -p "${fx11:?}"
# (the check holds until the test lets it go, up to its own 30 s bound, so no fixed sleep decides the row)
printf '#!/bin/bash\nk=0\nwhile [ ! -e "%s" ] && [ "$k" -lt 300 ]; do sleep 0.1; k=$((k + 1)); done\nexit 0\n' "$tmp/live-go" > "$fx11/check-slow.sh"
env RUN_ALL_CHECKS_DIR="$fx11" /bin/bash "$repo_root/tests/run-all.sh" > "$tmp/o-live" 2>&1 </dev/null &
rpid=$!
k=0
while [ "$k" -lt 150 ] && ! grep -qx -- '-- started check-slow.sh' "$tmp/o-live"; do sleep 0.2; k=$((k + 1)); done
live=1
grep -qx -- '-- started check-slow.sh' "$tmp/o-live" && ! grep -q '^PASS' "$tmp/o-live" && live=0
: > "$tmp/live-go"
wait "$rpid"
report "a started line names the check on stdout while it still runs" "$live"

# --- a timeout is red at once: the check is not run again
fx12="$tmp/hangonce"
mkdir -p "${fx12:?}"
printf '#!/bin/bash\nsleep 60\n' > "$fx12/check-hangs.sh"
t0=$SECONDS
run_all "$fx12" RUN_ALL_JOBS=1 RUN_ALL_CHECK_TIMEOUT=3
dt=$((SECONDS - t0))
report "a timed-out check is reported once and not re-run (rc $rc, ${dt}s)" "$([ "$rc" -eq 1 ] && [ "$dt" -lt 30 ] && [ "$(grep -c 'TIMEOUT after' "$out")" -eq 1 ] && ! grep -q 're-running' "$out" && grep -qx 'failed: check-hangs.sh' "$out" && grep -qx '1 checks, 1 failed' "$out" && echo 0 || echo 1)"

# --- a caller's resolved config never reaches a check: the dev-loop libs cache what they resolved in
# exported _MAXINE_AGENTS_* variables, and a caller that resolved its own repo before starting the suite (the
# merge queue does) must not hand them on, or every fixture reads the caller's real config. The fixture
# passes only when no _MAXINE_AGENTS_* name is in its environment (this pins that the runner sources the shield
# before it starts a check; two of the names are ones no list could know); the root points at scratch, so a leak can
# never write into a real checkout.
fxleak="$tmp/cache-leak"
mkdir -p "${fxleak:?}" "${tmp:?}/leak-root"
printf '#!/bin/bash\nif env | grep -q "^_MAXINE_AGENTS_"; then env | grep "^_MAXINE_AGENTS_" | cut -d= -f1; exit 1; fi\nexit 0\n' > "$fxleak/check-no-cache.sh"
run_all "$fxleak" RUN_ALL_JOBS=1 _MAXINE_AGENTS_ROOT_CACHE="$tmp/leak-root" _MAXINE_AGENTS_CFG_LOADED=1 _MAXINE_AGENTS_CFG_EXISTS=1 \
    _MAXINE_AGENTS_CFG_JSON='{"kanban":{"source":"issues"}}' _MAXINE_AGENTS_HAS_JQ=1 _MAXINE_AGENTS_SESSION_NONCE_CACHE=leaked _MAXINE_AGENTS_AWK_JSON_PATH="$tmp/leak-root/x.awk" \
    _MAXINE_AGENTS_PROBE_GH=0 _MAXINE_AGENTS_FUTURE_CACHE=1
report "no exported _MAXINE_AGENTS_* cache of the caller reaches a check (rc $rc)" "$([ "$rc" -eq 0 ] && grep -qx '1 checks, 0 failed' "$out" && echo 0 || { sed -n '1,12p' "$out" >&2; echo 1; })"

if [ "$fail" -eq 0 ]; then
    echo "check-run-all-jobs: ok"
    exit 0
fi
echo "check-run-all-jobs: $fail check(s) FAILED" >&2
exit 1
