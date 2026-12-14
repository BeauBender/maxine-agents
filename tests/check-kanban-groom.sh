#!/bin/bash
# tests/check-kanban-groom.sh -- selftest for
# plugins/maxine-agents/scripts/kanban-groom.sh (AI-team T1): the
# deterministic backlog-groom probes, files backend + fake-gh issues
# backend, plus the read-only guarantee.
#
#   - dupes: two cards whose titles normalize identically (via the shared
#     lib/normalize-title.sh) -> one DUPE? line; distinct titles don't.
#   - stale: a card older than --days -> STALE <id> <age>d; fresh cards
#     silent. (files mode: age = last commit touching the card, driven
#     with GIT_AUTHOR_DATE/GIT_COMMITTER_DATE.)
#   - spec-gaps: no-acceptance for a body without an Acceptance section;
#     dead-anchor for a "Plan anchor:" path that no longer exists (label at
#     line start only, glob off, punctuation/#fragment/CR trimmed, absolute
#     or .. -> bad-anchor, control bytes stripped); a
#     spec-complete card is silent.
#   - issues mode (fake gh): the same probes over label-encoded cards,
#     and the probes make ZERO mutating gh calls (calls.log shows only
#     issue list/view reads).
#   - always exit 0; files-mode probes leave the tree byte-clean.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
groom="$plugin_root/scripts/kanban-groom.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-groom-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}
check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (must NOT contain [$2])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

mkcard() { # mkcard <dir> <id> <title> <body-extra>
    {
        echo '---'
        echo "id: $2"
        echo "epic: test"
        echo "depends_on: []"
        echo 'gate: ""'
        echo "requires: []"
        echo '---'
        echo "# $2 -- $3"
        echo
        printf '%s\n' "$4"
    } > "$1/kanban/backlog/$2-x.md"
}

# =============================================================================
# Files-backend fixture.
# =============================================================================
work="$tmp/work"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Groom Test"
mkdir -p "$work/.claude" "$work/kanban/backlog" "$work/docs/plans"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
printf '# plan\n' > "$work/docs/plans/real-epic.md"

