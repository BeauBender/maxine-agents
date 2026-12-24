#!/bin/bash
# tests/check-claim-card.sh -- selftest for the claims CLI
# (plugins/maxine-agents/scripts/claim-card.sh, LOOP4): claim/check/release/list/
# ready/heartbeat/reap, run as the REAL script (a subprocess), in BOTH
# backends (git-push to a fixture `origin` by default; CLAIM_GH_REPO via
# tests/lib/fixture-repo.sh's fake-gh shim).
#
#   - full claim -> check -> list -> release cycle, both backends.
#   - the not-ready refusal (unmet depends_on / open gate:) -- refused
#     BEFORE any claim attempt, distinct stderr messaging from a lost race
#     (both are exit 1; the distinction the script makes is in the message,
#     "NOT a lost race" vs "LOST RACE" -- see the case block below).
#   - the lost-race case, both backends.
#   - LOOP168: a refused ref delete falls back to a TOMBSTONE commit (section T), both backends;
#     plugins/maxine-agents/lib/claim-tombstone.sh (devloop_claim_is_tombstone, the one classifier) is
#     exercised through every reader there; release refuses a foreign live claim without --force;
#     reap's tombstone delete and a drop's delete are leased on the sha they read.
#   - heartbeat refusing a non-holder, both backends.
#   - reap dry-run vs --apply, both backends, using a claim ref fabricated
#     with an old timestamp in its commit message to simulate lease-expiry.
#   - the empty/uninitialized-repo `ready` case (rc0, notices, empty
#     stdout) and gh-absent auto-degrade for `ready` on an INITIALIZED repo
#     (must still list the ready card, not just silently go empty).
#   - a pure files-backend session (stage/claim/move/release, no
#     CLAIM_GH_REPO) makes ZERO gh calls even with a working `gh` on PATH --
#     asserted via the fake-gh shim's calls.log.
#
# _kanban_git_tb (kanban-lib.sh's git-remote helper) never passes `-C`, so
# every claim-card.sh invocation below that touches git state runs inside a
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
# LOOP361: the published identity is <machine token>/agent/<id>, never host/user.
devloop_machine_token() ( . "$repo_root/plugins/maxine-agents/lib/session-id.sh"; devloop_machine_token )
plugin_root="$repo_root/plugins/maxine-agents"
claim="$plugin_root/scripts/claim-card.sh"
kanban_sh="$plugin_root/scripts/kanban.sh"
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


tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-claim-card-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# Normalize away a possible double slash (see tests/check-kanban-lib.sh for
# the full rationale) before it's used to build any fixture path.
tmp=$(cd "${tmp:?}" && pwd) || exit 1
# LOOP361: the machine token lives under HOME; keep it (and its mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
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
    # check_rc <label> <expected_rc> <actual_rc>
    if [ "$3" = "$2" ]; then
        report "$1" 0
    else
        report "$1 (expected rc=$2, got rc=$3)" 1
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

mkcard() { # mkcard <dir> <state> <filename> <id> <deps-csv> <gate>
    local base="$1" state="$2" fn="$3" id="$4" deps="$5" gate="$6"
    mkdir -p "$base/kanban/$state"
    {
        echo '---'
        echo "id: $id"
        echo "epic: test"
        echo "depends_on: [$deps]"
        echo "gate: \"$gate\""
        echo "requires: []"
        echo '---'
        echo "# $id -- fixture"
    } > "$base/kanban/$state/$fn"
}

# =============================================================================
# Files-backend fixture: bare origin + working clone (the proven recipe).
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Smoke Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done" "$work/.claude"
printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
mkcard "$work" backlog "FIX1-x.md" FIX1 "" ""
mkcard "$work" backlog "BLOCKED-DEP-x.md" BLOCKED-DEP "UNDONE1" ""
mkcard "$work" backlog "BLOCKED-GATE-x.md" BLOCKED-GATE "" "manual:owner"
mkcard "$work" backlog "FIXHB-x.md" FIXHB "" ""
mkcard "$work" backlog "FIXOLD-x.md" FIXOLD "" ""
# LOOP19 (an upstream issue fixture pair): a genuinely UNRELATED, longer id
# (PFX1-longer) whose FILENAME happens to start with "PFX1-" -- blocked by
# its own unmet dep. PFX1 itself is never filed as a card (a pure
# reservation id, like FIXRACERES below) -- before the fix, claiming PFX1
# prefix-globbed onto this file and read ITS depends_on.
mkcard "$work" backlog "PFX1-longer-x.md" PFX1-longer "UNDONE-PFX" ""
# Positive control (an upstream issue acceptance criterion 2): a LEGACY card
# file with NO front-matter id field at all -- the filename-convention
# fallback this loop exists for must still resolve it by filename alone.
mkdir -p "$work/kanban/backlog"
{
    echo '---'
    echo 'epic: test'
    echo 'depends_on: []'
    echo 'gate: ""'
    echo 'requires: []'
    echo '---'
    echo '# PFXLEGACY -- fixture (no front-matter id)'
} > "$work/kanban/backlog/PFXLEGACY-x.md"
mkcard "$work" backlog "FIXACTIVE-x.md" FIXACTIVE "" ""
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

# =============================================================================
# A. Full claim -> check -> list -> release cycle, files backend.
# =============================================================================
claim_out=$(cd "$work" && "$claim" claim FIX1 2>"$tmp/a-claim-err.txt"); claim_rc=$?
check_rc "files: claim FIX1 (ready card) succeeds" 0 "$claim_rc"
check_contains "files: claim FIX1 reports the claim ref" "claimed FIX1" "$claim_out"

check_out=$(cd "$work" && "$claim" check FIX1); check_rc_val=$?
check_rc "files: check FIX1 reports claimed (rc0)" 0 "$check_rc_val"
check_contains "files: check FIX1 output" "claimed:" "$check_out"

list_out=$(cd "$work" && "$claim" list)
check_contains "files: list includes FIX1" "FIX1:" "$list_out"

# the lock lives outside the branch list: only the default branch is a branch on the remote
heads_now=$(git ls-remote "$origin" 'refs/heads/*' | awk '{print $2}' | tr '\n' ' ')
[ "$heads_now" = "refs/heads/main " ] \
    && report "files: a claim creates no branch (only the default branch is listed)" 0 \
    || report "files: a claim created a branch (heads: [$heads_now])" 1
git ls-remote "$origin" refs/maxine-agents/claim/FIX1 | grep -q 'refs/maxine-agents/claim/FIX1$' \
    && report "files: the claim is refs/maxine-agents/claim/FIX1 on the remote" 0 \
    || report "files: expected refs/maxine-agents/claim/FIX1 on the remote" 1

release_out=$(cd "$work" && "$claim" release FIX1); release_rc=$?
check_rc "files: release FIX1 succeeds" 0 "$release_rc"
check_contains "files: release FIX1 reports released" "released FIX1" "$release_out"

(cd "$work" && "$claim" check FIX1) >/dev/null 2>&1; check_rc_val=$?
check_rc "files: check FIX1 after release -> unclaimed (rc1)" 1 "$check_rc_val"

list_out=$(cd "$work" && "$claim" list)
check_not_contains "files: list no longer includes FIX1" "FIX1:" "$list_out"

# =============================================================================
# A (again). Full claim -> check -> list -> release cycle, CLAIM_GH_REPO
# backend (a number reservation -- no backlog card needed).
# =============================================================================
gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null

claim_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" claim GHRES1 2>"$tmp/a-gh-claim-err.txt"); claim_rc=$?
check_rc "gh-repo: claim GHRES1 (number reservation) succeeds" 0 "$claim_rc"
check_contains "gh-repo: claim GHRES1 reports the claim ref + repo" "claimed GHRES1" "$claim_out"

check_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" check GHRES1); check_rc_val=$?
check_rc "gh-repo: check GHRES1 reports claimed (rc0)" 0 "$check_rc_val"
check_contains "gh-repo: check GHRES1 output" "claimed:" "$check_out"

list_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" list)
check_contains "gh-repo: list includes GHRES1" "GHRES1:" "$list_out"
[ -f "$gh_state/refs/claim-GHRES1" ] \
    && report "gh-repo: the REST claim ref exists in the fake ref store" 0 \
    || report "gh-repo: expected the fake ref store to hold GHRES1" 1
grep -Eq '\(lease [0-9]+h\) \[nonce:[0-9a-f]{16}\]$' "$gh_state/commits/$(cat "$gh_state/refs/claim-GHRES1").msg"
check_rc "gh-repo: the claim commit carries a nonce, as the git path's does" 0 $?
check_contains "gh-repo: the create names refs/maxine-agents/claim/GHRES1" "ref=refs/maxine-agents/claim/GHRES1" "$(cat "$gh_state/calls.log")"
check_not_contains "gh-repo: no REST call names a heads/claim ref" "heads/claim" "$(cat "$gh_state/calls.log")"

release_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" release GHRES1); release_rc=$?
check_rc "gh-repo: release GHRES1 succeeds" 0 "$release_rc"

(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" check GHRES1) >/dev/null 2>&1; check_rc_val=$?
check_rc "gh-repo: check GHRES1 after release -> unclaimed (rc1)" 1 "$check_rc_val"

# =============================================================================
# B. Not-ready refusal: unmet depends_on / open gate:. This check is ALWAYS
# files-based (kanban/backlog/*.md), regardless of CLAIM_GH_REPO -- the
# claim CLI's readiness pre-check never consults the Issues backend.
# =============================================================================
(cd "$work" && "$claim" claim BLOCKED-DEP 2>"$tmp/b-dep-err.txt") >/dev/null; dep_rc=$?
check_rc "files: claim BLOCKED-DEP (unmet dep) is refused" 1 "$dep_rc"
check_contains "files: BLOCKED-DEP refusal names the unmet dep" "waiting on UNDONE1" "$(cat "$tmp/b-dep-err.txt")"
check_contains "files: BLOCKED-DEP refusal says NOT a lost race" "NOT a lost race" "$(cat "$tmp/b-dep-err.txt")"
check_not_contains "files: BLOCKED-DEP refusal is not phrased as a lost race" "LOST RACE" "$(cat "$tmp/b-dep-err.txt")"
(cd "$work" && "$claim" check BLOCKED-DEP) >/dev/null 2>&1; rc=$?
check_rc "files: BLOCKED-DEP refusal created NO claim ref" 1 "$rc"

(cd "$work" && "$claim" claim BLOCKED-GATE 2>"$tmp/b-gate-err.txt") >/dev/null; gate_rc=$?
check_rc "files: claim BLOCKED-GATE (open gate) is refused" 1 "$gate_rc"
check_contains "files: BLOCKED-GATE refusal names the open gate" "gate not clear: manual:owner" "$(cat "$tmp/b-gate-err.txt")"
check_contains "files: BLOCKED-GATE refusal says NOT a lost race" "NOT a lost race" "$(cat "$tmp/b-gate-err.txt")"

# =============================================================================
# B2. an upstream issue: an exact-id claim must NEVER prefix-glob onto a
# LONGER, unrelated id's file. PFX1 has no card of its own (a reservation
# id); PFX1-longer-x.md is a real, DIFFERENT card blocked on UNDONE-PFX.
# Before the fix, `backlog_file_for PFX1` globbed onto PFX1-longer-x.md
# (filename starts with "PFX1-") and read ITS depends_on -- claim PFX1 was
# wrongly refused as "not ready: waiting on UNDONE-PFX", the exact
# duplicate-decomposition-incident shape an upstream issue documents.
# =============================================================================
pfx_out=$(cd "$work" && "$claim" claim PFX1 2>"$tmp/b2-pfx-err.txt"); pfx_rc=$?
check_rc "files: claim PFX1 (no card of its own) succeeds -- NOT refused via PFX1-longer's deps" 0 "$pfx_rc"
check_not_contains "files: PFX1 claim does not read PFX1-longer's unmet dep" "UNDONE-PFX" "$(cat "$tmp/b2-pfx-err.txt")$pfx_out"
(cd "$work" && "$claim" release PFX1) >/dev/null 2>&1

# The genuinely blocked longer-id card is UNAFFECTED -- still refused on
# its own (real) unmet dependency.
(cd "$work" && "$claim" claim PFX1-longer 2>"$tmp/b2-pfxlonger-err.txt") >/dev/null; pfxlonger_rc=$?
check_rc "files: claim PFX1-longer (its own unmet dep) is still refused" 1 "$pfxlonger_rc"
check_contains "files: PFX1-longer refusal names ITS OWN unmet dep" "waiting on UNDONE-PFX" "$(cat "$tmp/b2-pfxlonger-err.txt")"

# Positive control: a legacy id-less file still resolves by filename
# convention alone (the fallback this loop exists for keeps working).
(cd "$work" && "$claim" claim PFXLEGACY 2>"$tmp/b2-legacy-err.txt") >/dev/null; legacy_rc=$?
check_rc "files: claim PFXLEGACY (id-less legacy file, filename convention) succeeds" 0 "$legacy_rc"
(cd "$work" && "$claim" release PFXLEGACY) >/dev/null 2>&1

# =============================================================================
# C. Lost race, both backends -- a second claim of the same id fails, with
# LOST RACE messaging (distinguishable from the not-ready refusal above).
#
# Deliberately a NUMBER-RESERVATION id (no backlog card file), not a real
# backlog card: for an id WITH a backlog card, a plain sequential re-claim
# is caught by the readiness pre-check ("already claimed (claim/<id>
# exists)" -- section B's refusal path), since by the time the second call
# runs, card_ready already sees the first call's ref. That pre-check is
# skipped entirely for a reservation id (no card file => nothing to read
# depends_on/gate/requires from), so a sequential re-claim actually reaches
# the git-push/gh-api collision and gets the LOST RACE message this section
# means to exercise -- matching how the gh-repo half below (GHRACE1, also a
# reservation id) already worked on the first pass.
# =============================================================================
(cd "$work" && "$claim" claim FIXRACERES) >/dev/null 2>&1
race_out2=$(cd "$work" && "$claim" claim FIXRACERES 2>&1); race_rc2=$?
check_rc "files: second claim of an already-claimed id fails" 1 "$race_rc2"
check_contains "files: second claim reports LOST RACE" "LOST RACE" "$race_out2"
(cd "$work" && "$claim" release FIXRACERES) >/dev/null 2>&1

(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" claim GHRACE1) >/dev/null 2>&1
gh_race_out2=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" claim GHRACE1 2>&1); gh_race_rc2=$?
check_rc "gh-repo: second claim of an already-claimed id fails" 1 "$gh_race_rc2"
check_contains "gh-repo: second claim reports LOST RACE" "LOST RACE" "$gh_race_out2"
(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" release GHRACE1) >/dev/null 2>&1

# =============================================================================
# D. heartbeat refuses a non-holder, both backends.
# =============================================================================
(cd "$work" && "$claim" claim FIXHB) >/dev/null 2>&1
# LOOP158: heartbeat re-stamps `at` but carries the claim's FIRST time forward as [since:].
# Read the claim's own `at` before any heartbeat; a second apart, two heartbeats later the
# [since:] must still be that time (re-deriving it from the previous `at` would drift).
hb_ref() { git -C "$work" fetch -q origin refs/maxine-agents/claim/FIXHB 2>/dev/null; git -C "$work" log -1 --format=%s FETCH_HEAD; }
hb_first_at=$(hb_ref | sed -n 's/.* at \([^ ]*\) .lease.*/\1/p')
sleep 1
hb_out=$(cd "$work" && "$claim" heartbeat FIXHB 2>&1); hb_rc=$?
check_rc "files: heartbeat on this session's own claim succeeds" 0 "$hb_rc"
check_contains "files: heartbeat reports refreshed" "refreshed" "$hb_out"
sleep 1
(cd "$work" && "$claim" heartbeat FIXHB) >/dev/null 2>&1
hb_msg=$(hb_ref)
[ -n "$hb_first_at" ]; check_rc "files: fixture read the claim's own time" 0 $?
check_contains "files: two heartbeats later [since:] is still the claim's first time" "[since:$hb_first_at]" "$hb_msg"

# Overwrite the ref with a message naming a DIFFERENT holder.
other_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -p "$(git -C "$work" rev-parse origin/main)" \
    -m "claim FIXHB by someone-else-host/someone-else-user at $(date -u +%FT%TZ) (lease 6h)")
git -C "$work" push -q --force origin "${other_tip}:refs/maxine-agents/claim/FIXHB"
hb_other_out=$(cd "$work" && "$claim" heartbeat FIXHB 2>&1); hb_other_rc=$?
check_rc "files: heartbeat refuses a claim held by someone else" 1 "$hb_other_rc"
check_contains "files: heartbeat non-holder refusal names the mismatch" "held by" "$hb_other_out"
git -C "$work" push -q origin :refs/maxine-agents/claim/FIXHB

# =============================================================================
# D2 (AI-team F1). Session-identity compat matrix, files backend:
#   - a fresh claim's holder carries the 3-part <machine token>/agent/<sid> identity;
#   - a 2-part holder matching this machine token stays heartbeat-able
#     (mixed-version fleet: refs minted by a pre-session-id claim-card);
#   - a 3-part holder sharing our machine token but a DIFFERENT sid is a
#     DIFFERENT session and is refused -- the collision the sid retires.
# =============================================================================
(cd "$work" && "$claim" claim FIXHB) >/dev/null 2>&1
hb_check_out=$(cd "$work" && "$claim" check FIXHB)
check_contains "files: fresh claim holder carries the 3-part session identity" \
    "by $(devloop_machine_token)/agent/" "$hb_check_out"

legacy_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -p "$(git -C "$work" rev-parse origin/main)" \
    -m "claim FIXHB by $(devloop_machine_token)/agent at $(date -u +%FT%TZ) (lease 6h)")
git -C "$work" push -q --force origin "${legacy_tip}:refs/maxine-agents/claim/FIXHB"
(cd "$work" && "$claim" heartbeat FIXHB 2>&1) >/dev/null; hb_legacy_rc=$?
check_rc "files: heartbeat accepts a 2-part holder matching this machine token" 0 "$hb_legacy_rc"
hb_upgraded_out=$(cd "$work" && "$claim" check FIXHB)
check_contains "files: a legacy-holder heartbeat re-stamps the 3-part identity" \
    "by $(devloop_machine_token)/agent/" "$hb_upgraded_out"

othersid_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -p "$(git -C "$work" rev-parse origin/main)" \
    -m "claim FIXHB by $(devloop_machine_token)/agent/othersid at $(date -u +%FT%TZ) (lease 6h)")
