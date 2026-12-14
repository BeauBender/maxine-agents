#!/bin/bash
# tests/check-post-merge-latency.sh -- LOOP195: hooks/post-merge-publish.sh (PostToolUse on every Bash
# command) stays fast on long commands, and still sees a real merge.
#
#   1. a ~1 MB command that cannot spell a merge (devloop_merge_cannot_spell clears it) runs through the
#      hook in under 1 s of user CPU, silently, publishing nothing and never calling gh;
#   1b. the same for a 30 KB one (past the 4096 gate, under the 32 KB scan cap): only the prefilter keeps
#      it from the quadratic scan;
#   2. a ~1 MB command that MAY spell one (the word "merge" in prose) is never tokenized: under 1 s too;
#   3. it is not silent when it exits 0 (gh prints no success line without a TTY, so the output cannot
#      show that no merge happened): a notice names the command to run by hand and nothing is published
#      (its pin is unread); a failed command (exit 1) stays silent;
#   4. a real merge is still detected below the cap: plain, spelled m'e'rge, and spelled m'e'rge in a
#      5 KB command (past the 4096-character prefilter gate), each reaches the merge handling (the PR-head notice).
# gh is a stub that only logs; no test reaches the real gh or a remote.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

pmh="$plugin_root/hooks/post-merge-publish.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-pm-latency.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
has_text() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

work="$tmp/work"
make_fixture_repo "$work" '{}'
git -C "$work" commit -q -m "dev-loop config"
sha=$(git -C "$work" rev-parse HEAD)

# a gh that only logs its arguments and fails: the real gh is never reached
ghbin="$tmp/ghbin"; mkdir -p "$ghbin"
ghlog="$tmp/gh.log"; : > "$ghlog"
printf '#!/bin/bash\necho "$*" >> "%s"\nexit 1\n' "${ghlog:?}" > "$ghbin/gh"
chmod +x "$ghbin/gh"
pmlog="$tmp/publish.log"; : > "$pmlog"
PMCMD='echo published >> "$PM_LOG"'

python3 - "$tmp" <<'PY'
import base64, os, sys
d = sys.argv[1]
b = base64.encodebytes(os.urandom(740000)).decode().replace("m", "n").replace("M", "N")   # random text may spell `merge`
open(d + "/clear.cmd", "w").write("bash <<EOF\n" + b + "EOF\n")
open(d + "/clear30k.cmd", "w").write("bash <<EOF\n" + ("abc def;ghi\n" * 2500) + "EOF\n")
open(d + "/maybe.cmd", "w").write("echo 'we should merge this later'\n" + ("a plain line of prose\n" * 45000))
pad = "echo " + ("x" * 5000) + "\n"
open(d + "/pad.txt", "w").write(pad)
PY
# LOOP336: a row's time is the hook's USER CPU (the hook and everything it waited for, perl times()), not the
# wall clock: a loaded host inflates the wall clock many times over, and the system time of copying a 1 MB
# payload through pipes and argv grows with the load too (user+sys 1.9 s at load 128, user under 1 s). A
# quadratic scan of these payloads -- the regression the rows guard -- is user time and still blows the
# budget. The perl watcher kills the hook at 300 s wall (rc 137); the label shows user and sys.
under_cpu() { perl -e 'exit($ARGV[0] < $ARGV[1] ? 0 : 1)' "$ucpu" "$1"; }   # under_cpu <secs>
# hook <command-file> <exit> <stdout-text> -- the payload is built first, so only the hook is timed
hook() {
    python3 -c 'import json,sys; sys.stdout.write(json.dumps({"tool_input": {"command": open(sys.argv[1]).read()}, "tool_response": {"exit_code": int(sys.argv[2]), "stdout": sys.argv[3]}, "cwd": sys.argv[4]}))' "$1" "$2" "$3" "$work" > "$tmp/payload.json"
    cpu=$(cd "$work" && perl -e 'my ($in, $of) = splice(@ARGV, 0, 2); my $pid = fork(); defined $pid or exit 125; if (!$pid) { open(STDIN, "<", $in) or exit 125; open(STDOUT, ">", $of) or exit 125; open(STDERR, ">&", \*STDOUT) or exit 125; exec { $ARGV[0] } @ARGV; exit 127 } local $SIG{ALRM} = sub { kill 9, $pid }; alarm 300; waitpid($pid, 0); my $st = $?; alarm 0; my @t = times; printf "%.2f %.2f %d", $t[2], $t[3], ($st & 127) ? 128 + ($st & 127) : $st >> 8' "$tmp/payload.json" "$tmp/hook.out" env PATH="$ghbin:$PATH" PM_LOG="$pmlog" MAXINE_AGENTS_MERGE_POSTMERGE="$PMCMD" /bin/bash "$pmh")
    rc=${cpu##* }; ucpu=${cpu%% *}; cpu="user ${ucpu}s sys $(printf '%s' "$cpu" | cut -d' ' -f2)s"; out=$(cat "$tmp/hook.out")
}
nothing_ran() { [ ! -s "$pmlog" ] && [ ! -s "$ghlog" ]; }

hook "$tmp/clear.cmd" 0 ""
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && nothing_ran && under_cpu 1; }
r=$?; report "a $(wc -c < "$tmp/clear.cmd" | tr -d ' ')-byte non-merge command passes in under 1 s, silent, nothing published, gh untouched (cpu: $cpu; rc $rc; ${out:0:80})" $r

