#!/bin/bash
# tests/check-tierc-gitignore-coverage.sh -- LOOP25 / Issue #45 comment:
# "a selftest asserting every hook-written tier-c path falls inside an
# ensured pattern". Static consistency guard between what tier-c writers
# actually WRITE under .claude/. and the PATTERN set
# plugins/maxine-agents/scripts/init-generate.sh ensures in a consumer's
# .gitignore (.claude/.*.log, .claude/.*.jsonl, .claude/.*.tsv, plus the
# literal .claude/.pull-mode / .claude/.expected-branch /
# .claude/.iteration-blocked / .claude/worktrees/ / .claude/.pr-checks/ /
# .claude/signing.local entries) -- the exact class of gap the LOOP25
# incident exposed (a new tier-c path landing without a matching gitignore
# entry dirties every consumer's tree on its very first run). Two writer
# classes, two mining passes below: plugins/*/hooks/*.sh scripts (pass 1),
# and plugins/maxine-agents/commands/*.md docs that instruct the SESSION to
# write a sentinel directly, no hook script ever touching the path (pass
# 2, LOOP68 -- the first live swarm run hit exactly this gap: .claude/.
# expected-branch fell through both this repo's own .gitignore and this
# check, because the doc-written class had no miner at all).
#
# Drift-safe by construction: the "ensured pattern set" this check verifies
# against is NOT hand-copied from init-generate.sh's source -- it runs the
# REAL init-generate.sh against a scratch fixture (same shape as
# check-init-generate.sh's T1) and reads the .gitignore it actually wrote.
# If a future PR changes the PATTERNS list, this check follows automatically.
#
# Mining a "write" (not a read) two-pass, mirroring check-manifest-
# complete.sh's capture-var-then-usage idiom: comment lines stripped first
# (LOOP28's lesson -- prose mentioning a path is not a call site), then (1)
# capture every `var="...claude/.something"` assignment's varname+suffix,
# (2) keep only the ones where that SAME var is later used as a `>`/`>>`
# redirect target in the same file. Scope note: this only catches the
# assign-then-redirect-elsewhere idiom -- the one every current hook writer
# uses (cleanup-agent-worktrees.sh, cleanup-merged-branches.sh,
# sync-shared-memory.sh, prune-stale-deriveddata.sh, stamp-tests-green.sh).
# A hook that inlined a literal `.claude/.foo` path directly on the
# redirect line without ever assigning it to a variable would NOT be
# mined by pass 1 -- no current writer does this. A path a hook only READS
# (e.g. guard-commit-branch.sh's .claude/.expected-branch sentinel,
# require-worktree.sh's .claude/.iteration-blocked) is deliberately out of
# pass 1's scope: the issue comment scopes THAT pass to "grep hooks/ for
# .claude/. writes", not every sentinel a hook merely checks for
# existence. LOOP68: those two paths are not merely read, though -- they
# ARE written, just by command docs instructing the session itself
# (swarm-pull.md/orchestrate.md/parallel-lanes.md `echo`/`printf` the
# branch-guard sentinel; orchestrate.md/reflect.md tell the owner to drop
# the escape-hatch one), with no hooks/*.sh script in the loop at all. The
# first live swarm run proved that gap live: .claude/.expected-branch
# dirtied consumer-zero's tree on the very first run, unguarded by either
# pass. Doc-written sentinels are covered NOW by the second mining pass
# below, which mines plugins/maxine-agents/commands/*.md for write-context
# .claude/ paths and runs them through the same `_tcg_covered` check --
# they are no longer excluded, just mined by a different pass suited to
# their different writer shape (a markdown doc, not a shell script with
# assignable variables).
#
# No fixture lib needed for the mining halves (both validate the real
# plugins/ tree directly, same shape as check-manifest-complete.sh /
# check-command-refs.sh); the coverage half spins one scratch git repo to
# run the real generator.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
generate="$repo_root/plugins/maxine-agents/scripts/init-generate.sh"

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

[ -x "$generate" ] || { bad "FATAL — $generate missing or not executable"; echo "check-tierc-gitignore-coverage: $fails FAILED"; exit 1; }

