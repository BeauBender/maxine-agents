#!/bin/bash
# scripts/init-detect.sh: The first stage of the abstract-factory
# `/maxine-agents:init` onboarding command: probes the repo's shape and emits a
# structured, bash-3.2-parseable report on stdout — detect, don't assume.
#
# Report grammar (two line kinds, both `KEY=VALUE`, comma-joined for
# multi-value facts — never JSON, so both the calling command doc and
# tests/check-init-detect.sh can parse it with plain `sed`/`case`):
#   FACT=value            -- one detected fact, see the KEY LIST below.
#   QUESTION=id<TAB>header<TAB>question-text<TAB>opt1label:opt1desc<TAB>...
#                          -- a genuinely-ambiguous interview question,
#                             emitted ONLY when detect could not resolve
#                             the knob on its own (the MODEL
#                             asks [AskUserQuestion]; the script provides
#                             the questions as structured output). Each
#                             option field is "label:description". The
#                             calling command doc (commands/init.md) turns
#                             each QUESTION line 1:1 into one AskUserQuestion
#                             call — the question TEXT is single-sourced
#                             here so it never drifts from what was
#                             actually detected.
#
# KEY LIST (FACT lines, always emitted, empty string when unresolved):
#   REPO_ROOT                 -- absolute path this report was computed against
#   SPM_PACKAGES               -- comma list of dirs containing a Package.swift
#   XCODEBUILD_AVAILABLE       -- true|false
#   XCODE_PROJECTS             -- comma list of *.xcodeproj relative paths
#   XCODE_SCHEMES               -- comma list of schemes for the FIRST project
#   SWIFT_DETECTED              -- true iff SPM_PACKAGES or XCODE_PROJECTS nonempty
#   LINT_CONFIG                 -- .swiftlint.yml relative path, or empty
#   TEST_ENTRY_POINTS           -- comma list, e.g. scripts/test.sh,Makefile:test
#   CI_PRESENT                  -- true|false
#   CI_WORKFLOWS                 -- comma list of .github/workflows/* relative paths
#   GIT_ORIGIN_SLUG              -- OWNER/REPO only for a github.com origin (`git remote get-url
#                                   origin`); any other origin is reported with a non-OWNER/REPO
#                                   shape (the URL, or `./path` for a bare relative path); empty = none
#   GH_AVAILABLE                 -- true|false
#   GH_ISSUES_ENABLED            -- true|false|unknown (unknown = gh call failed/timed out, or not
#                                   probed: no gh, or the origin is not github.com)
#   SIGNING_AVAILABLE            -- true|false (`security` on PATH -- macOS only)
#   SIGNING_TEAM_CANDIDATES      -- comma list of team IDs found in codesigning identities
#   DEPS_GH / DEPS_JQ / DEPS_NODE / DEPS_SWIFTLINT -- true|false (lib/deps.sh probes)
#   EXISTING_CONFIG              -- true iff <repo>/.claude/maxine-agents.json already exists
#   AGENTS_MD                    -- absent|file|symlink: <repo>/AGENTS.md as it is on disk
#                                   `file` is anything that exists and is not a link; a dangling
#                                   link is a symlink -- the path is taken either way). Feeds the
#                                   agents_md question below; init never overwrites one.
#
# Never fails the onboarding: every probe degrades to an empty/false value
# with a stderr NOTE rather than aborting. Always exits 0, except exit 2 on a
# usage error or on an unsupported repository layout (no --repo-root given).
#
# bash-3.2-safe: no associative arrays, no mapfile, no ${var^^}, no process
# substitution.
set -uo pipefail

