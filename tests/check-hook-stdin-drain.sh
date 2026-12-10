#!/bin/bash
# tests/check-hook-stdin-drain.sh -- guard for the open-stdin hang (LOOP138,
# #192). A hook script that drains its unused payload with a bare
# `cat >/dev/null` blocks forever when called directly from a shell whose
# stdin is an open pipe that never closes (an agent's Bash tool,
# init-generate.sh). The drain must run only under `--hook`, and every
# hooks.json command for such a script must pass `--hook`.
#
#   1. lint: every `cat >/dev/null` drain in plugins/*/hooks/*.sh and
#      plugins/*/scripts/*.sh sits directly under the --hook guard.
#   2. wiring: every hooks.json command naming a guarded script passes --hook.
#   3. behavior: each guarded script, called directly with an open,
#      never-closing stdin in an enabled fixture repo, returns within 10s.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hook-stdin-drain-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

guard='if [ "${1:-}" = "--hook" ]; then'

# ===========================================================================
# 1. lint
# ===========================================================================
guarded=""
unguarded=""
for f in "$repo_root"/plugins/*/hooks/*.sh "$repo_root"/plugins/*/scripts/*.sh; do
    [ -f "$f" ] || continue
    grep -Eq '^[[:space:]]*cat[[:space:]]*>[[:space:]]*/dev/null' "$f" || continue
    bad=$(awk -v g="$guard" '
        /^[[:space:]]*cat[[:space:]]*>[[:space:]]*\/dev\/null/ {
            p = prev; sub(/^[[:space:]]+/, "", p); sub(/[[:space:]]+$/, "", p)
            if (p != g) print FNR
        }
        { prev = $0 }' "$f")
    rel=${f#"$repo_root"/}
    if [ -n "$bad" ]; then
        unguarded="$unguarded $rel:$(printf '%s' "$bad" | tr '\n' ',')"
    else
        guarded="$guarded $rel"
    fi
done
report "every bare stdin drain sits under the --hook guard${unguarded:+ -- unguarded:$unguarded}" \
    "$([ -z "$unguarded" ] && echo 0 || echo 1)"
report "the guarded drains are found (the lint is not vacuous)" "$([ -n "$guarded" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. wiring
# ===========================================================================
for rel in $guarded; do
    plugin_dir="$repo_root/${rel%%/hooks/*}"
    case "$rel" in */scripts/*) plugin_dir="$repo_root/${rel%%/scripts/*}" ;; esac
    hj="$plugin_dir/hooks/hooks.json"
    sub=${rel#"${plugin_dir#"$repo_root"/}"/}
    [ -f "$hj" ] || continue
    lines=$(grep -F "\${CLAUDE_PLUGIN_ROOT}/$sub\\\"" "$hj")
    [ -n "$lines" ] || continue
    missing=$(printf '%s\n' "$lines" | grep -v -- '\\" --hook"' || true)
    report "hooks.json passes --hook to $sub" "$([ -z "$missing" ] && echo 0 || echo 1)"
done

# ===========================================================================
# 3. behavior: open, never-closing stdin, called directly (no --hook)
# ===========================================================================
fx="$tmp/fx"
make_fixture_repo "$fx" '{"enabled": true, "memory": {"shared": true}, "pullMode": {"default": "off"}}'
fake_home="$tmp/home"
mkdir -p "$fake_home"
n=0
for rel in $guarded; do
    n=$((n + 1))
    s="$repo_root/$rel"
    plugin_dir="$repo_root/${rel%%/hooks/*}"
    case "$rel" in */scripts/*) plugin_dir="$repo_root/${rel%%/scripts/*}" ;; esac
    marker="$tmp/done.$n"
    (cd "$fx" && sleep 30 | { HOME="$fake_home" CLAUDE_PLUGIN_ROOT="$plugin_dir" "$s" >/dev/null 2>&1; : > "$marker"; }) &
    pid=$!
    waited=0
    while [ ! -f "$marker" ] && [ "$waited" -lt 10 ]; do
        sleep 1
        waited=$((waited + 1))
    done
    report "$rel returns with an open stdin when called directly" "$([ -f "$marker" ] && echo 0 || echo 1)"
    pkill -P "$pid" 2>/dev/null
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
done

if [ "$fail" -eq 0 ]; then
    echo "check-hook-stdin-drain: ok"
    exit 0
fi
echo "check-hook-stdin-drain: $fail check(s) FAILED" >&2
exit 1
