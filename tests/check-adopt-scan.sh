#!/bin/bash
# tests/check-adopt-scan.sh -- selftest for
# plugins/maxine-agents/scripts/adopt-scan.sh (LOOP67), the backlog seeder of
# `/maxine-agents:adopt`.
#
# Hermetic: throwaway bare-origin + work-clone fixtures (the same shape
# tests/check-file-card.sh's make_kanban_repo builds, so real claims/mints
# work), gh manufactured ABSENT via tests/lib/no-gh-path.sh (real runners
# ship an unauthenticated gh, and this check's whole gh story is "the
# open-issues source stays off unless gh is present AND authed").
#
# Covers: marker grammar (TODO/FIXME/HACK/XXX + the six skipped-test
# markers), title extraction (owner parenthetical dropped, trailing comment
# punctuation stripped), .gitignore/vendored/build/kanban exclusion, the
# dry-run default writing NOTHING, a real --file mint into the files
# backend, ledger dedup across re-runs (the IDEMPOTENCE criterion: second
# run mints ZERO new cards), existing-card-title dedup, --limit /
# --max-per-file caps, the gh-absent open-issues skip notice, and (LOOP76)
# the READINESS family fed by agentic-readiness.sh --tsv.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e` (several assertions
# run commands that are supposed to fail); `set -u` still catches typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
scan="$repo_root/plugins/maxine-agents/scripts/adopt-scan.sh"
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

# Baseline for every arm: gh ABSENT. Individual arms re-add a shim if they
# ever need one (none do today -- the open-issues source is deliberately
# untested against a fake gh: `gh auth status` against a shim proves
# nothing a real runner would reproduce).
PATH="$MAXINE_AGENTS_PATH_SANS_GH"
export PATH
export CLAUDE_PLUGIN_ROOT="$repo_root/plugins/maxine-agents"

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

