#!/bin/bash
# tests/check-agent-liveness.sh -- selftest for
# plugins/maxine-agents/scripts/agent-liveness.sh (AI-team S3, R-LIVENESS).
#
#   - THE HEADLINE CASE: transcript MTIME advances while byte size stays
#     frozen and the quiet clock is past soft -> verdict quiet (mtime is
#     a documented liar; byte growth is the truth). Observed live: a
#     one-hour stall with a moving mtime.
#   - byte growth -> fresh, journal last_bytes advances (the next probe's
#     baseline), quiet clock resets.
#   - a fresh branch-tip commit -> fresh even with a frozen transcript.
#   - quiet >= hard -> stalled (rc 11); worktree AND branch gone -> dead
#     (rc 12); no lane -> dead.
#   - nudge bookkeeping: quiet reports nudged=no, note-nudge flips it.
#   - scan emits one line per ACTIVE lane; rc 0.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
live="$plugin_root/scripts/agent-liveness.sh"
lane="$plugin_root/scripts/swarm-lane.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-agent-liveness-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

check_not_contains() {
    case "$3" in
        *"$2"*) report "$1 (did not expect [$2] in [$3])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

backdate() { # backdate <card> <iso>
    local f="$work/.git/maxine-agents/swarm/lanes/$1.json"
    sed 's/"updated_ts":"[^"]*"/"updated_ts":"'"$2"'"/' "$f" > "$f.new" && mv "$f.new" "$f"
}

# =============================================================================
# Fixture: repo + origin + a lane branch with an OLD tip + a transcript.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Liveness Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
: > "$work/README.md"
git -C "$work" add README.md
GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" branch -q worktree-agent-x1   # tip = the OLD init commit

transcript="$tmp/agent-x1.jsonl"
printf 'line one\nline two\n' > "$transcript"

(cd "$work" && "$lane" set FIX1 state=implementing branch=worktree-agent-x1 "transcript=$transcript" last_bytes=0) >/dev/null

# =============================================================================
# 1. First probe sees byte growth (0 -> current): fresh, baseline advances.
# =============================================================================
out=$(cd "$work" && "$live" probe FIX1); rc=$?
check_rc "byte growth -> fresh (rc 0)" 0 "$rc"
check_contains "verdict line says fresh with a positive delta" "fresh FIX1" "$out"
got=$(cd "$work" && "$lane" get FIX1)
sz=$(wc -c < "$transcript" | tr -d ' ')
check_contains "journal baseline advanced to the current size" "\"last_bytes\":$sz" "$got"

# =============================================================================
# 2. THE MTIME LIE: mtime advances, zero new bytes, quiet past soft -> quiet.
# =============================================================================
touch "$transcript"
backdate FIX1 "2026-01-01T00:00:00Z"
out=$(cd "$work" && "$live" probe FIX1); rc=$?
check_rc "mtime-only activity is NOT progress -> quiet past soft... (rc 10 or 11 by age)" 11 "$rc"
check_contains "the ancient quiet spell reads stalled" "stalled FIX1" "$out"
check_contains "zero byte delta reported" "bytes=+0" "$out"

# =============================================================================
# 3. Soft-vs-hard boundaries via env knobs and a controlled backdate.
# =============================================================================
recent=$(date -u -d "-20 minutes" +%FT%TZ 2>/dev/null || date -u -v -20M +%FT%TZ 2>/dev/null)
backdate FIX1 "$recent"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=15 MAXINE_AGENTS_SWARM_STALLHARDMINUTES=45 "$live" probe FIX1); rc=$?
check_rc "20m quiet with soft=15 hard=45 -> quiet (rc 10)" 10 "$rc"
check_contains "quiet verdict named" "quiet FIX1" "$out"
check_contains "not yet nudged" "nudged=no" "$out"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=30 "$live" probe FIX1); rc=$?
check_rc "20m quiet with soft=30 -> still fresh (rc 0)" 0 "$rc"

# LOOP252: stallHardMinutes is capped at 1440 here too (as in agent-watchdog.sh). With
# stallHardMinutes=99999 a lane quiet for 1441 minutes is stalled; uncapped it would read quiet.
old=$(date -u -d "-1441 minutes" +%FT%TZ 2>/dev/null || date -u -v -1441M +%FT%TZ 2>/dev/null)
backdate FIX1 "$old"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=15 MAXINE_AGENTS_SWARM_STALLHARDMINUTES=99999 "$live" probe FIX1); rc=$?
check_rc "LOOP252: hard=99999 is capped at 1440 -> 1441m quiet is stalled (rc 11)" 11 "$rc"
check_contains "LOOP252: capped hard names the stalled verdict" "stalled FIX1" "$out"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=15 MAXINE_AGENTS_SWARM_STALLHARDMINUTES=99999999999 "$live" probe FIX1); rc=$?
check_rc "LOOP252: a 11-digit hard goes to the ceiling -> stalled (rc 11)" 11 "$rc"
# unchanged behaviour (a leading-zero value already read as decimal in [ ]; the stripping itself
# is covered by tests/check-num-knob.sh)
ten=$(date -u -d "-10 minutes" +%FT%TZ 2>/dev/null || date -u -v -10M +%FT%TZ 2>/dev/null)
backdate FIX1 "$ten"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=08 MAXINE_AGENTS_SWARM_STALLHARDMINUTES=045 "$live" probe FIX1); rc=$?
check_rc "unchanged behaviour: soft=08 reads as 8 -> 10m quiet is quiet (rc 10)" 10 "$rc"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=012 "$live" probe FIX1); rc=$?
check_rc "unchanged behaviour: soft=012 reads as 12 -> 10m quiet is fresh (rc 0)" 0 "$rc"
backdate FIX1 "$recent"

