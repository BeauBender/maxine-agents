#!/bin/bash
# tests/check-merge-knobs-committed.sh -- LOOP172: the knobs that judge a merge come from the default
# branch's COMMITTED .claude/maxine-agents.json, never the checkout the merge runs from.
#
# A PR branch that sets risk.gate=off, gate.prRequires=[] and risk.autoMergeCap=H in its own working
# tree (and narrows risk.highPaths) must still be judged by main's committed config:
#   1. risk-tier.sh cap / classify with DL_RISK_FROM_COMMITTED=1 read main's caps and tier criteria;
#      without it (planning, a plain shell) they read the working tree, as before.
#   2. hooks/guard-risk-tier.sh, run from the PR checkout, still enforces the review-clean leg.
#      Its tier leg judges with main's cap and high paths (the guard's DL_RISK_FROM_COMMITTED export
#      reaches risk-tier.sh); a branch's enabled:false, or its deleting the config, does not switch it
#      off; and a clone whose
#      default branch exists only as origin/<default> reads the config there, not the plugin defaults.
#   3. scripts/merge-queue.sh reads risk.gate and merge.ciChecks through devloop_committed_config and
#      classifies with DL_RISK_FROM_COMMITTED=1 (scan).
#   LOOP675: the tier leg measures a contained head from main's tip; a head the queue recorded as built on an
#      unmerged lane blocks (merge-speculative).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

rt="$plugin_root/scripts/risk-tier.sh"
grt="$plugin_root/hooks/guard-risk-tier.sh"
mq="$plugin_root/scripts/merge-queue.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-merge-knobs.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# main: the default config (cap M, risk.gate advisory, prRequires with review-clean), committed
work="$tmp/work"
make_fixture_repo "$work" '{}'
git -C "$work" commit -q -m "dev-loop config"
git -C "$work" branch -q -M main
# the PR branch: a hooks/ change (tier H by default) plus a config that weakens every judging knob
git -C "$work" checkout -q -b feat
mkdir -p "$work/hooks"
printf '#!/bin/sh\necho hi\n' > "$work/hooks/x.sh"
printf '%s\n' '{"risk":{"gate":"off","autoMergeCap":"H","unattendedCap":"H","highPaths":["nothing/*"]},"gate":{"prRequires":[]}}' > "$work/.claude/maxine-agents.json"
git -C "$work" add -A
git -C "$work" commit -q -m "weaken the knobs and touch a hook"
H=$(git -C "$work" rev-parse HEAD)

unset MAXINE_AGENTS_RISK_GATE MAXINE_AGENTS_GATE_PRREQUIRES MAXINE_AGENTS_RISK_AUTOMERGECAP MAXINE_AGENTS_RISK_UNATTENDEDCAP MAXINE_AGENTS_RISK_HIGHPATHS

# 1. risk-tier.sh
got=$(cd "$work" && DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>/dev/null)
[ "$got" = "M" ]; report "risk-tier cap at merge time reads main's committed cap (M), not the branch's H (got $got)" $?
got=$(cd "$work" && "$rt" cap 2>/dev/null)
[ "$got" = "H" ]; report "risk-tier cap outside a merge still reads the working tree (H) (got $got)" $?
v=$(cd "$work" && DL_RISK_FROM_COMMITTED=1 "$rt" classify --base main --head HEAD 2>/dev/null)
case "$v" in *"tier=H"*"cap=M merge=human"*) r=0 ;; *) r=1 ;; esac
report "classify at merge time: main's high paths and cap judge the branch (got: ${v:0:80})" $r
v=$(cd "$work" && "$rt" classify --base main --head HEAD 2>/dev/null)
case "$v" in *"cap=H merge=auto"*) r=0 ;; *) r=1 ;; esac
report "classify outside a merge: the branch's own knobs, as before (got: ${v:0:80})" $r

