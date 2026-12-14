#!/bin/bash
# tests/check-kanban-lib.sh -- selftest for the files-backend kanban engine
# (plugins/maxine-agents/scripts/kanban-lib.sh, LOOP4). Exercises the SOURCED
# functions directly against a real bare-origin + working-clone git fixture:
#
#   - card_field / card_deps / card_requires -- front-matter parsing,
#     including the `[a, b]` bracket format and quote-stripping.
#   - _kanban_card_id -- front-matter id vs the ${name%%-*} filename fallback.
#   - card_file -- lookup across all five state directories.
#   - gate_ok_value -- all three gate grammars (manual:/check:/not-before:),
#     plus the fail-closed unknown-grammar case.
#   - card_ready / card_block_reasons.
#   - list_ready's rarest-first ordering (_label_weight is a uniform 1 in
#     this generic plugin, so "rarest" == "most requires: labels").
#   - _kanban_claimed in BOTH claim backends (plain git-ls-remote, and the
#     CLAIM_GH_REPO gh-api backend via the fake-gh shim).
#   - _kanban_effective_source's precedence (explicit > KANBAN_SOURCE env >
#     devloop_config kanban.source > built-in "issues" default) plus the
#     gh-absent auto-degrade.
#   - the drift-reconcile sidecar helpers (_kanban_sha256,
#     _kanban_drift_record_reconciled / _kanban_drift_is_reconciled).
#
# Every call runs kanban-lib.sh in a FRESH /bin/bash -c subprocess
# (kanban_call, mirroring tests/check-config-resolver.sh's resolver_call) so
# lib/config.sh's per-process root/config cache can never leak between
# fixtures that live in different repos -- the same reason that file uses a
# fresh subprocess per assertion.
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


tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-lib-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# Normalize away a double slash (macOS's $TMPDIR already ends in "/", so the
# template above yields ".../T//devloop-...") -- mktemp preserves it
# literally, but a later `cd ... && pwd` (as card_ready does when comparing
# an absolute card path against $KANBAN_ROOT/kanban/backlog/*) normalizes it
# away, breaking a literal-prefix string match. Canonicalize once, here.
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

# kanban_call <fn> [args...] -- run one kanban-lib.sh function in a fresh
# bash process so lib/config.sh's per-process root/config cache never leaks
# between fixtures. Prefix with env assignments for a scoped override, e.g.
# `KANBAN_ROOT=$other kanban_call card_file FOO`.
kanban_call() {
    /bin/bash -c '. "$KANBAN_LIB" && "$@"' _ "$@"
}

# =============================================================================
# Fixture: bare origin + working clone, a spread of cards covering deps,
# gates, caps, claims, and every state directory.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Devloop Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"

mkcard() { # mkcard <state> <filename> <id> <deps-csv> <gate> [requires-csv]
    local state="$1" fn="$2" id="$3" deps="$4" gate="$5" reqs="${6:-}"
    mkdir -p "$work/kanban/$state"
    {
        echo '---'
        echo "id: $id"
        echo "epic: test"
        echo "depends_on: [$deps]"
        echo "gate: \"$gate\""
        echo "requires: [$reqs]"
        echo '---'
        echo "# $id -- fixture"
    } > "$work/kanban/$state/$fn"
}

mkdir -p "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done"
mkcard backlog "FIX1-x.md" FIX1 "" ""
mkcard backlog "FIX2-x.md" FIX2 "FIX1" ""
mkcard backlog "FIX3-x.md" FIX3 "" "manual:owner"
mkcard backlog "FIX4-x.md" FIX4 "" "" "cap-x"
mkcard backlog "FIX5-x.md" FIX5 "" ""
echo "# legacy, no front matter" > "$work/kanban/backlog/LEG-legacy.md"
cat > "$work/kanban/backlog/MIN1-x.md" <<'CARDEOF'
---
id: MIN1
---
# MIN1 -- minimal (no depends_on/requires keys at all)
CARDEOF
mkcard staged      "STG1-x.md" STG1 "" ""
mkcard in-progress "PRG1-x.md" PRG1 "" ""
mkcard review      "RVW1-x.md" RVW1 "" ""
mkcard "done"      "DNE1-x.md" DNE1 "" ""
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

