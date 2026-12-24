#!/bin/bash
# tests/check-merge-queue.sh -- selftest for
# plugins/maxine-agents/scripts/merge-queue.sh (AI-team S4), driven with the
# fake-gh PR surface + a real bare origin, files-backend kanban.
#
#   - add: enqueue + dedup + status; lane -> queued; vsm merge_queued.
#   - happy path (process-one): rebase-if-behind in a DEDICATED mq-<card>
#     worktree; the gate runs ONCE, in merge-gate's detached worktree, not in
#     the integration worktree (proven via a marker the gate script drops),
#     push + fake-gh pr create/merge, then the REAL ship-finish
#     (verify-merged gate passes only because the shim's `pr merge`
#     flipped state to MERGED) -- card lands in kanban/done, claim
#     released, worktree removed, local branch deleted, lane merged.
#   - conflict: rc 10, the branch tip is UNTOUCHED (pre-rebase sha
#     preserved), no kanban mutation, lane -> rework, lock released.
#   - gate-red: rc 11, lane -> rework, no merge attempted.
#   - empty queue: rc 12. Lock held by a LIVE pid: rc 13; a stale lock
#     (old + dead pid) is stolen; a lock mid-init (dir exists, pid/ts not
#     written yet) is rc 13 and NEVER stolen (AR-07).
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
mq="$plugin_root/scripts/merge-queue.sh"
lane="$plugin_root/scripts/swarm-lane.sh"
claim="$plugin_root/scripts/claim-card.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in
# MAXINE_AGENTS_SHADOW_LIST; the EXIT trap removes exactly those. The list is a
# file outside $tmp because the libs may run before $tmp exists. Set after
# the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars; exported so a
# child that sources a lib appends to the same file.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
# shellcheck source=/dev/null
. "$script_dir/lib/no-gh-path.sh"
PATH="$MAXINE_AGENTS_PATH_SANS_GH"   # baseline: gh ABSENT (LOOP73) -- fake-gh sections prepend their shims


tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-merge-queue-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
# LOOP670: the squash GitHub makes. The fake's `pr merge` only flips pr-state; this wrapper also writes the squash
# commit into the merging repository's object store (no ref): the pinned head's tree, the empty tree while
# <state>/squash-differs exists, or the head's tree plus the one file <state>/squash-extra names (main's drift).
# The REST read of merge_commit_sha answers it (<state>/squash-sha-once is answered once first, <state>/squash-sha
# overrides it, <state>/squash-read-fail fails the read, `null` before any merge); every other call reaches the fake.
mv "$gh_bin/gh" "$gh_bin/gh-fake"
cat > "$gh_bin/gh" <<'GHWRAP'
#!/bin/bash
inner="$(cd "$(dirname "$0")" && pwd)/gh-fake"
st="${FAKE_GH_STATE_DIR:?}"
if [ "${1:-}" = api ]; then
    for a in "$@"; do
        [ "$a" = .merge_commit_sha ] || continue
        printf '%s\n' "$*" >> "$st/calls.log"
        [ ! -f "$st/squash-read-fail" ] || { echo "fake-gh: HTTP 502 (canned squash read failure)" >&2; exit 1; }
        if [ -f "$st/squash-sha-once" ]; then cat "$st/squash-sha-once"; echo; rm -f "$st/squash-sha-once"; exit 0; fi
        if [ -f "$st/squash-sha" ]; then cat "$st/squash-sha"; echo; exit 0; fi
        if [ "$(cat "$st/pr-state" 2>/dev/null)" = MERGED ] && [ -s "$st/merge-commit-sha" ]; then cat "$st/merge-commit-sha"; echo; exit 0; fi
        echo null; exit 0
    done
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = comment ]; then
    prev=""
    for a in "$@"; do [ "$prev" != --body-file ] || cp "$a" "$st/comment-body"; prev="$a"; done
fi
"$inner" "$@"; rc=$?
if [ "${1:-}" = pr ] && [ "${2:-}" = merge ] && [ "$(cat "$st/pr-state" 2>/dev/null)" = MERGED ]; then
    h=""; prev=""
    for a in "$@"; do [ "$prev" = --match-head-commit ] && h="$a"; prev="$a"; done
    t=$(git rev-parse --verify -q "$h^{tree}" 2>/dev/null)
    [ ! -f "$st/squash-differs" ] || t=$(git mktree </dev/null)
    if [ -f "$st/squash-extra" ]; then
        x=$(cat "$st/squash-extra"); blob=$(printf 'drift\n' | git hash-object -w --stdin); ix="$st/squash-index"
        rm -f "$ix"
        GIT_INDEX_FILE="$ix" git read-tree "$h" && GIT_INDEX_FILE="$ix" git update-index --add --cacheinfo "100644,$blob,$x" \
            && t=$(GIT_INDEX_FILE="$ix" git write-tree)
        rm -f "$ix"
    fi
    c=$(git commit-tree "$t" -m "squash of $h" </dev/null 2>/dev/null) && printf '%s' "$c" > "$st/merge-commit-sha"
    [ ! -x "$st/on-merge" ] || "$st/on-merge"   # LOOP673: a scenario's own step right after the merge lands
fi
exit "$rc"
GHWRAP
chmod +x "$gh_bin/gh"

# the queue runs from a plugin copy whose pr-progress.sh logs each call and then runs the real one, so every call site of
# the sync is asserted on its own (ship-finish.sh's body read of the merged PR cannot stand in for it)
_mq_pp_copy="$tmp/mq-progress-plugin"
cp -R "$plugin_root" "$_mq_pp_copy"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "${PP_CALL_LOG:-/dev/null}"\nexec /bin/bash "%s/scripts/pr-progress.sh" "$@"\n' "$plugin_root" > "$_mq_pp_copy/scripts/pr-progress.sh"
chmod +x "$_mq_pp_copy/scripts/pr-progress.sh"
mq="$_mq_pp_copy/scripts/merge-queue.sh"
export PP_CALL_LOG="$tmp/pp-calls.log"
: > "$PP_CALL_LOG"
pp_syncs() { grep -c "^sync $1 " "$PP_CALL_LOG" 2>/dev/null || true; }

# =============================================================================
# Fixture.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "MQ Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/kanban/backlog" "$work/kanban/done" "$work/src"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"],"gate":{"test":"./gate-ok.sh"}}' > "$work/.claude/maxine-agents.json"
cat > "$work/gate-ok.sh" <<'EOF'
#!/bin/bash
echo "gate ran in $(pwd) at $(git rev-parse HEAD)" >> "${GATE_LOG:?}"
exit 0
EOF
chmod +x "$work/gate-ok.sh"
cat > "$work/kanban/backlog/FIXA-x.md" <<'EOF'
---
id: FIXA
---
# FIXA -- happy-path card
EOF
printf 'line1\n' > "$work/src/f1.txt"
printf 'shared\n' > "$work/src/shared.txt"
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

export GATE_LOG="$tmp/gate.log"
export VSM_LOG="$tmp/vsm.jsonl"
# Receipts persist to a scratch dir (the fixture has no .gitignore, so the
# default tier-c path would rightly refuse to write); sampling is pinned OFF
# for every scenario except the dedicated one at the end, so a 5 % roll can
# never file a SAMPLE card into an unrelated scenario's backlog.
export RECEIPT_DIR="$tmp/receipts"
export MAXINE_AGENTS_RISK_SAMPLERATE_L=0 MAXINE_AGENTS_RISK_SAMPLERATE_M=0
# CI checks (merge.ciChecks, default wait): the fake gh answers "no checks
# reported" unless a scenario cans pr-checks.json, so the grace window is 0
# (no 90 s sleep per scenario) and the poll is 1 s for the pending->pass case.
export MAXINE_AGENTS_MERGE_CIGRACESECONDS=0 MAXINE_AGENTS_MERGE_CIPOLLSECONDS=1
# LOOP136: the queue now runs guard-risk-tier.sh's legs before its merge. The
# pre-existing scenarios predate the review leg: pin it off here and let the
# LOOP136 section at the end turn it back on.
export MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]'
run_mq() { (cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$mq" "$@" 2>&1); }

# =============================================================================
# 1. add + dedup + status.
# =============================================================================
git -C "$work" checkout -q -b lane-a
printf 'lane-a change\n' >> "$work/src/f1.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane a"
git -C "$work" checkout -q main

out=$(run_mq add FIXA lane-a); rc=$?
check_rc "add exits 0" 0 "$rc"
out=$(run_mq add FIXA lane-a)
check_contains "re-add is a dedup no-op" "already queued" "$out"
[ ! -L "$work/.git/maxine-agents/swarm/merge-queue.lock" ]; report "LOOP676: ...and leaves no lock on the queue file" $?
out=$(run_mq status)
check_contains "status shows the entry" "FIXA" "$out"
lane_line=$(cd "$work" && "$lane" get FIXA)
check_contains "lane -> queued" '"state":"queued"' "$lane_line"
check_contains "vsm merge_queued emitted" '"phase":"merge_queued"' "$(cat "$VSM_LOG" 2>/dev/null)"
# The card id becomes a path segment of the queue's worktree, so anything but a plain id is refused before the queue.
mq_qf="$(git -C "$work" rev-parse --absolute-git-dir)/maxine-agents/swarm/merge-queue.txt"
for bad_id in '../x' 'a/b' '-x' 'a b'; do
    before=$(cksum < "$mq_qf")
    out=$(run_mq add "$bad_id" lane-a); rc=$?
    check_rc "add refuses card id '$bad_id' (exit 2)" 2 "$rc"
    [ "$(cksum < "$mq_qf")" = "$before" ] && report "add '$bad_id' writes nothing to the queue" 0 \
        || report "add '$bad_id' writes nothing to the queue" 1
done

# =============================================================================
# 2. Happy path with a rebase (origin/main advanced independently).
# =============================================================================
printf 'main advance\n' > "$work/src/f2.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "main advance"
git -C "$work" push -q origin main
(cd "$work" && "$claim" claim FIXA) >/dev/null 2>&1
fixa_q=$(git -C "$work" rev-parse --verify -q lane-a)

# no PR exists yet, so the queue creates it -- and with access.lockConversations on it locks it (LOOP118)
: > "$gh_state/pr-absent"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true "$mq" process-one 2>&1); rc=$?
check_rc "process-one merges (rc 0)" 0 "$rc"
check_contains "reports merged with the PR number" "merged FIXA (PR #42" "$out"
grep -q '^pr create' "$gh_state/calls.log" 2>/dev/null \
    && report "access: the queue created the PR (no PR existed)" 0 || report "access: expected a 'pr create' call" 1
grep -qE '^api -X PUT repos/[^ ]+/issues/42/lock' "$gh_state/calls.log" 2>/dev/null \
    && report "access: lockConversations=true -> the PR the queue opened is locked" 0 \
    || report "access: expected a lock call for PR 42 (calls: $(grep lock "$gh_state/calls.log" | tr '\n' ' '))" 1
# the PR the queue opened gets its progress block, synced by the queue itself right after pr_open
grep -q '^sync FIXA 42$' "$PP_CALL_LOG" \
    && report "progress: the queue syncs the PR it just opened (sync FIXA 42)" 0 \
    || report "progress: expected 'sync FIXA 42' from the pr_open call site ($(tr '\n' '|' < "$PP_CALL_LOG"))" 1
# LOOP384: one full gate per head -- merge-gate.sh's clean detached worktree at the rebased head, never a second
# run in the integration worktree
[ "$(grep -c . "$GATE_LOG" 2>/dev/null)" = "1" ] \
    && report "LOOP384: the pass ran the gate exactly once" 0 \
    || report "LOOP384: expected one gate run for the pass (log: $(cat "$GATE_LOG" 2>/dev/null))" 1
grep -q "devloop-merge-gate\.[^/]*/wt at " "$GATE_LOG" 2>/dev/null \
    && report "LOOP384: ...in merge-gate's clean detached worktree" 0 \
    || report "LOOP384: the one run should be merge-gate's (log: $(cat "$GATE_LOG" 2>/dev/null))" 1
grep -q "mq-FIXA" "$GATE_LOG" 2>/dev/null \
    && report "LOOP384: the integration worktree did not run the gate too" 1 \
    || report "LOOP384: the integration worktree did not run the gate too" 0
[ -f "$work/kanban/done/FIXA-x.md" ] \
    && report "ship-finish moved the card to done/" 0 \
    || report "FIXA should be in kanban/done" 1
(cd "$work" && "$claim" check FIXA) >/dev/null 2>&1; rc=$?
check_rc "ship-finish released the claim" 1 "$rc"
[ ! -d "$work/.claude/worktrees/mq-FIXA" ] \
    && report "integration worktree removed" 0 \
    || report "mq worktree should be gone" 1
git -C "$work" rev-parse --verify -q lane-a >/dev/null 2>&1 && report "local lane branch deleted" 1 || report "local lane branch deleted" 0
lane_line=$(cd "$work" && "$lane" get FIXA)
check_contains "lane -> merged with pr" '"state":"merged"' "$lane_line"
# prune-card-branches.sh proves the lane's earlier branches from the tip the queue rebased
check_contains "lane journal records the pre-rebase tip as queued_tip" "\"queued_tip\":\"${fixa_q:-none}\"" "$lane_line"
check_contains "vsm ci_pass emitted" '"phase":"ci_pass"' "$(cat "$VSM_LOG")"
fixa_marks=$(grep '"card":"FIXA"' "$VSM_LOG" | grep -o '"phase":"[a-z_]*"' | tr '\n' ' ')
check_contains "green gate records gate_start then ci_pass" '"phase":"gate_start" "phase":"ci_pass"' "$fixa_marks"
check_contains "vsm rebase mark emitted (branch was behind)" '"phase":"rebase"' "$(cat "$VSM_LOG")"
# FSD audit row 7: the receipt is built on the rebased head and attached to
# the PR before the merge decision.
rcpt_file=$(ls "$RECEIPT_DIR"/FIXA-*.json 2>/dev/null | head -1)
[ -n "$rcpt_file" ] && report "receipt: a FIXA receipt was written" 0 || report "receipt: expected $RECEIPT_DIR/FIXA-*.json" 1
check_contains "receipt: records gate=pass from the queue" "gate=pass" "$(cat "$rcpt_file" 2>/dev/null)"
check_contains "receipt: records the PR" '"pr":42' "$(cat "$rcpt_file" 2>/dev/null)"
grep -q '^pr comment 42 --body-file' "$gh_state/calls.log" 2>/dev/null \
    && report "receipt: attached to the PR as a comment before merging" 0 \
    || report "receipt: expected a 'pr comment 42 --body-file' call" 1

# =============================================================================
# 3. Conflict: branch edits the same line main advanced.
# =============================================================================
printf 'main version\n' > "$work/src/shared.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "main touches shared"
git -C "$work" push -q origin main
git -C "$work" checkout -q -b lane-b "$(git -C "$work" rev-parse origin/main~1)"
printf 'lane-b version\n' > "$work/src/shared.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane b touches shared"
pre_sha=$(git -C "$work" rev-parse lane-b)
git -C "$work" checkout -q main

run_mq add FIXB lane-b >/dev/null
out=$(run_mq process-one); rc=$?
check_rc "conflict exits 10" 10 "$rc"
check_contains "conflict names the card, branch, and files" "conflict FIXB lane-b src/shared.txt" "$out"
[ "$(git -C "$work" rev-parse lane-b)" = "$pre_sha" ] \
    && report "conflicting branch tip is untouched" 0 \
    || report "branch must be left on its pre-rebase tip" 1
lane_line=$(cd "$work" && "$lane" get FIXB)
check_contains "conflict lane -> rework" '"state":"rework"' "$lane_line"
[ ! -d "$work/.git/maxine-agents/swarm/merge.lock" ] \
    && report "lock released after conflict" 0 \
    || report "lock must be released" 1

# =============================================================================
# 4. Gate-red on the rebased head.
# =============================================================================
git -C "$work" checkout -q -b lane-c
printf 'lane-c\n' > "$work/src/f3.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane c"
git -C "$work" checkout -q main
run_mq add FIXC lane-c >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files MAXINE_AGENTS_GATE_TEST='echo LOOP384-RED-OUT; echo LOOP384-RED-ERR >&2; exit 3' "$mq" process-one 2>&1); rc=$?
check_rc "gate-red exits 11" 11 "$rc"
check_contains "gate-red names the card" "gate-failed FIXC lane-c" "$out"
fixc_marks=$(grep '"card":"FIXC"' "$VSM_LOG" | grep -o '"phase":"[a-z_]*"' | tr '\n' ' ')
check_contains "red gate records gate_start then gate_fail" '"phase":"gate_start" "phase":"gate_fail"' "$fixc_marks"
case "$fixc_marks" in
    (*ci_pass*) report "red gate records no ci_pass" 1 ;;
    (*) report "red gate records no ci_pass" 0 ;;
esac
# LOOP384: the red gate's output is kept in a file the exit-11 message names
red_log=$(printf '%s\n' "$out" | sed -n 's/^gate-failed FIXC lane-c .*-- output: //p' | tail -1)
[ -n "$red_log" ] && [ -f "$red_log" ] \
    && report "LOOP384: the exit-11 message names the gate output file" 0 \
    || report "LOOP384: expected 'gate-failed ... -- output: <file>' naming an existing file ($out)" 1
check_contains "LOOP384: ...which holds merge-gate's FAILED line" "merge-gate: FAILED" "$(cat "$red_log" 2>/dev/null)"
red_body=$(cat "$red_log" 2>/dev/null)
case "$red_body" in
    *LOOP384-RED-OUT*LOOP384-RED-ERR*|*LOOP384-RED-ERR*LOOP384-RED-OUT*)
        report "LOOP384: ...and the red gate's own stdout and stderr" 0 ;;
    *) report "LOOP384: expected the red gate's stdout (LOOP384-RED-OUT) and stderr (LOOP384-RED-ERR) in $red_log ($red_body)" 1 ;;
esac
lane_line=$(cd "$work" && "$lane" get FIXC)
check_contains "gate-red lane -> rework" '"state":"rework"' "$lane_line"
# the lane's PR already exists (the happy path opened PR 42 for the same branch name space): the red gate syncs its block
grep -q '^sync FIXC [0-9][0-9]*$' "$PP_CALL_LOG" \
    && report "progress: a red gate on a lane with an open PR syncs its block (sync FIXC <pr>)" 0 \
    || report "progress: expected 'sync FIXC <pr>' from the gate_fail call site ($(tr '\n' '|' < "$PP_CALL_LOG"))" 1

# =============================================================================
# 5. Empty queue + lock semantics.
# =============================================================================
out=$(run_mq process-one); rc=$?
check_rc "empty queue exits 12" 12 "$rc"

