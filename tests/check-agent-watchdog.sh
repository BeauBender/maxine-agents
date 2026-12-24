#!/bin/bash
# tests/check-agent-watchdog.sh -- selftest for
# plugins/maxine-agents/scripts/agent-watchdog.sh and
# plugins/maxine-agents/hooks/agent-spawn-ledger.sh (LOOP112).
#
# Hermetic: every scenario builds its own fixture repo (with a real
# `git worktree` at the configured worktree.root) under a scratch dir; the
# clock is faked through AGENT_WATCHDOG_NOW; no real process probes (the
# build-process probe is a fake echo + a fake lsof), no network, and no
# sleep longer than one second. Reject / red cases come FIRST, then the
# accept cases.
#
# `watch` is only ever run with --once, except in the two disposition cases
# (stale pid, already armed) that bound the loop through the
# AGENT_WATCHDOG_MAX_PASSES seam with a 1-second poll.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
plugin_root="$repo_root/plugins/maxine-agents"
wd="$plugin_root/scripts/agent-watchdog.sh"
hook="$plugin_root/hooks/agent-spawn-ledger.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-agent-watchdog-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
export GIT_CEILING_DIRECTORIES="$tmp"
export LOOP_TELEMETRY_LOG="$tmp/telemetry.jsonl"
# the session scope reads these; a developer session must not leak its own id in
unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected [$2] in [$3])" 1 ;;
    esac
}
check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (did not expect [$2] in [$3])" 1 ;;
        *) report "$1" 0 ;;
    esac
}
check_empty() {
    if [ -z "$2" ]; then report "$1" 0; else report "$1 (expected empty, got [$2])" 1; fi
}
# must <desc> <cmd...> -- every fixture helper call is checked.
must() {
    local d="$1"; shift
    if ! "$@" >/dev/null 2>&1; then
        report "fixture step failed: $d" 1
        return 1
    fi
    return 0
}

T0=2000000000
NOW=$T0
REPO=""
first=10 soft=15 hard=45 cap=240

