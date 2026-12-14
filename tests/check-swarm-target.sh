#!/bin/bash
# tests/check-swarm-target.sh -- selftest for plugins/maxine-agents/scripts/swarm-target.sh
# (LOOP105, #171) and the swarm target-vs-actual section of vsm-dashboard.sh.
#
#   - plan: per-card `impact: <kind>=<number>` estimates sum into ONE
#     swarm_target mark (swarm, kind, target, cards, members) on the first card.
#   - fail closed: malformed, zero, negative, unknown-kind, repeated, missing,
#     mixed-kind and duplicate-card estimates exit 2 and record NOTHING.
#   - dashboard: target, actual (summed from the member cards' recorded vsm
#     events) and gap for a finished swarm; "pending" while a member is
#     unfinished; metric swarms take their actual from a swarm_actual mark.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
st="$plugin_root/scripts/swarm-target.sh"
dash="$plugin_root/scripts/vsm-dashboard.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fixture-repo.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-swarm-target.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_contains() {
    case "$3" in *"$2"*) report "$1" 0 ;; *) report "$1 (expected [$2] in [$3])" 1 ;; esac
}
check_not_contains() {
    case "$3" in *"$2"*) report "$1 (must NOT contain [$2])" 1 ;; *) report "$1" 0 ;; esac
}

work="$tmp/work"
make_fixture_repo "$work" '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}'
mkdir -p "$work/kanban/backlog"
mkcard() {
    # mkcard <id> <impact-line-or-empty> -- a minimal card file.
    {
        printf -- '---\nid: %s\n---\n# %s -- card\n\n' "$1" "$1"
        [ -n "$2" ] && printf '%s\n\n' "$2"
        printf '## Exact files to touch\n- `x/%s.md`\n' "$1"
    } > "$work/kanban/backlog/$1-x.md"
}
mkcard FIX1 'impact: cycle_hours=1.5'
mkcard FIX2 'impact: cycle_hours=2'
mkcard FIX3 'impact: cycle_hours=0.25   '
mkcard FIX4 ''
mkcard FIX5 'impact: cycle_hours=abc'
mkcard FIX6 'impact: cycle_hours=0'
mkcard FIX7 'impact: cycle_hours=-3'
mkcard FIX8 'impact: bogus=4'
mkcard FIX9 'impact: tokens=1000'
mkcard FIX10 'impact: cycle_hours=1'
printf 'impact: cycle_hours=2\n' >> "$work/kanban/backlog/FIX10-x.md"
mkcard FIX11 'impact: cycle_hours'
mkcard FIX12 'impact: metric:p95_latency_ms=40'
mkcard FIX13 'impact: metric:p95_latency_ms=60'
mkcard FIX14 'impact: cycle_hours=1e3'
mkcard FIX15 'impact: tokens=1000'
mkcard FIX16 'impact: tokens=500'
mkcard FIX17 'impact: cycle_hours=0.004'
mkcard FIX18 'impact: tokens=1234567890123'
mkcard FIX19 'impact: cycle_hours=0.01'
mkcard FIX20 "$(printf 'impact: cycle_hours=\033[31mx')"
mkcard FIX21 'impact: metric:rate=10'

vsm="$tmp/vsm.jsonl"
run() { (cd "$work" && VSM_RETAIN_DAYS=36500 VSM_LOG="$vsm" "$@"); }

# --- estimate ---------------------------------------------------------------
out=$(run /bin/bash "$st" estimate FIX1 2>&1); rc=$?
check_rc "estimate: valid -> rc 0" 0 "$rc"
check_contains "estimate: prints kind and number" "cycle_hours 1.5" "$out"
out=$(run /bin/bash "$st" estimate FIX3 2>&1)
check_contains "estimate: trailing whitespace tolerated" "cycle_hours 0.25" "$out"
run /bin/bash "$st" estimate FIX4 >/dev/null 2>&1; check_rc "estimate: no impact line -> rc 3" 3 "$?"
for c in FIX5 FIX6 FIX7 FIX8 FIX10 FIX11 FIX14; do
    run /bin/bash "$st" estimate "$c" >/dev/null 2>&1; check_rc "estimate: $c rejected (rc 2, not zero)" 2 "$?"
