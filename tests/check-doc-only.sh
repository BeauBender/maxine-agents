#!/bin/bash
# tests/check-doc-only.sh -- LOOP190: lib/doc-only.sh's default-branch helper tells "positively no default
# branch" (rc 1, nothing) from "git could not answer" (rc 2, DL_DEFAULT_BASE_ERR), and never turns a failing
# git into the guess "main".
#
#   _devloop_default_base_resolve  rc 0 DL_DEFAULT_BASE | rc 1 positively absent | rc 2 DL_DEFAULT_BASE_ERR
#   devloop_default_base           the same rc, the short name on stdout
#
# Faults come from a PATH-shimmed git that fails (stderr "fatal: cannot fork...", exit 128) whenever its argv
# contains $FAIL_GIT_ON, and logs every call to $GIT_CALL_LOG. The remote is a local bare repository: no network.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

T=$(mktemp -d "${TMPDIR:-/tmp}/devloop-doc-only.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
T=$(cd "${T:?}" && pwd -P) || exit 1
trap 'rm -rf "${T:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

real_git=$(command -v git)
gshim="${T:?}/gitshim"
mkdir -p "$gshim"
cat > "$gshim/git" <<SHIM
#!/bin/bash
[ -z "\${GIT_CALL_LOG:-}" ] || echo "\$*" >> "\$GIT_CALL_LOG"
if [ -n "\${FAIL_GIT_ON:-}" ]; then
    case " \$* " in
        *"\$FAIL_GIT_ON"*) echo "fatal: cannot fork: Resource temporarily unavailable" >&2; exit 128 ;;
    esac
fi
# SSH_LOG=<file>: record the GIT_SSH_COMMAND an ls-remote ran with (LOOP271)
if [ -n "\${SSH_LOG:-}" ]; then
    case " \$* " in *" ls-remote "*) printf '[%s]\\n' "\${GIT_SSH_COMMAND-<unset>}" >> "\$SSH_LOG" ;; esac
fi
# FAKE_LSREMOTE=<text>: an ls-remote that answers <text> (a remote that names an odd HEAD)
if [ -n "\${FAKE_LSREMOTE:-}" ]; then
    case " \$* " in *" ls-remote "*) printf '%b\\n' "\$FAKE_LSREMOTE"; exit 0 ;; esac
fi
exec "$real_git" "\$@"
SHIM
chmod +x "$gshim/git"

# resolve <dir> [env...] -- run the resolver in <dir>; prints "rc|DL_DEFAULT_BASE|DL_DEFAULT_BASE_ERR"
resolve() {
    local d="$1"
    shift
    (cd "$d" && env PATH="$gshim:$PATH" "$@" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"
        _devloop_default_base_resolve; rc=$?
        printf "%s|%s|%s" "$rc" "$DL_DEFAULT_BASE" "$DL_DEFAULT_BASE_ERR"' _ "$plugin_root" 2>/dev/null)
}
# want <label> <got> <expected-prefix>
want() {
    case "$2" in "$3"*) report "$1 (got: $2)" 0 ;; *) report "$1 (got: $2; wants $3...)" 1 ;; esac
}

# fixtures: a repo with only a local trunk, a local main, and a clone of an origin whose HEAD is master
mk() { make_fixture_repo "$1"; git -C "$1" branch -q -M "$2"; }
mk "${T:?}/trunk" trunk
mk "${T:?}/hasmain" main
mk "${T:?}/seed" master
git init -q --bare "${T:?}/origin.git"
git -C "${T:?}/origin.git" symbolic-ref HEAD refs/heads/master
git -C "${T:?}/seed" push -q "${T:?}/origin.git" master
git clone -q -b master "${T:?}/origin.git" "${T:?}/uw" 2>/dev/null
mk "${T:?}/unfetched" trunk
git -C "${T:?}/unfetched" remote add origin https://example.invalid/o/r.git

want "no remote, local main: resolves main (rc 0)" "$(resolve "${T:?}/hasmain")" "0|main|"
want "no remote, only a local trunk: positively absent (rc 1, no error)" "$(resolve "${T:?}/trunk")" "1||"
want "(LOOP190) ...a git whose symbolic-ref fails is rc 2 with the error, not 'main' absent" \
    "$(resolve "${T:?}/trunk" FAIL_GIT_ON=" symbolic-ref ")" "2||fatal: cannot fork"