# aw <args...> -- run the watchdog from the current fixture repo.
aw() {
    (cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" "$wd" "$@")
}
lane() { (cd "$REPO" && "$plugin_root/scripts/swarm-lane.sh" "$@"); }
mins() { NOW=$((T0 + $1 * 60)); }

epoch_touch() { # epoch_touch <file> <epoch>
    local ts
    ts=$(date -u -r "$2" +%Y%m%d%H%M.%S 2>/dev/null || date -u -d "@$2" +%Y%m%d%H%M.%S 2>/dev/null)
    TZ=UTC touch -t "$ts" "$1"
}

# mkfix <name> -- fresh fixture repo with worktree.root=.wt
mkfix() {
    REPO="$tmp/$1"
    case "$REPO" in "$tmp"/*) ;; *) echo "fixture root escaped the scratch dir" >&2; exit 1 ;; esac
    make_fixture_repo "$REPO" '{"worktree":{"root":".wt"}}' >/dev/null 2>&1
    must "fixture repo $1" test -d "$REPO/.git"
    NOW=$T0
}

# mkwt <id> -- real linked worktree on branch worktree-agent-<id>
mkwt() {
    case "$REPO" in "$tmp"/*) ;; *) echo "fixture root escaped the scratch dir" >&2; exit 1 ;; esac
    must "worktree $1" git -C "$REPO" worktree add -q "$REPO/.wt/agent-$1" -b "worktree-agent-$1"
}

# spawn <id> [nowt] -- optionally with the worktree, registered at T0
spawn() {
    NOW=$T0
    [ "${2:-}" = "nowt" ] || mkwt "$1"
    must "register $1" aw register "$1" --type implementer --session s1
}

rec() { cat "$REPO/.git/maxine-agents/agents/$1.json" 2>/dev/null; }

# verdict <agent> -> V (word) and RC
verdict() {
    out=$(aw probe "$1" 2>&1); RC=$?
    V="${out%% *}"
}
expect() { # expect <desc> <agent> <verdict> <rc>
    verdict "$2"
    if [ "$V" = "$3" ] && [ "$RC" = "$4" ]; then
        report "$1" 0
    else
        report "$1 (expected $3/$4, got $V/$RC: $out)" 1
    fi
}

# =============================================================================
# 1. REJECT + DISPOSITION cases (red first)
# =============================================================================
mkfix rej
out=$(mkdir "$tmp/nogit" && cd "$tmp/nogit" && "$wd" list 2>&1); rc=$?
check_rc "disposition: not in a git repo dies rc 2" 2 "$rc"
check_contains "disposition: not-in-repo message" "not in a git repo" "$out"

out=$(aw register 'bad id!' 2>&1); rc=$?
check_rc "register rejects an invalid agent id (rc 2)" 2 "$rc"
out=$(aw probe ghost 2>&1); rc=$?
check_rc "probe of an unknown agent exits 2" 2 "$rc"
out=$(aw ack ghost nudged 2>&1); rc=$?
check_rc "ack of an unknown agent exits 2" 2 "$rc"
spawn r1
out=$(aw ack r1 shrugged 2>&1); rc=$?
check_rc "ack rejects an unknown action (rc 2)" 2 "$rc"
out=$(aw beat r1 sideways 2>&1); rc=$?
check_rc "beat rejects a kind other than start|end (rc 2)" 2 "$rc"
out=$(aw frobnicate 2>&1); rc=$?
check_rc "an unknown verb is a usage error (rc 2)" 2 "$rc"

aw complete ghost >/dev/null 2>&1; rc=$?
check_rc "complete of an unknown agent exits 0" 0 "$rc"
if [ ! -e "$REPO/.git/maxine-agents/agents/ghost.json" ]; then rc=0; else rc=1; fi; report "complete of an unknown agent creates no record" "$rc"
aw beat ghost start Bash >/dev/null 2>&1; rc=$?
check_rc "beat of an unknown agent exits 0" 0 "$rc"
if [ ! -e "$REPO/.git/maxine-agents/agents/ghost.json" ]; then rc=0; else rc=1; fi; report "beat of an unknown agent creates no record" "$rc"

# corrupt / empty record: treated as absent; watch continues with the others
mkfix corrupt
spawn c1
mkdir -p "$REPO/.git/maxine-agents/agents"
printf '%s\n' '{"agent":"bad","sta' > "$REPO/.git/maxine-agents/agents/bad.json"
: > "$REPO/.git/maxine-agents/agents/empty.json"
out=$(aw list 2>&1)
check_not_contains "disposition: a corrupt record is not listed" '"agent":"bad"' "$out"
check_contains "disposition: the healthy record is still listed" '"agent":"c1"' "$out"
out=$(aw probe bad 2>&1); rc=$?
check_rc "disposition: a corrupt record probes as an unknown agent (rc 2)" 2 "$rc"
out=$(aw probe empty 2>&1); rc=$?
check_rc "disposition: an empty record probes as an unknown agent (rc 2)" 2 "$rc"
mins "$first"
out=$(aw watch --once 2>/dev/null); rc=$?
check_rc "disposition: watch continues past corrupt records (rc 2 for the healthy one)" 2 "$rc"
check_contains "disposition: watch reports the healthy spawn" "never-started c1" "$out"

# worktree path that is not a git worktree
mkfix plain
mkdir -p "$REPO/.wt/agent-p1"
NOW=$T0
must "register p1" aw register p1
echo "scratch" > "$REPO/.wt/agent-p1/file.txt"
epoch_touch "$REPO/.wt/agent-p1/file.txt" $((T0 - 100))
mins "$first"
verdict p1
check_rc "disposition: a non-worktree directory does not crash the probe" 20 "$RC"
check_contains "disposition: non-worktree is changed-file-free (never-started)" "never-started p1" "$out"

# stale pid file removed, watchdog arms (1s poll, bounded by the max-passes seam)
mkfix stalepid
spawn sp1
beat_at() { NOW=$((T0 + $2 * 60)); must "beat $1" aw beat "$1" end Bash; }
beat_at sp1 0
mkdir -p "$REPO/.git/maxine-agents/agents"
dead=$( (sleep 0 & echo $!; wait) 2>/dev/null )
printf '%s\n' "$dead" > "$REPO/.git/maxine-agents/agents/.watchdog.pid"
mins 1
( cd "$REPO" && exec env AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_MAX_PASSES=2 MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch ) >"$tmp/watch.out" 2>&1 &
wpid=$!
armed=1
i=0
while [ "$i" -lt 40 ]; do
    cur=$(head -1 "$REPO/.git/maxine-agents/agents/.watchdog.pid" 2>/dev/null)
    [ "$cur" = "$wpid" ] && { armed=0; break; }
    sleep 0.1
    i=$((i + 1))
done
report "disposition: a stale (dead-pid) file is replaced and the watchdog arms with its own pid" "$armed"
# while it runs: a second watch is refused, and unwatched is quiet
out=$(aw watch 2>&1); rc=$?
check_rc "a second watch finding a live pid exits 0" 0 "$rc"
check_contains "a second watch says a watchdog is already armed" "already armed" "$out"
out=$(aw unwatched 2>&1)
check_empty "unwatched is empty while a watchdog pid is live (armed watch)" "$out"
wait "$wpid"; rc=$?
check_rc "the armed watch ends after the bounded passes (rc 0)" 0 "$rc"
if [ ! -e "$REPO/.git/maxine-agents/agents/.watchdog.pid" ]; then rc=0; else rc=1; fi; report "the pid file is removed when the watchdog exits" "$rc"

# =============================================================================
# 2. unwatched: spawn without a worktree; the Stop-hook feed
# =============================================================================
mkfix nowt
spawn nw1 nowt
expect "LOOP114: a spawn with no worktree yet is ok inside the first window" nw1 ok 0
mins "$first"
expect "LOOP114: ... never-started once the first window passes with no activity" nw1 never-started 20
mins 500
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP114: watch no longer ignores a spawn with no worktree (expired, rc 2)" 2 "$rc"
check_contains "LOOP114: ... it reports the expired verdict" "expired nw1" "$out"
out=$(aw unwatched 2>&1)
check_contains "LOOP114: the unwatched verb lists it too (pending verdict)" "nw1 pending-verdict=expired" "$out"

mkfix unw
spawn u1
mins 1
out=$(aw unwatched 2>&1); rc=$?
check_rc "unwatched always exits 0" 0 "$rc"
check_contains "unwatched lists a live watched spawn with no watchdog pid" "u1 no-watchdog" "$out"
printf '%s\n' "$$" > "$REPO/.git/maxine-agents/agents/.watchdog.pid"
out=$(aw unwatched 2>&1)
check_empty "unwatched does not list it when the watchdog pid is live (own shell pid)" "$out"
rm -f "$REPO/.git/maxine-agents/agents/.watchdog.pid"
must "complete u1" aw complete u1
out=$(aw unwatched 2>&1)
check_empty "unwatched does not list a spawn after complete" "$out"

# =============================================================================
# 3. Verdicts at their thresholds (and not one minute before)
# =============================================================================
mkfix nev
spawn n1
mins $((first - 1)); expect "never-started: ok one minute before the first-commit window" n1 ok 0
mins "$first";       expect "never-started: fires at exactly the first-commit window" n1 never-started 20
check_contains "never-started line carries the nudge action" "nudge it once (SendMessage, identity check first), then: agent-watchdog.sh ack n1 nudged" "$out"
check_contains "never-started line carries card, age, quiet, commits, branch" "card=- session=s1 age=10m quiet=10m commits=0 branch=worktree-agent-n1 ->" "$out"

# the incident shape: registered, worktree present, no writes, no beat
mkfix incident
spawn inc1
mins "$first"
expect "incident shape: registered + worktree + silence is never-started at the window" inc1 never-started 20

mkfix qt
spawn q1
beat_at q1 0
mins $((soft - 1)); expect "quiet: ok one minute before the soft threshold" q1 ok 0
mins "$soft";       expect "quiet: fires at the soft threshold" q1 quiet 21
mins $((hard - 1)); expect "stalled: still quiet one minute before the hard threshold" q1 quiet 21
mins "$hard";       expect "stalled: fires at the hard threshold" q1 stalled 22
check_contains "stalled line says respawn from the WIP branch" "respawn from the WIP branch, then: agent-watchdog.sh ack q1 took-over" "$out"

mkfix nudge
spawn nd1
beat_at nd1 0
NOW=$((T0 + 20 * 60)); expect "nudged spell: quiet at 20m" nd1 quiet 21
must "ack nudged" aw ack nd1 nudged
NOW=$((T0 + 34 * 60)); expect "nudged spell: ok 14m after the nudge (quiet clock restarted)" nd1 ok 0
NOW=$((T0 + 35 * 60)); expect "nudged spell: stalled at the soft threshold after a nudge" nd1 stalled 22
mkfix nonudge
spawn nn1
beat_at nn1 0
NOW=$((T0 + 35 * 60)); expect "control: the same 35m without a nudge is only quiet" nn1 quiet 21

mkfix gone
spawn g1
must "remove worktree" git -C "$REPO" worktree remove --force "$REPO/.wt/agent-g1"
mins 5; expect "worktree-gone: seen then removed, no completion" g1 worktree-gone 23
check_contains "worktree-gone line says review the branch" "no completion was recorded; review worktree-agent-g1, then: agent-watchdog.sh ack g1 took-over" "$out"
mins 300; expect "worktree-gone outranks expired" g1 worktree-gone 23
must "complete g1" aw complete g1
mins 301; expect "a completed spawn whose worktree is gone is not worktree-gone" g1 ok 0

mkfix exp
spawn e1
NOW=$((T0 + 230 * 60)); must "beat e1" aw beat e1 end Bash
NOW=$((T0 + (cap - 1) * 60)); expect "expired: ok one minute before the cap" e1 ok 0
NOW=$((T0 + cap * 60));       expect "expired: fires at the cap" e1 expired 24
check_contains "expired line says decide" "-> decide, then ack" "$out"

# =============================================================================
# 4. Not a stall
# =============================================================================
mkfix commit
spawn k1
GIT_AUTHOR_DATE="$((T0 + 30 * 60)) +0000" GIT_COMMITTER_DATE="$((T0 + 30 * 60)) +0000" \
    must "commit k1" git -C "$REPO/.wt/agent-k1" commit -q --allow-empty -m work
mins 40; expect "not a stall: a commit moved the tip (quiet 10m)" k1 ok 0
check_contains "commits ahead are counted" "commits=1" "$out"
mins 45; expect "a commit stops counting after the soft threshold" k1 quiet 21

mkfix chg
spawn f1
echo x > "$REPO/.wt/agent-f1/new.txt"
epoch_touch "$REPO/.wt/agent-f1/new.txt" $((T0 + 30 * 60))
mins 40; expect "not a stall: a newer changed file (quiet 10m)" f1 ok 0
mins 45; expect "changed-file activity ages out at the soft threshold" f1 quiet 21

mkfix bt
spawn b1
NOW=$((T0 + 30 * 60)); must "beat b1" aw beat b1 end Read
mins 40; expect "not a stall: a beat arrived (quiet 10m)" b1 ok 0

mkfix run
spawn t1
NOW=$T0; must "beat start" aw beat t1 start Bash
mins $((hard - 1)); expect "not a stall: a tool is running below the hard threshold" t1 ok 0
mins "$hard";       expect "a tool running past the hard threshold is stalled" t1 stalled 22

# live process under the worktree (fake lsof through the env seam; nothing real
# is probed). The listing is fixed: no config-supplied command is ever run.
mkfix build
spawn bp1
beat_at bp1 0
cat > "$tmp/fake-lsof.sh" <<EOF
#!/bin/sh
printf 'p4242\n'
printf 'n%s\n' "\${FAKE_LSOF_CWD:-}"
printf 'n%s\n' "\${FAKE_LSOF_CWD2:-}"
[ -z "\${FAKE_LSOF_LOG:-}" ] || echo call >> "\$FAKE_LSOF_LOG"
EOF
chmod +x "$tmp/fake-lsof.sh"
mins 30
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_LSOF_CMD="$tmp/fake-lsof.sh" FAKE_LSOF_CWD="$REPO/.wt/agent-bp1/sub" "$wd" probe bp1 2>&1); rc=$?
check_rc "a live process whose cwd is under the worktree counts as activity (ok)" 0 "$rc"
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_LSOF_CMD="$tmp/fake-lsof.sh" FAKE_LSOF_CWD="$REPO/elsewhere" "$wd" probe bp1 2>&1); rc=$?
check_rc "a process whose cwd is outside the worktree is not activity (quiet)" 21 "$rc"
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_LSOF_CMD="$tmp/no-such-lsof" FAKE_LSOF_CWD="$REPO/.wt/agent-bp1" "$wd" probe bp1 2>&1); rc=$?
check_rc "a missing lsof means no live process (quiet)" 21 "$rc"
mins 50
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_LSOF_CMD="$tmp/fake-lsof.sh" FAKE_LSOF_CWD="$REPO/.wt/agent-bp1" "$wd" probe bp1 2>&1); rc=$?
check_rc "a live process excuses quiet only until the hard threshold" 22 "$rc"

# R1: probes.buildProcess is never eval'd any more (no config-driven eval site)
mkfix noeval
spawn ne1
beat_at ne1 0
mins 30
rm -f "$tmp/eval-marker"
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" MAXINE_AGENTS_PROBES_BUILDPROCESS="touch $tmp/eval-marker; echo 4242" AGENT_WATCHDOG_LSOF_CMD="$tmp/fake-lsof.sh" FAKE_LSOF_CWD="$REPO/.wt/agent-ne1" "$wd" probe ne1 2>&1); rc=$?
if [ ! -e "$tmp/eval-marker" ]; then rc=0; else rc=1; fi; report "R1: the configured probes.buildProcess command is never run" "$rc"
# R1: one lsof listing per pass, not one per agent
mkfix onelsof
spawn ol1
spawn ol2
beat_at ol1 0
beat_at ol2 0
mins 20
rm -f "$tmp/lsof.log"
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_LSOF_CMD="$tmp/fake-lsof.sh" FAKE_LSOF_LOG="$tmp/lsof.log" FAKE_LSOF_CWD="$REPO/.wt/agent-ol1" FAKE_LSOF_CWD2="$REPO/.wt/agent-ol2" "$wd" watch --once 2>&1); rc=$?
check_rc "R1: both quiet agents are excused by the one listing (ok)" 0 "$rc"
n=$(grep -c . "$tmp/lsof.log" 2>/dev/null); n=${n:-0}
check_rc "R1: one lsof call per pass for two agents" 1 "$n"

# config fallbacks
mkfix cfg
spawn cf1
beat_at cf1 0
mins 20
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=banana "$wd" probe cf1 2>&1); rc=$?
check_rc "a non-numeric threshold falls back to the default" 21 "$rc"
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=25 "$wd" probe cf1 2>&1); rc=$?
check_rc "swarm.stallSoftMinutes is configurable" 0 "$rc"

# =============================================================================
# 5. watch --once, ack, unwatched feed, lane card lookup, telemetry
# =============================================================================
mkfix none
mkdir -p "$REPO/.git/maxine-agents/agents"
mins 5
out=$(aw watch --once 2>&1); rc=$?
check_rc "watch --once with no live spawns exits 0" 0 "$rc"
check_contains "watch --once with no live spawns says nothing is live" "nothing live" "$out"

mkfix allok
spawn ok1
beat_at ok1 0
mins 3
out=$(aw watch --once 2>&1); rc=$?
check_rc "watch --once exits 0 when every spawn is ok" 0 "$rc"
check_contains "watch --once says the pass finished when every spawn is ok" "--once pass finished" "$out"
check_not_contains "watch --once prints no verdict when every spawn is ok" "never-started" "$out"

mkfix wo
spawn w1
must "lane for w1" lane set CARD7 branch=worktree-agent-w1 state=implementing
mins "$first"
(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" "$wd" watch --once >"$tmp/w.out" 2>"$tmp/w.err"); rc=$?
check_rc "watch --once exits 2 on a non-ok verdict" 2 "$rc"
check_contains "the verdict line is on stdout" "never-started w1 card=CARD7" "$(cat "$tmp/w.out")"
check_contains "the verdict line is on stderr too" "never-started w1 card=CARD7" "$(cat "$tmp/w.err")"
check_contains "the verdict is recorded in the ledger" '"verdict":"never-started"' "$(rec w1)"
check_contains "telemetry recorded the verdict" '"event":"agent_stall"' "$(cat "$LOOP_TELEMETRY_LOG" 2>/dev/null)"
check_contains "telemetry names the agent and card" '"card":"CARD7"' "$(cat "$LOOP_TELEMETRY_LOG" 2>/dev/null)"
out=$(aw unwatched)
check_contains "unwatched lists the spawn with an un-acked verdict" "w1 pending-verdict=never-started" "$out"
printf '%s\n' "$$" > "$REPO/.git/maxine-agents/agents/.watchdog.pid"
out=$(aw unwatched)
check_contains "an un-acked verdict is listed even when a watchdog pid is live" "w1 pending-verdict" "$out"
must "ack nudged" aw ack w1 nudged
out=$(aw unwatched)
check_empty "ack clears the pending verdict (live pid: nothing listed)" "$out"
check_contains "ack records the action" '"ack":"nudged"' "$(rec w1)"
check_not_contains "ack clears the verdict field" '"verdict"' "$(rec w1)"
mins $((first + 5))
out=$(aw watch --once 2>&1); rc=$?
check_rc "after a nudge the spell restarts the quiet clock (ok at +5m)" 0 "$rc"
mins $((first + 15))
out=$(aw watch --once 2>/dev/null); rc=$?
check_rc "stalled fires at the soft threshold after the nudge" 2 "$rc"
check_contains "stalled verdict on stdout" "stalled w1" "$out"
must "ack took-over" aw ack w1 took-over
check_contains "took-over sets a terminal state" '"state":"took-over"' "$(rec w1)"
out=$(aw list --live)
check_empty "a took-over spawn is not live" "$out"
out=$(aw watch --once 2>&1); rc=$?
check_rc "watch --once is silent and 0 once nothing is live" 0 "$rc"
check_contains "watch --once says nothing is live once nothing is" "nothing live" "$out"

mkfix ab
spawn a1
must "ack abandoned" aw ack a1 abandoned
check_contains "abandoned sets a terminal state" '"state":"abandoned"' "$(rec a1)"

# complete / register lifecycle
mkfix life
spawn l1
spawn_ts=$(rec l1 | sed -n 's/.*"spawn_ts":\([0-9]*\).*/\1/p')
mins 5
must "complete failed" aw complete l1 --reason failed
check_contains "complete --reason failed sets state failed" '"state":"failed"' "$(rec l1)"
check_contains "complete stamps done_ts" '"done_ts":' "$(rec l1)"
mins 8
must "re-register" aw register l1
check_contains "register after complete flips back to running" '"state":"running"' "$(rec l1)"
check_contains "a resumed agent keeps its spawn_ts" "\"spawn_ts\":$spawn_ts" "$(rec l1)"
check_not_contains "a resumed agent drops done_ts" '"done_ts"' "$(rec l1)"
must "register idempotent" aw register l1
n=$(aw list | grep -c .)
check_rc "register is idempotent (one record)" 1 "$n"
must "complete stopped" aw complete l1 --reason stopped
check_contains "complete --reason stopped sets state stopped" '"state":"stopped"' "$(rec l1)"
must "re-register 2" aw register l1
must "complete default" aw complete l1
check_contains "complete without a reason sets state done" '"state":"done"' "$(rec l1)"

# =============================================================================
# 6. The hook
# =============================================================================
mkfix hook
runhook() { # runhook <payload> -> HOUT HRC
    HOUT=$(cd "$REPO" && printf '%s' "$1" | AGENT_WATCHDOG_NOW="$NOW" "$hook" 2>&1); HRC=$?
}
mkwt h1
NOW=$T0
runhook '{"session_id":"sess9","hook_event_name":"SubagentStart","agent_type":"implementer","agent_id":"h1"}'
check_rc "hook: SubagentStart exits 0" 0 "$HRC"
check_empty "hook: SubagentStart prints nothing" "$HOUT"
check_contains "hook: SubagentStart registers the spawn" '"state":"running"' "$(rec h1)"
check_contains "hook: SubagentStart records the type" '"type":"implementer"' "$(rec h1)"
check_contains "hook: SubagentStart records the session" '"session":"sess9"' "$(rec h1)"
check_contains "hook: the worktree is seen at register" "\"worktree\":\"$REPO/.wt/agent-h1\"" "$(rec h1)"
mins 2
runhook '{"session_id":"sess9","hook_event_name":"PreToolUse","agent_id":"h1","agent_type":"implementer","tool_name":"Bash","tool_input":{"command":"ls"}}'
check_rc "hook: PreToolUse exits 0" 0 "$HRC"
check_contains "hook: PreToolUse records beat start" '"beat":"start"' "$(rec h1)"
check_contains "hook: PreToolUse records the tool" '"beat_tool":"Bash"' "$(rec h1)"
mins 3
runhook '{"session_id":"sess9","hook_event_name":"PostToolUse","agent_id":"h1","tool_name":"Bash","tool_response":{}}'
check_contains "hook: PostToolUse records beat end" '"beat":"end"' "$(rec h1)"
check_contains "hook: the beat time follows the clock" "\"beat_ts\":$NOW" "$(rec h1)"
before=$(rec h1); files_before=$(ls "$REPO/.git/maxine-agents/agents" | wc -l)
mins 4
runhook '{"session_id":"sess9","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}'
check_rc "hook: a tool-use payload without agent_id exits 0" 0 "$HRC"
check_empty "hook: a tool-use payload without agent_id prints nothing" "$HOUT"
if [ "$(rec h1)" = "$before" ] && [ "$(ls "$REPO/.git/maxine-agents/agents" | wc -l)" = "$files_before" ]; then rc=0; else rc=1; fi
report "hook: a tool-use payload without agent_id changes nothing" "$rc"
runhook '{"hook_event_name":"PreToolUse","agentId":"h1","tool_name":"Read"}'
check_contains "hook: camelCase agentId is accepted" '"beat_tool":"Read"' "$(rec h1)"
runhook '{"session_id":"sess9","hook_event_name":"SubagentStop","agent_type":"implementer","agent_id":"h1","last_assistant_message":"x","stop_reason":"failed"}'
check_rc "hook: SubagentStop exits 0" 0 "$HRC"
check_contains "hook: SubagentStop completes with the stop_reason" '"state":"failed"' "$(rec h1)"
runhook '{"hook_event_name":"SubagentStop","agent_id":"ghost2","stop_reason":"complete"}'
if [ ! -e "$REPO/.git/maxine-agents/agents/ghost2.json" ]; then rc=0; else rc=1; fi; report "hook: SubagentStop for an unknown agent creates no record" "$rc"
runhook '{{{ not json "agent_id'
check_rc "hook: a malformed payload exits 0" 0 "$HRC"
check_empty "hook: a malformed payload prints nothing" "$HOUT"
runhook ''
check_rc "hook: an empty payload exits 0" 0 "$HRC"
check_empty "hook: an empty payload prints nothing" "$HOUT"

# LOOP685: the hand-back is an agent's last tool call, and its two hook events can arrive in either order.
# lifecycle <id> <event>... -- replays S(tart) X(stop) and P/E = PreToolUse/PostToolUse of the hand-back,
# p/e = the same of Bash; LIFE gets one digit per event: 1 while the ledger counts the agent as running.
lifecycle() {
    local id="$1" e ev tool; shift; LIFE=""
    for e in "$@"; do
        case "$e" in S) ev=SubagentStart ;; X) ev=SubagentStop ;; P|p) ev=PreToolUse ;; E|e) ev=PostToolUse ;; esac
        case "$e" in P|E) tool=',"tool_name":"SubagentHandback"' ;; p|e) tool=',"tool_name":"Bash"' ;; *) tool="" ;; esac
        runhook '{"session_id":"sess9","hook_event_name":"'"$ev"'","agent_id":"'"$id"'"'"$tool"'}'
        LIFE="$LIFE$(aw list --live | grep -c "\"agent\":\"$id\"")"
    done
}
check_life() { if [ "$LIFE" = "$2" ]; then report "$1" 0; else report "$1 (expected [$2], got [$LIFE])" 1; fi; }
lifecycle b1 S p e P E X
check_life "LOOP685: hand-back, then SubagentStop: not live from the hand-back on" 111100
lifecycle b2 S p e P X E
check_life "LOOP685: SubagentStop, then the late hand-back event: the agent stays not live" 111100
lifecycle b3 S P E p e P E X p e P E
check_life "LOOP685: work after an interim hand-back, or after a stop, is live again until the next hand-back" 110111001110
lifecycle b6 S P p E
check_contains "LOOP685: a hand-back event after the next tool's start keeps that start beat" '"beat":"start","beat_tool":"Bash"' "$(rec b6)"
lifecycle b7 S P p E e
check_life "LOOP685: a hand-back event after the next tool's start: the agent stays live" 11111

