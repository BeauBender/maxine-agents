# shellcheck shell=bash
# lib/jurisdiction.sh — hook jurisdiction predicate. SOURCED, not executed: do not add `set -e`/`set -u`
# here — it would leak into the caller's shell (same convention as lib/config.sh). bash-3.2 safe: no
# declare -A, no mapfile, no ${var^^}, no process substitution.
# Why: the Claude Code harness pins a subagent's hook-payload `.cwd` to the CONSUMER repo for the whole
# session, regardless of an in-command `cd`/`-C` to a different repo. An agent working entirely in a FOREIGN
# repo would otherwise trip this repo's guards (require-worktree blocking a foreign commit, stamp-tests-green
# stamping the WRONG repo's HEAD). Every cwd/command-sensitive hook calls this pair right after parsing its payload.
# Jurisdiction is THE CONSUMER REPO THAT OWNS .claude/maxine-agents.json, as _devloop_repo_root() in lib/config.sh
# resolves it (git-common-dir anchor, worktree-correct, cached per process). This file adds target extraction
# and comparison on top, and sources config.sh itself so it works standalone.
# Public API (contracts above each definition): hook_effective_target <command> <payload_cwd>,
# hook_in_jurisdiction <target>.

if [ -n "${__MAXINE_AGENTS_JURISDICTION_SH_SOURCED:-}" ]; then return 0 2>/dev/null || true; fi
__MAXINE_AGENTS_JURISDICTION_SH_SOURCED=1

_jur_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
if [ -f "$_jur_lib_dir/config.sh" ]; then
    # shellcheck source=/dev/null
    . "$_jur_lib_dir/config.sh"
fi
if [ -f "$_jur_lib_dir/command-shape.sh" ]; then
    # shellcheck source=/dev/null
    . "$_jur_lib_dir/command-shape.sh"   # strip_quoted_spans (hook_leading_cd_target)
fi
if [ -f "$_jur_lib_dir/shell-words.sh" ]; then
    # shellcheck source=/dev/null
    . "$_jur_lib_dir/shell-words.sh"   # sw_cd_target: the one cd/pushd resolver
fi
if [ -f "$_jur_lib_dir/hook-eval.sh" ]; then
    # shellcheck source=/dev/null
    . "$_jur_lib_dir/hook-eval.sh"   # hook_git (_jurisdiction_common_dir: not-a-repo vs failed)
fi

# _jur_strip_quotes <raw> — strip ONE layer of surrounding matching quotes.
_jur_strip_quotes() {
    local s="$1"
    s="${s%\"}"; s="${s#\"}"
    s="${s%\'}"; s="${s#\'}"
    printf '%s' "$s"
}

