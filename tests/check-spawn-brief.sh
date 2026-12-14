#!/bin/bash
# tests/check-spawn-brief.sh -- LOOP102: spawn briefs share a byte-identical static prefix so the
# prompt cache hits. Pins plugins/maxine-agents/scripts/spawn-brief.sh (preamble verbatim, then the
# per-spawn tail), the two preamble docs (>= 2000 characters, nothing per-spawn in them), and that
# the commands/docs that build briefs document "preamble first, tail last".
#
# The mutation rows prove the prefix check is not vacuous: a brief that opens with the per-spawn
# `git log -5` paste (the old spawn shape) must fail it.
#
# Auto-discovered by tests/run-all.sh. bash-3.2-safe: no arrays, no mapfile, no process
# substitution, no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
dl="$repo_root/plugins/maxine-agents"
gen="$dl/scripts/spawn-brief.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

T=$(mktemp -d "${TMPDIR:-/tmp}/spawn-brief-XXXXXX") || exit 2
trap 'rm -rf "${T:?}"' EXIT

# the per-spawn pattern: a card id with or without a colon (LOOP102 here), a /tmp/ path, a #N reference
per_spawn_re='git log -5|^BUDGET:|(^|[^0-9a-fA-F])[0-9a-f]{7,40}([^0-9a-fA-F]|$)|/home/|/Users/|[A-Z]+[0-9]+:|[A-Z]{2,}[0-9]+([^0-9]|$)|/tmp/|#[0-9]+'

# prefix_same <file-a> <file-b> <n>: do the first n bytes of both files match?
prefix_same() {
    head -c "$3" "$1" > "${T:?}/pa"
    head -c "$3" "$2" > "${T:?}/pb"
    cmp -s "${T:?}/pa" "${T:?}/pb"
}
size() { wc -c < "$1" | tr -d ' '; }

# fixture tails for two different cards
printf '%s\n' 'CARD FIX7: fix the thing' 'main log: aaa1111 one' 'BUDGET: 80000' 'worktree /x/a' > "${T:?}/tail-a"
printf '%s\n' 'CARD FIX9: other thing, different body' 'main log: bbb2222 two' 'BUDGET: 40000' 'worktree /x/b' > "${T:?}/tail-b"

for role in implementer reviewer; do
    pre="$dl/docs/$role-preamble.md"
    [ -f "$pre" ] || { report "$role preamble exists" 1; continue; }
    n=$(size "$pre")
    [ "$n" -ge 2600 ] && report "$role preamble is >= 2600 characters (got $n)" 0 || report "$role preamble is too short for the cache minimum (got $n)" 1
    w=$(wc -w < "$pre" | tr -d ' ')
    [ "$w" -ge 400 ] && report "$role preamble is >= 400 words (got $w)" 0 || report "$role preamble is under 400 words (got $w)" 1
    [ "$(tail -c 1 "$pre" | od -An -c | tr -d ' ')" = '\n' ] && report "$role preamble ends with a newline" 0 || report "$role preamble must end with a newline" 1

    /bin/bash "$gen" "$role" --tail-file "${T:?}/tail-a" > "${T:?}/$role-a" 2>/dev/null; rca=$?
    /bin/bash "$gen" "$role" --tail-file "${T:?}/tail-b" > "${T:?}/$role-b" 2>/dev/null; rcb=$?
    [ "$rca" -eq 0 ] && [ "$rcb" -eq 0 ] && report "spawn-brief.sh $role exits 0" 0 || report "spawn-brief.sh $role exits 0 (got $rca/$rcb)" 1

    prefix_same "${T:?}/$role-a" "${T:?}/$role-b" "$n" && report "$role: two briefs share a prefix of at least the preamble length" 0 || report "$role: two briefs diverge inside the preamble" 1
    prefix_same "${T:?}/$role-a" "$pre" "$n" && report "$role: the brief opens with the preamble byte-for-byte" 0 || report "$role: the brief does not open with the preamble" 1
    cmp -s "${T:?}/$role-a" "${T:?}/$role-b" && report "$role: the two briefs differ somewhere (tail is per-spawn)" 1 || report "$role: the two briefs differ somewhere (tail is per-spawn)" 0
    tail -c "$(size "${T:?}/tail-a")" "${T:?}/$role-a" | cmp -s - "${T:?}/tail-a" && report "$role: the tail comes last, verbatim" 0 || report "$role: the tail is not last/verbatim" 1

    # nothing per-spawn inside the preamble
    if grep -qE "$per_spawn_re" "$pre"; then report "$role preamble carries a per-spawn item (git log paste, BUDGET:, sha, absolute path, /tmp path, #N reference or card id)" 1; else report "$role preamble carries nothing per-spawn" 0; fi
    # the preamble never tells the agent to ask a person
    if grep -qiE 'ask the (user|owner)' "$pre"; then report "$role preamble must not tell the agent to ask a person" 1; else report "$role preamble never asks a person" 0; fi

    # MUTATION: git-log paste first, preamble after -> the prefix row must fail
    { printf '%s\n' 'CONTEXT: last 5 commits: aaa1111 one'; cat "$pre"; cat "${T:?}/tail-a"; } > "${T:?}/mut-a"
    { printf '%s\n' 'CONTEXT: last 5 commits: bbb2222 two'; cat "$pre"; cat "${T:?}/tail-b"; } > "${T:?}/mut-b"
    if prefix_same "${T:?}/mut-a" "${T:?}/mut-b" "$n"; then report "$role mutation (git log first) is caught by the prefix check" 1; else report "$role mutation (git log first) is caught by the prefix check" 0; fi
    if prefix_same "${T:?}/mut-a" "$pre" "$n"; then report "$role mutation (git log first) is caught by the opens-with-preamble check" 1; else report "$role mutation (git log first) is caught by the opens-with-preamble check" 0; fi
