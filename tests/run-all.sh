#!/bin/bash
# tests/run-all.sh — the plugins-repo test gate (LOOP3). Discovers every
# tests/check-*.sh selftest (LC_ALL=C-sorted, so ordering is deterministic
# across machines/locales), runs each under EXPLICIT /bin/bash, and prints
# a per-check pass/fail line with timing plus a final summary. This is the repo's gate, enforced locally
# (`.claude/maxine-agents.json` gate.test; the release runs from merge.postMerge).
# The Actions workflow (.github/workflows/tests.yml) also invokes this, but
# GitHub Actions is disabled on this repo, so CI does not run it. The public repository's
# workflow, kept here as publish/ci.yml, runs it in slices (RUN_ALL_SHARD).
#
# RUN_ALL_CHECKS_DIR (default: this directory) points discovery at another
# checks dir -- the seam tests/check-run-all-stdin.sh uses to run this runner
# against a fixture instead of the real suite.
#
# RUN_ALL_CHECK_TIMEOUT (seconds, default 3000, 1..86400) is the wall ceiling of ONE check (LOOP335): a check
# that outlives it is killed with its whole process group (plugins/maxine-agents/lib/bounded.sh: TERM,
# then KILL; a spinning grandchild such as a hook goes too), reported `FAIL  <check>  (TIMEOUT
# after Ns)`, counted as a failure, and the run goes on to the next check. A hook spinning on a
# 70 KB input stalled an unattended gate ~8 h with nothing reporting it. The default is about 3x
# the slowest clean check measured on the dev host under load (check-handoff-push.sh, 946 s).
#
# RUN_ALL_JOBS (default 4, 1..64, LOOP490) is how many checks run at once; 1 runs them one after another
# under the same re-run rule. Each check keeps its own bound and writes its output (stderr folded into
# stdout) to its own scratch file, printed whole when it ends; `-- started <name>` is printed live when it
# is launched. After the parallel pass every plain failure is run again alone, one at a time, and the
# re-run's verdict stands; a check that passed only on the re-run is named on one summary line (those are
# load-sensitive). A TIMEOUT is red at once and not re-run; so is a check with no result after the ceiling
# plus 5 s, reported `FAIL <check> (no result recorded)`, and the run goes on.
#
# RUN_ALL_SHARD (default unset) has the shape `<i>/<n>` with 1 <= i <= n <= 64. It keeps every n-th check of
# the sorted list, starting at the i-th, so n runs with i = 1..n cover the suite once. Unset or empty runs
# every check; any other value exits 2 before a check starts. The variable is removed from the environment
# before checks start, so a check that runs this runner on its own fixture sees its whole list. A slice that
# holds no check exits 1.
# When the checks dir holds lib/check-seconds.txt (one "<check> <seconds>" line each; # lines and malformed
# lines are skipped), a sliced run balances by seconds instead: the checks, heaviest first and then by name,
# each go to the slice with the fewest seconds so far (ties to the lowest slice), and a slice starts its
# heaviest check first. A check the file does not name weighs 10 seconds; a line naming no check is ignored.
# The same list and file give the same slices on every host. An unsliced run never reads the file.
#
# The rules that decide the exit status:
#   - Green only by count: exit 0 iff the checks with a recorded PASS equal the checks in this run's slice
#     (the whole discovered list when no slice is set); a sliced run whose slice is empty exits 1. Any
#     other ending, an early exit from the polling loop included, is red, and the summary names how many
#     checks were never judged.
#   - The knobs are decimal (leading zeros read as decimal) and bounded as stated; anything else is a
#     usage error, exit 2, before any check starts.
#   - Slot state (running, judged, lost) lives in this shell, never in files; the scratch dir carries only
#     what a check's subshell hands back. A scratch dir that is missing or unwritable when looked at is
#     fatal: one message, the running checks are stopped, exit 2.
#   - Only a slot still marked running (and still a running job) is ever signalled. On INT, TERM, HUP or
#     QUIT the running checks are stopped, the scratch dir is removed, and the exit is 130, 143, 129 or 131.
# Results are files in a scratch dir under the TMPDIR every check inherits, so a check that writes there can
# change another check's verdict; checks are trusted repository code.
# A runner killed with SIGKILL cannot clean up: its running checks go on until their own ceiling.
#
# Every check runs with `</dev/null`, so a check that reads stdin cannot hang
# the run when this runner's own stdin is an open pipe that never closes
# (tests/check-run-all-stdin.sh).
#
# Stdin-safe by construction: the check-file list is fully materialized
# into a plain string BEFORE the loop starts (command substitution, not a
# pipe), and the loop is a `for` over that string, not a `while read` fed
# by a pipe — so a check that itself reads stdin (or has some other
# stdin-consuming construct) can never eat lines meant for the discovery
# loop and silently truncate the run. Procsub-free (this file is itself in
# tests/check-no-procsub.sh's scan scope).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}, no `wait -n`. Must run correctly invoked as either
# `./tests/run-all.sh` or `/bin/bash tests/run-all.sh`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)