want "(LOOP190) ...a git that fails every call is rc 2" "$(resolve "${T:?}/hasmain" FAIL_GIT_ON=" ")" "2||fatal: cannot fork"
want "(LOOP190) ...a failing rev-parse (the exact-ref probe) is rc 2, not 'no such ref'" \
    "$(resolve "${T:?}/hasmain" FAIL_GIT_ON="rev-parse --verify")" "2||fatal: cannot fork"
want "origin/HEAD set: its target (rc 0)" "$(resolve "${T:?}/uw")" "0|origin/master|"

# the card's fixture: origin/HEAD unset on a clone of master
git -C "${T:?}/uw" remote set-head origin -d >/dev/null 2>&1
want "(LOOP190) origin/HEAD unset: the remote's HEAD is asked (ls-remote --symref), not guessed as main" \
    "$(resolve "${T:?}/uw")" "0|origin/master|"
want "(LOOP190) ...a remote that cannot answer is rc 2, never main" \
    "$(resolve "${T:?}/uw" FAIL_GIT_ON=" ls-remote ")" "2||fatal: cannot fork"
want "(LOOP190) ...a failing symbolic-ref there is rc 2 too" \
    "$(resolve "${T:?}/uw" FAIL_GIT_ON=" symbolic-ref ")" "2||fatal: cannot fork"
calls="${T:?}/calls.log"
: > "$calls"
want "an origin never fetched (init + remote add): positively absent (rc 1)" \
    "$(resolve "${T:?}/unfetched" GIT_CALL_LOG="$calls")" "1||"
if grep -q 'ls-remote' "$calls"; then report "...and the unfetched origin was not asked over the network" 1; else report "...and the unfetched origin was not asked over the network" 0; fi

# (LOOP190 review) each branch of the chain that answers rc 1 or rc 2 is pinned on its own
want "(LOOP190) a failing 'git remote' is rc 2" "$(resolve "${T:?}/trunk" FAIL_GIT_ON=" remote ")" "2||fatal: cannot fork"
want "(LOOP190) no remote: a failing refs/heads/main probe is rc 2" "$(resolve "${T:?}/trunk" FAIL_GIT_ON="refs/heads/main")" "2||fatal"
want "(LOOP190) a fetched origin: a failing for-each-ref is rc 2" "$(resolve "${T:?}/uw" FAIL_GIT_ON=" for-each-ref ")" "2||fatal: cannot fork"
want "(LOOP190) a remote whose HEAD names an invalid branch is rc 2" \
    "$(resolve "${T:?}/uw" FAKE_LSREMOTE='ref: refs/heads/a..b\tHEAD')" "2||the remote's HEAD names an invalid branch"
want "(LOOP190) a remote whose HEAD names a branch: that branch (the fake answer path works)" \
    "$(resolve "${T:?}/uw" FAKE_LSREMOTE='ref: refs/heads/dev\tHEAD')" "0|origin/dev|"
want "(LOOP190) a remote that answers no HEAD branch (empty answer) is positively absent (rc 1)" \
    "$(resolve "${T:?}/uw" FAKE_LSREMOTE='0000000000000000000000000000000000000000\tHEAD')" "1||"
git clone -q -o upstream -b master "${T:?}/origin.git" "${T:?}/upstream-clone" 2>/dev/null
git -C "${T:?}/upstream-clone" branch -q -m master trunk2
# LOOP272: a SINGLE remote not named origin names the default branch itself (its <remote>/HEAD, <remote>/main, then
# the bounded ls-remote) -- never a local branch
want "(LOOP272) a single remote not named origin (clone -o upstream): resolved through it, rc 0 upstream/master" \
    "$(resolve "${T:?}/upstream-clone")" "0|upstream/master|"
want "(LOOP272) ...DL_DEFAULT_REMOTE names that remote" \
    "$(cd "${T:?}/upstream-clone" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; _devloop_default_base_resolve; printf "%s|%s" "$?" "$DL_DEFAULT_REMOTE"' _ "$plugin_root" 2>/dev/null)" "0|upstream"
want "(LOOP272) ...devloop_default_base_ref is the exact remote-tracking ref" \
    "$(cd "${T:?}/upstream-clone" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base_ref' _ "$plugin_root" 2>/dev/null)" "refs/remotes/upstream/master"
git -C "${T:?}/upstream-clone" commit -q --allow-empty -m "a lane commit"
git -C "${T:?}/upstream-clone" branch -q -f main HEAD
want "(LOOP272) ...a local main forced onto the lane's head cannot steer it: still upstream/master" \
    "$(resolve "${T:?}/upstream-clone")" "0|upstream/master|"
