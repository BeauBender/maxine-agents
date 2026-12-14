#!/bin/bash
# hooks/context-guard.sh -- the main-session context guard. A session that reads big files and logs
# straight into its own context gets slower and loses older material at compaction, so this hook refuses
# such a read BEFORE it runs and says what to do instead: give it to an Explore agent (a conclusion) or
# read a line range (the lines to edit). One script, three entry points (the first argument), each
# registered in hooks.json:
#   pre      PreToolUse: Read, Bash   judge the read; keep the running total
#   session  SessionStart: compact|clear   reset the running total (the context was emptied)
#   stop     Stop                     print the volume once per threshold crossing
# Main thread only: a subagent payload carries a non-empty "agent_id" (the signal agent-spawn-ledger.sh
# keys on), and every call with one exits 0 on its first lines, before any lib is sourced: gating
# Explore's own reads would break the delegation this hook asks for. bash-3.2-safe; no process
# substitution; the payload and the command are parsed, never evaluated. Rules: the block after `set`.
set -uo pipefail

# What is judged (knobs: contextGuard.*, docs/config-spec.md; detail: docs/context-guard.md):
#   - a ranged read (Read with `limit`, `head -n`, `tail -n`, `sed -n 'a,bp'`) of at most rangeMaxLines
#     lines is ALWAYS allowed, and a ranged Read satisfies the harness's "read before edit" rule, so
#     editing still works;
#   - any other read is refused when the path matches contextGuard.logGlobs (log, telemetry, transcript or
#     task-output shaped, at any size), when the file is over readMaxKB, or when the session's running
#     total has reached sessionBudgetKB (from then on only ranged reads pass).
#   - mode: off (the hook is silent), advisory (default: nothing is refused; the note that would be the
#     refusal goes to the model as additionalContext and the Stop notice prints), enforce (the read is
#     refused: exit 2, the reason on stderr).
# Shell reads: the same rule for the simple single-command forms of cat, less, more (whole file), head,
# tail (first or last lines; -n N, -nN, -N) and sed -n 'N,Mp'. A command this hand-parser cannot follow is
# ALLOWED, never refused. Shapes it does not see: a pipe, a redirect, `;` `&&` `||`, a command or variable
# substitution, a glob, `~`, a quoted path with a space, more than one file, any option it does not list
# (tail -f, cat -n, head -c), awk/grep/perl/python/xargs/find reading files, a leading `cd`, env/sudo/time
# wrappers and a here-document. It reads the text; it never runs it.
# Fail open: a payload that cannot be parsed, a tool it does not recognise, a path that is not a readable
# regular file, a size that cannot be read, a missing state directory: the read is allowed and one line
# goes to .claude/.context-guard.log (gitignored). Nothing here can block a session except the one explicit
# refusal. Missing jq changes nothing: config and payload reads fall back to the awk parser (lib/config.sh).
# The total: bytes the main thread reads directly, counted when the read is allowed (a whole read counts
# the file size, a ranged one the bytes of its lines, measured over at most lines x 4096 bytes), kept per
# session in <git-common-dir>/maxine-agents/context-guard/<session>: one appended line per read, summed when
# read (an append is atomic, so parallel Reads lose nothing); the level the Stop notice last printed is
# <session>.level. Subagent reads are not counted. It resets at SessionStart with source compact or clear.
# Files of sessions untouched for 7 days are removed. Image files, and a PDF read with `pages`, are neither
# judged nor counted (offset and limit do not apply to them). The Stop notice is a systemMessage: it is
# shown to the owner, not to the model.
# Telemetry (scripts/loop-telemetry.sh): read_denied (tool, reason, kb, mode; also written in advisory
# mode, where the read went ahead) and read_allowed_ranged (tool, kb).

_cg_kind="${1:-}"
_cg_payload=$(cat 2>/dev/null | tr -d '\0' 2>/dev/null) || _cg_payload=""

