#!/bin/bash
# tests/check-commit-guards.sh -- selftest for
# plugins/maxine-agents/hooks/guard-commit-branch.sh and
# plugins/maxine-agents/hooks/deny-agent-background.sh (LOOP6).
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
gcb="$plugin_root/hooks/guard-commit-branch.sh"
dab="$plugin_root/hooks/deny-agent-background.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-commit-guards-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

[ -x "$gcb" ] || report "guard-commit-branch.sh is executable" 1
[ -x "$dab" ] || report "deny-agent-background.sh is executable" 1

bash_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"; }
bg_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s","run_in_background":true},"cwd":"%s"}' "$1" "$2"; }

# ===========================================================================
# guard-commit-branch.sh
# ===========================================================================

# 1. On-switch: no maxine-agents.json -> exit 0, zero output.
work="$tmp/work"
make_fixture_repo "$work"
out=$(bash_payload "git commit -m x" "$work" | (cd "$work" && "$gcb") 2>&1)
rc=$?
report "gcb on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "gcb on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 2. On "main" (a protected branch by default) -> commit ALLOWED.
work2="$tmp/work2"
make_fixture_repo "$work2" '{"enabled": true}'
out=$(bash_payload "git commit -m x" "$work2" | (cd "$work2" && "$gcb") 2>&1)
report "gcb: commit on protected branch 'main' -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 3. On a non-protected branch with worktree.required unset (default false) -> commit ALLOWED.
git -C "$work2" checkout -q -b worktree-agent-xyz
out=$(bash_payload "git commit -m x" "$work2" | (cd "$work2" && "$gcb") 2>&1)
rc=$?
report "gcb: commit on non-protected branch, worktree.required off -> ALLOWED (exit 0)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "gcb: commit on non-protected branch, worktree.required off -> no output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 3b. Same branch with worktree.required true -> BLOCKED, message names both knobs.
work3b="$tmp/work3b"
make_fixture_repo "$work3b" '{"enabled": true, "worktree": {"required": true}}'
git -C "$work3b" checkout -q -b worktree-agent-xyz
out=$(bash_payload "git commit -m x" "$work3b" | (cd "$work3b" && "$gcb") 2>&1)
rc=$?
report "gcb: non-protected branch, worktree.required true -> BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *guards.protectedBranches*worktree.required*) report "gcb: block message names guards.protectedBranches and worktree.required" 0 ;;
    *) report "gcb: block message names both knobs (got: $out)" 1 ;;
esac

# 3c. A repo on master, knob off, default protectedBranches -> ALLOWED.
work3c="$tmp/work3c"
make_fixture_repo "$work3c" '{"enabled": true}'
git -C "$work3c" checkout -q -B master
out=$(bash_payload "git commit -m x" "$work3c" | (cd "$work3c" && "$gcb") 2>&1)
rc=$?
report "gcb: commit on 'master' with default protectedBranches, knob off -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# 3d. worktree.required true, current branch protected -> ALLOWED (the default entry, then a listed one).
work3d="$tmp/work3d"
make_fixture_repo "$work3d" '{"enabled": true, "worktree": {"required": true}, "guards": {"protectedBranches": ["main", "release"]}}'
git -C "$work3d" checkout -q -B main
out=$(bash_payload "git commit -m x" "$work3d" | (cd "$work3d" && "$gcb") 2>&1); rc=$?
report "gcb: worktree.required true, on protected 'main' -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
git -C "$work3d" checkout -q -b release
out=$(bash_payload "git commit -m x" "$work3d" | (cd "$work3d" && "$gcb") 2>&1); rc=$?
report "gcb: worktree.required true, on listed 'release' -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# 4. Custom guards.protectedBranches includes the current branch -> ALLOWED.
work4="$tmp/work4"
make_fixture_repo "$work4" '{"enabled": true, "guards": {"protectedBranches": ["main", "release"]}}'
git -C "$work4" checkout -q -b release
out=$(bash_payload "git commit -m x" "$work4" | (cd "$work4" && "$gcb") 2>&1)
report "gcb: custom protectedBranches includes current branch -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 5. .expected-branch sentinel mismatch blocks a commit even on a protected branch.
mkdir -p "$work2/.claude"
git -C "$work2" checkout -q main
echo "some-other-branch" > "$work2/.claude/.expected-branch"
out=$(bash_payload "git commit -m x" "$work2" | (cd "$work2" && "$gcb") 2>&1)
rc=$?
report "gcb: .expected-branch mismatch -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
rm -f "$work2/.claude/.expected-branch"