[ -x "$scan" ] || { bad "FATAL — $scan missing or not executable"; echo "check-adopt-scan: $fails FAILED"; exit 1; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-adopt-scan-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

# make_repo <name> -- bare origin + work clone, HEAD on main, files-mode
# kanban with the five state dirs, cardPrefixes ["FIX"]. Prints the work
# dir's PHYSICAL path (macOS $TMPDIR is a symlink; adopt-scan resolves its
# repo root with `pwd -P`, so a logical path here would never compare
# equal).
make_repo() {
    local name="$1" origin work
    origin="$tmp/${name}-origin.git"
    work="$tmp/${name}-work"
    git init -q --bare "$origin"
    git init -q "$work"
    git -C "$work" config user.email test@example.com
    git -C "$work" config user.name "Devloop Test"
    git -C "$work" config commit.gpgsign false
    git -C "$work" remote add origin "$origin"
    mkdir -p "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done"
    mkdir -p "$work/.claude"
    printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
    printf '%s\n' '.claude/.*.jsonl' > "$work/.gitignore"
    : > "$work/.keep"
    git -C "$work" add -- kanban .claude/maxine-agents.json .gitignore .keep
    git -C "$work" commit -q -m "fixture: initial commit"
    git -C "$work" push -q -u origin main
    (cd "$work" && pwd -P)
}

# plant_markers <work-dir> -- one file per marker family, plus the
# exclusion decoys (a gitignored build artifact, a vendored dependency, an
# existing kanban card).
plant_markers() {
    local w="$1"
    mkdir -p "$w/src" "$w/node_modules" "$w/build"
    cat > "$w/src/app.py" <<'PYEOF'
def widget():
    # TODO: retry the widget fetch when the API throttles
    return 1

# FIXME(alice): the cache key collides across tenants  */
def cache_key():
    return 2

@pytest.mark.skip(reason="flaky on CI")
def test_widget_retry():
    assert widget() == 1
PYEOF
    cat > "$w/src/thing.go" <<'GOEOF'
func TestSomething(t *testing.T) {
	t.Skip("needs a live server")
}

// XXX - the retry budget is unbounded here
// HACK: hand-rolled parser until the real one lands
GOEOF
    cat > "$w/src/Spec.swift" <<'SWEOF'
func testRetriesOnThrottle() throws {
    throw XCTSkip("waiting on the retry knob")
}
SWEOF
    cat > "$w/src/spec.js" <<'JSEOF'
it.skip('debounces the resize handler', () => {});
xit('flushes on unmount', () => {});
JSEOF
    cat > "$w/src/Legacy.java" <<'JAVAEOF'
@Ignore
public void testLegacyPath() {}
JAVAEOF
    cat > "$w/src/lib.rs" <<'RSEOF'
#[ignore]
fn slow_roundtrip() {}
RSEOF
    # Decoys that must NEVER produce a card.
    printf '// TODO: vendored dependency debt\n' > "$w/node_modules/dep.js"
    printf 'build/\n' >> "$w/.gitignore"
    printf '// TODO: generated build artifact\n' > "$w/build/bundle.js"
    printf 'These words mention a todo list and TODOS generally, no marker.\n' > "$w/src/prose.txt"
    git -C "$w" add -A
    git -C "$w" commit -q -m "fixture: planted markers"
}

# =============================================================================
# T1 — dry run is the DEFAULT and writes nothing at all (no cards, no
# ledger, no tree change).
# =============================================================================
r1=$(make_repo r1)
plant_markers "$r1"
before1=$(git -C "$r1" status --porcelain)
out1=$("$scan" --repo-root "$r1" --source files --no-issues 2>&1)
rc1=$?
[ "$rc1" -eq 0 ] && ok "T1: dry run exits 0" || bad "T1: exit $rc1 -- $out1"
case "$out1" in *"DRY RUN"*) ok "T1: says DRY RUN" ;; *) bad "T1: expected a DRY RUN banner: $out1" ;; esac
after1=$(git -C "$r1" status --porcelain)
[ "$before1" = "$after1" ] && ok "T1: dry run left the tree untouched" || bad "T1: dry run dirtied the tree: $after1"
[ ! -f "$r1/.claude/.adopt-scan.jsonl" ] && ok "T1: dry run wrote no ledger" || bad "T1: dry run wrote a ledger"
cards1=$(git -C "$r1" ls-files kanban | grep -c . 2>/dev/null || true)
case "$cards1" in ''|*[!0-9]*) cards1=0 ;; esac
[ "$cards1" -eq 0 ] && ok "T1: dry run filed no cards" || bad "T1: dry run filed $cards1 card(s)"

# =============================================================================
# T2 — marker grammar: every family produces a candidate, and the title is
# cleaned (owner parenthetical dropped, trailing comment punctuation gone).
# =============================================================================
case "$out1" in *"retry the widget fetch when the API throttles"*) ok "T2: TODO body becomes the title" ;; *) bad "T2: missing the TODO title: $out1" ;; esac
case "$out1" in
    *"title: the cache key collides across tenants"*) ok "T2: FIXME drops the owner parenthetical and the trailing '*/'" ;;
    *) bad "T2: FIXME title was not cleaned: $out1" ;;
esac
case "$out1" in *"the retry budget is unbounded here"*) ok "T2: XXX is matched" ;; *) bad "T2: missing the XXX marker: $out1" ;; esac
case "$out1" in *"hand-rolled parser until the real one lands"*) ok "T2: HACK is matched" ;; *) bad "T2: missing the HACK marker: $out1" ;; esac
for want in "flaky on CI" "needs a live server" "waiting on the retry knob" "debounces the resize handler" "testLegacyPath" "slow_roundtrip"; do
    case "$out1" in
        *"Re-enable skipped test: $want"*) ok "T2: skipped-test marker resolved to '$want'" ;;
        *) bad "T2: no skipped-test card for '$want': $out1" ;;
    esac
done

# =============================================================================
# T3 — exclusions: gitignored, vendored, and prose decoys produce nothing.
# =============================================================================
case "$out1" in
    *"vendored dependency debt"*) bad "T3: node_modules/ was scanned" ;;
    *) ok "T3: node_modules/ is skipped" ;;
