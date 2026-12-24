#!/bin/bash
# tests/check-merge-queue-spec.sh -- selftest for the speculation, gated-ref and ordering rows of
# plugins/maxine-agents/scripts/merge-queue.sh (merge.speculationDepth, merge.gatedRef, the ordering pick),
# split out of check-merge-queue.sh so the run-all sharder can run it beside that file. It builds its own
# fixture, fake gh and bare origin; each row's ok line ends with the row's elapsed seconds.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
mq="$plugin_root/scripts/merge-queue.sh"
lane="$plugin_root/scripts/swarm-lane.sh"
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
sp_last=$SECONDS   # when the previous line was reported
sp_l=""            # the row now running; sp_t0 is when it began
sp_t0=$SECONDS
report() {
    local sfx="" l
    case "$1" in
        (LOOP67[235]" mutant"*|LOOP682" mutant"*) sfx=" ($((SECONDS - sp_last))s)" ;;
        (LOOP67[235]" ("*|LOOP682" ("*) l="${1%%)*}"
            [ "$l" = "$sp_l" ] || { sp_l="$l"; sp_t0=$sp_last; }
            sfx=" ($((SECONDS - sp_t0))s)" ;;
    esac
    sp_last=$SECONDS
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
if [ "${1:-}" = pr ] && [ "${2:-}" = comment ]; then   # LOOP692: the text of the last comment posted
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

# =============================================================================
# 19. LOOP675: speculation (merge.speculationDepth). While lane k waits on CI, the next lane is rebased onto k's pushed
# head, gated and pushed there, and parks in ci-wait until k merges; once k's squash is on main its head holds main
# (contained), so its re-add merges with no second gate run and no push. A lane under it that is dropped or sent to rework
# rebuilds it from its own tip on main, never merged carrying k's commits. A red gate on a speculative head runs once
# more, then the lane is rebuilt on main, and so is a conflict onto k's head or a candidate that would be held. The depth
# caps how many lanes a head may carry. A re-added k still counts as waiting; a rebuild cut short keeps its old record.
# =============================================================================
unset MAXINE_AGENTS_MERGE_SPECULATIONDEPTH
l675_pushlog="$tmp/l675-push.log"
: > "$l675_pushlog"
printf '#!/bin/bash\nprintf "%%s %%s %%s\\n" "$1" "$2" "$3" >> "%s"\nexit 0\n' "$l675_pushlog" > "$origin/hooks/update"
chmod +x "$origin/hooks/update"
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
_l675_run() { # _l675_run <card> <branch> [env...]: add + process-one
    local c="$1" b="$2"
    shift 2
    run_mq add "$c" "$b" >/dev/null
    out=$(cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$@" "$mq" process-one 2>&1); rc=$?
}
_l675_remote() { git -C "$origin" rev-parse --verify -q "refs/heads/$1" 2>/dev/null; }
_l675_has() { git -C "$work" merge-base --is-ancestor "$1" "$2" 2>/dev/null; }   # _l675_has <commit> <head>
_l675_gates() { grep -c "at $1" "$GATE_LOG" 2>/dev/null || true; }
_l675_squash() { # _l675_squash <head> <path>: GitHub's squash of a merged lane lands on main (the fake only flips the PR state)
    git -C "$work" checkout -q main
    git -C "$work" fetch -q origin main && git -C "$work" reset -q --hard refs/remotes/origin/main
    git -C "$work" checkout -q "$1" -- "$2"; git -C "$work" commit -q -m "squash of $1"
    git -C "$work" push -q origin main
    git -C "$work" fetch -q origin main
    printf 'OPEN' > "$gh_state/pr-state"
}
l675_rev=$(git -C "$work" rev-parse --absolute-git-dir)/maxine-agents/swarm
_l675_report() { # _l675_report <file> <pass> <head7>: a clean review report with one older fault
    printf '## review-%s -- LOOP675 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Older faults\n- O1 an old fault, says %s of %s -- a.c:1 -- Proof: ran it -- Fix: y\n### Notes (max 5)\nCounted: 0 notes total, 0 unproven observations dropped\n' \
        "$2" "$3" "$2" "$3" > "$1"
}
_l692_posted() { # _l692_posted <reviewed tip>: the last comment posted names that commit and holds its older faults; the security pass's are counted
    local h7 p f="$gh_state/comment-body"
    h7=$(printf '%s' "$1" | cut -c1-7)
    grep -q "^From the review of $h7, before the merge queue rebuilt this change\.\$" "$f" 2>/dev/null || return 1
    for p in correctness spec; do grep -q "^    - O1 an old fault, says $p of $h7 -- " "$f" || return 1; done
    grep -q "^The older faults and Notes of the security review (1) are left out, .* --head $1\`" "$f"
}
_l675_stamp() { # _l675_stamp <card> <head>: a clean three-pass review stamp for <head> against main
    local h7 r="$tmp/l675-reports"
    h7=$(printf '%s' "$2" | cut -c1-7)
    mkdir -p "$r"
    _l675_report "$r/c-$h7.md" correctness "$h7"; _l675_report "$r/s-$h7.md" security "$h7"; _l675_report "$r/p-$h7.md" spec "$h7"
    (cd "$work" && "$plugin_root/scripts/review-stamp.sh" write --head "$2" --base "$(git rev-parse refs/remotes/origin/main)" --card "$1" \
        --pass correctness="$r/c-$h7.md" --pass security="$r/s-$h7.md" --pass spec="$r/p-$h7.md") >/dev/null 2>&1
}
l675_review='["tests-green","review-clean"]'

# (a) k (FIXSA, an M shell file) parks in ci-wait; k+1 (FIXSB, an L text file) is built on k's head and parks too; k merges,
# its squash lands on main; k+1's re-add merges with no gate run and no push. The review leg is on throughout.
_l675_start FIXSA FIXSB
_l675_branch lane-sa src/lane-sa.sh
_l675_branch lane-sb src/lane-sb.txt
sa_tip=$(git -C "$work" rev-parse lane-sa); sb_tip=$(git -C "$work" rev-parse lane-sb)
_l675_stamp FIXSA "$sa_tip" && _l675_stamp FIXSB "$sb_tip"; report "LOOP675 (a): (fixture) clean review stamps for both lane tips" $?
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSA lane-sa MAXINE_AGENTS_GATE_PRREQUIRES="$l675_review"
check_rc "LOOP675 (a): k parks in ci-wait (exit 17)" 17 "$rc"
sa_head=$(_l675_remote lane-sa)
rm -f "$gh_state/comment-body"
_l675_run FIXSB lane-sb MAXINE_AGENTS_GATE_PRREQUIRES="$l675_review"
check_rc "LOOP675 (a): k+1 built on k parks in ci-wait (exit 17)" 17 "$rc"
check_contains "LOOP675 (a): ...the message names the lane under it" "is built on FIXSA, not merged yet" "$out"
_l692_posted "$sb_tip"; report "LOOP692: (a) k+1's posted receipt holds the older faults of the review of its own tip, and names that commit" $?
sb_head=$(_l675_remote lane-sb)
_l675_has "$sa_head" "$sb_head"; report "LOOP675 (a): k+1's pushed head is built on k's pushed head" $?
[ "$(git -C "$work" rev-parse "$sb_head^")" = "$sa_head" ]; report "LOOP675 (a): ...its own commit right on top of it" $?
l675_n=$(_l675_gates "$sb_head")
[ "$l675_n" = 1 ]; report "LOOP675 (a): k+1 was gated once on that head ($l675_n)" $?
grep -q "^pr merge lane-s[ab] " "$gh_state/calls.log" && report "LOOP675 (a): nothing was merged yet" 1 || report "LOOP675 (a): nothing was merged yet" 0
[ "$(cat "$gh_state/pr-checks-calls" 2>/dev/null || echo 0)" = 1 ]; report "LOOP675 (a): k+1's checks were not read while k is unmerged (one read: k's)" $?
check_contains "LOOP675 (a): k+1's tier is its own change (L), not k's shell file" '"tier":"L"' "$(cd "$work" && "$lane" get FIXSB)"
printf '%s\t%s\n%s\t%s\n' FIXSA "$sa_head" FIXSB "$sb_head" > "$tmp/l675-rec"
cmp -s "$tmp/l675-rec" "$l675_rev/spec-FIXSB"; report "LOOP675 (a): the record names the lane under it and the head" $?
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSA lane-sa MAXINE_AGENTS_GATE_PRREQUIRES="$l675_review"
check_rc "LOOP675 (a): k merges once its checks pass (exit 0)" 0 "$rc"
_l675_squash "$sa_head" src/lane-sa.sh
_l675_pushes() { grep "refs/heads/$1 " "$l675_pushlog" | grep -vc ' 0000000000000000000000000000000000000000$'; }   # the branch delete aside
g_before=$(grep -c . "$GATE_LOG"); p_before=$(_l675_pushes lane-sb)
: > "$gh_state/calls.log"
_l675_run FIXSB lane-sb MAXINE_AGENTS_GATE_PRREQUIRES="$l675_review"
check_rc "LOOP675 (a): k+1 merges after k's squash (exit 0)" 0 "$rc"
check_contains "LOOP675 (a): ...on the ci-wait fast path (contained in the moved base)" "head unchanged and contained in the moved base" "$out"
[ "$(grep -c . "$GATE_LOG")" = "$g_before" ]; report "LOOP675 (a): ...with no gate run" $?
[ "$(_l675_pushes lane-sb)" = "$p_before" ]; report "LOOP675 (a): ...and no push to its branch (the delete aside)" $?
grep -q "^pr merge lane-sb .*--match-head-commit $sb_head" "$gh_state/calls.log"; report "LOOP675 (a): the merge pins the speculative head" $?
(cd "$work" && "$plugin_root/scripts/review-stamp.sh" show --head "$sb_head") >/dev/null 2>&1; report "LOOP675 (a): k+1's review stamp was carried to the speculative head" $?
[ -f "$work/kanban/done/FIXSB-x.md" ]; report "LOOP675 (a): ship-finish moved FIXSB to done/" $?
[ ! -e "$l675_rev/spec-FIXSB" ]; report "LOOP675 (a): the record is gone once merged" $?

# mutant: the queue does not name the reviewed tip, so the receipt of a lane built on another one holds no older fault
l692_mut="$tmp/l692-mut"
rm -rf "${l692_mut:?}"
cp -R "$_mq_pp_copy" "$l692_mut"
sed 's/ --reviewed-head "\$branch_sha"//' "$_mq_pp_copy/scripts/merge-queue.sh" > "$l692_mut/scripts/merge-queue.sh"
chmod +x "$l692_mut/scripts/merge-queue.sh"
! cmp -s "$_mq_pp_copy/scripts/merge-queue.sh" "$l692_mut/scripts/merge-queue.sh"; report "LOOP692 mutant: the sed drops the reviewed head from the receipt call" $?
_l675_start FIXOA FIXOB
_l675_branch lane-oa src/lane-oa.txt
_l675_branch lane-ob src/lane-ob.txt
ob_tip=$(git -C "$work" rev-parse lane-ob)
_l675_stamp FIXOB "$ob_tip"
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXOA lane-oa
rm -f "$gh_state/comment-body"
( mq="$l692_mut/scripts/merge-queue.sh"; _l675_run FIXOB lane-ob; [ "$rc" = 17 ] )
report "LOOP692 mutant: (fixture) k+1 parks on k" $?
[ -s "$gh_state/comment-body" ] && ! _l692_posted "$ob_tip"; report "LOOP692 mutant: without the reviewed head, the row on the posted receipt goes red" $?

# (b) k is sent to rework (its CI goes red): k+1's re-add rebuilds it from its own tip on main and merges that, never the
# head carrying k's commits
_l675_start FIXSC FIXSD
_l675_branch lane-sc src/lane-sc.txt
_l675_branch lane-sd src/lane-sd.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSC lane-sc
check_rc "LOOP675 (b): (fixture) k parks in ci-wait" 17 "$rc"
sc_head=$(_l675_remote lane-sc)
_l675_run FIXSD lane-sd
check_rc "LOOP675 (b): (fixture) k+1 parks on k" 17 "$rc"
_l675_has "$sc_head" "$(_l675_remote lane-sd)"; report "LOOP675 (b): (fixture) k+1's head carries k's commit" $?
printf '[{"name":"test-linux","bucket":"fail"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSC lane-sc
check_rc "LOOP675 (b): (fixture) k's CI goes red: exit 18, rework" 18 "$rc"
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
: > "$gh_state/calls.log"
_l675_run FIXSD lane-sd
check_rc "LOOP675 (b): k+1 is rebuilt and merged (exit 0)" 0 "$rc"
check_contains "LOOP675 (b): ...the run says it rebuilds" "rebuilding it from its own tip" "$out"
sd_merged=$(sed -n 's/^pr merge lane-sd .*--match-head-commit \([0-9a-f]*\).*/\1/p' "$gh_state/calls.log" | tail -1)
[ -n "$sd_merged" ] && ! _l675_has "$sc_head" "$sd_merged"; report "LOOP675 (b): the merged head does not carry k's commit (${sd_merged:-no merge})" $?
[ -n "$sd_merged" ] && _l675_has "$(git -C "$work" rev-parse refs/remotes/origin/main)" "$sd_merged"; report "LOOP675 (b): ...it is built on main" $?

# (b2) k is held for a person (human-gate) instead: k+1's re-add likewise rebuilds it on main
_l675_start FIXSV FIXSW
_l675_branch lane-sv src/lane-sv.txt
_l675_branch lane-sw src/lane-sw.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSV lane-sv
check_rc "LOOP675 (b2): (fixture) k parks in ci-wait" 17 "$rc"
sv_head=$(_l675_remote lane-sv)
_l675_run FIXSW lane-sw
_l675_has "$sv_head" "$(_l675_remote lane-sw)"; report "LOOP675 (b2): (fixture) k+1 parks on k (rc $rc)" $?
(cd "$work" && "$lane" set FIXSV state=human-gate) >/dev/null 2>&1
_l675_run FIXSW lane-sw
check_rc "LOOP675 (b2): with k held for a person, k+1 is rebuilt and parks on its own (exit 17)" 17 "$rc"
check_contains "LOOP675 (b2): ...the run says it rebuilds" "rebuilding it from its own tip" "$out"
sw_head=$(_l675_remote lane-sw)
! _l675_has "$sv_head" "$sw_head" && _l675_has "$(git -C "$work" rev-parse refs/remotes/origin/main)" "$sw_head"; report "LOOP675 (b2): ...its pushed head is built on main, without k's commit" $?

# (c) a red gate on a speculative head runs once more, then the lane is rebuilt on main (where its gate is green)
_l675_start FIXSE FIXSF
_l675_branch lane-se src/lane-se.txt
_l675_branch lane-sf src/lane-sf.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSE lane-se
check_rc "LOOP675 (c): (fixture) k parks in ci-wait" 17 "$rc"
se_head=$(_l675_remote lane-se)
g_before=$(grep -c . "$GATE_LOG")
_l675_run FIXSF lane-sf MAXINE_AGENTS_GATE_TEST='echo "gate ran in $(pwd) at $(git rev-parse HEAD)" >> "$GATE_LOG"; test ! -e src/lane-se.txt'
check_rc "LOOP675 (c): rebuilt on main, the lane parks in ci-wait (exit 17)" 17 "$rc"
check_contains "LOOP675 (c): the red gate ran once more" "running it once more" "$out"
check_contains "LOOP675 (c): ...then the lane was built on the default branch" "red again on FIXSF's head built on FIXSE -- building it on the default branch" "$out"
sf_head=$(_l675_remote lane-sf)
! _l675_has "$se_head" "$sf_head"; report "LOOP675 (c): the pushed head does not carry k's commit" $?
l675_n=$(( $(grep -c . "$GATE_LOG") - g_before ))
[ "$(_l675_gates "$sf_head")" = 1 ] && [ "$l675_n" = 3 ]; report "LOOP675 (c): two gate runs on the speculative head, one on the rebuilt head ($l675_n in all)" $?
[ ! -e "$l675_rev/spec-FIXSF" ]; report "LOOP675 (c): no record for a lane built on main" $?
grep -q "built on FIXSE, run once more:" "$l675_rev/gate-FIXSF.log" 2>/dev/null; report "LOOP675 (c): the first red output on the speculative head is kept in the gate log" $?

# (d) the depth: k (FIXSG) on main and k+1 (FIXSH) on k wait on CI; FIXSI is built on main at 0, on k at 1 (default) and on
# a malformed value, on k+1 at 2 and at 3 (read as 2)
_l675_start FIXSG FIXSH FIXSI
_l675_branch lane-sg src/lane-sg.txt
_l675_branch lane-sh src/lane-sh.txt
_l675_branch lane-si src/lane-si.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSG lane-sg
sg_head=$(_l675_remote lane-sg)
_l675_run FIXSH lane-sh
sh_head=$(_l675_remote lane-sh)
_l675_has "$sg_head" "$sh_head"; report "LOOP675 (d): (fixture) k+1 is built on k" $?
for l675_d in 0:main 1:k abc:k 2:k+1 3:k+1; do
    (cd "$work" && "$lane" clear FIXSI) >/dev/null 2>&1
    _l675_run FIXSI lane-si MAXINE_AGENTS_MERGE_SPECULATIONDEPTH="${l675_d%%:*}"
    si_head=$(_l675_remote lane-si)
    case "${l675_d#*:}" in
        main) ! _l675_has "$sg_head" "$si_head" && ! _l675_has "$sh_head" "$si_head" ;;
        k) _l675_has "$sg_head" "$si_head" && ! _l675_has "$sh_head" "$si_head" ;;
        k+1) _l675_has "$sh_head" "$si_head" ;;
    esac
    report "LOOP675 (d): depth ${l675_d%%:*} builds on ${l675_d#*:} (rc $rc)" $?
