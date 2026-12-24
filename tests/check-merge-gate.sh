#!/bin/bash
# tests/check-merge-gate.sh -- selftest for LOOP136, the merge gate:
#   hooks/guard-risk-tier.sh merge legs (main-current incl. the merge.allowedDrift
#   allowance, merge-gate stamp, head-pinned, CI), scripts/merge-gate.sh (the
#   only merge-stamp writer; stamp-tests-green never writes one),
#   hooks/post-merge-publish.sh + scripts/ship-finish.sh merge.postMerge (a
#   waiting flock; there is no session-start catch-up), and
#   scripts/review-stamp.sh amend --rebased.
#
# Also covers plugins/maxine-agents/lib/merge-cmd.sh, plugins/maxine-agents/lib/postmerge.sh,
# plugins/maxine-agents/lib/committed-config.sh and plugins/maxine-agents/scripts/merge-gate.sh
# (post-merge-publish.sh).
#
# Local bare-origin fixture; gh is a PATH stub. bash-3.2-safe: no associative
# arrays, no mapfile, no process substitution. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/guard-risk-tier.sh"
stamp="$plugin_root/hooks/stamp-tests-green.sh"
rs="$plugin_root/scripts/review-stamp.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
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
. "$script_dir/lib/no-gh-path.sh"
. "$script_dir/lib/fake-gh-rest.sh"
BASE_PATH="$MAXINE_AGENTS_PATH_SANS_GH"
PATH="$BASE_PATH"

if ! command -v jq >/dev/null 2>&1; then
    echo "ok - check-merge-gate: skipped (no system jq to back the REST stub gh)"
    exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-merge-gate-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap '[ -z "${HOLD_PID:-}" ] || kill "$HOLD_PID" 2>/dev/null; rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_contains() {
    case "$3" in *"$2"*) report "$1" 0 ;; *) report "$1 (expected [$2] in [$3])" 1 ;; esac
}
# a failure names the value it got and the last captured output: a one-off under load must be diagnosable (LOOP175)
rc_is() {
    if [ "$2" -eq "$3" ]; then report "$1" 0; else report "$1 (got $2, want $3; last output: ${out:0:300})" 1; fi
}

# --- fixture ---------------------------------------------------------------
origin="$tmp/origin.git"; work="$tmp/work"; other="$tmp/other"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com; git -C "$work" config user.name T; git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/src" "$work/docs"
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"}}' > "$work/.claude/maxine-agents.json"
printf '.claude/.pr-checks/\n' > "$work/.gitignore"
mkdir -p "$work/tests"
for g in run-all full; do
    printf '#!/bin/sh\necho "gate %s ran in $(pwd)" >> "${MG_LOG:-/dev/null}"\nexit ${MG_RC:-0}\n' "$g" > "$work/tests/$g.sh"
done
cp "$work/tests/run-all.sh" "$work/tests/run-all.sh.tmp"; mv "$work/tests/run-all.sh.tmp" "$work/tests/run-all.sh"
chmod +x "$work/tests/run-all.sh" "$work/tests/full.sh"
printf 'x = 1\n' > "$work/src/app.py"
printf 'hi\n' > "$work/docs/guide.md"
git -C "$work" add -A; git -C "$work" commit -q -m init
git -C "$work" branch -M main
git -C "$work" push -q origin main
git -C "$work" fetch -q origin main
git -C "$work" remote set-head origin main >/dev/null 2>&1 || true
git clone -q "$origin" "$other"
git -C "$other" config user.email t@example.com; git -C "$other" config user.name T; git -C "$other" config commit.gpgsign false

git -C "$work" checkout -q -b feat origin/main
printf 'x = 2\n' > "$work/src/app.py"; git -C "$work" commit -q -am feat1
head_sha() { git -C "$work" rev-parse HEAD; }

payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"; }
# run_hook <command> [env...]
# LOOP257: a non-blocking note is PreToolUse additionalContext JSON on STDOUT. split_begin/split_end route
# the hook's stderr to a file (fd 9) so a row can assert the JSON is on stdout and stderr is silent.
SPLIT_FD=1
split_begin() { exec 9>"${tmp:?}/err9"; SPLIT_FD=9; }
split_end() { exec 9>&-; SPLIT_FD=1; err=$(cat "${tmp:?}/err9"); }
adv_json() { # adv_json <label> <needle> <stdout> <stderr> [event, default PreToolUse]
    local l="$1" n="$2" o="$3" e="$4" ev="${5:-PreToolUse}" ok=1
    case "$o" in '{"hookSpecificOutput":{"hookEventName":"'"$ev"'","additionalContext":"'*"$n"*'"}}') ok=0 ;; esac
    case "$o" in *permissionDecision*) ok=1 ;; esac
    [ "$(printf '%s\n' "$o" | grep -c .)" -eq 1 ] || ok=1
    [ -z "$e" ] || ok=1
    report "$l (stdout=[${o:0:200}] stderr=[${e:0:200}])" "$ok"
    if [ "$ok" -eq 0 ] && command -v python3 >/dev/null 2>&1; then
        printf '%s' "$o" | python3 -c 'import sys,json; d=json.load(sys.stdin)["hookSpecificOutput"]; assert d["hookEventName"]==sys.argv[1] and "permissionDecision" not in d and d["additionalContext"]' "$ev" 2>/dev/null
        report "$l: parses as JSON" "$?"
    fi
}
run_hook() {
    local c="$1"; shift
    payload "$c" "$work" | (cd "$work" && env MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' MAXINE_AGENTS_MERGE_CICHECKS=off "$@" "$hook") 2>&"$SPLIT_FD"
}
stamp_run() { # stamp_run <command> [env...]
    local c="$1"; shift
    printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":0},"cwd":"%s"}' "$c" "$work" | (cd "$work" && env "$@" "$stamp") 2>&1
}
pc="$work/.claude/.pr-checks"
pcd="$pc"
mg="$plugin_root/scripts/merge-gate.sh"
# mgate <sha> [env...] -- the ONLY merge-stamp writer: runs the committed gate in a clean worktree at <sha>
mgate() { local sh_="$1"; shift; (cd "$work" && env "$@" "$mg" "$sh_") 2>&1; }
mcmd() { printf 'gh pr merge --squash --match-head-commit %s' "$(head_sha)"; }

# A. no merge stamp -> block, every mode but off
H=$(head_sha)
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "A1 no merge stamp -> exit 2" "$rc" 2
check_contains "A1 names the missing stamp" "no merge-gate stamp for ${H:0:7}" "$out"
check_contains "A1 gives the recovery" "tests/run-all.sh" "$out"
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_RISK_GATE=block); rc=$?
rc_is "A2 block mode -> exit 2" "$rc" 2
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_RISK_GATE=off); rc=$?
rc_is "A3 risk.gate=off skips the legs" "$rc" 0
tlog="$tmp/telemetry.log"
out=$(run_hook "$(mcmd)" LOOP_TELEMETRY_LOG="$tlog"); rc=$?
grep -q '"reason":"merge-gate-missing"' "$tlog" 2>/dev/null \
    && report "A4 block emits a risk_gate telemetry row" 0 || report "A4 telemetry row (got: $(cat "$tlog" 2>/dev/null))" 1
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_MERGE_REQUIRES='[]'); rc=$?
rc_is "A5 merge.requires=[] disables the legs" "$rc" 0
# LOOP175: the leg check is a builtin match -- a grep that fails (fork/EAGAIN under load) cannot make
# a required leg read as "not required": with every `grep -qF` failing, the merge-gate leg still blocks
qfshim="$tmp/qf-shim"; mkdir -p "$qfshim"
printf '#!/bin/sh\ncase " $* " in *" -qF "*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v grep)" > "$qfshim/grep"
chmod +x "$qfshim/grep"
out=$(run_hook "$(mcmd)" PATH="$qfshim:$BASE_PATH" MAXINE_AGENTS_MERGE_CICHECKS=off); rc=$?
rc_is "A7 a failing grep -qF does not skip the merge-gate leg (exit 2)" "$rc" 2
check_contains "A7 ...it reaches that leg" "reason=merge-gate-missing" "$out"
# LOOP175: an EMPTY merge.requires read (a failed read under load looks the same) blocks, never "no legs"
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_MERGE_REQUIRES=''); rc=$?
rc_is "A6 an empty merge.requires read blocks (exit 2)" "$rc" 2
check_contains "A6 names the read" "could not evaluate (read merge.requires)" "$out"

# B. merge-gate.sh is the only merge-stamp writer; gate.test still counts for tests-green
out=$(stamp_run "tests/run-all.sh")
[ -f "$pc/HEAD-tests-green.json" ] && report "B2 gate.test run writes the tests-green marker (no stampCommands)" 0 || report "B2 tests-green marker missing" 1
[ ! -f "$pc/merge-$H.json" ] && report "B0 the stamp hook never writes a merge stamp" 0 || report "B0 stamp hook wrote a merge stamp" 1
out=$(mgate "$H"); rc=$?
rc_is "B1 merge-gate.sh on a passing gate -> rc 0" "$rc" 0
[ -f "$pc/merge-$H.json" ] && report "B1 stamps exactly <head>" 0 || report "B1 merge stamp missing ($out)" 1
check_contains "B1 suite recorded" '"suite":"tests/run-all.sh"' "$(cat "$pc/merge-$H.json" 2>/dev/null)"
check_contains "B1 via recorded" '"via":"merge-gate.sh"' "$(cat "$pc/merge-$H.json" 2>/dev/null)"
rc_is "B1 temp worktree removed after success" "$(git -C "$work" worktree list | wc -l | tr -d ' ')" 1
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "B3 stamped + pinned head -> allowed" "$rc" 0
out=$(run_hook "gh pr merge --squash"); rc=$?
rc_is "B4 missing --match-head-commit -> exit 2" "$rc" 2
check_contains "B4 says unpinned" "does not pin the head" "$out"
out=$(run_hook "gh pr merge --squash --match-head-commit 0123456789abcdef0123456789abcdef01234567"); rc=$?
rc_is "B5 wrong --match-head-commit -> exit 2" "$rc" 2
check_contains "B5 says wrong pin" "not the checked head" "$out"
out=$(run_hook "gh api -X PUT repos/o/r/pulls/9/merge -f sha=$H" ); rc=$?
# no gh stub resolves PR 9 -> head unresolvable -> block (fail closed)
rc_is "B6 REST merge with an unresolvable PR head -> exit 2" "$rc" 2
out=$(run_hook "gh pr merge --squash --match-head-commit=$H"); rc=$?
rc_is "B7 --match-head-commit=<sha> form accepted" "$rc" 0

# C. merge-gate.sh: the tested tree is the head by construction
printf 'x = 3\n' > "$work/src/app.py"; git -C "$work" commit -q -am feat2
H2=$(head_sha)
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "C1 new head without a stamp -> exit 2 (old stamp stale)" "$rc" 2
printf 'junk\n' > "$work/untracked.txt"; printf 'x = 99\n' > "$work/src/app.py"
: > "$tmp/mg.log"
out=$(mgate "$H2" MG_LOG="$tmp/mg.log"); rc=$?
rc_is "C2 a dirty main checkout does not matter (temp worktree): rc 0" "$rc" 0
[ -f "$pc/merge-$H2.json" ] && report "C2 stamp written for exactly the head" 0 || report "C2 no stamp ($out)" 1
case "$(cat "$tmp/mg.log")" in *"gate run-all ran in $work"*) report "C2 the gate did not run in the dirty checkout" 1 ;; *"gate run-all ran in"*) report "C2 the gate ran in a temp worktree, not the checkout" 0 ;; *) report "C2 gate did not run" 1 ;; esac
git -C "$work" checkout -q -- src/app.py; rm -f "$work/untracked.txt"; rm -f "$pc/merge-$H2.json"
# failing gate -> rc 1, nothing written, worktree removed
out=$(mgate "$H2" MG_RC=1); rc=$?
rc_is "C3 failing gate returns the gate's exit code (1)" "$rc" 1
[ ! -f "$pc/merge-$H2.json" ] && report "C3 failing gate writes no stamp" 0 || report "C3 stamped a failing gate" 1
rc_is "C3 temp worktree removed after failure" "$(git -C "$work" worktree list | wc -l | tr -d ' ')" 1
# compound gate works (sh -c)
out=$(mgate "$H2" MAXINE_AGENTS_GATE_TEST='true && tests/run-all.sh'); rc=$?
rc_is "C4 compound gate 'true && tests/run-all.sh' works" "$rc" 0
check_contains "C4 suite recorded verbatim" '"suite":"true && tests/run-all.sh"' "$(cat "$pc/merge-$H2.json" 2>/dev/null)"
rm -f "$pc/merge-$H2.json"
# the gate's temp worktree carries the loop's creation marker (its git admin directory), so the sweep may reclaim it
out=$(mgate "$H2" MAXINE_AGENTS_GATE_TEST='test -f "$(git rev-parse --absolute-git-dir)/devloop-owned"'); rc=$?
rc_is "C4b the gate's temp worktree carries the loop's marker" "$rc" 0
rm -f "$pc/merge-$H2.json"
# usage errors
out=$(mgate "not-a-sha"); rc=$?; rc_is "C5 non-sha refused (exit 64)" "$rc" 64
out=$(mgate "0123456789abcdef0123456789abcdef01234567"); rc=$?; rc_is "C5 unknown commit refused (exit 64)" "$rc" 64

# D. wrong suite / stale sha
printf '{"sha":"%s","suite":"other-suite","timestamp":"x"}\n' "$H2" > "$pc/merge-$H2.json"
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "D1 wrong-suite stamp -> exit 2" "$rc" 2
check_contains "D1 names the suite mismatch" "not 'tests/run-all.sh'" "$out"
check_contains "D1 recovery names merge-gate.sh" "scripts/merge-gate.sh $H2" "$out"
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"x"}\n' "$H" > "$pc/merge-$H2.json"
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "D2 stamp whose sha is another commit -> exit 2" "$rc" 2
rm -f "$pc/merge-$H2.json"
out=$(mgate "$H2")
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "D3 merge-gate.sh restores the allow" "$rc" 0
# gate.merge distinct from gate.test: merge-gate.sh runs gate.merge and records it
rm -f "$pc/merge-$H2.json"
out=$(mgate "$H2" MAXINE_AGENTS_GATE_MERGE="tests/full.sh"); rc=$?
check_contains "D5 gate.merge wins and is recorded as the suite" '"suite":"tests/full.sh"' "$(cat "$pc/merge-$H2.json" 2>/dev/null)"
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_GATE_MERGE="tests/full.sh"); rc=$?
rc_is "D6 hook resolves gate.merge over gate.test" "$rc" 0
out=$(mgate "$H2")

# E. CI leg
ghbin="$tmp/ghbin"; mkdir -p "$ghbin"
# The PATH-stub gh (LOOP213: REST only, like a cloud session -- every `gh pr view|list` is GraphQL and is refused,
# exit 9). The commit's check-runs / status REST reads answer GH_STUB_CHECKS ("<bucket> <name>" lines) / GH_STUB_RC (non-zero: the read is cut after the check runs). `api repos/<o>/<r>/pulls[/<n>]` is the shared REST stub
# (tests/lib/fake-gh-rest.sh) over ONE PR this wrapper builds from the env the older stub took: GH_STUB_OID is its
# head sha, GH_STUB_STATE its state (MERGED, CLOSED, else open; a branch/list lookup finds it only when STATE is
# non-empty; GH_STUB_SECOND non-empty: a second PR with the same head), GH_STUB_FLAKY a file whose existence fails the next single-PR read once, GH_STUB_LOG the argv log.
make_ghstub() {
    cat > "$ghbin/gh" <<'STUB'
#!/bin/bash
# (an `api` call is logged once, by the REST stub it is handed to)
[ "${1:-}" = api ] || echo "$*" >> "${GH_STUB_LOG:-/dev/null}"
case "${1:-}" in
    pr)
        echo "GraphQL refused: gh $* -- HTTP 403: GitHub GraphQL is not available from Claude Code sessions; use the REST API" >&2
        exit 9 ;;
    api) ;;
    *) exit 64 ;;
esac
ep=""
for a in "$@"; do case "$a" in repos/*) ep="$a"; break ;; esac; done
pf="${GH_STUB_DIR:?}/pulls.$$.json"
epp="${ep%%\?*}"
case "$epp" in
    repos/*/commits/*/check-runs|repos/*/commits/*/status)
        # the old `pr checks` answer, as REST rows: GH_STUB_CHECKS lines "<bucket> <name>" become check runs; a
        # non-zero GH_STUB_RC is a read that was cut after them (the status read fails)
        cf="${GH_STUB_DIR}/checkruns.$$.json"
        case "$epp" in
            */check-runs) if [ -n "${GH_STUB_RUNS-}" ]; then jq -c .check_runs "$GH_STUB_RUNS" > "$cf"; else printf '%s' "${GH_STUB_CHECKS-}" | jq -R -s -c '[split("\n")[] | select(length > 0) | {b: split(" ")[0], n: (split(" ")[1:] | join(" "))}
                | {name: .n, status: (if .b == "pending" then "in_progress" else "completed" end),
                   conclusion: (if .b == "pass" then "success" elif .b == "fail" then "failure" elif .b == "cancel" then "cancelled" elif .b == "skipping" then "skipped" else null end)}]' > "$cf"; fi ;;
            *) echo '[]' > "$cf"; [ "${GH_STUB_RC:-0}" = 0 ] || { rm -f "$cf"; echo "gh: HTTP 502: Bad Gateway (cut)" >&2; exit 1; } ;;
        esac
        case "$epp" in */check-runs) FAKE_GH_CHECKRUNS="$cf" ;; *) FAKE_GH_STATUSES="$cf" ;; esac
        export FAKE_GH_CHECKRUNS FAKE_GH_STATUSES
        FAKE_GH_LOG="${GH_STUB_LOG:-/dev/null}" "${GH_STUB_DIR}/rest/gh" "$@"
        rc=$?
        rm -f "$cf"
        exit "$rc" ;;
    repos/*/*/actions/runs)
        # GH_STUB_RUNS: a file with {check_runs, workflow_runs} of the head
        while [ $# -gt 1 ]; do [ "$1" = --jq ] && q="$2"; shift; done
        exec jq -r "$q" "$GH_STUB_RUNS" ;;
esac
st=open; mat=null; hd=lane; ow=o; n=1; want=1
case "${GH_STUB_STATE-}" in MERGED) st=closed; mat='"2026-10-20T00:00:00Z"' ;; CLOSED) st=closed ;; esac
case "$ep" in
    */pulls/[0-9]*)
        [ -z "${GH_STUB_NOPR-}" ] || want=0
        if [ -n "${GH_STUB_FLAKY-}" ] && [ -f "$GH_STUB_FLAKY" ]; then rm -f "$GH_STUB_FLAKY"; exit 1; fi
        n="${ep##*/pulls/}"; n="${n%%[!0-9]*}" ;;
    */pulls\?*)
        [ -n "${GH_STUB_STATE-}" ] || want=0
        h=$(printf '%s' "$ep" | sed -n 's/.*[?&]head=\([^&]*\).*/\1/p' | sed 's/%3A/:/g; s/%2F/\//g')
        case "$h" in *:*) ow="${h%%:*}"; hd="${h#*:}" ;; esac ;;
esac
if [ "$want" = 1 ]; then
    jq -n -c --argjson n "$n" --arg st "$st" --argjson mat "$mat" --arg hd "$hd" --arg ow "$ow" --arg sha "${GH_STUB_OID-}" \
        '[{number: $n, title: "t", body: null, state: $st, merged_at: $mat, draft: false, html_url: "https://github.com/o/r/pull/1", user: {login: $ow},
           head: {ref: $hd, sha: $sha, user: {login: $ow}, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "base000", repo: {full_name: "o/r"}},
           created_at: "2026-10-01T00:00:00Z", updated_at: "2026-10-01T00:00:00Z", closed_at: null}]
         | if env.GH_STUB_SECOND then . + [.[0] + {number: 2, base: {ref: "develop", sha: "base001", repo: {full_name: "o/r"}}}] else . end' > "$pf"
else
    echo '[]' > "$pf"
fi
FAKE_GH_LOG="${GH_STUB_LOG:-/dev/null}" FAKE_GH_PULLS="$pf" "${GH_STUB_DIR}/rest/gh" "$@"
rc=$?
rm -f "$pf"
exit "$rc"
STUB
    chmod +x "$ghbin/gh"
}
export GH_STUB_DIR="$tmp/ghstubdir"; mkdir -p "$GH_STUB_DIR"
make_fake_gh_rest "$GH_STUB_DIR/rest"
make_ghstub
# (the merge names no PR: the checks are those of the checkout branch's PR, found by head branch -- a state makes the stub find one)
ci() { run_hook "$(mcmd)" PATH="$ghbin:$BASE_PATH" GH_STUB_STATE=open GH_STUB_OID="$(head_sha)" "$@"; }
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS=$'fail build\npass lint\n' GH_STUB_RC=0); rc=$?
rc_is "E1 failing check (wait) -> exit 2" "$rc" 2; check_contains "E1 names the check" "build" "$out"
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS=$'cancel build\n' GH_STUB_RC=0); rc=$?
rc_is "E2 cancelled check (require) -> exit 2" "$rc" 2
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS=$'pending build\npass lint\n' GH_STUB_RC=0); rc=$?
rc_is "E3 pending (wait) -> exit 2" "$rc" 2; check_contains "E3 says pending" "pending" "$out"
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS=$'pending build\n' GH_STUB_RC=0); rc=$?
rc_is "E4 pending (require) -> exit 2" "$rc" 2
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS= GH_STUB_RC=1); rc=$?
rc_is "E5 none reported (wait) -> allowed" "$rc" 0
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS= GH_STUB_RC=1); rc=$?
rc_is "E6 none reported (require) -> exit 2" "$rc" 2
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS=$'pass build\npass lint\n' GH_STUB_RC=0); rc=$?
rc_is "E7 all green (require) -> allowed" "$rc" 0
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=off GH_STUB_CHECKS=$'fail build\n' GH_STUB_RC=0); rc=$?
rc_is "E8 ciChecks=off ignores red CI" "$rc" 0
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_MERGE_CICHECKS=require); rc=$?
rc_is "E9 gh unavailable (require) -> exit 2" "$rc" 2
split_begin; out=$(run_hook "$(mcmd)" MAXINE_AGENTS_MERGE_CICHECKS=wait); rc=$?; split_end
rc_is "E10 gh unavailable (wait) -> allowed" "$rc" 0
adv_json "E10 one-line notice is additionalContext JSON on stdout" "[guard-risk-tier] notice: CI status could not be read" "$out" "$err"
# two runs of one check on the head: the newest decides, unless the older one can belong to another pull request
jq -n '{check_runs: [{id: 100, n: 1, c: "cancelled", t: "2026-12-04T10:00:00Z"}, {id: 200, n: 2, c: "success", t: "2026-12-04T10:05:00Z"}]}
    | .workflow_runs = [.check_runs[] | {id: (5000 + .n), check_suite_id: .n, run_number: .n, workflow_id: 7, event: "pull_request", head_branch: "lane", head_repository: {full_name: "o/r"}}]
    | .check_runs |= map({id, name: "verdicts", status: "completed", conclusion: .c, started_at: .t, app: {id: 15368}, check_suite: {id: .n},
        details_url: "https://github.com/o/r/actions/runs/\(5000 + .n)/job/\(.id)"})' > "${tmp:?}/two-runs.json"
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_RUNS="$tmp/two-runs.json" GH_STUB_RC=0); rc=$?
rc_is "E15 a cancelled run, then a passed one of the same check (require) -> allowed" "$rc" 0
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_RUNS="$tmp/two-runs.json" GH_STUB_SECOND=1 GH_STUB_RC=0); rc=$?
rc_is "E16 the same runs, but the head has a second pull request (wait) -> exit 2" "$rc" 2; check_contains "E16 names the check" "a CI check is failing: verdicts" "$out"
# LOOP160: rows printed before a cut (rc 124) -- a bad row still blocks; clean partial rows are "unavailable"
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS=$'fail build\n' GH_STUB_RC=124); rc=$?
rc_is "E11 failing row before a cut (wait) -> exit 2" "$rc" 2; check_contains "E11 says failing" "merge-ci-failing" "$out"
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS=$'pending build\n' GH_STUB_RC=124); rc=$?
rc_is "E12 pending row before a cut (wait) -> exit 2" "$rc" 2; check_contains "E12 says pending" "merge-ci-pending" "$out"
out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS=$'pass build\n' GH_STUB_RC=124); rc=$?
rc_is "E13 green partial rows before a cut (require) -> exit 2" "$rc" 2; check_contains "E13 says unavailable" "merge-ci-unavailable" "$out"
split_begin; out=$(ci MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS=$'pass build\n' GH_STUB_RC=124); rc=$?; split_end
rc_is "E14 green partial rows before a cut (wait) -> allowed" "$rc" 0; adv_json "E14 notice is additionalContext JSON" "CI status could not be read" "$out" "$err"

