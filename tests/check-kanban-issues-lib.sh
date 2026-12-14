#!/bin/bash
# tests/check-kanban-issues-lib.sh -- selftest for the Issues-backed kanban
# read/write layer (plugins/maxine-agents/scripts/kanban-issues-lib.sh, LOOP4),
# using tests/lib/fixture-repo.sh's make_fake_gh shim throughout:
#
#   - _kanban_issues_repo's resolution precedence (KANBAN_ISSUES_REPO env
#     wins outright > devloop_config kanban.repo > derive from `git remote
#     get-url origin`, both the git@github.com: and https://github.com/
#     remote-URL forms).
#   - issues_upsert_card's create-then-update round trip (labels, body,
#     open/closed).
#   - the title-mismatch refusal (staging a DIFFERENT title onto an id that
#     already has a mirror Issue must refuse, not clobber).
#   - issues_set_state, issues_clear_gate_label, issues_body_only.
#   - issues_card_ready_verdict's six verdicts (ready/claimed/dep-blocked/
#     gate-blocked/caps-blocked/no-id) and issues_list_ready's end-to-end
#     rarest-first ordering.
#   - _issues_cache_ensure_gitignore (LOOP25 / Issue #45): a real, successful
#     _issues_fetch (driven via issues_list_ready) ensures its own
#     .gitignore entry in a fixture that started with none, is idempotent
#     across repeated fetches, and tolerates a read-only .gitignore without
#     failing the fetch.
#   - LOOP173 (#286): _issues_cache_ensure_gitignore is a no-op when the
#     work tree already ignores the cache path (by any rule), appends once
#     plus one stderr line otherwise, and falls back to a quiet append when
#     the root is not a git work tree.
#   - _issues_wait_visible succeeding immediately once the shim's issue is
#     visible.
#
# Every call runs the two libs in a FRESH /bin/bash -c subprocess
# (issues_call, mirroring tests/check-config-resolver.sh's resolver_call) so
# lib/config.sh's per-process root/config cache can never leak between
# fixtures. A handful of assertions need to inspect what a function SET in
# $ISSUES_LAST_ERROR/$ISSUES_LAST_ACTION -- since those don't survive a
# subprocess boundary, issues_call_globals below runs the call and then
# echoes them back out as plain lines.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. Deliberately no `set -e` -- most of this script's job is
# checking commands that are SUPPOSED to fail (rc 1); `set -u` still catches
# unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
export KANBAN_LIB="$plugin_root/scripts/kanban-lib.sh"
export KANBAN_ISSUES_LIB="$plugin_root/scripts/kanban-issues-lib.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-issues-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# Normalize away a possible double slash (macOS's $TMPDIR already ends in
# "/") -- see tests/check-kanban-lib.sh for the full explanation; several
# helpers below round-trip paths through `cd ... && pwd`, so a literal
# double slash baked into $tmp would silently break a prefix/equality match.
tmp=$(cd "${tmp:?}" && pwd) || exit 1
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

