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
# no-tool-path.sh records each shadow dir it makes in this list; the trap removes exactly those, last, and the list lies outside $tmp for that
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
. "$script_dir/lib/shadow-dirs.sh"
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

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
    grep '^    {"name":' "$ostamp" | sed 's/"older":0,//; s/,"source":"unknown"}$/}/' | cmp -s - "$tmp/o.want" && [ "$(grep -c '"older":0,' "$ostamp")" -eq 1 ] \
        && [ "$(grep -v '^    ' "$ostamp" | sed 's/": .*//' | tr -d ' "\n')" = '{headbasecardtierforkdforkdtiptsplugin_versionpasses],accepted],blockers_openimportant_open}' ]
}
older_row row_older_absent "a report without the section is stamped as before, apart from \"older\":0 and the mark of its source"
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

# --- whose words a stamped report holds: the spawn-ledger hook records the checksum of a handed-in report, write compares ------
# Each row takes the root of a plugin copy, so that a mutant of any of the three scripts can be run through it.
wh="$tmp/handed"; make_fixture_repo "$wh" '{"enabled": true}'; cd "$wh" || exit 1
git commit -q -m config; git checkout -q -b lane
commit_file src/h.c "int h;" "code h"
HH=$(git rev-parse HEAD); SH=$(printf '%s' "$HH" | cut -c1-7); BH=$(git rev-parse main)
hstamp="$wh/.claude/.pr-checks/review-$HH.json"; hled="$wh/.git/maxine-agents/agents"
hp="$repo_root/plugins/maxine-agents"; hm="$tmp/handed-plugin"; cp -R "$hp" "$hm"
hand_row() { if "$1" "$hp"; then report "handed-in: $2" 0; else report "handed-in: $2 ($1: $(head -c 400 "$tmp/h.out" | tr '\n' ' '))" 1; fi; }
# hand_mutant <row> <file under the plugin> <sed program>
hand_mutant() {
    sed "$3" "$hp/$2" > "$hm/$2"
    if cmp -s "$hp/$2" "$hm/$2"; then report "handed-in: mutant of $1 changes ${2##*/}" 1; return; fi
    if "$1" "$hm"; then report "handed-in: $1 goes red on its mutant" 1; else report "handed-in: $1 goes red on its mutant" 0; fi
    cp "$hp/$2" "$hm/$2"
}
# hand_json <file> [escaped]: the text as the inside of a JSON string, every sign outside ASCII as \u escapes with `escaped`
hand_json() {
    HJ_ESC="${2:-}" perl -MEncode -0777 -ne '$_ = decode("UTF-8", $_); s/(["\\])/\\$1/g; s/\n/\\n/g; s/\t/\\t/g; s/\r/\\r/g; s/\x00/\\u0000/g;
        s/([^\x00-\x7f])/my $c = ord $1; $c > 0xffff ? sprintf("\\u%04x\\u%04x", 0xd800 + (($c - 0x10000) >> 10), 0xdc00 + (($c - 0x10000) & 0x3ff)) : sprintf("\\u%04x", $c)/ge if $ENV{HJ_ESC};
        print encode("UTF-8", $_)' "$1"
}
# hand_in <plugin> <agent> <report file> [escaped]: a running agent hands the text in, the reviewer of the text's pass unless hand_type
# names another type; rc 1 when the hook fails or prints
hand_in() {
    local type="${hand_type:-maxine-agents:review-$(sed -n 's/^ *## review-\([a-z]*\) -- .*/\1/p' "$3" | head -1)}"
    mkdir -p "$hled"; [ -f "$hled/$2.json" ] || printf '{"agent":"%s","type":"%s","state":"running","spawn_ts":1}\n' "$2" "$type" > "$hled/$2.json"
    printf '{"session_id":"s1","hook_event_name":"SubagentStop","agent_id":"%s","last_assistant_message":"%s","stop_reason":"end_turn"}' "$2" "$(hand_json "$3" "${4:-}")" \
        | "$1/hooks/agent-spawn-ledger.sh" > "$tmp/h.hook" 2>&1 || return 1
    [ ! -s "$tmp/h.hook" ]
}
hand_forget() { rm -rf "${hled:?}" "${hstamp:?}"; }
hand_write() { rm -f "$hstamp"; MAXINE_AGENTS_REVIEW_SAMEPLACES=off "$1/scripts/review-stamp.sh" write --head "$HH" --base "$BH" --card LOOP1 --pass correctness="$2" > "$tmp/h.out" 2>&1; }
hand_mark() { sed -n 's/^    {"name":"'"$1"'",.*"source":"\([a-z-]*\)"}.*/\1/p' "${2:-$hstamp}" 2>/dev/null; }
hand_recorded() { grep -ho '[a-z]*@[0-9a-f]\{7\}=[0-9a-f]\{64\}' "$hled"/*.json 2>/dev/null; }

hr="$R/h.md"
{
    printf '## review-correctness -- LOOP1 @ %s\nVerdict: CLEAN\n### Blockers\nnone\n### Important\nnone\n### Notes (max 5)\n' "$SH"
    printf -- '- N1 a sign \342\200\224 and \360\237\230\200, a "quote", a back\\slash, \\n as text\n  second line of N1\n\n| a\tb | c |\n|---|---|\n'
    printf 'Counted: 1 notes total, 0 unproven observations dropped\n'
} > "$hr"

row_hand_match() {
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    [ "$(hand_recorded)" = "correctness@$SH=$(shasum -a 256 "$hr" | cut -c1-64)" ] || return 1
    ! grep -rq 'second line of N1' "$wh/.git/maxine-agents" "$wh/.claude" || return 1
    hand_write "$1" "$hr" || return 1
    [ "$(hand_mark correctness)" = handed-in ] && ! grep -q 'not the text' "$tmp/h.out"
}
hand_row row_hand_match "the hook records pass, commit and checksum of a report, not its text, and write marks the pass handed-in"
hand_mutant row_hand_match scripts/review-stamp.sh 's/mark=handed-in/mark=not-matched/'

row_hand_ways() {
    local jqs form first="" sum
    for jqs in 1 0; do for form in "" escaped; do
        hand_forget; _MAXINE_AGENTS_HAS_JQ=$jqs hand_in "$1" a1 "$hr" $form || return 1
        sum=$(hand_recorded); [ -n "$sum" ] && [ "$sum" = "${first:=$sum}" ] || return 1
    done; done
}
hand_row row_hand_ways "a dash and an emoji as \\u escapes, a tab and a backslash give one checksum, with jq and without"
hand_mutant row_hand_ways lib/devloop-json.awk 's/if (e == "t") { buf = buf "\\t" }/if (e == "t") { buf = buf " " }/'

# hand_same <plugin> <file>...: each file is stamped as the report of the row above
hand_same() {
    local p="$1" f; shift
    for f in "$@"; do hand_write "$p" "$f" && [ "$(hand_mark correctness)" = handed-in ] || return 1; done
}
sed "s/\$/$(printf '\r')/" "$hr" > "$R/h-crlf.md"
{ sed 's/$/ 	/' "$hr"; printf '\n  \n'; } > "$R/h-trail.md"
sed 's/^/  /' "$hr" > "$R/h-indent.md"
row_hand_space() { hand_forget; hand_in "$1" a1 "$hr" || return 1; hand_same "$1" "$R/h-crlf.md" "$R/h-trail.md"; }
hand_row row_hand_space "line endings and white space at the end of a line or of the text do not matter"
hand_mutant row_hand_space scripts/agent-watchdog.sh 's/match(\$0, \/\.\*\[^ \\t\\r\\f\\v\]/match($0, \/.*[^\\r]/'
row_hand_indent() {
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    hand_same "$1" "$R/h-indent.md" || return 1
    "$1/scripts/review-stamp.sh" show --head "$HH" --findings | grep -q "^correctness${TAB}N1${TAB}- N1 a sign" || return 1
    hand_forget; hand_in "$1" a1 "$R/h-indent.md" || return 1
    hand_same "$1" "$hr"
}
hand_row row_hand_indent "one indentation that every line shares does not matter, in the file or in what the hook sees"
hand_mutant row_hand_indent scripts/agent-watchdog.sh 's/length(ind) + 1)/1)/'

sed 's/a sign/one sign/' "$hr" > "$R/h-word.md"
grep -v 'second line' "$hr" > "$R/h-drop.md"
awk '/^- N1/{held = $0; next} {print} held != "" {print held; held = ""}' "$hr" > "$R/h-move.md"
sed 's/^  second/    second/' "$hr" > "$R/h-shift.md"
row_hand_changed() {
    local f
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    for f in word drop move shift; do
        ! cmp -s "$hr" "$R/h-$f.md" || return 1
        hand_write "$1" "$R/h-$f.md" || return 1
        [ "$(hand_mark correctness)" = not-matched ] || return 1
        [ "$(grep -c "pass 'correctness'.*save it.*handed in" "$tmp/h.out")" = 1 ] || return 1
    done
}
hand_row row_hand_changed "a changed word, a dropped, a moved or a shifted line is not-matched: one line says so and what to do, and it is stamped"
hand_mutant row_hand_changed scripts/review-stamp.sh 's/\*"=${sum:-none}"\*)/*=*)/'

row_hand_unknown() {
    hand_forget; hand_write "$1" "$hr" && [ "$(hand_mark correctness)" = unknown ] || return 1
    # records of another pass and of another commit are none for this one
    sed '1s/correctness/security/' "$hr" > "$R/h-other1.md"; sed "1s/$SH/0000000/" "$hr" > "$R/h-other2.md"
    hand_in "$1" a1 "$R/h-other1.md" && hand_in "$1" a2 "$R/h-other2.md" && [ "$(hand_recorded | wc -l | tr -d ' ')" = 2 ] || return 1
    MAXINE_AGENTS_REVIEW_REPORTSOURCE=block hand_write "$1" "$hr" || return 1
    [ "$(hand_mark correctness)" = unknown ] && [ "$(wc -l < "$tmp/h.out" | tr -d ' ')" = 1 ]
}
hand_row row_hand_unknown "no record for the pass and the commit is unknown: nothing is said, and block stamps it"
hand_mutant row_hand_unknown scripts/review-stamp.sh 's/"") mark=unknown ;;//'

row_hand_block() {
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    MAXINE_AGENTS_REVIEW_REPORTSOURCE=block hand_write "$1" "$R/h-word.md"; [ $? -eq 2 ] || return 1
    [ ! -f "$hstamp" ] && grep -q "pass 'correctness'.*save it.*handed in" "$tmp/h.out" || return 1
    MAXINE_AGENTS_REVIEW_REPORTSOURCE=block hand_write "$1" "$hr" && [ "$(hand_mark correctness)" = handed-in ]
}
hand_row row_hand_block "block refuses a report that is not the one handed in, leaves no stamp, and stamps the right one"
hand_mutant row_hand_block scripts/review-stamp.sh 's/"$source_mode" != block/"$source_mode" != never/'

row_hand_off() {
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    MAXINE_AGENTS_REVIEW_REPORTSOURCE=off hand_write "$1" "$R/h-word.md" || return 1
    [ "$(wc -l < "$tmp/h.out" | tr -d ' ')" = 1 ] && ! grep -q '"source"' "$hstamp"
}
hand_row row_hand_off "off says nothing and writes no mark"
hand_mutant row_hand_off scripts/review-stamp.sh 's/"$source_mode" != off/"$source_mode" != never/'

row_hand_value() {
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    sed '1s/correctness/spec/' "$hr" > "$R/h-spec.md"
    printf '{"enabled": true, "review": {"reportSource": "Block"}}' > "$wh/.claude/maxine-agents.json"
    "$1/scripts/review-stamp.sh" write --head "$HH" --base "$BH" --pass correctness="$R/h-word.md" --pass spec="$R/h-spec.md" > "$tmp/h.out" 2>&1; rc=$?
    printf '{"enabled": true}' > "$wh/.claude/maxine-agents.json"
    [ "$rc$(hand_mark correctness)$(hand_mark spec)" = 0not-matchedunknown ] && [ "$(grep -c "reportSource is 'Block'" "$tmp/h.out")" = 1 ]
}
hand_row row_hand_value "a value of the config that is none of the three is named once and read as report"
hand_mutant row_hand_value scripts/review-stamp.sh 's/; m=report ;;/; m=block ;;/'

row_hand_resumed() {
    hand_forget; hand_in "$1" a1 "$hr" && hand_in "$1" a1 "$R/h-word.md" && hand_in "$1" a1 "$hr" || return 1
    [ "$(hand_recorded | wc -l | tr -d ' ')" = 2 ] && [ "$(ls "$hled" | wc -l | tr -d ' ')" = 1 ] || return 1
    hand_same "$1" "$hr" "$R/h-word.md"
}
hand_row row_hand_resumed "a resumed agent's second report is a second record, and either one matches"
hand_mutant row_hand_resumed scripts/agent-watchdog.sh 's/"${had:+$had }/"/'

row_hand_others() {
    local f="$R/h-none.md" l
    hand_forget
    for l in "I looked at it" "## review-correctness -- LOOP1 @ ${SH}9" "## review-taste -- LOOP1 @ $SH" "## review-correctness: LOOP1 @ $SH" "# review-correctness -- LOOP1 @ $SH"; do
        { printf '%s\n' "$l"; cat "$hr"; } > "$f"
        hand_in "$1" a1 "$f" || return 1
    done
    printf '' > "$f"; hand_in "$1" a1 "$f" || return 1
    [ -z "$(hand_recorded)" ] && grep -q '"state":"done"' "$hled/a1.json" || return 1
    { printf '\n \n'; cat "$hr"; } > "$f"; hand_in "$1" a1 "$f" && [ -n "$(hand_recorded)" ] && hand_same "$1" "$hr" "$f" || return 1
    hand_forget; hand_in "$1" a1 "$hr" && hand_same "$1" "$f"
}
hand_row row_hand_others "only a text whose first line that is not empty has the form write demands is recorded, and empty lines before it do not matter"
hand_mutant row_hand_others scripts/agent-watchdog.sh 's/from = NR/from = 1/'
hand_mutant row_hand_others scripts/agent-watchdog.sh 's/\[\[ "$first" =~ $re \]\] ||/[[ "$text" =~ ${re#^} ]] ||/'

row_hand_reviewer() {
    hand_forget; hand_in "$1" a1 "$hr" && hand_type=maxine-agents:swarm-implementer hand_in "$1" a2 "$R/h-word.md" || return 1
    [ "$(hand_recorded | wc -l | tr -d ' ')" = 2 ] && hand_write "$1" "$R/h-word.md" && [ "$(hand_mark correctness)" = not-matched ] || return 1
    MAXINE_AGENTS_REVIEW_REPORTSOURCE=block hand_write "$1" "$R/h-word.md"; [ $? -eq 2 ] || return 1
    hand_same "$1" "$hr" || return 1
    hand_forget; hand_type=general-purpose hand_in "$1" a1 "$hr" && [ -n "$(hand_recorded)" ] || return 1
    MAXINE_AGENTS_REVIEW_REPORTSOURCE=block hand_write "$1" "$hr" && [ "$(hand_mark correctness)" = unknown ]
}
hand_row row_hand_reviewer "only what an agent of the type review-<pass> handed in counts: a helper's shortened copy is not-matched, a general agent's report unknown"
hand_mutant row_hand_reviewer scripts/review-stamp.sh 's/\[^\\"\]\*review-$name/[^\\"]*/'

perl -pe 's/a sign/a sign\0 as it was/' "$hr" > "$R/h-nul.md"; perl -pe 's/a sign/a sign\0 as it is not/' "$hr" > "$R/h-nul2.md"
row_hand_nul() {
    local jqs
    for jqs in 1 0; do
        hand_forget; _MAXINE_AGENTS_HAS_JQ=$jqs hand_in "$1" a1 "$R/h-nul.md" && hand_write "$1" "$R/h-nul2.md" || return 1
        [ "$(hand_mark correctness)" = not-matched ] && grep -q 'a sign as it is not' "$wh/.claude/.pr-checks/reviews/$HH-correctness.md" || return 1
        [ "$jqs" = 0 ] || hand_same "$1" "$R/h-nul.md" || return 1
    done
}
hand_row row_hand_nul "the text behind a NUL byte is kept and compared"
hand_mutant row_hand_nul scripts/agent-watchdog.sh "s/LC_ALL=C tr -d '.000' | //"

# 1 MB is more than the pipes hold, so its writer comes to the end only when somebody reads it all
# a CI runner can start its jobs with SIGPIPE ignored, which no shell can undo: perl sets it back to its default for the script
row_hand_unread() {
    hand_forget; rm -f "$tmp/h.all"; hand_in "$1" a1 "$R/h-other2.md" || return 1
    { printf 'I looked at ## review-x\n' && awk 'BEGIN { for (i = 0; i < 16384; i++) printf "%063d\n", i }' && : > "$tmp/h.all"; } 2>/dev/null \
        | perl -e '$SIG{PIPE} = "DEFAULT"; exec @ARGV or exit 127' "$1/scripts/agent-watchdog.sh" report a1
    [ ! -e "$tmp/h.all" ]
}
hand_row row_hand_unread "a text whose first line is no review heading is not read to its end"
hand_mutant row_hand_unread scripts/agent-watchdog.sh 's/) != want) exit/) != want) next/'

# git worktree list is what the end beat runs between its read of the record and its save
row_hand_meanwhile() {
    hand_forget; hand_in "$1" a1 "$hr" || return 1
    printf '#!/bin/bash\n[ "$1 $2" != "worktree list" ] || "%s" report a1 < "%s"\nexec "%s" "$@"\n' "$1/scripts/agent-watchdog.sh" "$R/h-word.md" "$hgit" > "$tmp/hgitbin/git"
    PATH="$tmp/hgitbin:$PATH" "$1/scripts/agent-watchdog.sh" beat a1 end SubagentHandback || return 1
    [ "$(hand_recorded | wc -l | tr -d ' ')" = 2 ] && grep -q '"state":"done"' "$hled/a1.json"
}
hgit=$(command -v git); mkdir -p "$tmp/hgitbin"; printf '' > "$tmp/hgitbin/git"; chmod +x "$tmp/hgitbin/git"
hand_row row_hand_meanwhile "a checksum recorded while the end beat of the hand-back is at work stays in the record"
hand_mutant row_hand_meanwhile scripts/agent-watchdog.sh 's/\[ -z "$sums" \] ||/true ||/'

# the stand-in for shasum notes what the ledger holds when it is called, then fails; the arguments of every start are noted too
mkdir -p "$tmp/hbin"
printf '#!/bin/bash\ncat "%s"/a1.json > "%s"\nps -A -o args= | grep "second line of N1" | grep -v grep >> "%s"\ncat >/dev/null\nexit 1\n' "$hled" "$tmp/h.seen" "$tmp/h.ps" > "$tmp/hbin/shasum"
chmod +x "$tmp/hbin/shasum"
row_hand_best_effort() {
    hand_forget; rm -f "$tmp/h.seen" "$tmp/h.ps"
    PATH="$tmp/hbin:$PATH" hand_in "$1" a1 "$hr" || return 1
    grep -q '"state":"done"' "$tmp/h.seen" && [ ! -s "$tmp/h.ps" ] && grep -q '"state":"done"' "$hled/a1.json" && [ -z "$(hand_recorded)" ]
}
hand_row row_hand_best_effort "the completion is on record before the checksum starts, no argument holds the text, and a failing checksum changes nothing"
hand_mutant row_hand_best_effort hooks/agent-spawn-ledger.sh 's/"$wd" complete "$agent_id" --reason/"$wd" list "$agent_id" --reason/'
hand_mutant row_hand_best_effort scripts/agent-watchdog.sh 's/| shasum -a 256 /| \/bin\/bash -c "shasum; true" "$text" /'

commit_file src/h2.c "int h2;" "rework h"
HH2=$(git rev-parse HEAD); hstamp2="$wh/.claude/.pr-checks/review-$HH2.json"
mkreport "$R/h-imp.md" spec "$SH" ACCEPT-WITH-FINDINGS 0 I1
sed '1s/correctness/security/' "$hr" > "$R/h-sec.md"; sed 's/a sign/one sign/' "$R/h-sec.md" > "$R/h-sec2.md"
# hand_panel <plugin> [spec report] [accepted]: the panel's own stamp: correctness as handed in, security changed, spec without a record, I1 open
hand_panel() {
    hand_forget; rm -f "$hstamp2"
    hand_in "$1" a1 "$hr" && hand_in "$1" a2 "$R/h-sec.md" || return 1
    "$1/scripts/review-stamp.sh" write --head "$HH" --base "$BH" --card LOOP1 --pass correctness="$hr" --pass security="$R/h-sec2.md" --pass spec="${2:-$R/h-imp.md}" ${3:+--accepted "$3"} > "$tmp/h.out" 2>&1
}
row_hand_carried() {
    local rs1="$1/scripts/review-stamp.sh"
    hand_panel "$1" || return 1
    "$rs1" amend --head "$HH2" --from "$HH" --accepted "spec:I1: fixed" > "$tmp/h.out" 2>&1 || return 1
    [ "$(hand_mark correctness "$hstamp2") $(hand_mark security "$hstamp2") $(hand_mark spec "$hstamp2")" = "handed-in not-matched unknown" ] || return 1
    "$rs1" check --head "$HH2" --tier H > "$tmp/h.out" 2>&1 || return 1
    grep -q 'passes correctness,security,spec, reports handed-in,not-matched,unknown$' "$tmp/h.out" || return 1
    # a stamp of an older version has no marks
    sed 's/,"source":"[a-z-]*"//' "$hstamp2" > "$tmp/h.old" && cp "$tmp/h.old" "$hstamp2" && ! grep -q '"source"' "$hstamp2" || return 1
    "$rs1" check --head "$HH2" --tier H > "$tmp/h.out" 2>&1 && grep -q ', reports unknown,unknown,unknown$' "$tmp/h.out"
}
hand_row row_hand_carried "amend carries the marks, check names them, and a stamp without marks checks clean and reads as unknown"
hand_mutant row_hand_carried scripts/review-stamp.sh 's/^        nrp=/        pl=$(printf "%s" "$pl" | sed "s@,\\"source\\":\\"[a-z-]*\\"@@"); nrp=/'

# --- a refused amend says why, which passes the change needs, and the write line for them ------
rs_q=$(printf '%q' "$hp/scripts/review-stamp.sh")
# amend_no <what is refused> <reason> <passes> <head, base and card of the write line> <amend arguments...>
amend_no() {
    local label="$1" why="$2" need="$3" want="$4" p; shift 4
    want="  $rs_q write $want"
    for p in $(printf '%s' "$need" | tr ',' ' '); do want="$want --pass $p=REPORT-$p"; done
    out=$("$rs" amend "$@" 2>&1); rc=$?
    if [ "$rc" -eq 2 ] && [ "$(has "$out" "$why")" = 0 ] && [ "$(has "$out" "needs the passes $need")" = 0 ] && printf '%s\n' "$out" | grep -qxF -- "$want"; then
        report "refused amend: $label" 0
    else
        report "refused amend: $label (rc $rc: $(printf '%s' "$out" | tr '\n' ' ' | head -c 700))" 1
    fi
}
hand_panel "$hp"
"$rs" amend --head "$HH2" --from "$HH" --accepted "spec:I1: fixed" >/dev/null 2>&1
commit_file defaults.json "{}" "a change of tier H"
HH3=$(git rev-parse HEAD); SH3=$(printf '%s' "$HH3" | cut -c1-7)
all=correctness,security,spec; two=correctness,spec
at2="--head $HH2 --base $BH --card LOOP1"; at3="--head $HH3 --base $BH --card LOOP1"
amend_no "no --from" "--from <old-sha> is required" "$two" "$at2" --head "$HH2" --card LOOP1 --accepted "spec:I1: x"
amend_no "--from that is no commit" "--from 'nowhere' does not resolve" "$two" "$at2" --head "$HH2" --card LOOP1 --from nowhere --accepted "spec:I1: x"
amend_no "no stamp for --from" "no stamp for $BH" "$two" "$at2" --head "$HH2" --card LOOP1 --from "$BH" --accepted "spec:I1: x"
amend_no "--head that is no commit names all three passes" "--head 'nowhere' does not resolve" "$all" "--head HEAD-SHA --base $BH --card LOOP1" --head nowhere --from "$HH" --accepted "spec:I1: x"
amend_no "--base that is no commit names all three passes" "--base 'nowhere' does not resolve" "$all" "--head $HH2 --base BASE-SHA --card LOOP1" --head "$HH2" --from "$HH" --base nowhere --accepted "spec:I1: x"
amend_no "a malformed --accepted" "accepted entry 'I1 fixed' is not" "$two" "$at2" --head "$HH2" --from "$HH" --accepted "I1 fixed"
amend_no "an --accepted that matches no Important" "matches no Important id" "$two" "$at2" --head "$HH2" --from "$HH" --accepted "spec:I7: x"
amend_no "no --accepted, tier L" "at least one --accepted entry" "$two" "$at2" --head "$HH2" --from "$HH"
report "refused amend: the panel's own stamp gets no advice to go back" "$([ "$(has "$out" "--from")" = 1 ] && echo 0 || echo 1)"
amend_no "no --accepted on an amended stamp, tier H" "at least one --accepted entry -- nothing is open in the stamp for" "$all" "$at3" --head "$HH3" --from "$HH2"
report "refused amend: ... and it names the panel's own stamp" "$(has "$out" "--from $HH")"
cp "$hstamp2" "$tmp/h.keep2"
row_back_closed() {
    hand_panel "$1" "" "spec:I1: known" && cp "$tmp/h.keep2" "$hstamp2" || return 1
    "$1/scripts/review-stamp.sh" amend --head "$HH3" --from "$HH2" > "$tmp/h.out" 2>&1; [ $? -eq 2 ] || return 1
    grep -q 'at least one --accepted entry' "$tmp/h.out" && ! grep -q -- '--from' "$tmp/h.out"
}
hand_row row_back_closed "the way back names no panel stamp whose Importants were all accepted when it was written"
hand_mutant row_back_closed scripts/review-stamp.sh 's/"${open:-0}" != 0/"$own" != "$1"/'
mkreport "$R/h-imp2.md" spec "$SH" ACCEPT-WITH-FINDINGS 0 "I1 I2"
row_back_open() {
    local rs1="$1/scripts/review-stamp.sh"
    hand_panel "$1" "$R/h-imp2.md" "spec:I1: known" && "$rs1" amend --head "$HH2" --from "$HH" --accepted "spec:I2: fixed" > "$tmp/h.out" 2>&1 || return 1
    "$rs1" amend --head "$HH3" --from "$HH2" > "$tmp/h.out" 2>&1; [ $? -eq 2 ] || return 1
    grep -q -- "--from $HH, .*each of its open Importants" "$tmp/h.out" && "$rs1" amend --head "$HH3" --from "$HH" --accepted "spec:I2: fixed" > "$tmp/h.out" 2>&1
}
hand_row row_back_open "the way back: with one Important accepted and one open, it asks for the open one, and works"
rm -f "$wh/.claude/.pr-checks/review-$HH3.json"; hand_panel "$hp"; "$rs" amend --head "$HH2" --from "$HH" --accepted "spec:I1: fixed" >/dev/null 2>&1
amend_no "an Important accepted before, tier H" "spec:I1 is already accepted in the stamp for" "$all" "$at3" --head "$HH3" --from "$HH2" --accepted "spec:I1: again"
report "refused amend: ... and it names the panel's own stamp" "$(has "$out" "--from $HH")"
amend_no "--rebased with --accepted" "--accepted is not allowed" "$two" "$at2" --rebased --head "$HH2" --from "$HH" --accepted "spec:I1: x"
amend_no "--rebased with an open Important" "has open Importants" "$two" "$at2" --rebased --head "$HH2" --from "$HH"
amend_no "--rebased of another change" "is not the old change replayed" "$all" "$at3" --rebased --head "$HH3" --from "$HH2"
amend_no "--rebased with another --old-base" "is not the fork point" "$all" "$at3" --rebased --old-base "$HH" --head "$HH3" --from "$HH2"
git checkout -q -b aside "$BH"; commit_file src/aside.c "int a;" "beside the lane"; HA=$(git rev-parse HEAD); git checkout -q lane
amend_no "a head that is no descendant" "is not an ancestor of" "$two" "--head $HA --base $BH --card LOOP1" --head "$HA" --from "$HH" --accepted "spec:I1: x"
cp "$hstamp" "$tmp/h.keep"; sed 's/"blockers_open": 0/"blockers_open": 1/' "$tmp/h.keep" > "$hstamp"
amend_no "an open Blocker" "has open blockers" "$two" "$at2" --head "$HH2" --from "$HH" --accepted "spec:I1: x"
cp "$tmp/h.keep" "$hstamp"
echo tampered >> "$wh/.claude/.pr-checks/reviews/$HH-spec.md"
amend_no "a damaged saved report" "is missing or does not match its hash" "$two" "$at2" --head "$HH2" --from "$HH" --accepted "spec:I1: x"
report "refused amend: no way out of the amend arm goes past the helper" "$([ "$(sed -n '/^amend)$/,/^    ;;$/p' "$rs" | grep -v '^ *#' | grep -cw exit)" = 0 ] && echo 0 || echo 1)"
# both ways on work as printed: the panel's own stamp, and the write line with a report in each place
hand_panel "$hp"
"$rs" amend --head "$HH3" --from "$HH" --accepted "spec:I1: fixed" >/dev/null 2>&1
report "refused amend: the panel's own stamp is carried to the later head" $?
out=$("$rs" amend --head "$HH3" --from "$HH3" 2>&1)
for p in correctness security spec; do mkreport "$tmp/REPORT-$p" "$p" "$SH3" CLEAN; done
printf '%s\n' "$out" | sed -n 's/^  //p' > "$tmp/h.line"
sed "s#=REPORT-#=$tmp/REPORT-#g" "$tmp/h.line" > "$tmp/h.run"
/bin/bash "$tmp/h.run" > "$tmp/h.out" 2>&1; rc=$?
report "refused amend: the printed line stamps the head once the reports stand in it (rc $rc)" "$([ "$rc" -eq 0 ] && grep -q "wrote $SH3 passes $all blockers_open 0" "$tmp/h.out" && echo 0 || echo 1)"

# --- the list of places: the search for the same fault elsewhere, an answer for each hit ----------------------------
# Rows are functions of the plugin under test, as above. $wp: a card FIX1 of kind fix (cards as files), a branch that changes line 1 of a.c.
wp="$tmp/places-work"; make_fixture_repo "$wp" '{"enabled": true, "kanban": {"source": "files"}}'; cd "$wp" || exit 1
pdir="$wp/.claude/.pr-checks"
mkdir -p src tests kanban/done
for i in FIX1:fix FIX2:fix NEW1:feature ODD1:; do
    printf -- '---\nid: %s\n%s---\n# %s\n' "${i%%:*}" "${i#*:}" "${i%%:*}" | sed 's/^\([a-z][a-z]*\)---$/kind: \1\n---/' > "kanban/done/${i%%:*}.md"
done
printf 'int one(char *s) { return s[4]; }\nint pad;\nint two(char *s) { return s[4]; }\nint two(char *s) { return s[4]; }\nint last;\n' > src/a.c
printf '#!/bin/bash\n# row_cut_short asks for the length\n' > tests/check-cut.sh
echo '.claude/.pr-checks/' > .gitignore; git add -A; git commit -q -m "the fault in four places"
BP=$(git rev-parse HEAD)
git checkout -q -b places
sed '1s/.*/int one(char *s) { return len(s) > 4 ? s[4] : 0; }/' src/a.c > "$tmp/p.c" && cp "$tmp/p.c" src/a.c; git commit -q -a -m "FIX1: ask for the length"
HP=$(git rev-parse HEAD)
# what write calls beside the stamp itself has rows elsewhere: stand-ins that do nothing save the time
pp="$tmp/places-plugin"; cp -R "$hp" "$pp"
for i in risk-tier pr-progress worktree-sweep; do printf '#!/bin/bash\nexit 0\n' > "$pp/scripts/$i.sh"; done
rm -rf "${tmp:?}/places-mutant"; cp -R "$pp" "$tmp/places-mutant"; pm="$tmp/places-mutant"
places_row() { if "$1" "$pp"; then report "places: $2" 0; else report "places: $2 ($1: $(head -c 600 "$tmp/p.out" 2>/dev/null | tr '\n' ' '))" 1; fi; }
# places_mutant <row> <sed program>
places_mutant() {
    sed "$2" "$hp/scripts/review-stamp.sh" > "$pm/scripts/review-stamp.sh"
    if cmp -s "$hp/scripts/review-stamp.sh" "$pm/scripts/review-stamp.sh"; then report "places: a mutant of $1 changes the script ($2)" 1; return; fi
    if "$1" "$pm"; then report "places: $1 goes red on its mutant ($2)" 1; else report "places: $1 goes red on its mutant" 0; fi
    cp "$hp/scripts/review-stamp.sh" "$pm/scripts/review-stamp.sh"
}
p_reset() { rm -rf "${pdir:?}"; git checkout -q -f places 2>/dev/null; git reset -q --hard "$HP"; }
p_run() { local p="$1"; shift; "$p/scripts/review-stamp.sh" "$@" > "$tmp/p.out" 2>&1; }
p_places() { local p="$1"; shift; p_run "$p" places FIX1 --base "$BP" "$@"; }
p_file() { printf '%s/reviews/%s-places.tsv' "$pdir" "${1:-$(git rev-parse HEAD)}"; }
p_rows() { sed '1,/^file	line	text	answer$/d' "$(p_file "${1:-}")"; }
# p_answer <n>=<answer>...: puts the answer behind the last tab of row n
p_answer() {
    local a f; f=$(p_file)
    for a in "$@"; do
        N="${a%%=*}" A="${a#*=}" perl -i -pe 'BEGIN { $in = 0 } if ($in) { if (++$r == $ENV{N}) { s/\t[^\t]*\n\z/\t$ENV{A}\n/ } } $in = 1 if $_ eq "file\tline\ttext\tanswer\n"' "$f"
    done
}
p_write() { # <plugin> <card> [write options...]
    local p="$1" c="$2" h; shift 2; h=$(git rev-parse HEAD)
    mkreport "$R/pl.md" correctness "$(printf '%s' "$h" | cut -c1-7)" CLEAN
    p_run "$p" write --head "$h" --base "$BP" --card "$c" --pass correctness="$R/pl.md" "$@"
}
# p_amend <plugin> <from> [--rebased]
p_amend() { local p="$1" f="$2"; shift 2; [ $# -gt 0 ] || set -- --accepted "correctness:I1: fixed"; p_run "$p" amend --head "$(git rev-parse HEAD)" --from "$f" "$@"; }
p_stamp() { cat "$pdir/review-$(git rev-parse HEAD).json" 2>/dev/null; }
p_counts() { p_stamp | sed -n 's/^  "places": {"rows":\([0-9]*\),"fixed":\([0-9]*\),"safe":\([0-9]*\),"test":\([0-9]*\),"card":\([0-9]*\),"not_checked":\([0-9]*\),"open":\([0-9]*\),.*/\1 \2 \3 \4 \5 \6 \7/p'; }
p_says() { grep -q -- "$1" "$tmp/p.out"; }
p_silent() { ! grep -q 'same fault\|search' "$tmp/p.out"; }
P4='s\[4\]'

row_p_list() {
    p_reset; p_places "$1" --search "$P4" -- src || return 1
    printf 'src/a.c\t1\tint one(char *s) { return s[4]; }\t\nsrc/a.c\t3\tint two(char *s) { return s[4]; }\t\nsrc/a.c\t4\tint two(char *s) { return s[4]; }\t\n' > "$tmp/p.want"
    p_rows > "$tmp/p.got"; cmp -s "$tmp/p.want" "$tmp/p.got" && p_says "3 place(s) with the same fault, 3 without an answer -> $(p_file)"
}
places_row row_p_list "the search runs on the commit the branch started from: a row per hit with file, line, text and no answer, beside the saved reports"
places_mutant row_p_list 's/ -e "$search" "$start" -- / -e "$search" "$head" -- /'

row_p_other() {
    p_reset; p_places "$1" --search 'int (pad|last)' -- src; [ $? -eq 2 ] || return 1
    p_says "none of its hits on .* lies on a line that the commits up to .* change" && [ ! -e "$(p_file)" ] || return 1
    p_places "$1" --search 'no such text' -- src; [ $? -eq 2 ] && p_says 'none of its hits'
}
places_row row_p_other "a search without a hit on a line that the branch changes is refused, and so is one without a hit"
places_mutant row_p_other 's/exit 3 unless $on;//'

# a line that the branch only adds changes no old line: the two lines it stands between count, a line further away does not
row_p_added() {
    p_reset; git reset -q --hard "$BP"
    awk 'NR == 3 { print "int check;" } { print }' src/a.c > "$tmp/p.c" && cp "$tmp/p.c" src/a.c; git commit -q -a -m "FIX1: a check before line 3"
    p_places "$1" --search 'int two' -- src && p_places "$1" --search 'int pad' -- src || return 1
    p_places "$1" --search 'int (one|last)' -- src; [ $? -eq 2 ] && p_says 'none of its hits'
}
places_row row_p_added "a hit beside an added line counts, one further away does not"
places_mutant row_p_added 's/(\$n ? \$n - 1 : 1)/($n ? $n - 1 : 9)/'
places_mutant row_p_added 's/(\$n ? \$n - 1 : 1)/($n ? $n - 1 : -1)/'

row_p_renamed() {
    p_reset; git reset -q --hard "$BP"; git mv src/a.c src/z.c
    sed '3s/.*/int two(char *s) { return at(s, 4); }/' src/z.c > "$tmp/p.c" && cp "$tmp/p.c" src/z.c; git commit -q -a -m "FIX1: rename and fix"
    p_places "$1" --search 'int two' -- src && [ "$(p_rows | cut -f1,2 | tr '\t\n' ': ')" = "src/a.c:3 src/a.c:4 " ] || return 1
    p_places "$1" --search 'int one' -- src; [ $? -eq 2 ]
}
places_row row_p_renamed "a renamed file counts with its old name, and only its changed lines count"
places_mutant row_p_renamed 's/ -M -U0 / --no-renames -U0 /'

row_p_many() {
    p_reset; git reset -q --hard "$BP"
    git checkout -q -b many 2>/dev/null || git checkout -q many; git reset -q --hard "$BP"
    awk 'BEGIN { for (i = 1; i <= 101; i++) print "row " i " s[9]" }' > src/m.c; git add src/m.c; git commit -q -m many
    BM=$(git rev-parse HEAD); sed '1s/9/len/' src/m.c > "$tmp/p.c" && cp "$tmp/p.c" src/m.c; git commit -q -a -m "FIX1: one of them"
    p_run "$1" places FIX1 --base "$BM" --search 's\[9\]' -- src; rc=$?
    [ "$rc" -eq 2 ] && p_says "more than 100 places: narrow the search or cut the card" && [ ! -e "$(p_file)" ] || return 1
    p_run "$1" places FIX1 --base "$BM" --search '^row .* s\[9\]' -- src ':!src/none.c'; [ $? -eq 2 ] || return 1
    p_run "$1" places FIX1 --base "$BM" --search 'row ([1-9]|[1-9][0-9]|100) s\[9\]' -- src && [ "$(p_rows | wc -l | tr -d ' ')" = 100 ]
}
places_row row_p_many "101 hits are refused, 100 are not"
places_mutant row_p_many 's/ if @hit > 100/ if @hit > 101/'

row_p_refused() {
    p_reset; rm -f "$tmp/p.ran"
    p_places "$1" --search 's[4' -- src; [ $? -eq 2 ] && p_says "fatal: .*'s\[4': ." || return 1
    p_places "$1" --search "x\$(touch $tmp/p.ran)\`touch $tmp/p.ran\`" -- "\$(touch $tmp/p.ran)" '*'; [ $? -eq 2 ] || return 1
    p_places "$1" --search '--open-files-in-pager=touch' -- --help; [ $? -eq 2 ] && p_says 'none of its hits' || return 1
    [ ! -e "$tmp/p.ran" ] && [ ! -e "$(p_file)" ]
}
places_row row_p_refused "an expression that git refuses is refused with git's words, and no expression or path runs or reads as an option"
places_mutant row_p_refused 's/RS_WHY=$(LC_ALL=C tr/RS_WHY=x; : $(LC_ALL=C tr/'
places_mutant row_p_refused 's/ -e "$search" "$start" -- / "$start" "$search" -- /'

row_p_usage() {
    p_reset; local nl=$'\n'
    p_run "$1" places; [ $? -eq 2 ] && p_says usage || return 1
    p_places "$1" -- src; [ $? -eq 2 ] && p_says "is required" || return 1
    p_places "$1" --search "a${nl}int" -- src; [ $? -eq 2 ] && p_says 'one line' || return 1
    p_places "$1" --search "$P4" -- "src${nl}x"; [ $? -eq 2 ] && p_says 'one line'
}
places_row row_p_usage "no card, no search and a line break in the search or a path are refused"
places_mutant row_p_usage 's/\*\[\[:cntrl:\]\]\*)/*nothing*)/'

pgit=$(command -v git); mkdir -p "$tmp/pgitbin"
printf '#!/bin/bash\n[ -z "${PGIT_LOG:-}" ] || printf "%%s\\n" "$*" >> "$PGIT_LOG"\ncase " $* " in *" ${PGIT_SLOW:-grep} "*) sleep 30 ;; esac\nexec "%s" "$@"\n' "$pgit" > "$tmp/pgitbin/git"; chmod +x "$tmp/pgitbin/git"
# an awk that ends the look-up of test names, and only that, as the time limit does
printf '#!/bin/bash\ncase "${PAWK_LATE:-}$*" in (yes*"want["*) exit 124 ;; esac\nexec "%s" "$@"\n' "$(command -v awk)" > "$tmp/pgitbin/awk"; chmod +x "$tmp/pgitbin/awk"
row_p_slow() {
    p_reset
    ( PATH="$tmp/pgitbin:$PATH"; REVIEW_STAMP_PLACES_TIMEOUT=1 p_places "$1" --search "$P4" -- src ); [ $? -eq 2 ] && p_says 'did not finish in time' && [ ! -e "$(p_file)" ]
}
places_row row_p_slow "a search that does not end is stopped and refused"

# every kind of text: a tab, a CR, bytes that are no UTF-8, an umlaut, a long line, an answer and a credential as text; a name with a blank, a dash, an umlaut
row_p_text() {
    local long f; long=$(awk 'BEGIN { for (i = 0; i < 400; i++) printf "\303\244" }')
    p_reset; git reset -q --hard "$BP"; git checkout -q -B texts
    f="$(printf '\303\274ber mein.c')"
    printf '\ts[5]\tsafe: it says so\r\ns[5] \377\376\ns[5] %s\ns[5] %sx\ns[5] \303\274\nfixed s[5]\ns[5] a\rb \033[31m\n' "$long" "$long" > "$f"
    printf 's[5]\n' > ./-dash.c; git add -A; git commit -q -m texts; BT=$(git rev-parse HEAD)
    printf 'len(5)\n' > ./-dash.c; git commit -q -a -m "FIX1: one"
    p_run "$1" places FIX1 --base "$BT" --search 's\[5\]' -- "$f" -dash.c || return 1
    [ "$(p_rows | wc -l | tr -d ' ')" = 8 ] && [ "$(p_rows | awk -F '\t' 'NF != 4 || $4 != "" { b++ } END { print b + 0 }')" = 0 ] || return 1
    p_rows > "$tmp/p.got"; perl -ne 'exit 1 unless utf8::decode($_); exit 1 if /[\x00-\x08\x0b-\x1f\x7f]/' "$tmp/p.got" || return 1
    grep -qxF -- "$(printf -- '-dash.c\t1\ts[5]\t')" "$tmp/p.got" && grep -qF "$(printf '%s\t1\t' "$f")"'\ts[5]\tsafe: it says so'"$(printf '\t')" "$tmp/p.got" \
        && grep -qF 's[5] \xff\xfe' "$tmp/p.got" && grep -qF "$(printf 's[5] \303\274')" "$tmp/p.got" && grep -qF 's[5] a\x0db \x1b[31m' "$tmp/p.got" || return 1
    [ "$(grep -c 'cut: [0-9]* bytes, checksum' "$tmp/p.got")" = 2 ] && [ "$(grep 'cut: ' "$tmp/p.got" | cut -f3 | sort -u | wc -l | tr -d ' ')" = 2 ] \
        && [ "$(awk '{ print length($0) }' "$tmp/p.got" | sort -n | tail -1)" -lt 400 ] || return 1
    # the same again: each row finds its answer, whatever its text
    p_answer 1="safe: a" 2="safe: b" 3="safe: c" 4="safe: d" 5="safe: e" 6="safe: f" 7="safe: g" 8="safe: h"; p_rows > "$tmp/p.want"
    p_run "$1" places FIX1 --base "$BT" --search 's\[5\]' -- "$f" -dash.c && p_rows > "$tmp/p.got" && cmp -s "$tmp/p.want" "$tmp/p.got"
}
places_row row_p_text "each kind of text and of file name gives one row of four fields, readable, and is found again"
places_mutant row_p_text 's/ unless utf8::decode($u);/;/'
places_mutant row_p_text 's/s\/\\t\/\\\\t\/g; //'
places_mutant row_p_text 's/$s .= sprintf .*/;/'

row_p_asked() {
    local m
    for m in report ""; do
        p_reset; MAXINE_AGENTS_REVIEW_SAMEPLACES=$m p_write "$1" FIX1 || return 1
        p_says "FIX1 is a fix, and nothing shows the search" && p_says 'places FIX1 --search' && p_says -- '--no-search' && [ -z "$(p_counts)" ] && [ -n "$(p_stamp)" ] || return 1
    done
    p_reset; MAXINE_AGENTS_REVIEW_SAMEPLACES=block p_write "$1" FIX1; [ $? -eq 2 ] && p_says "nothing shows the search" && [ -z "$(p_stamp)" ] || return 1
    p_reset; MAXINE_AGENTS_REVIEW_SAMEPLACES=off p_write "$1" FIX1 && p_silent && [ -n "$(p_stamp)" ] || return 1
    p_places "$1" --search "$P4" -- src && MAXINE_AGENTS_REVIEW_SAMEPLACES=off p_write "$1" FIX1 && p_silent && [ -z "$(p_counts)" ] || return 1
    MAXINE_AGENTS_REVIEW_SAMEPLACES=off p_write "$1" FIX1 --no-search 'one text' && [ -z "$(p_stamp | jq -r '.no_search // ""')" ] \
        && [ "$(grep -c 'is off, so the reason given with --no-search is not recorded' "$tmp/p.out")" = 1 ] && ! p_says 'say so for'
}
places_row row_p_asked "without a list, report says what is missing and stamps, block refuses, off is silent"
places_mutant row_p_asked 's/\[ "$mode" != block \] ||/true ||/'
places_mutant row_p_asked 's/\[ "$mode" != off \] \&\& //'
places_mutant row_p_asked 's/^    if \[ -n "$no_search" \] \&\& \[ "$places_mode" = off \]; then/    if false; then/'

# off, by amend: no list and no reason in the new stamp, and the tracker is not asked, whatever the old stamp has
row_p_off_amend() {
    local with
    for with in list reason; do
        p_reset; mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
        p_places "$1" --search "$P4" -- src && p_answer 1="card: FIX2" 2=fixed && cp "$(p_file)" "$tmp/p.full" || return 1
        if [ "$with" = reason ]; then set -- "$1" --no-search 'one text'; else set -- "$1"; fi
        p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" "${@:2}" && git commit -q --allow-empty -m "FIX1: rework" || return 1
        : > "$tmp/pgh.log"; cp "$tmp/p.full" "$(p_file "$HP")"
        ( export PATH="$tmp/pghbin:$PATH" GH_LOG="$tmp/pgh.log" PGH_ISSUES="$tmp/pissues.json" KANBAN_SOURCE=issues KANBAN_ISSUES_REPO=o/r MAXINE_AGENTS_REVIEW_SAMEPLACES=off; p_amend "$1" "$HP" ) || return 1
        [ -n "$(p_stamp)" ] && [ -z "$(p_counts)" ] && [ -z "$(p_stamp | jq -r '.no_search // ""')" ] && [ "$(p_lists)" = 0 ] && p_silent && [ ! -e "$(p_file)" ] && cmp -s "$tmp/p.full" "$(p_file "$HP")" || return 1
    done
}

row_p_value() {
    p_reset; MAXINE_AGENTS_REVIEW_SAMEPLACES=Block p_write "$1" FIX1 && [ "$(grep -c "samePlaces is 'Block', not report, block or off" "$tmp/p.out")" = 1 ] && p_says 'nothing shows the search'
}
places_row row_p_value "any other value is named once and read as report"

row_p_kinds() {
    export MAXINE_AGENTS_REVIEW_SAMEPLACES=block
    p_reset; p_write "$1" NEW1 && p_silent && p_run "$1" write --head "$HP" --base "$BP" --pass correctness="$R/pl.md" && p_silent || return 1
    for c in ODD1 GONE1; do
        p_write "$1" "$c" && p_says "the kind of $c could not be read, so no list" && [ "$(grep -c 'same fault' "$tmp/p.out")" = 1 ] || return 1
    done
    # tests and documents only: nobody is asked, whatever the kind
    git reset -q --hard "$BP"; echo '# more' >> tests/check-cut.sh; mkdir -p docs FooTests; echo x > docs/a.md; echo x > FooTests/Cut.swift; git add -A; git commit -q -m "FIX1: tests"
    p_write "$1" FIX1 && p_silent && p_write "$1" GONE1 && p_silent || return 1
    # an instruction of an agent is no document, and a name that only holds the word is no test
    mkdir -p .claude/agents; echo x > .claude/agents/a.md; git add -f .claude/agents/a.md; git commit -q -m "FIX1: an agent"; p_write "$1" FIX1; [ $? -eq 2 ] || return 1
    git reset -q --hard HEAD~1; echo x > src/latest.c; git add -A; git commit -q -m "FIX1: code"; p_write "$1" FIX1; [ $? -eq 2 ]
}
row_p_kinds_env() { local rc; row_p_kinds "$1"; rc=$?; unset MAXINE_AGENTS_REVIEW_SAMEPLACES; return "$rc"; }
places_row row_p_kinds_env "only a card of kind fix with a change to more than tests and documents is asked; a kind that cannot be read is named and not asked"
places_mutant row_p_kinds_env 's/^        "$card fix") ;;/        "$card "*) ;;/'
places_mutant row_p_kinds_env 's/ || return 0$/ || true/'

row_p_answers() {
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2=fine || return 1
    p_write "$1" FIX1 && p_says "2 of the places with the same fault have no answer that holds (the first is src/a.c:3): answer them in $(p_file)" && [ "$(p_counts)" = "3 1 0 0 0 0 2" ] || return 1
    MAXINE_AGENTS_REVIEW_SAMEPLACES=block p_write "$1" FIX1; [ $? -eq 2 ] || return 1
    p_answer 2="safe:" ; p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 0 0 0 0 2" ] || return 1
    p_answer 2="safe: only called with the header" 3="card: FIX2"
    MAXINE_AGENTS_REVIEW_SAMEPLACES=block p_write "$1" FIX1 && p_silent && [ "$(p_counts)" = "3 1 1 0 1 0 0" ] || return 1
    [ "$(p_stamp | sed -n 's/^  "places": .*"sha256":"\([0-9a-f]*\)"},$/\1/p')" = "$(shasum -a 256 "$(p_file)" | cut -c1-64)" ] || return 1
    p_stamp | jq -e '.places.rows == 3 and .places.report == ".claude/.pr-checks/reviews/'"$HP"'-places.tsv"' > /dev/null && p_run "$1" check --head "$HP" --base "$BP" --tier L; p_says 'needs passes'
}
places_row row_p_answers "write asks for every row, takes the four answers, and the stamp holds the counts, the path and the checksum"
places_mutant row_p_answers 's/^        \$4 == "fixed" { f++; next }/        $4 != "" { f++; next }/'

row_p_names() {
    p_reset; p_places "$1" --search "$P4" -- src || return 1
    p_answer 1="test: tests/check-cut.sh" 2="test: row_cut_short" 3="test: row_cut"
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 2 0 0 1" ] && [ "$(p_rows | cut -f4 | tail -1)" = "test: row_cut (not in the tree)" ] || return 1
    # the word stands in the code, not in a test; a folder is no test either
    p_answer 1="test: tests" 2="test: last" 3="test: src/a.c"; p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 0 0 0 3" ] || return 1
    p_answer 1="test: .gitignore" 2="test: kanban/done/FIX1.md" 3="test: tests/none.sh"; p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 0 0 0 3" ] || return 1
    # the tree is that of the head: a test that the branch adds counts, and the mark goes once the answer holds
    p_answer 1=fixed 2="test: row_new" 3="test: row_new"; p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 0 0 0 0 2" ] || return 1
    echo 'row_new' >> tests/check-cut.sh; git commit -q -a -m "FIX1: its test"; p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 0 2 0 0 0" ] && p_silent
}
places_row row_p_names "test: names a test file, or a word in one, that the tree of the head has; the faulty file itself is none, and a row that names another is marked"
places_mutant row_p_names 's/tested ? " (not in the tree)"/tested ? ""/'
places_mutant row_p_names 's/^            case "$n" in (${g#":(top)"}) /            case "$n" in (*) /'

# one look answers for every name, also when one name stands inside another or runs into it; when it does not end, the rows are marked and stay
row_p_lookup() {
    p_reset; printf 'a long name of it\n' >> tests/check-cut.sh; git commit -q -a -m "FIX1: names"
    p_places "$1" --search 'int (one|two)' -- src || return 1
    p_answer 1="test: long name" 2="test: name of it" 3="test: name"; : > "$tmp/pgit.log"
    PATH="$tmp/pgitbin:$PATH" PGIT_SLOW=nothing PGIT_LOG="$tmp/pgit.log" p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 3 0 0 0" ] && [ "$(grep -c '^grep .*F' "$tmp/pgit.log")" = 1 ] || return 1
    PATH="$tmp/pgitbin:$PATH" PGIT_SLOW=-hIwF REVIEW_STAMP_PLACES_TIMEOUT=1 p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 3 0 3 0" ] && [ "$(p_rows | cut -f4 | grep -c 'name.* (not checked)$')" = 3 ] || return 1
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 3 0 0 0" ] || return 1
    # the lines are there, but going through them reached the limit
    PATH="$tmp/pgitbin:$PATH" PGIT_SLOW=nothing PAWK_LATE=yes p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 3 0 3 0" ]
}
places_row row_p_lookup "one look finds every named test; one that does not end leaves the rows answered and marked as not checked"
places_mutant row_p_lookup 's/ git grep -hIwF / git grep -ohIwF /'
places_mutant row_p_lookup 's/^    \[ "$rc" -le 1 \]$/    true/'
places_mutant row_p_lookup 's/ "$tmpd\/test_lines" || return 1$/ "$tmpd\/test_lines"/'

row_p_cards() {
    p_reset; p_places "$1" --search "$P4" -- src || return 1
    p_answer 1="card: FIX2" 2="card: FIX3" 3="card: *"
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 0 1 0 2" ] && [ "$(p_rows | cut -f4 | tr '\n' '|')" = "card: FIX2|card: FIX3 (no such card)|card: * (no such card)|" ]
}
places_row row_p_cards "card: names a card that the tracker has"
places_mutant row_p_cards 's/looked ? " (no such card)"/looked ? ""/'

# the tracker on GitHub: this stand-in answers the one list call with every card, and notes each call
mkdir -p "$tmp/pghbin"
cat > "$tmp/pghbin/gh" <<'PGH'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in *"/issues?"*) ;; *) exit 1 ;; esac
[ -z "${GH_HANG:-}" ] || sleep "$GH_HANG"
[ -z "${GH_FAIL:-}" ] || exit 1
while [ $# -gt 0 ]; do case "$1" in --jq) q="$2"; shift 2 ;; *) url="$1"; shift ;; esac; done
[ "$url" = "${url#*labels=id%3A}" ] || sel="${url#*labels=id%3A}"; sel="${sel%%&*}"
jq --arg s "${sel:-}" '[.[] | select($s == "" or any(.labels[]; .name == "id:" + $s))]' "$PGH_ISSUES" | jq -r "$q"
PGH
chmod +x "$tmp/pghbin/gh"
for i in FIX1:fix FIX2:fix FIX3:chore FIX4:docs; do
    printf '{"number":%s,"title":"t","body":"b","state":"open","labels":[{"name":"kind:%s"},{"name":"id:%s"}]}\n' "${i#FIX}" "${i#*:}" "${i%%:*}" | sed 's/"number":\([0-9]\)[^,]*/"number":\1/'
done | jq -s . > "$tmp/pissues.json"
p_hub() { # <plugin> [VAR=value...]: write for FIX1 with the cards on GitHub
    local p="$1"; shift; : > "$tmp/pgh.log"
    # shellcheck disable=SC2163 # each further argument is NAME=value
    ( export PATH="$tmp/pghbin:$PATH" GH_LOG="$tmp/pgh.log" PGH_ISSUES="$tmp/pissues.json" KANBAN_SOURCE=issues KANBAN_ISSUES_REPO=o/r "$@"; p_write "$p" FIX1 )
}
p_lists() { grep -c '"kind:"' "$tmp/pgh.log" || true; }
places_row row_p_off_amend "off: amend records neither a list nor a reason, asks nobody, and leaves the list where it is"
places_mutant row_p_off_amend 's/^    if \[ "$(_rs_mode samePlaces)" != off \]; then/    if true; then/'
row_p_hub() {
    p_reset; p_hub "$1" && p_says 'FIX1 is a fix, and nothing' && [ "$(p_lists)" = 1 ] || return 1
    p_places "$1" --search "$P4" -- src && p_answer 1="card: FIX2" 2="card: FIX3" 3="card: FIX4" && p_hub "$1" || return 1
    [ "$(p_counts)" = "3 0 0 0 3 0 0" ] && [ "$(p_lists)" = 1 ] && p_silent || return 1
    p_answer 3="card: FIX9"; p_hub "$1" && [ "$(p_counts)" = "3 0 0 0 2 0 1" ] && p_says 'the first is src/a.c:4'
}
places_row row_p_hub "with the cards on GitHub one read answers for all rows"

# the cards as refs on a bare repository: the kind and the ids come from there
git init -q --bare "$tmp/ptracker.git"
row_p_refs() {
    printf '{"enabled": true, "kanban": {"source": "refs"}, "tracker": {"remote": "%s"}}' "$tmp/ptracker.git" > "$tmp/p.json"
    p_reset; cp "$tmp/p.json" "$wp/.claude/maxine-agents.json"
    for i in FIX1 FIX2; do "$hp/scripts/kanban.sh" stage "$wp/kanban/done/$i.md" > "$tmp/p.out" 2>&1 || return 1; done
    p_write "$1" FIX1 && p_says 'FIX1 is a fix, and nothing' && p_places "$1" --search "$P4" -- src && p_answer 1="card: FIX2" 2="card: NEW1" 3="card: FIX1" || return 1
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 0 2 0 1" ] && [ "$(p_rows | cut -f4 | sed -n 2p)" = "card: NEW1 (no such card)" ]
}
places_row row_p_refs "with the cards as refs the kind and the cards are read from the tracker"
row_p_unread() {
    local v
    for v in GH_FAIL=1 GH_HANG=30; do
        p_reset; p_places "$1" --search "$P4" -- src && p_answer 1="card: FIX2" 2="card: FIX3" 3=fixed || return 1
        p_hub "$1" "$v" REVIEW_STAMP_PLACES_TIMEOUT=2 MAXINE_AGENTS_REVIEW_SAMEPLACES=block || return 1
        [ "$(p_counts)" = "3 1 0 0 2 2 0" ] && p_silent && [ "$(p_rows | cut -f4 | head -1)" = "card: FIX2 (not checked)" ] || return 1
        # the next write looks again, and the mark goes
        p_hub "$1" && [ "$(p_counts)" = "3 1 0 0 2 0 0" ] || return 1
        p_reset; p_hub "$1" "$v" REVIEW_STAMP_PLACES_TIMEOUT=2 MAXINE_AGENTS_REVIEW_SAMEPLACES=block && p_says 'the kind of FIX1 could not be read' || return 1
    done
}
places_row row_p_unread "a tracker that fails or hangs leaves the row answered and marked as not checked, and the card is not asked for a list"
places_mutant row_p_unread 's/ (no such card)" : " (not checked)"/ (no such card)" : " (no such card)"/'

# the answers go along: to a later commit without a new run of places, and over a merge of the default branch that moves, changes and adds lines
row_p_later() {
    p_reset; git checkout -q --detach; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" || return 1
    echo 'int more;' >> src/a.c; git commit -q -a -m "FIX1: rework"
    MAXINE_AGENTS_REVIEW_SAMEPLACES=block p_write "$1" FIX1 && p_silent && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] && [ "$(p_rows | cut -f4 | tr '\n' '|')" = "fixed|safe: a|safe: b|" ] || return 1
    p_places "$1" --search 'char \*s' -- src && [ "$(p_rows | cut -f4 | tr '\n' '|')" = "fixed|safe: a|safe: b|" ] || return 1
    # a row that was taken out of the list is back, without an answer
    grep -v 'int one' "$(p_file)" > "$tmp/p.c"; cp "$tmp/p.c" "$(p_file)"; p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 2 0 0 0 1" ] && p_says 'the first is src/a.c:1)'
}
places_row row_p_later "a later commit of the branch takes the list over, also with a wider search, and a row that was taken out is back"
places_mutant row_p_later 's/merge-base --is-ancestor "${s%-places.tsv}" "$head"/merge-base --is-ancestor "$head" "${s%-places.tsv}"/'

row_p_merged() {
    local keep="$BP" rc
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" || return 1
    git checkout -q -B moved "$BP"
    awk '/^int pad/ { print; print "int top;"; print "int mid;"; next } /^int last/ { $0 = "int new(char *s) { return s[4]; }" } { print }' src/a.c > "$tmp/p.c"; cp "$tmp/p.c" src/a.c
    git commit -q -a -m "main moves the lines and adds one"; BP=$(git rev-parse HEAD); git checkout -q places
    git merge -q --no-edit moved > /dev/null 2>&1; p_write "$1" FIX1; rc=$?
    [ "$rc" -eq 0 ] && [ "$(p_rows | cut -f2,4 | tr '\t\n' ' |')" = "1 fixed|5 safe: a|6 safe: b|7 |" ] || { BP="$keep"; return 1; }
    # one more line with the text of two others: nobody can tell which answer was whose
    git checkout -q moved; awk '{ print } /^int two/ && !n++ { print }' src/a.c > "$tmp/p.c"; cp "$tmp/p.c" src/a.c; git commit -q -a -m "main adds a twin"; BP=$(git rev-parse HEAD)
    git checkout -q places; git merge -q --no-edit moved > /dev/null 2>&1; p_write "$1" FIX1; rc=$?
    BP="$keep"; [ "$rc" -eq 0 ] && [ "$(p_rows | cut -f2,4 | tr '\t\n' ' |')" = "1 fixed|5 |6 |7 |8 |" ]
}
places_row row_p_merged "after a merge of the default branch the search runs on the new start: moved lines keep their answers, new ones have none, and a new twin costs the twins theirs"
places_mutant row_p_merged 's/ == $now{$k} / /'

row_p_rebased() {
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" && git commit -q --amend -m "FIX1: the same, another commit" || return 1
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] || return 1
    # another branch, and another card, start without an answer
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed && git checkout -q -B second "$BP" || return 1
    echo 'int s4;' >> src/a.c; git commit -q -a -m "FIX1: another try"; p_write "$1" FIX1 && p_says 'nothing shows the search' || return 1
    git checkout -q places; p_write "$1" FIX2 && p_says 'FIX2 is a fix, and nothing shows' || return 1
    p_run "$1" places FIX2 --base "$BP" --search "$P4" -- src; [ $? -eq 2 ] && p_says 'has the list of FIX1 already' && [ "$(p_rows | cut -f4 | head -1)" = fixed ] || return 1
    # nor does amend: the new head has the list of another card
    git checkout -q -B third places; p_run "$1" places FIX2 --base "$BP" --search "$P4" -- src; git commit -q --allow-empty -m "FIX1: rework"
    mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" && p_run "$1" places FIX2 --base "$BP" --search "$P4" -- src && p_answer 1="safe: of FIX2" || return 1
    p_amend "$1" "$HP" && p_says 'no list of places: .* has the list of FIX2 already' && [ -z "$(p_counts)" ] && [ "$(p_rows | cut -f4 | head -1)" = "safe: of FIX2" ]
}
places_row row_p_rebased "a rebased branch keeps its list; another branch and another card do not get it, nor write over it"
places_mutant row_p_rebased 's/|| { \[ -n "$b" \]/|| { false/'
places_mutant row_p_rebased 's/^        elif \[ "$(_rs_places_field "$own" card)" != "$1" \]; then/        elif false; then/'

