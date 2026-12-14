#!/bin/bash
# scripts/gh-transport.sh -- which transport the plugin's `gh` calls use. Cloud sessions refuse every GitHub
# GraphQL call, so `gh issue|pr|label|repo` fail while `gh api` (REST) works; lib/gh-shim/gh translates that
# surface into REST calls, and this script says whether it is in force.
# Usage: gh-transport.sh probe | status | on | off | env
#   probe: one bounded `gh api graphql` against the real gh; "GraphQL is not available" writes the marker and
#   prints `rest`, success removes it and prints `native`, anything else leaves it and prints the effective
#   decision. Always exit 0. status: `rest|native` and the reason (env MAXINE_AGENTS_GH_TRANSPORT, config gh.transport,
#   marker, default native). on/off: write or remove the marker. env: one `export PATH=...` line putting lib/gh-shim first.
# Marker: <git-common-dir>/maxine-agents/gh-transport-rest (never committed). Precedence: env, config, marker, native.
# bash 3.2. Selftest: tests/check-gh-rest.sh.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
plugin_root=$(cd "$script_dir/.." && pwd)
bin_dir="$plugin_root/lib/gh-shim"
# shellcheck source=/dev/null
. "$plugin_root/lib/config.sh"
# shellcheck source=/dev/null
. "$plugin_root/lib/bounded.sh"

# _marker -- the marker path, rc 1 outside a git repository
_marker() {
    local gc
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
    [ -n "$gc" ] || return 1
    gc=$(cd "$gc" 2>/dev/null && pwd) || return 1
    printf '%s/maxine-agents/gh-transport-rest\n' "$gc"
}

# _decide -- "<rest|native> <env|config|marker|default>"
_decide() {
    local t m
    t="${MAXINE_AGENTS_GH_TRANSPORT:-}"
    case "$t" in
        rest|native) echo "$t env"; return 0 ;;
    esac
    # the repo config (the env value, if any, was neither rest nor native: look past it)
    t=$( unset MAXINE_AGENTS_GH_TRANSPORT; devloop_config gh.transport 2>/dev/null ) || t=""
    case "$t" in
        rest|native) echo "$t config"; return 0 ;;
    esac
    m=$(_marker) || { echo "native default"; return 0; }
    if [ -f "$m" ]; then echo "rest marker"; else echo "native default"; fi
}

# _path_without <dir> -- $PATH with every entry equal to <dir> dropped
_path_without() {
    local out="" d
    local IFS=:
    for d in $PATH; do
        [ "$d" = "$1" ] && continue
        out="${out:+$out:}$d"
    done
    printf '%s' "$out"
}

cmd_probe() {
    local errf rc m stripped
    errf=$(mktemp "${TMPDIR:-/tmp}/gh-transport.XXXXXX") || errf=""
    stripped=$(_path_without "$bin_dir")
    if [ -n "$errf" ]; then
        ( PATH="$stripped"; devloop_bounded 30 gh api graphql -f 'query=query{viewer{login}}' >/dev/null 2>"$errf" </dev/null )
        rc=$?
        m=$(_marker) || m=""
        if grep -q 'GraphQL is not available' "$errf" 2>/dev/null; then
            if [ -n "$m" ]; then
                mkdir -p "$(dirname "$m")" 2>/dev/null
                printf 'rest %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$m" 2>/dev/null
            fi
            rm -f "$errf"
            echo rest
            return 0
        fi
        rm -f "$errf"
        if [ "$rc" -eq 0 ]; then
            [ -n "$m" ] && rm -f "$m"
            echo native
            return 0
        fi
    fi
    # offline, timed out, no auth, no gh: the marker is not touched, and the answer is the
    # EFFECTIVE decision (env, then config, then the marker -- what `status` prints), not the
    # marker alone
    # shellcheck disable=SC2046 # word splitting intended: _decide prints its answer as words
    set -- $(_decide)
    echo "$1"
    return 0
}

cmd_on() {
    local m
    m=$(_marker) || { echo "gh-transport: not inside a git repository (no <git-common-dir> for the marker)" >&2; return 1; }
    mkdir -p "$(dirname "$m")" || return 1
    printf 'rest %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$m"
}

cmd_off() {
    local m
    m=$(_marker) || { echo "gh-transport: not inside a git repository (no <git-common-dir> for the marker)" >&2; return 1; }
    rm -f "$m"
}

cmd_env() {
    printf 'export PATH="%s:$PATH"\n' "$bin_dir"
}

case "${1:-}" in
    probe)  cmd_probe ;;
    status) _decide ;;
    on)     cmd_on ;;
    off)    cmd_off ;;
    env)    cmd_env ;;
    *)
        echo "usage: gh-transport.sh probe|status|on|off|env" >&2
        exit 2 ;;
esac
