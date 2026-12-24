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
#   - drift: 64 days of a consumer repository's fix cards (dates only) give
#     two family alarms and two pile alarms and no other; each rule has a
#     mutant that breaks the replay; two sessions act once, in both orders;
#     what is heard is what the claim printed, kept in its lock; a tracker
#     that was not read says "drift: not known", never a number.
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
# 4b. cadence.archReview.exclude: the lines of matching paths do not count.
# =============================================================================
ex="$tmp/ex"
git init -q -b main "$ex"
git -C "$ex" config user.email test@example.com
git -C "$ex" config user.name "Cadence Test"
mkdir -p "$ex/.claude" "$ex/src" "$ex/tests/deep"
ex_lines() { awk -v n="$1" -v t="$2" 'BEGIN { for (i = 1; i <= n; i++) print t, i }'; }
ex_commit() { git -C "$ex" add -A . && git -C "$ex" commit -q -m "$1"; }
ex_lines 10 a > "$ex/src/a.sh"; ex_lines 10 t > "$ex/tests/deep/t.sh"
ex_commit seed
ex_script="$cadence"
# ex_check <list as JSON, or - for none> <loc limit> -- the verdict of archReview on its changed lines, stderr included
ex_check() {
    ( cd "$ex" || exit 9
      [ "$1" = "-" ] || { MAXINE_AGENTS_CADENCE_ARCHREVIEW_EXCLUDE="$1"; export MAXINE_AGENTS_CADENCE_ARCHREVIEW_EXCLUDE; }
      "$ex_script" check archReview --merge-cadence 0 --max-age-hours 0 --loc-cadence "$2" 2>&1 )
}
ex_record() { (cd "$ex" && "$cadence" record archReview) >/dev/null 2>&1; }
ex_eq() { [ "$2" = "$3" ] && report "$1" 0 || report "$1 (expected [$3], got [$2])" 1; }
ex_due() { printf 'due: archReview -- %s changed lines since last run (>= loc cadence %s)%s [cache]' "$1" "$2" "$3"; }
ex_left() { printf ', %s lines left out by cadence.archReview.exclude' "$1"; }

