#!/bin/bash
# tests/check-config-resolver.sh — selftest for lib/config.sh (LOOP2):
# devloop_config's 4-source precedence, the enabled on-switch, ${PLUGIN:}
# token expansion, and worktree-correct main-checkout resolution.
#
# Every assertion runs lib/config.sh in a FRESH /bin/bash -c subprocess
# (resolver_call below). The resolver caches per-process in exported vars
# for hook speed (see lib/config.sh) — a fresh subprocess per call is what
# gives each assertion a clean cache, matching how a real hook invocation
# (always a new process) actually behaves.
#
# Fixture repos are built via tests/lib/fixture-repo.sh (LOOP3) rather than
# hand-rolled here — this is one of the lib's real consumers.
#
# LOOP18 dual-mode: the 16 assertions below (run_pass) run TWICE — once
# under the ambient PATH (jq fast path, when jq is installed) and once
# under a PATH shimmed to exclude jq (awk fallback, lib/config.sh's
# _devloop_getpath dispatch) — via _build_no_jq_shim, which symlinks every
# executable actually on PATH except `jq` into a scratch dir, so the
# second pass still has git/awk/sed/etc. and only jq is truly absent. This
# is a WRAPPER around the one assertion set (run_pass), not a duplicated
# copy — see docs/config-spec.md's Dependencies section for the contract
# this proves.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. Deliberately no `set -e` — most of this script's job is
# checking commands that are SUPPOSED to fail (rc 1); `set -u` still catches
# unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
export CONFIG_LIB="$repo_root/plugins/maxine-agents/lib/config.sh"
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
. "$script_dir/lib/no-tool-path.sh"

report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

check_case() {
    # check_case <label> <expected_rc> <expected_out> <actual_rc> <actual_out>
    if [ "$4" = "$2" ] && [ "$5" = "$3" ]; then
        report "$1" 0
    else
        report "$1 (expected rc=$2 out=[$3], got rc=$4 out=[$5])" 1
    fi
}

# Runs one devloop_config/devloop_enabled/devloop_plugin_root call in a
# brand-new bash process so no resolver cache carries over between checks.
resolver_call() {
    /bin/bash -c '. "$CONFIG_LIB" && "$@"' _ "$@"
}

