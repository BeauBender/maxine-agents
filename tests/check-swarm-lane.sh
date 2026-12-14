#!/bin/bash
# tests/check-swarm-lane.sh -- selftest for
# plugins/maxine-agents/scripts/swarm-lane.sh (AI-team S2): the lane journal
# inside .git + the recover resume view.
#
#   - set: creates inside <git-dir>/maxine-agents/swarm/lanes, stamps
#     spawn_ts/updated_ts, merges (existing fields survive a partial
#     set), numeric fields emit as JSON numbers; tree stays byte-clean.
#   - get/list/active/clear semantics; stalled --minutes on updated_ts.
#   - recover classifications: live-worktree lane -> revive; branch-only
#     -> respawn-from-wip; reviewing -> re-review; queued -> re-queue;
#     terminal -> finalize-or-clear; journal-less branch ->
#     orphan-branch; journal-less claim -> release-candidate.
#   - AR-15 (pre-merge review): _sl_json_str escapes \r like the other
#     three JSON escapers in the codebase.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
lane="$plugin_root/scripts/swarm-lane.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-swarm-lane-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1   # physical: git prints /private/var for a macOS /var TMPDIR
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
        *"$2"*) report "$1 (must NOT contain [$2])" 1 ;;
        *) report "$1" 0 ;;
    esac
}

# Count words that start with - (or '-) on any line; the lone -- of the
# <branch-lost -- ...> placeholder is not a branch word.
dash_words() {
    printf '%s\n' "$1" | awk '{ for (i = 1; i <= NF; i++) if ($i != "--" && (substr($i, 1, 1) == "-" || substr($i, 1, 2) == "\047-")) n++ } END { print n + 0 }'
}

# =============================================================================
# Fixture: repo with origin (recover consults ls-remote) + a worktree.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Lane Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
: > "$work/README.md"
mkdir -p "$work/.claude"; printf '{}' > "$work/.claude/maxine-agents.json"
git -C "$work" add README.md .claude/maxine-agents.json && git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main

# =============================================================================
# 1. set/get/list/active + merge semantics + clean tree.
# =============================================================================
before=$(git -C "$work" status --porcelain)
out=$(cd "$work" && "$lane" set FIX1 state=spawned branch=worktree-agent-a1 model=sonnet touches=src/a.sh,docs/); rc=$?
check_rc "set exits 0" 0 "$rc"
[ -f "$work/.git/maxine-agents/swarm/lanes/FIX1.json" ] \
    && report "lane journal lives inside .git" 0 \
    || report "expected .git/maxine-agents/swarm/lanes/FIX1.json" 1
after=$(git -C "$work" status --porcelain)
[ "$before" = "$after" ] && report "set leaves the tree byte-clean" 0 \
    || report "set dirtied the tree" 1
check_contains "record carries spawn_ts" '"spawn_ts":"' "$out"

(cd "$work" && "$lane" set FIX1 state=implementing rounds=1 last_bytes=4096) >/dev/null
got=$(cd "$work" && "$lane" get FIX1)
check_contains "partial set merges: branch survives" '"branch":"worktree-agent-a1"' "$got"
check_contains "partial set merges: new state landed" '"state":"implementing"' "$got"
check_contains "numeric fields emit as JSON numbers" '"last_bytes":4096' "$got"
check_contains "touches csv stored" '"touches":"src/a.sh,docs/"' "$got"

# get <card> <field>: one field's value; queued_tip (the merge queue's pre-rebase tip) is a kept key
(cd "$work" && "$lane" set FIX1 queued_tip=0123abcd) >/dev/null
got=$(cd "$work" && "$lane" get FIX1 queued_tip); rc=$?
check_rc "get <card> <field> exits 0 for a set field" 0 "$rc"
[ "$got" = "0123abcd" ] && report "get <card> queued_tip prints the bare value" 0 \
    || report "get <card> queued_tip printed [$got]" 1
got=$(cd "$work" && "$lane" get FIX1 branch)
[ "$got" = "worktree-agent-a1" ] && report "get <card> branch prints the bare value" 0 \
    || report "get <card> branch printed [$got]" 1
(cd "$work" && "$lane" get FIX1 pr) >/dev/null 2>&1; rc=$?
check_rc "get <card> <field> is rc 1 for a field the record lacks" 1 "$rc"
(cd "$work" && "$lane" get FIX1 'branch.*') >/dev/null 2>&1; rc=$?
check_rc "get <card> <field> refuses a field name outside [a-z_]" 2 "$rc"

# LOOP233: a value holding an escaped quote / backslash round-trips WHOLE through a
# merge (the readback used to cut at the first \" and rewrite the lane truncated).
(cd "$work" && "$lane" set QT1 state=implementing 'touches=a"b.md,src/*,c\d') >/dev/null
(cd "$work" && "$lane" set QT1 rounds=2) >/dev/null
got=$(cd "$work" && "$lane" get QT1)
check_contains "LOOP233: escaped-quote touches survive a merge whole" '"touches":"a\"b.md,src/*,c\\d"' "$got"
(cd "$work" && "$lane" clear QT1) >/dev/null

# LOOP233: a raw \001 in a free-text field survives a merge that does not override
# it (the decode must not use \001 as an internal marker; LOOP235: stored as \u0001).
(cd "$work" && "$lane" set QT2 state=implementing "progress=a$(printf '\001')b\\c") >/dev/null
(cd "$work" && "$lane" set QT2 rounds=2) >/dev/null
got=$(cd "$work" && "$lane" get QT2)
want=$(printf '"progress":"a\\u0001b\\\\c"')
check_contains "LOOP233: a raw \\001 and a backslash in progress survive a merge" "$want" "$got"
(cd "$work" && "$lane" clear QT2) >/dev/null

