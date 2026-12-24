#!/bin/bash
# tests/check-review-stamp-rewrite.sh -- selftest for review-stamp.sh
# `amend --rebased --old-base` (LOOP150): carrying a clean stamp across a
# HISTORY REWRITE of the default branch, where the plain --rebased replay
# conflicts or widens because the old head and the new base share nothing
# after the fork point. Also pins the `fork` field `write` now records.
#
# Fixture: a bare origin whose main gains a "secret" commit, a branch
# reviewed on top of it, then main rewritten without the secret and the
# branch replayed onto the rewritten main.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
rs="$repo_root/plugins/maxine-agents/scripts/review-stamp.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-review-stamp-rewrite.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
rc_is() { [ "$2" -eq "$3" ] && report "$1" 0 || report "$1 (rc $2, want $3)" 1; }
has() { case "$3" in *"$2"*) report "$1" 0 ;; *) report "$1 (missing '$2' in: $3)" 1 ;; esac; }

origin="$tmp/origin.git"; work="$tmp/work"; other="$tmp/other"
git init -q --bare "$origin"
git -C "$origin" symbolic-ref HEAD refs/heads/main
git init -q -b main "$work" 2>/dev/null || { git init -q "$work"; git -C "$work" checkout -q -b main; }
mkdir -p "$work/src" "$work/.claude"
printf '{"enabled": true}\n' > "$work/.claude/maxine-agents.json"
printf 'base\n' > "$work/src/a.txt"
git -C "$work" add -A; git -C "$work" commit -q -m "root"
printf 'secret\n' > "$work/src/secret.txt"
git -C "$work" add -A; git -C "$work" commit -q -m "add secret"
M=$(git -C "$work" rev-parse HEAD); MP=$(git -C "$work" rev-parse HEAD~1)
git -C "$work" remote add origin "$origin"
git -C "$work" push -q origin main
git -C "$work" fetch -q origin
git -C "$work" remote set-head origin main >/dev/null 2>&1 || true

# the reviewed branch: one commit on top of M
git -C "$work" checkout -q -b feat origin/main
printf 'feature\n' > "$work/src/feat.txt"; git -C "$work" add -A; git -C "$work" commit -q -m "feat"
OLD=$(git -C "$work" rev-parse HEAD); O7=$(printf '%s' "$OLD" | cut -c1-7)
mkrep() { # mkrep <file> <head7>
    printf '## review-correctness -- LOOP150 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "$2" > "$1"
}
mkrep "$tmp/rep.md" "$O7"
out=$(cd "$work" && "$rs" write --head "$OLD" --base origin/main --pass correctness="$tmp/rep.md" 2>&1); rc=$?
rc_is "W1 write succeeds" "$rc" 0
fork=$(cd "$work" && "$rs" show --head "$OLD" | sed -n 's/^  "fork": "\(.*\)",$/\1/p')
[ "$fork" = "$M" ] && report "W1 write records the fork point (merge-base with the base)" 0 || report "W1 fork is '$fork', want $M" 1

# rewrite main: M is replaced by M' (secret removed), pushed over origin/main
git clone -q "$origin" "$other" 2>/dev/null
git -C "$other" checkout -q main
git -C "$other" rm -q src/secret.txt
git -C "$other" commit -q --amend --allow-empty -m "add secret (rewritten: removed)"
git -C "$other" push -q --force origin main
git -C "$work" fetch -q origin
MR=$(git -C "$work" rev-parse origin/main)

# the branch replayed onto the rewritten main: byte-identical branch patch
git -C "$work" checkout -q -B feat2 origin/main
git -C "$work" cherry-pick "$OLD" >/dev/null
NEW=$(git -C "$work" rev-parse HEAD)

# R1: the plain --rebased replay refuses (it would carry the secret back)
out=$(cd "$work" && "$rs" amend --rebased --from "$OLD" --head "$NEW" 2>&1); rc=$?
rc_is "R1 plain --rebased refuses across the rewrite" "$rc" 2

# R2: --old-base older than the reviewed fork point refuses, even though a
# head that re-adds the secret would match that wider patch
git -C "$work" checkout -q -B wide origin/main
git -C "$work" checkout -q "$OLD" -- src
git -C "$work" commit -q -m "wide"
WIDE=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --rebased --old-base "$MP" --from "$OLD" --head "$WIDE" 2>&1); rc=$?
rc_is "R2 an --old-base older than the reviewed fork point is refused" "$rc" 2
has "R2 says it is not the reviewed fork point" "not the fork point the stamp was reviewed against" "$out"
[ ! -f "$work/.claude/.pr-checks/review-$WIDE.json" ] && report "R2 no stamp for the widened head" 0 || report "R2 a stamp was written for the widened head" 1

# R3: a changed branch patch refuses
git -C "$work" checkout -q -B feat3 origin/main
printf 'feature changed\n' > "$work/src/feat.txt"; git -C "$work" add src; git -C "$work" commit -q -m "feat changed"
CH=$(git -C "$work" rev-parse HEAD)
out=$(cd "$work" && "$rs" amend --rebased --old-base "$M" --from "$OLD" --head "$CH" 2>&1); rc=$?
rc_is "R3 a changed branch patch is refused" "$rc" 2
has "R3 says the patch changed" "branch patch changed" "$out"