esac
case "$out1" in
    *"generated build artifact"*) bad "T3: a .gitignore'd path was scanned" ;;
    *) ok "T3: .gitignore'd paths are skipped (git ls-files --exclude-standard)" ;;
esac
case "$out1" in
    *"TODOS generally"*) bad "T3: 'TODOS' false-positived as a TODO marker" ;;
    *) ok "T3: TODOS/todo-in-prose does not match (word-boundary grammar)" ;;
esac

# =============================================================================
# T4 — gh absent: the open-issues source is skipped with a NOTE, and the
# run still succeeds. (--no-issues is NOT passed here -- the point is that
# absence alone suppresses it.)
# =============================================================================
out4=$("$scan" --repo-root "$r1" --source files 2>&1)
rc4=$?
[ "$rc4" -eq 0 ] && ok "T4: gh-absent run still exits 0" || bad "T4: exit $rc4 -- $out4"
case "$out4" in
    *"gh not on PATH -- skipping the open-issues source"*) ok "T4: gh-absent skips the open-issues source, loudly" ;;
    *) bad "T4: expected the gh-absent skip NOTE: $out4" ;;
esac

# =============================================================================
# T5 — --file actually mints cards into the files backend, and the ledger
# records one fingerprint per minted card.
# =============================================================================
# --limit 0 = no cap: the IDEMPOTENCE criterion in T6 below only means
# anything when the first run actually drains every candidate. A truncated
# run legitimately mints the NEXT batch on the following run -- that is the
# budget working, not a dedup failure.
out5=$("$scan" --repo-root "$r1" --source files --no-issues --file --limit 0 2>&1)
rc5=$?
[ "$rc5" -eq 0 ] && ok "T5: --file run exits 0" || bad "T5: exit $rc5 -- $out5"
minted5=$(find "$r1/kanban/backlog" -name '*.md' 2>/dev/null | grep -c . || true)
case "$minted5" in ''|*[!0-9]*) minted5=0 ;; esac
[ "$minted5" -ge 1 ] && ok "T5: minted $minted5 card(s) from planted markers (>= 1 required)" || bad "T5: minted no cards -- $out5"
cand1=$(printf '%s\n' "$out1" | grep -c '^--- \[' || true)
case "$cand1" in ''|*[!0-9]*) cand1=0 ;; esac
[ "$minted5" -eq "$cand1" ] && ok "T5: every dry-run candidate ($cand1) became a real card" || bad "T5: dry run listed $cand1 candidate(s) but $minted5 were minted"
[ -f "$r1/.claude/.adopt-scan.jsonl" ] && ok "T5: ledger written at .claude/.adopt-scan.jsonl" || bad "T5: no ledger written"
led5=$(grep -c . "$r1/.claude/.adopt-scan.jsonl" 2>/dev/null || true)
case "$led5" in ''|*[!0-9]*) led5=0 ;; esac
[ "$led5" -eq "$minted5" ] && ok "T5: ledger has one fingerprint per minted card ($led5)" || bad "T5: ledger has $led5 entries for $minted5 cards"
case "$out5" in *'"fingerprint"'*) bad "T5: fingerprints must not be echoed as raw JSON in the summary" ;; *) ok "T5: summary stays human-readable" ;; esac
# The fixture's .gitignore carries '.claude/.*.jsonl' (the pattern
# init-generate.sh / adopt-apply.sh both ensure), so the ledger is invisible
# to git and the "not covered" NOTE must stay silent. The inverse arm is
# T5b below -- a probe that can only ever fire, or only ever not, proves
# nothing.
case "$out5" in
    *"not covered by .gitignore"*) bad "T5: the ledger IS gitignored here; the coverage NOTE must not fire: $out5" ;;
    *) ok "T5: no gitignore NOTE when '.claude/.*.jsonl' is already ensured" ;;
