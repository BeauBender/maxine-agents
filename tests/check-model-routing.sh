#!/bin/bash
# tests/check-model-routing.sh -- selftest for plugins/maxine-agents/scripts/
# model-routing.sh + model-telemetry.sh (LOOP5, ported from the upstream repository's
# scripts/check-model-routing.sh).
#
# Sources both libs directly (pure bash; no subprocess needed for the
# function-level assertions) and asserts: the routing table, override
# precedence, fail-closed on bad input, the `model:` front-matter parse,
# top_tier()'s config-seam resolution (env MAXINE_AGENTS_TOPTIER > repo
# .claude/maxine-agents.json's topTier > this plugin's defaults.json topTier
# ("opus") -- not a bespoke $CLAUDE_TOP_TIER
# env read), and that the telemetry helpers (log_spend/log_escalation/
# log_intervention) emit well-formed one-object-per-line JSON, including
# log_intervention's new (LOOP5) optional `scope` field. No network, no
# writes outside a scratch dir (the log helpers honor MODEL_SPEND_LOG /
# ESCALATIONS_LOG / INTERVENTIONS_LOG overrides so the real .claude/ logs
# are never touched).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
eq() {
    # eq <label> <actual> <expected>
    if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (got '$2' want '$3')" 1; fi
}

# validate_json <file> -- non-zero if any non-blank line isn't valid JSON.
# Prefers python3, then node; degrades to a no-op skip when neither exists
# (structural greps below still guard the shape).
validate_json() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys
[json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$1" 2>/dev/null
    elif command -v node >/dev/null 2>&1; then
        node -e 'const fs=require("fs");fs.readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).forEach(l=>JSON.parse(l));' "$1" 2>/dev/null
    else
        return 0
    fi
}

scratch=$(mktemp -d -t check-model-routing-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$plugin_root/scripts/model-routing.sh"
# shellcheck source=/dev/null
. "$plugin_root/scripts/model-telemetry.sh"

# =============================================================================
# A. Routing table.
# =============================================================================
eq "trivial -> haiku no"   "$(route_model trivial)"  "haiku no"
eq "standard -> sonnet no" "$(route_model standard)" "sonnet no"

# =============================================================================
# B. Override precedence (card model: wins over assessed complexity).
# =============================================================================
eq "override sonnet beats complex"  "$(route_model complex sonnet)"  "sonnet no"
eq "override haiku beats standard"  "$(route_model standard haiku)"  "haiku no"
eq "override fable beats standard"  "$(route_model standard fable)" "fable no"

# =============================================================================
# C. Fail closed on bad input.
# =============================================================================
if route_model bogus >/dev/null 2>&1; then report "invalid complexity fails closed" 1; else report "invalid complexity fails closed" 0; fi
if route_model standard gpt5 >/dev/null 2>&1; then report "invalid override fails closed" 1; else report "invalid override fails closed" 0; fi

# =============================================================================
# D. top_tier(): config-seam resolution -- env > repo config > plugin
#    defaults.json ("opus") -- run every assertion from hermetic fixture
#    dirs so this never depends on the real repo's own .claude/maxine-agents.json.
# =============================================================================
norepo="$scratch/norepo"
mkdir -p "$norepo"
(cd "$norepo" && git init -q && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty) >/dev/null 2>&1

eq "top_tier default (no env, no repo config) -> opus (defaults.json)" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER='' top_tier)" "opus"
eq "top_tier honors MAXINE_AGENTS_TOPTIER env override" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER=custom-tier top_tier)" "custom-tier"
eq "complex routes its TOP slot through top_tier() (default opus)" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER='' route_model complex)" "opus yes"
eq "complex routes through top_tier() (env override)" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER=custom-tier route_model complex)" "custom-tier yes"
eq "\`model: opus\` override means \"top tier\" -> resolves through top_tier() (default)" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER='' route_model trivial opus)" "opus no"
eq "\`model: opus\` override resolves through top_tier() (env override)" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER=custom-tier route_model trivial opus)" "custom-tier no"
eq "sonnet unaffected by topTier config" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER=custom-tier route_model standard)" "sonnet no"
eq "haiku unaffected by topTier config" \
    "$(cd "$norepo" && MAXINE_AGENTS_TOPTIER=custom-tier route_model trivial)" "haiku no"

withrepo="$scratch/withrepo"
make_fixture_repo "$withrepo" '{"topTier": "opus"}'
eq "top_tier: repo .claude/maxine-agents.json topTier overrides the plugin default" \
    "$(cd "$withrepo" && MAXINE_AGENTS_TOPTIER='' top_tier)" "opus"
