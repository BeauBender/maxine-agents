#!/bin/bash
# tests/check-default-branch.sh -- the kanban and claim plane use the repository's default branch, not a
# literal "main": a repo whose only branch is `master` (or `release/main`) can claim, list and file cards.
#
# Hermetic: scratch bare origin + clone, scratch HOME, files mode, no network and no gh. A `git` shim first
# on PATH logs every argv so the last assertion can prove no "origin main" fetch or origin/main ref is used.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution. No `set -e`: several steps are
# SUPPOSED to fail; `set -u` still catches unset-variable typos.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
claim="$plugin_root/scripts/claim-card.sh"
file_card="$plugin_root/scripts/file-card.sh"
kanban_sh="$plugin_root/scripts/kanban.sh"
touchset="$plugin_root/scripts/swarm-touchset.sh"
kanban_lib="$plugin_root/scripts/kanban-lib.sh"
# DEFAULT_BRANCH_SCRIPTS lets the mutant run point this check at a scratch copy of the scripts.
if [ -n "${DEFAULT_BRANCH_SCRIPTS:-}" ]; then
    claim="$DEFAULT_BRANCH_SCRIPTS/claim-card.sh"
    file_card="$DEFAULT_BRANCH_SCRIPTS/file-card.sh"
    kanban_lib="$DEFAULT_BRANCH_SCRIPTS/kanban-lib.sh"
    kanban_sh="$DEFAULT_BRANCH_SCRIPTS/kanban.sh"
    touchset="$DEFAULT_BRANCH_SCRIPTS/swarm-touchset.sh"
