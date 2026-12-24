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
#   - moved: the open tickets a closed ticket's criteria name, their age,
#     what starts them, the flag past 14 days (a mutant for that rule), a
#     fixed number of calls, the cut window, and hostile card text.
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

# =============================================================================
# 6. moved: the open tickets that a closed ticket's acceptance criteria name in `moved to #N` (issues backend).
# =============================================================================
make_fake_gh "$tmp/mv-bin" "$tmp/mv-state" >/dev/null
mv_groom="$groom"
mv_run() {
    (cd "$iwork" && FAKE_GH_STATE_DIR="$tmp/mv-state" PATH="$tmp/mv-bin:$PATH" "$mv_groom" "$@" 2>&1)
}
mv_eq() { [ "$2" = "$3" ] && report "$1" 0 || report "$1 (expected [$3], got [$2])" 1; }
# mv_issue <n> <open|closed> <labels, comma-separated> <days since it was filed> <body, printf escapes>
mv_issue() {
    python3 - "$tmp/mv-state/issues/$1.json" "$2" "$3" "$4" "$(printf "$5")" <<'EOF'
import json, sys, time
path, state, labels, days, body = sys.argv[1:6]
iso = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - ago))
json.dump({"title": "a ticket", "body": body, "state": state, "labels": [l for l in labels.split(",") if l],
           "created_at": iso(int(days) * 86400 + 600), "updated_at": iso(60)}, open(path, "w"))
EOF
}
mv_day() { python3 -c 'import sys, time; print(time.strftime("%Y-%m-%d", time.gmtime(time.time() + int(sys.argv[1]) * 86400)))' "$1"; }
mv_eq "moved: no closed ticket at all: empty output" "$(mv_run moved)" ""

mv_ac='## Acceptance criteria\n- [x] one\n'
mv_issue 10 closed "id:MV10,state:done" 40 "$mv_ac- [ ] the second measurement, moved to #20\n- [ ] Moved to\n  #21 as agreed\n"
mv_issue 11 closed "id:MV11,state:done" 40 "$mv_ac- [ ] moved to #20\n- [ ] moved to #22, moved to #23\n### Notes\nmoved to #30\n"
mv_issue 12 closed "id:MV12,state:done" 40 "## Context\nmoved to #30\n## Acceptance\n\`\`\`\nmoved to #30\n\`\`\`\n- [ ] moved to #24 and moved to #25\n- [ ] moved to #26, moved to #27, moved to #99, moved to #28\n---\nmoved to #30\n"
mv_issue 20 open "id:MV20,state:backlog" 15 "x"
mv_issue 21 open "id:MV21,state:backlog" 14 "x"
mv_issue 22 open "id:MV22,state:backlog,depends:MV20" 90 "x"
mv_issue 23 open "id:MV23,state:backlog,depends:MV10" 90 "x"
mv_issue 24 open "id:MV24,state:backlog,gate:not-before:$(mv_day 9)T00:00:00Z" 90 "x"
mv_issue 25 open "id:MV25,state:backlog,gate:not-before:$(mv_day -9)T00:00:00Z" 90 "x"
mv_issue 26 open "id:MV26,state:backlog,gate:check:scripts/twenty-merges.sh" 90 "x"
mv_issue 27 open "" 3 "a plain Issue, no card labels"
mv_issue 28 closed "id:MV28,state:done" 90 "done since"
mv_issue 30 open "id:MV30,state:backlog" 90 "named outside the criteria only"
: > "$tmp/mv-state/calls.log"
mv_want="MOVED MV20 15d from MV10,MV11 start=none FORGOTTEN
MOVED MV21 14d from MV10 start=none
MOVED MV22 90d from MV11 start=dependency:MV20
MOVED MV23 90d from MV11 start=none FORGOTTEN
MOVED MV24 90d from MV12 start=date:$(mv_day 9)
MOVED MV25 90d from MV12 start=none FORGOTTEN
MOVED MV26 90d from MV12 start=check:scripts/twenty-merges.sh
MOVED #27 3d from MV12 start=none"
mv_eq "moved: one line per open ticket named in the criteria, with its source, its age since it was filed and what starts it" \
    "$(mv_run moved | sort)" "$(printf '%s\n' "$mv_want" | sort)"
