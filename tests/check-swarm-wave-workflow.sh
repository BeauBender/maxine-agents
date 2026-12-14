#!/bin/bash
# tests/check-swarm-wave-workflow.sh -- fixture test for the swarm-wave Workflow template
# (LOOP110, #176): plugins/maxine-agents/templates/workflows/swarm-wave.js.
#
# With node on PATH, tests/lib/swarm-wave-harness.js loads the template with the Workflow
# globals stubbed (agent, parallel, pipeline, phase, log, args) and runs a two-card wave:
# both implementers ran (in parallel, each in a worktree), each card got its review stage
# after its own implementer returned, the script stops at the panel (no queue or stamp
# agent; the orchestrator queues the returned rows) and returns one row per card with the
# validated branch / head and the verbatim reports; an open Blocker or Important, a report
# whose bullet count disagrees with its reviewer, a stuck implementer, a null reviewer and
# hostile branch / head values each yield their verdict without reaching a prompt; the meta
# block is a pure literal with name / description / phases. Then the harness itself is proven non-vacuous
# (a script without the wave fails it; an impure meta fails it), and the template's wiring
# is checked: listed in manifest.txt, named by swarm-pull.md through ${CLAUDE_PLUGIN_ROOT},
# `swarm.engine` defaulting to prose. Without node the harness rows are one
# `ok - skipped (node not installed)` row; nothing is ever installed. The real Workflow and
# Task tools are never invoked.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
# `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"

plugin_root="$repo_root/plugins/maxine-agents"
template="$plugin_root/templates/workflows/swarm-wave.js"
harness="$script_dir/lib/swarm-wave-harness.js"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -f "$template" ] && report "template exists: ${template#"$repo_root"/}" 0 || report "template missing: ${template#"$repo_root"/}" 1
[ -f "$harness" ] && report "harness exists: ${harness#"$repo_root"/}" 0 || report "harness missing: ${harness#"$repo_root"/}" 1

# --- wiring (no node needed) -------------------------------------------------
grep -qxF 'templates/workflows/swarm-wave.js' "$plugin_root/manifest.txt" \
    && report "manifest.txt lists templates/workflows/swarm-wave.js" 0 \
    || report "manifest.txt must list templates/workflows/swarm-wave.js" 1
grep -qF '${CLAUDE_PLUGIN_ROOT}/templates/workflows/swarm-wave.js' "$plugin_root/commands/swarm-pull.md" \
    && report "swarm-pull.md names the template through \${CLAUDE_PLUGIN_ROOT}" 0 \
    || report "swarm-pull.md must name \${CLAUDE_PLUGIN_ROOT}/templates/workflows/swarm-wave.js" 1
grep -qF 'swarm.engine' "$plugin_root/commands/swarm-pull.md" \
    && report "swarm-pull.md documents the swarm.engine knob" 0 \
    || report "swarm-pull.md must document swarm.engine" 1
grep -qF 'panel-incomplete' "$plugin_root/commands/swarm-pull.md" \
    && report "swarm-pull.md dispatches the panel-incomplete verdict" 0 \
    || report "swarm-pull.md must dispatch panel-incomplete (re-run the panel)" 1
grep -qF 'Workflow` allow rule' "$plugin_root/commands/swarm-pull.md" \
    && report "swarm-pull.md names the unattended route (a Workflow allow rule)" 0 \
    || report "swarm-pull.md must name the Workflow allow rule" 1
grep -qE '"engine":[[:space:]]*"prose"' "$plugin_root/defaults.json" \
    && report "defaults.json: swarm.engine defaults to prose" 0 \
    || report "defaults.json must default swarm.engine to \"prose\"" 1
grep -qF '`swarm.engine`' "$repo_root/plugins/maxine-agents/docs/config-spec.md" \
    && report "config-spec.md documents swarm.engine" 0 \
    || report "config-spec.md must document swarm.engine" 1
# LOOP277 doc rows: the card-id pattern, the report-saving guidance, the unverified-facts note.
grep -qF '[A-Z][A-Z0-9]*-?[0-9]+' "$plugin_root/commands/swarm-pull.md" \
    && report "swarm-pull.md documents the card-id pattern" 0 \
    || report "swarm-pull.md must document the card-id pattern [A-Z][A-Z0-9]*-?[0-9]+" 1
if grep -qF 'only through the Write tool' "$plugin_root/commands/swarm-pull.md" && grep -qF 'only through the' "$plugin_root/commands/review.md" \
    && grep -qF 'quoted heredoc whose delimiter does not appear' "$plugin_root/commands/swarm-pull.md" \
    && ! grep -qF "printf '%s'" "$plugin_root/commands/swarm-pull.md" \
    && ! grep -qE "Write tool or with .printf" "$plugin_root/commands/review.md"; then
    report "swarm-pull.md and review.md make the Write tool the only report-saving route (no printf route)" 0
