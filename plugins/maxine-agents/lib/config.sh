# shellcheck shell=bash
# lib/config.sh — devloop config resolver. SOURCED, not executed: no `set -e`/`set -u` (it would leak
# into the caller's shell). bash-3.2 safe: no `declare -A`, no `mapfile`, no `${var^^}`, no process
# substitution. Vendored BYTE-IDENTICALLY into every scripted plugin (maxine-agents, swift-gates, talent-scout):
# edit one copy, sync the rest. Contract: docs/config-spec.md.
# Zero-dependency floor: jq is a probed accelerator, not a requirement. Every jq call lives in the
# `devloop-jq-fastpath: BEGIN`/`END` block below (tests/check-no-system-jq.sh); without jq a hand-rolled
# awk parser (lib/devloop-json.awk) answers the same lookups.
# API: devloop_config <dotted.key> [fallback] (value + rc 0; nothing + rc 1 if unresolved),
# devloop_enabled, devloop_plugin_root <name>.
# Selftest: tests/check-config-resolver.sh, tests/check-config-lib-sync.sh

# _devloop_repo_root — the main checkout root (worktree-correct). Cached in
# an exported var for the life of the process: the git subprocess is the
# expensive part of a hook's first-line devloop_enabled() check, and caching
# it means a child process that re-sources this file skips the call too.
_devloop_repo_root() {
    if [ -n "${_MAXINE_AGENTS_ROOT_CACHE:-}" ]; then
        printf '%s\n' "$_MAXINE_AGENTS_ROOT_CACHE"
        return 0
    fi
    local gc root=""
    gc=$(git rev-parse --git-common-dir 2>/dev/null)
    [ -n "$gc" ] && root=$(cd "$gc/.." 2>/dev/null && pwd)
    [ -z "$root" ] && root=$(git rev-parse --show-toplevel 2>/dev/null)
    [ -z "$root" ] && root=$(pwd)
    _MAXINE_AGENTS_ROOT_CACHE="$root"
    export _MAXINE_AGENTS_ROOT_CACHE
    printf '%s\n' "$root"
}

# _devloop_old_config_note — a repository that still has only the old config file is read, not ignored:
# one stderr line per process and repository says to rename it. The new file always wins when both exist.
_devloop_old_config_note() {
    local _r; _r=$(_devloop_repo_root)
    [ "${_DL_OLD_CONFIG_NOTED:-}" = "$_r" ] && return 0
    _DL_OLD_CONFIG_NOTED="$_r"; export _DL_OLD_CONFIG_NOTED
    echo "maxine-agents: reading the old .claude/dev-loop.json; rename it to .claude/maxine-agents.json" >&2
}

# _devloop_slurp_repo_config — cache <root>/.claude/maxine-agents.json's raw text
# once per process (exported, so re-sourcing in a child process is free).
# Returns 0 iff the file EXISTS — that existence check is devloop_enabled's
# on-switch, independent of whether the content parses as JSON.
_devloop_slurp_repo_config() {
    if [ "${_MAXINE_AGENTS_CFG_LOADED:-}" != "1" ]; then
        local f
        f="$(_devloop_repo_root)/.claude/maxine-agents.json"
        if [ ! -f "$f" ] && [ -f "$(_devloop_repo_root)/.claude/dev-loop.json" ]; then
            f="$(_devloop_repo_root)/.claude/dev-loop.json"
            _devloop_old_config_note
        fi
        if [ -f "$f" ]; then
            _MAXINE_AGENTS_CFG_EXISTS=1
            _MAXINE_AGENTS_CFG_JSON="$(cat "$f" 2>/dev/null)"
        else
            _MAXINE_AGENTS_CFG_EXISTS=0
            _MAXINE_AGENTS_CFG_JSON=""
        fi
        _MAXINE_AGENTS_CFG_LOADED=1
        export _MAXINE_AGENTS_CFG_EXISTS _MAXINE_AGENTS_CFG_JSON _MAXINE_AGENTS_CFG_LOADED
    fi
    [ "$_MAXINE_AGENTS_CFG_EXISTS" = "1" ]
}