mv_calls=$(grep -c '^api ' "$tmp/mv-state/calls.log")
mv_eq "moved: two reads for eight tickets, whatever their number" "$mv_calls" 2
grep -Eq '^(issue (edit|create|close|reopen|comment)|label|api .*(DELETE|PATCH|POST))' "$tmp/mv-state/calls.log" \
    && report "moved: no call changes anything" 1 || report "moved: no call changes anything" 0
check_contains "moved: 'all' runs it too" "MOVED MV20 15d from MV10,MV11 start=none FORGOTTEN" "$(mv_run all)"

# The mutant: the age rule is one day off, and the ticket of 14 days is flagged as well.
mkdir -p "$tmp/m-age"; cp -R "$plugin_root/scripts" "$tmp/m-age/scripts"; ln -s "$plugin_root/lib" "$tmp/m-age/lib"
sed 's/"\$age" -gt 14/"$age" -ge 14/' "$groom" > "$tmp/m-age/scripts/kanban-groom.sh"
cmp -s "$groom" "$tmp/m-age/scripts/kanban-groom.sh" && report "mutant age rule: the edit changed nothing" 1
mv_groom="$tmp/m-age/scripts/kanban-groom.sh"
check_contains "mutant age rule: 14 days are flagged" "MOVED MV21 14d from MV10 start=none FORGOTTEN" "$(mv_run moved)"
mv_groom="$groom"

# A claimed ticket is not forgotten.
git init -q --bare "$tmp/mv-origin.git"
git -C "$iwork" remote add origin "$tmp/mv-origin.git"
mv_claim=$(git -C "$iwork" commit-tree 'HEAD^{tree}' -m "claimed by someone" </dev/null)
git -C "$iwork" push -q origin "$mv_claim:refs/maxine-agents/claim/MV20"
out=$(mv_run moved)
check_contains "moved: a claimed ticket is listed" "MOVED MV20 15d from MV10,MV11 start=none" "$out"
check_not_contains "moved: a claimed ticket is not flagged" "MOVED MV20 15d from MV10,MV11 start=none FORGOTTEN" "$out"
: > "$tmp/mv-state/calls.log"
mv_eq "moved: the same lines when claims are made over the API" "$(CLAIM_GH_REPO=fake/fake mv_run moved)" "$out"
mv_eq "moved: and the claims cost no call for each ticket" "$(grep -c '^api ' "$tmp/mv-state/calls.log")" 2

# The text of a ticket is data: nothing in it is run, expanded or printed raw.
mv_issue 13 closed "id:MV\$(touch $tmp/pwned)*,state:done" 40 "$mv_ac- [ ] moved to #29 and moved to #* and moved to #\$(touch $tmp/pwned)\n"
mv_issue 29 open "id:MV29,state:backlog,gate:check:a\`touch $tmp/pwned\`\\\\033[31m*" 90 "x"
out=$(mv_run moved)
check_contains "moved: a hostile label is still one line" "MOVED MV29 90d from MV" "$out"
if printf '%s' "$out" | LC_ALL=C tr -d '\n' | LC_ALL=C grep -q '[[:cntrl:]$`*]'; then
    report "moved: control bytes and shell signs are not printed: [$out]" 1
else
    report "moved: control bytes and shell signs are not printed" 0
fi
[ ! -e "$tmp/pwned" ] && report "moved: nothing from a ticket is run" 0 || report "moved: a ticket's text was run" 1

# Which headings and which spellings count. mv_names <label> <ids wanted> <body of a closed ticket, printf escapes>
mv_issue 31 open "id:MV31,state:backlog" 3 "x"; mv_issue 32 open "id:MV32,state:backlog" 3 "x"; mv_issue 33 open "id:MV33,state:backlog" 3 "x"
mv_ids() { mv_issue 14 closed "id:MV14,state:done" 40 "$1"; mv_run moved | sed -n 's/^MOVED \([^ ]*\) .* from MV14 .*/\1/p' | sort | tr '\n' ' '; }
mv_names() { mv_eq "$1" "$(mv_ids "$3")" "$2"; }
mv_suffix='## Acceptance criteria (outcome-level)\n- [ ] moved to #31\n'
mv_names "moved: the heading of the plugin's own epic template, with its suffix" "MV31 " "$mv_suffix"
mv_names "moved: a heading Acceptance test counts, as in spec-gaps" "MV31 " '## Acceptance test (write it first)\n- [ ] moved to #31\n'
mv_names "moved: another heading that begins with the word does not" "" '## Acceptance of the risk\n- [ ] moved to #31\n'
mv_names "moved: 'removed to' is another word" "" "$mv_ac- [ ] removed to #31\n"
mv_names "moved: emphasis around the words is no part of the number" "MV31 MV32 " "$mv_ac- [ ] _moved to #31_\n- [ ] moved to #32-\n"
mv_names "moved: a second and a third ticket of one list are named too" "MV31 MV32 MV33 " "$mv_ac- [ ] moved to #31 and #32\n- [ ] moved to #31, #32, and\n  #33 later\n"

