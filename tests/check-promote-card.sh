#!/bin/bash
# tests/check-promote-card.sh -- selftest for plugins/maxine-agents/scripts/
# promote-card.sh (LOOP14): resolve a consumer Issue by id: label, require
# candidate:plugin (or --force), the cross-repo dedup guard (comment+label
# on an existing match vs. file a new card), provenance footer, back-link
# comment + state:promoted + close on the consumer Issue.
#
# Hermetic: one throwaway bare-origin + work-clone git fixture (needed
# purely so _kanban_repo_root/devloop_config have a real repo to anchor
# on -- promote-card.sh is Issues-only, no files-mode kanban/ content is
# read or written) plus the shared fake `gh` shim
# (tests/lib/fixture-repo.sh::make_fake_gh). The "consumer" and "target"
# repos are two DIFFERENT -R strings against the SAME flat fake-gh issue
# store (the mock does not partition by repo) -- fixtures below choose
# distinct titles/bodies so no cross-repo false-positive dedup match can
# occur by construction; the dedup-comment scenario pre-seeds its "already
# promoted" target issue directly (same pattern
# tests/check-kanban-recovery.sh already uses for a from-gh fixture issue).
#
# Never touches the real .claude/.interventions.jsonl or any real gh/git
# remote. bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e` -- several assertions
# run commands that are SUPPOSED to fail; `set -u` still catches
# unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
promote_card="$plugin_root/scripts/promote-card.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

[ -x "$promote_card" ] || { echo "check-promote-card: FAIL -- $promote_card missing or not executable" >&2; exit 1; }

export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-promote-card-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# make_kanban_repo <name> -- bare origin + work clone, HEAD forced onto
# 'main', a maxine-agents.json baking in promotion.repo/prefix so most
# invocations below can omit --to. Mirrors tests/check-file-card.sh's
# helper of the same name/shape.
make_kanban_repo() {
    local name="$1" origin work
    origin="$tmp/${name}-origin.git"
    work="$tmp/${name}-work"
    git init -q --bare "$origin"
    git init -q "$work"
    git -C "$work" config user.email test@example.com
    git -C "$work" config user.name "Devloop Test"
    git -C "$work" config commit.gpgsign false
    git -C "$work" remote add origin "$origin"
    mkdir -p "$work/.claude"
    printf '{"kanban":{"source":"issues"},"cardPrefixes":["FIX"],"promotion":{"repo":"fake/plugin-repo","prefix":"LOOP"}}' > "$work/.claude/maxine-agents.json"
    : > "$work/.keep"
    git -C "$work" add -- .claude/maxine-agents.json .keep
    git -C "$work" commit -q -m "fixture: initial commit"
    git -C "$work" push -q -u origin main
    printf '%s' "$work"
}

work=$(make_kanban_repo consumer)

gh_bin_dir="$tmp/gh-bin"
gh_state_dir="$tmp/gh-state"
make_fake_gh "$gh_bin_dir" "$gh_state_dir" >/dev/null
export FAKE_GH_STATE_DIR="$gh_state_dir"
export KANBAN_ISSUES_REPO="fake/consumer-repo"
export PATH="$gh_bin_dir:$PATH"

# seed_issue <num> <title> <body> <labels-json-array>
seed_issue() {
    local num="$1" title="$2" body="$3" labels="$4"
    cat > "$gh_state_dir/issues/$num.json" <<JSON
{"title": $(printf '%s' "$title" | jq -Rs .), "body": $(printf '%s' "$body" | jq -Rs .), "labels": $labels, "state": "open"}
JSON
}
counter_at() { echo "$1" > "$gh_state_dir/issue-counter"; }

# =============================================================================
# T1 -- candidate:plugin required (refused BEFORE any mutation)
# =============================================================================
seed_issue 1 "Flaky UI test host wedges on repeated runs" \
    "# Flaky UI test host wedges on repeated runs

Some consumer-specific details nobody else will hit verbatim." \
    '["id:FIX8","state:backlog","epic:testing","model:sonnet"]'
