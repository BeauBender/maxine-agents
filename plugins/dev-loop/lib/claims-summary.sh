# shellcheck shell=bash
# lib/claims-summary.sh -- fold a `claim-card.sh list` listing to the lines a Stop hook should show.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe. Needs lib/session-id.sh sourced first.
# Why: the Stop hook printed every claim on origin; other sessions' claims and long-dead leases buried
# the line that matters. The fold keeps what the reader can act on and counts the rest:
#   this session's claims (holder == devloop_session_identity, or a 2-part "<machine token>/agent"
#   holder) listed in full; a release tombstone omitted; an unparseable line listed in full; another
#   holder with a live lease -> "N claim(s) held by <holder> (live)"; an expired one -> one line, count +
#   oldest age + the reap command. It hides rows, never releases: reaping stays an explicit act.
# Input line shape (claim-card.sh list, either backend):
#   <id>: claim <id> by <holder> at <ISO8601Z> (lease <N>h)[ (<age>)]

# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/claim-tombstone.sh"

# _claims_epoch <ISO8601Z> -- epoch seconds, or 0 when unparseable. BSD date
# first (macOS stock; TZ=UTC because -j -f reads the trailing Z as a
# literal and would parse local time), then GNU, as claim-card.sh reap does.
_claims_epoch() {
    TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null \
        || date -u -d "$1" +%s 2>/dev/null \
        || echo 0
}

# _claims_age_label <seconds> -- "5w" (>= 7d), "6d" (>= 1d), else "3h".
_claims_age_label() {
    local s="$1"
    if [ "$s" -ge 604800 ]; then
        printf '%sw' $((s / 604800))
    elif [ "$s" -ge 86400 ]; then
        printf '%sd' $((s / 86400))
    else
        printf '%sh' $((s / 3600))
    fi
}

# devloop_claims_summarize <listing> <reap-command> [now-epoch]
# Prints the folded listing, one row per line, no indentation.
devloop_claims_summarize() {
    local listing="$1" reap_cmd="$2" now="${3:-}"
    local me legacy_me line holder ts lease_h epoch age lease_s
    local own_rows="" live_holders="" exp_count=0 exp_oldest=0
    [ -n "$now" ] || now=$(date -u +%s)
    # a reporter: with no machine token nothing is "mine" (never match on an empty-token "/agent")
    me=$(devloop_session_identity 2>/dev/null) || me=""
    legacy_me=""
    [ -z "$me" ] || legacy_me="${me%/*}"

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        if devloop_claim_is_tombstone "${line#*: }"; then continue; fi
        holder=$(printf '%s' "$line" | sed -n 's/^[^ ]*: claim [^ ]* by \([^ ]*\) at .*/\1/p')
        ts=$(printf '%s' "$line" | sed -n 's/^.* at \([^ ]*\) (lease [0-9]*h).*/\1/p')
        lease_h=$(printf '%s' "$line" | sed -n 's/^.*(lease \([0-9]*\)h).*/\1/p')
        if [ -z "$holder" ] || [ -z "$ts" ] || [ -z "$lease_h" ]; then
            own_rows="${own_rows}${line}
"
            continue
        fi
        if [ "$holder" = "$me" ] || [ "$holder" = "$legacy_me" ] || devloop_identity_is_self "$holder"; then
            own_rows="${own_rows}${line}
"
            continue
        fi
        epoch=$(_claims_epoch "$ts")
        if [ "$epoch" -eq 0 ]; then
            own_rows="${own_rows}${line}
"
            continue
        fi
        age=$((now - epoch))
        lease_s=$((lease_h * 3600))
        if [ "$age" -le "$lease_s" ]; then
            live_holders="${live_holders}${holder}
"
        else
            exp_count=$((exp_count + 1))
            [ "$age" -gt "$exp_oldest" ] && exp_oldest="$age"
        fi
    done <<EOF
$listing
EOF

    [ -z "$own_rows" ] || printf '%s' "$own_rows"
    if [ -n "$live_holders" ]; then
        # one line per holder, count first; sort|uniq -c is the bash-3.2
        # stand-in for an associative array
        printf '%s' "$live_holders" | sort | uniq -c | while read -r n h; do
            if [ "$n" -eq 1 ]; then
                printf '%s claim held by %s (live)\n' "$n" "$h"
            else
                printf '%s claims held by %s (live)\n' "$n" "$h"
            fi
        done
    fi
    if [ "$exp_count" -gt 0 ]; then
        printf '%s expired claim%s on other hosts (oldest %s) -- reap with %s\n' \
            "$exp_count" "$([ "$exp_count" -eq 1 ] || echo s)" \
            "$(_claims_age_label "$exp_oldest")" "$reap_cmd"
    fi
}
