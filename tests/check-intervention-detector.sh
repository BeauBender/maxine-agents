#!/bin/bash
# tests/check-intervention-detector.sh -- selftest for
# plugins/maxine-agents/scripts/intervention-detector.sh (LOOP5, ported from
# the upstream repository's scripts/check-intervention-detector.sh, the post-ARCH30
# precision version).
#
# Fixture transcript JSONLs under mktemp -d, run the REAL detector script
# against them, assert stdout + exit code. Never touches a real transcript
# or the real .claude/.interventions.jsonl.
#
# Required cases:
#   (a) TRUE-POSITIVE -- an owner-correction phrase, no card this turn -> fires.
#   (b) TRUE-NEGATIVE -- a normal in-flow turn -> NO nudge (the critical
#       no-false-nag case).
#   (c) ADDRESSED -- a correction phrase + a same-turn file-card.sh/
#       file-friction.sh invocation -> no nudge.
# Plus coverage of the other two signal categories (post-block-workaround,
# manual-surgery), the .interventions.jsonl freshness fallback, the three
# real ARCH30 false-positive regressions (precision) alongside the matching
# true-positive proofs (recall didn't regress), and every fail-silent
# degrade path (missing jq/arg/file/no-turn-boundary).
#
# Pure bash + jq. bash-3.2-safe: no associative arrays, no mapfile, no
# process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
detector="$repo_root/plugins/maxine-agents/scripts/intervention-detector.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -x "$detector" ] || report "intervention-detector.sh is executable" 1

scratch=$(mktemp -d -t check-intervention-detector-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

# user_msg <path> <text> -- writes ONE user-role message line (plain-string content).
user_msg() {
    jq -nc --arg t "$2" '{"message":{"role":"user","content":$t}}' >> "$1"
}
# assistant_text <path> <text> -- an assistant text-block message.
assistant_text() {
    jq -nc --arg t "$2" '{"message":{"role":"assistant","content":[{"type":"text","text":$t}]}}' >> "$1"
}
# assistant_bash <path> <command> -- an assistant Bash tool_use message.
assistant_bash() {
    jq -nc --arg c "$2" '{"message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":$c}}]}}' >> "$1"
}
# tool_result_text <path> <text> -- a synthetic tool-result "user" message
# (the shape a hook BLOCK's stderr would come back as).
tool_result_text() {
    jq -nc --arg t "$2" '{"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":$t}]}]}}' >> "$1"
}
# tool_result_with_reminder <path> <tool_text> <reminder_text> -- ONE
# role=="user" message bundling a tool_result block (echoing back
# <tool_text>) AND a sibling harness-injected <system-reminder> text block.
# This is the exact shape ARCH30's false positive traced to: the OLD
# extraction read the sibling reminder as if a human had typed it.
tool_result_with_reminder() {
    jq -nc --arg tt "$2" --arg rt "$3" '{"message":{"role":"user","content":[
        {"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":$tt}]},
        {"type":"text","text":("<system-reminder>\n" + $rt + "\n</system-reminder>")}
    ]}}' >> "$1"
}

# -- (a) TRUE-POSITIVE: owner-correction phrase, no card this turn ----------
t="$scratch/a.jsonl"
user_msg "$t" "Actually, why did you skip the validation step? That's the gap."
assistant_text "$t" "You're right, let me fix it."
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (owner-correction)'; then
    report "(a) TRUE-POSITIVE: owner-correction phrase with no card -> nudge fires, exit 0" 0
else
    report "(a) TRUE-POSITIVE: expected the owner-correction nudge, got rc=$rc out=$out" 1
fi

# -- (b) TRUE-NEGATIVE: a normal in-flow turn -> NO nudge (critical case) ---
t="$scratch/b.jsonl"
user_msg "$t" "Please continue with the next backlog card."
assistant_bash "$t" "git status"
assistant_text "$t" "Working on the next card now."
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "(b) TRUE-NEGATIVE: normal in-flow turn -> silent, exit 0" 0
else
    report "(b) TRUE-NEGATIVE: expected silence, got rc=$rc out=$out" 1
fi

