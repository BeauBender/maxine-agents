#!/bin/bash
# tests/check-receipt.sh -- selftest for plugins/maxine-agents/scripts/receipt.sh
# (the evidence receipt, FSD audit rubric rows 7, 8, 10).
#
#   build: a receipt JSON lands under RECEIPT_DIR (and .md beside it) and
#     carries the task, the tier verdict, the tests-green stamp state, the
#     test_run pass/fail counts for the head, the review-catch findings,
#     the model-spend cost and escalation count, the sample decision, an
#     honest "unknown" branch-protection field and rollback verified=false;
#     --md renders a table; --check k=v lands in the checks cell; an
#     approver of human-required is recorded above the cap; on a repo
#     where .claude/.receipts/ is NOT gitignored nothing is written and
#     the markdown is printed with a notice (the LOOP25 tree-dirtying
#     class).
#   sample: deterministic (same inputs, same answer); rate 100 always
#     samples, rate 0 never; the rate comes from risk.sampleRate.<T>.
#   file-sample: files SAMPLE-<card> gated manual:<owner> (files mode),
#     idempotent on re-run; owner falls back to pullMode.owner.
#   attach: skipped silently without gh; with the fake gh a `pr comment`
#     call is recorded with the receipt's markdown.
#   digest: lists receipts since the cutoff and counts auto/human/sampled.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
rcpt="$plugin_root/scripts/receipt.sh"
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
PATH="$MAXINE_AGENTS_PATH_SANS_GH"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-receipt-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# the machine token lives under HOME: keep it (and its first mint) inside this scratch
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
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}
jfield() { printf '%s' "$2" | sed -n 's/.*"'"$1"'":"\([^"]*\)".*/\1/p' | head -1; }
jnum() { printf '%s' "$2" | sed -n 's/.*"'"$1"'":\([0-9][0-9]*\).*/\1/p' | head -1; }

[ -x "$rcpt" ] || report "receipt.sh is executable" 1

# ---------------------------------------------------------------------------
# Fixture: origin + a work repo (files-mode kanban), one L branch, one H
# branch, and seeded telemetry streams for card FIX7.
# ---------------------------------------------------------------------------
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Receipt Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/src" "$work/kanban/backlog" "$work/.github/workflows"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
printf 'a\n' > "$work/src/a.txt"
cat > "$work/kanban/backlog/FIX7-x.md" <<'EOF'
---
id: FIX7
---
# FIX7 -- the receipt's own card
EOF
git -C "$work" add -A && git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main
git -C "$work" checkout -q -b lane-l
printf 'b\n' >> "$work/src/a.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane l"
l_sha=$(git -C "$work" rev-parse HEAD)
git -C "$work" checkout -q main
git -C "$work" checkout -q -b lane-h
printf 'name: ci\n' > "$work/.github/workflows/ci.yml"
git -C "$work" add -A && git -C "$work" commit -q -m "lane h"
h_sha=$(git -C "$work" rev-parse HEAD)
git -C "$work" checkout -q main