scratch=$(mktemp -d -t check-tierc-gitignore-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT

# --- Build the REAL ensured .gitignore via a scratch fixture. --------------
r="$scratch/repo"
mkdir -p "$r"
git init -q "$r"
git -C "$r" config user.email t@e.com
git -C "$r" config user.name t
: > "$r/.keep"
git -C "$r" add .keep
git -C "$r" commit -qm init
answers="$scratch/a.answers"
printf '%s\n' "CARD_PREFIX=TASK" "KANBAN_SOURCE=files" "GATE_TEST=scripts/test.sh" "SWIFT_DETECTED=false" > "$answers"
MAXINE_AGENTS_REPOS_LIST="$scratch/repos.list" MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$scratch/installed_plugins.json" \
    "$generate" "$answers" --repo-root "$r" >/dev/null 2>&1
if [ -f "$r/.gitignore" ]; then
    ok "init-generate.sh produced a .gitignore against the scratch fixture"
else
    bad "init-generate.sh did not produce a .gitignore -- cannot verify coverage"
    echo "check-tierc-gitignore-coverage: $fails FAILED"
    exit 1
fi
gitignore_lines=$(cat "$r/.gitignore")

# _tcg_covered <relpath> -- rc 0 iff some ensured .gitignore line covers
# relpath: a directory-shaped entry (trailing /) covers relpath as a
# prefix; anything else (literal or a .claude/.*.<ext> PATTERN) is matched
# as a shell glob via `case`, which is what the .*  patterns actually are.
_tcg_covered() {
    local relpath="$1" pat
    while IFS= read -r pat; do
        [ -z "$pat" ] && continue
        case "$pat" in
            */)
                case "$relpath" in
                    "$pat"*) return 0 ;;
                esac
                ;;
            *)
                # shellcheck disable=SC2254 # $pat is a gitignore glob; this arm matches it as one
                case "$relpath" in
                    $pat) return 0 ;;
                esac
                ;;
        esac
    done <<EOF
$gitignore_lines
EOF
    return 1
}