# R4: the right fork point and an identical patch carry the stamp
out=$(cd "$work" && "$rs" amend --rebased --old-base "$M" --from "$OLD" --head "$NEW" 2>&1); rc=$?
rc_is "R4 identical branch patch across the rewrite carries the stamp" "$rc" 0
out=$(cd "$work" && "$rs" check --head "$NEW" --base origin/main 2>&1); rc=$?
rc_is "R4 the carried stamp checks clean" "$rc" 0
nf=$(cd "$work" && "$rs" show --head "$NEW" | sed -n 's/^  "fork": "\(.*\)",$/\1/p')
[ "$nf" = "$MR" ] && report "R4 the carried stamp records the new fork point" 0 || report "R4 fork is '$nf', want $MR" 1
has "R4 the diffstat names the rewrite path" "rewritten base" "$(cd "$work" && "$rs" show --head "$NEW")"

# R5: --old-base without --rebased, or on write, is refused
out=$(cd "$work" && "$rs" amend --old-base "$M" --from "$OLD" --head "$NEW" --accepted "correctness:I1: x" 2>&1); rc=$?
rc_is "R5 --old-base without --rebased is refused" "$rc" 2
has "R5 says where it belongs" "only for 'amend --rebased'" "$out"

# R6: the head must sit on the current default tip
printf 'later\n' > "$other/src/later.txt"; git -C "$other" add -A; git -C "$other" commit -q -m later; git -C "$other" push -q origin main
git -C "$work" fetch -q origin
rm -f "$work/.claude/.pr-checks/review-$NEW.json"
out=$(cd "$work" && "$rs" amend --rebased --old-base "$M" --from "$OLD" --head "$NEW" 2>&1); rc=$?
rc_is "R6 a head that is not on the current default tip is refused" "$rc" 2
has "R6 says rebase onto the tip" "does not sit on the current" "$out"

# R7: a stamp with no recorded fork and a ref base cannot be checked
git -C "$work" checkout -q -B feat4 origin/main
git -C "$work" cherry-pick "$OLD" >/dev/null
N4=$(git -C "$work" rev-parse HEAD)
sp="$work/.claude/.pr-checks/review-$OLD.json"
sed '/^  "fork": /d; s/^  "base": "[^"]*"/  "base": "origin\/main"/' "$sp" > "$tmp/nofork.json" && cp "$tmp/nofork.json" "$sp"
out=$(cd "$work" && "$rs" amend --rebased --old-base "$M" --from "$OLD" --head "$N4" 2>&1); rc=$?
rc_is "R7 a stamp without a fork point and with a ref base is refused" "$rc" 2
has "R7 says no fork point is recorded" "records no fork point" "$out"

# R8: ...but a pre-LOOP150 stamp whose base is a full sha (what `write`
# records) derives it
sed "s/^  \"base\": \"[^\"]*\"/  \"base\": \"$M\"/" "$sp" > "$tmp/shabase.json" && cp "$tmp/shabase.json" "$sp"
out=$(cd "$work" && "$rs" amend --rebased --old-base "$M" --from "$OLD" --head "$N4" 2>&1); rc=$?
rc_is "R8 a stamp with a full-sha base derives the fork point and carries" "$rc" 0

# =============================================================================
# Review round 1 on a5cc755 (security B1/B2/I1, correctness B1/I1/I2): each
# scenario gets a fresh fixture -- fx <dir> builds origin + work + other with
# main = root, M (adds src/secret.txt), and a reviewed branch on M.
# =============================================================================
fx() { # fx <dir>; sets W O X FM FOLD
    local d="$tmp/$1"
    O="$d/origin.git"; W="$d/work"; X="$d/other"
    git init -q --bare "$O"; git -C "$O" symbolic-ref HEAD refs/heads/main
    git init -q "$W"; git -C "$W" checkout -q -B main
    mkdir -p "$W/src" "$W/.claude"; printf '{"enabled": true}\n' > "$W/.claude/maxine-agents.json"
    printf 'base\n' > "$W/src/a.txt"; git -C "$W" add -A; git -C "$W" commit -q -m root
    printf 'secret\n' > "$W/src/secret.txt"; git -C "$W" add src; git -C "$W" commit -q -m secret
    FM=$(git -C "$W" rev-parse HEAD)
    git -C "$W" remote add origin "$O"; git -C "$W" push -q origin main; git -C "$W" fetch -q origin
    git -C "$W" remote set-head origin main >/dev/null 2>&1 || true
    git -C "$W" checkout -q -b feat origin/main
    printf 'feature\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m feat
    FOLD=$(git -C "$W" rev-parse HEAD)
    git clone -q "$O" "$X" 2>/dev/null
}
fx_stamp() { # fx_stamp <head> [important-id]
    local h7; h7=$(printf '%s' "$1" | cut -c1-7)
    { printf '## review-correctness -- LOOP150 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n' "$h7"
      [ -n "${2:-}" ] && printf -- '- %s wrong -- a:1 -- Proof: x -- Fix: y\n' "$2"
      printf '### Notes (max 5)\n'; } > "$tmp/fxrep.md"
    (cd "$W" && "$rs" write --head "$1" --base origin/main --pass correctness="$tmp/fxrep.md") >/dev/null 2>&1
}
fx_rewrite() { # drop the secret from main's tip commit and force-push it
    git -C "$X" checkout -q main; git -C "$X" pull -q origin main 2>/dev/null
    git -C "$X" rm -q src/secret.txt; git -C "$X" commit -q --amend --allow-empty -m "secret (rewritten: removed)"
    git -C "$X" push -q --force origin main; git -C "$W" fetch -q origin
}

