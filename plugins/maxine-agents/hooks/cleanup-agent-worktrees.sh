#!/bin/bash
# SubagentStop hook. On-switch: devloop_enabled. First the worktree of the agent that actually stopped (the id
# comes from the payload's agent_id/agentId, else the agent-<id>.jsonl transcript filename) is torn down, never a
# blanket "remove every agent-* worktree" (that destroys still-running siblings' working trees). Then, with or
# without an id, the stale sweep of lib/worktree-sweep.sh runs over every loop-owned worktree shape.
# Only the stopped agent's teardown saves: uncommitted work (tracked + untracked) becomes a WIP auto-snapshot commit
# first; a snapshot that fails, a status git cannot read, or another process's lock keeps the worktree. A snapshot
# that risk-tier.sh classify finds a secret in, or cannot scan, is undone (files stay on disk) and the worktree kept.
# worktree.root (default ".claude/worktrees") is the path; probes.buildProcess (default "" = skipped)
# names a live build process that blocks removal. worktree.reaper=consumer removes nothing.
# Best-effort throughout: a failing step is swallowed, cleanup never blocks SubagentStop.
# Out of scope: dead-wait and budget-blown transcript backstops, which need detector scripts this plugin does not ship.
set -uo pipefail
# the sweep acts on the repository the cwd is in: an inherited GIT_DIR or object directory would point its git calls
# somewhere else, so every repository-local variable git lists is dropped
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars 2>/dev/null)

_caw_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_caw_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_caw_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_caw_dir/../lib/bounded.sh"   # devloop_bounded, the one time box
# shellcheck source=/dev/null
. "$_caw_dir/../lib/worktree-sweep.sh"
trap 'wts_unlock' EXIT

devloop_enabled || exit 0
devloop_heartbeat "cleanup-agent-worktrees.sh"

wts_init || exit 0
# shellcheck disable=SC2034,SC2154 # wts_init sets repo_root; lib/worktree-sweep.sh's wts_log reads audit_log
audit_log="$repo_root/.claude/.subagentstop.log"

# --- derive the stopping agent's id from the hook payload ------------------
payload=$(cat 2>/dev/null || echo "")
agent_id=$(_devloop_getpath "$payload" agent_id)
[ -n "$agent_id" ] || agent_id=$(_devloop_getpath "$payload" agentId)
if [ -z "$agent_id" ]; then
    transcript=$(_devloop_getpath "$payload" transcript_path)
    case "$transcript" in
        *agent-*.jsonl)
            agent_id=$(basename "$transcript" | sed -n 's/^agent-\([A-Za-z0-9]*\)\.jsonl$/\1/p')
            ;;
    esac
fi

# worktree.reaper: "plugin" (default) = this hook reaps; "consumer"
# = the repo registers its own reaper, so this hook removes nothing (no
# teardown, no sweep, no snapshot commit) and writes the one line below.
if wts_off; then
    wts_log 'stop: agent_id=%s — worktree.reaper=consumer: this hook removes nothing' "${agent_id:-UNKNOWN}"
    exit 0
fi

wts_log 'stop: agent_id=%s' "${agent_id:-UNKNOWN}"

# --- targeted teardown of the stopped agent's own worktree ------------------
if [ -n "$agent_id" ] && wts_rows; then
    while IFS="$(printf '\t')" read -r path _head _detached; do
        # shellcheck disable=SC2154 # wt_root is set by wts_init in lib/worktree-sweep.sh
        [ "$path" = "$wt_root/agent-$agent_id" ] || continue
        wts_teardown "$path"
    done <<EOF
$WTS_ROWS
EOF
fi

# --- every stale loop-owned worktree, whatever id this stop carried ---------
wts_sweep

# --- orphan reaper: an agent-* directory git does not list is renamed into the trash, and the trash emptied ---------
# Listed or not is decided by device and inode, never by spelling. What cannot be compared stays; so does everything
# when the listing fails, when it left a path out, and when git lists a worktree under the root and no agent-* directory
# matches it, which says the comparison is broken. Nothing is saved from an orphan and no git command runs in it.
if [ -n "$wts_root_out" ]; then
    # shellcheck disable=SC2154 # wt_root_cfg is set by wts_init in lib/worktree-sweep.sh
    wts_log 'kept: worktree.root %s is outside the repository; the orphan reaper removes nothing' "$wt_root_cfg"
elif [ -d "$wt_root" ] && wts_rows; then
    ids=" "; unread=""; under=""; known=""; orphans=()
    while IFS="$(printf '\t')" read -r p _head _detached; do
        [ -n "$p" ] || continue
        # the parent: a listed directory that is gone does not resolve
        case "$(phys_path "${p%/*}")/" in ("$wt_root"/*) under=1 ;; esac
        if [ "$p" = "$WTS_UNREAD" ]; then
            unread="a worktree whose path cannot be read whole"
        elif id=$(wts_stat %d:%i %d:%i "$p"); then
            ids="$ids$id "
        elif [ -e "$p" ]; then
            unread="$p, whose device and inode cannot be read"
        fi
    done <<EOF
$WTS_ROWS
EOF
    for d in "$wt_root"/agent-*; do
        [ -d "$d" ] || continue
        if ! id=$(wts_stat %d:%i %d:%i "$d"); then
            wts_log 'kept: %s — cannot read its device and inode' "$d"
            continue
        fi
        case "$ids" in
            (*" $id "*) known=1 ;;
            (*) orphans[${#orphans[@]}]="$d" ;;
        esac
    done
    if [ -n "$unread" ]; then
        wts_log 'kept: git lists %s; the orphan reaper removes nothing' "$unread"
    elif [ -n "$under" ] && [ -z "$known" ] && [ ${#orphans[@]} -gt 0 ]; then
        wts_log 'kept: git lists a worktree under %s but no agent-* directory there matches one; the orphan reaper removes nothing' "$wt_root"
    else
        for d in ${orphans[@]+"${orphans[@]}"}; do
            wts_may_be_someones "$d" && continue
            wts_vacant "$d" || continue
            # again: reading the process list can take 10 seconds, in which git may have made a worktree here
            wts_may_be_someones "$d" && continue
            wts_set_aside "$d"
        done
        wts_empty_trash
    fi
fi

exit 0