# LOOP234: a free-text value ending in one or two newlines survives a merge that does
# not override it ($(...) used to strip the trailing newlines on the readback).
for nl in 1 2; do
    if [ "$nl" = 1 ]; then pv=$(printf 'step\nX'); want='"progress":"step\n"'
    else pv=$(printf 'step\n\nX'); want='"progress":"step\n\n"'; fi
    pv="${pv%X}"
    (cd "$work" && "$lane" set QT3 state=implementing "progress=$pv") >/dev/null
    (cd "$work" && "$lane" set QT3 rounds=2) >/dev/null
    got=$(cd "$work" && "$lane" get QT3)
    check_contains "LOOP234: progress ending in $nl newline(s) survives a merge" "$want" "$got"
    (cd "$work" && "$lane" clear QT3) >/dev/null
done

# LOOP234: the awk encoder round-trips every special character (backslash, quote, tab,
# newline, CR, \001, UTF-8, &) through set -> merge -> get, byte for byte.
sp=$(printf 'a\\b"c\td\ne\rf\001g h\303\251 \342\234\223 &amp; \\&X'); sp="${sp%X}"
(cd "$work" && "$lane" set QT4 state=implementing "progress=$sp") >/dev/null
(cd "$work" && "$lane" set QT4 rounds=2) >/dev/null
got=$(cd "$work" && "$lane" get QT4)
want=$(printf '"progress":"a\\\\b\\"c\\td\\ne\\rf\\u0001g h\303\251 \342\234\223 &amp; \\\\&"')
check_contains "LOOP234: special characters round-trip through the encoder" "$want" "$got"
(cd "$work" && "$lane" clear QT4) >/dev/null

# LOOP234: the journal readers run in the C locale. Under a UTF-8 locale GNU sed's . and
# [^"\\] do not match an invalid byte, so one \377 in progress used to corrupt every other
# string field on the next merge (state became implementing\377"}) or lose the value.
utf=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
done
if [ -n "$utf" ]; then
    pv=$(printf 'p\377X'); pv="${pv%X}"
    (cd "$work" && LC_ALL="$utf" "$lane" set QT5 state=implementing touches=a.sh,b/ "progress=$pv") >/dev/null
    (cd "$work" && LC_ALL="$utf" "$lane" set QT5 rounds=2) >/dev/null
    got=$(cd "$work" && LC_ALL="$utf" "$lane" get QT5)
    check_contains "LOOP234: invalid byte under $utf: state intact" '"state":"implementing","touches":"a.sh,b/","rounds":2' "$got"
    check_contains "LOOP234: invalid byte under $utf: touches intact" '"touches":"a.sh,b/"' "$got"
    printf '%s' "$got" | grep -q '"spawn_ts":"[0-9TZ:-]*","updated_ts":"[0-9TZ:-]*","state"' \
        && report "LOOP234: invalid byte under $utf: spawn_ts/updated_ts intact" 0 \
        || report "LOOP234: invalid byte under $utf: spawn_ts/updated_ts corrupted in: $got" 1
    want=$(printf '"progress":"p\377"}')
    check_contains "LOOP234: invalid byte under $utf: progress byte-exact" "$want" "$got"
    n_q=$(cd "$work" && LC_ALL="$utf" "$lane" active | grep -c '"card":"QT5"')
    [ "$n_q" = "1" ] && report "LOOP234: the lane stays active under $utf" 0 \
        || report "LOOP234: lane QT5 not active under $utf (count $n_q)" 1
    (cd "$work" && "$lane" clear QT5) >/dev/null
else
    echo "note - no UTF-8 locale on this host; skipping the LOOP234 invalid-byte row"
fi

(cd "$work" && "$lane" set FIX2 state=merged branch=worktree-agent-b2) >/dev/null
(cd "$work" && "$lane" set FIX3 state=reviewing branch=worktree-agent-c3) >/dev/null
n_all=$(cd "$work" && "$lane" list | grep -c .)
[ "$n_all" = "3" ] && report "list shows all lanes" 0 || report "expected 3 lanes, got $n_all" 1
n_active=$(cd "$work" && "$lane" active | grep -c .)
[ "$n_active" = "2" ] && report "active excludes terminal states" 0 || report "expected 2 active, got $n_active" 1
n_rev=$(cd "$work" && "$lane" list --state reviewing | grep -c .)
[ "$n_rev" = "1" ] && report "list --state filters" 0 || report "expected 1 reviewing, got $n_rev" 1

(cd "$work" && "$lane" get NOPE) >/dev/null 2>&1; rc=$?
check_rc "get of an absent lane rc1" 1 "$rc"

# =============================================================================
# 2. stalled --minutes (backdate updated_ts by editing the journal line).
# =============================================================================
f="$work/.git/maxine-agents/swarm/lanes/FIX1.json"
sed 's/"updated_ts":"[^"]*"/"updated_ts":"2026-01-01T00:00:00Z"/' "$f" > "$f.new" && mv "$f.new" "$f"
out=$(cd "$work" && "$lane" stalled --minutes 30)
check_contains "a stale active lane is reported" '"card":"FIX1"' "$out"
check_not_contains "a fresh active lane is not" "FIX3" "$out"
out=$(cd "$work" && "$lane" stalled --minutes 99999999)
[ -z "$out" ] && report "a huge threshold reports nothing" 0 || report "expected empty (got: $out)" 1

