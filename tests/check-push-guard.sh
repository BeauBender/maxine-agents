#!/bin/bash
# tests/check-push-guard.sh -- selftest for the two halves of the
# client-side stand-in for a branch ruleset (FSD audit, decision D1: rulesets
# are a paid GitHub feature on a private repo under a personal Free plan):
#
#   plugins/maxine-agents/hooks/guard-push-protected.sh  (PreToolUse Bash -- the
#     agent side): BLOCKS (exit 2) a force / delete / mirror push to a
#     protected branch in every spelling the shell offers (-f, --force,
#     --force-with-lease[=..], +refspec, HEAD:main, x:refs/heads/main,
#     --delete / -d / :main, --mirror, --all with force, a force with no
#     refspec while the cwd is on the protected branch, `cd x &&`, `-C`, a
#     later segment after &&/;), plus a REST delete / force-update of
#     refs/heads/<protected> via `gh api`; and PASSES (exit 0) everything
#     else: a fast-forward push to main, any push to a lane branch (force
#     included -- merge-queue's own --force-with-lease idiom), claim-ref
#     pushes and deletes, an unexpanded `$branch` refspec, a branch whose
#     name merely starts with a protected one, a foreign-repo cd target,
#     and every command with no maxine-agents.json (the on-switch).
#   plugins/maxine-agents/scripts/pre-push-guard.sh  (a git pre-push hook body --
#     the human side), driven through REAL pushes to a bare origin with
#     core.hooksPath: a fast-forward and a branch creation pass; a
#     non-fast-forward and a deletion of a protected branch are refused
#     (git exits nonzero, origin untouched); a lane branch is never
#     touched; the list comes from .claude/maxine-agents.json (jq and the
#     no-jq extractor alike), the env override, or the `main` default.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only. No network, no gh needed.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hook="$plugin_root/hooks/guard-push-protected.sh"
ppg="$plugin_root/scripts/pre-push-guard.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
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
# shellcheck source=/dev/null
. "$script_dir/lib/no-gh-path.sh"
PATH="$MAXINE_AGENTS_PATH_SANS_GH"   # gh absent throughout: neither half needs it

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-push-guard-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}

[ -x "$hook" ] && report "guard-push-protected.sh is executable" 0 || report "guard-push-protected.sh is executable" 1
[ -x "$ppg" ] && report "pre-push-guard.sh is executable" 0 || report "pre-push-guard.sh is executable" 1

# =============================================================================
# Fixture: a repo with dev-loop on, on a lane branch; a bare repo without
# maxine-agents.json (the on-switch); a foreign repo for jurisdiction.
# =============================================================================
work="$tmp/work"
mkdir -p "$work/.claude"
git init -q "$work"
printf '{"enabled":true,"guards":{"protectedBranches":["main","release"]}}' > "$work/.claude/maxine-agents.json"
printf 'a\n' > "$work/a"
git -C "$work" add -A && git -C "$work" commit -q -m init
git -C "$work" checkout -q -b lane

bare="$tmp/bare"
git init -q "$bare"
printf 'a\n' > "$bare/a"
git -C "$bare" add -A && git -C "$bare" commit -q -m init

foreign="$tmp/foreign"
git init -q "$foreign"
printf 'a\n' > "$foreign/a"
git -C "$foreign" add -A && git -C "$foreign" commit -q -m init

bash_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"; }
run_hook() { # run_hook <command> <cwd> [env...]
    local c="$1" d="$2"; shift 2
    bash_payload "$c" "$d" | (cd "$d" && env "$@" "$hook") 2>&1
}
blocks() { # blocks <label> <command> [cwd] -> expects exit 2 + BLOCKED
    local label="$1" c="$2" d="${3:-$work}" out rc
    out=$(run_hook "$c" "$d"); rc=$?
    if [ "$rc" -eq 2 ]; then
        case "$out" in
            *"[guard-push-protected] BLOCKED"*) report "blocks: $label" 0 ;;
            *) report "blocks: $label (rc 2 but no BLOCKED line: $out)" 1 ;;
        esac
    else
        report "blocks: $label (expected rc 2, got $rc: $out)" 1
    fi
}
passes() { # passes <label> <command> [cwd] -> expects exit 0, silent
    local label="$1" c="$2" d="${3:-$work}" out rc
    out=$(run_hook "$c" "$d"); rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then report "passes: $label" 0
    else report "passes: $label (expected rc 0 silent, got rc $rc: $out)" 1; fi
}

