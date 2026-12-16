#!/bin/bash
# scripts/adopt-apply.sh -- stage 3+4 of `/maxine-agents:adopt`: flip an existing repo onto the loop at an explicit
# INTENSITY and give it a CLAUDE.md. Every preset value is an existing documented knob (docs/config-spec.md).
# Usage: adopt-apply.sh --intensity observe|advisory|gate [--repo-root PATH] [--dry-run] [--no-claude-md] [--claude-md-only]
# observe: docs.lint off, contextGuard.mode off, probes.apiThrottle false, probes.stillActionable [],
#   gate.prRequires [], vsm.enabled true, vsm.durable false (nothing user-visible but telemetry).
# advisory: docs.lint advisory, probes.apiThrottle true, gate.prRequires [], vsm.enabled and vsm.durable true.
# gate: docs.lint gate, probes.apiThrottle true, gate.prRequires ["tests-green"], gate.stampCommands [<gate.test>]
#   (only at gate, only when gate.test is set), vsm.enabled and vsm.durable true.
# Every intensity records `adopt.intensity` and ensures the tier-c .gitignore patterns (the list init-generate.sh
# ensures), so observe writes nothing user-visible.
# Selftest: tests/check-adopt-apply.sh
set -uo pipefail

_aa_dir=$(cd "$(dirname "$0")" && pwd)
_aa_lib_dir=$(cd "$_aa_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_aa_lib_dir/config.sh"
# shellcheck source=../lib/gitignore-ensure.sh
. "$_aa_lib_dir/gitignore-ensure.sh"
# shellcheck source=../lib/json-merge.sh
. "$_aa_lib_dir/json-merge.sh"
# shellcheck source=../lib/resolve-link.sh
. "$_aa_lib_dir/resolve-link.sh"

_AA_JSON_AWK="$_aa_lib_dir/adopt-json.awk"

die()  { echo "adopt-apply: ERROR — $*" >&2; exit 1; }
note() { echo "adopt-apply: NOTE — $*" >&2; }
info() { echo "adopt-apply: $*"; }

usage() {
    cat >&2 <<'USAGE'
Usage:
  adopt-apply.sh --intensity observe|advisory|gate [--repo-root PATH]
                 [--dry-run] [--no-claude-md] [--claude-md-only]

  --intensity LEVEL   observe  = telemetry only; every hook that would write
                                 something a human sees is off.
                      advisory = doc hooks + ambient probes WARN; nothing blocks.
                      gate     = docs.lint gates, and the pre-PR tests-green
                                 ritual is armed (and made satisfiable).
  --repo-root PATH    repo to adopt (default: the current repo).
  --dry-run           print the plan + the config diff; write NOTHING.
  --no-claude-md      skip the CLAUDE.md stage entirely.
  --claude-md-only    do ONLY the CLAUDE.md stage (no config, no .gitignore).

Re-runnable: applying another intensity walks the same knobs to that level.
USAGE
    exit 2
}

intensity=""
repo_root=""
dry_run=false
do_claude_md=true
claude_md_only=false

while [ $# -gt 0 ]; do
    case "$1" in
        --intensity) [ -n "${2:-}" ] || usage; intensity="$2"; shift 2 ;;
        --intensity=*) intensity="${1#--intensity=}"; shift ;;
        --repo-root) [ -n "${2:-}" ] || usage; repo_root="$2"; shift 2 ;;
        --dry-run) dry_run=true; shift ;;
        --no-claude-md) do_claude_md=false; shift ;;
        --claude-md-only) claude_md_only=true; shift ;;
        -h|--help) usage ;;
        *) echo "adopt-apply: unknown argument: $1" >&2; usage ;;
    esac
done

[ "$claude_md_only" = "true" ] || [ -n "$intensity" ] || { echo "adopt-apply: --intensity is required (observe|advisory|gate)" >&2; usage; }
if [ -n "$intensity" ]; then
    case "$intensity" in
        observe|advisory|gate) : ;;
        *) die "unknown intensity '$intensity' (want: observe|advisory|gate)" ;;
    esac
fi

[ -n "$repo_root" ] || repo_root=$(_devloop_repo_root 2>/dev/null || pwd)
[ -d "$repo_root" ] || die "repo root does not exist: $repo_root"
repo_root=$(cd "$repo_root" && pwd -P)

