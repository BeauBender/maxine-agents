#!/bin/bash
# PreToolUse (Bash) guard for the plugin's read-only agents: the reviewers (agents/review-*.md) and the
# planner's scope critic (agents/plan-critic.md). Registered in hooks/hooks.json, because Claude Code
# ignores `hooks:` in a plugin agent's frontmatter. Plugin hooks fire for a subagent's tool calls and the
# payload's agent_type names the subagent (bare or plugin-prefixed), so the guard acts only when it names
# one of those four agents; for every other call it exits 0 before loading a library or running a command.
# Separation of duties made structural: a reviewer runs commands only to read and to prove. It cannot
# commit, push, merge, approve, edit files in place, or move cards. The `tools:` list removes Edit/Write;
# this closes the Bash side. Not gated on devloop_enabled: the guard is the agents' own contract, so a
# reviewer in a repo without .claude/maxine-agents.json still cannot write (only the heartbeat is gated). A
# quoted `>` inside a grep pattern trips the redirect check (the message says so). Denied list: below.
set -uo pipefail

# DENIED (exit 2, reason on stderr, which the agent reads as feedback):
#   git   commit push merge rebase reset revert cherry-pick am apply stash
#         checkout switch clean rm mv add restore notes update-ref
#         symbolic-ref filter-branch filter-repo; tag (except -l/--list);
#         branch -d/-D/-m/-M/-c/-C; worktree add/remove/prune/move/lock/unlock
#   gh    pr create/merge/edit/review/close/reopen/ready/comment/checkout/
#         lock/unlock/update-branch; issue create/edit/close/reopen/comment/
#         delete/transfer/pin/lock; release/label/repo/workflow/run/secret/
#         variable/ruleset mutations; api with -X/--method POST|PUT|PATCH|
#         DELETE, -f/-F/--field/--raw-field/--input
#   loop  kanban.sh (except show/gate-status/list/audit), claim-card.sh
#         (except check/list/ready), ship-finish.sh, escalate-card.sh,
#         file-card.sh, file-friction.sh, merge-queue.sh, promote-card.sh,
#         kanban-recovery.sh, swarm-lane.sh set/clear, receipt.sh
#         build/attach/file-sample, readiness-apply.sh, adopt-apply.sh,
#         init-generate.sh, review-stamp.sh (except check/show/heading/
#         rounds). Each script a line names needs its own read-only
#         verb; a name is seen through quotes, backslashes and capitals.
#   files sed -i / perl -i; cp mv rm mkdir touch chmod chown ln install
#         patch truncate tee rsync with a target outside a scratch location;
#         a > or >> redirect whose target is outside a scratch location
#         (/tmp, /private/tmp, /var/folders, $TMPDIR, or a variable the same
#         command assigns from mktemp / a scratch path). /dev/* is NOT scratch
#         (`rm /dev/null` as root would destroy the device): any /dev path as
#         an argument of those file verbs is denied. The only /dev paths
#         allowed are the discard/stream sinks /dev/null, /dev/stdout,
#         /dev/stderr, /dev/fd/N, and only as a > or >> redirect target, a tee
#         argument or a <> target (writing INTO the device is harmless). A `..`
#         segment in a path is never scratch, however it is quoted or escaped
#         ('..', \.\.), nor is one a brace list can make (/tmp/{a,../x}).
#         Fd-numbered and &> redirects (2>, 2>>, 2>|, &>) and >&file (not
#         2>&1, >&2, 2>&-) are checked like >; a digit that does not start a
#         word (awk '$2>0', $((1>0))) is no fd. A verb behind env/sudo/nice/
#         command/nohup/time is seen, path-spelled or not. EVERY non-flag argument of every file
#         verb is judged, sources included (a link or cp -s makes a source a
#         write path); only a redirect word in the argument list (2>/dev/null,
#         >f, < f) is skipped, because the redirect scan checks its > target
#         and a < read is harmless. A variable rebuilt as exactly a
#         command-substituted cd-then-pwd of itself (the macOS scratch form)
#         inherits the verdict of its other assignments; any suffix after the
#         closing paren is not a rebuild and is judged normally. Any absolute
#         path outside a scratch root (mkdir -p /skillX, touch /foo) is denied.
#   Limit: this checks the command line only. An rm/mv buried inside a script
#   the reviewer wrote and then runs is invisible here; that is caught only by
#   the read-before-run rule in review-contract.md. Likewise invisible: sh -c /
#   bash -c strings, xargs, find -delete, unlink, shred, mknod and interpreter
#   one-liners (python3 -c, perl -e); read-before-run stays the main defence.
#   So is a name or a path the shell builds by expansion: $X-queue.sh,
#   merge-queue.s?, merge-queu{e,}.sh, merge$'\x2d'queue.sh, /tmp/$X/f; >&2x,
#   >&$f and >&" x"; a path after a quoted ; & or | (rm '/tmp/a;b/../../x'); a
#   name with \.sh when any quote is on the line: echo 'a'; merge-queue\.sh drain.
# ALLOWED: everything else -- git diff/log/show/status/blame/grep/worktree
#   list, gh pr view/diff/checks/list, gh api GET, test runners, linters,
#   risk-tier.sh classify, receipt.sh digest, verify-merged.sh, any write
#   into scratch, and a line that names a loop script but only reads.

