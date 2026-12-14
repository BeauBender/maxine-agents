#!/bin/bash
# scripts/check-plugin-infra.sh -- SHIPPED, consumer-facing: verifies the plugin installation is
# alive, not just present. Wired into a consumer's gate flow; Claude Code does not invoke it.
# Checks: (a) version report, `--require <plugin>=<X.Y.Z>` fails RED below it; (b) hook liveness from
# .claude/.plugin-hook-heartbeat.jsonl, else a dry-fire (skipped as a NOTE when the loop is off);
# (c) each installPath resolves and every hooks.json command and scripts/*.sh is present and executable;
# (d) manifest.txt content-verify (a missing manifest is a NOTE); (e) a NOTE when .claude/.memory-sync.log
# ends in `fail`. jq-free: _plugin_record is a targeted grep/sed/awk read of installed_plugins.json.
# Usage: check-plugin-infra.sh [--consumer-root PATH] [--installed-plugins-file PATH] [--heartbeat-file PATH]
#   [--stale-seconds N (default 604800)] [--now EPOCH] [--require <plugin>=<X.Y.Z>]...  (all but --require are test overrides)
# Exit 0 iff every check passes or degrades to a NOTE; exit 1 on any RED. bash-3.2-safe.
# Selftest: tests/check-plugin-infra.sh
set -uo pipefail

_cpi_dir=$(cd "$(dirname "$0")" && pwd)
plugin_root=$(cd "$_cpi_dir/.." && pwd)
# shellcheck source=/dev/null
. "$plugin_root/lib/config.sh"

FAIL=0
red()  { echo "[check-plugin-infra] RED: $1" >&2; FAIL=1; }
note() { echo "[check-plugin-infra] note: $1"; }
ok()   { echo "[check-plugin-infra] ok: $1"; }

# Static list of every plugin in .claude-plugin/marketplace.json:
# a cache installed from a directory-sourced marketplace carries no marketplace
# file, so this script never reads one at runtime. tests/check-plugin-infra.sh
# fails when this list and the marketplace's plugin names differ (either way).
KNOWN_PLUGINS="maxine-agents
swift-gates
swift-craft
talent-scout
scout-lite
qa-recall
loop-radiator
gl-to-metal"

consumer_root=""
installed_file=""
heartbeat_file=""
stale_seconds=604800
now_override=""
requires=""   # newline-delimited "<plugin>=<version>" entries

while [ $# -gt 0 ]; do
    case "$1" in
        --consumer-root) consumer_root="$2"; shift 2 ;;
        --installed-plugins-file) installed_file="$2"; shift 2 ;;
        --heartbeat-file) heartbeat_file="$2"; shift 2 ;;
        --stale-seconds) stale_seconds="$2"; shift 2 ;;
        --now) now_override="$2"; shift 2 ;;
        --require) requires="${requires}${2}
"; shift 2 ;;
        *) echo "check-plugin-infra: unknown argument: $1" >&2; exit 2 ;;
    esac
done

[ -n "$consumer_root" ] || consumer_root=$(_devloop_repo_root 2>/dev/null || pwd)
[ -n "$installed_file" ] || installed_file="${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json}"
[ -n "$heartbeat_file" ] || heartbeat_file="$consumer_root/.claude/.plugin-hook-heartbeat.jsonl"
now_epoch="$now_override"
[ -n "$now_epoch" ] || now_epoch=$(date +%s 2>/dev/null || echo 0)

echo "[check-plugin-infra] consumer-root=$consumer_root installed-plugins-file=$installed_file"

# --- helpers -----------------------------------------------------------------

