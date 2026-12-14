#!/bin/bash
# tests/check-cadence-due.sh -- selftest for
# plugins/maxine-agents/scripts/cadence-due.sh (AI-team F3): the generic,
# DURABLE cadence trigger (reflect-due.sh generalized; reflect-due has its
# own selftest, tests/check-reflect-due.sh).
#
#   - no marker anywhere -> the first check records a local baseline (not
#     due, nothing pushed) under base_ts/base_sha, never a real run's
#     ts/sha; due once the legs pass it; record -> not due.
#   - record writes BOTH the durable ref (refs/maxine-agents/cadence/<n>
#     on origin) and the .git-anchored local cache, and leaves the
#     WORKING TREE byte-clean (the session-nonce/LOOP25 lesson).
#   - merges leg: due at >= N origin/main commits since the marker.
#   - age leg: due at >= H hours (via --now); below -> not due.
#   - loc leg: due at >= L changed lines since the marker's recorded sha;
#     0 disables.
#   - all legs 0 -> cadence OFF (not due even with no marker).
#   - DURABILITY: a SECOND clone of the same origin (no local cache) sees
#     the recorded marker via the ref -- the cross-VM guarantee.
#   - OFFLINE: with origin unreachable, check degrades to the local cache
#     and still answers.
#   - two names are isolated; `all` prints one due line per due cadence,
#     honors MAXINE_AGENTS_CADENCE_* env knobs, exits 0.
#   - CLAIM (atomic single-firing): of two sessions in the same due
#     window exactly one `claim` wins (rc0), the loser gets rc10 naming
#     the holder; `record` releases the window's lock and flips the
#     fleet to not-due; a lock past cadence.lockStaleMinutes is stolen
#     while a fresh one is not (and 0 disables stealing); a leaked lock
#     from an OLD window never blocks a new window (window-keyed refs);
#     offline claim proceeds uncoordinated (rc0) with a loud NOTICE.
#   - two clones holding only baselines taken at different tips share the
#     window "genesis", so only one claim fires; a failed baseline write
#     says "baseline NOT recorded", warns once and writes no ref.
#   - arch-review.md's step-1 block, run verbatim after a baseline: not due
#     (on demand) -> the window starts at the root commit; due -> it starts
#     at base_sha. origin/main's cadence-due.sh keys a baselined cache
#     "genesis" (a mixed-version clone does not split the lock).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
cadence="$plugin_root/scripts/cadence-due.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-cadence-due-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
# the machine token lives under HOME: keep it (and its first mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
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

# =============================================================================
# Fixture: bare origin + work clone with a real main.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Cadence Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
: > "$work/README.md"
git -C "$work" add README.md
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

bump() { # bump <n-commits> [line-count-per-commit]
    local i=0 j lines="${2:-1}"
    while [ "$i" -lt "$1" ]; do
        j=0
        while [ "$j" -lt "$lines" ]; do
            echo "line $RANDOM $i.$j" >> "$work/churn.txt"
            j=$((j + 1))
        done
        git -C "$work" add churn.txt
        git -C "$work" commit -q -m "bump $i"
        i=$((i + 1))
    done
    git -C "$work" push -q origin HEAD:main
    git -C "$work" fetch -q origin main
}

# =============================================================================
# 0. First check with no marker anywhere: a local baseline, not a firing. It
#    pushes nothing; the cadence is due once its merges pass that baseline.
# =============================================================================
refs_before=$(git ls-remote "$origin")
out=$(cd "$work" && "$cadence" check fresh-case --merge-cadence 2 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "no marker: the first check is not due" 1 "$rc"
check_contains "first-check verdict says a baseline was recorded" "not due: fresh-case -- first check, baseline recorded" "$out"
grep -q '"merge_count":1,' "$work/.git/maxine-agents/cadence/fresh-case" 2>/dev/null \
    && report "the first check leaves a local cache marker at the current merge count" 0 \
    || report "expected a baseline marker in .git/maxine-agents/cadence/fresh-case" 1
bl=$(head -1 "$work/.git/maxine-agents/cadence/fresh-case" 2>/dev/null)
case "$bl" in
    *'"ts":'*|*'"sha":'*) report "the baseline marker uses a real run's \"ts\"/\"sha\" key: [$bl]" 1 ;;
    *'"base_ts":"'*'"base_sha":"'*) report "the baseline marker keys base_ts/base_sha, never a real run's ts/sha" 0 ;;
    *) report "expected base_ts and base_sha in the baseline marker: [$bl]" 1 ;;
esac
refs_after=$(git ls-remote "$origin")
[ "$refs_before" = "$refs_after" ] \
    && report "the first check pushes nothing and writes no ref on origin" 0 \
    || report "the first check changed origin's refs: [$refs_before] -> [$refs_after]" 1
