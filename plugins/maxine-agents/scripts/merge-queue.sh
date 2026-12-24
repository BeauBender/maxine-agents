#!/bin/bash
# scripts/merge-queue.sh -- the serial integration queue. Integration is INHERENTLY serial (rebase onto the moving mainline, re-run the gate on the
# rebased head, merge), but it must never serialize the SWARM: implementers keep implementing and reviews keep pipelining while this queue drains
# one branch at a time under a lock. The exit codes are the orchestrator's dispatch table; this script never decides policy.
#
#   add <card> <branch> [--adopt]   enqueue (dedup by card); lane -> queued; vsm merge_queued. Every rewrite of the queue file (add, the pop, a lane
#     taken ahead) holds the file's own short lock, merge-queue.lock (_mq_qlock), apart from the run lock: an add never waits on a gate.
#     First claim-card.sh guard is asked: exit 19 when another session holds the card or moved the branch on the remote, 14 when that cannot be
#     read, nothing queued; --adopt goes past a 19 and records it in the lane's journal. held-<card> beside the queue file keeps the claim's
#     holder at the add: process-one, whichever session runs it, merges while the claim is free, its own or still that holder's.
#     It asks again: about both directly before it pushes the branch, about the claim directly before the merge.
#     A claim that is not the running session's is left alone: ship-finish refuses to release it, so that run ends in 14 after the merge.
#   status                queue contents + lock holder.
#   process-one           under the lock: pop head -> fetch origin main -> if behind (a tip contained in origin/main -- merging it changes nothing,
#     lib/doc-only.sh devloop_contained_head -- is not behind), rebase the branch onto origin/main in a DEDICATED mq-<card>
#     worktree (never the main checkout, never a lane's own worktree), created DETACHED at the branch's tip sha (never a second checkout of the
#     branch NAME), so a lane's own worktree may still have the branch checked out -> run merge-gate.sh on that head FOREGROUND (the one full gate
#     per head: a clean detached worktree at the sha; a stamp for that sha and committed config is reused, never a second run in mq-<card>) -> tier
#     the change (risk-tier.sh, exit 16 above the cap once the PR exists) -> push the detached HEAD to the branch ref with --force-with-lease
#     (merge.gatedRef true: with refs/maxine-agents/gated/<card> at that head in the same atomic push, so CI can tell the gated head) -> gh pr
#     create (if none yet) + gh pr merge --squash (never --delete-branch here: $wt is a LIVE worktree and that strands/fails it; a failed merge is
#     REST-confirmed before it is trusted, since a GraphQL secondary rate limit can fail the call AFTER the squash-merge lands) -> remote branch
#     and gated ref deleted separately, leased on the merged head, best-effort, only once the merge is confirmed -> when the tested head held origin/main at merge time, the squash
#     commit's tree must be that head's outside merge.allowedDrift (exit 20) -> ship-finish.sh (STILL the one verify-merged-gated finalize) -> lane merged, branch marker cleaned, local branch deleted unless it moved.
#     Speculation (merge.speculationDepth, default 1, at most 2, 0 off): with a lane waiting on CI (ci-wait, or re-added and queued with its head
#     unchanged) whose pushed head is current on the default branch, the branch is rebased onto that head instead (the newest such lane whose own
#     chain is valid and shorter than the depth), gated, pushed and recorded in <git-common-dir>/maxine-agents/swarm/spec-<card> (the lanes it
#     carries; a rebuild sets the old record aside as spec-<card>.prev.* until its new head is pushed); it is never merged while one of them
#     is not held by the default branch (exit 17, ci-wait), and once they have squash-merged its re-entry merges it with no rebase, gate or push.
#     A lane under it that is neither held nor still waiting rebuilds it from its own tip; a conflict onto that head, a red gate there twice, or a
#     verdict that would hold it for a person rebuilds it on the default branch in the same run.
#     With a lane to build on, the first of the head and the next nine queued lanes whose changed files (plus the quoted includes of their C-family
#     sources, one level) do not overlap that lane's (swarm-touchset.sh overlap) goes first; a source over 1 MiB, one git cannot read or over 2000
#     changed files falls back to the plain file set and prints one line saying so. A lane whose recorded source is still its tip (it waits on CI) is
#     skipped; one reworked since is not. All overlapping, or none to build on: the head, as before. The comparison stops, keeping the head, past 10000 compared pairs.
#   drain [--max-minutes N] [--poll-seconds S]   process-one in a loop, its output relayed. Each run is boxed (lib/bounded.sh's watcher,
#     a child of the drain itself): its own process group, TERMed then KILLed whole past a per-run ceiling (3 x MERGE_GATE_TIMEOUT, default
#     3600, + merge.ciTimeoutMinutes + 15 min) or when the drain dies, a SIGKILL of its pid alone included. Without perl only the ceiling
#     holds, and only where timeout or gtimeout exists; with neither, nothing bounds a run. 0 (merged) goes on; 17 parks the lane and goes
#     on; 12 (queue empty; a malformed entry dropped with others behind it goes on) with lanes parked waits S seconds (default 60, at most
#     3600) in the shell, adds them back in their order and goes on, and with none parked exits 0 with one "drained -- merged: <cards>"
#     line; 13 (the lock is held: by a live process, or by one that died before it wrote its pid) waits S seconds the same way and tries
#     again, never exit 0. Every other code ends the drain with that code, process-one's own output last; a run past its ceiling or one that
#     cannot start ends it with 14. Every lane merged on the way shows as process-one's own "merged <card>" line, whatever the exit, and the
#     0, 21 and signal lines name them all. The parked lanes go back in the queue on every way out but a SIGKILL; a lane that cannot is
#     named on the last line, which ends with ending-exit=<n>, the exit the drain was ending with, and the drain exits 14 (never reported drained). The bound N
#     (default 60; a non-number or 0 is 60; at most 600) is checked before each run and during the wait, never by stopping a run (one run
#     may add up to its ceiling): reaching it is exit 21. No lock is held across the wait. HUP/INT/TERM to the drain's pid stop the wait at
#     once, or TERM the running process-one's process group, give it 10 s, then end its box; the same signal to the drain's whole process
#     group also reaches the box's watcher, which ends the run (TERM, then KILL 1 s later) at once. Test-only:
#     MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS sets the bound, MAXINE_AGENTS_MQ_DRAIN_RUN_SECONDS the per-run ceiling, in seconds. Each run is
#     `process-one --pid-file <file in the drain's private directory>` (drain-internal: the run writes its pid there first, so a stop
#     reaches its whole process group).
#
#   exit 0   merged (ship-finish completed)
#   exit 2   CALLER ERROR, before any queue state is touched: unknown or missing subcommand, `add` without <card> <branch> or with a card id that is not a plain id,
#            not a git repo, unresolvable git dir, unwritable queue dir (`die`). The orchestrator fixes the invocation; nothing was consumed.
#   exit 10  REBASE CONFLICT -- branch left intact on its pre-rebase tip, entry consumed: the orchestrator resolves (SendMessage the lane's
#            implementer with a conflict brief, or inline for trivia) and re-`add`s.
#   exit 11  GATE RED on the rebased head -- entry consumed, lane -> rework. ONLY the gate: this code means "the code is wrong", so an orchestrator
#            can safely route it back to the lane's implementer. The gate's output is kept in <git-common-dir>/maxine-agents/swarm/gate-<card>.log, named
#            in the message. Infrastructure failures use 14 instead: conflating them would re-brief an implementer for a dead network or an
#            unconfigured gate.
#   exit 12  queue empty.
#   exit 13  lock held by a LIVE process (stale locks -- >30 min AND the recorded pid dead -- are stolen). Also `add` and process-one when the
#            queue file's own lock was not free within 10 s (a dead holder's is stolen after 5 s): nothing was added or taken, run it again.
#   exit 14  INFRASTRUCTURE/CONFIG failure, nothing to do with the lane's code: branch unresolvable (does not exist), worktree creation failed
#            (path collision, disk/permission error -- NOT because the branch is checked out in another worktree: the integration worktree is created
#            detached at the branch's tip sha, so a second checkout never happens), no gate configured, merge-gate.sh could not run (its
#            reserved code 64), a TRANSIENT merge refusal (main moved, fetch failed, CI pending: lane queued), a claim that cannot be read (by `add`:
#            nothing queued; by process-one before the push or the merge: lane queued), a local branch that moved while its gate ran
#            (nothing pushed, lane queued: the head that passed lacks the new commit), push rejected, ship-finish failed. A failing
#            `gh pr merge` is NOT trusted blindly: a REST lookup (`gh api .../pulls/<n> --jq .merged`, a call a GraphQL-limit failure doesn't share)
#            confirms the true state first -- merged=false still lands here with lane -> queued (safe: the orchestrator fixes the environment and
#            re-`add`s). The REST check itself failing, or answering anything but a literal true/false, ALSO lands here but with lane -> failed (never
#            queued: blindly re-adding a PR of unknown true state risks a double-merge / duplicate-PR attempt) and a distinct "merge state
#            unverifiable" message: that case needs a human to check GitHub before the card moves again. merged=true (the PR went through; only the
#            CLI call failed, e.g. a post-merge GraphQL secondary rate limit) is NOT this exit -- it continues on to ship-finish as for a clean merge.
#            Either way `gh pr merge`'s own stdout+stderr are captured (never discarded) and folded into the message, so the reason is visible: a
#            discarded reason leaves a recovery pass unable to tell a real failure from a confirmed-merged race, and it could open+merge a second,
#            empty duplicate PR for the same card. It must NOT send the implementer back to rework.
#   exit 15  PUSHED BUT NOT MERGED -- `gh` is absent, so there is no PR plane: the branch is pushed and the lane is left `pushed`, and the caller
#            finishes per the repo's PR-less convention. Deliberately NOT exit 0: "merged" must never be reported for work that was only pushed.
#   exit 16  HELD FOR A HUMAN -- the gate is green and the PR is open (pushed, created, labelled risk:<T>), but either the change's risk tier
#            (scripts/risk-tier.sh) is above the effective cap (risk.autoMergeCap / risk.unattendedCap) and risk.gate is "block" (opt-in), or -- in
#            every mode but "off", the default "advisory" included -- the change adds a secret-shaped line (secret-hold) or its verdict is unreadable:
#            the queue does NOT merge it. Lane -> human-gate, entry consumed. The orchestrator moves on; a person merges on GitHub, and a later pass
#            runs ship-finish.sh once verify-merged.sh sees MERGED. Never re-`add` it, never merge it yourself. risk.gate=advisory (default) prints an
#            above-cap tier and merges it unless it is a secret-hold or unreadable; risk.gate=off skips the classification. Also held, in every mode
#            (off included), when the queue's own probe of the committed config (.claude/maxine-agents.json or, with the plugin root inside the repo,
#            defaults.json), made before its first merge-time knob read, fails after merge-gate.sh passed -- on the ci-wait fast path too (tier H,
#            labelled risk:H). A STEADY fault never gets here on the full path: merge-gate.sh probes first and exits 64, which is exit 14 with the
#            lane queued (re-add later; nothing merged).
#   exit 17  CI PENDING -- the gate is green, the PR is open (and labelled when tiered), but the PR head's own checks (REST check-runs + status) had
#            not all finished within merge.ciTimeoutMinutes (0 = look once), or merge.ciChecks is "require" and the PR reports no checks at all yet.
#            NOTHING merged. Lane -> ci-wait (pr=, src=, head=, base= recorded), entry consumed: re-`add` on a later pass. Re-entry is CHEAP: when the
#            lane's local tip and the pushed head are unchanged and origin/main is too (or the head is contained in it), the re-run skips rebase,
#            gate, push, PR lookup and receipt and goes
#            straight to the checks read (vsm ci_reentry); anything moved takes the full path. Under the default "wait", "no checks reported" past
#            merge.ciGraceSeconds is NOT this exit: a repo without CI merges on the local gate alone (with a notice). Never `gh pr merge` a ci-wait
#            lane yourself: that is exactly the merge this exit exists to stop. Also this exit, before any checks read: a speculative head (built
#            on lanes waiting on CI) whose lanes under it are not all held by the default branch yet; the message names them.
#   exit 18  CI RED -- a check on the PR head reports fail/cancel (the names are in the message). NOTHING merged; lane -> rework, entry consumed.
#            Usually the lane's code (route like 11); the named checks let an orchestrator tell a stack-wide outage (a check the diff cannot have
#            touched -> fix or re-run it, then re-`add`) from a real failure. The local gate is not re-run: it was already green on this exact head.
#   exit 19  MERGE REFUSED -- the same legs guard-risk-tier.sh applies to a hand-run `gh pr merge` (review stamp, main-current, merge-gate stamp,
#            head-pinned) were run against the tested head and one refused; the reason is in the message and the lane's progress. NOTHING merged; lane
#            -> rework. The merge itself pins that head (`--match-head-commit`). Exception: a refusal whose reason is merge-behind-main,
#            merge-fetch-failed or ci-pending is transient (main moved / network): lane -> queued, exit 14 like the push-failure path -- re-`add`
#            after the fix. Also this exit, the same way: the claim changed hands since the add, or somebody else's commit is the head of
#            the lane's branch on the remote: it is named and stays there, nothing is pushed. And `add`'s own refusal of a card or
#            branch that is another session's: nothing queued, the lane as it was.
#   exit 20  MERGED TREE IS NOT THE TESTED TREE -- the PR is MERGED, but the tested head held origin/main at merge time (an ancestor, or contained)
#            and the squash commit (the PR's merge_commit_sha over REST) differs from it outside merge.allowedDrift, or cannot be read (each read
#            once more after a short pause). ship-finish did NOT run (no card close, no release); lane -> failed; one line in
#            .claude/.pr-checks/merge-guard.log names the first differing path. Check origin/main's tree, run the gate on it,
#            and finish the card by hand with ship-finish.sh <PR> <card> only once it is green. Never re-`add` it.
#   exit 21  DRAIN BOUND (drain only) -- the drain's --max-minutes passed between two runs or during its wait on CI. Nothing is half-done: the
#            lanes it had parked on CI are back in the queue, and the line names the lanes merged and every lane still queued. Re-run the drain. A drain also exits
#            14 when a run passed its per-run ceiling (the line names the lane it had taken: check `status`, then re-add it), when a run could
#            not start, or when a parked lane could not be put back in the queue (named), at its bound too.
#   exit 129 KILLED by HUP (process-one): the integration worktree and the lock are removed on the way out; the popped entry is consumed,
#            so the orchestrator re-`add`s the card. A drain stopped by the signal exits the same way (see drain above).
#   exit 130 KILLED by INT, the same as 129.
#   exit 143 KILLED by TERM, the same as 129.
# The gate (gate.merge, else gate.test) runs only through merge-gate.sh, from the default branch's committed config (fail-closed when unset: exit 14);
# this script evals no config string itself. PR-less consumers: see swarm-pull.md's fallback (push + move review); this script is the PR-full path.
# bash-3.2-safe.
set -u