done

_l675_pop() { out=$(cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$mq" process-one 2>&1); rc=$?; }
# (e) the orchestrator re-adds the waiting lanes, k+1 first, then a new lane, then k: k sits queued with its head unchanged,
# so it still counts as waiting. k+1 parks again with no rebuild and no gate run, the new lane is built on k, and k
# re-enters from ci-wait as before.
_l675_start FIXSJ FIXSK FIXSX
_l675_branch lane-sj src/lane-sj.txt
_l675_branch lane-sk src/lane-sk.txt
_l675_branch lane-sx src/lane-sx.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSJ lane-sj
sj_head=$(_l675_remote lane-sj)
_l675_run FIXSK lane-sk
sk_head=$(_l675_remote lane-sk)
_l675_has "$sj_head" "$sk_head"; report "LOOP675 (e): (fixture) k+1 parks on k (rc $rc)" $?
g_before=$(grep -c . "$GATE_LOG")
run_mq add FIXSK lane-sk >/dev/null; run_mq add FIXSX lane-sx >/dev/null; run_mq add FIXSJ lane-sj >/dev/null
_l675_pop
check_rc "LOOP675 (e): k+1, popped while k sits queued, parks again (exit 17)" 17 "$rc"
check_contains "LOOP675 (e): ...still built on k" "is built on FIXSJ, not merged yet" "$out"
[ "$(_l675_remote lane-sk)" = "$sk_head" ]; report "LOOP675 (e): ...its pushed head unchanged" $?
l675_n=$(( $(grep -c . "$GATE_LOG") - g_before ))
[ "$l675_n" = 0 ]; report "LOOP675 (e): ...with no gate run ($l675_n)" $?
_l675_pop
sx_head=$(_l675_remote lane-sx)
_l675_has "$sj_head" "$sx_head" && ! _l675_has "$sk_head" "$sx_head"; report "LOOP675 (e): a new lane popped while k sits queued is built on k (rc $rc)" $?
_l675_pop
check_rc "LOOP675 (e): k re-enters from ci-wait (exit 17)" 17 "$rc"
check_contains "LOOP675 (e): ...with no rebuild" "FIXSJ re-entered from ci-wait" "$out"

# (f) a speculative candidate that would be held for a person (risk.gate=block, caps L, k+1 adds a shell file) is rebuilt on
# main in the same run and held there
_l675_start FIXSP FIXSQ
_l675_branch lane-sp src/lane-sp.txt
_l675_branch lane-sq src/lane-sq.sh
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSP lane-sp
check_rc "LOOP675 (f): (fixture) k parks in ci-wait" 17 "$rc"
sp_head=$(_l675_remote lane-sp)
_l675_run FIXSQ lane-sq MAXINE_AGENTS_RISK_GATE=block MAXINE_AGENTS_RISK_AUTOMERGECAP=L MAXINE_AGENTS_RISK_UNATTENDEDCAP=L
check_rc "LOOP675 (f): k+1 is held for a person (exit 16)" 16 "$rc"
check_contains "LOOP675 (f): ...after the speculative candidate was turned down" "FIXSQ's head built on FIXSP would be held for a person -- building it on the default branch" "$out"
sq_head=$(_l675_remote lane-sq)
! _l675_has "$sp_head" "$sq_head" && _l675_has "$(git -C "$work" rev-parse refs/remotes/origin/main)" "$sq_head"; report "LOOP675 (f): ...the held head is built on main, without k's commit" $?
[ ! -e "$l675_rev/spec-FIXSQ" ]; report "LOOP675 (f): ...and has no record" $?

# (g) k and k+1 add the same file: k+1 does not rebase onto k's head, so it is built on main in the same run
_l675_start FIXSR FIXSS
_l675_branch lane-sr src/l675-same.txt
_l675_branch lane-ss src/l675-same.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXSR lane-sr
check_rc "LOOP675 (g): (fixture) k parks in ci-wait" 17 "$rc"
sr_head=$(_l675_remote lane-sr)
_l675_run FIXSS lane-ss
check_rc "LOOP675 (g): k+1 parks in ci-wait (exit 17)" 17 "$rc"
check_contains "LOOP675 (g): ...after the rebase onto k's head conflicted" "FIXSS does not rebase cleanly onto FIXSR's head -- building it on the default branch" "$out"
ss_head=$(_l675_remote lane-ss)
! _l675_has "$sr_head" "$ss_head" && _l675_has "$(git -C "$work" rev-parse refs/remotes/origin/main)" "$ss_head"; report "LOOP675 (g): ...its pushed head is built on main, without k's commit" $?

# (h) a rebuild that ends before its push (a red gate: exit 11) leaves the PR at the speculative head; the record naming
# it stays where the merge guard reads it, so a hand-run merge of that head is still refused. A later push drops it.
_l675_start FIXST FIXSU
_l675_branch lane-st src/lane-st.txt
_l675_branch lane-su src/lane-su.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXST lane-st
st_head=$(_l675_remote lane-st)
_l675_run FIXSU lane-su
su_head=$(_l675_remote lane-su)
_l675_has "$st_head" "$su_head"; report "LOOP675 (h): (fixture) k+1 parks on k (rc $rc)" $?
git -C "$work" checkout -q lane-su
printf 'more\n' > "$work/src/lane-su-2.txt"; git -C "$work" add src/lane-su-2.txt; git -C "$work" commit -q -m "lane-su: one more commit"
git -C "$work" checkout -q main
_l675_run FIXSU lane-su MAXINE_AGENTS_GATE_TEST='echo "gate ran in $(pwd) at $(git rev-parse HEAD)" >> "$GATE_LOG"; exit 1'
check_rc "LOOP675 (h): (fixture) k+1's rebuild is red: exit 11" 11 "$rc"
[ "$(_l675_remote lane-su)" = "$su_head" ]; report "LOOP675 (h): (fixture) its PR is still at the speculative head" $?
_l675_guard() { # _l675_guard <head>: the merge guard on a hand-run merge of <head>; sets gout, grc
    gout=$(printf '{"tool_name":"Bash","tool_input":{"command":"gh pr merge %s --squash --match-head-commit %s"},"cwd":"%s"}' "$1" "$1" "$work" \
        | (cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" MAXINE_AGENTS_MERGE_CICHECKS=off "$plugin_root/hooks/guard-risk-tier.sh") 2>&1); grc=$?
}
_l675_guard "$su_head"
[ "$grc" -eq 2 ] && case "$gout" in *"reason=merge-speculative"*) true ;; *) false ;; esac
report "LOOP675 (h): a hand-run merge of that head is still refused as merge-speculative (rc $grc; ${gout:0:160})" $?
_l675_run FIXSU lane-su
check_rc "LOOP675 (h): (fixture) its next run pushes a new head and parks (exit 17)" 17 "$rc"
! ls "$l675_rev"/spec-FIXSU.prev.* >/dev/null 2>&1; report "LOOP675 (h): ...the set-aside record is gone once a new head is pushed" $?
rm -f "$origin/hooks/update"

# =============================================================================
# 20. LOOP673: merge.gatedRef. With it true, the push after a passing merge gate carries refs/maxine-agents/gated/<card>
# at the gated head in the same atomic push, so a pull-request run that starts on that push can already read which head
# the gate passed; a red gate pushes none, a refused push sets none, and once the lane merges (at once, or from ci-wait)
# the ref is gone from the remote. With the key unset the push carries the branch alone and nothing is deleted. A stale
# ref for the card is overwritten; a ref moved off the merged head is not deleted (the delete is leased). One mutant.
# =============================================================================
l673_log="$tmp/l673-receive.log"
: > "$l673_log"
# pre-receive reads every ref of one push on its stdin: a "push" line, then "<old> <new> <ref>" lines
printf '#!/bin/bash\n{ echo push; cat; } >> "%s"\nexit 0\n' "$l673_log" > "$origin/hooks/pre-receive"
chmod +x "$origin/hooks/pre-receive"
l673_on="MAXINE_AGENTS_MERGE_GATEDREF=true"
_l673_gated() { git -C "$origin" rev-parse --verify -q "refs/maxine-agents/gated/$1" 2>/dev/null; }
_l673_merged() { sed -n "s/^pr merge $1 .*--match-head-commit \\([0-9a-f]*\\).*/\\1/p" "$gh_state/calls.log" | tail -1; }
_l673_lines() { grep -c " refs/maxine-agents/gated/$1\$" "$l673_log" 2>/dev/null || true; }
_l673_one_push() { # _l673_one_push <branch> <card> <head>: rc 0 when one push set both the branch and the gated ref to <head>
    awk -v b="refs/heads/$1" -v g="refs/maxine-agents/gated/$2" -v h="$3" '
        $0 == "push" { if (hb && hg) ok = 1; hb = 0; hg = 0; next }
        $3 == b && $2 == h { hb = 1 }
        $3 == g && $2 == h { hg = 1 }
        END { if (hb && hg) ok = 1; exit !ok }' "$l673_log"
}

# (a) a green gate: the branch and the gated ref land in one push at the gated head; the merge deletes the ref
_l675_start FIXGA
_l675_branch lane-ga src/lane-ga.txt
_l675_run FIXGA lane-ga "$l673_on"
check_rc "LOOP673 (a): a green lane with merge.gatedRef merges (exit 0)" 0 "$rc"
ga_head=$(_l673_merged lane-ga)
[ -n "$ga_head" ] && _l673_one_push lane-ga FIXGA "$ga_head"
report "LOOP673 (a): one push set the branch and refs/maxine-agents/gated/FIXGA to the gated head (${ga_head:-no merge})" $?
[ -z "$(_l673_gated FIXGA)" ]; report "LOOP673 (a): after the merge the gated ref is gone from the remote" $?
grep -q "^$ga_head 0000000000000000000000000000000000000000 refs/maxine-agents/gated/FIXGA\$" "$l673_log"
report "LOOP673 (a): ...deleted from the head it named" $?

# (b) a red gate: exit 11 and no gated ref anywhere
_l675_start FIXGB
_l675_branch lane-gb src/lane-gb.txt
_l675_run FIXGB lane-gb "$l673_on" MAXINE_AGENTS_GATE_TEST='echo "gate ran in $(pwd) at $(git rev-parse HEAD)" >> "$GATE_LOG"; exit 1'
check_rc "LOOP673 (b): (fixture) a red gate exits 11" 11 "$rc"
gb_lines=$(_l673_lines FIXGB)
[ -z "$(_l673_gated FIXGB)" ] && [ "$gb_lines" = 0 ]; report "LOOP673 (b): a red gate pushes no gated ref ($gb_lines line(s))" $?

# (c) a refused push (the remote branch moved off the queue's lease): exit 14 and no gated ref, the push is atomic
_l675_start FIXGC
_l675_branch lane-gc src/lane-gc.txt
git -C "$work" push -q origin lane-gc
git -C "$work" fetch -q origin
gc_other=$(git -C "$work" commit-tree "$(git -C "$work" rev-parse 'lane-gc^{tree}')" -p lane-gc -m "someone else" </dev/null)
git -C "$work" push -q origin "$gc_other:refs/heads/lane-gc"
git -C "$work" update-ref refs/remotes/origin/lane-gc "$(git -C "$work" rev-parse lane-gc)"
_l675_run FIXGC lane-gc "$l673_on"
check_rc "LOOP673 (c): (fixture) a push refused by its lease exits 14" 14 "$rc"
[ -z "$(_l673_gated FIXGC)" ]; report "LOOP673 (c): a refused push sets no gated ref" $?

# (d) ci-wait: the gated ref stays while CI runs; the re-add merges on the fast path (no push) and deletes it
_l675_start FIXGD
_l675_branch lane-gd src/lane-gd.txt
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXGD lane-gd "$l673_on"
check_rc "LOOP673 (d): (fixture) the lane parks in ci-wait (exit 17)" 17 "$rc"
gd_head=$(_l675_remote lane-gd)
[ -n "$gd_head" ] && [ "$(_l673_gated FIXGD)" = "$gd_head" ]; report "LOOP673 (d): the gated ref names the pushed head while CI runs" $?
printf '[{"name":"test-linux","bucket":"pass"}]' > "$gh_state/pr-checks.json"
gd_lines=$(_l673_lines FIXGD)
_l675_run FIXGD lane-gd "$l673_on"
check_rc "LOOP673 (d): the re-added lane merges (exit 0)" 0 "$rc"
check_contains "LOOP673 (d): ...on the ci-wait fast path" "re-entered from ci-wait" "$out"
[ -z "$(_l673_gated FIXGD)" ] && [ "$(_l673_lines FIXGD)" = "$((gd_lines + 1))" ]
report "LOOP673 (d): the fast path pushes no new gated ref and deletes the one it merged" $?

# (e) the key unset: the push carries the branch alone, and nothing is deleted
_l675_start FIXGE
_l675_branch lane-ge src/lane-ge.txt
_l675_run FIXGE lane-ge
check_rc "LOOP673 (e): a lane without merge.gatedRef merges (exit 0)" 0 "$rc"
[ "$(_l673_lines FIXGE)" = 0 ]; report "LOOP673 (e): no gated ref was pushed or deleted for it" $?
ge_head=$(_l673_merged lane-ge)
awk -v h="$ge_head" '$0 == "push" { if (n == 1 && hit) ok = 1; n = 0; hit = 0; next } { n++ } $2 == h && $3 == "refs/heads/lane-ge" { hit = 1 }
    END { if (n == 1 && hit) ok = 1; exit !ok }' "$l673_log"
report "LOOP673 (e): ...its push carried the branch ref alone" $?

# (f) a stale gated ref for the card (a lane re-gated after exit 14, 18 or a rebuild), not an ancestor of the new head,
# is overwritten in the same push, and deleted after the merge
_l673_row_stale() { # _l673_row_stale <card> <branch>
    local c="$1" b="$2" stale head
    _l675_start "$c"
    _l675_branch "$b" "src/$b.txt"
    stale=$(git -C "$work" commit-tree "$(git -C "$work" rev-parse 'HEAD^{tree}')" -m "an older gated head" </dev/null)
    git -C "$work" push -q origin "+$stale:refs/maxine-agents/gated/$c"
    _l675_run "$c" "$b" "$l673_on"
    check_rc "LOOP673 (f): a lane whose card has a stale gated ref merges (exit 0)" 0 "$rc"
    head=$(_l673_merged "$b")
    [ -n "$head" ] && _l673_one_push "$b" "$c" "$head"; report "LOOP673 (f): ...the ref moved to the gated head in the branch's push" $?
    [ -z "$(_l673_gated "$c")" ]; report "LOOP673 (f): ...and is gone after the merge" $?
}
_l673_row_stale FIXGF lane-gf

# (g) the ref moved off the merged head before the delete: the leased delete is refused, says so, and leaves it
_l675_start FIXGG
_l675_branch lane-gg src/lane-gg.txt
gg_other=$(git -C "$origin" rev-parse refs/heads/main)
printf '#!/bin/bash\ngit -C "%s" update-ref refs/maxine-agents/gated/FIXGG "%s"\n' "$origin" "$gg_other" > "$gh_state/on-merge"
chmod +x "$gh_state/on-merge"
_l675_run FIXGG lane-gg "$l673_on"
rm -f "$gh_state/on-merge"
check_rc "LOOP673 (g): a lane whose gated ref moved during the merge still merges (exit 0)" 0 "$rc"
check_contains "LOOP673 (g): ...the refused delete prints a warning" "could not delete refs/maxine-agents/gated/FIXGG" "$out"
[ "$(_l673_gated FIXGG)" = "$gg_other" ]; report "LOOP673 (g): ...and the moved ref is left where it is" $?

# mutant: the gated refspec without its +, so a stale ref refuses the whole atomic push; row (f) must go red
l673_mut="$tmp/l673-mut"
rm -rf "${l673_mut:?}"
cp -R "$_mq_pp_copy" "$l673_mut"
sed 's/"+\$mq_head:refs\/maxine-agents\/gated\//"$mq_head:refs\/maxine-agents\/gated\//' "$_mq_pp_copy/scripts/merge-queue.sh" > "$l673_mut/scripts/merge-queue.sh"
chmod +x "$l673_mut/scripts/merge-queue.sh"
! cmp -s "$_mq_pp_copy/scripts/merge-queue.sh" "$l673_mut/scripts/merge-queue.sh"; report "LOOP673 mutant: the sed drops the + from the gated refspec" $?
( fail=0; mq="$l673_mut/scripts/merge-queue.sh"; _l673_row_stale FIXGM lane-gm >/dev/null 2>&1; [ "$fail" -eq 0 ] ); l673_r=$?
[ "$l673_r" -ne 0 ]; report "LOOP673 mutant: without the +, row (f) goes red" $?
rm -f "$origin/hooks/pre-receive"

# =============================================================================
# 20. LOOP672: building on a lane waiting on CI, the queue takes the first queued lane whose files (widened by the quoted
# includes of its C sources) do not overlap that lane's; all overlapping, or no lane to build on: the head. Two mutants.
# =============================================================================
_l672_lane() { # _l672_lane <branch> <file> <body>: one commit off main adding <file> with <body>
    git -C "$work" checkout -q -b "$1" main
    mkdir -p "$work/$(dirname "$2")"; printf '%s\n' "$3" > "$work/$2"; git -C "$work" add -- "$2"; git -C "$work" commit -q -m "$1"
    git -C "$work" checkout -q main
}
_l672_queued() { cut -f1 "$mq_qf" | tr '\n' ' '; }
_l672_row() { # _l672_row <tag> <a-includes-shared> <b-includes-shared> <expected-built-on-k> [VAR=value]: k (shared.h) waits; A then B queue
    local t="$1" k="FIXQK$1" a="FIXQA$1" b="FIXQB$1" kh ah bh
    _l675_start "$k" "$a" "$b"
    mkdir -p "$work/src"; printf '#define SHARED 0\n' > "$work/src/shared.h"; git -C "$work" add src/shared.h; git -C "$work" commit -q -m "shared.h"
    git -C "$work" push -q origin main; git -C "$work" fetch -q origin main
    _l672_lane "lane-qk$t" src/shared.h '#define SHARED 1'
    _l672_lane "lane-qa$t" src/a.c "$([ "$2" = 1 ] && printf '#include "shared.h"\n')int a;"
    _l672_lane "lane-qb$t" src/b.c "$([ "$3" = 1 ] && printf '#include "shared.h"\n')int b;"
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    _l675_run "$k" "lane-qk$t"
    kh=$(_l675_remote "lane-qk$t")
    run_mq add "$a" "lane-qa$t" >/dev/null
    _l675_run "$b" "lane-qb$t" ${5:+"$5"}
    ah=$(_l675_remote "lane-qa$t"); bh=$(_l675_remote "lane-qb$t")
    case "$4" in
        (b) [ -n "$bh" ] && _l675_has "$kh" "$bh" && [ -z "$ah" ] && [ "$(_l672_queued)" = "$a " ] && case "$(cd "$work" && "$lane" get "$a")" in *'"state":"queued"'*) true ;; (*) false ;; esac && case "$out" in *"$b taken ahead of $a"*) true ;; (*) false ;; esac ;;
        (a) [ -n "$ah" ] && _l675_has "$kh" "$ah" && [ -z "$bh" ] && [ "$(_l672_queued)" = "$b " ] && case "$out" in *"taken ahead of"*) false ;; (*) true ;; esac ;;
    esac
}
_l672_row_none() { # no lane waits on CI: the head is taken whatever the others overlap
    local t="$1" a="FIXQA$1" b="FIXQB$1"
    _l675_start "$a" "$b"
    _l672_lane "lane-qa$t" src/a.c 'int a;'
    _l672_lane "lane-qb$t" src/b.c 'int b;'
    run_mq add "$a" "lane-qa$t" >/dev/null
    _l675_run "$b" "lane-qb$t"
    case "$out" in *"merged $a "*) [ "$(_l672_queued)" = "$b " ] ;; (*) false ;; esac
}
_l672_row 1 1 0 b; report "LOOP672 (a): k waits on CI with shared.h; A (includes it) then B (does not): B is built on k, A stays queued" $?
check_rc "LOOP672 (a): ...and B parks on k (exit 17)" 17 "$rc"
_l672_row 2 1 1 a; report "LOOP672 (b): B overlaps through the include as well: the head (A) is taken, nothing is said" $?
_l672_row_none 3; report "LOOP672 (c): no lane waits on CI: the head is taken" $?
# an unreadable source (over 1 MiB): the fallback line is printed and the plain file sets decide
_l675_start FIXQKF FIXQAF FIXQBF
mkdir -p "$work/src"; printf '#define SHARED 0\n' > "$work/src/shared.h"; git -C "$work" add src/shared.h; git -C "$work" commit -q -m "shared.h"
git -C "$work" push -q origin main; git -C "$work" fetch -q origin main
_l672_lane lane-qkf src/shared.h '#define SHARED 1'
_l672_lane lane-qaf src/a.c "$(printf '#include "shared.h"\n'; head -c 1100000 /dev/zero | tr '\0' 'x')"
_l672_lane lane-qbf src/b.c 'int b;'
printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
_l675_run FIXQKF lane-qkf
run_mq add FIXQAF lane-qaf >/dev/null
_l675_run FIXQBF lane-qbf
check_contains "LOOP672 (d): an include graph that cannot be read says so" "FIXQAF: include graph unreadable (src/a.c is over 1 MiB) -- comparing plain file sets" "$out"
[ -n "$(_l675_remote lane-qaf)" ] && [ -z "$(_l675_remote lane-qbf)" ]; report "LOOP672 (d): ...and the plain file sets decide (A, disjoint from k's file, is taken)" $?

