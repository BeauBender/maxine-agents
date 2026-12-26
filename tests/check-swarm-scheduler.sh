#!/bin/bash
# tests/check-swarm-scheduler.sh -- selftest for
# plugins/maxine-agents/scripts/swarm-scheduler.sh (AI-team S2): the
# deterministic spawn/throttle decision + the DAG lint.
#
#   - fill: ready cards spawn in ready order up to the cap; an undeclared
#     card is skipped with "# undeclared"; a candidate conflicting with an
#     ALREADY-PICKED candidate is skipped ("# conflict"); the audit line
#     reports cap/active/throttle/load/picked.
#   - an ACTIVE lane's stored touch-set blocks a conflicting candidate.
#   - at-cap: budget <= 0 -> "# hold: at-cap".
#   - the budget subtracts the live subagents in the spawn ledger (reviewers
#     too), not only the active lanes; a stale ledger entry does not count.
#   - throttle: a transcript with live backpressure drops the cap to
#     swarm.throttledMaxAgents (audit throttle=1).
#   - always exit 0 for `next`.
#   - next --only: the scope drops ready cards before the conflict and budget
#     steps; unscoped output is byte-identical; a failed epic read keeps the
#     listed ids under one "# scope:" line.
#   - lint: acyclic backlog reports so; a depends_on cycle exits 1 naming
#     it; a dangling dep warns without faking a cycle.
#   - lint's refs arm (AR-16/LOOP62): the same DAG check over card refs on
#     a dedicated tracker remote (fake-gh tripwire).
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
sched="$plugin_root/scripts/swarm-scheduler.sh"
lane="$plugin_root/scripts/swarm-lane.sh"
kanban="$plugin_root/scripts/kanban.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-swarm-sched-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

# A `gh` stub first on PATH for the whole file. It logs its argv and fails, so a `next`/`lint`
# that resolved the enclosing repository's Issues backlog (instead of the fixture's) is caught by the
# final rows instead of walking the live backlog. A case that wants a fake gh prefixes its own.
# The stub and the wrapper below get their paths from exported variables, never spliced into the
# script text, so a scratch or checkout path holding `$`, a quote or a backtick cannot alter them.
stub_bin="$tmp/gh-stub-bin"; stub_log="$tmp/gh-stub.log"
mkdir -p "$stub_bin" && : > "$stub_log"
export GH_STUB_LOG="$stub_log"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$GH_STUB_LOG"' 'exit 1' > "$stub_bin/gh"
chmod +x "$stub_bin/gh"
export PATH="$stub_bin:$PATH"

# Every `next` the file runs goes through this wrapper, which keeps its stdout in $next_log (rc kept):
# the last rows assert every card id named there is a fixture id.
next_log="$tmp/next-out.log"; : > "$next_log"
real_sched="$sched"
export SWARM_REAL_SCHED="$real_sched" SWARM_NEXT_LOG="$next_log"
sched="$tmp/sched-wrap.sh"
printf '%s\n' '#!/bin/bash' \
    'if [ "${1:-}" = next ]; then "$SWARM_REAL_SCHED" "$@" | tee -a "$SWARM_NEXT_LOG"; exit "${PIPESTATUS[0]}"; fi' \
    'exec "$SWARM_REAL_SCHED" "$@"' > "$sched"
chmod +x "$sched"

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

mkcard() { # mkcard <id> <touch-line...>  ("" = no touch section)
    local id="$1"; shift
    {
        echo '---'
        echo "id: $id"
        echo "epic: test"
        echo "depends_on: []"
        echo 'gate: ""'
        echo "requires: []"
        echo '---'
        echo "# $id -- fixture"
        if [ "$#" -gt 0 ] && [ -n "$1" ]; then
            echo
            echo "## Exact files to touch"
            local t
            for t in "$@"; do echo "- $t"; done
        fi
        echo
        echo "## Acceptance criteria"
        echo "- [ ] x"
    } > "$work/kanban/backlog/$id-x.md"
}