# The mutant: the heading must end after the words, and the template's own heading is not read.
mkdir -p "$tmp/m-head"; cp -R "$plugin_root/scripts" "$tmp/m-head/scripts"; ln -s "$plugin_root/lib" "$tmp/m-head/lib"
sed 's/+acceptance( criteria| test|:? \*\$| \*\\()/+acceptance( criteria)?:? *$/' "$groom" > "$tmp/m-head/scripts/kanban-groom.sh"
cmp -s "$groom" "$tmp/m-head/scripts/kanban-groom.sh" && report "mutant heading: the edit changed nothing" 1
mv_groom="$tmp/m-head/scripts/kanban-groom.sh"
mv_names "mutant heading: the template's own heading is not read" "" "$mv_suffix"
mv_groom="$groom"

# Claims: a remote that answers and holds none leaves the flag, a remote that does not answer takes it off.
git init -q --bare "$tmp/mv-none.git"
mv_claims() { git -C "$iwork" remote set-url origin "$1"; mv_run moved | grep -e 'MOVED MV25 ' -e 'could not'; }
mv_unread="kanban-groom: moved: the claims could not be read"
mv_eq "moved: a remote without any claim: flagged, and nothing on stderr" "$(mv_claims "$tmp/mv-none.git")" \
    "MOVED MV25 90d from MV12 start=none FORGOTTEN"
mv_eq "moved: claims that cannot be read: one line says so, and nothing is flagged" "$(mv_claims "$tmp/no-such.git" | LC_ALL=C sort)" \
    "MOVED MV25 90d from MV12 start=none
$mv_unread"
mkdir -p "$tmp/m-claim"; cp -R "$plugin_root/scripts" "$tmp/m-claim/scripts"; ln -s "$plugin_root/lib" "$tmp/m-claim/lib"
sed 's/|| unread=1/|| :/' "$groom" > "$tmp/m-claim/scripts/kanban-groom.sh"
cmp -s "$groom" "$tmp/m-claim/scripts/kanban-groom.sh" && report "mutant claims: the edit changed nothing" 1
mv_groom="$tmp/m-claim/scripts/kanban-groom.sh"
mv_eq "mutant claims: a failed read flags the ticket again" "$(mv_claims "$tmp/no-such.git")" "MOVED MV25 90d from MV12 start=none FORGOTTEN"
mv_groom="$groom"
# the first read of the remote fails and the second one answers: the claims it brings are used
mv_git=$(command -v git); mkdir -p "$tmp/slow-bin"
printf '#!/bin/bash\n[ "$1" != ls-remote ] || [ -e "%s" ] || { : > "%s"; exit 1; }\nexec "%s" "$@"\n' "$tmp/slow-seen" "$tmp/slow-seen" "$mv_git" > "$tmp/slow-bin/git"
chmod +x "$tmp/slow-bin/git"
git -C "$iwork" remote set-url origin "$tmp/mv-origin.git"
out=$(cd "$iwork" && FAKE_GH_STATE_DIR="$tmp/mv-state" PATH="$tmp/slow-bin:$tmp/mv-bin:$PATH" "$groom" moved 2>&1 | grep -e 'MOVED MV20 ' -e 'could not')
[ -e "$tmp/slow-seen" ] || out="the first read did not fail"
mv_eq "moved: a claim that only the second read brings counts" "$out" "MOVED MV20 15d from MV10,MV11 start=none"