# next_line <row> <head> <output>: a refusal after a rewrite prints the passes that the change needs, which adds src/secret.txt again
# (tier H), and the write line with the head and the rewritten branch as its base (LOOP709)
next_line() {
    has "$1 ...and naming the passes the change needs" "is tier H and needs the passes correctness,security,spec" "$3"
    has "$1 ...with the write line against the rewritten branch" \
        "write --head $2 --base $(git -C "$W" rev-parse origin/main) --pass correctness=REPORT-correctness --pass security=REPORT-security --pass spec=REPORT-spec" "$3"
}

# S1 (security B1, correctness I2): diff.relative + a cwd below the root, and a
# gitlink hidden by diff.ignoreSubmodules / an untracked .gitmodules, cannot
# smuggle unreviewed paths past the patch comparison
fx s1; fx_stamp "$FOLD"; fx_rewrite
git -C "$W" checkout -q -B lane origin/main; git -C "$W" cherry-pick "$FOLD" >/dev/null
printf '#!/bin/sh\n' > "$W/evil.sh"; git -C "$W" add evil.sh
git -C "$W" update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,vendor/payload
git -C "$W" commit -q -m "unreviewed"
S1H=$(git -C "$W" rev-parse HEAD)
printf '[submodule "payload"]\n\tpath = vendor/payload\n\turl = ./x\n\tignore = all\n' > "$W/.gitmodules"
git -C "$W" config diff.relative true; git -C "$W" config diff.ignoreSubmodules all
out=$(cd "$W/src" && "$rs" amend --rebased --old-base "$FM" --from "$FOLD" --head "$S1H" 2>&1); rc=$?
rc_is "S1 diff.relative/ignoreSubmodules/.gitmodules cannot hide unreviewed paths" "$rc" 2
has "S1 says the patch changed" "branch patch changed" "$out"
git -C "$W" config --unset diff.relative; git -C "$W" config --unset diff.ignoreSubmodules; rm -f "$W/.gitmodules"

# S2 (security B2, correctness I1): a pre-LOOP150 stamp that an amend already
# carried keeps its ORIGINAL base; no fork is derived from it
fx s2; fx_stamp "$FOLD"; fx_rewrite
sp2="$W/.claude/.pr-checks/review-$FOLD.json"
# awk, not a sed "\n" replacement: BSD sed writes a literal n there
awk -v a="$FM" '/^  "fork": /{next} {print} /^  "plugin_version": /{print "  \"amended_from\": \"" a "\","; print "  \"amend_diffstat\": \"rebased (tree identical to the replayed change)\","}' "$sp2" > "$tmp/s2.json" && cp "$tmp/s2.json" "$sp2"
grep -q '"amended_from"' "$sp2" && report "S2 fixture: legacy carried stamp built" 0 || report "S2 fixture: amended_from missing" 1
git -C "$W" checkout -q -B lane origin/main; git -C "$W" cherry-pick "$FOLD" >/dev/null
out=$(cd "$W" && "$rs" amend --rebased --old-base "$FM" --from "$FOLD" --head "$(git -C "$W" rev-parse HEAD)" 2>&1); rc=$?
rc_is "S2 a carried legacy stamp derives no fork point" "$rc" 2
has "S2 says so" "records no fork point" "$out"

# S3 (security I1): a plain `git rebase origin/main` after the rewrite replays
# the purged commit; plain --rebased refuses because the fork point moved
fx s3; fx_stamp "$FOLD"; fx_rewrite
git -C "$W" checkout -q -B lane "$FOLD"; git -C "$W" rebase -q origin/main >/dev/null 2>&1
S3H=$(git -C "$W" rev-parse HEAD)
git -C "$W" diff --name-only origin/main "$S3H" | grep -q secret.txt && report "S3 fixture: the rebase re-added the purged file" 0 || report "S3 fixture: rebase did not replay the secret" 1
out=$(cd "$W" && "$rs" amend --rebased --from "$FOLD" --head "$S3H" 2>&1); rc=$?
rc_is "S3 plain --rebased refuses when the recorded fork point moved" "$rc" 2
has "S3 says the fork point moved" "fork point moved" "$out"
next_line "S3" "$S3H" "$out"

# S4 (correctness B1): a rework that merged main moves the recorded fork, so
# an --old-base naming the first review's fork no longer carries base commits
fx s4; fx_stamp "$FOLD" I1
printf 'later\n' > "$X/src/later.txt"; git -C "$X" add src; git -C "$X" commit -q -m later; git -C "$X" push -q origin main
git -C "$W" fetch -q origin
git -C "$W" merge -q --no-edit origin/main >/dev/null
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S4H=$(git -C "$W" rev-parse HEAD); S4B=$(git -C "$W" rev-parse origin/main)
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S4H" --accepted "correctness:I1: fixed in $(printf '%s' "$S4H" | cut -c1-7)" 2>&1); rc=$?
rc_is "S4 the rework amend succeeds" "$rc" 0
s4f=$(cd "$W" && "$rs" show --head "$S4H" | sed -n 's/^  "fork": "\(.*\)",$/\1/p')
[ "$s4f" = "$S4B" ] && report "S4 the amend moves the fork to the merged base" 0 || report "S4 fork is '$s4f', want $S4B" 1
out=$(cd "$W" && "$rs" amend --rebased --old-base "$FM" --from "$S4H" --head "$S4H" 2>&1); rc=$?
rc_is "S4 --old-base naming the first review's fork is refused" "$rc" 2
has "S4 ...because it is not the recorded fork point" "not the fork point the stamp was reviewed against" "$out"

