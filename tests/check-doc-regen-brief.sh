#!/bin/bash
# tests/check-doc-regen-brief.sh -- selftest for
# plugins/maxine-agents/scripts/doc-regen-brief.sh + doc-staleness.sh's `info`
# plumbing (AI-team D2).
#
#   - info: "<doc_sha>TAB<behind>TAB<watches>" for a watched doc; rc 1
#     for a directive-less non-README doc.
#   - brief: carries the front matter (epic doc-hygiene, model haiku),
#     the drift commits, the heading skeleton, the doc-lint gate
#     acceptance line, and the sha-suffixed card id.
#   - --file-card (files backend): files the card once; a second call is
#     an idempotent skip; refreshing the doc (new sha) mints a NEW id.
#   - exempt doc -> rc 1, nothing filed.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
brief="$plugin_root/scripts/doc-regen-brief.sh"
stale="$plugin_root/scripts/doc-staleness.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-doc-regen-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2])" 1 ;;
    esac
}

# =============================================================================
# Fixture: files-backend repo with origin (file-card needs main), a
# watched doc, drift on the watched path.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Regen Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/docs" "$work/scripts" \
         "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
cat > "$work/docs/api.md" <<'EOF'
# API guide

<!-- devloop:watches scripts/ -->

## Overview

Documents the scripts.

## Details

Old details.
EOF
printf '# floater\n\nno directive\n' > "$work/docs/floating.md"
printf 'x\n' > "$work/scripts/a.sh"
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

i=0
while [ "$i" -lt 3 ]; do
    echo "c$i" >> "$work/scripts/churn.txt"
    git -C "$work" add scripts/churn.txt
    git -C "$work" commit -q -m "drift commit $i"
    i=$((i + 1))
done
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

# =============================================================================
# 1. info plumbing.
# =============================================================================
out=$(cd "$work" && "$stale" info docs/api.md); rc=$?
check_rc "info exits 0 for a watched doc" 0 "$rc"
behind=$(printf '%s' "$out" | cut -f2)
check_contains "info reports 3 commits behind" "3" "$behind"
check_contains "info reports the watches" "scripts/" "$out"
(cd "$work" && "$stale" info docs/floating.md) >/dev/null 2>&1; rc=$?
check_rc "info rc1 for a directive-less non-README doc" 1 "$rc"

# =============================================================================
# 2. The brief.
# =============================================================================
out=$(cd "$work" && "$brief" docs/api.md); rc=$?
check_rc "brief exits 0" 0 "$rc"
check_contains "brief front matter routes to haiku" "model: haiku" "$out"
check_contains "brief epic is doc-hygiene" "epic: doc-hygiene" "$out"
check_contains "brief names the drift commits" "drift commit 2" "$out"
check_contains "brief carries the heading skeleton" "## Details" "$out"
check_contains "brief demands gate-mode doc-lint" "MAXINE_AGENTS_DOCS_LINT=gate" "$out"
doc_sha8=$(git -C "$work" log -1 --format=%H origin/main -- docs/api.md | cut -c1-8)
check_contains "card id is sha-suffixed (idempotency epoch)" "DOCS-regen-docs-api-${doc_sha8}" "$out"

# =============================================================================
# 3. --file-card: file once, skip second, new sha -> new id.
# =============================================================================
out=$(cd "$work" && "$brief" docs/api.md --file-card 2>&1); rc=$?
check_rc "--file-card exits 0" 0 "$rc"
filed=$(ls "$work"/kanban/backlog/DOCS-regen-docs-api-* 2>/dev/null | head -1)
[ -n "$filed" ] && report "card landed in kanban/backlog" 0 \
    || report "expected a DOCS-regen card in backlog (out: $out)" 1

out2=$(cd "$work" && "$brief" docs/api.md --file-card 2>&1); rc=$?
check_rc "second --file-card exits 0" 0 "$rc"
check_contains "second --file-card is an idempotent skip" "already filed -- skipping" "$out2"
count=$(find "$work/kanban/backlog" -maxdepth 1 -name 'DOCS-regen-docs-api-*' 2>/dev/null | grep -c .)
[ "$count" = "1" ] && report "still exactly one card for this epoch" 0 \
    || report "expected 1 card, got $count" 1

