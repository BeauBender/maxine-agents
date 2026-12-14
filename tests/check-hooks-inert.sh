#!/bin/bash
# tests/check-hooks-inert.sh -- a session outside every adopted repository gets no named-repository or GraphQL
# refusal from guard-risk-tier.sh (docs/config-spec.md "The on-switch"). The session is adopted when the tree of
# the payload cwd OR of the directory the hook process started in is adopted -- a working-tree
# .claude/maxine-agents.json, or the default branch's committed config, so a checkout whose branch deleted the file
# still counts -- and when either cannot be judged (a payload cwd that is gone). Only an unadopted session skips
# the comparison. A command that changes directory is judged as before, in every session: a cd into an adopted
# repository, a relative CDPATH entry that reaches one, and `cd -` are still refused from an unadopted session.
#
# bash-3.2-safe, hermetic, no network (gh is a stub that logs and fails). Auto-discovered by tests/run-all.sh.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/fixture-repo.sh"

plugin_root="$repo_root/plugins/maxine-agents"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hooks-inert.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
cleanup() { rm -rf "${tmp:?}"; }
trap cleanup EXIT

fail=0
report() { if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi; }

nl='
'
mkdir -p "${tmp:?}/home" "${tmp:?}/bin" "${tmp:?}/nogit"
ghlog="$tmp/gh.log"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$GH_STUB_LOG"' 'exit 1' > "${tmp:?}/bin/gh"
chmod +x "${tmp:?}/bin/gh"
make_fixture_repo "${tmp:?}/plain" >/dev/null 2>&1
git -C "$tmp/plain" remote add origin git@github.com:acme/pub.git
make_fixture_repo "${tmp:?}/adopted" '{"enabled": true}' >/dev/null 2>&1
# a linked worktree branched before the config was committed: no config file of its own
make_fixture_worktree "$tmp/adopted" "$tmp/wt"
mkdir -p "$tmp/wt/deep"
git -C "$tmp/adopted" commit -q -m "adopt" >/dev/null 2>&1
git -C "$tmp/adopted" remote add origin git@github.com:acme/adopted.git
mkdir -p "$tmp/adopted/sub"
ln -s "$tmp/adopted/sub" "$tmp/link"
# adopted by its default branch's committed config only: the checked-out branch deletes the file
make_fixture_repo "${tmp:?}/delcfg" '{"enabled": true}' >/dev/null 2>&1
git -C "$tmp/delcfg" commit -q -m "adopt" >/dev/null 2>&1
git -C "$tmp/delcfg" checkout -q -b drop
git -C "$tmp/delcfg" rm -q .claude/maxine-agents.json
git -C "$tmp/delcfg" commit -q -m "drop the config"
git -C "$tmp/delcfg" remote add origin git@github.com:acme/delcfg.git
# the same repository whose default-branch ref holds garbage: git cannot answer the committed read
cp -R "$tmp/delcfg" "$tmp/badref"
printf 'garbage\n' > "${tmp:?}/badref/.git/refs/heads/main"
# an unadopted repository nested in the root adopted by its committed config only
make_fixture_repo "${tmp:?}/delcfg/inner" >/dev/null 2>&1
make_fixture_repo "${tmp:?}/badref/inner" >/dev/null 2>&1
# nested both ways: an unadopted repository inside the adopted one, an adopted one inside an unadopted one
make_fixture_repo "${tmp:?}/adopted/inner" >/dev/null 2>&1
make_fixture_repo "${tmp:?}/plain/inner" '{"enabled": true}' >/dev/null 2>&1

# json_str <text> -- <text> as a JSON string body (backslash, double quote, newline and tab escaped)
json_str() {
    local s="${1//\\/\\\\}"
    s="${s//\"/\\\"}"; s="${s//$nl/\\n}"; s="${s//	/\\t}"
    printf '%s' "$s"
}

