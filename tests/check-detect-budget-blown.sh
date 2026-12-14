#!/bin/bash
# tests/check-detect-budget-blown.sh -- selftest for plugins/maxine-agents/scripts/
# detect-budget-blown.sh (LOOP5, ported from the upstream repository's
# scripts/check-detect-budget-blown.sh). Mirrors check-detect-dead-wait.sh's
# shape: fixture transcripts under mktemp -d, never touches a real
# transcript. Also carries a handful of assertions for the
# model-telemetry.sh spend's optional trailing briefed_budget arg rather than
# a separate self-test file, matching the original's own scope.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
under_test="$repo_root/plugins/maxine-agents/scripts/detect-budget-blown.sh"
telemetry="$repo_root/plugins/maxine-agents/scripts/model-telemetry.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -x "$under_test" ] || { report "FATAL -- $under_test missing or not executable" 1; echo "check-detect-budget-blown: 0 ok, $fail FAIL"; exit 1; }

scratch=$(mktemp -d -t check-detect-budget-blown-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

have_jq=0; command -v jq >/dev/null 2>&1 && have_jq=1

# write_user <path> <text> -- a single user-role message (one text content
# block), appended to the file. Prefers jq for correct escaping; degrades to
# a plain-string content shape (still valid per the script's own content
# parser) when jq is absent.
write_user() {
    local path="$1" text="$2"
    if [ "$have_jq" -eq 1 ]; then
        jq -nc --arg t "$text" '{"message":{"role":"user","content":[{"type":"text","text":$t}]}}' >> "$path"
    else
        printf '{"message":{"role":"user","content":%s}}\n' "$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{printf "\"%s\"", $0}')" >> "$path"
    fi
}

# write_assistant <path> <output_tokens> -- a single assistant-role message
# carrying a `.message.usage.output_tokens` value, appended to the file.
write_assistant() {
    local path="$1" tokens="$2"
    if [ "$have_jq" -eq 1 ]; then
        jq -nc --argjson tok "$tokens" '{"message":{"role":"assistant","content":[{"type":"text","text":"working"}],"usage":{"output_tokens":$tok}}}' >> "$path"
    else
        printf '{"message":{"role":"assistant","content":[{"type":"text","text":"working"}],"usage":{"output_tokens":%s}}}\n' "$tokens" >> "$path"
    fi
}

# --- 1. Over budget -> fires the exact line on stderr, exit 0 -------------
t1="$scratch/over.jsonl"
: > "$t1"
write_user "$t1" "Card brief.
BUDGET: 100
Stay within this budget."
write_assistant "$t1" 60
write_assistant "$t1" 60
out=$("$under_test" "$t1" 2>&1 1>/dev/null); rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "BUDGET-BLOWN: spent 120 vs briefed 100 output tokens -- review scope/brief quality" ]; then
    report "over budget (120 vs 100) -- exact BUDGET-BLOWN line on stderr, exit 0" 0
else
    report "over budget: expected exact BUDGET-BLOWN line, got rc=$rc out='$out'" 1
fi
stdout_out=$("$under_test" "$t1" 2>/dev/null)
[ -z "$stdout_out" ] && report "over budget -- nothing printed to stdout (stderr only)" 0 \
    || report "over budget: expected empty stdout, got '$stdout_out'" 1

