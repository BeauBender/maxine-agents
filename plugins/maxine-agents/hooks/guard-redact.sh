#!/bin/bash
# PreToolUse (Bash) redaction guard: nothing about a private repository may reach a public one. Blocks
# (exit 2, the matched token and where it is on stderr) and never rewrites; the deny-list, matcher and
# visibility cache are lib/redact.sh's, shared with scripts/redact.sh --check|--apply. Contract:
# docs/redaction.md. On-switch: devloop_enabled (the session's repo) and redact.enabled (default true);
# it applies to every command, whatever repo the command `cd`s into. The command is read by
# lib/redact-cmd.pl, a lexer that follows bash's quoting, heredocs, redirections, $(...)/backquotes and
# `sh -c`/`bash -c`/`eval` strings and finds gh and git by their command word (any path prefix or
# quoting, behind env/command/exec/sudo/timeout wrappers and assignments); it never runs the command.
# What it judges, and when it fails closed: the block after `set` below.
# bash-3.2-safe; no process substitution; the payload is parsed, never evaluated.
set -uo pipefail

# What it judges:
#   - gh: every subcommand that is not a known read (issue/pr list|view|..., api GET, ...), so an alias,
#     an unknown verb or a new write surface is judged as a write. The text it sends (arguments, heredoc
#     bodies, --body-file / -F / --notes-file / --template / --input files, `field=@file` files, base64
#     `content` fields, JSON --input decoded) is scanned. Target: -R/--repo anywhere, GH_REPO, the literal
#     `repos/<o>/<r>` of an api endpoint; else every GitHub remote of every directory the command may run in.
#   - git commit: the -m/--trailer text, the -F/-t file, the staged diff (`git diff HEAD` too under
#     -a/-i/-o or a pathspec): added lines and every new path. Target: every remote of the repo (a local
#     path or file:// remote is not public); no remote, nowhere to leak.
#   - git push: the messages, added lines and paths of every commit pushed, i.e. not already on a remote
#     of the same repository. Target: the remote's push URLs, or the URL pushed to.
# Directories: the leading `cd x &&` chain is resolved by hook_leading_cd_target; any other cd/pushd/-C
# adds the directory it may reach to the set (all are judged), and one that cannot be resolved
# (`cd "$D"`) makes the set unresolvable.
# Fails closed with "could not evaluate (<why>)", when the target is not private, on: text this hook
# cannot read ($(...), $VAR, a pipe or `-` on stdin, a missing file, --fill), a binary file, git
# redirected by -c alias.*/remote.*/url.*/..., --git-dir/--work-tree or GIT_DIR-like variables, a
# dynamic command word, xargs/find/parallel running gh or git, an unresolvable directory, a
# private-repository list never fetched. And always on an unreadable payload, a missing perl, or a time-out.

_gr_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_gr_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_gr_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_gr_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_gr_dir/../lib/redact.sh"

devloop_enabled || exit 0
[ "$(devloop_config redact.enabled true)" = "false" ] && exit 0
devloop_heartbeat "guard-redact.sh"

payload=$(cat)

_gr_unevaluable() { # _gr_unevaluable <step>
    {
        echo "[guard-redact] BLOCKED: could not evaluate ($1)."
        echo "The redaction guard fails closed: it could not prove this command sends nothing about a"
        echo "private repository to a repository that is not private. Spell it so every text it sends"
        echo "is literal or in a file the command names, and retry. Contract: docs/redaction.md."
    } >&2
    exit 2
}