counter_at 1

# T2/T3/T4 each pass a DISTINCT --file (rather than relying on the
# verbatim-copy fallback) so their promoted titles never accidentally
# equal the seed CONSUMER issue's own title -- the shared fake-gh store is
# flat (unpartitioned by -R, see the header note), so these DISJOINT-repo
# scenarios would otherwise see the consumer's own issue purely as a mock
# artifact. NOTE (revised after the LOOP15 E2E run-9 catch): this comment
# originally claimed "real promote-card.sh has no such gap" -- true only
# for disjoint repos. A SAME-repo promotion (consumer #0 promoting into
# its own tracker, or a sandboxed --to redirect at the consumer repo)
# really does self-match against the real API, which is why
# _pc_dedup_search now excludes the source issue when target == consumer.
# T6 pins that semantics -- and there the flat store is exactly the right
# model, not a fidelity gap.
gen_file_t2="$tmp/generalized-fix8.md"
cat > "$gen_file_t2" <<'EOF'
# UI test host wedge -- generic watchdog gap

A generic loop-machinery gap in how the test host watchdog detects a wedge
across repeated runs.
EOF

out=$(cd "$work" && "$promote_card" FIX8 2>&1); rc=$?
report "T1: refuses without candidate:plugin (nonzero exit)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
case "$out" in
    *candidate:plugin*) report "T1: error names the missing candidate:plugin label" 0 ;;
    *) report "T1: error names the missing candidate:plugin label -- got: $out" 1 ;;
esac
state1=$(jq -r .state "$gh_state_dir/issues/1.json")
report "T1: refused BEFORE any mutation (issue #1 still open)" "$([ "$state1" = "open" ] && echo 0 || echo 1)"
labels1=$(jq -r '.labels | join(",")' "$gh_state_dir/issues/1.json")
case ",$labels1," in
    *,state:promoted,*) report "T1: no state:promoted label leaked onto the refused issue" 1 ;;
    *) report "T1: no state:promoted label leaked onto the refused issue" 0 ;;
esac
if grep -q '^issue comment' "$gh_state_dir/calls.log"; then
    report "T1: no gh issue comment call happened on refusal" 1
else
    report "T1: no gh issue comment call happened on refusal" 0
fi

# =============================================================================
# T2 -- --force overrides the candidate:plugin requirement
# =============================================================================
: > "$gh_state_dir/calls.log"
out=$(cd "$work" && "$promote_card" FIX8 --force --file "$gen_file_t2" 2>&1); rc=$?
report "T2: --force succeeds without candidate:plugin (exit 0)" "$rc"
case "$out" in
    *"promoted FIX8"*) report "T2: reports the promotion" 0 ;;
    *) report "T2: reports the promotion -- got: $out" 1 ;;
esac
state1b=$(jq -r .state "$gh_state_dir/issues/1.json")
report "T2: consumer issue #1 closed after forced promotion" "$([ "$state1b" = "closed" ] && echo 0 || echo 1)"
labels1b=$(jq -r '.labels | join(",")' "$gh_state_dir/issues/1.json")
case ",$labels1b," in
    *,state:promoted,*) report "T2: consumer issue carries state:promoted" 0 ;;
    *) report "T2: consumer issue carries state:promoted -- got: $labels1b" 1 ;;
esac
case ",$labels1b," in
    *,candidate:plugin,*) report "T2: candidate:plugin label removed" 1 ;;
    *) report "T2: candidate:plugin label removed" 0 ;;
esac
report "T2: a new target issue (#2) was created" "$([ -f "$gh_state_dir/issues/2.json" ] && echo 0 || echo 1)"
t2_labels=$(jq -r '.labels | join(",")' "$gh_state_dir/issues/2.json" 2>/dev/null || echo "")
case ",$t2_labels," in
    *,id:LOOP1,*) report "T2: minted LOOP1 (promotion.prefix set to LOOP) on the target repo" 0 ;;
    *) report "T2: minted LOOP1 (promotion.prefix set to LOOP) on the target repo -- got: $t2_labels" 1 ;;
