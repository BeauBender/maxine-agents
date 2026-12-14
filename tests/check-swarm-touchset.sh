#!/bin/bash
# tests/check-swarm-touchset.sh -- selftest for
# plugins/maxine-agents/scripts/swarm-touchset.sh (AI-team S1).
#
#   - extract: list items under "## Exact files to touch" (backticks and
#     prose tails stripped), stopping at the next heading; a card without
#     the section exits 3 (undeclared = conflicts-with-everything).
#   - overlap: the conservative prefix truth table -- exact match, dir
#     prefix, glob-truncated prefix; disjoint sets exit 0;
#     swarm.overlapExempt entries never collide.
#   - verify: a branch whose diff stays inside the declared set exits 0;
#     an out-of-set file is printed and exits 1; exempt globs pass.
#   - issues backend: extract via issues_body_only (fake gh).
#   - refs backend (AR-16/LOOP62): extract via refs_body_only off a
#     refs-only card with no local kanban/ file at all (fake gh tripwire).
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
ts="$plugin_root/scripts/swarm-touchset.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-swarm-touchset-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

# =============================================================================
# Files-backend fixture with origin (verify diffs against origin/main).
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Touchset Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/kanban/backlog" "$work/src" "$work/docs"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
cat > "$work/kanban/backlog/FIX1-x.md" <<'EOF'
---
id: FIX1
---
# FIX1 -- declared card

