#!/bin/bash
# tests/check-devloop-doctor.sh -- selftest for
# plugins/maxine-agents/scripts/devloop-doctor.sh (LOOP11). Hermetic: scratch
# HOME (no real harness symlinks touched), MAXINE_AGENTS_INSTALLED_PLUGINS_FILE
# overridden, a fake gh for the labels check. Covers: a healthy fixture
# (zero WARNINGs), broken symlink / missing entry point / missing labels
# each produce a WARNING (never a hard failure), malformed JSON is the
# one STRUCTURAL red, (LOOP22) the Signing check: a tracked
# swift.developmentTeam WARNs unless .claude/signing.local is also present,
# and (AR-20, pre-merge review) a KANBAN_SOURCE env override beats a
# committed kanban.source for every kanban-mode-dependent check doctor runs.
# LOOP67 adds the --readiness mode: opt-in (absent by default, so T3's
# zero-warning contract holds), 0/5 on a bare config-less repo with a
# concrete next action per gap, 5/5 on a fully-adopted one.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}.
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_CODE_PLUGIN_CACHE_DIR

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
doctor="$repo_root/plugins/maxine-agents/scripts/devloop-doctor.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in
# MAXINE_AGENTS_SHADOW_LIST; the EXIT trap removes exactly those. The list is a
# file outside $tmp because the libs may run before $tmp exists. Set after
# the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars; exported so a
# child that sources a lib appends to the same file.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
. "$script_dir/lib/fake-gh-rest.sh"   # LOOP213: the REST-only gh the issues-mode label and Issues-enabled probes read
# shellcheck source=/dev/null
. "$script_dir/lib/no-gh-path.sh"   # MAXINE_AGENTS_PATH_SANS_GH: manufactured gh absence (T25); PATH itself is left alone

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

[ -x "$doctor" ] || { bad "FATAL — $doctor missing or not executable"; echo "check-devloop-doctor: $fails FAILED"; exit 1; }

scratch=$(mktemp -d -t check-devloop-doctor-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

# An empty HOME for every doctor run that does not set its own: the doctor reads
# $HOME/.claude/settings.json, and the operator's real one must never be read.
mkdir -p "${scratch:?}/home" || { echo "${0##*/}: mkdir failed" >&2; exit 1; }
HOME="$scratch/home"
export HOME

empty_installed="$scratch/installed_plugins.json"
: > "$empty_installed"

_new_repo() {
    local dir="$1"
    mkdir -p "$dir"
    git init -q "$dir"
    git -C "$dir" config user.email t@e.com
    git -C "$dir" config user.name t
}

# =============================================================================
# T1 — no config at all: exit 0, "hasn't run init" note, nothing else runs.
# =============================================================================
r1="$scratch/r1-noconfig"
_new_repo "$r1"
out1=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r1" 2>&1)
rc1=$?
[ "$rc1" -eq 0 ] && ok "T1: exits 0 with no config" || bad "T1: exit $rc1"
case "$out1" in *"hasn't run"*) ok "T1: reports 'hasn't run /maxine-agents:init yet'" ;; *) bad "T1: unexpected: $out1" ;; esac

# =============================================================================
# T2 — malformed JSON: the ONE structural failure, nonzero exit.
# =============================================================================
r2="$scratch/r2-malformed"
_new_repo "$r2"
mkdir -p "$r2/.claude"
printf '{ "enabled": true, "kanban": { "source": "issues" ' > "$r2/.claude/maxine-agents.json"   # missing closing braces
out2=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r2" 2>&1)
rc2=$?
[ "$rc2" -ne 0 ] && ok "T2: malformed config is a STRUCTURAL failure (nonzero exit)" || bad "T2: should have failed, got rc=0"
case "$out2" in *"STRUCTURAL"*) ok "T2: reports STRUCTURAL FAILURE" ;; *) bad "T2: missing STRUCTURAL FAILURE marker: $out2" ;; esac

# =============================================================================
# T3 — healthy fixture: valid config, existing+executable gate.test,
# files-mode kanban (no label check noise), memory durability fully wired
# (symlink + git-tracked + sync log) -- expect ZERO WARNING lines.
# =============================================================================
r3="$scratch/r3-healthy"
_new_repo "$r3"
mkdir -p "$r3/.claude" "$r3/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r3/scripts/test.sh"
chmod +x "$r3/scripts/test.sh"
cat > "$r3/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"], "coverage": {"floor": null, "reason": "fixture: no coverage tool"}}, "memory": {"shared": true}}
EOF
mkdir -p "$r3/.claude/memory"
printf '# Memory index\n' > "$r3/.claude/memory/MEMORY.md"
git -C "$r3" add .claude scripts
git -C "$r3" commit -qm "healthy fixture"
fake_home3="$scratch/home3"
key3=$(echo "$r3" | sed 's/[^a-zA-Z0-9]/-/g')
mkdir -p "$fake_home3/.claude/projects/$key3"
ln -s "$r3/.claude/memory" "$fake_home3/.claude/projects/$key3/memory"
mkdir -p "$r3/.claude"
printf '=== fake sync ===\n' > "$r3/.claude/.memory-sync.log"
out3=$(HOME="$fake_home3" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r3" 2>&1)
rc3=$?
[ "$rc3" -eq 0 ] && ok "T3: healthy fixture exits 0" || bad "T3: exit $rc3 -- $out3"
warn_count3=$(printf '%s\n' "$out3" | grep -c "WARNING" || true)
[ "$warn_count3" -eq 0 ] && ok "T3: healthy fixture has ZERO warnings" || bad "T3: expected 0 warnings, got $warn_count3 -- $out3"
# LOOP101: the prompt-audit step is a `note` pointing at /doctor prompt-audit --
# present on a healthy repo, and never a WARNING (the zero-warning row above pins that).
printf '%s\n' "$out3" | grep -q "^\[doctor\] note: prompt audit: run Claude Code's '/doctor prompt-audit'" \
    && ok "T3: doctor prints the advisory prompt-audit note (LOOP101)" \
    || bad "T3: no prompt-audit note in the healthy run -- $out3"
printf '%s\n' "$out3" | grep -q "^\[doctor\] note: prompt audit:.*tests/" \
    && bad "T3: the prompt-audit note names a tests/ path an install does not have" \
    || ok "T3: the prompt-audit note names no tests/ path"

# =============================================================================
# T4 — missing entry point: gate.test points at a file that doesn't exist.
# =============================================================================
r4="$scratch/r4-missing-entry"
_new_repo "$r4"
mkdir -p "$r4/.claude"
cat > "$r4/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/does-not-exist.sh"}}
EOF
out4=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r4" 2>&1)
rc4=$?
[ "$rc4" -eq 0 ] && ok "T4: missing entry point is advisory (exit 0)" || bad "T4: should still exit 0, got $rc4"
case "$out4" in *"WARNING"*"does not exist"*) ok "T4: WARNING names the missing entry point" ;; *) bad "T4: expected a WARNING about the missing entry point: $out4" ;; esac

# T4b -- gate.test as a typed command: the first word is looked up on PATH, not as a repo file.
_t4b_run() {
    local d="$1" cmd="$2"
    _new_repo "$d"
    mkdir -p "$d/.claude"
    printf '{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "%s"}}\n' "$cmd" > "$d/.claude/maxine-agents.json"
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" PATH="$scratch/t4b-bin:$PATH" "$doctor" --repo-root "$d" 2>&1
}
mkdir -p "$scratch/t4b-bin"
printf '#!/bin/bash\nexit 0\n' > "$scratch/t4b-bin/npm"; chmod +x "$scratch/t4b-bin/npm"
out4b=$(_t4b_run "$scratch/r4b-npm" "npm test")
case "$out4b" in *"does not exist"*) bad "T4b: 'npm test' with npm on PATH must not warn about a missing file: $out4b" ;; *"command 'npm' is on PATH"*) ok "T4b: 'npm test' with npm on PATH is OK naming npm" ;; *) bad "T4b: no positive 'npm' line: $out4b" ;; esac
out4f=$(_t4b_run "$scratch/r4b-env1" "CI=1 npm test")
case "$out4f" in *"command 'npm' is on PATH"*) ok "T4b: a leading NAME=value word is skipped" ;; *) bad "T4b: 'CI=1 npm test' should check npm: $out4f" ;; esac
out4g=$(_t4b_run "$scratch/r4b-env2" "env CI=1 npm test")
case "$out4g" in *"command 'npm' is on PATH"*) ok "T4b: a leading env word and its assignments are skipped" ;; *) bad "T4b: 'env CI=1 npm test' should check npm: $out4g" ;; esac
out4h=$(_t4b_run "$scratch/r4b-fn" "warn x")
case "$out4h" in *"WARNING"*"command 'warn' is not on PATH"*) ok "T4b: a doctor-only function is not on PATH" ;; *) bad "T4b: 'warn x' must WARN not on PATH: $out4h" ;; esac
out4i=$(_t4b_run "$scratch/r4b-bi" "true")
case "$out4i" in *"command 'true' is"*) ok "T4b: a builtin is accepted" ;; *) bad "T4b: 'true' should be OK: $out4i" ;; esac
_new_repo "$scratch/r4b-rdy"
mkdir -p "$scratch/r4b-rdy/.claude"
printf '{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "npm test"}}\n' > "$scratch/r4b-rdy/.claude/maxine-agents.json"
out4j=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" PATH="$scratch/t4b-bin:$PATH" "$doctor" --repo-root "$scratch/r4b-rdy" --readiness 2>&1)
case "$out4j" in *"readiness R2"*"does not point"*) bad "T4b: --readiness warns R2 on 'npm test': $out4j" ;; *"readiness R2: one-command gate entry point wired"*) ok "T4b: --readiness R2 accepts 'npm test'" ;; *) bad "T4b: no R2 ok line: $out4j" ;; esac
out4c=$(_t4b_run "$scratch/r4b-nosuch" "nosuchtool-xyz test")
case "$out4c" in *"WARNING"*"command 'nosuchtool-xyz'"*) ok "T4b: an unknown command is a WARNING naming it" ;; *) bad "T4b: expected a WARNING naming the missing command: $out4c" ;; esac
out4d=$(_t4b_run "$scratch/r4b-path" "scripts/test.sh")
case "$out4d" in *"WARNING"*"does not exist"*) ok "T4b: a missing path-shaped gate.test keeps the missing-file WARNING" ;; *) bad "T4b: path-shaped missing file lost its WARNING: $out4d" ;; esac
mkdir -p "$scratch/r4b-ok/scripts"
printf '#!/bin/bash\nexit 0\n' > "$scratch/r4b-ok/scripts/test.sh"; chmod +x "$scratch/r4b-ok/scripts/test.sh"
out4e=$(_t4b_run "$scratch/r4b-ok" "scripts/test.sh")
case "$out4e" in *"gate.test entry point exists + executable"*) ok "T4b: a present path-shaped gate.test is OK" ;; *) bad "T4b: present entry point not OK: $out4e" ;; esac

