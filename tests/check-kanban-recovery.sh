#!/bin/bash
# tests/check-kanban-recovery.sh -- selftest for
# plugins/maxine-agents/scripts/kanban-recovery.sh (LOOP4): handoff + verify-card,
# both --source=files and --source=issues, plus fail-closed argument
# validation.
#
# --source=files runs against a real bare `origin` + working clone (git push
# semantics for the WIP branch + kanban.sh's local commits); --source=issues
# uses tests/lib/fixture-repo.sh's make_fake_gh with a PRE-SEEDED Issue (no
# local kanban/ file for the original) to exercise the post-cutover
# "Issues-only card" shape kanban-lib.sh's header describes. Asserts:
#   1. files handoff: WIP branch pushed to origin, HANDOFF-<id> staged into
#      kanban/backlog/ with the union of the original's + --add-requires
#      labels, the original card moved to kanban/done/ with a
#      superseded-by note appended, and the claim released.
#   2. files verify-card: VERIFY-<id> staged with depends_on/requires/
#      suites/note correct.
#   3. issues handoff: HANDOFF-<id> created via gh (no kanban/ file), the
#      original's mirror Issue gets the note appended AND flips to
#      state:done/closed -- all with NO local kanban file for the original.
#   4. issues verify-card: VERIFY-<id> created via gh, epic inherited from
#      the original's Issues-side metadata.
#   5. Fail-closed: a dirty working tree blocks handoff; a missing
#      --requires blocks verify-card; an unknown subcommand dies.
#   6. --source=refs (AR-16/LOOP62): a bare-tracker fixture with a
#      refs-only original (no local kanban/ file) -- handoff reads its
#      epic/requires via refs_body_only, resolves it via
#      refs_append_body_note + refs_set_state (-> done); verify-card's
#      epic lookup does the same quiet-degrade read. Fake gh on PATH is a
#      zero-gh tripwire throughout (calls.log asserted empty).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only (not `-e`).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
recovery="$plugin_root/scripts/kanban-recovery.sh"
claim="$plugin_root/scripts/claim-card.sh"
kanban="$plugin_root/scripts/kanban.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-recovery-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$recovery" ] || report "kanban-recovery.sh is executable" 1

mkcard() { # mkcard <path> <id> <epic> <requires-csv>
    path="$1"; id="$2"; epic="$3"; reqs="$4"
    {
        echo '---'
        echo "id: $id"
        echo "epic: $epic"
        echo 'depends_on: []'
        echo 'gate: ""'
        echo "requires: [$reqs]"
        echo 'model: sonnet'
        echo '---'
        echo "# $id -- fixture card"
        echo
        echo "Original body line."
    } > "$path"
}

echo "check-kanban-recovery:"

# ===========================================================================
# 1+2+5a. --source=files: full handoff + verify-card flow, real bare origin.
# ===========================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git clone -q "$origin" "$work" 2>/dev/null
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Devloop Test"
git -C "$work" config commit.gpgsign false

mkdir -p "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done"
mkdir -p "$work/.claude"; printf '{}' > "$work/.claude/maxine-agents.json"
mkcard "$work/kanban/in-progress/FIX900-demo.md" FIX900 demo-epic macos
mkcard "$work/kanban/review/FIX901-demo.md" FIX901 other-epic gpu
git -C "$work" add -- kanban .claude/maxine-agents.json
git -C "$work" commit -qm fixtures >/dev/null
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

(cd "$work" && "$claim" claim FIX900 >/dev/null 2>&1)
(cd "$work" && "$claim" check FIX900 >/dev/null 2>&1)
report "files: setup claims FIX900 (so handoff-releases-it is provable)" "$?"

echo "wip artifact" > "$work/wip.txt"
git -C "$work" add -- wip.txt
git -C "$work" commit -qm "wip: partial progress" >/dev/null

(cd "$work" && "$recovery" handoff FIX900 --branch agent-wip-1 --add-requires "linux" --note "hit a linux-only blocker" --source=files 2>"$tmp/handoff.err") >/dev/null
handoff_rc=$?
report "files handoff: exits 0" "$([ "$handoff_rc" -eq 0 ] && echo 0 || echo 1)"