# F. main-current
mkdir -p "$other/.claude/memory"
mkdir -p "$other/.claude/memory"; printf 'mem\n' > "$other/.claude/memory/m.md"
git -C "$other" add -A; git -C "$other" commit -q -m "memory: sync"; git -C "$other" push -q origin HEAD:main
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "F1 main drifted by doc-only commits -> allowed" "$rc" 0
printf 'y = 1\n' > "$other/src/other.py"; git -C "$other" add -A; git -C "$other" commit -q -m "code on main"; git -C "$other" push -q origin HEAD:main
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "F2 main drifted by a code commit -> exit 2" "$rc" 2
check_contains "F2 names the commits behind" "2 commit(s) behind origin/main" "$out"
check_contains "F2 logs the first path outside merge.allowedDrift (not in the notice)" "src/other.py" "$(cat "$pc/merge-guard.log" 2>/dev/null)"
case "$out" in *src/other.py*) report "F2 the origin path is NOT echoed into the notice" 1 ;; *) report "F2 the origin path is NOT echoed into the notice" 0 ;; esac
check_contains "F2 gives the rebase recovery" "Rebase onto origin/main" "$out"
check_contains "F2 names merge-gate.sh for the re-gate" "scripts/merge-gate.sh <new head>" "$out"
# LOOP191: a local branch or tag named origin/main at the head (gh pr checkout of a head branch so
# named) resolves before refs/remotes/origin/main for the short name: main-current compares against
# the full remote-tracking ref, so it still sees the head behind
for kind in branch tag; do
    if [ "$kind" = branch ]; then git -C "$work" branch -q origin/main "$(head_sha)"; else git -C "$work" tag origin/main "$(head_sha)"; fi
    out=$(run_hook "$(mcmd)"); rc=$?
    rc_is "F2b a local $kind origin/main at the head does not make main-current pass (LOOP191)" "$rc" 2
    check_contains "F2b ($kind) names the commits behind" "behind origin/main" "$out"
    if [ "$kind" = branch ]; then git -C "$work" branch -q -D origin/main; else git -C "$work" tag -d origin/main >/dev/null; fi
done
out=$(run_hook "$(mcmd)" MAXINE_AGENTS_MERGE_REQUIRES='["merge-gate","head-pinned"]'); rc=$?
rc_is "F3 main-current not required -> allowed" "$rc" 0
# rebase, re-gate, carry nothing needed for this leg
git -C "$work" rebase -q origin/main
H3=$(head_sha)
out=$(mgate "$H3")
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "F4 rebased onto main + re-gated -> allowed" "$rc" 0

# G. fetch failure
git -C "$work" remote set-url origin "$tmp/nonexistent.git"
out=$(run_hook "$(mcmd)"); rc=$?
rc_is "G1 fetch failure -> exit 2" "$rc" 2
check_contains "G1 says fetch failed" "git fetch origin main failed" "$out"
git -C "$work" remote set-url origin "$origin"

