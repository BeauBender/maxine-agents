#!/bin/bash
# tests/check-cleanup-live-process-gate.sh -- selftest for the live-process
# gate and the worktree.reaper switch of
# plugins/maxine-agents/hooks/cleanup-agent-worktrees.sh (LOOP143).
#
# A reaper must prove no live process is inside a worktree before removing
# it; an unanswerable liveness check means KEEP. The live cases use REAL
# processes (`(cd "$wt" && exec sleep 60) &`), never a mocked lsof. They SKIP
# (with a printed reason) when this host has no usable lsof; the "could not
# tell = keep" cases point the hook at a missing/hanging/useless snapshot
# command through REAP_SNAPSHOT_CMD, so they run everywhere.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/cleanup-agent-worktrees.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-cleanup-gate-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
sleeper_pids=""
cleanup() {
    for p in $sleeper_pids; do kill "$p" 2>/dev/null; done
    rm -rf "${tmp:?}"
}
trap cleanup EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
        [ ! -f "$tmp/last-run" ] || sed 's/^/    /' "$tmp/last-run" >&2
    fi
}
# recorded <name> <command>: writes $tmp/<name>, which runs the command and keeps what it saw (exit code, output, the
# repository's sweep log) in $tmp/last-run, printed by a failing row.
recorded() {
    cat > "$tmp/$1" <<WRAPEOF
#!/bin/bash
log="\$(cd "\$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd -P)/.claude/.subagentstop.log"
f="$tmp/run.\$\$"
"$2" "\$@" > "\$f.out" 2> "\$f.err"
rc=\$?
cat "\$f.out"
cat "\$f.err" >&2
{ echo "last run: ${2##*/} \$* (exit \$rc)"; echo "output:"; cat "\$f.out" "\$f.err"; echo "log:"; tail -n 20 "\$log" 2>/dev/null; } > "\$f"
mv "\$f" "$tmp/last-run"
exit "\$rc"
WRAPEOF
    chmod +x "$tmp/$1"
}
skip() { echo "SKIP - $1 ($2)"; }

[ -x "$hook" ] || report "cleanup-agent-worktrees.sh is executable" 1
recorded hook "$hook"; hook="$tmp/hook"

# --- helpers ---------------------------------------------------------------
# new_repo <dir> [config-json]: fixture repo with dev-loop enabled.
new_repo() {
    if [ "$#" -ge 2 ]; then
        make_fixture_repo "$1" "$2"
    else
        make_fixture_repo "$1" '{"enabled": true}'
    fi
}
# add_wt <repo> <id>: registered agent worktree; prints nothing.
add_wt() {
    mkdir -p "$1/.claude/worktrees"
    git -C "$1" worktree add -q -b "worktree-agent-$2" "$1/.claude/worktrees/agent-$2" >/dev/null 2>&1
}
# start_sleeper <dir>: a real, non-ancestor process whose cwd is <dir>.
sleeper_pid=""
start_sleeper() {
    (cd "$1" && exec sleep 60) &
    sleeper_pid=$!
    sleeper_pids="$sleeper_pids $sleeper_pid"
    n=0
    while [ "$n" -lt 40 ]; do
        [ "$(ps -o comm= -p "$sleeper_pid" 2>/dev/null | tr -d ' ')" = "sleep" ] && break
        sleep 0.05
        n=$((n + 1))
    done
}
stop_sleeper() {
    kill "$sleeper_pid" 2>/dev/null
    wait "$sleeper_pid" 2>/dev/null
}
# run_hook <hook-path> <repo-or-link> <payload> [VAR=val ...]
run_hook() {
    h="$1"; r="$2"; payload="$3"; shift 3
    printf '%s' "$payload" | (cd "$r" && env "$@" "$h" 2>&1)
}
auditlog() { cat "$1/.claude/.subagentstop.log" 2>/dev/null; }