out=$(cd "$work" && "$cadence" check fresh-case --merge-cadence 2 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "a second check right after the baseline is still not due" 1 "$rc"
check_contains "the second check reads the baseline from the cache" "[cache]" "$out"
bump 2
out=$(cd "$work" && "$cadence" check fresh-case --merge-cadence 2 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "2 merges past the baseline (cadence 2): due" 0 "$rc"
check_contains "the due verdict counts from the baseline" "2 merges since last run" "$out"
devloop_refs=$(git ls-remote "$origin" 'refs/maxine-agents/*')
[ -z "$devloop_refs" ] \
    && report "no check wrote a devloop ref on origin" 0 \
    || report "a check wrote a devloop ref on origin: [$devloop_refs]" 1

# The loc leg alone reads the baseline's base_sha when no real run has a sha.
out=$(cd "$work" && "$cadence" check loc-baseline --merge-cadence 0 --max-age-hours 0 --loc-cadence 5); rc=$?
check_rc "loc leg: the first check is a baseline, not due" 1 "$rc"
bump 1 10
out=$(cd "$work" && "$cadence" check loc-baseline --merge-cadence 0 --max-age-hours 0 --loc-cadence 5); rc=$?
check_rc "loc leg: lines added past the baseline make it due" 0 "$rc"
check_contains "loc leg: the verdict counts changed lines from the baseline" "changed lines since last run" "$out"

# =============================================================================
# 1. record -> durable ref + cache + clean tree; not due.
# =============================================================================

before=$(git -C "$work" status --porcelain)
out=$(cd "$work" && "$cadence" record groom --now 2026-01-01T00:00:00Z); rc=$?
check_rc "record groom exits 0" 0 "$rc"
check_contains "record confirms the durable ref" "durable ref + cache" "$out"
after=$(git -C "$work" status --porcelain)
[ "$before" = "$after" ] && report "record leaves the working tree byte-clean" 0 \
    || report "record dirtied the tree: [$after]" 1
git ls-remote "$origin" 'refs/maxine-agents/cadence/groom' | grep -q . \
    && report "durable ref exists on origin" 0 \
    || report "expected refs/maxine-agents/cadence/groom on origin" 1
[ -f "$work/.git/maxine-agents/cadence/groom" ] \
    && report "local cache written inside .git" 0 \
    || report "expected .git/maxine-agents/cadence/groom cache" 1

out=$(cd "$work" && "$cadence" check groom --merge-cadence 3 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "freshly recorded: not due" 1 "$rc"

# =============================================================================
# 2. Merges leg.
# =============================================================================
bump 2
out=$(cd "$work" && "$cadence" check groom --merge-cadence 3 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "2 of 3 merges: still not due" 1 "$rc"
bump 1
out=$(cd "$work" && "$cadence" check groom --merge-cadence 3 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "3rd merge trips the merges leg" 0 "$rc"
check_contains "merges verdict names the counts" "3 merges since last run" "$out"

# =============================================================================
# 3. Age leg (via --now), and 0 disables it.
# =============================================================================
(cd "$work" && "$cadence" record age-case --now 2026-01-01T00:00:00Z) >/dev/null
out=$(cd "$work" && "$cadence" check age-case --merge-cadence 0 --max-age-hours 24 --loc-cadence 0 --now 2026-01-01T10:00:00Z); rc=$?
check_rc "10h of 24h: not due" 1 "$rc"
out=$(cd "$work" && "$cadence" check age-case --merge-cadence 0 --max-age-hours 24 --loc-cadence 0 --now 2026-01-02T01:00:00Z); rc=$?
check_rc "25h >= 24h: age leg trips" 0 "$rc"
check_contains "age verdict says session boundary" "session boundary" "$out"
out=$(cd "$work" && "$cadence" check age-case --merge-cadence 0 --max-age-hours 0 --loc-cadence 0 --now 2030-01-01T00:00:00Z); rc=$?
check_rc "maxAgeHours 0 disables the age leg (all-0 = off)" 1 "$rc"

# =============================================================================
# 4. Loc leg: >= L changed lines since the marker sha.
# =============================================================================
(cd "$work" && "$cadence" record loc-case --now 2026-01-01T00:00:00Z) >/dev/null
bump 1 60
out=$(cd "$work" && "$cadence" check loc-case --merge-cadence 0 --max-age-hours 0 --loc-cadence 50); rc=$?
check_rc "60 changed lines >= 50: loc leg trips" 0 "$rc"
check_contains "loc verdict names the line count" "changed lines since last run" "$out"
out=$(cd "$work" && "$cadence" check loc-case --merge-cadence 0 --max-age-hours 0 --loc-cadence 500); rc=$?
check_rc "60 changed lines < 500: not due" 1 "$rc"

# =============================================================================
# 5. All legs 0 = cadence OFF, marker or not.
# =============================================================================
out=$(cd "$work" && "$cadence" check never-recorded --merge-cadence 0 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "all legs 0 + no marker: still not due (cadence off)" 1 "$rc"
check_contains "all-0 verdict says disabled" "all legs disabled" "$out"

# =============================================================================
# 6. DURABILITY: a second clone (fresh VM stand-in) sees the marker via ref.
# =============================================================================
clone2="$tmp/clone2"
git clone -q "$origin" "$clone2"
git -C "$clone2" config user.email test2@example.com
git -C "$clone2" config user.name "Cadence Test 2"
out=$(cd "$clone2" && "$cadence" check groom --merge-cadence 999 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "second clone with no cache: NOT due (marker read from the durable ref)" 1 "$rc"
check_contains "second-clone verdict sourced from the ref" "[ref]" "$out"

# =============================================================================
# 7. OFFLINE: origin unreachable -> cache fallback still answers.
# =============================================================================
(cd "$work" && "$cadence" check groom --merge-cadence 999 --max-age-hours 0 --loc-cadence 0) >/dev/null 2>&1
git -C "$work" remote set-url origin "$tmp/gone.git"
out=$(cd "$work" && "$cadence" check groom --merge-cadence 999 --max-age-hours 0 --loc-cadence 0 2>/dev/null); rc=$?
check_rc "offline: cache fallback answers not-due" 1 "$rc"
check_contains "offline verdict sourced from the cache" "[cache]" "$out"
git -C "$work" remote set-url origin "$origin"

# =============================================================================
# 8. Name isolation + `all` (config knobs via MAXINE_AGENTS_CADENCE_* env).
# =============================================================================
out=$(cd "$work" && "$cadence" check archReview --merge-cadence 1 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "a name never recorded takes its own baseline, whatever groom's marker says" 1 "$rc"
check_contains "the never-recorded name reports its baseline" "first check, baseline recorded" "$out"
bump 1
out=$(cd "$work" && "$cadence" check archReview --merge-cadence 1 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "one merge past its own baseline: archReview is due" 0 "$rc"

all_out=$(cd "$work" \
    && MAXINE_AGENTS_CADENCE_GROOM_MERGES=999 MAXINE_AGENTS_CADENCE_GROOM_MAXAGEHOURS=0 MAXINE_AGENTS_CADENCE_GROOM_LOC=0 \
       MAXINE_AGENTS_CADENCE_ARCHREVIEW_MERGES=1 MAXINE_AGENTS_CADENCE_ARCHREVIEW_MAXAGEHOURS=0 MAXINE_AGENTS_CADENCE_ARCHREVIEW_LOC=0 \
       MAXINE_AGENTS_CADENCE_HARVEST_MERGES=0 MAXINE_AGENTS_CADENCE_HARVEST_MAXAGEHOURS=0 MAXINE_AGENTS_CADENCE_HARVEST_LOC=0 \
       "$cadence" all); rc=$?
check_rc "all exits 0" 0 "$rc"
check_contains "all reports the due cadence (archReview, past its baseline)" "due: archReview" "$all_out"
case "$all_out" in
    *"due: groom"*) report "all omits the not-due cadence (groom within 999)" 1 ;;
    *) report "all omits the not-due cadence (groom within 999)" 0 ;;
esac
case "$all_out" in
    *harvest*) report "all omits the disabled cadence (harvest all-0)" 1 ;;
    *) report "all omits the disabled cadence (harvest all-0)" 0 ;;
esac

# cadence.<name>.mode: off prints nothing, nudge prints `nudge:` and is not due, unset/unknown read as auto.
mode_run() { (cd "$work" && MAXINE_AGENTS_CADENCE_ARCHREVIEW_MERGES=1 MAXINE_AGENTS_CADENCE_ARCHREVIEW_MAXAGEHOURS=0 \
    MAXINE_AGENTS_CADENCE_ARCHREVIEW_LOC=0 MAXINE_AGENTS_CADENCE_ARCHREVIEW_MODE="$1" "$cadence" $2 2>&1); }
out=$(mode_run nudge all)
check_contains "mode nudge: all prints a nudge line" "nudge: archReview -- " "$out"
case "$out" in *"due: archReview"*) report "mode nudge: no due line" 1 ;; *) report "mode nudge: no due line" 0 ;; esac
out=$(mode_run nudge "check archReview"); rc=$?
check_contains "mode nudge: check prints the nudge" "nudge: archReview -- " "$out"
check_rc "mode nudge: check is not due" 1 "$rc"
out=$(mode_run off all)
case "$out" in *archReview*) report "mode off: all prints nothing for it" 1 ;; *) report "mode off: all prints nothing for it" 0 ;; esac
out=$(mode_run off "check archReview"); rc=$?
check_rc "mode off: check is not due" 1 "$rc"
[ -z "$out" ] && report "mode off: check prints nothing" 0 || report "mode off: check prints nothing: $out" 1
out=$(mode_run bogus all)
check_contains "unknown mode reads as auto" "due: archReview" "$out"
check_contains "unknown mode warns on stderr" "unknown cadence.archReview.mode" "$out"

# groom under nudge and off; a fresh repo in mode off writes no marker; the warning prints a cleaned value.
gout=$(cd "$work" && MAXINE_AGENTS_CADENCE_GROOM_MERGES=1 MAXINE_AGENTS_CADENCE_GROOM_MAXAGEHOURS=0 MAXINE_AGENTS_CADENCE_GROOM_LOC=0 \
    MAXINE_AGENTS_CADENCE_GROOM_MODE=nudge "$cadence" all 2>&1)
check_contains "mode nudge: groom prints a nudge line" "nudge: groom -- " "$gout"
gout=$(cd "$work" && MAXINE_AGENTS_CADENCE_GROOM_MERGES=1 MAXINE_AGENTS_CADENCE_GROOM_MAXAGEHOURS=0 MAXINE_AGENTS_CADENCE_GROOM_LOC=0 \
    MAXINE_AGENTS_CADENCE_GROOM_MODE=off "$cadence" all 2>&1)
case "$gout" in *groom*) report "mode off: all prints nothing for groom" 1 ;; *) report "mode off: all prints nothing for groom" 0 ;; esac
out=$(mode_run "$(printf 'bad\033[31mX')" all)
case "$out" in
    *"$(printf '\033')"*) report "unknown mode warning carries an escape byte" 1 ;;
    *"unknown cadence.archReview.mode 'bad31mX'"*) report "unknown mode warning prints the cleaned value" 0 ;;
    *) report "unknown mode warning unexpected: $out" 1 ;;
