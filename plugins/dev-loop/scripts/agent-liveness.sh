#!/bin/bash
# scripts/agent-liveness.sh -- deterministic implementer-liveness probe: every wait is bounded and
# probed on honest signals only: lane-branch tip age, transcript byte growth since the last probe
# (stat-only, never read; its mtime is ignored because it lies), and a written lane worktree.
# Usage: agent-liveness.sh probe <card> | scan | note-nudge <card>
#   probe: one machine-parseable line + rc: fresh 0 | quiet 10 (past swarm.stallSoftMinutes: one
#   nudge, then note-nudge) | stalled 11 (past swarm.stallHardMinutes: stand down, push WIP, respawn)
#   | dead 12 (worktree and branch gone: recover). scan: one line per active lane, rc 0.
#   note-nudge stamps nudged_ts (one nudge per quiet spell). Progress refreshes updated_ts.
# bash-3.2-safe; stat-only on transcripts; read-only on git.
# Selftest: tests/check-agent-liveness.sh
set -u

_al_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_al_dir/kanban-lib.sh"
# shellcheck source=/dev/null
[ -f "$_al_dir/../lib/num-knob.sh" ] && . "$_al_dir/../lib/num-knob.sh"

die() { echo "agent-liveness: $*" >&2; exit 2; }

root=$(_kanban_repo_root) || die "not in a git repo"

soft=$(devloop_config swarm.stallSoftMinutes "15")
hard=$(devloop_config swarm.stallHardMinutes "45")
# The same reading as agent-watchdog.sh -- leading zeros stripped, a 10+ digit value
# sent to the ceiling, anything above 1440 clamped to it.
if command -v devloop_num_knob >/dev/null 2>&1; then
    soft=$(devloop_num_knob "$soft" 15 1440)
    hard=$(devloop_num_knob "$hard" 45 1440)
else
    case "$soft" in ''|*[!0-9]*) soft=15 ;; esac
    case "$hard" in ''|*[!0-9]*) hard=45 ;; esac
fi

_al_size() {
    # stat-only byte size; GNU then BSD stat; 0 when absent.
    [ -n "${1:-}" ] && [ -f "$1" ] || { printf '0'; return; }
    stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null || printf '0'
}

_al_field() {
    local line="$1" key="$2" v
    v=$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"'"$key"'":"\([^"]*\)".*/\1/p')
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    printf '%s' "$line" | LC_ALL=C sed -n 's/.*"'"$key"'":\([0-9][0-9]*\).*/\1/p'
}

_al_mtime() {
    local m
    m=$(stat -c %Y "$1" 2>/dev/null)
    case "$m" in ''|*[!0-9]*) m=$(stat -f %m "$1" 2>/dev/null) ;; esac
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$m"
}

# _al_worktree_written <wt> <now>: rc 0 when a path git status reports in the
# worktree was modified within the soft threshold. Read-only.
_al_worktree_written() {
    local wt="$1" now="$2" l path m lines
    lines=$(git -C "$wt" status --porcelain -uall 2>/dev/null) || return 1
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        path="${l#???}"
        case "$path" in *' -> '*) path="${path##* -> }" ;; esac
        path="${path#\"}"; path="${path%\"}"
        m=$(_al_mtime "$wt/$path") || continue
        [ $(( (now - m) / 60 )) -lt "$soft" ] && return 0
    done <<EOF
$lines
EOF
    return 1
}