# _kanban_git_tb (kanban-lib.sh's git-remote helper: ls-remote/fetch/ls-tree
# against "origin") never passes `-C`, matching real usage where kanban.sh /
# claim-card.sh always run with cwd already inside the target checkout (a
# worktree shares its main checkout's remote config, so this is a no-op
# distinction in production). For this fixture, cd into the working clone so
# every bare `git ... origin` call inside kanban-lib.sh resolves against the
# BARE ORIGIN fixture above, not this test script's own repo checkout.
cd "$work" || exit 1

export KANBAN_ROOT="$work"

# =============================================================================
# card_field / card_deps / card_requires -- front-matter parsing
# =============================================================================
out=$(kanban_call card_field "$work/kanban/backlog/FIX2-x.md" id); rc=$?
check_case "card_field: id" 0 "FIX2" "$rc" "$out"

out=$(kanban_call card_field "$work/kanban/backlog/FIX2-x.md" depends_on); rc=$?
check_case "card_field: depends_on raw bracket value" 0 "[FIX1]" "$rc" "$out"

out=$(kanban_call card_field "$work/kanban/backlog/FIX1-x.md" gate); rc=$?
check_case "card_field: empty-quoted gate strips to empty" 0 "" "$rc" "$out"

out=$(kanban_call card_field "$work/kanban/backlog/LEG-legacy.md" id); rc=$?
check_case "card_field: no front matter -> empty" 0 "" "$rc" "$out"

out=$(kanban_call card_deps "$work/kanban/backlog/FIX2-x.md"); rc=$?
check_case "card_deps: single dep" 0 "FIX1" "$rc" "$out"

out=$(kanban_call card_deps "$work/kanban/backlog/FIX1-x.md"); rc=$?
check_case "card_deps: empty when depends_on: []" 0 "" "$rc" "$out"

out=$(kanban_call card_deps "$work/kanban/backlog/MIN1-x.md"); rc=$?
check_case "card_deps: empty when depends_on key absent entirely" 0 "" "$rc" "$out"

out=$(kanban_call card_requires "$work/kanban/backlog/MIN1-x.md"); rc=$?
check_case "card_requires: empty when requires key absent entirely" 0 "" "$rc" "$out"

# Quote-stripping (scalar fields) + bracket-list parsing (unquoted items,
# tight vs loose whitespace).
cat > "$work/kanban/backlog/QT1-x.md" <<'CARDEOF'
---
id: "QT1"
gate: 'manual:owner'
depends_on: [DEP1,DEP2]
requires: [ capA , capB ]
---
# QT1 -- quote/bracket fixture
CARDEOF

out=$(kanban_call card_field "$work/kanban/backlog/QT1-x.md" id); rc=$?
check_case "card_field: double-quoted scalar value is stripped" 0 "QT1" "$rc" "$out"

out=$(kanban_call card_field "$work/kanban/backlog/QT1-x.md" gate); rc=$?
check_case "card_field: single-quoted scalar value is stripped" 0 "manual:owner" "$rc" "$out"

out=$(kanban_call card_deps "$work/kanban/backlog/QT1-x.md" | tr '\n' ','); rc=$?
check_case "card_deps: tight-comma bracket list, both entries" 0 "DEP1,DEP2," "$rc" "$out"

out=$(kanban_call card_requires "$work/kanban/backlog/QT1-x.md" | tr '\n' ','); rc=$?
check_case "card_requires: loose-space bracket list is trimmed" 0 "capA,capB," "$rc" "$out"

# =============================================================================
# _kanban_card_id -- front-matter id vs the ${name%%-*} filename fallback
# =============================================================================
cat > "$work/kanban/backlog/NOID-thing.md" <<'CARDEOF'
---
epic: test
---
# card with front matter but no id: key
CARDEOF
out=$(kanban_call _kanban_card_id "$work/kanban/backlog/NOID-thing.md"); rc=$?
check_case "_kanban_card_id: front-matter present, no id: key -> filename fallback" 0 "NOID" "$rc" "$out"

echo "# no front matter, no hyphen" > "$work/kanban/backlog/SOLO.md"
out=$(kanban_call _kanban_card_id "$work/kanban/backlog/SOLO.md"); rc=$?
check_case "_kanban_card_id: no front matter, no hyphen in filename -> whole basename" 0 "SOLO" "$rc" "$out"

cat > "$work/kanban/backlog/WRONG-name.md" <<'CARDEOF'
---
id: RIGHT1
---
# mismatched filename vs front-matter id
CARDEOF
out=$(kanban_call _kanban_card_id "$work/kanban/backlog/WRONG-name.md"); rc=$?
check_case "_kanban_card_id: front-matter id wins over filename" 0 "RIGHT1" "$rc" "$out"

