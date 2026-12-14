#!/bin/bash
# tests/check-harvest-review-comments.sh -- selftest for
# plugins/maxine-agents/scripts/harvest-review-comments.sh (AI-team T3) +
# file-card.sh's new --origin flag, over the fake-gh shim.
#
#   - harvest: merged PRs' review comments + non-empty review bodies land
#     as JSONL records with normalized forms; a re-harvest of the same
#     window appends NOTHING (idempotent); a semantically-identical
#     comment on a LATER PR is tagged repeat:true.
#   - no-gh -> skip-with-notice, exit 0. Unresolvable repo -> skip.
#   - coverage guard: default log path in an un-gitignored repo -> skip
#     with the /maxine-agents:init pointer; REVIEW_FEEDBACK_LOG bypasses.
#   - file-card --origin (issues mode, fake gh): the filed Issue carries
#     origin:<slug>; the card_filed telemetry event carries origin=.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
harvest="$plugin_root/scripts/harvest-review-comments.sh"
filecard="$plugin_root/scripts/file-card.sh"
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


tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-harvest-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null

work="$tmp/work"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Harvest Test"
mkdir -p "$work/.claude"
printf '{"enabled":true,"kanban":{"source":"issues","repo":"fake/fake"}}' > "$work/.claude/maxine-agents.json"
: > "$work/.keep"
git -C "$work" add .keep && git -C "$work" commit -q -m init

# LOOP210: the merged-PR list is REST (repos/<o>/<r>/pulls?state=closed): 7 and 9 merged inside the window,
# 3 merged before it, 5 closed unmerged. `gh pr list` (GraphQL) is refused in a cloud session.
cat > "$gh_state/pulls.json" <<'EOF'
[{"number":9,"title":"nine","state":"closed","merged_at":"2026-08-12T10:00:00Z","updated_at":"2026-08-12T10:00:00Z","user":{"login":"x"},"head":{"ref":"n9","sha":"a"},"base":{"ref":"main","sha":"b"}},
 {"number":7,"title":"seven","state":"closed","merged_at":"2026-08-10T10:00:00Z","updated_at":"2026-08-10T10:00:00Z","user":{"login":"x"},"head":{"ref":"n7","sha":"a"},"base":{"ref":"main","sha":"b"}},
 {"number":5,"title":"five","state":"closed","merged_at":null,"updated_at":"2026-08-09T10:00:00Z","user":{"login":"x"},"head":{"ref":"n5","sha":"a"},"base":{"ref":"main","sha":"b"}},
 {"number":3,"title":"three","state":"closed","merged_at":"2026-07-01T10:00:00Z","updated_at":"2026-07-01T10:00:00Z","user":{"login":"x"},"head":{"ref":"n3","sha":"a"},"base":{"ref":"main","sha":"b"}}]
EOF
printf '[]' > "$gh_state/pr-5-comments.json"; printf '[]' > "$gh_state/pr-3-comments.json"
cat > "$gh_state/pr-7-comments.json" <<'EOF'
[{"user":{"login":"alice"},"path":"src/a.swift","line":12,"body":"Please check for nil before force-unwrapping here."},
 {"user":{"login":"bob"},"path":"src/b.swift","line":3,"body":"Rename this to match the convention."}]
EOF
printf '[{"user":{"login":"alice"},"body":"Overall solid, one nil-safety concern."}]' > "$gh_state/pr-7-reviews.json"
cat > "$gh_state/pr-9-comments.json" <<'EOF'
[{"user":{"login":"carol"},"path":"src/c.swift","line":8,"body":"please CHECK for nil, before force-unwrapping here!!"}]
EOF
printf '[]' > "$gh_state/pr-9-reviews.json"

log="$tmp/feedback.jsonl"
run_harvest() {
    (cd "$work" && REVIEW_FEEDBACK_LOG="$log" FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
        "$harvest" --since 2026-08-01T00:00:00Z 2>&1)
}

# =============================================================================
# 1. Harvest: records, normalization, cross-PR repeat detection.
# =============================================================================
out=$(run_harvest); rc=$?
check_rc "harvest exits 0" 0 "$rc"
check_contains "harvest reports the new count" "4 new record(s)" "$out"
check_contains "harvest reports the repeat count" "1 repeat(s)" "$out"
content=$(cat "$log" 2>/dev/null)
check_contains "inline comment recorded with author+path" '"author":"alice","path":"src/a.swift"' "$content"
check_contains "review BODY recorded too" "Overall solid" "$content"
repeat_line=$(grep '"pr":9' "$log")
check_contains "the later PR's same-normal comment is repeat:true" '"repeat":true' "$repeat_line"
first_line=$(grep '"pr":7' "$log" | head -1)
check_contains "the first occurrence is repeat:false" '"repeat":false' "$first_line"