# =============================================================================
# Fixture: files backend + origin (ready materializes from origin/main).
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Sched Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/kanban/backlog"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
mkcard FIX1 "src/a.sh"
mkcard FIX2 "src/b.sh"
mkcard FIX3 "src/a.sh"
mkcard FIX4 ""
git -C "$work" add -A
git -C "$work" commit -q -m cards
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

run_next() { (cd "$work" && "$sched" next 2>/dev/null); }

# =============================================================================
# 1. Fill: order, candidate-vs-candidate conflict, undeclared skip, audit.
# =============================================================================
out=$(run_next); rc=$?
check_rc "next exits 0" 0 "$rc"
check_contains "spawns the first disjoint candidates" "spawn FIX1" "$out"
check_contains "second disjoint candidate spawns too" "spawn FIX2" "$out"
check_contains "candidate-vs-candidate conflict skipped" "# conflict: FIX3 FIX1" "$out"
check_contains "undeclared candidate skipped with pointer" "# undeclared: FIX4" "$out"
check_contains "audit line reports the decision" "# cap=3 active=0 throttle=0 load=ok picked=2 live=0" "$out"
first=$(printf '%s\n' "$out" | grep '^spawn' | head -1)
[ "$first" = "spawn FIX1" ] && report "ready order (rarest-first passthrough) preserved" 0 \
    || report "expected FIX1 first (got: $first)" 1

# =============================================================================
# 2. An ACTIVE lane's touch-set blocks a conflicting candidate.
# =============================================================================
(cd "$work" && "$lane" set BUSY1 state=implementing touches=src/b.sh) >/dev/null
out=$(run_next)
check_contains "active-lane conflict skipped" "# conflict: FIX2 BUSY1" "$out"
check_contains "disjoint candidate still spawns" "spawn FIX1" "$out"
check_contains "audit counts the active lane" "active=1" "$out"
(cd "$work" && "$lane" clear BUSY1) >/dev/null

# LOOP234: the touches/card readers run in the C locale. Under a UTF-8 locale GNU sed
# does not match an invalid byte, so one \377 in an active lane's progress used to lose
# its touches/card and break the conflict readback.
utf=""
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if [ "$(LC_ALL=$l locale charmap 2>/dev/null)" = "UTF-8" ]; then utf="$l"; break; fi
done
if [ -n "$utf" ]; then
    pv=$(printf 'p\377X'); pv="${pv%X}"
    (cd "$work" && "$lane" set BUSYU state=implementing touches=src/b.sh "progress=$pv") >/dev/null
    out=$(cd "$work" && LC_ALL="$utf" "$sched" next 2>/dev/null)
    check_contains "LOOP234: invalid byte in progress ($utf): disjoint FIX1 still spawns" "spawn FIX1" "$out"
    printf '%s\n' "$out" | grep -qx '# conflict: FIX2 BUSYU' \
        && report "LOOP234: invalid byte in progress ($utf): conflict names the card exactly" 0 \
        || report "LOOP234: invalid byte in progress ($utf): exact conflict line missing" 1
    (cd "$work" && "$lane" clear BUSYU) >/dev/null
else
    echo "note - no UTF-8 locale on this host; skipping the LOOP234 scheduler invalid-byte row"
fi

# LOOP226: an active lane with NO declared touches (no "touches" key in the
# ledger line) is undeclared: it conflicts with everything (fail closed), so
# no ready card is spawned in parallel with it.
(cd "$work" && "$lane" set BUSY1E state=implementing) >/dev/null
out=$(run_next)
check_contains "LOOP226: empty-touches active lane blocks FIX1" "# conflict: FIX1 BUSY1E" "$out"
check_contains "LOOP226: empty-touches active lane blocks FIX2" "# conflict: FIX2 BUSY1E" "$out"
check_not_contains "LOOP226: nothing spawns beside an empty-touches lane" "spawn FIX" "$out"
check_contains "LOOP226: audit counts the empty-touches lane" "active=1" "$out"
(cd "$work" && "$lane" clear BUSY1E) >/dev/null

