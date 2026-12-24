#!/bin/bash
# tests/check-api-throttle.sh -- selftest for plugins/maxine-agents/scripts/
# check-api-throttle.sh (PERF30). Fixture transcripts under mktemp -d, never
# touches a real transcript. Asserts: the acceptance fixture fires with the
# exact throttle=2 unavailable=1 split; lockstep with analyze.mjs (plural
# prose "rate limits" does NOT match; a bare 429/529 inside a larger number
# does NOT match); the isApiErrorMessage-only line classifies as unavailable;
# threshold + window overrides (flag and env); and every fail-silent degrade
# path (missing arg, nonexistent path, unreadable file, empty transcript,
# below-threshold) exits 0 with empty stdout. LOOP115: freshness -- only events
# whose own timestamp is inside the bound count (tests 17-23). CHECK_API_
# THROTTLE_UNDER_TEST points the suite at a scratch copy (mutation probes).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fixture-repo.sh"
under_test="${CHECK_API_THROTTLE_UNDER_TEST:-$repo_root/plugins/maxine-agents/scripts/check-api-throttle.sh}"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

[ -x "$under_test" ] || { report "FATAL -- $under_test missing or not executable" 1; echo "check-api-throttle: 0 ok, $fail FAIL"; exit 1; }

scratch=$(mktemp -d -t check-api-throttle-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }

# The rows go to a scratch stream, never to the checkout this runs in; the fixtures' dates are long past, so the stream
# keeps everything.
export LOOP_TELEMETRY_LOG="$scratch/rows.jsonl" LOOP_TELEMETRY_RETAIN_DAYS=36500

# LOOP115 clock seam: every run sees the same "now"; a fixture row is fresh
# when it carries the FRESH timestamp (2 minutes before NOW) and old at OLD.
NOW="2026-10-04T12:00:00Z"
FRESH="2026-10-04T11:58:00Z"
OLD="2026-10-04T10:00:00Z"
export MAXINE_AGENTS_API_THROTTLE_NOW="$NOW"
# stamp <file>: give every row that has no timestamp the FRESH one (idempotent).
stamp() { sed '/"timestamp"/!s/^{/{"timestamp":"'"$FRESH"'",/' "$1" > "$1.tmp" && mv "$1.tmp" "$1"; }
# row <iso> <text>: one transcript-shaped row with its own timestamp.
# LOOP131: row is a STRUCTURED API-error record (isApiErrorMessage true);
# textrow is the same text with NO flag (must never count).
row() { printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"text":"%s"}\n' "$1" "$2"; }
textrow() { printf '{"timestamp":"%s","type":"assistant","text":"%s"}\n' "$1" "$2"; }
trap 'chmod -R u+rwx "$scratch" 2>/dev/null; rm -rf "${scratch:?}"' EXIT

# --- 1. Acceptance fixture -> fires with throttle=2 unavailable=1 -----------
# Line 1: structured 429 (throttle). Line 2: "overloaded" phrase
# (unavailable). Line 3: "you've hit your limit" phrase (throttle).
t1="$scratch/accept.jsonl"
{
    printf '%s\n' '{"isApiErrorMessage":true,"apiErrorStatus":429}'
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"the request failed: overloaded, retrying in 5s"}'
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"you'"'"'ve hit your limit for the current window"}'
} > "$t1"
stamp "$t1"
out=$("$under_test" --transcript "$t1" 2>&1); rc=$?
if [ "$rc" -eq 0 ] \
    && printf '%s' "$out" | grep -q 'api backpressure' \
    && printf '%s' "$out" | grep -q 'throttle=2 unavailable=1'; then
    report "acceptance fixture -> fires, throttle=2 unavailable=1, exit 0" 0
else
    report "acceptance fixture: expected fire w/ throttle=2 unavailable=1, got rc=$rc out=<<<$out>>>" 1
fi