_mq_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_mq_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_mq_dir/../lib/branch-slug.sh"
# shellcheck source=/dev/null
. "$_mq_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_mq_dir/../lib/doc-only.sh"          # devloop_default_base (committed-config's branch)
# shellcheck source=/dev/null
. "$_mq_dir/../lib/committed-config.sh"  # devloop_committed_config
# shellcheck source=/dev/null
. "$_mq_dir/../lib/access.sh"            # devloop_access_lock
# shellcheck source=/dev/null
. "$_mq_dir/../lib/merge-queue-ci.sh" || { echo "merge-queue: cannot load lib/merge-queue-ci.sh" >&2; exit 2; }     # devloop_mq_ci_* (the CI verdict as pure functions)
# shellcheck source=/dev/null
. "$_mq_dir/../lib/gh-pr-rest.sh"        # devloop_pr_rest_branch (the lane's PR number over REST)
# shellcheck source=/dev/null
. "$_mq_dir/../lib/worktree-sweep.sh"    # wts_mark

die() { echo "merge-queue: $*" >&2; exit 2; }

# _mq_pr_number <worktree> <branch> -- the number of the lane's PR (the newest open one for the branch, else
# the newest of any state, as `gh pr view <branch>` picked) over REST (`gh pr view --json` is
# GraphQL, refused in cloud sessions). Empty and non-zero when there is none or it cannot be read. With no
# origin slug, gh's own {owner}/{repo} resolution in the worktree names the repository.
_mq_pr_number() {
    local slug="$mq_slug"
    [ -n "$slug" ] || slug=$(cd "$1" 2>/dev/null && MAXINE_AGENTS_PR_TIMEOUT=30 devloop_pr_rest_slug .) || return 1
    MAXINE_AGENTS_PR_TIMEOUT=30 devloop_pr_rest_branch "$slug" "$2" .number 2>/dev/null </dev/null
}

root=$(_kanban_repo_root) || die "not in a git repo"
# every PR call below acts on the CODE repo (origin), which on a fork is
# NOT what gh resolves on its own (the parent). Empty -> no -R, gh's default.
mq_slug=$(devloop_origin_slug "$root" 2>/dev/null || true)
gc=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
[ -n "$gc" ] || die "cannot resolve the git dir"
qdir="$gc/maxine-agents/swarm"
qfile="$qdir/merge-queue.txt"
lock="$qdir/merge.lock"         # the run lock: one process-one at a time, held for its whole run
qlock="$qdir/merge-queue.lock"  # the queue file's own lock: _mq_qlock

_mq_vsm() { # _mq_vsm <phase|mark> <card> <phase> [k=v...]
    [ -f "$_mq_dir/vsm.sh" ] || return 0
    # shellcheck source=/dev/null
    . "$_mq_dir/vsm.sh" 2>/dev/null || return 0
    local kind="$1"; shift
    if [ "$kind" = "phase" ]; then vsm_phase "$@" 2>/dev/null || true
    else vsm_mark "$@" 2>/dev/null || true; fi
    return 0
}

_mq_lane() { "$_mq_dir/swarm-lane.sh" "$@" >/dev/null 2>&1 || true; }

# _mq_progress <card> <pr> -- bring the PR body's progress block up to date. No PR number, no sync: the lookup that
# found none is not repeated here. Best-effort: output discarded, the caller's exit code unchanged.
_mq_progress() {
    [ -x "$_mq_dir/pr-progress.sh" ] || return 0
    [ -n "${2:-}" ] && [ "$2" != "0" ] || return 0
    MAXINE_AGENTS_PR_REPO="${mq_slug:-${MAXINE_AGENTS_PR_REPO:-}}" "$_mq_dir/pr-progress.sh" sync "$1" "$2" >/dev/null 2>&1 </dev/null || true
    return 0
}

# _mq_open_pr_number -- the open PR of the lane branch; empty when there is none or it cannot be read. The slug lookup
# and the list share one 10 s deadline, so a slow host costs one wait, not two.
_mq_open_pr_number() {
    local slug="$mq_slug" t0 left
    t0=$(date +%s)
    [ -n "$slug" ] || slug=$(MAXINE_AGENTS_PR_TIMEOUT=10 devloop_pr_rest_slug "$root" 2>/dev/null) || return 0
    left=$(( 10 - ($(date +%s) - t0) ))
    [ "$left" -ge 1 ] || return 0
    MAXINE_AGENTS_PR_TIMEOUT="$left" devloop_pr_rest_list "$slug" open "$branch" "" 1 .number 2>/dev/null </dev/null || true
}