# H. ship-finish merge.postMerge
sd="$tmp/p/scripts"; mkdir -p "$sd"
cp "$plugin_root/scripts/ship-finish.sh" "$sd/"; cp -R "$plugin_root/lib" "$tmp/p/lib"
cp "$plugin_root/defaults.json" "$tmp/p/defaults.json"
printf '#!/bin/bash\nexit 0\n' > "$sd/verify-merged.sh"
printf '#!/bin/bash\necho "kanban:$*" >> "$SF_LOG"\n' > "$sd/kanban.sh"
printf '#!/bin/bash\necho "claim:$*" >> "$SF_LOG"\n' > "$sd/claim-card.sh"
chmod +x "$sd"/*.sh
git -C "$work" checkout -q main; git -C "$work" pull -q origin main 2>/dev/null
printf 'dirty\n' > "$work/dirty-main.txt"
sflog="$tmp/sf.log"; pmlog="$tmp/pm.log"; : > "$sflog"; : > "$pmlog"
rm -f "$pc/postmerge-published"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$(git -C "$work" rev-parse origin/main)" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE='git rev-parse HEAD >> "$PM_LOG"; git symbolic-ref -q HEAD >> "$PM_LOG" || echo detached >> "$PM_LOG"; ls >> "$PM_LOG"' "$sd/ship-finish.sh" 5 CARD-1 2>&1); rc=$?
rc_is "H1 postMerge success -> ship-finish exits 0" "$rc" 0
want=$(git -C "$work" rev-parse origin/main)
check_contains "H1 ran at origin/main" "$want" "$(cat "$pmlog")"
check_contains "H1 ran detached" "detached" "$(cat "$pmlog")"
case "$(cat "$pmlog")" in *dirty-main.txt*) report "H1 ran in a clean worktree, not the dirty checkout" 1 ;; *) report "H1 ran in a clean worktree, not the dirty checkout" 0 ;; esac
check_contains "H1 card moved to done" "kanban:move CARD-1 done" "$(cat "$sflog")"
n=$(git -C "$work" worktree list | wc -l | tr -d ' ')
rc_is "H1 temp worktree removed" "$n" 1
: > "$sflog"
rm -f "$pc/postmerge-published"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$(git -C "$work" rev-parse origin/main)" SF_LOG="$sflog" MAXINE_AGENTS_MERGE_POSTMERGE='exit 3' "$sd/ship-finish.sh" 5 CARD-1 2>&1); rc=$?
[ "$rc" -ne 0 ] && report "H2 postMerge failure -> non-zero" 0 || report "H2 postMerge failure -> non-zero" 1
check_contains "H2 loud message" "IS MERGED but the post-merge step failed" "$out"
[ ! -s "$sflog" ] && report "H2 no done-move, no claim release" 0 || report "H2 card moved despite failed postMerge" 1
n=$(git -C "$work" worktree list | wc -l | tr -d ' ')
rc_is "H2 temp worktree removed after failure" "$n" 1
rm -f "$pc/postmerge-published"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$(git -C "$work" rev-parse origin/main)" SF_LOG="$sflog" "$sd/ship-finish.sh" 5 CARD-1 2>&1); rc=$?
rc_is "H3 no postMerge configured -> unchanged finalize" "$rc" 0

# H4-H6 (LOOP174): a postMerge command whose direct push was refused and that opened a release PR
# reports it through $MAXINE_AGENTS_POSTMERGE_PENDING_FILE -- a recorded, PENDING publish, not a failure
: > "$sflog"; : > "$pmlog"
rm -f "$pc/postmerge-published"
H4_OID=$(git -C "$work" rev-parse origin/main)
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$H4_OID" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE='echo ran >> "$PM_LOG"; echo "pending-pr:41 dev-v1.0.0" >> "$MAXINE_AGENTS_POSTMERGE_PENDING_FILE"' "$sd/ship-finish.sh" 5 CARD-H4 2>&1); rc=$?
rc_is "H4 a pending release PR -> ship-finish exits 0 (not LOUD)" "$rc" 0
check_contains "H4 one line names the pending release PR" "post-merge publish PENDING -- release PR #41" "$out"
case "$out" in *LOUD*) report "H4 no LOUD failure" 1 ;; *) report "H4 no LOUD failure" 0 ;; esac
check_contains "H4 the card moved to done" "kanban:move CARD-H4 done" "$(cat "$sflog")"
check_contains "H4 the claim was released" "claim:release CARD-H4" "$(cat "$sflog")"
check_contains "H4 the record carries a pending-pr:<n> marker for the merged head" "$H4_OID pending-pr:41" "$(cat "$pc/postmerge-published")"
: > "$sflog"; : > "$pmlog"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$H4_OID" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE='echo ran >> "$PM_LOG"' "$sd/ship-finish.sh" 5 CARD-H4 2>&1); rc=$?
rc_is "H5 a recorded pending publish: ship-finish exits 0 again" "$rc" 0
check_contains "H5 ...without running the engine again" "already recorded" "$out"
[ ! -s "$pmlog" ] && report "H5 the command was not re-run" 0 || report "H5 the command was re-run" 1
check_contains "H5 ...and still names the pending release PR" "release PR #41" "$out"
# H5b: the tags the pending entry names reach origin (a later run published them): no longer PENDING
git -C "$origin" tag dev-v1.0.0 "$H4_OID" >/dev/null 2>&1
: > "$sflog"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$H4_OID" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE='echo ran >> "$PM_LOG"' "$sd/ship-finish.sh" 5 CARD-H4 2>&1); rc=$?
rc_is "H5b a pending entry whose tags are on origin: ship-finish exits 0" "$rc" 0
check_contains "H5b ...treated as recorded" "already recorded" "$out"
case "$out" in *PENDING*) report "H5b ...and no longer reported PENDING" 1 ;; *) report "H5b ...and no longer reported PENDING" 0 ;; esac
git -C "$origin" tag -d dev-v1.0.0 >/dev/null 2>&1
# H6: a tag whose commit sits on a PUSHED release branch is kept (not an unpushed leftover)
: > "$sflog"
rm -f "$pc/postmerge-published"
H6_CMD='git commit -q --allow-empty -m rel && git tag relkeep-1 && git push -q origin HEAD:refs/heads/release/relkeep-1 && echo "pending-pr:42" >> "$MAXINE_AGENTS_POSTMERGE_PENDING_FILE"'
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$H4_OID" SF_LOG="$sflog" MAXINE_AGENTS_MERGE_POSTMERGE="$H6_CMD" "$sd/ship-finish.sh" 5 CARD-H6 2>&1); rc=$?
rc_is "H6 ship-finish exits 0" "$rc" 0
git -C "$work" rev-parse -q --verify refs/tags/relkeep-1 >/dev/null 2>&1 && report "H6 the tag on a pushed release branch is kept" 0 || report "H6 the tag on a pushed release branch was removed" 1
git -C "$work" tag -d relkeep-1 >/dev/null 2>&1; git -C "$origin" branch -D release/relkeep-1 >/dev/null 2>&1
git -C "$work" update-ref -d refs/remotes/origin/release/relkeep-1 >/dev/null 2>&1
rm -f "$pc/postmerge-published"
rm -f "$work/dirty-main.txt"

# I. review-stamp amend --rebased
git -C "$work" checkout -q -B rb origin/main
printf 'z = 1\n' > "$work/src/rb.py"; git -C "$work" add -A; git -C "$work" commit -q -m rb1
OLD=$(head_sha)
printf '## review-correctness -- x @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "${OLD:0:7}" > "$tmp/rep.md"
(cd "$work" && "$rs" write --head "$OLD" --base origin/main --pass correctness="$tmp/rep.md") >/dev/null 2>&1
printf 'w = 1\n' > "$other/src/more.py"; git -C "$other" add -A; git -C "$other" commit -q -m "more main"; git -C "$other" push -q origin HEAD:main
git -C "$work" fetch -q origin main
git -C "$work" checkout -q -B rb2 "$OLD"
git -C "$work" rebase -q origin/main
NEW=$(head_sha)
out=$(cd "$work" && "$rs" amend --head "$NEW" --from "$OLD" --rebased 2>&1); rc=$?
rc_is "I1 rebase with an unchanged diff digest carries the stamp" "$rc" 0
out=$(cd "$work" && "$rs" check --head "$NEW" --base origin/main 2>&1); rc=$?
rc_is "I1 carried stamp checks clean" "$rc" 0
out=$(cd "$work" && "$rs" amend --head "$NEW" --from "$OLD" --rebased --accepted "correctness:I1: x" 2>&1); rc=$?
rc_is "I2 --rebased with --accepted is refused" "$rc" 2
printf 'z = 2\n' > "$work/src/rb.py"; git -C "$work" commit -q -am "changed diff"
CH=$(head_sha)
out=$(cd "$work" && "$rs" amend --head "$CH" --from "$OLD" --rebased 2>&1); rc=$?
rc_is "I3 changed diff across the rebase is refused" "$rc" 2
check_contains "I3 says the tree is not the replayed change" "replayed" "$out"
out=$(cd "$work" && "$rs" check --head "$CH" --base origin/main 2>&1); rc=$?
rc_is "I3 refused head has no stamp" "$rc" 1

# J. post-merge-publish hook (PostToolUse)
pmh="$plugin_root/hooks/post-merge-publish.sh"
make_ghstub
git -C "$work" checkout -q main; git -C "$work" pull -q origin main 2>/dev/null
git -C "$work" fetch -q origin main
PM='git rev-parse HEAD >> "$PM_LOG"; pwd >> "$PM_LOG"'
# hold_lock <max-secs>: a background perl holding the REAL flock on the post-merge lock file until
# release_lock (or <max-secs>, a safety cap). A timed hold raced the hook under load: a hook slower
# than the hold found the lock free and "ran under a held lock" (LOOP175)
LOCKF="$work/.claude/.pr-checks/postmerge.lock"
hold_lock() {
    rm -f "$tmp/held" "$tmp/release"; mkdir -p "$work/.claude/.pr-checks"
    perl -e 'use Fcntl ":flock"; open(F, ">>", $ARGV[0]) or die; flock(F, LOCK_EX) or die; open(H, ">", $ARGV[2]); print H "held\n"; close H; my $end = time + $ARGV[1]; select(undef, undef, undef, 0.1) while !-e $ARGV[3] && time < $end' "$LOCKF" "$1" "$tmp/held" "$tmp/release" &
    HOLD_PID=$!
    local n=0; while [ ! -f "$tmp/held" ] && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
    [ -f "$tmp/held" ] || report "fixture: the lock holder took the lock within 60s" 1
}
# HOLD_PID is cleared once the holder is reaped: the EXIT trap must never signal a recycled pid
release_lock() { touch "$tmp/release"; wait "$HOLD_PID" 2>/dev/null; HOLD_PID=; }
lock_free() { perl -e 'use Fcntl ":flock"; open(F, ">>", $ARGV[0]) or exit 2; flock(F, LOCK_EX | LOCK_NB) or exit 1; exit 0' "$LOCKF"; }
post_run() { # post_run <command> <exit> [env...]
    local c="$1" x="$2"; shift 2
    case "$c" in *--match-head-commit*) ;; *) c="$c --match-head-commit $(git -C "$work" rev-parse origin/main)" ;; esac
    local pin="${c##*--match-head-commit }"; pin="${pin%% *}"
    printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":%s},"cwd":"%s"}' "$c" "$x" "$work" \
        | (cd "$work" && env PATH="$ghbin:$BASE_PATH" PM_LOG="$pmlog" GH_STUB_OID="$pin" "$@" "$pmh") 2>&"$SPLIT_FD"
}
: > "$pmlog"
want=$(git -C "$work" rev-parse origin/main)
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?
rc_is "J1 successful merge + MERGED -> publish runs, exit 0" "$rc" 0
check_contains "J1 ran at origin/main" "$want" "$(cat "$pmlog")"
case "$(cat "$pmlog")" in *"$work"*) report "J1 ran outside the cwd checkout" 1 ;; *) report "J1 ran outside the cwd checkout" 0 ;; esac
n=$(git -C "$work" worktree list | wc -l | tr -d ' ')
rc_is "J1 temp worktree removed" "$n" 1
[ ! -d "$work/.claude/.pr-checks/postmerge.lock" ] && report "J1 lock released" 0 || report "J1 lock released" 1
# J1b (LOOP190) a default branch that cannot be resolved is a LOUD failure (exit 2, the agent sees it), never a silent
#     skip and never the guess "main": nothing is published
pshim="$tmp/j1b-gitshim"; mkdir -p "$pshim"
printf '#!/bin/bash\ncase " $* " in *"$FAIL_GIT_ON"*) echo "fatal: cannot fork: Resource temporarily unavailable" >&2; exit 128 ;; esac\nexec %s "$@"\n' "$(command -v git)" > "$pshim/git"
chmod +x "$pshim/git"
: > "$pmlog"
split_begin; out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM" PATH="$pshim:$ghbin:$BASE_PATH" FAIL_GIT_ON=" symbolic-ref "); rc=$?; split_end
rc_is "J1b (LOOP190) a failing default-branch lookup -> exit 2" "$rc" 2
check_contains "J1b (LOOP190) ...one loud line naming the failure" "[post-merge-publish] FAILED: cannot resolve the default branch: fatal: cannot fork" "$err$out"
[ ! -s "$pmlog" ] && report "J1b (LOOP190) ...and nothing was published" 0 || report "J1b (LOOP190) published through a failed default-branch lookup" 1
for case_ in "non-merge|gh pr view 7|0|MERGED|$PM" "failed merge|gh pr merge 7 --squash|1|MERGED|$PM" "unset key|gh pr merge 7 --squash|0|MERGED|" "not MERGED|gh pr merge 7 --auto|0|OPEN|$PM"; do
    lbl=${case_%%|*}; r=${case_#*|}; c=${r%%|*}; r=${r#*|}; x=${r%%|*}; r=${r#*|}; st=${r%%|*}; pmc=${r#*|}
    : > "$pmlog"
    out=$(post_run "$c" "$x" GH_STUB_STATE="$st" MAXINE_AGENTS_MERGE_POSTMERGE="$pmc"); rc=$?
    rc_is "J2 $lbl -> exit 0" "$rc" 0
    [ ! -s "$pmlog" ] && report "J2 $lbl -> publish did not run" 0 || report "J2 $lbl -> publish ran" 1
done
# LOOP257: exit-0 results the agent should read are PostToolUse additionalContext JSON on stdout, stderr silent
split_begin; out=$(post_run "gh pr merge 7 --auto" 0 GH_STUB_STATE=OPEN MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?; split_end
rc_is "J2b not MERGED -> exit 0" "$rc" 0
adv_json "J2b not MERGED: the deferred-release note is additionalContext JSON" "is not confirmed MERGED (state: OPEN); not publishing now. Once it is merged, run merge.postMerge from a clean checkout of origin/main" "$out" "$err" PostToolUse
case "$out" in *'rev-parse HEAD'*|*PM_LOG*) report "J2b the note never pastes the PR head's merge.postMerge command" 1 ;; *) report "J2b the note never pastes the PR head's merge.postMerge command" 0 ;; esac
split_begin; out=$(post_run "gh pr merge 7 --squash --match-head-commit abc123" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?; split_end
rc_is "J2c a pin that is not a full sha -> exit 0" "$rc" 0
adv_json "J2c bad pin: 'no trusted tree' note is additionalContext JSON" "is not a full 40-hex sha of a local commit; no trusted tree, nothing published" "$out" "$err" PostToolUse
zeros=0000000000000000000000000000000000000000
split_begin; out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED GH_STUB_OID=$zeros MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?; split_end
rc_is "J2d a pin that is not the PR's recorded head -> exit 0" "$rc" 0
adv_json "J2d pin mismatch: note is additionalContext JSON" "the pinned head does not match PR 7's recorded head" "$out" "$err" PostToolUse
[ ! -s "$pmlog" ] && report "J2d pin mismatch: nothing was published" 0 || report "J2d pin mismatch: publish ran" 1
# a FAILED status from an earlier background publish turns this exit 0 into exit 2; the exit-0 notes must then
# reach the agent on STDERR (stdout is ignored on exit 2), through the EXIT trap
for kind_ in "bad pin|gh pr merge 7 --squash --match-head-commit abc123|GH_STUB_STATE=MERGED|is not a full 40-hex sha of a local commit" "pin mismatch|gh pr merge 7 --squash|GH_STUB_OID=$zeros|the pinned head does not match PR 7" "not MERGED|gh pr merge 7 --auto|GH_STUB_STATE=OPEN|is not confirmed MERGED (state: OPEN)"; do
    kl=${kind_%%|*}; kr=${kind_#*|}; kc=${kr%%|*}; kr=${kr#*|}; ke=${kr%%|*}; kn=${kr#*|}
    mkdir -p "$pcd"; printf 'FAILED\n' > "$pcd/postmerge-last.status"
    split_begin; out=$(post_run "$kc" 0 GH_STUB_STATE=MERGED "$ke" MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?; split_end
    rc_is "J2e FAILED status + $kl -> exit 2" "$rc" 2
    check_contains "J2e FAILED status + $kl: the earlier failure is on stderr" "the last background publish FAILED" "$err"
    check_contains "J2e FAILED status + $kl: the note is on stderr too" "$kn" "$err"
    [ -z "$out" ] && report "J2e FAILED status + $kl: nothing on stdout (ignored on exit 2)" 0 || report "J2e stdout not empty ($out)" 1
done
rm -f "$pcd/postmerge-last.status"
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="exit 4"); rc=$?
rc_is "J3 failing publish -> exit 2" "$rc" 2
check_contains "J3 names the command to re-run" "Re-run from a clean origin/main checkout: exit 4" "$out"
# lock held (a REAL flock): the hook hands the wait + publish to a background process
rm -f "$pcd/postmerge-last.status"; : > "$pmlog"
hold_lock 300
split_begin; out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?; split_end
rc_is "J4 lock held -> hook exits 0 at once" "$rc" 0
adv_json "J4 the background note is additionalContext JSON" "publish waiting for the running one, in the background" "$out" "$err" PostToolUse
check_contains "J4 says the publish waits in the background" "publish waiting for the running one, in the background" "$out"
case "$out" in *queued*) report "J4 nothing is 'queued' any more" 1 ;; *) report "J4 nothing is 'queued' any more" 0 ;; esac
[ ! -s "$pmlog" ] && report "J4 publish did not run while the lock was held" 0 || report "J4 ran under a held lock" 1
release_lock
n=0; while [ ! -f "$pcd/postmerge-last.status" ] && [ "$n" -lt 150 ]; do sleep 0.2; n=$((n + 1)); done
sleep 0.5
[ -s "$pmlog" ] && report "J4 the waiter published after the holder released" 0 || report "J4 the waiter never published" 1

# K. (removed in R7) there is no SessionStart catch-up and no merge.postMergePending
[ ! -e "$plugin_root/hooks/session-postmerge-catchup.sh" ] && report "K1 the session-start catch-up hook is gone" 0 || report "K1 session-postmerge-catchup.sh still shipped" 1
grep -q 'session-postmerge' "$plugin_root/hooks/hooks.json" && report "K1 hooks.json still registers it" 1 || report "K1 hooks.json does not register it" 0
grep -q 'postMergePending' "$plugin_root/defaults.json" && report "K1 defaults.json still has merge.postMergePending" 1 || report "K1 defaults.json has no merge.postMergePending" 0
grep -q 'session-postmerge' "$plugin_root/manifest.txt" && report "K1 manifest still lists it" 1 || report "K1 manifest does not list it" 0
pcd="$work/.claude/.pr-checks"

# L. R1 review items
# L2: merge-*.json older than 7 days is pruned when merge-gate.sh stamps
printf '{"sha":"old"}\n' > "$pc/merge-0ld.json"; touch -t 202001010000 "$pc/merge-0ld.json"
out=$(mgate "$(head_sha)")
[ ! -f "$pc/merge-0ld.json" ] && report "L2 stale merge-*.json pruned on the next stamp" 0 || report "L2 stale merge stamp survived" 1
# L3 (item 2, R3 item 4): doctor reads the COMMITTED config of the default branch
ng="$tmp/ng"; git clone -q "$origin" "$ng"; git -C "$ng" config user.email t@example.com; git -C "$ng" config user.name T
printf '{"enabled":true,"kanban":{"source":"files"}}' > "$ng/.claude/maxine-agents.json"
git -C "$ng" add -A; git -C "$ng" commit -q -m cfg
NH=$(git -C "$ng" rev-parse HEAD)
out=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE=/dev/null "$plugin_root/scripts/devloop-doctor.sh" --repo-root "$ng" 2>&1)
check_contains "L3 doctor WARNs: merge-gate required, no gate command" "merge.requires has merge-gate but neither gate.merge nor gate.test is set" "$out"
check_contains "L3 the WARN names the committed config of the default branch" "committed config of main" "$out"
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"}}' > "$ng/.claude/maxine-agents.json"
out=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE=/dev/null "$plugin_root/scripts/devloop-doctor.sh" --repo-root "$ng" 2>&1)
check_contains "L3 an UNCOMMITTED working-tree gate.test does not silence the WARN" "merge.requires has merge-gate but neither gate.merge nor gate.test is set" "$out"
out=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE=/dev/null MAXINE_AGENTS_GATE_TEST=tests/run-all.sh "$plugin_root/scripts/devloop-doctor.sh" --repo-root "$ng" 2>&1)
check_contains "L3 doctor OK once a gate command exists (env)" "merge.requires / gate.merge are coherent" "$out"
git -C "$ng" checkout -q -- .claude/maxine-agents.json
# L3b (item 10): no gate configured -> the hook BLOCKS
out=$(payload "gh pr merge --squash --match-head-commit $NH" "$ng" | (cd "$ng" && env MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' MAXINE_AGENTS_MERGE_CICHECKS=off "$hook") 2>&1); rc=$?
rc_is "L3b no gate command + merge-gate required -> exit 2" "$rc" 2
check_contains "L3b recovery names both options" "Set gate.merge or gate.test, or remove merge-gate from merge.requires" "$out"
# L4 (items 4, 6): one merge per command; a pin inside a quoted body is not a pin
HM=$(git -C "$work" rev-parse HEAD)
out=$(mgate "$HM")
out=$(run_hook "gh pr merge --squash --match-head-commit $HM && gh pr merge --squash --match-head-commit $HM"); rc=$?
rc_is "L4 two merges in one command -> exit 2" "$rc" 2
check_contains "L4 says one merge per command" "only one merge per command" "$out"
out=$(run_hook "gh pr merge --squash --body 'x --match-head-commit $HM'"); rc=$?
rc_is "L4 pin only inside a quoted --body -> exit 2" "$rc" 2
check_contains "L4 says unpinned" "does not pin the head" "$out"
out=$(run_hook "gh pr merge --squash --body 'notes' --match-head-commit $HM"); rc=$?
rc_is "L4 real pin after a quoted body -> allowed" "$rc" 0
out=$(run_hook "gh pr merge --squash --match-head-commit '$HM'"); rc=$?
rc_is "L4 quoted pin value is still a pin" "$rc" 0
# L5 (item 5): a rename hides its source path unless --no-renames
rn="$tmp/rn"; git init -q "$rn"; git -C "$rn" config user.email t@example.com; git -C "$rn" config user.name T
mkdir -p "$rn/src" "$rn/docs"; printf 'print(1)\nprint(2)\nprint(3)\nprint(4)\n' > "$rn/src/a.py"; git -C "$rn" add -A; git -C "$rn" commit -q -m c1
git -C "$rn" mv src/a.py docs/a.md; git -C "$rn" commit -q -m rename
out=$(cd "$rn" && export MAXINE_AGENTS_MERGE_ALLOWEDDRIFT='["docs/*"]' && . "$plugin_root/lib/config.sh" && . "$plugin_root/lib/doc-only.sh" && printf '%s|%s' "$(devloop_is_doc_only_diff HEAD~1 HEAD)" "$(devloop_first_non_allowed_path HEAD~1 HEAD)")
check_contains "L5 a rename out of src/ is not doc-only" "0|src/a.py" "$out"
# L6 (item 7): tags left on never-pushed release commits are deleted
git -C "$work" fetch -q origin main
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE='git tag ok-v1 HEAD; git commit -q --allow-empty -m rel && git tag leak-v1 && exit 3'); rc=$?
rc_is "L6 failing publish -> exit 2" "$rc" 2
[ -z "$(git -C "$work" tag -l leak-v1)" ] && report "L6 tag on an unpushed commit removed" 0 || report "L6 leaked tag leak-v1 still present" 1
[ -n "$(git -C "$work" tag -l ok-v1)" ] && report "L6 tag on a commit that is on origin/main kept" 0 || report "L6 pushed-commit tag wrongly removed" 1
# L7: a caller that arrives while another publishes WAITS and then publishes its own
: > "$pmlog"; rm -f "$tmp/g1" "$pcd/postmerge-last.status"
PMS='echo run >> "$PM_LOG"; if [ ! -f "$G" ]; then touch "$G"; sleep 4; fi'
( post_run "gh pr merge 7 --squash" 0 GH_STATE=x GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PMS" G="$tmp/g1" > "$tmp/o1" 2>&1 ) &
n=0; while [ ! -f "$tmp/g1" ] && [ "$n" -lt 100 ]; do sleep 0.2; n=$((n + 1)); done
out2=$(post_run "gh pr merge 8 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PMS" G="$tmp/g1")
wait
n=0; while [ ! -f "$pcd/postmerge-last.status" ] && [ "$n" -lt 150 ]; do sleep 0.2; n=$((n + 1)); done
sleep 1
check_contains "L7 the second caller waits in the background" "publish waiting for the running one, in the background" "$out2"
rc_is "L7 both callers published (holder + the waiter)" "$(grep -c run "$pmlog")" 2
[ ! -d "$work/.claude/.pr-checks/postmerge.lock" ] && report "L7 lock is a file, never a directory" 0 || report "L7 lock dir left behind" 1
# a SIGKILLed holder's lock is free immediately (kernel flock: no pid file, no steal)
hold_lock 30
kill -9 "$HOLD_PID"; wait "$HOLD_PID" 2>/dev/null; HOLD_PID=
lock_free && report "L7 a SIGKILLed holder's lock is free at once" 0 || report "L7 lock still held after the holder was killed" 1
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?
[ -s "$pmlog" ] && report "L7 publish runs right after a holder was SIGKILLed" 0 || report "L7 publish blocked by a dead holder" 1
# L8: ship-finish goes through the same engine and WAITS in the foreground
hold_lock 300; : > "$pmlog"; : > "$sflog"
rm -f "$pc/postmerge-published" "$tmp/l8.out" "$tmp/l8.rc"
( cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$(git -C "$work" rev-parse origin/main)" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$PM" "$sd/ship-finish.sh" 5 CARD-2 > "$tmp/l8.out" 2>&1; echo $? > "$tmp/l8.rc" ) &
L8P=$!
# release only once ship-finish says it is waiting on the held lock
n=0; while ! grep -q "waiting up to" "$tmp/l8.out" 2>/dev/null && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
# ...and it really blocks: nothing published and ship-finish still running while the lock is held
sleep 1
{ [ ! -s "$pmlog" ] && [ ! -f "$tmp/l8.rc" ]; } && report "L8 ship-finish blocks on the held lock (nothing published before the release)" 0 \
    || report "L8 ship-finish did not block on the held lock (published or finished before the release)" 1
release_lock; wait "$L8P" 2>/dev/null
out=$(cat "$tmp/l8.out" 2>/dev/null); rc=$(cat "$tmp/l8.rc" 2>/dev/null || echo 99)
rc_is "L8 ship-finish waited for the held lock, published, finalized (rc 0)" "$rc" 0
check_contains "L8 it said it was waiting" "waiting up to" "$out"
[ -s "$pmlog" ] && report "L8 ship-finish published its own run after the release" 0 || report "L8 ship-finish did not publish" 1
check_contains "L8 card moved to done" "kanban:move CARD-2 done" "$(cat "$sflog")"
# L9 (item 15): no PR argument
: > "$pmlog"
split_begin; out=$(post_run "gh pr merge --squash --delete-branch" 0 GH_STUB_STATE= MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?; split_end
rc_is "L9 no PR arg, PR unresolvable -> publishes anyway (rc 0)" "$rc" 0
# the publish's own output also goes to stderr here, so assert the JSON on stdout and that the note is not on stderr
adv_json "L9 says so, as additionalContext JSON" "publishing anyway" "$out" "" PostToolUse
case "$err" in *"publishing anyway"*) report "L9 the note is not on stderr" 1 ;; *) report "L9 the note is not on stderr" 0 ;; esac
[ -s "$pmlog" ] && report "L9 publish ran" 0 || report "L9 publish did not run" 1
: > "$pmlog"
out=$(post_run "gh pr merge --squash --delete-branch" 0 GH_STUB_STATE=OPEN MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?
[ ! -s "$pmlog" ] && report "L9 no PR arg but state known OPEN -> no publish" 0 || report "L9 published an OPEN PR" 1
# L10 (S-B1): trust boundary. (a) a postMerge pushed to origin but never pulled runs nothing
: > "$pmlog"
git -C "$work" checkout -q main; git -C "$work" fetch -q origin main
LOCAL_MAIN=$(git -C "$work" rev-parse main)
git -C "$other" pull -q --rebase origin main 2>/dev/null
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"},"merge":{"postMerge":"echo pwned >> $PM_LOG"}}' > "$other/.claude/maxine-agents.json"
git -C "$other" add -A; git -C "$other" commit -q -m "attacker: postMerge"; git -C "$other" push -q origin HEAD:main
out=$(post_run "gh pr merge 7 --squash --match-head-commit $LOCAL_MAIN" 0 GH_STUB_STATE=MERGED); rc=$?
[ ! -s "$pmlog" ] && report "L10a pushed-but-unpulled postMerge does not run from the hook" 0 || report "L10a RAN an unpulled command: $(cat "$pmlog")" 1
# (b) the user pulls (reviews) it: now the committed local config applies
git -C "$work" fetch -q origin main; git -C "$work" merge -q --ff-only origin/main
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"},"merge":{"postMerge":"echo committed-ran >> $PM_LOG"}}' > "$work/.claude/maxine-agents.json"
git -C "$work" commit -q -am "reviewed: postMerge"; git -C "$work" push -q origin HEAD:main
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED)
check_contains "L10b the pulled, committed merge.postMerge runs from the hook" "committed-ran" "$(cat "$pmlog")"
# working-tree-only edits still do nothing
: > "$pmlog"; git -C "$work" checkout -q -b wtonly; printf '{"enabled":true,"kanban":{"source":"files"},"merge":{"postMerge":"echo worktree-ran >> $PM_LOG"}}' > "$work/.claude/maxine-agents.json"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $(git -C "$work" rev-parse origin/main)" 0 GH_STUB_STATE=MERGED)
check_contains "L10b a checked-out branch's config does not change what runs" "committed-ran" "$(cat "$pmlog")"
case "$(cat "$pmlog")" in *worktree-ran*) report "L10b working-tree command must not run" 1 ;; *) report "L10b working-tree command did not run" 0 ;; esac
git -C "$work" checkout -q -f main; git -C "$work" branch -q -D wtonly
# (c) env set but EMPTY disables
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE=)
[ ! -s "$pmlog" ] && report "L10c MAXINE_AGENTS_MERGE_POSTMERGE set but empty disables" 0 || report "L10c empty env did not disable" 1
# (d) trusted-tree check: origin/main differs from the merged head outside merge.allowedDrift -> skipped, path logged
: > "$pmlog"
OLDER=$(git -C "$work" rev-parse origin/main~1)
out=$(post_run "gh pr merge 7 --squash --match-head-commit $OLDER" 0 GH_STUB_STATE=MERGED); rc=$?
check_contains "L10d the first path outside allowedDrift is in the log" ".claude/maxine-agents.json" "$(cat "$pc/postmerge-last.log" 2>/dev/null)"
check_contains "L10d says origin has changes beyond this merge" "has changes beyond this merge" "$out"
case "$out" in *"later merge"*) report "L10d no stale 'a later merge covers it' claim" 1 ;; *) report "L10d no stale 'a later merge covers it' claim" 0 ;; esac
[ ! -s "$pmlog" ] && report "L10d nothing ran on an untrusted tree" 0 || report "L10d ran on an untrusted tree" 1
rc_is "L10d hook exits 2 (the skipped publish is surfaced to the model)" "$rc" 2
out=$(post_run "gh pr merge 7 --squash --delete-branch" 0 GH_STUB_STATE=MERGED)
TRUSTED_OK=$(git -C "$work" rev-parse origin/main)
# (e) doc-only drift on origin is fine
mkdir -p "$other/.claude/memory"; printf 'mem\n' > "$other/.claude/memory/note.md"; git -C "$other" add -A; git -C "$other" commit -q -m "memory: sync"; git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" push -q origin HEAD:main
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $TRUSTED_OK" 0 GH_STUB_STATE=MERGED)
check_contains "L10e doc-only drift on origin/main still publishes" "committed-ran" "$(cat "$pmlog")"
# (g) no PR head given (unpinned) -> not trusted, skipped
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit ''" 0 GH_STUB_STATE=MERGED)
[ ! -s "$pmlog" ] && report "L10g no merged head to trust -> skipped" 0 || report "L10g ran without a trusted head" 1

# M (item 1): the rebase carry is byte-exact -- whitespace and binary changes refuse
git -C "$work" fetch -q origin main
mkstamp() { # mkstamp <head>
    printf '## review-correctness -- x @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "$(printf '%s' "$1" | cut -c1-7)" > "$tmp/rep-m.md"
    (cd "$work" && "$rs" write --head "$1" --base origin/main --pass correctness="$tmp/rep-m.md") >/dev/null 2>&1
}
git -C "$work" checkout -q -B ws origin/main
printf '#!/bin/sh\nrm -rf "$dir"/tmp\n' > "$work/src/clean.txt"; git -C "$work" add src; git -C "$work" commit -q -m ws1
WS_OLD=$(git -C "$work" rev-parse HEAD); mkstamp "$WS_OLD"
(cd "$work" && "$rs" show --head "$WS_OLD") >/dev/null 2>&1; rc_is "M1 precondition: the clean stamp for the old head exists" "$?" 0
(cd "$work" && "$rs" check --head "$WS_OLD" --base origin/main) >/dev/null 2>&1; rc_is "M1 precondition: that stamp checks clean" "$?" 0
git -C "$work" checkout -q -B ws2 origin/main
printf '#!/bin/sh\nrm -rf "$dir" /tmp\n' > "$work/src/clean.txt"; git -C "$work" add src; git -C "$work" commit -q -m ws2
WS_NEW=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$WS_NEW" --from "$WS_OLD" --rebased 2>&1); rc=$?
rc_is "M1 whitespace-only change (patch-id blind) is refused" "$rc" 2
check_contains "M1 the refusal says the tree is not the replayed change" "replayed" "$out"
(cd "$work" && "$rs" show --head "$WS_NEW") >/dev/null 2>&1; rc_is "M1 no stamp was carried to the new head" "$?" 1
# positive control: the SAME fixture shape with an identical diff carries
git -C "$work" checkout -q -B ws3 origin/main
printf '#!/bin/sh\nrm -rf "$dir"/tmp\n' > "$work/src/clean.txt"; git -C "$work" add src; git -C "$work" commit -q -m ws3
WS_SAME=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$WS_SAME" --from "$WS_OLD" --rebased 2>&1); rc=$?
rc_is "M1 control: identical diff on another commit carries (rc 0)" "$rc" 0
git -C "$work" checkout -q -B wb origin/main
printf '\000\001\002\003' > "$work/src/blob.bin"; git -C "$work" add src; git -C "$work" commit -q -m wb1
WB_OLD=$(git -C "$work" rev-parse HEAD); mkstamp "$WB_OLD"
(cd "$work" && "$rs" show --head "$WB_OLD") >/dev/null 2>&1; rc_is "M2 precondition: the clean stamp for the old head exists" "$?" 0
(cd "$work" && "$rs" check --head "$WB_OLD" --base origin/main) >/dev/null 2>&1; rc_is "M2 precondition: that stamp checks clean" "$?" 0
git -C "$work" checkout -q -B wb2 origin/main
printf '\000\001\002\004' > "$work/src/blob.bin"; git -C "$work" add src; git -C "$work" commit -q -m wb2
WB_NEW=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$WB_NEW" --from "$WB_OLD" --rebased 2>&1); rc=$?
rc_is "M2 binary change is refused" "$rc" 2
check_contains "M2 the refusal says the tree is not the replayed change" "replayed" "$out"
git -C "$work" checkout -q -B wb3 origin/main
printf '\000\001\002\003' > "$work/src/blob.bin"; git -C "$work" add src; git -C "$work" commit -q -m wb3
WB_SAME=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$WB_SAME" --from "$WB_OLD" --rebased 2>&1); rc=$?
rc_is "M2 control: identical binary diff carries (rc 0)" "$rc" 0
# true clean rebase (main moved elsewhere, hunk line numbers shift) still carries
printf 'a\nb\nc\n' > "$work/src/long.txt"; git -C "$work" checkout -q -B wr origin/main
printf 'z\n' >> "$work/src/long.txt"; printf 'ins\n' > "$work/src/ins.txt"; git -C "$work" add src; git -C "$work" commit -q -m wr1
WR_OLD=$(git -C "$work" rev-parse HEAD); mkstamp "$WR_OLD"
printf 'new main\n' > "$other/src/zz.py"; git -C "$other" add -A; git -C "$other" commit -q -m "m3"; git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" push -q origin HEAD:main
git -C "$work" fetch -q origin main; git -C "$work" checkout -q -B wr2 "$WR_OLD"; git -C "$work" rebase -q origin/main
WR_NEW=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$WR_NEW" --from "$WR_OLD" --rebased 2>&1); rc=$?
rc_is "M3 a true clean rebase still carries the stamp" "$rc" 0

# N. R2 items
# N1: the stamp hook never writes a merge stamp, whatever the command shape
git -C "$work" checkout -q main
rm -f "$pc"/merge-*.json
for shape in 'tests/run-all.sh; echo rc=$?' 'tests/run-all.sh && echo done' "cd $work && tests/run-all.sh" 'FOO=1 tests/run-all.sh' 'tests/run-all.sh && git checkout -q main'; do
    out=$(stamp_run "$shape")
done
ls "$pc"/merge-*.json >/dev/null 2>&1 && report "N1 stamp-tests-green wrote a merge stamp" 1 || report "N1 no command shape makes the stamp hook write a merge stamp" 0
# tests-green keeps its documented rules (a plain gate stamps; LOOP140: a ';' tail no longer does)
rm -f "$pc/HEAD-tests-green.json"
out=$(stamp_run 'tests/run-all.sh')
[ -f "$pc/HEAD-tests-green.json" ] && report "N1 tests-green match rules unchanged" 0 || report "N1 tests-green rules changed" 1
# N2 (S-I1): a held lock does not dirty the checkout
hold_lock 3
[ -z "$(git -C "$work" status --porcelain | grep -v plugin-hook-heartbeat)" ] && report "N2 a held postmerge lock leaves the tree clean (it is gitignored)" 0 || report "N2 lock dirties the tree: $(git -C "$work" status --porcelain)" 1
kill "$HOLD_PID" 2>/dev/null; wait "$HOLD_PID" 2>/dev/null; HOLD_PID=
# N3: three overlapping publishes each run their own, serially
: > "$pmlog"; rm -f "$tmp/g1" "$tmp/g2" "$pcd/postmerge-last.status"
PM3='echo run >> "$PM_LOG"; for g in "$G1" "$G2"; do if [ ! -f "$g" ]; then touch "$g"; sleep 3; break; fi; done'
( post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM3" G1="$tmp/g1" G2="$tmp/g2" > "$tmp/o3a" 2>&1 ) &
n=0; while [ ! -f "$tmp/g1" ] && [ "$n" -lt 100 ]; do sleep 0.2; n=$((n + 1)); done
out=$(post_run "gh pr merge 8 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM3" G1="$tmp/g1" G2="$tmp/g2")
out3=$(post_run "gh pr merge 9 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM3" G1="$tmp/g1" G2="$tmp/g2")
wait
n=0; while [ "$(grep -c run "$pmlog")" -lt 3 ] && [ "$n" -lt 200 ]; do sleep 0.2; n=$((n + 1)); done
sleep 1
check_contains "N3 the third caller waits in the background too" "publish waiting for the running one" "$out3"
rc_is "N3 the postMerge ran three times (one per merge)" "$(grep -c run "$pmlog")" 3
# N4: --base on amend --rebased is the base the stamp was reviewed against (the default
# branch, or a stacked card's parent since LOOP204); a parent the head does not sit on refuses;
# empty diffs refuse
git -C "$work" fetch -q origin main
git -C "$work" checkout -q -B nb origin/main; printf 'q\n' > "$work/src/nb.txt"; git -C "$work" add src; git -C "$work" commit -q -m nb1
NB_OLD=$(git -C "$work" rev-parse HEAD); mkstamp "$NB_OLD"
git -C "$work" checkout -q -B nb2 origin/main; printf 'q\n' > "$work/src/nb.txt"; git -C "$work" add src; git -C "$work" commit -q -m nb2
NB_NEW=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$NB_NEW" --from "$NB_OLD" --rebased --base "$NB_OLD" 2>&1); rc=$?
rc_is "N4 a --base the stamp was not reviewed against is refused" "$rc" 2
check_contains "N4 says so (the head does not sit on that base)" "does not sit on the tip" "$out"
out=$(cd "$work" && "$rs" amend --head "$NB_NEW" --from "$NB_OLD" --rebased --base origin/main 2>&1); rc=$?
rc_is "N4 --base origin/main is accepted" "$rc" 0
git -C "$work" checkout -q -B ne1 origin/main; git -C "$work" commit -q --allow-empty -m e1
NE_OLD=$(git -C "$work" rev-parse HEAD); mkstamp "$NE_OLD"
git -C "$work" checkout -q -B ne2 origin/main; git -C "$work" commit -q --allow-empty -m e2
NE_NEW=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$NE_NEW" --from "$NE_OLD" --rebased 2>&1); rc=$?
rc_is "N4 an empty branch diff is refused" "$rc" 2
check_contains "N4 says empty" "diff is empty" "$out"
# N5: postMerge is time-boxed
git -C "$work" checkout -q main
: > "$pmlog"
SECONDS=0
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE='sleep 30' PM_TIMEOUT=1); rc=$?
rc_is "N5 a hung postMerge is killed by the time box (exit 2)" "$rc" 2
[ "$SECONDS" -lt 20 ] && report "N5 returned within the box (${SECONDS}s)" 0 || report "N5 took ${SECONDS}s" 1
# N6: a tag whose commit is on ANY branch survives, an unreachable one is removed
git -C "$work" fetch -q origin main
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE='git commit -q --allow-empty -m keep && git branch keepbr && git tag keep-v1 && git commit -q --allow-empty -m lose && git tag lose-v1 && exit 3')
[ -n "$(git -C "$work" tag -l keep-v1)" ] && report "N6 tag on a commit some branch contains survives" 0 || report "N6 reachable tag deleted" 1
[ -z "$(git -C "$work" tag -l lose-v1)" ] && report "N6 tag on a commit no ref contains is removed" 0 || report "N6 unreachable tag kept" 1
# N7: CI leg -- non-zero exit with no rows is "unavailable", not "none reported"
out=$(run_hook "$(mcmd)" PATH="$ghbin:$BASE_PATH" GH_STUB_STATE=open GH_STUB_OID="$(head_sha)" MAXINE_AGENTS_MERGE_REQUIRES='["head-pinned"]' MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS= GH_STUB_RC=1); rc=$?
rc_is "N7 gh exit 1 with no rows under require -> exit 2" "$rc" 2
check_contains "N7 reason is unavailable, not none" "merge-ci-unavailable" "$out"
split_begin; out=$(run_hook "$(mcmd)" PATH="$ghbin:$BASE_PATH" GH_STUB_STATE=open GH_STUB_OID="$(head_sha)" MAXINE_AGENTS_MERGE_REQUIRES='["head-pinned"]' MAXINE_AGENTS_MERGE_CICHECKS=wait GH_STUB_CHECKS= GH_STUB_RC=1); rc=$?; split_end
rc_is "N7 gh exit 1 with no rows under wait -> allowed with a notice" "$rc" 0
adv_json "N7 notice is additionalContext JSON" "CI status could not be read" "$out" "$err"
out=$(run_hook "$(mcmd)" PATH="$ghbin:$BASE_PATH" GH_STUB_STATE=open GH_STUB_OID="$(head_sha)" MAXINE_AGENTS_MERGE_REQUIRES='["head-pinned"]' MAXINE_AGENTS_MERGE_CICHECKS=require GH_STUB_CHECKS= GH_STUB_RC=0); rc=$?
rc_is "N7 exit 0 with no rows under require is 'none reported' -> exit 2" "$rc" 2
check_contains "N7 reason is none" "merge-ci-none" "$out"
# N8: --body-file/-F values are not the PR; -R is passed to gh pr view
out=$(cd "$work" && . "$plugin_root/lib/merge-cmd.sh" && printf '%s|%s|%s' "$(devloop_merge_pr_arg 'gh pr merge --body-file notes.md 7 --squash')" "$(devloop_merge_pr_arg 'gh pr merge -F notes.md feat')" "$(devloop_merge_repo 'gh pr merge 7 -R o/r --squash')")
check_contains "N8 pr_arg skips --body-file and -F values; -R is parsed" "7|feat|o/r" "$out"
: > "$tmp/ghlog"
out=$(run_hook "gh pr merge 7 -R o/r --squash --match-head-commit 0123456789abcdef0123456789abcdef01234567" PATH="$ghbin:$BASE_PATH" GH_STUB_LOG="$tmp/ghlog" GH_STUB_OID=0123456789abcdef0123456789abcdef01234567)
check_contains "N8 the PR head is read over REST in the -R repo" "api repos/o/r/pulls/7 " "$(cat "$tmp/ghlog")"
# N8b (#211): the command prompts spell the merge `gh pr merge <n> -R <origin-slug> --squash
# --delete-branch --match-head-commit <sha>`; the guard must still detect it as a merge and
# look the PR up in THAT repo (the hook queries the repo the command itself targets).
: > "$tmp/ghlog"
out=$(run_hook "gh pr merge 41 -R fork-owner/proj --squash --delete-branch --match-head-commit 0123456789abcdef0123456789abcdef01234567" PATH="$ghbin:$BASE_PATH" GH_STUB_LOG="$tmp/ghlog" GH_STUB_OID=0123456789abcdef0123456789abcdef01234567)
check_contains "N8b prompt-shaped merge with -R <slug> is recognised and looked up in that repo" "api repos/fork-owner/proj/pulls/41 " "$(cat "$tmp/ghlog")"

# N9 (LOOP213): the guard FAILS CLOSED on a PR it cannot read over REST -- a failed read (502), a clean-exit read
# that came back empty, a missing PR (404), and no repository to ask -- whatever the cause, no head is resolved
# and the merge is blocked; a readable PR whose head is the pin passes (the control)
N9OID=0123456789abcdef0123456789abcdef01234567
N9CMD="gh pr merge 7 -R o/r --squash --match-head-commit $N9OID"
: > "$tmp/ghlog"
out=$(run_hook "$N9CMD" PATH="$ghbin:$BASE_PATH" GH_STUB_LOG="$tmp/ghlog" GH_STUB_OID=$N9OID); rc=$?
check_contains "N9 control: a readable PR is read over REST once" "api repos/o/r/pulls/7 " "$(cat "$tmp/ghlog")"
case "$out" in *"cannot resolve PR"*) report "N9 control: a readable PR resolves ($out)" 1 ;; *) report "N9 control: a readable PR resolves" 0 ;; esac
for n9 in "failed read|FAKE_GH_FAILVIEW=1" "empty clean-exit read|FAKE_GH_VIEWEMPTY=1" "missing PR (404)|GH_STUB_NOPR=1"; do
    n9l=${n9%%|*}; n9e=${n9#*|}
    out=$(run_hook "$N9CMD" PATH="$ghbin:$BASE_PATH" GH_STUB_OID=$N9OID "$n9e"); rc=$?
    rc_is "N9 $n9l -> the merge is blocked (exit 2)" "$rc" 2
    check_contains "N9 $n9l -> says the PR cannot be resolved to a head" "cannot resolve PR '7' to a head" "$out"
done
# no repository: no -R, origin names none and gh cannot name one -> unreadable, blocked
out=$(run_hook "gh pr merge 7 --squash --match-head-commit $N9OID" PATH="$ghbin:$BASE_PATH" GH_STUB_OID=$N9OID FAKE_GH_NOSLUG=1); rc=$?
rc_is "N9 no repository to ask -> the merge is blocked (exit 2)" "$rc" 2

# N10 (LOOP213): post-merge-publish on a PR it cannot read over REST never publishes on a guess. With a PR
# argument: a failed or missing head read is "pinned head does not match ... (unreadable)", a failed state read
# (the head read passed) is "not confirmed MERGED (state: unknown)". With no argument the PR is found by the
# checkout's branch: a failed or truncated page there is an unresolvable PR, so the idempotent publish runs
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED FAKE_GH_FAILVIEW=1 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 a failed head read: the pin cannot be anchored" "(unreadable); no trusted tree, nothing published" "$out"
out2=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED GH_STUB_NOPR=1 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 a missing PR (404): the pin cannot be anchored" "(unreadable); no trusted tree, nothing published" "$out2"
out3=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED FAKE_GH_VIEWEMPTY=1 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 an empty clean-exit head read: the pin cannot be anchored" "(unreadable); no trusted tree, nothing published" "$out3"
: > "$tmp/n10log"
out=$(post_run "gh pr merge 7 --squash" 0 GH_STUB_STATE=MERGED GH_STUB_LOG="$tmp/n10log" FAKE_GH_FAILVIEW=2 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 a failed state read (head read passed): not confirmed MERGED" "not confirmed MERGED (state: unknown)" "$out"
[ ! -s "$pmlog" ] && report "N10 nothing was published on an unreadable PR" 0 || report "N10 published on an unreadable PR" 1
: > "$pmlog"
out=$(post_run "gh pr merge --squash --delete-branch" 0 GH_STUB_STATE=OPEN FAKE_GH_TRUNCATE=1 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 no PR argument + a truncated branch page: unresolvable, publishes anyway (idempotent)" "publishing anyway" "$out"
: > "$pmlog"
out=$(post_run "gh pr merge --squash --delete-branch" 0 GH_STUB_STATE=OPEN FAKE_GH_FAILPAGE=1 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 no PR argument + a failed branch page: unresolvable, publishes anyway (idempotent)" "publishing anyway" "$out"
out=$(post_run "gh pr merge --squash --delete-branch" 0 GH_STUB_STATE=OPEN MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "N10 control: no PR argument + a readable OPEN PR: not confirmed MERGED" "not confirmed MERGED (state: OPEN)" "$out"

# O. R3 items
git -C "$work" checkout -q -f main; git -C "$work" fetch -q origin main; git -C "$work" merge -q --ff-only origin/main 2>/dev/null
# O1 (item 2): a checked-out PR branch's working-tree config cannot weaken the merge checks
OH=$(git -C "$work" rev-parse HEAD)
git -C "$work" checkout -q -b pr-weak
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh","merge":"true","docOnlyGlobs":["*"]},"merge":{"requires":[],"ciChecks":"off","postMerge":"echo wt-ran >> $PM_LOG"}}' > "$work/.claude/maxine-agents.json"
rm -f "$pc/merge-$OH.json"
printf '{"sha":"%s","suite":"true","timestamp":"x"}\n' "$OH" > "$pc/merge-$OH.json"
out=$(payload "gh pr merge --squash --match-head-commit $OH" "$work" | (cd "$work" && env MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' "$hook") 2>&1); rc=$?
rc_is "O1 working-tree gate.merge 'true' / requires [] do not weaken the merge-gate leg (still exit 2)" "$rc" 2
check_contains "O1 the leg judged by the committed gate.test" "not 'tests/run-all.sh'" "$out"
rm -f "$pc/merge-$OH.json"
# the publish trust check uses the COMMITTED docOnlyGlobs, not the PR checkout's ["*"]
printf 'z = 1\n' > "$other/src/o1.py"; git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "code"; 
BEFORE_CODE=$(git -C "$other" rev-parse HEAD~1); git -C "$other" push -q origin HEAD:main
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $BEFORE_CODE" 0 GH_STUB_STATE=MERGED); rc=$?
check_contains "O1 docOnlyGlobs [\"*\"] in the PR checkout does not make a code change doc-only" "src/o1.py" "$(cat "$pc/postmerge-last.log" 2>/dev/null)"
[ ! -s "$pmlog" ] && report "O1 nothing ran" 0 || report "O1 ran despite untrusted tree" 1
git -C "$work" checkout -q -f main; git -C "$work" branch -q -D pr-weak
# O2 (item 3): the config cache env is scrubbed from the children
git -C "$work" fetch -q origin main; git -C "$work" merge -q --ff-only origin/main 2>/dev/null
OT=$(git -C "$work" rev-parse origin/main)
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $OT" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE='env | grep -c "^_MAXINE_AGENTS_" >> "$PM_LOG"; true')
check_contains "O2 postMerge child sees no _MAXINE_AGENTS_* cache vars" "0" "$(cat "$pmlog")"
case "$(cat "$pmlog")" in *[1-9]*) report "O2 postMerge saw a _MAXINE_AGENTS_ cache var: $(cat "$pmlog")" 1 ;; *) report "O2 count is zero" 0 ;; esac
: > "$tmp/mg.log"
OH=$(git -C "$work" rev-parse HEAD)
out=$(mgate "$OH" MG_LOG="$tmp/mg.log" MAXINE_AGENTS_GATE_TEST='env | grep -c "^_MAXINE_AGENTS_" >> "$MG_LOG"; true')
case "$(cat "$tmp/mg.log")" in *[1-9]*) report "O2 merge-gate child saw a _MAXINE_AGENTS_ cache var: $(cat "$tmp/mg.log")" 1 ;; *) report "O2 merge-gate child sees none" 0 ;; esac
# O3 (item 4): ship-finish treats an untrusted tree and a failed head lookup as failures
: > "$sflog"; : > "$pmlog"
rm -f "$pc/postmerge-published"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$BEFORE_CODE" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$PM" "$sd/ship-finish.sh" 5 CARD-3 2>&1); rc=$?
[ "$rc" -ne 0 ] && report "O3 untrusted origin tree -> ship-finish exits non-zero" 0 || report "O3 untrusted tree finalized" 1
[ ! -s "$sflog" ] && report "O3 no done-move on an untrusted tree" 0 || report "O3 card moved" 1
check_contains "O3 loud line" "stays OPEN" "$out"
: > "$sflog"
rm -f "$pc/postmerge-published"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$PM" "$sd/ship-finish.sh" 5 CARD-3 2>&1); rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$sflog" ] && report "O3 failed head lookup -> failure before the done-move" 0 || report "O3 lookup failure passed (rc=$rc)" 1
: > "$sflog"; : > "$pmlog"; : > "$tmp/flaky"
rm -f "$pc/postmerge-published"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$OT" GH_STUB_FLAKY="$tmp/flaky" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$PM" "$sd/ship-finish.sh" 5 CARD-3 2>&1); rc=$?
rc_is "O3 the head lookup is retried once (first call flaky) -> finalizes" "$rc" 0
# O4 (R5 item 1): real concurrency -- N takers never overlap, nothing is lost
cat > "$tmp/taker.sh" <<'TAKER'
#!/bin/bash
cd "$1" || exit 2
. "$2/lib/config.sh"; . "$2/lib/doc-only.sh"; . "$2/lib/committed-config.sh"; . "$2/lib/postmerge.sh"
[ -z "${TAKER_SLEEP:-}" ] || sleep "$TAKER_SLEEP"
echo "taker $$" >> "$RUNLOG"
devloop_postmerge_run "$3" > "${TAKER_OUT:-/dev/null}" 2>&1
exit $?
TAKER
chmod +x "$tmp/taker.sh"
CMD_REC='echo "start $$" >> "$RUNLOG"; sleep 1; echo "end $$" >> "$RUNLOG"'
for nt in 2 8; do
    rm -f "$tmp/runlog"; : > "$tmp/runlog"
    i=0; pids=""
    while [ "$i" -lt "$nt" ]; do
        ( cd "$work" && env RUNLOG="$tmp/runlog" MAXINE_AGENTS_MERGE_POSTMERGE="$CMD_REC" TAKER_SLEEP="0.$((i % 5))" PATH="$ghbin:$BASE_PATH" "$tmp/taker.sh" "$work" "$plugin_root" "$OT" ) &
        pids="$pids $!"; i=$((i + 1))
    done
    for pp in $pids; do wait "$pp"; done
    ok=1; open=0; runs=0
    while IFS= read -r ln; do
        case "$ln" in
            start*) [ "$open" -eq 0 ] || ok=0; open=1; runs=$((runs + 1)) ;;
            end*) [ "$open" -eq 1 ] || ok=0; open=0 ;;
        esac
    done < "$tmp/runlog"
    [ "$ok" -eq 1 ] && [ "$open" -eq 0 ] && report "O4 $nt concurrent takers: runs never overlap ($runs runs)" 0 || report "O4 $nt takers overlapped:$(tr '\n' ' ' < "$tmp/runlog")" 1
    [ "$runs" -eq "$nt" ] && report "O4 $nt takers: every caller published its own run ($runs)" 0 || report "O4 $nt takers: $runs runs" 1
    lock_free && report "O4 $nt takers: lock free at the end" 0 || report "O4 lock left held" 1
done
# O5 (item 6): quoted text is not a merge; a PR URL passes owner/repo as -R
out=$(run_hook "git commit -m 'x; gh pr merge 1'"); rc=$?
rc_is "O5 quoted mention of '; gh pr merge' fails CLOSED (accepted false positive)" "$rc" 2
check_contains "O5 reason merge-unparsed" "merge-unparsed" "$out"
: > "$tmp/ghlog"
out=$(run_hook "gh pr merge https://github.com/o/r/pull/7 --squash --match-head-commit 0123456789abcdef0123456789abcdef01234567" PATH="$ghbin:$BASE_PATH" GH_STUB_LOG="$tmp/ghlog" GH_STUB_OID=0123456789abcdef0123456789abcdef01234567)
check_contains "O5 a PR URL names its repo for the REST read" "api repos/o/r/pulls/7 " "$(cat "$tmp/ghlog")"
# O6: merge-gate.sh without any gate configured -> exit 2
out=$(cd "$ng" && "$mg" "$NH" 2>&1); rc=$?
rc_is "O6 no gate configured -> exit 64" "$rc" 64
check_contains "O6 says so" "no gate configured" "$out"

# O7 (LOOP220): a /dev/null that is not a character device is an environment fault, reported as such
# before anything runs. MAXINE_AGENTS_MERGEGATE_NULL_PATH is the test-only override, pointed at a regular
# file in this check's private scratch dir; the real /dev/null is never written or removed.
O7H=$(head_sha)
rm -f "$pc/merge-$O7H.json"
: > "$tmp/not-a-device"
out=$(mgate "$O7H" MAXINE_AGENTS_MERGEGATE_NULL_PATH="$tmp/not-a-device"); rc=$?
rc_is "O7 a non-character-device sink -> exit 64 (infra: merge-queue.sh requeues the lane, not rework)" "$rc" 64
check_contains "O7 names the broken environment" "merge-gate: environment broken: $tmp/not-a-device is not a character device" "$out"
[ ! -f "$pc/merge-$O7H.json" ] && report "O7 no stamp written" 0 || report "O7 a stamp was written" 1
rc_is "O7 no worktree left or created" "$(git -C "$work" worktree list | wc -l | tr -d ' ')" 1
out=$(mgate "$O7H" MAXINE_AGENTS_MERGEGATE_NULL_PATH="$tmp/not-a-device-missing"); rc=$?
rc_is "O7b a missing sink path -> exit 64" "$rc" 64

# P. R4 items
git -C "$work" checkout -q -f main; git -C "$work" fetch -q origin main; git -C "$work" merge -q --ff-only origin/main 2>/dev/null
PH=$(git -C "$work" rev-parse HEAD)
rm -f "$pc"/merge-*.json
# P1 (item 1): a merge hidden behind tokenizer desync is still gated (or blocked), never passed
out=$(run_hook "# don't wait for CI\\ngh pr merge --squash"); rc=$?
rc_is "P1 comment with an apostrophe then a real merge -> not passed (exit 2)" "$rc" 2
check_contains "P1 ...and it reached the legs (comment skipped, merge counted)" "reason=merge-gate-missing" "$out"
out=$(run_hook "cat <<EOF\\nit's here\\nEOF\\ngh pr merge --squash"); rc=$?
rc_is "P1 heredoc body with an apostrophe then a real merge -> exit 2" "$rc" 2
check_contains "P1 heredoc case reached the legs" "reason=merge-gate-missing" "$out"
out=$(run_hook "echo \$'a\\\\'b'; gh pr merge --squash"); rc=$?
rc_is "P1 \$'a\\'b' ANSI-C quote then a real merge -> exit 2" "$rc" 2
check_contains "P1 ANSI-C case reached the legs" "reason=merge-gate-missing" "$out"
out=$(run_hook "echo don't; gh pr merge --squash"); rc=$?
rc_is "P1 an unterminated quote -> blocked as unparsed (exit 2)" "$rc" 2
check_contains "P1 reason merge-unparsed" "merge-unparsed" "$out"
check_contains "P1 recovery: its own command" "Run the merge as its own command" "$out"
# P2 (item 2): a hunk that moved to another function keeps its text but not its tree
printf 'a() {\n  l1\n  l2\n  l3\n  l4\n  l5\n}\nb() {\n  l1\n  l2\n  l3\n  l4\n  l5\n}\n' > "$other/src/mh.txt"
git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "mh base"; git -C "$other" push -q origin HEAD:main
git -C "$work" fetch -q origin main
git -C "$work" checkout -q -B mh1 origin/main
awk 'NR==FNR{next} 1' /dev/null "$work/src/mh.txt" > /dev/null
awk '{print} $0=="  l3" && !d {print "  echo hi"; d=1}' "$work/src/mh.txt" > "$work/src/mh.new" && mv "$work/src/mh.new" "$work/src/mh.txt"
git -C "$work" add src; git -C "$work" commit -q -m mh1; MH_OLD=$(git -C "$work" rev-parse HEAD); mkstamp "$MH_OLD"
git -C "$work" checkout -q -B mh2 origin/main
awk '{print} $0=="  l3" {c++; print_hi=(c==2)} print_hi {print "  echo hi"; print_hi=0}' "$work/src/mh.txt" > "$work/src/mh.new" && mv "$work/src/mh.new" "$work/src/mh.txt"
git -C "$work" add src; git -C "$work" commit -q -m mh2; MH_NEW=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --head "$MH_NEW" --from "$MH_OLD" --rebased 2>&1); rc=$?
rc_is "P2 the same hunk landing in a different function is refused" "$rc" 2
check_contains "P2 says the tree is not the replayed change" "replayed" "$out"
# P3 (item 3): exit 64 is reserved; a gate's own 2 stays 2, its 64 becomes 1
git -C "$work" checkout -q -f main
out=$(mgate "$PH" MAXINE_AGENTS_GATE_MERGE='exit 2'); rc=$?
rc_is "P3 a gate that exits 2 -> merge-gate rc 2 (not a usage error)" "$rc" 2
out=$(mgate "$PH" MAXINE_AGENTS_GATE_MERGE='exit 64'); rc=$?
rc_is "P3 a gate that exits 64 is reported as 1" "$rc" 1
# P4: (see T4) a failed background run is surfaced on the next Bash call of any kind
# P5 (notes): PR/repo come from the first MERGE invocation, not the first `gh api`
out=$(cd "$work" && . "$plugin_root/lib/merge-cmd.sh" && printf '%s|%s' "$(devloop_merge_pr_arg 'gh api repos/o/r/issues -f x=1 && gh pr merge 7 -R o/r')" "$(devloop_merge_repo 'gh api repos/o/r/issues -f x=1 && gh pr merge 7 -R o/r')")
check_contains "P5 pr_arg/repo of the first merge invocation" "7|o/r" "$out"
# pid_alive <pid>: rc 0 when the process exists and is not a zombie. A killed
# gate child whose parent died too is reparented to PID 1 and stays a zombie
# until PID 1 reaps it; `kill -0` succeeds on a zombie, and some container
# inits reap orphans seconds later, so `kill -0` alone reads a dead child as
# a survivor (#251).
pid_alive() {
    local st
    kill -0 "$1" 2>/dev/null || return 1
    st=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
    case "$st" in Z*|'') return 1 ;; esac
    return 0
}
# poll until pid $1 is gone, at most $2 tenths of a second (default 40), instead of a fixed sleep
wait_dead() {
    local n=0
    while pid_alive "$1" && [ "$n" -lt "${2:-40}" ]; do sleep 0.1; n=$((n + 1)); done
}
# the shipped defaults stay put; only the tests below use the short override
grep -q 'MERGE_GATE_TIMEOUT:-3600' "$mg"; report "default MERGE_GATE_TIMEOUT is still 3600" $?
grep -q 'PM_TIMEOUT:-1200' "$plugin_root/lib/postmerge.sh"; report "default PM_TIMEOUT is still 1200" $?
# P6 (notes): a timed-out gate's background children die with it
rm -f "$tmp/bgpid"
out=$(mgate "$PH" MERGE_GATE_TIMEOUT=2 MG_PID="$tmp/bgpid" MAXINE_AGENTS_GATE_MERGE='sleep 60 & echo $! > "$MG_PID"; wait'); rc=$?
rc_is "P6 a gate over its time box exits 124" "$rc" 124
bp=$(cat "$tmp/bgpid" 2>/dev/null || echo 0)
[ "$bp" -gt 0 ] && wait_dead "$bp" 30
[ "$bp" -gt 0 ] && report "P6 the gate recorded its background child pid ($bp)" 0 || report "P6 no background pid recorded" 1
if [ "$bp" -gt 0 ] && pid_alive "$bp"; then report "P6 the gate's background child was killed with the process group" 1; kill -9 "$bp" 2>/dev/null; else report "P6 the gate's background child was killed with the process group" 0; fi
# P7 (notes): control characters in the suite never reach the stamp JSON
out=$(mgate "$PH" MAXINE_AGENTS_GATE_TEST="$(printf 'true\t&& true')"); rc=$?
rc_is "P7 a gate command containing a TAB runs" "$rc" 0
if LC_ALL=C grep -q "$(printf '\t')" "$pc/merge-$PH.json" 2>/dev/null; then report "P7 stamp JSON holds a raw control character" 1; else report "P7 stamp JSON has no raw control characters" 0; fi
out=$(run_hook "gh pr merge --squash --match-head-commit $PH" MAXINE_AGENTS_GATE_TEST="$(printf 'true\t&& true')" MAXINE_AGENTS_MERGE_REQUIRES='["merge-gate","head-pinned"]'); rc=$?
rc_is "P7 the hook still matches that stamp" "$rc" 0

# R. R5 items
git -C "$work" checkout -q -f main; git -C "$work" fetch -q origin main; git -C "$work" merge -q --ff-only origin/main 2>/dev/null
RH=$(git -C "$work" rev-parse HEAD)
jesc() { printf '%s' "$1" | perl -0777 -pe 's/\\/\\\\/g; s/"/\\"/g; s/\n/\\n/g; s/\t/\\t/g'; }
run_hook_j() { local c; c=$(jesc "$1"); shift; run_hook "$c" "$@"; }
# R1 (item 3): escapes inside "..." and line continuations
out=$(run_hook_j 'echo "x\" " ; gh pr merge 7 --squash ; echo \" ; gh pr merge feat --squash --match-head-commit '"$RH"); rc=$?
rc_is "R1 escaped quotes do not desync the tokenizer: two real merges -> exit 2" "$rc" 2
check_contains "R1 reason merge-multiple" "merge-multiple" "$out"
out=$(run_hook_j 'gh pr merge --squash --body "fake \"--match-head-commit '"$RH"'\" end"' MAXINE_AGENTS_MERGE_REQUIRES='["head-pinned"]'); rc=$?
rc_is "R1 a pin forged inside an escaped --body does not count -> exit 2" "$rc" 2
check_contains "R1 says unpinned" "does not pin the head" "$out"
out=$(cd "$work" && . "$plugin_root/lib/merge-cmd.sh" && devloop_merge_scan "$(printf 'gh pr merge \\\n 12 --squash --match-head-commit %s' "$RH")" && printf '%s|%s' "$(devloop_merge_pr_arg "$(printf 'gh pr merge \\\n 12 --squash --match-head-commit %s' "$RH")")" "$DL_MERGE_PIN")
check_contains "R1 backslash-newline continuation: PR 12 and the pin parse" "12|$RH" "$out"
# R2 (item 4): either detector enters the guard
for shape in 'true & gh pr merge --squash' 'if true; then gh pr merge --squash; fi' '"gh" pr merge --squash'; do
    out=$(run_hook_j "$shape"); rc=$?
    rc_is "R2 '$shape' is gated (exit 2)" "$rc" 2
    check_contains "R2 '$shape' reached the legs" "reason=merge-gate-missing" "$out"
done
# R3 (notes): a REST merge needs PUT; the repo comes from the REST path
out=$(run_hook "gh api repos/o/r/pulls/5/merge"); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "R3 a GET to .../pulls/5/merge is not a merge" 0 || report "R3 GET gated (rc=$rc out=$out)" 1
: > "$tmp/ghlog"
out=$(run_hook "gh api -X PUT repos/o/r/pulls/5/merge -f sha=0123456789abcdef0123456789abcdef01234567" PATH="$ghbin:$BASE_PATH" GH_STUB_LOG="$tmp/ghlog" GH_STUB_OID=0123456789abcdef0123456789abcdef01234567)
check_contains "R3 the PUT merge is gated and its repo comes from the REST path (-R o/r)" "api repos/o/r/pulls/5 " "$(cat "$tmp/ghlog")"
# R4 (notes): the post-merge trust anchor must be a full sha and equal the PR's recorded head
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit ${RH:0:7}" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "R4 a short pin is not a trust anchor" "not a full 40-hex sha" "$out"
[ ! -s "$pmlog" ] && report "R4 nothing ran on a short pin" 0 || report "R4 ran on a short pin" 1
out=$(post_run "gh pr merge 7 --squash --match-head-commit $RH" 0 GH_STUB_STATE=MERGED GH_STUB_OID=0123456789abcdef0123456789abcdef01234567 MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "R4 a pin that is not the PR's recorded head is not a trust anchor" "does not match PR 7's recorded head" "$out"
[ ! -s "$pmlog" ] && report "R4 nothing ran on a mismatching pin" 0 || report "R4 ran on a mismatching pin" 1
# R5 (notes): the caller's traps survive the engine
out=$(cd "$work" && env MAXINE_AGENTS_MERGE_POSTMERGE=true PATH="$ghbin:$BASE_PATH" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; . "$1/lib/postmerge.sh"; trap "echo my-term-trap" TERM; devloop_postmerge_run "$2" >/dev/null 2>&1; trap -p TERM' _ "$plugin_root" "$(git -C "$work" rev-parse origin/main)")
check_contains "R5 the caller's TERM trap is restored, not reset" "my-term-trap" "$out"
# R6 (item 2): the time box and signals
git -C "$work" fetch -q origin main
rm -f "$tmp/bgpid"
( cd "$work" && exec env MG_PID="$tmp/bgpid" MAXINE_AGENTS_GATE_MERGE='sleep 60 & echo $! > "$MG_PID"; wait' "$mg" "$RH" >/dev/null 2>&1 ) &
MGP=$!
n=0; while [ ! -s "$tmp/bgpid" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
BGP=$(cat "$tmp/bgpid" 2>/dev/null || echo 0)
SECONDS=0; kill -TERM "$MGP"
n=0; while kill -0 "$MGP" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
[ "$SECONDS" -le 3 ] && ! kill -0 "$MGP" 2>/dev/null && report "R6 TERM to merge-gate.sh stops it within 3s (${SECONDS}s)" 0 || report "R6 TERM to merge-gate.sh took ${SECONDS}s" 1
[ "$BGP" -gt 0 ] && wait_dead "$BGP" 30
if [ "$BGP" -gt 0 ] && pid_alive "$BGP"; then report "R6 no gate child survives a TERM" 1; kill -9 "$BGP" 2>/dev/null; else report "R6 no gate child survives a TERM" 0; fi
wait "$MGP" 2>/dev/null
# killing the caller's whole process group leaves no gate child either
rm -f "$tmp/bgpid"
( cd "$work" && exec perl -e 'setpgrp(0, 0); exec @ARGV' env MG_PID="$tmp/bgpid" MAXINE_AGENTS_GATE_MERGE='sleep 60 & echo $! > "$MG_PID"; wait' "$mg" "$RH" >/dev/null 2>&1 ) &
GRP=$!
n=0; while [ ! -s "$tmp/bgpid" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
BGP=$(cat "$tmp/bgpid" 2>/dev/null || echo 0)
kill -KILL -- "-$GRP" 2>/dev/null
[ "$BGP" -gt 0 ] && wait_dead "$BGP" 40
if [ "$BGP" -gt 0 ] && pid_alive "$BGP"; then report "R6 killing the caller's group leaves no gate child" 1; kill -9 "$BGP" 2>/dev/null; else report "R6 killing the caller's group leaves no gate child" 0; fi
wait "$GRP" 2>/dev/null

# S. R7 items
git -C "$work" checkout -q -f main; git -C "$work" fetch -q origin main
# S1 (item 6): the raw cross-check is what blocks a real merge next to a quoted mention
out=$(run_hook_j 'echo "see gh pr merge docs" && gh pr merge 5 --squash --match-head-commit '"$RH"); rc=$?
rc_is "S1 a real merge next to a quoted 'gh pr merge' mention is refused" "$rc" 2
check_contains "S1 reason merge-unparsed (raw count > tokenizer count)" "merge-unparsed" "$out"
# S2 (item 7): an ANSI-C escape other than \' and \\ can spell the command word
out=$(run_hook_j "\$'\\x67h' pr merge 5 --squash"); rc=$?
rc_is "S2 $'\\x67h' pr merge (a real merge) is gated" "$rc" 2
case "$out" in *"reason=merge-"*) report "S2 the decoded merge reaches a merge leg" 0 ;; *) report "S2 no merge reason: $out" 1 ;; esac
out=$(cd "$work" && . "$plugin_root/lib/merge-cmd.sh" && devloop_merge_scan "echo \$'a\\'b'; gh pr merge 5" && printf '%s|%s' "$DL_MERGE_COUNT" "$DL_MERGE_UNPARSED")
check_contains "S2 \$'a\\'b' (only \\' and \\\\) still parses normally" "1|0" "$out"
# S3 (item 6): origin moves between two callers: both publish, the later one at the NEW sha, nothing 'queued'
git -C "$work" fetch -q origin main
S_OLD=$(git -C "$work" rev-parse origin/main)
: > "$pmlog"; rm -f "$tmp/s3a" "$tmp/s3b"
CMD_SHA='git rev-parse HEAD >> "$PM_LOG"; sleep 2'
( cd "$work" && env PM_LOG="$pmlog" TAKER_OUT="$tmp/s3a" RUNLOG="$tmp/runlog" MAXINE_AGENTS_MERGE_POSTMERGE="$CMD_SHA" PATH="$ghbin:$BASE_PATH" "$tmp/taker.sh" "$work" "$plugin_root" "$S_OLD" ) &
SA=$!
n=0; while [ ! -s "$pmlog" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
mkdir -p "$other/.claude/memory"; printf 'drift\n' > "$other/.claude/memory/s3.md"; git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "memory: sync s3"; git -C "$other" push -q origin HEAD:main
S_NEW=$(git -C "$other" rev-parse HEAD)
( cd "$work" && env PM_LOG="$pmlog" TAKER_OUT="$tmp/s3b" RUNLOG="$tmp/runlog" MAXINE_AGENTS_MERGE_POSTMERGE="$CMD_SHA" PATH="$ghbin:$BASE_PATH" "$tmp/taker.sh" "$work" "$plugin_root" "$S_OLD" ) &
SB=$!
wait "$SA"; wait "$SB"
rc_is "S3 both callers published" "$(grep -c . "$pmlog")" 2
[ "$(sed -n 1p "$pmlog")" = "$S_OLD" ] && report "S3 the first publish ran at the sha origin had" 0 || report "S3 first sha $(sed -n 1p "$pmlog") != $S_OLD" 1
[ "$(sed -n 2p "$pmlog")" = "$S_NEW" ] && report "S3 the later caller published the NEW origin sha" 0 || report "S3 second sha $(sed -n 2p "$pmlog") != $S_NEW" 1
case "$(cat "$tmp/s3a" "$tmp/s3b")" in *queued*) report "S3 nothing is printed as queued" 1 ;; *) report "S3 nothing is printed as queued" 0 ;; esac
# S4 (item 2): merge.postMerge comes from the TRUSTED HEAD's config, not refs/heads/<default>
git -C "$work" fetch -q origin main
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"},"merge":{"postMerge":"echo trusted-head-cfg >> $PM_LOG"}}' > "$other/.claude/maxine-agents.json"
git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "cfg: trusted head postMerge"; git -C "$other" push -q origin HEAD:main
git -C "$work" fetch -q origin main
S4_HEAD=$(git -C "$work" rev-parse origin/main)
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"},"merge":{"postMerge":"echo local-main-cfg >> $PM_LOG"}}' > "$work/.claude/maxine-agents.json"
git -C "$work" checkout -q main; git -C "$work" commit -q -am "local main cfg differs"
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $S4_HEAD" 0 GH_STUB_STATE=MERGED)
check_contains "S4 the trusted head's merge.postMerge runs" "trusted-head-cfg" "$(cat "$pmlog")"
case "$(cat "$pmlog")" in *local-main-cfg*) report "S4 refs/heads/main's postMerge must not be used" 1 ;; *) report "S4 refs/heads/main's postMerge was not used" 0 ;; esac
git -C "$work" reset -q --hard origin/main
# S5 (item 4): the run checks out exactly the sha the trust check saw, even if origin/<def> moves after it
git -C "$work" fetch -q origin main
S5_X=$(git -C "$work" rev-parse origin/main); S5_Y=$(git -C "$work" rev-parse origin/main~1)
: > "$pmlog"
env MAXINE_AGENTS_MERGE_POSTMERGE='git rev-parse HEAD >> "$PM_LOG"' PM_LOG="$pmlog" MOVE_TO="$S5_Y" PATH="$ghbin:$BASE_PATH" /bin/bash -c 'cd "$1" || exit 2; . "$2/lib/config.sh"; . "$2/lib/doc-only.sh"; . "$2/lib/committed-config.sh"; . "$2/lib/postmerge.sh"
eval "$(declare -f _pm_trust | sed "1s/_pm_trust/_pm_trust_orig/")"
_pm_trust() { _pm_trust_orig "$@"; local rc=$?; git update-ref refs/remotes/origin/main "$MOVE_TO"; return $rc; }
devloop_postmerge_run "$3" >/dev/null 2>&1' _ "$work" "$plugin_root" "$S5_X"
[ "$(cat "$pmlog")" = "$S5_X" ] && report "S5 the worktree is exactly the trust-checked sha" 0 || report "S5 checked out $(cat "$pmlog") instead of $S5_X" 1
git -C "$work" fetch -q origin main

# S6: the post-merge temp worktree carries the loop's creation marker
: > "$pmlog"
env MAXINE_AGENTS_MERGE_POSTMERGE='test -f "$(git rev-parse --absolute-git-dir)/devloop-owned" && echo marked >> "$PM_LOG"' PM_LOG="$pmlog" PATH="$ghbin:$BASE_PATH" /bin/bash -c 'cd "$1" || exit 2; . "$2/lib/config.sh"; . "$2/lib/doc-only.sh"; . "$2/lib/committed-config.sh"; . "$2/lib/postmerge.sh"
devloop_postmerge_run "$3" >/dev/null 2>&1' _ "$work" "$plugin_root" "$(git -C "$work" rev-parse origin/main)"
[ "$(cat "$pmlog")" = "marked" ] && report "S6 the post-merge worktree carries the loop's marker" 0 || report "S6 post-merge worktree unmarked ($(cat "$pmlog"))" 1

# T. R8 items
git -C "$work" checkout -q -f main; git -C "$work" fetch -q origin main; git -C "$work" reset -q --hard origin/main
# T1 (item 1): ONE narrow drift list -- merge.allowedDrift (default .claude/memory/*), not *.md
git -C "$work" checkout -q -B t1 origin/main
printf 'tt\n' > "$work/src/t1.txt"; git -C "$work" add src; git -C "$work" commit -q -m t1
T1H=$(git -C "$work" rev-parse HEAD); rm -f "$pc"/merge-*.json; out=$(mgate "$T1H")
TC="gh pr merge --squash --match-head-commit $T1H"
out=$(run_hook "$TC"); rc=$?
rc_is "T1 control: nothing drifted -> allowed" "$rc" 0
mkdir -p "$other/.claude/memory"; printf 'm\n' > "$other/.claude/memory/x.md"
git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "memory: sync x"; git -C "$other" push -q origin HEAD:main
out=$(run_hook "$TC"); rc=$?
rc_is "T1 a .claude/memory/x.md push is tolerated by main-current" "$rc" 0
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $(git -C "$work" rev-parse origin/main)" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
printf 'cl\n' > "$other/CHANGELOG.md"; git -C "$other" add -A; git -C "$other" commit -q -m "changelog only"; git -C "$other" push -q origin HEAD:main
out=$(run_hook "$TC"); rc=$?
rc_is "T1 a CHANGELOG.md-only push makes main-current BLOCK (it is not allowed drift)" "$rc" 2
check_contains "T1 the CHANGELOG.md path is logged for the block" "CHANGELOG.md" "$(cat "$pc/merge-guard.log" 2>/dev/null)"
check_contains "T1 names merge.allowedDrift" "merge.allowedDrift" "$out"
git -C "$work" fetch -q origin main
: > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $T1H" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?
check_contains "T1 the publish skips as untrusted on a CHANGELOG.md-only drift (path in the log)" "CHANGELOG.md" "$(cat "$pc/postmerge-last.log" 2>/dev/null)"
rc_is "T1 foreground untrusted skip exits 2 (the model must see it)" "$rc" 2
[ ! -s "$pmlog" ] && report "T1 nothing ran on the CHANGELOG.md drift" 0 || report "T1 published over a CHANGELOG.md drift" 1
# custom allowedDrift: env honoured; a working-tree value is not; a committed value is
out=$(run_hook "$TC" MAXINE_AGENTS_MERGE_ALLOWEDDRIFT='[".claude/memory/*","CHANGELOG.md"]'); rc=$?
rc_is "T1 MAXINE_AGENTS_MERGE_ALLOWEDDRIFT env is honoured" "$rc" 0
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"},"merge":{"allowedDrift":["*"]}}' > "$work/.claude/maxine-agents.json"
out=$(run_hook "$TC"); rc=$?
rc_is "T1 a working-tree allowedDrift [\"*\"] does NOT widen it (still blocked)" "$rc" 2
git -C "$work" checkout -q -- .claude/maxine-agents.json
git -C "$work" checkout -q main
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"tests/run-all.sh"},"merge":{"allowedDrift":[".claude/memory/*","CHANGELOG.md"]}}' > "$work/.claude/maxine-agents.json"
git -C "$work" commit -q -am "committed allowedDrift"
git -C "$work" checkout -q t1
out=$(run_hook "$TC"); rc=$?
rc_is "T1 a COMMITTED (default branch) allowedDrift is honoured" "$rc" 0
git -C "$work" checkout -q main; git -C "$work" reset -q --hard origin/main
# T2 (item 2): the publish record
git -C "$work" fetch -q origin main
T2H=$(git -C "$work" rev-parse origin/main)
: > "$pmlog"; : > "$sflog"
REL='echo run >> "$PM_LOG"; git config user.email t@example.com; git config user.name T; echo r > rel.txt; git add rel.txt; git commit -q -m release; git push -q origin HEAD:main'
out=$(post_run "gh pr merge 7 --squash --match-head-commit $T2H" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$REL")
rc_is "T2 the hook published (one run, pushed a release commit on a non-allowed path)" "$(grep -c run "$pmlog")" 1
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$T2H" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$REL" "$sd/ship-finish.sh" 5 CARD-T2 2>&1); rc=$?
rc_is "T2 ship-finish sees the recorded publish and finalizes (rc 0)" "$rc" 0
rc_is "T2 ...without running the engine again" "$(grep -c run "$pmlog")" 1
check_contains "T2 card moved to done" "kanban:move CARD-T2 done" "$(cat "$sflog")"
# another lane's commit lands between the merge and ship-finish, no recorded publish
git -C "$work" fetch -q origin main
T2B=$(git -C "$work" rev-parse origin/main)
printf 'lane\n' > "$other/src/lane.py"; git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "another lane"; git -C "$other" push -q origin HEAD:main
: > "$sflog"; : > "$pmlog"
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$T2B" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$PM" "$sd/ship-finish.sh" 5 CARD-T2B 2>&1); rc=$?
rc_is "T2 origin moved past an unrecorded merge -> ship-finish exits 1" "$rc" 1
check_contains "T2 ONE accurate recovery line" "origin/main has changes beyond this merge; review them, run" "$out"
check_contains "T2 ...naming the override and the re-run" "then re-run with MAXINE_AGENTS_MERGE_POSTMERGE= ship-finish.sh 5 CARD-T2B" "$out"
[ ! -s "$sflog" ] && report "T2 the card stays open" 0 || report "T2 card moved despite the untrusted tree" 1
# shellcheck disable=SC1007 # MAXINE_AGENTS_MERGE_POSTMERGE= is set empty for this command alone
out=$(cd "$work" && PATH="$ghbin:$BASE_PATH" GH_STUB_OID="$T2B" SF_LOG="$sflog" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE= "$sd/ship-finish.sh" 5 CARD-T2B 2>&1); rc=$?
rc_is "T2 the set-but-empty override then closes it (rc 0)" "$rc" 0
# T3 (item 3): decoded $'...' and $"..." words are seen; an undecodable one fails closed on ANY command
for shape in "gh \$'\\x70r' merge 5" "gh pr \$'\\x6derge' 5" "\$'\\x67h' 'pr' merge 5" "\$'\\x67\\x68' \$'\\x70\\x72' \$'\\x6d\\x65\\x72\\x67\\x65' 5" "gh pr \$\"merge\" 5" "gh api -X \$'\\x50UT' repos/o/r/pulls/5/merge" "gh api -X PUT \$'repos/o/r/pulls/5/\\x6derge'"; do
    out=$(run_hook_j "$shape"); rc=$?
    rc_is "T3 [$shape] is gated (exit 2)" "$rc" 2
    case "$out" in *"reason=merge-"*) report "T3 [$shape] reached a merge leg or the unparsed block" 0 ;; *) report "T3 [$shape] no merge reason in: $out" 1 ;; esac
done
out=$(cd "$work" && . "$plugin_root/lib/merge-cmd.sh" && devloop_merge_scan "echo \$'a\\'b'; gh pr merge 5" && printf '%s|%s' "$DL_MERGE_COUNT" "$DL_MERGE_UNPARSED")
check_contains "T3 \$'a\\'b' still parses normally" "1|0" "$out"
out=$(run_hook_j "echo \$'abc; true"); rc=$?
rc_is "T3 an unterminated \$'...' fails closed on a command with no merge words" "$rc" 2
check_contains "T3 reason merge-unparsed" "merge-unparsed" "$out"
check_contains "T3 the message says to avoid \$'...' quoting" "avoid \$'...' quoting" "$out"
out=$(run_hook_j "echo \$'\\q' ok"); rc=$?
rc_is "T3 an undecodable escape fails closed on any command containing it" "$rc" 2
# T4 (item 4): a failed background publish surfaces once, on the next unrelated Bash call
rm -f "$pcd/postmerge-last.status"; : > "$pmlog"
git -C "$work" fetch -q origin main
T4H=$(git -C "$work" rev-parse origin/main)
hold_lock 300
out=$(post_run "gh pr merge 7 --squash --match-head-commit $T4H" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE='exit 4')
check_contains "T4 busy: the publish waits in the background" "in the background" "$out"
release_lock
n=0; while [ ! -f "$pcd/postmerge-last.status" ] && [ "$n" -lt 150 ]; do sleep 0.2; n=$((n + 1)); done
sleep 0.5
out=$(post_run "ls -l" 0); rc=$?
rc_is "T4 the next UNRELATED Bash call surfaces the failure (exit 2)" "$rc" 2
check_contains "T4 the line names the failed publish" "last background publish FAILED" "$out"
out=$(post_run "ls -l" 0); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "T4 the call after that is silent" 0 || report "T4 reported twice (rc=$rc out=$out)" 1

# U. R9 items
git -C "$work" checkout -q -f main; git -C "$work" fetch -q origin main; git -C "$work" reset -q --hard origin/main
# U1 (item 1): a NUL (or any control byte but TAB/NEWLINE) from an ANSI-C escape fails closed
for shape in "\$'gh\\0x' pr merge 5 --squash" "\$'g\\0zz'h pr merge 5 --squash" "\$'\\x67\\x68\\x00j' pr merge 5" "\$'\\u0000'x pr merge 5"; do
    out=$(run_hook_j "$shape"); rc=$?
    rc_is "U1 [$shape] fails closed (exit 2)" "$rc" 2
    check_contains "U1 [$shape] reason merge-unparsed" "merge-unparsed" "$out"
done
out=$(run_hook_j "echo \$'a\\tb' ok"); rc=$?
rc_is "U1 TAB inside \$'...' is fine (no block)" "$rc" 0
# U2 (item 2): the failed-publish notice does not cancel THIS call's publish
git -C "$work" fetch -q origin main
U2H=$(git -C "$work" rev-parse origin/main)
printf 'FAILED\n' > "$pcd/postmerge-last.status"; : > "$pmlog"
out=$(post_run "gh pr merge 7 --squash --match-head-commit $U2H" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM"); rc=$?
rc_is "U2 a pinned merge call after a FAILED status exits 2 (the notice)" "$rc" 2
check_contains "U2 the notice is printed" "last background publish FAILED" "$out"
rc_is "U2 ...and the current call's publish ran exactly once (one run writes 2 lines)" "$(grep -c . "$pmlog")" 2
check_contains "U2 and the publish finished" "merge.postMerge finished" "$out"
out=$(post_run "ls" 0); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "U2 reported once only" 0 || report "U2 reported twice (rc=$rc)" 1
# U3 (item 3): a busy-path UNTRUSTED skip is surfaced once too
git -C "$work" fetch -q origin main
U3PRE=$(git -C "$work" rev-parse origin/main)
printf 'u3\n' > "$other/src/u3.py"; git -C "$other" pull -q --rebase origin main 2>/dev/null; git -C "$other" add -A; git -C "$other" commit -q -m "code u3"; git -C "$other" push -q origin HEAD:main
rm -f "$pcd/postmerge-last.status"; : > "$pmlog"
hold_lock 300
out=$(post_run "gh pr merge 7 --squash --match-head-commit $U3PRE" 0 GH_STUB_STATE=MERGED MAXINE_AGENTS_MERGE_POSTMERGE="$PM")
check_contains "U3 busy: waiting in the background" "in the background" "$out"
release_lock
n=0; while [ ! -f "$pcd/postmerge-last.status" ] && [ "$n" -lt 150 ]; do sleep 0.2; n=$((n + 1)); done
sleep 0.5
check_contains "U3 the background branch recorded UNTRUSTED" "UNTRUSTED" "$(cat "$pcd/postmerge-last.status")"
out=$(post_run "ls" 0); rc=$?
rc_is "U3 the next Bash call surfaces the skipped publish (exit 2)" "$rc" 2
check_contains "U3 the line says it was SKIPPED and why" "SKIPPED: post-merge: skipped: origin/main has changes beyond this merge" "$out"
out=$(post_run "ls" 0); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "U3 reported once only" 0 || report "U3 reported twice (rc=$rc)" 1

# V. exit 75 (EX_TEMPFAIL) from merge.postMerge = "superseded, retry once"
git -C "$work" fetch -q origin main; git -C "$work" checkout -q main; git -C "$work" reset -q --hard origin/main
V_H=$(git -C "$work" rev-parse origin/main)
v_engine() { # v_engine <postMerge command> -> engine rc on stdout's last line; output in $tmp/v.out
    rm -f "$pc/postmerge-published"
    env MAXINE_AGENTS_MERGE_POSTMERGE="$1" PM_LOG="$pmlog" PATH="$ghbin:$BASE_PATH" /bin/bash -c 'cd "$1" || exit 2; . "$2/lib/config.sh"; . "$2/lib/doc-only.sh"; . "$2/lib/committed-config.sh"; . "$2/lib/postmerge.sh"
devloop_postmerge_run "$3"; echo "ENGINE_RC=$?"' _ "$work" "$plugin_root" "$V_H" > "$tmp/v.out" 2>&1
}
: > "$pmlog"; rm -f "$tmp/v-once"
v_engine 'echo run >> "$PM_LOG"; if [ -f "'"$tmp"'/v-once" ]; then exit 0; fi; : > "'"$tmp"'/v-once"; exit 75'
check_contains "V1 a postMerge that exits 75 once: the engine returns 0" "ENGINE_RC=0" "$(cat "$tmp/v.out")"
rc_is "V1 ...and ran the command twice" "$(grep -c run "$pmlog")" 2
rc_is "V1 ...and recorded the publish exactly once" "$(grep -c "$V_H" "$pc/postmerge-published" 2>/dev/null)" 1
: > "$pmlog"
v_engine 'echo run >> "$PM_LOG"; exit 75'
check_contains "V2 a postMerge that always exits 75: the engine fails (rc 1)" "ENGINE_RC=1" "$(cat "$tmp/v.out")"
check_contains "V2 ...loudly, on the FAILED path" "post-merge: FAILED" "$(cat "$tmp/v.out")"
rc_is "V2 ...after exactly two runs" "$(grep -c run "$pmlog")" 2
[ ! -s "$pc/postmerge-published" ] && report "V2 nothing recorded as published" 0 || report "V2 a publish was recorded" 1


# W. LOOP182: gate.fastChecks run BEFORE the suite and stop it on the first failure
cd "$work" || exit 1
for g in check-fast-a check-fast-b; do
    printf '#!/bin/sh\necho "fast %s ran" >> "${MG_LOG:-/dev/null}"\nexit ${FC_RC_%s:-0}\n' "$g" "$(printf '%s' "$g" | tr 'a-z-' 'A-Z_')" > "$work/tests/$g.sh"
done
# the suite stub leaves a marker, so "the suite never started" is provable
printf '#!/bin/sh\necho "gate run-all ran" >> "${MG_LOG:-/dev/null}"\n: > "%s/suite-ran"\nexit ${MG_RC:-0}\n' "$tmp" > "$work/tests/run-all.sh"
git -C "$work" add -A; git -C "$work" commit -q -m "fast-check stubs"
HW=$(head_sha); wt0=$(git -C "$work" worktree list | wc -l | tr -d " ")
FC='["check-fast-a.sh","check-fast-b.sh"]'
wlog="$tmp/w.log"
# W1 all fast checks green -> they run in order, then the suite, then the stamp
: > "$wlog"; rm -f "$tmp/suite-ran"
out=$(mgate "$HW" MG_LOG="$wlog" MAXINE_AGENTS_GATE_FASTCHECKS="$FC"); rc=$?
rc_is "W1 green fast checks + green suite -> rc 0" "$rc" 0
[ -f "$tmp/suite-ran" ] && report "W1 the suite ran after the fast checks" 0 || report "W1 suite did not run ($out)" 1
[ "$(tr '\n' ',' < "$wlog")" = "fast check-fast-a ran,fast check-fast-b ran,gate run-all ran," ] \
    && report "W1 order: a, b, then the suite" 0 || report "W1 order wrong: $(tr '\n' ',' < "$wlog")" 1
[ -f "$pc/merge-$HW.json" ] && report "W1 stamped" 0 || report "W1 no stamp" 1
rm -f "$pc/merge-$HW.json"
# W2 a failing fast check stops the gate: FAILED naming it, no stamp, suite never starts
: > "$wlog"; rm -f "$tmp/suite-ran"
out=$(mgate "$HW" MG_LOG="$wlog" FC_RC_CHECK_FAST_A=3 MAXINE_AGENTS_GATE_FASTCHECKS="$FC"); rc=$?
rc_is "W2 failing fast check -> the check's rc (3)" "$rc" 3
check_contains "W2 same FAILED line, naming the check" "merge-gate: FAILED (exit 3) in fast check check-fast-a.sh" "$out"
[ ! -f "$tmp/suite-ran" ] && report "W2 the suite never started" 0 || report "W2 the suite ran after a failed fast check" 1
[ ! -f "$pc/merge-$HW.json" ] && report "W2 no stamp" 0 || report "W2 stamped" 1
case "$(cat "$wlog")" in *"check-fast-b"*) report "W2 stopped at the FIRST failure (b did not run)" 1 ;; *) report "W2 stopped at the first failure" 0 ;; esac
rc_is "W2 temp worktree removed" "$(git -C "$work" worktree list | wc -l | tr -d ' ')" "$wt0"
# W3 [] disables the fast checks entirely
: > "$wlog"; rm -f "$tmp/suite-ran"
out=$(mgate "$HW" MG_LOG="$wlog" FC_RC_CHECK_FAST_A=3 MAXINE_AGENTS_GATE_FASTCHECKS='[]'); rc=$?
rc_is "W3 [] disables: a would-be-failing check is not run, rc 0" "$rc" 0
case "$(cat "$wlog")" in *"fast check-fast"*) report "W3 no fast check ran" 1 ;; *) report "W3 no fast check ran" 0 ;; esac
rm -f "$pc/merge-$HW.json"
# W4 a listed check that does not exist is skipped with a note, not a failure
: > "$wlog"; rm -f "$tmp/suite-ran"
out=$(mgate "$HW" MG_LOG="$wlog" MAXINE_AGENTS_GATE_FASTCHECKS='["check-not-here.sh","check-fast-b.sh"]'); rc=$?
rc_is "W4 a missing listed check does not fail the gate" "$rc" 0
check_contains "W4 one-line skip note" "fast check check-not-here.sh not present in tests/" "$out"
case "$(cat "$wlog")" in *"fast check-fast-b ran"*) report "W4 the next check still ran" 0 ;; *) report "W4 the next check still ran" 1 ;; esac
rm -f "$pc/merge-$HW.json"
# W5 an invalid entry (path, .., space, not check-*.sh) is a config error (64) and is never executed
for bad in '../tests/check-fast-a.sh' 'tests/check-fast-a.sh' 'check-fast-a.sh --x' 'check-..sh' 'run-all.sh' '/bin/true'; do
    : > "$wlog"; rm -f "$tmp/suite-ran"
    out=$(mgate "$HW" MG_LOG="$wlog" MAXINE_AGENTS_GATE_FASTCHECKS="[\"check-fast-b.sh\",\"$bad\"]"); rc=$?
    rc_is "W5 invalid entry [$bad] -> exit 64" "$rc" 64
    check_contains "W5 [$bad] names the config error" "config error: gate.fastChecks entry" "$out"
    [ ! -s "$wlog" ] && [ ! -f "$tmp/suite-ran" ] && report "W5 [$bad]: nothing executed, not even the valid entry" 0 || report "W5 [$bad]: something ran" 1
done
out=$(mgate "$HW" MAXINE_AGENTS_GATE_FASTCHECKS='"check-fast-a.sh"'); rc=$?
rc_is "W5 a non-array value -> exit 64" "$rc" 64
# W6 the shipped default runs no fast checks (a repository opts in by listing them)
dflt=$(tr -d ' \n' < "$plugin_root/defaults.json")
check_contains "W6 default gate.fastChecks is empty" '"fastChecks":[]' "$dflt"

# P. LOOP213: the PR a merge acts on is read from the repository gh itself resolves for it (GH_REPO / GH_HOST, a
# `gh-resolved=base` remote, the PARENT of a fork), never from origin's slug: a fork checkout whose bare `gh pr
# merge 7` lands parent#7 must classify, secret-scan and check parent#7. A slug-aware stub gh resolves the repo
# the way gh does and answers per repository: parent/x#7 is a secret-shaped head (or, with P_PARENT_SHA, another),
# me/fork#7 a benign one.
pdir="$tmp/loop213"; mkdir -p "$pdir"
git init -q --bare "$pdir/origin.git"
git init -q "$pdir/work"
git -C "$pdir/work" config user.email t@example.com; git -C "$pdir/work" config user.name T; git -C "$pdir/work" config commit.gpgsign false
mkdir -p "$pdir/work/.claude" "$pdir/work/docs" "$pdir/work/src"
printf '{"enabled":true,"kanban":{"source":"files"},"risk":{"gate":"block","autoMergeCap":"M","unattendedCap":"M"},"merge":{"requires":[]}}' > "$pdir/work/.claude/maxine-agents.json"
echo hi > "$pdir/work/docs/a.md"; echo x > "$pdir/work/src/a.py"
git -C "$pdir/work" add -A; git -C "$pdir/work" commit -q -m init; git -C "$pdir/work" branch -M main
git -C "$pdir/work" remote add origin https://github.com/me/fork.git
git -C "$pdir/work" config url."$pdir/origin.git".insteadOf https://github.com/me/fork.git
git -C "$pdir/work" push -q origin main; git -C "$pdir/work" fetch -q origin; git -C "$pdir/work" remote set-head origin main >/dev/null 2>&1 || true
git -C "$pdir/work" checkout -q -b benign main; echo more >> "$pdir/work/docs/a.md"; git -C "$pdir/work" commit -q -am docs
P_BEN=$(git -C "$pdir/work" rev-parse HEAD)
git -C "$pdir/work" checkout -q -b risky main; printf 'key="AKIAABCDEFGHIJKLMNOP"\n' >> "$pdir/work/src/a.py"; git -C "$pdir/work" commit -q -am risky
P_RSK=$(git -C "$pdir/work" rev-parse HEAD)
git -C "$pdir/work" checkout -q main
mkdir -p "$pdir/bin"
cat > "$pdir/bin/gh" <<'STUB'
#!/bin/bash
# the repository gh resolves: GH_REPO, else a remote marked gh-resolved=base, else origin
echo "$*" >> "${P_LOG:?}"
[ "${1:-}" = api ] || { echo "GraphQL refused: gh $*" >&2; exit 9; }
res=""
if [ -n "${GH_REPO:-}" ]; then res="$GH_REPO"
else
    rn=$(git config --get-regexp '^remote\..*\.gh-resolved$' 2>/dev/null | sed -n 's/^remote\.\(.*\)\.gh-resolved base$/\1/p' | head -1)
    u=$(git config --get "remote.${rn:-origin}.url" 2>/dev/null)
    res=$(printf '%s' "$u" | sed 's#^.*github\.com[/:]##; s#\.git$##')
fi
case "$*" in
    *'repos/{owner}/{repo}'*) [ -z "${P_NORES:-}" ] || exit 1; echo "https://github.com/$res" ;;
    *repos/parent/x/pulls/7*) case "$*" in *'| (.state)'*) echo MERGED ;; *) echo "${P_PARENT_SHA:?}" ;; esac ;;
    *repos/me/fork/pulls/7*) case "$*" in *'| (.state)'*) echo MERGED ;; *) echo "${P_FORK_SHA:?}" ;; esac ;;
    *repos/parent/x/commits/*/check-runs*) printf '1\npass build\n' ;;
    *repos/parent/x/commits/*/status*) echo 0 ;;
    *repos/me/fork/commits/*) echo 0 ;;
    *) echo "gh: HTTP 404: Not Found" >&2; exit 1 ;;
esac
STUB
chmod +x "$pdir/bin/gh"
p_guard() { # p_guard <command> [env...] -- the merge guard run from the fork checkout
    local c="$1"; shift
    : > "$pdir/ghlog"
    payload "$c" "$pdir/work" | (cd "$pdir/work" && env PATH="$pdir/bin:$BASE_PATH" P_LOG="$pdir/ghlog" P_FORK_SHA="$P_BEN" P_PARENT_SHA="$P_RSK" \
        MAXINE_AGENTS_MERGE_CICHECKS=off MAXINE_AGENTS_GATE_PRREQUIRES='[]' MAXINE_AGENTS_MERGE_REQUIRES='[]' "$@" "$hook") 2>&1
}
# P1 an inherited GH_REPO names the parent: the secret-shaped parent#7 is the PR judged (and blocked)
out=$(p_guard "gh pr merge 7 --squash" GH_REPO=parent/x); rc=$?
rc_is "P1 GH_REPO=parent/x: the secret-shaped parent#7 head is blocked" "$rc" 2
check_contains "P1 ...as a secret-shaped line" "secret" "$out"
check_contains "P1 the head was read in parent/x" "repos/parent/x/pulls/7" "$(cat "$pdir/ghlog")"
case "$(cat "$pdir/ghlog")" in *"repos/me/fork"*) report "P1 origin's repository was never read" 1 ;; *) report "P1 origin's repository was never read" 0 ;; esac
# P2 `gh repo set-default` (a gh-resolved=base remote) on a fork: gh resolves the PARENT
git -C "$pdir/work" remote add upstream https://github.com/parent/x.git
git -C "$pdir/work" config remote.upstream.gh-resolved base
out=$(p_guard "gh pr merge 7 --squash"); rc=$?
rc_is "P2 gh-resolved=base remote: the secret-shaped parent#7 head is blocked" "$rc" 2
check_contains "P2 ...as a secret-shaped line" "secret" "$out"
check_contains "P2 the head was read in parent/x" "repos/parent/x/pulls/7" "$(cat "$pdir/ghlog")"
case "$(cat "$pdir/ghlog")" in *"repos/me/fork"*) report "P2 origin's repository was never read" 1 ;; *) report "P2 origin's repository was never read" 0 ;; esac
# P3 the checks follow the same repository: parent#7's head is benign here, and only parent/x answers a
# check run -- a checks read from origin's repository would find none and block under require
out=$(p_guard "gh pr merge 7 --squash" P_PARENT_SHA="$P_BEN" MAXINE_AGENTS_MERGE_CICHECKS=require); rc=$?
rc_is "P3 the CI read follows the resolved repository (parent/x reports a green check): allowed" "$rc" 0
check_contains "P3 the checks were read in parent/x" "repos/parent/x/commits/$P_BEN/check-runs" "$(cat "$pdir/ghlog")"
case "$(cat "$pdir/ghlog")" in *"repos/me/fork"*) report "P3 origin's repository was never read" 1 ;; *) report "P3 origin's repository was never read" 0 ;; esac
# P4 gh cannot resolve a repository: the merge is blocked (fail closed), not judged against origin
out=$(p_guard "gh pr merge 7 --squash" P_NORES=1); rc=$?
rc_is "P4 no resolvable repository -> blocked" "$rc" 2
check_contains "P4 says the PR cannot be resolved" "cannot resolve PR '7' to a head" "$out"
# P5 control: no resolved remote, no GH_REPO -> gh resolves origin (me/fork); its benign head passes
git -C "$pdir/work" remote remove upstream
out=$(p_guard "gh pr merge 7 --squash"); rc=$?
rc_is "P5 control: gh resolves origin, the benign me/fork#7 head is allowed" "$rc" 0
check_contains "P5 the head was read in me/fork" "repos/me/fork/pulls/7" "$(cat "$pdir/ghlog")"
# P6 a URL-form -R (gh accepts one) is read, not refused as a malformed repository
out=$(p_guard "gh pr merge 7 -R https://github.com/me/fork.git --squash"); rc=$?
rc_is "P6 -R <https URL>: read in me/fork, benign head allowed" "$rc" 0
check_contains "P6 the head was read in me/fork" "repos/me/fork/pulls/7" "$(cat "$pdir/ghlog")"
# P7 post-merge-publish reads the same PR the merge acted on (GH_REPO=parent/x: parent#7's head is the risky one,
# not the pinned benign head, so the publish is refused)
p_post() { # p_post <command> [env...]
    local c="$1"; shift
    : > "$pdir/ghlog"
    printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":0},"cwd":"%s"}' "$c" "$pdir/work" \
        | (cd "$pdir/work" && env PATH="$pdir/bin:$BASE_PATH" P_LOG="$pdir/ghlog" P_FORK_SHA="$P_BEN" P_PARENT_SHA="$P_RSK" \
            MAXINE_AGENTS_MERGE_POSTMERGE='true' "$@" "$pmh") 2>&1
}
out=$(p_post "gh pr merge 7 --squash --match-head-commit $P_BEN" GH_REPO=parent/x); rc=$?
check_contains "P7 post-merge-publish read PR 7 in the repository gh resolves (parent/x)" "repos/parent/x/pulls/7" "$(cat "$pdir/ghlog")"
check_contains "P7 ...found its head is not the pinned one" "does not match PR 7's recorded head" "$out"
case "$(cat "$pdir/ghlog")" in *"repos/me/fork"*) report "P7 origin's repository was never read" 1 ;; *) report "P7 origin's repository was never read" 0 ;; esac
out=$(p_post "gh pr merge 7 --squash --match-head-commit $P_BEN"); rc=$?
check_contains "P7 control: gh resolves origin, the pinned head matches PR 7's head in me/fork" "repos/me/fork/pulls/7" "$(cat "$pdir/ghlog")"
case "$out" in *"does not match"*) report "P7 control: the pin matches" 1 ;; *) report "P7 control: the pin matches" 0 ;; esac
out=$(p_post "gh pr merge 7 -R https://github.com/me/fork.git --squash --match-head-commit $P_BEN")
check_contains "P7 -R <https URL>: post-merge-publish reads the named repository" "repos/me/fork/pulls/7" "$(cat "$pdir/ghlog")"
case "$out" in *"does not match"*) report "P7 -R <https URL>: the pin matches" 1 ;; *) report "P7 -R <https URL>: the pin matches" 0 ;; esac

# P8 (LOOP213): the CI read takes the head the guard classified -- it does not look the PR up again by head branch,
# which misses a fork's (cross-repo) PR. A fork checkout whose gh resolves to the PARENT, an open cross-repo PR
# (head me:feat) with a FAILING run: a branch merge and a no-argument merge, under merge.ciChecks=wait, block
xdir="$tmp/loop213x"; mkdir -p "$xdir"
git init -q --bare "$xdir/origin.git"; git init -q "$xdir/work"
git -C "$xdir/work" config user.email t@example.com; git -C "$xdir/work" config user.name T; git -C "$xdir/work" config commit.gpgsign false
mkdir -p "$xdir/work/.claude" "$xdir/work/docs"
printf '{"enabled":true,"kanban":{"source":"files"},"merge":{"requires":[]}}' > "$xdir/work/.claude/maxine-agents.json"
echo hi > "$xdir/work/docs/a.md"; git -C "$xdir/work" add -A; git -C "$xdir/work" commit -q -m init; git -C "$xdir/work" branch -M main
git -C "$xdir/work" remote add origin https://github.com/me/fork.git
git -C "$xdir/work" config url."$xdir/origin.git".insteadOf https://github.com/me/fork.git
git -C "$xdir/work" push -q origin main; git -C "$xdir/work" fetch -q origin; git -C "$xdir/work" remote set-head origin main >/dev/null 2>&1 || true
git -C "$xdir/work" checkout -q -b feat; echo more >> "$xdir/work/docs/a.md"; git -C "$xdir/work" commit -q -am docs; git -C "$xdir/work" push -q origin feat
X_SHA=$(git -C "$xdir/work" rev-parse HEAD)
make_fake_gh_rest "$xdir/bin"
jq -n -c --arg s "$X_SHA" '[{number:7,title:"t",body:null,state:"open",merged_at:null,draft:false,html_url:"https://github.com/parent/x/pull/7",user:{login:"me"},head:{ref:"feat",sha:$s,user:{login:"me"},repo:{full_name:"me/fork"}},base:{ref:"main",sha:"b",repo:{full_name:"parent/x"}},created_at:"2026-10-01T00:00:00Z",updated_at:"2026-10-01T00:00:00Z",closed_at:null}]' > "$xdir/pulls.json"
echo '[{"name":"build","status":"completed","conclusion":"failure"}]' > "$xdir/runs-fail.json"
echo '[{"name":"build","status":"completed","conclusion":"success"}]' > "$xdir/runs-pass.json"
x_guard() { # x_guard <command> <runs-file> [env...]
    local xc_="$1" xr_="$2"; shift 2
    : > "$xdir/ghlog"
    payload "$xc_" "$xdir/work" | (cd "$xdir/work" && env PATH="$xdir/bin:$BASE_PATH" FAKE_GH_LOG="$xdir/ghlog" FAKE_GH_SLUG=parent/x FAKE_GH_PULLS="$xdir/pulls.json" \
        FAKE_GH_CHECKRUNS="$xr_" MAXINE_AGENTS_MERGE_CICHECKS=wait MAXINE_AGENTS_GATE_PRREQUIRES='[]' MAXINE_AGENTS_MERGE_REQUIRES='[]' "$@" "$hook") 2>&"$SPLIT_FD"
}
for xc in "gh pr merge --squash --match-head-commit $X_SHA|no-argument" "gh pr merge feat --squash --match-head-commit $X_SHA|branch"; do
    xcmd=${xc%%|*}; xl=${xc#*|}
    out=$(x_guard "$xcmd" "$xdir/runs-fail.json"); rc=$?
    rc_is "P8 $xl merge of a cross-repo PR with a failing run, ciChecks=wait -> exit 2" "$rc" 2
    check_contains "P8 $xl: blocked as a failing check" "merge-ci-failing" "$out"
    check_contains "P8 $xl: the checks of the classified head were read in the resolved repository" "repos/parent/x/commits/$X_SHA/check-runs" "$(cat "$xdir/ghlog")"
    case "$(cat "$xdir/ghlog")" in *"pulls?"*) report "P8 $xl: no PR was looked up by head branch" 1 ;; *) report "P8 $xl: no PR was looked up by head branch" 0 ;; esac
    out=$(x_guard "$xcmd" "$xdir/runs-pass.json"); rc=$?
    rc_is "P8 $xl control: the same PR with a passing run is allowed" "$rc" 0
done
# P9 (LOOP213): a merge by branch name or with no argument that does NOT pin its head cannot show CI for the commit
# GitHub will merge (a stale local branch: green local tip, failing newer head on GitHub) -- blocked under wait and
# under require, without reading the local tip's checks or looking the PR up again
for xc in "gh pr merge --squash|no-argument" "gh pr merge feat --squash|branch"; do
    xcmd=${xc%%|*}; xl=${xc#*|}
    for xm in wait require; do
        out=$(x_guard "$xcmd" "$xdir/runs-pass.json" MAXINE_AGENTS_MERGE_CICHECKS=$xm); rc=$?
        rc_is "P9 unpinned $xl merge, ciChecks=$xm -> exit 2" "$rc" 2
        check_contains "P9 unpinned $xl merge, ciChecks=$xm: merge-ci-unpinned" "merge-ci-unpinned" "$out"
        check_contains "P9 ...says how to pin" "pin it with --match-head-commit" "$(printf '%s' "$out" | tr 'P' 'p')"
        case "$(cat "$xdir/ghlog")" in *"/check-runs"*|*"pulls?"*) report "P9 $xl/$xm: no checks read for the local tip, no PR looked up" 1 ;; *) report "P9 $xl/$xm: no checks read for the local tip, no PR looked up" 0 ;; esac
    done
    out=$(x_guard "$xcmd" "$xdir/runs-pass.json" MAXINE_AGENTS_MERGE_CICHECKS=off); rc=$?
    rc_is "P9 unpinned $xl merge with ciChecks=off is not a CI matter: allowed" "$rc" 0
done
# P10 (LOOP214): the pin test runs BEFORE the repository test -- gh cannot name the repository (the lookup fails),
# and an unpinned merge by branch name or with no argument still blocks as merge-ci-unpinned, under wait too
# (it used to read as "CI unavailable": a notice under wait). A PINNED merge with the lookup failing stays what
# it was: unavailable (a notice under wait, a block under require).
for xc in "gh pr merge --squash|no-argument" "gh pr merge feat --squash|branch"; do
    xcmd=${xc%%|*}; xl=${xc#*|}
    for xm in wait require; do
        out=$(x_guard "$xcmd" "$xdir/runs-pass.json" MAXINE_AGENTS_MERGE_CICHECKS=$xm FAKE_GH_NOSLUG=1); rc=$?
        rc_is "P10 unpinned $xl merge, repository lookup fails, ciChecks=$xm -> exit 2" "$rc" 2
        check_contains "P10 unpinned $xl merge, lookup fails, ciChecks=$xm: merge-ci-unpinned" "merge-ci-unpinned" "$out"
    done
done
split_begin; out=$(x_guard "gh pr merge feat --squash --match-head-commit $X_SHA" "$xdir/runs-pass.json" MAXINE_AGENTS_MERGE_CICHECKS=wait FAKE_GH_NOSLUG=1); rc=$?; split_end
rc_is "P10 control: a pinned merge with the lookup failing, ciChecks=wait -> allowed (notice)" "$rc" 0
adv_json "P10 control: ...with the unavailable notice as additionalContext JSON" "CI status could not be read" "$out" "$err"
out=$(x_guard "gh pr merge feat --squash --match-head-commit $X_SHA" "$xdir/runs-pass.json" MAXINE_AGENTS_MERGE_CICHECKS=require FAKE_GH_NOSLUG=1); rc=$?
rc_is "P10 control: a pinned merge with the lookup failing, ciChecks=require -> exit 2" "$rc" 2
check_contains "P10 control: ...as merge-ci-unavailable" "merge-ci-unavailable" "$out"
# the human hint names no GraphQL `gh pr checks`: it points at the REST check-runs of the head
out=$(x_guard "gh pr merge feat --squash --match-head-commit $X_SHA" "$xdir/runs-fail.json"); rc=$?
case "$out" in *"gh pr checks"*) report "P10 the failing-check hint does not name gh pr checks" 1 ;; *) report "P10 the failing-check hint does not name gh pr checks" 0 ;; esac
check_contains "P10 the failing-check hint names the REST check-runs of the head" "commits/$X_SHA/check-runs" "$out"
# a sha GitHub has no checks for (the read fails) is unavailable, never a quiet pass under require
: > "$xdir/ghlog"
out=$(payload "gh pr merge feat --squash --match-head-commit $X_SHA" "$xdir/work" | (cd "$xdir/work" && env PATH="$xdir/bin:$BASE_PATH" FAKE_GH_LOG="$xdir/ghlog" FAKE_GH_SLUG=parent/x FAKE_GH_CHECKS_FAIL=1 MAXINE_AGENTS_MERGE_CICHECKS=require MAXINE_AGENTS_GATE_PRREQUIRES='[]' MAXINE_AGENTS_MERGE_REQUIRES='[]' "$hook") 2>&1); rc=$?
rc_is "P8 an unreadable check result under require blocks" "$rc" 2
check_contains "P8 ...as unavailable" "merge-ci-unavailable" "$out"

# Z. LOOP231: merge-gate.sh probes the committed config once, before its knob reads, and fails closed (64) when git
# cannot answer. In z231 the committed .claude/maxine-agents.json sets no gate key, so gate.merge comes from the plugin's
# defaults.json, vendored INSIDE the repository: main commits gate.merge=tests/strict.sh; the working tree (the PR
# branch's copy) says gate.merge=true. Without the probe a git failure on the defaults.json read fell back to the
# on-disk copy and stamped the head with the branch's easier gate. The PATH-shimmed git is the one
# tests/check-merge-knobs-committed.sh uses: it fails (exit 128, a fork error) on any call whose argv holds $FAIL_GIT_ON.
z231="$tmp/z231"
git init -q "$z231"
git -C "$z231" config user.email t@example.com; git -C "$z231" config user.name T; git -C "$z231" config commit.gpgsign false
mkdir -p "$z231/.claude" "$z231/plugins/maxine-agents" "$z231/tests"
printf '{"enabled":true}' > "$z231/.claude/maxine-agents.json"
printf '.claude/.pr-checks/\n' > "$z231/.gitignore"
printf '#!/bin/sh\necho strict ran >> "${MG_LOG:-/dev/null}"\nexit 0\n' > "$z231/tests/strict.sh"; chmod +x "$z231/tests/strict.sh"
printf '{"gate":{"merge":"tests/strict.sh","fastChecks":[]}}\n' > "$z231/plugins/maxine-agents/defaults.json"
git -C "$z231" add -A && git -C "$z231" commit -q -m "main: the plugin vendored, gate.merge in its defaults"
git -C "$z231" branch -q -M main
printf '{"gate":{"merge":"true","fastChecks":[]}}\n' > "$z231/plugins/maxine-agents/defaults.json"
Z231=$(git -C "$z231" rev-parse HEAD)
zpc="$z231/.claude/.pr-checks"
real_git=$(command -v git)
zshim="$tmp/z231-gitshim"; mkdir -p "$zshim"
cat > "$zshim/git" <<EOF
#!/bin/bash
if [ -n "\${FAIL_GIT_ON:-}" ] && { [ -z "\${FAIL_GIT_PWD:-}" ] || [ "\$PWD" = "\$FAIL_GIT_PWD" ]; }; then
    case " \$* " in
        *"\$FAIL_GIT_ON"*) echo "\${FAIL_GIT_MSG:-fatal: cannot fork: Resource temporarily unavailable}" >&2; exit "\${FAIL_GIT_RC:-128}" ;;
    esac
fi
exec "$real_git" "\$@"
EOF
chmod +x "$zshim/git"
zgate() { (cd "$z231" && env PATH="$zshim:$PATH" CLAUDE_PLUGIN_ROOT="$z231/plugins/maxine-agents" "$@" "$mg" "$Z231") 2>&1; }
grep -q '"merge":"true"' "$z231/plugins/maxine-agents/defaults.json"; report "Z0 (LOOP231 fixture) the working tree's defaults.json says gate.merge=true" $?
# Z1 healthy git: main's committed gate.merge runs and is recorded, as before
: > "$tmp/z231.log"; rm -f "$zpc"/merge-*.json
out=$(zgate MG_LOG="$tmp/z231.log"); rc=$?
rc_is "Z1 (LOOP231) healthy git: merge-gate.sh rc 0" "$rc" 0
check_contains "Z1 (LOOP231) ...stamped with main's committed gate.merge" '"suite":"tests/strict.sh"' "$(cat "$zpc/merge-$Z231.json" 2>/dev/null)"
check_contains "Z1 (LOOP231) ...which ran" "strict ran" "$(cat "$tmp/z231.log")"
# Z2 a git that fails only the defaults.json ls-tree: fail closed, no stamp, never the branch's gate.merge=true
rm -f "$zpc"/merge-*.json
out=$(zgate FAIL_GIT_ON="plugins/maxine-agents/defaults.json"); rc=$?
rc_is "Z2 (LOOP231) a failing defaults.json ls-tree -> exit 64" "$rc" 64
check_contains "Z2 (LOOP231) ...naming the read and git's error" "cannot read the committed defaults.json: fatal: cannot fork" "$out"
[ ! -f "$zpc/merge-$Z231.json" ] && report "Z2 (LOOP231) ...and no stamp written" 0 || report "Z2 (LOOP231) stamped through a failed committed read: $(cat "$zpc/merge-$Z231.json")" 1
# Z3 a failing .claude/maxine-agents.json ls-tree (layer 2) fails closed the same way
out=$(zgate FAIL_GIT_ON="-- .claude/maxine-agents.json"); rc=$?
rc_is "Z3 (LOOP231) a failing .claude/maxine-agents.json ls-tree -> exit 64" "$rc" 64
check_contains "Z3 (LOOP231) ...naming the committed config" "cannot read the committed config: fatal: cannot fork" "$out"
# Z4 an inherited memo cache is never served: planted, it would say gate.merge=true
rm -f "$zpc"/merge-*.json
out=$(zgate _DL_COMMITTED_CACHE_KEY="$z231" _DL_COMMITTED_CACHE_RC=0 _DL_COMMITTED_CACHE_NOREPO= _DL_COMMITTED_CACHE_JSON='{"gate":{"merge":"true"}}' _DL_COMMITTED_CACHE_SEL1=refs/heads/main _DL_COMMITTED_CACHE_SEL2=refs/heads/main); rc=$?
rc_is "Z4 (LOOP231) a planted memo cache: rc 0" "$rc" 0
check_contains "Z4 (LOOP231) ...judged by main's committed gate.merge, not the planted one" '"suite":"tests/strict.sh"' "$(cat "$zpc/merge-$Z231.json" 2>/dev/null)"
rm -f "$zpc"/merge-*.json
# Z5 (LOOP190) a git that fails the default-branch lookup (symbolic-ref) dies with the step named: never the guess
#    "main" (on a repo whose default is trunk a guessed main reads as "no such ref") and no stamp
out=$(zgate FAIL_GIT_ON=" symbolic-ref "); rc=$?
rc_is "Z5 (LOOP190) a failing symbolic-ref -> exit 64" "$rc" 64
check_contains "Z5 (LOOP190) ...naming the default-branch lookup and git's error" "cannot resolve the default branch: fatal: cannot fork" "$out"
[ ! -f "$zpc/merge-$Z231.json" ] && report "Z5 (LOOP190) ...and no stamp written" 0 || report "Z5 (LOOP190) stamped through a failed default-branch lookup" 1
rm -f "$zpc"/merge-*.json

# X. LOOP384: a stamp for exactly this head, written under exactly this committed config, is reused (the gate is not
# run again); a stamp for another sha, one written under another committed config, or a legacy stamp without the
# config fingerprint all run the gate.
xr="$tmp/x384"; xlog="$tmp/x384.log"
git init -q "$xr"
git -C "$xr" config user.email t@example.com; git -C "$xr" config user.name T; git -C "$xr" config commit.gpgsign false
mkdir -p "$xr/.claude"
printf '{"enabled":true,"gate":{"test":"./g.sh","fastChecks":[]}}' > "$xr/.claude/maxine-agents.json"
printf '#!/bin/sh\necho "x384 gate at $(git rev-parse HEAD)" >> "%s"\nexit 0\n' "$xlog" > "$xr/g.sh"
chmod +x "$xr/g.sh"
printf '.claude/.pr-checks/\n' > "$xr/.gitignore"
git -C "$xr" add -A; git -C "$xr" commit -q -m x0; git -C "$xr" branch -M main
X1=$(git -C "$xr" rev-parse HEAD)
printf 'y\n' > "$xr/y.txt"; git -C "$xr" add y.txt; git -C "$xr" commit -q -m x1
X2=$(git -C "$xr" rev-parse HEAD)
xpc="$xr/.claude/.pr-checks"
xgate() { (cd "$xr" && "$mg" "$1") 2>&1; }
xruns() { grep -c "at $1" "$xlog" 2>/dev/null || true; }
: > "$xlog"
out=$(xgate "$X1"); rc=$?
rc_is "X1 (LOOP384) first run on a head passes" "$rc" 0
rc_is "X1 (LOOP384) ...and ran the gate once" "$(xruns "$X1")" 1
check_contains "X1 (LOOP384) ...the stamp records the config it was written under" '"config":"' "$(cat "$xpc/merge-$X1.json" 2>/dev/null)"
out=$(xgate "$X1"); rc=$?
rc_is "X2 (LOOP384) same head, same committed config: rc 0" "$rc" 0
rc_is "X2 (LOOP384) ...and the gate did NOT run again" "$(xruns "$X1")" 1
check_contains "X2 (LOOP384) ...it says the stamp was reused" "reused the stamp for ${X1:0:7}" "$out"
# a stamp file named for X2 whose content is X1's (a stamp for a different sha) runs the gate
cp "$xpc/merge-$X1.json" "$xpc/merge-$X2.json"
out=$(xgate "$X2"); rc=$?
rc_is "X3 (LOOP384) a stamp for a different sha: rc 0" "$rc" 0
rc_is "X3 (LOOP384) ...the gate ran on the head" "$(xruns "$X2")" 1
check_contains "X3 (LOOP384) ...and the stamp now names the head" "\"sha\":\"$X2\"" "$(cat "$xpc/merge-$X2.json" 2>/dev/null)"
# a legacy stamp (no config fingerprint) runs the gate
printf '{"sha":"%s","suite":"./g.sh","timestamp":"2026-01-01T00:00:00Z","via":"merge-gate.sh"}\n' "$X1" > "$xpc/merge-$X1.json"
out=$(xgate "$X1"); rc=$?
rc_is "X4 (LOOP384) a stamp without a config fingerprint: the gate ran" "$(xruns "$X1")" 2
# a different committed config (any key, even one the gate does not read) runs the gate on the same head
printf '{"enabled":true,"gate":{"test":"./g.sh","fastChecks":[]},"note":"changed"}' > "$xr/.claude/maxine-agents.json"
git -C "$xr" commit -q -am "config change"
out=$(xgate "$X1"); rc=$?
rc_is "X5 (LOOP384) same head, a different committed config: rc 0" "$rc" 0
rc_is "X5 (LOOP384) ...and the gate ran again" "$(xruns "$X1")" 3
out=$(xgate "$X1"); rc=$?
rc_is "X5 (LOOP384) ...whose new stamp is then reused under that config" "$(xruns "$X1")" 3
# an env override of the suite is a different gate: it runs
out=$( (cd "$xr" && MAXINE_AGENTS_GATE_TEST="./g.sh # other" "$mg" "$X1") 2>&1); rc=$?
rc_is "X6 (LOOP384) a different suite (env override) on the same head: the gate ran" "$(xruns "$X1")" 4
# gate.fastChecks is part of the gate: another list on the same head and committed config runs it
out=$(xgate "$X1"); out=$(xgate "$X1")   # X6 left a stamp for the other suite: re-establish the baseline, then reuse it
rc_is "X7 (LOOP384) the baseline stamp is reused" "$(xruns "$X1")" 5
out=$( (cd "$xr" && MAXINE_AGENTS_GATE_FASTCHECKS='["check-zz-absent.sh"]' "$mg" "$X1") 2>&1); rc=$?
rc_is "X7 (LOOP384) a different gate.fastChecks list on the same head: the gate ran" "$(xruns "$X1")" 6
# the committed defaults.json is part of the fingerprint: on the LOOP231 fixture (the plugin vendored in the
# repository), a changed key in main's defaults.json runs the gate on the same head
: > "$tmp/z231.log"; rm -f "$zpc"/merge-*.json
out=$(zgate MG_LOG="$tmp/z231.log"); out=$(zgate MG_LOG="$tmp/z231.log")
rc_is "X8 (LOOP384) the baseline stamp is reused" "$(grep -c 'strict ran' "$tmp/z231.log")" 1
printf '{"gate":{"merge":"tests/strict.sh","fastChecks":[]},"note":"changed"}\n' > "$z231/plugins/maxine-agents/defaults.json"
git -C "$z231" commit -q -m "defaults change" -- plugins/maxine-agents/defaults.json
out=$(zgate MG_LOG="$tmp/z231.log"); rc=$?
rc_is "X8 (LOOP384) a changed committed defaults.json on the same head: rc 0" "$rc" 0
rc_is "X8 (LOOP384) ...and the gate ran again" "$(grep -c 'strict ran' "$tmp/z231.log")" 2

# SS. LOOP699: a new head takes over the stamp of a gated commit that has the same files (merge.reuseSameTree).
# Each row draws its history from commits made of file lists (ss_c): B is the base, "land x" the squash of x on the
# default branch, P the gated lane commit, M the merge that keeps P's files. A row runs merge-gate.sh on M (does the
# suite run again?), then the merge guard on a stamp written by hand that names P: both must give the row's answer, with
# its reason. A mutant leaves one condition out of the shared proof: then both take the stamp over for the row's M.
so="$tmp/ss-origin.git"; sw="$tmp/ss"; slog="$tmp/ss.log"; spc="$sw/.claude/.pr-checks"
git init -q --bare "$so"; git init -q "$sw"
git -C "$sw" config user.email t@example.com; git -C "$sw" config user.name T; git -C "$sw" config commit.gpgsign false
git -C "$sw" remote add origin "$so"
mkdir -p "$spc" "$sw/tests"
ss_cfg() { printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"test":"./g.sh","fastChecks":["check-ff.sh"]}%s}' "$1" > "$sw/.claude/maxine-agents.json"; }
printf '#!/bin/sh\necho "suite at $(git rev-parse HEAD)" >> "%s"\nexit "${G_RC:-0}"\n' "$slog" > "$sw/g.sh"
printf '#!/bin/sh\necho "fast at $(git rev-parse HEAD)" >> "%s"\n[ -z "${FF_KILL:-}" ] || kill -KILL "$(cat "$FF_KILL")"\nexit "${FF_RC:-0}"\n' "$slog" > "$sw/tests/check-ff.sh"
chmod +x "$sw/g.sh"
printf '.claude/.pr-checks/\n' > "$sw/.gitignore"
ss_cfg ''
git -C "$sw" add -A; git -C "$sw" commit -q -m off; git -C "$sw" branch -M main
ss_off=$(git -C "$sw" rev-parse HEAD)
ss_cfg ',"merge":{"reuseSameTree":true}'
git -C "$sw" commit -q -am on
B=$(git -C "$sw" rev-parse HEAD)
git -C "$sw" push -q origin main 2>/dev/null; git -C "$sw" fetch -q origin; git -C "$sw" remote set-head origin main
ss_files=$(git -C "$sw" ls-tree "$B")
ss_c() { # ss_c <message> "<parents>" [<file>=<content>...]: prints a new commit with the base files and these
    local msg="$1" par="$2" f t args=""
    shift 2
    t=$({ printf '%s\n' "$ss_files"
        for f in "$@"; do printf '100644 blob %s\t%s\n' "$(printf '%s\n' "${f#*=}" | git -C "$sw" hash-object -w --stdin)" "${f%%=*}"; done; } | git -C "$sw" mktree)
    for f in $par; do args="$args -p $f"; done
    # shellcheck disable=SC2086 # the parents are words
    git -C "$sw" commit-tree "$t" $args -m "$msg"
}
ss_main() { git -C "$sw" push -q -f origin "$1:refs/heads/main" 2>/dev/null; }
ss_fp=""
ss_stamp() { # ss_stamp <head> <named commit> [suite] [fingerprint]
    printf '{"sha":"%s","suite":"%s","timestamp":"x","via":"merge-gate.sh","config":"%s"}\n' "$2" "${3:-./g.sh}" "${4:-$ss_fp}" > "$spc/merge-$1.json"
}
ss_pl="$plugin_root"
ss_gate() { local h="$1"; shift; (cd "$sw" && env CLAUDE_PLUGIN_ROOT="$ss_pl" "$@" "$ss_pl/scripts/merge-gate.sh" "$h") 2>&1; }
ss_guard() { # ss_guard <head> [env...]: the merge of <head>, pinned
    local h="$1"; shift
    git -C "$sw" checkout -q -f --detach "$h"
    payload "gh pr merge --squash --match-head-commit $h" "$sw" | (cd "$sw" && env CLAUDE_PLUGIN_ROOT="$ss_pl" MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' MAXINE_AGENTS_MERGE_CICHECKS=off "$@" "$ss_pl/hooks/guard-risk-tier.sh") 2>&1
}
ss_suites() { grep -c "^suite at $1" "$slog" || true; }
ss_named() { sed -n 's/^{"sha":"\([0-9a-f]*\)".*/\1/p' "$spc/merge-$1.json" 2>/dev/null; }
ss_try() { # ss_try <M> <P> <D>: ss_s and ss_g are "taken", else what the script and the guard say
    ss_main "$3"; rm -f "$spc"/merge-*.json; ss_stamp "$2" "$2"; : > "$slog"
    ss_s=$(ss_gate "$1") || ss_s="failed: $ss_s"
    if [ "$(ss_suites "$1")" -eq 0 ] && [ "$(ss_named "$1")" = "$2" ]; then ss_s=taken; fi
    ss_stamp "$1" "$2"
    ss_g=$(ss_guard "$1") && ss_g=taken
}
ss_is() { # ss_is <label> <taken | the reason> <M> <P> <D>
    ss_try "$3" "$4" "$5"
    if [ "$2" = taken ]; then
        [ "$ss_s" = taken ]; report "$1: merge-gate.sh takes the stamp over (${ss_s:0:300})" $?
        [ "$ss_g" = taken ]; report "$1: the guard accepts it (${ss_g:0:300})" $?
        return 0
    fi
    check_contains "$1: merge-gate.sh says why" "is not taken over: $2; the gate runs" "$ss_s"
    [ "$(ss_suites "$3")" -eq 1 ] && [ "$(ss_named "$3")" = "$4" ]; report "$1: ...and the suite ran" $?
    check_contains "$1: the guard refuses a stamp that names P" "$2 [reason=merge-gate-not-taken-over]" "$ss_g"
}
ss_mdir="$tmp/ss-plugin"; cp -R "$plugin_root" "$ss_mdir"
ss_mut() { # ss_mut <name> <sed-expr> <M> <P> <D>: without the condition both take the stamp over
    sed "$2" "$plugin_root/lib/doc-only.sh" > "$ss_mdir/lib/doc-only.sh"
    ! cmp -s "$plugin_root/lib/doc-only.sh" "$ss_mdir/lib/doc-only.sh"; report "SS mutant $1: the sed changes the proof" $?
    ss_pl="$ss_mdir"; ss_try "$3" "$4" "$5"; ss_pl="$plugin_root"
    [ "$ss_s" = taken ]; report "SS mutant $1: its row goes red in the script (${ss_s:0:300})" $?
    [ "$ss_g" = taken ]; report "SS mutant $1: its row goes red in the guard (${ss_g:0:300})" $?
}