esac
case ",$t2_labels," in
    *,origin:consumer-repo,*) report "T2: target issue carries origin:consumer-repo" 0 ;;
    *) report "T2: target issue carries origin:consumer-repo -- got: $t2_labels" 1 ;;
esac

# =============================================================================
# T3 -- create path: candidate:plugin present, --file supplies the
# generalized body; asserts provenance footer + labels + back-link comment.
# =============================================================================
seed_issue 3 "Gate flake on stall detection during xcodebuild build for testing" \
    "# Gate flake on stall detection during xcodebuild build for testing

Repo-specific stack trace and file paths that should NOT survive verbatim
into the generalized card." \
    '["id:FIX7","state:backlog","candidate:plugin","epic:inner-loop-optimization","model:sonnet","requires:macos"]'
counter_at 3

gen_file="$tmp/generalized-fix7.md"
cat > "$gen_file" <<'EOF'
# xcodebuild stall watchdog misses the wedge window

The stall watchdog's polling interval can miss a genuinely wedged
xcodebuild process when CPU sampling lands on a brief spike -- a generic
loop-machinery gap, not specific to any one repo's test suite.
EOF

: > "$gh_state_dir/calls.log"
out=$(cd "$work" && "$promote_card" FIX7 --file "$gen_file" 2>&1); rc=$?
report "T3: create path exits 0" "$rc"
case "$out" in
    *"LOOP2"*) report "T3: mints LOOP2 (next free id) on the target repo" 0 ;;
    *) report "T3: mints LOOP2 (next free id) on the target repo -- got: $out" 1 ;;
esac
report "T3: a new target issue (#4) exists" "$([ -f "$gh_state_dir/issues/4.json" ] && echo 0 || echo 1)"
t3_title=$(jq -r .title "$gh_state_dir/issues/4.json" 2>/dev/null || echo "")
report "T3: target issue title == --file's heading" "$([ "$t3_title" = "xcodebuild stall watchdog misses the wedge window" ] && echo 0 || echo 1)"
t3_body=$(jq -r .body "$gh_state_dir/issues/4.json" 2>/dev/null || echo "")
today=$(date -u +%F)
case "$t3_body" in
    *"Promoted-From: fake/consumer-repo#3 (FIX7) on ${today}"*) report "T3: provenance footer present with repo#num, id, date" 0 ;;
    *) report "T3: provenance footer present with repo#num, id, date -- got: $t3_body" 1 ;;
esac
case "$t3_body" in
    *"stack trace"*) report "T3: generalized body did NOT leak the repo-specific consumer body" 1 ;;
    *) report "T3: generalized body did NOT leak the repo-specific consumer body" 0 ;;
esac
t3_labels=$(jq -r '.labels | join(",")' "$gh_state_dir/issues/4.json" 2>/dev/null || echo "")
case ",$t3_labels," in
    *,origin:consumer-repo,*) report "T3: target issue carries origin:consumer-repo" 0 ;;
    *) report "T3: target issue carries origin:consumer-repo -- got: $t3_labels" 1 ;;
esac

# back-link + terminal state on the consumer issue (#3)
c3_state=$(jq -r .state "$gh_state_dir/issues/3.json")
report "T3: consumer issue #3 closed" "$([ "$c3_state" = "closed" ] && echo 0 || echo 1)"
c3_labels=$(jq -r '.labels | join(",")' "$gh_state_dir/issues/3.json")
case ",$c3_labels," in
    *,state:promoted,*) report "T3: consumer issue carries state:promoted" 0 ;;
    *) report "T3: consumer issue carries state:promoted -- got: $c3_labels" 1 ;;
esac
case ",$c3_labels," in
    *,candidate:plugin,*) report "T3: candidate:plugin label removed from consumer issue" 1 ;;
    *) report "T3: candidate:plugin label removed from consumer issue" 0 ;;
