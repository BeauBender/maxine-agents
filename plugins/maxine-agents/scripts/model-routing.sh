#!/bin/bash
# scripts/model-routing.sh -- model-tier routing for the orchestrator. SOURCED for its functions, or run as a CLI:
#   scripts/model-routing.sh route <complexity> [override]
#   scripts/model-routing.sh card-model <card-file>
#   scripts/model-routing.sh top-tier
# The orchestrator (best-available TOP tier) routes implementation to the cheapest adequate model: trivial->haiku,
# standard->sonnet, complex->top-tier (which decomposes into implementer-ready child cards, which re-route). A
# card's `model:` front-matter forces a model (override); `model: opus` means "top tier". It is a ROUTING HINT,
# distinct from `requires:` (host capabilities, kanban-lib.sh): routing picks WHICH model implements, `requires:`
# WHETHER an agent may pull the card. Top tier resolves via `devloop_config topTier` (fallback "opus", as
# defaults.json): both the complex route and an `opus` override go through it, the haiku/sonnet tiers never do.
# No `set -e` at file scope: this file is sourced and `set -e` would leak into the caller's shell; functions
# signal errors with explicit non-zero returns.

_mr_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_mr_dir/kanban-lib.sh"   # card_field (front-matter reader); pulls in the config resolver (lib/config.sh) too

_mr_valid_model() {
    case "$1" in haiku|sonnet|opus|fable) return 0 ;; *) return 1 ;; esac
}

# top_tier -- the best-available TOP tier for the judgment stages. Resolves
# via the config seam: env MAXINE_AGENTS_TOPTIER > repo .claude/maxine-agents.json's
# topTier > this plugin's defaults.json topTier ("opus") > the literal
# "opus" fallback below (belt-and-suspenders alongside defaults.json). This
# only resolves the TOP slot; the cheap implementer tiers (sonnet/haiku) are
# unaffected by whatever topTier is configured.
top_tier() {
    devloop_config topTier "opus"
}

# route_model <complexity> [override] -- print "<tier> <decompose>".
#   tier      in haiku|sonnet|opus|fable  (the implementer model)
#   decompose in yes|no                   (yes => top tier splits into child cards first)
# A non-empty override forces "<override> no". Invalid input => non-zero (fail closed).
route_model() {
    local complexity="${1:-}" override="${2:-}"
    if [ -n "$override" ]; then
        _mr_valid_model "$override" || {
            echo "model-routing: invalid model override '$override' (haiku|sonnet|opus|fable)" >&2
            return 1
        }
        # `opus` is shorthand for "top tier" -- resolve through top_tier() so
        # a `model: opus` card runs on the configured top tier. An explicit
        # `fable`/`sonnet`/`haiku` override is taken literally.
        [ "$override" = "opus" ] && override="$(top_tier)"
        printf '%s %s\n' "$override" "no"
        return 0
    fi
    case "$complexity" in
        trivial)  printf '%s %s\n' "haiku"  "no"  ;;
        standard) printf '%s %s\n' "sonnet" "no"  ;;
        complex)  printf '%s %s\n' "$(top_tier)" "yes" ;;
        *) echo "model-routing: invalid complexity '$complexity' (trivial|standard|complex)" >&2
           return 1 ;;
    esac
}

# card_model <file> -- the card's `model:` front-matter value (empty if absent).
card_model() {
    card_field "$1" model
}

# CLI dispatch -- only when executed directly, never when sourced.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    set -eu
    _cmd="${1:-}"; shift || true
    case "$_cmd" in
        route)      route_model "$@" ;;
        card-model) card_model "$@" ;;
        top-tier)   top_tier ;;
        *) echo "usage: model-routing.sh {route <complexity> [override]|card-model <file>|top-tier}" >&2
           exit 2 ;;
    esac
fi