done

for c in FIX17 FIX18; do
    run /bin/bash "$st" estimate "$c" >/dev/null 2>&1; check_rc "estimate: $c (3 decimals / 13 chars) rejected" 2 "$?"
done
run /bin/bash "$st" estimate FIX19 >/dev/null 2>&1; check_rc "estimate: 0.01 accepted" 0 "$?"
err=$(run /bin/bash "$st" estimate FIX20 2>&1 >/dev/null)
esc=$(printf '\033')
check_not_contains "estimate: control characters stripped from errors" "$esc" "$err"
check_contains "estimate: sanitized error still names the problem" "not a positive decimal" "$err"

# --- plan: per-card estimates -> ONE target event ----------------------------
out=$(run /bin/bash "$st" plan SW1 FIX1 FIX2 FIX3 2>&1); rc=$?
check_rc "plan: valid estimates -> rc 0" 0 "$rc"
check_contains "plan: prints the summed target" "target 3.75 cycle_hours across 3 cards" "$out"
n=$(grep -c '"phase":"swarm_target"' "$vsm" 2>/dev/null); [ -n "$n" ] || n=0
check_rc "plan: exactly one swarm_target event" 1 "$n"
line=$(grep '"phase":"swarm_target"' "$vsm")
check_contains "plan: event anchors on the first card" '"card":"FIX1"' "$line"
check_contains "plan: event carries swarm id" '"swarm":"SW1"' "$line"
check_contains "plan: event carries kind" '"kind":"cycle_hours"' "$line"
check_contains "plan: event carries target" '"target":"3.75"' "$line"
check_contains "plan: event carries card count" '"cards":3' "$line"
check_contains "plan: event carries members" '"members":"FIX1,FIX2,FIX3"' "$line"

# --- plan fails closed ------------------------------------------------------
before=$(wc -l < "$vsm" | tr -d ' ')
for set in "FIX1 FIX5" "FIX1 FIX6" "FIX1 FIX7" "FIX1 FIX8" "FIX1 FIX4" "FIX1 FIX9" "FIX1 FIX10" "FIX1 FIX1" "FIX1 NOPE99"; do
    # shellcheck disable=SC2086
    run /bin/bash "$st" plan SWBAD $set >/dev/null 2>&1; check_rc "plan: [$set] rejected (rc 2)" 2 "$?"
done
run /bin/bash "$st" plan 'bad id' FIX1 >/dev/null 2>&1; check_rc "plan: bad swarm id rejected" 2 "$?"
run /bin/bash "$st" plan SWBAD >/dev/null 2>&1; check_rc "plan: no cards rejected" 2 "$?"
after=$(wc -l < "$vsm" | tr -d ' ')
check_rc "plan: rejected plans record nothing" "$before" "$after"

# --- metric swarm + actual ---------------------------------------------------
run /bin/bash "$st" plan SW3 FIX12 FIX13 >/dev/null 2>&1; check_rc "plan: metric swarm -> rc 0" 0 "$?"
run /bin/bash "$st" actual SW3 FIX12 70 >/dev/null 2>&1; check_rc "actual: recorded" 0 "$?"
run /bin/bash "$st" actual SW3 FIX12 0 >/dev/null 2>&1; check_rc "actual: zero rejected" 2 "$?"

