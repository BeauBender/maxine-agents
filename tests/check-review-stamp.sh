#!/bin/bash
# tests/check-review-stamp.sh -- selftest for plugins/maxine-agents/scripts/review-stamp.sh
# (LOOP128): write / amend / check / show against hermetic fixture repos.
# Also the selftest of plugins/maxine-agents/lib/doc-only.sh (devloop_is_doc_only_diff),
# which `check` uses for the doc-only-ancestor grace (cases "doc-only commit").
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
rs="$repo_root/plugins/maxine-agents/scripts/review-stamp.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-review-stamp-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

# no fixture call may leave the machine: a gh shim answers every call for the whole test, and no repository override leaks in
unset KANBAN_ISSUES_REPO MAXINE_AGENTS_PR_REPO
mkdir -p "$tmp/ghbin" "$tmp/ghstate"
cat > "$tmp/ghbin/gh" <<'GHSHIM'
#!/bin/bash
printf '%s\n' "$*" >> "${GH_LOG:-/dev/null}"
[ -z "${GH_HANG:-}" ] || sleep "$GH_HANG"
[ -z "${GH_FAIL:-}" ] || { echo "gh: HTTP 502" >&2; exit 1; }
case "$*" in
    *"-X PATCH"*)
        for a in "$@"; do
            case "$a" in body=@*) f="${a#body=@}" ;; repos/*/pulls/*) n="${a##*/}" ;; esac
        done
        cp "$f" "${GH_STATE:?}/body-$n"
        echo "$n" ;;
    *"repos/{owner}/{repo}"*) echo "https://github.com/o/r" ;;
    *"pulls?"*)
        while [ $# -gt 0 ]; do case "$1" in --jq) q="$2"; shift 2 ;; *) shift ;; esac; done
        [ -f "${GH_STATE:?}/pulls.json" ] || exit 1
        jq -r "$q" "$GH_STATE/pulls.json" ;;
    *"pulls/"*)
        for a in "$@"; do case "$a" in repos/*/pulls/*) n="${a##*/}" ;; esac; done
        [ -f "${GH_STATE:?}/body-$n" ] && cat "$GH_STATE/body-$n"
        printf '\n' ;;
    *) exit 1 ;;
esac
GHSHIM
chmod +x "$tmp/ghbin/gh"
PATH="$tmp/ghbin:$PATH"
export GH_LOG="$tmp/gh.log" GH_STATE="$tmp/ghstate"
: > "$GH_LOG"

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
t() { [ "$1" = "$2" ] && echo 0 || echo 1; }   # t <got> <want>
has() { case "$1" in *"$2"*) echo 0 ;; *) echo 1 ;; esac; }

[ -x "$rs" ] || report "review-stamp.sh is executable" 1

work="$tmp/work"
make_fixture_repo "$work" '{"enabled": true}'
cd "$work" || exit 1
commit_file() { # <path> <content> <msg>
    mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"
    git add "$1"; git commit -q -m "$3"
}
commit_file src/a.c "int a;" "code a"
H1=$(git rev-parse HEAD); S1=$(printf '%s' "$H1" | cut -c1-7)
BASE=$(git rev-parse HEAD~1)

# mkreport <file> <pass> <head7> <verdict> [blockers] [important-ids] [notes]
mkreport() {
    local f="$1" pass="$2" h7="$3" v="$4" nb="${5:-0}" ids="${6:-}" nn="${7:-0}" i
    {
        echo "## review-$pass -- LOOP1 @ $h7"
        echo "Verdict: $v"
        echo "### Blockers"
        i=1; while [ "$i" -le "$nb" ]; do echo "- B$i broke -- a.c:1 -- Proof: x -- Fix: y"; i=$((i + 1)); done
        echo "### Important"
        for i in $ids; do echo "- $i wrong path -- a.c:2 -- Proof: x -- Fix: y"; done
        echo "### Notes (max 5)"
        i=1; while [ "$i" -le "$nn" ]; do echo "- N$i nit"; i=$((i + 1)); done
        echo "Counted: $nn notes total, 0 unproven observations dropped"
    } > "$f"
}
R="$tmp/reports"; mkdir -p "$R"
mkreport "$R/c.md" correctness "$S1" CLEAN 0 "" 2
mkreport "$R/s.md" security "$S1" CLEAN
mkreport "$R/p.md" spec "$S1" CLEAN

# --- write -----------------------------------------------------------------
out=$("$rs" write --head "$H1" --base "$BASE" --card LOOP1 --pass correctness="$R/c.md" 2>&1); rc=$?
report "write: valid report -> rc 0" "$(t $rc 0)"
stamp="$work/.claude/.pr-checks/review-$H1.json"
report "write: stamp file exists" "$([ -f "$stamp" ] && echo 0 || echo 1)"
report "write: report saved under .reviews" "$([ -f "$work/.claude/.pr-checks/reviews/$H1-correctness.md" ] && echo 0 || echo 1)"
j=$(cat "$stamp")
report "write: notes counted (2)" "$(has "$j" '"notes":2')"
report "write: blockers_open 0" "$(has "$j" '"blockers_open": 0')"
report "write: card recorded" "$(has "$j" '"card": "LOOP1"')"
report "write: sha256 recorded" "$(has "$j" '"sha256":"')"
report "show: prints the stamp" "$(has "$("$rs" show --head "$H1")" '"head": "'"$H1"'"')"

mkreport "$R/bad.md" correctness "deadbee" CLEAN
out=$("$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/bad.md" 2>&1); rc=$?
report "write: report bound to the wrong head7 -> rc 2" "$(t $rc 2)"
report "write: mismatch message names the head" "$(has "$out" "not bound to head $S1")"
printf '## review-correctness -- x @ %s\nno verdict here\n' "$S1" > "$R/nov.md"
"$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/nov.md" >/dev/null 2>&1; rc=$?
report "write: missing Verdict line -> rc 2" "$(t $rc 2)"

# --- check: tier L / M ------------------------------------------------------
out=$("$rs" check --head "$H1" --tier L 2>&1); rc=$?
report "check L, correctness only, stamp has a card -> needs spec (rc 1)" "$(t $rc 1)"
# re-stamp without a card
"$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/c.md" >/dev/null 2>&1
out=$("$rs" check --head "$H1" --tier L 2>&1); rc=$?
report "check L, correctness only, no card -> rc 0" "$(t $rc 0)"
report "check L: success line" "$(has "$out" "review-clean: head $S1 tier L passes correctness")"
out=$("$rs" check --head "$H1" --tier M 2>&1); rc=$?
report "check M, correctness only -> rc 1" "$(t $rc 1)"
report "check M: names the missing passes" "$(has "$out" "tier M needs passes correctness,security,spec; stamped: correctness")"
"$rs" write --head "$H1" --base "$BASE" --card LOOP1 --pass correctness="$R/c.md" --pass security="$R/s.md" --pass spec="$R/p.md" >/dev/null 2>&1
out=$("$rs" check --head "$H1" --tier M 2>&1); rc=$?
report "check M, full panel -> rc 0" "$(t $rc 0)"
out=$("$rs" check --head "$H1" --tier H 2>&1); rc=$?
report "check H, full panel -> rc 0" "$(t $rc 0)"

# --- no stamp ---------------------------------------------------------------
out=$("$rs" check --head "$BASE" --tier L 2>&1); rc=$?
report "check: no stamp -> rc 1 'no review stamp'" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "no review stamp for $(printf '%s' "$BASE" | cut -c1-7)")" = 0 ] && echo 0 || echo 1)"

# --- blockers / importants ----------------------------------------------------
commit_file src/b.c "int b;" "code b"
H2=$(git rev-parse HEAD); S2=$(printf '%s' "$H2" | cut -c1-7)
mkreport "$R/c2.md" correctness "$S2" BLOCK 1
"$rs" write --head "$H2" --base "$BASE" --pass correctness="$R/c2.md" >/dev/null 2>&1
out=$("$rs" check --head "$H2" --tier L 2>&1); rc=$?
report "check: open Blocker -> rc 1" "$(t $rc 1)"
report "check: 'open blocker(s): 1'" "$(has "$out" "open blocker(s): 1")"

commit_file src/c.c "int c;" "code c"
H3=$(git rev-parse HEAD); S3=$(printf '%s' "$H3" | cut -c1-7)
mkreport "$R/c3.md" correctness "$S3" ACCEPT-WITH-FINDINGS 0 "I1 I2"
out=$("$rs" write --head "$H3" --base "$BASE" --pass correctness="$R/c3.md" 2>&1); rc=$?
report "write: Importants counted, rc 0" "$([ "$rc" -eq 0 ] && [ "$(has "$out" "important_open 2")" = 0 ] && echo 0 || echo 1)"
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "check: unaccepted Importants -> rc 1" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "unaccepted important(s): correctness:I1,correctness:I2")" = 0 ] && echo 0 || echo 1)"
"$rs" write --head "$H3" --base "$BASE" --pass correctness="$R/c3.md" --accepted "correctness:I1: tracked in LOOP9" >/dev/null 2>&1
out=$("$rs" check --head "$H3" --tier L 2>&1)
report "check: one of two accepted still blocks on the other" "$(has "$out" "unaccepted important(s): correctness:I2")"
"$rs" write --head "$H3" --base "$BASE" --pass correctness="$R/c3.md" --accepted "correctness:I1: tracked in LOOP9" --accepted "correctness:I2: out of scope, \"quoted\"" >/dev/null 2>&1
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "check: every Important accepted -> rc 0" "$(t $rc 0)"
"$rs" write --head "$H3" --base "$BASE" --pass correctness="$R/c3.md" --accepted "correctness:I7: no such id" >/dev/null 2>&1; rc=$?
report "write: accepted id matching nothing -> rc 2" "$(t $rc 2)"

# --- tamper -------------------------------------------------------------------
echo "tampered" >> "$work/.claude/.pr-checks/reviews/$H3-correctness.md"
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "check: tampered report -> rc 1 hash mismatch" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "hash mismatch")" = 0 ] && echo 0 || echo 1)"

# --- doc-only grace / stale ------------------------------------------------------
"$rs" write --head "$H3" --base "$BASE" --pass correctness="$R/c3.md" --accepted "correctness:I1: a" --accepted "correctness:I2: b" >/dev/null 2>&1
commit_file docs/notes.md "docs only" "doc change"
H4=$(git rev-parse HEAD)
out=$("$rs" check --head "$H4" --tier L 2>&1); rc=$?
report "check: doc-only commit after the stamp -> rc 0 via grace" "$(t $rc 0)"
commit_file src/d.c "int d;" "code d"
H5=$(git rev-parse HEAD); S5=$(printf '%s' "$H5" | cut -c1-7)
out=$("$rs" check --head "$H5" --tier L 2>&1); rc=$?
report "check: code commit after the stamp -> rc 1 stale" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "stale: stamp")" = 0 ] && echo 0 || echo 1)"

# --- amend -----------------------------------------------------------------------
mkreport "$R/c5.md" correctness "$S5" ACCEPT-WITH-FINDINGS 0 "I1"
"$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/c5.md" >/dev/null 2>&1
commit_file src/e.c "int e;" "rework: fix I1"
H6=$(git rev-parse HEAD); S6=$(printf '%s' "$H6" | cut -c1-7)
out=$("$rs" amend --head "$H6" --from "$H5" --accepted "correctness:I1: fixed in $S6 | reworked" 2>&1); rc=$?
report "amend: from a clean-of-blockers stamp -> rc 0" "$(t $rc 0)"
out=$("$rs" check --head "$H6" --tier L 2>&1); rc=$?
report "amend: new head passes check" "$(t $rc 0)"
j=$("$rs" show --head "$H6")
report "amend: amended_from recorded" "$(has "$j" '"amended_from": "'"$H5"'"')"
report "amend: diffstat recorded" "$(has "$j" '"amend_diffstat": "1 file changed')"
commit_file src/f.c "int f;" "more"
H7=$(git rev-parse HEAD)
out=$("$rs" amend --head "$H7" --from "$H2" --accepted "correctness:I1: x" 2>&1); rc=$?
report "amend: from a BLOCK stamp -> refused rc 2" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "needs a fresh panel on the new head")" = 0 ] && echo 0 || echo 1)"

# --- B1: BLOCK in any report shape never stamps clean ------------------------
for shape in "star:### Blockers:* B1 broke" "num:### Blockers:1. B1 broke" "h4:#### Blockers:- B1 broke" "bold:### **Blockers**:- B1 broke" "indent:### Blockers:  - B1 broke"; do
    nm="${shape%%:*}"; rest="${shape#*:}"; hd="${rest%%:*}"; bl="${rest#*:}"
    printf '## review-correctness -- LOOP1 @ %s\nVerdict: BLOCK\n%s\n%s -- a.c:1 -- Proof: x -- Fix: y\n### Important\n### Notes (max 5)\n' "$S5" "$hd" "$bl" > "$R/b1-$nm.md"
    out=$("$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/b1-$nm.md" 2>&1); rc=$?
    report "B1: BLOCK with blocker shape '$nm' counted -> stamped open blocker (rc 0, blockers_open 1)" "$([ "$rc" -eq 0 ] && [ "$(has "$out" "blockers_open 1")" = 0 ] && echo 0 || echo 1)"