ex_record
ex_lines 14 a > "$ex/src/a.sh"; ex_lines 3 t > "$ex/tests/deep/t.sh"; ex_lines 20 d > "$ex/README.md"
printf 'x\000y\n' > "$ex/src/pic.bin"
ex_commit "4 code lines added, 7 test lines removed, 20 lines of text, one binary file"
ex_eq "no list: every changed line counts and the line reads as before" "$(ex_check - 5)" "$(ex_due 31 5 "")"
ex_eq "an empty list: the same line" "$(ex_check '[]' 5)" "$(ex_due 31 5 "")"
ex_eq "a list: only the other paths count, additions and removals alike, a binary file as 0, and the line names both numbers" \
    "$(ex_check '["tests/*", "*.md"]' 4)" "$(ex_due 4 4 "$(ex_left 27)")"
out=$(ex_check '["tests/*", "*.md"]' 5); rc=$?
check_rc "a list: 4 counted lines are under a limit of 5" 1 "$rc"
ex_eq "a glob names whole paths, as in the plugin's other lists: a bare folder name matches nothing" \
    "$(ex_check '["tests"]' 5)" "$(ex_due 31 5 "$(ex_left 0)")"
ex_eq "a space in a glob does not make two of it" "$(ex_check '["x src/*"]' 5)" "$(ex_due 31 5 "$(ex_left 0)")"

# The mutant: a glob that matches nothing at all counts the tests and the text again.
mkdir -p "$tmp/m-ex"; cp -R "$plugin_root/scripts" "$tmp/m-ex/scripts"; ln -s "$plugin_root/lib" "$tmp/m-ex/lib"
sed 's/case "\$path" in (\$g) return 0 ;; esac/:/' "$cadence" > "$tmp/m-ex/scripts/cadence-due.sh"
cmp -s "$cadence" "$tmp/m-ex/scripts/cadence-due.sh" && report "mutant no exclusion: the edit changed nothing" 1
ex_script="$tmp/m-ex/scripts/cadence-due.sh"
ex_eq "mutant no exclusion: the 27 lines left out count again" "$(ex_check '["tests/*", "*.md"]' 5)" "$(ex_due 31 5 "$(ex_left 0)")"
ex_script="$cadence"

# A rename is a removal at the old path and an addition at the new one, each judged by its own path.
ex_record
git -C "$ex" mv src/a.sh tests/a.sh; ex_commit "14 lines from a counted path to an excluded one"
ex_eq "renamed out of the counted paths: the removal counts, the addition is left out" \
    "$(ex_check '["tests/*"]' 1)" "$(ex_due 14 1 "$(ex_left 14)")"
ex_record
git -C "$ex" mv tests/a.sh src/a.sh; ex_commit "and back"
ex_eq "renamed into the counted paths: the addition counts, the removal is left out" \
    "$(ex_check '["tests/*"]' 1)" "$(ex_due 14 1 "$(ex_left 14)")"

# Names that git would quote, or that hold the separators, are matched as they are. The index takes names that a
# file system may refuse.
ex_record
ex_blob=$(ex_lines 5 z | git -C "$ex" hash-object -w --stdin)
for ex_n in "tests/tab	x" "tests/new
line" "tests/\303\251" "tests/\377x" "src/new
tests/line"; do
    case "$ex_n" in *\\*) ex_n=$(printf "$ex_n") ;; esac
    printf '100644 %s\t%s\000' "$ex_blob" "$ex_n" | git -C "$ex" update-index -z --add --index-info
done
git -C "$ex" commit -q -m "five odd names"
ex_eq "a tab, a line break or a byte outside ASCII in a name does not hide it from the list" \
    "$(ex_check '["tests/*"]' 1)" "$(ex_due 5 1 "$(ex_left 20)")"

# A list that cannot be read: everything counts, and one line says so. With jq and with the plugin's own reader.
ex_said="cadence-due.sh: cadence.archReview.exclude cannot be read as a list of globs -- every changed line counts"
for ex_jq in 1 0; do
    for ex_cfg in '{"cadence":{"archReview":{"exclude":"tests/*"}}}' '{"cadence":{"archReview":{"exclude":{"a":"tests/*"}}}}' \
        '{"cadence":{"archReview":{"exclude":["tests/*",1]}}}' '{"cadence":{"archReview":{"exclude":"\"tests/*\""}}}' \
        '{"cadence":{"archReview":{"exclude":["tests/*"'; do
        printf '%s' "$ex_cfg" > "$ex/.claude/maxine-agents.json"
        out=$(_MAXINE_AGENTS_HAS_JQ=$ex_jq ex_check - 1)
        ex_eq "a list that cannot be read counts everything and says so (jq=$ex_jq): $ex_cfg" "$out" "$ex_said
$(ex_due 25 1 "")"
    done
    for ex_cfg in '["tests/*"]' '"[\"tests/*\"]"'; do
        printf '{"cadence":{"archReview":{"exclude":%s}}}' "$ex_cfg" > "$ex/.claude/maxine-agents.json"
        out=$(_MAXINE_AGENTS_HAS_JQ=$ex_jq ex_check - 1)
        ex_eq "the list in the config file is used, also from a string that holds one (jq=$ex_jq): $ex_cfg" "$out" "$(ex_due 5 1 "$(ex_left 20)")"
    done
    for ex_cfg in '""' '"[]"'; do
        printf '{"cadence":{"archReview":{"exclude":%s}}}' "$ex_cfg" > "$ex/.claude/maxine-agents.json"
        out=$(_MAXINE_AGENTS_HAS_JQ=$ex_jq ex_check - 1)
        ex_eq "an empty string and a string that holds an empty list are an empty list (jq=$ex_jq): $ex_cfg" "$out" "$(ex_due 25 1 "")"
    done
done
rm -f "$ex/.claude/maxine-agents.json"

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

# =============================================================================
# 18. drift: fix cards that pile up, and one fault that keeps coming back. The tracker is a fake that answers REST only.
#     A row of a list is: number, made, closed, found in, then optionally kind (fix), a door label (1) and an id (Q<number>).
# =============================================================================
. "$script_dir/lib/fake-gh-rest.sh"
make_fake_gh_rest "$tmp/drbin"
dr_json() { # dr_json <list.tsv> <out.json> -- the list as Issues, newest first
    awk -F'\t' '{
        k = ($5 == "" ? "fix" : $5)
        l = "{\"name\":\"id:Q" $1 "\"},{\"name\":\"kind:" k "\"}"
        if ($4 != "-") l = l ",{\"name\":\"found-in:" ($4 ~ /^[0-9]/ ? "Q" : "") $4 "\"}"
        if ($6 == "1") l = l ",{\"name\":\"door:no-origin\"}"
        r[NR] = sprintf("{\"number\":%d,\"state\":\"%s\",\"created_at\":\"%s\",\"closed_at\":%s,\"labels\":[%s]}", $1, ($3 == "-" ? "open" : "closed"), $2, ($3 == "-" ? "null" : "\"" $3 "\""), l)
    } END { printf "["; for (i = NR; i >= 1; i--) printf "%s%s", r[i], (i > 1 ? ",\n" : ""); print "]" }' "$1" > "$2"
}
dr_iso() { date -u -d "@$1" +%FT%TZ 2>/dev/null || date -u -r "$1" +%FT%TZ; }
dr_epoch() { date -u -d "$1" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s; }
dr_clone() { # dr_clone <name> -- a bare origin and two clones of it, <name>A and <name>B
    git init -q --bare -b main "$tmp/$1.git"
    git init -q -b main "$tmp/${1}A"
    git -C "$tmp/${1}A" remote add origin "$tmp/$1.git"
    git -C "$tmp/${1}A" commit -q --allow-empty -m init
    git -C "$tmp/${1}A" push -q origin main
    git clone -q "$tmp/$1.git" "$tmp/${1}B"
}
dr_script="$cadence"; dr_list=""; dr_env=""
dr() { # dr <clone> <cadence-due args...> -- the other cadences are off, so what is printed is drift's; $dr_env adds settings
    dr_in="$1"; shift
    # shellcheck disable=SC2086 # NAME=value words
    (cd "$tmp/$dr_in" && env PATH="$tmp/drbin:$PATH" KANBAN_ISSUES_REPO=o/r FAKE_GH_JSON="$dr_list" FAKE_GH_LOG="$tmp/dr-gh.log" \
        MAXINE_AGENTS_SESSION_ID="sess-$dr_in" MAXINE_AGENTS_CADENCE_GROOM_MODE=off MAXINE_AGENTS_CADENCE_ARCHREVIEW_MODE=off \
        MAXINE_AGENTS_CADENCE_HARVEST_MODE=off $dr_env /bin/bash "$dr_script" "$@" 2>"$tmp/dr-err.txt")
}
dr_eq() { if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (want [$3], got [$2])" 1; fi; }

# The fix cards of a consumer repository from 18 October to 22 December 2026: number, made, closed, found in ("-" when none).
cat > "$tmp/dates.tsv" <<'DATES'
40	2026-10-18T22:15:24Z	-	-
42	2026-10-18T22:19:28Z	-	-
44	2026-10-18T22:25:18Z	2026-12-19T10:42:14Z	-
46	2026-10-18T22:39:55Z	2026-10-19T02:04:48Z	-
47	2026-10-18T22:40:12Z	2026-10-19T02:14:20Z	-
48	2026-10-18T22:40:27Z	2026-10-19T01:58:03Z	-
49	2026-10-18T22:40:44Z	2026-10-19T02:08:31Z	-
56	2026-10-19T01:25:44Z	-	-
66	2026-10-19T13:47:52Z	2026-11-17T10:12:52Z	-
73	2026-10-19T15:21:43Z	2026-11-22T21:26:34Z	-
107	2026-11-13T08:48:09Z	2026-11-13T11:41:39Z	-
108	2026-11-13T08:48:41Z	2026-11-17T09:00:45Z	-
109	2026-11-13T08:49:12Z	2026-11-13T11:48:38Z	-
110	2026-11-13T08:49:44Z	2026-11-13T11:35:37Z	-
111	2026-11-13T08:50:16Z	2026-11-13T11:54:25Z	-
112	2026-11-13T08:50:49Z	2026-11-17T19:39:11Z	-
115	2026-11-13T09:35:51Z	-	-
116	2026-11-13T09:36:31Z	-	-
117	2026-11-13T09:37:02Z	2026-11-18T01:13:11Z	-
118	2026-11-13T09:37:36Z	2026-11-17T18:43:15Z	-
119	2026-11-13T09:38:09Z	2026-11-17T11:57:24Z	-
120	2026-11-13T09:38:42Z	2026-11-17T14:34:46Z	-
121	2026-11-13T09:39:16Z	2026-11-17T20:17:34Z	-
125	2026-11-13T09:41:26Z	2026-11-17T10:15:08Z	-
126	2026-11-13T09:46:36Z	2026-11-13T17:13:39Z	-
127	2026-11-13T09:47:15Z	2026-11-17T08:28:38Z	-
128	2026-11-13T09:47:54Z	2026-11-13T12:05:27Z	-
129	2026-11-13T09:48:28Z	2026-12-19T05:52:36Z	-
130	2026-11-13T10:13:20Z	2026-11-17T09:57:31Z	-
131	2026-11-13T10:13:56Z	2026-11-17T19:39:09Z	-
143	2026-11-13T12:11:56Z	2026-11-17T09:40:07Z	-
144	2026-11-13T12:12:28Z	2026-11-17T09:40:09Z	-
145	2026-11-13T12:12:58Z	2026-11-17T08:28:39Z	-
146	2026-11-13T12:13:31Z	2026-11-17T15:08:50Z	-
147	2026-11-13T12:14:03Z	2026-11-17T09:00:44Z	-
148	2026-11-13T12:14:37Z	2026-11-22T21:26:44Z	-
149	2026-11-13T12:15:12Z	2026-11-17T09:57:34Z	-
150	2026-11-13T12:15:43Z	2026-12-19T21:32:25Z	-
157	2026-11-13T16:43:14Z	2026-11-17T12:30:01Z	126
185	2026-11-14T02:31:52Z	-	-
193	2026-11-14T06:14:28Z	2026-11-14T09:41:30Z	-
213	2026-11-14T09:45:44Z	2026-11-14T10:28:50Z	-
216	2026-11-14T11:09:45Z	2026-11-17T20:17:36Z	-
229	2026-11-14T16:43:07Z	2026-11-14T18:37:15Z	-
230	2026-11-14T16:51:54Z	2026-11-15T06:29:30Z	-
231	2026-11-14T16:52:15Z	-	-
232	2026-11-14T16:52:37Z	2026-11-24T03:53:47Z	-
233	2026-11-14T16:52:57Z	2026-11-18T02:38:44Z	-
236	2026-11-14T17:13:26Z	2026-11-14T19:09:25Z	-
237	2026-11-14T17:46:08Z	-	229
238	2026-11-14T18:16:48Z	2026-11-16T03:35:04Z	-
239	2026-11-14T18:17:12Z	2026-11-15T00:36:18Z	-
250	2026-11-14T20:22:12Z	2026-11-15T21:03:37Z	-
252	2026-11-14T20:22:47Z	-	239
256	2026-11-14T21:19:52Z	2026-11-14T22:18:27Z	-
260	2026-11-14T22:53:37Z	2026-11-16T01:18:54Z	-
281	2026-11-15T01:45:41Z	2026-11-15T02:48:05Z	-
284	2026-11-15T02:33:52Z	2026-11-15T23:44:16Z	-
292	2026-11-15T05:17:35Z	2026-12-11T20:25:36Z	-
295	2026-11-15T05:47:58Z	2026-11-15T12:00:43Z	-
299	2026-11-15T07:33:59Z	2026-11-15T10:19:55Z	-
300	2026-11-15T07:56:10Z	2026-12-19T19:17:23Z	-
302	2026-11-15T08:33:00Z	2026-12-19T20:02:54Z	-
307	2026-11-15T10:09:41Z	2026-11-15T11:32:25Z	-
316	2026-11-15T18:20:41Z	2026-11-18T01:13:12Z	-
324	2026-11-15T20:51:35Z	2026-11-16T00:08:06Z	-
340	2026-11-15T23:46:37Z	2026-11-16T00:33:32Z	-
361	2026-11-16T03:01:43Z	2026-11-16T08:26:11Z	-
362	2026-11-16T03:02:08Z	2026-11-16T13:56:31Z	238
363	2026-11-16T03:02:36Z	2026-11-16T21:07:27Z	-
369	2026-11-16T05:56:34Z	-	-
371	2026-11-16T06:48:51Z	2026-11-16T13:00:43Z	-
373	2026-11-16T06:53:33Z	2026-11-16T06:54:31Z	-
374	2026-11-16T06:54:45Z	2026-11-16T06:55:37Z	-
375	2026-11-16T06:55:49Z	2026-11-16T06:56:45Z	-
382	2026-11-16T09:31:16Z	2026-11-16T14:47:45Z	-
384	2026-11-16T10:21:03Z	2026-11-16T17:37:31Z	-
385	2026-11-16T10:21:30Z	2026-11-17T04:17:57Z	-
386	2026-11-16T10:22:51Z	2026-11-16T16:14:24Z	-
388	2026-11-16T11:36:07Z	2026-11-16T22:31:46Z	-
391	2026-11-16T12:23:39Z	2026-11-17T00:40:11Z	-
396	2026-11-16T15:32:45Z	2026-11-16T19:18:39Z	-
397	2026-11-16T15:33:16Z	2026-11-16T23:51:12Z	-
398	2026-11-16T15:33:44Z	2026-11-17T02:23:25Z	384
399	2026-11-16T15:34:47Z	2026-11-16T15:35:57Z	-
402	2026-11-16T16:50:39Z	2026-11-16T21:56:12Z	-
405	2026-11-16T18:06:16Z	2026-11-16T18:07:23Z	-
409	2026-11-16T20:32:45Z	2026-11-23T23:34:54Z	388
413	2026-11-16T21:39:01Z	2026-11-16T21:57:23Z	-
414	2026-11-16T21:39:44Z	2026-11-16T21:40:45Z	-
419	2026-11-16T23:20:23Z	2026-11-17T06:27:42Z	385
420	2026-11-16T23:21:22Z	2026-11-18T11:01:04Z	-
425	2026-11-17T01:47:29Z	2026-11-17T01:48:38Z	-
428	2026-11-17T03:31:03Z	-	-
429	2026-11-17T03:46:19Z	2026-11-17T03:47:21Z	-
431	2026-11-17T04:35:31Z	2026-11-18T14:04:22Z	-
433	2026-11-17T04:38:40Z	-	-
434	2026-11-17T04:57:15Z	2026-11-18T13:31:10Z	-
436	2026-11-17T05:15:55Z	2026-11-17T07:59:02Z	-
439	2026-11-17T05:52:05Z	-	419
445	2026-11-17T07:17:32Z	2026-11-17T07:18:35Z	-
446	2026-11-17T08:21:06Z	2026-11-19T01:24:52Z	-
449	2026-11-17T09:34:41Z	2026-12-22T07:57:30Z	125
452	2026-11-17T10:40:45Z	-	-
454	2026-11-17T11:13:27Z	2026-12-19T17:03:24Z	-
457	2026-11-17T12:13:40Z	2026-11-18T00:14:39Z	-
459	2026-11-17T14:00:08Z	-	-
464	2026-11-17T16:22:22Z	2026-11-17T23:07:40Z	-
465	2026-11-17T16:38:24Z	2026-11-17T16:40:57Z	-
469	2026-11-17T16:45:41Z	2026-11-17T16:46:59Z	-
470	2026-11-17T16:56:58Z	2026-11-18T00:53:01Z	-
482	2026-11-17T23:19:48Z	2026-11-17T23:20:17Z	-
483	2026-11-17T23:19:51Z	2026-11-17T23:20:18Z	-
485	2026-11-17T23:48:32Z	2026-11-17T23:50:04Z	-
489	2026-11-18T00:37:19Z	2026-11-21T02:34:36Z	-
492	2026-11-18T01:59:51Z	2026-11-18T07:57:27Z	-
493	2026-11-18T02:00:23Z	2026-11-19T16:28:05Z	-
494	2026-11-18T02:00:55Z	2026-11-20T02:18:23Z	-
495	2026-11-18T02:01:26Z	2026-11-18T07:36:36Z	-
496	2026-11-18T02:01:58Z	2026-11-19T12:49:20Z	-
497	2026-11-18T02:02:29Z	2026-11-20T03:58:19Z	-
499	2026-11-18T02:03:33Z	2026-12-22T01:59:14Z	-
500	2026-11-18T02:04:03Z	2026-12-22T01:59:14Z	-
501	2026-11-18T02:04:36Z	2026-11-23T06:55:30Z	-
502	2026-11-18T02:05:06Z	2026-12-04T20:27:12Z	-
510	2026-11-18T04:08:24Z	2026-11-19T07:50:51Z	492
512	2026-11-18T04:41:00Z	2026-11-19T07:50:53Z	492
518	2026-11-18T06:37:23Z	2026-11-18T22:12:59Z	457
520	2026-11-18T08:25:37Z	2026-11-18T09:40:32Z	-
523	2026-11-18T11:46:30Z	2026-11-18T16:43:54Z	-
526	2026-11-18T13:13:08Z	2026-11-18T14:36:56Z	-
542	2026-11-18T20:00:52Z	2026-11-18T20:42:39Z	-
543	2026-11-18T20:01:20Z	2026-11-19T02:01:43Z	-
550	2026-11-19T01:44:17Z	2026-11-19T04:54:39Z	-
561	2026-11-19T11:21:42Z	2026-11-19T23:59:11Z	-
564	2026-11-19T12:50:20Z	2026-11-19T14:49:16Z	496
566	2026-11-19T12:51:03Z	2026-11-19T18:09:05Z	496
567	2026-11-19T12:51:29Z	2026-11-19T20:16:31Z	-
568	2026-11-19T13:52:27Z	2026-11-19T17:24:06Z	-
573	2026-11-19T15:34:43Z	2026-11-19T19:39:59Z	-
574	2026-11-19T15:35:11Z	2026-11-19T22:03:44Z	-
576	2026-11-19T17:02:20Z	2026-11-19T23:01:44Z	-
578	2026-11-19T17:26:12Z	2026-11-20T00:37:06Z	-
584	2026-11-19T23:03:15Z	2026-11-20T03:14:06Z	-
588	2026-11-20T00:22:54Z	2026-11-20T04:56:51Z	578
590	2026-11-20T01:33:55Z	2026-11-20T10:09:08Z	497
592	2026-11-20T02:10:11Z	2026-11-20T10:50:38Z	-
596	2026-11-20T05:32:41Z	2026-11-20T08:44:46Z	-
602	2026-11-20T09:45:20Z	2026-11-20T12:01:34Z	-
605	2026-11-20T11:48:07Z	2026-11-21T04:05:55Z	-
606	2026-11-20T12:27:36Z	2026-11-21T07:28:22Z	-
607	2026-11-20T13:21:03Z	2026-11-21T09:04:22Z	-
608	2026-11-20T13:22:07Z	2026-11-21T05:25:54Z	605
610	2026-11-20T17:18:10Z	2026-11-21T19:48:39Z	-
611	2026-11-20T17:43:19Z	2026-11-21T06:42:48Z	-
612	2026-11-20T18:01:26Z	2026-11-22T06:01:33Z	-
613	2026-11-20T18:29:15Z	2026-11-21T19:47:51Z	-
614	2026-11-20T18:42:07Z	2026-11-21T08:23:34Z	-
615	2026-11-20T18:56:58Z	2026-11-22T01:29:42Z	-
616	2026-11-20T19:24:31Z	2026-11-21T18:24:50Z	614
617	2026-11-20T19:29:59Z	2026-11-21T03:17:46Z	614
618	2026-11-20T19:50:05Z	2026-11-21T06:04:06Z	617
619	2026-11-20T19:50:39Z	2026-11-21T04:46:05Z	617
620	2026-11-20T19:59:07Z	2026-11-21T09:45:05Z	614
621	2026-11-20T19:59:39Z	2026-11-21T13:55:45Z	614
622	2026-11-20T20:18:05Z	2026-11-21T12:25:26Z	-
623	2026-11-20T20:18:36Z	2026-11-22T02:10:54Z	-
624	2026-11-20T20:27:45Z	2026-11-21T10:30:31Z	623
625	2026-11-20T21:07:27Z	2026-11-21T16:09:51Z	621
626	2026-11-20T21:19:15Z	2026-11-21T20:34:44Z	616
627	2026-11-20T21:41:06Z	2026-11-21T21:34:35Z	-
628	2026-11-20T21:52:55Z	2026-11-21T23:41:00Z	-
640	2026-11-21T07:29:24Z	2026-11-22T03:34:09Z	-
642	2026-11-21T07:38:45Z	2026-11-22T11:12:26Z	-
645	2026-11-21T08:32:01Z	2026-11-22T04:17:09Z	-
652	2026-11-21T12:39:19Z	2026-11-21T14:41:38Z	-
654	2026-11-21T13:31:32Z	2026-11-21T16:54:29Z	-
662	2026-11-21T18:41:46Z	2026-11-22T17:13:29Z	-
664	2026-11-21T22:40:08Z	2026-11-22T06:41:23Z	640
665	2026-11-21T22:40:33Z	2026-11-22T04:59:26Z	-
672	2026-11-22T04:27:06Z	2026-11-22T15:24:26Z	-
674	2026-11-22T05:21:36Z	2026-11-22T07:25:28Z	-
677	2026-11-22T09:51:59Z	2026-11-22T19:18:34Z	-
678	2026-11-22T10:28:45Z	2026-11-22T12:23:57Z	-
683	2026-11-22T14:06:18Z	2026-11-22T23:22:06Z	-
686	2026-11-22T15:42:15Z	2026-11-22T22:21:48Z	677
692	2026-11-22T22:56:17Z	2026-11-23T07:39:28Z	-
699	2026-11-23T01:02:04Z	2026-11-24T11:39:42Z	-
700	2026-11-23T01:26:19Z	2026-11-23T05:05:48Z	-
701	2026-11-23T04:16:59Z	2026-11-23T08:51:13Z	501
705	2026-11-23T07:27:13Z	2026-11-24T01:58:34Z	-
714	2026-11-24T06:38:39Z	2026-11-30T13:36:22Z	-
716	2026-11-24T09:31:42Z	2026-11-24T19:13:58Z	699
720	2026-11-24T13:30:16Z	2026-11-25T03:23:09Z	-
721	2026-11-24T14:24:42Z	2026-11-24T19:14:00Z	-
723	2026-11-24T16:20:20Z	2026-12-21T13:10:22Z	721
726	2026-11-25T00:07:48Z	2026-11-28T21:44:30Z	-
731	2026-11-25T04:01:57Z	2026-11-25T10:25:56Z	-
735	2026-11-25T08:19:24Z	2026-11-28T00:29:50Z	-
738	2026-11-25T12:32:54Z	2026-12-10T20:05:31Z	-
741	2026-11-25T16:26:03Z	2026-11-28T21:44:32Z	-
753	2026-11-25T21:30:14Z	2026-11-26T11:41:30Z	-
770	2026-11-25T22:54:52Z	2026-11-26T16:01:32Z	-
780	2026-11-26T06:33:04Z	2026-12-11T23:28:41Z	-
781	2026-11-26T06:45:06Z	-	-
789	2026-11-26T13:52:29Z	2026-11-27T08:47:56Z	-
790	2026-11-26T14:18:52Z	2026-12-06T09:36:49Z	-
792	2026-11-26T15:21:15Z	2026-12-11T16:12:11Z	-
795	2026-11-26T18:11:10Z	-	-
796	2026-11-26T18:11:44Z	2026-12-10T17:39:05Z	-
801	2026-11-26T20:26:16Z	2026-12-11T21:19:15Z	-
802	2026-11-26T20:26:43Z	2026-12-03T18:40:15Z	-
803	2026-11-26T20:33:32Z	2026-11-28T01:05:37Z	-
805	2026-11-27T00:22:32Z	2026-11-27T08:00:53Z	-
806	2026-11-27T00:37:38Z	2026-11-28T02:56:18Z	-
813	2026-11-27T06:19:31Z	-	-
816	2026-11-27T09:54:51Z	2026-11-27T18:45:20Z	-
818	2026-11-27T16:38:49Z	2026-12-22T01:59:13Z	-
819	2026-11-27T16:59:27Z	2026-11-27T23:31:56Z	-
825	2026-11-27T22:47:19Z	2026-12-14T00:16:26Z	-
826	2026-11-27T23:29:15Z	2026-11-28T06:57:54Z	806
828	2026-11-28T00:32:36Z	-	-
830	2026-11-28T01:21:59Z	2026-11-29T00:49:02Z	-
833	2026-11-28T03:51:31Z	2026-11-28T12:50:57Z	-
838	2026-11-28T05:51:08Z	2026-11-28T20:36:25Z	-
843	2026-11-28T07:07:01Z	2026-11-28T08:51:28Z	-
846	2026-11-28T07:43:33Z	2026-11-28T14:59:31Z	-
851	2026-11-28T15:14:32Z	2026-12-22T01:59:16Z	-
861	2026-11-29T02:03:30Z	2026-11-29T04:47:22Z	-
864	2026-11-29T03:52:19Z	2026-11-29T06:38:39Z	-
873	2026-11-29T16:03:26Z	-	-
874	2026-11-29T17:49:32Z	2026-12-22T00:53:14Z	-
878	2026-11-29T20:02:17Z	2026-12-02T12:34:34Z	-
879	2026-11-29T20:17:21Z	2026-11-30T01:17:45Z	-
882	2026-11-29T20:29:46Z	2026-11-30T02:22:22Z	-
891	2026-11-29T22:59:28Z	-	-
892	2026-11-29T22:59:58Z	2026-11-30T09:18:13Z	-
893	2026-11-29T23:04:29Z	2026-11-30T06:23:48Z	879
896	2026-11-29T23:19:44Z	2026-11-30T08:07:35Z	-
903	2026-11-30T01:56:58Z	2026-12-10T20:12:18Z	-
907	2026-11-30T02:13:10Z	-	-
909	2026-11-30T02:15:37Z	2026-11-30T10:19:48Z	-
911	2026-11-30T02:38:16Z	2026-11-30T12:39:51Z	-
912	2026-11-30T02:43:41Z	2026-11-30T11:22:48Z	-
913	2026-11-30T03:22:38Z	-	-
915	2026-11-30T05:04:57Z	-	-
916	2026-11-30T05:11:30Z	-	-
921	2026-11-30T09:20:34Z	2026-12-22T00:53:15Z	-
928	2026-11-30T13:45:39Z	2026-11-30T18:18:43Z	-
929	2026-11-30T13:46:06Z	2026-12-01T00:53:39Z	-
930	2026-11-30T13:46:31Z	2026-12-14T01:14:13Z	911
931	2026-11-30T13:46:59Z	2026-12-22T01:59:16Z	-
932	2026-11-30T13:47:28Z	2026-11-30T21:54:46Z	896
934	2026-11-30T13:55:30Z	2026-12-14T00:22:43Z	-
935	2026-11-30T13:55:58Z	-	-
938	2026-11-30T17:03:04Z	2026-12-01T01:40:02Z	928
940	2026-11-30T18:55:57Z	2026-12-07T03:47:47Z	-
947	2026-11-30T22:12:42Z	-	-
948	2026-11-30T22:21:30Z	2026-12-04T00:14:58Z	-
950	2026-11-30T23:19:11Z	2026-12-22T01:59:16Z	932
958	2026-12-01T01:59:17Z	2026-12-11T18:54:34Z	-
960	2026-12-01T02:00:37Z	2026-12-22T00:53:11Z	-
964	2026-12-01T05:19:15Z	2026-12-03T22:57:43Z	802
965	2026-12-01T15:19:07Z	2026-12-19T13:52:46Z	-
966	2026-12-01T16:19:20Z	-	-
967	2026-12-01T17:33:23Z	-	966
968	2026-12-01T17:34:04Z	2026-12-22T09:23:01Z	966
969	2026-12-01T18:29:59Z	2026-12-19T18:32:15Z	-
970	2026-12-01T18:31:10Z	-	-
972	2026-12-02T02:07:59Z	-	966
973	2026-12-02T03:07:45Z	2026-12-18T20:31:46Z	967
974	2026-12-02T05:25:38Z	2026-12-16T20:04:12Z	960
975	2026-12-02T08:08:52Z	2026-12-19T17:50:24Z	973
976	2026-12-02T08:10:29Z	2026-12-19T14:47:41Z	973
977	2026-12-02T09:20:11Z	2026-12-22T07:57:29Z	976
978	2026-12-02T10:14:20Z	2026-12-22T14:35:27Z	977
979	2026-12-02T11:17:51Z	2026-12-22T01:59:19Z	-
980	2026-12-02T12:56:56Z	2026-12-22T00:53:23Z	970
981	2026-12-02T13:12:23Z	2026-12-22T01:59:19Z	-
982	2026-12-02T15:24:27Z	-	-
983	2026-12-02T17:34:20Z	-	452
984	2026-12-02T17:49:43Z	2026-12-19T10:42:13Z	-
985	2026-12-02T18:13:36Z	-	302
986	2026-12-02T18:35:49Z	2026-12-22T06:42:01Z	300
987	2026-12-02T19:06:18Z	2026-12-19T08:58:49Z	129
988	2026-12-02T19:49:39Z	-	185
989	2026-12-03T05:06:38Z	2026-12-22T00:53:20Z	-
990	2026-12-03T05:57:44Z	2026-12-22T00:53:25Z	989
991	2026-12-03T06:39:28Z	2026-12-22T07:57:30Z	449
992	2026-12-03T07:44:02Z	2026-12-19T22:12:14Z	991
1015	2026-12-03T18:22:55Z	2026-12-03T22:57:47Z	-
1016	2026-12-03T20:33:03Z	-	-
1021	2026-12-04T16:08:11Z	-	-
1022	2026-12-04T16:18:02Z	-	-
1025	2026-12-04T16:34:39Z	2026-12-04T22:02:42Z	802
1027	2026-12-04T16:36:11Z	2026-12-05T16:12:27Z	1015
1047	2026-12-06T03:53:26Z	2026-12-06T14:45:23Z	502
1049	2026-12-06T06:20:03Z	2026-12-20T18:37:09Z	1047
1051	2026-12-06T10:58:59Z	2026-12-07T01:49:49Z	-
1052	2026-12-06T11:12:19Z	2026-12-06T13:35:05Z	-
1053	2026-12-06T11:53:49Z	2026-12-20T17:59:57Z	-
1054	2026-12-06T12:12:37Z	-	-
1057	2026-12-06T14:09:57Z	-	-
1058	2026-12-06T14:36:57Z	2026-12-20T14:31:29Z	-
1066	2026-12-06T20:04:01Z	2026-12-07T05:48:42Z	-
1068	2026-12-06T21:25:27Z	2026-12-20T13:53:15Z	-
1071	2026-12-06T23:03:14Z	-	-
1073	2026-12-06T23:04:29Z	-	-
1074	2026-12-06T23:05:04Z	2026-12-16T12:20:31Z	-
1075	2026-12-06T23:05:41Z	2026-12-07T08:25:37Z	-
1077	2026-12-06T23:06:55Z	2026-12-16T13:04:56Z	-
1085	2026-12-07T04:41:49Z	2026-12-07T10:11:10Z	-
1086	2026-12-07T05:09:42Z	-	-
1089	2026-12-07T06:13:45Z	2026-12-07T12:24:57Z	-
1091	2026-12-07T06:16:21Z	2026-12-20T20:29:20Z	-
1092	2026-12-07T06:17:00Z	-	-
1094	2026-12-07T06:18:15Z	-	-
1095	2026-12-07T06:18:52Z	2026-12-09T07:01:04Z	-
1096	2026-12-07T06:19:30Z	2026-12-09T03:12:01Z	-
1097	2026-12-07T06:20:06Z	-	-
1098	2026-12-07T06:47:14Z	-	-
1099	2026-12-07T07:10:39Z	2026-12-13T02:37:26Z	1089
1103	2026-12-07T09:08:30Z	2026-12-09T01:06:29Z	-
1112	2026-12-07T10:25:40Z	2026-12-17T04:11:25Z	-
1116	2026-12-07T12:06:00Z	2026-12-09T05:11:19Z	-
1117	2026-12-07T12:06:39Z	2026-12-09T10:20:47Z	-
1118	2026-12-07T12:07:16Z	-	-
1119	2026-12-07T12:07:56Z	-	-
1120	2026-12-07T12:08:35Z	-	-
1121	2026-12-07T12:09:12Z	2026-12-08T22:53:52Z	-
1128	2026-12-08T23:24:32Z	-	1103
1130	2026-12-09T00:01:09Z	2026-12-09T00:11:00Z	-
1133	2026-12-09T02:48:45Z	-	-
1137	2026-12-09T04:38:31Z	2026-12-20T03:27:07Z	-
1141	2026-12-10T04:57:11Z	2026-12-16T09:29:23Z	-
1144	2026-12-10T16:18:29Z	-	-
1147	2026-12-10T17:03:59Z	2026-12-12T04:44:51Z	-
1152	2026-12-10T19:48:59Z	2026-12-19T10:01:07Z	-
1153	2026-12-10T19:49:31Z	2026-12-19T07:48:24Z	-
1158	2026-12-10T20:02:09Z	-	-
1159	2026-12-10T20:02:47Z	-	-
1161	2026-12-10T20:05:13Z	-	-
1162	2026-12-10T20:48:46Z	-	-
1164	2026-12-10T22:01:45Z	2026-12-13T23:39:28Z	-
1167	2026-12-11T00:52:17Z	-	-
1174	2026-12-11T16:57:31Z	-	-
1177	2026-12-11T17:00:36Z	-	-
1178	2026-12-11T17:26:51Z	-	-
1183	2026-12-11T18:54:51Z	2026-12-21T02:09:56Z	-
1184	2026-12-11T19:11:15Z	2026-12-12T05:31:20Z	-
1190	2026-12-12T00:41:21Z	2026-12-13T08:43:18Z	-
1191	2026-12-12T00:42:00Z	2026-12-13T14:00:03Z	1141
1192	2026-12-12T00:42:36Z	2026-12-13T06:20:40Z	-
1193	2026-12-12T00:43:14Z	2026-12-13T00:43:46Z	-
1197	2026-12-12T03:23:36Z	2026-12-20T11:49:27Z	-
1198	2026-12-12T03:24:05Z	2026-12-13T05:12:17Z	-
1202	2026-12-12T06:29:41Z	2026-12-13T01:33:09Z	-
1207	2026-12-12T10:11:01Z	2026-12-12T13:09:05Z	-
1208	2026-12-12T10:11:37Z	2026-12-12T16:40:44Z	-
1209	2026-12-12T10:44:29Z	2026-12-12T20:10:15Z	-
1212	2026-12-12T11:55:10Z	2026-12-12T22:14:09Z	1207
1218	2026-12-12T15:00:26Z	2026-12-13T01:33:09Z	1202
1219	2026-12-12T15:10:31Z	2026-12-13T01:33:10Z	1202
1224	2026-12-12T18:45:43Z	2026-12-12T23:48:07Z	-
1225	2026-12-12T18:46:33Z	2026-12-12T22:57:43Z	-
1226	2026-12-12T18:47:12Z	2026-12-13T03:51:54Z	-
1236	2026-12-13T02:04:19Z	2026-12-13T09:25:41Z	1224
1237	2026-12-13T02:04:57Z	2026-12-13T04:28:50Z	-
1244	2026-12-13T06:26:36Z	2026-12-13T10:00:22Z	-
1248	2026-12-13T09:04:31Z	2026-12-13T12:56:43Z	-
1251	2026-12-13T09:48:51Z	2026-12-13T17:27:54Z	1191
1253	2026-12-13T10:32:45Z	2026-12-13T15:17:54Z	1248
1255	2026-12-13T12:11:08Z	2026-12-13T14:32:54Z	-
1258	2026-12-13T13:19:06Z	2026-12-13T18:30:18Z	1236
1259	2026-12-13T13:19:40Z	2026-12-13T16:46:45Z	-
1274	2026-12-13T20:34:18Z	-	-
1275	2026-12-13T21:49:25Z	2026-12-20T17:21:21Z	-
1278	2026-12-14T16:40:54Z	2026-12-16T04:34:41Z	-
1289	2026-12-15T22:53:18Z	2026-12-16T08:47:04Z	-
1290	2026-12-15T22:53:46Z	2026-12-21T06:59:19Z	-
1293	2026-12-15T22:55:23Z	-	-
1301	2026-12-15T23:37:29Z	2026-12-16T01:07:12Z	-
1302	2026-12-16T00:43:46Z	-	-
1308	2026-12-16T02:54:00Z	2026-12-19T23:41:05Z	-
1309	2026-12-16T03:06:14Z	2026-12-16T05:37:35Z	-
1310	2026-12-16T03:06:50Z	2026-12-16T06:27:41Z	1259
1318	2026-12-16T04:58:09Z	2026-12-16T21:43:36Z	-
1321	2026-12-16T07:46:41Z	2026-12-19T04:46:49Z	-
1327	2026-12-16T11:39:40Z	2026-12-19T23:00:48Z	-
1328	2026-12-16T11:40:14Z	2026-12-20T01:20:37Z	-
1329	2026-12-16T11:40:48Z	2026-12-20T02:19:25Z	-
1330	2026-12-16T11:41:16Z	2026-12-18T22:41:36Z	-
1331	2026-12-16T11:41:51Z	-	-
1333	2026-12-16T12:21:50Z	2026-12-17T01:35:24Z	-
1340	2026-12-16T18:04:26Z	2026-12-21T02:09:56Z	1183
1342	2026-12-16T20:23:11Z	-	1049
1344	2026-12-16T21:04:20Z	2026-12-16T23:36:07Z	-
1345	2026-12-16T21:20:32Z	2026-12-21T03:20:56Z	1333
1347	2026-12-16T22:40:47Z	-	-
1348	2026-12-16T22:41:21Z	-	-
1349	2026-12-16T23:29:32Z	-	-
1351	2026-12-17T00:41:53Z	-	-
1352	2026-12-17T01:26:01Z	-	1092
1354	2026-12-17T03:29:42Z	-	1345
1355	2026-12-17T03:59:28Z	-	-
1358	2026-12-18T16:07:29Z	-	-
1359	2026-12-18T16:50:14Z	2026-12-18T21:22:00Z	-
1360	2026-12-18T16:50:47Z	2026-12-22T05:23:47Z	-
1363	2026-12-18T17:44:04Z	2026-12-19T01:51:59Z	1359
1367	2026-12-18T19:14:11Z	2026-12-22T00:26:29Z	1363
1369	2026-12-18T19:32:26Z	2026-12-19T20:51:37Z	1330
1373	2026-12-18T20:47:35Z	2026-12-22T03:13:05Z	-
1374	2026-12-18T20:53:13Z	2026-12-18T21:02:17Z	300
1377	2026-12-18T21:30:21Z	2026-12-19T12:59:26Z	984
1379	2026-12-18T23:57:34Z	2026-12-19T11:30:27Z	-
1380	2026-12-19T00:00:57Z	2026-12-19T12:13:56Z	-
1381	2026-12-19T00:01:26Z	-	-
1382	2026-12-19T00:01:57Z	2026-12-19T03:44:43Z	-
1383	2026-12-19T00:02:31Z	-	-
1384	2026-12-19T00:03:02Z	-	-
1385	2026-12-19T01:08:15Z	-	1382
1407	2026-12-19T20:35:09Z	-	-
1413	2026-12-19T23:44:45Z	2026-12-20T16:20:03Z	-
1418	2026-12-20T02:45:51Z	-	-
1429	2026-12-20T10:24:45Z	-	-
1430	2026-12-20T11:11:20Z	-	1197
1443	2026-12-20T19:23:23Z	-	-
1446	2026-12-20T22:34:51Z	-	-
1447	2026-12-20T22:53:45Z	-	-
1451	2026-12-21T02:54:36Z	-	1345
1454	2026-12-21T05:21:45Z	-	-
1455	2026-12-21T05:42:11Z	-	-
1456	2026-12-21T05:51:45Z	-	-
1465	2026-12-21T22:50:52Z	-	-
1467	2026-12-21T23:24:40Z	-	1373
1474	2026-12-22T01:31:25Z	2026-12-22T12:31:17Z	977
1475	2026-12-22T01:53:10Z	-	1360
1477	2026-12-22T02:21:53Z	-	-
1478	2026-12-22T02:22:38Z	-	-
1479	2026-12-22T02:23:23Z	-	-
1480	2026-12-22T02:24:07Z	-	-
1481	2026-12-22T02:24:50Z	-	-
1482	2026-12-22T02:33:31Z	-	-
1483	2026-12-22T02:34:16Z	-	-
1486	2026-12-22T02:50:34Z	-	1446
1487	2026-12-22T03:06:28Z	-	1446
1488	2026-12-22T03:21:40Z	-	986
1489	2026-12-22T03:30:00Z	-	1475
1490	2026-12-22T03:30:46Z	-	-
1491	2026-12-22T03:53:43Z	-	1467
1492	2026-12-22T04:00:45Z	-	-
1496	2026-12-22T04:39:24Z	-	1474
1497	2026-12-22T04:52:22Z	-	1475
1500	2026-12-22T06:01:46Z	-	-
1502	2026-12-22T06:27:26Z	-	-
1503	2026-12-22T06:29:33Z	-	-
1505	2026-12-22T07:01:13Z	-	1477
1506	2026-12-22T07:01:53Z	-	1477
1507	2026-12-22T07:16:27Z	-	1477
1508	2026-12-22T07:33:48Z	-	795
1509	2026-12-22T07:51:31Z	-	1384
1512	2026-12-22T08:49:02Z	-	978
1513	2026-12-22T08:57:38Z	-	978
1514	2026-12-22T09:06:58Z	-	185
1515	2026-12-22T09:18:08Z	-	185
1517	2026-12-22T09:43:56Z	-	-
1518	2026-12-22T10:06:10Z	-	1488
1519	2026-12-22T10:06:56Z	-	1488
1520	2026-12-22T10:22:21Z	-	-
1521	2026-12-22T10:23:10Z	-	1478
1522	2026-12-22T10:23:58Z	-	1479
1523	2026-12-22T10:24:38Z	-	185
1524	2026-12-22T10:25:20Z	-	1515
1525	2026-12-22T10:32:38Z	-	1496
1527	2026-12-22T11:06:29Z	-	115
1528	2026-12-22T11:33:40Z	-	1492
1530	2026-12-22T12:00:37Z	-	115
1531	2026-12-22T12:01:17Z	-	1519
1532	2026-12-22T12:01:24Z	-	115
1533	2026-12-22T12:13:47Z	-	-
1534	2026-12-22T12:22:09Z	-	1503
1535	2026-12-22T13:13:52Z	-	115
1536	2026-12-22T13:41:52Z	-	-
1537	2026-12-22T13:43:20Z	-	-
1538	2026-12-22T14:04:35Z	-	-
1539	2026-12-22T14:07:14Z	-	-
1540	2026-12-22T14:07:17Z	-	-
1541	2026-12-22T14:42:30Z	-	1505
1542	2026-12-22T15:06:34Z	-	1513
1544	2026-12-22T15:20:51Z	-	1525
1546	2026-12-22T15:44:41Z	-	1540
1547	2026-12-22T15:57:02Z	-	1528
1548	2026-12-22T16:24:16Z	-	1542
DATES

# --- 18a. the replay: the shipped engine over the list above, one session a day at 08:00 UTC, each alarm recorded when it
# speaks. A day is named by the date that ended at that cut (UTC-8); the engine itself knows no calendar day.
dr_awk="$plugin_root/scripts/progress-data.awk"
dr_rows() { awk -F'\t' '{ print "Q" $1 "\t" $2 "\t" $3 "\t" ($4 == "-" ? "-" : "Q" $4) "\t" ($6 == "1" ? 1 : 0) "\t" ($5 == "" || $5 == "fix" ? 1 : 0) }' "$1"; }
dr_engine() { # dr_engine <awk file> <rows.tsv> <now ISO> <heard>
    perl -e 'alarm shift; exec @ARGV' "${dr_alarm:-20}" awk -F'\t' -f "$1" -v drift_only=1 -v f_drift="$2" -v now="$3" -v pile_days=10 -v family_max=5 -v spoke="$4" -v ask="${dr_ask:-}" "$2"
}
dr_due() { printf '%s\n' "$1" | awk -F'\t' '$2 == 1 { print $1 ": " $3 }'; }
dr_replay() { # dr_replay <awk file> <first ISO> <last ISO>
    dr_t=$(dr_epoch "$2"); dr_end=$(dr_epoch "$3"); dr_heard=""
    while [ "$dr_t" -le "$dr_end" ]; do
        dr_out=$(dr_engine "$1" "$tmp/dates.rows" "$(dr_iso "$dr_t")" "$dr_heard") || echo "$dr_t: the engine failed"
        dr_said=$(dr_due "$dr_out")
        if [ -n "$dr_said" ]; then
            printf '%s\n' "$dr_said" | sed "s/^/$(dr_iso $((dr_t - 86400)) | cut -c1-10) /"
            dr_heard=$(printf '%s\n' "$dr_out" | awk -F'\t' '$1 == "spoke" { print $3 }')
        fi
        dr_t=$((dr_t + 86400))
    done
}
dr_rows "$tmp/dates.tsv" > "$tmp/dates.rows"
cat > "$tmp/replay.want" <<'WANT'
2026-11-20 family: 9 fix cards made in 7 days go back to Q614 (limit 5)
2026-12-01 family: 5 fix cards made in 7 days go back to Q966 (limit 5)
2026-12-03 pile: 86 fix cards open, 35 closed in 7 days = 17 days of work (limit 10, from 10 open)
2026-12-07 pile: 112 fix cards open, 17 closed in 7 days = 46 days of work (limit 10, from 10 open)
WANT
dr_replay "$dr_awk" 2026-10-19T08:00:00Z 2026-12-21T08:00:00Z > "$tmp/replay.out" 2>&1
if diff "$tmp/replay.want" "$tmp/replay.out" > "$tmp/replay.diff" 2>&1; then
    report "replay: 64 days of a consumer repository give the four alarms and no other" 0
else
    report "replay: 64 days of a consumer repository give the four alarms and no other: $(cat "$tmp/replay.diff")" 1
fi
# dr_mutant <label> <sed expression> <a line its replay must (or, with a leading !, must not) hold> <first day> <last day>
dr_mutant() {
    sed "$2" "$dr_awk" > "$tmp/mutant.awk"
    cmp -s "$dr_awk" "$tmp/mutant.awk" && { report "mutant $1: the edit changed nothing" 1; return; }
    dr_replay "$tmp/mutant.awk" "$(dr_iso $(($(dr_epoch "${4}T08:00:00Z") + 86400)))" "$(dr_iso $(($(dr_epoch "${5}T08:00:00Z") + 86400)))" > "$tmp/mutant.out" 2>&1
    case "$3" in
        '!'*) if grep -q "^${3#!}" "$tmp/mutant.out"; then report "mutant $1: the replay still says ${3#!}" 1; else report "mutant $1: the replay loses ${3#!}" 0; fi ;;
        *) if grep -q "^$3" "$tmp/mutant.out"; then report "mutant $1: the replay also says $3" 0; else report "mutant $1: the replay does not say $3" 1; fi ;;
    esac
}
dr_mutant "one day is enough for the pile" 's/for (k = 4; k >= 0; k--)/for (k = 0; k >= 0; k--)/' "2026-11-13 pile" 2026-11-13 2026-11-13
dr_mutant "the pile speaks every day" 's/^\( *\)due = (s_shut > 0).*/\1due = 1/' "2026-12-04 pile" 2026-12-03 2026-12-04
dr_mutant "the pile never speaks again" 's/^\( *\)due = (s_shut > 0).*/\1due = 0/' "!2026-12-07 pile" 2026-12-03 2026-12-07
dr_mutant "the first card itself does not count" 's/^\( *\)c = d_id\[first_card(i)\]/\1if (!parent(i)) continue; c = d_id[first_card(i)]/' "!2026-12-01 family" 2026-12-01 2026-12-01
dr_mutant "only the card right above is followed" 's/^\( *\)c = d_id\[first_card(i)\]/\1c = d_id[parent(i) ? parent(i) : i]/' "!2026-12-01 family" 2026-12-01 2026-12-01
dr_mutant "a family speaks again after one day" 's/ep < 14 \* 86400/ep < 86400/' "2026-11-21 family" 2026-11-20 2026-11-21

