#!/bin/bash
# tests/check-secret-hold.sh -- LOOP171: a secret-shaped added line holds the merge for a person,
# whatever risk.autoMergeCap says and in every risk.gate mode but off.
#
#   1. scripts/risk-tier.sh classify: with the cap at H, a change that adds a secret-shaped line
#      (risk.secretPatterns) reports merge=human and a secret-hold reason; the same line under a
#      risk.secretAllowPaths glob (a test fixture) does not.
#   2. hooks/guard-risk-tier.sh: under the default risk.gate=advisory and cap H, such a merge is
#      blocked with [reason=secret-hold]; the same change without the secret merges.
#   1b. the scan reads a TEXT diff with a header/content state machine: a forged "+++ b/README.md"
#      content line, a name git would quote, a NUL byte or a branch's own `-diff` attribute cannot
#      hide an added line, and a 20000-line file is scanned in linear time.
#   1c. a quote around the name or the value hides nothing, and `password = ""` is not held.
#   2b/2c. a default branch other than main is still the base (origin/HEAD), and a failing
#      `git diff --numstat` is a classify error that blocks -- never files=0.
#   3. scripts/merge-queue.sh holds on secrets>0 in every mode but off, and parses the verdict from its
#      anchored leading fields (a path name inside reasons= cannot supply merge=) -- scans.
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

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-secret-hold.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# built at run time so this file itself carries no secret-shaped literal
fake_key="AKIA""ABCDEFGHIJKLMNOP"

unset MAXINE_AGENTS_RISK_GATE MAXINE_AGENTS_RISK_AUTOMERGECAP MAXINE_AGENTS_RISK_UNATTENDEDCAP MAXINE_AGENTS_RISK_SECRETPATTERNS MAXINE_AGENTS_RISK_SECRETALLOWPATHS

work="$tmp/work"
make_fixture_repo "$work" '{"risk":{"autoMergeCap":"H","unattendedCap":"H"}}'
git -C "$work" commit -q -m "dev-loop config: cap H"
git -C "$work" branch -q -M main

# a branch that adds a secret-shaped line to a plain file
git -C "$work" checkout -q -b leak
printf 'aws_key = "%s"\n' "$fake_key" > "$work/settings.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "add a key"
HL=$(git -C "$work" rev-parse HEAD)
# a branch that adds the same line under a secretAllowPaths glob (tests/*)
git -C "$work" checkout -q -b fixture main
mkdir -p "$work/tests"
printf 'aws_key = "%s"\n' "$fake_key" > "$work/tests/fixture.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "add a fixture key"
# a branch with the same kind of change and no secret
git -C "$work" checkout -q -b clean main
printf 'aws_region = "eu-west-1"\n' > "$work/settings.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "plain setting"
HC=$(git -C "$work" rev-parse HEAD)

# 1. classify
v=$(cd "$work" && "$rt" classify --base main --head leak 2>/dev/null)
case "$v" in *"cap=H merge=human"*"secrets=1"*"secret-hold"*) r=0 ;; *) r=1 ;; esac
report "classify: cap H, a secret-shaped line -> merge=human, secret-hold (got: ${v:0:120})" $r
v=$(cd "$work" && "$rt" classify --base main --head fixture 2>/dev/null)
case "$v" in *"merge=auto"*"secrets=0"*) r=0 ;; *) r=1 ;; esac
report "classify: the same line under risk.secretAllowPaths (tests/*) is not held (got: ${v:0:100})" $r
v=$(cd "$work" && "$rt" classify --base main --head clean 2>/dev/null)
case "$v" in *"merge=auto"*"secrets=0"*) r=0 ;; *) r=1 ;; esac
report "classify: the change without a secret auto-merges at cap H (got: ${v:0:100})" $r