# 6. Jurisdiction: a foreign cd-target is never gated.
foreign="$tmp/foreign"
make_fixture_repo "$foreign"
# work3b has the knob on and sits on a non-protected branch, so only the jurisdiction check lets this through.
out=$(bash_payload "cd $foreign && git commit -m x" "$work3b" | (cd "$work3b" && "$gcb") 2>&1)
report "gcb: jurisdiction skips a foreign cd-target" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# ===========================================================================
# deny-agent-background.sh
# ===========================================================================

# 7. On-switch: no maxine-agents.json -> exit 0, zero output, even for a
#    would-be-denied backgrounded call from an agent-worktree cwd.
work5="$tmp/work5"
make_fixture_repo "$work5"
agent_cwd="$work5/.claude/worktrees/agent-q1"
mkdir -p "$agent_cwd"
out=$(bg_payload "sleep 100" "$agent_cwd" | (cd "$work5" && "$dab") 2>&1)
rc=$?
report "dab on-switch: no maxine-agents.json -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "dab on-switch: zero output" "$([ -z "$out" ] && echo 0 || echo 1)"

# 8. guards.agentBackground=false (the default): even WITH maxine-agents.json,
#    a backgrounded call from an agent-worktree cwd is ALLOWED (guard off).
work6="$tmp/work6"
make_fixture_repo "$work6" '{"enabled": true}'
agent_cwd6="$work6/.claude/worktrees/agent-q2"
mkdir -p "$agent_cwd6"
out=$(bg_payload "sleep 100" "$agent_cwd6" | (cd "$work6" && "$dab") 2>&1)
report "dab: guards.agentBackground=false (default) -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 9. guards.agentBackground=true: a backgrounded call from an agent-worktree
#    cwd IS denied.
work7="$tmp/work7"
make_fixture_repo "$work7" '{"enabled": true, "guards": {"agentBackground": true}}'
agent_cwd7="$work7/.claude/worktrees/agent-q3"
mkdir -p "$agent_cwd7"
out=$(bg_payload "sleep 100" "$agent_cwd7" | (cd "$work7" && "$dab") 2>&1)
rc=$?
report "dab: guards.agentBackground=true from agent worktree -> DENIED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# 10. guards.agentBackground=true, but a NON-agent-worktree cwd (e.g. the
#     main checkout) -> ALLOWED (the guard only scopes to agent worktrees).
out=$(bg_payload "sleep 100" "$work7" | (cd "$work7" && "$dab") 2>&1)
report "dab: guards.agentBackground=true from the main checkout -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# 11. Shell-level backgrounding (trailing bare '&') is also caught.
out=$(bash_payload "sleep 100 &" "$agent_cwd7" | (cd "$work7" && "$dab") 2>&1)
rc=$?
report "dab: trailing bare '&' (shell-level backgrounding) -> DENIED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# 12. A trailing '&&' is NOT backgrounding -> ALLOWED.
out=$(bash_payload "echo hi &&" "$agent_cwd7" | (cd "$work7" && "$dab") 2>&1)
report "dab: trailing '&&' is not backgrounding -> ALLOWED" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"

# =========================================================================
# 13. AI-team S5: MULTI-LINE .expected-branch. Any listed line (blank
#     lines + #-comments ignored) is allowed; unlisted still blocks; a
#     single-line file behaves exactly as before (covered by case 5).
# =========================================================================
work13="$tmp/work13"
make_fixture_repo "$work13"
cur13=$(git -C "$work13" rev-parse --abbrev-ref HEAD)
mkdir -p "$work13/.claude"
# Protect the fixture's ACTUAL branch (main or master depending on the
# ambient init.defaultBranch) so the protected-branch leg passes and the
# SENTINEL leg is what these cases exercise.
printf '{"enabled": true, "guards": {"protectedBranches": ["%s"]}}' "$cur13" > "$work13/.claude/maxine-agents.json"
{
    echo "# swarm lanes in flight"
    echo "lane-one"
    echo ""
    echo "$cur13"
    echo "lane-two"
} > "$work13/.claude/.expected-branch"
out=$(bash_payload "git commit -m x" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: multi-line sentinel -- current branch listed among several -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

{
    echo "lane-one"
    echo "lane-two"
} > "$work13/.claude/.expected-branch"
out=$(bash_payload "git commit -m x" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: multi-line sentinel -- current branch NOT listed -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
case "$out" in
    *"+1 more"*) report "gcb: multi-entry block message summarizes the list" 0 ;;
    *) report "gcb: expected '+1 more' in the block message (got: $out)" 1 ;;