esac
c3_comments=$(jq -r '(.comments // []) | join(" | ")' "$gh_state_dir/issues/3.json")
case "$c3_comments" in
    *"Promoted to fake/plugin-repo#4"*) report "T3: back-link comment posted on the consumer issue" 0 ;;
    *) report "T3: back-link comment posted on the consumer issue -- got: $c3_comments" 1 ;;
esac
# no "also observed in" comment on the newly-CREATED target (that phrasing
# is dedup-path-only -- see T4)
t3_comments=$(jq -r '(.comments // []) | join(" | ")' "$gh_state_dir/issues/4.json")
case "$t3_comments" in
    *"also observed in"*) report "T3: create path does not post the dedup 'also observed in' comment" 1 ;;
    *) report "T3: create path does not post the dedup 'also observed in' comment" 0 ;;
esac

# =============================================================================
# T4 -- dedup path: an existing target issue's title already normalizes to
# the same string as the new promotion's title -> comment + label, no new
# issue created (issue-counter must NOT advance past 4).
# =============================================================================
# Own --file/title, DISTINCT from T3's $gen_file -- reusing T3's exact
# title would make T3's OWN just-created target issue (#4) an equally
# valid title-match ahead of this section's purpose-seeded #5 in gh's
# (glob/numeric) iteration order, testing "dedup found SOMETHING" rather
# than "dedup found the fixture #5 this section actually seeded".
gen_file_t4="$tmp/generalized-fix20.md"
cat > "$gen_file_t4" <<'EOF'
# xcodebuild watchdog false-negative on brief CPU dips

The stall watchdog's CPU-sampling window can read as idle during a brief
scheduler dip on a genuinely wedged process -- a generic loop-machinery
gap, not specific to any one repo's test suite.
EOF

seed_issue 5 "xcodebuild watchdog false-negative on brief CPU dips" \
    "# xcodebuild watchdog false-negative on brief CPU dips

Already promoted once, from a different consumer." \
    '["id:LOOP99","state:backlog","origin:other-consumer"]'
# issue-counter stays at 4 (T3 last created #4) -- #5 above is a
# DIRECT seed (bypassing gh issue create), matching
# tests/check-kanban-recovery.sh's established from-gh-fixture pattern.

seed_issue 6 "Gate flake on a consumer app's stall watchdog during long xcodebuild runs" \
    "# Gate flake on a consumer app's stall watchdog during long xcodebuild runs

A second, independent consumer hitting the identical upstream gap." \
    '["id:FIX20","state:backlog","candidate:plugin","epic:inner-loop-optimization","model:sonnet"]'
counter_at 4

: > "$gh_state_dir/calls.log"
out=$(cd "$work" && "$promote_card" FIX20 --file "$gen_file_t4" 2>&1); rc=$?
report "T4: dedup path exits 0" "$rc"
case "$out" in
    *"dedup"*) report "T4: reports taking the dedup path" 0 ;;
    *) report "T4: reports taking the dedup path -- got: $out" 1 ;;
esac
report "T4: no NEW target issue was created (still no #7)" "$([ ! -e "$gh_state_dir/issues/7.json" ] && echo 0 || echo 1)"
t4_comments=$(jq -r '(.comments // []) | join(" | ")' "$gh_state_dir/issues/5.json")
case "$t4_comments" in
    *"also observed in fake/consumer-repo#6"*) report "T4: 'also observed in' comment posted on the existing target issue" 0 ;;
    *) report "T4: 'also observed in' comment posted on the existing target issue -- got: $t4_comments" 1 ;;
esac
t4_labels=$(jq -r '.labels | join(",")' "$gh_state_dir/issues/5.json")
case ",$t4_labels," in
    *,origin:consumer-repo,*) report "T4: origin:consumer-repo label added to the existing target issue" 0 ;;
    *) report "T4: origin:consumer-repo label added to the existing target issue -- got: $t4_labels" 1 ;;