# a re-added lane that already waits on CI is never taken ahead (it would be rebuilt, gated and pushed again)
_l672_row_wait() {
    local t="$1" j="FIXQJ$1" l="FIXQL$1" n="FIXQN$1"
    _l675_start "$j" "$l" "$n"
    _l675_branch "lane-qj$t" "src/lane-qj$t.txt"
    _l675_branch "lane-ql$t" "src/lane-ql$t.txt"
    _l672_lane "lane-qn$t" "src/lane-qj$t.txt" 'overlaps j'
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    _l675_run "$j" "lane-qj$t"
    _l675_run "$l" "lane-ql$t"
    run_mq add "$n" "lane-qn$t" >/dev/null; run_mq add "$l" "lane-ql$t" >/dev/null; run_mq add "$j" "lane-qj$t" >/dev/null
    out=$(cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files "$mq" process-one 2>&1); rc=$?
    case "$out" in *"$l taken ahead"*) false ;; (*) [ "$(_l672_queued)" = "$l $j " ] ;; esac
}
_l672_row_wait 6; report "LOOP672 (e): a re-added lane already waiting on CI is not taken ahead; the popped head is processed" $?

# the include path is cleaned up before the lookup: "../shared.h" from src/sub/ is src/shared.h
_l672_row_dd() {
    local t="$1" k="FIXQK$1" a="FIXQA$1" b="FIXQB$1" kh bh
    _l675_start "$k" "$a" "$b"
    mkdir -p "$work/src"; printf '#define SHARED 0\n' > "$work/src/shared.h"; git -C "$work" add src/shared.h; git -C "$work" commit -q -m "shared.h"
    git -C "$work" push -q origin main; git -C "$work" fetch -q origin main
    _l672_lane "lane-qk$t" src/shared.h '#define SHARED 1'
    _l672_lane "lane-qa$t" src/sub/a.c '#include "../shared.h"'
    _l672_lane "lane-qb$t" src/b.c 'int b;'
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    _l675_run "$k" "lane-qk$t"; kh=$(_l675_remote "lane-qk$t")
    run_mq add "$a" "lane-qa$t" >/dev/null
    _l675_run "$b" "lane-qb$t"; bh=$(_l675_remote "lane-qb$t")
    [ -n "$bh" ] && _l675_has "$kh" "$bh" && [ -z "$(_l675_remote "lane-qa$t")" ] && case "$out" in *"$b taken ahead of $a"*) true ;; (*) false ;; esac
}
_l672_row_dd 7; report "LOOP672 (f): an include that climbs a directory (../shared.h) counts as the file it names" $?
# the lane taken ahead uses its own push remote: B's pushRemote starts with '-', so B is held, never pushed to A's remote
_l672_row_push() {
    local t="$1" k="FIXQK$1" a="FIXQA$1" b="FIXQB$1"
    _l675_start "$k" "$a" "$b"
    _l672_lane "lane-qk$t" src/shared.txt 'k'
    _l672_lane "lane-qa$t" src/shared.txt 'a'
    _l672_lane "lane-qb$t" src/b.txt 'b'
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    _l675_run "$k" "lane-qk$t"
    run_mq add "$a" "lane-qa$t" >/dev/null; run_mq add "$b" "lane-qb$t" >/dev/null   # before the bad remote, which add refuses
    git -C "$work" remote rename origin upstream >/dev/null 2>&1
    git -C "$work" config "branch.lane-qb$t.pushRemote" "-oops"
    _l675_pop
    git -C "$work" config --unset "branch.lane-qb$t.pushRemote"
    git -C "$work" remote rename upstream origin >/dev/null 2>&1
    [ "$rc" -eq 14 ] && case "$out" in *"$b taken ahead of $a"*"push remote starts with '-'"*) true ;; (*) false ;; esac
}
_l672_row_push 8; report "LOOP672 (g): a lane taken ahead is held on its own push remote (-oops), not pushed to the head's" $?
# add itself refuses such a push remote: the queue and the lane's journal stay as they were
_l672_row_push_add() {
    local t="$1" a="FIXQA$1" b="FIXQB$1" was
    _l675_start "$a" "$b"
    _l675_branch "lane-qa$t" "src/lane-qa$t.txt"
    _l675_branch "lane-qb$t" "src/lane-qb$t.txt"
    run_mq add "$a" "lane-qa$t" >/dev/null
    (cd "$work" && "$lane" set "$b" state=rework "branch=lane-qb$t") >/dev/null 2>&1
    was=$(cd "$work" && "$lane" get "$b")
    git -C "$work" remote rename origin upstream >/dev/null 2>&1
    git -C "$work" config "branch.lane-qb$t.pushRemote" "-oops"
    out=$(run_mq add "$b" "lane-qb$t"); rc=$?
    git -C "$work" config --unset "branch.lane-qb$t.pushRemote"
    git -C "$work" remote rename upstream origin >/dev/null 2>&1
    [ -n "$was" ] && [ "$(cd "$work" && "$lane" get "$b")" = "$was" ] && [ "$(_l672_queued)" = "$a " ]
}
_l672_row_push_add 13; report "LOOP704 (q): add refuses a push remote that starts with '-': nothing is queued, the lane's journal is unchanged [mutant: add-holds]" $?
check_rc "LOOP704 (q): ...with exit 14" 14 "$rc"
check_contains "LOOP704 (q): ...saying that the card was not added [mutant: add-says-held]" "the lane's push remote starts with '-' -- FIXQB13 was NOT added" "$out"
# a candidate whose file list is too long to compare within the budget keeps the head
_l672_row_budget() {
    local t="$1" k="FIXQK$1" a="FIXQA$1" b="FIXQB$1" i
    _l675_start "$k" "$a" "$b"
    git -C "$work" checkout -q -b "lane-qk$t" main
    mkdir -p "$work/big$t"; i=0; while [ "$i" -lt 101 ]; do printf 'k\n' > "$work/big$t/k$i.txt"; i=$((i + 1)); done
    printf 'k\n' > "$work/src/shared.txt"; git -C "$work" add -A "big$t" src/shared.txt; git -C "$work" commit -q -m "k"; git -C "$work" checkout -q main
    git -C "$work" checkout -q -b "lane-qb$t" main
    mkdir -p "$work/bigb$t"; i=0; while [ "$i" -lt 50 ]; do printf 'b\n' > "$work/bigb$t/b$i.txt"; i=$((i + 1)); done
    git -C "$work" add -A "bigb$t"; git -C "$work" commit -q -m "b"; git -C "$work" checkout -q main
    git -C "$work" checkout -q -b "lane-qa$t" main
    mkdir -p "$work/biga$t"; i=0; while [ "$i" -lt 59 ]; do printf 'a\n' > "$work/biga$t/a$i.txt"; i=$((i + 1)); done
    printf 'a\n' > "$work/src/shared.txt"; git -C "$work" add -A "biga$t" src/shared.txt; git -C "$work" commit -q -m "a"; git -C "$work" checkout -q main
    printf '[{"name":"test-linux","bucket":"pending"}]' > "$gh_state/pr-checks.json"
    _l675_run "$k" "lane-qk$t"
    run_mq add "$a" "lane-qa$t" >/dev/null
    _l675_run "$b" "lane-qb$t"
    case "$out" in *"ordering stopped at $b"*) [ -n "$(_l675_remote "lane-qa$t")" ] && [ -z "$(_l675_remote "lane-qb$t")" ] ;; (*) false ;; esac
}
_l672_row 12 1 0 a MAXINE_AGENTS_MQ_ORDER_SECONDS=0; r=$?
case "$out" in *"ordering stopped at"*"past its deadline -- keeping the head"*) ;; (*) r=1 ;; esac
report "LOOP672 (i): past the ordering deadline the head is kept, and the line says so" $r
_l672_row_budget 9; report "LOOP672 (h): a candidate too long to compare within the budget keeps the head, and says so" $?