check_case() {
    # check_case <label> <expected_rc> <expected_out> <actual_rc> <actual_out>
    if [ "$4" = "$2" ] && [ "$5" = "$3" ]; then
        report "$1" 0
    else
        report "$1 (expected rc=$2 out=[$3], got rc=$4 out=[$5])" 1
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

# issues_call <fn> [args...] -- run one kanban-lib.sh + kanban-issues-lib.sh
# function in a fresh bash process (matches claim-card.sh/kanban.sh's own
# sourcing order: kanban-lib.sh first, kanban-issues-lib.sh second).
issues_call() {
    /bin/bash -c '. "$KANBAN_LIB" && . "$KANBAN_ISSUES_LIB" && "$@"' _ "$@"
}

# issues_call_globals <fn> [args...] -- like issues_call, but the function's
# own stdout is followed by "RC=<n>", "ACTION=<...>", "ERROR=<...>" lines so
# a caller in a DIFFERENT process can inspect $ISSUES_LAST_ACTION/
# $ISSUES_LAST_ERROR, which a plain subprocess call can't hand back.
issues_call_globals() {
    /bin/bash -c '
        . "$KANBAN_LIB" && . "$KANBAN_ISSUES_LIB"
        "$@"; rc=$?
        printf "RC=%s\nACTION=%s\nERROR=%s\n" "$rc" "$ISSUES_LAST_ACTION" "$ISSUES_LAST_ERROR"
        exit "$rc"
    ' _ "$@"
}
# field_from <output> <prefix> -- pull "PREFIX=<value>" (to end of line) out
# of issues_call_globals's captured output.
field_from() {
    printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1
}

# write_fixture_issue <state_dir> <number> <open|closed> <labels-csv>
#   [title] [body] -- hand-write an issue straight into the fake-gh shim's
# on-disk format (tests/lib/fixture-repo.sh's make_fake_gh header comment),
# bypassing `gh issue create` entirely -- lets a verdict fixture (dep-
# blocked/gate-blocked/no-id/...) be built directly instead of round-
# tripping through issues_upsert_card. Uses system jq directly: this is
# fixture-setup/assertion code inspecting/building test-double state, not
# the plugin's own shipped behavior (see this task's jq carve-out).
write_fixture_issue() {
    local sdir="$1" num="$2" st="$3" labels_csv="$4" title="${5:-fixture}" body="${6:-fixture body}"
    local labels_json
    mkdir -p "$sdir/issues"
    labels_json=$(printf '%s' "$labels_csv" | tr ',' '\n' | grep -v '^$' | jq -R . | jq -s .)
    jq -n --arg title "$title" --arg body "$body" --arg state "$st" --argjson labels "$labels_json" \
        '{title:$title, body:$body, labels:$labels, state:$state}' > "$sdir/issues/$num.json"
}

# =============================================================================
# _kanban_issues_repo -- resolution precedence. No gh/fake-gh needed here at
# all: this function is pure git + devloop_config.
# =============================================================================
env_repo="$tmp/env-repo"
make_fixture_repo "$env_repo" '{"kanban":{"repo":"config-owner/config-repo"}}'
git -C "$env_repo" remote add origin "https://github.com/origin-owner/origin-repo.git"

out=$(cd "$env_repo" && KANBAN_ISSUES_REPO="env-owner/env-repo" issues_call _kanban_issues_repo); rc=$?
check_case "_kanban_issues_repo: KANBAN_ISSUES_REPO env wins outright over config AND origin" 0 "env-owner/env-repo" "$rc" "$out"

out=$(cd "$env_repo" && issues_call _kanban_issues_repo); rc=$?
check_case "_kanban_issues_repo: devloop_config kanban.repo wins over origin when no env" 0 "config-owner/config-repo" "$rc" "$out"

derive_repo="$tmp/derive-repo"
make_fixture_repo "$derive_repo"
git -C "$derive_repo" remote add origin "git@github.com:ssh-owner/ssh-repo.git"
out=$(cd "$derive_repo" && issues_call _kanban_issues_repo); rc=$?
check_case "_kanban_issues_repo: derives owner/repo from a git@github.com: origin URL" 0 "ssh-owner/ssh-repo" "$rc" "$out"

derive_repo_https="$tmp/derive-repo-https"
make_fixture_repo "$derive_repo_https"
git -C "$derive_repo_https" remote add origin "https://github.com/https-owner/https-repo.git"
out=$(cd "$derive_repo_https" && issues_call _kanban_issues_repo); rc=$?
check_case "_kanban_issues_repo: derives owner/repo from an https://github.com/ origin URL" 0 "https-owner/https-repo" "$rc" "$out"

no_remote_repo="$tmp/no-remote-repo"
make_fixture_repo "$no_remote_repo"
out=$(cd "$no_remote_repo" && issues_call _kanban_issues_repo); rc=$?
check_case "_kanban_issues_repo: unresolvable (no env/config/origin) -> rc1 empty" 1 "" "$rc" "$out"

# =============================================================================
# Shared fixture for the rest of the file: a fake-gh shim + a fixed
# KANBAN_ISSUES_REPO/CLAIM_GH_REPO (same fake repo backs both, so a
# "claimed" verdict test can seed a claim ref via the SAME shim without a
# real git remote at all) + a plain KANBAN_ROOT for the offline-cache path.
# =============================================================================
gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
issues_root="$tmp/issues-root"
mkdir -p "$issues_root/.claude"

export PATH="$gh_bin:$PATH"
export FAKE_GH_STATE_DIR="$gh_state"
export KANBAN_ISSUES_REPO="fake-owner/fake-repo"
export CLAIM_GH_REPO="fake-owner/fake-repo"
export KANBAN_ROOT="$issues_root"

# =============================================================================
# issues_upsert_card -- create-then-update round trip (labels, body, state).
# =============================================================================
card1="$tmp/CARD1.md"
cat > "$card1" <<'CARDEOF'
---
id: CARD1
epic: demo
gate: "manual:owner"
requires: [capA]
depends_on: [DEP9]
---
# CARD1 -- Card One

Body line one.
Body line two.
CARDEOF

out=$(issues_call_globals issues_upsert_card "$card1" backlog)
rc=$(field_from "$out" RC); action=$(field_from "$out" ACTION); err=$(field_from "$out" ERROR)
check_rc "issues_upsert_card: create succeeds" 0 "$rc"
check_case "issues_upsert_card: create reports ISSUES_LAST_ACTION=created" 0 "created" 0 "$action"

created_json=$(cat "$gh_state/issues/1.json")
title=$(printf '%s' "$created_json" | jq -r .title)
body=$(printf '%s' "$created_json" | jq -r .body)
state=$(printf '%s' "$created_json" | jq -r .state)
labels=$(printf '%s' "$created_json" | jq -r '.labels | sort | join(",")')
check_case "issues_upsert_card: created issue title == the card's # heading" 0 "CARD1 -- Card One" 0 "$title"
check_contains "issues_upsert_card: created issue body carries the card body verbatim" "Body line one." "$body"
check_case "issues_upsert_card: created issue is open (state != done)" 0 "open" 0 "$state"
check_contains "issues_upsert_card: created issue carries id:CARD1" "id:CARD1" "$labels"
check_contains "issues_upsert_card: created issue carries state:backlog" "state:backlog" "$labels"
check_contains "issues_upsert_card: created issue carries gate:manual:owner" "gate:manual:owner" "$labels"
check_contains "issues_upsert_card: created issue carries requires:capA" "requires:capA" "$labels"
check_contains "issues_upsert_card: created issue carries depends:DEP9" "depends:DEP9" "$labels"
# LOOP118: with the default access.lockConversations=false, creation makes no lock call
if grep -q '/lock' "$gh_state/calls.log" || [ -f "$gh_state/issues/1.locked" ]; then
    report "issues_upsert_card: default access.lockConversations=false -> no lock call" 1
else
    report "issues_upsert_card: default access.lockConversations=false -> no lock call" 0
fi

out=$(issues_call_globals issues_upsert_card "$card1" "done")
rc=$(field_from "$out" RC); action=$(field_from "$out" ACTION)
check_rc "issues_upsert_card: update (same id) succeeds" 0 "$rc"
check_case "issues_upsert_card: update reports ISSUES_LAST_ACTION=updated" 0 "updated" 0 "$action"

updated_json=$(cat "$gh_state/issues/1.json")
updated_num_count=$(find "$gh_state/issues" -name '*.json' | wc -l | tr -d ' ')
check_case "issues_upsert_card: update reuses issue #1 (no new issue created)" 0 "1" 0 "$updated_num_count"
state=$(printf '%s' "$updated_json" | jq -r .state)
labels=$(printf '%s' "$updated_json" | jq -r '.labels | sort | join(",")')
check_case "issues_upsert_card: state:done transition closes the issue" 0 "closed" 0 "$state"
check_contains "issues_upsert_card: label set updated to state:done" "state:done" "$labels"
case "$labels" in
    *state:backlog*) report "issues_upsert_card: stale state:backlog label removed on update (labels=$labels)" 1 ;;
    *) report "issues_upsert_card: stale state:backlog label removed on update" 0 ;;
