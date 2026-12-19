#!/bin/bash
# scripts/pull-mode.sh -- pull-mode toggle helper, the mechanical write side behind /maxine-agents:pull.
#   scripts/pull-mode.sh on       write "on"  as .claude/.pull-mode's first line (every session on the machine)
#   scripts/pull-mode.sh on --session   the same, plus `scope: session`: on only for this session (the loops' form);
#                                 `--scope "<ids and epic:<name>>"` adds a `run-scope:` line that limits the ready cards counted
#   scripts/pull-mode.sh off      write "off"; while an on is in force only on the owner's typed
#                                 `/maxine-agents:pull off` or a drained loop, else refused (exit 1, nothing written)
#   scripts/pull-mode.sh status   print the EFFECTIVE mode + which source won + who set it (read-only)
# State file lines 2-3: `session: <id>` (`unknown` with no id in the environment, or an old one-word file) and `at: <UTC>`;
# 4 is the scope line. `on` replacing another session's `off` says so. `status` shares lib/pull-mode.sh's resolution with
# the Stop hook (state file -> pullMode.default -> "off"). Not gated on devloop_enabled: never an ambient hook.
# SOURCED for its functions, or run as a thin CLI (dispatch block at the bottom). bash-3.2-safe. No file-scope
# `set -e`/`set -u` (either would leak into the caller's shell); the CLI dispatch block opts into `set -eu` itself.

_pmw_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_pmw_dir/../lib/config.sh"          # _devloop_repo_root, devloop_config
# shellcheck source=/dev/null
. "$_pmw_dir/../lib/pull-mode.sh"       # devloop_pull_mode_effective (shared with the Stop hook)

# shellcheck source=/dev/null
. "$_pmw_dir/../lib/session-id.sh"      # devloop_session_id, devloop_session_id_explicit
# shellcheck source=/dev/null
. "$_pmw_dir/../lib/owner-rows.sh"      # devloop_owner_pull_off (shared with the Stop hook)
# shellcheck source=/dev/null
. "$_pmw_dir/../lib/bounded.sh"         # devloop_bounded

# _pmw_self -- this session's explicit id, or "unknown"
_pmw_self() { if devloop_session_id_explicit; then devloop_session_id; else echo unknown; fi; }

# _pmw_field <key> <root> -- the state file's `<key>: ` value, sanitized, or "unknown"
_pmw_field() {
    local v
    v=$(sed -n "2,4s/^$1: //p" "$(devloop_pull_mode_state_file "$2")" 2>/dev/null | LC_ALL=C tr -cd 'A-Za-z0-9._:-') || v=""
    printf '%s' "${v:-unknown}"
}

# _pmw_source_desc <source> <repo_root> -- human-readable phrase for a
# devloop_pull_mode_effective source token.
_pmw_source_desc() {
    case "$1" in
        state-file)     printf 'state file: %s' "$(devloop_pull_mode_state_file "$2")" ;;
        config-default) printf 'pullMode.default config' ;;
        unproven-off)   printf 'an off without proof was ignored: the on armed in %s stands; the owner types /maxine-agents:pull off, or run pull-mode.sh off once the loop is drained' \
                            "$(devloop_pull_mode_marker "$2")" ;;
        *)              printf 'built-in default' ;;
    esac
}

# _pmw_report [<repo_root>] -- print "pull-mode: <mode> (<source phrase>)"
# on stdout. Shared by `on`/`off` (confirmation, read back AFTER the write
# so it's proof the write took, not just an echo of the input) and
# `status`.
_pmw_report() {
    local root="${1:-}" out mode source
    [ -n "$root" ] || root=$(_devloop_repo_root 2>/dev/null)
    out=$(devloop_pull_mode_effective "$root")
    mode="${out%% *}"
    source="${out#* }"
    printf 'pull-mode: %s (%s)\n' "$mode" "$(_pmw_source_desc "$source" "$root")"
    if [ "$source" = state-file ]; then
        printf 'pull-mode: set by session %s at %s%s\n' "$(_pmw_field session "$root")" "$(_pmw_field at "$root")" \
            "$([ "$(_pmw_field scope "$root")" = session ] && printf ', for that session only')"
    fi
}