row_p_changed() {
    # the search that the list names finds nothing on a changed line any more: said, stamped with the list as it was; block refuses
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" || return 1
    git checkout -q "$BP" -- src/a.c; echo 'int else_;' > src/c.c; git add -A; git commit -q -m "FIX1: take it back"
    p_write "$1" FIX1 && p_says 'could not be run again for .*: none of its hits' && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] || return 1
    MAXINE_AGENTS_REVIEW_SAMEPLACES=block p_write "$1" FIX1; [ $? -eq 2 ]
}
places_row row_p_changed "a search that no longer fits the change is said in report and refused in block, and the answers stay"

# the answers count only when they were looked at for this head, also when the search cannot be run for it
. "$script_dir/lib/no-tool-path.sh"
pnoperl=$(devloop_path_sans_tool perl)
row_p_unrun() {
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1="test: no_such_test" 2="card: NOPE9" 3="card: NOPE8" || return 1
    PATH="$tmp/pgitbin:$PATH" PGIT_SLOW=-nzIE REVIEW_STAMP_PLACES_TIMEOUT=1 p_write "$1" FIX1 && p_says 'could not be run again for .*: it did not finish in time.*; 3 of the places' || return 1
    [ "$(p_counts)" = "3 0 0 0 0 0 3" ] && [ "$(p_stamp | jq -c .places.searched)" = false ] && p_run "$1" show --head "$HP" --findings && p_says "	S	the search was not run again for this head\$" || return 1
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 0 0 0 0 0 3" ] && [ "$(p_stamp | jq -c .places.searched)" = true ] && p_run "$1" show --head "$HP" --findings && ! p_says 'not run again'
}
places_row row_p_unrun "when the search cannot be run again the answers are judged all the same, and the stamp and the receipt's text say so"
places_mutant row_p_unrun 's/^        _rs_places_judge "$tmpd\/places" > /        cp "$tmpd\/places" "$tmpd\/places_judged"; : > /'
places_mutant row_p_unrun 's/searched=false; //'
row_p_noperl() {
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="test: row_cut_short" 3="safe: a" || return 1
    PATH="$pnoperl" p_write "$1" FIX1 && p_says 'perl is not on PATH' && [ "$(p_counts)" = "3 1 1 1 0 0 0" ] && [ "$(p_stamp | jq -c .places.searched)" = false ] || return 1
    git commit -q --allow-empty -m "FIX1: rework"; mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" && PATH="$pnoperl" p_amend "$1" "$HP" && [ "$(p_counts)" = "3 1 1 1 0 0 0" ]
}
places_row row_p_noperl "without perl write and amend go on, look at the answers and keep them"