# Builtins only up to the agent check: this runs on every Bash call of every session. Every
# agent_type key is tried, so a nested one can only make the guard act, never stand it down.
IFS= read -r -d '' payload
_drm_mine=0
_drm_rest="$payload"
_drm_re='"agent_type"[[:space:]]*:[[:space:]]*"([^"]*)"'
while [[ "$_drm_rest" =~ $_drm_re ]]; do
    case "${BASH_REMATCH[1]}" in
        (review-correctness|review-security|review-spec|plan-critic) _drm_mine=1; break ;;
        (*:review-correctness|*:review-security|*:review-spec|*:plan-critic) _drm_mine=1; break ;;
    esac
    _drm_rest="${_drm_rest#*"${BASH_REMATCH[0]}"}"
done
[ "$_drm_mine" -eq 1 ] || exit 0

_drm_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_drm_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_drm_dir/../lib/heartbeat.sh"

devloop_enabled 2>/dev/null && devloop_heartbeat "deny-reviewer-mutation.sh"

tool=$(_devloop_getpath "$payload" tool_name)
[ -z "$tool" ] || [ "$tool" = "Bash" ] || exit 0
cmd=$(_devloop_getpath "$payload" tool_input.command)
[ -n "$cmd" ] || exit 0

norm=$(printf '%s' "$cmd" | tr '\n' ';')

deny() {
    {
        echo "[deny-reviewer-mutation] BLOCKED: $1"
        echo "  A reviewer reads and proves; it never writes the tree, commits, pushes, merges,"
        echo "  approves, or moves cards (review-contract.md). Put a proposed fix in your"
        echo "  report as a diff or a failing test for the implementer; write scratch files"
        echo "  under \$TMPDIR or /tmp only."
    } >&2
    exit 2
}

# --- git write verbs ----------------------------------------------------------
gitpfx='(^|[;&|][[:space:]]*|[[:space:]])git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+)?[[:space:]]+'
if [[ "$norm" =~ ${gitpfx}(commit|push|merge|rebase|reset|revert|cherry-pick|am|apply|stash|checkout|switch|clean|rm|mv|add|restore|notes|update-ref|symbolic-ref|filter-branch|filter-repo)([[:space:]]|$) ]]; then
    deny "git ${BASH_REMATCH[3]} mutates the checkout or history"
fi
if [[ "$norm" =~ ${gitpfx}tag([[:space:]]|$) ]] && ! [[ "$norm" =~ ${gitpfx}tag[[:space:]]+(-l|--list)([[:space:]]|$) ]]; then
    deny "git tag (other than -l/--list) writes a ref"
fi
if [[ "$norm" =~ ${gitpfx}branch[[:space:]]+(-[a-zA-Z]*[dDmMcC][a-zA-Z]*)([[:space:]]|$) ]]; then
    deny "git branch ${BASH_REMATCH[3]} writes a ref"
fi
if [[ "$norm" =~ ${gitpfx}worktree[[:space:]]+(add|remove|prune|move|lock|unlock|repair)([[:space:]]|$) ]]; then
    deny "git worktree ${BASH_REMATCH[3]} changes the checkout set"
fi

