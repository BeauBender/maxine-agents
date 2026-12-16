#!/bin/bash
# scripts/init-generate.sh: The second stage of the abstract-factory
# `/maxine-agents:init`: takes an ANSWERS file (KEY=VALUE, the merge of
# init-detect.sh's facts + the model's AskUserQuestion interview) and
# instantiates every factory product: nothing is dropped, implementations are
# generated.
#
# Usage:
#   init-generate.sh <answers-file> [--adopt] [--repo-root PATH]
#   init-generate.sh [<answers-file>] --refresh[=config,gate,ci|all] [--repo-root PATH]
#
# Modes:
#   fresh (default)  -- instantiate every factory product from scratch.
#                        Refuses (exit 1) if .claude/maxine-agents.json already
#                        exists -- use --refresh. A repo-relative gate entry
#                        point (scripts/test.sh, wired to
#                        ${PLUGIN:swift-gates}/scripts/gate.sh) is generated
#                        ONLY when the repo is Swift AND has no existing
#                        test entry point (TEST_ENTRY_POINTS answer empty).
#   --adopt          -- map EXISTING artifacts into config instead of
#                        generating: GATE_TEST answer names the ALREADY-
#                        PRESENT entry point verbatim, no scripts/test.sh
#                        wrapper or CI workflow is written (nothing is
#                        generated that already exists). maxine-agents.json
#                        itself is still subject to the same never-overwrite
#                        rule as fresh mode.
#   --refresh[=classes] -- diff-before-overwrite regeneration of GENERATED
#                        artifacts only (never product code). Bare
#                        `--refresh` (no `=classes`) is diff-ONLY: prints
#                        what would change for config/gate/ci and writes
#                        NOTHING -- "refuses without an explicit flag per
#                        file class". `--refresh=config`,
#                        `--refresh=gate`, `--refresh=ci`, or any
#                        comma-combination (`--refresh=config,gate`), or
#                        `--refresh=all`, actually overwrites the named
#                        class(es) after showing the diff.
#
#                        Refresh mode's inputs are the EXISTING
#                        .claude/maxine-agents.json (the durable record), NOT
#                        the answers file alone -- the answers-file
#                        positional is OPTIONAL in refresh mode (omit it,
#                        or point it at an empty file, to refresh purely
#                        from what's already committed). Per field, the
#                        resolution order is: an explicit non-empty answer
#                        (a deliberate override) first, else the existing
#                        config's value at the matching key, else the
#                        built-in default -- so a partial/empty answers
#                        file can never propose DROPPING a key the answers
#                        simply didn't mention (a refresh that
#                        rebuilt the whole file from answers alone would
#                        read an omitted answer as "unset", both
#                        silently no-op'ing swift-gated classes --
#                        swift_detected in particular, since nothing else
#                        signals "this repo is Swift" -- and proposing to
#                        remove real config keys like kanban.repo /
#                        gate.stampCommands). An explicit empty answer
#                        (`KEY=` present in the file) is treated the same
#                        as an omitted one -- the resolver can't tell them
#                        apart, matching devloop_config's own documented
#                        "empty is indistinguishable from unset" limitation
#                        (docs/config-spec.md's Lookup order section) rather
#                        than inventing a new presence-tracking convention
#                        nothing else here uses. A `--refresh=<classes>`
#                        invocation whose named classes are ALL inapplicable
#                        to this repo (e.g. `--refresh=gate` when neither an
#                        answer nor the existing config ever resolves
#                        swift_detected=true) exits non-zero naming why,
#                        rather than silently exiting 0 having touched
#                        nothing -- see the "zero applicable classes" check
#                        below. `--refresh=all` is exempt (the config class
#                        is unconditionally applicable, so "all" can never
#                        resolve to zero).
#
# The agent-instruction file: CLAUDE.md is NOT written here -- /maxine-agents:init
# Step 3a does that through `adopt-apply.sh --claude-md-only` (a house skeleton
# when none exists, the fenced adopt section appended otherwise). What this
# script owns is the AGENTS.md stance: the `instructions.agentsMd`
# decision lands in maxine-agents.json and, on `bridge`, AGENTS.md is created as a
# symlink to CLAUDE.md (create-if-absent; part of the `config` refresh class).
#
# Idempotent, mode-independent side effects (run every invocation,
# regardless of fresh/adopt/refresh -- none of these "overwrite" anything
# a hand-edit could conflict with): kanban label bootstrap (issues mode),
# the memory dir/MEMORY.md seed + setup-shared-memory symlink (only when
# MEMORY_SHARED=true), this machine's repos.list registration, and
# offering a codesign-PROBED signing team to the per-machine, gitignored
# .claude/signing.local file -- never overwriting an already-present,
# DIFFERENT team (see that step's own header below for the exact
# overwrite-safety contract).
#
# ANSWERS FILE keys consumed (KEY=VALUE, one per line -- see
# init-detect.sh's header for where most of these values originate):
#   CARD_PREFIX, KANBAN_SOURCE, KANBAN_REPO, GATE_TEST, GATE_MERGE (gate.merge command),
#   PR_REQUIRES_TESTS (false = no test gate: gate.prRequires omits tests-green),
#   WORKTREE_REQUIRED, SWARM_MAX_AGENTS (1 to 20; written only when not the default 3),
#   REVIEW_MAX_ROUNDS (written only when not the default 3), REVIEW_ON_CAP (`escalate` | `hold`;
#   written only when not the default escalate),
#   CADENCE_PRESET (`default` | `custom` | `off`; `off` writes mode off for all four scheduled
#   skills), CADENCE_<REFLECT|GROOM|ARCHREVIEW|HARVEST>_MODE (`auto` | `nudge` | `off`) and
#   CADENCE_<...>_MERGES (a whole number); per-skill answers count under `custom` or no preset,
#   `default` and `off` ignore valid ones (a malformed one is still refused) and drop committed
#   merge counts; only values that differ
#   from the defaults are written, and a refresh keeps the committed cadence block unless answered,
#   MEMORY_SHARED, SWIFT_DETECTED, SWIFT_SCHEME, SWIFT_PROJECT,
#   SWIFT_PACKAGES, SWIFT_LINT_CONFIG, SWIFT_DEVELOPMENT_TEAM_CANDIDATE,
#   CI_GENERATE, SWIFT_LSP_INSTALL, GIT_ORIGIN_SLUG, TEST_ENTRY_POINTS,
#   COVERAGE_TOOL, COVERAGE_FLOOR, COVERAGE_REASON, COVERAGE_COMMAND
#   the coverage decision -- a template kind renders scripts/coverage.sh and
#   wires gate.coverage.command/floor; `none` writes floor null + reason;
#   `custom` writes COVERAGE_COMMAND; see the coverage block below),
#   GH_ISSUES_ENABLED (`false` flips the kanban.source DEFAULT to
#   files when no KANBAN_SOURCE answer is given; true/unknown change nothing;
#   a GIT_ORIGIN_SLUG answer that is not OWNER/REPO flips it the same way and
#   prints one notice, unless a KANBAN_SOURCE or KANBAN_REPO answer or the
#   committed kanban.source / kanban.repo already names the board),
#   AGENTS_MD (`bridge` | `claude-only`, the AGENTS.md stance -- see
#   the AGENTS.md block below; anything else is refused),
#   MIN_PLUGIN_VERSION (the repo's minimum plugin version -- a bare
#   version for maxine-agents, or specs `maxine-agents>=0.6.0,swift-gates>=0.3.0`; written
#   as minPluginVersion, a string for maxine-agents alone, else a map per plugin; an
#   unparseable spec is refused; refresh keeps the committed value)
#
# bash-3.2-safe: no associative arrays, no mapfile, no ${var^^}, no process
# substitution.
set -uo pipefail

_ig_dir=$(cd "$(dirname "$0")" && pwd)
_ig_lib_dir=$(cd "$_ig_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_ig_lib_dir/config.sh"
# shellcheck source=../lib/gitignore-ensure.sh
. "$_ig_lib_dir/gitignore-ensure.sh"
# shellcheck source=../lib/resolve-link.sh
. "$_ig_lib_dir/resolve-link.sh"
# shellcheck source=../lib/plugin-version.sh
. "$_ig_lib_dir/plugin-version.sh"

die() { echo "init-generate: ERROR — $*" >&2; exit 1; }
note() { echo "init-generate: NOTE — $*" >&2; }
info() { echo "init-generate: $*"; }

answers_file=""
mode="fresh"
refresh_classes=""
repo_root=""

while [ $# -gt 0 ]; do
    case "$1" in
        --adopt) mode="adopt" ;;
        --refresh) mode="refresh"; refresh_classes="" ;;
        --refresh=*) mode="refresh"; refresh_classes="${1#--refresh=}" ;;
        --repo-root) repo_root="$2"; shift ;;
        -*) die "unknown flag: $1" ;;
        *)
            if [ -z "$answers_file" ]; then answers_file="$1"; else die "unexpected extra argument: $1"; fi
            ;;
    esac
    shift
done

# The answers-file positional is OPTIONAL in refresh mode (refresh
# derives from the EXISTING config -- see the header note above); fresh and
# --adopt still require it, since there is no "existing" record to fall
# back to (fresh refuses if one is even present; --adopt's config write is
# answer-driven or skipped entirely).
if [ "$mode" = "refresh" ]; then
    [ -z "$answers_file" ] || [ -f "$answers_file" ] || die "answers file not found: $answers_file"
else
    [ -n "$answers_file" ] || die "usage: init-generate.sh <answers-file> [--adopt|--refresh[=classes]] [--repo-root PATH]"
    [ -f "$answers_file" ] || die "answers file not found: $answers_file"
