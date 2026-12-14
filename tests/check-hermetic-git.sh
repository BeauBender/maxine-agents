#!/bin/bash
# tests/check-hermetic-git.sh -- selftest for tests/lib/hermetic-git.sh (LOOP185, #310).
#
# The lib used to write its gitconfig with `cat >` to ${TMPDIR:-/tmp}/devloop-hermetic-git.$$ -- a
# predictable name, so a planted symlink was written through and a pre-existing attacker file was
# adopted as GIT_CONFIG_GLOBAL. It now writes the gitconfig inside the per-process `mktemp -d`
# directory (0700, unguessable). This check pins that, driving the lib from child bash processes
# (MAXINE_AGENTS_HERMETIC_GIT unset, TMPDIR a private scratch dir) so the parent's own setup is untouched.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
. "$script_dir/lib/hermetic-git.sh"
lib="$script_dir/lib/hermetic-git.sh"

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

work=$(mktemp -d "${TMPDIR:-/tmp}/check-hermetic-git.XXXXXX") || exit 1
trap 'rm -rf "${work:?}"' EXIT

# Run a child bash with the guard unset and TMPDIR pointed at $1; the body is $2 (it can source "$LIB").
child() {
    env -u MAXINE_AGENTS_HERMETIC_GIT TMPDIR="$1" LIB="$lib" /bin/bash -c "$2"
}

# --- (a) gitconfig lives in a 0700 dir the lib created, not at the pid-named path ------------------
ta="$work/a"
mkdir "$ta"
out=$(child "$ta" '. "$LIB"; echo "$$"; echo "$GIT_CONFIG_GLOBAL"' 2>&1)
cpid=$(printf '%s\n' "$out" | sed -n 1p)
cfg=$(printf '%s\n' "$out" | sed -n 2p)
cdir=$(dirname "$cfg")
ok=1
[ -f "$cfg" ] && [ ! -L "$cfg" ] || ok=0
[ "$cfg" != "$ta/devloop-hermetic-git.$cpid" ] || ok=0
[ "$cdir" != "$ta" ] && [ "$(dirname "$cdir")" = "$ta" ] || ok=0
[ -d "$cdir" ] && [ ! -L "$cdir" ] || ok=0
[ "$(ls -ld "$cdir" | cut -c1-10)" = "drwx------" ] || ok=0
[ ! -e "$ta/devloop-hermetic-git.$cpid" ] || ok=0
[ "$(git config --file "$cfg" user.name)" = "Devloop Test" ] || ok=0
report "(a) GIT_CONFIG_GLOBAL is a regular file in a 0700 lib-created dir, not the pid-named path" $((1 - ok))

# --- (b) a symlink planted at the child's own pid-named path is never written through ---------------
tb="$work/b"
mkdir "$tb"
sentinel="$work/sentinel"
echo "do-not-touch" > "$sentinel"
out=$(SENTINEL="$sentinel" env -u MAXINE_AGENTS_HERMETIC_GIT TMPDIR="$tb" LIB="$lib" /bin/bash -c \
    'ln -s "$SENTINEL" "$TMPDIR/devloop-hermetic-git.$$"; . "$LIB"; echo "$$"; echo "$GIT_CONFIG_GLOBAL"' 2>&1)
cpid=$(printf '%s\n' "$out" | sed -n 1p)
cfg=$(printf '%s\n' "$out" | sed -n 2p)
ok=1
[ "$(cat "$sentinel")" = "do-not-touch" ] || ok=0
[ "$cfg" != "$tb/devloop-hermetic-git.$cpid" ] || ok=0
[ -L "$tb/devloop-hermetic-git.$cpid" ] || ok=0
report "(b) a symlink at the pid-named path is not written through and not used" $((1 - ok))

