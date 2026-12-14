#!/bin/bash
# tests/check-hook-fail-closed.sh -- LOOP164: the two gate hooks fail CLOSED on internal errors.
#
# Once hooks/check-pre-pr.sh has matched a `gh pr create` (or hooks/guard-risk-tier.sh a merge), an
# internal failure on an early path -- a git error, a payload the command cannot be read from, a
# classifier that fails -- blocks (exit 2, "could not evaluate (<step>)"). A clean answer (no
# .claude/maxine-agents.json, a different repo) and an unmatched command still pass silently.
#
# This is also the selftest of plugins/maxine-agents/lib/hook-eval.sh (hook_git, hook_config_present,
# hook_resolve_run_dir, hook_onswitch_present, hook_payload_unadopted, hook_devloop_enabled,
# hook_enter_payload_cwd, hook_cwd_in_consumer_root), exercised through the two hooks that use it.
# LOOP165: the on-switch is judged from the directory the command runs in, not the hook process's cwd.
#
# Faults are injected with a PATH-shimmed `git` that fails (stderr like a fork/EAGAIN failure, exit
# 128) whenever its argv contains $FAIL_GIT_ON, a `jq` and a `tr` that always fail. The review
# regressions at the end pin the clean answers: an unborn HEAD (not a corrupt ref), "not a git
# repository" (not a dangling gitfile inside the repo), a LEADING cd to another repo (not a trailing
# one), and the tier verdict's own fields (not a path name inside reasons=).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

prepr="$plugin_root/hooks/check-pre-pr.sh"
grt="$plugin_root/hooks/guard-risk-tier.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hook-fail-closed.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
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
expect() { # expect <label> <want-rc> <got-rc> <needle-or-empty> <output>
    local ok=0
    [ "$3" -eq "$2" ] || ok=1
    if [ -n "$4" ]; then
        case "$5" in *"$4"*) ;; *) ok=1 ;; esac
    else
        [ -z "$5" ] || ok=1
    fi
    report "$1 (rc $3${4:+, wants [$4]}; out: $(printf '%s' "$5" | head -2 | tr '\n' ' '))" "$ok"
}

real_git=$(command -v git)
shim="$tmp/shim"
mkdir -p "$shim"
cat > "$shim/git" <<EOF
#!/bin/bash
if [ -n "\${FAIL_GIT_ON:-}" ]; then
    case " \$* " in
        *"\$FAIL_GIT_ON"*) echo "\${FAIL_GIT_MSG:-fatal: cannot fork: Resource temporarily unavailable}" >&2; exit 128 ;;
    esac
fi
exec "$real_git" "\$@"
EOF
chmod +x "$shim/git"
jqfail="$tmp/jqfail"
mkdir -p "$jqfail"
printf '#!/bin/sh\nexit 3\n' > "$jqfail/jq"
chmod +x "$jqfail/jq"

work="$tmp/work"
make_fixture_repo "$work" '{}'
git -C "$work" commit -q -m "dev-loop config"
H=$(git -C "$work" rev-parse HEAD)
wt="$tmp/wt"
make_fixture_worktree "$work" "$wt" lane-a
plain="$tmp/plain"
make_fixture_repo "$plain"            # a repo with no .claude/maxine-agents.json
foreign="$tmp/foreign"
make_fixture_repo "$foreign"