esac
# the PRE-EXISTING origin:other-consumer label must survive (additive, not overwritten)
case ",$t4_labels," in
    *,origin:other-consumer,*) report "T4: pre-existing origin:other-consumer label preserved (additive)" 0 ;;
    *) report "T4: pre-existing origin:other-consumer label preserved (additive) -- got: $t4_labels" 1 ;;
esac
c6_state=$(jq -r .state "$gh_state_dir/issues/6.json")
report "T4: consumer issue #6 closed" "$([ "$c6_state" = "closed" ] && echo 0 || echo 1)"
c6_comments=$(jq -r '(.comments // []) | join(" | ")' "$gh_state_dir/issues/6.json")
case "$c6_comments" in
    *"Promoted to fake/plugin-repo#5"*) report "T4: back-link comment on consumer names the EXISTING target issue" 0 ;;
    *) report "T4: back-link comment on consumer names the EXISTING target issue -- got: $c6_comments" 1 ;;
esac

# =============================================================================
# T5 -- --to overrides devloop_config promotion.repo
# =============================================================================
seed_issue 8 "Some other unrelated candidate card for the --to override test" \
    "# Some other unrelated candidate card for the --to override test

Body." \
    '["id:FIX30","state:backlog","candidate:plugin","epic:tooling","model:sonnet"]'
counter_at 8

: > "$gh_state_dir/calls.log"
cd "$work" && "$promote_card" FIX30 --to fake/other-plugin-repo >/dev/null 2>&1
rc=$?
report "T5: --to path exits 0" "$rc"
if grep -qE '^issue create .*fake/other-plugin-repo' "$gh_state_dir/calls.log" 2>/dev/null || grep -q -- '-R fake/other-plugin-repo' "$gh_state_dir/calls.log" 2>/dev/null; then
    report "T5: --to fake/other-plugin-repo was actually used (not the configured promotion.repo)" 0
else
    report "T5: --to fake/other-plugin-repo was actually used (not the configured promotion.repo) -- calls.log had no fake/other-plugin-repo reference" 1
fi

# =============================================================================
# T6 -- SAME-repo promotion must NOT self-match (LOOP15 E2E run-9 catch):
# target repo == consumer repo, verbatim-copy fallback (promoted title ==
# the source issue's own title -- the maximally self-matchy shape). Pre-fix,
# _pc_dedup_search "found" the source card itself and the create path was
# unreachable; post-fix the source issue number is excluded and a NEW card
# is created with provenance.
# =============================================================================
seed_issue 30 "Same-repo self-promotion candidate" \
    "# Same-repo self-promotion candidate

Generic loop-machinery gap filed in the plugin repo itself (consumer #0)." \
    '["id:FIX30","state:backlog","epic:testing","model:sonnet","candidate:plugin"]'
counter_at 30

out6=$( (cd "$work" && "$promote_card" FIX30 --to "fake/consumer-repo" 2>&1) )
rc6=$?
report "T6: same-repo promotion exits 0" "$([ "$rc6" -eq 0 ] && echo 0 || echo 1)"
case "$out6" in
    *"already covers this"*) report "T6: same-repo promotion takes the CREATE path (no self-match dedup)" 1 ;;
    *) report "T6: same-repo promotion takes the CREATE path (no self-match dedup)" 0 ;;
esac
new6=$(ls "$gh_state_dir/issues" | sort -n | tail -1)
if [ -f "$gh_state_dir/issues/$new6" ] && grep -q "Promoted-From: fake/consumer-repo#30" "$gh_state_dir/issues/$new6"; then
    report "T6: created card carries Promoted-From provenance for the source issue" 0
else
    report "T6: created card carries Promoted-From provenance for the source issue: $(cat "$gh_state_dir/issues/$new6" 2>/dev/null | head -c 200)" 1
fi

