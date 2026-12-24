#!/bin/bash
# scripts/check-api-throttle.sh: the one reader of a transcript's end, for the Stop hook and, when a subagent ended,
# for emit-loop-telemetry.sh. The warning: when the API backpressure answers of the last minutes (usage/rate limits =>
# throttle; overloaded / 5xx / stream errors => unavailable) reach a threshold, it prints ONE line that tells the loop
# to back off. The rows: each quota or overload answer, command that the harness moved to the background, refusal by a
# hook and answer of the owner goes to the loop-telemetry stream once (docs/vsm-schema.md lists the events). A row
# holds a kind from a fixed list, a number, a time and the event's id in the transcript, never text of it.
# probes.apiThrottle false stops the rows, whoever calls; the warning is also the lane scheduler's sensor.
#
# Output contract: reads --transcript <path> (or a positional arg, or $MAXINE_AGENTS_TRANSCRIPT). Prints AT MOST one
# line to stdout and ALWAYS exits 0, also when a row cannot be written. SILENT on a missing/empty/unreadable
# transcript, or a below-threshold count. Selftest: tests/check-api-throttle.sh
set -u

# The wall limit: a stop waits for this script, so a reading that hangs is ended after 5 s, with a line on stderr.
_cat_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
if [ -z "${_CAT_BOXED:-}" ] && . "$_cat_dir/../lib/bounded.sh" 2>/dev/null; then
    _CAT_BOXED=1 devloop_bounded 5 /bin/bash "$0" "$@"
    [ $? -ne 124 ] || echo "check-api-throttle: the reading was ended after 5 s; a warning or rows may be missing" >&2
    exit 0
fi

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
# READ BOUND: at most --max-bytes (default 4 MiB) from the end of the file;
# the warning counts in the last --window lines of that, the rows come from
# all of it. When the byte cut lands mid-row the partial first row is dropped.
# A 50 MB transcript therefore costs one 4 MiB read. Newer rows are always at
# the tail, so a bound that does not reach back --minutes only means the count
# is of what was read.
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

_cat_tail() {
    if [ "$trunc" -eq 1 ]; then
        tail -c "$max_bytes" "$transcript" 2>/dev/null | LC_ALL=C sed 1d
    else
        cat "$transcript" 2>/dev/null
    fi
}

# The hooks of this plugin that can refuse, each with its class. Every other name is written as "other".
_cat_classes="check-pre-pr=pr guard-risk-tier=merge guard-commit-branch=branch guard-push-protected=branch
require-worktree=worktree guard-agent-cap=agents deny-agent-background=agents deny-reviewer-mutation=reviewer
guard-redact=redact guard-pull-mode-state=pull_mode context-guard=context check-still-actionable=stop other=other"

