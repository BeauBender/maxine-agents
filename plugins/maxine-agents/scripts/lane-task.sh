#!/bin/bash
# scripts/lane-task.sh -- the lane -> Task mirror: prints the payload the orchestrator passes to Claude Code's
# TaskCreate / TaskUpdate tools (status pending | in_progress | completed), because a swarm lane's state lives in
# the lane journal (swarm-lane.sh) where that view cannot see it. It calls no Task tool and writes nothing.
#   status <lane-state>   one word: spawned -> pending; implementing reviewing rework queued merging ci-wait
#                         human-gate failed -> in_progress; merged pushed escalated -> completed. rc 2 for a word
#                         outside swarm-lane.sh's vocabulary (a caller bug, not a row to invent).
#   payload <card>        key=value lines from `swarm-lane.sh get <card>`: status, subject=<card> lane: <state>,
#                         activeForm, description=lane <card>: state=..; branch=..; model=..; tier=..; pr=#<n>;
#                         rounds=..; progress=.. (a missing field is left out; a newline in progress becomes a
#                         space). rc 1 no lane; rc 2 invalid card id or a state outside the vocabulary (nothing printed).
#   engine                `prose` or `workflow` (swarm.engine, default prose); any other value prints `prose` with a
#                         stderr note, so a typo never turns the workflow engine on. bash-3.2-safe; no jq.
set -u

_lt_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_lt_dir/kanban-lib.sh"

die() { echo "lane-task: $*" >&2; exit 2; }

# _lt_status <state> -- prints the Task status; rc 1 for an unknown state.
_lt_status() {
    case "$1" in
        spawned) echo pending ;;
        implementing|reviewing|rework|queued|merging|ci-wait|human-gate|failed) echo in_progress ;;
        merged|pushed|escalated) echo completed ;;
        *) return 1 ;;
    esac
}

# _lt_active_form <state> <card> -- the present-progressive line the task list
# shows while the row is the current one.
_lt_active_form() {
    case "$1" in
        spawned) echo "Spawning $2" ;;
        implementing) echo "Implementing $2" ;;
        reviewing) echo "Reviewing $2" ;;
        rework) echo "Reworking $2" ;;
        queued) echo "Queueing $2 for merge" ;;
        merging) echo "Merging $2" ;;
        ci-wait) echo "Waiting on CI for $2" ;;
        human-gate) echo "Holding $2 for a human merge" ;;
        failed) echo "Checking the real PR state of $2" ;;
        merged) echo "Merged $2" ;;
        pushed) echo "Pushed $2 for review" ;;
        escalated) echo "Escalated $2" ;;
    esac
}

# _lt_field <line> <key> -- a string field or a bare-number field of a
# swarm-lane.sh record line; empty when absent. The string is decoded in one
# left-to-right pass (so an escaped backslash before an n stays a backslash
# and an n): \" -> ", \\ -> \, and \n \r \t -> one space each, because the
# payload is key=value LINES; a \u00XX escape (a control byte) and
# any other escape print as a space too.
_lt_field() {
    local v
    v=$(printf '%s' "$1" | LC_ALL=C sed -En 's/.*"'"$2"'":"(([^"\\]|\\.)*)".*/\1/p')
    if [ -n "$v" ]; then
        printf '%s' "$v" | LC_ALL=C awk '
        {
            out = ""; n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c != "\\" || i == n) { out = out c; continue }
                i++; e = substr($0, i, 1)
                if (e == "\"" || e == "\\" || e == "/") out = out e
                else if (e == "u") { out = out " "; i += 4 }
                else out = out " "
            }
            printf "%s", out
        }'
        return 0
    fi
    printf '%s' "$1" | LC_ALL=C sed -En 's/.*"'"$2"'":([0-9]+).*/\1/p'
}

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: lane-task.sh status <lane-state> | payload <card> | engine"
shift

case "$cmd" in
status)
    st="${1:-}"
    [ -n "$st" ] || die "status requires a lane state"
    _lt_status "$st" || die "unknown lane state '$st' (see swarm-lane.sh's state vocabulary)"
    ;;
payload)
    card="${1:-}"
    [ -n "$card" ] || die "payload requires a card id"
    line=$("$_lt_dir/swarm-lane.sh" get "$card"); rc=$?
    [ "$rc" -eq 0 ] || exit "$rc"
    st=$(_lt_field "$line" state)
    [ -n "$st" ] || st=spawned
    task_status=$(_lt_status "$st") || die "lane $card holds the unknown state '$st'"
    desc="lane $card: state=$st"
    for k in branch model tier pr rounds progress; do
        v=$(_lt_field "$line" "$k")
        [ -n "$v" ] || continue
        v=$(printf '%s' "$v" | tr '\n\r' '  ')
        case "$k" in
            pr) desc="$desc; pr=#$v" ;;
            *) desc="$desc; $k=$v" ;;
        esac
    done
    printf 'status=%s\n' "$task_status"
    printf 'subject=%s lane: %s\n' "$card" "$st"
    printf 'activeForm=%s\n' "$(_lt_active_form "$st" "$card")"
    printf 'description=%s\n' "$desc"
    ;;
engine)
    eng=$(devloop_config swarm.engine "prose")
    case "$eng" in
        prose|workflow) echo "$eng" ;;
        *) echo "lane-task: swarm.engine '$eng' is not prose|workflow; using prose" >&2; echo prose ;;
    esac
    ;;
*)
    die "unknown subcommand '$cmd' (status | payload | engine)"
    ;;
esac
