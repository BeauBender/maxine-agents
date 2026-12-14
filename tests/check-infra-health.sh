#!/bin/bash
# tests/check-infra-health.sh -- selftest for
# plugins/maxine-agents/scripts/health/check-critical-infra.sh and
# check-orphan-infra.sh (LOOP6).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
critical="$plugin_root/scripts/health/check-critical-infra.sh"
orphan="$plugin_root/scripts/health/check-orphan-infra.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-infra-health-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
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

[ -x "$critical" ] || report "check-critical-infra.sh is executable" 1
[ -x "$orphan" ] || report "check-orphan-infra.sh is executable" 1

# ===========================================================================
# 1. Regression check: run BOTH against this repo's own REAL, shipped
#    plugins/maxine-agents -- every hooks.json command must resolve, and every
#    hooks/*.sh must be registered. This is the load-bearing assertion: it
#    fails the instant hooks.json and hooks/*.sh drift apart.
# ===========================================================================
out=$("$critical" - 2>&1)
report "check-critical-infra: green against the real, shipped plugin" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

out=$("$orphan" - 2>&1)
report "check-orphan-infra: green against the real, shipped plugin (no unregistered hooks/*.sh)" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 2. Fixture: a hooks.json referencing a script that doesn't exist -> RED.
# ===========================================================================
fx1="$tmp/fx1"
mkdir -p "$fx1/hooks" "$fx1/lib" "$fx1/scripts/health"
cp "$plugin_root/lib/config.sh" "$plugin_root/lib/devloop-json.awk" "$plugin_root/lib/deps.sh" "$plugin_root/lib/jurisdiction.sh" "$fx1/lib/"
cp "$plugin_root/defaults.json" "$fx1/"
cp "$critical" "$fx1/scripts/health/check-critical-infra.sh"
chmod +x "$fx1/scripts/health/check-critical-infra.sh"
cat > "$fx1/hooks/hooks.json" <<'EOF'
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"${CLAUDE_PLUGIN_ROOT}/hooks/does-not-exist.sh"}]}]}}
EOF
out=$("$fx1/scripts/health/check-critical-infra.sh" - 2>&1)
rc=$?
report "check-critical-infra: a dangling hooks.json command -> RED (non-zero)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
case "$out" in
    *"not found on disk"*) report "check-critical-infra: RED message names the missing command" 0 ;;
    *) report "check-critical-infra: RED message names the missing command" 1 ;;
esac

# ===========================================================================
# 3. Fixture: a hooks/*.sh file that exists but is NOT referenced anywhere
#    in hooks.json -> ORPHAN.
# ===========================================================================
fx2="$tmp/fx2"
mkdir -p "$fx2/hooks" "$fx2/lib" "$fx2/scripts/health"
cp "$plugin_root/lib/config.sh" "$plugin_root/lib/devloop-json.awk" "$plugin_root/lib/deps.sh" "$plugin_root/lib/jurisdiction.sh" "$fx2/lib/"
cp "$plugin_root/defaults.json" "$fx2/"
cp "$orphan" "$fx2/scripts/health/check-orphan-infra.sh"
chmod +x "$fx2/scripts/health/check-orphan-infra.sh"
echo '#!/bin/bash
exit 0' > "$fx2/hooks/orphaned-hook.sh"
chmod +x "$fx2/hooks/orphaned-hook.sh"
cat > "$fx2/hooks/hooks.json" <<'EOF'
{"hooks":{"Stop":[{"hooks":[]}]}}
EOF
out=$("$fx2/scripts/health/check-orphan-infra.sh" - 2>&1)
rc=$?
report "check-orphan-infra: an unregistered hooks/*.sh -> ORPHAN (non-zero)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
case "$out" in
    *"orphaned-hook.sh"*) report "check-orphan-infra: ORPHAN message names the file" 0 ;;
    *) report "check-orphan-infra: ORPHAN message names the file" 1 ;;
esac

