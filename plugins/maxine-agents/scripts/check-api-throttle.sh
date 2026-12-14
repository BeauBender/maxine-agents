#!/bin/bash
# scripts/check-api-throttle.sh: Advisory Stop-hook probe: scans a
# trailing window of the current session's transcript JSONL for API
# backpressure markers (usage/rate limits => api_throttle; overloaded / 5xx /
# stream errors => api_unavailable) and, when the combined count in the
# window reaches a threshold, prints ONE advisory line nudging the loop to
# back off (pause fan-out, drop concurrency, serialize xcodebuild/MCP).
#
# Output contract: reads --transcript <path> (or a positional arg, or
# $MAXINE_AGENTS_TRANSCRIPT). Prints AT MOST one line to stdout and ALWAYS exits 0.
# SILENT on a missing/empty/unreadable transcript, or a below-threshold
# count. Uses `tail -n <window>` so it never slurps a multi-GB transcript.
# Selftest: tests/check-api-throttle.sh
set -u

transcript="${MAXINE_AGENTS_TRANSCRIPT:-}"
threshold="${MAXINE_AGENTS_API_THROTTLE_THRESHOLD:-3}"
window="${MAXINE_AGENTS_API_THROTTLE_WINDOW:-500}"
minutes="${MAXINE_AGENTS_API_THROTTLE_MINUTES:-15}"
max_bytes="${MAXINE_AGENTS_API_THROTTLE_MAX_BYTES:-4194304}"
now_seam="${MAXINE_AGENTS_API_THROTTLE_NOW:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --transcript) transcript="${2:-}"; shift 2 ;;
        --threshold)  threshold="${2:-}"; shift 2 ;;
        --window)     window="${2:-}"; shift 2 ;;
        --minutes)    minutes="${2:-}"; shift 2 ;;
        --max-bytes)  max_bytes="${2:-}"; shift 2 ;;
        --now)        now_seam="${2:-}"; shift 2 ;;
        *)            transcript="$1"; shift ;;
    esac
done

[ -n "$transcript" ] || exit 0
[ -f "$transcript" ] || exit 0
[ -r "$transcript" ] || exit 0

# A malformed override must never crash the Stop hook: non-integer or
# non-positive threshold/window fall back to the defaults.
case "$threshold" in ''|*[!0-9]*) threshold=3 ;; esac
case "$window" in ''|*[!0-9]*) window=500 ;; esac
[ "$threshold" -lt 1 ] && threshold=3
[ "$window" -lt 1 ] && window=500
case "$minutes" in ''|*[!0-9]*) minutes=15 ;; esac
case "$max_bytes" in ''|*[!0-9]*) max_bytes=4194304 ;; esac
[ "$minutes" -lt 1 ] && minutes=15
[ "$max_bytes" -lt 1 ] && max_bytes=4194304

# BSD-ERE-safe marker sets (lockstep with analyze.mjs; no \b).
throttle_re="you'?ve hit your limit|usage limit reached|rate[ -]?limit(ed|ing)?([^a-zA-Z]|\$)|too many requests|(^|[^0-9])429([^0-9]|\$)"
unavailable_re="overloaded|(^|[^0-9])529([^0-9]|\$)|service unavailable|internal server error|stream error|api error"
# structured-status matchers (raw substring on the JSONL line text).
status_429_re='"apiErrorStatus"[[:space:]]*:[[:space:]]*429([^0-9]|$)'
status_num_re='"apiErrorStatus"[[:space:]]*:[[:space:]]*[0-9]'
is_err_re='"isApiErrorMessage"[[:space:]]*:[[:space:]]*true'
# An authentication failure is not backpressure -- status 401/403, error
# "authentication_failed", or the "Please run /login" text. Matched on the
# lowercased line, left out of BOTH counts (see rule AUTH below).
auth_re='"apiErrorStatus"[[:space:]]*:[[:space:]]*(401|403)([^0-9]|$)|authentication_failed|please run /login'

# self-authored SHAPES this probe must never count -- its own
# advisory prefix, the Stop hook's own feedback tag, or a loop-telemetry
# ledger row this same probe emits (mirrors loop-telemetry.sh's `emit`
# JSON key order: `"event":"api_throttle"` / `"event":"api_unavailable"`,
# no space after the colon). Matched BEFORE any real-error classification,
# so a self-authored line is skipped even when it also carries a
# real-looking phrase (a quoted-back advisory, or a held claim id like
# "<id>-a" landing next to unrelated prose).
self_shape_re='api backpressure \(last |\[check-still-actionable\]|"event":"api_(throttle|unavailable)"'