# --- 2. Prose "rate limits" (plural), no structured fields, below thresh ----
# Lockstep with analyze.mjs: the JS \b after limit(ed|ing)? means plural
# "rate limits" is NOT a match; and one event is below the default threshold.
t2="$scratch/prose.jsonl"
printf '%s\n' '{"type":"text","text":"the card discusses rate limits and quotas at length"}' > "$t2"
stamp "$t2"
out=$("$under_test" --transcript "$t2" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "plural 'rate limits' prose, below threshold -- silent, exit 0" 0 \
    || report "prose 'rate limits': expected silent exit 0, got rc=$rc out='$out'" 1

# --- 3. Missing transcript arg -> silent ------------------------------------
out=$("$under_test" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "no transcript arg -- silent, exit 0" 0 \
    || report "no transcript arg: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 4. Nonexistent transcript path -> silent -------------------------------
out=$("$under_test" --transcript "$scratch/nope.jsonl" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "nonexistent path -- silent, exit 0" 0 \
    || report "nonexistent path: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 5. Unreadable file (fault injection) -> silent -------------------------
t5="$scratch/unreadable.jsonl"
cp "$t1" "$t5"
chmod 000 "$t5" 2>/dev/null
out=$("$under_test" --transcript "$t5" 2>&1); rc=$?
chmod u+rwx "$t5" 2>/dev/null
if [ "$(id -u)" = "0" ]; then
    report "unreadable file -- SKIPPED (running as root, chmod 000 not enforced)" 0
else
    [ "$rc" -eq 0 ] && [ -z "$out" ] && report "unreadable file -- silent degrade, exit 0" 0 \
        || report "unreadable file: expected silent exit 0, got rc=$rc out='$out'" 1
fi

# --- 6. Positional arg behaves the same as --transcript ---------------------
out=$("$under_test" "$t1" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=2 unavailable=1'; then
    report "positional transcript arg -- same result as --transcript" 0
else
    report "positional arg: expected same fire, got rc=$rc out=<<<$out>>>" 1
fi

# --- 7. Threshold override (flag): 2-event fires at --threshold 2, silent at default
t7="$scratch/twoevent.jsonl"
{
    printf '%s\n' '{"isApiErrorMessage":true,"apiErrorStatus":429}'
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"overloaded"}'
} > "$t7"
stamp "$t7"
out=$("$under_test" --transcript "$t7" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "2 events, default threshold 3 -- silent, exit 0" 0 \
    || report "2 events default threshold: expected silent, got rc=$rc out='$out'" 1
out=$("$under_test" --transcript "$t7" --threshold 2 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=1 unavailable=1'; then
    report "2 events, --threshold 2 -- fires, throttle=1 unavailable=1" 0
else
    report "--threshold 2: expected fire throttle=1 unavailable=1, got rc=$rc out=<<<$out>>>" 1
fi

# --- 8. Big-number guard: bare 429/529 inside larger numbers -> not counted -
t8="$scratch/bignum.jsonl"
printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"processed 14290 records; code 5291; id 4295; note 12900"}' > "$t8"
stamp "$t8"
out=$("$under_test" --transcript "$t8" --threshold 1 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=0 unavailable=1'; then
    report "429/529 inside larger numbers -- not throttle (flagged line stays unavailable, throttle=0)" 0
else
    report "big-number guard: expected throttle=0 unavailable=1, got rc=$rc out='$out'" 1
fi

# --- 9. Env threshold override ----------------------------------------------
out=$(MAXINE_AGENTS_API_THROTTLE_THRESHOLD=2 "$under_test" --transcript "$t7" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=1 unavailable=1'; then
    report "MAXINE_AGENTS_API_THROTTLE_THRESHOLD=2 env override -- fires" 0
else
    report "env threshold override: expected fire, got rc=$rc out=<<<$out>>>" 1
fi

# --- 10. isApiErrorMessage-only lines classify as unavailable ---------------
# scanApiMarkers: a line flagged isApiErrorMessage with no throttle/unavail
# signal counts as unavailable (the `else if (isUnavailable || isErr)` arm).
t10="$scratch/iserr.jsonl"
{
    printf '%s\n' '{"isApiErrorMessage":true}'
    printf '%s\n' '{"isApiErrorMessage":true}'
    printf '%s\n' '{"isApiErrorMessage":true}'
} > "$t10"
stamp "$t10"
out=$("$under_test" --transcript "$t10" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=0 unavailable=3'; then
    report "isApiErrorMessage-only lines -> unavailable, throttle=0 unavailable=3" 0
else
    report "isErr-only classification: expected throttle=0 unavailable=3, got rc=$rc out=<<<$out>>>" 1
fi

# --- 11. Empty transcript file -> silent ------------------------------------
t11="$scratch/empty.jsonl"
: > "$t11"
out=$("$under_test" --transcript "$t11" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "empty transcript file -- silent, exit 0" 0 \
    || report "empty transcript: expected silent exit 0, got rc=$rc out='$out'" 1

# --- 12. Window bound: an old event outside the trailing window is ignored --
# 3 events on the FIRST 3 lines, then many benign lines; --window 5 keeps only
# the last 5 lines (all benign) -> silent. Proves tail -n never slurps beyond.
t12="$scratch/windowed.jsonl"
{
    printf '%s\n' '{"isApiErrorMessage":true,"apiErrorStatus":429}'
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"overloaded"}'
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"you'"'"'ve hit your limit"}'
    i=0
    while [ "$i" -lt 20 ]; do printf '%s\n' '{"type":"text","text":"benign progress line"}'; i=$((i + 1)); done
} > "$t12"
stamp "$t12"
out=$("$under_test" --transcript "$t12" --window 5 --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "events outside --window 5 are ignored -- silent" 0 \
    || report "window bound: expected silent (old events outside window), got rc=$rc out='$out'" 1
# ...and with a full window they ARE seen:
out=$("$under_test" --transcript "$t12" --window 500 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=2 unavailable=1'; then
    report "same events WITH a full --window 500 -- fires throttle=2 unavailable=1" 0
else
    report "full window: expected fire throttle=2 unavailable=1, got rc=$rc out=<<<$out>>>" 1
fi

# --- 14/15/16. FIX430: self-amplification guard --------------------------
# A real session showed the count climb monotonically (3 -> 5 -> ... -> 379)
# across ~40 consecutive Stops with ZERO real API errors: the Stop hook's
# own feedback (its "[check-still-actionable]" report, including this
# probe's own "api backpressure (last N lines): ..." advisory and a "held
# claim(s)" listing naming actively-claimed card ids like "FIX429-a") gets
# echoed back into the transcript and re-scanned by every later Stop. The
# probe must never count a self-authored line, even one that also happens
# to contain a real-error phrase.

# 14. 50 lines shaped exactly like the Stop hook's own feedback block (with
# a "FIX429-a"-style held-claim id, mirroring the real incident) -> excluded
# outright: throttle=0 unavailable=0, no advisory even at --threshold 1.
t14="$scratch/self-shape.jsonl"
: > "$t14"
i=0
while [ "$i" -lt 50 ]; do
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"[check-still-actionable] state (pull-mode=off):\n  - held claim(s):\n      FIX429-a: claim by Beau (3 hours ago)\n  - advisory probe(s):\n      api backpressure (last 500 lines): throttle=5 unavailable=2 -- back off NOW: pause fan-out, drop to 1-2 concurrent, serialize xcodebuild/MCP, tighten tool calls"}' >> "$t14"
    i=$((i + 1))
done
stamp "$t14"
out=$("$under_test" --transcript "$t14" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] \
    && report "FIX430 fixture A: 50 self-shaped (Stop-hook feedback) lines -- excluded, silent even at threshold 1" 0 \
    || report "FIX430 fixture A: expected silent exit 0, got rc=$rc out=<<<$out>>>" 1

# 15. Fixture A plus ONE genuine throttle line (bare HTTP 429) and ONE
# genuine unavailable line (bare "overloaded") -> exactly throttle=1
# unavailable=1 (the 50 self-shaped lines still contribute nothing).
t15="$scratch/self-shape-plus-real.jsonl"
cp "$t14" "$t15"
printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"request failed: HTTP 429 rate_limit_error, retrying"}' >> "$t15"
printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"overloaded_error: the model is overloaded, please retry"}' >> "$t15"
stamp "$t15"
out=$("$under_test" --transcript "$t15" --threshold 1 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=1 unavailable=1'; then
    report "FIX430 fixture B: self-shaped lines + one real 429 + one real overloaded -- throttle=1 unavailable=1" 0
else
    report "FIX430 fixture B: expected throttle=1 unavailable=1, got rc=$rc out=<<<$out>>>" 1
fi

# 16. Fixture A's 50 self-shaped lines, but each ALSO contains the word
# "overloaded" inside the advisory text itself -- the self-shape must win
# over the real-looking phrase it happens to carry: still throttle=0
# unavailable=0, silent even at threshold 1.
t16="$scratch/self-shape-with-overloaded-word.jsonl"
: > "$t16"
i=0
while [ "$i" -lt 50 ]; do
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"[check-still-actionable] state (pull-mode=off):\n  - advisory probe(s):\n      api backpressure (last 500 lines): throttle=5 unavailable=2 -- the upstream looked overloaded a moment ago; back off NOW: pause fan-out, drop to 1-2 concurrent, serialize xcodebuild/MCP, tighten tool calls"}' >> "$t16"
    i=$((i + 1))
done
stamp "$t16"
out=$("$under_test" --transcript "$t16" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] \
    && report "FIX430 fixture C: self-shaped lines containing 'overloaded' -- self-shape wins, still silent" 0 \
    || report "FIX430 fixture C: expected silent exit 0 (self-shape wins), got rc=$rc out=<<<$out>>>" 1

# --- 17-25. LOOP115: freshness, not a window of lines ----------------------
# 17. three throttle events inside the last five minutes: counts 3, names the
# newest age, keeps the existing advice and the unchanged threshold; no
# "skipped" clause when nothing was skipped.
t17="$scratch/fresh3.jsonl"
{
    row "2026-10-04T11:55:00Z" "HTTP 429 too many requests"
    row "2026-10-04T11:57:00Z" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
} > "$t17"
out=$("$under_test" --transcript "$t17" 2>&1); rc=$?
if [ "$rc" -eq 0 ] \
    && [ "$out" = "api backpressure (last 15 min): throttle=3 unavailable=0, newest 2 min ago -- back off NOW: pause fan-out, drop to 1-2 concurrent, serialize xcodebuild/MCP, tighten tool calls" ]; then
    report "LOOP115 row 1: 3 fresh throttle events -- counts 3, newest 2 min ago, exact line" 0
else
    report "LOOP115 row 1: got rc=$rc out=<<<$out>>>" 1
fi

# 18. only two-hour-old events: silent (the line-window count said back off NOW).
t18="$scratch/old3.jsonl"
{
    row "$OLD" "HTTP 429 too many requests"
    row "$OLD" "HTTP 429 too many requests"
    row "$OLD" "overloaded"
} > "$t18"
out=$("$under_test" --transcript "$t18" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] \
    && report "LOOP115 row 2: only two-hour-old events -- silent, exit 0" 0 \
    || report "LOOP115 row 2: expected silent, got rc=$rc out=<<<$out>>>" 1
# ...and the knob widens the bound: at 180 minutes the same rows count.
out=$("$under_test" --transcript "$t18" --minutes 180 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'last 180 min): throttle=2 unavailable=1, newest 120 min ago'; then
    report "LOOP115 knob: --minutes 180 counts the two-hour-old rows, newest 120 min ago" 0
else
    report "LOOP115 knob: expected throttle=2 unavailable=1 at 180 min, got rc=$rc out=<<<$out>>>" 1
fi
out=$(MAXINE_AGENTS_API_THROTTLE_MINUTES=180 "$under_test" --transcript "$t18" 2>&1)
printf '%s' "$out" | grep -q 'last 180 min' \
    && report "LOOP115 knob: MAXINE_AGENTS_API_THROTTLE_MINUTES env honoured" 0 \
    || report "LOOP115 knob env: got <<<$out>>>" 1
out=$("$under_test" --transcript "$t18" --minutes banana 2>&1)
[ -z "$out" ] && report "LOOP115 knob: malformed --minutes falls back to 15 (silent here)" 0 \
    || report "LOOP115 knob malformed: got <<<$out>>>" 1

# 19. a mix of old and fresh: only the fresh ones are counted.
t19="$scratch/mix.jsonl"
{
    row "$OLD" "HTTP 429 too many requests"
    row "$OLD" "HTTP 429 too many requests"
    row "$OLD" "HTTP 429 too many requests"
    row "$FRESH" "overloaded"
    row "2026-10-04T11:59:30Z" "HTTP 429 too many requests"
} > "$t19"
out=$("$under_test" --transcript "$t19" --threshold 1 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=1 unavailable=1, newest <1 min ago'; then
    report "LOOP115 row 3: old+fresh mix -- counts only the 2 fresh (throttle=1 unavailable=1)" 0
else
    report "LOOP115 row 3: got rc=$rc out=<<<$out>>>" 1
fi

# 20. rows without a timestamp, or with a malformed one: not counted; the
# skipped count is shown only when non-zero.
t20="$scratch/nots.jsonl"
{
    row "$FRESH" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"HTTP 429 too many requests"}'
    printf '%s\n' '{"timestamp":"2026-13-45T99:00:00Z","type":"text","isApiErrorMessage":true,"text":"HTTP 429 too many requests"}'
    printf '%s\n' '{"timestamp":"yesterday","type":"text","isApiErrorMessage":true,"text":"overloaded"}'
} > "$t20"
out=$("$under_test" --transcript "$t20" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=3 unavailable=0, newest 2 min ago, 3 skipped (no usable timestamp) -- back off NOW'; then
    report "LOOP115 row 4: no-ts and malformed-ts rows not counted; 3 skipped shown" 0
else
    report "LOOP115 row 4: got rc=$rc out=<<<$out>>>" 1
fi
t20b="$scratch/allnots.jsonl"
{
    printf '%s\n' '{"type":"text","isApiErrorMessage":true,"text":"HTTP 429 too many requests"}'
    printf '%s\n' '{"timestamp":"2026-13-45T99:00:00Z","type":"text","isApiErrorMessage":true,"text":"HTTP 429 too many requests"}'
    printf '%s\n' '{"timestamp":"2026-10-04T11:58:00","type":"text","isApiErrorMessage":true,"text":"HTTP 429 too many requests"}'
} > "$t20b"
out=$("$under_test" --transcript "$t20b" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] \
    && report "LOOP115 row 4b: only unusable-ts rows -- nothing counted, silent" 0 \
    || report "LOOP115 row 4b: got rc=$rc out=<<<$out>>>" 1

# 21. empty or missing log: silent, exit 0 (explicit row; same paths as 4 and 11).
out=$("$under_test" --transcript "$scratch/absent.jsonl" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP115 row 5: missing log -- silent, exit 0" 0 || report "LOOP115 row 5: got rc=$rc out=<<<$out>>>" 1

# 22. a 50 MB log: bounded read. The three fresh events sit at the HEAD of the
# file, beyond the 4 MiB byte bound, so they are never read (silent); CPU
# time (from bash times, never wall clock) stays small.
big="$scratch/big.jsonl"
{
    row "$FRESH" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
    yes '{"timestamp":"2026-10-04T11:58:00Z","type":"text","text":"benign padding row for the bounded read test 0123456789 0123456789 0123456789"}' | head -c 52428800
} > "$big"
cpu=$(/bin/bash -c '"$1" --transcript "$2" >"$3" 2>&1; times' _ "$under_test" "$big" "$scratch/big.out" | sed -n 2p \
    | awk '{ t = 0; for (i = 1; i <= NF; i++) { split($i, a, "m"); sub(/s$/, "", a[2]); t += a[1] * 60 + a[2] } print int(t * 1000) }')
case "$cpu" in ''|*[!0-9]*) cpu=999999 ;; esac
if [ ! -s "$scratch/big.out" ] && [ "$cpu" -lt 3000 ]; then
    report "LOOP115 row 6: 50 MB log -- head events beyond the byte bound unread, children CPU ${cpu}ms < 3000ms" 0
else
    report "LOOP115 row 6: 50 MB log: out=<<<$(cat "$scratch/big.out")>>> cpu=${cpu}ms" 1
fi
# The byte bound itself: events early in a ~12 KB file are invisible at
# --max-bytes 2048 and visible at --max-bytes 1048576.
t22b="$scratch/bytebound.jsonl"
{
    row "$FRESH" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
    row "$FRESH" "HTTP 429 too many requests"
    i=0
    while [ "$i" -lt 100 ]; do textrow "$FRESH" "benign padding row for the byte bound test 0123456789 0123456789"; i=$((i + 1)); done
} > "$t22b"
out=$("$under_test" --transcript "$t22b" --max-bytes 2048 2>&1)
[ -z "$out" ] && report "LOOP115 bound: --max-bytes 2048 does not reach the early events" 0 || report "LOOP115 bound: got <<<$out>>>" 1
out=$("$under_test" --transcript "$t22b" --max-bytes 1048576 2>&1)
printf '%s' "$out" | grep -q 'throttle=3 unavailable=0' \
    && report "LOOP115 bound: --max-bytes 1048576 reaches them" 0 || report "LOOP115 bound wide: got <<<$out>>>" 1

# --- 24-. LOOP131: structured records only ----------------------------------
# (a) attachment line carrying instruction text -> silent.
l1="$scratch/l131-attach.jsonl"
printf '{"timestamp":"%s","type":"attachment","attachment":{"content":"back off on live 429/overloaded signals; hit your limit; rate limit; too many requests; overloaded"}}\n' "$FRESH" > "$l1"
out=$("$under_test" --transcript "$l1" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP131 (a): attachment instruction text -- 0 events, silent" 0 \
    || report "LOOP131 (a): got rc=$rc out=<<<$out>>>" 1

# (b) assistant prose discussing the advisory (no flag) -> silent.
l2="$scratch/l131-prose.jsonl"
{
    textrow "$FRESH" "the advisory said throttle=7 unavailable=9 back off NOW because of 429 overloaded"
    textrow "$FRESH" "HTTP 429 too many requests overloaded you have hit your limit"
    textrow "$FRESH" "HTTP 429 too many requests"
} > "$l2"
out=$("$under_test" --transcript "$l2" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP131 (b): assistant prose, no isApiErrorMessage -- 0 events, silent" 0 \
    || report "LOOP131 (b): got rc=$rc out=<<<$out>>>" 1

# (c) user tool_result quoting this probe's fixture strings (escaped JSON) -> silent.
l3="$scratch/l131-toolresult.jsonl"
printf '{"timestamp":"%s","type":"user","message":{"content":[{"type":"tool_result","content":"{\\"isApiErrorMessage\\":true,\\"apiErrorStatus\\":429} overloaded HTTP 429 too many requests"}]}}\n' "$FRESH" > "$l3"
printf '{"timestamp":"%s","type":"user","message":{"content":[{"type":"tool_result","content":"too many requests"}]},"toolUseResult":"overloaded"}\n' "$FRESH" >> "$l3"
out=$("$under_test" --transcript "$l3" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP131 (c): tool_result quoting fixtures -- 0 events, silent" 0 \
    || report "LOOP131 (c): got rc=$rc out=<<<$out>>>" 1

# (c2) TYPE-rule mutation target: a user/attachment record that even carries a
# raw top-level flag is excluded; the same record typed assistant counts.
l3b="$scratch/l131-usertype.jsonl"
{
    printf '{"timestamp":"%s","type":"user","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$FRESH"
    printf '{"timestamp":"%s","type":"attachment","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$FRESH"
} > "$l3b"
out=$("$under_test" --transcript "$l3b" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP131 (c2): flagged user/attachment records never count -- silent" 0 \
    || report "LOOP131 (c2): got rc=$rc out=<<<$out>>>" 1
l3c="$scratch/l131-assistanttype.jsonl"
printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$FRESH" > "$l3c"
out=$("$under_test" --transcript "$l3c" --threshold 1 2>&1)
printf '%s' "$out" | grep -q 'throttle=1 unavailable=0' \
    && report "LOOP131 (c2): same record typed assistant counts, throttle=1" 0 || report "LOOP131 (c2): got <<<$out>>>" 1

# (d) three genuine structured records (429, 529, 429) -> fires with split.
l4="$scratch/l131-genuine.jsonl"
{
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":429,"message":{"content":[{"type":"text","text":"API Error: Rate limited"}]}}\n' "$FRESH"
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":529,"message":{"content":[{"type":"text","text":"API Error: Overloaded"}]}}\n' "$FRESH"
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":429,"message":{"content":[{"type":"text","text":"API Error: Rate limited"}]}}\n' "2026-10-04T11:59:00Z"
} > "$l4"
out=$("$under_test" --transcript "$l4" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=2 unavailable=1, newest 1 min ago -- back off NOW'; then
    report "LOOP131 (d): 3 structured error records (429, 529, 429) -- fires, throttle=2 unavailable=1" 0
else
    report "LOOP131 (d): got rc=$rc out=<<<$out>>>" 1
fi

# (d2) a record shaped like a real one (flag after other keys, a usage-limit
# text that the phrase regexes do not match): classed by apiErrorStatus 429.
l4b="$scratch/l131-realshape.jsonl"
printf '{"parentUuid":"p","isSidechain":false,"type":"assistant","uuid":"u","timestamp":"%s","message":{"content":[{"type":"text","text":"You'"'"'ve hit your weekly limit"}]},"error":"rate_limit","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$FRESH" > "$l4b"
out=$("$under_test" --transcript "$l4b" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=1 unavailable=0' \
    && report "LOOP131 (d2): real-shaped 429 record (weekly limit text) counts as throttle" 0 \
    || report "LOOP131 (d2): got rc=$rc out=<<<$out>>>" 1

# (e) mixed: 3 structured + many text mentions -> text adds nothing.
l5="$scratch/l131-mixed.jsonl"
cp "$l4" "$l5"; cat "$l2" "$l1" "$l3" >> "$l5"
out=$("$under_test" --transcript "$l5" 2>&1)
printf '%s' "$out" | grep -q 'throttle=2 unavailable=1' \
    && report "LOOP131 (e): text mentions beside real records add nothing" 0 || report "LOOP131 (e): got <<<$out>>>" 1

# (f) malformed JSON line + flag-looking garbage: no crash, silent.
l6="$scratch/l131-malformed.jsonl"
printf '%s\n' '{"isApiErrorMessage":tru' 'not json at all 429' '{"type":"assistant"' > "$l6"
out=$("$under_test" --transcript "$l6" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP131 (f): malformed JSON lines -- silent, exit 0" 0 \
    || report "LOOP131 (f): got rc=$rc out=<<<$out>>>" 1

# --- LOOP133: an authentication failure is not backpressure -----------------
# (g) one 403 authentication_failed record ("Please run /login") at
# --threshold 1: no back-off advice (it is left out of the count).
l7="$scratch/l133-auth403.jsonl"
printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":403,"error":"authentication_failed","message":{"content":[{"type":"text","text":"Please run /login"}]}}\n' "$FRESH" > "$l7"
out=$("$under_test" --transcript "$l7" --threshold 1 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP133 (g): 403 authentication_failed at --threshold 1 -- silent, no back-off advice" 0 \
    || report "LOOP133 (g): got rc=$rc out=<<<$out>>>" 1

# (g2) 401, an authentication_failed error with no status, and a status-only 403:
# three auth records at the default threshold stay silent (nothing to honour).
l7b="$scratch/l133-auth3.jsonl"
{
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":401,"error":"authentication_failed"}\n' "$FRESH"
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"error":"authentication_failed","message":{"content":[{"type":"text","text":"Please run /login"}]}}\n' "$FRESH"
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":403}\n' "$FRESH"
} > "$l7b"
out=$("$under_test" --transcript "$l7b" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "LOOP133 (g2): three auth records (401, status-less, 403) at the default threshold -- silent" 0 \
    || report "LOOP133 (g2): got rc=$rc out=<<<$out>>>" 1

# (g3) an auth record beside a 429 and a 529: only the two real ones count.
l7c="$scratch/l133-mixed.jsonl"
{
    cat "$l7"
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":429}\n' "$FRESH"
    printf '{"timestamp":"%s","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":529}\n' "$FRESH"
} > "$l7c"
out=$("$under_test" --transcript "$l7c" --threshold 2 2>&1); rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'throttle=1 unavailable=1' \
    && report "LOOP133 (g3): 429 + 529 unchanged beside an auth record -- throttle=1 unavailable=1" 0 \
    || report "LOOP133 (g3): got rc=$rc out=<<<$out>>>" 1
out=$("$under_test" --transcript "$l7c" --threshold 3 2>&1)
[ -z "$out" ] && report "LOOP133 (g3): the auth record does not lift the count to a threshold of 3" 0 \
    || report "LOOP133 (g3): threshold 3 got <<<$out>>>" 1

# mutation probes: deleting a rule's line must fail the case that pins it.
mut() { # <name> <awk-line-fragment> <fixture>
    m="$scratch/mut-$1.sh"
    grep -v -F "$2" "$under_test" > "$m"; chmod +x "$m"
    if cmp -s "$m" "$under_test"; then report "LOOP131 mutation $1: fragment not found" 1; return; fi
    mout=$("$m" --transcript "$3" --threshold 1 2>&1)
    # pin the REASON: the mutant must print the throttle/unavailable advisory
    printf '%s' "$mout" | grep -q 'api backpressure (last 15 min): ' \
        && report "LOOP131 mutation $1: deleting the rule makes the fixture fire (rule is pinned)" 0 \
        || report "LOOP131 mutation $1: fixture still silent without the rule: <<<$mout>>>" 1
}
mut struct 'if (line !~ re_err) next' "$l2"
mut type 'if (line ~ re_notype) next' "$l3b"
mut self 'if (line ~ re_self) next' "$t14"
mut auth 'if (low ~ re_auth) next' "$l7"

echo
# --- LOOP707: one row per event of the transcript, whatever the warning says --------------------------------------
work="$scratch/work"
make_fixture_repo "$work" '{"enabled": true, "gate": {"test": "scripts/gate.sh --all"}}'
# call <id> <tool> <input json>, result <id> <content> <toolUseResult json> [<is_error>], api <n> <status>, feedback <n> <text>; u <n>: the uuid of such a row
call() { printf '{"isSidechain":false,"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"%s","name":"%s","input":%s}]},"uuid":"c-%s","timestamp":"2026-10-04T11:00:00.250Z"}\n' "$1" "$2" "$3" "$1"; }
result() { printf '{"isSidechain":false,"type":"user","message":{"role":"user","content":[{"tool_use_id":"%s","type":"tool_result","content":"%s","is_error":%s}]},"uuid":"r-%s","timestamp":"%s","toolUseResult":%s}\n' "$1" "$2" "${4:-false}" "$1" "${AT:-2026-10-04T11:58:00.750Z}" "$3"; }
u() { printf '0a1b2c3d-0000-4000-8000-%012d' "$1"; }
api() { printf '{"type":"assistant","uuid":"%s","timestamp":"2026-10-04T11:58:00.001Z","message":{"role":"assistant","content":[{"type":"text","text":"API Error"}]},"isApiErrorMessage":true,"apiErrorStatus":%s}\n' "$(u "$1")" "$2"; }
feedback() { printf '{"type":"user","isMeta":true,"message":{"role":"user","content":"Stop hook feedback:\\n%s"},"uuid":"%s","timestamp":"2026-10-04T11:58:00.001Z"}\n' "$2" "$(u "$1")"; }
scan() { (cd "$work" && LOOP_TELEMETRY_LOG="$log" "$under_test" --transcript "$1" 2>&1); }
rows() { grep -c "\"event\":\"$1\"${2:-}" "$log" 2>/dev/null || true; }
lines() { grep -c . "$log" 2>/dev/null || true; }
is() { [ "$2" = "$3" ]; report "$1 (want [$3], got [$2])" $?; }

log="$scratch/quota.jsonl"; f="$scratch/quota-t.jsonl"
{ api 1 429; api 2 529; } > "$f"
out=$(scan "$f"); rc=$?
is "quota: below the limit the warning stays silent, exit 0" "$rc/$out" "0/"
is "quota: one 429 is one api_throttle row, at the time of the answer" "$(grep api_throttle "$log")" '{"ts":"2026-10-04T11:58:00Z","event":"api_throttle","id":"'"$(u 1)"'"}'
is "quota: one 529 is one api_unavailable row" "$(rows api_unavailable)" 1
scan "$f" >/dev/null
is "once: a second stop over the same transcript adds nothing" "$(lines)" 2
{ api 3 401; api 4 400; } > "$scratch/quota-t4.jsonl"
scan "$scratch/quota-t4.jsonl" >/dev/null
is "quota: a login failure and a refused request are no quota rows" "$(lines)" 2
{ api 1 429; api 9 429; api 10 429; } > "$scratch/quota-t2.jsonl"
out=$(scan "$scratch/quota-t2.jsonl")
is "once: another session that carries the same answer adds only its own" "$(rows api_throttle)" 3
case "$out" in *"throttle=3 unavailable=0"*) report "quota: the warning still fires at 3" 0 ;; *) report "quota: the warning still fires at 3 [$out]" 1 ;; esac
LOOP_TELEMETRY_LOG="$scratch/no-id.jsonl" "$under_test" --transcript "$t17" >/dev/null 2>&1
is "quota: an answer without a uuid has no identity and gets no row" "$(cat "$scratch/no-id.jsonl" 2>/dev/null)" ""
early="$scratch/quota-early.jsonl"
{ api 20 429; i=0; while [ "$i" -lt 600 ]; do printf '{"type":"user"}\n'; i=$((i + 1)); done; } > "$early"
scan "$early" >/dev/null
is "quota: an answer before the warning's 500 lines still gets its row" "$(rows api_throttle ".*$(u 20)")" 1
(cd "$work" && LOOP_TELEMETRY_LOG="$scratch/old.jsonl" LOOP_TELEMETRY_RETAIN_DAYS=1 "$under_test" --transcript "$f") >/dev/null 2>&1
is "retention: an answer older than the stream keeps is not written again" "$(cat "$scratch/old.jsonl" 2>/dev/null)" ""

log="$scratch/bg.jsonl"; f="$scratch/bg-t.jsonl"
bg='"stdout":"","stderr":"","interrupted":false,"backgroundTaskId":"b1"'
{
    call toolu_t1 Bash '{"command":"cd /x && scripts/gate.sh --all"}'; result toolu_t1 "moved" "{$bg,\"timedOutAfterMs\":120000}"
    call toolu_t2 Bash '{"command":"sleep 9"}'; result toolu_t2 "moved" "{$bg,\"backgroundedToDeliverMessage\":true}"
    result toolu_t3 "moved" "{$bg,\"timedOutAfterMs\":600000}"
    call toolu_t4 Bash '{"command":"sleep 9","run_in_background":true}'; result toolu_t4 "started" "{$bg}"
    call toolu_t5 Bash '{"command":"sleep 9"}'; result toolu_t5 "moved" "{$bg,\"backgroundedByUser\":true}"
    call toolu_t6 Bash '{"command":"sleep 9"}'; result toolu_t6 "moved" "{$bg,\"backgroundedToDeliverMessage\":{\"new\":1}}"
    call toolu_t7 Bash '{"command":"cat x"}'; result toolu_t7 '{\"backgroundTaskId\":\"b\",\"timedOutAfterMs\":1}' '{"stdout":"{\"backgroundTaskId\":\"b\",\"timedOutAfterMs\":1}"}'
} > "$f"
scan "$f" >/dev/null; scan "$f" >/dev/null
is "background: the time limit, and it was the gate" "$(grep '"id":"toolu_t1"' "$log")" '{"ts":"2026-10-04T11:58:00Z","event":"background_move","id":"toolu_t1","kind":"time_limit","gate":"yes"}'
is "background: moved to deliver a message, not the gate" "$(grep -c '"id":"toolu_t2","kind":"message","gate":"no"}' "$log")" 1
is "background: a call that was not read leaves the gate unknown" "$(grep -c '"id":"toolu_t3","kind":"time_limit","gate":"unknown"}' "$log")" 1
is "background: asked for, by the person, of an unknown shape or quoted: no row; once per move" "$(lines)" 3
{
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_t8","name":"Bash","input":{"command":"sleep 9"}},{"type":"tool_use","id":"toolu_t9","name":"Bash","input":{"command":"scripts/gate.sh --all"}}]},"uuid":"c-8","timestamp":"2026-10-04T11:00:00.250Z"}\n'
    result toolu_t8 "moved" "{$bg,\"timedOutAfterMs\":120000}"; result toolu_t9 "moved" "{$bg,\"timedOutAfterMs\":120000}"
} > "$scratch/bg-two.jsonl"
scan "$scratch/bg-two.jsonl" >/dev/null
is "background: two calls in one row, only the second is the gate" "$(sed -n 's/.*"id":"\(toolu_t[89]\)".*"gate":"\([a-z]*\)".*/\1=\2/p' "$log" | tr '\n' ' ')" "toolu_t8=no toolu_t9=yes "
# the first stop after an update may find many moves: the transcript and the config are read once for all of them
log="$scratch/bg-many.jsonl"; i=0
while [ "$i" -lt 60 ]; do
    call "toolu_m$i" Bash '{"command":"scripts/gate.sh --all"}'; result "toolu_m$i" "moved" "{$bg,\"timedOutAfterMs\":120000}"; i=$((i + 1))
done > "$scratch/bg-many-t.jsonl"
mkdir -p "$scratch/count-bin"
printf '#!/bin/bash\necho "$*" >> "%s"\nexec /bin/cat "$@"\n' "$scratch/count-cat" > "$scratch/count-bin/cat"; chmod +x "$scratch/count-bin/cat"
(PATH="$scratch/count-bin:$PATH"; export PATH; scan "$scratch/bg-many-t.jsonl") >/dev/null
is "background: 60 new moves get their rows" "$(rows background_move '.*"gate":"yes"')" 60
is "background: one read for the events and one for the gate of all 60 moves" "$(grep -c 'bg-many-t' "$scratch/count-cat")" 2

log="$scratch/refusal.jsonl"; f="$scratch/refusal-t.jsonl"
no='"Error: refused"'
{
    result toolu_t1 'PreToolUse:Bash hook error: [\"${CLAUDE_PLUGIN_ROOT}/hooks/guard-push-protected.sh\"]: BLOCKED git push --force /Users/planted-account/x' "$no" true
    result toolu_t2 'PreToolUse:Read hook error: [\"/opt/planted-dir/hooks/context-guard.sh\" pre]: too big' "$no" true
    result toolu_t3 'PreToolUse:Bash hook error: [/home/x/hooks/their-own.sh]: no' "$no" true
    result toolu_t4 'the log says PreToolUse:Bash hook error: [\"/x/hooks/guard-redact.sh\"]: no' "$no" true
    result toolu_t5 'PreToolUse:Bash hook error: [\"/x/hooks/guard-redact.sh\"]: no' "$no" false
    result toolu_t6 'PreToolUse:Bash hook error: BLOCKED without a hook' "$no" true
    # as the client writes it for a hook of a plugin: the number of the hook, then what the hook said, then the plugin
    result toolu_t8 'PreToolUse:Bash hook error: [command hook 11]: [guard-commit-branch] BLOCKED: planted text\n\nThis hook comes from the maxine-agents@example plugin.' "$no" true
    result toolu_t9 'PreToolUse:Bash hook error: [command hook 2]: [planted-hook] no' "$no" true
    feedback 1 '[check-still-actionable] pull-mode is ON and there is still actionable work.'
    feedback 2 '[\"${CLAUDE_PLUGIN_ROOT}/hooks/check-still-actionable.sh\"]: more work'
    feedback 3 '[~/.claude/my-stop.sh]: more work'
} > "$f"
scan "$f" >/dev/null; scan "$f" >/dev/null
is "refusal: a guard's refusal" "$(grep '"id":"toolu_t1"' "$log")" '{"ts":"2026-10-04T11:58:00Z","event":"hook_refusal","id":"toolu_t1","hook":"guard-push-protected","class":"branch"}'
is "refusal: a hook that is registered with an argument" "$(grep -c '"id":"toolu_t2","hook":"context-guard","class":"context"}' "$log")" 1
is "refusal: a refused stop, in both spellings" "$(rows hook_refusal '.*"hook":"check-still-actionable","class":"stop"')" 2
is "refusal: the name from the guard's own prefix" "$(grep -c '"id":"toolu_t8","hook":"guard-commit-branch","class":"branch"}' "$log")" 1
is "refusal: a hook that is not the plugin's is named other" "$(rows hook_refusal '.*"hook":"other","class":"other"}')" 4
is "refusal: a quote and a call that ran are none; once per refusal" "$(lines)" 9
# a refusal may open with notes of the plugin before the hook speaks: the migration notice, the gate's pending notes
log="$scratch/notes.jsonl"
{
    result toolu_n1 'PreToolUse:Bash hook error: [command hook 13]: maxine-agents: reading the old folder; move it\n[guard-redact] BLOCKED: no' "$no" true
    result toolu_n2 'PreToolUse:Bash hook error: [command hook 4]: [gate] stamp SHA aaa != HEAD bbb, but all intervening commits match gate.docOnlyGlobs\n[gate] coverage stamp SHA aaa != HEAD bbb\nPre-PR gate: the review panel is not clean' "$no" true
    result toolu_n3 'PreToolUse:Read hook error: [command hook 5]: maxine-agents: reading the old config; rename it\nThis read would put all of big.log (about 3 MB) into this conversation' "$no" true
    result toolu_n4 'PreToolUse:Read hook error: [command hook 5]: maxine-agents: reading the old config; rename it\nThis session has already read about 2 MB' "$no" true
    result toolu_n5 'PreToolUse:Bash hook error: [/home/x/hooks/their-own.sh]: no\n[guard-redact] is quoted here' "$no" true
    feedback 41 'maxine-agents: reading the old config; rename it\n[check-still-actionable] pull-mode is ON'
} > "$scratch/notes-t.jsonl"
scan "$scratch/notes-t.jsonl" >/dev/null
is "refusal: behind a note the hook keeps its name; another's hook that quotes one stays other" \
    "$(sed 's/.*"hook":"\([^"]*\)","class":"\([^"]*\)".*/\1=\2/' "$log" 2>/dev/null | tr '\n' ' ')" "guard-redact=redact check-pre-pr=pr context-guard=context context-guard=context other=other check-still-actionable=stop "
log="$scratch/refusal.jsonl"
missing=""; seen=0
for h in "$repo_root"/plugins/maxine-agents/hooks/*.sh; do
    n=$(basename "$h" .sh)
    grep -q 'exit 2' "$h" || continue
    awk -v h="/hooks/$n.sh" '/^    "[A-Za-z]+": \[/ { ev = $1 } index($0, h) && (ev ~ /PreToolUse/ || ev ~ /"Stop"/) { f = 1 } END { exit !f }' "$repo_root/plugins/maxine-agents/hooks/hooks.json" || continue
    seen=$((seen + 1))
    case "$n" in check-pre-pr) says="Pre-PR gate" ;; context-guard) says='"This session has already read about' ;; *) says="[$n]" ;; esac
    grep -qF -- "$says" "$h" || missing="$missing $n(does-not-say-so)"
    result "toolu_h_${n//-/_}" "PreToolUse:Bash hook error: [command hook 3]: ${says#\"} ..." "$no" true > "$scratch/one.jsonl"
    scan "$scratch/one.jsonl" >/dev/null
    grep -q "\"hook\":\"$n\",\"class\":\"[a-z_]*\"" "$log" 2>/dev/null || missing="$missing $n"
done
[ "$seen" -ge 10 ] && [ -z "$missing" ]; report "refusal: every hook that can refuse has a class ($seen hooks; without one:${missing:- none})" $?

log="$scratch/wait.jsonl"; f="$scratch/wait-t.jsonl"
{
    call toolu_q1 AskUserQuestion '{"questions":[{"question":"planted-question?"}]}'; AT=2026-10-04T22:00:00.750Z result toolu_q1 "answered" '{"answers":{}}'
    call toolu_q2 ExitPlanMode '{"plan":"p"}'; AT=2026-10-04T11:01:00.000Z result toolu_q2 "rejected" '"User rejected tool use"' true
    call toolu_q3 AskUserQuestion '{"questions":[]}'
} > "$f"
scan "$f" >/dev/null; scan "$f" >/dev/null
is "wait: the answer after 11 hours" "$(grep '"id":"toolu_q1"' "$log")" '{"ts":"2026-10-04T22:00:00Z","event":"wait_on_user_end","id":"toolu_q1","kind":"question","waited_s":39600}'
is "wait: a plan that was turned down ends the wait too" "$(grep -c '"id":"toolu_q2","kind":"approval","waited_s":60}' "$log")" 1
is "wait: a question without an answer has no end; once per answer" "$(lines)" 2

# text of a tool's input or answer never becomes a row or an id
log="$scratch/shape.jsonl"
{
    call toolu_p1 Bash '{"uuid":"db01-prod-planted-internal","isApiErrorMessage":true,"apiErrorStatus":429}'
    call toolu_p2 Bash '{"uuid":"0a1b2c3d-0000-4000-8000-00000000aaaa","isApiErrorMessage":true,"apiErrorStatus":429}'
    call toolu_p3 Bash '{"tool_use_id":"ghp_plantedFAKEfake0123456789","backgroundTaskId":"b","timedOutAfterMs":1}'
    call toolu_p4 Bash '{"tool_use_id":"toolu_planted4","backgroundTaskId":"b","timedOutAfterMs":1}'
    call toolu_p5 Bash '{"tool_use_id":"toolu_planted5","is_error":true,"content":"PreToolUse:Bash hook error: [command hook 1]: [guard-redact] no"}'
    printf '{"type":"assistant","uuid":"db01-prod-planted-internal","timestamp":"2026-10-04T11:58:00.001Z","message":{"role":"assistant","content":[]},"isApiErrorMessage":true,"apiErrorStatus":429}\n'
    result ghp_plantedFAKEfake0123456789 "moved" "{$bg,\"timedOutAfterMs\":1}"
    result "toolu_planted-host.example" "moved" "{$bg,\"timedOutAfterMs\":1}"
    result "toolu_planted$(printf '%064d' 0)" "moved" "{$bg,\"timedOutAfterMs\":1}"
    result "" "moved" "{$bg,\"timedOutAfterMs\":1}"
} > "$scratch/shape-t.jsonl"
out=$(scan "$scratch/shape-t.jsonl")
is "privacy: a tool's input, and an id that is not a uuid or a tool id, give no row" "$out$(cat "$log" 2>/dev/null)" ""

log="$scratch/id-length.jsonl"
for n in 29 30 31; do result "toolu_$(printf "%0${n}d" 0)" "moved" "{$bg,\"timedOutAfterMs\":1}"; done > "$scratch/id-length-t.jsonl"
scan "$scratch/id-length-t.jsonl" >/dev/null
is "id: a tool id of 35, 36 and 37 characters, and 36 is not only a uuid's length" "$(rows background_move)" 3

log="$scratch/other-error.jsonl"
printf '{"type":"assistant","uuid":"%s","timestamp":"2026-10-04T11:58:00.001Z","message":{"role":"assistant","content":[{"type":"text","text":"Prompt is too long"}]},"isApiErrorMessage":true}\n' "$(u 50)" > "$scratch/other-error-t.jsonl"
scan "$scratch/other-error-t.jsonl" >/dev/null
is "quota: an error that is neither a quota nor an overload gets no row" "$(cat "$log" 2>/dev/null)" ""

# --- the reader never holds up a stop ---
# cpu_ms <transcript> <stream>: the CPU time of one reading, cut off after 20 s
cpu_ms() {
    (cd "$work" && LOOP_TELEMETRY_LOG="$2" /bin/bash -c '. "$3"; devloop_bounded 20 "$1" --transcript "$2" >/dev/null 2>&1; times' _ "$under_test" "$1" "$repo_root/plugins/maxine-agents/lib/bounded.sh") | sed -n 2p \
        | awk '{ t = 0; for (i = 1; i <= NF; i++) { split($i, a, "m"); sub(/s$/, "", a[2]); t += a[1] * 60 + a[2] } print int(t * 1000) }'
}
awk 'BEGIN { for (i = 0; i < 74000; i++) printf "%s{\"type\":\"tool_use\",\"id\":\"a\",\"name\":\"AskUserQuestion\"}", (i ? "," : "") }' > "$scratch/marks"
for who in assistant user; do
    {
        printf '{"type":"%s","message":{"role":"%s","content":[' "$who" "$who"; cat "$scratch/marks"; printf ']},"uuid":"%s","timestamp":"2026-10-04T11:58:00.001Z"}\n' "$(u 60)"
        api 61 429
    } > "$scratch/marks-$who.jsonl"
    ms=$(cpu_ms "$scratch/marks-$who.jsonl" "$scratch/marks-$who-rows.jsonl"); case "$ms" in ''|*[!0-9]*) ms=999999 ;; esac
    [ "$ms" -lt 5000 ] && [ "$(grep -c . "$scratch/marks-$who-rows.jsonl" 2>/dev/null)" = 1 ]
    report "time: one row of 4 MB of the $who with 74000 questions: ${ms} ms CPU < 5000, and the event behind it is written" $?
done
mkdir -p "${scratch:?}/slow-bin"
printf '#!/bin/bash\n/bin/sleep 25\n' > "$scratch/slow-bin/cat"; chmod +x "$scratch/slow-bin/cat"
log="$scratch/slow.jsonl"; t0=$SECONDS
out=$(PATH="$scratch/slow-bin:$PATH"; export PATH; scan "$scratch/quota-t2.jsonl"); rc=$?
[ "$rc/$out" = "0/check-api-throttle: the reading was ended after 5 s; a warning or rows may be missing" ] && [ ! -e "$log" ] && [ $((SECONDS - t0)) -lt 20 ]; report "time: a reading that hangs ends by itself, exit 0, no row, and says so on stderr ($((SECONDS - t0)) s, rc $rc, [$out])" $?

# --- one writer at a time ---
i=100; while [ "$i" -lt 120 ]; do api "$i" 429; i=$((i + 1)); done > "$scratch/race-t.jsonl"
twice=""
for r in 1 2 3 4 5; do
    log="$scratch/race-$r.jsonl"
    scan "$scratch/race-t.jsonl" >/dev/null & p1=$!
    scan "$scratch/race-t.jsonl" >/dev/null & p2=$!
    wait "$p1" "$p2"
    [ "$(lines)/$(sort "$log" | uniq | grep -c .)" = 20/20 ] || twice="$twice $r:$(lines)"
done
is "lock: two readers of one transcript at the same time, five times: every event once" "$twice" ""
lock_of() { printf '%s' "${log%.jsonl}.lock.jsonl"; }
log="$scratch/held.jsonl"; mkdir "$(lock_of)"
scan "$scratch/race-t.jsonl" >/dev/null
is "lock: who does not get it writes nothing" "$(lines)" ""
rmdir "$(lock_of)"; scan "$scratch/race-t.jsonl" >/dev/null
is "lock: and the next stop catches up, and leaves no lock behind" "$(lines)$(ls -d "$(lock_of)" 2>/dev/null)" 20
log="$scratch/stale.jsonl"; mkdir "$(lock_of)"; touch -t 202001010000 "$(lock_of)"
scan "$scratch/race-t.jsonl" >/dev/null
is "lock: one that a killed process left is taken over" "$(lines)$(ls -d "$(lock_of)" 2>/dev/null)" 20

# --- probes.apiThrottle: false, in the way the scheduler calls the reader: the warning is its sensor, the rows stop ---
make_fixture_repo "$scratch/knob" '{"enabled": true, "probes": {"apiThrottle": false}}'
log="$scratch/knob.jsonl"
out=$(cd "$scratch/knob" && LOOP_TELEMETRY_LOG="$log" /bin/bash "$under_test" --transcript "$scratch/quota-t2.jsonl" --minutes 15 2>/dev/null)
case "$out" in "api backpressure"*) rc=0 ;; *) rc=1 ;; esac
is "knob: probes.apiThrottle false keeps the scheduler's sensor and writes no row" "$rc/$(cat "$log" 2>/dev/null)" "0/"

leaks=$(cat "$scratch/quota.jsonl" "$scratch/bg.jsonl" "$scratch/refusal.jsonl" "$scratch/notes.jsonl" "$scratch/wait.jsonl" | grep -cE 'planted|/|push --force|sleep|gate\.sh|BLOCKED|API Error')
is "privacy: no path, command, account name, question or error text in any row" "$leaks" 0

# a write that cannot happen changes nothing: the same line and exit code, and no file
f="$scratch/quota-t2.jsonl"; want=$(scan "$f")
: > "$scratch/a-file"
out=$(cd "$work" && LOOP_TELEMETRY_LOG="$scratch/a-file/rows.jsonl" "$under_test" --transcript "$f" 2>&1); is "failed write: the same warning, exit 0" "$?/$out" "0/$want"
printf 'x' > "$scratch/ro.jsonl"; chmod 400 "$scratch/ro.jsonl"
out=$(cd "$work" && LOOP_TELEMETRY_LOG="$scratch/ro.jsonl" "$under_test" --transcript "$f" 2>&1); is "failed write: a read-only stream, the same warning, exit 0" "$?/$out" "0/$want"
mkdir -p "${scratch:?}/alone"; cp "$under_test" "${scratch:?}/alone/probe.sh"
out=$("$scratch/alone/probe.sh" --transcript "$f" 2>&1); is "missing helper: the same warning, exit 0" "$?/$out" "0/$want"
make_fixture_repo "$scratch/bare"
out=$(cd "$scratch/bare" && LOOP_TELEMETRY_LOG="" "$under_test" --transcript "$f" 2>&1); is "no init: the same warning, exit 0" "$?/$out" "0/$want"
is "no init: no file" "$(ls -d "$scratch/bare/.claude" 2>/dev/null)$(git -C "$scratch/bare" status --porcelain)" ""

if [ "$fail" -eq 0 ]; then
    echo "check-api-throttle: all checks passed"
    exit 0
else
    echo "check-api-throttle: $fail check(s) FAILED"
    exit 1
fi
