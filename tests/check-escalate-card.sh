#!/bin/bash
# tests/check-escalate-card.sh -- selftest for
# plugins/maxine-agents/scripts/escalate-card.sh (LOOP4): cheap-model-thrash
# escalation to the top-tier model.
#
# Stands up a fixture git repo (tests/lib/fixture-repo.sh), runs the REAL
# escalate-card.sh against a fixture original card, and asserts: the
# ESCALATE card is created with `model: <topTier>` (default "opus" via
# defaults.json, and separately proven overridable via maxine-agents.json's
# `topTier` key -- the LOOP4 deviation from the upstream repository's hardcoded `model:
# opus`), the original's epic + requires are carried forward, an explicit
# requires-csv arg wins over the carried-forward value, missing args fail
# closed, and -- the load-bearing check -- the generated ESCALATE card is
# READY per the shared card_ready (so a Stop-hook-style still-actionable
# probe using the same predicate would count it as pullable).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only (not `-e`).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
esc="$plugin_root/scripts/escalate-card.sh"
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


tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-escalate-card-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$esc" ] || report "escalate-card.sh is executable" 1

export CLAUDE_PLUGIN_ROOT="$plugin_root"

mkcard() { # mkcard <path> <id> <epic> <requires-csv>
    path="$1"; id="$2"; epic="$3"; reqs="$4"
    {
        echo '---'
        echo "id: $id"
        echo "epic: $epic"
        echo 'depends_on: []'
        echo 'gate: ""'
        echo "requires: [$reqs]"
        echo '---'
        echo "# $id -- fixture card"
    } > "$path"
}

# ===========================================================================
# 1. Default topTier (defaults.json's "opus"), carried-forward epic/requires
# ===========================================================================
work="$tmp/work"
make_fixture_repo "$work" '{}'
mkdir -p "$work/kanban/backlog" "$work/kanban/review" "$work/kanban/done"
mkcard "$work/kanban/review/FIX999-fixture.md" FIX999 demo-epic macos

created=$(cd "$work" && "$esc" FIX999 worktree-agent-xyz "thrash: 2 rework rounds, 240k tokens" 2>"$tmp/esc.err")
rc=$?
report "escalate-card.sh exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
[ -f "$created" ] && report "ESCALATE card created ($created)" 0 || report "ESCALATE card created" 1
case "$created" in
    */kanban/backlog/ESCALATE-FIX999-pickup.md) report "card path/name correct" 0 ;;
    *) report "card path/name correct (got: $created)" 1 ;;
esac

grep -qx "model: opus" "$created" 2>/dev/null && report "card carries model: opus (defaults.json topTier)" 0 || report "card carries model: opus (defaults.json topTier)" 1
grep -qxF "requires: [macos]" "$created" 2>/dev/null && report "original requires carried forward" 0 || report "original requires carried forward" 1
grep -qx "epic: demo-epic" "$created" 2>/dev/null && report "original epic carried forward" 0 || report "original epic carried forward" 1
grep -q "worktree-agent-xyz" "$created" 2>/dev/null && report "WIP branch linked in body" 0 || report "WIP branch linked in body" 1
grep -q "thrash: 2 rework rounds" "$created" 2>/dev/null && report "escalation reason linked in body" 0 || report "escalation reason linked in body" 1
grep -qF "Fix each open Blocker, or cut the blocked part out of the change and name it in your hand-back so the orchestrator files it as a new card." "$created" 2>/dev/null \
    && report "body lets the pickup fix each open Blocker or cut the blocked part out for a new card" 0 \
    || report "body lets the pickup fix each open Blocker or cut the blocked part out for a new card" 1
grep -qF "Code with an open Blocker never merges." "$created" 2>/dev/null \
    && report "body says code with an open Blocker never merges" 0 \
    || report "body says code with an open Blocker never merges" 1