esac
led_status=$(git -C "$r1" status --porcelain -- .claude/.adopt-scan.jsonl)
[ -z "$led_status" ] && ok "T5: the ledger itself never shows up as a tracked change" || bad "T5: ledger leaked into the tree: $led_status"

# T5b -- the inverse: strip the pattern and the NOTE must fire, naming the
# fix. (Run on a throwaway repo so T6's idempotence arm is unaffected.)
r5b=$(make_repo r5b)
mkdir -p "$r5b/src"
printf '# TODO: a marker for the gitignore probe\n' > "$r5b/src/a.py"
printf '\n' > "$r5b/.gitignore"
git -C "$r5b" add -A >/dev/null 2>&1
git -C "$r5b" commit -q -m "fixture: no tier-c gitignore patterns" >/dev/null 2>&1
out5b=$("$scan" --repo-root "$r5b" --source files --no-issues --file 2>&1)
case "$out5b" in
    *"not covered by .gitignore"*) ok "T5b: an unignored ledger path is called out, naming adopt-apply.sh as the fix" ;;
    *) bad "T5b: expected a gitignore-coverage NOTE: $out5b" ;;
esac

# The minted card is spec-shaped: title heading, acceptance criteria,
# exact-files-to-touch, and a path:line provenance line.
one_card=$(find "$r1/kanban/backlog" -name '*.md' 2>/dev/null | LC_ALL=C sort | head -1)
if [ -n "$one_card" ]; then
    grep -q '^## Acceptance criteria' "$one_card" && ok "T5: minted card has '## Acceptance criteria'" || bad "T5: card missing acceptance criteria: $one_card"
    grep -q '^## Exact files to touch' "$one_card" && ok "T5: minted card has '## Exact files to touch'" || bad "T5: card missing exact-files section: $one_card"
    grep -qE '^\*\*Provenance:\*\* .+:[0-9]+' "$one_card" && ok "T5: minted card carries a path:line provenance line" || bad "T5: card missing provenance: $one_card"
    grep -q '^id: ' "$one_card" && ok "T5: minted card has a real injected id (file-card.sh minted it)" || bad "T5: card has no id: front-matter field: $one_card"
else
    bad "T5: no minted card file to inspect"
fi

# =============================================================================
# T6 — IDEMPOTENCE: re-running --file mints ZERO new cards (ledger dedup
# plane) even though every marker is still sitting in the tree.
# =============================================================================
git -C "$r1" add -A >/dev/null 2>&1
git -C "$r1" commit -q -m "fixture: commit the seeded cards" >/dev/null 2>&1
out6=$("$scan" --repo-root "$r1" --source files --no-issues --file --limit 0 2>&1)
rc6=$?
[ "$rc6" -eq 0 ] && ok "T6: re-run exits 0" || bad "T6: exit $rc6 -- $out6"
minted6=$(find "$r1/kanban/backlog" -name '*.md' 2>/dev/null | grep -c . || true)
case "$minted6" in ''|*[!0-9]*) minted6=0 ;; esac
[ "$minted6" -eq "$minted5" ] && ok "T6: re-run minted ZERO new cards ($minted6 total, unchanged)" || bad "T6: re-run minted $((minted6 - minted5)) extra card(s)"
led6=$(grep -c . "$r1/.claude/.adopt-scan.jsonl" 2>/dev/null || true)
case "$led6" in ''|*[!0-9]*) led6=0 ;; esac
[ "$led6" -eq "$led5" ] && ok "T6: ledger did not grow on the re-run" || bad "T6: ledger grew from $led5 to $led6"
case "$out6" in *"already in the ledger"*) ok "T6: the summary names the ledger as the reason" ;; *) bad "T6: expected a ledger-skip count: $out6" ;; esac