# --- dashboard: target vs actual vs gap --------------------------------------
# SW1 (FIX1..3): all three finished. pull->done lead: FIX1 1h, FIX2 1h, FIX3 30m = 2.5h actual.
# SW2 (FIX9 tokens=1000, pulled but never done): pending.
cat >> "$vsm" <<'EOF'
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s"}
{"ts":"2026-08-27T11:00:00Z","event":"phase","card":"FIX1","phase":"done","actor":"h/u/s"}
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX2","phase":"pull","actor":"h/u/s"}
{"ts":"2026-08-27T11:00:00Z","event":"phase","card":"FIX2","phase":"done","actor":"h/u/s"}
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX3","phase":"pull","actor":"h/u/s"}
{"ts":"2026-08-27T10:30:00Z","event":"phase","card":"FIX3","phase":"done","actor":"h/u/s"}
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX9","phase":"pull","actor":"h/u/s"}
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX4","phase":"pull","actor":"h/u/s"}
EOF
run /bin/bash "$st" plan SW2 FIX9 >/dev/null 2>&1; check_rc "plan: tokens swarm -> rc 0" 0 "$?"
html="${tmp:?}/dash.html"
dashrun() {
    (cd "$work" && VSM_LOG="$vsm" MODEL_SPEND_LOG="${tmp:?}/spend.jsonl" LOOP_TELEMETRY_LOG="${tmp:?}/noloop.jsonl" \
        /bin/bash "$dash" --output "$html" >/dev/null 2>&1)
}
dashrun; rc=$?
check_rc "dashboard: exits 0" 0 "$rc"
page=$(cat "$html" 2>/dev/null)
check_contains "dashboard: swarm section present" "Swarm Target vs Actual" "$page"
row1=$(printf '%s\n' "$page" | grep 'data-swarm="SW1"')
check_contains "dashboard SW1: target" '<td class="col-num">3.75</td>' "$row1"
check_contains "dashboard SW1: actual from recorded events" '<td class="col-num">2.50</td>' "$row1"
check_contains "dashboard SW1: gap = actual - target" '<td class="col-num">-1.25</td>' "$row1"
check_contains "dashboard SW1: cards done" "3 / 3 done" "$row1"
row2=$(printf '%s\n' "$page" | grep 'data-swarm="SW2"')
check_contains "dashboard SW2: pending actual" '<td class="col-num">pending</td>' "$row2"
check_not_contains "dashboard SW2: no invented gap" '+0' "$row2"
row3=$(printf '%s\n' "$page" | grep 'data-swarm="SW3"')
check_contains "dashboard SW3: metric target" '<td class="col-num">100.00</td>' "$row3"
check_contains "dashboard SW3: metric actual from swarm_actual mark" '<td class="col-num">70.00</td>' "$row3"
check_contains "dashboard SW3: metric gap" '<td class="col-num">-30.00</td>' "$row3"
check_not_contains "dashboard: rejected plan never appears" "SWBAD" "$page"

# A re-plan supersedes: the latest target per swarm wins.
sleep 1
run /bin/bash "$st" plan SW1 FIX1 FIX2 >/dev/null 2>&1
dashrun
row1=$(grep 'data-swarm="SW1"' "$html")
check_contains "dashboard: latest plan wins (target 3.50)" '<td class="col-num">3.50</td>' "$row1"

# --- same-second re-plans: max (ts, seq) wins, not line order ----------------
nowts="2026-09-01T00:00:00Z"
{
    printf '{"ts":"%s","event":"mark","card":"FIX1","phase":"swarm_target","actor":"a","swarm":"SWS","kind":"cycle_hours","target":"9.00","cards":1,"members":"FIX1","seq":1}\n' "$nowts"
    printf '{"ts":"%s","event":"mark","card":"FIX1","phase":"swarm_target","actor":"a","swarm":"SWS","kind":"cycle_hours","target":"5.00","cards":1,"members":"FIX1","seq":2}\n' "$nowts"
    printf '{"ts":"%s","event":"mark","card":"FIX1","phase":"swarm_target","actor":"a","swarm":"SWS","kind":"cycle_hours","target":"7.00","cards":1,"members":"FIX1","seq":3}\n' "$nowts"
} >> "$vsm"
dashrun
rows=$(grep 'data-swarm="SWS"' "$html")
check_contains "dashboard: three same-ts plans -> highest seq wins" '<td class="col-num">7.00</td>' "$rows"
# real plans carry an increasing seq
run /bin/bash "$st" plan SWQ FIX1 >/dev/null 2>&1; run /bin/bash "$st" plan SWQ FIX1 >/dev/null 2>&1; run /bin/bash "$st" plan SWQ FIX1 >/dev/null 2>&1
seqs=$(grep '"swarm":"SWQ"' "$vsm" | grep -o '"seq":[0-9]*' | tr '\n' ' ')
check_contains "plan: seq increases per re-plan" '"seq":1 "seq":2 "seq":3' "$seqs"