fi
if [ -z "$repo_root" ]; then
    repo_root=$(_devloop_repo_root 2>/dev/null || pwd)
    # The root is the parent of the common git dir. That is the checkout only when that dir is
    # <root>/.git; in a bare repo with worktrees, a submodule or a separate git dir it is some other
    # directory, so refuse rather than write there.
    _git_common=$(git rev-parse --git-common-dir 2>/dev/null) || _git_common=""
    if [ -n "$_git_common" ]; then
        case "$_git_common" in (/*) ;; (*) _git_common="$PWD/$_git_common" ;; esac
        _layout_ok=1
        [ "$repo_root/.git" -ef "$_git_common" ] || _layout_ok=0
        # A git dir named .git can still sit outside the checkout it serves, so also ask git about the
        # main worktree: the first porcelain record carries `bare` for a bare repository with
        # worktrees, and in the main worktree git's own top must be the root (a separate git dir named
        # .git puts the root beside the checkout). The record's path is not compared: for a .git that
        # is a symlink git names the link's target.
        _wt_list=$(git worktree list --porcelain 2>/dev/null) || _wt_list=""
        _wt_bare=0
        while IFS= read -r _wt_line; do
            case "$_wt_line" in
                (bare) _wt_bare=1 ;;
                ("") break ;;
            esac
        done <<< "$_wt_list"
        [ "$_wt_bare" -eq 0 ] || _layout_ok=0
        _wt_gitdir=$(git rev-parse --absolute-git-dir 2>/dev/null) || _wt_gitdir=""
        if [ "$_wt_gitdir" -ef "$_git_common" ]; then
            _wt_top=$(git rev-parse --show-toplevel 2>/dev/null) || _wt_top=""
            [ -n "$_wt_top" ] && [ "$_wt_top" -ef "$repo_root" ] || _layout_ok=0
        fi
        if [ "$_layout_ok" -eq 0 ]; then
            echo "init: unsupported repository layout (bare repo with worktrees, submodule, or separate git dir) -- run init from a normal clone, or pass --repo-root" >&2
            exit 2
        fi
    fi
fi
[ -d "$repo_root" ] || die "repo root does not exist: $repo_root"
repo_root=$(cd "$repo_root" && pwd)

# CRITICAL: several delegated scripts below (setup-shared-memory.sh, and
# kanban.sh init's files-mode leg) take NO repo-root argument at all -- they
# self-discover it via lib/config.sh's _devloop_repo_root, which resolves
# through `git rev-parse --git-common-dir` against the CURRENT PROCESS cwd,
# not anything init-generate.sh passes explicitly. Without this cd, a
# generate run against a --repo-root fixture would silently operate on
# whatever repo the CALLER happened to be sitting in instead (setup-shared-memory.sh
# would link that repo's .claude/memory into the fixture's harness
# slot). cd here, once, before any delegated call, mirrors
# devloop-doctor.sh's identical fix for the same root cause.
cd "$repo_root" || die "cannot cd into $repo_root"

# config_path / _ig_existing_config_json -- resolved early (right
# after the self-anchoring cd above, before anything else touches
# $repo_root) because refresh mode's whole point is reading THIS file back
# as the durable record its overlay logic falls back to. Read directly off
# our own already-resolved $repo_root rather than through
# lib/config.sh's devloop_config/_devloop_slurp_repo_config (which
# independently re-derives the repo root via git-common-dir) -- same file,
# but no reason to reach through that cache when we already have the exact
# path this script itself is about to write.
config_path="$repo_root/.claude/maxine-agents.json"
_ig_existing_config_json=""
if [ -f "$config_path" ]; then
    _ig_existing_config_json=$(cat "$config_path" 2>/dev/null)
elif [ -f "$repo_root/.claude/dev-loop.json" ]; then
    # an unmigrated repository: its settings come from the old file, the result goes to the new name
    _ig_existing_config_json=$(cat "$repo_root/.claude/dev-loop.json" 2>/dev/null)
    _ig_old_cfg_used=1
fi

_refresh_wants() {
    # rc 0 iff --refresh=<classes> (or "all") named $1. Bare --refresh (empty
    # refresh_classes) never matches anything -- diff-only.
    [ "$mode" = "refresh" ] || return 1
    [ -n "$refresh_classes" ] || return 1
    case ",$refresh_classes," in
        *",all,"*) return 0 ;;
        *",$1,"*) return 0 ;;
        *) return 1 ;;
    esac
}

# --- Load the answers file into ANSWER_<KEY> vars ---------------------------
_answer() {
    local var="ANSWER_$1"
    eval "printf '%s' \"\${${var}:-}\""
}
# answers_file is optional in refresh mode (see the header note) --
# no file means no ANSWER_* vars get set, so every field below falls
# straight through to its existing-config/default tiers.
if [ -n "$answers_file" ]; then
    while IFS= read -r line; do
        case "$line" in
            ''|'#'*) continue ;;
            *=*)
                k="${line%%=*}"
                # shellcheck disable=SC2034 # read inside the eval below
                v="${line#*=}"
                # The key becomes part of a variable name inside the eval, so
                # the WHOLE key must be [A-Z_][A-Z0-9_]*; anything else is
                # skipped with a note (printed as data, never evaluated).
                # The letters are spelled out: a bracket range such as A-Z
                # follows the locale's collation order and can match a
                # lowercase letter.
                case "$k" in
                    ''|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*|[0-9]*)
                        printf 'init-generate: skipping answers key %s\n' "$k" >&2
                        ;;
                    *)
                        eval "ANSWER_${k}=\$v"
                        ;;
                esac
                ;;
        esac
    done < "$answers_file"
fi

# =============================================================================
# Overlay helpers -- refresh mode's field-resolution order: an
# explicit non-empty ANSWER wins (a deliberate override), else the
# EXISTING config's value at the matching dotted key (refresh only --
# config is the durable record; fresh/--adopt have no "existing" tier, see
# _ig_existing), else the built-in default. Degrades to the old plain
# answer-or-default behavior automatically in fresh/--adopt mode, since
# _ig_existing always returns empty there.
# =============================================================================

# _ig_existing <dotted-key> -- the CURRENTLY COMMITTED config's raw value,
# via the same jq-fastpath/awk-fallback getpath lib/config.sh's own
# devloop_config uses (already sourced above) -- empty if refresh mode
# isn't active, no config file exists yet, or the key is absent.
_ig_existing() {
    [ "$mode" = "refresh" ] || return 1
    [ -n "$_ig_existing_config_json" ] || return 1
    _devloop_getpath "$_ig_existing_config_json" "$1" 2>/dev/null
}

# _ig_overlay <answer-value> <config-dotted-key> [default] -- scalar
# (string/bool) field resolution, order above.
_ig_overlay() {
    local answer="$1" key="$2" default="${3:-}" existing
    if [ -n "$answer" ]; then
        printf '%s' "$answer"
        return 0
    fi
    existing=$(_ig_existing "$key")
    if [ -n "$existing" ]; then
        printf '%s' "$existing"
        return 0
    fi
    printf '%s' "$default"
}

# _ig_array_items <raw-array-string> -- one element per line, quotes
# stripped. Same idiom gate.sh's _gate_array_items / check-pre-pr.sh's
# is_doc_only_diff already use: works identically whether the raw string is
# jq's pretty multi-line JSON or the awk fallback's compact single-line
# form, since `grep -o '"[^"]*"'` finds every quoted token regardless of
# line layout.
_ig_array_items() {
    printf '%s' "$1" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//'
}

# _ig_join_comma -- one item per line on stdin -> comma-joined, no trailing
# comma. Mirrors _json_arr's own IFS=',' split below, so an existing
# array's items round-trip back through _json_arr unchanged.
_ig_join_comma() {
    local out="" first=1 item
    while IFS= read -r item; do
        [ -z "$item" ] && continue
        if [ "$first" = 1 ]; then out="$item"; first=0
        else out="$out,$item"
        fi
    done
    printf '%s' "$out"
}

# _ig_overlay_array <answer-value> <config-dotted-key> [default] -- array
# (flat string list, comma-joined the same way an ANSWER_* value is)
# field resolution, order above.
_ig_overlay_array() {
    local answer="$1" key="$2" default="${3:-}" existing joined
    if [ -n "$answer" ]; then
        printf '%s' "$answer"
        return 0
    fi
    existing=$(_ig_existing "$key")
    if [ -n "$existing" ]; then
        joined=$(_ig_array_items "$existing" | _ig_join_comma)
        if [ -n "$joined" ]; then
            printf '%s' "$joined"
            return 0
        fi
    fi
    printf '%s' "$default"
}

card_prefix=$(_ig_overlay_array "$(_answer CARD_PREFIX)" cardPrefixes "FIX")
# init-detect's GH_ISSUES_ENABLED=false (Issues switched off on the
# origin repo) means the "issues" default would make every kanban call fail,
# so the default becomes the files backend. Only the DEFAULT moves: an
# explicit KANBAN_SOURCE answer (or, in refresh mode, the committed config's
# kanban.source) still wins, and true/unknown/absent keep "issues".
kanban_source_default="issues"
if [ "$(_answer GH_ISSUES_ENABLED)" = "false" ] \
    && [ -z "$(_answer KANBAN_SOURCE)" ] && [ -z "$(_ig_existing kanban.source)" ]; then
    kanban_source_default="files"
    info "GH_ISSUES_ENABLED=false (GitHub Issues are disabled on this repo) and no KANBAN_SOURCE answer -- defaulting kanban.source to files; enable Issues and set kanban.source to issues to use the Issues board"
fi
# _ig_is_owner_repo <string> -- rc 0 only when the WHOLE string is a github.com slug: exactly two
# segments of [A-Za-z0-9._-], neither `.` nor `..`, the owner not starting with `.` or `-` (GitHub owner
# names start with a letter or a digit), no newline or other character. LC_ALL=C makes
# the bracket ranges byte-exact: under a UTF-8 locale bash 3.2 lets accented letters through them.
_ig_is_owner_repo() {
    local LC_ALL=C
    local s="${1-}" a b
    case "$s" in ''|*[!A-Za-z0-9._/-]*) return 1 ;; esac
    case "$s" in */*/*|/*|*/) return 1 ;; esac
    case "$s" in */*) ;; *) return 1 ;; esac
    a="${s%%/*}"
    b="${s#*/}"
    case "$a" in .|..) return 1 ;; esac
    case "$b" in .|..) return 1 ;; esac
    case "$a" in [.-]*) return 1 ;; esac
    return 0
}
# A GIT_ORIGIN_SLUG answer that is not OWNER/REPO (_ig_is_owner_repo: the whole string, two
# segments) is an origin that is not on github.com, so it has no Issues board to talk to: the default
# becomes the git-only files backend and the slug is not written as kanban.repo. A named board
# (a KANBAN_SOURCE or KANBAN_REPO answer, or the committed kanban.source / kanban.repo) is an
# operator's choice and keeps its backend and repo; under the issues backend, a refresh never drops
# or rewrites kanban.repo. An issues choice with no repo is written out as `"source": "issues"`, so
# the next refresh still sees it instead of taking the files default.
_ig_origin_slug=$(_answer GIT_ORIGIN_SLUG)
_ig_origin_non_github=0
if [ -n "$_ig_origin_slug" ] && ! _ig_is_owner_repo "$_ig_origin_slug"; then
    _ig_origin_non_github=1
    if [ -z "$(_answer KANBAN_SOURCE)" ] && [ -z "$(_ig_existing kanban.source)" ] \
        && [ -z "$(_answer KANBAN_REPO)" ] && [ -z "$(_ig_existing kanban.repo)" ]; then
        kanban_source_default="files"
        echo "init: origin is not a github.com repository -- using the git-only files kanban (kanban.source: files); PR and merge gates apply only to gh commands"
    fi
fi
kanban_source=$(_ig_overlay "$(_answer KANBAN_SOURCE)" kanban.source "$kanban_source_default")
kanban_repo=$(_answer KANBAN_REPO)
[ -z "$kanban_repo" ] && [ "$_ig_origin_non_github" = 0 ] && [ -z "$(_ig_existing kanban.repo)" ] && kanban_repo=$_ig_origin_slug
kanban_repo=$(_ig_overlay "$kanban_repo" kanban.repo "")
gate_test=$(_ig_overlay "$(_answer GATE_TEST)" gate.test "")
gate_merge=$(_ig_overlay "$(_answer GATE_MERGE)" gate.merge "")
# PR_REQUIRES_TESTS=false: the repo has no test gate yet, so gate.prRequires drops
# tests-green (a stamp nothing writes would block every PR).
pr_requires_tests=$(_answer PR_REQUIRES_TESTS)
worktree_required=$(_ig_overlay "$(_answer WORKTREE_REQUIRED)" worktree.required "false")
memory_shared=$(_ig_overlay "$(_answer MEMORY_SHARED)" memory.shared "false")
swarm_max_agents=$(_ig_overlay "$(_answer SWARM_MAX_AGENTS)" swarm.maxAgents "3")
# The 1-20 bound applies to the answer; a committed value is carried when it is a
# whole number, since the scheduler accepts any (the value is inlined unquoted).
if [ -n "$(_answer SWARM_MAX_AGENTS)" ]; then
    case "$swarm_max_agents" in
        ''|*[!0123456789]*|0*) die "SWARM_MAX_AGENTS (the answer) must be a whole number from 1 to 20, got '$swarm_max_agents'" ;;
        *) [ "$swarm_max_agents" -le 20 ] || die "SWARM_MAX_AGENTS (the answer) must be a whole number from 1 to 20, got '$swarm_max_agents'" ;;
    esac
else
    case "$swarm_max_agents" in
        ''|*[!0123456789]*|0?*) die "swarm.maxAgents (the committed config) must be a whole number, got '$swarm_max_agents'" ;;
    esac
fi
review_max_rounds=$(_ig_overlay "$(_answer REVIEW_MAX_ROUNDS)" review.maxRounds "3")
case "$review_max_rounds" in
    ''|*[!0123456789]*|0*|??????????*) die "REVIEW_MAX_ROUNDS (the answer) / review.maxRounds (the committed config) must be a whole number of 1 to 999999999, got '$review_max_rounds'" ;;
esac
review_on_cap=$(_ig_overlay "$(_answer REVIEW_ON_CAP)" review.onCap "escalate")
case "$review_on_cap" in
    escalate|hold) ;;
    *) die "REVIEW_ON_CAP (the answer) / review.onCap (the committed config) must be 'escalate' or 'hold', got '$review_on_cap'" ;;