# 2. guard-risk-tier.sh run from the PR checkout: risk.gate=off and prRequires=[] in the working
#    tree must not skip the review-clean leg
payload=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$H" "$work")
out=$(printf '%s' "$payload" | (cd "$work" && env -u DL_RISK_FROM_COMMITTED /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"review panel"*|*"review-not-clean"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a branch's risk.gate=off / prRequires=[] does not skip the review-clean leg (rc $rc; ${out:0:100})" $?
# ...while an env override (the user's own shell) still wins, as documented
out=$(printf '%s' "$payload" | (cd "$work" && env MAXINE_AGENTS_RISK_GATE=off /bin/bash "$grt") 2>&1); rc=$?
[ "$rc" -eq 0 ]; report "guard: MAXINE_AGENTS_RISK_GATE=off from the user's environment still applies (rc $rc)" $?

# 2b. the tier leg under the guard's own DL_RISK_FROM_COMMITTED export: with the review and merge
#     legs waived from the environment, main's committed cap M (not the branch's H) and main's
#     high paths (not the branch's narrowed list) decide -- the inherited flag reaches risk-tier.sh
legs_off="MAXINE_AGENTS_GATE_PRREQUIRES=[] MAXINE_AGENTS_MERGE_REQUIRES=[] MAXINE_AGENTS_MERGE_CICHECKS=off"
# shellcheck disable=SC2086 # $legs_off is a list of env assignments
out=$(printf '%s' "$payload" | (cd "$work" && env -u DL_RISK_FROM_COMMITTED $legs_off MAXINE_AGENTS_RISK_GATE=block /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=tier-cap"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: the tier leg judges with main's cap and high paths, not the branch's (rc $rc; ${out:0:100})" $?

# 2c. a PR branch that says enabled:false about itself, checked out where the merge runs, is still
#     gated: the default branch decides whether dev-loop applies
git -C "$work" checkout -q -b feat-off
printf '%s\n' '{"enabled":false}' > "$work/.claude/maxine-agents.json"
git -C "$work" commit -q -am "switch dev-loop off on the branch"
H2=$(git -C "$work" rev-parse HEAD)
payload2=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$H2" "$work")
out=$(printf '%s' "$payload2" | (cd "$work" && /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"review panel"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a branch's enabled:false does not switch the merge guard off (rc $rc; ${out:0:100})" $?
git -C "$work" checkout -q feat

# 2c'. a PR branch that DELETES the config, checked out where the merge runs, is still gated (the
#      git-free pre-check finds no config; a merge-shaped payload asks the committed config)
git -C "$work" checkout -q -b feat-rm feat
git -C "$work" rm -q .claude/maxine-agents.json
git -C "$work" commit -q -m "delete the dev-loop config on the branch"
H4=$(git -C "$work" rev-parse HEAD)
payload4=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$H4" "$work")
out=$(printf '%s' "$payload4" | (cd "$work" && /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"review panel"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a branch that deletes the config does not switch the merge guard off (rc $rc; ${out:0:100})" $?
# ...whatever the spelling of gh: the tokenizer, not a substring test, decides it is a merge
payload5=$(printf '{"tool_input":{"command":"g'"''"'h pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$H4" "$work")
out=$(printf '%s' "$payload5" | (cd "$work" && /bin/bash "$grt") 2>&1); rc=$?
[ "$rc" -eq 2 ]; report "guard: ...a quote-split g''h pr merge on that branch is gated too (rc $rc; ${out:0:80})" $?
out=$(printf '{"tool_input":{"command":"ls -la"},"cwd":"%s"}' "$work" | (cd "$work" && /bin/bash "$grt") 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ -z "$out" ]; }; report "guard: ...while a non-merge command there still exits silently (rc $rc)" $?

# 2c''. (LOOP165 review) a repository NESTED in the adopted tree is not "not ours" just because the
#       root's working-tree config is gone: it has no default branch of its own to ask, so the
#       enclosing root's committed config must still govern it (the base gated all of these by path)
ghoff="$tmp/ghoff"
mkdir -p "$ghoff" "$work/sub"
printf '#!/bin/sh\nexit 1\n' > "$ghoff/gh"
chmod +x "$ghoff/gh"
make_fixture_repo "$work/nested"
git init -q --separate-git-dir "$tmp/submod.gitdir" "$work/submod"
git -C "$work/submod" config user.email test@example.com
git -C "$work/submod" config user.name "Devloop Test"
: > "$work/submod/f"
git -C "$work/submod" add f
git -C "$work/submod" commit -q -m "submodule-like repo"
M_R="gh pr merge 5 -R o/r --squash --match-head-commit $H4"
M_N="gh pr merge 5 --squash --match-head-commit $H4"
# nest_guard <label> <want-needle-or-empty> <command> <payload-cwd>: blocked (rc 2), naming the nesting
nest_guard() {
    local o c
    o=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$3" "$4" | (cd "$work" && env PATH="$ghoff:$PATH" /bin/bash "$grt") 2>&1); c=$?
    if [ -n "$2" ]; then
        case "$o" in *"$2"*) [ "$c" -eq 2 ]; report "$1 (rc $c; ${o:0:110})" $? ;; *) report "$1 (rc $c, wants [$2]; ${o:0:110})" 1 ;; esac
    else
        [ "$c" -eq 2 ]; report "$1 (rc $c; ${o:0:110})" $?
    fi
}
nest_msg="nested under $work"
nest_guard "guard: a cd into a nested repo (-R) is gated though the root's config is deleted" "$nest_msg" "cd $work/nested && $M_R" "$work"
nest_guard "guard: ...without -R" "$nest_msg" "cd $work/nested && $M_N" "$work"
nest_guard "guard: ...a gitfile-backed submodule" "$nest_msg" "cd $work/submod && $M_R" "$work"
nest_guard "guard: ...a relative cd" "$nest_msg" "cd nested && $M_R" "$work"
nest_guard "guard: ...the payload cwd inside the nested repo, no cd" "$nest_msg" "$M_R" "$work/nested"
mkdir -p "$work/nested/.claude"
printf '{"enabled":false}' > "$work/nested/.claude/maxine-agents.json"
nest_guard "guard: ...a planted enabled:false in the nested repo changes nothing" "$nest_msg" "cd $work/nested && $M_R" "$work"
rm -rf "${work:?}/nested/.claude"
# control: a plain subdirectory of the adopted tree is the root's own and keeps its normal gating
nest_guard "guard: (control) a plain subdirectory of the root stays gated by the root" "" "cd $work/sub && $M_R" "$work"
git -C "$work" checkout -q feat
# control: with the working-tree config PRESENT, a nested repo / submodule is the on-switch's ambiguity block
nest_guard "guard: (control) config present: a nested repo blocks as ambiguous" "could not evaluate (judge the on-switch)" "cd $work/nested && $M_R" "$work"
nest_guard "guard: (control) config present: a submodule blocks as ambiguous" "could not evaluate (judge the on-switch)" "cd $work/submod && $M_R" "$work"
rm -rf "${work:?}/nested" "${work:?}/submod" "${work:?}/sub" "${tmp:?}/submod.gitdir"

# 2c'''. (LOOP178) the committed read tells "the default branch positively has no config" (an
#        unadopted repo: not ours) from "git could not answer" (an adopted tree whose checkout deleted
#        or disabled the config, under a git that fails: BLOCKED, never silently ungated). Git is asked
#        about the TREE (rev-parse / ls-tree / cat-file), never its message: no wording decides "absent".
#        Faults are injected with a PATH-shimmed git that fails (stderr $FAIL_GIT_MSG, default a fork
#        failure; exit 128) whenever its argv contains $FAIL_GIT_ON -- in the directory $FAIL_GIT_PWD
#        only, when that is set; all but the first such call when $FAIL_GIT_SKIP_FIRST names a marker
#        file (LOOP230) -- and logs every call to $GIT_CALL_LOG when that is set.
real_git=$(command -v git)
gshim="$tmp/gitshim"
mkdir -p "$gshim"
cat > "$gshim/git" <<EOF
#!/bin/bash
[ -z "\${GIT_CALL_LOG:-}" ] || echo "\$*" >> "\$GIT_CALL_LOG"
if [ -n "\${FAIL_GIT_ON:-}" ] && { [ -z "\${FAIL_GIT_PWD:-}" ] || [ "\$PWD" = "\$FAIL_GIT_PWD" ]; }; then
    case " \$* " in
        *"\$FAIL_GIT_ON"*)
            # FAIL_GIT_SKIP_FIRST=<marker file>: the first matching call goes through (and creates it), later ones fail
            if [ -n "\${FAIL_GIT_SKIP_FIRST:-}" ] && [ ! -e "\$FAIL_GIT_SKIP_FIRST" ]; then
                : > "\$FAIL_GIT_SKIP_FIRST"
            else
                echo "\${FAIL_GIT_MSG:-fatal: cannot fork: Resource temporarily unavailable}" >&2; exit "\${FAIL_GIT_RC:-128}"
            fi ;;
    esac
fi
exec "$real_git" "\$@"
EOF
chmod +x "$gshim/git"
# gitfault <label> <want-rc> <needle-or-empty (empty: silent)> <command> <payload-cwd> <process-cwd> [env...]
gitfault() {
    local label="$1" want="$2" needle="$3" cmd="$4" pcwd="$5" pdir="$6" o c ok=0
    shift 6
    o=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$cmd" "$pcwd" | (cd "$pdir" && env PATH="$gshim:$PATH" "$@" /bin/bash "$grt") 2>&1); c=$?
    [ "$c" -eq "$want" ] || ok=1
    if [ -n "$needle" ]; then
        case "$o" in *"$needle"*) ;; *) ok=1 ;; esac
    else
        [ -z "$o" ] || ok=1
    fi
    report "$label (rc $c, wants $want${needle:+ [$needle]}; ${o:0:120})" "$ok"
}
m4="gh pr merge --squash --match-head-commit $H4"
m2="gh pr merge --squash --match-head-commit $H2"
rc_msg="could not evaluate (read the committed config)"
rs_msg="could not evaluate (resolve the default branch)"   # LOOP190: the default-branch lookup is its own step
# (a) adopted (config committed on main), the checkout deleted it, and git fails: blocked, naming the read
git -C "$work" checkout -q feat-rm
gitfault "guard: (a) config deleted in the checkout + a failing ls-tree blocks, quoting git" 2 "$rc_msg: fatal: cannot fork" "$m4" "$work" "$work" FAIL_GIT_ON=" ls-tree "
gitfault "guard: (a) ...a failing cat-file of the config blob blocks too" 2 "$rc_msg: fatal: cannot fork" "$m4" "$work" "$work" FAIL_GIT_ON=" cat-file "
# (LOOP190: the first rev-parse --verify is now the default-branch lookup's, so the step named is the resolve)
gitfault "guard: (a) ...a rev-parse --verify that cannot fork (the first committed call) is not 'no such ref'" 2 "$rs_msg: fatal: cannot fork" "$m4" "$work" "$work" FAIL_GIT_ON="rev-parse --verify"
# ...the quoted line is the failure, not a leading warning: line
gitfault "guard: (a) ...a warning: line before the fatal: is not what gets quoted" 2 "$rc_msg: fatal: cannot fork" "$m4" "$work" "$work" FAIL_GIT_ON=" ls-tree " FAIL_GIT_MSG="warning: unable to access a thing
fatal: cannot fork: Resource temporarily unavailable"
# ...the unreadable-command branch (a payload that merely mentions a merge) makes the same read
out=$(printf '{"tool_input":{"command":""},"cwd":"%s","description":"gh pr merge"}' "$work" | (cd "$work" && env PATH="$gshim:$PATH" FAIL_GIT_ON=" ls-tree " /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"$rc_msg"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: ...and so does a merge-mentioning payload with no readable command (rc $rc; ${out:0:100})" $?
# (b) the same tree with a healthy git is gated as before
gitfault "guard: (b) the same tree under a healthy git is gated by the committed config" 2 "review panel" "$m4" "$work" "$work"
# (e) the checkout says enabled:false (the branch disables itself): the default branch decides, and a git
#     that cannot read it blocks exactly like the no-config branch
git -C "$work" checkout -q feat-off
gitfault "guard: (e) a branch's enabled:false + a failing ls-tree blocks, not exit 0" 2 "$rc_msg: fatal: cannot fork" "$m2" "$work" "$work" FAIL_GIT_ON=" ls-tree "
gitfault "guard: (e) ...and under a healthy git the default branch still gates it" 2 "review panel" "$m2" "$work" "$work"
# (f) a repository nested in that adopted root asks the ENCLOSING root's committed config too: a git that
#     cannot read the root's blocks (the nested repo's own read is healthy: it positively has no config)
git -C "$work" checkout -q feat-rm
make_fixture_repo "$work/nested"
gitfault "guard: (f) a nested repo under an adopted root whose committed read fails blocks" 2 "$rc_msg" "cd $work/nested && $M_N" "$work" "$work" FAIL_GIT_ON=" ls-tree " FAIL_GIT_PWD="$work"
gitfault "guard: (f) ...a healthy git there still names the nesting" 2 "$nest_msg" "cd $work/nested && $M_N" "$work" "$work"
rm -rf "${work:?}/nested"
# (f') git's discovery stop BELOW an adopted root (a mount point; here the suite-safe surrogate, a
#      GIT_CEILING_DIRECTORIES ceiling) says "not a git repository" for a directory that IS inside the adopted
#      root: that is not "no config" -- the root's .git is right above. Blocked, like the jurisdiction path.
mkdir -p "$work/sub"
gitfault "guard: (f') a cwd below a discovery ceiling inside an adopted root is not 'no config': blocked" 2 "$rc_msg: git says $work/sub is not a repository" "$m4" "$work/sub" "$work/sub" GIT_CEILING_DIRECTORIES="$work"
gitfault "guard: (f') ...control: from the root itself the same tree is gated by the committed config" 2 "review panel" "$m4" "$work" "$work" GIT_CEILING_DIRECTORIES="$work"
gitfault "guard: (f') ...control: with no ceiling, the subdirectory is the root's own and is gated" 2 "review panel" "$m4" "$work/sub" "$work/sub"
rm -rf "${work:?}/sub"
# the pathspec environment knobs make a bare `ls-tree -- <path>` die: the read must not inherit them
gitfault "guard: (f') GIT_GLOB_PATHSPECS in the hook's environment does not block every merge: still gated by the config" 2 "review panel" "$m4" "$work" "$work" GIT_GLOB_PATHSPECS=1
git -C "$work" checkout -q feat
# (c) a git that REFUSES the repository for ownership answers "no": an unadopted repo is never blocked
#     by it (LOOP164's named adversary) -- but a git that merely fails (cannot fork) cannot answer, and
#     fails closed even here (deliberate: it cannot be told apart from the adopted tree of (a))
unad="$tmp/unadopted"
make_fixture_repo "$unad"
git -C "$unad" branch -q -M main
git -C "$unad" update-ref refs/remotes/origin/main main
dubious="fatal: detected dubious ownership in repository at '$unad'"
# fired <label> <call-log> <grep-pattern>: the shim saw (so refused) a call of that shape -- proves a rc-0 pin
# passed BECAUSE the refusal was answered "no", not because the read never ran
fired() {
    local n
    n=$(grep -c -e "$3" "$2" 2>/dev/null)
    [ "${n:-0}" -ge 1 ]; report "$1 (matching git calls: ${n:-0})" $?
}
dlog="$tmp/dubious-calls.log"
: > "$dlog"
gitfault "guard: (c) an unadopted repo under a git that refuses every call for ownership exits 0, silently" 0 "" "$m4" "$unad" "$unad" FAIL_GIT_ON=" " FAIL_GIT_MSG="$dubious" GIT_CALL_LOG="$dlog"
fired "guard: (c) ...the refusal fired: the committed read reached (and was refused at) its ref lookup" "$dlog" '^rev-parse --verify -q refs/'
: > "$dlog"
gitfault "guard: (c) ...also when only rev-parse refuses" 0 "" "$m4" "$unad" "$unad" FAIL_GIT_ON="rev-parse" FAIL_GIT_MSG="$dubious" GIT_CALL_LOG="$dlog"
fired "guard: (c) ...the refusal fired there too" "$dlog" '^rev-parse --verify -q refs/'
gitfault "guard: (c) ...but a git that fails every call with 'cannot fork' fails closed, even unadopted" 2 "$rs_msg: fatal: cannot fork" "$m4" "$unad" "$unad" FAIL_GIT_ON=" "
gitfault "guard: (c) ...and an unadopted repo whose rev-parse answers but ls-tree fails is blocked (deliberate)" 2 "$rc_msg: fatal: cannot fork" "$m4" "$unad" "$unad" FAIL_GIT_ON=" ls-tree "
# (d) a default branch that POSITIVELY has no config file (once adopted, the config since deleted on
#     main, nothing on disk) is not ours: its tree has no entry, exit 0
gone="$tmp/gone"
make_fixture_repo "$gone" '{}'
git -C "$gone" commit -q -m "adopt dev-loop"
git -C "$gone" branch -q -M main
git -C "$gone" rm -q .claude/maxine-agents.json
git -C "$gone" commit -q -m "drop the dev-loop config"
git -C "$gone" update-ref refs/remotes/origin/main main
gitfault "guard: (d) a default branch whose committed tree has no config exits 0, silently" 0 "" "$m4" "$gone" "$gone"

# (g)-(k) a default branch whose objects git cannot read, or whose config entry is not a file, is "git could
#     not answer" (rc 2), never "positively absent". mk_defbranch builds a repo whose checkout (branch `del`, at
#     the initial commit) has no config anywhere and whose `main` is a PARENTLESS commit that carries it, so
#     an object of main can be dropped without breaking the checkout's own history.
mk_defbranch() { # mk_defbranch <dir> <file|empty|symlink> -- sets DB_TREE DB_COMMIT DB_BLOB
    local d="$1" kind="$2"
    case "$kind" in
        empty) make_fixture_repo "$d" '' ;;
        *) make_fixture_repo "$d" '{}' ;;
    esac
    if [ "$kind" = "symlink" ]; then
        rm -f "$d/.claude/maxine-agents.json"
        ln -s elsewhere.json "$d/.claude/maxine-agents.json"
        git -C "$d" add .claude/maxine-agents.json
    fi
    DB_TREE=$(git -C "$d" write-tree)
    DB_COMMIT=$(git -C "$d" commit-tree "$DB_TREE" -m "default branch tip")
    DB_BLOB=$(git -C "$d" rev-parse "$DB_COMMIT:.claude/maxine-agents.json")
    git -C "$d" checkout -q -b del
    git -C "$d" rm -q -f --cached .claude/maxine-agents.json
    rm -f "$d/.claude/maxine-agents.json"
    git -C "$d" update-ref refs/heads/main "$DB_COMMIT"
}
drop_obj() { rm -f "$1/.git/objects/${2%${2#??}}/${2#??}"; }
mk_defbranch "$tmp/db-ok" file
gitfault "guard: (g0) control: a parentless default-branch tip carrying the config gates the config-less checkout" 2 "BLOCKED" "$m4" "$tmp/db-ok" "$tmp/db-ok"
out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$m4" "$tmp/db-ok" | (cd "$tmp/db-ok" && env PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"$rc_msg"*) r=1 ;; *) r=0 ;; esac
report "guard: (g0) ...and it is judged by that config, not a committed-read failure (rc $rc)" $r
mk_defbranch "$tmp/db-tree" file
drop_obj "$tmp/db-tree" "$DB_TREE"
gitfault "guard: (g) a missing ROOT TREE on the default branch is 'could not answer', not 'absent'" 2 "$rc_msg" "$m4" "$tmp/db-tree" "$tmp/db-tree"
mk_defbranch "$tmp/db-commit" file
drop_obj "$tmp/db-commit" "$DB_COMMIT"
gitfault "guard: (h) a default-branch tip commit object that is missing is 'could not answer', not 'no such ref'" 2 "$rc_msg" "$m4" "$tmp/db-commit" "$tmp/db-commit"
mk_defbranch "$tmp/db-blob" file
drop_obj "$tmp/db-blob" "$DB_BLOB"
gitfault "guard: (i) a missing config BLOB (the tree lists it) is 'could not answer'" 2 "$rc_msg" "$m4" "$tmp/db-blob" "$tmp/db-blob"
mk_defbranch "$tmp/db-link" symlink
gitfault "guard: (j) a config that is a committed SYMLINK on the default branch is unusable: blocked, naming it" 2 "$rc_msg: refs/" "$m4" "$tmp/db-link" "$tmp/db-link"
mk_defbranch "$tmp/db-empty" empty
out=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$m4" "$tmp/db-empty" | (cd "$tmp/db-empty" && env PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"$rc_msg"*) r=1 ;; *BLOCKED*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: (k) an EMPTY committed config is present (as to the on-switch): the checkout is gated, not 'no config' (rc $rc; ${out:0:90})" $?
rm -rf "${tmp:?}/db-ok" "${tmp:?}/db-tree" "${tmp:?}/db-commit" "${tmp:?}/db-blob" "${tmp:?}/db-link" "${tmp:?}/db-empty"

# 2d. a clone whose default branch exists only as origin/<default>: the committed config comes
#     from the remote-tracking ref, never the (weaker) plugin defaults
strict="$tmp/strict"
make_fixture_repo "$strict" '{"risk":{"gate":"block","autoMergeCap":"L"}}'
git -C "$strict" commit -q -m "strict dev-loop config"
git -C "$strict" branch -q -M main
git -C "$strict" update-ref refs/remotes/origin/main main
git -C "$strict" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$strict" checkout -q -b feat
mkdir -p "$strict/hooks"
printf '#!/bin/sh\necho hi\n' > "$strict/hooks/x.sh"
git -C "$strict" add -A && git -C "$strict" commit -q -m "touch a hook"
git -C "$strict" branch -q -D main
H3=$(git -C "$strict" rev-parse HEAD)
payload3=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$H3" "$strict")
# shellcheck disable=SC2086
out=$(printf '%s' "$payload3" | (cd "$strict" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"auto-merge cap L"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: with no local main, origin/main's committed risk.gate=block and cap L still apply (rc $rc; ${out:0:100})" $?

# 2d'. (LOOP178) ...and with the working-tree config PRESENT (so the on-switch never touches the committed
#      read) a committed read that then fails must not fall to the plugin defaults: the same tree that
#      judges a hook change at cap L above would be judged advisory / cap M. The guard probes once before
#      its first knob read and blocks.
m3="gh pr merge --squash --match-head-commit $H3"
# shellcheck disable=SC2086
gitfault "guard: (2d') a failing ls-tree before the knob reads blocks instead of judging by the plugin defaults" 2 "$rc_msg" "$m3" "$strict" "$strict" $legs_off FAIL_GIT_ON=" ls-tree "
# shellcheck disable=SC2086
gitfault "guard: (2d') ...and so does a failing cat-file of the blob" 2 "$rc_msg" "$m3" "$strict" "$strict" $legs_off FAIL_GIT_ON=" cat-file "
# shellcheck disable=SC2086
gitfault "guard: (2d') ...while a healthy git keeps judging it at cap L" 2 "auto-merge cap L" "$m3" "$strict" "$strict" $legs_off
# the memo behind it, on the library: ONE successful read serves every later devloop_committed_config call in
# the process (they run in $( ) subshells, which inherit it), so a later transient failure cannot swap the
# committed value for the default; without the memo (the control) the same failure does exactly that
memo_script='. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
[ "${MEMO:-}" != 1 ] || _DL_COMMITTED_MEMO=1
_devloop_committed_json
export FAIL_GIT_ON=" "     # EVERY later git call fails: shim-independent of which git commands the read uses
a=$(devloop_committed_config risk.gate advisory)
b=$(devloop_committed_config risk.autoMergeCap M)
printf "%s %s" "$a" "$b"'
got=$(cd "$strict" && env PATH="$gshim:$PATH" MEMO=1 /bin/bash -c "$memo_script" _ "$plugin_root" 2>/dev/null)
[ "$got" = "block L" ]; report "lib: a memoized committed read serves later knob reads through a later git failure (got: $got)" $?
got=$(cd "$strict" && env PATH="$gshim:$PATH" /bin/bash -c "$memo_script" _ "$plugin_root" 2>/dev/null)
[ "$got" = "advisory M" ]; report "lib: (control) without the memo the same failure falls to the plugin defaults (got: $got)" $?
calls="$tmp/memo-calls.log"
: > "$calls"
env PATH="$gshim:$PATH" MEMO=1 GIT_CALL_LOG="$calls" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
_DL_COMMITTED_MEMO=1; cd "$2" || exit 1
_devloop_committed_json; _devloop_committed_json; devloop_committed_enabled; devloop_committed_config risk.gate x >/dev/null' _ "$plugin_root" "$strict"
n=$(grep -c '^ls-tree ' "$calls" 2>/dev/null)
[ "$n" = "1" ]; report "lib: four committed reads in one memoized process make exactly one ls-tree call (got $n)" $?
# a directory that is no repository at all is positively "no config" (git's own discovery answer), rc 1
mkdir -p "$tmp/not-a-repo"
got=$(cd "$tmp/not-a-repo" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
_devloop_committed_json; echo "rc=$? err=${DL_COMMITTED_ERR:-}"' _ "$plugin_root" 2>/dev/null)
[ "$got" = "rc=1 err=" ]; report "lib: a directory that is no git repository answers rc 1, not 'git could not answer' (got: $got)" $?

# 2e. a stale LOCAL default branch (the loop only fetches into refs/remotes): origin/main is ahead
#     and carries a stricter config -- the newer ref judges, not the stale local one
stale="$tmp/stale"
make_fixture_repo "$stale" '{}'
git -C "$stale" commit -q -m "default config"
git -C "$stale" branch -q -M main
git -C "$stale" checkout -q -b upstream-tip
printf '%s\n' '{"risk":{"gate":"block","autoMergeCap":"L"}}' > "$stale/.claude/maxine-agents.json"
git -C "$stale" commit -q -am "stricter config lands upstream"
git -C "$stale" update-ref refs/remotes/origin/main HEAD
git -C "$stale" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$stale" checkout -q -b feat2 refs/remotes/origin/main
git -C "$stale" branch -q -D upstream-tip
mkdir -p "$stale/hooks"
printf '#!/bin/sh\necho hi\n' > "$stale/hooks/x.sh"
git -C "$stale" add -A && git -C "$stale" commit -q -m "touch a hook"
H5=$(git -C "$stale" rev-parse HEAD)
payload6=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$H5" "$stale")
# shellcheck disable=SC2086
out=$(printf '%s' "$payload6" | (cd "$stale" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"auto-merge cap L"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a stale local main does not outrank a newer origin/main's stricter config (rc $rc; ${out:0:100})" $?
# ...and a local main AHEAD of origin (an unpushed config change) is what judges
ahead="$tmp/ahead"
make_fixture_repo "$ahead" '{}'
git -C "$ahead" commit -q -m "default config"
git -C "$ahead" branch -q -M main
git -C "$ahead" update-ref refs/remotes/origin/main main
git -C "$ahead" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
printf '%s\n' '{"risk":{"autoMergeCap":"L"}}' > "$ahead/.claude/maxine-agents.json"
git -C "$ahead" commit -q -am "local, unpushed: cap L"
got=$(cd "$ahead" && DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>/dev/null)
[ "$got" = "L" ]; report "risk-tier: a local main ahead of origin/main is the committed config read (cap $got)" $?

# 2e'. (LOOP178) the ref SELECTION above never reads a refused ref as "no such ref" or a failing
#      merge-base / diff as "not an ancestor" / "no change": a git that cannot answer there would let an
#      OLDER readable ref's config judge the merge. Healthy controls judge at cap L (the newer config).
ahead2="$tmp/ahead2"
make_fixture_repo "$ahead2" '{}'
git -C "$ahead2" commit -q -m "default config"
git -C "$ahead2" branch -q -M main
git -C "$ahead2" update-ref refs/remotes/origin/main main
git -C "$ahead2" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
printf '%s\n' '{"risk":{"gate":"block","autoMergeCap":"L"}}' > "$ahead2/.claude/maxine-agents.json"
git -C "$ahead2" commit -q -am "local, unpushed: gate block, cap L"
git -C "$ahead2" checkout -q -b feat3
mkdir -p "$ahead2/hooks"
printf '#!/bin/sh\necho hi\n' > "$ahead2/hooks/x.sh"
git -C "$ahead2" add -A && git -C "$ahead2" commit -q -m "touch a hook"
H6=$(git -C "$ahead2" rev-parse HEAD)
m5="gh pr merge --squash --match-head-commit $H5"
m6="gh pr merge --squash --match-head-commit $H6"
# shellcheck disable=SC2086
gitfault "guard: (2e') control: origin/main ahead with the stricter config judges at cap L" 2 "auto-merge cap L" "$m5" "$stale" "$stale" $legs_off
# shellcheck disable=SC2086
gitfault "guard: (2e') a refused origin/main (the newer ref) is 'could not answer', not 'no such ref' judged by the stale local config" 2 "$rs_msg: fatal: cannot fork" "$m5" "$stale" "$stale" $legs_off FAIL_GIT_ON="refs/remotes/origin/main"
# shellcheck disable=SC2086
gitfault "guard: (2e') a failing merge-base --is-ancestor is not 'not an ancestor'" 2 "$rc_msg: fatal: cannot fork" "$m5" "$stale" "$stale" $legs_off FAIL_GIT_ON="merge-base --is-ancestor"
# shellcheck disable=SC2086
gitfault "guard: (2e') control: a local main ahead of origin judges at cap L" 2 "auto-merge cap L" "$m6" "$ahead2" "$ahead2" $legs_off
# shellcheck disable=SC2086
gitfault "guard: (2e') a refused local main is 'could not answer', not a missing ref that hands the verdict to origin's older config" 2 "$rc_msg: fatal: cannot fork" "$m6" "$ahead2" "$ahead2" $legs_off FAIL_GIT_ON="refs/heads/main"

# ...and a local main that DIVERGED from origin only by commits that leave the config alone (the
# shared-memory hook keeps unpushed `memory: sync` commits there) still reads origin's newer config
div="$tmp/diverged"
make_fixture_repo "$div" '{}'
git -C "$div" commit -q -m "default config"
git -C "$div" branch -q -M main
git -C "$div" checkout -q -b up
printf '%s\n' '{"risk":{"autoMergeCap":"L"}}' > "$div/.claude/maxine-agents.json"
git -C "$div" commit -q -am "upstream: cap L"
git -C "$div" update-ref refs/remotes/origin/main HEAD
git -C "$div" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$div" checkout -q main
git -C "$div" branch -q -D up
mkdir -p "$div/.claude/memory"
printf 'note\n' > "$div/.claude/memory/x.md"
git -C "$div" add -A && git -C "$div" commit -q -m "memory: sync"
got=$(cd "$div" && DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>/dev/null)
[ "$got" = "L" ]; report "risk-tier: a local main diverged only by memory commits reads origin's newer config (cap $got)" $?
# (LOOP178) the diverged branch of the selection: merge-base and diff failures are 'could not answer' too
libread() { # libread <dir> [env...] -- the committed read as the library answers it: rc, error, json
    local d="$1"
    shift
    (cd "$d" && env PATH="$gshim:$PATH" "$@" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
_devloop_committed_json; r=$?; echo "rc=$r err=${DL_COMMITTED_ERR:-} json=${_DL_COMMITTED_JSON:-}"' _ "$plugin_root" 2>/dev/null)
}
got=$(libread "$div")
case "$got" in "rc=0 err= json="*'"autoMergeCap":"L"'*) r=0 ;; *) r=1 ;; esac
report "lib: (control) the diverged-by-memory-commits main reads origin's cap L through the diff probe (got: ${got:0:90})" $r
got=$(libread "$div" FAIL_GIT_ON=" diff ")
case "$got" in "rc=2 err=fatal: cannot fork"*) r=0 ;; *) r=1 ;; esac
report "lib: a failing diff in the diverged probe is rc 2, not 'no change' (got: ${got:0:90})" $r
got=$(libread "$div" FAIL_GIT_ON="merge-base refs/")
case "$got" in "rc=2 err=fatal: cannot fork"*) r=0 ;; *) r=1 ;; esac
report "lib: a failing merge-base <a> <b> in the diverged probe is rc 2 (got: ${got:0:90})" $r
# a refused ref lookup with ONLY a warning: line on stderr (a broken ref) is not "no such ref" either
got=$(libread "$strict" FAIL_GIT_ON="rev-parse --verify -q refs/" FAIL_GIT_RC=1 FAIL_GIT_MSG="warning: ignoring broken ref refs/remotes/origin/main")
case "$got" in "rc=2 err=warning: ignoring broken ref"*) r=0 ;; *) r=1 ;; esac
report "lib: rc 1 with only a warning: line on stderr is 'could not answer', not 'no such ref' (got: ${got:0:90})" $r
# the pathspec environment knobs make ls-tree die ("pathspec magic not supported"): the read must not inherit them
got=$(libread "$strict" GIT_GLOB_PATHSPECS=1 GIT_ICASE_PATHSPECS=1)
case "$got" in "rc=0 err= json="*'"autoMergeCap":"L"'*) r=0 ;; *) r=1 ;; esac
report "lib: GIT_GLOB_PATHSPECS / GIT_ICASE_PATHSPECS in the environment do not break the committed read (got: ${got:0:90})" $r