# Self-anchor before anything reads config: devloop_config resolves the repo
# root itself, from the CURRENT PROCESS cwd (lib/config.sh) -- it has no
# notion of --repo-root. Same fix devloop-doctor.sh / init-generate.sh carry
# for the same root cause.
cd "$repo_root" || die "cannot cd into $repo_root"

config_path="$repo_root/.claude/maxine-agents.json"

echo "== adopt-apply: $repo_root =="
[ -n "$intensity" ] && info "intensity=$intensity dry_run=$dry_run"

# =============================================================================
# JSON assembly helpers -- the same subset-compliant idiom init-generate.sh
# uses (flat string arrays, object nesting, no multi-line strings). Kept
# local rather than shared: init-generate.sh BUILDS a config from answers,
# this script MERGES into one, and the two have no call-compatible seam
# worth inventing for four one-line functions.
# =============================================================================
_json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

_json_arr() {
    # comma-joined flat string list -> ["a", "b"]; empty -> []
    local raw="$1" out="" first=1 item noglob=0
    local IFS=','
    # globbing off for the unquoted split below: a value such as `*` is data,
    # not a pattern to expand against the cwd
    case "$-" in *f*) noglob=1 ;; esac
    set -f
    for item in $raw; do
        [ -z "$item" ] && continue
        if [ "$first" = 1 ]; then out="\"$(_json_str "$item")\""; first=0
        else out="$out, \"$(_json_str "$item")\""
        fi
    done
    [ "$noglob" = 1 ] || set +f
    printf '[%s]' "$out"
}

_aa_tmp=$(mktemp -d -t adopt-apply-XXXXXX) || die "cannot create a scratch dir"
trap 'rm -rf "$_aa_tmp"' EXIT

# The merge itself lives in lib/json-merge.sh (shared so
# readiness-apply.sh merges the same way). _aa_set keeps this script's
# wording for the two refusals; the document travels in MAXINE_AGENTS_JSON.
# shellcheck disable=SC2034 # read by lib/json-merge.sh (_djm_tmp)
MAXINE_AGENTS_JSON_TMP="$_aa_tmp"
# _aa_obj_keys <file-with-one-json-object>
_aa_obj_keys() { _djm_obj_keys "$1"; }
# _aa_obj_get <file-with-one-json-object> <key>  (prints nothing when absent)
_aa_obj_get()  { _djm_obj_get "$1" "$2"; }

# _aa_set <dotted-key> <raw-json-value>
#
# Merges one `<object>.<leaf>` (or bare top-level) key into $AA_CONFIG,
# preserving every other key. Depth 2 is the whole contract -- every preset
# key is <object>.<leaf>; a bare key (no dot) is also accepted.
_aa_set() {
    local key="$1" val="$2" rc
    MAXINE_AGENTS_JSON="$AA_CONFIG"
    devloop_json_set "$key" "$val"; rc=$?
    case "$rc" in
        (0) AA_CONFIG="$MAXINE_AGENTS_JSON" ;;
        (2) die "adopt-apply merges <object>.<leaf> keys only; '$key' is deeper than two segments" ;;
        (4) die "cannot merge '$key': existing '${key%%.*}' is not an object ($(devloop_json_get "${key%%.*}" 2>/dev/null))" ;;
        (*) die "cannot merge '$key' into $config_path (json-merge rc $rc)" ;;
    esac
}