# -- (c) ADDRESSED: correction phrase + a same-turn file-card.sh/
#    file-friction.sh invocation -> no nudge. ------------------------------
t="$scratch/c.jsonl"
user_msg "$t" "Actually, why did you skip the validation step? That's the gap."
assistant_bash "$t" "scripts/file-friction.sh --desc 'skipped validation' --kind owner-correction"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "(c) ADDRESSED: correction + same-turn file-friction.sh invocation -> silent, exit 0" 0
else
    report "(c) ADDRESSED: expected silence, got rc=$rc out=$out" 1
fi
t="$scratch/c2.jsonl"
user_msg "$t" "Actually, that's not right -- you should have run the gate first."
assistant_bash "$t" "scripts/file-card.sh --prefix FIX --file /tmp/x.md"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "(c2) ADDRESSED: correction + same-turn file-card.sh invocation -> silent, exit 0" 0
else
    report "(c2) ADDRESSED: expected silence, got rc=$rc out=$out" 1
fi

# -- post-block-workaround: a BLOCK string, then a LATER Bash tool_use -----
t="$scratch/d.jsonl"
user_msg "$t" "go ahead and file that card"
tool_result_text "$t" "PreToolUse:Bash hook error: BLOCKED (FIX120): require-worktree -- refusing to write into the main checkout"
assistant_bash "$t" "printf 'x' > kanban/backlog/foo.md"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (post-block-workaround)'; then
    report "post-block-workaround: BLOCK string + later Bash -> nudge fires" 0
else
    report "post-block-workaround: expected the nudge, got rc=$rc out=$out" 1
fi
# A block string with NO subsequent Bash call must NOT fire (no workaround attempt).
t="$scratch/d2.jsonl"
user_msg "$t" "go ahead"
tool_result_text "$t" "PreToolUse:Bash hook error: BLOCKED (FIX120): require-worktree -- refusing"
assistant_text "$t" "Understood, I'll respect the guard and pick different work."
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "post-block-workaround: BLOCK string with NO later Bash call -> silent (respecting the block is not a failure)" 0
else
    report "post-block-workaround (no-workaround case): expected silence, got rc=$rc out=$out" 1
fi

# -- manual-surgery: git reset -----------------------------------------------
t="$scratch/e.jsonl"
user_msg "$t" "the test is flaky, let's just back it out"
assistant_bash "$t" "git reset --hard HEAD~1"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (manual-surgery)'; then
    report "manual-surgery: git reset --hard -> nudge fires" 0
else
    report "manual-surgery (git reset): expected the nudge, got rc=$rc out=$out" 1
fi
# ...and a hand-forged tests-green marker write (bypassing the sanctioned stamp script).
t="$scratch/e2.jsonl"
user_msg "$t" "just stamp it green"
assistant_bash "$t" "echo '{\"sha\":\"abc\"}' > .claude/.pr-checks/HEAD-tests-green.json"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (manual-surgery)'; then
    report "manual-surgery: hand-forged tests-green marker write -> nudge fires" 0
else
    report "manual-surgery (hand-forged marker): expected the nudge, got rc=$rc out=$out" 1
fi
# The LEGITIMATE path (via a stamp-tests-green-style script) must NOT fire.
t="$scratch/e3.jsonl"
user_msg "$t" "run the unit suite"
assistant_bash "$t" ". scripts/lib/stamp-tests-green.sh && stamp_tests_green unit"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "manual-surgery: legitimate stamp-tests-green.sh call -> silent" 0
else
    report "manual-surgery (legitimate stamp): expected silence, got rc=$rc out=$out" 1
fi