# --- 18b. the rules on short lists. dr_row <number> <made, hours ago> <closed, hours ago or -> <found in or -> [kind] [door]
dr_now=2026-06-30T12:00:00Z; dr_nowe=$(dr_epoch "$dr_now")
dr_ago() { if [ "$1" = - ]; then printf -- -; else dr_iso $((dr_nowe - $1 * 3600)); fi; }
dr_row() { printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$(dr_ago "$2")" "$(dr_ago "$3")" "$4" "${5:-fix}" "${6:-0}"; }
dr_many() { # dr_many <first number> <how many> <made> <closed> <found in> [kind]
    dr_i=0
    dr_one=$(dr_row N "$3" "$4" "$5" "${6:-fix}")
    while [ "$dr_i" -lt "$2" ]; do printf '%s\n' "$(($1 + dr_i))${dr_one#N}"; dr_i=$((dr_i + 1)); done
}
dr_say() { # dr_say <list.tsv> <heard> -- what is due, by the shipped engine
    dr_rows "$1" > "$tmp/say.rows"
    dr_due "$(dr_engine "${dr_say_awk:-$dr_awk}" "$tmp/say.rows" "$dr_now" "$2")"
}
none12="pile: 12 fix cards open, none closed in 7 days (limit 10 days of work, from 10 open)"
dr_many 1 12 400 - - > "$tmp/l12.tsv"
dr_eq "pile: 12 open and none closed says none closed, not a number of days" "$(dr_say "$tmp/l12.tsv" "")" "$none12"
head -9 "$tmp/l12.tsv" > "$tmp/l9.tsv"
dr_eq "pile: 9 open is under the 10 that it needs" "$(dr_say "$tmp/l9.tsv" "")" ""
dr_many 1 12 95 - - > "$tmp/l12-4d.tsv"
dr_eq "pile: over the limit since 95 hours is four days, not five" "$(dr_say "$tmp/l12-4d.tsv" "")" ""
dr_many 1 12 97 - - > "$tmp/l12-5d.tsv"
dr_eq "pile: over the limit since 97 hours is the fifth day" "$(dr_say "$tmp/l12-5d.tsv" "")" "$none12"
{ dr_many 1 10 400 - -; dr_many 11 7 400 5 -; } > "$tmp/l10-7.tsv"
dr_eq "pile: 10 open and 7 closed is exactly 10 days, not more" "$(dr_say "$tmp/l10-7.tsv" "")" ""
dr_eq "pile: with nothing closed then and now, the same 12 cards do not speak again" "$(dr_say "$tmp/l12.tsv" "pile=12/0@$(dr_ago 48)")" ""
dr_eq "pile: with nothing closed then and now, twice the cards speak again" "$(dr_say "$tmp/l12.tsv" "pile=6/0@$(dr_ago 48)")" "$none12"
dr_eq "pile: some closed then and none now speaks again" "$(dr_say "$tmp/l12.tsv" "pile=12/1@$(dr_ago 48)")" "$none12"
one12="pile: 12 fix cards open, 1 closed in 7 days = 84 days of work (limit 10, from 10 open)"
{ dr_many 1 12 400 - -; dr_many 13 1 400 5 -; } > "$tmp/l12-1.tsv"
dr_eq "pile: none closed then and some now, twice the cards speak again" "$(dr_say "$tmp/l12-1.tsv" "pile=6/0@$(dr_ago 48)")" "$one12"
dr_eq "pile: none closed then and some now, under twice the cards is quiet" "$(dr_say "$tmp/l12-1.tsv" "pile=7/0@$(dr_ago 48)")" ""
dr_eq "pile: some closed then and now, twice the days of work speak again" "$(dr_say "$tmp/l12-1.tsv" "pile=12/2@$(dr_ago 48)")" "$one12"
dr_eq "pile: some closed then and now, the same days of work are quiet" "$(dr_say "$tmp/l12-1.tsv" "pile=12/1@$(dr_ago 48)")" ""
dr_eq "pile: heard at a time later than now does not count" "$(dr_say "$tmp/l12.tsv" "pile=12/0@$(dr_ago -48)")" "$none12"
dr_eq "pile: not below the limit since it spoke, quiet" "$(dr_say "$tmp/l12.tsv" "pile=12/0@$(dr_ago 240)")" ""
dr_many 1 12 160 - - > "$tmp/l12-new.tsv"
dr_eq "pile: below the limit after it spoke, it speaks again" "$(dr_say "$tmp/l12-new.tsv" "pile=12/0@$(dr_ago 240)")" "$none12"
dr_many 1 40 400 - - feature > "$tmp/l-feature.tsv"
dr_eq "kind: 40 open cards that are no fix cards are no pile" "$(dr_say "$tmp/l-feature.tsv" "")" ""

fam5="family: 5 fix cards made in 7 days go back to Q1 (limit 5)"
{ dr_row 1 900 - -; dr_many 11 5 20 - 1; } > "$tmp/fam5.tsv"
dr_eq "family: five new cards from an old first card speak and name it" "$(dr_say "$tmp/fam5.tsv" "")" "$fam5"
sed '$d' "$tmp/fam5.tsv" > "$tmp/fam4.tsv"
dr_eq "family: four are quiet" "$(dr_say "$tmp/fam4.tsv" "")" ""
{ dr_row 1 900 - -; dr_many 11 4 20 - 1; dr_row 15 169 - 1; } > "$tmp/fam-old.tsv"
dr_eq "family: a card made 169 hours ago is not of the last 7 days" "$(dr_say "$tmp/fam-old.tsv" "")" ""
dr_eq "family: heard 335 hours ago, quiet" "$(dr_say "$tmp/fam5.tsv" "Q1@$(dr_ago 335)")" ""
dr_eq "family: heard 14 days ago, it speaks again" "$(dr_say "$tmp/fam5.tsv" "Q1@$(dr_ago 336)")" "$fam5"
dr_eq "family: heard at a time later than now does not count" "$(dr_say "$tmp/fam5.tsv" "Q1@$(dr_ago -48)")" "$fam5"
dr_eq "family: another family was heard, this one speaks" "$(dr_say "$tmp/fam5.tsv" "Q2@$(dr_ago 24)")" "$fam5"
{ dr_row 1 900 - - feature; dr_many 11 4 20 - 1; dr_many 15 3 20 - 1 docs; } > "$tmp/fam-kinds.tsv"
dr_eq "family: cards of another kind are not counted as members" "$(dr_say "$tmp/fam-kinds.tsv" "")" ""
{ dr_row 1 30 - 2; dr_row 2 29 - 1; dr_many 11 2 20 - 1; dr_row 13 20 - 2; } > "$tmp/fam-ring.tsv"
dr_eq "family: a ring of found-in: ends, at its oldest card" "$(dr_say "$tmp/fam-ring.tsv" "")" "$fam5"
dr_eq "family: in a ring there is no card left to ask for" "$(dr_ask=1; dr_engine "$dr_awk" "$tmp/say.rows" "$dr_now" "" || echo hung)" ""
{ dr_row 1 30 - 1; dr_many 11 4 20 - 1; } > "$tmp/fam-self.tsv"
dr_eq "family: a card that names itself ends the chain" "$(dr_say "$tmp/fam-self.tsv" "")" "$fam5"

# The rows above that want silence are silent for a reason: with that one rule changed, the same list speaks.
dr_loud() { # dr_loud <the rule, changed> <sed expression> <list.tsv> <heard> <what it then says, a glob>
    sed "$2" "$dr_awk" > "$tmp/loud.awk"
    cmp -s "$dr_awk" "$tmp/loud.awk" && { report "mutant $1: the edit changed nothing" 1; return; }
    out=$(dr_say_awk="$tmp/loud.awk"; dr_say "$3" "$4")
    # shellcheck disable=SC2254 # the expected text is a glob
    case "$out" in $5) report "mutant $1: the quiet list speaks" 0 ;; *) report "mutant $1: the quiet list speaks (want [$5], got [$out])" 1 ;; esac
}
dr_loud "no least number of open cards" 's/p_open >= 10 \&\&/1 \&\&/' "$tmp/l9.tsv" "" "pile: 9 fix*"
dr_loud "four days are enough" 's/for (k = 4; k >= 0/for (k = 3; k >= 0/' "$tmp/l12-4d.tsv" "" "pile: 12 fix*"
dr_loud "exactly the limit is over it" 's/p_open \* 7 > pile_days/p_open * 7 >= pile_days/' "$tmp/l10-7.tsv" "" "pile: 10 fix*"
dr_loud "nothing closed is always double" 's/due = (s_shut > 0) ?/due = 1 ?/' "$tmp/l12.tsv" "pile=12/0@$(dr_ago 48)" "pile: 12 fix*"
dr_loud "some closed after none is always double" 's/ : (open >= 2 \* s_open)/ : (shut || open >= 2 * s_open)/' "$tmp/l12-1.tsv" "pile=7/0@$(dr_ago 48)" "pile: 12 fix*"
dr_loud "some closed then and now is always double" 's/(open \* s_shut >= 2 \* s_open \* shut)/1/' "$tmp/l12-1.tsv" "pile=12/1@$(dr_ago 48)" "pile: 12 fix*"
dr_loud "every kind is counted in the pile" 's/if (!d_fix\[i\] ||/if (/' "$tmp/l-feature.tsv" "" "pile: 40 fix*"
dr_loud "every kind is counted in the family" 's/return d_fix\[i\] \&\&/return/' "$tmp/fam-kinds.tsv" "" "family: 7 fix*"
dr_loud "four make a family" 's/>= family_max) {/>= family_max - 1) {/' "$tmp/fam4.tsv" "" "family: 4 fix*"
dr_loud "eight days are new" 's/now_ep - 7 \* 86400 }/now_ep - 8 * 86400 }/' "$tmp/fam-old.tsv" "" "family: 5 fix*"
dr_loud "a family is heard for 13 days" 's/ep < 14 \* 86400/ep < 13 * 86400/' "$tmp/fam5.tsv" "Q1@$(dr_ago 335)" "family: 5 fix*"
dr_eq "mutant the days below the limit are not looked at: the pile that came back is silent" \
    "$(sed 's/if (!pile_over(t)) due = 1/;/' "$dr_awk" > "$tmp/loud.awk"; dr_say_awk="$tmp/loud.awk"; dr_say "$tmp/l12-new.tsv" "pile=12/0@$(dr_ago 240)")" ""