# =============================================================================
# Stage A — config merge.
# =============================================================================
_aa_config_stage() {
    local existing="" gate_test pr_requires stamp_cmds
    local docs_lint api_throttle vsm_enabled vsm_durable still_actionable

    _aa_src="$config_path"
    [ -f "$config_path" ] || { [ -f "$repo_root/.claude/dev-loop.json" ] && _aa_src="$repo_root/.claude/dev-loop.json"; }
    if [ -f "$_aa_src" ]; then
        existing=$(cat "$_aa_src" 2>/dev/null)
        printf '%s\n' "$existing" > "$_aa_tmp/probe.json"
        if ! awk -v mode=keys -f "$_AA_JSON_AWK" "$_aa_tmp/probe.json" >/dev/null 2>"$_aa_tmp/parse.err"; then
            die "$_aa_src exists but does not parse as a maxine-agents JSON object ($(cat "$_aa_tmp/parse.err" 2>/dev/null)) -- fix it (or run /maxine-agents:doctor) before adopting"
        fi
        AA_CONFIG="$existing"
        info "merging into the existing $_aa_src"
        [ "$_aa_src" = "$config_path" ] || info "the settings came from the old .claude/dev-loop.json and go to $config_path; delete the old file once you have checked the new one"
    else
        AA_CONFIG='{
  "_comment": "Adopted onto the maxine-agents plugin family by /maxine-agents:adopt -- see docs/config-spec.md for the full key contract.",
  "enabled": true
}'
        info "no $config_path yet -- seeding a minimal one"
    fi

    case "$intensity" in
        (observe)
            ctx_guard='"off"'; docs_lint='"off"'; api_throttle='false'; vsm_enabled='true'; vsm_durable='false'
            pr_requires='[]'; still_actionable='[]'; stamp_cmds=""
            ;;
        (advisory)
            ctx_guard='"advisory"'; docs_lint='"advisory"'; api_throttle='true'; vsm_enabled='true'; vsm_durable='true'
            pr_requires='[]'; still_actionable=""; stamp_cmds=""
            ;;
        (gate)
            ctx_guard='"enforce"'; docs_lint='"gate"'; api_throttle='true'; vsm_enabled='true'; vsm_durable='true'
            pr_requires='["tests-green"]'; still_actionable=""
            gate_test=$(devloop_config gate.test 2>/dev/null || true)
            if [ -n "$gate_test" ]; then
                stamp_cmds=$(_json_arr "$gate_test")
            else
                stamp_cmds=""
                note "gate intensity armed gate.prRequires but gate.test is unresolved -- gate.stampCommands is LEFT ALONE (a stamp command pointing at nothing is worse than none). Set gate.test (run /maxine-agents:init --adopt), then re-run --intensity gate."
            fi
            ;;
    esac

    _aa_set docs.lint "$docs_lint"
    _aa_set probes.apiThrottle "$api_throttle"
    _aa_set contextGuard.mode "$ctx_guard"
    [ -n "$still_actionable" ] && _aa_set probes.stillActionable "$still_actionable"
    _aa_set gate.prRequires "$pr_requires"
    [ -n "$stamp_cmds" ] && _aa_set gate.stampCommands "$stamp_cmds"
    _aa_set vsm.enabled "$vsm_enabled"
    _aa_set vsm.durable "$vsm_durable"
    _aa_set adopt.intensity "\"$(_json_str "$intensity")\""

    printf '%s\n' "$AA_CONFIG" > "$_aa_tmp/new-config.json"

    if [ -f "$config_path" ] && [ "$existing" = "$AA_CONFIG" ]; then
        info "$config_path already at intensity '$intensity' -- byte-identical, not rewritten"
        return 0
    fi

    echo "-- config changes --"
    if [ -f "$config_path" ]; then
        diff -u "$config_path" "$_aa_tmp/new-config.json" || true
    else
        sed 's/^/+ /' "$_aa_tmp/new-config.json"
    fi

    if [ "$dry_run" = "true" ]; then
        note "--dry-run: $config_path was NOT written"
        return 0
    fi
    mkdir -p "$(dirname "$config_path")"
    cp "$_aa_tmp/new-config.json" "$config_path"
    info "wrote $config_path (intensity=$intensity)"
}

# =============================================================================
# Stage B — .gitignore patterns for tier-c machine state.
#
# The SAME pattern list init-generate.sh ensures -- through the same
# lib/gitignore-ensure.sh function, so the two can never drift (a verbatim
# copy here went stale once init-generate's list changed). Ensuring them
# is what makes "observe writes nothing user-visible" true, so it runs at
# every intensity -- including observe, and including the case where this
# repo never ran /maxine-agents:init at all. Grep-idempotent: a second run adds
# nothing.
# =============================================================================
_aa_gitignore_stage() {
    local out added
    if [ "$dry_run" = "true" ]; then
        out=$(devloop_ensure_gitignore "$repo_root" dry-run)
        added=$(printf '%s\n' "$out" | tail -1)
        printf '%s\n' "$out" | sed '$d' | sed 's/^/adopt-apply: /'
        [ "$added" -eq 0 ] && info ".gitignore already covers every tier-c pattern"
        return 0
    fi
    added=$(devloop_ensure_gitignore "$repo_root")
    if [ "$added" -gt 0 ]; then
        info ".gitignore: added $added tier-c pattern(s)"
    else
        info ".gitignore already covers every tier-c pattern -- unchanged"
    fi
}

