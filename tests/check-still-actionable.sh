#!/bin/bash
# tests/check-still-actionable.sh -- selftest for
# plugins/maxine-agents/hooks/check-still-actionable.sh (LOOP6, Stop hook).
# Covers the safety half (always reports; never blocks by itself) and the
# PULL-MODE-GATED continuation-nudge half (LOOP8 ships the toggle skills;
# this card lands the gated read side: state file -> pullMode.default ->
# "off").
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/check-still-actionable.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-still-actionable-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID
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

[ -x "$hook" ] || report "check-still-actionable.sh is executable" 1

# ===========================================================================
# 1. On-switch: no maxine-agents.json -> exit 0, zero output.
# ===========================================================================
work="$tmp/work"
make_fixture_repo "$work"
echo dirty > "$work/dirty.txt"
out=$(printf '{}' | (cd "$work" && "$hook") 2>&1)
rc=$?
report "on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. pull-mode OFF (the default, no state file, pullMode.default unset):
#    uncommitted work present -> the hook still exits 0 (NEVER blocks Stop),
#    but reports state on stderr.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
echo dirty > "$work2/dirty.txt"
out=$(printf '{}' | (cd "$work2" && "$hook") 2>&1)
rc=$?
report "pull-mode off: uncommitted work -> still exits 0 (no forced continuation)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$out" in
    *"pull-mode=off"*) report "pull-mode off: state report names pull-mode=off" 0 ;;
    *) report "pull-mode off: state report names pull-mode=off (got: $out)" 1 ;;
esac
case "$out" in
    *"uncommitted work"*) report "pull-mode off: state report mentions uncommitted work" 0 ;;
    *) report "pull-mode off: state report mentions uncommitted work" 1 ;;
esac

# ===========================================================================
# 3. pull-mode ON via pullMode.default config: uncommitted work present ->
#    BLOCKS the stop (exit 2) with a continuation nudge.
# ===========================================================================
work3="$tmp/work3"
make_fixture_repo "$work3" '{"enabled": true, "pullMode": {"default": "on"}}'
echo dirty > "$work3/dirty.txt"
out=$(printf '{}' | (cd "$work3" && "$hook") 2>&1)
rc=$?
report "pull-mode on (config): uncommitted work -> BLOCKS (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"continue"*|*"actionable"*) report "pull-mode on: nudge message present" 0 ;;
    *) report "pull-mode on: nudge message present (got: $out)" 1 ;;
esac

# ===========================================================================
# 4. pull-mode ON, clean tree, no probes configured -> exits 0 (nothing
#    actionable to nudge about).
# ===========================================================================
work4="$tmp/work4"
make_fixture_repo "$work4" '{"enabled": true, "pullMode": {"default": "on"}}'
# make_fixture_repo stages (but does not commit) maxine-agents.json -- commit it
# so the tree is TRULY clean for this "nothing actionable" case.
git -C "$work4" commit -q -m "config"
out=$(printf '{}' | (cd "$work4" && "$hook") 2>&1)
report "pull-mode on: clean tree + no probes -> exits 0" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 5. The gitignored per-machine .claude/.pull-mode state file WINS over
#    pullMode.default -- "off" in the state file overrides a config default
#    of "on".
# ===========================================================================
work5="$tmp/work5"
make_fixture_repo "$work5" '{"enabled": true, "pullMode": {"default": "on"}}'
mkdir -p "$work5/.claude"
echo "off" > "$work5/.claude/.pull-mode"
echo dirty > "$work5/dirty.txt"
out=$(printf '{}' | (cd "$work5" && "$hook") 2>&1)
report "state file 'off' overrides pullMode.default 'on' -> does NOT block" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# And the reverse: state file "on" overrides a config default of "off".
work6="$tmp/work6"
make_fixture_repo "$work6" '{"enabled": true}'
mkdir -p "$work6/.claude"
echo "on" > "$work6/.claude/.pull-mode"
echo dirty > "$work6/dirty.txt"
out=$(printf '{}' | (cd "$work6" && "$hook") 2>&1)
rc=$?
report "state file 'on' overrides pullMode.default 'off' (the config-wide default) -> BLOCKS" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# ===========================================================================
# 6. probes.stillActionable: a configured probe's non-empty stdout forces a
#    block in pull-mode=on, even with a clean tree.
# ===========================================================================
work7="$tmp/work7"
make_fixture_repo "$work7" '{"enabled": true, "pullMode": {"default": "on"}, "probes": {"stillActionable": ["echo there-is-a-ready-card"]}}'
out=$(printf '{}' | (cd "$work7" && "$hook") 2>&1)
rc=$?
report "pull-mode on: a firing probe -> BLOCKS even with a clean tree" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"there-is-a-ready-card"*) report "probe output surfaced in the report" 0 ;;
    *) report "probe output surfaced in the report" 1 ;;
esac