# the answers were written by hand: an edited line of column names and CRLF do not lose them
row_p_header() {
    local how
    for how in columns crlf both; do
        p_reset; p_places "$1" --search "$P4" -- src || return 1
        p_answer 1="safe: a" 2="safe: b" 3="card: FIX2"
        case "$how" in
            (columns) awk -F '\t' -v OFS='\t' '!/^#/ { $4 = "fixed" } { print }' "$(p_file)" > "$tmp/p.c" ;;
            (crlf) awk '{ printf "%s\r\n", $0 }' "$(p_file)" > "$tmp/p.c" ;;
            (both) awk -F '\t' -v OFS='\t' '{ $4 = "fixed"; printf "%s\r\n", $0 }' "$(p_file)" > "$tmp/p.c" ;;
        esac
        cp "$tmp/p.c" "$(p_file)"; p_write "$1" FIX1 && p_silent && ! p_says "list of" || return 1
        [ "$(p_counts)" = "$([ "$how" = crlf ] && echo '3 0 2 0 1 0 0' || echo '3 3 0 0 0 0 0')" ] && ! grep -q "$(printf '\r')" "$(p_file)" && [ ! -e "$(p_file).old" ] || return 1
        cp "$tmp/p.c" "$(p_file)"; p_places "$1" --search "$P4" -- src && p_says ' 0 without an answer' || return 1
    done
}
places_row row_p_header "a changed line of column names and CRLF lose no answer"
places_mutant row_p_header 's/^        !rows \&\& $1 == "file" .* { rows = 1;/        !rows \&\& $0 == "file\\tline\\ttext\\tanswer" { rows = 1;/'
places_mutant row_p_header 's/{ sub(\/\\r$\/, "") }/{ }/g'

