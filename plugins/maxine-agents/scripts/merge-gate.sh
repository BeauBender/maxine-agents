#!/bin/bash
# scripts/merge-gate.sh <head-sha> -- run the full local merge gate on EXACTLY one commit and stamp it. The ONLY writer
# of the merge-<sha>.json stamp that hooks/guard-risk-tier.sh's merge-gate leg requires; no hook parses a shell command
# line to decide what was tested. <head-sha> must be a hex sha that resolves to a commit (else exit 64). The gate
# command is gate.merge, else gate.test, read from the LOCAL default branch's COMMITTED config (lib/committed-config.sh;
# never the working tree, so a PR cannot swap in an easier gate; the newer of the local branch and <remote>/<default>);
# none, or an unreadable committed config/defaults.json -> exit 64. A temporary DETACHED worktree is created at
# <head-sha> (and removed on every exit path) and the command runs there with `sh -c`, stdin </dev/null and the
# _MAXINE_AGENTS_* config cache scrubbed, so the caller's cwd or a dirty main checkout cannot matter. On exit 0 it
# writes <main>/.claude/.pr-checks/merge-<sha>.json {sha,suite,timestamp,via,config} and prunes stamps older than 7
# days; a stamp for exactly <sha> whose `config` fingerprint matches is reused, any other of <sha> is removed before the
# run, and one of a commit with the same files may be taken over (merge.reuseSameTree, below). Exit: the gate's own (a
# 64 of its own is reported as 1); 64 is a usage/config error. Time box: MERGE_GATE_TIMEOUT seconds (default 3600).
set -uo pipefail

_mg_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_mg_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_mg_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_mg_dir/../lib/committed-config.sh"
# shellcheck source=/dev/null
. "$_mg_dir/../lib/worktree-sweep.sh"     # wts_mark

die() { echo "merge-gate: $*" >&2; exit 64; }

# Preflight: the discard sink must be a character device. If /dev/null were replaced by a regular file, every
# gated git call would fail for a reason unrelated to the change. Report the environment, not a check failure; no
# worktree is made and no stamp written. MAXINE_AGENTS_MERGEGATE_NULL_PATH is a test-only override
# (tests/check-merge-gate.sh); the path is only tested with `-c`, never written.
_mg_null="${MAXINE_AGENTS_MERGEGATE_NULL_PATH:-/dev/null}"
[ -c "$_mg_null" ] || die "environment broken: $_mg_null is not a character device"

head="${1:-}"
[[ "$head" =~ ^[0-9a-fA-F]{7,40}$ ]] || die "usage: merge-gate.sh <head-sha> (a hex commit sha)"
full=$(git rev-parse --verify -q "$head^{commit}" 2>/dev/null) || die "'$head' is not a known commit"

# every knob below is read from the committed config, each in its own subshell. Probe both committed layers
# once here, memoized (the memo reset first, so nothing inherited from the environment is served as a hit): a git
# that cannot answer must not fall back to the on-disk defaults.json -- the branch's own copy when the plugin root is
# the checkout -- and swap in an easier gate. The reads below then hit the memo.
! command -v devloop_committed_memo_reset >/dev/null 2>&1 || devloop_committed_memo_reset
_DL_COMMITTED_MEMO=1
_devloop_committed_json
[ $? -ne 2 ] || die "cannot ${DL_COMMITTED_STEP:-read the committed config}: ${DL_COMMITTED_ERR:-git did not answer}"
devloop_committed_defaults_check || die "cannot read the committed defaults.json: ${DL_COMMITTED_ERR:-git did not answer}"

suite=$(devloop_committed_config gate.merge "")
[ -n "$suite" ] || suite=$(devloop_committed_config gate.test "")
[ -n "$suite" ] || die "no gate configured: set gate.merge or gate.test in the committed .claude/maxine-agents.json of the default branch"

# devloop-config-key: gate.fastChecks
fast_raw=$(devloop_committed_config gate.fastChecks "")
fast_list=""
fast_trim=$(printf '%s' "$fast_raw" | tr -d ' \t\r\n')
case "$fast_trim" in
    ""|"[]") ;;
    "["*"]") fast_list=$(printf '%s\n' "$fast_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//') ;;
    *) die "config error: gate.fastChecks must be an array of tests/check-*.sh basenames (got: ${fast_raw:0:80})" ;;
esac
# validate every entry BEFORE anything runs: a plain basename only, never a path
while IFS= read -r _fc; do
    [ -n "$_fc" ] || continue
    [[ "$_fc" =~ ^check-[A-Za-z0-9._-]+\.sh$ ]] && [[ "$_fc" != *..* ]] \
        || die "config error: gate.fastChecks entry '$_fc' is not a plain tests/check-*.sh basename (no path, '..' or spaces); refusing to run it"
done <<< "$fast_list"

gc=$(git rev-parse --git-common-dir 2>/dev/null) || die "not in a git repo"
main_root=$(cd "$gc" 2>/dev/null && cd .. && pwd) || die "cannot resolve the main checkout"

# the fingerprint of the gate this run would be: the resolved suite and fast checks plus the committed
# config and defaults they were read from. A stamp for exactly this head written under exactly this fingerprint
# means this gate already passed on this tree, so it is reused instead of run again (a merge queue re-entering
# after a CI wait). Anything else -- another sha, another config, a legacy stamp without the field -- runs the gate.
cfg_fp=$(devloop_gate_fingerprint "$suite" "$fast_raw") || cfg_fp=""
stamp_file="$main_root/.claude/.pr-checks/merge-$full.json"
if [ -n "$cfg_fp" ] && [ -f "$stamp_file" ] \
    && grep -q "\"sha\":\"$full\"" "$stamp_file" 2>/dev/null \
    && grep -q "\"config\":\"$cfg_fp\"" "$stamp_file" 2>/dev/null; then
    echo "merge-gate: PASSED -- reused the stamp for ${full:0:7} (same head, same committed config); the gate was not run again"
    exit 0