# 1b. the scan cannot be fooled by the diff's own syntax (LOOP171 security review)
add_branch() { # add_branch <name> <file> <printf-format> [args...]
    local b="$1" f="$2" fmt="$3"; shift 3
    git -C "$work" checkout -q -b "$b" main
    mkdir -p "$(dirname "$work/$f")"
    # shellcheck disable=SC2059 # the format is the fixture
    printf "$fmt" "$@" > "$work/$f"
    git -C "$work" add -A && git -C "$work" commit -q -m "$b"
}
# an added line that reads "+++ b/README.md" in the diff does not make the next line README.md's
add_branch forged s.txt '++ b/README.md\nk=%s\n' "$fake_key"
v=$(cd "$work" && "$rt" classify --base main --head forged 2>/dev/null)
case "$v" in *"secrets=1"*"secret-hold"*) r=0 ;; *) r=1 ;; esac
report "scan: a forged '+++ b/README.md' content line does not hide the next line (got: ${v:0:110})" $r
# a name git would quote is still scanned
add_branch quoted "$(printf 'caf\303\251.txt')" 'k=%s\n' "$fake_key"
v=$(cd "$work" && "$rt" classify --base main --head quoted 2>/dev/null)
case "$v" in *"secrets=1"*) r=0 ;; *) r=1 ;; esac
report "scan: a file whose name git would quote is scanned (got: ${v:0:110})" $r
# a NUL byte does not turn a text secret into an unscanned binary
add_branch nul s.bin 'k=%s\000\n' "$fake_key"
v=$(cd "$work" && "$rt" classify --base main --head nul 2>/dev/null)
case "$v" in *"secrets=1"*) r=0 ;; *) r=1 ;; esac
report "scan: a NUL byte in the file does not hide the line (got: ${v:0:110})" $r
# a `-diff` attribute added by the same branch does not hide it either (classify in that checkout)
git -C "$work" checkout -q -b attr main
printf 's.txt -diff\n' > "$work/.gitattributes"
printf 'k=%s\n' "$fake_key" > "$work/s.txt"
git -C "$work" add -A && git -C "$work" commit -q -m attr
v=$(cd "$work" && "$rt" classify --base main --head attr 2>/dev/null)
case "$v" in *"secrets=1"*) r=0 ;; *) r=1 ;; esac
report "scan: a branch's own '-diff' attribute does not hide the line (got: ${v:0:110})" $r
# an invalid UTF-8 byte on the key's own line does not hide it under a UTF-8 locale
add_branch badutf s2.txt 'k=%s\377\n' "$fake_key"
for loc in C.UTF-8 C; do
    v=$(cd "$work" && LC_ALL=$loc "$rt" classify --base main --head badutf 2>/dev/null)
    case "$v" in *"secrets=1"*) r=0 ;; *) r=1 ;; esac
    report "scan: an invalid UTF-8 byte on the key's line does not hide it (LC_ALL=$loc; got: ${v:0:90})" $r
done
# an operator's colour or no-prefix diff config does not blind the scan (hermetic-git hides the real
# config, so inject it the way git reads it from the environment)
for kv in color.ui=always color.diff=always diff.noprefix=true; do
    v=$(cd "$work" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${kv%%=*}" GIT_CONFIG_VALUE_0="${kv#*=}" "$rt" classify --base main --head leak 2>/dev/null)
    case "$v" in *"secrets=1"*"secret-pattern(settings.txt)"*) r=0 ;; *) r=1 ;; esac
    report "scan: git config $kv does not hide the line or its path (got: ${v:0:100})" $r
done
# a spaced file name under an allow glob is still allow-listed (git's trailing TAB is stripped)
add_branch spaced "docs/a b.md" 'k=%s\n' "$fake_key"
v=$(cd "$work" && "$rt" classify --base main --head spaced 2>/dev/null)
case "$v" in *"secrets=0"*) r=0 ;; *) r=1 ;; esac
report "scan: 'docs/a b.md' still matches the *.md allow glob (got: ${v:0:100})" $r
# ...and a name git would quote under an allow glob is allow-listed by its real name (LOOP193)
add_branch quotedallow "$(printf 'tests/fixt\303\274re.txt')" 'k=%s\n' "$fake_key"
v=$(cd "$work" && "$rt" classify --base main --head quotedallow 2>/dev/null)
case "$v" in *"secrets=0"*) r=0 ;; *) r=1 ;; esac
report "scan: 'tests/fixtüre.txt' still matches the tests/* allow glob (got: ${v:0:100})" $r
# a large added file is scanned in linear time (one grep pass), well inside a hook's budget
git -C "$work" checkout -q -b big main
i=0; : > "$work/big.txt"
while [ "$i" -lt 20000 ]; do echo "line $i of plain text"; i=$((i + 1)); done >> "$work/big.txt"
printf 'k=%s\n' "$fake_key" >> "$work/big.txt"
git -C "$work" add -A && git -C "$work" commit -q -m big
SECONDS=0
v=$(cd "$work" && "$rt" classify --base main --head big 2>/dev/null)
took=$SECONDS
case "$v" in *"secrets=1"*) r=0 ;; *) r=1 ;; esac
{ [ "$r" -eq 0 ] && [ "$took" -lt 20 ]; }
report "scan: a 20000-line added file is scanned in ${took}s and its one secret found" $?
git -C "$work" checkout -q main