# =============================================================================
# T5 — broken memory symlink: memory.shared true but symlink absent/wrong.
# =============================================================================
r5="$scratch/r5-broken-memory"
_new_repo "$r5"
mkdir -p "$r5/.claude"
cat > "$r5/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}, "memory": {"shared": true}}
EOF
mkdir -p "$r5/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r5/scripts/test.sh"; chmod +x "$r5/scripts/test.sh"
fake_home5="$scratch/home5-empty"
mkdir -p "$fake_home5"
out5=$(HOME="$fake_home5" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r5" 2>&1)
rc5=$?
[ "$rc5" -eq 0 ] && ok "T5: broken memory chain is advisory (exit 0)" || bad "T5: should still exit 0, got $rc5"
case "$out5" in *"WARNING"*"symlink"*) ok "T5: WARNING names the broken/missing symlink" ;; *) bad "T5: expected a symlink WARNING: $out5" ;; esac

# =============================================================================
# T6 — durability absent (memory.shared key unset): always a WARNING, never
# silent. A recorded decline (false) is covered by T6b.
# =============================================================================
r6="$scratch/r6-no-memory"
_new_repo "$r6"
mkdir -p "$r6/.claude" "$r6/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r6/scripts/test.sh"; chmod +x "$r6/scripts/test.sh"
cat > "$r6/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}}
EOF
out6=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r6" 2>&1)
case "$out6" in *"WARNING"*"durability is OFF"*) ok "T6: declined durability is a visible WARNING" ;; *) bad "T6: expected a durability-off WARNING: $out6" ;; esac

# T6b — a decline made at init (MEMORY_SHARED=false through init-generate.sh): a note, never a WARNING.
r6b="$scratch/r6b-declined-memory"
_new_repo "$r6b"
mkdir -p "$r6b/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r6b/scripts/test.sh"; chmod +x "$r6b/scripts/test.sh"
a6b="$scratch/a6b.answers"
printf '%s\n' CARD_PREFIX=FIX KANBAN_SOURCE=files GATE_TEST=scripts/test.sh SWIFT_DETECTED=false MEMORY_SHARED=false > "$a6b"
gen6b=$(MAXINE_AGENTS_REPOS_LIST="$scratch/repos6b.list" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" \
    "$repo_root/plugins/maxine-agents/scripts/init-generate.sh" "$a6b" --repo-root "$r6b" 2>&1) || bad "T6b: init-generate failed: $gen6b"
out6b=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r6b" 2>&1)
if printf '%s\n' "$out6b" | grep "WARNING" | grep -q "memory"; then bad "T6b: a recorded decline must not WARN: $out6b"; else ok "T6b: a recorded decline prints no memory WARNING"; fi
case "$out6b" in *"note: memory sharing is off"*) ok "T6b: a recorded decline prints a note" ;; *) bad "T6b: expected the decline note: $out6b" ;; esac

# =============================================================================
# T7 — issues mode, missing labels via the fake gh (only some labels exist).
# =============================================================================
r7="$scratch/r7-labels"
_new_repo "$r7"
mkdir -p "$r7/.claude" "$r7/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r7/scripts/test.sh"; chmod +x "$r7/scripts/test.sh"
cat > "$r7/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "issues", "repo": "example-org/example-repo"}, "gate": {"test": "scripts/test.sh"}}
EOF
gh_bin="$scratch/gh-bin"
mkdir -p "$gh_bin"
# LOOP213: REST only (`gh label list` / `gh repo view --json` are GraphQL and the stub refuses them, exit 9)
have_jq=1; command -v jq >/dev/null 2>&1 || have_jq=0   # the REST stub gh is a test double: it uses a system jq (T7, T8, T24)
if [ "$have_jq" -eq 1 ]; then
make_fake_gh_rest "$gh_bin"
printf '[{"name":"state:backlog"},{"name":"state:done"}]' > "$scratch/labels7.json"
printf '[{"name":"state:backlog"},{"name":"state:staged"},{"name":"state:in-progress"},{"name":"state:review"},{"name":"state:done"},{"name":"state:promoted"},{"name":"candidate:plugin"}]' > "$scratch/labels8.json"
out7=$(FAKE_GH_LABELS="$scratch/labels7.json" PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r7" 2>&1)
rc7=$?
[ "$rc7" -eq 0 ] && ok "T7: missing labels is advisory (exit 0)" || bad "T7: should still exit 0, got $rc7"
case "$out7" in *"WARNING"*"label vocabulary incomplete"*) ok "T7: WARNING names the incomplete label vocabulary" ;; *) bad "T7: expected a label-vocabulary WARNING: $out7" ;; esac
case "$out7" in *"kanban.sh init"*) ok "T7: WARNING points at 'kanban.sh init' as the fix" ;; *) bad "T7: expected a 'kanban.sh init' pointer: $out7" ;; esac

# =============================================================================
# T8 — complete labels: no label WARNING.
# =============================================================================
out8=$(FAKE_GH_LABELS="$scratch/labels8.json" PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r7" 2>&1)
case "$out8" in *"label vocabulary incomplete"*) bad "T8: should NOT warn once every label is present: $out8" ;; *) ok "T8: complete label vocabulary produces no WARNING" ;; esac
case "$out8" in *"ok: kanban label vocabulary present"*) ok "T8: reports labels present" ;; *) bad "T8: expected an ok line for labels: $out8" ;; esac

# T8b (LOOP213) — the label read is a PAGED REST read and a bad read is never a verdict:
#   a vocabulary spread over two pages (130 labels, the seven on page 2) is found;
#   a failed page and a truncated page are "could not list labels", never "vocabulary incomplete".
{ i=0; printf '['; while [ "$i" -lt 123 ]; do printf '{"name":"other:%s"},' "$i"; i=$((i + 1)); done
  printf '{"name":"state:backlog"},{"name":"state:staged"},{"name":"state:in-progress"},{"name":"state:review"},{"name":"state:done"},{"name":"state:promoted"},{"name":"candidate:plugin"}]'; } > "$scratch/labels8b.json"
out8b=$(FAKE_GH_LABELS="$scratch/labels8b.json" PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r7" 2>&1)
case "$out8b" in *"ok: kanban label vocabulary present"*) ok "T8b: a vocabulary on the second page of labels is found" ;; *) bad "T8b: expected the paged vocabulary to be found: $out8b" ;; esac
out8c=$(FAKE_GH_LABELS="$scratch/labels8b.json" FAKE_GH_FAILPAGE=2 PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r7" 2>&1); rc8c=$?
[ "$rc8c" -eq 0 ] && ok "T8c: a failed label page is advisory (exit 0)" || bad "T8c: should still exit 0, got $rc8c"
case "$out8c" in *"could not list labels"*) ok "T8c: a failed page is reported as unlistable" ;; *) bad "T8c: expected 'could not list labels': $out8c" ;; esac
case "$out8c" in *"vocabulary incomplete"*) bad "T8c: a failed page must not read as an incomplete vocabulary: $out8c" ;; *) ok "T8c: a failed page is not read as 'vocabulary incomplete'" ;; esac
out8d=$(FAKE_GH_LABELS="$scratch/labels8.json" FAKE_GH_TRUNCATE=1 PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r7" 2>&1)
case "$out8d" in *"could not list labels"*) ok "T8d: a truncated label page is reported as unlistable" ;; *) bad "T8d: expected 'could not list labels' for a truncated page: $out8d" ;; esac
case "$out8d" in *"vocabulary incomplete"*) bad "T8d: a truncated page must not read as an incomplete vocabulary: $out8d" ;; *) ok "T8d: a truncated page is not read as 'vocabulary incomplete'" ;; esac

else
    echo "  skipped: T7, T8 (no system jq to back the REST stub gh)"
fi

# =============================================================================
# T9 — swift-lsp recommendation: Swift-like repo, plugin not installed ->
# WARNING; installed -> no warning.
# =============================================================================
r9="$scratch/r9-swiftlsp"
_new_repo "$r9"
mkdir -p "$r9/.claude" "$r9/scripts" "$r9/Pkg"
printf '#!/bin/bash\nexit 0\n' > "$r9/scripts/test.sh"; chmod +x "$r9/scripts/test.sh"
: > "$r9/Pkg/Package.swift"
cat > "$r9/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}}
EOF
out9a=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r9" 2>&1)
if printf '%s\n' "$out9a" | grep "WARNING" | grep -q "swift-lsp"; then
    ok "T9: Swift repo without swift-lsp installed gets a WARNING"
else
    bad "T9: expected a swift-lsp WARNING: $out9a"
fi

with_lsp="$scratch/installed_with_lsp.json"
cat > "$with_lsp" <<'EOF'
{
  "version": 2,
  "plugins": {
    "swift-lsp@claude-plugins-official": [
      { "scope": "user", "installPath": "/fake/swift-lsp/1.0.0", "version": "1.0.0" }
    ]
  }
}
EOF
out9b=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$with_lsp" "$doctor" --repo-root "$r9" 2>&1)
if printf '%s\n' "$out9b" | grep "WARNING" | grep -q "swift-lsp"; then
    bad "T9b: should not warn once swift-lsp is installed: $out9b"
else
    ok "T9b: swift-lsp installed produces no WARNING"
fi

inst_maxine="$scratch/installed_maxine.json"
printf '{"version":2,"plugins":{"maxine-agents@test-market":[{"scope":"user","installPath":"/fake/maxine-agents/0.5.0","version":"0.5.0"}]}}\n' > "$inst_maxine"
out9c=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$inst_maxine" "$doctor" --repo-root "$r9" 2>&1)
case "$out9c" in
    *"no minPluginVersion set (installed maxine-agents "[0-9]*")"*) ok "T9c: the no-minimum note names the renamed plugin and a version" ;;
    *) bad "T9c: expected the maxine-agents no-minimum note: $out9c" ;;
esac

# =============================================================================
# T10 — deps tier table always printed (for any repo that HAS a config --
# the no-config case in T1 exits before reaching this section by design).
# =============================================================================
case "$out3" in *"dependency tiers"*) ok "T10: dependency tier table printed" ;; *) bad "T10: missing dependency tier table" ;; esac

# =============================================================================
# T11 — PR-gate coherence (LOOP23): gate.prRequires resolves to its default
# (["tests-green"]) while gate.stampCommands is left unconfigured (also
# defaults to []) -- the PR gate can never be satisfied. Advisory only.
# =============================================================================
r11="$scratch/r11-stamp-warn"
_new_repo "$r11"
mkdir -p "$r11/.claude" "$r11/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r11/scripts/test.sh"; chmod +x "$r11/scripts/test.sh"
cat > "$r11/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}}
EOF
out11=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r11" 2>&1)
rc11=$?
[ "$rc11" -eq 0 ] && ok "T11: unsatisfiable PR gate is advisory (exit 0)" || bad "T11: should still exit 0, got $rc11"
case "$out11" in *"WARNING"*"PR gate can never be satisfied"*) ok "T11: WARNING names the unsatisfiable PR gate" ;; *) bad "T11: expected the PR-gate WARNING: $out11" ;; esac