# --- (c) a pre-existing regular file at the pid-named path is not adopted ---------------------------
tc="$work/c"
mkdir "$tc"
out=$(env -u MAXINE_AGENTS_HERMETIC_GIT TMPDIR="$tc" LIB="$lib" /bin/bash -c \
    'printf "[user]\n\tname = Attacker\n" > "$TMPDIR/devloop-hermetic-git.$$"; . "$LIB"; echo "$$"; git config --global user.name' 2>&1)
cpid=$(printf '%s\n' "$out" | sed -n 1p)
name=$(printf '%s\n' "$out" | sed -n 2p)
ok=1
[ "$name" = "Devloop Test" ] || ok=0
grep -q Attacker "$tc/devloop-hermetic-git.$cpid" 2>/dev/null || ok=0
report "(c) a pre-existing file at the pid-named path is not written through and not used as the gitconfig" $((1 - ok))

# --- (c2) non-root: a read-only (0444) file planted at the pid-named path is not adopted -------------
# This is the leg that models a real adoption. The old `cat >` could not write a 0444 file (non-root),
# fell through, and git then read the attacker's file as GIT_CONFIG_GLOBAL, so user.name came back
# "Attacker". (As root the old write succeeds and clobbers the file, so the leg cannot model it there.)
if [ "$(id -u)" -eq 0 ]; then
    echo "ok - (c2) skipped: running as root, a 0444 file is still writable"
else
    tc2="$work/c2"
    mkdir "$tc2"
    out=$(env -u MAXINE_AGENTS_HERMETIC_GIT TMPDIR="$tc2" LIB="$lib" /bin/bash -c \
        'f="$TMPDIR/devloop-hermetic-git.$$"; printf "[user]\n\tname = Attacker\n" > "$f"; chmod 444 "$f"; . "$LIB"; echo "$$"; git config --global user.name' 2>&1)
    cpid=$(printf '%s\n' "$out" | sed -n 1p)
    name=$(printf '%s\n' "$out" | sed -n 2p)
    ok=1
    [ "$name" = "Devloop Test" ] || ok=0
    grep -q Attacker "$tc2/devloop-hermetic-git.$cpid" 2>/dev/null || ok=0
    report "(c2) a read-only file planted at the pid-named path is not adopted as the gitconfig" $((1 - ok))
fi

# --- (d) mktemp -d cannot succeed: refuse to run un-hermetic ----------------------------------------
td="$work/d"
mkdir "$td"
: > "$td/plainfile"
out=$(child "$td/plainfile/sub" '. "$LIB"; echo SURVIVED' 2>&1)
rc=$?
ok=1
[ "$rc" -ne 0 ] || ok=0
case "$out" in *"refusing to run un-hermetic"*) ;; *) ok=0 ;; esac
case "$out" in *SURVIVED*) ok=0 ;; esac
report "(d) an uncreatable scratch dir exits non-zero with the refusing message" $((1 - ok))

# --- (e) the dir is made but the gitconfig write fails: refuse to run un-hermetic --------------------
# `ulimit -f 0` (with SIGXFSZ ignored) makes every non-empty file write fail with EFBIG, while mktemp -d
# (no file data) still succeeds -- so this reaches the `cat >` failure branch, not the mktemp one.
te="$work/e"
mkdir "$te"
out=$(env -u MAXINE_AGENTS_HERMETIC_GIT TMPDIR="$te" LIB="$lib" /bin/bash -c 'trap "" XFSZ; ulimit -f 0; . "$LIB"; echo continued' 2>&1)
rc=$?
ok=1
[ "$rc" -ne 0 ] || ok=0
case "$out" in *"cannot write the gitconfig"*) ;; *) ok=0 ;; esac
case "$out" in *continued*) ok=0 ;; esac
report "(e) a failed gitconfig write exits non-zero with the 'cannot write the gitconfig' message" $((1 - ok))