done
printf '## review-correctness -- LOOP1 @ %s\nVerdict: BLOCK\n### Blockers\nnone listed\n### Important\n### Notes (max 5)\n' "$S5" > "$R/b1-none.md"
"$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/b1-none.md" >/dev/null 2>&1; rc=$?
report "B1: BLOCK with no countable blocker -> write exit 2" "$(t $rc 2)"
printf '## review-correctness -- LOOP1 @ %s\nVerdict: BLOCK\n#### Blockers\n(none)\n' "$S5" > "$R/b1-none2.md"
"$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/b1-none2.md" >/dev/null 2>&1; rc=$?
report "B1: BLOCK under '#### Blockers' with no bullets -> write exit 2" "$(t $rc 2)"
printf '## review-correctness -- LOOP1 @ %s\nVerdict: ACCEPT-WITH-FINDINGS\n### Blockers\n### Important\nsomething vague\n### Notes (max 5)\n' "$S5" > "$R/b1-awf.md"
"$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/b1-awf.md" >/dev/null 2>&1; rc=$?
report "B1: ACCEPT-WITH-FINDINGS with zero countable Importants -> write exit 2" "$(t $rc 2)"
printf '## review-correctness -- LOOP1 @ %s\nVerdict: ACCEPT-WITH-FINDINGS\n### Blockers\n### **Important**\n1. I1 wrong\n* I2 wrong\n' "$S5" > "$R/b1-imp.md"
out=$("$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/b1-imp.md" 2>&1); rc=$?
report "B1: numbered/star Importants under bold heading are counted" "$([ "$rc" -eq 0 ] && [ "$(has "$out" "important_open 2")" = 0 ] && echo 0 || echo 1)"
# LOOP277 item 1: a deeper sub-heading inside a section does not end it
printf '## review-correctness -- LOOP1 @ %s\nVerdict: BLOCK\n### Blockers\n#### Detail\n- B1 nested broke -- a.c:1 -- Proof: x -- Fix: y\n### Important\n### Notes (max 5)\n' "$S5" > "$R/n2-blk.md"
out=$("$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/n2-blk.md" 2>&1); rc=$?
report "LOOP277: a B1 under '#### Detail' inside '### Blockers' is counted (blockers_open 1)" "$([ "$rc" -eq 0 ] && [ "$(has "$out" "blockers_open 1")" = 0 ] && echo 0 || echo 1)"
printf '## review-correctness -- LOOP1 @ %s\nVerdict: ACCEPT-WITH-FINDINGS\n### Blockers\n### Important\n#### Detail\n- I1 nested wrong\n### Notes (max 5)\n- I9 not an important\n' "$S5" > "$R/n2-imp.md"
out=$("$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/n2-imp.md" 2>&1); rc=$?
report "LOOP277: an I1 under '#### Detail' inside '### Important' is counted, and the next same-level heading still ends the section (important_open 1)" "$([ "$rc" -eq 0 ] && [ "$(has "$out" "important_open 1")" = 0 ] && echo 0 || echo 1)"
# hand-edited stamp: verdict BLOCK with blockers 0 -> check fails
mkreport "$R/c5b.md" correctness "$S5" CLEAN
"$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/c5b.md" >/dev/null 2>&1
sed -i.bak 's/"verdict":"CLEAN"/"verdict":"BLOCK"/' "$work/.claude/.pr-checks/review-$H5.json"; rm -f "$work/.claude/.pr-checks/review-$H5.json.bak"
out=$("$rs" check --head "$H5" --tier L 2>&1); rc=$?
report "B1: check: hand-edited BLOCK verdict with blockers 0 -> rc 1" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "verdict BLOCK in pass correctness")" = 0 ] && echo 0 || echo 1)"

# --- I1: control bytes in reason/card never produce an unreadable-as-clean stamp
TAB=$(printf '\t'); NL=$(printf '\n')
mkreport "$R/c3i.md" correctness "$S3" ACCEPT-WITH-FINDINGS 0 "I1"
mkreport "$R/p3i.md" spec "$S3" CLEAN
"$rs" write --head "$H3" --base "$BASE" --card "LOOP${NL}9" --pass correctness="$R/c3i.md" --pass spec="$R/p3i.md" --accepted "correctness:I1: tab${TAB}here" >/dev/null 2>&1; rc=$?
report "I1: write with a TAB in the reason and a newline in the card -> rc 0" "$(t $rc 0)"
sj=$(cat "$work/.claude/.pr-checks/review-$H3.json")
report "I1: stamp stays parseable (blockers_open readable)" "$([ -n "$(printf '%s' "$sj" | awk '/blockers_open/ {print "x"}')" ] && grep -c "$TAB" "$work/.claude/.pr-checks/review-$H3.json" | grep -qx 0 && echo 0 || echo 1)"
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "I1: check on that stamp -> rc 0 (reason with tab accepted)" "$(t $rc 0)"
# a stamp corrupted with a raw control byte reads as unreadable, never clean
cp "$work/.claude/.pr-checks/review-$H3.json" "$tmp/stamp.good"
sed "s/\"accepted\": \[/\"accepted\": [${TAB}/" "$tmp/stamp.good" > "$work/.claude/.pr-checks/review-$H3.json"
printf '{"head": "x", "blockers_open": 0%s\n' "$TAB" > "$tmp/junk.json"
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "I1: check on a stamp with a stray control byte stays safe (rc exactly 1, 'stamp unreadable')" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "stamp unreadable")" = 0 ] && echo 0 || echo 1)"
printf '{\n  "head": "%s",\n  "passes": [\n  ]\n}\n' "$H3" > "$work/.claude/.pr-checks/review-$H3.json"
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "I1: check on a stamp with no blockers_open / no passes -> rc 1 'stamp unreadable'" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "stamp unreadable")" = 0 ] && echo 0 || echo 1)"
printf 'not json at all\n' > "$work/.claude/.pr-checks/review-$H3.json"
out=$("$rs" check --head "$H3" --tier L 2>&1); rc=$?
report "I1: check on a garbage stamp -> rc 1 'stamp unreadable'" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "stamp unreadable")" = 0 ] && echo 0 || echo 1)"
cp "$tmp/stamp.good" "$work/.claude/.pr-checks/review-$H3.json"

# --- I2: tier fails closed when the base does not resolve ----------------------
rem="$tmp/remote.git"; git init -q --bare "$rem"
w2="$tmp/work2"; make_fixture_repo "$w2" '{"enabled": true}'
git -C "$w2" branch -M master
git -C "$w2" remote add origin "$rem"; git -C "$w2" push -q origin master 2>/dev/null
git -C "$w2" remote set-head origin master >/dev/null 2>&1
mkdir -p "$w2/.github/workflows"; printf 'name: x\n' > "$w2/.github/workflows/x.yml"
git -C "$w2" add -A; git -C "$w2" commit -q -m "ci change"
H9=$(git -C "$w2" rev-parse HEAD); S9=$(printf '%s' "$H9" | cut -c1-7)
mkreport "$R/c9.md" correctness "$S9" CLEAN
(cd "$w2" && "$rs" write --head "$H9" --base origin/master --pass correctness="$R/c9.md") >/dev/null 2>&1
out=$(cd "$w2" && "$rs" check --head "$H9" 2>&1); rc=$?
report "I2: remote default branch is master, H-tier diff, correctness-only stamp -> rc 1 'tier H needs passes'" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "tier H needs passes correctness,security,spec")" = 0 ] && echo 0 || echo 1)"
out=$(cd "$w2" && "$rs" check --head "$H9" --base nosuchref 2>&1); rc=$?
report "I2: explicit unresolvable --base -> tier H, says so" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "tier H needs passes")" = 0 ] && [ "$(has "$out" "does not resolve")" = 0 ] && echo 0 || echo 1)"
git -C "$w2" remote remove origin; git -C "$w2" branch -m master trunk
out=$(cd "$w2" && "$rs" check --head "$H9" 2>&1); rc=$?
report "I2: no origin/HEAD, origin/main nor main at all -> tier H" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "tier H needs passes")" = 0 ] && echo 0 || echo 1)"

# --- LOOP191: a local branch or tag named origin/main at the head is never the base --
# git resolves the short name "origin/main" to refs/heads/origin/main before the remote-tracking
# ref, so a PR head checked out under that name (gh pr checkout) used to be its own base: an empty
# diff, tier L, and a correctness-only stamp passing an H-tier change
for kind in branch tag; do
    rem191="$tmp/remote191-$kind.git"; git init -q --bare "$rem191"
    w191="$tmp/work191-$kind"; make_fixture_repo "$w191" '{"enabled": true}'
    git -C "$w191" branch -M main
    git -C "$w191" remote add origin "$rem191"; git -C "$w191" push -q origin main 2>/dev/null
    git -C "$w191" fetch -q origin 2>/dev/null
    git -C "$w191" remote set-head origin -d >/dev/null 2>&1
    git -C "$w191" checkout -q -b pr
    mkdir -p "$w191/.github/workflows"; printf 'name: x\n' > "$w191/.github/workflows/x.yml"
    git -C "$w191" add -A; git -C "$w191" commit -q -m "ci change"
    H191=$(git -C "$w191" rev-parse HEAD); S191=$(printf '%s' "$H191" | cut -c1-7)
    if [ "$kind" = branch ]; then git -C "$w191" branch -q origin/main "$H191"; else git -C "$w191" tag origin/main "$H191"; fi
    mkreport "$R/c191$kind.md" correctness "$S191" CLEAN
    # the stamp records tier L (base == head), so only check's own default-base lookup can raise it
    (cd "$w191" && "$rs" write --head "$H191" --base "$H191" --pass correctness="$R/c191$kind.md") >/dev/null 2>&1
    out=$(cd "$w191" && "$rs" check --head "$H191" 2>&1); rc=$?
    report "LOOP191: a local $kind origin/main at the head is not the base; the H-tier diff needs the full panel" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "tier H needs passes correctness,security,spec")" = 0 ] && echo 0 || echo 1)"
done

# --- LOOP177: a path name inside reasons=(...) cannot supply the tier ----------
w177="$tmp/work177"; make_fixture_repo "$w177" '{"enabled": true}'
mkdir -p "$w177/x tier=L y/hooks"; printf 'echo hi\n' > "$w177/x tier=L y/hooks/a.sh"
git -C "$w177" add -A; git -C "$w177" commit -q -m "a hook under a forged name"
H177=$(git -C "$w177" rev-parse HEAD); B177=$(git -C "$w177" rev-parse HEAD~1)
v177=$(cd "$w177" && "$repo_root/plugins/maxine-agents/scripts/risk-tier.sh" classify --base "$B177" --head "$H177" 2>/dev/null)
# the fixture must actually forge: the old greedy parse reads L out of this verdict
report "LOOP177: fixture -- classify says H and a greedy parse of its verdict reads L" "$([ "$(printf '%s' "$v177" | sed -n 's/.*tier=\([LMH]\) .*/\1/p' | head -1)" = L ] && [ "$(has "$v177" "tier=H ")" = 0 ] && echo 0 || echo 1)"
mkreport "$R/c177.md" correctness "$(printf '%s' "$H177" | cut -c1-7)" CLEAN
(cd "$w177" && "$rs" write --head "$H177" --base "$B177" --pass correctness="$R/c177.md") >/dev/null 2>&1
report "LOOP177: write records tier H, not the forged L" "$(has "$(cat "$w177/.claude/.pr-checks/review-$H177.json" 2>/dev/null)" '"tier": "H"')"
out=$(cd "$w177" && "$rs" check --head "$H177" --base "$B177" 2>&1); rc=$?
report "LOOP177: a dir named 'x tier=L y' beside a hooks/ change still needs the H panel" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "tier H needs passes correctness,security,spec")" = 0 ] && echo 0 || echo 1)"
# no greedy sed parse of a risk-tier verdict field is left in the plugins
left=$(grep -rnE "sed -n 's/\.\*(tier|planned|computed|cap|merge|files|lines|secrets)=" "$repo_root/plugins" 2>/dev/null || true)
report "LOOP177: no greedy sed parse of a risk-tier verdict in plugins/${left:+ (left: $left)}" "$([ -z "$left" ] && echo 0 || echo 1)"

# --- I4: amend refusals ---------------------------------------------------------
out=$("$rs" amend --head "$H7" --from "$H6" --accepted "correctness:I1: again" 2>&1); rc=$?
report "I4: amend re-accepting an already-accepted id -> rc 2" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "correctness:I1 is already accepted")" = 0 ] && echo 0 || echo 1)"
# a legitimate amend over a stamp with two Importants, accepting a new one, still works
commit_file src/g.c "int g;" "g"
H8=$(git rev-parse HEAD); S8=$(printf '%s' "$H8" | cut -c1-7)
mkreport "$R/c8.md" correctness "$S8" ACCEPT-WITH-FINDINGS 0 "I1 I2"
"$rs" write --head "$H8" --base "$BASE" --pass correctness="$R/c8.md" --accepted "correctness:I1: tracked" >/dev/null 2>&1
commit_file src/h.c "int h;" "h"
H10=$(git rev-parse HEAD)
out=$("$rs" amend --head "$H10" --from "$H8" --accepted "correctness:I2: fixed in $(printf '%s' "$H10" | cut -c1-7) | done" 2>&1); rc=$?
report "I4: legitimate amend (descendant head, new id) -> rc 0" "$(t $rc 0)"
out=$("$rs" check --head "$H10" --tier L 2>&1); rc=$?
report "I4: the legitimately amended head passes check" "$(t $rc 0)"
# unrelated head: a sibling commit that does not descend from the stamped head
git checkout -q -b side "$H8~1" 2>/dev/null
commit_file src/side.c "int side;" "side"
HS=$(git rev-parse HEAD)
git checkout -q - 2>/dev/null
out=$("$rs" amend --head "$HS" --from "$H8" --accepted "correctness:I2: carried" 2>&1); rc=$?
report "I4: amend onto an unrelated (non-descendant) head -> rc 2 'not an ancestor'" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "is not an ancestor of $(printf '%s' "$HS" | cut -c1-7)")" = 0 ] && echo 0 || echo 1)"
out=$("$rs" amend --head "not-a-ref" --from "$H8" --accepted "correctness:I2: x" 2>&1); rc=$?
report "N1: amend with an unresolvable --head -> rc 2" "$(t $rc 2)"
out=$("$rs" check --head "not-a-ref" --tier L 2>&1); rc=$?
report "N1: check with an unresolvable --head -> rc 2" "$(t $rc 2)"

# --- N2: write prunes stamps/reports older than 7 days -------------------------
touch -t 202001010000 "$work/.claude/.pr-checks/review-oldoldold.json" "$work/.claude/.pr-checks/reviews/oldoldold-correctness.md"
touch "$work/.claude/.pr-checks/review-newnewnew.json"
"$rs" write --head "$H5" --base "$BASE" --pass correctness="$R/c5b.md" >/dev/null 2>&1
report "N2: write prunes an old stamp" "$([ ! -f "$work/.claude/.pr-checks/review-oldoldold.json" ] && echo 0 || echo 1)"
report "N2: write prunes an old report" "$([ ! -f "$work/.claude/.pr-checks/reviews/oldoldold-correctness.md" ] && echo 0 || echo 1)"
report "N2: write keeps a fresh stamp" "$([ -f "$work/.claude/.pr-checks/review-newnewnew.json" ] && echo 0 || echo 1)"
rm -f "$work/.claude/.pr-checks/review-newnewnew.json"