esac
nm="$tmp/nomarker-mode-off"
mkdir -p "$nm"
( cd "$nm" && git init -q -b main && git -c user.email=t@t.com -c user.name=t commit -q -m seed --allow-empty ) >/dev/null 2>&1
out=$(cd "$nm" && MAXINE_AGENTS_CADENCE_GROOM_MODE=off "$cadence" check groom 2>&1); rc=$?
check_rc "mode off, no marker: check is not due" 1 "$rc"
[ -z "$out" ] && report "mode off, no marker: prints nothing" 0 || report "mode off, no marker prints: $out" 1
[ ! -e "$nm/.git/maxine-agents/cadence/groom" ] && report "mode off, no marker: no marker written" 0 || report "mode off wrote a marker" 1

# =============================================================================
# 9. Bad input fails closed.
# =============================================================================
(cd "$work" && "$cadence" check 'bad name') >/dev/null 2>&1; rc=$?
check_rc "an invalid cadence name is refused (rc2)" 2 "$rc"
(cd "$work" && "$cadence" frobnicate x) >/dev/null 2>&1; rc=$?
check_rc "an unknown command is refused (rc2)" 2 "$rc"
(cd "$work" && "$cadence" claim 'bad name') >/dev/null 2>&1; rc=$?
check_rc "claim with an invalid cadence name is refused (rc2)" 2 "$rc"