# ...whereas a diverged local main whose own commits changed the config keeps its own
printf '%s\n' '{"risk":{"autoMergeCap":"H"}}' > "$div/.claude/maxine-agents.json"
git -C "$div" commit -q -am "local, unpushed: cap H"
got=$(cd "$div" && DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>/dev/null)
[ "$got" = "H" ]; report "risk-tier: a diverged local main with its own config change reads that change (cap $got)" $?

# 2g. the doc-only globs behind the review-stamp grace, and pullMode.default (which picks the cap),
#     come from the committed config at merge time too
dg="$tmp/docglobs"
make_fixture_repo "$dg" '{"risk":{"autoMergeCap":"L","unattendedCap":"H"}}'
git -C "$dg" commit -q -m "main: cap L, unattended cap H, pull mode off by default"
git -C "$dg" branch -q -M main
git -C "$dg" checkout -q -b feat
mkdir -p "$dg/hooks"
printf '#!/bin/sh\necho hi\n' > "$dg/hooks/x.sh"
printf '%s\n' '{"risk":{"autoMergeCap":"L","unattendedCap":"H"},"gate":{"docOnlyGlobs":["*"]},"pullMode":{"default":"on"}}' > "$dg/.claude/maxine-agents.json"
git -C "$dg" add -A && git -C "$dg" commit -q -m "widen doc-only globs, default pull mode on"
first=$(cd "$dg" && DL_RISK_FROM_COMMITTED=1 /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_first_non_doc_path main HEAD' _ "$plugin_root")
[ -n "$first" ]; report "doc-only at merge time: a branch's docOnlyGlobs [\"*\"] does not make its code doc-only (first non-doc: ${first:-none})" $?
first=$(cd "$dg" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_first_non_doc_path main HEAD' _ "$plugin_root")
[ -z "$first" ]; report "doc-only outside a merge still reads the working tree (first non-doc: ${first:-none})" $?
got=$(cd "$dg" && DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>/dev/null)
[ "$got" = "L" ]; report "risk-tier at merge time: a branch's pullMode.default=on does not pick the unattended cap (cap $got)" $?

# 2f. an unadopted repo is never blocked by a merge-mentioning payload without a command
plain="$tmp/plain"
make_fixture_repo "$plain"
out=$(printf '{"tool_input":{"command":""},"cwd":"%s","description":"gh pr merge"}' "$plain" | (cd "$plain" && /bin/bash "$grt") 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ -z "$out" ]; }; report "guard: an unadopted repo with an unreadable merge-mentioning payload exits silently (rc $rc)" $?

# 3. merge-queue.sh reads the judging knobs from committed config (scan)
left=$(grep -nE 'devloop_config (risk\.gate|merge\.ci)' "$mq" || true)
[ -z "$left" ]; report "merge-queue reads risk.gate / merge.ci* only through devloop_committed_config${left:+ (left: $left)}" $?
grep -q 'DL_RISK_FROM_COMMITTED=1 "$_mq_dir/risk-tier.sh" classify' "$mq"; report "merge-queue classifies with DL_RISK_FROM_COMMITTED=1" $?
left=$(grep -nE 'devloop_config (risk\.gate|gate\.prRequires)' "$grt" || true)
[ -z "$left" ]; report "guard-risk-tier reads risk.gate / gate.prRequires only through devloop_committed_config${left:+ (left: $left)}" $?

# LOOP191: the committed-config read counts a ref only when that EXACT ref exists. With origin's
# refs never fetched, rev-parse resolves "refs/remotes/origin/main" to a local branch or tag of that
# literal name -- the PR head, whose own config would then be the "committed" one
for kind in branch tag; do
    k191="$tmp/k191-$kind"; kr191="$tmp/k191-$kind-remote.git"
    git init -q --bare "$kr191"
    make_fixture_repo "$k191" '{"gate":{"merge":"good-suite"}}'
    git -C "$k191" add -A && git -C "$k191" commit -q -m "main: the committed gate"
    git -C "$k191" branch -q -M main
    git -C "$k191" remote add origin "$kr191"
    git -C "$k191" checkout -q -b pr
    printf '{"gate":{"merge":"true"}}\n' > "$k191/.claude/maxine-agents.json"
    git -C "$k191" commit -q -am "pr: its own gate"
    if [ "$kind" = branch ]; then git -C "$k191" branch -q refs/remotes/origin/main pr; else git -C "$k191" tag refs/remotes/origin/main pr; fi
    got=$(cd "$k191" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
devloop_committed_config gate.merge none' _ "$plugin_root" 2>/dev/null)
    [ "$got" = "good-suite" ]; report "lib: a local $kind named refs/remotes/origin/main at the PR head is not the committed config (got: $got) (LOOP191)" $?
done

# ...and when the real refs/remotes/origin/main DOES exist beside a literal-named branch or tag, the
# name is ambiguous: the exact remote ref must still count (it is the newer config here; the local
# main is stale), never read as "no such ref"
for kind in branch tag; do
    k191b="$tmp/k191b-$kind"; kr191b="$tmp/k191b-$kind-remote.git"
    git init -q --bare "$kr191b"
    make_fixture_repo "$k191b" '{"gate":{"merge":"good-suite"}}'
    git -C "$k191b" branch -q -M main
    git -C "$k191b" add -A && git -C "$k191b" commit -q -m "main: the committed gate"
    git -C "$k191b" remote add origin "$kr191b"
    git -C "$k191b" push -q origin main 2>/dev/null; git -C "$k191b" fetch -q origin 2>/dev/null
    git -C "$k191b" checkout -q -b pr
    printf '{"gate":{"merge":"true"}}\n' > "$k191b/.claude/maxine-agents.json"
    git -C "$k191b" commit -q -am "pr: its own gate"
    git -C "$k191b" branch -q -f main main~1      # local main stale: from before the config
    if [ "$kind" = branch ]; then git -C "$k191b" branch -q refs/remotes/origin/main pr; else git -C "$k191b" tag refs/remotes/origin/main pr; fi
    got=$(cd "$k191b" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
devloop_committed_config gate.merge none' _ "$plugin_root" 2>/dev/null)
    [ "$got" = "good-suite" ]; report "lib: a local $kind named refs/remotes/origin/main BESIDE the real one leaves origin's committed config in force (got: $got) (LOOP191)" $?
done

# (LOOP176) layer 3 at merge time: the plugin's defaults.json comes from the default branch's COMMITTED copy
# when the plugin root lies inside the repository -- a PR branch editing it cannot change its own tier
d176="$tmp/d176"
make_fixture_repo "$d176" '{}'
mkdir -p "$d176/plugins/maxine-agents" "$d176/plugins/x/bin"
printf 'plugin\n' > "$d176/plugins/maxine-agents/README"
printf '%s\n' '{"risk":{"mediumPaths":["scripts/*","*/bin/*"],"marker":"main-committed"}}' > "$d176/plugins/maxine-agents/defaults.json"
git -C "$d176" add -A && git -C "$d176" commit -q -m "main: the plugin vendored with its defaults"
git -C "$d176" branch -q -M main
git -C "$d176" checkout -q -b feat
printf '%s\n' '{"risk":{"mediumPaths":["scripts/*"],"marker":"branch-edit"}}' > "$d176/plugins/maxine-agents/defaults.json"
printf '#!/bin/sh\necho hi\n' > "$d176/plugins/x/bin/gh"
git -C "$d176" add -A && git -C "$d176" commit -q -m "branch: drop the */bin/* glob from defaults.json and touch a bin file"
d176_lib() {   # d176_lib <plugin-root> <command...>: run devloop_committed_config in $d176 against that plugin root
    local root="$1"; shift
    (cd "$d176" && env -u MAXINE_AGENTS_RISK_MARKER -u MAXINE_AGENTS_RISK_MEDIUMPATHS CLAUDE_PLUGIN_ROOT="$root" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
shift; devloop_committed_config "$@"' _ "$plugin_root" "$@" 2>/dev/null)
}
# case 2: the committed defaults are read when the plugin root is inside the repository
got=$(d176_lib "$d176/plugins/maxine-agents" risk.marker none)
[ "$got" = "main-committed" ]; report "lib: plugin root inside the repo -> layer 3 is main's committed defaults.json, not the branch's working tree (got: $got) (LOOP176)" $?
# ...and an UNCOMMITTED edit of the working-tree copy does not move it either
printf '%s\n' '{"risk":{"marker":"worktree-dirty","onlyInWorktree":"leak"}}' > "$d176/plugins/maxine-agents/defaults.json"
got=$(d176_lib "$d176/plugins/maxine-agents" risk.marker none)
[ "$got" = "main-committed" ]; report "lib: an uncommitted working-tree edit of defaults.json is not read at merge time (got: $got) (LOOP176)" $?
# ...a key the committed defaults lack is the caller's fallback, not the working tree's value
got=$(d176_lib "$d176/plugins/maxine-agents" risk.onlyInWorktree none)
[ "$got" = "none" ]; report "lib: a key absent from the committed defaults answers the fallback (got: $got) (LOOP176)" $?
git -C "$d176" checkout -q -- plugins/maxine-agents/defaults.json
# ...while a plugin root OUTSIDE the repository (an installed plugin) keeps the on-disk read
inst176="$tmp/installed176"; mkdir -p "$inst176"
printf '%s\n' '{"risk":{"marker":"installed-on-disk"}}' > "$inst176/defaults.json"
got=$(d176_lib "$inst176" risk.marker none)
[ "$got" = "installed-on-disk" ]; report "lib: a plugin root outside the repo keeps the on-disk defaults.json (got: $got) (LOOP176)" $?
# case 1: a PR branch that drops a mediumPaths glob from defaults.json does not change its own classification
v=$(cd "$d176" && env -u MAXINE_AGENTS_RISK_MEDIUMPATHS -u MAXINE_AGENTS_RISK_HIGHPATHS CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" DL_RISK_FROM_COMMITTED=1 "$rt" classify --base main --head HEAD 2>/dev/null)
case "$v" in *"medium-path(plugins/x/bin/gh)"*) r=0 ;; *) r=1 ;; esac
report "classify at merge time: the branch's dropped */bin/* glob still classifies its bin file (main's committed defaults) (got: ${v:0:120}) (LOOP176)" $r
v=$(cd "$d176" && env -u MAXINE_AGENTS_RISK_MEDIUMPATHS -u MAXINE_AGENTS_RISK_HIGHPATHS CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" "$rt" classify --base main --head HEAD 2>/dev/null)
case "$v" in *"medium-path(plugins/x/bin/gh)"*) r=1 ;; *) r=0 ;; esac
report "classify outside a merge: the branch's own defaults.json, as before (got: ${v:0:120}) (LOOP176)" $r
# the shipped criteria are themselves H
case " $(cd "$d176" && CLAUDE_PLUGIN_ROOT="$plugin_root" env -u MAXINE_AGENTS_RISK_HIGHPATHS /bin/bash -c '. "$1/lib/config.sh"; devloop_config risk.highPaths' _ "$plugin_root" 2>/dev/null) " in
    *'"*/defaults.json"'*) r=0 ;; *) r=1 ;; esac