payload() { # payload <command> <cwd>
    printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"
}
# hook <hook> <command> <payload-cwd> <process-cwd> [env...]
hook() {
    local h="$1" c="$2" pc="$3" cwd="$4"
    shift 4
    payload "$c" "$pc" | (cd "$cwd" && env PATH="$shim:$PATH" MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' "$@" /bin/bash "$h") 2>&1
}
# hookj: hook, with the payload built by json.dumps (a command holding `"` or `\` stays valid JSON)
hookj() {
    local h="$1" c="$2" pc="$3" cwd="$4"
    shift 4
    python3 -c 'import json,sys; sys.stdout.write(json.dumps({"tool_input": {"command": sys.argv[1]}, "cwd": sys.argv[2]}))' "$c" "$pc" \
        | (cd "$cwd" && env PATH="$shim:$PATH" MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' "$@" /bin/bash "$h") 2>&1
}
create="gh pr create --title t --body b"
merge="gh pr merge --squash --match-head-commit $H"

# --- check-pre-pr ----------------------------------------------------------------------------
out=$(hook "$prepr" "$create" "$work" "$work"); rc=$?
expect "pre-pr baseline: no fault reaches the stamp leg" 2 "$rc" "no tests-green stamp" "$out"

out=$(hook "$prepr" "$create" "$work" "$work" FAIL_GIT_ON="rev-parse --git-common-dir"); rc=$?
expect "pre-pr: a failing repo-root lookup blocks" 2 "$rc" "could not evaluate (resolve the repo root)" "$out"

out=$(hook "$prepr" "$create" "$wt" "$work" FAIL_GIT_ON="-C $wt rev-parse"); rc=$?
expect "pre-pr: a failing repo-identity read (out-of-tree worktree) blocks" 2 "$rc" "could not evaluate (read the repo identity of" "$out"

out=$(hook "$prepr" "$create" "$work" "$work" FAIL_GIT_ON="rev-parse --verify HEAD"); rc=$?
expect "pre-pr: a failing HEAD lookup blocks" 2 "$rc" "could not evaluate (resolve HEAD)" "$out"

out=$(hook "$prepr" "$create" "$work" "$work" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "pre-pr: a payload whose command cannot be read blocks when it mentions gh pr create" 2 "$rc" "could not evaluate (read tool_input.command)" "$out"

out=$(hook "$prepr" "ls -la" "$work" "$work" FAIL_GIT_ON="rev-parse"); rc=$?
expect "pre-pr: an unmatched command passes silently under a failing git" 0 "$rc" "" "$out"
out=$(hook "$prepr" "ls -la" "$work" "$work" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "pre-pr: an unmatched command passes silently when the payload cannot be read" 0 "$rc" "" "$out"

out=$(hook "$prepr" "$create" "$plain" "$plain"); rc=$?
expect "pre-pr: no .claude/maxine-agents.json is cleanly not applicable" 0 "$rc" "" "$out"
out=$(hook "$prepr" "cd $foreign && $create" "$work" "$work"); rc=$?
expect "pre-pr: a different repo is cleanly not applicable" 0 "$rc" "" "$out"
out=$(hook "$prepr" "cd $wt && $create" "$work" "$work"); rc=$?
expect "pre-pr: an out-of-tree worktree of the same repo is still gated" 2 "$rc" "no tests-green stamp" "$out"

if [ "$(id -u)" -ne 0 ]; then
    locked="$tmp/locked"
    mkdir -p "$locked/inner"
    chmod 000 "$locked"
    out=$(hook "$prepr" "$create" "$locked/inner" "$work"); rc=$?
    chmod 755 "$locked"
    expect "pre-pr: a payload cwd that cannot be entered blocks" 2 "$rc" "could not evaluate" "$out"
else
    echo "ok - pre-pr: unreadable payload cwd -- skipped (root ignores directory permissions)"
fi

# --- guard-risk-tier ---------------------------------------------------------------------------
legs="MAXINE_AGENTS_MERGE_REQUIRES=[] MAXINE_AGENTS_MERGE_CICHECKS=off MAXINE_AGENTS_GATE_PRREQUIRES=[]"
# shellcheck disable=SC2086 # $legs is a list of env assignments
out=$(hook "$grt" "$merge" "$work" "$work" $legs MAXINE_AGENTS_RISK_GATE=block); rc=$?
expect "guard baseline: no fault classifies and allows" 0 "$rc" "" "$out"

out=$(hook "$grt" "$merge" "$work" "$work" FAIL_GIT_ON="rev-parse --git-common-dir"); rc=$?
expect "guard: a failing repo-root lookup blocks" 2 "$rc" "could not evaluate (resolve the repo root)" "$out"

out=$(hook "$grt" "$merge" "$work" "$work" FAIL_GIT_ON="rev-parse --git-dir"); rc=$?
expect "guard: a failing git-dir read blocks" 2 "$rc" "could not evaluate (read the git dir)" "$out"

out=$(hook "$grt" "$merge" "$wt" "$work" FAIL_GIT_ON="-C $wt rev-parse"); rc=$?
expect "guard: a failing repo-identity read blocks" 2 "$rc" "merge-cannot-evaluate" "$out"

out=$(hook "$grt" "$merge" "$work" "$work" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "guard: a payload whose command cannot be read blocks when it mentions a merge" 2 "$rc" "could not evaluate (read tool_input.command)" "$out"

# shellcheck disable=SC2086
out=$(hook "$grt" "$merge" "$work" "$work" $legs MAXINE_AGENTS_RISK_GATE=block FAIL_GIT_ON="--git-dir"); rc=$?
expect "guard: (control) the git-dir fault blocks before classify" 2 "$rc" "read the git dir" "$out"

# a classifier that fails: risk-tier.sh's own repo check is `git -C <root> rev-parse --git-dir`
# shellcheck disable=SC2086
out=$(hook "$grt" "$merge" "$work" "$work" $legs MAXINE_AGENTS_RISK_GATE=block FAIL_GIT_ON="-C $work rev-parse --git-dir"); rc=$?
expect "guard: an unclassifiable head blocks under risk.gate=block" 2 "$rc" "could not evaluate (classify the head's risk tier)" "$out"
# shellcheck disable=SC2086
out=$(hook "$grt" "$merge" "$work" "$work" $legs MAXINE_AGENTS_RISK_GATE=advisory FAIL_GIT_ON="-C $work rev-parse --git-dir"); rc=$?
# LOOP171: an unclassifiable head cannot be shown to carry no secret, so it blocks under advisory too
expect "guard: an unclassifiable head blocks under risk.gate=advisory as well" 2 "$rc" "could not evaluate (classify the head's risk tier)" "$out"

out=$(hook "$grt" "ls -la" "$work" "$work" FAIL_GIT_ON="rev-parse"); rc=$?
expect "guard: an unmatched command passes silently under a failing git" 0 "$rc" "" "$out"
out=$(hook "$grt" "$merge" "$plain" "$plain"); rc=$?
expect "guard: no .claude/maxine-agents.json is cleanly not applicable" 0 "$rc" "" "$out"
out=$(hook "$grt" "$merge" "$work" "$work" MAXINE_AGENTS_RISK_GATE=off FAIL_GIT_ON="--git-dir"); rc=$?
expect "guard: risk.gate=off is cleanly not applicable" 0 "$rc" "" "$out"

# --- review regressions (LOOP164 security pass) ---------------------------------------------
# a failing `tr` must not empty the matcher's input (the fold is a parameter expansion now)
trfail="$tmp/trfail"
mkdir -p "$trfail"
printf '#!/bin/sh\nexit 1\n' > "$trfail/tr"
chmod +x "$trfail/tr"
out=$(hook "$prepr" "$create" "$work" "$work" PATH="$trfail:$shim:$PATH"); rc=$?
[ "$rc" -eq 2 ]; report "pre-pr: (rc check) a failing tr still gates (rc $rc)" $?

# an unborn HEAD is clean; a corrupt branch ref (same git message) is not; --head is still gated
unborn="$tmp/unborn"
git init -q "$unborn"
mkdir -p "$unborn/.claude"; printf '{}' > "$unborn/.claude/maxine-agents.json"
out=$(hook "$prepr" "$create" "$unborn" "$unborn"); rc=$?
expect "pre-pr: an unborn HEAD with no --head is cleanly not applicable" 0 "$rc" "" "$out"
git -C "$unborn" commit -q --allow-empty -m base 2>/dev/null
git -C "$unborn" branch -q feature
git -C "$unborn" checkout -q --orphan fresh 2>/dev/null
out=$(hook "$prepr" "gh pr create --head feature --title t --body b" "$unborn" "$unborn"); rc=$?
expect "pre-pr: an unborn HEAD still gates an explicit --head" 2 "$rc" "no tests-green stamp" "$out"
corrupt="$tmp/corrupt"
make_fixture_repo "$corrupt" '{}'
br=$(git -C "$corrupt" symbolic-ref --short HEAD)
git -C "$corrupt" pack-refs --all --prune 2>/dev/null
printf 'garbage\n' > "$corrupt/.git/refs/heads/$br"
out=$(hook "$prepr" "$create" "$corrupt" "$corrupt"); rc=$?
expect "pre-pr: a corrupt branch ref is not mistaken for an unborn HEAD" 2 "$rc" "could not evaluate (resolve HEAD)" "$out"

# a dangling gitfile inside the consumer repo is a contradiction, not "not a repository"
mkdir -p "$work/sub"
printf 'gitdir: %s/nonexistent\n' "$tmp" > "$work/sub/.git"
out=$(hook "$prepr" "gh pr create -R o/r --head lane-a --title t --body b" "$work/sub" "$work"); rc=$?
expect "pre-pr: a dangling gitfile inside the repo blocks" 2 "$rc" "could not evaluate" "$out"
out=$(hook "$grt" "$merge" "$work/sub" "$work"); rc=$?
expect "guard: a dangling gitfile inside the repo blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
rm -f "$work/sub/.git"

# only a LEADING cd may say "a different repo": a trailing cd or a git -C elsewhere is gated
nr="$tmp/not-a-repo"
mkdir -p "$nr"
out=$(hook "$prepr" "$create; cd $nr" "$work" "$work"); rc=$?
expect "pre-pr: a trailing cd to a non-repo does not skip the gate" 2 "$rc" "could not evaluate (find the tree gh pr create runs in)" "$out"
out=$(hook "$prepr" "git -C $nr status; $create" "$work" "$work"); rc=$?
expect "pre-pr: a git -C before the command does not skip the gate" 2 "$rc" "could not evaluate (find the tree gh pr create runs in)" "$out"
out=$(hook "$grt" "$merge && cd $nr" "$work" "$work"); rc=$?
[ "$rc" -eq 2 ]; report "guard: a trailing cd to a non-repo does not skip the gate (rc $rc)" $?

# a non-leading cd into ANOTHER worktree (one with a stamp) is not trusted as the PR's tree
wsha=$(git -C "$wt" rev-parse HEAD)
mkdir -p "$work/.claude/.pr-checks"
printf '{"sha":"%s"}' "$wsha" > "$work/.claude/.pr-checks/sha-$wsha-tests-green.json"
out=$(hook "$prepr" "$create; cd $wt" "$work" "$work"); rc=$?
expect "pre-pr: a trailing cd into a stamped worktree does not pass for the payload cwd's tree" 2 "$rc" "could not evaluate (find the tree gh pr create runs in)" "$out"
out=$(hook "$prepr" "cd $wt && $create" "$work" "$work"); rc=$?
expect "pre-pr: (control) a leading cd into that worktree is gated on its own stamp" 0 "$rc" "" "$out"
rm -f "$work/.claude/.pr-checks/sha-$wsha-tests-green.json"

# a repo that never adopted dev-loop is not blocked by a git that REFUSES it for ownership (dubious
# ownership -- LOOP164's named adversary): the git-free config pre-check exits first (check-pre-pr), and
# the guard's committed read answers "no" to that refusal (LOOP178: a git that merely fails -- cannot
# fork -- cannot be told apart from an adopted tree's, so it blocks; see below)
dubious="fatal: detected dubious ownership in repository at '$plain'"
out=$(hook "$prepr" "$create" "$plain" "$plain" FAIL_GIT_ON="rev-parse" FAIL_GIT_MSG="$dubious"); rc=$?
expect "pre-pr: an unadopted repo whose git refuses it is cleanly not applicable" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash" "$plain" "$plain" FAIL_GIT_ON="rev-parse" FAIL_GIT_MSG="$dubious"); rc=$?
expect "guard: an unadopted repo whose git refuses it is cleanly not applicable" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash" "$plain" "$plain" FAIL_GIT_ON=" " FAIL_GIT_MSG="$dubious"); rc=$?
expect "guard: ...also when EVERY git call is refused for ownership" 0 "$rc" "" "$out"
# ...and so does a merge there that names a repo: payload and process cwd are both outside every adopted
# repository, so the named-repository comparison is not made
out=$(hook "$grt" "gh pr merge 5 -R o/r --squash" "$plain" "$plain" FAIL_GIT_ON=" " FAIL_GIT_MSG="$dubious"); rc=$?
expect "guard: ...and a merge naming a repo with -R, under that git, exits 0 (no adopted session)" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R o/r --squash" "$plain" "$plain" FAIL_GIT_ON=" "); rc=$?
expect "guard: ...but EVERY git call failing with 'cannot fork' fails closed (deliberate: indistinguishable from an adopted tree)" 2 "$rc" "could not evaluate (resolve the default branch): fatal: cannot fork" "$out"
# LOOP178: ...and an ADOPTED tree (config committed on main) whose checkout deleted the config is not
# "not applicable" just because the committed read failed: the ref resolves, git cannot answer, BLOCKED
cfgdel="$tmp/cfg-deleted"
make_fixture_repo "$cfgdel" '{}'
git -C "$cfgdel" commit -q -m "dev-loop config"
git -C "$cfgdel" branch -q -M main
git -C "$cfgdel" checkout -q -b drops-config
git -C "$cfgdel" rm -q .claude/maxine-agents.json
git -C "$cfgdel" commit -q -m "delete the config on the branch"
out=$(hook "$grt" "$merge" "$cfgdel" "$cfgdel" FAIL_GIT_ON=" ls-tree "); rc=$?
expect "guard: an adopted tree with the config deleted in the checkout and a failing ls-tree is blocked" 2 "$rc" "could not evaluate (read the committed config): fatal: cannot fork" "$out"
# LOOP190: the default-branch lookup runs first, so a refused rev-parse --verify there names that step
out=$(hook "$grt" "$merge" "$cfgdel" "$cfgdel" FAIL_GIT_ON="rev-parse --verify -q refs/"); rc=$?
expect "guard: ...and so is one whose first committed call, the ref lookup, cannot fork (not 'no such ref')" 2 "$rc" "could not evaluate (resolve the default branch): fatal: cannot fork" "$out"
out=$(hook "$grt" "$merge" "$cfgdel" "$cfgdel"); rc=$?
case "$out" in *"read the committed config"*) r=1 ;; *"BLOCKED"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
r=$?; report "guard: ...(control) the same tree under a healthy git is gated by the committed config, past the on-switch (rc $rc; $(printf '%s' "$out" | head -1 | cut -c1-110))" $r
# ...while the pre-check finds the main checkout's config from an out-of-tree linked worktree
out=$(hook "$prepr" "$create" "$wt" "$wt"); rc=$?
expect "pre-pr: run from an out-of-tree worktree, the main checkout's config still gates" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$prepr" "$create" "$wt" "$wt" FAIL_GIT_ON="rev-parse --git-common-dir"); rc=$?
expect "pre-pr: ...and a failing git there blocks" 2 "$rc" "could not evaluate (resolve the repo root)" "$out"

# the pre-check must not take a .git git would reject as a repo root (an adopted repo made to look
# unadopted): an empty .git dir is walked past; a dangling gitfile means "ask git"
mkdir -p "$work/sub1/.git" "$work/sub2"
printf 'gitdir: %s/nowhere/.git/worktrees/x\n' "$tmp" > "$work/sub2/.git"
out=$(hook "$prepr" "$create" "$work/sub1" "$work/sub1"); rc=$?
expect "pre-pr: an empty .git dir in a subdir does not hide the repo's config" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$prepr" "gh pr create -R o/r --title t --body b" "$work/sub2" "$work/sub2"); rc=$?
expect "pre-pr: a dangling worktree gitfile does not hide the repo's config" 2 "$rc" "could not evaluate" "$out"
out=$(hook "$grt" "gh pr merge 5 -R o/r --squash" "$work/sub1" "$work/sub1"); rc=$?
[ "$rc" -eq 2 ]; report "guard: an empty .git dir in a subdir does not hide the repo's config (rc $rc)" $?
mkdir -p "$work/sub3/.git/objects" "$work/sub3/.git/refs"
echo garbage > "$work/sub3/.git/HEAD"
out=$(hook "$prepr" "$create" "$work/sub3" "$work/sub3"); rc=$?
expect "pre-pr: a fake .git dir (garbage HEAD) does not hide the repo's config" 2 "$rc" "no tests-green stamp" "$out"
fakemain="$tmp/fakemain"
mkdir -p "$fakemain/.git/worktrees/x" "$work/sub4"
echo "ref: refs/heads/x" > "$fakemain/.git/worktrees/x/HEAD"
printf 'gitdir: %s/.git/worktrees/x\n' "$fakemain" > "$work/sub4/.git"
out=$(hook "$prepr" "gh pr create -R o/r --title t --body b" "$work/sub4" "$work/sub4"); rc=$?
expect "pre-pr: a gitfile naming another main checkout does not hide the enclosing config" 2 "$rc" "could not evaluate" "$out"
rm -rf "${work:?}/sub1" "${work:?}/sub2" "${work:?}/sub3" "${work:?}/sub4"
# an out-of-tree worktree WITHOUT the config (it lives only in the main checkout): a fake .git dir
# below the worktree root must not stop the search for the worktree's own gitfile
mv "$wt/.claude/maxine-agents.json" "$tmp/wt-config.bak"
mkdir -p "$wt/deep/.git"
out=$(hook "$prepr" "$create" "$wt/deep" "$wt/deep"); rc=$?
[ "$rc" -eq 2 ]; report "pre-pr: a fake .git dir inside a config-less out-of-tree worktree does not hide the main config (rc $rc)" $?
rm -rf "${wt:?}/deep"
mv "$tmp/wt-config.bak" "$wt/.claude/maxine-agents.json"

# the tier verdict is parsed from its fixed leading fields: a path named "x merge=auto y" cannot
# flip a tier-H change to auto-merge
forge="$tmp/forge"
make_fixture_repo "$forge" '{"risk":{"autoMergeCap":"L"}}'
git -C "$forge" commit -q -m cfg
git -C "$forge" checkout -q -b feat
mkdir -p "$forge/.github/workflows"
: > "$forge/.github/workflows/x merge=auto y"
git -C "$forge" add -A && git -C "$forge" commit -q -m forge
FH=$(git -C "$forge" rev-parse HEAD)
# shellcheck disable=SC2086
out=$(hook "$grt" "gh pr merge --squash --match-head-commit $FH" "$forge" "$forge" $legs MAXINE_AGENTS_RISK_GATE=block); rc=$?
expect "guard: a changed path's name cannot forge the verdict's merge= field" 2 "$rc" "reason=tier-cap" "$out"

# --- LOOP165: the on-switch is judged from the directory the command runs in -----------------------
# The hook PROCESS's cwd is wherever the harness started it (a non-repo directory, another repo);
# the command runs in the payload's cwd, or where a LEADING `cd` chain goes. The adopted/unadopted
# answer comes from there, falling back to the process cwd only when the payload names no cwd.
# calllog records every git call, so "exits 0 before any git call" is proven, not inferred.
calls="$tmp/trace-shim"
mkdir -p "$calls"
cat > "$calls/git" <<EOF
#!/bin/bash
echo "\$*" >> "\$GIT_CALL_LOG"
exec "$real_git" "\$@"
EOF
chmod +x "$calls/git"
calllog="$tmp/git-calls.log"
# hookn <hook> <command> <process-cwd> [env...] -- a payload that names NO cwd
hookn() {
    local h="$1" c="$2" cwd="$3"
    shift 3
    printf '{"tool_input":{"command":"%s"}}' "$c" | (cd "$cwd" && env PATH="$shim:$PATH" MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]' "$@" /bin/bash "$h") 2>&1
}
nogit() { # nogit <label> -- the trace shim saw no git call
    local n=0
    [ ! -s "$calllog" ] || n=1
    report "$1 (git calls: $(tr '\n' '|' < "$calllog" 2>/dev/null | cut -c1-120))" "$n"
    : > "$calllog"
}
committed_only() { # committed_only <label> [tree] -- the guard's only git calls were the default branch's committed-config probe
    # LOOP172: a tree with no checkout config is ours only if the default branch's committed config
    # says so, so the guard reads refs (never the git-dir / git-common-dir the git-backed on-switch asks).
    # LOOP178: the exact shapes of that read -- `rev-parse --verify -q refs/...` (the ref, not peeled),
    # `ls-tree -z --full-tree refs/... -- .claude/maxine-agents.json` (LOOP176: -z, never C-quoted; the tree, never a message) and
    # `cat-file blob <sha>` -- plus devloop_default_base's own exact-ref probes (LOOP191: `show-ref
    # --verify -q refs/...` and `remote`, never a short name); with the second argument `tree`, a
    # positive control that the read really reached the ls-tree.
    local n=0 line trees=0
    [ -s "$calllog" ] || n=1   # positive control: the committed-config probe really ran (an empty log proves nothing)
    while IFS= read -r line; do
        case "$line" in
            "symbolic-ref -q refs/remotes/origin/HEAD"|"rev-parse --verify -q "*"^{commit}"|"merge-base "*|"diff "*) ;;
            "rev-parse --verify -q refs/heads/"*|"rev-parse --verify -q refs/remotes/origin/"*) ;;
            "show-ref --verify -q refs/heads/main"|"show-ref --verify -q refs/remotes/origin/"*|"remote") ;;
            "-c core.warnAmbiguousRefs=false rev-parse --symbolic-full-name refs/heads/"*|"-c core.warnAmbiguousRefs=false rev-parse --symbolic-full-name refs/remotes/origin/"*) ;;
            "ls-tree -z --full-tree refs/heads/"*" -- .claude/maxine-agents.json"|"ls-tree -z --full-tree refs/heads/"*" -- .claude/dev-loop.json"|"ls-tree -z --full-tree refs/remotes/origin/"*" -- .claude/maxine-agents.json"|"ls-tree -z --full-tree refs/remotes/origin/"*" -- .claude/dev-loop.json") trees=$((trees + 1)) ;;
            "cat-file blob "*) ;;
            "") ;;
            *) n=1 ;;
        esac
    done < "$calllog"
    [ "${2:-}" != "tree" ] || [ "$trees" -ge 1 ] || n=1
    report "$1 (git calls: $(tr '\n' '|' < "$calllog" 2>/dev/null | cut -c1-160))" "$n"
    : > "$calllog"
}
: > "$calllog"
nr2="$tmp/scratch-dir"        # a plain directory, not a repo, no config anywhere above it
mkdir -p "$nr2"

