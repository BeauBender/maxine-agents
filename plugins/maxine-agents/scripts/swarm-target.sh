#!/bin/bash
# scripts/swarm-target.sh -- impact-estimated swarm plans: per-card impact estimates aggregate into ONE swarm target recorded in the value stream (the dashboard shows target vs actual).
# ESTIMATE SCHEMA -- one line at the start of a line in the card body:   impact: <kind>=<number>
#   kind    cycle_hours (claim->done hours) | tokens (model tokens) | metric:<name> ([a-z][a-z0-9_]*)
#   number  a positive decimal (digits, optional .digits of at most 2 places, at most 12 chars): the target prints
#           with 2 places, so a finer estimate (0.004) would read as 0.00 and is rejected instead
# Malformed, zero, negative, repeated or unknown-kind estimates are REJECTED (exit 2), never read as zero; a card with no line is "unestimated" (exit 3). Subcommands:
#   estimate <card-id>                 print "<kind> <number>"; 0 ok, 2 malformed, 3 none
#   plan <swarm-id> <card-id>...       validate every estimate (one kind), sum, print the target, record a swarm_target
#                                      mark on the first card (swarm= kind= target= cards= members=); any bad or missing
#                                      estimate -> exit 2, nothing recorded; the latest event per swarm wins
#   actual <swarm-id> <card-id> <num>  record a swarm_actual mark (<card-id> matches [A-Z]+[0-9]+; <num> positive, 2
#                                      places max): the measured value of a metric:<name> swarm (docs/vsm-schema.md)
set -u

_tg_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_tg_dir/vsm.sh"

die() { echo "swarm-target: $*" >&2; exit 2; }

_tg_valid_swarm() {
    case "$1" in
        ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 40 ]
}

_tg_valid_num() {
    case "$1" in
        ''|*[!0-9.]*|.*|*.|*.*.*|*.[0-9][0-9][0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 12 ] || return 1
    # strictly positive: at least one non-zero digit
    case "$1" in
        *[1-9]*) return 0 ;;
    esac
    return 1
}

_tg_valid_kind() {
    case "$1" in
        cycle_hours|tokens) return 0 ;;
        metric:?*)
            case "${1#metric:}" in
                [!a-z]*|*[!a-z0-9_]*) return 1 ;;
            esac
            return 0 ;;
    esac
    return 1
}

# _tg_clean <text> -- card-sourced text with control characters removed, safe to echo.
_tg_clean() { printf '%s' "$1" | tr -d '[:cntrl:]'; }

# _tg_estimate <card-id> -- prints "<kind> <number>"; rc 0/2/3 (header).
_tg_estimate() {
    local id="$1" body lines n spec kind num
    body=$("$_tg_dir/swarm-touchset.sh" body "$id" 2>/dev/null) || {
        echo "swarm-target: $id: card body unreadable" >&2; return 3; }
    lines=$(printf '%s\n' "$body" | grep '^impact:') || lines=""
    [ -n "$lines" ] || return 3
    n=$(printf '%s\n' "$lines" | wc -l | tr -d ' ')
    if [ "$n" -ne 1 ]; then
        echo "swarm-target: $(_tg_clean "$id"): $n impact lines (want exactly one)" >&2; return 2
    fi
    spec=$(printf '%s' "$lines" | sed -e 's/^impact:[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$spec" in
        *=*) ;;
        *) echo "swarm-target: $id: malformed impact '$(_tg_clean "$spec")' (want <kind>=<number>)" >&2; return 2 ;;
    esac
    kind="${spec%=*}"; num="${spec##*=}"
    _tg_valid_kind "$kind" || { echo "swarm-target: $(_tg_clean "$id"): unknown impact kind '$(_tg_clean "$kind")'" >&2; return 2; }
    _tg_valid_num "$num" || { echo "swarm-target: $id: impact number '$(_tg_clean "$num")' is not a positive decimal" >&2; return 2; }
    printf '%s %s\n' "$kind" "$num"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
