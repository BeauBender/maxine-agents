#!/bin/bash
# tests/check-optin-writes.sh -- the kanban write scripts refuse a repo that has not opted in
# (no .claude/maxine-agents.json): exit 3, one line, no commit, no push, no ref; read-only verbs still work;
# the same calls succeed once the config exists.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
scripts="$repo_root/plugins/maxine-agents/scripts"
. "$script_dir/lib/hermetic-git.sh"

export CLAUDE_PLUGIN_ROOT="$repo_root/plugins/maxine-agents"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-optin-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

msg="maxine-agents: this repo has not opted in; run /maxine-agents:init"

git init -q --bare "${tmp:?}/origin.git"
git clone -q "${tmp:?}/origin.git" "${tmp:?}/work" 2>/dev/null
work="${tmp:?}/work"
git -C "$work" checkout -q -B main
mkdir -p "$work/kanban/backlog"
: > "$work/.keep"
git -C "$work" add -- .keep
git -C "$work" commit -q -m init
git -C "$work" push -q origin main 2>/dev/null

card="${tmp:?}/card.md"
printf '%s\n' '---' 'epic: e' 'depends_on: []' 'gate: none' 'requires: []' 'model: sonnet' 'kind: fix' '---' '# T' > "$card"
ful="${tmp:?}/full.md"
printf '%s\n' '---' 'id: FIX1' 'epic: e' 'depends_on: []' 'gate: none' 'requires: []' 'model: sonnet' 'kind: fix' '---' '# T' > "$ful"

snap() { printf '%s|%s|%s' "$(git -C "$work" rev-parse HEAD)" "$(git -C "${tmp:?}/origin.git" for-each-ref | wc -l | tr -d ' ')" "$(git -C "$work" status --porcelain | wc -l | tr -d ' ')"; }

# expect_refused <label> <cmd...>: exit 3, the one line, nothing written
expect_refused() {
    local label="$1" before after out rc
    shift
    before=$(snap)
    out=$(cd "$work" && KANBAN_SOURCE=files "$@" 2>&1); rc=$?
    after=$(snap)
    [ "$rc" -eq 3 ] && [ "$out" = "$msg" ] && [ "$before" = "$after" ]
    report "$label refused without config (rc=$rc)" $?
}

expect_refused "file-card.sh" "$scripts/file-card.sh" --prefix FIX --file "$card" --source files
expect_refused "kanban.sh stage" "$scripts/kanban.sh" stage "$ful" backlog
expect_refused "kanban.sh stage-batch" "$scripts/kanban.sh" stage-batch "$ful"
expect_refused "kanban.sh move" "$scripts/kanban.sh" move FIX1 in-progress
expect_refused "kanban.sh init" "$scripts/kanban.sh" init
expect_refused "claim-card.sh claim" "$scripts/claim-card.sh" claim FIX1
expect_refused "claim-card.sh release" "$scripts/claim-card.sh" release FIX1
expect_refused "kanban-backfill-issues.sh --apply" "$scripts/kanban-backfill-issues.sh" --apply
expect_refused "claim-card.sh heartbeat" "$scripts/claim-card.sh" heartbeat FIX1
expect_refused "claim-card.sh adopt" "$scripts/claim-card.sh" adopt FIX1
expect_refused "kanban.sh gate-clear" "$scripts/kanban.sh" gate-clear FIX1
expect_refused "claim-card.sh reap --apply" "$scripts/claim-card.sh" reap --apply

# read-only verbs are unaffected
out=$(cd "$work" && KANBAN_SOURCE=files "$scripts/kanban.sh" show FIX1 2>&1); rc=$?
case "$out" in (*"not opted in"*) rc=99 ;; esac
[ "$rc" -ne 99 ] && [ "$rc" -ne 3 ]; report "kanban.sh show is not refused (rc=$rc)" $?
out=$(cd "$work" && KANBAN_SOURCE=files "$scripts/claim-card.sh" ready 2>&1); rc=$?
case "$out" in (*"not opted in"*) rc=99 ;; esac
[ "$rc" -ne 99 ] && [ "$rc" -ne 3 ]; report "claim-card.sh ready is not refused (rc=$rc)" $?

