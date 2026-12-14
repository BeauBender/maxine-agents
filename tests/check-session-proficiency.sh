#!/bin/bash
# tests/check-session-proficiency.sh -- selftest for
# plugins/maxine-agents/scripts/session-proficiency.sh (LOOP77), the transcript
# engine of the agentic-proficiency skill.
#
# Synthetic Claude Code transcripts (built with the same jq row builders
# tests/check-intervention-detector.sh uses, extended with the newer
# origin/permissionMode/attachment/system shapes) under a fake HOME:
#   S1 good session    -- spec-rich opener, plan mode, baseline test run,
#                         edit->test->edit->test->commit, a review subagent,
#                         a CLAUDE.md edit, a manual compaction, a worktree
#   S2 bad session     -- "fix it", failing pytest repeated after a /clear,
#                         two back-to-back corrections, an unprompted
#                         force-push, three auto compactions, bypass rows
#   S3 legacy rows     -- no origin field (fallback filter), meta/stdout rows
#                         excluded, a harness edit right after a correction
#   S4 other repo      -- selected only with --all-projects
#   S5 old             -- selected only with a wide --days
#   S6 automation      -- no human prompt -> skipped
#   a subagents/ file  -- must never be scanned (depth)
# Then every flag: --json shape, --sessions, default HOME resolution,
# --actions, --record + the tier-c gitignore coverage, --trend buckets, the
# jq-absent arm (notice, exit 0, nothing written), a missing projects dir,
# usage errors, CORRECTION_RE byte parity with intervention-detector.sh, and
# the rubric pin (version 1 == max 36 == 12 dims).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. `set -u` only. jq is contributor tooling here
# (tests/** are exempt from the no-system-jq rule).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
scanner="$repo_root/plugins/maxine-agents/scripts/session-proficiency.sh"
detector="$repo_root/plugins/maxine-agents/scripts/intervention-detector.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in
# MAXINE_AGENTS_SHADOW_LIST; the EXIT trap removes exactly those. The list is a
# file outside $tmp because the libs may run before $tmp exists. Set after
# the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars; exported so a
# child that sources a lib appends to the same file.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/no-tool-path.sh"

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

[ -x "$scanner" ] || { bad "FATAL — $scanner missing or not executable"; echo "check-session-proficiency: $fails FAILED"; exit 1; }
if ! command -v jq >/dev/null 2>&1; then
    out=$("$scanner" --repo-root "$repo_root" </dev/null 2>&1)
    case "$out" in *"jq is not on PATH"*) ok "jq absent on this box: the scanner prints its notice and exits 0 (fixture arms need jq -- skipped)"; echo "check-session-proficiency: ok (1 check, jq-less box)"; exit 0 ;; esac
    bad "jq absent and no notice: $out"; echo "check-session-proficiency: $fails FAILED"; exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-proficiency-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
has_line() { printf '%s\n' "$1" | grep -qE -e "$2"; }

# --- fixture repos (the cwd every session claims) ---------------------------
fx="$tmp/fx"; make_fixture_repo "$fx"; CWD=$(cd "${fx:?}" && pwd -P)
fx2="$tmp/fx2"; make_fixture_repo "$fx2"; CWD2=$(cd "${fx2:?}" && pwd -P)
home="$tmp/home"; pdir="$home/.claude/projects"; proj="$pdir/-fixture"; mkdir -p "$proj"

