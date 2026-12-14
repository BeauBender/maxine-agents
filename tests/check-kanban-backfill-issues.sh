#!/bin/bash
# tests/check-kanban-backfill-issues.sh -- selftest for
# plugins/maxine-agents/scripts/kanban-backfill-issues.sh (LOOP4): the idempotent
# GitHub Issues backfill/reconcile tool.
#
# A scratch git repo seeded with one fixture card per state dir (backlog,
# staged, in-progress, review, done) plus a no-id card, no remote needed --
# the backfill script only reads local kanban/ files and (in --apply mode)
# talks to gh. Asserts:
#   1. dry-run (default) makes ZERO gh invocations (hermetic canary stub)
#      and prints the correct per-card plan, including kanban/staged/ being
#      enumerated (the LOOP4 deviation from the upstream repository's original, which
#      skipped it) and done => would-close.
#   2. --limit N processes only N cards total, robust to filesystem glob
#      enumeration order.
#   3. --apply (make_fake_gh) drives the expected create/close sequence, and
#      re-running --apply is idempotent (create -> update; done stays
#      "closed").
#   4. --drift-only --since <sha> scopes the reconcile to only the
#      kanban/*.md files that changed since <sha> -- an unchanged card is
#      left completely untouched, and requires --since or it refuses.
#   5. Re-running --drift-only against the SAME --since skips a file already
#      reconciled at its current content hash (_kanban_drift_is_reconciled),
#      without re-touching gh for it.
#   6. A card with no resolvable id is skipped + counted + warned, never
#      silently dropped.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only (not `-e`).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
backfill="$plugin_root/scripts/kanban-backfill-issues.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-kanban-backfill-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$backfill" ] || report "kanban-backfill-issues.sh is executable" 1

work="$tmp/work"
mkdir -p "$work"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Devloop Test"
git -C "$work" config commit.gpgsign false
mkdir -p "$work/.claude"; printf '{}' > "$work/.claude/maxine-agents.json"

mkcard() { # mkcard <state-dir> <filename> <id>
    d="$1"; fn="$2"; id="$3"
    mkdir -p "$work/kanban/$d"
    {
        echo '---'
        echo "id: $id"
        echo "epic: test"
        echo 'depends_on: []'
        echo 'gate: ""'
        echo 'requires: []'
        echo '---'
        echo "# $id -- fixture card"
        echo
        echo "Body for $id."
    } > "$work/kanban/$d/$fn"
}

mkcard backlog     T-BACKLOG1.md T-BACKLOG1
mkcard staged      T-STAGED1.md  T-STAGED1
mkcard in-progress T-INPROG1.md  T-INPROG1
mkcard review      T-REVIEW1.md  T-REVIEW1
mkcard "done"      T-DONE1.md    T-DONE1
# Leading "-" is deliberate: front-matter-less, and the filename-fallback
# id (${name%%-*}) resolves to EMPTY when the name itself starts with "-"
# (the first "-" is at position 0, so everything is stripped) -- this is
# the no-resolvable-id skip path.
echo "No front matter at all -- just prose." > "$work/kanban/backlog/-noid.md"

git -C "$work" add -- kanban
git -C "$work" commit -qm fixtures >/dev/null
base_sha=$(git -C "$work" rev-parse HEAD)

echo "check-kanban-backfill-issues:"

# ===========================================================================
# 1. dry-run (default): ZERO gh calls, correct plan
# ===========================================================================
canary_dir="$tmp/bin-canary"
mkdir -p "$canary_dir"
cat > "$canary_dir/gh" <<'STUB'
#!/bin/bash
echo "CANARY: gh invoked during dry-run: $*" >&2
exit 64
STUB
chmod +x "$canary_dir/gh"

dry_out=$(cd "$work" && PATH="$canary_dir:$PATH" "$backfill" 2>"$tmp/dryrun.err")
dry_rc=$?
report "dry-run (default, no flags) exits 0" "$([ "$dry_rc" -eq 0 ] && echo 0 || echo 1)"
if grep -q CANARY "$tmp/dryrun.err" 2>/dev/null; then
    report "dry-run: zero gh invocations (hermetic canary)" 1
else
    report "dry-run: zero gh invocations (hermetic canary)" 0
fi
printf '%s\n' "$dry_out" | grep -qx "T-BACKLOG1: would-create (backlog)" \
    && report "dry-run: backlog card -> would-create" 0 || report "dry-run: backlog card -> would-create" 1
printf '%s\n' "$dry_out" | grep -qx "T-STAGED1: would-create (staged)" \
    && report "dry-run: staged card enumerated (LOOP4: staged included, unlike the upstream original)" 0 \
    || report "dry-run: staged card enumerated (LOOP4: staged included, unlike the upstream original)" 1
printf '%s\n' "$dry_out" | grep -qx "T-DONE1: would-close (done)" \
    && report "dry-run: done card -> would-close" 0 || report "dry-run: done card -> would-close" 1
grep -q "no resolvable id" "$tmp/dryrun.err" \
    && report "dry-run: no-id card warned on stderr" 0 || report "dry-run: no-id card warned on stderr" 1
printf '%s\n' "$dry_out" | grep -qx "backfill: 5 ok, 0 failed, 1 skipped" \
    && report "dry-run: summary line (5 ok, 1 skipped)" 0 \
    || report "dry-run: summary line (5 ok, 1 skipped) -- got: $(printf '%s\n' "$dry_out" | tail -1)" 1