# --- the hook: on-switch + non-push commands --------------------------------
passes "on-switch: no maxine-agents.json -> silent even for a force push to main" 'git push --force origin main' "$bare"
passes "a non-push git command is ignored" 'git status && git log --oneline -3'
passes "a gh command that is not api is ignored" 'gh pr view 12 --json state'

# --- the hook: blocked shapes -------------------------------------------------
blocks "--force origin main" 'git push --force origin main'
blocks "-f origin HEAD:main" 'git push -f origin HEAD:main'
blocks "+lane:main (per-refspec force)" 'git push origin +lane:main'
blocks "--force-with-lease lane:refs/heads/main" 'git push --force-with-lease origin lane:refs/heads/main'
blocks "--force-with-lease=main:<sha> main" 'git push origin main --force-with-lease=main:0123abcd'
blocks "--force-if-includes main" 'git push --force-if-includes --force-with-lease origin main'
blocks "--delete main" 'git push origin --delete main'
blocks "-d main" 'git push -d origin main'
blocks ":main (empty source deletes)" 'git push origin :main'
blocks ":refs/heads/release (second protected name)" 'git push origin :refs/heads/release'
blocks "--mirror" 'git push --mirror origin'
blocks "--all with a force flag" 'git push --all --force origin'
blocks "-C <dir> push --force main" "git -C $work push --force origin main"
blocks "after cd && (same repo)" "cd $work && git push --force origin main"
blocks "a later segment after &&" 'git fetch origin && git push -f origin main'
blocks "a later segment after ;" 'echo done; git push origin +HEAD:main'
blocks "inside \$( )" 'out=$(git push --force origin main 2>&1)'
blocks "short-flag cluster -fu" 'git push -fu origin main'
blocks "gh api DELETE refs/heads/main" 'gh api -X DELETE repos/o/r/git/refs/heads/main'
blocks "gh api --method PATCH force=true" 'gh api --method PATCH repos/o/r/git/refs/heads/main -f sha=abc -F force=true'
blocks "gh api -X PATCH --field force=true" 'gh api -X PATCH repos/o/r/git/refs/heads/release --field force=true --field sha=abc'

# no refspec: the current branch decides
git -C "$work" checkout -q main
blocks "force with no refspec while ON main" 'git push -f'
blocks "--force origin with no refspec while ON main" 'git push --force origin'
passes "plain push with no refspec while ON main (fast-forward)" 'git push'
git -C "$work" checkout -q lane
passes "force with no refspec while on a lane branch" 'git push -f'
passes "force with no refspec, -C into a lane checkout" "git -C $work push --force"

# --- the hook: allowed shapes -------------------------------------------------
passes "fast-forward push to main" 'git push origin main'
passes "fast-forward HEAD:main" 'git push origin HEAD:main'
passes "-u origin lane" 'git push -u origin lane'
passes "--force-with-lease to a lane branch (merge-queue's idiom)" 'git push --force-with-lease origin HEAD:refs/heads/lane'
passes "--force origin lane" 'git push --force origin lane'
passes "an unexpanded \$branch refspec" 'git push --force-with-lease origin HEAD:refs/heads/$branch'
passes "claim ref push" 'git push origin abc123:refs/heads/claim/FIX1'
passes "claim ref delete" 'git push origin :refs/heads/claim/FIX1'
passes "claim ref force (claim-card's steal)" 'git push --force origin abc123:refs/heads/claim/FIX1'
passes "plugin ref create under refs/maxine-agents/" 'git push origin abc123:refs/maxine-agents/claim/FIX1'
passes "leased delete of a plugin claim ref" 'git push --force-with-lease=refs/maxine-agents/claim/X:abc123 origin :refs/maxine-agents/claim/X'
passes "leased move of a plugin claim ref" 'git push --force-with-lease=refs/maxine-agents/claim/X:abc123 origin def456:refs/maxine-agents/claim/X'
passes "gh api DELETE of a plugin claim ref" 'gh api -X DELETE repos/o/r/git/refs/maxine-agents/claim/X'
blocks "still refused beside the plugin refs: --force origin main" 'git push --force origin main'
passes "--delete of a lane branch (merge-queue's cleanup)" 'git push origin --delete lane'
passes "a branch whose name merely starts with main" 'git push origin mainline --force'
passes "a branch whose name merely ends with main" 'git push --force origin feature/main'
passes "tags" 'git push --force origin v1.2.3'
passes "gh api PATCH without force" 'gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=abc'
passes "gh api GET on the ref" 'gh api repos/o/r/git/refs/heads/main'
passes "gh api DELETE of a claim ref" 'gh api -X DELETE repos/o/r/git/refs/heads/claim/FIX1'
passes "--all without force" 'git push --all origin'
passes "push option value that looks like a flag target" 'git push -o ci.skip origin lane'