# =============================================================================
# 10. CLAIM contention: exactly one of two sessions wins a due window.
# =============================================================================
outA=$(cd "$work" && MAXINE_AGENTS_SESSION_ID=sessA "$cadence" claim groom --now 2026-02-01T00:00:00Z 2>/dev/null); rcA=$?
check_rc "session A's claim wins the firing (rc0)" 0 "$rcA"
check_contains "A's claim names the window" "window=" "$outA"
outB=$(cd "$clone2" && MAXINE_AGENTS_SESSION_ID=sessB "$cadence" claim groom --now 2026-02-01T00:01:00Z 2>/dev/null); rcB=$?
check_rc "session B's concurrent claim is refused (rc10)" 10 "$rcB"
check_contains "B's held verdict names A's session identity" "sessA" "$outB"
git ls-remote "$origin" 'refs/maxine-agents/cadence-lock/groom-*' | grep -q . \
    && report "the window's lock ref exists on origin" 0 \
    || report "expected a refs/maxine-agents/cadence-lock/groom-* lock on origin" 1
win_old=$(printf '%s' "$outA" | sed -n 's/.*window=\([a-z0-9]*\).*/\1/p')
[ -n "$win_old" ] && report "the window id is parseable from A's claim" 0 \
    || report "could not parse window= from A's claim output [$outA]" 1

# =============================================================================
# 11. record releases the window's lock and flips the fleet to not-due.
# =============================================================================
(cd "$work" && "$cadence" record groom --now 2026-02-01T01:00:00Z) >/dev/null 2>&1
locks=$(git ls-remote "$origin" 'refs/maxine-agents/cadence-lock/groom-*' | grep -c . || true)
[ "$locks" = "0" ] && report "record deleted the closed window's lock" 0 \
    || report "record should delete the closed window's lock (found $locks)" 1
out=$(cd "$clone2" && "$cadence" check groom --merge-cadence 999 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "after A records, B sees not-due via the ref" 1 "$rc"

# =============================================================================
# 12. Stale steal past lockStaleMinutes; a fresh lock is respected; 0 = never.
# =============================================================================
win_cur=$(sed -n 's/.*"sha":"\([0-9a-f]\{8\}\)[0-9a-f]*".*/\1/p' "$work/.git/maxine-agents/cadence/groom")
[ -n "$win_cur" ] || win_cur=genesis
ref_lib="$plugin_root/lib/ref-store.sh"
plant_lock() { # plant_lock <key> <message> -- force-publish a lock ref
    (cd "$work" && env REF_LIB="$ref_lib" K="$1" M="$2" \
        /bin/bash -c '. "$REF_LIB" && refstore_delete cadence-lock "$K" >/dev/null 2>&1; refstore_publish cadence-lock "$K" "$M"')
}
plant_lock "groom-$win_cur" "otherhost/other/dead ts=2026-01-01T00:00:00Z"
out=$(cd "$clone2" && MAXINE_AGENTS_SESSION_ID=sessB "$cadence" claim groom --now 2026-02-01T02:00:00Z 2>/dev/null); rc=$?
check_rc "a lock aged past the default 240m is stolen (rc0)" 0 "$rc"
check_contains "the steal names the dead holder" "stole stale lock from otherhost/other/dead" "$out"
out=$(cd "$work" && MAXINE_AGENTS_SESSION_ID=sessA "$cadence" claim groom --now 2026-02-01T02:30:00Z 2>/dev/null); rc=$?
check_rc "the freshly stolen lock is respected (rc10, 30m < 240m)" 10 "$rc"
check_contains "the fresh-held verdict names the new holder" "sessB" "$out"
plant_lock "groom-$win_cur" "otherhost/other/dead ts=2026-01-01T00:00:00Z"
out=$(cd "$clone2" && MAXINE_AGENTS_CADENCE_LOCKSTALEMINUTES=0 MAXINE_AGENTS_SESSION_ID=sessB \
    "$cadence" claim groom --now 2026-02-01T03:00:00Z 2>/dev/null); rc=$?
check_rc "lockStaleMinutes=0 disables stealing (rc10 even on an ancient lock)" 10 "$rc"

# =============================================================================
# 12b. THE STEAL RACE: two sessions judging the SAME stale lock -- exactly
# one may win. (Delete-then-acquire let both win: the second deleted the
# first's fresh lock, then acquired the absent ref.)
# =============================================================================
plant_lock "groom-$win_cur" "otherhost/other/dead ts=2026-01-01T00:00:00Z"
race_sha=$(cd "$work" && env REF_LIB="$ref_lib" /bin/bash -c \
    '. "$REF_LIB" && refstore_sha cadence-lock "$1"' _ "groom-$win_cur")
[ -n "$race_sha" ] && report "both racers observe the same stale lock sha" 0 \
    || report "could not read the stale lock's sha" 1
steal_one() { # steal_one <clone> <label>
    (cd "$1" && env REF_LIB="$ref_lib" /bin/bash -c \
        '. "$REF_LIB" && refstore_steal cadence-lock "$1" "$2" "$3"' _ \
        "groom-$win_cur" "$race_sha" "$2 ts=2026-02-01T06:00:00Z") >/dev/null 2>&1
    echo $?
}
rc_a=$(steal_one "$work" "racerA")
rc_b=$(steal_one "$clone2" "racerB")
winners=0
[ "$rc_a" = "0" ] && winners=$((winners + 1))
[ "$rc_b" = "0" ] && winners=$((winners + 1))
[ "$winners" = "1" ] \
    && report "exactly ONE of two concurrent stealers wins (CAS, not delete-then-acquire)" 0 \
    || report "exactly ONE of two concurrent stealers should win (CAS) -- winners=$winners rc_a=$rc_a rc_b=$rc_b" 1
losers_rc="${rc_a}${rc_b}"
case "$losers_rc" in
    *10*) report "the loser gets the documented rc 10 (held)" 0 ;;
    *) report "the loser should report rc 10 (got rc_a=$rc_a rc_b=$rc_b)" 1 ;;