done

# --- commit-subject rule: the preamble and both rework recipes tell an implementer to prefix subjects with the card id ---
for f in "$dl/docs/implementer-preamble.md" "$dl/docs/orchestrate/ship.md" "$dl/docs/orchestrate/dead-wait.md"; do
    if grep -qiF 'start every commit subject' "$f" && grep -qF '<card id>: ' "$f"; then report "$(basename "$f") tells implementers to start commit subjects with the card id" 0; else report "$(basename "$f") tells implementers to start commit subjects with the card id" 1; fi
done

# --- LOOP274 item 2: each widened per-spawn alternative fails a fixture; clean text passes ---
for fx in 'see LOOP102 here' 'card FIX7: x' 'card F7: x' 'path /tmp/abc/x' 'refs #489 too' 'tail LOOP9'; do
    printf '%s\n' "$fx" > "${T:?}/fx"
    if grep -qE "$per_spawn_re" "${T:?}/fx"; then report "per-spawn pattern flags fixture: $fx" 0; else report "per-spawn pattern must flag fixture: $fx" 1; fi
done
printf '%s\n' 'a $TMPDIR path, a hash and UTF-8 text are fine' 'use ${T:?}/f here' > "${T:?}/fx"
if grep -qE "$per_spawn_re" "${T:?}/fx"; then report "per-spawn pattern passes a clean fixture" 1; else report "per-spawn pattern passes a clean fixture" 0; fi