_l672_mutant() { # _l672_mutant <name> <sed-expr> <row command...>: the row, run against a mutated copy of the plugin, must go red
    local nm="$1" ex="$2" mu="$tmp/l672-mut-$1" r
    shift 2
    rm -rf "${mu:?}"
    cp -R "$_mq_pp_copy" "$mu"
    sed "$ex" "$_mq_pp_copy/scripts/merge-queue.sh" > "$mu/scripts/merge-queue.sh"
    chmod +x "$mu/scripts/merge-queue.sh"
    ! cmp -s "$_mq_pp_copy/scripts/merge-queue.sh" "$mu/scripts/merge-queue.sh"; report "LOOP672 mutant $nm: the sed changes the script" $?
    ( mq="$mu/scripts/merge-queue.sh"; "$@" ) >/dev/null 2>&1; r=$?
    [ "$r" -ne 0 ]; report "LOOP672 mutant $nm: the row goes red" $?
}
_l672_mutant includes 's/printf .%s\\n. "\$cand" >> "\$2"/printf "%s\\n" "$cand" >> \/dev\/null/' _l672_row 4 1 0 b
_l672_mutant always 's/\[ -z "\$spec_head" \] || _mq_prefer_disjoint  # GUARD:mqprefer/[ -n "$spec_head" ] || { spec_head=$branch_sha; spec_card=-; }; _mq_prefer_disjoint/; s/if \[ -n "\$spec_head" \]; then  # GUARD:mqlane/if :; then/' _l672_row_none 5

