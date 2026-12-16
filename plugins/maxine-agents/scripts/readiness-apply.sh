#!/bin/bash
# scripts/readiness-apply.sh -- close the file-shaped agentic-readiness findings mechanically: one deterministic artifact per criterion, a dry run by
# default, idempotent on re-run, never clobbering a file that already exists. The plugin should raise the floor, not just describe it.
# It reads the findings agentic-readiness.sh --tsv reports (scored as if this plugin were pinned, so a dry run sees exactly the gaps the pin will leave) and
# writes, per criterion it knows how to close, the artifact the catalogue names: AGENTS.md as a symlink to CLAUDE.md (A5), a fenced readiness section in
# CLAUDE.md (A6 B2 B3 D4 and the six A3 areas), a lint config for the stack (B4), tests/check-shellcheck.sh (B6, shell), a readiness-invariants check (with B7,
# which stays manual: the scanner never credits a generated check), .github/workflows/agentic-guards.yml (B5 B8 C8 H2), .claude/settings.json permissions
# and the plugin pin (C4 C7), .devcontainer/devcontainer.json (C5 D3), scripts/setup.sh and scripts/readiness.sh (D3), a Makefile (D5),
# docs/plans/agentic-readiness.md (E1), the kanban keys (E2), an ADR (E3), a memory index (E4), a docs map (E5), the worktree gitignore lines and
# .worktreeinclude (F1 F2), a PR template (G2), .githooks/pre-commit (G3), CODEOWNERS (G4), a CHANGELOG (G5) and docs/lessons.md (H1, only when no plugin is
# pinned). Criteria the pinned plugin already satisfies (A4 A8 C1 C2 C3 C6 D2 H1 H2) are reported as `pin`, nothing written. Anything else (A1 when no
# CLAUDE.md can be grown, A7, A9, A10, B1, D1, D6, D7, G1, B6 on stacks without a shell/rust gate) prints the exact snippet as a `manual` item.
# The pin is written only when this repo is private or the marketplace public (lib/redact.sh devloop_redact_pin_verdict; unknown writes none); a waived pin
# is still scored, and nothing written names the marketplace or its repository. Run from a worktree, it works on the worktree.
# The stack is what the repo is (a manifest, else tracked source by extension, vendored and generated files left out) with secondaries; every per-stack
# choice reads one profile table (lib/stack-profile.sh). A C/C++ repo's artifacts come from its build file and tree, read and never run: a real target as
# the single check, its -Werror / sanitizer switches, its house formatter through scripts/format-check.sh (changed lines only in legacy-code mode,
# readiness.legacyFormat). Path-scoped .claude/rules/ stubs come from the repo's shape (A4); only verbs that will exist are named, and a missing tool is a
# `manual TOOL-<tool>` item with its install line. Every artifact is deterministic text derived from the repo (name, origin, detected stack, gate
# command); a placeholder that must stay is backticked so doc-lint's stale-marker rule never fires on generated files.
#
# Usage: readiness-apply.sh [--repo-root PATH] [--dry-run | --apply]
#                           [--only IDS] [--skip IDS] [--tsv-file PATH]
#                           [--pin NAME@MARKETPLACE] [--no-floor] [--json]
#   --dry-run      (default) print every artifact it WOULD write and every
#                  manual item; write nothing.
#   --apply        write the artifacts, then re-scan and ratchet
#                  readiness.floor in .claude/maxine-agents.json up to the new
#                  score (never down; --no-floor leaves it alone).
#   --only IDS     close only these criterion ids (comma or space separated);
#   --skip IDS     close everything except these. An unknown id is a usage
#                  error.
#   --tsv-file P   take the findings from a captured `--tsv` file instead of
#                  running the scanner (tests, offline runs).
#   --pin ID       the plugin id to pin and to score as pinned; default: this
#                  plugin's own name@marketplace when it can be derived.
#   --json         a machine summary on stdout after the report.
#
# Output: one line per criterion -- `wrote <path>`, `would write <path>`,
# `unchanged <path>`, `pin <id>` or `manual <id>: <what to do>` -- then a
# summary line and the exact manual snippets. Nothing here edits product
# source or tests the repo already has.
#
# exit 0  done: the dry run printed its plan, or --apply wrote what it could (manual items are not failures)
# exit 1  internal error (no scratch directory could be created)
# exit 2  usage error, an unknown criterion id, or --repo-root is not a git work tree
#
# bash-3.2-safe: no arrays, no mapfile, no ${var^^}, no process substitution;
# every case inside a $( ) uses the balanced (pattern) form. No jq outside the
# marked fast path (the settings merge degrades to append-when-absent).
set -uo pipefail

_ra_dir=$(cd "$(dirname "$0")" && pwd)
_ra_self="$_ra_dir/$(basename "$0")"
_ra_lib_dir=$(cd "$_ra_dir/../lib" && pwd)
_ra_plugin_root=$(cd "$_ra_dir/.." && pwd -P)
# shellcheck source=../lib/config.sh
. "$_ra_lib_dir/config.sh"
# shellcheck source=../lib/gitignore-ensure.sh
. "$_ra_lib_dir/gitignore-ensure.sh"
# shellcheck source=../lib/json-merge.sh
. "$_ra_lib_dir/json-merge.sh"
# shellcheck source=../lib/redact.sh
. "$_ra_lib_dir/redact.sh"   # devloop_redact_pin_verdict: may this repo name the marketplace?
# shellcheck source=../lib/stack-profile.sh
. "$_ra_lib_dir/stack-profile.sh"   # the per-stack profile table and the stack facts

die()  { echo "readiness-apply: ERROR — $*" >&2; exit 1; }
note() { echo "readiness-apply: NOTE — $*" >&2; }
info() { echo "readiness-apply: $*"; }

usage() {
    sed -n '/^# Usage:/,/^# bash-3.2-safe/{p;/^# bash-3.2-safe/q;}' "$_ra_self" | sed '$d' | sed 's/^# \{0,1\}//' >&2
    exit 2
}

repo_root=""
mode="dry-run"
only_ids=""
skip_ids=""
tsv_file=""
pin=""
do_floor=true
want_json=false
while [ $# -gt 0 ]; do
    case "$1" in
        --repo-root) [ -n "${2:-}" ] || usage; repo_root="$2"; shift 2 ;;
        --repo-root=*) repo_root="${1#--repo-root=}"; shift ;;
        --dry-run) mode="dry-run"; shift ;;
        --apply) mode="apply"; shift ;;
        --only) [ -n "${2:-}" ] || usage; only_ids="$only_ids $(printf '%s' "$2" | tr ',' ' ')"; shift 2 ;;
        --only=*) only_ids="$only_ids $(printf '%s' "${1#--only=}" | tr ',' ' ')"; shift ;;
        --skip) [ -n "${2:-}" ] || usage; skip_ids="$skip_ids $(printf '%s' "$2" | tr ',' ' ')"; shift 2 ;;
        --skip=*) skip_ids="$skip_ids $(printf '%s' "${1#--skip=}" | tr ',' ' ')"; shift ;;
        --tsv-file) [ -n "${2:-}" ] || usage; tsv_file="$2"; shift 2 ;;
        --tsv-file=*) tsv_file="${1#--tsv-file=}"; shift ;;
        --pin) [ -n "${2:-}" ] || usage; pin="$2"; shift 2 ;;
        --pin=*) pin="${1#--pin=}"; shift ;;
        --no-floor) do_floor=false; shift ;;
        --json) want_json=true; shift ;;
        -h|--help) usage ;;
        *) echo "readiness-apply: unknown argument: $1" >&2; usage ;;
    esac
done

# a pin's marketplace part is a plain token (it reaches a generated script and a JSON fragment)
if [ -n "$pin" ]; then
    # the whole string is tested: a line-by-line check would pass a value spanning several lines
    case "$pin" in (*@*) case "${pin#*@}" in (''|*[!A-Za-z0-9._-]*) echo "readiness-apply: --pin marketplace must match [A-Za-z0-9._-]+: $pin" >&2; exit 2 ;; esac ;; esac
fi

ALL_IDS="A1 A2 A3 A4 A5 A6 A7 A8 A9 A10 B1 B2 B3 B4 B5 B6 B7 B8 C1 C2 C3 C4 C5 C6 C7 C8 D1 D2 D3 D4 D5 D6 E1 E2 E3 E4 E5 F1 F2 G1 G2 G3 G4 G5 H1 H2"
for id in $only_ids $skip_ids; do
    case " $ALL_IDS " in
        (*" $id "*) ;;
        (*) echo "readiness-apply: unknown criterion id: $id" >&2; exit 2 ;;
    esac
done

# the checkout being changed -- from a worktree, the worktree.
[ -n "$repo_root" ] || repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
[ -d "$repo_root" ] || { echo "readiness-apply: no such directory: $repo_root" >&2; exit 2; }
# Self-anchor BEFORE any devloop_config read: lib/config.sh resolves the
# repo from the process cwd, not from --repo-root (the adopt-apply.sh rule);
# pin its root to this tree so a worktree reads (and ratchets) its own config.
repo_root=$(cd "$repo_root" && pwd -P)
cd "$repo_root" || exit 2
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "readiness-apply: not a git work tree: $repo_root" >&2; exit 2; }
if [ "${_MAXINE_AGENTS_ROOT_CACHE:-}" != "$repo_root" ]; then
    unset _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_JSON _MAXINE_AGENTS_CFG_EXISTS
    _MAXINE_AGENTS_ROOT_CACHE="$repo_root"; export _MAXINE_AGENTS_ROOT_CACHE
fi
[ -n "$tsv_file" ] && [ ! -f "$tsv_file" ] && { echo "readiness-apply: --tsv-file not found: $tsv_file" >&2; exit 2; }

_ra_tmp=$(mktemp -d "${TMPDIR:-/tmp}/readiness-apply.XXXXXX") || die "cannot create a scratch dir"
trap 'rm -rf "$_ra_tmp"' EXIT
# shellcheck disable=SC2034 # read by lib/json-merge.sh (_djm_tmp)
MAXINE_AGENTS_JSON_TMP="$_ra_tmp"
today=$(date -u +%F)
repo_name=$(basename "$repo_root")

echo "== readiness-apply: $repo_root ($mode) =="

# =============================================================================
# Facts about the repo: the detect report, the stack, the gate, the pin.
# =============================================================================
detect_file="$_ra_tmp/detect.txt"
if [ -x "$_ra_dir/init-detect.sh" ]; then
    "$_ra_dir/init-detect.sh" --repo-root "$repo_root" > "$detect_file" 2>/dev/null </dev/null || true
else
    : > "$detect_file"
fi
_ra_fact() { sed -n "s/^$1=//p" "$detect_file" 2>/dev/null | head -1; }