esac

# =============================================================================
# Title-mismatch refusal (FIX213-style): a DIFFERENT card reusing id:CARD1
# must be refused, never silently clobber the existing mirror Issue.
# =============================================================================
card1_impostor="$tmp/CARD1-impostor.md"
cat > "$card1_impostor" <<'CARDEOF'
---
id: CARD1
---
# CARD1 -- A Totally Different Title

Impostor body.
CARDEOF

out=$(issues_call_globals issues_upsert_card "$card1_impostor" backlog)
rc=$(field_from "$out" RC); err=$(field_from "$out" ERROR)
check_rc "issues_upsert_card: title mismatch on an existing id -> refused (rc1)" 1 "$rc"
check_contains "issues_upsert_card: refusal names the reason" "refusing to overwrite" "$err"

unchanged_json=$(cat "$gh_state/issues/1.json")
unchanged_title=$(printf '%s' "$unchanged_json" | jq -r .title)
unchanged_body=$(printf '%s' "$unchanged_json" | jq -r .body)
check_case "issues_upsert_card: refused write left the original title untouched" 0 "CARD1 -- Card One" 0 "$unchanged_title"
case "$unchanged_body" in
    *"Impostor body."*) report "issues_upsert_card: refused write must NOT have clobbered the body" 1 ;;
    *) report "issues_upsert_card: refused write left the original body untouched" 0 ;;
esac

# =============================================================================
# issues_upsert_card -- depends_on: label derivation edge cases (LOOP21,
# Issue #39): a card with MULTIPLE deps gets one depends:<id> label PER
# entry (the CARD1 fixture above only ever exercised a single-entry list);
# an EMPTY `depends_on: []` gets none at all. Looked up via
# _issues_number_for_id rather than a hardcoded issue number so this stays
# correct regardless of how many issues earlier sections in this file
# create.
# =============================================================================
card_multidep="$tmp/MULTIDEP.md"
cat > "$card_multidep" <<'CARDEOF'
---
id: MULTIDEP
depends_on: [FIX1, FIX2]
---
# MULTIDEP -- Multi-Dep Card
CARDEOF
issues_call issues_upsert_card "$card_multidep" backlog >/dev/null
multidep_num=$(issues_call _issues_number_for_id MULTIDEP)
multidep_labels=$(jq -r '.labels | sort | join(",")' "$gh_state/issues/$multidep_num.json")
check_contains "issues_upsert_card: depends_on: [FIX1, FIX2] -> carries depends:FIX1" "depends:FIX1" "$multidep_labels"
check_contains "issues_upsert_card: depends_on: [FIX1, FIX2] -> carries depends:FIX2" "depends:FIX2" "$multidep_labels"

card_emptydep="$tmp/EMPTYDEP.md"
cat > "$card_emptydep" <<'CARDEOF'
---
id: EMPTYDEP
depends_on: []
---
# EMPTYDEP -- Empty-Dep Card
CARDEOF
issues_call issues_upsert_card "$card_emptydep" backlog >/dev/null
emptydep_num=$(issues_call _issues_number_for_id EMPTYDEP)
emptydep_labels=$(jq -r '.labels | join(",")' "$gh_state/issues/$emptydep_num.json")
case "$emptydep_labels" in
    *depends:*) report "issues_upsert_card: depends_on: [] must carry NO depends: label (labels=$emptydep_labels)" 1 ;;
    *) report "issues_upsert_card: depends_on: [] carries no depends: label" 0 ;;
esac

# =============================================================================
# issues_set_state -- state:*/open-closed only, no body/title rewrite.
# =============================================================================
out=$(issues_call_globals issues_set_state CARD1 backlog)
rc=$(field_from "$out" RC)
check_rc "issues_set_state: CARD1 -> backlog succeeds" 0 "$rc"
reopened_json=$(cat "$gh_state/issues/1.json")
check_case "issues_set_state: reopened (state=open)" 0 "open" 0 "$(printf '%s' "$reopened_json" | jq -r .state)"
check_contains "issues_set_state: body left untouched by a state-only move" "Body line one." "$(printf '%s' "$reopened_json" | jq -r .body)"

out=$(issues_call_globals issues_set_state CARD1 "done")
rc=$(field_from "$out" RC)
check_rc "issues_set_state: CARD1 -> done succeeds (closes again)" 0 "$rc"
check_case "issues_set_state: closed after -> done" 0 "closed" 0 "$(jq -r .state "$gh_state/issues/1.json")"

out=$(issues_call_globals issues_set_state NO-SUCH-ID backlog)
rc=$(field_from "$out" RC); err=$(field_from "$out" ERROR)
check_rc "issues_set_state: unknown id -> rc1" 1 "$rc"
check_contains "issues_set_state: unknown id names 'no Issue found'" "no Issue found" "$err"