# S6 (LOOP150 security round 2 B1, then LOOP155): after a rewrite the
# reviewed stamp no longer checks clean, a rework amend refuses instead of
# carrying, a naive rebase is refused, and the honest path still works:
# replay the reviewed commits, carry with --old-base, then amend the rework
fx s6; fx_stamp "$FOLD"; fx_rewrite
out=$(cd "$W" && "$rs" check --head "$FOLD" --base origin/main --tier L 2>&1); rc=$?
rc_is "S6 a stamp whose default branch was rewritten under it no longer checks clean" "$rc" 1
has "S6 ...and says the fork moved" "fork moved" "$out"
git -C "$W" checkout -q feat
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S6H1=$(git -C "$W" rev-parse HEAD)
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S6H1" --accepted "correctness:I1: fixed in $(printf '%s' "$S6H1" | cut -c1-7)" 2>&1); rc=$?
rc_is "S6 a rework amend after a rewrite is refused" "$rc" 2
has "S6 ...naming the rewrite" "rewritten under the stamp" "$out"
next_line "S6" "$S6H1" "$out"
git -C "$W" checkout -q -B s6naive "$FOLD"; git -C "$W" rebase -q origin/main >/dev/null 2>&1
out=$(cd "$W" && "$rs" amend --rebased --from "$FOLD" --head "$(git -C "$W" rev-parse HEAD)" 2>&1); rc=$?
rc_is "S6 a naive rebase that replays the purged commit is refused" "$rc" 2
git -C "$W" checkout -q -B s6honest origin/main
git -C "$W" cherry-pick "$FM..$FOLD" >/dev/null 2>&1
S6N=$(git -C "$W" rev-parse HEAD)
out=$(cd "$W" && "$rs" amend --rebased --old-base "$FM" --from "$FOLD" --head "$S6N" 2>&1); rc=$?
rc_is "S6 the honest replay with --old-base carries" "$rc" 0
[ "$rc" -eq 0 ] || echo "  S6 honest: $out" >&2
(cd "$W" && "$rs" show --head "$S6N") | grep -q '"amended_from"' && report "S6 fixture: the carried stamp exists" 0 || report "S6 fixture: no carried stamp" 1

# S7 (LOOP155, the card's repro): the rework MERGES the rewritten default
# branch, so the PR diff re-adds the purged file; the amend is refused
fx s7; fx_stamp "$FOLD" I1; fx_rewrite
git -C "$W" checkout -q feat
git -C "$W" merge -q --no-edit origin/main >/dev/null 2>&1
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S7H=$(git -C "$W" rev-parse HEAD)
git -C "$W" diff --name-only origin/main...HEAD | grep -q secret.txt && report "S7 fixture: the PR diff re-adds the purged file" 0 || report "S7 fixture: purged file not in the PR diff" 1
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S7H" --accepted "correctness:I1: fixed in $(printf '%s' "$S7H" | cut -c1-7)" 2>&1); rc=$?
rc_is "S7 a rework that merged the rewritten branch is refused" "$rc" 2

# S7b (LOOP155 correctness I1): a rewrite of the ROOT leaves no shared history
# at all (empty merge-base); the rework amend refuses there too
fx s7b; fx_stamp "$FOLD" I1
git -C "$X" checkout -q --orphan fresh; git -C "$X" rm -rqf . >/dev/null 2>&1
printf 'base\n' > "$X/a.txt"; git -C "$X" add a.txt; git -C "$X" commit -q -m "new root"
git -C "$X" push -q --force origin fresh:main; git -C "$W" fetch -q origin
git -C "$W" checkout -q feat
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S7bH=$(git -C "$W" rev-parse HEAD)
git -C "$W" merge-base "$S7bH" origin/main >/dev/null 2>&1 && report "S7b fixture: no shared history expected" 1 || report "S7b fixture: no shared history" 0
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S7bH" --accepted "correctness:I1: fixed in $(printf '%s' "$S7bH" | cut -c1-7)" 2>&1); rc=$?
rc_is "S7b a rework amend with no shared history is refused" "$rc" 2
has "S7b ...as rewritten under the stamp" "rewritten under the stamp" "$out"

# S8 (LOOP155 security I1): a default branch with another name and no
# origin/HEAD (an origin added with `git remote add`) resolves to nothing;
# a stamp that records a fork must not check clean then, and does once the
# default branch is set
d8="$tmp/s8"; O8="$d8/origin.git"; W8="$d8/work"
git init -q --bare "$O8"; git -C "$O8" symbolic-ref HEAD refs/heads/master
git init -q "$W8"; git -C "$W8" checkout -q -B master
printf 'base\n' > "$W8/a.txt"; git -C "$W8" add a.txt; git -C "$W8" commit -q -m root
git -C "$W8" remote add origin "$O8"; git -C "$W8" push -q origin master; git -C "$W8" fetch -q origin
# git 2.48+ creates origin/HEAD on fetch (remote.origin.followRemoteHEAD): drop it, S8 needs it unset
git -C "$W8" remote set-head origin -d >/dev/null 2>&1
git -C "$W8" checkout -q -b lane8; printf 'x\n' > "$W8/b.txt"; git -C "$W8" add b.txt; git -C "$W8" commit -q -m lane
S8H=$(git -C "$W8" rev-parse HEAD)
printf '## review-correctness -- LOOP155 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "$(printf '%s' "$S8H" | cut -c1-7)" > "$tmp/s8rep.md"
(cd "$W8" && "$rs" write --head "$S8H" --base origin/master --pass correctness="$tmp/s8rep.md") >/dev/null 2>&1
git -C "$W8" symbolic-ref -q refs/remotes/origin/HEAD >/dev/null 2>&1 && report "S8 fixture: origin/HEAD must be unset" 1 || report "S8 fixture: no origin/HEAD" 0
out=$(cd "$W8" && "$rs" check --head "$S8H" --tier L 2>&1); rc=$?
rc_is "S8 a stamp with a fork does not check clean when no default branch resolves" "$rc" 1
has "S8 ...and says how to fix it" "git remote set-head origin -a" "$out"
git -C "$W8" remote set-head origin master >/dev/null 2>&1
out=$(cd "$W8" && "$rs" check --head "$S8H" --tier L 2>&1); rc=$?
rc_is "S8 ...and checks clean once origin/HEAD is set" "$rc" 0