# =============================================================================
# Stage C — CLAUDE.md.
#
# Toolchain facts come from scripts/init-detect.sh's report (the single
# source of repo-shape truth this plugin already ships) PLUS a small
# language-marker probe for the ecosystems init-detect does not model
# (it is deliberately Swift-centric: SPM/Xcode/swiftlint). Adoption targets
# ARBITRARY repos, so the marker probe is the honest minimum.
# =============================================================================
AA_DETECT_FILE=""
_aa_detect() {
    [ -n "$AA_DETECT_FILE" ] && return 0
    AA_DETECT_FILE="$_aa_tmp/detect.txt"
    : > "$AA_DETECT_FILE"
    if [ -x "$_aa_dir/init-detect.sh" ]; then
        "$_aa_dir/init-detect.sh" --repo-root "$repo_root" > "$AA_DETECT_FILE" 2>/dev/null || true
    else
        note "init-detect.sh not found next to adopt-apply.sh -- toolchain facts will be marker-probe only"
    fi
}

# _aa_fact <KEY> -- one FACT line's value from the detect report.
_aa_fact() {
    [ -n "$AA_DETECT_FILE" ] || return 1
    sed -n "s/^$1=//p" "$AA_DETECT_FILE" 2>/dev/null | head -1
}

# _aa_toolchains -- comma list of detected ecosystems, from the detect
# report's Swift facts plus the generic language-marker probe.
_aa_toolchains() {
    local out=""
    [ "$(_aa_fact SWIFT_DETECTED)" = "true" ] && out="${out}Swift,"
    [ -f "$repo_root/package.json" ] && out="${out}Node,"
    { [ -f "$repo_root/pyproject.toml" ] || [ -f "$repo_root/setup.py" ] || [ -f "$repo_root/requirements.txt" ]; } && out="${out}Python,"
    [ -f "$repo_root/go.mod" ] && out="${out}Go,"
    [ -f "$repo_root/Cargo.toml" ] && out="${out}Rust,"
    [ -f "$repo_root/pom.xml" ] && out="${out}Java-Maven,"
    [ -f "$repo_root/build.gradle" ] && out="${out}Java-Gradle,"
    [ -f "$repo_root/Gemfile" ] && out="${out}Ruby,"
    printf '%s' "${out%,}"
}

# _aa_gate_command -- the single command this repo's gate runs: the
# configured gate.test if there is one, else init-detect's FIRST detected
# test entry point, else empty (named as a gap, never invented).
_aa_gate_command() {
    local g
    g=$(devloop_config gate.test 2>/dev/null || true)
    if [ -z "$g" ]; then
        g=$(_aa_fact TEST_ENTRY_POINTS)
        g="${g%%,*}"
    fi
    printf '%s' "$g"
}

# _aa_shown <name> -- a detected name made fit for a NOTE: control characters
# become '?', cut to 48 characters ('...' when cut).
_aa_shown() {
    local out
    out=$(printf '%s' "$1" | LC_ALL=C tr -c '[:print:]' '?' | cut -c1-48)
    [ "${#1}" -le 48 ] || out="$out..."
    printf '%s' "$out"
}

