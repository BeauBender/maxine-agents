#!/bin/bash
# tests/check-guard-bare-stash.sh -- selftest for
# plugins/maxine-agents/hooks/guard-bare-stash.sh (LOOP19, migrated from
# an upstream issue -- still open there).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
gbs="$plugin_root/hooks/guard-bare-stash.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-guard-bare-stash-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# LOOP257: the warning is PreToolUse additionalContext JSON on STDOUT (exit-0 stderr never reaches the
# agent). adv_check <label> <needle> <stdout> <stderr>: one JSON line, right event, text has <needle>,
# no permission decision, and nothing on stderr.
adv_check() {
    local l="$1" n="$2" o="$3" e="$4" ok=1
    case "$o" in '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"'*'"}}') ok=0 ;; esac
    [ "$ok" -eq 0 ] && case "$o" in *"$n"*) ;; *) ok=1 ;; esac
    [ "$ok" -eq 0 ] && case "$o" in *permissionDecision*) ok=1 ;; esac
    [ "$ok" -eq 0 ] && [ "$(printf '%s\n' "$o" | grep -c .)" -eq 1 ] || ok=1
    [ "$ok" -eq 0 ] && [ -z "$e" ] || ok=1
    report "$l" "$ok"
    if [ "$ok" -ne 0 ]; then echo "  stdout=[$o] stderr=[$e]" >&2; fi
    if [ "$ok" -eq 0 ] && command -v python3 >/dev/null 2>&1; then
        printf '%s' "$o" | python3 -c 'import sys,json; d=json.load(sys.stdin); assert "permissionDecision" not in d["hookSpecificOutput"]; assert d["hookSpecificOutput"]["additionalContext"]' 2>/dev/null
        report "$l: parses as JSON" "$?"
    fi
}
# run_split <payload> <cwd>: sets out (stdout) and err (stderr), rc
run_split() {
    out=$(printf '%s' "$1" | (cd "$2" && "$gbs") 2>"${tmp:?}/stderr"); rc=$?
    err=$(cat "${tmp:?}/stderr")
}

bash_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"; }

[ -x "$gbs" ] || report "guard-bare-stash.sh is executable" 1

# -- fixture: a repo with 2 worktrees (main + one linked) -- "worktree-shared" --
work="$tmp/work"
make_fixture_repo "$work" '{"enabled": true, "guards": {"stashInWorktrees": true}}'
wt="$tmp/work-wt"
make_fixture_worktree "$work" "$wt"

# 1. On-switch: no maxine-agents.json -> exit 0, zero output, even for a bare pop.
nocfg="$tmp/nocfg"
make_fixture_repo "$nocfg"
nocfg_wt="$tmp/nocfg-wt"
make_fixture_worktree "$nocfg" "$nocfg_wt"
out=$(bash_payload "git stash pop" "$nocfg" | (cd "$nocfg" && "$gbs") 2>&1)
rc=$?
report "on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 2. guards.stashInWorktrees=false (the default): enabled, 2 worktrees, bare
#    pop -> still ALLOWED, zero output (guard off).
offcfg="$tmp/offcfg"
make_fixture_repo "$offcfg" '{"enabled": true}'
offcfg_wt="$tmp/offcfg-wt"
make_fixture_worktree "$offcfg" "$offcfg_wt"
out=$(bash_payload "git stash pop" "$offcfg" | (cd "$offcfg" && "$gbs") 2>&1)
rc=$?
report "guards.stashInWorktrees=false (default): bare pop -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "guards.stashInWorktrees=false (default): zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 3. guards.stashInWorktrees=true but only ONE worktree (no linked worktree
#    yet) -> not "worktree-shared" -- ALLOWED, zero output.
single="$tmp/single"
make_fixture_repo "$single" '{"enabled": true, "guards": {"stashInWorktrees": true}}'
out=$(bash_payload "git stash pop" "$single" | (cd "$single" && "$gbs") 2>&1)
rc=$?
report "single worktree (not shared yet): bare pop -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "single worktree (not shared yet): zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 4. guards.stashInWorktrees=true, 2 worktrees, `git stash pop` -> advice as additionalContext JSON on
#    stdout (LOOP257), nothing on stderr, exit 0 (non-blocking -- this hook NEVER blocks).
run_split "$(bash_payload "git stash pop" "$work")" "$work"
report "2 worktrees: bare 'stash pop' -> exit 0 (never blocks)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
adv_check "2 worktrees: bare 'stash pop' -> additionalContext on stdout" "[guard-bare-stash] bare 'git stash pop'" "$out" "$err"

# Same from the LINKED worktree's own cwd -- the shared stack is at risk
# from either side.
run_split "$(bash_payload "git stash pop" "$wt")" "$wt"
report "2 worktrees, from the linked worktree: bare pop -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
adv_check "2 worktrees, from the linked worktree: warns as JSON" "refs/stash is ONE shared stack" "$out" "$err"

# 5. `git stash push -m "tag"` -- the sanctioned tagged form -- ALLOWED.
out=$(bash_payload "git stash push -m tag1" "$work" | (cd "$work" && "$gbs") 2>&1)
rc=$?
report "tagged 'stash push -m' -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "tagged 'stash push -m' -> no warning" "$([ -z "$out" ] && echo 0 || echo 1)"

# 6. `git stash apply <ref>` -- the sanctioned apply form -- ALLOWED.
out=$(bash_payload "git stash apply stash@{0}" "$work" | (cd "$work" && "$gbs") 2>&1)
report "'stash apply <ref>' -> no warning" "$([ -z "$out" ] && echo 0 || echo 1)"

# 7. A bare `git stash` (implicit untagged push) -> WARNING.
run_split "$(bash_payload "git stash" "$work")" "$work"
adv_check "bare 'git stash' -> warns as JSON" "bare 'git stash'" "$out" "$err"

# 8. `git stash push` with NO -m -> WARNING (untagged push, same risk as bare).
run_split "$(bash_payload "git stash push" "$work")" "$work"
adv_check "untagged 'stash push' (no -m) -> warns as JSON" "no -m <tag>" "$out" "$err"

# 9. `git stash list` -- read-only, out of scope -- ALLOWED.
out=$(bash_payload "git stash list" "$work" | (cd "$work" && "$gbs") 2>&1)
report "'stash list' -> no warning" "$([ -z "$out" ] && echo 0 || echo 1)"

# 10. Jurisdiction: a foreign cd-target is never warned about.
foreign="$tmp/foreign"
make_fixture_repo "$foreign"
out=$(bash_payload "cd $foreign && git stash pop" "$work" | (cd "$work" && "$gbs") 2>&1)
report "jurisdiction: foreign cd-target -> no warning" "$([ -z "$out" ] && echo 0 || echo 1)"

# 11. Non-Bash tool -> exit 0, zero output.
edit_payload=$(printf '{"tool_name":"Edit","tool_input":{"file_path":"%s/x.txt"},"cwd":"%s"}' "$work" "$work")
out=$(printf '%s' "$edit_payload" | (cd "$work" && "$gbs") 2>&1)
rc=$?
report "non-Bash tool -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "non-Bash tool -> zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 12. A command that doesn't mention stash at all -> zero output.
out=$(bash_payload "git commit -m x" "$work" | (cd "$work" && "$gbs") 2>&1)
report "unrelated git command -> no warning" "$([ -z "$out" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-guard-bare-stash: ok"
    exit 0
fi
echo "check-guard-bare-stash: $fail check(s) FAILED" >&2
exit 1