# _mq_probe_committed -- probe the committed config ONCE, in this (parent) shell and directory, before the
# first merge-time knob read (risk.gate on the full path, merge.ciChecks on the ci-wait fast path). The memo is reset
# first (nothing inherited from the environment is served as a hit), then turned on, so every later
# devloop_committed_config read in this run is served by this one answer. A git that cannot answer for layer 2 or
# layer 3 (the committed defaults.json, when the plugin root is the checkout) sets $_mq_cfg_err: the caller HOLDS the
# PR (exit 16) rather than let a plain read fall back to the on-disk defaults.json -- the branch's own copy.
# The memo is keyed by $PWD: every committed read must run in this directory, never after a `cd` in this (parent)
# shell -- a `cd` belongs in a ( ) subshell, as every one below is.
_mq_cfg_probed=0; _mq_cfg_err=""
_mq_probe_committed() {
    [ "$_mq_cfg_probed" -eq 0 ] || return 0
    _mq_cfg_probed=1
    ! command -v devloop_committed_memo_reset >/dev/null 2>&1 || devloop_committed_memo_reset
    _DL_COMMITTED_MEMO=1
    _devloop_committed_json
    if [ $? -eq 2 ]; then
        _mq_cfg_err="the committed config could not be read (${DL_COMMITTED_ERR:-git did not answer})"
        return 0
    fi
    devloop_committed_defaults_check \
        || _mq_cfg_err="the committed defaults.json could not be read (${DL_COMMITTED_ERR:-git did not answer})"
    return 0
}
# _mq_qlock -- the one lock every writer of $qfile takes (add, the pop, the rewrite for a lane taken ahead), held for the
# read and rewrite of that small file only: no git, gh, include scan or gate runs under it. Order: the run lock first, then
# this one; add takes only this one, so it never waits on a run. The lock is a link whose text is "<pid>.<epoch>": it names
# its holder from the moment it exists. rc 1 when it is not free within 10 s. A lock over 5 s old whose holder is dead is
# removed under a claim (a folder) named after that holder, and only while it still names it, so of two processes that saw
# the same dead holder the later one cannot remove the lock the other has taken since. A claim over 30 s old was abandoned.
mq_qid=""; mq_qclaim=""
_mq_qlock() {
    local end=$((SECONDS + 10)) id p t
    until mq_qid="$$.$(date -u +%s)"; ln -sn "$mq_qid" "$qlock" 2>/dev/null; do
        [ "$SECONDS" -lt "$end" ] || return 1
        id=$(readlink "$qlock" 2>/dev/null); p=${id%%.*}; t=${id#*.}
        # digits only before any arithmetic or kill, as for the run lock
        case "$p" in (''|*[!0-9]*|0?*) p="" ;; esac
        case "$t" in (''|*[!0-9]*|0?*) t="" ;; esac
        if [ -n "$p" ] && [ -n "$t" ] && [ $(( $(date -u +%s) - t )) -gt 5 ] && ! kill -0 "$p" 2>/dev/null; then
            if mkdir "$qlock.$id" 2>/dev/null; then
                mq_qclaim="$qlock.$id"
                [ "$(readlink "$qlock" 2>/dev/null)" != "$id" ] || rm -f "$qlock"
                rmdir "$mq_qclaim" 2>/dev/null; mq_qclaim=""
                continue
            fi
            t=$(stat -c %Y "$qlock.$id" 2>/dev/null || stat -f %m "$qlock.$id" 2>/dev/null)
            case "$t" in (''|*[!0-9]*) ;; (*) [ $(( $(date -u +%s) - t )) -le 30 ] || rmdir "$qlock.$id" 2>/dev/null ;; esac
        fi
        sleep 0.1
    done
}
# removes the lock, and a steal's claim, only when it is this process's own, so every exit path may call it
_mq_qunlock() {
    [ -z "$mq_qclaim" ] || rmdir "$mq_qclaim" 2>/dev/null
    [ -z "$mq_qid" ] || [ "$(readlink "$qlock" 2>/dev/null)" != "$mq_qid" ] || rm -f "$qlock"
    return 0
}
# Remove the integration worktree if this run made one ($wt is empty on the
# ci-wait fast path, which never creates it). Always rc 0.
_mq_rm_wt() { [ -n "${wt:-}" ] && git -C "$root" worktree remove --force "$wt" >/dev/null 2>&1; return 0; }
# _mq_carry_stamp -- give the rebuilt head the review stamp of the branch tip it was built from, when it has none of its own.
# Best effort: the merge checks judge what is there.
_mq_carry_stamp() {
    if [ "$mq_head" != "$branch_sha" ] && ! "$_mq_dir/review-stamp.sh" show --head "$mq_head" >/dev/null 2>&1 \
        && "$_mq_dir/review-stamp.sh" show --head "$branch_sha" >/dev/null 2>&1; then
        (cd "$gh_cwd" && "$_mq_dir/review-stamp.sh" amend --rebased --from "$branch_sha" --head "$mq_head" --base "$base") >/dev/null 2>&1 || true
    fi
}
# _mq_gated_on -- rc 0 when merge.gatedRef reads true in the committed config and the card id can name a ref. Called
# only after _mq_probe_committed, and never past a committed config git could not read.
_mq_gated_on() {
    [ -z "$_mq_cfg_err" ] || return 1
    case "$card" in (''|-*|*[!A-Za-z0-9_-]*) return 1 ;; esac
    [ "$(devloop_committed_config merge.gatedRef false)" = true ]
}

# _mq_ask <branch|-> -- claim-card.sh guard once more, about the card and, with <branch>, about its head on the remote. The
# holder at the add counts as this session, since any session may drain the lane. Goes on with that head in mq_tip (empty:
# none, or no remote at all), or ends the run: 19 and rework, not queued, so that a lane built on this head is
# rebuilt without it; 14 and queued when it cannot be read.
_mq_ask() {
    local rc=0 held="" out why way
    [ ! -f "$qdir/held-$card" ] || held=$(cat "$qdir/held-$card" 2>/dev/null)
    out=$(cd "$root" && "$_mq_dir/claim-card.sh" guard "$card" "$1" --facts "--held-by=$held" "--remote=$mq_push" 2>&1) || rc=$?
    mq_tip=$(printf '%s\n' "$out" | sed -n 's/^head=//p')
    [ "$rc" -ne 0 ] || return 0
    _mq_rm_wt
    why=$(printf '%s\n' "$out" | awk '/^claim-card: .* -- stopped/ { sub(/^claim-card: /, ""); sub(/ -- stopped.*/, ""); printf "%s%s", s, $0; s = "; " }')
    if [ "$rc" -ne 19 ]; then
        why="the claim cannot be read (${why:-claim-card.sh guard $card says why})"
        _mq_lane set "$card" state=queued ${pr:+"pr=$pr"} "progress=merge deferred: $why"
        echo "merge-deferred $card $branch -- $why"
        exit 14
    fi
    case "$why" in
        (*" is held by another session: "*)
            [ ! -f "$qdir/held-$card" ] || why="the claim changed hands since the add: $why"
            way="leave it to that session, or re-add with --adopt" ;;
        (*) way="to keep that commit, fetch it, bring it into the local $branch and re-add; a re-add with --adopt replaces it by the local branch" ;;
    esac
    _mq_lane set "$card" state=rework ${pr:+"pr=$pr"} "progress=merge refused: $why"
    echo "merge-refused $card $branch -- $why ($way)"
    exit 19
}

# --- speculation (merge.speculationDepth) ------------------------------------
# A lane may be built on the pushed head of a lane waiting on CI instead of on the default branch. The queue's record
# $qdir/spec-<card> lists the lanes that head carries, bottom first, then the lane itself: "<card><TAB><head>" a line.
_mq_spec_file() { printf '%s/spec-%s' "$qdir" "$1"; }
_mq_jf() { printf '%s' "$1" | LC_ALL=C sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p"; }   # one string field of a journal line
# _mq_tip_same <journal line> -- rc 0 when the lane's branch is still at the tip its recorded head was built from, or at
# that head itself. A tip that moved since (rework) is rebuilt on the lane's next turn: nothing is built on its old head
_mq_tip_same() {
    local t
    t=$(git -C "$root" rev-parse --verify -q "refs/heads/$(_mq_jf "$1" branch)^{commit}" 2>/dev/null) || return 1
    [ "$t" = "$(_mq_jf "$1" src)" ] || [ "$t" = "$(_mq_jf "$1" head)" ] # GUARD:mqtiphead
}
# _mq_lane_waits <card> <head> -- rc 0 when the lane still waits on CI with exactly that pushed head on the current
# default branch: state ci-wait, or queued (a re-add keeps the recorded head, after rework too, so the tip is compared as
# well), recorded head <head>, recorded base the base tip or <head> contained in the base
_mq_lane_waits() {
    local j
    j=$("$_mq_dir/swarm-lane.sh" get "$1" 2>/dev/null </dev/null) || return 1
    case "$(_mq_jf "$j" state)" in (ci-wait|queued) ;; (*) return 1 ;; esac
    [ "$(_mq_jf "$j" head)" = "$2" ] || return 1
    _mq_tip_same "$j" || return 1 # GUARD:mqwaittip
    [ "$(_mq_jf "$j" base)" = "$base_tip" ] || (cd "$root" && devloop_contained_head "$base" "$2")
}
# _mq_spec_state <card> <head> -- what the lanes under <head> stand on: none (no record names it: built on the default
# branch), merged (the default branch holds each one's head: merging it changes nothing), waiting (each one not yet held
# still waits validly), broken (anything else, a record naming another head included)
_mq_spec_state() {
    local f n i c h st=merged
    f=$(_mq_spec_file "$1")
    [ -s "$f" ] || { echo none; return 0; }
    [ "$(tail -1 "$f")" = "$1	$2" ] || { echo broken; return 0; }
    n=$(grep -c . "$f"); i=0
    while IFS='	' read -r c h; do
        i=$((i + 1)); [ "$i" -lt "$n" ] || break
        if (cd "$root" && devloop_contained_head "$h" "$base"); then continue; fi
        if _mq_lane_waits "$c" "$h"; then st=waiting; continue; fi
        echo broken; return 0
    done < "$f"
    echo "$st"
}
# _mq_spec_pick <depth> -- the lane to build on: a lane waiting on CI (ci-wait, or queued again with its head) other
# than this card, whose recorded base is the base tip and whose own chain is valid, so that the new head carries at most
# <depth> lanes; the longest chain first, then the most recently updated. Sets spec_card, spec_head and spec_chain (the
# record lines the new head carries); empty: none.
_mq_spec_pick() {
    local line c h ts chain n best_n=0 best_ts=""
    spec_card=""; spec_head=""; spec_chain=""
    [ "$1" -gt 0 ] || return 0
    while IFS= read -r line; do
        case "$(_mq_jf "$line" state)" in (ci-wait|queued) ;; (*) continue ;; esac
        c=$(_mq_jf "$line" card); h=$(_mq_jf "$line" head); ts=$(_mq_jf "$line" updated_ts)
        [ -n "$c" ] && [ "$c" != "$card" ] && [ "$(_mq_jf "$line" base)" = "$base_tip" ] || continue
        case "$h" in (''|*[!0-9a-f]*) continue ;; esac
        _mq_tip_same "$line" || continue # GUARD:mqpicktip
        git -C "$root" cat-file -e "$h^{commit}" 2>/dev/null || continue
        case "$(_mq_spec_state "$c" "$h")" in
            (none) chain="$c	$h" ;;
            (waiting) chain=$(cat "$(_mq_spec_file "$c")") || continue ;;
            (*) continue ;;
        esac
        n=$(printf '%s\n' "$chain" | grep -c .)
        [ "$n" -le "$1" ] || continue
        if [ "$n" -gt "$best_n" ] || { [ "$n" -eq "$best_n" ] && [[ ! "$ts" < "$best_ts" ]]; }; then
            best_n=$n; best_ts=$ts; spec_card=$c; spec_head=$h; spec_chain=$chain
        fi
    done <<MQSPEC
$("$_mq_dir/swarm-lane.sh" list 2>/dev/null)
MQSPEC
}

# _mq_push_remote -- sets mq_push for $branch (the default remote, else branch.<lane>.pushRemote, remote.pushDefault); a name that
# starts with "-" is never handed to git (it would read as an option): exit 14, the lane held (an add leaves it as it was). Called
# again for a lane taken ahead.
_mq_push_remote() {
    mq_push="$mq_rmt"
    if [ "$mq_rmt" != "origin" ]; then
        mq_push=$(git -C "$root" config --get "branch.$branch.pushRemote" 2>/dev/null) || mq_push=""
        [ -n "$mq_push" ] || mq_push=$(git -C "$root" config --get remote.pushDefault 2>/dev/null) || mq_push=""
        [ -n "$mq_push" ] || mq_push="$mq_rmt"
    fi
    case "$mq_push" in
        (-*) if [ "$cmd" = add ]; then echo "merge-queue: the lane's push remote starts with '-' -- $card was NOT added" >&2; exit 14; fi
            echo "merge-queue: the lane's push remote starts with '-' -- lane held" >&2; _mq_lane set "$card" state=queued; exit 14 ;;
    esac
}
# _mq_wset <sha> <out> <label> -- <out> lists the files <sha> changes against the base tip, plus (one level) every quoted
# include of its C-family sources that exists in <sha>'s tree, resolved beside the including file first, then at the root.
# A source over 1 MiB, one git cannot read, or more than 2000 changed files leaves the plain file set and prints one line.
_mq_norm() { printf '%s\n' "$1" | awk -F/ '{ n = 0; for (i = 1; i <= NF; i++) { if ($i == "" || $i == ".") continue; if ($i == "..") { if (n == 0) { print ""; exit } n--; continue } p[++n] = $i } s = ""; for (i = 1; i <= n; i++) s = s (i > 1 ? "/" : "") p[i]; print s }'; }
_mq_wset() {
    local f d inc cand n src why=""
    rm -f "$2.plain"
    if ! git -C "$root" -c core.quotePath=false diff --no-renames --name-only "$base_tip...$1" > "$2" 2>/dev/null </dev/null; then
        : > "$2"
        echo "merge-queue: $3: include graph unreadable (its changed files cannot be listed) -- treated as overlapping"
        return 1
    fi
    n=$(grep -c . "$2")
    if [ "$n" -gt 2000 ]; then
        why="$n changed files"
    else
        cp "$2" "$2.plain"
        while IFS= read -r f; do
            case "$f" in (*.c|*.h|*.cc|*.cpp|*.hpp|*.m|*.mm) ;; (*) continue ;; esac
            [ "$SECONDS" -lt "$_mq_ord_end" ] || return 2
            git -C "$root" cat-file -e "$1:$f" 2>/dev/null </dev/null || continue
            n=$(git -C "$root" cat-file -s "$1:$f" 2>/dev/null </dev/null || echo 9999999)
            [ "$n" -le 1048576 ] || { why="$f is over 1 MiB"; break; }
            src=$(git -C "$root" show "$1:$f" 2>/dev/null </dev/null) || { why="cannot read $f"; break; }
            d=""; case "$f" in (*/*) d="${f%/*}/" ;; esac
            while IFS= read -r inc; do
                [ "$SECONDS" -lt "$_mq_ord_end" ] || return 2
                [ -n "$inc" ] || continue
                for cand in "$d$inc" "$inc"; do
                    cand=$(_mq_norm "$cand"); [ -n "$cand" ] || continue
                    if git -C "$root" cat-file -e "$1:$cand" 2>/dev/null </dev/null; then printf '%s\n' "$cand" >> "$2"; break; fi
                done
            done <<MQINC
$(printf '%s\n' "$src" | sed -En 's/^[[:space:]]*#[[:space:]]*(include|import)[[:space:]]*"([^"]*)".*/\2/p' | LC_ALL=C sort -u)
MQINC
        done < "$2.plain"
    fi
    if [ -n "$why" ]; then
        if [ -f "$2.plain" ]; then cp "$2.plain" "$2"; fi
        echo "merge-queue: $3: include graph unreadable ($why) -- comparing plain file sets"
    fi
    LC_ALL=C sort -u "$2" > "$2.s" && mv "$2.s" "$2"
    return 0
}
# _mq_prefer_disjoint -- with a lane to build on (spec_card, spec_head, spec_chain), the first of the popped head and the
# first nine queued lanes, in queue order, whose widened set does not overlap that lane's takes the head's place; the
# popped one goes back in front of the queue. None disjoint (or the head itself is): nothing changes. Ordering only.
_mq_prefer_disjoint() {
    local c b s pc pb ps="" first=1 rc ln cn budget=10000
    [ -s "$qfile" ] || return 0
    case "${MAXINE_AGENTS_MQ_ORDER_SECONDS:-}" in (''|*[!0-9]*) _mq_ord_end=$((SECONDS + 30)) ;; (*) _mq_ord_end=$((SECONDS + MAXINE_AGENTS_MQ_ORDER_SECONDS)) ;; esac
    # global: the EXIT trap removes it when the run is stopped in here
    mq_sd=$(mktemp -d "${TMPDIR:-/tmp}/mq-wset.XXXXXX" 2>/dev/null) || return 0
    { printf '%s\n' "$head_line"; head -9 "$qfile"; } > "$mq_sd/cands"
    rc=0; _mq_wset "$spec_head" "$mq_sd/lane" "$spec_card" || rc=$?
    if [ "$rc" -eq 2 ]; then echo "merge-queue: ordering stopped at $spec_card: past its deadline -- keeping the head"; fi
    [ "$rc" -eq 0 ] || { rm -rf "${mq_sd:?}"; return 0; }
    ln=$(grep -c . "$mq_sd/lane")
    while IFS='	' read -r c b; do
        [ -n "$c" ] && [ -n "$b" ] || continue
        if [ "$SECONDS" -ge "$_mq_ord_end" ]; then echo "merge-queue: ordering stopped at $c: past its deadline -- keeping the head"; ps=""; break; fi
        if [ "$c" = "$spec_card" ] || printf '%s\n' "$spec_chain" | cut -f1 | grep -qx "$c"; then first=0; continue; fi
        if [ "$first" -eq 1 ]; then s=$branch_sha; else
            s=$(git -C "$root" rev-parse --verify -q "refs/heads/$b^{commit}" 2>/dev/null) || continue
            # a lane whose recorded source is still its tip belongs to the cheap re-entry, never to a rebuild; one whose tip
            # moved since (reworked, re-added) cannot take that and is a candidate like any other
            [ "$(_mq_jf "$("$_mq_dir/swarm-lane.sh" get "$c" 2>/dev/null </dev/null)" src)" != "$s" ] || continue
        fi
        rc=0; _mq_wset "$s" "$mq_sd/cand" "$c" || rc=$?
        if [ "$rc" -eq 2 ]; then echo "merge-queue: ordering stopped at $c: past its deadline -- keeping the head"; ps=""; break; fi
        if [ "$rc" -ne 0 ]; then first=0; continue; fi
        cn=$(grep -c . "$mq_sd/cand")
        if [ $((ln * cn)) -gt "$budget" ]; then
            echo "merge-queue: ordering stopped at $c: its file list is too long to compare within the budget of 10000 pairs -- keeping the head"
            ps=""; break
        fi
        budget=$((budget - ln * cn))
        rc=0; (cd "$root" && "$_mq_dir/swarm-touchset.sh" overlap "$mq_sd/lane" "$mq_sd/cand") >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            [ "$first" -eq 1 ] || { pc=$c; pb=$b; ps=$s; }
            break
        fi
        first=0
    done < "$mq_sd/cands"
    rm -rf "${mq_sd:?}"
    [ -n "$ps" ] || return 0
    # merging before it leaves the file, and named before anything else runs: a run stopped here shows the lane it took
    _mq_lane set "$pc" state=merging
    _mq_qlock || { echo "merge-queue: ordering: $qlock was not free within 10s -- keeping the head"; _mq_lane set "$pc" state=queued; return 0; } # GUARD:mqlockswap
    rc=0
    # the head's own card is left out too: it may have been added again since the pop
    { printf '%s\n' "$head_line"; awk -F'\t' -v c="$pc" -v h="$card" '$1 != c && $1 != h' "$qfile"; } > "$qfile.new" && mv "$qfile.new" "$qfile" || rc=1
    [ "$rc" -ne 0 ] || echo "merge-queue: $pc taken ahead of $card: its files do not overlap $spec_card's, which is waiting on CI"
    _mq_qunlock # GUARD:mqunlockswap
    [ "$rc" -eq 0 ] || { _mq_lane set "$pc" state=queued; return 0; }
    _mq_lane set "$card" state=queued
    card=$pc; branch=$pb; branch_sha=$ps
    _mq_lane set "$card" state=merging src=- base=-
    wt="$root/$wt_root/mq-$card"; gh_cwd="$wt"
    _mq_push_remote
}

cmd="${1:-}"
case "$cmd" in
add)
    shift
    card=""; branch=""; mq_adopt=""; mq_requeue=0; mq_held=""
    for mq_a in "$@"; do
        case "$mq_a" in
            (--adopt) mq_adopt=$mq_a ;;
            (--requeue) mq_requeue=1 ;;
            (*) if [ -z "$card" ]; then card=$mq_a; elif [ -z "$branch" ]; then branch=$mq_a; fi ;;
        esac
    done
    [ -n "$card" ] && [ -n "$branch" ] || die "add requires <card> <branch>"
    # the card id names the queue's worktree path, so it is one plain path segment
    case "$card" in (-*|*[!A-Za-z0-9_-]*) die "add: <card> must be letters, digits, - and _ only, not starting with -" ;; esac
    mkdir -p "$qdir" 2>/dev/null && [ -w "$qdir" ] || die "cannot create or write $qdir"
    # asked before the lock, which no read of the remote may hold. A lane the drain puts back (--requeue) is not asked
    # about: process-one asks about the claim and the branch before it pushes and about the claim before it merges, and a
    # remote that is away for a moment must not drop the lane
    if [ "$mq_requeue" -eq 0 ]; then
        mq_rc=0
        mq_rmt=$(cd "$root" && devloop_default_remote); _mq_push_remote
        mq_held=$(cd "$root" && "$_mq_dir/claim-card.sh" guard "$card" "$branch" --facts "--remote=$mq_push" ${mq_adopt:+"$mq_adopt"}) || mq_rc=$?
        mq_held=$(printf '%s\n' "$mq_held" | sed -n 's/^holder=//p')
        if [ "$mq_rc" -ne 0 ]; then
            echo "merge-queue: $card was NOT added"
            [ "$mq_rc" -eq 19 ] || mq_rc=14
            exit "$mq_rc"
        fi
    fi
    trap _mq_qunlock EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    _mq_qlock || { echo "merge-queue: locked -- $qlock was not free within 10s; $card was NOT added, nothing changed: add it again"; exit 13; } # GUARD:mqlockadd
    touch "$qfile"
    # who held the card at the add: the queue belongs to the clone, so the session that merges the lane may be another
    if [ "$mq_requeue" -eq 0 ]; then
        printf '%s\n' "$mq_held" 2>/dev/null > "$qdir/held-$card" || die "cannot write $qdir/held-$card"
    fi
    if awk -F'\t' -v c="$card" '$1 == c { found = 1 } END { exit !found }' "$qfile" 2>/dev/null; then
        echo "merge-queue: $card already queued"
        exit 0
    fi
    printf '%s\t%s\n' "$card" "$branch" >> "$qfile" 2>/dev/null || die "cannot write $qfile"
    _mq_qunlock
    _mq_lane set "$card" state=queued "branch=$branch"
    _mq_vsm phase "$card" merge_queued "branch=$branch" "via=merge-queue"
    echo "queued $card ($branch) -- position $(grep -c . "$qfile")"
    ;;
status)
    if [ -s "$qfile" ]; then
        echo "queue (head first):"
        sed 's/^/  /' "$qfile"
    else
        echo "queue empty"
    fi
    if [ -d "$lock" ]; then
        echo "lock: held (pid $(cat "$lock/pid" 2>/dev/null || echo '?') since $(cat "$lock/ts" 2>/dev/null || echo '?'))"
    else
        echo "lock: free"
    fi
    exit 0
    ;;
process-one)
    # a drain's run: its pid is its own process group (the box's command), which the drain signals to stop it whole
    [ "${2:-}" != --pid-file ] || [ -z "${3:-}" ] || printf '%s\n' "$$" > "$3" 2>/dev/null
    [ -s "$qfile" ] || { echo "merge-queue: empty"; exit 12; }

    # --- lock (mkdir mutex; steal only proven-stale) -----------------------
    # `mkdir "$lock"` is the atomic
    # mutex-acquire, but the pid/ts writes below it are two SEPARATE
    # syscalls after that mkdir returns -- an init window. A naive reader
    # that finds the lock dir already existing but its `ts` file not yet
    # written would fall back to `holder_ts=0`, compute `age` as ~epoch
    # (always > 1800), see no readable `pid` either (so `alive=0`), and
    # conclude "stale" -- stealing a mutex a live, just-arrived holder has
    # not finished initializing yet, letting two `process-one` runs proceed
    # concurrently. Fix (smaller diff than staging pid/ts in a temp dir and
    # `mv`-ing it into place, which needs care of its own: a plain `mv` onto
    # an EXISTING directory nests inside it rather than failing, so making
    # that route safe would cost more lines than it saves): treat a missing
    # pid OR ts as proof of nothing -- NEVER stealable, full stop. A missing
    # field means either "mkdir just won, the writes haven't landed" (the
    # window this closes) or "the holder crashed between mkdir and its
    # writes" (an accepted tradeoff: that lock no longer self-heals via the
    # age check and needs a manual `rm -rf` of $lock -- deliberately safer
    # than the alternative of occasionally stealing a live holder's mutex).
    if ! mkdir "$lock" 2>/dev/null; then
        holder_pid=$(cat "$lock/pid" 2>/dev/null || echo "")
        holder_ts=$(cat "$lock/ts" 2>/dev/null || echo "")
        # pid/ts are digit-checked BEFORE any arithmetic or kill. Bash evaluates array
        # subscripts inside $(( )), so a ts of a[$(cmd)] would RUN cmd, and a leading zero (09) aborts
        # as invalid octal; a pid that is not plain digits (abc, -1) must never reach kill -0. Anything
        # that is not plain decimal reads as a lock still being set up: never stealable, exit 13.
        case "$holder_pid" in ''|*[!0-9]*|0?*) holder_pid="" ;; esac
        case "$holder_ts" in ''|*[!0-9]*|0?*) holder_ts="" ;; esac
        if [ -z "$holder_pid" ] || [ -z "$holder_ts" ]; then
            echo "merge-queue: locked (holder mid-init, pid/ts not yet written)"
            exit 13
        fi
        now=$(date -u +%s)
        age=$(( now - holder_ts ))
        alive=1
        kill -0 "$holder_pid" 2>/dev/null || alive=0
        if [ "$age" -gt 1800 ] && [ "$alive" -eq 0 ]; then
            echo "merge-queue: stealing a stale lock (holder pid ${holder_pid:-?} dead, ${age}s old)" >&2
            rm -rf "$lock"
            mkdir "$lock" 2>/dev/null || { echo "merge-queue: lock contention"; exit 13; }
        else
            echo "merge-queue: locked (live holder pid ${holder_pid:-?})"
            exit 13
        fi
    fi
    printf '%s\n' "$$" > "$lock/pid"
    date -u +%s > "$lock/ts"
    # every way out, a signal included, removes this run's integration worktree, the ordering's scratch folder and the
    # locks; $wt and $mq_sd start empty so an inherited value can never name what to remove, $pr so that none is recorded
    wt=""; mq_sd=""; pr=""
    trap '_mq_qunlock; [ -z "$mq_sd" ] || rm -rf "$mq_sd"; _mq_rm_wt; rm -rf "$lock"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    _mq_qlock || { echo "merge-queue: locked -- $qlock was not free within 10s -- nothing taken"; exit 13; } # GUARD:mqlockpop
    head_line=$(head -1 "$qfile")
    sed 1d "$qfile" > "$qfile.new" && mv "$qfile.new" "$qfile"
    _mq_qunlock
    card=$(printf '%s' "$head_line" | cut -f1)
    branch=$(printf '%s' "$head_line" | cut -f2)
    [ -n "$card" ] && [ -n "$branch" ] || { echo "merge-queue: malformed head entry dropped"; exit 12; }

    # the full ref here and wherever the lane's branch is read: git takes the short name for a tag of that name first
    branch_sha=$(git -C "$root" rev-parse --verify -q "refs/heads/$branch" 2>/dev/null) \
        || { echo "merge-queue: branch '$branch' does not resolve -- entry dropped"; _mq_lane set "$card" state=failed; exit 14; }

    # the default branch the guard classifies against, as an exact full ref: origin/HEAD's
    # target, else refs/remotes/origin/main, else (no remote at all) refs/heads/main -- never a local
    # branch or tag that is only named "origin/main"
    # rc 1 (positively none) keeps the "main" guess; rc 2 (git or the remote could not answer, or remotes exist
    # but none is origin and none is chosen) holds the lane -- exit 14, lane queued, re-add once the default branch resolves -- never a guess
    mq_def=""; mq_rc=0; mq_pwd=$PWD
    cd "$root" || { _mq_lane set "$card" state=queued; exit 14; }
    _devloop_default_base_resolve || mq_rc=$?
    cd "$mq_pwd" || true
    if [ "$mq_rc" -eq 2 ]; then
        echo "merge-queue: cannot resolve the default branch (${DL_DEFAULT_BASE_ERR:-git did not answer}) -- lane held, re-add once it resolves" >&2
        _mq_lane set "$card" state=queued; exit 14
    fi
    # the default branch's remote -- origin, or the one non-origin remote the lookup chose (git clone -o upstream)
    mq_rmt="${DL_DEFAULT_REMOTE:-origin}"
    mq_def="${DL_DEFAULT_BASE#"$mq_rmt"/}"; [ -n "$mq_def" ] || mq_def=main
    git -C "$root" fetch -q -- "$mq_rmt" "+refs/heads/$mq_def:refs/remotes/$mq_rmt/$mq_def" 2>/dev/null || true
    # the lane's push remote: with origin as the default remote, origin; otherwise (e.g. a
    # git clone -o upstream) branch.<lane>.pushRemote, else remote.pushDefault, else the default branch's remote.
    # A name that starts with "-" is never handed to git (it would read as an option)
    _mq_push_remote
    base=$(cd "$root" && devloop_default_base_ref)
    if [ -z "$base" ]; then
        echo "merge-queue: no default-branch ref resolves (set one: git remote set-head $mq_rmt -a) -- entry dropped"
        _mq_lane set "$card" state=failed; exit 14
    fi
    base_tip=$(git -C "$root" rev-parse "$base" 2>/dev/null || echo "")

    # --- cheap re-entry for a ci-wait lane ----------------------------------
    # exit 17 records the exact trio it proved: the local tip it took (src),
    # the rebased head it pushed and opened the PR on (head), and the base
    # it rebased onto (base). When all three are unchanged on re-add, the PR
    # head IS the tree the gate proved green: rebase, gate, push, PR lookup
    # and receipt would only repeat themselves (and re-post the receipt), so
    # the run goes straight to the checks read. Anything moved -- a new
    # commit on the lane, a new origin/main the recorded head is not
    # contained in (lib/doc-only.sh devloop_contained_head), a lost PR
    # number -- takes the full path. This is what makes
    # merge.ciTimeoutMinutes=0 (the default: look once, exit 17, come back
    # next pass) cost nothing per pass.
    # The signal is the trio itself, not the lane state: `add` already moved
    # the lane to queued before this runs. Only exit 17 writes a hex src and
    # base; the full path overwrites them with "-" the moment it starts, so
    # a stale trio from an earlier hold can never match a later run. head
    # stays: the head the queue last pushed, by which claim-card.sh guard
    # knows the one on the remote as this clone's own.
    fast=0; fast_pr=""; fast_head=""; fast_tier=""; fast_why="head and base unchanged"
    lane_json=$("$_mq_dir/swarm-lane.sh" get "$card" 2>/dev/null || echo "")
    l_src=$(printf '%s' "$lane_json" | LC_ALL=C sed -n 's/.*"src":"\([0-9a-f]*\)".*/\1/p')
    l_head=$(printf '%s' "$lane_json" | LC_ALL=C sed -n 's/.*"head":"\([0-9a-f]*\)".*/\1/p')
    l_base=$(printf '%s' "$lane_json" | LC_ALL=C sed -n 's/.*"base":"\([0-9a-f]*\)".*/\1/p')
    l_pr=$(printf '%s' "$lane_json" | LC_ALL=C sed -n 's/.*"pr":\([0-9]*\).*/\1/p')
    l_tier=$(printf '%s' "$lane_json" | LC_ALL=C sed -n 's/.*"tier":"\([LMH]\)".*/\1/p')
    if [ -n "$l_src" ] && [ -n "$l_head" ] && [ -n "$l_base" ] && [ -n "$l_pr" ] && [ "$l_pr" != "0" ]; then
        git -C "$root" fetch -q -- "$mq_push" "$branch" 2>/dev/null || true
        remote_tip=$(git -C "$root" rev-parse --verify -q "refs/remotes/$mq_push/$branch" 2>/dev/null || echo "")   # full ref
        if [ "$l_src" = "$branch_sha" ] && [ "$l_head" = "$remote_tip" ] \
            && { [ "$l_base" = "$base_tip" ] || (cd "$root" && devloop_contained_head "$base" "$l_head"); }; then
            fast=1; fast_pr="$l_pr"; fast_head="$l_head"; fast_tier="$l_tier"
            [ "$l_base" = "$base_tip" ] || fast_why="head unchanged and contained in the moved base"
        fi
    fi
    # a head built on lanes of which one is neither held by the default branch nor still waiting validly carries commits
    # that may never merge: rebuilt from the lane's own tip
    if [ "$fast" -eq 1 ] && [ "$(_mq_spec_state "$card" "$l_head")" = broken ]; then
        fast=0
        echo "merge-queue: $card was built on a lane that has neither merged nor still waits on CI -- rebuilding it from its own tip" >&2
    fi

    wt=""                       # empty on the fast path: nothing to remove
    gh_cwd="$root"              # where gh runs; the integration worktree on the full path
    mq_head="$fast_head"; risk_tier="$fast_tier"; risk_merge=auto; risk_reasons=""; risk_gate=""
    if [ "$fast" -eq 1 ]; then
        _mq_lane set "$card" state=merging
    else
        _mq_lane set "$card" state=merging src=- base=-
    fi
    if [ "$fast" -eq 0 ]; then
    wt_root=$(devloop_config worktree.root ".claude/worktrees")
    wt="$root/$wt_root/mq-$card"
    gh_cwd="$wt"

    # --- create the integration worktree, DETACHED at the branch's tip ----
    # never `git worktree add "$wt" "$branch"` -- that is a second
    # checkout of the branch NAME and git refuses it outright whenever the
    # branch is already checked out elsewhere (e.g. the FINISHED
    # implementer's own, still-locked, lane worktree). `--detach` at the
    # already-resolved tip sha sidesteps that entirely: it is not "checking
    # out" the branch at all, so a lane's own worktree may keep the branch
    # checked out untouched, and unrelated to it, throughout.
    base_tip=$(git -C "$root" rev-parse "$base" 2>/dev/null || echo "")
    # with a lane to build on, the lane that does not overlap it goes first (_mq_prefer_disjoint); the default is the head
    if command -v gh >/dev/null 2>&1; then
        _mq_spec_pick 2
        if [ -n "$spec_head" ]; then  # GUARD:mqlane
            _mq_probe_committed
            spec_depth=0
            [ -n "$_mq_cfg_err" ] || spec_depth=$(devloop_mq_ci_knob "$(devloop_committed_config merge.speculationDepth 1)" 1 2 0)
            [ "$spec_depth" -ge 2 ] || _mq_spec_pick "$spec_depth"
            [ -z "$spec_head" ] || _mq_prefer_disjoint  # GUARD:mqprefer
        fi
    fi
    mb=$(git -C "$root" merge-base "$base" "refs/heads/$branch" 2>/dev/null || echo "")
    # --- speculation: build on the newest lane waiting on CI (merge.speculationDepth) ----------------------------
    # the lane is rebased onto that lane's pushed head instead of the default branch, so when the lanes under it
    # squash-merge its head already holds the default branch (devloop_contained_head): no second rebase, gate or CI
    # run. A conflict there, a red gate there twice, or a verdict that would hold it for a person rebuilds it on the
    # default branch in this same run (the loop below); it is never merged while a lane under it is not held.
    # The knob is read (and the committed config probed) only when a lane to build on exists at the maximum depth, so a
    # pass with none reads no knob before merge-gate.sh, as before.
    # The lane's record is set aside, not deleted: until a new head is pushed the PR may still be at the head it names,
    # and the merge guard reads every spec-* record. The set-aside records go once a push lands.
    spec_rec=$(_mq_spec_file "$card")
    if [ -e "$spec_rec" ] && ! mv -f "$spec_rec" "$spec_rec.prev.$(date -u +%s).$$" 2>/dev/null; then
        _mq_lane set "$card" state=queued
        echo "merge-queue: cannot set aside what $card was built on ($spec_rec) -- lane held, re-add"
        exit 14
    fi
    spec_card=""; spec_head=""; spec_chain=""
    if command -v gh >/dev/null 2>&1; then
        _mq_spec_pick 2
        if [ -n "$spec_head" ]; then
            _mq_probe_committed
            spec_depth=0
            [ -n "$_mq_cfg_err" ] || spec_depth=$(devloop_mq_ci_knob "$(devloop_committed_config merge.speculationDepth 1)" 1 2 0)
            [ "$spec_depth" -ge 2 ] || _mq_spec_pick "$spec_depth"
        fi
    fi
    while :; do
    _mq_rm_wt
    git -C "$root" worktree add --detach "$wt" "$branch_sha" >/dev/null 2>&1 \
        || { echo "merge-queue: cannot create the integration worktree"; _mq_lane set "$card" state=queued; exit 14; }
    wts_mark "$wt" || true      # the sweep reclaims a marked worktree a SIGKILL left behind

    # --- rebase in that dedicated worktree, if behind -----------------------
    # a lane whose tip is contained in the base (merging the base changes nothing) is not behind: no rebase, and the
    # gate (a stamp for this exact head is reused) and the push (the remote tip is unchanged) follow as for a current lane
    if [ -n "$spec_head" ]; then
        _mq_vsm mark "$card" rebase "via=merge-queue" "on=$spec_card"
        _mq_lane set "$card" "queued_tip=$branch_sha"
        if ! git -C "$wt" rebase "$spec_head" >/dev/null 2>&1; then
            git -C "$wt" rebase --abort >/dev/null 2>&1 || true
            echo "merge-queue: $card does not rebase cleanly onto $spec_card's head -- building it on the default branch" >&2
            spec_head=""; continue
        fi
    elif [ -n "$mb" ] && [ "$mb" != "$base_tip" ] && ! (cd "$root" && devloop_contained_head "$base" "$branch_sha"); then
        _mq_vsm mark "$card" rebase "via=merge-queue"
        _mq_lane set "$card" "queued_tip=$branch_sha"
        if ! git -C "$wt" rebase "$base" >/dev/null 2>&1; then
            files=$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ')
            git -C "$wt" rebase --abort >/dev/null 2>&1 || true
            _mq_rm_wt
            _mq_vsm mark "$card" conflict "via=merge-queue"
            _mq_lane set "$card" state=rework
            echo "conflict $card $branch $files"
            exit 10
        fi
    fi

    # --- the gate on the (possibly rebased) head, FOREGROUND ----------------
    # the merge-gate stamp for mq_head comes from scripts/merge-gate.sh
    # (the only writer): it runs gate.merge, else gate.test, from the committed
    # config in a fresh detached worktree at exactly mq_head. It is the
    # ONE full gate per head -- the queue does not also run gate.test in $wt
    # (the same suite twice on the same sha), and merge-gate.sh reuses a stamp for
    # exactly this head and committed config instead of running again. Red ->
    # rework, its output kept in a file the message names; unconfigured/usage -> queued.
    # A red gate on a speculative head runs once more there (a flake must not cost the lane), then the lane is rebuilt
    # on the default branch: a red there is the lane's own. The first red output is appended to the gate log either way.
    mq_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null || echo "$branch_sha")
    mq_gate_log="$qdir/gate-$(printf '%s' "$card" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_').log"
    _mq_vsm mark "$card" gate_start "via=merge-queue"
    mq_mg_out=$("$_mq_dir/merge-gate.sh" "$mq_head" 2>&1); mq_mg_rc=$?
    if [ "$mq_mg_rc" -ne 0 ] && [ "$mq_mg_rc" -ne 64 ] && [ -n "$spec_head" ]; then
        echo "merge-queue: the gate is red on $card's head built on $spec_card -- running it once more" >&2
        (umask 077; { printf 'merge-queue: red on %s built on %s, run once more:\n%s\n' "$mq_head" "$spec_card" "$mq_mg_out" >> "$mq_gate_log"; } 2>/dev/null) || true
        mq_mg_out=$("$_mq_dir/merge-gate.sh" "$mq_head" 2>&1); mq_mg_rc=$?
        if [ "$mq_mg_rc" -ne 0 ] && [ "$mq_mg_rc" -ne 64 ]; then
            echo "merge-queue: red again on $card's head built on $spec_card -- building it on the default branch" >&2
            spec_head=""; continue
        fi
    fi
    if [ "$mq_mg_rc" -ne 0 ]; then
        _mq_rm_wt
        if [ "$mq_mg_rc" -eq 64 ]; then
            _mq_lane set "$card" state=queued
            echo "merge-queue: merge-gate.sh could not run: $(printf '%s' "$mq_mg_out" | tail -1)" >&2
            exit 14
        fi
        _mq_vsm mark "$card" gate_fail "via=merge-queue"
        _mq_progress "$card" "$(_mq_open_pr_number)"
        _mq_lane set "$card" state=rework
        # owner-only (a failing suite's output can carry the environment); the braces make 2>/dev/null cover a
        # failing redirect too, so no shell error line leaks
        if (umask 077; { printf '%s\n' "$mq_mg_out" > "$mq_gate_log"; } 2>/dev/null); then
            echo "gate-failed $card $branch (merge-gate) -- output: $mq_gate_log"
        else
            echo "gate-failed $card $branch (merge-gate) -- output not saved; last line: $(printf '%s' "$mq_mg_out" | tail -1)"
        fi
        exit 11
    fi
    _mq_vsm mark "$card" ci_pass "via=merge-queue"

    # --- risk tier: computed on the rebased head ---------------------------
    # Classified here, once, so the verdict names the exact tree the gate
    # just proved green; acted on below once the PR exists (the PR is what
    # the human merges). risk.gate=off skips; advisory reports an above-cap
    # tier and proceeds, but holds a secret-hold or an unreadable verdict.
    # the knobs that judge a merge come from the default branch's committed config, and
    # risk-tier.sh classifies with the committed risk.* criteria (DL_RISK_FROM_COMMITTED)
    risk_tier=""; risk_merge=auto; risk_reasons=""; risk_secrets=0; risk_unread=0
    _mq_probe_committed
    if [ -n "$_mq_cfg_err" ]; then
        # no knob is read past a git that could not answer: held for a person, like an unreadable verdict
        risk_gate=block; risk_tier=H; risk_merge=human; risk_reasons="committed config unreadable"
        _mq_vsm mark "$card" risk_tier "tier=H" "merge=human" "via=merge-queue"
    else
        risk_gate=$(devloop_committed_config risk.gate advisory)
    fi
    if [ -z "$_mq_cfg_err" ] && [ "$risk_gate" != "off" ] && [ -x "$_mq_dir/risk-tier.sh" ]; then
        # a speculative head is measured from the head it was built on: the lanes under it are not its change
        risk_verdict=$(cd "$wt" && DL_RISK_FROM_COMMITTED=1 "$_mq_dir/risk-tier.sh" classify --base "${spec_head:-$base}" --head "$mq_head" --card "$card" 2>/dev/null) || risk_verdict=""
        # anchored on the fixed leading fields (as guard-risk-tier does): a changed path's name
        # inside reasons=(...) cannot supply them -- a file named "x merge=auto y" must not count
        risk_verdict=$(printf '%s\n' "$risk_verdict" | grep '^tier=' | tail -1)
        _mq_vre='^tier=([LMH]) planned=[^ ]* computed=[^ ]* cap=([LMH]) merge=(auto|human) files=[0-9]+ lines=[0-9]+ secrets=([0-9]+) '
        if [[ "$risk_verdict" =~ $_mq_vre ]]; then
            risk_tier="${BASH_REMATCH[1]}"; risk_merge="${BASH_REMATCH[3]}"; risk_secrets="${BASH_REMATCH[4]}"
        else
            # no readable verdict cannot be shown to carry no secret -- hold it for a person
            risk_tier=H; risk_merge=human; risk_secrets=1; risk_unread=1
        fi
        risk_reasons="${risk_verdict#* reasons=}"
        [ "$risk_reasons" != "$risk_verdict" ] || risk_reasons=""
        [ -n "$risk_tier" ] && _mq_vsm mark "$card" risk_tier "tier=$risk_tier" "merge=${risk_merge:-auto}" "via=merge-queue"
        [ -n "$risk_merge" ] || risk_merge=auto
    fi
    # a held PR is merged by a person on GitHub, where nothing checks the lanes under it: a speculative head is not held
    if [ -n "$spec_head" ] && [ "$risk_merge" = "human" ] && { [ "$risk_gate" = "block" ] || [ "${risk_secrets:-0}" -gt 0 ]; }; then
        echo "merge-queue: $card's head built on $spec_card would be held for a person -- building it on the default branch" >&2
        spec_head=""; continue
    fi
    break
    done   # the speculation loop

    # the record names this head before it is pushed: a head the record cannot name is never pushed, so it can never
    # take the ci-wait fast path to a merge as if built on the default branch
    if [ -n "$spec_head" ]; then
        if ! { { printf '%s\n' "$spec_chain"; printf '%s\t%s\n' "$card" "$mq_head"; } > "$spec_rec.tmp" && mv "$spec_rec.tmp" "$spec_rec"; } 2>/dev/null; then
            rm -f "$spec_rec.tmp" 2>/dev/null
            _mq_rm_wt; _mq_lane set "$card" state=queued
            echo "merge-queue: cannot record what $card was built on ($spec_rec) -- lane held, re-add"
            exit 14
        fi
    fi

    # --- push + PR + merge + the ONE finalize ------------------------------
    # $wt is detached, so there is no local ref named "$branch" to
    # push FROM there -- push the detached HEAD commit straight to the
    # branch ref on the lane's push remote instead (origin, or $mq_push). The PR head is still the named branch.
    # merge.gatedRef: refs/maxine-agents/gated/<card> rides in the SAME atomic push, at the head the gate just passed, so
    # a pull-request run that starts on this push, or on the PR opened below, can already read it; a refused push sets neither
    # Whose card and whose branch is asked once more here, since the gate took its time. The lease names the head that was
    # judged, so a commit that lands after the question is refused, fetched here or not; none judged: the remote-tracking one
    _mq_ask "$branch"
    # that question takes every commit in the local branch for this clone's own; one that came there while the gate ran is not
    # in the head about to be pushed, so it would be replaced and left out of the merge. Compared after the question: a commit
    # taken in later than this was on the remote at the question, which has refused it, or is refused by the lease
    if [ "$(git -C "$root" rev-parse --verify -q "refs/heads/$branch" 2>/dev/null)" != "$branch_sha" ]; then
        _mq_rm_wt; _mq_lane set "$card" state=queued
        echo "merge-queue: $branch moved while $card was in its gate -- nothing was pushed, add it again"
        exit 14
    fi
    # recorded before the push, beside the journal's head: a push whose answer is lost has replaced that one all the same
    { printf '%s\n' "$mq_head" >> "$qdir/pushing-$card"; } 2>/dev/null || true
    mq_lease="refs/heads/$branch${mq_tip:+:$mq_tip}"
    if _mq_gated_on; then
        git -C "$wt" push --atomic --force-with-lease="$mq_lease" -- "$mq_push" "HEAD:refs/heads/$branch" "+$mq_head:refs/maxine-agents/gated/$card" >/dev/null 2>&1
    else
        git -C "$wt" push --force-with-lease${mq_tip:+"=$mq_lease"} -- "$mq_push" "HEAD:refs/heads/$branch" >/dev/null 2>&1
    fi || { _mq_rm_wt; _mq_lane set "$card" state=queued; echo "merge-queue: push failed for $branch"; exit 14; }
    _mq_lane set "$card" "head=$mq_head"
    rm -f "$spec_rec".prev.* "$qdir/pushing-$card" 2>/dev/null
    fi   # end of the full path (fast=0); the fast path joins here with its PR already open

    pr="$fast_pr"
    if command -v gh >/dev/null 2>&1; then
      if [ "$fast" -eq 1 ]; then
        _mq_vsm mark "$card" ci_reentry "pr=$pr" "via=merge-queue"
        _mq_progress "$card" "$pr"
        echo "merge-queue: $card re-entered from ci-wait (PR #$pr, $fast_why) -- reading its checks" >&2
      else
        pr=$(_mq_pr_number "$wt" "$branch") || pr=""
        if [ -z "$pr" ]; then
            (cd "$wt" && gh pr create ${mq_slug:+-R "$mq_slug"} --title "$card: swarm lane" --body "Automated swarm integration for $card (branch $branch)." --head "$branch") >/dev/null 2>&1 || true
            pr=$(_mq_pr_number "$wt" "$branch") || pr=""
            # lock the PR the queue just opened (no-op unless access.lockConversations);
            # with no origin slug, gh's {owner}/{repo} placeholder names the worktree's repo
            if [ -n "$pr" ]; then
                _mq_lrepo="$mq_slug"; [ -n "$_mq_lrepo" ] || _mq_lrepo='{owner}/{repo}'
                (cd "$wt" && devloop_access_lock "$_mq_lrepo" "$pr")
            fi
        fi
        _mq_vsm mark "$card" pr_open "pr=${pr:-0}" "via=merge-queue"
        _mq_progress "$card" "$pr"
        if [ -n "$risk_tier" ]; then
            (cd "$wt" && gh pr edit "${pr:-$branch}" ${mq_slug:+-R "$mq_slug"} --add-label "risk:$risk_tier") >/dev/null 2>&1 || true
        fi
        # The evidence receipt: built on the exact head the
        # gate proved green and posted to the PR BEFORE the merge decision,
        # so a held PR carries it for the human and a merged one carries it
        # as the audit record. Best-effort: never gates the merge. It quotes the head's review stamp, so that is carried first; a head
        # built on another lane cannot have one yet, so the reviewed tip is named too.
        _mq_carry_stamp
        if [ -x "$_mq_dir/receipt.sh" ]; then
            (cd "$wt" && "$_mq_dir/receipt.sh" build "$card" --pr "${pr:-0}" --branch "$branch" --base "$base" --head "$mq_head" --reviewed-head "$branch_sha" --check "gate=pass" --check "via=merge-queue") >/dev/null 2>&1 || true
            (cd "$wt" && "$_mq_dir/receipt.sh" attach "$card" "${pr:-0}") >/dev/null 2>&1 || true
        fi
        if [ "$risk_merge" = "human" ]; then
            # a secret-shaped added line is held in every risk.gate mode but off
            if [ "$risk_gate" = "block" ] || [ "${risk_secrets:-0}" -gt 0 ]; then
                _mq_rm_wt
                _mq_lane set "$card" state=human-gate "pr=${pr:-0}" "tier=$risk_tier"
                _mq_why="above cap"; [ "${risk_secrets:-0}" -gt 0 ] && _mq_why="secret-hold: $risk_secrets secret-shaped line(s)"
                [ "${risk_unread:-0}" -eq 1 ] && _mq_why="no readable risk-tier verdict (cannot rule out a secret)"
                [ -n "$_mq_cfg_err" ] && _mq_why="$_mq_cfg_err"
                echo "held $card $branch tier=$risk_tier $_mq_why -- PR #${pr:-?} is open for a HUMAN to merge ($risk_reasons); run ship-finish.sh ${pr:-<n>} $card once verify-merged.sh sees MERGED"
                exit 16
            fi
            echo "merge-queue: notice -- $card is tier $risk_tier, above the cap ($risk_reasons); merging anyway (risk.gate=advisory)" >&2
        fi
      fi   # fast=0: push, PR, label, receipt, human-gate
        # a speculative head merges only once the default branch holds every lane under it: until then the merge would
        # land their commits too, and the guard's main-current leg cannot tell (the default branch is still its ancestor)
        spec_st=$(_mq_spec_state "$card" "$mq_head")
        case "$spec_st" in
            (none|merged) ;;
            (*)
                _mq_rm_wt
                _mq_lane set "$card" state=ci-wait "pr=${pr:-0}" "src=$branch_sha" "head=$mq_head" "base=$base_tip" "tier=$risk_tier"
                spec_under=$(sed '$d' "$(_mq_spec_file "$card")" 2>/dev/null | cut -f1 | tr '\n' ' ' | sed 's/ $//')
                echo "ci-pending $card $branch -- PR #${pr:-?} is built on ${spec_under:-other lanes}, not merged yet ($spec_st); re-add on a later pass (it merges with no new gate once they have)"
                exit 17
                ;;
        esac
        # --- CI checks on the PR head: client-side "required checks" ---------
        # A branch ruleset would refuse the merge while a required check is
        # red or pending; on plans without rulesets (a private repo on a
        # personal Free plan) nothing does, so the queue reads the head's checks over REST
        # itself before `gh pr merge`. Buckets: pass / skipping -> fine;
        # fail / cancel -> exit 18; pending -> exit 17 at once under the
        # default merge.ciTimeoutMinutes=0 (look once; the next pass
        # re-enters cheaply, see above), or after polling every
        # merge.ciPollSeconds for that many minutes when it is raised.
        # Raising it is a foreground wait inside the caller's one tool call
        # (which has its own timeout), so keep it under that. "no checks
        # reported" is ambiguous right after a push (GitHub takes seconds to
        # create the check runs), so it counts as pending for
        # merge.ciGraceSeconds; after that, "wait" merges on the local gate
        # alone (notice) and "require" exits 17.
        # the ci-wait fast path reads no knob before this one, so it probes here (a no-op on the full path,
        # which probed above and has already held on a failure)
        _mq_probe_committed
        if [ -n "$_mq_cfg_err" ]; then
            # held exactly as the full path holds it: tier H, the risk:H label, the risk_tier mark
            risk_tier=H
            _mq_vsm mark "$card" risk_tier "tier=H" "merge=human" "via=merge-queue"
            (cd "$gh_cwd" && gh pr edit "${pr:-$branch}" ${mq_slug:+-R "$mq_slug"} --add-label "risk:H") >/dev/null 2>&1 || true
            _mq_rm_wt
            _mq_lane set "$card" state=human-gate "pr=${pr:-0}" "tier=H"
            echo "held $card $branch tier=H $_mq_cfg_err -- PR #${pr:-?} is open for a HUMAN to merge (committed config unreadable); run ship-finish.sh ${pr:-<n>} $card once verify-merged.sh sees MERGED"
            exit 16
        fi
        ci_mode=$(devloop_committed_config merge.ciChecks wait)
        if [ "$ci_mode" != "off" ] && [ -n "$pr" ]; then
            ci_timeout_min=$(devloop_committed_config merge.ciTimeoutMinutes 0)
            ci_poll=$(devloop_committed_config merge.ciPollSeconds 30)
            ci_grace=$(devloop_committed_config merge.ciGraceSeconds 90)
            # decimal, capped (24 h / 1 h / 1 h), poll floored at 1 -- devloop_mq_ci_knob
            ci_timeout_min=$(devloop_mq_ci_knob "$ci_timeout_min" 0 1440 0); ci_poll=$(devloop_mq_ci_knob "$ci_poll" 30 3600 1); ci_grace=$(devloop_mq_ci_knob "$ci_grace" 90 3600 0)
            ci_start=$(date -u +%s)
            ci_deadline=$(( ci_start + ci_timeout_min * 60 ))
            ci_state=""; ci_failed=""; ci_detail=""
            ci_repo="$mq_slug"
            [ -n "$ci_repo" ] || ci_repo=$(devloop_pr_rest_slug "$gh_cwd" 2>/dev/null) || ci_repo=""
            while :; do
                # the checks of the head being merged, over REST (the GraphQL pr-checks read is not used); a failed,
                # truncated or capped read is "unavailable", never "none". Rows read before a cut still count.
                ci_rc=0; ci_out=""
                if [ -z "$ci_repo" ]; then
                    ci_rc=1; ci_out="cannot resolve the repository to read checks from"
                else
                    ci_out=$(devloop_pr_rest_checks "$ci_repo" "$mq_head") || ci_rc=$?
                fi
                ci_now=$(date -u +%s)
                devloop_mq_ci_verdict "$ci_rc" "$ci_out" "$ci_repo"
                ci_sleep=$(devloop_mq_ci_sleep "$ci_state" "$ci_mode" "$ci_now" "$ci_start" "$ci_deadline" "$ci_grace" "$ci_poll") || break
                sleep "$ci_sleep"
            done
            _mq_vsm mark "$card" ci_checks "state=$ci_state" "pr=$pr" "via=merge-queue"
            case "$(devloop_mq_ci_action "$ci_state" "$ci_mode")" in
                merge) ;;
                fail)
                    _mq_rm_wt
                    _mq_lane set "$card" state=rework "pr=$pr"
                    echo "ci-failed $card $branch -- PR #$pr checks red: $ci_failed"
                    exit 18
                    ;;
                pending)
                    _mq_rm_wt
                    _mq_lane set "$card" state=ci-wait "pr=$pr" "src=$branch_sha" "head=$mq_head" "base=$base_tip" "tier=$risk_tier"
                    waited=""; [ "$ci_timeout_min" -gt 0 ] && waited=" after ${ci_timeout_min}m"
                    echo "ci-pending $card $branch -- PR #$pr checks still running$waited; re-add on a later pass (re-entry skips straight to the checks while nothing moves)"
                    exit 17
                    ;;
                hold)
                    _mq_rm_wt
                    _mq_lane set "$card" state=ci-wait "pr=$pr" "src=$branch_sha" "head=$mq_head" "base=$base_tip" "tier=$risk_tier"
                    echo "ci-pending $card $branch -- PR #$pr reports no checks ($ci_state${ci_detail:+: $ci_detail}) and merge.ciChecks=require; re-add once CI reports"
                    exit 17
                    ;;
                notice)
                    echo "merge-queue: notice -- PR #$pr reports no CI checks ($ci_state${ci_detail:+: $ci_detail}); merging on the local gate alone (merge.ciChecks=wait)" >&2
                    ;;
                (*)
                    die "unknown ci action for PR #$pr ($ci_state/$ci_mode); refusing to merge"
                    ;;
            esac
        fi
        # NEVER --delete-branch here (doctrine) -- $wt is a
        # LIVE git worktree checked out at this branch's tip; deleting the
        # branch out from under it strands/fails the worktree. The remote
        # head branch is deleted separately below, best-effort, only after
        # a CONFIRMED merge. stdout+stderr are captured (not >/dev/null --
        # a discarded failure reason leaves a recovery pass unable
        # to tell a real failure from a confirmed-merged race, see the
        # exit-14 header) so a failure message can show gh's own
        # diagnostic instead of a bare "failed".
        # the PreToolUse hook never sees this inner `gh pr merge`, so
        # run the SAME legs (review stamp, main-current, merge stamp,
        # head-pinned) by feeding guard-risk-tier.sh a synthetic payload that
        # names mq_head itself (a sha resolves as the head). CI is this
        # script's own step above, so the hook's CI leg is off. A refusal is a
        # lane state with its reason (rework, exit 19), never a silent skip.
        # The stamp is carried here for a lane back from ci-wait, which gets no new receipt.
        _mq_carry_stamp
        mq_cmd="gh pr merge $mq_head --squash --match-head-commit $mq_head"
        legs_rc=0; legs_out=""
        case "$gh_cwd" in
            *'
