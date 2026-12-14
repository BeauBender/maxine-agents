#!/bin/bash
# tests/check-kanban-refs-lib.sh -- selftest for
# plugins/maxine-agents/scripts/kanban-refs-lib.sh + kanban.sh's refs arms
# (refs-kanban R2): the git-native kanban backend (tracker proposal
# option C -- cards as blobs on refs/maxine-agents/kanban/<id> on
# tracker.remote, parented per-card history, no gh anywhere).
#
#   - kanban.sh stage/show/move/audit/init drive the full lifecycle over
#     refs; show returns the card file VERBATIM (front-matter included);
#     a state move leaves the payload byte-identical. audit is the no-op
#     parity notice (no body/label split to drift); init verifies the
#     tracker remote is reachable, never a hard failure either way.
#   - stage-batch's refs arm (AR-16/LOOP62): every card path in a batch
#     gets its own refs_upsert_card publish; a bad card (clobber-guard
#     rejection) sets the batch's exit non-zero WITHOUT blocking any other
#     card already reached in the same invocation from landing.
#   - the card ref accumulates a PARENTED audit trail: git log lists
#     every state with ts + actor, newest first.
#   - upsert is created-then-updated; a DIFFERENT card claiming the same
#     id is refused (title-mismatch guard).
#   - zero gh: a fake-gh shim on PATH records every invocation -- the
#     refs paths must record NONE; and with gh absent from PATH entirely
#     the resolver does NOT degrade refs to files.
#   - refs_list_ready composes the SHARED invariants: a claim ref hides
#     a card; a dep is done iff ITS card ref says done; rarest-first
#     ordering by requires: specificity.
#   - cross-VM: a second clone with no cache sees the board through one
#     sync.
#   - offline: reads answer from the stale cache with a loud notice;
#     writes (move, upsert) refuse loudly; id enumeration fails CLOSED.
#   - tracker.remote: a dedicated bare tracker repo receives the card
#     refs and origin is never touched.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e` -- several checks
# assert on commands that are SUPPOSED to fail.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
kanban="$plugin_root/scripts/kanban.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-refs-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_eq() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected [$2], got [$3])" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

# rl <fn> [args...] -- run one refs-lib function from inside $work with
# the full sourcing trio loaded, in a fresh subprocess.
rl() {
    (cd "$work" && env CLAUDE_PLUGIN_ROOT="$plugin_root" PR="$plugin_root" \
        /bin/bash -c '. "$PR/scripts/kanban-lib.sh" && . "$PR/lib/ref-store.sh" && . "$PR/lib/session-id.sh" && . "$PR/scripts/kanban-refs-lib.sh" && "$@"' _ "$@")
}

# make_card <path> <id> <title> [extra-front-matter-line] -- write a card.
make_card() {
    local path="$1" id="$2" title="$3" extra="${4:-}"
    {
        echo "---"
        echo "id: $id"
        [ -n "$extra" ] && echo "$extra"
        echo "---"
        echo "# $title"
        echo
        echo "## Exact files to touch"
        echo "- README.md"
    } > "$path"
}

# =============================================================================
# Fixture: bare origin + work clone opted into refs; fake gh on PATH as a
# tripwire (any gh call would land in calls.log).
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Refs Kanban Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude"
printf '{"kanban":{"source":"refs"},"cardPrefixes":["TOY"]}\n' > "$work/.claude/maxine-agents.json"
: > "$work/README.md"
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

gh_state="$tmp/gh-state"
mkdir -p "$gh_state"
gh_bin=$(make_fake_gh "$tmp/gh-bin" "$gh_state")
export FAKE_GH_STATE_DIR="$gh_state"
PATH="$(dirname "$gh_bin"):$PATH"
export PATH

# =============================================================================
# 1. Full lifecycle through kanban.sh: stage -> show -> moves -> audit trail.
# =============================================================================
make_card "$tmp/TOY1-first.md" TOY1 "TOY1 first toy card"
out=$(cd "$work" && "$kanban" stage "$tmp/TOY1-first.md" backlog); rc=$?
check_rc "stage into refs exits 0" 0 "$rc"
check_contains "stage reports the refs backend + created" "refs (state:backlog, created)" "$out"