esac

out=$(bash_payload "git checkout lane-two" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: checkout to a LISTED lane branch -> ALLOWED" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
out=$(bash_payload "git checkout rogue-branch" "$work13" | (cd "$work13" && "$gcb") 2>&1); rc=$?
report "gcb: checkout to an UNLISTED branch -> BLOCKED" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
rm -f "$work13/.claude/.expected-branch"

# =========================================================================
# 14. worktree.required on: the main checkout is never detached. The text of a
#     command decides the sentinel legs, so quoted words are refused as well.
#     g14_row <want rc> <label> <cwd> <command>
# =========================================================================
g14="$tmp/work14"
g14_wt="$tmp/work14-lane"
g14_on='{"enabled": true, "worktree": {"required": true}}'
make_fixture_repo "$g14" "$g14_on"
git -C "$g14" checkout -q -B main
git -C "$g14" tag v1
git -C "$g14" commit -q --allow-empty -m second
git -C "$g14" branch topic
git -C "$g14" branch both
git -C "$g14" tag both
git -C "$g14" tag clash
: > "$g14/clash"
: > "$g14/file"
make_fixture_worktree "$g14" "$g14_wt" lane
g14_sha=$(git -C "$g14" rev-parse HEAD~1)
g14_hook="$gcb"
g14_nl='
'
g14_run() { # g14_run <cwd> <command> -> g14_rc, g14_out
    local j
    j=$(printf '%s\n' "$2" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{ printf "%s%s", (NR > 1 ? "\\n" : ""), $0 }')
    g14_out=$(bash_payload "$j" "$1" | (cd "$1" && "$g14_hook") 2>&1); g14_rc=$?
}
g14_row() {
    g14_run "$3" "$4"
    [ "$g14_rc" -eq "$1" ]; report "gcb: $2 -> rc $1 (got rc $g14_rc${g14_out:+: ${g14_out%%"$g14_nl"*}})" $?
}
g14_detach() { # g14_detach <label> <command> <commit the message must name>
    g14_row 2 "$1" "$g14" "$2"
    case "$g14_out" in
        *"worktree add --detach "*" $3"*) report "gcb: $1: the message shows the scratch worktree at $3" 0 ;;
        *) report "gcb: $1: no scratch worktree command for $3 in [$g14_out]" 1 ;;
    esac
}

# the three forms, in the main checkout
g14_detach "git checkout --detach" "git checkout --detach" HEAD
g14_detach "git checkout --detach <sha>" "git checkout --detach $g14_sha" "$g14_sha"
g14_detach "git switch --detach" "git switch --detach" HEAD
g14_detach "git switch --detach <sha>" "git switch --detach $g14_sha" "$g14_sha"
g14_detach "git checkout <sha>" "git checkout $g14_sha" "$g14_sha"
g14_detach "git checkout <tag>" "git checkout -q v1" v1
g14_detach "git checkout HEAD~1" "git checkout HEAD~1" "HEAD~1"
g14_detach "git switch -d" "git switch -d v1" v1

# the message is pasted into a shell, and git allows such a tag
g14_tag='v1;echo${IFS}INJECTED'
git -C "$g14" tag "$g14_tag"
g14_row 2 "a tag with shell characters" "$g14" "git checkout --detach '$g14_tag'"
case "$g14_out" in
    *"worktree add --detach "*' v1\;echo\$\{IFS\}INJECTED'*) report "gcb: the suggested command quotes the tag" 0 ;;
    *) report "gcb: the suggested command does not quote the tag: [$g14_out]" 1 ;;
esac

# a commit in a variable is printed as it was written, or the pasted command names no commit
g14_detach "a commit in a variable" 'git checkout --detach "$SHA"' '"$SHA"'