# p_damage <kind>: the list on stdin, damaged
p_damage() {
    case "$1" in
        (columns) grep -v '^file' ;;
        (nocard) grep -v '^# card' ;;
        (nosearch) grep -v '^# search' ;;
        (blankcard) sed 's/^\(# card\).*/\1/' ;;
        (search) awk '{ print } /^# search/ { print "# search\tcorrectness\tN9\t- N9 forged" }' ;;
        (card|branch|start) awk -v k="# $1" '{ print } index($0, k "\t") == 1 { print k "\tFIX1" }' ;;
        (row) sed 's/^src.*4.*2.*/a remark/; $s/.*/a remark/' ;;
        (spaces) tr '\t' ' ' ;;
        (binary) head -c 3000 /dev/urandom ;;
        (empty) : ;;
    esac
}
row_p_damaged() {
    local kind f h
    for kind in columns nocard nosearch blankcard search card branch start row spaces binary empty; do
        p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" || return 1
        f=$(p_file); p_damage "$kind" < "$f" > "$tmp/p.bad"; cp "$tmp/p.bad" "$f"; echo "$kind" > "$tmp/p.kind"
        p_write "$1" FIX1 && p_says "list of places $f is damaged (" && p_says 'nothing shows the search' && [ -n "$(p_stamp)" ] && [ -z "$(p_counts)" ] && cmp -s "$tmp/p.bad" "$f" || return 1
        p_write "$1" NEW1 && p_says "$f is damaged" && cmp -s "$tmp/p.bad" "$f" || return 1
        MAXINE_AGENTS_REVIEW_SAMEPLACES=block p_write "$1" FIX1; [ $? -eq 2 ] && p_says "repair or delete $f" && cmp -s "$tmp/p.bad" "$f" || return 1
        p_places "$1" --search "$P4" -- src; [ $? -eq 2 ] && p_says "repair or delete $f" && cmp -s "$tmp/p.bad" "$f" && [ ! -e "$f.old" ] || return 1
    done
    # what the messages say to do works
    rm -f "$f"; p_places "$1" --search "$P4" -- src || return 1
    # amend: neither the damaged list of the new head nor one that the old stamp names is written over or counted
    p_answer 1=fixed; mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" && git commit -q --allow-empty -m "FIX1: rework" || return 1
    h=$(p_file); p_damage columns < "$f" > "$h"; cp "$h" "$tmp/p.bad"; p_amend "$1" "$HP" && p_says "$h is damaged" && cmp -s "$tmp/p.bad" "$h" && [ -n "$(p_stamp)" ] && [ -z "$(p_counts)" ] || return 1
    rm -f "$h"; cp "$tmp/p.bad" "$f"; p_amend "$1" "$HP" && p_says "$f is damaged" && cmp -s "$tmp/p.bad" "$f" && [ ! -e "$h" ] && [ -z "$(p_counts)" ]
}
places_row row_p_damaged "a damaged list is named, neither counted nor written over by write, places and amend, and the stamp is written without it"
places_mutant row_p_damaged 's/^            if (why == "" \&\& !rows) .*//'
places_mutant row_p_damaged 's/if (seen\[$1\]++) { why = .*; exit }/if (seen[$1]++) next;/'
places_mutant row_p_damaged 's/^    \[ -z "$RS_KEEP" \] || die "places: .*/    :/'