# --- the hook: jurisdiction + knob --------------------------------------------
passes "a foreign repo cd target is out of jurisdiction" "cd $foreign && git push --force origin main"
out=$(run_hook 'git push --force origin main' "$work" MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["trunk"]'); rc=$?
[ "$rc" -eq 0 ] && report "guards.protectedBranches override: main unprotected when the list says trunk" 0 \
    || report "guards.protectedBranches override: main unprotected when the list says trunk (rc $rc: $out)" 1
out=$(run_hook 'git push --force origin trunk' "$work" MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["trunk"]'); rc=$?
[ "$rc" -eq 2 ] && report "guards.protectedBranches override: trunk protected" 0 \
    || report "guards.protectedBranches override: trunk protected (rc $rc)" 1
out=$(run_hook 'git push --force origin main' "$work" MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='[]'); rc=$?
[ "$rc" -eq 0 ] && report "an empty protected list degrades to no-op" 0 || report "an empty protected list degrades to no-op (rc $rc)" 1

# --- the hook: the block message + telemetry ----------------------------------
tlog="$tmp/loop-telemetry.jsonl"
out=$(run_hook 'git push --force origin main' "$work" LOOP_TELEMETRY_LOG="$tlog"); rc=$?
check_contains "block message names the branch and the remote" "force-pushing protected branch 'main' on 'origin'" "$out"
check_contains "block message names the knob" "guards.protectedBranches" "$out"
check_contains "block message points at the rulesets record" ".github/rulesets/README.md" "$out"
check_contains "block message says what to do instead" "open a PR" "$out"
if [ -f "$tlog" ] && grep -q '"event":"push_guard"' "$tlog" 2>/dev/null && grep -q '"decision":"block"' "$tlog" 2>/dev/null; then
    report "a block emits a loop-telemetry push_guard decision=block row" 0
else
    report "a block emits a loop-telemetry push_guard decision=block row (log: $(cat "$tlog" 2>/dev/null))" 1
fi

# =============================================================================
# The git pre-push hook body, through REAL pushes to a bare origin.
# =============================================================================
origin="$tmp/origin.git"
git init -q --bare "$origin"
hooks_dir="$tmp/githooks"
mkdir -p "$hooks_dir"
printf '#!/bin/bash\nexec /bin/bash "%s" "$@"\n' "$ppg" > "$hooks_dir/pre-push"
chmod +x "$hooks_dir/pre-push"

clone="$tmp/clone"
git init -q "$clone"
git -C "$clone" remote add origin "$origin"
git -C "$clone" config core.hooksPath "$hooks_dir"
mkdir -p "$clone/.claude"
printf '{"enabled":true,"guards":{"protectedBranches":["main","release"]}}' > "$clone/.claude/maxine-agents.json"
printf 'one\n' > "$clone/f"
git -C "$clone" add -A && git -C "$clone" commit -q -m one

push() { # push <args...> -> rc; stderr captured in $push_err
    push_err=$(git -C "$clone" push "$@" 2>&1 >/dev/null); return $?
}
origin_tip() { git -C "$origin" rev-parse --verify -q "refs/heads/$1" 2>/dev/null || echo "absent"; }

push origin main; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: creating main on the remote passes" 0 || report "pre-push: creating main passes (rc $rc: $push_err)" 1
printf 'two\n' >> "$clone/f"; git -C "$clone" commit -q -am two
push origin main; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: a fast-forward push to main passes" 0 || report "pre-push: fast-forward passes (rc $rc: $push_err)" 1
tip_before=$(origin_tip main)

git -C "$clone" commit -q --amend -m two-rewritten
push --force origin main; rc=$?
[ "$rc" -ne 0 ] && report "pre-push: a forced non-fast-forward push to main is refused (git exits nonzero)" 0 \
    || report "pre-push: a forced non-fast-forward push to main must be refused" 1
check_contains "pre-push: the refusal names the reason" "non-fast-forward push to protected branch 'main'" "$push_err"
[ "$(origin_tip main)" = "$tip_before" ] && report "pre-push: origin/main is untouched after the refusal" 0 || report "pre-push: origin/main must be untouched" 1

push origin :main; rc=$?
[ "$rc" -ne 0 ] && report "pre-push: deleting main on the remote is refused" 0 || report "pre-push: deleting main must be refused" 1
check_contains "pre-push: the deletion refusal names the branch" "deleting protected branch 'main'" "$push_err"
[ "$(origin_tip main)" = "$tip_before" ] && report "pre-push: origin/main still exists after the refused delete" 0 || report "pre-push: origin/main must still exist" 1

push --force origin main:release; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: creating a second protected branch (no remote tip yet) passes" 0 || report "pre-push: creating release passes (rc $rc: $push_err)" 1

git -C "$clone" checkout -q -b lane
printf 'three\n' >> "$clone/f"; git -C "$clone" commit -q -am three
push origin lane; rc=$?
git -C "$clone" commit -q --amend -m three-rewritten
push --force origin lane; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: a forced push to a lane branch passes (not protected)" 0 || report "pre-push: lane force passes (rc $rc: $push_err)" 1
push origin --delete lane; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: deleting a lane branch passes" 0 || report "pre-push: lane delete passes (rc $rc: $push_err)" 1

# a mixed push: the lane update is fine but the whole push aborts on main
git -C "$clone" checkout -q main
push --force origin main lane; rc=$?
[ "$rc" -ne 0 ] && report "pre-push: a multi-ref push containing a protected rewrite is refused as a whole" 0 \
    || report "pre-push: a multi-ref push with a protected rewrite must be refused" 1

# the list: env override, no-jq extractor, default
MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES='["release"]' push --force origin main; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: the env override (list without main) lets the main rewrite through" 0 \
    || report "pre-push: env override should unprotect main (rc $rc: $push_err)" 1
tip_before=$(origin_tip main)
git -C "$clone" commit -q --amend -m two-rewritten-again
nojq="$tmp/nojq-bin"
mkdir -p "$nojq"
for b in git bash sh sed tr grep cat head tail; do
    p=$(command -v "$b" 2>/dev/null) && ln -sf "$p" "$nojq/$b"
done
push_err=$(PATH="$nojq" git -C "$clone" push --force origin main 2>&1 >/dev/null); rc=$?
[ "$rc" -ne 0 ] && report "pre-push: with jq absent the one-line extractor still finds the list (refused)" 0 \
    || report "pre-push: no-jq path must still refuse (rc $rc: $push_err)" 1
[ "$(origin_tip main)" = "$tip_before" ] && report "pre-push: origin/main untouched by the no-jq refusal" 0 || report "pre-push: origin/main must be untouched (no-jq)" 1
rm -f "$clone/.claude/maxine-agents.json"
push --force origin main; rc=$?
[ "$rc" -ne 0 ] && report "pre-push: with no maxine-agents.json the default list is main (still refused)" 0 \
    || report "pre-push: default list must protect main (rc $rc: $push_err)" 1
printf '{"enabled":true,"guards":{"protectedBranches":["trunk"]}}' > "$clone/.claude/maxine-agents.json"
push --force origin main; rc=$?
[ "$rc" -eq 0 ] && report "pre-push: a maxine-agents.json list without main lets the rewrite through" 0 \
    || report "pre-push: list without main should pass (rc $rc: $push_err)" 1

# a stale clone: the remote tip is unknown locally -> refused with the fetch hint
clone2="$tmp/clone2"
git init -q "$clone2"
git -C "$clone2" remote add origin "$origin"
git -C "$clone2" config core.hooksPath "$hooks_dir"
git -C "$clone2" fetch -q origin main
git -C "$clone2" checkout -q -b main FETCH_HEAD
printf 'four\n' >> "$clone/f"; git -C "$clone" commit -q -am four
printf '{"enabled":true,"guards":{"protectedBranches":["main"]}}' > "$clone/.claude/maxine-agents.json"
push origin main >/dev/null 2>&1   # origin/main moves on without clone2 knowing
printf 'stale\n' >> "$clone2/f"; git -C "$clone2" commit -q -am stale
mkdir -p "$clone2/.claude"; printf '{"enabled":true}' > "$clone2/.claude/maxine-agents.json"
err2=$(git -C "$clone2" push --force origin main 2>&1 >/dev/null); rc=$?
[ "$rc" -ne 0 ] && report "pre-push: a stale clone's forced push is refused (remote tip unknown locally)" 0 \
    || report "pre-push: stale clone force must be refused (rc $rc: $err2)" 1
check_contains "pre-push: the stale refusal says to fetch first" "fetch first" "$err2"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-push-guard: ok (all checks passed)"
    exit 0
fi
echo "check-push-guard: $fail check(s) failed" >&2
exit 1
