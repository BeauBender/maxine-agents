# shellcheck shell=bash
# lib/worktree-sweep.sh -- the one sweep of loop-owned worktrees, with the live-process gate every removal asks first.
# SOURCED, not executed; bash 3.2 safe. Removal contract: wts_list (this repository's `git worktree list`) prints the
# path, it is loop-owned (wts_owned_shape), it does not hold the caller's own cwd, the live-process gate proves no
# process outside the caller's ancestry has its cwd inside (cannot tell = keep), and it is stale (tip commit and
# directory both REAP_STALE_HOURS old) or its own trigger fired. Any other worktree is never removed, only reported.
# Loop-owned: the review (detached review-*) and integration (detached mq-* under worktree.root, wt under
# devloop-merge-gate.* or devloop-postmerge.*, trend-* under agentic-readiness.*) shapes only when wts_mark wrote the
# marker into the worktree's admin directory; the agent shape (agent-* directly under worktree.root) by name, only when
# nothing in it is uncommitted and a ref holds its HEAD. Every git call about a worktree is pinned to the admin
# directory this repository's registry names (wts_admin_of); no sweep commits (only the stop hook's teardown saves:
# wts_save); one process at a time (wts_claim). After lib/config.sh, lib/bounded.sh: wts_init (rc 1 = do nothing),
# then wts_sweep, wts_status or wts_remove_review_at; the entry script's EXIT trap runs wts_unlock. Consumer reaper: off.

# `git worktree list --porcelain` reports PHYSICAL paths; the repo root as the
# caller resolved it keeps whatever spelling the caller used (a symlinked
# /tmp -> /private/tmp on macOS). Every path compared against git's listing
# is therefore resolved with `cd <p> && pwd -P` first, on both sides.
phys_path() {
    local p="$1" r
    r=$( (cd "$p" 2>/dev/null && pwd -P) || true)
    [ -n "$r" ] || r="$p"
    printf '%s' "$r"
}

# The snapshot and every status read run no repository hook, fsmonitor or signing program: a hook's stdout can become
# session context, and a hook committed on an agent's branch must not run on the host. A clean or process filter named
# in git config still runs: the sweep's status reads, at session start and at every stop, re-hash changed files
# through it, and the snapshot stages through it.
WTS_SNAP_CFG="-c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgSign=false"

# wts_safe <text>: every byte outside printable ASCII becomes ?, so a name a helper chose cannot forge a line or drive a
# terminal; every path and reason this lib prints, logs or hands to status goes through it.
wts_safe() { printf '%s' "$1" | LC_ALL=C tr -c ' -~' '?'; }

# wts_admin_of <path>: the admin directory this repository's registry names for the worktree at <path>: the entry under
# <common>/worktrees/ whose gitdir file names <path>/.git (physical paths), with that .git present. Read from the
# registry, never from the worktree, whose .git a helper can forge or delete and whose parent directories hold the main
# checkout. rc 1 = not a complete worktree of this repository: no git command runs for it.
wts_admin_of() {
    [ -e "$(phys_path "$1")/.git" ] && wts_registry_entry "$1"
}