git -C "$work" ls-remote --heads origin agent-wip-1 2>/dev/null | grep -q agent-wip-1
report "files handoff: WIP branch pushed to origin" "$?"

handoff_card="$work/kanban/backlog/HANDOFF-FIX900.md"
[ -f "$handoff_card" ] && report "files handoff: HANDOFF-FIX900.md staged in backlog/" 0 || report "files handoff: HANDOFF-FIX900.md staged in backlog/ (err: $(cat "$tmp/handoff.err"))" 1
grep -qxF "requires: [linux, macos]" "$handoff_card" 2>/dev/null \
    && report "files handoff: requires is the union (original + --add-requires)" 0 \
    || report "files handoff: requires is the union (original + --add-requires)" 1
grep -q "agent-wip-1" "$handoff_card" 2>/dev/null && report "files handoff: card body links the WIP branch" 0 || report "files handoff: card body links the WIP branch" 1
grep -q "hit a linux-only blocker" "$handoff_card" 2>/dev/null && report "files handoff: card body includes --note" 0 || report "files handoff: card body includes --note" 1

orig_done="$work/kanban/done/FIX900-demo.md"
[ -f "$orig_done" ] && report "files handoff: original card moved to kanban/done/" 0 || report "files handoff: original card moved to kanban/done/" 1
grep -q "Superseded by HANDOFF-FIX900" "$orig_done" 2>/dev/null \
    && report "files handoff: original card carries the superseded-by note" 0 \
    || report "files handoff: original card carries the superseded-by note" 1

(cd "$work" && "$claim" check FIX900 >/dev/null 2>&1)
report "files handoff: claim on FIX900 released" "$([ $? -ne 0 ] && echo 0 || echo 1)"

(cd "$work" && "$recovery" verify-card FIX901 --requires "gpu, macos" --suites "unit, smoke" --note "could not run the GPU suite" --source=files 2>"$tmp/verify.err") >/dev/null
verify_rc=$?
report "files verify-card: exits 0" "$([ "$verify_rc" -eq 0 ] && echo 0 || echo 1)"

verify_card="$work/kanban/backlog/VERIFY-FIX901.md"
[ -f "$verify_card" ] && report "files verify-card: VERIFY-FIX901.md staged in backlog/" 0 || report "files verify-card: VERIFY-FIX901.md staged in backlog/ (err: $(cat "$tmp/verify.err"))" 1
grep -qxF "depends_on: [FIX901]" "$verify_card" 2>/dev/null && report "files verify-card: depends_on the original id" 0 || report "files verify-card: depends_on the original id" 1
grep -qxF "requires: [gpu, macos]" "$verify_card" 2>/dev/null && report "files verify-card: requires is the higher tier" 0 || report "files verify-card: requires is the higher tier" 1
grep -q "unit, smoke" "$verify_card" 2>/dev/null && report "files verify-card: --suites carried into the body" 0 || report "files verify-card: --suites carried into the body" 1
[ -f "$work/kanban/review/FIX901-demo.md" ] && report "files verify-card: original card is NOT mutated" 0 || report "files verify-card: original card is NOT mutated" 1

(cd "$work" && "$recovery" verify-card FIX901 --source=files >/dev/null 2>&1)
report "verify-card without --requires fails closed" "$([ $? -ne 0 ] && echo 0 || echo 1)"

# --- fail-closed: a dirty working tree blocks handoff ----------------------
echo "uncommitted change" >> "$work/wip.txt"
(cd "$work" && "$recovery" handoff FIX901 --branch whatever --source=files >/dev/null 2>"$tmp/dirty.err")
report "handoff refuses with a dirty working tree" "$([ $? -ne 0 ] && echo 0 || echo 1)"
grep -qi "clean" "$tmp/dirty.err" && report "dirty-tree error explains why" 0 || report "dirty-tree error explains why" 1
git -C "$work" checkout -q -- wip.txt

# --- unknown subcommand dies -------------------------------------------
(cd "$work" && "$recovery" bogus-subcommand FIX900 >/dev/null 2>&1)
report "unknown subcommand dies" "$([ $? -ne 0 ] && echo 0 || echo 1)"