# =============================================================================
# 3. recover classifications.
# =============================================================================
# FIX1: implementing, branch exists locally, worktree ALIVE.
wt="$tmp/wt-a1"
git -C "$work" worktree add -q -b worktree-agent-a1 "$wt" >/dev/null 2>&1
(cd "$work" && "$lane" set FIX1 "worktree=$wt") >/dev/null
# FIX4: implementing, worktree GONE, branch pushed to origin only.
git -C "$work" branch -q worktree-agent-d4
git -C "$work" push -q origin worktree-agent-d4
git -C "$work" branch -q -D worktree-agent-d4
(cd "$work" && "$lane" set FIX4 state=implementing branch=worktree-agent-d4 worktree="$tmp/gone-wt") >/dev/null
# FIX5: queued.
(cd "$work" && "$lane" set FIX5 state=queued branch=worktree-agent-e5) >/dev/null
# FIXW: parked in ci-wait by the merge queue (PR open, checks pending).
(cd "$work" && "$lane" set FIXW state=ci-wait branch=worktree-agent-f6 pr=7 src=abc head=def base=012) >/dev/null
# Orphan branch: no journal entry.
git -C "$work" branch -q worktree-agent-orphan
# Journal-less claim.
(cd "$work" && "$plugin_root/scripts/claim-card.sh" claim GHOST9) >/dev/null 2>&1

out=$(cd "$work" && "$lane" recover); rc=$?
check_rc "recover exits 0" 0 "$rc"
check_contains "live worktree -> revive" "revive FIX1 worktree-agent-a1" "$out"
check_contains "branch-only (remote) -> respawn-from-wip" "respawn-from-wip FIX4 worktree-agent-d4" "$out"
check_contains "reviewing -> re-review" "re-review FIX3 worktree-agent-c3" "$out"
check_contains "queued -> re-queue" "re-queue FIX5 worktree-agent-e5" "$out"
check_contains "ci-wait -> re-queue" "re-queue FIXW worktree-agent-f6" "$out"
lane6=$(cd "$work" && "$lane" get FIXW)
check_contains "the merge queue's src/head/base keys survive a set" '"src":"abc","head":"def","base":"012"' "$lane6"
check_contains "terminal -> finalize-or-clear" "finalize-or-clear FIX2" "$out"
check_contains "journal-less branch -> orphan-branch" "orphan-branch worktree-agent-orphan" "$out"
check_contains "journal-less claim -> release-candidate" "release-candidate GHOST9" "$out"

(cd "$work" && "$lane" clear FIX2) >/dev/null
(cd "$work" && "$lane" get FIX2) >/dev/null 2>&1; rc=$?
check_rc "clear removes the journal entry" 1 "$rc"

# =============================================================================
# 4. AR-15 (pre-merge review): _sl_json_str escapes a raw CR byte to the
#    two-char \r sequence, matching vsm.sh / harvest-review-comments.sh /
#    loop-telemetry.sh's escapers -- an UNESCAPED control character in a
#    JSON string is invalid per spec, and a raw CR in a field before this
#    fix would land byte-for-byte in the record.
# =============================================================================
out=$(cd "$work" && "$lane" set FIX6 branch="$(printf 'weird\rbranch')")
printf '%s' "$out" | grep -qF '\r' \
    && report "a CR byte in a field value is escaped to the two-char \\r sequence" 0 \
    || report "expected an escaped \\r sequence in: $out" 1
case "$out" in
    *"$(printf '\r')"*) report "no RAW (unescaped) CR byte reaches the record" 1 ;;
    *) report "no RAW (unescaped) CR byte reaches the record" 0 ;;
esac

# =============================================================================
# 5. LOOP92: phase / agent_id / progress keys round-trip; a partial set keeps
#    them; an UNDOCUMENTED key is dropped (the header used to claim unknown
#    keys pass through -- they never did; this pins the corrected contract).
# =============================================================================
out=$(cd "$work" && "$lane" set FIX7 state=implementing phase=tdd-red agent_id=ag_123 "progress=2/7 tests green" bogus=1)
check_contains "phase key round-trips" '"phase":"tdd-red"' "$out"
check_contains "agent_id key round-trips" '"agent_id":"ag_123"' "$out"
check_contains "progress key round-trips" '"progress":"2/7 tests green"' "$out"
check_not_contains "an undocumented key is dropped" "bogus" "$out"
(cd "$work" && "$lane" set FIX7 phase=tdd-green) >/dev/null
got=$(cd "$work" && "$lane" get FIX7)
check_contains "partial set: phase updated" '"phase":"tdd-green"' "$got"
check_contains "partial set: agent_id survives" '"agent_id":"ag_123"' "$got"
check_contains "partial set: progress survives" '"progress":"2/7 tests green"' "$got"