# --- THE load-bearing assertion: the ESCALATE card is READY ---------------
# card_ready is the shared readiness predicate a still-actionable probe
# would use, so readiness here == a probe using the same predicate would
# count it as pullable.
. "$plugin_root/scripts/kanban-lib.sh"
if (cd "$work" && card_ready "$created"); then
    report "ESCALATE card is READY (unclaimed backlog card, no deps/gate)" 0
else
    report "ESCALATE card is READY" 1
fi

# --- LOOP219: the pickup card is not written through a symlink planted at the OLD predictable name ---
ptmp="$tmp/ptmp"; mkdir -p "$ptmp"
sentinel="$tmp/sentinel.txt"; echo "SENTINEL-UNCHANGED" > "$sentinel"
ln -s "$sentinel" "$ptmp/ESCALATE-FIX999-pickup.md"
created5=$(cd "$work" && TMPDIR="$ptmp" "$esc" FIX999 br "planted symlink" 2>"$tmp/esc5.err")
rc=$?
report "escalate with a symlink planted at the OLD <escid>-pickup.md: still staged" \
    "$([ "$rc" -eq 0 ] && [ -f "$created5" ] && echo 0 || echo 1)"
[ "$(cat "$sentinel")" = "SENTINEL-UNCHANGED" ]
report "escalate: the planted pickup symlink was NOT written through" "$?"
# shellcheck disable=SC2010 # the pickup directory holds only names the script writes
left=$(ls "$ptmp" | grep -vc '^ESCALATE-FIX999-pickup\.md$' || true)
report "escalate: no scratch dir is left behind in TMPDIR" "$([ "$left" -eq 0 ] && echo 0 || echo 1)"
(cd "$work" && TMPDIR="$ptmp" "$esc" '../x' br "bad id" >/dev/null 2>"$tmp/esc5b.err")
report "escalate refuses a path-shaped original id" "$([ $? -ne 0 ] && grep -q 'invalid card id' "$tmp/esc5b.err" && echo 0 || echo 1)"
(cd "$work" && TMPDIR="/nonexistent/x" "$esc" FIX999 br "no mktemp" >/dev/null 2>"$tmp/esc5c.err")
report "escalate fails closed (no predictable fallback) when mktemp -d fails" \
    "$([ $? -ne 0 ] && grep -q 'cannot create a private temp dir' "$tmp/esc5c.err" && echo 0 || echo 1)"

# --- explicit requires-csv arg overrides the carried-forward value --------
created2=$(cd "$work" && "$esc" FIX999 br "reason two" "linux, swift-package" 2>"$tmp/esc2.err")
grep -qxF "requires: [linux, swift-package]" "$created2" 2>/dev/null \
    && report "explicit requires arg wins over carried-forward" 0 \
    || report "explicit requires arg wins over carried-forward" 1

# --- missing args fail closed ----------------------------------------------
(cd "$work" && "$esc" FIX999 >/dev/null 2>&1)
rc=$?
report "missing reason arg fails closed" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# --- an id with no discoverable original card still files a card ----------
created3=$(cd "$work" && "$esc" FIX-NOPE some-branch "no original to carry forward" 2>"$tmp/esc3.err")
[ -f "$created3" ] && report "escalation with an unknown original id still files a card" 0 || report "escalation with an unknown original id still files a card" 1
grep -qx "epic: escalation" "$created3" 2>/dev/null && report "unknown original falls back to 'escalation' epic" 0 || report "unknown original falls back to 'escalation' epic" 1

# ===========================================================================
# 2. topTier is a real config seam, not a hardcode -- override via
#    .claude/maxine-agents.json proves the LOOP4 deviation from the upstream repository's
#    hardcoded `model: opus`.
# ===========================================================================
work2="$tmp/work2"
make_fixture_repo "$work2" '{"topTier": "custom-tier"}'
mkdir -p "$work2/kanban/backlog"
created4=$(cd "$work2" && "$esc" FIX-CFG some-branch "config seam proof" 2>"$tmp/esc4.err")
grep -qx "model: custom-tier" "$created4" 2>/dev/null \
    && report "topTier is read through devloop_config (maxine-agents.json override honored)" 0 \
    || report "topTier is read through devloop_config (maxine-agents.json override honored)" 1