# Records of these top-level types are never API errors.
notype_re='"type"[[:space:]]*:[[:space:]]*"(user|attachment)"'

# ONE awk pass over a bounded tail of the transcript classifies each
# row AND tests its own timestamp against the freshness bound -- no per-row
# forks (the old loop ran six greps per candidate row). Regexes travel via the
# environment (ENVIRON), never -v, so awk does not reinterpret their escapes.
#
# READ BOUND: at most --max-bytes (default 4 MiB) from the end of the file,
# then at most --window lines of that. When the byte cut lands mid-row the
# partial first row is dropped. A 50 MB transcript therefore costs one 4 MiB
# read. Newer rows are always at the tail, so a bound that does not reach back
# --minutes only means the count is of what was read.
#
# CLOCK SEAM: --now <ISO-8601 UTC> / MAXINE_AGENTS_API_THROTTLE_NOW (tests); an
# unparseable seam value falls back to the real clock.
#
# DISPOSITION TABLE (one test per row in tests/check-api-throttle.sh):
#   log                                          advisory
#   3 throttle events in the last 5 minutes      counts 3, says newest age; the unchanged
#                                                threshold decides "back off NOW"
#   only two-hour-old events                     silent (as for any below-threshold count)
#   a mix of old and fresh                       counts only the fresh ones
#   rows without a timestamp / malformed one     not counted; "N skipped" shown only when N > 0
#   empty or missing log                         silent, exit 0
#   a 50 MB log                                  bounded read (see READ BOUND); asserted by CPU
#                                                time and by what the bound can reach, not wall clock
# The row timestamp is the transcript "timestamp" field (ISO-8601, Z or +-HH:MM);
# a "ts" field (loop-telemetry rows) is accepted too.
now_epoch=$(date -u +%s 2>/dev/null || echo 0)
size=$(wc -c < "$transcript" 2>/dev/null | tr -d ' ')
case "$size" in ''|*[!0-9]*) size=0 ;; esac
trunc=0
[ "$size" -gt "$max_bytes" ] && trunc=1

if [ "$trunc" -eq 1 ]; then
    window_text=$(tail -c "$max_bytes" "$transcript" 2>/dev/null | tail -n +2 | tail -n "$window" 2>/dev/null || true)
else
    window_text=$(tail -n "$window" "$transcript" 2>/dev/null || true)
fi