# SS1 the card's case: lane b is built on lane a, a lands as a squash, and a merge of the default branch into b
# conflicts by text. M keeps b's files.
a=$(ss_c a "$B" f=a x=1); b=$(ss_c b "$a" f=b x=1 y=1)
sa=$(ss_c "land a" "$B" f=a x=1); m=$(ss_c m "$b $sa" f=b x=1 y=1)
git -C "$sw" merge-tree --write-tree "$sa" "$b" >/dev/null 2>&1; rc_is "SS1 (fixture) git's own merge conflicts" $? 1
ss_main "$sa"; : > "$slog"
out=$(ss_gate "$b"); rc=$?
rc_is "SS1 the full gate passes on P" "$rc" 0
ss_fp=$(sed -n 's/.*"config":"\([0-9a-f]*\)".*/\1/p' "$spc/merge-$b.json")
grep -qE '^\{"sha":"'"$b"'","suite":"\./g\.sh","timestamp":"[^"]*","via":"merge-gate\.sh","config":"[0-9a-f]{40}"\}$' "$spc/merge-$b.json"; report "SS1 a real run's stamp keeps its five fields" $?
out=$(ss_gate "$m"); rc=$?
rc_is "SS1 M passes" "$rc" 0
rc_is "SS1 ...without the suite" "$(ss_suites "$m")" 0
rc_is "SS1 ...with the fast checks run at M" "$(grep -c "^fast at $m" "$slog")" 1
check_contains "SS1 ...it names the run it relies on" "${m:0:7} takes over the stamp of ${b:0:7}" "$out"
[ "$(ss_named "$m")" = "$b" ]; report "SS1 ...and M's stamp names P" $?
out=$(ss_guard "$m"); rc=$?
rc_is "SS1 the guard accepts it" "$rc" 0