# the stack is what the repo is. A manifest (in the profile table's
# `order`) names the primary stack as it always did; without one, tracked
# source counted by extension (vendored and generated files left out,
# lib/stack-profile.sh) decides: C/C++ when a C build file is present and its
# sources outnumber the shell scripts, else shell when any *.sh sits within
# depth 3, else generic (a tie with the shell count goes to C/C++). Every other profile stack with three or more counted
# files is a secondary: its staged-file linter joins the pre-commit hook and
# its toolchain the setup check.
stack_counts=$(devloop_stack_counts "$repo_root" 2>/dev/null)
_ra_count() { printf '%s\n' "$stack_counts" | awk -v s="$1" '$1 == s { print $2; f = 1 } END { if (!f) print 0 }'; }
_ra_stack() {
    if [ "$(_ra_fact SWIFT_DETECTED)" = "true" ]; then printf 'swift'; return 0; fi
    for _st_s in $(devloop_stack_prof "" order); do
        for _st_m in $(devloop_stack_prof "$_st_s" manifest); do
            [ -f "$_st_m" ] && { printf '%s' "$_st_s"; return 0; }
        done
    done
    if [ -n "$(devloop_stack_c_build "$repo_root")" ]; then
        _st_c=$(( $(_ra_count c) + $(_ra_count cpp) ))
        # a tie goes to C/C++: the C build file is the evidence
        if [ "$_st_c" -gt 0 ] && [ "$_st_c" -ge "$(_ra_count shell)" ]; then
            if [ "$(_ra_count cpp_src)" -gt "$(_ra_count c_src)" ]; then printf 'cpp'; else printf 'c'; fi
            return 0
        fi
    fi
    if [ "$(find . -maxdepth 3 \( -name .git -o -name node_modules \) -prune -o -name '*.sh' -print 2>/dev/null | grep -c .)" -gt 0 ]; then printf 'shell'
    else printf 'generic'
    fi
}
stack=$(_ra_stack)
# secondaries: three or more counted files, most first (C and C++ are one family)
stack_secondary=$(printf '%s\n' "$stack_counts" | awk -v p="$stack" '
    $1 == "c_src" || $1 == "cpp_src" || $1 == p { next }
    (p == "c" || p == "cpp") && ($1 == "c" || $1 == "cpp") { next }
    $2 >= 3 { print $2, $1 }' | LC_ALL=C sort -k1,1nr -k2,2 | awk '{ printf "%s%s", (n++ ? " " : ""), $2 }')
# _ra_prof <key> -- the primary stack's profile value ({stack} filled in)
# _ra_subst <text> <token> <value> -- every token replaced by the value, as
# literal text: ${v//p/r} treats & in r specially under bash 5.2, and bash 3.2
# and 5.x disagree on quotes there, so prefix/suffix expansion does it
_ra_subst() {
    _rs_in="$1"; _rs_out=""
    while :; do
        case "$_rs_in" in
            (*"$2"*) _rs_out="$_rs_out${_rs_in%%"$2"*}$3"; _rs_in="${_rs_in#*"$2"}" ;;
            (*) break ;;
        esac
    done
    printf '%s' "$_rs_out$_rs_in"
}
_ra_prof() { _ra_subst "$(devloop_stack_prof "$stack" "$1")" '{stack}' "$stack"; }

# the gate command: gate.test when it resolves, else init-detect's first entry
gate_cmd=$(devloop_config gate.test 2>/dev/null || true)
if [ -z "$gate_cmd" ]; then
    gate_cmd=$(_ra_fact TEST_ENTRY_POINTS); gate_cmd="${gate_cmd%%,*}"
    case "$gate_cmd" in
        (Makefile:test) gate_cmd="make test" ;;
        (package.json:test) gate_cmd="npm test" ;;
    esac
fi
gate_tok="${gate_cmd%% *}"

# --- C/C++ facts, read from the build file and the tree, never run
c_kind=""; c_file=""; c_targets=""; c_tests=""; c_werror=""; c_sanitize=""
style_tool=""; style_cfg=""; style_unsafe=""; legacy_fmt=false; legacy_why=""
case "$stack" in
    (c|cpp)
        _cb=$(devloop_stack_c_build "$repo_root"); c_kind="${_cb%% *}"; c_file="${_cb#* }"
        if [ -n "$c_kind" ]; then
            c_targets=$(devloop_stack_c_targets "$c_kind" "$c_file")
            c_tests=$(devloop_stack_c_tests "$c_kind" "$c_file")
            c_werror=$(devloop_stack_c_switch "$c_kind" "$c_file" werror)
            c_sanitize=$(devloop_stack_c_switch "$c_kind" "$c_file" sanitize)
        fi
        # the first config whose path is plain characters: the path is written
        # into scripts/format-check.sh and CLAUDE.md, so a name like a';x;'
        # is never spliced in (it is reported as a manual item instead)
        style_unsafe=""
        while IFS= read -r _sc; do
            [ -n "$_sc" ] || continue
            if devloop_stack_safe_path "${_sc#* }"; then style_tool="${_sc%% *}"; style_cfg="${_sc#* }"; break; fi
            style_unsafe="${style_unsafe:+$style_unsafe, }${_sc#* }"
        done <<SCFG
$(devloop_stack_style_config "$repo_root")
SCFG
        # legacy-code mode: format changed lines only, never the whole tree
        _lf=$(devloop_config readiness.legacyFormat auto 2>/dev/null || printf 'auto')
        case "$_lf" in
            (on|true) legacy_fmt=true; legacy_why="readiness.legacyFormat=on" ;;
            (off|false) legacy_fmt=false ;;
            (*)
                if git remote 2>/dev/null | grep -qx upstream; then legacy_fmt=true; legacy_why="an upstream remote"
                elif [ "$(git rev-list --max-parents=0 HEAD 2>/dev/null | grep -c .)" -gt 1 ]; then legacy_fmt=true; legacy_why="history merged from another root"
                # (the { ...; true; } keeps a missing file from failing the pipe under pipefail)
                elif { cat CLAUDE.md .claude/CLAUDE.md AGENTS.md README.md README 2>/dev/null; true; } | grep -qiE '(fork|mirror) of|upstream (repo|repository|project|source|tree|branch)|descended from|merges? from upstream'; then legacy_fmt=true; legacy_why="the instructions name an upstream"
                fi ;;
        esac ;;
esac
_ra_c_first() { printf '%s' "$1" | awk '{ print $1 }'; }
_ra_ticks() { printf '%s' "$1" | tr ' ' '\n' | grep . | head -"${2:-8}" | awk '{ printf "%s`%s`", (n++ ? ", " : ""), $0 }'; }
_ra_build_cmd() {   # <switch> -- the build invocation with that switch on
    case "$c_kind" in
        (make) printf 'make %s' "$1" ;;
        (cmake) printf 'cmake -B build %s && cmake --build build' "$1" ;;
        (meson) printf 'meson setup build %s && meson compile -C build' "$1" ;;
    esac
}

_ra_single_cmd() {
    case "$stack" in
        (c|cpp)
            if [ -n "$c_tests" ]; then printf 'ctest --test-dir build -R %s' "$(_ra_c_first "$c_tests")"
            elif [ -n "$c_targets" ]; then
                case "$c_kind" in
                    (make) printf 'make %s' "$(_ra_c_first "$c_targets")" ;;
                    (cmake) printf 'cmake --build build --target %s' "$(_ra_c_first "$c_targets")" ;;
                    (meson) printf 'meson compile -C build %s' "$(_ra_c_first "$c_targets")" ;;
                esac
            fi ;;   # nothing named in the build file: no placeholder, a manual B3 item
        (*) _ra_prof single ;;
    esac
}
single_cmd=$(_ra_single_cmd)
lint_cmd=$(_ra_prof lint_cmd)
lint_file=$(_ra_prof lint_file)

origin_slug=$(_ra_fact GIT_ORIGIN_SLUG)
[ -z "$origin_slug" ] && origin_slug=$(git remote get-url origin 2>/dev/null | sed -n 's|.*[:/]\([^/]*/[^/]*\)\.git$|\1|p; s|.*[:/]\([^/]*/[^/]*\)$|\1|p' | head -1)
origin_owner="${origin_slug%%/*}"

# a marketplace name is a plain token: it reaches a generated shell script and a JSON
# fragment, so anything outside this set is dropped; the whole string is tested, so a
# name spanning several lines is dropped too
_ra_mp_ok() { case "$1" in (''|*[!A-Za-z0-9._-]*) return 1 ;; esac; return 0; }
# _ra_installed_mp <installed-plugins-file> <name> <plugin-root>: the marketplace of the
# installed-plugins entry whose installPath is the running plugin root, else of the only
# "<name>@..." key, else nothing. The lib lookup matches its key by prefix, so a key that
# starts another key is never compared: it could answer with the other key's installPath
_ra_installed_mp() {
    local f="$1" nm="$2" rt="$3" keys k n=0 only="" ip
    [ -f "$f" ] || return 0
    keys=$(grep -oE "\"$nm@[^\"]+\"" "$f" 2>/dev/null | LC_ALL=C sort -u | sed "s/^\"$nm@//; s/\"\$//")
    [ -n "$keys" ] || return 0
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        n=$((n+1)); only="$k"
        printf '%s\n' "$keys" | K="$k" LC_ALL=C awk 'index($0, ENVIRON["K"]) == 1 { c++ } END { exit !(c > 1) }' && continue
        if _devloop_has_jq; then ip=$(_devloop_jq_plugin_root "$f" "$nm@$k"); else ip=$(_devloop_awk_plugin_root "$f" "$nm@$k"); fi
        if [ -n "$ip" ] && [ "$ip" -ef "$rt" ]; then printf '%s\n' "$k"; return 0; fi
    done <<EOK
$keys
EOK
    [ "$n" -eq 1 ] && printf '%s\n' "$only"
    return 0
}

# this plugin's identity: name, marketplace, source repo, version
own_name=""; own_mp=""; own_repo=""; own_version=""
if [ -f "$_ra_plugin_root/.claude-plugin/plugin.json" ]; then
    own_name=$(_devloop_getpath "$(cat "$_ra_plugin_root/.claude-plugin/plugin.json")" name 2>/dev/null)
    own_version=$(_devloop_getpath "$(cat "$_ra_plugin_root/.claude-plugin/plugin.json")" version 2>/dev/null)
    own_repo=$(_devloop_getpath "$(cat "$_ra_plugin_root/.claude-plugin/plugin.json")" repository 2>/dev/null | sed 's|^https\{0,1\}://github\.com/||; s|\.git$||; s|/$||')
    # an installed copy lives at <anything>/cache/<marketplace>/<plugin>/<version>:
    # read the marketplace off the path as a string; nothing above the plugin folder is
    # opened, and a checkout that merely sits under a directory named cache derives nothing
    # (its key ends :plugins)
    _ra_pd="${_ra_plugin_root%/*}"
    case "${_ra_plugin_root%/*/*/*}:${_ra_pd##*/}" in
        (*/cache:"$own_name") own_mp="${_ra_pd%/*}"; own_mp="${own_mp##*/}" ;;
    esac
    _ra_mp_ok "$own_mp" || own_mp=""
    if [ -z "$own_mp" ] && [ -n "$own_name" ]; then
        # not an install path: the entry whose installPath is this running copy; failing
        # that the only key for this plugin; with several keys and no match, nothing is guessed
        _ra_ipf="${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-$HOME/.claude/plugins/installed_plugins.json}"
        own_mp=$(_ra_installed_mp "$_ra_ipf" "$own_name" "$_ra_plugin_root")
        _ra_mp_ok "$own_mp" || own_mp=""
    fi
fi
[ -n "$pin" ] || { [ -n "$own_name" ] && [ -n "$own_mp" ] && pin="$own_name@$own_mp"; }
pin_mp="${pin#*@}"
# a pin names its marketplace (extraKnownMarketplaces its repository),
# so it is written only when this repo is private or the marketplace public
# (lib/redact.sh devloop_redact_pin_verdict; unknown never writes it). A
# waived pin is still SCORED (scan_pin) -- the plugin then runs from a
# user-scope install -- but nothing this run writes names it: pin is cleared.
pin_waived=""; scan_pin="$pin"; pin_name="${pin%%@*}"; pin_mp_repo=""
# the manifest's repository is the home of one marketplace, the plugin's public one (the shipped
# pluginVersion.marketplace, read from the plugin, never the consumer's config); any other
# marketplace's repository comes from the settings files, and with none found it is unknown
pub_mp=$(_devloop_getpath "$(cat "$_ra_plugin_root/defaults.json" 2>/dev/null)" pluginVersion.marketplace 2>/dev/null)
_ra_mp_ok "$pub_mp" || pub_mp=""
if [ -n "$pin" ]; then
    if [ -n "$pub_mp" ] && [ "$pin_mp" = "$pub_mp" ] && [ -n "$own_repo" ]; then
        pin_mp_repo="$own_repo"
    else
        pin_mp_repo=$(devloop_redact_marketplace_repo "$pin_mp" .claude/settings.json "$HOME/.claude/settings.json" 2>/dev/null) || pin_mp_repo=""
    fi
    _pv=$(devloop_redact_pin_verdict "$repo_root" "$pin_mp_repo" 2>/dev/null)
    case "$_pv" in (waive:*) pin_waived="${_pv#waive:}"; pin=""; pin_mp=""; pin_mp_repo="" ;; esac
fi
# the guards workflow clones this plugin from own_repo: named only on its own verdict
own_repo_ok=false
if [ -n "$own_repo" ]; then
    if [ -n "$pin" ] && [ "$pin_mp_repo" = "$own_repo" ]; then
        own_repo_ok=true
    elif devloop_redact_pin_verdict "$repo_root" "$own_repo" >/dev/null 2>&1; then
        own_repo_ok=true
    fi
fi
# the plugin folder carries the plugin name
own_dir="maxine-agents"
# the tag the guards workflow clones: the public repository holds exactly one tag per release,
# v<version> (scripts/publish-public.sh pushes it), never this source's maxine-agents-v<version>
own_tag="v${own_version:-0.0.0}"
in_tree_scanner=""
[ -x "plugins/$own_dir/scripts/agentic-readiness.sh" ] && in_tree_scanner="plugins/$own_dir/scripts/agentic-readiness.sh"

scripts_pre=false; [ -d scripts ] && scripts_pre=true

# =============================================================================
# Findings: the scanner's --tsv (scored as if pinned), or a captured file.
# =============================================================================
tsv="$_ra_tmp/findings.tsv"
report="$_ra_tmp/report.txt"
_ra_score_of() { sed -n 's/^\[readiness\] readiness score: \([0-9]*\/[0-9]*\).*/\1/p' "$1" | head -1; }
if [ -n "$scan_pin" ]; then
    "$_ra_dir/agentic-readiness.sh" --repo-root "$repo_root" --assume-pin "$scan_pin" </dev/null > "$report" 2>/dev/null
else
    "$_ra_dir/agentic-readiness.sh" --repo-root "$repo_root" </dev/null > "$report" 2>/dev/null
fi
score_pinned=""
if [ -n "$tsv_file" ]; then
    cp "$tsv_file" "$tsv"
    score_before="(from $tsv_file)"
else
    if [ -n "$scan_pin" ]; then
        "$_ra_dir/agentic-readiness.sh" --repo-root "$repo_root" --tsv --assume-pin "$scan_pin" </dev/null > "$tsv" 2>/dev/null
        # "score before" is the scanner's own number (no assumed pin);
        # the as-if-pinned score the findings come from is labelled beside it
        "$_ra_dir/agentic-readiness.sh" --repo-root "$repo_root" --brief </dev/null > "$_ra_tmp/plain.txt" 2>/dev/null
        score_before=$(_ra_score_of "$_ra_tmp/plain.txt")
        score_pinned=$(_ra_score_of "$report")
        [ "$score_pinned" = "$score_before" ] && score_pinned=""
    else
        "$_ra_dir/agentic-readiness.sh" --repo-root "$repo_root" --tsv </dev/null > "$tsv" 2>/dev/null
        score_before=$(_ra_score_of "$report")
    fi
fi
pin_label="the pin"; [ -n "$pin_waived" ] && pin_label="the user-scope plugin"
user_scope_has=false
# read inside enabledPlugins only, exactly as the scanner reads it
[ -n "$pin_name" ] && [ -f "$HOME/.claude/settings.json" ] \
    && tr -d '\n\t ' < "$HOME/.claude/settings.json" 2>/dev/null | sed -n 's/.*"enabledPlugins":{\([^}]*\)}.*/\1/p' | grep -qE "\"$pin_name@[^\"]+\":true" \
    && user_scope_has=true
rubric=$(sed -n 's/^\[readiness\] readiness score: .* rubric \([0-9]*\) .*/\1/p' "$report" | head -1)
# the gate the scanner found (B1) beats init-detect's narrower candidate list
if [ -z "$gate_cmd" ]; then
    gate_cmd=$(sed -n 's/^\[readiness\] ok: B1 one-command test entry: //p' "$report" | head -1)
    gate_tok="${gate_cmd%% *}"
fi
if [ -n "$pin_waived" ]; then
    info "stack=$stack${stack_secondary:+ secondary=$(printf '%s' "$stack_secondary" | tr ' ' ',')} gate=${gate_cmd:-<none>} pin=<waived: $pin_waived> origin=${origin_slug:-<none>}"
else
    info "stack=$stack${stack_secondary:+ secondary=$(printf '%s' "$stack_secondary" | tr ' ' ',')} gate=${gate_cmd:-<none>} pin=${pin:-<none>} origin=${origin_slug:-<none>}"
fi
# the C/C++ facts the artifacts are built from
[ -n "$c_kind$style_tool" ] && info "$stack: build=${c_kind:-<none>}${c_file:+ ($c_file)} targets=$(printf '%s' "${c_targets:-<none>}" | tr ' ' ',') tests=$(printf '%s' "${c_tests:-<none>}" | tr ' ' ',') werror=${c_werror:-<none>} sanitizer=${c_sanitize:-<none>} style=${style_tool:-<none>}${style_cfg:+ ($style_cfg)} format=$([ "$legacy_fmt" = "true" ] && printf 'changed-lines (%s)' "$legacy_why" || printf 'whole-file')"
open_ids=$(cut -f1 "$tsv" | grep -E '^[A-H][0-9]+$' | tr '\n' ' ')
_ra_open() { case " $open_ids " in (*" $1 "*) return 0 ;; (*) return 1 ;; esac; }
# _ra_wanted <id> -- not excluded by --only / --skip (open or not)
_ra_wanted() {
    if [ -n "$(printf '%s' "$only_ids" | tr -d ' ')" ]; then
        case " $(printf '%s' "$only_ids" | tr -s ' ') " in (*" $1 "*) ;; (*) return 1 ;; esac
    fi
    case " $(printf '%s' "$skip_ids" | tr -s ' ') " in (*" $1 "*) return 1 ;; esac
    return 0
}
_ra_selected() {
    _ra_open "$1" || return 1
    if [ -n "$(printf '%s' "$only_ids" | tr -d ' ')" ]; then
        case " $(printf '%s' "$only_ids" | tr -s ' ') " in (*" $1 "*) ;; (*) return 1 ;; esac
    fi
    case " $(printf '%s' "$skip_ids" | tr -s ' ') " in (*" $1 "*) return 1 ;; esac
    return 0
}

# =============================================================================
# Bookkeeping + write primitives.
# =============================================================================
n_wrote=0; n_unchanged=0; n_manual=0; n_pin=0
wrote_list=""; unchanged_list=""; manual_list=""; pin_list=""
manual_text=""
# _ra_manual <id> <one-line what> [snippet]
_ra_manual() {
    n_manual=$((n_manual + 1)); manual_list="$manual_list $1"
    echo "  manual $1: $2"
    manual_text="${manual_text}## $1 -- $2
${3:-}
"
}
_ra_pin() {
    n_pin=$((n_pin + 1)); pin_list="$pin_list $1"
    if [ -n "$pin_waived" ]; then
        echo "  pin $1: satisfied by the user-scope plugin $pin_name (nothing to write; no pin: $pin_waived)"
    else
        echo "  pin $1: satisfied by the pinned plugin $pin (nothing to write)"
    fi
}

# _ra_put <id> <path> <content> [x] -- create when absent; identical ->
# unchanged; different -> manual (never clobbers). Records the status.
_ra_put() {
    _p_id="$1"; _p_path="$2"; _p_content="$3"; _p_x="${4:-}"
    if [ -e "$_p_path" ] || [ -L "$_p_path" ]; then
        if [ "$(cat "$_p_path" 2>/dev/null)" = "$_p_content" ]; then
            n_unchanged=$((n_unchanged + 1)); unchanged_list="$unchanged_list $_p_path"
            echo "  unchanged $_p_path ($_p_id)"
        else
            _ra_manual "$_p_id" "$_p_path exists and differs from the generated version -- merge by hand" \
                "$(printf '%s\n' "$_p_content" > "$_ra_tmp/gen"; diff -u "$_p_path" "$_ra_tmp/gen" 2>/dev/null | head -30)"
        fi
        return 0
    fi
    if [ "$mode" = "apply" ]; then
        mkdir -p "$(dirname "$_p_path")"
        printf '%s\n' "$_p_content" > "$_p_path"
        [ -n "$_p_x" ] && chmod +x "$_p_path"
        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list $_p_path"
        echo "  wrote $_p_path ($_p_id)"
    else
        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list $_p_path"
        echo "  would write $_p_path ($_p_id)"
        echo "-- $_p_path (would create) --"
        printf '%s\n' "$_p_content" | head -40 | sed 's/^/+ /'
        _p_n=$(printf '%s\n' "$_p_content" | grep -c .)
        [ "$_p_n" -gt 40 ] && echo "+ ... ($((_p_n - 40)) more lines)"
    fi
}
# _ra_put_doc <id> <path> <content> -- a living document: created once,
# never compared again (its text carries dates and scores by design).
_ra_put_doc() {
    if [ -e "$2" ] || [ -L "$2" ]; then
        n_unchanged=$((n_unchanged + 1)); unchanged_list="$unchanged_list $2"
        echo "  unchanged $2 ($1: exists; a living document is never regenerated)"
        return 0
    fi
    _ra_put "$1" "$2" "$3"
}
# _ra_will_exist <path> -- true when the path exists now or this run wrote it
_ra_will_exist() { [ -e "$1" ] || [ -L "$1" ] || { case " $wrote_list " in (*" $1 "*) return 0 ;; esac; return 1; }; }

# =============================================================================
# Artifact contents (pure functions of the facts above).
# =============================================================================
_ra_content_lintfile() { printf '%b' "$(_ra_prof lint_content)"; }
_ra_content_check_shellcheck() {
    cat <<'CS'
#!/bin/bash
# tests/check-shellcheck.sh -- warnings-as-errors for shell: every tracked
# *.sh must pass `shellcheck --severity=warning` (generated by
# readiness-apply.sh; hand-edit freely). Skips with a notice when the
# binary is not installed, so a clone without it still runs the suite.
# Usage: tests/check-shellcheck.sh
set -u
cd "$(cd "$(dirname "$0")/.." && pwd)" || exit 1
if ! command -v shellcheck >/dev/null 2>&1; then
    echo "check-shellcheck: SKIPPED (shellcheck not on PATH -- install it to arm this gate)"
    exit 0
fi
files=$(git ls-files '*.sh' 2>/dev/null)
[ -n "$files" ] || { echo "check-shellcheck: no tracked *.sh files, ok"; exit 0; }
if shellcheck --severity=warning $files; then
    echo "check-shellcheck: ok ($(printf '%s\n' "$files" | grep -c .) script(s) at --severity=warning)"
    exit 0
fi
echo "check-shellcheck: FAILED -- warnings above are errors here" >&2
exit 1
CS
}
_ra_content_readiness_sh() {
    cat <<RS
#!/bin/bash
# scripts/readiness.sh -- run the agentic-readiness scanner from wherever the
# ${own_name:-maxine-agents} plugin lives (generated by readiness-apply.sh).
# Usage: scripts/readiness.sh [scanner flags]      e.g. --gate --brief
#   Resolution order: an in-tree plugins/${own_dir}/, then
#   \$MAXINE_AGENTS_READINESS_BIN, then the install record in
#   ~/.claude/plugins/installed_plugins.json. Unresolvable -> a notice and
#   exit 0, so a clone without the plugin can still commit and run CI.
set -u
cd "\$(cd "\$(dirname "\$0")/.." && pwd)" || exit 1
bin=""
[ -x "plugins/${own_dir}/scripts/agentic-readiness.sh" ] && bin="plugins/${own_dir}/scripts/agentic-readiness.sh"
[ -z "\$bin" ] && [ -n "\${MAXINE_AGENTS_READINESS_BIN:-}" ] && [ -x "\$MAXINE_AGENTS_READINESS_BIN" ] && bin="\$MAXINE_AGENTS_READINESS_BIN"
if [ -z "\$bin" ]; then
    installed="\${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-\$HOME/.claude/plugins/installed_plugins.json}"
    root=""
    if [ -f "\$installed" ]; then
        root=\$(awk '
            BEGIN { found = 0 }
            \$0 ~ /"${own_name:-maxine-agents}@/ { found = 1 }
            found { print }
            found && /\\]/ { exit }
        ' "\$installed" | grep -o '"installPath"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*:[[:space:]]*"([^"]*)"/\\1/')
    fi
    [ -n "\$root" ] && [ -x "\$root/scripts/agentic-readiness.sh" ] && bin="\$root/scripts/agentic-readiness.sh"
