#!/bin/bash
# scripts/plugin-update.sh -- update a plugin and say how to load it.
#
#   plugin-update.sh check [--card <specs>]    repo minimum (minPluginVersion) vs the installed
#                                              plugin; exit 1 + one update-and-reload line per
#                                              unmet minimum, exit 0 otherwise. --card checks a
#                                              card's minPlugin specs instead (`maxine-agents>=0.6.0`).
#   plugin-update.sh version [<plugin>]        the running copy's version, then the cached one
#   plugin-update.sh [update] [<plugin>[@<marketplace>]]
#                                              run `claude plugin update --json <plugin>@<marketplace>`
#                                              (default maxine-agents), report the cached version before and
#                                              after, print the /reload-plugins reminder. Never accepts
#                                              a marketplace-declared command itself: it prints it.
# A session cannot run /reload-plugins itself: update asks for it, exits 0 only when the update succeeded.
# Knobs: minPluginVersion, pluginVersion.marketplace; CLAUDE_BIN (tests); PLUGIN_UPDATE_TIMEOUT (300 s).
set -u

_pu_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pu_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_pu_dir/../lib/plugin-version.sh"
# shellcheck source=/dev/null
. "$_pu_dir/../lib/bounded.sh"

die() { echo "plugin-update: $*" >&2; exit 2; }

cmd="${1:-update}"
case "$cmd" in
    check|version|update) shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    -*) die "unknown option '$cmd' (usage: plugin-update.sh {check [--card <specs>]|version [<plugin>]|[update] [<plugin>[@<marketplace>]]})" ;;
    *) cmd=update ;;
esac

case "$cmd" in
check)
    if [ "${1:-}" = "--card" ]; then
        [ -n "${2:-}" ] || die "check --card needs the card's minPlugin specs"
        specs=$(devloop_min_specs "$2")
        subject="this card (minPlugin)"
    else
        specs=$(devloop_repo_min_specs)
        subject="this repo (minPluginVersion)"
    fi
    if [ -z "$specs" ]; then
        echo "plugin-update: no minimum plugin version set (installed $_DL_PV_DEFAULT_PLUGIN $(devloop_installed_version "$_DL_PV_DEFAULT_PLUGIN" || echo unknown))"
        exit 0
    fi
    if devloop_min_unmet_lines "$subject" "$specs"; then
        exit 1
    fi
    echo "plugin-update: ok -- the installed plugins meet $(printf '%s' "$specs" | paste -sd' ' -)"
    exit 0
    ;;
version)
    plugin="${1:-$_DL_PV_DEFAULT_PLUGIN}"
    run=$(devloop_installed_version "$plugin" 2>/dev/null) || run="unknown"
    cached=$(devloop_cached_version "$plugin" 2>/dev/null) || cached="not installed"
    echo "$plugin running=$run cached=$cached"
    exit 0
    ;;
esac

# --- update ---------------------------------------------------------------------
target="${1:-$_DL_PV_DEFAULT_PLUGIN}"
plugin="${target%%@*}"
case "$plugin" in ''|*[!A-Za-z0-9._-]*) die "not a plugin name: '$target'" ;; esac
if [ "$target" = "$plugin" ]; then
    mkt=$(devloop_plugin_marketplace "$plugin"); rc=$?
    if [ "$rc" -eq 3 ]; then
        echo "plugin-update: $_DL_PV_NO_RECORD_ADVICE" >&2
        exit 1
    fi
    [ "$rc" -eq 0 ] || die "cannot tell which marketplace $plugin comes from: pass <plugin>@<marketplace>"
    target="$plugin@$mkt"
fi
mkt="${target#*@}"
case "$mkt" in ''|*[!A-Za-z0-9._-]*) die "not a marketplace name: '$mkt'" ;; esac

claude_bin="${CLAUDE_BIN:-claude}"
command -v "$claude_bin" >/dev/null 2>&1 \
    || die "the claude CLI is not on PATH: run \`claude plugin update $target\` where it is, then \`/reload-plugins\`"

old=$(devloop_cached_version "$plugin" 2>/dev/null) || old="not installed"
running=$(devloop_installed_version "$plugin" 2>/dev/null) || running="unknown"
out=$(devloop_bounded "${PLUGIN_UPDATE_TIMEOUT:-300}" "$claude_bin" plugin update --json "$target" </dev/null 2>&1)
rc=$?
new=$(devloop_cached_version "$plugin" 2>/dev/null) || new="not installed"

[ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/  claude: /'
if [ "$rc" -ne 0 ]; then
    case "$out" in
        *shownCommand*)
            echo "plugin-update: the update of $target needs a marketplace-declared command confirmed by a person: run \`claude plugin update $target\` yourself, then \`/reload-plugins\`" >&2 ;;
        *)
            echo "plugin-update: \`claude plugin update $target\` failed (exit $rc); the cached version is still $old" >&2 ;;
    esac
    exit 1
fi
if [ "$old" = "$new" ]; then
    echo "plugin-update: $target is already at $new (cached); this session runs $running"
else
    echo "plugin-update: $target updated $old -> $new (cached); this session still runs $running"
fi
if [ "$running" != "$new" ]; then
    echo "plugin-update: run \`/reload-plugins\` to load $new into this session (a session cannot reload itself)"
else
    echo "plugin-update: this session already runs $new; \`/reload-plugins\` is only needed if another session runs an older copy"
fi
exit 0