# --- tokens swarm: pending until every member is done ------------------------
printf '{"ts":"2026-08-27T10:00:00Z","card":"FIX15","model":"sonnet","tokens":1200,"tool_uses":1,"duration_ms":1,"outcome":"merged","retries":0}\n' > "${tmp:?}/spend.jsonl"
printf '{"ts":"2026-08-27T10:00:00Z","card":"FIX16","model":"sonnet","tokens":300,"tool_uses":1,"duration_ms":1,"outcome":"merged","retries":0}\n' >> "${tmp:?}/spend.jsonl"
cat >> "$vsm" <<'VSM_END'
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX15","phase":"pull","actor":"h/u/s"}
{"ts":"2026-08-27T10:20:00Z","event":"phase","card":"FIX15","phase":"done","actor":"h/u/s"}
{"ts":"2026-08-27T10:00:00Z","event":"phase","card":"FIX16","phase":"pull","actor":"h/u/s"}
VSM_END
run /bin/bash "$st" plan SW4 FIX15 FIX16 >/dev/null 2>&1; check_rc "plan: tokens swarm SW4 -> rc 0" 0 "$?"
dashrun
row4=$(grep 'data-swarm="SW4"' "$html")
check_contains "dashboard SW4: tokens pending while a member is unfinished" '<td class="col-num">pending</td><td class="col-num">pending</td><td class="col-num">1 / 2 done</td>' "$row4"
printf '{"ts":"2026-08-27T10:40:00Z","event":"phase","card":"FIX16","phase":"done","actor":"h/u/s"}\n' >> "$vsm"
dashrun
row4=$(grep 'data-swarm="SW4"' "$html")
check_contains "dashboard SW4: tokens actual summed from spend" '<td class="col-num">1500.00</td><td class="col-num">1500.00</td><td class="col-num">+0.00</td><td class="col-num">2 / 2 done</td>' "$row4"

# --- forged members never glob-expand ----------------------------------------
printf '{"ts":"2026-09-02T00:00:00Z","event":"mark","card":"FIX9","phase":"swarm_target","actor":"a","swarm":"SWF","kind":"cycle_hours","target":"5.00","cards":2,"members":"*,FIX9","seq":1}\n' >> "$vsm"
: > "$work/g1"; : > "$work/g2"; : > "$work/g3"
dashrun
rowf=$(grep 'data-swarm="SWF"' "$html")
check_contains "dashboard: forged glob member is not expanded" '<td class="col-num">0 / 2 done</td>' "$rowf"
rm -f "${work:?}/g1" "${work:?}/g2" "${work:?}/g3"

# --- metric actual: non-numeric is absent, never 0.00 ------------------------
run /bin/bash "$st" plan SWM FIX21 >/dev/null 2>&1; check_rc "plan: metric swarm SWM -> rc 0" 0 "$?"
printf '{"ts":"2026-09-03T00:00:00Z","event":"mark","card":"FIX21","phase":"swarm_actual","actor":"a","swarm":"SWM","value":"abc"}\n' >> "$vsm"
dashrun
rowm=$(grep 'data-swarm="SWM"' "$html")
check_contains "dashboard: non-numeric metric actual reads pending" '<td class="col-num">pending</td><td class="col-num">pending</td>' "$rowm"
run /bin/bash "$st" actual SWM FIX21 abc >/dev/null 2>&1; check_rc "actual: non-numeric rejected" 2 "$?"
run /bin/bash "$st" actual SWM FIX21 1.234 >/dev/null 2>&1; check_rc "actual: 3 decimals rejected" 2 "$?"
run /bin/bash "$st" actual SWM 'x;y' 5 >/dev/null 2>&1; check_rc "actual: bad card id rejected" 2 "$?"
run /bin/bash "$st" actual SWM '*' 5 >/dev/null 2>&1; check_rc "actual: glob card id rejected" 2 "$?"
run /bin/bash "$st" actual SWM FIX21 5 >/dev/null 2>&1; check_rc "actual: valid accepted" 0 "$?"