run_mq add FIXD lane-c >/dev/null
mkdir -p "$work/.git/maxine-agents/swarm/merge.lock"
printf '%s\n' "$$" > "$work/.git/maxine-agents/swarm/merge.lock/pid"
date -u +%s > "$work/.git/maxine-agents/swarm/merge.lock/ts"
out=$(run_mq process-one); rc=$?
check_rc "a LIVE holder's lock refuses (rc 13)" 13 "$rc"
printf '999999\n' > "$work/.git/maxine-agents/swarm/merge.lock/pid"
printf '1000000\n' > "$work/.git/maxine-agents/swarm/merge.lock/ts"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files MAXINE_AGENTS_GATE_TEST=false "$mq" process-one 2>&1); rc=$?
check_rc "a stale (old + dead-pid) lock is stolen and processing proceeds" 11 "$rc"
check_contains "the steal is announced" "stealing a stale lock" "$out"

# 5b. LOOP676: the queue file's own lock. Every rewrite of merge-queue.txt and every append to it happens under one short
# lock (merge-queue.lock, a link whose text is "<pid>.<epoch>"), so an add that lands between the pop's read and its rename
# is not lost. A PATH shim for `mv` starts the add exactly there and holds the rename until the add has ended or waits for the lock
# (the add's own `sleep` shim says so). The popped card's branch does not exist, so each run ends right after its pop.
q_dir="$work/.git/maxine-agents/swarm"; q_lock="$q_dir/merge-queue.lock"
mkdir -p "$tmp/q-mv" "$tmp/q-sleep" "$tmp/q-mkdir"
cat > "$tmp/q-mv/mv" <<'EOF'
#!/bin/bash
for q_to in "$@"; do :; done
case "$q_to" in
    (*/merge-queue.txt)
        if mkdir "${Q_MARK:?}" 2>/dev/null; then
            ( PATH="${Q_SLEEP:?}:$PATH"; "${Q_MQ:?}" add FIXQNEW lane-qnew > "$Q_MARK/out" 2>&1; echo "$?" > "$Q_MARK/rc" ) </dev/null >/dev/null 2>&1 &
            n=0
            while [ ! -s "$Q_MARK/rc" ] && [ ! -e "$Q_MARK/waits" ] && [ "$n" -lt 600 ]; do /bin/sleep 0.05; n=$((n + 1)); done
        fi ;;
esac
exec /bin/mv "$@"
EOF
printf '#!/bin/bash\n: > "${Q_MARK:?}/waits"\nexec /bin/sleep "$@"\n' > "$tmp/q-sleep/sleep"
chmod +x "$tmp/q-mv/mv" "$tmp/q-sleep/sleep"
_q_row_interleave() { # _q_row_interleave <merge-queue.sh>: rc 0 when the lane added in the middle of the pop is still queued
    local m="$tmp/q-mark" n=0
    rm -rf "${m:?}"
    printf 'FIXQOLD\tno-such-branch\n' > "$q_dir/merge-queue.txt"
    out=$(cd "$work" && Q_MARK="$m" Q_MQ="$1" Q_SLEEP="$tmp/q-sleep" PATH="$tmp/q-mv:$PATH" KANBAN_SOURCE=files "$1" process-one 2>&1); rc=$?
    while [ ! -s "$m/rc" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
    [ "$rc" = 14 ] && [ "$(cat "$m/rc" 2>/dev/null)" = 0 ] && [ "$(cat "$q_dir/merge-queue.txt")" = "FIXQNEW	lane-qnew" ]
}
_q_row_interleave "$mq"; report "LOOP676: an add between the pop's read and its rename is still in the queue afterwards" $?
[ -e "$tmp/q-mark/waits" ]; report "LOOP676: ...because the add waited for the queue file's lock" $?
check_contains "LOOP676: ...and its lane is queued" '"state":"queued"' "$(cd "$work" && "$lane" get FIXQNEW)"
[ ! -L "$q_lock" ]; report "LOOP676: ...and no lock is left" $?
for q_who in add pop; do
    q_mut="$tmp/q-mut-$q_who"
    cp -R "$_mq_pp_copy" "$q_mut"
    sed "/# GUARD:mqlock$q_who\$/d" "$_mq_pp_copy/scripts/merge-queue.sh" > "$q_mut/scripts/merge-queue.sh"
    ! cmp -s "$_mq_pp_copy/scripts/merge-queue.sh" "$q_mut/scripts/merge-queue.sh"; report "LOOP676 mutant $q_who: the sed changes the script" $?
    _q_row_interleave "$q_mut/scripts/merge-queue.sh"; q_r=$?
    [ "$q_r" -ne 0 ]; report "LOOP676 mutant $q_who: with no lock in the $q_who the added lane is lost" $?
done

# the lock is held for the whole bound by a live process (an old lock is not enough to steal it): add and process-one both
# exit 13 and change nothing. Beside them, in their own repositories (each waits out the same bound): a lock text that is
# not "<digits>.<digits>" is never evaluated or stolen, and a dead holder's lock that a new live holder takes over while
# the add is stealing it (the `mkdir` shim does that at the steal's claim) is left to the new holder.
cat > "$tmp/q-mkdir/mkdir" <<'EOF'
#!/bin/bash
for q_to in "$@"; do :; done
case "$q_to" in (*/merge-queue.lock.*) rm -f "${q_to%/*}/merge-queue.lock"; ln -s "${Q_LIVE:?}" "${q_to%/*}/merge-queue.lock" ;; esac
exec /bin/mkdir "$@"
EOF
chmod +x "$tmp/q-mkdir/mkdir"
_q_repo() { # _q_repo <name> <lock text> [VAR=value...]: a repository whose queue file is locked, and an add in it, in the background
    local r="$tmp/q-$1" t="$2"
    shift 2
    git init -q "$r" && mkdir -p "$r/.git/maxine-agents/swarm" && ln -s "$t" "$r/.git/maxine-agents/swarm/merge-queue.lock"
    ( cd "$r" || exit 1; env KANBAN_SOURCE=files "$@" "$mq" add FIXQR lane-qr > "$r.out" 2>&1; echo "$?" > "$r.rc" ) &
}
printf 'FIXQOLD\tno-such-branch\n' > "$q_dir/merge-queue.txt"
(cd "$work" && "$lane" set FIXQHELD state=rework) >/dev/null
ln -s "$$.1000000" "$q_lock"
q_live="$$.$(date -u +%s)"
_q_repo text '999999.x[$(touch PWN-q)]'; q_p1=$!
_q_repo steal 999999.1000000 PATH="$tmp/q-mkdir:$PATH" Q_LIVE="$q_live"; q_p2=$!
run_mq add FIXQHELD lane-qheld > "$tmp/q-held.out" & q_p3=$!
q_t0=$SECONDS
out=$(run_mq process-one); rc=$?
check_rc "LOOP676: process-one exits 13 when the queue file's lock stays held" 13 "$rc"
check_contains "LOOP676: ...saying which lock, and that nothing was taken" "merge-queue.lock was not free within 10s -- nothing taken" "$out"
wait "$q_p3"; rc=$?
check_rc "LOOP676: add exits 13 when the queue file's lock stays held" 13 "$rc"
check_contains "LOOP676: ...naming the card that was not added" "merge-queue.lock was not free within 10s; FIXQHELD was NOT added" "$(cat "$tmp/q-held.out")"
q_secs=$((SECONDS - q_t0))
[ "$q_secs" -le 45 ]; report "LOOP676: ...both within the retry's bound ($q_secs s)" $?
[ "$(cat "$q_dir/merge-queue.txt")" = "FIXQOLD	no-such-branch" ]; report "LOOP676: ...the queue file is unchanged" $?
check_contains "LOOP676: ...and so is the lane's state" '"state":"rework"' "$(cd "$work" && "$lane" get FIXQHELD)"
[ "$(readlink "$q_lock")" = "$$.1000000" ]; report "LOOP676: ...and a live holder's old lock is not stolen" $?
[ ! -e "$q_dir/merge.lock" ]; report "LOOP676: ...and the run lock is released" $?
wait "$q_p1" "$q_p2"
[ "$(cat "$tmp/q-text.rc")" = 13 ] && [ ! -e "$tmp/q-text/PWN-q" ] && [ -L "$tmp/q-text/.git/maxine-agents/swarm/merge-queue.lock" ]
report "LOOP676: a lock text that is not two numbers is neither run nor stolen (exit 13)" $?
[ "$(cat "$tmp/q-steal.rc")" = 13 ] && [ "$(readlink "$tmp/q-steal/.git/maxine-agents/swarm/merge-queue.lock")" = "$q_live" ]
report "LOOP676: a steal never removes the lock of a holder that came after the dead one (exit 13)" $?
rm -f "$q_lock"
# a dead holder's lock is stolen
ln -s 999999.1000000 "$q_lock"
out=$(run_mq add FIXQDEAD lane-qdead); rc=$?
check_rc "LOOP676: add steals a dead holder's old lock and succeeds" 0 "$rc"
check_contains "LOOP676: ...the lane is queued" "FIXQDEAD	lane-qdead" "$(cat "$q_dir/merge-queue.txt")"
[ -z "$(ls -d "$q_lock"* 2>/dev/null)" ] && [ ! -L "$q_lock" ]; report "LOOP676: ...and neither the lock nor the steal's claim is left" $?
# a steal killed half way leaves its claim beside the dead lock: an old claim is removed, so it cannot block the queue for good
ln -s 999999.1000000 "$q_lock"
mkdir "$q_lock.999999.1000000"; touch -t 202001010000 "$q_lock.999999.1000000"
out=$(run_mq add FIXQCLAIM lane-qclaim); rc=$?
[ "$rc" = 0 ] && [ -z "$(ls -d "$q_lock"* 2>/dev/null)" ]
report "LOOP676: a claim abandoned by a killed steal is removed and the add succeeds (exit $rc)" $?
rm -f "$q_lock"; rmdir "$q_lock.999999.1000000" 2>/dev/null
: > "$q_dir/merge-queue.txt"

# =============================================================================
# 6. The dispatch table must DISTINGUISH causes: an orchestrator routes 11
# back to the implementer, so an infra/config failure must not use it.
# =============================================================================
git -C "$work" checkout -q -b lane-e
printf 'lane-e\n' > "$work/src/f5.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane e"
git -C "$work" checkout -q main
run_mq add FIXE lane-e >/dev/null
# The gate PASSES here, so the lane's code is fine; the run still fails
# downstream (ship-finish finds no card for FIXE). That is infrastructure,
# not a code defect -- it must NOT come back as 11, which swarm-pull routes
# to implementer rework.
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "a post-gate infra failure exits 14, never 11 (11 means the CODE is wrong)" 14 "$rc"
check_contains "the infra failure explains itself" "ship-finish failed" "$out"
case "$out" in
    *"gate-failed"*) report "an infra failure is not reported as gate-red" 1 ;;
    *) report "an infra failure is not reported as gate-red" 0 ;;
esac

# =============================================================================
# 7. gh absent: the branch is pushed but NOTHING merged it -- the lane must
# not be recorded as merged, and the caller must not see exit 0.
# =============================================================================
git -C "$work" checkout -q -b lane-f
printf 'lane-f\n' > "$work/src/f6.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane f"
git -C "$work" checkout -q main
run_mq add FIXF lane-f >/dev/null
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_GATE_TEST=true PATH="$MAXINE_AGENTS_PATH_SANS_GH" \
    "$mq" process-one 2>&1); rc=$?
check_rc "gh-absent: exits 15 (pushed, not merged), never 0" 15 "$rc"
check_contains "the notice says PUSHED, not merged" "PUSHED, not merged" "$out"
lane_line=$(cd "$work" && "$lane" get FIXF)
check_contains "the lane records state=pushed, not merged" '"state":"pushed"' "$lane_line"
case "$lane_line" in
    *'"state":"merged"'*) report "a gh-absent run must NEVER record merged" 1 ;;
    *) report "a gh-absent run must NEVER record merged" 0 ;;
esac

# =============================================================================
# 8. AR-07 (pre-merge review): the mkdir-mutex init window is closed. A lock
# dir that exists but hasn't yet had its pid/ts written (the exact gap
# between `mkdir "$lock"` succeeding and the two writes right after it in
# the source) must never be misread as "stale" -- a missing field is not
# evidence of staleness, since a legitimate concurrent holder looks
# IDENTICAL for the instant before it finishes initializing. Simulated
# directly (a real race is timing-dependent) by mkdir-ing the lock with
# neither file present, matching exactly what a competitor would observe
# mid-window.
# =============================================================================
git -C "$work" checkout -q -b lane-g
printf 'lane-g\n' > "$work/src/f7.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane g"
git -C "$work" checkout -q main
run_mq add FIXG lane-g >/dev/null

lock_dir="$work/.git/maxine-agents/swarm/merge.lock"
rm -rf "${lock_dir:?}"
mkdir -p "$lock_dir"
before_queue=$(run_mq status)
out=$(run_mq process-one); rc=$?
check_rc "an init-window lock (mkdir won, pid/ts not written yet) is never stolen" 13 "$rc"
check_contains "the refusal names the mid-init reason" "mid-init" "$out"
after_queue=$(run_mq status)
[ "$before_queue" = "$after_queue" ] \
    && report "queue+lock state is untouched when the lock refuses (head not popped, lock not stolen)" 0 \
    || report "expected no change to queue/lock state on a refused lock (before=[$before_queue] after=[$after_queue])" 1
[ -d "$lock_dir" ] && [ ! -f "$lock_dir/pid" ] && [ ! -f "$lock_dir/ts" ] \
    && report "a refused acquirer never writes into a lock dir it doesn't own" 0 \
    || report "the init-window lock dir should still have no pid/ts (a refused acquirer must not touch it)" 1
rm -rf "${lock_dir:?}"

# 8b. LOOP241: a pid/ts that is not plain decimal digits reads as mid-init (rc 13,
# never stolen, never evaluated). Bash runs a[$(cmd)] inside $(( )) and aborts on
# a leading-zero value (09); a non-numeric or -led pid must never reach kill -0.
# The payload is a FIXED relative name, created (if at all) in the run's cwd.
mq_lockrow() { # <label> <pid> <ts>
    rm -rf "${lock_dir:?}" "${work:?}/PWN-ts"
    mkdir -p "$lock_dir"
    printf '%s\n' "$2" > "$lock_dir/pid"
    printf '%s\n' "$3" > "$lock_dir/ts"
    out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files MAXINE_AGENTS_GATE_TEST=false "$mq" process-one 2>&1); rc=$?
    check_rc "LOOP241 $1: rc 13" 13 "$rc"
    case "$out" in *mid-init*) report "LOOP241 $1: refusal says mid-init" 0 ;; *) report "LOOP241 $1: expected mid-init (got: $out)" 1 ;; esac
    [ ! -e "$work/PWN-ts" ] && report "LOOP241 $1: no payload ran" 0 || report "LOOP241 $1: payload file PWN-ts exists" 1
    case "$out" in *"value too great"*|*"syntax error"*|*"invalid"*) report "LOOP241 $1: arithmetic error leaked: $out" 1 ;; *) report "LOOP241 $1: no arithmetic error" 0 ;; esac
    [ -d "$lock_dir" ] && report "LOOP241 $1: lock dir left alone" 0 || report "LOOP241 $1: lock dir was removed (stolen)" 1
}
mq_lockrow "ts payload, live pid" "$$" 'now[$(touch PWN-ts)]'
mq_lockrow "ts payload, dead pid" 999999 'now[$(touch PWN-ts)]'
mq_lockrow "ts 09 (octal), live pid" "$$" 09
mq_lockrow "ts 09 (octal), dead pid" 999999 09
mq_lockrow "ts abc" "$$" abc
mq_lockrow "pid abc, stale ts" abc 1000000
mq_lockrow "pid abc" abc "$(date -u +%s)"
mq_lockrow "pid -1" -1 "$(date -u +%s)"
rm -rf "${lock_dir:?}" "${work:?}/PWN-ts"

# =============================================================================
# 9. FIX413: the queued branch is still checked out in a SECOND, locked
# worktree (the shape of a finished lane's own `.claude/worktrees/agent-*`
# checkout) when the queue tries to drain it. Before the fix, `git worktree
# add` on the branch NAME collided with that existing checkout and
# process-one bounced with exit 14. After the fix, the integration
# worktree is created DETACHED at the branch's tip sha, so the second
# checkout never happens -- process-one proceeds through gate + merge as
# normal, and the other (locked) worktree is left completely untouched
# (still present, still on lane-h).
# =============================================================================
# Section 8 deliberately leaves its queued entry (FIXG/lane-g) unpopped to
# prove the lock-refusal path never touches queue state -- drain it here
# (same head-drop idiom the script itself uses) before starting a fresh
# scenario.
mq_qfile="$work/.git/maxine-agents/swarm/merge-queue.txt"
sed 1d "$mq_qfile" > "$mq_qfile.new" 2>/dev/null && mv "$mq_qfile.new" "$mq_qfile"

git -C "$work" checkout -q -b lane-h
printf 'lane-h\n' > "$work/src/f8.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane h"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXH-x.md" <<'EOF'
---
id: FIXH
---
# FIXH -- branch checked out elsewhere
EOF
git -C "$work" add kanban/backlog/FIXH-x.md
git -C "$work" commit -q -m "FIXH card"
git -C "$work" push -q origin main

lane_h_wt="$tmp/lane-h-locked-worktree"
git -C "$work" worktree add -q "$lane_h_wt" lane-h
git -C "$work" worktree lock "$lane_h_wt" >/dev/null 2>&1

(cd "$work" && "$claim" claim FIXH) >/dev/null 2>&1
run_mq add FIXH lane-h >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "a branch checked out in a locked worktree still merges (rc 0)" 0 "$rc"
check_contains "reports merged" "merged FIXH" "$out"
[ -d "$lane_h_wt" ] \
    && report "the other (locked) worktree survives untouched" 0 \
    || report "the other worktree must not be removed" 1
[ "$(git -C "$lane_h_wt" symbolic-ref --short -q HEAD 2>/dev/null)" = "lane-h" ] \
    && report "the other worktree still has lane-h checked out" 0 \
    || report "the other worktree must keep lane-h checked out" 1

git -C "$work" worktree unlock "$lane_h_wt" >/dev/null 2>&1
git -C "$work" worktree remove --force "$lane_h_wt" >/dev/null 2>&1

# =============================================================================
# 10. A branch that genuinely does not resolve is still a real infra error
# (exit 14) -- the detached-worktree fix must not paper over that case.
# =============================================================================
run_mq add FIXI does-not-exist-branch >/dev/null
out=$(run_mq process-one); rc=$?
check_rc "a branch that does not resolve still exits 14" 14 "$rc"
check_contains "the message names the unresolvable branch" "does not resolve" "$out"

# =============================================================================
# 11. FIX415: `gh pr merge` failing is never trusted blindly -- a REST lookup
# (`gh api .../pulls/<n> --jq .merged`) confirms the true server-side state
# first, and `gh pr merge`'s own stdout+stderr are captured (never discarded
# to /dev/null) so the reason is visible in the message instead of a bare
# "failed" (2026-09-13/14: a discarded reason left a recovery pass unable to
# tell a real failure from a confirmed-merged race, and it opened+merged a
# second, empty duplicate PR for the same card -- FIX432 #2316/#2317).
# =============================================================================
# Always start each case from a clean slate: no canned merge-failure/
# api-failure flag left set, and the PR itself back to OPEN -- a stale
# MERGED from an earlier scenario in this file must never leak forward.
_fix415_reset_gh() {
    rm -f "$gh_state/pr-merge-fail" "$gh_state/pr-merge-fail-merged" "$gh_state/pr-api-fail"
    printf 'OPEN' > "$gh_state/pr-state"
}