have_lsof=1
command -v lsof >/dev/null 2>&1 || have_lsof=0
live_ok=$have_lsof
live_reason="lsof not found on PATH"
if [ "$have_lsof" -eq 1 ]; then
    # Probe: can this host's lsof actually see a sleeper's cwd?
    probe="$tmp/probe"
    mkdir -p "$probe"
    start_sleeper "$probe"
    if lsof -d cwd -F pcn 2>/dev/null | grep -q "^n$probe\$"; then
        live_ok=1
    else
        live_ok=0
        live_reason="lsof cannot see a child process's cwd here"
    fi
    stop_sleeper
fi

# ===========================================================================
# 1. Scoped teardown keeps a worktree a live process is inside; removes it
#    once the process is gone.
# ===========================================================================
if [ "$live_ok" -eq 1 ]; then
    w1="$tmp/w1"
    new_repo "$w1"
    add_wt "$w1" g1
    wt1="$w1/.claude/worktrees/agent-g1"
    start_sleeper "$wt1"
    out=$(run_hook "$hook" "$w1" '{"agent_id":"g1"}')
    report "live sleep inside the worktree: scoped teardown KEEPS it" "$([ -d "$wt1" ] && echo 0 || echo 1)"
    auditlog "$w1" | grep -q "keep:.*agent-g1.*pid=$sleeper_pid"
    report "live sleep inside the worktree: audit line names the pid" "$?"
    git -C "$w1" worktree list --porcelain | grep -q "agent-g1"
    report "live sleep inside the worktree: still registered" "$?"
    stop_sleeper
    out=$(run_hook "$hook" "$w1" '{"agent_id":"g1"}')
    report "after the sleep is killed: scoped teardown REMOVES it" "$([ ! -d "$wt1" ] && echo 0 || echo 1)"
else
    skip "live sleep keeps the scoped worktree" "$live_reason"
fi

# ===========================================================================
# 2. The hook's own ancestry is not "another process": a parent shell whose
#    cwd is inside the worktree does not block removal.
# ===========================================================================
if [ "$live_ok" -eq 1 ]; then
    w2="$tmp/w2"
    new_repo "$w2"
    add_wt "$w2" g2
    wt2="$w2/.claude/worktrees/agent-g2"
    printf '{"agent_id":"g2"}' | (cd "$wt2" && "$hook" >/dev/null 2>&1; exit $?)
    report "ancestor shell with cwd inside the worktree is excluded (removed)" "$([ ! -d "$wt2" ] && echo 0 || echo 1)"
else
    skip "ancestry exclusion" "$live_reason"
fi

# ===========================================================================
# 3. Symlinked spelling: the hook reached through a symlink to the repo
#    (so its orphan sweep sees the worktree under the link's spelling, while
#    lsof reports the physical path) still keeps it.
# ===========================================================================
if [ "$live_ok" -eq 1 ]; then
    mkdir -p "$tmp/w3"
    new_repo "$tmp/w3/real"
    ln -s "$tmp/w3/real" "$tmp/w3/link"
    add_wt "$tmp/w3/real" g3
    wt3="$tmp/w3/real/.claude/worktrees/agent-g3"
    start_sleeper "$tmp/w3/link/.claude/worktrees/agent-g3"
    out=$(run_hook "$hook" "$tmp/w3/link" '{"agent_id":"g3"}')
    report "symlinked path, live sleep inside: worktree KEPT" "$([ -d "$wt3" ] && echo 0 || echo 1)"
    stop_sleeper
else
    skip "symlinked-path case" "$live_reason"
fi

