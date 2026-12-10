# shellcheck shell=bash
# lib/num-knob.sh -- one reading of a numeric minutes/seconds knob.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe: no declare -A, no mapfile,
# no ${var^^}, no process substitution.
#   devloop_num_knob <value> <default> <ceiling>
# Prints the number every reader should use for a knob such as swarm.stallSoftMinutes: a non-digit (or empty) value reads
# as <default>; leading zeros go ("08" is 8, not an octal error in a later $(( )); all zeros is 0); a value of more than
# 9 digits is sent to <ceiling> (so no oversized number reaches a [ -gt ] test); a value above <ceiling> is clamped to it.
devloop_num_knob() {
    local v="${1:-}" d="${2:-0}" c="${3:-}"
    case "$v" in ''|*[!0-9]*) v="$d" ;; esac
    v=${v#"${v%%[!0]*}"}; [ -n "$v" ] || v=0
    if [ "${#v}" -gt 9 ]; then
        if [ -n "$c" ]; then v="$c"; else v="$d"; fi
    fi
    if [ -n "$c" ] && [ "$v" -gt "$c" ]; then v="$c"; fi
    printf '%s' "$v"
}