esac
cadence_preset=$(_answer CADENCE_PRESET)
case "$cadence_preset" in
    ''|default|custom|off) ;;
    *) die "CADENCE_PRESET must be 'default', 'custom' or 'off', got '$cadence_preset'" ;;
esac
cadence_frag=""
for _cd in "reflect REFLECT 10" "groom GROOM 15" "archReview ARCHREVIEW 25" "harvest HARVEST 10"; do
    set -- $_cd
    _cd_mode=$(_answer "CADENCE_$2_MODE"); _cd_merges=$(_answer "CADENCE_$2_MERGES")
    case "$_cd_mode" in
        (''|auto|nudge|off) ;;
        (*) die "CADENCE_$2_MODE must be 'auto', 'nudge' or 'off', got '$_cd_mode'" ;;
    esac
    case "$_cd_merges" in
        ('') ;;
        (*[!0123456789]*|??????????*) die "CADENCE_$2_MERGES must be a whole number, got '$_cd_merges'" ;;
    esac
    # Per-skill answers count under custom or no preset; default and off ignore them.
    case "$cadence_preset" in (default|off) _cd_mode=""; _cd_merges="" ;; esac
    [ "$cadence_preset" = "off" ] && _cd_mode="off"
    _cd_frag=""
    if [ -n "$_cd_mode" ] && [ "$_cd_mode" != "auto" ]; then _cd_frag="\"mode\": \"$_cd_mode\""; fi
    if [ -n "$_cd_merges" ] && [ "$((10#$_cd_merges))" != "$3" ]; then
        [ -n "$_cd_frag" ] && _cd_frag="$_cd_frag, "
        _cd_frag="${_cd_frag}\"merges\": $((10#$_cd_merges))"
    fi
    if [ -n "$_cd_frag" ]; then
        [ -n "$cadence_frag" ] && cadence_frag="$cadence_frag, "
        cadence_frag="${cadence_frag}\"$1\": { $_cd_frag }"
    fi
done
# The AGENTS.md stance. Empty = nobody decided (no key written, the
# defaults.json default `claude-only` applies); validated here, before anything
# is written, so a typo in the answers file cannot half-initialize a repo.
agents_md=$(_ig_overlay "$(_answer AGENTS_MD)" instructions.agentsMd "")
case "$agents_md" in
    ''|bridge|claude-only) ;;
    *) die "AGENTS_MD (the answer) / instructions.agentsMd (the committed config) must be 'bridge' or 'claude-only', got '$agents_md' -- see instructions.agentsMd in the plugin's docs/config-spec.md" ;;
esac
# The repo's minimum plugin version. Answer first, else (refresh) the committed
# minPluginVersion in either form; validated before anything is written.
min_plugin_specs=""
if [ -n "$(_answer MIN_PLUGIN_VERSION)" ]; then
    min_plugin_specs=$(devloop_min_specs "$(_answer MIN_PLUGIN_VERSION)")
elif [ "$mode" = "refresh" ] && [ -n "$_ig_existing_config_json" ]; then
    min_plugin_specs=$(devloop_repo_min_specs "$_ig_existing_config_json")
fi
min_plugin_frag=""
if [ -n "$min_plugin_specs" ]; then
    _ig_min_only_devloop=1
    while IFS= read -r _ig_spec; do
        [ -n "$_ig_spec" ] || continue
        devloop_min_parse "$_ig_spec" || die "MIN_PLUGIN_VERSION / minPluginVersion entry '$_ig_spec' does not parse -- write a version (0.6.0) or <plugin>>=<version>"
        [ "$DL_MIN_PLUGIN" = "maxine-agents" ] || _ig_min_only_devloop=0
        [ -n "$min_plugin_frag" ] && min_plugin_frag="$min_plugin_frag, "
        min_plugin_frag="${min_plugin_frag}\"$DL_MIN_PLUGIN\": \"$DL_MIN_VERSION\""   # both validated: no escaping needed
        _ig_min_last="$DL_MIN_VERSION"
    done <<IGMINEOF
$min_plugin_specs
IGMINEOF
    if [ "$_ig_min_only_devloop" -eq 1 ] && [ "$(printf '%s\n' "$min_plugin_specs" | grep -c .)" -eq 1 ]; then
        min_plugin_frag="\"$_ig_min_last\""
    else
        min_plugin_frag="{ $min_plugin_frag }"
    fi
fi
swift_scheme=$(_ig_overlay "$(_answer SWIFT_SCHEME)" swift.scheme "")
swift_project=$(_ig_overlay "$(_answer SWIFT_PROJECT)" swift.project "")
swift_packages=$(_ig_overlay_array "$(_answer SWIFT_PACKAGES)" swift.packages "")
swift_lint_config=$(_ig_overlay "$(_answer SWIFT_LINT_CONFIG)" swift.lint.config "")
swift_team_candidate=$(_answer SWIFT_DEVELOPMENT_TEAM_CANDIDATE)
ci_generate=$(_answer CI_GENERATE); ci_generate="${ci_generate:-false}"
test_entry_points=$(_answer TEST_ENTRY_POINTS)

# The coverage decision (init-detect's coverage_tool / coverage_floor
# questions). COVERAGE_TOOL is a template kind (scripts/coverage.sh is rendered
# for it and wired as gate.coverage.command), `custom` (COVERAGE_COMMAND is the
# command), or `none` (gate.coverage.floor null + gate.coverage.reason: a
# recorded decision). No answer at all writes no knob in fresh/adopt mode and
# carries the committed values in refresh mode (the overlay). Validated
# here, before anything is written.
coverage_tool=$(_answer COVERAGE_TOOL)
coverage_floor=$(_answer COVERAGE_FLOOR)
# the committed floor through the awk reader, the one the hooks use (jq and awk disagree on
# a duplicated key; the null test below is the same reader's isnull mode)
if [ -z "$coverage_floor" ] && [ "$mode" = "refresh" ] && [ -n "$_ig_existing_config_json" ]; then
    coverage_floor=$(_devloop_awk_getpath "$_ig_existing_config_json" gate.coverage.floor 2>/dev/null) || true
fi
coverage_reason=$(_ig_overlay "$(_answer COVERAGE_REASON)" gate.coverage.reason "")
coverage_command=$(_ig_overlay "$(_answer COVERAGE_COMMAND)" gate.coverage.command "")
case "$coverage_tool" in
    ''|none|custom|c-make|swift-spm|go|cargo-llvm-cov|pytest-cov|kcov|bashcov) ;;
    *) die "COVERAGE_TOOL must be none, custom, or a kind templates/coverage.sh.tmpl knows (c-make swift-spm go cargo-llvm-cov pytest-cov kcov bashcov), got '$coverage_tool'" ;;
esac
# The values the coverage template would carry are refused HERE, before any
# file (maxine-agents.json included) is written, so a refusal never leaves a config naming a missing script.
# One value must not carry the other's placeholder, and a newline cannot ride a sed replacement.
case "$coverage_tool" in
    c-make|swift-spm|go|cargo-llvm-cov|pytest-cov|kcov|bashcov)
        # same condition as the renderer: no render (an existing file, a missing template) -> nothing to refuse
        if [ "$mode" != "refresh" ] && [ ! -e "$repo_root/scripts/coverage.sh" ] && [ ! -L "$repo_root/scripts/coverage.sh" ] \
            && [ -f "$_ig_dir/../templates/coverage.sh.tmpl" ]; then
            _ig_nl='
'
            _ig_pre_pkg="${swift_packages%%,*}"; _ig_pre_pkg="${_ig_pre_pkg%%:*}"
            for _ig_v in "$gate_test" "$_ig_pre_pkg"; do
                case "$_ig_v" in
                    *'{{'*|*"$_ig_nl"*) die "scripts/coverage.sh would not be generated: the gate test command or Swift package dir contains '{{' or a newline, which the coverage template cannot carry safely -- rename it or choose COVERAGE_TOOL=custom; nothing was written" ;;
                esac
            done
        fi ;;
esac
case "$coverage_floor" in
    ''|[0-9]*) case "$coverage_floor" in *[!0-9.]*|*.*.*|*.) die "COVERAGE_FLOOR must be a number (a percent), got '$coverage_floor'" ;; esac ;;
    *) die "COVERAGE_FLOOR must be a number (a percent), got '$coverage_floor'" ;;