# (1) process cwd outside any repo, payload cwd in an adopted repo: a matched command is gated
out=$(hook "$prepr" "$create" "$work" "$nr2"); rc=$?
expect "pre-pr: process cwd in a non-repo, payload cwd in an adopted repo is gated" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$grt" "$merge" "$work" "$nr2"); rc=$?
expect "guard: process cwd in a non-repo, payload cwd in an adopted repo is gated" 2 "$rc" "BLOCKED" "$out"
out=$(hook "$prepr" "$create" "$wt" "$nr2"); rc=$?
expect "pre-pr: ...also for an out-of-tree linked worktree as the payload cwd" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$prepr" "$create" "$work/.claude" "$nr2"); rc=$?
expect "pre-pr: ...and for a subdirectory of the adopted repo" 2 "$rc" "no tests-green stamp" "$out"

# (2) payload cwd in an unadopted repo, whatever the process cwd is: check-pre-pr exits 0 before any git
#     call; guard-risk-tier exits 0 after only the default branch's committed-config read (LOOP172)
out=$(hook "$prepr" "$create" "$plain" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "pre-pr: payload cwd unadopted, process cwd adopted: exit 0" 0 "$rc" "" "$out"
nogit "pre-pr: ...before any git call"
out=$(hook "$grt" "$merge" "$plain" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "guard: payload cwd unadopted, process cwd adopted: exit 0" 0 "$rc" "" "$out"
committed_only "guard: ...no git call but the default branch's committed-config read (LOOP172)" tree
out=$(hook "$prepr" "$create" "$nr2" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "pre-pr: payload cwd in a non-repo, process cwd adopted: exit 0" 0 "$rc" "" "$out"
nogit "pre-pr: ...before any git call (non-repo payload cwd)"

# (3) a LEADING cd names the tree the command runs in, whatever the payload cwd says
out=$(hook "$prepr" "cd $work && $create" "$nr2" "$nr2"); rc=$?
expect "pre-pr: payload cwd in a non-repo, a leading cd into an adopted repo is gated" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$grt" "cd $work && $merge" "$nr2" "$nr2"); rc=$?
expect "guard: payload cwd in a non-repo, a leading cd into an adopted repo is gated" 2 "$rc" "BLOCKED" "$out"
out=$(hook "$prepr" "cd $plain && $create" "$work" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "pre-pr: a leading cd into an unadopted repo is not applicable" 0 "$rc" "" "$out"
nogit "pre-pr: ...before any git call (leading cd)"
out=$(hook "$grt" "cd $plain && $merge" "$work" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "guard: a leading cd into an unadopted repo is not applicable" 0 "$rc" "" "$out"
committed_only "guard: ...no git call but the committed-config read (leading cd)"
out=$(hook "$prepr" "cd .claude && cd .. && $create" "$work" "$nr2"); rc=$?
expect "pre-pr: a relative leading cd chain is resolved against the payload cwd" 2 "$rc" "no tests-green stamp" "$out"

# an unprovable chain (the cd is not leading) judges by the payload cwd AND still by the process cwd
out=$(hook "$prepr" "$create; cd $nr2" "$nr2" "$work"); rc=$?
[ "$rc" -eq 2 ]; report "pre-pr: payload cwd unadopted, a trailing cd, process cwd adopted: still gated (rc $rc)" $?
out=$(hook "$prepr" "echo hi; cd $work && $create" "$work" "$nr2"); rc=$?
expect "pre-pr: an unprovable chain from an adopted payload cwd is gated" 2 "$rc" "could not evaluate (find the tree gh pr create runs in)" "$out"

# (4) a payload that names no cwd: the hook process's own cwd, as before
out=$(hookn "$prepr" "$create" "$work"); rc=$?
expect "pre-pr: no payload cwd, process cwd adopted: gated" 2 "$rc" "no tests-green stamp" "$out"
out=$(hookn "$prepr" "$create" "$nr2"); rc=$?
expect "pre-pr: no payload cwd, process cwd in a non-repo: exit 0" 0 "$rc" "" "$out"
out=$(hookn "$grt" "$merge" "$work"); rc=$?
expect "guard: no payload cwd, process cwd adopted: gated" 2 "$rc" "BLOCKED" "$out"
out=$(hookn "$grt" "$merge" "$plain"); rc=$?
expect "guard: no payload cwd, process cwd unadopted: exit 0" 0 "$rc" "" "$out"

# (5) a payload cwd that does not exist
gone="$tmp/does-not-exist"
out=$(hook "$prepr" "ls -la" "$gone" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "pre-pr: an unmatched command with a missing payload cwd: exit 0" 0 "$rc" "" "$out"
nogit "pre-pr: ...before any git call (missing payload cwd)"
out=$(hook "$grt" "ls -la" "$gone" "$work" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "guard: an unmatched command with a missing payload cwd: exit 0" 0 "$rc" "" "$out"
nogit "guard: ...before any git call (missing payload cwd)"
out=$(hook "$prepr" "$create" "$gone" "$work"); rc=$?
expect "pre-pr: a matched command with a missing payload cwd falls back to the process cwd (gated)" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$prepr" "$create" "$gone" "$plain"); rc=$?
expect "pre-pr: ...and to an unadopted process cwd (exit 0)" 0 "$rc" "" "$out"

# the fail-closed posture is kept for the directory the switch is judged from
out=$(hook "$prepr" "$create" "$work" "$nr2" FAIL_GIT_ON="rev-parse --git-common-dir"); rc=$?
expect "pre-pr: a failing repo-root lookup in the payload cwd's repo blocks" 2 "$rc" "could not evaluate (resolve the repo root)" "$out"
out=$(hook "$grt" "$merge" "$work" "$nr2" FAIL_GIT_ON="rev-parse --git-common-dir"); rc=$?
expect "guard: a failing repo-root lookup in the payload cwd's repo blocks" 2 "$rc" "could not evaluate (resolve the repo root)" "$out"

# --- LOOP165 rework: review findings -----------------------------------------------------------
# (1) a LEADING cd into a repository NESTED under the adopted root must not switch the gates off:
#     the base gated it by the outer root; its own config (absent, or a planted enabled:false) is
#     not the gate's to read. Ambiguous -> blocks.
nested="$work/nested"
make_fixture_repo "$nested"
nest_msg="nested repository under the adopted root"
out=$(hook "$grt" "cd $nested && $merge" "$work" "$work"); rc=$?
expect "guard: a leading cd into a nested repo under the adopted root blocks" 2 "$rc" "$nest_msg" "$out"
out=$(hook "$prepr" "cd $nested && $create" "$work" "$work"); rc=$?
expect "pre-pr: a leading cd into a nested repo under the adopted root blocks" 2 "$rc" "$nest_msg" "$out"
out=$(hook "$prepr" "cd nested && $create" "$work" "$nr2"); rc=$?
expect "pre-pr: a relative leading cd into a nested repo blocks" 2 "$rc" "$nest_msg" "$out"
out=$(hook "$grt" "cd nested && $merge" "$work" "$nr2"); rc=$?
expect "guard: a relative leading cd into a nested repo blocks" 2 "$rc" "$nest_msg" "$out"
out=$(hook "$prepr" "$create" "$nested" "$work"); rc=$?
expect "pre-pr: a payload cwd inside a nested repo blocks too" 2 "$rc" "$nest_msg" "$out"
mkdir -p "$nested/.claude"
printf '{"enabled":false}' > "$nested/.claude/maxine-agents.json"
out=$(hook "$grt" "cd $nested && $merge" "$work" "$work"); rc=$?
expect "guard: ...a planted enabled:false in the nested repo does not switch it off" 2 "$rc" "$nest_msg" "$out"
out=$(hook "$prepr" "cd $nested && $create" "$work" "$work"); rc=$?
expect "pre-pr: ...a planted enabled:false in the nested repo does not switch it off" 2 "$rc" "$nest_msg" "$out"
rm -rf "${nested:?}"
# control: a planted config under the root with NO .git of its own is the root's tree, gated by the root
mkdir -p "$work/barecfg/.claude"
printf '{"enabled":false}' > "$work/barecfg/.claude/maxine-agents.json"
out=$(hook "$prepr" "cd $work/barecfg && $create" "$work" "$work"); rc=$?
expect "pre-pr: (control) a planted config with no .git of its own stays gated by the root" 2 "$rc" "no tests-green stamp" "$out"
out=$(hook "$grt" "cd $work/barecfg && $merge" "$work" "$work"); rc=$?
expect "guard: (control) a planted config with no .git of its own stays gated by the root" 2 "$rc" "BLOCKED" "$out"
rm -rf "${work:?}/barecfg"
# control: a linked worktree of the adopted repo under the root is the same repository
out=$(hook "$prepr" "$create" "$wt/.claude" "$nr2"); rc=$?
expect "pre-pr: (control) a subdirectory of a linked worktree is the same repo, gated" 2 "$rc" "no tests-green stamp" "$out"

# (2) a RELATIVE leading cd with no payload cwd is applied once, not twice: $nest/work -> $work
#     (adopted), and $work/work -> $plain (unadopted) is what a second resolution would find
nest="$tmp/nest"
mkdir -p "$nest"
ln -s "$work" "$nest/work"
ln -s "$plain" "$work/work"
out=$(hookn "$prepr" "cd work && $create" "$nest"); rc=$?
expect "pre-pr: a relative leading cd with no payload cwd is resolved once" 2 "$rc" "no tests-green stamp" "$out"
out=$(hookn "$grt" "cd work && $merge" "$nest"); rc=$?
expect "guard: a relative leading cd with no payload cwd is resolved once" 2 "$rc" "BLOCKED" "$out"
rm -f "$work/work"

# (3) an UNPROVABLE chain that literally names an adopted repo is not "not ours" (it is gated like
#     the provable form), from a payload cwd and process cwd that are no repo
out=$(hook "$prepr" "cd $work && echo x && cd $wt && $create" "$nr2" "$nr2"); rc=$?
expect "pre-pr: an unprovable chain naming an adopted repo, from a non-repo, blocks" 2 "$rc" "could not evaluate" "$out"
out=$(hook "$grt" "cd $work && echo x && cd $wt && $merge" "$nr2" "$nr2"); rc=$?
expect "guard: an unprovable chain naming an adopted repo, from a non-repo, blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
out=$(hook "$prepr" "pushd $work && $create" "$nr2" "$nr2"); rc=$?
expect "pre-pr: pushd into an adopted repo, from a non-repo, blocks" 2 "$rc" "could not evaluate" "$out"
out=$(hook "$grt" "pushd $work && $merge" "$nr2" "$nr2"); rc=$?
expect "guard: pushd into an adopted repo, from a non-repo, blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
out=$(hook "$prepr" "true; cd $work && $create" "$nr2" "$nr2"); rc=$?
expect "pre-pr: a cd after another command, into an adopted repo, from a non-repo, blocks" 2 "$rc" "could not evaluate" "$out"
out=$(hook "$prepr" "cd \$HOME && echo x; $create" "$nr2" "$nr2" HOME="$work"); rc=$?
expect "pre-pr: a cd to \$HOME that is an adopted repo, from a non-repo, blocks" 2 "$rc" "could not evaluate" "$out"
out=$(hook "$prepr" "git -C $work status; $create" "$nr2" "$nr2"); rc=$?
expect "pre-pr: a git -C into an adopted repo, from a non-repo, blocks" 2 "$rc" "could not evaluate" "$out"
# controls: targets that are unadopted, missing or not literal leave an unadopted tree alone
out=$(hook "$prepr" "cd $plain && echo x && cd $nr2 && $create" "$nr2" "$nr2" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "pre-pr: (control) an unprovable chain naming only unadopted dirs: exit 0" 0 "$rc" "" "$out"
nogit "pre-pr: ...before any git call (unprovable chain)"
out=$(hook "$grt" "cd \$SOMEWHERE; cd $gone; echo x; $merge" "$nr2" "$nr2" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "guard: (control) a non-literal and a missing cd target: exit 0" 0 "$rc" "" "$out"
committed_only "guard: ...no git call but the committed-config read (non-literal and missing targets)"
# LOOP198: a target spelled with a variable the command itself assigns cannot be placed: it blocks
# (fail closed), before any git call
out=$(hook "$grt" "SOMEWHERE=$work; cd \$SOMEWHERE; cd $gone; echo x; $merge" "$nr2" "$nr2" GIT_CALL_LOG="$calllog" PATH="$calls:$PATH"); rc=$?
expect "guard: a cd target spelled with a variable the command assigns blocks (LOOP198)" 2 "$rc" "a variable the command assigns" "$out"
nogit "guard: ...before any git call (an assigned-variable target)"

# (4) the command cannot be read (jq fails): the switch is still judged from the cwd the payload names
out=$(hook "$prepr" "$create" "$work" "$nr2" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "pre-pr: an unreadable payload naming an adopted cwd, from a non-repo process, blocks" 2 "$rc" "could not evaluate (read tool_input.command)" "$out"
out=$(hook "$grt" "$merge" "$work" "$nr2" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "guard: an unreadable payload naming an adopted cwd, from a non-repo process, blocks" 2 "$rc" "could not evaluate (read tool_input.command)" "$out"
out=$(hook "$prepr" "$create" "$plain" "$work" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "pre-pr: an unreadable payload naming an unadopted cwd, from an adopted process: exit 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "$merge" "$plain" "$work" PATH="$jqfail:$shim:$PATH"); rc=$?
expect "guard: an unreadable payload naming an unadopted cwd, from an adopted process: exit 0" 0 "$rc" "" "$out"
out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s\\\\x"}' "$create" "$nr2" | (cd "$nr2" && env PATH="$jqfail:$shim:$PATH" /bin/bash "$prepr") 2>&1); rc=$?
expect "pre-pr: (control) an escaped cwd that cannot be read cleanly is not exit 0" 2 "$rc" "could not evaluate (read tool_input.command)" "$out"

# (5) a payload cwd that is positively GONE falls back to the process cwd's own answer: an unadopted
#     process cwd exits 0 even under a git that refuses it (LOOP164: dubious ownership)
out=$(hook "$prepr" "$create" "$gone" "$plain" FAIL_GIT_ON="rev-parse"); rc=$?
expect "pre-pr: a missing payload cwd, unadopted process cwd whose git fails: exit 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "$merge" "$gone" "$plain" FAIL_GIT_ON="rev-parse" FAIL_GIT_MSG="$dubious"); rc=$?
expect "guard: a missing payload cwd, unadopted process cwd whose git refuses it: exit 0" 0 "$rc" "" "$out"
out=$(hook "$prepr" "$create" "$gone" "$work" FAIL_GIT_ON="rev-parse --git-common-dir"); rc=$?
expect "pre-pr: ...while an adopted process cwd whose git fails still blocks" 2 "$rc" "could not evaluate (resolve the repo root)" "$out"

# (6) a leading cd from an adopted repo into a DIFFERENT adopted repo is gated by that repo's config;
#     only an unadopted target is "not ours"
other="$tmp/other"
make_fixture_repo "$other" '{}'
git -C "$other" commit -q -m "dev-loop config"
out=$(hook "$prepr" "cd $other && $create" "$work" "$work"); rc=$?
expect "pre-pr: a leading cd into a different adopted repo is gated by its config" 2 "$rc" "no tests-green stamp" "$out"
case "$out" in *"$other"*) report "pre-pr: ...and the stamp it looks for is that repo's" 0 ;; *) report "pre-pr: ...and the stamp it looks for is that repo's (out: $out)" 1 ;; esac
out=$(hook "$grt" "cd $other && $merge" "$work" "$work"); rc=$?
expect "guard: a leading cd into a different adopted repo is gated by its config" 2 "$rc" "BLOCKED" "$out"

# --- LOOP189: a merge that NAMES another repo is not decided by the directory it runs in --------------
# The guard used to judge jurisdiction from a directory only, so `gh pr merge 5 -R o/adopted` run from an
# unadopted directory exited 0 before every leg while merging a PR of an adopted repo.
plainr="$tmp/plainr"
make_fixture_repo "$plainr"                       # unadopted, origin o/plain
git -C "$plainr" remote add origin https://github.com/o/plain.git
norepo="$tmp/norepo"; mkdir -p "$norepo"
# A session outside every adopted repository gets no named-repository refusal (tests/check-hooks-inert.sh), so
# the rows below that expect one start the hook in $workc: adopted by its default branch's committed config
# only (the checked-out branch deletes the file), which leaves the run-directory judgement as it was. The exit-0
# controls of the reader and of the own-origin comparison start there too, so the code they name still runs.
workc="$tmp/workc"
make_fixture_repo "$workc" '{"enabled": true}'
git -C "$workc" commit -q -m "dev-loop config"
git -C "$workc" checkout -q -b drop-config
git -C "$workc" rm -q .claude/maxine-agents.json
git -C "$workc" commit -q -m "drop the config"
named="gh pr merge 5 -R o/adopted --squash"
out=$(hook "$grt" "$named" "$plainr" "$plainr"); rc=$?
expect "guard: -R <another repo> from an unadopted payload and process cwd exits 0 (no adopted session)" 0 "$rc" "" "$out"
out=$(hook "$grt" "$named" "$plainr" "$workc"); rc=$?
expect "guard: -R <another repo> with a process cwd adopted by its committed config only blocks, naming it" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "$named" "$plainr" "$work"); rc=$?
expect "guard: -R <another repo> with an adopted process cwd and an unadopted payload cwd blocks" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "cd $plainr && $named" "$work" "$work"); rc=$?
expect "guard: a leading cd into an unadopted repo, then -R <another repo>, blocks" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "gh pr merge --repo=o/adopted 5" "$plainr" "$workc"); rc=$?
expect "guard: --repo=<another repo> blocks too" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "gh pr merge https://github.com/o/adopted/pull/5 --squash" "$plainr" "$workc"); rc=$?
expect "guard: a PR URL of another repo blocks too" 2 "$rc" "the merge names github.com/o/adopted" "$out"
out=$(hook "$grt" "GH_REPO=o/adopted gh pr merge 5 --squash" "$plainr" "$workc"); rc=$?
expect "guard: a GH_REPO=<another repo> assignment blocks too" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash" "$plainr" "$workc" GH_REPO=o/adopted); rc=$?
expect "guard: an inherited GH_REPO naming another repo blocks too" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "$named" "$norepo" "$workc"); rc=$?
expect "guard: -R <a repo> from a directory that is no repository blocks" 2 "$rc" "the merge names o/adopted" "$out"
# every spelling gh accepts (LOOP189 security review): glued, =, clustered flags, a second merge, PR URLs
# with a tail, gh api with a full URL, OWNER/REPO#N, GH_HOST
for c in "gh pr merge 5 -Ro/adopted" "gh pr merge 5 -R=o/adopted" "gh pr merge 5 -sR o/adopted" \
         "gh pr merge 5 -dRo/adopted" "gh pr merge 5; gh pr merge 6 -R o/adopted" \
         "gh pr merge 5 -R o/plain; gh pr merge 6 -R o/adopted" \
         "gh pr merge https://github.com/o/adopted/pull/5?x=1" "gh pr merge https://github.com/o/adopted/pull/5/" \
         "gh pr merge https://github.com/o/adopted/pull/5/files" \
         "gh api -X PUT https://api.github.com/repos/o/adopted/pulls/5/merge" "gh pr merge o/adopted#5" \
         "GH_HOST=ghe.corp gh pr merge 5 -R o/plain"; do
    out=$(hook "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
# LOOP199 (#334): gh's flags between gh, pr and merge, and a GraphQL merge mutation, from an unadopted
# repo: an -R naming another repo blocks (LOOP189), and a mutation, whose PR is a node id, names a
# repository that cannot be read, so it blocks too. Words built by concatenation (m199, q199).
# gh is shadowed by a stub that records any call and fails, so the real gh never runs (gp199 is the PATH).
m199=merge; q199=mergePullRequest
gh199="$tmp/gh199"; mkdir -p "$gh199"
printf '#!/bin/sh\necho called >> "%s/called"\nexit 1\n' "$gh199" > "$gh199/gh"; chmod +x "$gh199/gh"
gp199="PATH=$gh199:$shim:$PATH"
mut199="mutation { $q199(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }"
for c in "gh -R o/adopted pr $m199 5" "gh pr -R o/adopted $m199 5" "gh --repo o/adopted pr $m199 5" \
         "gh --repo=o/adopted pr $m199 5" "gh pr --repo o/adopted $m199 5" "gh pr --repo=o/adopted $m199 5"; do
    out=$(hook "$grt" "$c" "$plainr" "$workc" "$gp199"); rc=$?
    expect "guard: LOOP199 [$c] from an unadopted repo (adopted session) blocks, naming it" 2 "$rc" "the merge names o/adopted" "$out"
done
for c in "gh api graphql -f query='$mut199'" "gh api graphql -F query=@q.graphql" \
         "gh api -X POST https://api.github.com/graphql -f query='$mut199'"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc" "$gp199"); rc=$?
    expect "guard: LOOP199 [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names (a GraphQL merge mutation" "$out"
    out=$(hookj "$grt" "$c" "$work" "$work" "$gp199"); rc=$?
    expect "guard: LOOP199 [$c] from an adopted repo is refused" 2 "$rc" "reason=merge-not-own-command" "$out"
done
# ...a padded one, over the scan cap (never tokenized), blocks from the unadopted repo too
pad199=$(printf '%40000s' '' | tr ' ' x)
out=$(hookj "$grt" "gh api graphql -f query='$mut199' -f pad=$pad199" "$plainr" "$workc" "$gp199"); rc=$?
expect "guard: LOOP199 a GraphQL merge over the scan cap from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names (a GraphQL merge mutation" "$out"
# ...and the controls stay free there: -R on a read, a GraphQL query, and the own origin named
for c in "gh pr view -R o/adopted 5" "gh -R o/adopted pr list" "gh api graphql -f query='query { viewer { login } }'" \
         "gh -R o/plain pr $m199 5"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc" "$gp199"); rc=$?
    expect "guard: LOOP199 control [$c] from an unadopted repo (adopted session) exits 0" 0 "$rc" "" "$out"
done
# LOOP199 fix round 1: a GraphQL merge handed to a shell as text, a query read from a file padded past the
# 4096-byte prefilter or the scan cap, other endpoint spellings, a query read through a command substitution,
# and the merge queue all block from the unadopted repo too (and the padded ones from the adopted one)
e199=enqueuePullRequest
pad5k199=$(printf '%5000s' '' | tr ' ' x)
for c in "sh -c \"gh api graphql -f query='$mut199'\"" "bash -c \"gh api graphql -f query='$mut199'\"" \
         "echo \"gh api graphql -f query='$mut199'\" | sh" \
         "gh api graphql -F query=@q.graphql -f pad=$pad5k199" "gh api graphql --input body.json -f pad=$pad5k199" \
         "gh api graphql -F query=@q.graphql -f pad=$pad199" "gh api graphql --input body.json -f pad=$pad199" \
         "gh api 'graphql?x=1' -f query='$mut199'" "gh api graphql/ -f query='$mut199'" \
         "gh api graphql -f query=\"\$(cat q.graphql)\"" "bash -c 'gh api graphql -f query=\"\$(cat q.graphql)\"'" \
         "gh api graphql -f query='mutation { $e199(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }'"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc" "$gp199"); rc=$?
    expect "guard: LOOP199 r1 [${c:0:80}] from an unadopted repo (adopted session) blocks" 2 "$rc" "BLOCKED" "$out"
done
for c in "gh api graphql -F query=@q.graphql -f pad=$pad5k199" "gh api graphql --input body.json -f pad=$pad5k199" \
         "gh api graphql -F query=@q.graphql -f pad=$pad199" "gh api graphql --input body.json -f pad=$pad199"; do
    out=$(hookj "$grt" "$c" "$work" "$work" "$gp199"); rc=$?
    expect "guard: LOOP199 r1 padded [${c:0:50}] (${#c} bytes) from an adopted repo blocks" 2 "$rc" "BLOCKED" "$out"
done
# LOOP199 fix round 3: pflag's -F=query= / -f=query= spelling, short and padded, from both cwds
for c in "gh api graphql -F=query=@q.graphql" "gh api graphql -f=query=\"\$(cat q.graphql)\"" \
         "gh api graphql -F=query=@q.graphql -f pad=$pad5k199" "gh api graphql -f=query=\"\$(cat q.graphql)\" -f pad=$pad5k199"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc" "$gp199"); rc=$?
    expect "guard: LOOP199 r3 [${c:0:60}] (${#c} bytes) from an unadopted repo (adopted session) blocks" 2 "$rc" "BLOCKED" "$out"
    out=$(hookj "$grt" "$c" "$work" "$work" "$gp199"); rc=$?
    expect "guard: LOOP199 r3 [${c:0:60}] (${#c} bytes) from an adopted repo blocks" 2 "$rc" "BLOCKED" "$out"
done
# LOOP199 fix round 4: a glued shorthand cluster (-iFquery=) in text handed to a shell, from both cwds
for c in "sh -c \"gh api graphql -iFquery=@q.graphql\"" "sh -c 'gh api graphql -iFquery=\"\$(cat q)\"'"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc" "$gp199"); rc=$?
    expect "guard: LOOP199 r4 [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "BLOCKED" "$out"
    out=$(hookj "$grt" "$c" "$work" "$work" "$gp199"); rc=$?
    expect "guard: LOOP199 r4 [$c] from an adopted repo blocks" 2 "$rc" "BLOCKED" "$out"
done
out=$(hookj "$grt" "sh -c \"gh api graphql -F subquery=@q -f query=x\"" "$plainr" "$workc" "$gp199"); rc=$?
expect "guard: LOOP199 r4 control sh -c with -F subquery=@q from an unadopted repo (adopted session) exits 0" 0 "$rc" "" "$out"
[ ! -e "$gh199/called" ] && report "guard: LOOP199 none of these cases ran gh" 0 || report "guard: LOOP199 a case ran gh ($(wc -l < "$gh199/called") calls)" 1
out=$(hook "$grt" "gh pr merge 5 -R o/plain" "$plainr" "$workc" GH_HOST=ghe.corp); rc=$?
expect "guard: an inherited GH_HOST other than github.com blocks" 2 "$rc" "the merge names GH_HOST=ghe.corp" "$out"
for c in "gh pr merge 5 -R o/plain -R o/adopted" "gh pr merge https://github.com/o/adopted/pull/5 -R o/plain" \
         "GH_REPO=o/plain true; GH_REPO=o/adopted gh pr merge 5"; do
    out=$(hook "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] (another repo named anywhere) blocks" 2 "$rc" "o/adopted" "$out"
done
# the security re-review at 81a4f1a: gh spelled otherwise, a continuation, a merge inside a quoted
# string, braced or variable values, GH_REPO set by read/printf -v, REST paths that hide the repo, --hostname
nl='
'
for c in '"gh" pr merge 5 -R o/adopted' "'gh' pr merge 5 -R o/adopted" "g''h pr merge 5 -R o/adopted" \
         '\gh pr merge 5 -R o/adopted' '/usr/bin/gh pr merge 5 -R o/adopted' "gh \\${nl}pr merge 5 -R o/adopted" \
         "bash -c 'gh pr merge 5 -R o/adopted'" 'sh -c "gh pr merge 5 -R o/adopted"' "eval 'gh pr merge 5 -R o/adopted'" \
         'REPO=o/adopted; gh pr merge 5 -R "${REPO}"' 'gh pr merge 5 -R{o/adopted,o/adopted}' 'gh pr merge 5 -R ${X:-o/adopted}' \
         'read GH_REPO <<< o/adopted; export GH_REPO; gh pr merge 5' 'printf -v GH_REPO %s o/adopted; export GH_REPO; gh pr merge 5' \
         'R=o/adopted; gh api repos/$R/pulls/5/merge -X PUT' 'gh api -X PUT repositories/123456/pulls/5/merge' \
         'gh api --hostname ghe.example.com repos/o/plain/pulls/5/merge -X PUT' \
         "gh pr merge 5 '-R' o/adopted" 'gh pr merge 5 "--repo=o/adopted"'; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
out=$(hookj "$grt" "cat > n <<EOF${nl}it's done${nl}EOF${nl}gh pr merge 5 -R o/adopted --body-file n # don't" "$plainr" "$workc"); rc=$?
expect "guard: a merge between two apostrophes (a heredoc, a comment) is not dropped as body text" 2 "$rc" "the merge names" "$out"
# shellcheck disable=SC2088 # a literal ~ in the command text the guard reads
for c in "gh pr merge 5 --squash \\${nl}  -R o/adopted" "~/bin/gh pr merge 5 -R o/adopted" "./gh pr merge 5 -R o/adopted"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
# GitHub Enterprise: an unadopted GHE repo whose host gh does not know is still its own origin, and a
# GH_HOST naming that host names no other repository
plaing="$tmp/plaing"
make_fixture_repo "$plaing"
git -C "$plaing" remote add origin https://ghe.example.com/o/plain.git
out=$(hook "$grt" "gh pr merge 5 --squash" "$plaing" "$workc" GH_HOST=ghe.example.com); rc=$?
expect "guard: an exported GH_HOST equal to the origin's GHE host is not another repo" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R ghe.example.com/o/plain" "$plaing" "$workc"); rc=$?
expect "guard: -R <own GHE origin> exits 0 even when gh does not know the host" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R ghe.example.com/o/adopted" "$plaing" "$workc"); rc=$?
expect "guard: -R <another repo on the same GHE host> blocks" 2 "$rc" "the merge names ghe.example.com/o/adopted" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash --body 'please merge this when green'" "$plainr" "$workc"); rc=$?
expect "guard: body text that mentions merge is not a merge inside a quoted string" 0 "$rc" "" "$out"
out=$(hook "$grt" "GH_REPO=o/plain; export GH_REPO; gh pr merge 5" "$plainr" "$workc"); rc=$?
expect "guard: GH_REPO assigned the own origin, then exported, still exits 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh api -X PUT 'repos/{owner}/{repo}/pulls/5/merge'" "$plainr" "$workc"); rc=$?
expect "guard: gh's {owner}/{repo} placeholders name the current repo, not another (exit 0)" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh api -X PUT repos/:owner/:repo/pulls/5/merge" "$plainr" "$workc"); rc=$?
expect "guard: ...and so do its legacy :owner/:repo placeholders" 0 "$rc" "" "$out"
# the spec re-review at b462910: a merge quoted inside a command is read as a command (body text that
# only mentions one names nothing), `merge` is a word (not `merged`), a quoted -R value is unreadable,
# a GHE origin with a port, and a bare -R under a GH_HOST naming the origin's own host
for c in 'gh pr merge 5 --body "see gh pr merge docs" -R o/adopted' 'gh pr merge 5 -R "$(echo o/adopted)"' \
         "bash -c \"cd /x && gh pr merge 5 -R \\\"o/adopted\\\"\"" "env -S 'gh pr merge 5 --repo o/adopted'" \
         'g\h pr merge 5 -R o/adopted' '/usr/bin/gh pr mer\ge 5 -R o/adopted' 'declare -x GH_REPO=o/adopted; gh pr merge 5' \
         'unset GH_HOST; read GH_REPO <<< o/adopted; export GH_REPO; gh pr merge 5'; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
for c in 'gh pr merge 5 --squash --body "ran gh pr merge after green"' 'gh pr merge 5 --squash; grep -R merged .' \
         "bash -c 'gh pr merge 5 --squash -R o/plain'" "bash -c \"bash -c 'gh pr merge 5 -R o/plain'\"" 'unset GH_REPO GH_HOST; gh pr merge 5' 'env -u GH_REPO gh pr merge 5' \
         'echo "${GH_HOST:-none}"; gh pr merge 5' 'git diff -R $(git merge-base HEAD main) --stat && gh pr merge 5' \
         'gh pr merge 5 --body "Right, merge after acme/tools#12"' 'gh pr merge 5 -R "o/plain"' "gh pr merge 5 --repo='o/plain'"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] names no other repo (exit 0)" 0 "$rc" "" "$out"
done
# the security re-review at 3860092: a merge quoted in pieces or fed positional arguments, an
# assigning expansion, a decoy assignment beside a read, and a GH_HOST assigned twice
for c in "bash -c 'gh pr merge 5 -R '\"o/adopted\"" "bash -c 'gh pr merge '\"\$N\"' -R o/adopted'" \
         "ssh host 'gh pr merge '\$N' -R o/adopted'" "bash -c 'gh pr merge 5 --repo='\"\$R\"" \
         "bash -c 'gh pr merge 5 \"\$@\"' _ -R o/adopted" "eval \"gh pr merge 5 -R \"\$REPO" \
         ': "${GH_REPO:=o/adopted}"; export GH_REPO; gh pr merge 5' 'export GH_REPO; : ${GH_REPO=o/adopted}; gh pr merge 5' \
         'unset GH_REPO=o/plain; read GH_REPO <<< o/adopted; export GH_REPO; gh pr merge 5' \
         "eval 'gh pr merge 5' '-R o/adopted'" 'eval gh pr merge 5 "-R o/adopted"' \
         "bash -c 'gh pr merge 5 -R '\\''o/adopted'\\'''" 'set -a; : ${GH_REPO:=o/adopted}; gh pr merge 5' \
         'gh pr merge 5 --body "x; gh pr merge y" -R o/adopted' "bash -c \"bash -c 'gh pr merge 5 -R o/adopted'\""; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
# the correctness re-review at 372496a: a segment that evaluates its words (eval, sh -c, ssh) is read
# as the code it runs, wherever in its quoted words the -R, URL or OWNER/REPO#N sits; GH_REPO set inside
# it counts; a body glued to its own flag is still body text
for c in 'eval gh pr merge 5 "--squash -R o/adopted"' "eval gh pr merge 5 '-s --repo o/adopted'" \
         "bash -c 'gh pr merge 5 \$0' \"--squash -R o/adopted\"" 'eval "gh pr merge 5" "--squash --repo=o/adopted"' \
         'eval gh pr merge "o/adopted#5 -s"' 'eval gh pr merge 5 "https://github.com/o/adopted/pull/5 -s"' \
         "eval 'export GH_REPO=o/adopted'; gh pr merge 5" "eval ': \${GH_REPO:=o/adopted}'; export GH_REPO; gh pr merge 5" \
         "eval 'gh pr merge 5 -R o/plain'x" 'GH_REPO="$(cat repo.txt)" gh pr merge 5' \
         'export GH_REPO="o/adopted "; gh pr merge 5' "export 'GH_REPO= o/adopted'; gh pr merge 5" \
         'gh api -X PUT https://ghe.corp/api/v3/repos/o/plain/pulls/5/merge' 'echo o/adopted | xargs gh pr merge 5 -R' \
         'gh api -X PUT https://api.github.com/repos/$R/pulls/5/merge'; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
for c in 'gh pr merge 5 --body="ran gh pr merge after green"' 'gh pr merge 5 -b"after gh pr merge"' \
         "gh pr merge 5 --body 'after gh pr merge'." \
         "bash -c 'cd /x && gh pr merge 5 --squash --body \"see https://github.com/a/b/pull/1\"'"; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] names no other repo (exit 0)" 0 "$rc" "" "$out"
done
# the correctness re-review at e4c11ee: only the segment's command words (before gh) make it evaluate
# its words; each evaluating wrapper is read; a variable holding -R reaches gh
for c in 'A="--squash -R o/adopted"; gh pr merge 5 $A' 'ssh h gh pr merge 5 "--squash -R o/adopted"' \
         'env -S "gh pr merge 5 --repo o/adopted"' "python3 -c 'gh pr merge 5' \"--squash -R o/adopted\"" \
         "su u -c 'gh pr merge 5' \"--squash -R o/adopted\"" "timeout 60 bash -c 'gh pr merge 5 -R o/adopted'" \
         'nohup gh pr merge 5 "-R o/adopted"' "run 'gh pr merge 5' -R o/adopted" "run 'gh pr merge 5 -R' o/adopted" \
         "trap 'gh pr merge '\"5 -R o/adopted\" EXIT" 'gh api HTTPS://ghe.corp/api/v3/repos/o/plain/pulls/5/merge -X PUT' \
         'A=-Ro/adopted; gh pr merge 5 $A' 'A="--repo=o/adopted"; gh pr merge 5 $A' \
         'F=(-R o/adopted); gh pr merge 5 "${F[@]}"' 'F="-s --repo o/adopted"; gh pr merge 5 $F' \
         "A=\$'--squash -R o/adopted'; gh pr merge 5 \$A" 'A+=-Ro/adopted; gh pr merge 5 $A' \
         'A="5 -R o/adopted"; gh pr merge $A' '../ssh h gh pr merge 5 "--squash -R o/adopted"' \
         'args=(--squash); args+=(-R o/adopted); gh pr merge 5 "${args[@]}"' 'A=--squash; A+=" -R o/adopted"; gh pr merge 5 $A' \
         "F=(${nl}  -R o/adopted${nl})${nl}gh pr merge 5 \"\${F[@]}\"" 'set -- -R o/adopted; gh pr merge 5 "$@"' \
         'gh pr merge 5 \"x -R o/adopted "y"' \
         'F=("-R o/adopted"); gh pr merge 5 "${F[@]}"' 'A="fix -R o/adopted"; gh pr merge $A' \
         'A=-Ro/adopted; gh pr merge 5 "$A"' \
         'FLAGS=--squash; FLAGS="$FLAGS -R o/adopted"; gh pr merge 5 $FLAGS' \
         'FLAGS=(); FLAGS[0]=-R; FLAGS[1]=o/adopted; gh pr merge 5 "${FLAGS[@]}"' \
         'A="-R o/adopted"; gh pr merge 5 "$A"' 'F=(); F[0]="-R o/adopted"; gh pr merge 5 "${F[@]}"' \
         "A=-Ro/adopted; eval gh pr merge 5 '\$A'" 'A=-Ro/adopted; eval gh pr merge 5 \$A' \
         'F=(); F[ 0 ]=-Ro/adopted; gh pr merge 5 "${F[@]}"' 'F=(--squash); F[${#F[@]}]=-Ro/adopted; gh pr merge 5 "${F[@]}"' \
         'A[0]=1 B[1]=-Ro/adopted; gh pr merge 5 "${B[@]}"' 'A[0]=1 B[1]="-R o/adopted"; gh pr merge 5 ${B[@]}' \
         "gh pr merge 5 $(printf -- '--hostname=h%d ' $(seq 70))" \
         'watch gh pr merge 5 "--squash -R o/adopted"' 'parallel gh pr merge 5 ::: "--squash -R o/adopted"' \
         'gh pr merge HTTPS://github.com/o/adopted/pull/5' 'echo o/adopted | xargs gh pr merge 5 --repo' \
         "trap '\\gh pr merge '\"5 -R o/adopted\" EXIT" '/usr/bin/ssh h gh pr merge 5 "--squash -R o/adopted"' \
         "/bin/bash -c 'gh pr merge 5 \$0' \"--squash -R o/adopted\""; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] from an unadopted repo (adopted session) blocks" 2 "$rc" "the merge names" "$out"
done
for c in 'gh pr merge fix/ssh --squash --body "Closes o/b#4"' 'gh pr merge feat/watch --squash --body "pass -R to gh"' \
         'env GH_PROMPT_DISABLED=1 gh pr merge 5 -tSquash --body "Closes o/b#4"' 'gh pr merge 5 -tRelease' \
         'gh pr merge HTTPS://GITHUB.COM/o/plain/pull/5' 'A=--squash; gh pr merge 5 $A' \
         'BODY="Adds -R support to the CLI"; gh pr merge 5 --squash --body "$BODY"' 'gh pr merge 5 -tWAR' \
         'GIT_SSH_COMMAND=/usr/bin/ssh gh pr merge 5 --body "Closes o/b#4"' \
         'LESS=-R gh pr merge 5 --squash' 'LDFLAGS=-R/usr/lib make && gh pr merge 5 --squash' \
         'BODY="fix -R o/x"; gh pr merge 5 --body "$BODY"' 'A="x --repository y"; gh pr merge 5 $A' \
         "A=-Ro/adopted; gh pr merge 5 '\$A'" \
         'args=(--squash --body "Adds -R support to the CLI"); gh pr merge 5 "${args[@]}"' \
         'URL=$(gh pr create --fill --repo o/plain); gh pr merge "$URL" --squash' \
         'N=$(gh pr view fix/x --repo o/plain --json number -q .number); gh pr merge "$N" --squash' \
         'BODY="- Adds -R support to the CLI"; gh pr merge 5 --squash --body "$BODY"' \
         'F=(--reporter dot); npm test -- "${F[@]}"; gh pr merge 5 --squash' 'A=--reporter; gh pr merge 5 $A' \
         'gh api -X PUT https://API.github.com/repos/o/plain/pulls/5/merge' \
         'gh pr list --json number | xargs -n1 gh pr merge --squash --body "Batch merge, tracked in o/meta#1"'; do
    out=$(hookj "$grt" "$c" "$plainr" "$workc"); rc=$?
    expect "guard: [$c] names no other repo (exit 0)" 0 "$rc" "" "$out"
done
out=$(hookj "$grt" "gh pr merge 5 -R o/plain $(printf -- '--hostname=h%d ' $(seq 70))" "$plainr" "$workc"); rc=$?
expect "guard: a merge naming more than 64 repositories or hosts blocks before comparing them" 2 "$rc" "more than 64 repositories or hosts" "$out"
out=$(hookj "$grt" 'R=o/plain; gh pr merge 5 -R $R' "$plainr" "$workc"); rc=$?
expect "guard: a \$var value blocks with the fix to name the repo literally" 2 "$rc" "naming that repository literally" "$out"
out=$(hookj "$grt" 'gh pr merge 5 -R "$(echo o/adopted)"' "$plainr" "$workc"); rc=$?
expect "guard: ...and so does a placeholder" 2 "$rc" "naming that repository literally" "$out"
out=$(hookj "$grt" 'gh pr merge 5 --squash; ls -R merge/' "$plainr" "$workc"); rc=$?
expect "guard: a path named merge/ does not make a segment a merge" 0 "$rc" "" "$out"
plainp="$tmp/plainp"
make_fixture_repo "$plainp"
git -C "$plainp" remote add origin ssh://git@ghe.example.com:2222/o/plain.git
out=$(hook "$grt" "gh pr merge 5 -R ghe.example.com/o/plain" "$plainp" "$workc"); rc=$?
expect "guard: -R <own GHE origin> exits 0 when the origin URL carries a port" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R o/plain" "$plaing" "$workc" GH_HOST=ghe.example.com); rc=$?
expect "guard: a bare -R <own repo> under a GH_HOST equal to the GHE origin host exits 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh api -X PUT https://ghe.example.com/api/v3/repos/o/plain/pulls/5/merge" "$plaing" "$workc"); rc=$?
expect "guard: a REST URL of the own GHE origin exits 0 (its host-less path is not read again)" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R o/adopted" "$plaing" "$workc" GH_HOST=ghe.example.com); rc=$?
expect "guard: a bare -R <another repo> under that GH_HOST blocks" 2 "$rc" "the merge names ghe.example.com/o/adopted" "$out"
out=$(hook "$grt" "GH_HOST=ghe.example.com GH_HOST=github.com gh pr merge 5 -R o/plain" "$plaing" "$workc"); rc=$?
expect "guard: a later GH_HOST=github.com beside the GHE origin host blocks (gh takes the last)" 2 "$rc" "the merge names GH_HOST=github.com" "$out"
out=$(hook "$grt" "gh api --hostname github.com -X PUT repos/o/plain/pulls/5/merge" "$plaing" "$workc"); rc=$?
expect "guard: --hostname github.com from a GHE origin names another host and blocks" 2 "$rc" "the merge names --hostname=github.com" "$out"
out=$(hook "$grt" "gh pr merge 5 -R github.com/o/plain" "$plaing" "$workc" GH_HOST=ghe.example.com); rc=$?
expect "guard: under a same-host GH_HOST a host-prefixed name keeps its own host" 2 "$rc" "the merge names github.com/o/plain (" "$out"
plainx="$tmp/plainx"
make_fixture_repo "$plainx"
git -C "$plainx" remote add origin x://o/adopted
out=$(hook "$grt" "gh pr merge 5 -R o/adopted" "$plainx" "$workc"); rc=$?
expect "guard: an origin URL whose path is not owner/repo is no origin (x://o/adopted names no o/adopted)" 2 "$rc" "origin: none" "$out"
# the third site: git says the run dir is no repository (a trailing cd makes the chain unprovable, so the
# adopted process cwd is consulted and the payload cwd is entered)
out=$(hook "$grt" "gh pr merge 5 -R o/adopted; cd /tmp" "$norepo" "$work"); rc=$?
expect "guard: -R <a repo> from a non-repo payload cwd with an adopted process cwd blocks" 2 "$rc" "BLOCKED" "$out"
out=$(hook "$grt" "cp -R a b; gh pr merge 5 --squash" "$plainr" "$workc"); rc=$?
expect "guard: an -R of another command (cp) is not a named repo" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash --body 'fixes https://github.com/x/y/pull/3 upstream'" "$plainr" "$workc"); rc=$?
expect "guard: a PR URL inside body text is not a named repo" 0 "$rc" "" "$out"
out=$(hook "$grt" "GH_HOST=github.com gh pr merge 5 -R o/plain" "$plainr" "$workc"); rc=$?
expect "guard: GH_HOST=github.com with the own origin still exits 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R o/plain --squash" "$plainr" "$workc"); rc=$?
expect "guard: -R <the unadopted tree's own origin> still exits 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 -R https://github.com/O/Plain.git --squash" "$plainr" "$workc"); rc=$?
expect "guard: ...however its own origin is spelled (URL, case, .git)" 0 "$rc" "" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash" "$plainr" "$plainr"); rc=$?
expect "guard: a merge with no named repo in an unadopted repo still exits 0" 0 "$rc" "" "$out"
noperl="$tmp/noperl"; mkdir -p "$noperl"
for b in bash git env cat sed tr head grep dirname mktemp rm mkdir printf basename awk python3 date sort uniq cut wc ls; do
    p=$(command -v "$b" 2>/dev/null) && ln -sf "$p" "$noperl/$b"