# 1c. a quoted value is held like a bare one, and an ordinary line with a quote is not. Each line is
# built from two parts, so that this file carries no secret-shaped line
n=0
quote_row() { # <secrets expected> <first part> <second part>
    n=$((n + 1))
    add_branch "quote$n" conf.txt '%s%s\n' "$2" "$3"
    v=$(cd "$work" && "$rt" classify --base main --head "quote$n" 2>/dev/null)
    case "$v" in *" secrets=$1 "*) r=0 ;; *) r=1 ;; esac
    report "quotes: secrets=$1 for ${2}... (got: ${v:0:100})" $r
}
quote_row 1 'password = "correct' 'horsebattery"'
quote_row 1 "password = 'correct" "horsebattery'"
quote_row 1 'API_KEY="9f8e7d' '6c5b4a39281706"'
quote_row 1 '"token": "abcdef' 'abcdef1234"'
quote_row 1 'aws_secret_access_key = abcdef' 'ghijklmnop1234'
quote_row 0 'password = "' '"'
quote_row 0 'token: "' 'short"'
quote_row 0 'token != "previous' 'TokenValue"'
quote_row 0 'token=$GITHUB' '_TOKEN_VALUE'
git -C "$work" checkout -q main

# 2. the guard, default risk.gate=advisory, review/merge legs waived from the environment
legs_off="MAXINE_AGENTS_GATE_PRREQUIRES=[] MAXINE_AGENTS_MERGE_REQUIRES=[] MAXINE_AGENTS_MERGE_CICHECKS=off"
guard() { # guard <branch> <head>
    git -C "$work" checkout -q "$1"
    # shellcheck disable=SC2086 # $legs_off is a list of env assignments
    printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$2" "$work" \
        | (cd "$work" && env $legs_off /bin/bash "$grt") 2>&1
}
out=$(guard leak "$HL"); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a secret-shaped line is blocked under risk.gate=advisory and cap H (rc $rc; ${out:0:90})" $?
out=$(guard clean "$HC"); rc=$?
[ "$rc" -eq 0 ]; report "guard: the same change without the secret merges (rc $rc; ${out:0:80})" $?

# 2b. a default branch other than main (LOOP171 review): with origin/HEAD -> origin/master, classify
# without --base and the guard both diff the PR head against master, so the hold still fires
mo="$tmp/master-origin.git"; mw="$tmp/master-work"
git init -q --bare "$mo"
make_fixture_repo "$mw" '{"risk":{"autoMergeCap":"H","unattendedCap":"H"}}'
git -C "$mw" commit -q -m "dev-loop config: cap H"
git -C "$mw" branch -q -M master
git -C "$mw" remote add origin "$mo"; git -C "$mw" push -q origin master 2>/dev/null
git -C "$mo" symbolic-ref HEAD refs/heads/master   # a real remote's HEAD names its default branch
git -C "$mw" remote set-head origin master >/dev/null 2>&1
git -C "$mw" checkout -q -b leak
printf 'aws_key = "%s"\n' "$fake_key" > "$mw/settings.txt"
git -C "$mw" add -A && git -C "$mw" commit -q -m "add a key"
MH=$(git -C "$mw" rev-parse HEAD)
v=$(cd "$mw" && "$rt" classify --head leak 2>/dev/null)
case "$v" in *"merge=human"*"secrets=1"*) r=0 ;; *) r=1 ;; esac
report "classify: origin/HEAD -> origin/master, no --base: the head is diffed against master (got: ${v:0:110})" $r
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$MH" "$mw" \
    | (cd "$mw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a repo on master still holds the secret (rc $rc; ${out:0:90})" $?
# a local branch literally named "origin/master" (gh pr checkout of a PR whose head branch has that
# name) at the leak head must not stand in for refs/remotes/origin/master as the base
git -C "$mw" branch -q origin/master "$MH" 2>/dev/null
git -C "$mw" checkout -q origin/master 2>/dev/null
v=$(cd "$mw" && "$rt" classify --head HEAD 2>/dev/null)
case "$v" in *"secrets=1"*) r=0 ;; *) r=1 ;; esac
report "classify: a local branch named origin/master is not the base (got: ${v:0:100})" $r
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$MH" "$mw" \
    | (cd "$mw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: ...and the merge from that checkout still holds the secret (rc $rc; ${out:0:80})" $?
git -C "$mw" checkout -q leak