# _jur_resolve_raw <raw> <payload_cwd> -- the directory `cd -- <raw>` reaches from <payload_cwd> (the hook process's
# $PWD when empty), with one layer of surrounding quotes stripped. A thin wrapper of sw_cd_target
# (lib/shell-words.sh), which runs bash's own cd: `~`, `~/x`, `~+` and `~+/x` expand, textual `..` is logical
# (`a/link/../sub` is a/sub), the result is the cd's $PWD. CDPATH is not consulted here (hook_leading_cd_target's
# _JUR_CDPATH_STRICT decides that for its callers). Always echoes something unless the target cannot be told:
#   - a directory bash's cd reaches: that directory (absolute, logical);
#   - one it cannot enter (absent, no search permission): the joined path (absolute or ~ used
#     as is, relative joined to <payload_cwd>), so a caller's own cd of it fails the same way;
#   - a target that cannot be told (`~user`, `~-`, HOME unset for `~`, a name that holds a newline): nothing.
_jur_resolve_raw() {
    local raw base w rc
    raw=$(_jur_strip_quotes "$1")
    base="${2:-$PWD}"
    case "$base" in /*) ;; *) base="$PWD/$base" ;; esac
    # shellcheck disable=SC2088 # matching a literal, unexpanded "~" prefix is the point
    case "$raw" in "~"*) w="u	$raw" ;; *) w="g	$raw" ;; esac
    if command -v sw_cd_target >/dev/null 2>&1; then
        sw_cd_target -w -c '' -m L "$base" cd -- "$w" >/dev/null; rc=$?
    else
        rc=2   # the resolver is missing: the joined path, as before
    fi
    case "$rc" in
        0) printf '%s' "$SW_CD_DIR"; return 0 ;;
        1) return 0 ;;
    esac
    # shellcheck disable=SC2088
    case "$raw" in
        "~") if [ -n "${HOME:-}" ]; then printf '%s' "$HOME"; else printf '%s' "$raw"; fi ;;
        "~/"*) if [ -n "${HOME:-}" ]; then printf '%s/%s' "$HOME" "${raw#\~/}"; else printf '%s' "$raw"; fi ;;
        /*) printf '%s' "$raw" ;;
        *) if [ -n "$2" ]; then printf '%s/%s' "$2" "$raw"; else printf '%s' "$raw"; fi ;;
    esac
}

# hook_effective_target <command> <payload_cwd> -- echoes the path <command> will ACTUALLY operate against: the directory its
# first cd/pushd chain reaches (sw_cd_target, as bash's cd would; an empty line when that cannot be told or the cd fails), else
# the first `-C <path>` in a command that mentions git, else <payload_cwd>. Always echoes a line, always rc 0: a resolver,
# not a validator. A command that names a word that can move
# the shell (cd pushd popd eval source . shopt set trap exec function coproc alias enable) is read by sw_cd_target (the
# reader's real words: a cd in quoted text or prose is no cd). Its target is trusted only when it is the LEADING cd/pushd
# chain (options -P -L -e --, CDPATH -- the hook's own or one the command sets --, `~`, `~+`, textual `..`) and nothing
# after the chain can move the shell. Otherwise -- a later cd/popd/eval/source/trap/..., a cd that is not leading, a
# dynamic target, ~user, a CDPATH that cannot be read, a chain cd that fails, a refused command whose text after the
# leading chain holds a move word -- it echoes an empty line: hook_in_jurisdiction enforces on an empty target.
hook_effective_target() {
    local cmd="$1" payload_cwd="$2" raw="" resolved base out rc
    # any word that can move the shell, followed by anything that is no word character (`cd;`, `cd&&`, `cd)` too)
    local re_cd='(^|[^[:alnum:]_])(cd|pushd|popd|eval|source|shopt|set|trap|exec|function|coproc|alias|enable|mapfil[e]|readarra[y])([^[:alnum:]_]|$)'
    local re_dot='(^|[;&|({[:space:]])[.][[:space:]]'

    if { [[ "$cmd" =~ $re_cd ]] || [[ "$cmd" =~ $re_dot ]]; } && command -v sw_cd_target >/dev/null 2>&1; then
        base="${payload_cwd:-$PWD}"
        case "$base" in /*) ;; *) base="$PWD/$base" ;; esac
        out=$(sw_cd_target "$cmd" "$base"); rc=$?
        case "$rc" in
            0) printf '%s\n' "$out"; return 0 ;;
            3) ;;   # no cd and nothing that may move the shell: a `git -C`, else the payload cwd
            *) printf '\n'; return 0 ;;
        esac
    fi
    if [[ "$cmd" == *git* ]] && [[ "$cmd" =~ (^|[[:space:]])-C[[:space:]]+([^[:space:]\;\&\|]+) ]]; then
        raw="${BASH_REMATCH[2]}"
    fi

    if [ -z "$raw" ]; then
        printf '%s\n' "$payload_cwd"
        return 0
    fi

    resolved=$(_jur_resolve_raw "$raw" "$payload_cwd")
    printf '%s\n' "$resolved"
    return 0
}

# hook_leading_cd_target <command> <payload_cwd> (an allowlist)
# The directory the command's commands run in, when that is provable: the payload cwd with
# every LEADING `cd <literal-dir> &&` link applied in order, each relative to the previous
# (`cd a && cd b && gate` -> b). Prints it and returns 0. Returns 1, printing nothing, unless
# the WHOLE command has a shape whose effect on the shell's directory is known.
# The command is read by _jur_lex, which follows quotes, $'...', substitutions, heredoc bodies, comments and line continuations as bash does, and refuses
# what it cannot follow. Then:
#   - the leading chain is `cd <dir>` links joined by `&&` only (`cd a; cd b; gate` refuses:
#     a failed cd in a `;` chain leaves the shell in the previous tree), and <dir> is one
#     literal word (no `$`, glob, backtick, `-`, `~user`), bare or in one pair of quotes;
#   - every later command is a simple command: optional NAME=value words, an optional
#     `time [-p]` / `env` / `nohup` wrapper (no other flag: `env -C DIR` changes directory),
#     then a command word made of [A-Za-z0-9_./+@-] (or `:` or `[`) that is a path, an
#     external command name, or one of the builtins that cannot move the shell or change
#     how a later word runs (_jur_word_ok: echo, printf, test, export, ...). So cd, pushd,
#     popd, source/`.`, eval, exec, builtin, command, trap, alias, shopt, set and every
#     keyword (`if`, `{`, `!`, `case`, ...) refuse,
#     and so does any command word spelled with a quote, backslash or expansion (`"cd"`,
#     `\cd`, `c''d`, `$x`, `c${x}d`, `{cd,}`);
#   - a `git` command with a `-C` word refuses (it names another tree; the on-switch callers
#     rely on that), and any `(`, `((`, `;;` or `[[` at the top level refuses.
# Arguments are never read as commands: `make -C sub test` and `gh pr create --body cd`
# resolve. A heredoc body is data to this reader: whatever could run it as a command in this
# shell (a `$(...)` or `$x` command word, eval, source) refuses on its own.
# hook_effective_target (first cd anywhere) stays as it was for the jurisdiction callers;
# a writer that STAMPS a tree must use this one.
hook_leading_cd_target() {
    local cur="$2" toks k a v n=0 i=0 raw st seen lastop wrapper=""
    local re_bad='[]$`*?[{\"'"'"'<>]'
    local -a TK=() TA=() TV=()
    toks=$(_jur_lex "$1") || return 1
    while IFS=$'\t' read -r k a v; do
        case "$k" in h|r) continue ;; esac   # a heredoc body or a redirection target is data to this reader
        TK[n]="$k"; TA[n]="$a"; TV[n]="$v"; n=$((n + 1))
    done <<JURLEXEOF
$toks
JURLEXEOF
    # the lexer ends with `o end`, or with one `e <reason>` record when it refuses
    [ "$n" -gt 0 ] && [ "${TK[n-1]:-}" = o ] && [ "${TA[n-1]:-}" = end ] || return 1
    while [ "${TK[i]:-}" = o ] && [ "${TA[i]:-}" = nl ]; do i=$((i + 1)); done
    while [ "${TK[i]:-}" = w ] && [ "${TA[i]:-}" = L ] && [ "${TV[i]:-}" = cd ]; do
        [ "${TK[i+1]:-}" = w ] || return 1
        case "${TA[i+1]:-}" in L|S) ;; *) return 1 ;; esac
        [ "${TK[i+2]:-}" = o ] && [ "${TA[i+2]:-}" = "&&" ] || return 1
        raw="${TV[i+1]:-}"
        case "$raw" in ''|-*) return 1 ;; esac
        if [[ "$raw" =~ $re_bad ]]; then return 1; fi
        # shellcheck disable=SC2088 # the patterns match a literal leading ~
        case "$raw" in
            "~"|"~/"*) [ "${TA[i+1]:-}" = L ] || return 1 ;;   # bash expands no quoted ~
            "~"*) return 1 ;;
        esac
        # _JUR_CDPATH_STRICT (hook_resolve_run_dir): under a CDPATH bash looks a relative
        # name up there first, so its link is not provable from the payload cwd when an absolute
        # entry holds that name, or an entry is not a literal absolute path
        if [ -n "${_JUR_CDPATH_STRICT:-}" ] && [ -n "${CDPATH:-}" ]; then
            # shellcheck disable=SC2088 # the patterns match a literal leading ~
            case "$raw" in
                /*|"~"|"~/"*|.|..|./*|../*) ;;
                *) _jur_cdpath_may_hold "$raw" && return 1 ;;
            esac
        fi
        cur=$(_jur_resolve_raw "$raw" "$cur")
        [ -n "$cur" ] || return 1   # a link whose directory cannot be told
        i=$((i + 3))
        while [ "${TK[i]:-}" = o ] && [ "${TA[i]:-}" = nl ]; do i=$((i + 1)); done
    done
    st=pre; seen=0; lastop=""
    while [ "$i" -lt "$n" ]; do
        k="${TK[i]:-}"; a="${TA[i]:-}"; v="${TV[i]:-}"; i=$((i + 1))
        if [ "$k" = o ]; then
            if [ "$seen" -eq 0 ]; then
                # a newline right after `&&`, `||` or `|` continues the list
                if [ "$a" = nl ]; then case "$lastop" in "&&"|"||"|"|") continue ;; esac; fi
                # an operator with no command before it is a syntax error bash recovers from
                case "$a" in "&&"|"||"|"|"|"&"|";") return 1 ;; esac
            fi
            [ "$a" = end ] && break
            st=pre; seen=0; lastop="$a"
            continue
        fi
        [ "$k" = w ] || return 1
        case "$st" in
            pre|wrap)
                seen=1
                [ "$a" = A ] && continue
                # `time -p` is the only wrapper flag accepted: GNU `env -C DIR` / `--chdir`
                # runs its command in DIR, and a flag's argument would be read as the word
                if [ "$st" = wrap ] && [ "$a" = L ] && [ "$wrapper" = time ] && [ "$v" = -p ]; then
                    continue
                fi
                [ "$a" = L ] || return 1
                case "$v" in time|env|nohup) st=wrap; wrapper="$v"; continue ;; esac
                _jur_word_ok "$v" || return 1
                case "$v" in git|*/git) st=git ;; *) st=args ;; esac
                ;;
            git) [ "$a" = L ] && [ "$v" = -C ] && return 1 ;;
        esac
    done
    printf '%s\n' "$cur"
    return 0
}