# =============================================================================
# T12 — both knobs explicitly set: gate.stampCommands configured alongside
# gate.prRequires -- no PR-gate WARNING.
# =============================================================================
r12="$scratch/r12-stamp-ok"
_new_repo "$r12"
mkdir -p "$r12/.claude" "$r12/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r12/scripts/test.sh"; chmod +x "$r12/scripts/test.sh"
cat > "$r12/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"], "prRequires": ["tests-green"]}}
EOF
out12=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r12" 2>&1)
case "$out12" in *"PR gate can never be satisfied"*) bad "T12: should NOT warn once stampCommands is configured: $out12" ;; *) ok "T12: both knobs set produces no PR-gate WARNING" ;; esac
case "$out12" in *"ok: gate.prRequires / gate.stampCommands are coherent"*) ok "T12: reports PR-gate coherence ok" ;; *) bad "T12: expected an ok line for PR-gate coherence: $out12" ;; esac

# =============================================================================
# T11b -- LOOP128: gate.prRequires without review-clean WARNs (the review
# panel is not enforced); with it (the shipped default) it is ok.
# =============================================================================
case "$out12" in *"WARNING"*"review panel enforcement is off"*) ;; *) bad "T11b: prRequires [tests-green] should WARN review enforcement off: $out12" ;; esac
case "$out12" in *"WARNING"*"review panel enforcement is off"*) ok "T11b: WARN when review-clean is missing from gate.prRequires" ;; esac
r11b="$scratch/r11b-review-on"
_new_repo "$r11b"
mkdir -p "$r11b/.claude" "$r11b/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r11b/scripts/test.sh"; chmod +x "$r11b/scripts/test.sh"
cat > "$r11b/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"], "prRequires": ["tests-green", "review-clean"]}}
EOF
out11b=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r11b" 2>&1)
case "$out11b" in *"review panel enforcement is off"*) bad "T11b: no WARN expected when review-clean is required: $out11b" ;; *) ok "T11b: no review WARN when review-clean is in gate.prRequires" ;; esac
case "$out11b" in *"ok: gate.prRequires enforces the review panel"*) ok "T11b: reports review enforcement ok" ;; *) bad "T11b: expected the review-clean ok line: $out11b" ;; esac

# =============================================================================
# T13 — gate.prRequires set to a tag OTHER than "tests-green" (stampCommands
# still empty): the check mirrors check-pre-pr.sh's OWN "tests-green"
# membership test, not a generic "any entries" test -- a requirement tag
# unrelated to the marker plane must never false-positive this WARNING.
# =============================================================================
r13="$scratch/r13-other-tag"
_new_repo "$r13"
mkdir -p "$r13/.claude" "$r13/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r13/scripts/test.sh"; chmod +x "$r13/scripts/test.sh"
cat > "$r13/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "prRequires": ["some-other-tag"]}}
EOF
out13=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r13" 2>&1)
case "$out13" in *"PR gate can never be satisfied"*) bad "T13: a non-tests-green prRequires tag must not trigger the stamp WARNING: $out13" ;; *) ok "T13: prRequires without 'tests-green' produces no PR-gate WARNING" ;; esac

# =============================================================================
# T14 — Signing (LOOP22): swift.developmentTeam committed in tracked config,
# NO .claude/signing.local present -> WARNING naming the tracked key.
# =============================================================================
r14="$scratch/r14-tracked-team"
_new_repo "$r14"
mkdir -p "$r14/.claude" "$r14/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r14/scripts/test.sh"; chmod +x "$r14/scripts/test.sh"
cat > "$r14/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}, "swift": {"developmentTeam": "STUBTEAM01"}}
EOF
out14=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r14" 2>&1)
rc14=$?
[ "$rc14" -eq 0 ] && ok "T14: tracked signing team is advisory (exit 0)" || bad "T14: should still exit 0, got $rc14"
case "$out14" in *"WARNING"*"swift.developmentTeam"*"committed in tracked"*) ok "T14: WARNING names the tracked swift.developmentTeam" ;; *) bad "T14: expected a tracked-signing-team WARNING: $out14" ;; esac
case "$out14" in *"signing.local"*) ok "T14: WARNING points at .claude/signing.local as the fix" ;; *) bad "T14: expected a signing.local pointer: $out14" ;; esac

# =============================================================================
# T15 — Signing (LOOP22): swift.developmentTeam committed in tracked config
# BUT .claude/signing.local is also present -> no WARNING (migration already
# covered).
# =============================================================================
r15="$scratch/r15-tracked-team-covered"
_new_repo "$r15"
mkdir -p "$r15/.claude" "$r15/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r15/scripts/test.sh"; chmod +x "$r15/scripts/test.sh"
cat > "$r15/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}, "swift": {"developmentTeam": "STUBTEAM01"}}
EOF
printf 'DEVELOPMENT_TEAM=STUBTEAM01\n' > "$r15/.claude/signing.local"
chmod 600 "$r15/.claude/signing.local"
out15=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r15" 2>&1)
case "$out15" in *"WARNING"*"swift.developmentTeam"*"committed in tracked"*) bad "T15: should NOT warn once signing.local is present: $out15" ;; *) ok "T15: signing.local present suppresses the tracked-team WARNING" ;; esac
case "$out15" in *"is also present"*) ok "T15: reports the tracked key as covered by signing.local" ;; *) bad "T15: expected an 'also present' ok line: $out15" ;; esac

# =============================================================================
# T16 — Signing (LOOP22): no swift.developmentTeam key at all -> no WARNING,
# no false positive.
# =============================================================================
case "$out3" in *"WARNING"*"swift.developmentTeam"*) bad "T16: healthy fixture (no swift key at all) should not get a signing WARNING: $out3" ;; *) ok "T16: no swift.developmentTeam key produces no signing WARNING" ;; esac

# =============================================================================
# T17 — LOOP30 (an upstream issue): the memory-sync log's last line is a
# structured "<ISO-ts> <leg> fail <detail>" breadcrumb (hooks/
# sync-shared-memory.sh's shape) -> a WARNING naming the failed attempt.
# T3's healthy fixture already proves the negative (its log content
# "=== fake sync ===" predates this shape and produces ZERO warnings) --
# this is the positive case.
# =============================================================================
r17="$scratch/r17-fail-log"
_new_repo "$r17"
mkdir -p "$r17/.claude" "$r17/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r17/scripts/test.sh"; chmod +x "$r17/scripts/test.sh"
cat > "$r17/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"]}, "memory": {"shared": true}}
EOF
mkdir -p "$r17/.claude/memory"
printf '# Memory index\n' > "$r17/.claude/memory/MEMORY.md"
git -C "$r17" add .claude scripts
git -C "$r17" commit -qm "fail-log fixture"
fake_home17="$scratch/home17"
key17=$(echo "$r17" | sed 's/[^a-zA-Z0-9]/-/g')
mkdir -p "$fake_home17/.claude/projects/$key17"
ln -s "$r17/.claude/memory" "$fake_home17/.claude/projects/$key17/memory"
printf '2020-01-01T00:00:00Z push fail push failed after retry\n' > "$r17/.claude/.memory-sync.log"
out17=$(HOME="$fake_home17" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r17" 2>&1)
rc17=$?
[ "$rc17" -eq 0 ] && ok "T17: failed last memory-sync is advisory (exit 0)" || bad "T17: should still exit 0, got $rc17"
case "$out17" in *"WARNING"*"last memory-sync attempt FAILED"*) ok "T17: WARNING names the failed last memory-sync" ;; *) bad "T17: expected a failed-last-sync WARNING: $out17" ;; esac

# =============================================================================
# T18 — LOOP30: a protected branch with an upstream configured, but a local
# commit touching .claude/memory/ that never reached it (ahead-count > 0,
# the FIX229 shape: committed but unpushed) -> a WARNING, independent of
# whether the sync log even mentions a failure (this fixture's log stays
# silent/absent -- the ahead-check is a live git check, not log-derived).
# =============================================================================
r18="$scratch/r18-ahead"
_new_repo "$r18"
mkdir -p "$r18/.claude" "$r18/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r18/scripts/test.sh"; chmod +x "$r18/scripts/test.sh"
cat > "$r18/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"]}, "memory": {"shared": true}}
EOF
mkdir -p "$r18/.claude/memory"
printf '# Memory index\n' > "$r18/.claude/memory/MEMORY.md"
git -C "$r18" add .claude scripts
git -C "$r18" commit -qm "ahead fixture"
bare18="$scratch/r18-origin.git"
git init -q --bare "$bare18"
git -C "$r18" remote add origin "$bare18"
git -C "$r18" push -q -u origin main
echo "unpushed lesson" >> "$r18/.claude/memory/MEMORY.md"
git -C "$r18" add .claude/memory
git -C "$r18" commit -qm "local-only memory update, deliberately not pushed"
fake_home18="$scratch/home18"
key18=$(echo "$r18" | sed 's/[^a-zA-Z0-9]/-/g')
mkdir -p "$fake_home18/.claude/projects/$key18"
ln -s "$r18/.claude/memory" "$fake_home18/.claude/projects/$key18/memory"
out18=$(HOME="$fake_home18" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r18" 2>&1)
rc18=$?
[ "$rc18" -eq 0 ] && ok "T18: ahead-unpushed memory commit is advisory (exit 0)" || bad "T18: should still exit 0, got $rc18"
case "$out18" in *"WARNING"*"ahead of the upstream"*) ok "T18: WARNING names the ahead-unpushed memory commit" ;; *) bad "T18: expected an ahead-unpushed WARNING: $out18" ;; esac

# =============================================================================
# T19 — AR-20 (pre-merge review): KANBAN_SOURCE (the env override
# _kanban_effective_source itself understands) must beat a committed
# kanban.source, exactly like it does for every other kanban.sh /
# merge-queue.sh caller. Before this fix, doctor read `devloop_config
# kanban.source` directly -- invisible to KANBAN_SOURCE (a DIFFERENT env
# var than the generic MAXINE_AGENTS_KANBAN_SOURCE devloop_config itself already
# honors) -- so it diagnosed the CONFIGURED backend ("issues") while the
# rest of the system was actually running "refs": a bogus "kanban.repo is
# unresolved" WARNING (issues-only) plus a SKIPPED tracker.remote
# reachability check (refs-only). Both runs pin PATH to a fake `gh` so the
# issues-mode auto-degrade-to-files rule (a separate, orthogonal knob of
# _kanban_effective_source) can't confound the KANBAN_SOURCE precedence
# question this test is actually asking.
# =============================================================================
r19="$scratch/r19-env-override"
_new_repo "$r19"
mkdir -p "$r19/.claude" "$r19/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r19/scripts/test.sh"; chmod +x "$r19/scripts/test.sh"
cat > "$r19/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "issues"}, "gate": {"test": "scripts/test.sh"}}
EOF