row_p_damaged_before() {
    # the newest list of the branch is damaged: it is named, and the one before it counts
    local old; p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" || return 1
    old=$(p_file); touch -t 202512010000 "$old"; git commit -q --allow-empty -m "FIX1: more"; p_damage nocard < "$old" > "$(p_file)"; old=$(p_file); cp "$old" "$tmp/p.bad"
    git commit -q --allow-empty -m "FIX1: and more"; p_write "$1" FIX1 && p_says "$old is damaged" && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] && cmp -s "$tmp/p.bad" "$old"
}
places_row row_p_damaged_before "a damaged list of an earlier commit is named and left, and the last sound one counts"

# fewer answers than before: how many is said, and the list as it was stays beside the new one
row_p_lost() {
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" && cp "$(p_file)" "$tmp/p.full" || return 1
    p_places "$1" --search 'int one' -- src && p_says "2 answer(s) of the list of places could not be taken over" && p_says "$(p_file).old\$" && cmp -s "$tmp/p.full" "$(p_file).old" || return 1
    [ "$(p_rows | cut -f4)" = fixed ] || return 1
    # nothing more is lost: nothing is said, and what is kept stays
    p_write "$1" FIX1 && ! p_says 'taken over' && cmp -s "$tmp/p.full" "$(p_file).old" || return 1
    # by write, in a row whose text was changed by hand: a copy of its own, and the first one stays
    sed 's/^\(src.*1\).*\(fixed\)$/\1\tint uno;\t\2/' "$tmp/p.full" > "$tmp/p.uno"; cp "$tmp/p.uno" "$(p_file)"
    p_write "$1" FIX1 && p_says "1 answer(s) of the list" && p_says "$(p_file).old2\$" && cmp -s "$tmp/p.uno" "$(p_file).old2" && cmp -s "$tmp/p.full" "$(p_file).old" && [ "$(p_counts)" = "3 0 2 0 0 0 1" ]
}
places_row row_p_lost "answers that cannot be taken over are counted in the message, and the list as it was is kept"
places_mutant row_p_lost 's/ || cp "$RS_OLD" "$keep" || return 1$/ || :/'
places_mutant row_p_lost 's/^    if \[ "$lost" -gt 0 \]; then$/    if false; then/'