# 4. The allow-list suppresses a deliberate non-hook helper.
mkdir -p "$fx2/scripts/health"
echo "orphaned-hook.sh" > "$fx2/scripts/health/orphan-infra-allow.txt"
out=$("$fx2/scripts/health/check-orphan-infra.sh" - 2>&1)
report "check-orphan-infra: allow-listed file is not flagged" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 5. LOOP82: a "not yet enabled" allow-list entry carries a not-after date.
#    MAXINE_AGENTS_TODAY is the date seam. An expired or undated entry is RED with
#    one line naming the entry (and the date); a future-dated one is green;
#    other allow-list categories are unaffected by the date.
# ===========================================================================
allow="$fx2/scripts/health/orphan-infra-allow.txt"
run_orphan() {
    # $1 = pinned today (or empty for the real clock); output in $out, rc in $rc
    if [ -n "$1" ]; then
        out=$(MAXINE_AGENTS_TODAY="$1" "$fx2/scripts/health/check-orphan-infra.sh" - 2>&1)
    else
        out=$(env -u MAXINE_AGENTS_TODAY "$fx2/scripts/health/check-orphan-infra.sh" - 2>&1)
    fi
    rc=$?
}

printf '%s\n' 'orphaned-hook.sh not-yet-enabled not-after: 2026-11-26' > "$allow"
run_orphan 2026-11-27
report "not-yet-enabled: an expired entry -> RED (non-zero)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
case "$out" in
    *"orphaned-hook.sh"*"2026-11-26"*"has passed"*) report "not-yet-enabled: expired message names the entry and the date" 0 ;;
    *) report "not-yet-enabled: expired message names the entry and the date" 1 ;;
esac
n=$(printf '%s\n' "$out" | grep -c 'ORPHAN:')
report "not-yet-enabled: expired entry is exactly one ORPHAN line" "$([ "$n" -eq 1 ] && echo 0 || echo 1)"

run_orphan 2026-11-26
report "not-yet-enabled: the not-after day itself still passes" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
run_orphan 2026-11-25
report "not-yet-enabled: a future-dated entry passes" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# date glued to the key (not-after:YYYY-MM-DD) parses the same way
printf '%s\n' 'orphaned-hook.sh not-yet-enabled not-after:2026-11-26' > "$allow"
run_orphan 2026-12-01
report "not-yet-enabled: 'not-after:DATE' (no space) is read, and expires" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

printf '%s\n' 'orphaned-hook.sh not-yet-enabled' > "$allow"
run_orphan 2026-01-01
report "not-yet-enabled: an undated entry -> RED even far before any date" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
case "$out" in
    *"orphaned-hook.sh"*"no 'not-after"*) report "not-yet-enabled: undated message names the entry" 0 ;;
    *) report "not-yet-enabled: undated message names the entry" 1 ;;
esac

printf '%s\n' 'orphaned-hook.sh not-yet-enabled not-after: soon' > "$allow"
run_orphan 2026-01-01
report "not-yet-enabled: a malformed date -> RED" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# the real clock is used when the seam is unset: a 2000-01-01 entry is long expired
printf '%s\n' 'orphaned-hook.sh not-yet-enabled not-after: 2000-01-01' > "$allow"
run_orphan ""
report "not-yet-enabled: with MAXINE_AGENTS_TODAY unset the real clock applies (expired)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# other categories: a bare entry is permanent whatever the date, and a
# not-yet-enabled entry for a DIFFERENT, future-dated hook does not mask it
printf '%s\n' 'orphaned-hook.sh' > "$allow"
run_orphan 2099-12-31
report "allow-list: a bare entry is unaffected by the date (permanent)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
printf '%s\n' '# comment' '' 'orphaned-hook.sh # trailing words are category fields only' > "$allow"
run_orphan 2099-12-31
report "allow-list: a bare entry with a trailing comment is still a plain entry" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
printf '%s\n' 'other-hook.sh not-yet-enabled not-after: 2099-01-01' > "$allow"
run_orphan 2026-01-01
report "allow-list: a dated entry for another hook does not allow-list this one" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-infra-health: ok"
    exit 0
fi
echo "check-infra-health: $fail check(s) FAILED" >&2
exit 1