result=$(AT_IS_ERR="$is_err_re" AT_ST429="$status_429_re" AT_STNUM="$status_num_re" \
    AT_THROTTLE="$throttle_re" AT_UNAVAIL="$unavailable_re" AT_SELF="$self_shape_re" AT_NOTYPE="$notype_re" AT_AUTH="$auth_re" \
    AT_NOW_ISO="$now_seam" AT_NOW_EPOCH="$now_epoch" AT_MINUTES="$minutes" \
    awk '
function days(y, m, d,   era, yoe, doy, doe) {
    if (m <= 2) y -= 1
    era = int(y / 400)
    yoe = y - era * 400
    doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    return era * 146097 + doe - 719468
}
# ISO-8601 UTC (Z or +-HH:MM) -> epoch seconds, or -1 when not parseable.
function ts2epoch(s,   y, m, d, hh, mi, ss, rest, z, sg) {
    if (s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/) return -1
    y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
    hh = substr(s, 12, 2) + 0; mi = substr(s, 15, 2) + 0; ss = substr(s, 18, 2) + 0
    if (m < 1 || m > 12 || d < 1 || d > 31 || hh > 23 || mi > 59 || ss > 60) return -1
    rest = substr(s, 20)
    sub(/^\.[0-9]+/, "", rest)
    z = 0
    if (rest == "Z") {
        z = 0
    } else if (rest ~ /^[+-][0-9][0-9]:[0-9][0-9]$/) {
        sg = (substr(rest, 1, 1) == "-") ? -1 : 1
        z = sg * (substr(rest, 2, 2) * 3600 + substr(rest, 5, 2) * 60)
    } else {
        return -1
    }
    return days(y, m, d) * 86400 + hh * 3600 + mi * 60 + ss - z
}
BEGIN {
    re_err = ENVIRON["AT_IS_ERR"]; re_429 = ENVIRON["AT_ST429"]; re_num = ENVIRON["AT_STNUM"]
    re_thr = ENVIRON["AT_THROTTLE"]; re_una = ENVIRON["AT_UNAVAIL"]; re_self = ENVIRON["AT_SELF"]
    re_notype = ENVIRON["AT_NOTYPE"]; re_auth = ENVIRON["AT_AUTH"]
    now = ENVIRON["AT_NOW_EPOCH"] + 0
    if (ENVIRON["AT_NOW_ISO"] != "") {
        e = ts2epoch(ENVIRON["AT_NOW_ISO"])
        if (e >= 0) now = e
    }
    cutoff = now - (ENVIRON["AT_MINUTES"] + 0) * 60
    thr = 0; una = 0; skipped = 0; newest = -1
}
{
    line = $0
    if (line == "") next
    if (line ~ re_self) next
    # Rule TYPE: a user/attachment record is never an API error.
    if (line ~ re_notype) next
    # Rule STRUCT: only a record the client itself flagged as an API
    # error counts. Text alone (prose, instruction text, tool_result content)
    # never does. Quoted/nested JSON is backslash-escaped, so an escaped
    # mention of the field does not match re_err.
    if (line !~ re_err) next
    low = tolower(line)
    # Rule AUTH: an auth failure is not backpressure; backing off does
    # not help, and counting it would drive the at-cap stop. Left out entirely.
    if (low ~ re_auth) next
    st_429 = (line ~ re_429)
    st_num = (line ~ re_num)
    st_other = (st_num && !st_429)
    is_thr = (st_429 || low ~ re_thr)
    is_una = (st_other || low ~ re_una)
    # classified as an event: now test its own timestamp for freshness
    ev = -1
    if (match(line, /"(timestamp|ts)"[ ]*:[ ]*"[^"]*"/)) {
        v = substr(line, RSTART, RLENGTH)
        sub(/^"[a-z]*"[ ]*:[ ]*"/, "", v)
        sub(/"$/, "", v)
        ev = ts2epoch(v)
    }
    if (ev < 0) { skipped++; next }
    if (ev < cutoff) next
    if (is_thr) thr++
    else una++
    if (ev > newest) newest = ev
}
END {
    age = -1
    if (newest >= 0) { age = int((now - newest) / 60); if (age < 0) age = 0 }
    print thr, una, skipped, age
}' <<EOF
$window_text
EOF
)

throttle=0; unavailable=0; skipped=0; newest_age=-1
read -r throttle unavailable skipped newest_age <<EOF
$result
EOF
case "$throttle" in ''|*[!0-9]*) throttle=0 ;; esac
case "$unavailable" in ''|*[!0-9]*) unavailable=0 ;; esac
case "$skipped" in ''|*[!0-9]*) skipped=0 ;; esac
case "$newest_age" in ''|*[!0-9]*) newest_age=-1 ;; esac

total=$((throttle + unavailable))
if [ "$total" -ge "$threshold" ]; then
    if [ "$newest_age" -lt 0 ]; then
        _cat_age="newest age unknown"
    elif [ "$newest_age" -lt 1 ]; then
        _cat_age="newest <1 min ago"
    else
        _cat_age="newest ${newest_age} min ago"
    fi
    _cat_skip=""
    [ "$skipped" -gt 0 ] && _cat_skip=", ${skipped} skipped (no usable timestamp)"
    printf 'api backpressure (last %s min): throttle=%s unavailable=%s, %s%s -- back off NOW: pause fan-out, drop to 1-2 concurrent, serialize xcodebuild/MCP, tighten tool calls\n' \
        "$minutes" "$throttle" "$unavailable" "$_cat_age" "$_cat_skip"
    # AI-team V2: persist the surfaced counts as loop-telemetry events
    # (api_throttle / api_unavailable) -- reflect.md documented these as
    # cross-referencable, but nothing ever emitted them, so every
    # retrospective count was structurally zero. Best-effort by
    # loop-telemetry's own contract; only fires when the advisory fired,
    # so a quiet session writes nothing.
    _cat_dir=$(cd "$(dirname "$0")" && pwd)
    if [ -f "$_cat_dir/loop-telemetry.sh" ]; then
        # shellcheck source=/dev/null
        . "$_cat_dir/loop-telemetry.sh" 2>/dev/null || true
        if command -v emit >/dev/null 2>&1; then
            if [ "$throttle" -gt 0 ]; then
                emit api_throttle "count=$throttle" "window=$window" "minutes=$minutes" 2>/dev/null || true
            fi
            if [ "$unavailable" -gt 0 ]; then
                emit api_unavailable "count=$unavailable" "window=$window" "minutes=$minutes" 2>/dev/null || true
            fi
        fi
    fi
fi

exit 0