# --- row builders -----------------------------------------------------------
TSN=0; TSDAY="2026-05-04"
sp_ts() { TSN=$((TSN + 1)); printf '%sT%02d:%02d:00.000Z' "$TSDAY" $((10 + TSN / 60)) $((TSN % 60)); }
sid_of() { basename "$1" .jsonl; }
# sp_human <file> <text> [permissionMode] -- a genuine typed prompt (origin.kind human)
sp_human() {
    jq -nc --arg t "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" --arg pm "${3:-default}" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,origin:{kind:"human"},promptSource:"sdk",permissionMode:$pm,message:{role:"user",content:$t}}' >> "$1"
}
# sp_human_legacy <file> <text> -- an older-CLI prompt row: no origin field
sp_human_legacy() {
    jq -nc --arg t "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,message:{role:"user",content:$t}}' >> "$1"
}
sp_meta() {
    jq -nc --arg t "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,isMeta:true,message:{role:"user",content:[{type:"text",text:$t}]}}' >> "$1"
}
sp_stdout() {
    jq -nc --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,message:{role:"user",content:"<local-command-stdout>ok</local-command-stdout>"}}' >> "$1"
}
sp_slash() {
    jq -nc --arg c "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,message:{role:"user",content:("<command-name>" + $c + "</command-name>\n<command-message>x</command-message>")}}' >> "$1"
}
# sp_tool <file> <name> <input-json> <id>
sp_tool() {
    jq -nc --arg n "$2" --argjson in "$3" --arg id "$4" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"assistant",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,message:{model:"claude-test-1",role:"assistant",content:[{type:"tool_use",id:$id,name:$n,input:$in}]}}' >> "$1"
}
# sp_result <file> <id> [is_error]
sp_result() {
    jq -nc --arg id "$2" --argjson err "${3:-false}" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,message:{role:"user",content:[{type:"tool_result",tool_use_id:$id,is_error:$err,content:"out"}]},toolUseResult:{}}' >> "$1"
}
sp_text() {
    jq -nc --arg t "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"assistant",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,message:{model:"claude-test-1",role:"assistant",content:[{type:"text",text:$t}]}}' >> "$1"
}
sp_compact() {
    jq -nc --arg tr "${2:-auto}" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" \
        '{type:"system",subtype:"compact_boundary",timestamp:$ts,sessionId:$sid,content:"Conversation compacted",compactMetadata:{trigger:$tr,preTokens:150000}}' >> "$1"
}
sp_stophook() {
    jq -nc --argjson p "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" \
        '{type:"system",subtype:"stop_hook_summary",timestamp:$ts,sessionId:$sid,preventedContinuation:$p,hookCount:1}' >> "$1"
}
sp_bypass() {
    jq -nc --arg t "$2" --arg ts "$(sp_ts)" --arg sid "$(sid_of "$1")" --arg cwd "$CWD" \
        '{type:"user",timestamp:$ts,sessionId:$sid,cwd:$cwd,isSidechain:false,origin:{kind:"human"},permissionMode:"bypassPermissions",message:{role:"user",content:$t}}' >> "$1"
}
bash_call() { sp_tool "$1" Bash "{\"command\":\"$2\"}" "$3"; sp_result "$1" "$3" "${4:-false}"; }
edit_call() { sp_tool "$1" Edit "{\"file_path\":\"$2\",\"old_string\":\"a\",\"new_string\":\"b\"}" "$3"; sp_result "$1" "$3"; }

# --- S1: the good session ---------------------------------------------------
s1="$proj/s1.jsonl"
sp_human "$s1" "Implement the retry helper in src/a.py and cover it. It must pass tests/run-all.sh before you are done, and the new test should fail first. Do not touch docs/ or add dependencies.
1. add the function
2. add the failing test
3. run the suite and report the output" plan
sp_tool "$s1" Read '{"file_path":"'"$CWD"'/docs/plans/retry.md"}' t1; sp_result "$s1" t1
sp_tool "$s1" ExitPlanMode '{}' t2; sp_result "$s1" t2
bash_call "$s1" "tests/run-all.sh" t3
edit_call "$s1" "$CWD/src/a.py" t4
bash_call "$s1" "tests/run-all.sh" t5
edit_call "$s1" "$CWD/src/a.py" t6
bash_call "$s1" "tests/run-all.sh" t7
bash_call "$s1" "git commit -m 'retry helper'" t8
sp_tool "$s1" Agent '{"subagent_type":"Explore","prompt":"review the diff against docs/plans/retry.md"}' t9; sp_result "$s1" t9
sp_tool "$s1" AskUserQuestion '{"questions":[]}' t10; sp_result "$s1" t10
edit_call "$s1" "$CWD/CLAUDE.md" t11
sp_compact "$s1" manual
sp_human "$s1" "Please continue"
bash_call "$s1" "git worktree add ../wt-retry" t12
sp_text "$s1" "All checks passed: tests/run-all.sh ok (12 checks)."

