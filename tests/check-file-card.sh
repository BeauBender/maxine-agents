#!/bin/bash
# tests/check-file-card.sh -- selftest for plugins/maxine-agents/scripts/
# file-card.sh (LOOP4), the "file a card end-to-end" entry point: mint/
# claim an id, inject it into a card's front-matter, stage via kanban.sh,
# in either backend.
#
# Hermetic: builds throwaway bare-origin + work-clone git fixtures (files
# mode) plus a fake `gh` shim (issues mode, tests/lib/fixture-repo.sh's
# make_fake_gh) -- never touches a real remote, never a real gh.
#
# Not exhaustive parity with the upstream repository's 1271-line original -- covers:
# first-id minting, N+1 minting given existing cards, the claim-race retry
# path, front-matter validation (a valid card + a missing-field error
# case), a CLI-arg error case, explicit --id mode, the cardPrefixes-
# default-when-omitted path (a LOOP4 deviation from the original), and
# issues-mode staging via the fake gh shim (including the FIX213
# claim-held-until-visible mechanic). refs mode (AR-16/LOOP62): first-id
# minting, N+1 minting off a planted card ref, and the fail-closed die when
# refs_all_card_ids can't enumerate the tracker (never a silent duplicate
# mint) -- a dedicated fake gh on PATH is a zero-gh tripwire throughout.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. Deliberately no `set -e` -- several assertions run commands
# that are SUPPOSED to fail; `set -u` still catches unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
file_card="$repo_root/plugins/maxine-agents/scripts/file-card.sh"
claim_card="$repo_root/plugins/maxine-agents/scripts/claim-card.sh"
kanban_sh="$repo_root/plugins/maxine-agents/scripts/kanban.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

[ -x "$file_card" ] || { echo "check-file-card: FAIL -- $file_card missing or not executable" >&2; exit 1; }

export CLAUDE_PLUGIN_ROOT="$repo_root/plugins/maxine-agents"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-file-card-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# the machine token lives under HOME: keep it (and its first mint) inside this scratch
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

# make_kanban_repo <name> [source] -- builds a bare origin + work clone at
# $tmp/<name>-origin.git / $tmp/<name>-work, HEAD on 'main' (this file
# sources tests/lib/hermetic-git.sh up top, so that's portable regardless
# of the machine's init.defaultBranch config -- no per-function force
# needed here anymore),
# maxine-agents.json (kanban.source: <source, default files>, cardPrefixes:
# [FIX]), empty kanban/<state>/ dirs, pushed. Prints the work dir's path.
make_kanban_repo() {
    local name="$1" source="${2:-files}" origin work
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
    printf '{"kanban":{"source":"%s"},"cardPrefixes":["FIX"]}' "$source" > "$work/.claude/maxine-agents.json"
    : > "$work/.keep"
    git -C "$work" add -- kanban .claude/maxine-agents.json .keep
    git -C "$work" commit -q -m "fixture: initial commit"
    git -C "$work" push -q -u origin main
    printf '%s' "$work"
}

# write_valid_card <path> [title] -- a minimal valid card (all 5 required
# front-matter fields present).
write_valid_card() {
    local path="$1" title="${2:-Test card title}"
    cat > "$path" <<CARD
---
epic: tooling
depends_on: []
gate: ""
requires: []
model: sonnet
kind: chore
---

# PLACEHOLDER -- ${title}
A short body line.
CARD
}

# write_card_missing_model <path> -- front-matter missing the required
# model: field.
write_card_missing_model() {
    local path="$1"
    cat > "$path" <<CARD
---
epic: tooling
depends_on: []
gate: ""
requires: []
---

# PLACEHOLDER -- missing model field
CARD
}

cards_dir="$tmp/cards"
mkdir -p "$cards_dir"

# =============================================================================
# FILES MODE
# =============================================================================
fwork=$(make_kanban_repo files)

good_card="$cards_dir/good.md"
write_valid_card "$good_card" "First card"

# --- T1: mint the first id for a fresh prefix -------------------------------
out=$(cd "$fwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$good_card" --kebab first-card 2>&1)
rc=$?
report "T1: exits 0 minting the first id" "$rc"
case "$out" in
    *FIX1*) report "T1: mints FIX1 (no prior cards)" 0 ;;
    *) report "T1: mints FIX1 (no prior cards) -- got: $out" 1 ;;
esac
staged1="$fwork/kanban/backlog/FIX1-first-card.md"
if [ -f "$staged1" ]; then
    report "T1: staged file lands at kanban/backlog/FIX1-first-card.md" 0
else
    report "T1: staged file lands at kanban/backlog/FIX1-first-card.md" 1
fi
if grep -qx "id: FIX1" "$staged1" 2>/dev/null; then
    report "T1: id: FIX1 injected as first front-matter field" 0
else
    report "T1: id: FIX1 injected as first front-matter field" 1
fi
if grep -q "^model: sonnet$" "$staged1" 2>/dev/null && grep -q "A short body line." "$staged1" 2>/dev/null; then
    report "T1: front-matter fields + body preserved verbatim" 0
else
    report "T1: front-matter fields + body preserved verbatim" 1
fi

# --- T2: mint N+1 given an existing (planted, not filed-via-script) card ----
cat > "$fwork/kanban/backlog/FIX5-existing.md" <<'CARD'
---
id: FIX5
epic: tooling
depends_on: []
gate: ""
requires: []
model: sonnet
---

# FIX5 -- Existing card
CARD
git -C "$fwork" add -- kanban/backlog/FIX5-existing.md
git -C "$fwork" commit -q -m "kanban: seed FIX5"
git -C "$fwork" push -q origin main

card2="$cards_dir/card2.md"
write_valid_card "$card2" "Second card"
out=$(cd "$fwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$card2" --kebab second-card 2>&1)
case "$out" in
    *FIX6*) report "T2: mints FIX6 given FIX1 (own) + FIX5 (planted) existing" 0 ;;
    *) report "T2: mints FIX6 given FIX1 (own) + FIX5 (planted) existing -- got: $out" 1 ;;
esac

# --- T3: claim-race retry path -----------------------------------------------
fake_tip=$(git -C "$fwork" commit-tree "$(git -C "$fwork" rev-parse 'origin/main^{tree}')" \
    -p "$(git -C "$fwork" rev-parse origin/main)" \
    -m "claim FIX7 by fake/holder at 2026-01-01T00:00:00Z (lease 6h)")
git -C "$fwork" push -q origin "${fake_tip}:refs/maxine-agents/claim/FIX7"

card3="$cards_dir/card3.md"
write_valid_card "$card3" "Third card"
out=$(cd "$fwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$card3" --kebab third-card 2>&1)
case "$out" in
    *FIX8*) report "T3: collision on pre-claimed FIX7 retries to FIX8" 0 ;;
    *) report "T3: collision on pre-claimed FIX7 retries to FIX8 -- got: $out" 1 ;;
esac
check_out=$(cd "$fwork" && "$claim_card" check FIX7 2>&1)
case "$check_out" in
    *fake/holder*) report "T3: claim/FIX7 (the collision) is untouched -- still held by fake/holder" 0 ;;
    *) report "T3: claim/FIX7 (the collision) is untouched -- got: $check_out" 1 ;;
esac
if (cd "$fwork" && "$claim_card" check FIX8 >/dev/null 2>&1); then
    report "T3: claim/FIX8 (the successful mint) was released after filing" 1
else
    report "T3: claim/FIX8 (the successful mint) was released after filing" 0
fi