# Each text below is matched in the shell, never `printf | grep -q`: grep leaves at the match, and under pipefail the
# printf still writing a long command then reads as "not found", which lets the command through. Raw text is matched under
# LC_ALL=C, in a subshell so that nothing else sees it: in a UTF-8 locale a byte that is not valid UTF-8 hides a match.
_gr_words='(^|[^A-Za-z0-9_.-])(gh|git)([^A-Za-z0-9_.-]|$)'
_gr_verbs='(^|[^A-Za-z0-9_-])(commit|push|issue|pr|api|release|gist|repo|label)([^A-Za-z0-9_-]|$)'
_gr_target='(^|[[:space:]])(-R|--repo)|GH_REPO|GIT_|repos/|://|git@|github\.com|pushurl|insteadof|--git-dir|--work-tree'
cmd=$(_devloop_getpath "$payload" tool_input.command 2>/dev/null) || cmd=""
if [ -z "$cmd" ]; then
    (LC_ALL=C; [[ "$payload" =~ $_gr_words ]]) && _gr_unevaluable "read tool_input.command"
    exit 0
fi
# The pre-filter is a superset of what the reader can find: quotes and backslashes removed first
# (bash runs `g""h`, `g\it` as gh, git), and any $'...' / $"..." or an expansion near a gh/git
# verb (a command word built at run time) goes to the reader too.
_gr_bare=$(printf '%s' "$cmd" | tr -d "\"'\\\\")
if ! [[ "$_gr_bare" =~ $_gr_words ]]; then
    case "$cmd" in
        *"\$'"*|*'$"'*) ;;
        *'$'*) (LC_ALL=C; [[ "$cmd" =~ $_gr_verbs ]]) || exit 0 ;;
        *) exit 0 ;;
    esac
fi
command -v perl >/dev/null 2>&1 || _gr_unevaluable "read the command: perl is not on PATH"

pcwd=$(_devloop_getpath "$payload" cwd 2>/dev/null) || pcwd=""
[ -n "$pcwd" ] || pcwd=$(pwd)

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-guard-redact.XXXXXX") || _gr_unevaluable "create a scratch dir"
trap 'rm -rf "${tmp:?}"' EXIT
mkdir -p "$tmp/t" || _gr_unevaluable "create a scratch dir"

# A hook that runs out of time lets the command run, so a command over 1 KB (room for 200 tiny gh writes, each judged on
# its own) is judged by a second run of this hook in a time box; a marker set from outside means one run and no box. The
# scratch dir of a second run that is killed goes with ours.
if [ "${#cmd}" -gt 1024 ] && [ -z "${MAXINE_AGENTS_REDACT_INNER:-}" ]; then
    case "${MAXINE_AGENTS_REDACT_SECONDS:-}" in [1-9]|1[0-9]) secs="$MAXINE_AGENTS_REDACT_SECONDS" ;; *) secs=20 ;; esac
    printf '%s' "$payload" > "$tmp/payload" \
        && MAXINE_AGENTS_REDACT_INNER=1 TMPDIR="$tmp" devloop_bounded "$secs" /bin/bash "$_gr_dir/${0##*/}" < "$tmp/payload" 2> "$tmp/err"
    rc=$?
    # for any other end only the code is told: the last words of a run that broke can hold private text (a path the shell
    # expanded, the deny-list in a perl error)
    case "$rc" in
        0|2) cat "$tmp/err" >&2; exit "$rc" ;;   # stderr-ok: the block text of an exit 2; an exit 0 has only what a run without the box prints itself
        124) why="not judged within $secs s" ;;
        *) why="whose judging ended with exit code $rc" ;;
    esac
    _gr_unevaluable "a long command, $why; put long text in a file: gh api -F body=@<file>, gh ... --body-file <file>, git commit -F <file>"
fi

start="$pcwd"; skip=0
# with CDPATH set, a relative leading cd may go elsewhere: let the reader judge it (unresolvable)
if [ -z "${CDPATH:-}" ] && lead=$(hook_leading_cd_target "$cmd" "$pcwd" 2>/dev/null) && [ -n "$lead" ]; then
    start="$lead"; skip=1
fi
ops=$(printf '%s' "$cmd" | perl -- "$_gr_dir/../lib/redact-cmd.pl" "$tmp/t" "$start" "$skip" "$HOME" 2>"$tmp/perl.err") \
    || _gr_unevaluable "read the command: $(head -1 "$tmp/perl.err" 2>/dev/null)"
[ -n "$ops" ] || exit 0