# =============================================================================
# card_file -- lookup across all five state directories
# =============================================================================
out=$(kanban_call card_file FIX1); rc=$?
check_case "card_file: resolves in backlog/" 0 "$work/kanban/backlog/FIX1-x.md" "$rc" "$out"

out=$(kanban_call card_file STG1); rc=$?
check_case "card_file: resolves in staged/" 0 "$work/kanban/staged/STG1-x.md" "$rc" "$out"

out=$(kanban_call card_file PRG1); rc=$?
check_case "card_file: resolves in in-progress/" 0 "$work/kanban/in-progress/PRG1-x.md" "$rc" "$out"

out=$(kanban_call card_file RVW1); rc=$?
check_case "card_file: resolves in review/" 0 "$work/kanban/review/RVW1-x.md" "$rc" "$out"

out=$(kanban_call card_file DNE1); rc=$?
check_case "card_file: resolves in done/" 0 "$work/kanban/done/DNE1-x.md" "$rc" "$out"

kanban_call card_file NOPE-NOT-A-CARD >/dev/null 2>&1; rc=$?
check_rc "card_file: unknown id -> rc1" 1 "$rc"

# =============================================================================
# gate_ok_value -- all three grammars, plus empty (open) and fail-closed
# unknown grammar.
# =============================================================================
kanban_call gate_ok_value ANYID ""; rc=$?
check_rc "gate_ok_value: empty gate -> open" 0 "$rc"

kanban_call gate_ok_value FIX3 "manual:owner"; rc=$?
check_rc "gate_ok_value: manual: gate blocked before gate-clear ref exists" 1 "$rc"

git -C "$work" push -q origin HEAD:refs/maxine-agents/gate-clear/FIX3
kanban_call gate_ok_value FIX3 "manual:owner"; rc=$?
check_rc "gate_ok_value: manual: gate open once gate-clear/FIX3 ref exists" 0 "$rc"

mkdir -p "$work/gate-scripts"
printf '#!/bin/bash\nexit 0\n' > "$work/gate-scripts/pass.sh"
printf '#!/bin/bash\nexit 1\n' > "$work/gate-scripts/fail.sh"

kanban_call gate_ok_value ANYID "check:gate-scripts/pass.sh"; rc=$?
check_rc "gate_ok_value: check: a passing script -> open" 0 "$rc"

kanban_call gate_ok_value ANYID "check:gate-scripts/fail.sh"; rc=$?
check_rc "gate_ok_value: check: a failing script -> blocked" 1 "$rc"

kanban_call gate_ok_value ANYID "check:gate-scripts/missing.sh"; rc=$?
check_rc "gate_ok_value: check: a missing script -> blocked" 1 "$rc"

kanban_call gate_ok_value ANYID "not-before:2000-01-01T00:00:00Z"; rc=$?
check_rc "gate_ok_value: not-before: a past timestamp -> open" 0 "$rc"

kanban_call gate_ok_value ANYID "not-before:2099-01-01T00:00:00Z"; rc=$?
check_rc "gate_ok_value: not-before: a future timestamp -> blocked" 1 "$rc"

kanban_call gate_ok_value ANYID "not-before:not-a-real-timestamp"; rc=$?
check_rc "gate_ok_value: not-before: a malformed timestamp -> blocked (fail-closed)" 1 "$rc"

kanban_call gate_ok_value ANYID "totally-unknown-grammar-here"; rc=$?
check_rc "gate_ok_value: unrecognized grammar -> fail closed (blocked)" 1 "$rc"

# =============================================================================
# card_ready / card_block_reasons
# =============================================================================
kanban_call card_ready "$work/kanban/backlog/FIX1-x.md"; rc=$?
check_rc "card_ready: FIX1 (no deps/gate/requires, unclaimed) is ready" 0 "$rc"

kanban_call card_ready "$work/kanban/backlog/FIX2-x.md"; rc=$?
check_rc "card_ready: FIX2 blocked (depends_on FIX1, FIX1 not done)" 1 "$rc"
out=$(kanban_call card_block_reasons "$work/kanban/backlog/FIX2-x.md")
check_contains "card_block_reasons: FIX2 names the unmet dep" "waiting on FIX1" "$out"