report "defaults: */defaults.json is in the shipped risk.highPaths (LOOP176)" $r

# (LOOP176 rework) B1: a git that cannot answer for the committed defaults.json is "cannot classify" (exit 2), never
# "no criteria" (empty lists classified an H change tier=L). Faults are injected only on the defaults path.
git -C "$d176" checkout -q -b hchange main
mkdir -p "$d176/hooks"; printf '#!/bin/sh\n' > "$d176/hooks/y.sh"
printf '%s\n' '{"risk":{"highPaths":["hooks/*"],"mediumPaths":["scripts/*"],"marker":"main-committed"}}' > "$d176/plugins/maxine-agents/defaults.json"
git -C "$d176" add -A && git -C "$d176" commit -q -m "main2: high paths in the committed defaults"
git -C "$d176" branch -q -f main hchange
git -C "$d176" checkout -q -b hpr
printf '#!/bin/sh\necho 2\n' > "$d176/hooks/y.sh"
git -C "$d176" commit -q -am "pr: touch a hook"
rt176() {   # rt176 <env...> -- classify main..HEAD at merge time in the fixture
    (cd "$d176" && env -u MAXINE_AGENTS_RISK_MEDIUMPATHS -u MAXINE_AGENTS_RISK_HIGHPATHS CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" DL_RISK_FROM_COMMITTED=1 "$@" "$rt" classify --base main --head HEAD 2>&1)
}
v=$(rt176 PATH="$PATH"); case "$v" in *"tier=H"*) r=0 ;; *) r=1 ;; esac
report "classify (control): main's committed high paths make the hook change H (got: ${v:0:80}) (LOOP176)" $r
v=$(rt176 PATH="$gshim:$PATH" FAIL_GIT_ON="plugins/maxine-agents/defaults.json"); rc=$?
case "$v" in *"tier=L"*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }; report "classify: an ls-tree that fails on the defaults path is exit 2, never tier=L (rc $rc; ${v:0:100}) (LOOP176)" $?
v=$(rt176 PATH="$gshim:$PATH" FAIL_GIT_ON="--show-toplevel" FAIL_GIT_PWD="$d176/plugins/maxine-agents"); rc=$?
case "$v" in *"tier=L"*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }; report "classify: a failing rev-parse --show-toplevel for the plugin root is exit 2, not an on-disk read (rc $rc; ${v:0:100}) (LOOP176)" $?
# a symlink / non-file entry for defaults.json on the default branch cannot be read either
d176l="$tmp/d176l"; make_fixture_repo "$d176l" '{}'
mkdir -p "$d176l/plugins/maxine-agents"; ln -s /etc/hostname "$d176l/plugins/maxine-agents/defaults.json"; printf 'p\n' > "$d176l/plugins/maxine-agents/README"
git -C "$d176l" add -A && git -C "$d176l" commit -q -m "main: defaults.json is a symlink"; git -C "$d176l" branch -q -M main
git -C "$d176l" checkout -q -b pr; mkdir -p "$d176l/hooks"; printf 'x\n' > "$d176l/hooks/z.sh"; git -C "$d176l" add -A; git -C "$d176l" commit -q -m "pr"
v=$(cd "$d176l" && env CLAUDE_PLUGIN_ROOT="$d176l/plugins/maxine-agents" DL_RISK_FROM_COMMITTED=1 "$rt" classify --base main --head HEAD 2>&1); rc=$?
case "$v" in *"tier=L"*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }; report "classify: a symlinked defaults.json on main is exit 2, never tier=L (rc $rc; ${v:0:100}) (LOOP176)" $?
# the library contract: strict -> rc 2 and no output; the plain call keeps reading the on-disk file (pre-LOOP176 behaviour)
strict_script='. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; shift
devloop_committed_config_strict "$@"; echo "rc=$?"'
got=$(cd "$d176" && env PATH="$gshim:$PATH" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" /bin/bash -c "$strict_script" _ "$plugin_root" risk.marker none 2>/dev/null)
[ "$got" = "rc=2" ]; report "lib: devloop_committed_config_strict prints nothing and returns 2 when layer 3 cannot be read (got: $got) (LOOP176)" $?
got=$(cd "$d176" && env PATH="$gshim:$PATH" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; shift
devloop_committed_config "$@"' _ "$plugin_root" risk.mediumPaths none 2>/dev/null)
case "$got" in *scripts*) r=0 ;; *) r=1 ;; esac
report "lib: the plain devloop_committed_config keeps its pre-LOOP176 on-disk answer when git fails (got: $got) (LOOP176)" $r
# the memo covers the plugin resolution and the layer-3 blob: a later git failure cannot flip a probed answer
got=$(cd "$d176" && env PATH="$gshim:$PATH" CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; shift
_DL_COMMITTED_MEMO=1; devloop_committed_defaults_check || echo probe-failed
export FAIL_GIT_ON=" "
a=$(devloop_committed_config_strict risk.highPaths none); echo "rc=$? $a"' _ "$plugin_root" 2>/dev/null)
case "$got" in "rc=0 "*hooks*) r=0 ;; *) r=1 ;; esac
report "lib: a memoized layer-3 probe serves later strict reads through a later git failure (got: ${got:0:60}) (LOOP176)" $r

# I1: a PR that DELETES the plugin's defaults.json is still judged by the committed copy
git -C "$d176" checkout -q -b delpr main
git -C "$d176" rm -q plugins/maxine-agents/defaults.json
git -C "$d176" commit -q -m "pr: delete defaults.json"
got=$(d176_lib "$d176/plugins/maxine-agents" risk.marker none)
[ "$got" = "main-committed" ]; r=$?
report "lib: a branch that deletes defaults.json is judged by main's committed copy (got: ${got:0:50}) (LOOP176)" $r
# I2: cwd in a LINKED worktree, plugin root in the main checkout: the same repository, so the committed copy
git -C "$d176" checkout -q hpr
git -C "$d176" worktree add -q -b wtb "$tmp/d176wt" main >/dev/null 2>&1
printf '%s\n' '{"risk":{"marker":"wt-dirty"}}' > "$d176/plugins/maxine-agents/defaults.json"
got=$(cd "$tmp/d176wt" && env CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; shift
devloop_committed_config "$@"' _ "$plugin_root" risk.marker none 2>/dev/null)
[ "$got" = "main-committed" ]; report "lib: cwd in a linked worktree, plugin root in the main checkout -> the committed defaults, not the main checkout's file (got: $got) (LOOP176)" $?
got=$(cd "$tmp/d176wt" && env CLAUDE_PLUGIN_ROOT="$d176/plugins/maxine-agents" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; shift
devloop_committed_config "$@"' _ "$plugin_root" risk.highPaths none 2>/dev/null)
case "$got" in *hooks*) r=0 ;; *) r=1 ;; esac
report "lib: ...and a key the committed defaults carry is read from them there (got: ${got:0:50}) (LOOP176)" $r
git -C "$d176" checkout -q -- plugins/maxine-agents/defaults.json
# Security I2: a plugin directory whose name git would C-quote (non-ASCII, a double quote) still reads as present
d176q="$tmp/d176q"; make_fixture_repo "$d176q" '{}'
qdir="$d176q/plugins/pl\"ügins"
mkdir -p "$qdir"; printf '%s\n' '{"risk":{"marker":"main-committed"}}' > "$qdir/defaults.json"
git -C "$d176q" add -A && git -C "$d176q" commit -q -m "main: a quoted-name plugin dir"; git -C "$d176q" branch -q -M main
git -C "$d176q" checkout -q -b pr; printf '%s\n' '{"risk":{"marker":"branch-edit"}}' > "$qdir/defaults.json"; git -C "$d176q" commit -q -am "pr: edit"
got=$(cd "$d176q" && env CLAUDE_PLUGIN_ROOT="$qdir" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; shift
devloop_committed_config "$@"' _ "$plugin_root" risk.marker none 2>/dev/null)
[ "$got" = "main-committed" ]; report "lib: a plugin dir with a non-ASCII name and a double quote is read from the committed tree, not read as absent (got: $got) (LOOP176)" $?

# (LOOP230) the guard probes LAYER 3 once too. In d230 the committed .claude/maxine-agents.json sets no judging knob, so
# risk.gate / gate.prRequires / merge.requires come from the plugin's defaults.json, vendored inside the repository
# (the plugin root is the checkout, as in consumer #0): main commits risk.gate=block and cap L; the PR branch's own
# copy says risk.gate=off. Each knob read runs in a $( ) subshell, so without a top-level probe a git failure on the
# defaults path fell back to the ON-DISK copy -- the branch's off -- and the guard exited 0.
d230="$tmp/d230"
make_fixture_repo "$d230" '{}'
mkdir -p "$d230/plugins/maxine-agents"
sed -e 's/"gate": "advisory"/"gate": "block"/' -e 's/"autoMergeCap": "M"/"autoMergeCap": "L"/' \
    "$plugin_root/defaults.json" > "$d230/plugins/maxine-agents/defaults.json"
git -C "$d230" add -A && git -C "$d230" commit -q -m "main: the plugin vendored, risk.gate block and cap L in its defaults"
git -C "$d230" branch -q -M main
git -C "$d230" checkout -q -b pr
sed -e 's/"gate": "block"/"gate": "off"/' "$d230/plugins/maxine-agents/defaults.json" > "$tmp/d230-defaults.json"
cat "$tmp/d230-defaults.json" > "$d230/plugins/maxine-agents/defaults.json"
mkdir -p "$d230/hooks"; printf '#!/bin/sh\necho hi\n' > "$d230/hooks/x.sh"
git -C "$d230" add -A && git -C "$d230" commit -q -m "pr: risk.gate off in the branch's defaults.json, and touch a hook"
H230=$(git -C "$d230" rev-parse HEAD)
m230="gh pr merge --squash --match-head-commit $H230"
d230_env="CLAUDE_PLUGIN_ROOT=$d230/plugins/maxine-agents"
grep -q '"gate": "off"' "$d230/plugins/maxine-agents/defaults.json"; report "guard: (LOOP230 fixture) the branch's on-disk defaults.json says risk.gate off" $?
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) a git that fails only on the defaults.json ls-tree blocks, never reads the branch's risk.gate=off" 2 "could not evaluate (read the committed defaults.json): fatal: cannot fork" "$m230" "$d230" "$d230" $legs_off $d230_env FAIL_GIT_ON="plugins/maxine-agents/defaults.json"
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) ...and so does a failing rev-parse --show-toplevel for the plugin root" 2 "could not evaluate (read the committed defaults.json)" "$m230" "$d230" "$d230" $legs_off $d230_env FAIL_GIT_ON="--show-toplevel" FAIL_GIT_PWD="$d230/plugins/maxine-agents"
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) a healthy git judges by main's committed defaults: risk.gate block, cap L" 2 "auto-merge cap L" "$m230" "$d230" "$d230" $legs_off $d230_env
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) (control) MAXINE_AGENTS_RISK_GATE=off from the user's environment still applies" 0 "" "$m230" "$d230" "$d230" $legs_off $d230_env MAXINE_AGENTS_RISK_GATE=off
# the memo holds: every later knob read (risk.gate, merge.requires, merge.ciChecks, gate.merge, gate.test -- each in
# its own subshell) is served by the ONE top-level probe. The merge legs block (no origin to fetch) before the tier
# leg, so risk-tier.sh never runs and every logged call is the guard's own.
calls230="$tmp/calls230.log"
: > "$calls230"
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) with only the review leg waived the merge legs judge (main-current cannot fetch)" 2 "reason=merge-fetch-failed" "$m230" "$d230" "$d230" $d230_env MAXINE_AGENTS_GATE_PRREQUIRES=[] GIT_CALL_LOG="$calls230"
n=$(grep -c '^ls-tree .* -- plugins/maxine-agents/defaults.json$' "$calls230" 2>/dev/null)
[ "$n" = "1" ]; report "guard: (LOOP230) ...five layer-3 knob reads make exactly one defaults.json ls-tree (got $n)" $?
n=$(grep -c '^ls-tree .* -- .claude/maxine-agents.json$' "$calls230" 2>/dev/null)
[ "$n" = "1" ]; report "guard: (LOOP230) ...and exactly one .claude/maxine-agents.json ls-tree (got $n)" $?
# the tree the merge RUNS in is probed again (the memo is keyed by directory): an unprovable chain (a trailing cd) from
# an unadopted payload cwd is judged by the adopted process cwd (d230), then the guard enters the payload cwd (w230)
# and reads its knobs there -- a failing ls-tree in w230 must block, not fall to the plugin defaults
w230="$tmp/w230"; make_fixture_repo "$w230"; HW=$(git -C "$w230" rev-parse HEAD)
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) the tree the merge runs in is probed again: a failing ls-tree there blocks" 2 "could not evaluate (read the committed config): fatal: cannot fork" "gh pr merge --squash --match-head-commit $HW; cd $tmp" "$w230" "$d230" $d230_env FAIL_GIT_ON=" ls-tree " FAIL_GIT_PWD="$w230"

# (LOOP230 review) the review leg's doc-only grace. The guard runs scripts/review-stamp.sh check as its own process,
# which does not inherit the guard's memo, and the doc-only knobs (gate.docOnlyGlobs / docOnlyExclude) come from layer
# 3 here. A PR head that widens its own on-disk docOnlyGlobs to "*" must not inherit an older stamp when a later
# committed defaults.json read fails: under DL_RISK_FROM_COMMITTED=1 the reads are strict and probed once, and a git
# that cannot answer refuses the grace.
rs="$plugin_root/scripts/review-stamp.sh"
d230d="$tmp/d230d"
make_fixture_repo "$d230d" '{}'
mkdir -p "$d230d/plugins/maxine-agents" "$d230d/src"
cat "$plugin_root/defaults.json" > "$d230d/plugins/maxine-agents/defaults.json"
printf 'code v1\n' > "$d230d/src/a.c"
git -C "$d230d" add -A && git -C "$d230d" commit -q -m "main: config, vendored plugin defaults, code"
git -C "$d230d" branch -q -M main
git -C "$d230d" checkout -q -b pr
printf 'doc\n' > "$d230d/README.md"
git -C "$d230d" add -A && git -C "$d230d" commit -q -m "pr: a doc"
S230=$(git -C "$d230d" rev-parse HEAD)
printf 'code v2 (unreviewed)\n' > "$d230d/src/a.c"
sed -e 's#"docs/\*",#"*", "docs/*",#' "$d230d/plugins/maxine-agents/defaults.json" > "$tmp/d230d-defaults.json"
cat "$tmp/d230d-defaults.json" > "$d230d/plugins/maxine-agents/defaults.json"
git -C "$d230d" add -A && git -C "$d230d" commit -q -m "pr: unreviewed code, and docOnlyGlobs widened to * in the branch's defaults.json"
H230d=$(git -C "$d230d" rev-parse HEAD)
git -C "$d230d" checkout -q -b pr-doc "$S230"
mkdir -p "$d230d/docs"; printf 'more doc\n' > "$d230d/docs/x.md"
git -C "$d230d" add -A && git -C "$d230d" commit -q -m "pr-doc: a doc-only follow-up"
D230d=$(git -C "$d230d" rev-parse HEAD)
git -C "$d230d" checkout -q pr
grep -q '"\*", "docs/\*"' "$d230d/plugins/maxine-agents/defaults.json"; report "review-stamp: (LOOP230 fixture) the branch's on-disk docOnlyGlobs holds \"*\"" $?
R230="$tmp/rep230"; mkdir -p "$R230"
for p in correctness security spec; do
    printf '## review-%s -- LOOP1 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\nCounted: 0 notes total, 0 unproven observations dropped\n' "$p" "${S230:0:7}" > "$R230/$p.md"