fi
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-default-branch-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() { # report <label> <rc>
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

real_git=$(command -v git)
shim_dir="$tmp/shim"; mkdir -p "$shim_dir"
git_log="$tmp/git-argv.log"; : > "$git_log"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$GIT_ARGV_LOG"' 'exec "$REAL_GIT" "$@"' > "$shim_dir/git"
chmod +x "$shim_dir/git"
GIT_ARGV_LOG="$git_log"; REAL_GIT="$real_git"; export GIT_ARGV_LOG REAL_GIT

# make_repo <name> <default-branch> -- bare origin whose only branch is <default-branch>, plus a clone with
# origin/HEAD pointing at it, one backlog card BL1 and one done card DN1, pushed.
make_repo() {
    local name="$1" br="$2" origin work
    origin="$tmp/$name-origin.git"; work="$tmp/$name-work"
    git init -q --bare -b "$br" "$origin"
    git init -q -b "$br" "$work"
    git -C "$work" config user.email test@example.com
    git -C "$work" config user.name "Devloop Test"
    git -C "$work" config commit.gpgsign false
    git -C "$work" remote add origin "$origin"
    mkdir -p "$work/kanban/backlog" "$work/kanban/staged" "$work/kanban/in-progress" "$work/kanban/review" "$work/kanban/done" "$work/.claude"
    printf '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"]}' > "$work/.claude/maxine-agents.json"
    printf '%s\n' '---' 'id: BL1' 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' '# BL1' '' '## Exact files to touch' '- `src/a.sh`' > "$work/kanban/backlog/BL1-x.md"
    mkdir -p "$work/src"; printf 'a\n' > "$work/src/a.sh"; printf 'o\n' > "$work/src/other.sh"
    printf '%s\n' '---' 'id: DN1' 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' '# DN1' > "$work/kanban/done/DN1-x.md"
    git -C "$work" add -A
    git -C "$work" commit -q -m init
    git -C "$work" push -q origin "$br"
    # BL2 exists only on origin: list_ready must read it from the default branch, not the working tree.
    printf '%s\n' '---' 'id: BL2' 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' '# BL2' > "$work/kanban/backlog/BL2-x.md"
    git -C "$work" add -A
    git -C "$work" commit -q -m "add BL2"
    git -C "$work" push -q origin "$br"
    git -C "$work" reset -q --hard HEAD~1
    git -C "$work" fetch -q origin
    git -C "$work" remote set-head origin "$br" >/dev/null
    printf '%s' "$work"
}

# --- master ------------------------------------------------------------------------------------------------
work=$(make_repo m master)
git -C "$work" show-ref --verify -q refs/remotes/origin/main && fail=$((fail + 1))
PATH="$shim_dir:$PATH"; export PATH

out=$(cd "$work" && "$claim" claim BL1 2>&1); rc=$?
[ "$rc" -eq 0 ] && git -C "$work" ls-remote origin refs/maxine-agents/claim/BL1 | grep -q 'refs/maxine-agents/claim/BL1'
report "1: claim BL1 on a master repo exits 0 and pushes claim/BL1 ($out)" $?

# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
ready=$(cd "$work" && . "$kanban_lib" && list_ready 2>/dev/null)
printf '%s\n' "$ready" | grep -q 'BL2'
report "2: list_ready lists the origin-only backlog card on a master repo" $?

# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
(cd "$work" && . "$kanban_lib" && dep_done DN1)
report "3: dep_done DN1 returns 0 on a master repo" $?
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
(cd "$work" && . "$kanban_lib" && dep_done NOPE1) >/dev/null 2>&1
[ $? -ne 0 ]
report "3n: dep_done on an id that is not in done/ returns non-zero" $?

gc="$tmp/card.md"
printf '%s\n' '---' 'epic: tooling' 'depends_on: []' 'gate: ""' 'requires: []' 'model: sonnet' 'kind: chore' '---' '' '# PLACEHOLDER -- t' 'body' > "$gc"
out=$(cd "$work" && FILE_CARD_MAX_RETRIES=5 "$file_card" --origin selftest --prefix FIX --file "$gc" --kebab t 2>&1); rc=$?
[ "$rc" -eq 0 ] && git -C "$work" ls-tree -r --name-only HEAD kanban | grep -q 'kanban/backlog/FIX1-t.md'
report "4a: file-card files a card from the checkout parked on master ($out)" $?
git -C "$work" checkout -q -b side
out=$(cd "$work" && "$file_card" --origin selftest --prefix FIX --file "$gc" --kebab u 2>&1); rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "not 'master'"
report "4b: file-card refuses when parked elsewhere and the message names master" $?
printf '%s' "$out" | grep -q 'remote set-head origin -a'
report "4c: the refusal names the remedy for a renamed default branch" $?
git -C "$work" checkout -q master

# --- the sites that read the default branch beyond claim/list/file ----------------------------------------
out=$(cd "$work" && "$kanban_sh" gate-clear BL1 2>&1); rc=$?
[ "$rc" -eq 0 ] && git -C "$work" ls-remote origin refs/maxine-agents/gate-clear/BL1 | grep -q 'refs/maxine-agents/gate-clear/BL1'
report "10: gate-clear pushes gate-clear/BL1 on a master repo ($out)" $?
before=$(git -C "$work" ls-remote origin refs/maxine-agents/claim/BL1 | cut -f1)
out=$(cd "$work" && "$claim" heartbeat BL1 2>&1); rc=$?
after=$(git -C "$work" ls-remote origin refs/maxine-agents/claim/BL1 | cut -f1)
[ "$rc" -eq 0 ] && [ -n "$after" ] && [ "$before" != "$after" ]
report "11: heartbeat refreshes claim/BL1 on a master repo ($out)" $?
git -C "$work" checkout -q -b lane-out
printf 'z\n' >> "$work/src/other.sh"
git -C "$work" commit -q -am stray
git -C "$work" checkout -q master
out=$(cd "$work" && "$touchset" verify BL1 lane-out 2>&1); rc=$?
[ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'out-of-set: src/other.sh'
report "12: touchset verify fails an out-of-set file on a master repo (rc $rc: $out)" $?
git -C "$work" checkout -q master

! grep -E 'fetch origin main|refs/remotes/origin/main|pull --rebase origin main|push origin main' "$git_log" >/dev/null
report "5: no git call used fetch origin main or refs/remotes/origin/main" $?
! grep -E '(fetch|pull|push)( -[^ ]+)* (-- )?origin main( |$)' "$git_log" >/dev/null
report "5a: no fetch, pull or push names origin main in any option shape" $?
[ "$(grep -c -E '(fetch|pull|push).* -- origin master$' "$git_log")" -ge 4 ] && ! grep -E '(fetch|pull|push).* origin master$' "$git_log" | grep -v -- ' -- origin master$' >/dev/null
report "5b: every fetch, pull and push of the default branch ends git options first" $?

# --- a default branch holding a slash ----------------------------------------------------------------------
swork=$(make_repo s release/main)
out=$(cd "$swork" && "$claim" claim BL1 2>&1); rc=$?
[ "$rc" -eq 0 ] && git -C "$swork" ls-remote origin refs/maxine-agents/claim/BL1 | grep -q 'refs/maxine-agents/claim/BL1'
report "6: claim works when the default branch is release/main ($out)" $?
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
ready=$(cd "$swork" && . "$kanban_lib" && list_ready 2>/dev/null)
printf '%s\n' "$ready" | grep -q 'BL2'
report "7: list_ready works when the default branch is release/main" $?

# --- the answer is checked before it reaches git ------------------------------------------------------------
# A default branch whose name begins with dashes would be read by git as an option. evil_fixture <name> <branch>
# builds a bare origin whose only branch and HEAD is <branch> (holding the board and a done card), and a clone
# of it with origin/HEAD pointing there, checked out on the local branch "evil-local".
evil_fixture() {
    local name="$1" br="$2" seed origin work
    seed="$tmp/$name-seed"; origin="$tmp/$name-origin.git"; work="$tmp/$name-work"
    git init -q -b master "$seed"
    git -C "$seed" config user.email test@example.com
    git -C "$seed" config user.name "Devloop Test"
    git -C "$seed" config commit.gpgsign false
    mkdir -p "$seed/kanban/backlog" "$seed/kanban/done" "$seed/.claude"
    printf '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"]}' > "$seed/.claude/maxine-agents.json"
    printf '%s\n' '---' 'id: BL1' 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' '# BL1' '' '## Exact files to touch' '- `src/a.sh`' > "$seed/kanban/backlog/BL1-x.md"
    printf '%s\n' '---' 'id: DN1' 'epic: test' 'depends_on: []' 'gate: ""' 'requires: []' '---' '# DN1' > "$seed/kanban/done/DN1-x.md"
    git -C "$seed" add -A; git -C "$seed" commit -q -m one
    printf 'x\n' > "$seed/x"; git -C "$seed" add -A; git -C "$seed" commit -q -m two
    printf 'y\n' > "$seed/y"; git -C "$seed" add -A; git -C "$seed" commit -q -m three
    git init -q --bare -b master "$origin"
    git -C "$seed" push -q "$origin" "master:refs/heads/$br"
    git -C "$origin" symbolic-ref HEAD "refs/heads/$br"
    git -C "$origin" update-ref -d refs/heads/master 2>/dev/null
    git clone -q --no-checkout "$origin" "$work" 2>/dev/null
    git -C "$work" config user.email test@example.com
    git -C "$work" config user.name "Devloop Test"
    git -C "$work" config commit.gpgsign false
    git -C "$work" checkout -q -b evil-local "refs/remotes/origin/$br" 2>/dev/null
    printf '%s' "$work"
}

evil_marker="$tmp/pwned-marker"
evil_branch="--upload-pack=touch\${IFS}$evil_marker"
ework=$(evil_fixture e "$evil_branch")
git -C "$ework" show-ref --verify -q "refs/remotes/origin/$evil_branch"
report "13a: the evil-name fixture is built (origin/HEAD names the dashed branch)" $?
(cd "$ework" && "$claim" claim BL1 >/dev/null 2>&1)
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
(cd "$ework" && . "$kanban_lib" && dep_done DN1) >/dev/null 2>&1
(cd "$ework" && "$kanban_sh" gate-clear BL1 >/dev/null 2>&1)
(cd "$ework" && FILE_CARD_MAX_RETRIES=1 "$file_card" --origin selftest --prefix FIX --file "$gc" --kebab v >/dev/null 2>&1)
(cd "$ework" && "$touchset" verify BL1 evil-local >/dev/null 2>&1)
[ ! -e "$evil_marker" ]
report "13: no dash-led default-branch name runs a command through claim, dep_done or gate-clear" $?
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
got=$(cd "$ework" && . "$kanban_lib" && _kanban_default_branch)
[ "$got" = "main" ]
report "13b: the helper answers main for a dash-led name (got '$got')" $?

dwork=$(evil_fixture d "--depth=1")
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
(cd "$dwork" && . "$kanban_lib" && dep_done DN1) >/dev/null 2>&1
[ "$(git -C "$dwork" rev-parse --is-shallow-repository)" = "false" ] \
    && [ "$(git -C "$dwork" rev-list --count evil-local)" -eq 3 ]
report "14: dep_done leaves a clone with a --depth=1 default branch unshallowed with its three commits" $?

# --- only a plain branch name is used -----------------------------------------------------------------------
# git accepts `;`, `$`, `(` and a leading `+` in a branch name; the name is printed in a copy-and-run remedy and
# used as a refspec, so anything outside [A-Za-z0-9._/-] gives main.
semi_marker="$tmp/semi-marker"
semi_branch="master;touch\${IFS}$semi_marker"
swork=$(evil_fixture semi "$semi_branch")
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
got=$(cd "$swork" && . "$kanban_lib" && _kanban_default_branch)
[ "$got" = "main" ]
report "17a: the helper answers main for a name holding a semicolon (got '$got')" $?
out=$(cd "$swork" && FILE_CARD_MAX_RETRIES=1 "$file_card" --origin selftest --prefix FIX --file "$gc" --kebab w 2>&1); rc=$?
[ "$rc" -ne 0 ] && ! printf '%s' "$out" | grep -F 'master;' >/dev/null && [ ! -e "$semi_marker" ]
report "17b: file-card's refusal text holds no semicolon-bearing branch name and no marker appears (rc $rc)" $?
pwork=$(evil_fixture plus "+master")
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
got=$(cd "$pwork" && . "$kanban_lib" && _kanban_default_branch)
[ "$got" = "main" ]
report "17c: the helper answers main for a name with a leading plus (got '$got')" $?

# --- an inherited memo is not trusted -----------------------------------------------------------------------
mwork=$(make_repo i master)
out=$(cd "$mwork" && _KANBAN_DEFAULT_BRANCH=main "$claim" claim BL1 2>&1); rc=$?
[ "$rc" -eq 0 ] && git -C "$mwork" ls-remote origin refs/maxine-agents/claim/BL1 | grep -q 'refs/maxine-agents/claim/BL1'
report "15: claim on a master repo ignores an inherited _KANBAN_DEFAULT_BRANCH=main ($out)" $?

# --- the plane speaks only to origin ------------------------------------------------------------------------
git clone -q -o upstream "$tmp/m-origin.git" "$tmp/up-work" 2>/dev/null
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
got=$(cd "$tmp/up-work" && . "$kanban_lib" && _kanban_default_branch)
[ "$got" = "main" ]
report "16: the helper answers main when the only remote is not origin (got '$got')" $?

# --- the fallback ------------------------------------------------------------------------------------------
nr="$tmp/noremote"; git init -q -b trunk "$nr"
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
got=$(cd "$nr" && . "$kanban_lib" && _kanban_default_branch)
[ "$got" = "main" ]
report "8: the helper prints main when the resolver cannot answer (got '$got')" $?
mkdir -p "$tmp/dead"; git init -q -b trunk "$tmp/dead"; git -C "$tmp/dead" remote add origin "$tmp/does-not-exist.git"
# shellcheck source=../plugins/maxine-agents/scripts/kanban-lib.sh
got=$(cd "$tmp/dead" && . "$kanban_lib" && _kanban_default_branch)
[ "$got" = "main" ]
report "9: the helper prints main with an unreachable remote and no origin/HEAD (got '$got')" $?

if [ "$fail" -eq 0 ]; then echo "check-default-branch: PASS"; exit 0; fi
echo "check-default-branch: FAIL ($fail)" >&2
exit 1