# _aa_landmark_bullet <path-relative-to-repo> <description> -- one Repo-landmarks
# bullet, or a NOTE saying why not. The path is a NAME read off the disk by
# init-detect.sh (its find reaches vendored checkouts), so it is data, never
# Markdown: it is printed only if (a) it exists under the repo root, which
# also drops the fragments a comma or a newline in a name splits into (detect
# joins its lists with commas), and (b) it holds no character that could close
# the code span or smuggle prose/markup into the instruction file (backtick,
# angle brackets, $, backslash, a newline). The NOTE shows the name cleaned of
# control characters and cut short -- it is relayed to the user and the model.
_aa_landmark_bullet() {
    local path="$1" desc="$2" shown nl='
'
    shown=$(_aa_shown "$path")
    case "$path" in
        *'`'*|*'<'*|*'>'*|*'$'*|*'\'*|*"$nl"*)
            note "skipping detected path '$shown' in the CLAUDE.md landmarks -- it contains a character that cannot sit safely in a Markdown code span"
            return 0 ;;
    esac
    if [ ! -e "$repo_root/$path" ]; then
        note "skipping detected path '$shown' in the CLAUDE.md landmarks -- no such path under the repo root (a comma or newline in a directory name splits the detected list)"
        return 0
    fi
    printf -- '- `%s` — %s\n' "$path" "$desc"
}

# _aa_landmark_facts -- the repo-shape facts init-detect.sh found that
# the one-line toolchain list does not say, as Repo-landmarks bullets: each
# SPM package, the Xcode project(s), the lint config. Every bullet names a path
# that exists (see _aa_landmark_bullet), so A10 (instruction liveness) finds
# each one. Prints nothing for a repo with none. Globbing is off around the
# comma split: a directory literally named `*` is one item, not the repo root.
_aa_landmark_facts() {
    local item spm projects lint noglob=0
    spm=$(_aa_fact SPM_PACKAGES); projects=$(_aa_fact XCODE_PROJECTS); lint=$(_aa_fact LINT_CONFIG)
    local IFS=','
    case "$-" in *f*) noglob=1 ;; esac
    set -f
    for item in $spm; do
        [ -n "$item" ] || continue
        if [ "$item" = "." ]; then
            _aa_landmark_bullet "Package.swift" "the Swift package (SPM)."
        else
            _aa_landmark_bullet "$item/Package.swift" "a Swift package (SPM)."
        fi
    done
    for item in $projects; do
        [ -n "$item" ] || continue
        case "$item" in
            *.xcodeproj) _aa_landmark_bullet "$item" "Xcode project." ;;
            *) note "skipping detected path '$(_aa_shown "$item")' in the CLAUDE.md landmarks -- not an .xcodeproj (a comma or newline in a directory name splits the detected list)" ;;
        esac
    done
    [ "$noglob" = 1 ] || set +f
    [ -n "$lint" ] && _aa_landmark_bullet "$lint" "SwiftLint config (style only)."
    return 0
}

# _aa_loop_pointers -- the skeleton's pointers into the INSTALLED
# plugin's docs, so the loop documents itself in the plugin and this file
# shrinks to project-specific content plus pointers (doctrine P2). Lives
# outside the marker-fenced adopt section: the section is the rule text a
# doctrine check pins byte-for-byte, this is ordinary repo-owned prose. The
# ${CLAUDE_PLUGIN_ROOT}/... tokens are literal (a model reading this file
# cannot expand them; the sentence says where the plugin lives) and A10 skips
# any token with a `$` in it, so they are never judged against the repo tree.
# Every target ships in the plugin (tests/check-init-generate.sh T24 pins that).
_aa_loop_pointers() {
    echo "## Working with the loop"
    echo "The maxine-agents plugin documents the loop itself; this file keeps only what is"
    echo "specific to this repo. The plugin is installed outside the tree"
    echo "(\`\${CLAUDE_PLUGIN_ROOT}\` below is its directory — the \`installPath\` entry in"
    echo "\`~/.claude/plugins/installed_plugins.json\`):"
    echo "- \`\${CLAUDE_PLUGIN_ROOT}/README.md\` — what the plugin ships, and the command list."
    echo "- \`\${CLAUDE_PLUGIN_ROOT}/docs/kanban-schema.md\` — the card schema, states and labels."
    echo "- \`\${CLAUDE_PLUGIN_ROOT}/docs/review-contract.md\` — what a review pass must prove."
    echo "- Everyday commands: \`/maxine-agents:orchestrate\` (pull a ready card and ship it),"
    echo "  \`/maxine-agents:file-card\` (file one), \`/maxine-agents:pre-pr\` (the pre-PR gate),"
    echo "  \`/maxine-agents:friction\` (report loop friction), \`/maxine-agents:doctor\` (check this setup)."
}