# wts_registry_entry <path>: the registry entry wts_admin_of finds, whether or not <path>/.git is there.
wts_registry_entry() {
    local want reg d back
    want=$(phys_path "$1")
    reg="${wts_admin:-}"
    if [ -z "$reg" ]; then
        reg=$(wts_git rev-parse --git-common-dir 2>/dev/null) && [ -n "$reg" ] || return 1
        reg="$(phys_path "$reg")/worktrees"
    fi
    for d in "$reg"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/gitdir" ] || continue
        back=""; IFS= read -r back 2>/dev/null < "$d/gitdir"
        case "$back" in (*/.git) back=${back%/.git} ;; (*) continue ;; esac
        case "$back" in (/*) ;; (*) back="$d/$back" ;; esac
        if [ "$back" = "$want" ] || { [ "${back##*/}" = "${want##*/}" ] && [ "$(phys_path "$back")" = "$want" ]; }; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

# wts_left <admin> <path>: what is not committed yet, untracked files included whatever status.showUntrackedFiles
# says; rc non-zero when git cannot read the worktree's status, which callers treat as "keep". It takes no optional
# lock, so a live agent's index is never locked or rewritten. The worktree's own submodules are read with every
# ignore setting off, so neither its .gitmodules nor diff.ignoreSubmodules hides work in one; a submodule's own
# settings still apply inside it (an ignore line for a submodule nested in it, status.showUntrackedFiles).
# shellcheck disable=SC2086
wts_left() {
    wts_git --no-optional-locks --git-dir="$1" --work-tree="$2" $WTS_SNAP_CFG status --porcelain \
        --untracked-files=all --ignore-submodules=none 2>/dev/null </dev/null
}

record_termination() {
    local path="$1" a="$2" dirty="${3:-0}" ahead="${4:-0}" branch snap
    branch=$(wts_git --git-dir="$a" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
    if [ "$dirty" -gt 0 ]; then
        snap=$(wts_git --git-dir="$a" rev-parse HEAD 2>/dev/null || echo "none")
    else
        snap="none"
    fi
    printf '{"ts":"%s","agent":"%s","branch":"%s","commits_ahead":%s,"dirty_files":%s,"snapshot":"%s"}\n' \
        "$(date -u +%FT%TZ)" "$(wts_safe "${path##*/}")" "$(wts_safe "$branch")" "${ahead:-0}" "${dirty:-0}" "$snap" \
        >> "$terminations_log" 2>/dev/null || true
}

# The plugin's own merge-time secret scan, found next to this lib: the snapshot skips the repository's commit hooks, so
# a pre-commit scanner never sees it and this scan stands in for one.
WTS_RISK_TIER="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" 2>/dev/null && pwd)/risk-tier.sh"

# wts_scan <parent> <snapshot>: rc 0 when risk-tier.sh classify reports secrets=0 for the snapshot; else rc 1 and the
# reason it is not committed. A scan that fails or prints no secrets count is not clean.
# shellcheck disable=SC2086
wts_scan() {
    local v n
    [ -n "$2" ] || { echo "secret scan could not run"; return 1; }
    v=$( (unset $WTS_LOCAL_ENV; "$WTS_RISK_TIER" classify --base "$1" --head "$2") 2>/dev/null </dev/null) || v=""
    n=$(printf '%s\n' "${v%% reasons=*}" | sed -n 's/.* secrets=\([0-9][0-9]*\)$/\1/p' | head -1)
    case "$n" in
        ("") echo "secret scan could not run" ;;
        (0) return 0 ;;
        (*) echo "secret-shaped content" ;;
    esac
    return 1
}

# snapshot_and_record <path> <admin>: commit whatever is uncommitted, then append the termination record; no record
# unless the work is saved: rc 2 when git cannot read the status (before or after the commit), rc 1 when work is still
# left, rc 3 (logged here) when wts_scan rejects the snapshot, which is then undone with its files left on disk. Every
# call is pinned to <admin>; the commit skips the repository's commit hooks on purpose.
snapshot_and_record() {
    local path="$1" a="$2" left dirty ahead base parent snap why
    [ -d "$path" ] || return 0
    left=$(wts_left "$a" "$path") || return 2
    dirty=$(printf '%s' "$left" | grep -c . || true)
    [ -n "$dirty" ] || dirty=0
    base=$(wts_git --git-dir="$a" merge-base refs/remotes/origin/main HEAD 2>/dev/null || echo "")   # full ref
    if [ -n "$base" ]; then
        ahead=$(wts_git --git-dir="$a" rev-list --count "${base}..HEAD" 2>/dev/null || echo 0)
    else
        ahead=0
    fi
    if [ "$dirty" -gt 0 ]; then
        if ! parent=$(wts_git --git-dir="$a" rev-parse -q --verify HEAD 2>/dev/null); then
            wts_log 'kept: %s — secret scan could not run, not committed' "$path"
            return 3
        fi
        # shellcheck disable=SC2086
        wts_git --git-dir="$a" --work-tree="$path" $WTS_SNAP_CFG add -A >/dev/null 2>&1 </dev/null
        # shellcheck disable=SC2086
        wts_git --git-dir="$a" --work-tree="$path" $WTS_SNAP_CFG -c user.email=auto-snapshot@dev-loop.local \
            -c user.name="Worktree auto-snapshot" commit --allow-empty --no-verify \
            -m "WIP: auto-snapshot before SubagentStop cleanup" >/dev/null 2>&1 </dev/null
        snap=$(wts_git --git-dir="$a" rev-parse -q --verify HEAD 2>/dev/null) || snap=""
        if [ "$snap" != "$parent" ] && ! why=$(wts_scan "$parent" "$snap"); then
            # shellcheck disable=SC2086
            if wts_git --git-dir="$a" --work-tree="$path" $WTS_SNAP_CFG reset -q --mixed "$parent" >/dev/null 2>&1 \
                </dev/null; then
                wts_log 'kept: %s — %s, not committed' "$path" "$why"
            else
                wts_log 'kept: %s — %s, and the snapshot commit could not be undone' "$path" "$why"
            fi
            return 3
        fi
        left=$(wts_left "$a" "$path") || return 2
        [ -z "$left" ] || return 1
    fi
    record_termination "$path" "$a" "$dirty" "$ahead"
}

# --- optional: reap a live build process before removing its worktree -----
# probes.buildProcess (default "" -> skipped) is a `pgrep`-style command
# printing candidate PID(s); each candidate is re-attributed by cwd (via
# lsof) before any SIGTERM, so a broad probe can never kill a sibling's/
# main's process — only one whose cwd is literally inside THIS worktree.
: "${REAP_LSOF_CMD:=lsof -a -d cwd -Fn -p}"
: "${REAP_KILL_CMD:=kill -TERM}"
: "${REAP_GRACE_SECONDS:=2}"

reap_lsof_cwd() {
    local pid="$1" out
    out=$(devloop_bounded 5 sh -c "$REAP_LSOF_CMD $pid" 2>/dev/null </dev/null)
    printf '%s\n' "$out" | awk '/^n/{print substr($0, 2); exit}'
}

reap_path_is_prefix() {
    local dir="$1" candidate="$2"
    [ -z "$dir" ] && return 1
    [ "$candidate" = "$dir" ] && return 0
    case "$candidate" in "$dir"/*) return 0 ;; esac
    return 1
}

reap_live_build_under() {
    local wt="$1" probe_cmd wt_real pids pid cwd found_pid=""
    probe_cmd=$(devloop_config probes.buildProcess "")
    [ -n "$probe_cmd" ] || return 0
    wt_real=$( (cd "$wt" 2>/dev/null && pwd -P) || true)
    [ -z "$wt_real" ] && wt_real="$wt"

    pids=$(eval "$probe_cmd" 2>/dev/null)
    for pid in $pids; do
        [ -z "$pid" ] && continue
        cwd=$(reap_lsof_cwd "$pid")
        [ -z "$cwd" ] && continue
        if reap_path_is_prefix "$wt_real" "$cwd"; then
            found_pid="$pid"
            break
        fi
    done

    [ -z "$found_pid" ] && return 0

    wts_log 'reap: SIGTERM live build pid=%s under worktree %s' "$found_pid" "$wt"
    eval "$REAP_KILL_CMD $found_pid" 2>/dev/null || true

    local waited=0
    while kill -0 "$found_pid" 2>/dev/null; do
        if [ "$waited" -ge "$REAP_GRACE_SECONDS" ]; then
            echo "reap: live build still running under $(wts_safe "$wt"); skipping removal this turn" >&2
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    return 0
}

# --- live-process gate -------------------------------------------------------
# A reaper must PROVE no live process is inside a worktree before removing
# it, and an unanswerable liveness check means KEEP. probes.buildProcess
# above is opt-in and inert by default, so on its own a worktree a non-build
# process (a long selftest, a probe's `sleep`) is still inside was removed
# out from under it. This gate is unconditional and in addition to it:
# every removal path asks reap_proc_gate first.
#
# One process-table snapshot (`lsof -d cwd -F pcn`), taken lazily before the
# first removal decision and reused for the rest of the run. The worktree
# is KEPT when any process outside the caller's own ancestry has its cwd at
# or under the worktree's physical path (`cd <p> && pwd -P`, compared with
# lsof's own spelling; equal, or starting with "<path>/"). A snapshot that
# fails, times out, lacks lsof, or does not even list the caller's own pid is
# "could not tell" = keep, with an audit line. Bounded by a background-and-
# kill watchdog (stock macOS has no `timeout`). The lsof listing only covers
# processes the caller's user may inspect; a process it cannot see is the
# residual risk this gate cannot close.
: "${REAP_SNAPSHOT_CMD:=lsof -d cwd -F pcn}"
: "${REAP_SNAPSHOT_TIMEOUT:=10}"
reap_snap_state=""     # "" = not taken, ok, or fail
reap_snap_reason=""
reap_snap_rows=""
reap_snap_ancestors=""

# " <pid> <ppid> ... " : $$ and every ancestor, via `ps -o ppid= -p`.
reap_ancestry() {
    local p="$$" out=" " n=0
    while [ -n "$p" ] && [ "$p" -gt 0 ] 2>/dev/null && [ "$n" -lt 64 ]; do
        out="$out$p "
        p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]')
        n=$((n + 1))
    done
    printf '%s' "$out"
}

reap_take_snapshot() {
    reap_snap_state="fail"
    reap_snap_ancestors=$(reap_ancestry)
    local f lpid wdpid rc nl='
'
    f=$(mktemp "${TMPDIR:-/tmp}/devloop-reap-snap.XXXXXX" 2>/dev/null) || {
        reap_snap_reason="no temp file for the snapshot"
        return 0
    }
    $REAP_SNAPSHOT_CMD > "$f" 2>/dev/null </dev/null &
    lpid=$!
    # Watchdog: kills the snapshot after the bound; torn down with its own
    # sleep (via TERM) once the snapshot finishes first.
    (
        trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
        sleep "$REAP_SNAPSHOT_TIMEOUT" &
        wait
        kill -9 "$lpid" 2>/dev/null
        exit 0
    ) >/dev/null 2>&1 &
    wdpid=$!
    wait "$lpid" 2>/dev/null
    rc=$?
    kill -TERM "$wdpid" 2>/dev/null
    wait "$wdpid" 2>/dev/null
    reap_snap_rows=$(cat "$f" 2>/dev/null)
    rm -f "$f" 2>/dev/null
    if [ "$rc" -eq 137 ]; then               # the watchdog's SIGKILL
        reap_snap_reason="process snapshot timed out after ${REAP_SNAPSHOT_TIMEOUT}s"
        return 0
    fi
    if [ "$rc" -gt 128 ]; then               # any other signal: the list may be cut short
        reap_snap_reason="snapshot command killed (rc=$rc)"
        return 0
    fi
    if [ "$rc" -eq 127 ] || [ "$rc" -eq 126 ]; then
        reap_snap_reason="snapshot command not runnable (${REAP_SNAPSHOT_CMD%% *})"
        return 0
    fi
    # lsof exits 1 for harmless per-process warnings; trust the listing only
    # if it is a real one: it must list the caller's own pid. Matched in the
    # shell, never `printf | grep -q`: grep leaves at the match, and under the
    # callers' pipefail the printf still writing then reads as "not listed".
    case "$nl$reap_snap_rows$nl" in
        (*"${nl}p$$${nl}"*) reap_snap_state="ok" ;;
        (*) reap_snap_reason="process snapshot unusable (hook's own pid not listed, rc=$rc)" ;;
    esac
    return 0
}

# reap_proc_gate <worktree-path>: 0 = no foreign live process inside, safe to
# proceed; 1 = KEEP (a live process is inside, or we could not tell) -- the
# audit line is written here.
reap_proc_gate() {
    local path="$1" wt_real hit nl='
'
    [ -d "$path" ] || return 0          # nothing on disk for a process to be in
    wt_real=$( (cd "$path" 2>/dev/null && pwd -P) || true)
    if [ -z "$wt_real" ]; then
        wts_log 'keep: %s — could not tell (path does not resolve); left in place' "$path"
        return 1
    fi
    [ -n "$reap_snap_state" ] || reap_take_snapshot
    if [ "$reap_snap_state" != "ok" ]; then
        wts_log 'keep: %s — could not tell (%s); left in place' "$path" "$reap_snap_reason"
        return 1
    fi
    hit=$(printf '%s\n' "$reap_snap_rows" | awk -v wt="$wt_real" -v anc="$reap_snap_ancestors" '
        /^p/ { pid = substr($0, 2); cmd = ""; next }
        /^c/ { cmd = substr($0, 2); next }
        /^n/ {
            if (index(anc, " " pid " ") > 0) next
            d = substr($0, 2)
            if (d == wt || index(d, wt "/") == 1) { print pid " " cmd; exit }
        }
        END { print "end" }')
    # an awk that did not run to its end prints no marker: its silence is no answer
    case "$nl$hit" in
        (*"${nl}end") hit="${hit%end}"; hit="${hit%"$nl"}" ;;
        (*) wts_log 'keep: %s — could not tell (the process list was not read to its end); left in place' "$path"; return 1 ;;
    esac
    if [ -n "$hit" ]; then
        wts_log 'keep: %s — live process pid=%s (%s) has its cwd inside; left in place' "$path" "${hit%% *}" "${hit#* }"
        return 1
    fi
    return 0
}

# --- staleness: the branch tip's commit age AND the directory's mtime -------
: "${REAP_STALE_HOURS:=6}"

# wts_is_stale <path> <head>: the head commit is read from the repository itself, never through the worktree.
wts_is_stale() {
    local path="$1" threshold_secs now_epoch tip_epoch mtime_epoch age_secs
    threshold_secs=$(( REAP_STALE_HOURS * 3600 ))
    now_epoch=$(date -u +%s)

    [ -n "$2" ] || return 1
    tip_epoch=$(wts_git --git-dir="$wts_common" log -1 --format=%ct "$2" -- 2>/dev/null || echo "")
    [ -n "$tip_epoch" ] || return 1
    age_secs=$(( now_epoch - tip_epoch ))
    [ "$age_secs" -ge "$threshold_secs" ] || return 1

    # GNU stat (-c) first, BSD (-f) second: GNU `stat -f` prints filesystem
    # info to stdout (exit 1), so a BSD-first chain returns junk on Linux.
    mtime_epoch=$(stat -c %Y "$path" 2>/dev/null || stat -f %m "$path" 2>/dev/null || echo "")
    case "$mtime_epoch" in *[!0-9]*) mtime_epoch="" ;; esac
    [ -n "$mtime_epoch" ] || return 1
    age_secs=$(( now_epoch - mtime_epoch ))
    [ "$age_secs" -ge "$threshold_secs" ] || return 1

    return 0
}

# --- the sweep ---------------------------------------------------------------
# wts_git: git with every repository-local variable git itself lists removed (GIT_DIR, the object directories and the
# rest), so -C and the cwd decide which repository answers and where its objects go. A subshell: the caller's own
# environment is left as it was. The list is read once, here, never from the environment.
WTS_LOCAL_ENV=$(git rev-parse --local-env-vars 2>/dev/null | tr '\n' ' ')
# shellcheck disable=SC2086
wts_git() { ( unset $WTS_LOCAL_ENV; git "$@" ); }

wts_init() {
    wts_cwd=$(pwd -P 2>/dev/null) || wts_cwd=""
    repo_root=$(_devloop_repo_root) || return 1
    [ -n "$repo_root" ] || return 1
    cd "$repo_root" || return 1
    wt_root_cfg=$(devloop_config worktree.root ".claude/worktrees")
    repo_real=$(phys_path "$repo_root")
    wt_root=$(phys_path "$repo_real/$wt_root_cfg")
    # wts_root_out=1: the root is absolute or resolves outside the repository (a parent path, a symlink that leads
    # out), so nothing under it is deleted without git's own registry naming it.
    wts_root_out=""
    # shellcheck disable=SC2034 # read by the hook that sources this file
    case "$wt_root_cfg" in
        (/*) wts_root_out=1 ;;
        (*) case "$wt_root" in ("$repo_real"/?*) ;; (*) wts_root_out=1 ;; esac ;;
    esac
    audit_log="$repo_root/.claude/.subagentstop.log"
    terminations_log="${TERMINATIONS_LOG:-$repo_root/.claude/.agent-terminations.jsonl}"
    wts_common=$(phys_path "$(wts_git rev-parse --git-common-dir 2>/dev/null)")
    wts_admin="$wts_common/worktrees"
    WTS_REMOVED=0
    WTS_ECHO=""         # 1: also print each removal on stdout
    return 0
}

# wts_log <format> [<arg>...]: one dated line in the audit log; the format is this lib's own text and every argument
# passes through wts_safe.
wts_log() {
    local f="$1" a args=()
    shift
    for a in "$@"; do args[${#args[@]}]=$(wts_safe "$a"); done
    # shellcheck disable=SC2059
    printf "%s $f\n" "$(date -u +%FT%TZ)" ${args[@]+"${args[@]}"} >> "$audit_log" 2>/dev/null || true
}

wts_off() { [ "$(devloop_config worktree.reaper "plugin")" = "consumer" ]; }

# The marker a creation site writes into a worktree's own git admin directory (<common>/worktrees/<name>/), a place
# no person's worktree has the file in; a name alone never proves the loop made a worktree.
WTS_MARKER="devloop-owned"

# wts_mark <worktree>: right after `git worktree add`, from the repository's cwd; rc 1 when the marker could not be
# written.
wts_mark() {
    local a
    a=$(wts_admin_of "${1:?}") || return 1
    : > "$a/$WTS_MARKER" 2>/dev/null
}

# wts_shape <physical-path> <detached 0|1>: prints review, integration or agent by path alone; rc 1 = no loop shape.
wts_shape() {
    local p="$1" detached="$2" base parent pbase
    base=${p##*/}; parent=${p%/*}; pbase=${parent##*/}
    if [ -n "$wt_root" ] && [ "$parent" = "$wt_root" ]; then
        case "$base" in
            agent-?*) echo agent; return 0 ;;
            mq-?*) [ "$detached" = 1 ] && { echo integration; return 0; } ;;
        esac
        return 1
    fi
    [ "$detached" = 1 ] || return 1
    case "$base" in
        review-?*) echo review; return 0 ;;
        wt) case "$pbase" in devloop-merge-gate.?*|devloop-postmerge.?*) echo integration; return 0 ;; esac ;;
        trend-?*) case "$pbase" in agentic-readiness.?*) echo integration; return 0 ;; esac ;;
    esac
    return 1
}

