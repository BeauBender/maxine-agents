#!/bin/bash
# scripts/devloop-doctor.sh -- `/maxine-agents:doctor`'s engine: verifies the abstract-factory instantiation stays
# coherent end-to-end (every knob resolves, entry points exist and run, labels present, hooks live).
# Usage: devloop-doctor.sh [--readiness] [--repo-root PATH] [--installed-plugins-file PATH]
#   --readiness scores the checkout you are in (a worktree scores itself); --repo-root PATH sets both that tree
#   and the one the loop config is read from; the last flag is a test-only override.
# Exit contract: 0 with WARNINGs printed (an ADVISORY tool) in every case except one structural failure:
# .claude/maxine-agents.json exists but is malformed JSON, which exits 1. A repo with no config file is not a
# failure (nothing to doctor yet). When git does not work it prints one line saying so, skips every later
# check (readiness scoring included), and closes with "git unavailable" instead of "ok" (still exit 0).
# bash-3.2-safe.
# Selftest: tests/check-devloop-doctor.sh
set -uo pipefail

_dd_dir=$(cd "$(dirname "$0")" && pwd)
_dd_lib_dir=$(cd "$_dd_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_dd_lib_dir/config.sh"
# shellcheck source=../lib/deps.sh
. "$_dd_lib_dir/deps.sh"
# shellcheck source=../lib/doc-only.sh
. "$_dd_lib_dir/doc-only.sh"
# shellcheck source=../lib/committed-config.sh
. "$_dd_lib_dir/committed-config.sh"
# shellcheck source=../lib/origin-slug.sh
. "$_dd_lib_dir/origin-slug.sh"   # devloop_origin_slug -- the gh default-repository check (#211); devloop_bounded
# shellcheck source=../lib/plugin-version.sh
. "$_dd_lib_dir/plugin-version.sh"
# shellcheck source=../lib/gh-pr-rest.sh
. "$_dd_lib_dir/gh-pr-rest.sh"   # devloop_repo_rest_get / devloop_repo_rest_labels: repo reads over REST
# shellcheck source=../lib/gitignore-ensure.sh
. "$_dd_lib_dir/gitignore-ensure.sh"   # MAXINE_AGENTS_TIERC_GITIGNORE_PATTERNS -- the ONE tier-c list (readiness probe R3)
# AR-20: _kanban_effective_source (KANBAN_SOURCE env > devloop_config
# kanban.source > "issues" default, same precedence kanban.sh itself
# resolves through) -- sourced the same sibling-in-scripts/ way kanban.sh
# sources it, so doctor's kanban-mode checks below can never diagnose a
# DIFFERENT backend than the one the rest of the system is actually using.
# shellcheck source=./kanban-lib.sh
. "$_dd_dir/kanban-lib.sh"
# shellcheck source=./kanban-refs-lib.sh
. "$_dd_dir/kanban-refs-lib.sh"   # _refs_remote: tracker.remote is checked before git sees it
# (lib/devloop-json.awk is invoked via `awk -f`, never sourced, so it needs no source= directive)

WARN=0
FAIL=0
warn() { echo "[doctor] WARNING: $1"; WARN=$((WARN + 1)); }
ok()   { echo "[doctor] ok: $1"; }
note() { echo "[doctor] note: $1"; }
red()  { echo "[doctor] FAIL: $1" >&2; FAIL=1; }

# The command word of a typed gate command: leading NAME=value words and an
# `env` word (with its own NAME=value words) are not the command.
_dd_cmd_word() {
    printf '%s' "$1" | awk '{
        i = 1
        while (i <= NF && $i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) i++
        if (i <= NF && $i == "env") {
            i++
            while (i <= NF && $i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) i++
        }
        if (i <= NF) print $i
    }'
}

# A bare word is runnable when it is an executable file on PATH or a builtin
# the gate's shell would run; a function or keyword that exists only inside
# this script does not count. Prints "on PATH" or "a builtin".
_dd_bare_word_kind() {
    if [ -n "$1" ] && type -P "$1" >/dev/null 2>&1; then
        echo "on PATH"
    elif [ "$(type -t "$1" 2>/dev/null)" = "builtin" ]; then
        echo "a builtin"
    else
        return 1
    fi
}

repo_root=""
installed_file=""
readiness=false
while [ $# -gt 0 ]; do
    case "$1" in
        --repo-root) repo_root="$2"; shift 2 ;;
        --installed-plugins-file) installed_file="$2"; shift 2 ;;
        --readiness) readiness=true; shift ;;
        *) echo "maxine-agents doctor: unknown argument: $1" >&2; exit 2 ;;
    esac
done
# The readiness probes score the checkout being changed -- from a
# worktree that is the worktree (show-toplevel), not the main checkout the
# loop config lives in. An explicit --repo-root sets both.
ready_root="$repo_root"
[ -n "$ready_root" ] || ready_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
ready_root=$(cd "$ready_root" && pwd)
[ -n "$repo_root" ] || repo_root=$(_devloop_repo_root 2>/dev/null || pwd)
repo_root=$(cd "$repo_root" && pwd)
[ -n "$installed_file" ] || installed_file="${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json}"

# CRITICAL: devloop_config/devloop_enabled (lib/config.sh) resolve the repo
# root THEMSELVES via `git rev-parse --git-common-dir` against the CURRENT
# PROCESS cwd -- they have no notion of an explicit --repo-root argument.
# Without this cd, every config-resolver lookup below would silently read
# whatever repo this script happened to be launched FROM. cd here, once, before the first devloop_config/devloop_enabled
# call, so their internal resolution and this script's own $repo_root agree.
cd "$repo_root" || { echo "maxine-agents doctor: cannot cd into $repo_root" >&2; exit 2; }

echo "== maxine-agents doctor: $repo_root =="


# Everything after this point needs a working git; when git cannot answer, say so once and stop rather than
# printing each raw git error as a warning or scoring readiness from an empty report. A malformed config
# still exits 1 first. git's own output is never echoed. The advisory exit contract holds (exit 0).
config_path="$repo_root/.claude/maxine-agents.json"
[ -f "$config_path" ] || ! [ -f "$repo_root/.claude/dev-loop.json" ] || config_path="$repo_root/.claude/dev-loop.json"
_dd_config_parse_or_exit() {
    _awk_json="$_dd_lib_dir/devloop-json.awk"
    # stderr capture only: mktemp; no private file => discard the detail, never a predictable name
    _dd_parse_err=$(mktemp "${TMPDIR:-/tmp}/devloop-doctor-parse-err.XXXXXX" 2>/dev/null) || _dd_parse_err=/dev/null
    awk -v key=enabled -v mode=getpath -f "$_awk_json" "$config_path" >/dev/null 2>"$_dd_parse_err"
    parse_rc=$?
    if [ "$parse_rc" -eq 2 ]; then
        red "$config_path exists but is not valid JSON (or violates the declared subset): $(cat "$_dd_parse_err" 2>/dev/null)"
        [ "$_dd_parse_err" = /dev/null ] || rm -f "$_dd_parse_err"
        echo "== maxine-agents doctor: STRUCTURAL FAILURE -- fix $config_path and re-run =="
        exit 1
    fi
    [ "$_dd_parse_err" = /dev/null ] || rm -f "$_dd_parse_err"
}
_dd_git_out=$(git --version 2>&1 </dev/null) || {
    [ ! -f "$config_path" ] || _dd_config_parse_or_exit
    case "$_dd_git_out" in
        (*xcode-select*) warn "git on this Mac is the placeholder for Apple's command line tools: run \`xcode-select --install\`" ;;
        (*) if (hash -r; command -v git >/dev/null 2>&1); then
                warn "git is on PATH but \`git --version\` fails: run it to see why"
            else
                warn "git is not on PATH: install git (the README lists it as required)"
            fi ;;
    esac
    echo ""
    echo "== maxine-agents doctor: git unavailable, the remaining checks were skipped ($WARN warning(s)) =="
    exit 0
}

