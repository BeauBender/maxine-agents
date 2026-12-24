#!/bin/bash
# tests/check-still-actionable-claims.sh -- selftest for the held-claims block
# of plugins/maxine-agents/hooks/check-still-actionable.sh (LOOP132).
#
# The Stop hook used to print every claim on origin, on every stop: a repo
# with a peer session and a pile of long-expired claims got a ~15 line block
# 50+ times a session. It now lists THIS session's claims in full, folds each
# other LIVE holder to one "N claims held by <holder> (live)" line, and folds
# every other expired claim to one "N expired claims on other hosts (oldest
# 5w) -- reap with <command>" line. Reaping stays an explicit act: the hook
# only names the command.
#
# Fixture: a bare origin with real claim/* refs whose commit messages carry
# the holder, timestamp and lease (the shape claim-card.sh writes), driven
# through the real hook. bash-3.2-safe; no process substitution.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
hook="$repo_root/plugins/maxine-agents/hooks/check-still-actionable.sh"
. "$script_dir/lib/hermetic-git.sh"
. "$repo_root/plugins/maxine-agents/lib/session-id.sh"
. "$repo_root/plugins/maxine-agents/lib/claims-summary.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-still-claims-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# LOOP361: the machine token lives under HOME; keep it (and its mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
trap 'rm -rf "${tmp:?}"' EXIT
unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID GIT_SSH_COMMAND GIT_SSH
MAXINE_AGENTS_SESSION_ID=mysess
export MAXINE_AGENTS_SESSION_ID

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_line() {
    if printf '%s\n' "$3" | grep -qxF -- "$2"; then
        report "$1" 0
    else
        echo "  expected line: $2" >&2
        report "$1" 1
    fi
}
check_absent() {
    if printf '%s\n' "$3" | grep -qF -- "$2"; then
        echo "  unexpected text: $2" >&2
        report "$1" 1
    else
        report "$1" 0
    fi
}

# iso_ago <seconds> -- UTC ISO8601 timestamp that many seconds in the past
now=$(date -u +%s)
iso_ago() {
    local e=$((now - $1))
    date -u -r "$e" +%FT%TZ 2>/dev/null || date -u -d "@$e" +%FT%TZ
}
DAY=86400

origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude"
printf '{"enabled": true}' > "$work/.claude/maxine-agents.json"
git -C "$work" add .claude/maxine-agents.json
git -C "$work" commit -q -m "fixture: config"
git -C "$work" push -q origin HEAD:main
tree=$(git -C "$work" rev-parse 'HEAD^{tree}')
base=$(git -C "$work" rev-parse HEAD)

# mkclaim <id> <message> -- (re)write a claim ref whose tip commit has that message
mkclaim() {
    local tip
    tip=$(git -C "$work" commit-tree "$tree" -p "$base" -m "$2")
    git -C "$work" push -q --force origin "${tip}:refs/maxine-agents/claim/$1"
}
rmclaim() { git -C "$work" push -q origin ":refs/maxine-agents/claim/$1"; }

me="$(devloop_session_identity)"
host_user="$(devloop_machine_token)/agent"
peer="peerhost/peeruser/peersess"
reap_cmd="\"$repo_root/plugins/maxine-agents/scripts/claim-card.sh\" reap"