out=$(cd "$work" && "$kanban" show TOY1); rc=$?
check_rc "show exits 0" 0 "$rc"
check_eq "show returns the card file VERBATIM (front-matter included)" \
    "$(cat "$tmp/TOY1-first.md")" "$out"

(cd "$work" && "$kanban" move TOY1 in-progress) >/dev/null; rc=$?
check_rc "move backlog -> in-progress exits 0" 0 "$rc"
(cd "$work" && "$kanban" move TOY1 review) >/dev/null
(cd "$work" && "$kanban" move TOY1 "done") >/dev/null
out=$(cd "$work" && "$kanban" show TOY1)
check_eq "three state moves left the payload byte-identical" \
    "$(cat "$tmp/TOY1-first.md")" "$out"

git -C "$work" fetch -q origin '+refs/maxine-agents/kanban/*:refs/maxine-agents-cache/kanban/*'
trail=$(git -C "$work" log --format=%s refs/maxine-agents-cache/kanban/TOY1 \
    | sed -n 's/.*"state":"\([^"]*\)".*/\1/p' | tr '\n' ' ')
check_eq "the parented audit trail lists every state, newest first" \
    "done review in-progress backlog " "$trail"
actor_line=$(git -C "$work" log -1 --format=%s refs/maxine-agents-cache/kanban/TOY1)
check_contains "metadata carries the 3-part actor identity" '"actor":"' "$actor_line"

# =============================================================================
# 2. Upsert semantics: updated on re-stage; title-mismatch refusal.
# =============================================================================
out=$(cd "$work" && "$kanban" stage "$tmp/TOY1-first.md" backlog); rc=$?
check_rc "re-staging the same card exits 0" 0 "$rc"
check_contains "re-stage reports updated, not created" "updated" "$out"

make_card "$tmp/TOY1-imposter.md" TOY1 "a completely different card"
out=$(cd "$work" && "$kanban" stage "$tmp/TOY1-imposter.md" backlog 2>&1); rc=$?
[ "$rc" -ne 0 ] && report "a different card claiming an existing id is refused" 0 \
    || report "a different card claiming an existing id must be refused" 1
check_contains "the refusal names the clobber guard" "refusing to clobber" "$out"

# =============================================================================
# 3. Zero gh: the shim recorded nothing; gh-absent PATH does not degrade refs.
# =============================================================================
if [ ! -s "$gh_state/calls.log" ]; then
    report "no refs operation ever invoked gh (calls.log empty)" 0
else
    report "refs operations must not invoke gh (calls.log: $(cat "$gh_state/calls.log"))" 1
fi
out=$(cd "$work" && env PATH="/usr/bin:/bin" "$kanban" show TOY1 2>"$tmp/nogh-err.txt"); rc=$?
check_rc "with gh absent from PATH, refs still answers (no degrade)" 0 "$rc"
grep -q "degrading to --source=files" "$tmp/nogh-err.txt" \
    && report "gh-absent degrade notice must NOT fire for refs" 1 \
    || report "gh-absent degrade notice must NOT fire for refs" 0

# =============================================================================
# 4. refs_list_ready: shared invariants (claims, deps, rarest-first).
# =============================================================================
make_card "$tmp/TOY2-plain.md" TOY2 "TOY2 plain ready card"
make_card "$tmp/TOY3-dep.md" TOY3 "TOY3 depends on TOY2" "depends_on: [TOY2]"
make_card "$tmp/TOY4-caps.md" TOY4 "TOY4 requires a capability" "requires: [macos]"
(cd "$work" && "$kanban" stage "$tmp/TOY2-plain.md" backlog) >/dev/null
(cd "$work" && "$kanban" stage "$tmp/TOY3-dep.md" backlog) >/dev/null
(cd "$work" && "$kanban" stage "$tmp/TOY4-caps.md" backlog) >/dev/null