# =============================================================================
# AGENTIC READINESS (--readiness only) -- five independent probes,
# each worth one point, each ending in the EXACT next action that closes it.
# Runs BEFORE the "no config, nothing to doctor" early return below: a repo
# that never ran init is precisely the repo this section exists for.
#
# It uses doctor's own ok/warn/note helpers (so readiness gaps land in the
# same advisory plane, and in the same WARN tally, as every other check) and
# never changes the exit contract -- readiness is diagnosis, not a gate.
# =============================================================================
_dd_ready_score=0
_dd_ready_max=5
_dd_next=""
_dd_next_add() { _dd_next="${_dd_next}$1
"; }

if [ "$readiness" = "true" ]; then
    echo ""
    echo "-- agentic readiness --"
    # the header names $repo_root; say so when the probes score another tree
    [ "$ready_root" = "$repo_root" ] || note "readiness scores the worktree $ready_root (the loop config is read from $repo_root)"

    # Toolchain facts come from init-detect.sh -- the plugin's single source
    # of repo-shape truth. It is invoked ONCE and cached; every probe below
    # reads FACT lines out of that one report rather than re-deriving them.
    # mktemp, never a predictable name; no private file => /dev/null, i.e. no facts
    _dd_detect=$(mktemp "${TMPDIR:-/tmp}/devloop-doctor-detect.XXXXXX" 2>/dev/null) || _dd_detect=/dev/null
    if [ "$_dd_detect" = /dev/null ]; then
        note "cannot create a private temp file (mktemp) -- readiness probes fall back to direct filesystem checks"
    elif [ -x "$_dd_dir/init-detect.sh" ]; then
        "$_dd_dir/init-detect.sh" --repo-root "$ready_root" > "$_dd_detect" 2>/dev/null || true
    else
        note "init-detect.sh not found next to devloop-doctor.sh -- readiness probes fall back to direct filesystem checks"
    fi
    _dd_fact() { sed -n "s/^$1=//p" "$_dd_detect" 2>/dev/null | head -1; }

    # --- R1: CLAUDE.md present AND current ---------------------------------
    # "Current" = it actually carries the two sections the loop depends on
    # a human having written down: the non-negotiables (what must never
    # break) and something naming the gate. A CLAUDE.md that is only a
    # project blurb is present-but-not-current: an agent reading it learns
    # nothing it can be held to.
    _dd_claude_md="$ready_root/CLAUDE.md"
    if [ ! -f "$_dd_claude_md" ]; then
        warn "readiness R1: no CLAUDE.md at the repo root -- an agent has nothing to be held to"
        _dd_next_add "run: adopt-apply.sh --claude-md-only   (generates the house skeleton)"
    elif grep -qi 'non-negotiable' "$_dd_claude_md" 2>/dev/null \
        && grep -qiE 'gate|test' "$_dd_claude_md" 2>/dev/null; then
        ok "readiness R1: CLAUDE.md present and current (has non-negotiables + a gate/test section)"
        _dd_ready_score=$((_dd_ready_score + 1))
    else
        warn "readiness R1: CLAUDE.md exists but names no non-negotiables and/or no gate -- it reads as a blurb, not a contract"
        _dd_next_add "run: adopt-apply.sh --claude-md-only   (appends a fenced <!-- maxine-agents:adopt --> section)"
    fi

    # --- R2: a ONE-COMMAND test entry point --------------------------------
    # Two ways to satisfy it: gate.test already resolves to something real,
    # or init-detect found a candidate (TEST_ENTRY_POINTS) that just is not
    # wired to gate.test yet. The second case is a CONFIG gap, not a repo
    # gap, and says so.
    _dd_gate_test=$(devloop_config gate.test 2>/dev/null || true)
    _dd_entry_points=$(_dd_fact TEST_ENTRY_POINTS)
    _dd_gate_ok=false
    if [ -n "$_dd_gate_test" ]; then
        _dd_first_tok=$(_dd_cmd_word "$_dd_gate_test")
        case "$_dd_first_tok" in
            (/*) [ -e "$_dd_first_tok" ] && _dd_gate_ok=true ;;
            (*/*|*.sh) [ -e "$ready_root/$_dd_first_tok" ] && _dd_gate_ok=true ;;
            (*) _dd_bare_word_kind "$_dd_first_tok" >/dev/null && _dd_gate_ok=true ;;
        esac
    fi
    if [ "$_dd_gate_ok" = "true" ]; then
        ok "readiness R2: one-command gate entry point wired and present (gate.test = $_dd_gate_test)"
        _dd_ready_score=$((_dd_ready_score + 1))
    elif [ -n "$_dd_entry_points" ]; then
        warn "readiness R2: a test entry point EXISTS ($_dd_entry_points) but gate.test does not point at a real one -- the repo is ready, the config is not"
        _dd_next_add "run: init-generate.sh <answers> --adopt   (maps '${_dd_entry_points%%,*}' onto gate.test)"
    else
        warn "readiness R2: no one-command test entry point detected -- nothing can enforce green-before-PR"
        _dd_next_add "create a single command that runs this repo's tests, then set gate.test in .claude/maxine-agents.json"
    fi

    # --- R3: .gitignore coverage for plugin state --------------------------
    # The SAME pattern list init-generate.sh / adopt-apply.sh ensure. Without
    # it, every telemetry write, hook log and adopt-scan ledger shows up as a
    # tracked change and the loop looks like it is vandalizing the tree.
    _dd_gi="$ready_root/.gitignore"
    _dd_missing=""
    # shellcheck disable=SC2086 # one pattern per word; the list is lib/gitignore-ensure.sh's, never a private copy
    # Coverage is what git decides, not a literal line -- each pattern's
    # sample path (`*` -> a name, a directory pattern -> a file inside it) must be
    # ignored by `git check-ignore --no-index`, through a tracked-tree .gitignore, so
    # `.claude/.*` covers `.claude/.*.log`. With no git (no work tree), the literal line is the fallback.
    for _dd_pat in $MAXINE_AGENTS_TIERC_GITIGNORE_PATTERNS; do
        _dd_sample=$(printf '%s' "$_dd_pat" | sed 's/\*/devloop-sample/g; s|/$|/devloop-sample|')
        if git -C "$ready_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            # only a committed .gitignore counts: .git/info/exclude and core.excludesFile
            # are this machine's, and every other clone would still see the state
            _dd_src=$(git -C "$ready_root" check-ignore -v --no-index -- "$_dd_sample" 2>/dev/null | head -1 | cut -f1)
            case "$_dd_src" in
                (/*) _dd_src="" ;;
                (*.gitignore:*:!*) _dd_src="" ;;
                (.gitignore:*|*/.gitignore:*)
                    # and that .gitignore must be tracked: an untracked one is this checkout's alone
                    git -C "$ready_root" ls-files --error-unmatch -- "${_dd_src%%:*}" >/dev/null 2>&1 || _dd_src="" ;;
                (*) _dd_src="" ;;
            esac
            [ -n "$_dd_src" ] || _dd_missing="${_dd_missing}${_dd_pat} "
        else
            grep -qxF "$_dd_pat" "$_dd_gi" 2>/dev/null || _dd_missing="${_dd_missing}${_dd_pat} "
        fi
    done
    if [ -z "$_dd_missing" ]; then
        ok "readiness R3: .gitignore covers every tier-c machine-state pattern"
        _dd_ready_score=$((_dd_ready_score + 1))
    else
        warn "readiness R3: .gitignore is missing $(printf '%s' "$_dd_missing" | wc -w | tr -d ' ') tier-c pattern(s): ${_dd_missing% } -- loop state would show up as tracked changes"
        _dd_next_add "run: adopt-apply.sh --intensity observe   (ensures the tier-c .gitignore patterns)"
    fi

    # --- R4: board bootstrapped -------------------------------------------
    # Asked against the EFFECTIVE backend (kanban_source, already resolved
    # through _kanban_effective_source above), because "bootstrapped" means
    # something different in each: dirs for files, a target repo for issues,
    # a reachable tracker for refs.
    # Resolved HERE, not reused from the knobs section below -- that section
    # runs only when a config file exists, and readiness runs for repos that
    # have none. Same resolver either way (_kanban_effective_source), so the
    # two can never disagree about which backend is live.
    _dd_ready_source=$(_kanban_effective_source)
    _dd_ready_repo=$(devloop_config kanban.repo 2>/dev/null || true)
    case "$_dd_ready_source" in
        (files)
            if [ -d "$ready_root/kanban/backlog" ]; then
                ok "readiness R4: files-mode board bootstrapped (kanban/backlog/ exists)"
                _dd_ready_score=$((_dd_ready_score + 1))
            else
                warn "readiness R4: kanban.source is 'files' but kanban/backlog/ does not exist -- there is no board to claim cards from"
                _dd_next_add "run: kanban.sh init   (creates kanban/{backlog,staged,in-progress,review,done}/)"
            fi
            ;;
        (issues)
            if [ -n "$_dd_ready_repo" ]; then
                ok "readiness R4: issues-mode board targets $_dd_ready_repo (label vocabulary is checked below)"
                _dd_ready_score=$((_dd_ready_score + 1))
            else
                warn "readiness R4: kanban.source is 'issues' but kanban.repo is unresolved -- no board to file against"
                _dd_next_add "set kanban.repo in .claude/maxine-agents.json (or run /maxine-agents:init), then: kanban.sh init"
            fi
            ;;
        (*)
            _dd_tracker=$(devloop_config tracker.remote "origin")
            if _refs_remote >/dev/null 2>&1 && git ls-remote "$_dd_tracker" >/dev/null 2>&1; then
                ok "readiness R4: refs-mode board's tracker.remote '$_dd_tracker' is reachable"
                _dd_ready_score=$((_dd_ready_score + 1))
            else
                warn "readiness R4: kanban.source is '$_dd_ready_source' but tracker.remote '$_dd_tracker' is unreachable -- card writes will refuse"
                _dd_next_add "point tracker.remote at a reachable bare repo, or switch kanban.source to 'files'"
            fi
            ;;
    esac

    # --- R5: docs lintable -------------------------------------------------
    # doc-lint.sh reads TRACKED *.md (kanban/ and .claude/ excluded). A repo
    # with zero of those has nothing for the doc plane to hold onto, so
    # advisory/gate intensity would be theatre.
    _dd_doc_count=$(git -C "$ready_root" ls-files '*.md' 2>/dev/null \
        | grep -v '^kanban/' | grep -v '^\.claude/' | grep -c . || true)
    case "$_dd_doc_count" in (''|*[!0-9]*) _dd_doc_count=0 ;; esac
    if [ "$_dd_doc_count" -gt 0 ]; then
        ok "readiness R5: $_dd_doc_count tracked markdown doc(s) for the doc plane to lint (docs.lint = $(devloop_config docs.lint "advisory"))"
        _dd_ready_score=$((_dd_ready_score + 1))
    else
        warn "readiness R5: no tracked markdown docs outside kanban/ and .claude/ -- the doc-hygiene plane has nothing to lint"
        _dd_next_add "write at least a README.md (and a CLAUDE.md), then re-run --readiness"
    fi

    # --- score + next actions ---------------------------------------------
    echo ""
    _dd_label="not ready"
    [ "$_dd_ready_score" -ge 2 ] && _dd_label="partially ready"
    [ "$_dd_ready_score" -ge 4 ] && _dd_label="nearly ready"
    [ "$_dd_ready_score" -ge 5 ] && _dd_label="ready"
    echo "[doctor] readiness score: $_dd_ready_score/$_dd_ready_max ($_dd_label)"
    if [ -n "$_dd_next" ]; then
        echo "[doctor] next actions (in order):"
        printf '%s' "$_dd_next" | sed 's/^/[doctor]   - /'
    else
        echo "[doctor] next actions: none -- this repo is ready. Pick an intensity: adopt-apply.sh --intensity observe|advisory|gate"
    fi
    [ "$_dd_detect" = /dev/null ] || rm -f "$_dd_detect"
fi

config_path="$repo_root/.claude/maxine-agents.json"
if [ ! -f "$config_path" ] && [ -f "$repo_root/.claude/dev-loop.json" ]; then
    config_path="$repo_root/.claude/dev-loop.json"
    warn "old config name .claude/dev-loop.json: run scripts/migrate-maxine-names.sh or rename it"
fi
if [ ! -f "$config_path" ]; then
    echo "[doctor] note: no .claude/maxine-agents.json found -- this repo hasn't run /maxine-agents:init yet. Nothing to doctor."
    exit 0
fi

# =============================================================================
# Structural: is the config file actually readable JSON? This is the ONE
# check bypassing devloop_config's own jq-preferring dispatch on purpose --
# _devloop_jq_getpath discards jq's parse-error stderr and only inspects
# stdout (docs/config-spec.md's documented asymmetry), so it can never tell
# "malformed" from "key absent". The awk parser CAN (loud rc 2 on a subset
# violation / syntax error) and is the zero-dependency floor tool anyway, so
# it is invoked directly here regardless of whether jq is also present.
# =============================================================================
_dd_config_parse_or_exit
ok "$config_path parses"

# =============================================================================
# 1. Every curated knob resolves.
# =============================================================================
echo ""
echo "-- knobs --"
# "<key>:<always-required|optional>" -- always-required = repo-required, no
# universal default AND no fallback derivation (docs/config-spec.md "Default
# —" rows minus the ones with a documented auto-derivation path); unresolved
# there is a WARNING (still advisory -- doctor never fails on it). Optional
# knobs always resolve to SOME value (their own defaults.json default), so
# an unresolved optional knob would itself indicate a resolver problem.
# kanban.repo and promotion.repo are handled SEPARATELY below, not in this
# table: both are repo-required in the abstract, but each has a real,
# documented conditional/fallback (kanban.repo only matters when
# kanban.source is "issues"; promotion.repo is only needed to promote
# cards, docs/config-spec.md "Cross-repo promotion") that would
# make a blanket "required" check a false positive for the common case.
knob_table="cardPrefixes:optional
topTier:optional
kanban.source:optional
worktree.required:optional
guards.protectedBranches:optional
memory.shared:optional
pullMode.default:optional
gate.test:always-required
gate.lint:optional"

# The probe loop below resolves each row's key through devloop_config "$key",
# so no static miner can see these keys at that call site. The config guards
# (tests/check-doc-code-consistency.sh, tests/check-defaults-complete.sh)
# read the registration lines below as if each key were a literal call site;
# keep them identical to knob_table above.
# devloop-config-key: cardPrefixes topTier kanban.source worktree.required
# devloop-config-key: guards.protectedBranches memory.shared pullMode.default
# devloop-config-key: gate.test gate.lint

while IFS= read -r row; do
    [ -z "$row" ] && continue
    key="${row%%:*}"
    kind="${row#*:}"
    val=$(devloop_config "$key" 2>/dev/null)
    if [ -n "$val" ]; then
        ok "$key = $val"
    elif [ "$kind" = "always-required" ]; then
        warn "$key is unresolved (repo-required per the plugin's docs/config-spec.md -- some features that need it will fail closed)"
    else
        note "$key unresolved (optional; a default applies where read)"
    fi
done <<EOF
$knob_table
EOF

kanban_source_probe=$(_kanban_effective_source)
kanban_repo_probe=$(devloop_config kanban.repo 2>/dev/null || true)
if [ -n "$kanban_repo_probe" ]; then
    ok "kanban.repo = $kanban_repo_probe"
elif [ "$kanban_source_probe" = "issues" ]; then
    warn "kanban.repo is unresolved but kanban.source is 'issues' -- Issues-plane calls will fail to resolve a target repo"
else
    note "kanban.repo unresolved (kanban.source is '$kanban_source_probe', not issues -- not needed)"
fi
if [ "$kanban_source_probe" = "refs" ]; then
    tracker_probe=$(devloop_config tracker.remote "origin")
    if ! _refs_remote >/dev/null 2>&1; then
        warn "kanban.source is 'refs' but tracker.remote '$(printf '%s' "$tracker_probe" | tr -c 'A-Za-z0-9._:/@~+-' '?')' is unreachable: refused, since it is not a configured remote, an existing directory or a URL (git never sees it)"
    elif git ls-remote "$tracker_probe" >/dev/null 2>&1; then
        ok "tracker.remote '$tracker_probe' reachable (refs kanban plane)"
    else
        warn "kanban.source is 'refs' but tracker.remote '$tracker_probe' is unreachable -- card reads will serve the stale cache and writes will refuse until it is"
    fi
fi

promotion_repo_probe=$(devloop_config promotion.repo 2>/dev/null || true)
if [ -n "$promotion_repo_probe" ]; then
    ok "promotion.repo = $promotion_repo_probe"
else
    note "promotion.repo unresolved -- promote-card.sh refuses until promotion.repo is set (or --to is passed); only a problem if you promote cards"
fi

# =============================================================================
# 2. gate.test's entry point exists + is executable.
# =============================================================================
echo ""
echo "-- gate entry point --"
gate_test=$(devloop_config gate.test 2>/dev/null || true)
if [ -z "$gate_test" ]; then
    warn "gate.test is unresolved -- nothing to check"
else
    first_tok=$(_dd_cmd_word "$gate_test")
    # A bare word is a typed command (`npm test`), not a repo path.
    case "$first_tok" in
        /*) resolved="$first_tok" ;;
        */*|*.sh) resolved="$repo_root/$first_tok" ;;
        *) resolved="" ;;
    esac
    if [ -z "$resolved" ]; then
        if bare_kind=$(_dd_bare_word_kind "$first_tok"); then
            ok "gate.test command '$first_tok' is $bare_kind"
        else
            warn "gate.test resolves to '$gate_test' but command '$first_tok' is not on PATH"
        fi
    elif [ ! -e "$resolved" ]; then
        warn "gate.test resolves to '$gate_test' but '$resolved' does not exist"
    elif [ ! -x "$resolved" ]; then
        warn "gate.test resolves to '$gate_test' but '$resolved' is not executable"
    else
        ok "gate.test entry point exists + executable ($resolved)"
    fi