# =============================================================================
# LOOP156: a rewrite of commits AFTER the reviewed fork. main gains S (a private
# file) then G; the lane's local main stays at G while origin/main is rewritten
# without S. The lane's fork is unchanged, so only the purged-history rule sees
# a merge of the stale main. fx_purge <path>: S adds <path>, G adds docs/g.md;
# sets PS (S), PG (G), PR (the rewritten tip).
# =============================================================================
fx_purge() {
    git -C "${W:?}" checkout -q main
    mkdir -p "${W:?}/$(dirname "$1")"; printf 'private\n' > "${W:?}/$1"
    git -C "${W:?}" add "$1"; git -C "${W:?}" commit -q -m "private S"; PS=$(git -C "${W:?}" rev-parse HEAD)
    mkdir -p "${W:?}/docs"; printf 'g\n' > "${W:?}/docs/g.md"
    git -C "${W:?}" add docs; git -C "${W:?}" commit -q -m "G"; PG=$(git -C "${W:?}" rev-parse HEAD)
    git -C "${W:?}" push -q origin main; git -C "${W:?}" fetch -q origin
    fx_purge_rewrite "${W:?}"
}
fx_purge_rewrite() { # <clone to fetch into>: drop PS from origin's main, keep PG's patch
    git -C "${X:?}" checkout -q main; git -C "${X:?}" fetch -q origin; git -C "${X:?}" reset -q --hard "$PS~1"
    git -C "${X:?}" cherry-pick "$PG" >/dev/null 2>&1
    git -C "${X:?}" push -q --force origin main; git -C "${1:?}" fetch -q origin
    PR=$(git -C "${1:?}" rev-parse origin/main)
}

# S9 (LOOP156 amend repro): the rework merges the stale local main and fixes I1
fx s9; fx_stamp "$FOLD" I1; fx_purge src/private.txt
git -C "$W" reflog exists refs/remotes/origin/main && report "S9 fixture: origin/main keeps a reflog" 0 || report "S9 fixture: no reflog for origin/main" 1
git -C "$W" merge-base --is-ancestor "$PS" "$PR" && report "S9 fixture: S must be purged" 1 || report "S9 fixture: the rewrite purged S" 0
git -C "$W" checkout -q -b s9clean "$FOLD"
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S9C=$(git -C "$W" rev-parse HEAD)
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S9C" --accepted "correctness:I1: fixed in $(printf '%s' "$S9C" | cut -c1-7)" 2>&1); rc=$?
rc_is "S9 a rework that does not reach the purged commit still carries after the rewrite" "$rc" 0
git -C "$W" checkout -q feat
git -C "$W" merge -q --no-edit main >/dev/null 2>&1
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S9H=$(git -C "$W" rev-parse HEAD)
git -C "$W" diff --name-only origin/main...HEAD | grep -q private.txt && report "S9 fixture: the PR diff re-adds the purged file" 0 || report "S9 fixture: purged file not in the PR diff" 1
git -C "$W" merge-base --is-ancestor "$FM" "$(git -C "$W" merge-base "$S9H" origin/main)" && report "S9 fixture: the fork is unchanged (LOOP155 cannot see it)" 0 || report "S9 fixture: the fork moved" 1
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S9H" --accepted "correctness:I1: fixed in $(printf '%s' "$S9H" | cut -c1-7)" 2>&1); rc=$?
rc_is "S9 a rework that merged a ref from before the rewrite is refused" "$rc" 2
has "S9 ...as history the default branch no longer contains" "once held and no longer contains" "$out"
[ ! -f "$W/.claude/.pr-checks/review-$S9H.json" ] && report "S9 no stamp for the merged head" 0 || report "S9 a stamp was written for the merged head" 1

# S10 (LOOP156 grace repro): S and G touch only docs and no amend runs; the
# doc-only ancestor grace must not accept the merge of the stale main
fx s10; fx_stamp "$FOLD"; fx_purge docs/private.md
out=$(cd "$W" && "$rs" check --head "$FOLD" --base origin/main --tier L 2>&1); rc=$?
rc_is "S10 the reviewed head still checks clean after the rewrite (it never reached S)" "$rc" 0
git -C "$W" checkout -q feat
git -C "$W" merge -q --no-edit main >/dev/null 2>&1
S10H=$(git -C "$W" rev-parse HEAD)
git -C "$W" diff --name-only origin/main...HEAD | grep -q private.md && report "S10 fixture: the PR diff re-adds the purged doc" 0 || report "S10 fixture: purged doc not in the PR diff" 1
out=$(cd "$W" && "$rs" check --head "$S10H" --base origin/main --tier L 2>&1); rc=$?
rc_is "S10 the doc-only grace refuses a head that reaches a purged commit" "$rc" 1
has "S10 ...as purged history" "purged history" "$out"