out19_base=$(PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r19" 2>&1)
case "$out19_base" in
    *"kanban.repo is unresolved but kanban.source is 'issues'"*) ok "T19 baseline: no env override -> doctor follows the committed 'issues' source" ;;
    *) bad "T19 baseline: expected the issues-mode kanban.repo WARNING: $out19_base" ;;
esac

out19=$(KANBAN_SOURCE=refs PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r19" 2>&1)
rc19=$?
[ "$rc19" -eq 0 ] && ok "T19: env-override run is still advisory (exit 0)" || bad "T19: should still exit 0, got $rc19"
case "$out19" in
    *"kanban.repo is unresolved but kanban.source is 'issues'"*) bad "T19: KANBAN_SOURCE=refs must beat the committed 'issues' source -- doctor must not diagnose issues-mode: $out19" ;;
    *) ok "T19: KANBAN_SOURCE=refs suppresses the issues-mode kanban.repo WARNING" ;;
esac
case "$out19" in
    *"kanban.source is 'refs' but tracker.remote"*"unreachable"*) ok "T19: doctor now runs the REFS-mode tracker.remote reachability check" ;;
    *) bad "T19: expected doctor to probe tracker.remote under the env-overridden 'refs' source: $out19" ;;
esac
case "$out19" in
    *"kanban.source is 'refs' -- label-vocabulary check only applies to issues mode"*) ok "T19: the label-vocabulary check also sees the env-overridden 'refs' source" ;;
    *) bad "T19: expected the label check's note to name 'refs', not 'issues': $out19" ;;
esac

# T19b: a tracker.remote git would read as an option is refused before git sees it
r19b="$scratch/r19b-remote-option"
_new_repo "$r19b"
git init -q --bare "${scratch:?}/r19b-origin.git"
git -C "$r19b" remote add origin "$scratch/r19b-origin.git"
mkdir -p "$r19b/.claude" "$r19b/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r19b/scripts/test.sh"; chmod +x "$r19b/scripts/test.sh"
printf '{"enabled": true, "kanban": {"source": "refs"}, "tracker": {"remote": "--upload-pack=touch %s/r19b-ran"}, "gate": {"test": "scripts/test.sh"}}\n' "$scratch" > "$r19b/.claude/maxine-agents.json"
out19b=$(PATH="$gh_bin:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r19b" 2>&1)
case "$out19b" in
    *"tracker.remote"*"refused"*) ok "T19b: doctor refuses a tracker.remote that starts with '-'" ;;
    *) bad "T19b: expected a refusal of the option-shaped tracker.remote: $out19b" ;;
esac
[ ! -e "$scratch/r19b-ran" ] && ok "T19b: ...and the command it names never runs" || bad "T19b: the --upload-pack command ran"

# =============================================================================
# T20 — LOOP67 readiness: the section is OPT-IN. A default run must not
# print it (every existing consumer's clean doctor run would otherwise
# sprout adoption WARNINGs about work it consciously has not done -- and
# T3's zero-warning healthy fixture would go red).
# =============================================================================
# Same env T3 used (HOME pinned at the fixture's fake harness home) --
# without it the memory-symlink check fires on the operator's real HOME and
# this arm would measure that, not the readiness change it is asserting on.
out20=$(HOME="$fake_home3" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r3" 2>&1)
case "$out20" in
    *"agentic readiness"*) bad "T20: the readiness section must not run without --readiness: $out20" ;;
    *) ok "T20: readiness is opt-in -- absent from a default run" ;;
esac
warn_count20=$(printf '%s\n' "$out20" | grep -c "WARNING" || true)
[ "$warn_count20" -eq 0 ] && ok "T20: the healthy fixture still has ZERO warnings by default" || bad "T20: default run gained $warn_count20 warning(s) -- $out20"

# =============================================================================
# T21 — readiness on a BARE repo (no config at all): every probe fails, the
# score is 0/5, and each gap names a concrete next action. This is the case
# the mode exists for, so it must run BEFORE the "no config, nothing to
# doctor" early return -- and it must still exit 0 (readiness diagnoses, it
# never gates).
# =============================================================================
r20="$scratch/r20-bare"
_new_repo "$r20"
mkdir -p "$r20/src"
printf '# TODO: a planted marker\n' > "$r20/src/a.py"
git -C "$r20" add -A >/dev/null 2>&1
git -C "$r20" commit -qm "bare fixture" >/dev/null 2>&1
out21=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r20" 2>&1)
rc21=$?
[ "$rc21" -eq 0 ] && ok "T21: readiness on a config-less repo still exits 0" || bad "T21: exit $rc21 -- $out21"
case "$out21" in *"-- agentic readiness --"*) ok "T21: the readiness section is printed" ;; *) bad "T21: no readiness section: $out21" ;; esac
case "$out21" in *"readiness score: 0/5"*) ok "T21: a bare repo scores 0/5" ;; *) bad "T21: expected 0/5: $out21" ;; esac
case "$out21" in *"hasn't run"*) ok "T21: readiness runs BEFORE the no-config early return (the note still follows)" ;; *) bad "T21: the no-config note should still print after readiness: $out21" ;; esac
for probe in R1 R2 R3 R4 R5; do
    case "$out21" in
        *"readiness $probe:"*) ok "T21: probe $probe reported" ;;
        *) bad "T21: probe $probe missing: $out21" ;;
    esac
done
case "$out21" in *"next actions (in order):"*) ok "T21: the score is followed by exact next actions" ;; *) bad "T21: no next-actions block: $out21" ;; esac
case "$out21" in *"adopt-apply.sh --claude-md-only"*) ok "T21: the CLAUDE.md gap names the exact adopt step" ;; *) bad "T21: R1's next action must name adopt-apply.sh: $out21" ;; esac
case "$out21" in *"adopt-apply.sh --intensity observe"*) ok "T21: the gitignore gap names the exact adopt step" ;; *) bad "T21: R3's next action must name adopt-apply.sh: $out21" ;; esac

# =============================================================================
# T22 — readiness on a FULLY-ADOPTED repo: 5/5, no readiness WARNINGs, and
# the next-actions block says there is nothing left to do (the positive
# case, so a probe that can only ever fail would be caught).
# =============================================================================
r22="$scratch/r22-ready"
_new_repo "$r22"
mkdir -p "$r22/.claude" "$r22/scripts" "$r22/kanban/backlog"
printf '#!/bin/bash\nexit 0\n' > "$r22/scripts/test.sh"; chmod +x "$r22/scripts/test.sh"
cat > "$r22/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"]}}
EOF
cat > "$r22/CLAUDE.md" <<'EOF'
# r22

## Non-negotiables
- The gate is `scripts/test.sh` and must be green before any PR.
EOF
printf '# r22\n' > "$r22/README.md"
# The fixture's coverage comes from the SAME list doctor's R3 probe reads
# (lib/gitignore-ensure.sh) -- a private copy here went stale the moment
# LOOP68 extended the list, and T22 turned red for the right reason.
. "$(dirname "$doctor")/../lib/gitignore-ensure.sh"
devloop_ensure_gitignore "$r22" >/dev/null
git -C "$r22" add -A >/dev/null 2>&1
git -C "$r22" commit -qm "adopted fixture" >/dev/null 2>&1
out22=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r22" 2>&1)
rc22=$?
[ "$rc22" -eq 0 ] && ok "T22: readiness on an adopted repo exits 0" || bad "T22: exit $rc22 -- $out22"
case "$out22" in *"readiness score: 5/5 (ready)"*) ok "T22: a fully-adopted repo scores 5/5 (ready)" ;; *) bad "T22: expected 5/5: $out22" ;; esac
ready_warns=$(printf '%s\n' "$out22" | grep "WARNING" | grep -c "readiness" || true)
case "$ready_warns" in ''|*[!0-9]*) ready_warns=0 ;; esac
[ "$ready_warns" -eq 0 ] && ok "T22: no readiness WARNINGs on an adopted repo" || bad "T22: $ready_warns readiness WARNING(s): $out22"
case "$out22" in *"next actions: none"*) ok "T22: next actions says there is nothing left to do" ;; *) bad "T22: expected an empty next-actions verdict: $out22" ;; esac
case "$out22" in *"-- knobs --"*) ok "T22: readiness does not short-circuit the rest of doctor" ;; *) bad "T22: the normal checks must still run after readiness: $out22" ;; esac

# =============================================================================
# T22b — LOOP151: R3 asks git, not a literal line. A .gitignore whose globs
# cover every tier-c pattern (`.claude/.*`, `.claude/worktrees/`,
# `.claude/signing.local`) passes, though no pattern appears verbatim; one that
# misses the worktrees still names that pattern.
# =============================================================================
r22b="$scratch/r22b-globs"
_new_repo "$r22b"
printf '.claude/.*\n.claude/worktrees/\n.claude/signing.local\n' > "$r22b/.gitignore"
git -C "$r22b" add -A >/dev/null 2>&1; git -C "$r22b" commit -qm "glob gitignore" >/dev/null 2>&1
out22b=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r22b" 2>&1)
case "$out22b" in *"ok: readiness R3: .gitignore covers every tier-c"*) ok "T22b: R3 credits glob coverage (git check-ignore on each pattern's sample path)" ;; *) bad "T22b: R3 should pass on globs: $(printf '%s\n' "$out22b" | grep R3)" ;; esac
printf '.claude/.*\n.claude/signing.local\n' > "$r22b/.gitignore"
out22c=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r22b" 2>&1)
case "$out22c" in *"R3: .gitignore is missing 1 tier-c pattern(s): .claude/worktrees/ "*) ok "T22b: R3 still names the one pattern nothing covers" ;; *) bad "T22b: expected only .claude/worktrees/ missing: $(printf '%s\n' "$out22c" | grep R3)" ;; esac