# _build_no_jq_shim <target-dir> — symlink every executable found on the
# CURRENT $PATH into <target-dir>, except any literally named `jq`, first
# occurrence per PATH-search-order wins (matching normal PATH lookup). Used
# to build a PATH for the second pass that is jq-free but otherwise a
# faithful copy of the real one (git/awk/sed/coreutils/etc. all present) —
# proving the awk fallback, not just an artificially bare environment.
_build_no_jq_shim() {
    local dir="$1" d f name oldifs
    mkdir -p "$dir"
    oldifs="$IFS"
    IFS=':'
    for d in $PATH; do
        IFS="$oldifs"
        [ -n "$d" ] || continue
        [ -d "$d" ] || continue
        for f in "$d"/*; do
            [ -e "$f" ] || continue
            [ -x "$f" ] || continue
            [ -d "$f" ] && continue
            name=$(basename "$f")
            [ "$name" = "jq" ] && continue
            [ -e "$dir/$name" ] && continue
            ln -s "$f" "$dir/$name" 2>/dev/null
        done
        IFS=':'
    done
    IFS="$oldifs"
}

# run_pass <label> — the 16 assertions, written ONCE, run once per PATH
# mode. `fail` is intentionally NOT `local` to `report`/`check_case` (they
# reference it dynamically-scoped from whichever `run_pass` invocation is
# currently on the call stack), but IS `local` here so each pass starts
# from zero and the two passes can't bleed into each other's count.
run_pass() {
    local label="$1"
    local fail=0
    local tmp
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-config-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }

    # -------------------------------------------------------------------
    # Precedence: env > repo file > plugin defaults > fallback arg > rc 1
    # -------------------------------------------------------------------
    local precedence_repo="$tmp/precedence-repo"
    local precedence_json='{
  "enabled": true,
  "probe": { "a": "file-a", "falsy": false },
  "tok": { "path": "${PLUGIN:demo-plugin}/scripts/x.sh" }
}'
    make_fixture_repo "$precedence_repo" "$precedence_json"

    local defaults_root="$tmp/plugin-root"
    mkdir -p "$defaults_root"
    cat > "$defaults_root/defaults.json" <<'JSON'
{
  "probe": { "a": "default-a", "b": "default-b" }
}
JSON

    export CLAUDE_PLUGIN_ROOT="$defaults_root"

    local out rc
    out=$(cd "$precedence_repo" && resolver_call devloop_config probe.a 2>/dev/null); rc=$?
    check_case "[$label] file-beats-default (probe.a set in both file and defaults)" 0 "file-a" "$rc" "$out"

    out=$(cd "$precedence_repo" && MAXINE_AGENTS_PROBE_A=env-a resolver_call devloop_config probe.a 2>/dev/null); rc=$?
    check_case "[$label] env-beats-file (MAXINE_AGENTS_PROBE_A overrides probe.a)" 0 "env-a" "$rc" "$out"

    out=$(cd "$precedence_repo" && resolver_call devloop_config probe.b someFallback 2>/dev/null); rc=$?
    check_case "[$label] default-beats-fallback (probe.b only in defaults, fallback also given)" 0 "default-b" "$rc" "$out"

    out=$(cd "$precedence_repo" && resolver_call devloop_config probe.c 2>/dev/null); rc=$?
    check_case "[$label] missing key, no fallback -> empty + rc1" 1 "" "$rc" "$out"

    out=$(cd "$precedence_repo" && resolver_call devloop_config probe.c fallback-c 2>/dev/null); rc=$?
    check_case "[$label] missing key, with fallback -> fallback is used" 0 "fallback-c" "$rc" "$out"

    # Regression guard: jq's `//` alternative operator treats a JSON `false`
    # the same as `null` (both "falsy"), which would silently swallow a
    # false-valued knob to empty/rc1. The resolver deliberately checks `==
    # null` instead (both the jq query AND the awk parser's capture_leaf) -
    # this pins that behavior, in BOTH modes, so it can't quietly regress.
    out=$(cd "$precedence_repo" && resolver_call devloop_config probe.falsy 2>/dev/null); rc=$?
    check_case "[$label] a JSON false value prints as 'false', not swallowed to empty" 0 "false" "$rc" "$out"

    # LOOP127: devloop_config_is_null / the awk reader's isnull mode -- an explicit JSON null of
    # EXACTLY the fully-qualified key (rc 0), told apart from absent, a value, and a nested
    # "floor":null under another key (rc 1). The awk reader on both passes, jq or not.
    local null_repo="$tmp/null-repo"
    make_fixture_repo "$null_repo" '{"enabled": true, "gate": {"coverage": {"floor": null, "notes": {"floor": null}, "n": 0, "s": "null"}, "c2": {"x": {"floor": null}, "floor": 80}}}'
    rc=0; (cd "$null_repo" && resolver_call devloop_config_is_null gate.coverage.floor >/dev/null 2>&1) || rc=$?
    check_case "[$label] is_null: an explicit null leaf -> rc0" 0 "" "$rc" ""
    rc=0; (cd "$null_repo" && resolver_call devloop_config_is_null gate.c2.floor >/dev/null 2>&1) || rc=$?
    check_case "[$label] is_null: a number beside a nested \"floor\":null -> rc1" 1 "" "$rc" ""
    rc=0; (cd "$null_repo" && resolver_call devloop_config_is_null gate.coverage.absent >/dev/null 2>&1) || rc=$?
    check_case "[$label] is_null: an absent key -> rc1" 1 "" "$rc" ""
    rc=0; (cd "$null_repo" && resolver_call devloop_config_is_null gate.coverage.n >/dev/null 2>&1) || rc=$?
    check_case "[$label] is_null: 0 is not null -> rc1" 1 "" "$rc" ""
    rc=0; (cd "$null_repo" && resolver_call devloop_config_is_null gate.coverage.s >/dev/null 2>&1) || rc=$?
    check_case "[$label] is_null: the STRING \"null\" is not null -> rc1" 1 "" "$rc" ""
    out=$(printf '%s' '{"a": {"b": null}}' | LC_ALL=C awk -v key=a.b -v mode=isnull -f "$(dirname "$CONFIG_LIB")/devloop-json.awk"); rc=$?
    check_case "[$label] awk isnull mode prints the token null for a null leaf" 0 "null" "$rc" "$out"

    unset CLAUDE_PLUGIN_ROOT

    # LOOP128 (#198): with CLAUDE_PLUGIN_ROOT unset the resolver falls back
    # to the defaults.json beside the lib's own plugin (a plain-shell script
    # run sees the shipped defaults, not nothing).
    out=$(cd "$precedence_repo" && resolver_call devloop_config risk.highPaths 2>/dev/null); rc=$?
    if [ "$rc" = "0" ] && [ -n "$out" ]; then
        report "[$label] CLAUDE_PLUGIN_ROOT unset -> risk.highPaths comes from the lib's own defaults.json" 0
    else
        report "[$label] CLAUDE_PLUGIN_ROOT unset -> risk.highPaths must resolve from own defaults.json (rc=$rc out=[$out])" 1
    fi

    # -------------------------------------------------------------------
    # devloop_enabled: file presence is the on-switch
    # -------------------------------------------------------------------
    local enabled_repo="$tmp/enabled-repo"
    make_fixture_repo "$enabled_repo"

    (cd "$enabled_repo" && resolver_call devloop_enabled >/dev/null 2>&1); rc=$?
    check_case "[$label] devloop_enabled: false when maxine-agents.json absent" 1 "" "$rc" ""

    mkdir -p "$enabled_repo/.claude"
    printf '{"enabled": true}' > "$enabled_repo/.claude/maxine-agents.json"
    (cd "$enabled_repo" && resolver_call devloop_enabled >/dev/null 2>&1); rc=$?
    check_case "[$label] devloop_enabled: true when enabled:true" 0 "" "$rc" ""

    printf '{"enabled": false}' > "$enabled_repo/.claude/maxine-agents.json"
    (cd "$enabled_repo" && resolver_call devloop_enabled >/dev/null 2>&1); rc=$?
    check_case "[$label] devloop_enabled: false when enabled:false" 1 "" "$rc" ""

    printf '{"cardPrefixes": ["FIX"]}' > "$enabled_repo/.claude/maxine-agents.json"
    (cd "$enabled_repo" && resolver_call devloop_enabled >/dev/null 2>&1); rc=$?
    check_case "[$label] devloop_enabled: true when file present, 'enabled' key absent" 0 "" "$rc" ""

    # -------------------------------------------------------------------
    # ${PLUGIN:name} token expansion, via a fixture installed_plugins.json
    # -------------------------------------------------------------------
    local installed_dir="$tmp/installed"
    local installed_file
    installed_file=$(make_fixture_installed_plugins "$installed_dir" demo-plugin 9.9.9 /fixture/plugins/demo-plugin/9.9.9)
    export MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$installed_file"

    out=$(resolver_call devloop_plugin_root demo-plugin 2>/dev/null); rc=$?
    check_case "[$label] devloop_plugin_root resolves the fixture installed_plugins.json" 0 "/fixture/plugins/demo-plugin/9.9.9" "$rc" "$out"

    out=$(cd "$precedence_repo" && resolver_call devloop_config tok.path 2>/dev/null); rc=$?
    check_case "[$label] \${PLUGIN:demo-plugin} token expanded inside a resolved config value" 0 "/fixture/plugins/demo-plugin/9.9.9/scripts/x.sh" "$rc" "$out"

    out=$(resolver_call devloop_plugin_root no-such-plugin 2>/dev/null); rc=$?
    check_case "[$label] devloop_plugin_root: rc1 + empty for an uninstalled plugin" 1 "" "$rc" "$out"

    unset MAXINE_AGENTS_INSTALLED_PLUGINS_FILE

    # -------------------------------------------------------------------
    # Worktree-correct main-checkout resolution (git-common-dir anchor)
    # -------------------------------------------------------------------
    local wt_main="$tmp/wt-main"
    local wt_linked="$tmp/wt-linked"
    make_fixture_repo "$wt_main" '{"enabled": true, "marker": "from-main-checkout"}'
    make_fixture_worktree "$wt_main" "$wt_linked" devloop-test-wt

    out=$(cd "$wt_linked" && resolver_call devloop_config marker 2>/dev/null); rc=$?
    check_case "[$label] worktree: devloop_config resolves the MAIN checkout's maxine-agents.json" 0 "from-main-checkout" "$rc" "$out"

    ## macOS's /tmp (and $TMPDIR) are themselves symlinks. `git worktree add`
    ## canonicalizes the main repo's path into the linked worktree's gitdir
    ## pointer at creation time, so the resolver's output is physically
    ## resolved; `pwd -P` (not plain `pwd`, which is logical/unresolved) gives
    ## the matching physical form to compare against.
    local wt_main_physical
    wt_main_physical=$(cd "${wt_main:?}" && pwd -P)
    out=$(cd "$wt_linked" && resolver_call _devloop_repo_root 2>/dev/null); rc=$?
    check_case "[$label] worktree: _devloop_repo_root points at the main checkout, not the worktree" 0 "$wt_main_physical" "$rc" "$out"

    rm -rf "${tmp:?}"

    if [ "$fail" -eq 0 ]; then
        echo "check-config-resolver[$label]: ok (all checks passed)"
    else
        echo "check-config-resolver[$label]: $fail check(s) failed" >&2
    fi
    return "$fail"
}

# ---------------------------------------------------------------------------
# Pass 1: ambient PATH (jq fast path when jq is installed — macOS 15+ ships
# it, so this is the common case).
# ---------------------------------------------------------------------------
run_pass "jq"
jq_pass_fail=$?

# ---------------------------------------------------------------------------
# Pass 2: PATH shimmed to exclude jq — proves the awk fallback (LOOP18)
# reaches the exact same 16 outcomes with jq genuinely absent from PATH,
# not just unused.
# ---------------------------------------------------------------------------
shim_root=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-jq-shim.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
_build_no_jq_shim "$shim_root"
if devloop_path_has_tool "$shim_root" jq; then
    echo "check-config-resolver: FAIL — could not build a jq-free PATH shim (jq still resolves)" >&2
    rm -rf "${shim_root:?}"
    exit 1
fi

PATH="$shim_root" run_pass "no-jq"
no_jq_pass_fail=$?
rm -rf "${shim_root:?}"

# A reader that exits before it has read its input must not make the lookup
# print a write error (SIGPIPE ignored, as in a hook's parent): a fake jq that quits at once, fed input larger than a pipe buffer.
pipe_dir=$(mktemp -d "${TMPDIR:-/tmp}/devloop-config-pipe.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
printf '#!/bin/bash\nexit 0\n' > "${pipe_dir:?}/jq"
chmod +x "${pipe_dir:?}/jq"
pipe_err=$(PATH="${pipe_dir:?}:$PATH" /bin/bash -c '
    trap "" PIPE
    . "$CONFIG_LIB"
    big=$(head -c 300000 /dev/zero | tr "\0" x)
    for _i in 1 2 3 4 5 6 7 8; do _devloop_jq_getpath "$big" a.b; done' 2>&1 >/dev/null)
rm -rf "${pipe_dir:?}"
pipe_fail=0
if [ -z "$pipe_err" ]; then
    echo "ok - jq getpath: a reader that exits early prints no write error"
else
    echo "FAIL - jq getpath: a reader that exits early prints no write error (stderr: $pipe_err)" >&2
    pipe_fail=1
fi

# ---------------------------------------------------------------------------
total_fail=$((jq_pass_fail + no_jq_pass_fail + pipe_fail))
if [ "$total_fail" -eq 0 ]; then
    echo "check-config-resolver: ok (both passes, 22 assertions each, all passed)"
    exit 0
fi
echo "check-config-resolver: FAILED — jq-pass=$jq_pass_fail no-jq-pass=$no_jq_pass_fail pipe=$pipe_fail" >&2
exit 1