# ===========================================================================
# 4. No-id stale sweep and the orphan-directory sweep go through the gate.
# ===========================================================================
if [ "$live_ok" -eq 1 ]; then
    w4="$tmp/w4"
    new_repo "$w4"
    add_wt "$w4" g4
    wt4="$w4/.claude/worktrees/agent-g4"
    start_sleeper "$wt4"
    out=$(run_hook "$hook" "$w4" '{}' REAP_STALE_HOURS=0)
    report "no-id stale sweep: live sleep inside -> KEPT" "$([ -d "$wt4" ] && echo 0 || echo 1)"
    stop_sleeper
    out=$(run_hook "$hook" "$w4" '{}' REAP_STALE_HOURS=0)
    report "no-id stale sweep: sleep gone -> removed" "$([ ! -d "$wt4" ] && echo 0 || echo 1)"

    w4b="$tmp/w4b"
    new_repo "$w4b"
    orph="$w4b/.claude/worktrees/agent-orph"
    mkdir -p "$orph"
    echo data > "$orph/file.txt"
    start_sleeper "$orph"
    out=$(run_hook "$hook" "$w4b" '{"agent_id":"nobody"}')
    report "orphan-directory sweep: live sleep inside -> KEPT" "$([ -d "$orph" ] && echo 0 || echo 1)"
    stop_sleeper
    out=$(run_hook "$hook" "$w4b" '{"agent_id":"nobody"}')
    report "orphan-directory sweep: sleep gone -> set aside in the trash" \
        "$([ ! -d "$orph" ] && [ -f "$(echo "$w4b/.claude/worktrees/.trash/agent-orph."*)/file.txt" ] && echo 0 || echo 1)"

    # the trash is emptied by the same rule: an entry set aside in 2001 stays while a process is inside
    busy="$w4b/.claude/worktrees/.trash/agent-busy.1000000000"
    mkdir -p "$busy"
    start_sleeper "$busy"
    out=$(run_hook "$hook" "$w4b" '{"agent_id":"nobody"}')
    report "trash: live sleep inside an old entry -> KEPT" "$([ -d "$busy" ] && echo 0 || echo 1)"
    cp -R "$plugin_root" "$tmp/mut4"
    sed 's/^\( *\)wts_vacant "\$t" || continue$/\1:/' "$plugin_root/lib/worktree-sweep.sh" > "$tmp/mut4/lib/worktree-sweep.sh"
    ! cmp -s "$plugin_root/lib/worktree-sweep.sh" "$tmp/mut4/lib/worktree-sweep.sh"
    report "trash: the mutation applies" "$?"
    recorded mhook4 "$tmp/mut4/hooks/cleanup-agent-worktrees.sh"
    out=$(run_hook "$tmp/mhook4" "$w4b" '{"agent_id":"nobody"}')
    report "trash: the mutant deletes it with the process inside" "$([ ! -d "$busy" ] && echo 0 || echo 1)"
    stop_sleeper
    mkdir -p "$busy"
    out=$(run_hook "$hook" "$w4b" '{"agent_id":"nobody"}')
    report "trash: sleep gone -> the old entry is deleted" "$([ ! -d "$busy" ] && echo 0 || echo 1)"
else
    skip "no-id and orphan sweeps keep a live-process worktree" "$live_reason"
fi

# ===========================================================================
# 5. "Could not tell" = keep, with one audit line: the snapshot command is
#    missing, produces nothing useful, or hangs past the bound.
# ===========================================================================
w5="$tmp/w5"
new_repo "$w5"
add_wt "$w5" g5
wt5="$w5/.claude/worktrees/agent-g5"
out=$(run_hook "$hook" "$w5" '{"agent_id":"g5"}' REAP_SNAPSHOT_CMD=/nonexistent/lsof-for-test)
report "missing lsof: worktree KEPT" "$([ -d "$wt5" ] && echo 0 || echo 1)"
n=$(auditlog "$w5" | grep -c "could not tell")
report "missing lsof: exactly one 'could not tell' audit line" "$([ "$n" -eq 1 ] && echo 0 || echo 1)"

out=$(run_hook "$hook" "$w5" '{"agent_id":"g5"}' REAP_SNAPSHOT_CMD=true)
report "snapshot that omits the hook's own pid: worktree KEPT" "$([ -d "$wt5" ] && echo 0 || echo 1)"