dr_eq "mutant no guard against a ring: the engine does not come back within a second" \
    "$(sed 's/ \&\& !(i in seen)//' "$dr_awk" > "$tmp/loud.awk"; dr_alarm=1; dr_say_awk="$tmp/loud.awk"; dr_say "$tmp/fam-ring.tsv" "" 2>/dev/null)" ""

# --- 18c. the command: what a session reads, claims and records.
dr_clone drc
dr_json "$tmp/dates.tsv" "$tmp/dates.json"; dr_list="$tmp/dates.json"
both="due: drift -- pile: 86 fix cards open, 35 closed in 7 days = 17 days of work (limit 10, from 10 open); family: 9 fix cards made in 7 days go back to Q966 (limit 5)"
: > "$tmp/dr-gh.log"
dr_eq "all: on 13 November, when 23 cards were filed at once, nothing is printed" \
    "$(dr drcA all --now 2026-11-14T08:00:00Z)" ""
dr_eq "all: 493 fix cards are read in 5 calls" "$(grep -c '^api repos/o/r/issues?state=all&per_page=100&labels=kind%3Afix&page=[1-5] ' "$tmp/dr-gh.log")/$(grep -c . "$tmp/dr-gh.log")" 5/5
dr_eq "all: one due line holds both alarms, their numbers and their limits" "$(dr drcA all --now 2026-12-04T08:00:00Z)" "$both"
t0=2026-12-04T08:00:00Z
dr_lock() { git ls-remote "$tmp/$1.git" 'refs/maxine-agents/cadence-lock/drift-*' | grep -c .; }
outA=$(dr drcA claim drift --now "$t0"); rcA=$?
outB=$(dr drcB claim drift --now "$t0"); rcB=$?
dr_eq "two sessions, both claim: the first owns the alarm, the second does not" "$rcA/$rcB" 0/10
dr_eq "the claim prints the alarms that it saw under the lock" "${outA#*
}" "$both"
check_contains "two sessions: the refused claim names the holder" "sess-drcA" "$outB"
dr drcA record drift --now 2026-12-04T11:00:00Z >/dev/null; rc=$?
check_rc "record drift exits 0" 0 "$rc"
outB=$(dr drcB claim drift --now 2026-12-04T11:01:00Z); rcB=$?
check_rc "two sessions, the second claims after the first recorded: refused too" 10 "$rcB"
check_contains "the late claim says that the alarm was recorded" "another session has recorded it" "$outB"
dr_eq "the late claim leaves no lock behind" "$(dr_lock drc)" 0
dr_eq "recorded: the other clone is quiet the next day" "$(dr drcB all --now 2026-12-05T08:00:00Z)" ""
dr_eq "doubled: the pile speaks again on 7 December, the family does not" "$(dr drcB all --now 2026-12-08T08:00:00Z)" \
    "due: drift -- pile: 112 fix cards open, 17 closed in 7 days = 46 days of work (limit 10, from 10 open)"
