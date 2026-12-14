# shellcheck shell=bash
# tests/lib/hermetic-git.sh — hermetic git environment for every
# tests/check-*.sh, standalone or under the runner (LOOP64/AR-19).
#
# Before this lib existed, tests/run-all.sh set up a throwaway git identity
# for the whole run, but individual checks depended on that setup without
# establishing it themselves -- so `/bin/bash tests/check-foo.sh` behaved
# differently from the same check run via run-all.sh, on any box whose
# ambient ~/.gitconfig didn't happen to match (e.g. `init.defaultBranch`
# still `master`, git's own default, or missing a user.name/user.email).
# This lib extracts that setup so every check can pull in exactly the same
# behavior, verbatim, in one place.
#
# SOURCED, not executed: do not add `set -e`/`set -u` here -- it would leak
# into the caller's shell (same convention as tests/lib/fixture-repo.sh and
# plugins/*/lib/config.sh).
#
# bash-3.2-safe: no `declare -A`, no `mapfile`, no `${var^^}`, no process
# substitution.
#
# What it does (identical to tests/run-all.sh's former inline setup):
#   - Points git at a throwaway global config (init.defaultBranch=main +
#     a test identity) and turns the system config off, so fixture repos
#     never inherit the operator/CI box's real gitconfig -- e.g. an
#     `init.defaultBranch` that isn't `main`, or a
#     `url.<mirror>.insteadOf https://github.com/` rewrite (common in
#     corporate/proxied setups) that would silently change fixture branch
#     names or the URL `git remote get-url` returns. That mismatch is
#     exactly how a green-on-one-machine check goes red on another.
#   - Scrubs any MAXINE_AGENTS_* the operator exported -- env is precedence
#     source 1 in the config resolver, so a stray one could flip a
#     fixture's config out from under a check. This scrub runs once, at
#     source time, and only unsets what's ALREADY in the environment when
#     this file is sourced; a check remains free to set its own MAXINE_AGENTS_*
#     vars afterward in its own body (several do) -- those are untouched.
#
#   - Drops EVERY inherited `_MAXINE_AGENTS_*` variable (the dev-loop libs' exported caches: the repo root,
#     the config text and its flags, the jq flag, the awk path, the session nonce, the claims flag, the
#     tool-probe flags of lib/deps.sh, and any cache added later) on every source, so a parent's resolved
#     repository never leaks in.
#
#   - Exports MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=0 (branch-push timer off, so a
#     check that runs a hook or script never starts a detached loop).
#
#   - Exports MODEL_SPEND_LOG, ESCALATIONS_LOG and INTERVENTIONS_LOG (LOOP181) as scratch
#     files in a fresh `mktemp -d ${TMPDIR:-/tmp}/devloop-hermetic-logs.XXXXXX`. model-telemetry.sh falls back to
#     <repo root>/.claude/.{model-spend,escalations,interventions}.jsonl when they are unset, and from
#     a worktree that root is the operator's REAL checkout -- one un-overridden `spend` call in a
#     check appended fake rows to the real spend telemetry on every suite run. An operator-exported
#     value is replaced, not honoured. A check that wants its own path sets it after sourcing
#     (several do); one that reads a fixture repo's default path (tests/check-vsm-sync.sh) unsets
#     the variable after sourcing.
#
# Idempotence: guarded on MAXINE_AGENTS_HERMETIC_GIT=1, set and exported only
# after a real setup runs. Sourcing this file again in the same process --
# or in a child process that inherited the exported guard, e.g. a check
# launched by tests/run-all.sh, which now sources this same lib itself --
# is a no-op: the existing GIT_CONFIG_GLOBAL/GIT_CONFIG_SYSTEM are left
# exactly as they are. Safe to source twice (or from two different libs
# that each defensively source this one).
#
# Cleanup / temp-file strategy: deliberately NOT an EXIT trap. Most checks
# install their own `trap ... EXIT` for their own scratch dir, and bash
# keeps only the single most-recently-installed EXIT handler per process
# (no chaining) -- a trap set here would silently replace a check's trap
# and leak its scratch dir the moment it sourced this lib. So the scratch is
# deliberately left behind uncleaned, to guarantee every check's own EXIT
# trap still fires untouched. Each process that sources this file leaves ONE
# directory behind, ${TMPDIR:-/tmp}/devloop-hermetic-logs.XXXXXX (a mktemp -d
# name: fresh, 0700, unguessable -- the no-trap policy is about cleanup, not
# naming). It holds the throwaway gitconfig and the (usually empty) telemetry
# sinks (LOOP181). Nothing is written at a pid-named path any more (LOOP185):
# a predictable name can be a planted symlink or a pre-created attacker file.
#
# Public API: none -- sourcing the file IS the effect. No functions here.