export RECEIPT_DIR="$tmp/receipts"
export MODEL_SPEND_LOG="$tmp/spend.jsonl" REVIEW_CATCH_LOG="$tmp/catch.jsonl" LOOP_TELEMETRY_LOG="$tmp/loop.jsonl" ESCALATIONS_LOG="$tmp/esc.jsonl"
printf '{"ts":"2026-09-27T00:00:00Z","card":"FIX7","model":"sonnet","tokens":1200,"tool_uses":30,"duration_ms":50000,"outcome":"merged","retries":0}\n' > "$MODEL_SPEND_LOG"
printf '{"ts":"2026-09-27T00:01:00Z","card":"FIX7","model":"sonnet","tokens":300,"tool_uses":5,"duration_ms":10000,"outcome":"reworked","retries":1}\n' >> "$MODEL_SPEND_LOG"
printf '{"ts":"2026-09-27T00:02:00Z","card":"FIX7","impl_model":"sonnet","tier":"standard","catch_type":"rework","severity":"minor","rounds":1,"description":"x","root_cause":"y","would_have_prevented":"better-brief"}\n' > "$REVIEW_CATCH_LOG"
printf '{"ts":"2026-09-27T00:03:00Z","event":"test_run","suite":"tests/run-all.sh","duration_s":12,"outcome":"pass","sha":"%s"}\n' "$l_sha" > "$LOOP_TELEMETRY_LOG"
printf '{"ts":"2026-09-27T00:04:00Z","event":"test_run","suite":"tests/run-all.sh","duration_s":11,"outcome":"fail","sha":"%s"}\n' "$l_sha" >> "$LOOP_TELEMETRY_LOG"
printf '{"ts":"2026-09-27T00:05:00Z","card":"FIX7","model":"sonnet","wip_branch":"lane-l","reason":"thrash"}\n' > "$ESCALATIONS_LOG"
mkdir -p "$work/.claude/.pr-checks"
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"2026-09-27T00:03:00Z","branch":"lane-l"}\n' "$l_sha" > "$work/.claude/.pr-checks/branch-lane-l-tests-green.json"

run() { (cd "$work" && KANBAN_SOURCE=files "$rcpt" "$@" 2>&1); }

# 1. build (L branch): the JSON lands and carries every section
out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --check "gate=pass"); rc=$?
report "build exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "build prints the receipt path" "$RECEIPT_DIR/FIX7-$(printf '%s' "$l_sha" | cut -c1-7).json" "$out"
j=$(cat "$out" 2>/dev/null)
[ -n "$j" ] && report "the receipt JSON exists" 0 || report "the receipt JSON is missing at $out" 1
[ -f "${out%.json}.md" ] && report "the markdown rendering lands beside it" 0 || report "expected ${out%.json}.md" 1
report "task: card recorded" "$([ "$(jfield card "$j")" = "FIX7" ] && echo 0 || echo 1)"
check_contains "task: title read from the card" "the receipt's own card" "$(jfield title "$j")"
report "task: pr recorded" "$([ "$(jnum pr "$j")" = "42" ] && echo 0 || echo 1)"
report "versions: head sha recorded" "$([ "$(jfield head_sha "$j")" = "$l_sha" ] && echo 0 || echo 1)"
report "versions: plugin version recorded (non-empty)" "$([ -n "$(jfield plugin_version "$j")" ] && [ "$(jfield plugin_version "$j")" != "-" ] && echo 0 || echo 1)"
report "actors: author is the implementer model from model-spend" "$([ "$(jfield author "$j")" = "sonnet" ] && echo 0 || echo 1)"
check_contains "actors: reviewers derived from review-catches" "orchestrator(standard)" "$(jfield reviewers "$j")"
check_contains "actors: approver is the agent session under the cap" "agent:" "$(jfield approver "$j")"
report "assets: tier L for a source-only change" "$([ "$(jfield tier "$j")" = "L" ] && echo 0 || echo 1)"
report "assets: files counted" "$([ "$(jnum files "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "assets: changed paths listed" "src/a.txt" "$(jfield changed "$j")"
report "checks: stamp matches head" "$([ "$(jfield stamp "$j")" = "matches head" ] && echo 0 || echo 1)"
report "checks: test_run pass count for head" "$([ "$(jnum test_pass "$j")" = "1" ] && echo 0 || echo 1)"
report "checks: test_run fail count for head" "$([ "$(jnum test_fail "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "checks: --check k=v recorded" "gate=pass" "$(jfield checks_extra "$j")"
report "findings: review-catch rows counted" "$([ "$(jnum findings "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "findings: summarised as type/severity/rounds" "rework/minor/r1" "$(jfield findings_summary "$j")"
report "cost: tokens summed across spend rows" "$([ "$(jnum tokens "$j")" = "1500" ] && echo 0 || echo 1)"
report "cost: tool uses summed" "$([ "$(jnum tool_uses "$j")" = "35" ] && echo 0 || echo 1)"
report "cost: escalations counted" "$([ "$(jnum escalations "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "approvals: branch protection is honestly unknown" "unknown" "$(jfield branch_protection "$j")"
report "rollback: verified=false, never claimed" "$([ "$(jfield rollback_verified "$j")" = "false" ] && echo 0 || echo 1)"
case "$(printf '%s' "$j" | grep -oE '"sampled":(true|false)')" in '"sampled":true'|'"sampled":false') report "approvals: sampled is a bare boolean" 0 ;; *) report "approvals: sampled must be a bare true|false" 1 ;; esac

# 2. --md renders the table
out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --md)
check_contains "--md renders the receipt heading" "## Evidence receipt -- FIX7" "$out"
check_contains "--md renders the checks cell" "tests-green stamp: matches head" "$out"
check_contains "--md renders the cost cell" "1500 tokens" "$out"

# 2b. LOOP128: a review stamp for the head drives the Checks row.
rsx="$plugin_root/scripts/review-stamp.sh"
printf '## review-correctness -- FIX7 @ %s\nVerdict: ACCEPT-WITH-FINDINGS\n### Blockers\n### Important\n- I1 thing -- a:1 -- Proof: x -- Fix: y\n### Notes (max 5)\n- N1 nit\n' "$(printf '%s' "$l_sha" | cut -c1-7)" > "$tmp/rv.md"
(cd "$work" && "$rsx" write --head "$l_sha" --base main --card FIX7 --pass correctness="$tmp/rv.md" --accepted "correctness:I1: tracked") >/dev/null 2>&1
out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --check "review=free-text" --md)
check_contains "review stamp: Checks row quotes the stamp" "review stamp: correctness=ACCEPT-WITH-FINDINGS, blockers_open 0, important_open 0, accepted 1" "$out"
check_contains "review stamp: --check still accepted alongside" "review=free-text" "$out"
rm -f "$work/.claude/.pr-checks/review-$l_sha.json"