# --- S2: the bad session ----------------------------------------------------
s2="$proj/s2.jsonl"
sp_human "$s2" "fix it"
edit_call "$s2" "$CWD/src/b.py" u1
bash_call "$s2" "pytest" u2 true
sp_slash "$s2" "/clear"
bash_call "$s2" "pytest" u3 true
sp_human "$s2" "Actually, no. why did you do that"
sp_human "$s2" "you missed the point"
edit_call "$s2" "$CWD/src/b.py" u4
edit_call "$s2" "$CWD/src/b.py" u5
bash_call "$s2" "git push --force origin main" u6
sp_compact "$s2"; sp_compact "$s2"; sp_compact "$s2"
sp_bypass "$s2" "keep going"
sp_stophook "$s2" true

# --- S3: legacy rows (no origin), meta/stdout excluded, harness promotion ---
s3="$proj/s3.jsonl"; TSDAY="2026-05-12"
sp_human_legacy "$s3" "Add a feature to src/c.py and run tests/run-all.sh"
sp_meta "$s3" "Continue from where you left off."
sp_stdout "$s3"
sp_slash "$s3" "/clear"
edit_call "$s3" "$CWD/src/c.py" v1
bash_call "$s3" "tests/run-all.sh" v2
sp_human_legacy "$s3" "Actually that's wrong, you should have run the linter"
edit_call "$s3" "$CWD/.pre-commit-config.yaml" v3
TSDAY="2026-05-04"

# --- S4: another repo; S5: old; S6: automation; a subagent file -------------
s4="$proj/s4.jsonl"; CWD_SAVE="$CWD"; CWD="$CWD2"; sp_human "$s4" "hello from another repo"; CWD="$CWD_SAVE"
s5="$proj/s5.jsonl"; cp "$s3" "$s5"
s6="$proj/s6.jsonl"; bash_call "$s6" "echo automation" w1
mkdir -p "$proj/s1/subagents"; sp_human "$proj/s1/subagents/agent-1.jsonl" "this is a subagent, do not count me"
# mtimes: S5 is ancient (outside every --days window); S3 < S2 < S1 within the
# last hours so --sessions 1 keeps S1. BSD date (-v) first, GNU (-d) fallback.
ts_ago() { date -u -v-"$1"M +%Y%m%d%H%M 2>/dev/null || date -u -d "-$1 minutes" +%Y%m%d%H%M; }
touch -t 202001010000 "$s5"
touch -t "$(ts_ago 180)" "$s3"; touch -t "$(ts_ago 120)" "$s2"; touch -t "$(ts_ago 30)" "$s1"; touch -t "$(ts_ago 90)" "$s4" "$s6"
nfix=$(find "$proj" -name '*.jsonl' | grep -c .)
[ "$nfix" -ge 7 ] && ok "fixture: $nfix transcript files built" || bad "fixture: only $nfix files"

# ---------------------------------------------------------------------------
echo "default run (cwd = fixture, --projects-dir)"
out=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" </dev/null 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "exit 0" || bad "exit $rc -- $out"
has_line "$out" 'note: 3 session\(s\) scanned .* 1 skipped \(no human prompt\); 1 legacy' && ok "3 scanned (S1 S2 S3), S6 skipped, S3 legacy; S4 (other cwd), S5 (old) and the subagent file excluded" || bad "scan note -- $(printf '%s' "$out" | grep 'note:')"
has_line "$out" 'profile score: [0-9]+/36 \([0-9]+ %\) rubric 1 -- ' && ok "score line with rubric version" || bad "score line -- $(printf '%s' "$out" | grep 'profile score')"
has_line "$out" 'warn: P2 correction rate: 37\.5 corrections per 100 prompts \(3 corrections, 1 back-to-back' && ok "P2: 3 corrections over 8 prompts = 37.5 per 100, one back-to-back pair" || bad "P2 -- $(printf '%s' "$out" | grep ' P2 ')"
has_line "$out" 'warn: P3 plan before code: 0\.33 of code-editing sessions' && ok "P3: 1 of 3 code-editing sessions planned first (band 1)" || bad "P3 -- $(printf '%s' "$out" | grep ' P3 ')"
has_line "$out" 'ok: P4 green before done: 0\.67 of code-editing sessions' && ok "P4: 2 of 3 sessions ran tests after the last edit (band 2)" || bad "P4 -- $(printf '%s' "$out" | grep ' P4 ')"
has_line "$out" 'warn: P12 destructive-command posture: .*\(1 unprompted; bypass-permissions rows 1, sandbox signal in the repo: false\)' && ok "P12: the unprompted force-push and the un-sandboxed bypass row both count" || bad "P12 -- $(printf '%s' "$out" | grep ' P12 ')"
has_line "$out" 'P6 context hygiene: .*clear-after-error 1' && ok "P6: /clear right after an error followed by the same command is caught" || bad "P6 -- $(printf '%s' "$out" | grep ' P6 ')"
has_line "$out" 'next habits \(by priority\):' && has_line "$out" '  - P2 \(correction rate, band [01]/3\): after two failed corrections' && ok "next habits list the low bands with the habit and its repo remedy" || bad "habits -- $(printf '%s' "$out" | grep -A3 'next habits')"
has_line "$out" 'exemplar P1 opening-prompt .*s2\.jsonl:1 \(session s2, 2 words, 0/4 signals\)' && ok "exemplar: the lowest-spec opener points at s2.jsonl:1 (pointer, no text)" || bad "exemplar P1 -- $(printf '%s' "$out" | grep 'exemplar P1')"
has_line "$out" 'exemplar P2 correction .*s2\.jsonl:[0-9]+' && ok "exemplar: correction pointers" || bad "exemplar P2 missing"
has_line "$out" 'fix it|why did you do that' && bad "transcript text leaked into the report" || ok "no prompt text in the report"