# Subagent (any call carrying a non-empty agent_id): never gated, never counted.
case "$_cg_payload" in
    *'"agent_id":"'[!\"]*|*'"agent_id": "'[!\"]*|*'"agentId":"'[!\"]*|*'"agentId": "'[!\"]*) exit 0 ;;
esac
[ -n "$_cg_payload" ] || exit 0

# Cheap prefilter for the hot path: a PreToolUse call that is neither a Read nor a Bash command
# naming one of the shell readers exits before any lib is sourced.
if [ "$_cg_kind" = "pre" ]; then
    case "$_cg_payload" in
        *'"tool_name":"Read"'*|*'"tool_name": "Read"'*) ;;
        *'"tool_name":"Bash"'*|*'"tool_name": "Bash"'*)
            _cg_w=$(printf '%s' "$_cg_payload" | sed -n 's/.*"command"[[:space:]]*:[[:space:]]*"[[:space:]]*\([a-z]*\)[[:space:]].*/\1/p' 2>/dev/null | head -n 1)
            case "$_cg_w" in
                cat|head|tail|sed|less|more) ;;
                *) exit 0 ;;
            esac ;;
        *) exit 0 ;;
    esac
fi

_cg_dir=$(cd "$(dirname "$0")" && pwd) || exit 0
# shellcheck source=/dev/null
. "$_cg_dir/../lib/config.sh" 2>/dev/null || exit 0
# shellcheck source=/dev/null
. "$_cg_dir/../lib/heartbeat.sh" 2>/dev/null || true
# shellcheck source=/dev/null
. "$_cg_dir/../lib/hook-advise.sh" 2>/dev/null || true
# shellcheck source=/dev/null
. "$_cg_dir/../lib/session-id.sh" 2>/dev/null || true

devloop_enabled || exit 0

# One read of the whole contextGuard object (the repo's, else the plugin default); a key the repo's
# object leaves out takes the fallback below, which mirrors defaults.json (tests/check-context-guard.sh
# keeps them equal). A MAXINE_AGENTS_CONTEXTGUARD_<KEY> environment variable wins, as for devloop_config.
# devloop-config-key: contextGuard
_cg_obj=$(devloop_config contextGuard 2>/dev/null | tr '\n' ' ') || _cg_obj=""
_cg_get() { # _cg_get <key> <fallback>
    local ev v
    ev="MAXINE_AGENTS_CONTEXTGUARD_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
    v="${!ev:-}"
    if [ -z "$v" ] && [ -z "$_cg_obj" ]; then
        v=$(devloop_config "contextGuard.$1" 2>/dev/null) || v=""      # no jq: the awk reader has no objects
    elif [ -z "$v" ]; then
        v=$(printf '%s' "$_cg_obj" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\{0,1\}\([^", }]*\)"\{0,1\}.*/\1/p' 2>/dev/null | head -n 1)
    fi
    [ -n "$v" ] || v="$2"
    printf '%s' "$v"
}
_cg_mode=$(_cg_get mode advisory)
case "$_cg_mode" in
    off) exit 0 ;;
    advisory|enforce) ;;
    *) _cg_mode=advisory ;;
esac
devloop_heartbeat "context-guard.sh" 2>/dev/null || true

_cg_root=$(_devloop_repo_root 2>/dev/null) || _cg_root=""

_cg_log() { # _cg_log <what>  -- one line, best effort, bounded
    [ -n "$_cg_root" ] || return 0
    local f="$_cg_root/.claude/.context-guard.log" n
    mkdir -p "$_cg_root/.claude" 2>/dev/null || return 0
    [ ! -L "$f" ] || return 0                      # never follow a link
    if [ -e "$f" ] && [ ! -f "$f" ]; then return 0; fi
    n=$(wc -c < "$f" 2>/dev/null) || n=0
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -lt 65536 ] || return 0
    printf '%s %s\n' "$(date -u +%FT%TZ 2>/dev/null)" "$1" >> "$f" 2>/dev/null || true
    return 0
}

_cg_num() { # _cg_num <value> <default> -- a positive integer, else the default
    case "${1:-}" in
        ''|*[!0-9]*|0) printf '%s' "$2" ;;
        *) printf '%s' "$1" ;;
    esac
}