# =============================================================================
# T7 -- LOOP211: a capped dedup read is a partial read (rc 3), and promote-card accepts it. The target
# list runs past one page (ISSUES_REST_MAXPAGES=1 over 121 target issues), so the dedup search gets rc 3
# with the rows it read. A match on page 1 still takes the dedup path (rc 0) and no duplicate is created.
# The fake lists issues in filename (lexicographic) order, so #1000 sorts
# near the front (after the early single-digit issues) and the fillers 1001..1119 push the list past one
# page; the consumer #5000 sorts after the cap, so only the target's #1000 can match.
# =============================================================================
seed_issue 1000 "Cap dedup target" "Already filed in the plugin repo." '["state:backlog"]'
for i in $(seq 1001 1119); do
    seed_issue "$i" "Unrelated filler $i" "Filler card number $i." '[]'
done
seed_issue 5000 "Cap dedup target" "Consumer body for the cap case." '["id:FIX50","state:backlog","epic:testing","model:sonnet","candidate:plugin"]'
out7=$( (cd "$work" && ISSUES_REST_MAXPAGES=1 "$promote_card" FIX50 2>&1) )
rc7=$?
report "T7: a capped dedup read (rc 3, partial) is accepted: promote-card exits 0 (rc $rc7)" "$([ "$rc7" -eq 0 ] && echo 0 || echo 1)"
case "$out7" in
    *"dedup: fake/plugin-repo#1000 already covers this"*) report "T7: the match on the first page takes the dedup path" 0 ;;
    *) report "T7: the match on the first page takes the dedup path -- got: $out7" 1 ;;
esac
case "$out7" in
    *"failed (gh error or unreachable)"*) report "T7: a partial read is not treated as a failed dedup search" 1 ;;
    *) report "T7: a partial read is not treated as a failed dedup search" 0 ;;
esac
state7=$(jq -r .state "$gh_state_dir/issues/5000.json")
report "T7: the consumer #5000 is closed by the dedup path (state $state7)" "$([ "$state7" = "closed" ] && echo 0 || echo 1)"

# =============================================================================
# T8 -- no promotion.prefix: the plugin default (FIX) is minted; a malformed prefix is refused before any write
# =============================================================================
work8=$(make_kanban_repo consumer8)
printf '{"kanban":{"source":"issues"},"cardPrefixes":["ZZ"],"promotion":{"repo":"fake/plugin-repo"}}' > "$work8/.claude/maxine-agents.json"
seed_issue 7000 "Prefix default probe" "# Prefix default probe

A generic gap." '["id:FIX70","state:backlog","candidate:plugin","epic:testing","model:sonnet"]'
counter_at 7000
gen_file_t8="$tmp/gen-t8.md"
printf "%s\n" "# A distinct generalized prefix probe" "" "Generic." > "$gen_file_t8"
out8=$(cd "$work8" && "$promote_card" FIX70 --file "$gen_file_t8" 2>&1); rc8=$?
report "T8a: promotion with no promotion.prefix succeeds (rc $rc8)" "$([ "$rc8" -eq 0 ] && echo 0 || echo 1)"
case "$out8" in
    *"staged FIX71 "*) report "T8a: minted a FIX id from the plugin default" 0 ;;
    *) report "T8a: minted a FIX id from the plugin default -- got: $out8" 1 ;;
esac
for bad_prefix in 'A/../x' 't.t' 'loop' 'Tt' 'Éx'; do
    printf '{"kanban":{"source":"issues"},"cardPrefixes":["ZZ"],"promotion":{"repo":"fake/plugin-repo","prefix":"%s"}}' "$bad_prefix" > "$work8/.claude/maxine-agents.json"
    seed_issue 7001 "Bad prefix probe" "# Bad prefix probe

A generic gap." '["id:FIX71","state:backlog","candidate:plugin","epic:testing","model:sonnet"]'
    : > "$gh_state_dir/calls.log"
    outb=$(cd "$work8" && LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 "$promote_card" FIX71 --file "$gen_file_t8" 2>&1); rcb=$?
    report "T8b: prefix '$bad_prefix' is refused (rc $rcb)" "$([ "$rcb" -ne 0 ] && echo 0 || echo 1)"
    case "$outb" in
        *promotion.prefix*) report "T8b: the refusal names promotion.prefix" 0 ;;
        *) report "T8b: the refusal names promotion.prefix -- got: $outb" 1 ;;
    esac
    if grep -qE '^(issue (create|comment|edit|close)|label create)|-X (POST|PATCH|DELETE)|git/refs' "$gh_state_dir/calls.log" 2>/dev/null; then
        report "T8b: prefix '$bad_prefix' made a gh write call" 1
    else
        report "T8b: prefix '$bad_prefix' made no gh write or file-card call" 0
    fi
