#!/bin/bash
# tests/check-file-friction.sh -- selftest for plugins/maxine-agents/scripts/
# file-friction.sh (LOOP5, ported from the upstream repository's
# scripts/check-file-friction.sh).
#
# file-friction.sh is a THIN wrapper over file-card.sh (already exhaustively
# tested by tests/check-file-card.sh -- mint/claim/collision/dedup mechanics
# are NOT re-tested here). This self-test covers file-friction.sh's OWN
# behavior: card templating (kind/epic/requires/model defaults), correctly
# parsing the minted id out of file-card.sh's output, appending the
# intervention-log entry (Act 2) ONLY when the card filing (Act 1) actually
# succeeded, defaulting `--kind` to "other" when omitted, and (LOOP5, new)
# the --scope repo|plugin-candidate portability litmus: files-mode
# front-matter recording, issues-mode candidate:plugin labeling (via the
# fake gh shim), and the interventions-log scope field's omit-when-absent
# contract.
#
# Pure bash + git -- no network, no external deps beyond the real scripts
# and the fake gh shim. NEVER touches the real .claude/.interventions.jsonl
# (INTERVENTIONS_LOG override) or real kanban state (throwaway bare origin +
# work clone / fake gh state dir). bash-3.2-safe: no associative arrays, no
# mapfile, no process substitution, no ${var^^}.
set -u
export KANBAN_SOURCE=files   # pin files-mode for the files-mode section (no gh stub needed)

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
file_friction="$plugin_root/scripts/file-friction.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

[ -x "$file_friction" ] || { echo "check-file-friction: FAIL -- $file_friction missing or not executable" >&2; exit 1; }

export CLAUDE_PLUGIN_ROOT="$plugin_root"