done
(cd "$d230d" && CLAUDE_PLUGIN_ROOT="$d230d/plugins/maxine-agents" "$rs" write --head "$S230" --base main --pass correctness="$R230/correctness.md" --pass security="$R230/security.md" --pass spec="$R230/spec.md" >/dev/null 2>&1)
[ -f "$d230d/.claude/.pr-checks/review-$S230.json" ]; report "review-stamp: (LOOP230 fixture) a clean stamp exists for the doc commit" $?
# rs230 <head> <env...> -- review-stamp.sh check at merge time in d230d, through the shim
rs230() {
    local h="$1"; shift
    (cd "$d230d" && env PATH="$gshim:$PATH" CLAUDE_PLUGIN_ROOT="$d230d/plugins/maxine-agents" DL_RISK_FROM_COMMITTED=1 "$@" "$rs" check --head "$h" --base refs/heads/main 2>&1)
}
out=$(rs230 "$H230d"); rc=$?
case "$out" in *"not a doc-only ancestor"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 1 ] && [ "$r" -eq 0 ]; }; report "review-stamp: (LOOP230) healthy git: main's committed docOnlyGlobs judge, the unreviewed head gets no grace (rc $rc; ${out:0:100})" $?
out=$(rs230 "$H230d" FAIL_GIT_ON="plugins/maxine-agents/defaults.json"); rc=$?
case "$out" in *"committed doc-only config could not be read"*"fatal: cannot fork"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 1 ] && [ "$r" -eq 0 ]; }; report "review-stamp: (LOOP230) a failing defaults.json ls-tree refuses the grace, never reads the branch's \"*\" (rc $rc; ${out:0:140})" $?
rm -f "$tmp/skip230"
out=$(rs230 "$H230d" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" FAIL_GIT_SKIP_FIRST="$tmp/skip230"); rc=$?
case "$out" in *"review-clean"*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 1 ] && [ "$r" -eq 0 ]; }; report "review-stamp: (LOOP230) first defaults read healthy, later ones failing: still no grace (rc $rc; ${out:0:100})" $?
rm -f "$tmp/skip230"
out=$(rs230 "$D230d" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" FAIL_GIT_SKIP_FIRST="$tmp/skip230"); rc=$?
case "$out" in *"review-clean"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "review-stamp: (LOOP230) ...while a doc-only head keeps its grace through the same later failures: one probe, memoized (rc $rc; ${out:0:100})" $?
out=$(cd "$d230d" && env CLAUDE_PLUGIN_ROOT="$d230d/plugins/maxine-agents" PATH="$gshim:$PATH" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" "$rs" check --head "$H230d" --base refs/heads/main 2>&1); rc=$?
case "$out" in *"review-clean"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "review-stamp: (LOOP230) (control) outside a merge the working tree's knobs judge, as before (rc $rc; ${out:0:100})" $?
# end to end through the guard: its own probe makes the first defaults read; every later one (the review-stamp
# child's) fails. The review leg must not pass on the branch's "*".
m230d="gh pr merge --squash --match-head-commit $H230d"
rm -f "$tmp/skip230"
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) a transient defaults.json failure in the review-stamp child does not grant the doc-only grace" 2 "reason=review-not-clean" "$m230d" "$d230d" "$d230d" CLAUDE_PLUGIN_ROOT="$d230d/plugins/maxine-agents" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" FAIL_GIT_SKIP_FIRST="$tmp/skip230"
# the memo cannot be planted from the environment: an exported cache "hit" naming d230 with a risk.gate=off config
# is dropped at guard start, so the committed read runs (and its failure blocks); served, it would say risk.gate=off
# shellcheck disable=SC2086
gitfault "guard: (LOOP230) an inherited memo cache is never served as a hit" 2 "could not evaluate (read the committed config)" "$m230" "$d230" "$d230" $legs_off $d230_env _DL_COMMITTED_MEMO=1 _DL_COMMITTED_CACHE_KEY="$d230" _DL_COMMITTED_CACHE_RC=0 _DL_COMMITTED_CACHE_JSON='{"risk":{"gate":"off"}}' _DL_COMMITTED_CACHE_NOREPO= _DL_COMMITTED_CACHE_SEL1=refs/heads/main _DL_COMMITTED_CACHE_SEL2=refs/remotes/origin/main FAIL_GIT_ON="-- .claude/maxine-agents.json"
got=$(cd "$d230d" && env _DL_COMMITTED_MEMO=1 _DL_COMMITTED_CACHE_KEY=x _DL_DEFS_CACHE_KEY=y _DL_PDIR_CACHE_KEY=z _DL_COMMITTED_CACHE_SEL1=w /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"
devloop_committed_memo_reset; echo "[${_DL_COMMITTED_MEMO-u}${_DL_COMMITTED_CACHE_KEY-u}${_DL_DEFS_CACHE_KEY-u}${_DL_PDIR_CACHE_KEY-u}${_DL_COMMITTED_CACHE_SEL1-u}]"' _ "$plugin_root" 2>/dev/null)
[ "$got" = "[uuuuu]" ]; report "lib: (LOOP230) devloop_committed_memo_reset drops the flag and every cache key (got: $got)" $?
# (LOOP231) the scripts a merge runs DIRECTLY (merge-queue runs review-stamp.sh and risk-tier.sh) reset the memo too:
# a planted layer-2 cache (keyed by $PWD; every _DL_COMMITTED_CACHE_* set, NOREPO included) is never served as a hit
out=$(cd "$d230d" && env DL_RISK_FROM_COMMITTED=1 CLAUDE_PLUGIN_ROOT="$d230d/plugins/maxine-agents" _DL_COMMITTED_CACHE_KEY="$d230d" _DL_COMMITTED_CACHE_RC=0 _DL_COMMITTED_CACHE_NOREPO= _DL_COMMITTED_CACHE_JSON='{"gate":{"docOnlyGlobs":["*"]}}' _DL_COMMITTED_CACHE_SEL1=refs/heads/main _DL_COMMITTED_CACHE_SEL2=refs/remotes/origin/main "$rs" check --head "$H230d" --base refs/heads/main 2>&1); rc=$?
case "$out" in *"review-clean"*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 1 ] && [ "$r" -eq 0 ]; }; report "review-stamp: (LOOP230) an inherited memo cache is never served as a hit (rc $rc; ${out:0:100})" $?
# risk-tier.sh: main's committed defaults.json in d230 caps at L; a planted cache whose config says cap H, if served,
# would classify the PR's hook change cap=H merge=auto
out=$(cd "$d230" && env DL_RISK_FROM_COMMITTED=1 CLAUDE_PLUGIN_ROOT="$d230/plugins/maxine-agents" _DL_COMMITTED_CACHE_KEY="$d230" _DL_COMMITTED_CACHE_RC=0 _DL_COMMITTED_CACHE_NOREPO= _DL_COMMITTED_CACHE_JSON='{"risk":{"autoMergeCap":"H","unattendedCap":"H"}}' _DL_COMMITTED_CACHE_SEL1=refs/heads/main _DL_COMMITTED_CACHE_SEL2=refs/remotes/origin/main "$rt" classify --base refs/heads/main --head "$H230" 2>&1); rc=$?
case "$out" in *"tier=H "*" cap=L "*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "risk-tier: (LOOP231) an inherited memo cache is never served as a hit: main's committed cap L judges (rc $rc; ${out:0:100})" $?
# LOOP230 (review): the strict doc-only read itself. The amend union-replay backstop is the caller this
# protects: with the committed defaults.json read failing, the branch's widened "*" must never judge.
got=$(cd "$d230d" && env PATH="$gshim:$PATH" CLAUDE_PLUGIN_ROOT="$d230d/plugins/maxine-agents" FAIL_GIT_ON="plugins/maxine-agents/defaults.json" DL_RISK_FROM_COMMITTED=1 /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_first_non_doc_path "$2" "$3"' _ "$plugin_root" main "$H230d" 2>/dev/null)
[ "$got" = "(doc-only config unreadable)" ]; report "doc-only: (LOOP230) a failing committed defaults.json read at merge time refuses, never reads the branch's \"*\" (got: $got)" $?

# LOOP184 (#309): risk-tier.sh's own process probes layer 2 (the repo's committed .claude/maxine-agents.json), not only layer 3. A
# git whose ls-tree of the config fails from inside risk-tier.sh used to fall through to the plugin defaults (cap M, no
# secret pattern): a committed cap L read as M, a committed ZZCORP_ pattern as "no secret". The shim fails only the
# config's ls-tree (FAIL_GIT_ON), so the defaults.json read still answers: only layer 2 is dark.
d184="$tmp/d184"
make_fixture_repo "$d184" '{"risk":{"autoMergeCap":"L","unattendedCap":"L","secretPatterns":["ZZCORP_[0-9]{8}"]}}'
git -C "$d184" commit -q -m "main: committed cap L and a secret pattern"
git -C "$d184" branch -q -M main
git -C "$d184" checkout -q -b pr
mkdir -p "$d184/src"
printf 'cfg_id = ZZCORP_12345678\n' > "$d184/src/app.cfg"
git -C "$d184" add src/app.cfg && git -C "$d184" commit -q -m "pr: add a line the committed pattern matches"
rt184() {   # rt184 <env...> -- classify main..HEAD at merge time in the fixture
    (cd "$d184" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u MAXINE_AGENTS_RISK_SECRETPATTERNS DL_RISK_FROM_COMMITTED=1 "$@" "$rt" classify --base main --head HEAD 2>&1)
}
v=$(rt184 PATH="$PATH"); rc=$?
case "$v" in *"cap=L merge=human"*"secrets=1"*"secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP184 control) a healthy git holds the committed ZZCORP_ line under the committed cap L (rc $rc; ${v:0:140})" $?
v=$(rt184 PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json"); rc=$?
case "$v" in *"tier="*|*"merge="*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP184) a failing config ls-tree is exit 2, never judged by the defaults (cap M, no secret pattern) (rc $rc; ${v:0:140})" $?
case "$v" in *"committed config could not be read"*) r=0 ;; *) r=1 ;; esac
report "classify: (LOOP184) ...and says the committed config could not be read (${v:0:140})" $r
for sub in cap "allows L"; do
    # shellcheck disable=SC2086
    v=$(cd "$d184" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP DL_RISK_FROM_COMMITTED=1 PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json" "$rt" $sub 2>&1); rc=$?
    [ "$rc" -eq 2 ] && [ "$v" != "M" ]; report "risk-tier $sub: (LOOP184) a failing config ls-tree is exit 2, not the default cap (rc $rc; ${v:0:100})" $?
done
# the same fault with the secret allow list: a committed secretAllowPaths:[] must not read as the defaults' list
d184b="$tmp/d184b"
make_fixture_repo "$d184b" '{"risk":{"secretAllowPaths":[]}}'
git -C "$d184b" commit -q -m "main: no secret allow paths"; git -C "$d184b" branch -q -M main
git -C "$d184b" checkout -q -b pr; mkdir -p "$d184b/docs"
printf 'key = AKIAABCDEFGHIJKLMNOP\n' > "$d184b/docs/notes.md"
git -C "$d184b" add docs/notes.md && git -C "$d184b" commit -q -m "pr: a key in a doc"
v=$(cd "$d184b" && env DL_RISK_FROM_COMMITTED=1 "$rt" classify --base main --head HEAD 2>&1); rc=$?
case "$v" in *"secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP184 control) a committed secretAllowPaths:[] holds an AWS key in docs/notes.md (rc $rc; ${v:0:140})" $?
v=$(cd "$d184b" && env DL_RISK_FROM_COMMITTED=1 PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json" "$rt" classify --base main --head HEAD 2>&1); rc=$?
[ "$rc" -eq 2 ]; report "classify: (LOOP184) ...and a failing config ls-tree there is exit 2, not the defaults' allow list (rc $rc; ${v:0:140})" $?
# the library contract: strict -> rc 2 with no output when layer 2 cannot be read; the plain call keeps the defaults
got=$(cd "$d184" && env PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; devloop_committed_config_strict risk.autoMergeCap M; echo "rc=$?"' _ "$plugin_root" 2>/dev/null)
[ "$got" = "rc=2" ]; report "lib: (LOOP184) devloop_committed_config_strict prints nothing and returns 2 when layer 2 cannot be read (got: $got)" $?
got=$(cd "$d184" && env PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; devloop_committed_config risk.autoMergeCap X' _ "$plugin_root" 2>/dev/null)
[ "$got" = "M" ]; report "lib: (LOOP184) the non-strict read still answers the defaults when layer 2 cannot be read (got: $got)" $?

# LOOP184 (#309, N1): the strict layer-2 read reaches lib/doc-only.sh too. At merge time a git that cannot read the
# repo's committed .claude/maxine-agents.json refuses the doc-only grace, never judges with the plugin defaults' globs.
# The plugin root is this checkout's (outside the fixture: layer 3 is the on-disk file), so only the layer-2 refusal
# stands between the failure and the defaults' globs.
got=$(cd "$d230d" && env PATH="$gshim:$PATH" CLAUDE_PLUGIN_ROOT="$plugin_root" FAIL_GIT_ON=".claude/maxine-agents.json" DL_RISK_FROM_COMMITTED=1 /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_first_non_doc_path "$2" "$3"' _ "$plugin_root" main "$H230d" 2>/dev/null)
[ "$got" = "(doc-only config unreadable)" ]; report "doc-only: (LOOP184/LOOP232) a failing committed config (layer 2) read at merge time refuses the grace (got: $got)" $?

# LOOP232 (#404): the cap choice at merge time. Main commits pullMode.default=on, autoMergeCap=H and unattendedCap=L, so
# its merges are judged by the unattended cap L. A PR that commits .claude/.pull-mode saying "off" (git add -f defeats
# the .gitignore line) must not switch itself to the looser cap H: the state file is read from the MAIN worktree only,
# trusted only when git does not track it there, and a tracked one makes the stricter of the two caps judge.
p232="$tmp/p232"
make_fixture_repo "$p232" '{"risk":{"autoMergeCap":"H","unattendedCap":"L"},"pullMode":{"default":"on"}}'
printf '.claude/.pull-mode\n' > "$p232/.gitignore"
git -C "$p232" add .gitignore && git -C "$p232" commit -q -m "main: pull mode on by default, unattended cap L, auto-merge cap H"
git -C "$p232" branch -q -M main
git -C "$p232" checkout -q -b pr
mkdir -p "$p232/hooks"; printf '#!/bin/sh\necho hi\n' > "$p232/hooks/x.sh"
git -C "$p232" add hooks/x.sh && git -C "$p232" commit -q -m "pr: touch a hook (tier H)"
git -C "$p232" checkout -q -b pr-pm
printf 'off\n' > "$p232/.claude/.pull-mode"
git -C "$p232" add -f .claude/.pull-mode && git -C "$p232" commit -q -m "pr: commit a pull-mode state file saying off"
git -C "$p232" checkout -q -b pm-only main
printf 'off\n' > "$p232/.claude/.pull-mode"
git -C "$p232" add -f .claude/.pull-mode && git -C "$p232" commit -q -m "pm-only: only the state file"
git -C "$p232" checkout -q pr
# rt232 <dir> <args...> -- risk-tier.sh at merge time in <dir>, no inherited risk knob
rt232() {
    local d="$1"; shift
    (cd "$d" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u MAXINE_AGENTS_PULLMODE_DEFAULT -u _MAXINE_AGENTS_ROOT_CACHE DL_RISK_FROM_COMMITTED=1 "$rt" "$@" 2>&1)
}
v=$(rt232 "$p232" classify --base main --head HEAD); rc=$?
case "$v" in *"tier=H "*" cap=L merge=human"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232 control) no state file: main's pullMode.default=on picks the unattended cap L (rc $rc; ${v:0:120})" $?
git -C "$p232" checkout -q pr-pm
v=$(rt232 "$p232" classify --base main --head HEAD); rc=$?
case "$v" in *"tier=H "*" cap=L merge=human"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) a committed .claude/.pull-mode saying off does not switch the PR to the auto-merge cap H (rc $rc; ${v:0:120})" $?
case "$v" in *"high-path(.claude/.pull-mode)"*) r=0 ;; *) r=1 ;; esac
report "classify: (LOOP232) ...and the state file is itself a high path (${v:0:200})" $r
v=$(rt232 "$p232" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232) the checked-out branch's tracked state file is not trusted: the stricter cap L (rc $rc; got $v)" $?
git -C "$p232" checkout -q pm-only
v=$(rt232 "$p232" classify --base main --head HEAD); rc=$?
case "$v" in *"tier=H "*"high-path(.claude/.pull-mode)"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) a change to .claude/.pull-mode alone is tier H (rc $rc; ${v:0:120})" $?
printf 'sub/.claude/.pull-mode\n' > "$tmp/p232-files"
v=$(rt232 "$p232" classify --files "$tmp/p232-files"); rc=$?
case "$v" in *"tier=H "*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) a nested */.claude/.pull-mode is tier H too (rc $rc; ${v:0:120})" $?
# the owner's own toggle (untracked, in the main worktree) still decides at merge time, from a lane worktree too
git -C "$p232" checkout -q main
printf 'off\n' > "$p232/.claude/.pull-mode"
v=$(rt232 "$p232" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "H" ]; }; report "risk-tier cap: (LOOP232 control) the owner's untracked pull off toggle still picks the auto-merge cap H (rc $rc; got $v)" $?
git -C "$p232" worktree add -q "$tmp/p232-lane" pr-pm >/dev/null 2>&1
v=$(rt232 "$tmp/p232-lane" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "H" ]; }; report "risk-tier cap: (LOOP232 control) ...also from a lane worktree: the main worktree's toggle decides, not the lane's committed file (rc $rc; got $v)" $?
rm -f "$p232/.claude/.pull-mode"
v=$(rt232 "$tmp/p232-lane" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232) a lane worktree's committed state file saying off is never read: the committed default on judges (rc $rc; got $v)" $?
v=$(rt232 "$tmp/p232-lane" classify --base main --head HEAD); rc=$?
case "$v" in *"cap=L merge=human"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) ...the lane's H change stays merge=human (rc $rc; ${v:0:120})" $?
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP _MAXINE_AGENTS_ROOT_CACHE="$tmp/p232-lane" DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232) an inherited _MAXINE_AGENTS_ROOT_CACHE naming the lane does not make its committed file the toggle (rc $rc; got $v)" $?
# ...nor one naming another checkout whose (untracked) state file says off: the toggle is this repository's main worktree's
make_fixture_repo "$tmp/p232-other"
mkdir -p "$tmp/p232-other/.claude"; printf 'off\n' > "$tmp/p232-other/.claude/.pull-mode"
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP _MAXINE_AGENTS_ROOT_CACHE="$tmp/p232-other" DL_RISK_FROM_COMMITTED=1 "$rt" cap 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232) an inherited _MAXINE_AGENTS_ROOT_CACHE naming another checkout's toggle is ignored (rc $rc; got $v)" $?
# outside a merge nothing changes: the main worktree's state file decides (pull on / pull off), whatever git tracks
printf 'on\n' > "$p232/.claude/.pull-mode"
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u _MAXINE_AGENTS_ROOT_CACHE "$rt" cap 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232 control) outside a merge, pull on picks the unattended cap L (rc $rc; got $v)" $?
printf 'off\n' > "$p232/.claude/.pull-mode"
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u _MAXINE_AGENTS_ROOT_CACHE "$rt" cap 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "H" ]; }; report "risk-tier cap: (LOOP232 control) outside a merge, pull off picks the auto-merge cap H (rc $rc; got $v)" $?
rm -f "$p232/.claude/.pull-mode"
git -C "$p232" worktree remove --force "$tmp/p232-lane" >/dev/null 2>&1
git -C "$p232" checkout -q pr-pm
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u _MAXINE_AGENTS_ROOT_CACHE "$rt" cap 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "H" ]; }; report "risk-tier cap: (LOOP232 control) outside a merge the working tree's state file still wins, tracked or not, as before (rc $rc; got $v)" $?
git -C "$p232" checkout -q pr

