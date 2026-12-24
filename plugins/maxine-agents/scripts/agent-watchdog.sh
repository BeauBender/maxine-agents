#!/bin/bash
# scripts/agent-watchdog.sh -- background-implementer spawn ledger + watchdog.
# Registers every spawn (hooks/agent-spawn-ledger.sh fills the ledger from
# SubagentStart / SubagentStop / tool-use events) and polls the honest signals:
# never started, quiet, stalled, worktree gone, expired.
# Ledger: <git-common-dir>/maxine-agents/agents/<agent_id>.json, one record per spawn,
# inside the git dir so it never dirties a consumer tree.
# Usage: agent-watchdog.sh register|complete|report|beat|list|probe|watch|ack|unwatched ...
# probe exit codes: ok 0 | never-started 20 | quiet 21 | stalled 22 |
#   worktree-gone 23 | expired 24 | unknown agent 2. watch: first non-ok verdict, rc 2.
# Test seams that run commands: AGENT_WATCHDOG_LSOF_CMD and AGENT_WATCHDOG_SLEEP_CMD (word-split, never eval'd).
# Selftest: tests/check-agent-watchdog.sh
set -u

_aw_dir=$(cd "$(dirname "$0")" && pwd)
: "${CLAUDE_PLUGIN_ROOT:=$(cd "$_aw_dir/.." && pwd)}"
export CLAUDE_PLUGIN_ROOT
# shellcheck source=/dev/null
. "$_aw_dir/../lib/config.sh"

die() { echo "agent-watchdog: $*" >&2; exit 2; }

gc=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
[ -n "$gc" ] || die "not in a git repo"
agents="$gc/maxine-agents/agents"
pidfile="$agents/.watchdog.pid"

_aw_now() {
    local t
    if [ -n "${AGENT_WATCHDOG_NOW_FILE:-}" ] && [ -r "$AGENT_WATCHDOG_NOW_FILE" ]; then
        t=$(head -1 "$AGENT_WATCHDOG_NOW_FILE" 2>/dev/null)
        case "$t" in ''|*[!0-9]*) ;; *) printf '%s' "$t"; return ;; esac
    fi
    case "${AGENT_WATCHDOG_NOW:-}" in
        ''|*[!0-9]*) date +%s ;;
        *) printf '%s' "$AGENT_WATCHDOG_NOW" ;;
    esac
}

# devloop-config-key: swarm.watchdogFirstMinutes swarm.stallSoftMinutes swarm.stallHardMinutes swarm.watchdogCapMinutes swarm.watchdogPollSeconds swarm.watchdogIdleGraceSeconds
_aw_num_cfg() { # _aw_num_cfg <key> <default> [<ceiling>]
    local v
    v=$(devloop_config "$1" "$2" 2>/dev/null)
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    # Leading zeros go ("08" is octal, so an error, in a $(( )) later), then a value of more than 9
    # digits is replaced, so no oversized number reaches a [ -gt ] test or $(( )) (9 digits holds every
    # legitimate minute or second count). With a ceiling it becomes the ceiling (so the result is
    # monotonic in the value); with none, the default.
    v=${v#"${v%%[!0]*}"}; [ -n "$v" ] || v=0
    if [ "${#v}" -gt 9 ]; then
        if [ -n "${3:-}" ]; then v="$3"; else v="$2"; fi
    fi
    # A value above the knob's own ceiling is clamped to it (compared after the 9-digit step,
    # so both sides fit the shell's integers)
    if [ -n "${3:-}" ] && [ "$v" -gt "$3" ]; then v="$3"; fi
    printf '%s' "$v"
}

# Session ids reach a path only through this: every character outside
# [A-Za-z0-9._-] becomes an underscore.
_aw_san() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

_aw_sess_pidfile() { printf '%s/.watchdog.%s.pid' "$agents" "$(_aw_san "$1")"; }

# A record is visible to session $1 when its session is $1 or empty.
# An empty $1 (no session scope) sees every record.
_aw_visible() { # _aw_visible <session>   (REC loaded)
    local rs
    [ -n "$1" ] || return 0
    rs=$(_aw_get "$REC" session)
    [ -z "$rs" ] || [ "$rs" = "$1" ]
}

_aw_valid_id() {
    case "${1:-}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    return 0
}

# --- record primitives (single-line JSON; values never contain quotes) ----
_aw_clean() { printf '%s' "$1" | tr -d '"\\\001-\037'; }

_aw_get() { # _aw_get <line> <key>
    local v
    v=$(printf '%s' "$1" | LC_ALL=C sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p')
    if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
    printf '%s' "$1" | LC_ALL=C sed -n 's/.*"'"$2"'":\([0-9][0-9]*\).*/\1/p'
}

_aw_put() { # _aw_put <line> <key> <value>  -> new line on stdout
    local line="$1" key="$2" val="$3" base sep=","
    base=$(_aw_del "$line" "$key")
    base="${base%\}}"
    [ "$base" = "{" ] && sep=""   # the key was the only one: {"k":new}, never {,"k":new}
    case "$key" in
        spawn_ts|done_ts|seen_ts|beat_ts|nudged_ts|verdict_ts|ack_ts|resume_ts)
            case "$val" in
                ''|*[!0-9]*) printf '%s%s"%s":"%s"}' "$base" "$sep" "$key" "$(_aw_clean "$val")" ;;
                *) printf '%s%s"%s":%s}' "$base" "$sep" "$key" "$val" ;;
            esac ;;
        *) printf '%s%s"%s":"%s"}' "$base" "$sep" "$key" "$(_aw_clean "$val")" ;;
    esac
}