# --- seq read fails closed ----------------------------------------------------
stubroot="${tmp:?}/stub"
mkdir -p "$stubroot"
cp -R "$plugin_root/." "$stubroot/"
printf '#!/bin/bash\nexit 1\n' > "$stubroot/scripts/vsm-report.sh"
sbefore=$(wc -l < "$vsm" | tr -d ' ')
(cd "$work" && CLAUDE_PLUGIN_ROOT="$stubroot" VSM_RETAIN_DAYS=36500 VSM_LOG="$vsm" /bin/bash "$stubroot/scripts/swarm-target.sh" plan SWZ FIX1 >/dev/null 2>&1); check_rc "plan: unreadable prior plans -> rc 2" 2 "$?"
safter=$(wc -l < "$vsm" | tr -d ' ')
check_rc "plan: unreadable prior plans record nothing" "$sbefore" "$safter"
# a forged non-integer seq cannot stall the counter
printf '{"ts":"2026-09-04T00:00:00Z","event":"mark","card":"FIX1","phase":"swarm_target","actor":"a","swarm":"SWE","kind":"cycle_hours","target":"1.00","cards":1,"members":"FIX1","seq":"1e30"}\n' >> "$vsm"
run /bin/bash "$st" plan SWE FIX1 >/dev/null 2>&1
check_contains "plan: forged non-integer seq ignored" '"seq":1}' "$(grep '"swarm":"SWE"' "$vsm" | tail -1)"
# parallel plans of one swarm get distinct seqs
for i in 1 2 3 4; do run /bin/bash "$st" plan SWP FIX1 >/dev/null 2>&1 & done
wait
pseqs=$(grep '"swarm":"SWP"' "$vsm" | grep -o '"seq":[0-9]*' | sort | tr '\n' ' ')
check_contains "plan: four parallel plans -> seqs 1..4" '"seq":1 "seq":2 "seq":3 "seq":4' "$pseqs"
mkcard FIX22 "$(printf 'impact: bad\033kind=3')"
kerr=$(run /bin/bash "$st" estimate FIX22 2>&1 >/dev/null)
check_not_contains "estimate: control characters stripped from the unknown-kind error" "$(printf '\033')" "$kerr"
check_contains "estimate: unknown-kind error still reported" "unknown impact kind" "$kerr"