# A list of tickets that cannot be read is said on stderr, and is not a clean backlog.
mkdir -p "$tmp/fail-bin"
printf '#!/bin/bash\ncase "$*" in *"state=$FAIL_STATE"*) exit 1 ;; esac\nexec "%s" "$@"\n' "$tmp/mv-bin/gh" > "$tmp/fail-bin/gh"
chmod +x "$tmp/fail-bin/gh"
mv_fail() { (cd "$iwork" && FAIL_STATE="$1" FAKE_GH_STATE_DIR="$tmp/mv-state" PATH="$tmp/fail-bin:$tmp/mv-bin:$PATH" "$groom" moved 2>&1); }
mv_eq "moved: closed cards that cannot be read" "$(mv_fail closed)" "kanban-groom: moved: the closed cards could not be read"
mv_eq "moved: open tickets that cannot be read" "$(mv_fail open)" "kanban-groom: moved: the open tickets could not be read"

# 500 closed cards are read, and the output says when that was the limit.
mkdir -p "$tmp/cut-bin"
cat > "$tmp/cut-bin/gh" <<'EOF'
#!/bin/bash
echo x >> "$CUT_LOG"
page="${2##*page=}"; case "$2" in *state=closed*) n=$CUT_CLOSED ;; *) n=1 ;; esac
jq -n -c --argjson n "$n" --argjson p "$page" '[range(0; $n) | {number: (9000 - .), title: "t", body: "## Acceptance\n- [ ] nothing", labels: [], created_at: "2026-01-01T00:00:00Z"}] | .[(($p - 1) * 100):($p * 100)]' | jq -r "$4"
EOF
chmod +x "$tmp/cut-bin/gh"
cut_run() { : > "$tmp/cut.log"; (cd "$iwork" && CUT_LOG="$tmp/cut.log" CUT_CLOSED="$1" PATH="$tmp/cut-bin:$PATH" "$groom" moved 2>&1); }
mv_eq "moved: 499 closed cards are all read: empty output" "$(cut_run 499)" ""
mv_eq "moved: more than 500 closed cards: the output says that the read was cut" "$(cut_run 700)" \
    "MOVED-CUT only the newest 500 closed cards and the newest 500 open tickets were read"
mv_eq "moved: the read stops after five calls" "$(grep -c x "$tmp/cut.log")" 5

# Files backend: the number is the card's id, and the age counts from the commit that added the card.
fwork="$tmp/fwork"
git init -q "$fwork"
git -C "$fwork" config user.email t@example.com
git -C "$fwork" config user.name "Groom Test"
mkdir -p "$fwork/.claude" "$fwork/kanban/backlog" "$fwork/kanban/done" "$fwork/kanban/review"
printf '{"enabled":true,"kanban":{"source":"files"}}' > "$fwork/.claude/maxine-agents.json"
mv_card() { printf -- '---\nid: %s\ndepends_on: [%s]\ngate: "%s"\n---\n# %s -- a card\n\n%b\n' "$2" "$3" "$4" "$2" "$5" > "$fwork/kanban/$1/$2-x.md"; }
mv_card "done" FL1 "" "" "$mv_ac- [ ] moved to #FL2\n- [ ] moved to #FL3, moved to #FL4"
mv_card backlog FL2 "" "" "a follow-up"
mv_card backlog FL3 "FL2, FL1" "" "a follow-up"
git -C "$fwork" add -A
GIT_AUTHOR_DATE="$(mv_day -20)T00:00:00Z" GIT_COMMITTER_DATE="$(mv_day -20)T00:00:00Z" git -C "$fwork" commit -q -m "twenty days ago"
git -C "$fwork" mv kanban/backlog/FL2-x.md kanban/review/FL2-x.md; echo "a note" >> "$fwork/kanban/review/FL2-x.md"
mv_card backlog FL4 "" "not-before:$(mv_day 5)T00:00:00Z" "a follow-up"
git -C "$fwork" add -A; git -C "$fwork" commit -q -m "today: one card moved, one filed"
mv_eq "moved, files backend: the same lines; a move or a note does not make a card younger" \
    "$(cd "$fwork" && "$groom" moved 2>&1 | sort)" "MOVED FL2 20d from FL1 start=none FORGOTTEN
MOVED FL3 20d from FL1 start=dependency:FL2
MOVED FL4 0d from FL1 start=date:$(mv_day 5)"
check_contains "moved: a source that the probe cannot read says so" "moved: not read" "$(cd "$rwork" && "$groom" moved 2>&1)"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-kanban-groom: ok (all checks passed)"
    exit 0
fi
echo "check-kanban-groom: $fail check(s) failed" >&2
exit 1