want "(LOOP272) ...nor devloop_default_base_ref" \
    "$(cd "${T:?}/upstream-clone" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base_ref' _ "$plugin_root" 2>/dev/null)" "refs/remotes/upstream/master"
git -C "${T:?}/upstream-clone" branch -q -D main
git clone -q -o upstream -b master "${T:?}/origin.git" "${T:?}/uw-up" 2>/dev/null
git -C "${T:?}/uw-up" remote set-head upstream -d >/dev/null 2>&1
: > "$calls"
want "(LOOP272) the uw fixture cloned with -o upstream, upstream/HEAD unset: the remote's HEAD is asked" \
    "$(resolve "${T:?}/uw-up" GIT_CALL_LOG="$calls")" "0|upstream/master|"
grep -q 'ls-remote --symref -- upstream HEAD' "$calls"; report "(LOOP272) ...through git ls-remote --symref -- upstream HEAD (the remote after --)" $?
want "(LOOP272) ...an upstream that cannot answer is rc 2" "$(resolve "${T:?}/uw-up" FAIL_GIT_ON=" ls-remote ")" "2||fatal: cannot fork"
# LOOP271 rows, now on TWO remotes (upstream plus a fork) with none chosen: no remote can name the default branch
git -C "${T:?}/upstream-clone" remote add fork https://example.invalid/fork/r.git
git -C "${T:?}/uw-up" remote add fork https://example.invalid/fork/r.git
want "(LOOP271) a remote not named origin (clone -o upstream) + a fork, none chosen, no main: fail closed, rc 2 naming them (not rc 1)" "$(resolve "${T:?}/upstream-clone")" "2||no remote named origin (remotes: fork upstream)"
want "(LOOP271) ...the same clone with a local main is still rc 2 (a local main may be the PR head)" \
    "$(git -C "${T:?}/upstream-clone" branch -q -m trunk2 main; resolve "${T:?}/upstream-clone")" "2||no remote named origin"
want "(LOOP271) the uw fixture cloned with -o upstream + a fork: rc 2, never an ungated rc 1" \
    "$(resolve "${T:?}/uw-up")" "2||no remote named origin"
