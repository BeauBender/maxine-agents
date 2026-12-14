#!/bin/bash
# tests/check-manifest-complete.sh -- LOOP24. Manifest-ROT guard: catches a
# plugin's manifest.txt (plugins/<name>/manifest.txt -- see
# plugins/maxine-agents/scripts/check-plugin-infra.sh's content-verify leg)
# drifting out of sync with the repo structure it's supposed to describe --
# a new hook lands, nobody updates manifest.txt, and the installed-cache
# content-verify leg silently under-verifies forever.
#
# For each plugin with a manifest.txt, every path in four derived
# MUST-include buckets has to be LISTED there (a manifest MAY list more
# than this minimum -- entry-point scripts, skill docs, etc. -- just never
# less):
#   (a) every hooks/hooks.json-registered command (repo-relative, same
#       "${CLAUDE_PLUGIN_ROOT}/..." extraction idiom check-plugin-infra.sh
#       and check-command-refs.sh already use).
#   (b) every file another plugin's shell code reaches inside THIS
#       plugin's installed root via the devloop_plugin_root cross-plugin
#       seam (e.g. `dl_root=$(devloop_plugin_root dev-loop ...); ...
#       "$dl_root/lib/heartbeat.sh"` in a swift-gates hook -> dev-loop's
#       manifest.txt must list lib/heartbeat.sh). Two-pass per matching
#       source file: find the capture variable name on the
#       `VAR=$(devloop_plugin_root <target> ...)` line, then grep that
#       SAME file for "$VAR/<path>" / "${VAR}/<path>" occurrences.
#   (c) gate entry point templates reached the same cross-plugin way (e.g.
#       init-generate.sh resolving swift-gates' templates/ci-swift-gate.yml
#       via devloop_plugin_root swift-gates) -- naturally covered by (b)'s
#       generic mechanism; called out here because that is today's only
#       concrete instance and the LOOP24 card's own motivating example.
#   (d) every ${CLAUDE_PLUGIN_ROOT}/scripts/... (or hooks/..., lib/...)
#       reference in THIS plugin's own commands/*.md -- the "primary
#       command-line entry points (the scripts commands/*.md drive)"
#       manifest section's own self-described contract (LOOP69: this
#       section drifted silently because nothing derived a requirement
#       from a command-doc reference at all). Mined per LOOP28's lesson
#       (see check-doc-code-consistency.sh's pass 1 for the shell-file
#       version): a bare, unbackticked prose mention in running text is
#       NOT a call site and is dropped; a reference inside a fenced
#       ``` code block, or on a line carrying at least one backtick (an
#       inline-code command, however the surrounding list/sentence wraps
#       it), IS one. Markdown fences are detected by the literal ```
#       substring (an indented fence under a list item still toggles it;
#       column 0 is not required) -- LOOP69 found this the hard way: a
#       col-0-anchored fence check silently dropped every indented fence
#       in this repo's own command docs. _cmc_command_script_refs is the
#       miner; see its header for the exact algorithm.
#
# A plugin missing manifest.txt entirely is its own FAIL here (this check
# assumes all three ship one, per LOOP24's build) -- check-plugin-infra.sh
# is the one that tolerates a manifest-less INSTALLED CACHE (an older
# release), which is a different question from "does this repo's plugin
# ship one at all".
#
# No fixture lib needed: this validates THIS repo's real plugins/ tree
# directly, the same shape as tests/check-manifest-schemas.sh and
# tests/check-command-refs.sh.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

fail=0
plugin_count=0
required=0
cmd_script_required=0

fail_at() {
    echo "check-manifest-complete: FAIL — $1" >&2
    fail=1
}

# _cmc_extract_commands <hooks.json> -- one "command" value per line (same
# grep/sed idiom as check-plugin-infra.sh's _extract_commands).
_cmc_extract_commands() {
    grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$1" 2>/dev/null \
        | sed -E 's/.*"command"[[:space:]]*:[[:space:]]*"(.*)"$/\1/; s/^\\"//; s/\\"$//; s/\\"[[:space:]]+.*$//'
}

# _cmc_cross_plugin_reaches <target-plugin-name> -- one repo-relative path
# per line for every file this repo's shell code reaches inside
# <target-plugin-name>'s installed root via the devloop_plugin_root
# cross-plugin seam.
_cmc_cross_plugin_reaches() {
    local target="$1" f varname
    for f in $(grep -rl "devloop_plugin_root $target" "$repo_root/plugins" --include="*.sh" 2>/dev/null); do
        varname=$(grep -oE '[A-Za-z_][A-Za-z0-9_]*=\$\(devloop_plugin_root '"$target" "$f" 2>/dev/null \
            | head -1 | sed -E 's/=.*//')
        [ -n "$varname" ] || continue
        grep -oE '\$\{?'"$varname"'\}?/[A-Za-z0-9_./-]+' "$f" 2>/dev/null \
            | sed -E 's/^\$\{?'"$varname"'\}?\///'
    done | LC_ALL=C sort -u
}