# =============================================================================
# 6. LOOP235: get/clear validate the card id like set (no path traversal), and
#    control bytes are escaped as \u00XX and decode back byte-exact.
#    The sentinels live inside this test's own tmp tree, at the exact path a
#    traversal from the lanes dir would hit (lanes = <git-common-dir>/maxine-agents/
#    swarm/lanes, so ../x is .../swarm/x and ../../x is .../maxine-agents/x).
# =============================================================================
gcd=$(git -C "$work" rev-parse --path-format=absolute --git-common-dir)
case "$gcd" in "$tmp"/*) ;; *) echo "check-swarm-lane: git dir $gcd is outside the test tmp tree" >&2; exit 1 ;; esac
printf 'sentinel\n' > "$gcd/maxine-agents/swarm/x.json"
printf 'sentinel\n' > "$gcd/maxine-agents/x.json"
for id in ../x ../../x .. . .hidden; do
    (cd "$work" && "$lane" get "$id") >/dev/null 2>&1; rc=$?
    [ "$rc" -ne 0 ] && report "get $id is refused (rc=$rc)" 0 || report "get $id is refused" 1
    (cd "$work" && "$lane" clear "$id") >/dev/null 2>&1; rc=$?
    [ "$rc" -ne 0 ] && report "clear $id is refused (rc=$rc)" 0 || report "clear $id is refused" 1
    (cd "$work" && "$lane" set "$id" state=spawned) >/dev/null 2>&1; rc=$?
    [ "$rc" -ne 0 ] && report "set $id is refused (rc=$rc)" 0 || report "set $id is refused" 1
done
# LOOP336: a non-ASCII letter is outside [A-Za-z0-9._-] in a UTF-8 locale too (bash 3.2 reads that
# range by collation there, so an unpinned validator accepted e-acute)
utf8_loc=$(locale -a 2>/dev/null | grep -m1 -iE '^(en_US|C)\.utf-?8$')
if [ -n "$utf8_loc" ]; then
    (cd "$work" && LC_ALL="$utf8_loc" "$lane" set "$(printf 'C\303\2511')" state=spawned) >/dev/null 2>&1; rc=$?
    [ "$rc" -ne 0 ] && report "set of a non-ASCII id is refused under $utf8_loc (rc=$rc)" 0 || report "set of a non-ASCII id is refused under $utf8_loc" 1
else
    echo "note - no UTF-8 locale installed: the non-ASCII id row is skipped"
fi
[ -f "$gcd/maxine-agents/swarm/x.json" ] && report "sentinel at lanes/../x.json survives" 0 || report "sentinel at lanes/../x.json survives" 1
[ -f "$gcd/maxine-agents/x.json" ] && report "sentinel at lanes/../../x.json survives" 0 || report "sentinel at lanes/../../x.json survives" 1
(cd "$work" && "$lane" set FIX-3.1 state=spawned) >/dev/null 2>&1; rc=$?
check_rc "a dotted real id (FIX-3.1) is still accepted" 0 "$rc"
(cd "$work" && "$lane" clear FIX-3.1) >/dev/null 2>&1

want=$(printf 'a\001b\033[31mc\177d')
(cd "$work" && "$lane" set CTL1 "progress=$want" state=implementing) >/dev/null
(cd "$work" && "$lane" set CTL1 rounds=2) >/dev/null
got=$(cd "$work" && "$lane" get CTL1)
# CTL2 gets the same bytes in one plain set; the merged CTL1 must store them identically.
(cd "$work" && "$lane" set CTL2 "progress=$want") >/dev/null
one=$(cd "$work" && "$lane" get CTL1 | sed -n 's/.*"progress":"\([^"]*\)".*/\1/p')
two=$(cd "$work" && "$lane" get CTL2 | sed -n 's/.*"progress":"\([^"]*\)".*/\1/p')
[ -n "$one" ] && [ "$one" = "$two" ] \
    && report "a control-byte progress is stored identically after a merge set" 0 \
    || report "a control-byte progress is stored identically after a merge set ([$one] vs [$two])" 1
check_contains "rounds=2 merged alongside the control bytes" '"rounds":2' "$got"
check_contains "ESC is stored as \\u001b" 'a\u0001b\u001b[31mc\u007fd' "$got"
if printf '%s' "$got" | LC_ALL=C grep -q "[$(printf '\001-\037\177')]"; then
    report "the stored line holds no raw byte in \\001-\\037 or \\177" 1
else
    report "the stored line holds no raw byte in \\001-\\037 or \\177" 0
fi
# Byte-exact round trip: re-encode through a second merge and compare the file line.
f1=$(cd "$work" && "$lane" get CTL1)
(cd "$work" && "$lane" set CTL1 phase=x) >/dev/null
f2=$(cd "$work" && "$lane" get CTL1)
case "$f2" in *'"progress":"a\u0001b\u001b[31mc\u007fd"'*) report "progress bytes survive a second merge unchanged" 0 ;; *) report "progress bytes survive a second merge unchanged" 1 ;; esac
# Decode check: source the decoder and compare bytes.
dec=$(sed -n '/^_sl_field() {/,/^}/p' "$lane")
decoded=$(eval "$dec"; _sl_field "$f1" progress; printf x)
decoded="${decoded%x}"
[ "$decoded" = "$want" ] && report "_sl_field decodes \\u00XX back to the exact bytes" 0 \
    || report "_sl_field decodes \\u00XX back to the exact bytes" 1
if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$f1" | python3 -c 'import json,sys; json.loads(sys.stdin.read(), strict=True)' 2>/dev/null \
        && report "the stored line parses as strict JSON (python3)" 0 \
        || report "the stored line parses as strict JSON (python3)" 1
elif command -v jq >/dev/null 2>&1; then
    printf '%s' "$f1" | jq -e . >/dev/null 2>&1 \
        && report "the stored line parses as strict JSON (jq)" 0 \
        || report "the stored line parses as strict JSON (jq)" 1
else
    echo "note - no python3 or jq: strict-JSON parse skipped"
fi

# =============================================================================
# 7. LOOP237: recover escapes the free text it prints, validates claim ids
#    (skip, not die), and the decoder accepts only what the encoder writes.
#    The lane lines are written BY HAND into this test's own lanes dir (set
#    would escape them) -- the shape a hand-edited or foreign journal has.
# =============================================================================
lanesdir="$gcd/maxine-agents/swarm/lanes"
printf '%s\n' '{"card":"EV1","state":"reviewing","branch":"worktree-agent-x\u000aACTION revive FAKE y"}' > "$lanesdir/EV1.json"
printf '%s\n' '{"card":"EV2","state":"queued","branch":"worktree-agent-\u001b[31mred"}' > "$lanesdir/EV2.json"
printf '%s\n' '{"card":"EV3\u000afinalize-or-clear FAKE3","state":"merged"}' > "$lanesdir/EV3.json"
# An invalid claim id on origin (git allows @ in a ref, the card-id check does not).
git -C "$work" push -q origin HEAD:refs/maxine-agents/claim/BAD@ID
out=$(cd "$work" && "$lane" recover 2>/dev/null); rc=$?
check_rc "LOOP237: recover exits 0 with hand-written control bytes and a bad claim id" 0 "$rc"
if printf '%s' "$out" | LC_ALL=C grep -q "$(printf '\033')"; then
    report "LOOP237: recover prints no raw ESC from a lane field" 1
