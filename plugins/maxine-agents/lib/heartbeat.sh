# shellcheck shell=bash
# lib/heartbeat.sh — plugin-hook liveness heartbeat.
# SOURCED, not executed: no `set -e`/`set -u` here (it would leak into the caller's shell). bash-3.2 safe:
# no `declare -A`, no `mapfile`, no `${var^^}`, no process substitution. Requires lib/config.sh sourced.
# maxine-agents ONLY: NOT vendored into swift-gates/swift-craft the way lib/config.sh, devloop-json.awk and
# deps.sh are (tests/check-config-lib-sync.sh does not cover it); swift-gates' hooks reach it via
# `devloop_plugin_root maxine-agents`.
# Call site: one line right after a hook's `devloop_enabled || exit 0`; a beat proves the HOOK ITSELF is
# registered and running for this repo (check-pre-pr.sh and guard-risk-tier.sh beat only for a matched command).
# devloop_heartbeat <hook-name>: best-effort, SILENT, append-only, NEVER fails the caller (always rc 0);
# appends {"ts":<epoch-seconds>,"hook":"<hook-name>"} to <main-checkout>/.claude/.plugin-hook-heartbeat.jsonl
# (tier-c, gitignored; scripts/check-plugin-infra.sh reads it). Contract: docs/config-spec.md "Plugin-hook liveness".
devloop_heartbeat() {
    local hook="${1:-}" root dir ts
    [ -n "$hook" ] || return 0
    root=$(_devloop_repo_root 2>/dev/null)
    [ -n "${root:-}" ] || return 0
    dir="$root/.claude"
    mkdir -p "$dir" 2>/dev/null
    ts=$(date +%s 2>/dev/null)
    [ -n "${ts:-}" ] || ts=0
    printf '{"ts":%s,"hook":"%s"}\n' "$ts" "$hook" >> "$dir/.plugin-hook-heartbeat.jsonl" 2>/dev/null
    return 0
}
