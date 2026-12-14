#!/bin/bash
# tests/check-commit-guards.sh -- selftest for
# plugins/maxine-agents/hooks/guard-commit-branch.sh and
# plugins/maxine-agents/hooks/deny-agent-background.sh (LOOP6).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
gcb="$plugin_root/hooks/guard-commit-branch.sh"
dab="$plugin_root/hooks/deny-agent-background.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-commit-guards-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$gcb" ] || report "guard-commit-branch.sh is executable" 1
[ -x "$dab" ] || report "deny-agent-background.sh is executable" 1

bash_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"; }
bg_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s","run_in_background":true},"cwd":"%s"}' "$1" "$2"; }

# ===========================================================================
# guard-commit-branch.sh
# ===========================================================================

# 1. On-switch: no maxine-agents.json -> exit 0, zero output.
work="$tmp/work"
make_fixture_repo "$work"
out=$(bash_payload "git commit -m x" "$work" | (cd "$work" && "$gcb") 2>&1)
rc=$?
report "gcb on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "gcb on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 2. On "main" (a protected branch by default) -> commit ALLOWED.
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
out=$(bash_payload "git commit -m x" "$work2" | (cd "$work2" && "$gcb") 2>&1)
report "gcb: commit on protected branch 'main' -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 3. On a non-protected branch with worktree.required unset (default false) -> commit ALLOWED.
git -C "$work2" checkout -q -b worktree-agent-xyz
out=$(bash_payload "git commit -m x" "$work2" | (cd "$work2" && "$gcb") 2>&1)
rc=$?
report "gcb: commit on non-protected branch, worktree.required off -> ALLOWED (exit 0)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "gcb: commit on non-protected branch, worktree.required off -> no output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 3b. Same branch with worktree.required true -> BLOCKED, message names both knobs.
work3b="$tmp/work3b"
make_fixture_repo "$work3b" '{"enabled": true, "worktree": {"required": true}}'
git -C "$work3b" checkout -q -b worktree-agent-xyz
out=$(bash_payload "git commit -m x" "$work3b" | (cd "$work3b" && "$gcb") 2>&1)
rc=$?
report "gcb: non-protected branch, worktree.required true -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *guards.protectedBranches*worktree.required*) report "gcb: block message names guards.protectedBranches and worktree.required" 0 ;;
    *) report "gcb: block message names both knobs (got: $out)" 1 ;;
esac

# 3c. A repo on master, knob off, default protectedBranches -> ALLOWED.
work3c="$tmp/work3c"
make_fixture_repo "$work3c" '{"enabled": true}'
git -C "$work3c" checkout -q -B master
out=$(bash_payload "git commit -m x" "$work3c" | (cd "$work3c" && "$gcb") 2>&1)
rc=$?
report "gcb: commit on 'master' with default protectedBranches, knob off -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# 3d. worktree.required true, current branch protected -> ALLOWED (the default entry, then a listed one).
work3d="$tmp/work3d"
make_fixture_repo "$work3d" '{"enabled": true, "worktree": {"required": true}, "guards": {"protectedBranches": ["main", "release"]}}'
git -C "$work3d" checkout -q -B main
out=$(bash_payload "git commit -m x" "$work3d" | (cd "$work3d" && "$gcb") 2>&1); rc=$?
report "gcb: worktree.required true, on protected 'main' -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
git -C "$work3d" checkout -q -b release
out=$(bash_payload "git commit -m x" "$work3d" | (cd "$work3d" && "$gcb") 2>&1); rc=$?
report "gcb: worktree.required true, on listed 'release' -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# 4. Custom guards.protectedBranches includes the current branch -> ALLOWED.
work4="$tmp/work4"
make_fixture_repo "$work4" '{"enabled": true, "guards": {"protectedBranches": ["main", "release"]}}'
git -C "$work4" checkout -q -b release
out=$(bash_payload "git commit -m x" "$work4" | (cd "$work4" && "$gcb") 2>&1)
report "gcb: custom protectedBranches includes current branch -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 5. .expected-branch sentinel mismatch blocks a commit even on a protected branch.
mkdir -p "$work2/.claude"
git -C "$work2" checkout -q main
echo "some-other-branch" > "$work2/.claude/.expected-branch"
out=$(bash_payload "git commit -m x" "$work2" | (cd "$work2" && "$gcb") 2>&1)
rc=$?
report "gcb: .expected-branch mismatch -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
rm -f "$work2/.claude/.expected-branch"