# --- Hermetic environment isolation (marketplace-readiness) -----------------
# Tests build throwaway git repos and read their remotes. Without this they
# inherit the operator/CI box's ~/.gitconfig -- e.g. an `init.defaultBranch`
# that isn't `main` (git's own default is still `master`), or a
# `url.<mirror>.insteadOf https://github.com/` rewrite (common in corporate/
# proxied setups, and present on this project's own CI sandbox) that silently
# changes fixture branch names and the URL `git remote get-url` returns. That
# is exactly how a green-on-one-machine suite goes red on another. This setup
# now lives in tests/lib/hermetic-git.sh (LOOP64) so every check gets it
# whether run standalone or via this runner -- source it here too, so the
# runner's own process (and everything it execs) is hermetic from the start.
. "$script_dir/lib/hermetic-git.sh"   # sourcing it also drops every exported _MAXINE_AGENTS_* cache a caller handed us
# ---------------------------------------------------------------------------

# the time box (TERM then KILL of the check's process group); fail closed when it is missing
. "$script_dir/../plugins/maxine-agents/lib/bounded.sh" || { echo "run-all: cannot source plugins/maxine-agents/lib/bounded.sh" >&2; exit 2; }

usage() { echo "run-all: $1" >&2; exit 2; }

# decimal <value>: sets num to the value read as decimal (leading zeros dropped, never octal); fails on a
# non-number. More than 9 digits is read as 1000000000, above every bound, so the range check refuses it.
decimal() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    num=${1#"${1%%[!0]*}"}
    [ -n "$num" ] || num=0
    [ "${#num}" -le 9 ] || num=1000000000
}

# R2: both knobs are validated and normalised once, here, with an upper bound so ceiling + grace cannot wrap
ceiling=${RUN_ALL_CHECK_TIMEOUT:-3000}
decimal "$ceiling" || usage "RUN_ALL_CHECK_TIMEOUT must be whole seconds (got $ceiling)"
# (0 would report every check as a TIMEOUT)
[ "$num" -ge 1 ] || usage "RUN_ALL_CHECK_TIMEOUT must be at least 1 second (got $ceiling)"
[ "$num" -le 86400 ] || usage "RUN_ALL_CHECK_TIMEOUT must be at most 86400 seconds (got $ceiling)"
ceiling=$num

jobs=${RUN_ALL_JOBS-4}
decimal "$jobs" || usage "RUN_ALL_JOBS must be a whole number of jobs (got $jobs)"
[ "$num" -ge 1 ] || usage "RUN_ALL_JOBS must be at least 1 (got $jobs)"
[ "$num" -le 64 ] || usage "RUN_ALL_JOBS must be at most 64 (got $jobs)"
jobs=$num

# RUN_ALL_SHARD=<i>/<n> (1 <= i <= n <= 64) keeps every n-th check of the sorted list, starting at the i-th, so
# n runs with i = 1..n cover the suite once; unset or empty keeps them all; a slice that holds no check exits 1.
# With a weights file the slices are balanced by seconds instead; a check it does not name weighs default_seconds.
default_seconds=10
shard=${RUN_ALL_SHARD:-}
shard_i=1
shard_n=1
if [ -n "$shard" ]; then
    case "$shard" in
        (*/*/*|*[!0-9/]*) usage "RUN_ALL_SHARD must be <i>/<n> (got $shard)" ;;
        (*/*) ;;
        (*) usage "RUN_ALL_SHARD must be <i>/<n> (got $shard)" ;;
    esac
    decimal "${shard%/*}" || usage "RUN_ALL_SHARD must be <i>/<n> (got $shard)"
    shard_i=$num
    decimal "${shard#*/}" || usage "RUN_ALL_SHARD must be <i>/<n> (got $shard)"
    shard_n=$num
    [ "$shard_n" -ge 1 ] && [ "$shard_n" -le 64 ] || usage "RUN_ALL_SHARD needs 1 <= n <= 64 (got $shard)"
    [ "$shard_i" -ge 1 ] && [ "$shard_i" -le "$shard_n" ] || usage "RUN_ALL_SHARD needs 1 <= i <= n (got $shard)"
fi
# the slice applies to this run's list; a check that runs this runner on its own fixture sees its whole list
unset RUN_ALL_SHARD

checks_dir=${RUN_ALL_CHECKS_DIR:-$script_dir}
checks=$(find "$checks_dir" -maxdepth 1 -type f -name 'check-*.sh' 2>/dev/null | LC_ALL=C sort)

