#!/bin/bash
# scripts/ship-finish.sh -- the ATOMIC ship finalize. Replaces a hand-chained finalize like
#   gh pr merge <N> --squash; kanban.sh move <ID> done; claim-card.sh release <ID>
# joined with `;` (not `&&`), where a failed/conflicting merge falls through to the done-move and release ANYWAY,
# closing the card and dropping the claim on UNMERGED work. This makes the finalize MECHANICAL: `set -eu` plus a
# hard verify-merged.sh gate BEFORE either mutation, so a non-merged PR aborts before any state change;
# no `;` joins any command in this file.
#   scripts/ship-finish.sh <PR-number> <CARD-ID>
# Sequence (fail-fast, `set -e` aborts at the first non-zero): 1. verify-merged.sh <PR-number> must exit 0;
# 2. kanban.sh move <CARD-ID> done; 3. claim-card.sh release <CARD-ID>; 4. prune-card-branches.sh <CARD-ID> <PR> --apply
# (best effort; runs only when branchPrune.afterMerge reads true). The ONE command a ship flow calls right
# after `gh pr merge --squash`; do not hand-chain those steps with `;` or `&&` elsewhere.
set -eu

pr="${1:-}"
card="${2:-}"
if [ -z "$pr" ] || [ -z "$card" ]; then
    echo "usage: ship-finish.sh <PR-number> <CARD-ID>" >&2
    exit 2
fi

script_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$script_dir/../lib/bounded.sh"   # devloop_bounded: gh ignores a plain alarm

# Value-stream marks -- sourced defensively because
# check-ship-finish.sh copies this script beside stub siblings where
# vsm.sh is absent. Emits stay best-effort and can never gate the
# finalize (vsm.sh's own contract, plus the || true belt).
if [ -f "$script_dir/vsm.sh" ]
then
    # shellcheck source=/dev/null
    . "$script_dir/vsm.sh"
fi

"$script_dir/verify-merged.sh" "$pr"

# merge.postMerge is the BACKSTOP here --
# post-merge-publish.sh (PostToolUse) normally already ran it; it is idempotent. Same shared engine (lib/postmerge.sh): the
# commands come from the merged head's committed config, run in a temporary
# detached worktree at one fresh origin/<default> sha, under a waiting kernel
# flock (this call waits in the foreground for a running publish),
# with unpushed-tag cleanup. Non-zero stops BEFORE the done-move: the PR is
# merged, the card stays open so the missing post-merge step is visible.
# EXCEPT a publish that is only PENDING: when the host refused the direct
# push to <default>, the release went out as a release PR (the command reports
# "pending-pr:<n>" through the engine's pending file, recorded as such). The card
# moves to done and one line names the PR; the tag follows once that PR merges.
if [ -f "$script_dir/../lib/postmerge.sh" ] && [ -f "$script_dir/../lib/config.sh" ]
then
    # shellcheck source=/dev/null
    . "$script_dir/../lib/config.sh"
    # shellcheck source=/dev/null
    [ ! -f "$script_dir/../lib/doc-only.sh" ] || . "$script_dir/../lib/doc-only.sh"
    # shellcheck source=/dev/null
    . "$script_dir/../lib/committed-config.sh"
    # shellcheck source=/dev/null
    . "$script_dir/../lib/postmerge.sh"
    # trusted tree = the merged PR head (its REST head sha, time-boxed, one
    # retry); merge.postMerge is read from THAT commit's committed config. A
    # failed lookup is a FAILURE when the local default branch's config says a
    # postMerge exists (only a hint here -- it decides nothing about what runs);
    # an untrusted origin tree is always a failure (the card must stay open).
    # the PR lives in the CODE repo -- same resolution verify-merged.sh
    # just used (env override, else origin's owner/repo), never gh's own
    # default, which on a fork is the PARENT. No slug: no -R.
    pm_repo="${MAXINE_AGENTS_PR_REPO:-${KANBAN_ISSUES_REPO:-}}"
    # the head is read over REST (lib/gh-pr-rest.sh), not `gh pr view --json` (GraphQL, refused in
    # cloud sessions). No lib, no gh or no repository is a failed lookup.
    pm_rest=0
    # shellcheck source=/dev/null
    if [ -f "$script_dir/../lib/gh-pr-rest.sh" ] && . "$script_dir/../lib/gh-pr-rest.sh" 2>/dev/null
    then
        pm_rest=1
        [ -n "$pm_repo" ] || pm_repo=$(MAXINE_AGENTS_PR_TIMEOUT=20 devloop_pr_rest_slug . 2>/dev/null) || pm_repo=""
    fi
    pm_head=""
    pm_try=0
    while [ "$pm_try" -lt 2 ] && [ -z "$pm_head" ]
    do
        pm_try=$((pm_try + 1))
        if [ "$pm_rest" -eq 1 ] && [ -n "$pm_repo" ] && command -v gh >/dev/null 2>&1
        then
            pm_head=$(MAXINE_AGENTS_PR_TIMEOUT=20 devloop_pr_rest_view "$pm_repo" "$pr" .headRefOid 2>/dev/null </dev/null || true)
        fi
    done
    pm_rc=0; pm_recovery=""
    if [ -z "$pm_head" ]
    then
        pm_hint=$(devloop_committed_config merge.postMerge "")
        if [ -n "$pm_hint" ]
        then
            echo "post-merge: FAILED (could not look up PR #${pr}'s head to anchor the trust check)" >&2
            pm_rc=1
        fi
    else
        if devloop_postmerge_published "$pm_head"
        then
            echo "post-merge: this merge's publish is already recorded (postmerge-published); not running it again"
        else
            # waits (foreground) for a running publish, then publishes its own
            devloop_postmerge_run "$pm_head" || pm_rc=$?
            if [ "${PM_STATUS:-}" = "untrusted" ]
            then
                pm_rc=1
                pm_recovery="origin/${PM_DEF:-main} has changes beyond this merge; review them, run \`${PM_CMD:-the merge.postMerge command}\` by hand from a clean checkout of origin/${PM_DEF:-main}, then re-run with MAXINE_AGENTS_MERGE_POSTMERGE= ship-finish.sh $pr $card"
            fi
        fi
    fi
    if [ "$pm_rc" -ne 0 ]
    then
        echo "ship-finish: LOUD: PR #${pr} IS MERGED but the post-merge step failed (see above)." >&2
        if [ -n "${pm_recovery:-}" ]
        then
            echo "ship-finish: ${card} stays OPEN. Recovery: ${pm_recovery}" >&2
        else
            echo "ship-finish: ${card} stays OPEN so the missing step is visible; fix it, then re-run ship-finish.sh $pr $card." >&2
        fi
        exit 1
    fi
    # the host refused the direct push of the release, so the publish went
    # out as a release PR. That is PENDING, not a failure: the card finalizes and
    # this one line names the PR (its tag + GitHub release follow once it merges).
    if [ -n "${PM_PENDING_PR:-}" ]
    then
        echo "ship-finish: post-merge publish PENDING -- release PR #${PM_PENDING_PR} (the direct push to ${PM_DEF:-main} was refused); its tag and GitHub release follow once it merges."
    fi