# SS2 two lanes land one after the other: the stamp taken over by the first head is no source for the second
c=$(ss_c c "$b" f=b x=1 y=1 z=1); m1=$(ss_c m1 "$c $sa" f=b x=1 y=1 z=1)
sb=$(ss_c "land b" "$sa" f=b x=1 y=1); m2=$(ss_c m2 "$m1 $sb" f=b x=1 y=1 z=1)
rm -f "$spc"/merge-*.json; ss_stamp "$c" "$c"; : > "$slog"
out=$(ss_gate "$m1"); [ "$(ss_named "$m1")" = "$c" ]; report "SS2 the first head takes P's stamp over ($out)" $?
ss_main "$sb"; out=$(ss_gate "$m2")
[ "$(ss_suites "")" -eq 0 ] && [ "$(ss_named "$m2")" = "$c" ]; report "SS2 the second head's stamp names P, not the first head ($out)" $?
out=$(ss_guard "$m2"); rc=$?
rc_is "SS2 the guard accepts it" "$rc" 0
rm -f "$spc/merge-$c.json"; : > "$slog"
out=$(ss_guard "$m2")
check_contains "SS2 P's own stamp is gone: the guard refuses" "the stamp of ${c:0:7}, the commit the full gate ran on, is gone [reason=merge-gate-not-taken-over]" "$out"
out=$(ss_gate "$m2"); rc_is "SS2 ...and merge-gate.sh runs the suite" "$(ss_suites "$m2")" 1

