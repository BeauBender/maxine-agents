#!/bin/bash
# scripts/pull-mode.sh -- pull-mode toggle helper, the mechanical write side behind /maxine-agents:pull.
#   scripts/pull-mode.sh on       write "on"  as .claude/.pull-mode's first line (every session on the machine)
#   scripts/pull-mode.sh on --session   the same, plus `scope: session`: on only for this session (the loops' form)
#   scripts/pull-mode.sh off      write "off" as .claude/.pull-mode's first line
#   scripts/pull-mode.sh status   print the EFFECTIVE mode + which source won + who set it (read-only)
# Lines 2 and 3 of the state file are `session: <id>` and `at: <UTC time>` (4 is the scope line). A session with no id in its environment
# is `unknown` (the clone's nonce is shared by every session), as is an old one-word file; `on` replacing an `off`
# another session set says so. `status` shares its resolution logic with the Stop hook (hooks/check-still-actionable.sh)
# via lib/pull-mode.sh (state file -> pullMode.default -> "off"). Does NOT gate on devloop_enabled: it is always
# invoked explicitly, never an ambient hook.
# SOURCED for its functions, or run as a thin CLI (dispatch block at the bottom). bash-3.2-safe. No file-scope
# `set -e`/`set -u` (either would leak into the caller's shell); the CLI dispatch block opts into `set -eu` itself.

_pmw_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_pmw_dir/../lib/config.sh"          # _devloop_repo_root, devloop_config
# shellcheck source=/dev/null
. "$_pmw_dir/../lib/pull-mode.sh"       # devloop_pull_mode_effective (shared with the Stop hook)

# shellcheck source=/dev/null
. "$_pmw_dir/../lib/session-id.sh"      # devloop_session_id, devloop_session_id_explicit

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

# _pmw_emit_telemetry <on|off> -- best-effort loop-telemetry emit
# (scripts/loop-telemetry.sh); NEVER fails the caller. Degrades to a silent
# no-op if the helper hasn't shipped in a given install (mirrors
# hooks/emit-loop-telemetry.sh's own existence-check idiom).
_pmw_emit_telemetry() {
    local mode="$1" helper="$_pmw_dir/loop-telemetry.sh"
    [ -f "$helper" ] || return 0
    # shellcheck source=/dev/null
    . "$helper" 2>/dev/null || return 0
    emit pull_mode "value=$mode" 2>/dev/null || true
    return 0
}

# pull_mode_set <on|off> [--session] -- write <repo_root>/.claude/.pull-mode (creating
# .claude/ if needed), emit telemetry (best-effort), print the read-back
# confirmation. rc 1 + a stderr message on an invalid mode or an unwritable
# state file -- this is a deliberate, explicit action; a silent no-op on
# failure would leave the caller believing a toggle happened that didn't.
pull_mode_set() {
    local mode="${1:-}" root state_file was="" sid scope=""
    case "$mode" in
        on|off) ;;
        *) echo "pull-mode: invalid mode '$mode' (on|off)" >&2; return 1 ;;
    esac
    case "${2:-}" in
        ('') ;;
        (--session)
            if [ "$mode" != on ]; then echo "pull-mode: --session applies only to on" >&2; return 1; fi
            scope="scope: session" ;;
        (*) echo "pull-mode: unknown option '$2'" >&2; return 1 ;;
    esac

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
        return 0
    fi
    if [ "$mode" = on ] && [ "$(head -n 1 "$state_file" 2>/dev/null | tr -d '[:space:]')" = off ]; then
        sid=$(_pmw_field session "$root")
        if [ "$sid" = unknown ] || [ "$sid" != "$(_pmw_self)" ]; then was="session $sid at $(_pmw_field at "$root")"; fi
    fi
    if ! printf '%s\nsession: %s\nat: %s\n%s' "$mode" "$(_pmw_self)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "${scope:+$scope
}" > "$state_file" 2>/dev/null; then
        echo "pull-mode: could not write $state_file" >&2
        return 1
    fi
    if [ -n "$scope" ] && [ "$(_pmw_self)" = unknown ]; then
        echo "pull-mode: no session id in the environment, so this on applies to no session" >&2
    fi

    _pmw_emit_telemetry "$mode"
    _pmw_report "$root"
    if [ -n "$was" ]; then echo "pull-mode: replaced the off set by $was"; fi
    if [ "$mode" = off ]; then
        _pmw_final_sweep "$root" || return 1
    fi
    return 0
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
        on)     pull_mode_set on "${1:-}" ;;
        off)    pull_mode_set off "${1:-}" ;;
        status) pull_mode_status "${1:-}" ;;
        *) echo "usage: pull-mode.sh {on [--session]|off|status}" >&2; exit 2 ;;
    esac
fi