# 6. Jurisdiction: a foreign cd-target is never gated.
foreign="$tmp/foreign"
make_fixture_repo "$foreign"
# work3b has the knob on and sits on a non-protected branch, so only the jurisdiction check lets this through.
out=$(bash_payload "cd $foreign && git commit -m x" "$work3b" | (cd "$work3b" && "$gcb") 2>&1)
report "gcb: jurisdiction skips a foreign cd-target" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# deny-agent-background.sh
# ===========================================================================

# 7. On-switch: no maxine-agents.json -> exit 0, zero output, even for a
#    would-be-denied backgrounded call from an agent-worktree cwd.
work5="$tmp/work5"
make_fixture_repo "$work5"
agent_cwd="$work5/.claude/worktrees/agent-q1"
mkdir -p "$agent_cwd"
out=$(bg_payload "sleep 100" "$agent_cwd" | (cd "$work5" && "$dab") 2>&1)
rc=$?
report "dab on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "dab on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 8. guards.agentBackground=false (the default): even WITH maxine-agents.json,
#    a backgrounded call from an agent-worktree cwd is ALLOWED (guard off).
work6="$tmp/work6"
make_fixture_repo "$work6" '{"enabled": true}'
agent_cwd6="$work6/.claude/worktrees/agent-q2"
mkdir -p "$agent_cwd6"
out=$(bg_payload "sleep 100" "$agent_cwd6" | (cd "$work6" && "$dab") 2>&1)
report "dab: guards.agentBackground=false (default) -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 9. guards.agentBackground=true: a backgrounded call from an agent-worktree
#    cwd IS denied.
work7="$tmp/work7"
make_fixture_repo "$work7" '{"enabled": true, "guards": {"agentBackground": true}}'
agent_cwd7="$work7/.claude/worktrees/agent-q3"
mkdir -p "$agent_cwd7"
out=$(bg_payload "sleep 100" "$agent_cwd7" | (cd "$work7" && "$dab") 2>&1)
rc=$?
report "dab: guards.agentBackground=true from agent worktree -> DENIED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# 10. guards.agentBackground=true, but a NON-agent-worktree cwd (e.g. the
#     main checkout) -> ALLOWED (the guard only scopes to agent worktrees).
out=$(bg_payload "sleep 100" "$work7" | (cd "$work7" && "$dab") 2>&1)
report "dab: guards.agentBackground=true from the main checkout -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 11. Shell-level backgrounding (trailing bare '&') is also caught.
out=$(bash_payload "sleep 100 &" "$agent_cwd7" | (cd "$work7" && "$dab") 2>&1)
rc=$?
report "dab: trailing bare '&' (shell-level backgrounding) -> DENIED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# 12. A trailing '&&' is NOT backgrounding -> ALLOWED.
out=$(bash_payload "echo hi &&" "$agent_cwd7" | (cd "$work7" && "$dab") 2>&1)
report "dab: trailing '&&' is not backgrounding -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# =========================================================================
# 13. AI-team S5: MULTI-LINE .expected-branch. Any listed line (blank
#     lines + #-comments ignored) is allowed; unlisted still blocks; a
#     single-line file behaves exactly as before (covered by case 5).
# =========================================================================
work13="$tmp/work13"
make_fixture_repo "$work13"
cur13=$(git -C "$work13" rev-parse --abbrev-ref HEAD)
mkdir -p "$work13/.claude"
# Protect the fixture's ACTUAL branch (main or master depending on the
# ambient init.defaultBranch) so the protected-branch leg passes and the
# SENTINEL leg is what these cases exercise.
printf '{"enabled": true, "guards": {"protectedBranches": ["%s"]}}' "$cur13" > "$work13/.claude/maxine-agents.json"
{
    echo "# swarm lanes in flight"
    echo "lane-one"
    echo ""
    echo "$cur13"
    echo "lane-two"
} > "$work13/.claude/.expected-branch"
out=$(bash_payload "git commit -m x" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: multi-line sentinel -- current branch listed among several -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

{
    echo "lane-one"
    echo "lane-two"
} > "$work13/.claude/.expected-branch"
out=$(bash_payload "git commit -m x" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: multi-line sentinel -- current branch NOT listed -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"+1 more"*) report "gcb: multi-entry block message summarizes the list" 0 ;;
    *) report "gcb: expected '+1 more' in the block message (got: $out)" 1 ;;
esac

out=$(bash_payload "git checkout lane-two" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: checkout to a LISTED lane branch -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
out=$(bash_payload "git checkout rogue-branch" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: checkout to an UNLISTED branch -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
rm -f "$work13/.claude/.expected-branch"

if [ "$fail" -eq 0 ]; then
    echo "check-commit-guards: ok"
    exit 0
fi
echo "check-commit-guards: $fail check(s) FAILED" >&2
exit 1