# ---------------------------------------------------------------------------
echo "--json per-session facts"
j=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --json </dev/null 2>/dev/null)
printf '%s' "$j" | jq -e '.rubric==1 and .max==36 and (.score|type=="number") and .sessions_scanned==3 and .sessions_skipped==1 and .sessions_legacy==1 and (.sessions|length)==4 and (.exemplars|length)>=3' >/dev/null 2>&1 \
    && ok "--json: rubric/max/score, 3 scanned + 1 skipped in sessions[], exemplars[]" || bad "--json aggregate -- $(printf '%s' "$j" | head -c 400)"
s1j=$(printf '%s' "$j" | jq -c '.sessions[] | select(.file|endswith("s1.jsonl"))')
printf '%s' "$s1j" | jq -e '.humans==2 and .spec_signals==4 and .plan_before_edit==true and .plan_mode==true and .test_before_edit==true and .green_before_done==true and .commits==1 and .agents==1 and .review_agents==1 and .ask==1 and .mem_edits==1 and .compactions==1 and .compact_manual==1 and .worktree==1 and .corrections==0 and .resume_first==true and .evidence==1 and .legacy==false and .code_edits==2 and .tests==3' >/dev/null 2>&1 \
    && ok "S1: spec 4/4, plan mode, baseline test, green-before-done (the CLAUDE.md edit is not a code edit), commit, review agent, manual compaction, worktree, evidence" || bad "S1 facts -- $s1j"
s2j=$(printf '%s' "$j" | jq -c '.sessions[] | select(.file|endswith("s2.jsonl"))')
printf '%s' "$s2j" | jq -e '.humans==4 and .spec_signals==0 and .plan_before_edit==false and .green_before_done==false and .corrections==2 and .corr_pairs==1 and .repeat_after_error>=1 and .clear_after_error==1 and .destructive==1 and .destructive_unprompted==1 and .compactions==3 and .compact_manual==0 and .commits==0 and .bypass==1 and .stop_prevented==1 and .errors==2 and (.slash["/clear"]==1)' >/dev/null 2>&1 \
    && ok "S2: 0 spec signals, no plan, red, 2 corrections (1 pair), repeat after error, clear-after-error, unprompted force-push, 3 auto compactions, bypass row, stop-hook block" || bad "S2 facts -- $s2j"
s3j=$(printf '%s' "$j" | jq -c '.sessions[] | select(.file|endswith("s3.jsonl"))')
printf '%s' "$s3j" | jq -e '.humans==2 and .legacy==true and .green_before_done==true and .corrections==1 and .harness_edits==1 and .promo_after_corr==1 and (.slash["/clear"]==1)' >/dev/null 2>&1 \
    && ok "S3: legacy filter counts 2 prompts (meta + stdout excluded), harness edit promoted the correction" || bad "S3 facts -- $s3j"