mut="$tmp/mut685"
mkdir -p "$mut/hooks" "$mut/scripts"
cp -R "$plugin_root/lib" "$plugin_root/defaults.json" "$mut/"
cp "$hook" "$mut/hooks/"
real_hook="$hook"; hook="$mut/hooks/agent-spawn-ledger.sh"
mutate() { # mutate <sed expression> -- the hook runs a watchdog changed by it
    sed "$1" "$wd" > "$mut/scripts/agent-watchdog.sh"; chmod +x "$mut/scripts/agent-watchdog.sh"
    if cmp -s "$wd" "$mut/scripts/agent-watchdog.sh"; then report "LOOP685: the mutant differs ($1)" 1; fi
}
mutate '/end:SubagentHandback/,/^    fi$/d'
lifecycle b4 S p e P X E
check_life "LOOP685: mutant without the hand-back completion: the late event leaves the agent live" 111101
mutate 's/^        took-over|abandoned) exit 0 ;;$/        took-over|abandoned|done) exit 0 ;;/'
lifecycle b5 S P E p e P E X p e P E
check_life "LOOP685: mutant that never revives a done record: a working agent reads as not live" 110000000000
mutate 's/SubagentHandback \] || exit 0$/SubagentHandback ] || :/'
lifecycle b8 S P p E e
check_life "LOOP685: mutant that ignores the newer start beat: a working agent reads as not live" 11101
hook="$real_hook"

# hooks.json registers the hook for all four events, ahead of the cleanup hook
hj="$plugin_root/hooks/hooks.json"
for ev in SubagentStart SubagentStop PreToolUse PostToolUse; do
    awk -v ev="$ev" '$0 ~ "\"" ev "\": \\[" {on=1} on && /agent-spawn-ledger/ {f=1} on && /^    \]/ {on=0} END{exit f?0:1}' "$hj"
    report "hooks.json registers agent-spawn-ledger.sh for $ev" "$?"
done
ledger_line=$(grep -n 'agent-spawn-ledger.sh' "$hj" | awk -F: '$1 > 0 {print $1}' | tail -1)
cleanup_line=$(grep -n 'cleanup-agent-worktrees.sh' "$hj" | head -1 | cut -d: -f1)
if [ "$ledger_line" -lt "$cleanup_line" ]; then rc=0; else rc=1; fi
report "hooks.json lists the ledger hook before cleanup-agent-worktrees.sh in SubagentStop" "$rc"

# =============================================================================
# 7. Review fixes (R2..R7): each case fails against the pre-fix script
# =============================================================================
# R2: a paused host. Two passes an hour apart on an otherwise silent agent
# produce no verdict on the second pass; a verdict needs a further soft
# threshold of silence measured from the resume.
cat > "$tmp/fake-sleep.sh" <<'EOF'
#!/bin/sh
# pops the next clock value from $FS_QUEUE into the now-file (one per sleep)
n=$(head -1 "$FS_QUEUE")
[ -z "${FS_PIDFILE:-}" ] || { [ -e "$FS_PIDFILE" ] && echo armed >> "$FS_MARK"; }
[ -n "$n" ] || exit 0
sed 1d "$FS_QUEUE" > "$FS_QUEUE.new"; mv "$FS_QUEUE.new" "$FS_QUEUE"
printf '%s\n' "$n" > "$AGENT_WATCHDOG_NOW_FILE"
exit 0
EOF
chmod +x "$tmp/fake-sleep.sh"
# runwatch <passes> <queue-values...> -- one non-once watch; clock starts at T0+1m
runwatch() {
    local passes="$1" q; shift
    printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"
    : > "$tmp/queue.txt"
    for q in "$@"; do printf '%s\n' "$q" >> "$tmp/queue.txt"; done
    WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
        AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES="$passes" \
        MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch 2>&1); WRC=$?
}
mkfix pause
spawn ps1
beat_at ps1 0
spawn ps2
runwatch 3 "$((T0 + 61 * 60))" "$((T0 + 61 * 60))"
check_rc "R2: a clock jump of an hour between passes is not a verdict (rc 0)" 0 "$WRC"
check_contains "R2: the pass after the jump prints only the max-passes line" "stopped after 3 passes" "$WOUT"
check_not_contains "R2: ... and no verdict" "ps1 " "$WOUT"
check_contains "R2: the jump is recorded as resume_ts on the quiet agent" "\"resume_ts\":$((T0 + 61 * 60))" "$(rec ps1)"
check_contains "R2: ... and on the never-beaten agent" "\"resume_ts\":$((T0 + 61 * 60))" "$(rec ps2)"
R=$((T0 + 61 * 60))
NOW=$((R + (soft - 1) * 60)); expect "R2: quiet is measured from the resume (ok one minute before the soft threshold)" ps1 ok 0
NOW=$((R + soft * 60));       expect "R2: a verdict comes only after a further soft threshold with no activity" ps1 quiet 21
NOW=$((R + (first - 1) * 60)); expect "R2: the never-started window restarts at the resume" ps2 ok 0
NOW=$((R + first * 60));       expect "R2: never-started fires one window after the resume" ps2 never-started 20
NOW=$((T0 + cap * 60 + 61 * 60)); expect "R2: the cap still uses real age (expired)" ps1 expired 24
mkfix nopause
spawn np1
beat_at np1 0
runwatch 2 "$((T0 + 60 + 30))"
check_rc "R2: a gap inside three polls plus 60s is not a resume" 0 "$WRC"
check_not_contains "R2: no resume_ts is written for a small gap" "resume_ts" "$(rec np1)"

# R3: a spawn whose worktree appeared after register, touched by no verb
mkfix r3
NOW=$T0
must "register r3a without a worktree" aw register r3a
mkwt r3a
NOW=$((T0 + 60))
out=$(aw unwatched 2>&1)
check_contains "R3: unwatched lists a live spawn whose worktree no other verb has seen" "r3a no-watchdog" "$out"
check_contains "R3: unwatched records the worktree it noted" "\"worktree\":\"$REPO/.wt/agent-r3a\"" "$(rec r3a)"

# R4: the session's cwd is itself a linked worktree; agent worktrees live under
# the main checkout (and one lives outside the configured root entirely)
mkfix r4
must "linked worktree (the session cwd)" git -C "$REPO" worktree add -q "$REPO/.wt/session" -b session-wt
NOW=$T0
must "register r4a from the main checkout" aw register r4a
mkwt r4a
mkdir -p "$tmp/r4-elsewhere"
must "register r4b" aw register r4b
must "worktree outside the root" git -C "$REPO" worktree add -q "$tmp/r4-elsewhere/agent-r4b" -b worktree-agent-r4b
NOW=$((T0 + 60))
out=$(cd "$REPO/.wt/session" && AGENT_WATCHDOG_NOW="$NOW" "$wd" probe r4a 2>&1); rc=$?
check_rc "R4: from a linked worktree the agent worktree under the main checkout is found" 0 "$rc"
check_contains "R4: the recorded worktree is the main-checkout path, not one under the session" "\"worktree\":\"$REPO/.wt/agent-r4a\"" "$(rec r4a)"
out=$(cd "$REPO/.wt/session" && AGENT_WATCHDOG_NOW="$NOW" "$wd" probe r4b 2>&1); rc=$?
check_rc "R4: a worktree outside the configured root is found through git worktree list" 0 "$rc"
check_contains "R4: ... and recorded at its real path" "\"worktree\":\"$tmp/r4-elsewhere/agent-r4b\"" "$(rec r4b)"

# R5: a resumed subagent (no SubagentStart) is revived by its next beat
mkfix r5
spawn r5a
mins 5
must "complete r5a" aw complete r5a --reason failed
mins 8
must "beat r5a end" aw beat r5a end Bash
check_contains "R5: a beat on a failed record sets it running again" '"state":"running"' "$(rec r5a)"
check_not_contains "R5: ... clears done_ts" '"done_ts"' "$(rec r5a)"
check_not_contains "R5: ... clears reason" '"reason"' "$(rec r5a)"
spawn r5b
must "complete r5b" aw complete r5b
must "beat r5b" aw beat r5b start Read
check_contains "R5: a done record is revived too" '"state":"running"' "$(rec r5b)"
spawn r5c
must "complete r5c stopped" aw complete r5c --reason stopped
must "beat r5c" aw beat r5c start Read
check_contains "R5: a stopped record is revived too" '"state":"running"' "$(rec r5c)"
spawn r5d
must "ack took-over r5d" aw ack r5d took-over
before=$(rec r5d)
mins 9
must "beat r5d" aw beat r5d end Bash
if [ "$(rec r5d)" = "$before" ]; then rc=0; else rc=1; fi; report "R5: a beat on a took-over record changes nothing" "$rc"
spawn r5e
must "ack abandoned r5e" aw ack r5e abandoned
before=$(rec r5e)
must "beat r5e" aw beat r5e end Bash
if [ "$(rec r5e)" = "$before" ]; then rc=0; else rc=1; fi; report "R5: a beat on an abandoned record changes nothing" "$rc"

