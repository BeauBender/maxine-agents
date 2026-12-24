#!/bin/bash
# tests/check-loop-telemetry.sh -- selftest for plugins/maxine-agents/scripts/
# loop-telemetry.sh (LOOP5, ported from the upstream repository's
# scripts/check-loop-telemetry.sh).
#
# Pure bash; no network, no writes outside a scratch dir (the emit helper
# honors LOOP_TELEMETRY_LOG so the real .claude log is never touched).
#
# NOT ported: the upstream original's second half asserted
# scripts/inner-loop/analyze.mjs's bucketTelemetry/percentile/scanApiMarkers
# functions against this same fixture log. analyze.mjs (the node-based
# health/inner-loop analyzer) is not part of this card's scope -- LOOP5 ports
# the EMIT side of loop telemetry only; the analyzer is a separate LOOP card.
# This file covers everything the emit helper itself is responsible for:
# JSONL validity, retention/rotation, the best-effort/never-blocking
# contract, and JSON-escaping robustness.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
helper="$repo_root/plugins/maxine-agents/scripts/loop-telemetry.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

scratch=$(mktemp -d -t check-loop-telemetry-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

validate_json() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys
[json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$1" 2>/dev/null
    elif command -v node >/dev/null 2>&1; then
        node -e 'const fs=require("fs");fs.readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).forEach(l=>JSON.parse(l));' "$1" 2>/dev/null
    else
        return 0
    fi
}

# -- emit helper: appends valid JSONL, honors the log override -------------
log="$scratch/loop.jsonl"
LOOP_TELEMETRY_LOG="$log" "$helper" test-run "unit:vmkit" 40 ok aaa1111
LOOP_TELEMETRY_LOG="$log" "$helper" test-run "unit:vmkit" 60 ok bbb2222
LOOP_TELEMETRY_LOG="$log" "$helper" test-run "ui"        300 failed ccc3333
LOOP_TELEMETRY_LOG="$log" "$helper" screen-locked-block "ui"
LOOP_TELEMETRY_LOG="$log" "$helper" wait-on-user question "scope unclear"
LOOP_TELEMETRY_LOG="$log" "$helper" wait-on-user approval ""

if [ -f "$log" ] && [ "$(wc -l < "$log")" -eq 6 ]; then
    report "emit honors LOOP_TELEMETRY_LOG (6 lines)" 0
else
    report "expected 6 lines in override log" 1
fi
validate_json "$log" && report "telemetry log is valid one-object-per-line JSON" 0 || report "telemetry log invalid JSON" 1
grep -q '"event":"test_run"' "$log" && report "test_run event present" 0 || report "test_run missing" 1
grep -q '"event":"test_run".*"duration_s":300,' "$log" && report "test_run carries a NUMERIC duration_s" 0 || report "test_run duration_s not numeric" 1

# A reason with a shell-special char stays valid JSON (escaping).
LOOP_TELEMETRY_LOG="$log" "$helper" wait-on-user question 'he said "stop" and \ paused'
validate_json "$log" && report "quotes/backslash in field stay valid JSON" 0 || report "escaping broke JSON" 1

# -- best-effort: an unwritable log is a silent no-op, exit 0 --------------
if LOOP_TELEMETRY_LOG="/proc/nonexistent-dir/cannot.jsonl" "$helper" test-run x 1 ok z >/dev/null 2>&1; then
    report "unwritable log -> no-op, exit 0 (best-effort)" 0
else
    report "emit to an unwritable log must NOT fail (best-effort guarantee)" 1
fi

# -- retention: an old-ts line is rotated out on the next emit -------------
rot="$scratch/rot.jsonl"
printf '{"ts":"2000-01-01T00:00:00Z","event":"test_run","suite":"ancient","duration_s":1,"outcome":"ok"}\n' > "$rot"
LOOP_TELEMETRY_LOG="$rot" "$helper" test-run "fresh" 5 ok now0000
if grep -q '"suite":"ancient"' "$rot"; then report "retention should drop the 2000-dated line" 1; else report "retention drops out-of-window lines" 0; fi
grep -q '"suite":"fresh"' "$rot" && report "retention keeps the in-window line" 0 || report "retention dropped the fresh line" 1

# the mode that was set before the window still holds at its start: the newest pull_mode row of that time stays, in its order
rot="$scratch/rot-mode.jsonl"
{
    printf '{"ts":"2000-01-0%s:00:00Z","event":"pull_mode","value":"%s"}\n' 1T00 off 2T00 on 3T00 off
    printf '{"ts":"2000-01-04T00:00:00Z","event":"pull_mode_off_refused","reason":"ready"}\n'
} > "$rot"
LOOP_TELEMETRY_LOG="$rot" "$helper" emit pull_mode value=on
LOOP_TELEMETRY_LOG="$rot" "$helper" test-run "fresh" 5 ok now0000
rows=$(sed -e 's/"ts":"2000-01-0\([0-9]\)[^"]*"/old\1/' -e 's/"ts":"[^"]*"/new/' "$rot" | cut -c1-40 | tr '\n' ' ')
[ "$rows" = '{old3,"event":"pull_mode","value":"off"} {new,"event":"pull_mode","value":"on"} {new,"event":"test_run","suite":"fresh", ' ]
report "retention keeps the newest pull_mode row before the window, and only that one [$rows]" $?

# --- AI-team V2: the tier-c coverage guard on the DEFAULT path. In a repo
# whose .gitignore does NOT cover .claude/.*.jsonl, a default-path emit is
# a silent no-op and the tree stays byte-clean (the LOOP25 class); adding
# the pattern turns emits on. LOOP_TELEMETRY_LOG (used by every case
# above) bypasses the guard by contract.
guard_repo="$scratch/guard-repo"
git init -q "$guard_repo"
git -C "$guard_repo" config user.email t@example.com
git -C "$guard_repo" config user.name "LT Guard Test"
: > "$guard_repo/.keep"
git -C "$guard_repo" add .keep
git -C "$guard_repo" commit -q -m init
before=$(git -C "$guard_repo" status --porcelain)
(cd "$guard_repo" && "$helper" emit guard_probe k=v); rc=$?
[ "$rc" -eq 0 ] && report "guard: unignored default-path emit still exits 0" 0 \
    || report "guard: unignored default-path emit rc (rc=$rc)" 1
[ ! -e "$guard_repo/.claude/.loop-telemetry.jsonl" ] \
    && report "guard: unignored default path -> NOTHING written" 0 \
    || report "guard: unignored default path must not be written" 1
after=$(git -C "$guard_repo" status --porcelain)
[ "$before" = "$after" ] && report "guard: tree byte-identical" 0 \
    || report "guard: tree changed ([$after] vs [$before])" 1
printf '.claude/.*.jsonl\n' >> "$guard_repo/.gitignore"
(cd "$guard_repo" && "$helper" emit guard_probe k=v)
grep -q '"event":"guard_probe"' "$guard_repo/.claude/.loop-telemetry.jsonl" 2>/dev/null \
    && report "guard: gitignored default path -> emit lands" 0 \
    || report "guard: gitignored default path should land the emit" 1

is() { [ "$2" = "$3" ]; report "$1 (want [$3], got [$2])" $?; }

# A writer that was killed in the rotation leaves its files behind: git shows none of them under the patterns that init
# writes. The mv stand-in ends the rotation early and puts a file into the lock, so that the lock stays too.
cut="$scratch/cut-repo"; mkdir -p "${cut:?}/.claude" "$scratch/cut-bin"; git init -q "$cut"
(. "$repo_root/plugins/maxine-agents/lib/gitignore-ensure.sh" && devloop_ensure_gitignore "$cut") >/dev/null
printf '#!/bin/bash\nfor d in .claude/.*lock*; do : > "$d/x"; done\n' > "$scratch/cut-bin/mv"; chmod +x "$scratch/cut-bin/mv"
# shellcheck source=/dev/null
(cd "$cut" && . "$helper" && PATH="$scratch/cut-bin:$PATH" && printf 'api_throttle\tu\t%s\n' "$(_lt_now)" | emit_once)
left=$(cd "$cut" && find .claude -type f ! -name .loop-telemetry.jsonl)
is "cut off: the rotation's file and the lock are left, and git ignores both [$(printf '%s' "$left" | tr '\n' ' ')]" \
    "$(printf '%s\n' "$left" | grep -c .)/$(printf '%s\n' "$left" | git -C "$cut" check-ignore --stdin | grep -c .)" 2/2

# --- the list of events: every row of the table in docs/vsm-schema.md has a writer, every writer has a row ---------
plugin="$repo_root/plugins/maxine-agents"
# listed <doc>: "<event> <writer>" per row; the writer cell names one script.
listed() {
    awk -F'|' '
        /^## / { on = /^## Loop-telemetry events/ }
        on && $2 ~ /`/ { gsub(/[` ]/, "", $2); gsub(/[` ]/, "", $3); print $2, $3 }' "$1" | sort -u
}
# writers <plugin dir>: "<event> <script>" per call that writes one: emit and the functions that pass their first word to
# it, emit_<event> of loop-telemetry.sh, and the reader's row("<event>"). The functions of loop-telemetry.sh are not
# writers themselves, so an event that nobody calls has none.
writers() {
    local f
    for f in "$1"/hooks/*.sh "$1"/scripts/*.sh "$1"/lib/*.sh; do
        case "$f" in */loop-telemetry.sh | *'*'*) continue ;; esac
        sed 's/^[[:space:]]*#.*//' "$f" | awk -v b="${f##*/}" '
            function all(re, cut,   s, w) {
                s = $0
                while (match(s, re)) { w = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH); gsub(cut, "", w); print w, b }
            }
            {
                all("(^|[^A-Za-z_])(emit|_cg_emit|_pmw_emit_telemetry|_telemetry)[ ]+[a-z]+(_[a-z]+)+", "^.*[ ]")
                all("(^|[^A-Za-z_])emit_(wait_on_user|coverage|test_run)([^a-z_]|$)", "^.*emit_|[^a-z_]$")
                if (/(^|[^A-Za-z_])row\(/) all("\"[a-z]+(_[a-z]+)+\"", "\"")
            }'
    done | sort -u
}
listed "$plugin/docs/vsm-schema.md" > "$scratch/listed"
writers "$plugin" > "$scratch/writers"
is "schema: an event in the list without its writer" "$(comm -23 "$scratch/listed" "$scratch/writers" | tr '\n' ';')" ""
is "schema: a writer without a row in the list" "$(comm -13 "$scratch/listed" "$scratch/writers" | tr '\n' ';')" ""
listed_rows=$(grep -c . "$scratch/listed")
[ "$listed_rows" -ge 15 ]; report "schema: the list is read ($listed_rows rows)" $?
# both directions have teeth
printf '## Loop-telemetry events\n| `planted_event` | `x.sh` |\n## Next\n| `not_an_event` | `x.sh` |\n' > "$scratch/planted.md"
mkdir -p "${scratch:?}/p/hooks"
printf '#!/bin/bash\n# emit in_a_comment\n( . lib && emit planted_writer "k=v" )\n' > "$scratch/p/hooks/x.sh"
is "schema: a planted event and a planted writer are both seen" "$(listed "$scratch/planted.md");$(writers "$scratch/p")" "planted_event x.sh;planted_writer x.sh"
is "schema: permission_prompt and bg_resume had no writer and are gone" \
    "$(grep -rlE 'permission[_-]prompt|bg[_-]resume' "$plugin/scripts" "$plugin/commands" "$plugin/docs" | tr '\n' ' ')" ""

# --- the row of an ended agent: the branch's head, and whether a remote-tracking ref has it, without a network call --
. "$plugin/lib/config.sh"
. "$plugin/lib/worktree-sweep.sh"
wr="$scratch/agent-repo"; remote="$scratch/remote.git"; terminations_log="$scratch/terminations.jsonl"
git init -q --bare "$remote"
git init -q "$wr"; git -C "$wr" commit -q --allow-empty -m one; one=$(git -C "$wr" rev-parse HEAD)
ended() { : > "$terminations_log"; record_termination "$1" "$2" 0 0; sed -e 's/"ts":"[^"]*",//' "$terminations_log"; }
head_of() { ended /x/agent-1 "$wr/.git" | sed 's/.*"head"/"head"/'; }
is "ended agent: no remote-tracking ref: unknown" "$(ended /x/agent-1 "$wr/.git")" "{\"agent\":\"agent-1\",\"branch\":\"main\",\"commits_ahead\":0,\"dirty_files\":0,\"snapshot\":\"none\",\"head\":\"$one\",\"pushed\":\"unknown\"}"
git -C "$wr" remote add origin "$remote"; git -C "$wr" push -q origin main
is "ended agent: the remote has the head: yes" "$(head_of)" "\"head\":\"$one\",\"pushed\":\"yes\"}"
git -C "$wr" commit -q --allow-empty -m two; two=$(git -C "$wr" rev-parse HEAD)
is "ended agent: a commit that was never pushed: no" "$(head_of)" "\"head\":\"$two\",\"pushed\":\"no\"}"
mv "${remote:?}" "$scratch/gone.git"
is "ended agent: the remote cannot be reached, same answer" "$(head_of)" "\"head\":\"$two\",\"pushed\":\"no\"}"
is "ended agent: git cannot read the worktree: unknown" "$(ended /x/agent-2 "$scratch/nowhere" | sed 's/.*"head"/"head"/')" '"head":"none","pushed":"unknown"}'

if [ "$fail" -eq 0 ]; then
    echo "check-loop-telemetry: ok"
else
    echo "check-loop-telemetry: $fail check(s) FAILED" >&2
    exit 1
fi