# =============================================================================
# T7 — a marker moving to a different LINE is still the same debt: the
# fingerprint deliberately excludes the line number.
# =============================================================================
r7="$r1"
tmp7="$tmp/shifted.py"
{ printf '# padding line one\n# padding line two\n'; cat "$r7/src/app.py"; } > "$tmp7"
cp "$tmp7" "$r7/src/app.py"
git -C "$r7" add -A >/dev/null 2>&1
git -C "$r7" commit -q -m "fixture: shift every marker down two lines" >/dev/null 2>&1
("$scan" --repo-root "$r7" --source files --no-issues --file --limit 0 2>&1) >/dev/null
minted7=$(find "$r7/kanban/backlog" -name '*.md' 2>/dev/null | grep -c . || true)
case "$minted7" in ''|*[!0-9]*) minted7=0 ;; esac
[ "$minted7" -eq "$minted6" ] && ok "T7: a line-shifted marker is NOT re-filed (line number is not in the fingerprint)" || bad "T7: line shift re-minted $((minted7 - minted6)) card(s)"

# =============================================================================
# T8 — existing-card-title dedup: a marker whose normalized title already
# matches a card on the board is skipped, ledger or no ledger.
# =============================================================================
r8=$(make_repo r8)
mkdir -p "$r8/src"
printf 'def f():\n    # TODO: Retry The Widget Fetch, when the API throttles!\n    return 1\n' > "$r8/src/a.py"
cat > "$r8/kanban/backlog/existing.md" <<'CARDEOF'
---
id: FIX1
epic: tooling
depends_on: []
gate: ""
requires: []
model: sonnet
---

# retry the widget fetch when the api throttles
CARDEOF
git -C "$r8" add -A >/dev/null 2>&1
git -C "$r8" commit -q -m "fixture: an existing card with the same title" >/dev/null 2>&1
out8=$("$scan" --repo-root "$r8" --source files --no-issues 2>&1)
case "$out8" in
    *"1 matching an existing card title"*) ok "T8: an existing card title suppresses the marker (normalize-title.sh plane)" ;;
    *) bad "T8: expected a title-dedup skip: $out8" ;;
esac
case "$out8" in
    *"DRY RUN — 0 card(s)"*) ok "T8: nothing at all is left to file" ;;
    *) bad "T8: expected zero remaining candidates: $out8" ;;
esac

# =============================================================================
# T9 — --max-per-file caps one debt-riddled file.
# =============================================================================
r9=$(make_repo r9)
mkdir -p "$r9/src"
i=1
: > "$r9/src/legacy.c"
while [ "$i" -le 8 ]; do
    printf '/* TODO: legacy cleanup number %s */\n' "$i" >> "$r9/src/legacy.c"
    i=$((i + 1))
done
git -C "$r9" add -A >/dev/null 2>&1
git -C "$r9" commit -q -m "fixture: eight TODOs in one file" >/dev/null 2>&1
out9=$("$scan" --repo-root "$r9" --source files --no-issues --max-per-file 2 2>&1)
n9=$(printf '%s\n' "$out9" | grep -c '^--- \[' || true)
case "$n9" in ''|*[!0-9]*) n9=0 ;; esac
[ "$n9" -eq 2 ] && ok "T9: --max-per-file 2 capped an 8-marker file at 2" || bad "T9: expected 2 candidates, got $n9: $out9"

out9b=$("$scan" --repo-root "$r9" --source files --no-issues --limit 3 2>&1)
n9b=$(printf '%s\n' "$out9b" | grep -c '^--- \[' || true)
case "$n9b" in ''|*[!0-9]*) n9b=0 ;; esac
[ "$n9b" -eq 3 ] && ok "T9: --limit 3 capped the whole run at 3 candidates" || bad "T9: expected 3 candidates under --limit 3, got $n9b: $out9b"
case "$out9b" in *"over --limit"*) ok "T9: the summary reports how many were dropped by --limit" ;; *) bad "T9: expected an over--limit count: $out9b" ;; esac