# S11 (LOOP156): a lane that merges an advanced (not rewritten) origin/main carries
fx s11; fx_stamp "$FOLD" I1
git -C "$X" checkout -q main
printf 'adv\n' > "$X/src/adv.txt"; git -C "$X" add src; git -C "$X" commit -q -m adv; git -C "$X" push -q origin main
git -C "$W" fetch -q origin; git -C "$W" checkout -q feat
git -C "$W" merge -q --no-edit origin/main >/dev/null 2>&1
printf 'fixed\n' > "$W/src/feat.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S11H=$(git -C "$W" rev-parse HEAD)
out=$(cd "$W" && "$rs" amend --from "$FOLD" --head "$S11H" --accepted "correctness:I1: fixed in $(printf '%s' "$S11H" | cut -c1-7)" 2>&1); rc=$?
rc_is "S11 a rework that merged the advanced default branch carries" "$rc" 0
[ "$rc" -eq 0 ] || echo "  S11: $out" >&2
out=$(cd "$W" && "$rs" check --head "$S11H" --base origin/main --tier L 2>&1); rc=$?
rc_is "S11 ...and checks clean" "$rc" 0

# S12 (LOOP156 with LOOP149/LOOP204): a stacked child cut from its parent card's
# branch, stamped against the parent, merges the parent's next commit and an
# unpushed local branch (history the default branch never held) and carries,
# although the default branch was rewritten (S purged) before the child was cut.
fx s12; fx_purge src/private.txt
git -C "$W" checkout -q -b parent origin/main
printf 'p1\n' > "$W/src/p.txt"; git -C "$W" add src; git -C "$W" commit -q -m p1
git -C "$W" push -q origin parent; git -C "$W" fetch -q origin
git -C "$W" checkout -q -b child origin/parent
printf 'c1\n' > "$W/src/c.txt"; git -C "$W" add src; git -C "$W" commit -q -m c1
S12O=$(git -C "$W" rev-parse HEAD); h7=$(printf '%s' "$S12O" | cut -c1-7)
printf '## review-correctness -- LOOP156 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n- I1 wrong -- a:1 -- Proof: x -- Fix: y\n### Notes (max 5)\n' "$h7" > "$tmp/s12rep.md"
out=$(cd "$W" && "$rs" write --head "$S12O" --base origin/parent --pass correctness="$tmp/s12rep.md" 2>&1); rc=$?
rc_is "S12 fixture: the stacked child is stamped against its parent" "$rc" 0
git -C "$W" checkout -q parent
printf 'p2\n' > "$W/src/p.txt"; git -C "$W" add src; git -C "$W" commit -q -m p2
git -C "$W" push -q origin parent; git -C "$W" fetch -q origin
git -C "$W" checkout -q -b local-only origin/main
printf 'u\n' > "$W/src/u.txt"; git -C "$W" add src; git -C "$W" commit -q -m unpushed
git -C "$W" checkout -q child
git -C "$W" merge -q --no-edit origin/parent >/dev/null 2>&1
git -C "$W" merge -q --no-edit local-only >/dev/null 2>&1
printf 'c2\n' > "$W/src/c.txt"; git -C "$W" add src; git -C "$W" commit -q -m fix
S12H=$(git -C "$W" rev-parse HEAD)
out=$(cd "$W" && "$rs" amend --base origin/parent --from "$S12O" --head "$S12H" --accepted "correctness:I1: fixed in $(printf '%s' "$S12H" | cut -c1-7)" 2>&1); rc=$?
rc_is "S12 a stacked rework that merged its parent and an unpushed branch carries" "$rc" 0
[ "$rc" -eq 0 ] || echo "  S12: $out" >&2
out=$(cd "$W" && "$rs" check --head "$S12H" --base origin/parent --tier L 2>&1); rc=$?
rc_is "S12 ...and checks clean against its parent" "$rc" 0
[ "$rc" -eq 0 ] || echo "  S12 check: $out" >&2

# S13 (LOOP156 round 1, correctness I1): a FRESH clone taken at G logs no
# reflog entry for its clone-time tip; the first fetch after the rewrite logs it
# only as the OLD value. A stamp from before `dtip` (stripped here) must still
# see it. A re-review of the merged head does not clear the refusal.
fx s13
git -C "${X:?}" checkout -q main; git -C "${X:?}" pull -q origin main 2>/dev/null
printf 'private\n' > "${X:?}/src/private.txt"; git -C "${X:?}" add src; git -C "${X:?}" commit -q -m "private S"; PS=$(git -C "${X:?}" rev-parse HEAD)
mkdir -p "${X:?}/docs"; printf 'g\n' > "${X:?}/docs/g.md"; git -C "${X:?}" add docs; git -C "${X:?}" commit -q -m G; PG=$(git -C "${X:?}" rev-parse HEAD)
git -C "${X:?}" push -q origin main
C13="$tmp/s13/clone"; git clone -q "${O:?}" "${C13:?}" 2>/dev/null
git -C "${C13:?}" checkout -q -b lane "$FM"
printf 'feature\n' > "${C13:?}/src/feat.txt"; git -C "${C13:?}" add src; git -C "${C13:?}" commit -q -m feat
S13O=$(git -C "${C13:?}" rev-parse HEAD)
W="$C13"; fx_stamp "$S13O" I1
sp13="${C13:?}/.claude/.pr-checks/review-$S13O.json"
sed '/^  "dtip": /d' "$sp13" > "$tmp/s13.json" && cp "$tmp/s13.json" "$sp13"
grep -q '"dtip"' "$sp13" && report "S13 fixture: dtip stripped" 1 || report "S13 fixture: a stamp without dtip" 0
fx_purge_rewrite "${C13:?}"
git -C "${C13:?}" merge -q --no-edit main >/dev/null 2>&1
printf 'fixed\n' > "${C13:?}/src/feat.txt"; git -C "${C13:?}" add src; git -C "${C13:?}" commit -q -m fix
S13H=$(git -C "${C13:?}" rev-parse HEAD)
git -C "${C13:?}" merge-base --is-ancestor "$PS" "$S13H" && report "S13 fixture: the merged head reaches S" 0 || report "S13 fixture: S not reached" 1
out=$(cd "${C13:?}" && "$rs" amend --from "$S13O" --head "$S13H" --accepted "correctness:I1: fixed in $(printf '%s' "$S13H" | cut -c1-7)" 2>&1); rc=$?
rc_is "S13 a fresh clone's clone-time tip is seen: the amend is refused" "$rc" 2
has "S13 ...as purged history" "once held and no longer contains" "$out"
fx_stamp "$S13H"
out=$(cd "${C13:?}" && "$rs" check --head "$S13H" --base origin/main --tier L 2>&1); rc=$?
rc_is "S13 a re-review of the merged head still does not check clean" "$rc" 1
has "S13 ...naming purged history" "purged history" "$out"

