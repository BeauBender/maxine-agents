# shellcheck shell=bash
# lib/owner-rows.sh -- the one reader that tells the owner's rows in a session transcript from every other row.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe, no process substitution.
# Shared by the Stop hook (an owner interrupt or rejection ends the turn), scripts/pull-mode.sh (the owner's typed
# `/maxine-agents:pull-stop` lets off through with work remaining) and scripts/agent-cap.sh (a raise is the owner's).
# Owner row: a main-thread user row of human origin, an origin-less string row (a slash command) whose text, less its
# <system-reminder> blocks, is non-empty and opens with none of <task-notification>, <local-command-caveat>,
# <local-command-stdout> or "Stop hook feedback", or an attachment of human origin. Never an assistant row, a tool
# result, a task notification, a hook message, a meta, compact-summary or sidechain row. Reads the last 16 MB (first row cut).
# No jq, an unreadable file or a bad row: nothing is detected (every caller fails toward the stricter answer).
# Public API: devloop_owner_rows_ready, devloop_owner_stop, devloop_owner_pull_off, devloop_owner_stop_waiting,
# devloop_background_job_running, devloop_owner_last_row, devloop_owner_asked_cap, devloop_owner_transcript (its caller
# sources lib/session-id.sh).

if [ -n "${__MAXINE_AGENTS_OWNER_ROWS_SH_SOURCED:-}" ]; then return 0 2>/dev/null || true; fi
__MAXINE_AGENTS_OWNER_ROWS_SH_SOURCED=1

_MAXINE_AGENTS_OWNER_ROW_DEFS='
def stop_row: .type == "user" and ((.interruptedMessageId | type) == "string"
    or (.toolDenialKind == "user-rejected" and .toolUseResult == "User rejected tool use"));
def harness_text: gsub("<system-reminder>[\\s\\S]*?</system-reminder>"; "") | sub("^\\s+"; "")
    | . == "" or test("^(<task-notification>|<local-command-caveat>|<local-command-stdout>|Stop hook feedback)");
def owner_msg: .type == "user" and (.origin.kind == "human" or (.origin == null and .isMeta != true
    and .isCompactSummary != true and (.message.content | type) == "string"
    and (.message.content | harness_text | not)));
def owner_row: owner_msg or (.type == "attachment" and .attachment.origin.kind == "human");
def pull_off: .message.content | type == "string" and (sub("<command-message>[^<]*</command-message>"; "")
    | test("^\\s*<command-name>/maxine-agents:pull(-stop</command-name>(\\s*<command-args>[\\s\\S]*</command-args>)?"
        + "|</command-name>\\s*<command-args>\\s*off([^\\w-][\\s\\S]*)?</command-args>)\\s*$"));
'

# _devloop_owner_rows_jq <transcript> <jq program> -- rc of `jq -e` over the transcript's rows with the defs above
_devloop_owner_rows_jq() {
    [ -f "$1" ] && [ -r "$1" ] || return 1
    local cut=""
    [ "$(wc -c < "$1")" -le 16777216 ] || cut=1d # the first row of the tail is cut
# devloop-jq-fastpath: BEGIN -- accelerator-tier: transcript JSONL, not config; without jq nothing is detected
    command -v jq >/dev/null 2>&1 || return 1
    tail -c 16777216 "$1" | LC_ALL=C sed "$cut" | jq -nRe "$_MAXINE_AGENTS_OWNER_ROW_DEFS $2" >/dev/null 2>&1
# devloop-jq-fastpath: END
}

# devloop_owner_rows_ready -- rc 0 iff the reader can run here
devloop_owner_rows_ready() {
# devloop-jq-fastpath: BEGIN -- accelerator-tier: a probe only, no jq call
    command -v jq >/dev/null 2>&1
# devloop-jq-fastpath: END
}

# devloop_owner_stop <transcript> -- rc 0 iff the owner rejected a tool call or interrupted after their last
# message. Supported shapes: toolDenialKind "user-rejected" with toolUseResult, and interruptedMessageId.
devloop_owner_stop() {
    _devloop_owner_rows_jq "${1:-}" '
        reduce (inputs | fromjson) as $r (null; . as $was | $r |
            if .isSidechain == true then $was
            elif stop_row then (if $was then "stop" else null end)
            elif owner_row then "owner" else $was end) | . == "stop"'
}