esac

# =============================================================================
# 13. Window keying: a leaked lock from an OLD window never blocks a new one.
# =============================================================================
bump 1
(cd "$work" && "$cadence" record groom --now 2026-02-01T04:00:00Z) >/dev/null 2>&1
win_new=$(sed -n 's/.*"sha":"\([0-9a-f]\{8\}\)[0-9a-f]*".*/\1/p' "$work/.git/maxine-agents/cadence/groom")
[ -n "$win_new" ] && [ "$win_new" != "$win_cur" ] \
    && report "a record after new merges moves the window id" 0 \
    || report "expected a new window id (old=$win_cur new=$win_new)" 1
plant_lock "groom-$win_cur" "otherhost/other/leaked ts=2026-02-01T04:00:00Z"
out=$(cd "$work" && MAXINE_AGENTS_SESSION_ID=sessA "$cadence" claim groom --now 2026-02-01T04:05:00Z 2>/dev/null); rc=$?
check_rc "a FRESH leaked lock on the old window does not block the new window (rc0)" 0 "$rc"
check_contains "the new claim carries the new window id" "window=$win_new" "$out"

# =============================================================================
# 14. Offline claim: proceed uncoordinated, loudly.
# =============================================================================
git -C "$work" remote set-url origin "$tmp/gone.git"
out=$(cd "$work" && MAXINE_AGENTS_SESSION_ID=sessA "$cadence" claim groom --now 2026-02-01T05:00:00Z 2>"$tmp/claim-err.txt"); rc=$?
check_rc "offline claim proceeds (rc0) rather than blocking local work" 0 "$rc"
check_contains "offline claim says it is uncoordinated" "uncoordinated" "$out"
grep -q "NOTICE" "$tmp/claim-err.txt" \
    && report "offline claim is loud on stderr (NOTICE)" 0 \
    || report "expected a NOTICE on stderr for an offline claim" 1
git -C "$work" remote set-url origin "$origin"

# =============================================================================
# LOOP200: a local branch named "origin/main" never stands in for the remote-tracking ref.
# =============================================================================
git -C "$work" remote set-url origin "$origin"
(cd "$work" && "$cadence" record decoy-case --now 2026-01-01T00:00:00Z) >/dev/null
git -C "$work" update-ref refs/heads/origin/main "$(git -C "$work" rev-parse refs/remotes/origin/main)"
bump 3
out=$(cd "$work" && "$cadence" check decoy-case --merge-cadence 3 --max-age-hours 0 --loc-cadence 0); rc=$?
check_rc "a local origin/main branch parked at the marker does not hide 3 new merges" 0 "$rc"
check_contains "decoy branch: merges verdict counts from the remote ref" "3 merges since last run" "$out"
git -C "$work" update-ref -d refs/heads/origin/main

# =============================================================================
# 15. Two clones that each hold only a first-check baseline taken at different
#     origin/main tips share the window "genesis": exactly one claim fires.
# =============================================================================
origin3="$tmp/origin3.git"
git init -q --bare "$origin3"
for c in cA cB; do
    git init -q "$tmp/$c"
    git -C "$tmp/$c" config user.email test@example.com
    git -C "$tmp/$c" config user.name "Cadence Test"
    git -C "$tmp/$c" config commit.gpgsign false
    git -C "$tmp/$c" remote add origin "$origin3"
done
bump3() { # bump3 <n> -- clone cB pushes n commits to origin3's main
    local i=0
    while [ "$i" -lt "$1" ]; do
        echo "x $RANDOM $i" >> "$tmp/cB/f"
        git -C "$tmp/cB" add f
        git -C "$tmp/cB" commit -q -m "b $i"
        i=$((i + 1))
    done
    git -C "$tmp/cB" push -q origin HEAD:main
}
chk3() { (cd "$tmp/$1" && "$cadence" check groom --merge-cadence 3 --max-age-hours 0 --loc-cadence 0); }
bump3 1
out=$(chk3 cA); rc=$?
check_rc "two clones: A's first check takes a baseline (not due)" 1 "$rc"
bump3 1
out=$(chk3 cB); rc=$?
check_rc "two clones: B's first check, at a later tip, takes a baseline (not due)" 1 "$rc"
grep -q '"baseline":true' "$tmp/cA/.git/maxine-agents/cadence/groom" 2>/dev/null \
    && report "a first-check baseline marker is marked as a baseline" 0 \
    || report "expected \"baseline\":true in A's baseline marker" 1
