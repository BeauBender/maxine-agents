#!/bin/bash
# tests/check-vsm.sh -- selftest for plugins/maxine-agents/scripts/vsm.sh
# (AI-team V1): the value-stream JSONL emitter.
#
#   - record shape: {"ts",...,"event":"phase"|"mark","card","phase","actor"}
#     with actor = <machine token>/agent/<sid> (lib/session-id.sh).
#   - k=v typing: bare integers emit as JSON numbers, everything else as
#     strings; values may contain '=' (split on the FIRST '=' only).
#   - gating: devloop_enabled (no .claude/maxine-agents.json => zero bytes) AND
#     vsm.enabled ("false" silences; absent => defaults.json's true).
#   - THE TIER-C COVERAGE GUARD: on the default in-repo path an emit only
#     writes when .claude/.vsm.jsonl is actually gitignored -- a fixture
#     with no gitignore stays byte-clean (the LOOP25 class); adding the
#     .claude/.*.jsonl pattern turns emits on. VSM_LOG bypasses the guard.
#   - retention rotation drops lines older than VSM_RETAIN_DAYS.
#   - best-effort: an unwritable destination and missing args are silent
#     rc-0 no-ops.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# LOOP361: the published identity is <machine token>/agent/<id>, never host/user.
devloop_machine_token() ( . "$repo_root/plugins/maxine-agents/lib/session-id.sh"; devloop_machine_token )
plugin_root="$repo_root/plugins/maxine-agents"
vsm="$plugin_root/scripts/vsm.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-vsm-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
# LOOP361: the machine token lives under HOME; keep it (and its mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}
check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (must NOT contain [$2], got [$3])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

# =============================================================================
# Fixtures.
# =============================================================================
on="$tmp/repo-on"
make_fixture_repo "$on" '{"enabled":true,"kanban":{"source":"files"}}'
off="$tmp/repo-off"
make_fixture_repo "$off" '{"enabled":true,"vsm":{"enabled":false}}'
bare_repo="$tmp/repo-no-devloop"
make_fixture_repo "$bare_repo"

log="$tmp/vsm.jsonl"

# =============================================================================
# 1. Record shape + typing (VSM_LOG override).
# =============================================================================
(cd "$on" && VSM_LOG="$log" "$vsm" phase FIX7 pull via=claim-card tokens=123 model=sonnet note=a=b); rc=$?
[ "$rc" -eq 0 ] && report "phase emit exits 0" 0 || report "phase emit exits 0 (rc=$rc)" 1
line=$(cat "$log" 2>/dev/null)
check_contains "record carries event:phase" '"event":"phase"' "$line"
check_contains "record carries the card" '"card":"FIX7"' "$line"
check_contains "record carries the phase" '"phase":"pull"' "$line"
check_contains "record carries a ts" '"ts":"' "$line"
check_contains "actor is the 3-part session identity" "\"actor\":\"$(devloop_machine_token)/agent/" "$line"
check_contains "bare-integer value emits as a JSON number" '"tokens":123' "$line"
check_contains "non-integer value emits as a JSON string" '"model":"sonnet"' "$line"
check_contains "a value may contain '=' (first-= split)" '"note":"a=b"' "$line"
check_contains "via lands as a plain field" '"via":"claim-card"' "$line"

(cd "$on" && VSM_LOG="$log" "$vsm" mark FIX7 merged pr=42)
check_contains "mark emit carries event:mark" '"event":"mark"' "$(tail -1 "$log")"
check_contains "mark emit carries a numeric pr" '"pr":42' "$(tail -1 "$log")"

# =============================================================================
# 2. Gating.
# =============================================================================
offlog="$tmp/off.jsonl"
(cd "$off" && VSM_LOG="$offlog" "$vsm" phase FIX1 pull); rc=$?
[ "$rc" -eq 0 ] && report "vsm.enabled=false: emit still exits 0" 0 || report "vsm.enabled=false: emit exits 0 (rc=$rc)" 1
[ ! -e "$offlog" ] && report "vsm.enabled=false: zero bytes written" 0 \
    || report "vsm.enabled=false: nothing should be written (got: $(cat "$offlog"))" 1

nolog="$tmp/nodevloop.jsonl"
(cd "$bare_repo" && VSM_LOG="$nolog" "$vsm" phase FIX1 pull)
[ ! -e "$nolog" ] && report "no maxine-agents.json: zero bytes written (on-switch honored)" 0 \
    || report "no maxine-agents.json: nothing should be written" 1

# =============================================================================
# 3. The tier-c coverage guard (default path).
# =============================================================================
before=$(git -C "$on" status --porcelain)
(cd "$on" && "$vsm" phase FIX2 pull); rc=$?
[ "$rc" -eq 0 ] && report "unignored default path: emit exits 0" 0 || report "unignored default path rc (rc=$rc)" 1
[ ! -e "$on/.claude/.vsm.jsonl" ] && report "unignored default path: NOTHING written" 0 \
    || report "unignored default path must not be written (LOOP25 class)" 1
after=$(git -C "$on" status --porcelain)
[ "$before" = "$after" ] && report "unignored default path: tree byte-identical" 0 \
    || report "tree changed: [$after] vs [$before]" 1

printf '.claude/.*.jsonl\n' >> "$on/.gitignore"
(cd "$on" && "$vsm" phase FIX2 pull)
[ -s "$on/.claude/.vsm.jsonl" ] && report "gitignored default path: emit lands" 0 \
    || report "gitignored default path: emit should land" 1
check_contains "default-path record is well-formed" '"phase":"pull"' "$(cat "$on/.claude/.vsm.jsonl")"

# =============================================================================
# 4. Rotation.
# =============================================================================
rotlog="$tmp/rot.jsonl"
printf '{"ts":"2000-01-01T00:00:00Z","event":"phase","card":"OLD1","phase":"pull"}\n' > "$rotlog"
(cd "$on" && VSM_LOG="$rotlog" "$vsm" phase NEW1 pull)
rot_content=$(cat "$rotlog")
check_not_contains "rotation drops a line older than the retention window" "OLD1" "$rot_content"
check_contains "rotation keeps the fresh line" "NEW1" "$rot_content"

# =============================================================================
# 5. Best-effort no-ops.
# =============================================================================
(cd "$on" && VSM_LOG="/dev/null/nope/x.jsonl" "$vsm" phase FIX3 pull) >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && report "unwritable destination is a silent rc-0 no-op" 0 \
    || report "unwritable destination must be rc 0 (rc=$rc)" 1
(cd "$on" && VSM_LOG="$tmp/never.jsonl" "$vsm" phase) >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$tmp/never.jsonl" ] \
    && report "missing args: silent rc-0 no-op, nothing written" 0 \
    || report "missing args must be a silent no-op (rc=$rc)" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-vsm: ok (all checks passed)"
    exit 0
fi
echo "check-vsm: $fail check(s) failed" >&2
exit 1