outB=$(dr drcB claim drift --now 2026-12-08T08:00:00Z); rcB=$?
outA=$(dr drcA claim drift --now 2026-12-08T08:00:00Z); rcA=$?
dr_eq "two sessions, the other order: now the second clone owns the alarm" "$rcB/$rcA" 0/10
dr drcB record drift --now 2026-12-08T08:00:00Z >/dev/null
dr_eq "recorded by the second clone: the first is quiet" "$(dr drcA all --now 2026-12-08T09:00:00Z)" ""

# dr_mutplug <dir> <script> <sed expression> -- a copy of the plugin with one script changed
dr_mutplug() {
    mkdir -p "$tmp/$1"; cp -R "$plugin_root/scripts" "$tmp/$1/scripts"; ln -s "$plugin_root/lib" "$tmp/$1/lib"
    sed "$3" "$plugin_root/scripts/$2" > "$tmp/$1/scripts/$2"
    cmp -s "$plugin_root/scripts/$2" "$tmp/$1/scripts/$2" && report "mutant $1: the edit changed nothing" 1
}
dr_mutplug m-late cadence-due.sh 's/said=\$(_cd_drift_check "\$rows"); rc=\$?/said=$(_cd_drift_check "$rows"); rc=0/'
dr_script="$tmp/m-late/scripts/cadence-due.sh"
dr drcA claim drift --now 2026-12-08T09:01:00Z >/dev/null; rc=$?
check_rc "mutant no second look under the lock: the late claim owns a recorded alarm" 0 "$rc"
dr_script="$cadence"