_aa_claude_md_body() {
    # The house skeleton: project summary, non-negotiables (gate command
    # first), repo landmarks. Placeholders are marked so doc-lint.sh's
    # stale-markers rule can see them -- an unfilled summary should read as
    # debt, not as finished prose.
    local gate_cmd="$1" tools="$2" name="$3" origin="$4"
    echo "# $name"
    echo ""
    echo "## Project summary"
    echo "(TBD — one paragraph: what this repo is, who uses it, what it is NOT.)"
    # plain text, not a code span: A10 (instruction liveness) reads every
    # backticked slash-token as a path, and a GitHub slug is not one
    [ -n "$origin" ] && echo "Origin: GitHub repository $origin."
    [ -n "$tools" ] && echo "Detected toolchain(s): $tools."
    echo ""
    echo "## Non-negotiables"
    if [ -n "$gate_cmd" ]; then
        echo "- **The gate is \`$gate_cmd\`.** It must be green before a PR is opened;"
        echo "  a red gate is fixed, never worked around or skipped."
    else
        echo "- **The gate is (TBD).** This repo has no one-command test entry point yet —"
        echo "  create one, then set \`gate.test\` in \`.claude/maxine-agents.json\`. Until then"
        echo "  nothing can enforce green-before-PR."
    fi
    echo "- Every change is a backlog card first: claim it, work it, ship it. Ad-hoc"
    echo "  work that skips the board is invisible to the loop."
    echo "- Machine state stays out of the tree — \`.claude/.*\` telemetry, logs and"
    echo "  ledgers are gitignored (see \`.gitignore\`); config is not."
    echo "- (TBD — add this repo's own house rules here: style, portability floors,"
    echo "  forbidden constructs, review requirements.)"
    echo ""
    echo "## Repo landmarks"
    echo "- \`.claude/maxine-agents.json\` — this repo's maxine-agents config (intensity,"
    echo "  gate, kanban backend). Edit knobs here, never in the plugin."
    [ -n "$gate_cmd" ] && echo "- \`$gate_cmd\` — the one-command gate entry point."
    [ -d "$repo_root/.github/workflows" ] && echo "- \`.github/workflows/\` — CI."
    _aa_landmark_facts
    echo "- (TBD — add the directories a newcomer should read first.)"
    echo ""
    _aa_loop_pointers
    echo ""
    # The generated skeleton ends with the SAME marker-fenced section the
    # append path writes. Without it, a second run would not recognize its
    # OWN output as already-adopted and would append a duplicate section --
    # the two paths have to converge on one marker for idempotence to hold.
    _aa_adopt_section "$gate_cmd" "$tools"
}

_aa_adopt_section() {
    local gate_cmd="$1" tools="$2"
    echo "<!-- maxine-agents:adopt -->"
    echo "## maxine-agents adoption"
    echo ""
    echo "This repo runs the maxine-agents plugin family. Written by \`/maxine-agents:init\` or \`/maxine-agents:adopt\`;"
    echo "safe to edit — the marker comments around it are what keep a re-run from"
    echo "appending a second copy."
    echo ""
    if [ -n "$gate_cmd" ]; then
        echo "- **Gate:** \`$gate_cmd\` (\`gate.test\` in \`.claude/maxine-agents.json\`) — green before every PR."
    else
        echo "- **Gate:** not configured yet — set \`gate.test\` in \`.claude/maxine-agents.json\`."
    fi
    [ -n "$tools" ] && echo "- **Toolchain(s) detected:** $tools."
    # The stop/keep-going rule, verbatim, on one line (the doctrine
    # check and pull.md point at it by its bold label). The label keeps
    # the file's own stops and approval rules in force: the rule adds to
    # them, it does not replace them.
    echo "- **Keep going** (in addition to any stop or approval this file requires elsewhere): When a step doesn't need my input, keep going; put status notes in the same message as your next action; stop and ask only when you can't continue without me, or before anything destructive or a one-way door you have low confidence in."
    if [ "$aa_names_intensity" = "true" ]; then
        echo "- **Adoption intensity:** see \`adopt.intensity\` in \`.claude/maxine-agents.json\`;"
        echo "  re-run \`/maxine-agents:adopt\` to change it."
    fi
    echo "- **Main session delegates** (the main session only; subagents do the work themselves): the main session plans, briefs, reviews, accepts and merges; every authored code, test or doc change, survey and log read goes to a subagent at the routed tier. It does itself only conversational and planning turns, a single known-target lookup, kanban/git/merge mechanics, the acceptance gate, ranged diff reads, privileged-tool steps, and work in a session with no Agent tool."
    echo "- **Machine state** (\`.claude/.*\` logs/telemetry/ledgers) is gitignored."
    echo "<!-- /maxine-agents:adopt -->"
}