# _devloop_has_jq — cached probe: rc 0 iff `jq` is on PATH. Lazily
# computed (only the first call that actually needs a getpath pays for the
# `command -v` fork) and exported so a child process that re-sources this
# file skips the probe too.
_devloop_has_jq() {
    if [ -z "${_MAXINE_AGENTS_HAS_JQ:-}" ]; then
        if command -v jq >/dev/null 2>&1; then
            _MAXINE_AGENTS_HAS_JQ=1
        else
            _MAXINE_AGENTS_HAS_JQ=0
        fi
        export _MAXINE_AGENTS_HAS_JQ
    fi
    [ "$_MAXINE_AGENTS_HAS_JQ" = "1" ]
}

# devloop-jq-fastpath: BEGIN — tests/check-no-system-jq.sh allow-lists bare
# `jq` calls between this marker and the matching END marker below; every
# other `jq` invocation anywhere in plugins/**/*.sh fails that check. Keep
# this block to the jq probe + the two jq queries themselves — nothing else.

# _devloop_jq_getpath <json-text> <dotted-key> — print the value at the
# dotted path, nothing if absent. Treats JSON null as absent but NOT
# `false` — jq's `//` alternative operator conflates the two, so it is
# deliberately not used here (a `false`-valued knob must still print
# "false", not be swallowed to empty). printf's stderr is dropped: a jq that
# exits before reading all its input would otherwise print a write error.
_devloop_jq_getpath() {
    [ -z "$1" ] && return 1
    printf '%s' "$1" 2>/dev/null | jq -r --arg k "$2" \
        '(getpath($k / ".")) as $v | if $v == null then empty else $v end' \
        2>/dev/null
}