mkcard "$work" FIX1 "Retry the gate!" "## Acceptance criteria
- [ ] works"
mkcard "$work" FIX2 "retry THE gate" "## Acceptance criteria
- [ ] works too"
mkcard "$work" FIX3 "Something distinct" "## Acceptance criteria
- [ ] fine
Plan anchor: docs/plans/real-epic.md"
mkcard "$work" FIX4 "Thin card" "just vibes, no acceptance section"
mkcard "$work" FIX5 "Anchored to nowhere" "## Acceptance criteria
- [ ] x
Plan anchor: docs/plans/gone.md"
mkcard "$work" FIX7 "Bold anchor live" "## Acceptance criteria
- [ ] x
**Plan anchor:** docs/plans/real-epic.md"
mkcard "$work" FIX8 "Bold anchor dead" "## Acceptance criteria
- [ ] x
**Plan anchor:** docs/plans/gone-bold.md"
mkcard "$work" FIX9 "Backticked anchor" "## Acceptance criteria
- [ ] x
**Plan anchor:** \`docs/plans/gone-tick.md\`"
mkcard "$work" FIX10 "Anchor without path" "## Acceptance criteria
- [ ] x
**Plan anchor:** TBD"
AC=$'## Acceptance criteria\n- [ ] x'
mkcard "$work" FIX11 "Glob anchor" "$AC
Plan anchor: docs/plans/*.md"
mkcard "$work" FIX12 "Glob star only" "$AC
Plan anchor: none * see later"
mkcard "$work" FIX13 "Prose then anchor" "$AC
See the Plan anchor below.
Plan anchor: docs/plans/real-epic.md"
mkcard "$work" FIX14 "Prose only" "$AC
This card has no Plan anchor yet."
mkcard "$work" FIX15 "Punctuated backtick" "$AC
Plan anchor: \`docs/plans/real-epic.md\`, section 2"
mkcard "$work" FIX16 "Fragment anchor" "$AC
Plan anchor: docs/plans/real-epic.md#section"
mkcard "$work" FIX17 "CRLF anchor" "$AC"$'\r\n'"Plan anchor: docs/plans/real-epic.md"$'\r'
mkcard "$work" FIX18 "Absolute anchor" "$AC
Plan anchor: /etc/passwd"
mkcard "$work" FIX19 "Dotdot anchor" "$AC
Plan anchor: ../../x.md"
# shellcheck disable=SC1078 # the argument spans two lines and ends in $'...' pieces on purpose
mkcard "$work" FIX20 "Control bytes" "$AC
Plan anchor: docs/plans/ctl"$'\033'"x"$'\r'"y.md"
mkcard "$work" FIX21 "Plain backticked live" "$AC
Plan anchor: \`docs/plans/real-epic.md\`"
mkcard "$work" FIX22 "Glob leak" "$AC
Plan anchor: /e*c/pass*"
mkcard "$work" FIX23 "Bulleted bold colon outside" "$AC
- **Plan anchor**: docs/plans/gone-list.md."
git -C "$work" add -A
GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    git -C "$work" commit -q -m "old cards"
mkcard "$work" FIX6 "Fresh card" "## Acceptance criteria
- [ ] fresh"
git -C "$work" add -A
git -C "$work" commit -q -m "fresh card"

# =============================================================================
# 1. dupes (files).
# =============================================================================
out=$(cd "$work" && "$groom" dupes); rc=$?
[ "$rc" -eq 0 ] && report "dupes exits 0" 0 || report "dupes exits 0 (rc=$rc)" 1
check_contains "normalized-title collision reported" "DUPE? FIX1 FIX2" "$out"
check_not_contains "distinct titles are not dupes" "FIX3" "$out"

# =============================================================================
# 2. stale (files; backdated commit).
# =============================================================================
out=$(cd "$work" && "$groom" stale --days 30)
check_contains "an old card is STALE" "STALE FIX1" "$out"
check_not_contains "a fresh card is not stale" "FIX6" "$out"
out=$(cd "$work" && "$groom" stale --days 99999)
[ -z "$out" ] && report "a huge --days threshold reports nothing" 0 \
    || report "expected silence at --days 99999 (got: $out)" 1

# =============================================================================
# 3. spec-gaps (files).
# =============================================================================
out=$(cd "$work" && "$groom" spec-gaps)
check_contains "a body without an Acceptance section is a GAP" "GAP FIX4 no-acceptance" "$out"
check_contains "a dead Plan anchor is a GAP" "GAP FIX5 dead-anchor:docs/plans/gone.md" "$out"
check_not_contains "a live anchor + acceptance card is clean" "FIX3" "$out"
check_not_contains "a bold label + existing path is clean (LOOP179)" "FIX7" "$out"
check_contains "a bold label + missing path names the path" "GAP FIX8 dead-anchor:docs/plans/gone-bold.md" "$out"
check_contains "a backticked path is unwrapped" "GAP FIX9 dead-anchor:docs/plans/gone-tick.md" "$out"
check_contains "a label with no path is no-anchor-path" "GAP FIX10 no-anchor-path" "$out"
check_not_contains "no dead-anchor:** false positive" "dead-anchor:**" "$out"
check_contains "a glob anchor stays literal (no pathname expansion)" "GAP FIX11 dead-anchor:docs/plans/*.md" "$out"
check_contains "a lone * token is no-anchor-path" "GAP FIX12 no-anchor-path" "$out"
check_not_contains "prose mention then a real anchor is clean" "FIX13" "$out"
check_not_contains "a prose-only mention is not an anchor line" "FIX14" "$out"
check_not_contains "trailing punctuation after a backticked path is trimmed" "FIX15" "$out"
check_not_contains "a #fragment is stripped before the existence test" "FIX16" "$out"
check_not_contains "a CRLF body is clean" "FIX17" "$out"
check_contains "an absolute anchor is bad-anchor" "GAP FIX18 bad-anchor:/etc/passwd" "$out"
check_contains "a .. anchor is bad-anchor" "GAP FIX19 bad-anchor:../../x.md" "$out"
check_contains "control bytes are stripped from the printed token" "GAP FIX20 dead-anchor:docs/plans/ctlxy.md" "$out"
if printf '%s' "$out" | LC_ALL=C grep -q '[[:cntrl:]]'; then
    report "no control byte in spec-gaps output" 1
else
    report "no control byte in spec-gaps output" 0
fi
check_not_contains "a plain label + backticked live path is clean" "FIX21" "$out"
check_contains "a glob absolute anchor is reported literally" "GAP FIX22 bad-anchor:/e*c/pass" "$out"
check_not_contains "a glob anchor never leaks a real file" "root:" "$out"
check_contains "bulleted label, colon outside emphasis, trailing dot" "GAP FIX23 dead-anchor:docs/plans/gone-list.md" "$out"

before=$(git -C "$work" status --porcelain)
(cd "$work" && "$groom" all) >/dev/null 2>&1
after=$(git -C "$work" status --porcelain)
[ "$before" = "$after" ] && report "probes are read-only (tree byte-clean)" 0 \
    || report "probes dirtied the tree: [$after]" 1

# =============================================================================
# 3b. REGRESSION: a `# ...` line INSIDE front-matter is not a title. The
# files probe once used a front-matter-blind awk, so such a card compared
# by its yaml comment -- inventing DUPE? pairs between unrelated cards.
# Every backend now shares kanban-lib.sh's card_title_stdin.
# =============================================================================
mkdir -p "$work/kanban/backlog"
printf -- '---\nid: YAML1\n# shared comment text\ndepends_on: []\n---\n# YAML1 -- a distinctive real title\n' \
    > "$work/kanban/backlog/YAML1.md"
