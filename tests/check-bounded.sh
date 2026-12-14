#!/bin/bash
# tests/check-bounded.sh -- selftest for plugins/maxine-agents/lib/bounded.sh (LOOP160): the one
# time box. `perl -e 'alarm N; exec @ARGV' gh ...` does not bound gh: after the exec the alarm
# goes to gh, and the Go runtime ignores SIGALRM. devloop_bounded runs the command in its own
# process group and TERM/KILLs the group at the bound.
#
#   - a command that ignores SIGALRM (a stand-in for gh) is stopped at the bound, rc 124,
#     on the perl path AND on the timeout fallback (no perl on PATH);
#   - its grandchildren do not outlive the bound;
#   - a quick command's rc and stdout pass through; a command that cannot start is not rc 0;
#   - no script, lib or hook still bounds `gh` with a plain alarm+exec (part 2: the hooks);
#   - TERM, INT or a SIGKILL of the box, or a box nested in a timed-out box, never leaves the
#     command running unbounded; a captured box returns as soon as the command is done.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$plugin_root/lib/bounded.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-bounded-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

perl_bin=$(command -v perl)
# a stand-in for gh: ignores SIGALRM, and leaves a grandchild that records it is still alive
cat >"$tmp/alrm-proof" <<EOF
#!$perl_bin
\$SIG{ALRM} = "IGNORE";
open(my \$g, ">", "$tmp/started"); close \$g;
if (fork() == 0) { select(undef, undef, undef, 1.5); open(my \$f, ">", "$tmp/grandchild-lived"); exit 0 }
sleep 10;
EOF
chmod +x "$tmp/alrm-proof"

# the old idiom really is unbounded for such a command (the reason for this lib)
SECONDS=0
( perl -e 'alarm 1; exec @ARGV' "$tmp/alrm-proof" ) & op=$!
sleep 2
if kill -0 "$op" 2>/dev/null; then report "fixture: a plain alarm+exec does not stop a SIGALRM-ignoring command" 0; else report "fixture: the plain alarm+exec stopped the command (the stand-in does not ignore SIGALRM)" 1; fi
{ kill -9 "$op"; pkill -9 -f "$tmp/alrm-proof"; wait "$op"; } 2>/dev/null
sleep 0.5; rm -f "$tmp/grandchild-lived"

# 1. perl path
rm -f "$tmp/started"
SECONDS=0
devloop_bounded 0.5 "$tmp/alrm-proof"; rc=$?
[ -f "$tmp/started" ]; report "perl path: the command really ran (not a vacuous rc)" $?
took=$SECONDS
{ [ "$rc" -eq 124 ] && [ "$took" -lt 4 ]; }; report "perl path: a SIGALRM-ignoring command is stopped at the bound (rc $rc, ${took}s)" $?
sleep 2
[ ! -f "$tmp/grandchild-lived" ]; report "perl path: its grandchild does not outlive the bound" $?
out=$(devloop_bounded 5 sh -c 'echo hi; exit 3'); rc=$?
{ [ "$rc" -eq 3 ] && [ "$out" = "hi" ]; }; report "perl path: a quick command's rc and stdout pass through (rc $rc, [$out])" $?
devloop_bounded 2 no-such-command-xyz 2>/dev/null; rc=$?
[ "$rc" -ne 0 ]; report "perl path: a command that cannot start is not a success (rc $rc)" $?

# 2. timeout fallback (no perl on PATH)
tbin="$tmp/no-perl-bin"; mkdir -p "$tbin"
tmo=$(command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null || true)
if [ -n "$tmo" ]; then
    for t in sh sleep; do p=$(command -v "$t") && ln -s "$p" "$tbin/$t"; done
    ln -s "$tmo" "$tbin/timeout"
    SECONDS=0
    ( PATH="$tbin"; devloop_bounded 1 "$tmp/alrm-proof" ); rc=$?
    took=$SECONDS
    { [ "$rc" -eq 124 ] && [ "$took" -lt 5 ]; }; report "timeout fallback: a SIGALRM-ignoring command is stopped (rc $rc, ${took}s)" $?
else
    echo "ok - timeout fallback: no timeout/gtimeout on this host, skipped"
fi

