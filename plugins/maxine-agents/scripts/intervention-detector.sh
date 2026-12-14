#!/bin/bash
# scripts/intervention-detector.sh -- reads a Claude Code transcript JSONL and reports whether the CURRENT TURN
# (from the latest human-authored user message) shows the shape of a manual intervention with NO same-turn
# prevention card. Already addressed when the turn invokes file-card.sh or file-friction.sh, or when
# .claude/.interventions.jsonl's last line is carded:true and fresh (--fresh-secs, default 900).
# Usage: intervention-detector.sh --transcript <path> [--repo <path>] [--interventions-log <path>]
#   [--now-epoch <n>] [--fresh-secs <n>]
# Output contract: silent exit 0 for jq missing, a missing or unreadable transcript, no turn boundary, no
# signal, or an addressed signal. Unaddressed: ONE stdout line
#   two-act: intervention detected (<kind>) with no prevention card this turn -- run /friction or file one
# (prefixed with a warning sign) and still exit 0 (a nudge, never a blocking check).
# bash-3.2-safe.
# Selftest: tests/check-intervention-detector.sh
set -u

_id_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_id_dir/../lib/config.sh"   # _devloop_repo_root

transcript=""
repo=""
interventions_log=""
now_epoch=""
fresh_secs=900

while [ $# -gt 0 ]; do
    case "$1" in
        --transcript)        transcript="${2:-}"; shift 2 ;;
        --repo)              repo="${2:-}"; shift 2 ;;
        --interventions-log) interventions_log="${2:-}"; shift 2 ;;
        --now-epoch)         now_epoch="${2:-}"; shift 2 ;;
        --fresh-secs)        fresh_secs="${2:-}"; shift 2 ;;
        *) transcript="$1"; shift ;;
    esac
done

# devloop-jq-fastpath: BEGIN -- accelerator-tier jq usage, tests/check-no-
# system-jq.sh-sanctioned: this parses arbitrary Claude Code TRANSCRIPT
# JSONL, which is neither this plugin's own config (devloop_config) nor
# Issues-plane output (gh --jq) -- neither exemption applies, so this is its
# own declared, probed accelerator. When jq is absent the whole script
# silently no-ops (exit 0, no fallback parser -- this is a best-effort
# diagnostic nudge, not a load-bearing gate).
command -v jq >/dev/null 2>&1 || exit 0
# devloop-jq-fastpath: END
[ -n "$transcript" ] || exit 0
[ -f "$transcript" ] || exit 0
[ -r "$transcript" ] || exit 0

[ -n "$repo" ] || repo=$(_devloop_repo_root 2>/dev/null)
[ -n "$repo" ] || repo=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
[ -n "$interventions_log" ] || interventions_log="$repo/.claude/.interventions.jsonl"
[ -n "$now_epoch" ] || now_epoch=$(date -u +%s)
case "$fresh_secs" in ''|*[!0-9]*) fresh_secs=900 ;; esac