# other spellings of the same commands
g14_row 2 "global options before the subcommand" "$g14" "git --no-pager -c advice.detachedHead=false checkout --detach"
g14_row 2 "--git-dir of the main checkout" "$g14" "git --git-dir=.git checkout --detach"
g14_row 2 "env and command in front" "$g14" "env A=1 command git checkout --detach"
g14_row 2 "the last of several commands" "$g14" "git status && git fetch; git checkout --detach"
g14_row 2 "a string given to bash -c" "$g14" "bash -c 'git checkout --detach'"
g14_row 2 "a cd that comes after it" "$g14" "git checkout --detach && cd $g14_wt"
g14_row 2 "git -C <main checkout> from a linked worktree" "$g14_wt" "git -C $g14 checkout --detach"
g14_row 2 "cd <main checkout> from a linked worktree" "$g14_wt" "cd $g14 && git checkout --detach"

# a linked worktree may be detached
g14_row 0 "git checkout --detach in a linked worktree" "$g14_wt" "git checkout --detach"
g14_row 0 "git switch --detach in a linked worktree" "$g14_wt" "git switch --detach $g14_sha"
g14_row 0 "git checkout <sha> in a linked worktree" "$g14_wt" "git checkout $g14_sha"
g14_row 0 "git -C <linked worktree> from the main checkout" "$g14" "git -C $g14_wt checkout --detach"
g14_row 0 "cd <linked worktree> from the main checkout" "$g14" "cd $g14_wt && git checkout --detach $g14_sha"
g14_row 0 "a directory with no static value" "$g14" "git -C \"\$WT\" checkout --detach"
g14_row 0 "a foreign repository" "$g14" "git -C $foreign checkout --detach"
g14_row 0 "a string git runs in each submodule" "$g14" "git submodule foreach 'git checkout --detach'"
g14_row 0 "GIT_DIR of a foreign repository" "$g14" "GIT_DIR=$foreign/.git git checkout --detach"

# what does not detach
while IFS='|' read -r g14_label g14_cmd; do
    [ -n "$g14_label" ] || continue
    g14_row 0 "$g14_label" "$g14" "$g14_cmd"
done <<G14_EOF
a file after --|git checkout -- file
a file|git checkout file
a file from a commit|git checkout $g14_sha -- file
a file from a commit, no --|git checkout v1 file
the protected branch|git switch main
the protected branch by checkout|git checkout main
another branch|git checkout topic
a branch that is also a tag|git checkout both
a tag that is also a file, which git refuses|git checkout clash
the previous branch|git checkout -
the previous branch by its number|git checkout @{-1}
HEAD itself|git checkout HEAD
a new branch at a commit|git checkout -b new $g14_sha
a word that names nothing|git checkout nothing-of-that-name
a word with no static value|git checkout "\$SHA"
a detached linked worktree|git worktree add --detach $tmp/scratch14 $g14_sha
G14_EOF

# a text that names a detaching form runs none
g14_table() { # g14_table <want rc> <label> -- a row per command on stdin, separated by a line %%
    local c="" line
    while IFS= read -r line; do
        if [ "$line" != "%%" ]; then c="$c${c:+$g14_nl}$line"; continue; fi
        g14_row "$1" "$2: ${c%%"$g14_nl"*}" "$g14" "$c"; c=""
    done
}
g14_table 0 "a quoted detaching form" <<'G14_EOF'
echo 'git checkout --detach'
%%
rg -n 'git switch --detach' docs | head -5
%%
cat > brief.md <<'EOF'
Never run `git checkout --detach` or git checkout v1 here.
EOF
%%
git commit -m "$(cat <<'EOF'
say why git checkout --detach and git checkout v1 are refused
EOF
)"
%%
G14_EOF

# A later command is judged only as far as the ones before it leave that open. The last branch change here went from a
# detached HEAD back to main, so that `-` names a commit until the next switch.
git -C "$g14" checkout -q "$g14_sha"
git -C "$g14" checkout -q main
mkdir -p "$g14/plain"
g14_table 2 "the state before the line decides" <<'G14_EOF'
git checkout -
%%
cd plain && git checkout v1
%%
git checkout topic && git checkout --detach
%%
G14_EOF
g14_table 0 "an earlier command changes what the word or directory means" <<'G14_EOF'
git checkout topic && make && git checkout -
%%
git switch topic; git checkout @{-1}
%%
gh pr checkout 5 && git checkout -
%%
cd plain && git clone -q https://example.invalid/x.git . && git checkout v1
%%
cd plain && git init -q && git checkout v1
%%
git submodule update --init && cd plain && git checkout v1
%%
G14_EOF
g14_row 0 "a function body, which runs where it is called" "$g14" "function f {
git checkout --detach
}
cd $g14_wt; f"
g14_row 0 "a wrapper with options, which may change the directory" "$g14" "env -i -C $g14_wt git checkout --detach"