# this session: one fresh, one expired (own is never folded), one legacy 2-part
mkclaim OWN1 "claim OWN1 by $me at $(iso_ago 3600) (lease 6h)"
mkclaim OWN2 "claim OWN2 by $me at $(iso_ago $((20 * DAY))) (lease 6h)"
mkclaim OWNLEG "claim OWNLEG by $host_user at $(iso_ago 7200) (lease 6h)"
# another LIVE session: two claims (plural), and a second holder with one
mkclaim PEER1 "claim PEER1 by $peer at $(iso_ago 7200) (lease 6h)"
mkclaim PEER2 "claim PEER2 by $peer at $(iso_ago 600) (lease 6h)"
mkclaim SOLO1 "claim SOLO1 by solohost/solouser/solosess at $(iso_ago 60) (lease 6h)"
# same machine token as this session, DIFFERENT sid: a different session
mkclaim SIB1 "claim SIB1 by $host_user/othersess at $(iso_ago 1800) (lease 6h)"
# seven expired claims on other machine tokens: six at 5w, one at 6d
mkclaim OLD1 "claim OLD1 by oldhost/olduser/s1 at $(iso_ago $((36 * DAY))) (lease 6h)"
mkclaim OLD2 "claim OLD2 by oldhost/olduser/s2 at $(iso_ago $((35 * DAY))) (lease 6h)"
mkclaim OLD3 "claim OLD3 by oldhost/olduser/s3 at $(iso_ago $((35 * DAY))) (lease 6h)"
mkclaim OLD4 "claim OLD4 by oldhost2/olduser/s4 at $(iso_ago $((35 * DAY))) (lease 6h)"
mkclaim OLD5 "claim OLD5 by oldhost2/olduser/s5 at $(iso_ago $((35 * DAY))) (lease 6h)"
mkclaim OLD6 "claim OLD6 by oldhost3/olduser/s6 at $(iso_ago $((35 * DAY))) (lease 6h)"
mkclaim OLD7 "claim OLD7 by oldhost3/olduser/s7 at $(iso_ago $((6 * DAY))) (lease 6h)"
# a claim whose message does not parse is shown, never silently folded away
mkclaim ODD1 "hand-made claim, no holder or time"

# folded -- what the hook makes of the real list, before it cuts it to three entries
folded() { devloop_claims_summarize "$(cd "$work" && "$repo_root/plugins/maxine-agents/scripts/claim-card.sh" list 2>/dev/null)" "$reap_cmd"; }
refs_before=$(git -C "$work" ls-remote origin 'refs/maxine-agents/claim/*' | sort)

out=$(printf '{}' | (cd "$work" && "$hook") 2>&1)
rc=$?
printf '%s\n' "$out" | sed 's/^/  | /'

report "stop with held claims still exits 0 (pull-mode off)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_line "block header kept" "  - held claim(s):" "$out"
report "the hook shows three entries, then the number of the rest and the command that lists them" "$(printf '%s\n' "$out" | grep -A4 'held claim(s):' | tail -1 \
    | grep -qxF "      and 5 more: \"$repo_root/plugins/maxine-agents/scripts/claim-card.sh\" list" && echo 0 || echo 1)"
hook_out="$out"
out=$(folded)
# own session: full
for id in OWN1 OWN2 OWNLEG ODD1; do
    if printf '%s\n' "$out" | grep -qE "^$id: "; then
        report "own/unparseable claim $id is listed in full" 0
    else
        report "own/unparseable claim $id is listed in full" 1
    fi
done
# live holders: one line each
check_line "live peer with two claims folds to one line" \
    "2 claims held by $peer (live)" "$out"
check_line "live holder with one claim folds to one singular line" \
    "1 claim held by solohost/solouser/solosess (live)" "$out"
check_line "same host+user but another sid is a foreign live holder" \
    "1 claim held by $host_user/othersess (live)" "$out"
# expired foreign: one line, oldest age, the real reap command
check_line "seven expired claims fold to one line with the oldest age and the reap command" \
    "7 expired claims on other hosts (oldest 5w) -- reap with $reap_cmd" "$out"
# foreign ids never listed
for id in PEER1 PEER2 SOLO1 SIB1 OLD1 OLD2 OLD3 OLD4 OLD5 OLD6 OLD7; do
    check_absent "foreign claim $id is not listed" "$id" "$out$hook_out"
done
# all of it is short: 4 full rows + 3 live + 1 expired; the block has a header, 3 of them and the rest's line
block_lines=$(printf '%s\n' "$out" | grep -c .)/$(printf '%s\n' "$hook_out" | sed -n '/held claim(s):/,$p' | grep -c .)
report "8 lines, of which the block shows 5 with its header (got $block_lines)" "$([ "$block_lines" = 8/5 ] && echo 0 || echo 1)"
# reaping is an explicit act, never the hook's
refs_after=$(git -C "$work" ls-remote origin 'refs/maxine-agents/claim/*' | sort)
report "the hook releases nothing: every claim ref is still on origin" "$([ "$refs_before" = "$refs_after" ] && echo 0 || echo 1)"

# oldest-age unit: days under two weeks; singular noun for one claim
mkclaim OLD1 "claim OLD1 by oldhost/olduser/s1 at $(iso_ago $((3 * DAY))) (lease 6h)"
for id in OLD2 OLD3 OLD4 OLD5 OLD6 OLD7 ODD1 OWN2; do
    rmclaim "$id"