out=$(rl refs_list_ready 2>/dev/null)
first=$(printf '%s\n' "$out" | head -1)
check_eq "rarest-first: the requires: card sorts before plain ones" "TOY4" "$first"
check_contains "an undepended backlog card is ready" "TOY2" "$out"
case "$out" in
    *TOY3*) report "a card whose dep is not done is NOT ready" 1 ;;
    *) report "a card whose dep is not done is NOT ready" 0 ;;
esac

(cd "$work" && "$kanban" move TOY2 "done") >/dev/null
out=$(rl refs_list_ready 2>/dev/null)
check_contains "the dep flipping to done (on the refs plane) makes the card ready" "TOY3" "$out"

claim_tip=$(git -C "$work" commit-tree "origin/main^{tree}" -m "claim TOY3 by test at now" 2>/dev/null)
git -C "$work" push -q origin "${claim_tip}:refs/maxine-agents/claim/TOY3"
out=$(rl refs_list_ready 2>/dev/null)
case "$out" in
    *TOY3*) report "a claim ref hides the card (shared claim plane)" 1 ;;
    *) report "a claim ref hides the card (shared claim plane)" 0 ;;
esac

# =============================================================================
# 5. Cross-VM: a fresh clone sees the board with one sync.
# =============================================================================
clone2="$tmp/clone2"
git clone -q "$origin" "$clone2" 2>/dev/null
git -C "$clone2" config user.email test2@example.com
git -C "$clone2" config user.name "Refs Kanban Test 2"
mkdir -p "$clone2/.claude"
printf '{"kanban":{"source":"refs"}}\n' > "$clone2/.claude/maxine-agents.json"
out=$(cd "$clone2" && "$kanban" show TOY1); rc=$?
check_rc "a second clone reads a card with no prior cache" 0 "$rc"
out=$(cd "$clone2" && env CLAUDE_PLUGIN_ROOT="$plugin_root" PR="$plugin_root" \
    /bin/bash -c '. "$PR/scripts/kanban-lib.sh" && . "$PR/lib/ref-store.sh" && . "$PR/lib/session-id.sh" && . "$PR/scripts/kanban-refs-lib.sh" && refs_emit_ids_in_state done' 2>/dev/null)
check_contains "the second clone's board sees the done column" "TOY2" "$out"

# =============================================================================
# 6. Offline: stale-cache reads (loud), refused writes, fail-closed minting.
# =============================================================================
git -C "$work" remote set-url origin "$tmp/gone.git"
out=$(cd "$work" && "$kanban" show TOY1 2>"$tmp/off-err.txt"); rc=$?
check_rc "offline show still answers from the stale cache" 0 "$rc"
grep -q "unreachable" "$tmp/off-err.txt" \
    && report "offline read is loud (unreachable notice on stderr)" 0 \
    || report "offline read should warn about the unreachable tracker" 1
(cd "$work" && "$kanban" move TOY3 in-progress) >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "offline move refuses (writes never fabricate)" 0 \
    || report "offline move must refuse" 1
rl refs_all_card_ids >"$tmp/ids-out.txt" 2>/dev/null; rc=$?
check_rc "offline id enumeration fails CLOSED (rc1)" 1 "$rc"
[ -s "$tmp/ids-out.txt" ] && report "offline id enumeration prints nothing" 1 \
    || report "offline id enumeration prints nothing" 0
git -C "$work" remote set-url origin "$origin"

# =============================================================================
# 7. tracker.remote: a dedicated bare tracker repo; origin untouched.
# =============================================================================
tracker="$tmp/tracker.git"
git init -q --bare "$tracker"
work2="$tmp/work2"
git init -q "$work2"
git -C "$work2" config user.email test@example.com
git -C "$work2" config user.name "Refs Tracker Test"
git -C "$work2" config commit.gpgsign false
git -C "$work2" remote add origin "$origin"
mkdir -p "$work2/.claude"
printf '{"kanban":{"source":"refs"},"tracker":{"remote":"%s"}}\n' "$tracker" > "$work2/.claude/maxine-agents.json"
: > "$work2/.keep"
git -C "$work2" add -A && git -C "$work2" commit -q -m init
make_card "$tmp/TRK1-tracked.md" TRK1 "TRK1 lives on the tracker repo"
out=$(cd "$work2" && "$kanban" stage "$tmp/TRK1-tracked.md" backlog); rc=$?
check_rc "stage against a dedicated tracker.remote exits 0" 0 "$rc"
git ls-remote "$tracker" 'refs/maxine-agents/kanban/*' | grep -q TRK1 \
    && report "the card ref landed on the tracker repo" 0 \
    || report "expected maxine-agents/kanban/TRK1 on the tracker repo" 1
