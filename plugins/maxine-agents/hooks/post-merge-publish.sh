#!/bin/bash
# PostToolUse hook for Bash: the automatic post-merge publish. On-switch: devloop_enabled. Fires when the
# just-run command was a PR merge (lib/merge-cmd.sh, as in guard-risk-tier.sh) that exited 0:
#  1. trust anchor: the merge's --match-head-commit, a full 40-hex sha of a commit we have and, when the PR
#     is known, equal to its REST head sha; merge.postMerge is read from that commit's committed
#     .claude/maxine-agents.json (lib/postmerge.sh trust boundary), unset means an instant no-op;
#  2. the PR is confirmed MERGED (its REST state, time-boxed); 3. merge.postMerge runs in a temporary
#     detached worktree at freshly fetched origin/<default> under a kernel flock; if another publish
#     holds it, the wait and publish go to a detached background process (log/status under
#     .claude/.pr-checks/postmerge-last.*). Each publish releases everything on origin since the last.
# Failure: one loud line naming the command to re-run, exit 2. Exit-0 results the agent should read go out
# as PostToolUse additionalContext JSON on stdout (lib/hook-advise.sh: stderr of an exit-0 hook is never
# seen). No session-start catch-up: a PR merged by hand is published by the next loop merge or manually.
set -uo pipefail

_pmp_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/merge-cmd.sh"
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/committed-config.sh"   # also devloop_bounded (lib/bounded.sh): gh ignores a plain alarm
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/postmerge.sh"
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/hook-advise.sh" 2>/dev/null || true
# shellcheck source=/dev/null
. "$_pmp_dir/../lib/gh-pr-rest.sh" 2>/dev/null || true   # the PR reads below are REST; a missing lib reads as unreadable

devloop_enabled || exit 0
devloop_heartbeat "post-merge-publish.sh"

# log/status live under the MAIN checkout of the repo the merge ran in
_pmp_paths() {
    local gc root
    gc=$(git rev-parse --git-common-dir 2>/dev/null || true)
    root=""
    [ -n "$gc" ] && root=$(cd "$gc" 2>/dev/null && cd .. && pwd)
    pc="${root:-.}/.claude/.pr-checks"
    log="$pc/postmerge-last.log"
    status="$pc/postmerge-last.status"
}
_pmp_paths

# Detached wait + publish (spawned below when the lock is busy).
if [ -n "${MAXINE_AGENTS_PM_BG:-}" ]; then
    if devloop_postmerge_run "${MAXINE_AGENTS_PM_TRUSTED:-}"; then
        if [ "${PM_STATUS:-}" = "untrusted" ]; then
            # a skipped publish is a result the merger must hear about too
            printf 'UNTRUSTED %s\n' "$(printf '%s' "$PM_UNTRUSTED_MSG" | tr '\n' ' ')" > "$status"
        else
            printf 'ok %s\n' "${PM_STATUS:-nothing}" > "$status"
        fi
    else
        printf 'FAILED\n' > "$status"
    fi
    exit 0
fi

# A failed (or untrusted-skipped) background publish is surfaced on the NEXT Bash
# call of any kind (cheap file check, before anything else), once: the line is
# printed, the status marked reported, and the hook exits 2 AT ITS END so the
# model sees it -- the current call's own publish is NOT cancelled.
notice_flag=""
_pmp_on_exit() {
    local rc=$?
    if [ -n "$notice_flag" ] && [ "$rc" -eq 0 ]; then rc=2; fi
    if [ "$rc" -eq 2 ] && [ -n "${HOOK_ADVICE:-}" ]; then printf '%s\n' "$HOOK_ADVICE" >&2; fi   # stderr-ok: exit-2 path
    if [ "$rc" -eq 2 ]; then exit 2; fi
}
trap '_pmp_on_exit' EXIT
hint="${MAXINE_AGENTS_MERGE_POSTMERGE:-the merge.postMerge command}"
if [ -f "$status" ] && grep -q '^FAILED$' "$status" 2>/dev/null; then
    # stderr-ok: failure, exit 2 via notice_flag
    echo "[post-merge-publish] the last background publish FAILED (see $log); the merge is done but the release is not -- run \`$hint\` by hand from a clean checkout of origin/<default>" >&2
    printf 'reported\n' > "$status"; notice_flag=1