# LOOP233: an active lane whose stored touches carry an escaped quote fails closed
# (undeclared => conflicts with everything), never a truncated, too-narrow set.
(cd "$work" && "$lane" set BUSYQ state=implementing 'touches=a"b.md,src/b.sh') >/dev/null
out=$(run_next)
check_contains "LOOP233: escaped-quote active lane blocks FIX2" "# conflict: FIX2 BUSYQ" "$out"
check_not_contains "LOOP233: nothing spawns beside an escaped-quote lane" "spawn FIX" "$out"
(cd "$work" && "$lane" clear BUSYQ) >/dev/null

# LOOP227: an active lane whose touches are ALL swarm.overlapExempt entries is
# undeclared too (overlap skips exempt entries, so it would read as disjoint).
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"],"swarm":{"overlapExempt":["CHANGELOG.md"]}}' > "$work/.claude/maxine-agents.json"
(cd "$work" && "$lane" set BUSY1X state=implementing touches=CHANGELOG.md) >/dev/null
out=$(run_next)
check_contains "LOOP227: exempt-only active lane blocks FIX1" "# conflict: FIX1 BUSY1X" "$out"
check_not_contains "LOOP227: nothing spawns beside an exempt-only lane" "spawn FIX" "$out"
(cd "$work" && "$lane" clear BUSY1X) >/dev/null
# ...but exempt + one real entry still behaves as before: a disjoint candidate is admitted.
(cd "$work" && "$lane" set BUSY1Y state=implementing touches=CHANGELOG.md,src/b.sh) >/dev/null
out=$(run_next)
check_contains "LOOP227: exempt+real lane still blocks its overlap" "# conflict: FIX2 BUSY1Y" "$out"
check_contains "LOOP227: exempt+real lane admits a disjoint candidate" "spawn FIX1" "$out"
(cd "$work" && "$lane" clear BUSY1Y) >/dev/null
# ...and the same from the candidate side: an exempt-only CANDIDATE runs only
# alone -- never beside an active lane, never beside another pick this tick.
# FIX0 sorts first in ready order, so it is picked and must block the rest
# (the pick-side check); the active-lane rows below cover the candidate side.
mkcard FIX0 "CHANGELOG.md"
git -C "$work" add kanban/backlog/FIX0-x.md
git -C "$work" commit -q -m fix0
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main
out=$(run_next)
check_contains "LOOP227: an exempt-only candidate sorted first is picked" "spawn FIX0" "$out"
spawns=$(printf '%s\n' "$out" | grep -c '^spawn ')
check_rc "LOOP227: a picked exempt-only candidate runs alone (spawn count)" 1 "$spawns"
check_contains "LOOP227: a picked exempt-only candidate blocks later candidates" "# conflict: FIX1 FIX0" "$out"
(cd "$work" && "$lane" set BUSY1Z state=implementing touches=zzz/none) >/dev/null
out=$(cd "$work" && MAXINE_AGENTS_SWARM_MAXAGENTS=9 "$sched" next 2>/dev/null)   # budget reaches FIX0
check_contains "LOOP227: exempt-only candidate blocked beside an active lane" "# conflict: FIX0 BUSY1Z" "$out"
check_not_contains "LOOP227: exempt-only candidate never spawns beside an active lane" "spawn FIX0" "$out"
(cd "$work" && "$lane" clear BUSY1Z) >/dev/null
git -C "$work" rm -q kanban/backlog/FIX0-x.md
git -C "$work" commit -q -m unfix0
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main
# The other order: an exempt-only candidate (FIX5 sorts after FIX1/FIX2) that
# reaches the pick loop after a real pick conflicts with it (candidate side).
mkcard FIX5 "CHANGELOG.md"
git -C "$work" add kanban/backlog/FIX5-x.md
git -C "$work" commit -q -m fix5
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main
out=$(run_next)
check_contains "LOOP227: exempt-only candidate conflicts with an earlier pick" "# conflict: FIX5 FIX1" "$out"
check_not_contains "LOOP227: exempt-only candidate never spawns beside a pick" "spawn FIX5" "$out"
git -C "$work" rm -q kanban/backlog/FIX5-x.md
git -C "$work" commit -q -m unfix5
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"