# LOOP219: no private temp file can be made (TMPDIR unusable). A stderr-capture-only fetch degrades (rc 0,
# detail discarded -- never a predictable name); a writer fails closed with a named error.
out=$(TMPDIR=/nonexistent/x issues_call _issues_fetch 2>/dev/null); rc=$?
check_rc "_issues_fetch: with no usable TMPDIR it still succeeds (capture discarded, no predictable fallback)" 0 "$rc"
check_contains "_issues_fetch: ...and still returns the Issues (CARD1 present)" "backlog" "$out"
out=$(TMPDIR=/nonexistent/x issues_call_globals issues_set_state CARD1 backlog)
rc=$(field_from "$out" RC); err=$(field_from "$out" ERROR)
check_rc "issues_set_state: with no usable TMPDIR -> rc1 (fails closed)" 1 "$rc"
check_contains "issues_set_state: ...ISSUES_LAST_ERROR names the temp-file failure" "cannot create a private temp file" "$err"

# =============================================================================
# issues_clear_gate_label -- best-effort gate:* label removal.
# =============================================================================
out=$(issues_call_globals issues_clear_gate_label CARD1)
rc=$(field_from "$out" RC)
check_rc "issues_clear_gate_label: succeeds for an id with a gate: label" 0 "$rc"
cleared_labels=$(jq -r '.labels | join(",")' "$gh_state/issues/1.json")
case "$cleared_labels" in
    *gate:*) report "issues_clear_gate_label: gate:* label removed (labels=$cleared_labels)" 1 ;;
    *) report "issues_clear_gate_label: gate:* label removed" 0 ;;
esac

out=$(issues_call_globals issues_clear_gate_label NO-SUCH-ID)
rc=$(field_from "$out" RC)
check_rc "issues_clear_gate_label: no-op success (rc0) for an id with no mirror Issue" 0 "$rc"

out=$(issues_call_globals issues_clear_gate_label CARD1)
rc=$(field_from "$out" RC)
check_rc "issues_clear_gate_label: no-op success (rc0) when no gate:* label is present" 0 "$rc"

# =============================================================================
# issues_body_only -- body, and nothing but the body.
# =============================================================================
out=$(issues_call issues_body_only CARD1); rc=$?
check_rc "issues_body_only: succeeds for CARD1" 0 "$rc"
check_contains "issues_body_only: returns the body text" "Body line one." "$out"
case "$out" in
    *id:CARD1*) report "issues_body_only: must not leak label metadata" 1 ;;
    *) report "issues_body_only: does not leak label metadata" 0 ;;
esac

issues_call issues_body_only NO-SUCH-ID >/dev/null 2>"$tmp/body-only-err.txt"; rc=$?
check_rc "issues_body_only: unknown id -> rc1" 1 "$rc"
check_contains "issues_body_only: unknown id names 'no Issue found'" "no Issue found" "$(cat "$tmp/body-only-err.txt")"

# =============================================================================
# issues_card_ready_verdict -- direct unit coverage of each verdict string
# (label-csv + done-ids literals; no gh round trip except for "claimed",
# which still needs SOME _kanban_claimed backend -- reuses CLAIM_GH_REPO).
# =============================================================================
out=$(issues_call issues_card_ready_verdict "state:backlog" ""); rc=$?
check_case "issues_card_ready_verdict: no id: label -> no-id" 0 "no-id" "$rc" "$out"

out=$(issues_call issues_card_ready_verdict "id:V2,depends:UNDONE9" "SOMEOTHERDONE"); rc=$?
check_case "issues_card_ready_verdict: unmet depends: -> dep-blocked:<id>" 0 "dep-blocked:UNDONE9" "$rc" "$out"

out=$(issues_call issues_card_ready_verdict "id:V3,gate:not-before:2099-01-01T00:00:00Z" ""); rc=$?
check_case "issues_card_ready_verdict: blocked gate: -> gate-blocked:<gate>" 0 "gate-blocked:not-before:2099-01-01T00:00:00Z" "$rc" "$out"

out=$(CLAUDE_AGENT_CAPS="unrelated-cap" issues_call issues_card_ready_verdict "id:V4,requires:special-cap" ""); rc=$?
check_case "issues_card_ready_verdict: unmet requires: -> caps-blocked" 0 "caps-blocked" "$rc" "$out"

out=$(issues_call issues_card_ready_verdict "id:V5" ""); rc=$?
check_case "issues_card_ready_verdict: no deps/gate/requires -> ready" 0 "ready" "$rc" "$out"

mkdir -p "$gh_state/refs"
printf '%s' "fakeclaimshaV6" > "$gh_state/refs/claim-V6"
out=$(issues_call issues_card_ready_verdict "id:V6" ""); rc=$?
check_case "issues_card_ready_verdict: claimed id (gh-api backend) -> claimed" 0 "claimed" "$rc" "$out"
rm -f "$gh_state/refs/claim-V6"

out=$(issues_call issues_card_ready_verdict "id:V7,depends:DONEID" "DONEID"); rc=$?
check_case "issues_card_ready_verdict: satisfied depends: -> ready" 0 "ready" "$rc" "$out"