# devloop_background_job_running <transcript> -- rc 0 iff a background task this session started has not ended: a
# main-thread tool result naming a task (toolUseResult.backgroundTaskId, or the agentId of an async_launched agent) with
# no later task notification carrying that <task-id> (a task-notification user row or queued attachment) and no later
# TaskStop of it. Such a task re-invokes the session when it ends.
devloop_background_job_running() {
    _devloop_owner_rows_jq "${1:-}" '
        def started: .toolUseResult | if type != "object" then empty
            elif (.backgroundTaskId | type) == "string" then .backgroundTaskId
            elif .status == "async_launched" and (.agentId | type) == "string" then .agentId else empty end;
        def ended: (if .type == "attachment" and .attachment.origin.kind == "task-notification" then .attachment.prompt
            elif .type == "user" and (.origin.kind == "task-notification" or (.origin == null
                and (.message.content | type) == "string" and (.message.content | startswith("<task-notification>"))))
            then .message.content else null end | strings | scan("<task-id>([^<]*)</task-id>") | .[0]),
            (select(.type == "assistant") | .message.content | if type == "array" then .[] else empty end
                | select(.type == "tool_use" and .name == "TaskStop") | .input.task_id | strings);
        reduce (inputs | fromjson) as $r ({}; . as $s | $r |
            if .isSidechain == true then $s
            elif .type == "user" and ([started] | length) > 0 then $s + {([started][0]): true}
            else reduce ended as $i ($s; del(.[$i])) end) | length > 0'
}

# devloop_owner_pull_off <transcript> -- rc 0 iff the most recent owner message is the owner's stop: a string row holding
# only the command tags, in either order, named `/maxine-agents:pull-stop` with any arguments or none, or
# `/maxine-agents:pull` with `off` as the first word of its arguments; the word ends at any character that is not a
# letter, a digit, `_` or `-`. The rest of the arguments is the owner's next request and never undoes the stop.
# Attachments, interrupt rows and rows a tool produced (a sourceToolUseID key, in any letter case) leave the answer as
# it was; any other owner message resets it.
devloop_owner_pull_off() {
    _devloop_owner_rows_jq "${1:-}" '
        reduce (inputs | fromjson) as $r (false; . as $was | $r |
            if .isSidechain == true or stop_row
                or ([keys[] | ascii_downcase] | index("sourcetooluseid")) != null then $was
            elif owner_msg then pull_off else $was end)'
}

# devloop_owner_stop_waiting <transcript> -- rc 0 iff a typed stop waits in the session's queue: an entry whose text opens
# with `/maxine-agents:pull-stop`, or `/maxine-agents:pull` and `off` as the first word (word ends as above). The reader
# follows the queue: enqueue adds an entry, dequeue (no text) takes the first one out and comes before the row of the entry
# that runs (at most harness rows between), any other operation takes out one with its text. The wait ends when the command
# has run, was taken out, or a new message is typed once the session is idle (an owner message with no dequeue before it:
# nothing can still wait). Entries of a closed session can stay in the record, so the first is not always the one to run;
# the stop's own row therefore takes out a stop too. Never proof for an off: only the command's own row is.
devloop_owner_stop_waiting() {
    _devloop_owner_rows_jq "${1:-}" '
        def stop_text: type == "string" and test("^\\s*/maxine-agents:pull(-stop|\\s+off)(?![\\w-])");
        def less_one(f): (map(f) | index(true)) as $i | if $i then .[:$i] + .[$i + 1:] else . end;
        reduce (inputs | fromjson) as $r ({q: []};
            if $r | .isSidechain == true or stop_row
                or ([keys[] | ascii_downcase] | index("sourcetooluseid")) != null then .
            elif $r.type == "queue-operation" then
                if $r.operation == "enqueue" then .q[.q | length] = $r.content
                elif $r.operation == "dequeue" then {q: .q[1:], runs: true}
                else .q |= less_one(. == $r.content) end
            elif $r | owner_msg then
                if $r | pull_off then {q: (.q | less_one(stop_text))}
                elif .runs then . else {q: []} end
            elif $r.type == "assistant" then .runs = false
            else . end) | any(.q[]; stop_text)'
}