out=$(cd "${T:?}/uw-up" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base' _ "$plugin_root" 2>/dev/null); rc=$?
{ [ "$rc" -eq 2 ] && [ -z "$out" ]; }; report "(LOOP271) devloop_default_base on a -o upstream clone + a fork: rc 2 and nothing on stdout (rc $rc; $out)" $?
want "(LOOP272) two remotes, none chosen: devloop_default_base_ref prints nothing (never the local main)" \
    "[$(cd "${T:?}/upstream-clone" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base_ref' _ "$plugin_root" 2>/dev/null)]" "[]"
# LOOP272: a CHOSEN remote resolves -- checkout.defaultRemote, or branch.<default>.remote naming it
want "(LOOP272) two remotes, checkout.defaultRemote=upstream: upstream/master" \
    "$(resolve "${T:?}/upstream-clone" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=checkout.defaultRemote GIT_CONFIG_VALUE_0=upstream)" "0|upstream/master|"
want "(LOOP272) checkout.defaultRemote naming no remote is rc 2" \
    "$(resolve "${T:?}/upstream-clone" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=checkout.defaultRemote GIT_CONFIG_VALUE_0=nope)" "2||checkout.defaultRemote names nope, which is not a remote"
want "(LOOP272) two remotes, branch.master.remote=upstream (master is upstream's HEAD): upstream/master" \
    "$(resolve "${T:?}/upstream-clone" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=branch.master.remote GIT_CONFIG_VALUE_0=upstream)" "0|upstream/master|"
want "(LOOP272) uw-up (upstream/HEAD unset) + a fork, branch.master.remote from the clone: still rc 2 (main is the assumed default)" \
    "$(resolve "${T:?}/uw-up")" "2||no remote named origin"
want "(LOOP272) ...branch.main.remote=upstream chooses it: the remote's HEAD is asked, upstream/master" \
    "$(resolve "${T:?}/uw-up" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=branch.main.remote GIT_CONFIG_VALUE_0=upstream)" "0|upstream/master|"
want "(LOOP272) a git config that cannot be read is rc 2 when the choice needs it" \
    "$(resolve "${T:?}/upstream-clone" FAIL_GIT_ON=" config --get checkout.defaultRemote")" "2||fatal: cannot fork"
want "(LOOP271) no remote and no local main stays rc 1 (positive absence)" "$(resolve "${T:?}/trunk")" "1||"
git init -q --bare "${T:?}/empty.git"
git clone -q "${T:?}/origin.git" "${T:?}/uw-empty" 2>/dev/null
git -C "${T:?}/uw-empty" remote set-head origin -d >/dev/null 2>&1
git -C "${T:?}/uw-empty" remote set-url origin "${T:?}/empty.git"
want "(LOOP190) an origin (fetched earlier) whose HEAD now answers nothing: positively absent (rc 1)" "$(resolve "${T:?}/uw-empty")" "1||"

# LOOP271: the ls-remote runs ssh in batch mode (fails fast on a passphrase / host-key prompt)
sshlog="${T:?}/ssh.log"
: > "$sshlog"
want "(LOOP271) ls-remote with GIT_SSH_COMMAND empty still resolves" "$(resolve "${T:?}/uw" GIT_SSH_COMMAND= SSH_LOG="$sshlog")" "0|origin/master|"
want "(LOOP271) ...and ran with ssh -o BatchMode=yes" "$(cat "$sshlog")" "[ssh -o BatchMode=yes]"
: > "$sshlog"
resolve "${T:?}/uw" GIT_SSH_COMMAND="ssh -i /k -p 22" SSH_LOG="$sshlog" >/dev/null
want "(LOOP271) an existing GIT_SSH_COMMAND gets ' -o BatchMode=yes' appended" "$(cat "$sshlog")" "[ssh -i /k -p 22 -o BatchMode=yes]"

want "(LOOP271) core.sshCommand is kept and BatchMode appended" \
    "$(git -C "${T:?}/uw" config core.sshCommand "my-ssh -v"; : > "$sshlog"; resolve "${T:?}/uw" SSH_LOG="$sshlog" >/dev/null 2>&1; cat "$sshlog")" "[my-ssh -v -o BatchMode=yes]"
: > "$sshlog"
resolve "${T:?}/uw" GIT_SSH_COMMAND="envssh -x" SSH_LOG="$sshlog" >/dev/null
want "(LOOP271) GIT_SSH_COMMAND wins over core.sshCommand" "$(cat "$sshlog")" "[envssh -x -o BatchMode=yes]"
: > "$sshlog"
git -C "${T:?}/uw" config --unset core.sshCommand
resolve "${T:?}/uw" GIT_SSH=/bin/true GIT_SSH_COMMAND= SSH_LOG="$sshlog" >/dev/null
want "(LOOP271) GIT_SSH set (no GIT_SSH_COMMAND, no core.sshCommand): ssh is left alone, nothing exported" "$(cat "$sshlog")" "[]"
git -C "${T:?}/uw" config core.sshCommand "cfg-ssh"
: > "$sshlog"
resolve "${T:?}/uw" GIT_SSH=/bin/true GIT_SSH_COMMAND= SSH_LOG="$sshlog" >/dev/null
want "(LOOP271) GIT_SSH and core.sshCommand both set: git uses core.sshCommand, so BatchMode is composed onto it" "$(cat "$sshlog")" "[cfg-ssh -o BatchMode=yes]"
git -C "${T:?}/uw" config --unset core.sshCommand
# a remote name with control characters never reaches DL_DEFAULT_BASE_ERR raw
mk "${T:?}/esc" trunk
git -C "${T:?}/esc" config "remote.esc.url" "${T:?}/origin.git"
esc=$(printf '\033')
git -C "${T:?}/esc" config --file "${T:?}/esc/.git/config" "remote.a${esc}[31mb.url" "${T:?}/origin.git"
escout=$(resolve "${T:?}/esc")
case "$escout" in *"$esc"*) report "(LOOP271) control characters in a remote name are stripped from the error" 1 ;; *"2||no remote named origin"*) report "(LOOP271) control characters in a remote name are stripped from the error" 0 ;; *) report "(LOOP271) control characters in a remote name are stripped from the error (got: $escout)" 1 ;; esac