# wts_owned_shape <physical-path> <detached 0|1> <admin or "">: the shape when the loop owns the worktree; rc 1 = not
# loop-owned.
wts_owned_shape() {
    local shape
    shape=$(wts_shape "$1" "$2") || return 1
    [ "$shape" = "agent" ] || { [ -n "$3" ] && [ -f "$3/$WTS_MARKER" ]; } || return 1
    printf '%s\n' "$shape"
}

# wts_list: one "<physical-path>\t<head>\t<detached 0|1>" line per worktree git lists, the main one excluded; rc 1 =
# git lists in neither form. NUL-separated (-z) where git has it, so a newline in a path cannot forge a record; a path
# holding a newline or a tab cannot be one line of this output and is left out (no loop creation site makes one).
# A git older than 2.36 has no -z: its newline listing is read instead, every entry proved against the registry.
wts_list() {
    local tab nl
    tab=$(printf '\t'); nl=$(printf '\nx'); nl=${nl%x}
    if wts_git worktree list --porcelain -z >/dev/null 2>&1 </dev/null; then
        wts_git worktree list --porcelain -z 2>/dev/null </dev/null | {
            p=""; h=""; d=0; n=0
            while IFS= read -r -d '' line; do
                case "$line" in
                    ("worktree "*) p="${line#worktree }" ;;
                    ("HEAD "*) h="${line#HEAD }" ;;
                    (detached) d=1 ;;
                    ("")
                        if [ -n "$p" ]; then
                            n=$((n + 1))
                            case "$p" in
                                (*"$nl"*|*"$tab"*) ;;
                                (*) [ "$n" -gt 1 ] && printf '%s%s%s%s%s\n' "$(phys_path "$p")" "$tab" "$h" "$tab" "$d" ;;
                            esac
                        fi
                        p=""; h=""; d=0 ;;
                esac
            done
        }
        return 0
    fi
    wts_git worktree list --porcelain >/dev/null 2>&1 </dev/null || return 1
    wts_git worktree list --porcelain 2>/dev/null </dev/null | {
        n=0
        while IFS= read -r line; do
            case "$line" in ("worktree "*) ;; (*) continue ;; esac
            n=$((n + 1))
            [ "$n" -gt 1 ] || continue
            p="${line#worktree }"
            case "$p" in (*"$tab"*) continue ;; esac
            a=$(wts_admin_of "$p") || continue
            h=$(wts_git --git-dir="$a" rev-parse HEAD 2>/dev/null) || h=""
            if wts_git --git-dir="$a" symbolic-ref -q HEAD >/dev/null 2>&1; then d=0; else d=1; fi
            printf '%s%s%s%s%s\n' "$(phys_path "$p")" "$tab" "$h" "$tab" "$d"
        done
    }
    return 0
}