# =============================================================================
# issues_list_ready -- end-to-end fetch + rarest-first ordering + exclusions.
# =============================================================================
write_fixture_issue "$gh_state" 501 open "id:LR-READY,state:backlog"
write_fixture_issue "$gh_state" 502 open "id:LR-CLAIMED,state:backlog"
mkdir -p "$gh_state/refs"
printf '%s' "fakeclaimshaLRCLAIMED" > "$gh_state/refs/claim-LR-CLAIMED"
write_fixture_issue "$gh_state" 503 open "id:LR-DEPBLOCKED,state:backlog,depends:LR-UNDONE"
write_fixture_issue "$gh_state" 504 open "id:LR-GATEBLOCKED,state:backlog,gate:not-before:2099-01-01T00:00:00Z"
write_fixture_issue "$gh_state" 505 open "state:backlog"
write_fixture_issue "$gh_state" 506 closed "id:LR-DONE,state:done"
write_fixture_issue "$gh_state" 507 open "id:LR-DEPOK,state:backlog,depends:LR-DONE"
write_fixture_issue "$gh_state" 508 open "id:LR-R0,state:backlog"
write_fixture_issue "$gh_state" 509 open "id:LR-R1,state:backlog,requires:capA"
write_fixture_issue "$gh_state" 510 open "id:LR-R2A,state:backlog,requires:capA,requires:capB"
write_fixture_issue "$gh_state" 511 open "id:LR-R2B,state:backlog,requires:capA,requires:capC"

lr_err="$tmp/list-ready-err.txt"
lr_out=$(issues_call issues_list_ready 2>"$lr_err"); lr_rc=$?
check_rc "issues_list_ready: exits 0" 0 "$lr_rc"
check_contains "issues_list_ready: warns (stderr) about the no-id backlog issue, doesn't die" "no id" "$(cat "$lr_err")"

printf '%s\n' "$lr_out" | grep -qx "LR-READY" \
    && report "issues_list_ready: includes LR-READY" 0 \
    || report "issues_list_ready: includes LR-READY (out=$lr_out)" 1
printf '%s\n' "$lr_out" | grep -qx "LR-DEPOK" \
    && report "issues_list_ready: includes LR-DEPOK (dep satisfied via a done: issue)" 0 \
    || report "issues_list_ready: includes LR-DEPOK (out=$lr_out)" 1
for excluded in LR-CLAIMED LR-DEPBLOCKED LR-GATEBLOCKED LR-DONE; do
    if printf '%s\n' "$lr_out" | grep -qx "$excluded"; then
        report "issues_list_ready: excludes $excluded (out=$lr_out)" 1
    else
        report "issues_list_ready: excludes $excluded" 0
    fi
done

pos_r0=$(printf '%s\n' "$lr_out" | grep -nxF LR-R0  | cut -d: -f1)
pos_r1=$(printf '%s\n' "$lr_out" | grep -nxF LR-R1  | cut -d: -f1)
pos_r2a=$(printf '%s\n' "$lr_out" | grep -nxF LR-R2A | cut -d: -f1)
pos_r2b=$(printf '%s\n' "$lr_out" | grep -nxF LR-R2B | cut -d: -f1)
if [ -n "$pos_r2a" ] && [ -n "$pos_r1" ] && [ "$pos_r2a" -lt "$pos_r1" ]; then
    report "issues_list_ready: specificity-2 LR-R2A sorts before specificity-1 LR-R1" 0
else
    report "issues_list_ready: LR-R2A should sort before LR-R1 (r2a=$pos_r2a r1=$pos_r1, out=$lr_out)" 1
fi
if [ -n "$pos_r2a" ] && [ -n "$pos_r2b" ] && [ "$pos_r2a" -lt "$pos_r2b" ]; then
    report "issues_list_ready: tie-break within specificity 2 is id-ascending (LR-R2A before LR-R2B)" 0
else
    report "issues_list_ready: LR-R2A should sort before LR-R2B (r2a=$pos_r2a r2b=$pos_r2b, out=$lr_out)" 1
fi
if [ -n "$pos_r1" ] && [ -n "$pos_r0" ] && [ "$pos_r1" -lt "$pos_r0" ]; then
    report "issues_list_ready: specificity-1 LR-R1 sorts before specificity-0 LR-R0" 0
else
    report "issues_list_ready: LR-R1 should sort before LR-R0 (r1=$pos_r1 r0=$pos_r0, out=$lr_out)" 1
fi

rm -f "$gh_state/refs/claim-LR-CLAIMED"

# =============================================================================
# _issues_cache_ensure_gitignore -- the ready-cache writer ensures its own
# .gitignore entry (LOOP25 / Issue #45): $issues_root started this file with
# NO .gitignore at all (just `mkdir -p .claude` above), and issues_list_ready
# above already drove a real, successful _issues_fetch against it -- so by
# now the writer should have appended the entry on its own, without any
# init-generate.sh run ever having touched this fixture.
# =============================================================================
[ -f "$issues_root/.claude/.issues-ready-cache.tsv" ] \
    && report "_issues_fetch: cache file was written" 0 \
    || report "_issues_fetch: cache file was written" 1
grep -qxF '.claude/.issues-ready-cache.tsv' "$issues_root/.gitignore" 2>/dev/null \
    && report "_issues_cache_ensure_gitignore: cache writer ensured its own .gitignore entry in a fixture that started with none" 0 \
    || report "_issues_cache_ensure_gitignore: cache writer ensured its own .gitignore entry" 1

# Idempotency: a second fetch (fresh subprocess, same KANBAN_ROOT) must not
# duplicate the line.
issues_call issues_list_ready >/dev/null 2>&1
dupe_count=$(grep -cxF '.claude/.issues-ready-cache.tsv' "$issues_root/.gitignore" 2>/dev/null || echo 0)
[ "$dupe_count" -eq 1 ] \
    && report "_issues_cache_ensure_gitignore: idempotent across repeated fetches (no duplicate line)" 0 \
    || report "_issues_cache_ensure_gitignore: idempotent across repeated fetches (got $dupe_count copies)" 1

