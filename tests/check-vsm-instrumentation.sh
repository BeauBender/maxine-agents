#!/bin/bash
# tests/check-vsm-instrumentation.sh -- selftest for AI-team V1's
# script-side value-stream instrumentation: the REAL claim-card.sh /
# kanban.sh / escalate-card.sh / ship-finish.sh emit the documented
# phase/mark records (docs/vsm-schema.md) as a side effect of their normal
# work, in a files-backend fixture.
#
#   - claim success        -> phase pull
#   - move in-progress     -> phase implement
#   - move review          -> phase review_start
#   - move done            -> phase done
#   - escalate-card.sh     -> mark escalated (wip_branch recorded)
#   - ship-finish.sh       -> mark merged + mark released (real script, a
#     PATH-stubbed REST-only gh answering the PR as MERGED (LOOP213), same recipe as
#     check-ship-finish.sh)
#   - vsm.enabled=false    -> the SAME flows write nothing
#   - and none of it changes any command's own exit codes/behavior.
#   - refs backend (AR-16/LOOP62): kanban.sh move --source=refs emits the
#     SAME phase events as a files-mode move (was pinned files-only).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# LOOP361: the published identity is <machine token>/agent/<id>, never host/user.
devloop_machine_token() ( . "$repo_root/plugins/maxine-agents/lib/session-id.sh"; devloop_machine_token )
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fake-gh-rest.sh"
plugin_root="$repo_root/plugins/maxine-agents"
claim="$plugin_root/scripts/claim-card.sh"
kanban_sh="$plugin_root/scripts/kanban.sh"
escalate="$plugin_root/scripts/escalate-card.sh"
ship_finish="$plugin_root/scripts/ship-finish.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-vsm-instr-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
# LOOP361: the machine token lives under HOME; keep it (and its mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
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
log_has() {
    # log_has <label> <needle-1> [needle-2 ...] -- one log line contains ALL needles.
    local label="$1"; shift
    local line ok=0 needle all
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        all=1
        for needle in "$@"; do
            case "$line" in
                *"$needle"*) ;;
                *) all=0 ;;
            esac
        done
        [ "$all" -eq 1 ] && ok=1
    done <<EOF
$(cat "$log" 2>/dev/null)
EOF
    report "$label" $((1 - ok))
}

mkcard() { # mkcard <dir> <state> <id>
    mkdir -p "$1/kanban/$2"
    {
        echo '---'
        echo "id: $3"
        echo "epic: test"
        echo "depends_on: []"
        echo 'gate: ""'
        echo "requires: []"
        echo '---'
        echo "# $3 -- fixture"
    } > "$1/kanban/$2/$3-x.md"
}

# =============================================================================
# Fixture: bare origin + work clone, files backend, vsm on, VSM_LOG to tmp.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "VSM Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
mkcard "$work" backlog FIX1
mkcard "$work" backlog FIX9
mkcard "$work" backlog FIX2
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

log="$tmp/vsm.jsonl"
export VSM_LOG="$log"

# =============================================================================
# 1. claim -> pull.
# =============================================================================
(cd "$work" && "$claim" claim FIX1) >/dev/null 2>&1; rc=$?
report "claim FIX1 still exits 0" "$rc"
log_has "claim emitted phase pull for FIX1" '"event":"phase"' '"card":"FIX1"' '"phase":"pull"' '"via":"claim-card"'
log_has "pull record carries the 3-part actor" '"card":"FIX1"' "\"actor\":\"$(devloop_machine_token)/agent/"

# =============================================================================
# 2. kanban moves -> implement / review_start / done.
# =============================================================================
(cd "$work" && KANBAN_SOURCE=files "$kanban_sh" move FIX1 in-progress) >/dev/null 2>&1; rc=$?
report "move FIX1 in-progress still exits 0" "$rc"
log_has "move in-progress emitted phase implement" '"card":"FIX1"' '"phase":"implement"' '"via":"kanban.sh"'

(cd "$work" && KANBAN_SOURCE=files "$kanban_sh" move FIX1 review) >/dev/null 2>&1
log_has "move review emitted phase review_start" '"card":"FIX1"' '"phase":"review_start"'

(cd "$work" && KANBAN_SOURCE=files "$kanban_sh" move FIX1 "done") >/dev/null 2>&1
log_has "move done emitted phase done" '"card":"FIX1"' '"phase":"done"' '"event":"phase"'

# =============================================================================
# 3. escalate-card -> mark escalated.
# =============================================================================
(cd "$work" && "$escalate" FIX9 worktree-agent-xyz "thrash after 2 rounds" 2>&1) >/dev/null; rc=$?
report "escalate-card still exits 0 and prints the card path" "$rc"
log_has "escalation emitted mark escalated with the WIP branch" \
    '"event":"mark"' '"card":"FIX9"' '"phase":"escalated"' '"wip_branch":"worktree-agent-xyz"'

# =============================================================================
# 4. ship-finish -> mark merged + mark released (real script, stub gh).
# =============================================================================
if command -v jq >/dev/null 2>&1; then   # (the REST stub gh is a test double: it uses a system jq)
bin_dir="$tmp/bin"
mkdir -p "$bin_dir"
make_fake_gh_rest "$bin_dir"
mk_rest_pr 42 "FIX9: lane" fix9 main loopbot closed x merged | jq -s . > "$tmp/pulls.json"
export FAKE_GH_PULLS="$tmp/pulls.json" MAXINE_AGENTS_PR_REPO=o/r