estimate)
    [ $# -eq 1 ] || die "usage: swarm-target.sh estimate <card-id>"
    _tg_estimate "$1"; exit $?
    ;;
plan)
    [ $# -ge 2 ] || die "usage: swarm-target.sh plan <swarm-id> <card-id>..."
    sid="$1"; shift
    _tg_valid_swarm "$sid" || die "bad swarm id '$sid' (letters, digits, . _ -; max 40)"
    bad=0; kind=""; nums=""; members=""; anchor=""; count=0
    for id in "$@"; do
        case ",$members," in
            *",$id,"*) echo "swarm-target: duplicate card $id" >&2; bad=1; continue ;;
        esac
        est=$(_tg_estimate "$id") || {
            rc=$?
            [ "$rc" -eq 3 ] && echo "swarm-target: $id: no impact estimate" >&2
            bad=1; continue; }
        k="${est%% *}"; v="${est##* }"
        if [ -z "$kind" ]; then kind="$k"
        elif [ "$k" != "$kind" ]; then
            echo "swarm-target: $id: kind $k differs from swarm kind $kind" >&2; bad=1; continue
        fi
        [ -n "$anchor" ] || anchor="$id"
        nums="$nums $v"; count=$((count + 1))
        if [ -n "$members" ]; then members="$members,$id"; else members="$id"; fi
    done
    [ "$bad" -eq 0 ] || die "plan rejected: fix the estimates above (nothing recorded)"
    total=$(printf '%s\n' $nums | awk '{ s += $1 } END { printf "%.2f", s }')
    # Nothing to record when vsm is off or the log is not covered by .gitignore: print the
    # target and stop BEFORE any directory or lock is created.
    if ! _vsm_enabled || ! _vsm_writable; then
        printf 'swarm %s: target %s %s across %s cards (%s)\n' "$sid" "$total" "$kind" "$count" "$members"
        exit 0
    fi
    # The lock lives beside the vsm log, so the log must be an absolute path with a real
    # directory: a relative VSM_LOG would put the lock in the checkout top, one in / at the
    # filesystem root.
    logp=$(_vsm_log_path)
    case "$logp" in
        /*) ;;
        *) die "VSM_LOG must be an absolute path (got '$(_tg_clean "$logp")'); nothing recorded" ;;
    esac
    case "/$logp/" in
        */./*|*/../*) die "VSM_LOG must not contain . or .. segments (nothing recorded)" ;;
    esac
    logdir=$(dirname "$logp")
    # resolve physically (no directory is created for this): a symlink to / is still /
    if [ -d "$logdir" ]; then
        physdir=$(cd "$logdir" 2>/dev/null && pwd -P) || physdir="$logdir"
    else
        physdir="$logdir"
    fi
    if [ "$logdir" = "/" ] || [ "$physdir" = "/" ]; then
        die "VSM_LOG must not sit directly in / (nothing recorded)"
    fi
    # seq orders re-plans of one swarm even within one second (the dashboard takes the max (ts, seq)).
    # Read-and-record runs under a mkdir lock beside the vsm log so parallel plans get distinct seqs.
    # The lock is shared by every swarm's plan, and holds a token (this PID): a holder whose lock
    # was broken as stale releases only a lock that still carries its own token. The lock must be
    # a real directory: a symlink (or a file) at that path is refused, never followed.
    lock="$logdir/.swarm-target.lock"
    _tg_release() {
        if [ -d "$lock" ] && [ ! -L "$lock" ] && [ "$(cat "$lock/owner" 2>/dev/null)" = "$$" ]; then
            rm -f "${lock:?}/owner" 2>/dev/null
            rmdir "$lock" 2>/dev/null
        fi
        return 0
    }
    # A holder killed by INT/TERM still releases (the exit runs the EXIT trap); SIGKILL cannot be
    # trapped, so a lock left by a kill -9 falls to the one-minute stale break below. Set before
    # the lock loop: the release only acts on a lock carrying this PID.
    trap '_tg_release' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -p "$logdir" 2>/dev/null
    tries=0
    until mkdir "$lock" 2>/dev/null; do
        if [ -L "$lock" ] || { [ -e "$lock" ] && [ ! -d "$lock" ]; }; then
            die "$lock is not a real directory (nothing recorded)"
        fi
        # Break a stale lock (older than a minute) in place. Known limit: two plans that both see
        # the same stale lock can each break it, and a third may take a fresh one in between; the
        # worst case is a duplicate seq after a lock has already gone stale (kill -9 or a hung holder).
        if [ -d "$lock" ] && [ ! -L "$lock" ] && [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
            rm -f "${lock:?}/owner" 2>/dev/null
            rmdir "$lock" 2>/dev/null
        fi
        tries=$((tries + 1))
        [ "$tries" -le 100 ] || die "cannot take $lock (nothing recorded)"
        sleep 0.1
    done
    printf '%s\n' "$$" > "$lock/owner" 2>/dev/null
    raw=$("$_tg_dir/vsm-report.sh" --no-fetch --swarms) || die "cannot read prior plans for seq (nothing recorded)"
    seq=$(printf '%s\n' "$raw" | awk -F'\t' -v s="$sid" \
        '$1 == "swarm_target" && $3 == s && $8 ~ /^[0-9]+$/ && $8 + 0 > m { m = $8 + 0 } END { print m + 1 }')
    vsm_mark "$anchor" swarm_target swarm="$sid" kind="$kind" target="$total" cards="$count" members="$members" seq="$seq"
    _tg_release
    printf 'swarm %s: target %s %s across %s cards (%s)\n' "$sid" "$total" "$kind" "$count" "$members"
    exit 0
    ;;
actual)
    [ $# -eq 3 ] || die "usage: swarm-target.sh actual <swarm-id> <card-id> <number>"
    _tg_valid_swarm "$1" || die "bad swarm id '$1'"
    case "$2" in
        [A-Z]*[0-9]) case "$2" in *[!A-Z0-9]*|*[0-9][A-Z]*) die "bad card id" ;; esac ;;
        *) die "bad card id" ;;
    esac
    _tg_valid_num "$3" || die "actual is not a positive decimal with at most 2 places"
    vsm_mark "$2" swarm_actual swarm="$1" value="$3"
    printf 'swarm %s: actual %s recorded\n' "$1" "$3"
    exit 0
    ;;
*)
    die "usage: swarm-target.sh {estimate <card-id>|plan <swarm-id> <card-id>...|actual <swarm-id> <card-id> <number>}"
    ;;
esac