kanban_call card_ready "$work/kanban/backlog/FIX3-x.md"; rc=$?
check_rc "card_ready: FIX3 now ready (gate cleared above)" 0 "$rc"

out=$(CLAUDE_AGENT_CAPS="cap-y" kanban_call card_ready "$work/kanban/backlog/FIX4-x.md"); rc=$?
check_rc "card_ready: FIX4 blocked when agent caps don't cover requires:" 1 "$rc"
out=$(CLAUDE_AGENT_CAPS="cap-y" kanban_call card_block_reasons "$work/kanban/backlog/FIX4-x.md")
check_contains "card_block_reasons: FIX4 names the missing capability" "missing capability: cap-x" "$out"

kanban_call card_ready "$work/kanban/backlog/FIX4-x.md"; rc=$?
check_rc "card_ready: FIX4 ready when agent caps are unknown (safe degrade)" 0 "$rc"

git -C "$work" push -q origin HEAD:refs/maxine-agents/claim/FIX5
kanban_call card_ready "$work/kanban/backlog/FIX5-x.md"; rc=$?
check_rc "card_ready: FIX5 blocked once claimed" 1 "$rc"
out=$(kanban_call card_block_reasons "$work/kanban/backlog/FIX5-x.md")
check_contains "card_block_reasons: FIX5 names the claim" "already claimed (claim/FIX5 exists)" "$out"
git -C "$work" push -q origin :refs/maxine-agents/claim/FIX5

kanban_call card_ready "$work/kanban/backlog/MIN1-x.md"; rc=$?
check_rc "card_ready: MIN1 (minimal front matter) is ready" 0 "$rc"

kanban_call card_ready "$work/kanban/backlog/LEG-legacy.md"; rc=$?
check_rc "card_ready: legacy no-front-matter card in backlog/ is ready (back-compat)" 0 "$rc"

kanban_call card_ready "$work/kanban/staged/STG1-x.md"; rc=$?
check_rc "card_ready: an otherwise-unblocked card NOT in backlog/ is never ready" 1 "$rc"

# =============================================================================
# list_ready -- rarest-first ordering (uniform weight 1/label => specificity
# == count of requires: labels), then id ascending as a tie-break.
# =============================================================================
mkcard backlog "R0-x.md"  R0  "" ""
mkcard backlog "R1-x.md"  R1  "" "" "capA"
mkcard backlog "R2A-x.md" R2A "" "" "capA,capB"
mkcard backlog "R2B-x.md" R2B "" "" "capA,capC"
git -C "$work" add -A
git -C "$work" commit -q -m "list_ready ordering fixtures"
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

ready_out=$(kanban_call list_ready)
pos_r0=$(printf '%s\n' "$ready_out" | grep -nxF R0  | cut -d: -f1)
pos_r1=$(printf '%s\n' "$ready_out" | grep -nxF R1  | cut -d: -f1)
pos_r2a=$(printf '%s\n' "$ready_out" | grep -nxF R2A | cut -d: -f1)
pos_r2b=$(printf '%s\n' "$ready_out" | grep -nxF R2B | cut -d: -f1)

if [ -n "$pos_r2a" ] && [ -n "$pos_r1" ] && [ "$pos_r2a" -lt "$pos_r1" ]; then
    report "list_ready: specificity-2 R2A sorts before specificity-1 R1" 0
else
    report "list_ready: specificity-2 R2A should sort before specificity-1 R1 (r2a=$pos_r2a r1=$pos_r1, out=$ready_out)" 1
fi
if [ -n "$pos_r2b" ] && [ -n "$pos_r1" ] && [ "$pos_r2b" -lt "$pos_r1" ]; then
    report "list_ready: specificity-2 R2B sorts before specificity-1 R1" 0
else
    report "list_ready: specificity-2 R2B should sort before specificity-1 R1 (r2b=$pos_r2b r1=$pos_r1, out=$ready_out)" 1
fi
if [ -n "$pos_r2a" ] && [ -n "$pos_r2b" ] && [ "$pos_r2a" -lt "$pos_r2b" ]; then
    report "list_ready: tie-break within specificity 2 is id-ascending (R2A before R2B)" 0
else
    report "list_ready: R2A should sort before R2B on the id tie-break (r2a=$pos_r2a r2b=$pos_r2b, out=$ready_out)" 1