# --- T3b (LOOP200): a local branch named "origin/main" never hides a higher id on the remote -----------
# FIX5 is planted on the remote only (pushed from a second clone, then fetched); the local working tree
# has no such card. A decoy refs/heads/origin/main with an EMPTY tree would read as "no cards at all" by
# short name and mint FIX1; the exact remote-tracking ref still sees FIX5, so the mint stays above it.
dwork=$(make_kanban_repo decoy)
dclone="$tmp/decoy-clone"
git clone -q "$tmp/decoy-origin.git" "$dclone" 2>/dev/null
git -C "$dclone" config user.email t@example.com
git -C "$dclone" config user.name "Decoy Test"
mkdir -p "$dclone/kanban/backlog"
printf -- '---\nid: FIX5\nepic: tooling\ndepends_on: []\ngate: ""\nrequires: []\nmodel: sonnet\n---\n\n# FIX5 -- Remote card\n' > "$dclone/kanban/backlog/FIX5-remote.md"
git -C "$dclone" add -A
git -C "$dclone" commit -q -m "kanban: seed FIX5 on the remote"
git -C "$dclone" push -q origin HEAD:main
git -C "$dwork" fetch -q origin main
dd_tree=$(printf '' | git -C "$dwork" hash-object -t tree -w --stdin)
git -C "$dwork" update-ref refs/heads/origin/main "$(git -C "$dwork" commit-tree "$dd_tree" -m decoy)"
card_d="$cards_dir/card-decoy.md"
write_valid_card "$card_d" "Decoy-shadowed card"
out=$(cd "$dwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$card_d" --kebab decoy-card 2>&1)
case "$out" in
    *FIX6*) report "T3b: a local origin/main branch does not hide FIX5 on the remote (mints FIX6)" 0 ;;
    *) report "T3b: a local origin/main branch does not hide FIX5 on the remote -- got: $out" 1 ;;
esac
git -C "$dwork" update-ref -d refs/heads/origin/main

# --- T4: --prefix/--id both omitted defaults to the first cardPrefixes ------
card4="$cards_dir/card4.md"
write_valid_card "$card4" "Fourth card"
out=$(cd "$fwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --file "$card4" --kebab fourth-card 2>&1)
case "$out" in
    *FIX9*) report "T4: omitted --prefix/--id defaults to configured cardPrefixes (FIX9)" 0 ;;
    *) report "T4: omitted --prefix/--id defaults to configured cardPrefixes (FIX9) -- got: $out" 1 ;;
esac

