#!/bin/bash
# tests/check-doc-staleness.sh -- selftest for
# plugins/maxine-agents/scripts/doc-staleness.sh (AI-team D1): the
# deterministic commit-count staleness detector.
#
#   - explicit <!-- devloop:watches ... --> directive: doc goes stale at
#     >= threshold commits touching the watched paths AFTER the doc's own
#     last commit; below threshold = silent; touching the DOC resets.
#   - implicit: a directive-less README watches its own directory.
#   - directive-less docs/plans/* are exempt (historical records).
#   - a directive-less non-README non-plan doc is never checked.
#   - --quiet prints only the summary line, and only when N > 0.
#   - always exit 0.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
stale="$plugin_root/scripts/doc-staleness.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-doc-staleness-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# =============================================================================
# Fixture: repo with a watched doc, a README, a plan doc, scripts/ churn.
# No origin remote -- the script degrades to local main/HEAD, which is
# exactly the hermetic path we want.
# =============================================================================
work="$tmp/work"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Stale Test"
mkdir -p "$work/.claude" "$work/docs" "$work/scripts" "$work/tools"
printf '{"enabled":true}' > "$work/.claude/maxine-agents.json"
cat > "$work/docs/watched.md" <<'EOF'
# Watched

<!-- devloop:watches scripts/ -->

Documents the scripts.
EOF
printf 'index of tools\n' > "$work/tools/README.md"
printf 'a tool\n' > "$work/tools/one.sh"
mkdir -p "$work/docs/plans"
printf '# Old plan\n\nhistorical\n' > "$work/docs/plans/old-plan.md"
printf '# Floating\n\nno watches, not a README\n' > "$work/docs/floating.md"
printf 'x\n' > "$work/scripts/a.sh"
git -C "$work" add -A
git -C "$work" commit -q -m init

churn() { # churn <dir> <n>
    local i=0
    while [ "$i" -lt "$2" ]; do
        echo "c$RANDOM" >> "$work/$1/churn.txt"
        git -C "$work" add "$1/churn.txt"
        git -C "$work" commit -q -m "churn $1 $i"
        i=$((i + 1))
    done
}

run_stale() { (cd "$work" && "$stale" check "$@" 2>/dev/null); }

# =============================================================================
# 1. Below threshold: silent.
# =============================================================================
churn scripts 2
out=$(run_stale --threshold 3)
[ -z "$out" ] && report "2 of 3 watched commits: silent" 0 \
    || report "expected silence below threshold (got: $out)" 1

# =============================================================================
# 2. At threshold: the watched doc is stale; unrelated churn is not counted.
# =============================================================================
churn scripts 1
out=$(run_stale --threshold 3)
check_contains "3 watched commits: watched.md is stale" "stale: docs/watched.md -- 3 commits behind" "$out"
check_not_contains "the floating (directive-less) doc is never checked" "floating.md" "$out"
check_not_contains "the directive-less plan doc is exempt" "old-plan.md" "$out"

churn tools 5
out=$(run_stale --threshold 3)
check_contains "tools churn makes the tools README stale (implicit self-dir watch)" "stale: tools/README.md" "$out"
still=$(printf '%s' "$out" | grep -c 'stale: docs/watched.md')
[ "$still" = "1" ] && report "watched.md count unchanged by tools churn (paths scoped)" 0 \
    || report "watched.md should still be 3 behind" 1
check_contains "watched.md is exactly 3 behind (unrelated churn not counted)" "docs/watched.md -- 3 commits behind" "$out"

# =============================================================================
# 3. Touching the doc resets its clock.
# =============================================================================
printf '\nupdated.\n' >> "$work/docs/watched.md"
git -C "$work" add docs/watched.md
git -C "$work" commit -q -m "refresh watched.md"
out=$(run_stale --threshold 3)
check_not_contains "a refreshed doc is no longer stale" "docs/watched.md" "$out"

# =============================================================================
# 4. --quiet: summary only, and only when N > 0.
# =============================================================================
out=$(run_stale --threshold 3 --quiet)
check_contains "--quiet prints the count summary" "stale doc(s)" "$out"
check_not_contains "--quiet omits the per-doc lines" "stale: tools/README.md" "$out"
out=$(run_stale --threshold 999 --quiet)
[ -z "$out" ] && report "--quiet with nothing stale prints nothing" 0 \
    || report "quiet+clean must be silent (got: $out)" 1

run_stale --threshold 1 >/dev/null; rc=$?
[ "$rc" -eq 0 ] && report "always exit 0" 0 || report "must exit 0 (rc=$rc)" 1

# =============================================================================
# 5. LOOP200: a local branch named "origin/main" never stands in for the remote one. No remote here, so
#    the mainline is local main; a decoy parked at the first commit would read as "0 behind" by short name.
# =============================================================================
dwork="$tmp/decoy-work"
git init -q "$dwork"
git -C "$dwork" config user.email t@example.com
git -C "$dwork" config user.name "Stale Test"
mkdir -p "$dwork/.claude" "$dwork/docs" "$dwork/scripts"
printf '{"enabled":true}' > "$dwork/.claude/maxine-agents.json"
printf '\n<!-- devloop:watches scripts/ -->\n\nDocuments the scripts.\n' > "$dwork/docs/watched.md"
printf 'x\n' > "$dwork/scripts/a.sh"
git -C "$dwork" add -A
git -C "$dwork" commit -q -m init
git -C "$dwork" update-ref refs/heads/origin/main "$(git -C "$dwork" rev-parse HEAD)"
for i in 1 2 3; do
    echo "c$i" >> "$dwork/scripts/churn.txt"
    git -C "$dwork" add scripts/churn.txt
    git -C "$dwork" commit -q -m "churn $i"
