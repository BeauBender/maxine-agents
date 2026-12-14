#!/bin/bash
# tests/check-xrepo-telemetry.sh -- selftest for plugins/maxine-agents/scripts/
# xrepo-telemetry.sh (LOOP14): fixture repos.list + 2 fixture repos' JSONL
# telemetry -> per-repo intervention counts, the XREPO cross-repo
# recurrence flag on a shared class, the absent-registry notice, and the
# ALWAYS-EXIT-0 (report, never a gate) contract -- both the jq fast path
# and the no-jq grep/sed fallback (via the SAME `_build_no_jq_shim` PATH
# trick tests/check-config-resolver.sh already established: symlink every
# real executable on PATH except `jq` into a scratch dir, so the fallback
# pass still has git/awk/sed/coreutils, only jq is truly absent).
#
# Hermetic: every JSONL fixture lives under a throwaway scratch dir; the
# real ~/.claude/maxine-agents/repos.list and any real repo's .claude/*.jsonl
# are never read (MAXINE_AGENTS_REPOS_LIST override throughout).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e` -- `set -u` still
# catches unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
xrepo="$plugin_root/scripts/xrepo-telemetry.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

[ -x "$xrepo" ] || { echo "check-xrepo-telemetry: FAIL -- $xrepo missing or not executable" >&2; exit 1; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-xrepo-telemetry-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# _build_no_jq_shim <target-dir> -- symlink every executable found on the
# CURRENT $PATH into <target-dir>, except any literally named `jq`. Ported
# verbatim from tests/check-config-resolver.sh (same contract: a faithful,
# jq-free copy of the real PATH, not an artificially bare environment).
_build_no_jq_shim() {
    local dir="$1" d f name oldifs
    mkdir -p "$dir"
    oldifs="$IFS"
    IFS=':'
    for d in $PATH; do
        IFS="$oldifs"
        [ -n "$d" ] || continue
        [ -d "$d" ] || continue
        for f in "$d"/*; do
            [ -e "$f" ] || continue
            [ -x "$f" ] || continue
            [ -d "$f" ] && continue
            name=$(basename "$f")
            [ "$name" = "jq" ] && continue
            [ -e "$dir/$name" ] && continue
            ln -s "$f" "$dir/$name" 2>/dev/null
        done
        IFS=':'
    done
    IFS="$oldifs"
}

# ── fixture repos ────────────────────────────────────────────────────────
repo_a="$tmp/repo-a"
repo_b="$tmp/repo-b"
mkdir -p "$repo_a/.claude" "$repo_b/.claude"

cat > "$repo_a/.claude/.interventions.jsonl" <<'EOF'
{"ts":"2026-07-01T00:00:00Z","kind":"owner-correction","summary":"gate flake on stall detection during xcodebuild build for testing","carded":true,"card":"FIX1"}
{"ts":"2026-07-02T00:00:00Z","kind":"post-block-workaround","summary":"worktree guard blocked a stray edit on main branch checkout","carded":false,"card":""}
{"ts":"2026-07-03T00:00:00Z","kind":"manual-surgery","summary":"hand-forged a tests-green marker after a hook block","carded":true,"card":"FIX2"}
EOF
cat > "$repo_a/.claude/.escalations.jsonl" <<'EOF'
{"ts":"2026-07-01T00:00:00Z","card":"FIX9","model":"sonnet","wip_branch":"wip/fix9","reason":"thrash"}
EOF
cat > "$repo_a/.claude/.loop-telemetry.jsonl" <<'EOF'
{"ts":"2026-07-01T00:00:00Z","event":"test_run","suite":"unit","duration_s":40,"outcome":"ok","sha":"aaa1111"}
{"ts":"2026-07-01T01:00:00Z","event":"test_run","suite":"unit","duration_s":41,"outcome":"ok","sha":"bbb2222"}
{"ts":"2026-07-01T02:00:00Z","event":"wait_on_user","kind":"question","reason":""}
EOF

cat > "$repo_b/.claude/.interventions.jsonl" <<'EOF'
{"ts":"2026-07-04T00:00:00Z","kind":"owner-correction","summary":"gate flake on stall detection during xcodebuild build for testing again","carded":true,"card":"LOOP4"}
EOF
cat > "$repo_b/.claude/.loop-telemetry.jsonl" <<'EOF'
{"ts":"2026-07-04T00:00:00Z","event":"test_run","suite":"unit","duration_s":10,"outcome":"ok","sha":"ccc3333"}
EOF
# repo-b has NO .escalations.jsonl at all -- missing file = zero counts,
# not an error (asserted below).

repos_list="$tmp/repos.list"
printf '%s\n%s\n' "$repo_a" "$repo_b" > "$repos_list"

# =============================================================================
# T1 (jq fast path) -- per-repo counts, carded-rate, XREPO flag, escalation
# rate, always exit 0.
# =============================================================================
out=$(MAXINE_AGENTS_REPOS_LIST="$repos_list" "$xrepo" 2>&1); rc=$?
report "T1: exits 0" "$rc"

case "$out" in
    *"repo-a: owner-correction=1 post-block-workaround=1 manual-surgery=1 other=0 total=3 carded-rate=66% (2/3)"*)
        report "T1: repo-a per-kind counts + carded-rate" 0 ;;
    *) report "T1: repo-a per-kind counts + carded-rate -- got: $out" 1 ;;
esac
case "$out" in
    *"repo-b: owner-correction=1 post-block-workaround=0 manual-surgery=0 other=0 total=1 carded-rate=100% (1/1)"*)
        report "T1: repo-b per-kind counts + carded-rate" 0 ;;
    *) report "T1: repo-b per-kind counts + carded-rate -- got: $out" 1 ;;
esac
case "$out" in
    *XREPO*"gate flake on stall detection during xcodebuild build"*|*"gate flake on stall detection during xcodebuild build"*XREPO*)
        report "T1: the shared intervention class is flagged XREPO" 0 ;;
    *) report "T1: the shared intervention class is flagged XREPO -- got: $out" 1 ;;
esac
case "$out" in
    *"worktree guard blocked a stray edit on main"*)
        report "T1: a single-repo class appears in the recurrence table (not flagged)" 0 ;;
    *) report "T1: a single-repo class appears in the recurrence table (not flagged) -- got: $out" 1 ;;
esac
# the single-repo class line must NOT carry the XREPO flag
single_repo_line=$(printf '%s\n' "$out" | grep "worktree guard blocked a stray edit on main")
case "$single_repo_line" in
    *XREPO*) report "T1: single-repo class is NOT flagged XREPO" 1 ;;
    *) report "T1: single-repo class is NOT flagged XREPO" 0 ;;
esac
case "$out" in
    *"repo-a: 1 escalation(s) / 2 test_run event(s) = 50%"*) report "T1: repo-a escalation rate (1/2 test_run events)" 0 ;;
    *) report "T1: repo-a escalation rate (1/2 test_run events) -- got: $out" 1 ;;
esac
case "$out" in
    *"repo-b: 0 escalation(s) / 1 test_run event(s) = 0%"*) report "T1: repo-b escalation rate (missing .escalations.jsonl == 0, not an error)" 0 ;;
    *) report "T1: repo-b escalation rate (missing .escalations.jsonl == 0, not an error) -- got: $out" 1 ;;
esac

# =============================================================================
# T2 -- --since filters out everything (future cutoff)
# =============================================================================
out2=$(MAXINE_AGENTS_REPOS_LIST="$repos_list" "$xrepo" --since 2099-01-01T00:00:00Z 2>&1); rc2=$?
report "T2: --since (future cutoff) still exits 0" "$rc2"
case "$out2" in
    *"total=0"*) report "T2: --since future cutoff filters interventions to zero" 0 ;;
    *) report "T2: --since future cutoff filters interventions to zero -- got: $out2" 1 ;;
esac

# =============================================================================
# T3 -- missing registry: one-line notice, exit 0 (never a gate)
# =============================================================================
out3=$(MAXINE_AGENTS_REPOS_LIST="$tmp/does-not-exist.list" "$xrepo" 2>&1); rc3=$?
report "T3: missing registry exits 0" "$rc3"
case "$out3" in
    *"no registry"*) report "T3: missing registry prints a one-line notice" 0 ;;
    *) report "T3: missing registry prints a one-line notice -- got: $out3" 1 ;;
esac

# =============================================================================
# T4 -- a registered root that no longer exists on disk: skipped with a
# notice, exit 0, doesn't abort the rest of the report.
# =============================================================================
ghost_list="$tmp/ghost.list"
printf '%s\n%s\n' "$tmp/does-not-exist-repo" "$repo_a" > "$ghost_list"
out4=$(MAXINE_AGENTS_REPOS_LIST="$ghost_list" "$xrepo" 2>&1); rc4=$?
report "T4: a stale (nonexistent) registered root still exits 0" "$rc4"
case "$out4" in
    *SKIPPED*) report "T4: stale root reported SKIPPED, not fatal" 0 ;;
    *) report "T4: stale root reported SKIPPED, not fatal -- got: $out4" 1 ;;
esac
case "$out4" in
    *"repo-a: owner-correction=1"*) report "T4: the OTHER (real) registered repo still reports" 0 ;;
    *) report "T4: the OTHER (real) registered repo still reports -- got: $out4" 1 ;;
esac

# =============================================================================
# T5 -- no-jq fallback path: same key assertions, PATH shimmed jq-free.
# =============================================================================
no_jq_bin="$tmp/no-jq-bin"
_build_no_jq_shim "$no_jq_bin"
if [ -e "$no_jq_bin/jq" ]; then
    report "T5 setup: shim genuinely excludes jq" 1
else
    report "T5 setup: shim genuinely excludes jq" 0
fi

out5=$(PATH="$no_jq_bin" MAXINE_AGENTS_REPOS_LIST="$repos_list" /bin/bash "$xrepo" 2>&1); rc5=$?
report "T5: no-jq fallback path exits 0" "$rc5"
case "$out5" in
    *"repo-a: owner-correction=1 post-block-workaround=1 manual-surgery=1 other=0 total=3 carded-rate=66% (2/3)"*)
        report "T5: no-jq fallback -- repo-a per-kind counts + carded-rate match the jq path" 0 ;;
    *) report "T5: no-jq fallback -- repo-a per-kind counts + carded-rate match the jq path -- got: $out5" 1 ;;
esac
case "$out5" in
    *"gate flake on stall detection during xcodebuild build"*)
        report "T5: no-jq fallback still normalizes + groups the shared class" 0 ;;
    *) report "T5: no-jq fallback still normalizes + groups the shared class -- got: $out5" 1 ;;
esac

# =============================================================================
# T6 -- mktemp failure (LOOP219): still a report, never a gate -> exit 0 with a
# notice on stderr, and no fallback to a predictable temp name.
# =============================================================================
out6=$(TMPDIR=/nonexistent/x MAXINE_AGENTS_REPOS_LIST="$repos_list" "$xrepo" 2>&1 >/dev/null); rc6=$?
report "T6: mktemp failure still exits 0 (never a gate)" "$rc6"
case "$out6" in
    *"cannot create a private temp file"*) report "T6: mktemp failure prints the notice on stderr" 0 ;;
    *) report "T6: mktemp failure prints the notice on stderr -- got: $out6" 1 ;;
esac

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-xrepo-telemetry: ok (all checks passed)"
    exit 0
fi
echo "check-xrepo-telemetry: $fail check(s) FAILED" >&2
exit 1