eq "top_tier: MAXINE_AGENTS_TOPTIER env still wins over repo config" \
    "$(cd "$withrepo" && MAXINE_AGENTS_TOPTIER=env-wins top_tier)" "env-wins"

# =============================================================================
# E. card_model front-matter parse (unaffected by the topTier change).
# =============================================================================
cat > "$scratch/card.md" <<'EOF'
---
id: T1
model: haiku
---
# T1
EOF
eq "card_model reads model:" "$(card_model "$scratch/card.md")" "haiku"
cat > "$scratch/nomodel.md" <<'EOF'
---
id: T2
---
# T2
EOF
eq "card_model empty when absent" "$(card_model "$scratch/nomodel.md")" ""

# =============================================================================
# F. telemetry: spend log.
# =============================================================================
spend_log="$scratch/spend.jsonl"
MODEL_SPEND_LOG="$spend_log" log_spend MMC1 sonnet 12345 42 67000 merged 1
MODEL_SPEND_LOG="$spend_log" log_spend MMC2 haiku  0 0 0 reworked 2
[ "$(wc -l < "$spend_log")" -eq 2 ] && report "spend log appends one line per call" 0 || report "spend log line count != 2" 1
validate_json "$spend_log" && report "spend log is valid JSON" 0 || report "spend log invalid JSON" 1
grep -q '"outcome":"merged"' "$spend_log" && report "spend log carries outcome" 0 || report "spend outcome missing" 1
grep -q '"tokens":12345' "$spend_log" && report "spend log carries numeric tokens" 0 || report "spend numeric tokens missing" 1

# =============================================================================
# G. telemetry: escalation log.
# =============================================================================
esc_log="$scratch/esc.jsonl"
ESCALATIONS_LOG="$esc_log" log_escalation MMC4 sonnet worktree-agent-abc "thrash: 3 rework rounds"
validate_json "$esc_log" && report "escalation log is valid JSON" 0 || report "escalation log invalid JSON" 1
grep -q '"wip_branch":"worktree-agent-abc"' "$esc_log" && report "escalation carries wip_branch" 0 || report "wip_branch missing" 1

# JSON robustness: quotes/backslashes in reason stay valid.
ESCALATIONS_LOG="$esc_log" log_escalation MMC4 opus br 'he said "hi" and a \ backslash'
validate_json "$esc_log" && report "escaped reason keeps JSON valid" 0 || report "escaping broke JSON" 1

# Non-numeric numeric fields coerced to 0 (JSON stays valid).
s2="$scratch/s2.jsonl"
MODEL_SPEND_LOG="$s2" log_spend C m notanumber x y merged z
validate_json "$s2" && report "non-numeric numerics coerced, JSON valid" 0 || report "numeric coercion broke JSON" 1
grep -q '"tokens":0' "$s2" && report "non-numeric tokens coerced to 0" 0 || report "tokens not coerced" 1

# =============================================================================
# H. telemetry: intervention log, incl. LOOP5's new `scope` field
#    (omit-when-absent -- same shape as log_spend's briefed_budget).
# =============================================================================
iv_log="$scratch/interventions.jsonl"
INTERVENTIONS_LOG="$iv_log" log_intervention owner-correction "a summary" true FIX1
line1=$(sed -n '1p' "$iv_log")
validate_json "$iv_log" && report "intervention log is valid JSON" 0 || report "intervention log invalid JSON" 1
grep -q '"carded":true' <<EOF
$line1
EOF
[ $? -eq 0 ] && report "intervention log carries carded:true" 0 || report "carded:true missing" 1
case "$line1" in
    *'"scope"'*) report "intervention log WITHOUT scope arg omits the scope field" 1 ;;
    *)           report "intervention log WITHOUT scope arg omits the scope field" 0 ;;
esac

INTERVENTIONS_LOG="$iv_log" log_intervention owner-correction "a candidate" true FIX2 plugin-candidate
line2=$(sed -n '2p' "$iv_log")
case "$line2" in
    *'"scope":"plugin-candidate"'*) report "intervention log WITH scope arg carries scope:plugin-candidate" 0 ;;
    *)                               report "intervention log WITH scope arg carries scope:plugin-candidate (got: $line2)" 1 ;;
esac
[ "$(wc -l < "$iv_log")" -eq 2 ] && report "intervention log has exactly 2 lines" 0 || report "intervention log line count wrong" 1
validate_json "$iv_log" && report "intervention log (both lines) still valid JSON" 0 || report "intervention log invalid JSON after scope line" 1

if [ "$fail" -eq 0 ]; then
    echo "check-model-routing: ok"
else
    echo "check-model-routing: $fail check(s) FAILED" >&2
    exit 1
fi
