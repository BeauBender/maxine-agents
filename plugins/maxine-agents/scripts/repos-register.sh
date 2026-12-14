#!/bin/bash
# scripts/repos-register.sh -- idempotently register a repo root in the per-machine cross-repo
# registry `~/.claude/maxine-agents/repos.list`, which scripts/xrepo-telemetry.sh walks to find sibling
# repos' JSONL telemetry.
#
# Usage: repos-register.sh [PATH]   (PATH defaults to the ambient repo's main-checkout root)
# PATH is normalized to an absolute, symlink-resolved form before comparing against existing lines,
# so a re-run is a silent no-op once registered. The registry is per-machine state, deliberately not
# repo-owned: no single repo is the right place to own "which other repos exist on this machine".
# MAXINE_AGENTS_REPOS_LIST overrides the registry path (tests only).
# bash-3.2-safe.
set -eu

die() { printf 'repos-register: %s\n' "$*" >&2; exit 1; }

target="${1:-}"

if [ -z "$target" ]; then
    _rr_dir=$(cd "$(dirname "$0")" && pwd)
    # shellcheck source=/dev/null
    . "$_rr_dir/kanban-lib.sh"
    target=$(_kanban_repo_root) || die "not inside a git repo -- pass an explicit PATH"
fi

[ -d "$target" ] || die "not a directory: $target"
target=$(cd "$target" && pwd) || die "cannot resolve: $target"

# shellcheck source=/dev/null
. "$(cd "$(dirname "$0")" && pwd)/../lib/home-dir.sh"
# devloop_home_dir is the old folder while only that exists, so a register never splits the state
list="${MAXINE_AGENTS_REPOS_LIST:-$(devloop_home_dir)/repos.list}"
mkdir -p "$(dirname "$list")"
touch "$list"

if grep -qxF "$target" "$list" 2>/dev/null; then
    echo "repos-register: already registered: $target"
    exit 0
fi

printf '%s\n' "$target" >> "$list"
echo "repos-register: registered $target (${list})"