'*|*'"'*|*'\'*|*'	'*) legs_rc=99; legs_out="[guard-risk-tier] BLOCKED: cannot build the merge-check payload for the working directory (quote, backslash or control character in the path) [reason=payload-unbuildable]" ;;
            *)
                legs_out=$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$mq_cmd" "$gh_cwd" \
                    | (cd "$gh_cwd" && MAXINE_AGENTS_MERGE_CICHECKS=off "$_mq_dir/../hooks/guard-risk-tier.sh") 2>&1) || legs_rc=$?
                ;;
        esac
        if [ "$legs_rc" -ne 0 ]; then
            legs_why=$(printf '%s\n' "$legs_out" | grep -m1 'BLOCKED' | sed 's/^\[guard-risk-tier\] BLOCKED: //')
            legs_tok=$(printf '%s\n' "$legs_out" | sed -n 's/.*\[reason=\([a-z-]*\)\].*/\1/p' | head -1)
            _mq_rm_wt
            case "$legs_tok" in
                merge-behind-main|merge-fetch-failed|merge-ci-pending)
                    # transient / main moved: back to the queue, re-add after the fix
                    _mq_lane set "$card" state=queued "pr=${pr:-0}" "progress=merge deferred: ${legs_why:-$legs_tok}"
                    echo "merge-deferred $card $branch -- ${legs_why:-$legs_tok}"
                    printf '%s\n' "$legs_out" >&2
                    exit 14
                    ;;
            esac
            _mq_lane set "$card" state=rework "pr=${pr:-0}" "progress=merge refused: ${legs_why:-guard-risk-tier rc=$legs_rc}"
            echo "merge-refused $card $branch -- ${legs_why:-guard-risk-tier rc=$legs_rc}"
            printf '%s\n' "$legs_out" >&2
            exit 19
        fi
        # the tested head holds the default branch now (an ancestor, or contained): the squash must then carry its tree,
        # but for merge.allowedDrift paths (a memory sync can land between the guard's fetch and the squash)
        mq_holds=0
        if git -C "$root" merge-base --is-ancestor "$base" "$mq_head" 2>/dev/null \
            || (cd "$root" && devloop_contained_head "$base" "$mq_head"); then
            mq_holds=1
        fi
        # the claim alone: a branch that moved since the push (on the fast path, since it was compared above) is refused by
        # GitHub, because the merge pins the head it was judged on
        _mq_ask -
        merge_out=$( (cd "$gh_cwd" && gh pr merge "$branch" ${mq_slug:+-R "$mq_slug"} --squash --match-head-commit "$mq_head") 2>&1 )
        merge_rc=$?
        if [ "$merge_rc" -ne 0 ]; then
            merge_tail=$(printf '%s\n' "$merge_out" | tail -5)
            [ -n "$merge_tail" ] || merge_tail="(gh produced no output)"
            # `gh pr merge` can exit non-zero AFTER the squash-merge has
            # already landed on GitHub (a GraphQL secondary rate limit
            # tripping right after the merge mutation). Exiting 14
            # unconditionally would re-queue an ALREADY-MERGED PR, so
            # confirm the true server-side state via REST -- a separate
            # code path from the `pr merge` GraphQL call, so it survives
            # the same rate limit -- before deciding. See the exit-14
            # header for the full disposition table.
            if [ -n "$pr" ]; then
                merged=$( (cd "$gh_cwd" && GH_REPO="${mq_slug:-${GH_REPO:-}}" gh api "repos/{owner}/{repo}/pulls/$pr" --jq .merged) 2>/dev/null )
                merged_rc=$?
                if [ "$merged_rc" -eq 0 ] && [ "$merged" = "true" ]; then
                    echo "merge-queue: gh pr merge reported failure for $branch but PR #$pr is confirmed merged on GitHub -- continuing (gh said: $merge_tail)" >&2
                elif [ "$merged_rc" -eq 0 ] && [ "$merged" = "false" ]; then
                    _mq_rm_wt
                    _mq_lane set "$card" state=queued
                    echo "merge-queue: gh pr merge failed for $branch -- $merge_tail"
                    exit 14
                else
                    _mq_rm_wt
                    _mq_lane set "$card" state=failed
                    echo "merge-queue: merge state unverifiable for PR #$pr -- check GitHub before re-queueing -- $merge_tail"
                    exit 14
                fi
            else
                _mq_rm_wt
                _mq_lane set "$card" state=queued
                echo "merge-queue: gh pr merge failed for $branch -- $merge_tail"
                exit 14
            fi
        fi
        # Best-effort remote branch cleanup -- NEVER via --delete-branch in
        # the worktree (see above); non-fatal, so a stale remote ref can
        # never block ship-finish (the merge is the source of truth, not
        # the branch's continued existence). Leased on the merged head: a
        # commit pushed there since the merge is in no other place.
        git -C "$root" push --force-with-lease="refs/heads/$branch:$mq_head" -- "$mq_push" ":refs/heads/$branch" >/dev/null 2>&1 \
            || echo "merge-queue: warning -- could not delete remote branch $branch (gone, or no longer at ${mq_head:0:7}; non-fatal)" >&2
        if _mq_gated_on; then
            git -C "$root" push --force-with-lease="refs/maxine-agents/gated/$card:$mq_head" -- "$mq_push" ":refs/maxine-agents/gated/$card" >/dev/null 2>&1 \
                || echo "merge-queue: warning -- could not delete refs/maxine-agents/gated/$card (absent, or not at ${mq_head:0:7}; non-fatal)" >&2
        fi
    fi

    _mq_rm_wt

    if [ -n "$pr" ] && [ "${mq_holds:-0}" -eq 1 ]; then
        # the merged tree must be the tested tree outside merge.allowedDrift: the squash commit (merge_commit_sha, over
        # REST) is read, fetched with the default branch when absent, and diffed against the tested head in the main
        # checkout. A path outside the drift list, or a squash that cannot be read, is read once more after a short pause
        # (GitHub can answer the pre-merge sha for a moment); still so, it finishes nothing (exit 20).
        sq=""; sq_off=""
        for sq_try in 1 2; do
            [ "$sq_try" -eq 1 ] || sleep 3
            sq=$( (cd "$root" && GH_REPO="${mq_slug:-${GH_REPO:-}}" devloop_bounded 30 gh api "repos/{owner}/{repo}/pulls/$pr" --jq .merge_commit_sha) 2>/dev/null </dev/null ) || sq=""
            case "$sq" in (*[!0-9a-f]*|'') sq="" ;; esac
            sq_off="(squash unreadable)"
            if [ -n "$sq" ]; then
                git -C "$root" cat-file -e "$sq^{commit}" 2>/dev/null \
                    || devloop_bounded 60 git -C "$root" fetch -q -- "$mq_rmt" "+refs/heads/$mq_def:refs/remotes/$mq_rmt/$mq_def" >/dev/null 2>&1 </dev/null || true
                git -C "$root" cat-file -e "$sq^{commit}" 2>/dev/null \
                    && sq_off=$(cd "$root" && devloop_first_non_allowed_path "$mq_head" "$sq")
            fi
            [ -n "$sq_off" ] || break
        done
        if [ -n "$sq_off" ]; then
            sq7=$(printf '%s' "${sq:-?}" | cut -c1-7)
            # a path taken from the remote is data, not notice text: logged, not echoed
            mkdir -p "$root/.claude/.pr-checks" 2>/dev/null
            printf '%s merge-tree-mismatch card %s pr %s squash %s head %s first %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$card" "$pr" "$sq7" "${mq_head:0:7}" "$sq_off" >> "$root/.claude/.pr-checks/merge-guard.log" 2>/dev/null
            _mq_lane set "$card" state=failed "pr=$pr"
            echo "merge-tree-mismatch $card PR #$pr -- squash $sq7 does not carry the tested head ${mq_head:0:7}'s tree outside merge.allowedDrift (or cannot be read; first difference in .claude/.pr-checks/merge-guard.log); the card is NOT finished: check $mq_rmt/$mq_def's tree, run the gate on it, and run ship-finish.sh $pr $card only once it is green"
            exit 20
        fi
    fi

    if [ -n "$pr" ]; then
        (cd "$root" && "$_mq_dir/ship-finish.sh" "$pr" "$card") \
            || { _mq_lane set "$card" state=failed; echo "merge-queue: ship-finish failed for $card (PR #$pr) -- investigate before anything else merges"; exit 14; }
    else
        # No PR plane: the branch is pushed but NOTHING merged it, so this
        # must not fall through to the state=merged/exit 0 below -- that
        # would report merged work that only exists on a branch.
        branch_slug=$(devloop_branch_slug "$branch")
        rm -f "$root/.claude/.pr-checks/branch-${branch_slug}-tests-green.json" 2>/dev/null || true
        _mq_lane set "$card" state=pushed
        echo "merge-queue: no PR plane (gh absent) -- $card's branch $branch is PUSHED, not merged; move the card + release the claim per the repo's PR-less convention" >&2
        exit 15
    fi

    # Branch marker cleanup (F4 plane) + local branch tidy.
    branch_slug=$(devloop_branch_slug "$branch")
    rm -f "$root/.claude/.pr-checks/branch-${branch_slug}-tests-green.json" 2>/dev/null || true
    # only at the tip this run was built from or at the head it merged: a later commit is not in the merge
    mq_tip=$(git -C "$root" rev-parse --verify -q "refs/heads/$branch" 2>/dev/null) || mq_tip=$branch_sha
    if [ "$mq_tip" = "$branch_sha" ] || [ "$mq_tip" = "$mq_head" ]; then
        git -C "$root" branch -D "$branch" >/dev/null 2>&1 || true
    else
        echo "merge-queue: warning -- the local branch $branch moved while $card was merged: it is kept, its new commits are not in the merge" >&2
    fi

    _mq_lane set "$card" state=merged "pr=${pr:-0}"
    rm -f "$(_mq_spec_file "$card")" "$(_mq_spec_file "$card")".prev.* "$qdir/held-$card" 2>/dev/null
    # Human-on-the-loop sampling: a platform-selected,
    # risk-weighted sample of automated merges gets an owner-gated
    # SAMPLE-<card> review card. Deterministic, best-effort, never gates.
    if [ -x "$_mq_dir/receipt.sh" ] && [ -n "$risk_tier" ]; then
        if (cd "$root" && "$_mq_dir/receipt.sh" sample "$card" --head "$mq_head" --tier "$risk_tier") >/dev/null 2>&1; then
            (cd "$root" && "$_mq_dir/receipt.sh" file-sample "$card" "${pr:-0}") >/dev/null 2>&1 || true
            echo "merge-queue: $card sampled for human review (SAMPLE-$card filed, owner-gated)"
        fi
    fi
    echo "merged $card (PR #${pr:-?}, branch $branch)"
    exit 0
    ;;
