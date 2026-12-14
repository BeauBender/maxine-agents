#!/bin/bash
# tests/check-kanban-sh.sh -- selftest for the kanban state-transition CLI
# (plugins/maxine-agents/scripts/kanban.sh, LOOP4): stage/stage-batch/move/
# gate-clear/gate-status/show, run as the REAL script (a subprocess), in
# BOTH --source=files and --source=issues (issues mode via tests/lib/
# fixture-repo.sh's fake-gh shim).
#
#   - stage/move/gate-clear/gate-status/show in both source modes, asserting
#     the mutation actually landed (files mode: read the moved file back;
#     issues mode: read the fake-gh state dir's issue JSON / issues_body_only
#     through kanban.sh's own `show`).
#   - KANBAN_DUAL_WRITE=1's best-effort Issues mirror in files mode: a gh
#     call happens when set, none when unset -- asserted via calls.log.
#   - stage-batch: multiple card paths + a docs/plans/ anchor land in ONE
#     path-scoped commit (files mode), refuses an out-of-scope/missing path,
#     and leaves unrelated dirty files untouched.
#   - the "gh mutation failed -> non-zero exit, loud stderr" contract in
#     issues mode (move against an id with no mirror Issue yet).
#
# gate-clear's ref push is the SHARED gate-open signal in EITHER source mode
# (docs/kanban-schema.md), so it always needs a real git `origin` regardless
# of --source -- this file's issues-mode fixture therefore still carries a
# real bare-origin + working-clone, alongside the fake-gh shim.
#
# _kanban_git_tb (kanban-lib.sh's git-remote helper) never passes `-C`, so
# every invocation below that touches git state runs inside a
# `(cd "$work" && ...)` subshell -- matching how a real session always
# invokes these scripts with cwd already inside the target checkout.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. Deliberately no `set -e` -- most of this script's job is
# checking commands that are SUPPOSED to fail (rc 1); `set -u` still catches
# unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
kanban_sh="$plugin_root/scripts/kanban.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-sh-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# Normalize away a possible double slash (see tests/check-kanban-lib.sh for
# the full rationale) before it's used to build any fixture path.
tmp=$(cd "${tmp:?}" && pwd) || exit 1
# the machine token lives under HOME: keep it (and its first mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
trap 'rm -rf "${tmp:?}"' EXIT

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
    # check_rc <label> <expected_rc> <actual_rc>
    if [ "$3" = "$2" ]; then
        report "$1" 0
    else
        report "$1 (expected rc=$2, got rc=$3)" 1
    fi
}

check_case() {
    # check_case <label> <expected_rc> <expected_out> <actual_rc> <actual_out>
    if [ "$4" = "$2" ] && [ "$5" = "$3" ]; then
        report "$1" 0
    else
        report "$1 (expected rc=$2 out=[$3], got rc=$4 out=[$5])" 1
    fi
}