done
out=$(hook "$grt" "gh pr merge 5 --squash" "$plainr" "$plainr" PATH="$shim:$noperl"); rc=$?
expect "guard: without perl, a merge naming no repo in an unadopted repo still exits 0" 0 "$rc" "" "$out"
out=$(hook "$grt" "$named" "$plainr" "$workc" PATH="$shim:$noperl"); rc=$?
expect "guard: without perl, -R <another repo> is read by the tokenizer and blocks" 2 "$rc" "the merge names o/adopted" "$out"
out=$(hook "$grt" "gh pr merge 5 --squash" "$plainr" "$workc" PATH="$shim:$noperl" GH_HOST=ghe.corp); rc=$?
expect "guard: without perl, an inherited GH_HOST other than github.com blocks" 2 "$rc" "the merge names GH_HOST=ghe.corp" "$out"
git -C "$work" remote add origin https://github.com/o/work.git
git -C "$work" update-ref refs/remotes/origin/main HEAD
git -C "$work" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
# a leg that blocks (no review stamp) so that "gated" and "exited early" look different
out_plain=$(hook "$grt" "$merge" "$work" "$work" MAXINE_AGENTS_MERGE_REQUIRES='[]' MAXINE_AGENTS_MERGE_CICHECKS=off MAXINE_AGENTS_GATE_PRREQUIRES='["review-clean"]'); rc_plain=$?
out=$(hook "$grt" "$merge -R o/work" "$work" "$work" MAXINE_AGENTS_MERGE_REQUIRES='[]' MAXINE_AGENTS_MERGE_CICHECKS=off MAXINE_AGENTS_GATE_PRREQUIRES='["review-clean"]'); rc=$?
git -C "$work" remote remove origin   # also drops refs/remotes/origin/*
{ [ "$rc" -eq 2 ] && [ "$rc" -eq "$rc_plain" ] && [ "$out" = "$out_plain" ] && ! printf '%s' "$out" | grep -q 'the merge names'; }
r=$?; report "guard: -R <own origin> from the adopted checkout is gated exactly as without it (rc $rc vs $rc_plain; $(printf '%s' "$out" | head -1 | cut -c1-140))" $r