git -C "$work" push -q --force origin "${othersid_tip}:refs/maxine-agents/claim/FIXHB"
hb_othersid_out=$(cd "$work" && "$claim" heartbeat FIXHB 2>&1); hb_othersid_rc=$?
check_rc "files: heartbeat refuses a 3-part holder with a DIFFERENT sid on this machine token" 1 "$hb_othersid_rc"
check_contains "files: different-sid refusal names the mismatch" "held by" "$hb_othersid_out"
# LOOP162: a replacement session (a new harness id) takes a crashed session's claim over
# with `adopt` -- same host and user only -- and then holds it
ad_out=$(cd "$work" && "$claim" adopt FIXHB 2>&1); ad_rc=$?
check_rc "files: adopt takes over a claim of another session of this machine token" 0 "$ad_rc"
check_contains "files: adopt names the previous holder" "from $(devloop_machine_token)/agent/othersid" "$ad_out"
git -C "$work" fetch -q origin refs/maxine-agents/claim/FIXHB 2>/dev/null
ad_msg=$(git -C "$work" log -1 --format=%s FETCH_HEAD)
case "$ad_msg" in *"[since:"*) ad_since=1 ;; *) ad_since=0 ;; esac
check_rc "files: a claim that changes hands starts its [since:] over (LOOP158 reads older lanes as the old holder's)" 0 "$ad_since"
(cd "$work" && "$claim" heartbeat FIXHB) >/dev/null 2>&1; ad_hb_rc=$?
check_rc "files: after adopt the claim is this session's to heartbeat" 0 "$ad_hb_rc"
# a claim another session writes between the heartbeat's read and its push is not overwritten:
# a git shim moves the remote ref once as the refreshed commit is built, standing in for that session
lease_shim="$tmp/lease-shim"; mkdir -p "${lease_shim:?}"
lease_bare=$(git -C "$work" remote get-url origin)
lease_rival=$(git -C "$work" rev-parse origin/main)
lease_git=$(command -v git)
printf '%s\n' '#!/bin/bash' "if [ \"\$1\" = commit-tree ] && [ -f \"$tmp/lease-mark\" ]; then" "  rm -f \"$tmp/lease-mark\"" \
    "  \"$lease_git\" --git-dir=\"$lease_bare\" update-ref refs/maxine-agents/claim/FIXHB $lease_rival" "fi" \
    "exec \"$lease_git\" \"\$@\"" > "${lease_shim:?}/git"
chmod +x "${lease_shim:?}/git"
for lease_verb in heartbeat adopt; do
    (cd "$work" && "$claim" release FIXHB --force) >/dev/null 2>&1
    (cd "$work" && "$claim" claim FIXHB) >/dev/null 2>&1
    : > "${tmp:?}/lease-mark"
    (cd "$work" && PATH="$lease_shim:$PATH" "$claim" "$lease_verb" FIXHB) >/dev/null 2>&1
    check_rc "files: $lease_verb exits 1 when the claim moves between its read and its push" 1 $?
    [ "$(git -C "$work" ls-remote origin refs/maxine-agents/claim/FIXHB | cut -f1)" = "$lease_rival" ]
    check_rc "files: ...and leaves the other session's write in place (the push is leased on the sha it read)" 0 $?
done
(cd "$work" && "$claim" release FIXHB --force) >/dev/null 2>&1
(cd "$work" && "$claim" claim FIXHB) >/dev/null 2>&1
otherhost_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -p "$(git -C "$work" rev-parse origin/main)" \
    -m "claim FIXHB by elsewhere/agent/sid9 at $(date -u +%FT%TZ) (lease 6h)")
git -C "$work" push -q --force origin "${otherhost_tip}:refs/maxine-agents/claim/FIXHB"
(cd "$work" && "$claim" adopt FIXHB) >/dev/null 2>&1; ad_oh_rc=$?
check_rc "files: adopt refuses a claim of another host" 1 "$ad_oh_rc"
# a claim held under the clone's nonce (every pre-LOOP162 claim) stays this session's under a
# harness id
hb_nonce=$(head -1 "$(git -C "$work" rev-parse --git-common-dir | sed "s|^\.git$|$work/.git|")/maxine-agents/session-nonce" 2>/dev/null)
nonce_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -p "$(git -C "$work" rev-parse origin/main)" \
    -m "claim FIXHB by $(devloop_machine_token)/agent/${hb_nonce:-missing} at $(date -u +%FT%TZ) (lease 6h)")
git -C "$work" push -q --force origin "${nonce_tip}:refs/maxine-agents/claim/FIXHB"
(cd "$work" && CLAUDE_CODE_SESSION_ID=conv-new "$claim" heartbeat FIXHB) >/dev/null 2>&1; hb_nonce_rc=$?
check_rc "files: a nonce-held claim stays heartbeat-able under a harness session id" 0 "$hb_nonce_rc"
# ...and stays the CLONE's: a heartbeat does not hand it to one conversation, so another
# conversation of the clone can still refresh it
(cd "$work" && CLAUDE_CODE_SESSION_ID=conv-other "$claim" heartbeat FIXHB) >/dev/null 2>&1; hb_nonce2_rc=$?
check_rc "files: a second conversation can still heartbeat the nonce-held claim" 0 "$hb_nonce2_rc"
hb_nonce_check=$(cd "$work" && "$claim" check FIXHB 2>&1)
check_contains "files: a nonce-held claim keeps the clone's nonce holder after heartbeats" "by $(devloop_machine_token)/agent/${hb_nonce:-missing} " "$hb_nonce_check"
[ -n "$hb_nonce" ]; check_rc "files: fixture found the clone's nonce" 0 $?
git -C "$work" push -q origin :refs/maxine-agents/claim/FIXHB

(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" claim GHHB1) >/dev/null 2>&1
(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" heartbeat GHHB1 2>&1) >/dev/null; gh_hb_rc=$?
check_rc "gh-repo: heartbeat on this session's own claim succeeds" 0 "$gh_hb_rc"

other_sha="deadbeefotherholder00000000000000000001"
printf '%s' "claim GHHB1 by someone-else-host/someone-else-user at $(date -u +%FT%TZ) (lease 6h)" > "$gh_state/commits/$other_sha.msg"
printf '%s' "$other_sha" > "$gh_state/refs/claim-GHHB1"
gh_hb_other_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" heartbeat GHHB1 2>&1); gh_hb_other_rc=$?
check_rc "gh-repo: heartbeat refuses a claim held by someone else" 1 "$gh_hb_other_rc"
check_contains "gh-repo: heartbeat non-holder refusal names the mismatch" "held by" "$gh_hb_other_out"
rm -f "$gh_state/refs/claim-GHHB1"

# =============================================================================
# E. reap dry-run vs --apply, both backends. Fake-gh stays on PATH (no
# CLAIM_GH_REPO for the files-backend half) purely so reap's activity probe
# (`gh auth status` / `gh pr list`) can resolve "no open PR" and actually
# reach a reap/would-reap verdict instead of an unproveable "skip".
# =============================================================================
old_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -p "$(git -C "$work" rev-parse origin/main)" \
    -m "claim FIXOLD by test-host/test-user at 2000-01-01T00:00:00Z (lease 6h)")
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/FIXOLD"
(cd "$work" && "$claim" claim FIXACTIVE) >/dev/null 2>&1

dry_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1); dry_rc=$?
check_rc "files: reap dry-run exits 0" 0 "$dry_rc"
check_contains "files: reap dry-run reports 'would reap' for the expired claim" "would reap: FIXOLD" "$dry_out"
check_contains "files: reap dry-run leaves the within-lease claim active" "active (within lease): FIXACTIVE" "$dry_out"
(cd "$work" && "$claim" check FIXOLD) >/dev/null 2>&1; rc=$?
check_rc "files: reap dry-run did NOT actually release the expired claim" 0 "$rc"

apply_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap --apply 2>&1); apply_rc=$?
check_rc "files: reap --apply exits 0" 0 "$apply_rc"
check_contains "files: reap --apply reports 'reaped' for the expired claim" "reaped: FIXOLD" "$apply_out"
check_contains "files: reap --apply sums up as 'Reaped <n> stale claim(s).'" "Reaped 1 stale claim(s)." "$apply_out"
(cd "$work" && "$claim" check FIXOLD) >/dev/null 2>&1; rc=$?
check_rc "files: reap --apply actually released the expired claim" 1 "$rc"
(cd "$work" && "$claim" check FIXACTIVE) >/dev/null 2>&1; rc=$?
check_rc "files: reap --apply left the within-lease claim alone" 0 "$rc"
check_contains "files: reap --apply wrote an audit log entry" "FIXOLD" "$(cat "$work/.claude/.claim-reap.log" 2>/dev/null)"
(cd "$work" && "$claim" release FIXACTIVE) >/dev/null 2>&1

# #211: the open-PR probe that decides whether an expired claim is still live
# asks the CODE repo (origin's owner/repo) -- on a fork gh's own default is the
# PARENT, which would answer for the wrong repository. The fixture's origin URL
# reads https://github.com/fork-owner/proj.git; insteadOf keeps the real
# fetch/push on the local bare repo. An origin with no slug stays unpinned.
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/FIXFORKOLD"
git -C "$work" remote set-url origin "https://github.com/fork-owner/proj.git"
git -C "$work" config "url.$origin.insteadOf" "https://github.com/fork-owner/proj.git"
: > "$gh_state/calls.log"
fork_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1); fork_rc=$?
check_rc "fork: reap dry-run exits 0" 0 "$fork_rc"
check_contains "fork: reap still reaches a verdict for the expired claim" "would reap: FIXFORKOLD" "$fork_out"
grep -q '^api repos/fork-owner/proj/pulls?state=open&per_page=100&page=1 ' "$gh_state/calls.log" 2>/dev/null \
    && report "fork: reap's open-PR probe reads REST repos/fork-owner/proj/pulls (LOOP210)" 0 \
    || report "fork: expected 'api repos/fork-owner/proj/pulls?state=open...' (calls: $(tr '\n' '|' < "$gh_state/calls.log"))" 1
grep -q '^pr ' "$gh_state/calls.log" 2>/dev/null \
    && report "fork: reap made no gh pr call (GraphQL) (calls: $(tr '\n' '|' < "$gh_state/calls.log"))" 1 \
    || report "fork: reap made no gh pr call (GraphQL)" 0
git -C "$work" config --unset "url.$origin.insteadOf"
git -C "$work" remote set-url origin "$origin"
git -C "$work" push -q origin ":refs/maxine-agents/claim/FIXFORKOLD"
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/FIXNOSLUGOLD"
: > "$gh_state/calls.log"
# shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the gh call log
out_nofork=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
grep -q '^api repos/{owner}/{repo} ' "$gh_state/calls.log" 2>/dev/null \
    && grep -q '^api repos/gh-resolved-owner/gh-resolved-repo/pulls?state=open' "$gh_state/calls.log" 2>/dev/null \
    && report "no-slug origin: gh's own placeholder resolution names the repo, then REST reads its pulls" 0 \
    || report "no-slug origin: expected the {owner}/{repo} resolution then a pulls read (calls: $(tr '\n' '|' < "$gh_state/calls.log"))" 1
git -C "$work" push -q origin ":refs/maxine-agents/claim/FIXNOSLUGOLD"

# LOOP210: the probe reads REST pulls. An open PR whose title names the claim keeps it active; a read
# that fails (or is truncated) is "cannot prove no open PR": skipped, never reaped.
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/FIXPROBE"
printf '[{"number":5,"title":"FIXPROBE: work in progress","body":null,"state":"open","merged_at":null,"user":{"login":"x"},"head":{"ref":"fixprobe-branch","sha":"abc","repo":{"full_name":"o/r"}},"base":{"ref":"main","sha":"def","repo":{"full_name":"o/r"}}}]\n' > "$gh_state/pulls.json"
probe_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap --apply 2>&1)
check_contains "LOOP210: an open PR titled for the claim keeps it active" "active (has open PR): FIXPROBE" "$probe_out"
(cd "$work" && "$claim" check FIXPROBE) >/dev/null 2>&1; rc=$?
check_rc "LOOP210: ...and the claim was not released" 0 "$rc"
printf '[]\n' > "$gh_state/pulls.json"
: > "$gh_state/pulls-fail"
fail_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap --apply 2>&1)
check_contains "LOOP210: a failed pulls read skips the claim (cannot prove no open PR)" "skipping FIXPROBE -- the open-PR lookup (REST) failed" "$fail_out"
(cd "$work" && "$claim" check FIXPROBE) >/dev/null 2>&1; rc=$?
check_rc "LOOP210: ...and the claim was not released on a failed read" 0 "$rc"
rm -f "$gh_state/pulls-fail"
# an unrelated open PR does not keep the claim: it is reaped
printf '[{"number":9,"title":"unrelated","body":null,"state":"open","merged_at":null,"user":{"login":"x"},"head":{"ref":"b","sha":"a","repo":{"full_name":"o/r"}},"base":{"ref":"main","sha":"d","repo":{"full_name":"o/r"}}}]\n' > "$gh_state/pulls.json"
cap_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "LOOP210: an open PR that does not name the claim leaves it reapable" "would reap: FIXPROBE" "$cap_out"
# LOOP213: the read-everything limit is DERIVED from the page cap (devloop_pr_rest_all_limit = pages * 100 + 1), so a
# list longer than the cap fails the STRICT read instead of ending quietly -- here 150 open PRs, none naming the claim,
# with a cap of one page: the claim is skipped ("cannot prove no open PR"), not reaped on a partial list
jq -n -c '[range(100; 250) | {number: ., title: "unrelated \(.)", body: null, state: "open", merged_at: null, user: {login: "x"}, head: {ref: "b\(.)", sha: "a", repo: {full_name: "o/r"}}, base: {ref: "main", sha: "d", repo: {full_name: "o/r"}}}]' > "$gh_state/pulls.json"
capped_out=$(cd "$work" && MAXINE_AGENTS_PR_MAXPAGES=1 FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap --apply 2>&1)
check_contains "LOOP213: a strict read capped at one page with 150 open PRs skips the claim (rc, not a short list)" "skipping FIXPROBE -- the open-PR lookup (REST) failed" "$capped_out"
(cd "$work" && "$claim" check FIXPROBE) >/dev/null 2>&1; rc=$?
check_rc "LOOP213: ...and the claim was not released on a capped read" 0 "$rc"
wide_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "LOOP213: the same 150 PRs under the default cap (100 pages) are read whole: the claim is reapable" "would reap: FIXPROBE" "$wide_out"
printf '[{"number":9,"title":"unrelated","body":null,"state":"open","merged_at":null,"user":{"login":"x"},"head":{"ref":"b","sha":"a","repo":{"full_name":"o/r"}},"base":{"ref":"main","sha":"d","repo":{"full_name":"o/r"}}}]\n' > "$gh_state/pulls.json"
git -C "$work" push -q origin ":refs/maxine-agents/claim/FIXPROBE"
# whole-token match: a stale FIXPROBE1 claim is NOT kept alive by an open FIXPROBE10 PR (title, body or head ref)
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/FIXPROBE1"
printf '[{"number":6,"title":"FIXPROBE10: other card","body":"mentions fixprobe12","state":"open","merged_at":null,"user":{"login":"x"},"head":{"ref":"fixprobe10-branch","sha":"a","repo":{"full_name":"o/r"}},"base":{"ref":"main","sha":"d","repo":{"full_name":"o/r"}}}]\n' > "$gh_state/pulls.json"
coll_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "LOOP210: an open FIXPROBE10 PR does not keep a stale FIXPROBE1 claim alive" "would reap: FIXPROBE1" "$coll_out"
printf '[{"number":7,"title":"fix: card","body":"Refs FIXPROBE1.","state":"open","merged_at":null,"user":{"login":"x"},"head":{"ref":"b","sha":"a","repo":{"full_name":"o/r"}},"base":{"ref":"main","sha":"d","repo":{"full_name":"o/r"}}}]\n' > "$gh_state/pulls.json"
coll_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "LOOP210: ...while a PR naming exactly FIXPROBE1 (in its body) keeps it" "active (has open PR): FIXPROBE1" "$coll_out"
git -C "$work" push -q origin ":refs/maxine-agents/claim/FIXPROBE1"
# a claim ref whose id is not [A-Za-z0-9_-] (claim/A.1, sorting first) is skipped alone: the next claim
# still reaps, and nothing re-resolves the repo through gh's {owner}/{repo} placeholder
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/A.1"
git -C "$work" push -q origin "${old_tip}:refs/maxine-agents/claim/FIXPROBE2"
printf '[]\n' > "$gh_state/pulls.json"
git -C "$work" remote set-url origin "https://github.com/fork-owner/proj.git"
git -C "$work" config "url.$origin.insteadOf" "https://github.com/fork-owner/proj.git"
: > "$gh_state/calls.log"
bad_out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "LOOP210: a claim id outside [A-Za-z0-9_-] is skipped on its own" "skipping A.1 -- id is not" "$bad_out"
check_contains "LOOP210: ...and the next claim still reaps" "would reap: FIXPROBE2" "$bad_out"
grep -q 'repos/{owner}/{repo}' "$gh_state/calls.log"; rc=$?
check_rc "LOOP210: ...with no gh {owner}/{repo} re-resolution" 1 "$rc"
git -C "$work" config --unset "url.$origin.insteadOf"
git -C "$work" remote set-url origin "$origin"
git -C "$work" push -q origin ":refs/maxine-agents/claim/A.1"
git -C "$work" push -q origin ":refs/maxine-agents/claim/FIXPROBE2"
rm -f "$gh_state/pulls.json"

gh_old_sha="deadbeefoldclaim000000000000000000000001"
printf '%s' "claim GHOLD by test-host/test-user at 2000-01-01T00:00:00Z (lease 6h)" > "$gh_state/commits/$gh_old_sha.msg"
printf '%s' "$gh_old_sha" > "$gh_state/refs/claim-GHOLD"

gh_dry_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1); gh_dry_rc=$?
check_rc "gh-repo: reap dry-run exits 0" 0 "$gh_dry_rc"
check_contains "gh-repo: reap dry-run reports 'would reap' for the expired gh-backed claim" "would reap: GHOLD" "$gh_dry_out"
[ -f "$gh_state/refs/claim-GHOLD" ] \
    && report "gh-repo: reap dry-run did NOT actually release the expired claim" 0 \
    || report "gh-repo: reap dry-run should not have released claim-GHOLD" 1

gh_apply_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap --apply 2>&1); gh_apply_rc=$?
check_rc "gh-repo: reap --apply exits 0" 0 "$gh_apply_rc"
check_contains "gh-repo: reap --apply reports 'reaped' for the expired gh-backed claim" "reaped: GHOLD" "$gh_apply_out"
[ -f "$gh_state/refs/claim-GHOLD" ] \
    && report "gh-repo: reap --apply actually released the expired claim" 1 \
    || report "gh-repo: reap --apply actually released the expired claim" 0

# =============================================================================
# F. Empty/uninitialized repo `ready`: rc0, both notices, empty stdout.
# =============================================================================
empty_repo="$tmp/empty-repo"
git init -q "$empty_repo"
git -C "$empty_repo" config user.email test@example.com
git -C "$empty_repo" config user.name "Smoke Test"

empty_out=$(cd "$empty_repo" && PATH="$MAXINE_AGENTS_PATH_SANS_GH" "$claim" ready 2>"$tmp/f-err.txt"); empty_rc=$?
check_rc "empty-repo: ready exits 0" 0 "$empty_rc"
check_contains "empty-repo: ready output is empty" "" "$empty_out"
[ -z "$empty_out" ] && report "empty-repo: ready stdout is truly empty" 0 || report "empty-repo: ready stdout should be empty (got: $empty_out)" 1
check_contains "empty-repo: ready notices gh is absent" "gh not found" "$(cat "$tmp/f-err.txt")"
check_contains "empty-repo: ready notices no kanban plane initialized" "no kanban plane initialized" "$(cat "$tmp/f-err.txt")"