# An alarm that comes up between the claim and the record was not acted on, so it still speaks.
{ dr_row 1 900 - -; dr_many 11 5 20 - 1; dr_row 30 900 - -; dr_many 31 4 10 - 30; dr_row 35 1 - 30; } > "$tmp/late.tsv"
dr_json "$tmp/late.tsv" "$tmp/late.json"; dr_list="$tmp/late.json"
late="due: drift -- family: 5 fix cards made in 7 days go back to Q30 (limit 5)"
dr_clone dre
dr dreA claim drift --now "$(dr_ago 2)" >/dev/null
dr dreA record drift --now "$dr_now" >/dev/null
dr_eq "an alarm that came up during the work still speaks after the record" "$(dr dreA all --now "$dr_now")" "$late"

# What is heard is what was said: an alarm that comes up between `all` and the claim is told by the claim.
dr_clone drf
dr_eq "before the claim, all names the first family alone" "$(dr drfA all --now "$(dr_ago 2)")" "due: drift -- $fam5"
out=$(dr drfA claim drift --now "$dr_now")
check_contains "an alarm that came up between all and the claim is told by the claim" "go back to Q30 (limit 5)" "$out"
check_contains "and so is the first one" "go back to Q1 (limit 5)" "$out"
dr drfA record drift --now "$dr_now" >/dev/null
dr_eq "both were told, so both are heard" "$(dr drfB all --now "$dr_now")" ""