out=$(cd "$work" && KANBAN_SOURCE=files "$scripts/kanban-backfill-issues.sh" 2>&1); rc=$?
[ "$rc" -ne 3 ]; report "kanban-backfill-issues.sh dry run is not refused (rc=$rc)" $?

# once opted in, the same calls go through
mkdir -p "$work/.claude"
printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
git -C "$work" add -- .claude/maxine-agents.json
git -C "$work" commit -q -m config
git -C "$work" push -q origin main 2>/dev/null

out=$(cd "$work" && KANBAN_SOURCE=files "$scripts/file-card.sh" --origin selftest --prefix FIX --file "$card" --source files 2>&1); rc=$?
[ "$rc" -eq 0 ]; report "file-card.sh succeeds once opted in (rc=$rc)" $?
out=$(cd "$work" && KANBAN_SOURCE=files "$scripts/kanban.sh" stage "$ful" backlog 2>&1); rc=$?
[ "$rc" -eq 0 ]; report "kanban.sh stage succeeds once opted in (rc=$rc)" $?
out=$(cd "$work" && KANBAN_SOURCE=files "$scripts/claim-card.sh" claim FIX77 2>&1); rc=$?
[ "$rc" -eq 0 ]; report "claim-card.sh claim succeeds once opted in (rc=$rc)" $?

# a linked worktree has no copy of an untracked config; the main checkout's copy opts it in
git init -q --bare "${tmp:?}/origin2.git"
git clone -q "${tmp:?}/origin2.git" "${tmp:?}/main2" 2>/dev/null
git -C "${tmp:?}/main2" checkout -q -B main
: > "${tmp:?}/main2/.keep"
git -C "${tmp:?}/main2" add -- .keep
git -C "${tmp:?}/main2" commit -q -m init
git -C "${tmp:?}/main2" push -q origin main 2>/dev/null
git -C "${tmp:?}/main2" worktree add -q -b linked "${tmp:?}/linked2" 2>/dev/null
mkdir -p "${tmp:?}/main2/.claude"
printf '{}' > "${tmp:?}/main2/.claude/maxine-agents.json"
out=$(cd "${tmp:?}/linked2" && "$scripts/claim-card.sh" claim FIX88 2>&1); rc=$?
[ "$rc" -eq 0 ]; report "claim-card.sh claim succeeds from a linked worktree opted in by the main checkout (rc=$rc)" $?

# kanban.sh roots at the worktree's own toplevel, so only the guard's second leg finds the main checkout's config
mkdir -p "${tmp:?}/linked2/kanban/backlog"
: > "${tmp:?}/linked2/kanban/backlog/.keep"
git -C "${tmp:?}/linked2" add -f -- kanban/backlog/.keep
git -C "${tmp:?}/linked2" commit -q -m "kanban dir"
printf "%s\n" "---" "id: FIX2" "epic: e" "depends_on: []" "gate: none" "requires: []" "model: sonnet" "kind: fix" "---" "# T" > "${tmp:?}/full2.md"
out=$(cd "${tmp:?}/linked2" && KANBAN_SOURCE=files "$scripts/kanban.sh" stage "${tmp:?}/full2.md" backlog 2>&1); rc=$?
[ "$rc" -eq 0 ]; report "kanban.sh stage succeeds from a linked worktree opted in by the main checkout (rc=$rc)" $?

# an inherited root cache naming an opted-in repo must not opt another repo in
git init -q "${tmp:?}/noconf"
mkdir -p "${tmp:?}/noconf/kanban/backlog"
out=$(cd "${tmp:?}/noconf" && _MAXINE_AGENTS_ROOT_CACHE="${tmp:?}/main2" KANBAN_SOURCE=files "$scripts/kanban.sh" stage "$card" backlog 2>&1); rc=$?
[ "$rc" -eq 3 ] && [ "$out" = "$msg" ]; report "kanban.sh stage ignores an inherited _MAXINE_AGENTS_ROOT_CACHE (rc=$rc)" $?

if [ "$fail" -ne 0 ]; then echo "check-optin-writes: FAIL ($fail)" >&2; exit 1; fi
echo "check-optin-writes: ok"