# a second and a third expression at one head, each with answers written by hand in between
row_p_lost_again() {
    local f; p_reset; f=$(p_file)
    p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: reason A, by hand" 3="safe: reason B, by hand" || return 1
    p_places "$1" --search 'int one' -- src && p_says "2 answer(s) .*$f.old\$" && p_places "$1" --search 'int (one|pad)' -- src && p_answer 2="safe: reason C, by hand" && cp "$f" "$tmp/p.c" || return 1
    p_places "$1" --search 'int one' -- src && p_says "1 answer(s) .*$f.old2\$" && [ "$(cat "$f".old* | grep -c 'safe: reason [ABC], by hand$')" = 3 ] || return 1
    # the same list lost once more needs no further copy; another one gets the next name
    cp "$tmp/p.c" "$f"; p_places "$1" --search 'int one' -- src && p_says "1 answer(s) .*$f.old2\$" && [ ! -e "$f.old3" ] || return 1
    sed 's/reason C/reason D/' "$tmp/p.c" > "$f"; p_places "$1" --search 'int one' -- src && p_says "1 answer(s) .*$f.old3\$" && [ "$(cat "$f".old* | grep -c 'safe: reason [ABCD], by hand$')" = 4 ]
}
places_row row_p_lost_again "each list whose answers are lost keeps a copy of its own, and the message names it"
places_mutant row_p_lost_again 's/^        while \[ -e "$keep" \]; do .*/        :/'
places_mutant row_p_lost_again 's/ cmp -s "$RS_OLD" "$last" / false /'