# =============================================================================
# G. gh-absent auto-degrade on an INITIALIZED repo: `ready` must still
# LIST the ready card via the files fallback, not just go silently empty.
#
# A fixture DISTINCT from $work: $work's .claude/maxine-agents.json already pins
# kanban.source=files explicitly (section A onward relies on that), so
# stripping gh from PATH there resolves "files" via ordinary config
# precedence -- the gh-absent DEGRADE branch never actually fires. This
# fixture has NO kanban.source configured at all, so it resolves the
# built-in "issues" default first, and only THEN degrades because gh is
# missing -- the actual code path this section means to exercise.
# =============================================================================
degrade_origin="$tmp/degrade-origin.git"
degrade_repo="$tmp/degrade-work"
git init -q --bare "$degrade_origin"
git init -q "$degrade_repo"
git -C "$degrade_repo" config user.email test@example.com
git -C "$degrade_repo" config user.name "Smoke Test"
git -C "$degrade_repo" config commit.gpgsign false
git -C "$degrade_repo" remote add origin "$degrade_origin"
mkcard "$degrade_repo" backlog "DEG1-x.md" DEG1 "" ""
git -C "$degrade_repo" add -A
git -C "$degrade_repo" commit -q -m init
git -C "$degrade_repo" push -q origin HEAD:main
git -C "$degrade_repo" fetch -q origin main

degrade_out=$(cd "$degrade_repo" && PATH="$MAXINE_AGENTS_PATH_SANS_GH" "$claim" ready 2>"$tmp/g-err.txt"); degrade_rc=$?
check_rc "gh-absent degrade (initialized repo): ready exits 0" 0 "$degrade_rc"
check_contains "gh-absent degrade: notice names the degrade" "degrading to --source=files" "$(cat "$tmp/g-err.txt")"
check_contains "gh-absent degrade: ready still lists the actionable card via files" "DEG1" "$degrade_out"

# =============================================================================
# H. Zero gh calls in a pure files-backend session: stage/claim/move/release
# with KANBAN_SOURCE=files and no CLAIM_GH_REPO, even with a working `gh` on
# PATH -- calls.log must stay empty.
# =============================================================================
zero_state="$tmp/zero-gh-state"
zero_bin="$tmp/zero-gh-bin"
make_fake_gh "$zero_bin" "$zero_state" >/dev/null

zero_repo_origin="$tmp/zero-origin.git"
zero_repo="$tmp/zero-work"
git init -q --bare "$zero_repo_origin"
git init -q "$zero_repo"
git -C "$zero_repo" config user.email test@example.com
git -C "$zero_repo" config user.name "Smoke Test"
git -C "$zero_repo" config commit.gpgsign false
git -C "$zero_repo" remote add origin "$zero_repo_origin"
mkdir -p "$zero_repo/kanban/backlog" "$zero_repo/kanban/staged" "$zero_repo/kanban/in-progress" "$zero_repo/kanban/review" "$zero_repo/kanban/done" "$zero_repo/.claude"
printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$zero_repo/.claude/maxine-agents.json"
: > "$zero_repo/README.md"
git -C "$zero_repo" add -A
git -C "$zero_repo" commit -q -m init
git -C "$zero_repo" push -q origin HEAD:main
git -C "$zero_repo" fetch -q origin main

cat > "$tmp/ZEROG1-x.md" <<'CARDEOF'
---
id: ZEROG1
---
# ZEROG1 -- zero-gh-calls fixture
CARDEOF

(cd "$zero_repo" && KANBAN_SOURCE=files FAKE_GH_STATE_DIR="$zero_state" PATH="$zero_bin:$PATH" \
    "$kanban_sh" stage "$tmp/ZEROG1-x.md" backlog --source=files) >/dev/null 2>&1
(cd "$zero_repo" && KANBAN_SOURCE=files FAKE_GH_STATE_DIR="$zero_state" PATH="$zero_bin:$PATH" \
    "$claim" claim ZEROG1) >/dev/null 2>&1
(cd "$zero_repo" && KANBAN_SOURCE=files FAKE_GH_STATE_DIR="$zero_state" PATH="$zero_bin:$PATH" \
    "$kanban_sh" move ZEROG1 "done" --source=files) >/dev/null 2>&1
(cd "$zero_repo" && KANBAN_SOURCE=files FAKE_GH_STATE_DIR="$zero_state" PATH="$zero_bin:$PATH" \
    "$claim" release ZEROG1) >/dev/null 2>&1

if [ -f "$zero_repo/kanban/done/ZEROG1-x.md" ]; then
    report "zero-gh: stage->claim->move->release session actually landed ZEROG1 in done/" 0
else
    report "zero-gh: ZEROG1 should have landed in kanban/done/" 1
fi
calls_log_content=""
[ -f "$zero_state/calls.log" ] && calls_log_content=$(cat "$zero_state/calls.log")
if [ -z "$calls_log_content" ]; then
    report "zero-gh: a pure files-backend session makes ZERO gh calls (calls.log empty/absent)" 0
else
    report "zero-gh: expected an empty calls.log, got: [$calls_log_content]" 1
fi

# ---------------------------------------------------------------------------
# LOOP154: a remote that refuses deletes AND refuses to move a claim ref (it
# accepts the claim's create) makes release fail LOUDLY -- the card and the
# reason on stderr, rc 1, the claim still held -- instead of exiting 1 with no
# word. (LOOP168: a remote that refuses only the delete takes a tombstone --
# section T above; this one refuses the tombstone push too.)
nd_origin="$tmp/nodelete.git"; nd_work="$tmp/nodelete-work"
git init -q --bare "$nd_origin"
cat > "$nd_origin/hooks/pre-receive" <<'HOOK'
#!/bin/sh
while read old new ref; do
    case "$new" in
        0000000000000000000000000000000000000000) printf '\033]0;t\007\033[2J\033[31mdeletes are not allowed here\033[0m\r\n' >&2; exit 1 ;;
    esac
    case "$old:$ref" in
        0000000000000000000000000000000000000000:*) ;;
        *:refs/maxine-agents/claim/*) echo "claim refs are not movable here" >&2; exit 1 ;;
    esac
done
exit 0
HOOK
chmod +x "$nd_origin/hooks/pre-receive"
git init -q "$nd_work"
git -C "$nd_work" config user.email test@example.com; git -C "$nd_work" config user.name t; git -C "$nd_work" config commit.gpgsign false
mkdir -p "$nd_work/.claude"; printf '{}' > "$nd_work/.claude/maxine-agents.json"
git -C "$nd_work" commit -q --allow-empty -m root
git -C "$nd_work" remote add origin "$nd_origin"
# what a claude.ai cloud container's gitconfig sets: git then leads a
# delete-only push's stderr with a recovered "--negotiate-only" fatal
git -C "$nd_work" config push.negotiate true
# git 2.56 and later print a server's control characters as visible text unless this is set, so the
# stripper under test would never see the raw bytes; an older git ignores the unknown key
git -C "$nd_work" config sideband.allowControlCharacters true
git -C "$nd_work" push -q origin HEAD:main
(cd "$nd_work" && "$claim" claim NODEL1) >/dev/null 2>&1
nd_stdout=$(cd "$nd_work" && "$claim" release NODEL1 2>"$tmp/nd.err"); nd_rc=$?
nd_out=$(cat "$tmp/nd.err")
[ -z "$nd_stdout" ] && report "LOOP154: ...the reason goes to stderr, stdout stays empty" 0 || report "LOOP154: stdout was '$nd_stdout'" 1
check_rc "LOOP154: release refused by the remote exits 1" 1 "$nd_rc"
check_contains "LOOP154: ...naming the card" "release failed for NODEL1" "$nd_out"
check_contains "LOOP154: ...with the remote's reason, escapes removed" "NODEL1: remote: deletes are not allowed here;" "$nd_out"
case "$nd_out" in
    *"$(printf '\033')"*|*"$(printf '\r')"*) report "LOOP154: ...with the remote's control bytes stripped" 1 ;;
    *) report "LOOP154: ...with the remote's control bytes stripped" 0 ;;
esac
(cd "$nd_work" && "$claim" check NODEL1) >/dev/null 2>&1; nd_chk=$?
check_rc "LOOP154: ...and the claim is still held" 0 "$nd_chk"
# ...and an unreachable origin falls back to git's fatal line, never a warning
git -C "$nd_work" remote set-url origin "$tmp/no-such-origin.git"
nd_out2=$(cd "$nd_work" && "$claim" release NODEL1 2>&1); nd_rc2=$?
check_rc "LOOP154: release against an unreachable origin exits 1" 1 "$nd_rc2"
check_contains "LOOP154: ...naming git's fatal line (LOOP168: the read before the release reports it)" "release: cannot read claim/NODEL1 on origin: fatal: " "$nd_out2"

# =============================================================================
# T. LOOP168: a release survives a refused ref delete. On a host whose git
# proxy refuses a push that DELETES a ref (HTTP 403) while creates and
# force-updates work, release force-updates the claim ref to a TOMBSTONE
# instead -- a commit on the empty tree whose message starts `released <id> by
# <holder> at <ISO>` -- and every reader treats a tombstoned ref as unclaimed.
# A pre-receive hook in the bare remote that refuses deletes is the fixture's switch.
# =============================================================================
tb_origin="$tmp/tomb-origin.git"
tb_work="$tmp/tomb-work"
git init -q --bare "$tb_origin"
git init -q "$tb_work"
git -C "$tb_work" config user.email test@example.com
git -C "$tb_work" config user.name "Smoke Test"
git -C "$tb_work" config commit.gpgsign false
git -C "$tb_work" remote add origin "$tb_origin"
mkdir -p "$tb_work/kanban/backlog" "$tb_work/kanban/staged" "$tb_work/kanban/in-progress" "$tb_work/kanban/review" "$tb_work/kanban/done" "$tb_work/.claude"
printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$tb_work/.claude/maxine-agents.json"
mkcard "$tb_work" backlog "TBCARD-x.md" TBCARD "" ""
git -C "$tb_work" add -A
git -C "$tb_work" commit -q -m init
git -C "$tb_work" push -q origin HEAD:main
git -C "$tb_work" fetch -q origin main

tb_empty_tree=$(git -C "$tb_origin" hash-object -w -t tree /dev/null)
# receive.denyDeletes guards only refs/heads/, so a pre-receive hook refuses the delete of any ref
tb_deny()  {
    printf '%s\n' '#!/bin/sh' 'while read old new ref; do' \
        '    [ "$new" = 0000000000000000000000000000000000000000 ] && [ "$old" != "$new" ] && { echo "deletes are not allowed here" >&2; exit 1; }' \
        'done' 'exit 0' > "$tb_origin/hooks/pre-receive"
    chmod +x "$tb_origin/hooks/pre-receive"
}
tb_allow() { rm -f "${tb_origin:?}/hooks/pre-receive"; }
tb_cc()    { (cd "$tb_work" && "$claim" "$@"); }
tb_subject() { git -C "$tb_origin" log -1 --format=%s "refs/maxine-agents/claim/$1" 2>/dev/null; }
tb_sha()     { git -C "$tb_origin" rev-parse -q --verify "refs/maxine-agents/claim/$1" 2>/dev/null; }
tb_present() { [ -n "$(tb_sha "$1")" ]; }
tb_iso_re='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
# tb_plant <id> <message> -- point the claim ref at a hand-made claim commit on the empty tree
tb_plant() {
    local c
    c=$(git -C "$tb_origin" commit-tree "$tb_empty_tree" -m "$2")
    git -C "$tb_origin" update-ref "refs/maxine-agents/claim/$1" "$c"
    printf '%s' "$c"
}
# a rival moves the claim ref between a claimer's read and its --force-with-lease push
tb_real_git=$(command -v git)
tb_shim="$tmp/tb-shim"
mkdir -p "$tb_shim"
cat > "$tb_shim/git" <<'SHIMEOF'
#!/bin/bash
if [ -f "${TB_RACE_FLAG:-/nonexistent}" ]; then
    for a in "$@"; do
        case "$a" in
            --force-with-lease=refs/maxine-agents/claim/"$TB_RACE_ID":*)
                n=$(cat "$TB_RACE_SKIPFILE" 2>/dev/null || echo 0)
                if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$TB_RACE_SKIPFILE"; continue; fi
                rm -f "$TB_RACE_FLAG"
                "$TB_REAL_GIT" -C "$TB_RACE_ORIGIN" update-ref "refs/maxine-agents/claim/$TB_RACE_ID" "$TB_RACE_SHA"
                ;;
        esac
    done
fi
exec "$TB_REAL_GIT" "$@"
SHIMEOF
chmod +x "$tb_shim/git"
tb_race() { # tb_race <id> <rival-sha> <claim-card args...>
    local rid="$1" rsha="$2"
    shift 2
    : > "$tmp/tb-race.flag"
    printf '%s' "${TB_SKIP:-0}" > "$tmp/tb-race.skip"
    (cd "$tb_work" && TB_RACE_SKIPFILE="$tmp/tb-race.skip" TB_REAL_GIT="$tb_real_git" TB_RACE_FLAG="$tmp/tb-race.flag" TB_RACE_SHA="$rsha" \
        TB_RACE_ORIGIN="$tb_origin" TB_RACE_ID="$rid" PATH="$tb_shim:$PATH" "$claim" "$@")
}

# --- 1. refused delete -> tombstone (own claim) ------------------------------
tb_deny
tb_cc claim TB1 >/dev/null 2>&1
tb_live_sha=$(tb_sha TB1)
tb_holder=$(tb_subject TB1 | sed -n 's/^claim [^ ]* by \([^ ]*\) at.*/\1/p')
[ -n "$tb_holder" ]; check_rc "tombstone: fixture read the live claim's holder" 0 $?
tb_out=$(tb_cc release TB1 2>"$tmp/tb1.err"); tb_rc=$?
check_rc "tombstone: release with deletes refused exits 0" 0 "$tb_rc"
check_contains "tombstone: ...and says so" "released TB1 (tombstone: delete refused)" "$tb_out"
tb_present TB1; check_rc "tombstone: ...the ref is still on origin" 0 $?
[ "$(tb_sha TB1)" != "$tb_live_sha" ]; check_rc "tombstone: ...pointing at a new commit" 0 $?
printf '%s' "$(tb_subject TB1)" | grep -Eq "^released TB1 by ${tb_holder} at ${tb_iso_re}\$"
check_rc "tombstone: ...whose first line is 'released <id> by <holder> at <ISO>' (holder = the claim's identity)" 0 $?
[ "$(git -C "$tb_origin" rev-parse "refs/maxine-agents/claim/TB1^{tree}")" = "$tb_empty_tree" ]
check_rc "tombstone: ...a commit on the empty tree" 0 $?
[ -z "$(git -C "$tb_origin" log -1 --format=%P refs/maxine-agents/claim/TB1)" ]
check_rc "tombstone: ...with no parent" 0 $?

# --- 1b. the tombstone push is leased on the claim it read -------------------
tb_cc claim TB1L >/dev/null 2>&1
tb_rival=$(git -C "$tb_origin" commit-tree "$tb_empty_tree" -m "claim TB1L by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)")
tb_out=$(TB_SKIP=1 tb_race TB1L "$tb_rival" release TB1L 2>&1); tb_rc=$?
check_rc "tombstone: a release whose claim moved under it exits 1" 1 "$tb_rc"
check_contains "tombstone: ...naming the card" "release failed for TB1L" "$tb_out"
check_contains "tombstone: ...with the delete's reason AND the tombstone push's" "tombstone fallback failed" "$tb_out"
[ "$(tb_sha TB1L)" = "$tb_rival" ]; check_rc "tombstone: ...and the rival's claim is NOT clobbered" 0 $?
git -C "$tb_origin" update-ref -d refs/maxine-agents/claim/TB1L

# --- 2. deletes allowed -> unchanged -----------------------------------------
tb_allow
tb_cc claim TB2 >/dev/null 2>&1
tb_out=$(tb_cc release TB2 2>&1); tb_rc=$?
check_rc "tombstone: release with deletes allowed exits 0" 0 "$tb_rc"
[ "$tb_out" = "released TB2" ]; check_rc "tombstone: ...prints plain 'released TB2' (no tombstone note)" 0 $?
tb_present TB2; [ $? -ne 0 ]; check_rc "tombstone: ...and deletes the ref as before" 0 $?

# --- 3. readers --------------------------------------------------------------
tb_deny
tb_cc claim TB3 >/dev/null 2>&1
tb_cc claim TBCARD >/dev/null 2>&1
tb_cc claim TBLIVE >/dev/null 2>&1
tb_ready=$(tb_cc ready 2>/dev/null)
check_not_contains "readers: ready hides a card whose claim is live" "TBCARD" "$tb_ready"
tb_cc release TB3 >/dev/null 2>&1
tb_cc release TBCARD >/dev/null 2>&1
tb_present TB3; check_rc "readers: fixture has a tombstoned TB3" 0 $?
tb_out=$(tb_cc check TB3 2>&1); tb_rc=$?
check_rc "readers: check on a tombstone exits 1 (unclaimed)" 1 "$tb_rc"
[ -z "$tb_out" ]; check_rc "readers: ...and prints nothing" 0 $?
tb_list=$(tb_cc list 2>&1)
check_not_contains "readers: list omits a tombstone" "TB3:" "$tb_list"
check_contains "readers: ...and keeps the live claim" "TBLIVE:" "$tb_list"
tb_ready=$(tb_cc ready 2>/dev/null)
check_contains "readers: ready lists a card whose claim is a tombstone as pullable" "TBCARD" "$tb_ready"
tb_sum=$(cd "$tb_work" && . "$plugin_root/lib/session-id.sh" && . "$plugin_root/lib/claims-summary.sh" \
    && devloop_claims_summarize "$tb_list
TB3: released TB3 by some-host/some-user/some-sid at $(date -u +%FT%TZ)" "reap-cmd")
check_not_contains "readers: the Stop-hook summary omits a tombstone" "TB3" "$tb_sum"
check_contains "readers: ...and keeps the live claim" "TBLIVE" "$tb_sum"
tb_rec=$(cd "$tb_work" && "$plugin_root/scripts/swarm-lane.sh" recover 2>&1)
check_not_contains "readers: swarm-lane recover emits no release-candidate for a tombstone" "release-candidate TB3" "$tb_rec"
check_contains "readers: ...while a live journal-less claim still gets one" "release-candidate TBLIVE" "$tb_rec"
tb_cc release TBLIVE >/dev/null 2>&1

# --- 4. re-claim over a tombstone --------------------------------------------
tb_out=$(tb_cc claim TB3 2>&1); tb_rc=$?
check_rc "re-claim: claim over a tombstone succeeds" 0 "$tb_rc"
check_contains "re-claim: ...and reports the claim" "claimed TB3" "$tb_out"
case "$(tb_subject TB3)" in "claim TB3 by "*) report "re-claim: ...the ref is a live claim again" 0 ;; *) report "re-claim: ref subject is '$(tb_subject TB3)'" 1 ;; esac
tb_cc check TB3 >/dev/null 2>&1; check_rc "re-claim: ...and check sees it claimed" 0 $?
tb_cc release TB3 >/dev/null 2>&1
tb_cc claim TB4 >/dev/null 2>&1
tb_cc release TB4 >/dev/null 2>&1
tb_rival=$(git -C "$tb_origin" commit-tree "$tb_empty_tree" -m "claim TB4 by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)")
tb_out=$(tb_race TB4 "$tb_rival" claim TB4 2>&1); tb_rc=$?
check_rc "re-claim: the loser of a race over one tombstone exits 1" 1 "$tb_rc"
check_contains "re-claim: ...with the existing LOST RACE text" "LOST RACE or already claimed" "$tb_out"
[ "$(tb_sha TB4)" = "$tb_rival" ]; check_rc "re-claim: ...and the winner's claim stands" 0 $?
git -C "$tb_origin" update-ref -d refs/maxine-agents/claim/TB4