done
out=$(cd "$dwork" && "$stale" check --threshold 3 2>/dev/null)
check_contains "a local origin/main branch does not hide the 3 watched commits" "stale: docs/watched.md -- 3 commits behind" "$out"

# =============================================================================
# 6. A repo whose default branch is master (origin HEAD set): a second clone pushes 3 watched commits, which
#    only a fetch of origin's master and a read of refs/remotes/origin/master can see.
# =============================================================================
morigin="$tmp/morigin.git"; mwork="$tmp/mwork"; mother="$tmp/mother"
git init -q --bare -b master "$morigin"
git init -q -b master "$mwork"
mkdir -p "$mwork/.claude" "$mwork/docs" "$mwork/scripts"
printf '{"enabled":true}' > "$mwork/.claude/maxine-agents.json"
printf '\n<!-- devloop:watches scripts/ -->\n\nDocuments the scripts.\n' > "$mwork/docs/watched.md"
printf 'x\n' > "$mwork/scripts/a.sh"
git -C "$mwork" add -A
git -C "$mwork" commit -q -m init
git -C "$mwork" remote add origin "$morigin"
git -C "$mwork" push -q origin master
git -C "$mwork" remote set-head origin master >/dev/null
git clone -q "$morigin" "$mother"
for i in 1 2 3; do
    echo "m$i" >> "$mother/scripts/churn.txt"
    git -C "$mother" add scripts/churn.txt
    git -C "$mother" commit -q -m "master churn $i"
done
git -C "$mother" push -q origin master
mtip=$(git -C "$mother" rev-parse HEAD)
mout=$("$stale" check --threshold 3 --repo "$mwork" 2>/dev/null)
mgot=$(git -C "$mwork" rev-parse -q --verify refs/remotes/origin/master)
[ "$mgot" = "$mtip" ] \
    && report "master repo: the check fetched origin's master (refs/remotes/origin/master moved to the pushed tip)" 0 \
    || report "master repo: refs/remotes/origin/master is $mgot, not the pushed tip $mtip" 1
check_contains "master repo: staleness reads refs/remotes/origin/master after fetching it" "stale: docs/watched.md -- 3 commits behind" "$mout"

# =============================================================================
# 7. No origin, one unreachable remote with a master branch and no HEAD: the default branch is read from
#    origin's local refs only, so the check never asks that remote and finishes at once.
# =============================================================================
uwork="$tmp/uwork"
git init -q -b master "$uwork"
mkdir -p "$uwork/.claude" "$uwork/docs"
printf '{"enabled":true}' > "$uwork/.claude/maxine-agents.json"
printf 'x\n' > "$uwork/docs/a.md"
git -C "$uwork" add -A
git -C "$uwork" commit -q -m init
git -C "$uwork" remote add upstream ssh://example.invalid/x
git -C "$uwork" update-ref refs/remotes/upstream/master HEAD
ustart=$(date +%s)
(cd "$uwork" && GIT_SSH_COMMAND='sleep 25 #' "$stale" check --quiet >/dev/null 2>&1)
uelapsed=$(( $(date +%s) - ustart ))
[ "$uelapsed" -lt 5 ] \
    && report "no origin, unreachable upstream: check --quiet finishes in under 5 s (${uelapsed}s)" 0 \
    || report "no origin, unreachable upstream: check --quiet took ${uelapsed}s (asked a remote?)" 1

# =============================================================================
# 8. origin/HEAD names a branch that does not exist: the check follows origin/main, so a second clone's 3
#    watched commits on main are fetched and counted.
# =============================================================================
dorigin="$tmp/dorigin.git"; dwork="$tmp/dwork"; dother="$tmp/dother"
git init -q --bare -b main "$dorigin"
git init -q -b main "$dwork"
mkdir -p "$dwork/.claude" "$dwork/docs" "$dwork/scripts"
printf '{"enabled":true}' > "$dwork/.claude/maxine-agents.json"
printf '\n<!-- devloop:watches scripts/ -->\n\nDocuments the scripts.\n' > "$dwork/docs/watched.md"
printf 'x\n' > "$dwork/scripts/a.sh"
git -C "$dwork" add -A
git -C "$dwork" commit -q -m init
git -C "$dwork" remote add origin "$dorigin"
git -C "$dwork" push -q origin main
git -C "$dwork" fetch -q origin
git -C "$dwork" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master
git clone -q "$dorigin" "$dother"
for i in 1 2 3; do
    echo "m$i" >> "$dother/scripts/churn.txt"
    git -C "$dother" add scripts/churn.txt
    git -C "$dother" commit -q -m "main churn $i"
done
git -C "$dother" push -q origin main
dtip=$(git -C "$dother" rev-parse HEAD)
dout=$("$stale" check --threshold 3 --repo "$dwork" 2>/dev/null)
dgot=$(git -C "$dwork" rev-parse -q --verify refs/remotes/origin/main)
[ "$dgot" = "$dtip" ] \
    && report "dangling origin/HEAD: the check fetched origin's main" 0 \
    || report "dangling origin/HEAD: refs/remotes/origin/main is $dgot, not the pushed tip $dtip" 1
check_contains "dangling origin/HEAD: staleness reads refs/remotes/origin/main after fetching it" "stale: docs/watched.md -- 3 commits behind" "$dout"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-doc-staleness: ok (all checks passed)"
    exit 0
fi
echo "check-doc-staleness: $fail check(s) failed" >&2
exit 1