# 2d. no default branch at all (only a local trunk: no origin, no main) blocks as unclassifiable --
# never a working-tree classify that sees nothing (LOOP171 correctness re-confirm)
tw="$tmp/trunk-only"
make_fixture_repo "$tw" '{"risk":{"autoMergeCap":"H","unattendedCap":"H"}}'
git -C "$tw" commit -q -m "dev-loop config: cap H"
git -C "$tw" branch -q -M trunk
git -C "$tw" checkout -q -b leak
printf 'aws_key = "%s"\n' "$fake_key" > "$tw/settings.txt"
git -C "$tw" add -A && git -C "$tw" commit -q -m "add a key"
TH=$(git -C "$tw" rev-parse HEAD)
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$TH" "$tw" \
    | (cd "$tw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"no default branch resolves"*"git remote set-head origin -a"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: no default branch (a local trunk only) blocks as unclassifiable and names set-head (rc $rc; ${out:0:90})" $?

# ...nor when refs/remotes/origin/main does not exist (origin/HEAD unset, origin/main never
# fetched): the short name then resolves to the local branch, which must not become the base --
# the guard fails closed as unclassifiable (LOOP171 spec/security final)
uw="$tmp/unfetched"
git clone -q -b master "$mo" "$uw" 2>/dev/null
git -C "$uw" remote set-head origin -d >/dev/null 2>&1
git -C "$uw" checkout -q -b origin/main
printf 'aws_key = "%s"\n' "$fake_key" > "$uw/settings.txt"
git -C "$uw" add -A && git -C "$uw" commit -q -m "add a key"
UH=$(git -C "$uw" rev-parse HEAD)
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$UH" "$uw" \
    | (cd "$uw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a local branch origin/main with no refs/remotes/origin/main is never the base; the remote's HEAD is (rc $rc; ${out:0:90})" $?

# ...and a repo with no origin whose PR head is a local branch named origin/main still diffs
# against its real main (full-ref candidates, no short name)
nw="$tmp/no-origin"
make_fixture_repo "$nw" '{"risk":{"autoMergeCap":"H","unattendedCap":"H"}}'
git -C "$nw" commit -q -m "dev-loop config: cap H"
git -C "$nw" branch -q -M main
git -C "$nw" checkout -q -b origin/main
printf 'aws_key = "%s"\n' "$fake_key" > "$nw/settings.txt"
git -C "$nw" add -A && git -C "$nw" commit -q -m "add a key"
NH=$(git -C "$nw" rev-parse HEAD)
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$NH" "$nw" \
    | (cd "$nw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: no origin, PR head a local branch origin/main, real main present -> diffed against main, held (rc $rc; ${out:0:80})" $?