# S14 (LOOP156 round 1, spec N1): `amend --rebased` refuses too. S and G are
# empty commits, so the replayed tree matches and only the purged rule can see
# that the head sits on the stale main
fx s14; fx_stamp "$FOLD"
git -C "${W:?}" checkout -q main
git -C "${W:?}" commit -q --allow-empty -m "private S"; PS=$(git -C "${W:?}" rev-parse HEAD)
git -C "${W:?}" commit -q --allow-empty -m G; PG=$(git -C "${W:?}" rev-parse HEAD)
git -C "${W:?}" push -q origin main; git -C "${W:?}" fetch -q origin
git -C "${X:?}" checkout -q main; git -C "${X:?}" fetch -q origin; git -C "${X:?}" reset -q --hard "$FM"
git -C "${X:?}" commit -q --allow-empty -m "G rewritten"
git -C "${X:?}" push -q --force origin main; git -C "${W:?}" fetch -q origin
git -C "${W:?}" checkout -q -B s14 main; git -C "${W:?}" cherry-pick "$FOLD" >/dev/null
S14H=$(git -C "${W:?}" rev-parse HEAD)
out=$(cd "${W:?}" && "$rs" amend --rebased --from "$FOLD" --head "$S14H" 2>&1); rc=$?
rc_is "S14 amend --rebased onto a stale main is refused" "$rc" 2
has "S14 ...as purged history" "once held and no longer contains" "$out"

# S15 (LOOP156 round 1, correctness I2/N5): an error fails closed. A stamp
# without dtip still checks clean (backward compatible); a reflog line that is
# not a commit id, or a recorded tip whose history git cannot walk, refuses
fx s15; fx_stamp "$FOLD"
sp15="${W:?}/.claude/.pr-checks/review-$FOLD.json"
grep -q '^  "dtip": "[0-9a-f]\{40\}' "$sp15" && report "S15 write records dtip" 0 || report "S15 write recorded no dtip" 1
sed '/^  "dtip": /d' "$sp15" > "$tmp/s15.json" && cp "$tmp/s15.json" "$sp15"
out=$(cd "${W:?}" && "$rs" check --head "$FOLD" --base origin/main --tier L 2>&1); rc=$?
rc_is "S15 a stamp without dtip still checks clean" "$rc" 0
t15=$(git -C "${W:?}" rev-parse "$FM^{tree}")
c15=$(printf 'tree %s\nparent 1111111111111111111111111111111111111111\nauthor a <a@b> 1 +0000\ncommitter a <a@b> 1 +0000\n\nx\n' "$t15" | git -C "${W:?}" hash-object -t commit -w --stdin)
awk -v c="$c15" '{print} /^  "fork": /{print "  \"dtip\": \"" c "\","}' "$sp15" > "$tmp/s15b.json" && cp "$tmp/s15b.json" "$sp15"
out=$(cd "${W:?}" && "$rs" check --head "$FOLD" --base origin/main --tier L 2>&1); rc=$?
rc_is "S15 a rev-list error while computing the purged set refuses" "$rc" 1
has "S15 ...saying it cannot be ruled out" "cannot be ruled out" "$out"
# round 2 (security N4): a forged dtip with a glob and a non-sha token refuses
# instead of being dropped; the `*` must not expand over the cwd's file names
sed '/^  "dtip": /d' "$sp15" > "$tmp/s15.json" && cp "$tmp/s15.json" "$sp15"
awk -v c="$FM" '{print} /^  "fork": /{print "  \"dtip\": \"* " c " zz\","}' "$sp15" > "$tmp/s15c.json" && cp "$tmp/s15c.json" "$sp15"
out=$(cd "${W:?}" && "$rs" check --head "$FOLD" --base origin/main --tier L 2>&1); rc=$?
rc_is "S15 a dtip token that is not a commit id refuses" "$rc" 1
has "S15 ...saying so" "dtip holds a token that is not a commit id" "$out"
sed '/^  "dtip": /d' "$sp15" > "$tmp/s15.json" && cp "$tmp/s15.json" "$sp15"
printf 'not-a-sha x\n' >> "${W:?}/.git/logs/refs/remotes/origin/main"
out=$(cd "${W:?}" && "$rs" check --head "$FOLD" --base origin/main --tier L 2>&1); rc=$?
rc_is "S15 a reflog line that is not a commit id refuses" "$rc" 1
has "S15 ...saying it cannot be ruled out" "cannot be ruled out" "$out"

