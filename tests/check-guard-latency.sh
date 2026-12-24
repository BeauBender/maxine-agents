#!/bin/bash
# tests/check-guard-latency.sh -- LOOP166: hooks/guard-risk-tier.sh stays fast and never waits on a
# prompt.
#
#   1. lib/merge-cmd.sh devloop_merge_cannot_spell: "clear" only for text no word of which can spell
#      a merge (quotes, backslashes, `$`, newlines between the letters; $'...' / $"..." quoting);
#      perl absent -> doubt. devloop_cmd_may_move_dir: "no" only for text no word of which can change
#      the directory (cd/pushd/popd/source/., -C, GIT_DIR, $'...'), over-inclusive by design; perl
#      absent -> maybe. devloop_cmd_dir_targets: each literal cd/pushd/-C target once; over 64 -> rc 2.
#   2. the guard: a ~1 MB non-merge command (a heredoc fed to bash, a long quoted argument, a dense
#      run of quotes) passes in under 1 s of user CPU in an adopted repo, where the bash detectors took minutes;
#      a long command that DOES spell a merge (m'e'rge, me\rge, $'\x6derge', a backslash-newline)
#      is still gated; one over the 32 KB scan limit that may spell a merge is blocked unscanned
#      at once in an adopted repo, passes in an unadopted one and under risk.gate=off, and a merge
#      just under the limit is scanned as before; a 1 MB merge dense in ';' segments is not parsed for
#      its run dir (blocked at once when adopted, passes at once when not); an over-cap merge that cds
#      into the adopted repo from an unadopted one is blocked, whatever wraps the cd (a heredoc piped to
#      bash, a here-string, a `<<` in a comment), and so is one from an unadopted payload cwd when the
#      hook process's cwd is adopted, and so is one whose relative cd target resolves only after an
#      earlier cd (also logically: `cd a/link && cd ..` returns to a), or whose target holds byte
#      0x85, or that reaches a directory whose name holds a newline; 1 MB of short lines under UTF-8 is
#      blocked at once; a ~48 KB merge whose body is prose in a quoted heredoc passes in an unadopted
#      repo; the cap counts bytes, not characters.
#   3. hooks.json gives guard-risk-tier a timeout no lower than the host's 600 s default (a timed-out
#      PreToolUse hook does not block the call), above its own worst case: 200 s of bounded calls
#      (10 s to name the repository gh resolves for the merge + 10 s for one PR read over REST (a PR number's head; LOOP213) + 60 s main-current fetch + 30 s CI read over REST + 30 s ls-remote --symref +
#      60 s default-branch fetch, LOOP171) plus the capped detector scan and run-dir parse.
#   4. the boxed main-current fetch cannot prompt: ssh runs with BatchMode=yes (a stub that would
#      hang without it), unless the operator set their own ssh command, which is left alone.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