# _plugin_record <name> -- prints "<version>\t<installPath>" for the first
# install record under "<name>@..." in $installed_file, empty if not found.
# Two-pass: awk collects the raw text span from the "<name>@" key line
# through the line that closes its array (handles BOTH a one-record-per-
# line shape and the real installed_plugins.json shape observed in
# practice, where scope/installPath/version all share one line -- see
# tests/lib/fixture-repo.sh::make_fixture_installed_plugins); grep -o then
# pulls the first "version"/"installPath" key-value pair out of that blob
# regardless of how fields are split across lines (a targeted extraction,
# not a general JSON parser -- same trade-off as check-critical-infra.sh's
# extract_commands).
_plugin_record() {
    [ -f "$installed_file" ] || return 0
    local blob ver path
    blob=$(awk -v name="$1" '
        BEGIN { found = 0 }
        index($0, "\"" name "@") { found = 1 }
        found { print }
        found && /\]/ { exit }
    ' "$installed_file")
    [ -n "$blob" ] || return 0
    ver=$(printf '%s\n' "$blob" | grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*:[[:space:]]*"([^"]*)"/\1/')
    path=$(printf '%s\n' "$blob" | grep -o '"installPath"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*:[[:space:]]*"([^"]*)"/\1/')
    [ -n "$ver" ] || return 0
    printf '%s\t%s\n' "$ver" "$path"
}

# _provably_absent <path> -- rc 0 iff <path> is provably absent: it does not exist and the nearest existing folder
# above it can be searched. A path under a folder that cannot be searched may exist, so it is not absent.
_provably_absent() {
    local d="$1"
    [ ! -e "$d" ] || return 1
    while :; do
        case "$d" in */*) d=${d%/*}; [ -n "$d" ] || d=/ ;; *) d=. ;; esac
        if [ -e "$d" ] || [ "$d" = / ] || [ "$d" = . ]; then break; fi
    done
    [ -x "$d" ]
}

# _running_record <name> -- "<version>\t<plugin_root>" for this script's own plugin when installed_plugins.json is
# provably absent or readable and holds no closed "<name>@..." key (a copy added from the plugin directory, or loaded
# with --plugin-dir); empty otherwise, an unreadable file or folder included. Same rule as devloop_plugin_marketplace.
_running_record() {
    local f="$plugin_root/.claude-plugin/plugin.json" own ver
    [ -f "$f" ] || return 0
    own=$(_devloop_getpath "$(cat "$f" 2>/dev/null)" name 2>/dev/null)
    [ -n "$own" ] && [ "$own" = "$1" ] || return 0
    if ! _provably_absent "$installed_file"; then
        [ -f "$installed_file" ] && [ -r "$installed_file" ] || return 0
        if grep -q "\"$1@[^\"]*\"" "$installed_file" 2>/dev/null; then return 0; fi
    fi
    ver=$(_devloop_getpath "$(cat "$f" 2>/dev/null)" version 2>/dev/null)
    [ -n "$ver" ] || return 0
    printf '%s\t%s\n' "$ver" "$plugin_root"
}

# _semver_ge <a> <b> -- rc 0 iff a >= b, numeric MAJOR.MINOR.PATCH compare
# (non-numeric/missing components treated as 0).
_semver_ge() {
    local a1 a2 a3 b1 b2 b3
    a1=$(printf '%s' "$1" | cut -d. -f1); a2=$(printf '%s' "$1" | cut -d. -f2); a3=$(printf '%s' "$1" | cut -d. -f3)
    b1=$(printf '%s' "$2" | cut -d. -f1); b2=$(printf '%s' "$2" | cut -d. -f2); b3=$(printf '%s' "$2" | cut -d. -f3)
    case "$a1" in ''|*[!0-9]*) a1=0 ;; esac
    case "$a2" in ''|*[!0-9]*) a2=0 ;; esac
    case "$a3" in ''|*[!0-9]*) a3=0 ;; esac
    case "$b1" in ''|*[!0-9]*) b1=0 ;; esac
    case "$b2" in ''|*[!0-9]*) b2=0 ;; esac
    case "$b3" in ''|*[!0-9]*) b3=0 ;; esac
    [ "$a1" -gt "$b1" ] && return 0
    [ "$a1" -lt "$b1" ] && return 1
    [ "$a2" -gt "$b2" ] && return 0
    [ "$a2" -lt "$b2" ] && return 1
    [ "$a3" -ge "$b3" ]
}

# _extract_commands <json-file> -- one "command" value per line (same
# grep/sed idiom as check-critical-infra.sh's extract_commands).
_extract_commands() {
    grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$1" 2>/dev/null \
        | sed -E 's/.*"command"[[:space:]]*:[[:space:]]*"(.*)"$/\1/; s/^\\"//; s/\\"$//; s/\\"[[:space:]]+.*$//'
}

# _hb_recent <hook-basename> -- rc 0 iff heartbeat_file has an entry for
# this hook within stale_seconds of now_epoch.
_hb_recent() {
    local hook="$1" line ts
    [ -f "$heartbeat_file" ] || return 1
    line=$(grep -F "\"hook\":\"$hook\"" "$heartbeat_file" 2>/dev/null | tail -1)
    [ -n "$line" ] || return 1
    ts=$(printf '%s' "$line" | sed -n 's/.*"ts":\([0-9]*\).*/\1/p')
    case "$ts" in ''|*[!0-9]*) return 1 ;; esac
    [ $((now_epoch - ts)) -le "$stale_seconds" ]
}