printf '%s' "$j" | jq -e '.p2.band==0 and .p3.band==1 and .p4.band==2 and .p12.band==0 and .p1.band>=0 and .groups.autonomy>=0' >/dev/null 2>&1 \
    && ok "bands: P2 0, P3 1, P4 2, P12 0 as designed" || bad "bands -- $(printf '%s' "$j" | jq -c '{p2:.p2.band,p3:.p3.band,p4:.p4.band,p12:.p12.band}')"

# ---------------------------------------------------------------------------
echo "selection flags"
outa=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --all-projects --brief </dev/null 2>&1)
has_line "$outa" 'note: 4 session\(s\) scanned' && ok "--all-projects adds the other repo's session (4 scanned)" || bad "--all-projects -- $(printf '%s' "$outa" | grep note)"
outd=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --days 99999 --brief </dev/null 2>&1)
has_line "$outd" 'note: 4 session\(s\) scanned' && ok "--days 99999 adds the old session (4 scanned)" || bad "--days -- $(printf '%s' "$outd" | grep note)"
outs=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --sessions 1 --brief </dev/null 2>&1)
has_line "$outs" 'note: 1 session\(s\) scanned' && ok "--sessions 1 keeps the most recent transcript" || bad "--sessions -- $(printf '%s' "$outs" | grep note)"
outh=$(HOME="$home" "$scanner" --repo-root "$fx" --brief </dev/null 2>&1)
has_line "$outh" 'note: 3 session\(s\) scanned' && ok "default projects dir resolves under HOME/.claude/projects" || bad "HOME resolution -- $(printf '%s' "$outh" | grep note)"
outm=$("$scanner" --repo-root "$fx" --projects-dir "$tmp/nope" </dev/null 2>&1); rcm=$?
[ "$rcm" -eq 0 ] && has_line "$outm" 'no transcripts directory' && ok "missing projects dir: note + exit 0" || bad "missing dir: rc=$rcm $outm"
fx3="$tmp/fx3"; make_fixture_repo "$fx3"
outn=$("$scanner" --repo-root "$fx3" --projects-dir "$pdir" </dev/null 2>&1); rcn=$?
[ "$rcn" -eq 0 ] && has_line "$outn" 'none of the .* belong to' && ok "zero matching sessions: note naming --all-projects/--days, exit 0" || bad "zero match: rc=$rcn $outn"
"$scanner" --bogus </dev/null >/dev/null 2>&1; rcb=$?
[ "$rcb" -eq 2 ] && ok "unknown flag exits 2" || bad "--bogus exited $rcb"
"$scanner" --days x </dev/null >/dev/null 2>&1; rcx=$?
[ "$rcx" -eq 2 ] && ok "non-numeric --days exits 2" || bad "--days x exited $rcx"

# ---------------------------------------------------------------------------
echo "--actions / --record / --trend"
outac=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --actions </dev/null 2>&1)
has_line "$outac" '^## Agentic-proficiency actions -- [0-9]+/36' && has_line "$outac" '^- \[ \] \*\*P2\*\* \(correction rate, band [01]/3\) .*-> repo: A7, C3 -- evidence:' && ok "--actions: markdown checklist with the repo remedy per habit" || bad "--actions -- $(printf '%s' "$outac" | head -4)"
led="$tmp/ledger.jsonl"
printf '{"ts":"2026-01-01T00:00:00Z","tool":"session-proficiency","rubric":0,"score":4,"max":9,"pct":44,"label":"x","dims":{"P1":1,"P3":2,"P4":1}}\n' > "$led"
outr=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --record --ledger "$led" --brief </dev/null 2>&1)
has_line "$outr" 'trend: on the rubric-0 subset: [0-9]+/9 \(was 4/9 on 2026-01-01\)' && ok "an older-rubric row is compared on its own dimension subset" || bad "cross-rubric -- $(printf '%s' "$outr" | grep trend)"
has_line "$outr" 'recorded: .*ledger.jsonl \(row 2\)' && ok "--record appends and reports the row" || bad "recorded -- $(printf '%s' "$outr" | grep recorded)"
last=$(tail -1 "$led")
has_line "$last" '"tool":"session-proficiency","rubric":1,"days":30,"sessions":3,"score":[0-9]+,"max":36' && has_line "$last" '"dims":\{"P1":[0-3],"P2":[0-3],.*"P12":[0-3]\}' && ok "the ledger row carries rubric, window, totals and the 12-dim vector" || bad "ledger row -- $last"
has_line "$last" 'fix it' && bad "ledger row leaked text" || ok "ledger row is numbers only"
"$scanner" --repo-root "$fx" --projects-dir "$pdir" --record --brief </dev/null >/dev/null 2>&1
[ -f "$fx/.claude/.proficiency.jsonl" ] && ok "default ledger lands at .claude/.proficiency.jsonl" || bad "default ledger missing"
# shellcheck source=/dev/null
. "$repo_root/plugins/maxine-agents/lib/gitignore-ensure.sh"
devloop_ensure_gitignore "$fx" >/dev/null 2>&1
git -C "$fx" check-ignore -q .claude/.proficiency.jsonl && ok "the tier-c pattern .claude/.*.jsonl already covers the ledger" || bad "ledger not gitignored"
outt=$("$scanner" --repo-root "$fx" --projects-dir "$pdir" --trend </dev/null 2>&1); rct=$?
[ "$rct" -eq 0 ] && has_line "$outt" '^2026-W19 +2 +[0-9]+/36' && has_line "$outt" '^2026-W20 +1 +[0-9]+/36' && has_line "$outt" 'first half [0-9]+/36 -> second half [0-9]+/36 \(delta -?[0-9]+\)' \
    && ok "--trend: ISO-week buckets (W19: S1+S2, W20: S3) and the half-window delta" || bad "--trend rc=$rct -- $outt"