else
    report "swarm-pull.md and review.md must make the Write tool the only report-saving route (no printf route)" 1
fi
grep -qF 'Unverified Workflow facts' "$plugin_root/commands/swarm-pull.md" && grep -qF 'UNVERIFIED' "$template" \
    && report "swarm-pull.md and the template header name the unverified Workflow options" 0 \
    || report "swarm-pull.md and the template header must name the unverified Workflow options" 1
# The template is read by the orchestrator, never executed by a shell: no exec bit, no shebang.
[ ! -x "$template" ] && report "template is not executable (a script the Workflow tool reads, not a program)" 0 \
    || report "template must not carry the executable bit" 1
head -1 "$template" | grep -q '^#!' && report "template must not start with a shebang" 1 \
    || report "template starts without a shebang" 0

# --- the harness runs (node) ---------------------------------------------------
if ! command -v node >/dev/null 2>&1; then
    echo "ok - skipped (node not installed)"
    [ "$fail" -eq 0 ] && { echo "check-swarm-wave-workflow: ok"; exit 0; }
    echo "check-swarm-wave-workflow: $fail failure(s)" >&2
    exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-swarm-wave.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"' EXIT

out=$(cd "${tmp:?}" && node "$harness" "$template" 2>&1); rc=$?
printf '%s\n' "$out" | sed 's/^/  harness: /'
if [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q '^FAIL - '; then
    report "swarm-wave.js: two-card wave -- implementers, per-card review, queue-ready rows, validation, pure meta" 0
else
    report "swarm-wave.js: two-card wave (harness rc=$rc)" 1
fi
rows=$(printf '%s\n' "$out" | grep -c '^ok - ')
[ "$rows" -ge 60 ] && report "harness asserted $rows row(s) (floor 60: not vacuous)" 0 \
    || report "harness asserted only $rows row(s) -- expected >= 60" 1

# --- the harness is not vacuous ----------------------------------------------
cat > "${tmp:?}/no-wave.js" <<'EOF'
// a meta and nothing else: no implementers, no review, no queue
export const meta = {
  name: 'no-wave',
  description: 'does nothing',
  phases: [
    { title: 'Implement', detail: 'x' },
  ],
}
return []
EOF
out=$(cd "${tmp:?}" && node "$harness" "${tmp:?}/no-wave.js" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '^FAIL - both implementers ran'; then
    report "harness fails a script that spawns no implementers (rc=$rc)" 0
else
    report "harness must fail a script without the wave (rc=$rc)" 1
fi
printf '%s\n' "$out" | grep -q '^FAIL - FIX1 got its review stage' \
    && report "harness fails a script that runs no review stage" 0 \
    || report "harness must fail a script that runs no review stage" 1

# An impure meta (a call inside the literal) is reported as such.
sed 's/^  name: .no-wave.,$/  name: String("x"),/' "${tmp:?}/no-wave.js" > "${tmp:?}/impure.js"
grep -q 'String("x")' "${tmp:?}/impure.js" || report "fixture: impure meta written" 1
out=$(cd "${tmp:?}" && node "$harness" "${tmp:?}/impure.js" 2>&1); rc=$?
printf '%s\n' "$out" | grep -q '^FAIL - meta: pure literal' \
    && report "harness fails a meta that holds a function call" 0 \
    || report "harness must fail a meta that holds a function call" 1

# A meta that is not the first statement is reported.
{ echo "const x = 1"; cat "${tmp:?}/no-wave.js"; } > "${tmp:?}/late-meta.js"
out=$(cd "${tmp:?}" && node "$harness" "${tmp:?}/late-meta.js" 2>&1); rc=$?
printf '%s\n' "$out" | grep -q '^FAIL - meta: `export const meta = {` is the first statement' \
    && report "harness fails a meta that is not the first statement" 0 \
    || report "harness must fail a meta that is not the first statement" 1

# The template parses as a module on its own (a syntax error would be reported at run time by
# the Workflow tool; catch it here): node --check accepts .mjs syntax with top-level await only
# inside a function, so wrap the body the way the harness does.
node -e '
const fs = require("fs"); const src = fs.readFileSync(process.argv[1], "utf8").replace(/^export const meta = /m, "const meta = ");
const AF = Object.getPrototypeOf(async function () {}).constructor;
new AF("agent", "parallel", "pipeline", "phase", "log", "args", "budget", "workflow", src);
' "$template" >/dev/null 2>&1 && report "template body parses (plain JavaScript, top-level await, no TypeScript)" 0 \
    || report "template body does not parse as a Workflow script body" 1

if [ "$fail" -eq 0 ]; then
    echo "check-swarm-wave-workflow: ok"
    exit 0
fi
echo "check-swarm-wave-workflow: $fail failure(s)" >&2
exit 1