# _dry_fire <hook-script-path> <plugin-install-path> -- best-effort direct
# invocation with a synthetic, deliberately-inert payload (empty command,
# no backgrounding) so no guard's block condition can trip. rc 0 = alive.
_dry_fire() {
    local script="$1" proot="$2"
    local payload='{"hook_event_name":"Stop","tool_name":"Bash","cwd":"'"$consumer_root"'","tool_input":{"command":"","run_in_background":false},"tool_response":{"exit_code":0},"transcript_path":"/tmp/check-plugin-infra-dryfire.jsonl"}'
    printf '%s' "$payload" | (cd "$consumer_root" && CLAUDE_PLUGIN_ROOT="$proot" "$script") >/dev/null 2>&1
}

# ===========================================================================
# (a) Version report + optional --require gate.
# ===========================================================================
found_any=0
for name in $KNOWN_PLUGINS; do
    rec=$(_plugin_record "$name")
    if [ -z "$rec" ]; then
        rec=$(_running_record "$name")
        [ -n "$rec" ] || continue
        found_any=1
        note "$name: running v$(printf '%s' "$rec" | cut -f1) ($(printf '%s' "$rec" | cut -f2)), no install record (added from the plugin directory, or loaded with --plugin-dir)"
        continue
    fi
    found_any=1
    ver=$(printf '%s' "$rec" | cut -f1)
    path=$(printf '%s' "$rec" | cut -f2)
    note "$name: installed v$ver ($path)"
done
[ "$found_any" -eq 1 ] || note "no known plugin of this marketplace found in $installed_file"

if [ -n "$requires" ]; then
    while IFS= read -r req; do
        [ -z "$req" ] && continue
        want_name="${req%%=*}"
        want_ver="${req#*=}"
        rec=$(_plugin_record "$want_name")
        [ -n "$rec" ] || rec=$(_running_record "$want_name")
        if [ -z "$rec" ]; then
            red "--require $req: $want_name is not installed"
            continue
        fi
        have_ver=$(printf '%s' "$rec" | cut -f1)
        if _semver_ge "$have_ver" "$want_ver"; then
            ok "--require $req: installed v$have_ver satisfies >= $want_ver"
        else
            red "--require $req: installed v$have_ver is BELOW required v$want_ver"
        fi
    done <<EOF
$requires
EOF
fi

# ===========================================================================
# (b) + (c): per-plugin hook liveness + structural checks.
# ===========================================================================
consumer_enabled=0
_cpi_cfg="$consumer_root/.claude/maxine-agents.json"
[ -f "$_cpi_cfg" ] || _cpi_cfg="$consumer_root/.claude/dev-loop.json"
if [ -f "$_cpi_cfg" ]; then
    enabled_field=$(_devloop_getpath "$(cat "$_cpi_cfg" 2>/dev/null)" enabled 2>/dev/null)
    [ "$enabled_field" = "false" ] || consumer_enabled=1
fi
if [ "$consumer_enabled" -eq 0 ]; then
    note "$consumer_root has no active .claude/maxine-agents.json -- skipping hook-liveness + structural checks (nothing should be firing)"
else
    # A one-liner NOTE (never RED -- this
    # script's REDs are for structural breakage, not advisory memory
    # status) when the memory-sync log's last line is a `fail` breadcrumb
    # (hooks/sync-shared-memory.sh's structured
    # "<ISO-ts> <leg> <ok|fail> <detail>" line). devloop-doctor.sh carries
    # the full WARNING + remedy; this just points there.
    _cpi_sync_log="$consumer_root/.claude/.memory-sync.log"
    if [ -f "$_cpi_sync_log" ]; then
        _cpi_sync_last=$(tail -1 "$_cpi_sync_log" 2>/dev/null)
        if printf '%s' "$_cpi_sync_last" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z [A-Za-z_-]+ fail '; then
            note "last memory-sync attempt failed ($_cpi_sync_log) -- run devloop-doctor.sh for detail"
        fi
    fi