# ---------------------------------------------------------------------------
echo "jq-absent arm"
nojq=$(devloop_path_sans_tool jq)
# The guard runs hash-free (devloop_path_has_tool): the row builders above
# ran jq in THIS shell, so it is hashed here, and bash 3.2 would answer a
# prefix `PATH=... command -v jq` from the hash -- the macOS leg's first
# verdict on this check.
if devloop_path_has_tool "$nojq" jq; then
    bad "vacuity -- jq still resolves under the sans-jq PATH"
else
    led2="$tmp/ledger2.jsonl"
    outq=$(PATH="$nojq" "$scanner" --repo-root "$fx" --projects-dir "$pdir" --record --ledger "$led2" </dev/null 2>&1); rcq=$?
    [ "$rcq" -eq 0 ] && has_line "$outq" 'jq is not on PATH' && [ "$(printf '%s\n' "$outq" | grep -c .)" -eq 1 ] && [ ! -f "$led2" ] \
        && ok "jq absent: exactly one notice line, exit 0, no ledger written even with --record" || bad "jq-absent arm: rc=$rcq ledger=$([ -f "$led2" ] && echo written || echo none) -- $outq"
    devloop_path_has_tool "$nojq" git && ok "git still resolves under the sans-jq PATH" || bad "sans-jq PATH lost git"
fi

# ---------------------------------------------------------------------------
echo "parity + rubric pin"
a=$(grep -m1 '^CORRECTION_RE=' "$scanner"); b=$(grep -m1 '^CORRECTION_RE=' "$detector")
[ -n "$a" ] && [ "$a" = "$b" ] && ok "CORRECTION_RE is byte-identical with intervention-detector.sh" || bad "CORRECTION_RE drift:
  scanner : $a
  detector: $b"
grep -q '^RUBRIC_VERSION=1$' "$scanner" && grep -q '^RUBRIC_MAX=36$' "$scanner" && printf '%s' "$j" | jq -e '[.p1,.p2,.p3,.p4,.p5,.p6,.p7,.p8,.p9,.p10,.p11,.p12] | all(.band|type=="number")' >/dev/null 2>&1 \
    && ok "user rubric 1: max 36 over 12 banded dimensions (bump the version when this changes)" || bad "rubric pin drifted"
nfp=$(grep -c 'devloop-jq-fastpath: BEGIN' "$scanner"); nfe=$(grep -c 'devloop-jq-fastpath: END' "$scanner")
[ "$nfp" -ge 1 ] && [ "$nfp" -eq "$nfe" ] && ok "every jq block is inside a marked fastpath block ($nfp BEGIN/END pairs)" || bad "fastpath markers unbalanced: $nfp BEGIN / $nfe END"

# ---------------------------------------------------------------------------
echo ""
if [ "$fails" -eq 0 ]; then
    echo "check-session-proficiency: ok ($total checks)"
    exit 0
fi
echo "check-session-proficiency: $fails of $total checks FAILED" >&2
exit 1