# ===========================================================================
# 3. --source=refs (LOOP58): bare origin + work clone opted into refs, same
#    fixture recipe as tests/check-kanban-refs-lib.sh (a fake gh on PATH as
#    a zero-gh tripwire). The ESCALATE card must land as a card ref in the
#    REAL backlog -- carrying the original's epic + requires -- with NO
#    local kanban/backlog/ file written, and escalate-card.sh must print
#    the card's id (not a files path) on success. An unknown original must
#    DIE loudly (refs is the only source of truth there; contrast with
#    section 1's "unknown original still files a card" files-mode degrade).
# ===========================================================================
origin3="$tmp/origin3.git"
work3="$tmp/work3"
git init -q --bare "$origin3"
git init -q "$work3"
git -C "$work3" config user.email test@example.com
git -C "$work3" config user.name "Devloop Test"
git -C "$work3" config commit.gpgsign false
git -C "$work3" remote add origin "$origin3"
mkdir -p "$work3/.claude"
printf '{"kanban":{"source":"refs"}}\n' > "$work3/.claude/maxine-agents.json"
: > "$work3/.fixture-keep"
git -C "$work3" add -A
git -C "$work3" commit -q -m init
git -C "$work3" push -q origin HEAD:main
git -C "$work3" fetch -q origin main

refs_gh_bin=$(make_fake_gh "$tmp/refs-gh-bin" "$tmp/refs-gh-state")

mkcard "$tmp/RF1-fixture.md" RF1 refs-epic vpn
if (cd "$work3" && "$plugin_root/scripts/kanban.sh" stage "$tmp/RF1-fixture.md" backlog) >/dev/null 2>"$tmp/rf1-stage.err"; then
    report "refs fixture: original card RF1 staged into refs backlog" 0
else
    report "refs fixture: original card RF1 staged into refs backlog (err: $(cat "$tmp/rf1-stage.err" 2>/dev/null))" 1
fi

created5=$(cd "$work3" && FAKE_GH_STATE_DIR="$tmp/refs-gh-state" PATH="$(dirname "$refs_gh_bin"):$PATH" \
    "$esc" RF1 refs-wip-branch "refs-mode escalation reason" 2>"$tmp/esc5.err")
rc=$?
report "refs escalate: exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "refs escalate: prints the card's id, not a files path (got: $created5)" \
    "$([ "$created5" = "ESCALATE-RF1" ] && echo 0 || echo 1)"

if [ ! -e "$work3/kanban/backlog/ESCALATE-RF1-pickup.md" ]; then
    report "refs escalate: no local kanban/backlog/ file written" 0
else
    report "refs escalate: no local kanban/backlog/ file written" 1
fi

if [ ! -s "$tmp/refs-gh-state/calls.log" ]; then
    report "refs escalate: zero gh calls (calls.log empty)" 0
else
    report "refs escalate: zero gh calls (calls.log: $(cat "$tmp/refs-gh-state/calls.log"))" 1
fi

out5=$(cd "$work3" && "$plugin_root/scripts/kanban.sh" show ESCALATE-RF1 2>"$tmp/esc5-show.err")
printf '%s\n' "$out5" | grep -qx "epic: refs-epic" \
    && report "refs escalate: original epic carried forward" 0 \
    || report "refs escalate: original epic carried forward" 1
printf '%s\n' "$out5" | grep -qxF "requires: [vpn]" \
    && report "refs escalate: original requires carried forward" 0 \
    || report "refs escalate: original requires carried forward" 1
printf '%s\n' "$out5" | grep -qx "model: opus" \
    && report "refs escalate: model: opus (defaults.json topTier)" 0 \
    || report "refs escalate: model: opus (defaults.json topTier)" 1

(cd "$work3" && FAKE_GH_STATE_DIR="$tmp/refs-gh-state" PATH="$(dirname "$refs_gh_bin"):$PATH" \
    "$esc" RF-NOPE some-branch "unknown original in refs mode" >/dev/null 2>"$tmp/esc5b.err")
