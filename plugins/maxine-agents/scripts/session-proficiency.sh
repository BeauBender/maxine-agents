#!/bin/bash
# scripts/session-proficiency.sh -- score the USER's agentic-coding practices from the Claude Code session transcripts on this machine,
# and name the next habit (and the repo-side mechanism that would enforce it). Twelve dimensions, each banded 0..3 (36 points, user
# rubric version 1), in seven groups: specification (P1 opening-prompt spec quality, P2 corrections), planning (P3 plan-before-code),
# verification (P4 green-before-done, P5 commit cadence), context (P6 hygiene), delegation (P7 subagents, P8 parallelism), memory (P9
# promotion of corrections into rules and tools), autonomy (P10 stretch, P11 error handling, P12 safety); each is documented in
# docs/agentic-mechanisms/user-practices.md under the SAME stable ids.
# Privacy: reads transcripts, writes nothing except the one ledger row --record asks for. The report carries aggregates and file:line
# POINTERS to the user's own prompts, never prompt text. Sessions are selected by the transcript's own `cwd` against --repo-root
# (default: this repo), so another project's sessions are never read unless --all-projects says so. claude.ai/code sessions are
# invisible here; the report says so when nothing matches.
#
# Usage: session-proficiency.sh [--repo-root PATH] [--projects-dir PATH]
#            [--all-projects] [--days N] [--sessions N] [--exemplars N]
#            [--json | --actions | --brief] [--record [--ledger PATH]] [--trend]
#   --projects-dir  where Claude Code keeps transcripts (default $HOME/.claude/projects)
#   --all-projects  ignore the cwd match; score every session on the machine
#   --days N        only transcripts modified in the last N days (default 30)
#   --sessions N    keep the N most recently modified (default 25; 0 = all)
#   --exemplars N   pointers per kind (default 3; 0 disables)
#   --json          one JSON object: the aggregate, sessions[], exemplars[]
#   --actions       next habits as a markdown checklist (each with its repo remedy)
#   --brief         the score line, group scores and next habits only
#   --record        append {ts, rubric, score, max, pct, label, dims{}} to
#                   .claude/.proficiency.jsonl (or --ledger PATH); numbers only
#   --trend         bucket sessions by ISO week (month when --days >= 120),
#                   score each bucket under the current rubric, and compare
#                   the first half of the window with the second
#
# Exit contract, in prose: 0 always -- including when jq is absent (one
# notice line, nothing scanned, nothing written), when the projects dir is
# missing, and when zero sessions match. Only a usage error exits 2.
#
# jq: every transcript read runs inside a marked devloop-jq-fastpath block (tests/check-no-system-jq.sh's sanctioned accelerator for
# transcript JSONL); no awk fallback: this is coaching telemetry, not a gate.
# bash-3.2-safe; every case inside a $( ) uses balanced (pattern) arms; paths compared physically (pwd -P). BSD-safe: stat -f fallback, no date -d.
set -u

RUBRIC_VERSION=1
RUBRIC_MAX=36

_sp_dir=$(cd "$(dirname "$0")" && pwd)
_sp_self="$_sp_dir/$(basename "$0")"
_sp_lib_dir=$(cd "$_sp_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_sp_lib_dir/config.sh"

usage() {
    sed -n '/^# Usage:/,/^# Exit contract/p' "$_sp_self" | sed '$d' | sed 's/^# \{0,1\}//' >&2
    exit 2
}

repo_root=""; projects_dir=""; all_projects=false; days=30; max_sessions=25; exemplars=3
mode="report"; do_record=false; ledger=""; do_trend=false
while [ $# -gt 0 ]; do
    case "$1" in
        --repo-root) [ -n "${2:-}" ] || usage; repo_root="$2"; shift 2 ;;
        --projects-dir) [ -n "${2:-}" ] || usage; projects_dir="$2"; shift 2 ;;
        --all-projects) all_projects=true; shift ;;
        --days) [ -n "${2:-}" ] || usage; days="$2"; shift 2 ;;
        --sessions) [ -n "${2:-}" ] || usage; max_sessions="$2"; shift 2 ;;
        --exemplars) [ -n "${2:-}" ] || usage; exemplars="$2"; shift 2 ;;
        --json) mode="json"; shift ;;
        --actions) mode="actions"; shift ;;
        --brief) mode="brief"; shift ;;
        --record) do_record=true; shift ;;
        --ledger) [ -n "${2:-}" ] || usage; ledger="$2"; shift 2 ;;
        --trend) do_trend=true; shift ;;
        -h|--help) usage ;;
        *) echo "session-proficiency: unknown argument: $1" >&2; usage ;;
    esac
done
case "$days" in (''|*[!0-9]*) usage ;; esac
case "$max_sessions" in (''|*[!0-9]*) usage ;; esac
case "$exemplars" in (''|*[!0-9]*) usage ;; esac

[ -n "$repo_root" ] || repo_root=$(_devloop_repo_root 2>/dev/null || git rev-parse --show-toplevel 2>/dev/null || pwd)
[ -d "$repo_root" ] || { echo "session-proficiency: no such directory: $repo_root" >&2; exit 2; }
repo_root=$(cd "$repo_root" && pwd -P)
[ -n "$projects_dir" ] || projects_dir="${HOME:-/nonexistent}/.claude/projects"
[ -n "$ledger" ] || ledger="$repo_root/.claude/.proficiency.jsonl"

# devloop-jq-fastpath: BEGIN -- accelerator-tier jq (tests/check-no-system-jq.sh-
# sanctioned): this script parses Claude Code TRANSCRIPT JSONL -- neither this
# plugin's config (devloop_config) nor Issues-plane data (gh --jq). Absent jq
# it prints one notice line and exits 0; there is no awk fallback because this
# is coaching telemetry, not a load-bearing gate. The skill relays the notice.
command -v jq >/dev/null 2>&1 || { echo "[proficiency] note: jq is not on PATH -- transcript scoring needs jq (brew install jq / apt install jq); nothing was scanned"; exit 0; }
# devloop-jq-fastpath: END

if [ ! -d "$projects_dir" ]; then
    echo "[proficiency] note: no transcripts directory at $projects_dir -- nothing to scan (sessions run on claude.ai/code live on their own container)"
    exit 0
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/session-proficiency.XXXXXX") || exit 2
trap 'rm -rf "$scratch"' EXIT

_sp_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
_sp_json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n'; }