# _cmc_command_script_refs <plugin_dir> -- one repo-relative path per line
# (scripts/..., hooks/..., or lib/... -- "${CLAUDE_PLUGIN_ROOT}/" stripped)
# for every CALL-SITE reference to one of those three dirs anywhere under
# <plugin_dir>/commands/*.md. bucket (d)'s miner; see the header comment
# above for why "call site" excludes a bare prose mention.
#
# Line-by-line per doc, tracking fenced-code-block state (any line
# containing the literal ``` substring toggles it -- deliberately NOT
# anchored to column 0: this repo's command docs fence code under list
# items, indented, and a col-0-only check silently drops those). A line
# outside a fence is mined only if it carries at least one backtick
# somewhere on it (an inline-code command -- LOOP28's comment-stripping
# lesson, adapted: a line with zero backticks, outside a fence, is prose
# and is skipped whole rather than pattern-matched). The extraction
# pattern itself requires at least one path-ish character after the
# scripts|hooks|lib directory and anchors the LAST character to
# [A-Za-z0-9_] (never captures a bare "scripts/" directory mention, and
# never swallows trailing sentence punctuation like the "." after
# "...kanban.sh\`." -- greedy backtracking drops it, same effect
# check-command-refs.sh's plainer pattern relies on quote/backtick
# characters outside its class for).
_cmc_command_script_refs() {
    local plugin_dir="$1" doc in_fence line
    [ -d "$plugin_dir/commands" ] || return 0
    for doc in $(find "$plugin_dir/commands" -type f -name '*.md' 2>/dev/null | LC_ALL=C sort); do
        [ -f "$doc" ] || continue
        in_fence=0
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                (*'```'*)
                    if [ "$in_fence" -eq 1 ]; then in_fence=0; else in_fence=1; fi
                    continue
                    ;;
            esac
            if [ "$in_fence" -eq 0 ]; then
                case "$line" in
                    (*'`'*) ;;
                    (*) continue ;;
                esac
            fi
            printf '%s\n' "$line" \
                | grep -oE '\$\{CLAUDE_PLUGIN_ROOT\}/(scripts|hooks|lib)/[A-Za-z0-9_./-]*[A-Za-z0-9_]'
        done < "$doc"
    done | sed -E 's#^\$\{CLAUDE_PLUGIN_ROOT\}/##' | LC_ALL=C sort -u
}

for plugin_dir in "$repo_root"/plugins/*/; do
    plugin_dir="${plugin_dir%/}"
    plugin=$(basename "$plugin_dir")
    manifest="$plugin_dir/manifest.txt"

    plugin_count=$((plugin_count + 1))
    if [ ! -f "$manifest" ]; then
        fail_at "$plugin: missing manifest.txt"
        continue
    fi

    # Manifest entries with ":x" stripped and comments/blank lines removed.
    entries=$(grep -v '^[[:space:]]*#' "$manifest" | grep -v '^[[:space:]]*$' | sed -E 's/:x[[:space:]]*$//')

    hooks_json="$plugin_dir/hooks/hooks.json"
    if [ -f "$hooks_json" ]; then
        commands=$(_cmc_extract_commands "$hooks_json" | LC_ALL=C sort -u)
        while IFS= read -r cmd; do
            [ -z "$cmd" ] && continue
            rel="${cmd#\$\{CLAUDE_PLUGIN_ROOT\}/}"
            required=$((required + 1))
            if ! printf '%s\n' "$entries" | grep -qxF "$rel"; then
                fail_at "$plugin: manifest.txt is missing '$rel' (registered in hooks/hooks.json)"
            fi
        done <<EOF
$commands
EOF
    fi

    reaches=$(_cmc_cross_plugin_reaches "$plugin")
    while IFS= read -r r; do
        [ -z "$r" ] && continue
        required=$((required + 1))
        if ! printf '%s\n' "$entries" | grep -qxF "$r"; then
            fail_at "$plugin: manifest.txt is missing '$r' (reached cross-plugin via devloop_plugin_root $plugin)"
        fi
    done <<EOF
$reaches
EOF

    cmd_refs=$(_cmc_command_script_refs "$plugin_dir")
    while IFS= read -r cr; do
        [ -z "$cr" ] && continue
        required=$((required + 1))
        cmd_script_required=$((cmd_script_required + 1))
        if ! printf '%s\n' "$entries" | grep -qxF "$cr"; then
            fail_at "$plugin: manifest.txt is missing '$cr' (driven by a \${CLAUDE_PLUGIN_ROOT} reference in commands/*.md)"
        fi
    done <<EOF
$cmd_refs
EOF
done

# A silently-broken miner (fence detection regresses to column-0-only, the
# backtick gate swallows everything, the extraction regex stops matching)
# must not read as "0 missing -- ok". 20 is a safe floor under the ~34
# command-driven scripts/hooks/lib references this repo's own commands/*.md
# carry today (dev-loop alone), the same margin-below-the-real-count idiom
# check-doc-code-consistency.sh's devloop_config miner floor uses.
if [ "$cmd_script_required" -lt 20 ]; then
    fail_at "the commands/*.md script-reference miner found only $cmd_script_required reference(s) -- expected >= 20; the miner is probably broken"
fi

if [ "$fail" -eq 0 ]; then
    echo "check-manifest-complete: ok ($plugin_count plugin(s), $required derived requirement(s) satisfied)"
    exit 0
fi
echo "check-manifest-complete: FAILED (see FAIL lines above)." >&2
exit 1