fi

# =============================================================================
# 3. PR-gate coherence -- gate.prRequires demands a stamp that
# gate.stampCommands has nothing configured to write. Both resolve through
# the SAME explicit fallbacks stamp-tests-green.sh / check-pre-pr.sh
# themselves use, not CLAUDE_PLUGIN_ROOT/defaults.json -- this script has no
# plugin context when run standalone (matches devloop_config's other
# explicit-fallback call sites in this file). The prRequires test mirrors
# check-pre-pr.sh's OWN membership check (`grep -qF '"tests-green"'`), not a
# generic "any entries" test -- "tests-green" is the one requirement tag the
# marker plane actually understands today, so a hypothetical future
# gate.prRequires tag unrelated to the stamp must never false-positive here.
# =============================================================================
echo ""
echo "-- PR gate coherence --"
pr_requires_raw=$(devloop_config gate.prRequires '["tests-green","review-clean"]')
stamp_cmds_raw=$(devloop_config gate.stampCommands '[]')
if printf '%s' "$pr_requires_raw" | grep -qF '"tests-green"' && ! printf '%s' "$stamp_cmds_raw" | grep -q '"[^"]*"'; then
    warn "your PR gate can never be satisfied: prRequires demands a stamp nothing is configured to write (set gate.stampCommands or clear gate.prRequires)"