fi

for name in $KNOWN_PLUGINS; do
    rec=$(_plugin_record "$name")
    [ -n "$rec" ] || continue
    path=$(printf '%s' "$rec" | cut -f2)

    # --- (c) structural: installPath resolves + every registered command
    # is present and executable.
    if [ ! -d "$path" ]; then
        red "$name: installPath does not resolve to a directory: $path"
        continue
    fi
    ok "$name: \${CLAUDE_PLUGIN_ROOT} resolves ($path)"

    hooks_json="$path/hooks/hooks.json"
    hook_paths=""
    if [ -f "$hooks_json" ]; then
        commands=$(_extract_commands "$hooks_json")
        while IFS= read -r cmd; do
            [ -z "$cmd" ] && continue
            resolved="${cmd/\$\{CLAUDE_PLUGIN_ROOT\}/$path}"
            if [ ! -f "$resolved" ]; then
                red "$name: hooks.json command not found on disk: $cmd"
            elif [ ! -x "$resolved" ]; then
                red "$name: hooks.json command not executable: $resolved"
            else
                hook_paths="${hook_paths}${resolved}
"
            fi
        done <<EOF
$commands
EOF
    fi

    if [ -d "$path/scripts" ]; then
        # *-lib.sh files under scripts/ are SOURCED siblings (kanban-lib.sh,
        # kanban-issues-lib.sh), never executed — +x is not part of their
        # contract, and the marketplace install does not guarantee to
        # preserve it (a cached kanban-lib.sh
        # without +x RED-failed an otherwise fully healthy install).
        non_exec=$(find "$path/scripts" -maxdepth 1 -type f -name '*.sh' ! -name '*-lib.sh' ! -perm -u+x 2>/dev/null)
        [ -z "$non_exec" ] || red "$name: non-executable script(s) under scripts/: $non_exec"
    fi

    # --- (d) manifest content-verify ------------------------------------------
    manifest="$path/manifest.txt"
    if [ -f "$manifest" ]; then
        missing=""
        entry_count=0
        while IFS= read -r mline; do
            mline="${mline%%#*}"
            mline=$(printf '%s' "$mline" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            [ -n "$mline" ] || continue
            entry_count=$((entry_count + 1))
            mpath="$mline"
            mexec=0
            case "$mline" in
                *:x) mpath="${mline%:x}"; mexec=1 ;;
            esac
            full="$path/$mpath"
            if [ ! -e "$full" ]; then
                missing="${missing}${mpath} "
            elif [ "$mexec" -eq 1 ] && [ ! -x "$full" ]; then
                missing="${missing}${mpath}(not executable) "
            fi
        done < "$manifest"
        if [ -n "$missing" ]; then
            red "$name: manifest.txt content missing from installed cache: ${missing}-- cache predates the file (release + \`claude plugin update\`), or the version was never bumped"
        else
            ok "$name: manifest.txt content-verified ($entry_count entries)"
        fi
    else
        note "$name: no manifest.txt in installed cache (older release)"
    fi

    # --- (b) hook liveness: recency, else dry-fire ---------------------------
    [ "$consumer_enabled" -eq 1 ] || continue
    while IFS= read -r hp; do
        [ -z "$hp" ] && continue
        hookname=$(basename "$hp")
        if _hb_recent "$hookname"; then
            ok "$name/$hookname: heartbeat recent (<= ${stale_seconds}s)"
        elif _dry_fire "$hp" "$path"; then
            ok "$name/$hookname: no recent heartbeat, but dry-fire is clean (rc 0)"
        else
            red "$name/$hookname: no recent heartbeat AND dry-fire failed -- looks dead"
        fi
    done <<EOF
$hook_paths
EOF
done

# ===========================================================================
if [ "$FAIL" -eq 0 ]; then
    echo "check-plugin-infra: ok"
    exit 0
fi
echo "check-plugin-infra: FAILED (see RED lines above)" >&2
exit 1