fi

if command -v vsm_mark >/dev/null 2>&1
then
    vsm_mark "$card" merged "pr=$pr" "via=ship-finish" || true
fi

echo "ship-finish: PR #${pr} confirmed MERGED -- advancing ${card} to done."
"$script_dir/kanban.sh" move "$card" "done"

echo "ship-finish: ${card} moved to done -- releasing claim."
"$script_dir/claim-card.sh" release "$card"

if command -v vsm_mark >/dev/null 2>&1
then
    vsm_mark "$card" released "pr=$pr" "via=ship-finish" || true
fi

# the merged PR keeps the whole history: the final progress block, read back and synced once more if it is missing
if [ -x "$script_dir/pr-progress.sh" ]
then
    "$script_dir/pr-progress.sh" finalize "$card" "$pr" >/dev/null 2>&1 </dev/null || true
fi

# the merge ships the card, so the card's other remote branches go now; a failure here never fails the finalize
if [ -f "$script_dir/prune-card-branches.sh" ]
then
    # only a value that reads true runs it; a config file that does not parse, a missing config library or any other
    # value skips it with a warning. No config file reads the default, true
    bp_on=""
    bp_why="cannot read branchPrune.afterMerge"
    if [ -f "$script_dir/../lib/config.sh" ]
    then
        # shellcheck source=/dev/null
        . "$script_dir/../lib/config.sh"
        # devloop_config reads a file that does not parse as absent and answers the default, so ask both of
        # config.sh's readers first
        bp_rc=0
        if _devloop_slurp_repo_config
        then
            [ -n "$_MAXINE_AGENTS_CFG_JSON" ] || bp_rc=2
            _devloop_json_is_null "$_MAXINE_AGENTS_CFG_JSON" branchPrune.afterMerge 2>/dev/null || [ "$?" -ne 2 ] || bp_rc=2
            if [ "$bp_rc" -eq 0 ] && _devloop_has_jq
            then
                _devloop_jq_getpath "$_MAXINE_AGENTS_CFG_JSON" branchPrune >/dev/null || bp_rc=2
            fi
            # a branchPrune that is no object (false, a string, an array, null) holds no afterMerge, so the readers
            # would answer the default; the awk reader refuses an object with rc 2 and a message saying so
            if [ "$bp_rc" -eq 0 ]
            then
                bp_t=0
                bp_e=$(_devloop_awk_getpath "$_MAXINE_AGENTS_CFG_JSON" branchPrune 2>&1 >/dev/null) || bp_t=$?
                case "$bp_t" in
                    1) ! _devloop_json_is_null "$_MAXINE_AGENTS_CFG_JSON" branchPrune 2>/dev/null || bp_rc=3 ;;
                    2) case "$bp_e" in *"nested object"*) ;; *) bp_rc=3 ;; esac ;;
                    *) bp_rc=3 ;;
                esac
            fi
        fi
        if [ "$bp_rc" -eq 0 ]
        then
            bp_on=$(devloop_config branchPrune.afterMerge true) || bp_on=""
        elif [ "$bp_rc" -eq 3 ]
        then
            bp_why="branchPrune in .claude/maxine-agents.json is not an object"
        else
            bp_why=".claude/maxine-agents.json does not parse"
        fi
    fi
    case "$bp_on" in
        true)
            "$script_dir/prune-card-branches.sh" "$card" "$pr" --apply \
                || echo "ship-finish: warning -- prune-card-branches.sh failed for ${card}; its remote branches stay (non-fatal)" >&2
            ;;
        false) ;;
        *) echo "ship-finish: warning -- ${bp_why}; ${card}'s remote branches stay (non-fatal)" >&2 ;;
    esac
fi

echo "ship-finish: ${card} finalized (PR #${pr} merged, moved to done, claim released)."