else
    ok "gate.prRequires / gate.stampCommands are coherent"
fi
# merge-gate needs a command whose green run on the exact head it can stamp.
# Read from the default branch's COMMITTED config (the newer of the local default branch and origin/<default>, what the merge legs use),
# not the working tree.
# rc 1 (positively none) keeps the "main" default; rc 2 (git or the remote could not answer, or remotes exist but
# none is origin) is reported as unresolved -- never "coherent (committed config of main)" read from the defaults.
_dd_rc=0; _devloop_default_base_resolve 2>/dev/null || _dd_rc=$?
_dd_def="${DL_DEFAULT_BASE#origin/}"; [ -n "$_dd_def" ] || _dd_def=main
if [ "$_dd_rc" -ne 2 ]; then
    merge_req_raw=$(devloop_committed_config merge.requires '["main-current","merge-gate","head-pinned"]')
fi
if [ "$_dd_rc" -eq 2 ]; then
    warn "could not resolve the default branch (${DL_DEFAULT_BASE_ERR:-git did not answer}); merge.requires / gate.merge coherence of its committed config was not checked"
elif printf '%s' "$merge_req_raw" | grep -qF '"merge-gate"' \
    && [ -z "$(devloop_committed_config gate.merge "")" ] && [ -z "$(devloop_committed_config gate.test "")" ]; then
    warn "merge.requires has merge-gate but neither gate.merge nor gate.test is set in the committed config of $_dd_def; no merge can be stamped (commit gate.test or gate.merge to $_dd_def; if init just wrote the config, commit the files init wrote)"
else
    ok "merge.requires / gate.merge are coherent (committed config of $_dd_def)"
fi
# The review-clean leg is what makes the review panel mandatory.
pr_requires_rc=$(devloop_config gate.prRequires '["tests-green","review-clean"]')
if printf '%s' "$pr_requires_rc" | grep -qF '"review-clean"'; then
    ok "gate.prRequires enforces the review panel (review-clean)"
else
    warn "review panel enforcement is off; PRs can be created unreviewed (add \"review-clean\" to gate.prRequires)"
fi

# =============================================================================
# 3a. Coverage -- every repo with a gate carries a coverage DECISION:
# either gate.coverage.command + floor (the generic leg check-pre-pr.sh and
# stamp-coverage.sh enforce), or gate.coverage.floor null with a reason (an
# explicit "no coverage", silent here). A repo with a gate and neither is a
# gap, not a choice: WARN. With the leg on, the last coverage stamp is read
# back (HEAD-coverage.json): a total under the floor WARNs (every PR is
# blocked), and -- the ratchet -- a total more than gate.coverage.ratchetStep
# above the floor WARNs until the floor is raised to it, unless
# gate.coverage.ratchet is false. Advisory only, like everything here.
# =============================================================================
echo ""
echo "-- coverage --"
_dd_cov_cmd=$(devloop_config gate.coverage.command "")
_dd_cov_reason=$(devloop_config gate.coverage.reason "")
_dd_cov_ratchet=$(devloop_config gate.coverage.ratchet true)
_dd_cov_step=$(devloop_config gate.coverage.ratchetStep 1)
case "$_dd_cov_step" in ''|*[!0-9.]*) _dd_cov_step=1 ;; esac
# the floor as set in the on-disk .claude/maxine-agents.json (devloop_config's file; the merged default
# turns an explicit null into 0): null = the recorded
# "no coverage" decision (the leg is off); absent = the default 0; present and not a number = WARN
# "is it null" and "what is it" from the same awk reader on every host
_dd_frc=0
devloop_config_is_null gate.coverage.floor 2>/dev/null || _dd_frc=$?
if [ "$_dd_frc" -eq 0 ]; then   # exactly that key, jq or not
    _dd_cov_floor=null
