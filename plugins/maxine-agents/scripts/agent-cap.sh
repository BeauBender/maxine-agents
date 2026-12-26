#!/bin/bash
# scripts/agent-cap.sh -- the cap on concurrent subagents of every kind, and how many are live now.
#   set <n> [--until <YYYY-MM-DDTHH:MM:SSZ>]   a per-machine override (n >= 1, --until in UTC); exit 0 only when n is then in force
#   show    one line: agent-cap: cap=<effective> config=<n> override=<n|-> until=<time|-> live=<n>
#   clear   remove the override
# Anyone may lower the cap below swarm.maxAgents; a number above it needs the owner's last message to ask for it (lib/owner-rows.sh)
# and is then the cap. The cap is never below 1 (the guard would wait for nothing). Past --until, or with a malformed one, no override.
# The override is one row in <main checkout>/.claude/.agent-cap.tsv, gitignored by the tier-c pattern .claude/.*.tsv:
# "<n><TAB><until>", or "<n><TAB><until or -><TAB>owner" for a raise; without that mark a higher number raises nothing.
# live: the ledger's running records with a heartbeat (spawn, resume, beat) under swarm.agentStaleMinutes old; no ledger is 0.
# Consumers: hooks/guard-agent-cap.sh, swarm-scheduler.sh next, devloop-doctor.sh. bash-3.2-safe, no eval.
# Selftest: tests/check-agent-cap.sh
set -u

_ac_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ac_dir/../lib/config.sh"

die() { echo "agent-cap: $*" >&2; exit 2; }

# _ac_num <value> <fallback> -- a whole number of at most 6 digits, else the fallback.
_ac_num() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    v=${v#"${v%%[!0]*}"}; [ -n "$v" ] || v=0
    [ "${#v}" -le 6 ] || v="$2"
    printf '%s' "$v"
}

_ac_state_file() {
    local root
    root=$(_devloop_repo_root 2>/dev/null) || return 1
    [ -n "$root" ] || return 1
    printf '%s/.claude/.agent-cap.tsv' "$root"
}

# _ac_override -> "<n> <until|-> <owner|->" when an unexpired override is set, else nothing.
_ac_override() {
    local f n until by now
    f=$(_ac_state_file) || return 0
    [ -r "$f" ] || return 0
    IFS="$(printf '\t')" read -r n until by < "$f" 2>/dev/null || [ -n "${n:-}" ] || return 0
    case "$n" in ''|*[!0-9]*|0*) return 0 ;; esac
    [ "${#n}" -le 6 ] || return 0
    [ "${by:-}" = owner ] || by=-
    if [ "$by" = owner ] && [ "$until" = - ]; then
        :
    elif [ -n "${until:-}" ]; then
        case "$until" in
            [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
            (*) return 0 ;;
        esac
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        if [[ ! "$now" < "$until" ]]; then return 0; fi
    else
        until=-
    fi
    printf '%s %s %s' "$n" "$until" "$by"
}

# devloop-config-key: swarm.maxAgents swarm.agentStaleMinutes
_ac_cfg() { _ac_num "$(devloop_config "$1" "$2")" "$2"; }

_ac_config_cap() {
    local c
    c=$(_ac_cfg swarm.maxAgents 3)
    [ "$c" -ge 1 ] || c=1
    printf '%s' "$c"
}

_ac_in_force() { "$0" show | sed -n 's/^agent-cap: cap=\([0-9][0-9]*\) .*/\1/p'; }

# _ac_owner_asked <n> -- rc 0 when the owner's last message asks for n agents, else rc 1 with _ac_why set to why that
# could not be checked (empty when it was read and does not ask). The libraries load here, off the guard's path.
_ac_owner_asked() {
    local rc=0
    # shellcheck source=/dev/null
    . "$_ac_dir/../lib/session-id.sh"
    # shellcheck source=/dev/null
    . "$_ac_dir/../lib/owner-rows.sh"
    _ac_why="" _devloop_owner_tx="" _devloop_owner_tx_why=""
    devloop_owner_transcript || { _ac_why="$_devloop_owner_tx_why"; return 1; }
    devloop_owner_asked_cap "$_devloop_owner_tx" "$1" || rc=$?
    [ "$rc" -le 1 ] || _ac_why="the transcript $_devloop_owner_tx could not be read row by row"
    [ "$rc" -eq 0 ]
}