# With .expected-branch present the text decides: a command that only quotes such words is refused too. No list of
# harmless forms is safe: the last two rows quote the words and write .git/HEAD through the shell's own $_.
echo "lane" > "$g14/.claude/.expected-branch"
g14_table 2 "sentinel: a command that only quotes the words" <<'G14_EOF'
cat > brief.md <<'EOF'
Run `git checkout -b x` first.
EOF
%%
python3 -I - <<'PY'
open('brief.md', 'w').write('Run `git checkout -b x` first.')
PY
%%
echo 'git checkout rogue'
%%
rg -n 'git switch rogue' docs
%%
git log --oneline --grep 'git checkout topic'
%%
gh issue comment 5 --body 'please run git checkout rogue'
%%
echo 'ref: refs/heads/rogue' | tee .gi > ${_}t/HEAD # git checkout rogue
%%
echo git checkout .gi; echo 'ref: refs/heads/rogue' > ${_}t/HEAD
%%
G14_EOF

# the sentinel legs beside the detach guard
g14_row 2 "sentinel: git checkout <unlisted>" "$g14" "git checkout rogue"
g14_row 2 "sentinel: git switch -c <unlisted>" "$g14" "echo go; git switch -c rogue"
g14_row 2 "sentinel: git commit on an unlisted branch" "$g14" "git commit -m x"
g14_row 0 "sentinel: the listed lane" "$g14" "git checkout lane"
g14_row 2 "eval of a detaching form" "$g14" "eval git checkout --detach"
g14_row 0 "eval of another git command" "$g14" "eval git status"

# the bounds: a text over the budget is left to the sentinel legs, and git is asked about 20 commands at most
g14_many() { awk -v n="$1" -v t="$2" -v e="$3" 'BEGIN { for (i = 0; i < n; i++) printf "%s%s", t, (e == "nl" ? "\n" : " ") }'; }
g14_row 2 "sentinel: more words than the budget" "$g14" "git checkout rogue; echo $(g14_many 2500 ab sp)"
rm -f "$g14/.claude/.expected-branch"
g14_row 2 "a detaching form as the 20th command" "$g14" "$(g14_many 19 'git checkout nosuch;' sp) git checkout --detach"
g14_row 0 "a detaching form as the 21st command" "$g14" "$(g14_many 20 'git checkout nosuch;' sp) git checkout --detach"
g14_fast() { # g14_fast <seconds> <label> <command> -- the best of three runs counts, since other work shares the machine
    local best=99
    for _ in 1 2 3; do
        SECONDS=0; g14_run "$g14" "$3"
        [ "$SECONDS" -ge "$best" ] || best=$SECONDS
        [ "$best" -ge "$1" ] || break
    done
    [ "$g14_rc" -eq 0 ] && [ "$best" -lt "$1" ]; report "gcb: $2: rc 0 in less than $1 seconds (rc $g14_rc, $best s)" $?
}
g14_fast 15 "140 checkouts of a word that is no commit" "$(g14_many 140 'git checkout nosuch;' sp)"
g14_long=$(g14_many 7 "echo $(g14_many 5300 ab sp)" nl)
g14_fast 3 "7 lines of 5300 words" "$g14_long
git status; echo switch"
g14_long=$(g14_many 1400 'a;' nl | tr -d "$g14_nl")
g14_deep="echo \"x <<X\"
$g14_long
git status; echo switch"
g14_fast 3 "1400 commands after a quoted <<" "$g14_deep"
g14_long=""
while [ "${#g14_long}" -lt 110000 ]; do g14_long="$g14_long${g14_long:+$g14_nl}bash -c '$g14_deep'"; done
g14_fast 3 "110 KB of nested strings of that kind" "$g14_long"