else
    report "LOOP237: recover prints no raw ESC from a lane field" 0
fi
if printf '%s' "$out" | LC_ALL=C tr -d '\n' | LC_ALL=C grep -q "$(printf '[\001-\010\013-\037\177]')"; then
    report "LOOP237: recover prints no raw control byte (newline aside)" 1
else
    report "LOOP237: recover prints no raw control byte (newline aside)" 0
fi
check_contains "LOOP237: a newline in branch prints as \\u000a on the one ACTION line" \
    "re-review EV1 'worktree-agent-x\\u000aACTION revive FAKE y'" "$out"
check_contains "LOOP237: ESC in branch prints as \\u001b" "re-queue EV2 'worktree-agent-\\u001b[31mred'" "$out"
check_not_contains "LOOP239: a lane whose card field holds a newline is skipped, not printed" "FAKE3" "$out"
n_fake=$(printf '%s\n' "$out" | grep -c '^\(revive FAKE\|ACTION\|finalize-or-clear FAKE3\)')
[ "$n_fake" = "0" ] && report "LOOP237: no injected extra ACTION line" 0 \
    || report "LOOP237: no injected extra ACTION line ($n_fake)" 1
n_lines=$(printf '%s\n' "$out" | grep -c .)
n_act=$(printf '%s\n' "$out" | grep -c '^\(revive\|respawn-from-wip\|re-review\|re-queue\|finalize-or-clear\|orphan-branch\|release-candidate\) ')
[ "$n_lines" = "$n_act" ] && report "LOOP237: every recover output line is an ACTION line" 0 \
    || report "LOOP237: every recover output line is an ACTION line ($n_lines lines, $n_act actions)" 1
check_contains "LOOP237: a valid claim is still listed" "release-candidate GHOST9" "$out"
check_not_contains "LOOP237: an invalid claim id is skipped" "BAD@ID" "$out"
check_not_contains "LOOP237: an invalid claim id does not die" "invalid card id" "$out"
# LOOP239: the skip keeps its signal, on stderr (stdout stays all ACTION lines).
err=$(cd "$work" && "$lane" recover 2>&1 >/dev/null)
check_contains "LOOP239: an invalid claim id is reported on stderr" "skipping claim BAD@ID" "$err"
check_not_contains "LOOP237: an invalid claim id does not die (stderr)" "invalid card id" "$err"
git -C "$work" push -q origin --delete claim/BAD@ID
rm -f "$lanesdir/EV1.json" "$lanesdir/EV2.json" "$lanesdir/EV3.json"

# The decoder, directly, on hand-written lines. ESC is the hand-written \u001b.
dec_field() { ( eval "$dec"; _sl_field "$1" "$2"; printf x ); }
dec_is() {  # dec_is <label> <line> <key> <expected-printf-format>
    local got want
    got=$(dec_field "$2" "$3"); got="${got%x}"
    want=$(printf "$4"; printf x); want="${want%x}"
    [ "$got" = "$want" ] && report "$1" 0 || report "$1 (got [$got])" 1
}
dec_is "LOOP237: a hand-written \\u001b line decodes to a raw ESC" '{"card":"H1","progress":"a\u001bb"}' progress 'a\033b'
dec_is "LOOP237: uppercase hex decodes (\\u001B)" '{"card":"H1","progress":"a\u001Bb"}' progress 'a\033b'
dec_is "LOOP237: \\u007F decodes to DEL (0x7f is the highest accepted)" '{"card":"H1","progress":"a\u007Fb"}' progress 'a\177b'
dec_is "LOOP237: \\u0000 stays a literal u0000" '{"card":"H1","progress":"a\u0000b"}' progress 'au0000b'
dec_is "LOOP237: \\u00e9 (>= 0x80) stays literal, no raw Latin-1 byte" '{"card":"H1","progress":"a\u00e9b"}' progress 'au00e9b'
dec_is "LOOP237: \\u0080 (the first value over the cap) stays literal" '{"card":"H1","progress":"a\u0080b"}' progress 'au0080b'
dec_is "LOOP237: a malformed \\u (non-hex) stays a plain u" '{"card":"H1","progress":"a\u00zzb"}' progress 'au00zzb'
dec_is "LOOP237: a short \\u at the end stays a plain u" '{"card":"H1","progress":"a\u00"}' progress 'au00'
dec_is "LOOP237: the two-char escapes still decode" '{"card":"H1","progress":"a\tb\nc\\d\"e"}' progress 'a\tb\nc\\d"e'