# Removes every occurrence of <key>, wherever it sits: ,"k":v anywhere (global), then a
# first key {"k":v,  ->  {  (or {"k":v}  ->  {}). Values are "..." or digits only.
_aw_del() { # _aw_del <line> <key>
    printf '%s' "$1" | LC_ALL=C sed -E \
        -e 's/,"'"$2"'":("[^"]*"|[0-9]+)//g' \
        -e 's/^\{"'"$2"'":("[^"]*"|[0-9]+),/{/' \
        -e 's/^\{"'"$2"'":("[^"]*"|[0-9]+)\}/{}/'
}

# _aw_numget <line> <key> -> the value when it is all digits, else nothing.
# Every record numeric reaches $(( )) or a numeric test, and bash arithmetic
# evaluates a[$(cmd)]: a non-digit value reads as a missing one.
_aw_numget() {
    local v
    v=$(_aw_get "$1" "$2")
    # a leading zero reads as octal in $(( )) (09 aborts the pass, 010 is 8): missing too
    case "$v" in ''|*[!0-9]*|0?*) return 0 ;; esac
    # 19+ digits overflow bash's integer range ("integer expression expected"): missing too
    [ "${#v}" -le 18 ] || return 0
    printf '%s' "$v"
}

# _aw_load <id> -> REC (valid record line) ; rc 1 when absent/corrupt/empty
_aw_load() {
    local f="$agents/$1.json" l
    REC=""
    [ -f "$f" ] || return 1
    l=$(head -1 "$f" 2>/dev/null)
    case "$l" in
        '{'*'"agent":"'*'"state":"'*'}') REC="$l"; return 0 ;;
    esac
    return 1
}

_aw_save() { # _aw_save <id>   (writes $REC atomically)
    local f="$agents/$1.json"
    mkdir -p "$agents" 2>/dev/null || return 1
    printf '%s\n' "$REC" > "$f.$$.tmp" 2>/dev/null && mv -f "$f.$$.tmp" "$f" 2>/dev/null
}

_aw_mtime() {
    local m
    m=$(stat -c %Y "$1" 2>/dev/null)
    case "$m" in ''|*[!0-9]*) m=$(stat -f %m "$1" 2>/dev/null) ;; esac
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$m"
}

# The worktree of agent <id>: the worktree-list entry ending in /agent-<id>,
# else <main checkout>/<worktree.root>/agent-<id>. The main checkout is the
# parent of the git common dir (a session whose cwd is itself a linked
# worktree must not use its own toplevel as the root).
_aw_wt_path() {
    local p l
    p=""
    while IFS= read -r l; do
        case "$l" in "worktree "*/agent-"$1") p="${l#worktree }"; break ;; esac
    done <<EOF
$(git worktree list --porcelain 2>/dev/null)
EOF
    if [ -n "$p" ]; then printf '%s' "$p"; return 0; fi
    printf '%s/%s/agent-%s' "${gc%/*}" "$(devloop_config worktree.root ".claude/worktrees")" "$1"
}

# Record worktree/branch/base the first time the worktree directory exists.
_aw_note_seen() { # _aw_note_seen <id>  (operates on $REC)
    local wt
    [ -z "$(_aw_get "$REC" worktree)" ] || return 0
    wt=$(_aw_wt_path "$1")
    [ -d "$wt" ] || return 0
    REC=$(_aw_put "$REC" worktree "$wt")
    if _aw_is_worktree "$wt"; then
        REC=$(_aw_put "$REC" branch "$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)")
        REC=$(_aw_put "$REC" base "$(git -C "$wt" rev-parse HEAD 2>/dev/null)")
    fi
    REC=$(_aw_put "$REC" seen_ts "$(_aw_now)")
}

# A path is a git worktree only when it is its own toplevel (a plain directory
# nested inside the main checkout would otherwise resolve to the parent repo).
_aw_is_worktree() {
    local top real
    top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 1
    real=$( (cd "$1" 2>/dev/null && pwd -P) || true)
    [ -n "$top" ] && [ "$top" = "$real" ]
}

_aw_is_terminal() {
    case "$1" in running) return 1 ;; esac
    return 0
}

# _aw_report_text [<start>] -- the text on stdin as reports are compared, whoever wrote it to a file: from its first line that is
# not empty, without NUL bytes, without white space at the end of a line or of the text, and without an indentation that all its
# non-empty lines share. Every other difference stays one. With <start>, nothing at all when that first line begins otherwise.
# The hook runs this on what any agent writes, so the time may not grow with the square of a run of blanks: the end of a line is
# found by one greedy match, the shared indentation by halving.
_aw_report_text() {
    LC_ALL=C tr -d '\000' | LC_ALL=C awk -v want="${1:-}" '
        /[^ \t\r\f\v]/ {
            match($0, /.*[^ \t\r\f\v]/); text = substr($0, 1, RLENGTH)
            if (!last) {
                match(text, /^[ \t]*/); ind = substr(text, 1, RLENGTH); from = NR
                if (substr(text, RLENGTH + 1, length(want)) != want) exit
            }
            n = length(ind)
            if (substr(text, 1, n) != ind) {
                low = 0
                while (low < n) { mid = int((low + n + 1) / 2); if (substr(text, 1, mid) == substr(ind, 1, mid)) low = mid; else n = mid - 1 }
                ind = substr(ind, 1, low)
            }
            line[NR] = text; last = NR
        }
        END { if (last) for (i = from; i <= last; i++) print substr(line[i], length(ind) + 1) }'
}

