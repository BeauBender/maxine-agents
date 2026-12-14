#!/bin/bash
# scripts/agent-cap.sh -- the cap on concurrent subagents of every kind, and how many are live now.
#   set <n> [--until <YYYY-MM-DDTHH:MM:SSZ>]   a per-machine override (n >= 1, --until in UTC)
#   show    one line: agent-cap: cap=<effective> config=<n> override=<n|-> until=<time|-> live=<n>
#   clear   remove the override
# The effective cap is the lower of swarm.maxAgents and the override, never below 1 (so the guard cannot block
# with nothing to wait for); past --until, or with an until that is not a UTC timestamp, the override reads as unset.
# The override lives in <main checkout>/.claude/.agent-cap.tsv (one "<n><TAB><until>" row), which the tier-c
# pattern .claude/.*.tsv gitignores. live counts the spawn ledger's running records whose newest heartbeat
# (spawn, resume or beat) is under swarm.agentStaleMinutes old; a missing or unreadable ledger counts 0.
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

# _ac_override -> "<n> <until|->" when an unexpired override is set, else nothing.
_ac_override() {
    local f n until now
    f=$(_ac_state_file) || return 0
    [ -r "$f" ] || return 0
    IFS="$(printf '\t')" read -r n until < "$f" 2>/dev/null || [ -n "${n:-}" ] || return 0
    case "$n" in ''|*[!0-9]*|0*) return 0 ;; esac
    [ "${#n}" -le 6 ] || return 0
    if [ -n "${until:-}" ]; then
        case "$until" in
            [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
            (*) return 0 ;;
        esac
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        if [[ ! "$now" < "$until" ]]; then return 0; fi
    else
        until=-
    fi
    printf '%s %s' "$n" "$until"
}

# devloop-config-key: swarm.maxAgents swarm.agentStaleMinutes
_ac_cfg() { _ac_num "$(devloop_config "$1" "$2")" "$2"; }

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
    mkdir -p "$(dirname "$f")" 2>/dev/null || die "could not create $(dirname "$f")"
    printf '%s\t%s\n' "$n" "$until" > "$f" 2>/dev/null || die "could not write $f"
    "$0" show
    ;;
clear)
    f=$(_ac_state_file) || die "could not resolve the repo root"
    rm -f "$f"
    "$0" show
    ;;
show)
    config=$(_ac_cfg swarm.maxAgents 3)
    [ "$config" -ge 1 ] || config=1
    ov=$(_ac_override)
    o_n=-; o_until=-; cap="$config"
    if [ -n "$ov" ]; then
        o_n="${ov%% *}"; o_until="${ov#* }"
        [ "$o_n" -lt "$cap" ] && cap="$o_n"
    fi
    printf 'agent-cap: cap=%s config=%s override=%s until=%s live=%s\n' "$cap" "$config" "$o_n" "$o_until" "$(_ac_live)"
    ;;
*)
    die "unknown command '$cmd' (want set|show|clear)"
    ;;
esac