row_p_nosearch() {
    export MAXINE_AGENTS_REVIEW_SAMEPLACES=block; p_reset
    p_write "$1" FIX1 --no-search 'a wrong "word"	in one text' && p_says 'the stamps of the last 7 days on this machine say so for 1 card' && ! p_says 'nothing shows' || return 1
    [ "$(p_stamp | jq -r .no_search)" = 'a wrong "word"	in one text' ] && p_run "$1" show --head "$HP" --findings && p_says '	R	no search: a wrong "word" in one text$' || return 1
    p_write "$1" FIX1 --no-search again && p_says 'say so for 1 card' && p_write "$1" FIX2 --no-search 'the text of one message' && p_says 'say so for 1 card' || return 1
    echo 'int more;' >> src/a.c; git commit -q -a -m "FIX2: more"; p_write "$1" FIX1 --no-search 'x' && p_says 'say so for 2 card' || return 1
    p_write "$1" FIX1 --no-search '  '; [ $? -eq 2 ] && p_says 'needs a reason'
}
row_p_nosearch_env() { local rc; row_p_nosearch "$1"; rc=$?; unset MAXINE_AGENTS_REVIEW_SAMEPLACES; return "$rc"; }
places_row row_p_nosearch_env "--no-search needs a reason, the stamp shows it, and the cards that said so are counted"
places_mutant row_p_nosearch_env 's/^    \[ -z "$no_search" \] || STAMP_PLACES=.*/    :/'

row_p_reason_bytes() {
    p_reset; p_write "$1" FIX1 --no-search "$(printf 'bad \377 byte')" && [ "$(p_stamp | jq -r .no_search)" = 'bad ? byte' ] && p_run "$1" show --head "$HP" --findings && p_says 'no search: bad ? byte$' || return 1
    p_write "$1" FIX1 --no-search "$(printf 'f\303\274r \001alle')" && [ "$(p_stamp | jq -r .no_search)" = "$(printf 'f\303\274r alle')" ] || return 1
    rm -f "$pdir"/review-*.json; p_write "$1" FIX1 --no-search "$(printf '\001 \033\n')"; [ $? -eq 2 ] && p_says 'needs a reason' && [ -z "$(p_stamp)" ]
}
places_row row_p_reason_bytes "a reason with a byte that is no UTF-8 stays, and one that holds only control bytes is refused"

row_p_options() {
    p_reset; mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" && git commit -q --allow-empty -m "FIX1: rework" || return 1
    p_amend "$1" "$HP" --accepted "correctness:I1: fixed" --no-search 'one text'; [ $? -eq 2 ] && p_says "only for 'write'" && [ -z "$(p_stamp)" ] || return 1
    p_run "$1" check --head "$HP" --no-search 'one text'; [ $? -eq 2 ] && p_says "only for 'write'" || return 1
    p_places "$1" --search "$P4" --no-search x -- src; [ $? -eq 2 ] || return 1
    p_write "$1" FIX1 --search "$P4"; [ $? -eq 2 ] && p_says "only for 'places'" || return 1
    # the paths are read from the root, wherever the command runs, and both texts say so
    ( cd src && p_places "$1" --search "$P4" -- a.c ); p_says 'paths are read from the root of the repository' && p_run "$1" places && return 1
    p_says '<paths from the root of the repository>' && ( cd src && p_places "$1" --search "$P4" -- src/a.c )
}
places_row row_p_options "--no-search belongs to write and --search to places; the paths of places are read from the root, and the texts say so"
places_mutant row_p_options 's/^            \[ "$cmd" = write \] || die .*/            :/'

row_p_amended() {
    local first
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="card: FIX9" || return 1
    mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" && [ "$(p_counts)" = "3 1 1 0 0 0 1" ] || return 1
    first=$(p_file)
    echo 'int more;' >> src/a.c; git commit -q -a -m "FIX1: rework"; H=$(git rev-parse HEAD)
    p_amend "$1" "$HP" && cmp -s "$first" "$(p_file)" && [ "$(p_counts)" = "3 1 1 0 0 0 1" ] && p_stamp | grep -q "^  \"places\": .*$H-places.tsv" || return 1
    # answered further after the stamp: the new answers count, and are looked at
    rm -f "$(p_file)" "$pdir/review-$H.json"; sed 's/card: FIX9 (no such card)/card: FIX8/' "$first" > "$tmp/p.c"; cp "$tmp/p.c" "$first"
    p_amend "$1" "$HP" && [ "$(p_counts)" = "3 1 1 0 0 0 1" ] && p_rows | grep -q 'card: FIX8 (no such card)$' || return 1
    # the head's own list is not written over
    p_places "$1" --search "$P4" -- src && p_answer 3="safe: c" && p_amend "$1" "$HP" && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] && p_rows | grep -q 'safe: c$' || return 1
    # a list made on a commit between the two is the newer one
    rm -f "$pdir/review-$H.json"; echo 'int last_;' >> src/a.c; git commit -q -a -m "FIX1: one more"; p_amend "$1" "$HP" && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] || return 1
    # a list that is gone: said, no refusal
    rm -f "$pdir"/reviews/*-places.tsv; p_amend "$1" "$HP" && p_says 'is gone, so the new stamp has none' && [ -z "$(p_counts)" ]
}
places_row row_p_amended "amend takes the list along, looks again at its answers, keeps the head's own, and says when it is gone"
places_mutant row_p_amended 's/^        _rs_places_old "$(_devloop_getpath "$oj" card)"$/        _rs_places_old none/'
places_mutant row_p_amended 's/^            _rs_places_judge "$tmpd\/read" > "$tmpd\/places" /            cp "$tmpd\/read" "$tmpd\/places" /'
row_p_test_removed() {
    # nobody touched the list, but the rework took the test out that an answer names
    p_reset; echo 'row_new' >> tests/check-cut.sh; git commit -q -a -m "FIX1: its test"; local h; h=$(git rev-parse HEAD)
    p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="test: row_new" 3="safe: a" || return 1
    mkreport "$R/pl1.md" correctness "$(printf '%s' "$h" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$h" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" && [ "$(p_counts)" = "3 1 1 1 0 0 0" ] || return 1
    git checkout -q "$HP" -- tests/check-cut.sh; git commit -q -m "FIX1: rework"
    p_amend "$1" "$h" && [ "$(p_counts)" = "3 1 1 0 0 0 1" ] && p_rows | grep -q 'row_new (not in the tree)$' && [ "$(p_stamp | jq -c .places.searched)" = false ]
}
places_row row_p_test_removed "a test that the rework removed does not count after amend, and the stamp says that the search was not run again"
places_mutant row_p_test_removed 's/^            _rs_places_judge "$tmpd\/read" > "$tmpd\/places" /            cp "$tmpd\/read" "$tmpd\/places" /'
places_mutant row_p_test_removed 's/STAMP_PLACES=$(_rs_places_json false)/STAMP_PLACES=$(_rs_places_json true)/'

# the write line that a refused amend prints has the reason of the old stamp, quoted for the shell
row_p_next_line() {
    local why="it's \"one\" text \$(touch $tmp/p.ran) \`touch $tmp/p.ran\`; \\ *"; rm -f "$tmp/p.ran"
    p_reset; mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" BLOCK 1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" --no-search "$why" && git commit -q --allow-empty -m "FIX1: rework" || return 1
    p_amend "$1" "$HP" --base "$BP" --accepted "correctness:B1: fixed"; [ $? -eq 2 ] && p_says ' --no-search ' || return 1
    for i in correctness security spec; do mkreport "$R/pn-$i.md" "$i" "$(git rev-parse HEAD | cut -c1-7)" CLEAN; done
    grep '^  .* write ' "$tmp/p.out" | sed "s#=REPORT-#=$R/pn-#g; s#\$#.md#" | sed 's/\(pn-[a-z]*\) /\1.md /g' > "$tmp/p.line"
    sed "s# --no-search .*#&#; s#\.md\$##" "$tmp/p.line" > "$tmp/p.run"; /bin/bash "$tmp/p.run" > "$tmp/p.out" 2>&1 || return 1
    [ "$(p_stamp | jq -r .no_search)" = "$why" ] && [ ! -e "$tmp/p.ran" ]
}
places_row row_p_next_line "the write line of a refused amend carries the reason, and the shell reads it as one word"
places_mutant row_p_next_line 's/ --no-search $(printf .%q. "$reason")/ --no-search "$reason"/'

row_p_carried() {
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" && p_write "$1" FIX1 || return 1
    git checkout -q -B queue "$BP"; echo x > src/other.c; git add -A; git commit -q -m "main moves on"; Q=$(git rev-parse HEAD); git update-ref refs/heads/main "$Q"
    git cherry-pick "$HP" > /dev/null 2>&1; p_amend "$1" "$HP" --rebased; rc=$?; git update-ref refs/heads/main "$BP"
    [ "$rc" -eq 0 ] && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] && cmp -s "$(p_file)" "$(p_file "$HP")" || return 1
    p_run "$1" show --head "$(git rev-parse HEAD)" --findings && p_says '	S	3 place(s): 1 fixed, 2 safe, 0 held by a test, 0 with a card, 0 without an answer; not checked: 0$' || return 1
    # and the reason for having no search
    git checkout -q places; p_write "$1" FIX1 --no-search 'one word' || return 1
    git checkout -q queue; git commit -q --amend --allow-empty -m "FIX1: again"; rm -f "$(p_file)"; git update-ref refs/heads/main "$Q"; p_amend "$1" "$HP" --rebased; rc=$?; git update-ref refs/heads/main "$BP"
    [ "$rc" -eq 0 ] && [ "$(p_stamp | jq -r .no_search)" = 'one word' ]
}
row_p_marks() {
    # a list that already has marks is edited after its stamp: amend looks at each answer afresh and puts no mark behind a mark
    p_reset; p_places "$1" --search "$P4" -- src && p_answer 1="test: no_such_test" 2="safe: a" 3="card: FIX2" || return 1
    mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --pass correctness="$R/pl1.md" || return 1
    p_rows | grep -q 'test: no_such_test (not in the tree)$' || return 1
    sed -e 's/card: FIX2$/card: FIX2 (not checked)/' -e 's/safe: a$/safe: b (not checked)/' "$(p_file)" > "$tmp/p.c"; cp "$tmp/p.c" "$(p_file)"
    echo 'int more;' >> src/a.c; git commit -q -a -m "FIX1: rework"; p_amend "$1" "$HP" || return 1
    p_rows > "$tmp/p.marks"; [ "$(p_counts)" = "3 0 1 0 1 0 1" ] || { cat "$tmp/p.marks" >> "$tmp/p.out"; return 1; }
    [ "$(p_rows | cut -f4 | tr '\n' '|')" = 'test: no_such_test (not in the tree)|safe: b (not checked)|card: FIX2|' ]
}
places_row row_p_marks "amend looks afresh at an answer that has a mark already, and leaves a reason as it was written"
places_mutant row_p_marks 's/^            if (a ~ .* sub(.*not in the tree.*/            ;/'
places_mutant row_p_marks 's/if (a ~ \/^(test|card):\/) sub/sub/'
row_p_reason_stays() {
    # no search for a reason, although the branch has a list from before: amend keeps the reason
    p_reset; p_places "$1" --search "$P4" -- src || return 1
    mkreport "$R/pl1.md" correctness "$(printf '%s' "$HP" | cut -c1-7)" ACCEPT-WITH-FINDINGS 0 I1
    p_run "$1" write --head "$HP" --base "$BP" --card FIX1 --no-search 'one word' --pass correctness="$R/pl1.md" || return 1
    echo 'int more;' >> src/a.c; git commit -q -a -m "FIX1: rework"; p_amend "$1" "$HP" && [ "$(p_stamp | jq -r .no_search)" = 'one word' ] && [ -z "$(p_counts)" ]
}
places_row row_p_reason_stays "amend keeps the reason for having no search, whatever list the branch had before"
places_row row_p_carried "a head that the merge queue rebuilds keeps the list or the reason"