# T22c (fix round 1): only a .gitignore counts -- coverage that lives in
# .git/info/exclude is this machine's alone
r22c="$scratch/r22c-exclude"
_new_repo "$r22c"
printf 'node_modules/\n' > "$r22c/.gitignore"; mkdir -p "$r22c/.git/info"; printf '.claude/\n' >> "$r22c/.git/info/exclude"
out22x=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r22c" 2>&1)
case "$out22x" in *"WARNING: readiness R3: .gitignore is missing 11 tier-c pattern(s)"*) ok "T22c: coverage from .git/info/exclude alone does not pass R3" ;; *) bad "T22c: expected 11 missing: $(printf '%s\n' "$out22x" | grep R3)" ;; esac
# T22c (fix round 2): an untracked .gitignore is this checkout's alone, too
r22u="$scratch/r22u-untracked"
_new_repo "$r22u"
git -C "$r22u" commit -q --allow-empty -m init >/dev/null 2>&1
. "$(dirname "$doctor")/../lib/gitignore-ensure.sh"
devloop_ensure_gitignore "$r22u" >/dev/null
out22u=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r22u" 2>&1)
case "$out22u" in *"WARNING: readiness R3: .gitignore is missing 11 tier-c pattern(s)"*) ok "T22c: an untracked .gitignore does not pass R3" ;; *) bad "T22c: untracked: $(printf '%s\n' "$out22u" | grep R3)" ;; esac
git -C "$r22u" add .gitignore; git -C "$r22u" commit -qm gi >/dev/null 2>&1
out22v=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness --repo-root "$r22u" 2>&1)
case "$out22v" in *"ok: readiness R3: .gitignore covers every tier-c"*) ok "T22c: once committed, the same .gitignore passes" ;; *) bad "T22c: tracked: $(printf '%s\n' "$out22v" | grep R3)" ;; esac

# =============================================================================
# T22d — LOOP151: run from a worktree, the readiness probes score the
# worktree (its CLAUDE.md), not the main checkout, and say so.
# =============================================================================
r22d="$scratch/r22d-main"
_new_repo "$r22d"
git -C "$r22d" commit -q --allow-empty -m "main" >/dev/null 2>&1
git -C "$r22d" worktree add -q -b lane "$r22d/.claude/worktrees/lane" >/dev/null 2>&1
printf '# lane\n\n## Non-negotiables\n- The gate is `scripts/test.sh`.\n' > "$r22d/.claude/worktrees/lane/CLAUDE.md"
out22d=$(cd "$r22d/.claude/worktrees/lane" && MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness 2>&1)
case "$out22d" in *"ok: readiness R1: CLAUDE.md present and current"*) ok "T22d: from a worktree, R1 reads the worktree's CLAUDE.md" ;; *) bad "T22d: R1 scored the wrong tree: $(printf '%s\n' "$out22d" | grep R1)" ;; esac
case "$out22d" in *"note: readiness scores the worktree "*"/.claude/worktrees/lane"*) ok "T22d: doctor names the worktree it scored" ;; *) bad "T22d: no worktree note: $(printf '%s\n' "$out22d" | head -5)" ;; esac
out22e=$(cd "$r22d" && MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --readiness 2>&1)
case "$out22e" in *"readiness R1: no CLAUDE.md"*) ok "T22d: from the main checkout, R1 reads the main checkout" ;; *) bad "T22d: main run: $(printf '%s\n' "$out22e" | grep R1)" ;; esac

# =============================================================================
# T23 — #195: a memory.bak.* sibling of the harness path that holds a *.md
# the shared store lacks (by name) -> a WARNING (memories silently out of
# context); once the file is present in the store, no WARNING.
# =============================================================================
r23="$scratch/r23-unmigrated-bak"
_new_repo "$r23"
mkdir -p "$r23/.claude" "$r23/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r23/scripts/test.sh"; chmod +x "$r23/scripts/test.sh"
cat > "$r23/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"]}, "memory": {"shared": true}}
EOF
mkdir -p "$r23/.claude/memory"
printf '# Memory index\n' > "$r23/.claude/memory/MEMORY.md"
git -C "$r23" add .claude scripts
git -C "$r23" commit -qm "bak fixture"
fake_home23="$scratch/home23"
key23=$(echo "$r23" | sed 's/[^a-zA-Z0-9]/-/g')
mkdir -p "$fake_home23/.claude/projects/$key23/memory.bak.20200101T000000Z"
ln -s "$r23/.claude/memory" "$fake_home23/.claude/projects/$key23/memory"
printf '# Memory index\n' > "$fake_home23/.claude/projects/$key23/memory.bak.20200101T000000Z/MEMORY.md"
printf 'lost\n' > "$fake_home23/.claude/projects/$key23/memory.bak.20200101T000000Z/lost.md"
printf '=== fake sync ===\n' > "$r23/.claude/.memory-sync.log"
out23=$(HOME="$fake_home23" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r23" </dev/null 2>&1)
rc23=$?
[ "$rc23" -eq 0 ] && ok "T23: un-migrated backup is advisory (exit 0)" || bad "T23: should still exit 0, got $rc23"
case "$out23" in *"WARNING"*"memory.bak.20200101T000000Z"*"not in"*) ok "T23: WARNING names the backup holding un-migrated memories" ;; *) bad "T23: expected an un-migrated-backup WARNING: $out23" ;; esac
printf 'lost\n' > "$r23/.claude/memory/lost.md"
out23b=$(HOME="$fake_home23" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r23" </dev/null 2>&1)
case "$out23b" in *"memory.bak."*"not in"*) bad "T23: no WARNING expected once the file is migrated: $out23b" ;; *) ok "T23: migrated backup produces no WARNING" ;; esac

# =============================================================================
# T24 — #194: issues mode on a repo whose GitHub Issues are DISABLED. `gh
# label list` still passes there, so the label check alone read green. Doctor
# also asks the repository over REST (LOOP213: `gh api repos/<kanban.repo> --jq
# .has_issues`; `gh repo view --json` is GraphQL) and WARNs on false with the
# remedy; true is silent; a gh failure or an unparseable reply is advisory (no
# WARNING). The fake gh answers the label list completely, so any WARNING here
# comes from the Issues-enabled probe alone.
# =============================================================================
r24="$scratch/r24-issues-disabled"
_new_repo "$r24"
mkdir -p "$r24/.claude" "$r24/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r24/scripts/test.sh"; chmod +x "$r24/scripts/test.sh"
cat > "$r24/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "issues", "repo": "example-org/example-repo"}, "gate": {"test": "scripts/test.sh"}}
EOF
if [ "$have_jq" -eq 1 ]; then
gh24="$scratch/gh24-bin"
make_fake_gh_rest "$gh24"
cp "$scratch/labels8.json" "$scratch/labels24.json"   # the label list is complete, so any WARNING here is the Issues-enabled probe's
gh24_log="$scratch/gh24.log"
: > "$gh24_log"
printf '{"full_name":"example-org/example-repo","has_issues":false}' > "$scratch/repo24f.json"
printf '{"full_name":"example-org/example-repo","has_issues":true}' > "$scratch/repo24t.json"
printf '{"full_name":"example-org/example-repo","has_issues":"banana"}' > "$scratch/repo24j.json"
printf '{"full_name":"example-org/example-repo"}' > "$scratch/repo24n.json"
out24=$(FAKE_GH_LOG="$gh24_log" FAKE_GH_LABELS="$scratch/labels24.json" FAKE_GH_REPOJSON="$scratch/repo24f.json" PATH="$gh24:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r24" </dev/null 2>&1)
rc24=$?
[ "$rc24" -eq 0 ] && ok "T24: Issues-disabled is advisory (exit 0)" || bad "T24: should still exit 0, got $rc24"
case "$out24" in *"WARNING"*"Issues are disabled on example-org/example-repo"*) ok "T24: has_issues=false produces a WARNING" ;; *) bad "T24: expected an Issues-disabled WARNING: $out24" ;; esac
case "$out24" in *"set kanban.source: files"*) ok "T24: WARNING carries the remedy (enable Issues, or kanban.source: files)" ;; *) bad "T24: expected the remedy in the WARNING: $out24" ;; esac
grep -q "^api repos/example-org/example-repo --jq .has_issues" "$gh24_log" && ok "T24: doctor queried the repo's has_issues over REST" || bad "T24: no repo REST call logged: $(cat "$gh24_log")"
grep -q "^api repos/example-org/example-repo/labels?per_page=100&page=1 " "$gh24_log" && ok "T24: doctor read the labels over paged REST" || bad "T24: no labels REST call logged: $(cat "$gh24_log")"
grep -qE "^(repo|label) " "$gh24_log" && bad "T24: a GraphQL gh repo|label call was made: $(cat "$gh24_log")" || ok "T24: no gh repo view / gh label list call (GraphQL) was made"
out24t=$(FAKE_GH_LABELS="$scratch/labels24.json" FAKE_GH_REPOJSON="$scratch/repo24t.json" PATH="$gh24:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r24" </dev/null 2>&1)
case "$out24t" in *"Issues are disabled"*) bad "T24: has_issues=true must not WARN: $out24t" ;; *) ok "T24: has_issues=true produces no Issues-disabled WARNING" ;; esac
out24f=$(FAKE_GH_LABELS="$scratch/labels24.json" FAKE_GH_REPO_FAIL=1 PATH="$gh24:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r24" </dev/null 2>&1)
rc24f=$?
[ "$rc24f" -eq 0 ] && ok "T24: a failing repository read does not crash doctor" || bad "T24: gh failure made doctor exit $rc24f"
case "$out24f" in *"Issues are disabled"*) bad "T24: a gh failure must stay silent: $out24f" ;; *) ok "T24: a failing repository read produces no WARNING" ;; esac
out24j=$(FAKE_GH_LABELS="$scratch/labels24.json" FAKE_GH_REPOJSON="$scratch/repo24j.json" PATH="$gh24:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r24" </dev/null 2>&1)
case "$out24j" in *"Issues are disabled"*) bad "T24: an unparseable reply must stay silent: $out24j" ;; *) ok "T24: an unparseable reply produces no WARNING" ;; esac
out24n=$(FAKE_GH_LABELS="$scratch/labels24.json" FAKE_GH_REPOJSON="$scratch/repo24n.json" PATH="$gh24:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r24" </dev/null 2>&1)
case "$out24n" in *"Issues are disabled"*) bad "T24: a reply without has_issues must stay silent: $out24n" ;; *) ok "T24: a reply without has_issues produces no WARNING" ;; esac

else
    echo "  skipped: T24 (no system jq to back the REST stub gh)"
fi

# =============================================================================
# T25 — #211: on a fork gh resolves its default repository to the PARENT
# unless `gh repo set-default` ran, so every bare `gh pr ...` targets the
# wrong repo. Doctor WARNs (advisory) when `gh repo set-default --view`
# prints a non-empty repo that disagrees with origin's owner/repo; it is
# silent on agreement, on an empty view, on a failing gh and with no gh.
# =============================================================================
r25="$scratch/r25-fork"
_new_repo "$r25"
mkdir -p "$r25/.claude" "$r25/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r25/scripts/test.sh"; chmod +x "$r25/scripts/test.sh"
cat > "$r25/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh"}}
EOF
git -C "$r25" remote add origin "https://github.com/fork-owner/proj.git"
gh25="$scratch/gh25-bin"
mkdir -p "$gh25"
cat > "$gh25/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_GH_LOG:-/dev/null}"
if [ "$1" = "repo" ] && [ "$2" = "set-default" ]; then
    [ "${FAKE_GH_SETDEFAULT:-}" = "fail" ] && { echo "gh: not logged in" >&2; exit 1; }
    [ -n "${FAKE_GH_SETDEFAULT:-}" ] && printf '%s\n' "$FAKE_GH_SETDEFAULT"
    exit 0