# --- (a) merge fails, but the PR IS merged server-side (confirmed via
# REST) -- process-one must continue through to ship-finish and exit 0,
# and the failure message from `gh pr merge` itself must still be visible
# (captured, not discarded) even on this continue-anyway path. ---
_fix415_reset_gh
: > "$gh_state/pr-merge-fail-merged"
git -C "$work" checkout -q -b lane-i
printf 'lane-i\n' > "$work/src/f9.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane i"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXJ-x.md" <<'EOF'
---
id: FIXJ
---
# FIXJ -- merge reports failure but PR is confirmed merged
EOF
git -C "$work" add kanban/backlog/FIXJ-x.md
git -C "$work" commit -q -m "FIXJ card"
git -C "$work" push -q origin main
(cd "$work" && "$claim" claim FIXJ) >/dev/null 2>&1
run_mq add FIXJ lane-i >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "(a) gh pr merge fails but REST confirms merged -> exit 0" 0 "$rc"
check_contains "(a) reports merged" "merged FIXJ" "$out"
check_contains "(a) the message surfaces gh's own stderr, not a bare failure" \
    "secondary rate limit exceeded after merge" "$out"
[ -f "$work/kanban/done/FIXJ-x.md" ] \
    && report "(a) ship-finish still moved the card to done/" 0 \
    || report "(a) FIXJ should be in kanban/done despite the reported merge failure" 1
lane_line=$(cd "$work" && "$lane" get FIXJ)
check_contains "(a) lane -> merged (never queued/failed)" '"state":"merged"' "$lane_line"

# --- (b) merge fails and REST confirms NOT merged -- today's behaviour:
# exit 14, lane -> queued (safe for the orchestrator to fix + re-add). ---
_fix415_reset_gh
: > "$gh_state/pr-merge-fail"
git -C "$work" checkout -q -b lane-j
printf 'lane-j\n' > "$work/src/f10.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane j"
git -C "$work" checkout -q main
run_mq add FIXK lane-j >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "(b) gh pr merge fails, REST confirms NOT merged -> exit 14" 14 "$rc"
check_contains "(b) reports the classic gh-pr-merge-failed message" "gh pr merge failed for lane-j" "$out"
check_contains "(b) the message surfaces gh's own stderr" "merge refused (canned)" "$out"
lane_line=$(cd "$work" && "$lane" get FIXK)
check_contains "(b) lane -> queued (safe to retry)" '"state":"queued"' "$lane_line"

# --- (c) merge fails AND the REST confirmation call itself fails -- the
# true state is unverifiable, so this must NOT be treated as "not merged":
# exit 14 with a DISTINCT message, lane -> failed (never queued -- nothing
# may re-merge blindly against an unknown true state). ---
_fix415_reset_gh
: > "$gh_state/pr-merge-fail"
: > "$gh_state/pr-api-fail"
git -C "$work" checkout -q -b lane-k
printf 'lane-k\n' > "$work/src/f11.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane k"
git -C "$work" checkout -q main
run_mq add FIXL lane-k >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "(c) merge fails and REST confirm fails -> exit 14" 14 "$rc"
check_contains "(c) reports a DISTINCT unverifiable message" \
    "merge state unverifiable for PR #" "$out"
check_contains "(c) names the remedy" "check GitHub before re-queueing" "$out"
check_contains "(c) the message still surfaces gh's own stderr" "merge refused (canned)" "$out"
lane_line=$(cd "$work" && "$lane" get FIXL)
check_contains "(c) lane -> failed, NEVER queued (no blind re-merge)" '"state":"failed"' "$lane_line"
case "$lane_line" in
    *'"state":"queued"'*) report "(c) an unverifiable merge must never leave the lane queued" 1 ;;
    *) report "(c) an unverifiable merge must never leave the lane queued" 0 ;;
esac
_fix415_reset_gh

# --- (d) --delete-branch must NEVER be passed to `gh pr merge`, across
# EVERY scenario this whole file has run (the happy paths in sections 2 and
# 9, plus (a)/(b)/(c) above) -- PERF9 doctrine: it strands/fails a LIVE
# integration worktree. Checked once, over the full accumulated call log,
# rather than per-scenario. ---
if grep -q '^pr merge .*--delete-branch' "$gh_state/calls.log" 2>/dev/null; then
    report "--delete-branch is never passed to gh pr merge" 1
else
    report "--delete-branch is never passed to gh pr merge" 0
fi

# =============================================================================
# 12. FSD audit row 1: the risk cap. With risk.gate=block a lane whose
# rebased head touches an H-tier path (a CI workflow) passes the gate,
# gets its PR opened and labelled, and is then HELD (exit 16, lane ->
# human-gate) -- the queue never calls `gh pr merge` for it and never
# finalizes the card. Under the shipped DEFAULT (advisory, owner decision
# D2) the same lane merges, with a notice. An L lane is unaffected either
# way.
# =============================================================================
_fix415_reset_gh
git -C "$work" checkout -q -b lane-m
mkdir -p "$work/.github/workflows"
printf 'name: ci\n' > "$work/.github/workflows/ci.yml"
git -C "$work" add -A && git -C "$work" commit -q -m "lane m: workflow"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXM-x.md" <<'EOF'
---
id: FIXM
---
# FIXM -- touches a CI workflow (H-tier path)
EOF
git -C "$work" add kanban/backlog/FIXM-x.md
git -C "$work" commit -q -m "FIXM card"
git -C "$work" push -q origin main
merges_before=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
run_mq add FIXM lane-m >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_RISK_GATE=block "$mq" process-one 2>&1); rc=$?
check_rc "risk cap (block): an H-tier lane is HELD (exit 16), not merged" 16 "$rc"
check_contains "held message names the card, tier and the human hand-off" "held FIXM lane-m tier=H above cap" "$out"
check_contains "held message names the remedy" "ship-finish.sh" "$out"
merges_after=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
[ "$merges_before" = "$merges_after" ] \
    && report "risk cap: gh pr merge was NOT called for the held lane" 0 \
    || report "risk cap: the queue must not merge a held lane (pr merge calls $merges_before -> $merges_after)" 1
grep -q '^pr edit .*--add-label risk:H' "$gh_state/calls.log" 2>/dev/null \
    && report "risk cap: the PR is labelled risk:H" 0 \
    || report "risk cap: expected a 'pr edit --add-label risk:H' call" 1
lane_line=$(cd "$work" && "$lane" get FIXM)
check_contains "risk cap: lane -> human-gate" '"state":"human-gate"' "$lane_line"
check_contains "risk cap: lane records the open PR for the human hand-off" '"pr":42' "$lane_line"
check_contains "risk cap: lane records the tier" '"tier":"H"' "$lane_line"
[ -f "$work/kanban/backlog/FIXM-x.md" ] \
    && report "risk cap: the card is NOT finalized (still in backlog)" 0 \
    || report "risk cap: a held lane must not move its card" 1
check_contains "risk cap: vsm risk_tier mark emitted with merge=human" '"phase":"risk_tier"' "$(cat "$VSM_LOG")"
[ ! -d "$work/.claude/worktrees/mq-FIXM" ] \
    && report "risk cap: integration worktree removed on hold" 0 \
    || report "risk cap: mq worktree should be gone after a hold" 1
# the shipped default (advisory, no env override): the same lane merges, with a notice
_fix415_reset_gh
run_mq add FIXM lane-m >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "risk.gate default (advisory): the H-tier lane merges (exit 0)" 0 "$rc"
check_contains "the default prints the tier notice" "merging anyway (risk.gate=advisory)" "$out"
[ -f "$work/kanban/done/FIXM-x.md" ] \
    && report "advisory: ship-finish moved the card to done/" 0 \
    || report "advisory: FIXM should be in kanban/done" 1
# risk.gate=off: an H lane merges silently
_fix415_reset_gh
git -C "$work" checkout -q -b lane-n
printf 'on: push\n' >> "$work/.github/workflows/ci.yml"
git -C "$work" add -A && git -C "$work" commit -q -m "lane n: workflow again"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXN-x.md" <<'EOF'
---
id: FIXN
---
# FIXN -- second workflow change
EOF
git -C "$work" add kanban/backlog/FIXN-x.md
git -C "$work" commit -q -m "FIXN card"
git -C "$work" push -q origin main
run_mq add FIXN lane-n >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_RISK_GATE=off "$mq" process-one 2>&1); rc=$?
check_rc "risk.gate=off: the H-tier lane merges (exit 0)" 0 "$rc"
case "$out" in
    *"above cap"*|*"advisory"*) report "risk.gate=off prints no tier notice" 1 ;;
    *) report "risk.gate=off prints no tier notice" 0 ;;
esac

# 12b. LOOP171: a secret-shaped added line is HELD in every risk.gate mode but off -- even at cap H
# under the default advisory, where the H-tier lane above merges -- and a lane whose risk verdict
# cannot be read is held too (it cannot be shown to carry no secret)
_fix415_reset_gh
git -C "$work" checkout -q -b lane-sec
printf 'aws = "%s"\n' "AKIA""ABCDEFGHIJKLMNOP" > "$work/sec.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane sec: a key"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXSEC-x.md" <<'EOF'
---
id: FIXSEC
---
# FIXSEC -- adds a secret-shaped line
EOF
git -C "$work" add kanban/backlog/FIXSEC-x.md
git -C "$work" commit -q -m "FIXSEC card"
git -C "$work" push -q origin main
merges_before=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
run_mq add FIXSEC lane-sec >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_RISK_AUTOMERGECAP=H MAXINE_AGENTS_RISK_UNATTENDEDCAP=H "$mq" process-one 2>&1); rc=$?
check_rc "secret hold (cap H, advisory): the lane is HELD (exit 16), not merged" 16 "$rc"
check_contains "secret hold: the held line names the secret hold" "secret-hold" "$out"
merges_after=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
[ "$merges_before" = "$merges_after" ] \
    && report "secret hold: gh pr merge was NOT called" 0 \
    || report "secret hold: the queue must not merge it (pr merge calls $merges_before -> $merges_after)" 1
check_contains "secret hold: lane -> human-gate" '"state":"human-gate"' "$(cd "$work" && "$lane" get FIXSEC)"
# LOOP191: the queue classifies against the guard's base -- origin/HEAD's target as an exact full
# ref -- not a hard-coded origin/main. Here origin/HEAD is trunk, and a stale main on the remote
# already carries the key: against main the lane adds nothing, against trunk it adds the key
_fix415_reset_gh
git -C "$work" push -q origin main:refs/heads/trunk
git -C "$work" checkout -q -b stale-main
printf 'aws = "%s"\n' "AKIA""ABCDEFGHIJKLMNOQ" > "$work/sec2.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "stale main already has the key"
git -C "$work" push -q -f origin stale-main:refs/heads/main
git -C "$work" checkout -q main
git -C "$work" checkout -q -b lane-trunk
printf 'aws = "%s"\n' "AKIA""ABCDEFGHIJKLMNOQ" > "$work/sec2.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane trunk: the same key"
git -C "$work" checkout -q main
git -C "$work" fetch -q origin 2>/dev/null
git -C "$work" remote set-head origin trunk >/dev/null 2>&1
cat > "$work/kanban/backlog/FIXTRK-x.md" <<'EOF2'
---
id: FIXTRK
---
# FIXTRK -- adds a key relative to trunk, the remote's default branch
EOF2
git -C "$work" add kanban/backlog/FIXTRK-x.md && git -C "$work" commit -q -m "FIXTRK card"
git -C "$work" push -q origin main:refs/heads/trunk
git -C "$work" fetch -q origin 2>/dev/null
run_mq add FIXTRK lane-trunk >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_RISK_AUTOMERGECAP=H MAXINE_AGENTS_RISK_UNATTENDEDCAP=H "$mq" process-one 2>&1); rc=$?
check_rc "origin/HEAD -> trunk: the queue classifies against trunk, so the key is HELD (exit 16) (LOOP191)" 16 "$rc"
check_contains "origin/HEAD -> trunk: lane -> human-gate" '"state":"human-gate"' "$(cd "$work" && "$lane" get FIXTRK)"
# restore the remote for the cases below: main is the default branch again
git -C "$work" push -q -f origin main:refs/heads/main
git -C "$work" push -q origin :refs/heads/trunk 2>/dev/null
git -C "$work" remote set-head origin main >/dev/null 2>&1
git -C "$work" fetch -q --prune origin 2>/dev/null
git -C "$work" branch -q -D stale-main lane-trunk 2>/dev/null
# an unreadable verdict: a plugin copy whose risk-tier.sh prints garbage
_mq_copy="$tmp/mq-plugin-copy"
rm -rf "${_mq_copy:?}" && cp -R "$plugin_root" "$_mq_copy"
printf '#!/bin/sh\necho not-a-verdict\n' > "$_mq_copy/scripts/risk-tier.sh"
chmod +x "$_mq_copy/scripts/risk-tier.sh"
_fix415_reset_gh
git -C "$work" checkout -q -b lane-unread
printf 'plain\n' > "$work/unread.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane unread"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXUNR-x.md" <<'EOF'
---
id: FIXUNR
---
# FIXUNR -- the verdict cannot be read
EOF
git -C "$work" add kanban/backlog/FIXUNR-x.md
git -C "$work" commit -q -m "FIXUNR card"
git -C "$work" push -q origin main
run_mq add FIXUNR lane-unread >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_RISK_AUTOMERGECAP=H MAXINE_AGENTS_RISK_UNATTENDEDCAP=H "$_mq_copy/scripts/merge-queue.sh" process-one 2>&1); rc=$?
check_rc "unreadable verdict (cap H, advisory): the lane is HELD (exit 16)" 16 "$rc"
check_contains "unreadable verdict: the held line says why" "no readable risk-tier verdict" "$out"
rm -rf "${_mq_copy:?}"

# =============================================================================
# 13. FSD audit row 8: human-on-the-loop sampling. With the L sample rate at
# 100 an auto-merged L lane is sampled: the queue files SAMPLE-<card>, an
# owner-gated review card, after the merge; the held-for-a-human receipt
# from scenario 12 is present too (the human sees it on the open PR).
# =============================================================================
_fix415_reset_gh
rcpt_held=$(ls "$RECEIPT_DIR"/FIXM-*.json 2>/dev/null | head -1)
[ -n "$rcpt_held" ] && report "sampling: the held lane (FIXM) also carries a receipt" 0 || report "sampling: expected a FIXM receipt for the human" 1
check_contains "sampling: the held receipt says merge=human" '"merge":"human"' "$(cat "$rcpt_held" 2>/dev/null)"
git -C "$work" checkout -q -b lane-o
printf 'lane-o\n' > "$work/src/f12.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane o"
git -C "$work" checkout -q main
cat > "$work/kanban/backlog/FIXO-x.md" <<'EOF'
---
id: FIXO
---
# FIXO -- an ordinary L change, sampled at rate 100
EOF
git -C "$work" add kanban/backlog/FIXO-x.md
git -C "$work" commit -q -m "FIXO card"
git -C "$work" push -q origin main
run_mq add FIXO lane-o >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_RISK_SAMPLERATE_L=100 MAXINE_AGENTS_PULLMODE_OWNER=alice "$mq" process-one 2>&1); rc=$?
check_rc "sampling: the L lane still merges (exit 0)" 0 "$rc"
check_contains "sampling: the queue reports the sample" "sampled for human review (SAMPLE-FIXO filed" "$out"
sample_card=$(ls "$work"/kanban/backlog/SAMPLE-FIXO*.md 2>/dev/null | head -1)
[ -n "$sample_card" ] && report "sampling: SAMPLE-FIXO filed in backlog" 0 || report "sampling: expected kanban/backlog/SAMPLE-FIXO*.md" 1
check_contains "sampling: the card is owner-gated" 'gate: "manual:alice"' "$(cat "$sample_card" 2>/dev/null)"
[ -f "$work/kanban/done/FIXO-x.md" ] && report "sampling: the original card still finalized to done/" 0 || report "sampling: FIXO should be in kanban/done" 1

# ---------------------------------------------------------------------------
# =============================================================================
# 14. Client-side required checks (FSD D1 follow-up): before `gh pr merge`
# the queue reads the PR's own checks. Red -> exit 18 (lane rework, names
# the check, no merge). Pending -> polled (pending then pass merges).
# Pending past merge.ciTimeoutMinutes (0 = look once) -> exit 17 (lane
# ci-wait, no merge). No checks reported: the default "wait" merges on the
# local gate with a notice; "require" exits 17 (one end-to-end row, (d); the other require arms are
# asserted in tests/check-merge-queue-ci.sh). "off" never asks.
# =============================================================================
_ci_reset() {
    _fix415_reset_gh
    rm -f "$gh_state/pr-checks.json" "$gh_state/pr-checks-then.json" "$gh_state/pr-checks-calls" "$gh_state/pr-checks-fail" "$gh_state/pr-status-fail" "$gh_state/pr-status.json"
}
_ci_lane() { # _ci_lane <card> <branch> [with-card]
    git -C "$work" checkout -q -b "$2"
    printf '%s\n' "$2" > "$work/src/$2.txt"
    git -C "$work" add -A && git -C "$work" commit -q -m "$2"
    git -C "$work" checkout -q main
    if [ "${3:-}" = "with-card" ]; then
        printf -- '---\nid: %s\n---\n# %s -- ci checks scenario\n' "$1" "$1" > "$work/kanban/backlog/$1-x.md"
        git -C "$work" add "kanban/backlog/$1-x.md"
        git -C "$work" commit -q -m "$1 card"
        git -C "$work" push -q origin main
    fi
    run_mq add "$1" "$2" >/dev/null
}

# (a) a red check -> exit 18, lane rework, gh pr merge NOT called
_ci_reset
printf '[{"name":"test-linux","bucket":"fail"},{"name":"validate","bucket":"pass"}]' > "$gh_state/pr-checks.json"
_ci_lane FIXP lane-p
merges_before=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "ci red: exits 18" 18 "$rc"
check_contains "ci red: names the card, branch and the failing check" "ci-failed FIXP lane-p -- PR #42 checks red: test-linux (fail)" "$out"
merges_after=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
[ "$merges_before" = "$merges_after" ] && report "ci red: gh pr merge was NOT called" 0 || report "ci red: the queue must not merge over a red check" 1
lane_line=$(cd "$work" && "$lane" get FIXP)
check_contains "ci red: lane -> rework" '"state":"rework"' "$lane_line"
check_contains "ci red: lane records the PR" '"pr":42' "$lane_line"
check_contains "ci red: vsm ci_checks mark with state=fail" '"phase":"ci_checks"' "$(cat "$VSM_LOG")"
check_contains "ci red: vsm mark carries state=fail" '"state":"fail"' "$(cat "$VSM_LOG")"
[ ! -d "$work/.claude/worktrees/mq-FIXP" ] && report "ci red: integration worktree removed" 0 || report "ci red: mq worktree should be gone" 1