# --- LOOP274 item 1: the preambles pin their safety rules; a copy without the line fails the row ---
# pin_has <file> <fixed-string>: the pin check itself, used on the real preamble and on its mutant.
# rule_row <role> <label> <fixed-string>: the real preamble passes pin_has; for a negated rule, a copy
# with the negation flipped must FAIL the same pin_has (revert proof).
pin_has() { grep -qF -- "$2" "$1"; }
rule_row() {
    rr_pre="$dl/docs/$1-preamble.md"
    if pin_has "$rr_pre" "$3"; then report "$1 preamble pins: $2" 0; else report "$1 preamble must pin: $2" 1; fi
    # a negated rule broken in place (negation flipped) must fail the pin too
    sed "s/Do not/You may/g; s/do not/you may/g; s/cannot/can/g" "$rr_pre" > "${T:?}/rule-flip"
    if pin_has "${T:?}/rule-flip" "$3"; then
        case "$3" in *'Do not'*|*'do not'*|*cannot*) report "$1 negation-flip proof ($2): flipping the negation must fail the pin" 1 ;; esac
    else
        case "$3" in *'Do not'*|*'do not'*|*cannot*) report "$1 negation-flip proof ($2): flipping the negation fails the pin" 0 ;; esac
    fi
}
rule_row implementer 'no push, PR or merge' 'Do not push, do not open a PR, do not merge.'
rule_row implementer 'no kanban or claim mutation' 'Do not run `kanban.sh` or `claim-card.sh` mutations'
rule_row implementer 'no write to the card or Issue' 'Do not write to the card or Issue at all.'
rule_row implementer 'explicit-path commits' 'Commit with explicit paths (`git commit -F <msgfile> -- <paths>`).'
rule_row implementer 'no git add -A / add .' 'Do not use `git add -A` or `git add .`'
rule_row implementer 'no bare git stash' 'do not run a bare `git stash`'
rule_row implementer 'scratch ${VAR:?} guard' 'guard every path built from a scratch variable'
rule_row implementer 'scratch ${VAR:?} form' '`${VAR:?}`'
rule_row reviewer 'read-only reviewer' 'one narrow, read-only reviewer'
rule_row reviewer 'cannot approve, merge, push or write to the card' 'You cannot approve, merge, push, or write to the card or tracker.'
rule_row reviewer 'does not edit the change' 'Do not edit the change under review.'
rule_row reviewer 'explicit foreground commands' 'Run commands foreground and wait for them.'
rule_row reviewer 'scratch ${VAR:?} guard' 'guard every path built from a scratch variable'
rule_row reviewer 'scratch ${VAR:?} form' '`${VAR:?}`'

# --- LOOP274 item 4: the reviewer Return section matches review-contract.md ---
# Verdict: is the line right after the header, not among the closing lines.
if grep -q 'The line right after it is `Verdict:`' "$dl/docs/reviewer-preamble.md" && ! grep -q 'closing lines: `Verdict:`' "$dl/docs/reviewer-preamble.md"; then report "reviewer preamble puts Verdict: right after the header" 0; else report "reviewer preamble must put Verdict: right after the header, not in the closing lines" 1; fi
sed -n '/^## review-<pass>/{n;p;q;}' "$dl/docs/review-contract.md" | grep -q '^Verdict:' && report "review-contract.md has Verdict: right after the header" 0 || report "review-contract.md has Verdict: right after the header" 1

# --- LOOP274 item 3: a failed stdin buffer write is rc 2 with empty stdout ---
# Simulated with a failing `cat` first on PATH (the harness may run as root, so a read-only
# directory would not fail); the shim writes a truncated tail, then fails, only when it reads stdin (no file operands): without the
# exit-code check the brief would print with a partial tail (an empty buffer alone would hit the empty-tail rc 2).
mkdir "${T:?}/shim"
printf '%s\n' '#!/bin/sh' '[ "$#" -eq 0 ] && { echo "truncated tail"; exit 1; }' 'exec /bin/cat "$@"' > "${T:?}/shim/cat"
chmod +x "${T:?}/shim/cat"
for role in implementer reviewer; do
    printf '%s\n' 'CARD FIX1' | PATH="${T:?}/shim:$PATH" /bin/bash "$gen" "$role" --tail-file - > "${T:?}/o4" 2>/dev/null; rc=$?
    [ "$rc" -eq 2 ] && [ ! -s "${T:?}/o4" ] && report "$role: a failed stdin buffer write is rc 2 with empty stdout" 0 || report "$role: a failed stdin buffer write must be rc 2 with empty stdout (rc $rc)" 1
done
# the shim itself is inert for a healthy run (so the row above fails because of the write, not the shim)
printf '%s\n' 'CARD FIX1' | PATH="${T:?}/shim:$PATH" /bin/bash "$gen" implementer --tail-file "${T:?}/tail-a" > "${T:?}/o5" 2>/dev/null; rc=$?
[ "$rc" -eq 0 ] && report "failing-cat shim leaves a file tail working" 0 || report "failing-cat shim leaves a file tail working (rc $rc)" 1