t0=$(date +%s)
out=$(run_hook "$hook" "$w5" '{"agent_id":"g5"}' REAP_SNAPSHOT_CMD="sleep 30" REAP_SNAPSHOT_TIMEOUT=1)
t1=$(date +%s)
report "hung snapshot: worktree KEPT" "$([ -d "$wt5" ] && echo 0 || echo 1)"
report "hung snapshot: returned within the bound (took $((t1 - t0))s)" "$([ $((t1 - t0)) -le 8 ] && echo 0 || echo 1)"
auditlog "$w5" | grep -q "could not tell.*timed out"
report "hung snapshot: audit line says it timed out" "$?"
# shellcheck disable=SC2010 # the worktree names are this test's own agent-g* fixtures
ls "$w5/.claude/worktrees" | grep -q agent-g5
report "could-not-tell cases never removed anything" "$?"

# ===========================================================================
# 6. worktree.reaper: consumer -> the hook removes nothing, one log line.
# ===========================================================================
w6="$tmp/w6"
new_repo "$w6" '{"enabled": true, "worktree": {"reaper": "consumer"}}'
add_wt "$w6" g6
wt6="$w6/.claude/worktrees/agent-g6"
orph6="$w6/.claude/worktrees/agent-orph6"
mkdir -p "$orph6"
out=$(run_hook "$hook" "$w6" '{"agent_id":"g6"}')
report "worktree.reaper=consumer: scoped teardown removes nothing" "$([ -d "$wt6" ] && echo 0 || echo 1)"
report "worktree.reaper=consumer: orphan sweep removes nothing" "$([ -d "$orph6" ] && echo 0 || echo 1)"
out=$(run_hook "$hook" "$w6" '{}' REAP_STALE_HOURS=0)
report "worktree.reaper=consumer: no-id stale sweep removes nothing" "$([ -d "$wt6" ] && echo 0 || echo 1)"
n=$(auditlog "$w6" | grep -c "consumer")
report "worktree.reaper=consumer: one log line per run (2 runs -> $n)" "$([ "$n" -eq 2 ] && echo 0 || echo 1)"
auditlog "$w6" | grep -q "removed"
report "worktree.reaper=consumer: no 'removed' line" "$([ $? -ne 0 ] && echo 0 || echo 1)"
[ -z "$(git -C "$w6" log -1 --format=%s worktree-agent-g6 | grep auto-snapshot)" ]
report "worktree.reaper=consumer: no snapshot commit either" "$?"

# default is "plugin": an explicit value of "plugin" removes as before.
w6b="$tmp/w6b"
new_repo "$w6b" '{"enabled": true, "worktree": {"reaper": "plugin"}}'
add_wt "$w6b" g6b
out=$(run_hook "$hook" "$w6b" '{"agent_id":"g6b"}')
report "worktree.reaper=plugin: removes as before" "$([ ! -d "$w6b/.claude/worktrees/agent-g6b" ] && echo 0 || echo 1)"

# ===========================================================================
# 8. Symlinked repo spelling, NO process inside (#248): the hook resolves its
#    repo root as the caller spelled it (`/tmp/..` vs `/private/tmp/..` on
#    macOS) while `git worktree list` reports physical paths. A registered
#    worktree must still be recognised as registered: left registered when
#    another agent stops, removed via `git worktree remove` (no dangling
#    registration) when its own agent stops; a true orphan is still set aside.
#    REAP_SNAPSHOT_CMD is a stub that lists only the hook's own pid, so the
#    gate sees "no process inside" without needing lsof.
# ===========================================================================
snapstub="$tmp/snapshot-stub.sh"
cat > "$snapstub" <<'STUB'
#!/bin/bash
# The hook runs this as a direct child, so $PPID is the hook's own pid.
printf 'p%s\ncstub\nn/\n' "$PPID"
STUB
chmod +x "$snapstub"
registered() { git -C "$1" worktree list --porcelain | grep -q "^worktree .*/agent-$2\$"; }