# =============================================================================
# T10 — argument hygiene: a bad --limit and an unknown flag both fail
# loudly rather than scanning with a silently-wrong budget.
# =============================================================================
("$scan" --repo-root "$r9" --limit banana 2>&1) >/dev/null
rc10=$?
[ "$rc10" -ne 0 ] && ok "T10: a non-numeric --limit is rejected" || bad "T10: --limit banana was accepted"
("$scan" --repo-root "$r9" --frobnicate 2>&1) >/dev/null
rc10b=$?
[ "$rc10b" -ne 0 ] && ok "T10: an unknown flag is rejected" || bad "T10: unknown flag accepted"

# =============================================================================
# T11 — the READINESS family (LOOP76): agentic-readiness findings become
# candidates with a line-free, rubric-stable fingerprint; --file mints and
# ledgers them; a re-run mints ZERO (same idempotence contract as markers).
# =============================================================================
r11=$(make_repo r11)
tsv11="$tmp/readiness.tsv"
printf 'A5\tP2\tcreate AGENTS.md and bridge it (+1 A5)\tAGENTS.md absent\nC4\tP2\tadd permissions.deny for destructive commands (+1 C4)\tno settings\n' > "$tsv11"
out11=$("$scan" --repo-root "$r11" --source files --no-issues --readiness-tsv "$tsv11" 2>&1)
case "$out11" in *"readiness findings mined: 2"*) ok "T11: two readiness findings mined from the TSV" ;; *) bad "T11: expected 'readiness findings mined: 2': $out11" ;; esac
case "$out11" in *"READINESS  readiness:A5"*) ok "T11: the dry run lists READINESS readiness:A5 (line-free location)" ;; *) bad "T11: no READINESS listing: $out11" ;; esac
case "$out11" in *"title: readiness A5: create AGENTS.md and bridge it"*) ok "T11: the title drops the '(+1 A5)' points suffix" ;; *) bad "T11: title shape: $out11" ;; esac
case "$out11" in *"fingerprint: readiness:A5|READINESS|"*) ok "T11: fingerprint is readiness:<id>|READINESS|<normalized action>" ;; *) bad "T11: fingerprint shape: $out11" ;; esac
[ -f "$r11/.claude/.adopt-scan.jsonl" ] && bad "T11: dry run wrote a ledger" || ok "T11: dry run wrote nothing"
out11b=$("$scan" --repo-root "$r11" --source files --no-issues --readiness-tsv "$tsv11" --file 2>&1)
case "$out11b" in *"filed 2 card(s)"*) ok "T11: --file minted both readiness cards" ;; *) bad "T11: expected 2 minted cards: $out11b" ;; esac
card11=$(grep -l 'agentic-readiness criterion A5' "$r11"/kanban/backlog/*.md 2>/dev/null | head -1)
if [ -n "$card11" ] && grep -q 'reports `ok: A5`' "$card11" && grep -q 'Evidence:\*\* AGENTS.md absent' "$card11"; then
    ok "T11: the minted card carries the criterion provenance, evidence and the ok:<id> acceptance line"
else
    bad "T11: card body -- $(cat "$card11" 2>/dev/null | head -30)"
fi
out11c=$("$scan" --repo-root "$r11" --source files --no-issues --readiness-tsv "$tsv11" --file 2>&1)
case "$out11c" in *"filed 0 card(s)"*) ok "T11: the re-run mints ZERO readiness cards (ledger dedup)" ;; *) bad "T11: re-run minted again: $out11c" ;; esac
out11d=$("$scan" --repo-root "$r11" --source files --no-issues --readiness 2>&1)
case "$out11d" in *"readiness findings mined: "*) ok "T11: --readiness runs the scanner itself and mines its findings" ;; *) bad "T11: --readiness auto-run: $out11d" ;; esac

# =============================================================================
# T12 -- #211: with kanban.repo unset the open-issues source asks origin's
# owner/repo (what kanban's own resolution falls back to), NOT whatever
# gh resolves on its own -- on a fork that is the PARENT. A configured
# kanban.repo still wins; a no-slug origin falls back to gh's own {owner}/{repo}
# resolution, over REST (LOOP213: `gh repo view --json` is GraphQL, refused in cloud sessions).
# =============================================================================
r12=$(make_repo r12)
git -C "$r12" remote set-url origin "https://github.com/fork-owner/proj.git"
gh12="$tmp/gh12-bin"; mkdir -p "$gh12"
cat > "$gh12/gh" <<'GHEOF'
#!/bin/bash
echo "$*" >> "$FAKE_GH_LOG"
case "$1 $2" in
    "auth status") exit 0 ;;
    'api repos/{owner}/{repo}') [ -n "${FAKE_GH_NOSLUG:-}" ] && { echo "gh: no git remotes found" >&2; exit 1; }; echo "upstream-owner/proj"; exit 0 ;;
    "repo view") echo "GraphQL refused: gh $* -- HTTP 403" >&2; exit 9 ;;
esac
exit 0
GHEOF
chmod +x "$gh12/gh"
gh12_log="$tmp/gh12.log"; : > "$gh12_log"
# shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the gh call log
out12=$(PATH="$gh12:$PATH" FAKE_GH_LOG="$gh12_log" "$scan" --repo-root "$r12" --source files 2>&1)
grep -q '^api repos/fork-owner/proj/issues?' "$gh12_log" \
    && ok "T12: kanban.repo unset -> the open-issues source asks origin's repo (fork-owner/proj)" \
    || bad "T12: expected 'api repos/fork-owner/proj/issues' (calls: $(tr '\n' '|' < "$gh12_log"))"
grep -q 'upstream-owner' "$gh12_log" && bad "T12: the parent repo must not be consulted: $(cat "$gh12_log")" || ok "T12: the parent repo is never consulted"
printf '{"kanban":{"source":"files","repo":"tracker-owner/tracker"},"cardPrefixes":["FIX"]}' > "$r12/.claude/maxine-agents.json"
: > "$gh12_log"
# shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the gh call log
out12b=$(PATH="$gh12:$PATH" FAKE_GH_LOG="$gh12_log" "$scan" --repo-root "$r12" --source files 2>&1)
grep -q '^api repos/tracker-owner/tracker/issues?' "$gh12_log" \
    && ok "T12: a configured kanban.repo still wins over origin" \
    || bad "T12: expected 'api repos/tracker-owner/tracker/issues' (calls: $(tr '\n' '|' < "$gh12_log"))"
printf '{"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$r12/.claude/maxine-agents.json"
git -C "$r12" remote set-url origin "$tmp/no-slug-origin.git"
: > "$gh12_log"
# shellcheck disable=SC2034 # output captured only to keep it off the log; the row reads the gh call log
out12c=$(PATH="$gh12:$PATH" FAKE_GH_LOG="$gh12_log" "$scan" --repo-root "$r12" --source files 2>&1)
grep -q '^api repos/upstream-owner/proj/issues?' "$gh12_log" \
    && ok "T12: an origin with no slug falls back to gh's own repo resolution over REST" \
    || bad "T12: expected the REST fallback (calls: $(tr '\n' '|' < "$gh12_log"))"
grep -q '^repo view' "$gh12_log" && bad "T12: a gh repo view (GraphQL) call was made" || ok "T12: no gh repo view (GraphQL) call was made"
# the fallback failing (gh cannot name a repo) skips the source, loudly -- it does not guess
: > "$gh12_log"
out12d=$(PATH="$gh12:$PATH" FAKE_GH_LOG="$gh12_log" FAKE_GH_NOSLUG=1 "$scan" --repo-root "$r12" --source files 2>&1)
case "$out12d" in *"no target repo resolved"*) ok "T12: a failed repo resolution skips the open-issues source, loudly" ;; *) bad "T12: expected 'no target repo resolved' (out: $out12d)" ;; esac
grep -q '/issues' "$gh12_log" && bad "T12: no issues read may run without a repo" || ok "T12: no issues read ran without a repo"

# ---------------------------------------------------------------------------
echo ""
echo "check-adopt-scan: $total check(s), $fails failed"
[ "$fails" -eq 0 ] && exit 0
exit 1