esac
# The command contract: one command word plus plain
# arguments -- stamp-coverage.sh can only match that shape, so a compound or quoted command would
# never stamp and every PR would block. Refused here, before anything is written.
case "$(_answer COVERAGE_COMMAND)" in
    *[\;\&\|\<\>\(\)\$\`\"\'\\]*) die "COVERAGE_COMMAND must be one command word plus plain arguments (no shell operators, redirects, quotes or expansions -- wrap anything more in a script such as scripts/coverage.sh), got '$(_answer COVERAGE_COMMAND)'" ;;
esac
# refresh carries the rest of the committed knob too (review correctness N1): an explicit null
# floor (the "off" decision), gate.coverage.scope, ratchet and ratchetStep.
coverage_floor_null=0
if [ "$mode" = "refresh" ] && [ -n "$_ig_existing_config_json" ] \
    && _devloop_json_is_null "$_ig_existing_config_json" gate.coverage.floor; then
    [ -n "$(_answer COVERAGE_FLOOR)" ] || coverage_floor_null=1
fi
coverage_scope=$(_ig_overlay_array "" gate.coverage.scope "")
coverage_ratchet=$(_ig_overlay "" gate.coverage.ratchet "")
coverage_ratchet_step=$(_ig_overlay "" gate.coverage.ratchetStep "")
case "$coverage_ratchet" in ''|true|false) ;; *) coverage_ratchet="" ;; esac
case "$coverage_ratchet_step" in ''|*[!0-9.]*|.*|*.|*.*.*) coverage_ratchet_step="" ;; esac

# init-detect.sh reports a test entry point that is not a file as a
# `<file>:<target>` TOKEN (`Makefile:test`, `package.json:test`) -- neither a
# path nor a command, so it can not be written into gate.test as is (the doctor
# WARNs it does not exist, and no stub is generated for a non-path). When
# GATE_TEST -- or, with no GATE_TEST answer, the first TEST_ENTRY_POINTS entry --
# is such a token (no whitespace, a repo-relative file name, a colon, a target
# name), map it: gate.test / gate.stampCommands become scripts/test.sh, and
# the wrapper block further down generates that file around the matching
# command. Fresh/adopt only: --refresh is diff-before-overwrite and never
# creates files outside the classes it is told to.
gate_token=""
if [ "$mode" != "refresh" ]; then
    _ig_tok_cand="$gate_test"
    [ -z "$_ig_tok_cand" ] && _ig_tok_cand="${test_entry_points%%,*}"
    case "$_ig_tok_cand" in
        /*|*..*|*[!A-Za-z0-9._:/-]*) ;;
        ?*:?*)
            case "${_ig_tok_cand#*:}" in
                *:*|*/*) ;;
                *) gate_token="$_ig_tok_cand" ;;
            esac
            ;;
    esac
    if [ -n "$gate_token" ]; then
        gate_test="scripts/test.sh"
        info "test entry point '$gate_token' is a detect token, not a path or command -- wiring gate.test to $gate_test"
    fi
fi

# swift_detected -- no direct config key (a repo's "swift"
# object is only ever written when at least one swift_* field above is
# non-empty, so its mere PRESENCE isn't guaranteed even for a real Swift
# repo -- see the swift_frags block below). The proven failure shape: an
# empty/minimal refresh answers file resolved swift_detected=false
# unconditionally, silently skipping the whole gate/ci class even for a
# repo whose committed config plainly carries swift.* keys. Fixed by
# inferring "true" from the existing config directly, in refresh mode,
# whenever no explicit answer says otherwise: presence of ANY swift.* leaf
# is as strong a signal as the answer would have been.
swift_detected=$(_answer SWIFT_DETECTED)
if [ -z "$swift_detected" ] && [ "$mode" = "refresh" ]; then
    for _ig_swift_probe_key in swift.scheme swift.project swift.packages swift.lint.config swift.developmentTeam; do
        if [ -n "$(_ig_existing "$_ig_swift_probe_key")" ]; then
            swift_detected="true"
            break
        fi
    done
    unset _ig_swift_probe_key
fi
swift_detected="${swift_detected:-false}"

# A Swift repo with no entry point and no answered command gets the generated
# wrapper as its gate: a root package falls back to `swift test` without
# swift-gates, and any other shape hands off to the installed swift-gates.
if [ "$mode" = "fresh" ] && [ "$swift_detected" = "true" ] && [ -z "$gate_test" ] \
    && [ -z "$test_entry_points" ] \
    && { [ -f "$repo_root/Package.swift" ] || devloop_plugin_root swift-gates >/dev/null 2>&1; }; then
    gate_test="scripts/test.sh"
fi

info "mode=$mode repo_root=$repo_root swift_detected=$swift_detected kanban_source=$kanban_source"

# =============================================================================
# A --refresh=<classes> invocation whose named classes are ALL
# inapplicable to this repo touches nothing at all, which a silent
# exit 0 ("done") would make indistinguishable from a real no-diff refresh. Fail loud
# instead, naming which requested class(es) don't apply and why. "config"
# is unconditionally applicable (the un-gated _write_or_refresh call
# below), so bare `--refresh=all` (or any class list that includes
# "config") can never trip this -- only a class list of exclusively
# gate/ci, on a repo where those don't apply, does. Bare `--refresh`
# (diff-only, empty refresh_classes) is unaffected -- it never writes
# anything by design, that's not a failure.
# =============================================================================
if [ "$mode" = "refresh" ] && [ -n "$refresh_classes" ]; then
    case ",$refresh_classes," in
        *,all,*) : ;; # "all" always includes "config" -- never zero-applicable
        *)
            _ig_any_applicable=0
            _ig_saved_ifs="$IFS"
            IFS=','
            for _ig_cls in $refresh_classes; do
                case "$_ig_cls" in
                    config) _ig_any_applicable=1 ;;
                    gate) [ "$swift_detected" = "true" ] && _ig_any_applicable=1 ;;
                    ci) [ "$swift_detected" = "true" ] && [ "$ci_generate" = "true" ] && _ig_any_applicable=1 ;;
                esac
            done
            IFS="$_ig_saved_ifs"
            if [ "$_ig_any_applicable" -eq 0 ]; then
                die "--refresh=$refresh_classes resolves zero applicable classes for this repo (gate/ci require swift_detected=true, resolved '$swift_detected'; ci additionally requires CI_GENERATE=true, resolved '$ci_generate') -- nothing to refresh"
            fi
            unset _ig_any_applicable _ig_saved_ifs _ig_cls
            ;;
    esac
fi

# =============================================================================
# JSON assembly helpers (hand-rolled, subset-compliant -- see
# lib/devloop-json.awk's header for the exact subset this must stay inside:
# flat string arrays, object nesting, no multi-line strings).
# =============================================================================
_json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

_json_arr() {
    local raw="$1" out="" first=1 item noglob=0
    local IFS=','
    # globbing off for the unquoted split below: an answer such as `*` is data,
    # not a pattern to expand against the cwd, which is the repo root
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

# =============================================================================
# maxine-agents.json assembly -- "only non-default knobs". Defaults
# mirrored from docs/config-spec.md's maxine-agents defaults.json table; a knob
# whose answer matches the shipped default is omitted, keeping the generated
# file lean and letting `${PLUGIN:name}/defaults.json` keep being the single
# source of truth for what "default" means.
# =============================================================================
fragments=""
_add() { fragments="$fragments
$1"; }

_add "\"_comment\": \"Generated by /maxine-agents:init -- see the plugin's docs/config-spec.md for the full key contract.\""
_add "\"enabled\": true"

[ "$card_prefix" != "FIX" ] && _add "\"cardPrefixes\": $(_json_arr "$card_prefix")"

kanban_frag=""
if [ "$kanban_source" != "issues" ] || { [ -z "$kanban_repo" ] && { [ "$_ig_origin_non_github" = 1 ] || [ -n "$(_ig_existing kanban.source)" ]; }; }; then
    kanban_frag="\"source\": \"$(_json_str "$kanban_source")\""
fi
if [ "$kanban_source" = "issues" ] && [ -n "$kanban_repo" ]; then
    [ -n "$kanban_frag" ] && kanban_frag="$kanban_frag, "
    kanban_frag="${kanban_frag}\"repo\": \"$(_json_str "$kanban_repo")\""
fi
[ -n "$kanban_frag" ] && _add "\"kanban\": { $kanban_frag }"

gate_frag=""
if [ -n "$gate_test" ]; then
    # Wire gate.stampCommands to the SAME entry point gate.test
    # names, in this one assembly -- the factory knows the exact command it
    # just created (fresh mode's generated scripts/test.sh) or mapped
    # (--adopt's existing-entry-point answer) either way, since both paths
    # funnel through this one $gate_test var. Without this, a fresh-init
    # consumer's gate.prRequires (default ["tests-green"]) demands a stamp
    # nothing is configured to write -- hooks/check-pre-pr.sh blocks every
    # `gh pr create` forever.
    gate_frag="\"test\": \"$(_json_str "$gate_test")\", \"stampCommands\": [\"$(_json_str "$gate_test")\"]"
fi
# The no-test-gate choice exists only while there is no test command. A refresh
# with no answer keeps a committed prRequires that lacks tests-green while the
# command is empty, and lets the default (with tests-green) return once one is set.
if [ -z "$pr_requires_tests" ] && [ "$mode" = "refresh" ] && [ -z "$gate_test" ]; then
    case "$(_ig_existing gate.prRequires)" in
        (''|*'"tests-green"'*) ;;
        (*) pr_requires_tests=false ;;
    esac
fi
if [ "$pr_requires_tests" = "false" ] && [ -n "$gate_test" ]; then
    note "PR_REQUIRES_TESTS=false ignored -- a test command is set, so tests-green stays in gate.prRequires"
    pr_requires_tests=""
fi
if [ -z "$gate_test" ]; then
    if [ "$pr_requires_tests" = "false" ]; then
        # Reported after the config write below, once it is known whether the
        # config carrying this choice is the one on disk.
        no_test_gate_pending=1
    else
        note "no GATE_TEST resolved -- gate.test is repo-required (the plugin's docs/config-spec.md); leaving it unset, hooks/check-pre-pr.sh will fail closed until it is configured"
    fi
fi
[ "$pr_requires_tests" = "false" ] && { [ -n "$gate_frag" ] && gate_frag="$gate_frag, "; gate_frag="${gate_frag}\"prRequires\": [\"review-clean\"]"; }
# gate.coverage -- written whenever a decision was made (an answered
# COVERAGE_TOOL, or committed values a refresh carries): a template kind or
# `custom` writes command + floor (floor defaults to 0 = report-only, with a
# note), `none` writes floor null + reason, so the absence is a decision the
# doctor respects rather than a gap it WARNs about.
coverage_frag=""
case "$coverage_tool" in
    none)
        [ -n "$coverage_reason" ] || coverage_reason="no coverage tool chosen at init -- replace this reason, or set gate.coverage.command + floor, when the repo adopts coverage"
        coverage_frag="\"floor\": null, \"reason\": \"$(_json_str "$coverage_reason")\"" ;;
    c-make|swift-spm|go|cargo-llvm-cov|pytest-cov|kcov|bashcov)
        [ -n "$coverage_floor" ] || { coverage_floor=0; note "no COVERAGE_FLOOR answer -- gate.coverage.floor written as 0 (report-only); raise it in .claude/maxine-agents.json (doctor's ratchet will say to)"; }
        coverage_frag="\"command\": \"scripts/coverage.sh\", \"floor\": $coverage_floor" ;;
    custom)
        [ -n "$coverage_floor" ] || { coverage_floor=0; note "no COVERAGE_FLOOR answer -- gate.coverage.floor written as 0 (report-only)"; }
        [ -n "$coverage_command" ] || note "COVERAGE_TOOL=custom with no COVERAGE_COMMAND -- gate.coverage.command is written empty; the coverage leg stays off until you set it (its last stdout line is one total percentage)"
        coverage_frag="\"command\": \"$(_json_str "$coverage_command")\", \"floor\": $coverage_floor" ;;
    '')
        if [ -n "$coverage_command" ] && [ "$coverage_floor_null" -eq 1 ]; then
            coverage_frag="\"command\": \"$(_json_str "$coverage_command")\", \"floor\": null"
            [ -n "$coverage_reason" ] && coverage_frag="$coverage_frag, \"reason\": \"$(_json_str "$coverage_reason")\""
        elif [ -n "$coverage_command" ]; then
            coverage_frag="\"command\": \"$(_json_str "$coverage_command")\", \"floor\": ${coverage_floor:-0}"
        elif [ -n "$coverage_reason" ]; then
            coverage_frag="\"floor\": null, \"reason\": \"$(_json_str "$coverage_reason")\""
        fi ;;
esac
if [ -n "$coverage_frag" ]; then
    [ -n "$coverage_scope" ] && coverage_frag="$coverage_frag, \"scope\": $(_json_arr "$coverage_scope")"
    [ -n "$coverage_ratchet" ] && coverage_frag="$coverage_frag, \"ratchet\": $coverage_ratchet"
    [ -n "$coverage_ratchet_step" ] && coverage_frag="$coverage_frag, \"ratchetStep\": $coverage_ratchet_step"
    [ -n "$gate_frag" ] && gate_frag="$gate_frag, "
    gate_frag="${gate_frag}\"coverage\": { $coverage_frag }"
fi
[ -n "$(_answer GATE_MERGE)" ] && gate_frag="${gate_frag:+$gate_frag, }\"merge\": \"$(_json_str "$gate_merge")\""
[ -n "$gate_frag" ] && _add "\"gate\": { $gate_frag }"
# merge-gate needs a gate command to stamp. Only a newly written config that
# answered "no tests yet" with no gate command at all drops it; a refresh never
# edits merge.requires and adopt leaves an existing config alone.
[ "$pr_requires_tests" = "false" ] && [ "$mode" != "refresh" ] && [ -z "$gate_test" ] && [ -z "$gate_merge" ] && _add "\"merge\": { \"requires\": [\"main-current\", \"head-pinned\"] }"

[ "$worktree_required" = "true" ] && _add "\"worktree\": { \"required\": true }"
# A declined answer is recorded as false so the doctor can tell a choice from an unset key.
if [ "$memory_shared" = "true" ]; then
    _add "\"memory\": { \"shared\": true }"
elif [ "$(_answer MEMORY_SHARED)" = "false" ]; then
    _add "\"memory\": { \"shared\": false }"
fi
[ "$swarm_max_agents" != "3" ] && _add "\"swarm\": { \"maxAgents\": $swarm_max_agents }"
review_frag=""
[ "$review_max_rounds" != "3" ] && review_frag="\"maxRounds\": $review_max_rounds"
if [ "$review_on_cap" != "escalate" ]; then
    [ -n "$review_frag" ] && review_frag="$review_frag, "
    review_frag="${review_frag}\"onCap\": \"$review_on_cap\""
fi
[ -n "$review_frag" ] && _add "\"review\": { $review_frag }"
[ -n "$cadence_frag" ] && _add "\"cadence\": { $cadence_frag }"
# Unlike the value knobs above, an ANSWERED stance is written even when
# it equals the default -- it records a decision (claude-only included), which
# "only non-default knobs" would silently erase. No answer, no key.
[ -n "$agents_md" ] && _add "\"instructions\": { \"agentsMd\": \"$(_json_str "$agents_md")\" }"
[ -n "$min_plugin_frag" ] && _add "\"minPluginVersion\": $min_plugin_frag"

if [ "$swift_detected" = "true" ]; then
    swift_frags=""
    [ -n "$swift_scheme" ] && swift_frags="\"scheme\": \"$(_json_str "$swift_scheme")\""
    if [ -n "$swift_project" ]; then
        [ -n "$swift_frags" ] && swift_frags="$swift_frags, "
        swift_frags="${swift_frags}\"project\": \"$(_json_str "$swift_project")\""
    fi
    if [ -n "$swift_packages" ]; then
        [ -n "$swift_frags" ] && swift_frags="$swift_frags, "
        swift_frags="${swift_frags}\"packages\": $(_json_arr "$swift_packages")"
    fi
    if [ -n "$swift_lint_config" ]; then
        [ -n "$swift_frags" ] && swift_frags="$swift_frags, "
        swift_frags="${swift_frags}\"lint\": { \"mode\": \"strict\", \"config\": \"$(_json_str "$swift_lint_config")\" }"
    fi
    # DevelopmentTeam is deliberately NEVER added here anymore -- a
    # verified team goes to the per-machine .claude/signing.local file
    # (above), never into this git-tracked config. swift.developmentTeam
    # stays a real, readable config key (gate.sh's explicit-override/legacy
    # resolution layer, docs/config-spec.md "Signing") -- generate just
    # never WRITES it.
    [ -n "$swift_frags" ] && _add "\"swift\": { $swift_frags }"
fi

_render_config() {
    local body="" first=1 frag
    while IFS= read -r frag; do
        [ -z "$frag" ] && continue
        if [ "$first" = 1 ]; then body="  $frag"; first=0
        else body="$body,
  $frag"
        fi
    done <<EOF
$fragments
EOF
    printf '{\n%s\n}\n' "$body"
}

# config_path was resolved early (right after the self-anchoring
# cd) so refresh mode's overlay helpers could read it back -- reused as-is.
# shellcheck disable=SC2034 # consumed by name through _write_or_refresh
new_config=$(_render_config)

# Refresh starts from the committed config: every committed key stays as it is,
# at any depth, unless an answer names it or the generator decided it (both in
# _ig_drop, which take the rendered value, or no key when the render omits it);
# a rendered key the committed config lacks is added. Objects merge key by key.
_ig_json_awk="$_ig_lib_dir/adopt-json.awk"
_ig_drop=""
_ig_drop_if_answered() {
    [ -n "$(_answer "$1")" ] || return 0
    shift
    _ig_drop="$_ig_drop $*"
}
_ig_drop_if_answered CARD_PREFIX cardPrefixes
_ig_drop_if_answered KANBAN_SOURCE kanban.source
_ig_drop_if_answered KANBAN_REPO kanban.repo
_ig_drop_if_answered GATE_TEST gate.test gate.stampCommands
_ig_drop_if_answered GATE_MERGE gate.merge
_ig_drop_if_answered PR_REQUIRES_TESTS gate.prRequires
_ig_drop_if_answered WORKTREE_REQUIRED worktree.required
_ig_drop_if_answered MEMORY_SHARED memory.shared
_ig_drop_if_answered SWARM_MAX_AGENTS swarm.maxAgents
_ig_drop_if_answered REVIEW_MAX_ROUNDS review.maxRounds
_ig_drop_if_answered REVIEW_ON_CAP review.onCap
_ig_drop_if_answered CADENCE_PRESET cadence.reflect.mode cadence.groom.mode cadence.archReview.mode cadence.harvest.mode
case "$cadence_preset" in
    (default|off) _ig_drop="$_ig_drop cadence.reflect.merges cadence.groom.merges cadence.archReview.merges cadence.harvest.merges" ;;
esac
for _cd in "reflect REFLECT" "groom GROOM" "archReview ARCHREVIEW" "harvest HARVEST"; do
    set -- $_cd
    _ig_drop_if_answered "CADENCE_$2_MODE" "cadence.$1.mode"
    _ig_drop_if_answered "CADENCE_$2_MERGES" "cadence.$1.merges"
done
_ig_drop_if_answered AGENTS_MD instructions.agentsMd
_ig_drop_if_answered MIN_PLUGIN_VERSION minPluginVersion
_ig_drop_if_answered SWIFT_SCHEME swift.scheme
_ig_drop_if_answered SWIFT_PROJECT swift.project
_ig_drop_if_answered SWIFT_PACKAGES swift.packages
_ig_drop_if_answered SWIFT_LINT_CONFIG swift.lint.config
_ig_drop_if_answered COVERAGE_TOOL gate.coverage.command gate.coverage.floor gate.coverage.reason
_ig_drop_if_answered COVERAGE_FLOOR gate.coverage.floor
_ig_drop_if_answered COVERAGE_REASON gate.coverage.reason
_ig_drop_if_answered COVERAGE_COMMAND gate.coverage.command
# A committed prRequires without tests-green yields to the default once a test command is set.
if [ -n "$gate_test" ]; then
    case "$(_ig_existing gate.prRequires)" in
        (''|*'"tests-green"'*) ;;
        (*) _ig_drop="$_ig_drop gate.prRequires" ;;
    esac
fi

# _ig_merge_add <key> <raw-value> -- appends to the calling _ig_merge_obj's locals.
_ig_merge_add() {
    case "$2" in (*"$_ig_nl"*) _im_multi=1 ;; esac
    if [ "$_im_first" = 1 ]; then _im_first=0
        _im_inl="\"$(_json_str "$1")\": $2"
        _im_ml="$_im_ind\"$(_json_str "$1")\": $2"
    else
        _im_inl="$_im_inl, \"$(_json_str "$1")\": $2"
        _im_ml="$_im_ml,$_ig_nl$_im_ind\"$(_json_str "$1")\": $2"
    fi
}
# _ig_why <reason> -- records why the merge stopped, for the refusal line; rc 1.
_ig_why() { printf '%s' "$1" > "${_ig_mtmp:?}/why"; return 1; }
# _ig_get <key> <file> -- the key's raw value; the key reaches awk through the
# environment because -v would rewrite its backslash escapes.
_ig_get() { IG_KEY="$1" awk -v mode=get -f "${_ig_mtmp:?}/key.awk" -f "$_ig_json_awk" "$2" 2>/dev/null; }
# _ig_keys <file> -- the object's keys, rc 1 when it does not split or a key repeats.
_ig_keys() {
    local out
    out=$(awk -v mode=keys -f "$_ig_json_awk" "$1" 2>/dev/null) || return 1
    [ -z "$(printf '%s\n' "$out" | grep . | sort | uniq -d)" ] || return 1
    printf '%s\n' "$out"
}
# _ig_plain_keys <file> -- rc 1 when any object key, at any depth, is empty or
# holds a backslash or a control character: the merge could not carry it back.
_ig_plain_keys() {
    LC_ALL=C awk '
        { S = S $0 "\n" }
        END {
            for (i = 1; i < 32; i++) CTL = CTL sprintf("%c", i)
            L = length(S); P = 1
            while (P <= L) {
                if (substr(S, P, 1) != "\"") { P++; continue }
                bad = 0; P++; n = P
                while (P <= L) {
                    c = substr(S, P, 1)
                    if (c == "\\") { bad = 1; P += 2; continue }
                    if (c == "\"") break
                    if (index(CTL, c)) bad = 1
                    P++
                }
                if (P == n) bad = 1
                P++
                while (P <= L && index(" \t\r\n", substr(S, P, 1))) P++
                if (bad && substr(S, P, 1) == ":") exit 1
            }
        }' "$1"
}
# _ig_reader_ok <json-text> -- rc 1 when the hooks' path reader reports a parse error.
_ig_reader_ok() {
    _devloop_awk_getpath "$1" __devloop_init_parse_probe__ >/dev/null 2>&1
    [ "$?" -ne 2 ]
}
# _ig_merge_obj <committed-file> <rendered-file> <dotted-prefix> <depth> -- the merged object's text.
_ig_merge_obj() {
    local cf="$1" rf="$2" pre="$3" depth="$4" ck rk k p craw rraw r raw d i=0
    local _im_inl="" _im_ml="" _im_first=1 _im_multi=0 _im_ind=""
    ck=$(_ig_keys "$cf") || _ig_why "${pre:-the top-level object} repeats a key or does not split into keys" || return 1
    rk=$(_ig_keys "$rf") || _ig_why "the generated ${pre:-config} does not split into unique keys" || return 1
    while [ "$i" -le "$depth" ]; do _im_ind="$_im_ind  "; i=$((i + 1)); done
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        p="${pre:+$pre.}$k"
        craw=$(_ig_get "$k" "$cf") || _ig_why "$p could not be read back" || return 1
        rraw=""
        if printf '%s\n' "$rk" | grep -Fqx -- "$k"; then
            rraw=$(_ig_get "$k" "$rf") || _ig_why "the generated $p could not be read back" || return 1
        fi
        case " $_ig_drop " in
            (*" $p "*) [ -n "$rraw" ] && _ig_merge_add "$k" "$rraw"; continue ;;
        esac
        raw="$craw"
        r="$rraw"
        # an answered key inside an object the render omits still has to leave it
        [ -z "$r" ] && case "$_ig_drop " in (*" $p."*) r='{}' ;; esac
        case "$craw" in
            ('{'*) case "$r" in ('{'*)
                if [ "$craw" != "$r" ]; then
                    printf '%s\n' "$craw" > "${_ig_mtmp:?}/c$((depth + 1))"
                    printf '%s\n' "$r" > "${_ig_mtmp:?}/r$((depth + 1))"
                    raw=$(_ig_merge_obj "$_ig_mtmp/c$((depth + 1))" "$_ig_mtmp/r$((depth + 1))" "$p" $((depth + 1))) || return 1
                    [ "$raw" = '{}' ] && [ -z "$rraw" ] && continue
                fi ;; esac ;;
            (*) for d in $_ig_drop; do
                    case "$d" in ("$p".*)
                        note "$config_path keeps its committed $p, which is not an object, so the answer for $d ($(_devloop_awk_getpath "$new_config" "$d" 2>/dev/null || printf 'the default')) was not applied" ;;
                    esac
                done ;;
        esac
        _ig_merge_add "$k" "$raw"
    done <<IGCKEOF
$ck
IGCKEOF
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        printf '%s\n' "$ck" | grep -Fqx -- "$k" && continue
        raw=$(_ig_get "$k" "$rf") || _ig_why "the generated ${pre:+$pre.}$k could not be read back" || return 1
        _ig_merge_add "$k" "$raw"
    done <<IGRKEOF
$rk
IGRKEOF
    if [ "$_im_first" = 1 ]; then printf '{}'
    elif [ "$depth" -gt 0 ] && [ "$_im_multi" = 0 ]; then printf '{ %s }' "$_im_inl"
    else printf '{\n%s\n%s}' "$_im_ml" "${_im_ind#  }"
    fi
}
# _ig_merged_ok <merged-text> -- the merged config parses for the hooks and its
# top-level keys are the committed ones, plus generated ones, minus dropped ones.
_ig_merged_ok() {
    local ck rk mk k
    _ig_reader_ok "$1" || _ig_why "the merged config does not parse" || return 1
    printf '%s\n' "$1" > "${_ig_mtmp:?}/m0"
    mk=$(_ig_keys "$_ig_mtmp/m0") || _ig_why "the merged config does not split into unique keys" || return 1
    ck=$(_ig_keys "$_ig_mtmp/c0") || return 1
    rk=$(_ig_keys "$_ig_mtmp/r0") || return 1
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        printf '%s\n%s\n' "$ck" "$rk" | grep -Fqx -- "$k" || _ig_why "the merged config gained the key $k" || return 1
    done <<IGMKEOF
$mk
IGMKEOF
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        printf '%s\n' "$mk" | grep -Fqx -- "$k" && continue
        if printf '%s\n' "$rk" | grep -Fqx -- "$k"; then _ig_why "the merged config lost the generated key $k"; return 1; fi
        printf '%s\n' "$ck" | grep -Fqx -- "$k" || continue
        case " $_ig_drop " in (*" $k "*|*" $k."*) ;; (*) _ig_why "the merged config lost the committed key $k"; return 1 ;; esac
    done <<IGAKEOF
$ck
$rk
IGAKEOF
}
_ig_nl='
'
# Refresh writes a merged config that keeps every committed key, or nothing:
# the generated config alone would drop the keys it does not generate.
if [ "$mode" = "refresh" ] && [ -n "$_ig_existing_config_json" ]; then
    _ig_mtmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-init-merge.XXXXXX") || die "mktemp failed"
    printf '%s\n' 'BEGIN { key = ENVIRON["IG_KEY"] }' > "${_ig_mtmp:?}/key.awk"
    printf '%s\n' "$_ig_existing_config_json" > "${_ig_mtmp:?}/c0"
    printf '%s' "$new_config" > "${_ig_mtmp:?}/r0"
    _ig_merged=""
    if ! _ig_reader_ok "$_ig_existing_config_json"; then
        _ig_why "it does not parse"
    elif ! _ig_plain_keys "$_ig_mtmp/c0"; then
        _ig_why "a key is empty or holds a backslash or a control character"
    elif _ig_merged=$(_ig_merge_obj "$_ig_mtmp/c0" "$_ig_mtmp/r0" "" 0) && _ig_merged_ok "$_ig_merged"; then
        new_config="$_ig_merged"
        : > "$_ig_mtmp/why"
    fi
    [ -f "$_ig_mtmp/why" ] || _ig_why "the merge failed"
    _ig_reason=$(cat "$_ig_mtmp/why")
    rm -rf "${_ig_mtmp:?}"
    [ -z "$_ig_reason" ] || die "$config_path was left as it is and nothing was written: $_ig_reason -- fix it by hand, then re-run the refresh"
fi

# =============================================================================
# codesign PROBE ("the two-certs gotcha" -- the interview
# picks a candidate team, but init PROBES it with a real 1-file codesign
# smoke test before ever writing it to .claude/signing.local, not to
# swift.developmentTeam directly). A candidate that fails the
# probe is dropped with a WARNING, never written unverified.
# =============================================================================
_probe_signing_team() {
    local team="$1" ids identity_line sha1 tmp probe_log
    command -v security >/dev/null 2>&1 || { note "security not on PATH -- cannot probe signing team '$team', skipping"; return 1; }
    command -v codesign >/dev/null 2>&1 || { note "codesign not on PATH -- cannot probe signing team '$team', skipping"; return 1; }
    ids=$(security find-identity -v -p codesigning 2>/dev/null || true)
    identity_line=$(printf '%s\n' "$ids" | grep -F "($team)" | head -1)
    if [ -z "$identity_line" ]; then
        note "signing team '$team' not found among current codesigning identities -- skipping"
        return 1
    fi
    sha1=$(printf '%s\n' "$identity_line" | grep -oE '[A-F0-9]{40}' | head -1)
    [ -n "$sha1" ] || { note "could not extract a SHA1 identity hash for team '$team' -- skipping"; return 1; }

    tmp=$(mktemp -t devloop-codesign-probe-XXXXXX)
    printf 'dev-loop init codesign probe\n' > "$tmp"
    probe_log="$repo_root/.claude/.codesign-probe.log"
    mkdir -p "$(dirname "$probe_log")"
    {
        echo "=== $(date -u +%FT%TZ) codesign probe: team=$team sha1=$sha1 ==="
        codesign --sign "$sha1" --force "$tmp" 2>&1
        echo "exit=$?"
    } >> "$probe_log" 2>&1
    rc=$(tail -1 "$probe_log" | sed -n 's/^exit=//p')
    rm -f "$tmp" "$tmp.sig" 2>/dev/null
    if [ "$rc" = "0" ]; then
        info "signing team '$team' PROBED ok (1-file codesign smoke passed, sha1=$sha1) -- see $probe_log"
        return 0
    fi
    note "signing team '$team' PROBE FAILED (see $probe_log) -- will NOT be written to .claude/signing.local"
    return 1
}

verified_team=""
if [ -n "$swift_team_candidate" ]; then
    if _probe_signing_team "$swift_team_candidate"; then
        verified_team="$swift_team_candidate"
    fi
fi

# =============================================================================
# .claude/signing.local -- a per-machine, GITIGNORED file (never
# .claude/maxine-agents.json, which is git-tracked by design). Team identities
# are per-developer/per-machine -- persisting a real team id into tracked config is wrong on two
# counts: (a) every developer on a shared repo would keep clobbering each
# other's team on every re-generate, and (b) a public consumer repo would
# publish the owner's team id to anyone who clones it. See
# docs/config-spec.md "Signing" for the full 3-layer resolution gate.sh /
# with-stall-watchdog.sh now read this file through.
#
# UNCONDITIONAL / mode-independent (like the .gitignore-ensure/kanban/
# memory/repos-register steps below): a probed team is offered to
# signing.local on every invocation, fresh/adopt/refresh alike -- it isn't
# a generated ARTIFACT subject to _write_or_refresh's fresh/adopt/refresh
# contract (there is no "regenerate my signing team" use case; there is
# only "a probed team exists, and the file may or may not already have
# one").
#
# Overwrite safety: this file represents ONE developer's own machine
# state, so a re-run must never silently clobber it out from under them.
#   - doesn't exist yet         -> write fresh (mode 0600).
#   - exists, SAME team already -> left untouched.
#   - exists, DIFFERENT team    -> the probed value is DISCARDED; a NOTE is
#     printed and the EXISTING file's team wins, regardless of
#     fresh/adopt/refresh mode -- no init mode's contract is "overwrite a
#     specific developer's own signing choice." Edit the file by hand to
#     change it.
# =============================================================================
if [ -n "$verified_team" ]; then
    signing_local_path="$repo_root/.claude/signing.local"
    if [ ! -e "$signing_local_path" ]; then
        mkdir -p "$(dirname "$signing_local_path")"
        : > "$signing_local_path"
        chmod 600 "$signing_local_path"
        {
            printf '%s\n' "# .claude/signing.local -- per-machine Xcode signing team."
            printf '%s\n' "# Written by /maxine-agents:init. Gitignored on purpose: team"
            printf '%s\n' "# identities are per-developer/per-machine, never a repo property --"
            printf '%s\n' "# see the plugin's docs/config-spec.md \"Signing\". Format: one KEY=VALUE line ('#'"
            printf '%s\n' "# comments and blank lines are ignored by every reader)."
            printf 'DEVELOPMENT_TEAM=%s\n' "$verified_team"
        } >> "$signing_local_path"
        info "wrote $signing_local_path (mode 0600)"
    else
        existing_team=$(sed -n 's/^DEVELOPMENT_TEAM=//p' "$signing_local_path" | head -1)
        if [ "$existing_team" = "$verified_team" ]; then
            info "$signing_local_path already has team $verified_team -- left as-is"
        else
            note "$signing_local_path already exists with a different team ('$existing_team') -- keeping it; probed team '$verified_team' was NOT written (edit $signing_local_path by hand to change it)"
        fi
    fi
fi

_write_or_refresh() {
    # _write_or_refresh <class> <target-path> <new-content-var-name>
    local class="$1" target="$2" content_var="$3" content
    eval "content=\"\${${content_var}}\""
    if [ ! -e "$target" ]; then
        mkdir -p "$(dirname "$target")"
        printf '%s' "$content" > "$target"
        [ "$class" != config ] || printf '\n' >> "$target"
        info "wrote $target"
        return 0
    fi
    if [ "$mode" = "fresh" ]; then
        die "$target already exists -- fresh mode never overwrites; re-run with --refresh=$class to update it"
    fi
    if [ "$mode" = "adopt" ]; then
        note "$target already exists -- adopt mode leaves it alone (mapped, not generated)"
        return 0
    fi
    # refresh mode: always show the diff; only write if this class was named.
    local existing tmp
    existing=$(cat "$target" 2>/dev/null)
    if [ "$existing" = "$content" ]; then
        info "$target already up to date, no diff"
        return 0
    fi
    tmp=$(mktemp -t devloop-init-refresh-XXXXXX)
    printf '%s' "$content" > "$tmp"
    [ "$class" != config ] || printf '\n' >> "$tmp"
    echo "--- diff for $target (class=$class) ---"
    diff -u "$target" "$tmp" || true
    if _refresh_wants "$class"; then
        mv "$tmp" "$target"
        info "refreshed $target"
    else
        rm -f "$tmp"
        note "$target has pending changes above but was NOT written -- pass --refresh=$class (or --refresh=all) to apply"
    fi
}

_write_or_refresh config "$config_path" new_config
[ "${_ig_old_cfg_used:-}" = 1 ] && [ -f "$config_path" ] && info "read the settings from the old .claude/dev-loop.json; delete it once you have checked $config_path"

# Say what is true on disk: PRs are un-gated only when the config now on disk
# carries a prRequires without tests-green; otherwise the answer was not applied.
_ig_disk_req=""
[ -f "$config_path" ] && _ig_disk_req=$(_devloop_getpath "$(cat "$config_path")" merge.requires 2>/dev/null || true)
_ig_disk_cmd=""
if [ -f "$config_path" ]; then
    _ig_disk_cmd=$(_devloop_getpath "$(cat "$config_path")" gate.test 2>/dev/null || true)
    [ -n "$_ig_disk_cmd" ] || _ig_disk_cmd=$(_devloop_getpath "$(cat "$config_path")" gate.merge 2>/dev/null || true)
fi
_ig_req_lacks_gate=0
if [ -n "$_ig_disk_req" ] && ! printf '%s' "$_ig_disk_req" | grep -F '"merge-gate"' >/dev/null 2>&1; then
    _ig_req_lacks_gate=1
fi
if [ "${no_test_gate_pending:-}" = "1" ]; then
    if grep -F '"prRequires": ["review-clean"]' "$config_path" >/dev/null 2>&1; then
        info "no test gate configured -- PRs are not test-gated until gate.test is set (then run /maxine-agents:init --refresh, which restores \"tests-green\" in gate.prRequires)"
        if [ -n "$_ig_disk_cmd" ]; then
            :
        elif [ "$_ig_req_lacks_gate" = 1 ]; then
            note "PRs and merges are gated by review only until gate.test is set and \"merge-gate\" is added back to merge.requires"
        else
            note "merges stay refused until a gate command is set or \"merge-gate\" is removed from merge.requires"
        fi
    else
        info "no-test-gate answer was NOT applied -- the existing config was not written, so gate.prRequires is unchanged; run /maxine-agents:init --refresh=config to apply it"
    fi
fi
if [ -n "$_ig_disk_cmd" ] && [ "$mode" = "refresh" ] && [ "$_ig_req_lacks_gate" = 1 ]; then
    note "merge.requires has no \"merge-gate\" although a gate command is set -- add \"merge-gate\" back to merge.requires so merges are stamped"
fi

# =============================================================================
# Gate entry point -- fresh mode ONLY, and only when Swift + no existing
# entry point (adopt maps whatever TEST_ENTRY_POINTS already found instead).
# =============================================================================
gate_wrapper_path="$repo_root/scripts/test.sh"
_gate_wrapper_content() {
    cat <<'WRAPEOF'
#!/bin/bash
# scripts/test.sh — generated by /maxine-agents:init. Repo-owned and
# regenerable (`/maxine-agents:init --refresh=gate`), NOT hand-edited: it is a
# thin delegator to the swift-gates plugin's parameterized gate.sh when that
# plugin is installed, else `swift test` for a SwiftPM repo; configured via this repo's .claude/maxine-agents.json (see docs/config-spec.md
# swift.* keys). Resolves swift-gates' installPath the same jq-free,
# targeted-extraction way plugins/maxine-agents/scripts/check-plugin-infra.sh
# does (this script runs standalone, outside any Claude Code hook context,
# so it cannot rely on ${CLAUDE_PLUGIN_ROOT} being pre-set).
set -uo pipefail

_installed="${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-$HOME/.claude/plugins/installed_plugins.json}"
_sg_root=""
if [ -f "$_installed" ]; then
    _sg_root=$(awk '
        BEGIN { found = 0 }
        $0 ~ /"swift-gates@/ { found = 1 }
        found { print }
        found && /\]/ { exit }
    ' "$_installed" | grep -o '"installPath"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 \
        | sed -E 's/.*:[[:space:]]*"([^"]*)"/\1/')
fi

_sg_ready=1
if [ -z "$_sg_root" ] || [ ! -x "$_sg_root/scripts/gate.sh" ]; then
    _sg_ready=0
fi

# Self-anchor to THIS repo before running anything: gate.sh resolves which
# repo's .claude/maxine-agents.json it reads from the process cwd (lib/config.sh).
# This wrapper is repo-owned at <repo>/scripts/test.sh, so its own location IS
# the repo; a caller invoking it by absolute path from another repo must not
# leak its cwd into config resolution.
cd "$(cd "$(dirname "$0")/.." && pwd)" || { echo "scripts/test.sh: cannot cd to own repo root" >&2; exit 1; }

if [ "$_sg_ready" = 1 ]; then
    exec "$_sg_root/scripts/gate.sh" "$@"
fi

# Without swift-gates a Swift package still has a gate: its own test run.
if [ -f Package.swift ]; then
    [ -n "$_sg_root" ] && echo "scripts/test.sh: swift-gates is recorded but its gate.sh is not runnable -- falling back to swift test" >&2
    exec swift test "$@"
fi
echo "scripts/test.sh: no swift-gates and no Package.swift at the repo root -- set gate.test in .claude/maxine-agents.json to the command that runs this repo's tests" >&2
exit 1
WRAPEOF
}

if [ "$swift_detected" = "true" ] && [ "$mode" != "adopt" ]; then
    if [ -n "$test_entry_points" ] && [ "$mode" = "fresh" ]; then
        note "existing test entry point(s) found ($test_entry_points) -- skipping scripts/test.sh generation (this is what --adopt is for)"
    else
        # shellcheck disable=SC2034 # consumed by name through _write_or_refresh
        wrapper_content=$(_gate_wrapper_content)
        _write_or_refresh gate "$gate_wrapper_path" wrapper_content
        [ -f "$gate_wrapper_path" ] && chmod +x "$gate_wrapper_path"
    fi
elif [ "$swift_detected" = "true" ] && [ "$mode" = "adopt" ]; then
    note "adopt mode: mapping existing entry point(s) ($test_entry_points) into gate.test -- not generating scripts/test.sh"
fi

# =============================================================================
# a detect token (gate_token, resolved above) maps to a generated
# scripts/test.sh that runs the matching command:
#   Makefile:<target>      -> make <target>
#   package.json:test      -> npm test
#   package.json:<script>  -> npm run <script>
# Those are the only token shapes init-detect.sh emits (Makefile:test,
# package.json:test); the <target>/<script> generalisation is for a
# hand-written answers file. Any other shape, or a target name that make/npm
# could read as an option, is NOT mapped: gate.test is still scripts/test.sh
# and the stub below generates the fail-closed placeholder. Never
# overwrites an existing file (the stub block below then leaves it alone too).
# =============================================================================
_gate_token_cmd() {
    # _gate_token_cmd <token> -> prints the command line, rc 1 for an unmapped shape
    _gt_file="${1%%:*}"
    _gt_name="${1#*:}"
    case "$_gt_name" in
        -*|'') return 1 ;;
    esac
    case "$_gt_file" in
        Makefile|makefile|GNUmakefile) printf 'make %s\n' "$_gt_name" ;;
        package.json)
            if [ "$_gt_name" = "test" ]; then
                printf 'npm test\n'
            else
                printf 'npm run %s\n' "$_gt_name"
            fi
            ;;
        *) return 1 ;;
    esac
}

_gate_token_wrapper_content() {
    # _gate_token_wrapper_content <command-line> <tool>
    cat <<TOKEOF
#!/bin/bash
# scripts/test.sh -- generated by /maxine-agents:init (#249). init-detect.sh found
# this repo's test entry point as '$gate_token', which is neither a path nor a
# command, so init wired gate.test / gate.stampCommands to this thin wrapper
# around it instead. Repo-owned: edit it freely (it is never regenerated over).
set -uo pipefail

# Self-anchor to THIS repo: the wrapper lives at <repo>/scripts/test.sh, so a
# caller invoking it by absolute path from another cwd still runs here.
cd "\$(cd "\$(dirname "\$0")/.." && pwd)" || { echo "scripts/test.sh: cannot cd to own repo root" >&2; exit 1; }

command -v $2 >/dev/null 2>&1 || { echo "scripts/test.sh: '$2' not found on PATH (needed to run: $1)" >&2; exit 127; }

exec $1
TOKEOF
}

if [ -n "$gate_token" ]; then
    _ig_tok_path="$repo_root/scripts/test.sh"
    if [ -e "$_ig_tok_path" ] || [ -L "$_ig_tok_path" ]; then
        note "scripts/test.sh already exists -- not overwriting it with a wrapper for '$gate_token'; gate.test points at the existing file"
    elif _ig_tok_cmd=$(_gate_token_cmd "$gate_token"); then
        mkdir -p "$repo_root/scripts"
        _gate_token_wrapper_content "$_ig_tok_cmd" "${_ig_tok_cmd%% *}" > "$_ig_tok_path"
        chmod +x "$_ig_tok_path"
        info "generated scripts/test.sh -- runs '$_ig_tok_cmd' (from detected entry point '$gate_token')"
    else
        note "no wrapper is known for test entry point '$gate_token' -- falling back to the fail-closed gate stub at scripts/test.sh"
    fi
fi

# =============================================================================
# the gate.test path config just named must exist. The wrapper above is
# Swift-only, so a non-Swift repo (a bare Makefile, say) would get
# gate.test=scripts/test.sh with no such file, and the doctor would
# WARN that it does not exist. When the configured entry point is a plain
# repo-relative path that is absent and nothing above generated it, write a
# stub that fails loud (exit 1 + a message) -- fail closed, never a silent
# green gate. Never overwrites an existing file. Fresh/adopt only: refresh is
# diff-before-overwrite and writes only the classes it is told to. A
# gate.test that is a command line ("make test"), absolute, or a ..-escape is
# not a path init can create (a detect token was already mapped to
# scripts/test.sh by the block above; an UNMAPPED token shape lands here as that
# path and gets this fail-closed stub);
# the character whitelist also keeps the path safe inside the heredoc below.
# =============================================================================
_gate_stub_content() {
    cat <<STUBEOF
#!/usr/bin/env bash
# Generated by /maxine-agents:init (#193) -- a placeholder, not a gate. This repo's
# .claude/maxine-agents.json names this file as gate.test (and gate.stampCommands),
# but init found no test entry point to wire. Replace the body with the
# command that runs this repo's tests (exit non-zero on failure); until then
# it fails closed so an unconfigured gate can never read as green.
echo "gate not configured -- edit $gate_test to run this repo's tests" >&2
exit 1
STUBEOF
}

if [ "$mode" != "refresh" ] && [ -n "$gate_test" ]; then
    _ig_stub_ok=1
    case "$gate_test" in
        /*|*..*|*[!A-Za-z0-9._/-]*) _ig_stub_ok=0 ;;
        # only a path-shaped value names a file; a bare word is a command on PATH
        */*|*.sh) ;;
        *) _ig_stub_ok=0 ;;
    esac
    _ig_stub_path="$repo_root/$gate_test"
    if [ "$_ig_stub_ok" = "1" ] && [ ! -e "$_ig_stub_path" ] && [ ! -L "$_ig_stub_path" ]; then
        mkdir -p "$(dirname "$_ig_stub_path")"
        _gate_stub_content > "$_ig_stub_path"
        chmod +x "$_ig_stub_path"
        info "generated stub $gate_test (no test entry point was found to wire) -- it exits 1 with 'gate not configured' until you edit it to run this repo's tests"
    fi
fi

# =============================================================================
# scripts/coverage.sh from templates/coverage.sh.tmpl, for a chosen
# template kind. The FLOOR is never in the script (it is gate.coverage.floor,
# written above); the script only prints the total on its last stdout line.
# Fresh/adopt only, never over an existing file (repo-owned once written);
# refresh is diff-before-overwrite and leaves it alone. {{TEST_COMMAND}} is
# the gate entry point for the kinds that trace a test run (c-make, kcov,
# bashcov); with no gate entry point the c-make kind falls back to `make test`.
# =============================================================================
_ig_sed_lit() { printf '%s' "$1" | sed 's/[|&\\]/\\&/g'; }
# A value the template puts in shell position becomes one single-quoted word, so
# a `}`, `"`, `$(` or backtick in a detected test command or package dir stays data, not syntax
_ig_shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
case "$coverage_tool" in
c-make|swift-spm|go|cargo-llvm-cov|pytest-cov|kcov|bashcov)
    _ig_cov_path="$repo_root/scripts/coverage.sh"
    _ig_cov_tmpl="$_ig_dir/../templates/coverage.sh.tmpl"
    if [ "$mode" = "refresh" ]; then
        note "refresh mode: scripts/coverage.sh is not regenerated (it is repo-owned; edit it by hand)"
    elif [ -e "$_ig_cov_path" ] || [ -L "$_ig_cov_path" ]; then
        note "scripts/coverage.sh already exists -- not overwriting it; gate.coverage.command points at the existing file"
    elif [ ! -f "$_ig_cov_tmpl" ]; then
        note "templates/coverage.sh.tmpl not found at $_ig_cov_tmpl -- scripts/coverage.sh NOT generated; gate.coverage.command names a missing file until you write it (contract: the last stdout line is one total percentage)"
    else
        # the detected gate test command runs the tests under coverage for every kind that traces
        # a test run (review correctness N4: a Makefile repo need not have a `make test` target);
        # the c-make kind falls back to `make test` inside the template only when there is none
        _ig_cov_test="$gate_test"
        _ig_cov_pkg="${swift_packages%%,*}"; _ig_cov_pkg="${_ig_cov_pkg%%:*}"
        # One value must not carry the other's placeholder (it would be
        # substituted inside the already-quoted word), and a newline cannot ride a sed replacement
        _ig_nl='