fi
if [ -z "\$bin" ]; then
    echo "readiness: ${own_name:-maxine-agents} plugin not found -- readiness gate skipped (install it: claude plugin install ${pin:-${own_name:-maxine-agents}@<marketplace>})"
    exit 0
fi
exec /bin/bash "\$bin" --repo-root "\$PWD" "\$@"
RS
}
_ra_content_invariants() {
    cat <<'IV'
#!/bin/bash
# tests/check-readiness-invariants.sh -- the agentic-readiness floor as a
# repo invariant: readiness.floor / readiness.require in .claude/maxine-agents.json
# must hold on every run (generated by readiness-apply.sh). Skips
# with a notice when the plugin is not installed on this machine.
# Usage: tests/check-readiness-invariants.sh
set -u
cd "$(cd "$(dirname "$0")/.." && pwd)" || exit 1
scripts/readiness.sh --gate --brief
IV
}
_ra_content_setup() {
    _cs_tools="git bash"
    # the primary stack's toolchain, then each secondary's
    for _cs_s in $stack $stack_secondary; do
        _cs_t=$(devloop_stack_prof "$_cs_s" tools)
        [ "$_cs_s" = "$stack" ] && [ -n "$c_kind" ] && [ "$c_kind" != "make" ] && _cs_t=$(printf '%s' "$_cs_t" | sed "s/ make\$/ $c_kind/")
        for _cs_x in $_cs_t; do case " $_cs_tools " in (*" $_cs_x "*) ;; (*) _cs_tools="$_cs_tools $_cs_x" ;; esac; done
    done
    cat <<SU
#!/bin/bash
# scripts/setup.sh -- one-command environment setup (generated by
# readiness-apply.sh; hand-edit freely). A fresh clone or a fresh
# context window runs this once instead of rediscovering the toolchain.
# Usage: scripts/setup.sh [--hooks]
#   1. checks the toolchain: $_cs_tools
#   2. installs dependencies when a manifest/lockfile exists
#   3. prints the gate command
#   --hooks  also wires .githooks/ (git config core.hooksPath .githooks). Never
#            implicit: the setting lands in the shared .git/config, so it applies
#            to every worktree and replaces any hook in .git/hooks. Skipped when
#            core.hooksPath is already set or .git/hooks holds a real hook.
set -u
cd "\$(cd "\$(dirname "\$0")/.." && pwd)" || exit 1
want_hooks=false
for a in "\$@"; do
    case "\$a" in
        (--hooks) want_hooks=true ;;
        (*) echo "setup: unknown argument: \$a (usage: scripts/setup.sh [--hooks])" >&2; exit 2 ;;
    esac
done
if [ -d .githooks ]; then
    hp=\$(git config --get core.hooksPath 2>/dev/null)
    gh_dir="\$(git rev-parse --git-common-dir 2>/dev/null)/hooks"
    own=""
    [ -d "\$gh_dir" ] && own=\$(ls "\$gh_dir" 2>/dev/null | grep -v '\\.sample\$' | tr '\\n' ' ')
    if [ "\$want_hooks" != "true" ]; then
        echo "setup: git hooks not wired -- run 'scripts/setup.sh --hooks' to point core.hooksPath at .githooks (shared by every worktree)"
    elif [ -n "\$hp" ]; then
        echo "setup: core.hooksPath is already '\$hp' -- left alone"
    elif [ -n "\$own" ]; then
        echo "setup: .git/hooks holds hooks (\$own) that core.hooksPath would disable -- left alone; move them into .githooks/ first"
    else
        git config core.hooksPath .githooks && echo "setup: git hooks wired (core.hooksPath = .githooks, shared by every worktree; undo: git config --unset core.hooksPath)"
    fi
fi
missing=""
for t in $_cs_tools; do
    if command -v "\$t" >/dev/null 2>&1; then echo "setup: \$t ok"; else echo "setup: \$t missing -- install it"; missing="\$missing \$t"; fi
done
[ -f package-lock.json ] && command -v npm >/dev/null 2>&1 && { echo "setup: npm ci"; npm ci; }
[ -f requirements.txt ] && command -v python3 >/dev/null 2>&1 && { echo "setup: pip install -r requirements.txt"; python3 -m pip install -r requirements.txt; }
[ -f Package.swift ] && command -v swift >/dev/null 2>&1 && { echo "setup: swift package resolve"; swift package resolve; }
[ -f Cargo.toml ] && command -v cargo >/dev/null 2>&1 && { echo "setup: cargo fetch"; cargo fetch; }
[ -f go.mod ] && command -v go >/dev/null 2>&1 && { echo "setup: go mod download"; go mod download; }
[ -f Gemfile ] && command -v bundle >/dev/null 2>&1 && { echo "setup: bundle install"; bundle install; }
echo "setup: gate command: ${gate_cmd:-<none configured>}"
[ -z "\$missing" ] || { echo "setup: missing tools:\$missing" >&2; exit 1; }
exit 0
SU
}
_ra_content_precommit() {
    # one staged-file leg per stack with a linter: the primary, then each
    # secondary; the house formatter on changed C/C++ code
    _pc_lint=""
    _pc_seen=" "
    for _pc_s in $stack $stack_secondary; do
        _pc_t=$(devloop_stack_prof "$_pc_s" pc_tool)
        [ -n "$_pc_t" ] || continue
        # one leg per tool (c and cpp share cppcheck and one file pattern)
        case "$_pc_seen" in (*" $_pc_t "*) continue ;; esac
        _pc_seen="$_pc_seen$_pc_t "
        _pc_leg="if command -v $_pc_t >/dev/null 2>&1; then
    files=\$(printf '%s\\n' \"\$staged\" | grep -E '$(devloop_stack_prof "$_pc_s" pc_re)')
    [ -n \"\$files\" ] && { $(devloop_stack_prof "$_pc_s" pc_cmd) \$files || rc=1; }
else
    echo \"pre-commit: $_pc_t absent -- lint leg skipped\"
fi"
        _pc_lint="${_pc_lint:+$_pc_lint
}$_pc_leg"
    done
    [ -n "$_pc_lint" ] || _pc_lint="echo \"pre-commit: no staged-file linter configured for the $stack stack\""
    _ra_will_exist scripts/format-check.sh && _pc_lint="$_pc_lint
scripts/format-check.sh --staged || rc=1"
    cat <<PC
#!/bin/bash
# .githooks/pre-commit -- commit-time backpressure (generated by
# readiness-apply.sh; hand-edit freely). Wired by scripts/setup.sh --hooks
# (git config core.hooksPath .githooks). Three legs -- the stack linter on
# staged files, a secret scan, the readiness floor -- and each leg skips
# with a notice when its tool is absent, so a bare clone can still commit.
set -u
cd "\$(git rev-parse --show-toplevel)" || exit 1
staged=\$(git diff --cached --name-only --diff-filter=ACM)
rc=0
$_pc_lint
if command -v gitleaks >/dev/null 2>&1; then
    gitleaks protect --staged --redact || rc=1
else
    echo "pre-commit: gitleaks absent -- secret scan skipped"
fi
scripts/readiness.sh --gate --brief || rc=1
exit \$rc
PC
}
_ra_content_makefile() {
    _mk_lint=""
    [ -n "$lint_cmd" ] && _mk_lint="lint:
	$lint_cmd
"
    _mk_prepr="test readiness"
    [ -n "$lint_cmd" ] && _mk_prepr="test lint readiness"
    printf '%s\n' "# Makefile -- the verbs an agent or a human runs (generated by readiness-apply.sh; hand-edit freely).
# One line per verb so the instructions can name them: make test, make lint, make setup, make readiness, make pre-pr.
.PHONY: test lint setup readiness pre-pr

test:
	${gate_cmd:-@echo 'no gate command configured (set gate.test in .claude/maxine-agents.json)'}
${_mk_lint}setup:
	scripts/setup.sh

readiness:
	scripts/readiness.sh --gate --brief

pre-pr: $_mk_prepr"
}
_ra_content_devcontainer() {
    _dc_image=$(_ra_prof dc_image); _dc_feature=$(_ra_prof dc_feature); _dc_apt=$(_ra_prof dc_apt)
    cat <<DC
{
  "name": "$repo_name",
  "image": "$_dc_image",
  "features": { "ghcr.io/devcontainers/features/github-cli:1": {}$_dc_feature },
  "postCreateCommand": "sudo apt-get update && sudo apt-get install -y $_dc_apt && scripts/setup.sh"
}
DC
}
_ra_content_gitleaks() {
    cat <<'GL'
# .gitleaks.toml -- generated by readiness-apply.sh; hand-edit freely.
# Extends gitleaks' default rules. Add allowlist entries for test fixtures
# that carry fake credentials on purpose.
[extend]
useDefault = true
GL
}
_ra_content_workflow() {
    _wf_plugin_root="\$RUNNER_TEMP/marketplace/plugins/${own_dir}"
    _wf_fetch=""
    _wf_if=""
    if [ -n "$in_tree_scanner" ]; then
        _wf_plugin_root="plugins/$own_dir"
    elif [ "$own_repo_ok" != "true" ]; then
        # the plugin's repository may not be named here (this repo is not
        # private and that one not provably public); the jobs that need the plugin
        # run once the repo variable names it, passed through env, not the script
        _wf_if="    if: \${{ vars.MAXINE_AGENTS_PLUGIN_REPO != '' }}
"
        _wf_fetch="      - name: Fetch the ${own_name:-maxine-agents} plugin (repository from vars.MAXINE_AGENTS_PLUGIN_REPO)
        env:
          PLUGIN_REPO: \${{ vars.MAXINE_AGENTS_PLUGIN_REPO }}
        run: git clone --depth 1 --branch ${own_tag} \"https://github.com/\$PLUGIN_REPO\" \"\$RUNNER_TEMP/marketplace\"
"
    else
        _wf_fetch="      - name: Fetch the ${own_name:-maxine-agents} plugin (${own_tag})
        run: git clone --depth 1 --branch ${own_tag} https://github.com/${own_repo:-owner/repo} \"\$RUNNER_TEMP/marketplace\"
"
    fi
    _wf_test=""
    if [ "$(_ra_fact CI_PRESENT)" != "true" ] && [ -n "$gate_cmd" ]; then
        _wf_test="  test:
    runs-on: ubuntu-latest
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@v4
      - name: Run the gate
        run: $gate_cmd
"
    fi
    _wf_env=$(printf '%b' "$(_ra_prof wf_env)")
    [ -n "$_wf_env" ] && _wf_env="$_wf_env
"
    printf '%s\n' "# .github/workflows/agentic-guards.yml -- generated by readiness-apply.sh; hand-edit freely.
# Deterministic guards an agent cannot talk past: a secret scan, a docs
# check, the readiness floor. Every job is bounded by timeout-minutes.
name: agentic-guards

on:
  pull_request:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read
${_wf_env}
jobs:
  secret-scan:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: \${{ secrets.GITHUB_TOKEN }}
  docs-check:
${_wf_if}    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v4
${_wf_fetch}      - name: doc-lint
        run: CLAUDE_PLUGIN_ROOT=\"$_wf_plugin_root\" /bin/bash \"$_wf_plugin_root/scripts/doc-lint.sh\"
  readiness:
${_wf_if}    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v4
${_wf_fetch}      - name: readiness gate
        run: /bin/bash \"$_wf_plugin_root/scripts/agentic-readiness.sh\" --gate
${_wf_test}"
}
_ra_content_pr_template() {
    _pt_floor="\`scripts/readiness.sh --gate --brief\`"
    case " $(_ra_make_verbs) " in (*" readiness "*) _pt_floor="\`make readiness\`" ;; esac
    cat <<PT
## Summary

<!-- what changed and why; name the card or issue -->

## Checklist

- [ ] \`${gate_cmd:-the gate}\` is green
- [ ] $_pt_floor holds the floor
- [ ] docs updated where the change is user-visible (\`docs/README.md\`, \`CHANGELOG.md\`)
- [ ] one concern per pull request
PT
}
_ra_content_codeowners() {
    printf '# .github/CODEOWNERS -- generated by readiness-apply.sh: every agent PR routes to a human reviewer.\n* @%s\n' "$1"
}
_ra_content_changelog() {
    _cl_what="plugin pin and permissions"; [ -n "$pin" ] || _cl_what="permissions"
    cat <<CL
# Changelog

All notable changes to this project are recorded here, in the
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) style: newest first, one entry per
user-visible change, under \`## [Unreleased]\` until a release names it.

## [Unreleased]

- Agentic-readiness scaffolding generated by \`readiness-apply.sh\` ($today): the $_cl_what in
  \`.claude/settings.json\`, \`scripts/setup.sh\`, the \`.githooks/\` pre-commit hook,
  the docs map and the readiness gate.
CL
}
_ra_content_lessons() {
    cat <<LS
# Lessons

Every correction becomes a durable line here, a rule in \`CLAUDE.md\`, a hook or a script --
never just a chat message. One dated bullet per lesson; promote a recurring one into a rule.

- $today: adopted the agentic loop; agentic-readiness score before this change: ${score_before:-unknown}.
LS
}
_ra_content_memory_index() {
    cat <<MI
# Memory index -- one line per topic file; recipes live in the topic files.

## Readiness
- [Readiness floor](project_readiness_floor.md) -- the floor, the gate command and how to re-run the closer
MI
}
_ra_content_memory_floor() {
    cat <<MF
# Readiness floor

\`readiness.floor\` in \`.claude/maxine-agents.json\` is the agentic-readiness score this repo holds;
\`scripts/readiness.sh --gate\` (also \`make readiness\`, the pre-commit hook and CI) fails when
the score drops below it. \`readiness-apply.sh --apply\` re-generates missing scaffolding and
ratchets the floor up, never down. The gate command is \`${gate_cmd:-<none configured>}\`.
MF
}
_ra_content_adr() {
    if [ -n "$pin_waived" ]; then
        # no marketplace name or repository in a repo that is not private
        _adr_pin="Enable \`${pin_name:-the plugin}\` at user scope on each machine (this repository is not private and
its marketplace is, so it carries no pin),"
        _adr_install="A fresh machine enables \`${pin_name:-the plugin}\` at user scope once"
    else
        _adr_pin="Pin \`${pin:-<plugin>}\` in \`.claude/settings.json\` so every checkout runs the same hooks,"
        _adr_install="A fresh clone installs the plugin once (\`claude plugin install ${pin:-<plugin>}\`)"
    fi
    cat <<ADR
# 1. Adopt the agentic loop and hold the readiness floor

## Status

Accepted ($today).

## Context

\`$repo_name\` scored ${score_before:-unknown} on the agentic-readiness rubric (version ${rubric:-unknown}) before
this decision. Long-running autonomous sessions succeed when the repository carries the
mechanisms itself -- a one-command gate, deterministic hooks, durable plans, a bounded and
observable loop -- rather than relying on prose an agent may skim. The gate command is
\`${gate_cmd:-<none configured>}\`.

## Decision

$_adr_pin generate the
readiness scaffolding with \`readiness-apply.sh\` (settings permissions, \`scripts/setup.sh\`,
\`scripts/readiness.sh\`, \`.githooks/pre-commit\`, a Makefile, the docs map, this record, the
readiness plan, the guards workflow), and hold \`readiness.floor\` at the post-apply score so CI and
the pre-commit hook fail when it decays.

## Consequences

- $_adr_install and runs
  \`scripts/setup.sh\`; until then the readiness gate skips with a notice rather than blocking.
- \`permissions.deny\` refuses force-pushes (\`--force-with-lease\` stays allowed), \`--no-verify\`,
  \`git reset --hard\`, \`git clean\`, \`git branch -D\` and \`rm -rf\` of the repo root, home or
  \`.git\`; read-only git and the gate command are pre-approved.
- The floor only rises; lowering it is a deliberate edit of \`.claude/maxine-agents.json\`, recorded
  here as a new decision.
ADR
}
# _ra_b6_c -- the C/C++ numeric gate: the build's own -Werror
# switch when it has one, else one to add (or a warning count that must not
# rise); the sanitizer build when the build file offers one. Read, never run.
_ra_b6_c() {
    _b6_what=""; _b6_snip=""
    if [ -n "$c_werror" ] && [ "$c_werror" != "always" ]; then
        _b6_what="build with warnings as errors in CI -- the $c_file already offers it (keep the release flags unchanged)"
        _b6_snip=$(_ra_build_cmd "$c_werror")
    else
        case "$c_kind" in
            (make)
                _b6_what="give the $c_file a warnings-as-errors switch and build with it in CI, or hold a warning count that must not rise"
                _b6_snip="ifdef WERROR
override CFLAGS += -Werror
endif
# in CI: make WERROR=1   (or count them: make 2>&1 | grep -c 'warning:' -- the number must not rise)" ;;
            (cmake)
                _b6_what="build with warnings as errors in CI (CMake 3.24+; keep the release flags unchanged)"
                _b6_snip=$(_ra_build_cmd -DCMAKE_COMPILE_WARNING_AS_ERROR=ON) ;;
            (meson)
                _b6_what="build with warnings as errors in CI (a meson built-in option)"
                _b6_snip=$(_ra_build_cmd -Dwerror=true) ;;
            (*) _b6_what=$(_ra_prof b6_what); _b6_snip=$(_ra_prof b6_snippet) ;;
        esac
    fi
    if [ -n "$c_sanitize" ] && [ "$c_sanitize" != "always" ]; then
        _b6_snip="$_b6_snip
# a sanitizer build the $c_file offers: $(_ra_build_cmd "$c_sanitize")"
    fi
    _ra_manual B6 "$_b6_what" "$_b6_snip"
}
# _ra_content_format_check -- scripts/format-check.sh: the house formatter on
# the C/C++ lines a change touches (legacy-code mode) or on whole changed files
_ra_content_format_check() {
    case "$style_tool" in
        (clang-format) _fc_fmt='clang-format --style=file --assume-filename="$f" < "$t/orig"' ;;
        (uncrustify) _fc_fmt='uncrustify -q -c "$cfg" --assume "$f" -f "$t/orig"' ;;
        (astyle) _fc_fmt='astyle --options="$cfg" < "$t/orig"' ;;
    esac
    _fc_mode=whole; _fc_why="this tree follows its own style config"
    [ "$legacy_fmt" = "true" ] && { _fc_mode=changed; _fc_why="legacy-code mode: $legacy_why"; }
    _fc_re=$(_ra_prof pc_re)
    # (read, not $(cat <<...): bash 3.2 scans a heredoc body inside $( ) for quotes and parentheses)
    IFS= read -r -d '' _fc <<'FC' || :
#!/bin/bash
# scripts/format-check.sh -- the house style (@TOOL@, @CFG@) on the C/C++ code
# a change touches (generated by readiness-apply.sh; hand-edit freely).
# Usage: scripts/format-check.sh [--changed | --whole] [--staged | <rev>]
#   --changed  fail only when the formatter would change a line the diff
#              touches: a tree-wide reformat breaks merges from upstream
#   --whole    fail when the formatter would change any line of a changed file
#   Default here: --@MODE@ (@WHY@).
#   --staged   (default) the index against HEAD; <rev>: the working tree against it
# Renamed files are checked under their new name. Skips with a notice when
# @TOOL@ is not installed. Exit 0 clean, 1 drift, 2 usage or an unknown <rev>.
set -u
cd "$(git rev-parse --show-toplevel)" || exit 1
tool=@TOOL@; cfg='@CFG@'; mode=@MODE@; against=--staged
for a in "$@"; do
    case "$a" in
        (--changed) mode=changed ;;
        (--whole) mode=whole ;;
        (--staged) against=--staged ;;
        (-*) echo "format-check: unknown flag: $a" >&2; exit 2 ;;
        (*) against="$a" ;;
    esac
done
if [ "$against" != "--staged" ] && ! git rev-parse -q --verify "$against^{commit}" >/dev/null; then
    echo "format-check: unknown revision: $against" >&2; exit 2
fi
command -v "$tool" >/dev/null 2>&1 || { echo "format-check: $tool absent -- style check skipped"; exit 0; }
if [ "$against" = "--staged" ]; then diffargs="--cached"; else diffargs="$against"; fi
t=$(mktemp -d "${TMPDIR:-/tmp}/format-check.XXXXXX") || exit 1
trap 'rm -rf "${t:?}"' EXIT
# plain, machine-readable diffs whatever the user's git config says
gd() { git -c color.ui=never -c core.quotePath=false diff --no-color --no-ext-diff --no-textconv -M "$@"; }
gd $diffargs -z --name-status --diff-filter=ACMR > "$t/list" || { echo "format-check: git diff failed" >&2; exit 2; }
rc=0; n=0
while IFS= read -r -d '' st; do
    old=""
    case "$st" in (R*) IFS= read -r -d '' old ;; esac
    IFS= read -r -d '' f || break
    printf '%s\n' "$f" | grep -qE -e '@RE@' || continue
    n=$((n + 1))
    if [ "$against" = "--staged" ]; then git cat-file blob ":$f" > "$t/orig" || continue; else cp -- "$f" "$t/orig" || continue; fi
    if ! @FMT@ > "$t/fmt" 2>/dev/null; then echo "format-check: $tool failed on $f" >&2; rc=1; continue; fi
    # the lines of the original the formatter would change (left side of a normal diff)
    diff -- "$t/orig" "$t/fmt" | sed -n 's/^\([0-9][0-9]*\)\(,\([0-9][0-9]*\)\)\{0,1\}[acd].*/\1 \3/p' > "$t/drift"
    [ -s "$t/drift" ] || continue
    if [ "$mode" = "whole" ]; then echo "format-check: $f does not follow $cfg" >&2; rc=1; continue; fi
    # the lines this change touches (new side of a zero-context diff; a rename
    # diffs against its old path, so only the edited lines count)
    if [ -n "$old" ]; then gd $diffargs -U0 -- "$old" "$f" > "$t/patch"; else gd $diffargs -U0 -- "$f" > "$t/patch"; fi
    sed -n 's/^@@ -[0-9,]* +\([0-9][0-9]*\)\(,\([0-9][0-9]*\)\)\{0,1\} @@.*/\1 \3/p' "$t/patch" > "$t/touched"
    hit=$(awk 'FILENAME == ARGV[1] { if ($2 == "0") next; s[++n] = $1; e[n] = ($2 == "" ? $1 : $1 + $2 - 1); next }
               { a = $1; b = ($2 == "" ? $1 : $2); for (i = 1; i <= n; i++) if (a <= e[i] && b >= s[i]) { print a; exit } }' "$t/touched" "$t/drift")
    [ -n "$hit" ] && { echo "format-check: $f:$hit -- a changed line does not follow $cfg" >&2; rc=1; }
done < "$t/list"
[ "$n" -gt 0 ] || { echo "format-check: no changed C/C++ files"; exit 0; }
[ "$rc" -eq 0 ] && echo "format-check: ok (--$mode, $n file(s))"
exit $rc
FC
    _fc=${_fc%$'\n'}   # (the read keeps the body's last newline, which $( ) dropped)
    _fc=$(_ra_subst "$_fc" @TOOL@ "$style_tool"); _fc=$(_ra_subst "$_fc" @CFG@ "$style_cfg"); _fc=$(_ra_subst "$_fc" @MODE@ "$_fc_mode")
    _fc=$(_ra_subst "$_fc" @WHY@ "$_fc_why"); _fc=$(_ra_subst "$_fc" @RE@ "$_fc_re"); _fc=$(_ra_subst "$_fc" @FMT@ "$_fc_fmt")
    printf '%s\n' "$_fc"
}
# _ra_shape_rules -- repo-shape facts for path-scoped .claude/rules/ stubs
# `<topic> <path-or-glob>` lines (the caller keeps eight a topic),
# from the counted (not vendored, not generated) source files
_ra_shape_rules() {
    _sr_re=$(for _sr_s in $(devloop_stack_prof "" order) shell c cpp; do devloop_stack_prof "$_sr_s" exts; done | tr ' ' '\n' | grep . | tr '\n' '|' | sed 's/|$//')
    # product code only: not tests, not dot-directories (.claude, .github, ...),
    # and only plain path characters -- the paths land in YAML front matter
    devloop_stack_files "$repo_root" | grep -E "\\.($_sr_re)\$" | grep -vE '(^|/)(\.[^/]+|tests?|spec|testdata|fixtures)/' \
        | grep -E '^[A-Za-z0-9._/+-]+$' > "$_ra_tmp/shape-src"
    # serialization tables: a savegame/serialize/marshal path component
    grep -iE '(^|/)[^/]*(savegame|serializ|marshal)[^/]*(/|$)' "$_ra_tmp/shape-src" \
        | awk '{ n = split($0, p, "/"); g = ""; for (i = 1; i < n; i++) { g = g (i > 1 ? "/" : "") p[i]; if (tolower(p[i]) ~ /savegame|serializ|marshal/) { print "serialization " g "/** " g "/**"; next } } print "serialization " $0 " " $0 }' \
        | awk '!seen[$0]++' | head -40
    # ABI headers: an *_API_VERSION / *_ABI_VERSION define
    grep -E '\.(h|hh|hpp|hxx)$' "$_ra_tmp/shape-src" | while IFS= read -r _sr_f; do
        grep -qE -e '^[[:space:]]*#[[:space:]]*define[[:space:]]+[A-Z0-9_]*(API|ABI)_VERSION[[:space:]]' -- "$_sr_f" 2>/dev/null && printf 'abi %s %s\n' "$_sr_f" "$_sr_f"
    done | head -40
    # parsers of untrusted input, by name
    awk '{ b = $0; sub(/.*\//, "", b); b = tolower(b) } b ~ /(parse|parser|loader|download|decode|unpack|inflate|deserial)/ { print "untrusted-input " $0 " " $0 }' "$_ra_tmp/shape-src" | head -40
    # near-duplicate platform files: the same directory and name but for the
    # version of a library in it (sdl2.c / sdl3.c, glimp_sdl2.c / glimp_sdl3.c --
    # not boss3.c / boss31.c), or the same path under two platform directories.
    # Printed grouped (the third field), version twins first, so a cap keeps pairs whole.
    awk '{ d = $0; b = $0; sub(/\/[^\/]*$/, "", d); if (d == $0) d = "."; sub(/.*\//, "", b)
           k = tolower(b); r = ""
           while (match(k, /(sdl|gtk|qt|gles|gl|python|py|lua|ssl|api)[0-9]+/)) {
               t = substr(k, RSTART, RLENGTH); sub(/[0-9]+$/, "", t); r = r substr(k, 1, RSTART - 1) t "#"; k = substr(k, RSTART + RLENGTH) }
           k = r k
           if (k != tolower(b)) { key = "1:" d "/" k; m[key] = m[key] " " $0; c[key]++ }
           q = $0; if (gsub(/(^|\/)(unix|linux|posix|windows|win32|win|darwin|macos|osx|android|ios)\//, "/*/", q)) { key = "2:" q; m[key] = m[key] " " $0; c[key]++ } }
         END { for (key in c) if (c[key] > 1) { n = split(m[key], f, " "); for (i = 1; i <= n; i++) print key, f[i] } }' "$_ra_tmp/shape-src" \
        | LC_ALL=C sort -u | awk '!seen[$2]++ { print "platform-twins " $2 " " $1 }' | head -40
}
# _ra_rule_uncovered <paths> -- the paths no existing rule's paths: globs
# already match (case-pattern match: * spans directories), one per line
_ra_rule_uncovered() {
    # globs read line by line: an unquoted word list would expand them
    for _rc_f in .claude/rules/*.md; do
        [ -f "$_rc_f" ] || continue
        awk 'NR == 1 && $0 != "---" { exit } NR > 1 && $0 == "---" { exit } /^[[:space:]]*-[[:space:]]/ { g = $0; sub(/^[[:space:]]*-[[:space:]]*/, "", g); gsub(/["'"'"']/, "", g); print g }' "$_rc_f"
    done > "$_ra_tmp/rule-globs"
    printf '%s\n' "$1" | tr ' ' '\n' | grep . | while IFS= read -r _rc_p; do
        _rc_hit=""
        while IFS= read -r _rc_g; do
            # shellcheck disable=SC2254 # the glob is the pattern
            case "$_rc_p" in ($_rc_g) _rc_hit=1; break ;; esac
        done < "$_ra_tmp/rule-globs"
        [ -n "$_rc_hit" ] || printf '%s\n' "$_rc_p"
    done
}
# _ra_content_rule <topic> <paths> -- one .claude/rules/<topic>.md stub
_ra_content_rule() {
    case "$1" in
        (serialization) _cr_h="Serialization tables"; _cr_what="map in-memory state to a stored format (savegames, serialized tables)"
            _cr_rule="Adding, renaming or removing a stored field, function or table entry changes what existing files load: keep the format compatible, or bump its version and say so in the pull request." ;;
        (abi) _cr_h="Interface headers"; _cr_what="declare an interface other binaries build against (an \`*_API_VERSION\` / \`*_ABI_VERSION\` define)"
            _cr_rule="Change a struct, a function signature or the version define here only with a card that asks for it: third-party modules break silently." ;;
        (untrusted-input) _cr_h="Parsers of untrusted input"; _cr_what="read input that arrives from outside (network messages, downloads, asset files)"
            _cr_rule="Treat every length, index, count and path as hostile: bounds-check before use, reject \`..\` in paths, and add a malformed-input case for each fix." ;;
        (platform-twins) _cr_h="Near-duplicate platform files"; _cr_what="are near-duplicates for different platforms or library versions"
            _cr_rule="A change to one of them is made in its twin too, or the pull request says why not." ;;
    esac
    _cr_paths=$(printf '%s\n' "$2" | tr ' ' '\n' | grep . | awk '{ printf "  - \"%s\"\n", $0 }')
    printf '%s\n' "---
paths:
$_cr_paths
---
# $_cr_h

A stub generated by \`readiness-apply.sh\` from the shape of the tree: these paths
$_cr_what. Replace it with the rule this repository actually holds, or delete it.

- $_cr_rule"
}
# the docs map: every top-level directory and root file, every docs/*.md linked
_ra_describe_dir() {
    case "$1" in
        (docs) printf 'documentation: this map, decisions, plans' ;;
        (scripts) printf 'repo-owned scripts (`setup.sh` checks the toolchain and, with `--hooks`, wires the hooks; `readiness.sh` runs the gate)' ;;
        (tests) printf 'the gate and the repo invariants' ;;
        (src|lib|app|Sources) printf 'the product code' ;;
        (.github) printf 'workflows, the PR template, CODEOWNERS' ;;
        (.githooks) printf 'commit-time hooks (wired by `scripts/setup.sh --hooks`)' ;;
        (.claude) printf 'Claude Code settings, maxine-agents config, memory' ;;
        (.devcontainer) printf 'the reproducible development container' ;;
        (plugins) printf 'plugins shipped by this repository' ;;
        (*) _dd_h=""; [ -f "$1/README.md" ] && _dd_h=$(grep -m1 '^# ' "$1/README.md" | sed 's/^# //'); printf '%s' "$_dd_h" ;;
    esac
}
# _ra_make_verbs -- the verbs a pre-existing Makefile has an explicit rule for
# Read statically -- `make` is never run, since even `make -n`
# executes $(shell ...) and `+` recipes from the repo; a file or directory
# named after a verb is not a rule. One this run writes has all of them.
_ra_make_verbs() {
    _mv_all="test lint setup readiness pre-pr"; [ -n "$lint_cmd" ] || _mv_all="test setup readiness pre-pr"
    if [ "${makefile_ours:-false}" = "true" ]; then printf '%s' "$_mv_all"; return 0; fi
    _mv_mk=""
    for _mv_f in GNUmakefile makefile Makefile; do [ -f "$_mv_f" ] && { _mv_mk="$_mv_f"; break; }; done
    [ -n "$_mv_mk" ] || return 0
    _mv_out=""
    for _mv in $_mv_all; do
        # `verb:` / `a verb b:` at line start, not `verb :=` / `verb ::=`
        grep -qE "^([^#:=[:space:]][^#:=]*[[:space:]])?$_mv([[:space:]][^#:=]*)?[[:space:]]*:([^=]|\$)" "$_mv_mk" 2>/dev/null \
            && _mv_out="${_mv_out:+$_mv_out }$_mv"
    done
    printf '%s' "$_mv_out"
}
# _ra_verbs_prose <verbs> -- "`make a`, `make b` and `make c`"
_ra_verbs_prose() {
    printf '%s' "$1" | tr ' ' '\n' | grep . | awk '{ v[++n] = "`make " $0 "`" } END { for (i = 1; i <= n; i++) printf "%s%s", (i == 1 ? "" : (i == n ? " and " : ", ")), v[i] }'
}
# _ra_verbs_line <verbs> -- "... is the verb" / "... are the verbs"
_ra_verbs_line() {
    case "$1" in (*" "*) printf '%s are the verbs' "$(_ra_verbs_prose "$1")" ;; (*) printf '%s is the verb' "$(_ra_verbs_prose "$1")" ;; esac
}
_ra_describe_file() {
    case "$1" in
        (CLAUDE.md) printf 'instructions for Claude Code (`AGENTS.md` mirrors it for other agents)' ;;
        (AGENTS.md) printf 'the cross-tool instruction file (a symlink to `CLAUDE.md`)' ;;
        (README.md) printf 'the front door' ;;
        (CHANGELOG.md) printf 'user-visible change, newest first' ;;
        (Makefile) _df_v=$(_ra_make_verbs); if [ -n "$_df_v" ]; then printf 'the verbs: %s' "$(_ra_verbs_prose "$_df_v" | sed 's/ and /, /')"; else printf 'the build'; fi ;;
        (LICENSE|LICENSE.md|LICENSE.txt) printf 'the license' ;;
        (.gitignore) printf 'ignored paths, including agent worktrees and machine state' ;;
        (.worktreeinclude) printf 'gitignored files copied into every agent worktree' ;;
        (.gitleaks.toml) printf 'secret-scanning rules' ;;
        (.shellcheckrc|ruff.toml|.swiftlint.yml|.golangci.yml|rustfmt.toml|.rubocop.yml|.editorconfig|.clang-tidy) printf 'linter configuration' ;;
        (*) printf '' ;;
    esac
}
_ra_content_docs_map() {
    _dm_top=""; _dm_files=""; _dm_docs=""
    for _dm_d in $(find . -maxdepth 1 -mindepth 1 -type d ! -name .git 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort); do
        _dm_n=$(find "$_dm_d" -type f 2>/dev/null | grep -c .)
        _dm_desc=$(_ra_describe_dir "$_dm_d")
        _dm_top="$_dm_top- \`$_dm_d/\` -- $_dm_n file(s)${_dm_desc:+ -- $_dm_desc}
"
    done
    for _dm_f in $(find . -maxdepth 1 -mindepth 1 \( -type f -o -type l \) 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort); do
        _dm_desc=$(_ra_describe_file "$_dm_f")
        _dm_files="$_dm_files- \`$_dm_f\`${_dm_desc:+ -- $_dm_desc}
"
    done
    for _dm_md in $(find docs -name '*.md' 2>/dev/null | sed 's|^docs/||' | grep -v '^README\.md$' | LC_ALL=C sort); do
        _dm_h=$(grep -m1 '^# ' "docs/$_dm_md" 2>/dev/null | sed 's/^# //')
        [ -n "$_dm_h" ] || _dm_h="$_dm_md"
        _dm_docs="$_dm_docs- [$_dm_md]($_dm_md) -- $_dm_h
"
    done
    # entries this run adds under docs/ that do not exist yet
    _ra_will_exist docs/decisions/0001-adopt-agentic-loop.md && [ ! -f docs/decisions/0001-adopt-agentic-loop.md ] && _dm_docs="$_dm_docs- [decisions/0001-adopt-agentic-loop.md](decisions/0001-adopt-agentic-loop.md) -- 1. Adopt the agentic loop and hold the readiness floor
"
    _ra_will_exist docs/plans/agentic-readiness.md && [ ! -f docs/plans/agentic-readiness.md ] && _dm_docs="$_dm_docs- [plans/agentic-readiness.md](plans/agentic-readiness.md) -- Agentic readiness plan
"
    _ra_will_exist docs/lessons.md && [ ! -f docs/lessons.md ] && _dm_docs="$_dm_docs- [lessons.md](lessons.md) -- Lessons
"
    printf '%s\n' "# $repo_name -- repository map

What lives where, so a session starts from this page instead of re-exploring the tree.
Generated by \`readiness-apply.sh\` ($today); re-run it after adding a directory and hand-edit
the descriptions freely.

## Top level

${_dm_top}
## Root files

${_dm_files}${_dm_docs:+
## docs/

$_dm_docs}"
}
_ra_content_section() {
    _sc_single="Run a single test with \`$single_cmd\` while iterating"
    # C/C++: the one target or test comes from the build file
    if [ -n "$c_tests" ]; then
        _sc_single="Run a single test with \`$single_cmd\` while iterating (the tests in \`$c_file\`: $(_ra_ticks "$c_tests"))"
    elif [ -n "$c_targets" ]; then
        _sc_single="Run a single check while iterating: build only the target you touched, e.g. \`$single_cmd\` (the targets in \`$c_file\`: $(_ra_ticks "$c_targets"))"
    fi
    if [ -n "$single_cmd" ]; then
        _sc_gate="- **Gate:** run \`${gate_cmd:-<the test command>}\` before you say you are done. $_sc_single; the whole suite before a pull request."
    else
        # C/C++ with no target or test in the build file: no invented command (B3 is manual)
        _sc_gate="- **Gate:** run \`${gate_cmd:-<the test command>}\` before you say you are done; the whole suite before a pull request."
    fi
    _sc_lines="$_sc_gate
- **Compaction:** when compacting, always preserve the list of modified files, the gate command and any open failures.
- **GitHub CLI:** issues and pull requests go through \`gh issue list\` and \`gh pr create\`, never the web UI; commit on a branch, never directly on main.
- **Boundaries:** never skip the gate, never weaken a test to make it pass, do not commit secrets."
    _sc_map=""
    _ra_will_exist docs/README.md && _sc_map="\`docs/README.md\` says what lives where (the repo structure)"
    _ra_will_exist docs/decisions/0001-adopt-agentic-loop.md && _sc_map="${_sc_map:+$_sc_map; }decisions live in \`docs/decisions/\`"
    _ra_will_exist docs/plans/agentic-readiness.md && _sc_map="${_sc_map:+$_sc_map; }the readiness plan is \`docs/plans/agentic-readiness.md\`"
    [ -n "$_sc_map" ] && _sc_lines="$_sc_lines
- **Repo map:** $_sc_map."
    _sc_tools=""
    _ra_will_exist scripts/setup.sh && _sc_tools="\`scripts/setup.sh\` checks the toolchain (\`--hooks\` wires \`.githooks/\` through core.hooksPath, shared by every worktree)"
    _ra_will_exist "$lint_file" && _sc_tools="${_sc_tools:+$_sc_tools; }the style and lint conventions live in \`$lint_file\`"
    if _ra_will_exist Makefile; then
        _sc_v=$(_ra_make_verbs)
        [ -n "$_sc_v" ] && _sc_tools="${_sc_tools:+$_sc_tools; }$(_ra_verbs_line "$_sc_v")"
    fi
    [ -n "$_sc_tools" ] && _sc_lines="$_sc_lines
- **Setup and style:** $_sc_tools."
    # C/C++: the build's own warnings-as-errors and sanitizer
    # switches, and the house formatter -- only what the tree has
    _sc_build=""
    case "$c_werror" in
        ('') ;;
        (always) _sc_build="warnings are errors in every build (\`-Werror\` in \`$c_file\`)" ;;
        (*) _sc_build="\`$(_ra_build_cmd "$c_werror")\` builds with warnings as errors" ;;
    esac
    case "$c_sanitize" in
        (''|always) ;;
        (*) _sc_build="${_sc_build:+$_sc_build; }\`$(_ra_build_cmd "$c_sanitize")\` builds with a sanitizer" ;;
    esac
    [ -n "$_sc_build" ] && _sc_lines="$_sc_lines
- **Build checks:** $_sc_build -- run them before a pull request that touches C/C++ code."
    if [ -n "$style_cfg" ]; then
        _sc_style="the house style is \`$style_cfg\` ($style_tool)"
        if [ "$legacy_fmt" = "true" ]; then
            _sc_style="$_sc_style; format only the lines you change, never the whole tree: a tree-wide reformat breaks merges from upstream"
            [ "$style_tool" = "clang-format" ] && _sc_style="$_sc_style (\`git clang-format\` formats just those)"
        fi
        _ra_will_exist scripts/format-check.sh && _sc_style="$_sc_style; \`scripts/format-check.sh\` checks the changed code against it"
        _sc_lines="$_sc_lines
- **Style:** $_sc_style."
    fi
    _ra_will_exist scripts/readiness.sh && _sc_lines="$_sc_lines
- **Readiness floor:** \`readiness.floor\` in \`.claude/maxine-agents.json\` gates CI and the pre-commit hook; run \`scripts/readiness.sh --gate --brief\` before a pull request."
    printf '%s\n' "<!-- maxine-agents:readiness -->
## Agentic readiness

Appended by readiness-apply (\`/maxine-agents:adopt\`, Step 3b); the marker comments keep a re-run from appending it twice. Safe to edit.

$_sc_lines
<!-- /maxine-agents:readiness -->"
}
_ra_content_plan() {
    _pl_closed=""; _pl_open=""
    for _pl_id in $closed_ids; do _pl_closed="$_pl_closed- [x] $_pl_id -- $(_ra_artifact_of "$_pl_id")
"; done
    for _pl_id in $manual_list; do _pl_open="$_pl_open- [ ] $_pl_id -- $(printf '%s' "$manual_text" | sed -n "s/^## $_pl_id -- //p" | head -1)
"; done
    _pl_next="hold the floor: \`scripts/readiness.sh --gate --brief\`"
    _pl_first=$(printf '%s' "$manual_list" | tr ' ' '\n' | grep -vE '^(D7|TOOL-.*)$' | grep . | head -1)   # D7 (a mod) is optional and no file can close it: never the "Next"
    [ -n "$_pl_first" ] && _pl_next="close $_pl_first ($(printf '%s' "$manual_text" | sed -n "s/^## $_pl_first -- //p" | head -1))"
    printf '%s\n' "# Agentic readiness plan

Generated by \`readiness-apply.sh\` on $today: score before ${score_before:-unknown}, after
${score_after:-(re-scan after --apply)} (rubric ${rubric:-unknown}). Re-run \`scripts/readiness.sh --brief\` for the
current numbers; edit this plan freely -- it is the durable state a session re-reads.

## Closed by this run

${_pl_closed:-- (nothing: every closable criterion was already met)
}${_pl_open:+
## Still open

$_pl_open}
Next: $_pl_next"
}
_ra_artifact_of() {
    case "$1" in
        (A1) printf 'CLAUDE.md grown from the readiness section' ;;
        (A5) printf '`AGENTS.md` (symlink to `CLAUDE.md`)' ;;
        (A6|B2|B3|D4) printf 'the readiness section in `CLAUDE.md`' ;;
        (B4) printf '`%s`' "$lint_file" ;;
        (B5) printf 'the `test` job in `.github/workflows/agentic-guards.yml`' ;;
        (B6) printf '`tests/check-shellcheck.sh` (or `-D warnings` in the guards workflow)' ;;
        (B7) printf '`tests/check-readiness-invariants.sh`' ;;
        (B8) printf '`timeout-minutes` on every guards job' ;;
        (C4) printf 'permissions allow/deny in `.claude/settings.json`' ;;
        (C5) printf '`.devcontainer/devcontainer.json`' ;;
        (C7) printf 'the plugin pin in `.claude/settings.json`' ;;
        (C8) printf '`.gitleaks.toml` + the `secret-scan` job' ;;
        (D3) printf '`scripts/setup.sh` and `scripts/readiness.sh`' ;;
        (D5) printf '`Makefile`' ;;
        (E1) printf 'this plan' ;;
        (E2) printf 'the kanban keys in `.claude/maxine-agents.json`' ;;
        (E3) printf '`docs/decisions/0001-adopt-agentic-loop.md`' ;;
        (E4) printf '`.claude/memory/MEMORY.md`' ;;
        (E5) printf '`docs/README.md`' ;;
        (F1) printf 'worktree and local-file lines in `.gitignore`' ;;
        (F2) printf '`.worktreeinclude`' ;;
        (G2) printf '`.github/pull_request_template.md`' ;;
        (G3) printf '`.githooks/pre-commit` (wired by `scripts/setup.sh --hooks`)' ;;
        (G4) printf '`.github/CODEOWNERS`' ;;
        (G5) printf '`CHANGELOG.md`' ;;
        (H1) printf '`docs/lessons.md`' ;;
        (H2) printf 'the `docs-check` job in `.github/workflows/agentic-guards.yml`' ;;
        (*) printf 'the pinned plugin' ;;
    esac
}

# =============================================================================
# Closers, in family order. `closed_ids` collects the ids this run closes
# (written or already present), for the plan file.
# =============================================================================
closed_ids=""
_ra_close() { closed_ids="$closed_ids $1"; }

echo "-- findings closed by the pin --"
for id in A4 A8 C1 C2 C3 C6 D2; do
    _ra_selected "$id" || continue
    if [ -n "$pin_waived" ]; then
        _ra_manual "$id" "install the $pin_name plugin at user scope on this machine -- $pin_waived, so this repo carries no pin" ""
    elif [ -n "$pin" ]; then
        _ra_manual "$id" "the pin $pin did not resolve on this machine -- install the plugin" "claude plugin install $pin"
    else
        _ra_manual "$id" "no plugin pin: pass --pin NAME@MARKETPLACE (or install this plugin's marketplace) so its hooks and skills close $id" ""
    fi
done
for id in A4 A8 C1 C2 C3 C6 D2 H1 H2; do
    # a criterion the pinned scan does not report is closed by the pin --
    # only meaningful when the findings came from the scanner, not a file
    # a waived pin closes nothing unless the plugin is enabled at user scope here
    [ -n "$pin_waived" ] && [ "$user_scope_has" != "true" ] && continue
    [ -z "$tsv_file" ] && [ -n "$scan_pin" ] && ! _ra_open "$id" && _ra_pin "$id"
done

echo "-- A instructions --"
section_ids=""
for id in A6 B2 B3 D4; do _ra_selected "$id" && section_ids="$section_ids $id"; done
# a C/C++ build file that names no target or test leaves no single
# check to document -- B3 is a manual item, never a placeholder command
if [ -z "$single_cmd" ] && _ra_selected B3; then
    section_ids=$(printf '%s' "$section_ids" | sed 's/ B3//')
    _ra_manual B3 "${c_file:-the build file} names no target or test to run on its own -- add one (a Makefile rule, add_executable or add_test) and document it as the single check" ""
fi
if [ -n "$style_unsafe" ] && _ra_wanted B4; then
    _ra_manual B4 "a style config path holds characters a generated script cannot carry safely ($style_unsafe) -- rename it, or wire its formatter by hand" ""
fi
# the house formatter, checked on changed C/C++ code (changed lines
# only in legacy-code mode) -- for the pre-commit hook and the instructions
if [ -n "$style_tool" ] && _ra_wanted B4 && { _ra_selected G3 || [ -n "$section_ids" ] || _ra_selected A1; }; then
    _ra_put B4 scripts/format-check.sh "$(_ra_content_format_check)" x
fi
if _ra_selected A1; then
    if [ ! -f CLAUDE.md ] && [ ! -f .claude/CLAUDE.md ]; then
        _ra_put A1 CLAUDE.md "# $repo_name

$(_ra_content_section)"
        _ra_close A1; for id in $section_ids; do _ra_close "$id"; done; section_done=true
    fi
fi
if _ra_selected A5; then
    if [ -f CLAUDE.md ] || _ra_will_exist CLAUDE.md; then
        if [ -L AGENTS.md ] && [ "$(readlink AGENTS.md)" = "CLAUDE.md" ]; then
            n_unchanged=$((n_unchanged + 1)); unchanged_list="$unchanged_list AGENTS.md"; echo "  unchanged AGENTS.md (A5)"; _ra_close A5
        elif [ -e AGENTS.md ]; then
            _ra_manual A5 "AGENTS.md exists as a regular file -- bridge it: add a bare '@AGENTS.md' line to CLAUDE.md, or replace it with a symlink" "echo '@AGENTS.md' >> CLAUDE.md"
        elif [ "$mode" = "apply" ]; then
            if ln -s CLAUDE.md AGENTS.md 2>/dev/null; then
                n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list AGENTS.md"; echo "  wrote AGENTS.md (A5: symlink -> CLAUDE.md)"; _ra_close A5
            else
                _ra_manual A5 "symlinks are unavailable here -- create AGENTS.md by hand and bridge it" "cp CLAUDE.md AGENTS.md && echo '@AGENTS.md' >> CLAUDE.md"
            fi
        else
            n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list AGENTS.md"; echo "  would write AGENTS.md (A5: symlink -> CLAUDE.md)"; _ra_close A5
        fi
    else
        _ra_manual A5 "no CLAUDE.md to mirror -- run adopt-apply.sh --claude-md-only first (or let A1 grow one)" "$_ra_dir/adopt-apply.sh --claude-md-only"
    fi
fi

echo "-- B verification --"
if _ra_selected B4; then _ra_put B4 "$lint_file" "$(_ra_content_lintfile)"; _ra_close B4; fi
if _ra_selected B6; then
    case "$(_ra_prof b6)" in
        (check) _ra_put B6 tests/check-shellcheck.sh "$(_ra_content_check_shellcheck)" x; _ra_close B6 ;;
        (close) _ra_close B6 ;;   # the guards workflow env carries it (wf_env)
        (*)
            case "$stack" in
                (c|cpp) _ra_b6_c ;;
                (*) _ra_manual B6 "$(_ra_prof b6_what)" "$(_ra_prof b6_snippet)" ;;
            esac ;;
    esac
fi
if _ra_selected B7; then
    # the generated check holds the readiness floor; it checks readiness,
    # not the repo, so the scanner never credits it for B7 -- a rule is manual
    _ra_put B7 tests/check-readiness-invariants.sh "$(_ra_content_invariants)" x
    _ra_manual B7 "encode one structural rule from CLAUDE.md as tests/check-<rule>.sh and run it from the gate (generated checks do not count)" ""
fi
if _ra_selected B5 || _ra_selected B8 || _ra_selected C8 || _ra_selected H2; then
    _ra_put GUARDS .github/workflows/agentic-guards.yml "$(_ra_content_workflow)"
    for id in B5 B8 C8 H2; do _ra_selected "$id" && _ra_close "$id"; done
fi

echo "-- C enforcement --"
if _ra_selected C8; then _ra_put C8 .gitleaks.toml "$(_ra_content_gitleaks)"; fi
if _ra_selected C5; then _ra_put C5 .devcontainer/devcontainer.json "$(_ra_content_devcontainer)"; _ra_close C5; fi
# .claude/settings.json: create, or merge (jq: full; no jq: absent keys only)
settings_frag=""
if _ra_selected C4 || _ra_selected C7; then
    # only verbs that will exist -- the make verbs a pre-existing
    # Makefile has a rule for (read statically), all of them when this run
    # writes the Makefile; scripts/readiness.sh when this run writes it
    if [ -f Makefile ] || [ -f makefile ] || [ -f GNUmakefile ]; then _sf_verbs=" $(_ra_make_verbs) "
    elif _ra_selected D5; then _sf_verbs=" test readiness "
    else _sf_verbs=" "
    fi
    _sf_make=""
    case "$_sf_verbs" in (*" test "*) _sf_make="$_sf_make, \"Bash(make test*)\"" ;; esac
    case "$_sf_verbs" in (*" readiness "*) _sf_make="$_sf_make, \"Bash(make readiness*)\"" ;; esac
    _sf_rd=""
    { [ -e scripts/readiness.sh ] || _ra_selected D3 || _ra_selected B7 || _ra_selected G3 || _ra_selected D5; } && _sf_rd=", \"Bash(scripts/readiness.sh*)\""
    _sf_allow="[\"Bash(git status*)\", \"Bash(git diff*)\", \"Bash(git log*)\", \"Bash(git show*)\", \"Bash(git branch)\"${gate_tok:+, \"Bash($gate_tok*)\"}$_sf_make$_sf_rd]"
    _sf_deny='["Bash(git push --force)", "Bash(git push --force *)", "Bash(git push * --force)", "Bash(git push * --force *)", "Bash(git push -f)", "Bash(git push -f *)", "Bash(git push * -f)", "Bash(git commit --no-verify)", "Bash(git commit --no-verify *)", "Bash(git commit * --no-verify)", "Bash(git commit * --no-verify *)", "Bash(git push * --no-verify*)", "Bash(git reset --hard*)", "Bash(git clean *)", "Bash(git branch -D *)", "Bash(rm -rf /)", "Bash(rm -rf ~)", "Bash(rm -rf ~/*)", "Bash(rm -rf .)", "Bash(rm -rf .git*)"]'
    _sf_parts=""
    _ra_selected C4 && _sf_parts="  \"permissions\": {
    \"allow\": $_sf_allow,
    \"deny\": $_sf_deny
  }"
    if _ra_selected C7; then
        if [ -n "$pin_waived" ]; then
            echo "  waived C7: $pin_waived -- no pin is written into a repo that is not private; enable $pin_name at user scope"
        elif [ -n "$pin" ]; then
            _sf_pin="  \"enabledPlugins\": { \"$pin\": true }"
            [ -n "$pin_mp_repo" ] && _sf_pin="$_sf_pin,
  \"extraKnownMarketplaces\": { \"$pin_mp\": { \"source\": { \"source\": \"github\", \"repo\": \"$pin_mp_repo\" } } }"
            _sf_parts="${_sf_parts:+$_sf_parts,
}$_sf_pin"
        else
            _ra_manual C7 "no plugin id to pin -- pass --pin NAME@MARKETPLACE" '"enabledPlugins": { "<name>@<marketplace>": true }'
        fi
    fi
    if [ -n "$_sf_parts" ]; then
        settings_frag="{
$_sf_parts
}"
        if [ ! -f .claude/settings.json ]; then
            _ra_put SETTINGS .claude/settings.json "$settings_frag"
            _ra_selected C4 && _ra_close C4; _ra_selected C7 && [ -n "$pin" ] && _ra_close C7
        else
            merged=""; merged_how=""
# devloop-jq-fastpath: BEGIN -- tests/check-no-system-jq.sh allow-lists the
# bare jq call below. jq is the only tool here that can merge arrays and
# nested objects into a hand-formatted settings file; without it the merge
# degrades to append-when-absent through lib/json-merge.sh (below), and
# existing lists are reported as manual items -- never silently rewritten.
            if command -v jq >/dev/null 2>&1; then
                printf '%s\n' "$settings_frag" > "$_ra_tmp/frag.json"
                merged=$(jq --slurpfile f "$_ra_tmp/frag.json" '
                    ($f[0]) as $frag
                    | (if $frag.permissions then
                         .permissions.allow = (((.permissions // {}).allow // []) + ($frag.permissions.allow // []) | unique)
                         | .permissions.deny = (((.permissions // {}).deny // []) + ($frag.permissions.deny // []) | unique)
                       else . end)
                    | (if $frag.enabledPlugins then .enabledPlugins = (($frag.enabledPlugins) + (.enabledPlugins // {})) else . end)
                    | (if $frag.extraKnownMarketplaces then .extraKnownMarketplaces = (($frag.extraKnownMarketplaces) + (.extraKnownMarketplaces // {})) else . end)
                ' .claude/settings.json 2>/dev/null) && merged_how="jq"
                if [ "$merged_how" = "jq" ] && [ "$(jq -S . .claude/settings.json 2>/dev/null)" = "$(printf '%s' "$merged" | jq -S . 2>/dev/null)" ]; then
                    merged_how="same"
                fi
            fi
# devloop-jq-fastpath: END
            case "$merged_how" in
                (same)
                    n_unchanged=$((n_unchanged + 1)); unchanged_list="$unchanged_list .claude/settings.json"
                    echo "  unchanged .claude/settings.json (C4/C7 already present)"
                    _ra_selected C4 && _ra_close C4; _ra_selected C7 && [ -n "$pin" ] && _ra_close C7 ;;
                (jq)
                    if [ "$mode" = "apply" ]; then
                        printf '%s\n' "$merged" > .claude/settings.json
                        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .claude/settings.json"; echo "  wrote .claude/settings.json (merged with jq)"
                    else
                        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .claude/settings.json"; echo "  would write .claude/settings.json (merged with jq)"
                        echo "-- .claude/settings.json (would merge) --"
                        printf '%s\n' "$merged" > "$_ra_tmp/merged.json"; diff -u .claude/settings.json "$_ra_tmp/merged.json" | head -40 || true
                    fi
                    _ra_selected C4 && _ra_close C4; _ra_selected C7 && [ -n "$pin" ] && _ra_close C7 ;;
                (*)
                    # no jq: append absent depth-2 leaves; an existing leaf is a manual item
                    MAXINE_AGENTS_JSON=$(cat .claude/settings.json)
                    changed=false
                    if _ra_selected C4; then
                        if devloop_json_set permissions.allow "$_sf_allow" keep; then changed=true; else _ra_manual C4 "permissions.allow exists and jq is absent -- add the read-only rules by hand" "$_sf_allow"; fi
                        if devloop_json_set permissions.deny "$_sf_deny" keep; then changed=true; else _ra_manual C4 "permissions.deny exists and jq is absent -- add the destructive-command rules by hand" "$_sf_deny"; fi
                    fi
                    if _ra_selected C7 && [ -n "$pin" ]; then
                        if devloop_json_set "enabledPlugins.$pin" true keep; then changed=true; else _ra_manual C7 "enabledPlugins exists without $pin and jq is absent -- add it by hand" "\"enabledPlugins\": { \"$pin\": true }"; fi
                        [ -n "$pin_mp_repo" ] && devloop_json_set "extraKnownMarketplaces.$pin_mp" "{ \"source\": { \"source\": \"github\", \"repo\": \"$pin_mp_repo\" } }" keep && changed=true
                    fi
                    if [ "$changed" = "true" ]; then
                        if [ "$mode" = "apply" ]; then
                            printf '%s\n' "$MAXINE_AGENTS_JSON" > .claude/settings.json
                            n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .claude/settings.json"; echo "  wrote .claude/settings.json (absent keys appended; no jq)"
                        else
                            n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .claude/settings.json"; echo "  would write .claude/settings.json (absent keys appended; no jq)"
                            printf '%s\n' "$MAXINE_AGENTS_JSON" > "$_ra_tmp/merged.json"; diff -u .claude/settings.json "$_ra_tmp/merged.json" | head -40 || true
                        fi
                        _ra_selected C4 && _ra_close C4; _ra_selected C7 && [ -n "$pin" ] && _ra_close C7
                    fi ;;
            esac
        fi
    fi
fi

echo "-- D tooling --"
if _ra_selected D3; then
    _ra_put D3 scripts/setup.sh "$(_ra_content_setup)" x; _ra_close D3
fi
if _ra_selected D3 || _ra_selected B7 || _ra_selected G3 || _ra_selected D5; then
    _ra_put D3 scripts/readiness.sh "$(_ra_content_readiness_sh)" x
fi
if _ra_selected D5; then
    if [ -f Makefile ]; then
        _ra_manual D5 "Makefile exists -- add the missing verbs (only the targets it has are documented)" "$(_ra_content_makefile | sed -n '/^\.PHONY/,$p')"
    else
        _ra_put D5 Makefile "$(_ra_content_makefile)"; _ra_close D5
        case " $wrote_list " in (*" Makefile "*) makefile_ours=true ;; esac
    fi
fi

echo "-- E durable state --"
if _ra_selected E2; then
    if [ -f .claude/maxine-agents.json ]; then
        MAXINE_AGENTS_JSON=$(cat .claude/maxine-agents.json)
        _e2_changed=false
        if [ -n "$origin_slug" ] && printf '%s' "$(git remote get-url origin 2>/dev/null)" | grep -q 'github\.com'; then
            devloop_json_set kanban.source '"issues"' keep && _e2_changed=true
            devloop_json_set kanban.repo "\"$origin_slug\"" keep && _e2_changed=true
        else
            devloop_json_set kanban.source '"files"' keep && _e2_changed=true
            _ra_put E2 kanban/backlog/.keep ""
        fi
        if [ "$_e2_changed" = "true" ]; then
            if [ "$mode" = "apply" ]; then printf '%s\n' "$MAXINE_AGENTS_JSON" > .claude/maxine-agents.json; echo "  wrote .claude/maxine-agents.json (E2: kanban keys)"; else echo "  would write .claude/maxine-agents.json (E2: kanban keys)"; fi
            n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .claude/maxine-agents.json"
        fi
        _ra_close E2
    else
        _ra_manual E2 "no .claude/maxine-agents.json yet -- run adopt-apply.sh --intensity observe (or /maxine-agents:init) first, then re-run" "$_ra_dir/adopt-apply.sh --intensity observe"
    fi
fi
if _ra_selected E3; then _ra_put_doc E3 docs/decisions/0001-adopt-agentic-loop.md "$(_ra_content_adr)"; _ra_close E3; fi
if _ra_selected E4; then
    _ra_put_doc E4 .claude/memory/MEMORY.md "$(_ra_content_memory_index)"
    _ra_put_doc E4 .claude/memory/project_readiness_floor.md "$(_ra_content_memory_floor)"
    _ra_close E4
fi

echo "-- F isolation --"
if _ra_selected F1; then
    if [ "$mode" = "apply" ]; then
        devloop_ensure_gitignore "$repo_root" >/dev/null 2>&1 || true
        for line in '.claude/worktrees/' 'CLAUDE.local.md' '.claude/settings.local.json'; do
            grep -qxF "$line" .gitignore 2>/dev/null || printf '%s\n' "$line" >> .gitignore
        done
        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .gitignore"; echo "  wrote .gitignore (F1: worktree + local-file lines)"
    else
        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .gitignore"; echo "  would write .gitignore (F1: .claude/worktrees/, CLAUDE.local.md, .claude/settings.local.json + the tier-c patterns)"
    fi
    _ra_close F1
fi
if _ra_selected F2 || { _ra_selected F1 && [ ! -f .worktreeinclude ]; }; then
    _wi=$( { grep -E '^\.env|\.env\.|\.local\.json|secrets?\.' .gitignore 2>/dev/null; printf '.claude/settings.local.json\n'; } | LC_ALL=C sort -u)
    _ra_put_doc F2 .worktreeinclude "# .worktreeinclude -- gitignored files every agent worktree needs (generated by readiness-apply.sh).
$_wi"
    _ra_selected F2 && _ra_close F2
fi

echo "-- G collaboration --"
if _ra_selected G2; then _ra_put_doc G2 .github/pull_request_template.md "$(_ra_content_pr_template)"; _ra_close G2; fi
if _ra_selected G3; then
    _ra_put G3 .githooks/pre-commit "$(_ra_content_precommit)" x
    if [ -f scripts/setup.sh ] && ! grep -q 'core\.hooksPath' scripts/setup.sh; then
        _ra_manual G3 "scripts/setup.sh exists but does not wire the hooks -- add the core.hooksPath line" "git config core.hooksPath .githooks"
    else
        _ra_close G3
    fi
fi
if _ra_selected G4; then
    if [ -n "$origin_owner" ]; then
        _ra_put_doc G4 .github/CODEOWNERS "$(_ra_content_codeowners "$origin_owner")"; _ra_close G4
    else
        _ra_manual G4 "no origin remote to derive an owner from -- write .github/CODEOWNERS by hand" '* @<github-handle>'
    fi
fi
if _ra_selected G5; then
    _g5_log=$(ls CHANGELOG CHANGELOG.* CHANGES CHANGES.* HISTORY HISTORY.* NEWS NEWS.* 2>/dev/null | head -1)
    if [ -n "$_g5_log" ]; then
        # never a second changelog beside an existing one
        _ra_manual G5 "$_g5_log exists without an Unreleased section -- add one, or state its per-release policy in CLAUDE.md" '## [Unreleased]'
    else
        _ra_put G5 CHANGELOG.md "$(_ra_content_changelog)"; _ra_close G5
    fi
fi

echo "-- H self-improvement --"
if _ra_selected H1 && [ -z "$scan_pin" ]; then _ra_put_doc H1 docs/lessons.md "$(_ra_content_lessons)"; _ra_close H1; fi

# --- path-scoped rule stubs from the repo's shape (A4: a deferred
# instruction layer); one file per topic, never over an existing one
if _ra_wanted A4; then
    _ra_shape_rules > "$_ra_tmp/shape" 2>/dev/null
    for _rt in serialization abi untrusted-input platform-twins; do
        awk -v t="$_rt" '$1 == t { print $2, $3 }' "$_ra_tmp/shape" | head -40 > "$_ra_tmp/shape-$_rt"
        [ -s "$_ra_tmp/shape-$_rt" ] || continue
        if [ -e ".claude/rules/$_rt.md" ] || [ -L ".claude/rules/$_rt.md" ]; then
            # the repo's own file (or an earlier stub): kept, never compared
            n_unchanged=$((n_unchanged + 1)); unchanged_list="$unchanged_list .claude/rules/$_rt.md"
            echo "  kept .claude/rules/$_rt.md (A4: the file exists; a rule is never compared or regenerated)"
            continue
        fi
        # a path an existing rule already scopes needs no second rule; then
        # whole groups (a twin pair is never split) up to eight paths
        _ra_rule_uncovered "$(cut -d' ' -f1 "$_ra_tmp/shape-$_rt" | tr '\n' ' ')" > "$_ra_tmp/shape-keep"
        _rp=$(awk 'FILENAME == ARGV[1] { k[$0] = 1; next } ($1 in k) { if (!($2 in g)) { if (n >= 8) exit; g[$2] = 1 } print $1; n++ }' "$_ra_tmp/shape-keep" "$_ra_tmp/shape-$_rt" | tr '\n' ' ')
        if [ -z "$(printf '%s' "$_rp" | tr -d ' ')" ]; then
            echo "  covered .claude/rules/$_rt.md (A4: the existing rules already scope these paths)"
            continue
        fi
        _ra_put A4 ".claude/rules/$_rt.md" "$(_ra_content_rule "$_rt" "$_rp")"
    done
fi

# --- a tool the generated files name that this machine lacks is a
# manual item (TOOL-<tool>) with its install line -- never installed. The
# primary's tools only for profiles with check_tools, and each secondary's
# staged-file linter when the hook is generated, so a single-stack repo of
# any other profile prints exactly what it did before.
_tl=""
if [ -n "$(_ra_prof check_tools)" ]; then
    { _ra_selected G3 || _ra_selected D5; } && _tl="$(_ra_prof check_tools)"
    [ -n "$section_ids" ] && case "$single_cmd" in
        (make\ *) _tl="$_tl make" ;; (cmake\ *) _tl="$_tl cmake" ;; (ctest\ *) _tl="$_tl ctest" ;; (meson\ *) _tl="$_tl meson" ;;
    esac
    _ra_will_exist scripts/format-check.sh && _tl="$_tl $style_tool"
fi
if _ra_selected G3; then
    for _ts in $stack_secondary; do _tl="$_tl $(devloop_stack_prof "$_ts" pc_tool)"; done
fi
for _t in $(printf '%s\n' $_tl | grep . | awk '!seen[$0]++'); do
    command -v "$_t" >/dev/null 2>&1 && continue
    _ra_manual "TOOL-$_t" "$_t is not installed on this machine -- the generated files name it; install it yourself (this script never installs)" "$(devloop_stack_prof "" "install.$_t")"
done

# --- the plan, the docs map and the CLAUDE.md section come last: they name what exists now
echo "-- instructions and the map --"
plan_ours=false
if _ra_selected E1; then
    [ -e docs/plans/agentic-readiness.md ] || plan_ours=true
    _ra_put_doc E1 docs/plans/agentic-readiness.md "$(_ra_content_plan)"; _ra_close E1
fi
if _ra_selected E5; then _ra_put_doc E5 docs/README.md "$(_ra_content_docs_map)"; _ra_close E5; fi
if [ -n "$section_ids" ] && [ "${section_done:-false}" != "true" ]; then
    target=""
    [ -f CLAUDE.md ] && target=CLAUDE.md
    [ -z "$target" ] && [ -f .claude/CLAUDE.md ] && target=.claude/CLAUDE.md
    if [ -z "$target" ]; then
        _ra_manual A6 "no CLAUDE.md to append the readiness section to -- run adopt-apply.sh --claude-md-only, or pass --only A1 to grow one" "$_ra_dir/adopt-apply.sh --claude-md-only"
    elif grep -qF '<!-- maxine-agents:readiness -->' "$target"; then
        n_unchanged=$((n_unchanged + 1)); unchanged_list="$unchanged_list $target"
        echo "  unchanged $target (the readiness section is already there)"
        for id in $section_ids; do _ra_close "$id"; done
    else
        section=$(_ra_content_section)
        if [ "$mode" = "apply" ]; then
            [ -n "$(tail -c 1 "$target" 2>/dev/null)" ] && printf '\n' >> "$target"
            printf '\n%s\n' "$section" >> "$target"
            n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list $target"; echo "  wrote $target (appended the readiness section: $(printf '%s' "$section_ids" | sed 's/^ //'))"
        else
            n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list $target"; echo "  would write $target (append the readiness section: $(printf '%s' "$section_ids" | sed 's/^ //'))"
            echo "-- $target (would append) --"; printf '%s\n' "$section" | sed 's/^/+ /'
        fi
        for id in $section_ids; do _ra_close "$id"; done
    fi
fi

# --- manual-only criteria the scanner still reports
for id in A2 A3 A7 A9 A10 B1 D1 D6 D7 G1; do
    _ra_selected "$id" || continue
    case "$id" in
        (A2) _ra_manual A2 "CLAUDE.md is over 200 lines -- move reference material into .claude/rules/<topic>.md (paths:) or a skill" "" ;;
        (A3) _ra_manual A3 "CLAUDE.md lacks core areas -- the readiness section covers all six once appended (A6); re-run after A6" "" ;;
        (A7) _ra_manual A7 "instructions have not evolved with the code -- promote what recent commits taught into CLAUDE.md, a rule or a hook (history-based; no file can close it)" "" ;;
        (A9) _ra_manual A9 "cross-tool instruction files are not bridged -- import each from CLAUDE.md (@path) or fold them in" "" ;;
        (A10) _ra_manual A10 "CLAUDE.md names paths that do not exist -- fix or delete them (see the scanner's A10 evidence)" "" ;;
        (B1) _ra_manual B1 "no one-command test entry point -- create scripts/test.sh (or a Makefile test: target) that runs the whole suite, then set gate.test" "" ;;
        (D1) if [ "$scripts_pre" = "false" ] && _ra_will_exist scripts/setup.sh; then _ra_close D1   # a scripts/ dir born from generated, usage-headed scripts
             else _ra_manual D1 "scripts without a usage header -- add a '# Usage:' line to each (generated scripts already carry one)" ""; fi ;;
        (D6) _ra_manual D6 "commit the lockfile, pin the toolchain (.tool-versions / mise.toml) and add .env.example" "" ;;
        (D7) _ra_manual D7 "no Claude Code mod -- ship one (a plugin whose hooks/hooks.json has \"modules\": [\"./register.ts\"] and that file) or pin a plugin that does (no generated file can stand in for one)" "" ;;
        (G1) _ra_manual G1 "median files per commit is over 10 -- commit in smaller units (history-based; no file can close it)" "" ;;
    esac
done

# =============================================================================
# Re-scan (apply), the plan file, the floor ratchet, the summary.
# =============================================================================
score_after=""
if [ "$mode" = "apply" ]; then
    # the floor is ratcheted on the score every clone and CI reach --
    # never on credit for a plugin enabled at user scope on this machine only
    score_after=$("$_ra_dir/agentic-readiness.sh" --repo-root "$repo_root" --brief --no-user-scope </dev/null 2>/dev/null | sed -n 's/^\[readiness\] readiness score: \([0-9]*\/[0-9]*\).*/\1/p' | head -1)
    # the plan this run created names the final score: rewrite it once
    [ "$plan_ours" = "true" ] && [ -f docs/plans/agentic-readiness.md ] && printf '%s\n' "$(_ra_content_plan)" > docs/plans/agentic-readiness.md
fi
floor_note=""
if [ "$mode" = "apply" ] && [ "$do_floor" = "true" ] && [ -n "$score_after" ] && [ -f .claude/maxine-agents.json ]; then
    new_floor="${score_after%%/*}"
    MAXINE_AGENTS_JSON=$(cat .claude/maxine-agents.json)
    old_floor=$(devloop_json_get readiness.floor 2>/dev/null | tr -d ' "' || true)
    case "$old_floor" in (''|*[!0-9]*) old_floor=0 ;; esac
    if [ "$new_floor" -gt "$old_floor" ]; then
        devloop_json_set readiness.floor "$new_floor" && printf '%s\n' "$MAXINE_AGENTS_JSON" > .claude/maxine-agents.json
        floor_note="readiness.floor: $old_floor -> $new_floor"
        n_wrote=$((n_wrote + 1)); wrote_list="$wrote_list .claude/maxine-agents.json"
        echo "  wrote .claude/maxine-agents.json ($floor_note)"
    else
        floor_note="readiness.floor stays $old_floor (score $new_floor)"
    fi
elif [ "$mode" = "apply" ] && [ "$do_floor" = "true" ] && [ -n "$score_after" ]; then
    floor_note="no .claude/maxine-agents.json -- readiness.floor not ratcheted"
elif [ "$mode" = "dry-run" ] && [ "$do_floor" = "true" ]; then
    floor_note="would ratchet readiness.floor to the post-apply score"
fi

echo ""
verb="wrote"; [ "$mode" = "dry-run" ] && verb="would write"
echo "readiness-apply: $verb $n_wrote, unchanged $n_unchanged, pin $n_pin, manual $n_manual; score before ${score_before:-?}${score_pinned:+ ($score_pinned counting $pin_label)}${score_after:+, after $score_after${pin_waived:+ without user-scope credit, as the gate scores it}}${floor_note:+; $floor_note}"
[ -n "$pin_waived" ] && echo "readiness-apply: no pin written -- $pin_waived, and this repo is not private; nothing generated names the marketplace or its repository"
if [ -n "$manual_text" ]; then
    echo ""
    echo "manual items (paste-ready):"
    printf '%s' "$manual_text" | sed 's/^/  /'
fi
[ "$mode" = "dry-run" ] && note "--dry-run: nothing was written; re-run with --apply"
if [ -n "$pin_waived" ]; then
    echo "next: $(printf '%s' "$_ra_dir/agentic-readiness.sh") --brief  (enable $pin_name at user scope on each machine: this repo carries no pin)"
else
    echo "next: $(printf '%s' "$_ra_dir/agentic-readiness.sh") --brief${pin:+  (the pin resolves once the plugin is installed: claude plugin install $pin)}"
fi

if [ "$want_json" = "true" ]; then
    _ra_jl() { printf '%s' "$1" | tr ' ' '\n' | grep . | awk '{ printf "%s\"%s\"", (n++ ? "," : ""), $0 }'; }
    printf '{"mode":"%s","stack":"%s","pin":"%s","pin_waived":"%s","score_before":"%s","score_pinned":"%s","score_after":"%s","wrote":[%s],"unchanged":[%s],"pin_closed":[%s],"manual":[%s]}\n' \
        "$mode" "$stack" "$pin" "$pin_waived" "$score_before" "$score_pinned" "$score_after" "$(_ra_jl "$wrote_list")" "$(_ra_jl "$unchanged_list")" "$(_ra_jl "$pin_list")" "$(_ra_jl "$manual_list")"
fi
exit 0