# wts_rows: wts_list into WTS_ROWS; rc 1 when git lists in neither form, logged once per process (nothing is removed).
wts_rows() {
    if WTS_ROWS=$(wts_list); then
        return 0
    fi
    WTS_ROWS=""
    [ -n "${WTS_LIST_FAILED:-}" ] || wts_log 'kept: cannot list worktrees (git worktree list failed with and without -z)'
    WTS_LIST_FAILED=1
    return 1
}

wts_holds_cwd() {
    [ -n "$wts_cwd" ] || return 1
    [ "$wts_cwd" = "$1" ] && return 0
    case "$wts_cwd" in "$1"/*) return 0 ;; esac
    return 1
}

# wts_git_remove <path> <shape> <label>: logs "removed" only when git removed it, else "kept" with git's reason.
# An agent worktree may carry the harness's lock, so it takes the double force; any other shape respects a lock.
wts_git_remove() {
    local path="${1:?}" shape="$2" label="$3" err
    if [ "$shape" = "agent" ]; then
        err=$(wts_git worktree remove --force --force "$path" 2>&1 </dev/null)
    else
        err=$(wts_git worktree remove --force "$path" 2>&1 </dev/null)
    fi
    if [ $? -eq 0 ]; then
        WTS_HELD_LOCK=""        # it went with the worktree's admin directory
        wts_log "removed${label:+ ($label)}: %s" "$path"
        WTS_REMOVED=$((WTS_REMOVED + 1))
        [ -z "$WTS_ECHO" ] || printf 'worktree-sweep: removed (%s): %s\n' "$label" "$(wts_safe "$path")"
        return 0
    fi
    wts_log 'kept: %s — git worktree remove failed: %s' "$path" "$(printf '%s' "$err" | head -1)"
    return 1
}

# wts_save <path> <admin>: snapshot_and_record, and a "kept:" log line saying why when the work is not known to be
# saved. Only the stop hook's teardown of the agent that stopped calls it.
wts_save() {
    snapshot_and_record "$1" "$2"
    case $? in
        (0) return 0 ;;
        (2) wts_log 'kept: %s — cannot read its status' "$1" ;;
        (3) ;;
        (*) wts_log 'kept: %s — snapshot commit failed' "$1" ;;
    esac
    return 1
}

# The per-worktree lock: a directory of this name in the worktree's admin directory. A removal takes it with the admin
# directory; every path that keeps the worktree releases it (wts_unlock).
WTS_LOCK="devloop-sweep.lock"
WTS_HELD_LOCK=""

# wts_claim <path> <admin or "">: the registry names an admin directory for the worktree and this process holds its
# lock; no waiting, no takeover. rc 1 = no removal here, logged.
wts_claim() {
    if [ -z "$2" ]; then
        wts_log 'left for the orphan reaper: %s — not a complete worktree' "$1"
        return 1
    fi
    if ! mkdir "$2/$WTS_LOCK" 2>/dev/null; then
        wts_log 'kept: %s — another sweep is working on it' "$1"
        return 1
    fi
    WTS_HELD_LOCK="$2/$WTS_LOCK"
}

wts_unlock() {
    [ -z "${WTS_HELD_LOCK:-}" ] || rmdir "$WTS_HELD_LOCK" 2>/dev/null
    WTS_HELD_LOCK=""
}

# wts_unreached <admin>: no branch, remote branch or tag holds the worktree's HEAD, or git cannot tell; removing the
# worktree would leave its commits reachable from no ref.
wts_unreached() {
    [ -z "$(wts_git --git-dir="$1" for-each-ref --count=1 --contains HEAD refs/heads refs/remotes refs/tags \
        2>/dev/null </dev/null)" ]
}

# wts_remove <path> <shape> <label> <admin or "">: every gate in the contract above, then the removal; never commits.
wts_remove() {
    local path="${1:?}" shape="$2" label="$3" a="$4" left rc=1
    [ -d "$path" ] || return 1
    if wts_holds_cwd "$path"; then
        wts_log "kept: %s — it holds this process's own cwd" "$path"
        return 1
    fi
    wts_claim "$path" "$a" || return 1
    if ! reap_proc_gate "$path"; then
        :
    elif [ "$shape" != "agent" ]; then
        wts_git_remove "$path" "$shape" "$label"; rc=$?
    elif ! left=$(wts_left "$a" "$path"); then
        wts_log 'kept: %s — cannot read its status' "$path"
    elif [ -n "$left" ]; then
        wts_log 'kept: %s — holds uncommitted work' "$path"
    elif wts_unreached "$a"; then
        wts_log 'kept: %s — holds commits on no branch' "$path"
    elif reap_live_build_under "$path"; then
        wts_git_remove "$path" "$shape" "$label"; rc=$?
    else
        wts_log 'kept: %s — a live build is still running inside' "$path"
    fi
    wts_unlock
    return "$rc"
}

# wts_teardown <path>: the stop hook's removal of the agent that stopped: its uncommitted work is saved first.
wts_teardown() {
    local a
    a=$(wts_admin_of "$1") || a=""
    wts_claim "$1" "$a" || return 1
    reap_proc_gate "$1" && wts_save "$1" "$a" && reap_live_build_under "$1" && wts_git_remove "$1" agent ""
    wts_unlock
}

# wts_sweep: remove every stale loop-owned worktree, then drop registrations whose directory is gone.
wts_sweep() {
    local p h d a shape
    wts_off && return 0
    wts_rows || return 0
    while IFS="$(printf '\t')" read -r p h d; do
        [ -n "$p" ] && [ -d "$p" ] || continue
        a=$(wts_admin_of "$p") || a=""
        shape=$(wts_owned_shape "$p" "$d" "$a") || continue
        wts_is_stale "$p" "$h" || continue
        wts_remove "$p" "$shape" "stale $shape" "$a" </dev/null
    done <<EOF
$WTS_ROWS
EOF
    wts_git worktree prune 2>/dev/null </dev/null || true
    return 0
}

# wts_remove_review_at <sha>: remove the marked review worktrees checked out at that commit, whatever their age.
wts_remove_review_at() {
    local want="$1" p h d a shape
    [ -n "$want" ] || return 0
    wts_off && return 0
    wts_rows || return 0
    while IFS="$(printf '\t')" read -r p h d; do
        [ -n "$p" ] && [ -d "$p" ] && [ "$h" = "$want" ] || continue
        a=$(wts_admin_of "$p") || a=""
        shape=$(wts_owned_shape "$p" "$d" "$a") || continue
        [ "$shape" = "review" ] || continue
        wts_remove "$p" review "review stamped" "$a" </dev/null
    done <<EOF
$WTS_ROWS
EOF
    return 0
}

# wts_why_kept <path> <shape> <admin or "">: read-only; what keeps a loop-owned worktree from the sweep, in words a
# person can act on, or nothing.
wts_why_kept() {
    local left e
    if [ -z "$3" ]; then
        if e=$(wts_registry_entry "$1") && [ -e "$e/locked" ]; then
            echo "not a complete worktree and its registration is locked: copy out anything you need, then unlock" \
                "it with git worktree unlock and this path; the stop hook's orphan reaper then deletes it (with" \
                "worktree.reaper=consumer, or a worktree.root outside the repository, nothing does: remove it by hand)"
        else
            echo "not a complete worktree: copy out anything you need; the stop hook's orphan reaper deletes it once" \
                "git drops its registration (with worktree.reaper=consumer, or a worktree.root outside the" \
                "repository, nothing does: remove it by hand)"
        fi
        return 0
    fi
    if [ -d "$3/$WTS_LOCK" ]; then
        echo "a sweep's lock is held: if no sweep is running, delete the devloop-sweep.lock directory in this" \
            "worktree's entry under the repository's .git/worktrees"
        return 0
    fi
    [ "$2" = "agent" ] || return 0
    if ! left=$(wts_left "$3" "$1"); then
        echo "cannot read its status: check it, then commit or remove the worktree"
    elif [ -n "$left" ]; then
        echo "holds uncommitted work: commit it or remove the worktree"
    elif wts_unreached "$3"; then
        echo "holds commits on no branch: put a branch on them or remove the worktree"
    fi
}

# wts_status: read-only; one "<shape> <path>" line per stale worktree, "other" for one the sweep never removes, a tab
# and what keeps it after a loop-owned one the sweep cannot remove, or one "error: ..." line when git cannot list.
# Every path and reason passes through wts_safe.
wts_status() {
    local p h d a shape rows why tab
    if ! rows=$(wts_list); then
        echo "error: cannot list worktrees (git worktree list failed with and without -z)"
        return 0
    fi
    tab=$(printf '\t')
    while IFS="$tab" read -r p h d; do
        [ -n "$p" ] && [ -d "$p" ] || continue
        wts_is_stale "$p" "$h" || continue
        why=""
        a=$(wts_admin_of "$p") || a=""
        if shape=$(wts_owned_shape "$p" "$d" "$a"); then why=$(wts_why_kept "$p" "$shape" "$a"); else shape="other"; fi
        printf '%s %s%s\n' "$shape" "$(wts_safe "$p")" "${why:+$tab$(wts_safe "$why")}"
    done <<EOF
$rows
EOF
    return 0
}