git ls-remote "$origin" 'refs/maxine-agents/kanban/*' | grep -q TRK1 \
    && report "origin did NOT receive the tracker-repo card" 1 \
    || report "origin did NOT receive the tracker-repo card" 0

# 7a. tracker.remote reaches git as an argument: an option-shaped value or a name that is no
# remote, directory or URL is refused before any git call, and the option never runs.
make_card "$tmp/TRK2-tracked.md" TRK2 "TRK2 must not be written"
rl_work2() {
    (cd "$work2" && env CLAUDE_PLUGIN_ROOT="$plugin_root" PR="$plugin_root" \
        /bin/bash -c '. "$PR/scripts/kanban-lib.sh" && . "$PR/lib/ref-store.sh" && . "$PR/lib/session-id.sh" && . "$PR/scripts/kanban-refs-lib.sh" && "$@"' _ "$@")
}
for bad_remote in "--upload-pack=touch $tmp/pwned-upload;:" "no-such-remote"; do
    printf '{"kanban":{"source":"refs"},"tracker":{"remote":"%s"}}\n' "$bad_remote" > "$work2/.claude/maxine-agents.json"
    out=$(cd "$work2" && "$kanban" stage "$tmp/TRK2-tracked.md" backlog 2>&1); rc=$?
    [ "$rc" -ne 0 ]; check_rc "tracker.remote '${bad_remote%% *}': stage is refused" 0 $?
    check_contains "tracker.remote '${bad_remote%% *}': ...saying why" "refusing tracker.remote" "$out"
done
[ ! -e "$tmp/pwned-upload" ]; check_rc "tracker.remote: the --upload-pack value never ran" 0 $?
printf '{"kanban":{"source":"refs"},"tracker":{"remote":"%s"}}\n' "$tracker" > "$work2/.claude/maxine-agents.json"
rl_work2 _refs_remote >/dev/null 2>&1; check_rc "tracker.remote: an existing directory is accepted" 0 $?
printf '{"kanban":{"source":"refs"},"tracker":{"remote":"origin"}}\n' > "$work2/.claude/maxine-agents.json"
rl_work2 _refs_remote >/dev/null 2>&1; check_rc "tracker.remote: a configured remote name is accepted" 0 $?
printf '{"kanban":{"source":"refs"},"tracker":{"remote":"%s"}}\n' "$tracker" > "$work2/.claude/maxine-agents.json"

# =============================================================================
# 7b. Read-side id validation: git REVISION syntax must never be honored.
# A `depends_on: [TOY1~1]` entry would otherwise resolve to an earlier
# commit of a REAL card and misreport that dependency's state.
# =============================================================================
state_now=$(rl _refs_state TOY1 2>/dev/null)
state_rev=$(rl _refs_state "TOY1~1" 2>/dev/null)
[ -n "$state_now" ] && report "a plain id still resolves" 0 \
    || report "a plain id should resolve (got empty)" 1
[ -z "$state_rev" ] && report "a revision-suffixed id (TOY1~1) resolves to NOTHING" 0 \
    || report "TOY1~1 must not resolve (got state '$state_rev')" 1
rl _refs_valid_id "TOY1" 2>/dev/null; rc=$?
check_rc "_refs_valid_id accepts a normal id" 0 "$rc"
for bad in "TOY1~1" "TOY1^" "-TOY1" "TOY/1" "A..B" "TOY 1"; do
    rl _refs_valid_id "$bad" 2>/dev/null; rc=$?
    [ "$rc" -ne 0 ] && report "_refs_valid_id refuses '$bad'" 0 \
        || report "_refs_valid_id must refuse '$bad'" 1
