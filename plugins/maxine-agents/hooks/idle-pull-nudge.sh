#!/bin/bash
# Notification hook, matcher idle_prompt: the second wake-up path for pull mode. The Stop hook
# (check-still-actionable.sh) fires only when a turn ends; a session idle with ready cards is woken here.
# Contract (code.claude.com/docs/en/hooks): a Notification hook cannot block or modify notifications and
# its exit code, stderr and stdout are ignored, so a plain one cannot nudge the agent; the documented
# "asyncRewake": true runs a command hook in the background and wakes Claude on exit 2 (stderr shown as a
# system reminder). UNVERIFIED: the docs do not say asyncRewake applies to the Notification event; if the
# wake does not happen, this hook is a harmless no-op (it never blocks).
# Behaviour: pull mode on (lib/pull-mode.sh) AND `claim-card.sh ready` lists a card of the run scope, if set -> one line
# on stderr, exit 2 (the wake signal). Every other path is silent and exits 0 (pull mode off, no ready
# card, a failing or hung ready list, no maxine-agents.json, another notification type, an unsafe or
# unwritable state file). The payload (session_id, transcript_path, notification_type) is parse-only.
set -uo pipefail

_inudge_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_inudge_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_inudge_dir/../lib/pull-mode.sh"
# shellcheck source=/dev/null
. "$_inudge_dir/../lib/bounded.sh"
# shellcheck source=/dev/null
. "$_inudge_dir/../lib/session-id.sh"

devloop_enabled || exit 0

_inudge_payload=$(cat 2>/dev/null || true)

# one string field out of the flat payload JSON; parse-only
_inudge_field() {
    printf '%s' "$_inudge_payload" | tr -d '\n' \
        | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

ntype=$(_inudge_field notification_type)
case "$ntype" in ''|idle_prompt) ;; *) exit 0 ;; esac

repo_root=$(_devloop_repo_root 2>/dev/null) || exit 0
[ -n "$repo_root" ] || exit 0

pm=$(devloop_pull_mode_effective "$repo_root" 2>/dev/null || true)
[ "${pm%% *}" = "on" ] || exit 0
why=""
[ "${pm#* }" != unproven-off ] || why=" An off without proof was ignored (no by: owner or by: drained line over an armed on): the owner types /maxine-agents:pull-stop, or run pull-mode.sh off once the loop is drained."

sid=$(_inudge_field session_id | tr -c 'A-Za-z0-9._-' '_')
[ -n "$sid" ] || sid=$(devloop_session_id 2>/dev/null | tr -c 'A-Za-z0-9._-' '_')
[ -n "$sid" ] || sid=unknown

tp=$(_inudge_field transcript_path)
stamp=""
if [ -n "$tp" ] && [ -f "$tp" ]; then
    stamp=$(stat -c %Y "$tp" 2>/dev/null || stat -f %m "$tp" 2>/dev/null || true)
fi
case "$stamp" in ''|*[!0-9]*) stamp="m$(( $(date +%s 2>/dev/null || echo 0) / 60 ))" ;; esac

# Bounds (the Stop hook's escape hatches do not cover a Notification wake, so this hook carries its own):
#  - once per idle stretch: the gitignored .claude/.idle-nudge.log holds "<sid> <stamp> <head> <n>"; stamp
#    is the transcript's mtime (a minute bucket when there is no transcript), so the same stamp is silent;
#  - at most pullMode.maxIdleNudges (default 3; a value below 1 reads as 3, so the bound cannot be turned
#    off) nudges while the first ready card stays the same; a different head resets the count;
#  - the dedupe record is written BEFORE the nudge, and a failed write means no nudge.
# The first ready id is printed only if it is shaped like a card id (the line reaches the model);
# otherwise only the count is. The nudge asks nothing of the owner.
# the state file: never follow a link, never write anything but a regular file inside .claude
cdir="$repo_root/.claude"
log="$cdir/.idle-nudge.log"
_inudge_state_ok() {
    [ -d "$cdir" ] && [ ! -L "$cdir" ] || return 1
    [ ! -L "$log" ] || return 1
    [ ! -e "$log" ] || [ -f "$log" ] || return 1
    return 0
}
_inudge_state_ok || exit 0