# (a2) LOOP214 rework: a PARTIAL read (check runs answered, the status endpoint failed) still counts the rows it
# read. A pending row -> exit 17 ci-pending, and the merge is never called (the one end-to-end row; the rest is in check-merge-queue-ci.sh).
_ci_reset
printf '[{"name":"ci/build","bucket":"pending"}]' > "$gh_state/pr-checks.json"
: > "$gh_state/pr-status-fail"
_ci_lane FIXPA lane-pa with-card
merges_before=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    "$mq" process-one 2>&1); rc=$?
check_rc "partial read + pending row: exits 17" 17 "$rc"
check_contains "partial read + pending row: prints the expected line" "ci-pending FIXPA lane-pa" "$out"
merges_after=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
[ "$merges_before" = "$merges_after" ] && report "partial read + pending row: gh pr merge was NOT called" 0 || report "partial read + pending row: the queue must not merge" 1

# LOOP438: the verdict rows that only reached the CI decision (partial reads, pending status, knob parsing/caps/floors, grace and
# require arms, unavailable+require) are asserted on the function in tests/check-merge-queue-ci.sh; the rows here stay end-to-end.
# (b) pending on the first read, pass on the second -> polled, merged
_ci_reset
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
printf '[{"name":"test-linux","bucket":"pass"},{"name":"validate","bucket":"skipping"}]' > "$gh_state/pr-checks-then.json"
_ci_lane FIXQ lane-q with-card
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_MERGE_CITIMEOUTMINUTES=1 "$mq" process-one 2>&1); rc=$?
check_rc "ci pending->pass (merge.ciTimeoutMinutes=1): merges (exit 0)" 0 "$rc"
calls=$(cat "$gh_state/pr-checks-calls" 2>/dev/null || echo 0)
[ "$calls" -ge 2 ] && report "ci pending->pass: the checks were polled (>= 2 reads, got $calls)" 0 || report "ci pending->pass: expected >= 2 checks reads, got $calls" 1
[ -f "$work/kanban/done/FIXQ-x.md" ] && report "ci pending->pass: ship-finish moved the card to done/" 0 || report "ci pending->pass: FIXQ should be in kanban/done" 1
check_contains "ci pending->pass: vsm mark carries state=pass" '"state":"pass"' "$(cat "$VSM_LOG")"

# (c) pending under the DEFAULT (merge.ciTimeoutMinutes=0: look once) ->
# exit 17 at once, lane ci-wait with the proven trio recorded, no merge.
_ci_reset
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_ci_lane FIXR lane-r with-card
merges_before=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
t0=$(date -u +%s)
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    "$mq" process-one 2>&1); rc=$?
t1=$(date -u +%s)
check_rc "ci pending (default timeout 0): exits 17" 17 "$rc"
[ $(( t1 - t0 )) -le 20 ] && report "ci pending: the default never sleeps (took $(( t1 - t0 ))s)" 0 || report "ci pending: expected no wait under timeout 0, took $(( t1 - t0 ))s" 1
check_contains "ci pending: names the card and the remedy" "ci-pending FIXR lane-r -- PR #42 checks still running" "$out"
check_contains "ci pending: says re-add" "re-add on a later pass" "$out"
case "$out" in *"after 0m"*) report "ci pending: no 'after 0m' in the message" 1 ;; *) report "ci pending: no 'after 0m' in the message" 0 ;; esac
merges_after=$(grep -c '^pr merge' "$gh_state/calls.log" 2>/dev/null || echo 0)
[ "$merges_before" = "$merges_after" ] && report "ci pending: gh pr merge was NOT called" 0 || report "ci pending: the queue must not merge while checks run" 1
lane_line=$(cd "$work" && "$lane" get FIXR)
check_contains "ci pending: lane -> ci-wait" '"state":"ci-wait"' "$lane_line"
check_contains "ci pending: lane records the PR for the later pass" '"pr":42' "$lane_line"
lane_r_src=$(git -C "$work" rev-parse lane-r)
lane_r_head=$(git -C "$work" rev-parse origin/lane-r)
lane_r_base=$(git -C "$work" rev-parse origin/main)
check_contains "ci pending: lane records src (the local tip it took)" "\"src\":\"$lane_r_src\"" "$lane_line"
check_contains "ci pending: lane records head (the pushed, rebased head)" "\"head\":\"$lane_r_head\"" "$lane_line"
check_contains "ci pending: lane records base (origin/main it rebased onto)" "\"base\":\"$lane_r_base\"" "$lane_line"
[ ! -d "$work/.claude/worktrees/mq-FIXR" ] && report "ci pending: integration worktree removed" 0 || report "ci pending: mq worktree should be gone" 1

# (c2) cheap re-entry: nothing moved, checks now pass -> re-add goes straight
# to the checks read (no gate run, no second receipt comment) and merges.
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
rm -f "$gh_state/pr-checks-calls"
progress_syncs_before=$(pp_syncs FIXR)
gate_runs_before=$(grep -c "at $lane_r_head" "$GATE_LOG" 2>/dev/null); gate_runs_before=${gate_runs_before:-0}
comments_before=$(grep -c '^pr comment 42 --body-file' "$gh_state/calls.log" 2>/dev/null); comments_before=${comments_before:-0}
[ "$gate_runs_before" = 1 ] && report "re-entry: (precondition) the first pass ran the gate once on the pushed head (LOOP384)" 0 || report "re-entry: (precondition) expected exactly 1 gate run at $lane_r_head before re-entry, got $gate_runs_before" 1
run_mq add FIXR lane-r >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    "$mq" process-one 2>&1); rc=$?
check_rc "re-entry: the re-added ci-wait lane merges (exit 0)" 0 "$rc"
check_contains "re-entry: announces the fast path" "re-entered from ci-wait (PR #42, head and base unchanged)" "$out"
gate_runs_after=$(grep -c "at $lane_r_head" "$GATE_LOG" 2>/dev/null); gate_runs_after=${gate_runs_after:-0}
[ "$gate_runs_before" = "$gate_runs_after" ] && report "re-entry: the local gate did NOT run again" 0 || report "re-entry: the gate must not re-run when nothing moved ($gate_runs_before -> $gate_runs_after)" 1
comments_after=$(grep -c '^pr comment 42 --body-file' "$gh_state/calls.log" 2>/dev/null); comments_after=${comments_after:-0}
[ "$comments_before" = "$comments_after" ] && report "re-entry: the receipt was NOT re-attached (no duplicate PR comment)" 0 || report "re-entry: a re-entry must not post a second receipt ($comments_before -> $comments_after)" 1
[ "$(cat "$gh_state/pr-checks-calls" 2>/dev/null || echo 0)" -ge 1 ] && report "re-entry: the checks were read" 0 || report "re-entry: expected a checks read" 1
progress_syncs_after=$(pp_syncs FIXR)
[ "$progress_syncs_after" -gt "$progress_syncs_before" ] && report "re-entry: the ci re-entry call site syncs the progress block (sync FIXR 42)" 0 || report "re-entry: expected a 'sync FIXR 42' call ($progress_syncs_before -> $progress_syncs_after)" 1
check_contains "re-entry: vsm ci_reentry mark emitted" '"phase":"ci_reentry"' "$(cat "$VSM_LOG")"
[ -f "$work/kanban/done/FIXR-x.md" ] && report "re-entry: ship-finish moved the card to done/" 0 || report "re-entry: FIXR should be in kanban/done" 1
lane_line=$(cd "$work" && "$lane" get FIXR)
check_contains "re-entry: lane -> merged" '"state":"merged"' "$lane_line"

# (c3) a ci-wait lane whose branch MOVED takes the full path again (gate
# re-runs on the new tip) and, checks passing, merges.
_ci_reset
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_ci_lane FIXV lane-v with-card
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    "$mq" process-one 2>&1); rc=$?
check_rc "moved-branch: first pass parks in ci-wait (exit 17)" 17 "$rc"
git -C "$work" checkout -q lane-v
printf 'more\n' >> "$work/src/lane-v.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane v: another commit"
git -C "$work" checkout -q main
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
gate_runs_before=$(grep -c . "$GATE_LOG" 2>/dev/null); gate_runs_before=${gate_runs_before:-0}
run_mq add FIXV lane-v >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    "$mq" process-one 2>&1); rc=$?
check_rc "moved-branch: the re-add merges (exit 0)" 0 "$rc"
case "$out" in *"re-entered from ci-wait"*) report "moved-branch: the fast path is NOT taken when the tip moved" 1 ;; *) report "moved-branch: the fast path is NOT taken when the tip moved" 0 ;; esac
gate_runs_after=$(grep -c . "$GATE_LOG" 2>/dev/null); gate_runs_after=${gate_runs_after:-0}
[ "$gate_runs_after" -gt "$gate_runs_before" ] && report "moved-branch: the gate ran again on the new tip" 0 || report "moved-branch: expected another gate run ($gate_runs_before -> $gate_runs_after)" 1

# (c4) LOOP384: one gate run per head across a pass, a CI wait and a FULL-path re-entry. The lane is current with
# main (no rebase, so the pushed head is the lane's own tip); the re-entry is forced off the fast path by a lost
# trio, so it reaches merge-gate.sh, which finds the stamp for exactly that head and committed config and reuses it.
_ci_reset
printf -- '---\nid: FIXW\n---\n# FIXW -- one gate per head\n' > "$work/kanban/backlog/FIXW-x.md"
git -C "$work" add kanban/backlog/FIXW-x.md && git -C "$work" commit -q -m "FIXW card"
git -C "$work" push -q origin main
git -C "$work" fetch -q origin main
_ci_lane FIXW lane-w
lane_w_head=$(git -C "$work" rev-parse lane-w)
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$mq" process-one 2>&1); rc=$?
check_rc "LOOP384 (c4): the first pass parks in ci-wait (exit 17)" 17 "$rc"
w_runs=$(grep -c "at $lane_w_head" "$GATE_LOG" 2>/dev/null); w_runs=${w_runs:-0}
[ "$w_runs" = 1 ] && report "LOOP384 (c4): the pass ran the gate once on the head" 0 || report "LOOP384 (c4): expected 1 gate run at $lane_w_head, got $w_runs" 1
(cd "$work" && "$lane" set FIXW head=-) >/dev/null 2>&1
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
run_mq add FIXW lane-w >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$mq" process-one 2>&1); rc=$?
check_rc "LOOP384 (c4): the full-path re-entry merges (exit 0)" 0 "$rc"
case "$out" in *"re-entered from ci-wait"*) report "LOOP384 (c4): (precondition) the re-entry took the full path" 1 ;; *) report "LOOP384 (c4): (precondition) the re-entry took the full path" 0 ;; esac
w_runs=$(grep -c "at $lane_w_head" "$GATE_LOG" 2>/dev/null); w_runs=${w_runs:-0}
[ "$w_runs" = 1 ] && report "LOOP384 (c4): ...and still one gate run on that head (the stamp was reused)" 0 || report "LOOP384 (c4): the re-entry re-ran the gate on an unchanged head ($w_runs runs)" 1

# (d) no checks reported + merge.ciChecks=require -> exit 17 (LOOP438: the one end-to-end require row; no sleep at timeout 0)
_ci_reset
_ci_lane FIXS lane-s
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_MERGE_CICHECKS=require MAXINE_AGENTS_MERGE_CITIMEOUTMINUTES=0 "$mq" process-one 2>&1); rc=$?
check_rc "no checks + require: exits 17" 17 "$rc"
check_contains "no checks + require: says why" "reports no checks (none) and merge.ciChecks=require" "$out"
lane_line=$(cd "$work" && "$lane" get FIXS)
check_contains "no checks + require: lane -> ci-wait" '"state":"ci-wait"' "$lane_line"

# (e) no checks reported + the default (wait) -> merges, with the notice
_ci_reset
_ci_lane FIXT lane-t with-card
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "no checks + wait (default): merges (exit 0)" 0 "$rc"
check_contains "no checks + wait: prints the notice" "reports no CI checks (none); merging on the local gate alone (merge.ciChecks=wait)" "$out"
[ -f "$work/kanban/done/FIXT-x.md" ] && report "no checks + wait: card finalized" 0 || report "no checks + wait: FIXT should be in kanban/done" 1

# (e2) LOOP214: the checks are read over REST (check-runs + status for the head sha), never `gh pr checks`
# (GraphQL); a read that FAILS is "unavailable" (not "none"): wait merges with the notice (the require/unavailable hold is asserted in tests/check-merge-queue-ci.sh)
_ci_reset
: > "$gh_state/pr-checks-fail"
_ci_lane FIXT2 lane-t2 with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "checks read fails + wait: merges (exit 0)" 0 "$rc"
check_contains "checks read fails + wait: the notice says unavailable" "reports no CI checks (unavailable: REST checks read failed (rc=1)); merging on the local gate alone" "$out"
grep -q '^api repos/.*/commits/[0-9a-f]*/check-runs?per_page=100&page=1 ' "$gh_state/calls.log" \
    && report "checks read: REST check-runs read with explicit paging" 0 || report "checks read: expected a REST check-runs call (calls: $(tr '\n' '|' < "$gh_state/calls.log"))" 1
! grep -q '^pr checks' "$gh_state/calls.log" && report "checks read: gh pr checks (GraphQL) was never called" 0 || report "checks read: the queue must not call gh pr checks" 1
_ci_reset

# (f) merge.ciChecks=off -> never asks, merges over a canned red check
_ci_reset
printf '[{"name":"test-linux","bucket":"fail"}]' > "$gh_state/pr-checks.json"
_ci_lane FIXU lane-u with-card
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_MERGE_CICHECKS=off "$mq" process-one 2>&1); rc=$?
check_rc "ciChecks=off: merges (exit 0)" 0 "$rc"
[ ! -f "$gh_state/pr-checks-calls" ] && report "ciChecks=off: the checks were never read" 0 || report "ciChecks=off: the queue must not read checks when off" 1
case "$out" in
    *"ci-failed"*|*"no CI checks"*) report "ciChecks=off: no CI line in the output" 1 ;;
    *) report "ciChecks=off: no CI line in the output" 0 ;;
esac
_ci_reset

# =============================================================================
# LOOP136: the queue's inner `gh pr merge` is not seen by the PreToolUse hook,
# so the queue runs the same legs itself. (a) the merge pins the tested head;
# (b) no review stamp -> refused, exit 19, lane rework with the reason;
# (c) no merge stamp (gate.merge dirties the tree) -> refused.
# =============================================================================
_ci_reset
_ci_lane FIXL136A lane-v with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "LOOP136 (a): stamped by the queue, pinned merge -> exit 0" 0 "$rc"
mline=$(grep '^pr merge' "$gh_state/calls.log" | head -1)
case "$mline" in
    *"--match-head-commit "[0-9a-f]*) report "LOOP136 (a): gh pr merge carries --match-head-commit <mq_head> ($mline)" 0 ;;
    *) report "LOOP136 (a): gh pr merge must carry --match-head-commit (got: $mline)" 1 ;;
esac
_ci_reset
_ci_lane FIXL136B lane-w with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green","review-clean"]' "$mq" process-one 2>&1); rc=$?
check_rc "LOOP136 (b): no review stamp -> exit 19" 19 "$rc"
check_contains "LOOP136 (b): names the review reason" "review panel not clean" "$out"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP136 (b): gh pr merge must not run" 1 || report "LOOP136 (b): gh pr merge never ran" 0
lane_line=$(cd "$work" && "$lane" get FIXL136B)
check_contains "LOOP136 (b): lane -> rework with the reason" '"state":"rework"' "$lane_line"
check_contains "LOOP136 (b): lane progress carries the reason" "merge refused" "$lane_line"
grep -q '^No review stamp for this head, so no older faults or Notes are shown\.$' "$gh_state/comment-body"
report "LOOP692: the receipt posted for a head without a review stamp says so" $?
# (b2) LOOP692: a lane reviewed at its own tip is rebuilt by the queue: the stamp is on the new head before the receipt is built,
# so the posted comment holds the older fault, and the review leg passes on the carried stamp
_ci_reset
rm -f "$gh_state/comment-body"
_ci_lane FIXL692A lane-l692 with-card
l692_tip=$(git -C "$work" rev-parse lane-l692)
for p in correctness spec; do
    printf '## review-%s -- FIXL692A @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Older faults\n- O1 an old fault, says %s -- a.c:1 -- Proof: ran it -- Fix: y\n' \
        "$p" "$(printf '%s' "$l692_tip" | cut -c1-7)" "$p" > "$tmp/l692-$p.md"
done
(cd "$work" && "$plugin_root/scripts/review-stamp.sh" write --head "$l692_tip" --base "$(git rev-parse origin/main)" --card FIXL692A \
    --pass correctness="$tmp/l692-correctness.md" --pass spec="$tmp/l692-spec.md") >/dev/null 2>&1
report "LOOP692: (fixture) the lane's own tip has a clean review stamp" $?
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green","review-clean"]' "$mq" process-one 2>&1); rc=$?
check_rc "LOOP692: the rebuilt lane merges on its carried stamp" 0 "$rc"
grep -q '^pr merge' "$gh_state/calls.log" && ! grep -q "match-head-commit $l692_tip" "$gh_state/calls.log"
report "LOOP692: (fixture) the merged head is not the reviewed tip" $?
grep -q '^    - O1 an old fault, says correctness -- ' "$gh_state/comment-body" && grep -q '^    - O1 an old fault, says spec -- ' "$gh_state/comment-body"
report "LOOP692: the posted receipt of a rebuilt head holds the older faults of each pass" $?
rm -rf "${work:?}/.claude/.pr-checks/review-"*.json "${work:?}/.claude/.pr-checks/reviews"
_ci_reset
_ci_lane FIXL136C lane-x with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_GATE_MERGE=false "$mq" process-one 2>&1); rc=$?
check_rc "LOOP136 (c): merge-gate.sh red (gate.merge fails) -> exit 11, never merged" 11 "$rc"
check_contains "LOOP136 (c): names the merge-gate" "gate-failed FIXL136C lane-x (merge-gate)" "$out"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP136 (c): gh pr merge must not run" 1 || report "LOOP136 (c): gh pr merge never ran" 0
lane_line=$(cd "$work" && "$lane" get FIXL136C)
check_contains "LOOP136 (c): lane -> rework" '"state":"rework"' "$lane_line"
_ci_reset

# (c2) R4 item 3: a gate that itself exits 2 is a RED gate (exit 11, rework), not a
# usage error -- only merge-gate.sh's reserved 64 means "could not run"
_ci_reset
_ci_lane FIXL136E lane-e2 with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_GATE_MERGE='exit 2' "$mq" process-one 2>&1); rc=$?
check_rc "LOOP136 (c2): gate exits 2 -> merge-queue exit 11" 11 "$rc"
lane_line=$(cd "$work" && "$lane" get FIXL136E)
check_contains "LOOP136 (c2): lane -> rework (not queued)" '"state":"rework"' "$lane_line"
_ci_reset