done
rl refs_body_only "TOY1~1" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "refs_body_only refuses a revision-suffixed id" 0 \
    || report "refs_body_only must refuse a revision-suffixed id" 1

# =============================================================================
# 7c. claim REFUSES a card the refs plane says is not ready (the gate that
# backlog_file_for -- a kanban/ glob -- can never run in refs mode).
# =============================================================================
claim_sh="$plugin_root/scripts/claim-card.sh"
make_card "$tmp/TOY7-blocked.md" TOY7 "TOY7 blocked by an undone dep" "depends_on: [TOY6]"
make_card "$tmp/TOY6-dep.md" TOY6 "TOY6 the unmet dependency"
(cd "$work" && "$kanban" stage "$tmp/TOY6-dep.md" backlog) >/dev/null
(cd "$work" && "$kanban" stage "$tmp/TOY7-blocked.md" backlog) >/dev/null
out=$(cd "$work" && "$claim_sh" claim TOY7 2>&1); rc=$?
check_rc "claiming a dep-blocked card in refs mode is REFUSED (rc1)" 1 "$rc"
check_contains "the refusal names the unmet dependency" "waiting on TOY6" "$out"
git ls-remote "$origin" 'refs/maxine-agents/claim/TOY7' | grep -q . \
    && report "the refused claim left NO claim ref behind" 1 \
    || report "the refused claim left NO claim ref behind" 0
out=$(cd "$work" && "$claim_sh" claim TOY6 2>&1); rc=$?
check_rc "claiming the READY dependency still succeeds" 0 "$rc"

# =============================================================================
# 7d. AR-08 (owner decision): a losing concurrent writer is REFUSED and
# TOLD; accepted writes form a strictly linear parent chain.
# =============================================================================
(cd "$work" && "$kanban" move TOY2 in-progress) >/dev/null 2>&1
rl _refs_sync >/dev/null 2>&1
stale_sha=$(rl _refs_cache_sha TOY2 2>/dev/null)
(cd "$work" && "$kanban" move TOY2 review) >/dev/null 2>&1
out=$(rl /bin/true 2>/dev/null)  # keep rl warm; the real call below
cas_out=$(cd "$work" && env CLAUDE_PLUGIN_ROOT="$plugin_root" PR="$plugin_root" STALE="$stale_sha" \
    /bin/bash -c '. "$PR/scripts/kanban-lib.sh" && . "$PR/lib/ref-store.sh" && . "$PR/lib/session-id.sh" && . "$PR/scripts/kanban-refs-lib.sh" && _refs_cas_publish TOY2 "$STALE" "{\"id\":\"TOY2\",\"state\":\"done\",\"ts\":\"x\",\"actor\":\"race\"}"; rc=$?; echo "rc=$rc err=$REFS_LAST_ERROR"; exit 0'); :
check_contains "a writer holding a stale tip gets rc 10" "rc=10" "$cas_out"
check_contains "and REFS_LAST_ERROR names the race" "concurrent-update race" "$cas_out"
state_after=$(rl _refs_state TOY2 2>/dev/null)
check_eq "the racing write did NOT land (state is the winner's)" "review" "$state_after"
# Linear chain: every commit's parent is exactly the previous commit.
git -C "$work" fetch -q origin '+refs/maxine-agents/kanban/*:refs/maxine-agents-cache/kanban/*'
nonlinear=$(git -C "$work" rev-list --parents refs/maxine-agents-cache/kanban/TOY2 \
    | awk 'NF>2 {print "merge"} NF==1 {roots++} END {if (roots>1) print "multiroot"}')
[ -z "$nonlinear" ] && report "TOY2's audit trail is strictly linear (no merges, one root)" 0 \
    || report "TOY2's audit trail must be linear (got: $nonlinear)" 1

