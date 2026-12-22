#!/bin/bash
# scripts/agentic-readiness.sh: Score how ready a repository is
# for long-running autonomous Claude Code sessions, and name the exact
# file or command that closes each gap.
#
# Forty-seven criteria (49 points, rubric version 5) across eight families
# that double as maturity rungs, in precedence order:
#   A instructions & knowledge   (Instructed)      A1..A10   12 pts
#   B verification loop          (Verifiable)      B1..B8     8 pts
#   C deterministic enforcement  (Enforced)        C1..C8     8 pts
#   D deterministic tooling      (Tooled)          D1..D7     7 pts
#   E durable state & memory     (Durable)         E1..E5     5 pts
#   F parallelism & isolation    (Parallel)        F1..F2     2 pts
#   G git & collaboration        (Collaborative)   G1..G5     5 pts
#   H self-improvement loop      (Self-improving)  H1..H2     2 pts
# Every criterion's claim, source and exact heuristic is documented in
# docs/agentic-mechanisms/ (README.md + repo-*.md); the ids there and here
# are the SAME stable ids -- never renumbered, never reused (a retired
# criterion keeps its id). This is deliberate: a criterion id is the key a
# ledger row, a filed card and a catalogue entry share.
#
# Measurement only: pure bash + grep/awk/git over the tree, no jq, no test
# execution. The one network read is C7's privacy check: when the
# project pins nothing and a pin is assumed or this plugin is enabled at user
# scope, one cached, time-boxed REST visibility lookup per repository decides
# whether a pin may be written here at all. Judgment (is this CLAUDE.md a contract or a blurb,
# does this finding apply to a library) is the agentic-readiness SKILL's
# job, reading this report. A finding never appears without an action.
#
# Usage: agentic-readiness.sh [--repo-root PATH] [--json | --brief | --actions | --tsv]
#                             [--record [--ledger PATH]]
#                             [--trend [--trend-revs "REV REV ..."]]
#                             [--no-harness] [--no-user-scope] [--assume-pin NAME@MARKETPLACE]...
#                             [--gate] [--floor N] [--require "ID ID ..."]
#   --repo-root    the tree to score; default: the checkout you are in (git
#                  rev-parse --show-toplevel), so a run from a worktree scores
#                  the worktree. The header names the tree (main checkout, or
#                  worktree of <main>), and config is read from that tree.
#   (default)      the full report: per-criterion ok/warn/waived/note lines, family
#                  scores, the score line, findings by priority, info lines.
#   --brief        the tail only (family scores, score, findings).
#   --json         one JSON object (repo_root, rubric, score, max, pct,
#                  label, rung, first_gap, dev_loop_config, families[],
#                  criteria[], findings[], info[]).
#   --actions      findings as a markdown checklist, ready to paste.
#   --tsv          findings as id<TAB>priority<TAB>action<TAB>evidence --
#                  the feed adopt-scan.sh's READINESS family consumes.
#   --record       also append one ledger row (score + the per-criterion
#                  vector) to .claude/.readiness.jsonl (or --ledger PATH).
#                  The vector is what keeps old rows comparable after the
#                  rubric grows: any later view can re-score a row on any
#                  subset of ids.
#   --trend        re-score sampled past revisions under the CURRENT rubric
#                  (release tags, else six evenly spaced commits) and print
#                  one row each; history is re-derived, never trusted from
#                  the ledger.
#   --no-harness   score the bare tree: plugins pinned in .claude/settings.json
#                  are listed, nothing is resolved or credited (what a scan
#                  without the plugin sees).
#   --assume-pin   score as if NAME@MARKETPLACE were pinned; repeatable.
#                  readiness-apply.sh uses it so a dry run sees the findings
#                  the pin will leave. Not a pin: C7 still warns, except as a
#                  privacy waiver, and a waived assumed pin earns
#                  no harness credit.
#   --no-user-scope  never credit a plugin enabled only at user scope (the
#                  machine's ~/.claude/settings.json): the score any clone
#                  and CI reach. --gate implies it, so a floor never depends
#                  on the operator's HOME.
#   --gate         enforce readiness.floor / readiness.require from
#                  .claude/maxine-agents.json; --floor N and --require IDS set them
#                  explicitly. Any of the three arms the gate.
#
# Harness credit (rubric 2): a plugin pinned in .claude/settings.json
# (enabledPlugins) is resolved to its installed directory -- this script's
# OWN plugin first, then installed_plugins.json, the plugin cache, a
# directory marketplace -- and its hooks, skills, commands and watchdogs are
# credited as a FALLBACK on the criteria that measure runtime mechanisms
# (A4 A8 B8 C1 C2 C3 C6 D2 H1 H2). Repo evidence always wins; a credited
# line ends in "(via pinned plugin NAME)". Unresolved pins are noted with
# the install command and never credited.
#
# Exit codes (advisory by default; only an armed gate can fail):
# exit 0  scored, and any armed gate holds
# exit 1  an armed gate (--gate / --floor / --require) is violated
# exit 2  usage error, or --repo-root is not a git work tree
#
# bash-3.2-safe: no associative arrays, no mapfile, no ${var^^}, no process
# substitution, no negative indices; every `case` inside a $( ) uses the
# balanced (pattern) arm form. Paths are compared physically (pwd -P).
set -u

RUBRIC_VERSION=5
RUBRIC_MAX=49

_ar_dir=$(cd "$(dirname "$0")" && pwd)
_ar_self="$_ar_dir/$(basename "$0")"
_ar_lib_dir=$(cd "$_ar_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_ar_lib_dir/config.sh"
# shellcheck source=../lib/redact.sh
. "$_ar_lib_dir/redact.sh"   # the pin-privacy verdict behind C7's waiver
# shellcheck source=../lib/stack-profile.sh
. "$_ar_lib_dir/stack-profile.sh"   # the per-stack advice clauses B4/B6 name
# shellcheck source=../lib/worktree-sweep.sh
. "$_ar_lib_dir/worktree-sweep.sh"   # wts_mark, so the sweep may reclaim a --trend worktree a SIGKILL left

usage() {
    sed -n '/^# Usage:/,/^# bash-3.2-safe/p' "$_ar_self" | sed '$d' | sed 's/^# \{0,1\}//' >&2
    exit 2
}

repo_root=""
mode="report"
do_record=false
ledger=""
do_trend=false
trend_revs=""
harness_enabled=true
no_user_scope=false
assume_pins=""
gate_armed=false
gate_floor=""
gate_require=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo-root) [ -n "${2:-}" ] || usage; repo_root="$2"; shift 2 ;;
        --no-harness) harness_enabled=false; shift ;;
        --no-user-scope) no_user_scope=true; shift ;;
        --assume-pin) [ -n "${2:-}" ] || usage; assume_pins="$assume_pins $2"; shift 2 ;;
        --gate) gate_armed=true; shift ;;
        --floor)
            [ -n "${2:-}" ] || usage
            case "$2" in (*[!0-9]*) echo "agentic-readiness: --floor takes a number, got: $2" >&2; usage ;; esac
            gate_floor="$2"; gate_armed=true; shift 2 ;;
        --require) [ -n "${2:-}" ] || usage; gate_require="$gate_require $(printf '%s' "$2" | tr ',' ' ')"; gate_armed=true; shift 2 ;;
        --json) mode="json"; shift ;;
        --brief) mode="brief"; shift ;;
        --actions) mode="actions"; shift ;;
        --tsv) mode="tsv"; shift ;;
        --record) do_record=true; shift ;;
        --ledger) [ -n "${2:-}" ] || usage; ledger="$2"; shift 2 ;;
        --trend) do_trend=true; shift ;;
        --trend-revs) [ -n "${2:-}" ] || usage; trend_revs="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "agentic-readiness: unknown argument: $1" >&2; usage ;;
    esac
done

# The checkout being changed (show-toplevel), never the main checkout a
# worktree belongs to -- a run from .claude/worktrees/<lane> scores that lane.
[ -n "$repo_root" ] || repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
[ -d "$repo_root" ] || { echo "agentic-readiness: no such directory: $repo_root" >&2; exit 2; }
cd "$repo_root" || exit 2
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "agentic-readiness: not a git work tree: $repo_root" >&2; exit 2; }
repo_root=$(pwd -P)
# config (gate.test, readiness.floor) is read from the scored tree too
if [ "${_MAXINE_AGENTS_ROOT_CACHE:-}" != "$repo_root" ]; then
    unset _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_JSON _MAXINE_AGENTS_CFG_EXISTS
    _MAXINE_AGENTS_ROOT_CACHE="$repo_root"; export _MAXINE_AGENTS_ROOT_CACHE
fi
# which tree: a linked worktree has its own git dir under the common one
scored_tree="main checkout"
_st_gd=$(cd "$(git rev-parse --git-dir 2>/dev/null)" 2>/dev/null && pwd -P)
_st_cd=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)
[ -n "$_st_gd" ] && [ "$_st_gd" != "$_st_cd" ] && scored_tree="worktree of $(dirname "$_st_cd")"
# the ledger is shared machine state: the main checkout's, also from a worktree
# (a lane's copy would be deleted with the lane)
# -- but only when the common dir's parent IS a work-tree root: a submodule's
# common dir is the superproject's .git/modules/<name>, and a --separate-git-dir
# repo keeps it anywhere, so those fall back to the scored tree
_lg_main=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd -P)
if [ -n "$_lg_main" ]; then
    _lg_top=$(git -C "$_lg_main" rev-parse --show-toplevel 2>/dev/null)
    [ -n "$_lg_top" ] && _lg_top=$(cd "$_lg_top" 2>/dev/null && pwd -P)
    [ -n "$_lg_top" ] && [ "$_lg_top" = "$_lg_main" ] || _lg_main=""
fi
[ -n "$ledger" ] || ledger="${_lg_main:-$repo_root}/.claude/.readiness.jsonl"
[ "$gate_armed" = "true" ] && no_user_scope=true

scratch=$(mktemp -d "${TMPDIR:-/tmp}/agentic-readiness.XXXXXX") || exit 2
# a --trend worktree goes with its own registration, never by `git worktree prune`, which would also drop the one of a
# worktree somebody moved; a SIGKILL leaves both, and the worktree sweep removes that trend-* worktree once stale
wt=""
trap '[ -z "$wt" ] || git -C "$repo_root" worktree remove --force "$wt" >/dev/null 2>&1; rm -rf "$scratch"' EXIT

# =============================================================================
# --trend: re-score sampled revisions with THIS rubric, one detached
# worktree each (the init-generate.sh precedent), then the working tree.
# =============================================================================
if [ "$do_trend" = "true" ]; then
    revs="$trend_revs"
    if [ -z "$revs" ]; then
        revs=$(git tag --sort=creatordate 2>/dev/null | tail -6 | tr '\n' ' ')
    fi
    if [ -z "$(printf '%s' "$revs" | tr -d ' ')" ]; then
        total=$(git rev-list --count HEAD 2>/dev/null || echo 0)
        if [ "$total" -gt 1 ]; then
            step=$(( (total - 1) / 5 ))
            [ "$step" -ge 1 ] || step=1
            i=$((total - 1))
            picked=""
            while [ "$i" -gt 0 ]; do
                picked="$(git rev-list --max-count=1 --skip="$i" HEAD 2>/dev/null) $picked"
                i=$((i - step))
            done
            revs="$picked"
        fi
    fi
    echo "== agentic-readiness --trend: $repo_root (rubric $RUBRIC_VERSION) =="
    [ "$gate_armed" = "true" ] && echo "  (gate flags are ignored under --trend)"
    printf '%-14s %-10s %-8s %-6s %s\n' "rev" "date" "score" "pct" "A B C D E F G H"
    n=0
    for rev in $revs; do
        n=$((n + 1))
        wt="$scratch/trend-$n"
        git worktree add --detach -q "$wt" "$rev" >/dev/null 2>&1 || { echo "  (skipped $rev: cannot check out)"; continue; }
        wts_mark "$wt" || true
        out=$("$_ar_self" --repo-root "$wt" --brief 2>/dev/null)
        git worktree remove --force "$wt" >/dev/null 2>&1 || { rm -rf "$wt"; git worktree remove --force "$wt" >/dev/null 2>&1; }
        wt=""
        sc=$(printf '%s\n' "$out" | sed -n 's/^\[readiness\] readiness score: \([0-9]*\/[0-9]*\) (\([0-9]*\) %).*/\1 \2/p' | head -1)
        fam=$(printf '%s\n' "$out" | sed -n 's/^\[readiness\] family scores: //p' | head -1)
        when=$(git log -1 --format=%cs "$rev" 2>/dev/null || git log -1 --format=%cd --date=short "$rev" 2>/dev/null)
        label=$(git describe --tags --exact-match "$rev" 2>/dev/null || git rev-parse --short "$rev" 2>/dev/null)
        printf '%-14s %-10s %-8s %-6s %s\n' "$label" "$when" "${sc%% *}" "${sc#* }%" "$fam"
    done
    out=$("$_ar_self" --repo-root "$repo_root" --brief 2>/dev/null)
    sc=$(printf '%s\n' "$out" | sed -n 's/^\[readiness\] readiness score: \([0-9]*\/[0-9]*\) (\([0-9]*\) %).*/\1 \2/p' | head -1)
    fam=$(printf '%s\n' "$out" | sed -n 's/^\[readiness\] family scores: //p' | head -1)
    printf '%-14s %-10s %-8s %-6s %s\n' "worktree" "$(date -u +%F)" "${sc%% *}" "${sc#* }%" "$fam"
    exit 0
fi

# =============================================================================
# Shared primitives.
# =============================================================================
files="$scratch/files"
find . -maxdepth 5 \( -name .git -o -name node_modules -o -name .build -o -name vendor \
        -o -name DerivedData -o -name Pods -o -name .venv -o -name __pycache__ -o -name dist \
        -o -name target -o -name .worktrees \) -prune -o \( -type f -o -type l \) -print 2>/dev/null \
    | sed 's|^\./||' | LC_ALL=C sort > "$files"

# _ar_has <ERE over relative paths> -- true when any tracked-or-untracked
# file in the depth-4 walk matches.
_ar_has() { grep -qE -e "$1" "$files" </dev/null 2>/dev/null; }
# _ar_first <ERE> -- the first matching relative path.
_ar_first() { grep -E -e "$1" "$files" </dev/null 2>/dev/null | head -1; }
# _ar_count <ERE>
_ar_count() { grep -cE -e "$1" "$files" </dev/null 2>/dev/null | tr -d ' '; }
# _ar_grep_any <ERE> <file>... -- true when any listed EXISTING file matches.
_ar_grep_any() {
    _ga_re="$1"; shift
    for _ga_f in "$@"; do
        [ -f "$_ga_f" ] && grep -qiE -e "$_ga_re" "$_ga_f" </dev/null 2>/dev/null && return 0
    done
    return 1
}
# _ar_grep_in <ERE> <path-ERE> -- true when some repo file whose path matches
# <path-ERE> contains <ERE>; paths are read line by line, so one with a space
# in it is still one path.
_ar_grep_in() {
    _gi_re="$1"
    grep -E -e "$2" "$files" </dev/null > "$scratch/grep_in" 2>/dev/null || return 1
    while IFS= read -r _gi_f; do
        [ -f "$_gi_f" ] && grep -qiE -e "$_gi_re" "$_gi_f" </dev/null 2>/dev/null && return 0
    done < "$scratch/grep_in"
    return 1
}
_ar_lines() { wc -l < "$1" 2>/dev/null | tr -d ' '; }
_ar_json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | LC_ALL=C tr '\t' ' ' | LC_ALL=C tr -d '[:cntrl:]'; }
# _ar_json_list <space-separated words> -> "a","b" (ids and plugin ids only).
_ar_json_list() { printf '%s' "$1" | tr ' ' '\n' | grep . | awk '{ printf "%s\"%s\"", (n++ ? "," : ""), $0 }'; }