# (c3) LOOP384: the gate log cannot be written (a directory sits at its path) -> still exit 11, the fallback
# message, and no shell error line ("Is a directory") leaks into the output
_ci_lane FIXL384S lane-s3 with-card
mkdir -p "$work/.git/maxine-agents/swarm/gate-FIXL384S.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true MAXINE_AGENTS_GATE_MERGE=false "$mq" process-one 2>&1); rc=$?
check_rc "LOOP384 (c3): unwritable gate log, red gate -> exit 11" 11 "$rc"
check_contains "LOOP384 (c3): the fallback message" "gate-failed FIXL384S lane-s3 (merge-gate) -- output not saved; last line:" "$out"
case "$out" in
    *"Is a directory"*) report "LOOP384 (c3): the shell's own error line leaked: $out" 1 ;;
    *) report "LOOP384 (c3): no shell error line in the output" 0 ;;
esac
rm -rf "${work:?}/.git/maxine-agents/swarm/gate-FIXL384S.log"
_ci_reset

# (d) item 11: a refusal because main changed a path outside merge.allowedDrift is transient -> lane queued, exit 14
# (re-add), NOT rework/19. The gate itself advances origin/main with a code
# commit after the queue's rebase, so the guard's main-current leg refuses.
adv="$tmp/adv"; git clone -q "$origin" "$adv"
git -C "$adv" config user.email t@example.com; git -C "$adv" config user.name adv
cat > "$tmp/gate-advance.sh" <<EOF
#!/bin/bash
git -C "$adv" pull -q --rebase origin main
echo x >> "$adv/src/adv.txt"
git -C "$adv" add -A && git -C "$adv" commit -q -m adv && git -C "$adv" push -q origin HEAD:main
exit 0
EOF
chmod +x "$tmp/gate-advance.sh"
_ci_reset
_ci_lane FIXL136D lane-d1 with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST="$tmp/gate-advance.sh" "$mq" process-one 2>&1); rc=$?
check_rc "LOOP136 (d): main moved after the gate -> exit 14 (re-add)" 14 "$rc"
check_contains "LOOP136 (d): says deferred, naming behind-main" "merge-deferred FIXL136D" "$out"
lane_line=$(cd "$work" && "$lane" get FIXL136D)
check_contains "LOOP136 (d): lane -> queued, not rework" '"state":"queued"' "$lane_line"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP136 (d): gh pr merge must not run" 1 || report "LOOP136 (d): gh pr merge never ran" 0
_ci_reset

# =============================================================================
# 15. #211: on a fork whose origin has an upstream parent, gh resolves its
# default repository to the PARENT, so every PR call must pin -R <origin
# slug> (the CODE repo). The fixture's origin URL says https://github.com/
# fork-owner/proj.git while an insteadOf rewrite keeps the real push/fetch on
# the local bare repo. Every PR call the queue makes -- and the receipt,
# ship-finish and verify-merged steps it drives -- carries the pin; the REST
# confirm after a failed merge goes through GH_REPO.
# =============================================================================
_ci_reset
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
git -C "$work" remote set-url origin "https://github.com/fork-owner/proj.git"
git -C "$work" config "url.$origin.insteadOf" "https://github.com/fork-owner/proj.git"
gh_wrap="$tmp/gh-wrap"; mkdir -p "$gh_wrap"
cat > "$gh_wrap/gh" <<WEOF
#!/bin/bash
printf 'GH_REPO=%s %s\n' "\${GH_REPO:-}" "\$*" >> "$tmp/gh-env.log"
# the first "does this branch have a PR yet?" lookup (the REST pulls list for the branch, LOOP213)
# finds none, so the queue runs \`gh pr create\`; every later call reaches the shared fake
case "\$*" in
    "api repos/fork-owner/proj/pulls?"*"head=fork-owner%3Alane-fork"*)
        [ -f "$tmp/pv-seen" ] || { : > "$tmp/pv-seen"; : > "$gh_state/pr-absent"; } ;;
esac
exec "$gh_bin/gh" "\$@"
WEOF
chmod +x "$gh_wrap/gh"
: > "$tmp/gh-env.log"
_ci_lane FIXFORK lane-fork with-card
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_wrap:$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "fork: process-one merges (exit 0)" 0 "$rc"
for want_call in \
    '^pr create -R fork-owner/proj --title ' \
    '^api repos/fork-owner/proj/pulls?state=open&per_page=100&head=fork-owner%3Alane-fork&page=1 ' \
    '^pr edit 42 -R fork-owner/proj --add-label ' \
    '^pr comment 42 -R fork-owner/proj --body-file ' \
    '^api repos/fork-owner/proj/commits/[0-9a-f]*/check-runs?per_page=100&page=1 ' \
    '^pr merge lane-fork -R fork-owner/proj --squash ' \
    '^api repos/fork-owner/proj/pulls/42 ' ; do
    grep -q -- "$want_call" "$gh_state/calls.log" 2>/dev/null \
        && report "fork: gh call pinned: $want_call" 0 \
        || report "fork: expected a gh call matching [$want_call] (calls: $(tr '\n' '|' < "$gh_state/calls.log"))" 1
done
# no repo-scoped gh call may run unpinned (label/auth calls are repo-less)
unpinned=$(grep -E '^pr ' "$gh_state/calls.log" | grep -v -- ' -R fork-owner/proj' || true)
[ -z "$unpinned" ] && report "fork: no gh pr call ran without -R fork-owner/proj" 0 || report "fork: unpinned gh pr call(s): $unpinned" 1
# LOOP213: the PR reads are REST and pinned to the origin slug too: the lane lookup, verify-merged's state and ship-finish's head
n_pr=$(grep -c '^api repos/fork-owner/proj/pulls/42 ' "$gh_state/calls.log" 2>/dev/null)
[ "${n_pr:-0}" -ge 2 ] && report "fork: verify-merged's state read and ship-finish's head read both pin fork-owner/proj (REST, $n_pr reads)" 0 || report "fork: expected >= 2 REST reads of pulls/42 in fork-owner/proj (got ${n_pr:-0})" 1
unpinned_rest=$(grep -E '^api repos/[^{]' "$gh_state/calls.log" | grep -E '/pulls[/?]' | grep -v '^api repos/fork-owner/proj/' || true)
[ -z "$unpinned_rest" ] && report "fork: no REST PR read ran against another repository" 0 || report "fork: REST PR read(s) off the origin slug: $unpinned_rest" 1

# the REST confirm after a merge that reports failure (but landed) is pinned too
_ci_reset
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
: > "$gh_state/pr-merge-fail-merged"
_ci_lane FIXFORK2 lane-fork2 with-card
: > "$tmp/gh-env.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_wrap:$gh_bin:$PATH" KANBAN_SOURCE=files \
    MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
check_rc "fork: merge-failed-but-merged still continues (exit 0)" 0 "$rc"
grep -q '^GH_REPO=fork-owner/proj api repos/{owner}/{repo}/pulls/42 ' "$tmp/gh-env.log" \
    && report "fork: the REST merged-confirm runs with GH_REPO=fork-owner/proj" 0 \
    || report "fork: expected 'api repos/{owner}/{repo}/pulls/42' under GH_REPO=fork-owner/proj (log: $(tr '\n' '|' < "$tmp/gh-env.log"))" 1
_ci_reset
git -C "$work" remote set-url origin "$origin"
git -C "$work" config --unset "url.$origin.insteadOf"

# =============================================================================
# 16. LOOP213: the lane's PR number is read over REST (`gh pr view` is GraphQL and is refused: the fake
# exits 9). Three failure shapes of the lookup: a failed read (502), a truncated page (the list lost its
# end marker -- the lib refuses a partial list) and a PR that is not there (and cannot be created). In each
# the queue has no PR number, exactly as when `gh pr view` failed: it finalizes nothing (no ship-finish, no
# done-move), reports "no PR plane" (exit 15) and leaves the lane pushed.
# =============================================================================
_l213_wrap="$tmp/gh-l213"; mkdir -p "$_l213_wrap"
cat > "$_l213_wrap/gh" <<WEOF
#!/bin/bash
# L213_MODE: truncate -> the REST pulls list loses its last line; nocreate -> \`pr create\` fails
case "\${L213_MODE:-}:\$*" in
    truncate:"api repos/"*"/pulls?"*) "$gh_bin/gh" "\$@" | sed '\$d'; exit 0 ;;
    nocreate:"pr create"*) printf '%s\n' "\$*" >> "$gh_state/calls.log"; echo "fake-gh: pr create refused (canned)" >&2; exit 1 ;;
esac
exec "$gh_bin/gh" "\$@"
WEOF
chmod +x "$_l213_wrap/gh"
_l213_case() { # _l213_case <label> <card> <branch> <mode> [state-file-to-touch]
    _ci_reset
    rm -f "$gh_state/pulls-fail"
    git -C "$work" checkout -q main
    _ci_lane "$2" "$3" with-card
    case "${5:-}" in "") ;; *) : > "$gh_state/$5" ;; esac
    case "$4" in nocreate) : > "$gh_state/pr-absent" ;; *) rm -f "$gh_state/pr-absent" ;; esac
    : > "$gh_state/calls.log"
    out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" L213_MODE="$4" PATH="$_l213_wrap:$gh_bin:$PATH" KANBAN_SOURCE=files \
        MAXINE_AGENTS_GATE_TEST=true "$mq" process-one 2>&1); rc=$?
    check_rc "LOOP213 $1: no PR number -> exit 15 (no PR plane)" 15 "$rc"
    check_contains "LOOP213 $1: says the branch is PUSHED, not merged" "PUSHED, not merged" "$out"
    [ -f "$work/kanban/done/$2-x.md" ] && report "LOOP213 $1: the card must not be moved to done" 1 || report "LOOP213 $1: the card was not moved to done" 0
    grep -qE '^pr (view|list)' "$gh_state/calls.log" 2>/dev/null && report "LOOP213 $1: no GraphQL pr view|list call" 1 || report "LOOP213 $1: no GraphQL pr view|list call was made" 0
    lane_line=$(cd "$work" && "$lane" get "$2")
    check_contains "LOOP213 $1: lane -> pushed" '"state":"pushed"' "$lane_line"
    rm -f "$gh_state/pulls-fail" "$gh_state/pr-absent"
}
_l213_case "a failed read" FIXL213A lane-l213a none pulls-fail
_l213_case "a truncated page" FIXL213B lane-l213b truncate
_l213_case "a missing PR" FIXL213C lane-l213c nocreate
_ci_reset

# =============================================================================
# 16. LOOP231: the queue probes the committed config once, before its first
# merge-time knob read, and HOLDS the PR (exit 16, lane human-gate) when git
# cannot answer -- never falling back to the on-disk defaults.json, which is
# the PR branch's own copy when the plugin root is the checkout. Here the
# plugin's defaults.json is vendored inside $work (committed on main as the
# shipped copy: risk.gate advisory, merge.ciChecks wait); the working tree's
# copy -- the branch's -- says risk.gate off and merge.ciChecks off. Faults come
# from a PATH-shimmed git (the shape tests/check-merge-knobs-committed.sh
# uses): it fails every call whose argv holds $FAIL_GIT_ON, all but the first
# when $FAIL_GIT_SKIP_FIRST names a marker file. merge-gate.sh (run by the
# queue, in the same directory) probes first, so the queue's own probe is the
# second defaults.json read.
# =============================================================================
real_git=$(command -v git)
mq_gshim="$tmp/mq-gitshim"; mkdir -p "$mq_gshim"
cat > "$mq_gshim/git" <<EOF
#!/bin/bash
[ -z "\${GIT_CALL_LOG:-}" ] || echo "\$*" >> "\$GIT_CALL_LOG"
if [ -n "\${FAIL_GIT_ON:-}" ]; then
    case " \$* " in
        *"\$FAIL_GIT_ON"*)
            if [ -n "\${FAIL_GIT_SKIP_FIRST:-}" ] && [ ! -e "\$FAIL_GIT_SKIP_FIRST" ]; then
                : > "\$FAIL_GIT_SKIP_FIRST"
            else
                echo "\${FAIL_GIT_MSG:-fatal: cannot fork: Resource temporarily unavailable}" >&2; exit "\${FAIL_GIT_RC:-128}"
            fi ;;
    esac
fi
exec "$real_git" "\$@"
EOF
chmod +x "$mq_gshim/git"
git -C "$work" checkout -q main
# the scenarios above leave the local main diverged from origin's: start this one from origin's main
git -C "$work" fetch -q origin main && git -C "$work" reset -q --hard refs/remotes/origin/main
mkdir -p "$work/plugins/maxine-agents"
cat "$plugin_root/defaults.json" > "$work/plugins/maxine-agents/defaults.json"
git -C "$work" add plugins/maxine-agents/defaults.json && git -C "$work" commit -q -m "main: the plugin's defaults.json vendored"
git -C "$work" push -q origin main
mq231_branch_copy() {   # the branch's on-disk copy: risk.gate off, merge.ciChecks off (uncommitted)
    sed -e 's/"gate": "advisory"/"gate": "off"/' -e 's/"ciChecks": "wait"/"ciChecks": "off"/' "$plugin_root/defaults.json" > "$tmp/mq231-defaults.json"
    cat "$tmp/mq231-defaults.json" > "$work/plugins/maxine-agents/defaults.json"
}
mq231() {   # mq231 <env...> -- process-one with the plugin root inside $work, through the git shim
    (cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$mq_gshim:$gh_bin:$PATH" KANBAN_SOURCE=files \
        CLAUDE_PLUGIN_ROOT="$work/plugins/maxine-agents" "$@" "$mq" process-one 2>&1)
}
# (a) the full path: merge-gate.sh's read goes through, the queue's own probe fails -> held, never merged
_ci_reset
_ci_lane FIX231A lane-231a with-card
mq231_branch_copy
grep -q '"gate": "off"' "$work/plugins/maxine-agents/defaults.json"; report "LOOP231 (fixture) the branch's on-disk defaults.json says risk.gate off" $?
: > "$gh_state/calls.log"; rm -f "$tmp/mq231-skip"
out=$(mq231 FAIL_GIT_ON="plugins/maxine-agents/defaults.json" FAIL_GIT_SKIP_FIRST="$tmp/mq231-skip"); rc=$?
check_rc "LOOP231 (a): a failing committed defaults.json read HOLDS the PR (exit 16)" 16 "$rc"
check_contains "LOOP231 (a): the held line names the read and git's error" "the committed defaults.json could not be read (fatal: cannot fork" "$out"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP231 (a): gh pr merge must not run" 1 || report "LOOP231 (a): gh pr merge never ran" 0
check_contains "LOOP231 (a): lane -> human-gate" '"state":"human-gate"' "$(cd "$work" && "$lane" get FIX231A)"
grep -q '^pr edit .*--add-label risk:H' "$gh_state/calls.log" 2>/dev/null \
    && report "LOOP231 (a): the held PR is labelled risk:H" 0 || report "LOOP231 (a): expected a risk:H label on the held PR" 1
git -C "$work" checkout -q -- plugins/maxine-agents/defaults.json
# (b) healthy git, same branch copy: main's committed knobs judge (advisory: classified, merged), as before
_ci_reset
_ci_lane FIX231B lane-231b with-card
mq231_branch_copy
: > "$gh_state/calls.log"
out=$(mq231); rc=$?
check_rc "LOOP231 (b): healthy git merges as before (exit 0)" 0 "$rc"
check_contains "LOOP231 (b): ...classified (main's committed risk.gate advisory, not the branch's off)" "risk_tier" "$(grep FIX231B "$VSM_LOG")"
git -C "$work" checkout -q -- plugins/maxine-agents/defaults.json
# (c) the ci-wait fast path reads merge.ciChecks first: a healthy first pass parks in ci-wait (main's wait, not the
# branch's off); the re-entry under a failing git is held, never merged on the branch's ciChecks=off
_ci_reset
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_ci_lane FIX231C lane-231c with-card
mq231_branch_copy
out=$(mq231); rc=$?
check_rc "LOOP231 (c): healthy first pass parks in ci-wait (exit 17: main's committed ciChecks, not the branch's off)" 17 "$rc"
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
run_mq add FIX231C lane-231c >/dev/null
: > "$gh_state/calls.log"
out=$(mq231 FAIL_GIT_ON="plugins/maxine-agents/defaults.json"); rc=$?
check_contains "LOOP231 (c): the re-entry takes the fast path" "re-entered from ci-wait" "$out"
check_rc "LOOP231 (c): ...and a failing committed defaults.json read HOLDS it (exit 16)" 16 "$rc"
check_contains "LOOP231 (c): the held line names the read" "the committed defaults.json could not be read" "$out"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP231 (c): gh pr merge must not run" 1 || report "LOOP231 (c): gh pr merge never ran" 0
check_contains "LOOP231 (c): lane -> human-gate" '"state":"human-gate"' "$(cd "$work" && "$lane" get FIX231C)"
# held as the full path holds it: tier H (not the first pass's L), the risk:H label
check_contains "LOOP231 (c): the held lane records tier H, not the first pass's tier" '"tier":"H"' "$(cd "$work" && "$lane" get FIX231C)"
grep -q '^pr edit .*--add-label risk:H' "$gh_state/calls.log" 2>/dev/null \
    && report "LOOP231 (c): the held PR is labelled risk:H" 0 || report "LOOP231 (c): expected a risk:H label on the held PR" 1
git -C "$work" checkout -q -- plugins/maxine-agents/defaults.json
# (e) a STEADY fault (no skip-first): merge-gate.sh probes first and exits 64, so the queue exits 14 with the lane
# queued -- retried on a later pass, never merged
_ci_reset
_ci_lane FIX231E lane-231e with-card
mq231_branch_copy
: > "$gh_state/calls.log"
out=$(mq231 FAIL_GIT_ON="plugins/maxine-agents/defaults.json"); rc=$?
check_rc "LOOP231 (e): a steady defaults.json fault exits 14 via merge-gate's 64" 14 "$rc"
check_contains "LOOP231 (e): ...naming merge-gate's read" "merge-gate.sh could not run: merge-gate: cannot read the committed defaults.json" "$out"
check_contains "LOOP231 (e): lane -> queued" '"state":"queued"' "$(cd "$work" && "$lane" get FIX231E)"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP231 (e): gh pr merge must not run" 1 || report "LOOP231 (e): gh pr merge never ran" 0
git -C "$work" checkout -q -- plugins/maxine-agents/defaults.json
_ci_reset
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_ci_lane FIX231D lane-231d with-card
: > "$gh_state/calls.log"
out=$(mq231 _DL_COMMITTED_CACHE_KEY="$work" _DL_COMMITTED_CACHE_RC=0 _DL_COMMITTED_CACHE_NOREPO= _DL_COMMITTED_CACHE_JSON='{"risk":{"gate":"off"},"merge":{"ciChecks":"off"}}' _DL_COMMITTED_CACHE_SEL1=refs/heads/main _DL_COMMITTED_CACHE_SEL2=refs/remotes/origin/main); rc=$?
check_rc "LOOP231 (d): a planted memo cache is not served: main's ciChecks=wait parks it (exit 17)" 17 "$rc"
pm="pr m""erge"; grep -q "^$pm" "$gh_state/calls.log" 2>/dev/null && report "LOOP231 (d): merged" 1 || report "LOOP231 (d): not merged" 0
_ci_reset

# LOOP271: an unresolvable default branch (rc 2: git cannot answer) HOLDS the lane -- exit 14, lane queued, the error
# reported -- instead of guessing "main"; a healthy git still merges (rc 0/1 paths unchanged)
_ci_reset
_ci_lane FIX271A lane-271a with-card
: > "$gh_state/calls.log"
mq271_calls="$tmp/mq271-calls.log"; : > "$mq271_calls"
out=$(mq231 FAIL_GIT_ON=" symbolic-ref " GIT_CALL_LOG="$mq271_calls"); rc=$?
check_rc "LOOP271: an unresolvable default branch holds the lane (exit 14)" 14 "$rc"
grep -q 'worktree add' "$mq271_calls" && report "LOOP271: the hold comes before any integration worktree is created" 1 || report "LOOP271: the hold comes before any integration worktree is created (merge-gate never ran)" 0
check_contains "LOOP271: ...reporting that it could not resolve the default branch, with git's error" "cannot resolve the default branch (fatal: cannot fork" "$out"
check_contains "LOOP271: ...lane queued for a later pass" '"state":"queued"' "$(cd "$work" && "$lane" get FIX271A)"
grep -q '^pr merge' "$gh_state/calls.log" 2>/dev/null && report "LOOP271: gh pr merge must not run" 1 || report "LOOP271: gh pr merge never ran" 0
_ci_reset
_ci_lane FIX271B lane-271b with-card
out=$(mq231); rc=$?
check_rc "LOOP271: with a healthy git the same lane still merges (exit 0)" 0 "$rc"
_ci_reset

# LOOP272: the same fixture as a git clone -o upstream (its only remote renamed): the default branch is fetched into
# refs/remotes/upstream/<def>, the lane is pushed to upstream (its push remote: no pushRemote / pushDefault set), and
# the lane merges -- never a fetch or push of origin, which does not exist here ("push failed", exit 14)
_ci_lane FIX272 lane-272 with-card
_ci_lane FIX272P lane-272p with-card   # queued behind FIX272; processed second, below
git -C "$work" remote rename origin upstream
mq272_calls="$tmp/mq272-calls.log"; : > "$mq272_calls"
out=$(mq231 GIT_CALL_LOG="$mq272_calls"); rc=$?
# (ship-finish's claim release still reads claim/<id> on origin -- claim-card.sh's own remote, outside this card --
# so the run's tail fails there; the merge itself is what this row pins)
case "$out" in *"push failed"*) r=1 ;; *"PR #42 is MERGED"*) r=0 ;; *) r=1 ;; esac
report "LOOP272: a -o upstream clone pushes and merges the lane, never 'push failed' (rc $rc; ${out:0:120})" "$r"
grep -q 'fetch -q -- upstream +refs/heads/main:refs/remotes/upstream/main' "$mq272_calls"
report "LOOP272: ...the default branch is fetched from upstream into refs/remotes/upstream/main" $?
grep -q 'push --force-with-lease -- upstream HEAD:refs/heads/lane-272' "$mq272_calls"
report "LOOP272: ...the lane is pushed to upstream" $?
grep -Eq '(fetch|push)( -q| --force-with-lease(=[^ ]*)?)* (-- )?origin( |$)' "$mq272_calls" && r=1 || r=0
report "LOOP272: ...origin is never fetched or pushed" "$r"
# branch.<lane>.pushRemote names the lane's push remote (a name starting with '-' holds the lane, never reaches git)
git -C "$work" config "branch.lane-272p.pushRemote" "-oops"
: > "$mq272_calls"
out=$(mq231 GIT_CALL_LOG="$mq272_calls"); rc=$?
check_rc "LOOP272: a push remote starting with '-' holds the lane (exit 14)" 14 "$rc"
check_contains "LOOP272: ...naming it" "push remote starts with '-'" "$out"
grep -q -- 'push .*-oops' "$mq272_calls" && r=1 || r=0
report "LOOP272: ...and it never reaches git push" "$r"
git -C "$work" config --unset "branch.lane-272p.pushRemote"
git -C "$work" remote rename upstream origin
_ci_reset

