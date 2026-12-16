# shellcheck shell=bash
# lib/deps.sh — devloop dependency-tier probes. SOURCED, not executed: no `set -e`/`set -u` (it would
# leak into the caller's shell; same convention as lib/config.sh). bash-3.2 safe: no `declare -A`,
# no `mapfile`, no `${var^^}`, no process substitution. Vendored BYTE-IDENTICALLY into every scripted
# plugin (tests/check-config-lib-sync.sh). Contract: docs/config-spec.md's Dependencies section.
# The zero-dependency floor: the maxine-agents CORE runs on git + bash 3.2 alone (plus the OS's own base
# toolchain: sed/awk/grep/coreutils). Past it, gh, jq, node and swiftlint are DECLARED, PROBED,
# gracefully-degrading accelerators.
# API: devloop_probe <tool> (rc 0 iff <tool> resolves on PATH; a cached `command -v`, with a fixed
# enumerated tool -> variable map and no eval; an unknown tool probes correctly, uncached) and
# devloop_deps_table (prints the tiers, each accelerator's probed state, what it unlocks, its fallback).

# devloop_probe <tool> — cached `command -v <tool>` check. rc 0 iff <tool>
# is on PATH. Caches per-tool in an exported var (child processes that
# re-source this file skip the probe too) for the small enumerated set of
# tools this file cares about; anything else probes fresh every call.
devloop_probe() {
    local tool="${1:-}" varname cached
    [ -z "$tool" ] && return 1
    case "$tool" in
        git) varname=_MAXINE_AGENTS_PROBE_GIT ;;
        bash) varname=_MAXINE_AGENTS_PROBE_BASH ;;
        gh) varname=_MAXINE_AGENTS_PROBE_GH ;;
        jq) varname=_MAXINE_AGENTS_PROBE_JQ ;;
        node) varname=_MAXINE_AGENTS_PROBE_NODE ;;
        swiftlint) varname=_MAXINE_AGENTS_PROBE_SWIFTLINT ;;
        *)
            command -v "$tool" >/dev/null 2>&1
            return $?
            ;;
    esac
    eval "cached=\${${varname}:-}"
    if [ -z "$cached" ]; then
        if command -v "$tool" >/dev/null 2>&1; then
            cached=1
        else
            cached=0
        fi
        eval "${varname}=\$cached"
        eval "export ${varname}"
    fi
    [ "$cached" = "1" ]
}

# _devloop_deps_state <tool> — "present" or "absent", for display.
_devloop_deps_state() {
    if devloop_probe "$1"; then
        printf 'present'
    else
        printf 'absent'
    fi
}

# devloop_deps_table — print the dependency-tier table. One row per
# accelerator, PROBED (not just described): tool name, current state,
# what it unlocks, and what happens without it. The floor (git, bash)
# prints unconditionally — this repo's own scripts can't run at all
# without them, so probing them is a formality, not a real branch point.
devloop_deps_table() {
    printf '%s\n' "maxine-agents dependency tiers:"
    printf '%s\n' "  floor (always on):"
    printf '    %-10s %s\n' "git" "version control + the claims/worktree/config-resolution plane"
    printf '    %-10s %s\n' "bash" "every hook/script/skill (targets 3.2 -- macOS's stock shell)"
    printf '%s\n' "  accelerators (probed, degrade gracefully when absent):"
    printf '    %-10s %-8s %s\n' "gh" "$(_devloop_deps_state gh)" "Issues kanban (else: files backend)"
    printf '    %-10s %-8s %s\n' "jq" "$(_devloop_deps_state jq)" "config resolver fast path (else: awk parser)"
    printf '    %-10s %-8s %s\n' "node" "$(_devloop_deps_state node)" "analyzer/health/MCP servers (else: skipped, noted)"
    printf '    %-10s %-8s %s\n' "perl" "$(_devloop_deps_state perl)" "time box under network git calls; the redaction guard's command reader (else: unbounded waits, redaction cannot read a command)"
    printf '    %-10s %-8s %s\n' "swiftlint" "$(_devloop_deps_state swiftlint)" "lint leg of the gate (else: skipped, noted)"
}