# =============================================================================
# 8. LOOP239: recover prints branch names shell-safely, escapes C1 bytes and
#    backslashes, matches journaled branches exactly, and passes grep no option.
#    Metacharacter-named branches are pushed from the fixture commit into this
#    test's own bare origin (no commit, nothing for a guard to block).
# =============================================================================
push_ref() { git -C "$work" push -q origin "HEAD:refs/heads/$1" >/dev/null 2>&1; }
push_ref 'worktree-agent-$(id)'
push_ref 'worktree-agent-x;id'
push_ref 'worktree-agent-it'"'"'s'
push_ref 'worktree-agent-hide'
push_ref 'worktree-agent-hide2'
push_ref 'worktree-agent-pat'
printf 'worktree-agent-pat\n' > "$tmp/pats"
# Item 3: a branch field holding spaces (set escapes nothing here) must not hide the orphan.
(cd "$work" && "$lane" set SP1 state=reviewing "branch=x worktree-agent-hide") >/dev/null
# ... nor may one holding a newline (hand-written: the decoder turns \n into a real one).
printf '%s\n' '{"card":"SP2","state":"reviewing","branch":"a\nworktree-agent-hide2"}' > "$lanesdir/SP2.json"
# Item 4: an option-looking branch field. Without --, grep -f reads the pattern file.
(cd "$work" && "$lane" set OPT1 state=implementing "branch=-f$tmp/pats" worktree="$tmp/gone-wt") >/dev/null
# Item 1 on a journaled lane too.
(cd "$work" && "$lane" set MQ1 state=queued 'branch=worktree-agent-y$(id)') >/dev/null
# Item 5: a real backslash, and the literal text \u000a versus a real newline.
printf '%s\n' '{"card":"BS1","state":"reviewing","branch":"worktree-agent-a\\b"}' > "$lanesdir/BS1.json"
printf '%s\n' '{"card":"BSA","state":"reviewing","branch":"worktree-agent-a\u000aZ"}' > "$lanesdir/BSA.json"
printf '%s\n' '{"card":"BSB","state":"reviewing","branch":"worktree-agent-a\\u000aZ"}' > "$lanesdir/BSB.json"
# Item 2: raw C1 bytes, a UTF-8 C1, and valid UTF-8 that must survive.
b233=$(printf '\233'); u233=$(printf '\302\233'); e_acute=$(printf '\303\251'); q201b=$(printf '\342\200\233')
printf '{"card":"C1A","state":"reviewing","branch":"worktree-agent-p%sq"}\n' "$b233" > "$lanesdir/C1A.json"
printf '{"card":"C1B","state":"reviewing","branch":"worktree-agent-p%sq"}\n' "$u233" > "$lanesdir/C1B.json"
printf '{"card":"C1C","state":"reviewing","branch":"worktree-agent-p%sq"}\n' "$e_acute" > "$lanesdir/C1C.json"
printf '{"card":"C1E","state":"reviewing","branch":"worktree-agent-p%sq"}\n' "$q201b" > "$lanesdir/C1E.json"
out=$(cd "$work" && "$lane" recover 2>/dev/null); rc=$?
check_rc "LOOP239: recover exits 0" 0 "$rc"

# A lane with no branch keeps the <no-branch> fallback (an empty name is not quoted).
(cd "$work" && "$lane" set NB1 state=reviewing) >/dev/null
(cd "$work" && "$lane" set NB2 state=queued) >/dev/null
nb=$(cd "$work" && "$lane" recover 2>/dev/null)
n_nb=$(printf '%s\n' "$nb" | grep -c '^re-review NB1 <no-branch>$')
[ "$n_nb" = "1" ] && report "LOOP239: re-review with no branch prints exactly <no-branch>" 0 || report "LOOP239: re-review with no branch prints exactly <no-branch> ($n_nb)" 1
n_nb=$(printf '%s\n' "$nb" | grep -c '^re-queue NB2 <no-branch>$')
[ "$n_nb" = "1" ] && report "LOOP239: re-queue with no branch prints exactly <no-branch>" 0 || report "LOOP239: re-queue with no branch prints exactly <no-branch> ($n_nb)" 1
rm -f "$lanesdir/NB1.json" "$lanesdir/NB2.json"
check_contains "LOOP239: orphan \$(id) branch prints single-quoted" "orphan-branch 'worktree-agent-\$(id)'" "$out"
check_contains "LOOP239: orphan ;id branch prints single-quoted" "orphan-branch 'worktree-agent-x;id'" "$out"
check_contains "LOOP239: an embedded quote prints as '\\''" "orphan-branch 'worktree-agent-it'\\''s'" "$out"
check_contains "LOOP239: a journaled metacharacter branch is quoted too" "re-queue MQ1 'worktree-agent-y\$(id)'" "$out"
check_contains "LOOP239: an ordinary orphan name prints unchanged" "orphan-branch worktree-agent-orphan" "$out"

check_contains "LOOP239: a space-holding branch field does not hide the orphan" "orphan-branch worktree-agent-hide" "$(printf '%s\n' "$out" | grep -x 'orphan-branch worktree-agent-hide')"
check_contains "LOOP239: a newline-holding branch field does not hide the orphan" "orphan-branch worktree-agent-hide2" "$out"
check_contains "LOOP240: an option-looking branch field is not read as a grep option; it falls to branch-lost" "respawn-from-wip OPT1 <branch-lost" "$out"
check_not_contains "LOOP240: the option-looking branch itself is not printed" "-f$tmp/pats" "$out"

check_contains "LOOP239: a backslash in branch prints doubled, inside quotes" "re-review BS1 'worktree-agent-a\\\\b'" "$out"
check_contains "LOOP239: a real newline prints as \\u000a" 're-review BSA '"'"'worktree-agent-a\u000aZ'"'"'' "$out"
check_contains "LOOP239: the literal text \\u000a prints as \\\\u000a (reversible)" 're-review BSB '"'"'worktree-agent-a\\u000aZ'"'"'' "$out"

# (\342\200\233 is valid UTF-8 and legitimately holds a \233 byte, so the raw-byte check reads the C1A/C1B lines only.)
c1_lines=$(printf '%s\n' "$out" | grep -e '^re-review C1[AB] ')
case "$c1_lines" in *"$b233"*) report "LOOP239: no raw \\233 reaches recover output" 1 ;; *) report "LOOP239: no raw \\233 reaches recover output" 0 ;; esac
case "$out" in *"$u233"*) report "LOOP239: no UTF-8 \\302\\233 reaches recover output" 1 ;; *) report "LOOP239: no UTF-8 \\302\\233 reaches recover output" 0 ;; esac
check_contains "LOOP239: raw \\233 prints as \\u009b" "re-review C1A 'worktree-agent-p\\u009bq'" "$out"
check_contains "LOOP239: UTF-8 \\302\\233 prints as \\u009b" "re-review C1B 'worktree-agent-p\\u009bq'" "$out"
check_contains "LOOP239: valid UTF-8 (e-acute) in branch prints unchanged" "re-review C1C 'worktree-agent-p${e_acute}q'" "$out"
check_contains "LOOP239: a valid 3-byte sequence ending in \\233 stays whole" "re-review C1E 'worktree-agent-p${q201b}q'" "$out"
rm -f "$lanesdir"/SP1.json "$lanesdir"/SP2.json "$lanesdir"/OPT1.json "$lanesdir"/MQ1.json "$lanesdir"/BS1.json \
      "$lanesdir"/BSA.json "$lanesdir"/BSB.json "$lanesdir"/C1[A-E].json