# The discard sink must be a character device (LOOP220). A revert proof once deleted /dev/null as
# root and the next redirect recreated it as a regular file; the system-config pin below
# (/dev/null) then failed every git call with "bad config line 1" -- a failure that looked
# unrelated to its cause. Fail loudly, naming the cause. This runs on EVERY source (above the
# MAXINE_AGENTS_HERMETIC_GIT short-circuit; it only reads), so a run that breaks /dev/null mid-way names
# the cause in every later check, not just the first. MAXINE_AGENTS_HERMETIC_NULL_PATH exists ONLY for
# tests/check-hermetic-git.sh; the first-time MAXINE_AGENTS_* scrub below unsets it, so children check
# the real path. It is only tested with `-c`, never written.
_devloop_null="${MAXINE_AGENTS_HERMETIC_NULL_PATH:-/dev/null}"
if [ ! -c "$_devloop_null" ]; then
    echo "hermetic-git.sh: $_devloop_null is not a character device -- the environment is broken; refusing to run" >&2
    exit 1
fi
unset _devloop_null

# Drop every `_MAXINE_AGENTS_*` variable. The dev-loop libs cache what they resolved in exported variables of
# that prefix (the repo root, the config text and its flags, the jq flag, the awk path, the session
# nonce, the claims flag, the tool-probe flags of lib/deps.sh). They are not MAXINE_AGENTS_-prefixed, so the
# scrub below misses them, and a parent that already resolved its own repository (a merge gate, a merge
# queue) hands them to every check: a fixture's `devloop_config` then answers from the parent's
# repository instead of the fixture, a scheduler run in a files-backend fixture reads the parent's
# Issues backlog, a no-jq check parses with the parent's jq flag, and a minted session id repeats the
# parent's nonce. The names come from a shell builtin, by prefix, so a cache added later is covered and
# no variable's value (a stray byte, a newline) can hide a name. This runs on every source, above the
# MAXINE_AGENTS_HERMETIC_GIT short-circuit, so a child that inherited the guard is shielded too; each cache
# is rebuilt from the cwd on first use.
for _hg_cache in ${!_MAXINE_AGENTS_@}; do unset "$_hg_cache"; done; unset _hg_cache