# _al_probe_one <card> -- prints one machine-parseable probe line; rc 0 fresh, 10 quiet (nudge once,
# then `note-nudge`), 11 stalled (stand down: push WIP, run detect-dead-wait and detect-budget-blown on the
# transcript, respawn from WIP), 12 dead (worktree and branch gone). Signals only; never reads the transcript.
_al_probe_one() {
    local card="$1" line branch wt transcript last_bytes updated_ts nudged
    line=$("$_al_dir/swarm-lane.sh" get "$card" 2>/dev/null) || { echo "dead $card quiet=n/a tip_age=n/a bytes=n/a nudged=no branch=<no-lane>"; return 12; }
    branch=$(_al_field "$line" branch)
    wt=$(_al_field "$line" worktree)
    transcript=$(_al_field "$line" transcript)
    last_bytes=$(_al_field "$line" last_bytes)
    case "$last_bytes" in ''|*[!0-9]*) last_bytes=0 ;; esac
    updated_ts=$(_al_field "$line" updated_ts)
    nudged=$(_al_field "$line" nudged_ts)

    local now_epoch tip_epoch tip_age_min="n/a" cur_bytes delta progress=0
    now_epoch=$(date -u +%s)

    # Signal 1: branch tip age.
    if [ -n "$branch" ] && git -C "$root" rev-parse --verify -q "$branch" >/dev/null 2>&1; then
        tip_epoch=$(git -C "$root" log -1 --format=%ct "$branch" 2>/dev/null || echo 0)
        if [ "$tip_epoch" -gt 0 ]; then
            tip_age_min=$(( (now_epoch - tip_epoch) / 60 ))
            [ "$tip_age_min" -lt "$soft" ] && progress=1
        fi
    fi

    # Signal 2: transcript byte growth since the last probe (mtime is a
    # documented liar -- never consulted).
    cur_bytes=$(_al_size "$transcript")
    delta=$((cur_bytes - last_bytes))
    [ "$delta" -gt 0 ] && progress=1

    # Dead: no worktree AND no branch anywhere to recover from.
    local wt_alive=0 branch_alive=0
    [ -n "$wt" ] && [ -d "$wt" ] && wt_alive=1

    # Signal 3: a changed path in the worktree newer than the soft threshold.
    if [ "$wt_alive" -eq 1 ] && [ "$progress" -eq 0 ] && _al_worktree_written "$wt" "$now_epoch"; then
        progress=1
    fi
    if [ -n "$branch" ]; then
        git -C "$root" rev-parse --verify -q "$branch" >/dev/null 2>&1 && branch_alive=1
        [ "$branch_alive" -eq 0 ] && git -C "$root" ls-remote --heads origin "$branch" 2>/dev/null | grep -q . && branch_alive=1
    fi
    if [ "$wt_alive" -eq 0 ] && [ "$branch_alive" -eq 0 ] && [ "$progress" -eq 0 ]; then
        echo "dead $card quiet=n/a tip_age=$tip_age_min bytes=+$delta nudged=no branch=${branch:-<none>}"
        return 12
    fi

    if [ "$progress" -eq 1 ]; then
        # Refresh the journal: quiet time restarts, byte baseline advances.
        "$_al_dir/swarm-lane.sh" set "$card" "last_bytes=$cur_bytes" >/dev/null 2>&1 || true
        echo "fresh $card quiet=0m tip_age=${tip_age_min}m bytes=+$delta nudged=${nudged:+yes}${nudged:-no} branch=${branch:-<none>}"
        return 0
    fi

    local up_epoch quiet_min=0
    up_epoch=$(date -u -d "$updated_ts" +%s 2>/dev/null \
        || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$updated_ts" +%s 2>/dev/null || echo "$now_epoch")
    quiet_min=$(( (now_epoch - up_epoch) / 60 ))

    if [ "$quiet_min" -lt "$soft" ]; then
        echo "fresh $card quiet=${quiet_min}m tip_age=${tip_age_min}m bytes=+0 nudged=${nudged:+yes}${nudged:-no} branch=${branch:-<none>}"
        return 0
    fi
    if [ "$quiet_min" -lt "$hard" ]; then
        echo "quiet $card quiet=${quiet_min}m tip_age=${tip_age_min}m bytes=+0 nudged=${nudged:+yes}${nudged:-no} branch=${branch:-<none>}"
        return 10
    fi
    echo "stalled $card quiet=${quiet_min}m tip_age=${tip_age_min}m bytes=+0 nudged=${nudged:+yes}${nudged:-no} branch=${branch:-<none>}"
    return 11
}

cmd="${1:-}"
case "$cmd" in
probe)
    card="${2:-}"; [ -n "$card" ] || die "probe requires a card id"
    _al_probe_one "$card"
    exit $?
    ;;
scan)
    lanes=$("$_al_dir/swarm-lane.sh" active 2>/dev/null)
    [ -n "$lanes" ] || { echo "# no active lanes"; exit 0; }
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        card=$(_al_field "$line" card)
        [ -n "$card" ] || continue
        _al_probe_one "$card" || true
    done <<EOF
$lanes
EOF
    exit 0
    ;;
note-nudge)
    card="${2:-}"; [ -n "$card" ] || die "note-nudge requires a card id"
    "$_al_dir/swarm-lane.sh" set "$card" "nudged_ts=$(date -u +%FT%TZ)" >/dev/null || die "no such lane: $card"
    echo "nudge recorded for $card"
    ;;
*)
    die "usage: agent-liveness.sh {probe <card>|scan|note-nudge <card>}"
    ;;
esac