# =============================================================================
# 3. At-cap hold.
# =============================================================================
(cd "$work" && "$lane" set BUSY2 state=implementing touches=zzz/none) >/dev/null
out=$(cd "$work" && MAXINE_AGENTS_SWARM_MAXAGENTS=1 "$sched" next 2>/dev/null)
check_contains "at cap: hold" "# hold: at-cap" "$out"
check_not_contains "at cap: nothing spawns" "spawn FIX" "$out"
(cd "$work" && "$lane" clear BUSY2) >/dev/null

# =============================================================================
# 3b. The cap counts every live subagent in the spawn ledger, not only lanes.
# =============================================================================
ledger="$work/.git/maxine-agents/agents"
mkdir -p "$ledger"
l_now=$(date +%s)
printf '{"agent":"rv1","type":"review","state":"running","spawn_ts":%s,"beat_ts":%s}\n' "$l_now" "$l_now" > "$ledger/rv1.json"
out=$(run_next)
check_contains "1 live reviewer, cap 3, no lanes: budget 2" "# cap=3 active=0 throttle=0 load=ok picked=2 live=1" "$out"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_MAXAGENTS=2 "$sched" next 2>/dev/null)
check_contains "1 live reviewer, cap 2: budget 1 picks one card" "# cap=2 active=0 throttle=0 load=ok picked=1 live=1" "$out"
check_contains "1 live reviewer, cap 2: the first card spawns" "spawn FIX1" "$out"
check_not_contains "1 live reviewer, cap 2: the second card is held for the live reviewer's slot" "spawn FIX2" "$out"
printf '{"agent":"rv2","type":"review","state":"running","spawn_ts":%s,"beat_ts":%s}\n' "$l_now" "$l_now" > "$ledger/rv2.json"
out=$(run_next)
check_contains "2 live reviewers, cap 3: budget 1 spawns the first card" "spawn FIX1" "$out"
check_not_contains "2 live reviewers, cap 3: budget 1 holds the second card" "spawn FIX2" "$out"
printf '{"agent":"rv3","type":"review","state":"running","spawn_ts":%s,"beat_ts":%s}\n' "$l_now" "$l_now" > "$ledger/rv3.json"
out=$(run_next)
check_contains "3 live reviewers, cap 3: at-cap" "# hold: at-cap" "$out"
printf '6\t-\towner\n' > "$work/.claude/.agent-cap.tsv"
out=$(run_next)
check_contains "3 live, the owner raised the cap to 6 over a config of 3: the scheduler goes by 6" "# cap=6 " "$out"
check_not_contains "3 live, raised to 6: no hold" "# hold: at-cap" "$out"
printf '6\t\n' > "$work/.claude/.agent-cap.tsv"
out=$(run_next)
check_contains "3 live, a 6 without the owner's mark: the cap stays 3" "# cap=3 " "$out"
check_contains "3 live, a 6 without the owner's mark: at-cap" "# hold: at-cap" "$out"
rm -f "${work:?}/.claude/.agent-cap.tsv"
printf '{"agent":"rv3","type":"review","state":"running","spawn_ts":%s,"beat_ts":%s}\n' $((l_now - 3600)) $((l_now - 3600)) > "$ledger/rv3.json"
out=$(run_next)
check_contains "a stale ledger entry does not count" "live=2" "$out"
rm -rf "${ledger:?}"

# =============================================================================
# 4. Throttle: live backpressure drops the cap.
# =============================================================================
t="$tmp/transcript.jsonl"
# LOOP115: the probe counts only rows with a fresh timestamp of their own.
# LOOP131: and only structured API error records (isApiErrorMessage true).
t_now=$(date -u +%FT%TZ)
printf '%s\n%s\n%s\n' \
    '{"timestamp":"'"$t_now"'","isApiErrorMessage":true,"apiErrorStatus":429}' \
    '{"timestamp":"'"$t_now"'","isApiErrorMessage":true,"apiErrorStatus":429}' \
    '{"timestamp":"'"$t_now"'","type":"assistant","isApiErrorMessage":true,"apiErrorStatus":529}' > "$t"