fi
exit 0
EOF
chmod +x "$gh25/gh"
gh25_log="$scratch/gh25.log"
: > "$gh25_log"
out25=$(FAKE_GH_LOG="$gh25_log" FAKE_GH_SETDEFAULT='upstream/proj' PATH="$gh25:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25" </dev/null 2>&1)
rc25=$?
[ "$rc25" -eq 0 ] && ok "T25: a disagreeing gh default is advisory (exit 0)" || bad "T25: should still exit 0, got $rc25"
case "$out25" in *"WARNING"*"upstream/proj"*"fork-owner/proj"*) ok "T25: default upstream/proj vs origin fork-owner/proj produces a WARNING naming both" ;; *) bad "T25: expected a default-repo WARNING: $out25" ;; esac
case "$out25" in *"gh repo set-default fork-owner/proj"*) ok "T25: WARNING carries the remedy (gh repo set-default <origin slug>)" ;; *) bad "T25: expected the set-default remedy: $out25" ;; esac
grep -q "^repo set-default --view" "$gh25_log" && ok "T25: doctor asked gh repo set-default --view" || bad "T25: no set-default --view call logged: $(cat "$gh25_log")"
out25a=$(FAKE_GH_SETDEFAULT='fork-owner/proj' PATH="$gh25:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25" </dev/null 2>&1)
case "$out25a" in *"gh repo set-default"*) bad "T25: an agreeing default must not WARN: $out25a" ;; *) ok "T25: default fork-owner/proj matching origin produces no default-repo WARNING" ;; esac
out25c=$(FAKE_GH_SETDEFAULT='Fork-Owner/Proj' PATH="$gh25:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25" </dev/null 2>&1)
case "$out25c" in *"gh repo set-default"*) bad "T25: a case-only difference must not WARN: $out25c" ;; *) ok "T25: the comparison is case-insensitive" ;; esac
out25e=$(PATH="$gh25:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25" </dev/null 2>&1)
case "$out25e" in *"gh repo set-default"*) bad "T25: an empty view must stay silent: $out25e" ;; *) ok "T25: an empty set-default view produces no WARNING" ;; esac
out25f=$(FAKE_GH_SETDEFAULT=fail PATH="$gh25:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25" </dev/null 2>&1)
rc25f=$?
{ [ "$rc25f" -eq 0 ] && case "$out25f" in *"gh repo set-default"*) false ;; *) true ;; esac; } \
    && ok "T25: a failing/unauthenticated gh stays silent and does not crash doctor" || bad "T25: gh failure was not silent (rc=$rc25f): $out25f"
out25n=$(FAKE_GH_SETDEFAULT='upstream/proj' PATH="$MAXINE_AGENTS_PATH_SANS_GH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25" </dev/null 2>&1)
case "$out25n" in *"gh repo set-default"*) bad "T25: with gh absent the check must stay silent: $out25n" ;; *) ok "T25: gh absent produces no default-repo WARNING" ;; esac
# an origin that names no remote repo (local path) has nothing to compare
r25b="$scratch/r25b-local-origin"
_new_repo "$r25b"
mkdir -p "$r25b/.claude" "$r25b/scripts"
cp "$r25/scripts/test.sh" "$r25b/scripts/test.sh"; cp "$r25/.claude/maxine-agents.json" "$r25b/.claude/maxine-agents.json"
git -C "$r25b" remote add origin "$scratch/some-bare.git"
out25l=$(FAKE_GH_SETDEFAULT='upstream/proj' PATH="$gh25:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r25b" </dev/null 2>&1)
case "$out25l" in *"gh repo set-default"*) bad "T25: a local-path origin has no slug to compare: $out25l" ;; *) ok "T25: an origin with no repo slug produces no WARNING" ;; esac

# =============================================================================
# T26 -- #197 (Guard only): memory.shared + kanban.source=issues + the repo's
# current branch protected (the only branch sync-shared-memory.sh ever pushes
# from) -> one WARNING that Issue text is untrusted input reaching the
# protected branch via shared memory unreviewed, naming the mitigation (memory.shared false or kanban.source files), no issue number.
# Silent when any of the three legs is off. gh is absent (no real gh call).
# =============================================================================
_t26_repo() {   # <dir> <branch> <memory.shared> <kanban.source>
    _new_repo "$1"
    mkdir -p "$1/.claude" "$1/scripts"
    printf '#!/bin/bash\nexit 0\n' > "$1/scripts/test.sh"; chmod +x "$1/scripts/test.sh"
    printf '{"enabled": true, "kanban": {"source": "%s", "repo": "o/r"}, "gate": {"test": "scripts/test.sh"}, "memory": {"shared": %s}}\n' "$4" "$3" > "$1/.claude/maxine-agents.json"
    git -C "$1" symbolic-ref HEAD "refs/heads/$2"
    git -C "$1" add .claude scripts
    git -C "$1" commit -qm "t26 fixture"
}
_t26_run() {
    env -u KANBAN_SOURCE HOME="$scratch/home26" PATH="$scratch/gh26-bin:$PATH" \
        MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$1" </dev/null 2>&1
}
mkdir -p "$scratch/home26" "$scratch/gh26-bin"
printf '#!/bin/bash\nexit 0\n' > "$scratch/gh26-bin/gh"; chmod +x "$scratch/gh26-bin/gh"   # inert gh: issues mode needs one on PATH (else it degrades to files)
r26="$scratch/r26-untrusted"
_t26_repo "$r26" main true issues
out26=$(_t26_run "$r26")
rc26=$?
[ "$rc26" -eq 0 ] && ok "T26: the untrusted-input guard is advisory (exit 0)" || bad "T26: should exit 0, got $rc26"
case "$out26" in *"WARNING"*"untrusted"*"through shared memory"*"set memory.shared to false or kanban.source to files"*) ok "T26: shared + issues + protected branch WARNs, naming the mitigation" ;; *) bad "T26: expected the untrusted-input WARNING: $out26" ;; esac
case "$out26" in *"#197"*|*"github.com"*|*"tracker"*) bad "T26: the text must not name an issue or tracker: $out26" ;; *) ok "T26: the text names no issue number or tracker" ;; esac
r26b="$scratch/r26b-shared-off"
_t26_repo "$r26b" main false issues
case "$(_t26_run "$r26b")" in *"through shared memory"*) bad "T26: memory.shared=false must not WARN" ;; *) ok "T26: memory.shared=false produces no guard WARNING" ;; esac
r26c="$scratch/r26c-files"
_t26_repo "$r26c" main true files
case "$(_t26_run "$r26c")" in *"through shared memory"*) bad "T26: kanban.source=files must not WARN" ;; *) ok "T26: kanban.source=files produces no guard WARNING" ;; esac
r26d="$scratch/r26d-unprotected"
_t26_repo "$r26d" feature/x true issues
case "$(_t26_run "$r26d")" in *"through shared memory"*) bad "T26: a non-protected branch (hook never syncs there) must not WARN" ;; *) ok "T26: a non-protected branch produces no guard WARNING" ;; esac
out26e=$(env KANBAN_SOURCE=files HOME="$scratch/home26" PATH="$scratch/gh26-bin:$PATH" \
    MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r26" </dev/null 2>&1)
case "$out26e" in *"through shared memory"*) bad "T26: a KANBAN_SOURCE=files env override must not WARN" ;; *) ok "T26: the guard follows the effective kanban source (env override)" ;; esac
# =============================================================================
# T27 -- LOOP271: a default branch that cannot be resolved (rc 2: remotes exist, none is origin, none chosen) is reported as
# unresolved, not "coherent (committed config of main)" read from the defaults; no remote at all (rc 1) keeps "main".
# =============================================================================
r27="$scratch/r27-no-origin"
_new_repo "$r27"
mkdir -p "$r27/.claude" "$r27/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r27/scripts/test.sh"; chmod +x "$r27/scripts/test.sh"
cat > "$r27/.claude/maxine-agents.json" <<'EOF'
{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"]}}
EOF
git -C "$r27" add .claude scripts && git -C "$r27" commit -qm cfg && git -C "$r27" branch -q -M trunk
git -C "$r27" remote add upstream "$scratch/r27-upstream.git"
git -C "$r27" remote add fork "$scratch/r27-fork.git"   # LOOP272: a single non-origin remote resolves; two, none chosen, stay rc 2
out27=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r27" </dev/null 2>&1)
case "$out27" in *"WARNING: could not resolve the default branch (no remote named origin"*) ok "T27: an unresolvable default branch is reported (rc 2), naming the reason" ;; *) bad "T27: expected a could-not-resolve WARNING: $out27" ;; esac
# a committed, coherent config on main + a git whose symbolic-ref fails (rc 2): the parent printed "coherent (committed
# config of main)" here, read from the guessed main
r27c="$scratch/r27c-faulty-git"
_new_repo "$r27c"
mkdir -p "$r27c/.claude" "$r27c/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r27c/scripts/test.sh"; chmod +x "$r27c/scripts/test.sh"
cp "$r27/.claude/maxine-agents.json" "$r27c/.claude/maxine-agents.json"
git -C "$r27c" add .claude scripts && git -C "$r27c" commit -qm cfg && git -C "$r27c" branch -q -M main
gshim27="$scratch/gshim27"; mkdir -p "$gshim27"
real_git27=$(command -v git)
printf '#!/bin/bash\ncase " $* " in *" symbolic-ref "*) echo "fatal: cannot fork" >&2; exit 128 ;; esac\nexec "%s" "$@"\n' "$real_git27" > "$gshim27/git"; chmod +x "$gshim27/git"
out27c=$(PATH="$gshim27:$PATH" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r27c" </dev/null 2>&1)
case "$out27c" in *"WARNING: could not resolve the default branch (fatal: cannot fork"*) ok "T27: a failing default-branch lookup is reported with git's error" ;; *) bad "T27: expected a could-not-resolve WARNING: $out27c" ;; esac
case "$out27c" in *"committed config of"*) bad "T27: must say nothing about the committed config of a guessed main (parent: a bogus 'no gate.test in the committed config of main'): $out27c" ;; *) ok "T27: nothing is claimed about the committed config of main when the default branch is unresolved" ;; esac
r27b="$scratch/r27b-no-remote"
_new_repo "$r27b"
mkdir -p "$r27b/.claude" "$r27b/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r27b/scripts/test.sh"; chmod +x "$r27b/scripts/test.sh"
cp "$r27/.claude/maxine-agents.json" "$r27b/.claude/maxine-agents.json"
git -C "$r27b" add .claude scripts && git -C "$r27b" commit -qm cfg && git -C "$r27b" branch -q -M trunk
out27b=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r27b" </dev/null 2>&1)
case "$out27b" in *"committed config of main"*) ok "T27: no remote and no main (rc 1) keeps the main default (unchanged)" ;; *) bad "T27: rc 1 behaviour changed: $out27b" ;; esac