# 3. build (H branch): approver human-required, stamp missing for that head
out=$(run build FIX7 --pr 43 --branch lane-h --head "$h_sha")
j=$(cat "$out")
report "H change: tier H recorded" "$([ "$(jfield tier "$j")" = "H" ] && echo 0 || echo 1)"
report "H change: merge=human recorded" "$([ "$(jfield merge "$j")" = "human" ] && echo 0 || echo 1)"
report "H change: approver is human-required" "$([ "$(jfield approver "$j")" = "human-required" ] && echo 0 || echo 1)"
case "$(jfield stamp "$j")" in
    missing|stale*) report "H change: stamp reported missing/stale for an unstamped head" 0 ;;
    *) report "H change: stamp must read missing or stale for an unstamped head (got '$(jfield stamp "$j")')" 1 ;;
esac
report "H change: --approver override respected" "$([ "$(jfield approver "$(cat "$(run build FIX7 --pr 43 --branch lane-h --head "$h_sha" --approver human:alice)")")" = "human:alice" ] && echo 0 || echo 1)"

# 4. not gitignored -> nothing persisted, markdown printed with a notice
out=$(cd "$work" && env -u RECEIPT_DIR KANBAN_SOURCE=files "$rcpt" build FIX7 --pr 1 --branch lane-l --head "$l_sha" 2>&1); rc=$?
report "un-inited repo: build still exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "un-inited repo: notice names the gitignore gap" "not gitignored" "$out"
check_contains "un-inited repo: the markdown is still printed" "## Evidence receipt" "$out"
[ ! -d "$work/.claude/.receipts" ] && report "un-inited repo: nothing written under .claude/.receipts" 0 \
    || report "un-inited repo: must not dirty the tree" 1