elif [ -f "$status" ] && grep -q '^UNTRUSTED ' "$status" 2>/dev/null; then
    # stderr-ok: failure, exit 2 via notice_flag
    echo "[post-merge-publish] the last background publish was SKIPPED: $(sed -n 's/^UNTRUSTED //p' "$status" | head -1) -- run \`$hint\` by hand once you have reviewed origin/<default>" >&2
    printf 'reported\n' > "$status"; notice_flag=1
fi

payload=$(cat 2>/dev/null) || exit 0
command=$(_devloop_getpath "$payload" tool_input.command)
[ -n "$command" ] || exit 0
# The merge detectors cost quadratic time in the command's length (47 s for a 137 KB heredoc),
# and this hook runs on EVERY Bash command. Two bounds, the ones guard-risk-tier.sh uses:
#   1. a command over 4096 characters that perl shows cannot spell a merge is skipped, unscanned;
#   2. a command over _PMP_MAX_SCAN bytes that MAY spell one is never tokenized: a successful one is announced
#      (below), not scanned. The guard blocks such a command in an adopted tree before it runs, so this
#      only meets one run elsewhere or with the gate off.
_PMP_MAX_SCAN=32768
_pmp_nbytes=${#command}
_pmp_bytes() { local LC_ALL=C; _pmp_nbytes=${#1}; }   # bytes, whatever the locale
if [ "${#command}" -gt 4096 ]; then
    devloop_merge_cannot_spell "$command" && exit 0
    _pmp_bytes "$command" 2>/dev/null
fi
payload_cwd=$(_devloop_getpath "$payload" cwd)
exit_code=$(_devloop_getpath "$payload" tool_response.exit_code)
[ -n "$exit_code" ] || exit_code=$(_devloop_getpath "$payload" tool_response.exitCode)
[ -n "$exit_code" ] || exit_code=0
if [ "$_pmp_nbytes" -gt "$_PMP_MAX_SCAN" ]; then
    # An oversized command that may spell a merge: its --match-head-commit pin (the trust anchor) cannot
    # be read in bounded time, so nothing is published. gh prints no success line without a TTY, so the
    # tool output cannot prove a merge did NOT happen: a command that exited 0 and may spell a merge is
    # announced (in a repo with merge.postMerge), with the command to run by hand. Exit non-zero ->
    # the merge did not complete: silent.
    [ "$exit_code" = "0" ] || exit 0
    _pmp_cwd="${payload_cwd:-$PWD}"
    [ -d "$_pmp_cwd" ] || exit 0
    hook_in_jurisdiction "$_pmp_cwd" || exit 0
    cd "$_pmp_cwd" 2>/dev/null || exit 0
    git rev-parse --git-dir >/dev/null 2>&1 || exit 0
    _pmp_head=$(git rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null || true)
    # only a repo that publishes after a merge (merge.postMerge, read from HEAD's committed config) is told
    if [ -n "$(_pm_cfg_at "$_pmp_head" merge.postMerge)" ]; then
        hook_advice_add "[post-merge-publish] notice: a command over $_PMP_MAX_SCAN bytes that may spell a PR merge exited 0, and its --match-head-commit pin is not read; nothing published. If it merged a PR, run \`$hint\` by hand from a clean checkout of origin/<default>"
        [ -n "$notice_flag" ] || hook_advice_emit PostToolUse 2>/dev/null || true   # a pending exit 2 prints it on stderr via the trap
    fi
    exit 0
fi
devloop_merge_scan "$command"
devloop_is_pr_merge_cmd "$command" || [ "$DL_MERGE_COUNT" -ge 1 ] || exit 0
[ "$exit_code" = "0" ] || exit 0

hook_in_jurisdiction "$(hook_effective_target "$command" "$payload_cwd")" || exit 0
if [ -n "$payload_cwd" ] && [ -d "$payload_cwd" ]; then
    cd "$payload_cwd" 2>/dev/null || exit 0
fi
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
_pmp_paths

trusted_head="$DL_MERGE_PIN"
pr_repo=$(devloop_merge_repo "$command")
pr_arg=$(devloop_merge_pr_arg "$command")

# the trust anchor: a full 40-hex sha of a commit we have
if ! [[ "$trusted_head" =~ ^[0-9a-fA-F]{40}$ ]] || ! git rev-parse --verify -q "$trusted_head^{commit}" >/dev/null 2>&1; then
    # advisory: nothing ran, the merge itself succeeded (exit 0); a pinless merge in a repo without merge.postMerge is routine, so this is not a failure
    [ -z "$trusted_head" ] || hook_advice_add "[post-merge-publish] notice: --match-head-commit '$trusted_head' is not a full 40-hex sha of a local commit; no trusted tree, nothing published"
    [ -n "$notice_flag" ] || hook_advice_emit PostToolUse 2>/dev/null || true   # a pending exit 2 prints it on stderr via the trap
    exit 0
fi

# merge.postMerge from the TRUSTED head's committed config; unset -> no-op (no network unless origin/HEAD is unset on a
# fetched origin: then its HEAD is asked once). A default branch that cannot be resolved (rc 2) is a failure the
# agent must see, not a silent skip
devloop_postmerge_config "$trusted_head"
if [ $? -eq 2 ]; then
    # stderr-ok: failure, exit 2
    echo "[post-merge-publish] FAILED: ${PM_FAIL:-cannot resolve the default branch} -- the merge is done but the publish is not; run \`$hint\` by hand from a clean checkout of origin/<default>" >&2
    exit 2
fi
[ -n "$PM_CMD" ] || exit 0
post_cmd="$PM_CMD"

# _pmp_pr_read <jq-filter> -- one field of the merged PR over REST (`gh pr view --json` is GraphQL,
# refused in cloud sessions), each read boxed at 20 s. $pr_arg is a number, a PR URL, a branch, or empty
# (this checkout's branch, as `gh pr view` with no argument took it); the repository is -R's, a URL's, else
# the one gh resolves for the merge (devloop_pr_rest_gh_slug). Prints nothing and returns non-zero when it cannot be read.
_pmp_pr_read() {
    local filt="$1" repo="$pr_repo" arg="$pr_arg" br
    command -v devloop_pr_rest_view >/dev/null 2>&1 || return 1
    arg="${arg#\"}"; arg="${arg%\"}"
    if [[ "$arg" =~ ^https?://([^/]+)/([^/]+/[^/]+)/pull/([0-9]+)$ ]]; then
        if [ -z "$repo" ]; then
            if [ "${BASH_REMATCH[1]}" = "github.com" ]; then repo="${BASH_REMATCH[2]}"; else repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"; fi
        fi
        arg="${BASH_REMATCH[3]}"
    elif [[ "$arg" =~ /pull/([0-9]+)$ ]]; then
        arg="${BASH_REMATCH[1]}"
    fi
    # the repository the merge acted on: its -R (a URL spelling normalised), else what gh itself resolves
    # (GH_REPO/GH_HOST, a gh-resolved remote, the parent of a fork) -- never origin's slug, which can name another
    if [ -n "$repo" ]; then repo=$(devloop_repo_normalize "$repo") || return 1
    else repo=$(MAXINE_AGENTS_PR_TIMEOUT=20 devloop_pr_rest_gh_slug .) || return 1
    fi
    if [[ "$arg" =~ ^[0-9]+$ ]]; then
        MAXINE_AGENTS_PR_TIMEOUT=20 devloop_pr_rest_view "$repo" "$arg" "$filt" 2>/dev/null </dev/null
    else
        br="$arg"
        [ -n "$br" ] || br=$(git symbolic-ref -q --short HEAD 2>/dev/null) || return 1
        MAXINE_AGENTS_PR_TIMEOUT=20 devloop_pr_rest_branch "$repo" "$br" "$filt" 2>/dev/null </dev/null
    fi
}

# ... and, when the PR is known, the very head GitHub recorded for it
if [[ "$pr_arg" =~ ^[0-9]+$ || "$pr_arg" =~ /pull/[0-9]+$ ]] && command -v gh >/dev/null 2>&1; then
    pr_oid=$(_pmp_pr_read .headRefOid || true)
    if [ "$(printf '%s' "$pr_oid" | tr 'A-F' 'a-f')" != "$(printf '%s' "$trusted_head" | tr 'A-F' 'a-f')" ]; then
        # advisory: the publish is skipped on purpose (untrusted tree); the merge succeeded
        hook_advice_add "[post-merge-publish] notice: the pinned head does not match PR $pr_arg's recorded head (${pr_oid:-unreadable}); no trusted tree, nothing published"
        [ -n "$notice_flag" ] || hook_advice_emit PostToolUse 2>/dev/null || true   # a pending exit 2 prints it on stderr via the trap
        exit 0
    fi
fi

state=""
if command -v gh >/dev/null 2>&1; then
    state=$(_pmp_pr_read .state || true)
fi
if [ "$state" != "MERGED" ]; then
    if [ -z "$pr_arg" ] && [ -z "$state" ]; then
        # `gh pr merge --delete-branch` with no argument leaves gh on the default
        # branch, so the PR cannot be looked up afterwards. The publish is
        # idempotent: run it anyway.
        hook_advice_add "[post-merge-publish] notice: no PR argument and the PR could not be looked up afterwards (branch deleted?); publishing anyway (merge.postMerge is idempotent)"
    else
        # advisory: not a failure (e.g. auto-merge queued); the model acts later, so a note, not exit 2
        # the note points at merge.postMerge, it never pastes it: the command comes from the PR head's (unmerged) config
        hook_advice_add "[post-merge-publish] PR ${pr_arg:-for this branch} is not confirmed MERGED (state: ${state:-unknown}); not publishing now. Once it is merged, run merge.postMerge from a clean checkout of origin/$PM_DEF"
        [ -n "$notice_flag" ] || hook_advice_emit PostToolUse 2>/dev/null || true   # a pending exit 2 prints it on stderr via the trap
        exit 0
    fi
fi

# foreground: the publish if the lock is free (time-boxed 1200s); otherwise the
# wait + publish runs detached so this tool call is not held
export PM_TIMEOUT="${PM_TIMEOUT:-1200}"
# stderr-ok: the publish command's own output; a debug log unless the hook then exits 2 (untrusted)
if devloop_postmerge_run "$trusted_head" 1 >&2; then
    case "${PM_STATUS:-}" in
        busy)
            mkdir -p "$pc" 2>/dev/null || true
            MAXINE_AGENTS_PM_BG=1 MAXINE_AGENTS_PM_TRUSTED="$trusted_head" nohup "$0" </dev/null >"$log" 2>&1 9>&- &
            hook_advice_add "[post-merge-publish] publish waiting for the running one, in the background (log: $log)"
            ;;
        ran) echo "[post-merge-publish] merge.postMerge finished." >&2 ;;   # stderr-ok: success receipt, nothing for the agent to do
        untrusted)
            # stderr-ok: exit 2 via notice_flag
            echo "[post-merge-publish] publish NOT run (see the line above); run it by hand after reviewing origin/$PM_DEF: $post_cmd" >&2
            notice_flag=1 ;;
    esac
    # one JSON object; when exit 2 follows (notice_flag) the trap prints the pending advice to stderr instead
    [ -n "$notice_flag" ] || hook_advice_emit PostToolUse 2>/dev/null || true
    exit 0
fi
exit 2