# _sl_field round trip stays byte-exact for every byte 1-255 (the C1 escape is
# output-only; the encoder must not write \u0080-\u009f, which the decoder would not undo).
enc=$(sed -n '/^_sl_json_str() {/,/^}/p' "$lane")
rt_bad=""
o=1
while [ "$o" -le 255 ]; do
    v=$(printf "\\$(printf '%03o' "$o")"; printf x); v="${v%x}"
    e=$(eval "$enc"; _sl_json_str "x${v}y")
    back=$(eval "$dec"; _sl_field "{\"k\":$e}" k; printf x); back="${back%x}"
    [ "$back" = "x${v}y" ] || rt_bad="$rt_bad $o"
    o=$((o + 1))
done
[ -z "$rt_bad" ] && report "LOOP239: _sl_json_str/_sl_field round trip is byte-exact for bytes 1-255" 0 \
    || report "LOOP239: round trip broke for bytes:$rt_bad" 1

# =============================================================================
# 9. LOOP239: a lane's card field is printed unquoted in every ACTION line, so a
#    hand-written lane whose card is not a plain id (or not its file's name) is
#    skipped with a stderr line; a leading - is not a card id. Nothing is eval'd:
#    the rows only assert on the printed text.
# =============================================================================
printf '%s\n' "{\"card\":\"\$(touch $tmp/PWNa)\",\"state\":\"queued\",\"branch\":\"worktree-agent-q\"}" > "$lanesdir/PW1.json"
printf '%s\n' "{\"card\":\"x;touch $tmp/PWNb\",\"state\":\"merged\"}" > "$lanesdir/PW2.json"
printf '%s\n' '{"card":"B1","state":"queued","branch":"worktree-agent-q"}' > "$lanesdir/A1.json"
git -C "$work" push -q origin HEAD:refs/maxine-agents/claim/-rf >/dev/null 2>&1; rc_ref=$?
out=$(cd "$work" && "$lane" recover 2>/dev/null)
err=$(cd "$work" && "$lane" recover 2>&1 >/dev/null)
check_not_contains "LOOP239: a card of \$(...) is not printed" "PWNa" "$out"
check_not_contains "LOOP239: a card of x;... is not printed" "PWNb" "$out"
check_not_contains "LOOP239: a card that is not its file name is not printed" " B1" "$out"
check_contains "LOOP239: the \$(...) card is reported on stderr" "skipping lane file PW1" "$err"
check_contains "LOOP239: the \$(...) card text is shown escaped-safe" "PWNa" "$err"
check_contains "LOOP239: the x;... card is reported on stderr" "skipping lane file PW2" "$err"
check_contains "LOOP239: the file-name mismatch is reported on stderr" "skipping lane file A1" "$err"
[ -e "$tmp/PWNa" ] || [ -e "$tmp/PWNb" ] && report "LOOP239: nothing was executed" 1 || report "LOOP239: nothing was executed" 0
# LOOP240: a journaled branch that starts with - is not printed (it would read as
# an option, re-review D1 '-fx'); the state row still prints, with <branch-invalid>.
# A quote inside a bad card or branch is escaped like _sl_branch does.
printf '%s\n' '{"card":"D1","state":"reviewing","branch":"-fx"}' > "$lanesdir/D1.json"
printf '%s\n' '{"card":"D2","state":"merged","branch":"-fx"}' > "$lanesdir/D2.json"
printf '%s\n' '{"card":"D3","state":"implementing","branch":"-fx","worktree":"/nonexistent-l240"}' > "$lanesdir/D3.json"
printf '%s\n' '{"card":"D4","state":"queued","branch":"-a'"'"'b"}' > "$lanesdir/D4.json"
printf '%s\n' '{"card":"a'"'"'b","state":"queued"}' > "$lanesdir/Q1.json"
out=$(cd "$work" && "$lane" recover 2>/dev/null)
err=$(cd "$work" && "$lane" recover 2>&1 >/dev/null)
check_contains "LOOP240: a -fx reviewing lane prints <branch-invalid>" "re-review D1 <branch-invalid>" "$out"
check_contains "LOOP240: a -fx merged lane still prints finalize-or-clear" "finalize-or-clear D2" "$out"
check_contains "LOOP240: a -fx implementing lane falls through to branch-lost" "respawn-from-wip D3 <branch-lost" "$out"
check_contains "LOOP240: a -a'b queued lane prints <branch-invalid>" "re-queue D4 <branch-invalid>" "$out"
check_not_contains "LOOP240: the -fx branch is not printed in any stdout line" "-fx" "$out"
[ "$(dash_words "$out")" = "0" ] && report "LOOP240: no stdout word starts with - (lane branches)" 0 || report "LOOP240: a stdout word starts with - (lane branches)" 1
check_contains "LOOP240: the -fx branch lane is reported on stderr" "lane file D1 -- branch '-fx' starts with -" "$err"
check_contains "LOOP240: a quote in a bad branch is escaped as '\\'' on stderr" "branch '-a'\\''b' starts with -" "$err"
check_contains "LOOP240: a quote in a skipped card is escaped as '\\'' on stderr" "card 'a'\\''b' is not a valid card id" "$err"
rm -f "$lanesdir/D2.json" "$lanesdir/D3.json" "$lanesdir/D4.json"
rm -f "$lanesdir/PW1.json" "$lanesdir/PW2.json" "$lanesdir/A1.json" "$lanesdir/D1.json" "$lanesdir/Q1.json"