# Read-only .gitignore is tolerated gracefully: the fetch itself must still
# succeed, and the file must be left exactly as it was (no crash, no
# partial write) -- never let best-effort bookkeeping fail the fetch it
# rides along with.
ro_root="$tmp/issues-root-ro"
mkdir -p "$ro_root/.claude"
printf 'placeholder\n' > "$ro_root/.gitignore"
chmod 444 "$ro_root/.gitignore"
(KANBAN_ROOT="$ro_root" issues_call issues_list_ready 2>&1) >/dev/null; rc_ro=$?
check_rc "_issues_cache_ensure_gitignore: a read-only .gitignore doesn't fail the fetch" 0 "$rc_ro"
# The "left untouched" half depends on the OS enforcing a 0444 file's
# read-only bit -- which it does NOT for uid 0 (root bypasses permission
# checks, common in container/CI runners). Only assert it as a non-root user;
# the fetch-doesn't-fail half above still runs everywhere.
if [ "$(id -u)" != "0" ]; then
    ro_content=$(cat "$ro_root/.gitignore")
    [ "$ro_content" = "placeholder" ] \
        && report "_issues_cache_ensure_gitignore: read-only .gitignore left untouched (tolerated gracefully)" 0 \
        || report "_issues_cache_ensure_gitignore: read-only .gitignore was unexpectedly modified (got [$ro_content])" 1
else
    echo "  skip — running as root (uid 0); a 0444 file's read-only bit is not enforced, so the left-untouched assertion is not meaningful"
fi
chmod 644 "$ro_root/.gitignore"

# =============================================================================
# _issues_cache_ensure_gitignore -- LOOP173 (#286): a no-op whenever the cache
# path is already ignored by ANY rule (`git check-ignore` is the source of
# truth), else append once and say so on stderr. Driven directly against
# fresh fixtures.
# =============================================================================
gi_line='.claude/.issues-ready-cache.tsv'
gi_msg="kanban-issues: added $gi_line to .gitignore -- commit it"
gi_fixture() {
    # gi_fixture <dir> -- an empty git work tree
    mkdir -p "$1/.claude" && git init -q "$1" 2>/dev/null
}
gi_run() {
    # gi_run <root> <errfile> -- one ensure call; stderr to <errfile>
    KANBAN_ROOT="$1" issues_call _issues_cache_ensure_gitignore 2>"$2" >/dev/null
}

# (1) a covering glob already ignores the path -> byte-identical, silent.
gi1="$tmp/gi-covered"; gi_fixture "$gi1"
printf 'build/\n.claude/.*.tsv\n' > "$gi1/.gitignore"
cp "$gi1/.gitignore" "$tmp/gi1.before"
gi_run "$gi1" "$tmp/gi1.err"; rc_gi=$?
check_rc "ensure_gitignore: covered by a glob -> rc 0" 0 "$rc_gi"
cmp -s "$tmp/gi1.before" "$gi1/.gitignore"; rc_gi=$?
check_rc "ensure_gitignore: covered by a glob -> .gitignore byte-identical" 0 "$rc_gi"
gi_err=$(cat "$tmp/gi1.err")
[ -z "$gi_err" ] \
    && report "ensure_gitignore: covered by a glob -> no stderr line" 0 \
    || report "ensure_gitignore: covered by a glob -> no stderr line (got [$gi_err])" 1

# (2) no covering rule -> the exact line appended once, one stderr line.
gi2="$tmp/gi-uncovered"; gi_fixture "$gi2"
printf 'build/\n' > "$gi2/.gitignore"
gi_run "$gi2" "$tmp/gi2.err"; rc_gi=$?
check_rc "ensure_gitignore: uncovered -> rc 0" 0 "$rc_gi"
gi_got=$(cat "$gi2/.gitignore")
[ "$gi_got" = "$(printf 'build/\n%s' "$gi_line")" ] \
    && report "ensure_gitignore: uncovered -> exact line appended" 0 \
    || report "ensure_gitignore: uncovered -> exact line appended (got [$gi_got])" 1
gi_err=$(cat "$tmp/gi2.err")
[ "$gi_err" = "$gi_msg" ] \
    && report "ensure_gitignore: uncovered -> exactly one stderr line naming the edit" 0 \
    || report "ensure_gitignore: uncovered -> exactly one stderr line naming the edit (got [$gi_err])" 1

# (3) called twice -> appended once, and the second call is silent.
gi_run "$gi2" "$tmp/gi3.err"; rc_gi=$?
check_rc "ensure_gitignore: second call -> rc 0" 0 "$rc_gi"
gi_n=$(grep -cxF "$gi_line" "$gi2/.gitignore")
[ "$gi_n" -eq 1 ] \
    && report "ensure_gitignore: called twice -> appended once" 0 \
    || report "ensure_gitignore: called twice -> appended once (got $gi_n)" 1
gi_err=$(cat "$tmp/gi3.err")
[ -z "$gi_err" ] \
    && report "ensure_gitignore: second call -> no stderr line" 0 \
    || report "ensure_gitignore: second call -> no stderr line (got [$gi_err])" 1

# (4) no .gitignore at all -> created with the line (today's behaviour).
gi4="$tmp/gi-none"; gi_fixture "$gi4"
gi_run "$gi4" "$tmp/gi4.err"; rc_gi=$?
check_rc "ensure_gitignore: no .gitignore -> rc 0" 0 "$rc_gi"
gi_got=$(cat "$gi4/.gitignore" 2>/dev/null)
[ "$gi_got" = "$gi_line" ] \
    && report "ensure_gitignore: no .gitignore -> created with the line" 0 \
    || report "ensure_gitignore: no .gitignore -> created with the line (got [$gi_got])" 1
