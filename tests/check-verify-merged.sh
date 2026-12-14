#!/bin/bash
# tests/check-verify-merged.sh -- selftest for
# plugins/maxine-agents/scripts/verify-merged.sh (LOOP4): the guard that a PR is
# actually MERGED before any downstream finalize step is allowed to run.
#
# LOOP213: the state is read over REST (lib/gh-pr-rest.sh), so the PATH-stubbed gh is the
# REST-only stub of tests/lib/fake-gh-rest.sh (REST works, GraphQL -- any `gh pr ...` -- is
# refused with exit 9, as in a Claude Code cloud session); the PRs are the REST-shaped rows of
# $FAKE_GH_PULLS. Drives the REAL script against it. Asserts: exit 0 only for state=MERGED;
# non-zero for OPEN/CLOSED; and, as the failure paths, exit 2 (never 0) for a failed read, an
# empty clean-exit read, a missing PR (404), no repository to ask and no lib/gh-pr-rest.sh,
# each naming the reason on stderr; a missing PR-number argument is a usage error.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only (not `-e`) -- most of this script's job is
# invoking commands that are SUPPOSED to fail.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fake-gh-rest.sh"
vm="$repo_root/plugins/maxine-agents/scripts/verify-merged.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-verify-merged-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

if ! command -v jq >/dev/null 2>&1; then
    echo "ok - check-verify-merged: skipped (no system jq to back the stub gh)"
    exit 0
fi

[ -x "$vm" ] || report "verify-merged.sh is executable" 1

bin_dir="$tmp/bin"
make_fake_gh_rest "$bin_dir"
export PATH="$bin_dir:$PATH"
calls="$tmp/gh-calls.log"
export FAKE_GH_LOG="$calls"
: > "$calls"

# 42 merged   43 open   44 closed unmerged
{ mk_rest_pr 42 "FIX1: landed" fix1 main loopbot closed x merged
  mk_rest_pr 43 "FIX2: in flight" fix2 main loopbot open
  mk_rest_pr 44 "FIX3: abandoned" fix3 main loopbot closed
} | jq -s . > "$tmp/pulls.json"
export FAKE_GH_PULLS="$tmp/pulls.json"
# a neutral cwd: a plain directory, so origin names nothing and the env/-R paths are what is read
nowhere="$tmp/not-a-repo"
mkdir -p "$nowhere"
export GH_CEILING_DIRECTORIES="$tmp" GIT_CEILING_DIRECTORIES="$tmp"
export MAXINE_AGENTS_PR_REPO=o/r

run() { (cd "$nowhere" && "$vm" "$@"); }

# --- positive control: MERGED -> exit 0 -------------------------------
out=$(run 42 2>"$tmp/err")
rc=$?
report "MERGED exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
printf '%s' "$out" | grep -qi "OK" && report "MERGED stdout says OK" 0 || report "MERGED stdout says OK" 1

# --- negative: OPEN -----------------------------------------------------
run 43 >/dev/null 2>"$tmp/err"
rc=$?
report "OPEN exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
grep -q "OPEN" "$tmp/err" && report "OPEN stderr names the actual state" 0 || report "OPEN stderr names the actual state" 1

# --- negative: CLOSED (closed, never merged) -----------------------------
run 44 >/dev/null 2>"$tmp/err"
rc=$?
report "CLOSED exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
grep -q "CLOSED" "$tmp/err" && report "CLOSED stderr names the actual state" 0 || report "CLOSED stderr names the actual state" 1

# --- failure paths: never read as merged, exit 2, the reason on stderr ------
FAKE_GH_FAILVIEW=1 run 42 >/dev/null 2>"$tmp/err"
rc=$?
report "a failed read exits 2 (network/auth)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
grep -qi "REST read of PR 42" "$tmp/err" && report "failed-read stderr explains the REST read failure" 0 || report "failed-read stderr explains the REST read failure" 1

FAKE_GH_VIEWEMPTY=1 run 42 >/dev/null 2>"$tmp/err"
rc=$?
report "an empty clean-exit read exits 2, never MERGED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
grep -qi "empty\|failed" "$tmp/err" && report "empty-read stderr explains the empty result" 0 || report "empty-read stderr explains the empty result" 1

run 99 >/dev/null 2>"$tmp/err"
rc=$?
report "a missing PR (404) exits 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
grep -qi "NOT merged" "$tmp/err" && report "missing-PR stderr says it is treated as not merged" 0 || report "missing-PR stderr says it is treated as not merged" 1

run abc >/dev/null 2>"$tmp/err"
rc=$?
report "a non-numeric PR argument exits 2 (the lib refuses it, no call made)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

(cd "$nowhere" && env -u MAXINE_AGENTS_PR_REPO -u KANBAN_ISSUES_REPO FAKE_GH_NOSLUG=1 "$vm" 42 >/dev/null 2>"$tmp/err")
rc=$?
report "no -R, no env, no origin and gh cannot name the repo: exits 2, not proven merged" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# no lib/gh-pr-rest.sh beside the script: a failed read, not a crash and not MERGED
mkdir -p "$tmp/nolib/scripts"
cp "$vm" "$tmp/nolib/scripts/verify-merged.sh"
(cd "$nowhere" && "$tmp/nolib/scripts/verify-merged.sh" 42 >/dev/null 2>"$tmp/err")
rc=$?
report "no lib/gh-pr-rest.sh: exits 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
grep -q "gh-pr-rest.sh is missing" "$tmp/err" && report "no-lib stderr names the missing lib" 0 || report "no-lib stderr names the missing lib" 1

