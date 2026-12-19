#!/bin/bash
# tests/check-hooks-json.sh -- structural validation of
# plugins/maxine-agents/hooks/hooks.json PLUS the on-switch smoke test (LOOP6):
# every registered hook, invoked against a fixture repo with NO
# .claude/maxine-agents.json, exits 0 with zero stdout/stderr.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hooks_json="$plugin_root/hooks/hooks.json"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hooks-json-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -f "$hooks_json" ] || report "hooks/hooks.json exists" 1

# ===========================================================================
# 1. Structural validation (valid JSON if jq is present; known top-level
#    shape either way: a "hooks" object whose keys are known Claude Code
#    event names).
# ===========================================================================
if command -v jq >/dev/null 2>&1; then
    jq -e . "$hooks_json" >/dev/null 2>&1
    report "hooks.json is valid JSON" "$?"
    jq -e '.hooks' "$hooks_json" >/dev/null 2>&1
    report "hooks.json has a top-level \"hooks\" object" "$?"
    events=$(jq -r '.hooks | keys[]' "$hooks_json" 2>/dev/null)
else
    grep -q '"hooks"' "$hooks_json"
    report "hooks.json has a top-level \"hooks\" key (jq absent, text check)" "$?"
    events=$(grep -o '"\(PreToolUse\|PostToolUse\|Stop\|SubagentStop\|SubagentStart\|SessionStart\|UserPromptSubmit\)"' "$hooks_json" | tr -d '"' | sort -u)
fi

known_events="SubagentStart PreToolUse PostToolUse Stop SubagentStop SessionStart UserPromptSubmit Notification PreCompact"
bad_events=0
while IFS= read -r ev; do
    [ -z "$ev" ] && continue
    found=0
    for k in $known_events; do
        [ "$k" = "$ev" ] && found=1
    done
    if [ "$found" -eq 0 ]; then
        echo "unknown event key: $ev" >&2
        bad_events=1
    fi
done <<EOF
$events
EOF
report "every top-level event key is a known Claude Code hook event" "$([ "$bad_events" -eq 0 ] && echo 0 || echo 1)"