printf -- '---\nid: YAML2\n# shared comment text\ndepends_on: []\n---\n# YAML2 -- a totally different real title\n' \
    > "$work/kanban/backlog/YAML2.md"
git -C "$work" add kanban/backlog/YAML1.md kanban/backlog/YAML2.md
git -C "$work" commit -q -m "yaml-comment cards"
out=$(cd "$work" && "$groom" dupes 2>/dev/null)
case "$out" in
    *"YAML1 YAML2"*) report "two cards sharing a front-matter comment are NOT reported as dupes" 1 ;;
    *) report "two cards sharing a front-matter comment are NOT reported as dupes" 0 ;;
esac

# =============================================================================
# 4. Issues backend (fake gh): same probes, zero mutating calls.
# =============================================================================
gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null

iwork="$tmp/iwork"
git init -q "$iwork"
git -C "$iwork" config user.email t@example.com
git -C "$iwork" config user.name "Groom Test"
mkdir -p "$iwork/.claude"
printf '{"enabled":true,"kanban":{"source":"issues","repo":"fake/fake"}}' > "$iwork/.claude/maxine-agents.json"
: > "$iwork/.keep"
git -C "$iwork" add .keep && git -C "$iwork" commit -q -m init

seed_issue() { # seed_issue <n> <id> <title> <body>
    python3 - "$gh_state" "$1" "$2" "$3" "$4" <<'EOF'
import json, sys
state, n, cid, title, body = sys.argv[1:6]
json.dump({"title": title, "body": body, "state": "open",
           "labels": [f"id:{cid}", "state:backlog"],
           "updatedAt": "2026-01-01T00:00:00Z"},
          open(f"{state}/issues/{n}.json", "w"))
EOF
}
seed_issue 1 GH1 "GH1 -- Fix the widget" "## Acceptance criteria\n- [ ] ok"
seed_issue 2 GH2 "GH2 -- fix THE widget!!" "## Acceptance criteria\n- [ ] ok"
seed_issue 3 GH3 "GH3 -- thin one" "no acceptance here"
echo 3 > "$gh_state/issue-counter"