US=$(printf '\037'); RS=$(printf '\036'); TAB=$(printf '\t')
entries="$tmp/entries"
_gr_have_entries=""
_gr_entries() {
    [ -n "$_gr_have_entries" ] && return 0
    devloop_redact_entries > "$entries" 2>/dev/null || _gr_unevaluable "build the deny-list"
    _gr_have_entries=1
}
_gr_split() { printf '%s\n' "$1" | tr "$US" '\n'; }
_gr_isrepo() { [ -d "$1" ] && git -C "$1" rev-parse --git-dir >/dev/null 2>&1; }

# _gr_verdict <what> <targets-file> -- rc 0 when every target is private (nothing more to do);
# rc 1 when the text must be scanned. Lists the targets with their visibility in $vislist.
_gr_verdict() {
    local t u vis all=1
    vislist=""
    [ -s "$2" ] || return 0
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        vis=$(devloop_redact_visibility "$t")
        u="${t#\?}"; vislist="${vislist}${u:-unresolved} ($vis); "
        [ "$vis" = "private" ] || all=0
    done < "$2"
    [ "$all" -eq 1 ] && return 0
    devloop_redact_known || _gr_unevaluable "$1 goes to ${vislist%; }, and the private-repository list has never been fetched on this machine (gh offline or not signed in?): run scripts/redact.sh --refresh, or write ~/.claude/maxine-agents/redact-extras.txt to declare it by hand"
    return 1
}

# _gr_scan <what> <spec-file> -- spec lines `<mode>\t<label>\t<file>`; blocks on a hit
_gr_scan() {
    local what="$1" sf="$2" hits="$tmp/hits" mode label f rc
    _gr_entries
    [ -s "$entries" ] || return 0
    : > "$hits"
    while IFS="$TAB" read -r mode label f; do
        [ -n "$f" ] || continue
        devloop_redact_scan "$entries" "$mode" "$label" "$f" >> "$hits"
        rc=$?
        [ "$rc" -le 1 ] || _gr_unevaluable "scan $label"
    done < "$sf"
    [ -s "$hits" ] || return 0
    {
        echo "[guard-redact] BLOCKED: $what would send private identifiers to a repository that is not private."
        echo "  target(s): ${vislist%; }"
        head -8 "$hits" | sed 's/^\(.*\)	\(.*\)$/  - "\2" in \1/'
        [ "$(wc -l < "$hits")" -le 8 ] || echo "  - ... $(($(wc -l < "$hits") - 8)) more"
        echo "Nothing was rewritten. Rewrite the text without them (${_gr_dir%/hooks}/scripts/redact.sh"
        echo "--check <file> lists every hit; --apply replaces them with [redacted]), then retry."
        echo "An unknown visibility counts as public. Deny-list and knobs: docs/redaction.md."
    } >&2
    exit 2
}