row_p_shown() {
    p_reset; p_places "$1" --search "$P4" -- src tests && p_answer 1=fixed 2="safe: the secret reason" 3="card: FIX2" && p_write "$1" FIX1 && p_run "$1" show --head "$HP" --findings || return 1
    printf 'same places\tS\t3 place(s): 1 fixed, 1 safe, 0 held by a test, 1 with a card, 0 without an answer; not checked: 0\nsame places\tQ\tsearch on %s: s\\[4\\]\nsame places\tQ\tin: src\nsame places\tQ\tin: tests\n' \
        "$(printf '%s' "$BP" | cut -c1-7)" > "$tmp/p.want"
    cmp -s "$tmp/p.want" "$tmp/p.out" || return 1
    echo x >> "$(p_file)"; p_run "$1" show --head "$HP" --findings && p_says 'the saved list is missing or does not match its hash' && ! p_says 'search on'
}
places_row row_p_shown "show --findings gives the search, its paths and the counts, no text of a row, and says when the list is not the stamped one"

# p_age <file>...: more than 7 days old
p_age() { touch -t "$(perl -MPOSIX -e 'print strftime "%Y%m%d%H%M", localtime(time - 9 * 86400)')" "$@"; }
p_other() { MAXINE_AGENTS_REVIEW_SAMEPLACES=off p_run "$1" write --head "$BP" --base "$BP" --card NEW1 --pass correctness="$R/pl0.md"; }
row_p_waits() {
    # nine days in the queue before the first review: neither another card's write nor its own takes the answers
    p_reset; mkreport "$R/pl0.md" correctness "$(printf '%s' "$BP" | cut -c1-7)" CLEAN
    p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" && p_age "$(p_file)" || return 1
    p_other "$1" && [ -e "$(p_file)" ] && p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] || return 1
    # the stamp of an old head goes, the list stays for the late rework
    p_age "$(p_file)" "$pdir/review-$HP.json"; git commit -q --allow-empty -m "FIX1: late rework"
    p_other "$1" && [ ! -e "$pdir/review-$HP.json" ] && [ -e "$(p_file "$HP")" ] && p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 2 0 0 0 0" ] || return 1
    # without a branch it is found all the same by the write it was made for
    p_reset; git checkout -q --detach; p_places "$1" --search "$P4" -- src && p_answer 1=fixed 2="safe: a" 3="safe: b" && p_age "$(p_file)" || return 1
    p_write "$1" FIX1 && [ "$(p_counts)" = "3 1 2 0 0 0 0" ]
}
places_row row_p_waits "a list that waits longer than 7 days stays while its branch exists, also when the stamp of its head goes"
places_mutant row_p_waits 's/^        \[ -z "$b" \] || ! git show-ref .*/        :/'
places_mutant row_p_waits 's/^    _rs_same_places "$places_mode"$/    _rs_places_prune; rm -f "$(_rs_places_path "$head")"; _rs_same_places "$places_mode"/'
row_p_pruned() {
    local gone young stamped
    p_reset; mkreport "$R/pl0.md" correctness "$(printf '%s' "$BP" | cut -c1-7)" CLEAN
    gone="$pdir/reviews/0000000000000000000000000000000000000001-places.tsv"; young="${gone%1-places.tsv}2-places.tsv"; stamped="${gone%1-places.tsv}3-places.tsv"
    git checkout -q --detach; p_places "$1" --search "$P4" -- src && cp "$(p_file)" "$gone" && cp "$gone" "$gone.old" && cp "$gone" "$gone.old2" && cp "$gone" "$young" && cp "$gone" "$stamped" || return 1
    printf '{}' > "$pdir/review-0000000000000000000000000000000000000003.json"; p_age "$gone" "$stamped"
    # what a run that was killed left behind is no list: only its age counts
    cp "$gone" "$young.new"; cp "$gone" "$stamped.new"; p_age "$stamped.new"
    p_other "$1" && [ ! -e "$gone" ] && [ ! -e "$gone.old" ] && [ ! -e "$gone.old2" ] && [ -e "$young" ] && [ -e "$stamped" ] && [ -e "$young.new" ] && [ ! -e "$stamped.new" ] && ! p_says removed || return 1
    # its branch is gone, and so is the list whose copies are left
    git checkout -q -B short; p_places "$1" --search "$P4" -- src || return 1
    git commit -q --allow-empty -m "FIX1: more"; p_places "$1" --search "$P4" -- src && cp "$(p_file)" "$young.old" && mv "$(p_file)" "$young.old2" && p_age "$(p_file "$HP")" "$young.old" "$young.old2"; rm -f "$young"
    git checkout -q places; p_other "$1" && [ -e "$(p_file "$HP")" ] && [ -e "$young.old" ] && [ -e "$young.old2" ] && git branch -q -D short && p_other "$1" && [ ! -e "$(p_file "$HP")" ] && [ ! -e "$young.old" ] && [ ! -e "$young.old2" ]
}
places_row row_p_pruned "without a stamp and a branch a list goes after 7 days, not before, and its copies with it"
places_mutant row_p_pruned 's/ \&\& \[ -n "$(find "$f" -mtime +7)" \] || continue/ || continue/'
places_mutant row_p_pruned 's/ \&\& \[ ! -f "$(_rs_stamp_path "$s")" \]//'
places_mutant row_p_pruned 's/-places.tsv.old\*; do$/-places.tsv.old; do/'
places_mutant row_p_pruned 's/ in "$f" "$f".old\*; do$/ in "$f" "$f.old"; do/'
places_mutant row_p_pruned "s/ -name '\\*-places.tsv.new' / -name none /"
row_p_told() {
    # answers go with a list that is due: how many, and of which file; also when the list lost its line of column names, and has CRLF
    local gone; p_reset; mkreport "$R/pl0.md" correctness "$(printf '%s' "$BP" | cut -c1-7)" CLEAN
    gone="$pdir/reviews/0000000000000000000000000000000000000001-places.tsv"
    git checkout -q --detach; p_places "$1" --search "$P4" -- src && cp "$(p_file)" "$gone.old2" && p_answer 1=fixed 2="safe: a" && cp "$(p_file)" "$gone" && p_answer 3="safe: b" && cp "$(p_file)" "$gone.old" || return 1
    p_age "$gone"; p_other "$1" && p_says "removed .* 2 answer(s).*: $gone\$" && p_says "removed .* 3 answer(s).*: $gone.old\$" && [ "$(grep -c removed "$tmp/p.out")" = 2 ] && [ ! -e "$gone" ] || return 1
    sed '/^file/d' "$(p_file)" | awk '{ printf "%s\r\n", $0 }' > "$gone"; p_age "$gone"; p_other "$1" && p_says "removed .* 3 answer(s).*: $gone\$" && [ ! -e "$gone" ]
}
places_row row_p_told "a list that goes with its answers is named with their number, one without goes silently"
places_mutant row_p_told 's/^            \[ "$n" = 0 \] || echo .*/            :/'

# the texts that ask for the search, and the two sentences of the card word for word
places_text() { report "places: ${1##*/} says: $(printf '%s' "$2" | cut -c1-60)..." "$(has "$(tr '\n' ' ' < "$hp/$1" | tr -s ' ')" "$2")"; }
places_text docs/implementer-preamble.md "before the first test, search for the same fault elsewhere"
places_text docs/implementer-preamble.md "review-stamp.sh places <card id> --search '<expression>' -- <paths>"
places_text agents/review-correctness.md "is its search too narrow to find the same fault elsewhere?"
places_text docs/implementer-preamble.md "If the change reads a setting, a device feature or a file, list what it must work with (each look, a device without the feature, an empty file, every other copy of the rule), and let one test walk the list."
places_text commands/arch-review.md "A line that sets something aside names, in the document's watch line, the file its reason rests on. When the staleness check names the document, read those lines again; do not have it rewritten."

# places_overdue <today> <default>: the default may stay "report" until 2027-03-01; then the rule is switched on or removed
places_overdue() { [ "$2" = report ] && [ "$1" \> 2027-03-01 ]; }
places_overdue 2027-03-02 report && ! places_overdue 2027-03-01 report && ! places_overdue 2027-03-02 block; report "places: the deadline is 2027-03-01, and only for report" $?
places_default=$(jq -r '.review.samePlaces' "$hp/defaults.json")
case "$places_default" in (report|block|off) report "places: defaults.json holds review.samePlaces ($places_default)" 0 ;; (*) report "places: defaults.json holds review.samePlaces (got $places_default)" 1 ;; esac
! places_overdue "$(date -u +%Y-%m-%d)" "$places_default"
report "places: review.samePlaces is still \"report\" after 2027-03-01: read the receipts of the fixes, then switch the rule on (\"block\") or remove it" $?

cd "$tmp" || exit 1

echo
if [ "$fail" -eq 0 ]; then echo "check-review-stamp: all passed"; exit 0; fi
echo "check-review-stamp: $fail failure(s)" >&2
exit 1