# devloop_owner_last_row <transcript> -- prints the uuid of the most recent owner message (owner_msg on the main thread,
# never a row a tool produced: a sourceToolUseID key in any letter case). rc 1 when there is none, rc 2 when the reader
# cannot run here (no jq, an unreadable file or a bad row).
devloop_owner_last_row() {
    local f="${1:-}" cut="" out
    [ -f "$f" ] && [ -r "$f" ] || return 2
    [ "$(wc -c < "$f")" -le 16777216 ] || cut=1d # the first row of the tail is cut
# devloop-jq-fastpath: BEGIN -- accelerator-tier: transcript JSONL, not config; without jq nothing is detected
    command -v jq >/dev/null 2>&1 || return 2
    out=$(tail -c 16777216 "$f" | LC_ALL=C sed "$cut" | jq -nRr "$_MAXINE_AGENTS_OWNER_ROW_DEFS"'
        reduce (inputs | fromjson) as $r (null; . as $was | $r |
            if .isSidechain == true or ([keys[] | ascii_downcase] | index("sourcetooluseid")) != null then $was
            elif owner_msg and (.uuid | type) == "string" then .uuid else $was end) | strings' 2>/dev/null) || return 2
# devloop-jq-fastpath: END
    case "$out" in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
    printf '%s\n' "$out"
}

# devloop_owner_asked_cap <transcript> <n> -- rc 0 iff the most recent owner message (typed, or queued while the session
# worked) asks for n agents: its own words hold the number n standing alone (for 6 not 16, 6.5, #6, 6-8 or the end of a
# card id) and, in any letter case, one of agent(s), subagent(s), maxAgents, swarm or cap. System reminders, command output
# and command names are not its own words. rc 1 when it does not, another rc when the transcript has a bad row.
devloop_owner_asked_cap() {
    case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
    _devloop_owner_rows_jq "${1:-}" '
        def text: if type == "array" then [.[] | select(.type == "text") | .text] | join("\n") else . end | strings
            | gsub("<system-reminder>[\\s\\S]*?</system-reminder>|<bash-std(out|err)>[\\s\\S]*"; " ")
            | gsub("<command-(name|message)>[^<]*</command-(name|message)>|maxine-agents[\\w:-]*"; " ");
        def asked: (if .type == "attachment" then .attachment.prompt else .message.content end | text)
            | test("(?<![\\w#-])(?<!\\d[.,:/])'"$2"'(?!\\w|-\\d|[.,:/]\\d)") and test("\\b((sub)?agents?|maxagents|swarm|cap)\\b"; "i");
        reduce (inputs | fromjson) as $r (false; . as $was | $r |
            if .isSidechain == true or stop_row
                or ([keys[] | ascii_downcase] | index("sourcetooluseid")) != null then $was
            elif owner_row then ([asked] == [true]) else $was end)'
}

# devloop_owner_transcript -- sets _devloop_owner_tx to this session's transcript: $MAXINE_AGENTS_TRANSCRIPT (a test
# seam), else the one <session id>.jsonl under the config dir's projects/. rc 1, with _devloop_owner_tx_why set to why,
# when it cannot be read.
devloop_owner_transcript() {
    local sid n
    _devloop_owner_tx_why=""; _devloop_owner_tx=""
    if ! devloop_owner_rows_ready; then
        _devloop_owner_tx_why="jq is not installed, and the transcript is read with jq"; return 1
    fi
    if [ -n "${MAXINE_AGENTS_TRANSCRIPT:-}" ]; then
        _devloop_owner_tx="$MAXINE_AGENTS_TRANSCRIPT"
    elif ! devloop_session_id_explicit; then
        _devloop_owner_tx_why="this process has no session id (CLAUDE_CODE_SESSION_ID), so its transcript cannot be found"; return 1
    else
        sid=$(devloop_session_id)
        set -- "${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"/projects/*/"$sid".jsonl
        n="$#"; [ -f "$1" ] || n=0
        if [ "$n" -ne 1 ]; then
            _devloop_owner_tx_why="$n transcripts named $sid.jsonl under ${CLAUDE_CONFIG_DIR:-~/.claude}/projects/, not exactly one"; return 1
        fi
        _devloop_owner_tx="$1"
    fi
    if [ ! -f "$_devloop_owner_tx" ] || [ ! -r "$_devloop_owner_tx" ]; then
        _devloop_owner_tx_why="the transcript $_devloop_owner_tx cannot be read"; return 1
    fi
}