fi
if [ -n "$pos_r1" ] && [ -n "$pos_r0" ] && [ "$pos_r1" -lt "$pos_r0" ]; then
    report "list_ready: specificity-1 R1 sorts before specificity-0 R0" 0
else
    report "list_ready: specificity-1 R1 should sort before specificity-0 R0 (r1=$pos_r1 r0=$pos_r0, out=$ready_out)" 1
fi

printf '%s\n' "$ready_out" | grep -qx FIX2 \
    && report "list_ready: excludes FIX2 (dep unmet) (out=$ready_out)" 1 \
    || report "list_ready: excludes FIX2 (dep unmet)" 0
printf '%s\n' "$ready_out" | grep -qx STG1 \
    && report "list_ready: excludes STG1 (wrong state) (out=$ready_out)" 1 \
    || report "list_ready: excludes STG1 (wrong state)" 0

# =============================================================================
# _kanban_claimed -- both backends
# =============================================================================
kanban_call _kanban_claimed CLM1; rc=$?
check_rc "_kanban_claimed: CLM1 unclaimed initially (git-ls-remote backend)" 1 "$rc"

git -C "$work" push -q origin HEAD:refs/maxine-agents/claim/CLM1
kanban_call _kanban_claimed CLM1; rc=$?
check_rc "_kanban_claimed: CLM1 claimed after ref pushed (git-ls-remote backend)" 0 "$rc"

git -C "$work" push -q origin :refs/maxine-agents/claim/CLM1
kanban_call _kanban_claimed CLM1; rc=$?
check_rc "_kanban_claimed: CLM1 unclaimed again after ref deleted" 1 "$rc"

gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null