bump3 4
out=$(chk3 cA); rc=$?
check_rc "two clones: A is due past its baseline" 0 "$rc"
out=$(chk3 cB); rc=$?
check_rc "two clones: B is due past its baseline" 0 "$rc"
outA=$(cd "$tmp/cA" && MAXINE_AGENTS_SESSION_ID=sessA "$cadence" claim groom 2>/dev/null); rcA=$?
check_rc "two clones: A's claim wins the firing (rc0)" 0 "$rcA"
check_contains "two clones: A's claim keys the shared window genesis" "window=genesis" "$outA"
outB=$(cd "$tmp/cB" && MAXINE_AGENTS_SESSION_ID=sessB "$cadence" claim groom 2>/dev/null); rcB=$?
check_rc "two clones: B's claim is refused (rc10), not a second firing" 10 "$rcB"
check_contains "two clones: B is held on the shared window genesis" "window=genesis" "$outB"
(cd "$tmp/cA" && "$cadence" record groom) >/dev/null 2>&1
sha8_A=$(git -C "$tmp/cA" rev-parse refs/remotes/origin/main | cut -c1-8)
outA=$(cd "$tmp/cA" && MAXINE_AGENTS_SESSION_ID=sessA "$cadence" claim groom 2>/dev/null); rcA=$?
check_rc "after A's real record, A's next claim wins its new window (rc0)" 0 "$rcA"
check_contains "after a real record the window is A's recorded sha" "window=$sha8_A" "$outA"

# =============================================================================
# 16. A first check whose baseline cannot be written says so, warns once on
#     stderr, answers not due and writes no ref.
# =============================================================================
uw="$tmp/unwritable"
git clone -q "$origin3" "$uw"
: > "$uw/.git/maxine-agents"
refs_before=$(git ls-remote "$origin3")
out=$(cd "$uw" && "$cadence" check uw-case --merge-cadence 3 --max-age-hours 0 --loc-cadence 0 2>"$tmp/uw-err.txt"); rc=$?
check_rc "unwritable cache: the first check is not due" 1 "$rc"
check_contains "unwritable cache: the verdict says the baseline was NOT recorded" \
    "not due: uw-case -- first check, baseline NOT recorded (" "$out"
check_contains "unwritable cache: the verdict names the unwritable path" \
    "/.git/maxine-agents/cadence/uw-case unwritable)" "$out"
err_lines=$(grep -c . "$tmp/uw-err.txt")
[ "$err_lines" = "1" ] && grep -q "WARNING" "$tmp/uw-err.txt" \
    && report "unwritable cache: stderr carries the one warning and nothing else" 0 \
    || report "unwritable cache: expected exactly one WARNING line on stderr, got [$(cat "$tmp/uw-err.txt")]" 1
refs_after=$(git ls-remote "$origin3")
[ "$refs_before" = "$refs_after" ] \
    && report "unwritable cache: no ref is written on origin" 0 \
    || report "unwritable cache: origin's refs changed: [$refs_before] -> [$refs_after]" 1

# =============================================================================
# 17. After a baseline, arch-review.md's step-1 block (extracted verbatim)
#     audits from the root on demand and from base_sha once the cadence is
#     due; origin/main's script reads a baselined cache as "genesis".
# =============================================================================
ar_doc="$plugin_root/commands/arch-review.md"
ar_block="$tmp/ar-step1.sh"
awk '/^## 1\. Fix the window/ { sec = 1; next }
     sec && /^```bash$/ { inb = 1; next }
     inb && /^```$/ { exit }
     inb { print }' "$ar_doc" > "$ar_block"
printf '%s\n' 'echo "WINDOW_FROM=$MARKER_SHA"' 'echo "BRANCH=$DEFAULT_BRANCH"' >> "$ar_block"
grep -q 'cadence-due.sh" check archReview' "$ar_block" \
    && report "arch-review step-1 block extracted from arch-review.md" 0 \
    || report "could not extract arch-review.md's step-1 block: [$(cat "$ar_block")]" 1
origin4="$tmp/origin4.git"
git init -q --bare "$origin4"
c4="$tmp/c4"
git init -q "$c4"
git -C "$c4" config user.email test@example.com
git -C "$c4" config user.name "Cadence Test"
git -C "$c4" config commit.gpgsign false
git -C "$c4" remote add origin "$origin4"
bump4() { # bump4 <n> -- clone c4 pushes n commits to origin4's main
    local i=0
    while [ "$i" -lt "$1" ]; do
        echo "a $RANDOM $i" >> "$c4/f"
        git -C "$c4" add f
        git -C "$c4" commit -q -m "a $i"
        i=$((i + 1))
    done
    git -C "$c4" push -q origin HEAD:main
    git -C "$c4" fetch -q origin main
}
run_ar() {
    (cd "$c4" && MAXINE_AGENTS_SESSION_ID=sessAR MAXINE_AGENTS_CADENCE_ARCHREVIEW_MERGES=2 \
        MAXINE_AGENTS_CADENCE_ARCHREVIEW_MAXAGEHOURS=0 MAXINE_AGENTS_CADENCE_ARCHREVIEW_LOC=0 \
        /bin/bash "$ar_block" 2>/dev/null)
}
bump4 3
root4=$(git -C "$c4" rev-list --max-parents=0 HEAD | head -1)
base4=$(git -C "$c4" rev-parse refs/remotes/origin/main)
out=$(cd "$c4" && MAXINE_AGENTS_CADENCE_ARCHREVIEW_MERGES=2 MAXINE_AGENTS_CADENCE_ARCHREVIEW_MAXAGEHOURS=0 \
    MAXINE_AGENTS_CADENCE_ARCHREVIEW_LOC=0 "$cadence" check archReview); rc=$?