# _jur_cdpath_may_hold <name> -- rc 0 when the inherited $CDPATH may send `cd <name>` elsewhere: an
# absolute entry that holds <name>, or an entry that is not a literal absolute path (`.` and an empty
# entry are the cwd itself)
_jur_cdpath_may_hold() {
    local rest="$CDPATH" e
    while :; do
        e="${rest%%:*}"
        case "$e" in
            ''|.) ;;
            /*) case "$e" in *[\$\`\*\?\[]*) return 0 ;; esac; [ -e "$e/$1" ] && return 0 ;;
            *) return 0 ;;
        esac
        case "$rest" in *:*) rest="${rest#*:}" ;; *) break ;; esac
    done
    return 1
}

# _jur_word_ok <word> -- rc 0 when <word>, a literal command word, cannot move the shell's
# directory, change how a later command word runs, or stop the later words from running
# (exit, return and kill refuse: `exit 0; gate` exits 0 without running the gate): a path
# (an external program), an external command name, or one of the listed builtins. Every
# other bash builtin and keyword is listed and returns 1; a word in neither list is taken
# for an external command (every bash 5.2 builtin is listed).
_jur_word_ok() {
    # shellcheck disable=SC1010 # the patterns name shell keywords as words
    case "$1" in
        '['|:) return 0 ;;
        ''|-*) return 1 ;;
        *[!A-Za-z0-9_./+@-]*) return 1 ;;
        */*) return 0 ;;
        echo|printf|true|false|pwd|test|export|unset|readonly|declare|typeset|local|let|read|shift|wait|type|ulimit|umask|getopts|times|caller|help|dirs) return 0 ;;
        .|..|source|cd|pushd|popd|eval|exec|exit|return|kill|builtin|command|alias|unalias|trap|shopt|set|enable|fc|history|bind|complete|compgen|compopt|bg|fg|disown|suspend|jobs|mapfil[e]|readarra[y]|break|continue|hash|logout|coproc|if|then|else|elif|fi|case|esac|for|select|while|until|do|done|in|function|time) return 1 ;;
    esac
    return 0
}