_cg_sid() {
    local s
    s=$(printf '%s' "$_cg_payload" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9._-]*\)".*/\1/p' 2>/dev/null | head -n 1)
    [ -n "$s" ] || s=$(devloop_session_id 2>/dev/null) || s=""
    s=$(printf '%s' "$s" | tr -c 'A-Za-z0-9._-' '_' 2>/dev/null)
    case "$s" in .*) s="" ;; esac                  # not ., .. or a dotfile name
    printf '%s' "$s"
}

# _cg_state_file -- the per-session counter path, "" when there is nowhere to keep one.
_cg_state_file() {
    local sid gc
    sid=$(_cg_sid)
    [ -n "$sid" ] || return 1
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
    [ -d "$gc" ] || return 1
    gc=$(cd "$gc" 2>/dev/null && pwd) || return 1
    mkdir -p "$gc/maxine-agents/context-guard" 2>/dev/null || return 1
    if [ ! -f "$gc/maxine-agents/context-guard/$sid" ]; then
        # a new session: drop the files of sessions untouched for a week
        find "$gc/maxine-agents/context-guard" -type f -mtime +7 -exec rm -f {} + >/dev/null 2>&1 || true
    fi
    printf '%s/maxine-agents/context-guard/%s' "$gc" "$sid"
}

# _cg_state_read <file> -- sets _cg_bytes (the sum of the appended lines) and _cg_level
_cg_state_read() {
    _cg_bytes=0; _cg_level=0
    if [ -f "$1" ]; then
        _cg_bytes=$(awk '{ s += $1 } END { printf "%.0f", s }' "$1" 2>/dev/null) || _cg_bytes=0
        case "$_cg_bytes" in ''|*[!0-9]*) _cg_bytes=0 ;; esac
    fi
    local l
    l=$(head -n 1 "$1.level" 2>/dev/null) || l=""
    case "$l" in ''|*[!0-9]*) ;; *) _cg_level=$l ;; esac
}

# _cg_state_add <file> <bytes> -- one appended line: atomic, so parallel Reads lose nothing
_cg_state_add() {
    printf '%s\n' "$2" >> "$1" 2>/dev/null || true
    return 0
}

_cg_state_level() { # _cg_state_level <file> <level>
    printf '%s\n' "$2" > "$1.level" 2>/dev/null || true
    return 0
}

_cg_state_reset() {
    : > "$1" 2>/dev/null || true
    printf '0\n' > "$1.level" 2>/dev/null || true
    return 0
}

# _cg_human <bytes> -- "340 KB" or "9.8 MB"
_cg_human() {
    awk -v b="$1" 'BEGIN { if (b >= 1048576) printf "%.1f MB", b / 1048576; else printf "%d KB", (b + 1023) / 1024 }' 2>/dev/null || printf '%s bytes' "$1"
}

# --- SessionStart: the context was emptied, so the total starts again ---------------------------
if [ "$_cg_kind" = "session" ]; then
    _cg_src=$(_devloop_getpath "$_cg_payload" source 2>/dev/null) || _cg_src=""
    case "$_cg_src" in
        compact|clear) ;;
        *) exit 0 ;;
    esac
    _cg_sf=$(_cg_state_file) || exit 0
    _cg_state_reset "$_cg_sf"
    exit 0
fi

# --- Stop: print the volume once per threshold crossing ----------------------------------------
if [ "$_cg_kind" = "stop" ]; then
    case "$_cg_payload" in *'"stop_hook_active":true'*|*'"stop_hook_active": true'*) exit 0 ;; esac
    _cg_sf=$(_cg_state_file) || exit 0
    _cg_state_read "$_cg_sf"
    _cg_step=$(_cg_num "$(_cg_get adviceStepKB 1024)" 1024)
    _cg_now=$((_cg_bytes / 1024 / _cg_step))
    [ "$_cg_now" -gt "$_cg_level" ] || exit 0
    _cg_state_level "$_cg_sf" "$_cg_now"
    _cg_msg="This session has read about $(_cg_human "$_cg_bytes") of files directly since its last compaction. Reads made only to reach a conclusion (logs, surveys of many files) are cheaper through an Explore agent; you can ask Claude to use one."
    printf '{"systemMessage":"%s"}\n' "$(_hook_advise_escape "$_cg_msg")"
    exit 0
fi