(cd "$work" && "$lane" set BUSY3 state=implementing touches=zzz/none) >/dev/null
out=$(cd "$work" && MAXINE_AGENTS_SWARM_THROTTLEDMAXAGENTS=1 "$sched" next --transcript "$t" 2>/dev/null)
check_contains "throttled: cap dropped to throttledMaxAgents -> at-cap" "# hold: at-cap" "$out"
check_contains "audit reports throttle=1" "throttle=1" "$out"
(cd "$work" && "$lane" clear BUSY3) >/dev/null
out=$(cd "$work" && "$sched" next --transcript "$t" 2>/dev/null)
check_contains "throttled with zero active: exactly one spawn" "picked=1" "$out"

# =============================================================================
# 5. lint: acyclic / cycle / dangling.
# =============================================================================
out=$(cd "$work" && "$sched" lint 2>/dev/null); rc=$?
check_rc "lint on an acyclic backlog exits 0" 0 "$rc"
check_contains "lint reports acyclic" "DAG acyclic" "$out"

cat > "$work/kanban/backlog/CYCA-x.md" <<'EOF'
---
id: CYCA
depends_on: [CYCB]
---
# CYCA -- cycle half
EOF
cat > "$work/kanban/backlog/CYCB-x.md" <<'EOF'
---
id: CYCB
depends_on: [CYCA]
---
# CYCB -- cycle half
EOF
out=$(cd "$work" && "$sched" lint 2>/dev/null); rc=$?
check_rc "a depends_on cycle exits 1" 1 "$rc"
check_contains "the cycle is named" "CYCLE" "$out"
check_contains "cycle members listed" "CYCA" "$out"
rm -f "$work/kanban/backlog/CYCA-x.md" "$work/kanban/backlog/CYCB-x.md"

cat > "$work/kanban/backlog/DANG1-x.md" <<'EOF'
---
id: DANG1
depends_on: [DONE99]
---
# DANG1 -- dangling dep
EOF
out=$(cd "$work" && "$sched" lint 2>/dev/null); rc=$?
check_rc "a dangling dep does NOT fake a cycle (exit 0)" 0 "$rc"
check_contains "the dangling dep warns" "warn: dangling depends_on DANG1 -> DONE99" "$out"

# =============================================================================
# 6. lint's REFS arm (AR-16/LOOP62): the same DAG validator, sourced from
#    card refs on a dedicated tracker remote instead of kanban/backlog/*.md
#    (lint takes no --source= flag -- it reads _kanban_effective_source ""
#    off the fixture's maxine-agents.json, same as swarm-touchset.sh's extract).
#    Bare-tracker fixture (tests/check-kanban-refs-lib.sh's recipe) plus a
#    dedicated fake gh on PATH as a zero-gh tripwire.
# =============================================================================
rorigin="$tmp/refs-origin.git"
rwork="$tmp/refs-work"
git init -q --bare "$rorigin"
git init -q "$rwork"
git -C "$rwork" config user.email t@example.com
git -C "$rwork" config user.name "Sched Refs Test"
git -C "$rwork" config commit.gpgsign false
git -C "$rwork" remote add origin "$rorigin"
mkdir -p "$rwork/.claude"
printf '{"kanban":{"source":"refs"}}\n' > "$rwork/.claude/maxine-agents.json"
: > "$rwork/.keep"
git -C "$rwork" add -A
git -C "$rwork" commit -q -m init
git -C "$rwork" push -q origin HEAD:main
git -C "$rwork" fetch -q origin main

rgh_bin="$tmp/gh-bin-refs"; rgh_state="$tmp/gh-state-refs"
make_fake_gh "$rgh_bin" "$rgh_state" >/dev/null

