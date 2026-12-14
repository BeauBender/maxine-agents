#!/usr/bin/env bash
# setup-shared-memory.sh — idempotent symlink bridge: the harness per-repo memory dir ->
# <repo>/.claude/memory/ (the git-tracked canonical store).
#
# On-switch: devloop_enabled AND memory.shared must be "true" (default false: declining leaves
# memories machine-local; see docs/config-spec.md). Run once at clone/init time; also wired as a
# PreToolUse self-heal hook (hooks.json) so any session on any machine repairs or creates the symlink.
#
# Usage: setup-shared-memory.sh [--hook]   (--hook: drain the hook payload)
# Bash-3.2-safe (macOS stock shell). Always exits 0.
set -uo pipefail

_ssm_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ssm_dir/../lib/config.sh"

devloop_enabled || exit 0
[ "$(devloop_config memory.shared false)" = "true" ] || exit 0

# Drain the hook payload only when invoked as a hook (hooks.json passes
# --hook; the harness closes that pipe). A plain caller -- init-generate.sh,
# an agent's Bash tool -- may hold stdin open forever, and draining it there
# blocks indefinitely.
if [ "${1:-}" = "--hook" ]; then
    cat >/dev/null 2>&1 || true
fi

main_root=$(_devloop_repo_root) || exit 0
[ -n "$main_root" ] || exit 0

target="$main_root/.claude/memory"

# Derive the harness per-repo key: repo root path with non-alphanumerics -> '-'.
key=$(echo "$main_root" | sed 's/[^a-zA-Z0-9]/-/g')
harness_mem="$HOME/.claude/projects/$key/memory"

# Fast path: already pointing to the right place.
if [ -L "$harness_mem" ]; then
    existing=$(readlink "$harness_mem" 2>/dev/null || true)
    if [ "$existing" = "$target" ]; then
        echo "setup-shared-memory: ok"
        exit 0
    fi
fi

echo "setup-shared-memory: linking $harness_mem -> $target"

mkdir -p "$(dirname "$harness_mem")"
mkdir -p "$target"

if [ -d "$harness_mem" ] && [ ! -L "$harness_mem" ]; then
    # Real directory: back it up, never delete real content.
    bak="${harness_mem}.bak.$(date -u +%Y%m%dT%H%M%SZ)"
    # Two backups inside one second must not collide (mv would nest the dir).
    if [ -e "$bak" ]; then bak="$bak.$$"; fi
    echo "setup-shared-memory: backing up real dir to $bak"
    if mv "$harness_mem" "$bak"; then
        # backing up alone silently drops the harness's existing memories
        # out of context (the harness path now resolves to $target). Migrate
        # them: topic files copy in without overwriting a same-name file
        # (explicit existence test -- `cp -n` exit codes differ between GNU
        # and BSD), and MEMORY.md index lines the target lacks are appended.
        # The backup is kept; nothing is deleted.
        migrated=0
        for f in "$bak"/*.md; do
            [ -f "$f" ] || continue
            name=$(basename "$f")
            [ "$name" = "MEMORY.md" ] && continue
            [ -e "$target/$name" ] && continue
            if cp "$f" "$target/$name" 2>/dev/null; then
                migrated=$((migrated + 1))
            fi
        done
        if [ -f "$bak/MEMORY.md" ]; then
            if [ ! -e "$target/MEMORY.md" ]; then
                if cp "$bak/MEMORY.md" "$target/MEMORY.md" 2>/dev/null; then
                    migrated=$((migrated + 1))
                fi
            else
                added=0
                while IFS= read -r line || [ -n "$line" ]; do
                    case "$line" in ''|'#'*) continue ;; esac   # blank / header
                    grep -qxF -- "$line" "$target/MEMORY.md" 2>/dev/null && continue
                    # Make sure the last existing line is newline-terminated.
                    if [ -s "$target/MEMORY.md" ] && [ -n "$(tail -c1 "$target/MEMORY.md" 2>/dev/null)" ]; then
                        printf '\n' >> "$target/MEMORY.md"
                    fi
                    printf '%s\n' "$line" >> "$target/MEMORY.md" && added=$((added + 1))
                done < "$bak/MEMORY.md"
                if [ "$added" -gt 0 ]; then migrated=$((migrated + 1)); fi
            fi
        fi
        echo "setup-shared-memory: migrated $migrated file(s) from $bak"
    fi
elif [ -L "$harness_mem" ]; then
    # Wrong/dangling symlink: remove only the link.
    rm "$harness_mem"
fi

ln -s "$target" "$harness_mem"
echo "setup-shared-memory: done — $harness_mem -> $target"
exit 0