run_igroom() {
    (cd "$iwork" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$groom" "$@" 2>/dev/null)
}
out=$(run_igroom dupes)
check_contains "issues: normalized-title collision reported" "DUPE? GH1 GH2" "$out"
out=$(run_igroom stale --days 30)
check_contains "issues: updatedAt-old card is STALE" "STALE GH1" "$out"
out=$(run_igroom spec-gaps)
check_contains "issues: no-acceptance GAP via issues_body_only" "GAP GH3 no-acceptance" "$out"
muts=$(grep -cE '^(issue (edit|create|close|reopen|comment)|label|api -X (DELETE|PATCH|POST))' "$gh_state/calls.log" 2>/dev/null || true)
[ "${muts:-0}" = "0" ] && report "issues: probes made ZERO mutating gh calls" 0 \
    || report "issues: expected zero mutations, calls.log has $muts" 1

# =============================================================================
# 5. Refs backend (refs-kanban R3): same probes over card refs; no gh AT ALL.
# =============================================================================
gh_bin2="$tmp/gh-bin2"
gh_state2="$tmp/gh-state2"
make_fake_gh "$gh_bin2" "$gh_state2" >/dev/null

rorigin="$tmp/rorigin.git"
git init -q --bare "$rorigin"
rwork="$tmp/rwork"
git init -q "$rwork"
git -C "$rwork" config user.email t@example.com
git -C "$rwork" config user.name "Groom Refs Test"
git -C "$rwork" config commit.gpgsign false
git -C "$rwork" remote add origin "$rorigin"
mkdir -p "$rwork/.claude"
printf '{"enabled":true,"kanban":{"source":"refs"}}' > "$rwork/.claude/maxine-agents.json"
: > "$rwork/.keep"
git -C "$rwork" add .keep && git -C "$rwork" commit -q -m init

make_refs_card() { # make_refs_card <path> <id> <title> <body-line>
    printf -- '---\nid: %s\n---\n# %s\n\n%s\n' "$2" "$3" "$4" > "$1"
}
kanban_sh="$plugin_root/scripts/kanban.sh"
make_refs_card "$tmp/RF1.md" RF1 "RF1 -- Fix the widget" "## Acceptance criteria"
make_refs_card "$tmp/RF2.md" RF2 "RF2 -- fix THE widget!!" "## Acceptance criteria"
make_refs_card "$tmp/RF3.md" RF3 "RF3 -- thin one" "no acceptance here"
# RF1 published with an OLD committer date -> its cache-ref epoch is old.
(cd "$rwork" && env GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    FAKE_GH_STATE_DIR="$gh_state2" PATH="$gh_bin2:$PATH" \
    "$kanban_sh" stage "$tmp/RF1.md" backlog) >/dev/null
(cd "$rwork" && env FAKE_GH_STATE_DIR="$gh_state2" PATH="$gh_bin2:$PATH" \
    "$kanban_sh" stage "$tmp/RF2.md" backlog) >/dev/null
(cd "$rwork" && env FAKE_GH_STATE_DIR="$gh_state2" PATH="$gh_bin2:$PATH" \
    "$kanban_sh" stage "$tmp/RF3.md" backlog) >/dev/null

run_rgroom() {
    (cd "$rwork" && FAKE_GH_STATE_DIR="$gh_state2" PATH="$gh_bin2:$PATH" "$groom" "$@" 2>/dev/null)
}
out=$(run_rgroom dupes)
check_contains "refs: normalized-title collision reported" "DUPE? RF1 RF2" "$out"
out=$(run_rgroom stale --days 30)
check_contains "refs: old-committer-date card is STALE" "STALE RF1" "$out"
case "$out" in
    *"STALE RF2"*) report "refs: a fresh card is not stale" 1 ;;
    *) report "refs: a fresh card is not stale" 0 ;;
esac
out=$(run_rgroom spec-gaps)
check_contains "refs: no-acceptance GAP via refs_body_only" "GAP RF3 no-acceptance" "$out"
[ -s "$gh_state2/calls.log" ] \
    && report "refs: probes invoked gh ($(head -3 "$gh_state2/calls.log"))" 1 \
    || report "refs: probes never invoked gh at all" 0

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-kanban-groom: ok (all checks passed)"
    exit 0
fi
echo "check-kanban-groom: $fail check(s) failed" >&2
exit 1