hook "$tmp/clear30k.cmd" 0 ""
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && nothing_ran && under_cpu 1; }
r=$?; report "a $(wc -c < "$tmp/clear30k.cmd" | tr -d ' ')-byte non-merge command (under the scan cap, past the 4096 gate) is cleared by the prefilter in under 1 s (cpu: $cpu; rc $rc; ${out:0:80})" $r

hook "$tmp/maybe.cmd" 0 "done"
{ [ "$rc" -eq 0 ] && has_text "$out" "nothing published" && nothing_ran && under_cpu 1; }
r=$?; report "a $(wc -c < "$tmp/maybe.cmd" | tr -d ' ')-byte command that may spell a merge and exited 0 (empty output, as gh without a TTY) is announced, nothing published, under 1 s (cpu: $cpu; rc $rc; ${out:0:100})" $r

hook "$tmp/maybe.cmd" 0 "✓ Squashed and merged pull request #7 (x)"
{ [ "$rc" -eq 0 ] && has_text "$out" "nothing published" && nothing_ran && under_cpu 1; }
r=$?; report "an oversized command whose output reports a merged PR is announced too, nothing published, in under 1 s (cpu: $cpu; rc $rc; ${out:0:120})" $r

hook "$tmp/maybe.cmd" 1 "✓ Merged pull request #7"
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && nothing_ran; }
r=$?; report "an oversized command that failed (exit 1) stays silent (rc $rc; ${out:0:80})" $r

# a real merge below the cap still reaches the merge handling (the stub gh cannot read PR 7: a notice, no publish)
printf 'gh pr merge 7 --squash --match-head-commit %s' "$sha" > "$tmp/plain.cmd"
printf "gh pr m'e'rge 7 --squash --match-head-commit %s" "$sha" > "$tmp/quoted.cmd"
{ cat "$tmp/pad.txt"; cat "$tmp/quoted.cmd"; } > "$tmp/padded.cmd"
for c in plain quoted padded; do
    : > "$ghlog"
    hook "$tmp/$c.cmd" 0 ""
    { [ "$rc" -eq 0 ] && has_text "$out" "PR 7's recorded head" && [ ! -s "$pmlog" ]; }
    r=$?; report "a real merge ($c) is still detected: the merge is handled (PR 7 read, its unreadable head announced), nothing is published (cpu: $cpu; rc $rc; ${out:0:100})" $r
done

# a non-merge short command is unchanged: no output, gh untouched
: > "$ghlog"
printf 'git status' > "$tmp/short.cmd"
hook "$tmp/short.cmd" 0 ""
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && nothing_ran; }
r=$?; report "a short non-merge command is silent (rc $rc; ${out:0:80})" $r

if [ "$fail" -ne 0 ]; then echo "check-post-merge-latency: $fail check(s) FAILED" >&2; exit 1; fi
echo "check-post-merge-latency: ok"
