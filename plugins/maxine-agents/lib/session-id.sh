# shellcheck shell=bash
# lib/session-id.sh — session identity for claims, telemetry, and swarm lanes.
# SOURCED, not executed: do not add `set -e`/`set -u` here, it would leak into the caller's shell. bash-3.2 safe:
# no `declare -A`, no `mapfile`, no `${var^^}`, no process substitution. maxine-agents-only (like heartbeat.sh /
# jurisdiction.sh; reached via `devloop_plugin_root maxine-agents`, never vendored).
# Why: a "<host>/<user>" identity cannot tell two concurrent sessions on one machine apart. A third component, a SESSION id, resolves in this order: MAXINE_AGENTS_SESSION_ID env (read live,
# never cached); CLAUDE_CODE_SESSION_ID env (one id per conversation); CLAUDE_SESSION_ID env; else a minted-once
# nonce at <git-common-dir>/maxine-agents/session-nonce (8 hex chars; inside .git so it never dirties a working tree).
# The nonce is the per-checkout fallback; a replacement session takes a dead one's claims with `claim-card.sh adopt <id>`.
# Components are sanitized to [A-Za-z0-9._-] so the "<machine token>/agent/<sid>" identity stays space-free
# (claim messages are parsed with `by \([^ ]*\) at`).
# Public API: devloop_session_id, _machine_token, _session_identity, _identity_is_self, _session_id_explicit, _clone_identity (contracts above each).

# The home folder is resolved once at source time: callers run these functions inside $( ), where a
# per-call lookup would repeat its note. A failed cd leaves the dir empty and nothing is sourced.
_dsid_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# shellcheck source=/dev/null
[ -n "$_dsid_lib_dir" ] && . "$_dsid_lib_dir/home-dir.sh"
if command -v devloop_home_dir_into >/dev/null 2>&1; then devloop_home_dir_into _dsid_home_dir
else _dsid_home_dir="${HOME:-}/.claude/maxine-agents"; fi

# _dsid_sanitize <raw> — strip to the space-free identity charset; fall
# back to this process's pid rather than ever printing an empty component.
_dsid_sanitize() {
    local s
    s=$(printf '%s' "${1:-}" | tr -cd 'A-Za-z0-9._-')
    [ -n "$s" ] || s="pid$$"
    printf '%s' "$s"
}

devloop_session_id() {
    if [ -n "${MAXINE_AGENTS_SESSION_ID:-}" ]; then
        printf '%s\n' "$(_dsid_sanitize "$MAXINE_AGENTS_SESSION_ID")"
        return 0
    fi
    if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
        printf '%s\n' "$(_dsid_sanitize "$CLAUDE_CODE_SESSION_ID")"
        return 0
    fi
    if [ -n "${CLAUDE_SESSION_ID:-}" ]; then
        printf '%s\n' "$(_dsid_sanitize "$CLAUDE_SESSION_ID")"
        return 0
    fi
    _dsid_nonce
}

# _dsid_nonce -- the clone's persisted nonce, minted on first use
_dsid_nonce() {
    # Only the FILE-derived nonce is cached (exported, so a child process
    # that re-sources this lib skips the read) — the env branches above stay
    # live so an override always wins over a stale cache.
    if [ -n "${_MAXINE_AGENTS_SESSION_NONCE_CACHE:-}" ]; then
        printf '%s\n' "$_MAXINE_AGENTS_SESSION_NONCE_CACHE"
        return 0
    fi
    local nfile sid=""
    nfile=$(_dsid_nonce_file) || nfile=""
    if [ -n "$nfile" ] && [ -f "$nfile" ]; then
        sid=$(head -1 "$nfile" 2>/dev/null | tr -cd 'A-Za-z0-9._-')
    fi
    if [ -z "$sid" ]; then
        sid=$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
        [ -n "$sid" ] || sid="pid$$"
        # Best-effort persistence: outside a git checkout (or a read-only
        # .git) the sid stays stable in-process via the cache below, just
        # not cross-process.
        if [ -n "$nfile" ]; then
            mkdir -p "$(dirname "$nfile")" 2>/dev/null || true
            printf '%s\n' "$sid" > "$nfile" 2>/dev/null || true
        fi
    fi
    _MAXINE_AGENTS_SESSION_NONCE_CACHE="$sid"
    export _MAXINE_AGENTS_SESSION_NONCE_CACHE
    printf '%s\n' "$sid"
}