# LOOP236: the ci-wait fast path reads the lane's src/head/base/pr/tier in the C locale. Under a
# UTF-8 locale GNU sed's . does not match an invalid byte, so one \377 in the lane's progress made
# every read miss and the re-entry silently took the full path (fails closed, but wasteful).
utf=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
done
if [ -n "$utf" ]; then
    _ci_reset
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    _ci_lane FIX236 lane-236 with-card
    out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
        "$mq" process-one 2>&1); rc=$?
    check_rc "LOOP236: first pass parks in ci-wait (exit 17)" 17 "$rc"
    pv=$(printf 'p\377X'); pv="${pv%X}"
    (cd "$work" && "$lane" set FIX236 "progress=$pv") >/dev/null
    printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
    run_mq add FIX236 lane-236 >/dev/null
    out=$(cd "$work" && LC_ALL="$utf" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
        "$mq" process-one 2>&1); rc=$?
    check_rc "LOOP236: invalid byte under $utf: the re-added lane merges (exit 0)" 0 "$rc"
    check_contains "LOOP236: invalid byte under $utf: the ci-wait fast path is still taken" "re-entered from ci-wait" "$out"
    _ci_reset
else
    echo "note - no UTF-8 locale on this host; skipping the LOOP236 invalid-byte row"
fi

# =============================================================================
# 17. A TERM mid-run (the gate still running, as a closed terminal or a killed
# tool call delivers it to the whole process group) leaves no mq-<card>
# worktree and no lock. The gate is a stub that marks its start and sleeps.
# =============================================================================
mqt_plugin="$tmp/mq-term-plugin"
cp -R "$plugin_root" "$mqt_plugin"
printf '#!/bin/bash\n: > "${MQ_TERM_MARK:?}"\nexec sleep 60\n' > "$mqt_plugin/scripts/merge-gate.sh"
chmod +x "$mqt_plugin/scripts/merge-gate.sh"
_ci_reset
_ci_lane FIXTERM lane-term
mqt_mark="$tmp/mq-term.mark"
rm -f "$mqt_mark"
( cd "$work" || exit 1
  exec env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files MQ_TERM_MARK="$mqt_mark" \
      perl -e 'setpgrp(0, 0); exec @ARGV' "$mqt_plugin/scripts/merge-queue.sh" process-one ) >/dev/null 2>&1 &