done
out=$(folded)
check_line "oldest age in days when under a week" \
    "1 expired claim on other hosts (oldest 3d) -- reap with $reap_cmd" "$out"

# only own claims: no summary lines at all
for id in OLD1 PEER1 PEER2 SOLO1 SIB1; do
    rmclaim "$id"
done
out=$(printf '{}' | (cd "$work" && "$hook") 2>&1)
check_absent "own claims only: no live summary line" "(live)" "$out"
check_absent "own claims only: no expired summary line" "expired claim" "$out"

# no claims: unchanged
for id in OWN1 OWNLEG; do
    rmclaim "$id"
done
out=$(printf '{}' | (cd "$work" && "$hook") 2>&1)
check_line "no claims: unchanged line" "  - no held claims" "$out"

# A stalled origin or a credential prompt must not hold the session at Stop.
# A stub git first on PATH records the prompt knobs of the list's ls-remote (which then runs for real)
# and stalls the SECOND fetch of the list, so the first claim has already been printed when the list
# stalls. The stub writes its own pid to a file under $tmp and execs the sleep, so that pid is the
# stalled process. The hook must come back inside the bound, with every prompt knob set, leaving no
# child behind and showing none of the partial list.
stubdir="$tmp/stubbin"
mkdir -p "${stubdir:?}"
real_git=$(command -v git)
stub_log="$tmp/stub-git.log"
stub_pidfile="$tmp/stub-stall.pidfile"
stub_count="$tmp/stub-fetch.count"
printf '%s\n' '#!/bin/bash' \
    'if [ "$1" = ls-remote ]; then' \
    '    echo "GIT_TERMINAL_PROMPT=${GIT_TERMINAL_PROMPT-unset}" >> "$STUB_LOG"' \
    '    echo "GCM_INTERACTIVE=${GCM_INTERACTIVE-unset}" >> "$STUB_LOG"' \
    '    echo "SSH_ASKPASS_REQUIRE=${SSH_ASKPASS_REQUIRE-unset}" >> "$STUB_LOG"' \
    '    echo "GIT_SSH_COMMAND=${GIT_SSH_COMMAND-unset}" >> "$STUB_LOG"' \
    'fi' \
    'if [ "$1" = fetch ]; then' \
    '    echo x >> "$STUB_COUNT"' \
    '    n=$(wc -l < "$STUB_COUNT" | tr -d " ")' \
    '    if [ "$n" -ge 2 ]; then printf "%s\n" "$$" > "$STUB_PID_FILE"; exec sleep 60 >/dev/null 2>&1; fi' \
    'fi' \
    "exec \"$real_git\" \"\$@\"" > "${stubdir:?}/git"
chmod +x "${stubdir:?}/git"
mkclaim STALL1 "claim STALL1 by $me at $(iso_ago 60) (lease 6h)"
mkclaim STALL2 "claim STALL2 by $me at $(iso_ago 60) (lease 6h)"
t0=$(date +%s)
out=$(printf '{"stop_hook_active": false}' | (cd "$work" && STUB_LOG="$stub_log" STUB_PID_FILE="$stub_pidfile" STUB_COUNT="$stub_count" PATH="$stubdir:$PATH" "$hook") 2>&1)
rc=$?
elapsed=$(( $(date +%s) - t0 ))
report "stalled origin: hook returns inside 25s with exit 0 (rc=$rc, ${elapsed}s)" "$([ "$rc" -eq 0 ] && [ "$elapsed" -lt 25 ] && echo 0 || echo 1)"
for want in GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never SSH_ASKPASS_REQUIRE=never "GIT_SSH_COMMAND=ssh -o BatchMode=yes"; do
    report "stalled origin: the list ran with $want" "$(grep -qxF -- "$want" "$stub_log" 2>/dev/null && echo 0 || echo 1)"
done
check_line "stalled origin: the state report says the claims were not checked" \
    "  - held claims: not checked (the list did not finish in 15s)" "$out"