# _devloop_jq_plugin_root <installed-plugins-file> <name@-prefix> — the jq
# half of devloop_plugin_root's lookup; see that function for the shape.
_devloop_jq_plugin_root() {
    jq -r --arg pfx "$2" '
        (.plugins // {}) | to_entries[] | select(.key | startswith($pfx))
        | .value | if type == "array" then (.[0].installPath // empty) else (.installPath // empty) end
    ' "$1" 2>/dev/null | head -n 1
}
# devloop-jq-fastpath: END

# --- The awk fallback ---------------------------------------------
# _devloop_awk_json_path — resolve the path to devloop-json.awk, the sibling
# file (co-vendored with this file — tests/check-config-lib-sync.sh keeps
# every scripted plugin's copies-of-both in sync) that implements the jq-free
# getpath/plugin-root parsers. ${BASH_SOURCE[0]} inside a function always
# resolves to the file the function is TEXTUALLY DEFINED in — i.e. this
# copy of config.sh — regardless of which script sourced it or the caller's
# cwd, so this is correct whether invoked directly, via a hook, or via
# tests/check-config-resolver.sh's `bash -c '. "$CONFIG_LIB" && "$@"'`.
# Cached in an exported var (cheap either way, but the resolved path is
# invariant for the life of the process). Never called when jq is present
# — _devloop_getpath and devloop_plugin_root only reach it after
# _devloop_has_jq fails, so the common (jq-installed) path never pays for
# it.
#
# (An earlier version of this fallback built the awk source as an in-line
# heredoc-into-a-variable. Dropped: bash 3.2's command-substitution parser
# has a real bug with certain quote sequences inside `$(cat <<'EOF' ...)` —
# reproduced with as little as `gsub(/"/, "\\\"", r)` in the heredoc body —
# so the parser now lives in its own file instead.)
_devloop_awk_json_path() {
    if [ -n "${_MAXINE_AGENTS_AWK_JSON_PATH:-}" ]; then
        printf '%s\n' "$_MAXINE_AGENTS_AWK_JSON_PATH"
        return 0
    fi
    local d
    d=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || return 1
    _MAXINE_AGENTS_AWK_JSON_PATH="$d/devloop-json.awk"
    export _MAXINE_AGENTS_AWK_JSON_PATH
    printf '%s\n' "$_MAXINE_AGENTS_AWK_JSON_PATH"
}

# Both awk calls run under LC_ALL=C: the reader scans bytes and emits decoded
# UTF-8 bytes itself, so a multibyte locale (gawk) must not re-split them.
# _devloop_awk_getpath <json-text> <dotted-key> — awk-fallback counterpart
# to _devloop_jq_getpath; same contract (empty + rc1 if absent/null, rc2 +
# stderr diagnostic if the value on the path violates the declared subset).
_devloop_awk_getpath() {
    [ -z "$1" ] && return 1
    local prog
    prog=$(_devloop_awk_json_path) || return 1
    [ -f "$prog" ] || return 1
    printf '%s' "$1" | LC_ALL=C awk -v key="$2" -v mode="getpath" -f "$prog"
}

# _devloop_json_is_null <json-text> <dotted-key> — rc 0 iff the fully-qualified
# key is PRESENT with a JSON null value (rc 1 if absent or any other value; rc 2
# on a subset violation on the path). The awk reader on every host, jq or not:
# the zero-dependency floor answers this the same way everywhere.
_devloop_json_is_null() {
    [ -z "$1" ] && return 1
    local prog
    prog=$(_devloop_awk_json_path) || return 1
    [ -f "$prog" ] || return 1
    printf '%s' "$1" | LC_ALL=C awk -v key="$2" -v mode="isnull" -f "$prog" >/dev/null
}

# devloop_config_is_null <dotted-key> — rc 0 iff the repo's on-disk
# .claude/maxine-agents.json (the main checkout's, as devloop_config reads it) sets
# the key to an explicit JSON null. devloop_config cannot tell: it prints
# nothing for a null and falls through to defaults.json, as for an absent key.
devloop_config_is_null() {
    [ -n "${1:-}" ] || return 1
    _devloop_slurp_repo_config || return 1
    [ -n "$_MAXINE_AGENTS_CFG_JSON" ] || return 1
    _devloop_json_is_null "$_MAXINE_AGENTS_CFG_JSON" "$1"
}

# _devloop_awk_plugin_root <installed-plugins-file> <name@-prefix> —
# awk-fallback counterpart to _devloop_jq_plugin_root.
_devloop_awk_plugin_root() {
    local prog
    prog=$(_devloop_awk_json_path) || return 1
    [ -f "$prog" ] || return 1
    LC_ALL=C awk -v prefix="$2" -v mode="pluginroot" -f "$prog" "$1"
}

# _devloop_getpath <json-text> <dotted-key> — dispatches to the jq fast
# path when available, else the awk fallback (docs/config-spec.md's
# Dependencies section). Both share devloop_config's/devloop_enabled's
# precedence-cascade contract: print the resolved value (rc is not
# consulted by those callers, which test `[ -n "$v" ]`), print nothing on
# anything short of a fully-resolved non-null leaf.
_devloop_getpath() {
    if _devloop_has_jq; then
        _devloop_jq_getpath "$1" "$2"
    else
        _devloop_awk_getpath "$1" "$2"
    fi
}

# devloop_enabled: rc 0 iff <main-checkout>/.claude/maxine-agents.json exists and its "enabled" is not literally false.
devloop_enabled() {
    _devloop_slurp_repo_config || return 1
    [ "$(_devloop_getpath "$_MAXINE_AGENTS_CFG_JSON" enabled)" = "false" ] && return 1
    return 0
}

# devloop_plugin_root <name> — print a sibling plugin's installPath (rc 1 if it is not installed), from
# ~/.claude/plugins/installed_plugins.json (override the path via
# MAXINE_AGENTS_INSTALLED_PLUGINS_FILE — used by tests/fixtures, see
# docs/config-spec.md). The real shape (verified against a live install) is
# `.plugins["<name>@<marketplace>"]` = an ARRAY of install records; handled
# defensively in case some shape has it as a single object instead. Jq
# fast path / awk fallback per _devloop_has_jq — see the
# devloop-jq-fastpath block above.
devloop_plugin_root() {
    [ -z "${1:-}" ] && return 1
    local file="${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-$HOME/.claude/plugins/installed_plugins.json}"
    [ -f "$file" ] || return 1
    local root
    if _devloop_has_jq; then
        root=$(_devloop_jq_plugin_root "$file" "$1@")
    else
        root=$(_devloop_awk_plugin_root "$file" "$1@")
    fi
    [ -z "$root" ] && return 1
    printf '%s\n' "$root"
}

# _devloop_expand_plugin_tokens <value> — expand every ${PLUGIN:<name>}
# token via devloop_plugin_root. Prints the expanded value + rc 0, or
# prints nothing + rc 1 if any referenced plugin can't be resolved.
_devloop_expand_plugin_tokens() {
    local val="$1" guard=0 name root
    while true; do
        case "$val" in
            *'${PLUGIN:'*'}'*) ;;
            *) break ;;
        esac
        guard=$((guard + 1))
        [ "$guard" -gt 10 ] && return 1
        name=$(printf '%s' "$val" | sed -n 's/.*[$]{PLUGIN:\([^}]*\)}.*/\1/p')
        root=$(devloop_plugin_root "$name") || return 1
        val=$(printf '%s' "$val" | sed "s|[$]{PLUGIN:${name}}|${root}|")
    done
    printf '%s\n' "$val"
}