# --- (f) the discard sink is not a character device: refuse to run, naming the cause (LOOP220) ------
# MAXINE_AGENTS_HERMETIC_NULL_PATH is the test-only override; the real /dev/null is never touched. The
# override points at a regular file in the private scratch dir (what a deleted-and-recreated /dev/null is).
tf="$work/f"
mkdir "$tf"
: > "$tf/fake-null"
out=$(env -u MAXINE_AGENTS_HERMETIC_GIT MAXINE_AGENTS_HERMETIC_NULL_PATH="$tf/fake-null" TMPDIR="$tf" LIB="$lib" /bin/bash -c '. "$LIB"; echo SURVIVED' 2>&1)
rc=$?
ok=1
[ "$rc" -ne 0 ] || ok=0
case "$out" in *"is not a character device"*"refusing to run"*) ;; *) ok=0 ;; esac
case "$out" in *"$tf/fake-null"*) ;; *) ok=0 ;; esac
case "$out" in *SURVIVED*) ok=0 ;; esac
report "(f) a non-character-device sink exits non-zero with the 'not a character device' message" $((1 - ok))

# --- (f2) already hermetic (MAXINE_AGENTS_HERMETIC_GIT=1 exported): the sink check still runs -------------
# A run that breaks /dev/null mid-way must name the cause in every later check, not only the first.
out=$(MAXINE_AGENTS_HERMETIC_GIT=1 MAXINE_AGENTS_HERMETIC_NULL_PATH="$tf/fake-null" TMPDIR="$tf" LIB="$lib" /bin/bash -c '. "$LIB"; echo SURVIVED' 2>&1)
rc=$?
ok=1
[ "$rc" -ne 0 ] || ok=0
case "$out" in *"is not a character device"*"refusing to run"*) ;; *) ok=0 ;; esac
case "$out" in *SURVIVED*) ok=0 ;; esac
report "(f2) with MAXINE_AGENTS_HERMETIC_GIT=1 already exported a non-character-device sink still refuses" $((1 - ok))

# --- (g) override unset: the real /dev/null (only read with [ -c ]) passes -------------------------
tg="$work/g"
mkdir "$tg"
out=$(env -u MAXINE_AGENTS_HERMETIC_GIT -u MAXINE_AGENTS_HERMETIC_NULL_PATH TMPDIR="$tg" LIB="$lib" /bin/bash -c '. "$LIB"; echo SURVIVED' 2>&1)
rc=$?
ok=1
[ "$rc" -eq 0 ] || ok=0
case "$out" in *SURVIVED*) ;; *) ok=0 ;; esac
report "(g) with the override unset the real sink passes and the lib carries on" $((1 - ok))

# --- (h) the consumer registry is pinned to scratch, replacing an operator-exported path ----------
th="$work/h"
mkdir "$th"
got=$(env -u MAXINE_AGENTS_HERMETIC_GIT MAXINE_AGENTS_REPOS_LIST="$work/operator.list" TMPDIR="$th" LIB="$lib" /bin/bash -c '. "$LIB"; printf %s "$MAXINE_AGENTS_REPOS_LIST"' 2>&1)
ok=1
case "$got" in "$th"/devloop-hermetic-logs.*/repos.list) ;; *) ok=0 ;; esac
report "(h) MAXINE_AGENTS_REPOS_LIST points at scratch, not the operator's path" $((1 - ok))

# --- (i) the home folder is pinned to scratch, so devloop_home_dir never names the real home -------
ti="$work/i"
mkdir "$ti"
got=$(env -u MAXINE_AGENTS_HERMETIC_GIT -u MAXINE_AGENTS_HOME_DIR TMPDIR="$ti" LIB="$lib" HOMELIB="$script_dir/../plugins/maxine-agents/lib/home-dir.sh" /bin/bash -c '. "$LIB"; . "$HOMELIB"; devloop_home_dir' 2>&1)
ok=1
case "$got" in "$ti"/devloop-hermetic-logs.*/*) ;; *) ok=0 ;; esac
report "(i) devloop_home_dir points under the scratch root, not the real home" $((1 - ok))

if [ "$fail" -ne 0 ]; then
    echo "check-hermetic-git: $fail failure(s)" >&2
    exit 1
fi
echo "check-hermetic-git: all passed"