# =============================================================================
# 21. LOOP682: the rest of the ordering. One fixture for every row: K waits on CI with src/ord.txt and src/ord.h, A (the
# head) changes src/ord.txt too, B changes a file of its own. K's lane record is written by hand, as an exit 17 leaves it.
# worktree.root names a file, so a run ends (exit 14) right after the ordering, when it creates its worktree. Each row runs a second time
# against a merge-queue.sh with the code it covers changed, and must go red.
# =============================================================================
ord_plugin="$tmp/ord-plugin"
cp -R "$_mq_pp_copy" "$ord_plugin"
printf '#!/bin/bash\n[ -z "${ORD_GADD:-}" ] || { "$ORD_GADD" add FIXRNEW lane-rnew >/dev/null 2>&1; echo "$?" > "$ORD_GRC"; exit 64; }\nexit 0\n' > "$ord_plugin/scripts/merge-gate.sh"
mv "$ord_plugin/scripts/swarm-touchset.sh" "$ord_plugin/scripts/swarm-touchset-real.sh"
printf '#!/bin/bash\n[ -z "${ORD_HOLD:-}" ] || { : > "$ORD_HOLD"; exec sleep 60; }\n[ -z "${ORD_ADD:-}" ] || "$ORD_ADD" add FIXRA lane-ra >/dev/null 2>&1\n[ -z "${ORD_PLAIN:-}" ] || { ! grep -Fxqf "$2" "$3"; exit; }\nexec "$(dirname "$0")/swarm-touchset-real.sh" "$@"\n' > "$ord_plugin/scripts/swarm-touchset.sh"
chmod +x "$ord_plugin/scripts/merge-gate.sh" "$ord_plugin/scripts/swarm-touchset.sh"
ord_mq="$ord_plugin/scripts/merge-queue.sh"
_l675_start FIXRK
mkdir -p "$work/src"; printf 'ord\n' > "$work/src/ord.txt"; printf '#define ORD 0\n' > "$work/src/ord.h"
git -C "$work" add src/ord.txt src/ord.h; git -C "$work" commit -q -m "ordering fixture"
git -C "$work" push -q origin main; git -C "$work" fetch -q origin main
ord_base=$(git -C "$work" rev-parse main)
_ord_commit() { # _ord_commit <parent> <<index lines>: a commit on <parent> with those index entries changed, no checkout
    local ix="$tmp/ord-index" t
    rm -f "$ix"
    GIT_INDEX_FILE="$ix" git -C "$work" read-tree "$1" && GIT_INDEX_FILE="$ix" git -C "$work" update-index --add --index-info \
        && t=$(GIT_INDEX_FILE="$ix" git -C "$work" write-tree) && git -C "$work" commit-tree "$t" -p "$1" -m "ordering lane" </dev/null
}
_ord_blob() { printf '%s\n' "$1" | git -C "$work" hash-object -w --stdin; }
ord_blob=$(_ord_blob changed)
_ord_file() { printf '100644 %s\t%s\n' "$ord_blob" "$1" | _ord_commit "${2:-$ord_base}"; }   # _ord_file <path> [parent]
ord_k=$({ printf '100644 %s\tsrc/ord.txt\n' "$ord_blob"; printf '100644 %s\tsrc/ord.h\n' "$ord_blob"; } | _ord_commit "$ord_base")
ord_old=$(_ord_file src/ord-old.txt)
git -C "$work" branch lane-rk "$ord_k"
git -C "$work" branch lane-ra "$(_ord_file src/ord.txt)"
git -C "$work" branch lane-rb "$(_ord_file src/ord-b.txt)"
_ord_lane() { (cd "$work" && "$lane" set "$@") >/dev/null; }
# written once: every other lane's record is as new or newer, and K is never in the queue
_ord_lane FIXRK state=ci-wait branch=lane-rk "src=$ord_k" "head=$ord_k" "base=$ord_base" pr=42 tier=L
_ord_run() { # _ord_run [VAR=value...] -- <card>:<branch>...: that queue, one process-one; sets out, rc, ord_left
    local e=() q
    while [ "$1" != -- ]; do e[${#e[@]}]="$1"; shift; done
    shift
    for q in "$@"; do printf '%s\t%s\n' "${q%%:*}" "${q#*:}"; done > "$mq_qf"
    out=$(cd "$work" && env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files MAXINE_AGENTS_WORKTREE_ROOT=src/ord.txt \
        MAXINE_AGENTS_MQ_ORDER_SECONDS=300 ${e[@]+"${e[@]}"} "$ord_mq" process-one 2>&1); rc=$?
    ord_left=$(cut -f1 "$mq_qf" | tr '\n' ' ')
}
_ord_took() { # _ord_took <card>: it was taken ahead of the head A, which is back in front of the queue
    case "$out" in (*"$1 taken ahead of FIXRA: its files do not overlap FIXRK's"*) ;; (*) return 1 ;; esac
    case "$ord_left" in ("FIXRA "*) ;; (*) return 1 ;; esac
    case " $ord_left" in (*" $1 "*) return 1 ;; esac
}
_ord_kept() { # the head A was processed and nothing went ahead of it
    [ "$rc" = 14 ] || return 1
    case "$out" in (*"taken ahead of"*) return 1 ;; (*"cannot create the integration worktree"*) ;; (*) return 1 ;; esac
    case " $ord_left" in (*" FIXRA "*) return 1 ;; esac
}
_ord_unpush() { # a run that pushed B: as if it never had, the remote-tracking ref (the next push's lease) included
    git -C "$origin" update-ref -d refs/heads/lane-rb; git -C "$work" update-ref -d refs/remotes/origin/lane-rb
    rm -f "$l675_rev/spec-FIXRB"; _ord_lane FIXRB state=rework src=- head=- base=-
}
_ord_mutant() { # _ord_mutant <name> <sed-expr> <row>: the row, against merge-queue.sh with that change, must go red
    local m="$ord_plugin/scripts/mq-mut-$1.sh" r
    sed "$2" "$ord_plugin/scripts/merge-queue.sh" > "$m"; chmod +x "$m"
    ! cmp -s "$ord_plugin/scripts/merge-queue.sh" "$m"; report "LOOP682 mutant $1: the sed changes the script" $?
    ( ord_mq="$m"; "$3" ) >/dev/null 2>&1; r=$?
    [ "$r" -ne 0 ]; report "LOOP682 mutant $1: $3 goes red" $?
}

# (a) a lane re-added after rework (its tip is no longer the one its record names) is a candidate like any other, and its old
# pushed head is not one to build on, though it is the most recently updated
_ord_row_rework() {
    git -C "$work" branch -f lane-rl "$(_ord_file src/ord-l.txt)"
    _ord_lane FIXRL state=rework branch=lane-rl "src=$ord_old" "head=$ord_old" "base=$ord_base" pr=42
    : > "$mq_qf"
    run_mq add FIXRL lane-rl >/dev/null
    case "$(cd "$work" && "$lane" get FIXRL)" in (*'"state":"queued"'*"\"head\":\"$ord_old\""*) ;; (*) return 2 ;; esac
    _ord_run -- FIXRA:lane-ra FIXRL:lane-rl
    _ord_took FIXRL
}
_ord_row_rework; report "LOOP682 (a): a reworked and re-added lane is taken ahead, built on the lane waiting on CI" $?
# (b) a lane whose recorded source is still its tip is skipped (its record is on an older base, so it is not one to build on)
_ord_row_same() {
    git -C "$work" branch -f lane-rl "$(_ord_file src/ord-l.txt)"
    _ord_lane FIXRL state=queued branch=lane-rl "src=$(git -C "$work" rev-parse lane-rl)" "head=$ord_old" "base=$ord_old" pr=42
    _ord_run -- FIXRA:lane-ra FIXRL:lane-rl
    _ord_kept
}
_ord_row_same; report "LOOP682 (b): a lane whose recorded source is still its tip is not taken ahead" $?
_ord_mutant byhead 's/ src)" != "\$s" \] || continue$/ head)" = "" ] || continue/' _ord_row_rework
_ord_mutant picktip '/# GUARD:mqpicktip$/d' _ord_row_rework
_ord_mutant noskip '/ src)" != "\$s" \] || continue$/d' _ord_row_same

# (c) the window: the head and the next nine queued lanes, never the tenth
_ord_row_window() {
    local n=1 q=""
    while [ "$n" -le 8 ]; do q="$q FIXRW$n:lane-ra"; n=$((n + 1)); done
    # shellcheck disable=SC2086
    _ord_run -- FIXRA:lane-ra $q FIXRB:lane-rb
    _ord_took FIXRB || return 1
    # shellcheck disable=SC2086
    _ord_run -- FIXRA:lane-ra $q FIXRW9:lane-ra FIXRB:lane-rb
    _ord_kept
}
_ord_row_window; report "LOOP682 (c): the ninth queued lane is looked at, the tenth is not" $?
_ord_mutant window 's/head -9 "\$qfile"/head -10 "$qfile"/' _ord_row_window

_ord_chain() { # _ord_chain <P's tip> <P's head> <M's head>: M waits on CI, built on P's head; P is queued again
    git -C "$work" branch -f lane-rp "$1"; git -C "$work" branch -f lane-rm "$3"
    _ord_lane FIXRP state=queued branch=lane-rp "src=$ord_old" "head=$2" "base=$ord_base" pr=42
    _ord_lane FIXRM state=ci-wait branch=lane-rm "src=$3" "head=$3" "base=$ord_base" pr=42
    printf 'FIXRP\t%s\nFIXRM\t%s\n' "$2" "$3" > "$l675_rev/spec-FIXRM"
}
_ord_unchain() { _ord_lane FIXRM state=rework; _ord_lane FIXRP state=rework; rm -f "$l675_rev/spec-FIXRM"; }

# (d) a lane in the chain being built on is never a candidate: M waits on CI on P's head and takes P's file back out, so the
# two do not overlap, and P's branch was moved to that pushed head, so the skip in (b) does not cover it
_ord_row_chain() {
    local p m
    p=$(_ord_file src/ord-p.txt)
    m=$({ printf '0 0000000000000000000000000000000000000000\tsrc/ord-p.txt\n'; printf '100644 %s\tsrc/ord.txt\n' "$ord_blob"; } | _ord_commit "$p")
    _ord_chain "$p" "$p" "$m"
    _ord_run MAXINE_AGENTS_MERGE_SPECULATIONDEPTH=2 -- FIXRA:lane-ra FIXRP:lane-rp
    _ord_unchain
    _ord_kept
}
_ord_row_chain; report "LOOP682 (d): a lane in the chain being built on is not taken ahead" $?
_ord_mutant chain '/^        if \[ "\$c" = "\$spec_card" \] ||/d' _ord_row_chain
_ord_mutant tiphead '/# GUARD:mqtiphead$/s/ || \[ "\$t" = .* \] # GUARD/ # GUARD/' _ord_row_chain

# (e) over 2000 changed files: the include (of K's src/ord.h) is not followed, the plain file sets decide, one line says so.
# ORD_PLAIN: the comparison stub matches whole lines with one grep, since the real one takes seconds on 2000 files
ord_big=$({ printf '100644 %s\tsrc/ord-big.c\n' "$(_ord_blob '#include "ord.h"')"
    awk -v b="$ord_blob" 'BEGIN { for (i = 1; i <= 2000; i++) printf "100644 %s\tord-big/%d\n", b, i }'; } | _ord_commit "$ord_base")
git -C "$work" branch lane-rg "$ord_big"
_ord_row_big() {
    _ord_run ORD_PLAIN=1 -- FIXRA:lane-ra FIXRG:lane-rg
    case "$out" in (*"FIXRG: include graph unreadable (2001 changed files) -- comparing plain file sets"*) _ord_took FIXRG ;; (*) false ;; esac
}
_ord_row_big; report "LOOP682 (e): a lane of over 2000 files is compared by its plain file set, and a line says so" $?
_ord_mutant big 's/\[ "\$n" -gt 2000 \]/[ "$n" -gt 999999 ]/' _ord_row_big

# (f) a lane whose changed files cannot be listed (no merge base with the default branch) counts as overlapping; the next is looked at
git -C "$work" branch lane-ro "$(git -C "$work" commit-tree "$ord_base^{tree}" -m orphan </dev/null)"
_ord_row_unlisted() {
    _ord_run -- FIXRA:lane-ra FIXRO:lane-ro FIXRB:lane-rb
    case "$out" in (*"FIXRO: include graph unreadable (its changed files cannot be listed) -- treated as overlapping"*) _ord_took FIXRB ;; (*) false ;; esac
}
_ord_row_unlisted; report "LOOP682 (f): a lane whose changed files cannot be listed is passed over, the next one taken" $?
_ord_mutant unlisted '/-- treated as overlapping"$/{n;s/return 1/return 0/;}' _ord_row_unlisted

# (g) a rename counts as both names: a lane that moves src/ord.txt away overlaps K, which changes it
git -C "$work" branch lane-rr "$({ printf '0 0000000000000000000000000000000000000000\tsrc/ord.txt\n'
    printf '100644 %s\tsrc/ord-moved.txt\n' "$(git -C "$work" rev-parse "$ord_base:src/ord.txt")"; } | _ord_commit "$ord_base")"