report "refs escalate: an unknown original DIES loudly (refs is the only source of truth)" \
    "$([ $? -ne 0 ] && echo 0 || echo 1)"

# ===========================================================================
# 4. --source=issues (LOOP58): pre-seeded Issue for the original, same
#    fixture recipe as tests/check-kanban-recovery.sh's issues section (a
#    fake gh shim + KANBAN_ISSUES_REPO, no local kanban/ file for the
#    original at all -- the post-cutover "Issues-only card" shape). The
#    ESCALATE card must be upserted as a real Issue carrying the original's
#    epic + requires labels forward, with NO local kanban/backlog/ file. An
#    unknown original must DIE loudly (same rationale as the refs case).
# ===========================================================================
work4="$tmp/work4"
make_fixture_repo "$work4" '{}'

issues_gh_bin="$tmp/issues-gh-bin"
issues_gh_state="$tmp/issues-gh-state"
make_fake_gh "$issues_gh_bin" "$issues_gh_state" >/dev/null
mkdir -p "$issues_gh_state/issues"
cat > "$issues_gh_state/issues/1.json" <<'JSON'
{"title":"IS1 -- fixture","body":"Original body line.","labels":["id:IS1","state:backlog","epic:issues-epic","requires:swift-package"],"state":"open"}
JSON
echo 1 > "$issues_gh_state/issue-counter"

created6=$(cd "$work4" && FAKE_GH_STATE_DIR="$issues_gh_state" KANBAN_ISSUES_REPO="fake/repo" \
    PATH="$issues_gh_bin:$PATH" "$esc" IS1 issues-wip-branch "issues-mode escalation reason" --source=issues 2>"$tmp/esc6.err")
rc=$?
report "issues escalate: exits 0 (err: $(cat "$tmp/esc6.err" 2>/dev/null))" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "issues escalate: prints the card's id, not a files path (got: $created6)" \
    "$([ "$created6" = "ESCALATE-IS1" ] && echo 0 || echo 1)"

escalate_issue=""
for f in "$issues_gh_state"/issues/*.json; do
    [ -e "$f" ] || continue
    grep -q '"id:ESCALATE-IS1"' "$f" 2>/dev/null && escalate_issue="$f"
done
[ -n "$escalate_issue" ] && report "issues escalate: ESCALATE-IS1 upserted as an Issue" 0 \
    || report "issues escalate: ESCALATE-IS1 upserted as an Issue" 1
if [ -n "$escalate_issue" ]; then
    grep -q '"epic:issues-epic"' "$escalate_issue" \
        && report "issues escalate: original epic carried forward as a label" 0 \
        || report "issues escalate: original epic carried forward as a label" 1
    grep -q '"requires:swift-package"' "$escalate_issue" \
        && report "issues escalate: original requires carried forward as a label" 0 \
        || report "issues escalate: original requires carried forward as a label" 1
    grep -q '"model:opus"' "$escalate_issue" \
        && report "issues escalate: model:opus label (defaults.json topTier)" 0 \
        || report "issues escalate: model:opus label (defaults.json topTier)" 1
fi

if [ ! -e "$work4/kanban/backlog/ESCALATE-IS1-pickup.md" ]; then
    report "issues escalate: no local kanban/backlog/ file written" 0
else
    report "issues escalate: no local kanban/backlog/ file written" 1
fi

(cd "$work4" && FAKE_GH_STATE_DIR="$issues_gh_state" KANBAN_ISSUES_REPO="fake/repo" \
    PATH="$issues_gh_bin:$PATH" "$esc" IS-NOPE some-branch "unknown original in issues mode" --source=issues >/dev/null 2>"$tmp/esc6b.err")
report "issues escalate: an unknown original DIES loudly (issues is the only source of truth)" \
    "$([ $? -ne 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-escalate-card: ok"
    exit 0
fi
echo "check-escalate-card: $fail check(s) FAILED" >&2
exit 1