elif [ "$_dd_frc" -eq 1 ]; then
    _dd_cov_floor=$(_devloop_awk_getpath "${_MAXINE_AGENTS_CFG_JSON:-}" gate.coverage.floor 2>/dev/null) || _dd_frc=$?
    [ "$_dd_frc" -le 1 ] && { [ -n "$_dd_cov_floor" ] || _dd_cov_floor=0; }
fi
[ "$_dd_frc" -gt 1 ] && _dd_cov_floor="unreadable (the config reader refuses the value on gate.coverage.floor's path)"
if [ -n "$_dd_cov_cmd" ] && [ "$_dd_cov_floor" = "null" ]; then
    ok "gate.coverage: off by decision (floor null${_dd_cov_reason:+ -- $_dd_cov_reason}); gate.coverage.command '$_dd_cov_cmd' is not gated"
elif [ -n "$_dd_cov_cmd" ]; then
    case "$_dd_cov_cmd" in
        *[\;\&\|\<\>\(\)\$\`\"\'\\]*)
            warn "gate.coverage.command ('$_dd_cov_cmd') is not one command word plus plain arguments: stamp-coverage.sh can never match a command with shell operators, redirects or quotes, so no stamp is written and every gh pr create is blocked -- wrap it in a script (e.g. scripts/coverage.sh) and name that" ;;
    esac
    case "$_dd_cov_floor" in
        ''|*[!0-9.]*|.*|*.|*.*.*)
            warn "gate.coverage.floor ('$_dd_cov_floor') is not a number: check-pre-pr.sh blocks every gh pr create until it is a percent (or null for no coverage)"
            _dd_cov_floor="" ;;
        *) ok "gate.coverage: command '$_dd_cov_cmd', floor $_dd_cov_floor% (ratchet $_dd_cov_ratchet, step $_dd_cov_step)" ;;
    esac
    _dd_cov_marker="$repo_root/.claude/.pr-checks/HEAD-coverage.json"
    if [ -z "$_dd_cov_floor" ]; then
        :
    elif [ -f "$_dd_cov_marker" ]; then
        _dd_cov_total=$(_devloop_getpath "$(cat "$_dd_cov_marker" 2>/dev/null)" total 2>/dev/null) || _dd_cov_total=""
        case "$_dd_cov_total" in
            ''|*[!0-9.]*)
                warn "the last coverage stamp ($_dd_cov_marker) carries no numeric total -- re-run gate.coverage.command so stamp-coverage.sh can record one" ;;
            *)
                if awk -v t="$_dd_cov_total" -v f="$_dd_cov_floor" 'BEGIN { exit !(t + 0 < f + 0) }'; then
                    warn "coverage measured at ${_dd_cov_total}% is below gate.coverage.floor (${_dd_cov_floor}%): gh pr create is blocked until the total recovers"
                elif [ "$_dd_cov_ratchet" != "false" ] \
                    && awk -v t="$_dd_cov_total" -v f="$_dd_cov_floor" -v s="$_dd_cov_step" 'BEGIN { exit !((t + 0) - (f + 0) > s + 0) }'; then
                    warn "coverage measured at ${_dd_cov_total}% exceeds gate.coverage.floor (${_dd_cov_floor}%) by more than ratchetStep ($_dd_cov_step) -- ratchet: raise gate.coverage.floor to $_dd_cov_total in .claude/maxine-agents.json (set gate.coverage.ratchet false to stop this nag)"
                else
                    ok "last coverage stamp ${_dd_cov_total}% holds the floor ${_dd_cov_floor}%"
                fi ;;
        esac
    else
        note "no coverage stamp yet at $_dd_cov_marker -- run gate.coverage.command once ('$_dd_cov_cmd'); stamp-coverage.sh records the total"
    fi
elif [ -n "$_dd_cov_reason" ] || [ "$_dd_cov_floor" = "null" ]; then
    ok "gate.coverage: none by decision${_dd_cov_reason:+ -- $_dd_cov_reason}"
elif [ -n "$(devloop_config gate.test 2>/dev/null || true)" ]; then
    warn "gate.coverage is unset while this repo has a gate (gate.test): set gate.coverage.command + gate.coverage.floor (/maxine-agents:init's coverage question renders scripts/coverage.sh for a detected toolchain), or record the decision as gate.coverage.floor null with a gate.coverage.reason"
else
    note "gate.coverage unset and no gate.test -- nothing to measure yet"
fi

# =============================================================================
# 3b. gh default repository vs origin. On a fork gh resolves its
# default repo to the PARENT unless `gh repo set-default` ran, so any gh call
# without -R lands on the wrong repository. The plugin's own scripts pin
# -R <origin slug>; a hand-typed `gh pr ...` (and the command prompts) do
# not. Advisory only: silent with no gh, a failing/unauthenticated gh, an
# empty view, or an origin that names no owner/repo.
# =============================================================================
echo ""
echo "-- gh default repository --"
if ! command -v gh >/dev/null 2>&1; then
    note "gh not on PATH -- skipping the gh default-repository check"
else
    _dd_origin_slug=$(devloop_origin_slug "$repo_root" 2>/dev/null || true)
    if [ -z "$_dd_origin_slug" ]; then
        note "origin names no owner/repo -- skipping the gh default-repository check"
    else
        _dd_gh_default=$(cd "$repo_root" && devloop_bounded 8 gh repo set-default --view 2>/dev/null </dev/null | sed -n '1p' | tr -d '\r' || true)
        _dd_gh_default=$(printf '%s' "$_dd_gh_default" | tr -d '[:space:]')
        if [ -n "$_dd_gh_default" ]; then
            # compare owner/repo only (either side may carry a HOST/ prefix), case-insensitively
            _dd_a=$(printf '%s' "$_dd_gh_default" | awk -F/ '{ if (NF >= 2) print $(NF-1) "/" $NF; else print $0 }' | tr 'A-Z' 'a-z')
            _dd_b=$(printf '%s' "$_dd_origin_slug" | awk -F/ '{ if (NF >= 2) print $(NF-1) "/" $NF; else print $0 }' | tr 'A-Z' 'a-z')
            if [ "$_dd_a" != "$_dd_b" ]; then
                warn "gh's default repository is $_dd_gh_default but origin is $_dd_origin_slug (a fork resolves to its parent) -- bare 'gh pr ...' commands target the wrong repo; run: gh repo set-default $_dd_origin_slug"
            else
                ok "gh's default repository matches origin ($_dd_origin_slug)"
            fi
        fi
    fi
fi

# =============================================================================
# 4. issues-mode label vocabulary present.
# =============================================================================
echo ""
echo "-- kanban labels --"
kanban_source=$(_kanban_effective_source)
if [ "$kanban_source" != "issues" ]; then
    note "kanban.source is '$kanban_source' -- label-vocabulary check only applies to issues mode, skipping"
elif ! command -v gh >/dev/null 2>&1; then
    note "gh not on PATH -- skipping label-vocabulary check"
else
    kanban_repo=$(devloop_config kanban.repo 2>/dev/null || true)
    if [ -z "$kanban_repo" ]; then
        warn "kanban.source is issues but kanban.repo is unresolved -- cannot check labels"
    else
        # a label list passes on a repo whose Issues are switched
        # off, so ask the repo directly. Over REST (`gh repo view
        # --json` and `gh label list` are GraphQL, refused in cloud sessions):
        # the repository object's has_issues, read by gh's own --jq (no system
        # jq, the no-system-jq gate). Advisory only: a gh failure, an offline
        # run or an unparseable reply leaves the flag empty and says nothing.
        issues_enabled=$(MAXINE_AGENTS_PR_TIMEOUT=15 devloop_repo_rest_get "$kanban_repo" '.has_issues' 2>/dev/null </dev/null || true)
        case "$issues_enabled" in true|false) ;; *) issues_enabled="" ;; esac
        if [ "$issues_enabled" = "false" ]; then
            warn "kanban.source is issues but GitHub Issues are disabled on $kanban_repo (hasIssuesEnabled=false) -- every kanban call will fail; enable Issues in the repo settings, or set kanban.source: files"
        fi
        # a paged REST read of repos/<o>/<r>/labels: a failed or truncated page fails the whole read
        existing=$(MAXINE_AGENTS_PR_TIMEOUT=30 devloop_repo_rest_labels "$kanban_repo" 2>/dev/null </dev/null || true)
        if [ -z "$existing" ]; then
            warn "could not list labels on $kanban_repo (offline, no auth, or the repo has zero labels) -- run 'kanban.sh init' to bootstrap"
        else
            missing=""
            for lbl in state:backlog state:staged state:in-progress state:review state:done state:promoted candidate:plugin; do
                printf '%s\n' "$existing" | grep -qxF "$lbl" || missing="${missing}${lbl},"
            done
            if [ -n "$missing" ]; then
                warn "kanban label vocabulary incomplete on $kanban_repo: missing ${missing%,} -- run 'kanban.sh init' to bootstrap"
            else
                ok "kanban label vocabulary present on $kanban_repo"
            fi
        fi
    fi