# --- 5. heartbeat / adopt on a tombstone -------------------------------------
tb_cc claim TB5 >/dev/null 2>&1
tb_cc release TB5 >/dev/null 2>&1
for tb_verb in heartbeat adopt; do
    tb_out=$(tb_cc "$tb_verb" TB5 2>&1); tb_rc=$?
    check_rc "tombstone: $tb_verb on a tombstone exits 1" 1 "$tb_rc"
    check_contains "tombstone: ...saying 'not claimed'" "not claimed" "$tb_out"
    [ "$(printf '%s\n' "$tb_out" | wc -l | tr -d ' ')" = 1 ]; check_rc "tombstone: ...in one line" 0 $?
done
case "$(tb_subject TB5)" in "released TB5 by "*) report "tombstone: ...and leaves the tombstone alone" 0 ;; *) report "tombstone: $tb_verb rewrote the tombstone: '$(tb_subject TB5)'" 1 ;; esac

# --- 6. reap -----------------------------------------------------------------
# tombstones present now: TB1, TB3 (re-released), TB5, TBCARD (dry-run lists, --apply deletes where allowed)
tb_count_tombs() {
    git -C "$tb_origin" for-each-ref 'refs/maxine-agents/claim/' --format='%(subject)' | grep -c '^released ' || true
}
tb_ntomb=$(tb_count_tombs)
[ "$tb_ntomb" -ge 3 ]; check_rc "reap: fixture holds several tombstones" 0 $?
tb_out=$(cd "$tb_work" && "$claim" reap 2>&1); tb_rc=$?
check_rc "reap: dry-run exits 0" 0 "$tb_rc"
check_contains "reap: dry-run lists tombstones under their own heading" "tombstones (released claims" "$tb_out"
check_contains "reap: ...naming each" "would delete tombstone: TB1" "$tb_out"
[ "$(tb_count_tombs)" = "$tb_ntomb" ]; check_rc "reap: dry-run deleted nothing" 0 $?
tb_out=$(cd "$tb_work" && "$claim" reap --apply 2>&1); tb_rc=$?
check_rc "reap: --apply with deletes refused exits 0" 0 "$tb_rc"
check_contains "reap: ...says the tombstones are kept" "${tb_ntomb} tombstone(s) kept: delete refused" "$tb_out"
[ "$(printf '%s\n' "$tb_out" | grep -c 'kept: delete refused')" = 1 ]; check_rc "reap: ...once" 0 $?
[ "$(tb_count_tombs)" = "$tb_ntomb" ]; check_rc "reap: ...and leaves them" 0 $?
tb_allow
tb_out=$(cd "$tb_work" && "$claim" reap --apply 2>&1); tb_rc=$?
check_rc "reap: --apply with deletes allowed exits 0" 0 "$tb_rc"
check_contains "reap: ...reports the tombstones reaped" "reaped ${tb_ntomb} tombstone(s)" "$tb_out"
[ "$(tb_count_tombs)" = 0 ]; check_rc "reap: ...and deletes them" 0 $?
# a stale LIVE claim whose delete is refused is tombstoned by reap --apply (needs gh to prove no open PR)
tb_deny
tb_plant TBOLD "claim TBOLD by test-host/test-user at 2000-01-01T00:00:00Z (lease 6h)" >/dev/null
tb_out=$(cd "$tb_work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap --apply 2>&1); tb_rc=$?
check_rc "reap: --apply on a stale claim with deletes refused exits 0" 0 "$tb_rc"
check_contains "reap: ...reaps it" "reaped: TBOLD" "$tb_out"
printf '%s' "$(tb_subject TBOLD)" | grep -Eq "^released TBOLD by ${tb_holder} at ${tb_iso_re} \(was test-host/test-user\)\$"
check_rc "reap: ...by tombstoning it, naming the reaper and the stale holder" 0 $?
tb_cc check TBOLD >/dev/null 2>&1; check_rc "reap: ...so it reads unclaimed" 1 $?
tb_allow
(cd "$tb_work" && "$claim" reap --apply) >/dev/null 2>&1

# --- 7. --force release of another session's claim ---------------------------
tb_deny
tb_plant TB7 "claim TB7 by elsewhere/other-user/sid7 at $(date -u +%FT%TZ) (lease 6h)" >/dev/null
tb_out=$(tb_cc release TB7 --force 2>&1); tb_rc=$?
check_rc "force: release --force of another session's claim with deletes refused exits 0" 0 "$tb_rc"
check_contains "force: ...tombstoned" "released TB7 (tombstone: delete refused)" "$tb_out"
printf '%s' "$(tb_subject TB7)" | grep -Eq "^released TB7 by ${tb_holder} at ${tb_iso_re} \(was elsewhere/other-user/sid7\)\$"
check_rc "force: ...naming the releaser and the holder it was" 0 $?
tb_allow
tb_plant TB7B "claim TB7B by elsewhere/other-user/sid7 at $(date -u +%FT%TZ) (lease 6h)" >/dev/null
tb_cc release TB7B --force >/dev/null 2>&1
tb_present TB7B; [ $? -ne 0 ]; check_rc "force: with deletes allowed it deletes another session's claim as before" 0 $?
git -C "$tb_origin" update-ref -d refs/maxine-agents/claim/TB7

# --- 8. CLAIM_GH_REPO backend ------------------------------------------------
ghc() { (cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" "$@"); }
gh_msg1() { head -1 "$gh_state/commits/$(cat "$gh_state/refs/claim-$1").msg" 2>/dev/null; }
gh_empty_tree="4b825dc642cb6eb9a060e54bf8d69288fbee4904"
: > "$gh_state/refs-delete-fail"
ghc claim GHT1 >/dev/null 2>&1
gh_live_sha=$(cat "$gh_state/refs/claim-GHT1")
: > "$gh_state/calls.log"
tb_out=$(ghc release GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: release with the DELETE refused exits 0" 0 "$tb_rc"
check_contains "gh-repo tombstone: ...and says so" "released GHT1 (tombstone: delete refused)" "$tb_out"
tb_calls=$(cat "$gh_state/calls.log")
check_contains "gh-repo tombstone: ...creating the empty tree with POST git/trees" "api -X POST repos/fake-owner/fake-repo/git/trees --input -" "$tb_calls"
[ "$(cat "$gh_state/last-tree-body")" = '{"tree":[]}' ]; check_rc "gh-repo tombstone: ...from the body {\"tree\":[]}" 0 $?
check_contains "gh-repo tombstone: ...a commit through POST git/commits" "api repos/fake-owner/fake-repo/git/commits -f message=released GHT1 by " "$tb_calls"
check_contains "gh-repo tombstone: ...and a PATCH of the claim ref" "api -X PATCH repos/fake-owner/fake-repo/git/refs/maxine-agents/claim/GHT1" "$tb_calls"
check_contains "gh-repo tombstone: ...after creating the claim's turn on the sha it read (the API's one atomic write)" "api repos/fake-owner/fake-repo/git/refs -f ref=refs/maxine-agents/claim-turn/GHT1/${gh_live_sha} -f sha=" "$tb_calls"
check_contains "gh-repo tombstone: ...the turn a commit that records when it was taken" "git/commits -f message=turn GHT1 ${gh_live_sha} at " "$tb_calls"
check_not_contains "gh-repo tombstone: ...never relying on force=false (GitHub ignores it outside refs/heads/)" "force=false" "$tb_calls"
check_contains "gh-repo tombstone: ...and deleting the turn afterwards" "api -X DELETE repos/fake-owner/fake-repo/git/refs/maxine-agents/claim-turn/GHT1/${gh_live_sha}" "$tb_calls"
[ -z "$(ls "$gh_state/refs/other" 2>/dev/null)" ]; check_rc "gh-repo tombstone: ...so no turn ref is left" 0 $?
printf '%s' "$(gh_msg1 GHT1)" | grep -Eq "^released GHT1 by [^ ]+ at ${tb_iso_re}\$"
check_rc "gh-repo tombstone: ...the ref's commit message is 'released <id> by <holder> at <ISO>'" 0 $?
[ "$(cat "$gh_state/commits/$(cat "$gh_state/refs/claim-GHT1").tree")" = "$gh_empty_tree" ]
check_rc "gh-repo tombstone: ...on the empty tree" 0 $?
[ "$(cat "$gh_state/commits/$(cat "$gh_state/refs/claim-GHT1").parents")" = "$gh_live_sha" ]
check_rc "gh-repo tombstone: ...a child of the claim it releases" 0 $?
tb_out=$(ghc check GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: check exits 1" 1 "$tb_rc"
[ -z "$tb_out" ]; check_rc "gh-repo tombstone: ...printing nothing" 0 $?
check_not_contains "gh-repo tombstone: list omits it" "GHT1:" "$(ghc list 2>&1)"
tb_out=$(ghc heartbeat GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: heartbeat exits 1" 1 "$tb_rc"
check_contains "gh-repo tombstone: ...saying 'not claimed'" "not claimed" "$tb_out"
tb_out=$(ghc adopt GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: adopt exits 1" 1 "$tb_rc"
check_contains "gh-repo tombstone: ...saying 'not claimed'" "not claimed" "$tb_out"
[ "$(printf '%s\n' "$tb_out" | wc -l | tr -d ' ')" = 1 ]; check_rc "gh-repo tombstone: ...in one line" 0 $?
tb_dry=$(ghc reap 2>&1)
check_contains "gh-repo tombstone: reap dry-run lists the tombstone" "would delete tombstone: GHT1" "$tb_dry"
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo tombstone: reap --apply with the DELETE refused keeps it, once" "1 tombstone(s) kept: delete refused" "$tb_out"
[ -f "$gh_state/refs/claim-GHT1" ]; check_rc "gh-repo tombstone: ...and the ref is still there" 0 $?
# claim over the tombstone: a child of the tombstone, written while holding the tombstone's turn
gh_tomb_sha=$(cat "$gh_state/refs/claim-GHT1")
tb_out=$(ghc claim GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: claim over a tombstone succeeds" 0 "$tb_rc"
check_contains "gh-repo tombstone: ...and reports the claim" "claimed GHT1" "$tb_out"
case "$(gh_msg1 GHT1)" in "claim GHT1 by "*) report "gh-repo tombstone: ...the ref is a live claim again" 0 ;; *) report "gh-repo tombstone: ref message is '$(gh_msg1 GHT1)'" 1 ;; esac
[ "$(cat "$gh_state/commits/$(cat "$gh_state/refs/claim-GHT1").parents")" = "$gh_tomb_sha" ]
check_rc "gh-repo tombstone: ...a child of the tombstone (the claimer holds its turn on it)" 0 $?
# the API refuses an empty tree: the tombstone sits on the default branch's base tree instead
: > "$gh_state/trees-refuse-empty"
tb_out=$(ghc release GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: release still tombstones when the API refuses an empty tree" 0 "$tb_rc"
[ "$(cat "$gh_state/commits/$(cat "$gh_state/refs/claim-GHT1").tree")" = "$(cat "$gh_state/commits/HEAD-tree" 2>/dev/null || echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)" ]
check_rc "gh-repo tombstone: ...on the base tree of the default branch's head" 0 $?
rm -f "$gh_state/trees-refuse-empty"
# the loser of a race over one tombstone: the rival created the tombstone's turn first
rival_sha="deadbeefrivalclaim00000000000000000000001"
printf '%s' "claim GHT1 by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)" > "$gh_state/commits/$rival_sha.msg"
gh_tomb_sha=$(cat "$gh_state/refs/claim-GHT1")
# gh_plant_turn <id> <sha> <age-seconds> -- another session's turn on claim <id> at <sha>, taken <age> ago
gh_plant_turn() {
    gpt_obj="feedfaceturn$(printf '%s' "$1$2$3" | shasum | cut -c1-28)"
    printf 'turn %s %s at %s' "$1" "$2" "$(( $(date -u +%s) - $3 ))" > "$gh_state/commits/${gpt_obj}.msg"
    mkdir -p "$gh_state/refs/other"
    printf '%s' "$gpt_obj" > "$gh_state/refs/other/maxine-agents%claim-turn%${1}%${2}"
}
gh_plant_turn GHT1 "$gh_tomb_sha" 10
tb_out=$(ghc claim GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: the loser of a race over a tombstone exits 1" 1 "$tb_rc"
check_contains "gh-repo tombstone: ...with the LOST RACE text" "LOST RACE or already claimed" "$tb_out"
[ "$(cat "$gh_state/refs/claim-GHT1")" = "$gh_tomb_sha" ]; check_rc "gh-repo tombstone: ...and writes nothing over the rival's turn" 0 $?
# reap reports a turn on the claim's current sha and leaves it; one on a sha the claim has left goes
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo turn: reap --apply keeps a turn on the claim's current sha" "turn kept: claim/GHT1" "$tb_out"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHT1%${gh_tomb_sha}" ]; check_rc "gh-repo turn: ...the turn is still there" 0 $?
# the rival's write lands
printf '%s' "$rival_sha" > "$gh_state/refs/claim-GHT1"
tb_out=$(ghc reap 2>&1)
check_contains "gh-repo turn: a dry run lists a turn the claim has left" "would delete a stale turn: refs/maxine-agents/claim-turn/GHT1/${gh_tomb_sha}" "$tb_out"
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo turn: reap --apply deletes it" "deleted a stale turn: refs/maxine-agents/claim-turn/GHT1/${gh_tomb_sha}" "$tb_out"
[ -z "$(ls "$gh_state/refs/other" 2>/dev/null)" ]; check_rc "gh-repo turn: ...and no turn ref is left" 0 $?
# a turn a stopped session left on the claim's CURRENT sha expires: past the bound reap deletes it
ghc claim GHTX >/dev/null 2>&1
ghtx_sha=$(cat "$gh_state/refs/claim-GHTX")
gh_plant_turn GHTX "$ghtx_sha" 400
ghc heartbeat GHTX >/dev/null 2>&1; check_rc "gh-repo turn expiry: a left turn blocks the heartbeat" 1 $?
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo turn expiry: reap --apply deletes a turn on the current sha older than the bound" "deleted a stale turn: refs/maxine-agents/claim-turn/GHTX/${ghtx_sha}" "$tb_out"
ghc heartbeat GHTX >/dev/null 2>&1; check_rc "gh-repo turn expiry: ...after which the heartbeat succeeds" 0 $?
ghtx_sha=$(cat "$gh_state/refs/claim-GHTX")
gh_plant_turn GHTX "$ghtx_sha" 10
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo turn expiry: a fresh turn on the current sha is kept" "turn kept: claim/GHTX is still at the sha its turn names, and the turn is fresh" "$tb_out"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}" ]; check_rc "gh-repo turn expiry: ...the fresh turn is still there" 0 $?
# reap judges a turn on reads that answered: a failing GET of the claim ref keeps an in-use turn
: > "$gh_state/ref-get-fail"
tb_out=$(ghc reap --apply 2>&1)
rm -f "$gh_state/ref-get-fail"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}" ]; check_rc "gh-repo turn: a failing claim GET does not delete an in-use turn" 0 $?
gh_plant_turn GHTX "$ghtx_sha" 400
: > "$gh_state/claim-list-fail"
tb_out=$(ghc reap --apply 2>&1)
rm -f "$gh_state/claim-list-fail"
check_contains "gh-repo turn: a failed claim listing skips the turn check" "turns not checked: the claim listing failed" "$tb_out"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}" ]; check_rc "gh-repo turn: ...and keeps even an aged turn" 0 $?
rm -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}"
# a turn on a sha the claim has left, timed after the listing, is another session's write in flight
gh_plant_turn GHT1 "$gh_tomb_sha" -30
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo turn: a turn made after the listing is kept" "turn kept: refs/maxine-agents/claim-turn/GHT1/${gh_tomb_sha} was made after the claims were listed" "$tb_out"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHT1%${gh_tomb_sha}" ]; check_rc "gh-repo turn: ...the turn is still there" 0 $?
rm -f "$gh_state/refs/other/maxine-agents%claim-turn%GHT1%${gh_tomb_sha}"
# a turn whose commit carries no time is kept and reported, never judged
printf '%s' "$ghtx_sha" > "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}"
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo turn: an untimed turn on the claim's sha is kept" "turn kept: refs/maxine-agents/claim-turn/GHTX/${ghtx_sha} carries no readable time" "$tb_out"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}" ]; check_rc "gh-repo turn: ...the untimed turn is still there" 0 $?
# a time with a leading zero is no epoch (bash would read it as octal): untimed
printf 'turn GHTX %s at 0999' "$ghtx_sha" > "$gh_state/commits/feedfaceturnzero000000000000000000000000.msg"
printf '%s' "feedfaceturnzero000000000000000000000000" > "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}"
tb_out=$(ghc reap --apply 2>&1); tb_rc=$?
check_rc "gh-repo turn: a turn timed 0999 leaves reap exiting 0" 0 "$tb_rc"
check_contains "gh-repo turn: ...reported as untimed" "turn kept: refs/maxine-agents/claim-turn/GHTX/${ghtx_sha} carries no readable time" "$tb_out"
[ -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}" ]; check_rc "gh-repo turn: ...and kept" 0 $?
rm -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTX%${ghtx_sha}"
ghc release GHTX >/dev/null 2>&1; check_rc "gh-repo turn expiry: release succeeds once the turn is gone" 0 $?
rm -f "$gh_state/refs/claim-GHTX"   # its tombstone would change the later tombstone counts
# a foreign LIVE claim: release refuses without --force and leaves the ref alone
printf '%s' "claim GHT1 by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)" > "$gh_state/commits/$rival_sha.msg"
tb_out=$(ghc release GHT1 2>&1); tb_rc=$?
check_rc "gh-repo holder: release of another session's live claim without --force exits 1" 1 "$tb_rc"
check_contains "gh-repo holder: ...saying whose it is" "not your claim: held by rival-host/rival-user/rival-sid (use --force)" "$tb_out"
[ "$(cat "$gh_state/refs/claim-GHT1")" = "$rival_sha" ]; check_rc "gh-repo holder: ...and the ref is untouched" 0 $?
# --force of another session's claim
tb_out=$(ghc release GHT1 --force 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: release --force of another session's claim exits 0" 0 "$tb_rc"
printf '%s' "$(gh_msg1 GHT1)" | grep -Eq "^released GHT1 by [^ ]+ at ${tb_iso_re} \(was rival-host/rival-user/rival-sid\)\$"
check_rc "gh-repo tombstone: ...naming the releaser and the holder it was" 0 $?
[ "$(cat "$gh_state/commits/$(cat "$gh_state/refs/claim-GHT1").parents")" = "$rival_sha" ]
check_rc "gh-repo tombstone: ...a child of the rival's claim" 0 $?
# deletes allowed again: reap --apply deletes the tombstones
tb_out=$(ghc release GHT1 2>&1)
case "$(gh_msg1 GHT1)" in "released GHT1 by "*) report "gh-repo tombstone: fixture has a tombstone to reap" 0 ;; *) report "gh-repo tombstone: ref message is '$(gh_msg1 GHT1)'" 1 ;; esac
rm -f "$gh_state/refs-delete-fail"
tb_out=$(ghc reap --apply 2>&1)
check_contains "gh-repo tombstone: reap --apply with deletes allowed reaps the tombstone" "reaped 1 tombstone(s)" "$tb_out"
[ -f "$gh_state/refs/claim-GHT1" ]; check_rc "gh-repo tombstone: ...and deletes the ref" 1 $?
# a release whose ref is gone has nothing to tombstone: the delete's error, exit 1
: > "$gh_state/refs-delete-fail"
tb_out=$(ghc release GHT1 2>&1); tb_rc=$?
check_rc "gh-repo tombstone: release of a ref that is not there exits 1" 1 "$tb_rc"
check_contains "gh-repo tombstone: ...naming the card" "release failed for GHT1" "$tb_out"
check_contains "gh-repo tombstone: ...and saying the ref is absent" "claim/GHT1 is absent" "$tb_out"
rm -f "$gh_state/refs-delete-fail"

# --- 9. every delete is leased on the sha it read ----------------------------
tb_wipe() {
    local r
    for r in $(git -C "$tb_origin" for-each-ref --format='%(refname)' refs/maxine-agents/claim/); do git -C "$tb_origin" update-ref -d "$r"; done
}
tb_mkrival() { git -C "$tb_origin" commit-tree "$tb_empty_tree" -m "claim $1 by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)"; }
# 9a. reap --apply: a tombstone re-claimed between the scan and the delete is NOT deleted
tb_wipe
tb_deny
tb_cc claim TBRC >/dev/null 2>&1
tb_cc release TBRC >/dev/null 2>&1
tb_allow
tb_rival=$(tb_mkrival TBRC)
tb_out=$(tb_race TBRC "$tb_rival" reap --apply 2>&1); tb_rc=$?
check_rc "lease: reap --apply exits 0" 0 "$tb_rc"
check_not_contains "lease: reap --apply does not report a re-claimed tombstone as reaped" "reaped 1 tombstone(s)" "$tb_out"
check_contains "lease: ...it says the tombstone moved since it was read" "1 tombstone(s) kept: moved since it was read" "$tb_out"
check_not_contains "lease: ...and not that the delete was refused" "kept: delete refused" "$tb_out"
[ "$(tb_sha TBRC)" = "$tb_rival" ]; check_rc "lease: ...and the rival's live claim stands" 0 $?
# 9b. a stale claim reap decided on, moved before its delete: the drop helper leases the delete on the sha it was handed
tb_wipe
tb_plant TBOLD2 "claim TBOLD2 by test-host/test-user at 2000-01-01T00:00:00Z (lease 6h)" >/dev/null
tb_rival=$(tb_mkrival TBOLD2)
tb_out=$( (PATH="$gh_bin:$PATH"; export FAKE_GH_STATE_DIR="$gh_state"; tb_race TBOLD2 "$tb_rival" reap --apply) 2>&1 )
check_contains "lease: reap --apply does not reap a stale claim that moved before its delete" "FAILED to reap: TBOLD2" "$tb_out"
check_contains "lease: ...saying it moved since it was read" "moved since it was read" "$tb_out"
[ "$(tb_sha TBOLD2)" = "$tb_rival" ]; check_rc "lease: ...and the rival's claim stands" 0 $?
# 9c. release: the delete is leased on the claim it read (deletes allowed here)
tb_wipe
tb_cc claim TBRL >/dev/null 2>&1
tb_rival=$(tb_mkrival TBRL)
tb_out=$(tb_race TBRL "$tb_rival" release TBRL 2>&1); tb_rc=$?
check_rc "lease: release whose claim moved before its delete exits 1" 1 "$tb_rc"
check_contains "lease: ...saying it moved since it was read" "moved since it was read" "$tb_out"
[ "$(tb_sha TBRL)" = "$tb_rival" ]; check_rc "lease: ...and the rival's claim stands" 0 $?

# --- 10. release refuses another session's LIVE claim without --force --------
tb_wipe
tb_plant TB8 "claim TB8 by elsewhere/other-user/sid8 at $(date -u +%FT%TZ) (lease 6h)" >/dev/null
tb_before=$(tb_sha TB8)
for tb_mode in allow deny; do
    "tb_$tb_mode"
    tb_out=$(tb_cc release TB8 2>&1); tb_rc=$?
    check_rc "holder ($tb_mode deletes): release of another session's live claim without --force exits 1" 1 "$tb_rc"
    check_contains "holder ($tb_mode deletes): ...saying whose it is" "not your claim: held by elsewhere/other-user/sid8 (use --force)" "$tb_out"
    [ "$(printf '%s\n' "$tb_out" | wc -l | tr -d ' ')" = 1 ]; check_rc "holder ($tb_mode deletes): ...in one line" 0 $?
    [ "$(tb_sha TB8)" = "$tb_before" ]; check_rc "holder ($tb_mode deletes): ...and the ref is untouched" 0 $?
done
tb_out=$(tb_cc release --force TB8 2>&1); tb_rc=$?
check_rc "holder: --force (before the id) releases it" 0 "$tb_rc"
check_contains "holder: ...as a tombstone, with deletes refused" "released TB8 (tombstone: delete refused)" "$tb_out"
printf '%s' "$(tb_subject TB8)" | grep -Eq "^released TB8 by ${tb_holder} at ${tb_iso_re} \(was elsewhere/other-user/sid8\)\$"
check_rc "holder: ...naming the holder it was" 0 $?
tb_cc claim TB8B >/dev/null 2>&1
tb_out=$(tb_cc release TB8B 2>&1); tb_rc=$?
check_rc "holder: release of this session's own claim needs no --force" 0 "$tb_rc"
tb_allow
tb_wipe

# --- 11. the gh backend's tombstone write fails closed, loudly ----------------
: > "$gh_state/refs-delete-fail"
ghc claim GHK1 >/dev/null 2>&1
gh_k1_sha=$(cat "$gh_state/refs/claim-GHK1")
: > "$gh_state/patch-fail"
tb_out=$(ghc release GHK1 2>&1); tb_rc=$?
check_rc "gh-repo fail: release exits 1 when the tombstone's ref update is refused" 1 "$tb_rc"
check_contains "gh-repo fail: ...saying the ref update was refused" "the ref update was refused" "$tb_out"
[ "$(cat "$gh_state/refs/claim-GHK1")" = "$gh_k1_sha" ]; check_rc "gh-repo fail: ...and the claim is left in place" 0 $?
rm -f "$gh_state/patch-fail"
: > "$gh_state/tomb-commit-fail"
tb_out=$(ghc release GHK1 2>&1); tb_rc=$?
check_rc "gh-repo fail: release exits 1 when the tombstone commit cannot be created" 1 "$tb_rc"
check_contains "gh-repo fail: ...saying so" "could not create the commit" "$tb_out"
rm -f "$gh_state/tomb-commit-fail"
: > "$gh_state/trees-refuse-empty"
: > "$gh_state/tip-fail"
tb_out=$(ghc release GHK1 2>&1); tb_rc=$?
check_rc "gh-repo fail: release exits 1 when neither tree can be had" 1 "$tb_rc"
check_contains "gh-repo fail: ...refused before any write (no tree, so no turn)" "left alone" "$tb_out"
rm -f "$gh_state/trees-refuse-empty" "$gh_state/tip-fail"
[ "$(cat "$gh_state/refs/claim-GHK1")" = "$gh_k1_sha" ]; check_rc "gh-repo fail: ...the claim is still in place after all three" 0 $?
tb_out=$(ghc release GHK1 2>&1)
case "$(gh_msg1 GHK1)" in "released GHK1 by "*) report "gh-repo fail: fixture has a tombstone to claim over" 0 ;; *) report "gh-repo fail: ref message is '$(gh_msg1 GHK1)'" 1 ;; esac
: > "$gh_state/commit-fail"
tb_out=$(ghc claim GHK1 2>&1); tb_rc=$?
check_rc "gh-repo fail: claim over a tombstone exits 1 when the claim commit cannot be built" 1 "$tb_rc"
check_contains "gh-repo fail: ...reporting a backend error" "gh backend error" "$tb_out"
check_not_contains "gh-repo fail: ...not a lost race" "LOST RACE" "$tb_out"
rm -f "$gh_state/commit-fail" "$gh_state/refs-delete-fail"
ghc reap --apply >/dev/null 2>&1
# a turn that cannot record its time is never made: the write is refused and can be retried
ghc claim GHTF >/dev/null 2>&1
ghtf_sha=$(cat "$gh_state/refs/claim-GHTF")
: > "$gh_state/commit-fail"
tb_out=$(ghc release GHTF 2>&1); tb_rc=$?
rm -f "$gh_state/commit-fail"
[ "$tb_rc" -ne 0 ]; check_rc "gh-repo turn: release fails when the turn's commit cannot be made" 0 $?
[ ! -f "$gh_state/refs/other/maxine-agents%claim-turn%GHTF%${ghtf_sha}" ]; check_rc "gh-repo turn: ...no turn ref is made" 0 $?
[ "$(cat "$gh_state/refs/claim-GHTF")" = "$ghtf_sha" ]; check_rc "gh-repo turn: ...and the claim is unchanged" 0 $?
ghc release GHTF >/dev/null 2>&1; check_rc "gh-repo turn: ...and the release succeeds on retry" 0 $?

