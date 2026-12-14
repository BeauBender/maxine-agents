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

# --- 13. AI-team V2: a firing advisory ALSO persists api_throttle /
# api_unavailable loop-telemetry events (with counts); a below-threshold
# scan persists nothing. LOOP_TELEMETRY_LOG keeps the scratch hermetic.
t13_log="$scratch/t13-telemetry.jsonl"
out=$(LOOP_TELEMETRY_LOG="$t13_log" "$under_test" --transcript "$t12" --window 500 2>&1); rc=$?
if grep -q '"event":"api_throttle"' "$t13_log" 2>/dev/null \
    && grep -q '"count":2' "$t13_log" 2>/dev/null \
    && grep -q '"event":"api_unavailable"' "$t13_log" 2>/dev/null \
    && grep -q '"count":1' "$t13_log" 2>/dev/null; then
    report "V2: firing advisory persists api_throttle count=2 + api_unavailable count=1" 0
else
    report "V2: expected persisted throttle/unavailable events (got: $(cat "$t13_log" 2>/dev/null))" 1
fi

t13_quiet="$scratch/t13-quiet.jsonl"
out=$(LOOP_TELEMETRY_LOG="$t13_quiet" "$under_test" --transcript "$t12" --window 5 --threshold 1 2>&1); rc=$?
[ ! -e "$t13_quiet" ] \
    && report "V2: a silent (below-threshold) scan persists nothing" 0 \
    || report "V2: below-threshold scan must not write events (got: $(cat "$t13_quiet"))" 1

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

# 23. the persisted telemetry rows carry the freshness bound too.
t23_log="$scratch/t23-telemetry.jsonl"
LOOP_TELEMETRY_LOG="$t23_log" "$under_test" --transcript "$t17" >/dev/null 2>&1
grep -q '"minutes":"\{0,1\}15' "$t23_log" 2>/dev/null \
    && report "LOOP115: api_throttle telemetry row records minutes=15" 0 \
    || report "LOOP115: telemetry row lacks minutes (got: $(cat "$t23_log" 2>/dev/null))" 1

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
if [ "$fail" -eq 0 ]; then
    echo "check-api-throttle: all checks passed"
    exit 0
else
    echo "check-api-throttle: $fail check(s) FAILED"
    exit 1
fi