mkdir -p "$tmp/w8"
new_repo "$tmp/w8/real"
ln -s "$tmp/w8/real" "$tmp/w8/link"
add_wt "$tmp/w8/real" o8
wt8="$tmp/w8/real/.claude/worktrees/agent-o8"
out=$(run_hook "$hook" "$tmp/w8/link" '{"agent_id":"someone-else"}' REAP_SNAPSHOT_CMD="$snapstub")
report "symlinked spelling, other agent stops: registered worktree dir KEPT" "$([ -d "$wt8" ] && echo 0 || echo 1)"
registered "$tmp/w8/real" o8
report "symlinked spelling, other agent stops: worktree still registered" "$?"
auditlog "$tmp/w8/real" | grep -q "set aside orphan"
report "symlinked spelling, other agent stops: not treated as an orphan" "$([ $? -ne 0 ] && echo 0 || echo 1)"

out=$(run_hook "$hook" "$tmp/w8/link" '{"agent_id":"o8"}' REAP_SNAPSHOT_CMD="$snapstub")
report "symlinked spelling, its own agent stops: worktree dir removed" "$([ ! -d "$wt8" ] && echo 0 || echo 1)"
registered "$tmp/w8/real" o8
report "symlinked spelling, its own agent stops: registration gone (not dangling)" "$([ $? -ne 0 ] && echo 0 || echo 1)"
auditlog "$tmp/w8/real" | grep -q "removed: .*agent-o8"
report "symlinked spelling, its own agent stops: removed by the scoped teardown" "$?"

mkdir -p "$tmp/w8b"
new_repo "$tmp/w8b/real"
ln -s "$tmp/w8b/real" "$tmp/w8b/link"
orph8="$tmp/w8b/real/.claude/worktrees/agent-orph8"
mkdir -p "$orph8"
echo data > "$orph8/file.txt"
out=$(run_hook "$hook" "$tmp/w8b/link" '{"agent_id":"nobody"}' REAP_SNAPSHOT_CMD="$snapstub")
report "symlinked spelling: a true orphan directory is still set aside" "$([ ! -d "$orph8" ] && echo 0 || echo 1)"

# ===========================================================================
# 9. A listing that names the hook's own pid first and is longer than a pipe holds, as on a busy machine, is a usable
#    one: whoever looks for the pid may stop reading at the match, and the worktree must still go.
# ===========================================================================
longstub="$tmp/snapshot-long.sh"
cat > "$longstub" <<'STUB'
#!/bin/bash
printf 'p%s\ncstub\nn/\n' "$PPID"
awk 'BEGIN { for (i = 1; i <= 20000; i++) printf "p%d\ncfiller\nn/filler/%d\n", 1000000 + i, i }'
STUB
chmod +x "$longstub"
w9="$tmp/w9"
new_repo "$w9"
add_wt "$w9" g9
out=$(run_hook "$hook" "$w9" '{"agent_id":"g9"}' REAP_SNAPSHOT_CMD="$longstub")
report "long listing, the hook's own pid first: worktree removed" "$([ ! -d "$w9/.claude/worktrees/agent-g9" ] && echo 0 || echo 1)"