## Exact files to touch
- `src/a.sh` -- the main change
- src/sub/
- docs/*.md

## Acceptance test to write FIRST
- [ ] x
EOF
cat > "$work/kanban/backlog/FIX2-x.md" <<'EOF'
---
id: FIX2
---
# FIX2 -- undeclared card

## Goal
No touch section at all.
EOF
cat > "$work/kanban/backlog/FIX3-x.md" <<'EOF'
---
id: FIX3
---
# FIX3 -- punctuation card

## Exact files to touch
- `CHANGELOG.md`.
- `x/y.md`: note
- `x/z.md` (note)
- x/p.md.
- x/q.md, and more
- ` lead.md`
- `trail.md `

## Acceptance test to write FIRST
- [ ] x
EOF
printf 'x\n' > "$work/src/a.sh"
mkdir -p "$work/src/sub"
printf 'y\n' > "$work/src/sub/b.sh"
printf '# d\n' > "$work/docs/d.md"
printf 'z\n' > "$work/src/other.sh"
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

# =============================================================================
# 1. extract.
# =============================================================================
out=$(cd "$work" && "$ts" extract FIX1); rc=$?
check_rc "extract exits 0 for a declared card" 0 "$rc"
check_contains "backticks + prose tails stripped" "src/a.sh" "$out"
check_contains "dir entries survive" "src/sub/" "$out"
check_contains "glob entries survive" "docs/*.md" "$out"
n=$(printf '%s\n' "$out" | grep -c .)
[ "$n" = "3" ] && report "exactly the section's 3 entries (stops at next heading)" 0 \
    || report "expected 3 entries, got $n: [$out]" 1

# LOOP224: a backticked first token is taken as exactly the span; an
# unbackticked one loses trailing sentence punctuation.
out=$(cd "$work" && "$ts" extract FIX3); rc=$?
check_rc "punctuation card extracts" 0 "$rc"
want=$(printf '%s\n' CHANGELOG.md x/y.md x/z.md x/p.md x/q.md lead.md trail.md)
[ "$out" = "$want" ] && report "LOOP224: backticked span exact; unbackticked trailing punctuation stripped" 0 \
    || report "LOOP224: punctuation rows, got [$out]" 1

# LOOP233: later backticked spans on a bullet line are extracted when they are
# LITERAL paths (dotless names count); globs/prose/flags/calls drop.
multi="$work/kanban/backlog/FIX5-x.md"
cat > "$multi" <<'EOF2'
---
id: FIX5
---
# FIX5 -- multi-span card

## Exact files to touch
- `tests/a.sh`, `tests/b.sh` -- two paths
- `docs/c.md` and `CHANGELOG.md` and `d/e.md` -- three paths
- `src/a.c`, `Makefile` -- build
- `tests/a.sh` and `LICENSE`
- `f/g.md` -- run with `--files`, then `git status`, see `foo()` and `word`
- h/i.md, also `j/k.md`
- `l/m.md` (`n/o/`, `p/*.md`)
- `q/r.md` -- strip (`*`, `_`), a `[Unreleased]` entry, `[]` disables, see `/` and `.`
- `config/app.json` -- call `load("app.json")` at boot
- `s/t.md`, `../x`, `/abs`, `./y`, `u/../v`, `s/t.md`

## Acceptance test to write FIRST
- [ ] x
EOF2
out=$(cd "$work" && "$ts" extract FIX5); rc=$?
check_rc "multi-span card extracts" 0 "$rc"
want=$(printf '%s\n' tests/a.sh tests/b.sh docs/c.md CHANGELOG.md d/e.md src/a.c Makefile LICENSE f/g.md word h/i.md j/k.md l/m.md n/o/ q/r.md config/app.json s/t.md)
[ "$out" = "$want" ] && report "LOOP233: literal later spans kept (Makefile, LICENSE); globs, prose, flags, calls, _, ../x, /abs, dups dropped" 0 \
    || report "LOOP233: multi-span rows, got [$out]" 1
rm -f "$multi"

# LOOP225: a backticked span holding a tab / control char is dropped.
tabcard="$work/kanban/backlog/FIX4-x.md"
printf -- '---\nid: FIX4\n---\n# FIX4 -- tab card\n\n## Exact files to touch\n- `ok.md`\n- `tab\there.md`\n- `ctl\001x.md`\n' > "$tabcard"
out=$(cd "$work" && "$ts" extract FIX4); rc=$?
check_rc "tab card extracts" 0 "$rc"
[ "$out" = "ok.md" ] && report "LOOP225: spans with a tab/control char are dropped" 0 \
    || report "LOOP225: tab rows, got [$out]" 1
rm -f "$tabcard"

(cd "$work" && "$ts" extract FIX2) >/dev/null 2>&1; rc=$?
check_rc "an undeclared card exits 3" 3 "$rc"

# =============================================================================
# 2. overlap truth table.
# =============================================================================
p() { printf '%s\n' "$@"; }
p "src/a.sh" > "$tmp/set-a"
p "src/a.sh" > "$tmp/set-a2"
p "src/b.sh" > "$tmp/set-b"
p "src/sub/" > "$tmp/set-subdir"
p "src/sub/deep.sh" > "$tmp/set-subfile"
p "docs/*.md" > "$tmp/set-glob"
p "docs/readme.md" > "$tmp/set-docfile"
p "tests/x.sh" > "$tmp/set-tests"
p "*" > "$tmp/set-star"
p "**" > "$tmp/set-star2"
p "*.md" > "$tmp/set-starmd"
p '\s\r\c/*' > "$tmp/set-bslash"
p "./src/a.c" > "$tmp/set-dotslash"
p "/src/a.c" > "$tmp/set-abs"
p "../src/a.c" > "$tmp/set-dotdot"
p "src/a.c" > "$tmp/set-ac"

run_ol() { (cd "$work" && "$ts" overlap "$1" "$2" 2>/dev/null); }
run_ol "$tmp/set-a" "$tmp/set-a2" >/dev/null; check_rc "exact match collides" 1 "$?"
run_ol "$tmp/set-a" "$tmp/set-b" >/dev/null; check_rc "sibling files are disjoint" 0 "$?"
run_ol "$tmp/set-subdir" "$tmp/set-subfile" >/dev/null; check_rc "a dir prefix collides with a file under it" 1 "$?"
run_ol "$tmp/set-glob" "$tmp/set-docfile" >/dev/null; check_rc "a glob's literal prefix collides with a matching file" 1 "$?"
run_ol "$tmp/set-glob" "$tmp/set-tests" >/dev/null; check_rc "a glob is disjoint from an unrelated tree" 0 "$?"
# LOOP225: an empty-prefix entry conflicts with everything (fail closed).
run_ol "$tmp/set-star" "$tmp/set-ac" >/dev/null; check_rc "a '*'-only card overlaps a declared card" 1 "$?"
run_ol "$tmp/set-ac" "$tmp/set-star" >/dev/null; check_rc "...in either argument order" 1 "$?"
run_ol "$tmp/set-star2" "$tmp/set-ac" >/dev/null; check_rc "a '**'-only card overlaps a declared card" 1 "$?"
run_ol "$tmp/set-starmd" "$tmp/set-ac" >/dev/null; check_rc "a '*.md'-only card overlaps a declared card" 1 "$?"
run_ol "$tmp/set-star" "$tmp/set-star2" >/dev/null; check_rc "two empty-prefix cards collide" 1 "$?"
run_ol "$tmp/set-bslash" "$tmp/set-ac" >/dev/null; check_rc "a backslash-escaped entry overlaps (no literal prefix)" 1 "$?"
run_ol "$tmp/set-dotslash" "$tmp/set-ac" >/dev/null; check_rc "a ./ entry overlaps everything" 1 "$?"
run_ol "$tmp/set-abs" "$tmp/set-ac" >/dev/null; check_rc "an absolute entry overlaps everything" 1 "$?"
run_ol "$tmp/set-dotdot" "$tmp/set-ac" >/dev/null; check_rc "a .. entry overlaps everything" 1 "$?"
# LOOP226: '.', a /./ segment, a doubled // and an inner .. never name a clean
# repo-relative path: they overlap everything. Dotted names keep their prefix.
p "." > "$tmp/set-dot"
p "a/./b" > "$tmp/set-innerdot"
p "src//a.c" > "$tmp/set-dslash"
p "src/../x" > "$tmp/set-innerdd"
p "a/." > "$tmp/set-trdot"
p "src/.." > "$tmp/set-trdd"
p "a..b.md" > "$tmp/set-d1"
p ".github/" > "$tmp/set-d2"
p ".claude/x" > "$tmp/set-d3"
p "x/..y/z" > "$tmp/set-d4"
p "...md" > "$tmp/set-d5"
run_ol "$tmp/set-dot" "$tmp/set-ac" >/dev/null; check_rc "a '.' entry overlaps everything" 1 "$?"
run_ol "$tmp/set-innerdot" "$tmp/set-ac" >/dev/null; check_rc "an 'a/./b' entry overlaps everything" 1 "$?"
run_ol "$tmp/set-dslash" "$tmp/set-ac" >/dev/null; check_rc "a 'src//a.c' entry overlaps everything" 1 "$?"
run_ol "$tmp/set-innerdd" "$tmp/set-ac" >/dev/null; check_rc "an inner '..' entry (src/../x) overlaps everything" 1 "$?"
run_ol "$tmp/set-ac" "$tmp/set-innerdd" >/dev/null; check_rc "...in either argument order" 1 "$?"
run_ol "$tmp/set-trdot" "$tmp/set-ac" >/dev/null; check_rc "a trailing '/.' entry (a/.) overlaps everything" 1 "$?"
run_ol "$tmp/set-trdd" "$tmp/set-ac" >/dev/null; check_rc "a trailing '/..' entry (src/..) overlaps everything" 1 "$?"
for d in d1 d2 d3 d4 d5; do
    run_ol "$tmp/set-$d" "$tmp/set-ac" >/dev/null; rc=$?   # capture first: the label's $(cat) would reset $?
    check_rc "dotted name ($(cat "$tmp/set-$d")) keeps its prefix: disjoint from src/a.c" 0 "$rc"
done
out=$(run_ol "$tmp/set-star" "$tmp/set-ac")
check_contains "the '*' collision names the pair" "overlap: * <-> src/a.c" "$out"

out=$(run_ol "$tmp/set-subdir" "$tmp/set-subfile")
check_contains "a collision names the pair" "overlap: src/sub/ <-> src/sub/deep.sh" "$out"

p "CHANGELOG.md" "src/a.sh" > "$tmp/set-cl-a"
p "CHANGELOG.md" "src/b.sh" > "$tmp/set-cl-b"
(cd "$work" && MAXINE_AGENTS_SWARM_OVERLAPEXEMPT='["CHANGELOG.md"]' "$ts" overlap "$tmp/set-cl-a" "$tmp/set-cl-b") >/dev/null 2>&1
check_rc "swarm.overlapExempt entries never collide" 0 "$?"
(cd "$work" && "$ts" overlap "$tmp/set-cl-a" "$tmp/set-cl-b") >/dev/null 2>&1
check_rc "without the exemption the shared file collides" 1 "$?"

# LOOP227: nonexempt -- exit 0 iff the set holds an entry no exempt glob matches.
p "CHANGELOG.md" > "$tmp/set-cl-only"
: > "$tmp/set-none"
(cd "$work" && MAXINE_AGENTS_SWARM_OVERLAPEXEMPT='["CHANGELOG.md"]' "$ts" nonexempt "$tmp/set-cl-only") >/dev/null 2>&1
check_rc "nonexempt: exempt-only set -> 1" 1 "$?"
(cd "$work" && MAXINE_AGENTS_SWARM_OVERLAPEXEMPT='["CHANGELOG.md"]' "$ts" nonexempt "$tmp/set-cl-a") >/dev/null 2>&1
check_rc "nonexempt: exempt + real entry -> 0" 0 "$?"
(cd "$work" && "$ts" nonexempt "$tmp/set-cl-only") >/dev/null 2>&1
check_rc "nonexempt: no exemption configured -> 0" 0 "$?"
(cd "$work" && "$ts" nonexempt "$tmp/set-none") >/dev/null 2>&1
check_rc "nonexempt: empty set -> 1" 1 "$?"

# =============================================================================
# 3. verify.
# =============================================================================
git -C "$work" checkout -q -b lane-in
printf 'in-set change\n' >> "$work/src/a.sh"
printf 'new doc\n' > "$work/docs/new.md"
git -C "$work" add -A && git -C "$work" commit -q -m "in-set"
git -C "$work" checkout -q main

(cd "$work" && "$ts" verify FIX1 lane-in) >/dev/null 2>&1; rc=$?
check_rc "a diff inside the declared set verifies clean" 0 "$rc"

git -C "$work" checkout -q -b lane-out
printf 'stray\n' >> "$work/src/other.sh"
git -C "$work" add -A && git -C "$work" commit -q -m "out-of-set"
git -C "$work" checkout -q main
out=$(cd "$work" && "$ts" verify FIX1 lane-out 2>/dev/null); rc=$?
check_rc "an out-of-set file fails verify" 1 "$rc"
check_contains "the stray file is named" "out-of-set: src/other.sh" "$out"

(cd "$work" && "$ts" verify FIX2 lane-in) >/dev/null 2>&1; rc=$?
check_rc "verify on an undeclared card exits 3" 3 "$rc"

# LOOP200: a local branch literally named "origin/main" (here parked on the stray lane's tip, so a
# short-name diff base would be empty and verify would wrongly pass) must not stand in for the remote.
git -C "$work" update-ref refs/heads/origin/main "$(git -C "$work" rev-parse lane-out)"
out=$(cd "$work" && "$ts" verify FIX1 lane-out 2>/dev/null); rc=$?
check_rc "verify ignores a local branch named origin/main (still fails the stray file)" 1 "$rc"
check_contains "verify with a decoy origin/main still names the stray file" "out-of-set: src/other.sh" "$out"
git -C "$work" update-ref -d refs/heads/origin/main

# =============================================================================
# 4. Issues backend extract (fake gh).
# =============================================================================
gh_bin="$tmp/gh-bin"; gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
python3 - "$gh_state" <<'EOF'
import json, sys
state = sys.argv[1]
json.dump({"title": "GH1 -- issues card", "state": "open",
           "labels": ["id:GH1", "state:backlog"],
           "body": "## Exact files to touch\n- src/gh.sh\n\n## Acceptance test to write FIRST\n- [ ] x"},
          open(f"{state}/issues/1.json", "w"))
EOF
echo 1 > "$gh_state/issue-counter"
iwork="$tmp/iwork"
make_fixture_repo "$iwork" '{"enabled":true,"kanban":{"source":"issues","repo":"fake/fake"}}'
out=$(cd "$iwork" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$ts" extract GH1 2>/dev/null); rc=$?
check_rc "issues-mode extract exits 0" 0 "$rc"
check_contains "issues-mode extract reads the Issue body" "src/gh.sh" "$out"

# =============================================================================
# 5. Refs backend extract (AR-16/LOOP62): the admission-control input off a
#    REFS-ONLY card -- no local kanban/ file exists anywhere for it, so a
#    files-bound extract would find nothing; _st_body's refs arm reads the
#    materialized payload via refs_body_only instead. Bare-tracker fixture
#    (the recipe in tests/check-kanban-refs-lib.sh) + a dedicated fake gh on
#    PATH as a zero-gh tripwire (refs never shells out to gh).
# =============================================================================
kanban="$plugin_root/scripts/kanban.sh"
rorigin="$tmp/refs-origin.git"
rwork="$tmp/refs-work"
git init -q --bare "$rorigin"
git init -q "$rwork"
git -C "$rwork" config user.email t@example.com
git -C "$rwork" config user.name "Touchset Refs Test"
git -C "$rwork" config commit.gpgsign false
git -C "$rwork" remote add origin "$rorigin"
mkdir -p "$rwork/.claude"
printf '{"kanban":{"source":"refs"}}\n' > "$rwork/.claude/maxine-agents.json"
: > "$rwork/.keep"
git -C "$rwork" add -A
git -C "$rwork" commit -q -m init
git -C "$rwork" push -q origin HEAD:main
git -C "$rwork" fetch -q origin main

rgh_bin="$tmp/gh-bin-refs"; rgh_state="$tmp/gh-state-refs"
make_fake_gh "$rgh_bin" "$rgh_state" >/dev/null

cat > "$tmp/REF1-refs-src.md" <<'EOF'
---
id: REF1
---
# REF1 -- refs-only declared card

## Exact files to touch
- src/refs-a.sh
- docs/refs/*.md

## Acceptance test to write FIRST
- [ ] x
EOF
(cd "$rwork" && env FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$kanban" stage "$tmp/REF1-refs-src.md" backlog --source=refs) >/dev/null 2>&1

if [ ! -d "$rwork/kanban" ]; then
    report "refs-mode fixture: no local kanban/ directory exists (genuinely refs-only)" 0
else
    report "refs-mode fixture: no local kanban/ directory exists (genuinely refs-only)" 1
fi

out=$(cd "$rwork" && FAKE_GH_STATE_DIR="$rgh_state" PATH="$rgh_bin:$PATH" "$ts" extract REF1 2>/dev/null); rc=$?
check_rc "refs-mode extract exits 0 for a refs-only card (no local file)" 0 "$rc"
check_contains "refs-mode extract reads the card-ref payload" "src/refs-a.sh" "$out"
check_contains "refs-mode extract's glob entry survives" "docs/refs/*.md" "$out"
n=$(printf '%s\n' "$out" | grep -c .)
[ "$n" = "2" ] && report "refs-mode extract: exactly the section's 2 entries" 0 \
    || report "refs-mode extract: expected 2 entries, got $n: [$out]" 1

if [ -s "$rgh_state/calls.log" ]; then
    report "refs-mode extract: fake-gh calls.log stays EMPTY (no gh shellout)" 1
else
    report "refs-mode extract: fake-gh calls.log stays EMPTY (no gh shellout)" 0
fi

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-swarm-touchset: ok (all checks passed)"
    exit 0
fi
echo "check-swarm-touchset: $fail check(s) failed" >&2
exit 1