# -- locate "this turn": the last GENUINE HUMAN-TYPED message -- a role=="user"
# transcript line carrying real text the person actually typed, never a tool
# relay or a harness-injected reminder. Two exclusions, both load-bearing:
#   1. a message whose content array carries ANY "tool_result" block is a
#      tool relay IN FULL -- even a co-resident "text" sibling block in that
#      SAME message is harness-injected (a <system-reminder>, or the
#      assistant's own PR-body/telemetry text a tool echoed back), never
#      something the person typed, so the WHOLE message is disqualified --
#      not just the tool_result block within it.
#   2. <system-reminder>...</system-reminder>-wrapped text is stripped
#      before the emptiness check, whether it is the message's only content
#      or trailing genuine typed text, so a bare reminder message (no
#      tool_result attached) still can't masquerade as human text.
# A pure tool_result relay or reminder-only line, once both exclusions
# apply, extracts to empty and is skipped exactly as before -- so this still
# always lands on the last genuine human utterance regardless of how many
# tool-result / reminder messages follow it. ---------------------------------
# devloop-jq-fastpath: BEGIN -- same accelerator-tier justification as the
# probe above (transcript parsing, not config/Issues-plane data); both jq
# calls below already run behind that probe, so jq is known present here.
last_user_line=$(jq -c '
    select(.message.role == "user")
    | (.message.content // empty) as $c
    | (if ($c|type) == "array" then
           (if any($c[]; .type == "tool_result") then ""
            else ([$c[] | select(.type == "text") | .text] | join("\n"))
            end)
       elif ($c|type) == "string" then $c
       else "" end) as $raw
    | ($raw | gsub("<system-reminder>[\\s\\S]*?</system-reminder>"; "")) as $t
    | select($t | test("[^\\s]"))
    | input_line_number
' "$transcript" 2>/dev/null | tail -1)

[ -n "$last_user_line" ] || exit 0

turn=$(tail -n +"$last_user_line" "$transcript" 2>/dev/null)
[ -n "$turn" ] || exit 0

user_text=$(printf '%s\n' "$turn" | head -1 | jq -r '
    (.message.content // empty) as $c
    | (if ($c|type) == "array" then
           (if any($c[]; .type == "tool_result") then ""
            else ([$c[] | select(.type == "text") | .text] | join("\n"))
            end)
       elif ($c|type) == "string" then $c
       else "" end) as $raw
    | ($raw | gsub("<system-reminder>[\\s\\S]*?</system-reminder>"; ""))
' 2>/dev/null)
# devloop-jq-fastpath: END

kind=""

# -- signal 1: owner-correction phrasing in the latest user message ---------
CORRECTION_RE="actually|no,|no\.|you should have|why did you|why is|that's (wrong|not right|the gap|the issue|the problem)|seems (wrong|off|incorrect)| -> |prevent this|don't do that|is that (correct|right)|it looks like you|shouldn't|forgot|you missed"
if [ -n "$user_text" ] && printf '%s' "$user_text" | grep -qiE "$CORRECTION_RE"; then
    kind="owner-correction"
fi

# -- signal 2: post-block-workaround -- an ACTUAL PreToolUse block event, then
# a LATER Bash tool_use in the same turn (a hand-crafted attempt to route
# around it). BLOCK_RE anchors on the literal output shapes the hooks
# themselves emit -- a bare substring like a hook's NAME with no block ever
# happening (CLAUDE.md/docs prose describing the guard, a `cat`/`ls` of
# .claude/hooks/, a memory-file retrospective, or a routine
# rejected-push+pull-rebase+repush with no hook involved at all) must NOT fire:
#   [require-worktree] BLOCKED
#   [deny-agent-background] BLOCKED
#   BLOCKED (FIX                         -- the "(FIX<n>)" tag shared across guards
#   PreToolUse...hook error...BLOCKED    -- the harness's own error-wrapper
#                                           prefix around a hook's stderr, for
#                                           shapes the two lines above miss
# Every alternative requires the literal word BLOCKED itself, not just a
# hook's name in isolation -- a mention of a guard script's name with no
# adjacent BLOCKED text can never fire. ---------------------------------
if [ -z "$kind" ]; then
    BLOCK_RE='\[require-worktree\] BLOCKED|\[deny-agent-background\] BLOCKED|BLOCKED \(FIX|PreToolUse.*hook error.*BLOCKED'
    blockline=$(printf '%s\n' "$turn" | grep -n -E "$BLOCK_RE" 2>/dev/null | head -1 | cut -d: -f1)
    if [ -n "$blockline" ]; then
        after=$(printf '%s\n' "$turn" | tail -n +"$((blockline + 1))")
        if printf '%s' "$after" | grep -qE '"name"[[:space:]]*:[[:space:]]*"Bash"'; then
            kind="post-block-workaround"
        fi
    fi
fi

# -- signal 3: manual surgery -- reset/cherry-pick/defaults writes, or a
# hand-forged tests-green marker write that bypasses the sanctioned stamp
# script. ------------------------------------------------------------------
if [ -z "$kind" ]; then
    if printf '%s' "$turn" | grep -qE 'git reset|git cherry-pick|defaults (write|delete)'; then
        kind="manual-surgery"
    elif printf '%s' "$turn" | grep -qE '\.pr-checks/[A-Za-z0-9_.-]*tests-green' \
        && ! printf '%s' "$turn" | grep -q 'stamp-tests-green'; then
        kind="manual-surgery"
    fi
fi

[ -n "$kind" ] || exit 0

# -- cross-check: already addressed THIS turn? -------------------------------
addressed=0
if printf '%s' "$turn" | grep -qE 'file-friction\.sh|file-card\.sh'; then
    addressed=1
fi
if [ "$addressed" -eq 0 ] && [ -f "$interventions_log" ]; then
# devloop-jq-fastpath: BEGIN -- same accelerator-tier justification as
# above: .interventions.jsonl is machine-local telemetry, not this
# plugin's own config or Issues-plane data. (Marker text must start at
# column 1 -- tests/check-no-system-jq.sh's blanking scan requires it --
# hence the de-indented comment inside this otherwise-indented `if` body.)
    last_ts=$(tail -1 "$interventions_log" 2>/dev/null | jq -r 'select(.carded == true) | .ts // empty' 2>/dev/null)
# devloop-jq-fastpath: END
    if [ -n "$last_ts" ]; then
        last_epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$last_ts" +%s 2>/dev/null \
            || date -u -d "$last_ts" +%s 2>/dev/null || echo "")
        if [ -n "$last_epoch" ]; then
            age=$((now_epoch - last_epoch))
            if [ "$age" -ge 0 ] && [ "$age" -le "$fresh_secs" ]; then
                addressed=1
            fi
        fi
    fi
fi

[ "$addressed" -eq 0 ] || exit 0

printf '\xe2\x9a\xa0 two-act: intervention detected (%s) with no prevention card this turn -- run /friction or file one (or note why not)\n' "$kind"
exit 0