# --- a bash error before the matched-merge trap blocks, unless the text cannot spell a merge ----
# An unbound-variable error is injected, one at a time, into a COPY of the plugin: first into the
# merge scan, then into the first detector the hook calls, then into the session-adoption check.
# A merge command must block (exit 2), an ordinary one must still exit 0 and say nothing.
inject_unbound() { # inject_unbound <file> <function-name>: the function's first line reads an unset variable
    local f="$1" fn="$2"
    awk -v fn="$fn" '{ print } index($0, fn "() {") == 1 { print "    : \"$__injected_unbound\"" }' "$f" > "${f:?}.new" && mv "${f:?}.new" "$f"
}
inj_ls="ls -la"
inj_api="gh api -X PUT repos/o/r/pulls/5/merge"
inj_pr="gh pr merge 5 --squash"
# (the session-adoption check runs only for a merge in a tree with no config: that fixture. Its cases
# pin the matched-merge trap that existed before the provisional one: that injection happens after the
# provisional trap was replaced, so they are a regression pin for the older trap, not proof of the new one.)
for ifn in devloop_merge_scan devloop_is_pr_merge_cmd _grt_session_adopted; do
    # one arm per function keeps a scratch path holding a space in one piece (no word splitting)
    case "$ifn" in
        (devloop_merge_scan)       ifile=lib/merge-cmd.sh;         icwd="$work" ;;
        (devloop_is_pr_merge_cmd)  ifile=lib/merge-cmd.sh;         icwd="$work" ;;
        (_grt_session_adopted)     ifile=hooks/guard-risk-tier.sh; icwd="$plain" ;;
    esac
    icopy="$tmp/inject-$ifn"
    rm -rf "${icopy:?}"; mkdir -p "${icopy:?}"
    cp -R "$plugin_root/." "${icopy:?}/"
    inject_unbound "${icopy:?}/$ifile" "$ifn"
    ihook="${icopy:?}/hooks/guard-risk-tier.sh"
    out=$(hook "$ihook" "$inj_api" "$icwd" "$icwd"); rc=$?
    expect "injected error in $ifn: an API merge blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
    out=$(hook "$ihook" "$inj_pr" "$icwd" "$icwd"); rc=$?
    expect "injected error in $ifn: a pr merge blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
    out=$(hook "$ihook" "$inj_ls" "$icwd" "$icwd"); rc=$?
    case "$out" in *BLOCKED*) rc=99 ;; esac   # bash's own error text is expected on stderr; a block is not
    report "injected error in $ifn: ls -la exits 0 with no BLOCKED (rc $rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