# --- T5: CLI-arg error -- missing --file -------------------------------------
out=$(cd "$fwork" && "$file_card" --origin selftest --prefix FIX 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
    report "T5: missing --file exits non-zero" 0
else
    report "T5: missing --file exits non-zero" 1
fi

# --- T6k: a card with no kind, or an unknown kind, is refused and nothing is written -----
nokind="$cards_dir/nokind.md"
write_valid_card "$nokind" "No kind"
grep -v '^kind:' "$nokind" > "$nokind.tmp" && mv "$nokind.tmp" "$nokind"
badkind="$cards_dir/badkind.md"
write_valid_card "$badkind" "Bad kind"
sed 's/^kind: chore$/kind: bug/' "$badkind" > "$badkind.tmp" && mv "$badkind.tmp" "$badkind"
before=$(git -C "$fwork" rev-parse HEAD)
multikind="$cards_dir/multikind.md"
write_valid_card "$multikind" "Multi kind"
sed 's/^kind: chore$/kind: fix harness/' "$multikind" > "$multikind.tmp" && mv "$multikind.tmp" "$multikind"
for kc in nokind badkind multikind; do
    out=$(cd "$fwork" && "$file_card" --origin selftest --prefix FIX --file "$cards_dir/$kc.md" --kebab "$kc" 2>&1)
    rc=$?
    [ "$rc" -ne 0 ] && report "T6k: $kc card exits non-zero" 0 || report "T6k: $kc card exits non-zero" 1
    case "$out" in
        *"kind"*"feature, fix, harness, docs, chore, decision"*) report "T6k: $kc refusal lists the kinds" 0 ;;
        *) report "T6k: $kc refusal lists the kinds -- got: $out" 1 ;;
    esac
    if [ "$(git -C "$fwork" rev-parse HEAD)" = "$before" ] && ! ls "$fwork"/kanban/backlog/*"$kc"* >/dev/null 2>&1; then
        report "T6k: $kc card writes nothing" 0
    else
        report "T6k: $kc card writes nothing" 1
    fi
done

# --- T6: front-matter validation error -- missing model: --------------------
bad_card="$cards_dir/bad.md"
write_card_missing_model "$bad_card"
out=$(cd "$fwork" && "$file_card" --origin selftest --prefix FIX --file "$bad_card" 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
    report "T6: card missing model: exits non-zero" 0
else
    report "T6: card missing model: exits non-zero" 1
fi
case "$out" in
    *model*) report "T6: error names the missing field (model)" 0 ;;
    *) report "T6: error names the missing field (model) -- got: $out" 1 ;;
esac
# The rejected attempt must not have burned a mint number: the next good
# filing should still land on FIX10 (T4 minted FIX9).
card6="$cards_dir/card6.md"
write_valid_card "$card6" "Sixth card"
out=$(cd "$fwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$card6" --kebab sixth-card 2>&1)
case "$out" in
    *FIX10*) report "T6: rejected filing did not burn a mint number (next is still FIX10)" 0 ;;
    *) report "T6: rejected filing did not burn a mint number (next is still FIX10) -- got: $out" 1 ;;
esac

# --- T7: explicit --id mode (slug-style id, no numeric mint) ----------------
card7="$cards_dir/card7.md"
write_valid_card "$card7" "Seventh card"
out=$(cd "$fwork" && "$file_card" --origin selftest --id CHORE-demo-thing --file "$card7" 2>&1)
rc=$?
report "T7: explicit --id mode exits 0" "$rc"
staged7=$(find "$fwork/kanban/backlog" -maxdepth 1 -name 'CHORE-demo-thing-*.md' 2>/dev/null | head -1)
if [ -n "$staged7" ] && [ -f "$staged7" ]; then
    report "T7: staged as kanban/backlog/CHORE-demo-thing-*.md" 0
else
    report "T7: staged as kanban/backlog/CHORE-demo-thing-*.md (not found)" 1
fi

# =============================================================================
# ISSUES MODE (fake gh)
# =============================================================================
iwork=$(make_kanban_repo issues)
gh_bin_dir="$tmp/gh-bin"
gh_state_dir="$tmp/gh-state"
make_fake_gh "$gh_bin_dir" "$gh_state_dir" >/dev/null
export FAKE_GH_STATE_DIR="$gh_state_dir"
export KANBAN_ISSUES_REPO="fake/repo"
export PATH="$gh_bin_dir:$PATH"

card8="$cards_dir/card8.md"
write_valid_card "$card8" "Issues-mode card"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$card8" --kebab issues-card --source issues 2>&1)
rc=$?
report "T8: issues-mode filing exits 0" "$rc"
case "$out" in
    *FIX1*) report "T8: mints FIX1 in the (fresh) issues repo" 0 ;;
    *) report "T8: mints FIX1 in the (fresh) issues repo -- got: $out" 1 ;;
esac
if grep -q '^issue create' "$gh_state_dir/calls.log" 2>/dev/null; then
    report "T8: gh issue create was called" 0
else
    report "T8: gh issue create was called" 1
fi
if [ -f "$gh_state_dir/issues/1.json" ] \
    && grep -q '"id:FIX1"' "$gh_state_dir/issues/1.json" 2>/dev/null \
    && grep -q '"state:backlog"' "$gh_state_dir/issues/1.json" 2>/dev/null; then
    report "T8: Issue #1 carries labels id:FIX1 + state:backlog" 0
else
    report "T8: Issue #1 carries labels id:FIX1 + state:backlog" 1
fi
if [ ! -e "$iwork/kanban/backlog/FIX1-issues-card.md" ]; then
    report "T8: no local kanban/backlog/ file written in issues mode" 0
else
    report "T8: no local kanban/backlog/ file written in issues mode" 1
fi
if (cd "$iwork" && "$claim_card" check FIX1 >/dev/null 2>&1); then
    report "T8: claim/FIX1 was released after Issue visibility was confirmed (FIX213)" 1
else
    report "T8: claim/FIX1 was released after Issue visibility was confirmed (FIX213)" 0
fi

# --- T8b: mint sees ids on CLOSED/state-anomalous issues (--state all) -------
# The LOOP15 E2E run-3 incident: an Issue closed by external cleanup while
# still labeled state:backlog was invisible to the state-bucketed
# _issues_fetch snapshot, so a later mint REUSED its id and kanban.sh
# stage's overwrite guard refused. Plant exactly that shape (closed +
# state:backlog + id:FIX7) and assert the mint jumps past it.
jq -n '{title:"Old e2e card (closed anomalous)", body:"planted by T8b",
        labels:["id:FIX7","state:backlog"], state:"closed"}' \
    > "$gh_state_dir/issues/2.json"
echo 2 > "$gh_state_dir/issue-counter"
card9="$cards_dir/card9.md"
write_valid_card "$card9" "Post-anomaly card"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$card9" --kebab post-anomaly --source issues 2>&1)
rc=$?
report "T8b: issues-mode filing exits 0 with a closed anomalous id present" "$rc"
case "$out" in
    *FIX8*) report "T8b: mints FIX8 (sees id:FIX7 on the closed state:backlog issue)" 0 ;;
    *) report "T8b: mints FIX8 (sees id:FIX7 on the closed state:backlog issue) -- got: $out" 1 ;;
esac

# =============================================================================
# LOOP186 (#314): two sessions minting the same prefix never file the same id.
# Two work clones (sessions A and B) share ONE bare origin and one fake tracker. A `gh` wrapper in
# front of the fake plays a lagging label index (it hides one Issue from the id-label reads for a
# few calls) or an unreachable one (every Issues list read fails).
# =============================================================================
iorigin="$tmp/issues-origin.git"
iwork2="$tmp/issues2-work"
git clone -q -b main "$iorigin" "$iwork2" 2>/dev/null
git -C "$iwork2" config user.email test@example.com
git -C "$iwork2" config user.name "Devloop Test"
git -C "$iwork2" config commit.gpgsign false

mkdir -p "$tmp/ktmp"
lag_bin="$tmp/lag-bin"
mkdir -p "$lag_bin"
cat > "$lag_bin/gh" <<'LAGEOF'
#!/bin/bash
# lag wrapper: LAG_FAIL=<file> present -> every Issues list read fails (an unreachable API);
# LAG_HIDE_NUM=<n> + LAG_HIDE_COUNT=<file holding k> -> the next k `state=all` list reads do not see
# Issue <n> (an index that has not caught up yet). Everything else goes to the fake gh.
st="$FAKE_GH_STATE_DIR"
case "$*" in
    issue\ edit*)
        if [ -n "${LAG_EDIT_FAIL:-}" ] && [ -f "$LAG_EDIT_FAIL" ]; then
            echo "gh: HTTP 500: canned edit failure" >&2
            exit 1
        fi
        # LAG_EDIT_FAIL_Q=<text>: an issue edit whose argv contains <text> fails (a re-label the host refuses)
        if [ -n "${LAG_EDIT_FAIL_Q:-}" ]; then
            case "$*" in
                *"$LAG_EDIT_FAIL_Q"*) echo "gh: HTTP 500: canned edit failure (${LAG_EDIT_FAIL_Q})" >&2; exit 1 ;;
            esac
        fi
        # LAG_LATE_NUM=<n> + LAG_LATE_LABEL=<label>: once the first body edit (a stage update) has landed,
        # Issue <n> gains <label> -- a rival's label that the index shows only after our own write
        if [ -n "${LAG_LATE_NUM:-}" ] && [ ! -f "$st/late-done" ]; then
            case "$*" in
                *--body*)
                    "$LAG_REAL_GH" "$@"; rc=$?
                    if [ "$rc" -eq 0 ] && [ -f "$st/issues/$LAG_LATE_NUM.json" ]; then
                        jq --arg l "$LAG_LATE_LABEL" '.labels = ((.labels + [$l]) | unique)' "$st/issues/$LAG_LATE_NUM.json" \
                            > "$st/late.tmp" && mv "$st/late.tmp" "$st/issues/$LAG_LATE_NUM.json"
                        : > "$st/late-done"
                    fi
                    exit $rc
                    ;;
            esac
        fi
        ;;
    api\ repos/*issues\?*)
        if [ -n "${LAG_FAIL:-}" ] && [ -f "$LAG_FAIL" ]; then
            echo "gh: HTTP 502: Bad Gateway (canned: API unreachable)" >&2
            exit 1
        fi
        case "$*" in
            *labels=*) ;;
            *state=all*)
                # LAG_SCAN_FAIL_AT=<k>: the k-th unlabeled state=all read (a mint scan) fails
                if [ -n "${LAG_SCAN_FAIL_AT:-}" ]; then
                    sn=$(cat "${LAG_SCAN_COUNT:-/nonexistent}" 2>/dev/null || echo 0); sn=$((sn + 1))
                    echo "$sn" > "$LAG_SCAN_COUNT"
                    if [ "$sn" -eq "$LAG_SCAN_FAIL_AT" ]; then echo "gh: HTTP 502: Bad Gateway (canned scan failure)" >&2; exit 1; fi
                fi
                ;;
        esac
        case "$*" in
            *"${LAG_BLIND_Q:-@@none@@}"*)
                # reads for this label query never see Issue LAG_BLIND_NUM (an index that never catches up)
                if [ -f "$st/issues/${LAG_BLIND_NUM:-0}.json" ]; then
                    mv "$st/issues/$LAG_BLIND_NUM.json" "$st/issues/$LAG_BLIND_NUM.blind"
                    "$LAG_REAL_GH" "$@"; rc=$?
                    mv "$st/issues/$LAG_BLIND_NUM.blind" "$st/issues/$LAG_BLIND_NUM.json"
                    exit $rc
                fi
                ;;
        esac
        case "$*" in
            *state=all*)
                n=$(cat "${LAG_HIDE_COUNT:-/nonexistent}" 2>/dev/null || echo 0)
                if [ "$n" -gt 0 ] && [ -f "$st/issues/${LAG_HIDE_NUM:-0}.json" ]; then
                    echo $((n - 1)) > "$LAG_HIDE_COUNT"
                    mv "$st/issues/$LAG_HIDE_NUM.json" "$st/issues/$LAG_HIDE_NUM.hidden"
                    "$LAG_REAL_GH" "$@"; rc=$?
                    mv "$st/issues/$LAG_HIDE_NUM.hidden" "$st/issues/$LAG_HIDE_NUM.json"
                    exit $rc
                fi
                ;;
        esac
        ;;
esac
exec "$LAG_REAL_GH" "$@"
LAGEOF
chmod +x "$lag_bin/gh"
export LAG_REAL_GH="$gh_bin_dir/gh"
claim_subject() { git -C "$iorigin" log -1 --format=%s "refs/maxine-agents/claim/$1" 2>/dev/null; }
issue_labels() { jq -r '.labels | join(",")' "$gh_state_dir/issues/$1.json" 2>/dev/null; }

# --- L1: session A files ZC1; its claim ends as a MINTED tombstone ------------
card_l1="$cards_dir/l1.md"; write_valid_card "$card_l1" "Session A card"
out_a=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZC --file "$card_l1" --kebab session-a --source issues 2>&1)
rc=$?
report "L1: session A files its card (exit 0)" "$rc"
case "$out_a" in
    *"filed ZC1 as a GitHub Issue"*) report "L1: ...as ZC1" 0 ;;
    *) report "L1: ...as ZC1 -- got: $out_a" 1 ;;
esac
a_num=$(printf '%s\n' "$out_a" | sed -n 's/.*ZC1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$a_num" ]; report "L1: stage output names the Issue number (#${a_num:-?})" $?
case "$out_a" in
    *"released ZC1 (minted ${a_num})"*) report "L1: ...and prints 'released ZC1 (minted ${a_num})'" 0 ;;
    *) report "L1: ...and prints 'released ZC1 (minted ${a_num})' -- got: $out_a" 1 ;;
esac
printf '%s' "$(claim_subject ZC1)" | grep -Eq "^released ZC1 by [^ ]+ at [0-9TZ:-]+ \(minted ${a_num}\)\$"
report "L1: claim/ZC1 on origin is the minted tombstone (not deleted)" $?

# --- L2: session B, stale cache AND a lagging label index, still mints ZC2 -----
mkdir -p "$iwork2/.claude"
printf 'backlog\tid:ZC0,state:backlog\n' > "$iwork2/.claude/.issues-ready-cache.tsv"
cache_before=$(cat "$iwork2/.claude/.issues-ready-cache.tsv")
printf '%s' 999 > "$tmp/lag-count"
card_l2="$cards_dir/l2.md"; write_valid_card "$card_l2" "Session B card"
out_b=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$a_num" LAG_HIDE_COUNT="$tmp/lag-count" FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZC --file "$card_l2" --kebab session-b --source issues 2>&1)
rc=$?
report "L2: session B files its card (exit 0)" "$rc"
case "$out_b" in
    *"filed ZC2 as a GitHub Issue"*) report "L2: B gets ZC2 although its scan could not see ZC1's Issue (the minted tombstone is TAKEN)" 0 ;;
    *) report "L2: B gets ZC2 -- got: $out_b" 1 ;;
esac
[ "$(cat "$iwork2/.claude/.issues-ready-cache.tsv")" = "$cache_before" ]
report "L2: B's stale ready cache was neither replayed into the mint nor rewritten" $?
n_zc1=$(grep -l '"id:ZC1"' "$gh_state_dir"/issues/*.json 2>/dev/null | wc -l | tr -d ' ')
n_zc2=$(grep -l '"id:ZC2"' "$gh_state_dir"/issues/*.json 2>/dev/null | wc -l | tr -d ' ')
[ "$n_zc1" = 1 ] && [ "$n_zc2" = 1 ]; report "L2: exactly one Issue per id (ZC1: $n_zc1, ZC2: $n_zc2)" $?
case "$(claim_subject ZC2)" in
    "released ZC2 by "*"(minted "*")") report "L2: ZC2 is a minted tombstone too" 0 ;;
    *) report "L2: ZC2 is a minted tombstone too -- got: $(claim_subject ZC2)" 1 ;;
esac
# --- L3: an ordinary claim on a minted-tombstone id still works ----------------
out=$(cd "$iwork" && "$claim_card" claim ZC1 2>&1); rc=$?
report "L3: an ordinary claim on minted ZC1 exits 0 (the tombstone is free for it)" "$rc"
case "$(claim_subject ZC1)" in
    "claim ZC1 by "*) report "L3: ...and claim/ZC1 is now a live claim" 0 ;;
    *) report "L3: ...and claim/ZC1 is now a live claim -- got: $(claim_subject ZC1)" 1 ;;
esac
(cd "$iwork" && "$claim_card" release ZC1) >/dev/null 2>&1

# --- L4: a failed live read aborts the mint -- no cache fallback ---------------
: > "$tmp/lag-fail"
calls_before=$(grep -c '^issue create' "$gh_state_dir/calls.log" 2>/dev/null || true)
card_l4="$cards_dir/l4.md"; write_valid_card "$card_l4" "Never filed"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_FAIL="$tmp/lag-fail" FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZC --file "$card_l4" --kebab never --source issues 2>&1)
rc=$?
[ "$rc" -ne 0 ]; report "L4: with the Issues API unreachable the mint exits non-zero (rc=$rc)" $?
case "$out" in
    *"cannot enumerate Issues to mint safely"*"never falls back to the cached snapshot"*) report "L4: ...with a message naming the live read" 0 ;;
    *"never falls back to the cached snapshot"*) report "L4: ...with a message naming the live read" 0 ;;
    *) report "L4: ...with a message naming the live read -- got: $out" 1 ;;
esac
calls_after=$(grep -c '^issue create' "$gh_state_dir/calls.log" 2>/dev/null || true)
[ "$calls_before" = "$calls_after" ]; report "L4: ...and nothing was filed" $?
[ -z "$(git -C "$iorigin" for-each-ref 'refs/maxine-agents/claim/ZC3')" ]; report "L4: ...and no claim/ZC3 was taken" $?
[ "$(cat "$iwork2/.claude/.issues-ready-cache.tsv")" = "$cache_before" ]; report "L4: ...and the stale cache was left alone" $?
rm -f "$tmp/lag-fail"

# --- L5: no minted tombstone to stop it (a session without LOOP186, or a reaped ref) and a lagging
# index: both sessions file the same id; the LATER filer yields, re-mints and re-labels its own Issue
card_l5a="$cards_dir/l5a.md"; write_valid_card "$card_l5a" "First filer"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZD --file "$card_l5a" --kebab first --source issues 2>&1)
d_first=$(printf '%s\n' "$out" | sed -n 's/.*ZD1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$d_first" ]; report "L5: fixture: the first filer holds ZD1 as issue #${d_first:-?}" $?
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZD1   # the ref guard is gone
printf '%s' 2 > "$tmp/lag-count"   # B's scan and its create-or-update lookup both miss the first filer's Issue
card_l5b="$cards_dir/l5b.md"; write_valid_card "$card_l5b" "Second filer"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$d_first" LAG_HIDE_COUNT="$tmp/lag-count" \
    FILE_CARD_VISIBILITY_DELAY=0 FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZD --file "$card_l5b" --kebab second --source issues 2>&1)
rc=$?
report "L5: the second filer exits 0" "$rc"
case "$out" in
    *"id collision: ZD1 is also on issue #${d_first}"*) report "L5: ...reporting the collision" 0 ;;
    *) report "L5: ...reporting the collision -- got: $out" 1 ;;
esac
case "$out" in
    *"filed ZD2 as a GitHub Issue"*) report "L5: ...and ends up as ZD2" 0 ;;
    *) report "L5: ...and ends up as ZD2 -- got: $out" 1 ;;
esac
d_second=$((d_first + 1))
case ",$(issue_labels "$d_first")," in
    *,id:ZD1,*) report "L5: the first filer's Issue #${d_first} keeps id:ZD1" 0 ;;
    *) report "L5: the first filer's Issue #${d_first} keeps id:ZD1 -- labels: $(issue_labels "$d_first")" 1 ;;
esac
case ",$(issue_labels "$d_second")," in
    *,id:ZD2,*) case ",$(issue_labels "$d_second")," in *,id:ZD1,*) report "L5: the yielding Issue #${d_second} dropped id:ZD1" 1 ;; *) report "L5: the yielding Issue #${d_second} is re-labeled id:ZD2 (and lost id:ZD1)" 0 ;; esac ;;
    *) report "L5: the yielding Issue #${d_second} is re-labeled id:ZD2 -- labels: $(issue_labels "$d_second")" 1 ;;
esac
case "$(claim_subject ZD1)" in
    *"(minted ${d_first})") report "L5: claim/ZD1 is reserved for the Issue that kept it (minted ${d_first})" 0 ;;
    *) report "L5: claim/ZD1 is reserved for the Issue that kept it -- got: $(claim_subject ZD1)" 1 ;;
esac
case "$(claim_subject ZD2)" in
    *"(minted ${d_second})") report "L5: claim/ZD2 is the minted tombstone of the yielding Issue" 0 ;;
    *) report "L5: claim/ZD2 is the minted tombstone of the yielding Issue -- got: $(claim_subject ZD2)" 1 ;;
esac
n_zd1=$(grep -l '"id:ZD1"' "$gh_state_dir"/issues/*.json 2>/dev/null | wc -l | tr -d ' ')
[ "$n_zd1" = 1 ]; report "L5: exactly one Issue carries id:ZD1 now" $?

# --- L6: the same collision, but the re-label (gh issue edit) fails: the winner's id must not be
# left a live claim of this exited session, and the new id must not be released plainly
card_l6a="$cards_dir/l6a.md"; write_valid_card "$card_l6a" "First filer E"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZE --file "$card_l6a" --kebab first --source issues 2>&1)
e_first=$(printf '%s\n' "$out" | sed -n 's/.*ZE1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$e_first" ]; report "L6: fixture: the first filer holds ZE1 as issue #${e_first:-?}" $?
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZE1
printf '%s' 2 > "$tmp/lag-count"
: > "$tmp/lag-edit-fail"
card_l6b="$cards_dir/l6b.md"; write_valid_card "$card_l6b" "Second filer E"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$e_first" LAG_HIDE_COUNT="$tmp/lag-count" LAG_EDIT_FAIL="$tmp/lag-edit-fail" TMPDIR="$tmp/ktmp" \
    FILE_CARD_VISIBILITY_DELAY=0 FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZE --file "$card_l6b" --kebab second --source issues 2>&1)
rc=$?
[ "$rc" -ne 0 ]; report "L6: the second filer fails when the re-label fails (rc=$rc)" $?
case "$out" in
    *"could not re-label issue"*) report "L6: ...saying so" 0 ;;
    *) report "L6: ...saying so -- got: $out" 1 ;;
esac
case "$(claim_subject ZE1)" in
    "released ZE1 by "*"(minted ${e_first})") report "L6: claim/ZE1 is the winner's minted tombstone, not a live claim" 0 ;;
    *) report "L6: claim/ZE1 is the winner's minted tombstone -- got: $(claim_subject ZE1)" 1 ;;
esac
out=$(cd "$iwork" && "$claim_card" claim ZE1 2>&1); rc=$?
report "L6: an ordinary claim on ZE1 (the winner's real card) is not lost to a dead session" "$rc"
(cd "$iwork" && "$claim_card" release ZE1) >/dev/null 2>&1
case "$(claim_subject ZE2)" in
    "claim ZE2 "*) report "L6: claim/ZE2 is not left a live claim" 1 ;;
    *) report "L6: claim/ZE2 is not left a live claim" 0 ;;
esac
rm -f "$tmp/lag-edit-fail"
# the re-label failure path leaves no card copy behind (it is kept only for the "not re-staging" die)
ls "$tmp"/ktmp/file-card-kept-* >/dev/null 2>&1; [ $? -ne 0 ]
report "L6: ...and leaves no card copy behind" $?

# --- L7: the re-label works but the index never shows the Issue under its new label: the "not
# re-staging" die. Both claims end minted, the card copy is kept and named, the Issue has the new label
card_l7a="$cards_dir/l7a.md"; write_valid_card "$card_l7a" "First filer F"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZF --file "$card_l7a" --kebab first --source issues 2>&1)
f_first=$(printf '%s\n' "$out" | sed -n 's/.*ZF1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$f_first" ]; report "L7: fixture: the first filer holds ZF1 as issue #${f_first:-?}" $?
f_second=$((f_first + 1))
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZF1
printf '%s' 2 > "$tmp/lag-count"
card_l7b="$cards_dir/l7b.md"; write_valid_card "$card_l7b" "Second filer F"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$f_first" LAG_HIDE_COUNT="$tmp/lag-count" \
    TMPDIR="$tmp/ktmp" LAG_BLIND_NUM="$f_second" LAG_BLIND_Q='labels=id%3AZF2' \
    FILE_CARD_VISIBILITY_RETRIES=2 FILE_CARD_VISIBILITY_DELAY=0 FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZF --file "$card_l7b" --kebab second --source issues 2>&1)
rc=$?
[ "$rc" -ne 0 ]; report "L7: the second filer dies when the index never shows the re-label (rc=$rc)" $?
case "$out" in
    *"not re-staging"*) report "L7: ...with the 'not re-staging' message" 0 ;;
    *) report "L7: ...with the 'not re-staging' message -- got: $out" 1 ;;
esac
l7_kept=$(printf '%s\n' "$out" | sed -n 's/.*the card copy is kept at \([^;]*\);.*/\1/p' | head -1)
[ -n "$l7_kept" ] && [ -f "$l7_kept" ]; report "L7: ...the hint names a kept card copy that exists (${l7_kept:-none})" $?
grep -qx 'id: ZF2' "$l7_kept" 2>/dev/null; report "L7: ...carrying the NEW id" $?
rm -f "$l7_kept"
case "$(claim_subject ZF1)" in
    "released ZF1 by "*"(minted ${f_first})") report "L7: claim/ZF1 ends (minted ${f_first})" 0 ;;
    *) report "L7: claim/ZF1 ends (minted ${f_first}) -- got: $(claim_subject ZF1)" 1 ;;