mkcard_refs() { # mkcard_refs <id> <depends_on-csv-or-empty>
    local id="$1" deps="${2:-}"
    local f="$tmp/${id}-refs-src.md"
    {
        echo '---'
        echo "id: $id"
        echo "depends_on: [$deps]"
        echo '---'
        echo "# $id -- refs fixture"
    } > "$f"
    (cd "$rwork" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$kanban" stage "$f" backlog --source=refs) >/dev/null 2>&1
}

mkcard_refs REFA ""
mkcard_refs REFB "REFA"
out=$(cd "$rwork" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$sched" lint 2>/dev/null); rc=$?
check_rc "refs lint on an acyclic backlog exits 0" 0 "$rc"
check_contains "refs lint reports acyclic" "DAG acyclic" "$out"
check_contains "refs lint counted both cards" "2 card(s)" "$out"

mkcard_refs CYCX "CYCY"
mkcard_refs CYCY "CYCX"
out=$(cd "$rwork" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$sched" lint 2>/dev/null); rc=$?
check_rc "a depends_on cycle staged on the refs plane is detected (exit 1)" 1 "$rc"
check_contains "the refs cycle is named" "CYCLE" "$out"
check_contains "refs cycle members listed (CYCX)" "CYCX" "$out"
check_contains "refs cycle members listed (CYCY)" "CYCY" "$out"

if [ -s "$rgh_state/calls.log" ]; then
    report "refs lint: fake-gh calls.log stays EMPTY (no gh shellout)" 1
else
    report "refs lint: fake-gh calls.log stays EMPTY (no gh shellout)" 0
fi

# =============================================================================
# 6b. next --only: the run's scope applies before the conflict and budget steps.
# =============================================================================
# The exact unscoped output of section 1's board, as the scheduler printed it before --only existed.
IFS= read -r -d '' golden <<'EOF'
spawn FIX1
spawn FIX2
# conflict: FIX3 FIX1
# undeclared: FIX4 (no touch-set -- decompose: follow the plugin's commands/plan.md by path)
# cap=3 active=0 throttle=0 load=ok picked=2 live=0
EOF
out=$(run_next)
[ "$out" = "${golden%$'\n'}" ]; report "unscoped next prints the same bytes as before --only" $?
out=$(cd "$work" && MAXINE_AGENTS_SWARM_MAXAGENTS=1 "$sched" next --only FIX2 2>/dev/null)
check_contains "--only FIX2 at cap 1: the in-scope card ranked second spawns" "spawn FIX2" "$out"
check_not_contains "--only FIX2 at cap 1: the out-of-scope first card neither spawns nor takes the slot" "spawn FIX1" "$out"
out=$(cd "$work" && "$sched" next --only "FIX3" 2>/dev/null)
check_contains "--only FIX3: an out-of-scope candidate no longer pushes it out as a conflict" "spawn FIX3" "$out"
check_not_contains "--only FIX3: no conflict line against the out-of-scope FIX1" "# conflict: FIX3" "$out"
out=$(cd "$work" && "$sched" next --only "FIX1 FIX3" 2>/dev/null)
check_contains "--only FIX1 FIX3: an in-scope conflict still holds" "# conflict: FIX3 FIX1" "$out"
out=$(cd "$work" && "$sched" next --only "epic:test" 2>/dev/null)
[ "$out" = "${golden%$'\n'}" ]; report "--only epic:test keeps every card of the epic (same output as unscoped)" $?
out=$(cd "$work" && "$sched" next --only "epic:other" 2>/dev/null)
check_not_contains "--only epic:other: no card of another epic spawns" "spawn" "$out"
check_contains "--only epic:other: the audit shows nothing picked" "picked=0" "$out"
out=$(cd "$work" && MAXINE_AGENTS_SWARM_MAXAGENTS=1 "$sched" next --only "$(printf 'epic:other\tFIX2')" 2>/dev/null)
check_contains "--only with a tab between items: each item still matches (FIX2 spawns)" "spawn FIX2" "$out"
err=$(cd "$work" && "$sched" next --only "fix1" 2>&1 >/dev/null); rc=$?
check_rc "--only with an item outside the grammar is refused" 2 "$rc"
check_contains "--only refusal names the grammar" "epic:<name>" "$err"

# An epic read that fails keeps only the listed ids and says so (Issues mode, the ready list replayed from its cache).
iw="$tmp/issues-work"; igh="$tmp/issues-gh"
git init -q "$iw" && mkdir -p "$iw/.claude" "$igh"
printf '{"enabled":true,"kanban":{"source":"issues","repo":"fixture/board"},"cardPrefixes":["FIX"]}' > "$iw/.claude/maxine-agents.json"
printf 'backlog\tid:FIX1,state:backlog,epic:ga\nbacklog\tid:FIX2,state:backlog,epic:gb\n' > "$iw/.claude/.issues-ready-cache.tsv"
printf '%s\n' '#!/bin/bash' 'exit 1' > "$igh/gh"; chmod +x "$igh/gh"
out=$(cd "$iw" && PATH="$igh:$PATH" "$sched" next --only "FIX2 epic:ga" 2>/dev/null)
check_contains "--only, epic read fails: one scope line says so" "# scope: the card epics could not be read" "$out"
check_contains "--only, epic read fails: the listed id still counts" "# undeclared: FIX2" "$out"
check_not_contains "--only, epic read fails: the epic's card is not let in" "FIX1" "$out"
out=$(cd "$iw" && PATH="$igh:$PATH" "$sched" next 2>/dev/null)
check_not_contains "unscoped next never reads the epics (no scope line)" "# scope:" "$out"

# =============================================================================
# 7. Nothing above reached a real gh or the enclosing repository's backlog.
# =============================================================================
if [ -s "$stub_log" ]; then
    report "no call in the file reached a real gh (stub log: $(head -c 200 "$stub_log"))" 1
else
    report "no call in the file reached a real gh (stub log stays empty)" 0
fi
[ -s "$next_log" ] || report "the next-output log captured the fixture's decisions" 1
foreign=$(grep -E '^(spawn|# (hold|conflict|undeclared))' "$next_log" | grep -oE '[A-Z]+[0-9]+' | grep -vE '^(FIX|BUSY)[0-9A-Z]*$' | sort -u | tr '\n' ' ')
if [ -n "$foreign" ]; then
    report "every card id in any next output is a fixture id (foreign: $foreign)" 1
else
    report "every card id in any next output is a fixture id" 0
fi

# The hermetic lib drops every _MAXINE_AGENTS_* variable, whether it is sourced first or inherits the guard.
# The rows set the names themselves, so they bite without a leaking parent: the eight resolver, claims
# and session caches, a tool-probe flag and a name no list knows. The child counts what is left by prefix.
for g in "" 1; do
    left=$(env MAXINE_AGENTS_HERMETIC_GIT="$g" _MAXINE_AGENTS_ROOT_CACHE="$tmp/elsewhere" _MAXINE_AGENTS_CFG_LOADED=1 \
        _MAXINE_AGENTS_CFG_EXISTS=1 _MAXINE_AGENTS_CFG_JSON='{"kanban":{"source":"issues"}}' _MAXINE_AGENTS_CLAIMS_FETCHED=1 \
        _MAXINE_AGENTS_HAS_JQ=1 _MAXINE_AGENTS_AWK_JSON_PATH="$tmp/elsewhere.awk" _MAXINE_AGENTS_SESSION_NONCE_CACHE=parentnonce \
        _MAXINE_AGENTS_PROBE_GH=0 _MAXINE_AGENTS_FUTURE_CACHE=1 \
        /bin/bash -c '. "$1"; set -- ${!_MAXINE_AGENTS_@}; echo $#' _ "$script_dir/lib/hermetic-git.sh")
    [ "$left" = 0 ]; report "hermetic-git.sh drops every inherited _MAXINE_AGENTS_* variable (guard='$g', left: $left)" $?
done
# An unrelated variable holding an invalid UTF-8 byte under a UTF-8 locale must not hide a name.
BADBYTE=$(printf 'x\377y')
left=$(env BADBYTE="$BADBYTE" LC_ALL=en_US.UTF-8 _MAXINE_AGENTS_ROOT_CACHE="$tmp/elsewhere" _MAXINE_AGENTS_PROBE_GH=0 \
    _MAXINE_AGENTS_FUTURE_CACHE=1 \
    /bin/bash -c '. "$1"; set -- ${!_MAXINE_AGENTS_@}; echo $#' _ "$script_dir/lib/hermetic-git.sh")
[ "$left" = 0 ]; report "hermetic-git.sh drops every _MAXINE_AGENTS_* variable past an invalid UTF-8 byte (left: $left)" $?

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-swarm-scheduler: ok (all checks passed)"
    exit 0
fi
echo "check-swarm-scheduler: $fail check(s) failed" >&2
exit 1