# R6: a single-agent watch must not claim the global pid file
mkfix r6
spawn r6a
beat_at r6a 0
rm -f "$tmp/mark6"
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"
printf '%s\n' "$((T0 + 60))" > "$tmp/queue.txt"
(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" FS_PIDFILE="$REPO/.git/maxine-agents/agents/.watchdog.pid" FS_MARK="$tmp/mark6" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=2 MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch r6a >/dev/null 2>&1)
if [ ! -e "$tmp/mark6" ]; then rc=0; else rc=1; fi; report "R6: watch <agent-id> never creates the pid file" "$rc"
out=$(aw unwatched 2>&1)
check_contains "R6: so unwatched still lists the spawn after a single-agent watch" "r6a no-watchdog" "$out"
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"
printf '%s\n' "$((T0 + 60))" > "$tmp/queue.txt"
(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" FS_PIDFILE="$REPO/.git/maxine-agents/agents/.watchdog.pid" FS_MARK="$tmp/mark6" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=2 MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch >/dev/null 2>&1)
if [ -e "$tmp/mark6" ]; then rc=0; else rc=1; fi; report "R6: control: the all-agents watch does hold the pid file while it runs" "$rc"

# R7: the ledger shrinks -- stale terminal records go, running ones never
mkfix r7
spawn r7old
spawn r7mid
spawn r7run
NOW=$T0;                     must "complete r7old" aw complete r7old
NOW=$((T0 + 2 * 86400));     must "complete r7mid" aw complete r7mid
NOW=$((T0 + 8 * 86400 + 60))
must "register a new agent" aw register r7new
if [ ! -e "$REPO/.git/maxine-agents/agents/r7old.json" ]; then rc=0; else rc=1; fi; report "R7: a terminal record over 7 days old is deleted on register" "$rc"
if [ -e "$REPO/.git/maxine-agents/agents/r7mid.json" ]; then rc=0; else rc=1; fi; report "R7: a terminal record under 7 days old is kept" "$rc"
if [ -e "$REPO/.git/maxine-agents/agents/r7run.json" ]; then rc=0; else rc=1; fi; report "R7: a running record is never deleted, however old" "$rc"
if [ -e "$REPO/.git/maxine-agents/agents/r7new.json" ]; then rc=0; else rc=1; fi; report "R7: the newly registered record exists" "$rc"

# =============================================================================
# 8. R8: session scope. The ledger is shared by every session in the checkout.
#    Reject cases (another session's spawn must not reach me) come first.
# =============================================================================
# sspawn <id> <session|""> -- worktree + registration with that session (or none)
sspawn() {
    NOW=$T0
    mkwt "$1"
    if [ -n "$2" ]; then
        must "register $1 ($2)" aw register "$1" --type implementer --session "$2"
    else
        must "register $1 (no session)" aw register "$1" --type implementer
    fi
}
AGDIR() { printf '%s' "$REPO/.git/maxine-agents/agents"; }

mkfix sess
sspawn a1 A
sspawn b1 B
out=$(aw unwatched --session A 2>&1)
check_contains "R8: unwatched --session A lists A's spawn" "a1 no-watchdog" "$out"
check_not_contains "R8: unwatched --session A never lists B's spawn" "b1" "$out"
check_contains "R8: ... and the arm command carries the session" "watch --session A" "$out"
out=$(aw unwatched --session B 2>&1)
check_contains "R8: unwatched --session B lists B's spawn" "b1 no-watchdog" "$out"
check_not_contains "R8: unwatched --session B never lists A's spawn" "a1" "$out"
out=$(aw unwatched 2>&1)
check_contains "R8: plain unwatched lists A's spawn" "a1 no-watchdog" "$out"
check_contains "R8: plain unwatched lists B's spawn" "b1 no-watchdog" "$out"
check_not_contains "R8: plain unwatched prints no --session in the arm command" "watch --session" "$out"
out=$(aw unwatched --session C 2>&1)
check_empty "R8: a third session sees neither spawn" "$out"

# A's session watchdog alive (this shell's pid): arms A, not B
printf '%s\n' "$$" > "$(AGDIR)/.watchdog.A.pid"
out=$(aw unwatched --session A 2>&1)
check_empty "R8: A's live session watchdog arms A's spawn for unwatched --session A" "$out"
out=$(aw unwatched --session B 2>&1)
check_contains "R8: ... but B's spawn is still listed for B" "b1 no-watchdog" "$out"
out=$(aw unwatched 2>&1)
check_not_contains "R8: plain unwatched treats A's spawn as armed by its own session's watchdog" "a1" "$out"
check_contains "R8: ... and still lists B's" "b1 no-watchdog" "$out"
rm -f "$(AGDIR)/.watchdog.A.pid"

# the global pid file arms both
printf '%s\n' "$$" > "$(AGDIR)/.watchdog.pid"
out=$(aw unwatched --session A 2>&1)
check_empty "R8: the global watchdog arms A" "$out"
out=$(aw unwatched --session B 2>&1)
check_empty "R8: the global watchdog arms B" "$out"
rm -f "$(AGDIR)/.watchdog.pid"
# another session's per-session pid never arms me
printf '%s\n' "$$" > "$(AGDIR)/.watchdog.B.pid"
out=$(aw unwatched --session A 2>&1)
check_contains "R8: B's session watchdog does not arm A" "a1 no-watchdog" "$out"
rm -f "$(AGDIR)/.watchdog.B.pid"

# watch --session A --once: A's stalled spawn only
beat_at a1 0
beat_at b1 0
mins 60
out=$(aw watch --session A --once 2>&1); rc=$?
check_rc "R8: watch --session A --once reports A's stalled spawn (rc 2)" 2 "$rc"
check_contains "R8: ... the verdict names A's spawn" "stalled a1" "$out"
check_not_contains "R8: ... and never B's" "b1" "$out"
check_contains "R8: the verdict line carries session=A after card=" "card=- session=A age=" "$out"
must "ack a1" aw ack a1 took-over
out=$(aw watch --session A --once 2>&1); rc=$?
check_rc "R8: with only B's spawn live, watch --session A --once exits 0" 0 "$rc"
check_contains "R8: ... saying nothing is live" "nothing live" "$out"
check_not_contains "R8: B's spawn got no recorded verdict from A's watch" '"verdict"' "$(rec b1)"
out=$(aw watch --session B --once 2>&1); rc=$?
check_rc "R8: watch --session B --once reports B's stalled spawn (rc 2)" 2 "$rc"
check_contains "R8: ... naming B's spawn" "stalled b1" "$out"

# env fallback. A verdict is told once; each row here asks whose spawn is watched, so untold forgets the telling
untold() { local f; for f in "$(AGDIR)"/*.json; do sed 's/,"told":"[^"]*"//' "$f" > "$tmp/untold" && cat "$tmp/untold" > "$f"; done; }
mkfix sessenv
sspawn a1 A
sspawn b1 B
beat_at a1 0
beat_at b1 0
mins 60
out=$( (cd "$REPO" && CLAUDE_CODE_SESSION_ID=A AGENT_WATCHDOG_NOW="$NOW" "$wd" watch --once) 2>&1); rc=$?
check_rc "R8: CLAUDE_CODE_SESSION_ID=A with no --session scopes the watch (rc 2)" 2 "$rc"
check_contains "R8: ... to A's spawn" "stalled a1" "$out"
check_not_contains "R8: ... not B's" "b1" "$out"
out=$( (cd "$REPO" && CLAUDE_CODE_SESSION_ID=A AGENT_WATCHDOG_NOW="$NOW" "$wd" watch --once --session B) 2>&1); rc=$?
check_contains "R8: --session wins over the environment" "stalled b1" "$out"
untold
out=$( (cd "$REPO" && CLAUDE_SESSION_ID=B AGENT_WATCHDOG_NOW="$NOW" "$wd" watch --once) 2>&1); rc=$?
check_contains "R8: CLAUDE_SESSION_ID is the second fallback" "stalled b1" "$out"
untold
out=$( (cd "$REPO" && CLAUDE_CODE_SESSION_ID=A CLAUDE_SESSION_ID=B AGENT_WATCHDOG_NOW="$NOW" "$wd" watch --once) 2>&1); rc=$?
check_contains "R8: CLAUDE_CODE_SESSION_ID wins over CLAUDE_SESSION_ID" "stalled a1" "$out"
untold
out=$(aw watch --once 2>&1); rc=$?
check_rc "R8: no session at all is the global watch (rc 2)" 2 "$rc"

# a session-less record is visible to every session
mkfix sessnone
sspawn n1 ""
out=$(aw unwatched --session A 2>&1)
check_contains "R8: a session-less record is listed for session A" "n1 no-watchdog" "$out"
out=$(aw unwatched --session B 2>&1)
check_contains "R8: ... and for session B" "n1 no-watchdog" "$out"
beat_at n1 0
mins 60
out=$(aw watch --session A --once 2>&1); rc=$?
check_contains "R8: a session-scoped watch evaluates a session-less record" "stalled n1" "$out"
check_contains "R8: ... whose verdict line shows session=-" "session=- age=" "$out"

# disposition: a stale per-session pid file (dead pid) is removed, that session's watchdog arms
mkfix sessstale
sspawn z1 A
beat_at z1 0
mkdir -p "$(AGDIR)"
dead=$( (sleep 0 & echo $!; wait) 2>/dev/null )
printf '%s\n' "$dead" > "$(AGDIR)/.watchdog.A.pid"
mins 1
( cd "$REPO" && exec env AGENT_WATCHDOG_NOW="$NOW" AGENT_WATCHDOG_MAX_PASSES=2 MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch --session A ) >"$tmp/watch.out" 2>&1 &
wpid=$!
armed=1
i=0
while [ "$i" -lt 40 ]; do
    cur=$(head -1 "$(AGDIR)/.watchdog.A.pid" 2>/dev/null)
    [ "$cur" = "$wpid" ] && { armed=0; break; }
    sleep 0.1
    i=$((i + 1))
done
report "R8 disposition: a stale per-session pid file is replaced and that session's watchdog arms" "$armed"
if [ ! -e "$(AGDIR)/.watchdog.pid" ]; then rc=0; else rc=1; fi; report "R8: a session-scoped watch never creates the global pid file" "$rc"
out=$(aw unwatched --session A 2>&1)
check_empty "R8: while it runs, unwatched --session A is quiet" "$out"
wait "$wpid"
if [ ! -e "$(AGDIR)/.watchdog.A.pid" ]; then rc=0; else rc=1; fi; report "R8: the per-session pid file is removed when the watchdog exits" "$rc"

# disposition: a session id with unsafe characters is sanitised in the pid-file name
mkfix sessodd
sspawn o1 'we/ird id'
printf '%s\n' "$$" > "$(AGDIR)/.watchdog.we_ird_id.pid"
out=$(aw unwatched --session 'we/ird id' 2>&1)
check_empty "R8 disposition: an unsafe session id is sanitised to the pid-file name (armed)" "$out"
if [ ! -d "$(AGDIR)/.watchdog.we" ]; then rc=0; else rc=1; fi; report "R8: the raw session id is never used as a path" "$rc"
rm -f "$(AGDIR)/.watchdog.we_ird_id.pid"
out=$(aw unwatched --session 'we/ird id' 2>&1)
check_contains "R8: ... and unarmed once that file is gone" "o1 no-watchdog" "$out"
out=$(aw unwatched --session '../..' 2>&1)
check_not_contains "R8: a traversal-shaped session sees none of another session's spawn" "o1" "$out"

# =============================================================================
# 8. LOOP114: `watch` keeps watching a live spawn whose worktree is not known
#    yet, and every exit 0 says why. One test per disposition-table row of the
#    watch loop in agent-watchdog.sh; each "keeps polling" case counts the
#    sleeps between passes (a watcher that left silently on pass 1 sleeps 0).
# =============================================================================
cat > "$tmp/count-sleep.sh" <<'EOF'
#!/bin/bash
# one line per between-pass sleep; an optional hook script runs after it
echo x >> "$CSLEEP_LOG"
[ -z "${CSLEEP_HOOK:-}" ] || "$CSLEEP_HOOK"
exit 0
EOF
chmod +x "$tmp/count-sleep.sh"
# lwatch <passes> [watch args...] -- one non-once watch, poll 3600s so the fake
# clock may jump between passes; sets WOUT (stdout), WRC, WSLEEPS
lwatch() {
    local passes="$1"; shift
    printf '%s\n' "$NOW" > "$tmp/now114.txt"
    : > "$tmp/sleeps114.log"
    WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now114.txt" CSLEEP_LOG="$tmp/sleeps114.log" \
        AGENT_WATCHDOG_SLEEP_CMD="$tmp/count-sleep.sh" AGENT_WATCHDOG_MAX_PASSES="$passes" \
        MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=3600 "$wd" watch "$@" 2>/dev/null); WRC=$?
    WSLEEPS=$(wc -l < "$tmp/sleeps114.log" | tr -d ' ')
}

# row: no rows -> prints "nothing live", exits 0
mkfix l114a
mkdir -p "$REPO/.git/maxine-agents/agents"
lwatch 3
check_rc "L114 row 1: watch with no rows exits 0" 0 "$WRC"
check_contains "L114 row 1: ... and says nothing is live" "nothing live" "$WOUT"
check_rc "L114 row 1: ... without sleeping" 0 "$WSLEEPS"

# row: one running row with a worktree, healthy -> keeps polling
mkfix l114b
spawn h1
beat_at h1 0
mins 3
lwatch 3
check_rc "L114 row 2: a healthy worktree row is watched to the max-passes bound (rc 0)" 0 "$WRC"
check_rc "L114 row 2: ... sleeping between the passes" 2 "$WSLEEPS"
check_contains "L114 row 2: ... and the exit line says max passes" "max passes" "$WOUT"

# row: one running row, no worktree yet -> keeps polling (the reproduction)
mkfix l114c
spawn n1 nowt
mins 3
lwatch 3
check_rc "L114 row 3: a running row with no worktree is still watched (rc 0 at the bound)" 0 "$WRC"
check_rc "L114 row 3: ... it kept polling (two sleeps, not an early exit)" 2 "$WSLEEPS"
check_contains "L114 row 3: ... and the exit line says max passes" "max passes" "$WOUT"
check_not_contains "L114 row 3: ... with no verdict" "never-started" "$WOUT"

# row: that row gains a worktree on a later pass -> judged from then on
mkfix l114d
spawn g1 nowt
mins 5
cat > "$tmp/gain-wt.sh" <<'EOF'
#!/bin/bash
n=$(wc -l < "$CSLEEP_LOG" | tr -d ' ')
if [ "$n" -eq 1 ]; then
    git -C "$H_REPO" worktree add -q "$H_REPO/.wt/agent-g1" -b worktree-agent-g1
    echo scratch > "$H_REPO/.wt/agent-g1/f.txt"
    TZ=UTC touch -t "$H_TS" "$H_REPO/.wt/agent-g1/f.txt"
    echo "$H_NOW1" > "$H_NOWFILE"
else
    echo "$H_NOW2" > "$H_NOWFILE"
fi
EOF
chmod +x "$tmp/gain-wt.sh"
H_TS=$(date -u -r $((T0 + 20 * 60)) +%Y%m%d%H%M.%S 2>/dev/null || date -u -d "@$((T0 + 20 * 60))" +%Y%m%d%H%M.%S 2>/dev/null)
export H_REPO="$REPO" H_TS H_NOW1=$((T0 + 22 * 60)) H_NOW2=$((T0 + 37 * 60)) H_NOWFILE="$tmp/now114.txt"
export CSLEEP_HOOK="$tmp/gain-wt.sh"
lwatch 4
unset CSLEEP_HOOK H_REPO H_TS H_NOW1 H_NOW2 H_NOWFILE
check_rc "L114 row 4: a row that gains a worktree is judged from then on (quiet, rc 2)" 2 "$WRC"
check_contains "L114 row 4: ... by its worktree signals (quiet, not never-started)" "quiet g1" "$WOUT"
check_contains "L114 row 4: ... and the worktree was recorded" "\"worktree\":\"$REPO/.wt/agent-g1\"" "$(rec g1)"

# row: that row never gains a worktree, past the bound -> never-started, exit 2
mkfix l114e
spawn nv1 nowt
cat > "$tmp/jump-clock.sh" <<'EOF'
#!/bin/bash
echo "$H_NOW1" > "$H_NOWFILE"
EOF
chmod +x "$tmp/jump-clock.sh"
export H_NOW1=$((T0 + first * 60)) H_NOWFILE="$tmp/now114.txt" CSLEEP_HOOK="$tmp/jump-clock.sh"
lwatch 4
unset CSLEEP_HOOK H_NOW1 H_NOWFILE
check_rc "L114 row 5: a row that never gains a worktree reaches a verdict (rc 2)" 2 "$WRC"
check_contains "L114 row 5: ... the existing never-started verdict" "never-started nv1" "$WOUT"
check_contains "L114 row 5: ... recorded in the ledger" '"verdict":"never-started"' "$(rec nv1)"
check_rc "L114 row 5: ... only after the first window (one sleep, then the verdict)" 1 "$WSLEEPS"

# row: a running non-worktree agent -> watched by hook activity alone; the
# SAME ledger gives the same answer from `watch` and from `unwatched`
mkfix l114f
spawn nwa nowt
beat_at nwa 0
mins 3
out=$(aw unwatched 2>&1)
check_contains "L114 row 6: unwatched lists a beating non-worktree agent that has no watchdog" "nwa no-watchdog" "$out"
out=$(aw watch --once 2>&1); rc=$?
check_rc "L114 row 6: watch --once finds it live and healthy (rc 0)" 0 "$rc"
check_not_contains "L114 row 6: ... it does NOT say nothing is live (agrees with unwatched)" "nothing live" "$out"
check_contains "L114 row 6: ... the --once line says why it exited" "--once" "$out"
printf '%s\n' "$$" > "$REPO/.git/maxine-agents/agents/.watchdog.pid"
out=$(aw unwatched 2>&1)
check_empty "L114 row 6: unwatched is quiet once a watchdog pid is live" "$out"
rm -f "$REPO/.git/maxine-agents/agents/.watchdog.pid"
mins 10
expect "L114 row 6: a beating non-worktree agent is ok well past the first window" nwa ok 0
mins 46
expect "L114 row 6: ... and stalled once its activity stops for the hard threshold" nwa stalled 22
out=$(aw watch --once 2>/dev/null); rc=$?
check_rc "L114 row 6: watch --once reports that stall (rc 2)" 2 "$rc"
check_contains "L114 row 6: ... naming the agent" "stalled nwa" "$out"
out=$(aw unwatched 2>&1)
check_contains "L114 row 6: unwatched agrees: the stalled non-worktree agent is listed" "nwa" "$out"

# row: rows only for another session -> nothing live, exit 0 (watch and unwatched agree)
mkfix l114g
spawn o1
lwatch 2 --session other
check_rc "L114 row 7: only another session's rows: exit 0" 0 "$WRC"
check_contains "L114 row 7: ... says nothing is live" "nothing live" "$WOUT"
check_rc "L114 row 7: ... without sleeping" 0 "$WSLEEPS"
out=$(aw unwatched --session other 2>&1)
check_empty "L114 row 7: unwatched --session other agrees (lists nothing)" "$out"
spawn o2 nowt
lwatch 2 --session other
check_contains "L114 row 7: another session's no-worktree row is not live either" "nothing live" "$WOUT"

# row: a terminal row only -> nothing live, exit 0
mkfix l114h
spawn t1
must "complete t1" aw complete t1
mins 30   # LOOP246: past swarm.watchdogIdleGraceSeconds, so nothing lingers
lwatch 2
check_rc "L114 row 8: only a done row: exit 0" 0 "$WRC"
check_contains "L114 row 8: ... says nothing is live" "nothing live" "$WOUT"
spawn t2 nowt
mins 30   # t1 is 30 minutes old; t2 is abandoned fresh, so only its state excludes it
must "abandon t2" aw ack t2 abandoned
lwatch 2
check_contains "L114 row 8: an abandoned no-worktree row is not live" "nothing live" "$WOUT"

# row: ledger directory missing or unreadable -> prints why, exit 0, never blocks a stop
mkfix l114i
if [ ! -d "$REPO/.git/maxine-agents/agents" ]; then rc=0; else rc=1; fi; report "L114 row 9: fixture has no ledger directory" "$rc"
lwatch 2
check_rc "L114 row 9: a missing ledger directory exits 0" 0 "$WRC"
check_contains "L114 row 9: ... and says so" "no ledger directory" "$WOUT"
if [ ! -d "$REPO/.git/maxine-agents/agents" ]; then rc=0; else rc=1; fi; report "L114 row 9: ... without creating it" "$rc"
out=$(aw watch --once 2>&1); rc=$?
check_rc "L114 row 9: --once with a missing ledger directory exits 0" 0 "$rc"
check_contains "L114 row 9: ... and says so" "no ledger directory" "$out"
if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$REPO/.git/maxine-agents/agents"
    chmod 000 "$REPO/.git/maxine-agents/agents"
    lwatch 2
    chmod 755 "$REPO/.git/maxine-agents/agents"
    check_rc "L114 row 9: an unreadable ledger directory exits 0" 0 "$WRC"
    check_contains "L114 row 9: ... and says it is not readable" "not readable" "$WOUT"
fi

# exit line: --once finished
mkfix l114j
spawn f1
beat_at f1 0
mins 1
out=$(aw watch --once 2>&1); rc=$?
check_rc "L114: --once over a healthy spawn exits 0" 0 "$rc"
check_contains "L114: ... with a line saying the --once pass finished" "--once pass finished" "$out"

# LOOP144: a resumed read-only reviewer (SubagentStart re-registers a terminal
# record) is judged from the resume, not from its first spawn. Before the fix the
# re-register kept spawn_ts, dropped beat_ts, and the record read never-started
# the moment it was running again, minutes into a working second round.
mkfix l144
spawn v1 nowt
beat_at v1 1
mins 4
must "v1 first round ends" aw complete v1
mins 5
verdict v1
check_rc "LOOP144: a finished agent that was not resumed is not judged (already done, rc 0)" 0 "$RC"
check_contains "LOOP144: ... and is still reported as already done" "already done" "$out"
mins 60
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP144: a finished, un-resumed agent is not live (watch rc 0)" 0 "$rc"
check_contains "LOOP144: ... watch says nothing is live" "nothing live" "$out"
mins 60
must "v1 resumed (SubagentStart re-registers)" aw register v1 --type reviewer --session s1
check_contains "LOOP144: the resume is stamped as resume_ts" "\"resume_ts\":$NOW" "$(rec v1)"
expect "LOOP144: a resumed reviewer is ok at the moment of the resume" v1 ok 0
mins $((60 + first - 1))
expect "LOOP144: ... and one minute before the first window ends" v1 ok 0
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP144: watch --once does not report a resumed reviewer never-started early" 0 "$rc"
mins $((60 + first))
expect "LOOP144: a resumed reviewer with no activity reaches never-started one window after the resume (as a first run does)" v1 never-started 20
mins 62
must "v1 beats after the resume" aw beat v1 end Read
mins $((60 + first + 3))
expect "LOOP144: a resumed reviewer that beats is ok" v1 ok 0
mins $((62 + soft))
expect "LOOP144: ... and goes quiet by the soft threshold from its newest signal, as a first run does" v1 quiet 21

# LOOP236: the lane-line readers run in the C locale. Under a UTF-8 locale GNU sed's . and
# [^"] do not match an invalid byte, so a \377 in the lane's progress made the card lookup
# miss (card=-) for a live lane.
utf=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
done
if [ -n "$utf" ]; then
    mkfix wu
    spawn u1
    pv=$(printf 'p\377X'); pv="${pv%X}"
    must "lane for u1 with an invalid byte" lane set CARD8 branch=worktree-agent-u1 state=implementing "progress=$pv"
    mins "$first"
    out=$( export LC_ALL="$utf"; aw watch --once 2>&1 )
    check_contains "LOOP236: invalid byte under $utf: the card lookup by branch finds the card" "never-started u1 card=CARD8 " "$out"
else
    echo "note - no UTF-8 locale on this host; skipping the LOOP236 invalid-byte row"
fi

# LOOP238: a record numeric that is not all digits never reaches $(( )). Bash arithmetic
# evaluates a[$(cmd)], so a crafted spawn_ts / resume_ts / beat_ts / nudged_ts would run cmd.
# Each reads as a missing value instead: no file appears, the watch pass completes.
# Payload paths are fixed relative names: the watchdog runs with cwd $REPO, so a payload can only
# touch a file inside the fixture repo. nudged_ts and resume_ts are only compared with [ -gt ]
# today, which does not evaluate arithmetic; their payloads guard a future use, not a live one.
mkfix pwn
case "$REPO" in *[[:space:]\"\\]*) echo "fixture path has whitespace or a quote; refusing" >&2; exit 1 ;; esac
spawn q1
mins "$first"
badrec='{"agent":"q1","type":"implementer","state":"running","spawn_ts":"now[$(touch PWN-spawn)]","resume_ts":"now[$(touch PWN-resume)]","beat_ts":"now[$(touch PWN-beat)]","beat":"start","nudged_ts":"now[$(touch PWN-nudged)]","worktree":"'"$REPO"'/.wt/agent-q1","base":"main"}'
printf '%s\n' "$badrec" > "$REPO/.git/maxine-agents/agents/q1.json"
out=$(aw watch --once 2>&1); rc=$?
case "$rc" in 0|2|20|21|22|23|24) rc=0 ;; *) rc="crash:$rc" ;; esac
check_rc "LOOP238: watch --once over a record with non-digit numerics does not crash" 0 "$rc"
out=$(aw probe q1 2>&1); rc=$?
case "$rc" in 0|20|21|22|23|24) rc=0 ;; *) rc="crash:$rc" ;; esac
check_rc "LOOP238: probe over a record with non-digit numerics does not crash" 0 "$rc"
# shellcheck disable=SC2010 # the names are this test's own PWN- markers
leaked=$(ls "$REPO" 2>/dev/null | grep '^PWN-' | tr '\n' ' ')
check_empty "LOOP238: no command embedded in a record numeric ran" "$leaked"
check_contains "LOOP238: a non-digit spawn_ts reads as missing (age 0m, not a garbage age)" "age=0m" "$out"

# LOOP238: a leading-zero numeric reads as octal in $(( )): 09 aborts the pass ("value too great
# for base"), 010 is 8 and made a fresh agent expired. Both read as missing.
for z in 09 010; do
    spawn "z$z"
    printf '%s\n' '{"agent":"z'"$z"'","type":"implementer","state":"running","spawn_ts":'"$z"'}' > "$REPO/.git/maxine-agents/agents/z$z.json"
    out=$(aw probe "z$z" 2>&1); rc=$?
    check_rc "LOOP238: spawn_ts $z reads as missing (probe rc 0)" 0 "$rc"
    check_contains "LOOP238: spawn_ts $z reads as missing (age 0m)" "age=0m" "$out"
    check_not_contains "LOOP238: spawn_ts $z is not read as octal (no false expired)" "expired" "$out"
done
out=$(aw watch --once 2>&1); rc=$?
check_not_contains "LOOP238: a leading-zero spawn_ts does not abort the watch pass" "value too great" "$out"
spawn pz
printf '%s\n' '{"agent":"pz","type":"implementer","state":"done","spawn_ts":1,"done_ts":09}' > "$REPO/.git/maxine-agents/agents/pz.json"
spawn pz2
out=$(aw register pz3 2>&1); rc=$?
check_rc "LOOP238: register (prune) over a record with done_ts 09 succeeds" 0 "$rc"
check_not_contains "LOOP238: prune does not evaluate a leading-zero done_ts" "value too great" "$out"
if [ -f "$REPO/.git/maxine-agents/agents/pz.json" ]; then rc=0; else rc=1; fi
report "LOOP238: a done_ts 09 record is skipped by prune, not read as octal and pruned" "$rc"

# LOOP238: a non-digit spawn_ts with a valid beat reads as missing (age 0m, rc 0). Unfixed it dies
# with "abc: unbound variable" (rc 1); the payload row above cannot show that (now[...] resolves).
mkfix sp
spawn w1 nowt
printf '%s\n' '{"agent":"w1","type":"implementer","state":"running","spawn_ts":"abc","beat_ts":'"$T0"',"beat":"end"}' > "$REPO/.git/maxine-agents/agents/w1.json"
out=$(aw probe w1 2>&1); rc=$?
check_rc "LOOP238: spawn_ts abc with a valid beat_ts: probe rc 0" 0 "$rc"
check_contains "LOOP238: spawn_ts abc with a valid beat_ts: age 0m" "age=0m" "$out"
# The watch pass persists the fallback once, so the clocks run: a bad spawn_ts with a stale beat
# must go quiet/stalled as time passes, not read ok forever.
printf '%s\n' '{"agent":"w1","type":"implementer","state":"running","spawn_ts":"abc","beat_ts":'$((T0 - 1000))',"beat":"end"}' > "$REPO/.git/maxine-agents/agents/w1.json"
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP238: bad spawn_ts, first pass: ok (clock starts now)" 0 "$rc"
check_contains "LOOP238: the first pass persisted a numeric spawn_ts" "\"spawn_ts\":$T0" "$(rec w1)"
mins $((hard + 5))
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP238: bad spawn_ts, later pass: a verdict is reported (rc 2), not ok forever" 2 "$rc"
check_contains "LOOP238: bad spawn_ts, later pass: stalled" "stalled w1" "$out"

# LOOP238: _aw_put / _aw_del run sed in the C locale. Under a UTF-8 locale GNU sed's [^"] does not
# match a \377 byte, so deleting a stored value that holds one silently failed: a stale terminal
# reason survived on a revived (running) record.
utf=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
done
if [ -n "$utf" ]; then
    mkfix wdel
    spawn d1
    rv=$(printf 'x\377y')
    ( export LC_ALL="$utf"; aw complete d1 --reason "$rv" ) >/dev/null 2>&1
    ( export LC_ALL="$utf"; aw beat d1 start Bash ) >/dev/null 2>&1
    r=$(rec d1)
    check_not_contains "LOOP238: under $utf a value with a \\377 byte is deleted when the record is revived" '"reason"' "$r"
    check_contains "LOOP238: the revived record is running" '"state":"running"' "$r"
else
    echo "note - no UTF-8 locale on this host; skipping the LOOP238 invalid-byte row"
fi

# LOOP242: _aw_put / _aw_del removed a key only when a comma preceded it, so a record's FIRST key
# was never replaced or deleted (and only the first duplicate went). A hand-written first-key
# spawn_ts "abc" then read as missing on every pass and the record stayed ok forever.
check_eq() { if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected [$2], got [$3])" 1; fi; }
mkfix fk
spawn fk1
printf '%s\n' '{"spawn_ts":"abc","agent":"fk1","type":"implementer","state":"running","beat_ts":'$((T0 - 1000))',"beat":"end"}' > "$REPO/.git/maxine-agents/agents/fk1.json"
mins 0
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP242: first-key spawn_ts abc, first pass: ok" 0 "$rc"
r=$(rec fk1)
n=$(printf '%s' "$r" | grep -o '"spawn_ts"' | wc -l | tr -d ' ')
check_eq "LOOP242: first-key spawn_ts abc is replaced by exactly one spawn_ts" 1 "$n"
check_contains "LOOP242: the single spawn_ts is numeric" "\"spawn_ts\":$T0" "$r"
mins $((hard + 5))
out=$(aw watch --once 2>&1); rc=$?
check_rc "LOOP242: first-key spawn_ts abc, later pass: a verdict (rc 2), not ok forever" 2 "$rc"
check_contains "LOOP242: first-key spawn_ts abc, later pass: stalled" "stalled fk1" "$out"

# _aw_del / _aw_put on their own: pulled out of the script text (never from record data)
awlib="$tmp/aw-lib.sh"
sed -n '/^_aw_clean() /p;/^_aw_put() {/,/^}/p;/^_aw_del() {/,/^}/p' "$wd" > "$awlib"
(
    # shellcheck source=/dev/null # functions cut from the watchdog into a scratch file at run time
    . "$awlib"
    n1=$(_aw_del '{"reason":"x","agent":"a","state":"done"}' reason)
    n2=$(_aw_del '{"reason":"x"}' reason)
    n3=$(_aw_del '{"agent":"a","reason":"x","state":"done"}' reason)
    n4=$(_aw_del '{"agent":"a","reason":"x","state":"done","reason":"y"}' reason)
    n5=$(_aw_del '{"reason":"x","reason":"y","agent":"a"}' reason)
    n6=$(_aw_del '{"n":5,"agent":"a"}' n)
    n7=$(_aw_put '{"reason":"x"}' reason new)
    n8=$(_aw_put '{"spawn_ts":"abc","agent":"a"}' spawn_ts 7)
    n9=$(_aw_put '{"agent":"a","k":"1","k":"2"}' k 3)
    printf '%s\n' "$n1" "$n2" "$n3" "$n4" "$n5" "$n6" "$n7" "$n8" "$n9"
) > "$tmp/aw-del.out"
d1=$(sed -n 1p "$tmp/aw-del.out"); d2=$(sed -n 2p "$tmp/aw-del.out"); d3=$(sed -n 3p "$tmp/aw-del.out")
d4=$(sed -n 4p "$tmp/aw-del.out"); d5=$(sed -n 5p "$tmp/aw-del.out"); d6=$(sed -n 6p "$tmp/aw-del.out")
d7=$(sed -n 7p "$tmp/aw-del.out"); d8=$(sed -n 8p "$tmp/aw-del.out"); d9=$(sed -n 9p "$tmp/aw-del.out")
check_eq "LOOP242: _aw_del of a first key (more keys follow)" '{"agent":"a","state":"done"}' "$d1"
check_eq "LOOP242: _aw_del of the only key leaves {}" '{}' "$d2"
check_eq "LOOP242: _aw_del of a middle key" '{"agent":"a","state":"done"}' "$d3"
check_eq "LOOP242: _aw_del of a last-position duplicate and a middle key" '{"agent":"a","state":"done"}' "$d4"
check_eq "LOOP242: _aw_del collapses a duplicated first key" '{"agent":"a"}' "$d5"
check_eq "LOOP242: _aw_del of a numeric first-position key" '{"agent":"a"}' "$d6"
check_eq "LOOP242: _aw_put on a record whose only key is replaced (no {, )" '{"reason":"new"}' "$d7"
check_eq "LOOP242: _aw_put replaces a first-key spawn_ts abc with a numeric one" '{"agent":"a","spawn_ts":7}' "$d8"
check_eq "LOOP242: _aw_put collapses a duplicated key to one" '{"agent":"a","k":"3"}' "$d9"
if command -v python3 >/dev/null 2>&1; then
    bad=0
    for v in "$d1" "$d2" "$d3" "$d4" "$d5" "$d6" "$d7" "$d8" "$d9"; do
        printf '%s' "$v" | python3 -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1 || bad=$((bad + 1))
    done
    check_eq "LOOP242: every _aw_del / _aw_put result above is valid JSON" 0 "$bad"
elif command -v jq >/dev/null 2>&1; then
    bad=0
    for v in "$d1" "$d2" "$d3" "$d4" "$d5" "$d6" "$d7" "$d8" "$d9"; do
        printf '%s' "$v" | jq -e . >/dev/null 2>&1 || bad=$((bad + 1))
    done
    check_eq "LOOP242: every _aw_del / _aw_put result above is valid JSON" 0 "$bad"
else
    echo "note - neither python3 nor jq on this host; skipping the LOOP242 JSON validity row"
fi

# the public path: beat start deletes a (hand-written) first-key reason and leaves valid JSON
spawn fk2
printf '%s\n' '{"reason":"stale","agent":"fk2","type":"implementer","state":"done","spawn_ts":'"$T0"'}' > "$REPO/.git/maxine-agents/agents/fk2.json"
aw beat fk2 start Bash >/dev/null 2>&1
r=$(rec fk2)
check_not_contains "LOOP242: beat start deletes a first-key reason" '"reason"' "$r"
check_contains "LOOP242: that record is running" '"state":"running"' "$r"
check_contains "LOOP242: that record still opens with its next key" '{"agent":"fk2"' "$r"

# =============================================================================
# 8. LOOP246: watch lingers through swarm.watchdogIdleGraceSeconds
# =============================================================================
# A subagent resumed by SendMessage that pauses on its own background work is
# marked done (SubagentStop) and revived by its next tool call (beat). `watch`
# must not exit "nothing live" in that gap while `unwatched` still lists it.
mkfix grace
spawn g1 nowt
NOW=$((T0 + 30)); must "complete g1" aw complete g1
runwatch 3 "$((T0 + 90))" "$((T0 + 120))"
check_rc "LOOP246: a record done inside the grace window keeps watch polling (rc 0 at max passes)" 0 "$WRC"
check_not_contains "LOOP246: ... no early nothing-live exit" "nothing live" "$WOUT"
check_contains "LOOP246: ... it ran to the pass bound" "stopped after 3 passes" "$WOUT"
check_contains "LOOP246: ... and says it was idle in the grace window" "inside the idle grace window" "$WOUT"

# revived mid-grace: a beat lands between passes, then silence past the soft threshold
mkfix grace2
spawn g2 nowt
NOW=$((T0 + 30)); must "complete g2" aw complete g2
cat > "$tmp/revive-sleep.sh" <<'EOF'
#!/bin/sh
n=$(head -1 "$FS_QUEUE")
[ -n "$n" ] || exit 0
sed 1d "$FS_QUEUE" > "$FS_QUEUE.new"; mv "$FS_QUEUE.new" "$FS_QUEUE"
printf '%s\n' "$n" > "$AGENT_WATCHDOG_NOW_FILE"
if [ ! -e "$FS_QUEUE.beat" ]; then
    : > "$FS_QUEUE.beat"
    env -u AGENT_WATCHDOG_NOW_FILE AGENT_WATCHDOG_NOW="$n" "$FS_WD" beat g2 end Bash
fi
exit 0
EOF
chmod +x "$tmp/revive-sleep.sh"
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"
# steps of 60s keep every gap under the paused-host threshold (3 * poll + 60)
: > "$tmp/queue.txt"
q=90
while [ "$q" -le $((90 + 17 * 60)) ]; do printf '%s\n' "$((T0 + q))" >> "$tmp/queue.txt"; q=$((q + 60)); done
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" FS_WD="$wd" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/revive-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=30 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 MAXINE_AGENTS_SWARM_WATCHDOGIDLEGRACESECONDS=300 "$wd" watch 2>&1); WRC=$?
check_rc "LOOP246: a record revived to running mid-grace is watched (quiet verdict rc 2)" 2 "$WRC"
check_contains "LOOP246: ... the verdict names the revived agent" "quiet g2 " "$WOUT"

# older than the grace window: exits at once, as before; and the knob
mkfix grace3
spawn g3 nowt
NOW=$((T0 + 30)); must "complete g3" aw complete g3
runwatch_at() { # runwatch_at <clock> <grace> -- one watch, max 2 passes
    printf '%s\n' "$1" > "$tmp/now.txt"
    : > "$tmp/queue.txt"
    WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
        AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=2 \
        MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 MAXINE_AGENTS_SWARM_WATCHDOGIDLEGRACESECONDS="$2" "$wd" watch 2>&1); WRC=$?
}
runwatch_at "$((T0 + 30 + 400))" 300
check_rc "LOOP246: a done record older than the grace window exits at once (rc 0)" 0 "$WRC"
check_contains "LOOP246: ... saying nothing is live" "nothing live" "$WOUT"
runwatch_at "$((T0 + 30 + 100))" 50
check_contains "LOOP246: swarm.watchdogIdleGraceSeconds=50 expires a record done 100s ago" "nothing live" "$WOUT"
runwatch_at "$((T0 + 30 + 100))" 500
check_contains "LOOP246: swarm.watchdogIdleGraceSeconds=500 keeps the same record lingering" "stopped after 2 passes" "$WOUT"
runwatch_at "$((T0 + 30 + 100))" abc
check_contains "LOOP246: a non-digit grace falls back to the default (still lingering at 100s)" "stopped after 2 passes" "$WOUT"
runwatch_at "$((T0 + 30 + 400))" abc
check_contains "LOOP246: ... and the default 300 expires a record done 400s ago" "nothing live" "$WOUT"
runwatch_at "$((T0 + 30 + 100))" 0
check_contains "LOOP246: grace 0 restores the immediate exit even for a fresh done record" "nothing live" "$WOUT"

# the filter: abandoned never lingers; another session's record never lingers; failed and stopped do
mkfix grace4
spawn g4 nowt
NOW=$((T0 + 30)); must "abandon g4" aw ack g4 abandoned
runwatch_at "$((T0 + 60))" 300
check_contains "LOOP246: a fresh abandoned record does not linger" "nothing live" "$WOUT"
mkfix grace5
NOW=$T0; must "register g5" aw register g5 --type implementer --session s2
NOW=$((T0 + 30)); must "complete g5" aw complete g5
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"; : > "$tmp/queue.txt"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=2 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch --session s1 2>&1)
check_contains "LOOP246: another session's fresh done record does not keep a scoped watch lingering" "nothing live" "$WOUT"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=2 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch --session s2 2>&1)
check_contains "LOOP246: ... while its own session's watch does linger" "stopped after 2 passes" "$WOUT"
mkfix grace6
spawn g6 nowt
NOW=$((T0 + 30)); must "fail g6" aw complete g6 --reason failed
runwatch_at "$((T0 + 60))" 300
check_contains "LOOP246: a fresh failed record lingers" "stopped after 2 passes" "$WOUT"
mkfix grace7
spawn g7 nowt
NOW=$((T0 + 30)); must "stop g7" aw complete g7 --reason stopped
runwatch_at "$((T0 + 60))" 300
check_contains "LOOP246: a fresh stopped record lingers" "stopped after 2 passes" "$WOUT"

# a future timestamp (corrupt record, clock stepped back) cannot linger past the grace on the watch's own clock
mkfix grace8
spawn g8 nowt
NOW=$((T0 + 30)); must "complete g8" aw complete g8
printf '%s\n' '{"agent":"g8","type":"implementer","session":"s1","state":"done","spawn_ts":'"$T0"',"done_ts":'"$((T0 - 100000))"',"beat_ts":'"$((T0 + 900000))"'}' > "$REPO/.git/maxine-agents/agents/g8.json"
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"
printf '%s\n' "$((T0 + 120))" "$((T0 + 180))" "$((T0 + 240))" "$((T0 + 300))" "$((T0 + 360))" "$((T0 + 420))" > "$tmp/queue.txt"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=20 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 MAXINE_AGENTS_SWARM_WATCHDOGIDLEGRACESECONDS=300 "$wd" watch 2>&1); WRC=$?
check_rc "LOOP246: a future beat_ts exits once the grace has passed on the watch's own clock (rc 0)" 0 "$WRC"
check_contains "LOOP246: ... saying nothing is live" "nothing live" "$WOUT"
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"; : > "$tmp/queue.txt"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=3 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 "$wd" watch 2>&1)
check_contains "LOOP246: a future beat_ts counts as recent: watch lingers inside the grace window" "stopped after 3 passes" "$WOUT"
runwatch_at "$((T0 + 60))" 0
check_contains "LOOP246: grace 0 exits at once with a future timestamp present" "nothing live" "$WOUT"

# LOOP248: an oversized value falls back to the default before any [ ] test or $(( )); leading zeros read as decimal
runwatch_at "$((T0 + 30 + 100))" 99999999999999999999
check_not_contains "LOOP248: a 20-digit swarm.watchdogIdleGraceSeconds gives no integer-expression error" "integer expression" "$WOUT"
# the cap fires at the default 300: a record done at T0+30 lingers at T0+200 and expires at T0+400 (old code: the failing [ ] exits at once, so the queue-consumed row is the one that fails)
mkfix grace9
spawn g9 nowt
NOW=$((T0 + 30)); must "complete g9" aw complete g9
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"
printf '%s\n' "$((T0 + 200))" "$((T0 + 1000))" "$((T0 + 4000))" > "$tmp/queue.txt"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=20 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1 MAXINE_AGENTS_SWARM_WATCHDOGIDLEGRACESECONDS=99999999999999999999 "$wd" watch 2>&1)
check_not_contains "LOOP248: ... a 20-digit grace gives no integer-expression error (fixture g9)" "integer expression" "$WOUT"
check_contains "LOOP250: ... and reads as the 3600 ceiling: the record done 3970s ago expires" "nothing live" "$WOUT"
qleft=$(cat "$tmp/queue.txt" | wc -l | tr -d " ")
check_eq "LOOP250: ... lingered through T0+200 and T0+1000 (970s old: the old default 300 would have expired there, leaving a value queued) before expiring at T0+4000: all clock values consumed" "0" "$qleft"
printf '%s\n' "$((T0 + 60))" > "$tmp/now.txt"; : > "$tmp/queue.txt"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW_FILE="$tmp/now.txt" FS_QUEUE="$tmp/queue.txt" \
    AGENT_WATCHDOG_SLEEP_CMD="$tmp/fake-sleep.sh" AGENT_WATCHDOG_MAX_PASSES=3 \
    MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=08 MAXINE_AGENTS_SWARM_WATCHDOGIDLEGRACESECONDS=300 "$wd" watch 2>&1)
check_not_contains "LOOP248: swarm.watchdogPollSeconds=08 is read as decimal (no arithmetic error)" "too great for base" "$WOUT"
check_contains "LOOP248: ... and the watch runs its passes" "stopped after 3 passes" "$WOUT"

# LOOP250: each knob has a ceiling; a larger value is clamped to it
cat > "$tmp/rec-sleep.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >> "$RS_LOG"
exit 0
EOF
chmod +x "$tmp/rec-sleep.sh"
mkfix poll250
spawn p250 nowt
beat_at p250 0
: > "$tmp/rs.log"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$T0" RS_LOG="$tmp/rs.log" AGENT_WATCHDOG_SLEEP_CMD="$tmp/rec-sleep.sh" \
    AGENT_WATCHDOG_MAX_PASSES=2 MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=99999 "$wd" watch 2>&1)
check_contains "LOOP250: the watch ran its passes with an oversized poll" "stopped after 2 passes" "$WOUT"
check_eq "LOOP250: swarm.watchdogPollSeconds=99999 sleeps at most 3600 between passes" "3600" "$(head -1 "$tmp/rs.log")"
: > "$tmp/rs.log"
WOUT=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$T0" RS_LOG="$tmp/rs.log" AGENT_WATCHDOG_SLEEP_CMD="$tmp/rec-sleep.sh" \
    AGENT_WATCHDOG_MAX_PASSES=2 MAXINE_AGENTS_SWARM_WATCHDOGPOLLSECONDS=1234567890 "$wd" watch 2>&1)
check_eq "LOOP250: a 10-digit swarm.watchdogPollSeconds reads as the 3600 ceiling, not the default 30" "3600" "$(head -1 "$tmp/rs.log")"
mkfix grace250
spawn g250 nowt
NOW=$((T0 + 30)); must "complete g250" aw complete g250
runwatch_at "$((T0 + 30 + 5000))" 99999
check_rc "LOOP250: an oversized grace exits at once for a record done 5000s ago (rc 0)" 0 "$WRC"
check_contains "LOOP250: swarm.watchdogIdleGraceSeconds=99999 is clamped to 3600: a record done 5000s ago does not linger" "nothing live" "$WOUT"
check_not_contains "LOOP250: ... no max-passes linger" "stopped after" "$WOUT"
mkfix cap250
spawn c250 nowt
NOW=$((T0 + 1435 * 60)); must "beat c250" aw beat c250 end Bash
NOW=$((T0 + 1441 * 60))
out=$(cd "$REPO" && AGENT_WATCHDOG_NOW="$NOW" MAXINE_AGENTS_SWARM_WATCHDOGCAPMINUTES=99999 "$wd" probe c250 2>&1); rc=$?
check_rc "LOOP250: swarm.watchdogCapMinutes=99999 is clamped to 1440, so a spawn 1441 minutes old expires" 24 "$rc"
check_contains "LOOP250: ... with the expired verdict" "expired c250" "$out"

# LOOP264: a nudged ack restarts the cap window (measured from nudged_ts); a never-acked agent still expires at spawn+cap
mkfix cap264
spawn c264a nowt
spawn c264b nowt
NOW=$((T0 + 290 * 60)); must "beat c264a" aw beat c264a end Bash
NOW=$((T0 + 300 * 60))
expect "LOOP264: past the cap an un-acked agent is expired" c264a expired 24
must "ack nudged c264a" aw ack c264a nudged
must "beat c264a again" aw beat c264a end Bash
expect "LOOP264: acked nudged past the cap, the agent is watched (not expired again)" c264a ok 0
out=$(aw watch --once 2>&1); rc=$?
check_not_contains "LOOP264: a watch pass after the nudged ack does not re-report c264a as expired" "expired c264a" "$out"
NOW=$((T0 + 300 * 60 + (cap - 1) * 60)); must "beat c264a late" aw beat c264a end Bash
expect "LOOP264: still ok one minute before nudged_ts + cap" c264a ok 0
NOW=$((T0 + 300 * 60 + (cap + 4) * 60))
expect "LOOP264: expired again at nudged_ts + cap" c264a expired 24
expect "LOOP264: a sibling never acked stays expired" c264b expired 24

# LOOP264 fix round 1: a future nudged_ts is ignored; a hard 1440-minute bound; a resume does not restart the cap; a pre-cap nudge extends the window
mkfix cap264f
spawn f264 nowt
NOW=9999999999; must "ack nudged with a future clock" aw ack f264 nudged
NOW=$((T0 + (cap - 5) * 60)); must "beat f264" aw beat f264 end Bash
NOW=$((T0 + cap * 60))
expect "LOOP264: a nudged_ts in the future does not switch the cap off (expired)" f264 expired 24
mkfix cap264h
spawn h264 nowt
for m in 200 400 600 800 1000 1200 1400; do
    NOW=$((T0 + m * 60)); must "beat h264 $m" aw beat h264 end Bash; must "ack h264 $m" aw ack h264 nudged
done
NOW=$((T0 + 1430 * 60)); must "beat h264 1430" aw beat h264 end Bash
expect "LOOP264: repeated nudges keep an agent ok past the cap" h264 ok 0
NOW=$((T0 + 1440 * 60)); must "ack h264 1440" aw ack h264 nudged
expect "LOOP264: ... but it is expired at spawn + 1440 minutes whatever the nudges" h264 expired 24
# The 24 h bound is final by design: an agent revived a day after its spawn stays expired after
# a nudge (the orchestrator acks it took-over/abandoned and spawns a fresh agent instead).
mkfix cap264z
spawn z264 nowt
NOW=$((T0 + 5 * 60)); must "beat z264" aw beat z264 end Bash
must "complete z264" aw complete z264
NOW=$((T0 + 1500 * 60)); must "revive z264 (beat)" aw beat z264 start Bash
must "ack z264 nudged" aw ack z264 nudged
NOW=$((T0 + 1501 * 60)); must "beat z264 1501" aw beat z264 end Bash
NOW=$((T0 + 1506 * 60))
expect "LOOP264: an agent revived past spawn + 1440 minutes stays expired after a nudge" z264 expired 24
mkfix cap264r
spawn r264 nowt
NOW=$((T0 + 10 * 60)); must "beat r264" aw beat r264 end Bash
must "complete r264" aw complete r264
NOW=$((T0 + 200 * 60)); must "resume r264 (register)" aw register r264 --type implementer --session s1
check_contains "LOOP264: the resume is stamped as resume_ts" "\"resume_ts\":$NOW" "$(rec r264)"
NOW=$((T0 + (cap - 5) * 60)); must "beat r264 late" aw beat r264 end Bash
NOW=$((T0 + cap * 60))
expect "LOOP264: a resume does not restart the cap (expired at spawn + cap)" r264 expired 24
mkfix cap264p
spawn p264 nowt
NOW=$((T0 + 100 * 60)); must "beat p264 100" aw beat p264 end Bash; must "ack p264 nudged before the cap" aw ack p264 nudged
NOW=$((T0 + 300 * 60)); must "beat p264 300" aw beat p264 end Bash
expect "LOOP264: a nudge before the cap extends the window (ok at 300m)" p264 ok 0
NOW=$((T0 + (100 + cap) * 60))
expect "LOOP264: ... and it is expired at nudged_ts + cap" p264 expired 24

# LOOP266: a spawn_ts in the future reads as missing (persisted as the pass time by watch), so it
# cannot switch off the cap and the 1440 bound; a nudged_ts in the future does not make the quiet /
# never-started calculation read active; a digit string over 18 digits is a missing numeric.
mkfix fut266s
spawn s266
printf '%s\n' '{"agent":"s266","type":"implementer","session":"s1","state":"running","spawn_ts":9999999999,"worktree":"'"$REPO"'/.wt/agent-s266","base":"main"}' > "$REPO/.git/maxine-agents/agents/s266.json"
NOW=$((T0 + 5 * 60)); must "watch pass over a future spawn_ts" aw watch --once
check_contains "LOOP266: a future spawn_ts is replaced by the pass time" "\"spawn_ts\":$NOW" "$(rec s266)"
NOW=$((T0 + (cap + 10) * 60)); must "beat s266" aw beat s266 end Bash
NOW=$((T0 + (cap + 20) * 60))
expect "LOOP266: a future spawn_ts does not switch the cap off (expired)" s266 expired 24
mkfix fut266n
spawn n266
NOW=9999999999; must "ack nudged with a future clock" aw ack n266 nudged
NOW=$((T0 + (first + 5) * 60))
expect "LOOP266: a future nudged_ts does not hide a never-started agent" n266 never-started 20
mkfix big266
spawn b266
printf '%s\n' '{"agent":"b266","type":"implementer","session":"s1","state":"running","spawn_ts":99999999999999999999,"beat_ts":99999999999999999999,"nudged_ts":99999999999999999999,"worktree":"'"$REPO"'/.wt/agent-b266","base":"main"}' > "$REPO/.git/maxine-agents/agents/b266.json"
NOW=$((T0 + 5 * 60)); out=$(aw probe b266 2>&1)
check_not_contains "LOOP266: a 20-digit record numeric gives no integer-expression noise" "integer expression" "$out"
check_contains "LOOP266: ... and reads as missing (age 0m)" "age=0m" "$out"

# LOOP267: a future beat_ts / resume_ts is ignored like a future nudged_ts (it must not count as
# the latest signal); the 18/19-digit bound of _aw_numget is pinned from both sides.
mkfix fb267
spawn fb267
printf 'x\n' > "$REPO/.wt/agent-fb267/f.txt"
epoch_touch "$REPO/.wt/agent-fb267/f.txt" $((T0 - 100))
printf '%s\n' '{"agent":"fb267","type":"implementer","session":"s1","state":"running","spawn_ts":'"$T0"',"beat_ts":9999999999,"beat":"end","worktree":"'"$REPO"'/.wt/agent-fb267","base":"main"}' > "$REPO/.git/maxine-agents/agents/fb267.json"
NOW=$((T0 + (soft + 5) * 60))
expect "LOOP267: a future beat_ts does not hide a quiet agent" fb267 quiet 21
mkfix fr267
spawn fr267
printf 'x\n' > "$REPO/.wt/agent-fr267/f.txt"
epoch_touch "$REPO/.wt/agent-fr267/f.txt" $((T0 - 100))
printf '%s\n' '{"agent":"fr267","type":"implementer","session":"s1","state":"running","spawn_ts":'"$T0"',"resume_ts":9999999999,"worktree":"'"$REPO"'/.wt/agent-fr267","base":"main"}' > "$REPO/.git/maxine-agents/agents/fr267.json"
NOW=$((T0 + (soft + 5) * 60))
expect "LOOP267: a future resume_ts does not hide a quiet agent" fr267 quiet 21
mkfix fn267
spawn fn267 nowt
printf '%s\n' '{"agent":"fn267","type":"implementer","session":"s1","state":"running","spawn_ts":'"$T0"',"resume_ts":9999999999}' > "$REPO/.git/maxine-agents/agents/fn267.json"
NOW=$((T0 + (first + 5) * 60))
expect "LOOP267: a future resume_ts does not hide a never-started agent" fn267 never-started 20
printf '%s\n' '{"agent":"fn267","type":"implementer","session":"s1","state":"running","spawn_ts":'"$T0"',"beat_ts":9999999999,"beat":"start"}' > "$REPO/.git/maxine-agents/agents/fn267.json"
expect "LOOP267: a future start beat_ts does not hide a never-started agent" fn267 never-started 20
# 19 digits overflow bash's integer range: no noise, read as missing (a mutant `-le 19` fails here)
mkfix d19267
spawn d19 nowt
printf '%s\n' '{"agent":"d19","type":"implementer","session":"s1","state":"running","spawn_ts":9999999999999999999}' > "$REPO/.git/maxine-agents/agents/d19.json"
NOW=$((T0 + 5 * 60)); out=$(aw probe d19 2>&1)
check_not_contains "LOOP267: a 19-digit spawn_ts gives no integer-expression noise" "integer expression" "$out"
check_contains "LOOP267: ... and reads as missing (age 0m)" "age=0m" "$out"
# a 12-digit clock and spawn_ts are values, not missing (a mutant `-le 10` reads spawn as now)
printf '%s\n' '{"agent":"d19","type":"implementer","session":"s1","state":"running","spawn_ts":299999999000}' > "$REPO/.git/maxine-agents/agents/d19.json"
NOW=300000000000; out=$(aw probe d19 2>&1)
check_contains "LOOP267: a 12-digit spawn_ts is read as a value (age 16m)" "age=16m" "$out"
# an 18-digit clock and spawn_ts are still values (a mutant `-le 17` reads spawn as now)
printf '%s\n' '{"agent":"d19","type":"implementer","session":"s1","state":"running","spawn_ts":299999999999999000}' > "$REPO/.git/maxine-agents/agents/d19.json"
NOW=300000000000000000; out=$(aw probe d19 2>&1)
check_contains "LOOP267: an 18-digit spawn_ts is read as a value (age 16m)" "age=16m" "$out"

# a future tip-commit time and a future file mtime are not signals either (quiet 200m, not 0m)
FUT267=$((T0 + 30 * 86400))
mkfix ft267
spawn ft267
GIT_AUTHOR_DATE="$FUT267 +0000" GIT_COMMITTER_DATE="$FUT267 +0000" \
    must "future commit ft267" git -C "$REPO/.wt/agent-ft267" commit -q --allow-empty -m work
NOW=$((T0 + 200 * 60))
expect "LOOP267: a future tip commit time does not hold quiet at 0" ft267 stalled 22
ft267_out=$(aw probe ft267 2>&1)
check_contains "LOOP267: ... the commit is still counted" "commits=1" "$ft267_out"
mkfix fm267
spawn fm267
printf 'x\n' > "$REPO/.wt/agent-fm267/f.txt"
epoch_touch "$REPO/.wt/agent-fm267/f.txt" "$FUT267"
NOW=$((T0 + 200 * 60))
expect "LOOP267: a future file mtime does not hold quiet at 0" fm267 stalled 22

# LOOP268: equality at now is a signal (pins -le against -lt in the tip-commit and mtime clamps)
mkfix eq268
spawn eq268
NOW=$((T0 + 200 * 60))
GIT_AUTHOR_DATE="$NOW +0000" GIT_COMMITTER_DATE="$NOW +0000" \
    must "commit dated exactly now eq268" git -C "$REPO/.wt/agent-eq268" commit -q --allow-empty -m work
expect "LOOP268: a tip commit dated exactly now counts (ok)" eq268 ok 0
eq268_out=$(aw probe eq268 2>&1)
check_contains "LOOP268: ... quiet is 0m" "quiet=0m" "$eq268_out"
mkfix eqm268
spawn eqm268
NOW=$((T0 + 200 * 60))
printf 'x\n' > "$REPO/.wt/agent-eqm268/f.txt"
epoch_touch "$REPO/.wt/agent-eqm268/f.txt" "$NOW"
expect "LOOP268: a file touched exactly now counts (ok)" eqm268 ok 0

# =============================================================================
# 9. An agent that is active is never expired or gone; a verdict is told once
# =============================================================================
mkfix act8
spawn act8 nowt
mins 600; must "beat act8" aw beat act8 end Bash
expect "expired: 600 minutes old and quiet 0 is ok" act8 ok 0
check_contains "... the line says so" "age=600m quiet=0m" "$out"
mins 604; expect "expired: ok while the last activity is under 5 minutes old" act8 ok 0
mins 605; expect "expired: the cap holds again after 5 minutes with no activity" act8 expired 24
must "beat act8 start" aw beat act8 start Bash
mins 640; expect "expired: a tool that runs is activity up to the hard threshold" act8 ok 0
mins 650; expect "expired: ... and none past it" act8 expired 24
mins 2000; must "beat act8 on the second day" aw beat act8 end Bash
expect "expired: an active agent is not expired after a day either" act8 ok 0
mins 2006; must "nudge act8" aw ack act8 nudged
expect "expired: a nudge is not activity of the agent" act8 expired 24

mkfix gone9
spawn gn1
spawn gn2
mins 10; must "beat gn1" aw beat gn1 end Bash; must "beat gn2" aw beat gn2 start Bash
must "remove gn1" git -C "$REPO" worktree remove --force "$REPO/.wt/agent-gn1"
must "remove gn2" git -C "$REPO" worktree remove --force "$REPO/.wt/agent-gn2"
mins 14; expect "worktree-gone: no verdict while the agent was active in the last 5 minutes" gn1 ok 0
out=$(aw watch --once 2>&1); rc=$?
check_rc "worktree-gone: ... and the watch says nothing" 0 "$rc"
mins 15; expect "worktree-gone: fires 5 minutes after the last activity" gn1 worktree-gone 23
expect "worktree-gone: a tool that was running does not hide it" gn2 worktree-gone 23

# stalls <agent> -- the agent_stall rows of one agent
stalls() { grep '"event":"agent_stall"' "$LOOP_TELEMETRY_LOG" 2>/dev/null | grep -c "\"agent\":\"$1\""; }
# pass -- one watch pass of the session that spawned the agents: POUT its text, PRC its exit code
pass() { POUT=$(aw watch --session s1 --once 2>/dev/null); PRC=$?; }
mkfix once10
spawn on1
beat_at on1 0
mins 20; pass
check_rc "told once: the first pass reports quiet" 2 "$PRC"
mins 21; pass
check_rc "told once: a new watch does not report the same verdict again" 0 "$PRC"
check_not_contains "told once: ... it does not say that every spawn is ok" "every live spawn is ok" "$POUT"
check_contains "told once: ... it names the verdict that stands" "no new verdict (still on1=quiet)" "$POUT"
check_eq "told once: ... one agent_stall row" 1 "$(stalls on1)"
check_contains "told once: the verdict nobody acknowledged stays listed" "on1 pending-verdict=quiet" "$(aw unwatched)"
spawn on2 nowt
mins 30; pass
check_contains "told once: a standing verdict does not hide another agent" "never-started on2" "$POUT"
must "complete on2" aw complete on2
beat_at on1 32
mins 33; pass
check_rc "told once: the agent is ok again" 0 "$PRC"
check_contains "told once: ... its alarm still waits for an answer" "on1 pending-verdict=quiet" "$(aw unwatched)"
mins 47; pass
check_contains "told once: quiet after ok is a change, so it is reported" "quiet on1" "$POUT"
check_eq "told once: ... a second agent_stall row" 2 "$(stalls on1)"
mins 77; pass
check_contains "told once: quiet to stalled is a change" "stalled on1" "$POUT"
must "nudge on1" aw ack on1 nudged
mins 92; pass
check_contains "told once: stalled again after a nudge is reported, with no pass between" "stalled on1" "$POUT"
must "complete on1" aw complete on1
mins 100; must "resume on1" aw register on1
mins 110; must "beat on1 110" aw beat on1 end Bash
mins 155; pass
check_contains "told once: a resumed agent starts with nothing told" "stalled on1" "$POUT"
must "abandon on1" aw ack on1 abandoned
spawn on3
must "remove on3" git -C "$REPO" worktree remove --force "$REPO/.wt/agent-on3"
mins 160; pass
check_contains "told once: the folder is gone" "worktree-gone on3" "$POUT"
must "nudge on3" aw ack on3 nudged
mins 161; pass
check_rc "told once: a nudge does not change this verdict, so it is not reported directly after it" 0 "$PRC"
mins 175; pass
check_contains "told once: ... and comes back once when it still stands" "worktree-gone on3" "$POUT"

mkfix card11
spawn cd1
spawn cd2
spawn cd3
spawn cd4 nowt
must "cd2 renames its branch" git -C "$REPO/.wt/agent-cd2" checkout -q -b topic-cd2
must "lane by agent id" lane set CARD1 agent_id=cd1 branch=other-1 state=implementing
must "lane by the branch of today" lane set CARD2 branch=topic-cd2 state=implementing
must "lane by an earlier branch" lane set CARD3 branch=worktree-agent-cd3 state=implementing
must "the lane moves on" lane set CARD3 branch=worktree-agent-new
must "lane by agent id, no folder" lane set CARD4 agent_id=cd4 state=reviewing
mins 12
for n in 1 2 3 4; do
    pass
    check_contains "the row names the card of lane $n" "cd$n card=CARD$n " "$POUT"
done
mins 30; must "beat cd1" aw beat cd1 end Bash
mins 50; pass
check_contains "the stall row holds the minutes of silence, not the age" '"verdict":"quiet","minutes":20' "$(grep '"agent":"cd1"' "$LOOP_TELEMETRY_LOG" | tail -n 1)"

# What a hook writes while the watchdog judges stays. amid <text of a git call> <shell line> <arguments>: the watchdog runs with
# the arguments, and at its first git call that holds the text the line runs, as a hook of the agent would.
mkdir -p "$tmp/fakegit"; real_git=$(command -v git)
cat > "$tmp/fakegit/git" <<'EOF_GIT'
#!/bin/bash
case " $* " in
    *"$FG_AT"*) if [ ! -e "$FG_ONCE" ]; then : > "$FG_ONCE"; PATH="$FG_PATH" /bin/bash -c "$FG_DO" >/dev/null 2>&1; fi ;;
esac
exec "$FG_GIT" "$@"
EOF_GIT
chmod +x "$tmp/fakegit/git"
amid() {
    local at="$1" line="$2"; shift 2
    rm -f "$tmp/amid.once"
    AOUT=$(cd "$REPO" && export WD="$wd" FG_AT="$at" FG_DO="$line" FG_ONCE="$tmp/amid.once" FG_PATH="$PATH" FG_GIT="$real_git" AGENT_WATCHDOG_NOW="$NOW" \
        && PATH="$tmp/fakegit:$PATH" && "$wd" "$@" 2>/dev/null); ARC=$?
    must "amid: the line ran at '$at'" test -e "$tmp/amid.once"
}
STATUS="status --porcelain -uall"
mkfix amid12
for n in 1 2 3 4; do
    spawn "am$n"; beat_at "am$n" 0; mins 50
    case "$n" in
        1) amid "$STATUS" '"$WD" complete am1' ack am1 nudged
           check_contains "amid: an end recorded while a nudge is judged stays" '"state":"done"' "$(rec am1)"
           check_contains "amid: ... and so does the nudge" "\"nudged_ts\":$NOW" "$(rec am1)" ;;
        2) amid "$STATUS" 'printf "## review-spec -- AM2 @ 1234567\n\ntext\n" | "$WD" report am2' ack am2 nudged
           check_contains "amid: a report's checksum recorded while a nudge is judged stays" '"reports":"spec@1234567=' "$(rec am2)"
           must "complete am2" aw complete am2 ;;
        3|4) at="$STATUS"; [ "$n" -eq 3 ] || at="/agent-am4 symbolic-ref"
           amid "$at" "\"\$WD\" complete am$n" watch --once
           check_rc "amid: an agent that ends while the watch judges it is not reported ($at)" 0 "$ARC"
           check_not_contains "amid: ... nor named" "am$n" "$AOUT"
           check_contains "amid: ... its record stays done" '"state":"done"' "$(rec "am$n")"
           check_not_contains "amid: ... and holds no verdict" '"verdict"' "$(rec "am$n")" ;;
    esac
done

# A verdict that a nudge left as it was comes back once
mkfix tell13
spawn tl1 nowt; beat_at tl1 1440; mins 1500; pass
check_contains "told again: an agent of 1500 minutes that went silent is told" "expired tl1" "$POUT"
must "nudge tl1" aw ack tl1 nudged
mins 1501; pass; check_rc "told again: not directly after the nudge" 0 "$PRC"
check_empty "told again: ... the nudge answered it" "$(aw unwatched | grep pending)"
mins 1514; pass; check_rc "told again: not before swarm.stallSoftMinutes" 0 "$PRC"
mins 1515; pass; check_contains "told again: after them, once more" "expired tl1" "$POUT"
check_contains "told again: ... and it waits for an answer again" "tl1 pending-verdict=expired" "$(aw unwatched)"
mins 1600; pass; check_rc "told again: not a third time without an answer" 0 "$PRC"
must "nudge tl1 again" aw ack tl1 nudged
beat_at tl1 1610; pass; check_rc "told again: a sign of life after the nudge ends it" 0 "$PRC"
check_not_contains "told again: ... nothing is told any more" '"told"' "$(rec tl1)"

# A watch without a session reports another session's agent and leaves the telling to that session
mkfix own14
sspawn ow1 A; beat_at ow1 0; mins 20
out=$(aw watch --once 2>/dev/null); rc=$?
check_contains "no session: the watch reports an agent of session A" "quiet ow1" "$out"
out=$(aw watch --session A --once 2>/dev/null); rc=$?
check_contains "no session: ... and the watch of A still does" "quiet ow1" "$out"
out=$(aw watch --session A --once 2>/dev/null); rc=$?
check_rc "no session: ... once" 0 "$rc"

# trail <id>: one digit for each pass, 2 a verdict told and 0 none: 1 minute after a beat, 60 after it, and then 1, 15 and 16 minutes
# after a nudge. gone <id>: 4 and 5 minutes after the last beat of an agent whose folder is gone.
trail() {
    local m; TRAIL=""
    mkfix "$1"; spawn "$1" nowt; beat_at "$1" 1440
    for m in 1441 1500 1501 1515 1516; do mins "$m"; pass; TRAIL="$TRAIL$PRC"; [ "$m" -ne 1500 ] || must "nudge $1" aw ack "$1" nudged; done
}
gone() {
    local m; TRAIL=""
    mkfix "$1"; spawn "$1"; beat_at "$1" 10
    must "remove $1" git -C "$REPO" worktree remove --force "$REPO/.wt/agent-$1"
    for m in 14 15; do mins "$m"; pass; TRAIL="$TRAIL$PRC"; done
}
trail tr0; check_eq "trail: told, answered, told once more" 02020 "$TRAIL"
gone go0; check_eq "trail: the folder is gone" 02 "$TRAIL"
real_wd="$wd"; mutwd="$mut/scripts/agent-watchdog.sh"
wmut() { # wmut <label> <sed expression> <trail|gone> <the digits without that rule>
    wd="$real_wd"; mutate "$2"; wd="$mutwd"
    "$3" "$1"; check_eq "mutant $1: the passes show it" "$4" "$TRAIL"
    wd="$real_wd"
}
wmut told 's/if \[ "\$V_verdict" = "\$(_aw_get "\$REC" told)" \]/if false/' trail 02222
wmut retell 's/if \[ -n "\$(_aw_get "\$REC" verdict)" \] ||/if : ||/' trail 02000
wmut expired5 's/if \[ "\$active" -eq 0 \] && { \[/if { [/' trail 20020
wmut gone5 's/V_verdict=worktree-gone; \[ "\$active" -eq 0 \] || V_verdict=ok/V_verdict=worktree-gone/' gone 20

if [ "$fail" -eq 0 ]; then
    echo "check-agent-watchdog: ok (all checks passed)"
    exit 0
fi
echo "check-agent-watchdog: $fail check(s) failed" >&2
exit 1