esac
case "$(claim_subject ZF2)" in
    "released ZF2 by "*"(minted ${f_second})") report "L7: claim/ZF2 ends (minted ${f_second})" 0 ;;
    *) report "L7: claim/ZF2 ends (minted ${f_second}) -- got: $(claim_subject ZF2)" 1 ;;
esac
case ",$(issue_labels "$f_second")," in
    *,id:ZF2,*) report "L7: the Issue carries the new label id:ZF2" 0 ;;
    *) report "L7: the Issue carries the new label id:ZF2 -- labels: $(issue_labels "$f_second")" 1 ;;
esac

# --- L8: the collision re-mint cannot claim ANY id (a rival holds the next one live, one retry): it
# must fail loudly, leave its Issue labeled with the id it filed under, and never "re-label" to the old id
card_l8a="$cards_dir/l8a.md"; write_valid_card "$card_l8a" "First filer H"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZH --file "$card_l8a" --kebab first --source issues 2>&1)
h_first=$(printf '%s\n' "$out" | sed -n 's/.*ZH1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$h_first" ]; report "L8: fixture: the first filer holds ZH1 as issue #${h_first:-?}" $?
h_second=$((h_first + 1))
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZH1
h_tree=$(git -C "$iorigin" hash-object -w -t tree /dev/null)
h_rival=$(git -C "$iorigin" commit-tree "$h_tree" -m "claim ZH2 by rival-host/rival-user/rival-sid at $(date -u +%FT%TZ) (lease 6h)")
git -C "$iorigin" update-ref refs/maxine-agents/claim/ZH2 "$h_rival"
printf '%s' 2 > "$tmp/lag-count"
card_l8b="$cards_dir/l8b.md"; write_valid_card "$card_l8b" "Second filer H"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$h_first" LAG_HIDE_COUNT="$tmp/lag-count" \
    FILE_CARD_VISIBILITY_DELAY=0 FILE_CARD_MAX_RETRIES=1 \
    "$file_card" --origin selftest --prefix ZH --file "$card_l8b" --kebab second --source issues 2>&1)
rc=$?
[ "$rc" -ne 0 ]; report "L8: the second filer fails (rc=$rc)" $?
case "$out" in
    *"could not claim an ID"*) report "L8: ...with 'could not claim an ID'" 0 ;;
    *) report "L8: ...with 'could not claim an ID' -- got: $out" 1 ;;