# --- Mine every hook-written .claude/. path from the real source tree. -----
mined_count=0
hook_files=$(find "$repo_root/plugins" -type f -path '*/hooks/*.sh' 2>/dev/null | LC_ALL=C sort)
for hf in $hook_files; do
    stripped=$(grep -vE '^[[:space:]]*#' "$hf")
    assigns=$(printf '%s\n' "$stripped" | grep -E '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*\.claude/\.[A-Za-z0-9_.*/-]+')
    [ -z "$assigns" ] && continue
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        varname=$(printf '%s' "$line" | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=.*/\1/')
        relpath=$(printf '%s' "$line" | grep -oE '\.claude/\.[A-Za-z0-9_.*/-]+' | head -1)
        [ -n "$varname" ] && [ -n "$relpath" ] || continue
        if printf '%s\n' "$stripped" | grep -qE '>>?[[:space:]]*"?\$\{?'"$varname"'\}?"?'; then
            mined_count=$((mined_count + 1))
            if _tcg_covered "$relpath"; then
                ok "$(basename "$hf"): writes $relpath, covered by an ensured .gitignore pattern"
            else
                bad "$(basename "$hf"): writes $relpath, NOT covered by any ensured .gitignore pattern"
            fi
        fi
    done <<EOF
$assigns
EOF
done

# A silently-broken miner (regex stops matching after a refactor) must not
# read as "0 uncovered paths -- pass". Every hook writer identified during
# LOOP25's own audit used the assign-then-redirect idiom this miner
# targets; five is a safe floor below the six known current write sites
# (cleanup-agent-worktrees.sh x2, cleanup-merged-branches.sh,
# sync-shared-memory.sh, prune-stale-deriveddata.sh, stamp-tests-green.sh).
if [ "$mined_count" -ge 5 ]; then
    ok "miner found $mined_count hook-written .claude/. path(s) (not vacuously zero)"
else
    bad "miner found only $mined_count hook-written .claude/. path(s) -- expected >= 5; the miner itself may be broken"
fi

# --- Pass 3 (LOOP136): `mkdir` writers. A directory created under .claude/.
# (the post-merge lock) is a tier-c write too; pass 1 only sees `>` redirect
# targets. Same assign-then-use idiom, with `mkdir [-p] "$var"` as the use,
# over hooks/, lib/ and scripts/ of every plugin.
mined3=0
mk_files=$(find "$repo_root/plugins" -type f \( -path '*/hooks/*.sh' -o -path '*/lib/*.sh' -o -path '*/scripts/*.sh' \) 2>/dev/null | LC_ALL=C sort)
for mf in $mk_files; do
    stripped=$(grep -vE '^[[:space:]]*#' "$mf")
    assigns=$(printf '%s\n' "$stripped" | grep -E '^[[:space:]]*(local[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=.*\.claude/\.[A-Za-z0-9_.*/-]+')
    [ -z "$assigns" ] && continue
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        varname=$(printf '%s' "$line" | sed -E 's/^[[:space:]]*(local[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/')
        relpath=$(printf '%s' "$line" | grep -oE '\.claude/\.[A-Za-z0-9_.*/-]+' | head -1)
        [ -n "$varname" ] && [ -n "$relpath" ] || continue
        if printf '%s\n' "$stripped" | grep -qE 'mkdir([[:space:]]+-p)?[[:space:]]+"?\$\{?'"$varname"'\}?"?'; then
            mined3=$((mined3 + 1))
            # a mkdir target is a directory: it is covered by a dir-shaped entry
            if _tcg_covered "${relpath%/}/"; then
                ok "$(basename "$mf"): mkdir $relpath, covered by an ensured .gitignore pattern"
            else
                bad "$(basename "$mf"): mkdir $relpath, NOT covered by any ensured .gitignore pattern"
            fi
        fi
    done <<EOF
$assigns
EOF
done
if [ "$mined3" -ge 1 ]; then
    ok "mkdir miner found $mined3 writer(s) (not vacuously zero)"
else
    bad "mkdir miner found none -- expected >= 1 (the post-merge lock); the miner may be broken"
fi

# --- Mine every doc-written .claude/. path from commands/*.md and docs/orchestrate/*.md docs. -------
# LOOP68: a SECOND writer class pass 1 above cannot see -- command docs
# that instruct the session itself to write a sentinel, no hooks/*.sh
# script ever touching the path (.claude/.expected-branch, written per
# swarm-pull.md/orchestrate.md/parallel-lanes.md, is the live example that
# exposed the gap). Mines plugins/maxine-agents/commands/*.md and
# plugins/maxine-agents/docs/orchestrate/*.md for `.claude/...`
# tokens in a WRITE context: immediately preceded by a shell redirect
# (`>` or `>>`, optionally through a quote -- covers `echo ... > .claude/x`
# and `printf ... > "…/.claude/x"` alike) or led by a write-verb
# (touch/mkdir[-p]/cp/mv/tee) -- and ONLY inside a fenced ```...``` code
# block. Fenced-only matters: prose like "writes `on` as the first line of
# `<repo-root>/.claude/.pull-mode`" is not a call site, and the `>` closing
# the `<repo-root>` placeholder would otherwise false-positive as a
# redirect. Fence detection allows LEADING WHITESPACE before the backticks
# (`^[[:space:]]*```) -- most of these docs fence their commands inside a
# numbered list item, so an anchored `^```` would silently see nothing.
mined2_lines=0
mined2_orch=0
doc_files=$(find "$repo_root/plugins/maxine-agents/commands" "$repo_root/plugins/maxine-agents/docs/orchestrate" -maxdepth 1 -type f -name '*.md' 2>/dev/null | LC_ALL=C sort)
mined2_paths=""
for df in $doc_files; do
    fenced=$(awk '/^[[:space:]]*```/{f=!f;next} f{print}' "$df")
    [ -z "$fenced" ] && continue
    write_lines=$(printf '%s\n' "$fenced" | grep -E '(>>?[[:space:]]*"?[^[:space:]]*\.claude/|^[[:space:]]*(touch|mkdir([[:space:]]+-p)?|cp|mv|tee)[[:space:]].*\.claude/)')
    [ -z "$write_lines" ] && continue
    while IFS= read -r wl; do
        [ -z "$wl" ] && continue
        relpath=$(printf '%s\n' "$wl" | grep -oE '\.claude/[A-Za-z0-9_.*/-]+' | tail -1)
        [ -n "$relpath" ] || continue
        mined2_lines=$((mined2_lines + 1))
        case "$df" in (*/docs/orchestrate/*) mined2_orch=$((mined2_orch + 1)) ;; esac
        mined2_paths="$mined2_paths
$relpath"
    done <<EOF
$write_lines
EOF
done

# De-duplicated (card requirement): the same sentinel is commonly written
# from more than one command doc -- .expected-branch today, from all three
# of swarm-pull.md/orchestrate.md/parallel-lanes.md -- and the coverage
# assertion only needs to run once per distinct path.
mined2_unique=$(printf '%s\n' "$mined2_paths" | grep -v '^$' | LC_ALL=C sort -u)
if [ -n "$mined2_unique" ]; then
    while IFS= read -r relpath; do
        [ -z "$relpath" ] && continue
        if _tcg_covered "$relpath"; then
            ok "commands/*.md + docs/orchestrate/*.md: doc-instructed write to $relpath, covered by an ensured .gitignore pattern"
        else
            bad "commands/*.md + docs/orchestrate/*.md: doc-instructed write to $relpath, NOT covered by any ensured .gitignore pattern"
        fi
    done <<EOF
$mined2_unique
EOF
fi

# Same anti-vacuity guard as pass 1, sized to what's actually in the docs
# tree today: five known write-context call sites (three under commands/,
# two under docs/orchestrate/, including parallel-lanes.md's Phase-0
# branch-guard block), all currently writing
# .claude/.expected-branch. Floored on the RAW (pre-dedup) hit count, not
# the deduplicated path count -- a regression that silently stops matching
# even ONE of the known sites (a broken fence-scanner, a broken
# redirect regex) must read as a floor failure, not as "1 path found, same
# as before".
if [ "$mined2_lines" -ge 3 ]; then
    ok "second miner found $mined2_lines doc-written write-context .claude/. call site(s) (not vacuously zero)"
else
    bad "second miner found only $mined2_lines doc-written write-context .claude/. call site(s) -- the miner itself may be broken"
fi
# The docs/orchestrate directory is counted on its own: commands/ alone already meets the total floor
# above, so dropping that directory from the miner would otherwise stay green. Two known sites there:
# implementer-brief.md and parallel-lanes.md.
if [ "$mined2_orch" -ge 2 ]; then
    ok "second miner found $mined2_orch write-context call site(s) under docs/orchestrate/*.md (directory is mined)"
else
    bad "second miner found only $mined2_orch write-context call site(s) under docs/orchestrate/*.md -- expected >= 2 (implementer-brief.md, parallel-lanes.md); the directory may have been dropped from the miner"
fi

# ---------------------------------------------------------------------------
echo ""
# --- Single source of truth (LOOP67 integration): the pattern list lives in
# lib/gitignore-ensure.sh ONLY. init-generate.sh and adopt-apply.sh each
# ensured a private copy once, and adopt-apply's went stale by three entries
# the day LOOP68 extended init-generate's -- so any literal copy elsewhere
# is a regression, and the lib must define the list it promises.
lib_file="$repo_root/plugins/maxine-agents/lib/gitignore-ensure.sh"
if grep -q "^MAXINE_AGENTS_TIERC_GITIGNORE_PATTERNS=" "$lib_file" 2>/dev/null; then
    ok "lib/gitignore-ensure.sh defines the tier-c pattern list"
else
    bad "lib/gitignore-ensure.sh must define MAXINE_AGENTS_TIERC_GITIGNORE_PATTERNS"
fi
for copier in plugins/maxine-agents/scripts/init-generate.sh plugins/maxine-agents/scripts/adopt-apply.sh plugins/maxine-agents/scripts/devloop-doctor.sh; do
    if grep -q "'\.claude/\.pull-mode'" "$repo_root/$copier" 2>/dev/null; then
        bad "$copier carries a private copy of the tier-c pattern list -- call devloop_ensure_gitignore instead"
    else
        ok "$copier delegates to lib/gitignore-ensure.sh (no private pattern list)"
    fi
done

echo "check-tierc-gitignore-coverage: $total check(s), $fails failed"
[ "$fails" -eq 0 ] && exit 0
exit 1