check_rc "arch-review fixture: the first check takes a baseline" 1 "$rc"
out=$(run_ar)
check_contains "on demand after a baseline (not due): the window starts at the root commit" "WINDOW_FROM=$root4" "$out"
nlog=$(git -C "$c4" log --oneline "${root4}..refs/remotes/origin/main" | grep -c .)
[ "$nlog" -gt 0 ] \
    && report "on demand after a baseline: the window is not empty ($nlog commits)" 0 \
    || report "on demand after a baseline: the window is empty" 1
bump4 2
out=$(run_ar)
check_contains "cadence-fired after a baseline (due): the window starts at base_sha" "WINDOW_FROM=$base4" "$out"
check_contains "cadence-fired after a baseline: the check inside the block said due" "due: archReview -- 2 merges" "$out"
# The next rows run the block against a stub cadence-due.sh that fetches nothing (it only answers default-branch), so a moved ref proves the
# block's own fetch.
stubplug="$tmp/stubplug"
mkdir -p "$stubplug/scripts"
printf '#!/bin/bash\ncase "$1" in (default-branch) exec "%s" "$@" ;; esac\nexit 1\n' "$cadence" > "$stubplug/scripts/cadence-due.sh"
chmod +x "$stubplug/scripts/cadence-due.sh"
run_ar_in() { # run_ar_in <clone> -- run the extracted block from that clone
    (cd "$1" && CLAUDE_PLUGIN_ROOT="$stubplug" /bin/bash "$ar_block" 2>/dev/null)
}

# A remote whose HEAD names a dash-led branch carrying a command: the block must not hand that name to
# git fetch, where it is read as --upload-pack; it fetches main instead.
origin6="$tmp/origin6.git"; c6src="$tmp/c6src"; c6="$tmp/c6"
git init -q --bare -b main "$origin6"
git init -q -b main "$c6src"
echo s > "$c6src/f"; git -C "$c6src" add f; git -C "$c6src" commit -q -m seed
git -C "$c6src" push -q "$origin6" main
evil6='refs/heads/--upload-pack=touch${IFS}PWNED;false'
git -C "$origin6" update-ref "$evil6" refs/heads/main
git -C "$origin6" symbolic-ref HEAD "$evil6"
git clone -q "$origin6" "$c6" >/dev/null 2>&1
echo t >> "$c6src/f"; git -C "$c6src" commit -q -am tip
git -C "$c6src" push -q "$origin6" main
tip6=$(git -C "$c6src" rev-parse HEAD)
out=$(run_ar_in "$c6")
pwned=$(find "$tmp" -name PWNED -print 2>/dev/null)
[ -z "$pwned" ] \
    && report "dash-led origin HEAD: the block runs no --upload-pack payload" 0 \
    || report "dash-led origin HEAD: the payload ran and left $pwned" 1
check_contains "dash-led origin HEAD: the block falls back to main" "BRANCH=main" "$out"
got6=$(git -C "$c6" rev-parse -q --verify refs/remotes/origin/main)
[ "$got6" = "$tip6" ] \
    && report "dash-led origin HEAD: the block fetched origin's main" 0 \
    || report "dash-led origin HEAD: refs/remotes/origin/main is $got6, not the pushed tip $tip6" 1

# A master repo whose origin/HEAD is unset: the block resolves as cadence-due.sh does (origin/main, then
# origin/master) and fetches master.
origin7="$tmp/origin7.git"; c7src="$tmp/c7src"; c7="$tmp/c7"
git init -q --bare -b master "$origin7"
git init -q -b master "$c7src"
echo s > "$c7src/f"; git -C "$c7src" add f; git -C "$c7src" commit -q -m seed
git -C "$c7src" push -q "$origin7" master
git clone -q "$origin7" "$c7"
git -C "$c7" remote set-head origin -d >/dev/null 2>&1
echo t >> "$c7src/f"; git -C "$c7src" commit -q -am tip
git -C "$c7src" push -q "$origin7" master
tip7=$(git -C "$c7src" rev-parse HEAD)
out=$(run_ar_in "$c7")
check_contains "master repo without origin/HEAD: the block resolves master" "BRANCH=master" "$out"
got7=$(git -C "$c7" rev-parse -q --verify refs/remotes/origin/master)
[ "$got7" = "$tip7" ] \
    && report "master repo without origin/HEAD: the block fetched origin's master" 0 \
    || report "master repo without origin/HEAD: refs/remotes/origin/master is $got7, not the pushed tip $tip7" 1

# A clone whose origin/HEAD names a branch that no longer exists (a rename plus a prune): the block ignores the
# dangling name, resolves origin/main and fetches main.
origin8="$tmp/origin8.git"; c8src="$tmp/c8src"; c8="$tmp/c8"
git init -q --bare -b main "$origin8"
git init -q -b main "$c8src"
echo s > "$c8src/f"; git -C "$c8src" add f; git -C "$c8src" commit -q -m seed
git -C "$c8src" push -q "$origin8" main
git clone -q "$origin8" "$c8"
git -C "$c8" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master
echo t >> "$c8src/f"; git -C "$c8src" commit -q -am tip
git -C "$c8src" push -q "$origin8" main
tip8=$(git -C "$c8src" rev-parse HEAD)
out=$(run_ar_in "$c8")
check_contains "dangling origin/HEAD: the block resolves main" "BRANCH=main" "$out"
got8=$(git -C "$c8" rev-parse -q --verify refs/remotes/origin/main)
[ "$got8" = "$tip8" ] \
    && report "dangling origin/HEAD: the block fetched origin's main" 0 \
    || report "dangling origin/HEAD: refs/remotes/origin/main is $got8, not the pushed tip $tip8" 1