_id_dir=$(cd "$(dirname "$0")" && pwd)
_id_lib_dir=$(cd "$_id_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_id_lib_dir/config.sh"
# shellcheck source=../lib/deps.sh
. "$_id_lib_dir/deps.sh"
# shellcheck source=/dev/null
. "$_id_lib_dir/bounded.sh"   # devloop_bounded: gh ignores a plain alarm
# shellcheck source=../lib/gh-pr-rest.sh
. "$_id_lib_dir/gh-pr-rest.sh"   # devloop_repo_rest_get: the Issues-enabled probe over REST
# shellcheck source=../lib/origin-slug.sh
. "$_id_lib_dir/origin-slug.sh"  # devloop_origin_slug_parse: the one github.com origin parser

note() { echo "init-detect: NOTE — $1" >&2; }

# Every probe below asks git; say once, plainly, when git cannot answer, then carry on with the degraded report.
# git's own output is never echoed: only whether it names xcode-select and whether an executable git is on PATH.
_git_out=$(git --version 2>&1 </dev/null); _git_rc=$?
if [ "$_git_rc" -ne 0 ]; then
    case "$_git_out" in
        (*xcode-select*) echo "init-detect: git on this Mac is the placeholder for Apple's command line tools: run \`xcode-select --install\`" >&2 ;;
        (*) if (hash -r; command -v git >/dev/null 2>&1); then
                echo "init-detect: git is on PATH but \`git --version\` fails: run it to see why" >&2
            else
                echo "init-detect: git is not on PATH: install git (the README lists it as required)" >&2
            fi ;;
    esac
fi

repo_root=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo-root) repo_root="$2"; shift 2 ;;
        *) echo "init-detect: unknown argument: $1" >&2; exit 2 ;;
    esac
done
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
[ -d "$repo_root" ] || { echo "init-detect: repo root does not exist: $repo_root" >&2; exit 2; }
repo_root=$(cd "$repo_root" && pwd)

echo "REPO_ROOT=$repo_root"

# --- SPM packages ------------------------------------------------------------
spm_dirs=$(find "$repo_root" -maxdepth 5 -name 'Package.swift' \
    -not -path '*/.build/*' -not -path '*/DerivedData/*' -not -path '*/.git/*' 2>/dev/null \
    | while IFS= read -r f; do dirname "$f"; done \
    | sed "s|^${repo_root}/||; s|^${repo_root}\$|.|" \
    | LC_ALL=C sort)
spm_csv=$(printf '%s\n' "$spm_dirs" | grep -v '^$' | paste -sd, - 2>/dev/null || true)
echo "SPM_PACKAGES=$spm_csv"

# --- Xcode projects + schemes ------------------------------------------------
xcode_projects=$(find "$repo_root" -maxdepth 4 -iname '*.xcodeproj' \
    -not -path '*/.build/*' -not -path '*/DerivedData/*' -not -path '*/.git/*' 2>/dev/null \
    | sed "s|^${repo_root}/||" \
    | LC_ALL=C sort)
xcode_projects_csv=$(printf '%s\n' "$xcode_projects" | grep -v '^$' | paste -sd, - 2>/dev/null || true)
echo "XCODE_PROJECTS=$xcode_projects_csv"

xcodebuild_available=false
devloop_probe xcodebuild && xcodebuild_available=true
echo "XCODEBUILD_AVAILABLE=$xcodebuild_available"

# devloop-jq-fastpath: BEGIN -- `xcodebuild -list -json`'s own JSON output has
# nothing to do with this plugin's config resolution (devloop_config) or
# Issues-plane data (gh --jq) -- it's a third, declared accelerator use, per
# docs/config-spec.md's heads-up ("get its own accelerator-tier
# skip-with-notice design"). Gated by `command -v jq` below; falls back to
# the awk extractor (a targeted read of the known `.project.schemes[]`
# shape xcodebuild's pretty-printed JSON always produces -- same trade-off
# as lib/coverage-percent.awk / check-plugin-infra.sh's _plugin_record, not
# a general parser) when jq is absent.
_detect_schemes_jq() {
    jq -r '.project.schemes[]? // empty' "$1" 2>/dev/null
}
# devloop-jq-fastpath: END