# --- R5: malformed --accepted entries die (rc 2) in write and amend -----------
mkreport "$R/r5.md" correctness "$S8" ACCEPT-WITH-FINDINGS 0 "I1"
for bad in "no prefix at all" "correctness:I1 missing second colon" "correctness::empty id" ":I1: empty pass"; do
    out=$("$rs" write --head "$H8" --base "$BASE" --pass correctness="$R/r5.md" --accepted "$bad" 2>&1); rc=$?
    report "R5: write --accepted '$bad' -> rc 2 with the shape message" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "accepted entry '$bad' is not '<pass>:<Ix>: <reason>'")" = 0 ] && echo 0 || echo 1)"
    out=$("$rs" amend --head "$H10" --from "$H8" --accepted "$bad" 2>&1); rc=$?
    report "R5: amend --accepted '$bad' -> rc 2 with the shape message" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "accepted entry '$bad' is not '<pass>:<Ix>: <reason>'")" = 0 ] && echo 0 || echo 1)"
done

# --- R6: amend carries the reports under the new head; prune cannot orphan it -
commit_file src/r6a.c "int r6a;" "r6a"
HA=$(git rev-parse HEAD); SA=$(printf '%s' "$HA" | cut -c1-7)
mkreport "$R/r6.md" correctness "$SA" ACCEPT-WITH-FINDINGS 0 "I1"
"$rs" write --head "$HA" --base "$BASE" --pass correctness="$R/r6.md" >/dev/null 2>&1
commit_file src/r6b.c "int r6b;" "r6b"
HB=$(git rev-parse HEAD)
"$rs" amend --head "$HB" --from "$HA" --accepted "correctness:I1: fixed in $(printf '%s' "$HB" | cut -c1-7) | done" >/dev/null 2>&1
rd="$work/.claude/.pr-checks/reviews"
report "R6: amend copies the report to <newhead>-<name>.md" "$([ -f "$rd/$HB-correctness.md" ] && echo 0 || echo 1)"
report "R6: amended stamp's report field names the new path" "$(has "$("$rs" show --head "$HB")" "\"report\":\".claude/.pr-checks/reviews/$HB-correctness.md\"")"
touch -t 202001010000 "$work/.claude/.pr-checks/review-$HA.json" "$rd/$HA-correctness.md"
commit_file src/r6c.c "int r6c;" "r6c"
HC=$(git rev-parse HEAD); SC=$(printf '%s' "$HC" | cut -c1-7)
mkreport "$R/r6c.md" correctness "$SC" CLEAN
"$rs" write --head "$HC" --base "$BASE" --pass correctness="$R/r6c.md" >/dev/null 2>&1
report "R6: the aged original stamp and report were pruned" "$([ ! -f "$work/.claude/.pr-checks/review-$HA.json" ] && [ ! -f "$rd/$HA-correctness.md" ] && echo 0 || echo 1)"
out=$("$rs" check --head "$HB" --tier L 2>&1); rc=$?
report "R6: amended stamp still checks clean after the original aged out" "$(t $rc 0)"
# a live stamp's report survives even when the report itself is old
touch -t 202001010000 "$rd/$HC-correctness.md"
"$rs" write --head "$HA" --base "$BASE" --pass correctness="$R/r6.md" >/dev/null 2>&1
report "R6: an old report whose stamp is still live is not pruned" "$([ -f "$rd/$HC-correctness.md" ] && echo 0 || echo 1)"

# --- R8: conflicting Verdict lines die; a repeated single value is fine -------
{ cat "$R/c.md"; echo "Verdict: BLOCK"; } | sed "s/@ $S1/@ $S1/" > "$R/r8a.md"
out=$("$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/r8a.md" 2>&1); rc=$?
report "R8: two different Verdict values -> rc 2 'conflicting Verdict lines'" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "conflicting Verdict lines")" = 0 ] && echo 0 || echo 1)"
{ cat "$R/c.md"; echo "Verdict: CLEAN"; } > "$R/r8b.md"
"$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/r8b.md" >/dev/null 2>&1; rc=$?
report "R8: the same Verdict value repeated -> rc 0" "$(t $rc 0)"
printf '## review-correctness -- LOOP1 @ %s\nVerdict: CLEAN\n### Blockers\n- B1 broke -- a.c:1 -- Proof: x -- Fix: y\n### Important\n### Notes (max 5)\n' "$S1" > "$R/r8c.md"
out=$("$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/r8c.md" 2>&1); rc=$?
report "R8: Verdict CLEAN with a counted Blocker -> rc 2 naming B1" "$([ "$rc" -eq 2 ] && [ "$(has "$out" "B1")" = 0 ] && echo 0 || echo 1)"
sed 's/Verdict: CLEAN/Verdict: ACCEPT-WITH-FINDINGS/; s/### Important/### Important\n- I1 x -- a.c:1/' "$R/r8c.md" > "$R/r8d.md"
out=$("$rs" write --head "$H1" --base "$BASE" --pass correctness="$R/r8d.md" 2>&1); rc=$?
report "R8: Verdict ACCEPT-WITH-FINDINGS with a counted Blocker -> rc 2" "$(t $rc 2)"

# --- R10: the recorded tier cannot be lowered by repointing the base ----------
report "R10: write records the computed tier" "$(has "$(cat "$w2/.claude/.pr-checks/review-$H9.json")" '"tier": "H"')"
out=$(cd "$w2" && "$rs" check --head "$H9" --base "$H9" 2>&1); rc=$?
report "R10: a fresh classification of L (base == head) cannot lower the recorded H" "$([ "$rc" -eq 1 ] && [ "$(has "$out" "tier H needs passes")" = 0 ] && echo 0 || echo 1)"

# --- R11: unresolvable --head / --from messages print the value given ---------
out=$("$rs" write --head "no-such-head" --base "$BASE" --pass correctness="$R/c.md" 2>&1)
report "R11: write names the unresolvable --head value" "$(has "$out" "--head 'no-such-head' does not resolve")"
out=$("$rs" amend --head "$H10" --from "no-such-from" --accepted "correctness:I1: x" 2>&1)
report "R11: amend names the unresolvable --from value" "$(has "$out" "--from 'no-such-from' does not resolve")"

# --- R9: card args reach risk-tier.sh as one argument -------------------------
out=$("$rs" write --head "$H1" --base "$BASE" --card "LOOP 1" --pass correctness="$R/c.md" 2>&1); rc=$?
t_sp=$(sed -n 's/.*"tier": "\([LMH]\)".*/\1/p' "$work/.claude/.pr-checks/review-$H1.json")
"$rs" write --head "$H1" --base "$BASE" --card "LOOP1" --pass correctness="$R/c.md" >/dev/null 2>&1
t_pl=$(sed -n 's/.*"tier": "\([LMH]\)".*/\1/p' "$work/.claude/.pr-checks/review-$H1.json")
report "R9: a card containing a space writes (rc 0) and classifies as the plain card does (no word-splitting)" "$([ "$rc" -eq 0 ] && [ -n "$t_sp" ] && [ "$t_sp" = "$t_pl" ] && echo 0 || echo 1)"

# --- LOOP145: executable prompts are never doc-only (gate.docOnlyExclude) ------
# A review stamp on commit C; a later commit touching only <path>. Doc paths keep
# the stamp (rc 0, doc-only-ancestor grace); prompt paths invalidate it (rc 1 stale).
w145="$tmp/work145"; make_fixture_repo "$w145" '{"enabled": true}'
git -C "$w145" add -A; git -C "$w145" commit -q -m "config"
n145=0
loop145() { # <path> <want-rc> <label> -- stamp a code commit, then touch only <path>
    n145=$((n145 + 1))
    (
        cd "$w145" || exit 9
        mkdir -p src; printf 'int c%s;\n' "$n145" > "src/c$n145.c"
        git add "src/c$n145.c"; git commit -q -m "code $n145"
        hs=$(git rev-parse HEAD); b=$(git rev-parse HEAD~1)
        mkreport "$R/l145-$n145.md" correctness "$(printf '%s' "$hs" | cut -c1-7)" CLEAN
        "$rs" write --head "$hs" --base "$b" --pass correctness="$R/l145-$n145.md" >/dev/null 2>&1 || exit 8
        mkdir -p "$(dirname "$1")"; printf 'edit %s\n' "$n145" > "$1"
        git add "$1"; git commit -q -m "touch $1"
        "$rs" check --head "$(git rev-parse HEAD)" --tier L >"$tmp/l145.out" 2>&1
    ); rc=$?
    report "LOOP145: only $1 after the stamp -> rc $2 ($3)" "$(t $rc "$2")"
}
loop145 docs/notes145.md 0 "docs keep the stamp"
loop145 README.md 0 "a plain markdown file keeps the stamp"
loop145 plugins/x/commands/y.md 1 "plugin command prompt"
grep -q "stale: stamp" "$tmp/l145.out"; report "LOOP145: the plugin-command case is reported stale" "$?"
loop145 plugins/x/agents/a.md 1 "plugin agent prompt"
loop145 plugins/x/skills/s/SKILL.md 1 "nested plugin skill prompt"
loop145 plugins/x/skills/s/references/r.md 1 "skill reference markdown"
loop145 .claude/commands/z.md 1 "consumer command prompt"
loop145 .claude/agents/a.md 1 "consumer agent prompt"
loop145 .claude/skills/k/SKILL.md 1 "consumer skill prompt"
loop145 CLAUDE.md 1 "root CLAUDE.md"
loop145 sub/CLAUDE.md 1 "nested CLAUDE.md"
loop145 AGENTS.md 1 "root AGENTS.md"
loop145 sub/AGENTS.md 1 "nested AGENTS.md"
loop145 docs/CLAUDE.md 1 "docs/ does not shield CLAUDE.md"
# a mixed commit (docs + prompt) is not doc-only either
(
    cd "$w145" || exit 9
    printf 'int m;\n' > src/m.c; git add src/m.c; git commit -q -m "code m"
    hs=$(git rev-parse HEAD); b=$(git rev-parse HEAD~1)
    mkreport "$R/l145-m.md" correctness "$(printf '%s' "$hs" | cut -c1-7)" CLEAN
    "$rs" write --head "$hs" --base "$b" --pass correctness="$R/l145-m.md" >/dev/null 2>&1 || exit 8
    mkdir -p docs plugins/x/commands; echo a > docs/m.md; echo b > plugins/x/commands/m.md
    git add docs/m.md plugins/x/commands/m.md; git commit -q -m "mixed"
    "$rs" check --head "$(git rev-parse HEAD)" --tier L >/dev/null 2>&1
); rc=$?
report "LOOP145: docs + a command prompt in one commit -> rc 1" "$(t $rc 1)"
# the shared classifier names the offending path
fp145="$(cd "$w145" && . "$repo_root/plugins/maxine-agents/lib/config.sh" && . "$repo_root/plugins/maxine-agents/lib/doc-only.sh" && devloop_first_non_doc_path HEAD~1 HEAD)"
report "LOOP145: devloop_first_non_doc_path names the excluded prompt path" "$(t "$fp145" "plugins/x/commands/m.md")"
# the override: gate.docOnlyExclude=[] restores the pre-LOOP145 grace
(
    cd "$w145" || exit 9
    export MAXINE_AGENTS_GATE_DOCONLYEXCLUDE='[]'
    printf 'int o;\n' > src/o.c; git add src/o.c; git commit -q -m "code o"
    hs=$(git rev-parse HEAD); b=$(git rev-parse HEAD~1)
    mkreport "$R/l145-o.md" correctness "$(printf '%s' "$hs" | cut -c1-7)" CLEAN
    "$rs" write --head "$hs" --base "$b" --pass correctness="$R/l145-o.md" >/dev/null 2>&1 || exit 8
    mkdir -p plugins/x/commands; echo o > plugins/x/commands/o.md
    git add plugins/x/commands/o.md; git commit -q -m "override"
    "$rs" check --head "$(git rev-parse HEAD)" --tier L >/dev/null 2>&1
); rc=$?
report "LOOP145: gate.docOnlyExclude=[] override -> a command prompt rides the grace again (rc 0)" "$(t $rc 0)"

# --- LOOP183: amend --rebased compares union-merged files as line multisets ----
# `git merge` and `git merge-tree --write-tree` put the two sides' entries of a
# merge=union file (CHANGELOG.md) in opposite orders, so a clean merge of the
# default branch into a lane never replays byte-identically. The tree-identity
# check therefore compares a differing path as a sorted line multiset when the
# DEFAULT BRANCH's .gitattributes marks it merge=union (and the path is
# doc-only), and keeps every other path byte-identical.
uo="$tmp/u-origin.git"; uw="$tmp/u-work"; uo2="$tmp/u-other"
git init -q --bare "$uo"; git -C "$uo" symbolic-ref HEAD refs/heads/main
git init -q -b main "$uw" 2>/dev/null || { git init -q "$uw"; git -C "$uw" checkout -q -b main; }
mkdir -p "$uw/src" "$uw/docs" "$uw/notes" "$uw/.claude"
printf '{"enabled": true}\n' > "$uw/.claude/maxine-agents.json"
# CHANGELOG.md is ANCHORED (a slash pattern: it only matches when the path is resolved
# from the repo root), LOG.md is not (it matches at any depth), notes/*.md is a directory glob
printf '/CHANGELOG.md merge=union\nLOG.md merge=union\nnotes/*.md merge=union\n' > "$uw/.gitattributes"
printf '# Changelog\n- base entry\n' > "$uw/CHANGELOG.md"
printf 'echo base\n' > "$uw/src/tool.sh"
printf 'l1\nl2\nl3\n' > "$uw/docs/LOG.md"
printf 'n1\nn2\nn3\n' > "$uw/docs/notes.md"
UNI="notes/caf$(printf '\303\251') log.md"
printf 'u1\nu2\nu3\n' > "$uw/$UNI"
git -C "$uw" add -A; git -C "$uw" commit -q -m "root"
git -C "$uw" remote add origin "$uo"; git -C "$uw" push -q origin main
git -C "$uw" fetch -q origin; git -C "$uw" remote set-head origin main >/dev/null 2>&1 || true
# the lane: a new entry on top of the changelog, a line in a non-union script,
# and a loose.sh that ITS OWN .gitattributes declares merge=union
git -C "$uw" checkout -q -b lane origin/main
printf '# Changelog\n- lane entry\n- base entry\n' > "$uw/CHANGELOG.md"
printf 'echo base\necho lane\n' > "$uw/src/tool.sh"
printf 'echo l1\necho l2\n' > "$uw/src/loose.sh"
printf 'src/loose.sh merge=union\n' >> "$uw/.gitattributes"
git -C "$uw" add -A; git -C "$uw" commit -q -m "lane change"
UOLD=$(git -C "$uw" rev-parse HEAD); UO7=$(printf '%s' "$UOLD" | cut -c1-7)
mkreport "$R/u.md" correctness "$UO7" CLEAN
(cd "$uw" && "$rs" write --head "$UOLD" --base origin/main --pass correctness="$R/u.md") >/dev/null 2>&1
# the default branch moves: its own entry on the same line of the changelog
git clone -q "$uo" "$uo2" 2>/dev/null
printf '# Changelog\n- main entry\n- base entry\n' > "$uo2/CHANGELOG.md"
git -C "$uo2" add -A; git -C "$uo2" commit -q -m "main entry"; git -C "$uo2" push -q origin HEAD:main
git -C "$uw" fetch -q origin
# the lane takes it with a plain `git merge` -- clean, the union driver ran
out=$(git -C "$uw" merge -q --no-edit origin/main 2>&1); rc=$?
report "LOOP183: git merge of the default branch into the lane is clean" "$(t $rc 0)"
UM=$(git -C "$uw" rev-parse HEAD)
report "LOOP183: the merge kept both entries" "$([ "$(grep -c 'entry' "$uw/CHANGELOG.md")" -eq 3 ] && echo 0 || echo 1)"
# premise: the replay of the lane onto the new base orders the entries the other way.
# Only the carried-stamp WORDING below depends on it; the feature itself is also pinned
# by heads whose entries are reordered by hand (ua2, ua3), whatever this git does.
umbo=$(git -C "$uw" merge-base "$UOLD" origin/main)
umt=$(git -C "$uw" merge-tree --write-tree --merge-base="$umbo" origin/main "$UOLD" | head -1)
UPREM=1; [ -n "$umt" ] && [ "$umt" != "$(git -C "$uw" rev-parse "$UM^{tree}")" ] || UPREM=0
report "LOOP183: premise -- the replay tree is NOT the merge commit's tree (entry order)" "$(t $UPREM 1)"
report "LOOP183: premise -- the trees differ in CHANGELOG.md only" "$(t "$(git -C "$uw" diff-tree -r --no-renames --name-only "$umt" "$UM")" "CHANGELOG.md")"