[ "$_cg_kind" = "pre" ] || exit 0

# --- PreToolUse: Read and Bash ------------------------------------------------------------------
_cg_tool=$(_devloop_getpath "$_cg_payload" tool_name 2>/dev/null) || _cg_tool=""
_cg_cwd=$(_devloop_getpath "$_cg_payload" cwd 2>/dev/null) || _cg_cwd=""
[ -n "$_cg_cwd" ] || _cg_cwd=$(pwd)

_cg_path=""; _cg_off=1; _cg_lines=""   # _cg_lines empty = a whole read

case "$_cg_tool" in
    Read)
        _cg_path=$(_devloop_getpath "$_cg_payload" tool_input.file_path 2>/dev/null) || _cg_path=""
        _cg_o=$(_devloop_getpath "$_cg_payload" tool_input.offset 2>/dev/null) || _cg_o=""
        _cg_l=$(_devloop_getpath "$_cg_payload" tool_input.limit 2>/dev/null) || _cg_l=""
        case "$_cg_o" in ''|*[!0-9]*|0) ;; *) _cg_off=$_cg_o ;; esac
        case "$_cg_l" in ''|*[!0-9]*|0) ;; *) _cg_lines=$_cg_l ;; esac
        if [ -z "$_cg_path" ]; then
            _cg_log "allowed: Read payload without a file_path (could not parse)"
            exit 0
        fi
        ;;
    Bash)
        _cg_cmd=$(_devloop_getpath "$_cg_payload" tool_input.command 2>/dev/null) || _cg_cmd=""
        [ -n "$_cg_cmd" ] || exit 0
        [ "${#_cg_cmd}" -le 2048 ] || exit 0
        # Any shape this parser does not follow is allowed.
        case "$_cg_cmd" in
            *'|'*|*'&'*|*';'*|*'<'*|*'>'*|*'$'*|*'`'*|*'('*|*')'*|*'\'*|*'{'*|*'}'*|*'*'*|*'?'*|*'['*|*'~'*|*'!'*|*'#'*) exit 0 ;;
        esac
        case "$_cg_cmd" in *'
'*) exit 0 ;; esac
        set -f
        # shellcheck disable=SC2086
        set -- $_cg_cmd
        set +f
        _cg_c="${1:-}"; [ $# -gt 0 ] && shift
        _cg_n=""; _cg_f=""; _cg_script=""; _cg_bad=0
        case "$_cg_c" in
            cat|less|more)
                [ $# -eq 1 ] || exit 0
                _cg_f="$1"
                ;;
            head|tail)
                _cg_n=10
                while [ $# -gt 0 ]; do
                    case "$1" in
                        -n) [ $# -ge 2 ] || { _cg_bad=1; break; }; _cg_n="$2"; shift 2 ;;
                        -n[0-9]*) _cg_n="${1#-n}"; shift ;;
                        -[0-9]*) _cg_n="${1#-}"; shift ;;
                        -*|+*) _cg_bad=1; break ;;
                        *) [ -z "$_cg_f" ] || { _cg_bad=1; break; }; _cg_f="$1"; shift ;;
                    esac
                done
                [ "$_cg_bad" -eq 0 ] || exit 0
                case "$_cg_n" in ''|*[!0-9]*|0) exit 0 ;; esac
                [ -n "$_cg_f" ] || exit 0
                # shellcheck disable=SC2209 # tail is a word value here, not the command
                if [ "$_cg_c" = "head" ]; then _cg_lines=$_cg_n; else _cg_lines=$_cg_n; _cg_off=tail; fi
                ;;
            sed)
                [ $# -eq 3 ] && [ "$1" = "-n" ] || exit 0
                _cg_script="$2"; _cg_f="$3"
                case "$_cg_script" in
                    \'*\'|\"*\") _cg_script="${_cg_script#?}"; _cg_script="${_cg_script%?}" ;;
                esac
                case "$_cg_script" in
                    [0-9]*,[0-9]*p) _cg_a="${_cg_script%%,*}"; _cg_b="${_cg_script#*,}"; _cg_b="${_cg_b%p}" ;;
                    [0-9]*p) _cg_a="${_cg_script%p}"; _cg_b="$_cg_a" ;;
                    *) exit 0 ;;
                esac
                case "$_cg_a$_cg_b" in ''|*[!0-9]*) exit 0 ;; esac
                [ "$_cg_a" -ge 1 ] && [ "$_cg_b" -ge "$_cg_a" ] || exit 0
                _cg_off=$_cg_a; _cg_lines=$((_cg_b - _cg_a + 1))
                ;;
            *) exit 0 ;;
        esac
        case "$_cg_f" in
            \'*\'|\"*\") _cg_f="${_cg_f#?}"; _cg_f="${_cg_f%?}" ;;
        esac
        case "$_cg_f" in ''|-*|*\'*|*\"*) exit 0 ;; esac
        _cg_path="$_cg_f"
        ;;
    *) exit 0 ;;