# Reads only the records whose state is running (a grep over the ledger directory): the ledger keeps every
# finished record for days, and loading each one costs seconds on the hook's path.
_ac_live() {
    local stale now gc f line hb v k n=0
    stale=$(_ac_cfg swarm.agentStaleMinutes 30)
    [ "$stale" -ge 1 ] || stale=1
    now=$(date +%s)
    gc=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { printf '0'; return 0; }
    [ -d "$gc/maxine-agents/agents" ] || { printf '0'; return 0; }
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        line=$(head -1 "$f" 2>/dev/null)
        case "$line" in
            '{'*'"agent":"'*'"state":"running"'*'}') ;;
            (*) continue ;;
        esac
        hb=0
        for k in spawn_ts resume_ts beat_ts; do
            v=$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"'"$k"'":\([1-9][0-9]\{0,17\}\)[,}].*/\1/p')
            [ -n "$v" ] && [ "$v" -le "$now" ] && [ "$v" -gt "$hb" ] && hb="$v"
        done
        [ "$hb" -gt 0 ] && [ $((now - hb)) -lt $((stale * 60)) ] && n=$((n + 1))
    done <<EOF
$(grep -l '"state":"running"' "$gc/maxine-agents/agents"/*.json 2>/dev/null)
EOF
    printf '%s' "$n"
}

cmd="${1:-show}"
shift 2>/dev/null || true

case "$cmd" in
set)
    n="${1:-}"
    case "$n" in ''|*[!0-9]*|0*) die "set needs a whole number of 1 or more (got '${n}')" ;; esac
    [ "${#n}" -le 6 ] || die "set: '$n' is too large"
    shift
    until=""
    if [ "${1:-}" = "--until" ]; then
        until="${2:-}"
        case "$until" in
            [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
            *) die "--until needs a UTC time as YYYY-MM-DDTHH:MM:SSZ (got '${until}')" ;;
        esac
        shift 2
    fi
    [ $# -eq 0 ] || die "unknown arg '$1'"
    f=$(_ac_state_file) || die "could not resolve the repo root"
    row=$(printf '%s\t%s' "$n" "$until")
    config=$(_ac_config_cap)
    if [ "$n" -gt "$config" ]; then
        if ! _ac_owner_asked "$n"; then
            [ -z "$_ac_why" ] || _ac_why=" That message cannot be checked here: $_ac_why."
            echo "agent-cap: refused, nothing was written: the cap in force stays $(_ac_in_force) (swarm.maxAgents is $config), and only the owner raises it above that, by asking for it with the number in a message, for example \"set the agent cap to $n\"; then run this command again.$_ac_why" >&2
            exit 1
        fi
        row=$(printf '%s\t%s\towner' "$n" "${until:--}")
    fi
    mkdir -p "$(dirname "$f")" 2>/dev/null || die "could not create $(dirname "$f")"
    printf '%s\n' "$row" > "$f" 2>/dev/null || die "could not write $f"
    line=$("$0" show)
    case "$line" in
        "agent-cap: cap=$n "*) printf '%s\n' "$line" ;;
        *)
            why="the override in $f does not read back"
            [ -z "$until" ] || [[ "$(date -u +%Y-%m-%dT%H:%M:%SZ)" < "$until" ]] || why="the end time $until has passed"
            echo "agent-cap: set $n is not in force: $why (${line#agent-cap: })" >&2
            exit 1 ;;
    esac
    ;;
clear)
    f=$(_ac_state_file) || die "could not resolve the repo root"
    rm -f "$f"
    "$0" show
    ;;
show)
    config=$(_ac_config_cap)
    ov=$(_ac_override)
    o_n=-; o_until=-; cap="$config"
    if [ -n "$ov" ]; then
        o_n="${ov%% *}"; o_until="${ov#* }"; by="${o_until#* }"; o_until="${o_until% *}"
        if [ "$by" = owner ] || [ "$o_n" -lt "$cap" ]; then cap="$o_n"; fi
    fi
    printf 'agent-cap: cap=%s config=%s override=%s until=%s live=%s\n' "$cap" "$config" "$o_n" "$o_until" "$(_ac_live)"
    ;;
*)
    die "unknown command '$cmd' (want set|show|clear)"
    ;;
esac