'
        for _ig_v in "$_ig_cov_test" "$_ig_cov_pkg"; do
            case "$_ig_v" in
                *'{{'*|*"$_ig_nl"*) die "scripts/coverage.sh not generated: the gate test command or Swift package dir contains '{{' or a newline, which the coverage template cannot carry safely -- rename it or write scripts/coverage.sh by hand" ;;
            esac
        done
        # Never write through a link. scripts/ itself must not be a symlink;
        # the temp file is created O_EXCL by mktemp (a planted link at any name is never followed);
        # the final path must not be a link after the move, and chmod below only runs on a regular file
        if [ -L "$repo_root/scripts" ]; then
            die "scripts/coverage.sh not generated: scripts/ is a symlink -- replace it with a real directory"
        fi
        mkdir -p "$repo_root/scripts"
        _ig_cov_tmp=$(mktemp "$repo_root/scripts/.coverage.sh.XXXXXX") || die "scripts/coverage.sh not generated: mktemp failed in scripts/"
        if ! sed -e "s|{{COVERAGE_KIND}}|$(_ig_sed_lit "$coverage_tool")|g" \
            -e "s|{{SPM_PACKAGE_DIR}}|$(_ig_sed_lit "$(_ig_shq "$_ig_cov_pkg")")|g" \
            -e "s|{{TEST_COMMAND}}|$(_ig_sed_lit "$(_ig_shq "$_ig_cov_test")")|g" \
            "$_ig_cov_tmpl" > "$_ig_cov_tmp"; then
            rm -f "${_ig_cov_tmp:?}"
            die "scripts/coverage.sh not generated: sed failed rendering templates/coverage.sh.tmpl"
        fi
        mv "$_ig_cov_tmp" "$_ig_cov_path" || { rm -f "${_ig_cov_tmp:?}"; die "scripts/coverage.sh not generated: could not move the rendered file into place"; }
        if [ -L "$_ig_cov_path" ] || [ ! -f "$_ig_cov_path" ]; then
            die "scripts/coverage.sh not generated: the result is not a regular file"
        fi
        chmod 755 "$_ig_cov_path"   # mktemp makes it 0600; the generated script was 0755 before the temp file
        info "generated scripts/coverage.sh ($coverage_tool kind, floor ${coverage_floor:-0} in gate.coverage.floor, not in the script) -- run it once; stamp-coverage.sh records the total"
    fi
    ;;