done

# =============================================================================
# T9 -- a repo that has not opted in: file-card.sh's refusal (exit 3) is promote-card's exit 3, not the generic failure
# =============================================================================
work9=$(make_kanban_repo optout)
git -C "$work9" rm -q --cached .claude/maxine-agents.json
rm -f "$work9/.claude/maxine-agents.json"
seed_issue 7100 "Opt-out probe" "# Opt-out probe

A generic gap." '["id:FIX90","state:backlog","candidate:plugin","epic:testing","model:sonnet"]'
counter_at 7100
gen_file_t9="$tmp/gen-t9.md"
printf "%s\n" "# A distinct opt-out probe" "" "Generic." > "$gen_file_t9"
out9=$(cd "$work9" && "$promote_card" FIX90 --to fake/plugin-repo --file "$gen_file_t9" 2>&1); rc9=$?
report "T9: an un-opted repo exits 3 (rc $rc9)" "$([ "$rc9" -eq 3 ] && echo 0 || echo 1)"
case "$out9" in
    *"has not opted in"*) report "T9: the opt-in line is shown" 0 ;;
    *) report "T9: the opt-in line is shown -- got: $out9" 1 ;;
esac
case "$out9" in
    *"failed to file the promoted card"*) report "T9: the generic failure line is not shown" 1 ;;
    *) report "T9: the generic failure line is not shown" 0 ;;
esac

# =============================================================================
# T10 -- an un-opted repo exits 3 before any gh call, on the dedup-match path and the create path
# =============================================================================
seed_issue 7300 "Opt-out match probe" "# Opt-out match probe

A generic gap." '["id:FIX100","state:backlog","candidate:plugin","epic:testing","model:sonnet"]'
seed_issue 7301 "A distinct opt-out match target" "# A distinct opt-out match target

Already on the plugin repo." '["id:LOOP98","state:backlog"]'
counter_at 7301
gen_file_t10="$tmp/gen-t10.md"
printf "%s\n" "# A distinct opt-out match target" "" "Generic." > "$gen_file_t10"
gen_file_t10b="$tmp/gen-t10b.md"
printf "%s\n" "# A brand new opt-out create probe" "" "Generic." > "$gen_file_t10b"
for t10 in match create; do
    if [ "$t10" = match ]; then t10_file="$gen_file_t10"; else t10_file="$gen_file_t10b"; fi
    : > "$gh_state_dir/calls.log"
    out10=$(cd "$work9" && "$promote_card" FIX100 --to fake/plugin-repo --file "$t10_file" 2>&1); rc10=$?
    report "T10 $t10: an un-opted repo exits 3 (rc $rc10)" "$([ "$rc10" -eq 3 ] && echo 0 || echo 1)"
    case "$out10" in
        *"has not opted in"*) report "T10 $t10: the opt-in line is shown" 0 ;;
        *) report "T10 $t10: the opt-in line is shown -- got: $out10" 1 ;;
    esac
    if grep -qE '^(issue (create|comment|edit|close)|label create)|-X (POST|PATCH|DELETE)|git/refs' "$gh_state_dir/calls.log" 2>/dev/null; then
        report "T10 $t10: made a gh write call" 1
    else
        report "T10 $t10: made no gh write call" 0
    fi
done
t10_state=$(jq -r .state "$gh_state_dir/issues/7300.json")
report "T10: the consumer issue stays open (state $t10_state)" "$([ "$t10_state" = "open" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-promote-card: ok (all checks passed)"
    exit 0
fi
echo "check-promote-card: $fail check(s) FAILED" >&2
exit 1