mqt_pid=$!
n=0
while [ ! -e "$mqt_mark" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
[ -e "$mqt_mark" ] && report "TERM: the run reached its gate with the integration worktree in place" 0 \
    || report "TERM: the run never reached its gate" 1
[ -d "$work/.claude/worktrees/mq-FIXTERM" ] && report "TERM: (fixture) mq-FIXTERM exists mid-run" 0 \
    || report "TERM: (fixture) mq-FIXTERM should exist mid-run" 1
mqt_wgd=$(git -C "$work/.claude/worktrees/mq-FIXTERM" rev-parse --absolute-git-dir 2>/dev/null)
[ -n "$mqt_wgd" ] && [ -f "$mqt_wgd/devloop-owned" ] && report "the mq-<card> worktree carries the loop's creation marker" 0 \
    || report "the mq-<card> worktree carries the loop's creation marker" 1
# LOOP676: the run lock is held by that run, the queue file's lock is not: an add goes in at once
out=$(run_mq add FIXQGATE lane-qgate); rc=$?
[ "$rc" = 0 ] && [ -d "$q_dir/merge.lock" ] && [ "$(cat "$q_dir/merge-queue.txt")" = "FIXQGATE	lane-qgate" ]
report "LOOP676: an add while a gate runs does not wait for the run (exit $rc)" $?
: > "$q_dir/merge-queue.txt"
kill -TERM -- "-$mqt_pid" 2>/dev/null
wait "$mqt_pid" 2>/dev/null
[ ! -d "$work/.claude/worktrees/mq-FIXTERM" ] && report "TERM: no mq-FIXTERM directory is left" 0 \
    || report "TERM: mq-FIXTERM directory left behind" 1
git -C "$work" worktree list --porcelain | grep -q "mq-FIXTERM" \
    && report "TERM: no mq-FIXTERM registration is left" 1 || report "TERM: no mq-FIXTERM registration is left" 0
mqt_gd=$(git -C "$work" rev-parse --absolute-git-dir 2>/dev/null)
[ -n "$mqt_gd" ] && [ ! -e "$mqt_gd/maxine-agents/swarm/merge.lock" ] \
    && report "TERM: the queue lock is released" 0 || report "TERM: the queue lock is released" 1

# =============================================================================
# 18. LOOP670: a lane whose tip is contained in origin/main (main moved by a squash of the lane's own first commit, so
# merging main into it changes nothing) is not rebased: the merge-gate stamp for its exact head is reused and nothing
# new is pushed. A lane main moved past still rebases. After the merge the squash commit (merge_commit_sha) must carry
# the tested head's tree outside merge.allowedDrift: equal, or only a memory sync more -> ship-finish; any other
# difference or an unreadable squash (each read twice) -> exit 20, card open, lane failed. A ci-wait lane re-enters on
# the fast path when main moved but its pushed head is contained in it.
# =============================================================================
l670_pushlog="$tmp/l670-push.log"
: > "$l670_pushlog"
printf '#!/bin/bash\nprintf "%%s %%s %%s\\n" "$1" "$2" "$3" >> "%s"\nexit 0\n' "$l670_pushlog" > "$origin/hooks/update"
chmod +x "$origin/hooks/update"
_l670_lane() { # _l670_lane <card> <branch> <squash|adds|current>: a lane of two commits, pushed and gated; then main moves
    local c="$1" b="$2"
    _ci_reset
    rm -f "$gh_state/squash-differs" "$gh_state/squash-sha" "$gh_state/squash-read-fail" "$gh_state/squash-extra" "$gh_state/squash-sha-once"
    printf -- '---\nid: %s\n---\n# %s -- contained head\n' "$c" "$c" > "$work/kanban/backlog/$c-x.md"
    git -C "$work" add "kanban/backlog/$c-x.md" && git -C "$work" commit -q -m "$c card"
    git -C "$work" push -q origin main
    git -C "$work" checkout -q -b "$b"
    printf '%s one\n' "$b" > "$work/src/$b-1.txt"; git -C "$work" add -- "src/$b-1.txt"; git -C "$work" commit -q -m "$b: one"
    printf '%s two\n' "$b" > "$work/src/$b-2.txt"; git -C "$work" add -- "src/$b-2.txt"; git -C "$work" commit -q -m "$b: two"
    git -C "$work" push -q origin "$b"
    l670_head=$(git -C "$work" rev-parse HEAD)
    git -C "$work" checkout -q main
    if [ "$3" != current ]; then
        (cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$_mq_pp_copy/scripts/merge-gate.sh" "$l670_head") >/dev/null 2>&1
        printf '%s one\n' "$b" > "$work/src/$b-1.txt"; git -C "$work" add -- "src/$b-1.txt"; git -C "$work" commit -q -m "squash of $b: one"
        if [ "$3" = adds ]; then printf 'more\n' > "$work/src/$b-main.txt"; git -C "$work" add -- "src/$b-main.txt"; git -C "$work" commit -q -m "main adds a file"; fi
        git -C "$work" push -q origin main
    fi
    git -C "$work" fetch -q origin
    : > "$mq_qf"   # this lane is the queue's only entry, whatever an earlier section left queued
    run_mq add "$c" "$b" >/dev/null
}
_l670_run() { out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$mq" process-one 2>&1); rc=$?; }
_l670_gates() { grep -c "at $1" "$GATE_LOG" 2>/dev/null || true; }

# (a) contained: no rebase, no second gate, nothing pushed; the squash carries the head's tree -> merged
_l670_lane FIXCH1 lane-ch1 squash
git -C "$work" merge-base --is-ancestor origin/main "$l670_head"; r=$?
report "LOOP670 (a): (fixture) origin/main is not an ancestor of the lane" "$([ "$r" -ne 0 ] && echo 0 || echo 1)"
g_before=$(_l670_gates "$l670_head")
[ "$g_before" = 1 ] && report "LOOP670 (a): (fixture) the head was gated once before the queue" 0 || report "LOOP670 (a): (fixture) expected 1 gate run at the head, got $g_before" 1
_l670_run
check_rc "LOOP670 (a): a contained lane merges (exit 0)" 0 "$rc"
grep -q "^pr merge lane-ch1 .*--match-head-commit $l670_head" "$gh_state/calls.log" \
    && report "LOOP670 (a): the merge pins the lane's own tip (not rebased)" 0 || report "LOOP670 (a): the merge should pin $l670_head ($(grep '^pr merge lane-ch1' "$gh_state/calls.log" | tail -1))" 1
grep '"card":"FIXCH1"' "$VSM_LOG" | grep -q '"phase":"rebase"' && report "LOOP670 (a): no rebase mark" 1 || report "LOOP670 (a): no rebase mark" 0
[ "$(_l670_gates "$l670_head")" = "$g_before" ] && report "LOOP670 (a): merge-gate.sh reused the stamp (no second gate run)" 0 \
    || report "LOOP670 (a): the gate ran again on an unchanged head ($g_before -> $(_l670_gates "$l670_head"))" 1
grep 'refs/heads/lane-ch1 ' "$l670_pushlog" | grep -v ' 0000000000000000000000000000000000000000$' | grep -qv " $l670_head\$" \
    && report "LOOP670 (a): nothing new was pushed to the lane branch" 1 || report "LOOP670 (a): nothing new was pushed to the lane branch" 0
grep -q '\.merge_commit_sha' "$gh_state/calls.log" && report "LOOP670 (a): the squash commit was read over REST" 0 || report "LOOP670 (a): expected a merge_commit_sha read" 1
[ -f "$work/kanban/done/FIXCH1-x.md" ] && report "LOOP670 (a): equal trees -> ship-finish moved the card to done/" 0 || report "LOOP670 (a): FIXCH1 should be in kanban/done" 1

# (b) main moved past the lane (a file the lane lacks): not contained, so it still rebases
_l670_lane FIXCH2 lane-ch2 adds
_l670_run
check_rc "LOOP670 (b): a lane main moved past merges after a rebase (exit 0)" 0 "$rc"
grep '"card":"FIXCH2"' "$VSM_LOG" | grep -q '"phase":"rebase"' && report "LOOP670 (b): the rebase mark is there" 0 || report "LOOP670 (b): expected a rebase mark" 1
grep -q "^pr merge lane-ch2 .*--match-head-commit $l670_head" "$gh_state/calls.log" \
    && report "LOOP670 (b): the merge pins a rebased head, not the old tip" 1 || report "LOOP670 (b): the merge pins a rebased head, not the old tip" 0

# (c) the squash carries a different tree: exit 20, no ship-finish, lane failed, one guard-log line
_l670_lane FIXCH3 lane-ch3 squash
: > "$gh_state/squash-differs"
gl="$work/.claude/.pr-checks/merge-guard.log"
gl_before=$(grep -c 'merge-tree-mismatch card FIXCH3 ' "$gl" 2>/dev/null || true)
_l670_run
check_rc "LOOP670 (c): a squash with another tree exits 20" 20 "$rc"
check_contains "LOOP670 (c): names the card, the PR and the head" "merge-tree-mismatch FIXCH3 PR #42 -- squash $(cut -c1-7 < "$gh_state/merge-commit-sha") does not carry the tested head ${l670_head:0:7}" "$out"
[ -f "$work/kanban/done/FIXCH3-x.md" ] && report "LOOP670 (c): ship-finish did NOT run (card still open)" 1 || report "LOOP670 (c): ship-finish did NOT run (card still open)" 0
check_contains "LOOP670 (c): lane -> failed" '"state":"failed"' "$(cd "$work" && "$lane" get FIXCH3)"
[ "$(grep -c 'merge-tree-mismatch card FIXCH3 ' "$gl" 2>/dev/null || true)" = "$(( ${gl_before:-0} + 1 ))" ] \
    && report "LOOP670 (c): one line in merge-guard.log" 0 || report "LOOP670 (c): expected one merge-guard.log line ($(tail -1 "$gl" 2>/dev/null))" 1

# (d) the squash cannot be read: a sha that is nowhere (not even after a fetch), then a failing REST read -> exit 20
_l670_lane FIXCH4 lane-ch4 squash
printf 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee' > "$gh_state/squash-sha"
_l670_run
check_rc "LOOP670 (d): a squash commit that cannot be fetched exits 20" 20 "$rc"
[ -f "$work/kanban/done/FIXCH4-x.md" ] && report "LOOP670 (d): ...and finishes nothing" 1 || report "LOOP670 (d): ...and finishes nothing" 0
_l670_lane FIXCH5 lane-ch5 squash
: > "$gh_state/squash-read-fail"
_l670_run
check_rc "LOOP670 (d): a failing merge_commit_sha read exits 20" 20 "$rc"
[ -f "$work/kanban/done/FIXCH5-x.md" ] && report "LOOP670 (d): ...and finishes nothing" 1 || report "LOOP670 (d): ...and finishes nothing" 0

# (e) ci-wait re-entry: the lane parked on a current main; main then squashes its first commit; the re-add takes the
# fast path (no gate, no push) and merges
_l670_lane FIXCH6 lane-ch6 current
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l670_run
check_rc "LOOP670 (e): (fixture) the first pass parks in ci-wait (exit 17)" 17 "$rc"
printf 'lane-ch6 one\n' > "$work/src/lane-ch6-1.txt"; git -C "$work" add -- src/lane-ch6-1.txt; git -C "$work" commit -q -m "squash of lane-ch6: one"
git -C "$work" push -q origin main
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
g_before=$(_l670_gates "$l670_head")
run_mq add FIXCH6 lane-ch6 >/dev/null
_l670_run
check_rc "LOOP670 (e): the re-added lane merges (exit 0)" 0 "$rc"
check_contains "LOOP670 (e): the fast path is taken on a moved, contained base" "re-entered from ci-wait (PR #42, head unchanged and contained in the moved base)" "$out"
[ "$(_l670_gates "$l670_head")" = "$g_before" ] && report "LOOP670 (e): no gate ran on re-entry" 0 || report "LOOP670 (e): the gate ran again" 1
[ -f "$work/kanban/done/FIXCH6-x.md" ] && report "LOOP670 (e): ship-finish moved the card to done/" 0 || report "LOOP670 (e): FIXCH6 should be in kanban/done" 1

# (f) an ordinary lane (main is its ancestor) whose squash also carries a memory sync that landed on main between the
# guard's fetch and the merge: only merge.allowedDrift differs, so it finishes
_l670_lane FIXCH7 lane-ch7 current
printf '.claude/memory/x.md' > "$gh_state/squash-extra"
_l670_run
check_rc "LOOP670 (f): a squash that also carries .claude/memory/x.md merges (exit 0)" 0 "$rc"
[ -f "$work/kanban/done/FIXCH7-x.md" ] && report "LOOP670 (f): ...and ship-finish moved the card to done/" 0 || report "LOOP670 (f): FIXCH7 should be in kanban/done" 1

# (g) the same, but main's extra change is outside merge.allowedDrift: exit 20, card open
_l670_lane FIXCH8 lane-ch8 current
printf 'src/x' > "$gh_state/squash-extra"
_l670_run
check_rc "LOOP670 (g): a squash that also carries src/x exits 20" 20 "$rc"
[ -f "$work/kanban/done/FIXCH8-x.md" ] && report "LOOP670 (g): ...and finishes nothing" 1 || report "LOOP670 (g): ...and finishes nothing" 0
grep -q 'merge-tree-mismatch card FIXCH8 .* first src/x$' "$gl" 2>/dev/null \
    && report "LOOP670 (g): merge-guard.log names the first path outside merge.allowedDrift" 0 || report "LOOP670 (g): expected 'first src/x' in merge-guard.log ($(tail -1 "$gl" 2>/dev/null))" 1

# (h) the first merge_commit_sha read answers the pre-merge sha (main's tip); the second read, after a pause, the squash
_l670_lane FIXCH9 lane-ch9 current
git -C "$work" rev-parse origin/main > "$gh_state/squash-sha-once"
_l670_run
check_rc "LOOP670 (h): a pre-merge sha on the first read is read again and merges (exit 0)" 0 "$rc"
[ -f "$work/kanban/done/FIXCH9-x.md" ] && report "LOOP670 (h): ...and ship-finish moved the card to done/" 0 || report "LOOP670 (h): FIXCH9 should be in kanban/done" 1
rm -f "$origin/hooks/update" "$gh_state/squash-differs" "$gh_state/squash-sha" "$gh_state/squash-read-fail" "$gh_state/squash-extra" "$gh_state/squash-sha-once"

# =============================================================================
# 19. LOOP704: whose card is it (claim-card.sh guard; its own rows are in tests/check-claim-card.sh). `add` asks about
# the claim and the branch's head on the remote, process-one asks about both once more directly before the push, and
# about the claim directly before the merge.
# Two sessions are two identities given by the environment.
# =============================================================================
_l704_as() { # _l704_as <home: a|b> <session id> <merge-queue args...> -- run as that session; sets out and rc
    local h="$1" s="$2"
    shift 2
    out=$(cd "$work" && MAXINE_AGENTS_HOME_DIR="${tmp:?}/l704-home-$h" MAXINE_AGENTS_SESSION_ID="$s" _MAXINE_AGENTS_SESSION_NONCE_CACHE="" \
        FAKE_GH_STATE_DIR="$gh_state" PATH="${l704_path:-}$gh_bin:$PATH" KANBAN_SOURCE=files \
        MAXINE_AGENTS_GATE_TEST="${l704_gate:-true}" "$mq" "$@" 2>&1); rc=$?
}
_l704_plant() { git -C "$origin" update-ref "refs/maxine-agents/claim/$1" "$(git -C "$origin" commit-tree "$(git -C "$origin" hash-object -w -t tree /dev/null)" -m "$2")"; }
_l704_lane() { # _l704_lane <card> <branch> -- a pushed lane and its card, claimed by session s1 of machine a; not added
    _ci_reset
    : > "$mq_qf"
    printf -- '---\nid: %s\n---\n# %s -- whose card\n' "$1" "$1" > "$work/kanban/backlog/$1-x.md"
    git -C "$work" add "kanban/backlog/$1-x.md" && git -C "$work" commit -q -m "$1 card"
    git -C "$work" push -q origin main
    git -C "$work" checkout -q -b "$2"
    printf '%s\n' "$2" > "$work/src/$2.txt"; git -C "$work" add -- "src/$2.txt"; git -C "$work" commit -q -m "$2"
    git -C "$work" push -q origin "$2"
    git -C "$work" checkout -q main
    (cd "$work" && MAXINE_AGENTS_HOME_DIR="$tmp/l704-home-a" MAXINE_AGENTS_SESSION_ID=s1 "$claim" claim "$1") >/dev/null 2>&1
}
_l704_merges() { grep -c "^pr merge $1 " "$gh_state/calls.log" 2>/dev/null || true; }
_l704_not_queued() { # _l704_not_queued <card> <label> -- neither in the queue nor in the journal
    [ ! -s "$mq_qf" ] && ! (cd "$work" && "$lane" get "$1") >/dev/null 2>&1
    report "LOOP704 $2: ...and nothing is queued" $?
}
_l704_move() { # _l704_move <branch>: somebody else's commit lands on the remote's branch; sets l704_c
    l704_c=$(git -C "$origin" commit-tree "refs/heads/$1^{tree}" -p "refs/heads/$1" -m "somebody else's, on $1")
    git -C "$origin" update-ref "refs/heads/$1" "$l704_c"
}
_l704_remote() { git -C "$origin" rev-parse --verify -q "refs/heads/$1"; }
_l704_checks() { printf '[{"name":"t","bucket":"%s"}]' "$1" > "$gh_state/pr-checks.json"; }
_l704_main() { printf '%s\n' "$1" > "$work/src/main-$1.txt"; git -C "$work" add -- "src/main-$1.txt"; git -C "$work" commit -q -m "main: $1"; git -C "$work" push -q origin main; }
_l704_stopped() { # _l704_stopped <card> <branch> <label>: the run just made refused the lane over the commit l704_c, which is still there
    check_rc "LOOP704 $3: exits 19" 19 "$rc"
    check_contains "LOOP704 $3: ...naming the commit" "merge-refused $1 $2 -- the head of $2 on the remote is $l704_c" "$out"
    case "$out" in (*"changed hands"*) false ;; esac; report "LOOP704 $3: ...and not a claim that changed hands" $?
    [ "$(_l704_remote "$2")" = "$l704_c" ]; report "LOOP704 $3: ...nothing was pushed: the commit is still the head on the remote" $?
    [ "$(_l704_merges "$2")" = 0 ]; report "LOOP704 $3: ...nothing was merged" $?
    check_contains "LOOP704 $3: ...the lane is in rework" '"state":"rework"' "$(cd "$work" && "$lane" get "$1")"
    check_contains "LOOP704 $3: ...and says why" "merge refused: the head of $2 on the remote is $l704_c" "$(cd "$work" && "$lane" get "$1" progress)"
}
_l704_forget() { git -C "$work" reflog expire --expire=all "refs/remotes/origin/$1"; }   # no push of this clone is on record there any more
# for the stand-ins of (h3) and (j), which move a branch in the middle of a run: they do it once, and leave the commit in the hit file
L704_GIT=$(command -v git)
export L704_GIT L704_HIT="$tmp/l704-hit" L704_ORIGIN="$origin" L704_WORK="$work" L704_GH="$gh_bin/gh"
l704_now=$(date -u +%FT%TZ)
l704_far="feedfacefeedface/agent/far"
l704_gate=""; l704_path=""

# (a) add: refused while another session holds the card
_l704_lane FIXW1 lane-w1
_l704_plant FIXW1 "claim FIXW1 by $l704_far at $l704_now (lease 6h)"
_l704_as a s1 add FIXW1 lane-w1
check_rc "LOOP704 (a): add of a card another session holds exits 19 [mutant: add-unasked]" 19 "$rc"
check_contains "LOOP704 (a): ...naming the holder" "held by another session: $l704_far" "$out"
_l704_not_queued FIXW1 "(a)"

# (b) add: a claim that cannot be read is an infrastructure fault
_l704_plant FIXW1 "no claim in here"
_l704_as a s1 add FIXW1 lane-w1
check_rc "LOOP704 (b): add with an unreadable claim exits 14 [mutant: unreadable-is-foreign]" 14 "$rc"
check_contains "LOOP704 (b): ...saying it cannot tell" "cannot tell whose card FIXW1 is" "$out"
_l704_not_queued FIXW1 "(b)"

# (c) add: refused while the branch's head on the remote is somebody else's commit
_l704_lane FIXW2 lane-w2
l704_c=$(git -C "$origin" commit-tree "lane-w2^{tree}" -p lane-w2 -m "somebody else's")
git -C "$origin" update-ref refs/heads/lane-w2 "$l704_c"
_l704_as a s1 add FIXW2 lane-w2
check_rc "LOOP704 (c): add of a branch another clone moved exits 19 [mutant: head-unasked]" 19 "$rc"
check_contains "LOOP704 (c): ...naming the commit" "$l704_c" "$out"
_l704_not_queued FIXW2 "(c)"
_l704_as a s1 add FIXW2 lane-w2 --adopt
check_rc "LOOP704 (c): --adopt lets the add through" 0 "$rc"
check_contains "LOOP704 (c): ...recorded in the lane's journal as set aside [mutant: adopt-unrecorded]" "set aside the remote head $l704_c of lane-w2 by " "$(cd "$work" && "$lane" get FIXW2 progress)"
_l704_as a s1 process-one
check_rc "LOOP704 (c): ...and the queue goes on without it, with no fetch of it needed [mutant: lease-unpinned]" 0 "$rc"
[ "$(_l704_merges lane-w2)" = 1 ]; report "LOOP704 (c): ...the local branch is merged" $?

# (d) one session, its own claim: the output of before, one read of the remote, and the merge
_l704_lane FIXW3 lane-w3
mkdir -p "$tmp/l704-shim"
printf '#!/bin/bash\ncase " $* " in *" ls-remote "*|*" fetch "*) echo "$*" >> "%s" ;; esac\nexec "%s" "$@"\n' "$tmp/l704-reads" "$(command -v git)" > "$tmp/l704-shim/git"
chmod +x "$tmp/l704-shim/git"
: > "$tmp/l704-reads"
l704_path="$tmp/l704-shim:"; _l704_as a s1 add FIXW3 lane-w3; l704_path=""
[ "$rc" -eq 0 ] && [ "$out" = "queued FIXW3 (lane-w3) -- position 1" ]
report "LOOP704 (d): the add of an own card prints what it printed before ($out)" $?
[ "$(grep -c . "$tmp/l704-reads")" = 1 ]
report "LOOP704 (d): ...for one read of the remote [mutant: two-reads]" $?
_l704_as a s1 process-one
check_rc "LOOP704 (d): ...and it merges" 0 "$rc"
[ ! -e "${mq_qf%/*}/held-FIXW3" ]; report "LOOP704 (d): ...leaving no record of the holder" $?

# (e) the claim changes hands while the gate runs: no merge, the lane says why, the next lane stays queued
_l704_lane FIXW4 lane-w4
git -C "$work" branch -q lane-w5 lane-w4
_l704_as a s1 add FIXW4 lane-w4
_l704_as a s1 add FIXW5 lane-w5
l704_other=$(cd "$work" && "$lane" get FIXW5)
l704_new=$(git -C "$origin" commit-tree "$(git -C "$origin" hash-object -w -t tree /dev/null)" -m "claim FIXW4 by $l704_far at $l704_now (lease 6h)")
l704_gate="git -C '$origin' update-ref refs/maxine-agents/claim/FIXW4 $l704_new"; _l704_as a s1 process-one; l704_gate=""
check_rc "LOOP704 (e): a claim that changed hands after the add stops the merge with 19 [mutant: changed-hands-goes-on]" 19 "$rc"
check_contains "LOOP704 (e): ...the last line names the new holder" "merge-refused FIXW4 lane-w4 -- the claim changed hands since the add: FIXW4 is held by another session: $l704_far" "$out"
[ "$(_l704_merges lane-w4)" = 0 ]; report "LOOP704 (e): ...gh pr merge was NOT called" $?
lane_line=$(cd "$work" && "$lane" get FIXW4)
check_contains "LOOP704 (e): ...the lane is in rework" '"state":"rework"' "$lane_line"
check_contains "LOOP704 (e): ...and says why" "merge refused: the claim changed hands since the add" "$lane_line"
[ "$(cat "$mq_qf")" = "FIXW5	lane-w5" ] && [ "$(cd "$work" && "$lane" get FIXW5)" = "$l704_other" ]
report "LOOP704 (e): ...the other lane is still queued, untouched" $?
[ ! -d "$work/.claude/worktrees/mq-FIXW4" ]; report "LOOP704 (e): ...and the integration worktree is gone" $?
# taken on with --adopt, it merges while that holder keeps the claim, which is never rewritten
: > "$mq_qf"
_l704_as a s1 add FIXW4 lane-w4 --adopt
check_rc "LOOP704 (e): re-added with --adopt it is queued" 0 "$rc"
check_contains "LOOP704 (e): ...recorded in the lane's journal" "adopted the claim of $l704_far by " "$(cd "$work" && "$lane" get FIXW4 progress)"
_l704_as a s1 process-one
[ "$(_l704_merges lane-w4)" = 1 ]; report "LOOP704 (e): ...and merges under the claim it was adopted from [mutant: holder-forgotten]" $?
[ "$(git -C "$origin" rev-parse refs/maxine-agents/claim/FIXW4)" = "$l704_new" ]; report "LOOP704 (e): ...which still is that holder's" $?

# (f) the claim cannot be read directly before the merge: deferred, not refused
_l704_lane FIXW6 lane-w6
_l704_as a s1 add FIXW6 lane-w6
_l704_plant FIXW6 "no claim in here"
_l704_as a s1 process-one
check_rc "LOOP704 (f): a claim that cannot be read before the merge exits 14 [mutant: unread-goes-on]" 14 "$rc"
check_contains "LOOP704 (f): ...as deferred" "merge-deferred FIXW6 lane-w6 -- the claim cannot be read" "$out"
[ "$(_l704_merges lane-w6)" = 0 ]; report "LOOP704 (f): ...gh pr merge was NOT called" $?
check_contains "LOOP704 (f): ...and the lane is queued, to be added again" '"state":"queued"' "$(cd "$work" && "$lane" get FIXW6)"

# (g) the queue is the clone's: a lane one session added is merged by another one's run, or a person's, while the claim
# is still the adder's
_l704_lane FIXW7 lane-w7
_l704_as a s1 add FIXW7 lane-w7
_l704_as a s2 process-one
[ "$(_l704_merges lane-w7)" = 1 ]; report "LOOP704 (g): another session's process-one merges a lane whose claim is still the adder's [mutant: holder-forgotten]" $?

# (h) a lane the drain puts back is not asked about, and keeps the holder it was added under
_l704_lane FIXW8 lane-w8
_l704_as a s1 add FIXW8 lane-w8
: > "$mq_qf"; l704_held=$(cat "${mq_qf%/*}/held-FIXW8")
_l704_plant FIXW8 "claim FIXW8 by $l704_far at $l704_now (lease 6h)"
_l704_as a s1 add FIXW8 lane-w8 --requeue
check_rc "LOOP704 (h): the drain's own re-add reads no claim [mutant: requeue-asks]" 0 "$rc"
[ -n "$l704_held" ] && [ "$(cat "${mq_qf%/*}/held-FIXW8")" = "$l704_held" ]; report "LOOP704 (h): ...and keeps the recorded holder" $?
_l704_as a s1 process-one
check_rc "LOOP704 (h): ...so the claim that changed hands meanwhile still stops the merge" 19 "$rc"

# (h2) the branch, asked about once more directly before the push: a commit another session pushed while the lane waited
# on CI is neither replaced nor merged
_l704_lane FIXX1 lane-x1; _l704_checks pending
_l704_as a s1 add FIXX1 lane-x1; _l704_as a s1 process-one
check_rc "LOOP704 (h2): (fixture) the lane waits on CI" 17 "$rc"
_l704_move lane-x1; _l704_checks pass
_l704_as a s1 add FIXX1 lane-x1 --requeue
check_rc "LOOP704 (h2): (fixture) the drain's re-add asks nothing" 0 "$rc"
_l704_as a s1 process-one
_l704_stopped FIXX1 lane-x1 "(h2) a branch moved during the CI wait [mutant: push-unasked]"
check_contains "LOOP704 (h2): ...the way that keeps the commit is named" "to keep that commit, fetch it, bring it into the local lane-x1" "$out"
[ "$(cd "$work" && "$lane" get FIXX1 pr)" = 42 ]; report "LOOP704 (h2): ...and the lane keeps its PR number" $?
# taken in, as the message says, the lane goes on
git -C "$work" fetch -q origin lane-x1; git -C "$work" branch -q -f lane-x1 "$l704_c"
_l704_as a s1 add FIXX1 lane-x1; _l704_as a s1 process-one
check_rc "LOOP704 (h2): with the commit in the local branch the lane merges" 0 "$rc"
git -C "$work" merge-base --is-ancestor "$l704_c" "$(sed -n 's/^pr merge lane-x1 .*--match-head-commit \([0-9a-f]*\).*/\1/p' "$gh_state/calls.log" | tail -1)"
report "LOOP704 (h2): ...and the merged head holds it" $?

# (h3) the same through the drain itself: the commit lands while the drain reads the checks of the lane it then parks
_l704_lane FIXX2 lane-x2; _l704_checks pending
mkdir -p "$tmp/l704-gh"
cat > "$tmp/l704-gh/gh" <<'EOS'
#!/bin/bash
case "$*" in (*/check-runs*)
    if [ ! -e "$L704_HIT" ]; then
        c=$(git -C "$L704_ORIGIN" commit-tree "refs/heads/lane-x2^{tree}" -p refs/heads/lane-x2 -m "somebody else's, during the wait")
        git -C "$L704_ORIGIN" update-ref refs/heads/lane-x2 "$c"; printf '%s\n' "$c" > "$L704_HIT"
    fi ;;
esac
exec "$L704_GH" "$@"
EOS
chmod +x "$tmp/l704-gh/gh"
_l704_as a s1 add FIXX2 lane-x2
l704_path="$tmp/l704-gh:"; _l704_as a s1 drain --poll-seconds 1 --max-minutes 5; l704_path=""
l704_c=$(cat "$L704_HIT" 2>/dev/null)
check_contains "LOOP704 (h3): (fixture) the drain parked the lane on CI first" "ci-pending FIXX2 lane-x2" "$out"
_l704_stopped FIXX2 lane-x2 "(h3) the real drain, a branch moved during its wait [mutant: push-unasked]"

# (i) a commit that this clone has fetched since the add: the fetch moves the ref a plain lease compares with
_l704_lane FIXX3 lane-x3
_l704_as a s1 add FIXX3 lane-x3
_l704_move lane-x3; git -C "$work" fetch -q origin lane-x3
_l704_as a s1 process-one
_l704_stopped FIXX3 lane-x3 "(i) a branch moved after the add, and fetched [mutant: push-unasked]"

# (j) a commit that lands, and is fetched, between the question and the push: the lease names the head that was judged
_l704_lane FIXX4 lane-x4
_l704_as a s1 add FIXX4 lane-x4
mkdir -p "$tmp/l704-late"
cat > "$tmp/l704-late/git" <<'EOS'
#!/bin/bash
b=refs/heads/$L704_LANE
case " $* " in (*" ls-remote "*" $b "*)
    "$L704_GIT" "$@"; rc=$?
    if [ ! -e "$L704_HIT" ]; then
        c=$("$L704_GIT" -C "$L704_ORIGIN" commit-tree "$b^{tree}" -p "$b" -m "somebody else's, after the question")
        "$L704_GIT" -C "$L704_ORIGIN" update-ref "$b" "$c"; printf '%s\n' "$c" > "$L704_HIT"
        "$L704_GIT" -C "$L704_WORK" fetch -q origin "$L704_LANE" >/dev/null 2>&1
    fi
    exit "$rc" ;;
esac
exec "$L704_GIT" "$@"
EOS
chmod +x "$tmp/l704-late/git"
_l704_late() { # _l704_late <branch> <label>: the queued lane's run, with that commit landing in it
    rm -f "$L704_HIT"
    export L704_LANE="$1"
    l704_path="$tmp/l704-late:"; _l704_as a s1 process-one; l704_path=""
    check_rc "LOOP704 $2: exits 14" 14 "$rc"
    l704_c=$(cat "$L704_HIT" 2>/dev/null)
    [ -n "$l704_c" ] && [ "$(_l704_remote "$1")" = "$l704_c" ]; report "LOOP704 $2: ...it is still the head on the remote" $?
    [ "$(_l704_merges "$1")" = 0 ]; report "LOOP704 $2: ...and nothing was merged" $?
}
_l704_late lane-x4 "(j) a commit that lands after the question is refused by the lease [mutant: lease-unpinned]"
_l704_lane FIXXE lane-xe; _l704_as a s1 add FIXXE lane-xe
export MAXINE_AGENTS_MERGE_GATEDREF=true
_l704_late lane-xe "(j2) the same for the push that carries the gated ref (merge.gatedRef) [mutant: gated-lease-unpinned]"
unset MAXINE_AGENTS_MERGE_GATEDREF

# (k) the queue's own pushed head is ours, also where no reflog says so (it is emptied each time: only the journal is left)
_l704_lane FIXX5 lane-x5; _l704_checks pending
_l704_main x5a
_l704_as a s1 add FIXX5 lane-x5; _l704_as a s1 process-one
l704_h=$(_l704_remote lane-x5)
[ "$rc" = 17 ] && [ "$l704_h" != "$(git -C "$work" rev-parse lane-x5)" ]; report "LOOP704 (k): (fixture) the lane waits on CI with a head the queue rebased (rc $rc)" $?
_l704_main x5b; _l704_forget lane-x5
_l704_as a s1 add FIXX5 lane-x5 --requeue; l704_gate=false; _l704_as a s1 process-one; l704_gate=""
check_rc "LOOP704 (k): (fixture) rebuilt on the moved main, its gate is red" 11 "$rc"
_l704_as a s1 add FIXX5 lane-x5
check_rc "LOOP704 (k): the queue's rebased head goes on at the add after a red gate [mutant: head-cleared]" 0 "$rc"
_l704_checks fail; _l704_as a s1 process-one
check_rc "LOOP704 (k): ...and before the push that replaces it: the run gets to its checks, which are red" 18 "$rc"
[ "$(_l704_remote lane-x5)" != "$l704_h" ]; report "LOOP704 (k): ...with the rebuilt head pushed" $?
_l704_forget lane-x5
_l704_as a s1 add FIXX5 lane-x5
check_rc "LOOP704 (k): the head pushed by a run that ended red goes on at the next add [mutant: push-unrecorded]" 0 "$rc"
_l704_checks pass; _l704_as a s1 process-one
check_rc "LOOP704 (k): ...and the lane merges" 0 "$rc"

# (k2) a head the queue built on another lane is ours when the lane is rebuilt; only its record is left to say so
_l704_lane FIXX6 lane-x6; _l704_lane FIXX7 lane-x7; _l704_checks pending
_l704_as a s1 add FIXX6 lane-x6; _l704_as a s1 process-one; _l704_as a s1 add FIXX7 lane-x7; _l704_as a s1 process-one
l704_h=$(_l704_remote lane-x7)
check_contains "LOOP704 (k2): (fixture) the second lane is built on the first" "is built on FIXX6, not merged yet" "$out"
(cd "$work" && "$lane" set FIXX6 state=rework && "$lane" set FIXX7 src=- head=- base=-) >/dev/null; _l704_forget lane-x7
_l704_checks pass; _l704_as a s1 add FIXX7 lane-x7 --requeue; _l704_as a s1 process-one
check_rc "LOOP704 (k2): a speculative head is ours: the lane is rebuilt and merged [mutant: spec-unrecorded]" 0 "$rc"
[ "$(sed -n 's/^pr merge lane-x7 .*--match-head-commit \([0-9a-f]*\).*/\1/p' "$gh_state/calls.log" | tail -1)" != "$l704_h" ]; report "LOOP704 (k2): ...with another head than the one it replaced" $?

# (k3) a commit of the lane that the push timer published while the lane waited on CI
_l704_lane FIXX8 lane-x8; _l704_checks pending
_l704_as a s1 add FIXX8 lane-x8; _l704_as a s1 process-one
git -C "$work" worktree add -q "$work/.claude/worktrees/x8" lane-x8
printf 'more\n' > "$work/.claude/worktrees/x8/src/more-x8.txt"; git -C "$work/.claude/worktrees/x8" add -- src/more-x8.txt; git -C "$work/.claude/worktrees/x8" commit -q -m "x8: more"
l704_out=$(cd "$work" && MAXINE_AGENTS_HOME_DIR="$tmp/l704-home-a" MAXINE_AGENTS_SESSION_ID=s1 "$plugin_root/scripts/branch-push.sh" final lane-x8 2>&1)
l704_h=$(git -C "$work" rev-parse lane-x8)
[ "$(_l704_remote lane-x8)" = "$l704_h" ]; report "LOOP704 (k3): (fixture) branch-push.sh published the new tip ($l704_out)" $?
git -C "$work" worktree remove --force "$work/.claude/worktrees/x8"
_l704_checks pass; _l704_as a s1 add FIXX8 lane-x8 --requeue; _l704_as a s1 process-one
check_rc "LOOP704 (k3): a head the push timer published is ours: the lane merges" 0 "$rc"

# (l) a lane queued before the queue kept the holder: the plain question decides, and no claim is said to have changed hands
_l704_lane FIXX9 lane-x9
_l704_as a s1 add FIXX9 lane-x9; rm -f "${mq_qf%/*}/held-FIXX9"
_l704_plant FIXX9 "claim FIXX9 by $l704_far at $l704_now (lease 6h)"
_l704_as a s1 process-one
check_rc "LOOP704 (l): with no recorded holder another session's claim stops the merge" 19 "$rc"
check_contains "LOOP704 (l): ...naming the holder" "merge-refused FIXX9 lane-x9 -- FIXX9 is held by another session: $l704_far" "$out"
case "$out" in (*"changed hands"*) false ;; esac; report "LOOP704 (l): ...and does not say that the claim changed hands [mutant: always-changed-hands]" $?
_l704_lane FIXXA lane-xa
_l704_as a s1 add FIXXA lane-xa; rm -f "${mq_qf%/*}/held-FIXXA"
_l704_as a s1 process-one
check_rc "LOOP704 (l): with no recorded holder this session's own claim goes on" 0 "$rc"
_l704_lane FIXXB lane-xb
_l704_as a s1 add FIXXB lane-xb; rm -f "${mq_qf%/*}/held-FIXXB"; git -C "$origin" update-ref -d refs/maxine-agents/claim/FIXXB
_l704_as a s1 process-one
check_rc "LOOP704 (l): with no recorded holder and no claim it goes on" 0 "$rc"

# (m) the claim directly before the merge: on the way back from the CI wait nothing is pushed, so this is the one question
_l704_lane FIXXC lane-xc; _l704_checks pending
_l704_as a s1 add FIXXC lane-xc; _l704_as a s1 process-one
_l704_plant FIXXC "claim FIXXC by $l704_far at $l704_now (lease 6h)"
_l704_checks pass; _l704_as a s1 add FIXXC lane-xc --requeue; _l704_as a s1 process-one
check_contains "LOOP704 (m): (fixture) the lane re-entered from its CI wait" "FIXXC re-entered from ci-wait" "$out"
check_rc "LOOP704 (m): a claim that changed hands during the CI wait stops the merge with 19 [mutant: merge-unasked]" 19 "$rc"
check_contains "LOOP704 (m): ...naming the new holder" "the claim changed hands since the add: FIXXC is held by another session: $l704_far" "$out"
_l704_plant FIXXC "no claim in here"
_l704_as a s1 add FIXXC lane-xc --requeue; _l704_as a s1 process-one
check_rc "LOOP704 (m): one that cannot be read there exits 14" 14 "$rc"
check_contains "LOOP704 (m): ...as deferred [mutant: merge-unasked]" "merge-deferred FIXXC lane-xc -- the claim cannot be read" "$out"
[ "$(_l704_merges lane-xc)" = 0 ]; report "LOOP704 (m): ...gh pr merge was NOT called [mutant: merge-unasked]" $?

# (n) a commit taken into the local branch while the gate runs: the question counts it as this clone's own, but the head
# that passed the gate was built before it
_l704_lane FIXXD lane-xd
_l704_as a s1 add FIXXD lane-xd
l704_c=$(git -C "$origin" commit-tree "refs/heads/lane-xd^{tree}" -p refs/heads/lane-xd -m "somebody else's, during the gate")
l704_gate="git -C '$origin' update-ref refs/heads/lane-xd $l704_c && git -C '$work' fetch -q origin lane-xd && git -C '$work' branch -q -f lane-xd $l704_c"
_l704_as a s1 process-one; l704_gate=""
check_rc "LOOP704 (n): a branch that moved here during the gate stops the push with 14 [mutant: moved-goes-on]" 14 "$rc"
check_contains "LOOP704 (n): ...saying so" "merge-queue: lane-xd moved while FIXXD was in its gate -- nothing was pushed, add it again" "$out"
[ "$(_l704_remote lane-xd)" = "$l704_c" ]; report "LOOP704 (n): ...the commit is still the head on the remote [mutant: moved-goes-on]" $?
[ "$(_l704_merges lane-xd)" = 0 ]; report "LOOP704 (n): ...the head without it is not merged [mutant: moved-goes-on]" $?
[ "$(git -C "$work" rev-parse --verify -q refs/heads/lane-xd)" = "$l704_c" ]; report "LOOP704 (n): ...the local branch still holds it" $?
check_contains "LOOP704 (n): ...and the lane is queued, to be added again" '"state":"queued"' "$(cd "$work" && "$lane" get FIXXD)"
_l704_as a s1 add FIXXD lane-xd; _l704_as a s1 process-one
check_rc "LOOP704 (n): added again it merges" 0 "$rc"
git -C "$work" merge-base --is-ancestor "$l704_c" "$(sed -n 's/^pr merge lane-xd .*--match-head-commit \([0-9a-f]*\).*/\1/p' "$gh_state/calls.log" | tail -1)"
report "LOOP704 (n): ...with the commit" $?

# (n1) the same beside a tag with the branch's name, at the lane's old tip: git reads the short name as the tag
_l704_lane FIXXI lane-xi
_l704_as a s1 add FIXXI lane-xi
git -C "$work" tag lane-xi refs/heads/lane-xi
l704_c=$(git -C "$origin" commit-tree "refs/heads/lane-xi^{tree}" -p refs/heads/lane-xi -m "somebody else's, during the gate")
l704_gate="git -C '$origin' update-ref refs/heads/lane-xi $l704_c && git -C '$work' fetch -q origin lane-xi && git -C '$work' update-ref refs/heads/lane-xi $l704_c"
_l704_as a s1 process-one; l704_gate=""
git -C "$work" tag -d lane-xi >/dev/null
check_rc "LOOP704 (n1): beside a tag of its name, a branch that moved during the gate stops the push with 14 [mutant: moved-by-short-name]" 14 "$rc"
check_contains "LOOP704 (n1): ...saying so" "merge-queue: lane-xi moved while FIXXI was in its gate -- nothing was pushed, add it again" "$out"
[ "$(_l704_remote lane-xi)" = "$l704_c" ]; report "LOOP704 (n1): ...the commit is still the head on the remote [mutant: moved-by-short-name]" $?

# (n2) commits that reach the branch, here and on the remote, once the merge has landed: neither branch is deleted
_l704_lane FIXXF lane-xf
cat > "$gh_state/on-merge" <<'EOS'
#!/bin/bash
b=refs/heads/lane-xf
c=$(git -C "$L704_ORIGIN" commit-tree "$b^{tree}" -p "$b" -m "somebody else's, after the merge")
git -C "$L704_ORIGIN" update-ref "$b" "$c"; printf '%s\n' "$c" > "$L704_HIT"
c=$(git -C "$L704_WORK" commit-tree "$b^{tree}" -p "$b" -m "one's own, after the merge")
git -C "$L704_WORK" update-ref "$b" "$c"; printf '%s\n' "$c" >> "$L704_HIT"
EOS
chmod +x "$gh_state/on-merge"
_l704_as a s1 add FIXXF lane-xf; _l704_as a s1 process-one
rm -f "$gh_state/on-merge"
check_rc "LOOP704 (n2): a branch that moved after the merge does not spoil it" 0 "$rc"
[ -n "$(_l704_remote lane-xf)" ] && [ "$(_l704_remote lane-xf)" = "$(sed -n 1p "$L704_HIT")" ]; report "LOOP704 (n2): ...the remote branch with somebody else's commit is left [mutant: remote-deleted-by-name]" $?
check_contains "LOOP704 (n2): ...with a warning" "could not delete remote branch lane-xf" "$out"
[ "$(git -C "$work" rev-parse --verify -q refs/heads/lane-xf)" = "$(sed -n 2p "$L704_HIT")" ]; report "LOOP704 (n2): ...and so is the local one with a commit that was not merged [mutant: local-deleted-by-name]" $?
check_contains "LOOP704 (n2): ...with a warning" "the local branch lane-xf moved" "$out"

# (n3) the local branch was set to the head the queue pushed, a rebased one: all of it is in the merge
_l704_lane FIXXJ lane-xj; _l704_main xj1
printf '#!/bin/bash\nh=$(git -C "$L704_ORIGIN" rev-parse refs/heads/lane-xj)\ngit -C "$L704_WORK" update-ref refs/heads/lane-xj "$h"; printf "%%s\\n" "$h" > "$L704_HIT"\n' > "$gh_state/on-merge"
chmod +x "$gh_state/on-merge"
_l704_as a s1 add FIXXJ lane-xj; l704_h=$(git -C "$work" rev-parse refs/heads/lane-xj); _l704_as a s1 process-one
rm -f "$gh_state/on-merge"
[ "$rc" = 0 ] && [ -s "$L704_HIT" ] && [ "$(cat "$L704_HIT")" != "$l704_h" ]; report "LOOP704 (n3): (fixture) the lane merges, its branch set to the queue's rebased head (rc $rc)" $?
! git -C "$work" rev-parse --verify -q refs/heads/lane-xj >/dev/null; report "LOOP704 (n3): ...that branch is deleted like one that did not move [mutant: rebased-head-kept]" $?
case "$out" in (*"the local branch lane-xj moved"*) false ;; esac; report "LOOP704 (n3): ...without a warning [mutant: rebased-head-kept]" $?

# (o) the connection drops after the remote took the queue's rebased head: git reports a failure and leaves the
# remote-tracking ref alone, so only the queue's own record can say whose head that is
_l704_lane FIXXG lane-xg; _l704_main xg1
mkdir -p "$tmp/l704-drop"
cat > "$tmp/l704-drop/git" <<'EOS'
#!/bin/bash
case " $* " in (*" push "*" HEAD:refs/heads/lane-xg "*)
    [ "$L704_DROP" = before ] || "$L704_GIT" "$1" "$2" push -q --force "$L704_ORIGIN" HEAD:refs/heads/lane-xg
    exit 1 ;;
esac
exec "$L704_GIT" "$@"
EOS
chmod +x "$tmp/l704-drop/git"
_l704_as a s1 add FIXXG lane-xg
export L704_DROP=after; l704_path="$tmp/l704-drop:"; _l704_as a s1 process-one; l704_path=""
l704_h=$(_l704_remote lane-xg)
[ "$rc" = 14 ] && [ "$l704_h" != "$(git -C "$work" rev-parse lane-xg)" ]; report "LOOP704 (o): (fixture) the push reports a failure, the remote has the rebased head (rc $rc)" $?
_l704_as a s1 add FIXXG lane-xg
check_rc "LOOP704 (o): that head is the queue's own at the next add [mutant: recorded-after-push]" 0 "$rc"
_l704_main xg2
export L704_DROP=before; l704_path="$tmp/l704-drop:"; _l704_as a s1 process-one; l704_path=""
[ "$rc" = 14 ] && [ "$(_l704_remote lane-xg)" = "$l704_h" ]; report "LOOP704 (o): (fixture) the next push fails before the remote takes its head (rc $rc)" $?
_l704_as a s1 add FIXXG lane-xg
check_rc "LOOP704 (o): ...and it still is after a push of another head that never arrived [mutant: record-overwritten]" 0 "$rc"
_l704_as a s1 process-one
check_rc "LOOP704 (o): ...and the lane merges, its push leased on that head [mutant: unanswered-leased-on-tracking]" 0 "$rc"
[ ! -e "${mq_qf%/*}/pushing-FIXXG" ]; report "LOOP704 (o): ...leaving no record behind" $?

# (p) a clone whose one remote has another name (git clone -o upstream): the branch is asked about there
_l704_lane FIXXH lane-xh; _l704_checks pending
git -C "$work" remote rename origin upstream 2>/dev/null
_l704_as a s1 add FIXXH lane-xh
check_rc "LOOP704 (p): with no remote named origin an own branch is added" 0 "$rc"
_l704_as a s1 process-one
check_rc "LOOP704 (p): (fixture) the lane waits on CI" 17 "$rc"
_l704_move lane-xh; _l704_checks pass
_l704_as a s1 add FIXXH lane-xh --requeue; _l704_as a s1 process-one
_l704_stopped FIXXH lane-xh "(p) a branch moved on a remote with another name [mutant: origin-only]"
_l704_as a s1 add FIXXH lane-xh
check_rc "LOOP704 (p): add stops over it too [mutant: add-asks-origin]" 19 "$rc"
check_contains "LOOP704 (p): ...and names the remote to fetch from" "git fetch upstream lane-xh" "$out"
git -C "$work" remote rename upstream origin 2>/dev/null
unset L704_HIT L704_ORIGIN L704_GH L704_GIT L704_WORK L704_LANE L704_DROP

if [ "$fail" -eq 0 ]; then
    echo "check-merge-queue: ok (all checks passed)"
    exit 0
fi
echo "check-merge-queue: $fail check(s) failed" >&2
exit 1
