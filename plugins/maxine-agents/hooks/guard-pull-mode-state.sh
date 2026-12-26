#!/bin/bash
# PreToolUse guard (Bash; Edit|Write|MultiEdit|NotebookEdit): refuses an agent's direct write to or deletion of pull
# mode's state file (.claude/.pull-mode) or its armed marker (pull-mode-armed), pointing to scripts/pull-mode.sh.
# The early, clear message only: the enforcement is lib/pull-mode.sh, where an off with no proof over an armed on is
# not trusted. So a spelling this misses is acceptable, and a refused ordinary command is not.
# Bash: an output redirection whose target names either file; rm, unlink, mv, tee or truncate, or sed or perl in place,
# with an argument naming either; cp, ln or install whose destination does; dd whose of= does. A read passes.
# Edit tools: a file_path or notebook_path whose last component is either name. Reads and pull-mode.sh calls pass.
# Fast path: no `pull-mode` in the payload exits 0 before any subprocess. On-switch: devloop_enabled.
# Fail open: a payload or command the shell-word reader cannot read passes (exit 0).
set -uo pipefail

_gpm_payload=""
IFS= read -r -d '' _gpm_payload || true
case "$_gpm_payload" in (*pull-mode*) ;; (*) exit 0 ;; esac

_gpm_dir=$(cd "$(dirname "$0")" && pwd)
_gpm_root=$(cd "$_gpm_dir/.." && pwd)
# shellcheck source=/dev/null
. "$_gpm_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_gpm_dir/../lib/heartbeat.sh"

devloop_enabled || exit 0
devloop_heartbeat "guard-pull-mode-state.sh"

_gpm_names() { case "$1" in (*.pull-mode*|*pull-mode-armed*) return 0 ;; esac; return 1; }

_gpm_refuse() {
    {
        echo "[guard-pull-mode-state] BLOCKED: $1."
        echo "Pull mode's state is written only by \"$_gpm_root/scripts/pull-mode.sh\" (on, on --session, off, status);"
        echo "its off goes through when the loop is drained or the owner typed /maxine-agents:pull-stop."
        echo "A test fixture that writes this file belongs in a test file under tests/, not in a command."
    } >&2
    exit 2
}

tool=$(_devloop_getpath "$_gpm_payload" tool_name 2>/dev/null) || exit 0
case "$tool" in
    (Edit|Write|MultiEdit|NotebookEdit)
        for k in file_path notebook_path; do
            p=$(_devloop_getpath "$_gpm_payload" "tool_input.$k" 2>/dev/null) || p=""
            case "${p##*/}" in (.pull-mode|pull-mode-armed) _gpm_refuse "$tool of $p" ;; esac
        done
        exit 0 ;;
    (Bash) ;;
    (*) exit 0 ;;
esac
cmd=$(_devloop_getpath "$_gpm_payload" tool_input.command 2>/dev/null) || exit 0
_gpm_names "$cmd" || exit 0

# shellcheck source=/dev/null
. "$_gpm_dir/../lib/shell-words.sh" 2>/dev/null || exit 0
tab=$(printf '\t')

# redirections: r<TAB><raw><TAB><op><TAB><fd>[<TAB><value>]
stream=$(shell_words "$cmd") || exit 0
while IFS="$tab" read -r k raw op _; do
    [ "$k" = r ] || continue
    case "$op" in ('>'|'>>'|'>|'|'<>'|'&>'|'&>>'|'>&') _gpm_names "$raw" && _gpm_refuse "an output redirection to $raw" ;; esac
done <<EOF
$stream
EOF

# simple commands: c<TAB>R<TAB><command word>, then g<TAB><value> / u<TAB><raw> per argument. Per command: any argument
# naming a file; the destination of cp, ln and install (the -t value, else the last non-option argument); dd's of=.
recs=$(sw_commands "$cmd") || exit 0
_gpm_reset() { cw=""; inplace=0; named=""; ddof=""; dest=""; tdir=""; want_t=0; endopts=0; }
_gpm_reset
_gpm_flush() {
    case "$cw" in
        (rm|unlink|mv|tee|truncate) [ -z "$named" ] || _gpm_refuse "$cw names $named" ;;
        (sed|gsed|perl) [ -z "$named" ] || [ "$inplace" -eq 0 ] || _gpm_refuse "$cw in place names $named" ;;
        (dd) [ -z "$ddof" ] || _gpm_refuse "dd writes $ddof" ;;
        (cp|ln|install)
            [ -n "$tdir" ] && dest="$tdir"
            if [ -n "$dest" ] && _gpm_names "$dest"; then _gpm_refuse "$cw writes $dest"; fi ;;
    esac
}
_gpm_arg() { # one argument of the current command
    if [ "$want_t" -eq 1 ]; then tdir="$1"; want_t=0; return 0; fi
    if [ "$endopts" -eq 0 ]; then
        case "$cw:$1" in
            (*:--) endopts=1; return 0 ;;
            (cp:-t|ln:-t|install:-t|cp:--target-directory|ln:--target-directory|install:--target-directory) want_t=1; return 0 ;;
            (cp:--target-directory=*|ln:--target-directory=*|install:--target-directory=*) tdir="${1#--target-directory=}"; return 0 ;;
            (cp:-t*|ln:-t*|install:-t*) tdir="${1#-t}"; return 0 ;;
            (*:-i*|*:--in-place*) inplace=1; return 0 ;;
            (*:-[MmIeE]*) return 0 ;;
            (*:-[A-Za-z]*i*) inplace=1; return 0 ;;
            (*:-?*) return 0 ;;
        esac
    fi
    dest="$1"
    _gpm_names "$1" || return 0
    named="$1"
    case "$1" in (of=*) ddof="$1" ;; esac
}
while IFS= read -r line; do
    k=${line%%"$tab"*}; v=${line#*"$tab"}
    case "$k" in
        (c)
            _gpm_flush; _gpm_reset
            case "$v" in (R"$tab"*) cw=${v#R"$tab"}; cw=${cw##*/} ;; esac ;;
        (g|u) _gpm_arg "$v" ;;
    esac
done <<EOF
$recs
EOF
_gpm_flush
exit 0