scratch=$(mktemp -d -t check-file-friction-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT
fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

validate_json() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys
[json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$1" 2>/dev/null
    elif command -v jq >/dev/null 2>&1; then
        jq -e . "$1" >/dev/null 2>&1
    else
        return 0
    fi
}

# =============================================================================
# FILES-MODE fixture: throwaway bare origin + work clone.
# =============================================================================
origin="$scratch/origin.git"
work="$scratch/work"
git init -q --bare "$origin"
git clone -q "$origin" "$work" 2>/dev/null
git -C "$work" config user.email t@t
git -C "$work" config user.name t
git -C "$work" config commit.gpgsign false

mkdir -p "$work/kanban/backlog" "$work/kanban/done" "$work/kanban/in-progress" "$work/kanban/review"
mkdir -p "$work/.claude"; printf '{}' > "$work/.claude/maxine-agents.json"
echo base > "$work/base.txt"
git -C "$work" add -- base.txt "kanban/" .claude/maxine-agents.json
git -C "$work" commit -qm base
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin
git -C "$work" branch --set-upstream-to=origin/main main >/dev/null 2>&1 || true

interventions_log="$scratch/interventions.jsonl"

# -- Test 1: basic filing -- exits 0, Act 1 + Act 2 both land, --scope
#    defaults to "repo" (no candidate marking anywhere). -------------------
out1=$( (cd "$work" && INTERVENTIONS_LOG="$interventions_log" \
    "$file_friction" --desc "Owner had to correct a wrong assumption about the gate tier" --kind owner-correction 2>&1) )
rc1=$?

[ "$rc1" -eq 0 ] && report "basic filing exits 0" 0 || report "basic filing failed (exit $rc1): $out1" 1

card1=$(printf '%s' "$out1" | grep -oE 'FIX[0-9]+' | head -1)
[ -n "$card1" ] && report "minted an id ($card1)" 0 || report "no FIX<N> id found in output: $out1" 1

printf '%s' "$out1" | grep -qi "logged intervention" && report "output reports the intervention was logged" 0 \
    || report "output did not mention logging the intervention: $out1" 1

if [ -n "$card1" ] && git -C "$work" ls-tree -r --name-only origin/main -- kanban/backlog/ 2>/dev/null \
        | grep -q "^kanban/backlog/${card1}-"; then
    report "Act 1: card staged to origin/main" 0
else
    report "Act 1: no ${card1:-<unknown>}-*.md found on origin/main" 1
fi

staged1_rel=$(git -C "$work" ls-tree -r --name-only HEAD -- kanban/backlog/ 2>/dev/null | grep "^kanban/backlog/${card1}-" | head -1)
staged1=$(git -C "$work" show "HEAD:${staged1_rel}" 2>/dev/null)
printf '%s' "$staged1" | grep -qx "epic: inner-loop-optimization" && report "card defaults epic: inner-loop-optimization" 0 \
    || report "card did not default epic to inner-loop-optimization: $staged1" 1
printf '%s' "$staged1" | grep -qx "model: sonnet" && report "card defaults model: sonnet" 0 \
    || report "card did not default model to sonnet: $staged1" 1
printf '%s' "$staged1" | grep -qxF "requires: []" && report "card defaults requires: []" 0 \
    || report "card did not default requires to []: $staged1" 1
printf '%s' "$staged1" | grep -qi "owner-correction" && report "card body records the intervention kind (owner-correction)" 0 \
    || report "card body missing the intervention kind: $staged1" 1
if printf '%s' "$staged1" | grep -q '^scope:'; then
    report "--scope repo (default) does NOT add a scope: front-matter line" 1
else
    report "--scope repo (default) does NOT add a scope: front-matter line" 0
fi

# Act 2: exactly one line, valid JSON, carded:true, kind + card match, no scope field.
if [ -f "$interventions_log" ]; then
    lines1=$(wc -l < "$interventions_log" | tr -d ' ')
    [ "$lines1" = "1" ] && report "Act 2: exactly one line appended to .interventions.jsonl" 0 \
        || report "Act 2: expected exactly 1 line, got $lines1" 1
    validate_json "$interventions_log" && report "Act 2: log line is valid JSON" 0 \
        || report "Act 2: log line is not valid JSON: $(cat "$interventions_log")" 1
    grep -q '"carded":true' "$interventions_log" && report "Act 2: carded:true recorded" 0 \
        || report "Act 2: carded:true missing: $(cat "$interventions_log")" 1
    grep -q '"kind":"owner-correction"' "$interventions_log" && report "Act 2: kind recorded as owner-correction" 0 \
        || report "Act 2: kind not recorded correctly: $(cat "$interventions_log")" 1
    [ -n "$card1" ] && grep -q "\"card\":\"${card1}\"" "$interventions_log" && report "Act 2: card id matches the minted id ($card1)" 0 \
        || report "Act 2: card id does not match minted id ($card1): $(cat "$interventions_log")" 1
    if grep -q '"scope"' "$interventions_log"; then
        report "Act 2: --scope repo (default) omits the scope field entirely" 1
    else
        report "Act 2: --scope repo (default) omits the scope field entirely" 0
    fi
else
    report "Act 2: .interventions.jsonl was never created" 1
fi

# -- Test 2: --kind omitted defaults to "other" ------------------------------
interventions_log2="$scratch/interventions2.jsonl"
out2=$( (cd "$work" && INTERVENTIONS_LOG="$interventions_log2" \
    "$file_friction" --desc "Unclassified one-off manual step" 2>&1) )
rc2=$?
[ "$rc2" -eq 0 ] && report "kind-omitted filing exits 0" 0 || report "kind-omitted filing failed (exit $rc2): $out2" 1
[ -f "$interventions_log2" ] && grep -q '"kind":"other"' "$interventions_log2" && report "omitted --kind defaults to 'other' in the logged entry" 0 \
    || report "omitted --kind did not default to 'other': $(cat "$interventions_log2" 2>/dev/null)" 1

# -- Test 3: an invalid --kind is rejected BEFORE any card is filed --------
pre3_head=$(git -C "$work" rev-parse HEAD)
out3=$( (cd "$work" && INTERVENTIONS_LOG="$scratch/should-not-exist.jsonl" \
    "$file_friction" --desc "bogus kind" --kind not-a-real-kind 2>&1) )
rc3=$?
[ "$rc3" -ne 0 ] && report "invalid --kind rejected (nonzero exit)" 0 || report "invalid --kind should have been rejected, exited 0: $out3" 1
post3_head=$(git -C "$work" rev-parse HEAD)
[ "$pre3_head" = "$post3_head" ] && report "invalid --kind: no kanban commit landed" 0 \
    || report "invalid --kind: HEAD changed ($pre3_head -> $post3_head) despite rejection" 1
[ ! -f "$scratch/should-not-exist.jsonl" ] && report "invalid --kind: no intervention logged" 0 \
    || report "invalid --kind: an intervention was logged despite the rejection" 1

# -- Test 4: an invalid --scope is also rejected BEFORE any card is filed --
pre4_head=$(git -C "$work" rev-parse HEAD)
out4=$( (cd "$work" && INTERVENTIONS_LOG="$scratch/should-not-exist2.jsonl" \
    "$file_friction" --desc "bogus scope" --scope not-a-real-scope 2>&1) )
rc4=$?
[ "$rc4" -ne 0 ] && report "invalid --scope rejected (nonzero exit)" 0 || report "invalid --scope should have been rejected, exited 0: $out4" 1
post4_head=$(git -C "$work" rev-parse HEAD)
[ "$pre4_head" = "$post4_head" ] && report "invalid --scope: no kanban commit landed" 0 \
    || report "invalid --scope: HEAD changed despite rejection" 1

# -- Test 5: Act 1 failure (file-card.sh cannot mint) -> Act 2 NEVER runs --
# FILE_CARD_MAX_RETRIES=0 forces file-card.sh to fail closed on its very
# first mint attempt (zero retries), with no claim ref ever created.
interventions_log5="$scratch/interventions5.jsonl"
pre5_head=$(git -C "$work" rev-parse HEAD)
out5=$( (cd "$work" && INTERVENTIONS_LOG="$interventions_log5" FILE_CARD_MAX_RETRIES=0 \
    "$file_friction" --desc "this filing should fail before Act 2" --kind manual-surgery 2>&1) )
rc5=$?
[ "$rc5" -ne 0 ] && report "Act 1 failure: file-friction.sh propagates the nonzero exit" 0 \
    || report "Act 1 failure: file-friction.sh should have failed, exited 0: $out5" 1
post5_head=$(git -C "$work" rev-parse HEAD)
[ "$pre5_head" = "$post5_head" ] && report "Act 1 failure: no kanban commit landed" 0 \
    || report "Act 1 failure: HEAD changed ($pre5_head -> $post5_head) despite the failure" 1
[ ! -f "$interventions_log5" ] && report "Act 1 failure: Act 2 never ran -- no .interventions.jsonl entry logged" 0 \
    || report "Act 1 failure: an intervention was logged even though the card was never filed: $(cat "$interventions_log5")" 1

# =============================================================================
# FILES-MODE, LOOP5 NEW: --scope plugin-candidate records scope: in the
# card's front-matter AND in the interventions log (gh absent from PATH
# throughout this section, proving the files-mode path never shells to gh).
# =============================================================================
interventions_log6="$scratch/interventions6.jsonl"
nogh_dir="$scratch/nogh-bin"
mkdir -p "$nogh_dir"
for tool in bash git grep sed cat env printf mktemp find head tail tr paste awk mkdir rm mv cp basename dirname xargs sort wc date; do
    p=$(command -v "$tool" 2>/dev/null) || continue
    ln -sf "$p" "$nogh_dir/$tool"
done
out6=$( (cd "$work" && PATH="$nogh_dir" INTERVENTIONS_LOG="$interventions_log6" \
    "$file_friction" --desc "Generic enough for the shared plugin" --kind post-block-workaround --scope plugin-candidate 2>&1) )
rc6=$?
[ "$rc6" -eq 0 ] && report "files-mode --scope plugin-candidate exits 0 with gh absent from PATH" 0 \
    || report "files-mode --scope plugin-candidate failed (exit $rc6) with gh absent: $out6" 1

card6=$(printf '%s' "$out6" | grep -oE 'FIX[0-9]+' | head -1)
staged6_rel=$(git -C "$work" ls-tree -r --name-only HEAD -- kanban/backlog/ 2>/dev/null | grep "^kanban/backlog/${card6}-" | head -1)
staged6=$(git -C "$work" show "HEAD:${staged6_rel}" 2>/dev/null)
printf '%s' "$staged6" | grep -qx "scope: plugin-candidate" && report "files-mode: card front-matter carries scope: plugin-candidate" 0 \
    || report "files-mode: card front-matter missing scope: plugin-candidate: $staged6" 1
printf '%s' "$staged6" | grep -qi "plugin-candidate" && report "files-mode: card BODY also notes the plugin-candidate scope" 0 \
    || report "files-mode: card body does not mention plugin-candidate: $staged6" 1

[ -f "$interventions_log6" ] && grep -q '"scope":"plugin-candidate"' "$interventions_log6" \
    && report "files-mode: interventions log carries scope:plugin-candidate" 0 \
    || report "files-mode: interventions log missing scope:plugin-candidate: $(cat "$interventions_log6" 2>/dev/null)" 1
validate_json "$interventions_log6" && report "files-mode scope entry is valid JSON" 0 \
    || report "files-mode scope entry invalid JSON" 1

# =============================================================================
# ISSUES MODE (fake gh): --scope plugin-candidate adds the candidate:plugin
# label to the filed Issue; --scope repo (default) does not.
# =============================================================================
iorigin="$scratch/issues-origin.git"
iwork="$scratch/issues-work"
git init -q --bare "$iorigin"
git init -q "$iwork"
git -C "$iwork" config user.email t@t
git -C "$iwork" config user.name t
git -C "$iwork" config commit.gpgsign false
git -C "$iwork" remote add origin "$iorigin"
mkdir -p "$iwork/kanban/backlog" "$iwork/kanban/staged" "$iwork/kanban/in-progress" "$iwork/kanban/review" "$iwork/kanban/done"
mkdir -p "$iwork/.claude"; printf '{}' > "$iwork/.claude/maxine-agents.json"
: > "$iwork/.keep"
git -C "$iwork" add -A
git -C "$iwork" commit -q -m init
git -C "$iwork" push -q -u origin main

gh_bin_dir="$scratch/gh-bin"
gh_state_dir="$scratch/gh-state"
make_fake_gh "$gh_bin_dir" "$gh_state_dir" >/dev/null

# -- candidate scope: the candidate:plugin label is added -------------------
interventions_log7="$scratch/interventions7.jsonl"
out7=$( (cd "$iwork" && FAKE_GH_STATE_DIR="$gh_state_dir" KANBAN_ISSUES_REPO="fake/repo" PATH="$gh_bin_dir:$PATH" \
    INTERVENTIONS_LOG="$interventions_log7" \
    "$file_friction" --desc "Issues-mode candidate scope smoke" --kind owner-correction --scope plugin-candidate --source issues 2>&1) )
rc7=$?
[ "$rc7" -eq 0 ] && report "issues-mode --scope plugin-candidate exits 0" 0 || report "issues-mode --scope plugin-candidate failed (exit $rc7): $out7" 1
printf '%s' "$out7" | grep -q "as a GitHub Issue" && report "issues-mode filing actually landed as a GitHub Issue" 0 \
    || report "issues-mode filing did not report landing as a GitHub Issue: $out7" 1

card7=$(printf '%s' "$out7" | grep -oE 'FIX[0-9]+' | head -1)
if [ -n "$card7" ] && [ -f "$gh_state_dir/issues/1.json" ] && grep -q '"candidate:plugin"' "$gh_state_dir/issues/1.json" 2>/dev/null; then
    report "issues-mode: candidate:plugin label added to the filed Issue" 0
else
    report "issues-mode: candidate:plugin label missing from the filed Issue: $(cat "$gh_state_dir/issues/1.json" 2>/dev/null)" 1
fi
[ -f "$interventions_log7" ] && grep -q '"scope":"plugin-candidate"' "$interventions_log7" \
    && report "issues-mode: interventions log carries scope:plugin-candidate" 0 \
    || report "issues-mode: interventions log missing scope:plugin-candidate: $(cat "$interventions_log7" 2>/dev/null)" 1

# -- repo scope (default): no candidate:plugin label, no scope field -------
interventions_log8="$scratch/interventions8.jsonl"
out8=$( (cd "$iwork" && FAKE_GH_STATE_DIR="$gh_state_dir" KANBAN_ISSUES_REPO="fake/repo" PATH="$gh_bin_dir:$PATH" \
    INTERVENTIONS_LOG="$interventions_log8" \
    "$file_friction" --desc "Issues-mode default (repo) scope" --kind other --source issues 2>&1) )
rc8=$?
[ "$rc8" -eq 0 ] && report "issues-mode --scope repo (default) exits 0" 0 || report "issues-mode default-scope filing failed (exit $rc8): $out8" 1
card8=$(printf '%s' "$out8" | grep -oE 'FIX[0-9]+' | head -1)
if [ -n "$card8" ] && [ -f "$gh_state_dir/issues/2.json" ] && ! grep -q '"candidate:plugin"' "$gh_state_dir/issues/2.json" 2>/dev/null; then
    report "issues-mode: --scope repo (default) does NOT add the candidate:plugin label" 0
else
    report "issues-mode: --scope repo (default) unexpectedly carries candidate:plugin: $(cat "$gh_state_dir/issues/2.json" 2>/dev/null)" 1
fi
if [ -f "$interventions_log8" ] && grep -q '"scope"' "$interventions_log8"; then
    report "issues-mode: --scope repo (default) omits the scope field in the interventions log" 1
else
    report "issues-mode: --scope repo (default) omits the scope field in the interventions log" 0
fi

# -- LOOP15 E2E run-8 regression: --repo-root routes the interventions row --
# to the TARGET repo's ledger, not the caller's cwd repo (an upstream issue
# class: cross-repo filings logged into whatever repo the process sat in).
target_repo="$scratch/xrepo-target"
mkdir -p "$target_repo"
out9=$( (cd "$iwork" && FAKE_GH_STATE_DIR="$gh_state_dir" KANBAN_ISSUES_REPO="fake/repo" PATH="$gh_bin_dir:$PATH" \
    "$file_friction" --desc "cross-repo sink routing" --kind other --source issues \
    --repo-root "$target_repo" 2>&1) )
rc9=$?
[ "$rc9" -eq 0 ] && report "--repo-root filing exits 0" 0 || report "--repo-root filing failed (exit $rc9): $out9" 1
if [ -f "$target_repo/.claude/.interventions.jsonl" ] && grep -q "cross-repo sink routing" "$target_repo/.claude/.interventions.jsonl"; then
    report "--repo-root: interventions row lands in the TARGET repo's ledger" 0
else
    report "--repo-root: interventions row lands in the TARGET repo's ledger (missing)" 1
fi
if grep -q "cross-repo sink routing" "$iwork/.claude/.interventions.jsonl" 2>/dev/null; then
    report "--repo-root: caller repo's ledger NOT polluted" 1
else
    report "--repo-root: caller repo's ledger NOT polluted" 0
fi

if [ "$fail" -eq 0 ]; then
    echo "check-file-friction: ok"
else
    echo "check-file-friction: $fail check(s) FAILED" >&2
    exit 1
fi