check_absent "stalled origin: a partial list is not shown" "STALL1" "$out"
# the stalled process is the pid the stub recorded: it must be gone once the hook has returned
stall_pid=$(head -n 1 "$stub_pidfile" 2>/dev/null)
gone=1
case "$stall_pid" in
    ''|*[!0-9]*) stall_pid="" ;;
    *)
        tries=0
        while kill -0 "$stall_pid" 2>/dev/null && [ "$tries" -lt 25 ]; do
            sleep 0.2
            tries=$((tries + 1))
        done
        kill -0 "$stall_pid" 2>/dev/null || gone=0
        ;;
esac
report "stalled origin: no stalled child is left behind (pid '${stall_pid:-none recorded}')" "$gone"
# only a process the poll still saw is signalled: a pid that is gone may already belong to someone else
[ "$gone" -eq 0 ] || [ -z "$stall_pid" ] || kill "$stall_pid" 2>/dev/null || true
rmclaim STALL1
rmclaim STALL2

# A list that fails without timing out is not "no held claims": the report says it was not checked.
stubdir2="$tmp/stubbin-fail"
mkdir -p "${stubdir2:?}"
printf '%s\n' '#!/bin/bash' \
    'case "$1" in (ls-remote) echo "GIT_SSH_COMMAND=${GIT_SSH_COMMAND-unset}" >> "$STUB_LOG2"; exit 3 ;; esac' \
    "exec \"$real_git\" \"\$@\"" > "${stubdir2:?}/git"
chmod +x "${stubdir2:?}/git"
mkclaim FAIL1 "claim FAIL1 by $me at $(iso_ago 60) (lease 6h)"
stub_log2="$tmp/stub-git-fail.log"
out=$(printf '{}' | (cd "$work" && STUB_LOG2="$stub_log2" GIT_SSH_COMMAND=my-ssh PATH="$stubdir2:$PATH" "$hook") 2>&1)
check_line "failed list: the state report says the list failed with its exit status" \
    "  - held claims: not checked (the list failed, exit 3)" "$out"
report "failed list: an operator's own ssh command reaches the list unchanged" "$(grep -qxF -- "GIT_SSH_COMMAND=my-ssh" "$stub_log2" 2>/dev/null && echo 0 || echo 1)"
check_absent "failed list: the report does not claim there are no held claims" "no held claims" "$out"
rmclaim FAIL1

# A repository with no origin has nothing to list: that stays "no held claims".
noorigin="$tmp/noorigin"
git init -q "$noorigin"
mkdir -p "$noorigin/.claude"
printf '{"enabled": true}' > "$noorigin/.claude/maxine-agents.json"
out=$(printf '{}' | (cd "$noorigin" && "$hook") 2>&1)
check_line "no origin: the report still says no held claims" "  - no held claims" "$out"

# Direct unit cases for lib/claims-summary.sh (devloop_claims_summarize),
# with a fixed clock: 2026-01-29T00:00:00Z = 1769644800.
. "$repo_root/plugins/maxine-agents/lib/claims-summary.sh"
me=$(devloop_session_identity)
now=1769644800
listing="A1: claim A1 by $me at 2026-01-01T00:00:00Z (lease 6h)
B1: claim B1 by peer/u/s2 at 2026-01-28T22:00:00Z (lease 6h)
B2: claim B2 by peer/u/s2 at 2026-01-28T23:00:00Z (lease 6h)
C1: claim C1 by old/u/s3 at 2026-01-01T00:00:00Z (lease 6h)
C2: claim C2 by old/u/s3 at 2026-01-27T00:00:00Z (lease 6h)
garbled row"
sum=$(devloop_claims_summarize "$listing" REAP "$now")
check_line "claims-summary.sh: own claim listed in full, even when expired" \
    "A1: claim A1 by $me at 2026-01-01T00:00:00Z (lease 6h)" "$sum"
check_line "claims-summary.sh: unparseable row listed in full" "garbled row" "$sum"
check_line "claims-summary.sh: live peer folded to one line" "2 claims held by peer/u/s2 (live)" "$sum"
check_line "claims-summary.sh: expired foreign claims folded, oldest in weeks" \
    "2 expired claims on other hosts (oldest 4w) -- reap with REAP" "$sum"
report "claims-summary.sh: exactly four lines" "$([ "$(printf '%s\n' "$sum" | wc -l | tr -d ' ')" = "4" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then
    echo "check-still-actionable-claims: all passed"
    exit 0
fi
echo "check-still-actionable-claims: $fail failure(s)" >&2
exit 1