fi

# =============================================================================
# 4b. access policy: only when one of its knobs is on -- the default makes no gh call.
# =============================================================================
access_lock=$(devloop_config access.lockConversations false 2>/dev/null || echo false)
access_limit=$(devloop_config access.interactionLimit off 2>/dev/null || echo off)
if [ "$access_lock" = "true" ] || [ "$access_limit" != "off" ]; then
    echo ""
    echo "-- access policy --"
    access_line=$("$_dd_dir/access-apply.sh" status 2>/dev/null || true)
    access_line=${access_line#access: }
    access_have=$(printf '%s' "$access_line" | sed -n 's/.*interaction limit \([^,]*\), expires.*/\1/p')
    access_l=$(printf '%s' "$access_line" | sed -n 's/.*conversations locked \([0-9?]*\)\/.*/\1/p')
    access_t=$(printf '%s' "$access_line" | sed -n 's/.*conversations locked [0-9?]*\/\([0-9?]*\).*/\1/p')
    if [ -z "$access_line" ]; then
        warn "access policy: scripts/access-apply.sh status printed nothing"
    elif [ "$access_limit" != "off" ] && [ "$access_have" != "$access_limit" ] && [ "${access_have#n/a}" = "$access_have" ]; then
        warn "access policy: $access_line -- access.interactionLimit wants $access_limit; run scripts/access-apply.sh (an owner action)"
    elif [ "$access_lock" = "true" ] && { [ "$access_l" = "?" ] || [ "$access_t" = "?" ] || [ -z "$access_t" ]; }; then
        warn "access policy: $access_line -- lock coverage could not be read (the issue listing failed); run scripts/access-apply.sh status again"
    elif [ "$access_lock" = "true" ] && [ "$access_l" != "$access_t" ]; then
        warn "access policy: $access_line -- some conversations are unlocked; run scripts/access-apply.sh --sweep"
    elif [ "${access_have#n/a}" != "$access_have" ]; then
        ok "access policy: $access_line (GitHub has no interaction limits for a private repository)"
    else
        ok "access policy: $access_line"
    fi
fi

# =============================================================================
# 5. Memory chain end-to-end.
# =============================================================================
echo ""
echo "-- memory durability --"
memory_shared=$(devloop_config memory.shared "false")
memory_choice=$(_devloop_getpath "$(cat "$config_path" 2>/dev/null)" memory.shared 2>/dev/null) || memory_choice=""
if [ "$memory_shared" != "true" ] && [ "$memory_choice" = "false" ]; then
    note "memory sharing is off (memory.shared is false in .claude/maxine-agents.json, the choice made at init) -- this repo's memories stay machine-local; set memory.shared: true to change that."
elif [ "$memory_shared" != "true" ]; then
    warn "memory durability is OFF (memory.shared is not true) -- this repo's memories will stay machine-local. Recommended: re-run /maxine-agents:init and opt in, or set memory.shared: true directly."
else
    key=$(echo "$repo_root" | sed 's/[^a-zA-Z0-9]/-/g')
    harness_mem="$HOME/.claude/projects/$key/memory"
    target="$repo_root/.claude/memory"
    if [ ! -L "$harness_mem" ]; then
        warn "memory.shared is true but the harness symlink ($harness_mem) does not exist or is not a symlink -- run scripts/setup-shared-memory.sh"
    else
        existing_link=$(readlink "$harness_mem" 2>/dev/null || true)
        if [ "$existing_link" != "$target" ]; then
            warn "memory.shared is true but $harness_mem points at '$existing_link', not '$target' -- run scripts/setup-shared-memory.sh"
        else
            ok "harness symlink resolves ($harness_mem -> $target)"
            if [ -d "$repo_root/.git" ] || git -C "$repo_root" rev-parse --git-dir >/dev/null 2>&1; then
                if git -C "$repo_root" ls-files --error-unmatch "$target/MEMORY.md" >/dev/null 2>&1 \
                    || git -C "$repo_root" ls-files -- ".claude/memory" 2>/dev/null | grep -q .; then
                    ok "$target is git-tracked"
                else
                    warn "$target exists but is not git-tracked yet -- commit .claude/memory/ so it travels with the repo"
                fi
            fi
            sync_log="$repo_root/.claude/.memory-sync.log"
            if [ -f "$sync_log" ]; then
                last_line=$(tail -1 "$sync_log" 2>/dev/null)
                ok "memory-sync log present ($sync_log, last entry: $(printf '%s' "$last_line" | head -c 80))"
                # Last line matches the structured
                # "<ISO-ts> <leg> <ok|fail> <detail>" breadcrumb
                # hooks/sync-shared-memory.sh appends on every real sync
                # attempt -- a `fail` there means the most recent push
                # attempt did not reach origin (the silent-for-a-day+
                # shape). Older/unstructured log content (written before it)
                # never matches this pattern, so it never false-positives.
                if printf '%s' "$last_line" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z [A-Za-z_-]+ fail '; then
                    warn "last memory-sync attempt FAILED ($sync_log's last line) -- push manually (git push) or inspect $sync_log for the failing leg"
                fi
            else
                note "no $sync_log yet -- normal before the first Stop hook has fired in this repo"
            fi
        fi
    fi

    # setup-shared-memory.sh backs a real harness memory dir up to
    # memory.bak.<ts> and now migrates its *.md into $target. A backup holding
    # a *.md the store lacks (by name) means memories silently dropped out of
    # context (an older setup run, or a copy that failed) -- advisory WARN.
    for bak_dir in "$harness_mem".bak.*; do
        [ -d "$bak_dir" ] || continue
        unmigrated=0
        for bak_md in "$bak_dir"/*.md; do
            [ -f "$bak_md" ] || continue
            [ -e "$target/$(basename "$bak_md")" ] || unmigrated=$((unmigrated + 1))
        done
        if [ "$unmigrated" -gt 0 ]; then
            warn "$bak_dir holds $unmigrated memory file(s) not in $target -- they are out of context; copy them over (cp -n $bak_dir/*.md $target/) and add their lines to MEMORY.md"
        fi
    done

    # Independent of the log (a human could
    # have committed .claude/memory/ changes without the hook ever firing),
    # a protected branch with an upstream configured but local
    # .claude/memory/ commits it hasn't reached is committed-but-unpushed --
    # durability broke silently even if nothing ever logged a `fail`. Only
    # checked on a protected branch (guards.protectedBranches, default
    # ["main"]): the hook itself never pushes from a non-protected branch by
    # design (worktree sessions ship memory edits via PR instead), so being
    # "ahead" there is expected, not a failure. No upstream configured at
    # all (a fresh/local-only repo) skips silently -- nothing to be behind.
    branch_now=$(git -C "$repo_root" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    protected_raw=$(devloop_config guards.protectedBranches '["main"]')
    if [ -n "$branch_now" ] && printf '%s' "$protected_raw" | grep -qF "\"$branch_now\"" \
        && git -C "$repo_root" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
        ahead_count=$(git -C "$repo_root" rev-list --count '@{u}..HEAD' -- .claude/memory 2>/dev/null)
        case "$ahead_count" in ''|*[!0-9]*) ahead_count=0 ;; esac
        if [ "$ahead_count" -gt 0 ]; then
            warn "$ahead_count local .claude/memory/ commit(s) are ahead of the upstream tracking branch (committed but unpushed) -- push manually (git push) or check $repo_root/.claude/.memory-sync.log for why the Stop hook didn't"
        fi
    fi

    # (Guard only): the Stop hook commits + pushes .claude/memory/ to the
    # protected branch with no human in the loop, and kanban card bodies are
    # untrusted GitHub Issue text -- an Issue that gets an agent to "remember"
    # something reaches that branch unreviewed. Same protected-branch test as
    # hooks/sync-shared-memory.sh (an empty guards.protectedBranches matches
    # every branch there, so it does here); effective source via the resolver.
    # Advisory; the mitigation itself is the owner's call.
    if [ -n "$branch_now" ] && [ "$(_kanban_effective_source)" = "issues" ] \
        && { [ -z "$protected_raw" ] || printf '%s' "$protected_raw" | grep -qF "\"$branch_now\""; }; then
        warn "memory.shared pushes .claude/memory/ to protected branch '$branch_now' unreviewed while kanban.source is 'issues' -- Issue text is untrusted input and can reach that branch through shared memory; set memory.shared to false or kanban.source to files to remove the exposure"
    fi
fi

# =============================================================================
# 5b. Redaction: the deny-list the redaction guard enforces. WARN when
#     the private-repository list was never fetched here, and when this repo has a
#     remote but no card-id prefix is denied (a private repo's card ids would pass).
# =============================================================================
echo ""
echo "-- redaction --"
if [ "$(devloop_config redact.enabled true)" = "false" ]; then
    ok "redaction guard off (redact.enabled is false)"
else
    # shellcheck source=/dev/null
    . "$_dd_lib_dir/redact.sh"
    _dd_re=$(devloop_redact_entries 2>/dev/null)
    if devloop_redact_known; then
        ok "redaction: private-repository list known ($(printf '%s\n' "$_dd_re" | grep -c '^slug') private repositories)"
    else
        warn "redaction: the private-repository list has never been fetched on this machine (gh offline or not signed in?), so every gh write, commit and push into a public repo is blocked -- run scripts/redact.sh --refresh, or write ~/.claude/maxine-agents/redact-extras.txt to declare the list by hand"
    fi
    # only a repo whose remotes are not all private can leak a private repo's card ids
    _dd_rr=$(devloop_redact_remote_slugs "$(_devloop_repo_root)" 2>/dev/null)
    if printf '%s\n' "$_dd_re" | grep -q '^prefix'; then
        ok "redaction: card-id prefixes denied: $(printf '%s\n' "$_dd_re" | awk -F '\t' '$1 == "prefix" { printf "%s ", $2 }')"
    elif [ -z "$_dd_rr" ]; then
        ok "redaction: no remote, nothing to leak to (no card-id prefix is denied)"
    else
        warn "redaction: no card-id prefix is denied, so a private repo's card ids would pass into a public repo -- register your private checkouts (scripts/repos-register.sh <path>; their committed cardPrefixes and redact.* are read) or add prefix:/term: lines to ~/.claude/maxine-agents/redact-extras.txt (docs/redaction.md)"
    fi
fi

# =============================================================================
# 5c. Agent cap: the effective cap on concurrent subagents, and any override.
# =============================================================================
echo ""
echo "-- agent cap --"
_dd_cap=$("$_dd_dir/agent-cap.sh" show 2>/dev/null)
if [ -n "$_dd_cap" ]; then
    ok "${_dd_cap#agent-cap: } (scripts/agent-cap.sh set|clear changes the override)"
else
    warn "agent cap: scripts/agent-cap.sh show printed nothing"
fi

# =============================================================================
# 6. Dependency tier table.
# =============================================================================
echo ""
echo "-- dependency tiers --"
devloop_deps_table | sed 's/^/[doctor] /'

# =============================================================================
# 7. Plugin-hook liveness (delegated to check-plugin-infra.sh).
# =============================================================================
echo ""
echo "-- plugin-hook liveness (delegates to check-plugin-infra.sh) --"
cpi="$_dd_dir/check-plugin-infra.sh"
if [ -x "$cpi" ]; then
    cpi_out=$("$cpi" --consumer-root "$repo_root" --installed-plugins-file "$installed_file" 2>&1)
    cpi_rc=$?
    printf '%s\n' "$cpi_out" | sed 's/^/[doctor] /'
    if [ "$cpi_rc" -ne 0 ]; then
        warn "check-plugin-infra.sh reported RED line(s) above -- doctor treats this as advisory, not structural"
    else
        ok "check-plugin-infra.sh reports clean"
    fi
else
    note "check-plugin-infra.sh not found next to devloop-doctor.sh -- skipping hook-liveness delegation"
fi

# =============================================================================
# 8. swift-lsp companion recommendation.
# =============================================================================
echo ""
echo "-- swift-lsp companion --"
swift_like=false
if [ -n "$(find "$repo_root" -maxdepth 5 -name Package.swift -not -path '*/.build/*' -print -quit 2>/dev/null)" ]; then
    swift_like=true
elif [ -n "$(find "$repo_root" -maxdepth 4 -iname '*.xcodeproj' -not -path '*/.build/*' -print -quit 2>/dev/null)" ]; then
    swift_like=true
fi
if [ "$swift_like" != "true" ]; then
    note "no Package.swift / *.xcodeproj detected -- swift-lsp recommendation does not apply"
elif [ -f "$installed_file" ] && grep -q '"swift-lsp@' "$installed_file" 2>/dev/null; then
    ok "swift-lsp companion plugin is installed"
else
    warn "this looks like a Swift repo but the swift-lsp@claude-plugins-official companion plugin is not installed -- run /plugin install swift-lsp@claude-plugins-official for cross-file Swift code intelligence (workspace-root caveat: it must be rooted at the Swift package root and cannot be restarted mid-session)"
fi

# =============================================================================
# 9. Signing -- advisory WARNING when swift.developmentTeam is
# found COMMITTED in tracked .claude/maxine-agents.json: team ids are per-
# developer/per-machine, so a public consumer repo would publish the
# owner's team id (the exact problem this check catches -- see
# docs/config-spec.md "Signing"). Reads the config file's own raw JSON
# directly via the awk parser (mirrors check 1's structural read above),
# never the devloop_config() resolver (which would also resolve
# MAXINE_AGENTS_SWIFT_DEVELOPMENTTEAM/defaults.json/fallback layers), and this
# check cares ONLY about what is physically committed to
# .claude/maxine-agents.json, not the effective resolved value. No warning when
# the key is absent, or when .claude/signing.local is also present (the
# per-machine file the resolution now prefers -- its presence means the
# migration this WARNING nudges toward has already happened, or at least
# started).
# =============================================================================
echo ""
echo "-- signing --"
tracked_team=$(awk -v key=swift.developmentTeam -v mode=getpath -f "$_awk_json" "$config_path" 2>/dev/null)
signing_local_path="$repo_root/.claude/signing.local"
if [ -z "$tracked_team" ]; then
    note "no swift.developmentTeam in tracked config (nothing to warn about)"
elif [ -e "$signing_local_path" ]; then
    ok "swift.developmentTeam is tracked but $signing_local_path is also present -- assuming it's covered"
else
    warn "swift.developmentTeam ('$tracked_team') is committed in tracked $config_path -- team ids are per-machine; prefer .claude/signing.local (see the plugin's docs/config-spec.md 'Signing')"
fi

# =============================================================================
# 10. Prompt audit -- an advisory pointer, never a probe. The prose a
# repo hands the model (CLAUDE.md, .claude/rules/, skills) reads best as
# judgement statements with a reason; ritual phrasing and caps-lock rules cost
# tokens and turns. Claude Code's own `/doctor prompt-audit` reports that for
# the consumer repo. Doctor stays read-only here: a note, no file scan, no WARNING.
# =============================================================================
echo ""
echo "-- prompt audit --"
note "prompt audit: run Claude Code's '/doctor prompt-audit' over this repo's CLAUDE.md, .claude/rules/ and skills for ritual phrasing and caps-lock rules"

# =============================================================================
# 11. Minimum plugin version -- the repo's committed-in-the-working-
# tree minPluginVersion (a string, or a map per plugin; env MAXINE_AGENTS_MINPLUGINVERSION
# overrides; a malformed value is reported unreadable) against the installed
# plugin (lib/plugin-version.sh: the running copy, else installed_plugins.json).
# WARNING per unmet minimum, with the exact update-and-reload line.
# =============================================================================
echo ""
echo "-- minimum plugin version --"
# env MAXINE_AGENTS_MINPLUGINVERSION overrides the file, as on every other surface
if [ -n "${MAXINE_AGENTS_MINPLUGINVERSION:-}" ]; then
    _dd_min_specs=$(devloop_repo_min_specs)
else
    _dd_min_specs=$(devloop_repo_min_specs "$(cat "$config_path" 2>/dev/null)")
fi
if [ -z "$_dd_min_specs" ]; then
    note "no minPluginVersion set (installed $_DL_PV_DEFAULT_PLUGIN $(devloop_installed_version "$_DL_PV_DEFAULT_PLUGIN" 2>/dev/null || echo unknown))"
elif _dd_min_lines=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$installed_file" devloop_min_unmet_lines "this repo (minPluginVersion)" "$_dd_min_specs"); then
    while IFS= read -r _dd_l; do
        [ -n "$_dd_l" ] && warn "$_dd_l"
    done <<DDMINEOF
$_dd_min_lines
DDMINEOF
else
    ok "installed plugins meet minPluginVersion ($(printf '%s' "$_dd_min_specs" | paste -sd' ' -))"
fi

# =============================================================================
# 12. Duplicated hooks and git hook managers -- advisory notes
# only, never a warning or a changed exit code. A plugin hook copied into a
# settings file fires twice; a git hook manager also acts on commit/push.
# Settings files are read with grep only; one that is absent, unreadable or not
# a regular file (a FIFO or device would block the read) is skipped. A hook name
# matches as a whole basename: the character before it is outside [A-Za-z0-9_-].
# =============================================================================
echo ""
echo "-- duplicated hooks / git hook managers --"
_dd_hooks_json="$_dd_dir/../hooks/hooks.json"
_dd_hook_names=$(grep -oE 'hooks/[A-Za-z0-9_-]+\.sh' "$_dd_hooks_json" 2>/dev/null | sed 's|^hooks/||' | sort -u)
for _dd_sf in "${HOME:-/nonexistent}/.claude/settings.json" "$repo_root/.claude/settings.json" "$repo_root/.claude/settings.local.json"; do
    [ -f "$_dd_sf" ] && [ -r "$_dd_sf" ] || continue
    _dd_cmds=$(grep '"command"' "$_dd_sf" 2>/dev/null)
    [ -n "$_dd_cmds" ] || continue
    while IFS= read -r _dd_hn; do
        [ -n "$_dd_hn" ] || continue
        case "$_dd_cmds" in
            (*[!A-Za-z0-9_-]"$_dd_hn"*) note "$_dd_sf registers $_dd_hn, which this plugin also runs; remove one copy" ;;
        esac
    done <<DDHOOKEOF
$_dd_hook_names
DDHOOKEOF
done
_dd_gm_tail="also runs on git commit/push; its hooks run inside git, after this plugin's tool-call guards"
_dd_hp=$(git -C "$repo_root" config --get core.hooksPath 2>/dev/null || true)
[ -z "$_dd_hp" ] || note "git core.hooksPath ($_dd_hp) $_dd_gm_tail"
[ ! -d "$repo_root/.husky" ] || note ".husky/ $_dd_gm_tail"
[ ! -f "$repo_root/.pre-commit-config.yaml" ] || note ".pre-commit-config.yaml $_dd_gm_tail"

# =============================================================================
# 13. Leftover worktrees -- advisory notes only. `worktree-sweep.sh status`
# (read-only) lists every worktree older than the stale window: a loop-owned
# one the sweep has not removed yet (no sweep since, a live process inside, a
# failed remove), one it keeps or leaves to the stop hook's orphan reaper,
# with the reason status gives, and "other", never swept: no loop shape, or a
# review or integration shape the loop did not mark at creation (a person's
# own review-* checkout). A git that cannot list worktrees is a warning.
# An agent-* worktree under worktree.root is loop-owned by name, whoever made it.
# =============================================================================
echo ""
echo "-- leftover worktrees --"
_dd_wt_left=$(cd "$repo_root" && "$_dd_dir/worktree-sweep.sh" status 2>/dev/null)
if [ -z "$_dd_wt_left" ]; then
    ok "no worktree older than the stale window"
else
    _dd_tab=$(printf '\t')
    while IFS= read -r _dd_l; do
        case "$_dd_l" in
            ("other "*) note "worktree ${_dd_l#other } is stale and not loop-owned: the sweep never removes it; remove it by hand if it is done" ;;
            ("error: "*) warn "worktree-sweep status: ${_dd_l#error: }" ;;
            (*"$_dd_tab"*) _dd_wl=${_dd_l%%"$_dd_tab"*}
                note "loop-owned ${_dd_wl%% *} worktree ${_dd_wl#* } is stale and the sweep does not remove it: ${_dd_l#*"$_dd_tab"}" ;;
            (?*) note "loop-owned ${_dd_l%% *} worktree ${_dd_l#* } is stale and not removed yet; the next sweep removes it unless the log says why it was kept (.claude/.subagentstop.log)" ;;
        esac
    done <<DDWTEOF
$_dd_wt_left
DDWTEOF
fi

# =============================================================================
echo ""
if [ "$FAIL" -ne 0 ]; then
    echo "== maxine-agents doctor: STRUCTURAL FAILURE =="
    exit 1
fi
echo "== maxine-agents doctor: ok ($WARN warning(s)) =="
exit 0