# Every command references ${CLAUDE_PLUGIN_ROOT}, never an absolute/
# hardcoded path.
hardcoded=$(grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$hooks_json" | grep -v 'CLAUDE_PLUGIN_ROOT')
report "every hook command is rooted at \${CLAUDE_PLUGIN_ROOT} (no hardcoded paths)" "$([ -z "$hardcoded" ] && echo 0 || echo 1)"

# `claude plugin validate --strict` (CLI 2.1.283+) rejects an UNQUOTED
# placeholder: the expanded path is word-split by the shell, so a plugin
# cache path with a space breaks every hook. Every command value must wrap
# the placeholder in escaped double quotes -- "\"${CLAUDE_PLUGIN_ROOT}/...\"".
unquoted=$(grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$hooks_json" | grep -v '"\\"${CLAUDE_PLUGIN_ROOT}')
report "every hook command wraps \${CLAUDE_PLUGIN_ROOT} in double quotes (validator --strict rule)" "$([ -z "$unquoted" ] && echo 0 || echo 1)"

# ===========================================================================
# 2. Extract every registered hook script (basename) + the discovered
#    hooks/*.sh files, cross-checked against scripts/health/check-*-infra.sh
#    (belt-and-suspenders with tests/check-infra-health.sh's own coverage).
# ===========================================================================
# A command is the quoted script path, optionally followed by arguments
# (`--hook`, LOOP138). registered_cmds holds "<path><TAB><args>" so the path
# resolves on its own and the smoke run below passes the harness's arguments.
tab=$(printf '\t')
registered_cmds=$(grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' "$hooks_json" | sed -E 's/.*"command"[[:space:]]*:[[:space:]]*"(.*)"$/\1/; s/^\\"//; s/\\"[[:space:]]*/'"$tab"'/')
registered_paths=$(printf '%s\n' "$registered_cmds" | cut -f1)
count=0
while IFS= read -r p; do
    [ -z "$p" ] && continue
    count=$((count + 1))
    resolved="${p/\$\{CLAUDE_PLUGIN_ROOT\}/$plugin_root}"
    [ -f "$resolved" ] || report "registered command resolves to a real file: $p" 1
    [ -x "$resolved" ] || report "registered command is executable: $p" 1
done <<EOF
$registered_paths
EOF
report "hooks.json registers at least 10 hook commands" "$([ "$count" -ge 10 ] && echo 0 || echo 1)"

# LOOP127: the coverage marker plane's writer is a PostToolUse Bash hook, registered next to the
# tests-green writer (the reader is check-pre-pr.sh's coverage leg; tests/check-coverage-gate.sh).
sc_event=$(python3 - "$hooks_json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for ev, groups in d.get("hooks", {}).items():
    for g in groups:
        for h in g.get("hooks", []):
            if "stamp-coverage.sh" in h.get("command", ""):
                print(ev + ":" + g.get("matcher", "")); sys.exit(0)
PY
)
report "hooks.json registers stamp-coverage.sh on PostToolUse Bash (got '${sc_event}')" "$([ "$sc_event" = "PostToolUse:Bash" ] && echo 0 || echo 1)"

# LOOP166: guard-risk-tier carries an explicit timeout (a host default shorter than its worst case
# would kill it, and a killed PreToolUse hook lets the merge through), and the hooks README states
# the same number
grt_to=$(python3 - "$hooks_json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for groups in d.get("hooks", {}).values():
    for g in groups:
        for h in g.get("hooks", []):
            if "guard-risk-tier.sh" in h.get("command", ""):
                print(h.get("timeout", "")); sys.exit(0)
PY
)
case "$grt_to" in ''|*[!0-9]*) r=1 ;; *) r=0 ;; esac
report "hooks.json: guard-risk-tier has a numeric timeout (got '${grt_to}')" "$r"
readme_to=$(sed -n 's/.*`guard-risk-tier\.sh`.*Hook timeout \([0-9][0-9]*\) s.*/\1/p' "$plugin_root/hooks/README.md" | head -1)
[ -n "$grt_to" ] && [ "$readme_to" = "$grt_to" ]
report "hooks/README.md states guard-risk-tier's timeout as hooks.json sets it (README '${readme_to}', hooks.json '${grt_to}')" $?

# check-still-actionable carries an explicit timeout above the sum of its bounded reads (the 15 s claims
# list, the 20 s ready box and the 10 s queue read), and the hooks README states the same number
csa_to=$(python3 - "$hooks_json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for groups in d.get("hooks", {}).values():
    for g in groups:
        for h in g.get("hooks", []):
            if "check-still-actionable.sh" in h.get("command", ""):
                print(h.get("timeout", "")); sys.exit(0)
PY
)
case "$csa_to" in ''|*[!0-9]*) r=1 ;; *) [ "$csa_to" -ge 45 ]; r=$? ;; esac
report "hooks.json: check-still-actionable has a numeric timeout of at least 45 s (got '${csa_to}')" "$r"
readme_to=$(sed -n 's/.*`check-still-actionable\.sh` has a hook timeout of \([0-9][0-9]*\) s.*/\1/p' "$plugin_root/hooks/README.md" | head -1)
[ -n "$csa_to" ] && [ "$readme_to" = "$csa_to" ]
report "hooks/README.md states check-still-actionable's timeout as hooks.json sets it (README '${readme_to}', hooks.json '${csa_to}')" $?

# ===========================================================================
# 3. SMOKE: fixture repo WITHOUT .claude/maxine-agents.json -- every registered
#    hook, fed a plausible synthetic payload on stdin, exits 0 with ZERO
#    stdout and ZERO stderr.
# ===========================================================================
fx="$tmp/fixture-no-config"
make_fixture_repo "$fx"

smoke_payload='{"tool_name":"Bash","agent_id":"smoke1","transcript_path":"/tmp/agent-smoke1.jsonl","tool_input":{"command":"git commit -m x","run_in_background":false},"tool_response":{"exit_code":0},"cwd":"'"$fx"'"}'

smoke_fail=0
seen=""
while IFS="$tab" read -r p args; do
    [ -z "$p" ] && continue
    resolved="${p/\$\{CLAUDE_PLUGIN_ROOT\}/$plugin_root}"
    [ -f "$resolved" ] || continue
    case "$seen" in
        *"|$resolved|"*) continue ;;   # dedupe: a hook can be registered under >1 matcher
    esac
    seen="$seen|$resolved|"
    # shellcheck disable=SC2086 # $args is the hook's literal argument list
    out=$(printf '%s' "$smoke_payload" | (cd "$fx" && CLAUDE_PLUGIN_ROOT="$plugin_root" "$resolved" $args) 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] || [ -n "$out" ]; then
        smoke_fail=1
        echo "SMOKE FAIL: $resolved -> rc=$rc output=[$out]" >&2
    else
        echo "SMOKE ok: $(basename "$resolved") -> rc=0, zero output"
    fi
done <<EOF
$registered_cmds
EOF

# Also smoke the PreToolUse Bash|Read|Glob self-heal script, which is
# registered by basename under scripts/, not hooks/ (already covered above
# since its path is also extracted from hooks.json's "command" fields).

report "smoke: every registered hook exits 0 with zero output (no maxine-agents.json)" "$([ "$smoke_fail" -eq 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-hooks-json: ok"
    exit 0
fi
echo "check-hooks-json: $fail check(s) FAILED" >&2
exit 1