# --- 12. gh reap: a tombstone re-claimed between the scan and the DELETE is not deleted
: > "$gh_state/refs-delete-fail"
ghc claim GHRC >/dev/null 2>&1
ghc release GHRC >/dev/null 2>&1
rm -f "$gh_state/refs-delete-fail"
rival_sha="deadbeefrivalclaim00000000000000000000002"
printf '%s' "claim GHRC by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)" > "$gh_state/commits/$rival_sha.msg"
printf 'GHRC %s' "$rival_sha" > "$gh_state/after-list-move"
tb_out=$(ghc reap --apply 2>&1)
check_not_contains "lease: gh reap --apply does not report a re-claimed tombstone as reaped" "reaped 1 tombstone(s)" "$tb_out"
check_contains "lease: ...it says the tombstone moved since it was read" "1 tombstone(s) kept: moved since it was read" "$tb_out"
[ "$(cat "$gh_state/refs/claim-GHRC")" = "$rival_sha" ]; check_rc "lease: ...and the rival's claim stands" 0 $?
rm -f "$gh_state/refs/claim-GHRC"

# --- 13. reap's gh probe is a real, bounded API read (`gh api user`), not `gh auth status`: on a
# host whose proxy injects the credentials, auth status fails while the API answers
tb_wipe
tb_allow
tb_plant TBPROBE "claim TBPROBE by test-host/test-user at 2000-01-01T00:00:00Z (lease 6h)" >/dev/null
: > "$gh_state/auth-fail"
: > "$gh_state/calls.log"
tb_out=$(cd "$tb_work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "probe: reap proceeds to the PR probe when 'gh auth status' fails but the API answers" "would reap: TBPROBE" "$tb_out"
check_not_contains "probe: ...with no 'gh unavailable' skip" "gh unavailable" "$tb_out"
grep -qx 'api user --jq .login' "$gh_state/calls.log"; check_rc "probe: ...decided by one 'gh api user --jq .login' read" 0 $?
grep -q '^auth status' "$gh_state/calls.log"; check_rc "probe: ...and not by 'gh auth status'" 1 $?
: > "$gh_state/api-user-fail"
tb_out=$(cd "$tb_work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" reap 2>&1)
check_contains "probe: with the API read failing too, reap keeps the claim" "skipping TBPROBE -- gh unavailable (cannot prove no open PR)" "$tb_out"
rm -f "$gh_state/auth-fail" "$gh_state/api-user-fail"
tb_out=$(cd "$tb_work" && "$claim" reap 2>&1)
check_contains "probe: with no gh on PATH, reap keeps the claim as before" "skipping TBPROBE -- gh unavailable (cannot prove no open PR)" "$tb_out"
tb_wipe

# --- 14. a FAILED read is not "nothing there": release neither deletes nor tombstones what it could not read
tb_failshim="$tmp/tb-fail-shim"
mkdir -p "$tb_failshim"
cat > "$tb_failshim/git" <<'FAILEOF'
#!/bin/bash
for a in "$@"; do
    if [ "$a" = "${TB_FAIL_VERB:-}" ]; then echo "fatal: simulated $a failure" >&2; exit 128; fi
done
exec "$TB_REAL_GIT" "$@"
FAILEOF
chmod +x "$tb_failshim/git"
tb_failrun() { # tb_failrun <git verb to fail> <claim-card args...>
    local v="$1"
    shift
    (cd "$tb_work" && TB_REAL_GIT="$tb_real_git" TB_FAIL_VERB="$v" PATH="$tb_failshim:$PATH" "$claim" "$@")
}
tb_wipe
for tb_mode in allow deny; do
    "tb_$tb_mode"
    tb_plant "TBF1$tb_mode" "claim TBF1$tb_mode by elsewhere/other-user/sidF at $(date -u +%FT%TZ) (lease 6h)" >/dev/null
    tb_before=$(tb_sha "TBF1$tb_mode")
    tb_out=$(tb_failrun ls-remote release "TBF1$tb_mode" 2>&1); tb_rc=$?
    check_rc "failed read ($tb_mode deletes): release with ls-remote failing exits 1" 1 "$tb_rc"
    check_contains "failed read ($tb_mode deletes): ...saying it cannot read the claim" "release: cannot read claim/TBF1$tb_mode on origin" "$tb_out"
    [ "$(tb_sha "TBF1$tb_mode")" = "$tb_before" ]; check_rc "failed read ($tb_mode deletes): ...and the foreign live claim is intact" 0 $?
    tb_plant "TBF2$tb_mode" "claim TBF2$tb_mode by elsewhere/other-user/sidF at $(date -u +%FT%TZ) (lease 6h)" >/dev/null
    tb_before=$(tb_sha "TBF2$tb_mode")
    tb_out=$(tb_failrun fetch release "TBF2$tb_mode" 2>&1); tb_rc=$?
    check_rc "failed read ($tb_mode deletes): release with the holder unreadable (fetch failing) exits 1" 1 "$tb_rc"
    check_contains "failed read ($tb_mode deletes): ...saying it cannot read the holder" "release: cannot read the holder of claim/TBF2$tb_mode (use --force)" "$tb_out"
    [ "$(tb_sha "TBF2$tb_mode")" = "$tb_before" ]; check_rc "failed read ($tb_mode deletes): ...and the foreign live claim is intact" 0 $?
done
# --force still releases a claim whose holder could not be read
tb_out=$(tb_failrun fetch release --force TBF2deny 2>&1); tb_rc=$?
check_rc "failed read: --force releases a claim whose holder is unreadable" 0 "$tb_rc"
tb_wipe
# absent at read time: the delete is leased on ABSENCE, so a claim that lands before the push is not deleted
tb_allow
tb_rival=$(tb_mkrival TBABS)
tb_out=$(tb_race TBABS "$tb_rival" release TBABS 2>&1); tb_rc=$?
check_rc "absent: a release whose ref appeared (a rival claimed) before its delete exits 1" 1 "$tb_rc"
check_contains "absent: ...saying it moved since it was read" "moved since it was read" "$tb_out"
[ "$(tb_sha TBABS)" = "$tb_rival" ]; check_rc "absent: ...and the rival's claim stands" 0 $?
tb_wipe
# ...and a release of a claim that is simply not there stays a no-op success (leased on absence, nothing to delete)
for tb_mode in allow deny; do
    "tb_$tb_mode"
    tb_out=$(tb_cc release TBNONE 2>&1); tb_rc=$?
    check_rc "absent ($tb_mode deletes): release of a claim that is not there exits 0" 0 "$tb_rc"
    check_contains "absent ($tb_mode deletes): ...saying it was not claimed" "released TBNONE (was not claimed)" "$tb_out"
    tb_present TBNONE; [ $? -ne 0 ]; check_rc "absent ($tb_mode deletes): ...and writes no ref" 0 $?
done
tb_allow

# =============================================================================
# M. LOOP186: the MINTED tombstone. `release <id> --minted <n>` never deletes -- even where the
# host allows deletes it leaves `released <id> by <releaser> at <ISO> (minted <n>)` -- which an
# ordinary `claim` treats as FREE (it is a tombstone) and the id-mint (`claim --mint`) as TAKEN.
# Both backends; devloop_claim_minted_number (lib/claim-tombstone.sh) is the one reader.
# =============================================================================
. "$plugin_root/lib/claim-tombstone.sh"
mn=$(devloop_claim_minted_number "released X1 by h/u/s at 2026-10-30T06:11:00Z (minted 309)"); mn_rc=$?
check_rc "minted reader: a minted tombstone subject is read" 0 "$mn_rc"
[ "$mn" = 309 ]; check_rc "minted reader: ...giving the issue number" 0 $?
mn=$(devloop_claim_minted_number "released X1 by h/u/s at 2026-10-30T06:11:00Z (was a/b/c) (minted 12)"); mn_rc=$?
check_rc "minted reader: ...also after a '(was holder)' note" 0 "$mn_rc"
[ "$mn" = 12 ]; check_rc "minted reader: ...giving 12" 0 $?
for mn_subj in "released X1 by h/u/s at 2026-10-30T06:11:00Z" "released X1 by h/u/s at 2026-10-30T06:11:00Z (minted )" \
    "released X1 by h/u/s at 2026-10-30T06:11:00Z (minted 7x)" "claim X1 by h/u/s at 2026-10-30T06:11:00Z (lease 6h) (minted 7)" ""; do
    devloop_claim_minted_number "$mn_subj" >/dev/null; mn_rc=$?
    check_rc "minted reader: [$mn_subj] is not a minted tombstone" 1 "$mn_rc"
done

# --- git backend, deletes ALLOWED: the release still leaves a tombstone ------
tb_allow
tb_cc claim MN1 >/dev/null 2>&1
tb_out=$(tb_cc release MN1 --minted 309 2>&1); tb_rc=$?
check_rc "minted: release --minted exits 0 (deletes allowed)" 0 "$tb_rc"
[ "$tb_out" = "released MN1 (minted 309)" ]; check_rc "minted: ...printing 'released MN1 (minted 309)'" 0 $?
tb_present MN1; check_rc "minted: ...and the ref stays on origin although deletes work" 0 $?
printf '%s' "$(tb_subject MN1)" | grep -Eq "^released MN1 by [^ ]+ at ${tb_iso_re} \(minted 309\)\$"
check_rc "minted: ...its subject is 'released <id> by <releaser> at <ISO> (minted 309)'" 0 $?
[ "$(git -C "$tb_origin" rev-parse "refs/maxine-agents/claim/MN1^{tree}")" = "$tb_empty_tree" ]
check_rc "minted: ...a commit on the empty tree" 0 $?
tb_cc check MN1 >/dev/null 2>&1; tb_rc=$?
check_rc "minted: check reads it as unclaimed" 1 "$tb_rc"
tb_cc list 2>&1 | grep -q "MN1"; [ $? -ne 0 ]; check_rc "minted: list does not show it as a claim" 0 $?
# the mint treats it as TAKEN, and leaves the tombstone as it was
mn_before=$(tb_sha MN1)
tb_out=$(tb_cc claim --mint MN1 2>&1); tb_rc=$?
check_rc "minted: claim --mint on it exits 1" 1 "$tb_rc"
check_contains "minted: ...saying it was minted, with the issue" "MN1 was already minted (issue #309)" "$tb_out"
[ "$(tb_sha MN1)" = "$mn_before" ]; check_rc "minted: ...and the tombstone is untouched" 0 $?
tb_out=$(tb_cc claim MN1 --mint 2>&1); tb_rc=$?
check_rc "minted: --mint may follow the id" 1 "$tb_rc"
# an ordinary claim over it still works (it is a tombstone = free), and the claim is then a normal one
tb_out=$(tb_cc claim MN1 2>&1); tb_rc=$?
check_rc "minted: an ordinary claim over it exits 0" 0 "$tb_rc"
tb_subject MN1 | grep -q '^claim MN1 by '; check_rc "minted: ...and the ref is now a live claim" 0 $?
# releasing that live claim as minted again, then a plain tombstone is not 'minted'
tb_cc release MN1 --minted 310 >/dev/null 2>&1
check_contains "minted: a re-release carries the new issue number" "(minted 310)" "$(tb_subject MN1)"
# an ordinary (unminted) tombstone does not block a mint claim
tb_deny
tb_cc claim MN2 >/dev/null 2>&1
tb_cc release MN2 >/dev/null 2>&1
tb_subject MN2 | grep -q '^released MN2 '; check_rc "minted: fixture: MN2 holds a plain tombstone" 0 $?
tb_out=$(tb_cc claim --mint MN2 2>&1); tb_rc=$?
check_rc "minted: claim --mint over a PLAIN tombstone still wins (only a minted one is taken)" 0 "$tb_rc"
tb_allow
tb_out=$(tb_cc release MN2 --minted notanumber 2>&1); tb_rc=$?
check_rc "minted: --minted needs a number" 1 "$tb_rc"
check_contains "minted: ...saying so" "--minted needs an issue number" "$tb_out"
# a minted release of a claim that is not there fails (nothing to tombstone) and writes no ref
tb_out=$(tb_cc release MNNONE --minted 5 2>&1); tb_rc=$?
check_rc "minted: release --minted of an absent claim exits 1" 1 "$tb_rc"
tb_present MNNONE; [ $? -ne 0 ]; check_rc "minted: ...and writes no ref" 0 $?
# a plain tombstone is UPGRADED by a minted release
tb_deny
tb_cc claim MN3 >/dev/null 2>&1
tb_cc release MN3 >/dev/null 2>&1
tb_out=$(tb_cc release MN3 --minted 44 2>&1); tb_rc=$?
check_rc "minted: a minted release over a plain tombstone exits 0" 0 "$tb_rc"
check_contains "minted: ...and upgrades it" "(minted 44)" "$(tb_subject MN3)"
tb_allow

# --- reap keeps a fresh minted tombstone, reaps an old one --------------------
tb_cc claim MNR1 >/dev/null 2>&1
tb_cc release MNR1 --minted 8 >/dev/null 2>&1
# shellcheck disable=SC2034 # the planted sha is not needed; captured to keep it off the log
tb_old=$(tb_plant MNR2 "released MNR2 by h/u/s at 2020-01-01T00:00:00Z (minted 9)")
tb_out=$(tb_cc reap --apply 2>&1)
tb_present MNR1; check_rc "minted: reap --apply keeps a fresh minted tombstone" 0 $?
tb_present MNR2; [ $? -ne 0 ]; check_rc "minted: ...and reaps one older than CLAIM_MINTED_KEEP_HOURS" 0 $?
tb_out=$(cd "$tb_work" && CLAIM_MINTED_KEEP_HOURS=0 "$claim" reap --apply 2>&1)
tb_present MNR1; [ $? -ne 0 ]; check_rc "minted: CLAIM_MINTED_KEEP_HOURS=0 reaps it too" 0 $?

# --- gh backend --------------------------------------------------------------
ghc claim GHMN1 >/dev/null 2>&1
mn_out=$(ghc release GHMN1 --minted 311 2>&1); mn_rc=$?
check_rc "minted (gh): release --minted exits 0" 0 "$mn_rc"
[ "$mn_out" = "released GHMN1 (minted 311)" ]; check_rc "minted (gh): ...printing 'released GHMN1 (minted 311)'" 0 $?
ghc check GHMN1 >/dev/null 2>&1; mn_rc=$?
check_rc "minted (gh): check reads it as unclaimed" 1 "$mn_rc"
mn_out=$(ghc claim --mint GHMN1 2>&1); mn_rc=$?
check_rc "minted (gh): claim --mint on it exits 1" 1 "$mn_rc"
check_contains "minted (gh): ...saying it was minted" "GHMN1 was already minted (issue #311)" "$mn_out"
mn_out=$(ghc claim GHMN1 2>&1); mn_rc=$?
check_rc "minted (gh): an ordinary claim over it exits 0" 0 "$mn_rc"
ghc release GHMN1 >/dev/null 2>&1

# fail closed: under --mint a tombstone whose message cannot be re-read is TAKEN, not claimed over.
# (a gh wrapper that fails the SECOND read of a commit message: the first one classified the ref)
ghc claim GHMN2 >/dev/null 2>&1
ghc release GHMN2 --minted 312 >/dev/null 2>&1
mn_wrap="$tmp/mn-wrap"; mkdir -p "$mn_wrap"
cat > "$mn_wrap/gh" <<WRAPEOF
#!/bin/bash
case "\$*" in
    *git/commits/*)
        case "\$*" in *"-X "*) ;; *)
            n=\$(cat "$tmp/mn-wrap.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > "$tmp/mn-wrap.n"
            if [ "\$n" -ge 2 ]; then echo "gh: HTTP 502" >&2; exit 1; fi ;;
        esac ;;
esac
exec "$gh_bin/gh" "\$@"
WRAPEOF
chmod +x "$mn_wrap/gh"
rm -f "$tmp/mn-wrap.n"
mn_out=$(cd "$work" && CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$mn_wrap:$gh_bin:$PATH" "$claim" claim --mint GHMN2 2>&1); mn_rc=$?
check_rc "minted (gh): --mint with an unreadable tombstone message exits 1" 1 "$mn_rc"
check_contains "minted (gh): ...saying it treats the id as minted" "treating the id as already minted" "$mn_out"
case "$(ghc check GHMN2 2>&1)" in "claimed"*) report "minted (gh): ...and the tombstone was not claimed over" 1 ;; *) report "minted (gh): ...and the tombstone was not claimed over" 0 ;; esac
ghc claim GHMN2 >/dev/null 2>&1; ghc release GHMN2 >/dev/null 2>&1

# a minted release over a ref that is already minted prints the minted line, not the delete note
tb_cc claim MN5 >/dev/null 2>&1
tb_cc release MN5 --minted 21 >/dev/null 2>&1
tb_out=$(tb_cc release MN5 --minted 21 2>&1)
[ "$tb_out" = "released MN5 (minted 21)" ]; check_rc "minted: releasing an already-minted ref prints 'released MN5 (minted 21)'" 0 $?
# a minted tombstone whose time cannot be read is reaped like a plain one
tb_plant MNR3 "released MNR3 by h/u/s at not-a-date (minted 9)" >/dev/null
tb_out=$(tb_cc reap --apply 2>&1)
tb_present MNR3; [ $? -ne 0 ]; check_rc "minted: reap clears a minted tombstone with an unreadable time" 0 $?
# ...and one with no 'by <releaser> at <time>' part at all (GNU `date -d ""` would read midnight)
tb_plant MNR4 "released MNR4 (minted 9)" >/dev/null
tb_out=$(tb_cc reap --apply 2>&1)
tb_present MNR4; [ $? -ne 0 ]; check_rc "minted: reap clears a minted tombstone with no time part" 0 $?


# =============================================================================
# LOOP200: a claim (and a takeover) is built from the exact remote-tracking ref. A local branch named
# "origin/main" -- here an unrelated empty-tree commit -- must supply neither the tree nor the parent.
# =============================================================================
git -C "$work" fetch -q origin main
dc_remote_tip=$(git -C "$work" rev-parse refs/remotes/origin/main)
dc_remote_tree=$(git -C "$work" rev-parse "refs/remotes/origin/main^{tree}")
dc_empty_tree=$(printf '' | git -C "$work" hash-object -t tree -w --stdin)
dc_decoy=$(git -C "$work" commit-tree "$dc_empty_tree" -m "decoy origin/main")
git -C "$work" update-ref refs/heads/origin/main "$dc_decoy"
(cd "$work" && "$claim" claim FIXDECOY) >/dev/null 2>&1; dc_rc=$?
check_rc "claim: succeeds while a local origin/main branch exists" 0 "$dc_rc"
dc_tip=$(git -C "$origin" rev-parse refs/maxine-agents/claim/FIXDECOY 2>/dev/null)
[ -n "$dc_tip" ] && [ "$(git -C "$origin" rev-parse "${dc_tip}^{tree}")" = "$dc_remote_tree" ] \
    && report "claim: the claim commit takes the REMOTE's tree, not the local origin/main branch's" 0 \
    || report "claim: tree is not the remote's (tip=$dc_tip)" 1
[ -n "$dc_tip" ] && [ "$(git -C "$origin" rev-parse "${dc_tip}^")" = "$dc_remote_tip" ] \
    && report "claim: the claim commit's parent is the remote tip" 0 \
    || report "claim: parent is not the remote tip (tip=$dc_tip)" 1
# takeover: another session of this machine token holds it; adopt rebuilds the commit
dc_other=$(git -C "$work" commit-tree "$dc_remote_tree" -p "$dc_remote_tip" \
    -m "claim FIXDECOY by $(devloop_machine_token)/agent/othersid at $(date -u +%FT%TZ) (lease 6h)")
git -C "$work" push -q --force origin "${dc_other}:refs/maxine-agents/claim/FIXDECOY"
(cd "$work" && "$claim" adopt FIXDECOY) >/dev/null 2>&1; dc_ad_rc=$?
check_rc "adopt: takes over while a local origin/main branch exists" 0 "$dc_ad_rc"
dc_ad_tip=$(git -C "$origin" rev-parse refs/maxine-agents/claim/FIXDECOY 2>/dev/null)
[ "$dc_ad_tip" != "$dc_other" ] && [ "$(git -C "$origin" rev-parse "${dc_ad_tip}^{tree}")" = "$dc_remote_tree" ] \
    && [ "$(git -C "$origin" rev-parse "${dc_ad_tip}^")" = "$dc_remote_tip" ] \
    && report "adopt: the takeover commit takes the remote's tree and parent" 0 \
    || report "adopt: takeover commit not built from the remote (tip=$dc_ad_tip)" 1
git -C "$work" update-ref -d refs/heads/origin/main

# --- 14. REST: a late release never erases a claim another session made since. GitHub ignores
# force=false outside refs/heads/ (the fake does too), so no REST write may rest on a fast-forward
# check. Session A's claim went stale; just before A's release writes, session B reaps it and claims
# the card. Either B's claim stands at the end, or B was told it lost -- never a claim B thinks it holds
# that A's release erased. Both with deletes refused (tombstones) and allowed.
late_cmd="$tmp/late-b.sh"
for late_mode in deny allow; do
    rm -f "${gh_state:?}/refs/claim-GHLATE" "${gh_state:?}/before-write-cmd.log"
    rm -rf "${gh_state:?}/refs/other"
    if [ "$late_mode" = deny ]; then : > "${gh_state:?}/refs-delete-fail"; else rm -f "${gh_state:?}/refs-delete-fail"; fi
    (cd "$work" && CLAUDE_CODE_SESSION_ID=late-a CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" claim GHLATE) >/dev/null 2>&1
    late_a_sha=$(cat "$gh_state/refs/claim-GHLATE" 2>/dev/null)
    sed 's/ at [0-9TZ:-]* / at 2000-01-01T00:00:00Z /' "$gh_state/commits/$late_a_sha.msg" > "${tmp:?}/late-a.msg"
    cp "$tmp/late-a.msg" "$gh_state/commits/$late_a_sha.msg"
    printf '%s\n' "cd '$work' || exit 1" \
        "export CLAIM_GH_REPO=fake-owner/fake-repo FAKE_GH_STATE_DIR='$gh_state' PATH='$gh_bin':\"\$PATH\" CLAUDE_CODE_SESSION_ID=late-b" \
        "'$claim' reap --apply" \
        "'$claim' claim GHLATE; echo \"b-claim-rc=\$?\"" > "${late_cmd:?}"
    cp "$late_cmd" "$gh_state/before-write-cmd"
    late_out=$(cd "$work" && CLAUDE_CODE_SESSION_ID=late-a CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$claim" release GHLATE 2>&1)
    [ ! -f "$gh_state/before-write-cmd" ]; check_rc "late release ($late_mode deletes): fixture: session B ran between A's read and A's write" 0 $?
    late_b_rc=$(sed -n 's/^b-claim-rc=//p' "$gh_state/before-write-cmd.log" 2>/dev/null)
    late_final=$(gh_msg1 GHLATE)
    if [ "$late_b_rc" = 0 ]; then
        case "$late_final" in
            "claim GHLATE by "*late-b*) report "late release ($late_mode deletes): B's claim stands after A's late release" 0 ;;
            *) report "late release ($late_mode deletes): B was told it holds GHLATE but A's release left '${late_final:-no ref}' (A said: $late_out)" 1 ;;
        esac
    else
        check_contains "late release ($late_mode deletes): B, refused, was told it lost" "LOST RACE" "$(cat "$gh_state/before-write-cmd.log")"
    fi
    rm -f "${gh_state:?}/refs-delete-fail"
done
rm -f "${gh_state:?}/refs/claim-GHLATE"
rm -rf "${gh_state:?}/refs/other"
# heartbeat holds the turn too: while a reap holds it, the refresh writes nothing
ghc claim GHHBT >/dev/null 2>&1
hbt_sha=$(cat "$gh_state/refs/claim-GHHBT")
mkdir -p "$gh_state/refs/other"
printf '%s' "$hbt_sha" > "$gh_state/refs/other/maxine-agents%claim-turn%GHHBT%${hbt_sha}"
hbt_out=$(ghc heartbeat GHHBT 2>&1); hbt_rc=$?
check_rc "gh-repo turn: heartbeat exits 1 while another session holds the claim's turn" 1 "$hbt_rc"
check_contains "gh-repo turn: ...saying so" "another session is writing it -- not refreshed" "$hbt_out"
[ "$(cat "$gh_state/refs/claim-GHHBT")" = "$hbt_sha" ]; check_rc "gh-repo turn: ...and the claim is unchanged" 0 $?
rm -rf "${gh_state:?}/refs/other"
ghc heartbeat GHHBT >/dev/null 2>&1; check_rc "gh-repo turn: ...and refreshes once the turn is free" 0 $?
rm -f "${gh_state:?}/refs/claim-GHHBT"

# --- 15. git reads match the claim ref exactly: ls-remote's tail match also finds a branch that
# merely ends in refs/maxine-agents/claim/<id>, which is no claim
git -C "$work" push -q origin "HEAD:refs/heads/z/refs/maxine-agents/claim/DECOY" 2>/dev/null
(cd "$work" && "$claim" check DECOY) >/dev/null 2>&1; check_rc "exact ref: check of a lookalike branch says unclaimed" 1 $?
dc_out=$(cd "$work" && "$claim" heartbeat DECOY 2>&1); dc_rc=$?
check_rc "exact ref: heartbeat of a lookalike branch exits 1" 1 "$dc_rc"
check_contains "exact ref: ...finding no claim ref" "no claim ref found for DECOY" "$dc_out"
git -C "$work" push -q origin ":refs/heads/z/refs/maxine-agents/claim/DECOY" 2>/dev/null

# =============================================================================
# R. Issues-plane `ready` on the git claim backend: the board is read in a number of gh and git calls
# that does not grow with the open cards, the ids and their order are the rule's, and a failed Issues
# read with no cache exits non-zero with nothing on stdout.
# =============================================================================
rc_origin="$tmp/rc-origin.git"; rc_work="$tmp/rc-work"; rc_bin="$tmp/rc-bin"; rc_gh="$tmp/rc-gh"
rc_git_log="$tmp/rc-git.log"; rc_real_git=$(command -v git)
git init -q --bare "$rc_origin"
git init -q "$rc_work"
git -C "$rc_work" config commit.gpgsign false
git -C "$rc_work" remote add origin "$rc_origin"
mkdir -p "$rc_work/.claude"
printf '{"kanban":{"source":"issues"},"cardPrefixes":["RC"]}' > "$rc_work/.claude/maxine-agents.json"
git -C "$rc_work" add -A; git -C "$rc_work" commit -q -m init
git -C "$rc_work" push -q origin HEAD:main; git -C "$rc_work" fetch -q origin main
make_fake_gh "$rc_bin" "$rc_gh"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "git $*" >> "${RC_GIT_LOG:?}"' 'exec "${RC_REAL_GIT:?}" "$@"' > "$rc_bin/git"
chmod +x "$rc_bin/git"
rc_tree=$(git -C "$rc_origin" hash-object -w -t tree /dev/null)
rc_ref() { # rc_ref <ref> <message> -- a commit on origin only, so the clone must fetch it to read it
    git -C "$rc_origin" update-ref "$1" "$(git -C "$rc_origin" commit-tree "$rc_tree" -m "$2")"
}
rc_ref refs/maxine-agents/claim/RC-CLAIMED "claim RC-CLAIMED by rival-token/agent/rival-sid at 2026-12-19T00:00:00Z (lease 6h)"
rc_ref refs/maxine-agents/claim/RC-TOMB "released RC-TOMB by rival-token/agent/rival-sid at 2026-12-19T00:00:00Z"
rc_ref refs/maxine-agents/gate-clear/RC-GATEOPEN "gate cleared"
rc_issue() { # rc_issue <number> <open|closed> <label,label,...>
    jq -nc --arg st "$2" --arg l "$3" '{title: "fixture", body: "b", labels: ($l | split(",")), state: $st}' > "$rc_gh/issues/$1.json"
}
rc_cc() {
    (cd "$rc_work" && PATH="$rc_bin:$PATH" FAKE_GH_STATE_DIR="$rc_gh" RC_GIT_LOG="$rc_git_log" RC_REAL_GIT="$rc_real_git" \
        KANBAN_SOURCE=issues KANBAN_ISSUES_REPO=fake/repo CLAIM_GH_REPO="" CLAUDE_AGENT_CAPS=rc-capA,rc-capB "$claim" "$@")
}
rc_calls() { # rc_calls -- "<gh calls> <git calls>" one ready read makes
    : > "$rc_gh/calls.log"; : > "$rc_git_log"
    rc_cc ready >/dev/null 2>&1
    printf '%s %s' "$(grep -c . "$rc_gh/calls.log")" "$(grep -c . "$rc_git_log")"
}

# --- R1. call count: 5 open cards and 50 open cards cost the same calls ------
rc_issue 1 open "id:RC-READY,state:backlog"
rc_issue 2 open "id:RC-CLAIMED,state:backlog"
rc_issue 3 open "id:RC-TOMB,state:backlog"
rc_issue 4 open "id:RC-GATEOPEN,state:backlog,gate:manual:owner"
rc_issue 5 open "id:RC-DEPOK,state:backlog,depends:RC-DONE"
rc_issue 6 closed "id:RC-DONE,state:done"
rc_cc ready >/dev/null 2>&1   # warm: the first read fetches the claim commits into the clone
rc_n5=$(rc_calls)
rc_i=6
while [ "$rc_i" -le 50 ]; do rc_issue "$((100 + rc_i))" open "id:RC-P${rc_i},state:backlog"; rc_i=$((rc_i + 1)); done
rc_n50=$(rc_calls)
[ "${rc_n5% *}" -gt 0 ] && [ "${rc_n5#* }" -gt 0 ]
check_rc "ready calls: the shims saw the read (gh git = $rc_n5)" 0 $?
[ "$rc_n5" = "$rc_n50" ]
check_rc "ready calls: 50 open cards make as many gh and git calls as 5 (gh git: 5 cards $rc_n5, 50 cards $rc_n50)" 0 $?
rc_out=$(rc_cc ready 2>/dev/null)
[ "$(printf '%s\n' "$rc_out" | grep -c '^RC-P')" = 45 ]
check_rc "ready calls: ...and the 45 added cards are all listed" 0 $?

# --- R2. order and content on one board covering every rule ------------------
rm -f "$rc_gh"/issues/*.json
rc_issue 1 open "id:RC-READY,state:backlog"
rc_issue 2 open "id:RC-CLAIMED,state:backlog"
rc_issue 3 open "id:RC-TOMB,state:backlog"
rc_issue 4 open "id:RC-GATEOPEN,state:backlog,gate:manual:owner"
rc_issue 5 open "id:RC-DEPOK,state:backlog,depends:RC-DONE"
rc_issue 6 closed "id:RC-DONE,state:done"
rc_issue 7 open "id:RC-DEPWAIT,state:backlog,depends:RC-NOTDONE"
rc_issue 8 open "id:RC-GATESHUT,state:backlog,gate:manual:owner"
rc_issue 9 open "id:RC-CAPS,state:backlog,requires:rc-absent-cap"
rc_issue 10 open "id:RC-CAP2,state:backlog,requires:rc-capA,requires:rc-capB"
rc_issue 11 open "id:RC-CAP1,state:backlog,requires:rc-capA"
rc_issue 12 open "id:RC-MIN,state:backlog,min:maxine-agents>=999.0.0"
rc_issue 13 open "state:backlog"
rc_issue 14 closed "id:RC-DONE2,state:done,depends:RC-NOTDONE"
rc_issue 15 open "id:RC-DEPBOTH,state:backlog,depends:RC-DONE,depends:RC-DONE2"
rc_issue 16 open "id:RC-CLAIM,state:backlog"   # a prefix of the claimed RC-CLAIMED: unclaimed
# a branch whose name ends in a claim ref: a per-card ls-remote tail-matches it, so it hides RC-READY
git -C "$rc_work" push -q origin "HEAD:refs/heads/z/refs/maxine-agents/claim/RC-READY" 2>/dev/null
rc_out=$(rc_cc ready 2>"$tmp/rc-err"); rc_rc=$?
git -C "$rc_work" push -q origin ":refs/heads/z/refs/maxine-agents/claim/RC-READY" 2>/dev/null
rc_want=$(printf '%s\n' RC-CAP2 RC-CAP1 RC-CLAIM RC-DEPBOTH RC-DEPOK RC-GATEOPEN RC-TOMB)
check_rc "ready order: exits 0" 0 "$rc_rc"
rc_got=$(printf '%s' "$rc_out" | tr '\n' ' ')
[ "$rc_out" = "$rc_want" ]
check_rc "ready order: the ids and their order are the rule's (got: $rc_got)" 0 $?
[ "$(head -1 "$tmp/rc-err")" = "# source: issues" ]
check_rc "ready order: stderr opens with '# source: issues'" 0 $?
check_contains "ready order: the minPlugin card's update line" "RC-MIN needs maxine-agents>=999.0.0" "$(cat "$tmp/rc-err")"
check_contains "ready order: the no-id warning" "backlog issue with no id: label skipped" "$(cat "$tmp/rc-err")"

# --- R3. a failed Issues read with no cache exits non-zero, never an empty list ---
rm -f "$rc_work/.claude/.issues-ready-cache.tsv"
printf '%s\n' '#!/bin/bash' 'echo "HTTP 502: Bad Gateway (canned)" >&2' 'exit 1' > "$rc_gh/gh-fail"
chmod +x "$rc_gh/gh-fail"; mv "$rc_bin/gh" "$rc_gh/gh-ok"; cp "$rc_gh/gh-fail" "$rc_bin/gh"
rc_out=$(rc_cc ready 2>"$tmp/rc-err"); rc_rc=$?
mv "$rc_gh/gh-ok" "$rc_bin/gh"
[ "$rc_rc" -ne 0 ]; check_rc "ready failure: a failed Issues read with no cache exits non-zero (rc=$rc_rc)" 0 $?
[ -z "$rc_out" ]; check_rc "ready failure: ...with nothing on stdout" 0 $?
check_contains "ready failure: ...saying why" "Issues query failed and no cached snapshot" "$(cat "$tmp/rc-err")"

# --- R4. a ref table inherited from the environment is dropped: one could fake a claim on every card
# (an empty ready list passes a drained check) or hide every claim. The files reader never loads its own.
mkcard "$rc_work" backlog "RC-READY-x.md" RC-READY "" ""
mkcard "$rc_work" backlog "RC-CLAIMED-x.md" RC-CLAIMED "" ""
git -C "$rc_work" add kanban; git -C "$rc_work" commit -q -m cards
git -C "$rc_work" push -q origin HEAD:main; git -C "$rc_work" fetch -q origin main
rc_out=$(rc_cc ready --source=files 2>/dev/null)
printf '%s\n' "$rc_out" | grep -qx RC-READY && ! printf '%s\n' "$rc_out" | grep -qx RC-CLAIMED
check_rc "inherited table: (fixture) files ready lists RC-READY and hides the claimed RC-CLAIMED" 0 $?
rc_out=$(export _KANBAN_REF_TABLE_SET=1 _KANBAN_REF_TABLE="0123456789abcdef0123456789abcdef01234567"$'\t'"refs/maxine-agents/claim/RC-READY"
    rc_cc ready --source=files 2>/dev/null)
printf '%s\n' "$rc_out" | grep -qx RC-READY
check_rc "inherited table: a table faking a claim on RC-READY is dropped (RC-READY still listed)" 0 $?
rc_out=$(export _KANBAN_REF_TABLE_SET=1 _KANBAN_REF_TABLE=; rc_cc ready --source=files 2>/dev/null)
! printf '%s\n' "$rc_out" | grep -qx RC-CLAIMED
check_rc "inherited table: an empty inherited table is dropped (RC-CLAIMED still left out)" 0 $?

# =============================================================================
# G. guard: whose card is it, and whose commit is on its branch (LOOP704). 0 = go on, 19 = another
# session's, 14 = cannot tell. Two holders are two identities given by the environment: a machine token
# under MAXINE_AGENTS_HOME_DIR and a session id.
# =============================================================================
gd_origin="$tmp/gd-origin.git"; gd_a="$tmp/gd-a"; gd_b="$tmp/gd-b"
git init -q --bare "$gd_origin"
git init -q "$gd_a"
mkdir -p "$gd_a/.claude" "$gd_a/kanban/backlog" "$tmp/gd-home-a" "$tmp/gd-home-b"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["GD"]}' > "$gd_a/.claude/maxine-agents.json"
mkcard "$gd_a" backlog "GD1-x.md" GD1 "" ""
mkcard "$gd_a" backlog "GD2-x.md" GD2 "" ""
mkcard "$gd_a" backlog "GD12-x.md" GD12 "" ""
git -C "$gd_a" add -A; git -C "$gd_a" commit -q -m init
git -C "$gd_a" remote add origin "$gd_origin"
git -C "$gd_a" push -q origin HEAD:main; git -C "$gd_a" fetch -q origin
git clone -q "$gd_origin" "$gd_b"
gd_as() { # gd_as <clone: a|b> <home: a|b> <session id or -> <script> <args...> -- run as that holder
    local c="$1" h="$2" s="$3" sc="$4"
    shift 4
    [ "$s" != - ] || s=""
    (cd "${tmp:?}/gd-$c" && MAXINE_AGENTS_HOME_DIR="${tmp:?}/gd-home-$h" MAXINE_AGENTS_SESSION_ID="$s" CLAUDE_CODE_SESSION_ID="" CLAUDE_SESSION_ID="" \
        _MAXINE_AGENTS_SESSION_NONCE_CACHE="" "$plugin_root/scripts/$sc.sh" "$@" 2>&1)
}
gd_holder() { git -C "$gd_origin" log -1 --format=%s "refs/maxine-agents/claim/$1" 2>/dev/null | sed -n 's/^claim [^ ]* by \([^ ]*\) at.*/\1/p'; }
gd_plant() { # gd_plant <id> <message> -- a claim made elsewhere: its commit is on origin only
    local c
    c=$(git -C "$gd_origin" commit-tree "$(git -C "$gd_origin" hash-object -w -t tree /dev/null)" -m "$2")
    git -C "$gd_origin" update-ref "refs/maxine-agents/claim/$1" "$c"
}
gd_ask() { # gd_ask <label> <expected rc> <clone> <home> <sid> <guard args...> -- sets gd_out
    local l="$1" want="$2" c="$3" h="$4" s="$5" rc
    shift 5
    gd_out=$(gd_as "$c" "$h" "$s" claim-card guard "$@"); rc=$?
    check_rc "guard: $l" "$want" "$rc"
}
gd_silent() { [ -z "$gd_out" ]; check_rc "guard: ...with no output ($gd_out)" 0 $?; }
gd_now=$(date -u +%FT%TZ)

# --- the claim: what goes on ---
gd_ask "a card with no claim goes on" 0 a a s1 GD1; gd_silent
gd_as a a s1 claim-card claim GD1 >/dev/null
gd_ask "this session's own live claim goes on" 0 a a s1 GD1; gd_silent
gd_me=$(gd_holder GD1)
gd_plant GD1 "claim GD1 by $gd_me at 2020-01-01T00:00:00Z (lease 6h)"
gd_ask "this session's own expired claim goes on" 0 a a s1 GD1; gd_silent
gd_as a a - claim-card claim GD2 >/dev/null
gd_ask "a claim of an earlier session of this clone with no harness id goes on (the clone's nonce)" 0 a a s2 GD2; gd_silent
gd_plant GD3 "claim GD3 by feedfacefeedface/agent/sx at 2020-01-01T00:00:00Z (lease 6h)"
gd_ask "another session's EXPIRED claim goes on [mutant: no-lease-check]" 0 a a s1 GD3; gd_silent
gd_plant GD3 "released GD3 by feedfacefeedface/agent/sx at $gd_now"
gd_ask "a released claim (tombstone) goes on [mutant: tombstone-held]" 0 a a s1 GD3; gd_silent
git -C "$gd_a" push -q origin "HEAD:refs/heads/z/refs/maxine-agents/claim/GD4"
gd_ask "a branch whose name ends in the claim ref is not a claim" 0 a a s1 GD4; gd_silent
git -C "$gd_a" push -q origin ":refs/heads/z/refs/maxine-agents/claim/GD4"
git -C "$gd_a" remote rename origin gone 2>/dev/null
gd_ask "a repository without the remote claims live on goes on" 0 a a s1 GD1; gd_silent
git -C "$gd_a" remote rename gone origin 2>/dev/null

# --- the claim: what stops ---
gd_as b b s9 claim-card claim GD5 >/dev/null
gd_far=$(gd_holder GD5)
gd_ask "a live claim of another machine's session stops with 19 [mutant: foreign-goes-on]" 19 a a s1 GD5
check_contains "guard: ...naming the holder as the claim records it" "GD5 is held by another session: $gd_far" "$gd_out"
gd_as a a s1 claim-card claim GD6 >/dev/null
gd_ask "another session of this machine (two terminals, or after /clear) is another holder" 19 a a s2 GD6
check_contains "guard: ...and the message says how to take a gone session's card over" "claim-card.sh adopt GD6" "$gd_out"
check_contains "guard: ...naming the session that holds it, which may be live elsewhere [mutant: token-is-this-machine]" "session s1 carries this machine's token but may be live in another clone or on another machine" "$gd_out"
gd_ask "a clone on another machine that carries the same machine token is another holder [mutant: token-is-enough]" 19 b a - GD6
gd_ask "a person with no session id, while a session holds the card, stops as release does" 19 a a - GD6
gd_plant GD7 "claim GD7 by some-host.local/some-user/sid at $gd_now (lease 6h)"
gd_ask "a claim in the old host/user form stops" 19 a a s1 GD7
check_not_contains "guard: ...and never prints the host [mutant: raw-holder]" "some-host" "$gd_out"
check_not_contains "guard: ...or the account" "some-user" "$gd_out"
gd_plant GD7 "claim GD7 by ${gd_me%/*}/x/some-host.local at $gd_now (lease 6h)"
gd_ask "a claim in no form this plugin writes, behind this machine's token, stops" 19 a a s1 GD7
check_not_contains "guard: ...and nothing of it is printed [mutant: raw-session]" "some-host" "$gd_out"

# --- a machine without a readable token: an expired claim is free whoever held it, a live one cannot be told ---
mkdir -p "$tmp/gd-home-c"; : > "$tmp/gd-home-c/machine-token"
gd_plant GD3 "claim GD3 by feedfacefeedface/agent/sx at 2020-01-01T00:00:00Z (lease 6h)"
gd_ask "an expired claim goes on without a machine token [mutant: token-before-lease]" 0 a c s1 GD3; gd_silent
gd_ask "a live claim without a machine token stops with 14" 14 a c s1 GD5
check_contains "guard: ...naming the file to repair [mutant: token-path-dropped]" "$tmp/gd-home-c/machine-token" "$gd_out"

# --- the claim: what cannot be told ---
gd_bad() { # gd_bad <label> <rc of the last gd_ask> -- never called held
    check_contains "guard: ...$1 says it cannot tell" "cannot tell whose card" "$gd_out"
    check_not_contains "guard: ...and not that another session holds it" "held by another" "$gd_out"
}
gd_plant GD8 "a commit with no claim in it"
gd_ask "a claim whose message cannot be read as one stops with 14 [mutant: unclear-is-foreign]" 14 a a s1 GD8; gd_bad "a strange message"
gd_plant GD8 "claim GD8 by feedfacefeedface/agent/sx at yesterday (lease 6h)"
gd_ask "a claim whose time cannot be read stops with 14" 14 a a s1 GD8; gd_bad "an unreadable time"
mv "$gd_origin" "$gd_origin.away"
gd_ask "a remote that does not answer stops with 14 [mutant: failed-read-is-free]" 14 a a s1 GD5; gd_bad "a dead remote"
mv "$gd_origin.away" "$gd_origin"
gd_plant GD9 "claim GD9 by feedfacefeedface/agent/sx at $gd_now (lease 6h)"
gd_shim="$tmp/gd-shim"; mkdir -p "$gd_shim"
printf '%s\n' '#!/bin/bash' 'case " $* " in *" $GD_VERB "*) echo "$*" >> "$GD_LOG"; [ -z "${GD_DO:-}" ] || eval "$GD_DO" ;; esac' "exec \"$tb_real_git\" \"\$@\"" > "$gd_shim/git"
chmod +x "$gd_shim/git"
gd_out=$(PATH="$gd_shim:$PATH" GD_VERB=fetch GD_LOG="$tmp/gd-log" GD_DO='exit 1' gd_as a a s1 claim-card guard GD9); gd_rc=$?
check_rc "guard: a claim whose commit cannot be fetched stops with 14" 14 "$gd_rc"; gd_bad "an unread commit"
gd_t0=$SECONDS
gd_out=$(PATH="$gd_shim:$PATH" CLAIM_READ_TIMEOUT=1 GD_VERB=ls-remote GD_LOG="$tmp/gd-log" GD_DO='exec sleep 60' gd_as a a s1 claim-card guard GD9); gd_rc=$?
check_rc "guard: a remote that never answers stops with 14 [mutant: unbounded-read]" 14 "$gd_rc"
check_contains "guard: ...and the message names the limit that can be raised [mutant: limit-unnamed]" "CLAIM_READ_TIMEOUT, now 1 s" "$gd_out"
[ $((SECONDS - gd_t0)) -lt 40 ]; check_rc "guard: ...within its time limit" 0 $?

# --- one read of the remote for the claim and the branch together, in a repository with one session ---
gd_as a a s1 claim-card claim GD10 >/dev/null
git -C "$gd_a" checkout -q -b gd-one; git -C "$gd_a" commit -q --allow-empty -m one; git -C "$gd_a" push -q origin gd-one
: > "$tmp/gd-log"
for gd_v in ls-remote fetch; do
    PATH="$gd_shim:$PATH" GD_VERB="$gd_v" GD_LOG="$tmp/gd-log" gd_as a a s1 claim-card guard GD10 gd-one >/dev/null
done
gd_n=$(grep -c . "$tmp/gd-log")
check_rc "guard: an own claim and an own branch cost one read of the remote [mutant: two-reads]" 1 "$gd_n"

# --- the head of the lane branch on the remote ---
gd_head() { git -C "$gd_origin" rev-parse "refs/heads/$1"; }
gd_ask "a branch the remote does not have goes on" 0 a a s1 GD10 gd-none; gd_silent
gd_ask "the local tip goes on" 0 a a s1 GD10 gd-one; gd_silent
git -C "$gd_a" commit -q --allow-empty -m two
gd_ask "an ancestor of the local tip goes on" 0 a a s1 GD10 gd-one; gd_silent
git -C "$gd_a" push -q origin gd-one
git -C "$gd_a" reset -q --soft HEAD~2; git -C "$gd_a" commit -q --allow-empty -m squashed
gd_ask "an earlier tip of the branch goes on after a squash that is not pushed yet" 0 a a s1 GD10 gd-one; gd_silent
git -C "$gd_a" push -q --force-with-lease origin gd-one
gd_ask "a squash pushed with a lease goes on" 0 a a s1 GD10 gd-one; gd_silent
# the queue's push: a detached head no branch of this clone ever pointed at
gd_c=$(git -C "$gd_a" commit-tree "HEAD^{tree}" -p "$(git -C "$gd_a" rev-parse origin/main)" -m "rebased by the queue")
git -C "$gd_a" push -q --force origin "$gd_c:refs/heads/gd-one"
gd_ask "a detached head this clone pushed goes on [mutant: no-push-record]" 0 a a s1 GD10 gd-one; gd_silent
# a single-branch clone keeps no remote-tracking ref for the lane: the records of the timer and of the queue answer
gd_swarm="$(git -C "$gd_a" rev-parse --absolute-git-dir)/maxine-agents"
mkdir -p "$gd_swarm/branch-push" "$gd_swarm/swarm/lanes"
gd_rec() { # gd_rec <label> <file> <content with @ for the sha>
    git -C "$gd_a" update-ref -d refs/remotes/origin/gd-one
    gd_ask "(fixture) with no record of the push the head is unknown" 19 a a s1 GD10 gd-one
    printf '%s\n' "$3" | sed "s/@/$gd_c/" > "$2"
    gd_ask "$1" 0 a a s1 GD10 gd-one; gd_silent
    rm -f "$2"
}
gd_rec "a head branch-push.sh recorded as pushed goes on" "$gd_swarm/branch-push/b.gd-one.1" "sha=@"
gd_rec "a head the lane journal records as pushed by the queue goes on" "$gd_swarm/swarm/lanes/GD10.json" '{"card":"GD10","head":"@"}'
gd_rec "a head a speculation record names goes on" "$gd_swarm/swarm/spec-GD10" "GD10	@"
gd_rec "a head the queue recorded before a push whose answer it never got goes on" "$gd_swarm/swarm/pushing-GD10" "@"
printf 'sha=\ndiv_sha=%s\n' "$gd_c" > "$gd_swarm/branch-push/b.gd-one.1"
gd_ask "a head branch-push.sh recorded as somebody else's stops" 19 a a s1 GD10 gd-one
rm -f "$gd_swarm/branch-push/b.gd-one.1"

# another clone moves the branch
git -C "$gd_b" fetch -q origin; git -C "$gd_b" checkout -q -b gd-one origin/gd-one
git -C "$gd_b" commit -q --allow-empty -m theirs; git -C "$gd_b" push -q origin gd-one
gd_f=$(gd_head gd-one)
gd_ask "a head another clone pushed stops with 19 [mutant: no-head-check]" 19 a a s1 GD10 gd-one
check_contains "guard: ...naming the commit" "$gd_f" "$gd_out"
case "$gd_out" in *"to keep it, fetch it"*"bring it into the local gd-one (fast-forward or rebase)"*"--adopt goes on WITHOUT it"*) true ;; *) false ;; esac
check_rc "guard: ...and first the way that keeps it, then what --adopt does to it [mutant: adopt-named-first]" 0 $?
git -C "$gd_a" fetch -q origin
gd_ask "a head known here only through a fetch stops [mutant: fetched-is-ours]" 19 a a s1 GD10 gd-one
gd_as a a s1 swarm-lane set GD10 branch=gd-one >/dev/null
gd_ask "with no branch named, the lane journal's branch is asked about" 19 a a s1 GD10
gd_ask "- asks about the claim alone" 0 a a s1 GD10 -; gd_silent
gd_ask "--adopt lets it through [mutant: adopt-ignored]" 0 a a s1 GD10 gd-one --adopt
gd_prog=$(gd_as a a s1 swarm-lane get GD10 progress)
check_contains "guard: ...and the lane's journal records who adopted which commit [mutant: adopt-unrecorded]" "set aside the remote head $gd_f of gd-one by $(gd_holder GD10) at " "$gd_prog"
gd_ask "an adopted head goes on afterwards" 0 a a s1 GD10 gd-one; gd_silent
gd_as a a s1 swarm-lane set GD10 "progress=other text" >/dev/null
gd_ask "...also once the journal's one field says something else [mutant: adoption-in-one-field]" 0 a a s1 GD10 gd-one; gd_silent
gd_log="$gd_a/.claude/.claim-reap.log"
check_contains "guard: ...because the claims' log keeps the record [mutant: adoption-in-one-field]" "	adopted	GD10	set aside the remote head $gd_f of gd-one	$(gd_holder GD10)" "$(cat "$gd_log" 2>/dev/null)"
git -C "$gd_a" reset -q --hard origin/gd-one
gd_ask "a head this clone builds on goes on" 0 a a s1 GD10 gd-one; gd_silent