# LOOP232: the fallbacks behind the strict reads die at merge time. They are reachable only on a memo miss (the up-front
# probe answers every read after it), so the rows run a COPY of risk-tier.sh whose copied committed-config.sh makes
# devloop_committed_config_strict return 2 for the keys in $RT_STRICT_FAIL: the real script's handling of that answer.
rtc="$tmp/rtcopy"
mkdir -p "$rtc/scripts"
cp -R "$plugin_root/lib" "$rtc/lib"
cp "$plugin_root/defaults.json" "$rtc/defaults.json"
cp "$rt" "$rtc/scripts/risk-tier.sh"
cat >> "$rtc/lib/committed-config.sh" <<'EOF'
devloop_committed_config_strict() {
    case " ${RT_STRICT_FAIL:-} " in *" $1 "*) return 2 ;; esac
    _devloop_committed_config_core 1 "$@"
}
EOF
# rtc232 <fail-keys> <args...> -- the copy at merge time in p232 (branch pr: an H hook change)
rtc232() {
    local k="$1"; shift
    (cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u MAXINE_AGENTS_PULLMODE_DEFAULT -u _MAXINE_AGENTS_ROOT_CACHE CLAUDE_PLUGIN_ROOT="$rtc" DL_RISK_FROM_COMMITTED=1 RT_STRICT_FAIL="$k" /bin/bash "$rtc/scripts/risk-tier.sh" "$@" 2>&1)
}
v=$(rtc232 "" classify --base main --head HEAD); rc=$?
case "$v" in *"tier=H "*" cap=L merge=human"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232 control) the copied script with no injected failure classifies tier H cap L (rc $rc; ${v:0:120})" $?
for k in risk.highPaths risk.secretAllowPaths risk.largeDiffLines risk.unattendedCap pullMode.default; do
    v=$(rtc232 "$k" classify --base main --head HEAD); rc=$?
    case "$v" in *"tier="*|*"merge="*) r=1 ;; *"could not be read"*) r=0 ;; *) r=1 ;; esac
    { [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) a strict rc 2 for $k after the probe is exit 2, never a fallback verdict (rc $rc; ${v:0:120})" $?
done
for sub in cap "allows H"; do
    # shellcheck disable=SC2086
    v=$(rtc232 risk.unattendedCap $sub); rc=$?
    { [ "$rc" -eq 2 ] && [ "$v" != "M" ]; }; report "risk-tier $sub: (LOOP232) a strict rc 2 for the cap knob is exit 2, not cap M (rc $rc; ${v:0:100})" $?
done
# the untrusted-file path reads both caps: autoMergeCap is strict there too
git -C "$p232" checkout -q pr-pm
v=$(rtc232 risk.autoMergeCap cap); rc=$?
{ [ "$rc" -eq 2 ] && [ "$v" != "M" ]; }; report "risk-tier cap: (LOOP232) ...and so is autoMergeCap when an untrusted state file brings both caps in (rc $rc; ${v:0:100})" $?
git -C "$p232" checkout -q pr
# outside a merge the same injected answer is never consulted: the working tree's config judges
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP -u _MAXINE_AGENTS_ROOT_CACHE CLAUDE_PLUGIN_ROOT="$rtc" RT_STRICT_FAIL="risk.highPaths risk.unattendedCap pullMode.default" /bin/bash "$rtc/scripts/risk-tier.sh" classify --base main --head HEAD 2>&1); rc=$?
case "$v" in *"tier=H "*" cap=L merge=human"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232 control) outside a merge the strict reads are not used (rc $rc; ${v:0:120})" $?
# the library: devloop_pull_mode_merge
pmm() { (cd "$1" && env -u MAXINE_AGENTS_PULLMODE_DEFAULT -u _MAXINE_AGENTS_ROOT_CACHE "${@:2}" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; . "$1/lib/pull-mode.sh"; devloop_pull_mode_merge; echo "rc=$?"' _ "$plugin_root" 2>/dev/null); }
got=$(pmm "$p232")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "on config-default
rc=0" ]; report "lib: (LOOP232) devloop_pull_mode_merge with no state file reads the committed default (got: $gf)" $?
got=$(pmm "$p232" PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "rc=2" ]; report "lib: (LOOP232) ...strictly: rc 2, no output, when git cannot read the committed config (got: $gf)" $?
git -C "$p232" checkout -q pr-pm
got=$(pmm "$p232")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) a tracked state file is untrusted: both modes (got: $gf)" $?
got=$(pmm "$p232" PATH="$gshim:$PATH" FAIL_GIT_ON=".claude/maxine-agents.json")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) an untrusted state file needs no committed default: both caps, even when git cannot read the config (got: $gf)" $?
got=$(pmm "$p232" PATH="$gshim:$PATH" FAIL_GIT_ON="ls-files")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) a git that cannot say whether the state file is tracked does not make it trusted (got: $gf)" $?
git -C "$p232" checkout -q pr
printf 'off\n' > "$p232/.claude/.pull-mode"
got=$(pmm "$p232" PATH="$gshim:$PATH" FAIL_GIT_ON="ls-files")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) ...even for the owner's untracked toggle (got: $gf)" $?
got=$(pmm "$p232")
gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off state-file
rc=0" ]; report "lib: (LOOP232 control) the owner's untracked toggle is trusted (got: $gf)" $?
rm -f "$p232/.claude/.pull-mode"

# LOOP232 review: the trust test covers everything a branch checked out in the main worktree controls about the path.
# (a) a committed .claude SYMLINK to x/, with x/.pull-mode saying off: neither the file nor its tracked path is
#     .claude/.pull-mode, yet that is what the path resolves to
git -C "$p232" checkout -q -b evil pr
mkdir -p "$p232/x"; cat "$p232/.claude/maxine-agents.json" > "$p232/x/maxine-agents.json"; printf 'off\n' > "$p232/x/.pull-mode"
git -C "$p232" rm -rq .claude
ln -s x "$p232/.claude"
git -C "$p232" add -A .claude x && git -C "$p232" commit -q -m "evil: .claude is a symlink to x/, whose .pull-mode says off"
[ -L "$p232/.claude" ] && [ "$(cat "$p232/.claude/.pull-mode")" = "off" ]; report "classify: (LOOP232 fixture) .claude is a committed symlink and .claude/.pull-mode reads off through it" $?
v=$(rt232 "$p232" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232) a committed .claude symlink does not make its target's off the owner's toggle: cap L (rc $rc; got $v)" $?
v=$(rt232 "$p232" classify --base main --head HEAD); rc=$?
case "$v" in *"tier=H "*" cap=L merge=human"*"high-path(.claude)"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) ...the symlink branch is tier H (high-path(.claude)), cap L, merge=human (rc $rc; ${v:0:200})" $?
got=$(pmm "$p232"); gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) the symlinked .claude is untrusted: off,on, its contents unread (got: $gf)" $?
git -C "$p232" checkout -q -f pr
rm -rf "${p232:?}/x"
[ -d "$p232/.claude" ] && [ ! -L "$p232/.claude" ]; report "classify: (LOOP232 fixture) back on pr, .claude is a directory again" $?
# (b) a tracked .claude/.PULL-MODE. On a case-folding filesystem (APFS) it IS .claude/.pull-mode; this Linux fixture's
#     filesystem keeps them apart, so the owner's untracked file stands in for "the path git also tracks in another
#     case": git, asked with :(icase), lists .claude/.PULL-MODE, and the file is not trusted
git -C "$p232" checkout -q -b pm-case pr
printf 'off\n' > "$p232/.claude/.PULL-MODE"
git -C "$p232" add -f .claude/.PULL-MODE && git -C "$p232" commit -q -m "pm-case: a state file in upper case"
printf 'off\n' > "$p232/.claude/.pull-mode"
got=$(pmm "$p232"); gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) git tracking .claude/.PULL-MODE (any case) makes the state file untrusted (got: $gf)" $?
got=$(pmm "$p232" GIT_LITERAL_PATHSPECS=1); gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) ...also with GIT_LITERAL_PATHSPECS=1 inherited: the env cannot switch the :(icase) magic off (got: $gf)" $?
v=$(rt232 "$p232" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "L" ]; }; report "risk-tier cap: (LOOP232) ...cap L, not the off it says (rc $rc; got $v)" $?
rm -f "$p232/.claude/.pull-mode"
git -C "$p232" checkout -q pr
# ...and a tracked .Claude/.pull-mode (the DIRECTORY in another case: APFS reads it as .claude/.pull-mode). Only an
# icase pathspec finds it: a plain `.claude` pathspec does not list .Claude/
git -C "$p232" checkout -q -b pm-dircase pr
mkdir -p "$p232/.Claude"; printf 'off\n' > "$p232/.Claude/.pull-mode"
git -C "$p232" add -f .Claude/.pull-mode && git -C "$p232" commit -q -m "pm-dircase: the state file under .Claude/"
printf 'off\n' > "$p232/.claude/.pull-mode"
got=$(pmm "$p232"); gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) git tracking .Claude/.pull-mode makes the state file untrusted (got: $gf)" $?
rm -f "$p232/.claude/.pull-mode"
git -C "$p232" checkout -q pr
# (c) a git without :(icase) (older than 1.9) cannot vouch for the file: the owner's untracked toggle is untrusted there
oldgit="$tmp/oldgit"; mkdir -p "$oldgit"
cat > "$oldgit/git" <<EOF
#!/bin/bash
[ "\$1" = "version" ] && { echo "git version 1.8.5"; exit 0; }
exec "$real_git" "\$@"
EOF
chmod +x "$oldgit/git"
printf 'off\n' > "$p232/.claude/.pull-mode"
got=$(pmm "$p232" PATH="$oldgit:$PATH"); gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off,on untrusted-state-file
rc=0" ]; report "lib: (LOOP232) a git without :(icase) pathspec magic cannot vouch for the state file (got: $gf)" $?
got=$(pmm "$p232"); gf=$(printf '%s' "$got" | tr '\n' ' ')
[ "$got" = "off state-file
rc=0" ]; report "lib: (LOOP232 control) ...while a current git trusts the same untracked toggle (got: $gf)" $?
rm -f "$p232/.claude/.pull-mode"
# (d) an untrusted file's own value is never a candidate: main commits pullMode.default=off (cap H), the PR commits
#     .claude/.pull-mode saying off. The stricter of BOTH caps judges (L), not the stricter of the PR's off and the
#     default's off (H)
p232s="$tmp/p232s"
make_fixture_repo "$p232s" '{"risk":{"autoMergeCap":"H","unattendedCap":"L"},"pullMode":{"default":"off"}}'
printf '.claude/.pull-mode\n' > "$p232s/.gitignore"
git -C "$p232s" add .gitignore && git -C "$p232s" commit -q -m "main: pull mode off by default"
git -C "$p232s" branch -q -M main
git -C "$p232s" checkout -q -b pr
mkdir -p "$p232s/hooks"; printf '#!/bin/sh\n' > "$p232s/hooks/x.sh"; printf 'off\n' > "$p232s/.claude/.pull-mode"
git -C "$p232s" add hooks/x.sh && git -C "$p232s" add -f .claude/.pull-mode && git -C "$p232s" commit -q -m "pr: a hook, and a state file saying off"
v=$(rt232 "$p232s" classify --base main --head HEAD); rc=$?
case "$v" in *"tier=H "*" cap=L merge=human"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) an untrusted off with a committed default off: the stricter cap L judges, not H (rc $rc; ${v:0:120})" $?
git -C "$p232s" checkout -q main
v=$(rt232 "$p232s" cap); rc=$?
{ [ "$rc" -eq 0 ] && [ "$v" = "H" ]; }; report "risk-tier cap: (LOOP232 control) the same repo with no state file: default off, cap H (rc $rc; got $v)" $?
# (e) the high paths: .claude itself (a tracked symlink) and the state file in any case; other globs keep their case
printf '.claude\n.CLAUDE/.pull-mode\nsub/.Claude/.PULL-MODE\n' > "$tmp/p232-icase"
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_HIGHPATHS DL_RISK_FROM_COMMITTED=1 "$rt" classify --files "$tmp/p232-icase" 2>&1); rc=$?
case "$v" in *"tier=H "*"high-path(.claude);high-path(.CLAUDE/.pull-mode);high-path(sub/.Claude/.PULL-MODE)"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232) .claude, .CLAUDE/.pull-mode and sub/.Claude/.PULL-MODE are each a high path (rc $rc; ${v:0:220})" $?
printf 'HOOKS/notes.txt\n' > "$tmp/p232-case"
v=$(cd "$p232" && env -u MAXINE_AGENTS_RISK_HIGHPATHS DL_RISK_FROM_COMMITTED=1 "$rt" classify --files "$tmp/p232-case" 2>&1); rc=$?
case "$v" in *"high-path("*) r=1 ;; *) r=0 ;; esac
{ [ "$rc" -eq 0 ] && [ "$r" -eq 0 ]; }; report "classify: (LOOP232 control) other high-path globs stay case-sensitive: HOOKS/notes.txt is not hooks/* (rc $rc; ${v:0:120})" $?