_detect_schemes_awk() {
    awk '
        /"schemes"[[:space:]]*:/ { insch = 1; next }
        insch && /\]/ { insch = 0; next }
        insch {
            line = $0
            gsub(/^[[:space:]]*"/, "", line)
            gsub(/",?[[:space:]]*$/, "", line)
            if (line != "") print line
        }
    ' "$1" 2>/dev/null
}

_detect_schemes() {
    if command -v jq >/dev/null 2>&1; then
        _detect_schemes_jq "$1"
    else
        _detect_schemes_awk "$1"
    fi
}

xcode_schemes_csv=""
if [ "$xcodebuild_available" = "true" ] && [ -n "$xcode_projects" ]; then
    first_project=$(printf '%s\n' "$xcode_projects" | head -1)
    list_json=$(mktemp "${TMPDIR:-/tmp}/init-detect-xcodelist.XXXXXX" 2>/dev/null) || list_json=""
    if [ -z "$list_json" ]; then
        note "cannot create a private temp file (mktemp) for xcodebuild -list; leaving XCODE_SCHEMES empty"
    elif perl -e 'alarm 20; exec @ARGV' xcodebuild -list -json -project "$repo_root/$first_project" \
            > "$list_json" 2>/dev/null; then
        schemes=$(_detect_schemes "$list_json")
        xcode_schemes_csv=$(printf '%s\n' "$schemes" | grep -v '^$' | paste -sd, - 2>/dev/null || true)
    else
        note "xcodebuild -list -json failed or timed out for $first_project; leaving XCODE_SCHEMES empty"
    fi
    [ -z "$list_json" ] || rm -f "$list_json"
elif [ -n "$xcode_projects" ]; then
    note "xcodebuild not on PATH; XCODE_PROJECTS detected by filesystem presence only, XCODE_SCHEMES skipped"
fi
echo "XCODE_SCHEMES=$xcode_schemes_csv"

swift_detected=false
[ -n "$spm_csv" ] || [ -n "$xcode_projects_csv" ] && swift_detected=true
echo "SWIFT_DETECTED=$swift_detected"

# --- Lint config --------------------------------------------------------------
lint_config=""
[ -f "$repo_root/.swiftlint.yml" ] && lint_config=".swiftlint.yml"
echo "LINT_CONFIG=$lint_config"

# --- Existing test entry points (detect, don't assume) -----------------------
entry_points=""
for cand in scripts/test.sh scripts/test-unit.sh scripts/test-ui.sh tests/run-all.sh Makefile; do
    if [ -f "$repo_root/$cand" ]; then
        case "$cand" in
            Makefile)
                grep -qE '^test:' "$repo_root/Makefile" 2>/dev/null && entry_points="${entry_points}Makefile:test,"
                ;;
            *)
                entry_points="${entry_points}${cand},"
                ;;
        esac
    fi
done
if [ -f "$repo_root/package.json" ] && grep -q '"test"[[:space:]]*:' "$repo_root/package.json" 2>/dev/null; then
    entry_points="${entry_points}package.json:test,"
fi
entry_points="${entry_points%,}"
echo "TEST_ENTRY_POINTS=$entry_points"