# A sliced run with a weights file balances its slices by seconds; every line becomes "<slice><tab><path>", heaviest first
tab=$(printf '\t')
weights="$checks_dir/lib/check-seconds.txt"
weighted=""
if [ -n "$shard" ] && [ -f "$weights" ]; then
    weighted=1
    checks=$(printf '%s\n' "$checks" | RUN_ALL_WEIGHTS="$weights" awk -v def="$default_seconds" '
        BEGIN { wf = ENVIRON["RUN_ALL_WEIGHTS"]
                while ((getline l < wf) > 0) { n = split(l, f, " "); if (n == 2 && f[1] !~ /^#/ && f[2] ~ /^[0-9]+$/) w[f[1]] = f[2] + 0 } }
        $0 != "" { name = $0; sub(/.*\//, "", name); printf "%d\t%s\t%s\n", (name in w) ? w[name] : def, name, $0 }' \
        | LC_ALL=C sort -t "$tab" -k1,1nr -k2,2 \
        | awk -v n="$shard_n" '
        { split($0, f, "\t"); p = substr($0, length(f[1]) + length(f[2]) + 3); s = 1
          for (k = 2; k <= n; k++) if (load[k] + 0 < load[s] + 0) s = k
          load[s] += f[1]; printf "%d\t%s\n", s, p }')
fi

# Per-slot state, in this shell only (R3): st[i] is run | pass | fail (to re-run) | red | waited, pid[i]
# its subshell, t0[i] its start. count, passed and fail feed the R1 count at the end.
count=0
passed=0
fail=0
fail_names=""

# scratch dir for what a check's subshell hands back: <tag>.out (its output) and <tag>.rc ("<rc> <elapsed>")
scratch=$(mktemp -d "${TMPDIR:-/tmp}/run-all.XXXXXX") || { echo "run-all: mktemp failed" >&2; exit 2; }

# R4: signal a slot only while it is marked running here AND bash still lists its pid as a running job, so
# a pid that was judged, lost, waited or reaped is never signalled
stop_running() {
    _live=$(jobs -rp 2>/dev/null)
    _i=0
    while [ "$_i" -lt "$count" ]; do
        if [ "${st[_i]:-}" = run ] && [ -n "${pid[_i]:-}" ]; then
            for _p in $_live; do
                [ "$_p" = "${pid[_i]}" ] && kill "$_p" 2>/dev/null
            done
        fi
        _i=$((_i + 1))
    done
}
cleanup() {
    stop_running
    rm -rf "${scratch:?}"
}
trap cleanup EXIT
on_int() { exit 130; }
trap on_int INT
on_term() { exit 143; }
trap on_term TERM
on_hup() { exit 129; }
trap on_hup HUP
on_quit() { exit 131; }
trap on_quit QUIT

# R3: the scratch dir must exist and be writable whenever the parent looks; otherwise the run stops here
scratch_ok() {
    [ -d "$scratch" ] && [ -w "$scratch" ] && return 0
    echo "run-all: the scratch dir $scratch is missing or not writable; stopping the run" >&2
    exit 2
}

sig_reset=""
if command -v perl >/dev/null 2>&1; then sig_reset=1; fi

# launch <slot> <tag>: start check <slot> in the background, its output to $scratch/<tag>.out and
# "<rc> <elapsed>" to $scratch/<tag>.rc (renamed into place last, so its presence means done)
launch() {
    pid[$1]=""
    st[$1]=run
    t0[$1]=$SECONDS
    (
        _start=$SECONDS
        # (a background list in a shell without job control starts with INT and QUIT ignored, and a check
        # that traps them would never see them: put the defaults back before the check starts)
        if [ -n "$sig_reset" ]; then
            devloop_bounded "$ceiling" perl -e '$SIG{INT} = "DEFAULT"; $SIG{QUIT} = "DEFAULT"; exec { $ARGV[0] } @ARGV; exit 127' /bin/bash "${paths[$1]}" >"$scratch/$2.out" 2>&1 </dev/null
        else
            devloop_bounded "$ceiling" /bin/bash "${paths[$1]}" >"$scratch/$2.out" 2>&1 </dev/null
        fi
        _rc=$?
        printf '%s %s\n' "$_rc" "$((SECONDS - _start))" > "$scratch/$2.rc.t"
        mv "$scratch/$2.rc.t" "$scratch/$2.rc"
    ) &
    pid[$1]=$!
}

# judge <slot> <tag>: print one ended check whole and set verdict to pass | fail | timeout | lost
judge() {
    _rc=""
    _el=""
    read -r _rc _el 2>/dev/null < "$scratch/$2.rc"
    echo "-- running ${names[$1]}"
    cat "$scratch/$2.out" 2>/dev/null
    case "$_rc:$_el" in (*[!0-9:]*|:*|*:) _rc="" ;; esac
    if [ -z "$_rc" ]; then
        # fail closed: a missing, unreadable or non-numeric result is a failure, never another check's verdict
        verdict=lost
        echo "FAIL  ${names[$1]}  (no result recorded)"
    elif [ "$_rc" -eq 124 ] && [ "$_el" -ge "$ceiling" ]; then
        # (124 is the box's bound; a check that exits 124 by itself before the ceiling is reported as its exit)
        verdict=timeout
        echo "FAIL  ${names[$1]}  (TIMEOUT after ${_el}s)"
    elif [ "$_rc" -eq 0 ]; then
        verdict=pass
        echo "PASS  ${names[$1]}  (${_el}s)"
    else
        verdict=fail
        echo "FAIL  ${names[$1]}  (${_el}s, exit $_rc)"
    fi
    echo ""
}

# red <slot>: record a failure that stands
red() {
    st[$1]=red
    fail=$((fail + 1))
    fail_names="$fail_names ${names[$1]}"
}

# settle <slot>: judge a slot of the parallel pass (its result file is there, or it is lost) and record it
settle() {
    judge "$1" "$1"
    case "$verdict" in
        (pass) st[$1]=pass; passed=$((passed + 1)) ;;
        (fail) st[$1]=fail; failed_idx="$failed_idx $1" ;;
        (*) red "$1" ;;  # R5: a TIMEOUT or a lost slot is red at once and not re-run
    esac
    running=$((running - 1))
    ended=$((ended + 1))
}

# Split the materialized list on newlines only, so a check path containing a
# space is not word-split into two nonexistent paths.
_saved_ifs=$IFS
total=0
IFS='
'
for check in $checks; do
    IFS=$_saved_ifs
    slot=""
    if [ -n "$weighted" ]; then
        slot=${check%%"$tab"*}
        check=${check#*"$tab"}
    fi
    [ -e "$check" ] || continue
    total=$((total + 1))
    if [ -n "$weighted" ]; then
        [ "$slot" -eq "$shard_i" ] || continue
    else
        [ $(((total - 1) % shard_n)) -eq $((shard_i - 1)) ] || continue
    fi
    paths[$count]=$check
    names[$count]=$(basename "$check")
    count=$((count + 1))
done
IFS=$_saved_ifs
if [ -n "$shard" ] && [ "$count" -eq 0 ]; then
    echo "run-all: slice $shard_i/$shard_n of $total holds no check" >&2
    exit 1
fi

# parallel pass: up to $jobs checks at once, each printed whole when it ends (no `wait -n` in bash 3.2: poll)
lost_grace=5
failed_idx=""
next=0
running=0
ended=0
while [ "$ended" -lt "$count" ]; do
    scratch_ok
    while [ "$running" -lt "$jobs" ] && [ "$next" -lt "$count" ]; do
        echo "-- started ${names[$next]}"
        launch "$next" "$next"
        next=$((next + 1))
        running=$((running + 1))
    done
    progressed=0
    i=0
    while [ "$i" -lt "$next" ]; do
        if [ "${st[i]}" = run ]; then
            if [ -f "$scratch/$i.rc" ]; then
                settle "$i"
                progressed=1
            elif [ $((SECONDS - t0[i])) -gt $((ceiling + lost_grace)) ]; then
                # R5: no result after the ceiling plus the grace (a missing scratch dir is fatal, not a lost slot)
                scratch_ok
                settle "$i"
                progressed=1
            fi
        fi
        i=$((i + 1))
    done
    [ "$progressed" -eq 1 ] || sleep 0.2
done

# every plain failure is run again alone, one at a time; the re-run's verdict stands
rerun_passed=""
for i in $failed_idx; do
    scratch_ok
    echo "-- re-running ${names[$i]} alone"
    launch "$i" "r$i"
    wait "${pid[$i]}" 2>/dev/null
    st[$i]=waited  # R4: off the running list the moment it is waited
    scratch_ok
    judge "$i" "r$i"
    if [ "$verdict" = pass ]; then
        st[$i]=pass
        passed=$((passed + 1))
        rerun_passed="$rerun_passed ${names[$i]}"
    else
        red "$i"
    fi
done

# R1: the exit status comes from counting passes; a check never judged keeps the run red
unjudged=$((count - passed - fail))
slice=""
[ -z "$shard" ] || slice=" (slice $shard_i/$shard_n of $total)"
if [ "$count" -eq 0 ]; then
    echo "0 checks, ok$slice"
elif [ "$unjudged" -eq 0 ]; then
    echo "$count checks, $fail failed$slice"
else
    echo "$count checks, $fail failed, $unjudged never judged$slice"
fi
[ -z "$rerun_passed" ] || echo "passed only on the serial re-run:$rerun_passed"
[ -z "$fail_names" ] || echo "failed:$fail_names" >&2
if [ "$passed" -eq "$count" ]; then
    exit 0
fi
exit 1