# =============================================================================
# 4. Nudge bookkeeping.
# =============================================================================
(cd "$work" && "$live" note-nudge FIX1) >/dev/null
backdate FIX1 "$recent"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_STALLSOFTMINUTES=15 "$live" probe FIX1)
check_contains "after note-nudge the quiet verdict reports nudged=yes" "nudged=yes" "$out"

# =============================================================================
# 5. A fresh branch-tip commit is progress even with a frozen transcript.
# =============================================================================
git -C "$work" checkout -q worktree-agent-x1
printf 'work\n' >> "$work/README.md"
git -C "$work" add README.md && git -C "$work" commit -q -m "implementer progress"
git -C "$work" checkout -q main
backdate FIX1 "2026-01-01T00:00:00Z"
out=$(cd "$work" && "$live" probe FIX1); rc=$?
check_rc "a recent branch tip -> fresh despite frozen bytes + old clock" 0 "$rc"
check_contains "fresh via the tip signal" "fresh FIX1" "$out"

# =============================================================================
# 6. dead: worktree AND branch gone; and a card with no lane at all.
# =============================================================================
(cd "$work" && "$lane" set FIX9 state=implementing branch=worktree-agent-gone "worktree=$tmp/nope" "transcript=$tmp/none.jsonl" last_bytes=0) >/dev/null
backdate FIX9 "2026-01-01T00:00:00Z"
out=$(cd "$work" && "$live" probe FIX9); rc=$?
check_rc "no worktree + no branch + no progress -> dead (rc 12)" 12 "$rc"
(cd "$work" && "$live" probe NEVERLANED) >/dev/null 2>&1; rc=$?
check_rc "a card with no lane probes dead (rc 12)" 12 "$rc"

# =============================================================================
# 6b. A frozen transcript size must not read as a stall while the lane's
#     worktree is being written (a changed path newer than the soft threshold).
# =============================================================================
git -C "$work" worktree add -q "$tmp/wt-x2" -b worktree-agent-x2 main >/dev/null 2>&1
t2="$tmp/agent-x2.jsonl"
printf 'frozen\n' > "$t2"
sz2=$(wc -c < "$t2" | tr -d ' ')
(cd "$work" && "$lane" set FIX2 state=implementing branch=worktree-agent-x2 "worktree=$tmp/wt-x2" "transcript=$t2" "last_bytes=$sz2") >/dev/null
backdate FIX2 "2026-01-01T00:00:00Z"
out=$(cd "$work" && "$live" probe FIX2); rc=$?
check_rc "frozen bytes + clean worktree + old clock -> stalled (control)" 11 "$rc"
printf 'wip\n' > "$tmp/wt-x2/new-file.txt"
out=$(cd "$work" && "$live" probe FIX2); rc=$?
check_rc "frozen bytes + a freshly written worktree path -> fresh (rc 0)" 0 "$rc"
check_contains "fresh via the worktree signal" "fresh FIX2" "$out"
touch -t 202601010000 "$tmp/wt-x2/new-file.txt"
backdate FIX2 "2026-01-01T00:00:00Z"
out=$(cd "$work" && "$live" probe FIX2); rc=$?
check_rc "an OLD changed path is not progress -> stalled" 11 "$rc"

# =============================================================================
# 7. scan.
# =============================================================================
out=$(cd "$work" && "$live" scan); rc=$?
check_rc "scan exits 0" 0 "$rc"
check_contains "scan probes FIX1" "FIX1" "$out"
check_contains "scan probes FIX9" "FIX9" "$out"

# LOOP236: the lane-line reader runs in the C locale. Under a UTF-8 locale GNU sed's . and
# [^"] do not match an invalid byte, so a \377 in progress made scan print the card and
# branch of a live lane as garbage / <no-lane>.
utf=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
done
if [ -n "$utf" ]; then
    git -C "$work" branch -q worktree-agent-u1
    pv=$(printf 'p\377X'); pv="${pv%X}"
    (cd "$work" && LC_ALL="$utf" "$lane" set UTF1 state=implementing branch=worktree-agent-u1 "transcript=$transcript" last_bytes=0 "progress=$pv") >/dev/null
    out=$(cd "$work" && LC_ALL="$utf" "$live" scan); rc=$?
    check_rc "LOOP236: scan exits 0 under $utf with an invalid byte in a lane" 0 "$rc"
    uline=$(printf '%s\n' "$out" | grep ' UTF1 ')
    printf '%s\n' "$uline" | grep -q '^[a-z]* UTF1 .*branch=worktree-agent-u1$'; rc=$?
    check_rc "LOOP236: invalid byte under $utf: scan names the card and its branch (exact line)" 0 "$rc"
    printf '%s\n' "$out" | LC_ALL=C grep -q '^[a-z]* UTF1.*branch=<no-lane>$'; rc=$?
    check_rc "LOOP236: invalid byte under $utf: the lane is not <no-lane>" 1 "$rc"
else
    echo "note - no UTF-8 locale on this host; skipping the LOOP236 invalid-byte row"
fi

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-agent-liveness: ok (all checks passed)"
    exit 0
fi
echo "check-agent-liveness: $fail check(s) failed" >&2
exit 1