esac
case "$out" in
    *"issue #${h_second} still carries id:ZH1, shared with #${h_first}"*) report "L8: ...naming issue #${h_second} and the shared id:ZH1 (#${h_first})" 0 ;;
    *) report "L8: ...naming issue #${h_second} and the shared id:ZH1 (#${h_first}) -- got: $out" 1 ;;
esac
case "$out" in
    *"re-labeled"*) report "L8: ...and never claims to have re-labeled anything" 1 ;;
    *) report "L8: ...and never claims to have re-labeled anything" 0 ;;
esac
case ",$(issue_labels "$h_second")," in
    *,id:ZH1,*) report "L8: its Issue #${h_second} still carries id:ZH1" 0 ;;
    *) report "L8: its Issue #${h_second} still carries id:ZH1 -- labels: $(issue_labels "$h_second")" 1 ;;
esac
case "$(claim_subject ZH1)" in
    "released ZH1 by "*"(minted ${h_first})") report "L8: claim/ZH1 ends (minted ${h_first})" 0 ;;
    *) report "L8: claim/ZH1 ends (minted ${h_first}) -- got: $(claim_subject ZH1)" 1 ;;
esac
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZH2

# --- L9: the re-mint's scan fails after the old id was handed off: the exit trap must not release
# (delete) the winner's minted tombstone
card_l9a="$cards_dir/l9a.md"; write_valid_card "$card_l9a" "First filer G"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZG --file "$card_l9a" --kebab first --source issues 2>&1)
g_first=$(printf '%s\n' "$out" | sed -n 's/.*ZG1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$g_first" ]; report "L9: fixture: the first filer holds ZG1 as issue #${g_first:-?}" $?
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZG1
printf '%s' 2 > "$tmp/lag-count"; rm -f "$tmp/lag-scan-count"
card_l9b="$cards_dir/l9b.md"; write_valid_card "$card_l9b" "Second filer G"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$g_first" LAG_HIDE_COUNT="$tmp/lag-count" \
    LAG_SCAN_FAIL_AT=2 LAG_SCAN_COUNT="$tmp/lag-scan-count" FILE_CARD_VISIBILITY_DELAY=0 FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZG --file "$card_l9b" --kebab second --source issues 2>&1)
rc=$?
[ "$rc" -ne 0 ]; report "L9: the second filer fails when the re-mint scan fails (rc=$rc)" $?
case "$(claim_subject ZG1)" in
    "released ZG1 by "*"(minted ${g_first})") report "L9: claim/ZG1 still ends (minted ${g_first}) after the exit trap" 0 ;;
    *) report "L9: claim/ZG1 still ends (minted ${g_first}) -- got: $(claim_subject ZG1)" 1 ;;