esac

case "$_cg_path" in
    /*) ;;
    *) _cg_path="$_cg_cwd/$_cg_path" ;;
esac

# Images, and a PDF read by page, are not text: offset and limit do not apply, so they are neither
# judged nor counted.
if [ "$_cg_tool" = "Read" ]; then
    _cg_ext=$(printf '%s' "$_cg_path" | tr '[:upper:]' '[:lower:]')
    case "$_cg_ext" in
        *.png|*.jpg|*.jpeg|*.gif|*.webp|*.bmp|*.ico|*.heic|*.tif|*.tiff) exit 0 ;;
        *.pdf)
            _cg_pg=$(_devloop_getpath "$_cg_payload" tool_input.pages 2>/dev/null) || _cg_pg=""
            [ -z "$_cg_pg" ] || exit 0 ;;
    esac
fi

# The file must be a readable regular file with a size we can read; else the read is allowed.
if [ ! -f "$_cg_path" ] || [ ! -r "$_cg_path" ]; then
    _cg_log "allowed: $_cg_tool target is not a readable regular file: $_cg_path"
    exit 0
fi
_cg_size=$(wc -c < "$_cg_path" 2>/dev/null) || _cg_size=""
_cg_size=$(printf '%s' "$_cg_size" | tr -d ' ')
case "$_cg_size" in
    ''|*[!0-9]*)
        _cg_log "allowed: could not read the size of $_cg_path"
        exit 0 ;;
esac

_cg_readmax=$(_cg_num "$(_cg_get readMaxKB 64)" 64)
_cg_rangemax=$(_cg_num "$(_cg_get rangeMaxLines 500)" 500)
_cg_budget=$(_cg_num "$(_cg_get sessionBudgetKB 2048)" 2048)

_cg_sf=$(_cg_state_file) || _cg_sf=""
_cg_bytes=0; _cg_level=0
[ -z "$_cg_sf" ] || _cg_state_read "$_cg_sf"

_cg_ranged=0
if [ -n "$_cg_lines" ] && [ "$_cg_lines" -le "$_cg_rangemax" ]; then _cg_ranged=1; fi

_cg_emit() { # _cg_emit <event> [k=v ...]  -- telemetry, best effort
    ( . "$_cg_dir/../scripts/loop-telemetry.sh" 2>/dev/null && emit "$@" ) >/dev/null 2>&1 || true
}

_cg_name=$(basename "$_cg_path")
_cg_read_bytes=$_cg_size

if [ "$_cg_ranged" -eq 1 ]; then
    # Measure at most lines x 4096 bytes: a file of very long lines (or none) is never read whole.
    _cg_cap=$((_cg_lines * 4096))
    if [ "$_cg_size" -gt 268435456 ]; then
        _cg_read_bytes=$_cg_cap
    elif [ "$_cg_off" = "tail" ]; then
        _cg_read_bytes=$(tail -c "$_cg_cap" "$_cg_path" 2>/dev/null | tail -n "$_cg_lines" | wc -c | tr -d ' ')
    else
        _cg_read_bytes=$(tail -n +"$_cg_off" "$_cg_path" 2>/dev/null | head -c "$_cg_cap" | head -n "$_cg_lines" | wc -c | tr -d ' ')
    fi
    case "$_cg_read_bytes" in ''|*[!0-9]*) _cg_read_bytes=$_cg_cap ;; esac
    [ "$_cg_read_bytes" -le "$_cg_cap" ] || _cg_read_bytes=$_cg_cap
    [ "$_cg_read_bytes" -le "$_cg_size" ] || _cg_read_bytes=$_cg_size
    [ -z "$_cg_sf" ] || _cg_state_add "$_cg_sf" "$_cg_read_bytes"
    _cg_emit read_allowed_ranged "tool=$_cg_tool" "kb=$(( (_cg_read_bytes + 1023) / 1024 ))"
    exit 0
fi

# A whole read: which rule, if any, refuses it?
_cg_reason=""
# logGlobs: the strings of the JSON array, one per line (a glob may hold spaces or a "]" in a class).
_cg_globs="${MAXINE_AGENTS_CONTEXTGUARD_LOGGLOBS:-}"
if [ -z "$_cg_globs" ] && [ -n "$_cg_obj" ]; then
    _cg_globs=$(printf '%s' "$_cg_obj" | sed -n 's/.*"logGlobs"[[:space:]]*:[[:space:]]*\[//p' 2>/dev/null)
elif [ -z "$_cg_globs" ]; then
    _cg_globs=$(devloop_config contextGuard.logGlobs 2>/dev/null | tr '\n' ' ') || _cg_globs=""
fi
[ -n "$_cg_globs" ] || _cg_globs='"*.log" "*.jsonl" "*.ndjson" "*/tasks/*.output" "*/transcripts/*" ]'
_cg_globs=$(printf '%s' "$_cg_globs" | awk '{
    n = length($0); ins = 0; cur = ""
    for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (ins) { if (c == "\"") { print cur; cur = ""; ins = 0 } else cur = cur c }
        else if (c == "\"") ins = 1
        else if (c == "]") exit
    }
}' 2>/dev/null)
set -f
while IFS= read -r _cg_g; do
    [ -n "$_cg_g" ] || continue
    # shellcheck disable=SC2254
    case "$_cg_path" in $_cg_g) _cg_reason=log; break ;; esac
done <<GLOBS_END
$_cg_globs
GLOBS_END
set +f
if [ -z "$_cg_reason" ] && [ "$_cg_size" -gt $((_cg_readmax * 1024)) ]; then _cg_reason=size; fi
if [ -z "$_cg_reason" ] && [ "$_cg_bytes" -ge $((_cg_budget * 1024)) ]; then _cg_reason=budget; fi

if [ -z "$_cg_reason" ]; then
    [ -z "$_cg_sf" ] || _cg_state_add "$_cg_sf" "$_cg_size"
    exit 0
fi

_cg_what="This read"; [ "$_cg_tool" = "Bash" ] && _cg_what="This command"
_cg_tail="If you need a conclusion from this file, ask an Explore agent to read it and report back. If you need specific lines (for example to edit them), read them with offset and limit (at most $_cg_rangemax lines at a time)."
case "$_cg_reason" in
    size)   _cg_text="$_cg_what would put all of $_cg_name (about $(_cg_human "$_cg_size")) into this conversation. $_cg_tail" ;;
    log)    _cg_text="$_cg_what would put all of $_cg_name (about $(_cg_human "$_cg_size")) into this conversation, and a log, telemetry or transcript file is mostly noise. $_cg_tail" ;;
    budget) _cg_text="This session has already read about $(_cg_human "$_cg_bytes") of files directly, over its limit of $_cg_budget KB, so only line-range reads are allowed now. $_cg_what would read all of $_cg_name (about $(_cg_human "$_cg_size")). $_cg_tail" ;;
esac

_cg_emit read_denied "tool=$_cg_tool" "reason=$_cg_reason" "kb=$(( (_cg_size + 1023) / 1024 ))" "mode=$_cg_mode"

if [ "$_cg_mode" = "enforce" ]; then
    printf '%s\n' "$_cg_text" >&2
    exit 2
fi

# advisory: the read goes ahead and counts; the model is told what the refusal would have said.
[ -z "$_cg_sf" ] || _cg_state_add "$_cg_sf" "$_cg_size"
hook_advise PreToolUse "$_cg_text" 2>/dev/null || true
exit 0
