#!/bin/bash
# tests/check-deny-reviewer-mutation.sh -- selftest of how plugins/maxine-agents/hooks/deny-reviewer-mutation.sh
# is wired and when it acts. Its deny rules are covered by tests/check-review-agents.sh.
#
#   1. hooks/hooks.json registers it under PreToolUse with matcher Bash (an agent file's `hooks:` is
#      ignored for a plugin agent, so that is the only place it runs).
#   2. Through that registered command string: a payload whose agent_type names one of the plugin's
#      four read-only agents, bare or plugin-prefixed, is denied for git push / git commit / gh pr merge.
#   3. The same command with no agent_type, or another agent's type, exits 0 with empty stdout and stderr.
#   4. That pass-through spawns no subprocess: it still holds with PATH set to an empty directory.
#   5. No agent file under agents/ carries a `hooks:` block.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hooks_json="$plugin_root/hooks/hooks.json"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-deny-reviewer.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# ---------------------------------------------------------------------------
# 1. Registered in hooks.json under PreToolUse / Bash.
# ---------------------------------------------------------------------------
# Prints "<event>|<matcher>|<command string, JSON-unescaped>" for each command naming the hook.
reg=$(awk '
    /^    "[A-Za-z]+": \[/ { ev = $1; gsub(/[":]/, "", ev); m = "" }
    /"matcher":/ { m = $0; sub(/.*"matcher":[[:space:]]*"/, "", m); sub(/".*/, "", m) }
    /"command":.*deny-reviewer-mutation\.sh/ {
        c = $0; sub(/.*"command":[[:space:]]*"/, "", c); sub(/"[[:space:]]*,?[[:space:]]*$/, "", c)
        gsub(/\\"/, "\"", c); print ev "|" m "|" c
    }' "$hooks_json")
case "$reg" in
    ("PreToolUse|Bash|"*) report "hooks.json registers deny-reviewer-mutation.sh under PreToolUse / Bash" 0 ;;
    (*) report "hooks.json must register deny-reviewer-mutation.sh under PreToolUse / Bash (got [$reg])" 1 ;;
esac
[ "$(printf '%s\n' "$reg" | grep -c .)" -eq 1 ] && report "it is registered exactly once" 0 \
    || report "it must be registered exactly once (got [$reg])" 1
cmdstr="${reg#*|*|}"
[ -n "$cmdstr" ] || cmdstr='"${CLAUDE_PLUGIN_ROOT}/hooks/deny-reviewer-mutation.sh"'

# ---------------------------------------------------------------------------
# 2-4. Run the registered command string as the host would (a shell, plugin root exported).
# ---------------------------------------------------------------------------
work="$tmp/work"
make_fixture_repo "$work"
emptybin="$tmp/emptybin"; mkdir -p "${emptybin:?}"

# hook_run <agent_type or -> <command> [path]: sets rc, out (stdout), err (stderr)
hook_run() {
    local at="$1" c="$2" p="${3:-$PATH}" pl
    if [ "$at" = - ]; then
        pl=$(printf '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$c" "$work")
    else
        pl=$(printf '{"session_id":"s","agent_id":"a1","agent_type":"%s","tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$at" "$c" "$work")
    fi
    printf '%s' "$pl" > "${tmp:?}/payload"
    (cd "$work" && CLAUDE_PLUGIN_ROOT="$plugin_root" PATH="$p" /bin/bash -c "$cmdstr" \
        < "${tmp:?}/payload" > "${tmp:?}/out" 2> "${tmp:?}/err")
    rc=$?
    out=$(cat "${tmp:?}/out"); err=$(cat "${tmp:?}/err")
}

for at in review-correctness review-security review-spec plan-critic \
          maxine-agents:review-correctness renamed-plugin:plan-critic; do
    for c in "git push origin HEAD" "git commit -m x" "gh pr merge 12 --squash"; do
        hook_run "$at" "$c"
        if [ "$rc" -eq 2 ] && [ -n "$err" ]; then report "agent_type=$at: '$c' is denied" 0
        else report "agent_type=$at: '$c' must be denied (rc=$rc err=$err)" 1; fi
    done
done
hook_run review-spec "git diff origin/main...HEAD"
[ "$rc" -eq 0 ] && [ -z "$out$err" ] && report "agent_type=review-spec: a read passes silently" 0 \
    || report "agent_type=review-spec: a read must pass silently (rc=$rc out=$out err=$err)" 1

for at in - general-purpose Explore other-plugin:reviewer review-spec-extra maxine-agents:review; do
    for c in "git push origin HEAD" "git commit -m x" "gh pr merge 12 --squash"; do
        hook_run "$at" "$c"
        [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] && report "agent_type=$at: '$c' passes silently" 0 \
            || report "agent_type=$at: '$c' must exit 0 with no output (rc=$rc out=$out err=$err)" 1
        hook_run "$at" "$c" "$emptybin"
        [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] && report "agent_type=$at, empty PATH: '$c' passes silently (no subprocess)" 0 \
            || report "agent_type=$at, empty PATH: the pass-through must run no external command (rc=$rc out=$out err=$err)" 1
    done
done
# A reviewer type spelled inside the command string is not the payload's agent_type.
hook_run general-purpose 'echo \"agent_type\":\"review-spec\"; git push'
[ "$rc" -eq 0 ] && [ -z "$out$err" ] && report "an agent_type spelled inside the command does not trigger the guard" 0 \
    || report "an agent_type inside the command must not trigger the guard (rc=$rc err=$err)" 1
[ ! -f "$work/.claude/.plugin-hook-heartbeat.jsonl" ] && report "the pass-through writes nothing" 0 \
    || report "the pass-through must not write a heartbeat" 1

# ---------------------------------------------------------------------------
# 5. No agent file carries a hooks: block (the field is ignored for plugin agents).
# ---------------------------------------------------------------------------
for a in "$plugin_root"/agents/*.md; do
    fm=$(awk 'NR==1{next} /^---[ \t]*$/{exit} {print}' "$a")
    if printf '%s\n' "$fm" | grep -q '^hooks:'; then
        report "agents/${a##*/} carries no hooks: block" 1
    else
        report "agents/${a##*/} carries no hooks: block" 0
    fi
done

if [ "$fail" -eq 0 ]; then
    echo "check-deny-reviewer-mutation: ok"
    exit 0
fi
echo "check-deny-reviewer-mutation: $fail check(s) FAILED" >&2
exit 1