# ...nor a local branch or tag literally named "refs/remotes/origin/main" when that ref is absent:
# a candidate counts only when the exact ref exists
for kind in branch tag; do
    xw="$tmp/literal-$kind"
    make_fixture_repo "$xw" '{"risk":{"autoMergeCap":"H","unattendedCap":"H"}}'
    git -C "$xw" commit -q -m "dev-loop config: cap H"
    git -C "$xw" branch -q -M main
    git -C "$xw" checkout -q -b leak
    printf 'aws_key = "%s"\n' "$fake_key" > "$xw/settings.txt"
    git -C "$xw" add -A && git -C "$xw" commit -q -m "add a key"
    XH=$(git -C "$xw" rev-parse HEAD)
    git -C "$xw" "$kind" refs/remotes/origin/main "$XH" >/dev/null 2>&1
    out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$XH" "$xw" \
        | (cd "$xw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
    case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
    { [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
    report "guard: a $kind named refs/remotes/origin/main at the head is not the base (rc $rc; ${out:0:70})" $?
done

# ...nor a local branch named main that is the PR head, in a repo whose origin default is master
# and whose origin/HEAD is unset: with an origin, a local main is never the base
lw="$tmp/local-main"
git clone -q -b master "$mo" "$lw" 2>/dev/null
git -C "$lw" remote set-head origin -d >/dev/null 2>&1
git -C "$lw" checkout -q -b main
printf 'aws_key = "%s"\n' "$fake_key" > "$lw/settings.txt"
git -C "$lw" add -A && git -C "$lw" commit -q -m "add a key"
LH=$(git -C "$lw" rev-parse HEAD)
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$LH" "$lw" \
    | (cd "$lw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: with an origin, a local main that is the PR head is never the base (rc $rc; ${out:0:80})" $?

# ...nor the PR's own branch on origin named main, when origin's default is master and origin/HEAD
# is unset (init + remote add + fetch): refs/remotes/origin/main then IS the PR head -- a head the
# base already contains is blocked, never diffed as empty
mh="$tmp/main-head-origin.git"; git init -q --bare "$mh"
git -C "$mh" symbolic-ref HEAD refs/heads/master
git -C "$mw" push -q "$mh" master:master leak:main 2>/dev/null
fw="$tmp/fetch-layout"; git init -q "$fw"
git -C "$fw" remote add origin "$mh"; git -C "$fw" fetch -q origin 2>/dev/null
# git 2.48+ creates origin/HEAD on fetch (remote.origin.followRemoteHEAD); these rows model the
# older layout where it is unset, so drop it whatever the git version
git -C "$fw" remote set-head origin -d >/dev/null 2>&1
FH=$(git -C "$fw" rev-parse refs/remotes/origin/main)
git -C "$fw" checkout -q --detach "$FH"
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$FH" "$fw" \
    | (cd "$fw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: origin's branch main as the PR head (origin default master, no set-head) is held (rc $rc; ${out:0:80})" $?
# ...and a PR stacked on origin's main (the secret is on origin's main, the head adds one harmless
# commit): the remote's HEAD (master) is the base, not the origin/main guess
git -C "$fw" checkout -q -b feat
printf 'harmless\n' > "$fw/notes.txt"; git -C "$fw" add -A && git -C "$fw" commit -q -m harmless
SH=$(git -C "$fw" rev-parse HEAD)
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$SH" "$fw" \
    | (cd "$fw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a PR stacked on origin's main is diffed against the remote's HEAD (rc $rc; ${out:0:80})" $?
# ...a remote that cannot answer blocks, never guesses
git -C "$fw" remote set-url origin "$tmp/no-such-remote.git"
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$SH" "$fw" \
    | (cd "$fw" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"the remote's default branch could not be read"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: with origin/HEAD unset and the remote unreachable, the merge blocks (rc $rc; ${out:0:80})" $?
# ...and a remote named upstream (no origin): a local main that is the PR head is not the base
uu="$tmp/upstream-named"
git clone -q -o upstream -b master "$mo" "$uu" 2>/dev/null
git -C "$uu" checkout -q -b main
printf 'aws_key = "%s"\n' "$fake_key" > "$uu/settings.txt"
git -C "$uu" add -A && git -C "$uu" commit -q -m "add a key"
UUH=$(git -C "$uu" rev-parse HEAD)
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$UUH" "$uu" \
    | (cd "$uu" && env $legs_off /bin/bash "$grt") 2>&1); rc=$?
# LOOP272: upstream is the only remote, so it names the default branch: the head is diffed against
# refs/remotes/upstream/master and the key is held (LOOP271 blocked here at the lookup instead; two
# remotes with none chosen still do, tests/check-doc-only.sh).
case "$out" in *"reason=secret-hold"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: a remote not named origin never makes the local main the base (rc $rc; ${out:0:80})" $?

# 2c. a git diff --numstat that fails is a classify error, never an empty change (LOOP171 review)
shim="$tmp/shim"; mkdir -p "$shim"
real_git=$(command -v git)
printf '#!/bin/bash\ncase " $* " in *" --numstat "*) echo "fatal: cannot fork" >&2; exit 128 ;; esac\nexec "%s" "$@"\n' "$real_git" > "$shim/git"
chmod +x "$shim/git"
v=$(cd "$work" && PATH="$shim:$PATH" "$rt" classify --base main --head leak 2>&1); rc=$?
{ [ "$rc" -eq 2 ] && case "$v" in *"cannot be classified"*) true ;; *) false ;; esac; }
report "classify: a failing git diff --numstat exits 2, not files=0 (rc $rc; ${v:0:90})" $?
git -C "$work" checkout -q leak
out=$(printf '{"tool_input":{"command":"gh pr merge --squash --match-head-commit %s"},"cwd":"%s"}' "$HL" "$work" \
    | (cd "$work" && env PATH="$shim:$PATH" $legs_off /bin/bash "$grt") 2>&1); rc=$?
case "$out" in *"could not evaluate (classify the head's risk tier)"*) r=0 ;; *) r=1 ;; esac
{ [ "$rc" -eq 2 ] && [ "$r" -eq 0 ]; }
report "guard: ...and the merge blocks as unclassifiable (rc $rc; ${out:0:90})" $?
git -C "$work" checkout -q main

# 3. merge-queue (scans)
grep -q '\[ "\$risk_gate" = "block" \] || \[ "\${risk_secrets:-0}" -gt 0 \]' "$mq"
report "merge-queue holds on secrets>0 in every risk.gate mode but off" $?
left=$(grep -nE "sed -n 's/\.\*merge=" "$mq" || true)
[ -z "$left" ]; report "merge-queue parses merge= from the anchored leading fields, not a greedy sed${left:+ (left: $left)}" $?

if [ "$fail" -gt 0 ]; then
    echo "check-secret-hold: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-secret-hold: ok"