result=$(_cat_tail | LC_ALL=C AT_IS_ERR="$is_err_re" AT_ST429="$status_429_re" AT_STNUM="$status_num_re" \
    AT_THROTTLE="$throttle_re" AT_UNAVAIL="$unavailable_re" AT_SELF="$self_shape_re" AT_NOTYPE="$notype_re" AT_AUTH="$auth_re" \
    AT_NOW_ISO="$now_seam" AT_NOW_EPOCH="$now_epoch" AT_MINUTES="$minutes" \
    AT_WINDOW="$window" AT_CLASSES="$_cat_classes" \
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
# field(<json text>, <key>): the first string under that key. Quoted JSON has its quotes escaped and never matches.
function field(s, key) {
    if (!match(s, "\"" key "\":\"[^\"]*\"")) return ""
    return substr(s, RSTART + length(key) + 4, RLENGTH - length(key) - 5)
}
# role(<row>): who wrote it. The client puts it before the content, so no tool and no input can spell it first.
function role(line) { return match(line, /"role":"[a-z]+"/) ? substr(line, RSTART + 8, RLENGTH - 9) : "" }
# is_id(<text>): a uuid or the id of a tool call, by its whole shape, so that no other text gets into a row.
function is_id(s) {
    if (s ~ /^toolu_[A-Za-z0-9_]+$/) return length(s) <= 64
    return length(s) == 36 && s ~ /^[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+$/
}
# row(<event>, <id>, <time>, <"\tk=v"...>): one line for the stream. Without an id or a UTC time the event could be
# counted twice, so it is not written.
function row(event, id, at, rest) {
    if (!is_id(id) || at !~ /Z$/ || ts2epoch(at) < 0) return
    rows[++nrows] = event "\t" id "\t" substr(at, 1, 19) "Z" rest
}
# asks(<assistant row>, <tool>, <kind>): remembers when the owner was asked. At most 20 calls of a row are looked at: the
# client writes one per row, and a split at every mark of a long row would hold up the stop.
function asks(line, tool, kind,   i, k, id, at, call) {
    at = ts2epoch(field(line, "timestamp"))
    for (i = 0; i < 20 && (k = index(line, "\"type\":\"tool_use\"")); i++) {
        line = substr(line, k + 17); call = substr(line, 1, 300)
        if (field(call, "name") == tool) { id = field(call, "id"); asked[id] = kind; asked_at[id] = at }
    }
}
# hook_of(<text>): which hook refused. The text opens with the hook in brackets, as its registered command or as
# "command hook <n>", and then the hook speaks, most of them behind their own name in brackets. Notes of the plugin may
# come first, a line each, so the name counts at the start of any line.
function hook_of(t,   part, n, i, h) {
    n = split(t, part, /\\n/)
    for (i = 1; i <= n; i++) {
        t = part[i]
        while (match(t, /^\[[^]]*\]/)) {
            h = substr(t, 2, RLENGTH - 2); t = substr(t, RLENGTH + 1); sub(/^: /, "", t)
            if (match(h, /\/hooks\/[a-z-]+\.sh/)) { h = substr(h, RSTART + 7, RLENGTH - 10); return (h in class) ? h : "other" }
            if (h in class) return h
        }
        if (t ~ /^Pre-PR gate/) return "check-pre-pr"
        if (t ~ /^This (read|command) would put all of |^This session has already read about /) return "context-guard"
    }
    return "other"
}
function refused(id, at, text,   h) {
    h = hook_of(text)
    row("hook_refusal", id, at, "\thook=" h "\tclass=" class[h])
}
function result(line,   id, at, kind) {
    id = field(line, "tool_use_id"); at = field(line, "timestamp")
    if (id in asked) {
        if (asked_at[id] >= 0 && ts2epoch(at) >= asked_at[id])
            row("wait_on_user_end", id, at, "\tkind=" asked[id] "\twaited_s=" (ts2epoch(at) - asked_at[id]))
        delete asked[id]
    } else if (index(line, "\"backgroundTaskId\":\"")) {
        # neither mark: the call asked for the background itself, the person moved it, or the shape is not known
        if (line ~ /"timedOutAfterMs":[0-9]/) kind = "time_limit"
        else if (line ~ /"backgroundedToDeliverMessage":true/) kind = "message"
        if (kind != "") row("background_move", id, at, "\tkind=" kind)
    } else if (index(line, "\"is_error\":true") && match(line, /"(content|text)":"PreToolUse:[A-Za-z0-9_-]+ hook error: /))
        refused(id, at, substr(line, RSTART + RLENGTH, 4000))
}
BEGIN {
    n = split(ENVIRON["AT_CLASSES"], g, /[ \n]/); for (i = 1; i <= n; i++) { split(g[i], kv, "="); class[kv[1]] = kv[2] }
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
    line = $0; who = role(line)
    if (who == "assistant") {
        if (index(line, "\"name\":\"AskUserQuestion\"")) asks(line, "AskUserQuestion", "question")
        else if (index(line, "\"name\":\"ExitPlanMode\"")) asks(line, "ExitPlanMode", "approval")
    } else if (who == "user") {
        if (index(line, "\"tool_use_id\":\"")) result(line)
        else if (match(line, /"role":"user","content":"Stop hook feedback:\\n/)) {
            said = substr(line, RSTART + RLENGTH, 4000)
            refused(field(line, "uuid"), field(line, "timestamp"), said)
        }
    }
    # Rule STRUCT: only a record the client itself flagged as an API
    # error counts. Text alone (prose, instruction text, tool_result content)
    # never does. Quoted/nested JSON is backslash-escaped, so an escaped
    # mention of the field does not match re_err.
    if (line !~ re_err) next
    # Rule CALL: the input of a call is JSON that can spell the flag, and no API error holds a call.
    if (index(line, "\"type\":\"tool_use\"")) next
    if (line ~ re_self) next
    # Rule TYPE: a user/attachment record is never an API error.
    if (line ~ re_notype) next
    low = tolower(line)
    # Rule AUTH: an auth failure is not backpressure; backing off does
    # not help, and counting it would drive the at-cap stop. Left out entirely.
    if (low ~ re_auth) next
    st_429 = (line ~ re_429)
    st_num = (line ~ re_num)
    st_other = (st_num && !st_429)
    is_thr = (st_429 || low ~ re_thr)
    is_una = (st_other || low ~ re_una)
    # neither a quota nor an overload, or a request that was refused (a 4xx other than 429): only the warning counts it
    if ((is_thr || is_una) && (st_429 || line !~ /"apiErrorStatus"[ ]*:[ ]*4/))
        row(is_thr ? "api_throttle" : "api_unavailable", field(line, "uuid"), field(line, "timestamp"), "")
    # classified as an event: now test its own timestamp for freshness
    ev = -1
    if (match(line, /"(timestamp|ts)"[ ]*:[ ]*"[^"]*"/)) {
        v = substr(line, RSTART, RLENGTH)
        sub(/^"[a-z]*"[ ]*:[ ]*"/, "", v)
        sub(/"$/, "", v)
        ev = ts2epoch(v)
    }
    a_line[++na] = NR; a_at[na] = ev; a_thr[na] = is_thr
}
END {
    for (i = 1; i <= na; i++) {
        if (a_line[i] <= NR - ENVIRON["AT_WINDOW"]) continue
        if (a_at[i] < 0) { skipped++; continue }
        if (a_at[i] < cutoff) continue
        if (a_thr[i]) thr++
        else una++
        if (a_at[i] > newest) newest = a_at[i]
    }
    age = -1
    if (newest >= 0) { age = int((now - newest) / 60); if (age < 0) age = 0 }
    print thr, una, skipped, age
    for (i = 1; i <= nrows; i++) print rows[i]
}' 2>/dev/null)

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
fi

# The rows. What follows runs only for a transcript that holds an event, and the config is read only for an event that is
# not in the stream yet.
_cat_rows=$(printf '%s\n' "$result" | sed 1d)
[ -n "$_cat_rows" ] && [ -f "$_cat_dir/loop-telemetry.sh" ] || exit 0
# shellcheck source=/dev/null
. "$_cat_dir/loop-telemetry.sh" 2>/dev/null || exit 0
_lt_writable || exit 0
_cat_rows=$(printf '%s\n' "$_cat_rows" | _lt_unseen)
[ -n "$_cat_rows" ] || exit 0
[ "$(devloop_config probes.apiThrottle true)" != "false" ] || exit 0

# _cat_gates: _cat_rows with gate= on every move: does that command hold the gate's? unknown when the call is further
# back than what is read. One pass for all moves.
_cat_gates() {
    local g gates=/merge-gate.sh nl=$'\n'
    for g in "$(devloop_config gate.test "")" "$(devloop_config gate.merge "")"; do
        [ -n "$g" ] || continue
        g=$(_lt_json_str "$g"); g="${g#\"}"; gates="$gates$nl${g%\"}"   # as the transcript spells it
    done
    _cat_tail | LC_ALL=C AT_ROWS="$_cat_rows" AT_GATES="$gates" awk '
        BEGIN {
            nr = split(ENVIRON["AT_ROWS"], r, "\n"); ng = split(ENVIRON["AT_GATES"], g, "\n"); mark = "\"type\":\"tool_use\""
            for (i = 1; i <= nr; i++) { split(r[i], f, "\t"); if (f[1] == "background_move") { move[i] = f[2]; gate[f[2]] = "unknown" } }
        }
        index($0, mark) {
            for (id in gate) if (k = index($0, "\"id\":\"" id "\"")) {
                call = substr($0, k); if (e = index(call, mark)) call = substr(call, 1, e)
                gate[id] = "no"
                for (k = 1; k <= ng; k++) if (index(call, g[k])) gate[id] = "yes"
            }
        }
        END { for (i = 1; i <= nr; i++) print r[i] ((i in move) ? "\tgate=" gate[move[i]] : "") }' 2>/dev/null
}
case "$_cat_rows" in *background_move*) _cat_rows=$(_cat_gates) ;; esac
printf '%s\n' "$_cat_rows" | emit_once >/dev/null 2>&1

exit 0