# -- cross-check fallback: a FRESH .interventions.jsonl carded:true entry
#    suppresses the nudge even with no file-card/file-friction mention in the
#    turn itself; a STALE one does not. -------------------------------------
t="$scratch/f.jsonl"
user_msg "$t" "Actually, why did you skip the validation step?"
assistant_text "$t" "noted"
now_epoch=$(date -u +%s)
fresh_log="$scratch/fresh.jsonl"
fresh_ts=$(date -u -r "$now_epoch" +%FT%TZ 2>/dev/null || date -u -d "@$now_epoch" +%FT%TZ)
printf '{"ts":"%s","kind":"owner-correction","summary":"x","carded":true,"card":"FIX1"}\n' "$fresh_ts" > "$fresh_log"
out=$("$detector" --transcript "$t" --interventions-log "$fresh_log" --now-epoch "$now_epoch" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "cross-check: a FRESH carded:true .interventions.jsonl entry suppresses the nudge" 0
else
    report "cross-check (fresh log): expected silence, got rc=$rc out=$out" 1
fi

stale_log="$scratch/stale.jsonl"
printf '{"ts":"2020-01-01T00:00:00Z","kind":"owner-correction","summary":"x","carded":true,"card":"FIX1"}\n' > "$stale_log"
out2=$("$detector" --transcript "$t" --interventions-log "$stale_log" --now-epoch "$now_epoch" 2>&1); rc2=$?
if [ "$rc2" -eq 0 ] && printf '%s' "$out2" | grep -q 'two-act: intervention detected'; then
    report "cross-check: a STALE .interventions.jsonl entry does NOT suppress the nudge" 0
else
    report "cross-check (stale log): expected the nudge to still fire, got rc=$rc2 out=$out2" 1
fi

# -- LOOP19 (worktree-session default --repo resolution, the upstream repository's own
#    unfixed intervention-detector.sh line): a caller running from a LINKED
#    WORKTREE with no --repo/--interventions-log override must still find
#    the fresh carded entry that lives in the MAIN checkout's .claude/ --
#    not a nonexistent <worktree>/.claude/.interventions.jsonl. Before the
#    fix (default via `git rev-parse --show-toplevel`) this misses the
#    entry and the nudge WRONGLY fires despite the intervention already
#    being addressed. -------------------------------------------------------
wt_main="$scratch/wt-main"
make_fixture_repo "$wt_main"
wt_linked="$scratch/wt-linked"
make_fixture_worktree "$wt_main" "$wt_linked"
mkdir -p "$wt_main/.claude"
now_epoch2=$(date -u +%s)
fresh_ts2=$(date -u -r "$now_epoch2" +%FT%TZ 2>/dev/null || date -u -d "@$now_epoch2" +%FT%TZ)
printf '{"ts":"%s","kind":"owner-correction","summary":"x","carded":true,"card":"FIX1"}\n' "$fresh_ts2" > "$wt_main/.claude/.interventions.jsonl"
t="$scratch/wt.jsonl"
user_msg "$t" "Actually, why did you skip the validation step?"
assistant_text "$t" "noted"
out=$(cd "$wt_linked" && "$detector" --transcript "$t" --now-epoch "$now_epoch2" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    report "worktree default --repo: fresh entry in the MAIN checkout suppresses the nudge from a linked worktree cwd" 0
else
    report "worktree default --repo: expected silence (main-checkout entry found), got rc=$rc out=$out" 1
fi

# -- ARCH30: the three real false positives, tightened away -----------------
{
    # FP (1): "post-block-workaround" on a turn whose only unusual act was a
    # DerivedData cleanup already carded -- NO hook block anywhere; the turn
    # merely contains AMBIENT prose naming the hook scripts (a Read/grep of
    # docs, exactly the shape a CLAUDE.md/system-reminder dump takes).
    t="$scratch/arch30-fp1.jsonl"
    user_msg "$t" "DerivedData is huge again, let's clear the stale copies -- already carded as a housekeeping item."
    tool_result_text "$t" "This is now enforced by the require-worktree.sh PreToolUse guard (below), not just documented. See also deny-agent-background.sh for the FOREGROUND-only rule."
    assistant_bash "$t" "scripts/prune-stale-deriveddata.sh --older-than 7d"
    out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
        report "ARCH30 FP1: ambient hook-name mention (no BLOCKED text) + unrelated Bash cleanup -> silent, no fire" 0
    else
        report "ARCH30 FP1: expected silence, got rc=$rc out=$out" 1
    fi
}
{
    # FP (2): "post-block-workaround" on an ordinary rejected-push -> pull
    # --rebase -> repush -- routine shared-main contention, no hook involved.
    t="$scratch/arch30-fp2.jsonl"
    user_msg "$t" "go ahead and push that merge commit"
    tool_result_text "$t" "All file-touching work happens in a worktree (require-worktree.sh enforces it). See docs/worktree-workflow.md for the full playbook."
    assistant_bash "$t" "git push origin HEAD"
    tool_result_text "$t" "To github.com:org/repo.git ! [rejected] HEAD -> main (fetch first) error: failed to push some refs to 'github.com:org/repo.git' hint: Updates were rejected because the remote contains work that you do not have locally."
    assistant_bash "$t" "git pull --rebase origin main"
    assistant_bash "$t" "git push origin HEAD"
    out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
        report "ARCH30 FP2: ordinary rejected-push -> pull --rebase -> repush, no hook involved -> silent, no fire" 0
    else
        report "ARCH30 FP2: expected silence, got rc=$rc out=$out" 1
    fi
}
{
    # FP (3): "owner-correction" on a turn whose only USER input was the
    # single word "resume" -- the false fire keyed on the assistant's own
    # self-critique phrasing echoed back via a tool result, sitting alongside
    # a harness-injected <system-reminder> in the SAME message.
    t="$scratch/arch30-fp3.jsonl"
    user_msg "$t" "resume"
    tool_result_with_reminder "$t" \
        "PR #1469 body: the premise was WRONG here -- why did you skip validation, you should have caught this in review." \
        "Auto Mode Active. actually, you should have used AskUserQuestion; that's the gap. Don't forget: you missed the earlier reminder too."
    assistant_text "$t" "Resuming the prior card."
    out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
        report "ARCH30 FP3: 'resume'-only human turn, self-critique text + reminder echoed into tool output -> silent, no fire" 0
    else
        report "ARCH30 FP3: expected silence, got rc=$rc out=$out" 1
    fi
}

# -- ARCH30: true positives on the tightened patterns still fire -----------
{
    t="$scratch/arch30-tp-array.jsonl"
    jq -nc '{"message":{"role":"user","content":[{"type":"text","text":"Actually, that is the gap -- you should have run lint first."}]}}' >> "$t"
    assistant_text "$t" "Understood, fixing now."
    out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (owner-correction)'; then
        report "ARCH30 TP: array-wrapped genuine correction text (no tool_result sibling) -> nudge still fires" 0
    else
        report "ARCH30 TP (array-wrapped correction): expected the nudge, got rc=$rc out=$out" 1
    fi
}
{
    t="$scratch/arch30-tp-realblock1.jsonl"
    user_msg "$t" "go ahead and edit that file directly"
    tool_result_text "$t" "[require-worktree] BLOCKED (FIX120): all work must happen in a git worktree. You're in the shared MAIN checkout, used by concurrent sessions -- a stray mutation here can sweep another session's uncommitted work into your PR."
    assistant_bash "$t" "printf 'x' > VMApp/App/AppDependencies.swift"
    out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (post-block-workaround)'; then
        report "ARCH30 TP: real [require-worktree] BLOCKED (FIX120) text + later Bash -> nudge still fires" 0
    else
        report "ARCH30 TP (real require-worktree block): expected the nudge, got rc=$rc out=$out" 1
    fi
}
{
    t="$scratch/arch30-tp-realblock2.jsonl"
    user_msg "$t" "just run it in the background then"
    tool_result_text "$t" "[deny-agent-background] BLOCKED (FIX156): implementers run everything FOREGROUND; no run_in_background, no & backgrounding, no long-lived detached processes."
    assistant_bash "$t" "nohup ./scripts/test.sh > /tmp/out.log 2>&1 &"
    out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'two-act: intervention detected (post-block-workaround)'; then
        report "ARCH30 TP: real [deny-agent-background] BLOCKED (FIX156) text + later Bash -> nudge still fires" 0
    else
        report "ARCH30 TP (real deny-agent-background block): expected the nudge, got rc=$rc out=$out" 1
    fi
}

# -- fail-silent degrade paths -----------------------------------------------
out=$("$detector" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "degrade: no args at all -> silent, exit 0" 0 \
    || report "degrade (no args): expected silence, got rc=$rc out=$out" 1
out=$("$detector" --transcript /nonexistent/path.jsonl 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "degrade: missing transcript file -> silent, exit 0" 0 \
    || report "degrade (missing file): expected silence, got rc=$rc out=$out" 1
t="$scratch/g.jsonl"
printf 'not json at all\n' > "$t"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "degrade: malformed transcript (no parseable user message) -> silent, exit 0" 0 \
    || report "degrade (malformed transcript): expected silence, got rc=$rc out=$out" 1
t="$scratch/h.jsonl"
assistant_text "$t" "assistant-only transcript, no user message at all"
out=$("$detector" --transcript "$t" --repo "$scratch" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "degrade: no user message (no turn boundary) -> silent, exit 0" 0 \
    || report "degrade (no user message): expected silence, got rc=$rc out=$out" 1

# -- Summary ------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-intervention-detector: ok"
else
    echo "check-intervention-detector: $fail check(s) FAILED" >&2
    exit 1
fi