# =============================================================================
# T28 -- LOOP127: the coverage decision. A repo with a gate.test and no
# gate.coverage WARNs; floor null + reason is a decision (ok, no WARN);
# a command with a stamp under the floor WARNs; a stamp more than ratchetStep
# above the floor WARNs with the number to raise it to (the ratchet), unless
# ratchet is false; a stamp within the step is ok.
# =============================================================================
_t28_repo() { # <dir> <gate-json>
    _new_repo "$1"
    mkdir -p "$1/.claude" "$1/scripts"
    printf '#!/bin/bash\nexit 0\n' > "$1/scripts/test.sh"; chmod +x "$1/scripts/test.sh"
    printf '{"enabled": true, "kanban": {"source": "files"}, "gate": %s}' "$2" > "$1/.claude/maxine-agents.json"
}
r28a="$scratch/r28a-missing"
_t28_repo "$r28a" '{"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"], "prRequires": ["tests-green", "review-clean"]}'
out28a=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28a" </dev/null 2>&1)
case "$out28a" in *"WARNING: gate.coverage is unset while this repo has a gate"*) ok "T28a: a gate with no gate.coverage WARNs" ;; *) bad "T28a: expected the missing-knob WARNING: $out28a" ;; esac
r28b="$scratch/r28b-reason"
_t28_repo "$r28b" '{"test": "scripts/test.sh", "coverage": {"floor": null, "reason": "no tool"}}'
out28b=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28b" </dev/null 2>&1)
case "$out28b" in *"gate.coverage is unset"*) bad "T28b: floor null + reason is a decision, not a WARNING: $out28b" ;; *) ok "T28b: floor null + reason -> no missing-knob WARNING" ;; esac
case "$out28b" in *"ok: gate.coverage: none by decision -- no tool"*) ok "T28b: the recorded reason is reported ok" ;; *) bad "T28b: expected the none-by-decision ok line: $out28b" ;; esac
r28c="$scratch/r28c-ratchet"
_t28_repo "$r28c" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": 70}}'
mkdir -p "$r28c/.claude/.pr-checks"
printf '{"sha":"abc","total":78.5,"floor":70,"command":"scripts/coverage.sh","timestamp":"t"}\n' > "$r28c/.claude/.pr-checks/HEAD-coverage.json"
out28c=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28c" </dev/null 2>&1)
case "$out28c" in *"WARNING: coverage measured at 78.5% exceeds gate.coverage.floor (70%) by more than ratchetStep (1)"*"raise gate.coverage.floor to 78.5"*) ok "T28c: an un-ratcheted floor WARNs with the number to raise it to" ;; *) bad "T28c: expected the ratchet WARNING: $out28c" ;; esac
case "$out28c" in *"gate.coverage is unset"*) bad "T28c: a set command must not read as a missing knob" ;; *) ok "T28c: a set command is not a missing knob" ;; esac
printf '{"sha":"abc","total":70.5,"floor":70,"command":"scripts/coverage.sh","timestamp":"t"}\n' > "$r28c/.claude/.pr-checks/HEAD-coverage.json"
out28d=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28c" </dev/null 2>&1)
case "$out28d" in *"exceeds gate.coverage.floor"*) bad "T28d: a total within ratchetStep must not nag: $out28d" ;; *) ok "T28d: a total within ratchetStep is not a ratchet nag" ;; esac
case "$out28d" in *"ok: last coverage stamp 70.5% holds the floor 70%"*) ok "T28d: a held floor is reported ok" ;; *) bad "T28d: expected the holds-the-floor ok line: $out28d" ;; esac
printf '{"sha":"abc","total":61,"floor":70,"command":"scripts/coverage.sh","timestamp":"t"}\n' > "$r28c/.claude/.pr-checks/HEAD-coverage.json"
out28e=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28c" </dev/null 2>&1)
case "$out28e" in *"WARNING: coverage measured at 61% is below gate.coverage.floor (70%)"*) ok "T28e: a total below the floor WARNs" ;; *) bad "T28e: expected the below-floor WARNING: $out28e" ;; esac
r28f="$scratch/r28f-noratchet"
_t28_repo "$r28f" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": 70, "ratchet": false}}'
mkdir -p "$r28f/.claude/.pr-checks"
printf '{"sha":"abc","total":78.5,"floor":70,"command":"scripts/coverage.sh","timestamp":"t"}\n' > "$r28f/.claude/.pr-checks/HEAD-coverage.json"
out28f=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28f" </dev/null 2>&1)
case "$out28f" in *"exceeds gate.coverage.floor"*) bad "T28f: ratchet false must silence the nag: $out28f" ;; *) ok "T28f: gate.coverage.ratchet false silences the ratchet nag" ;; esac
r28g="$scratch/r28g-nostamp"
_t28_repo "$r28g" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": 70}}'
out28g=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28g" </dev/null 2>&1)
case "$out28g" in *"note: no coverage stamp yet"*) ok "T28g: a command with no stamp yet is a note, not a WARNING" ;; *) bad "T28g: expected the no-stamp note: $out28g" ;; esac
# T28h-j (fix round 1): a floor present but not a number WARNs (security I2); a command with
# shell operators or quotes WARNs (it can never be stamped, correctness I2); a command with
# floor null is the leg off by decision -- ok, no WARNING (correctness I4).
r28h="$scratch/r28h-badfloor"
_t28_repo "$r28h" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": "80%"}}'
out28h=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28h" </dev/null 2>&1)
case "$out28h" in *"WARNING: gate.coverage.floor ('80%') is not a number"*) ok "T28h: a non-numeric floor WARNs" ;; *) bad "T28h: expected the non-numeric-floor WARNING: $out28h" ;; esac
case "$out28h" in *"floor 0%"*) bad "T28h: a non-numeric floor must not read as 0: $out28h" ;; *) ok "T28h: a non-numeric floor is not reported as floor 0%" ;; esac
r28i="$scratch/r28i-compound"
_t28_repo "$r28i" '{"test": "scripts/test.sh", "coverage": {"command": "make cov && scripts/total.sh", "floor": 50}}'
out28i=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28i" </dev/null 2>&1)
case "$out28i" in *"WARNING: gate.coverage.command ('make cov && scripts/total.sh') is not one command word plus plain arguments"*) ok "T28i: a compound coverage command WARNs" ;; *) bad "T28i: expected the compound-command WARNING: $out28i" ;; esac
r28j="$scratch/r28j-cmdnull"
_t28_repo "$r28j" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": null}}'
out28j=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28j" </dev/null 2>&1)
case "$out28j" in *"ok: gate.coverage: off by decision (floor null)"*) ok "T28j: command + floor null is the leg off by decision" ;; *) bad "T28j: expected the off-by-decision ok line: $out28j" ;; esac
case "$out28j" in *"WARNING: gate.coverage"*|*"WARNING: coverage"*) bad "T28j: floor null must not WARN: $out28j" ;; *) ok "T28j: command + floor null raises no coverage WARNING" ;; esac
# T28k (round 3): a floor the config reader cannot read (an object) WARNs, never reads as 0 or null;
# a duplicated floor key is read first-occurrence, as the hooks read it (80, not jq's last null)
r28k="$scratch/r28k-unread"
_t28_repo "$r28k" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": {"min": 80}}}'
out28k=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28k" </dev/null 2>&1)
case "$out28k" in *"WARNING: gate.coverage.floor ('unreadable"*) ok "T28k: an unreadable floor WARNs" ;; *) bad "T28k: expected the unreadable-floor WARNING: $out28k" ;; esac
case "$out28k" in *devloop-awk-config*) bad "T28k: the raw awk-reader diagnostic leaked into the doctor output (LOOP289): $out28k" ;; *) ok "T28k: no raw awk-reader diagnostic ahead of the WARNING (LOOP289)" ;; esac
r28l="$scratch/r28l-dup"
_t28_repo "$r28l" '{"test": "scripts/test.sh", "coverage": {"command": "scripts/coverage.sh", "floor": 80, "floor": null}}'
out28l=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r28l" </dev/null 2>&1)
case "$out28l" in *"ok: gate.coverage: command 'scripts/coverage.sh', floor 80%"*) ok "T28l: a duplicated floor key reads first-occurrence (80), as the hooks do" ;; *) bad "T28l: expected floor 80 from the first key: $out28l" ;; esac

# =============================================================================
# T29 (LOOP299, #531) -- advisory notes for hook registrations that duplicate a
# plugin hook, and for git hook managers. Scratch HOME; note lines only: the exit
# code and WARNING count match the same fixture without the files, and neither
# the fixture nor the fake HOME changes.
# =============================================================================
r29="$scratch/r29-hooks"
_new_repo "$r29"
mkdir -p "$r29/.claude" "$r29/scripts"
printf '#!/bin/bash\nexit 0\n' > "$r29/scripts/test.sh"
chmod +x "$r29/scripts/test.sh"
printf '%s\n' '{"enabled": true, "kanban": {"source": "files"}, "gate": {"test": "scripts/test.sh", "stampCommands": ["scripts/test.sh"], "coverage": {"floor": null, "reason": "fixture: no coverage tool"}}}' > "$r29/.claude/maxine-agents.json"
home29="$scratch/home29"
mkdir -p "$home29/.claude"
_t29_run() { HOME="$home29" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r29" </dev/null 2>&1; }
_t29_sum() { { find "$r29" -path "$r29/.git" -prune -o -type f -print; find "$home29" -type f -print; } | sort | while IFS= read -r f; do cksum < "$f"; printf '%s\n' "$f"; done; }
out29a=$(_t29_run); rc29a=$?
warn29a=$(printf '%s\n' "$out29a" | grep -c "WARNING" || true)
case "$out29a" in *"which this plugin also runs"*|*"also runs on git commit"*) bad "T29: a fixture with no hook registrations printed a hook note: $out29a" ;; *) ok "T29: no hook note without registrations" ;; esac
printf '%s\n' '{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "bash ./hooks/check-pre-pr.sh"}]}]}}' > "$r29/.claude/settings.json"
printf '%s\n' '{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "/x/guard-commit-branch.sh"}]}]}}' > "$home29/.claude/settings.json"
git -C "$r29" config core.hooksPath .githooks
mkdir -p "$r29/.husky"
printf '%s\n' 'repos: []' > "$r29/.pre-commit-config.yaml"
before29=$(_t29_sum)
out29b=$(_t29_run); rc29b=$?
after29=$(_t29_sum)
warn29b=$(printf '%s\n' "$out29b" | grep -c "WARNING" || true)
printf '%s\n' "$out29b" | grep -q "^\[doctor\] note: .*r29-hooks/\.claude/settings\.json registers check-pre-pr\.sh, which this plugin also runs; remove one copy" && ok "T29: repo settings duplicate named" || bad "T29: no note for check-pre-pr.sh: $out29b"
printf '%s\n' "$out29b" | grep -q "^\[doctor\] note: .*home29/\.claude/settings\.json registers guard-commit-branch\.sh, which this plugin also runs" && ok "T29: HOME settings duplicate named" || bad "T29: no note for guard-commit-branch.sh: $out29b"
printf '%s\n' "$out29b" | grep -q "^\[doctor\] note: git core.hooksPath (.githooks) also runs on git commit/push" && ok "T29: core.hooksPath noted" || bad "T29: no core.hooksPath note: $out29b"
printf '%s\n' "$out29b" | grep -q "^\[doctor\] note: .husky/ also runs on git commit/push" && ok "T29: .husky noted" || bad "T29: no .husky note: $out29b"
printf '%s\n' "$out29b" | grep -q "^\[doctor\] note: .pre-commit-config.yaml also runs on git commit/push" && ok "T29: pre-commit config noted" || bad "T29: no pre-commit note: $out29b"
[ "$rc29b" -eq "$rc29a" ] && [ "$warn29b" -eq "$warn29a" ] && ok "T29: exit code and WARNING count unchanged by the notes" || bad "T29: rc $rc29a->$rc29b, warnings $warn29a->$warn29b"
[ "$before29" = "$after29" ] && ok "T29: fixture and fake HOME byte-identical after the run" || bad "T29: the doctor changed files"