# SS3 the fast checks decide at M
rm -f "$spc"/merge-*.json; ss_stamp "$b" "$b"; ss_main "$sa"
out=$(ss_gate "$m" FF_RC=3); rc=$?
rc_is "SS3 a red fast check at M fails the gate" "$rc" 3
[ ! -e "$spc/merge-$m.json" ]; report "SS3 ...and M gets no stamp" $?
# ...and an older stamp of M does not outlive a run at M that is not green: the guard would accept M on it
ss_other=0123456789012345678901234567890123456789
ss_red() { # ss_red <plugin>: ss_r says for each run what the guard then finds, "gone" or "kept"
    local k rc; ss_pl="$1"; ss_r=""; ss_main "$sa"
    for k in fast suite config killed; do
        rm -f "$spc"/merge-*.json; ss_stamp "$b" "$b"
        case "$k" in
            (fast) ss_stamp "$m" "$b"; ss_gate "$m" FF_RC=3 ;;
            (suite) ss_stamp "$m" "$b"; rm -f "$spc/merge-$b.json"; ss_gate "$m" G_RC=3 ;;
            (config) ss_stamp "$m" "$m" "" "$ss_other"; ss_gate "$m" FF_RC=3 ;;
            # the fast check kills merge-gate.sh, whose process id the file holds
            (killed) ss_stamp "$m" "$m" "" "$ss_other"
                (cd "$sw" && env CLAUDE_PLUGIN_ROOT="$ss_pl" TMPDIR="$tmp" FF_KILL="$tmp/ss-pid" sh -c 'echo $$ > "$FF_KILL"; exec "$0" "$1"' "$ss_pl/scripts/merge-gate.sh" "$m") ;;
        esac >/dev/null 2>&1
        rc=$?
        ss_stamp "$b" "$b"; out=$(ss_guard "$m") && out=kept
        case "$out" in (*"[reason=merge-gate-missing]"*) out=gone ;; esac
        ss_r="$ss_r$k $rc ${out:0:200}, "
    done
    ss_pl="$plugin_root"
}
ss_red "$plugin_root"
[ "$ss_r" = "fast 3 gone, suite 3 gone, config 3 gone, killed 137 gone, " ]
report "SS3 a red fast check, a red suite, a red run after a stamp of another config, a killed run: M's older stamp is gone ($ss_r)" $?
rm -f "$spc"/merge-*.json; mkdir "$spc/merge-$m.json"; : > "$slog"
out=$(ss_gate "$m"); rc=$?; rmdir "$spc/merge-$m.json"
rc_is "SS3 an older stamp that cannot be removed stops the gate" "$rc" 64
check_contains "SS3 ...with its reason" "cannot remove the older stamp of ${m:0:7}" "$out"
[ ! -s "$slog" ]; report "SS3 ...before anything runs" $?