u_variant() { git -C "$uw" checkout -q -B "$1" "$UM"; }   # a head to hand-edit, same parents as UM
u_commit() { git -C "$uw" commit -q -a --amend --no-edit; }
u_try() {   # [dir] -- amend --rebased the current branch's head over the stamped lane head, run from <dir> (default: the repo root) -> UH UOUT URC
    UH=$(git -C "$uw" rev-parse HEAD)
    UOUT=$(cd "${1:-$uw}" && "$rs" amend --rebased --from "$UOLD" --head "$UH" 2>&1); URC=$?
}
u_stamped() { [ -f "$uw/.claude/.pr-checks/review-$UH.json" ] && echo 0 || echo 1; }
# the replay tree's changelog, to build heads whose ONLY difference is elsewhere
git -C "$uw" show "$umt:CHANGELOG.md" > "$tmp/u-replay-changelog.md"
u_replay_changelog() { cp "$tmp/u-replay-changelog.md" "$uw/CHANGELOG.md"; }
u_reorder_changelog() {   # the same three entries in an order that is NOT the replay tree's
    printf '# Changelog\n- lane entry\n- main entry\n- base entry\n' > "$uw/CHANGELOG.md"
    if cmp -s "$uw/CHANGELOG.md" "$tmp/u-replay-changelog.md"; then
        printf '# Changelog\n- main entry\n- lane entry\n- base entry\n' > "$uw/CHANGELOG.md"
    fi
}

# (a) the entry order alone does not refuse: the stamp is carried
u_variant ua; u_try
report "LOOP183 (a): clean merge, only the union-merged entry order differs -> carried (rc 0)" "$(t $URC 0)"
report "LOOP183 (a): the stamp for the merge commit exists" "$(u_stamped)"
out=$(cd "$uw" && "$rs" check --head "$UH" --base origin/main --tier L 2>&1); rc=$?
report "LOOP183 (a): the carried stamp checks clean" "$(t $rc 0)"
if [ "$UPREM" -eq 1 ]; then
    report "LOOP183 (a): the carried stamp says union-merged files were compared as line multisets" \
        "$(has "$(cd "$uw" && "$rs" show --head "$UH")" "union-merged files as line multisets")"
fi
# the same with the order reordered BY HAND (no dependence on how this git orders union entries),
# from the repo root and from a subdirectory: the anchored /CHANGELOG.md pattern must match
# wherever the script runs (check-attr resolves a path against the invoking cwd)
u_variant ua2; u_reorder_changelog; u_commit; u_try
report "LOOP183 (a2): a hand-reordered union-merged changelog -> carried (rc 0)" "$(t $URC 0)"
report "LOOP183 (a2): the carried stamp says union-merged files were compared as line multisets" \
    "$(has "$(cd "$uw" && "$rs" show --head "$UH")" "union-merged files as line multisets")"
u_variant ua3; u_reorder_changelog; u_commit; u_try "$uw/src"
report "LOOP183 (a3): run from a subdirectory, the anchored /CHANGELOG.md pattern still matches -> carried (rc 0)" "$(t $URC 0)"
report "LOOP183 (a3): ... and the stamp for the head exists" "$(u_stamped)"
# an UNANCHORED pattern (LOG.md) matches at any depth; a directory glob matches a name with a space and a
# non-ASCII letter (the paths are listed NUL-separated, so no quoting reaches check-attr)
u_variant ua4; u_replay_changelog; printf 'l3\nl1\nl2\n' > "$uw/docs/LOG.md"; u_commit; u_try
report "LOOP183 (a4): a reordered docs/LOG.md (unanchored LOG.md pattern) -> carried" "$(t $URC 0)"
u_variant ua5; u_replay_changelog; printf 'u3\nu1\nu2\n' > "$uw/$UNI"; u_commit; u_try
report "LOOP183 (a5): a reordered file whose name has a space and a non-ASCII letter -> carried" "$(t $URC 0)"
# a trailing-newline-only difference compares equal (sort newline-terminates every line): accepted
u_variant ua6; u_replay_changelog; printf 'l1\nl2\nl3' > "$uw/docs/LOG.md"; u_commit; u_try
report "LOOP183 (a6): a file differing only in its final newline (union-merged) -> carried (accepted)" "$(t $URC 0)"

# (b) a non-union file that differs by line order still refuses, naming the path
u_variant ub1
printf 'echo lane\necho base\n' > "$uw/src/tool.sh"; u_commit; u_try
report "LOOP183 (b): a non-union .sh reordered in the merge commit -> refused (rc 2)" "$(t $URC 2)"
report "LOOP183 (b): the refusal names the path and says it is not union-merged" "$(has "$UOUT" "differs in src/tool.sh, which is not union-merged")"
report "LOOP183 (b): no stamp written for the refused head" "$([ ! -f "$uw/.claude/.pr-checks/review-$UH.json" ] && echo 0 || echo 1)"
# ... also when it is the ONLY difference (the changelog is the replay's own)
u_variant ub2
printf 'echo lane\necho base\n' > "$uw/src/tool.sh"; u_replay_changelog; u_commit; u_try
report "LOOP183 (b): the reordered .sh alone is refused" "$(t $URC 2)"
report "LOOP183 (b): ... naming the path" "$(has "$UOUT" "differs in src/tool.sh, which is not union-merged")"
# ... and a file the HEAD's own .gitattributes calls union is still byte-identical:
# the attribute is read from the default branch, not from the head being carried
u_variant ub3
printf 'echo l2\necho l1\n' > "$uw/src/loose.sh"; u_commit; u_try
report "LOOP183 (b): a file only the head's own .gitattributes marks union is refused" "$(t $URC 2)"
report "LOOP183 (b): ... naming the path as not union-merged" "$(has "$UOUT" "differs in src/loose.sh, which is not union-merged")"

# (b2) no other attribute source loosens it: the global attributes files are switched off for the
# lookup, and $GIT_DIR/info/attributes (no off switch) can only relax a DOC-ONLY path
u_variant ub4
printf 'echo lane\necho base\n' > "$uw/src/tool.sh"; u_replay_changelog; u_commit
mkdir -p "$tmp/xdg/git"; printf 'src/tool.sh merge=union\n' > "$tmp/xdg/git/attributes"
printf 'src/tool.sh merge=union\n' > "$tmp/gattr"
report "LOOP183 (b2): premise -- a plain check-attr honours the XDG attributes file" \
    "$(has "$(XDG_CONFIG_HOME="$tmp/xdg" git -C "$uw" check-attr --source=origin/main merge -- src/tool.sh)" "merge: union")"
XDG_CONFIG_HOME="$tmp/xdg" u_try
report "LOOP183 (b2): XDG_CONFIG_HOME/git/attributes calling a .sh union does not loosen it -> refused" "$(t $URC 2)"
report "LOOP183 (b2): ... naming the path as not union-merged" "$(has "$UOUT" "differs in src/tool.sh, which is not union-merged")"
report "LOOP183 (b2): premise -- a plain check-attr honours core.attributesFile" \
    "$(has "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.attributesFile GIT_CONFIG_VALUE_0="$tmp/gattr" git -C "$uw" check-attr --source=origin/main merge -- src/tool.sh)" "merge: union")"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.attributesFile GIT_CONFIG_VALUE_0="$tmp/gattr" u_try
report "LOOP183 (b2): core.attributesFile calling a .sh union does not loosen it -> refused" "$(t $URC 2)"
report "LOOP183 (b2): ... naming the path as not union-merged" "$(has "$UOUT" "differs in src/tool.sh, which is not union-merged")"
printf 'src/tool.sh merge=union\n' > "$uw/.git/info/attributes"
report "LOOP183 (b2): premise -- a plain check-attr honours .git/info/attributes" \
    "$(has "$(git -C "$uw" check-attr --source=origin/main merge -- src/tool.sh)" "merge: union")"
u_try
rm -f "$uw/.git/info/attributes"
report "LOOP183 (b2): .git/info/attributes calling a .sh union does not loosen it -> refused" "$(t $URC 2)"
report "LOOP183 (b2): ... naming the path as not union-merged" "$(has "$UOUT" "differs in src/tool.sh, which is not union-merged")"
report "LOOP183 (b2): ... as a path that is not doc-only" "$(has "$UOUT" "as a doc-only path")"
# a DOC path that info/attributes calls union (the default branch does not): refused without it,
# carried with it -- a doc-only path, which the doc-only stamp grace already waves through
u_variant ub5
printf 'n3\nn1\nn2\n' > "$uw/docs/notes.md"; u_replay_changelog; u_commit; u_try
report "LOOP183 (b2): control -- a reordered docs/notes.md the default branch does not call union -> refused" "$(t $URC 2)"
report "LOOP183 (b2): ... naming docs/notes.md as not union-merged" "$(has "$UOUT" "differs in docs/notes.md, which is not union-merged")"
printf 'docs/notes.md merge=union\n' > "$uw/.git/info/attributes"
u_try
rm -f "$uw/.git/info/attributes"
report "LOOP183 (b2): docs/notes.md called union only by .git/info/attributes -> carried (a doc-only path, equal line multiset)" "$(t $URC 0)"

# (c) a union-merged file whose lines are not the same multiset still refuses
u_variant uc1
printf '# Changelog\n- main entry\n- lane entry\n- smuggled entry\n- base entry\n' > "$uw/CHANGELOG.md"; u_commit; u_try
report "LOOP183 (c): a line present on one side only -> refused (rc 2)" "$(t $URC 2)"
report "LOOP183 (c): the refusal names the union-merged path" "$(has "$UOUT" "differs in CHANGELOG.md, a union-merged file whose lines are not the same multiset")"
u_variant uc2
printf '# Changelog\n- main entry\n- lane entry\n- base entry\n- base entry\n' > "$uw/CHANGELOG.md"; u_commit; u_try
report "LOOP183 (c): a line duplicated (same set, different counts) -> refused" "$(t $URC 2)"
report "LOOP183 (c): ... as a multiset mismatch" "$(has "$UOUT" "differs in CHANGELOG.md, a union-merged file whose lines are not the same multiset")"
u_variant uc3
printf '# Changelog\n- lane entry\n- base entry\n' > "$uw/CHANGELOG.md"; u_commit; u_try
report "LOOP183 (c): a line dropped -> refused" "$(t $URC 2)"
report "LOOP183 (c): ... as a multiset mismatch" "$(has "$UOUT" "differs in CHANGELOG.md, a union-merged file whose lines are not the same multiset")"
# a union-merged file that changed mode is not a pure reordering
u_variant uc4
chmod +x "$uw/CHANGELOG.md"; u_commit; u_try
report "LOOP183 (c): a union-merged file whose mode differs -> refused" "$(t $URC 2)"
report "LOOP183 (c): ... as a mode difference" "$(has "$UOUT" "differs in CHANGELOG.md, a union-merged file whose mode or presence differs")"
# a reorder in the union file plus a real change elsewhere: the non-union path is named
u_variant uc5
printf 'echo base\necho lane\necho extra\n' > "$uw/src/tool.sh"; u_commit; u_try
report "LOOP183 (c): the entry order plus a changed .sh -> refused, naming the .sh" "$(has "$UOUT" "differs in src/tool.sh, which is not union-merged")"

# (d) fail closed when the comparison itself cannot run: a git without `check-attr --source`
# (< 2.40) must be blamed, not the file; an empty listing of two differing trees is never a carry
mkdir -p "$tmp/shim"
cat > "$tmp/shim/git" <<'SHIM'
#!/bin/bash
for a in "$@"; do
    case "$a" in
        check-attr) [ "${U_SHIM:-}" = "attr" ] && { echo "error: unknown option \`source=origin/main'" >&2; exit 129; } ;;
        diff-tree) [ "${U_SHIM:-}" = "empty" ] && exit 0 ;;
    esac
done
exec "$U_REAL_GIT" "$@"
SHIM
chmod +x "$tmp/shim/git"
U_REAL_GIT=$(command -v git); export U_REAL_GIT
u_variant ud1; u_reorder_changelog; u_commit
PATH="$tmp/shim:$PATH" U_SHIM=attr u_try
report "LOOP183 (d): a git that cannot read the merge attribute -> refused (rc 2)" "$(t $URC 2)"
report "LOOP183 (d): ... saying so, not blaming the file" "$(has "$UOUT" "cannot read the merge attribute from refs/remotes/origin/main (git >= 2.40)")"
PATH="$tmp/shim:$PATH" U_SHIM=empty u_try
report "LOOP183 (d): differing trees with an empty path listing -> refused (rc 2)" "$(t $URC 2)"
report "LOOP183 (d): ... saying no path could be listed" "$(has "$UOUT" "differs in no listable path")"
u_try
report "LOOP183 (d): control -- the same head without the shim is carried" "$(t $URC 0)"