# =============================================================================
# 8. Satellite helpers: rows, exists, append-note.
# =============================================================================
rows=$(rl refs_backlog_rows 2>/dev/null)
check_contains "backlog rows carry id + title" "TOY4" "$rows"
check_contains "backlog rows carry the derived title" "TOY4 requires a capability" "$rows"
rl refs_card_exists TOY1 2>/dev/null; rc=$?
check_rc "refs_card_exists finds an existing card" 0 "$rc"
rl refs_card_exists NOPE99 2>/dev/null; rc=$?
[ "$rc" -ne 0 ] && report "refs_card_exists rejects an absent id" 0 \
    || report "refs_card_exists must reject an absent id" 1
rl refs_append_body_note TOY1 "note: appended by test" 2>/dev/null; rc=$?
check_rc "append_body_note exits 0" 0 "$rc"
out=$(cd "$work" && "$kanban" show TOY1)
check_contains "the note landed in the body" "note: appended by test" "$out"
state=$(rl _refs_state TOY1 2>/dev/null)
check_eq "append_body_note left the state unchanged (backlog since the section-2 re-stage)" "backlog" "$state"

# =============================================================================
# 9. gate-status (LOOP57): the gate DECLARATION read must consult the source
# instead of always calling card_file (files-only) -- GATE1 lives ONLY on
# the refs plane (no local kanban/ file), so a files-bound gate-status would
# die "no card found" even though its gate is answerable off the
# materialized payload. The gate-open SIGNAL (refs/maxine-agents/gate-clear/<id>) is
# already backend-shared, pushed to the fixture origin same as always.
# =============================================================================
make_card "$tmp/GATE1-refscard.md" GATE1 "GATE1 a gated refs card" 'gate: "manual:owner"'
(cd "$work" && "$kanban" stage "$tmp/GATE1-refscard.md" backlog) >/dev/null
gstatus_out=$(cd "$work" && "$kanban" gate-status GATE1); gstatus_rc=$?
check_rc "gate-status GATE1 (refs, no local card file) exits 0" 0 "$gstatus_rc"
check_contains "gate-status GATE1 reports BLOCKING before gate-clear" "BLOCKING" "$gstatus_out"

(cd "$work" && "$kanban" gate-clear GATE1) >/dev/null; gclear_rc=$?
check_rc "gate-clear GATE1 exits 0" 0 "$gclear_rc"
git ls-remote "$origin" "refs/maxine-agents/gate-clear/GATE1" | grep -q . \
    && report "gate-clear GATE1 pushed the shared gate-clear/GATE1 ref to the fixture origin" 0 \
    || report "gate-clear GATE1 should have pushed gate-clear/GATE1 to origin" 1

gstatus_after=$(cd "$work" && "$kanban" gate-status GATE1)
check_contains "gate-status GATE1 reports CLEAR after gate-clear" "CLEAR (open)" "$gstatus_after"

gstatus_gateless=$(cd "$work" && "$kanban" gate-status TOY1)
check_contains "gate-status on a gate-less refs card reports 'no gate (open)'" "no gate (open)" "$gstatus_gateless"

# =============================================================================
# 10. stage-batch's REFS arm (AR-16/LOOP62): per-card publish, with
#     fail-accumulation over the whole batch (read from the shipped code --
#     kanban.sh's stage-batch loops every card path, calling refs_upsert_card
#     per-card and setting fail=1 on a failure WITHOUT breaking the loop, so
#     every other path in the SAME invocation still gets its own
#     refs_upsert_card call; only after the loop finishes does it `die` if
#     fail=1 -- meaning a bad card never blocks a good one already reached).
#     Card paths must sit under a real kanban/<state>/*.md path on disk
#     (stage-batch classifies by PATH, not front-matter) -- refs mode never
#     commits them to git, so untracked files here are exactly the real
#     contract, not a fixture shortcut.
# =============================================================================
mkdir -p "$work/kanban/backlog"

# --- 2+ good cards in one batch all land as card refs -----------------------
make_card "$work/kanban/backlog/TOY10-a.md" TOY10 "TOY10 batch card a"
make_card "$work/kanban/backlog/TOY11-b.md" TOY11 "TOY11 batch card b"
out=$(cd "$work" && "$kanban" stage-batch kanban/backlog/TOY10-a.md kanban/backlog/TOY11-b.md --source=refs); rc=$?
check_rc "stage-batch --source=refs (2 good cards) exits 0" 0 "$rc"
check_contains "stage-batch reports both cards landed to refs" "staged batch: 2 card(s) to refs" "$out"
out=$(cd "$work" && "$kanban" show TOY10); check_contains "TOY10 landed as a card ref" "TOY10 batch card a" "$out"
out=$(cd "$work" && "$kanban" show TOY11); check_contains "TOY11 landed as a card ref" "TOY11 batch card b" "$out"