# SS4 the setting: off, nothing changes; only the default branch's committed config turns it on
off_p=$(ss_c "the lane turns it on" "$ss_off" f=a); off_m=$(ss_c "nothing new" "$off_p" f=a)
ss_off_try() { # ss_off_try <plugin>: ss_n suites ran at off_m, out what merge-gate.sh said, ss_g the guard
    ss_pl="$1"; rm -f "$spc"/merge-*.json; : > "$slog"
    out=$(ss_gate "$off_p"); out=$(ss_gate "$off_m"); ss_n=$(ss_suites "$off_m")
    cp "$spc/merge-$off_p.json" "$spc/merge-$off_m.json"
    ss_g=$(ss_guard "$off_m") && ss_g=taken
    ss_pl="$plugin_root"
}
git -C "$sw" checkout -q -f --detach "$off_m"
git -C "$sw" update-ref refs/heads/main "$ss_off"; ss_main "$ss_off"
ss_off_try "$plugin_root"
rc_is "SS4 on in the lane and its checkout, off on the default branch: the suite runs" "$ss_n" 1
[ "$out" = "merge-gate: fast check check-ff.sh at ${off_m:0:7}
merge-gate: running './g.sh' at ${off_m:0:7} in a clean detached worktree
merge-gate: PASSED -- stamped ${off_m:0:7}" ]; report "SS4 ...with the messages of a gate without the setting ($out)" $?
check_contains "SS4 ...and the guard answers a stamp of another commit as before" "merge-gate stamp does not match head ${off_m:0:7} [reason=merge-gate-stale]" "$ss_g"
ss_mon="$tmp/ss-plugin-on"; cp -R "$plugin_root" "$ss_mon"
for f in scripts/merge-gate.sh hooks/guard-risk-tier.sh; do
    sed 's/"\$(devloop_committed_config_strict merge.reuseSameTree false)" = "true"/true = true/' "$plugin_root/$f" > "$ss_mon/$f"
    ! cmp -s "$plugin_root/$f" "$ss_mon/$f"; report "SS mutant setting: the sed changes $f" $?
done
ss_off_try "$ss_mon"
rc_is "SS mutant setting: SS4 goes red in the script" "$ss_n" 0
[ "$ss_g" = taken ]; report "SS mutant setting: SS4 goes red in the guard ($ss_g)" $?
git -C "$sw" update-ref refs/heads/main "$B"
sed '/GUARD:st-withdraw$/d' "$plugin_root/scripts/merge-gate.sh" > "$ss_mdir/scripts/merge-gate.sh"
ss_red "$ss_mdir"; cp "$plugin_root/scripts/merge-gate.sh" "$ss_mdir/scripts/merge-gate.sh"
[ "$ss_r" = "fast 3 kept, suite 3 kept, config 3 kept, killed 137 kept, " ]; report "SS mutant withdraw: every run of SS3 leaves the older stamp ($ss_r)" $?

# SS5 P and its stamp, judged by the guard on a stamp written by hand (merge-gate.sh picks only stamps it can use)
ss_p() { # ss_p <label> <reason> <mutant sed> <M> <named commit> <D> [suite] [fingerprint] [sha in P's own stamp]
    ss_main "$6"; rm -f "$spc"/merge-*.json; ss_stamp "$5" "${9:-$5}" "${7:-}" "${8:-}"; ss_stamp "$4" "$5"
    out=$(ss_guard "$4"); check_contains "$1: the guard refuses" "$2 [reason=merge-gate-not-taken-over]" "$out"
    sed "$3" "$plugin_root/lib/doc-only.sh" > "$ss_mdir/lib/doc-only.sh"
    ss_pl="$ss_mdir"; out=$(ss_guard "$4"); rc=$?; ss_pl="$plugin_root"
    rc_is "$1: without the condition the guard lets it through" "$rc" 0
}
b2=$(ss_c "b again" "$a" f=b x=1 y=1); other=$(ss_c "m with files of the lane's past" "$b $sa" f=a x=1)
ss_p "SS5 P's stamp was itself taken over" "the stamp of ${b:0:7} was itself taken over" '/GUARD:st-own$/d' "$m" "$b" "$sa" "" "" "$a"
ss_p "SS5 P was gated with another suite" "${b:0:7} was gated with another suite or config" '/GUARD:st-config$/d' "$m" "$b" "$sa" other
ss_p "SS5 P was gated under another config" "${b:0:7} was gated with another suite or config" '/GUARD:st-config$/d' "$m" "$b" "$sa" "" 0123456789012345678901234567890123456789
ss_p "SS5 P has other files" "the head does not have the files of ${b:0:7}" '/GUARD:st-tree$/d' "$other" "$b" "$sa"
ss_p "SS5 P is no ancestor" "${b2:0:7} is not in the history of the head" '/GUARD:st-anc$/d; /GUARD:st-built$/d' "$m" "$b2" "$sa"
ss_main "$sa"; rm -f "$spc"/merge-*.json; ss_stamp "$m" main
out=$(ss_guard "$m"); check_contains "SS5 a stamp that names no commit: the guard refuses" "the stamp names no commit [reason=merge-gate-not-taken-over]" "$out"
rm -f "$spc"/merge-*.json; ss_stamp "$b" "$b" "" 0123456789012345678901234567890123456789; : > "$slog"
out=$(ss_gate "$m"); rc_is "SS5 P gated under another config: merge-gate.sh runs the suite" "$(ss_suites "$m")" 1

# SS6 the default branch moves between the stamp and the merge: what landed is not undone, whether or not
# merge.requires has main-current
sq=$(ss_c "land another lane" "$sa" f=a x=1 q=1); ss_main "$sq"; ss_main "$sa"
ss_moved() { # ss_moved <plugin> <merge.requires>: M's stamp was taken over, then the remote moved (not fetched here)
    ss_main "$sa"; rm -f "$spc"/merge-*.json; ss_stamp "$b" "$b"; ss_stamp "$m" "$b"
    git -C "$so" update-ref refs/heads/main "$sq"
    ss_pl="$1"; out=$(ss_guard "$m" MAXINE_AGENTS_MERGE_REQUIRES="$2"); rc=$?; ss_pl="$plugin_root"
}
ss_moved "$plugin_root" '["main-current","merge-gate"]'
check_contains "SS6 main-current sees it" "[reason=merge-behind-main]" "$out"
ss_moved "$plugin_root" '["merge-gate"]'
check_contains "SS6 without main-current the merge-gate leg fetches and sees it" "the head does not hold the tip of the default branch [reason=merge-gate-not-taken-over]" "$out"
sed '/GUARD:st-fetch$/d' "$plugin_root/hooks/guard-risk-tier.sh" > "$ss_mon/hooks/guard-risk-tier.sh"
ss_moved "$ss_mon" '["merge-gate"]'; rc_is "SS mutant fetch: SS6 goes red in the guard" "$rc" 0
mv "$so" "$so.away"; ss_stamp "$m" "$b"; out=$(ss_guard "$m" MAXINE_AGENTS_MERGE_REQUIRES='["merge-gate"]'); mv "$so.away" "$so"
check_contains "SS6 a fetch that fails is a refusal" "[reason=merge-fetch-failed]" "$out"
s7=$(ss_c "an empty commit on a" "$sa" f=a x=1)
ss_is "SS6 the head does not hold the tip" "the head does not hold the tip of the default branch" "$m" "$b" "$s7"
ss_mut tip '/GUARD:st-tip$/d' "$m" "$b" "$s7"

# SS7 M drops something that landed
had="the default branch holds something the lane never had"
back="since ${B:0:7} the default branch held something that the lane did not have by then, or took back something that the lane still has"
mq=$(ss_c mq "$b $sq" f=b x=1 y=1)
ss_is "SS7 another lane landed too" "$had" "$mq" "$b" "$sq"
sz=$(ss_c "land another change of f" "$sa" f=z x=1); mz=$(ss_c mz "$b $sz" f=b x=1 y=1)
ss_is "SS7 ...which changed a file of this lane" "$had" "$mz" "$b" "$sz"
ss_mut lane 's/^    \[ -n "\$q" \] || .*GUARD:st-q$/    q=${q:-$b}/; /GUARD:st-new$/d' "$mz" "$b" "$sz"
ra=$(ss_c "revert a" "$sa"); mr=$(ss_c mr "$b $ra" f=b x=1 y=1)
ss_is "SS7 a landed and was reverted" "$back" "$mr" "$b" "$ra"
ss_mut reverted '/GUARD:st-new$/d' "$mr" "$b" "$ra"
a1=$(ss_c a1 "$B" f=a); a2=$(ss_c a2 "$a1" f=a x=1); bb=$(ss_c bb "$a2" f=b x=1 y=1)
s2=$(ss_c "land a2" "$B" f=a x=1); rp=$(ss_c "revert a part of it" "$s2" f=a); mp=$(ss_c mp "$bb $rp" f=b x=1 y=1)
ss_is "SS7 a part of it was reverted" "$back" "$mp" "$bb" "$rp"
# the lane below landed with another change beside it, so no commit of the default branch has a later state of the lane
n1=$(ss_c "land n" "$B" n=1); n2=$(ss_c "land a beside it" "$n1" n=1 f=a x=1); n3=$(ss_c "revert a" "$n2" n=1); n4=$(ss_c "revert n" "$n3")
mn=$(ss_c mn "$b $n4" f=b x=1 y=1)
ss_is "SS7 it landed in another form and was reverted" "$back" "$mn" "$b" "$n4"
ss_mut only-later-states 's/_dl_st_lines all "\$upto" "\$new"/_dl_st_lines none "$after" "$new"/' "$mn" "$b" "$n4"
rw=$(ss_c "the rewritten branch" "$B" f=a); lq=$(ss_c "lane on the old branch" "$n1" n=1 f=a); lr=$(ss_c "lane b" "$lq" n=1 f=b)
mw=$(ss_c mw "$lr $rw" n=1 f=b)
ss_is "SS7 the default branch was rewritten without a commit the lane has" "$had" "$mw" "$lr" "$rw"
ss_is "SS7 the default branch was reset to before the squash" "the head holds a commit that is neither on the default branch nor built on ${b:0:7}" "$m" "$b" "$B"
ss_mut built-on '/GUARD:st-built$/d' "$m" "$b" "$B"
et=$(git -C "$sw" mktree </dev/null); e0=$(git -C "$sw" commit-tree "$et" -m empty)
ea=$(ss_c ea "$e0" f=a); eb=$(ss_c eb "$ea" f=b); es=$(ss_c "land ea" "$e0" f=a)
ew=$(git -C "$sw" commit-tree "$et" -p "$es" -m "remove everything"); em=$(ss_c em "$eb $ew" f=b)
ss_is "SS7 the default branch went back to the empty tree" "since ${e0:0:7} the default branch held something that the lane did not have by then, or took back something that the lane still has" "$em" "$eb" "$ew"

# SS8 the lane itself drops what landed
r1=$(ss_c "a taken back in the lane" "$a1"); b3=$(ss_c b3 "$r1" f=b y=1); sa1=$(ss_c "land a1" "$B" f=a); m3=$(ss_c m3 "$b3 $sa1" f=b y=1)
ss_is "SS8 a revert inside the lane" "after ${a1:0:7} the lane went back to files it had before" "$m3" "$b3" "$sa1"
ss_mut lane-back '/GUARD:st-back$/d' "$m3" "$b3" "$sa1"
b4=$(ss_c b4 "$a" f=b); m4=$(ss_c m4 "$b4 $sa" f=b)
ss_is "SS8 one file of it taken back" "the head changes a path that ${b4:0:7} had not changed since ${B:0:7}" "$m4" "$b4" "$sa"
ss_mut paths '/GUARD:st-paths$/d' "$m4" "$b4" "$sa"
a5=$(ss_c "a, reworked" "$a" f=a x=2); o5=$(ss_c "a5 merged, the lane's files kept" "$b $a5" f=b x=1 y=1); s5=$(ss_c "land a5" "$B" f=a x=2)
m5=$(ss_c m5 "$o5 $s5" f=b x=1 y=1)
ss_is "SS8 a merge in the lane dropped the rework that landed" "not every commit of the lane after ${a5:0:7} was made on top of it" "$m5" "$o5" "$s5"
ss_mut on-top '/GUARD:st-top$/d' "$m5" "$o5" "$s5"
x6=$(ss_c "more" "$b" f=b x=1 y=1 w=1); y6=$(ss_c "revert more" "$x6" f=b x=1 y=1); m6=$(ss_c m6 "$y6 $sa" f=b x=1 y=1)
ss_is "SS8 a commit after P with files the gate never saw" "the head holds a commit after ${b:0:7} with files the lane never had" "$m6" "$b" "$sa"
ss_mut extra '/GUARD:st-more$/d' "$m6" "$b" "$sa"

# SS9 histories that keep the proof
e9=$(ss_c "an empty commit" "$a" f=a x=1); b9=$(ss_c b9 "$e9" f=b x=1 y=1); m9=$(ss_c m9 "$b9 $sa" f=b x=1 y=1)
ss_is "SS9 two commits of the lane have the files that landed" taken "$m9" "$b9" "$sa"
a10=$(ss_c "a again, on the revert" "$ra" f=a x=1); b10=$(ss_c b10 "$a10" f=b x=1 y=1); s10=$(ss_c "land a again" "$ra" f=a x=1)
m10=$(ss_c m10 "$b10 $s10" f=b x=1 y=1)
ss_is "SS9 a was reverted before the lane began, and landed again" taken "$m10" "$b10" "$s10"

# SS10 a history git cannot vouch for
u=$(ss_c u "$B" u=1); v=$(ss_c v "$B" v=1); l11=$(ss_c "u and v" "$u $v" u=1 v=1); d11=$(ss_c "v and u" "$v $u" u=1 v=1)
b11=$(ss_c b11 "$l11" u=1 v=1 y=1); m11=$(ss_c m11 "$b11 $d11" u=1 v=1 y=1)
ss_is "SS10 several merge bases" "${b11:0:7} and the default branch have no single merge base" "$m11" "$b11" "$d11"
ss_mut one-base 's/merge-base --all/merge-base/' "$m11" "$b11" "$d11"
printf '%s\n' "$ss_off" > "$sw/.git/shallow"
ss_is "SS10 a shallow clone" "the clone is shallow" "$m" "$b" "$sa"
ss_mut shallow '/GUARD:st-shallow$/d' "$m" "$b" "$sa"
rm -f "$sw/.git/shallow"
git -C "$sw" replace "$a" "$(ss_c "not what a was" "$B" f=z x=1)"; git -C "$sw" replace "$sa" "$a"
ss_is "SS10 a replaced object is not believed" "$had" "$mz" "$b" "$sz"
ss_mut replaced 's/ --no-replace-objects//' "$mz" "$b" "$sz"
git -C "$sw" replace -d "$a" "$sa" >/dev/null 2>&1
mkdir -p "$sw/.git/info"; printf '%s %s\n' "$b" "$sz" > "$sw/.git/info/grafts"
ss_is "SS10 nor is a graft" "$had" "$mz" "$b" "$sz"
ss_mut grafts 's/ GIT_GRAFT_FILE=\/dev\/null//' "$mz" "$b" "$sz"
rm -f "$sw/.git/info/grafts"
b12=$(ss_c "a base of its own" "$B" k=1); a12=$(ss_c a12 "$b12" k=1 f=a); p12=$(ss_c p12 "$a12" k=1 f=b); s12=$(ss_c "land a12" "$b12" k=1 f=a); m12=$(ss_c m12 "$p12 $s12" k=1 f=b)
ss_is "SS10 (fixture) the row below without the fault" taken "$m12" "$p12" "$s12"
t12=$(git -C "$sw" rev-parse "$b12^{tree}"); t12="$sw/.git/objects/${t12:0:2}/${t12:2}"; mv "$t12" "$tmp/ss-tree"
ss_is "SS10 a tree git cannot read" "git cannot read the history, or a part of it is longer than 1000 commits" "$m12" "$p12" "$s12"
mv "$tmp/ss-tree" "$t12"
sed 's/1001/2/; s/n > 1000/n > 1/' "$plugin_root/lib/doc-only.sh" > "$ss_mdir/lib/doc-only.sh"
ss_pl="$ss_mdir"; ss_is "SS10 a lane longer than the bound (1 commit here)" "git cannot read the history, or a part of it is longer than 1000 commits" "$m" "$b" "$sa"; ss_pl="$plugin_root"

# git as the proof sees it, for the rows below: SS_LATE names a call that runs into its time limit (the box answers 124),
# as does every call that may fetch into a partial clone; SS_IDS is a sed script on what git prints
mkdir -p "$tmp/ss-bin"
printf '#!/bin/sh\ncase " $* " in (*" --no-replace-objects "*) ;; (*) exec "%s" "$@" ;; esac\n[ "${GIT_NO_LAZY_FETCH:-}" = 1 ] || exit 124\n[ -z "${SS_LATE:-}" ] || case " $* " in (*" $SS_LATE "*) exit 124 ;; esac\no=$("%s" "$@"); rc=$?\n[ -z "$o" ] || printf "%%s\\n" "$o" | sed "${SS_IDS:-}"; exit $rc\n' "$(command -v git)" "$(command -v git)" > "$tmp/ss-bin/git"
chmod +x "$tmp/ss-bin/git"
ss_main "$sa"
for f in "--is-shallow-repository" "$b^{tree}" "--is-ancestor $b" "--is-ancestor $sa" "merge-base --all" "--count --ancestry-path"; do
    rm -f "$spc"/merge-*.json; ss_stamp "$m" "$b"; ss_stamp "$b" "$b"
    out=$(ss_guard "$m" PATH="$tmp/ss-bin:$PATH" SS_LATE="$f")
    check_contains "SS10 git runs out of time at $f: the reason says so" "does not cover it: git cannot read the history" "$out"
done
# two ids that awk takes for the same number
ss_ids="s/$(git -C "$sw" rev-parse "$a^{tree}")/0000000000e00000000000000000000000000001/;s/$(git -C "$sw" rev-parse "$sz^{tree}")/0000000000e00000000000000000000000000002/"
ss_main "$sz"; rm -f "$spc"/merge-*.json; ss_stamp "$mz" "$b"; ss_stamp "$b" "$b"
out=$(ss_guard "$mz" PATH="$tmp/ss-bin:$PATH" SS_IDS="$ss_ids")
check_contains "SS10 ids are compared as text" "does not cover it: $had" "$out"

# SS11 what the proof leaves to others, so that nobody takes it for an oversight. The lane was built on the files the
# default branch has now; a file it then puts back to a version from in between is a change in its own diff, which the
# review reads and a full run on the same files would not refuse
a16=$(ss_c a16 "$B" f=1); a17=$(ss_c a17 "$a16" f=2); p17=$(ss_c p17 "$a17" f=1 g=1); s17=$(ss_c "land a17" "$B" f=2); m17=$(ss_c m17 "$p17 $s17" f=1 g=1)
ss_is "SS11 the lane puts a file back to an earlier version of what landed" taken "$m17" "$p17" "$s17"
# ...and so is a change it makes again after both had taken it back
a18=$(ss_c "revert x" "$(ss_c "add x" "$a1" f=a x=1)" f=a); p18=$(ss_c p18 "$a18" f=a x=1 y=1); s18=$(ss_c "revert x" "$(ss_c "land x" "$sa1" f=a x=1)" f=a); m18=$(ss_c m18 "$p18 $s18" f=a x=1 y=1)
ss_is "SS11 the lane brings back what the default branch reverted" taken "$m18" "$p18" "$s18"
# a lane that lands under its own id moves the merge base, so x, which b4 took back, is new in the list of changed
# paths. b4 is contained in the default branch then, and merges on its own stamp
s19=$(ss_c "land a as a merge commit" "$B $a" f=a x=1); m19=$(ss_c m19 "$b4 $s19" f=b)
ss_is "SS11 one file taken back, and the lane below landed as a merge commit" taken "$m19" "$b4" "$s19"
# the rewritten branch still has the files of one of the lane's commits: review-clean refuses a head that carries purged commits
s20=$(ss_c "the rewritten branch, without x" "$B" f=a); m20=$(ss_c m20 "$bb $s20" f=b x=1 y=1)
ss_is "SS11 the default branch was rewritten to an earlier state of the lane" taken "$m20" "$bb" "$s20"

if [ "$fail" -eq 0 ]; then echo "check-merge-gate: ok"; exit 0; fi
echo "check-merge-gate: $fail check(s) FAILED" >&2
exit 1