check_contains() {
    # check_contains <label> <needle> <haystack>
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

check_not_contains() {
    # check_not_contains <label> <needle> <haystack>
    case "$3" in
        *"$2"*) report "$1 (must NOT contain [$2], got [$3])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

# =============================================================================
# Shared fixture: bare origin + working clone (gate-clear needs a real
# origin regardless of --source) PLUS a fake-gh shim + KANBAN_ISSUES_REPO
# for the issues-mode assertions.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Smoke Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done" "$work/.claude" "$work/docs/plans"
printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
: > "$work/README.md"
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null

# =============================================================================
# files mode: stage / move / gate-clear / gate-status / show.
# =============================================================================
cat > "$tmp/FIX1-x.md" <<'CARDEOF'
---
id: FIX1
epic: demo
---
# FIX1 -- Files-Mode Card

Files-mode body text.
CARDEOF

stage_out=$(cd "$work" && "$kanban_sh" stage "$tmp/FIX1-x.md" backlog --source=files); stage_rc=$?
check_rc "files: stage FIX1 into backlog succeeds" 0 "$stage_rc"
check_contains "files: stage FIX1 reports the destination" "kanban/backlog/" "$stage_out"
[ -f "$work/kanban/backlog/FIX1-x.md" ] \
    && report "files: FIX1 actually landed in kanban/backlog/" 0 \
    || report "files: FIX1 should be at kanban/backlog/FIX1-x.md" 1

(cd "$work" && "$kanban_sh" move FIX1 staged --source=files) >/dev/null; move_rc=$?
check_rc "files: move FIX1 -> staged succeeds" 0 "$move_rc"
[ -f "$work/kanban/staged/FIX1-x.md" ] && [ ! -f "$work/kanban/backlog/FIX1-x.md" ] \
    && report "files: FIX1 actually moved backlog/ -> staged/" 0 \
    || report "files: FIX1 should now be at kanban/staged/FIX1-x.md only" 1

before_noop=$(git -C "$work" rev-parse HEAD)
noop_out=$(cd "$work" && "$kanban_sh" move FIX1 staged --source=files); noop_rc=$?
after_noop=$(git -C "$work" rev-parse HEAD)
check_rc "files: move FIX1 -> staged (already there) succeeds as a no-op" 0 "$noop_rc"
check_contains "files: no-op move reports 'already in'" "already in staged" "$noop_out"
check_case "files: no-op move makes no new commit" 0 "$before_noop" 0 "$after_noop"

cat > "$tmp/GATE1-x.md" <<'CARDEOF'
---
id: GATE1
gate: "manual:owner"
---
# GATE1 -- gate fixture
CARDEOF
(cd "$work" && "$kanban_sh" stage "$tmp/GATE1-x.md" backlog --source=files) >/dev/null 2>&1

status_before=$(cd "$work" && "$kanban_sh" gate-status GATE1)
check_contains "files: gate-status BLOCKING before gate-clear" "BLOCKING" "$status_before"

clear_out=$(cd "$work" && "$kanban_sh" gate-clear GATE1 --source=files); clear_rc=$?
check_rc "files: gate-clear GATE1 succeeds" 0 "$clear_rc"
check_contains "files: gate-clear reports cleared" "gate cleared: GATE1" "$clear_out"

status_after=$(cd "$work" && "$kanban_sh" gate-status GATE1)
check_contains "files: gate-status CLEAR after gate-clear" "CLEAR (open)" "$status_after"

# LOOP200: gate-clear builds its commit from the exact remote-tracking ref. A local branch named
# "origin/main" (an unrelated, empty-tree commit) must supply neither the tree nor the parent.
git -C "$work" fetch -q origin main
gc_remote_tip=$(git -C "$work" rev-parse refs/remotes/origin/main)
gc_decoy=$(git -C "$work" commit-tree "$(printf '' | git -C "$work" hash-object -t tree -w --stdin)" -m "decoy origin/main")
git -C "$work" update-ref refs/heads/origin/main "$gc_decoy"
(cd "$work" && "$kanban_sh" gate-clear GATE2 --source=files) >/dev/null 2>&1; rc=$?
check_rc "files: gate-clear GATE2 succeeds with a decoy local origin/main branch" 0 "$rc"
gc_tip=$(git -C "$origin" rev-parse refs/maxine-agents/gate-clear/GATE2 2>/dev/null)
[ -n "$gc_tip" ] && [ "$(git -C "$origin" rev-parse "${gc_tip}^")" = "$gc_remote_tip" ] \
    && report "gate-clear's commit takes its parent from the remote-tracking ref, not a local origin/main branch" 0 \
    || report "gate-clear's parent is not refs/remotes/origin/main (tip=$gc_tip)" 1
[ -n "$gc_tip" ] && [ "$(git -C "$origin" rev-parse "${gc_tip}^{tree}")" = "$(git -C "$origin" rev-parse "${gc_remote_tip}^{tree}")" ] \
    && report "gate-clear's commit takes the remote's tree" 0 \
    || report "gate-clear's tree is not the remote's" 1
git -C "$work" update-ref -d refs/heads/origin/main

show_out=$(cd "$work" && "$kanban_sh" show FIX1 --source=files)
check_contains "files: show FIX1 prints the card body verbatim" "Files-mode body text." "$show_out"
check_contains "files: show FIX1 prints the front matter too (verbatim file)" "id: FIX1" "$show_out"

# =============================================================================
# issues mode: stage / move / gate-clear / show. gate-clear's ref push still
# targets the real `origin` above; issues_set_state/issues_upsert_card go
# through the fake-gh shim.
# =============================================================================
cat > "$tmp/ISS1-x.md" <<'CARDEOF'
---
id: ISS1
epic: demo
gate: "manual:owner"
---
# ISS1 -- Issues-Mode Card

Issues-mode body text.
CARDEOF

istage_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" stage "$tmp/ISS1-x.md" backlog --source=issues); istage_rc=$?
check_rc "issues: stage ISS1 into backlog succeeds" 0 "$istage_rc"
check_contains "issues: stage ISS1 reports issues + created" "staged ISS1 -> issues" "$istage_out"
[ ! -e "$work/kanban/backlog/ISS1-x.md" ] \
    && report "issues: stage --source=issues does NOT write a local kanban/ file" 0 \
    || report "issues: stage --source=issues should not create a local card file" 1

iss1_json=$(cat "$gh_state/issues/1.json")
iss1_labels=$(printf '%s' "$iss1_json" | jq -r '.labels | sort | join(",")')
check_contains "issues: created Issue carries id:ISS1" "id:ISS1" "$iss1_labels"
check_contains "issues: created Issue carries state:backlog" "state:backlog" "$iss1_labels"
check_contains "issues: created Issue carries gate:manual:owner" "gate:manual:owner" "$iss1_labels"

# LOOP57: gate-status must consult the source instead of always calling
# card_file (files-only) -- ISS1 is Issue-only (no local kanban/ file,
# asserted above), so a files-bound gate-status would die "no card found"
# even though its gate label is answerable straight off the mirror Issue.
igate_status_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" gate-status ISS1 --source=issues 2>&1); igate_status_rc=$?
check_rc "issues: gate-status ISS1 (Issue-only card) succeeds instead of dying" 0 "$igate_status_rc"
check_not_contains "issues: gate-status ISS1 does not die 'no card found'" "no card found" "$igate_status_out"
check_contains "issues: gate-status ISS1 reads BLOCKING off the gate: label" "BLOCKING" "$igate_status_out"

imove_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" move ISS1 staged --source=issues); imove_rc=$?
check_rc "issues: move ISS1 -> staged succeeds" 0 "$imove_rc"
check_contains "issues: move ISS1 reports issues:staged" "moved ISS1 -> issues:staged" "$imove_out"
iss1_json=$(cat "$gh_state/issues/1.json")
check_contains "issues: Issue label set updated to state:staged" "state:staged" "$(printf '%s' "$iss1_json" | jq -r '.labels | join(",")')"
check_case "issues: Issue stays open after a non-done move" 0 "open" 0 "$(printf '%s' "$iss1_json" | jq -r .state)"

(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" move ISS1 "done" --source=issues) >/dev/null; idone_rc=$?
check_rc "issues: move ISS1 -> done succeeds" 0 "$idone_rc"
check_case "issues: Issue closed after move -> done" 0 "closed" 0 "$(jq -r .state "$gh_state/issues/1.json")"

(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" gate-clear ISS1 --source=issues) >/dev/null; igate_rc=$?
check_rc "issues: gate-clear ISS1 succeeds (shared ref push + best-effort label sync)" 0 "$igate_rc"
ref_line=$(git -C "$work" ls-remote origin "refs/maxine-agents/gate-clear/ISS1")
[ -n "$ref_line" ] \
    && report "issues: gate-clear pushed the SHARED gate-clear/ISS1 ref to origin" 0 \
    || report "issues: gate-clear/ISS1 ref should exist on origin" 1
iss1_labels=$(jq -r '.labels | join(",")' "$gh_state/issues/1.json")
check_not_contains "issues: gate-clear's best-effort sync dropped the stale gate: label" "gate:manual:owner" "$iss1_labels"

ishow_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" show ISS1 --source=issues)
check_contains "issues: show ISS1 prints only the Issue body" "Issues-mode body text." "$ishow_out"
check_not_contains "issues: show ISS1 does not leak label metadata" "id:ISS1" "$ishow_out"

# =============================================================================
# KANBAN_DUAL_WRITE=1 -- best-effort Issues mirror in files mode. A fresh
# fake-gh state dir per sub-case so calls.log unambiguously reflects THAT
# one stage call.
# =============================================================================
cat > "$tmp/DUALOFF-x.md" <<'CARDEOF'
---
id: DUALOFF
---
# DUALOFF -- dual-write OFF fixture
CARDEOF
dualoff_bin="$tmp/dualoff-gh-bin"
dualoff_state="$tmp/dualoff-gh-state"
make_fake_gh "$dualoff_bin" "$dualoff_state" >/dev/null
(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$dualoff_state" PATH="$dualoff_bin:$PATH" \
    "$kanban_sh" stage "$tmp/DUALOFF-x.md" backlog --source=files) >/dev/null 2>&1
dualoff_calls=""
[ -f "$dualoff_state/calls.log" ] && dualoff_calls=$(cat "$dualoff_state/calls.log")
if [ -z "$dualoff_calls" ]; then
    report "KANBAN_DUAL_WRITE unset: files-mode stage makes NO gh calls" 0
else
    report "KANBAN_DUAL_WRITE unset: expected an empty calls.log, got: [$dualoff_calls]" 1
fi

cat > "$tmp/DUALON-x.md" <<'CARDEOF'
---
id: DUALON
---
# DUALON -- dual-write ON fixture
CARDEOF
dualon_bin="$tmp/dualon-gh-bin"
dualon_state="$tmp/dualon-gh-state"
make_fake_gh "$dualon_bin" "$dualon_state" >/dev/null
(cd "$work" && KANBAN_DUAL_WRITE=1 KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$dualon_state" PATH="$dualon_bin:$PATH" \
    "$kanban_sh" stage "$tmp/DUALON-x.md" backlog --source=files 2>&1) >/dev/null; dualon_rc=$?
check_rc "KANBAN_DUAL_WRITE=1: files-mode stage still succeeds" 0 "$dualon_rc"
[ -f "$work/kanban/backlog/DUALON-x.md" ] \
    && report "KANBAN_DUAL_WRITE=1: the file-side write still landed" 0 \
    || report "KANBAN_DUAL_WRITE=1: DUALON-x.md should be in kanban/backlog/" 1
dualon_calls=""
[ -f "$dualon_state/calls.log" ] && dualon_calls=$(cat "$dualon_state/calls.log")
if [ -n "$dualon_calls" ]; then
    report "KANBAN_DUAL_WRITE=1: files-mode stage ALSO makes a gh call (best-effort mirror)" 0
else
    report "KANBAN_DUAL_WRITE=1: expected at least one gh call in calls.log, got none" 1
fi
[ -f "$dualon_state/issues/1.json" ] \
    && report "KANBAN_DUAL_WRITE=1: the mirrored Issue was actually created" 0 \
    || report "KANBAN_DUAL_WRITE=1: expected a mirrored Issue in the fake-gh state dir" 1

# =============================================================================
# stage-batch (files mode): a docs/plans/ anchor + N cards in ONE
# path-scoped commit; refuses out-of-scope/missing paths; leaves unrelated
# dirty files untouched.
# =============================================================================
printf '# bd epic anchor\n' > "$work/docs/plans/bd-epic.md"
printf -- '---\nid: BD1\nepic: bd\n---\n# BD1\n' > "$work/kanban/backlog/BD1-x.md"
printf -- '---\nid: BD2\nepic: bd\ndepends_on: [BD1]\n---\n# BD2\n' > "$work/kanban/backlog/BD2-x.md"
printf 'stray\n' > "$work/kanban/backlog/BD-STRAY-not-passed.md"
printf 'code\n' > "$work/unrelated-code.txt"

before_batch=$(git -C "$work" rev-parse HEAD)
(cd "$work" && "$kanban_sh" stage-batch kanban/backlog/BD1-x.md kanban/backlog/BD2-x.md docs/plans/bd-epic.md --source=files) >/dev/null; batch_rc=$?
check_rc "files: stage-batch exits 0" 0 "$batch_rc"
after_batch=$(git -C "$work" rev-parse HEAD)
commit_count=$(git -C "$work" rev-list --count "$before_batch..$after_batch")
check_case "files: stage-batch makes exactly one commit" 0 "1" 0 "$commit_count"
changed=$(git -C "$work" show --name-only --pretty=format: "$after_batch" | sed '/^$/d' | sort | tr '\n' ' ')
check_case "files: stage-batch commit is path-scoped to exactly the listed files" 0 \
    "docs/plans/bd-epic.md kanban/backlog/BD1-x.md kanban/backlog/BD2-x.md " 0 "$changed"
status_out=$(git -C "$work" status --porcelain | tr '\n' ';')
check_contains "files: stage-batch left the stray card untouched" "BD-STRAY-not-passed.md" "$status_out"
check_contains "files: stage-batch left the unrelated file untouched" "unrelated-code.txt" "$status_out"

(cd "$work" && "$kanban_sh" stage-batch unrelated-code.txt --source=files) >/dev/null 2>&1; rc=$?
check_rc "files: stage-batch refuses a path outside kanban/ or docs/plans/" 1 "$rc"

(cd "$work" && "$kanban_sh" stage-batch kanban/backlog/does-not-exist.md --source=files) >/dev/null 2>&1; rc=$?
check_rc "files: stage-batch refuses a missing file" 1 "$rc"

# =============================================================================
# Issues mode: gh mutation failure -> non-zero exit, loud stderr. Point
# `move` at an id with NO mirror Issue yet.
# =============================================================================
fail_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$kanban_sh" move NEVER-STAGED-ID "done" --source=issues 2>&1); fail_rc=$?
check_rc "issues: move against an id with no mirror Issue -> non-zero exit" 1 "$fail_rc"
check_contains "issues: failure is loud (names the gh mutation failure)" "gh mutation failed" "$fail_out"
check_contains "issues: failure surfaces the underlying reason" "no Issue found" "$fail_out"

# =============================================================================
# audit (LOOP21, Issue #39): files mode is a no-op notice; issues mode is a
# read-only parity check between an open id-labeled Issue's BODY and its
# depends:<id> labels, run through the REAL `kanban.sh stage` -> gh mutation
# path (not a hand-written fixture) so this also proves the actual failure
# mode end-to-end: a card authored with NO YAML front-matter fence at all
# (first line isn't `---`) makes card_field/card_deps find nothing, so
# issues_upsert_card mints no depends: label -- but _issues_card_body's
# fallback then posts the WHOLE raw file, depends_on: line included, as the
# Issue body. That's precisely the LOOP16 / "SUM2-4" incident this card
# exists to catch automatically instead of by hand.
# =============================================================================
files_audit_out=$(cd "$work" && "$kanban_sh" audit --source=files); files_audit_rc=$?
check_rc "audit: files mode exits 0" 0 "$files_audit_rc"
check_contains "audit: files mode reports a no-op note" "no-op" "$files_audit_out"

audit_clean_bin="$tmp/audit-clean-gh-bin"
audit_clean_state="$tmp/audit-clean-gh-state"
make_fake_gh "$audit_clean_bin" "$audit_clean_state" >/dev/null
cat > "$tmp/AUDCLEAN-x.md" <<'CARDEOF'
---
id: AUDCLEAN
epic: demo
depends_on: [AUDBASE]
---
# AUDCLEAN -- Clean Audit Fixture

Properly fenced card body -- front matter is stripped before it is ever
posted, so there is no depends_on: text left in the Issue body to drift
against the depends:AUDBASE label.
CARDEOF
(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$audit_clean_state" PATH="$audit_clean_bin:$PATH" \
    "$kanban_sh" stage "$tmp/AUDCLEAN-x.md" backlog --source=issues) >/dev/null 2>&1

clean_audit_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$audit_clean_state" PATH="$audit_clean_bin:$PATH" \
    "$kanban_sh" audit --source=issues); clean_audit_rc=$?
check_rc "audit: issues mode -- a properly-fenced card staged via the real path is clean (exit 0)" 0 "$clean_audit_rc"
check_contains "audit: issues mode clean run reports 'audit clean'" "audit clean" "$clean_audit_out"

audit_drift_bin="$tmp/audit-drift-gh-bin"
audit_drift_state="$tmp/audit-drift-gh-state"
make_fake_gh "$audit_drift_bin" "$audit_drift_state" >/dev/null
cat > "$tmp/BADCARD-x.md" <<'CARDEOF'
# BADCARD -- accidentally authored with no YAML front-matter fence

depends_on: [AUDBASE]

This whole file (this depends_on: line included) becomes the Issue body,
since there is no opening "---" for card_field to find -- so no depends:
label is ever minted for it.
CARDEOF
(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$audit_drift_state" PATH="$audit_drift_bin:$PATH" \
    "$kanban_sh" stage "$tmp/BADCARD-x.md" backlog --source=issues) >/dev/null 2>&1

drift_audit_out=$(cd "$work" && KANBAN_ISSUES_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$audit_drift_state" PATH="$audit_drift_bin:$PATH" \
    "$kanban_sh" audit --source=issues); drift_audit_rc=$?
check_rc "audit: issues mode -- a fence-less card's stranded depends_on: is drift (exit 1)" 1 "$drift_audit_rc"
check_contains "audit: drift output names the drifted card's id" "BADCARD" "$drift_audit_out"
check_contains "audit: drift output names the dependency missing its label" "AUDBASE" "$drift_audit_out"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-kanban-sh: ok (all checks passed)"
    exit 0
fi
echo "check-kanban-sh: $fail check(s) failed" >&2
exit 1