prev=""
[ -f "$log" ] && prev=$(awk -v s="$sid" '$1 == s { print; exit }' "$log" 2>/dev/null)
pstamp=$(printf '%s' "$prev" | awk '{ print $2 }')
phead=$(printf '%s' "$prev" | awk '{ print $3 }')
pcount=$(printf '%s' "$prev" | awk '{ print $4 }')
case "$pcount" in ''|*[!0-9]*) pcount=0 ;; esac
[ "$pstamp" != "$stamp" ] || exit 0

claim="$_inudge_dir/../scripts/claim-card.sh"
[ -f "$claim" ] || exit 0
ready=$(cd "$repo_root" 2>/dev/null && devloop_bounded 20 bash "$claim" ready </dev/null 2>/dev/null) || exit 0
ready=$(printf '%s\n' "$ready" | grep -v '^[[:space:]]*#' | grep -v '^[[:space:]]*$')
[ -n "$ready" ] || exit 0
# With a run scope only its cards count. An epic item needs the cards' epics: when they cannot be read, stay silent.
scope=$(devloop_pull_mode_run_scope "$repo_root" 2>/dev/null) || scope=""
if [ -n "$scope" ]; then
    epics=""
    case " $scope" in (*" epic:"*)
        epics=$(cd "$repo_root" 2>/dev/null && devloop_bounded 20 bash "$_inudge_dir/../scripts/swarm-scheduler.sh" cards </dev/null 2>/dev/null) || exit 0 ;;
    esac
    ready=$(devloop_pull_mode_in_scope "$scope" "$ready" "$epics" | tr ' ' '\n')
    [ -n "$ready" ] || exit 0
fi
n=$(printf '%s\n' "$ready" | wc -l | tr -d ' ')
first=$(printf '%s\n' "$ready" | head -1)
head_tok=$(printf '%s' "$first" | tr -c 'A-Za-z0-9_-' '_' | cut -c1-64)
[ -n "$head_tok" ] || head_tok=x

max=$(devloop_config pullMode.maxIdleNudges 3 2>/dev/null || true)
case "$max" in ''|*[!0-9]*) max=3 ;; esac
[ "$max" -ge 1 ] || max=3
[ "$phead" = "$head_tok" ] || pcount=0
[ "$pcount" -lt "$max" ] || exit 0
count=$((pcount + 1))

# record this idle stretch before speaking; a failed write means no nudge (never spam)
tmpf=$(mktemp "$cdir/.idle-nudge.XXXXXX" 2>/dev/null) || exit 0
# the Stop hook counts a leftover temp file as uncommitted work unless its name ends in .log
mv "$tmpf" "$tmpf.log" 2>/dev/null || { rm -f "${tmpf:?}" 2>/dev/null; exit 0; }
tmpf="$tmpf.log"
if { [ -f "$log" ] && awk -v s="$sid" '$1 != s' "$log" 2>/dev/null | tail -n 49; printf '%s %s %s %s\n' "$sid" "$stamp" "$head_tok" "$count"; } > "$tmpf" 2>/dev/null \
    && _inudge_state_ok && mv "$tmpf" "$log" 2>/dev/null; then
    :
else
    rm -f "${tmpf:?}" 2>/dev/null
    exit 0
fi

label=""
if printf '%s\n' "$first" | grep -Eq '^[A-Za-z][A-Za-z0-9_-]{0,31}$'; then label=" (next: $first)"; fi
printf 'maxine-agents pull mode is on and %s card(s) are ready%s: continue the loop: rank and pull the next ready card (steps in %s/commands/orchestrate.md), no question needed.%s\n' "$n" "$label" "${CLAUDE_PLUGIN_ROOT:-$(cd "$_inudge_dir/.." && pwd)}" "$why" >&2
exit 2
