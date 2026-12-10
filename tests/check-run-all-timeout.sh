#!/bin/bash
# tests/check-run-all-timeout.sh -- the per-check wall ceiling of tests/run-all.sh (LOOP335). A hook that
# spun on a 70 KB input held an unattended gate run for ~8 h with nothing reporting it; run-all now boxes
# each check (RUN_ALL_CHECK_TIMEOUT) and kills its whole process group at the ceiling. Runs run-all.sh
# against a fixture checks dir (RUN_ALL_CHECKS_DIR), never the real suite, with a 2 s ceiling:
#   - a check that sleeps past the ceiling, with a child that sleeps too, is reported
#     `FAIL  <check>  (TIMEOUT after Ns)` and the run exits non-zero;
#   - the check after it still runs, and a fast passing check is reported PASS;
#   - no fixture process survives (found by a unique marker in its argv);
#   - a non-numeric ceiling is refused.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/run-all-timeout-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# a marker unique to this run, carried in the argv of every fixture sleep (the pattern below is built so it
# never matches the pgrep itself: the marker is split in the pattern)
mark="ratofx$$x${RANDOM}"
cleanup() { pkill -KILL -f "$mark" 2>/dev/null; rm -rf "${tmp:?}"; }
trap cleanup EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

if ! grep -q 'RUN_ALL_CHECKS_DIR' "$repo_root/tests/run-all.sh" || ! grep -q 'RUN_ALL_CHECK_TIMEOUT' "$repo_root/tests/run-all.sh"; then
    echo "FAIL - tests/run-all.sh lacks the RUN_ALL_CHECKS_DIR seam or the RUN_ALL_CHECK_TIMEOUT ceiling; refusing to run it" >&2
    echo "check-run-all-timeout: 1 check(s) FAILED" >&2
    exit 1
fi

fx="$tmp/checks"
mkdir -p "${fx:?}"
# a: hangs past the ceiling, with a backgrounded child that sleeps too (the grandchild a hook would be)
printf '#!/bin/bash\nperl -e "sleep 30" %s-child &\nperl -e "sleep 30" %s-parent\n' "$mark" "$mark" > "$fx/check-a-hangs.sh"
# b: the check after the hang, which must still run
printf '#!/bin/bash\necho "b ran" > "%s/b-ran"\nexit 0\n' "$tmp" > "$fx/check-b-after.sh"
# c: fast and passing
printf '#!/bin/bash\nexit 0\n' > "$fx/check-c-fast.sh"

out="$tmp/out"
t0=$SECONDS
RUN_ALL_CHECKS_DIR="$fx" RUN_ALL_CHECK_TIMEOUT=2 /bin/bash "$repo_root/tests/run-all.sh" > "$out" 2>&1 </dev/null
rc=$?
dt=$((SECONDS - t0))
report "run-all exits non-zero when a check times out (rc $rc)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
report "the hung check is reported FAIL ... (TIMEOUT after Ns)" "$(grep -Eq '^FAIL  check-a-hangs\.sh  \(TIMEOUT after [0-9]+s\)$' "$out" && echo 0 || echo 1)"
report "the check after the hang still ran and passed" "$([ -f "$tmp/b-ran" ] && grep -Eq '^PASS  check-b-after\.sh  \([0-9]+s\)$' "$out" && echo 0 || echo 1)"
report "a fast passing check is unaffected" "$(grep -Eq '^PASS  check-c-fast\.sh  \([0-9]+s\)$' "$out" && echo 0 || echo 1)"
report "the summary counts the timeout as a failure" "$(grep -q '^3 checks, 1 failed$' "$out" && echo 0 || echo 1)"
# (wall time by nature: the fixture sleeps, so it burns no CPU to bound. Below the fixture's 30 s sleep is the proof the
# box killed it; 25 s leaves a loaded host 23 s of slack over the 2 s ceiling)
report "the run returned before the fixture's 30 s sleep could end (${dt}s)" "$([ "$dt" -lt 25 ] && echo 0 || echo 1)"
# the box TERMs the group at the bound and KILLs it a second later: allow it 3 s to finish
n=1; k=0
while [ "$k" -lt 6 ]; do
    pgrep -f "rato[f]x$$x" >/dev/null 2>&1 || { n=0; break; }
    sleep 0.5; k=$((k + 1))
done
report "no fixture process (the hung check or its child) survives the timeout" "$n"

out2=$(RUN_ALL_CHECKS_DIR="$fx" RUN_ALL_CHECK_TIMEOUT=2s /bin/bash "$repo_root/tests/run-all.sh" 2>&1 </dev/null); rc=$?
case "$rc:$out2" in "2:"*"whole seconds"*) report "a non-numeric RUN_ALL_CHECK_TIMEOUT is refused (exit 2)" 0 ;; *) report "non-numeric ceiling (got $rc: $out2)" 1 ;; esac
out3=$(RUN_ALL_CHECKS_DIR="$fx" RUN_ALL_CHECK_TIMEOUT=0 /bin/bash "$repo_root/tests/run-all.sh" 2>&1 </dev/null); rc=$?
case "$rc:$out3" in "2:"*"at least 1 second"*) report "a zero RUN_ALL_CHECK_TIMEOUT is refused (exit 2)" 0 ;; *) report "zero ceiling (got $rc: $out3)" 1 ;; esac

if [ "$fail" -eq 0 ]; then
    echo "check-run-all-timeout: ok"
    exit 0
fi
echo "check-run-all-timeout: $fail check(s) FAILED" >&2
sed 's/^/  | /' "$out" >&2
exit 1