# Result rows. bash 3.2 has no associative arrays, so every collection is a
# newline-joined string of TAB-separated records (tabs never appear in the
# messages -- they are written by this script).
rows=""       # id fam ok pts max scored msg
findings=""   # id fam prio effort action evidence sources
infos=""      # id msg
_ar_ok() {    # id fam pts max msg
    rows="${rows}$1	$2	1	$3	$4	1	$5
"
}
_ar_warn() {  # id fam pts max msg prio effort action evidence sources (pts is ignored: a failed criterion scores 0)
    rows="${rows}$1	$2	0	0	$4	1	$5
"
    findings="${findings}$1	$2	$6	$7	$8	$9	${10}
"
}
_ar_waive() {  # id fam max msg -- not passed, 0 points, no finding (C7 privacy waiver)
    rows="${rows}$1	$2	0	0	$3	1	$4
"
}
_ar_note() {  # id msg
    infos="${infos}$1	$2
"
}

cmd_file=""
[ -f CLAUDE.md ] && cmd_file="CLAUDE.md"
[ -z "$cmd_file" ] && [ -f .claude/CLAUDE.md ] && cmd_file=".claude/CLAUDE.md"
agents_file=""
[ -f AGENTS.md ] && agents_file="AGENTS.md"

# --- the launch-loaded instruction set (rubric 2) ----------------------------
# CLAUDE.md plus every @import it reaches (depth <= 4, inside the repo, code
# spans stripped first). @imports load at launch, so a rule that lives in an
# imported file binds exactly like one in the root file: A3, A6, A9, A10, B2,
# B3 and D4 read the whole set. A5's bridge check stays on the root file.
instr_files="$cmd_file"
if [ -n "$cmd_file" ]; then
    _is_frontier="$cmd_file"; _is_depth=0
    while [ -n "$_is_frontier" ] && [ "$_is_depth" -lt 4 ]; do
        _is_next=""
        for _is_f in $_is_frontier; do
            for imp in $(sed 's/`[^`]*`//g' "$_is_f" 2>/dev/null | grep -oE '(^|[[:space:]])@[A-Za-z0-9_./-]+' | sed 's/^[[:space:]]*@//' | sort -u); do
                case "$imp" in (/*|*..*) continue ;; esac
                [ -f "$imp" ] || continue
                [ "$imp" = "$agents_file" ] && continue
                case " $instr_files$_is_next " in (*" $imp "*) continue ;; esac
                _is_next="$_is_next $imp"
            done
        done
        instr_files="$instr_files$_is_next"
        _is_frontier="$_is_next"; _is_depth=$((_is_depth + 1))
    done
fi

settings=".claude/settings.json"
[ -f "$settings" ] || settings=""

# --- harness: what a PINNED plugin provides at runtime (rubric 2) -----------
# A plugin's hooks, skills and commands live under ~/.claude/plugins, never in
# the project tree, so a tree scan under-reports a repo that runs them. Every
# plugin pinned in .claude/settings.json (enabledPlugins "<name>@<mp>": true)
# is resolved to a directory -- this script's OWN plugin first (it ships
# inside maxine-agents, so the running copy IS the pinned copy, in a dev checkout
# and in the install cache alike), then installed_plugins.json, the plugin
# cache, a directory marketplace -- and its files are credited as a FALLBACK
# on the criteria that measure runtime mechanisms. Harness paths are
# absolute and may carry spaces: they live in their own list and are read
# line by line, never splatted.
hfiles="$scratch/hfiles"; : > "$hfiles"
harness_roots=""; harness_unresolved=""; harness_credited=""; harness_via=""
# a marketplace name is a plain token: it reaches a generated shell script and a JSON
# fragment, so anything outside this set is dropped; the whole string is tested, so a
# name spanning several lines is dropped too
_ar_mp_ok() { case "$1" in (''|*[!A-Za-z0-9._-]*) return 1 ;; esac; return 0; }
# _ar_installed_mp <installed-plugins-file> <name> <plugin-root>: the marketplace of the
# installed-plugins entry whose installPath is the running plugin root, else of the only
# "<name>@..." key, else nothing. The lib lookup matches its key by prefix, so a key that
# starts another key is never compared: it could answer with the other key's installPath
_ar_installed_mp() {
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

own_name=""; own_mp=""; own_repo=""
if [ -f "$_ar_dir/../.claude-plugin/plugin.json" ]; then
    own_name=$(_devloop_getpath "$(cat "$_ar_dir/../.claude-plugin/plugin.json")" name 2>/dev/null)
    own_repo=$(_devloop_getpath "$(cat "$_ar_dir/../.claude-plugin/plugin.json")" repository 2>/dev/null | sed 's|^https\{0,1\}://github\.com/||; s|\.git$||; s|/$||')
    # an installed copy lives at <anything>/cache/<marketplace>/<plugin>/<version>:
    # read the marketplace off the path as a string; nothing above the plugin folder is
    # opened, and a checkout that merely sits under a directory named cache derives nothing
    # (its key ends :plugins)
    _ar_root="${_ar_dir%/*}"
    _ar_pd="${_ar_root%/*}"
    case "${_ar_root%/*/*/*}:${_ar_pd##*/}" in
        (*/cache:"$own_name") own_mp="${_ar_pd%/*}"; own_mp="${own_mp##*/}" ;;
    esac
    _ar_mp_ok "$own_mp" || own_mp=""
    if [ -z "$own_mp" ] && [ -n "$own_name" ]; then
        # not an install path: the entry whose installPath is this running copy; failing
        # that the only key for this plugin; with several keys and no match, nothing is guessed
        _ar_ipf="${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-$HOME/.claude/plugins/installed_plugins.json}"
        own_mp=$(_ar_installed_mp "$_ar_ipf" "$own_name" "$_ar_root")
        _ar_mp_ok "$own_mp" || own_mp=""
    fi
fi
# pinned ids: enabledPlugins entries set to true in project settings, plus
# every --assume-pin (which is not a pin: C7 still judges the settings).
settings_pins=""
[ -n "$settings" ] && settings_pins=$(tr -d '\n\t ' < "$settings" | sed -n 's/.*"enabledPlugins":{\([^}]*\)}.*/\1/p' | grep -oE '"[^"]+@[^"]+":true' | sed 's/^"//; s/":true$//' | tr '\n' ' ')

# --- C7 privacy waiver -------------------------------------------------------
# A pin names its marketplace (and extraKnownMarketplaces its repository), so a
# repo that is not provably private never carries a pin into a marketplace that
# is not provably public (lib/redact.sh devloop_redact_pin_verdict: one cached
# REST visibility lookup each, unknown never writes the pin). Asked only when
# the project pins nothing and a candidate exists: an --assume-pin, the
# scanner's own plugin enabled at user scope (~/.claude/settings.json), or the
# scanner's own plugin when .claude/maxine-agents.json says the repo runs it. Such a
# pin is waived -- C7 scores `waived: private marketplace` and no advice names
# the marketplace -- and a waived plugin that IS enabled at user scope is
# credited by the harness like a pin (a waived assumed pin is not), unless
# --no-user-scope / --gate asks for the score every clone reaches.
c7_waive=""; c7_waived_ids=""; user_pins=""
user_settings="$HOME/.claude/settings.json"
if [ "$no_user_scope" != "true" ] && [ -f "$user_settings" ] && [ -n "$own_name" ]; then
    user_pins=$(tr -d '\n\t ' < "$user_settings" | sed -n 's/.*"enabledPlugins":{\([^}]*\)}.*/\1/p' | grep -oE '"[^"]+@[^"]+":true' | sed 's/^"//; s/":true$//' | grep -E "^$own_name@" | tr '\n' ' ')