# LOOP210: the read was REST (explicit page, closed PRs, no GraphQL), and only the merged-in-window PRs were taken
calls=$(cat "$gh_state/calls.log")
case "$calls" in *"api repos/fake/fake/pulls?state=closed&per_page=100&sort=updated&direction=desc&page=1 "*) report "harvest reads repos/fake/fake/pulls?state=closed (REST, newest-updated first, page 1)" 0 ;; *) report "harvest: no REST pulls read (calls: $(printf '%s' "$calls" | tr '\n' '|' | cut -c1-300))" 1 ;; esac
case "$calls" in *"pr list"*|*"pr view"*|*"--paginate"*|*search/*) report "harvest made a gh pr / --paginate / search call" 1 ;; *) report "harvest made no gh pr call, no --paginate and no search call" 0 ;; esac
case "$calls" in *"pulls/5/comments"*|*"pulls/3/comments"*) report "harvest read comments of a PR that was not merged in the window" 1 ;; *) report "harvest skips the unmerged PR and the one merged before the window" 0 ;; esac

# a failed pulls read ends the harvest quietly (exit 0), saying why -- it is not "0 merged PRs"
: > "$gh_state/pulls-fail"
rm -f "$log"
out=$(run_harvest); rc=$?
check_rc "a failed REST read: exit 0 (never fails the session)" 0 "$rc"
check_contains "a failed REST read: the skip names the read" "could not read the merged PRs" "$out"
[ ! -s "$log" ] && report "a failed REST read: nothing written" 0 || report "a failed REST read wrote the log" 1
rm -f "$gh_state/pulls-fail"
out=$(run_harvest); rc=$?
check_contains "after the read recovers the same window is harvested" "4 new record(s)" "$out"

# =============================================================================
# 2. Idempotent re-run: nothing appended.
# =============================================================================
before=$(grep -c . "$log")
out=$(run_harvest)
after=$(grep -c . "$log")
[ "$before" = "$after" ] && report "re-harvest of the same window appends nothing" 0 \
    || report "re-harvest appended ($before -> $after)" 1
check_contains "re-harvest reports 0 new" "0 new record(s)" "$out"

# =============================================================================
# 3. Degrades.
# =============================================================================
out=$(cd "$work" && REVIEW_FEEDBACK_LOG="$log" PATH="$MAXINE_AGENTS_PATH_SANS_GH" "$harvest" 2>&1); rc=$?
check_rc "no gh: exit 0" 0 "$rc"
check_contains "no gh: skip names the reason" "gh absent" "$out"

out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$harvest" 2>&1); rc=$?
check_rc "unignored default log path: exit 0" 0 "$rc"
check_contains "unignored default path: skip points at /maxine-agents:init" "not gitignored" "$out"
[ ! -e "$work/.claude/.review-feedback.jsonl" ] \
    && report "unignored default path: nothing written (LOOP25 class)" 0 \
    || report "must not write an unignored default path" 1

# =============================================================================
# 4. file-card --origin (issues mode, fake gh).
# =============================================================================
cat > "$tmp/card.md" <<'EOF'
---
epic: test
depends_on: []
gate: ""
requires: []
model: haiku
kind: chore
---

# ORIG1 -- origin-flag fixture

## Acceptance criteria
- [ ] filed
EOF
tlog="$tmp/telemetry.jsonl"
out=$(cd "$work" && LOOP_TELEMETRY_LOG="$tlog" KANBAN_ISSUES_REPO="fake/fake" CLAIM_GH_REPO="fake/fake" \
    FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" \
    "$filecard" --id ORIG1 --file "$tmp/card.md" --source issues --origin pre-pr-review 2>&1); rc=$?
check_rc "file-card --origin exits 0" 0 "$rc"
labels=$(grep -l '"id:ORIG1"' "$gh_state"/issues/*.json 2>/dev/null | head -1)
if [ -n "$labels" ] && grep -q '"origin:pre-pr-review"' "$labels"; then
    report "the filed Issue carries the origin:<slug> label" 0
else
    report "expected origin:pre-pr-review on the Issue (file: ${labels:-none}; $(cat "${labels:-/dev/null}" 2>/dev/null))" 1
fi
check_contains "card_filed telemetry carries the origin" '"origin":"pre-pr-review"' "$(cat "$tlog" 2>/dev/null)"
(cd "$work" && "$filecard" --id ORIG2 --file "$tmp/card.md" --origin 'bad slug' --source issues) >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "an invalid --origin slug is refused" 0 \
    || report "invalid origin slug must be refused" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-harvest-review-comments: ok (all checks passed)"
    exit 0
fi
echo "check-harvest-review-comments: $fail check(s) failed" >&2
exit 1