# --- CI presence ---------------------------------------------------------------
ci_workflows=$(find "$repo_root/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null \
    | sed "s|^${repo_root}/||" | LC_ALL=C sort)
ci_workflows_csv=$(printf '%s\n' "$ci_workflows" | grep -v '^$' | paste -sd, - 2>/dev/null || true)
ci_present=false
[ -n "$ci_workflows_csv" ] && ci_present=true
echo "CI_PRESENT=$ci_present"
echo "CI_WORKFLOWS=$ci_workflows_csv"

# --- git origin slug -------------------------------------------------------
# The shared origin parser (lib/origin-slug.sh) is the one answer to "is this origin on github.com":
# it prints OWNER/REPO for every github.com URL form (trailing `/`, userinfo, a port, `www.`, an ssh
# Host alias) and HOST/OWNER/REPO or nothing for any other host or a local path, so exactly one `/`
# in its answer means github.com. Its `gh auth status` check is switched off for this call (its gh
# seam names a command that does not exist): classifying the origin starts no gh process, and with
# no gh the parser still prints HOST/OWNER/REPO for another host. `ssh -G`, a local lookup, may run
# for an ssh origin. Only an OWNER/REPO answer is the slug and runs the Issues probe; any other origin
# keeps the URL with its github.com prefix stripped (so an origin that exists is still told apart from
# no origin), and a bare relative path gets a `./` prefix so the value never has the OWNER/REPO shape.
origin_slug=""
origin_is_github=false
origin_url=$(perl -e 'alarm 5; exec @ARGV' git -C "$repo_root" remote get-url origin 2>/dev/null || true)
if [ -n "$origin_url" ]; then
    origin_parsed=$(MAXINE_AGENTS_ORIGIN_GH_CMD=devloop-no-gh-for-origin-classify \
        devloop_origin_slug_parse "$origin_url" 2>/dev/null </dev/null || true)
    case "$origin_parsed" in
        */*/*|/*|*/|'') ;;
        */*) origin_slug="$origin_parsed"; origin_is_github=true ;;
    esac
    if [ "$origin_is_github" = false ]; then
        origin_slug=$(printf '%s' "$origin_url" | sed -E \
            -e 's#^git@github\.com:##' \
            -e 's#^https://github\.com/##' \
            -e 's#^ssh://git@github\.com/##' \
            -e 's#\.git$##')
        case "$origin_url" in
            *:*|/*|./*|../*) ;;
            *) origin_slug="./$origin_slug" ;;
        esac
    fi
fi
echo "GIT_ORIGIN_SLUG=$origin_slug"

# --- gh availability + Issues enabled ---------------------------------------
gh_available=false
devloop_probe gh && gh_available=true
echo "GH_AVAILABLE=$gh_available"

gh_issues_enabled=unknown
if [ "$gh_available" = "true" ] && [ "$origin_is_github" = "true" ]; then
    # The repository's REST has_issues (`gh repo view --json` is GraphQL, refused in cloud sessions)
    out=$(MAXINE_AGENTS_PR_TIMEOUT=8 devloop_repo_rest_get "$origin_slug" '.has_issues' 2>/dev/null </dev/null || true)
    case "$out" in
        true) gh_issues_enabled=true ;;
        false) gh_issues_enabled=false ;;
        *) gh_issues_enabled=unknown; note "gh api repos/$origin_slug could not resolve has_issues for $origin_slug (offline, no auth, or timed out)" ;;
    esac
elif [ "$gh_available" = "true" ]; then
    note "gh is available but no 'origin' remote resolved to a GitHub slug; skipping Issues-enabled probe"
fi
echo "GH_ISSUES_ENABLED=$gh_issues_enabled"

# --- Signing identities (macOS only; the two-certs gotcha) -------------------
# NOTE: when MULTIPLE candidates are found, this report
# lists all of them -- the interview asks which one, and init-generate.sh
# PROBES the chosen team with a real codesign smoke before ever writing
# swift.developmentTeam. Never auto-pick among ambiguous candidates here.
signing_available=false
devloop_probe security && signing_available=true
echo "SIGNING_AVAILABLE=$signing_available"

signing_candidates=""
if [ "$signing_available" = "true" ]; then
    ids_out=$(perl -e 'alarm 10; exec @ARGV' security find-identity -v -p codesigning 2>/dev/null || true)
    teams=$(printf '%s\n' "$ids_out" | grep -oE '\([A-Z0-9]{6,12}\)"?$' | tr -d '()"' | LC_ALL=C sort -u)
    signing_candidates=$(printf '%s\n' "$teams" | grep -v '^$' | paste -sd, - 2>/dev/null || true)
fi
echo "SIGNING_TEAM_CANDIDATES=$signing_candidates"

# --- Dependency accelerators (lib/deps.sh) ----------------------------------
dep_gh=false; devloop_probe gh && dep_gh=true
dep_jq=false; devloop_probe jq && dep_jq=true
dep_node=false; devloop_probe node && dep_node=true
dep_swiftlint=false; devloop_probe swiftlint && dep_swiftlint=true
echo "DEPS_GH=$dep_gh"
echo "DEPS_JQ=$dep_jq"
echo "DEPS_NODE=$dep_node"
echo "DEPS_SWIFTLINT=$dep_swiftlint"

# --- Existing config ---------------------------------------------------------
existing_config=false
cfg_file="$repo_root/.claude/maxine-agents.json"
[ -f "$cfg_file" ] || cfg_file="$repo_root/.claude/dev-loop.json"
[ -f "$cfg_file" ] && existing_config=true
echo "EXISTING_CONFIG=$existing_config"

# --- AGENTS.md -----------------------------------------------------------------
agents_md=absent
if [ -L "$repo_root/AGENTS.md" ]; then agents_md=symlink
elif [ -e "$repo_root/AGENTS.md" ]; then agents_md="file"
fi
echo "AGENTS_MD=$agents_md"

# --- Coverage toolchains -----------------------------------------------------
# COVERAGE_TOOLS -- comma list of the coverage KINDS templates/coverage.sh.tmpl
# can render scripts/coverage.sh for, each listed only when its toolchain is
# ALREADY on this machine (detect never installs anything; a kind whose tool
# is absent is simply not offered):
#   c-make          a Makefile plus C/C++/ObjC sources, a C compiler (cc/clang/
#                   gcc) and llvm-cov (xcrun on Darwin) or gcov
#   swift-spm       SPM_PACKAGES non-empty and `swift` on PATH
#   go              go.mod and `go` (coverage is built into the toolchain)
#   cargo-llvm-cov  Cargo.toml and the `cargo llvm-cov` subcommand installed
#   pytest-cov      a Python project file and pytest_cov importable by python3
#   kcov / bashcov  shell sources and the tool on PATH
# COVERAGE_DEFAULT_KIND -- the first of them (the question's default option).
_cov_has_src() { # <find -name globs...> -- rc 0 iff a matching source file exists (bounded depth, skips .git/.build)
    [ -n "$(find "$repo_root" -maxdepth 4 -type f \( "$@" \) -not -path '*/.git/*' -not -path '*/.build/*' -not -path '*/node_modules/*' 2>/dev/null | head -1)" ]
}
coverage_tools=""
if [ -f "$repo_root/Makefile" ] || [ -f "$repo_root/makefile" ] || [ -f "$repo_root/GNUmakefile" ]; then
    _cov_cc=""
    for _cov_c in cc clang gcc; do devloop_probe "$_cov_c" && { _cov_cc="$_cov_c"; break; }; done
    if _cov_has_src -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.m' -o -name '*.mm' \
        && [ -n "$_cov_cc" ]; then
        # the same compiler choice templates/coverage.sh.tmpl makes: a clang `cc` takes the
        # llvm path, which needs llvm-cov AND llvm-profdata (PATH, or xcrun -f on Darwin); any
        # other compiler takes the gcov path (review correctness N4)
        if perl -e 'alarm 10; exec @ARGV' "$_cov_cc" --version 2>/dev/null | grep -qi clang; then
            if { devloop_probe llvm-cov && devloop_probe llvm-profdata; } \
                || { devloop_probe xcrun && perl -e 'alarm 10; exec @ARGV' xcrun -f llvm-cov >/dev/null 2>&1 \
                     && perl -e 'alarm 10; exec @ARGV' xcrun -f llvm-profdata >/dev/null 2>&1; }; then
                coverage_tools="${coverage_tools}c-make,"
            else
                note "C sources and a Makefile found with a clang compiler, but llvm-cov and llvm-profdata are not both available -- the c-make coverage kind is not offered (install nothing; add the tools and re-run detect)"
            fi
        elif devloop_probe gcov; then
            coverage_tools="${coverage_tools}c-make,"
        else
            note "C sources and a Makefile found, but gcov is not on PATH -- the c-make coverage kind is not offered (install nothing; add the tool and re-run detect)"
        fi
    fi
fi
if [ -n "$spm_csv" ] && devloop_probe swift; then coverage_tools="${coverage_tools}swift-spm,"; fi
if [ -f "$repo_root/go.mod" ] && devloop_probe go; then coverage_tools="${coverage_tools}go,"; fi
if [ -f "$repo_root/Cargo.toml" ] && devloop_probe cargo \
    && perl -e 'alarm 10; exec @ARGV' cargo llvm-cov --version >/dev/null 2>&1; then
    coverage_tools="${coverage_tools}cargo-llvm-cov,"
fi
if { [ -f "$repo_root/pyproject.toml" ] || [ -f "$repo_root/setup.py" ] || [ -f "$repo_root/setup.cfg" ] || [ -f "$repo_root/pytest.ini" ]; } \
    && devloop_probe python3 && (cd / && perl -e 'alarm 10; exec @ARGV' python3 -I -c 'import pytest_cov' >/dev/null 2>&1); then
    coverage_tools="${coverage_tools}pytest-cov,"
fi
if _cov_has_src -name '*.sh'; then
    devloop_probe kcov && coverage_tools="${coverage_tools}kcov,"
    devloop_probe bashcov && coverage_tools="${coverage_tools}bashcov,"
fi
coverage_tools="${coverage_tools%,}"
echo "COVERAGE_TOOLS=$coverage_tools"
echo "COVERAGE_DEFAULT_KIND=${coverage_tools%%,*}"

# =============================================================================
# QUESTION lines -- genuinely ambiguous knobs only: every other knob is detected
# or defaulted, so the interview stays short.
# =============================================================================

printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
    "card_prefix" \
    "Card prefix" \
    "What prefix should backlog cards use in this repo (e.g. FIX42, LOOP7)?" \
    "FIX:the maxine-agents default" \
    "TASK:a generic alternative"

# No test entry point and no gate the generator can wire: ask for the command. A Swift
# repo is exempt only when swift-gates is installed or a root Package.swift lets the
# generated wrapper fall back to `swift test`; an Xcode-only repo has no command to guess. A recognized manifest leads with its usual test command; `none` (or
# `later` when there is no suggestion) means no test gate, never a failing stub.
gt_configured=""
if [ "$existing_config" = "true" ]; then
    gt_configured=$(_devloop_getpath "$(cat "${cfg_file:-$repo_root/.claude/maxine-agents.json}" 2>/dev/null)" gate.test 2>/dev/null)
fi
swift_gate_wired=false
if [ "$swift_detected" = "true" ]; then
    case ",$spm_csv," in (*,.,*) swift_gate_wired=true ;; esac
    devloop_plugin_root swift-gates >/dev/null 2>&1 && swift_gate_wired=true
fi
if [ -z "$entry_points" ] && [ "$swift_gate_wired" != "true" ] && [ -z "$gt_configured" ]; then
    gt_suggest=""
    if [ -f "$repo_root/Cargo.toml" ]; then gt_suggest="cargo test"
    elif [ -f "$repo_root/go.mod" ]; then gt_suggest="go test ./..."
    elif [ -f "$repo_root/pyproject.toml" ] || [ -f "$repo_root/pytest.ini" ]; then gt_suggest="pytest"
    elif [ -f "$repo_root/pom.xml" ]; then gt_suggest="mvn test"
    elif [ -f "$repo_root/build.gradle" ] || [ -f "$repo_root/build.gradle.kts" ]; then gt_suggest="./gradlew test"
    fi
    if [ -n "$gt_suggest" ]; then
        gt_opt1="$gt_suggest:Run this repo's tests with $gt_suggest"
        gt_opt2="none:No tests yet, do not gate PRs on tests"
    else
        gt_opt1="none:No tests yet, do not gate PRs on tests"
        gt_opt2="later:I will set gate.test myself"
    fi
    printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
        "gate_test" \
        "Test command" \
        "No test command was found. What runs this repo's tests? Choose Other to type it." \
        "$gt_opt1" \
        "$gt_opt2"
fi

# The coverage decision is asked of EVERY repo, not only an SPM one (owner ask: "all
# changes and code bases have a coverage target"). Two questions. coverage_tool: a detected,
# already-installed toolchain (COVERAGE_TOOLS above; init-generate.sh renders scripts/coverage.sh
# for it from templates/coverage.sh.tmpl and wires gate.coverage.command), `custom` (a
# repo-supplied command that prints the total percentage on its last stdout line, set by hand),
# or `none` -- which writes gate.coverage.floor null plus a reason, so the absence is a recorded
# decision, not a gap. coverage_floor: the percent the gate holds every change to.
cov_opts=""
for kind in $(printf '%s' "$coverage_tools" | tr ',' ' '); do
    case "$kind" in
        c-make) cov_desc="C/C++/ObjC via the Makefile: an instrumented build and the test target, llvm-cov (xcrun -f on Darwin) or gcov" ;;
        swift-spm) cov_desc="swift test --enable-code-coverage over $spm_csv, llvm-cov export (the swift-gates leg (a) floor is this knob's SPM instance)" ;;
        go) cov_desc="go test -coverprofile + go tool cover -func (built into the Go toolchain)" ;;
        cargo-llvm-cov) cov_desc="cargo llvm-cov --json --summary-only, the lines total (already installed)" ;;
        pytest-cov) cov_desc="python3 -m pytest --cov (pytest-cov already installed)" ;;
        kcov) cov_desc="kcov over the test entry point (already installed)" ;;
        bashcov) cov_desc="bashcov over the test entry point (already installed)" ;;
        *) cov_desc="detected toolchain" ;;
    esac
    cov_opts="${cov_opts}${kind}:${cov_desc}"$'\t'
done
if [ -n "$coverage_tools" ]; then
    cov_q="Detected coverage toolchain(s): $coverage_tools. Which one should scripts/coverage.sh use (gate.coverage.command), or does this repo supply its own command, or record a reason for no coverage?"
else
    cov_q="No installed coverage toolchain was detected (nothing is ever installed by init). Does this repo supply its own coverage command (its last stdout line a total percentage), or record a reason for no coverage?"
fi
printf 'QUESTION=%s\t%s\t%s\t%s%s\t%s\n' \
    "coverage_tool" \
    "Coverage tool" \
    "$cov_q" \
    "$cov_opts" \
    "custom:a repo-supplied command -- set gate.coverage.command by hand after init (contract: the last stdout line is one total percentage)" \
    "none:no coverage -- record WHY (gate.coverage.floor null + gate.coverage.reason), so doctor treats it as a decision"
printf 'QUESTION=%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "coverage_floor" \
    "Coverage floor" \
    "What coverage floor (gate.coverage.floor, a percent) should every change be held to? doctor nags to raise it as the measured total climbs (the ratchet). Ignored when the coverage tool is none." \
    "95:strict (the floor a mature, production package holds)" \
    "80:moderate" \
    "60:a starting floor to ratchet up from" \
    "0:report-only (the total is stamped and reported, never blocks)"

printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
    "worktree_enforcement" \
    "Worktree enforcement" \
    "Should the worktree guard block file edits on main, and commits on a feature branch in the main checkout, starting now, or stay off until you adopt the worktree workflow later?" \
    "now:enforce immediately (worktree.required: true; edits on main and feature-branch commits in the main checkout are blocked)" \
    "later:leave off for now (worktree.required: false, the default; neither is blocked)"

swarm_configured=""
if [ "$existing_config" = "true" ]; then
    swarm_configured=$(_devloop_getpath "$(cat "${cfg_file:-$repo_root/.claude/maxine-agents.json}" 2>/dev/null)" swarm.maxAgents 2>/dev/null)
fi
if [ -z "$swarm_configured" ]; then
    printf 'QUESTION=%s\t%s\t%s\t%s\t%s\t%s\n' \
        "swarm_max_agents" \
        "Swarm lanes" \
        "How many subagents may run at the same time? The number covers every kind: implementers, each review panel pass, fix and plumbing agents; a hook refuses a spawn past it. It drives token spend. Choose Other to type another number from 1 to 20." \
        "3:three agents at once (swarm.maxAgents: 3, the default)" \
        "1:one agent at a time (no parallel lanes, panel passes run one by one)" \
        "5:five agents at once (highest token spend)"
fi

review_rounds_configured=""; review_oncap_configured=""
if [ "$existing_config" = "true" ]; then
    review_rounds_configured=$(_devloop_getpath "$(cat "${cfg_file:-$repo_root/.claude/maxine-agents.json}" 2>/dev/null)" review.maxRounds 2>/dev/null)
    review_oncap_configured=$(_devloop_getpath "$(cat "${cfg_file:-$repo_root/.claude/maxine-agents.json}" 2>/dev/null)" review.onCap 2>/dev/null)
fi
if [ -z "$review_rounds_configured" ]; then
    printf 'QUESTION=%s\t%s\t%s\t%s\t%s\t%s\n' \
        "review_max_rounds" \
        "Review rounds" \
        "How many review rounds may one card take? Each round is a review panel on the card's change that finds a Blocker or an Important (three agents at the M and H tiers); a clean panel, and a fix that only settles Importants and carries the stamp, are not rounds. Choose Other to type another number." \
        "3:three rounds (review.maxRounds: 3, the default)" \
        "2:two rounds" \
        "5:five rounds (highest token spend)"
fi
if [ -z "$review_oncap_configured" ]; then
    printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
        "review_on_cap" \
        "When the last review round still finds a Blocker" \
        "What should the loop do when the last allowed review round still finds a Blocker? A card with an open Blocker is never merged either way, and a held card waits while the loop pulls the next one; nobody is asked." \
        "escalate:escalate to the top model once, then hold the card and go on (review.onCap: escalate, the default)" \
        "hold:hold the card right away and go on (review.onCap: hold)"
fi

cadence_configured=""
if [ "$existing_config" = "true" ]; then
    _cd_json=$(cat "${cfg_file:-$repo_root/.claude/maxine-agents.json}" 2>/dev/null)
    for _cd_skill in reflect groom archReview harvest; do
        for _cd_key in mode merges; do
            cadence_configured="$cadence_configured$(_devloop_getpath "$_cd_json" "cadence.$_cd_skill.$_cd_key" 2>/dev/null)"
        done
    done
fi
if [ -z "$cadence_configured" ]; then
    printf 'QUESTION=%s\t%s\t%s\t%s\t%s\t%s\n' \
        "cadence_preset" \
        "Scheduled skills" \
        "How should the scheduled skills (reflect, arch-review, groom, harvest-feedback) run? Each has a mode (auto: runs when due; nudge: only reminds; off) and a frequency in merges. Choose per skill to set each one." \
        "default:run each when due (cadence mode auto, today's frequencies; the default)" \
        "custom:choose per skill (a mode and a merge count for each)" \
        "off:off (every scheduled skill's mode is off)"
fi

# The dialog highlights the first option, so the answer the text recommends for this repo goes first.
md_yes="yes:Durable, cross-machine (memory.shared: true)"
md_no="no:Machine-local only (doctor will show a WARNING)"
md_first="$md_yes"; md_second="$md_no"
if [ "$gh_issues_enabled" = "true" ] || { [ "$gh_issues_enabled" = "unknown" ] && [ "$origin_is_github" = "true" ]; }; then md_first="$md_no"; md_second="$md_yes"; fi
printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
    "memory_durability" \
    "Memory durability" \
    "Should this repo's memories follow you across machines? If yes, the Stop hook commits .claude/memory/ and pushes it straight to your protected branch (for example main), unreviewed. Recommended: no if GitHub Issues is your kanban (issue text can reach memory)." \
    "$md_first" \
    "$md_second"

if [ "$swift_detected" = "true" ]; then
    printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
        "swift_lsp_companion" \
        "swift-lsp companion plugin" \
        "This looks like a Swift repo. Install the official swift-lsp@claude-plugins-official companion plugin for cross-file Swift code intelligence? (Note: it needs its workspace root set correctly and can't be restarted mid-session -- see the swift-lsp doctor notice this init run will leave behind.)" \
        "yes:Recommended for Swift repos" \
        "no:Skip for now"
fi

# The AGENTS.md stance is always asked (like card_prefix): Claude Code reads
# CLAUDE.md and never AGENTS.md, every other agent reads AGENTS.md, so a repo needs a
# recorded decision. The wording cites what detect found; claude-only is listed first
# because it is the defaults.json default (instructions.agentsMd).
if [ "$agents_md" = "absent" ]; then
    agents_q="Other coding agents (Codex, Cursor, Copilot, Gemini CLI) read AGENTS.md, not CLAUDE.md. Should init add an AGENTS.md that is a symlink to CLAUDE.md (one source of truth, nothing duplicated), or keep this repo Claude-only?"
else
    # claim only what was checked: it exists (and, for a link, that it is one)
    agents_kind=""
    [ "$agents_md" = "symlink" ] && agents_kind=" (a symlink)"
    agents_q="An AGENTS.md already exists in this repo$agents_kind; init never overwrites or edits it. Record the stance: bridge (CLAUDE.md and AGENTS.md share one source -- readiness expects a bare @AGENTS.md line in CLAUDE.md, or a symlink one way) or claude-only?"
fi
printf 'QUESTION=%s\t%s\t%s\t%s\t%s\n' \
    "agents_md" \
    "AGENTS.md stance" \
    "$agents_q" \
    "claude-only:Default -- CLAUDE.md is the only instruction file (instructions.agentsMd: claude-only)" \
    "bridge:AGENTS.md for other agents, bridged to CLAUDE.md (instructions.agentsMd: bridge)"

signing_count=$(printf '%s' "$signing_candidates" | tr ',' '\n' | grep -c . 2>/dev/null || echo 0)
if [ -n "$signing_candidates" ] && [ "$signing_count" -ge 2 ]; then
    printf 'QUESTION=%s\t%s\t%s\t%s\n' \
        "signing_team" \
        "Signing team (multiple candidates found)" \
        "Multiple codesigning identities were found ($signing_candidates). Which team should swift.developmentTeam use for gate.sh's xcodebuild legs? (init will PROBE the chosen one with a 1-file codesign smoke test before writing it.)" \
        "$(printf '%s' "$signing_candidates" | tr ',' '\n' | sed 's/$/:candidate team ID/' | paste -sd$'\t' -)"
fi

exit 0