# S16 (LOOP156 round 1, security I1): a default `git gc` expires reflog entries
# unreachable from the tip after 30 days. With every entry 40 days old the
# reflog holds no evidence after gc; the stamp's recorded dtip still refuses
fx s16
old16="$(( $(date +%s) - 40 * 86400 )) +0000"
git -C "${W:?}" checkout -q main
mkdir -p "${W:?}/docs"; printf 'private\n' > "${W:?}/docs/private.md"; git -C "${W:?}" add docs
GIT_COMMITTER_DATE="$old16" git -C "${W:?}" commit -q -m "private S"; PS=$(git -C "${W:?}" rev-parse HEAD)
GIT_COMMITTER_DATE="$old16" git -C "${W:?}" push -q origin main
fx_stamp "$FOLD"
git -C "${X:?}" checkout -q main; git -C "${X:?}" fetch -q origin; git -C "${X:?}" reset -q --hard "$FM"
git -C "${X:?}" commit -q --allow-empty -m "rewritten"
git -C "${X:?}" push -q --force origin main
GIT_COMMITTER_DATE="$old16" git -C "${W:?}" fetch -q origin
git -C "${W:?}" gc -q >/dev/null 2>&1
grep -q "$PS" "${W:?}/.git/logs/refs/remotes/origin/main" && report "S16 fixture: gc kept the purged tip in the reflog" 1 || report "S16 fixture: gc expired the purged tip from the reflog" 0
git -C "${W:?}" checkout -q feat; git -C "${W:?}" merge -q --no-edit main >/dev/null 2>&1
S16H=$(git -C "${W:?}" rev-parse HEAD)
out=$(cd "${W:?}" && "$rs" check --head "$S16H" --base origin/main --tier L 2>&1); rc=$?
rc_is "S16 after gc the recorded dtip still refuses the stale merge (doc-only grace)" "$rc" 1
has "S16 ...as purged history" "purged history" "$out"
sp16="${W:?}/.claude/.pr-checks/review-$FOLD.json"
sed '/^  "dtip": /d' "$sp16" > "$tmp/s16.json" && cp "$tmp/s16.json" "$sp16"
out=$(cd "${W:?}" && "$rs" check --head "$S16H" --base origin/main --tier L 2>&1); rc=$?
rc_is "S16 documented limit: a stamp without dtip has no evidence once gc expired it" "$rc" 0

# S17 (LOOP156 round 2, security I1, documented limit): dtip covers only what
# the default branch held at write time. S lands AFTER the stamp and is purged
# later; once gc expires the 40-day-old entries the reflog has no evidence and
# the stale merge checks clean. Asserted so a change to this limit is seen.
fx s17; fx_stamp "$FOLD"
old17="$(( $(date +%s) - 40 * 86400 )) +0000"
git -C "${W:?}" checkout -q main
mkdir -p "${W:?}/docs"; printf 'private\n' > "${W:?}/docs/private.md"; git -C "${W:?}" add docs
GIT_COMMITTER_DATE="$old17" git -C "${W:?}" commit -q -m "private S"; PS=$(git -C "${W:?}" rev-parse HEAD)
GIT_COMMITTER_DATE="$old17" git -C "${W:?}" push -q origin main
git -C "${X:?}" checkout -q main; git -C "${X:?}" fetch -q origin; git -C "${X:?}" reset -q --hard "$FM"
git -C "${X:?}" commit -q --allow-empty -m "rewritten"
git -C "${X:?}" push -q --force origin main
GIT_COMMITTER_DATE="$old17" git -C "${W:?}" fetch -q origin
git -C "${W:?}" gc -q >/dev/null 2>&1
grep -q "$PS" "${W:?}/.git/logs/refs/remotes/origin/main" && report "S17 fixture: gc kept the purged tip in the reflog" 1 || report "S17 fixture: gc expired the purged tip from the reflog" 0
grep -q "\"dtip\": \"$FM\"" "${W:?}/.claude/.pr-checks/review-$FOLD.json" && report "S17 fixture: dtip predates S" 0 || report "S17 fixture: dtip is not the pre-S tip" 1
git -C "${W:?}" checkout -q feat; git -C "${W:?}" merge -q --no-edit main >/dev/null 2>&1
S17H=$(git -C "${W:?}" rev-parse HEAD)
git -C "${W:?}" diff --name-only origin/main...HEAD | grep -q private.md && report "S17 fixture: the PR diff re-adds the purged doc" 0 || report "S17 fixture: purged doc not in the PR diff" 1
out=$(cd "${W:?}" && "$rs" check --head "$S17H" --base origin/main --tier L 2>&1); rc=$?
rc_is "S17 documented limit: a commit that landed after the stamp is reflog-only, gone after gc" "$rc" 0

# S5 (correctness N5): a trailing value flag dies instead of looping
# bounded without coreutils `timeout` (macOS has none): background + poll
(cd "$W" && exec "$rs" show --head) > "$tmp/s5.out" 2>&1 &
s5p=$!; n=0
while kill -0 "$s5p" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.2; n=$((n + 1)); done
if kill -0 "$s5p" 2>/dev/null; then kill "$s5p" 2>/dev/null; wait "$s5p" 2>/dev/null; rc=124; else wait "$s5p"; rc=$?; fi
rc_is "S5 a trailing --head without a value exits 2 (no hang)" "$rc" 2

if [ "$fail" -eq 0 ]; then echo "check-review-stamp-rewrite: ok"; exit 0; fi
echo "check-review-stamp-rewrite: $fail check(s) FAILED" >&2
exit 1