# _jur_lex <command> -- the top-level token stream of <command> (lib/shell-words.awk), one record per line:
#   w<TAB>L<TAB><text>   a literal word (no quote, backslash, `$` or backtick in it)
#   w<TAB>S<TAB><value>  a word that is one '...' or "..." span of plain text (no `$`, `\`,
#                        backtick, tab or newline in it), with its quotes removed
#   w<TAB>A<TAB><raw>    a NAME=value / NAME+=value assignment word
#   w<TAB>X<TAB><raw>    any other word (quotes, escapes or expansions in it)
#   r<TAB><raw>          a redirection's target word (`2>"$x"`, `<<< "$(...)"`), right where it ends
#   h<TAB><q|u><TAB><raw> a heredoc body (its lines, without the delimiter line), right after the
#                        newline that ends its opener's line; q when the delimiter is quoted (the body
#                        is not expanded), u when it is not (its $( ) and backticks run)
# <raw> is the word's or body's text as written (a $( ) word holds no heredoc body: that is its h
# record), with each backslash doubled and each tab and newline written as \t and \n.
#   o<TAB><op>           &&  ||  ;  |  &  nl (a newline)  end (always the last record)
#   e<TAB><reason>       the lexer refuses the command; nothing follows
# Redirections and their targets are consumed (never words); a heredoc's body is consumed
# with its delimiter line. Quotes, $'...' (with its backslash escapes), $( ), $(( )), ${ },
# backticks and comments are followed as bash reads them, nested, across lines. Where this
# reader could disagree with bash about where a construct ends, it refuses instead: a `(`,
# `)`, `;;` or `;&` at the top level, a `<` or `>` glued to a word that is not an fd number,
# a heredoc opener inside quotes or glued to a word, a delimiter that is not a plain word, a
# quote, backslash or newline inside $(( )) or ${ }, and anything still open at the end.
# A thin alias of the shared reader's jur-lex stream (lib/shell-words.awk, default mode;
# lib/shell-words.sh documents its extended stream).
# An all-ASCII command is lexed with LC_ALL=C. macOS awk (20200816) indexes a UTF-8 locale's strings by
# character, so its per-character substr made the lexer quadratic there (9 s for a 57 KB command, 1.1 s in C); on ASCII
# input the two locales give the same records (compared over the shell-words corpora and 1500 random syntax strings in all
# three modes). A command holding any byte >= 0x80 is lexed in the caller's locale.
# That awk is quadratic in a UTF-8 locale (4 KB 3.1 s, 8 KB 10 s on a loaded host) and a hook that
# outlives its timeout lets the command through, so a non-ASCII command longer than _JUR_LEX_SMALL characters is lexed
# under the shared time box (lib/bounded.sh), and only while the process has run less than _JUR_LEX_SECS seconds
# (SECONDS counts from the hook's start, in its $( ) subshells too, so the budget covers every lex of one command).
# A lex that hits the box, or is not started because the budget is spent, prints an e record and returns 3: the
# callers count rc 3 as a create or as "cannot be read", never as a command that runs none. Smaller and ASCII
# commands are lexed directly (no box, no perl). MAXINE_AGENTS_TEST_LEX_SECS overrides the budget for tests only.
# (the override is a test knob that may only shorten the budget -- whole digits, at most 20; anything
# else is ignored. Unchecked, it reached $(( )), which evaluates a value as an expression: `x[$(cmd)]` ran cmd)
_JUR_LEX_SECS=20
case "${MAXINE_AGENTS_TEST_LEX_SECS:-}" in
    ''|*[!0-9]*) ;;
    ?|??) _JUR_LEX_SECS=${MAXINE_AGENTS_TEST_LEX_SECS#0}; _JUR_LEX_SECS=${_JUR_LEX_SECS:-0}
          [ "$_JUR_LEX_SECS" -le 20 ] || _JUR_LEX_SECS=20 ;;
esac
# (16384: measured CPU of one lex in en_US.UTF-8 on the dev host -- 29 KB 1.6 s, 59 KB 6.9 s, so about 0.4 s at 16 KB, where
# the perl box's own start-up, tens of milliseconds, is a small part; below it no lex is slow enough to matter)
_JUR_LEX_SMALL=16384
_jur_ascii() { local LC_ALL=C; case "$1" in *[$'\200'-$'\377']*) return 1 ;; esac; return 0; }
_jur_lex() {
    local left rc
    [ -f "$_jur_lib_dir/shell-words.awk" ] || { printf 'e\tlexer missing\n'; return 1; }
    if _jur_ascii "$1"; then printf '%s' "$1" | LC_ALL=C awk -f "$_jur_lib_dir/shell-words.awk"; return; fi
    if [ "${#1}" -le "$_JUR_LEX_SMALL" ]; then printf '%s' "$1" | awk -f "$_jur_lib_dir/shell-words.awk"; return; fi
    left=$((_JUR_LEX_SECS - SECONDS))
    [ "$left" -ge 1 ] || { printf 'e\tthe lexer ran out of time\n'; return 3; }
    command -v devloop_bounded >/dev/null 2>&1 || . "$_jur_lib_dir/bounded.sh" || { printf 'e\tno time box\n'; return 3; }
    printf '%s' "$1" | devloop_bounded "$left" awk -f "$_jur_lib_dir/shell-words.awk"; rc=$?
    case "$rc" in 0) return 0 ;; 124|125|137|143) printf 'e\tthe lexer ran out of time\n'; return 3 ;; *) return "$rc" ;; esac
}