# (LOOP190) the default branch's NAME is part of the committed read: at merge time (DL_RISK_FROM_COMMITTED=1) a git that
# fails the default-branch lookup (symbolic-ref) refuses the doc-only carry, saying the lookup failed -- never the
# guess "main" (on a repo whose default is trunk, a nonexistent main reads as "no such ref" and the carry is judged
# by the plugin defaults). Control: a healthy git makes no such refusal.
tk190="$tmp/tk190"
make_fixture_repo "$tk190" '{}'
mkdir -p "$tk190/plugins/maxine-agents"; cat "$repo_root/plugins/maxine-agents/defaults.json" > "$tk190/plugins/maxine-agents/defaults.json"
git -C "$tk190" add -A; git -C "$tk190" commit -q -m "dev-loop config and vendored plugin defaults"
git -C "$tk190" branch -q -M trunk
git -C "$tk190" checkout -q -b pr
printf 'doc\n' > "$tk190/README.md"; git -C "$tk190" add -A; git -C "$tk190" commit -q -m "pr: a doc"
S190=$(git -C "$tk190" rev-parse HEAD)
mkdir -p "$tmp/rep190"
for p in correctness security spec; do
    printf '## review-%s -- LOOP1 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\nCounted: 0 notes total, 0 unproven observations dropped\n' "$p" "${S190:0:7}" > "$tmp/rep190/$p.md"
done
(cd "$tk190" && "$rs" write --head "$S190" --base trunk --pass correctness="$tmp/rep190/correctness.md" --pass security="$tmp/rep190/security.md" --pass spec="$tmp/rep190/spec.md" >/dev/null 2>&1)
mkdir -p "$tk190/docs"; printf 'more\n' > "$tk190/docs/x.md"; git -C "$tk190" add -A; git -C "$tk190" commit -q -m "pr: a doc-only follow-up"
D190=$(git -C "$tk190" rev-parse HEAD)
rsh190="$tmp/rsh190"; mkdir -p "$rsh190"
printf '#!/bin/bash\ncase " $* " in *"$FAIL_GIT_ON"*) echo "fatal: cannot fork: Resource temporarily unavailable" >&2; exit 128 ;; esac\nexec %s "$@"\n' "$(command -v git)" > "$rsh190/git"
chmod +x "$rsh190/git"
rs190() { (cd "$tk190" && env "$@" DL_RISK_FROM_COMMITTED=1 CLAUDE_PLUGIN_ROOT="$tk190/plugins/maxine-agents" "$rs" check --head "$D190" --base refs/heads/trunk 2>&1); }
out=$(rs190 PATH="$rsh190:$PATH" FAIL_GIT_ON=" symbolic-ref "); rc=$?
report "LOOP190: a failing default-branch lookup refuses the doc-only carry (rc $rc)" "$(t $rc 1)"
report "LOOP190: ... saying the default branch could not be resolved (${out:0:120})" "$(has "$out" "cannot resolve the default branch: fatal: cannot fork")"
out=$(rs190 PATH="$PATH"); rc=$?
report "LOOP190: control -- a healthy git names no default-branch failure (a repo with no resolvable default is positively absent) (rc $rc; ${out:0:100})" "$(has "$out" "cannot resolve the default branch" | tr 01 10)"