_ord_row_rename() { _ord_run -- FIXRA:lane-ra FIXRR:lane-rr; _ord_kept; }
_ord_row_rename; report "LOOP682 (g): a lane that renames a file K changes overlaps it" $?
_ord_mutant rename 's/diff --no-renames --name-only "\$base_tip/diff -M --name-only "$base_tip/' _ord_row_rename

# (h) the lane taken ahead is pushed to its own push remote, not to the head's
git init -q --bare "$tmp/ord-fork.git"
_ord_row_push() {
    local f u
    git -C "$work" remote rename origin upstream >/dev/null 2>&1
    git -C "$work" remote add fork "$tmp/ord-fork.git"; git -C "$work" config checkout.defaultRemote upstream
    git -C "$work" config branch.lane-rb.pushRemote fork
    _ord_run MAXINE_AGENTS_WORKTREE_ROOT=.claude/worktrees -- FIXRA:lane-ra FIXRB:lane-rb
    f=$(git -C "$tmp/ord-fork.git" rev-parse --verify -q refs/heads/lane-rb); u=$(_l675_remote lane-rb)
    git -C "$work" config --unset checkout.defaultRemote; git -C "$work" config --unset branch.lane-rb.pushRemote
    git -C "$work" remote remove fork; git -C "$work" remote rename upstream origin >/dev/null 2>&1
    git -C "$tmp/ord-fork.git" update-ref -d refs/heads/lane-rb
    _ord_unpush
    [ "$rc" = 17 ] && _ord_took FIXRB && [ -n "$f" ] && _l675_has "$ord_k" "$f" && [ -z "$u" ]
}
_ord_row_push; report "LOOP682 (h): a lane taken ahead goes to its own push remote" $?
_ord_mutant push '/^    wt="\$root\/\$wt_root\/mq-\$card"; gh_cwd="\$wt"$/{n;d;}' _ord_row_push