drain)
    shift
    dr_max=""; dr_poll=""
    while [ $# -gt 0 ]; do
        case "$1" in
            (--max-minutes|--poll-seconds)
                [ $# -ge 2 ] || die "drain: $1 needs a value"
                if [ "$1" = --max-minutes ]; then dr_max=$2; else dr_poll=$2; fi
                shift 2 ;;
            (*) die "drain: unknown argument '$1' (usage: drain [--max-minutes N] [--poll-seconds S])" ;;
        esac
    done
    dr_max=$(devloop_mq_ci_knob "$dr_max" 60 600 0); [ "$dr_max" -gt 0 ] || dr_max=60
    dr_poll=$(devloop_mq_ci_knob "$dr_poll" 60 3600 1)
    dr_bound=$(( dr_max * 60 ))
    case "${MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS:-}" in
        (''|*[!0-9]*) ;;
        (*) dr_bound=$(devloop_mq_ci_knob "$MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS" 60 36000 1) ;;
    esac
    dr_end=$(( $(date -u +%s) + dr_bound ))
    # the per-run ceiling: every gate run process-one may make (a speculative head twice, then its rebuild), its CI wait
    # and 15 minutes for the rest; only a run that hangs reaches it
    dr_gate=$(devloop_mq_ci_knob "${MERGE_GATE_TIMEOUT:-}" 3600 86400 1)
    dr_ci=$(devloop_mq_ci_knob "$(devloop_committed_config merge.ciTimeoutMinutes 0 2>/dev/null)" 0 1440 0)
    dr_ceil=$(( 3 * dr_gate + 60 * dr_ci + 900 ))
    case "${MAXINE_AGENTS_MQ_DRAIN_RUN_SECONDS:-}" in
        (''|*[!0-9]*) ;;
        (*) dr_ceil=$(devloop_mq_ci_knob "$MAXINE_AGENTS_MQ_DRAIN_RUN_SECONDS" 60 400000 1) ;;
    esac
    dr_self="$_mq_dir/${0##*/}"
    # a private directory, so no other user can plant the output or the pid file the drain later reads and kills by
    dr_dir=$(mktemp -d "${TMPDIR:-/tmp}/merge-queue-drain.XXXXXX") || die "drain: cannot create a scratch directory"
    dr_out="$dr_dir/out"; dr_pidf="$dr_dir/pid"
    dr_child=""; dr_sleep=""; dr_wait=""; dr_merged=""; dr_sig=""; dr_termed=""; dr_rc=0
    dr_nl='
'
    # _mq_drain_requeue <exit>: the lanes parked on CI go back in the queue, in their order; rc 1 when one could not be, each
    # one named with <exit>, the code the drain was ending with, last on its line as ending-exit=<n>
    _mq_drain_requeue() {
        local c b rc=0
        while IFS='	' read -r c b; do
            [ -n "$c" ] || continue
            "$dr_self" add "$c" "$b" --requeue </dev/null >/dev/null 2>&1 && continue
            echo "merge-queue: drain could not put $c back in the queue (left ci-wait) -- re-add it: merge-queue.sh add $c $b (the drain was ending with exit $1) ending-exit=$1"
            rc=1
        done <<MQDRAIN
$dr_wait
MQDRAIN
        dr_wait=""
        return "$rc"
    }
    _mq_drain_bound() {
        _mq_drain_requeue 21 || exit 14 # GUARD:drainboundlost
        echo "drain-bound -- the drain's ${dr_bound}s bound was reached; merged:${dr_merged:- nothing}; lanes still waiting: $(cut -f1 "$qfile" 2>/dev/null | tr '\n' ' ')-- re-run the drain" # GUARD:drainboundmerged
        exit 21
    }
    # the running process-one's pid (its process group), or nothing: only a plain number above 1 is ever signalled
    _mq_drain_run_pid() {
        local p
        p=$(cat "$dr_pidf" 2>/dev/null)
        case "$p" in (''|0*|*[!0-9]*|??????????*) return 0 ;; esac
        [ "$p" -gt 1 ] && printf '%s\n' "$p"
        return 0
    }
    # one TERM to the running process-one's own process group, once its pid is known: a second TERM would cut its cleanup
    _mq_drain_term_run() {
        local p
        [ -z "$dr_termed" ] || return 0
        p=$(_mq_drain_run_pid)
        [ -n "$p" ] || return 0
        dr_termed=1
        kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null
        return 0
    }
    # a signal is only recorded and ends the waits; the loop stops at its next step, so no fork and no exit 17 is lost
    _mq_drain_sig() {
        [ -n "$dr_sig" ] || dr_sig=$1
        [ -z "$dr_sleep" ] || kill "$dr_sleep" 2>/dev/null
        [ -z "$dr_child" ] || _mq_drain_term_run
    }
    # sets dr_rc to the run's own exit. Stopping on a signal to the drain alone, process-one has 10 s for its own TERM path,
    # then its box TERMs and KILLs its whole group (a signal to the drain's whole group reaches the box's watcher too, which
    # does so about 1 s later); a run its box ended is waited for (3 s at most) so nothing of it outlives the drain
    _mq_drain_wait_run() {
        local n=0 p w=""
        while kill -0 "$dr_child" 2>/dev/null; do
            if [ -z "$dr_sig" ]; then wait "$dr_child"; w=$?; continue; fi
            _mq_drain_term_run
            [ "$n" -lt 100 ] || kill -TERM "$dr_child" 2>/dev/null
            sleep 0.1; n=$((n + 1))
        done
        # a wait no signal cut short holds the run's status; newer bash answers a second wait on that pid with 127
        if [ -n "$w" ] && [ -z "$dr_sig" ]; then
            dr_rc=$w
        else
            wait "$dr_child"; dr_rc=$?
            [ "$dr_rc" -ne 127 ] || [ -z "$w" ] || dr_rc=$w
        fi
        [ -n "$dr_sig" ] || [ "$dr_rc" -eq 124 ] || return 0
        p=$(_mq_drain_run_pid); n=0
        [ -n "$p" ] || return 0
        while kill -0 "$p" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 0.1; n=$((n + 1)); done
        return 0
    }
    _mq_drain_stop() {
        [ -n "$dr_sig" ] || return 0
        echo "merge-queue: drain stopped by a signal; merged:${dr_merged:- nothing}"
        exit "$dr_sig"
    }
    # on every way out: a parked lane that cannot be put back turns the exit into 14, its line last
    _mq_drain_exit() {
        local x="$1"
        _mq_drain_requeue "$x" || x=14 # GUARD:drainlost
        rm -rf "${dr_dir:?}"
        exit "$x"
    }
    trap '_mq_drain_exit "$?"' EXIT # GUARD:drainrequeue
    trap '_mq_drain_sig 129' HUP
    trap '_mq_drain_sig 130' INT
    trap '_mq_drain_sig 143' TERM
    while :; do
        _mq_drain_stop
        [ "$(date -u +%s)" -lt "$dr_end" ] || _mq_drain_bound # GUARD:drainbound
        dr_head=$(head -1 "$qfile" 2>/dev/null | cut -f1)
        rm -f "$dr_pidf"; dr_termed=""
        # a box: its own process group, TERMed then KILLed whole at the ceiling and whenever the drain dies, a SIGKILL
        # included. The watcher is the drain's own child (no subshell between), so its parent-died check sees the drain.
        # process-one records its pid (its group) first; stdin closed, so a terminal never stops it
        if command -v perl >/dev/null 2>&1 && [ -n "${_DL_BOX_PERL:-}" ]; then
            perl -e "$_DL_BOX_PERL" "$dr_ceil" "$dr_self" process-one --pid-file "$dr_pidf" </dev/null >"$dr_out" 2>&1 & # GUARD:drainceiling
        else
            devloop_bounded "$dr_ceil" "$dr_self" process-one --pid-file "$dr_pidf" </dev/null >"$dr_out" 2>&1 &
        fi
        dr_child=$!
        _mq_drain_wait_run
        dr_child=""
        cat "$dr_out"
        case "$dr_rc" in
            (0) dr_merged="$dr_merged $(sed -n 's/^merged \([^ ]*\) .*/\1/p' "$dr_out" | tail -1)" ;;
            (17)
                dr_line=$(grep '^ci-pending ' "$dr_out" | tail -1)
                dr_c=$(printf '%s' "$dr_line" | cut -d' ' -f2); dr_b=$(printf '%s' "$dr_line" | cut -d' ' -f3)
                # a lane the drain cannot name cannot be put back: the caller gets process-one's own answer
                [ -n "$dr_c" ] && [ -n "$dr_b" ] || exit "$dr_rc"
                dr_wait="$dr_wait$dr_c	$dr_b$dr_nl" # GUARD:drainpark
                ;;
        esac
        _mq_drain_stop
        case "$dr_rc" in
            (0|17) ;;
            (12|13)
                # a malformed entry dropped (12) may leave others behind it
                [ "$dr_rc" -ne 12 ] || [ ! -s "$qfile" ] || continue # GUARD:drainmore
                # 13 is the lock held (by a live process, or by one that died before it wrote its pid), never an empty queue:
                # wait and try again
                [ "$dr_rc" -eq 13 ] || [ -n "$dr_wait" ] || { echo "drained -- merged:${dr_merged:- nothing}"; exit 0; } # GUARD:drainlock
                dr_left=$(( dr_end - $(date -u +%s) ))
                [ "$dr_left" -gt 0 ] || _mq_drain_bound # GUARD:drainbound
                dr_nap=$dr_poll; [ "$dr_nap" -le "$dr_left" ] || dr_nap=$dr_left
                sleep "$dr_nap" >/dev/null 2>&1 &
                dr_sleep=$!
                [ -z "$dr_sig" ] || kill "$dr_sleep" 2>/dev/null
                if [ "$dr_rc" -eq 13 ]; then
                    echo "merge-queue: drain -- waiting ${dr_nap}s for the queue lock another process holds"
                else
                    echo "merge-queue: drain -- waiting ${dr_nap}s on CI for: $(printf '%s' "$dr_wait" | cut -f1 | tr '\n' ' ')"
                fi
                wait "$dr_sleep"
                dr_sleep=""
                _mq_drain_stop
                # a lane that could not be put back must never be reported drained
                _mq_drain_requeue 14 || exit 14
                ;;
            (124)
                dr_tk=$(sed -n 's/^merge-queue: \([A-Za-z0-9_-]*\) taken ahead of .*/\1/p' "$dr_out" 2>/dev/null | tail -1)
                [ -z "$dr_tk" ] || dr_head=$dr_tk
                echo "merge-queue: drain -- process-one ran past its ${dr_ceil}s ceiling and its process group was stopped (TERM, then KILL); it had taken ${dr_head:-the head of the queue}: check merge-queue.sh status and that lane's state, then re-add it"
                exit 14
                ;;
            (125|127)
                echo "merge-queue: drain -- process-one could not be started (rc $dr_rc)"
                exit 14
                ;;
            (*) exit "$dr_rc" ;; # GUARD:drainexit
        esac
    done
    ;;
*)
    die "usage: merge-queue.sh {add <card> <branch> [--adopt]|status|process-one|drain [--max-minutes N] [--poll-seconds S]}"
    ;;
esac