# --- rounds: panels with findings per card since its last merge, counted from the stamps ---------
rd="$tmp/rounds"
make_fixture_repo "$rd" '{"enabled": true}'
# rstamp <card> <name> <verdict> [blockers] [important-ids] -- one commit and one correctness panel stamped on it
rstamp() {
    printf 'int %s;\n' "$2" > "$2.c"; git add "$2.c"; git commit -q -m "$2"
    rh=$(git rev-parse HEAD)
    mkreport "$tmp/rrep/$2.md" correctness "$(printf '%s' "$rh" | cut -c1-7)" "$3" "${4:-0}" "${5:-}"
    "$rs" write --head "$rh" --base "$rbase" --card "$1" --pass correctness="$tmp/rrep/$2.md" >/dev/null 2>&1
}
(
    cd "$rd" || exit 1
    rbase=$(git rev-parse HEAD)
    mkdir -p "$tmp/rrep"
    rstamp LOOPR r1 CLEAN
    rstamp LOOPR r2 CLEAN
    rstamp LOOPR r3 ACCEPT-WITH-FINDINGS 0 I1
    printf '%s\n' "$(git rev-parse HEAD)" > "$tmp/rounds.head"
    rstamp LOOPO o1 CLEAN
    rstamp ESCALATE-LOOPR e1 ACCEPT-WITH-FINDINGS 0 I1
    rstamp LOOPF f1 ACCEPT-WITH-FINDINGS 0 I1
    rstamp LOOPF f2 BLOCK 1
    rstamp LOOPF f3 ACCEPT-WITH-FINDINGS 0 "I1 I2"
    rstamp LOOPC c1 CLEAN
    rstamp LOOPC c2 CLEAN
    rstamp LOOPC c3 CLEAN
    rstamp LOOPM m1 ACCEPT-WITH-FINDINGS 0 I1
    rstamp LOOPM m2 ACCEPT-WITH-FINDINGS 0 I1
    printf '%s\n' "$(git rev-parse HEAD)" > "$tmp/rounds.m2"
    rstamp LOOPT t1 ACCEPT-WITH-FINDINGS 0 I1
    printf '%s\n' "$(git rev-parse HEAD)" > "$tmp/rounds.t1"
    rstamp LOOPT t2 ACCEPT-WITH-FINDINGS 0 I1
    printf '%s\n' "$(git rev-parse HEAD)" > "$tmp/rounds.t2"
) 2>/dev/null
cd "$rd" || exit 1
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=3 "$rs" rounds LOOPR 2>&1); rc=$?
report "rounds: one panel with an Important and two clean ones -> rc 0 (rc $rc)" "$(t $rc 0)"
report "rounds: prints 'round 1 of 3, uncounted 2 of 3' ($out)" "$(t "$out" "round 1 of 3, uncounted 2 of 3")"
out=$("$rs" rounds LOOPF 2>&1); rc=$?
report "rounds: three panels with findings, one of them BLOCK, at the default cap -> rc 3 ($out)" "$(t "$rc$out" "3round 3 of 3, uncounted 0 of 3")"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=4 "$rs" rounds LOOPF 2>&1); rc=$?
report "rounds: three panels with findings under cap 4 -> rc 0 ($out)" "$(t "$rc$out" "0round 3 of 4, uncounted 0 of 3")"
out=$("$rs" rounds LOOPC 2>&1); rc=$?
report "rounds: review.maxRefresh clean panels hold -> rc 4 ($out)" "$(t "$rc$out" "4round 0 of 3, uncounted 3 of 3")"
out=$(MAXINE_AGENTS_REVIEW_MAXREFRESH=4 "$rs" rounds LOOPC 2>&1); rc=$?
report "rounds: three clean panels under a refresh cap of 4 -> rc 0 ($out)" "$(t "$rc$out" "0round 0 of 3, uncounted 3 of 4")"
out=$(MAXINE_AGENTS_REVIEW_MAXREFRESH=x "$rs" rounds LOOPC 2>&1); rc=$?
report "rounds: a non-numeric review.maxRefresh reads as 3 (rc $rc; $out)" "$(t "$rc$out" "4round 0 of 3, uncounted 3 of 3")"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=1 MAXINE_AGENTS_REVIEW_MAXREFRESH=2 "$rs" rounds LOOPR 2>&1); rc=$?
report "rounds: rc 4 wins when the counted cap is reached too (rc $rc; $out)" "$(t "$rc$out" "4round 1 of 1, uncounted 2 of 2")"
out=$("$rs" rounds LOOPNONE 2>&1); rc=$?
report "rounds: a card with no stamp is round 0 (rc $rc; $out)" "$(t "$rc$out" "0round 0 of 3, uncounted 0 of 3")"
out=$("$rs" rounds LOOPO 2>&1); rc=$?
report "rounds: another card's stamps are not counted (rc $rc; $out)" "$(t "$rc$out" "0round 0 of 3, uncounted 1 of 3")"
RH=$(cat "$tmp/rounds.head")
printf 'int amended;\n' > am.c; git add am.c; git commit -q -m "amend fix"
AH=$(git rev-parse HEAD)
"$rs" amend --head "$AH" --from "$RH" --accepted "correctness:I1: fixed in amend" >/dev/null 2>&1; rc=$?
report "rounds: the amend itself succeeds (rc $rc)" "$(t $rc 0)"
out=$("$rs" rounds LOOPR 2>&1); rc=$?
report "rounds: an amend of a panel with findings counts neither way ($out)" "$(t "$rc$out" "0round 1 of 3, uncounted 2 of 3")"
"$rs" rounds >/dev/null 2>&1; rc=$?
report "rounds: no card -> rc 2" "$(t $rc 2)"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=x "$rs" rounds LOOPNONE 2>&1); rc=$?
report "rounds: a non-numeric cap falls back to 3 with no stamps (rc $rc; $out)" "$(t "$rc$(has "$out" "round 0 of 3")" 00)"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=0 "$rs" rounds LOOPNONE 2>&1); rc=$?
report "rounds: a zero cap falls back to 3 with no stamps (rc $rc; $out)" "$(t "$rc$(has "$out" "round 0 of 3")" 00)"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=99999999999999999999 "$rs" rounds LOOPNONE 2>&1); rc=$?
report "rounds: a 20-digit cap reads as a ceiling (rc $rc; $out)" "$(t "$rc$(has "$out" "round 0 of 999999999")" 00)"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=5 "$rs" rounds ESCALATE-LOOPZ 2>&1); rc=$?
report "rounds: an escalation pickup with no stamp may run its one panel (rc $rc; $out)" "$(t "$rc$(has "$out" "round 0 of 1")" 00)"
out=$(MAXINE_AGENTS_REVIEW_MAXROUNDS=5 "$rs" rounds ESCALATE-LOOPR 2>&1); rc=$?
report "rounds: an escalation pickup is at the cap after one panel with findings whatever the config (rc $rc; $out)" "$(t "$rc$(has "$out" "round 1 of 1")" 30)"
# the card's last merge: a stamp not later than the newest "<card>: " or "<card> " commit on the default branch's first-parent line,
# dated no later than now, is out of reach
redate() { # <head> <ts> -- hand-date one stamp
    sed "s/^  \"ts\": \".*\",\$/  \"ts\": \"$2\",/" "$rd/.claude/.pr-checks/review-$1.json" > "$tmp/redate.json" \
        && mv "$tmp/redate.json" "$rd/.claude/.pr-checks/review-$1.json"
}
M2=$(cat "$tmp/rounds.m2")
m1stamp=$(grep -lxF '  "card": "LOOPM",' "$rd"/.claude/.pr-checks/review-*.json | grep -vF "review-$M2.json")
m1stamp=${m1stamp##*/review-}; redate "${m1stamp%.json}" 2000-01-01T00:00:00Z
GIT_COMMITTER_DATE="2001-01-01 05:00:00 +0500" git commit -q --allow-empty -m "LOOPM: an earlier merge (#1)"
out=$("$rs" rounds LOOPM 2>&1); rc=$?
report "rounds: a stamp older than the card's last merge on the default branch does not count (rc $rc; $out)" "$(t "$rc$out" "0round 1 of 3, uncounted 0 of 3")"
git commit -q --allow-empty -m "LOOPRX: a lookalike card id"
out=$("$rs" rounds LOOPR 2>&1); rc=$?
report "rounds: a lookalike subject (<card>X: ...) does not reset the count (rc $rc; $out)" "$(t "$rc$out" "0round 1 of 3, uncounted 2 of 3")"
redate "$M2" 2010-01-01T00:00:00Z
GIT_COMMITTER_DATE="2011-01-01 00:00:00 +0000" git commit -q --allow-empty -m "LOOPM follow-up merge"
out=$("$rs" rounds LOOPM 2>&1); rc=$?
report "rounds: a newer '<card> ...' merge puts every earlier stamp out of reach (rc $rc; $out)" "$(t "$rc$out" "0round 0 of 3, uncounted 0 of 3")"
GIT_COMMITTER_DATE="2099-01-01 00:00:00 +0000" git commit -q --allow-empty -m "LOOPF: a commit dated in the future"
out=$("$rs" rounds LOOPF 2>&1); rc=$?
report "rounds: a future-dated '<card>: ...' commit does not hide stamps written now (rc $rc; $out)" "$(t "$rc$out" "3round 3 of 3, uncounted 0 of 3")"
grep -lxF '  "card": "LOOPC",' "$rd"/.claude/.pr-checks/review-*.json | while IFS= read -r cf; do
    cf=${cf##*/review-}; redate "${cf%.json}" 2020-01-01T00:00:00Z
done
git checkout -q -b side-loopc
GIT_COMMITTER_DATE="2021-01-01 00:00:00 +0000" git commit -q --allow-empty -m "LOOPC: work on a side branch"
git checkout -q main
git merge -q --no-ff -m "Merge branch 'side-loopc'" side-loopc
out=$("$rs" rounds LOOPC 2>&1); rc=$?
report "rounds: a '<card>: ...' commit a --no-ff merge brought in does not reset the count (rc $rc; $out)" "$(t "$rc$out" "4round 0 of 3, uncounted 3 of 3")"
redate "$(cat "$tmp/rounds.t1")" 2026-01-01T06:30:00Z
redate "$(cat "$tmp/rounds.t2")" 2026-01-01T07:30:00Z
GIT_COMMITTER_DATE="2026-01-01 12:00:00 +0500" git commit -q --allow-empty -m "LOOPT: merged at 07:00Z"
out=$(TZ=America/Los_Angeles "$rs" rounds LOOPT 2>&1); rc=$?
report "rounds: the merge time compares in UTC whatever TZ says (06:30Z out, 07:30Z in; rc $rc; $out)" "$(t "$rc$out" "0round 1 of 3, uncounted 0 of 3")"
# the cap table the rounds exits point to, and no option label that hands the hold to the owner
rv="$repo_root/plugins/maxine-agents/commands/review.md"
for row in "Blocker open" "Important open" "Only notes" "No findings, head changed" "Gate red after a clean panel"; do
    report "review.md: the cap table has the row '$row'" "$(grep -qF "| $row |" "$rv" && echo 0 || echo 1)"
done
report "review.md: never asks the owner for another round" "$(grep -qF "Never ask the owner for another round" "$rv" && echo 0 || echo 1)"
report "no 'hold for you' left in the plugin" "$(grep -rqF 'hold for you' "$repo_root/plugins/maxine-agents" && echo 1 || echo 0)"

# --- the progress sync follows the stamped head, never the checked-out branch ------------------------------------
if command -v jq >/dev/null 2>&1; then
    pg="$tmp/progress-sync"
    make_fixture_repo "$pg" '{"enabled": true}'
    (
        cd "$pg" || exit 1
        printf 'int p;\n' > p.c; git add p.c; git commit -q -m "lane code"
        git rev-parse HEAD > "$tmp/pg.head"
        git branch other-lane HEAD~1
        printf 'int q;\n' > q.c; git add q.c; git commit -q -m "more lane code"
        git rev-parse HEAD > "$tmp/pg.head2"
        printf 'int z;\n' > z.c; git add z.c; git commit -q -m "no pr"
        git rev-parse HEAD > "$tmp/pg.head3"
    ) 2>/dev/null
    PGH=$(cat "$tmp/pg.head"); PGH2=$(cat "$tmp/pg.head2"); PGH3=$(cat "$tmp/pg.head3"); PGB=$(git -C "$pg" rev-parse HEAD~3)
    mkpr() { # <number> <head-ref> <head-sha>
        jq -n -c --argjson n "$1" --arg r "$2" --arg s "$3" '{number: $n, title: "t", body: null, state: "open", html_url: "u", draft: false,
            user: {login: "bot"}, head: {ref: $r, sha: $s, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "b", repo: {full_name: "o/r"}}}'
    }
    { mkpr 7 lane-x "$PGH"; mkpr 8 other-lane "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; mkpr 9 lane-y "$PGH2"; } | jq -s . > "$GH_STATE/pulls.json"
    mkreport "$R/pg1.md" correctness "$(printf '%s' "$PGH" | cut -c1-7)" CLEAN 0 I1
    mkreport "$R/pg3.md" correctness "$(printf '%s' "$PGH3" | cut -c1-7)" CLEAN
    # card R1's spend rows (an implement, three review rounds, a rework, three more), written here: the public copy ships
    # no tests/fixtures/, and the block's round count below proves the stamp read them
    PG_VSM="$tmp/pg-vsm.jsonl"; PG_SPEND="$tmp/pg-spend.jsonl"
    : > "$PG_VSM"; : > "$PG_SPEND"
    for r in 10:00:00,100,3600000,implement 10:20:00,10,600000,review 10:21:00,10,660000,review 10:25:00,10,300000,review \
        11:00:00,50,900000,rework 11:10:00,10,300000,review 11:12:00,10,420000,review 11:15:00,10,240000,review; do
        IFS=, read -r r_ts r_tok r_ms r_out <<PGROW
$r
PGROW
        printf '{"ts":"2026-03-02T%sZ","card":"R1","model":"sonnet","tokens":%s,"tool_uses":2,"duration_ms":%s,"outcome":"%s","retries":0}\n' \
            "$r_ts" "$r_tok" "$r_ms" "$r_out" >> "$PG_SPEND"
    done
    patched() { grep -c -- "-X PATCH repos/o/r/pulls/$1 " "$GH_LOG"; }
    pg_write() { # <head> <report>
        (cd "$pg" && VSM_LOG="$PG_VSM" MODEL_SPEND_LOG="$PG_SPEND" LOOP_TELEMETRY_LOG="$tmp/pg-telemetry.jsonl" "$rs" write --head "$1" --base "$PGB" --card R1 --pass correctness="$2" 2>&1)
    }
    : > "$GH_LOG"; rm -f "$GH_STATE"/body-*
    git -C "$pg" checkout -q other-lane
    out=$(pg_write "$PGH" "$R/pg1.md"); rc=$?
    report "progress: a stamp written from another lane's branch exits 0 (rc $rc; ${out:0:80})" "$(t $rc 0)"
    report "progress: ...the stamped head's PR (7) is PATCHed once" "$(t "$(patched 7)" 1)"
    report "progress: ...and the checked-out branch's PR (8) is not" "$(t "$(patched 8)" 0)"
    report "progress: ...with R1's block read from the spend rows (stages 1h40m, 2 review rounds)" \
        "$(t "$(grep -c 'Progress: R1 .* stages 1h40m .* 2 review rounds' "$GH_STATE/body-7" 2>/dev/null)" 1)"
    git -C "$pg" checkout -q main
    : > "$GH_LOG"; rm -f "$GH_STATE"/body-*
    pg_write "$PGH" "$R/pg1.md" >/dev/null
    report "progress: a stamp written from main syncs the head's PR" "$(t "$(patched 7)" 1)"
    git -C "$pg" checkout -q --detach
    : > "$GH_LOG"; rm -f "$GH_STATE"/body-*
    pg_write "$PGH" "$R/pg1.md" >/dev/null
    report "progress: a stamp written from a detached HEAD syncs the head's PR" "$(t "$(patched 7)" 1)"
    git -C "$pg" checkout -q other-lane
    : > "$GH_LOG"; rm -f "$GH_STATE"/body-*
    out=$(pg_write "$PGH3" "$R/pg3.md"); rc=$?
    report "progress: a head with no open PR still stamps (rc $rc)" "$(t $rc 0)"
    report "progress: ...and makes no PATCH" "$(t "$(grep -c -- '-X PATCH' "$GH_LOG")" 0)"
    # amend: the new head's PR gets the block, again whatever branch is checked out
    : > "$GH_LOG"; rm -f "$GH_STATE"/body-*
    out=$(cd "$pg" && VSM_LOG="$PG_VSM" MODEL_SPEND_LOG="$PG_SPEND" LOOP_TELEMETRY_LOG="$tmp/pg-telemetry.jsonl" "$rs" amend --head "$PGH2" --from "$PGH" --accepted "correctness:I1: fixed in amend" 2>&1); rc=$?
    report "progress: amend exits 0 (rc $rc; ${out:0:100})" "$(t $rc 0)"
    report "progress: amend syncs the new head's PR (9) and no other" "$(t "$(patched 9)$(patched 7)$(patched 8)" 100)"
    # a failing or hanging gh changes neither the exit code nor the stamp line, and the sync stays inside its deadline
    for k in "GH_FAIL=1" "GH_HANG=8"; do
        git -C "$pg" checkout -q other-lane
        : > "$GH_LOG"
        t0=$(date +%s)
        out=$(cd "$pg" && env "$k" MAXINE_AGENTS_PR_PROGRESS_TIMEOUT=2 VSM_LOG="$PG_VSM" MODEL_SPEND_LOG="$PG_SPEND" LOOP_TELEMETRY_LOG="$tmp/pg-telemetry.jsonl" "$rs" write --head "$PGH" --base "$PGB" --card R1 --pass correctness="$R/pg1.md" 2>&1); rc=$?
        t1=$(date +%s)
        report "progress: $k leaves the stamp rc 0 (rc $rc)" "$(t $rc 0)"
        report "progress: $k leaves the 'review-stamp: wrote' line (${out:0:60})" "$(has "$out" "review-stamp: wrote $(printf '%s' "$PGH" | cut -c1-7) ")"
        report "progress: $k is bounded by the deadline ($((t1 - t0)) s)" "$([ $((t1 - t0)) -le 5 ] && echo 0 || echo 1)"
    done
    git -C "$pg" checkout -q main
else
    echo "ok - progress sync tests skipped (no system jq to back the gh shim)"
fi

# --- LOOP565: amend --rebased resolves a plugin manifest's version line to the new base's ---
# A release bumps `version` in plugin.json; a queued lane that edits the next line conflicts
# on replay. Only that conflict, resolved to the new base's value, is carried.
vo="$tmp/v-origin.git"; vw="$tmp/v-work"; vo2="$tmp/v-other"
vm="plugins/p/.claude-plugin/plugin.json"
v_manifest() {   # <version> <description> <homepage> -> the manifest in the work tree
    mkdir -p "$vw/plugins/p/.claude-plugin"
    printf '{\n  "name": "p",\n  "version": "%s",\n  "description": "%s",\n  "homepage": "%s"\n}\n' "$1" "$2" "$3" > "$vw/$vm"
}
git init -q --bare "$vo"; git -C "$vo" symbolic-ref HEAD refs/heads/main
git init -q -b main "$vw" 2>/dev/null || { git init -q "$vw"; git -C "$vw" checkout -q -b main; }
mkdir -p "$vw/.claude"; printf '{"enabled": true}\n' > "$vw/.claude/maxine-agents.json"
v_manifest 1.0.0 old h0
git -C "$vw" add -A; git -C "$vw" commit -q -m "root"
git -C "$vw" remote add origin "$vo"; git -C "$vw" push -q origin main
git -C "$vw" fetch -q origin; git -C "$vw" remote set-head origin main >/dev/null 2>&1 || true
v_lane() {   # <branch> <version> <description> <homepage> -- prints the stamped lane head, forked off the root
    git -C "$vw" checkout -q -B "$1" origin/main
    v_manifest "$2" "$3" "$4"; git -C "$vw" commit -q -a -m "lane $1"
    mkreport "$R/v-$1.md" correctness "$(git -C "$vw" rev-parse --short=7 HEAD)" CLEAN
    (cd "$vw" && "$rs" write --head "$(git rev-parse HEAD)" --base origin/main --pass correctness="$R/v-$1.md") >/dev/null 2>&1
    git -C "$vw" rev-parse HEAD
}
VL_va=$(v_lane va 1.0.0 new h0)          # edits the line after version
VL_vb=$(v_lane vb 1.1.0 new h0)          # edits version itself
VL_vc=$(v_lane vc 1.0.0 new hl)          # edits the line after version and homepage
VL_vd=$(v_lane vd 1.0.0 new h0)          # rebased below with the OLD version kept
v_push() {   # <version> <description> <homepage> -- the default branch moves (a release)
    rm -rf "${vo2:?}"; git clone -q "$vo" "$vo2" 2>/dev/null
    mkdir -p "$vo2/plugins/p/.claude-plugin"
    printf '{\n  "name": "p",\n  "version": "%s",\n  "description": "%s",\n  "homepage": "%s"\n}\n' "$1" "$2" "$3" > "$vo2/$vm"
    git -C "$vo2" -c user.email=t@example.com -c user.name=T commit -q -a -m "release $1"
    git -C "$vo2" push -q origin HEAD:main; git -C "$vw" fetch -q origin
}
v_try() {   # <from> <version> <description> <homepage> -- a rebased head on the new base -> VOUT VRC VH
    git -C "$vw" checkout -q -B v-head origin/main
    v_manifest "$2" "$3" "$4"; git -C "$vw" commit -q -a -m "rebased"
    VH=$(git -C "$vw" rev-parse HEAD)
    VOUT=$(cd "$vw" && "$rs" amend --rebased --from "$1" --head "$VH" 2>&1); VRC=$?
}
v_push 1.0.1 old h0
vmb=$(git -C "$vw" merge-base "$VL_va" origin/main)
git -C "$vw" merge-tree --write-tree --merge-base="$vmb" origin/main "$VL_va" >/dev/null 2>&1; rc=$?
report "LOOP565: premise -- the plain replay of the lane conflicts on the version line (rc 1)" "$(t $rc 1)"
v_try "$VL_va" 1.0.1 new h0
report "LOOP565: a lane editing the line after version, the base bumping version -> carried (rc $VRC; ${VOUT:0:120})" "$(t $VRC 0)"
report "LOOP565: ... the stamp for the rebased head exists" "$([ -f "$vw/.claude/.pr-checks/review-$VH.json" ] && echo 0 || echo 1)"
report "LOOP565: ... and records the resolved manifest" "$(has "$(cd "$vw" && "$rs" show --head "$VH")" "version line resolved to the new base's in $vm")"
v_try "$VL_vb" 1.0.1 new h0
report "LOOP565: a lane that edits version itself -> refused (rc 2)" "$(t $VRC 2)"
report "LOOP565: ... as a replay that is not clean" "$(has "$VOUT" "does not replay cleanly")"
v_try "$VL_vd" 1.0.0 new h0
report "LOOP565: a rebased head that keeps the old version (not the new base's) -> refused (rc 2)" "$(t $VRC 2)"
v_push 1.0.2 old h2
v_try "$VL_vc" 1.0.2 new hl
report "LOOP565: a second conflicting line (homepage) besides version -> refused (rc 2)" "$(t $VRC 2)"
report "LOOP565: ... as a replay that is not clean" "$(has "$VOUT" "does not replay cleanly")"

# The resolution stays inside its boundary: a root package.json, and a manifest with a second
# "version" line, conflict the same way and must still refuse.
vp="package.json"; vn="plugins/q/.claude-plugin/plugin.json"
v_file() {   # <root> <path> <version> <description> <number of version lines> -- one manifest-shaped file
    local i=0
    mkdir -p "$(dirname "$1/$2")"
    printf '{\n  "name": "q",\n' > "$1/$2"
    while [ "$i" -lt "$5" ]; do printf '  "version": "%s",\n' "$3" >> "$1/$2"; i=$((i + 1)); done
    printf '  "description": "%s"\n}\n' "$4" >> "$1/$2"
}
v_edge() {   # <branch> <path> <description> <version lines in the old base and the lane> <lane description> <new base version> <version lines in the new base and the head> -> VOUT VRC
    rm -rf "${vo2:?}"; git clone -q "$vo" "$vo2" 2>/dev/null
    v_file "$vo2" "$2" 1.0.0 "$3" "$4"
    git -C "$vo2" add -A; git -C "$vo2" -c user.email=t@example.com -c user.name=T commit -q -m "add $2"
    git -C "$vo2" push -q origin HEAD:main; git -C "$vw" fetch -q origin
    git -C "$vw" checkout -q -B "$1" origin/main
    v_file "$vw" "$2" 1.0.0 "$5" "$4"; git -C "$vw" commit -q -a -m "lane $1"
    mkreport "$R/v-$1.md" correctness "$(git -C "$vw" rev-parse --short=7 HEAD)" CLEAN
    (cd "$vw" && "$rs" write --head "$(git rev-parse HEAD)" --base origin/main --pass correctness="$R/v-$1.md") >/dev/null 2>&1
    VE=$(git -C "$vw" rev-parse HEAD)
    rm -rf "${vo2:?}"; git clone -q "$vo" "$vo2" 2>/dev/null
    v_file "$vo2" "$2" "$6" "$3" "$7"
    git -C "$vo2" -c user.email=t@example.com -c user.name=T commit -q -a -m "release $6"
    git -C "$vo2" push -q origin HEAD:main; git -C "$vw" fetch -q origin
    git -C "$vw" checkout -q -B v-head origin/main
    v_file "$vw" "$2" "$6" "$5" "$7"; git -C "$vw" commit -q -a -m "rebased"
    VH=$(git -C "$vw" rev-parse HEAD)
    VOUT=$(cd "$vw" && "$rs" amend --rebased --from "$VE" --head "$VH" 2>&1); VRC=$?
}
v_edge ve "$vp" old 1 new 1.0.1 1
report "LOOP565: a version-line conflict in a root package.json -> refused (rc 2)" "$(t $VRC 2)"
v_edge vf "$vn" old 1 new 1.0.1 2
report "LOOP565: a new base whose manifest has a second version line -> refused (rc 2)" "$(t $VRC 2)"

# --- write removes the panel's MARKED review worktrees at the stamped head -------
# A review worktree the loop made (worktree-sweep.sh make-review) carries the marker in its git admin directory; a
# person's own review-* checkout at the same head has none and is never touched.
rw="$tmp/rw"
sweep="$repo_root/plugins/maxine-agents/scripts/worktree-sweep.sh"
make_fixture_repo "$rw" '{"enabled": true}'
cd "$rw" || exit 1
commit_file src/w.c "int w;" "code w"
WB=$(git rev-parse HEAD~1)
commit_file src/w.c "int w2;" "code w2"
WH=$(git rev-parse HEAD); WS=$(printf '%s' "$WH" | cut -c1-7)
mrw1=$(TMPDIR="$tmp" "$sweep" make-review correctness "$WH" 2>/dev/null)
mrw2=$(TMPDIR="$tmp" "$sweep" make-review spec "$WB" 2>/dev/null)
git worktree add -q --detach "$tmp/review-x" "$WH" >/dev/null 2>&1
git worktree add -q --detach "$tmp/review-x-old" "$WH" >/dev/null 2>&1
touch -t 200001010000 "$tmp/review-x-old"
mkreport "$R/w.md" correctness "$WS" CLEAN
out=$("$rs" write --head "$WH" --base "$WB" --pass correctness="$R/w.md" 2>&1); rc=$?
report "write + review worktrees: rc 0" "$(t $rc 0)"
report "write: the make-review worktree at the stamped head is removed" \
    "$([ -n "$mrw1" ] && [ ! -d "$mrw1" ] && ! git worktree list --porcelain | grep -qF "$mrw1" && echo 0 || echo 1)"
report "write: a make-review worktree at another head is kept" "$([ -n "$mrw2" ] && [ -d "$mrw2" ] && echo 0 || echo 1)"
report "write: a person-made review-x at the stamped head (no marker) is kept" "$([ -d "$tmp/review-x" ] && echo 0 || echo 1)"
report "write: a person-made stale review-x-old at the stamped head (no marker) is kept" "$([ -d "$tmp/review-x-old" ] && echo 0 || echo 1)"
commit_file src/w.c "int w3;" "code w3"
WH2=$(git rev-parse HEAD); WS2=$(printf '%s' "$WH2" | cut -c1-7)
mrw3=$(TMPDIR="$tmp" "$sweep" make-review security "$WH2" 2>/dev/null)
[ -n "$mrw3" ] && mkdir "$mrw3/ro" && printf 'x\n' > "$mrw3/ro/f" && chmod 555 "$mrw3/ro"
mkreport "$R/w2.md" correctness "$WS2" CLEAN
out=$("$rs" write --head "$WH2" --base "$WB" --pass correctness="$R/w2.md" 2>&1); rc=$?
report "write: a failed worktree remove still exits 0" "$(t $rc 0)"
report "write: a failed worktree remove still writes the stamp" "$([ -f "$rw/.claude/.pr-checks/review-$WH2.json" ] && echo 0 || echo 1)"
report "write: the worktree whose remove failed is still on disk" "$([ -n "$mrw3" ] && [ -d "$mrw3/ro" ] && echo 0 || echo 1)"
[ -z "$mrw3" ] || chmod -R u+rwx "$mrw3"
# a removal that hangs (the process snapshot never answers) does not hold write past its bound
commit_file src/w.c "int w4;" "code w4"
WH3=$(git rev-parse HEAD); WS3=$(printf '%s' "$WH3" | cut -c1-7)
git worktree add -q --detach "$tmp/review-hang-w4" "$WH3" >/dev/null 2>&1
: > "$(git -C "$tmp/review-hang-w4" rev-parse --absolute-git-dir)/devloop-owned"
mkreport "$R/w3.md" correctness "$WS3" CLEAN
t0=$(date +%s)
out=$(env REAP_SNAPSHOT_CMD="sleep 40" REAP_SNAPSHOT_TIMEOUT=100 REVIEW_STAMP_SWEEP_TIMEOUT=2 \
    "$rs" write --head "$WH3" --base "$WB" --pass correctness="$R/w3.md" 2>&1); rc=$?
t1=$(date +%s)
report "write: a hanging removal still exits 0" "$(t $rc 0)"
report "write: a hanging removal is cut at the bound (took $((t1 - t0)) s)" "$([ $((t1 - t0)) -lt 15 ] && echo 0 || echo 1)"
report "write: a hanging removal still writes the stamp" "$([ -f "$rw/.claude/.pr-checks/review-$WH3.json" ] && echo 0 || echo 1)"
# --- LOOP670: check's fresh tier for a head contained in the moved default branch --------------------------
# The stamp is written while main is at M0; main then moves by a squash of the head's first commit (a hooks/ change,
# tier H), so merging main into the head changes nothing. check still passes, and its fresh classification measures
# only what lands -- main's tip tree against the head's tree (src/b670.c) -- not the older merge-base, which would
# count the squashed hooks/ change as this card's. A head main moved past (not contained) keeps the merge-base.
# The classification is observed through a plugin copy whose risk-tier.sh logs the paths of the diff it classifies.
p670="$tmp/rs670-plugin"
cp -R "$repo_root/plugins/maxine-agents" "$p670"
mv "$p670/scripts/risk-tier.sh" "$p670/scripts/risk-tier-real.sh"
printf '%s\n' '#!/bin/bash' 'b=""; h=HEAD; p=""' \
    'for a in "$@"; do case "$p" in (--base) b="$a" ;; (--head) h="$a" ;; esac; p="$a"; done' \
    '[ -z "$b" ] || git diff --name-only "$b...$h" >> "${RT670_LOG:?}"' \
    'exec /bin/bash "$(dirname "$0")/risk-tier-real.sh" "$@"' > "$p670/scripts/risk-tier.sh"
chmod +x "$p670/scripts/risk-tier.sh"
rs670="$p670/scripts/review-stamp.sh"
export RT670_LOG="$tmp/rt670.log"
o670="$tmp/rs670-origin.git"; w670="$tmp/rs670-work"
git init -q --bare "$o670"
make_fixture_repo "$w670" '{"enabled": true}'
git -C "$w670" commit -q -m "dev-loop config"
git -C "$w670" branch -q -M main
git -C "$w670" remote add origin "$o670"; git -C "$w670" push -q origin main; git -C "$w670" fetch -q origin
git -C "$w670" checkout -q -b lane
mkdir -p "$w670/hooks" "$w670/src"
printf '#!/bin/sh\necho hi\n' > "$w670/hooks/x670.sh"; git -C "$w670" add hooks/x670.sh; git -C "$w670" commit -q -m "f1: a hook"
printf 'int b;\n' > "$w670/src/b670.c"; git -C "$w670" add src/b670.c; git -C "$w670" commit -q -m "f2: code"
h670=$(git -C "$w670" rev-parse HEAD); s670=$(printf '%s' "$h670" | cut -c1-7)
for pass in correctness security spec; do mkreport "$R/r670-$pass.md" "$pass" "$s670" CLEAN; done
(cd "$w670" && "$rs670" write --head "$h670" --base refs/remotes/origin/main --card LOOP1 --pass correctness="$R/r670-correctness.md" --pass security="$R/r670-security.md" --pass spec="$R/r670-spec.md") >/dev/null 2>&1
report "LOOP670: (fixture) the stamp is written while main is at M0" "$([ -f "$w670/.claude/.pr-checks/review-$h670.json" ] && echo 0 || echo 1)"
git -C "$w670" checkout -q -b squash refs/remotes/origin/main
mkdir -p "$w670/hooks"; printf '#!/bin/sh\necho hi\n' > "$w670/hooks/x670.sh"; git -C "$w670" add hooks/x670.sh; git -C "$w670" commit -q -m "squash of f1"
git -C "$w670" push -q origin squash:main; git -C "$w670" fetch -q origin
git -C "$w670" checkout -q lane
git -C "$w670" merge-base --is-ancestor refs/remotes/origin/main "$h670"
report "LOOP670: (fixture) main's squash is not an ancestor of the head" "$([ $? -eq 1 ] && echo 0 || echo 1)"
: > "$RT670_LOG"
out=$(cd "$w670" && "$rs670" check --head "$h670" --base refs/remotes/origin/main 2>&1); rc=$?
report "LOOP670: check still passes for a head contained in the moved default branch (rc $rc: $out)" "$(t $rc 0)"
report "LOOP670: ...its fresh tier classifies main's tip against the head (src/b670.c only; log: $(tr '\n' ' ' < "$RT670_LOG"))" \
    "$([ "$(sort -u "$RT670_LOG" | tr '\n' ' ')" = "src/b670.c " ] && echo 0 || echo 1)"
git -C "$w670" checkout -q squash
mkdir -p "$w670/src"; printf 'more\n' > "$w670/src/m670.c"; git -C "$w670" add src/m670.c; git -C "$w670" commit -q -m "main adds a file the head lacks"
git -C "$w670" push -q origin squash:main; git -C "$w670" fetch -q origin
git -C "$w670" checkout -q lane
: > "$RT670_LOG"
out=$(cd "$w670" && "$rs670" check --head "$h670" --base refs/remotes/origin/main 2>&1); rc=$?
report "LOOP670: a head main moved past (not contained) is still classified from the merge-base (log: $(tr '\n' ' ' < "$RT670_LOG"))" \
    "$(grep -qx 'hooks/x670.sh' "$RT670_LOG" && echo 0 || echo 1)"
unset RT670_LOG

# --- older faults: a section of its own, counted, proven, never open ------------------------------------------
# Each row is a function of the script under test, so the same row runs on the shipped script (expects 0) and on a
# mutated copy (expects red).
wo="$tmp/older-work"; make_fixture_repo "$wo" '{"enabled": true}'; cd "$wo" || exit 1
commit_file src/o.c "int o;" "code o"
HO=$(git rev-parse HEAD); SO=$(printf '%s' "$HO" | cut -c1-7); BO=$(git rev-parse HEAD~1)
commit_file src/o2.c "int o2;" "rework"
HO2=$(git rev-parse HEAD)
ostamp="$wo/.claude/.pr-checks/review-$HO.json"
po="$tmp/older-plugin"; cp -R "$repo_root/plugins/maxine-agents" "$po"
# older_mutant <row> <sed program>: the row goes red on a copy of the script changed by the program
older_mutant() {
    sed "$2" "$rs" > "$po/scripts/review-stamp.sh"
    if cmp -s "$rs" "$po/scripts/review-stamp.sh"; then report "older: mutant of $1 changes the script" 1; return; fi
    if "$1" "$po/scripts/review-stamp.sh"; then report "older: $1 goes red on its mutant" 1; else report "older: $1 goes red on its mutant" 0; fi
}
older_row() { if "$1" "$rs"; then report "older: $2" 0; else report "older: $2 ($1: $(head -c 300 "$tmp/o.out" | tr '\n' ' '))" 1; fi; }
# older_report <pass> <text of the section and what follows it>
older_report() {
    printf '## review-%s -- LOOP1 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n' "$1" "$SO" > "$R/o-$1.md"
    printf '%s\n' "$2" >> "$R/o-$1.md"
}
older_write() { rm -f "$ostamp"; "$1" write --head "$HO" --base "$BO" --card LOOP1 --pass correctness="$R/o-correctness.md" > "$tmp/o.out" 2>&1; }

row_older_counted() {
    older_report correctness "### Older faults
- O1 the settings file is written over -- a.c:9 -- Proof: ran it, the file was gone -- Fix: write beside it
- **O2 a second one** -- b.c:1
  - **Proof (run):**
    \`\`\`sh
# a comment, not a heading
    \`\`\`
  - O3 is the same call seen from O2
3. O4 numbered -- Proof: a:1 -> b:2
### Notes (max 5)
- N1 nit
Counted: 1 notes total, 0 unproven observations dropped"
    older_report security "### Notes (max 5)"
    older_report spec "### Notes (max 5)"
    rm -f "$ostamp"
    "$1" write --head "$HO" --base "$BO" --card LOOP1 --pass correctness="$R/o-correctness.md" --pass security="$R/o-security.md" \
        --pass spec="$R/o-spec.md" > "$tmp/o.out" 2>&1 || return 1
    grep -q '"name":"correctness".*"notes":1,"older":3,' "$ostamp" && grep -q '"name":"security".*"notes":0,"older":0,' "$ostamp"
}
older_row row_older_counted "each pass's older faults are counted in the stamp (O1, O2, O4; a bullet inside O2 is O2's text)"
older_mutant row_older_counted 's/"older":%s/"older":0%.0s/'

# reads the stamp the row above left
row_older_not_open() {
    row_older_counted "$1" || return 1
    "$1" check --head "$HO" --tier H > "$tmp/o.out" 2>&1 || return 1
    "$1" rounds LOOP1 > "$tmp/o.out" 2>&1; grep -q '^round 0 of [0-9]*, uncounted 1 of' "$tmp/o.out" && grep -q '"important_open": 0' "$ostamp"
}
older_row row_older_not_open "a change with older faults only checks clean at tier H and is no panel with findings"
older_mutant row_older_not_open 's/^        no=.*/&; ni_ids="$ni_ids O1"; ni=$((ni + no))/'

row_older_amended() {
    row_older_counted "$1" || return 1
    rm -f "$wo/.claude/.pr-checks/review-$HO2.json"
    sed 's/"important":0,\(.*\)"important_ids":\[\]/"important":1,\1"important_ids":["I1"]/; s/"important_open": 0/"important_open": 1/' "$ostamp" > "$tmp/o.json" && cp "$tmp/o.json" "$ostamp"
    "$1" amend --head "$HO2" --from "$HO" --accepted "correctness:I1: fixed" > "$tmp/o.out" 2>&1 || return 1
    "$1" show --head "$HO2" > "$tmp/o.out"; grep -q '"name":"correctness".*"notes":1,"older":3,' "$tmp/o.out" || return 1
    "$1" show --head "$HO2" --findings | grep -q "^correctness${TAB}O1${TAB}- O1 the settings file"
}
older_row row_older_amended "an amended stamp keeps the count, and the text is read at the new head"
older_mutant row_older_amended 's/^        nrp=/        pl=$(printf "%s" "$pl" | sed "s@\\"older\\":[0-9]*@\\"older\\":0@"); nrp=/'

# a refused report leaves no stamp, and the message names the fault without a proof, not its proven neighbours
row_older_proof() {
    local bad
    for bad in "- O2 no proof at all -- b.c:1 -- Fix: y" "- O2 an empty one -- b.c:1 -- Proof: -- Fix: y" \
        "- O2 empty, then the fix
  - **Proof:**
  - **Fix:** y" "- O2 only says Proof that it breaks: see b.c"; do
        older_report correctness "### Older faults
- O1 proven -- a.c:1 -- Proof: x -- Fix: y
$bad
- O3 proven too
  **Proof.** I ran it
### Notes (max 5)"
        older_write "$1"; [ $? -eq 2 ] && [ ! -f "$ostamp" ] || return 1
        grep -q "pass 'correctness'.*without a proof: O2 " "$tmp/o.out" || return 1
    done
}
older_row row_older_proof "an older fault without a proof line is not stamped, and the message names O2 only"
older_mutant row_older_proof 's/^        \[ -z "$unproven" \]/        true/'
row_older_empty_proof() {
    local bad
    for bad in "none -- Fix: y" "None." "$(printf '\342\200\224') Fix: y" "$(printf '\342\200\224')" "$(printf '\342\200\223 -- Fix: y')" "--" "
  none"; do
        older_report correctness "### Older faults
- O1 no caller does it -- a.c:1 -- Proof: none of the 3 callers checks it, see a.c:9 -- Fix: y
- O2 flag -- a.c:1 -- Proof:
  --flag gives rc 1
- O3 not proven -- b.c:1 -- Proof: $bad"
        older_write "$1"; [ $? -eq 2 ] && grep -q "without a proof: O3 (" "$tmp/o.out" || return 1
    done
}
older_row row_older_empty_proof "'Proof: none' or a dash with nothing behind it is no proof, and a proof that starts with the word none is one"
older_mutant row_older_empty_proof 's/ \&\& !hollow(t)//'
row_older_fixture_proof() {
    older_report correctness "### Older faults
- O1 proven on the next line -- a.c:1 -- Proof:
  Fixture f.json makes it exit 0 -- Fix: y
- O2 only the fix there -- b.c:1 -- Proof:
  **Fix** the reader"
    older_write "$1"; [ $? -eq 2 ] && grep -q "without a proof: O2 (" "$tmp/o.out"
}
older_row row_older_fixture_proof "a proof on the next line may start with a word like Fixture, and the fix there is no proof"
older_mutant row_older_fixture_proof 's/Fix(\[^A-Za-z\]|\$)/Fix/'
row_older_fix_no_proof() {
    local bad
    for bad in "Proof: Fix: y" "**Proof:** **Fix:** y"; do
        older_report correctness "### Older faults
- O1 the script does it itself -- a.c:1 -- Proof: Fix mode writes the file, see a.c:9 -- Fix: y
- O2 not proven -- b.c:1 -- $bad"
        older_write "$1"; [ $? -eq 2 ] && grep -q "without a proof: O2 (" "$tmp/o.out" || return 1
    done
}
older_row row_older_fix_no_proof "a proof line that goes straight on to the fix is no proof, and a proof that starts with the word fix is one"
older_mutant row_older_fix_no_proof 's/ || s ~ [^|]*fix[^|]*$//'

# text of the section that no counted item holds would be lost: refused, with its line
older_refused() { # <script> <the line named>
    older_write "$1"; [ $? -eq 2 ] && [ ! -f "$ostamp" ] && grep -qF "pass 'correctness'" "$tmp/o.out" && grep -qF -- "$2" "$tmp/o.out" && grep -qF -- "'- O1 <title>" "$tmp/o.out"
}
row_older_uncounted() {
    older_report correctness "### Older faults
- The settings file is written over -- a.c:9 -- Proof: ran it, the file was gone -- Fix: y
### Notes (max 5)
- N1 nit"
    older_refused "$1" "line 6: - The settings file" || return 1
    older_report correctness "### Older faults
#### O1 The settings file is written over
Proof: ran it"
    older_refused "$1" "line 6: #### O1 The settings file" || return 1
    older_report correctness "### Older faults
- O1 proven -- a.c:1 -- Proof: x -- Fix: y

- a second one without an id -- a.c:1 -- Proof: x"
    older_refused "$1" "line 8: - a second one" || return 1
    older_report correctness "### Older faults
none
O1 as a paragraph -- Proof: x"
    older_refused "$1" "line 7: O1 as a paragraph" || return 1
    older_report correctness "### Older faults
- O1 proven -- a.c:1 -- Proof: x -- Fix: y
#### O2 as a heading"
    older_refused "$1" "line 7: #### O2 as a heading"
}
older_row row_older_uncounted "text in the section that is no counted item is refused, and the message names the pass, the line and the shape"
older_mutant row_older_uncounted 's/^        \[ -z "$uncounted" \]/        true/'
row_older_after_end() {
    local end
    for end in "# a pasted shell comment" "Counted: 0 notes total" "**Coverage:** a.c" "Retrieval: none"; do
        older_report correctness "### Older faults
- O1 proven -- a.c:1 -- Proof: x -- Fix: y
$end
- O2 behind the end -- a.c:1 -- Proof: x -- Fix: y"
        older_refused "$1" "line 8: - O2 behind the end" || return 1
        older_report correctness "### Older faults
- O1 proven -- a.c:1 -- Proof: x -- Fix: y
$end
- read a.c
### Notes (max 5)
- N1 nit
- O1 a bullet under Notes"
        older_write "$1" || return 1
    done
}
older_row row_older_after_end "an older fault behind a line that ends the section is refused, and one listed under a later heading is not"
older_mutant row_older_after_end 's/if (un \&\& lost /if (0 /'
older_mutant row_older_after_end 's/lost = (n == 1 \&\& (insec || lost))/lost = (insec || lost)/'
row_older_open_fence() {
    older_report correctness "\`\`\`sh
cmd
### Older faults
- O1 real fault, no proof
### Notes (max 5)
- N1 nit"
    older_refused "$1" "line 5: \`\`\`sh" || return 1
    older_report correctness "### Older faults
- O1 real -- Proof: x
  ~~~
  output
### Notes (max 5)
- N1 nit"
    older_refused "$1" "line 7:   ~~~"
}
older_row row_older_open_fence "a code block left open before or in the section is refused, and the message names the line that opens it"
older_mutant row_older_open_fence 's/if (un \&\& fence != ""/if (0/'
# the stamp counts Notes behind an open block, so the text says why they are missing; those quoted in an item are its text
row_notes_open_fence() {
    older_report correctness "\`\`\`sh
cmd
### Notes (max 5)
- N1 first
- N2 second"
    older_write "$1" && grep -q '"notes":2,"older":0,' "$ostamp" || return 1
    "$1" show --head "$HO" --findings > "$tmp/o.out"
    [ "$(cat "$tmp/o.out")" = "correctness${TAB}${TAB}the code block opened at line 5 is never closed, so the items behind it are not shown" ] || return 1
    older_report correctness "### Notes (max 5)
- N1 quotes a report
  \`\`\`
### Notes
- N2 second"
    older_write "$1" || return 1
    "$1" show --head "$HO" --findings > "$tmp/o.out"
    grep -q "^correctness${TAB}N1${TAB}- N1 quotes" "$tmp/o.out" && grep -q "^correctness${TAB}${TAB}- N2 second\$" "$tmp/o.out" && ! grep -q 'never closed' "$tmp/o.out"
}
older_row row_notes_open_fence "Notes behind a code block that is never closed are counted, and the text says that they are not shown"
older_mutant row_notes_open_fence 's/if (!un \&\& fence != ""/if (0/'
row_older_accepted() {
    local ok
    for ok in none None. NONE "- none" "- None." "(none)" "" "
none
" "- O1 proven -- a.c:1 -- Proof: x
that goes on in the next line
  - and in a bullet of its own
  \`\`\`
- O2 quoted output
  \`\`\`

  a paragraph
#### Detail
more of it
- O2 the next one -- Proof: y"; do
        older_report correctness "### Older faults
$ok
### Notes (max 5)
- N1 nit"
        older_write "$1" || return 1
    done
    older_report correctness "### Notes (max 5)
- N1 nit
\`\`\`
an open block in a report without the section, and the words older faults
\`\`\`md
### Older faults
\`\`\`
\`\`\`"
    older_write "$1"
}
older_row row_older_accepted "'none' in every spelling, an empty section, the text under a counted item and an open block without the section are not refused"
older_mutant row_older_accepted 's/ \&\& t != "none"//'
older_mutant row_older_accepted 's/ind < first + 2 \&\& \$0/$0/'
row_older_none_reason() {
    local ok
    for ok in "None. O1 of the last panel is fixed." "none, both are fixed" "**None**: a.c is new" "- None; see b.c" "None -- I looked at a.c" "None $(printf '\342\200\224') a.c is new"; do
        older_report correctness "### Older faults
$ok"
        older_write "$1" && grep -q '"older":0,' "$ostamp" || return 1
        older_report correctness "### Older faults
$ok
- O2 but this one -- a.c:1 -- Proof: x"
        older_write "$1" && grep -q '"older":1,' "$ostamp" || return 1
    done
    older_report correctness "### Older faults
None of the callers checks the file"
    older_refused "$1" "line 6: None of the callers" || return 1
    older_report correctness "### Older faults
None. I looked at a.c.
The settings file is written over"
    older_refused "$1" "line 7: The settings file"
}
older_row row_older_none_reason "'None.' with a reason behind it is accepted as the first line, an item after it counts, and other text is refused"
older_mutant row_older_none_reason 's/ \&\& !why / /'

row_older_mentions() {
    older_report correctness "### Notes (max 5)
- N1 O1 is an older fault, says the last report; the older faults are gone
- O1 a bullet under Notes
- N2 quotes a report:
  \`\`\`markdown
### Older faults
- O1 quoted, no proof
  \`\`\`
> ### Older faults
> - O2 quoted, no proof
~~~
## Older faults
- O3 quoted, no proof
\`\`\`
~~~
Counted: 2 notes total, 0 unproven observations dropped
Coverage: read O1
- O4 the older faults of the last panel"
    older_write "$1" || return 1
    grep -q '"notes":2,"older":0,' "$ostamp"
}
older_row row_older_mentions "O1 or the words in prose, a quotation or a code block are no finding"
older_mutant row_older_mentions 's/else if (n >= 3 /else if (0 /'

# without the section: the pass line of today with one new count, and nothing else moved
row_older_absent() {
    older_report correctness "### Notes (max 5)
- N1 nit"
    older_write "$1" || return 1
    printf '    {"name":"correctness","verdict":"CLEAN","blockers":0,"important":0,"notes":1,"important_ids":[],"report":".claude/.pr-checks/reviews/%s-correctness.md","sha256":"%s"}\n' \
        "$HO" "$(shasum -a 256 "$R/o-correctness.md" | awk '{print $1}')" > "$tmp/o.want"
    grep '^    {"name":' "$ostamp" | sed 's/"older":0,//' | cmp -s - "$tmp/o.want" && [ "$(grep -c '"older":0,' "$ostamp")" -eq 1 ] \
        && [ "$(grep -v '^    ' "$ostamp" | sed 's/": .*//' | tr -d ' "\n')" = '{headbasecardtierforkdforkdtiptsplugin_versionpasses],accepted],blockers_openimportant_open}' ]
}
older_row row_older_absent "a report without the section is stamped as before, apart from \"older\":0"
older_mutant row_older_absent 's/"older":%s,/&"olds":0,/'

# the reader the receipt uses: every line names its pass, an item's first line its id
row_older_text() {
    row_older_counted "$1" || return 1
    "$1" show --head "$HO" --findings > "$tmp/o.out"
    [ "$(cut -f1,2 "$tmp/o.out" | tr '\t\n' ': ')" = "correctness:O1 correctness:O2 correctness: correctness: correctness: correctness: correctness: correctness:O4 correctness:N1 " ] || return 1
    grep -q "^correctness${TAB}N1${TAB}- N1 nit\$" "$tmp/o.out" || return 1
    echo tampered >> "$wo/.claude/.pr-checks/reviews/$HO-correctness.md"
    "$1" show --head "$HO" --findings > "$tmp/o.out"
    [ "$(wc -l < "$tmp/o.out" | tr -d ' ')" = 1 ] && grep -q "^correctness${TAB}${TAB}.*missing or does not match its hash" "$tmp/o.out"
}
older_row row_older_text "show --findings prints the text of every older fault and Note, and says when a saved report is not the stamped one"
older_mutant row_older_text 's/^        if \[ "$(_rs_sha "$main_root\/$rp")" != "${sum:-none}" \]/        if false/'

# the contract, the preamble and the three reviewers say it in the same words, once each
same=$(grep -h '^[^|]*older fault\*\* .`O1`' "$repo_root/plugins/maxine-agents/docs/review-contract.md" "$repo_root/plugins/maxine-agents/docs/reviewer-preamble.md" \
    "$repo_root"/plugins/maxine-agents/agents/review-*.md | sed 's/^[- ]*//' | sort | uniq -c | sed 's/^ *//')
case "$same" in
    *"
"*|'') report "older: five files carry one sentence (got: $same)" 1 ;;
    "5 "*"neither made nor made worse"*"proof"*"never a Note"*) report "older: five files carry one sentence" 0 ;;
    *) report "older: five files carry one sentence (got: $same)" 1 ;;
esac
grep -A1 '^### Older faults$' "$repo_root/plugins/maxine-agents/docs/review-contract.md" | grep -q '^- O1 .*-- Proof: '
report "older: the contract's report shape holds the section" $?
grep -nE 'Pre-existing problems|no proof needed' "$repo_root/plugins/maxine-agents/docs/review-contract.md" "$repo_root/plugins/maxine-agents/docs/reviewer-preamble.md" \
    "$repo_root"/plugins/maxine-agents/agents/review-*.md >/dev/null
report "older: no file still calls such a fault a Note or lets it go unproven" "$([ $? -eq 1 ] && echo 0 || echo 1)"

cd "$tmp" || exit 1

echo
if [ "$fail" -eq 0 ]; then echo "check-review-stamp: all passed"; exit 0; fi
echo "check-review-stamp: $fail failure(s)" >&2
exit 1