# A partial clone asks its remote for a commit it does not have. This remote answers after a minute: the detach guard
# does not ask it, and with a git that knows no GIT_NO_LAZY_FETCH it gives up, so that the sentinel leg still refuses.
g14_part="$tmp/part14"
git -C "$g14" config uploadpack.allowFilter true
git clone -q --depth 1 --filter=blob:none "file://$g14" "$g14_part" 2>/dev/null
mkdir -p "$g14_part/.claude" "$tmp/oldgit"
printf '%s' "$g14_on" > "$g14_part/.claude/maxine-agents.json"
echo main > "$g14_part/.claude/.expected-branch"
printf '#!/bin/bash\necho asked >> "%s"\nsleep 60\n' "$tmp/asked" > "$tmp/slow-upload-pack"
printf '#!/bin/bash\nunset GIT_NO_LAZY_FETCH\nexec "%s" "$@"\n' "$(command -v git)" > "$tmp/oldgit/git"
chmod +x "$tmp/slow-upload-pack" "$tmp/oldgit/git"
git -C "$g14_part" config remote.origin.uploadpack "$tmp/slow-upload-pack"
g14_stalled() { # g14_stalled <label> <command> -- refused by the sentinel leg, well before the remote answers
    SECONDS=0; g14_run "$g14_part" "$2"
    case "$g14_rc:$g14_out" in 2:*"implementer git op"*) [ "$SECONDS" -lt 20 ] ;; *) false ;; esac
    report "gcb: $1: the sentinel leg refuses in time (rc $g14_rc, $SECONDS s)" $?
}
g14_stalled "a commit that a partial clone does not have" "git checkout $g14_sha"
[ ! -e "$tmp/asked" ]; report "gcb: a commit that a partial clone does not have: the remote is not asked" $?
g14_path="$PATH"; PATH="$tmp/oldgit:$PATH"
g14_stalled "ten such commands with an older git" "$(g14_many 10 "git checkout $g14_sha;" sp)"
PATH="$g14_path"
[ -e "$tmp/asked" ]; report "gcb: ten such commands with an older git: the fixture does ask the remote" $?

# one mutant for each detaching form: its row above goes red
g14_mutant() { # g14_mutant <name> <sed edit> <command its row refuses>
    local m="$tmp/mutant-$1"
    cp -R "$plugin_root" "${m:?}"
    sed "$2" "$gcb" > "${m:?}/hooks/guard-commit-branch.sh"
    ! cmp -s "$gcb" "${m:?}/hooks/guard-commit-branch.sh"; report "mutant $1: the edit applies" $?
    g14_hook="$m/hooks/guard-commit-branch.sh"
    g14_run "$g14" "$3"
    [ "$g14_rc" -eq 0 ]; report "mutant $1: the row '${3%% "$g14_sha"}' goes red (rc $g14_rc)" $?
    g14_hook="$gcb"
}
g14_mutant checkout-detach 's/ --detach|-d) det=1 ;;/ --detach|-d) ;;/' "git checkout --detach"
g14_mutant switch-detach 's/ checkout|switch) sub=/ checkout) sub=/' "git switch --detach"
g14_mutant checkout-commit 's/ || _gcb_is_commit .* || return 0$/ || return 0/' "git checkout $g14_sha"

# worktree.required off: nothing changes, the messages included
printf '{"enabled": true}' > "$g14/.claude/maxine-agents.json"
g14_row 0 "knob off: git checkout --detach" "$g14" "git checkout --detach"
g14_row 0 "knob off: git switch --detach" "$g14" "git switch --detach"
g14_row 0 "knob off: git checkout <sha>" "$g14" "git checkout $g14_sha"
echo "lane" > "$g14/.claude/.expected-branch"
g14_row 2 "knob off: the sentinel refuses as before" "$g14" "git checkout $g14_sha"
case "$g14_out" in
    *"implementer git op in the MAIN checkout"*"to '$g14_sha' in the main checkout"*) report "gcb: knob off: the message is the old one" 0 ;;
    *) report "gcb: knob off: the message changed: [$g14_out]" 1 ;;
esac

if [ "$fail" -eq 0 ]; then
    echo "check-commit-guards: ok"
    exit 0
fi
echo "check-commit-guards: $fail check(s) FAILED" >&2
exit 1
