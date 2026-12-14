# shellcheck shell=bash
# lib/home-dir.sh -- the machine-wide home folder (redaction terms, repos.list, machine token).
# SOURCED, not executed; bash 3.2 safe.
# devloop_home_dir prints, first match wins: an absolute MAXINE_AGENTS_HOME_DIR; ~/.claude/maxine-agents
# when the old ~/.claude/dev-loop is absent or resolves to that same folder (the migrated state); else, while
# the old path is a directory or a link to one (one stderr note per process), the old folder, except that
# when the new folder is also a directory and only the new one holds redact-extras.txt or repos.list the new
# one wins. A machine updated before it is migrated keeps its terms, repositories and identity, and every
# writer uses this path too, so a write never splits the state. A caller that resolves inside $( ) uses
# devloop_home_dir_into so the parent also learns the note was printed.
devloop_home_dir() {
    case "${MAXINE_AGENTS_HOME_DIR:-}" in (/*) printf '%s' "$MAXINE_AGENTS_HOME_DIR"; return 0 ;; esac
    local new="${HOME:-}/.claude/maxine-agents" old="${HOME:-}/.claude/dev-loop" po pn
    if [ -d "$old" ]; then
        po=$(cd -P "$old" 2>/dev/null && pwd -P); pn=$(cd -P "$new" 2>/dev/null && pwd -P)
        if [ -n "$po" ] && [ "$po" = "$pn" ]; then printf '%s' "$new"; return 0; fi
        if [ -d "$new" ] && [ ! -f "$old/redact-extras.txt" ] && [ ! -f "$old/repos.list" ] \
            && { [ -f "$new/redact-extras.txt" ] || [ -f "$new/repos.list" ]; }; then
            printf '%s' "$new"
        else
            if [ "${_MAXINE_AGENTS_OLD_HOME_NOTED:-}" != "1" ]; then
                _MAXINE_AGENTS_OLD_HOME_NOTED=1; export _MAXINE_AGENTS_OLD_HOME_NOTED
                echo "maxine-agents: reading the old ~/.claude/dev-loop; move ~/.claude/dev-loop to ~/.claude/maxine-agents (or run this repository's migration script if you have it)" >&2
            fi
            printf '%s' "$old"
        fi
        return 0
    fi
    printf '%s' "$new"
}
# devloop_home_dir_into <var> -- set <var> to the home folder; when the old folder was returned, mark the note
# printed in this shell (the note itself was printed inside the $( ))
devloop_home_dir_into() {
    local _h
    _h=$(devloop_home_dir)
    case "$_h" in
        ("${HOME:-}/.claude/dev-loop") _MAXINE_AGENTS_OLD_HOME_NOTED=1; export _MAXINE_AGENTS_OLD_HOME_NOTED ;;
    esac
    printf -v "$1" '%s' "$_h"
}