# gh itself absent: its own exit 2 (a PATH holding only the basics)
mkdir -p "$tmp/basic"
for c in bash dirname cat grep sed awk tr cut date sleep mkdir rm git env; do
    p=$(command -v "$c" 2>/dev/null) && ln -sf "$p" "$tmp/basic/$c"
done
(cd "$nowhere" && PATH="$tmp/basic" /bin/bash "$vm" 42 >/dev/null 2>"$tmp/err")
rc=$?
report "gh absent: exits 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# --- usage: missing PR number ---------------------------------------------
"$vm" >/dev/null 2>"$tmp/err"
rc=$?
report "missing PR number exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
grep -qi "usage" "$tmp/err" && report "usage error explains the invocation" 0 || report "usage error explains the invocation" 1

# --- no GraphQL: a `gh pr ...` call would be refused by the stub (exit 9) ---
grep -q '^pr ' "$calls" && report "no gh pr call was made (REST only)" 1 || report "no gh pr call was made (REST only)" 0

# --- LOOP15 E2E run-7 regression: cross-repo PR resolution ------------------
# A bare PR read resolves the CWD repo -- a cross-repo finalize (cwd in the plugins repo, PR in the
# consumer repo) queried the wrong repo's PR numbering. verify-merged threads a repo: explicit -R,
# else MAXINE_AGENTS_PR_REPO, else KANBAN_ISSUES_REPO, else origin, else gh's own resolution.
unset MAXINE_AGENTS_PR_REPO
: > "$calls"
run 42 -R fake/explicit >/dev/null 2>&1
rc=$?
report "-R flag: exits 0 on MERGED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q -- "repos/fake/explicit/pulls/42" "$calls" && report "-R flag threaded into the REST read" 0 || report "-R flag threaded into the REST read" 1

: > "$calls"
KANBAN_ISSUES_REPO=fake/ambient run 42 >/dev/null 2>&1
grep -q -- "repos/fake/ambient/pulls/42" "$calls" && report "KANBAN_ISSUES_REPO fallback threaded" 0 || report "KANBAN_ISSUES_REPO fallback threaded" 1

: > "$calls"
MAXINE_AGENTS_PR_REPO=fake/pr-repo KANBAN_ISSUES_REPO=fake/ambient run 42 >/dev/null 2>&1
grep -q -- "repos/fake/pr-repo/pulls/42" "$calls" && report "MAXINE_AGENTS_PR_REPO wins over KANBAN_ISSUES_REPO" 0 || report "MAXINE_AGENTS_PR_REPO wins over KANBAN_ISSUES_REPO" 1

# --- #211: with no -R and no env, the CODE repo is origin's owner/repo -------
# On a fork gh's own default is the PARENT, so a bare read looks the PR up in the wrong repository.
# Origin's slug is pinned; a checkout whose origin names no repo (or no checkout at all) keeps gh's
# own {owner}/{repo} resolution.
fork="$tmp/fork"
git init -q "$fork"
git -C "$fork" remote add origin "https://github.com/fork-owner/proj.git"
: > "$calls"
(cd "$fork" && "$vm" 42 >/dev/null 2>&1)
rc=$?
report "fork origin: exits 0 on MERGED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q -- "repos/fork-owner/proj/pulls/42" "$calls" && report "fork origin: the read pins fork-owner/proj" 0 || report "fork origin: expected the read of fork-owner/proj (calls: $(cat "$calls"))" 1
: > "$calls"
(cd "$fork" && KANBAN_ISSUES_REPO=fake/ambient "$vm" 42 >/dev/null 2>&1)
grep -q -- "repos/fake/ambient/pulls/42" "$calls" && report "fork origin: an explicit KANBAN_ISSUES_REPO still wins (cross-repo finalize)" 0 || report "fork origin: KANBAN_ISSUES_REPO should still win (calls: $(cat "$calls"))" 1
: > "$calls"
(cd "$fork" && "$vm" 42 -R fake/explicit >/dev/null 2>&1)
grep -q -- "repos/fake/explicit/pulls/42" "$calls" && report "fork origin: an explicit -R still wins" 0 || report "fork origin: -R should still win (calls: $(cat "$calls"))" 1
# LOOP213: gh accepts -R as a URL; the REST read takes it as OWNER/REPO (and, for a GHE host, HOST/OWNER/REPO)
: > "$calls"
(cd "$fork" && "$vm" 42 -R https://github.com/url-owner/url-proj.git >/dev/null 2>&1)
rc=$?
report "-R as an https URL: exits 0 on MERGED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q -- "repos/url-owner/url-proj/pulls/42" "$calls" && report "-R as an https URL: the read pins url-owner/url-proj" 0 || report "-R as an https URL: expected url-owner/url-proj (calls: $(cat "$calls"))" 1
git -C "$fork" remote set-url origin "$tmp/some/local/path.git"
: > "$calls"
(cd "$fork" && FAKE_GH_SLUG=resolved/byGh "$vm" 42 >/dev/null 2>&1)
grep -q -- "repos/resolved/byGh/pulls/42" "$calls" && report "origin with no slug: gh's own {owner}/{repo} resolution names the repo" 0 || report "origin with no slug: expected resolved/byGh (calls: $(cat "$calls"))" 1
: > "$calls"
(cd "$nowhere" && FAKE_GH_SLUG=resolved/byGh "$vm" 42 >/dev/null 2>&1)
grep -q -- "repos/resolved/byGh/pulls/42" "$calls" && report "no flag/env, no repo: gh's own resolution names the repo" 0 || report "no flag/env, no repo: expected resolved/byGh (calls: $(cat "$calls"))" 1

if [ "$fail" -eq 0 ]; then
    echo "check-verify-merged: ok"
    exit 0
fi
echo "check-verify-merged: $fail check(s) FAILED" >&2
exit 1