# a clone made with -o upstream: claims live on origin alone, but the lane's branch is asked about where the lane is pushed
gd_c="$tmp/gd-c"; git clone -q -o upstream "$gd_origin" "$gd_c"
git -C "$gd_c" checkout -q -b gd-up; git -C "$gd_c" commit -q --allow-empty -m up; git -C "$gd_c" push -q upstream gd-up
gd_ask "with no remote named origin a card with no branch goes on" 0 c a s1 GD20; gd_silent
gd_ask "...and so does the own branch on the remote that takes its place [mutant: origin-only]" 0 c a s1 GD20 gd-up; gd_silent
gd_new=$(git -C "$gd_c" commit-tree "HEAD^{tree}" -p "HEAD^" -m "rebased by the queue" </dev/null)
git -C "$gd_c" push -q --force upstream "$gd_new:refs/heads/gd-up"
gd_ask "...and a detached head this clone pushed there [mutant: origin-tracking]" 0 c a s1 GD20 gd-up; gd_silent
git -C "$gd_b" fetch -q origin; git -C "$gd_b" checkout -q -b gd-up origin/gd-up
git -C "$gd_b" commit -q --allow-empty -m "theirs, on gd-up"; git -C "$gd_b" push -q origin gd-up
git -C "$gd_c" fetch -q upstream
gd_ask "a head another clone pushed there stops with 19 [mutant: origin-only]" 19 c a s1 GD20 gd-up
check_contains "guard: ...naming the commit" "the head of gd-up on the remote is $(gd_head gd-up)" "$gd_out"
check_contains "guard: ...and the remote to fetch it from" "git fetch upstream gd-up" "$gd_out"
git -C "$gd_c" remote add fork "$gd_origin"; git -C "$gd_c" config --unset branch.main.remote
gd_ask "with several remotes, none of them origin and none chosen, a branch cannot be told: 14 [mutant: no-remote-is-free]" 14 c a s1 GD20 gd-up; gd_bad "no chosen remote"
check_contains "guard: ...naming the way to choose one" "git config checkout.defaultRemote" "$gd_out"
gd_ask "...while a card with no branch still goes on" 0 c a s1 GD20; gd_silent
gd_ask "...and --remote, the queue's own choice, tells: 19" 19 c a s1 GD20 gd-up --remote=fork
git -C "$gd_c" config checkout.defaultRemote upstream
gd_ask "...as does one chosen in the config: 19" 19 c a s1 GD20 gd-up
git -C "$gd_c" remote remove fork; git -C "$gd_c" remote remove upstream
gd_ask "a clone without any remote goes on, with a branch too [mutant: none-is-unreadable]" 0 c a s1 GD20 gd-up; gd_silent