grt="$plugin_root/hooks/guard-risk-tier.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-guard-latency.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# --- 1. the prefilter ---------------------------------------------------------------------------
(
    . "$plugin_root/lib/config.sh"
    . "$plugin_root/lib/merge-cmd.sh"
    spell() { # spell <label> <want: clear|maybe> <text>
        local got=maybe
        devloop_merge_cannot_spell "$3" && got=clear
        [ "$got" = "$2" ]; report "prefilter: $1 -> $2 (got $got)" $?
    }
    spell "plain text" clear "echo hello world; ls -la /tmp"
    spell "a literal merge" maybe "git merge origin/main"
    spell "upper case" maybe "echo MERGE"
    spell "single quotes inside the word" maybe "gh pr m'e'rge 5"
    spell "double quotes inside the word" maybe 'gh pr "mer"ge 5'
    spell "a backslash inside the word" maybe 'gh pr me\rge 5'
    spell "a backslash-newline inside the word" maybe "gh pr mer\\
ge 5"
    spell "ANSI-C quoting anywhere" maybe "gh pr \$'\\x6d'erge 5"
    spell "locale quoting anywhere" maybe "echo \$\"x\""
    spell "a REST pulls/<n>/merge path" maybe "gh api -X PUT repos/o/r/pulls/5/merge"
    moves() { # moves <label> <want: maybe|no> <text>
        local got=no
        devloop_cmd_may_move_dir "$3" && got=maybe
        [ "$got" = "$2" ]; report "may-move-dir: $1 -> $2 (got $got)" $?
    }
    moves "plain text" no "echo hello; gh pr merge 5 --squash"
    moves "a leading cd" maybe "cd /x && gh pr merge 5"
    moves "a quoted cd" maybe 'c""d /x; gh pr merge 5'
    moves "pushd" maybe "pushd /x; gh pr merge 5"
    moves "git -C" maybe "git -C /x status; gh pr merge 5"
    moves "a . command" maybe "x; . ./env.sh; gh pr merge 5"
    moves "a double-quoted . command" maybe 'x; "." ./env.sh; gh pr merge 5'
    moves "a single-quoted . command" maybe "x; '.' ./env.sh; gh pr merge 5"
    moves "a backslashed . command" maybe 'x; \. ./env.sh; gh pr merge 5'
    moves "a . command before a backtick" maybe 'x; .`:` ./env.sh; gh pr merge 5'
    moves "a . command before a redirect" maybe "x; .&>/dev/null ./env.sh; gh pr merge 5"
    moves "a . command after a case pattern" maybe "case x in x). ./env.sh;; esac; gh pr merge 5"
    moves "a path with a dot" no "cat ./a.b; gh pr merge 5"
    moves "relative paths and a sentence" no "ls ../x; ./run.sh; echo done. ok; gh pr merge 5"
    moves "prose in a quoted heredoc (over-inclusive: judged as an unprovable chain)" maybe "gh pr merge 5 --body-file - <<'EOF'
Run the tests (see the plan). Keep \`gh pr view\`. Source: CI/CD.
cd /x
EOF"
    moves "prose in a single-quoted argument (over-inclusive)" maybe "gh pr merge 5 --body 'see the plan). Source: x. cd y'"
    moves "a quoted heredoc fed to bash" maybe "bash <<'EOF'
cd /x
gh pr merge 5
EOF"
    moves "a quoted heredoc piped to sh on its opener line" maybe "cat <<'EOF' | sh
cd /x
gh pr merge 5
EOF"
    moves "a quoted argument to bash -c" maybe "bash -c 'cd /x; gh pr merge 5'"
    moves "a cd inside a command substitution in double quotes" maybe 'gh pr merge 5 --body "$(cd /x; cat f)"'
    moves "a cd between two double-quoted spans" maybe 'echo "a b"; cd /x; echo "c d"'
    moves "a \$NAME between the letters" maybe 'c$E""d /x; gh pr merge 5'
    moves "GIT_DIR" maybe "GIT_DIR=/x/.git gh pr merge 5"
    moves "ANSI-C quoting" maybe "echo \$'x'; gh pr merge 5"
    moves "cd inside a word" no "decode abcd; gh pr merge 5"
    tg=$(devloop_cmd_dir_targets "cd /a && x; pushd b; cd /a; git -C c st; foocd d" | tr '\n' ' ')
    [ "$tg" = "/a b c" ]; report "dir-targets: the literal cd/pushd/-C targets, each once (got '$tg')" $?
    tg=$(devloop_cmd_dir_targets "$(printf 'cd /x/\303\205pps/y && z')")
    [ "$tg" = "$(printf '/x/\303\205pps/y')" ]; report "dir-targets: a byte 0x85 inside a target (UTF-8 for A-ring) does not cut it (got '$tg')" $?
    many=""; i=0; while [ "$i" -lt 70 ]; do many="${many}cd d$i; "; i=$((i + 1)); done
    rc=0; devloop_cmd_dir_targets "$many" >/dev/null || rc=$?
    [ "$rc" -eq 2 ]; report "dir-targets: more than 64 targets -> rc 2 (got $rc)" $?
    nopl="$tmp/noperl"; mkdir -p "$nopl"
    got=maybe
    ( PATH="$nopl"; hash -r; devloop_merge_cannot_spell "echo hello" ) && got=clear
    [ "$got" = maybe ]; report "prefilter: perl absent -> doubt, never clear (got $got)" $?
    got=no
    ( PATH="$nopl"; hash -r; devloop_cmd_may_move_dir "echo hello" ) && got=maybe
    [ "$got" = maybe ]; report "may-move-dir: perl absent -> maybe (got $got)" $?
    exit "$fail"
)
fail=$((fail + $?))

# --- 2. the guard on long commands --------------------------------------------------------------
work="$tmp/work"
make_fixture_repo "$work" '{}'
git -C "$work" commit -q -m "dev-loop config"
legs="MAXINE_AGENTS_GATE_PRREQUIRES=[] MAXINE_AGENTS_MERGE_CICHECKS=off"
guard() { # guard <command-file> [env...] -- the command is read from a file (it is large)
    local f="$1"; shift
    python3 -c 'import json,sys; sys.stdout.write(json.dumps({"tool_input": {"command": open(sys.argv[1]).read()}, "cwd": sys.argv[2]}))' "$f" "$work" \
        | (cd "$work" && env "$@" /bin/bash "$grt") 2>&1
}
python3 - "$tmp" <<'PY'
import base64, os, sys
d = sys.argv[1]
b = base64.encodebytes(os.urandom(740000)).decode().replace("m", "n").replace("M", "N")   # random text may spell `merge`
open(d + "/bash-heredoc.cmd", "w").write("bash <<EOF\n" + b + "EOF\n")
open(d + "/long-arg.cmd", "w").write("git commit -m '" + ("a plain commit message line\n" * 37000) + "'")
open(d + "/dense.cmd", "w").write("echo " + ("'a' \"b\" \\c \\\n" * 75000))
pad = "echo " + ("x" * 6000) + "\n"
open(d + "/m-quoted.cmd", "w").write(pad + "gh pr m'e'rge --squash")
open(d + "/m-backslash.cmd", "w").write(pad + "gh pr me\\rge --squash")
open(d + "/m-bsnl.cmd", "w").write(pad + "gh pr mer\\\nge --squash")
open(d + "/m-ansi.cmd", "w").write(pad + "gh pr $'\\x6d'erge --squash")
PY
# LOOP336: a row's time is the hook's USER CPU (the hook and everything it waited for, perl times()), not
# the wall clock. A loaded Mac took 1.1-14 s of wall clock for these hooks, and their system time (copying
# the 1 MB payload through pipes and argv, fork/exec) grew with the host load too: user+sys measured 0.9-5 s
# across loads 9-120 while user stayed well inside each budget. A quadratic detector or parse -- the
# regression these rows guard; it took minutes on these payloads -- is user time and still blows the
# budget. The perl watcher kills a hung hook (rc 137) at 1200 s wall: the longest row
# takes about 85 s of CPU, five times that on 8 cores at a load of 40. A limit of 320 s CPU on each process,
# above the largest budget, ends a slow hook before that.
under_cpu() { perl -e 'exit($ARGV[0] < $ARGV[1] ? 0 : 1)' "$ucpu" "$1"; }   # under_cpu <secs>
timed_guard() { # timed_guard <command-file> <dir> [env...] -- the payload is built first, so only the hook is timed
    local f="$1" d="$2"; shift 2
    python3 -c 'import json,sys; sys.stdout.write(json.dumps({"tool_input": {"command": open(sys.argv[1]).read()}, "cwd": sys.argv[2]}))' "$f" "$d" > "$tmp/payload.json"
    # the hook process's own cwd is GRT_PROC_CWD, if set
    cpu=$(cd "${GRT_PROC_CWD:-$d}" && ulimit -t 320 && perl -e 'my ($in, $of) = splice(@ARGV, 0, 2); my $pid = fork(); defined $pid or exit 125; if (!$pid) { open(STDIN, "<", $in) or exit 125; open(STDOUT, ">", $of) or exit 125; open(STDERR, ">&", \*STDOUT) or exit 125; exec { $ARGV[0] } @ARGV; exit 127 } local $SIG{ALRM} = sub { kill 9, $pid }; alarm 1200; waitpid($pid, 0); my $st = $?; alarm 0; my @t = times; printf "%.2f %.2f %d", $t[2], $t[3], ($st & 127) ? 128 + ($st & 127) : $st >> 8' "$tmp/payload.json" "$tmp/guard.out" env "$@" /bin/bash "$grt")
    rc=${cpu##* }; ucpu=${cpu%% *}; cpu="user ${ucpu}s sys $(printf '%s' "$cpu" | cut -d' ' -f2)s"; out=$(cat "$tmp/guard.out")
}
for c in bash-heredoc long-arg dense; do
    # shellcheck disable=SC2086 # $legs is a list of env assignments
    timed_guard "$tmp/$c.cmd" "$work" $legs
    { [ "$rc" -eq 0 ] && [ -z "$out" ] && under_cpu 1; }
    r=$?; report "guard: a $(wc -c < "$tmp/$c.cmd" | tr -d ' ')-byte non-merge command ($c) passes in under 1 s (cpu: $cpu; rc $rc; ${out:0:80})" $r
done

# a command over the scan limit that may spell a merge is never scanned (the quadratic scan could
# outlast the hook timeout, and a killed hook lets the command through): blocked at once in an
# adopted tree, let through in an unadopted one, and by risk.gate=off
python3 - "$tmp" <<'PY'
import sys
d = sys.argv[1]
open(d + "/big-merge.cmd", "w").write("gh pr merge 5 --squash --body '" + ("a long merge body line\n" * 45000) + "'")
open(d + "/mid-merge.cmd", "w").write("gh pr merge 5 --squash --body '" + ("x" * 30000) + "'")
PY
# shellcheck disable=SC2086
timed_guard "$tmp/big-merge.cmd" "$work" $legs
{ [ "$rc" -eq 2 ] && has_text "$out" "may spell a merge" && has_text "$out" "reason=merge-cannot-evaluate" && under_cpu 5; }
r=$?; report "guard: a $(wc -c < "$tmp/big-merge.cmd" | tr -d ' ')-byte real merge is blocked unscanned, at once (cpu: $cpu; rc $rc; ${out:0:110})" $r
plain="$tmp/plain"; mkdir -p "$plain"; git -C "$plain" init -q; git -C "$plain" commit -q --allow-empty -m init
timed_guard "$tmp/big-merge.cmd" "$plain"
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && under_cpu 5; }
r=$?; report "guard: the same command in an unadopted repo passes, unscanned (cpu: $cpu; rc $rc; ${out:0:80})" $r
# LOOP189: an over-cap merge that names a repo with -R, from an unadopted repo, is read by the same
# linear pass and blocks there too -- in an adopted session: the hook starts in $workc, adopted by its
# committed config only (a session outside every adopted repository makes no named-repository comparison)
workc="$tmp/workc"
make_fixture_repo "$workc" '{"enabled": true}' >/dev/null 2>&1
git -C "$workc" commit -q -m "dev-loop config"
git -C "$workc" checkout -q -b drop-config
git -C "$workc" rm -q .claude/maxine-agents.json
git -C "$workc" commit -q -m "drop the config"
python3 -c 'import sys; open(sys.argv[1], "w").write("gh pr merge 5 -R o/adopted --squash --body \x27" + "x" * 40000 + "\x27")' "$tmp/big-named.cmd"
GRT_PROC_CWD="$workc" timed_guard "$tmp/big-named.cmd" "$plain"
{ [ "$rc" -eq 2 ] && has_text "$out" "the merge names o/adopted" && under_cpu 5; }
r=$?; report "guard: an over-cap merge naming a repo with -R, in an unadopted repo of an adopted session, is blocked (rc $rc; ${out:0:110})" $r
# the reader stays linear on quoted text full of gh words after its last "merge"
python3 -c 'import sys; open(sys.argv[1], "w").write("echo \x27merge " + "gh " * 40000 + "\x27; gh pr merge 5 -R o/adopted")' "$tmp/gh-words.cmd"
GRT_PROC_CWD="$workc" timed_guard "$tmp/gh-words.cmd" "$plain"
{ [ "$rc" -eq 2 ] && has_text "$out" "the merge names o/adopted" && under_cpu 5; }
r=$?; report "guard: a 120 KB quoted run of gh words is read in linear time (rc $rc; cpu: $cpu; ${out:0:80})" $r
# a subscript of many ${...} spans cannot make the reader backtrack (each span reads one way only)
python3 -c 'import sys; open(sys.argv[1], "w").write("gh pr merge 5 -R o/adopted; a[" + "${a}" * 40 + "]=x =-R; echo done")' "$tmp/sub-bomb.cmd"
GRT_PROC_CWD="$workc" timed_guard "$tmp/sub-bomb.cmd" "$plain"
{ [ "$rc" -eq 2 ] && has_text "$out" "the merge names o/adopted" && under_cpu 5; }
r=$?; report "guard: a subscript of 40 \${...} spans is read without backtracking (rc $rc; cpu: $cpu; ${out:0:80})" $r
python3 -c 'import sys; open(sys.argv[1], "w").write(" a[" + "${x}" * 65 + "]=-R; gh pr merge 5 --squash")' "$tmp/sub-k65.cmd"
GRT_PROC_CWD="$workc" timed_guard "$tmp/sub-k65.cmd" "$plain"
{ [ "$rc" -eq 0 ] && under_cpu 5; }
r=$?; report "guard: a subscript past the 64-item bound fails fast and names nothing, in an adopted session (rc $rc; cpu: $cpu; ${out:0:80})" $r
# shellcheck disable=SC2086
timed_guard "$tmp/big-merge.cmd" "$work" $legs MAXINE_AGENTS_RISK_GATE=off
{ [ "$rc" -eq 0 ] && [ -z "$out" ]; }
r=$?; report "guard: risk.gate=off lets it through (rc $rc; ${out:0:80})" $r
# the run-dir parse is per segment: an over-cap command dense in segments is not parsed either -- in an
# adopted repo it is blocked at once, in an unadopted one it passes at once; one that cds into an
# adopted repo from an unadopted cwd is blocked (which tree it merges in cannot be told in time)
python3 - "$tmp" <<'PY'
import sys
d = sys.argv[1]
open(d + "/seg-merge.cmd", "w").write("gh pr merge 5 --squash\n" + "a;" * 500000)
open(d + "/cd-merge.cmd", "w").write("cd WORK && gh pr merge 5 --squash --body '" + ("x" * 40000) + "'")
PY
# shellcheck disable=SC2086
timed_guard "$tmp/seg-merge.cmd" "$work" $legs
{ [ "$rc" -eq 2 ] && has_text "$out" "may spell a merge" && under_cpu 5; }
r=$?; report "guard: a 1 MB merge dense in ';' segments is blocked at once, not parsed (cpu: $cpu; rc $rc; ${out:0:100})" $r
timed_guard "$tmp/seg-merge.cmd" "$plain"
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && under_cpu 5; }
r=$?; report "guard: the same command in an unadopted repo passes at once (cpu: $cpu; rc $rc; ${out:0:80})" $r
sed "s#WORK#$work#" "$tmp/cd-merge.cmd" > "$tmp/cd-merge2.cmd"
timed_guard "$tmp/cd-merge2.cmd" "$plain"
{ [ "$rc" -eq 2 ] && has_text "$out" "a directory of an adopted repository" && under_cpu 5; }
r=$?; report "guard: an over-cap merge that cds into the adopted repo from an unadopted one is blocked (cpu: $cpu; rc $rc; ${out:0:100})" $r

# an over-cap command that may change directory is an unprovable chain, judged as the parse judges one:
# a cd target in an adopted repo blocks whatever wraps it (a heredoc piped to bash, a here-string, a
# `<<` in a comment), and so does an adopted hook-process cwd
pad=$(python3 -c 'print("#" + "x" * 40000)')
printf '%s\ncat <<%sEOF%s | bash\ncd %s\ngh pr merge 5\nEOF\n' "$pad" "'" "'" "$work" > "$tmp/pipe-bash.cmd"
printf '%s\ncat <<<x\ncd %s\ngh pr merge 5\nx\n' "$pad" "$work" > "$tmp/herestring.cmd"
printf '%s\necho hi # <<X\ncd %s\ngh pr merge 5\nX\n' "$pad" "$work" > "$tmp/comment-heredoc.cmd"
for c in pipe-bash herestring comment-heredoc; do
    timed_guard "$tmp/$c.cmd" "$plain"
    { [ "$rc" -eq 2 ] && has_text "$out" "a directory of an adopted repository" && under_cpu 5; }
    r=$?; report "guard: an over-cap merge that cds into the adopted repo inside $c is blocked (rc $rc; ${out:0:90})" $r
done
# a relative target that only resolves after an earlier cd, and a target whose name holds byte 0x85
par="$tmp/par"; mkdir -p "$par"
make_fixture_repo "$par/adopted2" '{}'; git -C "$par/adopted2" commit -q -m "dev-loop config"
ring="$tmp/$(printf '\303\205')pps"; mkdir -p "$ring"
make_fixture_repo "$ring/repo" '{}'; git -C "$ring/repo" commit -q -m "dev-loop config"
printf '%s\ncd %s && cd adopted2 && gh pr merge 5\n' "$pad" "$par" > "$tmp/rel-chain.cmd"
printf '%s\ncd .. && cd work && gh pr merge 5\n' "$pad" > "$tmp/up-chain.cmd"
printf '%s\ncd %s && gh pr merge 5\n' "$pad" "$ring/repo" > "$tmp/ring.cmd"
# bash's cd is logical: through a symlink, `..` climbs back to the link's parent
sl="$tmp/sl"; mkdir -p "$sl" "$tmp/elsewhere/deep"
make_fixture_repo "$sl/a" '{}'; git -C "$sl/a" commit -q -m "dev-loop config"
ln -s "$tmp/elsewhere/deep" "$sl/a/link"
printf '%s\ncd %s/a/link && cd .. && gh pr merge 5\n' "$pad" "$sl" > "$tmp/link-up.cmd"
# a directory whose name holds a newline cannot be listed
nld="$tmp/nl"$'\n'"dir"; mkdir -p "$nld"; ln -s "$nld" "$tmp/nllink"   # not $(printf): it strips the newline
make_fixture_repo "$nld/adoptedn" '{}'; git -C "$nld/adoptedn" commit -q -m "dev-loop config"
printf '%s\ncd %s/nllink && cd adoptedn && gh pr merge 5\n' "$pad" "$tmp" > "$tmp/nl-link.cmd"
timed_guard "$tmp/nl-link.cmd" "$plain"
{ [ "$rc" -eq 2 ] && has_text "$out" "holds a newline"; }
r=$?; report "guard: an over-cap cd into a directory whose name holds a newline is blocked (rc $rc; ${out:0:90})" $r
for c in rel-chain up-chain ring link-up; do
    timed_guard "$tmp/$c.cmd" "$plain"
    { [ "$rc" -eq 2 ] && has_text "$out" "a directory of an adopted repository" && under_cpu 5; }
    r=$?; report "guard: an over-cap merge whose cd chain ($c) reaches an adopted repo is blocked (rc $rc; ${out:0:90})" $r
done
# ...but only where the run-dir parse would look at the chain: an adopted payload cwd decides first, so
# risk.gate=off still lets an over-cap merge that cds within the repo through
mkdir -p "$work/sub"
printf '%s\ncd sub && gh pr merge 5\n' "$pad" > "$tmp/cd-sub.cmd"
# shellcheck disable=SC2086
timed_guard "$tmp/cd-sub.cmd" "$work" $legs MAXINE_AGENTS_RISK_GATE=off
{ [ "$rc" -eq 0 ] && [ -z "$out" ]; }
r=$?; report "guard: risk.gate=off lets an over-cap merge that cds within the adopted repo through (rc $rc; ${out:0:90})" $r
printf '%s\nsource ./env.sh; gh pr merge 5\n' "$pad" > "$tmp/source-merge.cmd"
GRT_PROC_CWD="$work" timed_guard "$tmp/source-merge.cmd" "$plain"
{ [ "$rc" -eq 2 ] && under_cpu 5; }
r=$?; report "guard: an over-cap merge that may move, from an unadopted payload cwd, is blocked when the hook process's cwd is adopted (rc $rc; ${out:0:90})" $r
timed_guard "$tmp/source-merge.cmd" "$plain"
{ [ "$rc" -eq 0 ] && [ -z "$out" ]; }
r=$?; report "guard: the same command with both cwds unadopted and no adopted target passes (rc $rc; ${out:0:80})" $r

# no step before the block is quadratic in the command under UTF-8 either (a dead `${command//\n/;}`
# took minutes on 1 MB of short lines there); prose that mentions a merge and names no adopted cd
# target passes in an unadopted repo
utf8=$(locale -a 2>/dev/null | grep -i -m1 'utf-*8$' || true)
python3 - "$tmp" <<'PY'
import sys
d = sys.argv[1]
open(d + "/lines-merge.cmd", "w").write("gh pr merge 5 --squash --body '" + ("x\n" * 500000) + "'")
para = "This change fixes the merge step (see the plan). It keeps `gh pr view`. Source: CI/CD.\n"
open(d + "/prose-merge.cmd", "w").write("gh pr merge 5 --squash --body-file - <<'EOF'\n" + para * 560 + "EOF\n")
PY
if [ -n "$utf8" ]; then
    # shellcheck disable=SC2086
    timed_guard "$tmp/lines-merge.cmd" "$work" $legs LC_ALL="$utf8"
    { [ "$rc" -eq 2 ] && has_text "$out" "may spell a merge" && under_cpu 5; }
    r=$?; report "guard: 1 MB of short lines under $utf8 is blocked at once (cpu: $cpu; rc $rc; ${out:0:80})" $r
else
    echo "ok - guard: no UTF-8 locale installed -- the short-lines case is skipped"
fi
GRT_PROC_CWD="$workc" timed_guard "$tmp/prose-merge.cmd" "$plain"
{ [ "$rc" -eq 0 ] && [ -z "$out" ] && under_cpu 5; }
r=$?; report "guard: a $(wc -c < "$tmp/prose-merge.cmd" | tr -d ' ')-byte merge whose body is prose in a quoted heredoc passes in an unadopted repo of an adopted session (cpu: $cpu; rc $rc; ${out:0:80})" $r

# the cap is in bytes, whatever the locale: 20000 two-byte characters (40000 bytes) are over it
utf8=$(locale -a 2>/dev/null | grep -i -m1 'utf-*8$' || true)
if [ -n "$utf8" ]; then
    python3 -c 'import sys; open(sys.argv[1], "w", encoding="utf-8").write("gh pr merge 5 --squash --body \x27" + "\u00e9" * 20000 + "\x27")' "$tmp/mb-merge.cmd"
    # shellcheck disable=SC2086
    timed_guard "$tmp/mb-merge.cmd" "$work" $legs LC_ALL="$utf8"
    { [ "$rc" -eq 2 ] && has_text "$out" "may spell a merge" && under_cpu 5; }
    r=$?; report "guard: 20000 two-byte characters ($utf8) count as 40000 bytes, over the cap: blocked unscanned (rc $rc; ${out:0:110})" $r
else
    echo "ok - guard: no UTF-8 locale installed -- the multibyte cap case is skipped"
fi
# shellcheck disable=SC2086
timed_guard "$tmp/mid-merge.cmd" "$work" $legs
{ [ "$rc" -eq 2 ] && ! has_text "$out" "may spell a merge" && under_cpu 300; }
r=$?; report "guard: a $(wc -c < "$tmp/mid-merge.cmd" | tr -d ' ')-byte merge, under the limit, is scanned and gated as before (cpu: $cpu; rc $rc; ${out:0:110})" $r
for c in m-quoted m-backslash m-bsnl m-ansi; do
    # shellcheck disable=SC2086
    out=$(guard "$tmp/$c.cmd" $legs); rc=$?
    case "$out" in *"[guard-risk-tier] BLOCKED"*) r=0 ;; *) r=1 ;; esac
    { [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
    report "guard: a long command that spells a merge ($c) is still gated (rc $rc; ${out:0:90})" $?
done

# --- 3. hooks.json timeout ----------------------------------------------------------------------
to=$(python3 -c '
import json, sys
h = json.load(open(sys.argv[1]))
for ev in h["hooks"].values():
    for m in ev:
        for x in m.get("hooks", []):
            if x.get("command", "").endswith("/hooks/guard-risk-tier.sh\""):
                print(x.get("timeout", 0)); sys.exit(0)
print(0)' "$plugin_root/hooks/hooks.json")
[ "$to" -ge 600 ]; report "hooks.json: guard-risk-tier sets a timeout no lower than the host default of 600 s, above its worst case of 200 s of bounded calls plus the capped scan (got ${to}s)" $?

# --- 4. the main-current fetch never prompts ----------------------------------------------------
stub="$tmp/stub"; mkdir -p "$stub"
# an ssh that "prompts" (hangs) unless BatchMode=yes is among its arguments
cat > "$stub/ssh" <<EOF
#!/bin/bash
case " \$* " in
    *" BatchMode=yes "*) echo "batch" >> "$tmp/ssh.log"; echo "Permission denied (publickey)." >&2; exit 255 ;;
esac
echo "prompted" >> "$tmp/ssh.log"; sleep 40; exit 255
EOF
cat > "$stub/own-ssh" <<EOF
#!/bin/bash
echo "own \$*" >> "$tmp/ssh.log"; exit 255
EOF
chmod +x "$stub/ssh" "$stub/own-ssh"
git -C "$work" remote add origin "ssh://git@example.invalid/x.git"
H=$(git -C "$work" rev-parse HEAD)
printf 'gh pr merge --squash --match-head-commit %s' "$H" > "$tmp/merge.cmd"
: > "$tmp/ssh.log"
SECONDS=0
# shellcheck disable=SC2086
out=$(guard "$tmp/merge.cmd" $legs PATH="$stub:$PATH"); rc=$?
took=$SECONDS
case "$out" in *"reason=merge-fetch-failed"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ] && [ "$took" -lt 20 ] && grep -qx batch "$tmp/ssh.log"; }
r=$?; report "fetch: ssh runs with BatchMode=yes and fails at once, not at the 60 s bound (rc $rc, ${took}s, ssh: $(tr '\n' ' ' < "$tmp/ssh.log"))" $r
: > "$tmp/ssh.log"
# shellcheck disable=SC2086
out=$(guard "$tmp/merge.cmd" $legs PATH="$stub:$PATH" GIT_SSH_COMMAND="$stub/own-ssh"); rc=$?
{ [ "$rc" -eq 2 ] && grep -q '^own ' "$tmp/ssh.log" && ! grep -q BatchMode "$tmp/ssh.log"; }
r=$?; report "fetch: an operator's own GIT_SSH_COMMAND is used as set (rc $rc, ssh: $(tr '\n' ' ' < "$tmp/ssh.log"))" $r
: > "$tmp/ssh.log"
git -C "$work" config core.sshCommand "$stub/own-ssh"
# shellcheck disable=SC2086
out=$(guard "$tmp/merge.cmd" $legs PATH="$stub:$PATH"); rc=$?
git -C "$work" config --unset core.sshCommand
{ [ "$rc" -eq 2 ] && grep -q '^own ' "$tmp/ssh.log" && ! grep -q BatchMode "$tmp/ssh.log"; }
r=$?; report "fetch: an operator's core.sshCommand is used as set, no BatchMode forced over it (rc $rc, ssh: $(tr '\n' ' ' < "$tmp/ssh.log"))" $r
# the risk-tier base lookup (LOOP171: origin/HEAD unset -> ls-remote --symref origin HEAD) is boxed
# the same way: with main-current not required, the guard reaches it, and it must not prompt either
: > "$tmp/ssh.log"
SECONDS=0
# shellcheck disable=SC2086
out=$(guard "$tmp/merge.cmd" $legs 'MAXINE_AGENTS_MERGE_REQUIRES=["head-pinned"]' PATH="$stub:$PATH"); rc=$?
took=$SECONDS
{ [ "$rc" -eq 2 ] && [ "$took" -lt 20 ] && grep -qx batch "$tmp/ssh.log" && ! grep -q prompted "$tmp/ssh.log"; }
r=$?; report "base lookup: ls-remote runs with BatchMode=yes and fails at once (rc $rc, ${took}s, ssh: $(tr '\n' ' ' < "$tmp/ssh.log"); $(printf '%s' "$out" | head -1 | cut -c1-100))" $r

if [ "$fail" -gt 0 ]; then
    echo "check-guard-latency: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-guard-latency: ok"