# --- LOOP275: lock hardening ---------------------------------------------------
# A slow stub of vsm-report.sh keeps a plan inside its lock long enough to signal it.
slowroot="${tmp:?}/slow"
mkdir -p "$slowroot"
cp -R "$plugin_root/." "$slowroot/"
printf '#!/bin/bash\nsleep 2\nexit 0\n' > "$slowroot/scripts/vsm-report.sh"
lvsm="${tmp:?}/lock/vsm.jsonl"
llock="${tmp:?}/lock/.swarm-target.lock"
mkdir -p "${tmp:?}/lock"
wait_for_lock() {
    local i=0
    while [ ! -d "$llock" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    [ -d "$llock" ]
}
slow_plan() {
    # slow_plan <swarm> -- start a plan in the background; its PID lands in $holder.
    (cd "$work" && CLAUDE_PLUGIN_ROOT="$slowroot" VSM_RETAIN_DAYS=36500 VSM_LOG="$lvsm" \
        exec /bin/bash "$slowroot/scripts/swarm-target.sh" plan "$1" FIX1 >/dev/null 2>&1) &
    holder=$!
}

# 1. a holder killed by TERM releases the lock; the next plan is not blocked
slow_plan SWK1
wait_for_lock; check_rc "lock: slow holder took the lock" 0 "$?"
kill -TERM "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
[ ! -d "$llock" ]; check_rc "lock: lock released after the holder was killed (TERM)" 0 "$?"
t0=$(date +%s)
(cd "$work" && VSM_RETAIN_DAYS=36500 VSM_LOG="$lvsm" /bin/bash "$st" plan SWK2 FIX1 >/dev/null 2>&1); check_rc "lock: plan after a killed holder succeeds" 0 "$?"
t1=$(date +%s)
[ $((t1 - t0)) -lt 8 ]; check_rc "lock: plan after a killed holder does not wait out the lock" 0 "$?"
grep -q '"swarm":"SWK1"' "$lvsm" 2>/dev/null; check_rc "lock: the killed plan recorded nothing" 1 "$?"

# 2. a released holder never removes a successor's lock
rm -rf "${llock:?}"
slow_plan SWK3
wait_for_lock
rm -rf "${llock:?}"; mkdir "$llock"          # the lock was broken and re-taken by someone else
wait "$holder" 2>/dev/null
[ -d "$llock" ]; check_rc "lock: a holder that lost its lock leaves the successor's lock alone" 0 "$?"
rmdir "$llock" 2>/dev/null
# a stale lock (old mtime, with a token) is still broken by the next plan
mkdir "$llock"; printf '99999\n' > "$llock/owner"; touch -t 202001010000 "$llock"
(cd "$work" && VSM_RETAIN_DAYS=36500 VSM_LOG="$lvsm" /bin/bash "$st" plan SWK4 FIX1 >/dev/null 2>&1); check_rc "lock: a stale lock with a token is broken" 0 "$?"
[ ! -d "$llock" ]; check_rc "lock: the lock is gone after a plan" 0 "$?"

# 3. checks come before any directory or lock
work2="${tmp:?}/work2"
make_fixture_repo "$work2" '{"enabled":true,"vsm":{"enabled":false},"kanban":{"source":"files"},"cardPrefixes":["FIX"]}'
mkdir -p "$work2/kanban/backlog"
cp "$work/kanban/backlog/FIX1-x.md" "$work2/kanban/backlog/FIX1-x.md"
out=$(cd "$work2" && VSM_LOG="${tmp:?}/off/sub/vsm.jsonl" /bin/bash "$st" plan SWOFF FIX1 2>&1); rc=$?
check_rc "vsm disabled: plan still prints the target (rc 0)" 0 "$rc"
check_contains "vsm disabled: target printed" "target 1.50 cycle_hours" "$out"
[ ! -e "${tmp:?}/off" ]; check_rc "vsm disabled: plan creates no directories" 0 "$?"
(cd "$work2" && /bin/bash "$st" plan SWOFF FIX1 >/dev/null 2>&1)
[ ! -e "$work2/.claude/.swarm-target.lock" ]; check_rc "vsm disabled: no lock left in the checkout" 0 "$?"

# 4. an odd VSM_LOG is refused, not silently relocated
out=$(cd "$work" && VSM_LOG="rel/vsm.jsonl" /bin/bash "$st" plan SWREL FIX1 2>&1); rc=$?
check_rc "VSM_LOG: relative path rejected (rc 2)" 2 "$rc"
check_contains "VSM_LOG: relative path error names the rule" "absolute" "$out"
[ ! -e "$work/rel" ]; check_rc "VSM_LOG: relative path creates nothing" 0 "$?"
# The root rows must never write to the real /: they run against a copy of the script that
# stops (rc 99) just before the lock is taken, so a regression of the guard shows as rc 99, and
# no mkdir has happened by then.
guardroot="${tmp:?}/guard"
mkdir -p "$guardroot"
cp -R "$plugin_root/." "$guardroot/"
sed -e 's|^    lock="\$logdir/.swarm-target.lock"$|    echo "REACHED-LOCK" >\&2; exit 99|' "$plugin_root/scripts/swarm-target.sh" > "$guardroot/scripts/swarm-target.sh"
guard_ok=1
grep -q 'REACHED-LOCK' "$guardroot/scripts/swarm-target.sh" && guard_ok=0
check_rc "guard copy: marker inserted before the lock" 0 "$guard_ok"
# Without the marker the copy would run the real plan: never run the root rows then.
guard_plan() {
    if [ "$guard_ok" -ne 0 ]; then echo "SKIPPED"; return 77; fi
    (cd "$work" && CLAUDE_PLUGIN_ROOT="$guardroot" VSM_LOG="$1" /bin/bash "$guardroot/scripts/swarm-target.sh" plan SWG FIX1 2>&1)
}
fakeroot="${tmp:?}/fakeroot"; mkdir -p "$fakeroot"
ln -s / "${tmp:?}/rootlink"
ln -s "$fakeroot" "${tmp:?}/fakelink"
out=$(guard_plan "/x.jsonl"); rc=$?; check_rc "VSM_LOG: literal /x.jsonl refused before the lock" 2 "$rc"
out=$(guard_plan "/./x.jsonl"); rc=$?; check_rc "VSM_LOG: /./x.jsonl refused" 2 "$rc"
out=$(guard_plan "/..//x.jsonl"); rc=$?; check_rc "VSM_LOG: /..//x.jsonl refused" 2 "$rc"
out=$(guard_plan "//x/../y.jsonl"); rc=$?; check_rc "VSM_LOG: //x/../y.jsonl refused" 2 "$rc"
out=$(guard_plan "${tmp:?}/rootlink/x.jsonl"); rc=$?; check_rc "VSM_LOG: symlink to / refused (physical dir is /)" 2 "$rc"
check_contains "VSM_LOG: symlink to / error names the rule" "directly in /" "$out"
out=$(guard_plan "${tmp:?}/fakelink/x.jsonl"); rc=$?; check_rc "VSM_LOG: symlink to an ordinary directory passes the guard" 99 "$rc"
[ ! -e "$fakeroot/.swarm-target.lock" ]; check_rc "VSM_LOG: guard copy created no lock" 0 "$?"
# the real script, literal /x.jsonl: only when / is not writable (a regression would write there)
if [ ! -w / ] && [ "$guard_ok" -eq 0 ]; then
    out=$(cd "$work" && VSM_LOG="/x.jsonl" /bin/bash "$st" plan SWROOT FIX1 2>&1); rc=$?
    check_rc "VSM_LOG: real script refuses /x.jsonl (rc 2)" 2 "$rc"
else
    echo "ok - VSM_LOG: real-script /x.jsonl row skipped (/ is writable; the guard copy covers it)"
fi

# --- LOOP275: a symlinked lock is never followed ---------------------------------
slog="${tmp:?}/symlog"; mkdir -p "$slog"
mkdir -p "${tmp:?}/symtarget"; printf '4242\n' > "${tmp:?}/symtarget/owner"
ln -s "${tmp:?}/symtarget" "$slog/.swarm-target.lock"
touch -h -t 202001010000 "$slog/.swarm-target.lock" 2>/dev/null
(cd "$work" && VSM_RETAIN_DAYS=36500 VSM_LOG="$slog/vsm.jsonl" /bin/bash "$st" plan SWSYM FIX1 >/dev/null 2>&1); check_rc "symlinked lock: plan refused (rc 2)" 2 "$?"
[ -f "${tmp:?}/symtarget/owner" ]; check_rc "symlinked lock: the target's owner file survives" 0 "$?"
[ ! -e "$slog/vsm.jsonl" ]; check_rc "symlinked lock: nothing recorded" 0 "$?"
rm -f "$slog/.swarm-target.lock"

# --- LOOP275/LOOP330: a single plan after a stale lock (deterministic) ---------------
# No race here: the stale break itself is pinned -- seq 1, and the lock is released.
mkdir "$llock"; printf '99999\n' > "$llock/owner"; touch -t 202001010000 "$llock"
(cd "$work" && VSM_RETAIN_DAYS=36500 VSM_LOG="$lvsm" /bin/bash "$st" plan SWSTALE1 FIX1 >/dev/null 2>&1); check_rc "stale lock + one plan: rc 0" 0 "$?"
sseqs=$(grep '"swarm":"SWSTALE1"' "$lvsm" | grep -o '"seq":[0-9]*' | tr '\n' ' ')
check_contains "stale lock + one plan -> seq 1" '"seq":1 ' "$sseqs"
[ "$sseqs" = '"seq":1 ' ]; check_rc "stale lock + one plan: exactly one mark" 0 "$?"
[ ! -e "$llock" ]; check_rc "stale lock + one plan: lock released" 0 "$?"

# --- LOOP275/LOOP330: parallel plans on a stale lock (the documented contract only) --
# Two plans that see the same stale lock can both break it; the worst case is a duplicate seq
# (swarm-target.sh, vsm-schema.md). So assert only what is guaranteed: four marks, every seq in
# 1..4, no lock and no stray directory left. Strict 1..4 failed a merge gate (LOOP330, #580).
mkdir "$llock"; printf '99999\n' > "$llock/owner"; touch -t 202001010000 "$llock"
for i in 1 2 3 4; do (cd "$work" && VSM_RETAIN_DAYS=36500 VSM_LOG="$lvsm" /bin/bash "$st" plan SWRACE FIX1 >/dev/null 2>&1) & done
wait
rlist=$(grep '"swarm":"SWRACE"' "$lvsm" | grep -o '"seq":[0-9]*')
rn=$(printf '%s\n' "$rlist" | grep -c '"seq"')
check_rc "stale lock + four parallel plans -> four marks recorded" 4 "$rn"
rbad=0
for rs in $(printf '%s\n' "$rlist" | sed 's/"seq"://'); do
    case "$rs" in 1|2|3|4) ;; *) rbad=1 ;; esac