esac

# --- L10: a SECOND collision round dies between its mint and its re-label. Round 1 (ZJ1 vs the first
# filer #j_first) re-labels us to ZJ2; then a rival label lands on #j_first (ZJ2, a lower number), so
# round 2 mints ZJ3 and its re-label is refused. ZJ3 never reached our Issue: the exit trap must not
# write "released ZJ3 (minted <our issue>)" -- that would tombstone an id our Issue does not carry.
card_l10a="$cards_dir/l10a.md"; write_valid_card "$card_l10a" "First filer J"
out=$(cd "$iwork" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix ZJ --file "$card_l10a" --kebab first --source issues 2>&1)
j_first=$(printf '%s\n' "$out" | sed -n 's/.*ZJ1 -> issues (state:backlog, created #\([0-9]*\))$/\1/p' | tail -1)
[ -n "$j_first" ]; report "L10: fixture: the first filer holds ZJ1 as issue #${j_first:-?}" $?
j_second=$((j_first + 1))
git -C "$iorigin" update-ref -d refs/maxine-agents/claim/ZJ1
printf '%s' 2 > "$tmp/lag-count"
rm -f "$gh_state_dir/late-done"
card_l10b="$cards_dir/l10b.md"; write_valid_card "$card_l10b" "Second filer J"
out=$(cd "$iwork2" && PATH="$lag_bin:$PATH" LAG_HIDE_NUM="$j_first" LAG_HIDE_COUNT="$tmp/lag-count" \
    LAG_LATE_NUM="$j_first" LAG_LATE_LABEL=id:ZJ2 LAG_EDIT_FAIL_Q=id:ZJ3 TMPDIR="$tmp/ktmp" \
    FILE_CARD_VISIBILITY_DELAY=0 FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix ZJ --file "$card_l10b" --kebab second --source issues 2>&1)
rc=$?
[ "$rc" -ne 0 ]; report "L10: the second filer dies in its second collision round (rc=$rc)" $?
case "$out" in
    *"id collision: ZJ2 is also on issue #${j_first}"*) report "L10: ...after a second collision round on ZJ2" 0 ;;
    *) report "L10: ...after a second collision round on ZJ2 -- got: $out" 1 ;;
esac
case "$out" in
    *"could not re-label issue #${j_second} from id:ZJ2 to id:ZJ3"*) report "L10: ...refused at the round-2 re-label" 0 ;;
    *) report "L10: ...refused at the round-2 re-label -- got: $out" 1 ;;
esac
l10_zj3=$(claim_subject ZJ3)
case "$l10_zj3" in
    *"(minted "*) report "L10: claim/ZJ3 is NOT a minted tombstone for our Issue #${j_second} (the id was never put on it) -- got: ${l10_zj3}" 1 ;;
    *) report "L10: claim/ZJ3 is freed, not tombstoned (the id was never put on our Issue)" 0 ;;
esac
l10_labels=$(issue_labels "$j_second")
case ",${l10_labels}," in
    *,id:ZJ2,*) report "L10: our Issue #${j_second} still carries id:ZJ2 (the re-label never landed)" 0 ;;
    *) report "L10: our Issue #${j_second} still carries id:ZJ2 -- labels: ${l10_labels}" 1 ;;
esac

# =============================================================================
# THE ORIGIN AND THE REVIEW DOOR: a tracker, telemetry log and repository of their own.
# =============================================================================
plugin_root="$repo_root/plugins/maxine-agents"
review_stamp="$plugin_root/scripts/review-stamp.sh"
gwork=$(make_kanban_repo door issues)
gstate="$tmp/gh-state-door"
make_fake_gh "$tmp/gh-bin-door" "$gstate" >/dev/null
glog="$tmp/door-telemetry.jsonl"
gcard="$cards_dir/door.md"; write_valid_card "$gcard" "Door card"
sed 's/^kind: chore$/kind: fix/' "$gcard" > "$gcard.tmp" && mv "$gcard.tmp" "$gcard"

# door_config <findingDoor value, or - for none> [review.maxRounds]
door_config() {
    local door=""
    [ "$1" = "-" ] || door="\"findingDoor\":\"$1\","
    printf '{"kanban":{"source":"issues"},"cardPrefixes":["FIX"],"review":{%s"maxRounds":%s}}' "$door" "${2:-3}" > "$gwork/.claude/maxine-agents.json"
}
# door_file <file-card args...> -- files $gcard; sets out, rc, the Issue made (gnum, empty for none), its labels and the telemetry
# rows of the call; gsame is 0 when the call wrote nothing at all: no gh call that writes, no claim ref
door_file() {
    local before after
    before=$(cat "$gstate/issue-counter"); : > "$glog"; : > "$gstate/calls.log"
    refs_before=$(git -C "$tmp/door-origin.git" for-each-ref)
    out=$(cd "$gwork" && LOOP_TELEMETRY_LOG="${door_log:-$glog}" FAKE_GH_STATE_DIR="$gstate" FILE_CARD_VISIBILITY_DELAY=0 \
        "$file_card" --prefix FIX --file "$gcard" "$@" 2>&1); rc=$?
    after=$(cat "$gstate/issue-counter"); gnum=""; glabels=""
    if [ "$after" != "$before" ]; then
        gnum="$after"; glabels=",$(jq -r '.labels | join(",")' "$gstate/issues/$gnum.json"),"
    fi
    gsame=1
    [ -z "$gnum" ] && [ "$refs_before" = "$(git -C "$tmp/door-origin.git" for-each-ref)" ] \
        && ! grep -qE '^(issue (create|edit|close|reopen)|label create)' "$gstate/calls.log" && gsame=0
    return 0
}
has() { case "$1" in (*"$2"*) return 0 ;; esac; return 1; }
door_rows() { grep -c '"event":"card_door"' "$glog" || true; }
# answered <answer> -- exactly one telemetry row, with this answer
answered() { [ "$(door_rows)" = 1 ] && grep -q "\"event\":\"card_door\",\"answer\":\"$1\"" "$glog"; }

# the card the findings are found in, and one reviewed commit
jq -n '{title:"The reviewed card", body:"x", labels:["id:LOOP7","state:review"], state:"open"}' > "$gstate/issues/1.json"
echo 1 > "$gstate/issue-counter"
printf 'a\n' > "$gwork/a.txt"
git -C "$gwork" add -- a.txt && git -C "$gwork" commit -q -m "a change"
ghead=$(git -C "$gwork" rev-parse HEAD); gh7=$(printf '%s' "$ghead" | cut -c1-7)
# door_stamp <card> -- a security report with every heading, stamped at the reviewed commit
door_stamp() {
    {
        printf '## review-security -- %s @ %s\nVerdict: BLOCK\n' "$1" "$gh7"
        printf '### Blockers\n- B1 the key is lost -- a.txt:1 -- Proof: ran it -- Fix: keep it\n'
        printf '### Important\n- I1 a wrong message -- a.txt:1 -- Proof: ran it -- Fix: right it\n- O2 an old-looking id -- a.txt:1 -- Proof: ran it -- Fix: right it\n'
        printf '### Older faults\n- O1 an old loss of data, a Blocker by its words -- a.txt:1 -- Proof: ran it -- Fix: keep it\n'
        printf '### Notes (max 5)\n- N1 a critical Blocker, by its words only\n  - N3 is nested text\nCounted: 1 notes total, 0 unproven observations dropped\n'
    } > "$tmp/door-report.md"
    (cd "$gwork" && FAKE_GH_STATE_DIR="$gstate" "$review_stamp" write --head "$ghead" --base "$ghead~1" --card "$1" --pass "security=$tmp/door-report.md") > "$tmp/door-stamp.out" 2>&1 \
        || report "door fixture: the stamp is written -- $(cat "$tmp/door-stamp.out")" 1
}
door_stamp LOOP7
saved="$gwork/.claude/.pr-checks/reviews/$ghead-security.md"
f_older="security:O1@$gh7"; f_note="security:N1@$gh7"; f_blocker="security:B1@$gh7"; f_important="security:I1@$gh7"