# ===========================================================================
# 10. Three ways to read "nobody is inside" from a check that did not finish. Each keeps the worktree, and a copy of the
#    sweep lib without that one test removes it.
# ===========================================================================
mutlib="$tmp/mut10"
cp -R "$plugin_root" "$mutlib"
recorded mhook10 "$mutlib/hooks/cleanup-agent-worktrees.sh"
# unfinished_row <id> <label> <sed-mutation> [VAR=val ...]
unfinished_row() {
    id="$1"; label="$2"; mutation="$3"; shift 3
    new_repo "$tmp/w10$id"
    add_wt "$tmp/w10$id" "g10$id"
    wt10="$tmp/w10$id/.claude/worktrees/agent-g10$id"
    out=$(run_hook "$hook" "$tmp/w10$id" "{\"agent_id\":\"g10$id\"}" "$@")
    [ -d "$wt10" ] && auditlog "$tmp/w10$id" | grep -q "could not tell"
    report "$label: worktree KEPT, 'could not tell' logged" "$?"
    sed "$mutation" "$plugin_root/lib/worktree-sweep.sh" > "$mutlib/lib/worktree-sweep.sh"
    ! cmp -s "$plugin_root/lib/worktree-sweep.sh" "$mutlib/lib/worktree-sweep.sh"
    report "$label: the mutation applies" "$?"
    # shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the tree
    out=$(run_hook "$tmp/mhook10" "$tmp/w10$id" "{\"agent_id\":\"g10$id\"}" "$@")
    report "$label: the mutant removes it" "$([ ! -d "$wt10" ] && echo 0 || echo 1)"
}
# an awk that dies on the gate's own call (the only one given wt=) and works for every other
mkdir -p "$tmp/awkbin"
cat > "$tmp/awkbin/awk" <<STUB
#!/bin/bash
case " \$* " in *" wt="*) exit 2 ;; esac
exec "$(command -v awk)" "\$@"
STUB
chmod +x "$tmp/awkbin/awk"
unfinished_row a "the gate's awk fails" 's/^\( *\)(\*) wts_log .*process list.*$/\1(*) ;;/' PATH="$tmp/awkbin:$PATH" REAP_SNAPSHOT_CMD="$snapstub"
for sig in HUP TERM; do
    printf '#!/bin/bash\nprintf "p%%s\\ncstub\\nn/\\n" "$PPID"\nkill -%s $$\n' "$sig" > "$tmp/snapshot-$sig.sh"
    chmod +x "$tmp/snapshot-$sig.sh"
    unfinished_row "$sig" "lsof killed by SIG$sig after it listed the hook" 's/"\$rc" -gt 128/"$rc" -gt 999/' REAP_SNAPSHOT_CMD="$tmp/snapshot-$sig.sh"
done
# shellcheck disable=SC2016 # $PPID belongs to the stub
printf '#!/bin/bash\nprintf "p%%s0\\ncstub\\nn/\\n" "$PPID"\n' > "$tmp/snapshot-longpid.sh"
chmod +x "$tmp/snapshot-longpid.sh"
unfinished_row pid "a listing with only a longer pid that starts with the hook's own" 's/(\*"\${nl}p\$\$\${nl}"\*)/(*"${nl}p$$"*)/' REAP_SNAPSHOT_CMD="$tmp/snapshot-longpid.sh"

# ===========================================================================
# 11. The session's cwd typed in another letter case, on a volume that ignores case: a process inside is still seen,
#     in the stopped agent's own worktree and in a directory git does not list. A copy of the sweep lib that resolves
#     paths with bash's own `pwd -P`, which keeps the case that was typed, does not see it.
# ===========================================================================
: > "$tmp/case-probe"
if [ ! -e "$tmp/CASE-PROBE" ]; then
    skip "cwd in another letter case" "this volume tells letter case apart"