printf '\nrefreshed.\n' >> "$work/docs/api.md"
git -C "$work" add docs/api.md && git -C "$work" commit -q -m "docs: refresh api.md"
echo "more" >> "$work/scripts/churn.txt"
git -C "$work" add scripts/churn.txt && git -C "$work" commit -q -m "post-refresh drift"
git -C "$work" push -q origin HEAD:main && git -C "$work" fetch -q origin main
out3=$(cd "$work" && "$brief" docs/api.md --file-card 2>&1); rc=$?
check_rc "post-refresh --file-card exits 0" 0 "$rc"
count=$(find "$work/kanban/backlog" -maxdepth 1 -name 'DOCS-regen-docs-api-*' 2>/dev/null | grep -c .)
[ "$count" = "2" ] && report "a new staleness epoch mints a NEW card id" 0 \
    || report "expected 2 cards after refresh (got $count; out: $out3)" 1

# =============================================================================
# 4. Exempt doc.
# =============================================================================
(cd "$work" && "$brief" docs/floating.md) >/dev/null 2>&1; rc=$?
check_rc "an unwatched doc rc1, nothing to brief" 1 "$rc"

# =============================================================================
# 4. LOOP200: a local branch named "origin/main" must not stand in for the remote one. A commit that
#    exists only on the remote touches the watched path; a decoy parked at the doc's own sha would make a
#    short-name "doc_sha..origin/main" range empty and fall back to local HEAD, which lacks that commit.
# =============================================================================
rclone="$tmp/remote-only-clone"
git clone -q "$origin" "$rclone" 2>/dev/null
git -C "$rclone" config user.email t@example.com
git -C "$rclone" config user.name "Remote Only"
echo "ro" >> "$rclone/scripts/churn.txt"
git -C "$rclone" add scripts/churn.txt
git -C "$rclone" commit -q -m "remote-only drift commit"
git -C "$rclone" push -q origin HEAD:main
git -C "$work" fetch -q origin main
git -C "$work" update-ref refs/heads/origin/main "$(git -C "$work" log -1 --format=%H refs/remotes/origin/main -- docs/api.md)"
out=$(cd "$work" && "$brief" docs/api.md); rc=$?
check_contains "a local origin/main branch does not hide a remote-only drift commit" "remote-only drift commit" "$out"
git -C "$work" update-ref -d refs/heads/origin/main

# =============================================================================
# 5. A repo whose default branch is master (origin HEAD set): the drift is named against origin's master.
# =============================================================================
morigin="$tmp/morigin.git"; mwork="$tmp/mwork"; mother="$tmp/mother"
git init -q --bare -b master "$morigin"
git init -q -b master "$mwork"
mkdir -p "$mwork/.claude" "$mwork/docs" "$mwork/scripts"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$mwork/.claude/maxine-agents.json"
printf '# API guide\n\n<!-- devloop:watches scripts/ -->\n\n## Overview\n' > "$mwork/docs/api.md"
printf 'x\n' > "$mwork/scripts/a.sh"
git -C "$mwork" add -A
git -C "$mwork" commit -q -m init
git -C "$mwork" remote add origin "$morigin"
git -C "$mwork" push -q origin master
git -C "$mwork" remote set-head origin master >/dev/null
git clone -q "$morigin" "$mother" 2>/dev/null
echo "mo" >> "$mother/scripts/churn.txt"
git -C "$mother" add scripts/churn.txt
git -C "$mother" commit -q -m "master-only drift commit"
git -C "$mother" push -q origin master
out=$(cd "$mwork" && "$brief" docs/api.md); rc=$?
check_contains "master repo: the brief names the drift on origin's master" "master-only drift commit" "$out"
check_contains "master repo: the constraint names origin/master" "current origin/master" "$out"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-doc-regen-brief: ok (all checks passed)"
    exit 0
fi
echo "check-doc-regen-brief: $fail check(s) failed" >&2
exit 1