esac

# =============================================================================
# Optional CI workflow from the swift-gates template (placeholder fill).
# =============================================================================
ci_target="$repo_root/.github/workflows/swift-gate.yml"
if [ "$swift_detected" = "true" ] && [ "$ci_generate" = "true" ] && [ "$mode" != "adopt" ]; then
    sg_template_root=$(devloop_plugin_root swift-gates 2>/dev/null || true)
    template=""
    [ -n "$sg_template_root" ] && [ -f "$sg_template_root/templates/ci-swift-gate.yml" ] && template="$sg_template_root/templates/ci-swift-gate.yml"
    if [ -z "$template" ]; then
        note "swift-gates template not found (plugin not installed) -- skipping CI generation"
    else
        pkg_dir="${swift_packages%%,*}"
        pkg_dir="${pkg_dir%%:*}"
        pkg_floor="95"
        case "$swift_packages" in
            *:*) pkg_floor=$(printf '%s' "${swift_packages%%,*}" | sed -n 's/^[^:]*://p') ;;
        esac
        [ -n "$pkg_floor" ] || pkg_floor="95"
        # shellcheck disable=SC2034 # consumed by name through _write_or_refresh
        ci_content=$(sed \
            -e "s|{{SCHEME}}|$(_json_str "$swift_scheme")|g" \
            -e "s|{{XCODE_PROJECT}}|$(_json_str "$swift_project")|g" \
            -e "s|{{SPM_PACKAGE_DIR}}|$(_json_str "$pkg_dir")|g" \
            -e "s|{{COVERAGE_FLOOR}}|$(_json_str "$pkg_floor")|g" \
            -e "s|{{MACOS_DESTINATION}}|platform=macOS|g" \
            "$template")
        _write_or_refresh ci "$ci_target" ci_content
    fi