elif [ "$live_ok" -eq 1 ]; then
    w11="$tmp/w11"
    new_repo "$w11"
    add_wt "$w11" g11
    wt11="$w11/.claude/worktrees/agent-g11"
    orph11="$w11/.claude/worktrees/agent-orph11"
    mkdir -p "$orph11"
    start_sleeper "$wt11"; pid11=$sleeper_pid
    start_sleeper "$orph11"
    out=$(run_hook "$hook" "$tmp/W11" '{"agent_id":"g11"}')
    report "cwd in another letter case, live sleep inside: the registered worktree is KEPT" \
        "$([ -e "$wt11/.git" ] && echo 0 || echo 1)"
    auditlog "$w11" | grep -q "keep:.*agent-g11.*pid=$pid11"
    report "cwd in another letter case, live sleep inside: audit line names the pid" "$?"
    report "cwd in another letter case, live sleep inside: the unlisted directory is KEPT" \
        "$([ -d "$orph11" ] && echo 0 || echo 1)"
    git -C "$w11" worktree remove --force "$wt11" >/dev/null 2>&1
    mutpwd="$tmp/mut11"
    cp -R "$plugin_root" "$mutpwd"
    sed 's#^WTS_PWD=/bin/pwd$#WTS_PWD=pwd#; s#^\[ -x "\$WTS_PWD" \].*#:#' "$plugin_root/lib/worktree-sweep.sh" > "$mutpwd/lib/worktree-sweep.sh"
    ! cmp -s "$plugin_root/lib/worktree-sweep.sh" "$mutpwd/lib/worktree-sweep.sh"
    report "cwd in another letter case: the mutation applies" "$?"
    recorded mhook11 "$mutpwd/hooks/cleanup-agent-worktrees.sh"
    # shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the tree
    out=$(run_hook "$tmp/mhook11" "$tmp/W11" '{}')
    report "cwd in another letter case: the mutant removes the unlisted directory with the process inside" \
        "$([ ! -d "$orph11" ] && echo 0 || echo 1)"
    stop_sleeper
    kill "$pid11" 2>/dev/null
else
    skip "cwd in another letter case" "$live_reason"
fi

# ===========================================================================
# 7. Mutation probe: a copy of the plugin with the gate neutralized turns the
#    kept cases red (removed instead of kept).
# ===========================================================================
if [ "$live_ok" -eq 1 ]; then
    mut="$tmp/mut-plugin"
    cp -R "$plugin_root" "$mut"
    recorded mhook "$mut/hooks/cleanup-agent-worktrees.sh"; mhook="$tmp/mhook"
    # the gate lives in the sweep lib the hook sources
    glib="$plugin_root/lib/worktree-sweep.sh"
    sed 's/^reap_proc_gate() {$/reap_proc_gate() { return 0/' "$glib" > "$mut/lib/worktree-sweep.sh"
    if cmp -s "$glib" "$mut/lib/worktree-sweep.sh"; then
        report "mutation probe: gate function found and neutralized" 1
    else
        report "mutation probe: gate function found and neutralized" 0
        w7="$tmp/w7"
        new_repo "$w7"
        add_wt "$w7" g7
        wt7="$w7/.claude/worktrees/agent-g7"
        start_sleeper "$wt7"
        out=$(run_hook "$mhook" "$w7" '{"agent_id":"g7"}')
        report "mutation probe: with the gate off, the live worktree is REMOVED (case 1 goes red)" "$([ ! -d "$wt7" ] && echo 0 || echo 1)"
        stop_sleeper

        mkdir -p "$tmp/w7b"
        new_repo "$tmp/w7b/real"
        ln -s "$tmp/w7b/real" "$tmp/w7b/link"
        add_wt "$tmp/w7b/real" g7b
        wt7b="$tmp/w7b/real/.claude/worktrees/agent-g7b"
        start_sleeper "$tmp/w7b/link/.claude/worktrees/agent-g7b"
        # shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the tree
        out=$(run_hook "$mhook" "$tmp/w7b/link" '{"agent_id":"g7b"}')
        report "mutation probe: with the gate off, the symlinked case is removed too (case 3 goes red)" "$([ ! -d "$wt7b" ] && echo 0 || echo 1)"
        stop_sleeper
    fi
else
    skip "mutation probe" "$live_reason"
fi

if [ "$fail" -eq 0 ]; then
    echo "check-cleanup-live-process-gate: ok"
    exit 0
fi
echo "check-cleanup-live-process-gate: $fail check(s) FAILED" >&2
exit 1