# LOOP272 rework: origin keeps precedence -- a clone of origin (HEAD master, origin/HEAD removed) plus a fetched
# upstream whose HEAD is main, with checkout.defaultRemote=upstream, still resolves origin/master (asked of origin)
mk "${T:?}/seed-main" main
git init -q --bare "${T:?}/up-main.git"
git -C "${T:?}/up-main.git" symbolic-ref HEAD refs/heads/main
git -C "${T:?}/seed-main" push -q "${T:?}/up-main.git" main
git clone -q -b master "${T:?}/origin.git" "${T:?}/prec" 2>/dev/null
git -C "${T:?}/prec" remote add upstream "${T:?}/up-main.git"
git -C "${T:?}/prec" fetch -q upstream 2>/dev/null
git -C "${T:?}/prec" remote set-head upstream -a >/dev/null 2>&1
git -C "${T:?}/prec" remote set-head origin -d >/dev/null 2>&1
git -C "${T:?}/prec" config checkout.defaultRemote upstream
want "(LOOP272) origin + a fetched upstream (HEAD main), origin/HEAD unset, checkout.defaultRemote=upstream: origin wins, origin/master" \
    "$(resolve "${T:?}/prec")" "0|origin/master|"
# a remote whose name starts with "-" is never chosen (it would read as an option to git): rc 2
mk "${T:?}/dash" trunk
git -C "${T:?}/dash" config "remote.-oops.url" "${T:?}/origin.git"
want "(LOOP272) a single remote named -oops: rc 2, never handed to git" "$(resolve "${T:?}/dash")" "2||the remote -oops starts with '-'"
: > "$calls"
resolve "${T:?}/dash" GIT_CALL_LOG="$calls" >/dev/null
grep -Eq '(ls-remote|fetch).*-oops' "$calls" && r=1 || r=0
report "(LOOP272) ...no ls-remote or fetch ever names it" "$r"
# lib/postmerge.sh on a -o upstream clone: PM_REMOTE is upstream, PM_DEF master, and the fetch goes to upstream
git clone -q -o upstream -b master "${T:?}/origin.git" "${T:?}/pm-up" 2>/dev/null
: > "$calls"
pm=$(cd "${T:?}/pm-up" && env PATH="$gshim:$PATH" GIT_CALL_LOG="$calls" /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; . "$1/lib/postmerge.sh"; devloop_postmerge_config "$(git rev-parse HEAD)" 2>/dev/null; rc=$?; _pm_fetch 20; printf "%s|%s|%s|%s" "$rc" "$PM_REMOTE" "$PM_DEF" "$?"' _ "$plugin_root")
want "(LOOP272) postmerge on a -o upstream clone: PM_REMOTE=upstream, PM_DEF=master, the fetch succeeds" "$pm" "0|upstream|master|0"
grep -q 'fetch -q -- upstream +refs/heads/master:refs/remotes/upstream/master' "$calls"
report "(LOOP272) ...the publish fetch goes to upstream (refs/remotes/upstream/master)" $?

# lib/postmerge.sh: an unresolvable default branch is rc 2, no command, PM_FAIL names it
pm=$(cd "${T:?}/uw" && env PATH="$gshim:$PATH" FAIL_GIT_ON=" ls-remote " /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; . "$1/lib/committed-config.sh"; . "$1/lib/postmerge.sh"; devloop_postmerge_config "$(git rev-parse HEAD)" 2>/dev/null; printf "%s|%s|%s" "$?" "$PM_CMD" "$PM_FAIL"' _ "$plugin_root")
want "(LOOP190) postmerge: an unresolvable default branch is rc 2, no command, PM_FAIL names it" "$pm" "2||cannot resolve the default branch"

# the public wrapper: same rc, the name on stdout only on rc 0
out=$(cd "${T:?}/uw" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base' _ "$plugin_root" 2>/dev/null); rc=$?
{ [ "$rc" -eq 0 ] && [ "$out" = "origin/master" ]; }; report "devloop_default_base: rc 0 and origin/master (rc $rc; $out)" $?
out=$(cd "${T:?}/trunk" && /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base' _ "$plugin_root" 2>/dev/null); rc=$?
{ [ "$rc" -eq 1 ] && [ -z "$out" ]; }; report "devloop_default_base: positive absence is rc 1 and prints nothing (rc $rc; $out)" $?
out=$(cd "${T:?}/trunk" && env PATH="$gshim:$PATH" FAIL_GIT_ON=" symbolic-ref " /bin/bash -c '. "$1/lib/config.sh"; . "$1/lib/doc-only.sh"; devloop_default_base' _ "$plugin_root" 2>/dev/null); rc=$?
{ [ "$rc" -eq 2 ] && [ -z "$out" ]; }; report "(LOOP190) devloop_default_base: a failing git is rc 2 and prints nothing -- never main (rc $rc; $out)" $?

if [ "$fail" -gt 0 ]; then
    echo "check-doc-only: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-doc-only: ok"
