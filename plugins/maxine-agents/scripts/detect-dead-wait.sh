#!/bin/bash
# scripts/detect-dead-wait.sh -- reads a Claude Code AGENT transcript JSONL and reports whether the agent's LAST
# assistant message ended on the "dead-wait" shape: it backgrounded a child (a gate run, typically) and ended
# its turn saying it will resume when notified, which can never happen because the reaper tears the worktree
# down when the turn ends. Same JSONL shape and fail-silent contract as detect-budget-blown.sh.
# Usage: detect-dead-wait.sh <transcript-path> | --transcript <transcript-path>
# Output contract: silent exit 0 when clean, or jq missing, or the transcript empty, missing, unreadable, or
# without an assistant message. On a match ONE stdout line
#   DEAD-WAIT: agent ended waiting on a backgrounded child -- ... recover its committed WIP now, do not wait.
# and still exit 0 (never a blocking check). Called best-effort from a SubagentStop-style hook.
# bash-3.2-safe (no associative arrays, no mapfile).
# Selftest: tests/check-detect-dead-wait.sh
set -u

transcript=""
while [ $# -gt 0 ]; do
    case "$1" in
        --transcript) transcript="${2:-}"; shift 2 ;;
        *) transcript="$1"; shift ;;
    esac
done

# devloop-jq-fastpath: BEGIN -- accelerator-tier jq usage, tests/check-no-
# system-jq.sh-sanctioned: this parses arbitrary Claude Code TRANSCRIPT
# JSONL, which is neither this plugin's own config (devloop_config) nor
# Issues-plane output (gh --jq) -- neither exemption applies, so this is its
# own declared, probed accelerator. Gated by the `command -v jq` probe right
# below; when jq is absent the whole script silently no-ops (exit 0, no
# fallback parser -- this is a best-effort diagnostic nudge, not a load-
# bearing gate, so "skip entirely without jq" is an acceptable degrade).
command -v jq >/dev/null 2>&1 || exit 0
[ -n "$transcript" ] || exit 0
[ -f "$transcript" ] || exit 0

# Last assistant message, as ONE compact JSON object per line (so a
# multi-line message body can't be mis-split across "lines" of jq output).
# A truncated/malformed FINAL raw line (the transcript may still be being
# written) only stops parsing from that point on; every complete assistant
# message before it is still emitted, so `tail -1` still finds the last
# COMPLETE one.
last_msg=$(jq -c 'select(.message.role == "assistant")' "$transcript" 2>/dev/null | tail -1)
[ -n "$last_msg" ] || exit 0

# .message.content is normally an array of content blocks ({"type":"text",
# "text":...} interleaved with tool_use blocks); some transcript shapes carry
# it as a plain string. Handle both; anything else degrades to empty.
text=$(printf '%s' "$last_msg" | jq -r '
    (.message.content // empty) as $c
    | if ($c | type) == "array" then
        ([$c[] | select(.type == "text") | .text] | join("\n"))
      elif ($c | type) == "string" then
        $c
      else
        empty
      end
' 2>/dev/null)
# devloop-jq-fastpath: END
[ -n "$text" ] || exit 0

# Dead-wait signature: (waiting for / wait for) AND (background / monitor),
# OR the literal "resume once notified" / "pausing here" phrasing -- either
# is enough on its own. A bare mention of "background" alone (e.g. reviewing
# background-job code) must NOT fire -- the wait+background CONJUNCTION is
# required.
has_wait=0
printf '%s' "$text" | grep -qiE 'waiting for|wait for' && has_wait=1

has_bg=0
printf '%s' "$text" | grep -qiE 'background|monitor' && has_bg=1

has_phrase=0
printf '%s' "$text" | grep -qiE 'resume once notified|pausing here' && has_phrase=1

if { [ "$has_wait" -eq 1 ] && [ "$has_bg" -eq 1 ]; } || [ "$has_phrase" -eq 1 ]; then
    printf 'DEAD-WAIT: agent ended waiting on a backgrounded child -- its awaited notification can never fire; recover its committed WIP now (git log <branch>), do not wait.\n'
fi

exit 0