# --- LOOP219: no predictable name under TMPDIR is written through a planted symlink ---
# The scratch card used to be ${TMPDIR:-/tmp}/VERIFY-<id>.md / HANDOFF-<id>.md (no pid, still
# predictable). Plant a symlink at each OLD name inside a private TMPDIR; the card must still be staged
# and the sentinel the symlink points at must be untouched.
mkcard "$work/kanban/review/FIX902-demo.md" FIX902 demo-epic gpu
git -C "$work" add -- kanban
git -C "$work" commit -qm "fixture FIX902" >/dev/null
ptmp="$tmp/ptmp"; mkdir -p "$ptmp"
sentinel="$tmp/sentinel.txt"; echo "SENTINEL-UNCHANGED" > "$sentinel"
ln -s "$sentinel" "$ptmp/VERIFY-FIX902.md"
ln -s "$sentinel" "$ptmp/HANDOFF-FIX902.md"
(cd "$work" && TMPDIR="$ptmp" "$recovery" verify-card FIX902 --requires "gpu" --source=files >/dev/null 2>"$tmp/plant-v.err")
report "files verify-card with a symlink planted at the OLD VERIFY-<id>.md: still staged" \
    "$([ $? -eq 0 ] && [ -f "$work/kanban/backlog/VERIFY-FIX902.md" ] && echo 0 || echo 1)"
[ "$(cat "$sentinel")" = "SENTINEL-UNCHANGED" ]
report "files verify-card: the planted VERIFY symlink was NOT written through" "$?"
(cd "$work" && TMPDIR="$ptmp" "$recovery" handoff FIX902 --branch agent-wip-3 --source=files >/dev/null 2>"$tmp/plant-h.err")
report "files handoff with a symlink planted at the OLD HANDOFF-<id>.md: still staged" \
    "$([ $? -eq 0 ] && [ -f "$work/kanban/backlog/HANDOFF-FIX902.md" ] && echo 0 || echo 1)"
[ "$(cat "$sentinel")" = "SENTINEL-UNCHANGED" ]
report "files handoff: the planted HANDOFF symlink was NOT written through" "$?"
# shellcheck disable=SC2010 # the pickup directory holds only names the script writes
left=$(ls "$ptmp" | grep -vc '^\(VERIFY\|HANDOFF\)-FIX902\.md$' || true)
report "files verify-card/handoff: no scratch dir is left behind in TMPDIR" "$([ "$left" -eq 0 ] && echo 0 || echo 1)"
for badid in '../x' 'a/b' '..'; do
    (cd "$work" && TMPDIR="$ptmp" "$recovery" verify-card "$badid" --requires gpu --source=files >/dev/null 2>"$tmp/badid.err")
    report "verify-card refuses the path-shaped id '$badid'" "$([ $? -ne 0 ] && grep -q 'invalid card id' "$tmp/badid.err" && echo 0 || echo 1)"
done
(cd "$work" && TMPDIR="/nonexistent/x" "$recovery" verify-card FIX902 --requires gpu --source=files >/dev/null 2>"$tmp/nomk.err")
report "verify-card fails closed (no predictable fallback) when mktemp -d fails" \
    "$([ $? -ne 0 ] && grep -q 'cannot create a private temp dir' "$tmp/nomk.err" && echo 0 || echo 1)"

# ===========================================================================
# 3+4. --source=issues: pre-seeded Issue, no local kanban/ file for the
#      original -- the post-cutover "Issues-only card" shape. handoff still
#      pushes a real WIP branch, so a second bare origin + clone is used.
# ===========================================================================
origin2="$tmp/origin2.git"
work2="$tmp/work2"
git init -q --bare "$origin2"
git clone -q "$origin2" "$work2" 2>/dev/null
git -C "$work2" config user.email test@example.com
git -C "$work2" config user.name "Devloop Test"
git -C "$work2" config commit.gpgsign false
mkdir -p "$work2/kanban/backlog"
mkdir -p "$work2/.claude"; printf '{}' > "$work2/.claude/maxine-agents.json"
: > "$work2/.fixture-keep"
git -C "$work2" add -- .fixture-keep .claude/maxine-agents.json
git -C "$work2" commit -qm base >/dev/null
git -C "$work2" push -q origin HEAD:main
git -C "$work2" fetch -q origin main

gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
mkdir -p "$gh_state/issues"
cat > "$gh_state/issues/1.json" <<'JSON'
{"title":"FIX902 -- fixture","body":"Original body line.","labels":["id:FIX902","state:review","epic:issues-epic","requires:gpu"],"state":"open"}
JSON
echo 1 > "$gh_state/issue-counter"
export FAKE_GH_STATE_DIR="$gh_state"
export KANBAN_ISSUES_REPO="fake/repo"

(cd "$work2" && PATH="$gh_bin:$PATH" "$recovery" handoff FIX902 --branch agent-wip-2 --add-requires "extra-cap" --source=issues 2>"$tmp/ihandoff.err") >/dev/null
ihandoff_rc=$?
report "issues handoff: exits 0" "$([ "$ihandoff_rc" -eq 0 ] && echo 0 || echo 1)"

git -C "$work2" ls-remote --heads origin agent-wip-2 2>/dev/null | grep -q agent-wip-2
report "issues handoff: WIP branch still pushed to origin (code, not kanban state)" "$?"

if [ ! -e "$work2/kanban/backlog/HANDOFF-FIX902.md" ]; then
    report "issues handoff: no local kanban/ file written for HANDOFF-FIX902 (Issues-only)" 0
else
    report "issues handoff: no local kanban/ file written for HANDOFF-FIX902 (Issues-only)" 1
fi