# run_hook <hook> <payload-cwd> <command> [process-cwd] -- the hook under /bin/bash with a PreToolUse Bash
# payload whose cwd is <payload-cwd>, run from <process-cwd> (default: the same), an empty HOME and the gh stub
# first on PATH; sets rc, out (stdout+stderr), calls. $hook_env (NAME=value words) is added to the hook's
# environment. A <process-cwd> of "gone" starts the hook in a directory removed after it was entered, with PWD
# taken out of the environment, so the hook cannot know where it started.
hook_env=""
run_hook() {
    local payload
    : > "$ghlog"
    payload=$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$(json_str "$3")" "$(json_str "$2")")
    # a payload-cwd of "nokey" leaves the cwd key out of the payload
    [ "$2" = "nokey" ] && payload=$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_str "$3")")
    if [ "${4:-}" = "gone" ]; then
        mkdir -p "${tmp:?}/doomed"
        # neither PWD nor the transport override (the test lib exports one) reaches the hook
        out=$(cd "$tmp/doomed" && rmdir "${tmp:?}/doomed" && printf '%s' "$payload" \
            | env -u PWD -u MAXINE_AGENTS_GH_TRANSPORT HOME="$tmp/home" PATH="$tmp/bin:$PATH" GH_STUB_LOG="$ghlog" CLAUDE_PLUGIN_ROOT="$plugin_root" \
                /bin/bash "$plugin_root/hooks/$1" 2>&1)
        rc=$?
        # bash itself reports the missing directory (at start-up, and in each subshell): those lines are not the hook's
        out=$(printf '%s\n' "$out" | grep -v 'error retrieving current directory: getcwd')
    else
        # shellcheck disable=SC2086 # $hook_env is split into its NAME=value words on purpose
        out=$(cd "${4:-$2}" && printf '%s' "$payload" \
            | env $hook_env HOME="$tmp/home" PATH="$tmp/bin:$PATH" GH_STUB_LOG="$ghlog" CLAUDE_PLUGIN_ROOT="$plugin_root" \
                /bin/bash "$plugin_root/hooks/$1" 2>&1)
        rc=$?
    fi
    calls=$(cat "$ghlog")
}
# inert <payload-cwd> <process-cwd> <command> [label] -- the merge guard exits 0, no output, no gh call
inert() {
    run_hook guard-risk-tier.sh "$1" "$3" "$2"
    [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$calls" ]
    report "guard stays inert from ${1#"$tmp"/} (process cwd ${2#"$tmp"/}): ${4:-$3} (rc=$rc out='$out' gh='$calls')" $?
}
# blocks <hook> <payload-cwd> <process-cwd> <reason piece> <command> [label] -- exit 2 with that reason piece
blocks() {
    run_hook "$1" "$2" "$5" "$3"
    [ "$rc" -eq 2 ] && case "$out" in *"$4"*) true ;; *) false ;; esac
    report "$1 refuses from ${2#"$tmp"/} (process cwd ${3#"$tmp"/}): ${6:-$5} (rc=$rc out='${out%%"$nl"*}')" $?
}

mg="gh pr merge 5 --squash"
cr="gh pr create --title x"
gql="gh api graphql -f query='mutation { mergePullRequest(input:{}) { clientMutationId } }'"
gqlwhy="a GraphQL merge mutation"
# the four named-repository / GraphQL shapes: <command>|<reason piece>|<label>
shapes="gh pr merge 5 -R acme/adopted --squash|the merge names acme/adopted|<merge -R acme/adopted>
gh pr merge 5 -R acme/other --squash|the merge names acme/other|<merge -R acme/other>
GH_REPO=acme/other $mg|the merge names acme/other|GH_REPO=acme/other <merge>
$gql|$gqlwhy|<graphql merge>"

# each_shape <fn> <args...> -- <fn> <args...> <command> <reason> <label>, once per shape
each_shape() {
    local line c r l
    while IFS= read -r line; do
        c="${line%%|*}"; r="${line#*|}"; l="${r#*|}"; r="${r%%|*}"
        "$@" "$c" "$r" "$l"
    done <<EOF_SHAPES
$shapes
EOF_SHAPES
}

# --- (a) inert: a session unadopted on both counts ---------------------------------------------------------
inert_shape() { inert "$1" "$2" "$3" "$5"; }
for d in nogit plain; do each_shape inert_shape "$tmp/$d" "$tmp/$d"; done
each_shape inert_shape "$tmp/nogit" "$tmp/plain"
# an unadopted repository that holds an adopted one is still unadopted itself
each_shape inert_shape "$tmp/plain" "$tmp/nogit"