# stdin tail, and usage errors
printf '%s\n' 'CARD FIX1' | /bin/bash "$gen" implementer --tail-file - > "${T:?}/stdin" 2>/dev/null
tail -n 1 "${T:?}/stdin" | grep -qx 'CARD FIX1' && report "spawn-brief.sh reads the tail from stdin with '-'" 0 || report "spawn-brief.sh stdin tail" 1
/bin/bash "$gen" bogus --tail-file "${T:?}/tail-a" >/dev/null 2>&1; [ $? -eq 2 ] && report "unknown role is rc 2" 0 || report "unknown role is rc 2" 1
/bin/bash "$gen" implementer >/dev/null 2>&1; [ $? -eq 2 ] && report "missing --tail-file is rc 2" 0 || report "missing --tail-file is rc 2" 1
/bin/bash "$gen" implementer --tail-file "${T:?}/nope" >/dev/null 2>&1; [ $? -eq 2 ] && report "unreadable tail is rc 2" 0 || report "unreadable tail is rc 2" 1
# a tail that is not a readable non-empty file: rc 2 and nothing printed (no half-printed brief)
mkdir "${T:?}/adir"; : > "${T:?}/empty"
for role in implementer reviewer; do
    /bin/bash "$gen" "$role" --tail-file "${T:?}/adir" > "${T:?}/o1" 2>/dev/null; rc=$?
    [ "$rc" -eq 2 ] && [ ! -s "${T:?}/o1" ] && report "$role: directory tail is rc 2 with empty stdout" 0 || report "$role: directory tail must be rc 2 with empty stdout (rc $rc)" 1
    /bin/bash "$gen" "$role" --tail-file "${T:?}/empty" > "${T:?}/o2" 2>/dev/null; rc=$?
    [ "$rc" -eq 2 ] && [ ! -s "${T:?}/o2" ] && report "$role: empty tail file is rc 2 with empty stdout" 0 || report "$role: empty tail file must be rc 2 with empty stdout (rc $rc)" 1
    /bin/bash "$gen" "$role" --tail-file - < /dev/null > "${T:?}/o3" 2>/dev/null; rc=$?
    [ "$rc" -eq 2 ] && [ ! -s "${T:?}/o3" ] && report "$role: empty stdin tail is rc 2 with empty stdout" 0 || report "$role: empty stdin tail must be rc 2 with empty stdout (rc $rc)" 1
done

# the implementer preamble tells the agent to cut the tail's extras
tr '\n' ' ' < "$dl/docs/implementer-preamble.md" | tr -s ' ' | grep -q 'anything only the tail asks for' && report "implementer preamble: build nothing only the tail asks for" 0 || report "implementer preamble must say not to build anything only the tail asks for" 1

# the docs that build briefs document the order and point at the preambles
for f in docs/orchestrate/parallel-lanes.md docs/orchestrate/implementer-brief.md; do
    grep -q 'implementer-preamble.md' "$dl/$f" && report "$f names implementer-preamble.md" 0 || report "$f must name implementer-preamble.md" 1
done
for f in commands/review.md docs/orchestrate/review.md; do
    grep -q 'reviewer-preamble.md' "$dl/$f" && report "$f names reviewer-preamble.md" 0 || report "$f must name reviewer-preamble.md" 1
done
for f in docs/orchestrate/parallel-lanes.md docs/orchestrate/implementer-brief.md commands/review.md docs/orchestrate/review.md; do
    grep -q 'spawn-brief.sh' "$dl/$f" && report "$f names spawn-brief.sh" 0 || report "$f must name spawn-brief.sh" 1
done
# parallel-lanes no longer opens the brief with the git log paste
if grep -n 'git log -5' "$dl/docs/orchestrate/parallel-lanes.md" | grep -qi 'open with\|opens with'; then report "parallel-lanes: git log -5 must not be in the opening position" 1; else report "parallel-lanes: git log -5 is not in the opening position" 0; fi

[ "$fail" -eq 0 ] && echo "check-spawn-brief: all rows passed" || echo "check-spawn-brief: $fail failing row(s)" >&2
[ "$fail" -eq 0 ]