handoff_issue=""
for f in "$gh_state"/issues/*.json; do
    [ -e "$f" ] || continue
    if grep -q '"id:HANDOFF-FIX902"' "$f" 2>/dev/null; then
        handoff_issue="$f"
    fi
done
[ -n "$handoff_issue" ] && report "issues handoff: HANDOFF-FIX902 created via gh" 0 || report "issues handoff: HANDOFF-FIX902 created via gh" 1
if [ -n "$handoff_issue" ]; then
    grep -q '"requires:extra-cap"' "$handoff_issue" && grep -q '"requires:gpu"' "$handoff_issue"
    report "issues handoff: HANDOFF-FIX902 carries the union of requires labels" "$?"
fi

orig_issue="$gh_state/issues/1.json"
grep -q "Superseded by HANDOFF-FIX902" "$orig_issue" 2>/dev/null
report "issues handoff: original Issue body gets the superseded-by note" "$?"
report "issues handoff: original Issue is closed" "$([ "$(jq -r '.state' "$orig_issue" 2>/dev/null)" = "closed" ] && echo 0 || echo 1)"
grep -q '"state:done"' "$orig_issue" 2>/dev/null
report "issues handoff: original Issue carries state:done label" "$?"

(cd "$work2" && PATH="$gh_bin:$PATH" "$recovery" verify-card FIX902 --requires "gpu-extra" --source=issues 2>"$tmp/iverify.err") >/dev/null
iverify_rc=$?
report "issues verify-card: exits 0" "$([ "$iverify_rc" -eq 0 ] && echo 0 || echo 1)"
verify_issue=""
for f in "$gh_state"/issues/*.json; do
    [ -e "$f" ] || continue
    if grep -q '"id:VERIFY-FIX902"' "$f" 2>/dev/null; then
        verify_issue="$f"
    fi
done
[ -n "$verify_issue" ] && report "issues verify-card: VERIFY-FIX902 created via gh" 0 || report "issues verify-card: VERIFY-FIX902 created via gh" 1
if [ -n "$verify_issue" ]; then
    grep -q '"depends:FIX902"' "$verify_issue"
    report "issues verify-card: depends:FIX902 label set" "$?"
fi

# ===========================================================================
# 6. --source=refs (AR-16/LOOP62): handoff reads the original's epic/
#    requires off a REFS-ONLY card (no local kanban/ file anywhere -- the
#    post-cutover shape, mirroring the issues section above), resolves the
#    original via refs_append_body_note + refs_set_state (-> done), and
#    verify-card's epic lookup does the same quiet-degrade read. Bare
#    tracker fixture (this file's own bare-origin+clone recipe, matching
#    tests/check-kanban-refs-lib.sh's) + fake gh on PATH as a zero-gh
#    tripwire -- every command below passes --source=refs explicitly, so
#    (like the issues section) no maxine-agents.json is needed at all.
# ===========================================================================
origin3="$tmp/origin3.git"
work3="$tmp/work3"
git init -q --bare "$origin3"
git init -q "$work3"
git -C "$work3" config user.email test@example.com
git -C "$work3" config user.name "Devloop Refs Test"
git -C "$work3" config commit.gpgsign false
git -C "$work3" remote add origin "$origin3"
mkdir -p "$work3/.claude"; printf '{}' > "$work3/.claude/maxine-agents.json"
: > "$work3/.fixture-keep"
git -C "$work3" add -- .fixture-keep .claude/maxine-agents.json
git -C "$work3" commit -qm base >/dev/null
git -C "$work3" push -q origin HEAD:main
git -C "$work3" fetch -q origin main

rgh_bin="$tmp/gh-bin-refs"; rgh_state="$tmp/gh-state-refs"
make_fake_gh "$rgh_bin" "$rgh_state" >/dev/null
# claim-card.sh's claim/check/release take no --source= flag (only `ready`
# does) -- they resolve via _kanban_effective_source "", which without this
# would default to the config-fallback "issues" and (with the tripwire gh
# on PATH) genuinely shell out via _claim_done_match's issues arm. This is
# a fixture requirement, not a workaround for a shipped-code defect:
# _claim_done_match's refs arm is already explicit and gh-free.
export KANBAN_SOURCE=refs

# _refs_probe <fn> [args...] -- read a refs-lib internal (state isn't
# visible through any kanban.sh CLI surface) directly off $work3, the same
# sourcing trio kanban-recovery.sh itself loads.
_refs_probe() {
    (cd "$work3" && env CLAUDE_PLUGIN_ROOT="$plugin_root" PR="$plugin_root" \
        /bin/bash -c '. "$PR/scripts/kanban-lib.sh" && . "$PR/lib/ref-store.sh" && . "$PR/lib/session-id.sh" && . "$PR/scripts/kanban-refs-lib.sh" && "$@"' _ "$@")
}

mkcard "$tmp/FIX950-src.md" FIX950 refs-epic gpu
(cd "$work3" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$kanban" stage "$tmp/FIX950-src.md" in-progress --source=refs) >/dev/null 2>&1

(cd "$work3" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$claim" claim FIX950 >/dev/null 2>&1)
(cd "$work3" && "$claim" check FIX950 >/dev/null 2>&1)
report "refs: setup claims FIX950 (so handoff-releases-it is provable)" "$?"

echo "wip artifact" > "$work3/wip.txt"
git -C "$work3" add -- wip.txt
git -C "$work3" commit -qm "wip: partial progress" >/dev/null

(cd "$work3" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" \
    "$recovery" handoff FIX950 --branch agent-wip-3 --add-requires "linux" --note "refs handoff note" --source=refs 2>"$tmp/rhandoff.err") >/dev/null
rhandoff_rc=$?
report "refs handoff: exits 0" "$([ "$rhandoff_rc" -eq 0 ] && echo 0 || echo 1)"

git -C "$work3" ls-remote --heads origin agent-wip-3 2>/dev/null | grep -q agent-wip-3
report "refs handoff: WIP branch pushed to origin" "$?"

if [ ! -e "$work3/kanban" ]; then
    report "refs handoff: no local kanban/ directory anywhere (refs-only original + HANDOFF card)" 0
else
    report "refs handoff: no local kanban/ directory anywhere (refs-only original + HANDOFF card)" 1
fi

handoff_show=$(cd "$work3" && "$kanban" show HANDOFF-FIX950 --source=refs 2>/dev/null)
case "$handoff_show" in
    *"requires: [gpu, linux]"*) report "refs handoff: HANDOFF-FIX950 requires is the union (original's refs-read gpu + --add-requires linux)" 0 ;;
    *) report "refs handoff: HANDOFF-FIX950 requires is the union (original's refs-read gpu + --add-requires linux) -- got: $handoff_show" 1 ;;
esac
case "$handoff_show" in
    *"epic: refs-epic"*) report "refs handoff: HANDOFF-FIX950 inherits the original's epic (read via refs_body_only off a refs-only card)" 0 ;;
    *) report "refs handoff: HANDOFF-FIX950 inherits the original's epic -- got: $handoff_show" 1 ;;
esac
case "$handoff_show" in
    *"agent-wip-3"*) report "refs handoff: card body links the WIP branch" 0 ;;
    *) report "refs handoff: card body links the WIP branch" 1 ;;
esac
case "$handoff_show" in
    *"refs handoff note"*) report "refs handoff: card body includes --note" 0 ;;
    *) report "refs handoff: card body includes --note" 1 ;;
esac

orig_show=$(cd "$work3" && "$kanban" show FIX950 --source=refs 2>/dev/null)
case "$orig_show" in
    *"Superseded by HANDOFF-FIX950"*) report "refs handoff: original card ref carries the superseded-by note (refs_append_body_note)" 0 ;;
    *) report "refs handoff: original card ref carries the superseded-by note -- got: $orig_show" 1 ;;
esac
orig_state=$(_refs_probe _refs_state FIX950 2>/dev/null)
[ "$orig_state" = "done" ] && report "refs handoff: original card ref moved to state:done (refs_set_state)" 0 \
    || report "refs handoff: original card ref moved to state:done -- got state '$orig_state'" 1

(cd "$work3" && "$claim" check FIX950 >/dev/null 2>&1)
report "refs handoff: claim on FIX950 released" "$([ $? -ne 0 ] && echo 0 || echo 1)"

# --- refs verify-card: epic lookup off a second refs-only original --------
mkcard "$tmp/FIX951-src.md" FIX951 refs-verify-epic macos
(cd "$work3" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$kanban" stage "$tmp/FIX951-src.md" review --source=refs) >/dev/null 2>&1

(cd "$work3" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" \
    "$recovery" verify-card FIX951 --requires "gpu-extra" --suites "unit, smoke" --note "refs verify note" --source=refs 2>"$tmp/rverify.err") >/dev/null
rverify_rc=$?
report "refs verify-card: exits 0" "$([ "$rverify_rc" -eq 0 ] && echo 0 || echo 1)"

verify_show=$(cd "$work3" && "$kanban" show VERIFY-FIX951 --source=refs 2>/dev/null)
case "$verify_show" in
    *"depends_on: [FIX951]"*) report "refs verify-card: depends_on the original id" 0 ;;
    *) report "refs verify-card: depends_on the original id -- got: $verify_show" 1 ;;
esac
case "$verify_show" in
    *"requires: [gpu-extra]"*) report "refs verify-card: requires is the higher tier" 0 ;;
    *) report "refs verify-card: requires is the higher tier -- got: $verify_show" 1 ;;
esac
case "$verify_show" in
    *"epic: refs-verify-epic"*) report "refs verify-card: epic inherited from the refs-only original (the epic-lookup arm)" 0 ;;
    *) report "refs verify-card: epic inherited from the refs-only original -- got: $verify_show" 1 ;;
esac
case "$verify_show" in
    *"unit, smoke"*) report "refs verify-card: --suites carried into the body" 0 ;;
    *) report "refs verify-card: --suites carried into the body" 1 ;;
esac

orig951_show=$(cd "$work3" && "$kanban" show FIX951 --source=refs 2>/dev/null)
case "$orig951_show" in
    *"Superseded"*) report "refs verify-card: original card is NOT mutated" 1 ;;
    *) report "refs verify-card: original card is NOT mutated" 0 ;;
esac

if [ -s "$rgh_state/calls.log" ]; then
    report "refs mode: fake-gh calls.log stays EMPTY (no refs path shells out to gh)" 1
else
    report "refs mode: fake-gh calls.log stays EMPTY (no refs path shells out to gh)" 0
fi

if [ "$fail" -eq 0 ]; then
    echo "check-kanban-recovery: ok"
    exit 0
fi
echo "check-kanban-recovery: $fail check(s) FAILED" >&2
exit 1