# devloop_config <dotted.key> [fallback]: first hit of env MAXINE_AGENTS_<KEY> ("." -> "_", uppercased), the main
# checkout's .claude/maxine-agents.json (worktree-correct), the plugin's defaults.json, [fallback]; else nothing, rc 1.
# ${PLUGIN:<name>} tokens expand via devloop_plugin_root. Keys split on a literal ".", no escaping.
devloop_config() {
    local key="${1:-}" fallback="${2:-}"
    [ -z "$key" ] && return 1

    local env_name env_val
    env_name="MAXINE_AGENTS_$(printf '%s' "$key" | tr '.' '_' | tr '[:lower:]' '[:upper:]')"
    env_val="${!env_name:-}"
    if [ -n "$env_val" ]; then
        _devloop_expand_plugin_tokens "$env_val"
        return $?
    fi

    local v
    if _devloop_slurp_repo_config && [ -n "$_MAXINE_AGENTS_CFG_JSON" ]; then
        v=$(_devloop_getpath "$_MAXINE_AGENTS_CFG_JSON" "$key")
        if [ -n "$v" ]; then
            _devloop_expand_plugin_tokens "$v"
            return $?
        fi
    fi

    # CLAUDE_PLUGIN_ROOT is only set inside hook invocations;
    # a script run from a plain shell would see no defaults at all. Fall back
    # to the defaults.json next to this lib's own plugin.
    local defaults_file=""
    if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && [ -f "${CLAUDE_PLUGIN_ROOT}/defaults.json" ]; then
        defaults_file="${CLAUDE_PLUGIN_ROOT}/defaults.json"
    else
        local _own
        _own=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)
        [ -n "$_own" ] && [ -f "$_own/defaults.json" ] && defaults_file="$_own/defaults.json"
    fi
    if [ -n "$defaults_file" ]; then
        v=$(_devloop_getpath "$(cat "$defaults_file" 2>/dev/null)" "$key")
        if [ -n "$v" ]; then
            _devloop_expand_plugin_tokens "$v"
            return $?
        fi
    fi

    if [ -n "$fallback" ]; then
        _devloop_expand_plugin_tokens "$fallback"
        return $?
    fi

    return 1
}