# T29c: settings.local.json is scanned, and a basename outside a "command" line is not a registration
printf '%s\n' '{' '  "hooks": { "Stop": [ { "hooks": [ {' '    "type": "command",' '    "command": "bash .claude/hooks/sync-shared-memory.sh"' '  } ] } ] }' '}' > "$r29/.claude/settings.local.json"
printf '%s\n' '{' '  "permissions": { "allow": [' '    "Read(hooks/check-pre-pr.sh)"' '  ] },' '  "hooks": { "Stop": [ { "hooks": [ {' '    "type": "command",' '    "command": "echo done"' '  } ] } ] }' '}' > "$r29/.claude/settings.json"
out29c=$(_t29_run); rc29c=$?
printf '%s\n' "$out29c" | grep -q "^\[doctor\] note: .*r29-hooks/\.claude/settings\.local\.json registers sync-shared-memory\.sh, which this plugin also runs" && ok "T29c: settings.local.json duplicate named" || bad "T29c: no note for settings.local.json: $out29c"
case "$out29c" in *"registers check-pre-pr.sh"*) bad "T29c: a basename on a permissions line was reported as a registration: $out29c" ;; *) ok "T29c: a basename outside a command line is not reported" ;; esac

# T29d: a settings path that is not a regular file is skipped (a directory here; a FIFO would block a read)
rm -f "$r29/.claude/settings.local.json"
mkdir "$r29/.claude/settings.local.json"
out29d=$(_t29_run); rc29d=$?
case "$out29d" in *"settings.local.json registers"*) bad "T29d: a directory in place of settings.local.json was reported: $out29d" ;; *) ok "T29d: settings.local.json as a directory prints no note" ;; esac
[ "$rc29d" -eq "$rc29c" ] && ok "T29d: exit code unchanged with a directory in place of settings.local.json" || bad "T29d: rc $rc29c->$rc29d"
rmdir "$r29/.claude/settings.local.json"

# T29e: a hook name matches as a whole basename, not as the tail of a user's own script name
printf '%s\n' '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "bash scripts/my-context-guard.sh"}]}]}}' > "$r29/.claude/settings.json"
out29e=$(_t29_run)
case "$out29e" in *"registers context-guard.sh"*) bad "T29e: my-context-guard.sh was reported as context-guard.sh: $out29e" ;; *) ok "T29e: a longer script name ending in a hook name is not reported" ;; esac
printf '%s\n' '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "bash hooks/context-guard.sh"}]}]}}' > "$r29/.claude/settings.json"
out29f=$(_t29_run)
printf '%s\n' "$out29f" | grep -q "^\[doctor\] note: .*r29-hooks/\.claude/settings\.json registers context-guard\.sh, which this plugin also runs" && ok "T29e: hooks/context-guard.sh is reported" || bad "T29e: no note for context-guard.sh: $out29f"

# T30: leftover worktrees -- an advisory section fed by `worktree-sweep.sh status` (read-only). Staleness is made
# by backdating the tip commit and the directory mtime.
r30="$scratch/r30-worktrees"
_new_repo "$r30"
mkdir -p "$r30/.claude"
cp "$r29/.claude/maxine-agents.json" "$r30/.claude/maxine-agents.json"
GIT_COMMITTER_DATE="2000-01-01T00:00:00Z" GIT_AUTHOR_DATE="2000-01-01T00:00:00Z" git -C "$r30" commit -q --allow-empty -m old
_t30_run() { HOME="$home29" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$empty_installed" "$doctor" --repo-root "$r30" </dev/null 2>&1; }
out30a=$(_t30_run); rc30a=$?
printf '%s\n' "$out30a" | grep -q "ok: no worktree older than the stale window" && ok "T30: no leftover worktree -> one ok line" || bad "T30: expected the no-leftover ok line: $out30a"
git -C "$r30" worktree add -q -b feature-x "$scratch/feature-x" >/dev/null 2>&1
git -C "$r30" worktree add -q --detach "$scratch/review-spec-t30" >/dev/null 2>&1
: > "$(git -C "$scratch/review-spec-t30" rev-parse --absolute-git-dir)/devloop-owned"   # the loop's creation marker
git -C "$r30" worktree add -q --detach "$scratch/review-person-t30" >/dev/null 2>&1
mkdir -p "$r30/.claude/worktrees"
git -C "$r30" worktree add -q -b worktree-agent-t30 "$r30/.claude/worktrees/agent-t30" >/dev/null 2>&1
printf 'work\n' > "$r30/.claude/worktrees/agent-t30/work.txt"
git -C "$r30" worktree add -q -b worktree-agent-g30 "$r30/.claude/worktrees/agent-g30" >/dev/null 2>&1
rm -f "${r30:?}/.claude/worktrees/agent-g30/.git"
touch -t 200001010000 "$scratch/feature-x" "$scratch/review-spec-t30" "$scratch/review-person-t30" "$r30/.claude/worktrees/agent-t30" \
    "$r30/.claude/worktrees/agent-g30"
out30b=$(_t30_run); rc30b=$?
printf '%s\n' "$out30b" | grep -q "note: loop-owned agent worktree .*/agent-g30 is stale and the sweep does not remove it: not a complete worktree: copy out anything you need; the stop hook's orphan reaper deletes it once git drops its registration (with worktree.reaper=consumer, or a worktree.root outside the repository, nothing does: remove it by hand)" && ok "T30: an agent worktree whose .git is gone is listed without calling it kept" || bad "T30: agent-g30 not listed with its reason: $out30b"
printf '%s\n' "$out30b" | grep -q "note: loop-owned agent worktree .*/agent-t30 is stale and the sweep does not remove it: holds uncommitted work: commit it or remove the worktree" && ok "T30: a kept agent worktree is listed with what to do" || bad "T30: agent-t30 not listed with its reason: $out30b"
printf '%s\n' "$out30b" | grep -q "note: worktree .*/feature-x is stale and not loop-owned" && ok "T30: a stale worktree of another shape is listed" || bad "T30: feature-x not listed: $out30b"
printf '%s\n' "$out30b" | grep -q "note: loop-owned review worktree .*/review-spec-t30 is stale" && ok "T30: a stale loop-owned worktree is listed" || bad "T30: review-spec-t30 not listed: $out30b"
printf '%s\n' "$out30b" | grep -q "note: worktree .*/review-person-t30 is stale and not loop-owned" && ok "T30: an unmarked review-* worktree is listed as not loop-owned" || bad "T30: review-person-t30 not listed as other: $out30b"
[ -d "$scratch/feature-x" ] && [ -d "$scratch/review-spec-t30" ] && [ -d "$scratch/review-person-t30" ] && ok "T30: the doctor removes nothing" || bad "T30: the doctor removed a worktree"
[ "$rc30b" -eq "$rc30a" ] && ok "T30: leftover worktrees do not change the exit code" || bad "T30: exit code moved ($rc30a -> $rc30b)"

# T30c: a git that cannot list worktrees in either form is reported, never "ok".
mkdir -p "$scratch/bin-nolist30"
printf '#!/bin/sh\ncase "$*" in\n    (*"worktree list"*) echo "error: unknown switch" >&2; exit 129 ;;\nesac\nexec "%s" "$@"\n' "$(command -v git)" > "$scratch/bin-nolist30/git"
chmod +x "$scratch/bin-nolist30/git"
out30c=$(PATH="$scratch/bin-nolist30:$PATH" _t30_run)
if printf '%s\n' "$out30c" | grep -q "ok: no worktree older than the stale window"; then
    bad "T30c: a git that cannot list got the ok line: $out30c"
else
    ok "T30c: a git that cannot list worktrees is not reported ok"
fi
printf '%s\n' "$out30c" | grep -q "WARNING: .*cannot list worktrees" && ok "T30c: the failed listing is a warning" || bad "T30c: no warning for the failed listing: $out30c"
printf '%s\n' "$out30b" | grep -q "the next sweep removes it unless the log says why it was kept" && ok "T30: the loop-owned line says the next sweep removes it" || bad "T30: loop-owned wording: $out30b"

# T30d: a stale agent worktree whose .git names a copied admin directory with a newline and a forged line in its name,
# holding a lock: no text from that name reaches the doctor's output.
a30d="$r30/.claude/worktrees/agent-t30inj"
git -C "$r30" worktree add -q -b worktree-agent-t30inj "$a30d" >/dev/null 2>&1
g30d="$scratch/g
error: INJECTED BY HELPER"
cp -R "$(git -C "$a30d" rev-parse --absolute-git-dir)" "$g30d"
printf '%s\n' "$r30/.git" > "$g30d/commondir"; mkdir "$g30d/devloop-sweep.lock"
printf 'gitdir: %s\n' "$g30d" > "$a30d/.git"
touch -t 200001010000 "$a30d"
out30d=$(_t30_run)
printf '%s\n' "$out30d" | grep -q "INJECTED" && bad "T30d: a forged admin directory's name reached the output: $out30d" || ok "T30d: no forged line from a helper-named directory"


# ---------------------------------------------------------------------------
echo ""
echo "check-devloop-doctor: $total check(s), $fails failed"
[ "$fails" -eq 0 ] && exit 0
exit 1