_gr_texts_spec() { # _gr_texts_spec <texts> <spec-file>
    local f
    _gr_split "$1" | while IFS= read -r f; do
        [ -n "$f" ] || continue
        case "$f" in "$tmp"/t/*) printf 'text\tcommand\t%s\n' "$f" ;; *) printf 'text\t%s\t%s\n' "$f" "$f" ;; esac
    done >> "$2"
}

# _gr_binary <numstat-file> <where> -- a binary change cannot be scanned: fail closed
_gr_binary() {
    local b
    b=$(awk -F '\t' '$1 == "-" && $2 == "-" { print $3; exit }' "$1")
    [ -z "$b" ] || _gr_unevaluable "the binary file $b in $2, whose content cannot be scanned, goes to ${vislist%; }"
}

op_gh() { # targets default dirs texts unreadable
    local targets="$1" def="$2" dirs="$3" texts="$4" ur="$5" tf="$tmp/gh-targets" sf="$tmp/gh-spec" d s
    : > "$tf"; : > "$sf"
    _gr_split "$targets" | grep -v '^$' >> "$tf"
    if [ "$def" = "1" ]; then
        while IFS= read -r d; do
            [ -n "$d" ] || continue
            if [ "$d" = "?" ]; then echo "?unresolved-directory" >> "$tf"; continue; fi
            # no repository here: no default remote to judge, so the target is unknown
            _gr_isrepo "$d" || { echo "?no-repository-here" >> "$tf"; continue; }
            s=$(devloop_redact_remote_slugs "$d" | grep -v -e '^?' -e '^local:')
            if [ -n "$s" ]; then printf '%s\n' "$s" >> "$tf"; else echo "?no-github-remote" >> "$tf"; fi
        done <<EOF
$(_gr_split "$dirs")
EOF
    fi
    _gr_verdict "this gh write" "$tf" && return 0
    [ -z "$ur" ] || _gr_unevaluable "this gh write goes to ${vislist%; } and sends $ur"
    _gr_texts_spec "$texts" "$sf"
    _gr_scan "this gh write" "$sf"
}

op_commit() { # dirs all texts unreadable
    local dirs="$1" all="$2" texts="$3" ur="$4" d tf sf n=0
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ "$d" = "?" ] && _gr_unevaluable "the directory this commit runs in"
        _gr_isrepo "$d" || continue
        n=$((n + 1)); tf="$tmp/c$n-targets"; sf="$tmp/c$n-spec"; : > "$sf"
        devloop_redact_remote_slugs "$d" > "$tf"
        _gr_verdict "this commit" "$tf" && continue
        [ -z "$ur" ] || _gr_unevaluable "this commit goes to ${vislist%; } and its message is $ur"
        _gr_texts_spec "$texts" "$sf"
        git -C "$d" -c core.quotePath=false diff --cached --no-color --no-ext-diff --no-renames -U0 > "$tmp/c$n.diff" 2>/dev/null \
            || _gr_unevaluable "read the staged diff in $d"
        git -C "$d" diff --cached --numstat --no-renames > "$tmp/c$n.num" 2>/dev/null || _gr_unevaluable "read the staged diff in $d"
        _gr_binary "$tmp/c$n.num" "this commit"
        printf 'diff\tstaged\t%s\n' "$tmp/c$n.diff" >> "$sf"
        if [ "$all" = "1" ] && git -C "$d" rev-parse -q --verify HEAD >/dev/null 2>&1; then
            git -C "$d" -c core.quotePath=false diff HEAD --no-color --no-ext-diff --no-renames -U0 > "$tmp/c$n.all" 2>/dev/null \
                || _gr_unevaluable "read the tracked changes in $d"
            git -C "$d" diff HEAD --numstat --no-renames > "$tmp/c$n.anum" 2>/dev/null || _gr_unevaluable "read the tracked changes in $d"
            _gr_binary "$tmp/c$n.anum" "this commit"
            printf 'diff\ttracked\t%s\n' "$tmp/c$n.all" >> "$sf"
        fi
        _gr_scan "this commit" "$sf"
    done <<EOF
$(_gr_split "$dirs")
EOF
}

op_push() { # dirs remote srcs mode
    local dirs="$1" remote="$2" srcs="$3" mode="$4" d tf sf n=0 cur r excl tslug s u rev revs
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ "$d" = "?" ] && _gr_unevaluable "the directory this push runs in"
        _gr_isrepo "$d" || continue
        n=$((n + 1)); tf="$tmp/p$n-targets"; sf="$tmp/p$n-spec"; : > "$sf"
        r="$remote"
        [ "$r" = "?" ] && _gr_unevaluable "the remote this push goes to"
        cur=$(git -C "$d" symbolic-ref --short -q HEAD 2>/dev/null) || cur=""
        if [ -z "$r" ]; then
            r=$(git -C "$d" config --get "branch.$cur.pushRemote" 2>/dev/null) \
                || r=$(git -C "$d" config --get remote.pushDefault 2>/dev/null) \
                || r=$(git -C "$d" config --get "branch.$cur.remote" 2>/dev/null) \
                || r=origin
        fi
        if git -C "$d" config --get "remote.$r.url" >/dev/null 2>&1; then
            devloop_redact_remote_slugs "$d" "$r" > "$tf"
        else
            _redact_url_target "$r" > "$tf"
        fi
        # what is already on the target: the remote-tracking refs of every remote whose FETCH
        # url is that same repository (a pushurl elsewhere does not make origin's refs public)
        excl=""
        for s in $(git -C "$d" remote 2>/dev/null); do
            u=$(git -C "$d" config --get "remote.$s.url" 2>/dev/null) || continue
            tslug=$(_redact_url_target "$u" | tr 'A-Z' 'a-z')
            if tr 'A-Z' 'a-z' < "$tf" | grep -qxF -- "$tslug"; then
                excl="$excl --remotes=$s"
            fi
        done
        _gr_verdict "this push to $r" "$tf" && continue
        revs=""
        if [ "$mode" = "all" ]; then
            revs="--branches --tags"
        else
            [ -n "$srcs" ] || srcs="HEAD"
            for s in $(_gr_split "$srcs"); do
                if [ "$s" = "--tags" ]; then revs="$revs --tags"; continue; fi
                rev=$(git -C "$d" rev-parse --verify -q --end-of-options "$s^{commit}" 2>/dev/null) \
                    || _gr_unevaluable "resolve '$s' for this push to $r"
                revs="$revs $rev"
            done
        fi
        # shellcheck disable=SC2086 # revs and excl are lists we built (shas and our own flags)
        git -C "$d" log --no-color --format='%x00%H%n%B' $revs --not $excl -- > "$tmp/p$n.msg" 2>/dev/null \
            || _gr_unevaluable "list the commits pushed to $r"
        # shellcheck disable=SC2086
        git -C "$d" -c core.quotePath=false log -p --no-color --no-ext-diff --no-renames -U0 --format='%x00%H' $revs --not $excl -- > "$tmp/p$n.diff" 2>/dev/null \
            || _gr_unevaluable "list the commits pushed to $r"
        # shellcheck disable=SC2086
        git -C "$d" log --numstat --no-renames --format= $revs --not $excl -- > "$tmp/p$n.num" 2>/dev/null \
            || _gr_unevaluable "list the commits pushed to $r"
        _gr_binary "$tmp/p$n.num" "this push to $r"
        printf 'msg\tpush\t%s\n' "$tmp/p$n.msg" >> "$sf"
        printf 'diff\tpush\t%s\n' "$tmp/p$n.diff" >> "$sf"
        _gr_scan "this push to $r" "$sf"
    done <<EOF
$(_gr_split "$dirs")
EOF
}

# _gr_soft_ok <dirs> -- rc 0 when find -exec or watch running git commit can reach only private
# repositories: the command names no other target, and every directory it may run in is
# resolved and has only private remotes (or none).
_gr_soft_ok() {
    local d f="$tmp/soft-targets" named
    shopt -s nocasematch; (LC_ALL=C; [[ "$cmd" =~ $_gr_target ]]); named=$?; shopt -u nocasematch
    [ "$named" -ne 0 ] || return 1
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ "$d" = "?" ] && return 1
        _gr_isrepo "$d" || continue
        devloop_redact_remote_slugs "$d" > "$f"
        [ -s "$f" ] || continue
        _gr_verdict "this command" "$f" || return 1
    done <<EOF
$(_gr_split "$1")
EOF
    return 0
}

while IFS="$RS" read -r kind a1 a2 a3 a4 a5; do
    case "$kind" in
        UNSAFE)
            { [ "$a3" = "1" ] && _gr_soft_ok "$a2"; } || _gr_unevaluable "$a1"
            ;;
        GH) op_gh "$a1" "$a2" "$a3" "$a4" "$a5" ;;
        COMMIT) op_commit "$a1" "$a2" "$a3" "$a4" ;;
        PUSH) op_push "$a1" "$a2" "$a3" "$a4" ;;
    esac
done <<EOF
$ops
EOF

exit 0