# --- gh mutations ---------------------------------------------------------------
ghpfx='(^|[;&|][[:space:]]*|[[:space:]])gh[[:space:]]+'
if [[ "$norm" =~ ${ghpfx}pr[[:space:]]+(create|merge|edit|review|close|reopen|ready|comment|checkout|lock|unlock|update-branch)([[:space:]]|$) ]]; then
    deny "gh pr ${BASH_REMATCH[2]} is an approval/merge/mutation surface -- a reviewer never touches it"
fi
if [[ "$norm" =~ ${ghpfx}issue[[:space:]]+(create|edit|close|reopen|comment|delete|transfer|pin|unpin|lock|unlock|develop)([[:space:]]|$) ]]; then
    deny "gh issue ${BASH_REMATCH[2]} mutates the tracker"
fi
if [[ "$norm" =~ ${ghpfx}(release|label|repo|workflow|run|secret|variable|ruleset|gist|codespace)[[:space:]]+(create|edit|delete|upload|rerun|cancel|set|remove|enable|disable|dispatch|run|fork|sync|archive|unarchive|rename|clone|deploy-key|watch)([[:space:]]|$) ]]; then
    deny "gh ${BASH_REMATCH[2]} ${BASH_REMATCH[3]} mutates GitHub state"
fi
if [[ "$norm" =~ ${ghpfx}api([[:space:]]|$) ]]; then
    apiseg="${norm#*gh api}"; apiseg="${apiseg%%;*}"; apiseg="${apiseg%%&&*}"; apiseg="${apiseg%%||*}"
    if [[ "$apiseg" =~ (^|[[:space:]])(-X|--method)[[:space:]]*=?[[:space:]]*(POST|PUT|PATCH|DELETE) ]] \
        || [[ "$apiseg" =~ (^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]=]|$) ]]; then
        deny "gh api with a write method or a field payload mutates GitHub state"
    fi
fi

_drm_unquote() { # sets _drm_u to <string> without ' " and backslash, and without the $ of $'...' and $"..."
    local sq="'" dq='"' bs='\'
    _drm_u="${1//\$"$sq"/}"; _drm_u="${_drm_u//\$"$dq"/}"
    _drm_u="${_drm_u//"$sq"/}"; _drm_u="${_drm_u//"$dq"/}"; _drm_u="${_drm_u//"$bs"/}"
}