# ===========================================================================
# 2. --limit N (robust to filesystem glob enumeration order)
# ===========================================================================
limit_out=$(cd "$work" && PATH="$canary_dir:$PATH" "$backfill" --limit 1 2>"$tmp/limit.err")
would_count=$(printf '%s\n' "$limit_out" | grep -c "would-")
skip_count=$(grep -c "no resolvable id" "$tmp/limit.err" 2>/dev/null)
skip_count=${skip_count:-0}
total=$((would_count + skip_count))
report "--limit 1 processes exactly 1 card" "$([ "$total" -eq 1 ] && echo 0 || echo 1)"

# ===========================================================================
# 3. --apply via make_fake_gh; re-run is idempotent
# ===========================================================================
gh_bin="$tmp/gh-bin"
gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
export FAKE_GH_STATE_DIR="$gh_state"
export KANBAN_ISSUES_REPO="fake/repo"

apply_out=$(cd "$work" && PATH="$gh_bin:$PATH" "$backfill" --apply --sleep 0 2>"$tmp/apply.err")
apply_rc=$?
report "--apply exits 0" "$([ "$apply_rc" -eq 0 ] && echo 0 || echo 1)"
printf '%s\n' "$apply_out" | grep -qx "T-BACKLOG1: created (backlog)" \
    && report "--apply: backlog card created via gh" 0 || report "--apply: backlog card created via gh (got: $apply_out)" 1
printf '%s\n' "$apply_out" | grep -qx "T-DONE1: closed (done)" \
    && report "--apply: done card closed via gh" 0 || report "--apply: done card closed via gh" 1

closed_state=""
for f in "$gh_state"/issues/*.json; do
    [ -e "$f" ] || continue
    if grep -q '"id:T-DONE1"' "$f" 2>/dev/null; then
        closed_state=$(jq -r '.state' "$f" 2>/dev/null)
    fi
done
case "$closed_state" in
    *closed*) report "--apply: T-DONE1's mirror Issue is actually closed" 0 ;;
    *) report "--apply: T-DONE1's mirror Issue is actually closed (got: $closed_state)" 1 ;;
esac

apply_out2=$(cd "$work" && PATH="$gh_bin:$PATH" "$backfill" --apply --sleep 0 2>/dev/null)
printf '%s\n' "$apply_out2" | grep -qx "T-BACKLOG1: updated (backlog)" \
    && report "--apply re-run: idempotent (create -> update)" 0 \
    || report "--apply re-run: idempotent (create -> update) -- got: $apply_out2" 1

# ===========================================================================
# 4. --drift-only --since <sha>
# ===========================================================================
printf '\n' >> "$work/kanban/backlog/T-BACKLOG1.md"
printf '\nextra line\n' >> "$work/kanban/review/T-REVIEW1.md"
git -C "$work" add -- kanban
git -C "$work" commit -qm "drift: edit two cards" >/dev/null

drift_out=$(cd "$work" && PATH="$gh_bin:$PATH" "$backfill" --apply --drift-only --since "$base_sha" --sleep 0 2>"$tmp/drift.err")
drift_rc=$?
report "--drift-only --apply exits 0" "$([ "$drift_rc" -eq 0 ] && echo 0 || echo 1)"
printf '%s\n' "$drift_out" | grep -qx "T-BACKLOG1: updated (backlog)" \
    && report "--drift-only: touches the drifted backlog card" 0 || report "--drift-only: touches the drifted backlog card" 1
printf '%s\n' "$drift_out" | grep -qx "T-REVIEW1: updated (review)" \
    && report "--drift-only: touches the drifted review card" 0 || report "--drift-only: touches the drifted review card" 1
if printf '%s\n' "$drift_out" | grep -q "T-INPROG1"; then
    report "--drift-only: leaves an unchanged card (T-INPROG1) untouched" 1
else
    report "--drift-only: leaves an unchanged card (T-INPROG1) untouched" 0
fi

(cd "$work" && "$backfill" --drift-only --apply >/dev/null 2>"$tmp/nosince.err")
rc=$?
report "--drift-only without --since refuses" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
grep -q -- "--since" "$tmp/nosince.err" \
    && report "--drift-only without --since: error names the missing flag" 0 \
    || report "--drift-only without --since: error names the missing flag" 1

# ===========================================================================
# 5. Re-running --drift-only against the SAME --since skips already-
#    reconciled unchanged files (_kanban_drift_is_reconciled).
# ===========================================================================
drift_out2=$(cd "$work" && PATH="$gh_bin:$PATH" "$backfill" --apply --drift-only --since "$base_sha" --sleep 0 2>/dev/null)
printf '%s\n' "$drift_out2" | grep -q "already reconciled" \
    && report "--drift-only re-run: skips already-reconciled files" 0 \
    || report "--drift-only re-run: skips already-reconciled files (got: $drift_out2)" 1
if printf '%s\n' "$drift_out2" | grep -q "^T-BACKLOG1: updated"; then
    report "--drift-only re-run: does not re-upsert an already-reconciled card" 1
else
    report "--drift-only re-run: does not re-upsert an already-reconciled card" 0
fi

if [ "$fail" -eq 0 ]; then
    echo "check-kanban-backfill-issues: ok"
    exit 0
fi
echo "check-kanban-backfill-issues: $fail check(s) FAILED" >&2
exit 1