(cd "$work" && "$claim" claim FIX9) >/dev/null 2>&1
(cd "$work" && PATH="$bin_dir:$PATH" KANBAN_SOURCE=files "$ship_finish" 42 FIX9) >/dev/null 2>&1; rc=$?
report "ship-finish (stubbed MERGED) still exits 0" "$rc"
log_has "ship-finish emitted mark merged with the PR number" \
    '"event":"mark"' '"card":"FIX9"' '"phase":"merged"' '"pr":42'
log_has "ship-finish emitted mark released" '"card":"FIX9"' '"phase":"released"'
[ -f "$work/kanban/done/FIX9-x.md" ] && report "ship-finish still moved the card to done/" 0 \
    || report "ship-finish should have moved FIX9 to done/" 1
else
    echo "ok - ship-finish vsm marks: skipped (no system jq to back the stub gh)"
fi

# =============================================================================
# 5. vsm.enabled=false silences the SAME flows.
# =============================================================================
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"],"vsm":{"enabled":false}}' \
    > "$work/.claude/maxine-agents.json"
before_lines=$(grep -c . "$log" 2>/dev/null || echo 0)
(cd "$work" && "$claim" claim FIX2) >/dev/null 2>&1; rc=$?
report "vsm-off: claim FIX2 still exits 0" "$rc"
(cd "$work" && KANBAN_SOURCE=files "$kanban_sh" move FIX2 in-progress) >/dev/null 2>&1
after_lines=$(grep -c . "$log" 2>/dev/null || echo 0)
[ "$before_lines" = "$after_lines" ] \
    && report "vsm-off: the same flows wrote ZERO new records" 0 \
    || report "vsm-off: expected no new records (before=$before_lines after=$after_lines)" 1
case "$(cat "$log")" in
    *FIX2*) report "vsm-off: no FIX2 record anywhere" 1 ;;
    *) report "vsm-off: no FIX2 record anywhere" 0 ;;
esac

# =============================================================================
# 6. Refs backend: kanban.sh move emits the SAME phase events a files-mode
#    move does (AR-16/LOOP62 -- VSM emit on a refs move was pinned
#    files-only until now). Own bare-tracker fixture + own VSM_LOG (mirrors
#    section 1's fixture/override pattern) so this can't disturb section 5's
#    before/after line-count assertions on $log. A hand-rolled gh stub
#    (matching this file's own ship-finish idiom above) is a zero-gh
#    tripwire: no refs path may shell out to gh.
# =============================================================================
rorigin="$tmp/refs-origin.git"
rwork="$tmp/refs-work"
git init -q --bare "$rorigin"
git init -q "$rwork"
git -C "$rwork" config user.email test@example.com
git -C "$rwork" config user.name "VSM Refs Test"
git -C "$rwork" config commit.gpgsign false
git -C "$rwork" remote add origin "$rorigin"
mkdir -p "$rwork/.claude"
printf '{"enabled":true,"kanban":{"source":"refs"},"cardPrefixes":["FIX"]}' > "$rwork/.claude/maxine-agents.json"
: > "$rwork/.keep"
git -C "$rwork" add -A
git -C "$rwork" commit -q -m init
git -C "$rwork" push -q origin HEAD:main
git -C "$rwork" fetch -q origin main

rgh_bin="$tmp/gh-bin-refs"
mkdir -p "$rgh_bin"
rgh_calls="$tmp/gh-refs-calls.log"
: > "$rgh_calls"
cat > "$rgh_bin/gh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$rgh_calls"
exit 0
STUB
chmod +x "$rgh_bin/gh"

cat > "$tmp/FIX1R-src.md" <<'EOF'
---
id: FIX1R
epic: test
depends_on: []
gate: ""
requires: []
---
# FIX1R -- refs fixture
EOF
(cd "$rwork" && PATH="$rgh_bin:$PATH" "$kanban_sh" stage "$tmp/FIX1R-src.md" backlog --source=refs) >/dev/null 2>&1

rlog="$tmp/vsm-refs.jsonl"
export VSM_LOG="$rlog"
log="$rlog"   # log_has reads the global $log -- point it at this section's own file

(cd "$rwork" && PATH="$rgh_bin:$PATH" "$kanban_sh" move FIX1R in-progress --source=refs) >/dev/null 2>&1; rc=$?
report "refs move FIX1R in-progress still exits 0" "$rc"
log_has "refs move in-progress emitted phase implement (same shape as files mode)" \
    '"event":"phase"' '"card":"FIX1R"' '"phase":"implement"' '"via":"kanban.sh"'

(cd "$rwork" && PATH="$rgh_bin:$PATH" "$kanban_sh" move FIX1R review --source=refs) >/dev/null 2>&1
log_has "refs move review emitted phase review_start" '"card":"FIX1R"' '"phase":"review_start"'

(cd "$rwork" && PATH="$rgh_bin:$PATH" "$kanban_sh" move FIX1R "done" --source=refs) >/dev/null 2>&1
log_has "refs move done emitted phase done" '"card":"FIX1R"' '"phase":"done"' '"event":"phase"'

if [ -s "$rgh_calls" ]; then
    report "refs move: fake-gh calls.log stays EMPTY (no refs path shells out to gh)" 1
else
    report "refs move: fake-gh calls.log stays EMPTY (no refs path shells out to gh)" 0
fi

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-vsm-instrumentation: ok (all checks passed)"
    exit 0
fi
echo "check-vsm-instrumentation: $fail check(s) failed" >&2
exit 1