gi_err=$(cat "$tmp/gi4.err")
[ "$gi_err" = "$gi_msg" ] \
    && report "ensure_gitignore: no .gitignore -> stderr line printed" 0 \
    || report "ensure_gitignore: no .gitignore -> stderr line printed (got [$gi_err])" 1

# (6) unterminated last rule -> kept intact, line appended once, message once.
gi6="$tmp/gi-noeol"; gi_fixture "$gi6"
printf 'build/' > "$gi6/.gitignore"
gi_run "$gi6" "$tmp/gi6a.err"; rc_gi=$?
check_rc "ensure_gitignore: no trailing newline -> rc 0" 0 "$rc_gi"
gi_run "$gi6" "$tmp/gi6b.err"; rc_gi=$?
check_rc "ensure_gitignore: no trailing newline, second call -> rc 0" 0 "$rc_gi"
gi_got=$(cat "$gi6/.gitignore")
[ "$gi_got" = "$(printf 'build/\n%s' "$gi_line")" ] \
    && report "ensure_gitignore: no trailing newline -> file is exactly build/ + line" 0 \
    || report "ensure_gitignore: no trailing newline -> file is exactly build/ + line (got [$gi_got])" 1
grep -qxF 'build/' "$gi6/.gitignore"; rc_gi=$?
check_rc "ensure_gitignore: no trailing newline -> the build/ rule is kept" 0 "$rc_gi"
gi_err=$(cat "$tmp/gi6a.err" "$tmp/gi6b.err")
[ "$gi_err" = "$gi_msg" ] \
    && report "ensure_gitignore: no trailing newline -> message printed once" 0 \
    || report "ensure_gitignore: no trailing newline -> message printed once (got [$gi_err])" 1

# (7) relative root + covering rule -> no append (path must not be doubled).
gi7="$tmp/gi-rel"; gi_fixture "$gi7"
printf '.claude/.*.tsv\n' > "$gi7/.gitignore"
cp "$gi7/.gitignore" "$tmp/gi7.before"
(cd "$tmp" && gi_run "gi-rel" "$tmp/gi7.err"); rc_gi=$?
check_rc "ensure_gitignore: relative root, covered -> rc 0" 0 "$rc_gi"
cmp -s "$tmp/gi7.before" "$gi7/.gitignore"; rc_gi=$?
check_rc "ensure_gitignore: relative root, covered -> .gitignore byte-identical" 0 "$rc_gi"
gi_err=$(cat "$tmp/gi7.err")
[ -z "$gi_err" ] \
    && report "ensure_gitignore: relative root, covered -> no stderr line" 0 \
    || report "ensure_gitignore: relative root, covered -> no stderr line (got [$gi_err])" 1

# (5) root is not a git work tree (check-ignore rc 128) -> falls back to the
# plain append, quietly, and never fails.
gi5="$tmp/gi-nogit"; mkdir -p "$gi5/.claude"
GIT_CEILING_DIRECTORIES="$tmp" gi_run "$gi5" "$tmp/gi5.err"; rc_gi=$?
check_rc "ensure_gitignore: not a git work tree -> rc 0 (never fails the fetch)" 0 "$rc_gi"
gi_got=$(cat "$gi5/.gitignore" 2>/dev/null)
[ "$gi_got" = "$gi_line" ] \
    && report "ensure_gitignore: not a git work tree -> falls back to appending the line" 0 \
    || report "ensure_gitignore: not a git work tree -> falls back to appending the line (got [$gi_got])" 1
gi_err=$(cat "$tmp/gi5.err")
[ -z "$gi_err" ] \
    && report "ensure_gitignore: not a git work tree -> no 'commit it' line" 0 \
    || report "ensure_gitignore: not a git work tree -> no 'commit it' line (got [$gi_err])" 1

# =============================================================================
# _issues_wait_visible -- succeeds immediately once the shim's issue exists.
# =============================================================================
card_wv="$tmp/CARDWV.md"
cat > "$card_wv" <<'CARDEOF'
---
id: CARDWV
---
# CARDWV -- wait-visible fixture
CARDEOF
issues_call issues_upsert_card "$card_wv" backlog >/dev/null

out=$(issues_call _issues_wait_visible CARDWV); rc=$?
check_rc "_issues_wait_visible: succeeds immediately once the issue is visible" 0 "$rc"

issues_call _issues_wait_visible NO-SUCH-ID-EVER 1 0 >/dev/null 2>&1; rc=$?
check_rc "_issues_wait_visible: exhausts retries and fails for an id that never appears" 1 "$rc"