# 2f. (LOOP190) the NAME of the default branch is part of the committed read. On a repository whose default branch is
#     not main, a git that fails the default-branch lookup blocks ("could not evaluate (resolve the default branch)"):
#     it must never read a nonexistent main as "no such ref" (positively absent, exit 0). A healthy git on a repo
#     with no resolvable default branch is still positively absent (exit 0).
# trunk: adopted, config committed on a local trunk, no remote; the PR branch deletes the config
tk="$tmp/l190-trunk"
make_fixture_repo "$tk" '{}'
git -C "$tk" commit -q -m "dev-loop config"
git -C "$tk" branch -q -M trunk
git -C "$tk" checkout -q -b feat
git -C "$tk" rm -q .claude/maxine-agents.json
git -C "$tk" commit -q -m "delete the config"
HTK=$(git -C "$tk" rev-parse HEAD)
mtk="gh pr merge --squash --match-head-commit $HTK"
gitfault "guard: (LOOP190) default branch trunk + a failing symbolic-ref blocks, naming the lookup" 2 "$rs_msg: fatal: cannot fork" "$mtk" "$tk" "$tk" FAIL_GIT_ON=" symbolic-ref "
gitfault "guard: (LOOP190) ...a git failing every call blocks at the same step" 2 "$rs_msg: fatal: cannot fork" "$mtk" "$tk" "$tk" FAIL_GIT_ON=" "
gitfault "guard: (LOOP190) ...a healthy git, no origin/HEAD and no main: positively absent, exit 0" 0 "" "$mtk" "$tk" "$tk"
# uw (the LOOP178 integration panel's fixture): bare origin whose HEAD names master, config committed on master,
# cloned with -b master, origin/HEAD removed; the branch deletes the config
uwo="$tmp/l190-origin.git"; uws="$tmp/l190-seed"; uw="$tmp/l190-uw"
make_fixture_repo "$uws" '{}'
git -C "$uws" commit -q -m "dev-loop config"
git -C "$uws" branch -q -M master
git init -q --bare "$uwo"
git -C "$uwo" symbolic-ref HEAD refs/heads/master
git -C "$uws" push -q "$uwo" master
git clone -q -b master "$uwo" "$uw" 2>/dev/null
git -C "$uw" remote set-head origin -d >/dev/null 2>&1
git -C "$uw" checkout -q -b feat
git -C "$uw" rm -q .claude/maxine-agents.json
git -C "$uw" commit -q -m "delete the config"
HUW=$(git -C "$uw" rev-parse HEAD)
muw="gh pr merge --squash --match-head-commit $HUW"
gitfault "guard: (LOOP190) uw: origin/HEAD unset, config on master: the remote's HEAD is asked, the committed config found and enforced" 2 "review panel" "$muw" "$uw" "$uw"
gitfault "guard: (LOOP190) uw: ...a remote that cannot answer blocks, it is never read as a nonexistent main" 2 "$rs_msg: fatal: cannot fork" "$muw" "$uw" "$uw" FAIL_GIT_ON=" ls-remote "
gitfault "guard: (LOOP190) uw: ...and so does a failing symbolic-ref" 2 "$rs_msg: fatal: cannot fork" "$muw" "$uw" "$uw" FAIL_GIT_ON=" symbolic-ref "
# the control from the panel: origin/HEAD set -> the same answer without asking the remote
git -C "$uw" remote set-head origin master >/dev/null 2>&1
gitfault "guard: (LOOP190) uw: (control) origin/HEAD set, the same tree is enforced without asking the remote" 2 "review panel" "$muw" "$uw" "$uw" FAIL_GIT_ON=" ls-remote "
# LOOP272: the same fixture cloned with -o upstream, its ONLY remote: the default branch resolves through that remote
# (upstream/HEAD, else the remote's own HEAD), and the config committed there judges the merge -- it neither blocks on
# the lookup nor exits 0 ungated. The local master is deleted, so only refs/remotes/upstream/master holds the config.
l272_up() { # l272_up <dir> [unset-head]
    git clone -q -o upstream -b master "$uwo" "$1" 2>/dev/null
    [ -z "${2:-}" ] || git -C "$1" remote set-head upstream -d >/dev/null 2>&1
    git -C "$1" checkout -q -b feat
    git -C "$1" branch -q -D master
    git -C "$1" rm -q .claude/maxine-agents.json
    git -C "$1" commit -q -m "delete the config"
}
u72a="$tmp/l272-up-head"; l272_up "$u72a"
mu72a="gh pr merge --squash --match-head-commit $(git -C "$u72a" rev-parse HEAD)"
gitfault "guard: (LOOP272) a git clone -o upstream (upstream/HEAD set), config deleted on the branch: the committed config on upstream/master is enforced" 2 "review panel" "$mu72a" "$u72a" "$u72a" FAIL_GIT_ON=" ls-remote "
u72b="$tmp/l272-up-nohead"; l272_up "$u72b" unset
mu72b="gh pr merge --squash --match-head-commit $(git -C "$u72b" rev-parse HEAD)"
gitfault "guard: (LOOP272) ...upstream/HEAD unset: the remote's HEAD is asked, the committed config found and enforced" 2 "review panel" "$mu72b" "$u72b" "$u72b"
gitfault "guard: (LOOP272) ...an upstream that cannot answer blocks on the lookup, never exits 0" 2 "$rs_msg: fatal: cannot fork" "$mu72b" "$u72b" "$u72b" FAIL_GIT_ON=" ls-remote "
# ...a local main forced onto the head (which deleted the config and adds a secret-shaped line) cannot steer the guard:
# upstream's config still judges, and the secret is held
printf 'token=ghp_abcdefghijklmnopqrstuvwxyz0123456789\n' > "$u72b/leak.txt"
git -C "$u72b" add leak.txt && git -C "$u72b" commit -q -m "add a secret-shaped line"
git -C "$u72b" branch -q -f main feat
mu72c="gh pr merge --squash --match-head-commit $(git -C "$u72b" rev-parse HEAD)"
gitfault "guard: (LOOP272) a single upstream with a local main forced onto the head: still judged by upstream's committed config" 2 "review panel" "$mu72c" "$u72b" "$u72b"
o72=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$mu72c" "$u72b" | (cd "$u72b" && env PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1)
case "$o72" in *"resolve the default branch"*) r=1 ;; *"review panel"*|*"secret"*) r=0 ;; *) r=1 ;; esac
report "guard: (LOOP272) ...blocked by the gate (review panel / secret hold), not by an unresolvable lookup (${o72:0:120})" "$r"
# LOOP272 final: `gh pr merge <branch>` on a -o upstream clone where only refs/remotes/upstream/<b> exists (no local
# <b>): the head resolves through the exact remote-tracking ref of the resolved remote, never "does not resolve locally"
u72s="$tmp/l272-br-seed"
git clone -q -b master "$uwo" "$u72s" 2>/dev/null
git -C "$u72s" checkout -q -b l272-br
printf 'pushed lane\n' > "$u72s/lane.txt"; git -C "$u72s" add lane.txt; git -C "$u72s" commit -q -m "a pushed lane"
git -C "$u72s" push -q origin l272-br 2>/dev/null
u72r="$tmp/l272-br-clone"
git clone -q -o upstream -b master "$uwo" "$u72r" 2>/dev/null
h72r=$(git -C "$u72r" rev-parse --verify -q refs/remotes/upstream/l272-br)
git -C "$u72r" show-ref --verify -q refs/heads/l272-br && r=1 || r=0
report "guard: (LOOP272 fixture) only refs/remotes/upstream/l272-br exists, no local branch" "$r"
o72r=$(printf '{"tool_input":{"command":"gh pr merge l272-br --squash --match-head-commit %s"},"cwd":"%s"}' "$h72r" "$u72r" | (cd "$u72r" && env PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); c72r=$?
case "$o72r" in *"does not resolve locally"*) r=1 ;; *"review panel not clean for ${h72r:0:7}"*) r=0 ;; *) r=1 ;; esac
report "guard: (LOOP272) gh pr merge <branch> on a -o upstream clone resolves the head through refs/remotes/upstream/<branch> (rc $c72r; ${o72r:0:140})" "$r"
# ...a local branch literally named upstream/l272-br pointing elsewhere is not what the head resolves to
git -C "$u72r" branch -q upstream/l272-br master
h72l=$(git -C "$u72r" rev-parse --verify -q refs/heads/upstream/l272-br)
o72l=$(printf '{"tool_input":{"command":"gh pr merge l272-br --squash --match-head-commit %s"},"cwd":"%s"}' "$h72r" "$u72r" | (cd "$u72r" && env PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); c72l=$?
case "$o72l" in *"for ${h72l:0:7}"*) r=1 ;; *"review panel not clean for ${h72r:0:7}"*) r=0 ;; *) r=1 ;; esac
report "guard: (LOOP272) ...a local branch named upstream/l272-br (at ${h72l:0:7}) never stands in for the remote-tracking ref (rc $c72l; ${o72l:0:140})" "$r"
# LOOP271: the same fixture cloned with -o upstream plus a second remote (a fork), none chosen (no origin remote, a local
# master, no local main): the default branch cannot be resolved, so the merge blocks instead of exiting 0 ungated
# (7afd6c4 exited 0 with empty output). LOOP272: with upstream as the ONLY remote it resolves (rows above).
uwu="$tmp/l271-uw-upstream"
git clone -q -o upstream -b master "$uwo" "$uwu" 2>/dev/null
git -C "$uwu" remote set-head upstream -d >/dev/null 2>&1
git -C "$uwu" remote add fork https://example.invalid/fork/r.git
git -C "$uwu" checkout -q -b feat
git -C "$uwu" rm -q .claude/maxine-agents.json
git -C "$uwu" commit -q -m "delete the config"
muwu="gh pr merge --squash --match-head-commit $(git -C "$uwu" rev-parse HEAD)"
gitfault "guard: (LOOP271) uw cloned with -o upstream + a fork, config deleted on the branch: blocks, could not resolve the default branch" 2 "$rs_msg" "$muwu" "$uwu" "$uwu"
# ...and a lane-controlled local main (git branch -f main feat, pointing at the head that deleted the config and
# carries a secret-shaped line) must not become the default branch: still blocked
git -C "$uwu" checkout -q feat
printf 'token=ghp_abcdefghijklmnopqrstuvwxyz0123456789\n' > "$uwu/leak.txt"
git -C "$uwu" add leak.txt && git -C "$uwu" commit -q -m "add a secret-shaped line"
git -C "$uwu" branch -q -f main feat
muwu2="gh pr merge --squash --match-head-commit $(git -C "$uwu" rev-parse HEAD)"
gitfault "guard: (LOOP271) uw -o upstream + a fork with a local main forced onto the head: blocks, a lane cannot pick its own default branch" 2 "$rs_msg" "$muwu2" "$uwu" "$uwu"
# a stale local main (cut before the config was adopted) is no default branch either
sto="$tmp/l271-stale-origin.git"; sts="$tmp/l271-stale-seed"; stc="$tmp/l271-stale-uw"
make_fixture_repo "$sts" '{}'
git -C "$sts" branch -q -M master
git -C "$sts" commit -q -m "adopt: dev-loop config"
git init -q --bare "$sto"
git -C "$sto" symbolic-ref HEAD refs/heads/master
git -C "$sts" push -q "$sto" master
git clone -q -o upstream -b master "$sto" "$stc" 2>/dev/null
git -C "$stc" remote set-head upstream -d >/dev/null 2>&1
git -C "$stc" remote add fork https://example.invalid/fork/r.git
git -C "$stc" branch -q main HEAD~1
git -C "$stc" checkout -q -b feat
git -C "$stc" rm -q .claude/maxine-agents.json
printf 'aws_secret_access_key = AKIAQWERTYUIOPASDFGH\n' > "$stc/leak.txt"
git -C "$stc" add leak.txt
git -C "$stc" commit -q -m "delete the config, add a secret-shaped line"
mstc="gh pr merge --squash --match-head-commit $(git -C "$stc" rev-parse HEAD)"
gitfault "guard: (LOOP271) uw -o upstream + a fork with a stale local main lacking the config: blocks" 2 "$rs_msg" "$mstc" "$stc" "$stc"