# _pmw_emit_telemetry <event> [key=value...] -- best-effort loop-telemetry emit
# (scripts/loop-telemetry.sh); NEVER fails the caller. Degrades to a silent
# no-op if the helper hasn't shipped in a given install (mirrors
# hooks/emit-loop-telemetry.sh's own existence-check idiom).
_pmw_emit_telemetry() {
    local helper="$_pmw_dir/loop-telemetry.sh"
    [ -f "$helper" ] || return 0
    # shellcheck source=/dev/null
    . "$helper" 2>/dev/null || return 0
    emit "$@" 2>/dev/null || true
    return 0
}

# _pmw_transcript -- sets _pmw_tx to this session's transcript: $MAXINE_AGENTS_TRANSCRIPT (a test seam), else the one
# <session id>.jsonl under the config dir's projects/. rc 1, with _pmw_unchecked set to why, when it cannot be read.
_pmw_transcript() {
    local sid n
    _pmw_unchecked=""; _pmw_tx=""
    if ! devloop_owner_rows_ready; then
        _pmw_unchecked="jq is not installed, and the transcript is read with jq"; return 1
    fi
    if [ -n "${MAXINE_AGENTS_TRANSCRIPT:-}" ]; then
        _pmw_tx="$MAXINE_AGENTS_TRANSCRIPT"
    elif ! devloop_session_id_explicit; then
        _pmw_unchecked="this process has no session id (CLAUDE_CODE_SESSION_ID), so its transcript cannot be found"; return 1
    else
        sid=$(devloop_session_id)
        set -- "${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"/projects/*/"$sid".jsonl
        n="$#"; [ -f "$1" ] || n=0
        if [ "$n" -ne 1 ]; then
            _pmw_unchecked="$n transcripts named $sid.jsonl under ${CLAUDE_CONFIG_DIR:-~/.claude}/projects/, not exactly one"; return 1
        fi
        _pmw_tx="$1"
    fi
    if [ ! -f "$_pmw_tx" ] || [ ! -r "$_pmw_tx" ]; then _pmw_unchecked="the transcript $_pmw_tx cannot be read"; return 1; fi
}

# _pmw_owner_proof -- rc 0 when this session's transcript shows the owner's typed `/maxine-agents:pull off` as the last
# owner message. Otherwise rc 1, with _pmw_unchecked set to why the proof could not be checked at all (empty when the
# transcript was read and holds no such command).
_pmw_owner_proof() {
    _pmw_transcript || return 1
    devloop_owner_pull_off "$_pmw_tx"
}

# _pmw_scope_gate <state file> <marker> <requested items, empty for none> -- binds a run scope to the owner's turn. Sets
# _pmw_turn to the scope-turn to record (the uuid of the owner's latest message). Over an armed on (the marker, else an on
# state file) dropping the scope, or keeping every item of the armed scope, is a widening: always allowed (rc 0). Any other
# scope needs an owner message newer than the armed on's scope-turn: rc 1, the refusal on stderr. The first scope of a run
# needs an owner message to exist: rc 2 when there is none or it cannot be checked (the on is then written with no scope).
_pmw_scope_gate() {
    local src="" cur="" turn="" last="" lr=0 i
    _pmw_turn=""
    if _pmw_transcript; then
        last=$(devloop_owner_last_row "$_pmw_tx") || lr=$?
        case "$lr" in
            (0) ;;
            (1) last=""; _pmw_unchecked="the transcript holds no message from the owner" ;;
            (*) last=""; _pmw_unchecked="the transcript $_pmw_tx could not be read row by row" ;;
        esac
    fi
    if [ -n "$2" ] && [ -f "$2" ]; then src="$2"
    elif [ "$(head -n 1 "$1" 2>/dev/null | tr -d '[:space:]')" = on ]; then src="$1"; fi
    if [ -z "$src" ]; then
        _pmw_turn="$last"
        [ -z "$3" ] || [ -n "$last" ] && return 0
        echo "pull-mode: --scope refused: $_pmw_unchecked, so the scope cannot be tied to the owner's turn; pull mode is on with no run scope (every ready card counts)" >&2
        return 2
    fi
    cur=$(sed -n 's/^run-scope: //p' "$src" 2>/dev/null | head -n 1)
    turn=$(sed -n 's/^scope-turn: //p' "$src" 2>/dev/null | head -n 1)
    _pmw_turn="${last:-$turn}"
    [ -n "$3" ] || return 0
    if [ -n "$cur" ]; then
        for i in $cur; do
            case " $3 " in (*" $i "*) ;; (*) i=""; break ;; esac
        done
        [ -z "$i" ] || return 0
    fi
    if [ -n "$last" ] && [ "$last" != "$turn" ]; then return 0; fi
    echo "pull-mode: refused: the run scope is ${cur:-unset (every ready card counts)}, and a narrower or different scope needs a new message from the owner${_pmw_unchecked:+ ($_pmw_unchecked)}; nothing was written. The owner can re-invoke the loop with its limits, or type /maxine-agents:pull off" >&2
    return 1
}

# _pmw_why <rc> <seconds> -- how a bounded read failed
_pmw_why() { if [ "$1" -eq 124 ]; then printf 'timed out after %ss' "$2"; else printf 'exit %s' "$1"; fi; }

# _pmw_held <root> <scope> <ready list> -- sets _pmw_held_ids to the ready cards inside the run scope (all of them with no
# scope). An epic item needs the open cards' epics (swarm-scheduler.sh cards, 40 s); a read that fails is a reason
# (unreadable) and keeps the listed ids.
_pmw_held() {
    local lines="" rc=0 ids
    ids=$(printf '%s\n' "$3" | LC_ALL=C awk 'NF && $1 !~ /^#/ { print $1 }' | tr '\n' ' ' | sed 's/ $//')
    _pmw_held_ids="$ids"
    [ -n "$2" ] && [ -n "$ids" ] || return 0
    case " $2" in
        (*" epic:"*)
            lines=$(cd "$1" && devloop_bounded 40 "$_pmw_dir/swarm-scheduler.sh" cards 2>/dev/null </dev/null) || rc=$?
            if [ "$rc" -ne 0 ]; then
                lines=""; _pmw_r unreadable
                echo "  could not read: the card epics (swarm-scheduler.sh cards, $(_pmw_why "$rc" 40))"
            fi ;;
    esac
    _pmw_held_ids=$(devloop_pull_mode_in_scope "$2" "$ids" "$lines")
}

# _pmw_drain <root> -- rc 0 when the loop is drained. Prints what remains (rc 1) and the cards the scheduler skips as
# undeclared or conflicting (never a reason to refuse) on stdout, one line each, then `reasons=<comma-joined keys>` last.
# A reader that fails is a reason (unreadable): `next` exits 0 even when its ready-list read fails, so that read's own
# exit status is checked here. A run scope goes to the scheduler as `next --only`; a hold is a reason only while a
# ready card in the scope waits behind it.
_pmw_drain() {
    local root="$1" out rc line cards="" n ready="" ready_ok=1 scope
    _pmw_reasons=""
    _pmw_r() { case ",$_pmw_reasons," in (*",$1,"*) ;; (*) _pmw_reasons="${_pmw_reasons:+$_pmw_reasons,}$1" ;; esac; }
    rc=0; ready=$(cd "$root" && devloop_bounded 40 "$_pmw_dir/claim-card.sh" ready 2>/dev/null </dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then ready_ok=0; _pmw_r unreadable; echo "  could not read: the ready list (claim-card.sh ready, $(_pmw_why "$rc" 40))"; fi
    scope=$(devloop_pull_mode_run_scope "$root")
    [ -z "$scope" ] || echo "  this run's scope: $scope (a ready card outside it is not counted)"
    rc=0
    if [ -n "$scope" ]; then
        out=$(cd "$root" && devloop_bounded 40 "$_pmw_dir/swarm-scheduler.sh" next --only "$scope" 2>/dev/null </dev/null) || rc=$?
    else
        out=$(cd "$root" && devloop_bounded 40 "$_pmw_dir/swarm-scheduler.sh" next 2>/dev/null </dev/null) || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        _pmw_r unreadable; echo "  could not read: the scheduler (swarm-scheduler.sh next, $(_pmw_why "$rc" 40))"
    else
        if printf '%s\n' "$out" | grep -q '^# scope:'; then
            _pmw_r unreadable; echo "  could not read: the card epics (swarm-scheduler.sh next --only: only the ids the scope lists were counted)"
        fi
        cards=$(printf '%s\n' "$out" | sed -n 's/^spawn \([^ ]*\).*/\1/p' | tr '\n' ' ' | sed 's/ $//')
        if [ -n "$cards" ]; then _pmw_r ready; echo "  ready to spawn: $cards"; fi
        if printf '%s\n' "$out" | grep -q '^# hold:'; then
            _pmw_held_ids=""
            [ "$ready_ok" -eq 0 ] || _pmw_held "$root" "$scope" "$ready"
            if [ "$ready_ok" -eq 0 ] || [ -n "$_pmw_held_ids" ]; then
                _pmw_r hold
                echo "  the scheduler holds: $(printf '%s\n' "$out" | grep '^# hold:' | head -1) ($(printf '%s\n' "$out" | grep '^# cap=' | head -1))${_pmw_held_ids:+; ready behind it: $_pmw_held_ids}"
            fi
        fi
        printf '%s\n' "$out" | grep -E '^# (undeclared|conflict):' | sed 's/^/  skipped by the scheduler, not counted: /'
    fi
    rc=0; out=$(cd "$root" && devloop_bounded 10 "$_pmw_dir/swarm-lane.sh" active 2>/dev/null </dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        _pmw_r unreadable; echo "  could not read: the lanes (swarm-lane.sh active, $(_pmw_why "$rc" 10))"
    elif [ -n "$out" ]; then
        _pmw_r lane
        printf '%s\n' "$out" | while IFS= read -r line; do
            [ -n "$line" ] || continue
            printf '  active lane: %s (%s)\n' "$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"card":"\([^"]*\)".*/\1/p')" \
                "$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"state":"\([^"]*\)".*/\1/p')"
        done
    fi
    rc=0; out=$(cd "$root" && devloop_bounded 10 "$_pmw_dir/agent-cap.sh" show 2>/dev/null </dev/null) || rc=$?
    n=$(printf '%s\n' "$out" | sed -n 's/^agent-cap: .* live=\([0-9][0-9]*\)$/\1/p' | head -1)
    if [ "$rc" -ne 0 ] || [ -z "$n" ]; then
        _pmw_r unreadable; echo "  could not read: the spawn ledger (agent-cap.sh show, $(_pmw_why "$rc" 10))"
    elif [ "$n" -gt 0 ]; then
        _pmw_r live; echo "  live subagents in the spawn ledger: $n"
    fi
    rc=0; out=$(cd "$root" && devloop_bounded 10 "$_pmw_dir/merge-queue.sh" status 2>/dev/null </dev/null) || rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s\n' "$out" | grep -qE '^queue (empty|\(head first\):)'; then
        _pmw_r unreadable; echo "  could not read: the merge queue (merge-queue.sh status, $(_pmw_why "$rc" 10))"
    elif printf '%s\n' "$out" | grep -q '^queue (head first):'; then
        _pmw_r queue; printf '%s\n' "$out" | sed -n 's/^  \(.*\)/  merge queue: \1/p'
    fi
    # the two merge caps from the default branch's committed config, as risk-tier.sh reads them at merge time:
    # exit 0 the same tier, 1 different tiers, 2 unreadable
    rc=0; (cd "$root" && devloop_bounded 10 /bin/bash -c 'for f in config doc-only committed-config; do . "$1/../lib/$f.sh" || exit 2; done
        devloop_committed_memo_reset; t=""
        for k in unattendedCap autoMergeCap; do
            v=$(devloop_committed_config_strict "risk.$k" M) || exit 2
            case "$v" in ([hH]|[hH][iI][gG][hH]) t="${t}H" ;; ([lL]|[lL][oO][wW]) t="${t}L" ;; (*) t="${t}M" ;; esac
        done
        case "$t" in (HH|MM|LL) exit 0 ;; esac
        exit 1' _ "$_pmw_dir" >/dev/null 2>&1 </dev/null) || rc=$?
    case "$rc" in
        (0) ;;
        (1) _pmw_r caps; echo "  merge caps: risk.unattendedCap and risk.autoMergeCap resolve to different tiers, so off would move every held PR of this clone to risk.autoMergeCap" ;;
        (*) _pmw_r unreadable; echo "  could not read: the merge caps (the committed risk.unattendedCap and risk.autoMergeCap, $(_pmw_why "$rc" 10))" ;;
    esac
    echo "reasons=$_pmw_reasons"
    [ -z "$_pmw_reasons" ]
}

# _pmw_off_gate <root> -- decides an off while an on is in force (the state file's first line is on, or the armed marker
# exists). Sets _pmw_by to owner, drained, or empty (nothing in force: write as before). rc 1, with the refusal on stderr
# and one telemetry event, when neither the owner's proof nor a drained loop lets it through. When the proof cannot be
# checked at all, the refusal says why and gives the owner's own way out instead of asking for the typed command.
_pmw_off_gate() {
    local root="$1" m sf report rc
    _pmw_by=""
    sf=$(devloop_pull_mode_state_file "$root") || sf=""
    m=$(devloop_pull_mode_marker "$root") || m=""
    if [ "$(head -n 1 "$sf" 2>/dev/null | tr -d '[:space:]')" != on ] && { [ -z "$m" ] || [ ! -f "$m" ]; }; then
        return 0
    fi
    if _pmw_owner_proof; then
        _pmw_by=owner
        return 0
    fi
    rc=0; report=$(_pmw_drain "$root") || rc=$?
    _pmw_reasons=$(printf '%s\n' "$report" | sed -n 's/^reasons=//p')
    report=$(printf '%s\n' "$report" | grep -v '^reasons=' || true)
    if [ "$rc" -eq 0 ]; then
        _pmw_by=drained
        [ -z "$report" ] || printf '%s\n' "$report"
        return 0
    fi
    {
        echo "pull-mode: refused: pull mode stays on, because the loop is not drained:"
        printf '%s\n' "$report"
        if [ -z "$_pmw_unchecked" ]; then
            echo "pull-mode: the owner can type /maxine-agents:pull off to stop anyway"
        else
            echo "pull-mode: the owner's typed /maxine-agents:pull off cannot be checked here: $_pmw_unchecked."
            echo "pull-mode: the owner's own way out, from the owner's own terminal (the owner's step, never the agent's):"
            echo "  rm -f ${m:+'$m' }'$sf' && '$_pmw_dir/pull-mode.sh' off"
        fi
    } >&2
    _pmw_emit_telemetry pull_mode_off_refused "reason=$_pmw_reasons"
    return 1
}

# pull_mode_set <on|off> [--session] [--scope "<ids and epic:<name> items>"] -- write
# <repo_root>/.claude/.pull-mode (creating .claude/ if needed; --scope, on --session only,
# adds the run-scope line), emit telemetry (best-effort), print the read-back
# confirmation. rc 1 + a stderr message on an invalid mode or an unwritable
# state file -- this is a deliberate, explicit action; a silent no-op on
# failure would leave the caller believing a toggle happened that didn't.
pull_mode_set() {
    local mode="${1:-}" root state_file was="" sid scope="" marker="" line4="" run_scope="" has_rs="" turn_line="" gate=0
    _pmw_by=""
    case "$mode" in
        on|off) ;;
        *) echo "pull-mode: invalid mode '$mode' (on|off)" >&2; return 1 ;;
    esac
    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            ('') shift ;;
            (--session)
                if [ "$mode" != on ]; then echo "pull-mode: --session applies only to on" >&2; return 1; fi
                scope="scope: session"; shift ;;
            (--scope)
                [ $# -ge 2 ] || { echo "pull-mode: --scope needs its items" >&2; return 1; }
                run_scope="$2"; has_rs=1; shift 2 ;;
            (*) echo "pull-mode: unknown option '$1'" >&2; return 1 ;;
        esac
    done
    if [ -n "$has_rs" ]; then
        if [ "$mode" != on ] || [ -z "$scope" ]; then echo "pull-mode: --scope applies only to on --session" >&2; return 1; fi
        if ! devloop_pull_mode_scope_valid "$run_scope"; then
            echo "pull-mode: --scope '$run_scope' refused: give card ids (LOOP7) and epic:<name> items, space-separated" >&2
            return 1
        fi
        run_scope="run-scope: $(printf '%s\n' "$run_scope" | tr -s ' \t\n' '   ' | sed 's/^ //; s/ $//')"
    fi

    root=$(_devloop_repo_root 2>/dev/null)
    if [ -z "$root" ]; then
        echo "pull-mode: could not resolve the repo root" >&2
        return 1
    fi

    state_file=$(devloop_pull_mode_state_file "$root") || {
        echo "pull-mode: could not resolve the state file path" >&2
        return 1
    }
    if ! mkdir -p "$(dirname "$state_file")" 2>/dev/null; then
        echo "pull-mode: could not create $(dirname "$state_file")" >&2
        return 1
    fi
    if [ -n "$scope" ] && [ "$(head -n 1 "$state_file" 2>/dev/null | tr -d '[:space:]')" = on ] \
        && ! sed -n '2,4p' "$state_file" 2>/dev/null | grep -qx 'scope: session'; then
        echo "pull-mode: already on for every session; left machine-wide"
        [ -z "$has_rs" ] || echo "pull-mode: the run scope was not recorded: a machine-wide on has no scope (every ready card counts)"
        marker=$(devloop_pull_mode_marker "$root") || marker=""
        [ -n "$marker" ] && [ -f "$marker" ] || _pmw_arm "$state_file" "$marker"
        return 0
    fi
    if [ "$mode" = on ] && [ "$(head -n 1 "$state_file" 2>/dev/null | tr -d '[:space:]')" = off ]; then
        sid=$(_pmw_field session "$root")
        if [ "$sid" = unknown ] || [ "$sid" != "$(_pmw_self)" ]; then was="session $sid at $(_pmw_field at "$root")"; fi
    fi
    if [ "$mode" = off ]; then
        _pmw_off_gate "$root" || return 1
        [ -z "$_pmw_by" ] || line4="by: $_pmw_by"
    fi
    marker=$(devloop_pull_mode_marker "$root") || marker=""
    if [ -n "$scope" ]; then
        _pmw_scope_gate "$state_file" "$marker" "${run_scope#run-scope: }" || gate=$?
        [ "$gate" -ne 1 ] || return 1
        [ "$gate" -ne 2 ] || run_scope=""
        [ -z "$_pmw_turn" ] || turn_line="scope-turn: $_pmw_turn"
    fi
    if ! printf '%s\nsession: %s\nat: %s\n%s' "$mode" "$(_pmw_self)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "${scope:+$scope
}${line4:+$line4
}${run_scope:+$run_scope
}${turn_line:+$turn_line
}" > "$state_file" 2>/dev/null; then
        echo "pull-mode: could not write $state_file" >&2
        return 1
    fi
    if [ -n "$scope" ] && [ "$(_pmw_self)" = unknown ]; then
        echo "pull-mode: no session id in the environment, so this on applies to no session" >&2
    fi
    if [ "$mode" = on ]; then
        _pmw_arm "$state_file" "$marker"
    elif [ -n "$marker" ] && [ -n "$line4" ]; then
        _pmw_disarm "$state_file" "$marker"
    fi

    _pmw_emit_telemetry pull_mode "value=$mode" ${_pmw_by:+"by=$_pmw_by"}
    _pmw_report "$root"
    if [ -n "$was" ]; then echo "pull-mode: replaced the off set by $was"; fi
    if [ "$mode" = off ]; then
        _pmw_final_sweep "$root" || return 1
    fi
    [ "$gate" -ne 2 ] || return 1
    return 0
}

# _pmw_arm <state file> <marker or empty> -- copy the on into the armed marker; with no marker path (no .git directory at
# the repo root) or a failed copy, say once that a hand-written off would be trusted
_pmw_arm() {
    if [ -n "$2" ] && { mkdir -p "$(dirname "$2")" && cp "$1" "$2"; } 2>/dev/null; then return 0; fi
    echo "pull-mode: cannot arm the marker ${2:-(no .git directory at the repo root)}, so a hand-written off would be trusted" >&2
}

# _pmw_disarm <state file> <marker> -- remove the marker after a proven off, unless the state file says on again
_pmw_disarm() {
    [ "$(head -n 1 "$1" 2>/dev/null | tr -d '[:space:]')" = on ] || rm -f "$2" 2>/dev/null || true
}

# _pmw_final_sweep <root> -- "Stop pulling" is how an owner parks a session, so
# turning pull-mode OFF publishes every worktree branch holding work this session made
# (branch-push.sh final --worktrees: plain push, never the default/protected branch, never
# forced, branchPush.localOnly respected) and says what it did. rc 1 (the toggle itself
# already took) when something could not be pushed: the caller must not tell the owner the
# session is safe to exit. A clone with no remote has nothing to publish and stays quiet.
_pmw_final_sweep() {
    local rc=0
    # shellcheck source=/dev/null
    . "$_pmw_dir/../lib/final-push.sh" 2>/dev/null || return 0
    # shellcheck disable=SC2034 # read by lib/final-push.sh
    MAXINE_AGENTS_FINAL_DIR="$1"
    devloop_final_push || rc=$?
    [ -n "$MAXINE_AGENTS_FINAL_OUT" ] && printf '%s\n' "$MAXINE_AGENTS_FINAL_OUT"
    if [ "$rc" -ne 0 ]; then
        echo "pull-mode: pull-mode is OFF, but work is not on the remote yet (see refused: above); do not treat the session as safe to exit" >&2
        return 1
    fi
    return 0
}

# pull_mode_status [<repo_root>] -- read-only report; see _pmw_report.
pull_mode_status() {
    _pmw_report "${1:-}"
    return 0
}

# CLI dispatch -- only when executed directly, never when sourced.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    set -eu
    _cmd="${1:-}"; shift || true
    case "$_cmd" in
        on)     pull_mode_set on "$@" ;;
        off)    pull_mode_set off "$@" ;;
        status) pull_mode_status "${1:-}" ;;
        *) echo "usage: pull-mode.sh {on [--session [--scope \"<ids and epic:<name>>\"]]|off|status}" >&2; exit 2 ;;
    esac
fi
