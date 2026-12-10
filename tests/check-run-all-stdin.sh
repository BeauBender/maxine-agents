#!/bin/bash
# tests/check-run-all-stdin.sh -- guard for the open-stdin hang in the gate
# runner (LOOP37, follow-up to LOOP138/#192). A check that reads stdin
# (`cat >/dev/null`) must not hang tests/run-all.sh when run-all's own stdin
# is an open pipe that never closes (an agent's Bash tool): run-all gives
# every check `</dev/null`. Runs run-all.sh against a fixture checks dir
# (RUN_ALL_CHECKS_DIR) holding one stdin-reading check, never the real suite,
# and asserts it finishes in under 10s.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/run-all-stdin-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

fx="$tmp/checks"
mkdir -p "$fx"
cat > "$fx/check-reads-stdin.sh" <<'CHK'
#!/bin/bash
cat >/dev/null
exit 0
CHK
chmod +x "$fx/check-reads-stdin.sh"

# Fail closed: the seam must exist, or run-all.sh would run the REAL suite
# (and this very check, recursively) instead of the fixture.
if ! grep -q 'RUN_ALL_CHECKS_DIR' "$repo_root/tests/run-all.sh"; then
    echo "FAIL - tests/run-all.sh has no RUN_ALL_CHECKS_DIR seam; refusing to run it" >&2
    echo "check-run-all-stdin: 1 check(s) FAILED" >&2
    exit 1
fi

marker="$tmp/done"
out="$tmp/out"
# run-all's own stdin: an open pipe that never closes (sleep outlives the watchdog).
(sleep 30 | { RUN_ALL_CHECKS_DIR="$fx" /bin/bash "$repo_root/tests/run-all.sh" >"$out" 2>&1; echo $? > "$marker"; }) &
pid=$!
waited=0
while [ ! -f "$marker" ] && [ "$waited" -lt 10 ]; do
    sleep 1
    waited=$((waited + 1))
done
report "run-all.sh returns with an open stdin when a check reads stdin" "$([ -f "$marker" ] && echo 0 || echo 1)"
if [ -f "$marker" ]; then
    report "run-all.sh exits 0 on the fixture checks dir" "$([ "$(cat "$marker")" = "0" ] && echo 0 || echo 1)"
    report "run-all.sh ran the fixture check (and only it)" "$(grep -q '^1 checks, 0 failed' "$out" && echo 0 || echo 1)"
fi
pkill -P "$pid" 2>/dev/null
kill "$pid" 2>/dev/null
wait "$pid" 2>/dev/null

if [ "$fail" -eq 0 ]; then
    echo "check-run-all-stdin: ok"
    exit 0
fi
echo "check-run-all-stdin: $fail check(s) FAILED" >&2
exit 1