# --- --adopt on a claim ---
gd_t0=$SECONDS
gd_out=$(PATH="$gd_shim:$PATH" CLAIM_READ_TIMEOUT=3 GD_VERB=push GD_LOG="$tmp/gd-log" GD_DO='exec sleep 150' gd_as a a s2 claim-card guard GD6 --adopt); gd_rc=$?
check_rc "guard: an adopt whose push never ends stops with 14 [mutant: unbounded-adopt]" 14 "$gd_rc"
[ $((SECONDS - gd_t0)) -lt 120 ]; check_rc "guard: ...within its time limit [mutant: unbounded-adopt]" 0 $?
check_contains "guard: ...which the message names, with what raises it" "did not end within 36 s, 12 times CLAIM_READ_TIMEOUT (now 3 s)" "$gd_out"
[ "$(gd_holder GD6)" = "$gd_me" ]; check_rc "guard: ...and the claim is still its holder's" 0 $?
gd_ask "--adopt takes the claim of another session of this machine over" 0 a a s2 GD6 --adopt
[ "$(gd_holder GD6)" = "${gd_me%/*}/s2" ]; check_rc "guard: ...by claim-card.sh adopt's rule: the claim names this session now" 0 $?
check_contains "guard: ...recorded in the lane's journal" "adopted the claim of $gd_me by ${gd_me%/*}/s2 at " "$(gd_as a a s2 swarm-lane get GD6 progress)"
gd_before=$(git -C "$gd_origin" rev-parse refs/maxine-agents/claim/GD5)
gd_ask "--adopt lets the claim of another machine through" 0 a a s1 GD5 --adopt
[ "$(git -C "$gd_origin" rev-parse refs/maxine-agents/claim/GD5)" = "$gd_before" ]; check_rc "guard: ...and never rewrites that claim [mutant: adopt-rewrites]" 0 $?
check_contains "guard: ...recorded in the lane's journal" "adopted the claim of $gd_far by $gd_me at " "$(gd_as a a s1 swarm-lane get GD5 progress)"
gd_ask "...for that one step only: the next one stops again" 19 a a s1 GD5
gd_plant GD8 "a commit with no claim in it"
gd_ask "--adopt cannot let through what cannot be read" 14 a a s1 GD8 --adopt