_aa_claude_md_stage() {
    local target="$repo_root/CLAUDE.md" gate_cmd tools name origin tmp real
    # A CLAUDE.md that is a symlink is written through only when it ends
    # inside this repo (CLAUDE.md -> AGENTS.md). One that leads out of the
    # tree (a dotfiles or team-shared instruction file) is left alone: an
    # append there would reach every repo that reads that file.
    if [ -L "$target" ]; then
        real=$(devloop_resolve_link "$target") || { note "$target is a symlink that does not resolve -- left untouched"; return 0; }
        [ ! -L "$real" ] || { note "$target resolves to another symlink ($real) -- left untouched"; return 0; }
        case "$real" in
            "$repo_root"/*) target="$real" ;;
            *) note "$target links outside this repo ($real) -- left untouched; add the maxine-agents section there by hand if that file is meant to carry it"; return 0 ;;
        esac
    fi
    _aa_detect
    # The sentence points at a key; name it only when this run writes it or the config already holds it.
    aa_names_intensity=false
    if [ -n "$intensity" ]; then
        aa_names_intensity=true
    elif [ -f "$config_path" ] && [ -n "$(_devloop_getpath "$(cat "$config_path" 2>/dev/null)" adopt.intensity 2>/dev/null)" ]; then
        aa_names_intensity=true
    fi
    gate_cmd=$(_aa_gate_command)
    tools=$(_aa_toolchains)
    name=$(basename "$repo_root")
    origin=$(_aa_fact GIT_ORIGIN_SLUG)
    tmp="$_aa_tmp/claude-md.txt"

    if [ ! -e "$target" ]; then
        _aa_claude_md_body "$gate_cmd" "$tools" "$name" "$origin" > "$tmp"
        if [ "$dry_run" = "true" ]; then
            echo "-- CLAUDE.md (would create) --"
            sed 's/^/+ /' "$tmp"
            return 0
        fi
        cp "$tmp" "$target" || die "cannot write $target"
        info "wrote $target (house skeleton; TBD placeholders are deliberate)"
        return 0
    fi

    if grep -qF '<!-- maxine-agents:adopt -->' "$target" 2>/dev/null; then
        info "$target already carries the <!-- maxine-agents:adopt --> section -- left untouched"
        return 0
    fi

    _aa_adopt_section "$gate_cmd" "$tools" > "$tmp"
    if [ "$dry_run" = "true" ]; then
        echo "-- CLAUDE.md (would append) --"
        sed 's/^/+ /' "$tmp"
        return 0
    fi
    # Exactly one blank line between whatever was there and the new section,
    # regardless of whether the file ended with a newline.
    {
        if [ -s "$target" ] && [ -n "$(tail -c 1 "$target" 2>/dev/null)" ]; then
            printf '\n'
        fi
        printf '\n'
        cat "$tmp"
    } >> "$target" || die "cannot append to $target"
    info "appended the <!-- maxine-agents:adopt --> section to $target (existing content untouched)"
}

# =============================================================================
if [ "$claude_md_only" = "true" ]; then
    _aa_claude_md_stage
    echo "== adopt-apply: done (CLAUDE.md only) =="
    exit 0
fi

_aa_config_stage
_aa_gitignore_stage
[ "$do_claude_md" = "true" ] && _aa_claude_md_stage

echo ""
info "next: scripts/adopt-scan.sh (seed the backlog from TODO/FIXME markers) then scripts/devloop-doctor.sh --readiness (re-score)"
echo "== adopt-apply: done (intensity=$intensity) =="
exit 0