printf '.claude/.receipts/\n' > "$work/.gitignore"
out=$(cd "$work" && env -u RECEIPT_DIR KANBAN_SOURCE=files "$rcpt" build FIX7 --pr 1 --branch lane-l --head "$l_sha" 2>&1)
[ -f "$work/.claude/.receipts/FIX7-$(printf '%s' "$l_sha" | cut -c1-7).json" ] \
    && report "gitignored repo: receipt persisted under .claude/.receipts" 0 \
    || report "gitignored repo: expected the receipt under .claude/.receipts (out=$out)" 1
rm -rf "${work:?}/.claude/.receipts" "${work:?}/.gitignore"

# 5. sample: deterministic, rate-driven
a=$(run sample FIX7 --head "$l_sha" --tier L); ra=$?
b=$(run sample FIX7 --head "$l_sha" --tier L); rb=$?
[ "$ra" = "$rb" ] && [ "$a" = "$b" ] && report "sample is deterministic for the same inputs" 0 || report "sample must be deterministic ($a / $b)" 1
(cd "$work" && MAXINE_AGENTS_RISK_SAMPLERATE_L=100 "$rcpt" sample FIX7 --head "$l_sha" --tier L >/dev/null 2>&1); report "rate 100 always samples (rc 0)" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"
(cd "$work" && MAXINE_AGENTS_RISK_SAMPLERATE_L=0 "$rcpt" sample FIX7 --head "$l_sha" --tier L >/dev/null 2>&1); report "rate 0 never samples (rc 1)" "$([ "$?" -eq 1 ] && echo 0 || echo 1)"
out=$(cd "$work" && MAXINE_AGENTS_RISK_SAMPLERATE_M=100 "$rcpt" sample FIX7 --head "$l_sha" --tier M 2>&1)
check_contains "sample reports tier, decision, rate and roll" "tier=M sampled=true (rate 100%" "$out"
out=$(run sample FIX7 --head "$h_sha" --tier H 2>&1); rc=$?
report "H is never sampled (already human-gated; default rate 0)" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

# 6. file-sample: an owner-gated card, idempotent, owner fallback
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_PULLMODE_OWNER=alice "$rcpt" file-sample FIX7 42 2>&1); rc=$?
report "file-sample exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "file-sample reports the owner gate (pullMode.owner fallback)" "gated manual:alice" "$out"
card=$(ls "$work"/kanban/backlog/SAMPLE-FIX7*.md 2>/dev/null | head -1)
[ -n "$card" ] && report "SAMPLE-FIX7 landed in backlog (files mode)" 0 || report "expected kanban/backlog/SAMPLE-FIX7*.md" 1
check_contains "the card is gated manual:<owner>" 'gate: "manual:alice"' "$(cat "$card" 2>/dev/null)"
check_contains "the card names the PR" "PR #42" "$(cat "$card" 2>/dev/null)"
check_contains "the card asks for a decision, not a code read" "DECISION, not a code read" "$(cat "$card" 2>/dev/null)"
n_before=$(ls "$work"/kanban/backlog/SAMPLE-FIX7*.md 2>/dev/null | wc -l | tr -d ' ')
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_PULLMODE_OWNER=alice "$rcpt" file-sample FIX7 42 2>&1)
n_after=$(ls "$work"/kanban/backlog/SAMPLE-FIX7*.md 2>/dev/null | wc -l | tr -d ' ')
[ "$n_before" = "$n_after" ] && report "re-filing the same sample is a no-op (slug-id mode)" 0 || report "file-sample must be idempotent" 1
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_RISK_SAMPLEOWNER=bob "$rcpt" file-sample FIX8 44 2>&1)
check_contains "risk.sampleOwner wins over pullMode.owner" "gated manual:bob" "$out"