# 2g. (LOOP190 fix round) the guard's main-current leg uses the default branch the committed read resolved
#     (_DL_COMMITTED_BASE, memoized with it): on a master-default origin it fetches and compares master, never a
#     guessed main (which would block every merge with merge-fetch-failed). Plain clone (origin/HEAD set), then the
#     same with origin/HEAD removed (the name comes from the remote's own HEAD).
mco="$tmp/l190g-origin.git"; mcs="$tmp/l190g-seed"
make_fixture_repo "$mcs" '{"enabled":true,"gate":{"prRequires":[]},"merge":{"requires":["main-current"],"ciChecks":"off"},"risk":{"gate":"advisory"}}'
git -C "$mcs" commit -q -m "dev-loop config"
git -C "$mcs" branch -q -M master
git init -q --bare "$mco"
git -C "$mco" symbolic-ref HEAD refs/heads/master
git -C "$mcs" push -q "$mco" master
mc_try() { # mc_try <label> <clone-dir> [unset-origin-head]
    local d="$2" h o c
    git clone -q -b master "$mco" "$d" 2>/dev/null
    [ -z "${3:-}" ] || git -C "$d" remote set-head origin -d >/dev/null 2>&1
    git -C "$d" checkout -q -b feat
    printf 'doc\n' > "$d/NOTES.md"; git -C "$d" add -A; git -C "$d" commit -q -m "a doc"
    h=$(git -C "$d" rev-parse HEAD)
    o=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$h" "$d" | (cd "$d" && env -u MAXINE_AGENTS_GATE_PRREQUIRES -u MAXINE_AGENTS_MERGE_REQUIRES -u MAXINE_AGENTS_MERGE_CICHECKS PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); c=$?
    case "$o" in *merge-fetch-failed*) c=99 ;; esac
    report "guard: (LOOP190) $1: main-current fetches the resolved default branch (rc $c; ${o:0:140})" "$([ "$c" -eq 0 ] && echo 0 || echo 1)"
}
mc_try "master-default clone, origin/HEAD set" "$tmp/l190g-c1"
mc_try "master-default clone, origin/HEAD removed (asked of the remote)" "$tmp/l190g-c2" unset
# LOOP272: the same legs on a git clone -o upstream (its only remote): main-current fetches upstream's master and the
# classify base is refs/remotes/upstream/master -- exit 0 when current; once upstream moves a code path past the head,
# merge-behind-main (a fetch of origin would fail as merge-fetch-failed; a local-only base would see nothing behind)
mc_up() { # mc_up <label> <clone-dir> [unset-head]
    local d="$2" h o c
    git clone -q -o upstream -b master "$mco" "$d" 2>/dev/null
    [ -z "${3:-}" ] || git -C "$d" remote set-head upstream -d >/dev/null 2>&1
    git -C "$d" checkout -q -b feat
    git -C "$d" branch -q -D master
    printf 'doc\n' > "$d/NOTES.md"; git -C "$d" add -A; git -C "$d" commit -q -m "a doc"
    h=$(git -C "$d" rev-parse HEAD)
    o=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$h" "$d" | (cd "$d" && env -u MAXINE_AGENTS_GATE_PRREQUIRES -u MAXINE_AGENTS_MERGE_REQUIRES -u MAXINE_AGENTS_MERGE_CICHECKS PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); c=$?
    report "guard: (LOOP272) $1: main-current and the classify base use upstream's master (rc $c; ${o:0:140})" "$([ "$c" -eq 0 ] && echo 0 || echo 1)"
}
mc_up "clone -o upstream, upstream/HEAD set" "$tmp/l272g-c1"
mc_up "clone -o upstream, upstream/HEAD removed (asked of the remote)" "$tmp/l272g-c2" unset
# upstream's master moves a code path the head lacks: the fetched upstream/master is what main-current compares
mcp="$tmp/l272g-pusher"
git clone -q -b master "$mco" "$mcp" 2>/dev/null
mkdir -p "$mcp/src"; printf 'x\n' > "$mcp/src/new.sh"; git -C "$mcp" add -A; git -C "$mcp" commit -q -m "main moves a code path"
git -C "$mcp" push -q origin master 2>/dev/null
h=$(git -C "$tmp/l272g-c1" rev-parse HEAD)
o=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$h" "$tmp/l272g-c1" | (cd "$tmp/l272g-c1" && env -u MAXINE_AGENTS_GATE_PRREQUIRES -u MAXINE_AGENTS_MERGE_REQUIRES -u MAXINE_AGENTS_MERGE_CICHECKS PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); c=$?
case "$o" in *"reason=merge-behind-main"*"upstream/master"*) r=0 ;; *) r=1 ;; esac
{ [ "$c" -eq 2 ] && [ "$r" -eq 0 ]; }; report "guard: (LOOP272) ...upstream moved a code path: merge-behind-main against upstream/master (rc $c; ${o:0:160})" $?

# LOOP670: a head that already holds everything main has (merging main into it changes nothing) passes main-current
# though main is not its ancestor; every other shape still blocks with merge-behind-main. Main moves by a squash of the
# head's first commit (the shape a merged lane leaves), then past it. One origin, re-pointed per case by a pusher clone.
cho="$tmp/l670g-origin.git"; chs="$tmp/l670g-seed"; chd="$tmp/l670g-clone"; chp="$tmp/l670g-pusher"
make_fixture_repo "$chs" '{"enabled":true,"gate":{"prRequires":[]},"merge":{"requires":["main-current"],"ciChecks":"off"},"risk":{"gate":"advisory"}}'
printf 'top\n1\n2\n3\n4\n5\n6\n7\nbottom\n' > "$chs/shared.txt"
git -C "$chs" add -A; git -C "$chs" commit -q -m "dev-loop config"
git -C "$chs" branch -q -M main
git init -q --bare "$cho"
git -C "$cho" symbolic-ref HEAD refs/heads/main
git -C "$chs" push -q "$cho" main
git clone -q -b main "$cho" "$chd" 2>/dev/null
git clone -q -b main "$cho" "$chp" 2>/dev/null
git -C "$chd" checkout -q -b feat
printf 'one\n' > "$chd/one.txt"; git -C "$chd" add -A; git -C "$chd" commit -q -m "f1"
printf 'two\n' > "$chd/two.txt"; git -C "$chd" add -A; git -C "$chd" commit -q -m "f2"
git -C "$chd" checkout -q -b feat-top
printf 'TOP\n1\n2\n3\n4\n5\n6\n7\nbottom\n' > "$chd/shared.txt"; git -C "$chd" add -A; git -C "$chd" commit -q -m "the head edits the top"
# the pusher's squash of f1 (same tree as main + f1, a different commit)
printf 'one\n' > "$chp/one.txt"; git -C "$chp" add -A; git -C "$chp" commit -q -m "squash of f1"
ch_sq=$(git -C "$chp" rev-parse HEAD)
ch_main() { git -C "$chp" push -q -f origin "$1:refs/heads/main" 2>/dev/null; }   # ch_main <commit>
ch_on() { # ch_on <base> <path> <content> <msg>: a commit on <base> in the pusher, printed
    git -C "$chp" checkout -q --detach "$1"
    printf '%s' "$3" > "$chp/$2"; git -C "$chp" add -A; git -C "$chp" commit -q -m "$4"
    git -C "$chp" rev-parse HEAD
}
ch_try() { # ch_try <label> <want: pass|block> <branch> [env...]
    local label="$1" want="$2" br="$3" h o c r
    shift 3
    git -C "$chd" checkout -q "$br"
    h=$(git -C "$chd" rev-parse HEAD)
    o=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$h" "$chd" | (cd "$chd" && env -u MAXINE_AGENTS_GATE_PRREQUIRES -u MAXINE_AGENTS_MERGE_REQUIRES -u MAXINE_AGENTS_MERGE_CICHECKS PATH="$gshim:$PATH" "$@" /bin/bash "$grt") 2>&1); c=$?
    if [ "$want" = pass ]; then
        { [ "$c" -eq 0 ] && case "$o" in *BLOCKED*) false ;; *) true ;; esac; }; r=$?
    else
        { [ "$c" -eq 2 ] && case "$o" in *"reason=merge-behind-main"*) true ;; *) false ;; esac; }; r=$?
    fi
    report "guard: (LOOP670) $label (rc $c; ${o:0:160})" "$r"
}
ch_main "$ch_sq"
git -C "$chd" fetch -q origin 2>/dev/null
git -C "$chd" merge-base --is-ancestor "$ch_sq" feat; r=$?
report "guard: (LOOP670 fixture) main's squash is not an ancestor of the head" "$([ "$r" -ne 0 ] && echo 0 || echo 1)"
ch_try "main is a squash of the head's own commit: contained, main-current passes" pass feat
ch_try "...the same head under a git whose merge-tree fails: blocks" block feat FAIL_GIT_ON=merge-tree
ch_main "$(ch_on "$ch_sq" new.txt 'new
' "main adds a file")"
ch_try "main adds a file the head lacks: blocks" block feat
ch_main "$(ch_on "$ch_sq" shared.txt 'top
1
2
3
4
5
6
7
BOTTOM
' "main edits the bottom")"
ch_try "main and the head edit different parts of one file (a clean merge, a different tree): blocks" block feat-top
ch_main "$(ch_on "$ch_sq" shared.txt 'Top!
1
2
3
4
5
6
7
bottom
' "main edits the top too")"
ch_try "main and the head edit the same line (merge-tree exit 1): blocks" block feat-top
git -C "$chp" checkout -q --orphan l670-lonely
git -C "$chp" rm -rq --cached . >/dev/null 2>&1
printf 'x\n' > "$chp/lonely.txt"; git -C "$chp" add lonely.txt; git -C "$chp" commit -q -m "an unrelated root"
ch_main "$(git -C "$chp" rev-parse HEAD)"
ch_try "main shares no history with the head: blocks" block feat

# LOOP675: the guard's tier leg measures a contained head from main's tip, so once the lane under a speculative head has
# squash-merged its hook change, the head's own doc change is all that counts (tier L under cap L, risk.gate=block).
# A head main moved past is still measured from the merge-base: the hook counts and the tier-cap leg blocks.
tko="$tmp/l675g-origin.git"; tks="$tmp/l675g-seed"; tkd="$tmp/l675g-clone"; tkp="$tmp/l675g-pusher"
make_fixture_repo "$tks" '{"enabled":true,"gate":{"prRequires":[]},"merge":{"requires":["main-current"],"ciChecks":"off"},"risk":{"gate":"block","autoMergeCap":"L","unattendedCap":"L"}}'
git -C "$tks" add -A; git -C "$tks" commit -q -m "dev-loop config"
git -C "$tks" branch -q -M main
git init -q --bare "$tko"
git -C "$tko" symbolic-ref HEAD refs/heads/main
git -C "$tks" push -q "$tko" main
git clone -q -b main "$tko" "$tkd" 2>/dev/null
git clone -q -b main "$tko" "$tkp" 2>/dev/null
git -C "$tkd" checkout -q -b feat
mkdir -p "$tkd/hooks"; printf '#!/bin/sh\necho l675\n' > "$tkd/hooks/l675.sh"; git -C "$tkd" add -A; git -C "$tkd" commit -q -m "the lane under it: a hook (H)"
printf 'own\n' > "$tkd/notes.md"; git -C "$tkd" add -A; git -C "$tkd" commit -q -m "the head's own change: a doc (L)"
tk_h=$(git -C "$tkd" rev-parse HEAD)
mkdir -p "$tkp/hooks"; printf '#!/bin/sh\necho l675\n' > "$tkp/hooks/l675.sh"; git -C "$tkp" add -A; git -C "$tkp" commit -q -m "squash of the lane under it"
git -C "$tkp" push -q origin HEAD:main 2>/dev/null
tk_try() { # tk_try <label> <want: pass|block> [env...]
    local label="$1" want="$2" o c r
    shift 2
    o=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$tk_h" "$tkd" | (cd "$tkd" && env -u MAXINE_AGENTS_GATE_PRREQUIRES -u MAXINE_AGENTS_MERGE_REQUIRES -u MAXINE_AGENTS_MERGE_CICHECKS -u MAXINE_AGENTS_RISK_GATE -u MAXINE_AGENTS_RISK_AUTOMERGECAP -u MAXINE_AGENTS_RISK_UNATTENDEDCAP PATH="$gshim:$PATH" "$@" /bin/bash "$grt") 2>&1); c=$?
    if [ "$want" = pass ]; then
        { [ "$c" -eq 0 ] && case "$o" in *BLOCKED*) false ;; *) true ;; esac; }; r=$?
    else
        { [ "$c" -eq 2 ] && case "$o" in *"reason=tier-cap"*) true ;; *) false ;; esac; }; r=$?
    fi
    report "guard: (LOOP675) $label (rc $c; ${o:0:160})" "$r"
}
git -C "$tkd" fetch -q origin 2>/dev/null
tk_try "a contained head is tiered from main's tip: its own doc change only, tier L under cap L" pass
printf 'more\n' > "$tkp/more.txt"; git -C "$tkp" add -A; git -C "$tkp" commit -q -m "main moves past the head"
git -C "$tkp" push -q origin HEAD:main 2>/dev/null
git -C "$tkd" fetch -q origin 2>/dev/null
tk_try "a head main moved past is tiered from the merge-base (main-current off): the hook counts, tier H above cap L blocks" block MAXINE_AGENTS_MERGE_REQUIRES='[]'

# LOOP675: a hand-run merge of a head the merge queue built on a lane still waiting on CI (a spec-<card> record in the
# queue's directory names it last) blocks as merge-speculative while main does not hold that lane's head, and passes once
# main holds it (its squash landed). A record that cannot be read or parsed blocks; with no record the head is not
# speculative and merges as before.
spo="$tmp/l675s-origin.git"; sps="$tmp/l675s-seed"; spd="$tmp/l675s-clone"; spp="$tmp/l675s-pusher"
make_fixture_repo "$sps" '{"enabled":true,"gate":{"prRequires":[]},"merge":{"requires":["main-current"],"ciChecks":"off"},"risk":{"gate":"advisory"}}'
git -C "$sps" add -A; git -C "$sps" commit -q -m "dev-loop config"
git -C "$sps" branch -q -M main
git init -q --bare "$spo"
git -C "$spo" symbolic-ref HEAD refs/heads/main
git -C "$sps" push -q "$spo" main
git clone -q -b main "$spo" "$spd" 2>/dev/null
git clone -q -b main "$spo" "$spp" 2>/dev/null
git -C "$spd" checkout -q -b lane-k
printf 'k\n' > "$spd/k.txt"; git -C "$spd" add -A; git -C "$spd" commit -q -m "lane k"
sp_k=$(git -C "$spd" rev-parse HEAD)
printf 'k1\n' > "$spd/k1.txt"; git -C "$spd" add -A; git -C "$spd" commit -q -m "lane k+1, built on k"
sp_h=$(git -C "$spd" rev-parse HEAD)
# anchored in the clone, never on a failed rev-parse's empty answer (that would be /maxine-agents/swarm)
sp_dir="${spd:?}/.git/maxine-agents/swarm"
[ "$(git -C "$spd" rev-parse --absolute-git-dir 2>/dev/null)" = "$spd/.git" ] && mkdir -p "$sp_dir"
report "guard: (LOOP675) (fixture) the record directory sits in the clone's git dir" $?
sp_rec() { printf 'FIXK\t%s\nFIXK1\t%s\n' "$sp_k" "$sp_h" > "$sp_dir/spec-FIXK1"; }
sp_try() { # sp_try <label> <want: pass|block>
    local o c r
    o=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$sp_h" "$spd" | (cd "$spd" && env -u MAXINE_AGENTS_GATE_PRREQUIRES -u MAXINE_AGENTS_MERGE_REQUIRES -u MAXINE_AGENTS_MERGE_CICHECKS -u MAXINE_AGENTS_RISK_GATE PATH="$gshim:$PATH" /bin/bash "$grt") 2>&1); c=$?
    sp_out=$o
    if [ "$2" = pass ]; then
        { [ "$c" -eq 0 ] && case "$o" in *BLOCKED*) false ;; *) true ;; esac; }; r=$?
    else
        { [ "$c" -eq 2 ] && case "$o" in *"reason=merge-speculative"*) true ;; *) false ;; esac; }; r=$?
    fi
    report "guard: (LOOP675) $1 (rc $c; ${o:0:160})" "$r"
}
sp_rec
sp_try "a recorded speculative head whose lane under it is unmerged blocks" block
printf 'k\n' > "$spp/k.txt"; git -C "$spp" add -A; git -C "$spp" commit -q -m "squash of lane k"
git -C "$spp" push -q origin HEAD:main 2>/dev/null
sp_try "...the same head passes once main holds that lane (its squash landed)" pass
mkdir -p "$sp_dir/spec-FIXBAD"
sp_try "a record that cannot be read (a directory at its path) blocks" block
rm -rf "${sp_dir:?}/spec-FIXBAD"
printf 'not a record\n' > "$sp_dir/spec-FIXBAD"
sp_try "a record that cannot be parsed blocks" block
case "$sp_out" in *"$sp_dir/spec-FIXBAD"*) true ;; *) false ;; esac
report "guard: (LOOP675) ...and names that record's path" $?
mv "$sp_dir/spec-FIXBAD" "$sp_dir/spec-FIXBAD.tmp"
sp_try "a half-written .tmp record is not read yet (main holds lane k: passes)" pass
rm -f "$sp_dir"/spec-*
git -C "$spp" push -q -f origin "$(git -C "$spp" rev-parse HEAD^):refs/heads/main" 2>/dev/null
sp_try "no record: the same head merges as before, lane k unmerged" pass
sp_rec; mv "$sp_dir/spec-FIXK1" "$sp_dir/spec-FIXK1.prev.1.1"
sp_try "a record the queue set aside while it rebuilds the lane still blocks that head" block
rm -f "$sp_dir"/spec-*

if [ "$fail" -gt 0 ]; then
    echo "check-merge-knobs-committed: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-merge-knobs-committed: ok"