check_contains "guard: ...and the earlier adoption is still in the claims' log [mutant: adoption-in-one-field]" "set aside the remote head $gd_f of gd-one" "$(cat "$gd_log")"

# --- the queue's options: --facts prints a key for the live claim's holder and the branch's head, --held-by=<key> takes a
# claim of that holder for this session's own ---
gd_ask "--facts on an own claim" 0 a a s2 GD6 gd-one --facts
[ "${gd_out#*$'\n'}" = "head=$(gd_head gd-one)" ] && printf '%s\n' "${gd_out%%$'\n'*}" | grep -Eq '^holder=[0-9]+$'
check_rc "guard: ...prints a key for the holder and the head alone ($gd_out)" 0 $?
gd_key="${gd_out%%$'\n'*}"; gd_key="${gd_key#holder=}"
gd_old=$(git -C "$gd_a" rev-parse gd-one)
gd_new=$(git -C "$gd_a" commit-tree "$gd_old^{tree}" -p "$gd_old" -m "pushed from here" </dev/null)
git -C "$gd_a" push -q origin "$gd_new:refs/heads/gd-lag"
gd_ask "--facts on a head this clone pushed" 0 a a s2 GD6 gd-lag --facts
check_contains "guard: ...names it" "head=$gd_new" "$gd_out"
git -C "$gd_a" update-ref refs/remotes/origin/gd-lag "$gd_old"
gd_ask "--facts with another head in the remote-tracking ref" 0 a a s2 GD6 gd-lag --facts
check_contains "guard: ...names that one, so that the push is refused [mutant: tracking-ignored]" "head=$gd_old" "$gd_out"
gd_out=$(cd "$gd_a" && MAXINE_AGENTS_HOME_DIR="$tmp/gd-home-a" MAXINE_AGENTS_SESSION_ID=s1 "$claim" guard GD5 - --facts 2>/dev/null); gd_rc=$?
check_rc "guard: --facts on another session's claim still stops" 19 "$gd_rc"
gd_farkey="${gd_out%%$'\n'*}"; gd_farkey="${gd_farkey#holder=}"
[ -n "$gd_farkey" ] && [ "$gd_farkey" != "$gd_key" ] && [ "${gd_out#*$'\n'}" = "head=" ]; check_rc "guard: ...and prints that holder's key on stdout" 0 $?
gd_ask "--held-by the holder's key goes on [mutant: held-by-ignored]" 0 a a s1 GD5 - "--held-by=$gd_farkey"; gd_silent
gd_ask "--held-by another holder's key stops [mutant: held-by-anyone]" 19 a a s1 GD5 - "--held-by=$gd_key"
gd_ask "--held-by nobody stops [mutant: held-by-anyone]" 19 a a s1 GD5 - --held-by=
gd_ask "--held-by the name a refusal prints stops: the message hands over no way past it [mutant: held-by-name]" 19 a a s1 GD5 - "--held-by=$gd_far"
check_not_contains "guard: ...nor does it print the key" "$gd_farkey" "$gd_out"

# --- CLAIM_GH_REPO ---
gd_gh() { (cd "$gd_a" && MAXINE_AGENTS_HOME_DIR="$tmp/gd-home-$1" MAXINE_AGENTS_SESSION_ID="$2" CLAIM_GH_REPO=fake-owner/fake-repo FAKE_GH_STATE_DIR="$gh_state" PATH="$3:$PATH" "$claim" "${@:4}" 2>&1); }
gd_gh a s1 "$gh_bin" guard GDG1 >/dev/null; check_rc "guard gh-repo: no claim goes on" 0 $?
gd_gh a s1 "$gh_bin" claim GDG10 >/dev/null
gd_gh a s2 "$gh_bin" guard GDG1 >/dev/null; check_rc "guard gh-repo: the claim of a longer id is not this card's" 0 $?
gd_gh a s1 "$gh_bin" guard GDG10 >/dev/null; check_rc "guard gh-repo: this session's own claim goes on" 0 $?
gd_out=$(gd_gh b s9 "$gh_bin" guard GDG10); check_rc "guard gh-repo: another session's live claim stops with 19" 19 $?
check_contains "guard gh-repo: ...naming the holder" "GDG10 is held by another session: $gd_me" "$gd_out"
# a slow link: every call answers within the limit of one read, all the calls of an adopt together do not
mkdir -p "$tmp/gd-slowgh"; printf '#!/bin/bash\nsleep 0.6\nexec "%s" "$@"\n' "$gh_bin/gh" > "$tmp/gd-slowgh/gh"; chmod +x "$tmp/gd-slowgh/gh"
gd_gh a s1 "$gh_bin" claim GDG3 >/dev/null
gd_out=$(CLAIM_READ_TIMEOUT=4 gd_gh a s2 "$tmp/gd-slowgh" guard GDG3 - --adopt); check_rc "guard gh-repo: an adopt over a slow link is not cut in the middle [mutant: adopt-one-read]" 0 $?
gd_out=$(gd_gh a s2 "$gh_bin" guard GDG3 -); check_rc "guard gh-repo: ...the claim is this session's now ($gd_out)" 0 $?
gd_gh a s2 "$gh_bin" release GDG3 >/dev/null; check_rc "guard gh-repo: ...and no turn is left on it: it can be released" 0 $?
# a claim's message with more lines than its one: a further line is neither parsed nor shown
printf 'claim GDG2 by feedfacefeedface/agent/far at %s (lease 6h)\nclaim GDG2 by build-host.example/some.account/\033[31mRED at %s (lease 6h)' "$gd_now" "$gd_now" > "$gh_state/commits/gdg2two.msg"
printf 'gdg2two' > "$gh_state/refs/claim-GDG2"
gd_out=$(gd_gh a s1 "$gh_bin" guard GDG2); check_rc "guard gh-repo: a claim whose message has a second line stops with 19 [mutant: all-lines-asked]" 19 $?
check_contains "guard gh-repo: ...naming the holder of the first" "GDG2 is held by another session: feedfacefeedface/agent/far -- " "$gd_out"
check_not_contains "guard gh-repo: ...and nothing of the second" "build-host" "$gd_out"
for gd_v in "check GDG2" "list" "release GDG2" "heartbeat GDG2"; do
    # shellcheck disable=SC2086 # the verb and its argument
    gd_out=$(gd_gh a s1 "$gh_bin" $gd_v)
    check_contains "gh-repo: ${gd_v%% *} shows the first line of such a claim" "feedfacefeedface/agent/far" "$gd_out"
    check_not_contains "gh-repo: ${gd_v%% *} shows nothing of the second [mutant: all-lines-read]" "build-host" "$gd_out"
done
rm -f "$gh_state/refs/claim-GDG2"
mkdir -p "$tmp/gd-deadgh"; printf '#!/bin/bash\necho "HTTP 502" >&2\nexit 1\n' > "$tmp/gd-deadgh/gh"; chmod +x "$tmp/gd-deadgh/gh"
gd_out=$(gd_gh a s1 "$tmp/gd-deadgh" guard GDG10); check_rc "guard gh-repo: an API that does not answer stops with 14" 14 $?; gd_bad "a dead API"
gd_out=$(gd_gh a s1 "$gd_shim" guard GDG10); check_rc "guard gh-repo: gh absent stops with 14" 14 $?; gd_bad "no gh"

# --- kanban.sh move <id> in-progress asks the same question ---
gd_files() { (cd "$gd_a/kanban" && ls ./*/GD1-x.md); }
git -C "$gd_a" checkout -q main
gd_as b b s9 claim-card claim GD1 >/dev/null   # refused: GD1 is claimed (expired) -- plant instead
gd_plant GD1 "claim GD1 by $gd_far at $gd_now (lease 6h)"
gd_out=$(gd_as a a s1 kanban move GD1 in-progress); check_rc "move: a card another session holds is refused with 19 [mutant: move-unasked]" 19 $?
check_contains "move: ...naming the holder" "$gd_far" "$gd_out"
[ "$(gd_files)" = ./backlog/GD1-x.md ]; check_rc "move: ...and is not moved" 0 $?
gd_plant GD8 "a commit with no claim in it"
gd_out=$(gd_as a a s1 kanban move GD8 in-progress); check_rc "move: an unreadable claim stops with 14 [mutant: move-19-only]" 14 $?
gd_out=$(gd_as a a s1 kanban move GD1 review); check_rc "move: to any other state asks nothing" 0 $?
gd_out=$(gd_as a a s1 kanban move GD1 in-progress --adopt); check_rc "move: --adopt lets it through [mutant: move-drops-adopt]" 0 $?
[ "$(gd_files)" = ./in-progress/GD1-x.md ]; check_rc "move: ...and the card is in progress" 0 $?
check_contains "move: ...recorded in the lane's journal" "adopted the claim of $gd_far by $gd_me at " "$(gd_as a a s1 swarm-lane get GD1 progress)"
gd_out=$(gd_as a a s1 kanban move GD2 in-progress)
[ "$gd_out" = "moved GD2 -> kanban/in-progress/" ]; check_rc "move: an own card prints what it printed before ($gd_out)" 0 $?
# a card whose lane is in the journal: the head of its branch is asked about too
git -C "$gd_a" push -q origin main main:refs/heads/gd-move; git -C "$gd_a" branch -q gd-move main
gd_as a a s1 swarm-lane set GD12 branch=gd-move >/dev/null
git -C "$gd_b" fetch -q origin; git -C "$gd_b" checkout -q -b gd-move origin/gd-move
git -C "$gd_b" commit -q --allow-empty -m "theirs, on gd-move"; git -C "$gd_b" push -q origin gd-move
gd_f=$(gd_head gd-move)
gd_out=$(gd_as a a s1 kanban move GD12 in-progress); check_rc "move: a lane whose head another clone pushed is refused with 19 [mutant: move-claim-only]" 19 $?
check_contains "move: ...naming the commit" "$gd_f" "$gd_out"
[ -f "$gd_a/kanban/backlog/GD12-x.md" ]; check_rc "move: ...and the card is not moved" 0 $?
gd_out=$(gd_as a a s1 kanban move GD12 in-progress --adopt); check_rc "move: --adopt lets that through too [mutant: move-drops-adopt]" 0 $?
[ -f "$gd_a/kanban/in-progress/GD12-x.md" ]; check_rc "move: ...and the card is in progress" 0 $?
[ "$(gd_head gd-move)" = "$gd_f" ]; check_rc "move: ...with the commit still on the remote" 0 $?

# =============================================================================
# No shipped file still names a lock branch, the old local caches or a short-name claim read.
# =============================================================================
old_names=$(grep -rnE 'heads/(claim|gate-clear|devloop)|refs/devloop|ls-remote --heads origin "(claim|gate-clear)|refs/remotes/origin/claim' "$repo_root/plugins")
[ -z "$old_names" ] && report "no file under plugins/ names an old lock ref" 0 \
    || report "old lock ref names remain under plugins/: $old_names" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-claim-card: ok (all checks passed)"
    exit 0
fi
echo "check-claim-card: $fail check(s) failed" >&2
exit 1
