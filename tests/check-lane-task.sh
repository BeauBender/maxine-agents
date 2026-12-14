#!/bin/bash
# tests/check-lane-task.sh -- selftest for plugins/maxine-agents/scripts/lane-task.sh
# (LOOP110, #176): the lane -> Task mirror payload.
#
#   - status: every word of swarm-lane.sh's state vocabulary maps to one of the
#     Task statuses pending | in_progress | completed, exactly as the header table
#     says; the table covers the whole vocabulary (drift guard against the
#     journal's header); an unknown word is rc 2 with a stderr line.
#   - payload: reads a lane set through swarm-lane.sh and prints status, subject,
#     activeForm and description lines; a missing field is left out; a numeric pr
#     prints as #n; a newline inside progress stays on one line; an escaped quote
#     round-trips; an absent lane is rc 1; an invalid card id is rc 2.
#   - engine: default prose; a configured `workflow` is honoured; anything else
#     falls back to prose with a stderr note.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
lane="$plugin_root/scripts/swarm-lane.sh"
lt="$plugin_root/scripts/lane-task.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-lane-task-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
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
check_eq() { # check_eq <desc> <expected> <got>
    if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (expected [$2], got [$3])" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}
check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (must NOT contain [$2])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

# =============================================================================
# Fixture: a repo for the lane journal (inside its .git).
# =============================================================================
work="$tmp/work"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Lane Task Test"
git -C "$work" config commit.gpgsign false
: > "$work/README.md"
git -C "$work" add README.md && git -C "$work" commit -q -m init

# =============================================================================
# 1. status: the whole vocabulary, in both directions.
# =============================================================================
expect_status() { # expect_status <state> <task-status>
    got=$(cd "$work" && "$lt" status "$1" 2>/dev/null); rc=$?
    [ "$rc" -eq 0 ] && [ "$got" = "$2" ] && report "status $1 -> $2" 0 \
        || report "status $1 -> $2 (rc=$rc, got [$got])" 1
}
expect_status spawned pending
for s in implementing reviewing rework queued merging ci-wait human-gate failed; do
    expect_status "$s" in_progress
done
for s in merged pushed escalated; do
    expect_status "$s" completed
done

# The vocabulary lane-task.sh maps is exactly swarm-lane.sh's header vocabulary:
# every word the journal documents maps, and every word mapped is documented.
# A state word is what follows `vocabulary:` or a `|` separator in that block; the
# parenthesised explanations (which wrap onto continuation lines) are not states.
vocab=$(sed -n '/^# state vocabulary:/,/^# "active"/p' "$lane" | grep -oE '(vocabulary:|\|)[[:space:]]+[a-z-]+' \
    | sed -E 's/^(vocabulary:|\|)[[:space:]]+//' | LC_ALL=C sort -u)
mapped="spawned implementing reviewing rework queued merging ci-wait human-gate failed merged pushed escalated"
vocab_n=$(printf '%s\n' "$vocab" | grep -c .)
[ "$vocab_n" -ge 10 ] && report "swarm-lane.sh header vocabulary mined ($vocab_n word(s), floor 10)" 0 \
    || report "swarm-lane.sh header vocabulary mined only $vocab_n word(s) -- miner broken?" 1
missing=""
for w in $vocab; do
    (cd "$work" && "$lt" status "$w") >/dev/null 2>&1 || missing="$missing $w"
done
[ -z "$missing" ] && report "every state in swarm-lane.sh's vocabulary maps to a Task status" 0 \
    || report "lane states without a Task status:$missing" 1
extra=""
for w in $mapped; do
    printf '%s\n' "$vocab" | grep -qxF "$w" || extra="$extra $w"
done
[ -z "$extra" ] && report "every mapped state is in swarm-lane.sh's vocabulary" 0 \
    || report "mapped states swarm-lane.sh does not document:$extra" 1

err=$(cd "$work" && "$lt" status waiting 2>&1 >/dev/null); rc=$?
check_eq "status: an unknown state is rc 2" 2 "$rc"
check_contains "status: the unknown state is named on stderr" "unknown lane state 'waiting'" "$err"
err=$(cd "$work" && "$lt" status 2>&1 >/dev/null); rc=$?
check_eq "status: a missing state is rc 2" 2 "$rc"
err=$(cd "$work" && "$lt" 2>&1 >/dev/null); rc=$?
check_eq "no subcommand is rc 2" 2 "$rc"
err=$(cd "$work" && "$lt" bogus 2>&1 >/dev/null); rc=$?
check_eq "an unknown subcommand is rc 2" 2 "$rc"

# =============================================================================
# 2. payload: from a journal record.
# =============================================================================
(cd "$work" && "$lane" set FIX1 state=implementing branch=worktree-agent-a1 model=sonnet tier=M rounds=1 "progress=tdd red") >/dev/null
out=$(cd "$work" && "$lt" payload FIX1); rc=$?
check_eq "payload: rc 0 for a journaled lane" 0 "$rc"
check_eq "payload: four lines" 4 "$(printf '%s\n' "$out" | grep -c .)"
check_contains "payload: status line" "status=in_progress" "$out"
check_eq "payload: subject names card and state" "subject=FIX1 lane: implementing" "$(printf '%s\n' "$out" | sed -n 's/^\(subject=.*\)$/\1/p')"
check_eq "payload: activeForm for implementing" "activeForm=Implementing FIX1" "$(printf '%s\n' "$out" | sed -n 's/^\(activeForm=.*\)$/\1/p')"
check_eq "payload: description carries the record's fields in order" \
    "description=lane FIX1: state=implementing; branch=worktree-agent-a1; model=sonnet; tier=M; rounds=1; progress=tdd red" \
    "$(printf '%s\n' "$out" | sed -n 's/^\(description=.*\)$/\1/p')"
check_not_contains "payload: an absent pr field is left out" "pr=" "$out"

(cd "$work" && "$lane" set FIX1 state=reviewing pr=42) >/dev/null
out=$(cd "$work" && "$lt" payload FIX1)
check_contains "payload: a state transition changes the status line" "status=in_progress" "$out"
check_contains "payload: subject follows the new state" "subject=FIX1 lane: reviewing" "$out"
check_contains "payload: activeForm follows the new state" "activeForm=Reviewing FIX1" "$out"
check_contains "payload: a numeric pr prints as #n" "; pr=#42;" "$out"

(cd "$work" && "$lane" set FIX1 state=merged) >/dev/null
out=$(cd "$work" && "$lt" payload FIX1)
check_contains "payload: merged -> completed" "status=completed" "$out"
check_contains "payload: activeForm for merged" "activeForm=Merged FIX1" "$out"

(cd "$work" && "$lane" set FIX2 state=spawned) >/dev/null
out=$(cd "$work" && "$lt" payload FIX2)
check_contains "payload: spawned -> pending" "status=pending" "$out"
check_eq "payload: a lean record describes only state" "description=lane FIX2: state=spawned" "$(printf '%s\n' "$out" | sed -n 's/^\(description=.*\)$/\1/p')"

# A sentinel X keeps the embedded newline through $(...) (which strips only trailing ones).
pv=$(printf 'held: tier H\nabove capX'); pv="${pv%X}"
(cd "$work" && "$lane" set FIX3 state=human-gate pr=7 "progress=$pv") >/dev/null
(cd "$work" && "$lane" get FIX3) | grep -q 'tier H\\nabove' && report "fixture: the journal holds progress with a \\n escape" 0 \
    || report "fixture: the journal must hold progress with a \\n escape" 1
out=$(cd "$work" && "$lt" payload FIX3)
check_eq "payload: a newline inside progress stays on one line (4 lines)" 4 "$(printf '%s\n' "$out" | grep -c .)"
check_contains "payload: the newline became a space" "progress=held: tier H above cap" "$out"
check_contains "payload: human-gate -> in_progress" "status=in_progress" "$out"
check_contains "payload: activeForm for human-gate" "activeForm=Holding FIX3 for a human merge" "$out"

(cd "$work" && "$lane" set FIX4 state=escalated 'progress=say "stuck" \ twice') >/dev/null
out=$(cd "$work" && "$lt" payload FIX4)
check_contains "payload: an escaped quote and backslash round-trip" 'progress=say "stuck" \ twice' "$out"
check_contains "payload: escalated -> completed" "status=completed" "$out"

out=$(cd "$work" && "$lt" payload NOPE 2>/dev/null); rc=$?
check_eq "payload: an absent lane is rc 1" 1 "$rc"
check_eq "payload: an absent lane prints nothing" "" "$out"
out=$(cd "$work" && "$lt" payload -x 2>/dev/null); rc=$?
check_eq "payload: an invalid card id is rc 2 (swarm-lane.sh's rule)" 2 "$rc"
err=$(cd "$work" && "$lt" payload 2>&1 >/dev/null); rc=$?
check_eq "payload: a missing card id is rc 2" 2 "$rc"

# =============================================================================
# 3. engine: the swarm.engine knob.
# =============================================================================
got=$(cd "$work" && "$lt" engine 2>/dev/null); rc=$?
check_eq "engine: default is prose" "prose" "$got"
check_eq "engine: rc 0" 0 "$rc"
got=$(cd "$work" && MAXINE_AGENTS_SWARM_ENGINE=workflow "$lt" engine 2>/dev/null)
check_eq "engine: a configured workflow is honoured" "workflow" "$got"
err=$(cd "$work" && MAXINE_AGENTS_SWARM_ENGINE=Workflows "$lt" engine 2>&1 >"$tmp/eng.out")
check_eq "engine: an unrecognised value falls back to prose" "prose" "$(cat "$tmp/eng.out")"
check_contains "engine: the fallback is noted on stderr" "is not prose|workflow" "$err"
mkdir -p "$work/.claude"
printf '{"swarm":{"engine":"workflow"}}\n' > "$work/.claude/maxine-agents.json"
got=$(cd "$work" && "$lt" engine 2>/dev/null)
check_eq "engine: reads swarm.engine from .claude/maxine-agents.json" "workflow" "$got"

# The tree stays clean apart from the fixture's own config file.
dirty=$(git -C "$work" status --porcelain | grep -v '^?? .claude/' || true)
[ -z "$dirty" ] && report "lane-task.sh writes nothing into the tree" 0 || report "lane-task.sh dirtied the tree: $dirty" 1

if [ "$fail" -eq 0 ]; then
    echo "check-lane-task: ok"
    exit 0
fi
echo "check-lane-task: $fail failure(s)" >&2
exit 1