# --- lines that only read ---------------------------------------------------------
# rc 0 iff every command of <line> is a plain reader with literal arguments: no write, assignment, expansion or
# glob, in bash or in zsh. A line it cannot follow to its end is rc 1. No here-document or here-string: bash 3.2
# puts them in a temp file, and a full disk would then skip the check. Limit: a reviewer who sets up a program
# in one call and runs it in another is not stopped here.
_drm_only_reads() { # <line>
    local LC_ALL=C s="$1" st=o w='' q=0 quoted='' first=1 i=0 c p words
    words=()
    [ "${#s}" -le 2000 ] || return 1
    case "$s" in (*[!$'\t\n'\ -~]*) return 1 ;; esac
    for p in 'T=$(mktemp -d) && export TMPDIR=$T && ' 'T=$(mktemp -d) && export TMPDIR="$T" && '; do
        case "$s" in ("$p"*) s="${s#"$p"}"; break ;; esac
    done
    # st: o outside quotes, s in single quotes, d in double quotes. w: the word so far; q: 1 once it had a quote.
    while :; do
        c="${s:i:1}"; i=$((i + 1))
        case "$st$c" in
            (s|d) return 1 ;;   # the line ends inside a quote
            ("s'"|'d"') st=o ;;
            (d[\$\`\\!]) return 1 ;;
            (s*|d*) w="$w$c" ;;
            ("o'") st=s; q=1 ;;
            ('o"') st=d; q=1 ;;
            (o[a-zA-Z0-9_./:,@%+-]) w="$w$c" ;;
            # Both still expand after an empty quote, and ~ after = or : too.
            (o=) [ -n "$w" ] || return 1; w="$w$c" ;;
            (o~) case "$w" in (""|*[=:]) return 1 ;; esac; w="$w$c" ;;
            (o\>)
                [ "$q" = 0 ] || return 1
                for p in '2>&1' '2>/dev/null' '>/dev/null' ''; do
                    case "$w${s:i-1}" in ("$p"|"$p"[$' \t\n;|&']*) break ;; esac
                done
                [ -n "$p" ] || return 1
                i=$((i - 1 + ${#p} - ${#w})); w='' ;;
            (o|o[$' \t\n;|&'])
                if [ "$w$q" != 0 ]; then words[${#quoted}]="$w"; quoted="$quoted$q"; w=''; q=0; fi
                case "$c" in
                    (' '|$'\t') continue ;;
                    (\&) [ "${s:i:1}" = \& ] || return 1; i=$((i + 1)) ;;
                    (\|) [ "${s:i:1}" != \| ] || i=$((i + 1)) ;;
                esac
                [ -n "$quoted" ] || return 1
                _drm_reader "$first" "$quoted" "${words[@]}" || return 1
                [ -n "$c" ] || return 0
                first=0; quoted=''; words=() ;;
            (*) return 1 ;;
        esac
    done
}

_drm_reader() { # <1 for the line's first command> <one digit per word, 1 if quoted> <word>...: rc 0 iff it only reads
    local first="$1" quoted="$2" verb="$3" a re
    shift 3
    [ "${quoted:0:1}" = 0 ] || return 1
    case "$verb" in
        (cat|head|tail|wc|ls|echo) ;;
        (cd) [ "$first" = 1 ] && [ $# -eq 1 ] || return 1 ;;
        (diff) for a; do case "$a" in (-o*) return 1 ;; esac; done ;;
        (grep)
            for a; do case "$a" in
                (--|--include=*|--exclude=*|--exclude-dir=*|--count|--line-number|--color=never) ;;
                (--*) return 1 ;;
            esac; done ;;
        (sed)
            a=$'([0-9]+|[$]|/[^][/\\\n]+/)'; re="(${a}(,${a})?)?p"; re="^${re}(;${re})*\$"
            [ "${1:-}" = -n ] && [[ "${2:-}" =~ $re ]] || return 1
            shift 2
            for a; do case "$a" in (-*) return 1 ;; esac; done ;;
        (awk)
            case "${1:-}" in
                (-F) case "${2:--}" in (-*) return 1 ;; esac; shift 2 ;;
                (-F*) shift ;;
            esac
            [ "${quoted:${#quoted}-$#:1}" = 1 ] || return 1   # the program is quoted
            a="${1//||/ }"; a="${a//>=/ }"
            case "$a" in (-*|*[\|\>@]*|*system*|*getline*|*ENVIRON*) return 1 ;; esac
            shift
            for a; do case "$a" in (-*|*=*) return 1 ;; esac; done ;;
        (git)
            case "${1:-}" in (-C) [ $# -ge 2 ] || return 1; shift 2 ;; (--no-pager) shift ;; esac
            verb="${1:-}"
            case "$verb" in (diff|show|log|blame|grep) ;; (*) return 1 ;; esac
            for a; do case "$a" in
                (--oneline) ;;
                (--o*|--ext*|--exec*|--textc*|--no-index|-O*) return 1 ;;
                (-[!-]*O*) [ "$verb" != grep ] || return 1 ;;
            esac; done
            # A script given to git diff stands after `--`: before it, git guesses between a revision and a path.
            [ "$verb" != diff ] || case " $* " in (*' -- '*) ;; (*.sh*) return 1 ;; esac ;;
        (*.sh) [[ "${verb##*/} ${1:-}" =~ ^$readre ]] || return 1 ;;
        (*) return 1 ;;
    esac
}

# --- loop planes (kanban, claims, finalize) -------------------------------------
# Anchored at a name boundary: the selftest a reviewer runs to PROVE a finding
# (tests/check-merge-queue.sh, check-receipt.sh, check-kanban-recovery.sh ...)
# ends in a guarded script's name and must not read as an invocation of it.
# A line that names guarded scripts is refused unless each has one of its own read-only verbs or the line only reads.
loopre='(^|[^A-Za-z0-9_-])(kanban|claim-card|ship-finish|escalate-card|file-card|file-friction|merge-queue|promote-card|kanban-recovery|kanban-groom|kanban-backfill-issues|readiness-apply|adopt-apply|init-generate|swarm-lane|receipt|review-stamp)\.sh'
readre='(kanban\.sh[[:space:]]+(show|gate-status|list|audit)|claim-card\.sh[[:space:]]+(check|list|ready)|swarm-lane\.sh[[:space:]]+(get|list|active|stalled|recover)|receipt\.sh[[:space:]]+(digest|sample)|review-stamp\.sh[[:space:]]+(check|show|heading|rounds))([[:space:];&|)]|$)'
_drm_named=0
# Two copies of the line are searched, in lower case (a Mac volume finds Merge-Queue.sh): one with a space for each quote
# and backslash (bash -c'merge-queue.sh drain'), one with them and the joined lines taken out, as the shell reads a split
# name. There `\.sh` stays no name on a line that holds a quote: grep 'merge-queue\.sh' is a pattern. `left` is both
# without the names that have a read-only verb.
rest=$(printf '%s' "$norm" | LC_ALL=C tr "'\"\\\\A-Z" '   a-z') &&
    rest="$rest;"$(printf '%s' "$cmd" | LC_ALL=C tr '\nA-Z' '\001a-z' | LC_ALL=C sed -E -e $'s/\\\\\001//g' -e $'y/\001/;/' \
        -e "/['\"]/s/\\\\[.]sh/,sh/g" -e "s/[$](['\"])/\\1/g; s/['\"\\\\]//g") &&
    left=$(printf '%s' "$rest" | LC_ALL=C sed -E "s/$readre/ \\7/g") ||
    deny "tr or sed failed, so the line could not be searched for loop scripts"
if [[ "$rest" =~ $loopre ]]; then _drm_named=1; fi
if [[ "$left" =~ $loopre ]]; then
    script="${BASH_REMATCH[2]}"
    _drm_only_reads "$cmd" || deny "$script.sh mutates the kanban/claim/finalize plane; besides its read-only verbs, a line that names it fits only when it is one line of plain ASCII holding plain cd (first), git diff/show/log/blame/grep (git diff takes paths after --), grep, sed -n, awk, cat, head, tail, wc, diff, ls or echo commands with literal arguments, joined by ; && || or |, redirecting only to /dev/null or 2>&1"
fi

# --- in-place editors ---------------------------------------------------------------
if [[ "$norm" =~ (^|[;&|][[:space:]]*|[[:space:]])sed[[:space:]]+(-[a-zA-Z]*i|--in-place) ]]; then
    deny "sed -i edits a file in place"
fi
if [[ "$norm" =~ (^|[;&|][[:space:]]*|[[:space:]])perl[[:space:]]+-[a-zA-Z]*i ]]; then
    deny "perl -i edits a file in place"
fi

# --- writes by path: redirects + file verbs ---------------------------------------
_drm_climbs() { # rc 0 iff <token> has a `..` segment, quoted or not, or a brace list that can make one
    # In order: two dots side by side or in two parts of a list ({a,.}./x); a zsh range that holds a dot ({-..0}); a
    # list that a quoted space or ; cut short.
    local re='[/{,}][.]([{,}](.*[{,}])?)?[.]([/{,}]|$)|[{][^A-Za-z0-9]?[.][.]|[.][.][^A-Za-z0-9]?[}]|(^|[^$])[{]([^{}]|[{][^{}]*[}])*$'
    _drm_unquote "$1"
    [[ "$_drm_u" =~ $re ]]
}

_drm_scratch() { # rc 0 iff <token> names a scratch location
    local t="$1" var re rest2 val found real nxt guard='' sq="'" dq='"'
    [ "$_drm_named" -eq 1 ] || guard='(:[?])?'   # a rebuild may guard the variable: cd "${T:?}"
    if _drm_climbs "$t"; then return 1; fi   # a traversal out of scratch (/tmp/../dev/null) is not scratch
    t="${t#\"}"; t="${t#\'}"
    case "$t" in
        /tmp|/tmp/*|/private/tmp/*|/var/folders/*) return 0 ;;
        '$TMPDIR'*|'${TMPDIR'*|'$CLAUDE_SCRATCHPAD'*|'${CLAUDE_SCRATCHPAD'*|'$scratchpad_dir'*|'${scratchpad_dir'*) return 0 ;;
        '$'*)
            var="${t#\$}"; var="${var#\{}"; var="${var%%[!A-Za-z0-9_]*}"
            [ -n "$var" ] || return 1
            # Judge the variable by EVERY assignment in the command: each one must be
            # scratch, so neither an earlier nor a later assignment can launder a /dev
            # or `..` value (whatever order the uses and assignments run in).
            re="(^|[;&|[:space:]])${var}=(${dq}[^${dq}]*${dq}|${sq}[^${sq}]*${sq}|[^[:space:];&|]*)"
            rest2="$norm"; found=0; real=0
            while [[ "$rest2" =~ $re ]]; do
                val="${BASH_REMATCH[2]}"; found=1
                rest2="${rest2#*"${BASH_REMATCH[0]}"}"
                _drm_unquote "$val"
                case "$_drm_u" in
                    */..|*/../*) return 1 ;;   # a traversal is never scratch, quoted or not
                esac
                # A rebuilt scratch variable (command-substituted cd-then-pwd of itself, the macOS form) inherits
                # the verdict of the variable's OTHER assignments, judged in this same loop; it
                # is not itself evidence of scratch.
                case "$val" in
                    '$'?cd)   # the value is dollar, open paren, "cd": a command-substituted cd
                        nxt="^[[:space:]]+\"?\\\$\{?${var}${guard}\}?\"?[[:space:]]*&&[[:space:]]*pwd([[:space:]]+-[LP])?[[:space:]]*\)([;&|[:space:]]|\$)"
                        if [[ "$rest2" =~ $nxt ]]; then continue; fi ;;
                esac
                real=1
                val="${val#\"}"; val="${val#\'}"
                case "$val" in
                    '$(mktemp'*|'`mktemp'*|'$TMPDIR'*|'${TMPDIR'*|'$CLAUDE_SCRATCHPAD'*|'${CLAUDE_SCRATCHPAD'*|'$scratchpad_dir'*|'${scratchpad_dir'*) continue ;;
                    '$'*) return 1 ;;   # another variable: not followed further
                esac
                _drm_scratch "$val" || return 1
            done
            [ "$found" -eq 1 ] && [ "$real" -eq 1 ] || return 1
            # A value with spaces (`$(mktemp -d)/../x`) is captured only up to its first
            # space above, so also reject a `..` segment anywhere in the raw assignment.
            re="(^|[;&|[:space:]])${var}=[^;&|]*/[.][.]([^A-Za-z0-9_-]|\$)"
            _drm_unquote "$norm"
            if [[ "$_drm_u" =~ $re ]]; then return 1; fi
            return 0
            ;;
    esac
    return 1
}

_drm_sink() { # rc 0 iff <token> is a discard/stream device, allowed ONLY as a > / >> redirect target
    local t="$1"
    if _drm_climbs "$t"; then return 1; fi
    t="${t#\"}"; t="${t#\'}"; t="${t%\"}"; t="${t%\'}"
    case "$t" in
        /dev/null|/dev/stdout|/dev/stderr|/dev/fd/[0-9]*) return 0 ;;
    esac
    return 1
}

# Targets of > >> >| and their fd-numbered / &> forms (2>file, 2>>file, 2>|file, &>file,
# &>>file) -- all are writes. The prefix excludes < and > so the second > of
# `>>` is not read as a fresh redirect; `2>&1` / `>&2` have no path target and never match.
redirre='(^|[^0-9<>&]|[[:space:];&|][0-9]+&?|[[:space:];&|]&)(>>|>\||>)[[:space:]]*([^[:space:];&|)]+)'
rest="$norm"
while [[ "$rest" =~ $redirre ]]; do
    tgt="${BASH_REMATCH[3]}"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
    case "$tgt" in
        \&*) continue ;;   # an fd duplication such as &2 names no file
        =*) if _drm_only_reads "$cmd"; then break; fi ;;   # a >= in a line that only reads is no redirect
    esac
    _drm_scratch "$tgt" || _drm_sink "$tgt" || deny "a redirect writes '$tgt' -- only scratch (\$TMPDIR, /tmp) is writable for a reviewer (a quoted '>' in a pattern also trips this; rephrase)"
done

_drm_judge() { # <verb> <token>: deny unless the token is a scratch location
    local verb="$1" tok="$2"
    # tee into a stream sink (2>&1 | tee /dev/stderr) is harmless; every other verb is not
    if [ "$verb" = tee ] && _drm_sink "$tok"; then return 0; fi
    _drm_scratch "$tok" && return 0
    case "$tok" in
        /dev/*|\"/dev/*|\'/dev/*) deny "$verb targets '$tok' -- /dev paths are never allowed as file-verb arguments" ;;
    esac
    deny "$verb targets '$tok' -- only scratch (\$TMPDIR, /tmp) is writable for a reviewer"
}

# A quote, backslash or /path/ prefix before the verb is honoured only at command
# position (start, or after ; & |, optionally behind a wrapper word with its flags and
# VAR=x words: env sudo nice command nohup time), so a quoted verb inside a grep
# pattern or a verb binary named as an argument (`ls /bin/rm`) is not read as a write.
# Groups: 1 prefix, 2 command position, 3-6 wrapper, 7 /path/, 8 verb, 9 arguments.
wrap='((env|sudo|nice|command|nohup|time)([[:space:]]+(-[^[:space:];&|]*|[A-Za-z_][A-Za-z0-9_]*=[^[:space:];&|]*|[0-9]+))*[[:space:]]+)?'
# `<>` opens its target read-write with O_CREAT -- a write, not a read: judge
# its target like a > target. (The verb-argument loop skips < -shaped words; this scan
# is what keeps `touch a <>/etc/x` and `cat a <>/etc/x` denied.) `>&word` (zsh also >&! and >&|) writes the
# file word, but in 2>&1, >&- or awk '/>&2/' no file is named. A lone quote ends a quoted pattern: grep '<>'.
rwre='([0-9]*<>|>&[!|]?)[[:space:]]*([^[:space:];&|)<>]+)'
rest="$norm"
while [[ "$rest" =~ $rwre ]]; do
    op="${BASH_REMATCH[1]}"; tgt="${BASH_REMATCH[2]}"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
    case "$op ${tgt#[\"\']}" in (*' '|\>*' '[![:alpha:]_/.~]*) continue ;; esac
    _drm_scratch "$tgt" || _drm_sink "$tgt" || { _drm_only_reads "$cmd" && break; } || deny "a $op redirect opens '$tgt' for writing -- only scratch (\$TMPDIR, /tmp) is writable for a reviewer (a $op inside a pattern also trips this; rephrase)"
done

filere='((^|[;&|][[:space:]]*)'"$wrap"'[\\"'"'"']?(/[^[:space:];&|]*/)?|[[:space:]])(cp|mv|rm|mkdir|touch|chmod|chown|ln|install|patch|truncate|tee|rsync)[[:space:]]+([^;&|]*)'
chmodre='^([;&|][[:space:]]*)?chmod[[:space:]]+\+x[[:space:]]+["$/]'
rest="$norm"
while [[ "$rest" =~ $filere ]]; do
    verb="${BASH_REMATCH[8]}"; args="${BASH_REMATCH[9]}"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
    # The mode of a plain `chmod +x <path>` is not a path.
    if [ "$_drm_named" -eq 0 ] && [[ "${BASH_REMATCH[0]}" =~ $chmodre && "$args" != *[[:space:]]--* ]]; then args="${args#+x}"; fi
    # Every non-flag argument is judged: a source is not exempt, because a link or a
    # `cp -s`/`cp -al` makes it a write path. A redirect word is the redirect scan's business
    # (its target is checked there), so a > -shaped word and its bare operand are skipped, and a
    # < -shaped word too (a read is harmless).
    skipnext=0
    for tok in $args; do
        if [ "$skipnext" -eq 1 ]; then skipnext=0; continue; fi
        case "$tok" in
            [0-9]\>*|\>*|\&\>*|[0-9]\<*|\<*)
                # shellcheck disable=SC2221,SC2222 # each redirection operator is listed for the reader; every one takes the same arm
                case "$tok" in *\>|*\>\>|*\>\||*\<|*\<\<|*\<\<\<) skipnext=1 ;; esac
                continue ;;
            # a glued -t/DIR or --t*=DIR names the target of cp/mv/ln/install: judge the value
            -t/*|--t*=*)
                case "$verb" in
                    cp|mv|ln|install)
                        case "$tok" in --*) _drm_judge "$verb" "${tok#*=}" ;; *) _drm_judge "$verb" "${tok#-t}" ;; esac ;;
                esac
                continue ;;
            -*) continue ;;
        esac
        _drm_judge "$verb" "$tok"
    done
done

exit 0