# The record takes its value from the lock of this session and from nowhere else.
dr_marker() { git ls-remote "$tmp/$1.git" refs/maxine-agents/cadence/drift | grep -c .; }
dr_clone drs
dr drsA record drift --now "$dr_now" >/dev/null; rc=$?
dr_eq "a record without a claim is refused and writes nothing" "$rc/$(dr_marker drs)" 1/0
dr drsA claim drift --now "$(dr_ago 5)" >/dev/null
dr drsB claim drift --now "$dr_now" >/dev/null; rc=$?
check_rc "a lock five hours old is stolen" 0 "$rc"
dr drsA record drift --now "$dr_now" >/dev/null; rc=$?
dr_eq "the session whose lock was stolen cannot record" "$rc/$(dr_marker drs)" 1/0
dr_mutplug m-any cadence-due.sh 's/"\$(_cd_ident) ts="\*" spoke="/*" spoke="/'
dr_script="$tmp/m-any/scripts/cadence-due.sh"
dr drsA record drift --now "$dr_now" >/dev/null; rc=$?
dr_eq "mutant any lock will do: the session whose lock was stolen records" "$rc/$(dr_marker drs)" 0/1
dr_script="$cadence"

# Without the git remote: a clone that only read the marker knows what was heard, and an alarm that no lock can keep is
# not handed out, since it could not be recorded.
dr_clone drh
dr drhA claim drift --now "$dr_now" >/dev/null; dr drhA record drift --now "$dr_now" >/dev/null
dr_eq "recorded by the other clone: quiet" "$(dr drhB all --now "$dr_now")" ""
mv "$tmp/drh.git" "$tmp/drh.gone"
dr_eq "the remote is gone: the clone that only read the marker is still quiet" "$(dr drhB all --now "$dr_now")" ""
dr_clone dro
mv "$tmp/dro.git" "$tmp/dro.gone"
out=$(dr droA claim drift --now "$dr_now"); rc=$?
check_rc "the remote is gone: the claim of a new alarm answers 3" 3 "$rc"
check_contains "the remote is gone: the claim says why" "drift: not known -- the lock could not keep" "$out"
dr droA record drift --now "$dr_now" >/dev/null; rc=$?
check_rc "the remote is gone: nothing is recorded" 1 "$rc"
# the remote is away for the two calls that take the lock and then back: the lock that is there is another session's
dr_clone drp
mkdir -p "$tmp/drbin-flaky"
printf '#!/bin/bash\ncase "$*" in push*cadence-lock*|ls-remote*cadence-lock*) for f in "%s/away1" "%s/away2"; do rm "$f" 2>/dev/null && exit 1; done ;; esac\nexec "%s" "$@"\n' \
    "$tmp" "$tmp" "$(command -v git)" > "$tmp/drbin-flaky/git"; chmod +x "$tmp/drbin-flaky/git"
dr drpB claim drift --now "$dr_now" >/dev/null
held=$(git ls-remote "$tmp/drp.git" 'refs/maxine-agents/cadence-lock/*')
: > "$tmp/away1"; : > "$tmp/away2"
dr_env="PATH=$tmp/drbin-flaky:$tmp/drbin:$PATH"; dr drpA claim drift --now "$dr_now" >/dev/null; rc=$?; dr_env=""
dr_eq "a claim that never got the lock leaves the lock of another session alone" "$rc $([ -e "$tmp/away2" ] || echo away) $(git ls-remote "$tmp/drp.git" 'refs/maxine-agents/cadence-lock/*')" "3 away $held"