elif [ "$swift_detected" = "true" ] && [ "$mode" = "adopt" ] && [ "$ci_generate" = "true" ]; then
    note "adopt mode: leaving existing CI as-is, not generating $ci_target"
fi

# =============================================================================
# The AGENTS.md bridge. Claude Code reads CLAUDE.md and never
# AGENTS.md; Codex, Cursor, Copilot and Gemini CLI read AGENTS.md and never
# CLAUDE.md. On the `bridge` stance AGENTS.md is created as a SYMLINK to
# CLAUDE.md: one source of truth, nothing duplicated, and the exact shape
# readiness-apply.sh closes criterion A5 with (agentic-readiness.sh counts a
# symlink either way as bridged). CLAUDE.md itself is written by init.md Step
# 3a right after this script, so the link may briefly dangle -- it resolves
# once Step 3a ran.
#
# Create-if-absent, never overwrite or edit: an existing AGENTS.md (a file or
# a link, dangling or not) is the repo's own and is left as-is. CLAUDE.md is
# resolved PHYSICALLY (lib/resolve-link.sh -- `./AGENTS.md`, an absolute target
# and a multi-hop chain all count) before bridging, and the bridge is skipped
# with a note when it ends at AGENTS.md (the pair would loop and leave no
# readable instruction file) or outside the repo (a committed AGENTS.md ->
# CLAUDE.md link would resolve on this machine only). Part of the `config`
# refresh class: a bare --refresh only reports the missing file,
# --refresh=config (or all) creates it, and a re-run changes nothing. Where
# symlinks are unavailable (ln fails) a one-line pointer file stands in -- a
# non-bridged stand-in readiness A5 does not count; claude-only never writes
# the file and never removes one.
# =============================================================================
if [ "$agents_md" = "bridge" ]; then
    agents_md_path="$repo_root/AGENTS.md"
    # why a bridge to CLAUDE.md cannot be created, judged from where CLAUDE.md
    # physically ends (empty = it can)
    _ig_bridge_skip=""
    if [ -L "$repo_root/CLAUDE.md" ]; then
        _ig_repo_phys=$(cd -P "$repo_root" && pwd -P)
        if _ig_claude_real=$(devloop_resolve_link "$repo_root/CLAUDE.md"); then
            case "$_ig_claude_real" in
                "$_ig_repo_phys/AGENTS.md") _ig_bridge_skip="CLAUDE.md is a symlink that ends at AGENTS.md -- not creating an AGENTS.md link back (the pair would loop and leave no readable instruction file); write AGENTS.md by hand" ;;
                "$_ig_repo_phys"/*) ;;
                *) _ig_bridge_skip="CLAUDE.md is a symlink that ends outside this repo -- not creating an AGENTS.md bridge to it (a committed bridge would resolve on this machine only); write AGENTS.md by hand" ;;
            esac
        else
            _ig_bridge_skip="CLAUDE.md is a symlink that does not resolve (a loop, or a missing directory) -- not creating an AGENTS.md bridge to it"
        fi
    fi
    if [ -e "$agents_md_path" ] || [ -L "$agents_md_path" ]; then
        note "AGENTS.md already exists -- left as-is (init never overwrites an instruction file); if it is a regular file, bridge it with a bare '@AGENTS.md' line in CLAUDE.md"
    elif [ -n "$_ig_bridge_skip" ]; then
        note "$_ig_bridge_skip"
    elif [ "$mode" = "refresh" ] && ! _refresh_wants config; then
        note "AGENTS.md is missing (instructions.agentsMd=bridge) but was NOT created -- pass --refresh=config (or --refresh=all) to create it"
    elif ln -s CLAUDE.md "$agents_md_path" 2>/dev/null; then
        info "wrote $agents_md_path (symlink to CLAUDE.md -- instructions.agentsMd=bridge)"
    elif printf '%s\n' "See CLAUDE.md for this repo's agent instructions." > "$agents_md_path"; then
        note "could not symlink AGENTS.md to CLAUDE.md -- wrote a one-line pointer file at $agents_md_path instead. It is NOT a bridge (readiness A5 does not count a pointer file): symlink it to CLAUDE.md where you can, or bridge it with a bare '@AGENTS.md' line in CLAUDE.md"
    else
        note "could not write $agents_md_path"
    fi
fi

# =============================================================================
# kanban label bootstrap (issues mode) -- idempotent, runs every mode.
# =============================================================================
if [ "$kanban_source" = "issues" ]; then
    kanban_sh="$_ig_dir/kanban.sh"
    if [ -x "$kanban_sh" ]; then
        # mktemp, never a predictable name; the log is kept only when the bootstrap fails
        kinit_log=$(mktemp "${TMPDIR:-/tmp}/devloop-init-kanban.XXXXXX" 2>/dev/null) || kinit_log=""
        if [ -z "$kinit_log" ]; then
            note "cannot create a private temp file (mktemp) -- skipping the label bootstrap (labels can be created lazily by the first card either way)"
        elif KANBAN_ISSUES_REPO="${kanban_repo:-}" "$kanban_sh" init >"$kinit_log" 2>&1; then
            info "kanban-init: label vocabulary bootstrapped ($(printf '%s' "$kanban_repo"))"
            rm -f "$kinit_log"
        else
            note "kanban-init did not complete cleanly -- see $kinit_log (labels can be created lazily by the first card either way)"
        fi
    else
        note "scripts/kanban.sh not found next to init-generate.sh -- skipping label bootstrap"
    fi
fi

# =============================================================================
# Memory durability -- idempotent, runs every mode; only acts when true.
# =============================================================================
if [ "$memory_shared" = "true" ]; then
    mem_dir="$repo_root/.claude/memory"
    mkdir -p "$mem_dir"
    if [ ! -f "$mem_dir/MEMORY.md" ]; then
        printf '%s\n' "# Memory index — one line per topic file; recipes live in the topic files." \
            "" "(seeded by /maxine-agents:init)" > "$mem_dir/MEMORY.md"
        info "seeded $mem_dir/MEMORY.md"
    fi
    setup_script="$_ig_dir/setup-shared-memory.sh"
    if [ -x "$setup_script" ]; then
        CLAUDE_PLUGIN_ROOT="$(cd "$_ig_dir/.." && pwd)" "$setup_script" </dev/null || note "setup-shared-memory.sh reported a problem -- doctor will surface it"
    fi
else
    if [ "$(_answer MEMORY_SHARED)" = "false" ]; then
        note "memory durability declined -- memories will stay machine-local (recorded as memory.shared: false; doctor notes it); this is a visible, not silent, state"
    else
        note "memory durability not enabled -- memories will stay machine-local (doctor will WARN); this is a visible, not silent, state"
    fi
fi

# =============================================================================
# Cross-machine repos.list registration -- idempotent, runs every mode.
# =============================================================================
register_script="$_ig_dir/repos-register.sh"
if [ -x "$register_script" ]; then
    "$register_script" "$repo_root" || note "repos-register.sh reported a problem (non-fatal)"
fi

# =============================================================================
# .gitignore entries -- PATTERNS, not enumerated filenames (a hook such as
# cleanup-agent-worktrees.sh's SubagentStop one writes .claude/.subagentstop.log
# into an initialized consumer -- an unignored tier-c writer an enumerated list
# would not anticipate).
# .claude/.*.log, .claude/.*.jsonl, .claude/.*.tsv cover EVERY tier-c
# machine-state file any current or future hook regenerates (audit/prune/
# sync logs, heartbeat/termination jsonl, the issues-ready cache tsv --
# tests/check-tierc-gitignore-coverage.sh asserts every hook-written
# .claude/. path actually falls inside one of these) without needing a new
# enumerated entry (like the old .claude/.codesign-probe.log line) per
# writer. Kept as literal entries because they aren't <name>.<ext> shaped:
# .claude/.pull-mode (a small state file, no extension),
# .claude/.pr-checks/ -- the tests-green marker DIR hooks/stamp-tests-
# green.sh writes into, and .claude/signing.local --
# the per-machine signing team, which must never be committed.
#
# Everything above is hook-written (plugins/*/hooks/*.sh). A
# DIFFERENT writer class dirties a consumer's tree the same way: command DOCS that
# instruct the session itself to write a sentinel, with no hooks/*.sh
# script ever touching the path. .claude/.expected-branch (the multi-line
# branch-guard sentinel `echo`/`printf`'d per swarm-pull.md/orchestrate.md/
# parallel-lanes.md, read by guard-commit-branch.sh) and .claude/.iteration-
# blocked (the escape-hatch sentinel orchestrate.md/reflect.md tell the
# owner to drop, read by require-worktree.sh) are one-line state files, no
# extension -- literal, same as .pull-mode above. .claude/worktrees/ is the
# worktree ROOT dir itself (`git worktree add <path>` under that root, per
# orchestrate.md step 4's isolation check, docs/orchestrate/implementer-brief.md
# "Verify isolation" / parallel-lanes.md) -- a DIR entry,
# same shape as .pr-checks/ above. tests/check-tierc-gitignore-coverage.sh's
# second mining pass asserts every write-context .claude/ path any
# plugins/maxine-agents/commands/*.md or docs/orchestrate/*.md doc introduces stays covered here too.
# =============================================================================
# The list itself lives in lib/gitignore-ensure.sh (the ONE copy -- adopt-apply.sh
# ensures the same list through the same function; a second copy went stale
# by three entries once this one was extended).
devloop_ensure_gitignore "$repo_root" >/dev/null
info ".gitignore entries ensured"

# =============================================================================
# swift-lsp companion recommendation -- surfaced here as a printed notice; the actual plugin install
# is a user/model action (`/plugin install swift-lsp@claude-plugins-official`),
# not something a generate script can do on its own.
# =============================================================================
swift_lsp_install=$(_answer SWIFT_LSP_INSTALL)
if [ "$swift_detected" = "true" ] && [ "$swift_lsp_install" = "true" ]; then
    info "RECOMMENDATION: install the swift-lsp@claude-plugins-official companion plugin for cross-file Swift code intelligence — run /plugin install swift-lsp@claude-plugins-official. Workspace-root caveat: it must be rooted at the Swift package root and cannot be restarted mid-session — devloop-doctor.sh will keep surfacing this notice until it's installed."
fi

[ "$mode" = "refresh" ] || info "commit the files init wrote (.claude/maxine-agents.json, .gitignore, CLAUDE.md) so the loop's merge checks can read them"
info "done"
exit 0
