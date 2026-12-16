# shellcheck shell=bash
# lib/normalize-title.sh — the ONE card-title normalizer (AI-team T1).
#
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe.
# maxine-agents-only (reached cross-plugin via `devloop_plugin_root maxine-agents`).
#
# Extracted verbatim from promote-card.sh's _pc_normalize_title so the
# promotion dedup guard and kanban-groom.sh's duplicate detection can
# NEVER disagree about what "the same title" means: lowercase, every
# non-alphanumeric run collapsed to a single space, trimmed. Both callers
# source this; neither carries its own copy.
#
#   devloop_normalize_title "ABC12 — Retry the Gate!"  ->  "abc12 retry the gate"

devloop_normalize_title() {
    printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' ' ' | tr -s ' ' | sed 's/^ *//;s/ *$//'
}