# _dsid_nonce_file — the persisted nonce's path, inside the checkout's
# git dir: <git-common-dir>/maxine-agents/session-nonce. rc 1 outside a git
# checkout. --git-common-dir anchors a linked worktree at the MAIN
# checkout's .git, so a session and its worktree lanes share one identity;
# it can print a RELATIVE path (".git") from the repo root, so anchor it.
_dsid_nonce_file() {
    local gc
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
    [ -n "$gc" ] || return 1
    case "$gc" in
        /*) ;;
        *)  gc="$(pwd)/$gc" ;;
    esac
    printf '%s/maxine-agents/session-nonce\n' "$gc"
}

# devloop_machine_token -- the published machine id: the alphanumeric characters of the first
# line of ~/.claude/maxine-agents/machine-token. When the file is missing it is minted once from
# /dev/urandom (16 hex characters, mode 600) and published with `ln`, which fails when a
# concurrent first caller got there first; every caller then prints what the FILE holds, so
# all callers agree. An existing file is used as it is, stripped to [A-Za-z0-9]. Random, never
# derived from the host or user name, so a claim ref or PR comment publishes neither. Deleting
# the file makes this machine a new identity (its old claims expire by lease).
# Never prints a token that is not in the file: when none can be read back (unwritable or unset
# HOME, a mint that produced nothing) it prints nothing, writes one line naming the path to
# stderr and returns 1.
devloop_machine_token() {
    local f t cand dir
    if [ -z "${HOME:-}" ]; then
        echo "maxine-agents: no machine token readable (HOME is unset or empty); refusing to publish an identity without one" >&2
        return 1
    fi
    # the old home folder, while it exists, keeps its token (and receives a minted one) so identity never splits
    f="$_dsid_home_dir/machine-token"
    t=$(head -1 "$f" 2>/dev/null | tr -cd 'A-Za-z0-9')
    if [ -z "$t" ] && [ ! -e "$f" ]; then
        cand=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n' | cut -c1-16)
        if [ "${#cand}" -eq 16 ]; then
            dir=$(dirname "$f")
            # the candidate goes into a mktemp file beside the token (no pid-named path), then
            # `ln` publishes it: atomic create-if-absent, never a partial token file
            (
                umask 077
                mkdir -p "$dir" && cf=$(mktemp "$dir/.machine-token.XXXXXX") || exit 1
                { printf '%s\n' "$cand" > "$cf" && ln "$cf" "$f"; } 2>/dev/null
                rm -f "$cf"
            ) 2>/dev/null || true
            t=$(head -1 "$f" 2>/dev/null | tr -cd 'A-Za-z0-9')
        fi
    fi
    if [ -z "$t" ]; then
        echo "maxine-agents: no machine token readable at $f (HOME unset or unwritable, no random source, or the file is empty); refusing to publish an identity without one" >&2
        return 1
    fi
    printf '%s\n' "$t"
}

# devloop_session_identity -- print "<machine token>/agent/<sid>" (the claim-holder shape); rc 1, nothing printed, when there is no machine token.
devloop_session_identity() {
    local tok
    tok=$(devloop_machine_token) || return 1
    printf '%s/agent/%s\n' "$tok" "$(devloop_session_id)"
}

# devloop_identity_is_self <holder> -- rc 0 when a claim holder is THIS session: its exact identity, a 2-part "<machine token>/agent",
# or "<machine token>/agent/<the clone's persisted nonce>" (minted without a harness id).
devloop_identity_is_self() {
    local holder="${1:-}" hu nfile nonce tok
    [ -n "$holder" ] || return 1
    tok=$(devloop_machine_token 2>/dev/null) || return 1
    hu="$tok/agent"
    [ "$holder" = "$(devloop_session_identity 2>/dev/null)" ] && return 0
    [ "$holder" = "$hu" ] && return 0
    nfile=$(_dsid_nonce_file) || return 1
    nonce=$(head -1 "$nfile" 2>/dev/null | tr -cd 'A-Za-z0-9._-')
    [ -n "$nonce" ] && [ "$holder" = "$hu/$nonce" ] && return 0
    return 1
}

# devloop_session_id_explicit -- rc 0 when the id comes from env (not the shared nonce).
devloop_session_id_explicit() {
    [ -n "${MAXINE_AGENTS_SESSION_ID:-}${CLAUDE_CODE_SESSION_ID:-}${CLAUDE_SESSION_ID:-}" ]
}

# devloop_clone_identity -- "<machine token>/agent/<the clone's nonce>": the identity every session of this clone shares, for state that
# must stay one per clone (vsm-sync's refs) and for re-stamping a claim no single session owns.
devloop_clone_identity() {
    local tok
    tok=$(devloop_machine_token) || return 1
    printf '%s/agent/%s\n' "$tok" "$(_dsid_nonce)"
}