done
# the provisional trap's own check runs in a subshell: an error inside it reads as "not proven" and blocks
icopy="$tmp/inject-devloop_merge_cannot_spell"
rm -rf "${icopy:?}"; mkdir -p "${icopy:?}"
cp -R "$plugin_root/." "${icopy:?}/"
inject_unbound "${icopy:?}/lib/merge-cmd.sh" devloop_merge_cannot_spell
out=$(hook "${icopy:?}/hooks/guard-risk-tier.sh" "$inj_pr --body $(printf '%05000d' 0)" "$work" "$work"); rc=$?
expect "injected error in the prefilter: a pr merge over 4096 characters blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
inject_unbound "${icopy:?}/lib/merge-cmd.sh" devloop_merge_scan
out=$(hook "${icopy:?}/hooks/guard-risk-tier.sh" "$inj_pr" "$work" "$work"); rc=$?
expect "injected error in the scan and the prefilter: a pr merge blocks" 2 "$rc" "merge-cannot-evaluate" "$out"
out=$(hook "${icopy:?}/hooks/guard-risk-tier.sh" "$inj_ls" "$work" "$work"); rc=$?
expect "injected error in the scan and the prefilter: ls -la blocks (nothing can be proven)" 2 "$rc" "merge-cannot-evaluate" "$out"
# without perl the prefilter cannot clear a command: after an injected error even ls -la blocks
out=$(hook "${tmp:?}/inject-devloop_merge_scan/hooks/guard-risk-tier.sh" "$inj_ls" "$work" "$work" PATH="$shim:$noperl"); rc=$?
expect "injected error, no perl: ls -la blocks (fail closed)" 2 "$rc" "merge-cannot-evaluate" "$out"

# a lib that cannot be sourced: a command naming gh blocks, any other command passes
for lf in pre-pr-extract command-shape; do
    lcopy="$tmp/lib-missing-$lf"
    rm -rf "${lcopy:?}"; mkdir -p "${lcopy:?}"
    cp -R "$plugin_root/." "${lcopy:?}/"
    rm -f "${lcopy:?}/lib/$lf.sh"
    out=$(hook "${lcopy:?}/hooks/check-pre-pr.sh" "gh api -X POST repos/o/r/pulls -f head=x -f base=main" "$work" "$work"); rc=$?
    expect "missing lib/$lf.sh: a REST create blocks" 2 "$rc" "lib/$lf.sh missing or unreadable" "$out"
    out=$(hook "${lcopy:?}/hooks/check-pre-pr.sh" "ls -la" "$work" "$work"); rc=$?
    lok=1; [ "$rc" -eq 0 ] && lok=0
    case "$out" in *"could not evaluate"*) lok=1 ;; esac
    report "missing lib/$lf.sh: ls -la exits 0 with no block (rc $rc)" "$lok"
done

if [ "$fail" -gt 0 ]; then
    echo "check-hook-fail-closed: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-hook-fail-closed: ok"