# --- (b) adopted sessions keep main's refusal (the merge itself runs in an unadopted tree) -------------------
pre() { blocks guard-risk-tier.sh "$1" "$2" "$5" "$3$4" "$3$6"; }
# adopted by the payload cwd only
each_shape pre "$tmp/adopted" "$tmp/plain" "cd $tmp/plain && "
# adopted by the start directory only
each_shape pre "$tmp/plain" "$tmp/adopted" ""
each_shape pre "$tmp/nogit" "$tmp/adopted" ""
# adopted by the committed config only (the working config deleted on the checked-out branch)
each_shape pre "$tmp/delcfg" "$tmp/delcfg" "cd $tmp/nogit && "
each_shape pre "$tmp/nogit" "$tmp/delcfg" ""
blocks guard-risk-tier.sh "$tmp/delcfg" "$tmp/delcfg" "the merge names acme/delcfg" "cd $tmp/nogit && gh pr merge 5 -R acme/delcfg --squash" "cd <nogit> && <merge -R acme/delcfg>"
blocks guard-risk-tier.sh "$tmp/nogit" "$tmp/delcfg" "the merge names acme/delcfg" "gh pr merge 5 -R acme/delcfg --squash" "<merge -R acme/delcfg>"
blocks guard-risk-tier.sh "$tmp/delcfg" "$tmp/delcfg" "$gqlwhy" "cd $tmp/nogit && $gql" "cd <nogit> && <graphql merge>"
# a payload cwd that is gone cannot be judged: adopted
each_shape pre "$tmp/gone" "$tmp/plain" ""
# a payload cwd reached through a symlink, in a linked worktree's subdirectory, in an adopted repository that
# sits inside an unadopted one; and an unadopted repository nested in an adopted root
each_shape pre "$tmp/link" "$tmp/nogit" "cd $tmp/nogit && "
each_shape pre "$tmp/wt/deep" "$tmp/nogit" "cd $tmp/nogit && "
each_shape pre "$tmp/plain/inner" "$tmp/nogit" "cd $tmp/nogit && "
each_shape pre "$tmp/adopted/inner" "$tmp/nogit" "cd $tmp/nogit && "
# a repository nested in the root adopted by its committed config only: the guard cannot tell whose gate
# applies there, so the session is adopted -- as payload cwd, as start directory, or both
each_shape pre "$tmp/delcfg/inner" "$tmp/delcfg/inner" "cd $tmp/nogit && "
each_shape pre "$tmp/delcfg/inner" "$tmp/nogit" "cd $tmp/nogit && "
each_shape pre "$tmp/nogit" "$tmp/delcfg/inner" ""
# a default branch git cannot read (its ref holds garbage) cannot be judged: adopted
blocks guard-risk-tier.sh "$tmp/badref" "$tmp/nogit" "the merge names acme/delcfg" "cd $tmp/nogit && gh pr merge 5 -R acme/delcfg --squash" "cd <nogit> && <merge -R acme/delcfg>"
# a repository nested under that unreadable default branch cannot be judged either: as the start directory
# the named merge is refused, and as the run tree the plain merge is refused
blocks guard-risk-tier.sh "$tmp/nogit" "$tmp/badref/inner" "the merge names acme/other" "$mg -R acme/other" "<merge -R acme/other>, start directory nested under an unreadable default branch"
blocks guard-risk-tier.sh "$tmp/badref/inner" "$tmp/badref/inner" "the enclosing repository" "$mg" "<merge>, run tree nested under an unreadable default branch"
# git says "not a repository" for a directory with a .git (here a hook environment whose object directory is
# missing): cannot be judged, so a session adopted by the committed config only stays adopted
hook_env="GIT_OBJECT_DIRECTORY=/nonexistent"
blocks guard-risk-tier.sh "$tmp/delcfg" "$tmp/delcfg" "the merge names acme/delcfg" "cd $tmp/nogit && gh pr merge 5 -R acme/delcfg --squash" "cd <nogit> && <merge -R acme/delcfg> (GIT_OBJECT_DIRECTORY=/nonexistent)"
blocks guard-risk-tier.sh "$tmp/nogit" "$tmp/delcfg" "the merge names acme/delcfg" "gh pr merge 5 -R acme/delcfg --squash" "<merge -R acme/delcfg> (GIT_OBJECT_DIRECTORY=/nonexistent)"
hook_env=""
# a start directory that is gone, with no PWD inherited, cannot be judged: adopted, and the guard does not die
blocks guard-risk-tier.sh "$tmp/adopted" gone "cannot resolve PR '5' to a head" "$mg" "<merge>"
blocks guard-risk-tier.sh "$tmp/plain" gone "the merge names acme/other" "gh pr merge 5 -R acme/other --squash" "<merge -R acme/other>"
inert "$tmp/adopted" gone "echo hello" "a command that is no merge"
blocks guard-risk-tier.sh nokey gone "could not evaluate (resolve the repo root)" "$mg" "<merge>, no cwd key in the payload"

# --- (c) a directory change is judged as before, from an unadopted session ----------------------------------
for d in plain nogit; do
    blocks guard-risk-tier.sh "$tmp/$d" "$tmp/$d" "cannot resolve PR '5' to a head" "cd $tmp/adopted && $mg" "cd <adopted> && <merge>"
    blocks guard-risk-tier.sh "$tmp/$d" "$tmp/$d" "through CDPATH=.." "CDPATH=..; cd adopted; $mg" "CDPATH=..; cd adopted; <merge>"
    blocks guard-risk-tier.sh "$tmp/$d" "$tmp/$d" "cds to '-'" "cd - && gh pr merge 5 -R acme/other --squash" "cd - && <merge -R acme/other>"
    blocks check-pre-pr.sh "$tmp/$d" "$tmp/$d" "cds to '-'" "cd - && $cr" "cd - && <create>"
done

if [ "$fail" -eq 0 ]; then echo "check-hooks-inert: ok"; exit 0; fi
echo "check-hooks-inert: $fail check(s) FAILED" >&2; exit 1