mainplug="$tmp/mainplug"
mkdir -p "$mainplug/scripts"
ln -s "$plugin_root/lib" "$mainplug/lib"
if git -C "$repo_root" show refs/remotes/origin/main:plugins/maxine-agents/scripts/cadence-due.sh \
    > "$mainplug/scripts/cadence-due.sh" 2>/dev/null \
    || git -C "$repo_root" show "refs/remotes/origin/main:plugins/dev-loop/scripts/cadence-due.sh" \
    > "$mainplug/scripts/cadence-due.sh" 2>/dev/null; then
    chmod +x "$mainplug/scripts/cadence-due.sh"
    c5="$tmp/c5"
    git clone -q "$origin4" "$c5"
    (cd "$c5" && "$cadence" check oldv --merge-cadence 3 --max-age-hours 0 --loc-cadence 0) >/dev/null 2>&1
    out=$(cd "$c5" && MAXINE_AGENTS_SESSION_ID=sessOld "$mainplug/scripts/cadence-due.sh" claim oldv 2>/dev/null)
    check_contains "origin/main's cadence-due.sh claims a baselined cache as window=genesis" "window=genesis" "$out"
else
    echo "skip - origin/main has neither plugin path in $repo_root; the mixed-version row needs it"
fi

# ---------------------------------------------------------------------------
# A repo whose default branch is master (origin HEAD set): the fetch and the count follow master. A second
# clone pushes two commits, so only a fetch of origin's master and a read of refs/remotes/origin/master count 3.
morigin="$tmp/morigin.git"; mwork="$tmp/mwork"; mother="$tmp/mother"
git init -q --bare -b master "$morigin"
git init -q -b master "$mwork"
: > "$mwork/README.md"; git -C "$mwork" add README.md; git -C "$mwork" commit -q -m init
git -C "$mwork" remote add origin "$morigin"
git -C "$mwork" push -q origin master
git -C "$mwork" fetch -q origin
git -C "$mwork" remote set-head origin master >/dev/null
git clone -q "$morigin" "$mother"
echo a > "$mother/a"; git -C "$mother" add a; git -C "$mother" commit -q -m a
echo b > "$mother/b"; git -C "$mother" add b; git -C "$mother" commit -q -m b
git -C "$mother" push -q origin master
merr=$( { (cd "$mwork" && "$cadence" check mcase --merge-cadence 2 --max-age-hours 0 --loc-cadence 0) >/dev/null; } 2>&1 )
case "$merr" in
    *"fetch origin/main failed"*) report "master repo: no false 'fetch origin/main failed' line [$merr]" 1 ;;
    *) report "master repo: no false 'fetch origin/main failed' line" 0 ;;
esac
grep -q '"merge_count":3,' "$mwork/.git/maxine-agents/cadence/mcase" 2>/dev/null \
    && report "master repo: the baseline counts refs/remotes/origin/master after fetching it" 0 \
    || report "master repo: expected merge_count 3 from origin/master in: $(head -1 "$mwork/.git/maxine-agents/cadence/mcase" 2>/dev/null)" 1

# No origin, one unreachable remote with a master branch and no HEAD: the default branch comes from origin's
# local refs only, so the check never asks that remote and finishes at once.
uwork="$tmp/uwork"
git init -q -b master "$uwork"
: > "$uwork/README.md"; git -C "$uwork" add README.md; git -C "$uwork" commit -q -m init
git -C "$uwork" remote add upstream ssh://example.invalid/x
git -C "$uwork" update-ref refs/remotes/upstream/master HEAD
ustart=$(date +%s)
(cd "$uwork" && GIT_SSH_COMMAND='sleep 25 #' "$cadence" check groom >/dev/null 2>&1)
uelapsed=$(( $(date +%s) - ustart ))
[ "$uelapsed" -lt 5 ] \
    && report "no origin, unreachable upstream: check groom finishes in under 5 s (${uelapsed}s)" 0 \
    || report "no origin, unreachable upstream: check groom took ${uelapsed}s (asked a remote?)" 1

# A clone whose origin/HEAD is dangling (names master, which does not exist): the check resolves origin/main,
# fetches it and counts its commits, with no failed-fetch line for master.
dorigin="$tmp/dorigin.git"; dwork="$tmp/dwork"; dother="$tmp/dother"
git init -q --bare -b main "$dorigin"
git init -q -b main "$dother"
: > "$dother/README.md"; git -C "$dother" add README.md; git -C "$dother" commit -q -m init
git -C "$dother" push -q "$dorigin" main
git clone -q "$dorigin" "$dwork"
git -C "$dwork" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master
echo a > "$dother/a"; git -C "$dother" add a; git -C "$dother" commit -q -m a
echo b > "$dother/b"; git -C "$dother" add b; git -C "$dother" commit -q -m b
git -C "$dother" push -q "$dorigin" main
derr=$( { (cd "$dwork" && "$cadence" check dcase --merge-cadence 2 --max-age-hours 0 --loc-cadence 0) >/dev/null; } 2>&1 )
case "$derr" in
    *"fetch origin/master failed"*) report "dangling origin/HEAD: no 'fetch origin/master failed' line [$derr]" 1 ;;
    *) report "dangling origin/HEAD: no 'fetch origin/master failed' line" 0 ;;
esac
grep -q '"merge_count":3,' "$dwork/.git/maxine-agents/cadence/dcase" 2>/dev/null \
    && report "dangling origin/HEAD: the baseline counts refs/remotes/origin/main after fetching it" 0 \
    || report "dangling origin/HEAD: expected merge_count 3 from origin/main in: $(head -1 "$dwork/.git/maxine-agents/cadence/dcase" 2>/dev/null)" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-cadence-due: ok (all checks passed)"
    exit 0
fi
echo "check-cadence-due: $fail check(s) failed" >&2
exit 1