# (i) a TERM while the lanes are compared leaves no scratch folder and no lock
_ord_row_term() {
    local t="$tmp/ord-tmp" p n=0 r
    rm -rf "${t:?}"; mkdir -p "$t"
    printf 'FIXRA\tlane-ra\nFIXRB\tlane-rb\n' > "$mq_qf"
    ( cd "$work" || exit 1
      exec env FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" KANBAN_SOURCE=files TMPDIR="$t" ORD_HOLD="$t/held" \
          perl -e 'setpgrp(0, 0); exec @ARGV' "$ord_mq" process-one ) >/dev/null 2>&1 &
    p=$!
    while [ ! -e "$t/held" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
    ls -d "$t"/mq-wset.* >/dev/null 2>&1 || { kill -KILL -- "-$p" 2>/dev/null; rm -rf "${l675_rev:?}/merge.lock"; return 2; }
    kill -TERM -- "-$p" 2>/dev/null
    wait "$p" 2>/dev/null; r=$?
    [ "$r" = 143 ] && [ -z "$(ls -d "$t"/mq-wset.* 2>/dev/null)" ] && [ ! -e "$l675_rev/merge.lock" ]
}
_ord_row_term; report "LOOP682 (i): a TERM while the lanes are compared leaves no mq-wset folder and no lock" $?
_ord_mutant term '/^    trap .*_mq_rm_wt.* EXIT$/s/\[ -z "\$mq_sd" \] || rm -rf "\$mq_sd"; //' _ord_row_term

# (j) LOOP676: the rewrite that puts the head back shares the queue file's lock: an add that lands between its read and
# its rename (a PATH shim for `mv` starts it there; its `sleep` shim says that it waits) is still queued afterwards
mkdir -p "$tmp/ord-mv" "$tmp/ord-sleep"
cat > "$tmp/ord-mv/mv" <<'EOF'
#!/bin/bash
for q_to in "$@"; do :; done
case "$q_to" in
    (*/merge-queue.txt)
        if ! mkdir "${Q_MARK:?}" 2>/dev/null && mkdir "$Q_MARK/swap" 2>/dev/null; then
            ( PATH="${Q_SLEEP:?}:$PATH"; "${Q_MQ:?}" add FIXRNEW lane-rnew > "$Q_MARK/out" 2>&1; echo "$?" > "$Q_MARK/rc" ) </dev/null >/dev/null 2>&1 &
            n=0
            while [ ! -s "$Q_MARK/rc" ] && [ ! -e "$Q_MARK/waits" ] && [ "$n" -lt 600 ]; do /bin/sleep 0.05; n=$((n + 1)); done
        fi ;;
esac
exec /bin/mv "$@"
EOF
printf '#!/bin/bash\n: > "${Q_MARK:?}/waits"\nexec /bin/sleep "$@"\n' > "$tmp/ord-sleep/sleep"
chmod +x "$tmp/ord-mv/mv" "$tmp/ord-sleep/sleep"
_ord_row_swaplock() {
    local m="$tmp/ord-mark" n=0
    rm -rf "${m:?}"
    _ord_run Q_MARK="$m" Q_MQ="$ord_mq" Q_SLEEP="$tmp/ord-sleep" PATH="$tmp/ord-mv:$gh_bin:$PATH" -- FIXRA:lane-ra FIXRB:lane-rb
    while [ ! -s "$m/rc" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
    _ord_took FIXRB && [ "$(cat "$m/rc" 2>/dev/null)" = 0 ] && [ "$(cut -f1 "$mq_qf" | tr '\n' ' ')" = "FIXRA FIXRNEW " ]
}
_ord_row_swaplock; report "LOOP682 (j): a lane added while the head is put back is still queued" $?
_ord_mutant swaplock '/# GUARD:mqlockswap$/d' _ord_row_swaplock

# (k) at depth 2 nothing is built on a chain that holds a reworked lane's old head: M waits on P's old head, P was reworked
# since, so B is built on K alone
_ord_row_oldchain() {
    _ord_chain "$(_ord_file src/ord-p.txt)" "$ord_old" "$(_ord_file src/ord-m.txt "$ord_old")"
    _ord_run MAXINE_AGENTS_MERGE_SPECULATIONDEPTH=2 MAXINE_AGENTS_WORKTREE_ROOT=.claude/worktrees -- FIXRB:lane-rb
    _ord_unchain; _ord_unpush
    case "$out" in (*"is built on FIXRK, not merged yet"*) [ "$rc" = 17 ] ;; (*) false ;; esac
}
_ord_row_oldchain; report "LOOP682 (k): at depth 2 nothing is built on a chain holding a reworked lane's old head" $?
_ord_mutant waittip '/# GUARD:mqwaittip$/d' _ord_row_oldchain

# (l) LOOP676: the queue file's lock is free again after the swap: an add from inside the gate of the lane taken ahead goes in
_ord_row_gateadd() {
    rm -f "$tmp/ord-grc"
    _ord_run ORD_GADD="$ord_mq" ORD_GRC="$tmp/ord-grc" MAXINE_AGENTS_WORKTREE_ROOT=.claude/worktrees -- FIXRA:lane-ra FIXRB:lane-rb
    _ord_took FIXRB && [ "$(cat "$tmp/ord-grc" 2>/dev/null)" = 0 ] && [ "$ord_left" = "FIXRA FIXRNEW " ]
}
_ord_row_gateadd; report "LOOP682 (l): an add while the gate of a lane taken ahead runs goes in at once" $?
_ord_mutant swapunlock '/# GUARD:mqunlockswap$/d' _ord_row_gateadd

# (m) the head added again while the lanes are compared is put back once, not twice
_ord_row_once() { _ord_run ORD_ADD="$ord_mq" -- FIXRA:lane-ra FIXRB:lane-rb; _ord_took FIXRB && [ "$ord_left" = "FIXRA " ]; }
_ord_row_once; report "LOOP682 (m): a head added again during the ordering is in the queue once" $?
_ord_mutant once 's/ && \$1 != h//' _ord_row_once

if [ "$fail" -eq 0 ]; then
    echo "check-merge-queue-spec: ok (all checks passed)"
    exit 0
fi
echo "check-merge-queue-spec: $fail check(s) failed" >&2
exit 1