fi
_cw_own=""
# the own plugin stands in only when nothing else is assumed or enabled: it is the pin
# the C7 note would otherwise advise
[ -f .claude/maxine-agents.json ] && [ -n "$own_name" ] && [ -n "$own_mp" ] && [ -z "$(printf '%s%s' "$assume_pins" "$user_pins" | tr -d ' ')" ] && _cw_own="$own_name@$own_mp"
# the manifest's repository is the home of one marketplace, the plugin's public one (the shipped
# pluginVersion.marketplace, read from the plugin, never the consumer's config); any other
# marketplace's repository comes from the settings files, and with none found it is unknown
pub_mp=$(_devloop_getpath "$(cat "$_ar_dir/../defaults.json" 2>/dev/null)" pluginVersion.marketplace 2>/dev/null)
_ar_mp_ok "$pub_mp" || pub_mp=""
if { [ -z "$settings" ] || ! grep -qE '"(enabledPlugins|extraKnownMarketplaces)"' "$settings"; } && [ -n "$(printf '%s%s%s' "$assume_pins" "$user_pins" "$_cw_own" | tr -d ' ')" ]; then
    for _cw_pid in $(printf '%s %s %s' "$assume_pins" "$user_pins" "$_cw_own" | tr ' ' '\n' | grep . | sort -u); do
        _cw_mp=${_cw_pid#*@}
        if [ -n "$pub_mp" ] && [ "$_cw_mp" = "$pub_mp" ] && [ -n "$own_repo" ]; then
            _cw_repo="$own_repo"
        else
            _cw_repo=$(devloop_redact_marketplace_repo "$_cw_mp" "$user_settings" 2>/dev/null) || _cw_repo=""
        fi
        _cw_v=$(devloop_redact_pin_verdict "$repo_root" "$_cw_repo" 2>/dev/null)
        case "$_cw_v" in (waive:*) c7_waive="${_cw_v#waive:}"; c7_waived_ids="$c7_waived_ids $_cw_pid" ;; esac
    done
fi
_cw_user_credit=""
for _cw_pid in $c7_waived_ids; do
    case " $user_pins " in (*" $_cw_pid "*) _cw_user_credit="$_cw_user_credit $_cw_pid" ;; esac
done
_cw_assume=""
for _cw_pid in $assume_pins; do
    case " $c7_waived_ids " in (*" $_cw_pid "*) ;; (*) _cw_assume="$_cw_assume $_cw_pid" ;; esac
done
harness_pinned=$(printf '%s %s %s' "$settings_pins" "$_cw_assume" "$_cw_user_credit" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ' | sed 's/ $//')
[ -n "$c7_waived_ids" ] && [ -z "$_cw_user_credit" ] && _ar_note C7 "the pin is waived ($c7_waive) and no waived plugin is enabled at user scope here -- enable it at user scope to run its hooks$( [ "$no_user_scope" = "true" ] && printf ' (user scope not credited: --no-user-scope / --gate)')"

# _ar_mp_dir_source <marketplace> -- the path of a `directory` marketplace
# declared in extraKnownMarketplaces (relative paths resolve from the repo).
_ar_mp_dir_source() {
    [ -n "$settings" ] || return 1
    _md_ent=$(tr -d '\n\t ' < "$settings" | grep -oE "\"$1\":\{\"source\":\{[^}]*\}" | head -1)
    printf '%s' "$_md_ent" | grep -q '"source":"directory"' || return 1
    printf '%s' "$_md_ent" | grep -oE '"path":"[^"]*"' | head -1 | sed 's/^"path":"//; s/"$//'
}
# _ar_resolve_plugin <name> <marketplace> -- prints "root	how" or fails.
_ar_resolve_plugin() {
    _rp_root=""; _rp_how=""
    if [ -n "$own_name" ] && [ "$1" = "$own_name" ]; then
        _rp_root=$(cd "$_ar_dir/.." && pwd -P); _rp_how="own"
    fi
    if [ -z "$_rp_root" ]; then
        _rp_root=$(devloop_plugin_root "$1" 2>/dev/null)
        if [ -n "$_rp_root" ] && [ -d "$_rp_root" ]; then _rp_how="installed"; else _rp_root=""; fi
    fi
    if [ -z "$_rp_root" ]; then
        _rp_cache="${CLAUDE_CODE_PLUGIN_CACHE_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/cache}"
        if [ -d "$_rp_cache/$2/$1" ]; then
            # highest version that carries a manifest; no sort -V on macOS,
            # so sort the dotted fields numerically (1.10.0 > 1.9.0).
            _rp_ver=$(ls "$_rp_cache/$2/$1" 2>/dev/null | while IFS= read -r _rp_v; do
                [ -f "$_rp_cache/$2/$1/$_rp_v/.claude-plugin/plugin.json" ] && printf '%s\n' "$_rp_v"
            done | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
            [ -n "$_rp_ver" ] && { _rp_root="$_rp_cache/$2/$1/$_rp_ver"; _rp_how="cache"; }
        fi
    fi
    if [ -z "$_rp_root" ]; then
        _rp_mp=$(_ar_mp_dir_source "$2")
        if [ -n "$_rp_mp" ]; then
            case "$_rp_mp" in (/*) ;; (*) _rp_mp="$repo_root/$_rp_mp" ;; esac
            _rp_src=""
            [ -f "$_rp_mp/.claude-plugin/marketplace.json" ] && _rp_src=$(tr -d '\n\t ' < "$_rp_mp/.claude-plugin/marketplace.json" | grep -oE "\{[^{}]*\"name\":\"$1\"[^{}]*\}" | head -1 | grep -oE '"source":"[^"]*"' | head -1 | sed 's/^"source":"//; s/"$//; s|^\./||')
            [ -n "$_rp_src" ] || _rp_src="plugins/$1"
            [ -d "$_rp_mp/$_rp_src" ] && { _rp_root=$(cd "$_rp_mp/$_rp_src" && pwd -P); _rp_how="directory"; }
        fi
    fi
    [ -n "$_rp_root" ] || return 1
    printf '%s\t%s\n' "$_rp_root" "$_rp_how"
}
if [ "$harness_enabled" = "true" ]; then
    for pid in $harness_pinned; do
        _hp_name=${pid%%@*}; _hp_mp=${pid#*@}
        if _hp_res=$(_ar_resolve_plugin "$_hp_name" "$_hp_mp"); then
            harness_roots="${harness_roots}$pid	${_hp_res%	*}	${_hp_res#*	}
"
            find "${_hp_res%	*}" -maxdepth 4 \( -name .git -o -name node_modules \) -prune -o -type f \
                \( -path '*/hooks/hooks.json' -o -path '*/skills/*/SKILL.md' -o -path '*/skills/*/scripts/*' \
                   -o -path '*/commands/*.md' -o -path '*/agents/*.md' -o -name '*watchdog*' -o -name '*stall*' \) \
                -print 2>/dev/null >> "$hfiles"
        else
            harness_unresolved="$harness_unresolved $pid"
            _ar_note HARNESS "pinned plugin $pid is not installed here -- run: claude plugin install $pid; its hooks, skills and commands are not credited"
        fi
    done
fi
_hv=$(printf '%s' "$harness_roots" | awk -F'\t' 'NF { n++; sub(/@.*/, "", $1); s = s (n > 1 ? ", " : "") $1 } END { printf "%s", s }')
case "$_hv" in ('') ;; (*,*) harness_via="plugins $_hv" ;; (*) harness_via="plugin $_hv" ;; esac
_ar_hhas()   { [ -s "$hfiles" ] && grep -qE -e "$1" "$hfiles" </dev/null 2>/dev/null; }
_ar_hfirst() { grep -E -e "$1" "$hfiles" </dev/null 2>/dev/null | head -1; }
# _ar_hgrep <content ERE> <path ERE> -- true when any harness file whose path
# matches $2 contains $1 (paths are read line by line: they may carry spaces).
_ar_hgrep() {
    [ -s "$hfiles" ] || return 1
    grep -E -e "$2" "$hfiles" </dev/null 2>/dev/null | while IFS= read -r _hg_f; do
        [ -f "$_hg_f" ] && grep -qiE -e "$1" "$_hg_f" </dev/null 2>/dev/null && { echo hit; break; }
    done | grep -q hit
}
# _ar_hrel <abs path> -- "<plugin>/<relative>" for messages.
_ar_hrel() {
    printf '%s' "$harness_roots" | awk -F'\t' -v p="$1" 'NF && index(p, $2 "/") == 1 { n = $1; sub(/@.*/, "", n); print n "/" substr(p, length($2) + 2); exit }'
}
_ar_ok_via() {  # id fam pts max msg -- an ok credited by the pinned harness
    _ar_ok "$1" "$2" "$3" "$4" "$5 (via pinned $harness_via)"
    harness_credited="$harness_credited $1"
}
# harness hook definitions, concatenated for the content probes below
hhooks_cat="$scratch/hhooks"; : > "$hhooks_cat"
grep -E '(^|/)hooks/hooks\.json$' "$hfiles" 2>/dev/null | while IFS= read -r _hf; do [ -f "$_hf" ] && cat "$_hf"; done >> "$hhooks_cat" 2>/dev/null

# hook-bearing files: project settings, any plugin hooks.json, and the
# frontmatter of skills/agents that declare hooks:
hookfiles=""
[ -n "$settings" ] && grep -q '"hooks"' "$settings" 2>/dev/null && hookfiles="$settings"
for hf in $(grep -E '(^|/)hooks/hooks\.json$' "$files"); do hookfiles="$hookfiles $hf"; done
for hf in $(grep -E '(^|/)(skills/[^/]+/SKILL\.md|\.claude/agents/[^/]+\.md)$' "$files"); do
    grep -qE '^hooks:' "$hf" 2>/dev/null && hookfiles="$hookfiles $hf"
done
workflows=$(grep -E '^\.github/workflows/[^/]+\.ya?ml$' "$files")

# =============================================================================
# A. Instructions & knowledge
# =============================================================================
if [ -n "$cmd_file" ]; then
    _ar_ok A1 A 1 1 "instruction file present ($cmd_file, $(_ar_lines "$cmd_file") lines)"
else
    _ar_warn A1 A 1 1 "no CLAUDE.md at the root or under .claude/" P1 S \
        "write CLAUDE.md: run /init, then trim it to commands, rules and the gate (+1 A1)" \
        "neither CLAUDE.md nor .claude/CLAUDE.md exists" "CC-MEM, CC-BP"
fi

if [ -n "$cmd_file" ]; then
    n=$(_ar_lines "$cmd_file")
    if [ "$n" -le 200 ]; then
        _ar_ok A2 A 1 1 "$cmd_file is $n lines (target: under 200)"
    else
        _ar_warn A2 A 1 1 "$cmd_file is $n lines (target: under 200)" P2 S \
            "move reference material out of $cmd_file into deferred files (.claude/rules/<topic>.md with paths:, or a skill); keep the root file under 200 lines (+1 A2)" \
            "$n lines; bloated instruction files get skimmed" "CC-BP, CC-MEM"
    fi
else
    _ar_warn A2 A 1 1 "no instruction file to size" P2 S "write CLAUDE.md first (A1), then keep it under 200 lines (+1 A2)" "no CLAUDE.md" "CC-BP"
fi

# A3: the six core areas GitHub found across 2,500 AGENTS.md files.
areas=0; area_names=""
if [ -n "$cmd_file" ] || [ -n "$agents_file" ]; then
    instr="$scratch/instr"
    cat $instr_files $agents_file > "$instr" 2>/dev/null
    spans=$(grep -oE '`[^`]+`' "$instr" 2>/dev/null | grep -c . | tr -d ' ')
    [ "$spans" -ge 3 ] && { areas=$((areas + 1)); area_names="$area_names commands"; }
    grep -qiE '(^|[^a-z])(test|tests|gate|verify|verification|lint|check)s?([^a-z]|$)' "$instr" && { areas=$((areas + 1)); area_names="$area_names testing"; }
    grep -qiE 'non-negotiable|never |must not|do not |don.t |always ' "$instr" && { areas=$((areas + 1)); area_names="$area_names boundaries"; }
    grep -qiE '(^|[^a-z])(branch|branches|commit|commits|pull request|merge)([^a-z]|$)|(^|[^a-zA-Z])PRs?([^a-zA-Z]|$)' "$instr" && { areas=$((areas + 1)); area_names="$area_names git-workflow"; }
    grep -qiE 'layout|structure|landmark|director(y|ies)|src/|lives in|lives at|where .* live' "$instr" && { areas=$((areas + 1)); area_names="$area_names structure"; }
    grep -qiE 'style|convention|formatting|naming|idiom' "$instr" && { areas=$((areas + 1)); area_names="$area_names style"; }
fi
a3=0
[ "$areas" -ge 1 ] && a3=1
[ "$areas" -ge 3 ] && a3=2
[ "$areas" -ge 5 ] && a3=3
if [ "$a3" -eq 3 ]; then
    _ar_ok A3 A 3 3 "instructions cover $areas/6 core areas ($(printf '%s' "$area_names" | sed 's/^ //'))"
else
    rows="${rows}A3	A	0	$a3	3	1	instructions cover $areas/6 core areas ($(printf '%s' "$area_names" | sed 's/^ //'))
"
    findings="${findings}A3	A	P2	S	add the missing core areas to $([ -n "$cmd_file" ] && printf '%s' "$cmd_file" || printf 'CLAUDE.md'): runnable commands in backticks, the test/gate step, boundaries (never/must not), the git workflow, the repo layout, style conventions (+$((3 - a3)) A3)	$areas/6 areas present:$area_names	GH-BLOG, CC-BP, GH
"
fi

# A4: real deferral (what actually stays out of the launch context).
defer=""
for rf in $(grep -E '^\.claude/rules/[^/]+\.md$' "$files"); do
    grep -qE '^paths:' "$rf" 2>/dev/null && { defer="$defer scoped-rules"; break; }
done
grep -E '/CLAUDE\.md$' "$files" | grep -vqE '^\.claude/CLAUDE\.md$' && defer="$defer nested-CLAUDE.md"
_ar_has '(^|/)skills/[^/]+/SKILL\.md$' && defer="$defer skills"
_ar_has '^\.claude/agents/[^/]+\.md$' && defer="$defer agents"
launch_bytes=0
if [ -n "$cmd_file" ]; then
    for _lb_f in $instr_files; do launch_bytes=$((launch_bytes + $(wc -c < "$_lb_f" | tr -d ' '))); done
    for rf in $(grep -E '^\.claude/rules/[^/]+\.md$' "$files"); do
        grep -qE '^paths:' "$rf" 2>/dev/null || launch_bytes=$((launch_bytes + $(wc -c < "$rf" | tr -d ' ')))
    done
fi
defer_h=""
[ -z "$defer" ] && _ar_hhas '(^|/)skills/[^/]+/SKILL\.md$' && defer_h="$defer_h skills"
[ -z "$defer" ] && _ar_hhas '(^|/)agents/[^/]+\.md$' && defer_h="$defer_h agents"
if [ -n "$defer" ]; then
    _ar_ok A4 A 1 1 "deferred instruction layers present:$(printf '%s' "$defer") (launch-loaded: $launch_bytes bytes)"
elif [ -n "$defer_h" ]; then
    _ar_ok_via A4 A 1 1 "deferred instruction layers present:$defer_h (launch-loaded: $launch_bytes bytes)"
else
    _ar_warn A4 A 1 1 "no deferred instruction layer -- everything an agent reads loads at launch ($launch_bytes bytes)" P2 S \
        "add a path-scoped rule (.claude/rules/<topic>.md with a paths: frontmatter) or package a repeated workflow as .claude/skills/<name>/SKILL.md; @imports organize but do not defer (+1 A4)" \
        "no paths:-scoped rules, nested CLAUDE.md, skills or agents; launch-loaded $launch_bytes bytes" "CC-MEM, AN-SKILLBP"
fi
_ar_note A4 "launch-loaded instruction bytes: $launch_bytes (CLAUDE.md + transitive @imports + unscoped rules)"

# A5: AGENTS.md present AND bridged, within Codex's 32 KiB cap.
if [ -n "$agents_file" ]; then
    bridged=false
    if [ -n "$cmd_file" ] && sed 's/`[^`]*`//g' "$cmd_file" | grep -qE '(^|[[:space:]])@AGENTS\.md([[:space:]]|$)'; then bridged=true; fi
    [ -L CLAUDE.md ] && [ "$(readlink CLAUDE.md)" = "AGENTS.md" ] && bridged=true
    [ -L AGENTS.md ] && [ "$(readlink AGENTS.md)" = "CLAUDE.md" ] && bridged=true
    abytes=0
    for af in $(grep -E '(^|/)AGENTS\.md$' "$files"); do abytes=$((abytes + $(wc -c < "$af" | tr -d ' '))); done
    nested=$(grep -cE '/AGENTS\.md$' "$files" | tr -d ' ')
    if [ "$bridged" = "true" ] && [ "$abytes" -le 32768 ]; then
        _ar_ok A5 A 1 1 "AGENTS.md present and bridged into CLAUDE.md ($abytes bytes, $nested nested)"
    elif [ "$bridged" != "true" ]; then
        _ar_warn A5 A 1 1 "AGENTS.md exists but is not bridged -- two instruction files that drift apart" P2 S \
            "add a bare @AGENTS.md line to CLAUDE.md (or symlink one to the other) so both agents read one source (+1 A5)" \
            "AGENTS.md present; CLAUDE.md carries no @AGENTS.md import and neither file is a symlink to the other" "AGENTSMD, CDX, CC-MEM"
    else
        _ar_warn A5 A 1 1 "AGENTS.md files total $abytes bytes -- over Codex's 32 KiB project_doc_max_bytes" P2 S \
            "trim AGENTS.md below 32 KiB; move reference material to linked docs (+1 A5)" "$abytes bytes across $((nested + 1)) AGENTS.md files" "CDX"
    fi
else
    _ar_warn A5 A 1 1 "no AGENTS.md -- other agents (Codex, Cursor, Copilot, Gemini) get no instructions" P2 S \
        "create AGENTS.md (commands, testing, boundaries) and bridge it: echo '@AGENTS.md' >> CLAUDE.md (+1 A5)" \
        "AGENTS.md absent" "AGENTSMD, CDX, CC-MEM"
fi

# A6: the compaction contract.
c_guid=false; gate_scoped=false
[ -n "$cmd_file" ] && grep -qi 'compact' $instr_files 2>/dev/null && c_guid=true
root_gate=false
[ -n "$cmd_file" ] && grep -qiE 'non-negotiable|never |must not|do not |always ' $instr_files 2>/dev/null && root_gate=true
for rf in $(grep -E '^\.claude/rules/[^/]+\.md$' "$files"); do
    if grep -qE '^paths:' "$rf" 2>/dev/null && grep -qiE 'non-negotiable|never |must not|do not |always ' "$rf" 2>/dev/null && [ "$root_gate" != "true" ]; then
        gate_scoped=true
    fi
done
if [ "$c_guid" = "true" ] && [ "$gate_scoped" != "true" ]; then
    _ar_ok A6 A 1 1 "compaction guidance present; gate rules live in the root file"
else
    ev=""
    [ "$c_guid" != "true" ] && ev="no compaction guidance in ${cmd_file:-CLAUDE.md}"
    [ "$gate_scoped" = "true" ] && ev="${ev:+$ev; }a gate rule lives only in a paths:-scoped rule (dropped at compaction)"
    _ar_warn A6 A 1 1 "compaction contract incomplete -- $ev" P2 S \
        "add to CLAUDE.md: 'When compacting, always preserve the list of modified files, the test command and any open failures'; keep never/must-not rules in the root file, not in paths:-scoped rules (+1 A6)" \
        "$ev" "CC-CTX, CC-BP"
fi

# A7: instructions evolve with the code.
instr_paths="CLAUDE.md AGENTS.md .claude/CLAUDE.md .claude/rules .claude/memory .claude/agents"
total_commits=$(git rev-list --count HEAD 2>/dev/null || echo 0)
active_months=$(git log --since='90 days ago' --format=%cd --date=format:%Y-%m 2>/dev/null | sort -u | tail -3)
instr_months=$(git log --since='90 days ago' --format=%cd --date=format:%Y-%m -- $instr_paths '*SKILL.md' '*/memory/*.md' 2>/dev/null | sort -u)
missing_months=""
for m in $active_months; do
    printf '%s\n' "$instr_months" | grep -qxF "$m" || missing_months="$missing_months $m"
done
last_instr=$(git log -1 --format=%H -- $instr_paths '*SKILL.md' '*/memory/*.md' 2>/dev/null)
behind=0
if [ -n "$last_instr" ]; then
    behind=$(git rev-list --count "$last_instr"..HEAD -- . ':(exclude)*.md' ':(exclude).claude/*' 2>/dev/null || echo 0)
fi
if [ "$total_commits" -lt 5 ]; then
    _ar_ok A7 A 1 1 "too young to judge ($total_commits commits) -- instruction evolution granted"
elif [ -n "$active_months" ] && [ -z "$missing_months" ]; then
    _ar_ok A7 A 1 1 "instructions changed in every active month of the last 90 days ($(printf '%s' "$active_months" | tr '\n' ' '| sed 's/ $//'))"
elif [ -n "$last_instr" ] && [ "$behind" -lt 30 ]; then
    _ar_ok A7 A 1 1 "instructions are fresh: $behind code commits since they last changed"
else
    ev="no instruction change in:$(printf '%s' "$missing_months"); $behind code commits since the last instruction change"
    [ -z "$last_instr" ] && ev="instruction files never committed"
    _ar_warn A7 A 1 1 "instructions are not evolving -- $ev" P2 S \
        "promote what the last $behind commits taught you into CLAUDE.md rules, hooks or scripts; every correction becomes a durable line (+1 A7)" \
        "$ev" "BC, MH, BB, CDX-BP"
fi

# A8: skills / agents quality.
# _ar_skill_gap <SKILL.md> <label> -- prints " label(reason)" per problem.
_ar_skill_gap() {
    _sg_l=$(_ar_lines "$1")
    [ "$_sg_l" -gt 500 ] && printf ' %s(%s lines)' "$2" "$_sg_l"
    _sg_d=$(awk 'NR==1 && $0!="---"{exit} NR>1 && /^---/{exit} /^description:/{print}' "$1")
    printf '%s' "$_sg_d" | grep -qiE 'use when|use this|use it|when the user|trigger|whenever|use for|before ' || printf ' %s(description lacks a when-clause)' "$2"
    return 0
}
skill_files=$(grep -E '(^|/)skills/[^/]+/SKILL\.md$' "$files")
agent_files=$(grep -E '^\.claude/agents/[^/]+\.md$' "$files")
hskills=$(grep -E '(^|/)skills/[^/]+/SKILL\.md$' "$hfiles" 2>/dev/null)
if [ -z "$skill_files" ] && [ -z "$agent_files" ]; then
    hbad=""; hcount=0
    while IFS= read -r sf; do
        [ -n "$sf" ] || continue
        hcount=$((hcount + 1))
        hbad="$hbad$(_ar_skill_gap "$sf" "$(_ar_hrel "$sf")")"
    done <<EOF
$hskills
EOF
    if [ "$hcount" -gt 0 ] && [ -z "$hbad" ]; then
        _ar_ok_via A8 A 1 1 "$hcount harness skill(s); descriptions say when, bodies under 500 lines"
    else
        _ar_warn A8 A 1 1 "no skills or subagent definitions" P3 M \
            "package one repeated workflow as .claude/skills/<name>/SKILL.md (third-person description that says WHAT and WHEN; under 500 lines; references one level deep) or define a reviewer in .claude/agents/ (+1 A8)" \
            "no **/skills/*/SKILL.md and no .claude/agents/*.md" "CC-SKILL, AN-SKILLBP"
        [ -n "$hbad" ] && _ar_note HARNESS "no A8 credit from the pinned harness:$hbad"
    fi
else
    bad_skill=""
    for sf in $skill_files; do
        bad_skill="$bad_skill$(_ar_skill_gap "$sf" "$sf")"
    done
    if [ -z "$bad_skill" ]; then
        _ar_ok A8 A 1 1 "$(printf '%s\n' "$skill_files" | grep -c .) skill(s), $(printf '%s\n' "$agent_files" | grep -c .) agent(s); descriptions say when, bodies under 500 lines"
    else
        _ar_warn A8 A 1 1 "skill quality gap:$bad_skill" P3 S \
            "fix each flagged SKILL.md: add a when-to-use clause to the description (third person, what + when) and keep the body under 500 lines (+1 A8)" \
            "$(printf '%s' "$bad_skill" | sed 's/^ //')" "CC-SKILL, AN-SKILLBP"
    fi
fi

# A9: cross-tool instruction files must be bridged, not parallel.
xtool=""
for xt in .cursorrules .cursor/rules .github/copilot-instructions.md .github/instructions .windsurfrules .windsurf/rules .clinerules CONVENTIONS.md GEMINI.md .junie/guidelines.md .rules .roo .continue AGENTS.override.md TEAM_GUIDE.md; do
    [ -e "$xt" ] && xtool="$xtool $xt"
done
if [ -z "$xtool" ]; then
    _ar_ok A9 A 1 1 "no parallel cross-tool instruction files"
else
    unbridged=""
    for xt in $xtool; do
        if [ -n "$cmd_file$agents_file" ] && grep -qF "$xt" $instr_files $agents_file 2>/dev/null; then :; else unbridged="$unbridged $xt"; fi
    done
    if [ -z "$unbridged" ]; then
        _ar_ok A9 A 1 1 "cross-tool files ($(printf '%s' "$xtool" | sed 's/^ //')) are referenced from the instruction file"
    else
        _ar_warn A9 A 1 1 "cross-tool instruction files not bridged:$unbridged" P2 S \
            "make one file the source of truth: import each of$unbridged from CLAUDE.md/AGENTS.md (@path) or fold them in and delete the copies (+1 A9)" \
            "$(printf '%s' "$unbridged" | sed 's/^ //') exist with no reference from CLAUDE.md/AGENTS.md" "CC-MEM, agents-lint"
    fi
fi

# A10: instruction liveness -- every path the instructions name must exist.
if [ -n "$cmd_file$agents_file" ]; then
    refs=$(grep -ohE '`[^`]+`' $instr_files $agents_file 2>/dev/null | sed 's/^`//; s/`$//' | sort -u)
    total_refs=0; missing_refs=""
    while IFS= read -r tok; do
        [ -n "$tok" ] || continue
        first=${tok%% *}
        case "$first" in
            (npm)  # `npm run X` -> package.json scripts
                sub=$(printf '%s' "$tok" | awk '{print $3}')
                [ -n "$sub" ] && [ -f package.json ] && { total_refs=$((total_refs + 1)); grep -qE "\"$sub\"[[:space:]]*:" package.json || missing_refs="$missing_refs $tok"; }
                continue ;;
            (make)
                sub=$(printf '%s' "$tok" | awk '{print $2}')
                [ -n "$sub" ] && [ -f Makefile ] && { total_refs=$((total_refs + 1)); grep -qE "^$sub:" Makefile || missing_refs="$missing_refs $tok"; }
                continue ;;
            (/bin/bash|bash|sh|python3|python|node|ruby)
                first=$(printf '%s' "$tok" | awk '{print $2}') ;;
        esac
        [ -n "$first" ] || continue
        case "$first" in
            (*X.*|*'<'*|*'>'*|*'*'*|*'$'*|*'{'*|*...*|http*|*@*|~*|-*|/*) continue ;;
        esac
        case "$first" in
            (*/*|*.sh|*.md|*.json|*.yml|*.yaml|*.toml|*.py|*.ts|*.js|*.swift|*.rb|*.go|*.rs|*.cfg|*.ini|*.txt) ;;
            (*) continue ;;
        esac
        # Build output and runtime files live under ignored paths
        # (release/, a written config) -- not instructions that went stale
        git check-ignore -q --no-index -- "$first" 2>/dev/null && continue
        total_refs=$((total_refs + 1))
        if [ -e "$first" ]; then :
        else
            case "$first" in
                (*/*) missing_refs="$missing_refs $first" ;;
                (*) grep -qE -e "(^|/)$(printf '%s' "$first" | sed 's/[.[\*^$]/\\&/g')$" "$files" </dev/null 2>/dev/null || missing_refs="$missing_refs $first" ;;
            esac
        fi
    done <<EOF
$refs
EOF
    if [ -z "$missing_refs" ]; then
        _ar_ok A10 A 1 1 "every referenced path resolves ($total_refs path-like references)"
    else
        nmiss=$(printf '%s' "$missing_refs" | wc -w | tr -d ' ')
        _ar_warn A10 A 1 1 "$nmiss of $total_refs referenced paths do not exist:$missing_refs" P1 S \
            "fix or delete the stale references in ${cmd_file:-AGENTS.md}:$missing_refs -- a stale instruction file is worse than none; a run command belongs in a fenced code block, which A10 does not read as a path (+1 A10)" \
            "missing:$missing_refs" "agents-lint, Dosu, Cloudflare"
    fi
else
    _ar_warn A10 A 1 1 "no instruction file to check for liveness" P1 S "write CLAUDE.md first (A1); every path it names must exist (+1 A10)" "no CLAUDE.md/AGENTS.md" "agents-lint"
fi

# =============================================================================
# B. Verification loop
# =============================================================================
entry=""; entry_token=""
gate_test=$(devloop_config gate.test 2>/dev/null || true)
if [ -n "$gate_test" ]; then
    gt_tok=${gate_test%% *}
    case "$gt_tok" in (/*) gt_path="$gt_tok" ;; (*) gt_path="$repo_root/$gt_tok" ;; esac
    [ -e "$gt_path" ] && { entry="$gate_test"; entry_token="$gt_tok"; }
fi
if [ -z "$entry" ]; then
    for cand in scripts/test.sh scripts/test-unit.sh scripts/test-ui.sh tests/run-all.sh test.sh run-tests.sh bin/test; do
        [ -f "$cand" ] && { entry="$cand"; entry_token="$cand"; break; }
    done
fi
if [ -z "$entry" ]; then
    if [ -f Makefile ] && grep -qE '^(test|check):' Makefile; then entry="make test"; entry_token="make test"
    elif [ -f justfile ] && grep -qE '^test:' justfile; then entry="just test"; entry_token="just test"
    elif _ar_has '^Taskfile\.ya?ml$' && grep -qE '^[[:space:]]*test:' Taskfile.y*ml 2>/dev/null; then entry="task test"; entry_token="task test"
    elif [ -f package.json ] && grep -qE '"test"[[:space:]]*:' package.json && ! grep -q 'no test specified' package.json; then entry="npm test"; entry_token="npm test"
    elif { [ -f pyproject.toml ] && grep -qE 'pytest' pyproject.toml; } || [ -f pytest.ini ] || [ -f tox.ini ] || { [ -f setup.cfg ] && grep -q 'tool:pytest' setup.cfg; } || [ -f noxfile.py ]; then entry="pytest"; entry_token="pytest"
    elif [ -f Cargo.toml ]; then entry="cargo test"; entry_token="cargo test"
    elif [ -f go.mod ]; then entry="go test ./..."; entry_token="go test"
    elif [ -f Package.swift ]; then entry="swift test"; entry_token="swift test"
    elif _ar_has '^build\.gradle(\.kts)?$'; then entry="gradle test"; entry_token="gradle test"
    elif [ -f pom.xml ]; then entry="mvn test"; entry_token="mvn test"
    elif [ -f Gemfile ] && [ -d spec ]; then entry="rspec"; entry_token="rspec"
    elif [ -f composer.json ]; then entry="phpunit"; entry_token="phpunit"
    elif [ -f mix.exs ]; then entry="mix test"; entry_token="mix test"
    elif [ -f CMakeLists.txt ] && grep -q enable_testing CMakeLists.txt; then entry="ctest"; entry_token="ctest"
    fi
fi
if [ -n "$entry" ]; then
    _ar_ok B1 B 1 1 "one-command test entry: $entry"
else
    _ar_warn B1 B 1 1 "no one-command test entry point detected" P1 M \
        "create ONE command that runs the whole suite (scripts/test.sh, a Makefile test: target, or the ecosystem runner) -- without it nothing can enforce green-before-done (+1 B1)" \
        "no runner script, Makefile/justfile target, package.json test, pytest/cargo/go/swift/gradle/mvn/rspec/phpunit/mix/ctest manifest" "CC-BP, SW, GH"
fi

if [ -n "$entry_token" ] && [ -n "$cmd_file$agents_file" ] && grep -qF "$entry_token" $instr_files $agents_file 2>/dev/null; then
    _ar_ok B2 B 1 1 "the test command ($entry_token) is named in the instructions"
elif [ -n "$entry_token" ] && [ -n "$cmd_file$agents_file" ] && grep -qF "$(basename "$entry_token")" $instr_files $agents_file 2>/dev/null; then
    _ar_ok B2 B 1 1 "the test command ($(basename "$entry_token")) is named in the instructions"
else
    _ar_warn B2 B 1 1 "the test command is not named in the instructions" P1 S \
        "add to CLAUDE.md: 'Run \`${entry_token:-<test command>}\` before you say you are done' (+1 B2)" \
        "${entry_token:-no test command} not found in ${cmd_file:-CLAUDE.md}${agents_file:+/$agents_file}" "GH, AGENTSMD"
fi

if [ -n "$cmd_file$agents_file" ] && grep -qiE '(single|one|specific|individual|standalone|a particular) (test|check|spec)|(invoked|run|runs|running) standalone|(test|check|spec)s? (individually|on its own|in isolation)|--filter|-k [a-z_]|-run [A-Z]|only-testing|--grep|--testNamePattern|--match|-t [a-z_]' $instr_files $agents_file 2>/dev/null; then
    _ar_ok B3 B 1 1 "single-test invocation documented"
else
    _ar_warn B3 B 1 1 "no single-test invocation documented" P2 S \
        "add the fast path to CLAUDE.md, e.g. 'run a single test with <runner> <selector>' -- prefer single tests over the whole suite for speed (+1 B3)" \
        "no single/one/specific test, --filter, -k, -run, --grep phrasing in the instructions" "CC-BP"
fi

lintre='^(\.eslintrc[^/]*|eslint\.config\.[a-z]+|biome\.json[c]?|\.prettierrc[^/]*|prettier\.config\.[a-z]+|\.swiftlint\.yml|\.swiftformat|ruff\.toml|\.ruff\.toml|\.flake8|mypy\.ini|pyrightconfig\.json|\.golangci\.ya?ml|clippy\.toml|rustfmt\.toml|\.rubocop\.yml|\.editorconfig|\.shellcheckrc|\.clang-format|\.clang-tidy|\.stylelintrc[^/]*|checkstyle\.xml|detekt\.yml|phpcs\.xml[^/]*|\.markdownlint[^/]*|\.hadolint\.ya?ml)$'
# C/C++ style and analysis configs count anywhere in the tree
# (uncrustify, astyle, clang-format, clang-tidy, cppcheck), and so does a
# lint step in a CI workflow (a job running a linter is backpressure too).
lintany='(^|/)(uncrustify\.cfg|\.uncrustify\.cfg|[^/]+\.uncrustify|\.?astylerc|_astylerc|\.clang-format|\.clang-tidy|[^/]+\.cppcheck|cppcheck[^/]*\.(cfg|xml|txt))$'
lintci='(^|[^A-Za-z0-9_-])(cppcheck|clang-tidy|clang-format|uncrustify|astyle|cpplint|shellcheck|eslint|ruff|flake8|pylint|mypy|golangci-lint|swiftlint|rubocop|clippy|hadolint|markdownlint|stylelint|super-linter)([^A-Za-z0-9_]|$)'
linthit=""
_ar_has "$lintre" && linthit="$(_ar_first "$lintre")"
[ -z "$linthit" ] && _ar_has "$lintany" && linthit="$(_ar_first "$lintany")"
[ -z "$linthit" ] && { [ -f pyproject.toml ] && grep -qE '\[tool\.(ruff|black|mypy|pyright|isort)' pyproject.toml; } && linthit="pyproject.toml"
[ -z "$linthit" ] && { [ -f setup.cfg ] && grep -q '\[flake8\]' setup.cfg; } && linthit="setup.cfg [flake8]"
[ -z "$linthit" ] && { [ -f tsconfig.json ] && grep -q '"strict"' tsconfig.json; } && linthit="tsconfig.json strict"
if [ -z "$linthit" ] && [ -n "$workflows" ]; then
    for _lw in $workflows; do
        # comments stripped: a linter named only in a `#` comment runs nothing
        sed 's/#.*//' "$_lw" 2>/dev/null | grep -qiE -e "$lintci" && { linthit="lint step in $_lw"; break; }
    done
fi
if [ -n "$linthit" ]; then
    _ar_ok B4 B 1 1 "linter/formatter/typecheck configuration present ($linthit)"
else
    _ar_warn B4 B 1 1 "no linter, formatter or typecheck configuration" P2 S \
        "add deterministic backpressure: a linter/formatter config for the stack (shellcheckrc, ruff, eslint+prettier, swiftlint, clippy; $(devloop_stack_prof c advice_b4)) and run it in the gate (+1 B4)" \
        "no lint/format/typecheck config file found" "GH, BB"
fi

cire='^(\.github/workflows/[^/]+\.ya?ml|\.gitlab-ci\.yml|\.circleci/config\.yml|Jenkinsfile|\.travis\.yml|azure-pipelines\.yml|bitbucket-pipelines\.yml|\.buildkite/[^/]+|\.drone\.yml|\.woodpecker\.yml)$'
if _ar_has "$cire"; then
    _ar_ok B5 B 1 1 "CI configuration present ($(_ar_first "$cire"))"
else
    _ar_warn B5 B 1 1 "no CI configuration" P2 M \
        "add a CI workflow that runs the test command on every pull request (+1 B5)" "no CI config found" "AGENTSMD, SW"
fi

# rubric 5: a C/C++ build file counts too -- CMakeLists.txt and
# meson.build/meson_options.txt with -Werror, CMake's COMPILE_WARNING_AS_ERROR
# or meson's werror=true
covfiles="codecov.yml .codecov.yml jest.config.js jest.config.ts jest.config.mjs jest.config.cjs package.json pytest.ini pyproject.toml setup.cfg tox.ini .coveragerc Makefile Package.swift CMakeLists.txt meson.build meson_options.txt"
covre='coverageThreshold|fail_under|cov-fail-under|target:[[:space:]]*[0-9]|threshold:[[:space:]]*[0-9]|--max-warnings|-Werror|-D warnings|warnings-as-errors|SWIFT_TREAT_WARNINGS_AS_ERRORS|COMPILE_WARNING_AS_ERROR|werror=true|coverage\.floor|coverageFloor|minimum_coverage|min_coverage|coverage:.*[0-9]'
covhit=""
_ar_grep_any "$covre" $covfiles && covhit="config"
[ -z "$covhit" ] && [ -n "$workflows" ] && _ar_grep_any "$covre" $workflows && covhit="ci"
[ -z "$covhit" ] && _ar_has '\.xcconfig$' && _ar_grep_in 'SWIFT_TREAT_WARNINGS_AS_ERRORS' '\.xcconfig$' && covhit="xcconfig"
[ -z "$covhit" ] && [ -f .claude/maxine-agents.json ] && grep -qiE 'coverage' .claude/maxine-agents.json && covhit="maxine-agents.json"
# rubric 2: a shell gate that runs shellcheck at warning/error severity fails
# the build on warnings -- warnings-as-errors for a bash codebase. Only an
# invocation in COMMAND position counts (line start, optionally after if/
# elif/then/do/!, after ; & | (, or a workflow `run:`), so a fixture string
# inside a test script is not a gate.
[ -z "$covhit" ] && _ar_grep_in '(^[[:space:]]*(if |elif |then |do |! )?|[;&|(][[:space:]]*|run:[[:space:]]*)shellcheck[^|&;]*(-S|--severity[= ])[[:space:]]*(warning|error)' '^(tests?/[^/]+\.sh|scripts/[^/]+\.sh|Makefile|justfile|\.githooks/[^/]+|\.github/workflows/[^/]+\.ya?ml)$' && covhit="shellcheck severity gate"
if [ -n "$covhit" ]; then
    _ar_ok B6 B 1 1 "coverage floor or warnings-as-errors configured ($covhit)"
else
    _ar_warn B6 B 1 1 "no coverage floor and no warnings-as-errors" P2 M \
        "add a numeric gate the agent cannot argue with: a coverage threshold (fail_under / coverageThreshold / --cov-fail-under) or warnings-as-errors in the build ($(devloop_stack_prof c advice_b6)) (+1 B6)" \
        "no threshold or -Werror-style flag in test/build/CI config" "KB, GH, swift-gates"
fi

fitre='^(\.dependency-cruiser\.[a-z]+|\.importlinter|\.golangci\.ya?ml)$|ArchTest|arch\.test\.|architecture\.test\.'
fithit=""
_ar_has "$fitre" && fithit="$(_ar_first "$fitre")"
[ -z "$fithit" ] && _ar_has '^(\.eslintrc[^/]*|eslint\.config\.[a-z]+)$' && _ar_grep_in 'boundaries' '^(\.eslintrc[^/]*|eslint\.config\.[a-z]+)$' && fithit="eslint-plugin-boundaries"
[ -z "$fithit" ] && [ -f setup.cfg ] && grep -q '\[importlinter\]' setup.cfg && fithit="setup.cfg importlinter"
# repo-invariant scripts count only when they check the repo and run
# in the gate. A script readiness-apply generated (it checks readiness, not the
# repo) never counts; the rest count when the gate runner, a Makefile test
# target or a CI workflow runs them -- three of them, or one the instructions
# name (a rule from the instructions, encoded as a check).
if [ -z "$fithit" ]; then
    # executable check scripts only (a .sh with a shebang or +x), never a doc
    _fc_list=$(grep -E '(^|/)tests?/check-[^/]+\.sh$|(^|/)[^/]*invariant[^/]*\.sh$' "$files" </dev/null 2>/dev/null | while IFS= read -r _fc_f; do
        [ -f "$_fc_f" ] || continue
        grep -q 'generated by readiness-apply\.sh' "$_fc_f" 2>/dev/null && continue
        { [ -x "$_fc_f" ] || head -1 "$_fc_f" 2>/dev/null | grep -q '^#!'; } && printf '%s\n' "$_fc_f"
    done)
    _fc_gate=""
    case "$entry_token" in
        ("make test") [ -f Makefile ] && _fc_gate="Makefile" ;;
        ('') ;;
        (*) [ -f "$entry_token" ] && _fc_gate="$entry_token" ;;
    esac
    # a script is run by the gate when a gate file names it, or names a glob
    # that covers it (check-*, *invariant*)
    _fc_gates=""
    for _fc_g in $_fc_gate $workflows; do [ -f "$_fc_g" ] && _fc_gates="$_fc_gates $_fc_g"; done
    _fc_n=0; _fc_wired=""; _fc_named=""
    while IFS= read -r _fc_f; do
        [ -n "$_fc_f" ] || continue
        _fc_b=$(basename "$_fc_f")
        for _fc_g in $_fc_gates; do
            if grep -qF -e "$_fc_b" "$_fc_g" 2>/dev/null \
                || { case "$_fc_b" in (check-*) true ;; (*) false ;; esac && grep -qF 'check-*' "$_fc_g" 2>/dev/null; } \
                || { case "$_fc_b" in (*invariant*) true ;; (*) false ;; esac && grep -qF '*invariant*' "$_fc_g" 2>/dev/null; }; then
                _fc_n=$((_fc_n + 1)); _fc_wired="$_fc_g"
                if [ -z "$_fc_named" ] && [ -n "$cmd_file$agents_file" ] && grep -qF -e "$_fc_b" $instr_files $agents_file 2>/dev/null; then
                    _fc_named="$_fc_f"
                fi
                break
            fi
        done
    done <<EOF2
$_fc_list
EOF2
    if [ "$_fc_n" -ge 3 ]; then
        fithit="$_fc_n repo-invariant checks (tests/check-*.sh) run by $_fc_wired"
    elif [ -n "$_fc_named" ]; then
        fithit="$_fc_named, named in the instructions and run by $_fc_wired"
    fi
fi
if [ -n "$fithit" ]; then
    _ar_ok B7 B 1 1 "architecture fitness / invariant checks present ($fithit)"
else
    _ar_warn B7 B 1 1 "no architecture fitness function or repo-invariant check" P2 M \
        "encode one structural rule as a failing test (dependency-cruiser, import-linter, eslint boundaries, ArchUnit, or a tests/check-<rule>.sh script) so drift fails the gate instead of waiting for review (+1 B7)" \
        "no boundary linter config; no executable tests/check-*.sh invariant that the gate runs (three, or one the instructions name; generated readiness checks do not count)" "BB, InfoQ"
fi

bounded=""
[ -n "$workflows" ] && _ar_grep_any 'timeout-minutes' $workflows && bounded="CI timeout-minutes"
[ -z "$bounded" ] && _ar_grep_any 'timeout|--reruns|retryTimes|rerunFailedTests' pytest.ini pyproject.toml setup.cfg tox.ini jest.config.js jest.config.ts package.json && bounded="test timeouts/retries"
[ -z "$bounded" ] && [ -f .mergify.yml ] && bounded=".mergify.yml"
[ -z "$bounded" ] && _ar_has 'watchdog|stall' && bounded="$(_ar_first 'watchdog|stall')"
bounded_via=false
[ -z "$bounded" ] && _ar_hhas 'watchdog|stall' && { bounded="$(_ar_hrel "$(_ar_hfirst 'watchdog|stall')")"; bounded_via=true; }
if [ -n "$bounded" ] && [ "$bounded_via" = "true" ]; then
    _ar_ok_via B8 B 1 1 "bounded loops: $bounded"
elif [ -n "$bounded" ]; then
    _ar_ok B8 B 1 1 "bounded loops: $bounded"
else
    _ar_warn B8 B 1 1 "no timeout, retry or watchdog policy around the test loop" P2 S \
        "add timeout-minutes to CI jobs and a per-test timeout (pytest-timeout, jest testTimeout, or a stall watchdog) -- an agent must never hang on a command (+1 B8)" \
        "no timeout-minutes in workflows, no test timeout/retry config, no watchdog script" "Mergify, swift-gates"
fi

# =============================================================================
# C. Deterministic enforcement
# =============================================================================
if [ -n "$hookfiles" ]; then
    _ar_ok C1 C 1 1 "hooks configured ($(printf '%s' "$hookfiles" | sed 's/^ //'))"
elif _ar_hhas '(^|/)hooks/hooks\.json$'; then
    _ar_ok_via C1 C 1 1 "hooks configured ($(_ar_hrel "$(_ar_hfirst '(^|/)hooks/hooks\.json$')"))"
else
    _ar_warn C1 C 1 1 "no hooks anywhere (.claude/settings.json, a plugin hooks.json, or skill/agent frontmatter)" P2 M \
        "add .claude/settings.json with a hooks block -- CLAUDE.md is advisory, hooks are deterministic (+1 C1)" "no hook definitions found" "CC-HOOKS"
fi

if [ -n "$hookfiles" ] && _ar_grep_any '"(Stop|PostToolBatch|TaskCompleted)"|^hooks:.*(Stop|PostToolBatch|TaskCompleted)' $hookfiles; then
    _ar_ok C2 C 1 1 "a verifying gate hook is registered (Stop / PostToolBatch / TaskCompleted)"
elif _ar_hgrep '"(Stop|PostToolBatch|TaskCompleted)"|^hooks:.*(Stop|PostToolBatch|TaskCompleted)' '(^|/)hooks/hooks\.json$|SKILL\.md$|(^|/)agents/[^/]+\.md$'; then
    _ar_ok_via C2 C 1 1 "a verifying gate hook is registered (Stop / PostToolBatch / TaskCompleted)"
else
    _ar_warn C2 C 1 1 "no verifying gate hook (Stop / PostToolBatch / TaskCompleted)" P2 M \
        "register a Stop hook that runs ${entry_token:-the test command} and blocks the turn while it is red (it must converge within 8 consecutive blocks) (+1 C2)" \
        "no Stop, PostToolBatch or TaskCompleted hook" "CC-BP, CC-HOOKS"
fi

if [ -n "$hookfiles" ] && { _ar_grep_any '"PostToolUseFailure"' $hookfiles || { _ar_grep_any '"PostToolUse"' $hookfiles && _ar_grep_any 'Edit|Write' $hookfiles; }; }; then
    _ar_ok C3 C 1 1 "failure feedback hook present (PostToolUseFailure, or a PostToolUse hook on edits)"
elif _ar_hgrep '"PostToolUseFailure"' '(^|/)hooks/hooks\.json$' || { _ar_hgrep '"PostToolUse"' '(^|/)hooks/hooks\.json$' && _ar_hgrep 'Edit|Write' '(^|/)hooks/hooks\.json$'; }; then
    _ar_ok_via C3 C 1 1 "failure feedback hook present (PostToolUseFailure, or a PostToolUse hook on edits)"
else
    _ar_warn C3 C 1 1 "no failure-feedback hook" P2 M \
        "add a PostToolUse hook on Edit|Write that runs the formatter/linter, or a PostToolUseFailure hook that feeds the error back (+1 C3)" \
        "no PostToolUseFailure hook and no PostToolUse hook matching Edit|Write" "CC-HOOKS, BB"
fi

if [ -n "$settings" ] && tr -d '\n ' < "$settings" | grep -qE '"(allow|deny)":\[[^]]'; then
    _ar_ok C4 C 1 1 "permissions allow/deny lists configured in $settings"
else
    _ar_warn C4 C 1 1 "no permissions allow/deny lists in project settings" P2 S \
        "add permissions.deny for destructive commands (git push --force, rm -rf, --no-verify) and permissions.allow for read-only ones to .claude/settings.json (+1 C4)" \
        "${settings:-.claude/settings.json absent}: no non-empty allow/deny arrays" "CC-BP, AN-PROMPT"
fi

if { [ -n "$settings" ] && grep -q '"sandbox"' "$settings"; } || _ar_has '^\.devcontainer/' || { [ -f .mcp.json ] && grep -q 'container-use' .mcp.json; }; then
    _ar_ok C5 C 1 1 "sandbox / devcontainer configured"
else
    _ar_warn C5 C 1 1 "no sandbox or devcontainer definition" P2 M \
        "add .devcontainer/devcontainer.json (or sandbox.enabled in settings) so approvals can be dropped safely -- remove one leg of the lethal trifecta (+1 C5)" \
        "no sandbox key in settings, no .devcontainer/, no container-use MCP" "SW, GH, CC-SANDBOX"
fi

if [ -n "$hookfiles" ] && _ar_grep_any '"SessionStart"' $hookfiles; then
    _ar_ok C6 C 1 1 "SessionStart hook present (re-injects context after compaction / on boot)"
elif _ar_hgrep '"SessionStart"' '(^|/)hooks/hooks\.json$'; then
    _ar_ok_via C6 C 1 1 "SessionStart hook present (re-injects context after compaction / on boot)"
else
    _ar_warn C6 C 1 1 "no SessionStart hook" P2 S \
        "add a SessionStart hook (matcher compact) that re-prints the gate command and the current plan after compaction (+1 C6)" \
        "no SessionStart hook registered" "CC-HOOKS"
fi

if [ -n "$settings" ] && grep -qE '"(enabledPlugins|extraKnownMarketplaces)"' "$settings"; then
    _ar_ok C7 C 1 1 "team tooling pinned in $settings"
elif [ -n "$c7_waive" ]; then
    # The pin may not be written here; a user-scope install is the mechanism
    # scored exactly like a warn -- not passed, 0 of 1 point -- so the score, pct,
    # label, --require, first gap and rung are the same whether the verdict came
    # from gh or from no answer; only the line differs, and it carries no finding
    _ar_waive C7 C 1 "waived: $c7_waive -- this repo is not private, so it never pins$(printf '%s' "$c7_waived_ids" | sed 's/@[^ ]*//g'); enable it at user scope (0 of 1 point, no action)"
else
    _ar_warn C7 C 1 1 "no pinned plugins/marketplaces in project settings" P3 S \
        "pin the plugins the loop depends on: enabledPlugins + extraKnownMarketplaces in .claude/settings.json, so every checkout gets the same hooks (+1 C7)" \
        "${settings:-.claude/settings.json absent}: no enabledPlugins/extraKnownMarketplaces" "CC-PLUGINS"
fi
if [ -f .claude/maxine-agents.json ] && [ -n "$own_name" ] && [ -z "$c7_waive" ] && ! printf ' %s ' "$settings_pins" | grep -q " $own_name@"; then
    _ar_note C7 "maxine-agents config (.claude/maxine-agents.json) present without an enabledPlugins pin for $own_name -- its hooks are invisible to this scan and to fresh checkouts; pin $own_name@${own_mp:-<marketplace>} in .claude/settings.json"
fi

sec=""
_ar_has '^(\.gitleaks\.toml|\.secrets\.baseline|\.github/workflows/codeql[^/]*\.ya?ml|\.github/codeql/)' && sec="$(_ar_first '^(\.gitleaks\.toml|\.secrets\.baseline|\.github/workflows/codeql[^/]*\.ya?ml|\.github/codeql/)')"
[ -z "$sec" ] && [ -n "$workflows" ] && _ar_grep_any 'codeql|gitleaks|trufflehog|snyk|trivy|detect-secrets|secret[-_ ]scan' $workflows && sec="CI security scan"
[ -z "$sec" ] && [ -f .pre-commit-config.yaml ] && grep -qiE 'gitleaks|detect-secrets|trufflehog' .pre-commit-config.yaml && sec="pre-commit secret hook"
if [ -n "$sec" ]; then
    _ar_ok C8 C 1 1 "secret/security scanning present ($sec)"
else
    _ar_warn C8 C 1 1 "no secret or security scanning" P3 S \
        "add gitleaks (pre-commit or CI) and enable push protection -- the most common agent accident is a committed secret (+1 C8)" \
        "no gitleaks/detect-secrets/CodeQL/Snyk/Trivy config or workflow" "kodus, agent-ready"
fi

# =============================================================================
# D. Deterministic tooling over prose
# =============================================================================
sdir=""
for d in scripts bin tools script; do [ -d "$d" ] && { sdir="$d"; break; }; done
if [ -n "$sdir" ]; then
    stotal=0; sdoc=0
    for s in $(grep -E "^$sdir/[^/]+\.sh$" "$files"); do
        stotal=$((stotal + 1))
        head -40 "$s" 2>/dev/null | grep -qiE 'usage|--help' && sdoc=$((sdoc + 1))
    done
    if [ "$stotal" -eq 0 ]; then
        for s in $(grep -E "^$sdir/[^/]+$" "$files"); do
            stotal=$((stotal + 1))
            head -40 "$s" 2>/dev/null | grep -qiE 'usage|--help' && sdoc=$((sdoc + 1))
        done
    fi
    if [ "$stotal" -gt 0 ] && [ $((sdoc * 2)) -ge "$stotal" ]; then
        _ar_ok D1 D 1 1 "$sdir/: $sdoc of $stotal scripts carry a usage/--help header"
    else
        _ar_warn D1 D 1 1 "$sdir/: only $sdoc of $stotal scripts carry a usage/--help header" P3 S \
            "give every script in $sdir/ a usage header (or --help) so an agent can use it without reading it (+1 D1)" \
            "$sdoc/$stotal documented" "AN-SKILLBP, AR, cli-agent-lint"
    fi
else
    _ar_warn D1 D 1 1 "no scripts/, bin/ or tools/ directory" P3 M \
        "collect the repo's deterministic operations as self-describing scripts under scripts/ (usage header, non-interactive, exit codes) (+1 D1)" \
        "no tool directory" "AN-SKILLBP, AR"
fi

if _ar_has '(^|/)skills/[^/]+/scripts/' || { [ -n "$skill_files" ] && _ar_grep_any 'Run `' $skill_files; }; then
    _ar_ok D2 D 1 1 "skills ship or invoke scripts for deterministic steps"
elif _ar_hhas '(^|/)skills/[^/]+/scripts/' || _ar_hgrep 'Run `' '(^|/)skills/[^/]+/SKILL\.md$'; then
    _ar_ok_via D2 D 1 1 "skills ship or invoke scripts for deterministic steps"
else
    _ar_warn D2 D 1 1 "no skill bundles a script -- deterministic steps are left to prose" P3 S \
        "move the deterministic part of a workflow into <skill>/scripts/<tool>.sh and have SKILL.md say 'Run \`scripts/<tool>.sh\`' (+1 D2)" \
        "no skills/*/scripts/ and no execute-intent references in SKILL.md files" "AN-SKILLBP"
fi

setup=""
for s in init.sh setup.sh bootstrap.sh bin/setup scripts/setup.sh scripts/setup scripts/bootstrap.sh scripts/dev-setup.sh; do [ -e "$s" ] && { setup="$s"; break; }; done
[ -z "$setup" ] && _ar_has '^scripts/(setup|bootstrap|dev-setup)[^/]*$' && setup="$(_ar_first '^scripts/(setup|bootstrap|dev-setup)[^/]*$')"
[ -z "$setup" ] && [ -f Makefile ] && grep -qE '^(setup|bootstrap|install|dev):' Makefile && setup="Makefile target"
[ -z "$setup" ] && [ -f .devcontainer/devcontainer.json ] && grep -q postCreateCommand .devcontainer/devcontainer.json && setup="devcontainer postCreateCommand"
[ -z "$setup" ] && [ -f .github/workflows/copilot-setup-steps.yml ] && setup="copilot-setup-steps.yml"
if [ -n "$setup" ]; then
    _ar_ok D3 D 1 1 "one-command setup: $setup"
else
    _ar_warn D3 D 1 1 "no setup/init script" P3 S \
        "add scripts/setup.sh (or init.sh / a Makefile setup: target) that installs deps and starts what the tests need -- a fresh context window should not rediscover it (+1 D3)" \
        "no init/setup/bootstrap script, Makefile setup target or devcontainer postCreateCommand" "AN-PROMPT, AN-HARNESS, CDX"
fi

if [ -f .mcp.json ] || { [ -n "$cmd_file$agents_file" ] && grep -qE '(^|[^a-z])gh (pr|issue|api|run|auth)|(^|[^a-z])(aws|gcloud|kubectl|docker) ' $instr_files $agents_file 2>/dev/null; }; then
    _ar_ok D4 D 1 1 "CLI / MCP wiring documented ($([ -f .mcp.json ] && printf '.mcp.json' || printf 'CLI tools in the instructions'))"
else
    _ar_warn D4 D 1 1 "no .mcp.json and no CLI tools named in the instructions" P3 S \
        "name the CLI tools the agent should use (gh, the cloud CLI...) in CLAUDE.md, or add .mcp.json for the few MCPs that earn their context (+1 D4)" \
        "no .mcp.json; no gh/cloud CLI mention" "CC-BP, AR"
fi

tr_hit=""
[ -f Makefile ] && tr_hit="Makefile"
[ -z "$tr_hit" ] && [ -f justfile ] && tr_hit="justfile"
[ -z "$tr_hit" ] && _ar_has '^Taskfile\.ya?ml$' && tr_hit="Taskfile"
if [ -z "$tr_hit" ] && [ -f package.json ]; then
    nscripts=$(awk '/"scripts"[[:space:]]*:/{f=1;next} f&&/^[[:space:]]*}/{exit} f&&/"[^"]+"[[:space:]]*:/{n++} END{print n+0}' package.json)
    [ "$nscripts" -ge 3 ] && tr_hit="package.json scripts ($nscripts)"
fi
if [ -n "$tr_hit" ]; then
    _ar_ok D5 D 1 1 "task-runner surface: $tr_hit"
else
    _ar_warn D5 D 1 1 "no task-runner surface (Makefile, justfile, Taskfile, package.json scripts)" P3 S \
        "add a Makefile or justfile naming every verb (test, lint, setup, run) so instructions can be one line each (+1 D5)" \
        "no Makefile/justfile/Taskfile and fewer than 3 package.json scripts" "check-ai, SW"
fi

manifest=""; lock=""
[ -f package.json ] && { manifest="package.json"; _ar_has '^(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?)$' && lock=yes; }
[ -z "$manifest" ] && { [ -f pyproject.toml ] || [ -f requirements.txt ] || [ -f Pipfile ]; } && { manifest="python"; _ar_has '^(poetry\.lock|uv\.lock|Pipfile\.lock|requirements[^/]*\.txt|pdm\.lock)$' && lock=yes; }
[ -z "$manifest" ] && [ -f Cargo.toml ] && { manifest="Cargo.toml"; [ -f Cargo.lock ] && lock=yes; }
[ -z "$manifest" ] && [ -f go.mod ] && { manifest="go.mod"; [ -f go.sum ] && lock=yes; }
[ -z "$manifest" ] && [ -f Gemfile ] && { manifest="Gemfile"; [ -f Gemfile.lock ] && lock=yes; }
[ -z "$manifest" ] && [ -f Package.swift ] && { manifest="Package.swift"; [ -f Package.resolved ] && lock=yes; }
[ -z "$manifest" ] && [ -f composer.json ] && { manifest="composer.json"; [ -f composer.lock ] && lock=yes; }
pin=""
_ar_has '^(\.tool-versions|mise\.toml|\.mise\.toml|\.nvmrc|\.node-version|\.python-version|\.ruby-version|\.swift-version|flake\.nix|shell\.nix|devbox\.json|Dockerfile|\.go-version)$' && pin="$(_ar_first '^(\.tool-versions|mise\.toml|\.mise\.toml|\.nvmrc|\.node-version|\.python-version|\.ruby-version|\.swift-version|flake\.nix|shell\.nix|devbox\.json|Dockerfile|\.go-version)$')"
env_ok=true
if [ -f .gitignore ] && grep -qE '^\.env($|\.)' .gitignore && ! _ar_has '^\.env\.(example|sample|template)$'; then env_ok=false; fi
if [ -z "$manifest" ] && [ "$env_ok" = "true" ]; then
    _ar_ok D6 D 1 1 "no dependency manifest -- nothing to pin; env contract satisfied"
elif [ -n "$manifest" ] && [ -n "$lock" ] && [ -n "$pin" ] && [ "$env_ok" = "true" ]; then
    _ar_ok D6 D 1 1 "toolchain reproducible: $manifest + lockfile + $pin"
else
    ev=""
    [ -n "$manifest" ] && [ -z "$lock" ] && ev="$manifest has no lockfile"
    [ -n "$manifest" ] && [ -z "$pin" ] && ev="${ev:+$ev; }no toolchain pin (.tool-versions/mise/.nvmrc/.python-version/flake.nix/Dockerfile)"
    [ "$env_ok" != "true" ] && ev="${ev:+$ev; }.env is ignored but no .env.example declares the variables"
    _ar_warn D6 D 1 1 "environment not reproducible -- $ev" P3 S \
        "commit the lockfile, pin the toolchain (.tool-versions or mise.toml), and add .env.example naming every variable without values (+1 D6)" "$ev" "kodus, check-ai"
fi

# D7 (rubric 3): ships or uses a Claude Code mod. Per the mods
# reference (https://code.claude.com/docs/en/plugins/mods/reference.md, "Files"):
# a mod is a plugin directory whose `hooks/hooks.json` holds `modules`, an array
# with one path (relative to hooks.json) to the hooks module, a .js .mjs .cjs
# .jsx .ts .mts .cts or .tsx file; `.claude-plugin/plugin.json` is the manifest
# and mods add no required fields to it. Detection reads those files and
# nothing else (no `claude plugin validate`, no network): credited when a
# plugin in the tree, or a plugin pinned in .claude/settings.json, declares
# `modules` AND the named module file exists AND the manifest exists. A
# declaration that does not resolve earns no credit and says why -- the point
# is binary, like every 1-point criterion.
# `modules` must hold exactly one path (the first "modules" array in the file is
# judged); a hooks.json under tests/, test/ or fixtures/ is test data, and a
# symlinked file, or one resolving outside the tree, is skipped. D7 is OPTIONAL
# for the maturity ladder: it counts toward the score but never names the rung
# or the first gap (a repo whose only gap is a mod is at the top rung).
# _ar_mod_probe <hooks.json> -- 0: a working mod (sets mod_name, mod_module);
# 1: not a mod (no `modules`); 2: declares `modules` that do not resolve
# (sets mod_problem).
_ar_mod_probe() {
    mod_name=""; mod_module=""; mod_problem=""
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    # a hooks.json that resolves outside the scanned tree is not this repo's (a committed symlink must not
    # make the scan read, or echo, a file elsewhere on the machine)
    _mp_hd=$(dirname "$1"); _mp_pd=$(dirname "$_mp_hd")
    if [ -n "${2:-}" ]; then
        _mp_phys=$(cd "$_mp_hd" 2>/dev/null && pwd -P) || return 1
        case "$_mp_phys/" in ("$2"/*) ;; (*) return 1 ;; esac
        _mp_phys=$(cd "$_mp_pd/.claude-plugin" 2>/dev/null && pwd -P)
        case "$_mp_phys/" in ("$2"/*) ;; (*) _mp_phys="" ;; esac
    fi
    # the FIRST "modules" array (awk match() is leftmost; [^]]* stops at its own bracket); only line breaks and
    # tabs are dropped, so a path with a space in it survives
    _mp_arr=$(tr -d '\n\r\t' < "$1" 2>/dev/null | awk '{ if (match($0, /"modules"[ ]*:[ ]*\[[^]]*\]/)) print substr($0, RSTART, RLENGTH) }')
    [ -n "$_mp_arr" ] || return 1
    _mp_n=$(printf '%s' "$_mp_arr" | sed 's/^[^[]*\[//' | grep -oE '"[^"]*"' | grep -c . | tr -d ' ')
    if [ "$_mp_n" -ne 1 ]; then
        mod_problem="$1: exactly one module path expected in modules, found $_mp_n"; return 2
    fi
    _mp_decl=$(printf '%s' "$_mp_arr" | sed 's/^[^[]*\[//' | grep -oE '"[^"]*"' | head -1 | sed 's/^"//; s/"$//')
    # shellcheck disable=SC2034 # part of the probe's stated results; no caller reads it today
    mod_module="$_mp_decl"
    case "$_mp_decl" in
        ('') mod_problem="$1: empty module path in modules"; return 2 ;;
        (/*|*..*) mod_problem="$1: modules path $_mp_decl must be relative and stay inside the plugin"; return 2 ;;
        (*.js|*.mjs|*.cjs|*.jsx|*.ts|*.mts|*.cts|*.tsx) ;;
        (*) mod_problem="$1: module $_mp_decl is not a .js/.mjs/.cjs/.jsx/.ts/.mts/.cts/.tsx file"; return 2 ;;
    esac
    [ -f "$_mp_hd/$_mp_decl" ] && [ ! -L "$_mp_hd/$_mp_decl" ] || { mod_problem="$1: module $_mp_decl does not exist"; return 2; }
    [ -f "$_mp_pd/.claude-plugin/plugin.json" ] && [ ! -L "$_mp_pd/.claude-plugin/plugin.json" ] && { [ -z "${2:-}" ] || [ -n "$_mp_phys" ]; } \
        || { mod_problem="$1: no .claude-plugin/plugin.json beside hooks/"; return 2; }
    # the name is repo-controlled and JSON-decoded (\u001b becomes a raw ESC): keep only plugin-name
    # characters, so it can reach the terminal and --json as plain text, and never splits on a space
    mod_name=$(_devloop_getpath "$(cat "$_mp_pd/.claude-plugin/plugin.json")" name 2>/dev/null | LC_ALL=C tr -cd 'A-Za-z0-9._@-')
    [ -n "$mod_name" ] || mod_name=$(basename "$_mp_pd" | LC_ALL=C tr -cd 'A-Za-z0-9._@-')
    [ -n "$mod_name" ] || mod_name="plugin"
    return 0
}
_ar_uniq() { printf '%s' "$1" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ' | sed 's/ $//'; }
mods_found=""; mods_broken=""; mods_tested=""
# a hooks.json under a tests/, test/ or fixtures/ path segment is test data, not a shipped mod
grep -E '(^|/)hooks/hooks\.json$' "$files" 2>/dev/null | grep -vE '(^|/)(tests?|fixtures)/' > "$scratch/mod_hooks"
while IFS= read -r _mh; do
    [ -n "$_mh" ] || continue
    _ar_mod_probe "$_mh" "$repo_root"; _mr=$?
    if [ "$_mr" -eq 0 ]; then
        mods_found="$mods_found $mod_name"
        [ -n "$(find "$(dirname "$(dirname "$_mh")")" -maxdepth 3 \( -name '*.test.ts' -o -name '*.test.tsx' \) -print 2>/dev/null | head -1)" ] && mods_tested="$mods_tested $mod_name"
    elif [ "$_mr" -eq 2 ]; then
        mods_broken="${mods_broken:+$mods_broken; }$(printf '%s' "$mod_problem" | LC_ALL=C tr -d '[:cntrl:]')"
    fi
done < "$scratch/mod_hooks"
mods_via=""
if [ -z "$mods_found" ] && [ -s "$hfiles" ]; then
    grep -E '(^|/)hooks/hooks\.json$' "$hfiles" > "$scratch/mod_hhooks" 2>/dev/null
    while IFS= read -r _mh; do
        [ -n "$_mh" ] || continue
        _ar_mod_probe "$_mh" && mods_via="$mods_via $mod_name"
    done < "$scratch/mod_hhooks"
fi
if [ -n "$mods_found" ]; then
    _ar_ok D7 D 1 1 "ships a Claude Code mod: $(_ar_uniq "$mods_found")"
    [ -n "$mods_tested" ] && _ar_note INFO "mod tests present (claude plugin test): $(_ar_uniq "$mods_tested")"
elif [ -n "$mods_via" ]; then
    _ar_ok_via D7 D 1 1 "uses a Claude Code mod: $(_ar_uniq "$mods_via")"
else
    _ar_warn D7 D 1 1 "no Claude Code mod -- nothing draws or guards inside the session itself" P3 M \
        "ship a mod (a plugin whose hooks/hooks.json has \"modules\": [\"./register.ts\"] and that file: a status band, a pane, a tool-call guard) or pin a plugin that ships one in .claude/settings.json enabledPlugins; \`claude plugin validate\` lists what it does (+1 D7)" \
        "${mods_broken:-no plugin in the tree or pinned declares hooks/hooks.json modules}" "CC-MODS"
fi

# =============================================================================
# E. Durable state & memory
# =============================================================================
planre='^(progress\.txt|claude-progress\.txt|PROGRESS\.md|IMPLEMENTATION_PLAN\.md|PLANS?\.md|prompt_plan\.md|todo\.md|TODO\.md|docs/plans/[^/]+\.md|plans/[^/]+\.md|thoughts/.*)$'
if _ar_has "$planre"; then
    _ar_ok E1 E 1 1 "durable plan/progress file: $(_ar_first "$planre")"
else
    _ar_warn E1 E 1 1 "no plan or progress file on disk" P2 S \
        "keep a durable plan the agent re-reads each iteration: docs/plans/<epic>.md or PLANS.md with status per step, plus a progress.txt ending in 'Next:' (+1 E1)" \
        "no progress/plan file, docs/plans/ or thoughts/" "AN-HARNESS, GH, CDX, HR"
fi

graph=""
_ar_has '^\.beads/' && graph=".beads/"
[ -z "$graph" ] && [ -d kanban ] && graph="kanban/"
[ -z "$graph" ] && [ -f .claude/maxine-agents.json ] && grep -q '"kanban"' .claude/maxine-agents.json && graph="maxine-agents kanban config"
[ -z "$graph" ] && _ar_has '^\.github/ISSUE_TEMPLATE/[^/]+\.ya?ml$' && graph="issue forms"
[ -z "$graph" ] && _ar_has '^(feature_list\.json|feature-list\.json|tests\.json)$' && graph="$(_ar_first '^(feature_list\.json|feature-list\.json|tests\.json)$')"
if [ -n "$graph" ]; then
    _ar_ok E2 E 1 1 "claimable task graph: $graph"
elif _ar_has '^(TODO|todo|TODOS)\.md$'; then
    _ar_warn E2 E 1 1 "only a markdown TODO list -- it does not survive parallel agents" P2 M \
        "move work into a graph with atomic claims and dependencies (.beads/ via bd init, a kanban/ directory, or GitHub issue forms) (+1 E2)" \
        "TODO.md present; no .beads/, kanban/, issue forms or structured state file" "SY, AN-PROMPT"
else
    _ar_warn E2 E 1 1 "no task graph" P2 M \
        "track work where an agent can claim it atomically: bd init (.beads/), a kanban/ directory, or issue forms; not a chat thread (+1 E2)" \
        "no .beads/, kanban/, issue forms or structured state file" "SY, AN-PROMPT, HR"
fi

specre='^(specs?/.*|docs/specs?/.*|docs/design/.*|docs/adr/.*|docs/decisions/.*|adr/.*|rfcs?/.*|SPEC\.md|spec\.md|docs/[^/]*spec[^/]*\.md)$'
if _ar_has "$specre"; then
    _ar_ok E3 E 1 1 "specs/decisions on disk: $(_ar_first "$specre")"
else
    _ar_warn E3 E 1 1 "no specs or decision records" P2 S \
        "write one-topic-per-file specs under specs/ (a topic you can state in one sentence without 'and') and keep decisions in docs/adr/ (+1 E3)" \
        "no specs/, docs/specs/, docs/adr/, SPEC.md" "GH, CC-BP, HR"
fi

memre='^(\.claude/memory/[^/]+\.md|MEMORY\.md|docs/memory/.*|[^/]+/memory/MEMORY\.md)$'
if _ar_has "$memre" || { [ -n "$settings" ] && grep -q autoMemoryDirectory "$settings"; }; then
    _ar_ok E4 E 1 1 "repo-visible memory: $(_ar_first "$memre" || printf 'autoMemoryDirectory')"
else
    _ar_warn E4 E 1 1 "no repo-visible memory" P3 S \
        "add .claude/memory/MEMORY.md (an index under 200 lines) with one topic file per lesson, or set autoMemoryDirectory in settings (+1 E4)" \
        "no .claude/memory/, MEMORY.md, docs/memory/ or autoMemoryDirectory" "CC-MEM"
fi

orire='^(ARCHITECTURE\.md|docs/architecture\.md|docs/ARCHITECTURE\.md|docs/tech-stack\.md|docs/README\.md|docs/index\.md|docs/INDEX\.md)$'
if _ar_has "$orire"; then
    _ar_ok E5 E 1 1 "orientation doc: $(_ar_first "$orire")"
else
    _ar_warn E5 E 1 1 "no orientation document (ARCHITECTURE.md / docs index)" P3 S \
        "write ARCHITECTURE.md (or docs/README.md as a map): what lives where, how data flows, where to start -- so each session stops re-exploring the tree (+1 E5)" \
        "no ARCHITECTURE.md, docs/architecture.md, docs/tech-stack.md or docs index" "check-ai, awesome-copilot"
fi

# =============================================================================
# F. Parallelism & isolation
# =============================================================================
if [ -f .gitignore ] && grep -qE '(^|/)\.?worktrees/?$|^\.claude/\.\*|^\.claude/\*' .gitignore; then
    _ar_ok F1 F 1 1 ".gitignore covers agent worktrees/state"
else
    _ar_warn F1 F 1 1 ".gitignore does not cover .claude/worktrees/ (parallel sessions show up as untracked files)" P2 S \
        "add .claude/worktrees/, CLAUDE.local.md and .claude/settings.local.json to .gitignore (+1 F1)" \
        "no worktrees entry in .gitignore" "CC-WORKTREES, BC"
fi

if [ -f .gitignore ] && grep -qE '^\.env|\.env\.|\.local\.json|secrets?\.' .gitignore; then
    if [ -f .worktreeinclude ]; then
        _ar_ok F2 F 1 1 ".worktreeinclude propagates gitignored env/secret files into worktrees"
    else
        _ar_warn F2 F 1 1 "gitignored env/secret files but no .worktreeinclude -- worktree sessions start without credentials" P2 S \
            "create .worktreeinclude listing the gitignored files every worktree needs (.env, config/secrets.json) (+1 F2)" \
            ".gitignore lists env/secret files; .worktreeinclude absent" "CC-WORKTREES"
    fi
else
    _ar_ok F2 F 1 1 "no gitignored env/secret files -- nothing to propagate into worktrees"
fi

# =============================================================================
# G. Git & collaboration hygiene
# =============================================================================
ncommits=$(git rev-list --count --no-merges HEAD 2>/dev/null || echo 0)
if [ "$ncommits" -lt 5 ]; then
    _ar_ok G1 G 1 1 "too few commits to judge granularity ($ncommits) -- granted"
else
    med=$(git log -50 --no-merges --format='%x00%H' --name-only 2>/dev/null | awk '
        /^\x00/ { if (n) { c[++k]=n }; n=0; next }
        NF { n++ }
        END { if (n) c[++k]=n; m=0; if (k) { j=int((k+1)/2); # median via sort
              for (i=1;i<=k;i++) for (l=i+1;l<=k;l++) if (c[l]<c[i]) { t=c[i]; c[i]=c[l]; c[l]=t }
              m=c[j] } print m+0 }')
    if [ "$med" -le 10 ]; then
        _ar_ok G1 G 1 1 "commit granularity: median $med file(s) per commit over the last 50"
    else
        _ar_warn G1 G 1 1 "commit granularity: median $med files per commit over the last 50" P3 S \
            "commit in smaller units (one concern per commit); git history is the agent's memory and bisect surface (+1 G1)" "median $med files/commit" "SW, GH, AN-PROMPT"
    fi
fi

prre='^(\.github/PULL_REQUEST_TEMPLATE\.md|\.github/pull_request_template\.md|\.github/PULL_REQUEST_TEMPLATE/.*|docs/pull_request_template\.md|CONTRIBUTING\.md|\.github/CONTRIBUTING\.md|docs/CONTRIBUTING\.md)$'
if _ar_has "$prre"; then
    _ar_ok G2 G 1 1 "PR template / CONTRIBUTING present ($(_ar_first "$prre"))"
else
    _ar_warn G2 G 1 1 "no PR template or CONTRIBUTING checklist" P3 S \
        "add .github/pull_request_template.md with the pre-merge checklist (tests run, docs updated, scope) (+1 G2)" "no PR template, no CONTRIBUTING" "AGENTSMD"
fi

precre='^(\.pre-commit-config\.yaml|\.husky/.*|lefthook\.ya?ml|\.lefthook\.ya?ml|\.lintstagedrc[^/]*|commitlint\.config\.[a-z]+|\.commitlintrc[^/]*)$'
ghooks='^\.githooks/[^/]+$'
if _ar_has "$precre" || { [ -f package.json ] && grep -qE '"(lint-staged|husky|commitlint)"' package.json; }; then
    _ar_ok G3 G 1 1 "commit-time backpressure present ($(_ar_first "$precre" || printf 'package.json'))"
elif _ar_has "$ghooks"; then
    # rubric 2: a dependency-free .githooks/ directory counts once something
    # installs it -- a hook nobody wires up is prose.
    if _ar_grep_any 'core\.hooksPath' scripts/setup.sh setup.sh Makefile justfile README.md CONTRIBUTING.md .githooks/README.md $instr_files; then
        _ar_ok G3 G 1 1 "commit-time backpressure present ($(_ar_first "$ghooks"), wired via core.hooksPath)"
    else
        _ar_warn G3 G 1 1 ".githooks/ present but nothing sets core.hooksPath -- a hook nobody installs is prose" P3 S \
            "add 'git config core.hooksPath .githooks' to scripts/setup.sh (or the README) so every clone installs the hooks (+1 G3)" \
            "$(_ar_first "$ghooks") exists; no core.hooksPath in setup/Makefile/README/instructions" "BB, agent-ready"
    fi
else
    _ar_warn G3 G 1 1 "no commit-time hooks (pre-commit / husky / lefthook / commitlint / .githooks)" P3 S \
        "add .pre-commit-config.yaml (or lefthook, or a .githooks/ directory wired by core.hooksPath) running the linter and a secret scan before every commit (+1 G3)" "no pre-commit framework config" "BB, agent-ready"
fi

ownre='^(CODEOWNERS|\.github/CODEOWNERS|docs/CODEOWNERS|\.github/rulesets/.*)$'
own=""
_ar_has "$ownre" && own="$(_ar_first "$ownre")"
[ -z "$own" ] && [ -n "$workflows" ] && _ar_grep_any 'merge_group' $workflows && own="merge queue trigger"
if [ -n "$own" ]; then
    _ar_ok G4 G 1 1 "ownership/protection: $own"
else
    _ar_warn G4 G 1 1 "no CODEOWNERS, rulesets export or merge-queue trigger" P3 S \
        "add CODEOWNERS so agent PRs route to a human reviewer, and protect main with required checks (export the ruleset to .github/rulesets/) (+1 G4)" \
        "no CODEOWNERS/.github/rulesets/merge_group" "agent-ready, Gas Town"
fi

# A changelog kept per release (CHANGELOG with no extension, NEWS,
# HISTORY...) is a change record too when the instructions say so.
clog=$(_ar_first '^(CHANGELOG|CHANGES|HISTORY|NEWS|RELEASES|RELEASE-NOTES)(\.(md|txt|rst|markdown))?$')
clog_policy=false
[ -n "$clog" ] && [ -n "$cmd_file$agents_file" ] \
    && grep -qiE "(changelog|change log|release notes|$(basename "$clog" | sed 's/[.]/\\./g'))[^.]{0,80}(per|each|every|with each|with every|at each|on each) (tagged )?release([^-a-z]|\$)" $instr_files $agents_file 2>/dev/null \
    && clog_policy=true
if { [ -f CHANGELOG.md ] && grep -qE '^## \[?Unreleased' CHANGELOG.md; } || _ar_has '^(\.releaserc[^/]*|release\.config\.[a-z]+|release-please-config\.json|\.release-please-manifest\.json|\.changeset/config\.json)$'; then
    _ar_ok G5 G 1 1 "change record present (CHANGELOG Unreleased section or release automation)"
elif [ "$clog_policy" = "true" ]; then
    _ar_ok G5 G 1 1 "change record present ($clog, updated per release as the instructions state)"
elif [ -n "$clog" ]; then
    _ar_warn G5 G 1 1 "$clog exists without an Unreleased section, and the instructions state no per-release policy" P3 S \
        "add a '## [Unreleased]' section to $clog, or say in CLAUDE.md that it is updated per release (+1 G5)" \
        "$clog has no Unreleased section; no per-release policy in the instructions" "Keep a Changelog"
else
    _ar_warn G5 G 1 1 "no CHANGELOG with an Unreleased section and no release automation" P3 S \
        "add CHANGELOG.md with a '## [Unreleased]' section (Keep a Changelog) -- a canonical place for agents to record user-visible change (+1 G5)" \
        "no CHANGELOG.md Unreleased section, no release-please/semantic-release/changesets config" "Keep a Changelog"
fi

# =============================================================================
# H. Self-improvement loop
# =============================================================================
lessons=""
_ar_has '(^|/)(docs/lessons[^/]*|LESSONS\.md|[^/]*lesson[^/]*\.md|[^/]*friction[^/]*\.md)$' && lessons="$(_ar_first '(^|/)(docs/lessons[^/]*|LESSONS\.md|[^/]*lesson[^/]*\.md|[^/]*friction[^/]*\.md)$')"
[ -z "$lessons" ] && _ar_has '(^|/)commands/(reflect|retro|friction|harvest-feedback)\.md$' && lessons="$(_ar_first '(^|/)commands/(reflect|retro|friction|harvest-feedback)\.md$')"
[ -z "$lessons" ] && _ar_has '(^|/)memory/[^/]+\.md$' && lessons="memory topic files"
[ -z "$lessons" ] && [ -f .claude/maxine-agents.json ] && grep -qE '"(vsm|telemetry)"' .claude/maxine-agents.json && lessons="telemetry config"
lessons_via=false
[ -z "$lessons" ] && _ar_hhas '(^|/)commands/(reflect|retro|friction|harvest-feedback)\.md$' && { lessons="$(_ar_hrel "$(_ar_hfirst '(^|/)commands/(reflect|retro|friction|harvest-feedback)\.md$')")"; lessons_via=true; }
if [ -n "$lessons" ] && [ "$lessons_via" = "true" ]; then
    _ar_ok_via H1 H 1 1 "lessons/friction mechanism: $lessons"
elif [ -n "$lessons" ]; then
    _ar_ok H1 H 1 1 "lessons/friction mechanism: $lessons"
else
    _ar_warn H1 H 1 1 "no lessons, friction or retro mechanism" P3 S \
        "add docs/lessons.md (or memory topic files) and a rule: every correction becomes a lesson, a rule, a hook or a script -- never just a chat message (+1 H1)" \
        "no lessons/friction files, reflect/retro command or telemetry config" "BC, MH, BB, GH"
fi

fresh=""
_ar_has '^(lychee\.toml|\.lycheeignore|\.markdown-link-check\.json|mlc_config\.json)$' && fresh="$(_ar_first '^(lychee\.toml|\.lycheeignore|\.markdown-link-check\.json|mlc_config\.json)$')"
[ -z "$fresh" ] && [ -n "$workflows" ] && _ar_grep_any 'lychee|link-check|doctest|mkdocs|doc-lint|doc-staleness|docs-hygiene|docs-check' $workflows && fresh="CI docs check"
[ -z "$fresh" ] && [ -n "$hookfiles" ] && _ar_grep_any 'doc-staleness|doc-lint|docs-hygiene|doc-hygiene' $hookfiles && fresh="doc hooks"
[ -z "$fresh" ] && _ar_has '(^|/)tests?/check-doc[^/]*\.sh$' && fresh="$(_ar_first '(^|/)tests?/check-doc[^/]*\.sh$')"
[ -z "$fresh" ] && _ar_grep_any 'doctest' pytest.ini pyproject.toml setup.cfg tox.ini && fresh="doctests"
fresh_via=false
[ -z "$fresh" ] && _ar_hgrep 'doc-staleness|doc-lint|docs-hygiene|doc-hygiene' '(^|/)hooks/hooks\.json$' && { fresh="doc hooks"; fresh_via=true; }
if [ -n "$fresh" ] && [ "$fresh_via" = "true" ]; then
    _ar_ok_via H2 H 1 1 "docs freshness automation: $fresh"
elif [ -n "$fresh" ]; then
    _ar_ok H2 H 1 1 "docs freshness automation: $fresh"
else
    _ar_warn H2 H 1 1 "no docs freshness automation" P3 S \
        "add a link checker (lychee) or a docs-lint step to CI, or a scheduled workflow that flags stale docs -- docs should fail CI when they lie (+1 H2)" \
        "no link-check config, doc-lint hook/check, doctests or scheduled docs workflow" "Dosu, BB, lychee"
fi

# =============================================================================
# Informational signals (printed, never scored).
# =============================================================================
_ar_has '^\.claude/commands/[^/]+\.md$' && _ar_note INFO ".claude/commands/ present -- the legacy surface; new workflows belong in skills/"
_ar_has '^(\.cursorignore|\.cursorindexingignore|\.aiignore|\.aiexclude|\.geminiignore|\.copilotignore)$' && _ar_note INFO "context-exclusion files present: $(grep -E '^(\.cursorignore|\.cursorindexingignore|\.aiignore|\.aiexclude|\.geminiignore|\.copilotignore)$' "$files" | tr '\n' ' ')"
[ -n "$skill_files" ] && _ar_grep_any '^context: fork' $skill_files && _ar_note INFO "context: fork skills present (exploration stays out of the main window)"
_ar_has '(^|/)skills/[^/]+/evals/' && _ar_note INFO "skill evals present"
[ -n "$skill_files" ] && _ar_grep_any '!`' $skill_files && _ar_note INFO "dynamic context injection (!\`cmd\`) used in a skill"
_ar_has '^\.claude/workflows/[^/]+\.js$' && _ar_note INFO "dynamic workflows present (.claude/workflows/)"
if [ -n "$hookfiles" ] || [ -s "$hhooks_cat" ]; then
    events=$(cat $hookfiles "$hhooks_cat" 2>/dev/null | grep -oE '"(SessionStart|UserPromptSubmit|PreToolUse|PostToolUse|PostToolUseFailure|PostToolBatch|Stop|StopFailure|SubagentStop|PreCompact|PostCompact|SessionEnd|Notification|CwdChanged|TaskCreated|TaskCompleted|InstructionsLoaded|ConfigChange|FileChanged|Setup|PermissionRequest|PermissionDenied)"' | sort -u | tr -d '"' | tr '\n' ' ' | sed 's/ $//')
    _ar_note INFO "hook events in use: $events"
    _ar_grep_any '"type"[[:space:]]*:[[:space:]]*"(prompt|agent)"' $hookfiles "$hhooks_cat" && _ar_note INFO "model-backed hook handlers (prompt/agent type) present"
fi
if [ "$harness_enabled" = "true" ]; then
    while IFS='	' read -r _hn _hr _hh; do
        [ -n "$_hn" ] || continue
        _ar_note HARNESS "pinned $_hn -> $_hr ($_hh)"
    done <<EOF
$harness_roots
EOF
    [ -n "$harness_credited" ] && _ar_note HARNESS "credited via pinned $harness_via:$harness_credited"
else
    _ar_note HARNESS "credit disabled (--no-harness); pinned: ${harness_pinned:-none}"
fi
[ -n "$workflows" ] && _ar_grep_any 'claude-code-action|copilot-setup-steps' $workflows && _ar_note INFO "CI-side agent harness present"
[ -n "$workflows" ] && _ar_grep_any '(^|[^-])--(max-turns|allowedTools|allowed-tools)' $workflows && _ar_note INFO "bounded agent invocations in CI (--max-turns / --allowedTools)"
[ -n "$agent_files" ] && _ar_grep_any '^(isolation:|maxTurns:|permissionMode:)' $agent_files && _ar_note INFO "subagent limits/isolation declared in .claude/agents/"
_ar_grep_any 'playwright|puppeteer|cypress|selenium' package.json .mcp.json pyproject.toml Package.swift 2>/dev/null && _ar_note INFO "browser-driver dependency present (agentic manual testing possible)"
_ar_has '(^|/)(__snapshots__|testdata|fixtures)/' && _ar_note INFO "snapshot/golden corpora present"
_ar_has '^(stryker\.conf\.[a-z]+|\.mutmut|knip\.json)$' && _ar_note INFO "mutation testing / dead-code detection configured"
_ar_has '^(\.github/dependabot\.yml|renovate\.json[5]?|\.renovaterc[^/]*)$' && _ar_note INFO "dependency bot configured"
_ar_has '^SECURITY\.md$' && _ar_note INFO "SECURITY.md present"
[ -f .gitattributes ] && grep -q 'linguist-generated' .gitattributes && _ar_note INFO "generated files marked in .gitattributes"
_ar_has '^(loop\.sh|PROMPT_build\.md|PROMPT_plan\.md)$' && _ar_note INFO "Ralph-style loop artifacts present"
_ar_has '^(spec\.md|prompt_plan\.md|todo\.md)$' && _ar_note INFO "spec -> prompt_plan -> todo handoff files present"
_ar_has '^llms\.txt$' && _ar_note INFO "llms.txt present"
_ar_note INFO "tracked markdown docs: $(git ls-files '*.md' 2>/dev/null | grep -c . | tr -d ' ')"
for tool in agnix agents-lint cclint; do command -v "$tool" >/dev/null 2>&1 && _ar_note INFO "$tool is on PATH -- run it for a second opinion on the instruction files"; done
[ -f .claude/maxine-agents.json ] && _ar_note INFO "maxine-agents configured -- also run: devloop-doctor.sh --readiness   (loop-adoption probes R1-R5)"

# =============================================================================
# Scoring.
# =============================================================================
fam_line=""; score=0; max=0; rung=""; first_gap=""
for fam in A B C D E F G H; do
    fs=$(printf '%s' "$rows" | awk -F'\t' -v f="$fam" '$2==f && $6==1 {s+=$4; m+=$5} END{print s+0" "m+0}')
    fscore=${fs% *}; fmax=${fs#* }
    fam_line="$fam_line$fam $fscore/$fmax "
    score=$((score + fscore)); max=$((max + fmax))
    # rubric 3: D7 (a mod) is optional -- it counts toward the score but never decides the rung or the first gap
    fr=$(printf '%s' "$rows" | awk -F'\t' -v f="$fam" '$2==f && $6==1 && $1!="D7" {s+=$4; m+=$5} END{print s+0" "m+0}')
    if [ -z "$rung" ] && [ "${fr% *}" -lt "${fr#* }" ]; then
        case "$fam" in
            (A) rung="Instructed" ;; (B) rung="Verifiable" ;; (C) rung="Enforced" ;; (D) rung="Tooled" ;;
            (E) rung="Durable" ;; (F) rung="Parallel" ;; (G) rung="Collaborative" ;; (H) rung="Self-improving" ;;
        esac
        first_gap=$(printf '%s' "$rows" | awk -F'\t' -v f="$fam" '$2==f && $3==0 && $6==1 && $1!="D7" {print $1; exit}')
    fi
done
fam_line=$(printf '%s' "$fam_line" | sed 's/ $//')
[ -z "$rung" ] && rung="ready (all rungs complete)"
pct=0
[ "$max" -gt 0 ] && pct=$(( (score * 100) / max ))
label="not ready"
[ "$pct" -ge 30 ] && label="partially ready"
[ "$pct" -ge 55 ] && label="nearly ready"
[ "$pct" -ge 80 ] && label="ready"
[ "$max" -eq "$RUBRIC_MAX" ] || echo "agentic-readiness: internal: rubric max $max != $RUBRIC_MAX" >&2

# --- the gate (rubric 2): readiness.floor / readiness.require, or the flags ---
gate_ok=true; gate_missing=""; gate_line=""
if [ "$gate_armed" = "true" ]; then
    # devloop-config-key: readiness.floor readiness.require
    [ -n "$gate_floor" ] || gate_floor=$(devloop_config readiness.floor 2>/dev/null || true)
    case "$gate_floor" in (''|*[!0-9]*) gate_floor=0 ;; esac
    [ -n "$(printf '%s' "$gate_require" | tr -d ' ')" ] || gate_require=$(devloop_config readiness.require 2>/dev/null | grep -oE '"[^"]*"' | tr -d '"' | tr '\n' ' ')
    gate_require=$(printf '%s' "$gate_require" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
    for rid in $gate_require; do
        r=$(printf '%s' "$rows" | awk -F'\t' -v i="$rid" '$1==i {print $3; exit}')
        [ -n "$r" ] || { echo "agentic-readiness: unknown criterion id in --require: $rid" >&2; exit 2; }
        [ "$r" = "1" ] || gate_missing="$gate_missing $rid"
    done
    [ "$score" -ge "$gate_floor" ] || gate_ok=false
    [ -z "$gate_missing" ] || gate_ok=false
    if [ "$gate_ok" = "true" ]; then
        gate_line="gate: ok -- $score/$max >= floor $gate_floor${gate_require:+; required ids present}"
    else
        gate_line="gate: FAIL --"
        [ "$score" -lt "$gate_floor" ] && gate_line="$gate_line $score/$max < floor $gate_floor;"
        [ -n "$gate_missing" ] && gate_line="$gate_line not ok:$gate_missing;"
        gate_line="${gate_line%;} (exit 1)"
    fi
fi

# findings sorted by priority then family/id
sorted_findings=$(printf '%s' "$findings" | grep . | LC_ALL=C sort -t'	' -k3,3 -k1,1)
nfind=$(printf '%s\n' "$sorted_findings" | grep -c . | tr -d ' ')
dev_loop_config=false
[ -f .claude/maxine-agents.json ] && dev_loop_config=true

# --- cross-version comparison from the ledger (no jq: sed/grep on the row) ---
xver=""
if [ -f "$ledger" ]; then
    lastrow=$(grep -v '^[[:space:]]*$' "$ledger" 2>/dev/null | tail -1)
    lastrub=$(printf '%s' "$lastrow" | sed -n 's/.*"rubric":[[:space:]]*\([0-9]*\).*/\1/p')
    lastts=$(printf '%s' "$lastrow" | sed -n 's/.*"ts":[[:space:]]*"\([^"]*\)".*/\1/p')
    lastscore=$(printf '%s' "$lastrow" | sed -n 's/.*"score":[[:space:]]*\([0-9]*\).*/\1/p')
    lastmax=$(printf '%s' "$lastrow" | sed -n 's/.*"max":[[:space:]]*\([0-9]*\).*/\1/p')
    if [ -n "$lastrub" ] && [ "$lastrub" != "$RUBRIC_VERSION" ]; then
        old_ids=$(printf '%s' "$lastrow" | sed -n 's/.*"criteria":{\([^}]*\)}.*/\1/p' | grep -oE '"[A-Z][0-9]+"' | tr -d '"')
        sub=0; submax=0
        for oid in $old_ids; do
            r=$(printf '%s' "$rows" | awk -F'\t' -v i="$oid" '$1==i {print $4" "$5; exit}')
            [ -n "$r" ] && { sub=$((sub + ${r% *})); submax=$((submax + ${r#* })); }
        done
        xver="on the rubric-$lastrub subset: $sub/$submax (was $lastscore/$lastmax on ${lastts%%T*})"
    elif [ -n "$lastscore" ]; then
        xver="previous row: $lastscore/$lastmax on ${lastts%%T*}"
    fi
fi

# =============================================================================
# Output.
# =============================================================================
emit_rows() {
    fam="$1"
    case "$fam" in
        (A) echo "-- A instructions & knowledge --" ;; (B) echo "-- B verification loop --" ;;
        (C) echo "-- C deterministic enforcement --" ;; (D) echo "-- D deterministic tooling --" ;;
        (E) echo "-- E durable state & memory --" ;; (F) echo "-- F parallelism & isolation --" ;;
        (G) echo "-- G git & collaboration --" ;; (H) echo "-- H self-improvement loop --" ;;
    esac
    printf '%s' "$rows" | awk -F'\t' -v f="$fam" '$2==f { if ($3==1) printf "[readiness] ok: %s %s\n", $1, $7; else if ($7 ~ /^waived: /) printf "[readiness] waived: %s %s\n", $1, substr($7, 9); else printf "[readiness] warn: %s %s\n", $1, $7 }'
}
emit_findings() {
    if [ "$nfind" -eq 0 ]; then
        echo "[readiness] findings: none -- every criterion of rubric $RUBRIC_VERSION is met"
    else
        echo "[readiness] findings (by priority, $nfind):"
        printf '%s\n' "$sorted_findings" | awk -F'\t' '{ printf "[readiness]   [%s/%s] %s: %s -- %s [%s]\n", $3, $4, $1, $5, $6, $7 }'
    fi
}
emit_tail() {
    echo "[readiness] family scores: $fam_line"
    echo "[readiness] readiness score: $score/$max ($pct %) rubric $RUBRIC_VERSION -- $label; rung: $rung${first_gap:+ (first gap: $first_gap)}"
    [ -n "$xver" ] && echo "[readiness] trend: $xver"
    [ -n "$gate_line" ] && echo "[readiness] $gate_line"
    emit_findings
}

case "$mode" in
    (report)
        echo "== agentic-readiness: $repo_root ($scored_tree) =="
        for fam in A B C D E F G H; do emit_rows "$fam"; done
        echo "-- informational --"
        printf '%s' "$infos" | awk -F'\t' 'NF { printf "[readiness] note: %s %s\n", $1, $2 }'
        echo ""
        emit_tail
        ;;
    (brief)
        emit_tail
        ;;
    (actions)
        echo "## Agentic-readiness actions -- $score/$max ($pct %), rubric $RUBRIC_VERSION, rung $rung"
        echo ""
        printf '%s\n' "$sorted_findings" | awk -F'\t' 'NF { printf "- [ ] **%s** (%s, %s) %s -- evidence: %s [%s]\n", $1, $3, $4, $5, $6, $7 }'
        ;;
    (tsv)
        printf '%s\n' "$sorted_findings" | awk -F'\t' 'NF { printf "%s\t%s\t%s\t%s\n", $1, $3, $5, $6 }'
        ;;
    (json)
        printf '{"repo_root":"%s","tree":"%s","rubric":%s,"score":%s,"max":%s,"pct":%s,"label":"%s","rung":"%s","first_gap":"%s","dev_loop_config":%s' \
            "$(_ar_json_str "$repo_root")" "$(_ar_json_str "$scored_tree")" "$RUBRIC_VERSION" "$score" "$max" "$pct" "$label" "$(_ar_json_str "$rung")" "$first_gap" "$dev_loop_config"
        printf ',"harness":{"enabled":%s,"pinned":[%s],"resolved":[' "$harness_enabled" "$(_ar_json_list "$harness_pinned")"
        sep=""
        while IFS='	' read -r hid hroot hhow; do
            [ -n "$hid" ] || continue
            printf '%s{"id":"%s","root":"%s","how":"%s"}' "$sep" "$hid" "$(_ar_json_str "$hroot")" "$hhow"; sep=","
        done <<EOF
$harness_roots
EOF
        printf '],"unresolved":[%s],"credited":[%s]}' "$(_ar_json_list "$harness_unresolved")" "$(_ar_json_list "$harness_credited")"
        printf ',"gate":{"active":%s,"floor":%s,"require":[%s],"ok":%s,"missing":[%s]}' \
            "$gate_armed" "${gate_floor:-0}" "$(_ar_json_list "$gate_require")" "$gate_ok" "$(_ar_json_list "$gate_missing")"
        printf ',"families":['
        sep=""
        for fam in A B C D E F G H; do
            fs=$(printf '%s' "$rows" | awk -F'\t' -v f="$fam" '$2==f && $6==1 {s+=$4; m+=$5} END{print s+0" "m+0}')
            printf '%s{"id":"%s","score":%s,"max":%s}' "$sep" "$fam" "${fs% *}" "${fs#* }"; sep=","
        done
        printf '],"criteria":['
        sep=""
        while IFS='	' read -r cid cfam cok cpts cmax cscored cmsg; do
            [ -n "$cid" ] || continue
            okb=false; [ "$cok" = "1" ] && okb=true
            scb=false; [ "$cscored" = "1" ] && scb=true
            printf '%s{"id":"%s","family":"%s","ok":%s,"points":%s,"max":%s,"scored":%s,"msg":"%s"}' "$sep" "$cid" "$cfam" "$okb" "$cpts" "$cmax" "$scb" "$(_ar_json_str "$cmsg")"
            sep=","
        done <<EOF
$rows
EOF
        printf '],"findings":['
        sep=""
        while IFS='	' read -r fid ffam fprio feff fact fev fsrc; do
            [ -n "$fid" ] || continue
            printf '%s{"id":"%s","family":"%s","priority":"%s","effort":"%s","action":"%s","evidence":"%s","sources":"%s"}' \
                "$sep" "$fid" "$ffam" "$fprio" "$feff" "$(_ar_json_str "$fact")" "$(_ar_json_str "$fev")" "$(_ar_json_str "$fsrc")"
            sep=","
        done <<EOF
$sorted_findings
EOF
        printf '],"info":['
        sep=""
        while IFS='	' read -r iid imsg; do
            [ -n "$iid" ] || continue
            printf '%s"%s"' "$sep" "$(_ar_json_str "$imsg")"; sep=","
        done <<EOF
$infos
EOF
        printf ']}\n'
        ;;
esac

# --- --record: one ledger row carrying the per-criterion vector ------------
if [ "$do_record" = "true" ]; then
    mkdir -p "$(dirname "$ledger")"
    vec=$(printf '%s' "$rows" | awk -F'\t' 'NF { printf "%s\"%s\":%s", (n++ ? "," : ""), $1, $4 }')
    printf '{"ts":"%s","tool":"agentic-readiness","rubric":%s,"score":%s,"max":%s,"pct":%s,"label":"%s","rung":"%s","criteria":{%s},"harness":[%s]}\n' \
        "$(date -u +%FT%TZ)" "$RUBRIC_VERSION" "$score" "$max" "$pct" "$label" "$(_ar_json_str "$rung")" "$vec" "$(_ar_json_list "$harness_credited")" >> "$ledger"
    nrows=$(grep -c . "$ledger" | tr -d ' ')
    case "$ledger" in ("$repo_root"/*) _lg_show="${ledger#$repo_root/}" ;; (*) _lg_show="$ledger" ;; esac
    case "$mode" in (json|tsv) ;; (*) echo "[readiness] recorded: $_lg_show (row $nrows)" ;; esac
fi
if [ -n "$gate_line" ]; then
    case "$mode" in (json|tsv) echo "[readiness] $gate_line" >&2 ;; esac
fi
[ "$gate_ok" = "true" ] || exit 1
exit 0