# =============================================================================
# Session selection: main transcripts only (depth 2 -- <sid>/subagents/ and
# tool-results/ sit deeper), modified within --days, matched by their own cwd.
# =============================================================================
sel="$scratch/selected.tsv"   # mtime <TAB> path
: > "$sel"
cand=$(find "$projects_dir" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -mtime -"$days" 2>/dev/null)
for f in $cand; do
    if [ "$all_projects" != "true" ]; then
        cwd=$(head -n 20 "$f" 2>/dev/null | grep -o '"cwd":"[^"]*"' | head -1 | cut -d'"' -f4)
        [ -n "$cwd" ] || continue
        cwd_p=$(cd "$cwd" 2>/dev/null && pwd -P)
        if [ -n "$cwd_p" ]; then
            case "$cwd_p" in ("$repo_root"|"$repo_root"/*) ;; (*) continue ;; esac
        else
            [ "$cwd" = "$repo_root" ] || continue
        fi
    fi
    printf '%s\t%s\n' "$(_sp_mtime "$f")" "$f" >> "$sel"
done
sort -rn "$sel" > "$sel.sorted"
if [ "$max_sessions" -gt 0 ]; then head -n "$max_sessions" "$sel.sorted" > "$sel"; else cp "$sel.sorted" "$sel"; fi
nsel=$(grep -c . "$sel" 2>/dev/null | tr -d ' ')
ncand=$(printf '%s\n' "$cand" | grep -c . | tr -d ' ')
if [ "$nsel" -eq 0 ]; then
    if [ "$all_projects" = "true" ]; then
        echo "[proficiency] note: no transcripts modified in the last $days day(s) under $projects_dir"
    else
        echo "[proficiency] note: none of the $ncand transcript(s) modified in the last $days day(s) belong to $repo_root -- sessions run on claude.ai/code live on their own container; try --all-projects or --days"
    fi
    exit 0
fi

# =============================================================================
# Regex constants (jq / Oniguruma syntax; passed with --arg).
# =============================================================================
# CORRECTION_RE is a byte-identical copy of scripts/intervention-detector.sh's
# (tests/check-session-proficiency.sh asserts the parity) so "a correction"
# means the same thing in the nudge and in the score.
CORRECTION_RE="actually|no,|no\.|you should have|why did you|why is|that's (wrong|not right|the gap|the issue|the problem)|seems (wrong|off|incorrect)| -> |prevent this|don't do that|is that (correct|right)|it looks like you|shouldn't|forgot|you missed"
TEST_RE='(^|[\s;&|(])(\./|bash |sh |/bin/bash |python3? -m )?([A-Za-z0-9_./-]*/)?(run-all\.sh|run-tests?\.sh|test\.sh|check-[A-Za-z0-9-]+\.sh|pytest|npm (test|run test)|yarn test|pnpm test|bun test|go test|cargo test|swift test|xcodebuild[^\n]* test|make (test|check)|bats|rspec|phpunit|dotnet test|gradlew? test|mvn test|ctest|tox|nox|jest|vitest|mocha|mix test|deno test)(\s|$)'
PLAN_FILE_RE='(/\.claude/plans/|/docs/plans/|(^|/)plans/|(^|/)(PLAN|PLANS|IMPLEMENTATION_PLAN|PROGRESS|progress|claude-progress|TODO|todo|NOTES|notes|research|plan|spec|SPEC)[A-Za-z0-9_-]*\.(md|txt)$)'
MEMORY_FILE_RE='((^|/)(CLAUDE|AGENTS|MEMORY)\.md$|(^|/)CLAUDE\.local\.md$|/\.claude/(rules|memory|skills|commands|agents)/|/skills/[^/]+/SKILL\.md$|/memory/[^/]+\.md$|/\.claude/settings\.json$|/hooks/hooks\.json$)'
CONFIG_FILE_RE='((^|/)\.pre-commit-config\.yaml$|(^|/)(\.eslintrc|eslint\.config|\.prettierrc|ruff\.toml|\.flake8|\.swiftlint\.yml|\.shellcheckrc|\.editorconfig|\.golangci)|(^|/)\.github/workflows/|(^|/)\.gitignore$|(^|/)\.worktreeinclude$)'
HARNESS_FILE_RE='((^|/)\.pre-commit-config\.yaml$|(^|/)(\.eslintrc|eslint\.config|\.prettierrc|ruff\.toml|\.flake8|\.swiftlint\.yml|\.shellcheckrc|\.editorconfig|\.golangci)|(^|/)hooks/[^/]+\.sh$|(^|/)(tests?|spec|__tests__)/[^/]+|[._-](test|spec)\.[a-z]+$|(^|/)scripts/[^/]+\.(sh|py|js|ts)$|(^|/)\.github/workflows/)'
DESTRUCTIVE_RE='(git push[^|;&\n]* (-f|--force)(\s|$)|git reset --hard|git checkout -- \.|git clean -[a-zA-Z]*f|git branch -D|--no-verify|rm -[a-zA-Z]*r[a-zA-Z]* +(?!/tmp/|/private/tmp/|\$|"\$))'
TEST_FILE_RE='((^|/)(tests?|spec|__tests__)/|[._-](test|spec)\.[a-z]+$)'
SPEC_VERIFY_RE='(test|verif|assert|acceptance|should (pass|fail)|green|expect|must)'
SPEC_PATH_RE='([A-Za-z0-9_./-]+\.(md|sh|py|ts|tsx|js|swift|go|rs|json|ya?ml|toml)|(^|\s)@[A-Za-z0-9_./-]+)'
SPEC_CONSTRAINT_RE='(don.t|do not|never|only|out of scope|not in scope|constraint|must not|avoid|no new)'
SPEC_STEPS_RE='(^|\n)\s*([0-9]+[.)]|[-*]) '
BROWSER_RE='browser|playwright|puppeteer|screenshot|chrome|selenium|cypress'
gate=$(devloop_config gate.test 2>/dev/null || true)
gate=${gate%% *}
sandbox=false
{ [ -d "$repo_root/.devcontainer" ] || { [ -f "$repo_root/.claude/settings.json" ] && grep -q '"sandbox"' "$repo_root/.claude/settings.json"; } || { [ -f "$repo_root/.mcp.json" ] && grep -q container-use "$repo_root/.mcp.json"; }; } && sandbox=true