out=$(CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" kanban_call _kanban_claimed CLMG1); rc=$?
check_rc "_kanban_claimed: CLMG1 unclaimed initially (gh-api backend)" 1 "$rc"

mkdir -p "$gh_state/refs"
printf '%s' "fakeclaimshaCLMG1" > "$gh_state/refs/claim-CLMG1"
CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" kanban_call _kanban_claimed CLMG1; rc=$?
check_rc "_kanban_claimed: CLMG1 claimed once the shim's ref file is seeded (gh-api backend)" 0 "$rc"

rm -f "$gh_state/refs/claim-CLMG1"
CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" kanban_call _kanban_claimed CLMG1; rc=$?
check_rc "_kanban_claimed: CLMG1 unclaimed again once the shim's ref file is removed" 1 "$rc"

# LOOP168: a claim ref whose commit message starts `released` is a TOMBSTONE -- the card is unclaimed
# (lib/claim-tombstone.sh is the one classifier); any other message still reads as held.
printf '%s' "released CLMG2 by h/u/s at 2026-01-01T00:00:00Z" > "$gh_state/commits/fakereleasedshaCLMG2.msg"
printf '%s' "fakereleasedshaCLMG2" > "$gh_state/refs/claim-CLMG2"
CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" kanban_call _kanban_claimed CLMG2; rc=$?
check_rc "_kanban_claimed: CLMG2 tombstoned (message 'released ...') reads unclaimed (gh-api backend)" 1 "$rc"
printf '%s' "claim CLMG2 by h/u/s at 2026-01-01T00:00:00Z (lease 6h)" > "$gh_state/commits/fakereleasedshaCLMG2.msg"
CLAIM_GH_REPO="fake-owner/fake-repo" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" kanban_call _kanban_claimed CLMG2; rc=$?
check_rc "_kanban_claimed: CLMG2 with a live claim message reads claimed (gh-api backend)" 0 "$rc"
rm -f "$gh_state/refs/claim-CLMG2"

# ...and on the git backend, read from a clone that has never fetched the claim commits: one fetch of
# the claim refs per process, then each ref is classified from the object ls-remote named
ts_tree=$(git -C "$work" hash-object -w -t tree /dev/null)
ts_tomb=$(git -C "$work" commit-tree "$ts_tree" -m "released CLMT by h/u/s at 2026-01-01T00:00:00Z")
ts_live=$(git -C "$work" commit-tree "$ts_tree" -m "claim CLML by h/u/s at 2026-01-01T00:00:00Z (lease 6h)")
git clone -q "$origin" "$tmp/claims-clone" 2>/dev/null   # cloned BEFORE the claim refs exist: none of their objects is local
git -C "$work" push -q origin "${ts_tomb}:refs/maxine-agents/claim/CLMT" "${ts_live}:refs/maxine-agents/claim/CLML"
ts_out=$(cd "$tmp/claims-clone" && /bin/bash -c '. "$KANBAN_LIB"; _kanban_claimed CLML && echo held; _kanban_claimed CLMT || echo free; echo "fetched=${_MAXINE_AGENTS_CLAIMS_FETCHED:-}"' 2>&1)
check_contains "_kanban_claimed: a live claim reads held from a fresh clone (git backend)" "held" "$ts_out"
check_contains "_kanban_claimed: a tombstone reads unclaimed from a fresh clone (git backend)" "free" "$ts_out"
check_contains "_kanban_claimed: the claim refs are fetched once per process" "fetched=1" "$ts_out"
ts_refs=$(git -C "$tmp/claims-clone" for-each-ref --format='%(refname)' refs/maxine-agents-cache/claim/)
check_contains "_kanban_claimed: ...into refs/maxine-agents-cache/claim/*" "refs/maxine-agents-cache/claim/CLMT" "$ts_refs"
git -C "$work" push -q origin ":refs/maxine-agents/claim/CLMT" ":refs/maxine-agents/claim/CLML"

# LOOP168: kanban-lib's fetches run under devloop_bounded (TERM then KILL), never `_kanban_git_tb` (a bare
# SIGALRM kills git mid ref-transaction and leaves refs/maxine-agents-cache/claim/<id>.lock in the checkout)
kl_src="$plugin_root/scripts/kanban-lib.sh"
grep -n '_kanban_git_tb fetch' "$kl_src" >/dev/null 2>&1; check_rc "kanban-lib: no fetch goes through the alarm-based _kanban_git_tb" 1 $?
[ "$(grep -c 'devloop_bounded 3 git fetch' "$kl_src")" -ge 3 ]; check_rc "kanban-lib: the claim-ref and main fetches go through devloop_bounded" 0 $?
git clone -q "$origin" "$tmp/claims-clone-slow" 2>/dev/null
printf '%s\n' '#!/bin/sh' 'cat >/dev/null' '[ "$1" = prepared ] && sleep 4' 'exit 0' > "$tmp/claims-clone-slow/.git/hooks/reference-transaction"
chmod +x "$tmp/claims-clone-slow/.git/hooks/reference-transaction"
# (a local clone copies every object of the origin, so the claim must be a commit made AFTER the clone)
ts_slow=$(git -C "$work" commit-tree "$ts_tree" -m "claim CLMY by h/u/s at 2026-01-01T00:00:00Z (lease 6h) [nonce:slow$$]")
git -C "$work" push -q origin "${ts_slow}:refs/maxine-agents/claim/CLMY"
(cd "$tmp/claims-clone-slow" && kanban_call _kanban_claimed CLMY) >/dev/null 2>&1; rc=$?
check_rc "_kanban_claimed: a claim whose fetch times out reads held (fail-safe)" 0 "$rc"
ts_locks=$(find "$tmp/claims-clone-slow/.git" -name '*.lock' 2>/dev/null | wc -l | tr -d ' ')
[ "$ts_locks" = 0 ]; check_rc "_kanban_claimed: a timed-out fetch leaves no ref lock behind (found $ts_locks)" 0 $?
rm -f "$tmp/claims-clone-slow/.git/hooks/reference-transaction"
git -C "$tmp/claims-clone-slow" fetch -q origin >/dev/null 2>&1; check_rc "_kanban_claimed: ...and a plain fetch in that checkout still works" 0 $?
git -C "$work" push -q origin ":refs/maxine-agents/claim/CLMY"

# =============================================================================
# _kanban_effective_source -- precedence (explicit > KANBAN_SOURCE env >
# devloop_config kanban.source > built-in "issues" default), plus the
# gh-absent auto-degrade.
# =============================================================================
src_repo="$tmp/source-repo"
make_fixture_repo "$src_repo" '{"kanban":{"source":"files"}}'

dummy_gh_bin="$tmp/dummy-gh-bin"
mkdir -p "$dummy_gh_bin"
printf '#!/bin/bash\nexit 0\n' > "$dummy_gh_bin/gh"
chmod +x "$dummy_gh_bin/gh"

out=$(cd "$src_repo" && KANBAN_SOURCE=issues PATH="$dummy_gh_bin:$PATH" kanban_call _kanban_effective_source "--source=files"); rc=$?
check_case "_kanban_effective_source: explicit --source=files wins over KANBAN_SOURCE=issues env" 0 "files" "$rc" "$out"

out=$(cd "$src_repo" && kanban_call _kanban_effective_source "files"); rc=$?
check_case "_kanban_effective_source: bare legacy 'files' token" 0 "files" "$rc" "$out"

out=$(cd "$src_repo" && PATH="$dummy_gh_bin:$PATH" KANBAN_SOURCE=issues kanban_call _kanban_effective_source ""); rc=$?
check_case "_kanban_effective_source: KANBAN_SOURCE env wins over repo config (gh present)" 0 "issues" "$rc" "$out"

out=$(cd "$src_repo" && kanban_call _kanban_effective_source ""); rc=$?
check_case "_kanban_effective_source: devloop_config kanban.source used when no env/explicit" 0 "files" "$rc" "$out"

bare_repo="$tmp/bare-source-repo"
make_fixture_repo "$bare_repo"
out=$(cd "$bare_repo" && PATH="$dummy_gh_bin:$PATH" kanban_call _kanban_effective_source ""); rc=$?
check_case "_kanban_effective_source: built-in default 'issues' when nothing else resolves (gh present)" 0 "issues" "$rc" "$out"

degrade_err="$tmp/degrade-err.txt"
out=$(cd "$bare_repo" && PATH="$MAXINE_AGENTS_PATH_SANS_GH" kanban_call _kanban_effective_source "" 2>"$degrade_err"); rc=$?
check_case "_kanban_effective_source: gh-absent auto-degrades 'issues' -> 'files'" 0 "files" "$rc" "$out"
check_contains "_kanban_effective_source: gh-absent degrade prints a stderr notice" "gh not found" "$(cat "$degrade_err")"

out=$(cd "$bare_repo" && kanban_call _kanban_effective_source "--source=bogus"); rc=$?
check_case "_kanban_effective_source: invalid explicit token -> rc1 empty" 1 "" "$rc" "$out"

bad_repo="$tmp/bad-source-repo"
make_fixture_repo "$bad_repo" '{"kanban":{"source":"bogus"}}'
out=$(cd "$bad_repo" && PATH="$dummy_gh_bin:$PATH" kanban_call _kanban_effective_source ""); rc=$?
check_case "_kanban_effective_source: invalid resolved config value -> rc1 empty" 1 "" "$rc" "$out"

# =============================================================================
# Drift-reconcile sidecar helpers.
# =============================================================================
drift_root="$tmp/drift-root"
mkdir -p "$drift_root/kanban/backlog"
printf 'original content\n' > "$drift_root/kanban/backlog/DRIFT1.md"
sidecar="$tmp/drift-sidecar.tsv"

expected_hash=$(shasum -a 256 "$drift_root/kanban/backlog/DRIFT1.md" | awk '{print $1}')
out=$(kanban_call _kanban_sha256 "$drift_root/kanban/backlog/DRIFT1.md"); rc=$?
check_case "_kanban_sha256: matches shasum -a 256" 0 "$expected_hash" "$rc" "$out"

KANBAN_DRIFT_SIDECAR="$sidecar" kanban_call _kanban_drift_is_reconciled "$drift_root" "kanban/backlog/DRIFT1.md"; rc=$?
check_rc "_kanban_drift_is_reconciled: false before any record (no sidecar yet)" 1 "$rc"

KANBAN_DRIFT_SIDECAR="$sidecar" kanban_call _kanban_drift_record_reconciled "$drift_root" "kanban/backlog/DRIFT1.md"; rc=$?
check_rc "_kanban_drift_record_reconciled: succeeds" 0 "$rc"

KANBAN_DRIFT_SIDECAR="$sidecar" kanban_call _kanban_drift_is_reconciled "$drift_root" "kanban/backlog/DRIFT1.md"; rc=$?
check_rc "_kanban_drift_is_reconciled: true immediately after recording" 0 "$rc"

printf 'changed content\n' >> "$drift_root/kanban/backlog/DRIFT1.md"
KANBAN_DRIFT_SIDECAR="$sidecar" kanban_call _kanban_drift_is_reconciled "$drift_root" "kanban/backlog/DRIFT1.md"; rc=$?
check_rc "_kanban_drift_is_reconciled: false after content changes (hash mismatch)" 1 "$rc"

# =============================================================================
# card_ready under a symlinked parent (LOOP74, first real macOS run): the
# repo root from _devloop_repo_root is a LOGICAL path (cd "$gc/.." && pwd)
# while a card path built from `git rev-parse --show-toplevel` (what
# escalate-card.sh's KANBAN_ROOT pin and therefore its printed card path
# carry) is PHYSICAL. On macOS $TMPDIR sits under /var -> /private/var, so
# the two differ and card_ready's kanban/backlog/ prefix case fails for a
# card that is plainly READY. Reproduced here on any OS with an explicit
# symlinked parent and the same mixed pairing: PHYSICAL card path, LOGICAL
# cwd. Both sides must be compared physically.
# =============================================================================
sym_base="$tmp/symlink-base"
mkdir -p "$sym_base/real"
ln -s real "$sym_base/var"
sym_work="$sym_base/var/work"
make_fixture_repo "$sym_work" '{"kanban":{"source":"files"}}'
mkdir -p "$sym_work/kanban/backlog"
cat > "$sym_work/kanban/backlog/SYM1-symlinked-card.md" <<'EOF'
---
id: SYM1
epic: demo
depends_on: []
gate: ""
requires: []
---
# SYM1 -- card reached through a symlinked parent
EOF
sym_physical=$(cd "$sym_work" && git rev-parse --show-toplevel)/kanban/backlog/SYM1-symlinked-card.md
[ -f "$sym_physical" ] || report "symlink fixture: physical card path resolves" 1
# KANBAN_ROOT= (empty) neutralizes the global export an earlier section made
# for its own fixture -- an empty pin falls through to _devloop_repo_root,
# which is the resolution path under test here.
(cd "$sym_work" && KANBAN_ROOT='' kanban_call card_ready "$sym_physical"); rc=$?
check_rc "card_ready: PHYSICAL card path from a LOGICAL (symlinked) cwd is READY" 0 "$rc"
(cd "$sym_work" && KANBAN_ROOT='' kanban_call card_ready "$sym_work/kanban/backlog/SYM1-symlinked-card.md"); rc=$?
check_rc "card_ready: LOGICAL card path from the same cwd is READY too" 0 "$rc"

# =============================================================================
# LOOP200: a local branch named "origin/main" must not change the backlog or done reads: both go through
# the exact remote-tracking ref. Two decoys: an EMPTY tree (hides the done card on a short-name read) and
# a tree carrying its own ready backlog card DECOY1 (must never be listed by list_ready).
# =============================================================================
decoy_tree=$(printf '' | git -C "$work" hash-object -t tree -w --stdin)
decoy_commit=$(git -C "$work" commit-tree "$decoy_tree" -m "decoy origin/main")
git -C "$work" update-ref refs/heads/origin/main "$decoy_commit"
kanban_call dep_done DNE1; rc=$?
check_rc "dep_done: a local origin/main branch does not hide a done card on the remote" 0 "$rc"
dd_blob=$(printf "%s\n" "---" "id: DECOY1" "epic: test" "depends_on: []" "gate: \"\"" "requires: []" "---" "# DECOY1 -- fixture" | git -C "$work" hash-object -w --stdin)
dd_bl=$(printf "100644 blob %s\tDECOY1-x.md\n" "$dd_blob" | git -C "$work" mktree)
dd_kb=$(printf "040000 tree %s\tbacklog\n" "$dd_bl" | git -C "$work" mktree)
dd_root=$(printf "040000 tree %s\tkanban\n" "$dd_kb" | git -C "$work" mktree)
git -C "$work" update-ref refs/heads/origin/main "$(git -C "$work" commit-tree "$dd_root" -m decoy)"
ready_decoy=$(kanban_call list_ready)
printf '%s\n' "$ready_decoy" | grep -qx DECOY1 \
    && report "list_ready: the decoy origin/main branch's own DECOY1 card leaked into the backlog read (out=$ready_decoy)" 1 \
    || report "list_ready: a local origin/main branch's cards are never read" 0
printf '%s\n' "$ready_decoy" | grep -qx R0 \
    && report "list_ready: the remote's backlog is still read (R0 listed)" 0 \
    || report "list_ready: the remote's backlog was not read (out=$ready_decoy)" 1
git -C "$work" update-ref -d refs/heads/origin/main

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-kanban-lib: ok (all checks passed)"
    exit 0
fi
echo "check-kanban-lib: $fail check(s) failed" >&2
exit 1