if [ "${MAXINE_AGENTS_HERMETIC_GIT:-}" != "1" ]; then
    # One mktemp -d per process (LOOP181, LOOP185) holds the gitconfig AND the telemetry sinks. It is
    # created atomically (0700, unguessable), so nothing is written at a predictable pid-named path: a
    # planted symlink or a pre-existing attacker file there is never written through or adopted.
    # Failing to get one is fatal: carrying on would leave git and the sinks unpinned.
    _devloop_hermetic_logs=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hermetic-logs.XXXXXX") || {
        echo "hermetic-git.sh: cannot create the scratch dir under ${TMPDIR:-/tmp} -- refusing to run un-hermetic" >&2
        exit 1
    }
    _devloop_hermetic_gitconfig="$_devloop_hermetic_logs/gitconfig"
    cat > "$_devloop_hermetic_gitconfig" <<'GITCFG' || {
[init]
	defaultBranch = main
[user]
	name = Devloop Test
	email = test@example.com
GITCFG
        echo "hermetic-git.sh: cannot write the gitconfig -- refusing to run un-hermetic" >&2
        exit 1
    }
    GIT_CONFIG_GLOBAL="$_devloop_hermetic_gitconfig"
    GIT_CONFIG_SYSTEM=/dev/null
    export GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM

    for _dv in $(env | sed -n 's/^\(MAXINE_AGENTS_[A-Za-z0-9_]*\)=.*/\1/p'); do
        unset "$_dv" 2>/dev/null || true
    done
    # The harness's session ids (LOOP162: lib/session-id.sh reads CLAUDE_CODE_SESSION_ID) would
    # make a selftest run inside Claude Code resolve a different identity than one run by hand.
    unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID

    # The branch-push timer (LOOP116) is on by default; no selftest may start a
    # detached loop as a side effect of an unrelated check. tests/check-branch-
    # push.sh sets its own interval where it needs the loop.
    MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS=0
    export MAXINE_AGENTS_BRANCHPUSH_INTERVALSECONDS

    # The gh REST transport (LOOP170) is switched on by a FILE in the clone's git dir
    # (<git-common-dir>/maxine-agents/gh-transport-rest, written by scripts/gh-transport.sh probe), which the
    # env scrub above cannot see; with it present lib/config.sh would put bin/gh in front of the fake
    # `gh` a check stands up on PATH. Pin native for every check; tests/check-gh-rest.sh unsets it and
    # sets its own per case.
    MAXINE_AGENTS_GH_TRANSPORT=native
    export MAXINE_AGENTS_GH_TRANSPORT

    # Telemetry sinks (LOOP181): pin the three log paths model-telemetry.sh (and receipt.sh, vsm-report.sh,
    # vsm-sync.sh) honour to scratch files, so a check that logs without its own override can never reach
    # the real <repo root>/.claude/ logs. The dir is the one created above
    # for the gitconfig, left behind uncleaned: no EXIT trap.
    MODEL_SPEND_LOG="$_devloop_hermetic_logs/model-spend.jsonl"
    ESCALATIONS_LOG="$_devloop_hermetic_logs/escalations.jsonl"
    INTERVENTIONS_LOG="$_devloop_hermetic_logs/interventions.jsonl"
    export MODEL_SPEND_LOG ESCALATIONS_LOG INTERVENTIONS_LOG

    # Redaction (LOOP148): lib/redact.sh keeps a per-machine deny-list cache under
    # ~/.claude/maxine-agents/ and refreshes it with `gh repo list`. Pin its state dir to the scratch
    # dir above and its gh to a command that does not exist, so no check reads the operator's
    # cache or reaches the real API; tests/check-redact.sh sets its own stub. The release tool's
    # fixtures copy only scripts/release.sh, so point it at this repo's redaction tool.
    MAXINE_AGENTS_REDACT_HOME="$_devloop_hermetic_logs/redact-home"
    MAXINE_AGENTS_REDACT_GH="devloop-no-gh-for-redaction"
    MAXINE_AGENTS_REDACT_TOOL="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)/plugins/maxine-agents/scripts/redact.sh"
    export MAXINE_AGENTS_REDACT_HOME MAXINE_AGENTS_REDACT_GH MAXINE_AGENTS_REDACT_TOOL
    # an (empty) extras file declares the deny-list known, so a check whose target is not private
    # is judged on its text, not failed closed for a list that can never be fetched here
    mkdir -p "$MAXINE_AGENTS_REDACT_HOME" && : > "$MAXINE_AGENTS_REDACT_HOME/redact-extras.txt"

    # The consumer registry: init-generate.sh and repos-register.sh append to it, defaulting to
    # $HOME/.claude/maxine-agents/repos.list. Pin it to scratch so no check that sources this lib can
    # register a fixture path in the operator's real registry; a check wanting its own sets it after.
    MAXINE_AGENTS_REPOS_LIST="$_devloop_hermetic_logs/repos.list"
    export MAXINE_AGENTS_REPOS_LIST

    # The machine-wide home folder (redaction terms, repos.list, machine token): lib/home-dir.sh returns
    # this first, so no check that sources this lib can mint or read a token in the operator's real home.
    MAXINE_AGENTS_HOME_DIR="$_devloop_hermetic_logs/home-dir"
    export MAXINE_AGENTS_HOME_DIR

    MAXINE_AGENTS_HERMETIC_GIT=1
    export MAXINE_AGENTS_HERMETIC_GIT

    unset _devloop_hermetic_gitconfig _devloop_hermetic_logs _dv
fi