# --- a batch with one bad card still lands the good one + reports the
#     failure (the bad card is a title-mismatch clobber attempt on TOY10,
#     already published above -- refs_upsert_card's own guard, exercised
#     inside the batch loop rather than kanban.sh stage's single-card path).
make_card "$work/kanban/backlog/TOY10-a.md" TOY10 "TOY10 IMPOSTER retitled"
make_card "$work/kanban/backlog/TOY13-c.md" TOY13 "TOY13 the good one in a mixed batch"
out=$(cd "$work" && "$kanban" stage-batch kanban/backlog/TOY10-a.md kanban/backlog/TOY13-c.md --source=refs 2>&1); rc=$?
[ "$rc" -ne 0 ] && report "a batch with one bad card exits non-zero (die after the loop)" 0 \
    || report "a batch with one bad card must exit non-zero" 1
check_contains "the failure names the clobbered card" "failed to publish TOY10" "$out"
check_contains "the failure explains the clobber guard" "refusing to clobber TOY10" "$out"
out=$(cd "$work" && "$kanban" show TOY13); check_contains "the good card (TOY13) still landed despite TOY10's failure" "TOY13 the good one in a mixed batch" "$out"
out=$(cd "$work" && "$kanban" show TOY10); check_contains "the bad card (TOY10) was NOT clobbered -- original title intact" "TOY10 batch card a" "$out"
if [ ! -s "$gh_state/calls.log" ]; then
    report "stage-batch refs arm: no gh call (calls.log still empty)" 0
else
    report "stage-batch refs arm: no gh call (calls.log still empty)" 1
fi

# =============================================================================
# 11. audit's REFS arm (AR-16/LOOP62): a no-op parity notice, always rc 0 --
#     a refs card's front-matter IS its only metadata source (no body/label
#     split to drift), unlike issues mode's label-vs-body drift check.
# =============================================================================
out=$(cd "$work" && "$kanban" audit --source=refs); rc=$?
check_rc "audit --source=refs exits 0" 0 "$rc"
check_contains "refs audit reports the no-op parity notice" "no label mirror to drift" "$out"
if [ ! -s "$gh_state/calls.log" ]; then
    report "audit refs arm: no gh call (calls.log still empty)" 0
else
    report "audit refs arm: no gh call (calls.log still empty)" 1
fi

# =============================================================================
# 12. init's REFS arm (AR-16/LOOP62): bootstrap = verify the tracker remote
#     is reachable (the plane itself is lazy -- refs appear on first
#     upsert); never a hard failure either way (kanban.sh init's own
#     never-fails-the-caller contract, same as issues mode's lazy-label
#     posture).
# =============================================================================
out=$(cd "$work" && "$kanban" init --source=refs); rc=$?
check_rc "init --source=refs exits 0 (tracker reachable)" 0 "$rc"
check_contains "refs init reports the tracker remote reachable" "reachable" "$out"

git -C "$work" remote set-url origin "$tmp/gone-init.git"
out=$(cd "$work" && "$kanban" init --source=refs 2>&1); rc=$?
check_rc "init --source=refs STILL exits 0 when the tracker is unreachable (never fails the caller)" 0 "$rc"
check_contains "refs init notices the tracker is NOT reachable" "NOT reachable" "$out"
git -C "$work" remote set-url origin "$origin"

if [ ! -s "$gh_state/calls.log" ]; then
    report "init refs arm: no gh call (calls.log still empty)" 0
else
    report "init refs arm: no gh call (calls.log still empty)" 1
fi

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-kanban-refs-lib: ok (all checks passed)"
    exit 0
fi
echo "check-kanban-refs-lib: $fail check(s) failed" >&2
exit 1