# --- 2. At budget (exactly equal) -> silent ---------------------------------
t2="$scratch/at.jsonl"
: > "$t2"
write_user "$t2" "BUDGET: 100"
write_assistant "$t2" 100
out=$("$under_test" "$t2" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "spend exactly at budget -- silent, exit 0" 0 \
    || report "at budget: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 3. Under budget -> silent -----------------------------------------------
t3="$scratch/under.jsonl"
: > "$t3"
write_user "$t3" "BUDGET: 100000"
write_assistant "$t3" 500
out=$("$under_test" "$t3" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "spend under budget -- silent, exit 0" 0 \
    || report "under budget: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 4. <n>k suffix parsing (BUDGET: 5k == 5000) -----------------------------
t4="$scratch/ksuffix.jsonl"
: > "$t4"
write_user "$t4" "BUDGET: 5k tokens for this spawn."
write_assistant "$t4" 6000
out=$("$under_test" "$t4" 2>&1 1>/dev/null); rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "BUDGET-BLOWN: spent 6000 vs briefed 5000 output tokens -- review scope/brief quality" ]; then
    report "'BUDGET: 5k' parses as 5000 -- fires when spend (6000) exceeds it" 0
else
    report "k-suffix parsing: expected briefed 5000, got rc=$rc out='$out'" 1
fi

# --- 5. Missing BUDGET marker -> silent --------------------------------------
t5="$scratch/nomarker.jsonl"
: > "$t5"
write_user "$t5" "No budget line in this brief at all."
write_assistant "$t5" 999999
out=$("$under_test" "$t5" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "missing BUDGET marker -- silent, exit 0 (even with huge spend)" 0 \
    || report "missing marker: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 6. BUDGET marker in an ASSISTANT message is ignored ---------------------
t6="$scratch/assistant-marker.jsonl"
: > "$t6"
write_user "$t6" "Go implement the card."
if [ "$have_jq" -eq 1 ]; then
    jq -nc '{"message":{"role":"assistant","content":[{"type":"text","text":"BUDGET: 10"}],"usage":{"output_tokens":50}}}' >> "$t6"
else
    printf '{"message":{"role":"assistant","content":[{"type":"text","text":"BUDGET: 10"}],"usage":{"output_tokens":50}}}\n' >> "$t6"
fi
out=$("$under_test" "$t6" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "BUDGET marker inside an assistant message is ignored -- silent, exit 0" 0 \
    || report "assistant-role marker: expected silent exit 0 (marker must not count), got rc=$rc out='$out'" 1

# --- 7. Malformed JSON line ANYWHERE in the file is skipped, not fatal ------
t7="$scratch/malformed.jsonl"
: > "$t7"
write_user "$t7" "BUDGET: 50"
printf 'THIS IS NOT JSON AT ALL {{{\n' >> "$t7"
write_assistant "$t7" 30
write_assistant "$t7" 30
out=$("$under_test" "$t7" 2>&1 1>/dev/null); rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "BUDGET-BLOWN: spent 60 vs briefed 50 output tokens -- review scope/brief quality" ]; then
    report "malformed JSON line mid-file is skipped -- valid lines before/after it still counted" 0
else
    report "malformed line: expected scan to continue past it, got rc=$rc out='$out'" 1
fi

# --- 8. Missing transcript arg -> silent (mirrors detect-dead-wait.sh) -----
out=$("$under_test" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "no transcript arg -- silent, exit 0" 0 \
    || report "no transcript arg: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 9. Nonexistent transcript path -> silent -------------------------------
out=$("$under_test" "$scratch/does-not-exist.jsonl" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "nonexistent transcript path -- silent, exit 0" 0 \
    || report "nonexistent transcript: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 10. Empty transcript file -> silent ------------------------------------
t10="$scratch/empty.jsonl"
: > "$t10"
out=$("$under_test" "$t10" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "empty transcript file -- silent, exit 0" 0 \
    || report "empty transcript: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 11. No assistant messages at all -> silent -----------------------------
t11="$scratch/user-only.jsonl"
: > "$t11"
write_user "$t11" "BUDGET: 10"
out=$("$under_test" "$t11" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "no assistant messages present -- silent, exit 0" 0 \
    || report "no assistant messages: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 12. --transcript long-form flag behaves the same as the positional arg
out=$("$under_test" --transcript "$t1" 2>&1 1>/dev/null); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '^BUDGET-BLOWN: '; then
    report "--transcript long-form flag -- same result as positional arg" 0
else
    report "--transcript flag: expected BUDGET-BLOWN line + exit 0, got rc=$rc out='$out'" 1
fi

# --- 13. Missing jq -> silent degrade ---------------------------------------
nojq_dir="$scratch/nojq-path"
mkdir -p "$nojq_dir"
for tool in bash grep sed cat env printf; do
    p=$(command -v "$tool" 2>/dev/null) || continue
    ln -sf "$p" "$nojq_dir/$tool"
done
out=$(PATH="$nojq_dir" "$under_test" "$t1" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "jq unavailable -- silent degrade, exit 0" 0 \
    || report "missing jq: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 14. Unreadable transcript file -> silent -------------------------------
t14="$scratch/unreadable.jsonl"
write_user "$t14" "BUDGET: 10"
chmod 000 "$t14"
out=$("$under_test" "$t14" 2>&1); rc=$?
chmod 644 "$t14"
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "unreadable transcript file -- silent, exit 0" 0 \
    || report "unreadable transcript: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 15. model-telemetry.sh spend's optional trailing briefed_budget arg. --
# LOOP181: with MODEL_SPEND_LOG unset, model-telemetry.sh falls back to <repo root>/.claude/.model-spend.jsonl,
# and the repo root comes from the CWD's git common dir -- from a worktree that is the operator's REAL
# checkout. A bare `spend` call in this section once appended a fake FIX182 row to the real spend
# telemetry on every suite run (merge gates included). Two layers now stop that: tests/lib/hermetic-git.sh
# pins the sink suite-wide (section 16), and this section is the second layer behind it. For its duration
# the main shell has MODEL_SPEND_LOG and _MAXINE_AGENTS_ROOT_CACHE unset and its CWD in a scratch git repo this
# test controls, so a spend call that forgot the override resolves its root to that repo and writes
# <scratch repo>/.claude/.model-spend.jsonl (the sentinel) -- never the real checkout -- and flips the
# byte-identical assertion below. Without the lib pin that is the only thing standing between a stray
# call and the real log.
if [ "$have_jq" -eq 1 ]; then
    spend_log="$scratch/spend.jsonl"
    spend_repo="$scratch/spend-repo"
    git init -q "$spend_repo"
    spend_sentinel="$spend_repo/.claude/.model-spend.jsonl"
    spend_saved_pwd=$PWD
    spend_saved_sink_set=0; spend_saved_sink=""
    if [ "${MODEL_SPEND_LOG+x}" = x ]; then spend_saved_sink_set=1; spend_saved_sink=$MODEL_SPEND_LOG; fi
    spend_saved_cache_set=0; spend_saved_cache=""
    if [ "${_MAXINE_AGENTS_ROOT_CACHE+x}" = x ]; then spend_saved_cache_set=1; spend_saved_cache=$_MAXINE_AGENTS_ROOT_CACHE; fi
    unset MODEL_SPEND_LOG _MAXINE_AGENTS_ROOT_CACHE
    cd "$spend_repo" || exit 1
    # Control: with no override the script DOES write the fallback in that repo, so the sentinel below is
    # the path the script falls back to and "untouched" cannot be vacuously true.
    ( cd "$spend_repo" && unset MODEL_SPEND_LOG _MAXINE_AGENTS_ROOT_CACHE && "$telemetry" spend CTRL181 sonnet 1 1 1 "implement" )
    [ -s "$spend_sentinel" ] && report "control: an un-overridden spend lands in <repo root>/.claude/.model-spend.jsonl (the sentinel path)" 0 \
        || report "control: expected the fallback row at $spend_sentinel" 1
    spend_sum_before=$(cksum < "$spend_sentinel" 2>/dev/null)

    # Every call below carries an explicit MODEL_SPEND_LOG; one that forgot it would land on the sentinel.
    spend_run() { ( cd "$spend_repo" && unset _MAXINE_AGENTS_ROOT_CACHE && MODEL_SPEND_LOG="$spend_log" "$telemetry" "$@" ); }
    spend_run spend FIX182 sonnet 1000 10 5000 "implement" 0 60000
    row=$(tail -1 "$spend_log")
    val=$(printf '%s' "$row" | jq -r '.briefed_budget // "MISSING"')
    [ "$val" = "60000" ] && report "model-telemetry.sh spend with briefed_budget arg -- field present and correct" 0 \
        || report "spend with budget arg: expected briefed_budget=60000, got '$val' (row=$row)" 1

    spend_run spend FIX999 sonnet 500 5 2000 "implement"
    row2=$(tail -1 "$spend_log")
    has_field=$(printf '%s' "$row2" | jq -e 'has("briefed_budget")' 2>/dev/null)
    [ "$has_field" = "false" ] && report "model-telemetry.sh spend without briefed_budget arg -- field omitted entirely (old callers unaffected)" 0 \
        || report "spend without budget arg: expected briefed_budget key ABSENT, row=$row2" 1

    row2_valid=$(printf '%s' "$row2" | jq -c . 2>/dev/null)
    [ -n "$row2_valid" ] && report "row without briefed_budget is still valid JSON" 0 \
        || report "row without briefed_budget is not valid JSON: '$row2'" 1

    # LOOP181 acceptance: the section leaves the fallback log of the repo it ran from byte-identical.
    spend_sum_after=$(cksum < "$spend_sentinel" 2>/dev/null)
    [ -n "$spend_sum_before" ] && [ "$spend_sum_before" = "$spend_sum_after" ] \
        && report "section 15 leaves <repo root>/.claude/.model-spend.jsonl byte-identical (cksum '$spend_sum_before')" 0 \
        || report "section 15 wrote to the repo-root spend log: cksum before '$spend_sum_before', after '$spend_sum_after'" 1

    cd "$spend_saved_pwd" || exit 1
    if [ "$spend_saved_sink_set" -eq 1 ]; then MODEL_SPEND_LOG=$spend_saved_sink; export MODEL_SPEND_LOG; fi
    if [ "$spend_saved_cache_set" -eq 1 ]; then _MAXINE_AGENTS_ROOT_CACHE=$spend_saved_cache; export _MAXINE_AGENTS_ROOT_CACHE; fi
else
    report "jq absent -- model-telemetry.sh briefed_budget JSON-shape assertions skipped" 0
fi

# --- 16. LOOP181: tests/lib/hermetic-git.sh pins the three telemetry sinks for every check. ---
# Neither tests/check-hermetic-git.sh nor tests/check-run-all.sh exists, so the lib's pin lives in this
# check, the one that originally leaked. Sourcing the lib (top of this file) must leave MODEL_SPEND_LOG,
# ESCALATIONS_LOG and INTERVENTIONS_LOG set, exported, and pointing away from any repo's .claude/ -- the
# fallback model-telemetry.sh would otherwise write, from a worktree into the operator's real checkout.
sink_names="MODEL_SPEND_LOG ESCALATIONS_LOG INTERVENTIONS_LOG"
for v in $sink_names; do
    val="${!v:-}"
    case "$val" in
        "") report "hermetic-git.sh exports $v -- unset after sourcing the lib" 1 ;;
        */.claude/*) report "hermetic-git.sh exports $v -- points into a .claude dir: $val" 1 ;;
        *) report "hermetic-git.sh exports $v to a scratch path" 0 ;;
    esac
done
child_view=$(/bin/bash -c 'printf "%s|%s|%s" "${MODEL_SPEND_LOG:-}" "${ESCALATIONS_LOG:-}" "${INTERVENTIONS_LOG:-}"' </dev/null)
[ "$child_view" = "${MODEL_SPEND_LOG:-}|${ESCALATIONS_LOG:-}|${INTERVENTIONS_LOG:-}" ] && [ "$child_view" != "||" ] \
    && report "the three sinks are exported (a child process sees the same paths)" 0 \
    || report "the three sinks are not exported to children: got '$child_view'" 1

# A value the operator exported is replaced, not honoured -- same stance as the MAXINE_AGENTS_* scrub. TMPDIR
# points at the scratch dir so the child's files and sink dir are cleaned up with it. The child also
# reports its pid, to pin that the sink dir is a fresh mktemp -d (0700, unguessable) and not a predictable
# per-pid name that another local user could pre-create under a shared TMPDIR with a symlink planted in it.
operator_log="$scratch/operator-real.jsonl"
fresh_view=$(env -u MAXINE_AGENTS_HERMETIC_GIT TMPDIR="$scratch" MODEL_SPEND_LOG="$operator_log" ESCALATIONS_LOG="$operator_log" INTERVENTIONS_LOG="$operator_log" \
    /bin/bash -c '. "$1"; printf "%s|%s|%s|%s" "$MODEL_SPEND_LOG" "$ESCALATIONS_LOG" "$INTERVENTIONS_LOG" "$$"' _ "$script_dir/lib/hermetic-git.sh" </dev/null)
fresh_pid=${fresh_view##*|}
fresh_sinks=${fresh_view%|*}
case "$fresh_sinks" in
    *"$operator_log"*|""|*"||"*) report "sourcing the lib must replace operator-exported sink paths: got '$fresh_sinks'" 1 ;;
    *) report "sourcing the lib replaces operator-exported sink paths with scratch ones" 0 ;;
esac
fresh_dir=$(dirname "${fresh_sinks%%|*}")
if [ -d "$fresh_dir" ] && [ "$fresh_dir" != "$scratch/devloop-hermetic-logs.$fresh_pid" ] && [ -n "$(find "$fresh_dir" -maxdepth 0 -perm 700 2>/dev/null)" ]; then
    report "the sink dir is a fresh private mktemp -d (0700, not named by pid)" 0
else
    report "the sink dir must be a fresh 0700 mktemp -d, not a predictable per-pid name: '$fresh_dir' (child pid $fresh_pid)" 1
fi

# End to end: an un-overridden call from inside a repo, in the env this check inherited, writes nothing
# to that repo's .claude/ -- the rows land in the pinned sinks instead. Under tests/run-all.sh every check
# inherits the runner's sink dir, so the sinks may already hold other checks' rows (a leaking check's rows
# are what identify it): count LEAK181 rows before and after and demand exactly one more per sink, rather
# than truncating or deleting anything -- a stale LEAK181 row cannot make the pin pass vacuously either.
leak_n() { local n; n=$(grep -c LEAK181 "$1" 2>/dev/null); echo "${n:-0}"; }
leak_before=(); i=0
for v in $sink_names; do
    leak_before[$i]=$(leak_n "${!v:-/dev/null}")
    i=$((i + 1))
done
leak_repo="$scratch/leak-repo"
git init -q "$leak_repo"
(
    cd "$leak_repo" && unset _MAXINE_AGENTS_ROOT_CACHE
    "$telemetry" spend LEAK181 sonnet 1 1 1 "implement"
    "$telemetry" escalation LEAK181 sonnet leak-branch "pin"
    "$telemetry" intervention owner-correction "pin" true LEAK181
)
leaked=""
for f in .model-spend .escalations .interventions; do
    [ -e "$leak_repo/.claude/$f.jsonl" ] && leaked="$leaked $f.jsonl"
done
[ -z "$leaked" ] && report "un-overridden spend/escalation/intervention calls write nothing under the repo's .claude/" 0 \
    || report "un-overridden telemetry calls leaked into the repo's .claude/:$leaked" 1
landed=0; i=0
for v in $sink_names; do
    leak_after=$(leak_n "${!v:-/dev/null}")
    [ $((leak_after - ${leak_before[$i]})) -eq 1 ] && landed=$((landed + 1))
    i=$((i + 1))
done
[ "$landed" -eq 3 ] && report "each of the three un-overridden rows landed in its pinned sink (one new row apiece)" 0 \
    || report "expected exactly one new LEAK181 row in each of the three pinned sinks, $landed did" 1

echo
if [ "$fail" -eq 0 ]; then
    echo "check-detect-budget-blown: all checks passed"
    exit 0
else
    echo "check-detect-budget-blown: $fail check(s) FAILED"
    exit 1
fi