# 3. no script, lib or hook bounds gh with a plain alarm+exec -- inline
# (`perl -e 'alarm 10; exec @ARGV' gh ...`) or through a helper function of its own whose body
# is `alarm shift; exec @ARGV` (_sp_timebox before LOOP160) called on gh
dirs="$plugin_root/scripts $plugin_root/lib $plugin_root/hooks $repo_root/scripts"
left=$(grep -rn "alarm [0-9]*; exec @ARGV' gh" $dirs 2>/dev/null || true)
for f in $(grep -rl "alarm shift; exec @ARGV" $dirs 2>/dev/null); do
    for fn in $(awk '/^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{/ { n = $1; sub(/\(\).*/, "", n) }
                     /alarm shift; exec @ARGV/ && n != "" { print n }' "$f" | sort -u); do
        hits=$(grep -nE "(^|[^A-Za-z0-9_])$fn [^ ]+ (\"?\\\$gh_bin\"?|gh) " "$f" || true)
        [ -n "$hits" ] && left="$left $f:$fn"
    done
done
[ -z "$left" ]; report "no script, lib or hook bounds gh with a plain alarm+exec${left:+ (left: $left)}" $?
# ...and the probe this check is for would have caught the pre-LOOP160 helper
probe_f="$tmp/probe-helper.sh"
printf '%s\n' '_xx_timebox() {' '    perl -e '"'"'alarm shift; exec @ARGV'"'"' "$1" "$@"' '}' '_xx_timebox 30 "$gh_bin" api users/x' >"$probe_f"
fn_hit=$(awk '/^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{/ { n = $1; sub(/\(\).*/, "", n) }
              /alarm shift; exec @ARGV/ && n != "" { print n }' "$probe_f")
grep -qE "(^|[^A-Za-z0-9_])$fn_hit [^ ]+ (\"?\\\$gh_bin\"?|gh) " "$probe_f"; report "the helper scan finds an alarm helper called on gh (fixture)" $?

# 4. the watcher's other exits end the command too (LOOP160 review): TERM, INT or a SIGKILL of
# the box, or the box's caller dying, never leaves the command running unbounded
for sig in TERM INT KILL; do
    rm -f "$tmp/alive.$sig"
    ( devloop_bounded 30 /bin/sh -c "sleep 1.5; : > '$tmp/alive.$sig'" ) 2>/dev/null & bp=$!
    sleep 1
    w=$(pgrep -P "$bp" 2>/dev/null | head -1)
    [ -n "$w" ] && kill -"$sig" "$w" 2>/dev/null
    wait "$bp" 2>/dev/null
    sleep 2.5
    { [ -n "$w" ] && [ ! -f "$tmp/alive.$sig" ]; }; report "a $sig to the box ends the command it started (watcher ${w:-not found})" $?
done
rm -f "$tmp/alive.nest"
( devloop_bounded 0.5 /bin/bash -c ". '$plugin_root/lib/bounded.sh'; devloop_bounded 30 /bin/sh -c \"sleep 1.5; : > '$tmp/alive.nest'\"" ) 2>/dev/null
sleep 2.5
[ ! -f "$tmp/alive.nest" ]; report "a box inside a box that times out does not outlive the outer bound" $?
# the CALLER killed (an outer timeout, a hook's own bound) does not orphan the command
tmo1=$(command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null || true)
if [ -n "$tmo1" ]; then
    rm -f "$tmp/alive.caller"
    "$tmo1" 0.5 /bin/bash -c ". '$plugin_root/lib/bounded.sh'; devloop_bounded 30 /bin/sh -c \"sleep 1.5; : > '$tmp/alive.caller'\"" 2>/dev/null
    sleep 2.5
    [ ! -f "$tmp/alive.caller" ]; report "a killed caller does not leave the command running unbounded" $?
else
    echo "ok - killed caller: no timeout/gtimeout on this host, skipped"
fi
# a captured box returns as soon as the command is done (its sentinel holds no stdout, and
# the first poll is not a quarter second)
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
t0=$(ms); out=$(devloop_bounded 10 echo quick); t1=$(ms)
{ [ "$out" = quick ] && [ $((t1 - t0)) -lt 600 ]; }; report "a captured box returns when the command is done ($((t1 - t0)) ms)" $?
# a perl without Time::HiRes (a minimal install) still runs and bounds the command, on whole
# seconds, instead of failing to compile
mkdir -p "$tmp/nohires/Time"; printf 'die "no Time::HiRes in this perl\\n";\n1;\n' >"$tmp/nohires/Time/HiRes.pm"
out=$(PERL5LIB="$tmp/nohires" perl -e "$_DL_BOX_PERL" 5 echo ran 2>&1); rc=$?
{ [ "$rc" -eq 0 ] && [ "$out" = ran ]; }; report "a perl without Time::HiRes still runs the command (rc $rc, [$out])" $?
PERL5LIB="$tmp/nohires" perl -e "$_DL_BOX_PERL" 1 sleep 2 2>/dev/null; rc=$?
[ "$rc" -eq 124 ]; report "...and still bounds it (rc $rc)" $?
# an empty watcher program is a box failure (125), never `perl -e ""`'s silent rc 0
( _DL_BOX_PERL=""; devloop_bounded 5 sh -c 'echo ran; exit 3' >"$tmp/empty.out" 2>/dev/null ); rc=$?
{ [ "$rc" -eq 125 ] && [ ! -s "$tmp/empty.out" ]; }; report "an empty watcher program fails the box (rc $rc), not a silent success" $?
# the bound is not cut short: a command just under it always finishes (a whole-second clock
# fired up to 1 s early)
early=0
for _ in 1 2 3 4 5 6; do
    devloop_bounded 2 sleep 1.6 || early=$((early + 1))
done
[ "$early" -eq 0 ]; report "a 1.6 s command under a 2 s bound always finishes ($early of 6 cut short)" $?

if [ "$fail" -eq 0 ]; then echo "check-bounded: ok"; exit 0; fi
echo "check-bounded: $fail check(s) FAILED" >&2
exit 1