# =============================================================================
# LOOP118: access.lockConversations=true locks the card right after creation; a failed lock warns
# and the card is still created. An update never locks.
# =============================================================================
mk_lock_card() { # <id>
    printf -- '---\nid: %s\n---\n# %s -- lock fixture\n\nBody.\n' "$1" "$1" > "$tmp/$1.md"
}
mk_lock_card LOCK1
out=$(MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true issues_call_globals issues_upsert_card "$tmp/LOCK1.md" backlog 2>&1)
rc=$(field_from "$out" RC); action=$(field_from "$out" ACTION)
n_lock1=$(grep -l 'LOCK1 -- lock fixture' "$gh_state"/issues/*.json 2>/dev/null | head -1)
n_lock1=$(basename "${n_lock1:-x.json}" .json)
check_rc "access: lockConversations=true -> card created" 0 "$rc"
[ -f "$gh_state/issues/$n_lock1.locked" ] && report "access: lockConversations=true -> the new issue #$n_lock1 is locked" 0 \
    || report "access: lockConversations=true -> the new issue is locked (calls: $(grep lock "$gh_state/calls.log" | tr '\n' ' '))" 1
calls_before=$(grep -c '/lock' "$gh_state/calls.log")
out=$(MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true issues_call_globals issues_upsert_card "$tmp/LOCK1.md" review 2>&1)
check_rc "access: an update with lockConversations=true succeeds" 0 "$(field_from "$out" RC)"
check_rc "access: an update makes no new lock call" "$calls_before" "$(grep -c '/lock' "$gh_state/calls.log")"
mk_lock_card LOCK2
: > "$gh_state/lock-fail"
out=$(MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true issues_call_globals issues_upsert_card "$tmp/LOCK2.md" backlog 2>&1)
rm -f "$gh_state/lock-fail"
check_rc "access: a failed lock does not fail the card" 0 "$(field_from "$out" RC)"
check_case "access: ...the card is still created" 0 "created" 0 "$(field_from "$out" ACTION)"
check_contains "access: ...and the failure is warned" "access: could not lock fake-owner/fake-repo#" "$out"

# mutation probes (LOOP118): a plugin copy with the lock-on-create step broken fails its case
# (run with TMPDIR inside this test's scratch dir: the LOOP4 probe's early `return 1` leaves its stderr
# capture file behind, and that must not leak into the caller's TMPDIR -- LOOP219)
probe_mut="$tmp/probe-plugin"
probe_upsert() { # probe_upsert <sed-expr> <card-id> -- prints RC=, ACTION=, the issue number and its lock
    rm -rf "${probe_mut:?}"; cp -R "$plugin_root" "$probe_mut"
    sed -i.bak "$1" "$probe_mut/scripts/kanban-issues-lib.sh" && rm -f "$probe_mut/scripts/kanban-issues-lib.sh.bak"
    mk_lock_card "$2"
    TMPDIR="$tmp" KANBAN_LIB="$probe_mut/scripts/kanban-lib.sh" KANBAN_ISSUES_LIB="$probe_mut/scripts/kanban-issues-lib.sh" \
        MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true issues_call_globals issues_upsert_card "$tmp/$2.md" backlog 2>&1
}
out=$(probe_upsert 's/^        devloop_access_lock "$repo" "$num".*$/        :/' LOCK3)
n_lock3=$(basename "$(grep -l 'LOCK3 -- lock fixture' "$gh_state"/issues/*.json 2>/dev/null | head -1)" .json)
[ -n "$n_lock3" ] && [ ! -f "$gh_state/issues/$n_lock3.locked" ] && report "probe: dropping the lock-on-create step is caught (#$n_lock3 not locked)" 0 \
    || report "probe: dropping the lock-on-create step left #$n_lock3 locked" 1
: > "$gh_state/lock-fail"
out=$(probe_upsert 's/^        devloop_access_lock "$repo" "$num"\(.*\)$/        devloop_access_lock_now "$repo" "$num" || return 1\1/' LOCK4)
rm -f "$gh_state/lock-fail"
[ "$(field_from "$out" RC)" != "0" ] && report "probe: a lock failure that fails the card is caught (rc $(field_from "$out" RC))" 0 \
    || report "probe: a lock failure that fails the card was not caught" 1

# =============================================================================
# label bootstrap: an existing label is left alone, never rewritten
# =============================================================================
lbl_bin="$tmp/lbl-bin"; lbl_log="$tmp/lbl-calls.log"
mkdir -p "$lbl_bin"; : > "$lbl_log"
# the real gh behind the REST shim: every label POST answers 422 (the label exists); calls are logged
printf '%s\n' '#!/bin/bash' \
    'printf "%s\n" "$*" >> "$LBL_LOG"' \
    'case "$*" in (*"/labels -X POST"*) echo "gh: Validation Failed (HTTP 422)" >&2; exit 1 ;; esac' \
    'exit 0' > "$lbl_bin/gh"
chmod +x "$lbl_bin/gh"
lbl_shim="$repo_root/plugins/maxine-agents/lib/gh-shim"
out=$(PATH="$lbl_shim:$lbl_bin:$PATH" MAXINE_AGENTS_GH_TRANSPORT=rest LBL_LOG="$lbl_log" issues_call issues_kanban_init 2>&1)
check_contains "label init: reports created and not-created counts" "0 created, 7 not created (already present or failed)" "$out"
case "$out" in (*idempotent*) report "label init: message still says idempotent" 1 ;; (*) report "label init: message no longer says idempotent" 0 ;; esac
grep -q -e '--force' "$lbl_log" && report "label init: a gh call carried --force" 1 || report "label init: no gh call carried --force" 0
grep -qE 'PATCH|label edit' "$lbl_log" && report "label init: a label edit or PATCH was sent" 1 || report "label init: no label edit or PATCH was sent" 0
[ "$(grep -c -e '/labels -X POST' "$lbl_log")" = 7 ] && report "label init: all seven labels were attempted" 0 || report "label init: all seven labels were attempted" 1
if (cd "$repo_root" && git grep -n -e 'label create.*--force' -- plugins | grep -v 'plugins/maxine-agents/lib/gh-shim/' | grep -q .); then
    report "no shipped script passes --force to gh label create" 1
else
    report "no shipped script passes --force to gh label create" 0
fi

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-kanban-issues-lib: ok (all checks passed)"
    exit 0
fi
echo "check-kanban-issues-lib: $fail check(s) failed" >&2
exit 1