fi
# an older stamp that this run does not reuse must not outlive a red run: the merge guard would accept the head on it
rm -f "$stamp_file" || die "cannot remove the older stamp of ${full:0:7} ($stamp_file)" # GUARD:st-withdraw

# a head with the files of a commit the full gate passed on may take that commit's stamp over (merge.reuseSameTree, off
# by default; the conditions are devloop_same_tree_gap's, lib/doc-only.sh). `sha` in a stamp is always the commit the
# suite ran on, so a stamp taken over is not reused above and is no source here. The default branch is judged as the
# caller last fetched it: this script needs no network, and the merge guard fetches and proves all of it again.
gated=""; gap=""
if [ -n "$cfg_fp" ] && [ "$(devloop_committed_config_strict merge.reuseSameTree false)" = "true" ]; then
    tree=$(_dl_st_git rev-parse --verify -q "$full^{tree}") || tree=none
    while IFS= read -r _st; do
        _p=${_st##*/merge-}; _p=${_p%.json}
        [ "$_p" != "$full" ] && grep -q "\"sha\":\"$_p\"" "$_st" 2>/dev/null || continue
        [ "$(_dl_st_git rev-parse --verify -q "$_p^{tree}")" = "$tree" ] || continue
        if gap=$(devloop_same_tree_gap "$full" "$_p" "${stamp_file%/*}"); then gated="$_p"; break; fi
        gap="${full:0:7} has the files of ${_p:0:7}, but the stamp is not taken over: $gap"
    done <<< "$(grep -l "\"config\":\"$cfg_fp\"" "${stamp_file%/*}"/merge-*.json 2>/dev/null)"
    [ -n "$gated" ] || [ -z "$gap" ] || echo "merge-gate: $gap; the gate runs"
fi

tmpd=$(mktemp -d "${TMPDIR:-/tmp}/devloop-merge-gate.XXXXXX") || die "mktemp failed"
wt="$tmpd/wt"
_mg_cleanup() {
    # stop the gate's watcher first: it takes the gate's whole process group
    # (background children included) down with it
    [ -z "${DL_RUN_PID:-}" ] || kill -TERM "$DL_RUN_PID" 2>/dev/null
    git worktree remove --force "$wt" >/dev/null 2>&1 || true
    rm -rf "$tmpd"
}
trap '_mg_cleanup' EXIT
trap '_mg_cleanup; exit 130' INT TERM HUP

git worktree add -q --detach "$wt" "$full" >/dev/null 2>&1 || die "could not create a worktree at ${full:0:7}"
# marked as the loop's own, so the worktree sweep reclaims it if a SIGKILL skips the trap
wts_mark "$wt" || true

# the gate.fastChecks list (tests/check-*.sh basenames, `[]` disables) runs first in the same detached worktree, so
# doc rot surfaces in the first minute, not after the full suite: the first failure stops the gate with the same
# `merge-gate: FAILED` line and no stamp; an absent check is skipped; an entry that is not a plain `check-*.sh`
# basename (a path, `..`, spaces) is a config error (exit 64) and is never executed
while IFS= read -r _fc; do
    [ -n "$_fc" ] || continue
    if [ ! -f "$wt/tests/$_fc" ]; then
        echo "merge-gate: fast check $_fc not present in tests/ at ${full:0:7} -- skipped"
        continue
    fi
    echo "merge-gate: fast check $_fc at ${full:0:7}"
    devloop_scrubbed_run "$wt" "${MERGE_GATE_FASTCHECK_TIMEOUT:-600}" "/bin/bash tests/$_fc"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "merge-gate: FAILED (exit $rc) in fast check $_fc -- no stamp written for ${full:0:7}; the full suite was not run" >&2
        [ "$rc" -eq 64 ] && rc=1
        exit "$rc"
    fi
done <<< "$fast_list"

rc=0
if [ -z "$gated" ]; then
    echo "merge-gate: running '$suite' at ${full:0:7} in a clean detached worktree"
    devloop_scrubbed_run "$wt" "${MERGE_GATE_TIMEOUT:-3600}" "$suite"
    rc=$?
fi
if [ "$rc" -ne 0 ]; then
    echo "merge-gate: FAILED (exit $rc) -- no stamp written for ${full:0:7}" >&2
    [ "$rc" -eq 64 ] && rc=1
    exit "$rc"
fi

mkdir -p "$main_root/.claude/.pr-checks" || die "cannot create the stamp directory"
printf '{"sha":"%s","suite":"%s","timestamp":"%s","via":"merge-gate.sh","config":"%s"}\n' \
    "${gated:-$full}" "$(printf '%s' "$suite" | tr -d '\000-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g')" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$cfg_fp" \
    > "$stamp_file"
if [ -n "$gated" ]; then
    echo "merge-gate: PASSED -- ${full:0:7} takes over the stamp of ${gated:0:7}: the same files, on which '$suite' passed; it was not run again"
    exit 0
fi
find "$main_root/.claude/.pr-checks" -name 'merge-*.json' -mtime +7 -exec rm -f {} \; 2>/dev/null || true
echo "merge-gate: PASSED -- stamped ${full:0:7}"
exit 0