for verb in get clear; do
    gx=$(cd "$work" && "$lane" $verb -x 2>&1 >/dev/null); rc=$?
    check_rc "LOOP240: $verb -x is refused with rc=2 (not the absent-lane rc)" 2 "$rc"
    check_contains "LOOP240: $verb -x says invalid card id" "invalid card id" "$gx"
done
(cd "$work" && "$lane" set -x state=spawned) >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "LOOP239: set -x is refused (rc=$rc)" 0 || report "LOOP239: set -x is refused" 1
if [ "$rc_ref" -eq 0 ]; then
    out=$(cd "$work" && "$lane" recover 2>/dev/null)
    err=$(cd "$work" && "$lane" recover 2>&1 >/dev/null)
    check_not_contains "LOOP239: claim/-rf is not printed as a release-candidate" "release-candidate -rf" "$out"
    check_contains "LOOP239: claim/-rf is skipped with a stderr line" "skipping claim -rf" "$err"
    git -C "$work" push -q origin --delete claim/-rf >/dev/null 2>&1
else
    echo "note - git refused the claim/-rf ref name: ref part of the row skipped"
fi

# LOOP240: ls-remote matches 'worktree-agent-*' from any /, and a greedy strip of
# refs/heads/ can shorten a name. Neither may print a word that starts with -.
push_ref '-x/worktree-agent-1'; rc1=$?
push_ref 'worktree-agent-a/refs/heads/-fx'; rc2=$?
push_ref 'worktree-agent-ok'
if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ]; then
    out=$(cd "$work" && "$lane" recover 2>/dev/null)
    err=$(cd "$work" && "$lane" recover 2>&1 >/dev/null)
    check_contains "LOOP240: worktree-agent-ok is still listed as an orphan" "orphan-branch worktree-agent-ok" "$out"
    check_not_contains "LOOP240: no stdout line has a quoted word starting with -" "'-" "$out"
    [ "$(dash_words "$out")" = "0" ] && report "LOOP240: no stdout word starts with - (orphan refs)" 0 || report "LOOP240: a stdout word starts with - (orphan refs)" 1
    check_not_contains "LOOP240: -x/worktree-agent-1 is not listed" "-x/worktree-agent-1" "$out"
    check_not_contains "LOOP240: the nested ref is never shortened to -fx" "orphan-branch -fx" "$out"
    check_not_contains "LOOP240: the nested ref is never shortened to quoted -fx" "orphan-branch '-fx'" "$out"
    check_contains "LOOP240: the nested ref is listed under its full name" "orphan-branch worktree-agent-a/refs/heads/-fx" "$out"
    git -C "$work" push -q origin --delete '-x/worktree-agent-1' 'worktree-agent-a/refs/heads/-fx' worktree-agent-ok >/dev/null 2>&1
else
    echo "note - git refused the -x/... ref names: LOOP240 orphan rows skipped"
fi

# LOOP240: _sl_in_list passes grep -- so a list entry like -f is matched as text.
# The function is extracted from the script text and run on its own.
il=$(sed -n '/^_sl_in_list() {/,/^}/p' "$lane")
if [ -n "$il" ]; then
    printf '%s\n' "$il" > "$tmp/in-list.sh"
    il_out=$(. "$tmp/in-list.sh"; _sl_in_list "$(printf 'worktree-agent-z\n-f\n')" "-f" && echo hit || echo miss)
    check_contains "LOOP240: _sl_in_list matches an option-looking entry (-f) literally" "hit" "$il_out"
    il_out=$(. "$tmp/in-list.sh"; _sl_in_list "$(printf 'worktree-agent-z\n')" "-f" && echo hit || echo miss)
    check_contains "LOOP240: _sl_in_list does not read -f as an option" "miss" "$il_out"
else
    report "LOOP240: _sl_in_list was not found in the script" 1
fi

# LOOP240: a local branch that shares its name with a tag must still be listed
# (%(refname:short) would print heads/worktree-agent-t for it).
git -C "$work" branch worktree-agent-t >/dev/null 2>&1
git -C "$work" tag worktree-agent-t >/dev/null 2>&1
out=$(cd "$work" && "$lane" recover 2>/dev/null)
check_contains "LOOP240: a branch sharing its name with a tag is still an orphan" "orphan-branch worktree-agent-t" "$out"
git -C "$work" tag -d worktree-agent-t >/dev/null 2>&1
git -C "$work" branch -D worktree-agent-t >/dev/null 2>&1

# a second branch=<b> keeps the first in branches; a repeat of the same branch adds nothing; branches is not set by hand
(cd "$work" && "$lane" set BR1 state=spawned branch=worktree-agent-p1) >/dev/null
check_not_contains "branches: a first branch leaves branches empty" '"branches"' "$(cd "$work" && "$lane" get BR1)"
(cd "$work" && "$lane" set BR1 branch=worktree-agent-p2) >/dev/null
(cd "$work" && "$lane" set BR1 branch=worktree-agent-p2 state=reviewing) >/dev/null
(cd "$work" && "$lane" set BR1 branch=worktree-agent-p3 branches=forged) >/dev/null
got=$(cd "$work" && "$lane" get BR1 branches)
[ "$got" = "worktree-agent-p1 worktree-agent-p2" ] && report "branches: every replaced branch is kept once, a hand-set value is ignored" 0 \
    || report "branches printed [$got]" 1
got=$(cd "$work" && "$lane" get BR1 branch)
[ "$got" = "worktree-agent-p3" ] && report "branches: branch holds the latest" 0 || report "branch printed [$got]" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-swarm-lane: ok (all checks passed)"
    exit 0
fi
echo "check-swarm-lane: $fail check(s) failed" >&2
exit 1