# --- G1: no origin, no card, in every mode, before anything is written
for m in - block off; do
    door_config "$m"; door_file
    [ "$rc" -ne 0 ] && [ "$gsame" -eq 0 ]; report "G1: findingDoor $m: a card without an origin is refused and nothing is written (rc=$rc)" $?
done
has "$out" "--origin" && has "$out" "review" && has "$out" "friction" && has "$out" "owner"
report "G1: ...the message lists the usual values -- $out" $?
answered refused; report "G1: ...and the refusal is one telemetry row" $?

# --- G2: block mode, one row per heading; the heading decides, not the letter and not the words
door_config block
door_file --origin review --finding "$f_older"
[ "$rc" -eq 0 ] && [ -n "$gnum" ] && has "$glabels" ",origin:review," && ! has "$glabels" ",door:" && answered filed
report "G2: an older fault is filed without a mark (rc=$rc, labels $glabels)" $?
has "$glabels" ",found-in:LOOP7,"; report "G2: ...and says in which card it was found, from the saved report" $?
older_num="$gnum"
jq -r .body "$gstate/issues/${gnum:-0}.json" 2>/dev/null | grep -qF -- "$f_older"; report "G2: ...and names the finding: pass, id and commit" $?
door_file --origin review --finding "$f_note"
[ "$rc" -ne 0 ] && [ "$gsame" -eq 0 ] && has "$out" "the pull request holds its text" && answered refused
report "G2: a Note is refused, nothing is written, and the message says where its text is -- $out" $?
for f in "$f_blocker" "$f_important" "security:O2@$gh7"; do
    door_file --origin pre-pr-review --finding "$f"
    [ "$rc" -ne 0 ] && [ "$gsame" -eq 0 ] && has "$out" "fix it in this change" && answered refused
    report "G2: $f is refused while a round is left, and nothing is written -- $out" $?
done
door_file --origin review
[ "$rc" -ne 0 ] && [ "$gsame" -eq 0 ] && has "$out" "--finding" && answered refused
report "G2: a card from a review that names no finding is refused -- $out" $?
door_config block 1
for f in "$f_blocker" "$f_important"; do
    door_file --origin review --finding "$f"
    [ "$rc" -eq 0 ] && [ -n "$gnum" ] && ! has "$glabels" ",door:" && answered filed
    report "G2: $f is filed once no round is left (rc=$rc, labels $glabels)" $?
done
door_file --origin review --finding "$f_note"
[ "$rc" -ne 0 ] && has "$out" "the pull request holds its text"; report "G2: a Note is refused at the cap too" $?

# --- G3: a finding that cannot be looked up is filed and marked
door_config block
# unresolved <name> <finding>
unresolved() {
    door_file --origin review --finding "$2"
    [ "$rc" -eq 0 ] && has "$glabels" ",door:unresolved," && ! has "$glabels" ",door:override," && answered unresolved
    report "G3: $1: filed and marked door:unresolved (rc=$rc, labels $glabels)" $?
}
unresolved "no stamp for the commit" "security:O1@0123456789"
unresolved "the pass did not run" "spec:O1@$gh7"
unresolved "the report holds no such id" "security:O9@$gh7"
unresolved "an id in the text of another item is no item" "security:N3@$gh7"
cp "$saved" "$tmp/saved.md"
printf 'one more line\n' >> "$saved"
unresolved "the report does not match the stamp's checksum" "$f_note"
rm -f "$saved"
unresolved "the report is gone" "$f_note"
[ -n "$gnum" ] && ! has "$glabels" ",found-in:"; report "G3: ...and no card is guessed for found-in" $?
unresolved_num="$gnum"
cp "$tmp/saved.md" "$saved"

# --- G4: a refusal is overridden with a reason, which is text and nothing else
reason='the $(touch "'"$tmp"'/door-ran") `id` %s %n case'
door_file --origin review --finding "$f_note" --override "$reason"
[ "$rc" -eq 0 ] && has "$glabels" ",door:override," && answered overridden
report "G4: an overridden refusal is filed and marked door:override (rc=$rc, labels $glabels)" $?
jq -r .body "$gstate/issues/${gnum:-0}.json" 2>/dev/null | grep -qF -- "$reason" && [ ! -e "$tmp/door-ran" ]
report "G4: ...and the card holds the reason word for word" $?
door_file --origin review --finding "$f_older" --override "not needed"
[ "$rc" -eq 0 ] && ! has "$glabels" ",door:" && answered filed; report "G4: an override that nothing needed leaves no mark" $?

# --- G5: report (the default) files what block refuses, says so, and records it; off says nothing; another value is named
for m in - report banana; do
    door_config "$m"
    for f in "$f_note:the pull request holds its text" "$f_blocker:fix it in this change"; do
        door_file --origin review --finding "${f%:*}"
        [ "$rc" -eq 0 ] && [ -n "$gnum" ] && has "$out" "${f##*:}" && ! has "$glabels" ",door:" && answered refused
        report "G5: findingDoor $m: ${f%:*} is filed, the refusal is printed and recorded (rc=$rc, labels $glabels)" $?
    done
done
has "$out" "banana"; report "G5: ...and the unknown value is named -- $out" $?
door_config report; door_file --origin pre-pr-review
[ "$rc" -eq 0 ] && has "$out" "--finding" && answered refused; report "G5: report: a card that names no finding is filed as before, and said" $?
door_config off; door_file --origin review --finding "$f_note"
[ "$rc" -eq 0 ] && ! has "$out" "pull request" && [ "$(door_rows)" = 0 ] && has "$glabels" ",found-in:LOOP7,"
report "G5: off: the card is filed, nothing is judged, found-in stays (labels $glabels)" $?

# --- G6: found-in for the other origins
door_config block
door_file --origin harvest --found-in LOOP7
[ "$rc" -eq 0 ] && has "$glabels" ",found-in:LOOP7," && has "$glabels" ",origin:harvest,"; report "G6: --found-in is a label (labels $glabels)" $?
door_file --origin harvest
[ "$rc" -eq 0 ] && ! has "$glabels" ",found-in:" && [ "$(door_rows)" = 0 ]; report "G6: a card without one is filed as before" $?
for id in 'LOOP8:the tracker holds no such card' 'loop7:the tracker holds no such card' 'LOOP7,door=x:must be a card id' 'LOOP7 x:must be a card id'; do
    door_file --origin harvest --found-in "${id%%:*}"
    [ "$rc" -ne 0 ] && [ "$gsame" -eq 0 ] && has "$out" "${id#*:}"; report "G6: --found-in '${id%%:*}' is refused and nothing is written -- $out" $?
done
door_stamp "an uncarded change"
door_file --origin review --finding "$f_older"
[ "$rc" -eq 0 ] && ! has "$glabels" ",found-in:"; report "G6: a report on no card gives no found-in label, and its finding is filed (labels $glabels)" $?

# --- G7: a telemetry log that cannot be written changes no answer
door_stamp LOOP7
door_log="$tmp/no-such-file/x"; : > "$tmp/no-such-file"
door_file --origin review --finding "$f_note"; [ "$rc" -ne 0 ] && [ "$gsame" -eq 0 ] && has "$out" "the pull request holds its text"; report "G7: without a telemetry log a Note is still refused" $?
door_file --origin review --finding "$f_older"; [ "$rc" -eq 0 ] && [ -n "$gnum" ]; report "G7: ...and an older fault still filed" $?
door_log=""