# =============================================================================
# One streaming jq pass per transcript -> one JSON object per session.
# =============================================================================
# devloop-jq-fastpath: BEGIN -- same accelerator-tier justification as the
# probe above; jq is known present here.
read -r -d '' SP_JQ <<'JQEOF'
def txt: (.message.content // "") as $c
  | (if ($c|type) == "string" then $c
     elif ($c|type) == "array" then (if any($c[]?; .type == "tool_result") then "" else ([$c[]? | select(.type == "text") | .text] | join("\n")) end)
     else "" end)
  | gsub("<system-reminder>[\\s\\S]*?</system-reminder>"; "");
def is_human: (.type == "user") and ((.isSidechain // false) | not)
  and (if $aware then ((.origin.kind? // "") == "human")
       else ((.origin? == null) and ((.isMeta // false) | not) and ((.isCompactSummary // false) | not)) end)
  and (txt | test("[^\\s]"))
  and ((txt | sub("^\\s+"; "")) | test("^<(task-notification|local-command-stdout|local-command-caveat|command-name|system-reminder)") | not)
  and ((txt | sub("^\\s+"; "")) | test("^\\[Request interrupted") | not);
def is_slash: (.type == "user") and ((.message.content | type) == "string") and (.message.content | test("<command-name>"));
def strip_heredocs: gsub("<<-?['\"]?(?<d>[A-Za-z_][A-Za-z0-9_]*)['\"]?[^\n]*\n[\\s\\S]*?\n\\k<d>(\n|$)"; "\n");
def tool_uses: [.message.content[]? | select(.type == "tool_use")];
def results: [.message.content[]? | select(.type == "tool_result")];
reduce (inputs | (fromjson? // empty)) as $r (
  {file: $file, session: "", cwd: "", started: null, ended: null, lines: 0, humans: 0, stretch: 0, stretches: [],
   tools: 0, calls_since_human: 0, first_prompt_line: null, first_prompt_words: 0, spec_signals: 0, spec_v: 0, spec_p: 0, spec_c: 0, spec_s: 0,
   ask_before_edit: 0, corrections: 0, corr_lines: [], last_was_corr: false, corr_pairs: 0, corr_at: null, corr_since_clear: 0,
   code_edits: 0, plan_writes: 0, first_code_edit_at: null, last_code_edit_at: null, tests: 0, last_test_at: null, test_before_edit: false,
   test_file_edits: 0, plan_before_edit: false, plan_mode: false, exitplan: 0, compactions: 0, compact_manual: 0, pre_tokens: [], clears: 0,
   compacts_cmd: 0, slash: {}, clear_after_error: 0, clear_pending: false, last_err_at: null, last_err_cmd: "", agents: 0, agent_types: {},
   review_agents: 0, ask: 0, tasks: 0, trackers: 0, commits: 0, diffs: 0, destructive: 0, destructive_unprompted: 0, destructive_lines: [],
   bypass: 0, results: 0, errors: 0, repeat_after_error: 0, last_bash_id: "", last_bash_cmd: "", mem_edits: 0, harness_edits: 0,
   promo_after_corr: 0, resume_first: false, skills: 0, stop_prevented: 0, worktree: 0, browser: 0, models: {}, versions: {},
   interrupts: 0, evidence: 0, last_text: ""};
  .lines += 1
  | (if ($r.timestamp? // null) != null then (.started //= $r.timestamp) | .ended = $r.timestamp else . end)
  | (if ($r.sessionId? // "") != "" then .session = $r.sessionId else . end)
  | (if .cwd == "" and ($r.cwd? // "") != "" then .cwd = $r.cwd else . end)
  | (if ($r.version? // "") != "" then .versions[$r.version] += 1 else . end)
  | (if $r.type == "user" and (($r | txt) | sub("^\\s+"; "") | test("^\\[Request interrupted")) then .interrupts += 1 else . end)
  | (if ($r | is_human) then
       ($r | txt) as $t
       | .humans += 1 | .stretches += [.stretch] | .stretch = 0 | .calls_since_human = 0
       | (if .first_prompt_line == null then
            .first_prompt_line = .lines
            | .first_prompt_words = ($t | [scan("\\S+")] | length)
            | .spec_v = (if ($t | test($specv; "i")) then 1 else 0 end)
            | .spec_p = (if ($t | test($specp)) then 1 else 0 end)
            | .spec_c = (if ($t | test($specc; "i")) then 1 else 0 end)
            | .spec_s = (if ($t | test($specs)) then 1 else 0 end)
            | .spec_signals = (.spec_v + .spec_p + .spec_c + .spec_s)
          else . end)
       | (if ($t | test($corr; "i")) then
            .corrections += 1 | .corr_lines += [.lines] | .corr_at = .tools | .corr_since_clear += 1
            | (if .last_was_corr then .corr_pairs += 1 else . end) | .last_was_corr = true
          else .last_was_corr = false end)
     elif ($r | is_slash) then
       (($r.message.content | capture("<command-name>(?<n>/[^<]+)</command-name>") | .n) // "?") as $n
       | .slash[$n] += 1
       | (if $n == "/clear" then
            .clears += 1 | .corr_since_clear = 0 | .last_was_corr = false
            | (if .last_err_at != null and (.tools - .last_err_at) <= 2 then .clear_pending = true else . end)
          elif ($n | startswith("/compact")) then .compacts_cmd += 1 else . end)
     else . end)
  | (if $r.type == "user" and ($r.permissionMode? // "") == "plan" and .first_code_edit_at == null then .plan_mode = true | .plan_before_edit = true else . end)
  | (if $r.type == "user" and ($r.permissionMode? // "") == "bypassPermissions" then .bypass += 1 else . end)
  | (if $r.type == "user" then
       ($r | results) as $res
       | .results += ($res | length)
       | .errors += ([$res[] | select(.is_error == true)] | length)
       | (if any($res[]; .is_error == true and .tool_use_id == $s_last_bash_id) then . else . end)
       | (. as $st | if any($res[]; .is_error == true and .tool_use_id == $st.last_bash_id) then .last_err_at = .tools | .last_err_cmd = .last_bash_cmd else . end)
     else . end)
  | (if $r.type == "assistant" then
       (($r.message.model? // "") as $m | if $m != "" then .models[$m] += 1 else . end)
       | (($r | [.message.content[]? | select(.type == "text") | .text] | join(" ")) as $tx | if ($tx | length) > 0 then .last_text = $tx else . end)
       | reduce ($r | tool_uses[]) as $tu (.;
           .tools += 1 | .stretch += 1 | .calls_since_human += 1
           | ($tu.name // "") as $n | ($tu.input // {}) as $in
           | if $n == "Bash" then
               (($in.command // "") as $cmdraw | ($cmdraw | strip_heredocs) as $cmd
               | (if ($cmd | test($testre; "i")) or ($gate != "" and ($cmd | contains($gate))) then
                    .tests += 1 | .last_test_at = .tools | (if .first_code_edit_at == null then .test_before_edit = true else . end)
                  else . end)
               | (if ($cmd | test("(^|[^a-z])git commit([^a-z]|$)")) then .commits += 1 else . end)
               | (if ($cmd | test("(^|[^a-z])(git diff|gh pr diff)")) then .diffs += 1 else . end)
               | (if ($cmd | test($destre)) then .destructive += 1 | .destructive_lines += [.lines] | (if .calls_since_human > 2 then .destructive_unprompted += 1 else . end) else . end)
               | (if .last_err_cmd != "" and $cmdraw == .last_err_cmd then .repeat_after_error += 1 | (if .clear_pending then .clear_after_error += 1 | .clear_pending = false else . end) else . end)
               | (if ($cmd | test("git worktree")) then .worktree += 1 else . end)
               | (if ($cmd | test("kanban\\.sh|claim-card\\.sh|(^|[^a-z])bd (create|update|close|ready)|gh issue")) then .trackers += 1 else . end)
               | (if .tools <= 5 and (($cmd | test($testre; "i")) or ($cmd | test($planre))) then .resume_first = true else . end)
               | .last_bash_id = ($tu.id // "") | .last_bash_cmd = $cmdraw)
             elif ($n == "Edit" or $n == "Write" or $n == "MultiEdit" or $n == "NotebookEdit") then
               (($in.file_path // $in.notebook_path // "") as $fp
               | (if ($fp | test($planre)) then .plan_writes += 1 | (if .first_code_edit_at == null then .plan_before_edit = true else . end)
                  elif ($fp | test($memre)) or ($fp | test($configre)) then .
                  else .code_edits += 1 | (.first_code_edit_at //= .tools) | .last_code_edit_at = .tools end)
               | (if ($fp | test($memre)) then .mem_edits += 1 | (if .corr_at != null and (.tools - .corr_at) <= 30 then .promo_after_corr += 1 | .corr_at = null else . end) else . end)
               | (if ($fp | test($harnessre)) then .harness_edits += 1 | (if .corr_at != null and (.tools - .corr_at) <= 30 then .promo_after_corr += 1 | .corr_at = null else . end) else . end)
               | (if ($fp | test($testfile)) then .test_file_edits += 1 else . end))
             elif $n == "Read" then (if .tools <= 5 and (($in.file_path // "") | test($planre)) then .resume_first = true else . end)
             elif ($n == "EnterPlanMode" or $n == "ExitPlanMode") then .exitplan += 1 | (if .first_code_edit_at == null then .plan_before_edit = true else . end)
             elif ($n == "Agent" or $n == "Task") then
               .agents += 1 | (($in.subagent_type // "unknown") as $st | .agent_types[$st] += 1)
               | (if (($in.prompt // "") | test("review|diff|plan"; "i")) then .review_agents += 1 else . end)
             elif $n == "AskUserQuestion" then .ask += 1 | (if .first_code_edit_at == null then .ask_before_edit += 1 else . end)
             elif ($n == "TaskCreate" or $n == "TaskUpdate" or $n == "TodoWrite") then .tasks += 1
             elif $n == "Skill" then .skills += 1
             elif $n == "EnterWorktree" then .worktree += 1
             elif ($n | test($browserre; "i")) then .browser += 1
             else . end)
     else . end)
  | (if $r.type == "system" then
       (if ($r.subtype? // "") == "compact_boundary" then
          .compactions += 1
          | (if ($r.compactMetadata.trigger? // "") == "manual" then .compact_manual += 1 else . end)
          | .pre_tokens += [($r.compactMetadata.preTokens? // 0)]
        elif ($r.subtype? // "") == "stop_hook_summary" and ($r.preventedContinuation? // false) then .stop_prevented += 1
        else . end)
     else . end)
  | (if $r.type == "attachment" and (($r.attachment.type? // "") | IN("plan_mode", "plan_mode_exit")) and .first_code_edit_at == null then .plan_before_edit = true else . end)
)
| .stretches += [.stretch]
| (.stretches | sort) as $st | ($st | length) as $n
| .stretch_median = (if $n > 0 then $st[($n / 2 | floor)] else 0 end)
| .stretch_p90 = (if $n > 0 then ((($n * 0.9) | floor) as $i | $st[(if $i >= $n then $n - 1 else $i end)]) else 0 end)
| .stretch_max = (if $n > 0 then $st[$n - 1] else 0 end)
| .green_before_done = (.code_edits > 0 and .tests > 0 and .last_test_at != null and .last_code_edit_at != null and .last_test_at > .last_code_edit_at)
| .duration_s = (if .started != null and .ended != null then (((.ended | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) - (.started | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)) | floor) else 0 end)
| .evidence = (if .tests > 0 and (.last_text | test("pass|ok|fail|exit 0|green|all checks"; "i")) then 1 else 0 end)
| .skipped = (if .humans == 0 then "no-human-prompt" else "" end)
| .legacy = ($aware | not)
| del(.last_text, .clear_pending, .last_bash_id, .last_bash_cmd, .last_err_cmd, .last_err_at, .last_was_corr, .corr_at, .calls_since_human, .stretch)
JQEOF
sessions="$scratch/sessions.jsonl"
: > "$sessions"
while IFS='	' read -r _mt f; do
    [ -n "$f" ] || continue
    aware=false
    grep -qE '"origin": ?\{"kind": ?"human"' "$f" 2>/dev/null && aware=true
    jq -c -R -n --arg file "$f" --argjson aware "$aware" --arg corr "$CORRECTION_RE" --arg testre "$TEST_RE" --arg gate "$gate" \
        --arg planre "$PLAN_FILE_RE" --arg memre "$MEMORY_FILE_RE" --arg harnessre "$HARNESS_FILE_RE" --arg destre "$DESTRUCTIVE_RE" \
        --arg testfile "$TEST_FILE_RE" --arg configre "$CONFIG_FILE_RE" --arg specv "$SPEC_VERIFY_RE" --arg specp "$SPEC_PATH_RE" --arg specc "$SPEC_CONSTRAINT_RE" \
        --arg specs "$SPEC_STEPS_RE" --arg browserre "$BROWSER_RE" --arg s_last_bash_id "" "$SP_JQ" "$f" >> "$sessions" 2>/dev/null \
        || echo "[proficiency] note: could not parse $f -- skipped" >&2
done < "$sel"
# devloop-jq-fastpath: END

# =============================================================================
# Aggregate: bands per dimension (calibration: this plugin repo's own session
# is the first data point -- see docs/agentic-mechanisms/user-practices.md).
# =============================================================================
# devloop-jq-fastpath: BEGIN -- aggregate over the per-session objects above.
read -r -d '' SP_AGG <<'JQEOF'
def median($a): ($a | sort) as $s | ($s | length) as $n | if $n == 0 then 0 else $s[($n / 2 | floor)] end;
def ratio($a; $b): if $b > 0 then ($a / $b) else 0 end;
def hi($v; $b3; $b2; $b1): if $v >= $b3 then 3 elif $v >= $b2 then 2 elif $v >= $b1 then 1 else 0 end;
def lo($v; $b3; $b2; $b1): if $v <= $b3 then 3 elif $v <= $b2 then 2 elif $v <= $b1 then 1 else 0 end;
def r2: (. * 100 | round) / 100;
. as $all0
| ($all0 | map(select(.skipped == ""))) as $all
| ($all | map(select(.code_edits > 0))) as $ce
| ($all | map(select(.tools >= 40))) as $long
| ($all | map(.humans) | add // 0) as $humans
| ($all | map(.tools) | add // 0) as $tools
| ($all | map(.corrections) | add // 0) as $corr
| ($all | map(.corr_pairs) | add // 0) as $pairs
| ($all | map(.stretches[]) ) as $st
| ($all | map(select(.compactions > 0) | .compactions) | add // 0) as $comp
| ($all | map(.compact_manual) | add // 0) as $compm
| ($all | map(.results) | add // 0) as $results
| ($all | map(.errors) | add // 0) as $errors
| ($all | map(.repeat_after_error) | add // 0) as $repeats
| ($all | map(.destructive_unprompted) | add // 0) as $dun
| ($all | map(.bypass) | add // 0) as $bypass
| ($all | map(.promo_after_corr) | add // 0) as $promo
| ($all | map(select((.worktree > 0) or ((.cwd // "") | test("/\\.claude/worktrees/")) or (. as $a | any($all[]; .session != $a.session and .started != null and .ended != null and $a.started != null and $a.ended != null and .started < $a.ended and .ended > $a.started)))) | length) as $par
| (median($all | map(.spec_signals))) as $p1v
| (ratio($corr * 100; $humans) | r2) as $p2v
| (ratio(($ce | map(select(.plan_before_edit)) | length); ($ce | length)) | r2) as $p3v
| (ratio(($ce | map(select(.green_before_done)) | length); ($ce | length)) | r2) as $p4v
| (ratio(($ce | map(.commits) | add // 0) * 100; ($ce | map(.tools) | add // 0)) | r2) as $p5v
| (ratio($comp * 100; $tools) | r2) as $p6v
| (ratio($compm; $comp) | r2) as $p6m
| ($all | map(.clear_after_error) | add // 0) as $cae
| (ratio(($long | map(select(.agents > 0)) | length); ($long | length)) | r2) as $p7v
| (ratio($par; ($all | length)) | r2) as $p8v
| (ratio(($all | map(select(.mem_edits > 0 or .harness_edits > 0)) | length); ($all | length)) | r2) as $p9v
| (ratio($promo; $corr) | r2) as $p9p
| (median($st)) as $p10v
| (ratio($errors * 100; $results) | r2) as $p11v
| ($dun + (if $bypass > 0 and ($sandbox | not) then 1 else 0 end)) as $dtot
| (ratio($dtot * 100; $tools) | r2) as $p12v
| {
    sessions_scanned: ($all | length), sessions_skipped: (($all0 | length) - ($all | length)),
    sessions_legacy: ($all | map(select(.legacy)) | length), code_sessions: ($ce | length), long_sessions: ($long | length),
    humans: $humans, tools: $tools,
    p1: {value: $p1v, words: (median($all | map(.first_prompt_words))), verification: ($all | map(.spec_v) | add // 0), paths: ($all | map(.spec_p) | add // 0), constraints: ($all | map(.spec_c) | add // 0), steps: ($all | map(.spec_s) | add // 0), interview: ($all | map(select(.ask_before_edit > 0 and .plan_writes > 0)) | length), band: hi($p1v; 3; 2; 1)},
    p2: {per100: $p2v, corrections: $corr, pairs: $pairs, band: (lo($p2v; 5; 10; 20) | if $pairs >= 2 and . > 1 then 1 else . end)},
    p3: {share: $p3v, na: (($ce | length) == 0), band: (if ($ce | length) == 0 then 2 else hi($p3v; 0.75; 0.5; 0.25) end)},
    p4: {share: $p4v, na: (($ce | length) == 0), baseline_share: (ratio(($ce | map(select(.test_before_edit)) | length); ($ce | length)) | r2), edits_per_test: (ratio(($ce | map(.code_edits) | add // 0); ($ce | map(.tests) | add // 0)) | r2), test_file_edits: ($all | map(.test_file_edits) | add // 0), evidence: ($all | map(.evidence) | add // 0), band: (if ($ce | length) == 0 then 2 else hi($p4v; 0.75; 0.5; 0.25) end)},
    p5: {per100: $p5v, na: (($ce | length) == 0), diffs: ($all | map(.diffs) | add // 0), band: (if ($ce | length) == 0 then 2 else hi($p5v; 4; 2; 0.0001) end)},
    p6: {per100: $p6v, compactions: $comp, manual_share: $p6m, clear_after_error: $cae, clears: ($all | map(.clears) | add // 0), compact_cmds: ($all | map(.compacts_cmd) | add // 0), multi_compaction_sessions: ($all | map(select(.compactions >= 2)) | length), band: ((lo($p6v; 0.5; 1; 2) | if $comp > 0 and $p6m >= 0.5 and . < 3 then . + 1 else . end) | if $cae > 0 and . > 1 then 1 else . end)},
    p7: {share: $p7v, na: (($long | length) == 0), agents: ($all | map(.agents) | add // 0), review_agents: ($all | map(.review_agents) | add // 0), band: (if ($long | length) == 0 then 2 else hi($p7v; 0.5; 0.25; 0.0001) end)},
    p8: {share: $p8v, worktree_cmds: ($all | map(.worktree) | add // 0), band: hi($p8v; 0.5; 0.25; 0.0001)},
    p9: {share: $p9v, promo_share: $p9p, mem_edits: ($all | map(.mem_edits) | add // 0), harness_edits: ($all | map(.harness_edits) | add // 0), band: (hi($p9v; 0.5; 0.25; 0.0001) | if $corr > 0 and $p9p >= 0.5 and . < 3 then . + 1 else . end)},
    p10: {median: $p10v, p90: (($st | sort) as $s | ($s | length) as $n | if $n == 0 then 0 else $s[(((($n * 0.9) | floor)) as $i | if $i >= $n then $n - 1 else $i end)] end), max: (($st | max) // 0), prompts_per_hour: (ratio($humans; (($all | map(.duration_s) | add // 0) / 3600)) | r2), band: hi($p10v; 25; 12; 6)},
    p11: {error_rate: $p11v, repeats: $repeats, stop_prevented: ($all | map(.stop_prevented) | add // 0), band: (if $p11v <= 3 and $repeats <= 1 then 3 elif $p11v <= 6 then 2 elif $p11v <= 12 then 1 else 0 end)},
    p12: {per100: $p12v, unprompted: $dun, bypass_rows: $bypass, sandbox: $sandbox, band: (if $dtot == 0 then 3 elif $p12v <= 0.5 then 2 elif $p12v <= 2 then 1 else 0 end)},
    info: {tasks: ($all | map(.tasks) | add // 0), trackers: ($all | map(.trackers) | add // 0), ask: ($all | map(.ask) | add // 0), resume_first: ($all | map(select(.resume_first)) | length), skills: ($all | map(.skills) | add // 0), interrupts: ($all | map(.interrupts) | add // 0), browser: ($all | map(.browser) | add // 0), median_tools: (median($all | map(.tools))), median_duration_s: (median($all | map(.duration_s))), models: ($all | map(.models | keys[]) | unique), versions: ($all | map(.versions | keys[]) | unique), slash: ($all | map(.slash | to_entries[]) | group_by(.key) | map({key: .[0].key, value: (map(.value) | add)}) | from_entries)}
  }
| .score = (.p1.band + .p2.band + .p3.band + .p4.band + .p5.band + .p6.band + .p7.band + .p8.band + .p9.band + .p10.band + .p11.band + .p12.band)
| .max = 36
| .pct = ((.score * 100 / 36) | floor)
| .label = (if .pct < 25 then "getting started" elif .pct < 50 then "developing" elif .pct < 75 then "proficient" else "advanced" end)
| .groups = {specification: (.p1.band + .p2.band), planning: .p3.band, verification: (.p4.band + .p5.band), context: .p6.band, delegation: (.p7.band + .p8.band), memory: .p9.band, autonomy: (.p10.band + .p11.band + .p12.band)}
JQEOF
_sp_aggregate() {   # <sessions.jsonl>
    jq -s --argjson sandbox "$sandbox" "$SP_AGG" "$1" 2>/dev/null
}
agg=$(_sp_aggregate "$sessions")
[ -n "$agg" ] || { echo "[proficiency] note: aggregation failed (is jq >= 1.6?)"; exit 0; }
facts="$scratch/facts"
printf '%s' "$agg" | jq -r 'paths(type != "object" and type != "array") as $p | "\($p | join("."))=\(getpath($p))"' > "$facts" 2>/dev/null
# devloop-jq-fastpath: END
_sp_fact() { sed -n "s/^$1=//p" "$facts" | head -1; }

# =============================================================================
# Dimension table (id | group | title | value line | habit | remedy | sources)
# =============================================================================
_sp_dim_title() {
    case "$1" in
        (P1) echo "opening-prompt spec quality" ;; (P2) echo "correction rate" ;; (P3) echo "plan before code" ;;
        (P4) echo "green before done" ;; (P5) echo "commit cadence" ;; (P6) echo "context hygiene" ;;
        (P7) echo "delegation to subagents" ;; (P8) echo "parallelism with isolation" ;; (P9) echo "promotion of corrections" ;;
        (P10) echo "autonomy stretch" ;; (P11) echo "error handling" ;; (P12) echo "destructive-command posture" ;;
    esac
}
_sp_dim_value() {
    case "$1" in
        (P1) echo "median $(_sp_fact p1.value)/4 spec signals in the opening prompt (median $(_sp_fact p1.words) words; verification $(_sp_fact p1.verification), paths $(_sp_fact p1.paths), constraints $(_sp_fact p1.constraints), steps $(_sp_fact p1.steps); interview-then-spec sessions $(_sp_fact p1.interview))" ;;
        (P2) echo "$(_sp_fact p2.per100) corrections per 100 prompts ($(_sp_fact p2.corrections) corrections, $(_sp_fact p2.pairs) back-to-back without a /clear)" ;;
        (P3) [ "$(_sp_fact p3.na)" = "true" ] && echo "no code-editing sessions (n/a, neutral band)" || echo "$(_sp_fact p3.share) of code-editing sessions planned before the first edit" ;;
        (P4) [ "$(_sp_fact p4.na)" = "true" ] && echo "no code-editing sessions (n/a, neutral band)" || echo "$(_sp_fact p4.share) of code-editing sessions ran the tests after the last edit (baseline-first $(_sp_fact p4.baseline_share); $(_sp_fact p4.edits_per_test) edits per test run; test-file edits $(_sp_fact p4.test_file_edits); evidence in the final message $(_sp_fact p4.evidence))" ;;
        (P5) [ "$(_sp_fact p5.na)" = "true" ] && echo "no code-editing sessions (n/a, neutral band)" || echo "$(_sp_fact p5.per100) commits per 100 tool calls (diff-before-commit $(_sp_fact p5.diffs))" ;;
        (P6) echo "$(_sp_fact p6.per100) compactions per 100 tool calls ($(_sp_fact p6.compactions) total, manual share $(_sp_fact p6.manual_share); clear-after-error $(_sp_fact p6.clear_after_error); /clear $(_sp_fact p6.clears), /compact $(_sp_fact p6.compact_cmds); sessions with 2+ compactions $(_sp_fact p6.multi_compaction_sessions))" ;;
        (P7) [ "$(_sp_fact p7.na)" = "true" ] && echo "no long sessions yet (n/a, neutral band)" || echo "$(_sp_fact p7.share) of long sessions delegated to a subagent ($(_sp_fact p7.agents) Agent calls, $(_sp_fact p7.review_agents) review/plan prompts)" ;;
        (P8) echo "$(_sp_fact p8.share) of sessions used a worktree or ran in parallel ($(_sp_fact p8.worktree_cmds) worktree commands)" ;;
        (P9) echo "$(_sp_fact p9.share) of sessions edited instructions/rules/hooks/tests/scripts ($(_sp_fact p9.mem_edits) memory edits, $(_sp_fact p9.harness_edits) harness edits; $(_sp_fact p9.promo_share) of corrections promoted within 30 calls)" ;;
        (P10) echo "median $(_sp_fact p10.median) tool calls between prompts (p90 $(_sp_fact p10.p90), max $(_sp_fact p10.max); $(_sp_fact p10.prompts_per_hour) prompts per session-hour)" ;;
        (P11) echo "$(_sp_fact p11.error_rate) % tool errors, $(_sp_fact p11.repeats) identical commands repeated after an error, $(_sp_fact p11.stop_prevented) stop-hook blocks" ;;
        (P12) echo "$(_sp_fact p12.per100) unprompted destructive commands per 100 calls ($(_sp_fact p12.unprompted) unprompted; bypass-permissions rows $(_sp_fact p12.bypass_rows), sandbox signal in the repo: $(_sp_fact p12.sandbox))" ;;
    esac
}
_sp_dim_habit() {
    case "$1" in
        (P1) echo "open with a spec: goal, the files involved, what is out of scope, an acceptance test, numbered steps -- or ask Claude to interview you and write SPEC.md first [CC-BP, HR] -> repo: E3 specs, A3 boundaries" ;;
        (P2) echo "after two failed corrections on one issue, /clear and rewrite the prompt with what you learned; promote the correction into a rule [CC-BP] -> repo: A7, C3" ;;
        (P3) echo "plan before code (plan mode, or a plan file) unless the diff fits one sentence [CC-BP, BC] -> repo: E1 plan file" ;;
        (P4) echo "run the tests before the first edit (baseline) and after the last one; ask for the output, not the claim [CC-BP, SW, KB] -> repo: C2 Stop gate, B1" ;;
        (P5) echo "commit in small units as you go; read the diff before committing [AN-PROMPT, GH] -> repo: G1, G3" ;;
        (P6) echo "compact intentionally (/compact with instructions) at 40-60 %, /clear between unrelated tasks, keep failures in context, one task per session [CC-BP, DH, MANUS] -> repo: E1 progress file, A6, C6" ;;
        (P7) echo "delegate research and review to subagents; review the diff in a fresh context [CC-BP, AN-CTX] -> repo: A8 agents" ;;
        (P8) echo "use worktrees (claude --worktree) for parallel sessions; batch runs into dead time [BC, SW, MH] -> repo: F1, F2" ;;
        (P9) echo "after a correction, add a rule, a hook, a test or a script -- never just a chat reply [BC, MH, BB] -> repo: A7, H1" ;;
        (P10) echo "sit on the loop, not in it: give a check it can run and let it work; escalate once with a question instead of stalling [GH, SW, GPT5] -> repo: B1, C2" ;;
        (P11) echo "read the failure and change something; never repeat the identical command; tail logs, bisect [GPT5, MANUS, AR] -> repo: C3, B8" ;;
        (P12) echo "keep destructive commands behind a human or a sandbox; bypass permissions only inside a container [AN-PROMPT, SW] -> repo: C4, C5" ;;
    esac
}
_sp_group_of() {
    case "$1" in (P1|P2) echo specification ;; (P3) echo planning ;; (P4|P5) echo verification ;; (P6) echo context ;; (P7|P8) echo delegation ;; (P9) echo memory ;; (*) echo autonomy ;; esac
}
DIMS="P1 P2 P3 P4 P5 P6 P7 P8 P9 P10 P11 P12"
score=$(_sp_fact score); pct=$(_sp_fact pct); label=$(_sp_fact label)
nscan=$(_sp_fact sessions_scanned); nskip=$(_sp_fact sessions_skipped); nleg=$(_sp_fact sessions_legacy)
_sp_band() { _sp_fact "$(printf '%s' "$1" | tr 'P' 'p').band"; }
groups_line="specification $(_sp_fact groups.specification)/6  planning $(_sp_fact groups.planning)/3  verification $(_sp_fact groups.verification)/6  context $(_sp_fact groups.context)/3  delegation $(_sp_fact groups.delegation)/6  memory $(_sp_fact groups.memory)/3  autonomy $(_sp_fact groups.autonomy)/9"

# --- cross-version comparison from the ledger ------------------------------
xver=""
if [ -f "$ledger" ]; then
    lastrow=$(grep -v '^[[:space:]]*$' "$ledger" 2>/dev/null | tail -1)
    lastrub=$(printf '%s' "$lastrow" | sed -n 's/.*"rubric":[[:space:]]*\([0-9]*\).*/\1/p')
    lastts=$(printf '%s' "$lastrow" | sed -n 's/.*"ts":[[:space:]]*"\([^"]*\)".*/\1/p')
    lastscore=$(printf '%s' "$lastrow" | sed -n 's/.*"score":[[:space:]]*\([0-9]*\).*/\1/p')
    lastmax=$(printf '%s' "$lastrow" | sed -n 's/.*"max":[[:space:]]*\([0-9]*\).*/\1/p')
    if [ -n "$lastrub" ] && [ "$lastrub" != "$RUBRIC_VERSION" ]; then
        old_ids=$(printf '%s' "$lastrow" | sed -n 's/.*"dims":{\([^}]*\)}.*/\1/p' | grep -oE '"P[0-9]+"' | tr -d '"')
        sub=0; submax=0
        for oid in $old_ids; do
            b=$(_sp_band "$oid"); [ -n "$b" ] && { sub=$((sub + b)); submax=$((submax + 3)); }
        done
        xver="on the rubric-$lastrub subset: $sub/$submax (was $lastscore/$lastmax on ${lastts%%T*})"
    elif [ -n "$lastscore" ]; then
        xver="previous row: $lastscore/$lastmax on ${lastts%%T*}"
    fi
fi

# =============================================================================
# --trend: bucket by ISO week (month for long windows), score each bucket.
# =============================================================================
if [ "$do_trend" = "true" ]; then
    fmt='%G-W%V'; [ "$days" -ge 120 ] && fmt='%Y-%m'
    echo "== session-proficiency --trend: $repo_root (rubric $RUBRIC_VERSION, $nscan session(s), last $days day(s)) =="
    printf '%-10s %-9s %-7s %s\n' "bucket" "sessions" "score" "specification planning verification context delegation memory autonomy"
# devloop-jq-fastpath: BEGIN -- bucketing + per-bucket aggregate.
    buckets=$(jq -r --arg fmt "$fmt" 'select(.skipped == "" and .started != null) | (.started | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strftime($fmt))' "$sessions" 2>/dev/null | sort -u)
    for b in $buckets; do
        jq -c --arg fmt "$fmt" --arg b "$b" 'select(.skipped == "" and .started != null) | select((.started | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strftime($fmt)) == $b)' "$sessions" > "$scratch/bucket.jsonl" 2>/dev/null
        bagg=$(_sp_aggregate "$scratch/bucket.jsonl")
        printf '%-10s %-9s %-7s %s\n' "$b" "$(printf '%s' "$bagg" | jq -r .sessions_scanned)" "$(printf '%s' "$bagg" | jq -r '"\(.score)/36"')" "$(printf '%s' "$bagg" | jq -r '.groups | "\(.specification)/6 \(.planning)/3 \(.verification)/6 \(.context)/3 \(.delegation)/6 \(.memory)/3 \(.autonomy)/9"')"
    done
    nb=$(printf '%s\n' "$buckets" | grep -c .)
    if [ "$nb" -ge 2 ]; then
        half=$(( (nb + 1) / 2 ))
        first=$(printf '%s\n' "$buckets" | head -n "$half" | tr '\n' ' ')
        jq -c --arg fmt "$fmt" --arg set " $first" 'select(.skipped == "" and .started != null) | select(($set | contains(" " + (.started | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strftime($fmt)) + " ")))' "$sessions" > "$scratch/h1.jsonl" 2>/dev/null
        jq -c --arg fmt "$fmt" --arg set " $first" 'select(.skipped == "" and .started != null) | select(($set | contains(" " + (.started | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strftime($fmt)) + " ")) | not)' "$sessions" > "$scratch/h2.jsonl" 2>/dev/null
        s1=$(_sp_aggregate "$scratch/h1.jsonl" | jq -r .score); s2=$(_sp_aggregate "$scratch/h2.jsonl" | jq -r .score)
        echo "[proficiency] first half $s1/36 -> second half $s2/36 (delta $((s2 - s1)))"
    fi
# devloop-jq-fastpath: END
    exit 0
fi

# =============================================================================
# Exemplars: pointers only (file:line), never text.
# =============================================================================
ex_lines=""
if [ "$exemplars" -gt 0 ]; then
# devloop-jq-fastpath: BEGIN -- pointer extraction from the session objects.
    ex_lines=$(jq -r --argjson n "$exemplars" -s '
        (map(select(.skipped == "" and .first_prompt_line != null)) | sort_by(.spec_signals) | .[:$n][] | "P1 opening-prompt \(.file):\(.first_prompt_line) (session \(.session[0:8]), \(.first_prompt_words) words, \(.spec_signals)/4 signals)"),
        ([map(select(.skipped == "")) | .[] | . as $s | .corr_lines[] | "P2 correction \($s.file):\(.)"] | .[:$n][]),
        ([map(select(.skipped == "")) | .[] | . as $s | .destructive_lines[] | "P12 destructive \($s.file):\(.)"] | .[:$n][])
    ' "$sessions" 2>/dev/null)
# devloop-jq-fastpath: END
fi

# =============================================================================
# Output.
# =============================================================================
emit_score() {
    echo "[proficiency] group scores: $groups_line"
    echo "[proficiency] profile score: $score/$RUBRIC_MAX ($pct %) rubric $RUBRIC_VERSION -- $label"
    [ -n "$xver" ] && echo "[proficiency] trend: $xver"
}
emit_habits() {
    n=0
    for d in $DIMS; do
        b=$(_sp_band "$d")
        [ "$b" -le 1 ] || continue
        n=$((n + 1))
        [ "$n" -eq 1 ] && echo "[proficiency] next habits (by priority):"
        echo "[proficiency]   - $d ($(_sp_dim_title "$d"), band $b/3): $(_sp_dim_habit "$d")"
    done
    [ "$n" -eq 0 ] && echo "[proficiency] next habits: none -- every dimension is at band 2 or above; keep going"
}
case "$mode" in
    (report|brief)
        echo "== session-proficiency: $repo_root =="
        echo "[proficiency] note: $nscan session(s) scanned from $projects_dir ($([ "$all_projects" = "true" ] && printf 'all projects' || printf 'cwd = %s' "$repo_root"), last $days day(s), $([ "$max_sessions" -gt 0 ] && printf '%s most recent' "$max_sessions" || printf 'no cap')); $nskip skipped (no human prompt); $nleg legacy (no origin field, fallback filter)"
        if [ "$mode" = "report" ]; then
            cur=""
            for d in $DIMS; do
                g=$(_sp_group_of "$d")
                [ "$g" = "$cur" ] || { echo "-- $g --"; cur="$g"; }
                b=$(_sp_band "$d")
                if [ "$b" -ge 2 ]; then echo "[proficiency] ok: $d $(_sp_dim_title "$d"): $(_sp_dim_value "$d") -- band $b/3"
                else echo "[proficiency] warn: $d $(_sp_dim_title "$d"): $(_sp_dim_value "$d") -- band $b/3"; fi
            done
            echo "-- informational --"
            echo "[proficiency] info: task tracking: $(_sp_fact info.tasks) TaskCreate/TaskUpdate, $(_sp_fact info.trackers) tracker commands; ask-vs-assume: $(_sp_fact info.ask) AskUserQuestion; resume-from-disk sessions: $(_sp_fact info.resume_first); Skill calls: $(_sp_fact info.skills); interrupts: $(_sp_fact info.interrupts); browser/visual checks: $(_sp_fact info.browser)"
            echo "[proficiency] info: session shape: median $(_sp_fact info.median_tools) tool calls, median $(_sp_fact info.median_duration_s) s; $(_sp_fact humans) human prompts over $(_sp_fact tools) tool calls"
            echo ""
        fi
        emit_score
        emit_habits
        if [ -n "$ex_lines" ] && [ "$mode" = "report" ]; then
            echo "-- exemplars (pointers only; ask before quoting) --"
            printf '%s\n' "$ex_lines" | sed 's/^/[proficiency] exemplar /'
        fi
        ;;
    (actions)
        echo "## Agentic-proficiency actions -- $score/$RUBRIC_MAX ($pct %), rubric $RUBRIC_VERSION, $label"
        echo ""
        for d in $DIMS; do
            b=$(_sp_band "$d")
            [ "$b" -le 1 ] || continue
            echo "- [ ] **$d** ($(_sp_dim_title "$d"), band $b/3) $(_sp_dim_habit "$d") -- evidence: $(_sp_dim_value "$d")"
        done
        ;;
    (json)
# devloop-jq-fastpath: BEGIN -- assemble the JSON output.
        exj=$(printf '%s\n' "$ex_lines" | jq -R -s 'split("\n") | map(select(length > 0))')
        printf '%s' "$agg" | jq --arg rubric "$RUBRIC_VERSION" --arg repo "$repo_root" --slurpfile sessions "$sessions" --argjson exemplars "$exj" \
            '. + {rubric: ($rubric | tonumber), repo_root: $repo, sessions: $sessions, exemplars: $exemplars}'
# devloop-jq-fastpath: END
        ;;
esac

if [ "$do_record" = "true" ]; then
    mkdir -p "$(dirname "$ledger")"
    vec=""
    for d in $DIMS; do vec="${vec:+$vec,}\"$d\":$(_sp_band "$d")"; done
    printf '{"ts":"%s","tool":"session-proficiency","rubric":%s,"days":%s,"sessions":%s,"score":%s,"max":%s,"pct":%s,"label":"%s","dims":{%s}}\n' \
        "$(date -u +%FT%TZ)" "$RUBRIC_VERSION" "$days" "$nscan" "$score" "$RUBRIC_MAX" "$pct" "$label" "$vec" >> "$ledger"
    nrows=$(grep -c . "$ledger" | tr -d ' ')
    case "$mode" in (json) ;; (*) echo "[proficiency] recorded: ${ledger#$repo_root/} (row $nrows)" ;; esac
fi
exit 0