# The third answer: a tracker that was not read is neither an alarm nor quiet, and never a number.
dr_clone drg
{ cat "$tmp/fam5.tsv"; dr_many 101 99 400 - -; dr_many 201 20 400 30 -; } > "$tmp/two.tsv"
dr_json "$tmp/two.tsv" "$tmp/two.json"; dr_list="$tmp/two.json"
two="due: drift -- pile: 105 fix cards open, 20 closed in 7 days = 37 days of work (limit 10, from 10 open); $fam5"
dr_unknown() { # dr_unknown <label> <settings> <what the line must hold>
    dr_env="$2"; out=$(dr drgA all --now "$dr_now"); dr_env=""
    case "$out" in
        *[0-9]" fix cards"*|*"no card on"*) report "not known, $1: a number is printed: $out" 1 ;;
        "drift: not known -- "*"$3"*) report "not known, $1: all says so and why" 0 ;;
        *) report "not known, $1: want 'drift: not known' and '$3', got [$out]" 1 ;;
    esac
}
dr_unknown "the second page fails" "FAKE_GH_FAILPAGE=2" "HTTP 502: Bad Gateway"
dr_unknown "a page is cut short" "FAKE_GH_TRUNCATE=1" "incomplete REST page 1"
dr_unknown "the answer is no list" "FAKE_GH_BADHEADER=1" "unexpected REST page header"
dr_unknown "the read takes too long" "FAKE_GH_SLEEP=2 ISSUES_TIMEOUT=1" "timed out after 1s"
dr_unknown "the cards are files" "KANBAN_SOURCE=files" "kanban.source is files"
mkdir -p "$tmp/drbin-rate"
printf '#!/bin/bash\necho "gh: API rate limit exceeded for user ID 1. (HTTP 403)" >&2\nexit 1\n' > "$tmp/drbin-rate/gh"; chmod +x "$tmp/drbin-rate/gh"
dr_unknown "a rate limit" "PATH=$tmp/drbin-rate:$PATH" "API rate limit exceeded"
if [ -x /usr/bin/gh ] || [ -x /bin/gh ]; then echo "skip - gh is a system command here; the row without gh needs a PATH that has none"
else dr_unknown "gh is not installed" "PATH=/usr/bin:/bin:/usr/sbin:/sbin" "gh is not installed"; fi
sed 's/"created_at":"[^"]*"/"created_at":null/' "$tmp/two.json" > "$tmp/nodate.json"
dr_unknown "no card has a date" "FAKE_GH_JSON=$tmp/nodate.json" "a date that cannot be read"
{ cat "$tmp/two.tsv"; printf '77\tyesterday\t-\t-\n'; } > "$tmp/baddate.tsv"; dr_json "$tmp/baddate.tsv" "$tmp/baddate.json"
dr_unknown "one card has no readable date of making" "FAKE_GH_JSON=$tmp/baddate.json" "Q77"
{ cat "$tmp/two.tsv"; printf '78\t%s\tyesterday\t-\n' "$(dr_ago 400)"; } > "$tmp/badshut.tsv"; dr_json "$tmp/badshut.tsv" "$tmp/badshut.json"
dr_unknown "one card has no readable date of closing" "FAKE_GH_JSON=$tmp/badshut.json" "Q78"
dr_script="$plugin_root/scripts/progress-data.sh"; dr_env="PROGRESS_NOW=$dr_now"
dr_eq "a backslash in the heard value is dropped, not read as an escape" \
    "$(dr drgA --drift "Q7\\042@$(dr_ago 24)" | sed -n 's/^spoke.* \(Q7[^ ]*\).*/\1/p')" "Q7042@$(dr_ago 24)"
dr_script="$cadence"
dr_env="FAKE_GH_FAILPAGE=2"
dr drgA check drift --now "$dr_now" >/dev/null; rc=$?
check_rc "not known: check answers 3, not 0 or 1" 3 "$rc"
out=$(dr drgA claim drift --now "$dr_now"); rc=$?
dr_eq "not known at the claim: it answers 3 and leaves no lock behind" "$rc/$(dr_lock drg)" 3/0
check_contains "not known at the claim: it says so" "drift: not known -- " "$out"
dr drgA record drift --now "$dr_now" >/dev/null; rc=$?
check_rc "not known at the record: nothing is recorded" 1 "$rc"
dr_env=""
dr_eq "not known at the record: the alarm still speaks" "$(dr drgA all --now "$dr_now")" "$two"
dr_mutplug m-zero progress-data.sh 's/|| { drift_why=$(_pd_why); return; }/|| true/'
dr_script="$tmp/m-zero/scripts/cadence-due.sh"; dr_env="FAKE_GH_FAILPAGE=1"
dr_eq "mutant a failed read counts as read: all is silent" "$(dr drgA all --now "$dr_now")" ""
dr_script="$cadence"; dr_env=""

# The mode and the two limits.
dr_env="MAXINE_AGENTS_CADENCE_DRIFT_MODE=nudge"
dr_eq "mode nudge: all prints a nudge line" "$(dr drgA all --now "$dr_now")" "nudge${two#due}"
dr drgA check drift --now "$dr_now" >/dev/null; rc=$?
check_rc "mode nudge: check is not due" 1 "$rc"
: > "$tmp/dr-gh.log"
dr_env="MAXINE_AGENTS_CADENCE_DRIFT_MODE=off"
dr_eq "mode off: all prints nothing" "$(dr drgA all --now "$dr_now")" ""
dr_eq "mode off: the tracker is not asked" "$(grep -c . "$tmp/dr-gh.log")" 0
dr_env="MAXINE_AGENTS_CADENCE_DRIFT_PILEDAYS=37"
dr_eq "pileDays 37: 36.75 days of work are under it, the family speaks alone" "$(dr drgA all --now "$dr_now")" "due: drift -- family${two#*; family}"
dr_env="MAXINE_AGENTS_CADENCE_DRIFT_FAMILY=6"
dr_eq "family 6: five cards are under it, the pile speaks alone" "$(dr drgA all --now "$dr_now")" "${two%; family*}"
dr_env="MAXINE_AGENTS_CADENCE_DRIFT_FAMILY=0 MAXINE_AGENTS_CADENCE_DRIFT_PILEDAYS=0"
dr_eq "both limits 0: neither speaks" "$(dr drgA all --now "$dr_now")" ""
dr_env=""

# Until the cards carry found-in: labels the family alarm has nothing to count, and says that.
nolabel="drift: family nothing to count: no fix card carries a found-in: label (limit 5)"
dr_json "$tmp/l12.tsv" "$tmp/l12.json"; dr_list="$tmp/l12.json"
dr_eq "no found-in: label: the pile speaks and the family says it has nothing to count" "$(dr drgA all --now "$dr_now")" "due: drift -- $none12
$nolabel"
dr_json "$tmp/l9.tsv" "$tmp/l9.json"; dr_list="$tmp/l9.json"
dr_eq "no found-in: label and no pile: the family still says so" "$(dr drgA all --now "$dr_now")" "$nolabel"

# A chain runs through cards of another kind; those are asked for one by one, and one that is not there ends it.
{ dr_row 1 900 - -; dr_row 2 800 700 1 feature; dr_many 11 2 20 - 2; dr_many 13 3 20 - 1; } > "$tmp/via.tsv"
dr_json "$tmp/via.tsv" "$tmp/via.json"; dr_list="$tmp/via.json"
: > "$tmp/dr-gh.log"
dr_eq "chain: it is followed through a card of another kind" "$(dr drgA all --now "$dr_now")" "due: drift -- $fam5"
dr_eq "chain: that card costs one more call" "$(grep -c 'labels=id%3AQ2&' "$tmp/dr-gh.log")/$(grep -c . "$tmp/dr-gh.log")" 1/2
dr_mutplug m-via progress-data.sh 's/^    while _pd_drift_awk -v ask=1/    while false \&\& _pd_drift_awk -v ask=1/'
dr_script="$tmp/m-via/scripts/cadence-due.sh"
dr_eq "mutant only fix cards are read: the chain breaks and all is silent" "$(dr drgA all --now "$dr_now")" ""
dr_script="$cadence"
mkdir -p "$tmp/drbin-noid"
printf '#!/bin/bash\ncase "$*" in *labels=id*) echo "gh: HTTP 502: Bad Gateway" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' "$tmp/drbin/gh" > "$tmp/drbin-noid/gh"; chmod +x "$tmp/drbin-noid/gh"
dr_env="PATH=$tmp/drbin-noid:$PATH"
noid="drift: family not known: gh: HTTP 502: Bad Gateway"
dr_clone drv
out=$(dr drvA check drift --now "$dr_now"); rc=$?
dr_eq "chain not read and nothing due: the check answers 3 and says so" "$rc $out" "3 $noid"
out=$(dr drvA claim drift --now "$dr_now"); rc=$?
dr_eq "chain not read and nothing due: the claim says that, not that it was recorded, and leaves no lock" "$rc/$(dr_lock drv) $out" "3/0 $noid"
dr_many 41 12 400 - - >> "$tmp/via.tsv"; dr_json "$tmp/via.tsv" "$tmp/via.json"
dr drvA claim drift --now "$(dr_ago 1)" >/dev/null
dr_env=""
dr drvA record drift --now "$dr_now" >/dev/null
dr_eq "chain not read at the claim but at the record: the family was not told, so it speaks" "$(dr drvA all --now "$dr_now")" "due: drift -- $fam5"
dr_env="PATH=$tmp/drbin-noid:$PATH"
dr_eq "chain: a card that cannot be read leaves the family not known, and the pile speaks" "$(dr drgA all --now "$dr_now")" \
    "due: drift -- pile: 18 fix cards open, none closed in 7 days (limit 10 days of work, from 10 open)
$noid"
dr_env=""
dr_many 11 6 20 - none > "$tmp/nocard.tsv"; dr_json "$tmp/nocard.tsv" "$tmp/nocard.json"; dr_list="$tmp/nocard.json"
: > "$tmp/dr-gh.log"
dr_eq "chain: six cards that name no card of the tracker are no family" "$(dr drgA all --now "$dr_now")" ""
dr_eq "chain: the name is asked for once" "$(grep -c 'labels=id%3Anone&' "$tmp/dr-gh.log")" 1
# dr_text <file> <what it must say> <label> -- the act for drift stands where a session reads it
dr_text() { if tr '\n' ' ' < "$plugin_root/$1" | tr -s ' ' | grep -qF -- "$2"; then report "$3" 0; else report "$3 (not in $1: $2)" 1; fi; }
dr_text commands/orchestrate.md '`drift` has no command: do the act' "the loaded step says that drift has no command and where its act stands"
dr_text docs/orchestrate/pull-and-cadence.md 'the lines that `claim` prints' "the step acts on what the claim prints"
dr_text docs/orchestrate/pull-and-cadence.md 'before `cadence.lockStaleMinutes` is over' "a long pile run records before its lock can be stolen"
dr_text README.md 'under 5 done cards it prints the header, the drift of the fix cards and the card ids' "the progress row says what is printed under 5 done cards"
grep -Eq 'paginate|graphql|^issue |^pr ' "$tmp/dr-gh.log" && report "drift reads REST pages only" 1 || report "drift reads REST pages only" 0

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-cadence-due: ok (all checks passed)"
    exit 0
fi
echo "check-cadence-due: $fail check(s) failed" >&2
exit 1