# --- G8: the reader of the labels (progress-data.sh) understands the cards made above
drift_jq=$(sed -n "s/^_PD_DRIFT_JQ='\(.*\)'\$/\1/p" "$plugin_root/scripts/progress-data.sh")
drift_row() { jq -r "{number: $1, created_at: \"t\", closed_at: null, labels: [.labels[] | {name: .}]} | $drift_jq" "$gstate/issues/$1.json" | cut -f4-6 | tr '\t' ' '; }
older_row=$(drift_row "$older_num"); unresolved_row=$(drift_row "$unresolved_num")   # found in, past the door, kind fix
[ -n "$drift_jq" ] && [ "$older_row" = "LOOP7 0 1" ]; report "G8: progress-data.sh reads the older fault's card as found in LOOP7, not past the door ($older_row)" $?
[ "$unresolved_row" = "- 1 1" ]; report "G8: ...and the unresolved one as past the door ($unresolved_row)" $?

# --- G9: every shipped call of file-card names an origin, on its line or the next one
callers=$(cd "$plugin_root" && awk '
    FNR == 1 { if (held != "") print held; held = "" }
    held != "" { if ($0 !~ /--origin/) print held; held = "" }
    /file-card(\.sh"?)?`? (--(prefix|id|file) |\\$)|via `\/maxine-agents:file-card/ && !/^#/ && !/--origin/ && FILENAME != "scripts/file-card.sh" { held = FILENAME ":" FNR ": " $0 }
    END { if (held != "") print held }' scripts/*.sh commands/*.md README.md)
[ -z "$callers" ]; report "G9: every shipped call of file-card names an origin -- without one: $callers" $?

# --- G10: the default may stay "report" until 2027-02-01; then the rule is switched on or removed
# door_overdue <today> <default>
door_overdue() { [ "$2" = report ] && [ "$1" \> 2027-02-01 ]; }
door_overdue 2027-02-02 report && ! door_overdue 2027-02-01 report && ! door_overdue 2027-02-02 block; report "G10: the deadline is 2027-02-01, and only for report" $?
door_default=$(jq -r '.review.findingDoor' "$plugin_root/defaults.json")
case "$door_default" in (report|block|off) report "G10: defaults.json holds review.findingDoor ($door_default)" 0 ;; (*) report "G10: defaults.json holds review.findingDoor (got $door_default)" 1 ;; esac
! door_overdue "$(date -u +%Y-%m-%d)" "$door_default"
report "G10: review.findingDoor is still \"report\" after 2027-02-01: read the card_door rows, then switch the rule on (\"block\") or remove it" $?

# =============================================================================
# REFS MODE (AR-16/LOOP62): the refs_all_card_ids mint-enumeration arm +
# fail-closed die. A dedicated fake gh (fresh bin/state, PATH-prefixed only
# for these calls) is a zero-gh tripwire distinct from the ISSUES MODE
# section above -- its calls.log is asserted empty from a clean start.
# =============================================================================
rwork=$(make_kanban_repo refs refs)
rgh_bin="$tmp/gh-bin-refs"; rgh_state="$tmp/gh-state-refs"
make_fake_gh "$rgh_bin" "$rgh_state" >/dev/null

# --- T9: first refs-mode mint (no prior card refs) --------------------------
card10="$cards_dir/card10.md"
write_valid_card "$card10" "Refs first card"
out=$(cd "$rwork" && FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix FIX --file "$card10" --kebab refs-first --source refs 2>&1)
rc=$?
report "T9: refs-mode filing exits 0" "$rc"
case "$out" in
    *FIX1*) report "T9: mints FIX1 (no prior card refs)" 0 ;;
    *) report "T9: mints FIX1 (no prior card refs) -- got: $out" 1 ;;
esac
if [ ! -e "$rwork/kanban/backlog/FIX1-refs-first.md" ]; then
    report "T9: no local kanban/backlog/ file written in refs mode" 0
else
    report "T9: no local kanban/backlog/ file written in refs mode" 1
fi
show_out=$(cd "$rwork" && "$kanban_sh" show FIX1 --source=refs 2>/dev/null)
case "$show_out" in
    *"Refs first card"*) report "T9: the minted card ref's payload carries the authored title" 0 ;;
    *) report "T9: the minted card ref's payload carries the authored title -- got: $show_out" 1 ;;
esac
if (cd "$rwork" && "$claim_card" check FIX1 >/dev/null 2>&1); then
    report "T9: claim/FIX1 was released after refs filing" 1
else
    report "T9: claim/FIX1 was released after refs filing" 0
fi

# --- T10: mint sees ids already on the tracker (next free id, not always 1) -
cat > "$tmp/FIX5-existing-refs.md" <<'CARD'
---
id: FIX5
epic: tooling
depends_on: []
gate: ""
requires: []
model: sonnet
---

# FIX5 -- Existing refs card
CARD
(cd "$rwork" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" \
    "$kanban_sh" stage "$tmp/FIX5-existing-refs.md" backlog --source=refs) >/dev/null 2>&1

card11="$cards_dir/card11.md"
write_valid_card "$card11" "Refs second card"
out=$(cd "$rwork" && FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix FIX --file "$card11" --kebab refs-second --source refs 2>&1)
case "$out" in
    *FIX6*) report "T10: mints FIX6 given FIX1 (own) + FIX5 (planted card ref) existing" 0 ;;
    *) report "T10: mints FIX6 given FIX1 (own) + FIX5 (planted card ref) existing -- got: $out" 1 ;;
esac

# --- T11: fail-closed die when the tracker remote is unreachable -----------
# refs_all_card_ids's enumeration must fail LOUD, before any claim/mint is
# attempted -- never silently guess (which would risk a mint colliding with
# an id the unreachable tracker already holds).
printf '{"kanban":{"source":"refs"},"cardPrefixes":["FIX"],"tracker":{"remote":"%s"}}\n' \
    "$tmp/nonexistent-tracker.git" > "$rwork/.claude/maxine-agents.json"
card12="$cards_dir/card12.md"
write_valid_card "$card12" "Refs card that must not mint"
out=$(cd "$rwork" && FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix FIX --file "$card12" --kebab refs-blocked --source refs 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
    report "T11: unreachable tracker.remote fails closed (non-zero exit)" 0
else
    report "T11: unreachable tracker.remote must fail closed -- got rc=0, out: $out" 1
fi
case "$out" in
    *"cannot enumerate card refs to mint safely"*) report "T11: the die names the fail-closed enumeration guard" 0 ;;
    *) report "T11: the die names the fail-closed enumeration guard -- got: $out" 1 ;;
esac

# Restore the real tracker and confirm no duplicate/gap: the mint resumes at
# FIX7, proving the failed attempt above never silently burned or reused an
# id (it never got far enough to claim anything).
printf '{"kanban":{"source":"refs"},"cardPrefixes":["FIX"]}' > "$rwork/.claude/maxine-agents.json"
card13="$cards_dir/card13.md"
write_valid_card "$card13" "Refs card after recovery"
out=$(cd "$rwork" && FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" FILE_CARD_MAX_RETRIES=5 \
    "$file_card" --origin selftest --prefix FIX --file "$card13" --kebab refs-recovered --source refs 2>&1)
case "$out" in
    *FIX7*) report "T11: after the tracker recovers, the mint resumes at FIX7 (no duplicate/gap from the failed attempt)" 0 ;;
    *) report "T11: after the tracker recovers, the mint resumes at FIX7 -- got: $out" 1 ;;
esac

if [ -s "$rgh_state/calls.log" ]; then
    report "refs mode: fake-gh calls.log stays EMPTY (no refs path shells out to gh)" 1
else
    report "refs mode: fake-gh calls.log stays EMPTY (no refs path shells out to gh)" 0
fi

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-file-card: ok (all checks passed)"
    exit 0
fi
echo "check-file-card: $fail check(s) failed" >&2
exit 1