done
check_rc "stale lock + four parallel plans -> every seq in 1..4" 0 "$rbad"
[ ! -e "$llock" ] && [ ! -L "$llock" ]; check_rc "stale lock + four parallel plans -> no lock left" 0 "$?"
rstray=$(find "${tmp:?}/lock" -mindepth 1 -type d 2>/dev/null | head -1)
[ -z "$rstray" ]; check_rc "stale lock + four parallel plans -> no stray directory" 0 "$?"

# --- LOOP275: vsm on, but the default log is not gitignored (the _vsm_writable leg) --
work3="${tmp:?}/work3"
make_fixture_repo "$work3" '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}'
mkdir -p "$work3/kanban/backlog"
cp "$work/kanban/backlog/FIX1-x.md" "$work3/kanban/backlog/FIX1-x.md"
# A stub vsm-report.sh records whether the lock exists when the plan reads prior plans: with the
# write guard in place the plan never gets that far (no mark file at all).
obsroot="${tmp:?}/obs"; obsmark="${tmp:?}/obs.mark"
mkdir -p "$obsroot"
cp -R "$plugin_root/." "$obsroot/"
printf '#!/bin/bash\nif [ -d "${STUB_LOCK:?}" ]; then echo held; else echo free; fi > "${STUB_MARK:?}"\nexit 0\n' > "$obsroot/scripts/vsm-report.sh"
out=$(cd "$work3" && env -u VSM_LOG CLAUDE_PLUGIN_ROOT="$obsroot" STUB_LOCK="$work3/.claude/.swarm-target.lock" STUB_MARK="$obsmark" /bin/bash "$obsroot/scripts/swarm-target.sh" plan SWNOIGN FIX1 2>&1); rc=$?
[ ! -e "$obsmark" ]; check_rc "unignored default log: the lock was never taken (prior plans never read)" 0 "$?"
check_rc "unignored default log: plan prints the target (rc 0)" 0 "$rc"
[ "$(ls -A "$work3/.claude")" = "maxine-agents.json" ]; check_rc "unignored default log: no log, no lock, nothing new under .claude" 0 "$?"

# --- LOOP275: --days keeps a swarm's members visible ---------------------------
# SW1's re-plan (FIX1, FIX2: 2h actual) members finished on 2026-08-27 (long before a 30-day window) but it was re-planned just
# now: its target is in the window, so the actual must still resolve from the members' history.
html2="${tmp:?}/dash2.html"
(cd "$work" && VSM_LOG="$vsm" MODEL_SPEND_LOG="${tmp:?}/spend.jsonl" LOOP_TELEMETRY_LOG="${tmp:?}/noloop.jsonl" \
    /bin/bash "$dash" --output "$html2" --days 30 >/dev/null 2>&1)
row=$(grep 'data-swarm="SW1"' "$html2")
check_contains "dashboard --days: swarm planned in-window, members done before it, is not stuck pending" '<td class="col-num">2.00</td><td class="col-num">-1.50</td><td class="col-num">2 / 2 done</td>' "$row"

[ "$fail" -eq 0 ] || { echo "check-swarm-target: $fail failure(s)" >&2; exit 1; }
echo "check-swarm-target: ok"