# --- verdict machinery ---------------------------------------------------
# One fixed lsof cwd listing per pass (never per agent), bounded by a 5-second
# alarm. A missing or failing lsof leaves the listing empty = no live process.
# LSOF_PASS is reset at the top of each pass so the next one re-lists.
LSOF_PASS=""
LSOF_CWDS=""
_aw_lsof_refresh() {
    [ -z "$LSOF_PASS" ] || return 0
    local cmd="${AGENT_WATCHDOG_LSOF_CMD:-lsof -a -d cwd -u $(id -un 2>/dev/null) -Fn}"
    LSOF_PASS=1
    # shellcheck disable=SC2086
    LSOF_CWDS=$(perl -e 'alarm 5; exec @ARGV' $cmd 2>/dev/null | sed -n 's/^n//p')
}

_aw_proc_alive_under() { # _aw_proc_alive_under <wt>
    local wt="$1" real cwd
    real=$( (cd "$wt" 2>/dev/null && pwd -P) || true)
    [ -n "$real" ] || real="$wt"
    _aw_lsof_refresh
    [ -n "$LSOF_CWDS" ] || return 1
    while IFS= read -r cwd; do
        case "$cwd" in "$real"|"$real"/*) return 0 ;; esac
    done <<EOF
$LSOF_CWDS
EOF
    return 1
}

# The card of the lane that names this agent: by its id, its folder, the branch recorded at the start or the one its folder has
# now (an agent can rename it), also when the lane has moved on to another branch since.
_aw_card_for() { # _aw_card_for <id> <branch>   (REC loaded)
    local wt cur=""
    wt=$(_aw_get "$REC" worktree)
    [ -z "$wt" ] || [ ! -d "$wt" ] || cur=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null)
    "$_aw_dir/swarm-lane.sh" list 2>/dev/null | AW_ID="$1" AW_B1="$2" AW_B2="$cur" LC_ALL=C awk '
        function f(k,   t) { if (!match($0, "\"" k "\":\"[^\"]*\"")) return ""; t = substr($0, RSTART, RLENGTH); sub(/^"[^"]*":"/, "", t); return substr(t, 1, length(t) - 1) }
        BEGIN { id = ENVIRON["AW_ID"]; dir = "/agent-" id }
        function has(b) { return b != "" && index(own, " " b " ") }
        { own = " " f("branch") " " f("branches") " "; w = f("worktree") }
        f("agent_id") == id || substr(w, length(w) - length(dir) + 1) == dir || has(ENVIRON["AW_B1"]) || has(ENVIRON["AW_B2"]) { card = f("card"); exit }
        END { printf "%s", (card == "" ? "-" : card) }'
}

# _aw_judge <id>  (REC loaded) -> V_verdict V_age V_quiet V_commits V_branch, V_waited: 0 while the last nudge is younger than
# swarm.stallSoftMinutes, else 1
_aw_judge() {
    local now first soft hard cap
    local spawn wt base branch nudged beat_ts beat resume window0
    local commits=0 changed=0 last tip line path m wt_exists=0 gitok=0
    now=$(_aw_now)
    first=$(_aw_num_cfg swarm.watchdogFirstMinutes 10 1440)
    soft=$(_aw_num_cfg swarm.stallSoftMinutes 15 1440)
    hard=$(_aw_num_cfg swarm.stallHardMinutes 45 1440)
    cap=$(_aw_num_cfg swarm.watchdogCapMinutes 240 1440)
    spawn=$(_aw_numget "$REC" spawn_ts)
    # A spawn_ts dated in the future reads as missing, so it cannot switch the cap off.
    # This clamp is not observable on its own -- `watch` persists the pass time over a
    # future spawn_ts before judging, and `probe` of such a record gives the same verdict with
    # or without it. It stays as the judge's own guard (a record can reach here unpersisted).
    if [ -z "$spawn" ] || [ "$spawn" -gt "$now" ]; then spawn="$now"; fi
    wt=$(_aw_get "$REC" worktree)
    base=$(_aw_get "$REC" base)
    branch=$(_aw_get "$REC" branch)
    nudged=$(_aw_numget "$REC" nudged_ts)
    # A nudged_ts dated in the future reads as missing everywhere below
    if [ -n "$nudged" ] && [ "$nudged" -gt "$now" ]; then nudged=""; fi
    V_waited=1
    if [ -n "$nudged" ] && [ $(( now - nudged )) -lt $(( soft * 60 )) ]; then V_waited=0; fi
    resume=$(_aw_numget "$REC" resume_ts); [ -n "$resume" ] || resume=0
    # A resume_ts or beat_ts dated in the future is ignored the same way, or it would
    # count as the latest signal and hide quiet / stalled / never-started until the cap
    if [ "$resume" -gt "$now" ]; then resume=0; fi
    beat_ts=$(_aw_numget "$REC" beat_ts)
    if [ -n "$beat_ts" ] && [ "$beat_ts" -gt "$now" ]; then beat_ts=""; fi
    beat=$(_aw_get "$REC" beat)
    V_branch="$branch"
    V_age=$(( (now - spawn) / 60 )); [ "$V_age" -ge 0 ] || V_age=0
    V_quiet=0; V_commits=0

    # No worktree recorded (yet, or ever: a reviewer, a read-only
    # explorer) is judged on hook activity alone -- spawn, beats, nudge, resume.
    # The git signals and worktree-gone need a recorded worktree.
    [ -n "$wt" ] && [ -d "$wt" ] && wt_exists=1

    if [ "$wt_exists" -eq 1 ]; then
        _aw_is_worktree "$wt" && gitok=1
    fi
    window0="$spawn"; [ "$resume" -gt "$window0" ] && window0="$resume"
    last="$window0"
    if [ "$gitok" -eq 1 ]; then
        if [ -n "$base" ]; then
            commits=$(git -C "$wt" rev-list --count "${base}..HEAD" 2>/dev/null)
            case "$commits" in ''|*[!0-9]*) commits=0 ;; esac
        fi
        if [ "$commits" -gt 0 ]; then
            tip=$(git -C "$wt" log -1 --format=%ct 2>/dev/null)
            case "$tip" in ''|*[!0-9]*) tip=0 ;; esac
            # A tip commit time in the future (GIT_COMMITTER_DATE) is not a signal
            [ "$tip" -le "$now" ] && [ "$tip" -gt "$last" ] && last="$tip"
        fi
        line=$(git -C "$wt" status --porcelain -uall 2>/dev/null)
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            path="${l#???}"
            case "$path" in *' -> '*) path="${path##* -> }" ;; esac
            path="${path#\"}"; path="${path%\"}"
            m=$(_aw_mtime "$wt/$path") || continue
            changed=1
            # A file mtime in the future (touch -d, a tarball) is not a signal either
            [ "$m" -le "$now" ] && [ "$m" -gt "$last" ] && last="$m"
        done <<EOF
$line
EOF
    fi
    V_commits="$commits"
    [ -n "$beat_ts" ] && [ "$beat_ts" -gt "$last" ] && last="$beat_ts"
    # Active: a sign of life in the last 5 minutes. A changed file counts whoever wrote it, so a process that the agent left
    # behind can be one. A nudge is not one.
    local active=0
    [ $(( now - last )) -ge 300 ] || active=1
    local nudge_in_effect=0
    if [ -n "$nudged" ]; then
        if [ "$nudged" -ge "$last" ]; then nudge_in_effect=1; fi
        [ "$nudged" -gt "$last" ] && last="$nudged"
    fi
    V_quiet=$(( (now - last) / 60 )); [ "$V_quiet" -ge 0 ] || V_quiet=0

    # The client removes the folder of an agent that ended before SubagentStop records the end, so the folder alone
    # is no verdict while the agent was active.
    if [ -n "$wt" ] && [ "$wt_exists" -eq 0 ]; then
        V_verdict=worktree-gone; [ "$active" -eq 0 ] || V_verdict=ok
        return
    fi

    # A running tool / live build excuses quiet until the hard threshold.
    if [ "$beat" = "start" ] && [ -n "$beat_ts" ]; then
        local bstart="$beat_ts"; [ "$resume" -gt "$bstart" ] && bstart="$resume"
        if [ $(( now - bstart )) -lt $(( hard * 60 )) ]; then V_quiet=0; active=1; fi
    elif [ "$wt_exists" -eq 1 ] && [ $(( now - last )) -ge $(( soft * 60 )) ] \
        && [ $(( now - last )) -lt $(( hard * 60 )) ] && _aw_proc_alive_under "$wt"; then
        V_quiet=0; active=1
    fi
    local quiet_s=$(( V_quiet * 60 ))

    # The cap window opens at spawn_ts, or at the last `nudged` ack when
    # that is newer and not in the future -- any nudged ack grants a new window.
    # A hard bound of 1440 minutes (the clamp) from spawn_ts holds
    # whatever the nudges. An active agent is never expired, whatever its age.
    local capstart="$spawn" maxage=1440
    [ -n "$nudged" ] && [ "$nudged" -le "$now" ] && [ "$nudged" -gt "$capstart" ] && capstart="$nudged"
    if [ "$active" -eq 0 ] && { [ $(( now - capstart )) -ge $(( cap * 60 )) ] \
        || [ $(( now - spawn )) -ge $(( maxage * 60 )) ]; }; then V_verdict=expired; return; fi
    if [ "$commits" -eq 0 ] && [ "$changed" -eq 0 ] && [ -z "$beat_ts" ] \
        && [ -z "$nudged" ] && [ $(( now - window0 )) -ge $(( first * 60 )) ]; then
        V_verdict=never-started; return
    fi
    if [ "$quiet_s" -ge $(( hard * 60 )) ] \
        || { [ "$nudge_in_effect" -eq 1 ] && [ "$quiet_s" -ge $(( soft * 60 )) ]; }; then
        V_verdict=stalled; return
    fi
    if [ "$quiet_s" -ge $(( soft * 60 )) ]; then V_verdict=quiet; return; fi
    V_verdict=ok
}

_aw_rc_for() {
    case "$1" in
        ok) return 0 ;; never-started) return 20 ;; quiet) return 21 ;;
        stalled) return 22 ;; worktree-gone) return 23 ;; expired) return 24 ;;
    esac
    return 2
}

_aw_line() { # _aw_line <id>  (V_* set, REC loaded)
    local id="$1" card action sess
    card=$(_aw_card_for "$id" "${V_branch:-worktree-agent-$id}")
    sess=$(_aw_get "$REC" session); [ -n "$sess" ] || sess="-"
    case "$V_verdict" in
        never-started|quiet) action="nudge it once (SendMessage, identity check first), then: agent-watchdog.sh ack $id nudged" ;;
        stalled) action="respawn from the WIP branch, then: agent-watchdog.sh ack $id took-over" ;;
        worktree-gone) action="no completion was recorded; review ${V_branch:--}, then: agent-watchdog.sh ack $id took-over" ;;
        expired) action="decide, then ack" ;;
        *) action="keep waiting" ;;
    esac
    V_card="$card"
    LINE=$(printf '%s %s card=%s session=%s age=%sm quiet=%sm commits=%s branch=%s -> %s' \
        "$V_verdict" "$id" "$card" "$sess" "$V_age" "$V_quiet" "$V_commits" "${V_branch:--}" "$action")
}

_aw_pid_live() { # _aw_pid_live [<pidfile>]  (default: $pidfile)
    local p pf="${1:-$pidfile}"
    [ -f "$pf" ] || return 1
    p=$(head -1 "$pf" 2>/dev/null)
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null
}

_aw_ids() { # all valid record ids, sorted
    local f id
    for f in "$agents"/*.json; do
        [ -e "$f" ] || continue
        id=$(basename "$f" .json)
        _aw_load "$id" || continue
        printf '%s\n' "$id"
    done
}

# Delete terminal records whose done_ts is over 7 days old (never a running
# one, never the record of <keep>). Run on register so the ledger shrinks.
_aw_prune() { # _aw_prune <keep-id>
    local id now st d
    now=$(_aw_now)
    for id in $(_aw_ids); do
        [ "$id" != "$1" ] || continue
        _aw_load "$id" || continue
        st=$(_aw_get "$REC" state)
        _aw_is_terminal "$st" || continue
        d=$(_aw_get "$REC" done_ts)
        case "$d" in ''|*[!0-9]*|0?*) continue ;; esac
        [ $(( now - d )) -gt 604800 ] && rm -f "$agents/$id.json"
    done
}

_aw_telemetry() { # best effort, never changes rc
    "$_aw_dir/loop-telemetry.sh" emit agent_stall "agent=$1" "card=$2" "verdict=$3" "minutes=$4" >/dev/null 2>&1 || true
}

# --- verbs ---------------------------------------------------------------
cmd="${1:-}"
shift 2>/dev/null || true

case "$cmd" in
register)
    id="${1:-}"; _aw_valid_id "$id" || die "register requires a valid agent id"
    shift
    atype=""; asess=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --type) atype="${2:-}"; shift 2 2>/dev/null || shift ;;
            --session) asess="${2:-}"; shift 2 2>/dev/null || shift ;;
            *) shift ;;
        esac
    done
    if _aw_load "$id"; then
        st=$(_aw_get "$REC" state)
        if _aw_is_terminal "$st"; then
            REC=$(_aw_put "$REC" state running)
            for k in done_ts reason nudged_ts verdict verdict_ts told ack ack_ts beat beat_ts beat_tool; do
                REC=$(_aw_del "$REC" "$k")
            done
            # A resume restarts the never-started and quiet clocks (the
            # same resume_ts a paused host writes). spawn_ts stays (cap, age), but
            # the beats of the first run are gone, so without this a read-only
            # reviewer's second round read never-started from its first spawn.
            REC=$(_aw_put "$REC" resume_ts "$(_aw_now)")
        fi
        [ -n "$atype" ] && REC=$(_aw_put "$REC" type "$atype")
        [ -n "$asess" ] && REC=$(_aw_put "$REC" session "$asess")
    else
        REC='{"agent":"'"$id"'"}'
        [ -n "$atype" ] && REC=$(_aw_put "$REC" type "$atype")
        [ -n "$asess" ] && REC=$(_aw_put "$REC" session "$asess")
        REC=$(_aw_put "$REC" state running)
        REC=$(_aw_put "$REC" spawn_ts "$(_aw_now)")
    fi
    _aw_note_seen "$id"
    _aw_save "$id" || die "cannot write the ledger"
    out="$REC"
    _aw_prune "$id"
    printf '%s\n' "$out"
    ;;
complete)
    id="${1:-}"; _aw_valid_id "$id" || die "complete requires a valid agent id"
    shift
    reason=""
    [ "${1:-}" = "--reason" ] && reason="${2:-}"
    _aw_load "$id" || exit 0
    case "$reason" in failed) st="failed" ;; stopped) st="stopped" ;; *) st="done" ;; esac
    REC=$(_aw_put "$REC" state "$st")
    REC=$(_aw_put "$REC" done_ts "$(_aw_now)")
    [ -n "$reason" ] && REC=$(_aw_put "$REC" reason "$reason")
    _aw_save "$id" || exit 0
    ;;
# report <id>: a review report on stdin, known by the first line review-stamp.sh write demands, adds "<pass>@<commit>=<sha256>"
# to the agent's record (a resumed agent can hand in several); any other text adds nothing. With no id it prints the text
# whose checksum that is, for write to stamp and compare.
report)
    [ $# -gt 0 ] || { _aw_report_text; exit; }
    id="$1"; _aw_valid_id "$id" || die "report requires a valid agent id"
    text=$(_aw_report_text '## review-')
    first=$(printf '%s\n' "$text" | grep -m1 .)
    re='^## review-(correctness|security|spec) -- .* @ ([0-9a-f]{7})$'
    [[ "$first" =~ $re ]] || exit 0
    key="${BASH_REMATCH[1]}@${BASH_REMATCH[2]}"
    sum=$(printf '%s\n' "$text" | shasum -a 256 2>/dev/null | cut -c1-64)
    [ "${#sum}" -eq 64 ] && _aw_load "$id" || exit 0
    had=$(_aw_get "$REC" reports)
    case " $had " in *" $key=$sum "*) exit 0 ;; esac
    REC=$(_aw_put "$REC" reports "${had:+$had }$key=$sum")
    _aw_save "$id" || exit 0
    ;;
beat)
    id="${1:-}"; _aw_valid_id "$id" || exit 0
    kind="${2:-}"; tool="${3:-}"
    case "$kind" in start|end) ;; *) die "beat requires start|end" ;; esac
    _aw_load "$id" || exit 0
    # A hand-back end event that lands after the agent's next tool has started is out of date: that
    # newer start beat stays, or a working agent would read as finished and a hung call would go unreported.
    if [ "$kind:$tool" = end:SubagentHandback ] && [ "$(_aw_get "$REC" beat)" = start ]; then
        [ "$(_aw_get "$REC" beat_tool)" = SubagentHandback ] || exit 0
    fi
    st=$(_aw_get "$REC" state)
    case "$st" in
        took-over|abandoned) exit 0 ;;
        done|failed|stopped)
            # a resumed subagent fires no SubagentStart: its next tool call revives it
            REC=$(_aw_put "$REC" state running)
            REC=$(_aw_del "$REC" done_ts)
            REC=$(_aw_del "$REC" reason)
            ;;
    esac
    REC=$(_aw_put "$REC" beat_ts "$(_aw_now)")
    REC=$(_aw_put "$REC" beat "$kind")
    [ -n "$tool" ] && REC=$(_aw_put "$REC" beat_tool "$tool")
    _aw_note_seen "$id"
    # The hand-back is an agent's last call, and its end beat can land before SubagentStop, after it or
    # without it: it completes the record in every case. A later start beat revives the agent as usual.
    if [ "$kind:$tool" = end:SubagentHandback ]; then
        REC=$(_aw_put "$REC" state "done")
        REC=$(_aw_put "$REC" done_ts "$(_aw_now)")
        # SubagentStop can have recorded a report since the record was loaded
        sums=$(_aw_get "$(head -1 "$agents/$id.json" 2>/dev/null)" reports)
        [ -z "$sums" ] || REC=$(_aw_put "$REC" reports "$sums")
    fi
    _aw_save "$id" || exit 0
    ;;
list)
    live=0
    [ "${1:-}" = "--live" ] && live=1
    for id in $(_aw_ids); do
        _aw_load "$id" || continue
        if [ "$live" -eq 1 ] && [ "$(_aw_get "$REC" state)" != "running" ]; then continue; fi
        printf '%s\n' "$REC"
    done
    ;;
probe)
    id="${1:-}"; _aw_valid_id "$id" || die "probe requires a valid agent id"
    _aw_load "$id" || { echo "unknown $id" >&2; exit 2; }
    st=$(_aw_get "$REC" state)
    if _aw_is_terminal "$st"; then
        echo "ok $id card=- age=0m quiet=0m commits=0 branch=$(_aw_get "$REC" branch) -> already $st"
        exit 0
    fi
    _aw_note_seen "$id"; _aw_save "$id"
    _aw_judge "$id"
    _aw_line "$id"; printf '%s\n' "$LINE"
    _aw_rc_for "$V_verdict"
    exit $?
    ;;
# watch dispositions (one selftest per row, tests/check-agent-watchdog.sh
# section 8). Every rc 0 prints exactly one line saying why.
#   | Ledger state for this session                | watch                                 |
#   | no rows                                      | "nothing live", rc 0                  |
#   | one running row, worktree, healthy           | keeps polling                         |
#   | one running row, no worktree yet             | keeps polling                         |
#   | that row gains a worktree on a later pass    | judged from then on (git signals)     |
#   | that row never gains a worktree, no activity | never-started after the first window  |
#   |                                              | (swarm.watchdogFirstMinutes), rc 2    |
#   | a running non-worktree agent                 | watched by hook activity alone; the   |
#   |                                              | same set `unwatched` lists            |
#   | rows only for another session                | "nothing live", rc 0                  |
#   | a terminal row only, older than the grace    | "nothing live", rc 0                  |
#   | window (or abandoned/took-over at any age)   |                                       |
#   | a done/failed/stopped row for this session   | keeps polling until the grace window  |
#   | whose done_ts or beat_ts is within           | (swarm.watchdogIdleGraceSeconds) has  |
#   | swarm.watchdogIdleGraceSeconds               | passed with nothing running; a row    |
#   |                                              | revived to running meanwhile is       |
#   |                                              | watched as normal; --once never waits;|
#   |                                              | the linger is capped by the watch's   |
#   |                                              | own clock (future timestamps too)     |
#   | ledger directory missing or unreadable       | says why, rc 0 (never blocks a stop)  |
#   | --once, every live spawn ok                  | "--once pass finished", rc 0          |
#   | AGENT_WATCHDOG_MAX_PASSES reached            | "stopped after N passes", rc 0        |
#   | another watchdog is already armed            | "a watchdog is already armed", rc 0   |
watch)
    once=0; only=""; wsess=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --once) once=1; shift ;;
            --session) wsess="${2:-}"; shift 2 2>/dev/null || shift ;;
            *) only="$1"; shift ;;
        esac
    done
    [ -n "$wsess" ] || wsess="${CLAUDE_CODE_SESSION_ID:-}"
    [ -n "$wsess" ] || wsess="${CLAUDE_SESSION_ID:-}"
    [ -z "$wsess" ] || pidfile=$(_aw_sess_pidfile "$wsess")
    # A missing or unreadable ledger directory never blocks a stop: say why, rc 0.
    # (Checked before arming: the arm step would otherwise create the directory.)
    if [ ! -d "$agents" ]; then
        echo "agent-watchdog: no ledger directory at $agents; nothing to watch"
        exit 0
    fi
    if [ ! -r "$agents" ] || [ ! -x "$agents" ]; then
        echo "agent-watchdog: ledger directory $agents is not readable; nothing to watch"
        exit 0
    fi
    if [ "$once" -eq 0 ] && [ -z "$only" ]; then
        if _aw_pid_live && [ "$(head -1 "$pidfile" 2>/dev/null)" != "$$" ]; then
            echo "agent-watchdog: a watchdog is already armed (pid $(head -1 "$pidfile"))"
            exit 0
        fi
        [ -f "$pidfile" ] && rm -f "$pidfile"
        mkdir -p "$agents" 2>/dev/null
        printf '%s\n' "$$" > "$pidfile" 2>/dev/null
        trap 'rm -f "$pidfile"' EXIT
    fi
    poll=$(_aw_num_cfg swarm.watchdogPollSeconds 30 3600)
    grace=$(_aw_num_cfg swarm.watchdogIdleGraceSeconds 300 3600)
    [ "$poll" -ge 1 ] || poll=1
    idle_since=""
    passes=0
    prev=""
    while :; do
        still=""
        LSOF_PASS=""
        pass_now=$(_aw_now)
        resumed=0
        if [ -n "$prev" ] && [ $(( pass_now - prev )) -gt $(( 3 * poll + 60 )) ]; then resumed=1; fi
        prev="$pass_now"
        any=0
        for id in $(_aw_ids); do
            [ -z "$only" ] || [ "$only" = "$id" ] || continue
            _aw_load "$id" || continue
            [ "$(_aw_get "$REC" state)" = "running" ] || continue
            _aw_visible "$wsess" || continue
            _aw_note_seen "$id"
            if [ "$resumed" -eq 1 ]; then REC=$(_aw_put "$REC" resume_ts "$pass_now"); fi
            # A missing or non-digit spawn_ts is persisted once as this pass's
            # time, so the age/quiet/never-started clocks start and run; judged fresh
            # every pass they would read ok forever. `probe` does not save and keeps
            # the now-fallback in _aw_judge.
            # A spawn_ts in the future is replaced the same way.
            sp_chk=$(_aw_numget "$REC" spawn_ts)
            if [ -z "$sp_chk" ] || [ "$sp_chk" -gt "$pass_now" ]; then REC=$(_aw_put "$REC" spawn_ts "$pass_now"); fi
            _aw_save "$id"
            any=1
            idle_since=""
            [ "$resumed" -eq 1 ] && continue
            _aw_judge "$id"
            # `told` is the last verdict reported. It ends with the first ok, so each change of verdict is reported once, by
            # whichever watch sees it; `verdict` stays until an ack, for `unwatched`. One that was answered with a nudge and
            # outlasts it is reported again, or a dead agent would go silent for good.
            case "$V_verdict/$REC" in ok/*'"told":"'*) ;; ok/*) continue ;; esac
            if [ "$V_verdict" = "$(_aw_get "$REC" told)" ]; then
                if [ -n "$(_aw_get "$REC" verdict)" ] || [ "$V_waited" -eq 0 ]; then still="$still, $id=$V_verdict"; continue; fi
            fi
            [ "$V_verdict" = "ok" ] || _aw_line "$id"
            # judging and the line take time: what a hook has written meanwhile stays
            _aw_load "$id" && [ "$(_aw_get "$REC" state)" = "running" ] || continue
            if [ "$V_verdict" = "ok" ]; then REC=$(_aw_del "$REC" told); _aw_save "$id"; continue; fi
            out="$LINE"
            # a watch without a session leaves the record as not told, for the watch of the session that owns it
            if [ -n "$wsess" ] || [ -z "$(_aw_get "$REC" session)" ]; then REC=$(_aw_put "$REC" told "$V_verdict"); else REC=$(_aw_del "$REC" told); fi
            REC=$(_aw_put "$REC" verdict "$V_verdict")
            REC=$(_aw_put "$REC" verdict_ts "$(_aw_now)")
            _aw_save "$id"
            _aw_telemetry "$id" "$V_card" "$V_verdict" "$V_quiet"
            printf '%s\n' "$out"
            printf '%s\n' "$out" >&2
            exit 2
        done
        idle=0
        if [ "$any" -eq 0 ]; then
            # A resumed subagent that pauses on its own background work has its
            # record marked done, and its next tool call revives it. Linger through the
            # grace window so that revival is watched; --once never waits.
            recent=0
            if [ "$once" -eq 0 ]; then
                for id in $(_aw_ids); do
                    [ -z "$only" ] || [ "$only" = "$id" ] || continue
                    _aw_load "$id" || continue
                    case "$(_aw_get "$REC" state)" in done|failed|stopped) ;; *) continue ;; esac
                    _aw_visible "$wsess" || continue
                    for k in done_ts beat_ts; do
                        t=$(_aw_numget "$REC" "$k")
                        [ -n "$t" ] || continue
                        if [ "$t" -le "$pass_now" ] && [ $(( pass_now - t )) -lt "$grace" ]; then recent=1; fi
                        if [ "$t" -gt "$pass_now" ]; then recent=1; fi
                    done
                done
            fi
            # The linger is bounded by this watch's own clock, whatever the records say
            # (a corrupt or future timestamp, a clock stepped backward).
            [ -n "$idle_since" ] || idle_since="$pass_now"
            if [ "$pass_now" -lt "$idle_since" ] || [ $(( pass_now - idle_since )) -ge "$grace" ]; then recent=0; fi
            if [ "$recent" -eq 0 ]; then
                echo "agent-watchdog: nothing live to watch (no running spawn for this session)"
                exit 0
            fi
            idle=1
        fi
        said="every live spawn is ok"
        [ -z "$still" ] || said="no new verdict (still ${still#, })"
        if [ "$once" -eq 1 ]; then
            echo "agent-watchdog: --once pass finished; $said"
            exit 0
        fi
        passes=$((passes + 1))
        case "${AGENT_WATCHDOG_MAX_PASSES:-}" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$passes" -ge "$AGENT_WATCHDOG_MAX_PASSES" ]; then
                    if [ "$idle" -eq 1 ]; then
                        echo "agent-watchdog: stopped after $passes passes (max passes reached); nothing running, inside the idle grace window"
                    else
                        echo "agent-watchdog: stopped after $passes passes (max passes reached); $said"
                    fi
                    exit 0
                fi
                ;;
        esac
        # shellcheck disable=SC2086
        ${AGENT_WATCHDOG_SLEEP_CMD:-sleep} "$poll"
    done
    ;;
ack)
    id="${1:-}"; _aw_valid_id "$id" || die "ack requires a valid agent id"
    act="${2:-}"
    case "$act" in nudged|took-over|abandoned) ;; *) die "ack action must be nudged|took-over|abandoned" ;; esac
    _aw_load "$id" || { echo "unknown $id" >&2; exit 2; }
    ack_now=$(_aw_now)
    if [ "$act" = nudged ]; then
        # judged first, on a copy: that takes time, and the agent the nudge woke can beat, report or end meanwhile
        REC=$(_aw_put "$REC" nudged_ts "$ack_now")
        _aw_judge "$id"
        _aw_load "$id" || { echo "unknown $id" >&2; exit 2; }
    fi
    REC=$(_aw_put "$REC" ack "$act")
    REC=$(_aw_put "$REC" ack_ts "$ack_now")
    REC=$(_aw_del "$REC" verdict)
    REC=$(_aw_del "$REC" verdict_ts)
    case "$act" in
        nudged)
            REC=$(_aw_put "$REC" nudged_ts "$ack_now")
            # a nudge that restarts the clock ends the verdict; one that changes nothing keeps it from being reported at once
            [ "$V_verdict" != "ok" ] || REC=$(_aw_del "$REC" told) ;;
        *) REC=$(_aw_put "$REC" state "$act"); REC=$(_aw_put "$REC" done_ts "$ack_now") ;;
    esac
    _aw_save "$id" || die "cannot write the ledger"
    echo "$act recorded for $id"
    ;;
unwatched)
    usess=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --session) usess="${2:-}"; shift 2 2>/dev/null || shift ;;
            *) shift ;;
        esac
    done
    garmed=0
    _aw_pid_live && garmed=1
    sarmed=0
    if [ -n "$usess" ] && _aw_pid_live "$(_aw_sess_pidfile "$usess")"; then sarmed=1; fi
    for id in $(_aw_ids); do
        _aw_load "$id" || continue
        [ "$(_aw_get "$REC" state)" = "running" ] || continue
        _aw_visible "$usess" || continue
        armed="$garmed"
        if [ "$armed" -eq 0 ]; then
            if [ -n "$usess" ]; then
                armed="$sarmed"
            else
                rs=$(_aw_get "$REC" session)
                if [ -n "$rs" ] && _aw_pid_live "$(_aw_sess_pidfile "$rs")"; then armed=1; fi
            fi
        fi
        _aw_note_seen "$id"; _aw_save "$id"
        v=$(_aw_get "$REC" verdict)
        if [ -n "$v" ]; then
            echo "$id pending-verdict=$v branch=$(_aw_get "$REC" branch) -> agent-watchdog.sh ack $id <nudged|took-over|abandoned>"
        elif [ "$armed" -eq 0 ]; then
            echo "$id no-watchdog branch=$(_aw_get "$REC" branch) -> agent-watchdog.sh watch${usess:+ --session $usess}"
        fi
    done
    exit 0
    ;;
*)
    die "usage: agent-watchdog.sh {register|complete|report|beat|list|probe|watch|ack|unwatched} ..."
    ;;
esac
