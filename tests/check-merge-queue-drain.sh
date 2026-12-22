#!/bin/bash
# tests/check-merge-queue-drain.sh -- selftest for the drain verb of
# plugins/maxine-agents/scripts/merge-queue.sh (rows a-p and the eleven mutants), split out of
# check-merge-queue.sh so the run-all sharder can run it beside that file. It builds its own fixture,
# fake gh and bare origin; each drain row's ok line ends with the row's elapsed seconds.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
mq="$plugin_root/scripts/merge-queue.sh"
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
dr_last=$SECONDS   # when the previous line was reported
dr_l=""            # the drain row now running; dr_t0 is when it began
dr_t0=$SECONDS
report() {
    local sfx="" l
    case "$1" in
        ("drain ("*) l="${1#drain (}"; l="${l%%)*}"
            [ "$l" = "$dr_l" ] || { dr_l="$l"; dr_t0=$dr_last; }
            sfx=" ($((SECONDS - dr_t0))s)" ;;
        ("drain mutant"*) sfx=" ($((SECONDS - dr_last))s)" ;;
    esac
    dr_last=$SECONDS
    if [ "$2" -eq 0 ]; then
        echo "ok - $1$sfx"
    else
        fail=$((fail + 1))
        echo "FAIL - $1$sfx" >&2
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
mq_qf="$(git -C "$work" rev-parse --absolute-git-dir)/maxine-agents/swarm/merge-queue.txt"
mkdir -p "${mq_qf%/*}"

_fix415_reset_gh() {
    rm -f "$gh_state/pr-merge-fail" "$gh_state/pr-merge-fail-merged" "$gh_state/pr-api-fail"
    printf 'OPEN' > "$gh_state/pr-state"
}
_ci_reset() {
    _fix415_reset_gh
    rm -f "$gh_state/pr-checks.json" "$gh_state/pr-checks-then.json" "$gh_state/pr-checks-calls" "$gh_state/pr-checks-fail" "$gh_state/pr-status-fail" "$gh_state/pr-status.json"
}

mqt_plugin="$tmp/mq-term-plugin"
cp -R "$plugin_root" "$mqt_plugin"
printf '#!/bin/bash\n: > "${MQ_TERM_MARK:?}"\nexec sleep 60\n' > "$mqt_plugin/scripts/merge-gate.sh"
chmod +x "$mqt_plugin/scripts/merge-gate.sh"
_l675_start() { # _l675_start <card>...: the cards committed to main in one push (main moves, so no older ci-wait lane is current)
    local c
    git -C "$work" checkout -q main
    git -C "$work" fetch -q origin main && git -C "$work" reset -q --hard refs/remotes/origin/main
    for c in "$@"; do printf -- '---\nid: %s\n---\n# %s -- speculation\n' "$c" "$c" > "$work/kanban/backlog/$c-x.md"; git -C "$work" add "kanban/backlog/$c-x.md"; done
    git -C "$work" commit -q -m "LOOP675 cards: $*"
    git -C "$work" push -q origin main
    git -C "$work" fetch -q origin main
    : > "$mq_qf"
    _ci_reset
    rm -f "$gh_state/squash-differs" "$gh_state/squash-sha" "$gh_state/squash-read-fail" "$gh_state/squash-extra" "$gh_state/squash-sha-once"
}
_l675_branch() { # _l675_branch <branch> <file>: one commit off main adding <file>
    git -C "$work" checkout -q -b "$1" main
    printf '%s\n' "$1" > "$work/$2"; git -C "$work" add -- "$2"; git -C "$work" commit -q -m "$1"
    git -C "$work" checkout -q main
}
l675_rev=$(git -C "$work" rev-parse --absolute-git-dir)/maxine-agents/swarm

# =============================================================================
# 20. drain: one call loops process-one. A lane whose CI is pending is parked and the next lane goes on; with nothing
# queued the drain waits in the shell and adds the parked lanes back itself, and with nothing queued or parked it exits 0
# with one line naming what merged; a lock another live process holds is waited out, never read as empty, and a malformed
# entry dropped (12) with lanes behind it is not the end. Every other process-one exit ends it with that code and
# process-one's own output last, the parked lanes queued again. Its bound ends it with exit 21 naming the lanes still
# waiting; a run past its ceiling is stopped whole and ends it with exit 14. A TERM stops its wait, or the running
# process-one's whole process group, and leaves no process behind. The mutants at the end remove one drain arm each from
# a scratch copy and run the row that covers it, which must go red.
# =============================================================================
# shellcheck source=/dev/null
. "$plugin_root/lib/bounded.sh"
dr_mq="$mq"   # the script under test; a probe points it at a mutant
dr_n=0        # a fresh card and branch suffix for each row run
_dr_run() { # _dr_run <box-seconds> [VAR=value...] <script> drain [flags]: one drain call in a time box; sets out, rc
    local box="$1"
    shift
    out=$(cd "$work" && devloop_bounded "$box" env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
        MAXINE_AGENTS_MERGE_SPECULATIONDEPTH=0 "$@" 2>&1); rc=$?
}
_dr_last() { printf '%s\n' "$out" | tail -1; }
_dr_queued() { awk -F'\t' -v c="$1" '$1 == c { f = 1 } END { exit !f }' "$mq_qf" 2>/dev/null; }
_dr_bg() { # _dr_bg <log> [VAR=value...] <script> drain [flags]: a drain in its own process group, in the background; sets dr_pid
    local log="$1"
    shift
    ( cd "$work" || exit 1
      exec perl -e 'setpgrp(0, 0); exec @ARGV' env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files \
          MAXINE_AGENTS_MERGE_SPECULATIONDEPTH=0 "$@" ) >"$log" 2>&1 &
    dr_pid=$!
}
_dr_reap() { # _dr_reap <pid>: wait up to 15 s for a TERMed drain; sets dr_rc (999: still running) and dr_secs
    local n=0 t0 w
    t0=$(date +%s); dr_rc=""
    while kill -0 "$1" 2>/dev/null && [ "$n" -lt 150 ]; do sleep 0.1; n=$((n + 1)); done
    dr_secs=$(( $(date +%s) - t0 ))
    if kill -0 "$1" 2>/dev/null; then dr_rc=999; kill -KILL -- "-$1" 2>/dev/null; fi
    wait "$1" 2>/dev/null; w=$?
    [ "$dr_rc" = 999 ] || dr_rc=$w
}
_dr_group_left() { ps -A -o pgid= 2>/dev/null | awk -v g="$1" '$1 == g' | grep -c . ; }
_dr_go() { dr_n=$((dr_n + 1)); "$1"; }
_dr_unlock() { # a lock whose recorded holder is dead would hold every later row at exit 13
    local p
    [ -d "$l675_rev/merge.lock" ] || return 0
    p=$(cat "$l675_rev/merge.lock/pid" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null && return 0
    rm -rf "${l675_rev:?}/merge.lock"
}
_dr_shared_conflict() { # main moves src/shared.txt, which a lane branched before it also changes
    printf 'main drain %s\n' "$dr_n" > "$work/src/shared.txt"
    git -C "$work" add src/shared.txt && git -C "$work" commit -q -m "main moves shared.txt ($dr_n)"
    git -C "$work" push -q origin main
}

# (a) the happy path: A's CI is pending on the first look and green on every later one. A parks, B merges, the drain
# waits, adds A back by itself, and A merges on its re-entry: one call, exit 0
_dr_row_happy() {
    local a="FIXDA$dr_n" b="FIXDB$dr_n"
    _l675_start "$a" "$b"
    _l675_branch "lane-da$dr_n" "src/lane-da$dr_n.txt"
    _l675_branch "lane-db$dr_n" "src/lane-db$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks-then.json"
    run_mq add "$a" "lane-da$dr_n" >/dev/null; run_mq add "$b" "lane-db$dr_n" >/dev/null
    _dr_run 180 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=120 "$dr_mq" drain --poll-seconds 1
    check_rc "drain (a): one call merges both lanes (exit 0)" 0 "$rc"
    check_contains "drain (a): A was parked on CI" "ci-pending $a lane-da$dr_n" "$out"
    check_contains "drain (a): ...the drain waited in the shell" "drain -- waiting 1s on CI for: $a" "$out"
    check_contains "drain (a): ...and A re-entered from ci-wait, added back by the drain" "$a re-entered from ci-wait" "$out"
    dr_line=$(_dr_last)
    [ "$dr_line" = "drained -- merged: $b $a" ]; report "drain (a): the last line names what merged ($dr_line)" $?
    [ -f "$work/kanban/done/$a-x.md" ] && [ -f "$work/kanban/done/$b-x.md" ]; report "drain (a): ship-finish moved both cards to done/" $?
    [ ! -s "$mq_qf" ]; report "drain (a): the queue is empty" $?
}
_dr_go _dr_row_happy

# (b) each exception ends the drain with process-one's own code and output last; a conflict leaves the lane queued behind it
# unprocessed
_dr_row_conflict() {
    local c="FIXDC$dr_n" d="FIXDD$dr_n"
    _l675_start "$c" "$d"
    _l675_branch "lane-dc$dr_n" src/shared.txt
    _l675_branch "lane-dd$dr_n" "src/lane-dd$dr_n.txt"
    _dr_shared_conflict
    run_mq add "$c" "lane-dc$dr_n" >/dev/null; run_mq add "$d" "lane-dd$dr_n" >/dev/null
    _dr_run 180 "$dr_mq" drain --poll-seconds 1
    check_rc "drain (b): a conflict ends the drain with exit 10" 10 "$rc"
    check_contains "drain (b): ...process-one's own line last" "conflict $c lane-dc$dr_n src/shared.txt" "$(_dr_last)"
    _dr_queued "$d"; report "drain (b): ...and the lane behind it is still queued, untouched" $?
}
_dr_go _dr_row_conflict

_l675_start FIXDE
_l675_branch lane-de src/lane-de.txt
run_mq add FIXDE lane-de >/dev/null
_dr_run 180 MAXINE_AGENTS_GATE_TEST=false "$mq" drain --poll-seconds 1
check_rc "drain (b): a red gate ends the drain with exit 11" 11 "$rc"
check_contains "drain (b): ...process-one's own line last" "gate-failed FIXDE lane-de (merge-gate)" "$(_dr_last)"

_l675_start FIXDF
_l675_branch lane-df src/lane-df.txt
printf '[{"name":"test-linux","bucket":"fail"}]' > "$gh_state/pr-checks.json"
run_mq add FIXDF lane-df >/dev/null
_dr_run 180 "$mq" drain --poll-seconds 1
check_rc "drain (b): red CI ends the drain with exit 18" 18 "$rc"
check_contains "drain (b): ...process-one's own line last" "ci-failed FIXDF lane-df -- PR #42 checks red: test-linux (fail)" "$(_dr_last)"

_l675_start FIXDG
_l675_branch lane-dg src/lane-dg.txt
run_mq add FIXDG lane-dg >/dev/null
_dr_run 180 MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green","review-clean"]' "$mq" drain --poll-seconds 1
check_rc "drain (b): a merge refusal ends the drain with exit 19" 19 "$rc"
check_contains "drain (b): ...process-one's refusal line" "merge-refused FIXDG lane-dg" "$out"
case "$(_dr_last)" in (drain*|*"merge-queue: drain"*) report "drain (b): ...nothing of the drain's after process-one's output" 1 ;; (*) report "drain (b): ...nothing of the drain's after process-one's output" 0 ;; esac

_l675_start FIXDH
_l675_branch lane-dh src/lane-dh.sh
run_mq add FIXDH lane-dh >/dev/null
_dr_run 180 MAXINE_AGENTS_RISK_GATE=block MAXINE_AGENTS_RISK_AUTOMERGECAP=L MAXINE_AGENTS_RISK_UNATTENDEDCAP=L "$mq" drain --poll-seconds 1
check_rc "drain (b): a human hold ends the drain with exit 16" 16 "$rc"
check_contains "drain (b): ...process-one's own line last" "held FIXDH lane-dh tier=" "$(_dr_last)"

# (c) the bound: CI never finishes, so the drain ends with exit 21 near its bound, naming the lane, which is queued again
_dr_row_bound() {
    local l="FIXDI$dr_n" t0 secs
    _l675_start "$l"
    _l675_branch "lane-di$dr_n" "src/lane-di$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$l" "lane-di$dr_n" >/dev/null
    t0=$(date +%s)
    _dr_run 30 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=4 "$dr_mq" drain --poll-seconds 1
    secs=$(( $(date +%s) - t0 ))
    check_rc "drain (c): a CI that never finishes ends the drain at its bound with exit 21" 21 "$rc"
    check_contains "drain (c): ...naming the lane still waiting" "lanes still waiting: $l" "$(_dr_last)"
    [ "$secs" -le 25 ]; report "drain (c): ...within the bound and one run ($secs s)" $?
    _dr_queued "$l"; report "drain (c): ...and the parked lane is queued again" $?
}
_dr_go _dr_row_bound

# (d) a TERM to the drain during its wait on CI ends it at once (143): nothing of its process group is left, the parked
# lane is queued again and no lock is held
_l675_start FIXDJ
_l675_branch lane-dj src/lane-dj.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
run_mq add FIXDJ lane-dj >/dev/null
dr_log="$tmp/drain-term-wait.log"
_dr_bg "$dr_log" "$mq" drain --poll-seconds 30
n=0
while ! grep -q 'drain -- waiting 30s on CI for: FIXDJ' "$dr_log" 2>/dev/null && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
grep -q 'drain -- waiting 30s on CI for: FIXDJ' "$dr_log"; report "drain (d): (fixture) the drain reached its wait on CI" $?
dr_left=$(_dr_group_left "$dr_pid")
[ "$dr_left" -ge 2 ]; report "drain (d): (fixture) the drain and its wait are running ($dr_left in its group)" $?
kill -TERM "$dr_pid" 2>/dev/null
_dr_reap "$dr_pid"
check_rc "drain (d): a TERM during the wait ends the drain (exit 143)" 143 "$dr_rc"
[ "$dr_secs" -le 3 ]; report "drain (d): ...at once ($dr_secs s)" $?
dr_left=$(_dr_group_left "$dr_pid")
[ "$dr_left" = 0 ]; report "drain (d): ...with no process of its group left ($dr_left)" $?
kill -KILL -- "-$dr_pid" 2>/dev/null
_dr_queued FIXDJ; report "drain (d): ...the parked lane is queued again" $?
[ ! -e "$l675_rev/merge.lock" ]; report "drain (d): ...and no queue lock is held" $?

# (e) a TERM to the drain while process-one runs its gate: the gate's process group is TERMed, process-one takes its own
# signal path (no integration worktree, no lock), and the drain waits for it before it exits
printf '#!/bin/bash\nprintf "%%s" "$$" > "${MQ_TERM_MARK:?}"\nexec sleep 60\n' > "$mqt_plugin/scripts/merge-gate.sh"
_l675_start FIXDK
_l675_branch lane-dk src/lane-dk.txt
run_mq add FIXDK lane-dk >/dev/null
dr_mark="$tmp/drain-term-gate.pid"
rm -f "$dr_mark"
_dr_bg "$tmp/drain-term-gate.log" MQ_TERM_MARK="$dr_mark" "$mqt_plugin/scripts/merge-queue.sh" drain --poll-seconds 30
n=0
while [ ! -s "$dr_mark" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
dr_gate=$(cat "$dr_mark" 2>/dev/null)
[ -n "$dr_gate" ] && kill -0 "$dr_gate" 2>/dev/null; report "drain (e): (fixture) process-one is running its gate" $?
kill -TERM "$dr_pid" 2>/dev/null
_dr_reap "$dr_pid"
check_rc "drain (e): a TERM during process-one ends the drain (exit 143)" 143 "$dr_rc"
[ "$dr_secs" -le 5 ]; report "drain (e): ...promptly, the gate stopped with it ($dr_secs s)" $?
[ -n "$dr_gate" ] && ! kill -0 "$dr_gate" 2>/dev/null; report "drain (e): ...the gate process is gone" $?
[ -n "$dr_gate" ] && kill -KILL "$dr_gate" 2>/dev/null
[ ! -d "$work/.claude/worktrees/mq-FIXDK" ]; report "drain (e): ...process-one removed its integration worktree" $?
[ ! -e "$l675_rev/merge.lock" ]; report "drain (e): ...and released the queue lock" $?

# (f) another live process holds the queue lock (process-one's exit 13): the drain never reads that as an empty queue. It
# waits, and once the holder releases the lock it merges the lane
_dr_row_lock() {
    local l="FIXDL$dr_n" lock="$l675_rev/merge.lock" holder
    _l675_start "$l"
    _l675_branch "lane-dl$dr_n" "src/lane-dl$dr_n.txt"
    run_mq add "$l" "lane-dl$dr_n" >/dev/null
    mkdir -p "$lock"
    /bin/bash -c 'sleep 3; rm -rf "$1"' _ "$lock" &
    holder=$!
    printf '%s\n' "$holder" > "$lock/pid"; date -u +%s > "$lock/ts"
    _dr_run 180 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=120 "$dr_mq" drain --poll-seconds 1
    wait "$holder" 2>/dev/null
    check_rc "drain (f): with the lock held by a live process the drain waits, then merges the lane (exit 0)" 0 "$rc"
    check_contains "drain (f): ...it waited for the lock" "drain -- waiting 1s for the queue lock another process holds" "$out"
    check_contains "drain (f): ...then merged the lane" "merged $l (PR #42" "$out"
    dr_line=$(_dr_last)
    [ "$dr_line" = "drained -- merged: $l" ]; report "drain (f): ...and only then reported the queue drained ($dr_line)" $?
    [ -f "$work/kanban/done/$l-x.md" ]; report "drain (f): ship-finish moved the card to done/" $?
}
_dr_go _dr_row_lock

# (g) a lane parked on CI goes back in the queue on every way out: X parks, then C's conflict ends the drain (exit 10); X
# and the lane behind C are both queued, and process-one's conflict line is still the last
_dr_row_requeue() {
    local x="FIXGX$dr_n" c="FIXGC$dr_n" d="FIXGD$dr_n"
    _l675_start "$x" "$c" "$d"
    _l675_branch "lane-gx$dr_n" "src/lane-gx$dr_n.txt"
    _l675_branch "lane-gc$dr_n" src/shared.txt
    _l675_branch "lane-gd$dr_n" "src/lane-gd$dr_n.txt"
    _dr_shared_conflict
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$x" "lane-gx$dr_n" >/dev/null; run_mq add "$c" "lane-gc$dr_n" >/dev/null; run_mq add "$d" "lane-gd$dr_n" >/dev/null
    _dr_run 180 "$dr_mq" drain --poll-seconds 1
    check_rc "drain (g): a conflict after a parked lane ends the drain with exit 10" 10 "$rc"
    check_contains "drain (g): (fixture) X was parked on CI first" "ci-pending $x lane-gx$dr_n" "$out"
    check_contains "drain (g): ...process-one's conflict line is still the last" "conflict $c lane-gc$dr_n src/shared.txt" "$(_dr_last)"
    _dr_queued "$x"; report "drain (g): ...the parked lane is queued again" $?
    _dr_queued "$d"; report "drain (g): ...and so is the lane behind the conflict" $?
}
_dr_go _dr_row_requeue

# (h) a run that hangs (a gate that never returns) is stopped at the drain's per-run ceiling, its whole process group with
# it: exit 14 naming the lane, the gate gone, process-one's own TERM path run (the lock released)
_dr_row_ceiling() {
    local l="FIXDN$dr_n" mark="$tmp/drain-ceiling-$dr_n.pid" t0 secs g n=0
    _l675_start "$l"
    _l675_branch "lane-dn$dr_n" "src/lane-dn$dr_n.txt"
    run_mq add "$l" "lane-dn$dr_n" >/dev/null
    rm -f "$mark"
    t0=$(date +%s)
    _dr_run 30 MAXINE_AGENTS_MQ_DRAIN_RUN_SECONDS=6 MAXINE_AGENTS_GATE_TEST="printf '%s' \"\$\$\" > '$mark'; exec sleep 600" \
        "$dr_mq" drain --poll-seconds 1
    secs=$(( $(date +%s) - t0 ))
    g=$(cat "$mark" 2>/dev/null)
    while [ -n "$g" ] && kill -0 "$g" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    check_rc "drain (h): a run past its ceiling ends the drain with exit 14" 14 "$rc"
    check_contains "drain (h): ...naming the lane it had taken" "ceiling and its process group was stopped (TERM, then KILL); it had taken $l" "$(_dr_last)"
    [ "$secs" -le 20 ]; report "drain (h): ...soon after the ceiling ($secs s)" $?
    [ -n "$g" ] && ! kill -0 "$g" 2>/dev/null; report "drain (h): ...the hung gate is gone (pid ${g:-none})" $?
    [ -z "$g" ] || kill -KILL "$g" 2>/dev/null
    [ ! -e "$l675_rev/merge.lock" ]; report "drain (h): ...and process-one released the queue lock" $?
}
_dr_go _dr_row_ceiling

# (h2) a run stopped at the ceiling after a lane was taken ahead of the head names the lane really taken
_dr_row_ceiling_swap() {
    local k="FIXDK$dr_n" a="FIXDA$dr_n" b="FIXDB$dr_n"
    _l675_start "$k" "$a" "$b"
    _l675_branch "lane-dk$dr_n" "src/lane-dk$dr_n.txt"
    _l675_branch "lane-da$dr_n" "src/lane-dk$dr_n.txt"
    _l675_branch "lane-db$dr_n" "src/lane-db$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$k" "lane-dk$dr_n" >/dev/null
    (cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$dr_mq" process-one) >/dev/null 2>&1
    run_mq add "$a" "lane-da$dr_n" >/dev/null; run_mq add "$b" "lane-db$dr_n" >/dev/null
    _dr_run 60 MAXINE_AGENTS_MERGE_SPECULATIONDEPTH=1 MAXINE_AGENTS_MQ_DRAIN_RUN_SECONDS=6 MAXINE_AGENTS_GATE_TEST="exec sleep 600" "$dr_mq" drain --poll-seconds 1
    check_rc "drain (h2): a run past its ceiling after a swap ends the drain with exit 14" 14 "$rc"
    check_contains "drain (h2): ...naming the lane taken ahead, not the head" "it had taken $b:" "$(_dr_last)"
}
_dr_go _dr_row_ceiling_swap

# (i) a malformed queue entry ahead of a good lane: process-one drops it (exit 12) and the drain goes on to merge the lane
_dr_row_more() {
    local l="FIXDM$dr_n"
    _l675_start "$l"
    _l675_branch "lane-dm$dr_n" "src/lane-dm$dr_n.txt"
    printf '\tlane-ghost\n' > "$mq_qf"
    run_mq add "$l" "lane-dm$dr_n" >/dev/null
    _dr_run 180 "$dr_mq" drain --poll-seconds 1
    check_rc "drain (i): a malformed entry ahead of a lane does not end the drain (exit 0)" 0 "$rc"
    check_contains "drain (i): ...process-one dropped the entry" "malformed head entry dropped" "$out"
    check_contains "drain (i): ...and the drain went on to merge the lane" "merged $l (PR #42" "$out"
    dr_line=$(_dr_last)
    [ "$dr_line" = "drained -- merged: $l" ]; report "drain (i): ...then reported the queue drained ($dr_line)" $?
}
_dr_go _dr_row_more

# (j) an exit 17 with no ci-pending line names no lane to put back: the drain ends with 17 and process-one's own line last
dr_p17="$tmp/drain-p17-plugin"
cp -R "$_mq_pp_copy" "$dr_p17"
awk '{ print } /^process-one\)$/ { print "    echo \"merge-queue: pending, with no lane named\"; exit 17" }' "$_mq_pp_copy/scripts/merge-queue.sh" \
    > "$dr_p17/scripts/merge-queue.sh"
chmod +x "$dr_p17/scripts/merge-queue.sh"
: > "$mq_qf"
_dr_run 60 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=10 "$dr_p17/scripts/merge-queue.sh" drain --poll-seconds 1
check_rc "drain (j): a 17 that names no lane ends the drain with 17" 17 "$rc"
[ "$(_dr_last)" = "merge-queue: pending, with no lane named" ]; report "drain (j): ...process-one's own line last" $?

# (k) at the shipped merge.speculationDepth (1): B is built on A while A waits on CI; the drain parks both and merges both
# once CI is green. The fake host never lands A's squash on main, so B is rebuilt from its own tip before it merges.
_dr_row_spec() {
    local a="FIXDS$dr_n" b="FIXDT$dr_n"
    _l675_start "$a" "$b"
    _l675_branch "lane-ds$dr_n" "src/lane-ds$dr_n.txt"
    _l675_branch "lane-dt$dr_n" "src/lane-dt$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks-then.json"
    run_mq add "$a" "lane-ds$dr_n" >/dev/null; run_mq add "$b" "lane-dt$dr_n" >/dev/null
    _dr_run 240 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=180 MAXINE_AGENTS_MERGE_SPECULATIONDEPTH=1 "$dr_mq" drain --poll-seconds 1
    check_rc "drain (k): at speculation depth 1 one call merges both lanes (exit 0)" 0 "$rc"
    check_contains "drain (k): ...B was built on A and parked" "is built on $a, not merged yet" "$out"
    dr_line=$(_dr_last)
    [ "$dr_line" = "drained -- merged: $a $b" ]; report "drain (k): ...both merged ($dr_line)" $?
    [ -f "$work/kanban/done/$a-x.md" ] && [ -f "$work/kanban/done/$b-x.md" ]; report "drain (k): ship-finish moved both cards to done/" $?
}
_dr_go _dr_row_spec

# (l) a SIGKILL to the drain's pid alone (no trap of its runs) while process-one runs its gate: the box's watcher is the
# drain's own child, sees its parent gone and stops the run's whole process group, so nothing of it runs on unread
_dr_row_kill() {
    local l="FIXDO$dr_n" mark="$tmp/drain-kill-$dr_n.gate" dtmp="$tmp/drain-kill-tmp-$dr_n" g p n=0
    _l675_start "$l"
    _l675_branch "lane-do$dr_n" "src/lane-do$dr_n.txt"
    run_mq add "$l" "lane-do$dr_n" >/dev/null
    rm -f "$mark"; mkdir -p "$dtmp"
    _dr_bg "$tmp/drain-kill-$dr_n.log" TMPDIR="$dtmp" MAXINE_AGENTS_GATE_TEST="printf '%s' \"\$\$\" > '$mark'; exec sleep 600" \
        "$dr_mq" drain --poll-seconds 1
    while [ ! -s "$mark" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
    g=$(cat "$mark" 2>/dev/null)
    p=$(cat "$dtmp"/merge-queue-drain.*/pid 2>/dev/null | head -1)
    case "$p" in (''|0*|*[!0-9]*) p="" ;; esac
    [ -n "$g" ] && kill -0 "$g" 2>/dev/null && [ -n "$p" ]; report "drain (l): (fixture) process-one ($p) is running its gate ($g)" $?
    kill -KILL "$dr_pid" 2>/dev/null
    n=0
    while [ "$n" -lt 50 ]; do
        { [ -n "$g" ] && kill -0 "$g" 2>/dev/null; } || { [ -n "$p" ] && kill -0 "$p" 2>/dev/null; } || break
        sleep 0.1; n=$((n + 1))
    done
    [ -n "$g" ] && ! kill -0 "$g" 2>/dev/null; report "drain (l): a SIGKILL to the drain alone stops the run's gate within 5 s" $?
    [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; report "drain (l): ...and process-one with it" $?
    kill -KILL -- "-$dr_pid" 2>/dev/null
    [ -z "$p" ] || [ "$p" -le 1 ] || kill -KILL -- "-$p" 2>/dev/null
    [ -z "$g" ] || [ "$g" -le 1 ] || kill -KILL "$g" 2>/dev/null
    wait "$dr_pid" 2>/dev/null
    _dr_unlock
}
_dr_go _dr_row_kill

# (m) a parked lane the drain cannot put back (the queue file made unwritable during its wait) is named, the drain ends
# with 14, and it never reports the queue drained
_dr_row_lost() {
    local l="FIXDP$dr_n" log="$tmp/drain-lost-$dr_n.log" n=0
    _l675_start "$l"
    _l675_branch "lane-dp$dr_n" "src/lane-dp$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$l" "lane-dp$dr_n" >/dev/null
    _dr_bg "$log" MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=60 "$dr_mq" drain --poll-seconds 2
    while ! grep -q "drain -- waiting 2s on CI for: $l" "$log" 2>/dev/null && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
    chmod 444 "$mq_qf"
    _dr_reap "$dr_pid"
    chmod 644 "$mq_qf"
    out=$(cat "$log")
    check_rc "drain (m): a parked lane that cannot be put back ends the drain with exit 14" 14 "$dr_rc"
    check_contains "drain (m): ...naming the lane and how to re-add it" "could not put $l back in the queue" "$(_dr_last)"
    case "$out" in (*drained*) report "drain (m): ...and never reports the queue drained" 1 ;; (*) report "drain (m): ...and never reports the queue drained" 0 ;; esac
}
_dr_go _dr_row_lost

# (n) a parked lane that cannot be put back on any other way out: X parks, then E's gate goes red and leaves the queue file
# unwritable. The drain names X on its last line, after process-one's own gate-failed line, and exits 14, not 11
_dr_row_lost_on_exit() {
    local x="FIXNX$dr_n" e="FIXNE$dr_n"
    _l675_start "$x" "$e"
    _l675_branch "lane-nx$dr_n" "src/lane-nx$dr_n.txt"
    _l675_branch "lane-ne$dr_n" "src/lane-ne$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$x" "lane-nx$dr_n" >/dev/null; run_mq add "$e" "lane-ne$dr_n" >/dev/null
    _dr_run 120 MAXINE_AGENTS_GATE_TEST="if test -f src/lane-ne$dr_n.txt; then chmod 444 '$mq_qf'; exit 1; fi" \
        "$dr_mq" drain --poll-seconds 1
    chmod 644 "$mq_qf"
    check_contains "drain (n): (fixture) X was parked on CI" "ci-pending $x lane-nx$dr_n" "$out"
    check_contains "drain (n): (fixture) E's gate went red" "gate-failed $e lane-ne$dr_n (merge-gate)" "$out"
    check_rc "drain (n): a parked lane lost on a gate-red exit ends the drain with 14" 14 "$rc"
    check_contains "drain (n): ...its last line names X and the exit the drain was ending with" \
        "could not put $x back in the queue (left ci-wait) -- re-add it: merge-queue.sh add $x lane-nx$dr_n (the drain was ending with exit 11)" "$(_dr_last)"
}
_dr_go _dr_row_lost_on_exit

# (n2) LOOP676: the same loss behind a lane held for the owner: the drain exits 14, and the 16 it replaced is a fixed token
# at the end of its last line
_dr_row_lost_held() {
    local x="FIXRX$dr_n" h="FIXRH$dr_n"
    _l675_start "$x" "$h"
    _l675_branch "lane-rx$dr_n" "src/lane-rx$dr_n.txt"
    _l675_branch "lane-rh$dr_n" "src/lane-rh$dr_n.sh"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$x" "lane-rx$dr_n" >/dev/null; run_mq add "$h" "lane-rh$dr_n" >/dev/null
    _dr_run 120 MAXINE_AGENTS_RISK_GATE=block MAXINE_AGENTS_RISK_AUTOMERGECAP=L MAXINE_AGENTS_RISK_UNATTENDEDCAP=L \
        MAXINE_AGENTS_GATE_TEST="if test -f src/lane-rh$dr_n.sh; then chmod 444 '$mq_qf'; fi" "$dr_mq" drain --poll-seconds 1
    chmod 644 "$mq_qf"
    check_contains "drain (n2): (fixture) H is held for the owner" "held $h lane-rh$dr_n tier=" "$out"
    check_rc "drain (n2): a parked lane lost behind a hold ends the drain with 14" 14 "$rc"
    dr_line=$(_dr_last)
    case "$dr_line" in (*"could not put $x back"*" ending-exit=16") report "drain (n2): ...its last line names X and ends with ending-exit=16" 0 ;; (*) report "drain (n2): ...its last line names X and ends with ending-exit=16 ($dr_line)" 1 ;; esac
}
_dr_go _dr_row_lost_held

# (n3) LOOP676: and at the bound: X parks in a run that outlives the bound, so the drain ends there; the line names 21
_dr_row_lost_bound() {
    local x="FIXRB$dr_n"
    _l675_start "$x"
    _l675_branch "lane-rb$dr_n" "src/lane-rb$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    run_mq add "$x" "lane-rb$dr_n" >/dev/null
    _dr_run 60 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=4 MAXINE_AGENTS_GATE_TEST="chmod 444 '$mq_qf'; sleep 5" "$dr_mq" drain --poll-seconds 1
    chmod 644 "$mq_qf"
    check_contains "drain (n3): (fixture) X was parked on CI" "ci-pending $x lane-rb$dr_n" "$out"
    check_rc "drain (n3): a parked lane lost at the bound ends the drain with 14" 14 "$rc"
    dr_line=$(_dr_last)
    case "$dr_line" in (*"could not put $x back"*" ending-exit=21") report "drain (n3): ...its last line names X and ends with ending-exit=21" 0 ;; (*) report "drain (n3): ...its last line names X and ends with ending-exit=21 ($dr_line)" 1 ;; esac
}
_dr_go _dr_row_lost_bound

# (o) lanes merged before a bound are named on the bound's line: A merges, B's CI stays pending past the bound (exit 21)
_dr_row_bound_merged() {
    local a="FIXOA$dr_n" b="FIXOB$dr_n"
    _l675_start "$a" "$b"
    _l675_branch "lane-oa$dr_n" "src/lane-oa$dr_n.txt"
    _l675_branch "lane-ob$dr_n" "src/lane-ob$dr_n.txt"
    printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks-then.json"
    run_mq add "$a" "lane-oa$dr_n" >/dev/null; run_mq add "$b" "lane-ob$dr_n" >/dev/null
    _dr_run 60 MAXINE_AGENTS_MQ_DRAIN_BOUND_SECONDS=8 "$dr_mq" drain --poll-seconds 1
    check_contains "drain (o): (fixture) A merged" "merged $a (PR #42" "$out"
    check_rc "drain (o): B's CI pending past the bound ends the drain with 21" 21 "$rc"
    check_contains "drain (o): ...and the bound's line names A as merged and B as waiting" "merged: $a; lanes still waiting: $b" "$(_dr_last)"
}
_dr_go _dr_row_bound_merged

# (p) a run that cannot be started (the script the drain runs is not executable): exit 14, said so
dr_pnx="$tmp/drain-noexec-plugin"
rm -rf "${dr_pnx:?}"
cp -R "$_mq_pp_copy" "$dr_pnx"
cp "$_mq_pp_copy/scripts/merge-queue.sh" "$dr_pnx/scripts/mq-noexec.sh"
chmod 644 "$dr_pnx/scripts/mq-noexec.sh"
: > "$mq_qf"
_dr_run 30 /bin/bash "$dr_pnx/scripts/mq-noexec.sh" drain --poll-seconds 1
check_rc "drain (p): a run that cannot be started ends the drain with 14" 14 "$rc"
check_contains "drain (p): ...saying so" "drain -- process-one could not be started (rc 127)" "$(_dr_last)"

# --- mutants: one drain arm removed from a scratch copy of the plugin; the row that covers it must go red ----------------
_dr_mutant() { # _dr_mutant <name> <sed-expr>: dr_mut, a copy of the plugin under test with merge-queue.sh mutated
    dr_mut="$tmp/dr-mut-$1"
    rm -rf "${dr_mut:?}"
    cp -R "$_mq_pp_copy" "$dr_mut"
    sed "$2" "$_mq_pp_copy/scripts/merge-queue.sh" > "$dr_mut/scripts/merge-queue.sh"
    chmod +x "$dr_mut/scripts/merge-queue.sh"
    ! cmp -s "$_mq_pp_copy/scripts/merge-queue.sh" "$dr_mut/scripts/merge-queue.sh"; report "drain mutant $1: the sed changes the script" $?
}
_dr_probe() { # _dr_probe <name> <row>: the row, run against the mutant, must go red
    local r
    dr_n=$((dr_n + 1))
    ( fail=0; dr_mq="$dr_mut/scripts/merge-queue.sh"; "$2" >/dev/null 2>&1; [ "$fail" -eq 0 ] ); r=$?
    [ "$r" -ne 0 ]; report "drain mutant $1: $2 goes red without it" $?
    _dr_unlock
}
_dr_mutant park '/# GUARD:drainpark$/d'
_dr_probe park _dr_row_happy
_dr_mutant lock '/# GUARD:drainlock$/s/\[ "\$dr_rc" -eq 13 \] || //'
_dr_probe lock _dr_row_lock
_dr_mutant requeue '/# GUARD:drainlost$/s/_mq_drain_requeue "\$x" || x=14/:/'
_dr_probe requeue _dr_row_requeue
_dr_mutant bound '/# GUARD:drainbound$/d'
_dr_probe bound _dr_row_bound
_dr_mutant ceiling 's/"\$_DL_BOX_PERL" "\$dr_ceil"/"$_DL_BOX_PERL" 999999/'
_dr_probe ceiling _dr_row_ceiling
_dr_mutant exit '/# GUARD:drainexit$/s/exit "\$dr_rc"/continue/'
_dr_probe exit _dr_row_conflict
_dr_mutant more '/# GUARD:drainmore$/d'
_dr_probe more _dr_row_more
_dr_mutant watcher 's/perl -e "\$_DL_BOX_PERL" "\$dr_ceil"/devloop_bounded "$dr_ceil"/'
_dr_probe watcher _dr_row_kill
_dr_mutant lost 's/_mq_drain_requeue 14 || exit 14$/_mq_drain_requeue 14/'
_dr_probe lost _dr_row_lost
_dr_mutant lostexit '/# GUARD:drainlost$/s/ || x=14//'
_dr_probe lostexit _dr_row_lost_on_exit
_dr_mutant token 's/ ending-exit=\$1"$/"/'
_dr_probe token _dr_row_lost_held
_dr_mutant boundlost '/# GUARD:drainboundlost$/s/_mq_drain_requeue 21/_mq_drain_requeue 14/'
_dr_probe boundlost _dr_row_lost_bound
_dr_mutant boundmerged '/# GUARD:drainboundmerged$/s/merged:\${dr_merged:- nothing}; //'
_dr_probe boundmerged _dr_row_bound_merged

if [ "$fail" -eq 0 ]; then
    echo "check-merge-queue-drain: ok (all checks passed)"
    exit 0
fi
echo "check-merge-queue-drain: $fail check(s) failed" >&2
exit 1