# --- The gh REST transport seam ------------------------------------
# Some hosts refuse every GitHub GraphQL call (`gh issue|pr|label|repo` all ride GraphQL), so
# plugins/maxine-agents/lib/gh-shim/gh -- a `gh` front-end that translates those subcommands into REST calls
# through the real gh -- must come first on PATH there. This runs at source time, so every script
# and hook that sources this file picks it up without touching a `gh` call site.
#
# Effective transport: env MAXINE_AGENTS_GH_TRANSPORT (rest|native) -> gh.transport in
# <main-checkout>/.claude/maxine-agents.json (rest|native) -> rest iff the marker file
# <git-common-dir>/maxine-agents/gh-transport-rest exists (written by scripts/gh-transport.sh probe|on),
# else native. Native is a no-op. A sibling plugin's copy of this file has no gh-shim/gh and
# returns on the first line.
#
# Hot path (hooks source this on every tool call): shell builtins only -- the git dir is found by
# walking up from $PWD (a `.git` directory, or a worktree's `.git` file), the repo config is read
# only when it is there, and nothing here resolves or caches the main-checkout root or the config
# (a script may source this file and cd afterwards: the lazy caches above stay lazy). The one
# exception to "builtins only": a consumer whose .claude/maxine-agents.json names `transport` pays one
# jq (or awk) fork per source to read `gh.transport` -- acceptable, and nothing else forks.
# The PATH is only changed when a real gh is on it (see _devloop_gh_real_on_path).
#
# _devloop_gh_transport_decide sets _MAXINE_AGENTS_GH_TRANSPORT_NOW (rest|native; not exported, so a child
# process decides again). lib/gh-shim/gh asks the same function when MAXINE_AGENTS_GH_TRANSPORT is not set, so a
# bin/ that reaches PATH some other way (a plugin runtime that adds every plugin's bin/, a stale PATH
# inherited after a probe flipped the marker back) never takes over a gh that works.
_devloop_gh_transport_decide() {
    local t d gd line cfg txt
    _MAXINE_AGENTS_GH_TRANSPORT_NOW=native
    t="${MAXINE_AGENTS_GH_TRANSPORT:-}"
    case "$t" in rest|native) ;; *) t="" ;; esac
    if [ -z "$t" ]; then
        gd="${GIT_COMMON_DIR:-}"
        d="$PWD"
        while [ -z "$gd" ]; do
            if [ -d "$d/.git" ]; then
                gd="$d/.git"
                break
            elif [ -f "$d/.git" ]; then
                line=""
                IFS= read -r line 2>/dev/null < "$d/.git" || true
                case "$line" in
                    "gitdir: "*)
                        gd="${line#gitdir: }"
                        case "$gd" in /*) ;; *) gd="$d/$gd" ;; esac
                        case "$gd" in */worktrees/*) gd="${gd%/worktrees/*}" ;; esac ;;
                esac
                break
            fi
            [ "$d" = "/" ] && break
            d="${d%/*}"
            [ -n "$d" ] || d="/"
        done
        if [ -n "$gd" ]; then
            cfg="${gd%/*}/.claude/maxine-agents.json"
            [ -f "$cfg" ] || cfg="${gd%/*}/.claude/dev-loop.json"
            if [ -f "$cfg" ]; then
                txt=""
                IFS= read -r -d '' txt 2>/dev/null < "$cfg" || true
                case "$txt" in
                    *'"transport"'*) t=$(_devloop_getpath "$txt" gh.transport 2>/dev/null) || t="" ;;
                esac
                case "$t" in rest|native) ;; *) t="" ;; esac
            fi
            if [ -z "$t" ] && [ -f "$gd/maxine-agents/gh-transport-rest" ]; then
                t=rest
            fi
        fi
    fi
    [ "$t" = rest ] && _MAXINE_AGENTS_GH_TRANSPORT_NOW=rest
    return 0
}

# _devloop_gh_real_on_path -- rc 0 iff PATH holds an executable `gh` that is not a translator (the
# marker on line 2 of lib/gh-shim/gh). The translator is only ever put first when a real gh stands behind
# it: on a PATH with no gh (a gh-absent arm of a test, a box without gh) it stays gh-less, so
# `command -v gh` still fails and every "gh is absent" degrade path still fires.
_devloop_gh_real_on_path() {
    local d l1 l2
    local IFS=:
    for d in $PATH; do
        [ -n "$d" ] || d=.
        { [ -f "$d/gh" ] && [ -x "$d/gh" ]; } || continue
        l1=""; l2=""
        # shellcheck disable=SC2034 # l1 is the first line, read only to reach the second
        { IFS= read -r l1; IFS= read -r l2; } 2>/dev/null < "$d/gh" || true
        [ "$l2" = "# devloop-gh-translator" ] && continue
        return 0
    done
    return 1
}

_devloop_gh_transport_apply() {
    local src own bin
    src="${BASH_SOURCE[0]}"
    case "$src" in
        */*) own="${src%/*}" ;;
        *) own="." ;;
    esac
    [ -x "$own/gh-shim/gh" ] || return 0
    _devloop_gh_transport_decide
    [ "$_MAXINE_AGENTS_GH_TRANSPORT_NOW" = rest ] || return 0
    _devloop_gh_real_on_path || return 0
    bin=$(cd "$own/gh-shim" 2>/dev/null && pwd) || return 0
    case "$PATH" in
        "$bin":*|"$bin") return 0 ;;
    esac
    PATH="$bin:$PATH"
    export PATH
    return 0
}
_devloop_gh_transport_apply