# 7. attach: silent skip without gh; a pr comment with the fake gh
out=$(run attach FIX7 42); rc=$?
[ "$rc" -eq 0 ] && report "attach without gh exits 0" 0 || report "attach must not fail without gh" 1
check_contains "attach without gh says skipped" "skipped (gh absent)" "$out"
gh_bin="$tmp/gh-bin"; gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$rcpt" attach FIX7 42 2>&1); rc=$?
report "attach with gh exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q '^pr comment 42 --body-file ' "$gh_state/calls.log" 2>/dev/null \
    && report "attach posts the receipt markdown as a PR comment" 0 \
    || report "expected a 'pr comment 42 --body-file' call (calls: $(cat "$gh_state/calls.log" 2>/dev/null))" 1
check_contains "attach reports the PR" "attached to PR #42" "$out"

# 7b. #211: on a fork gh's default repo is the PARENT, so attach pins
# -R <origin slug> (the CODE repo). A failure names the repo it tried and
# gh's first stderr line instead of a bare "(offline?)". An origin that names
# no remote repo (a local path) keeps today's unpinned call.
git -C "$work" remote set-url origin "https://github.com/fork-owner/proj.git"
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$rcpt" attach FIX7 41 2>&1); rc=$?
report "attach on a fork exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q '^pr comment 41 -R fork-owner/proj --body-file ' "$gh_state/calls.log" 2>/dev/null \
    && report "attach pins -R fork-owner/proj (origin slug)" 0 \
    || report "expected 'pr comment 41 -R fork-owner/proj --body-file' (calls: $(cat "$gh_state/calls.log" 2>/dev/null))" 1
check_contains "attach on a fork reports the PR" "attached to PR #41" "$out"
gh_failbin="$tmp/gh-failbin"; mkdir -p "$gh_failbin"
cat > "$gh_failbin/gh" <<'GHEOF'
#!/bin/sh
echo "$*" >> "$FAKE_GH_LOG"
echo "GraphQL: Could not resolve to a PullRequest with the number of 41. (repository.pullRequest)" >&2
echo "second line of noise" >&2
exit 1
GHEOF
chmod +x "$gh_failbin/gh"
out=$(cd "$work" && FAKE_GH_LOG="$tmp/gh-fail.log" PATH="$gh_failbin:$PATH" "$rcpt" attach FIX7 41 2>&1); rc=$?
report "a failed attach still exits 0 (best-effort)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "failure names the PR and the repo it tried" "attach to PR #41 in fork-owner/proj failed: GraphQL: Could not resolve to a PullRequest" "$out"
case "$out" in *"second line of noise"*) report "failure shows only gh's first stderr line" 1 ;; *) report "failure shows only gh's first stderr line" 0 ;; esac
case "$out" in *"offline?"*) report "failure no longer says only (offline?)" 1 ;; *) report "failure no longer says only (offline?)" 0 ;; esac
check_contains "failure still says where the receipt is kept" "receipt kept at" "$out"
git -C "$work" remote set-url origin "$tmp/some/local/path.git"
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$rcpt" attach FIX7 41 2>&1)
grep -q '^pr comment 41 --body-file ' "$gh_state/calls.log" 2>/dev/null \
    && report "an origin with no repo slug keeps the unpinned call (no -R)" 0 \
    || report "expected an unpinned 'pr comment 41 --body-file' (calls: $(cat "$gh_state/calls.log" 2>/dev/null))" 1
git -C "$work" remote set-url origin "$origin"

# 8. digest
out=$(run digest --days 30)
check_contains "digest lists the receipt" "FIX7" "$out"
check_contains "digest counts held vs auto" "held for a human" "$out"
out=$(run digest --since 2999-01-01T00:00:00Z)
check_contains "digest with a future cutoff lists nothing" "0 receipt(s)" "$out"

# 9. usage errors
(cd "$work" && "$rcpt" >/dev/null 2>&1); report "no command -> exit 2" "$([ "$?" -eq 2 ] && echo 0 || echo 1)"
(cd "$work" && "$rcpt" build >/dev/null 2>&1); report "build without a card -> exit 2" "$([ "$?" -eq 2 ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-receipt: ok"
    exit 0
fi
echo "check-receipt: $fail check(s) FAILED" >&2
exit 1