_jurisdiction_common_dir() {
    # canonical (pwd -P) git-common-dir of a directory. rc 1 when <dir> is
    # cleanly not a repository; rc 2 when git or the cd FAILED --
    # then the reason is printed INSTEAD of a dir (callers run this in $( ),
    # where HOOK_EVAL_* would not survive). A linked WORKTREE's common dir is
    # the MAIN repo's .git — this is the repo-identity test that path
    # comparison can't give us.
    local dir="$1" gcd r
    hook_git "read the git-common-dir of $dir" -C "$dir" rev-parse --git-common-dir
    r=$?
    if [ "$r" -eq 1 ]; then return 1; fi
    if [ "$r" -ne 0 ]; then printf '%s' "$HOOK_EVAL_ERR"; return 2; fi
    gcd="$HOOK_GIT_OUT"
    if [ -z "$gcd" ]; then printf 'git printed no git-common-dir for %s' "$dir"; return 2; fi
    case "$gcd" in
        /*) : ;;
        *) gcd="$dir/$gcd" ;;
    esac
    (cd "$gcd" 2>/dev/null && pwd -P) || { printf 'cannot enter %s' "$gcd"; return 2; }
}

# hook_in_jurisdiction <target>: rc 0 ("IN jurisdiction, enforce") iff <target> resolves to the repo root or a path under it;
# FAILS OPEN (rc 0) on any ambiguity (empty target, unreadable path, unresolvable root); rc 1 only when it POSITIVELY resolves
# OUTSIDE the repo root; rc 2 when the identity comparison itself FAILED (a git error other than "not a git repository"),
# with HOOK_EVAL_STEP/_ERR set: a gate hook blocks on it, `|| exit 0` callers are unaffected.
hook_in_jurisdiction() {
    local target="$1" repo_root canon_root canon_target target_common root_common
    [ -n "$target" ] || return 0   # ambiguous → IN jurisdiction (enforce)

    repo_root=$(_devloop_repo_root 2>/dev/null) || return 0
    [ -n "$repo_root" ] || return 0

    canon_root=$(cd "$repo_root" 2>/dev/null && pwd -P) || return 0
    [ -n "$canon_root" ] || return 0

    canon_target=$(cd "$target" 2>/dev/null && pwd -P) || return 0   # unreadable → fail-open TRUE
    [ -n "$canon_target" ] || return 0

    case "$canon_target" in
        "$canon_root"|"$canon_root"/*) return 0 ;;
    esac

    # Not under the repo root by PATH — but a linked worktree may live
    # anywhere on disk (mktemp worktrees, external checkouts) while being
    # the SAME repo. Compare git identity: same canonical git-common-dir =
    # in jurisdiction.
    local r
    target_common=$(_jurisdiction_common_dir "$canon_target"); r=$?
    if [ "$r" -eq 2 ]; then
        HOOK_EVAL_STEP="read the repo identity of $canon_target"; HOOK_EVAL_ERR="$target_common"; return 2
    fi
    [ "$r" -eq 0 ] || return 1
    root_common=$(_jurisdiction_common_dir "$canon_root"); r=$?
    if [ "$r" -eq 2 ]; then
        # shellcheck disable=SC2034 # read by the hook that sources this file
        HOOK_EVAL_STEP="read the repo identity of $canon_root"; HOOK_EVAL_ERR="$root_common"; return 2
    fi
    [ "$r" -eq 0 ] || return 1
    [ -n "$target_common" ] && [ "$target_common" = "$root_common" ] && return 0

    return 1   # positively, cleanly resolved as a DIFFERENT repo (or not a repo)
}
