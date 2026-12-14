#!/bin/bash
# tests/check-detect-dead-wait.sh -- selftest for plugins/maxine-agents/scripts/
# detect-dead-wait.sh (LOOP5, ported from the upstream repository's
# scripts/check-detect-dead-wait.sh). Fixture transcripts under mktemp -d,
# never touches a real transcript. Asserts the real dead-wait incident text
# fires, a normal completion result stays silent, a text that merely
# MENTIONS "background" without the wait+background conjunction stays
# silent, and every fail-silent degrade path (missing file, no transcript
# arg, no assistant message, jq absent) exits 0 silently.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
under_test="$repo_root/plugins/maxine-agents/scripts/detect-dead-wait.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -x "$under_test" ] || { report "FATAL -- $under_test missing or not executable" 1; echo "check-detect-dead-wait: 0 ok, $fail FAIL"; exit 1; }

scratch=$(mktemp -d -t check-detect-dead-wait-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

have_jq=0; command -v jq >/dev/null 2>&1 && have_jq=1

# write_transcript <path> <assistant-text...> -- one assistant message per
# text arg (as a single text content block), interleaved with a user
# message. The LAST text arg is what the script must read.
write_transcript() {
    local path="$1"; shift
    : > "$path"
    local t
    for t in "$@"; do
        printf '{"message":{"role":"user","content":"go"}}\n' >> "$path"
        if [ "$have_jq" -eq 1 ]; then
            jq -nc --arg t "$t" '{"message":{"role":"assistant","content":[{"type":"text","text":$t}]}}' >> "$path"
        else
            printf '{"message":{"role":"assistant","content":[{"type":"text","text":%s}]}}\n' \
                "$(printf '%s' "$t" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{printf "\"%s\"", $0}')" >> "$path"
        fi
    done
}

# --- 1. Real dead-wait incident shape -> fires ------------------------------
t1="$scratch/incident.jsonl"
write_transcript "$t1" "Pausing here to wait for the background lint.sh run and its Monitor to complete -- I'll resume once notified."
out=$("$under_test" "$t1" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '^DEAD-WAIT: '; then
    report "real dead-wait incident text -> fires DEAD-WAIT, exit 0" 0
else
    report "expected DEAD-WAIT line + exit 0, got rc=$rc out=<<<$out>>>" 1
fi

# --- 2. Normal completion result -> silent ----------------------------------
t2="$scratch/normal.jsonl"
write_transcript "$t2" "Implemented the card and opened PR #691. Gate is green; final commit abc1234."
out=$("$under_test" "$t2" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "normal completion result -- silent, exit 0" 0 \
    || report "normal completion: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 3. Mere MENTION of "background" (code-review context, no wait) -> silent
t3="$scratch/mention-only.jsonl"
write_transcript "$t3" "I reviewed the background job scheduler code and it looks fine; no monitor needed."
out=$("$under_test" "$t3" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "bare 'background'/'monitor' mention without a wait conjunction -- silent, exit 0" 0 \
    || report "background-mention-only: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 4. Missing transcript arg -> silent ------------------------------------
out=$("$under_test" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "no transcript arg -- silent, exit 0" 0 \
    || report "no transcript arg: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 5. Nonexistent transcript path -> silent -------------------------------
out=$("$under_test" "$scratch/does-not-exist.jsonl" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "nonexistent transcript path -- silent, exit 0" 0 \
    || report "nonexistent transcript: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 6. No assistant message yet (fresh session) -> silent -----------------
t6="$scratch/user-only.jsonl"
printf '{"message":{"role":"user","content":"hi"}}\n' > "$t6"
out=$("$under_test" "$t6" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "no assistant message present -- silent, exit 0" 0 \
    || report "no assistant message: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 7. --transcript long-form flag behaves the same as the positional arg -
out=$("$under_test" --transcript "$t1" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '^DEAD-WAIT: '; then
    report "--transcript long-form flag -- same result as positional arg" 0
else
    report "--transcript flag: expected DEAD-WAIT line + exit 0, got rc=$rc out=<<<$out>>>" 1
fi

# --- 8. LAST assistant message wins (an earlier dead-wait-shaped message,
# then a later clean one, must NOT fire) -------------------------------------
t8="$scratch/reverted.jsonl"
write_transcript "$t8" \
    "Pausing here to wait for the background run -- I'll resume once notified." \
    "Recovered and finished inline. PR merged."
out=$("$under_test" "$t8" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "later clean turn supersedes an earlier dead-wait-shaped one -- silent, exit 0 (reads the LAST turn)" 0 \
    || report "reverted session: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 9. Missing jq -> silent degrade ----------------------------------------
nojq_dir="$scratch/nojq-path"
mkdir -p "$nojq_dir"
for tool in bash grep sed cat env printf; do
    p=$(command -v "$tool" 2>/dev/null) || continue
    ln -sf "$p" "$nojq_dir/$tool"
done
out=$(PATH="$nojq_dir" "$under_test" "$t1" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "jq unavailable -- silent degrade, exit 0" 0 \
    || report "missing jq: expected silent exit 0, got rc=$rc out='$out'" 1

echo
if [ "$fail" -eq 0 ]; then
    echo "check-detect-dead-wait: all checks passed"
    exit 0
else
    echo "check-detect-dead-wait: $fail check(s) FAILED"
    exit 1
fi