# A silent probe (empty stdout) in pull-mode=on with a clean tree -> exits 0.
work8="$tmp/work8"
make_fixture_repo "$work8" '{"enabled": true, "pullMode": {"default": "on"}, "probes": {"stillActionable": ["true"]}}'
git -C "$work8" commit -q -m "config"
out=$(printf '{}' | (cd "$work8" && "$hook") 2>&1)
report "pull-mode on: a silent probe + clean tree -> exits 0" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 7. LOOP112: the unwatched-spawn probe (swarm.watchdogEnforce). Reject / block
#    cases first. A live spawn is a real linked worktree named agent-<id> plus
#    a ledger record made by agent-watchdog.sh register.
# ===========================================================================
wd="$plugin_root/scripts/agent-watchdog.sh"
# mkspawn <dir> <config-json> <id> -- fixture repo + one registered live spawn
_wd_block() { case "$1" in (*watchdogEnforce*) printf "%s" "$1" ;; (*) printf "%s" "$1" | sed "s/^{/{\"swarm\": {\"watchdogEnforce\": \"block\"}, /" ;; esac; }
mkspawn() {
    # a fixture that does not set watchdogEnforce gets the blocking mode these cases exercise (the shipped default is advise)
    make_fixture_repo "$1" "$(_wd_block "$2")"
    git -C "$1" commit -q -m "config"
    git -C "$1" worktree add -q "$tmp/wts-$3/agent-$3" -b "worktree-agent-$3" >/dev/null 2>&1
    (cd "$1" && AGENT_WATCHDOG_NOW=1000000000 "$wd" register "$3" >/dev/null 2>&1)
}
runhook() { # runhook <dir> -> out rc
    out=$(printf '{}' | (cd "$1" && "$hook") 2>&1)
    rc=$?
}
has() { # has <desc> <needle>  (in $out)
    case "$out" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected [$2] in: $out)" 1 ;;
    esac
}
hasnt() {
    case "$out" in
        *"$2"*) report "$1 (did not expect [$2] in: $out)" 1 ;;
        *) report "$1" 0 ;;
    esac
}
rcis() { report "$1" "$([ "$rc" -eq "$2" ] && echo 0 || echo 1)"; }
# runnable <desc> <script-basename> -- the quoted path before "<script>" in $out is absolute, exists, holds no `$`
runnable() {
    local line p
    line=$(printf '%s\n' "$out" | grep -F "/scripts/$2\"" | head -1)
    p=${line#*\"}; p=${p%%\"*}
    case "$p" in
        (/*'$'*|[!/]*|'') report "$1 (path [$p] in: $line)" 1 ;;
        (*) report "$1" "$([ -f "$p" ] && echo 0 || echo 1)" ;;
    esac
}

w1="$tmp/w-spawn1"
mkspawn "$w1" '{"enabled": true}' s1
runhook "$w1"
rcis "live spawn, no watchdog, pull-mode OFF: BLOCKS (exit 2)" 2
has "no-watchdog block names the spawn" "s1: no-watchdog"
has "no-watchdog block gives the exact arm command" "\"$plugin_root/scripts/agent-watchdog.sh\" watch"
runnable "no-watchdog arm command names an absolute, existing path with no \$" agent-watchdog.sh
has "no-watchdog block says to run it as a background command" "BACKGROUND command"

w2="$tmp/w-spawn2"
mkspawn "$w2" '{"enabled": true, "pullMode": {"default": "on"}}' s2
runhook "$w2"
rcis "live spawn, no watchdog, pull-mode ON: BLOCKS (exit 2)" 2
has "pull-mode ON block also gives the arm command" "\"$plugin_root/scripts/agent-watchdog.sh\" watch"

# a pending verdict blocks and names ack, even with a live watchdog pid
w3="$tmp/w-spawn3"
mkspawn "$w3" '{"enabled": true}' s3
(cd "$w3" && AGENT_WATCHDOG_NOW=$((1000000000 + 700)) "$wd" watch --once >/dev/null 2>&1)
printf '%s\n' "$$" > "$w3/.git/maxine-agents/agents/.watchdog.pid"
runhook "$w3"
rcis "a pending verdict BLOCKS even when a watchdog pid is live" 2
has "pending-verdict block names the verdict" "s3: pending-verdict=never-started"
has "pending-verdict block names the ack command" 'agent-watchdog.sh" ack s3 <nudged|took-over|abandoned>'
runnable "pending-verdict ack command names an absolute, existing path with no \$" agent-watchdog.sh
has "pending-verdict block says what a never-started verdict calls for" "nudge it once"
rm -f "$w3/.git/maxine-agents/agents/.watchdog.pid"

# a live watchdog pid and no verdict: nothing to enforce
w4="$tmp/w-spawn4"
mkspawn "$w4" '{"enabled": true}' s4
printf '%s\n' "$$" > "$w4/.git/maxine-agents/agents/.watchdog.pid"
runhook "$w4"
rcis "a live watchdog pid and no verdict does NOT block" 0
hasnt "... and prints no watchdog line" "no-watchdog"

# advise: the lines join the advisory lines, pull-mode behaviour unchanged
w5="$tmp/w-spawn5"
mkspawn "$w5" '{"enabled": true, "swarm": {"watchdogEnforce": "advise"}}' s5
runhook "$w5"
rcis "advise + pull-mode OFF: exits 0" 0
has "advise: the unwatched line is on stderr" "s5 no-watchdog"
w6="$tmp/w-spawn6"
mkspawn "$w6" '{"enabled": true, "pullMode": {"default": "on"}, "swarm": {"watchdogEnforce": "advise"}}' s6
runhook "$w6"
rcis "advise + pull-mode ON: follows the advisory behaviour (blocks)" 2
hasnt "advise + pull-mode ON: not the watchdog block message" "nobody is watching it"

# off: the probe is skipped
w7="$tmp/w-spawn7"
mkspawn "$w7" '{"enabled": true, "swarm": {"watchdogEnforce": "off"}}' s7
runhook "$w7"
rcis "off: exits 0" 0
hasnt "off: silent about the spawn" "no-watchdog"

# any other value means block
w8="$tmp/w-spawn8"
mkspawn "$w8" '{"enabled": true, "swarm": {"watchdogEnforce": "banana"}}' s8
runhook "$w8"
rcis "an unrecognised swarm.watchdogEnforce value means block" 2

# no spawns: the hook behaves exactly as before
w9="$tmp/w-nospawn"
make_fixture_repo "$w9" '{"enabled": true}'
git -C "$w9" commit -q -m "config"
runhook "$w9"
rcis "no spawns: exits 0 as before" 0
hasnt "no spawns: no watchdog text" "watchdog"
w10="$tmp/w-nospawn-on"
make_fixture_repo "$w10" '{"enabled": true, "pullMode": {"default": "on"}}'
git -C "$w10" commit -q -m "config"
runhook "$w10"
rcis "no spawns, pull-mode ON, clean tree: exits 0 as before" 0

# a completed spawn is not live
w11="$tmp/w-spawn-done"
mkspawn "$w11" '{"enabled": true}' s11
(cd "$w11" && "$wd" complete s11 >/dev/null 2>&1)
runhook "$w11"
rcis "a completed spawn does not block" 0


# R8: session scope. A Stop payload carrying session_id only sees its own
# session's spawns (and session-less ones).
mkspawn_s() { # mkspawn_s <dir> <config> <id> <session>
    make_fixture_repo "$1" "$(_wd_block "$2")"
    git -C "$1" commit -q -m "config"
    git -C "$1" worktree add -q "$tmp/wts-$3/agent-$3" -b "worktree-agent-$3" >/dev/null 2>&1
    (cd "$1" && AGENT_WATCHDOG_NOW=1000000000 "$wd" register "$3" --session "$4" >/dev/null 2>&1)
}
runhook_p() { # runhook_p <dir> <payload> -> out rc
    out=$(printf '%s' "$2" | (cd "$1" && "$hook") 2>&1)
    rc=$?
}
w20="$tmp/w-sess-b"
mkspawn_s "$w20" '{"enabled": true}' sb20 B
runhook_p "$w20" '{"session_id": "A"}'
rcis "R8: a Stop payload of session A is NOT blocked by session B's live spawn" 0
hasnt "R8: ... and prints nothing about it" "sb20"
runhook_p "$w20" '{"session_id": "B"}'
rcis "R8: a Stop payload of session B IS blocked by B's own spawn" 2
has "R8: ... the arm command carries watch --session B" 'agent-watchdog.sh" watch --session B'
runhook_p "$w20" '{}'
rcis "R8: a payload with no session_id behaves as before (blocked by any live spawn)" 2
has "R8: ... and prints the unscoped arm command" 'agent-watchdog.sh" watch'
hasnt "R8: ... with no --session" "watch --session"
runhook_p "$w20" '{"session_id": "A b;c"}'
rcis "R8: an unsafe session_id falls back to the unscoped probe (blocked)" 2
hasnt "R8: ... and is never echoed into the command" "b;c"
w21="$tmp/w-sess-a"
mkspawn_s "$w21" '{"enabled": true}' sa21 A
runhook_p "$w21" '{"session_id": "A"}'
rcis "R8: session A is blocked by its own spawn" 2
has "R8: ... and told to run watch --session A" "watch --session A"

# ===========================================================================
# 8. LOOP117: pull-mode honours a stop (A) at the concurrency cap the
#    backpressure advisory prints, and (B) on a declared, live, unexpired wait.
#    Refusal cases first. Fixtures: a ready-card probe that always fires, a live
#    watchdog pid (so the LOOP112 block stays out of the way), real linked
#    worktrees for spawns, a real background process for pid waits.
# ===========================================================================
L_CFG='{"enabled": true, "pullMode": {"default": "on"}, "probes": {"stillActionable": ["echo ready-card-exists"]}}'
L_SESS="sessL"
L_NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
L_FUTURE=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
L_PAST=$(date -u -v-1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)
l_tr="$tmp/throttle.jsonl"
for _l in 1 2 3; do printf '{"timestamp":"%s","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$L_NOW"; done > "$l_tr"
# LOOP131: text-only mentions (instruction text, prose, tool_result, an
# attachment) that the old probe counted as throttle events: zero API errors.
l_text_tr="$tmp/textonly.jsonl"
{
    printf '{"timestamp":"%s","type":"attachment","attachment":{"content":"back off on live 429/overloaded signals; rate limit"}}\n' "$L_NOW"
    printf '{"timestamp":"%s","type":"assistant","message":{"content":[{"type":"text","text":"throttle=7 unavailable=9 back off NOW, HTTP 429 overloaded"}]}}\n' "$L_NOW"
    printf '{"timestamp":"%s","type":"user","message":{"content":[{"type":"tool_result","content":"too many requests 429 overloaded"}]}}\n' "$L_NOW"
} > "$l_text_tr"
l_quiet_tr="$tmp/quiet.jsonl"
printf '{"timestamp":"%s","type":"text","text":"all fine"}\n' "$L_NOW" > "$l_quiet_tr"
# a real live process for pid waits, ended by its own pid
sleep 300 &
L_LIVE_PID=$!
trap 'kill "$L_LIVE_PID" 2>/dev/null; wait "$L_LIVE_PID" 2>/dev/null; rm -rf "${tmp:?}"' EXIT
# A dead pid from a child that exits on its own. Never kill a just-forked child
# here: killed before it execs, it still holds this shell's EXIT trap and runs
# the rm -rf of $tmp (seen while writing this section).
/usr/bin/true &
L_DEAD_PID=$!
wait "$L_DEAD_PID" 2>/dev/null

# lrepo <dir> [config] -- committed fixture repo with a live watchdog pid
lrepo() {
    make_fixture_repo "$1" "${2:-$L_CFG}"
    # a consumer ignores its own wait sentinel (an untracked one reads as uncommitted work)
    printf '%s\n' ".claude/.iteration-blocked" >> "$1/.gitignore"
    git -C "$1" add -A >/dev/null 2>&1
    git -C "$1" commit -q -m "config"
    mkdir -p "$1/.git/maxine-agents/agents"
    printf '%s\n' "$$" > "$1/.git/maxine-agents/agents/.watchdog.pid"
    printf '%s\n' "$$" > "$1/.git/maxine-agents/agents/.watchdog.$L_SESS.pid"
}
# lspawn <dir> <id> <session> -- one live spawn: a linked worktree + a ledger record
lspawn() {
    git -C "$1" worktree add -q "$tmp/lwt-$2/agent-$2" -b "worktree-agent-$2" >/dev/null 2>&1
    (cd "$1" && "$wd" register "$2" --session "$3" >/dev/null 2>&1)
    (cd "$1" && "$wd" probe "$2" >/dev/null 2>&1)   # records the worktree it sees
}
# lrun <dir> <transcript> -- the Stop hook with this session and transcript
lrun() {
    out=$(printf '{"session_id":"%s","transcript_path":"%s"}' "$L_SESS" "$2" | (cd "$1" && "$hook") 2>&1)
    rc=$?
}
# lwait <dir> <line>... -- write the sentinel
lwait() {
    local d="$1"; shift
    mkdir -p "$d/.claude"
    printf '%s\n' "$@" > "$d/.claude/.iteration-blocked"
}

# --- (A) refusals
la1="$tmp/la1"; lrepo "$la1"; lspawn "$la1" la1x "$L_SESS"
lrun "$la1" "$l_tr"
rcis "LOOP117 A: backpressure + ONE live spawn (< cap 2) -> refused" 2
has "LOOP117 A: ... with the ordinary pull text" "pull-mode is ON and there is still actionable work"

la2="$tmp/la2"; lrepo "$la2"; lspawn "$la2" la2x "$L_SESS"; lspawn "$la2" la2y "$L_SESS"
lrun "$la2" "$l_quiet_tr"
rcis "LOOP117 A: two live spawns but NO backpressure advisory -> refused" 2

# LOOP131: the cap rule keys on the STRUCTURED advisory (decision: a cap is a
# response to real throttling; two live spawns alone are ordinary parallelism).
la2b="$tmp/la2b"; lrepo "$la2b"; lspawn "$la2b" la2bx "$L_SESS"; lspawn "$la2b" la2by "$L_SESS"
lrun "$la2b" "$l_text_tr"
rcis "LOOP131 A: two live spawns at cap + only TEXT mentions (0 API errors) -> refused" 2
has "LOOP131 A: ... with the ordinary pull text, not an at-cap honour" "pull-mode is ON and there is still actionable work"
hasnt "LOOP131 A: ... and no backpressure advisory printed" "api backpressure"

la3="$tmp/la3"; lrepo "$la3"; lspawn "$la3" la3x other; lspawn "$la3" la3y other
lrun "$la3" "$l_tr"
rcis "LOOP117 A: backpressure + two live spawns of ANOTHER session -> refused" 2

la4="$tmp/la4"; lrepo "$la4"; lspawn "$la4" la4x "$L_SESS"; lspawn "$la4" la4y "$L_SESS"
git -C "$la4" worktree remove --force "$tmp/lwt-la4y/agent-la4y" >/dev/null 2>&1
lrun "$la4" "$l_tr"
rcis "LOOP117 A: a spawn whose recorded worktree is gone does not count -> refused" 2

la5="$tmp/la5"; lrepo "$la5"; lspawn "$la5" la5x "$L_SESS"; lspawn "$la5" la5y "$L_SESS"
echo dirty > "$la5/dirty.txt"
lrun "$la5" "$l_tr"
rcis "LOOP117 A: at the cap with uncommitted work -> refused" 2
has "LOOP117 A: ... and told not to start another card" "Do NOT start another card"
hasnt "LOOP117 A: ... without the RANK-and-PULL text" "RANK and PULL"


# --- (A) allows
la7="$tmp/la7"; lrepo "$la7"; lspawn "$la7" la7x "$L_SESS"; lspawn "$la7" la7y "$L_SESS"
lrun "$la7" "$l_tr"
rcis "LOOP117 A: backpressure + two live spawns of this session, clean tree -> honoured" 0
has "LOOP117 A: ... with the reason" "stop honoured: at the concurrency cap: 2 live spawn(s)"
hasnt "LOOP117 A: ... and no pull instruction" "RANK and PULL"

la8="$tmp/la8"; lrepo "$la8" '{"enabled": true, "pullMode": {"default": "on"}, "probes": {"stillActionable": ["echo ready-card-exists"], "apiThrottleCap": 1}}'
lspawn "$la8" la8x "$L_SESS"
lrun "$la8" "$l_tr"
rcis "LOOP117 A: probes.apiThrottleCap=1 with one live spawn -> honoured" 0

la9="$tmp/la9"; lrepo "$la9" '{"enabled": true, "pullMode": {"default": "on"}, "probes": {"stillActionable": ["echo ready-card-exists"], "apiThrottleCap": "x"}}'
lspawn "$la9" la9x "$L_SESS"
lrun "$la9" "$l_tr"
rcis "LOOP117 A: a non-numeric cap falls back to 2 (one spawn -> refused)" 2

# --- (B) refusals
lb1="$tmp/lb1"; lrepo "$lb1"; lwait "$lb1" "waiting on x" "waiting-on: pid:$L_DEAD_PID" "deadline:$L_FUTURE"
lrun "$lb1" "$l_quiet_tr"
rcis "LOOP117 B: a dead pid -> refused" 2

lb2="$tmp/lb2"; lrepo "$lb2"; lwait "$lb2" "waiting-on: pid:$L_LIVE_PID" "deadline:$L_PAST"
lrun "$lb2" "$l_quiet_tr"
rcis "LOOP117 B: a passed deadline -> refused" 2

lb3="$tmp/lb3"; lrepo "$lb3"; lwait "$lb3" "waiting-on: pid:$L_LIVE_PID"
lrun "$lb3" "$l_quiet_tr"
rcis "LOOP117 B: no deadline line -> refused" 2

lb4="$tmp/lb4"; lrepo "$lb4"
lrun "$lb4" "$l_quiet_tr"
rcis "LOOP117 B: no sentinel -> refused as before" 2

lb5="$tmp/lb5"; lrepo "$lb5"; lwait "$lb5" "waiting-on: owner" "deadline:$L_FUTURE"
lrun "$lb5" "$l_quiet_tr"
rcis "LOOP117 B: an unverifiable target (owner) -> refused" 2

lb6="$tmp/lb6"; lrepo "$lb6"; lwait "$lb6" "waiting-on: pid:$L_LIVE_PID" "waiting-on: pid:$L_DEAD_PID" "deadline:$L_FUTURE"
lrun "$lb6" "$l_quiet_tr"
rcis "LOOP117 B: one live and one dead target -> refused" 2

lb7="$tmp/lb7"; lrepo "$lb7"; lwait "$lb7" "waiting-on: pid:$L_LIVE_PID" "deadline:$L_FUTURE"
echo dirty > "$lb7/dirty.txt"
lrun "$lb7" "$l_quiet_tr"
rcis "LOOP117 B: a live wait with uncommitted work -> refused" 2

lb8="$tmp/lb8"; lrepo "$lb8"; mkdir -p "$lb8/.claude"
printf '%s\n' "waiting-on: pid:$L_LIVE_PID" "deadline:$L_FUTURE" > "$tmp/lb8-real"
ln -s "$tmp/lb8-real" "$lb8/.claude/.iteration-blocked"
lrun "$lb8" "$l_quiet_tr"
rcis "LOOP117 B: a symlinked sentinel -> refused" 2

lb9="$tmp/lb9"; lrepo "$lb9"; lwait "$lb9" "waiting-on: agent-wt:nosuch" "deadline:$L_FUTURE"
lrun "$lb9" "$l_quiet_tr"
rcis "LOOP117 B: agent-wt:<id> with no worktree and no ledger record -> refused" 2

lb10="$tmp/lb10"; lrepo "$lb10"; lspawn "$lb10" lb10x "$L_SESS"; (cd "$lb10" && "$wd" complete lb10x >/dev/null 2>&1)
lwait "$lb10" "waiting-on: agent:lb10x" "deadline:$L_FUTURE"
lrun "$lb10" "$l_quiet_tr"
rcis "LOOP117 B: agent:<id> whose ledger record is complete -> refused" 2

lb11="$tmp/lb11"; lrepo "$lb11"; lwait "$lb11" "waiting-on: pid:1" "deadline:$L_FUTURE"
lrun "$lb11" "$l_quiet_tr"
rcis "LOOP117 B: pid:1 (not a waitable child) -> refused" 2

lb12="$tmp/lb12"; lrepo "$lb12"; lwait "$lb12" "waiting-on: agent:a;b" "deadline:$L_FUTURE"
lrun "$lb12" "$l_quiet_tr"
rcis "LOOP117 B: a malformed agent id -> refused" 2

# --- (B) allows
lb20="$tmp/lb20"; lrepo "$lb20"; lwait "$lb20" "waiting on the gate" "waiting-on: pid:$L_LIVE_PID" "deadline:$L_FUTURE"
lrun "$lb20" "$l_quiet_tr"
rcis "LOOP117 B: a live pid with a future deadline -> honoured" 0
has "LOOP117 B: ... naming the wait" "stop honoured: a declared wait in .claude/.iteration-blocked: pid:$L_LIVE_PID live until $L_FUTURE"
[ -f "$lb20/.claude/.iteration-blocked" ]; report "LOOP117 B: the sentinel is left in place (read only)" $?

lb21="$tmp/lb21"; lrepo "$lb21"; mkdir -p "$lb21/.claude/worktrees/agent-wtlive"
lwait "$lb21" "waiting-on: agent-wt:wtlive" "deadline: $L_FUTURE"
lrun "$lb21" "$l_quiet_tr"
rcis "LOOP117 B: agent-wt:<id> whose worktree exists (deadline with a space) -> honoured" 0

lb22="$tmp/lb22"; lrepo "$lb22"; lspawn "$lb22" lb22x "$L_SESS"
lwait "$lb22" "waiting-on: agent:lb22x" "deadline:$L_FUTURE"
lrun "$lb22" "$l_quiet_tr"
rcis "LOOP117 B: agent:<id> with a running ledger record -> honoured" 0

lb13="$tmp/lb13"; lrepo "$lb13"; lwait "$lb13" "waiting-on: task:abc" "deadline:$L_FUTURE"
lrun "$lb13" "$l_quiet_tr"
rcis "LOOP117 B: an unknown target kind (task:<x>) -> refused" 2

# the escaped path holds a live wait, so only the path rule refuses it
lb23="$tmp/lb23"; lrepo "$lb23" '{"enabled": true, "pullMode": {"default": "on", "waitSentinel": "../lb23-escape"}, "probes": {"stillActionable": ["echo ready-card-exists"]}}'
printf '%s\n' "waiting-on: pid:$L_LIVE_PID" "deadline:$L_FUTURE" > "$tmp/lb23-escape"
lrun "$lb23" "$l_quiet_tr"
rcis "LOOP117 B: a pullMode.waitSentinel that leaves the repo is ignored -> refused" 2

# LOOP252: the swarm-liveness line reads swarm.stallSoftMinutes through the shared 1440 cap.
# One active lane quiet for 1441 minutes, soft=99999: capped -> the lane is stalled and the
# line says "quiet past 1440m"; uncapped (or a helper that prints 0) it would not match.
wl="$tmp/w-lane252"
make_fixture_repo "$wl" '{"enabled": true}'
git -C "$wl" commit -q -m "config"
(cd "$wl" && "$plugin_root/scripts/swarm-lane.sh" set L252 state=implementing >/dev/null 2>&1)
l252_old=$(date -u -d "-1441 minutes" +%FT%TZ 2>/dev/null || date -u -v -1441M +%FT%TZ 2>/dev/null)
l252_f="$wl/.git/maxine-agents/swarm/lanes/L252.json"
sed 's/"updated_ts":"[^"]*"/"updated_ts":"'"$l252_old"'"/' "$l252_f" > "$l252_f.new" && mv "$l252_f.new" "$l252_f"
out=$(printf '{}' | (cd "$wl" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=99999 "$hook") 2>&1)
has "LOOP252: soft=99999 is capped at 1440 -> the stall line says quiet past 1440m" "1 quiet past 1440m"

# ===========================================================================
# LOOP109: the machine-local state files are exempt from "uncommitted work" only as whole,
# non-rename porcelain entries; a renamed-into or nested look-alike is still work.
# ===========================================================================
mkpull() { # mkpull <dir>: pull mode on, config committed, one committed source file
    make_fixture_repo "$1" '{"enabled": true, "pullMode": {"default": "on"}}'
    mkdir -p "$1/src"; echo 'int main(void){return 0;}' > "$1/src/main.c"
    git -C "$1" add -A && git -C "$1" commit -q -m base
}
w1="$tmp/l109-ok"; mkpull "$w1"
echo x > "$w1/.claude/.idle-nudge.log"
printf '{}' | (cd "$w1" && "$hook") >/dev/null 2>&1; rc=$?
report "LOOP109: only .claude/.idle-nudge.log untracked -> no refusal" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
echo x > "$w1/.claude/.idle-nudge.AbC123.log"
printf '{}' | (cd "$w1" && "$hook") >/dev/null 2>&1; rc=$?
report "LOOP109: the 6-char temp state file is exempt too" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
w2="$tmp/l109-rename"; mkpull "$w2"
git -C "$w2" mv src/main.c .claude/.idle-nudge.x.log
printf '{}' | (cd "$w2" && "$hook") >/dev/null 2>&1; rc=$?
report "LOOP109: a staged rename into .claude/.idle-nudge.x.log is still work (refused)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
w3="$tmp/l109-dir"; mkpull "$w3"
mkdir -p "$w3/.claude/.idle-nudge.d"; echo k > "$w3/.claude/.idle-nudge.d/keep"; git -C "$w3" add -A; git -C "$w3" commit -q -m keep
echo x > "$w3/.claude/.idle-nudge.d/work.log"
printf '{}' | (cd "$w3" && "$hook") >/dev/null 2>&1; rc=$?
report "LOOP109: .claude/.idle-nudge.d/work.log is still work (refused)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
w4="$tmp/l109-cat"; mkpull "$w4"
echo x > "$w4/.claude/.idle-nudge.catalog"
printf '{}' | (cd "$w4" && "$hook") >/dev/null 2>&1; rc=$?
report "LOOP109: .claude/.idle-nudge.catalog is still work (refused)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
w5="$tmp/l109-hb"; mkpull "$w5"
echo x > "$w5/src/.plugin-hook-heartbeat.jsonl"
printf '{}' | (cd "$w5" && "$hook") >/dev/null 2>&1; rc=$?
report "LOOP109: a heartbeat-named file outside .claude is still work (refused)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# The branch-push recovery line: pull-mode ON and a branch holding commits the remote lacks.
bpw="$tmp/bp-unpushed"
git init -q --bare "$tmp/bp-remote.git"
make_fixture_repo "$bpw" '{"enabled": true, "pullMode": {"default": "on"}}'
echo '.claude/' >> "$bpw/.git/info/exclude"
git -C "$bpw" commit -q -m config
git -C "$bpw" branch -M main
git -C "$bpw" remote add origin "$tmp/bp-remote.git"
git -C "$bpw" push -q origin main
git -C "$bpw" remote set-head origin main >/dev/null
# the first tick records the baseline; only a branch made after it counts as unpushed
(cd "$bpw" && MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=300 "$plugin_root/scripts/branch-push.sh" tick </dev/null >/dev/null 2>&1)
git -C "$bpw" worktree add -q "$tmp/bp-wt" -b feat-u main >/dev/null 2>&1
echo work > "$tmp/bp-wt/u.txt"; git -C "$tmp/bp-wt" add u.txt; git -C "$tmp/bp-wt" commit -q -m work
runhook "$bpw"
has "unpushed branch: the block names the publish command" 'branch-push.sh" final --worktrees'
runnable "branch-push publish command names an absolute, existing path with no \$" branch-push.sh

# ===========================================================================
# An off written by hand over an armed on: the Stop is still judged as pull mode on, the hook says
# why and records it once, and the owner's interrupt and the refusal cap still end the turn.
# ===========================================================================
uo="${tmp:?}/unproven-off"
make_fixture_repo "$uo" '{"enabled": true, "pullMode": {"maxRefusalsPerTurn": 2}}'
git -C "$uo" commit -q -m config
echo dirty > "$uo/dirty.txt"
(cd "$uo" && CLAUDE_CODE_SESSION_ID=sess-A "$plugin_root/scripts/pull-mode.sh" on --session >/dev/null 2>&1)
printf 'off\n' > "$uo/.claude/.pull-mode"
uo_tx="$tmp/unproven-off.jsonl"
printf '%s\n' '{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"go"}}' > "$uo_tx"
runhook_uo() { # <stop_hook_active> -- the hook as sess-A; sets out rc
    out=$(printf '{"session_id":"sess-A","transcript_path":"%s","stop_hook_active":%s}' "$uo_tx" "$1" \
        | (cd "$uo" && CLAUDE_CODE_SESSION_ID=sess-A LOOP_TELEMETRY_LOG="$tmp/uo-telemetry.jsonl" "$hook") 2>&1)
    rc=$?
}
runhook_uo false
rcis "a bare off written by hand over an armed on: the Stop is still refused (exit 2)" 2
has "the refusal is the pull-mode-on one" "pull-mode is ON"
has "the hook says the off without proof was ignored" "without proof"
has "the hook says how to stop properly" "/maxine-agents:pull-stop"
[ "$(grep -c '"event":"pull_mode_unproven_off"' "$tmp/uo-telemetry.jsonl" 2>/dev/null)" = 1 ]
report "the ignored off is recorded as one telemetry event" $?
rm -f "${uo:?}/.claude/.pull-mode"
runhook_uo false
rcis "a deleted state file over an armed on: the Stop is still refused" 2
printf 'off\n' > "$uo/.claude/.pull-mode"
runhook_uo true; runhook_uo true
rcis "pullMode.maxRefusalsPerTurn still breaks a loop of refusals under an ignored off" 0
has "the cap line names pullMode.maxRefusalsPerTurn" "maxRefusalsPerTurn"
printf '%s\n' '{"type":"user","isSidechain":false,"interruptedMessageId":"msg_x","message":{"content":[{"type":"text","text":"x"}]}}' >> "$uo_tx"
runhook_uo false
rcis "an owner interrupt still ends the turn under an ignored off" 0
has "the owner stop is honoured" "stop honoured: the owner rejected a tool call or interrupted"
printf 'off\n' > "$uo/.claude/.pull-mode"; rm -f "${uo:?}/.git/maxine-agents/pull-mode-armed"
printf '%s\n' '{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"go"}}' > "$uo_tx"
runhook_uo false
rcis "a bare off with no armed on (an old file) is still off" 0
hasnt "no ignored-off line without an armed on" "without proof"

# ===========================================================================
# Startable work: with pull mode on, a card swarm-scheduler.sh next would spawn refuses a clean stop.
# A hold, a failing or slow read, and a card outside the run scope do not. The scheduler, lane, queue and
# claim readers are fakes in a copy of the plugin (FAKE_DIR/<script>.<verb>.out, .rc and .sleep; each call's
# arguments land in <script>.<verb>.args). A second copy keeps the real scheduler over the fake ready list, for
# the rows where the run scope must act before its budget and conflict checks.
# ===========================================================================
rp="${tmp:?}/rplug"; cp -R "$plugin_root" "$rp"
rfake="${tmp:?}/rfakes"
for s in swarm-scheduler swarm-lane merge-queue claim-card; do
    printf '%s\n' '#!/bin/bash' 'n=$(basename "$0" .sh).${1:-}' 'printf "%s\n" "$*" >> "$FAKE_DIR/$n.args"' \
        '[ ! -f "$FAKE_DIR/$n.sleep" ] || sleep "$(cat "$FAKE_DIR/$n.sleep")"' \
        '[ ! -f "$FAKE_DIR/$n.out" ] || cat "$FAKE_DIR/$n.out"' \
        'exit "$(cat "$FAKE_DIR/$n.rc" 2>/dev/null || echo 0)"' > "$rp/scripts/$s.sh"
done
rhook="$rp/hooks/check-still-actionable.sh"
rq="${tmp:?}/rplug-sched"; cp -R "$rp" "$rq"; cp "$plugin_root/scripts/swarm-scheduler.sh" "$rq/scripts/swarm-scheduler.sh"
rw="${tmp:?}/ready"
make_fixture_repo "$rw" '{"enabled": true, "kanban": {"source": "files"}, "pullMode": {"default": "on", "maxRefusalsPerTurn": 3}}'
printf '%s\n' ".claude/.iteration-blocked" ".claude/.pull-mode" >> "$rw/.gitignore"
mkdir -p "$rw/kanban/backlog"
for c in "LOOP7 ga src/a.sh" "LOOP8 other src/b.sh"; do
    set -- $c
    printf '%s\n' --- "id: $1" "epic: $2" "depends_on: []" 'gate: ""' "requires: []" --- "# $1" "" "## Exact files to touch" "- $3" \
        > "$rw/kanban/backlog/$1-x.md"
done
git -C "$rw" add -A >/dev/null 2>&1; git -C "$rw" commit -q -m config
rtx="$tmp/ready.jsonl"
r_fb='{"type":"user","message":{"role":"user","content":"Stop hook feedback:\n[check-still-actionable] pull-mode is ON and there is still actionable work."}}'
r_txt='{"type":"assistant","message":{"content":[{"type":"text","text":"waiting"}]}}'
r_tool='{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}]}}'
rfakes() { # every reader empty, no state file, no armed marker, no refusal count, an empty transcript
    rm -rf "${rfake:?}"; mkdir -p "${rfake:?}"; : > "$rtx"
    rm -f "${rw:?}/.claude/.pull-mode" "${rw:?}/.git/maxine-agents/pull-mode-armed" "${rw:?}/.claude/.stop-refusals.log"
    rm -rf "${rw:?}/.git/maxine-agents/stop-state" # and no report the session has read
}
rnext() { printf '%s\n' "$@" '# cap=3 active=0 throttle=0 load=ok picked=1 live=0' > "$rfake/swarm-scheduler.next.out"; }
rowner="$tmp/ready-owner.jsonl" # the owner's message a scope is bound to
printf '%s\n' '{"type":"user","origin":{"kind":"human"},"isSidechain":false,"uuid":"u-r1","message":{"role":"user","content":"pull"}}' > "$rowner"
rscope() { (cd "$rw" && MAXINE_AGENTS_TRANSCRIPT="$rowner" CLAUDE_CODE_SESSION_ID=sessR "$rp/scripts/pull-mode.sh" on --session --scope "$1" >/dev/null 2>&1); }
rstop() { # <stop_hook_active> -- the hook as sessR; sets out rc
    out=$(printf '{"session_id":"sessR","transcript_path":"%s","stop_hook_active":%s}' "$rtx" "$1" \
        | (cd "$rw" && FAKE_DIR="$rfake" CLAUDE_CODE_SESSION_ID=sessR LOOP_TELEMETRY_LOG="$tmp/ready-telemetry.jsonl" "$rhook") 2>&1)
    rc=$?
}

rfakes; rnext; rstop false
rcis "ready: nothing the scheduler would spawn -> a clean stop is allowed" 0
rfakes; rnext "spawn LOOP7" "spawn LOOP8"; rstop false
rcis "ready: a card the scheduler would spawn refuses a clean stop" 2
has "ready: the refusal names the cards" "Ready to start now (swarm-scheduler.sh next): LOOP7 LOOP8"
has "ready: ... with the pull instruction" "RANK and PULL"

# the run scope goes to the real scheduler as next --only, ahead of its budget and conflict checks
rqstop() { # <stop_hook_active> -- the hook from the copy with the real scheduler, at cap 1; sets out rc
    out=$(printf '{"session_id":"sessR","transcript_path":"%s","stop_hook_active":%s}' "$rtx" "$1" \
        | (cd "$rw" && FAKE_DIR="$rfake" CLAUDE_CODE_SESSION_ID=sessR MAXINE_AGENTS_SWARM_MAXAGENTS=1 \
            LOOP_TELEMETRY_LOG="$tmp/ready-telemetry.jsonl" "$rq/hooks/check-still-actionable.sh") 2>&1)
    rc=$?
}
rfakes; printf '%s\n' LOOP7 LOOP8 > "$rfake/claim-card.ready.out"; rscope "LOOP8"; rqstop false
rcis "scope: ready LOOP7 LOOP8 at cap 1, scope LOOP8 -> refused" 2
has "scope: ... naming the card in scope the out-of-scope one would have crowded out" "swarm-scheduler.sh next): LOOP8"
hasnt "scope: ... and not the one outside it" "next): LOOP7"
rfakes; printf '%s\n' LOOP7 > "$rfake/claim-card.ready.out"; rscope "LOOP8"; rqstop false
rcis "scope: a ready card outside an id scope does not refuse" 0
rfakes; printf '%s\n' LOOP8 > "$rfake/claim-card.ready.out"; rscope "epic:ga"; rqstop false
rcis "scope: a ready card of another epic does not refuse an epic scope" 0
rfakes; printf '%s\n' LOOP8 LOOP7 > "$rfake/claim-card.ready.out"; rscope "epic:ga"; rqstop false
rcis "scope: a ready card of the scoped epic refuses, ranked below another epic's card at cap 1" 2
has "scope: ... and is named" "next): LOOP7"
rfakes; printf '%s\n' LOOP7 LOOP8 > "$rfake/claim-card.ready.out"; rqstop false
rcis "scope: an unscoped on (config default) refuses for the first ready card" 2
has "scope: ... and names it" "next): LOOP7"
# the hook hands the scope over and believes the scheduler's answer
rfakes; rscope "LOOP8 epic:ga"; rnext "spawn LOOP8"; rstop false
grep -qx -- 'next --only LOOP8 epic:ga' "$rfake/swarm-scheduler.next.args" 2>/dev/null; report "scope: the hook calls next --only with the run scope" $?
rfakes; rnext "spawn LOOP7"; rstop false
grep -qx -- 'next' "$rfake/swarm-scheduler.next.args" 2>/dev/null; report "scope: an unscoped on calls next with no --only" $?
rfakes; rscope "LOOP7 epic:ga"; rnext "# scope: the card epics could not be read; only the ids --only lists count"; rstop false
rcis "scope: card epics that cannot be read do not refuse by themselves" 0
has "scope: ... and the report says so" "card epics could not be read"
rfakes; rscope "LOOP7 epic:ga"; rnext "# scope: the card epics could not be read; only the ids --only lists count" "spawn LOOP7"; rstop false
rcis "scope: an id the scope lists still refuses when the epics cannot be read" 2

# holds: the session cannot start a card. The ready list holds cards and a spawn line sits beside the hold, so a
# hook that ignored the hold would refuse.
rhold() { # <hold line> <audit line>
    printf '%s\n' LOOP7 LOOP8 > "$rfake/claim-card.ready.out"
    printf '%s\n' "$1" "spawn LOOP7" "$2" > "$rfake/swarm-scheduler.next.out"
}
rfakes; rhold '# hold: at-cap' '# cap=3 active=3 throttle=0 load=ok picked=0 live=0'; rstop false
rcis "hold: at-cap does not refuse a clean stop, with cards ready" 0
has "hold: ... and the report names the hold" "the scheduler holds: at-cap"
rfakes; rhold '# hold: load (1m loadavg over ncpu*2)' '# cap=3 active=0 throttle=0 load=high picked=0 live=0'; rstop false
rcis "hold: load does not refuse a clean stop, with cards ready" 0
rfakes; printf '%s\n' '# hold: at-cap' '# cap=3 active=3 throttle=0 load=ok picked=0 live=0' > "$rfake/swarm-scheduler.next.out"
printf '%s\n' '{"card":"LOOP9","state":"reviewing"}' '{"card":"LOOP10","state":"implementing"}' '{"card":"LOOP11","state":"ci-wait"}' > "$rfake/swarm-lane.list.out"
printf '%s\n' 'queue (head first):' '  LOOP12 swarm/LOOP12' 'lock: free' > "$rfake/merge-queue.status.out"
echo dirty > "$rw/dirty.txt"; rstop false; rm -f "${rw:?}/dirty.txt"
rcis "hold: at the cap with uncommitted work -> refused" 2
has "hold: ... the nudge says not to pull a card" "do NOT pull a card now"
has "hold: ... and names a lane that waits on the orchestrator" "lane LOOP9 (reviewing)"
has "hold: ... and a lane waiting on CI" "lane LOOP11 (ci-wait)"
hasnt "hold: ... but not a lane an implementer is still working" "LOOP10"
has "hold: ... and the queued merge" "merge queue: LOOP12 swarm/LOOP12"
hasnt "hold: ... instead of the pull instruction" "RANK and PULL"

# a failing, slow or unreadable ready list never refuses by itself, and says so
rfakes; rnext "spawn LOOP7"; echo 3 > "$rfake/swarm-scheduler.next.rc"; rstop false
rcis "read: a scheduler that fails does not refuse" 0
has "read: ... and the report says the ready list could not be read" "the ready list could not be read (swarm-scheduler.sh next failed)"
rfakes; rnext "spawn LOOP7"; echo 1 > "$rfake/claim-card.ready.rc"; rstop false
rcis "read: a ready list that fails (next still exits 0) does not refuse" 0
has "read: ... and says so" "the ready list could not be read (claim-card.sh ready failed)"
rfakes; rnext "spawn LOOP7"; echo 60 > "$rfake/swarm-scheduler.next.sleep"
t0=$(date +%s); rstop false; t1=$(date +%s)
rcis "read: a scheduler past the 20 s bound does not refuse" 0
has "read: ... and says it took too long" "took over 20s"
report "read: the whole Stop hook with a hung scheduler ends in $((t1 - t0)) s, well under its 120 s hook timeout" "$([ $((t1 - t0)) -lt 40 ] && echo 0 || echo 1)"

# the refusal cap lists the work left behind and records it
rfakes; rnext "spawn LOOP7"; printf '%s\n' '{"card":"LOOP9","state":"reviewing"}' > "$rfake/swarm-lane.list.out"
printf '%s\n' "$r_fb" "$r_tool" > "$rtx"; : > "$tmp/ready-telemetry.jsonl"
rstop false; rstop true; rstop true
rcis "cap: the third refusal of the turn (maxRefusalsPerTurn=3)" 2
rstop true
rcis "cap: the fourth stop is let through" 0
has "cap: the line lists the ready cards and the lanes left behind" "work left behind: ready: LOOP7; lane LOOP9 (reviewing)"
[ "$(grep '"event":"stop_refusal_cap"' "$tmp/ready-telemetry.jsonl" | grep '"cards":"LOOP7"' | grep -c '"lanes":"LOOP9"')" = 1 ]; rc=$?
report "cap: one stop_refusal_cap event records the card ids ($(cat "$tmp/ready-telemetry.jsonl"))" "$rc"
rfakes; rnext; printf '%s\n' "$r_fb" "$r_tool" > "$rtx"; echo dirty > "$rw/dirty.txt"
rstop false; rstop true; rstop true; rstop true; rm -f "${rw:?}/dirty.txt"
rcis "cap: reached with only uncommitted work -> the stop is let through" 0
has "cap: ... the state, which the refusals have shown, is one line first" "state (pull-mode=on) unchanged since "
has "cap: ... and the note names the uncommitted work" "work left behind: uncommitted work (1 path(s))"
hasnt "cap: ... never 'none found' for a refused stop" "none found"

# an idle re-stop on a ready card: refused with nothing to wake the session, allowed with a live wait or spawn
rfakes; rnext "spawn LOOP7"; printf '%s\n' "$r_fb" "$r_txt" > "$rtx"; rstop true
rcis "idle: a ready card and nothing to wake the session -> refused" 2
has "idle: ... saying nothing will wake it" "nothing will wake this session"
rfakes; rnext "spawn LOOP7"
printf '%s\n' "waiting-on: pid:$$" "deadline: 2099-01-01T00:00:00Z" > "$rw/.claude/.iteration-blocked"; rstop false
rm -f "${rw:?}/.claude/.iteration-blocked"
rcis "wait: a ready card refuses the first stop even with a live declared wait" 2
has "wait: ... naming the card" "next): LOOP7"
rfakes; rnext "spawn LOOP7"; printf '%s\n' "$r_fb" "$r_txt" > "$rtx"
printf '%s\n' "waiting-on: pid:$$" "deadline: 2099-01-01T00:00:00Z" > "$rw/.claude/.iteration-blocked"; rstop true
rm -f "${rw:?}/.claude/.iteration-blocked"
rcis "idle: a live declared wait wakes the session -> allowed" 0
has "idle: ... naming the wait" "a declared wait"
rfakes; rnext "spawn LOOP7"; printf '%s\n' "$r_fb" "$r_txt" > "$rtx"
mkdir -p "$rw/.git/maxine-agents/agents"
for f in .watchdog.pid .watchdog.sessR.pid; do printf '%s\n' "$$" > "$rw/.git/maxine-agents/agents/$f"; done
git -C "$rw" worktree add -q "$tmp/rwt/agent-rx" -b worktree-agent-rx >/dev/null 2>&1
for a in "register rx --session sessR" "probe rx"; do (cd "$rw" && "$rp/scripts/agent-watchdog.sh" $a >/dev/null 2>&1); done
rstop true
rcis "idle: a live spawn of this session wakes it -> allowed" 0
has "idle: ... naming the spawn" "a live spawn of this session (rx)"
git -C "$rw" worktree remove --force "$tmp/rwt/agent-rx"; rm -rf "${rw:?}/.git/maxine-agents/agents"

# the owner's interrupt still ends the turn, ready card or not
if command -v jq >/dev/null 2>&1; then
    rfakes; rnext "spawn LOOP7"
    printf '%s\n' '{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"go"}}' \
        '{"type":"user","isSidechain":false,"interruptedMessageId":"msg_x","message":{"content":[{"type":"text","text":"x"}]}}' > "$rtx"
    rstop false
    rcis "owner: an interrupt ends the turn with a card ready" 0
    has "owner: ... honoured as the owner's stop" "stop honoured: the owner rejected a tool call or interrupted"
    # so does a /maxine-agents:pull-stop that waits in the queue, until it has run and the owner goes on; an entry
    # queued before it runs first
    o_go='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"go"}}'
    o_queued='{"type":"queue-operation","operation":"enqueue","content":"/maxine-agents:pull-stop and then report","sessionId":"sessR","timestamp":"2026-12-25T00:00:00Z"}'
    o_first='{"type":"queue-operation","operation":"enqueue","content":"/maxine-agents:pull status","sessionId":"sessR","timestamp":"2026-12-25T00:00:00Z"}'
    o_next='{"type":"queue-operation","operation":"dequeue","sessionId":"sessR","timestamp":"2026-12-25T00:00:01Z"}'
    o_status='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"<command-message>maxine-agents:pull</command-message>\n<command-name>/maxine-agents:pull</command-name>\n<command-args>status</command-args>"}}'
    o_ran='{"type":"user","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"<command-message>maxine-agents:pull-stop</command-message>\n<command-name>/maxine-agents:pull-stop</command-name>\n<command-args>and then report</command-args>"}}'
    rfakes; rnext "spawn LOOP7"; printf '%s\n' "$o_go" "$r_tool" > "$rtx"; rstop false
    rcis "waiting stop: a ready card refuses the stop while none waits" 2
    printf '%s\n' "$o_first" "$o_queued" >> "$rtx"; rstop true
    rcis "waiting stop: the owner's queued pull-stop ends the turn with a card ready" 0
    has "waiting stop: ... and the hook says why" "stop honoured: the owner's /maxine-agents:pull-stop is waiting"
    printf '%s\n' "$o_next" "$o_status" "$r_tool" >> "$rtx"; rstop false
    rcis "waiting stop: ... and still does once the command queued before it has run" 0
    printf '%s\n' "$o_next" "$o_ran" "$o_go" "$r_tool" >> "$rtx"; rstop false
    rcis "waiting stop: once it has run and the owner has sent another message the stop is refused again" 2
fi

if [ "$fail" -eq 0 ]; then
    echo "check-still-actionable: ok"
    exit 0
fi
echo "check-still-actionable: $fail check(s) FAILED" >&2
exit 1
