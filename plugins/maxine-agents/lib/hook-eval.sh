# shellcheck shell=bash
# lib/hook-eval.sh -- tell "cleanly not applicable" from "could not evaluate" in a gate hook.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe, no process substitution.
# Why: a gate hook that has matched its command must not turn an internal failure on its early paths (a git
# error, fork/EAGAIN, a cwd it cannot enter) into a silent `exit 0`: that reads as "no .claude/maxine-agents.json"
# and the gate opens. Helpers answer 0 ok / 1 cleanly not applicable / 2 failed; on 2 they set HOOK_EVAL_STEP
# (what the hook was doing) and HOOK_EVAL_ERR (git's stderr, or why), and the hook blocks, naming the step.
#   hook_git <step> <git-args...>
#       Runs git (LC_ALL=C, so its messages can be matched). stdout -> HOOK_GIT_OUT. rc 0 ok; 1 when
#       git's discovery says there is no repository here (a clean answer: the anchored "fatal: not a
#       git repository (or any ..." line, nothing else); 2 on any other failure.
# The other entry points (hook_config_present, hook_resolve_run_dir, hook_onswitch_present, hook_cd_records, hook_cd_targets_judge,
# hook_payload_unadopted, hook_enter_payload_cwd, hook_cwd_in_consumer_root, hook_devloop_enabled) carry their own contracts.

HOOK_EVAL_STEP=""
HOOK_EVAL_ERR=""
HOOK_GIT_OUT=""
HOOK_RUN_DIR=""
HOOK_RUN_CMD=""
HOOK_RUN_PROVABLE=1
HOOK_ONSWITCH_DIR=""
HOOK_CONFIG_ROOT=""
HOOK_CONFIG_START=""
HOOK_PAYLOAD_CWD=""
_hook_nl='
'
_hook_soh=$'\001'
_hook_lib_dir="${BASH_SOURCE[0]%/*}"
[ "$_hook_lib_dir" != "${BASH_SOURCE[0]}" ] || _hook_lib_dir=.
if [ -f "$_hook_lib_dir/shell-words.sh" ]; then
    # shellcheck source=/dev/null
    . "$_hook_lib_dir/shell-words.sh"   # sw_cd_target: the cd/pushd resolver the judge enters targets with
fi

# _hook_cd_enter <base> <target> <L|B> -- one cd target entered by sw_cd_target (lib/shell-words.sh), which
# runs bash's own cd from <base> (CDPATH off: the judge tries CDPATH entries as bases itself). Sets l (the logical
# $PWD after `cd -L`, "" when that cd fails), p (its physical path) and, with B, k (the $PWD after `cd -P`). rc 1 with
# HOOK_CD_WHY when the destination cannot be told (a name holding a newline, or the resolver is missing).
_hook_cd_enter() {
    local b="$1" rc
    l=""; p=""; k=""
    case "$2" in /*) b=/ ;; esac
    case "$b" in /*) ;; *) b="$PWD/$b" ;; esac
    if ! command -v sw_cd_target >/dev/null 2>&1; then
        HOOK_CD_WHY="cds into $2, and lib/shell-words.sh (the cd resolver) is missing"; return 1
    fi
    sw_cd_target -w -c '' -m "$3" "$b" cd -- "g	$2" >/dev/null; rc=$?
    if [ "$rc" -eq 1 ]; then
        case "$SW_CD_WHY" in
            *newline*) HOOK_CD_WHY="cds into a directory whose name holds a newline" ;;
            *) HOOK_CD_WHY="cds into $2, whose destination cannot be told ($SW_CD_WHY)" ;;
        esac
        return 1
    fi
    l="$SW_CD_DIR"; p="$SW_CD_PHYS"; k="$SW_CD_PDIR"
    return 0
}

hook_git() {
    local step="$1" errf rc=0
    shift
    HOOK_GIT_OUT=""
    errf=$(mktemp "${TMPDIR:-/tmp}/hook-eval.XXXXXX" 2>/dev/null) \
        || errf=$(mktemp /tmp/hook-eval.XXXXXX 2>/dev/null) \
        || { HOOK_EVAL_STEP="$step"; HOOK_EVAL_ERR="could not create a temp file"; return 2; }
    HOOK_GIT_OUT=$(LC_ALL=C git "$@" 2>"$errf") || rc=$?
    if [ "$rc" -eq 0 ]; then
        rm -f "$errf"
        return 0
    fi
    # git's own discovery answer only, anchored: "fatal: not a git repository (or any of the parent
    # directories)" / "(or any parent up to mount point ...)". Not a dangling gitfile ("...: <path>")
    # and not a quoted path that happens to contain the words
    if grep -q '^fatal: not a git repository (or any ' "$errf" 2>/dev/null; then
        rm -f "$errf"
        return 1
    fi
    HOOK_EVAL_STEP="$step"
    HOOK_EVAL_ERR="git exited $rc: $(tail -4 "$errf" 2>/dev/null | tr '\n' ' ')"
    rm -f "$errf"
    return 2
}

# hook_config_present [dir] -- fork-light pre-check: rc 1 only when the repo <dir> (default: the hook
# process's cwd; a gate hook passes the directory its command runs in) positively has no
# .claude/maxine-agents.json, judged without git: none in <dir> or any ancestor, and
# -- for a linked worktree whose gitfile names <main>/.git/worktrees/<x> -- none at <main>. Any
# doubt (a set GIT_* discovery variable, an unreadable gitfile, a bare repo's worktree, an odd HEAD)
# answers "maybe" (rc 0) and the full git-backed check decides. So a repo that never adopted
# maxine-agents exits before any git call (a git that refuses it cannot block it; the gate hooks match
# their command first, then ask this about the directory it runs in), while no .git entry -- fake, empty, broken or
# dangling -- can make an enclosing adopted repo look unadopted. A <dir> it cannot enter or resolve
# answers "maybe" too: the caller's own cd and git-backed check decide, and block if they cannot.
hook_config_present() {
    local d dir="${1:-}"
    HOOK_CONFIG_ROOT=""
    HOOK_CONFIG_START=""
    # git's discovery can be redirected by the environment: then only git can say
    [ -z "${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_COMMON_DIR:-}${GIT_CEILING_DIRECTORIES:-}" ] || return 0
    # a `.` after pwd's own newline, so $( ) cannot strip a newline that ends the name
    if [ -n "$dir" ]; then
        d=$(CDPATH='' cd "$dir" 2>/dev/null && pwd -P && echo .) || return 0
    else
        d=$(pwd -P 2>/dev/null && echo .) || return 0
    fi
    d="${d%.}"; d="${d%"$_hook_nl"}"
    [ -n "$d" ] || return 0
    _hook_config_walk "$d"
}

# _hook_config_walk <physical-dir> -- hook_config_present's verdict for a directory already resolved to
# its physical path (no fork; the cd-target judge resolves each target once and walks it here).
_hook_config_walk() {
    local d="$1" start g h root="" found=""
    HOOK_CONFIG_ROOT=""
    HOOK_CONFIG_START=""
    [ -z "${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_COMMON_DIR:-}${GIT_CEILING_DIRECTORIES:-}" ] || return 0
    [ -n "$d" ] || return 0
    start="$d"
    HOOK_CONFIG_START="$start"
    # 1. a .claude/maxine-agents.json in the cwd or ANY ancestor: maybe ours -- git decides. No .git
    #    entry (fake, empty, broken, dangling) can hide an enclosing adopted repo this way (mirroring
    #    git's own .git validation is a moving target). The walk runs to the
    #    top and reports the OUTERMOST config's directory (HOOK_CONFIG_ROOT): a repository
    #    nested under an adopted root must not be read as the root's own tree.
    while :; do
        { [ -f "$d/.claude/maxine-agents.json" ] || [ -f "$d/.claude/dev-loop.json" ]; } && found="$d"
        [ "$d" = "/" ] && break
        d="${d%/*}"
        [ -n "$d" ] || d="/"
    done
    if [ -n "$found" ]; then
        HOOK_CONFIG_ROOT="$found"
        return 0
    fi
    # 2. none up the tree: only a linked worktree can still belong to an adopted main checkout that
    #    lives elsewhere. Check EVERY .git gitfile up the tree that names <main>/.git/worktrees/<x>
    #    (no .git entry stops the walk: a fake one must not hide the real worktree's gitfile above it)
    d="$start"
    while :; do
        root=""
        if [ -f "$d/.git" ]; then
            g=""
            IFS= read -r g < "$d/.git" 2>/dev/null || true
            case "$g" in
                "gitdir: "?*) g="${g#gitdir: }" ;;
                *) return 0 ;;   # unreadable or unknown gitfile: only git can say
            esac
            case "$g" in /*) ;; *) g="$d/$g" ;; esac
            case "$g" in
                */.git/worktrees/*) root="${g%%/.git/worktrees/*}" ;;
                */worktrees/*) return 0 ;;   # bare repo + worktrees: only git can say
                *) ;;                        # submodule / separate git dir: the walk above decided
            esac
            if [ -n "$root" ]; then
                h=""
                IFS= read -r h < "$g/HEAD" 2>/dev/null || return 0
                case "$h" in "ref: refs/"*) ;; *) [ "${#h}" -ge 40 ] || return 0 ;; esac
                if [ -f "$root/.claude/maxine-agents.json" ] || [ -f "$root/.claude/dev-loop.json" ]; then
                    HOOK_CONFIG_ROOT="$root"
                    return 0
                fi
            fi
        fi
        [ "$d" = "/" ] && break
        d="${d%/*}"
        [ -n "$d" ] || d="/"
    done
    return 1
}

# hook_resolve_run_dir <command> <payload_cwd> -- the directory <command> will run in, as far as it
# can be proven. The target of a LEADING `cd <dir> &&` chain when hook_leading_cd_target
# (lib/jurisdiction.sh, which the gate hooks source) proves one and it is an enterable directory; else
# <payload_cwd> (the harness's cwd for the tool call, where the command runs when nothing moves it);
# else "" -- the payload names none, so the hook process's own cwd stands. Sets HOOK_RUN_DIR, and
# HOOK_RUN_PROVABLE=0 when the command's shape is NOT provable (an allowlist: anything
# but plain simple commands after the leading chain -- a cd/pushd/popd/source/eval, a quoted or expanded
# command word, a keyword, a subshell, `git -C`, a `;`-joined cd): the command may then run anywhere,
# and the hook gates it by the payload cwd (check-pre-pr.sh blocks it).
hook_resolve_run_dir() {
    local cmd="$1" payload_cwd="${2:-}" t abs
    HOOK_RUN_DIR="$payload_cwd"
    HOOK_RUN_CMD="$cmd"
    HOOK_RUN_PROVABLE=1
    if command -v hook_leading_cd_target >/dev/null 2>&1; then
        # under an inherited CDPATH a relative link may be found through it, so
        # the leading target refuses one (_JUR_CDPATH_STRICT) and the chain is judged as unprovable
        if t=$(_JUR_CDPATH_STRICT=1; hook_leading_cd_target "$cmd" "$payload_cwd"); then
            # stored absolute and physical: it is entered, and a relative path would be resolved a
            # second time from inside itself. It is entered by bash's own cd and
            # no kernel `[ -d ]` first -- cd reads `a/link/../sub` textually, as a/sub, where the
            # kernel climbs out of the link's target -- and a `.` after pwd's newline, so $( )
            # cannot strip a newline that ends the name
            if [ -n "$t" ] && abs=$(CDPATH='' cd "$t" 2>/dev/null && pwd -P && echo .); then
                abs="${abs%.}"; abs="${abs%"$_hook_nl"}"
                [ -z "$abs" ] || HOOK_RUN_DIR="$abs"
            fi
        else
            HOOK_RUN_PROVABLE=0
        fi
    else
        HOOK_RUN_PROVABLE=0
    fi
    return 0
}

# hook_onswitch_present -- the on-switch of a gate hook, judged from the directory its command runs
# in (hook_resolve_run_dir first) and not from wherever the hook process was started.
# rc 1 only when that directory positively has no .claude/maxine-agents.json -- no git call. rc 2 when
# the switch cannot be judged (HOOK_EVAL_STEP/_ERR set; the hook blocks): the directory is a
# repository NESTED under an adopted root (its own config -- absent, or a planted enabled:false --
# must not decide for the root's tree), or an unprovable chain names an adopted repository. A git call
# is made only after a config was found. Other cases:
#   - the directory is positively gone: the hook process's own cwd decides;
#   - an unprovable chain (HOOK_RUN_PROVABLE=0) may run anywhere, so the hook process's cwd still
#     counts, and so does every literal cd/pushd/`git -C` target the command names.
# Sets HOOK_ONSWITCH_DIR: the directory to hook_enter_payload_cwd before hook_devloop_enabled
# ("" = the process cwd stands). rc 2 also when an adopted tree's path holds a newline, or a cd's destination cannot be told.
hook_onswitch_present() {
    HOOK_ONSWITCH_DIR="$HOOK_RUN_DIR"
    if [ -n "$HOOK_RUN_DIR" ] && _hook_dir_positively_absent "$HOOK_RUN_DIR"; then
        HOOK_ONSWITCH_DIR=""
        hook_config_present || return 1
        return 0
    fi
    if hook_config_present "$HOOK_RUN_DIR"; then
        # git and the config reads after this resolve the root through $( ), which strips a
        # newline that ends a name: a tree whose path holds one cannot be judged reliably
        case "$HOOK_CONFIG_START" in
            *"$_hook_nl"*)
                HOOK_EVAL_STEP="find the tree the command runs in"
                HOOK_EVAL_ERR="the command runs in a directory of an adopted repository whose path holds a newline, so its gate cannot be read reliably"
                return 2
                ;;
        esac
        _hook_not_nested || return 2
        return 0
    fi
    [ "$HOOK_RUN_PROVABLE" -eq 0 ] || return 1
    if [ -n "$HOOK_RUN_DIR" ] && hook_config_present; then
        # shellcheck disable=SC2034 # read by the hook that sources this file
        HOOK_ONSWITCH_DIR=""
        return 0
    fi
    _hook_chain_names_adopted && return 2
    return 1
}

# _hook_dir_positively_absent <dir> -- rc 0 when <dir> is not there: its parent can be entered and
# holds no such entry (not even a dangling symlink). A directory under a parent the hook cannot
# search is NOT positively absent.
_hook_dir_positively_absent() {
    local dir="$1" parent
    [ -d "$dir" ] && return 1
    while [ "${dir%/}" != "$dir" ] && [ -n "${dir%/}" ]; do dir="${dir%/}"; done   # trailing slashes
    case "$dir" in
        */*) parent="${dir%/*}"; [ -n "$parent" ] || parent="/" ;;
        *) parent="." ;;
    esac
    (cd "$parent" 2>/dev/null) && [ ! -e "$dir" ] && [ ! -L "$dir" ]
}

# _hook_not_nested -- after hook_config_present found a config: rc 1 (HOOK_EVAL_* set) when the
# directory it judged is a repository NESTED under that (outermost) config's root, i.e. its git
# common dir is not the root's. The nested repo's own .claude/maxine-agents.json is then not the
# gate's to read (a planted enabled:false would switch both gates off for a tree the outer root
# gates). A directory that is the root itself, is not below it, or is no repository
# (git's own "not a git repository") needs no check; a failing git blocks (rc 1).
_hook_not_nested() {
    local root="$HOOK_CONFIG_ROOT" here="$HOOK_CONFIG_START" cs cr r
    [ -n "$root" ] && [ -n "$here" ] || return 0
    case "$root" in
        /) [ "$here" != "/" ] || return 0 ;;
        *) case "$here" in "$root"/*) ;; *) return 0 ;; esac ;;
    esac
    command -v _jurisdiction_common_dir >/dev/null 2>&1 || return 0
    cs=$(_jurisdiction_common_dir "$here"); r=$?
    if [ "$r" -eq 2 ]; then HOOK_EVAL_STEP="judge the on-switch"; HOOK_EVAL_ERR="$cs"; return 1; fi
    [ "$r" -eq 0 ] || return 0
    cr=$(_jurisdiction_common_dir "$root"); r=$?
    if [ "$r" -eq 2 ]; then HOOK_EVAL_STEP="judge the on-switch"; HOOK_EVAL_ERR="$cr"; return 1; fi
    [ "$r" -eq 0 ] || return 0
    [ "$cs" = "$cr" ] && return 0
    HOOK_EVAL_STEP="judge the on-switch"
    HOOK_EVAL_ERR="$here is a nested repository under the adopted root $root; cannot tell which repo's gate applies"
    return 1
}

# _hook_chain_names_adopted -- for an unprovable chain (the command moves directories somewhere other
# than a leading cd chain): rc 0 (HOOK_EVAL_* set) when hook_cd_targets_judge says one of its
# cd/pushd or `git -C` targets (hook_cd_records) may reach an adopted repository, or cannot be told
# where it goes. Such a command could run its gated word in that tree, so the hook cannot call it
# "not ours". Targets are read only from real cd/pushd/`git -C` words, never from quoted arguments
# or prose. A literal target that reaches nothing or only unadopted directories
# lets the command through, and so does one spelled with a $VAR the command does not assign or a
# $( )/backtick substitution (a residual: which directory such a word names is not read; the
# substitution is out of scope). A target spelled with a backslash, a glob or a brace, an unpaired
# quote, a $VAR the command assigns, a cd option with no directory, `cd -` or a ~user/~+/~- form
# blocks, after the merge or create matched -- in a repo that never adopted maxine-agents too. More than
# 64 distinct targets block: they cannot all be checked in time.
_hook_chain_names_adopted() {
    local base="$HOOK_RUN_DIR" fix
    [ -n "$base" ] || base="$PWD"
    hook_cd_records "$HOOK_RUN_CMD" bash || return 1
    [ -n "$HOOK_CD_REC" ] || return 1
    hook_cd_targets_judge "$HOOK_CD_REC" "$base" && return 1
    # a chain that already starts with cd: the advice is to spell that cd plainly, not to add one
    case "${HOOK_RUN_CMD#"${HOOK_RUN_CMD%%[![:space:]]*}"}" in
        cd[[:space:]]*|pushd[[:space:]]*) fix="spell its directory literally, as a plain leading 'cd <dir> &&' (no option, variable or expansion)" ;;
        *) fix="put 'cd <dir> &&' first" ;;
    esac
    HOOK_EVAL_STEP="find the tree the command runs in"
    HOOK_EVAL_ERR="the command is not a provable leading 'cd <dir> &&' chain, and it $HOOK_CD_WHY; $fix"
    return 0
}

# hook_cd_records <command> <bash|perl> -- the records hook_cd_targets_judge reads, in
# HOOK_CD_REC (lib/cd-words.awk prints T<TAB>dir, B<TAB>clause, C<TAB>CDPATH value; this file adds
# U<TAB>dir, a literal-union target, and Z<TAB>clause when the raw scan's awk itself failed). The command
# is read by its words (lib/shell-words.awk, then cd-words.awk mode=tok) when it is at most 64 KB (the
# lexer slows on longer words); when the lexer refuses it, or a command word runs a string as code
# (eval, a shell, ssh, sudo, env, xargs ...), or it is longer, the raw text is scanned instead (mode=raw,
# over-inclusive: quoted text too, and every $VAR but $HOME/$PWD fails closed) -- by bash regexes (the
# parse under the scan limit) or by lib/merge-cmd.sh's linear perl passes (the guard's over-cap path).
# rc 2 (HOOK_CD_WHY set) when the perl passes cannot read the targets in time.
HOOK_CD_REC=""
hook_cd_records() {
    local rc=0
    _hook_cd_reader "$1" "${2:-bash}" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    _hook_cd_literal_union "$1" "${2:-bash}"
}

# _hook_cd_literal_union <command> <bash|perl> -- the invariant: a literal target
# devloop_cmd_literal_targets would find is always judged. Whatever the reader above made of the command (words,
# raw scan, any size), every cd/pushd/`-C` target devloop_cmd_literal_targets' pattern finds (exactly: the whitespace-
# delimited word right after the command word, no option skipping), with one pair of
# edge quotes stripped and $HOME and ~/ expanded, that is a literal path (no `$`, backtick, glob, brace,
# `(`, redirection, backslash or inner quote; not an option, `-` or a ~user form) is added to
# HOOK_CD_REC as a U record, once. hook_cd_targets_judge judges U records apart from the reader's
# (_hook_cd_judge_union): its targets are found by devloop_cmd_literal_targets' pattern and judged as the literal scan judges them (from the payload cwd only on the short path; from the payload cwd and each directory an earlier one reached over the cap), never from a directory the reader's real cd reached, so it blocks only where the literal scan blocks, with four exceptions, each toward blocking: the literal scan's kernel `[ -d ]` precheck is not applied (a textual `a/link/../sub`, the card's shape 1), a name holding a newline blocks (shape 4), over the cap it blocks past 4096 lookups where the literal scan would run on to 64 x 256, and over the cap a directory that is there but cannot be entered blocks, as the literal scan already does on the short path, where its over-cap pass skips it.
# rc 2 (HOOK_CD_WHY set) when the perl pass cannot read the targets in time.
_hook_cd_literal_union() {
    local cmd="$1" src="$2" out rest m tok re_lc re_lg add=""
    if [ "$src" = perl ]; then
        out=$(devloop_cmd_literal_targets "$cmd") \
            || { HOOK_CD_WHY="has cd targets that cannot be read in time (more than 64, or perl is unavailable)"; return 2; }
        while IFS= read -r tok; do _hook_lit_add "$tok"; done <<_HOOK_LW
$out
_HOOK_LW
    else
        # devloop_cmd_literal_targets' patterns, exactly: no option or redirection skipping
        re_lc='(^|[^[:alnum:]_])(cd|pushd)[[:space:]]+([^[:space:];&|]+)'
        re_lg='(^|[[:space:]])-C[[:space:]]+([^[:space:];&|]+)'
        rest="$cmd"
        while [[ "$rest" =~ $re_lc ]]; do
            m="${BASH_REMATCH[0]}"; tok="${BASH_REMATCH[3]}"
            rest="${rest#*"$m"}"
            _hook_lit_add "$tok"
        done
        if [[ "$cmd" == *git* ]]; then
            rest="$cmd"
            while [[ "$rest" =~ $re_lg ]]; do
                m="${BASH_REMATCH[0]}"; tok="${BASH_REMATCH[2]}"
                rest="${rest#*"$m"}"
                _hook_lit_add "$tok"
            done
        fi
    fi
    [ -n "$add" ] || return 0
    if [ -n "$HOOK_CD_REC" ]; then HOOK_CD_REC="$HOOK_CD_REC$_hook_nl$add"; else HOOK_CD_REC="$add"; fi
    HOOK_CD_REC="${HOOK_CD_REC%"$_hook_nl"}"
    return 0
}

# _hook_lit_add <word> -- the literal-scan reading of one literal-scan word: append a T record to
# `add` (once, and not when HOOK_CD_REC already has it) when it is a literal path
_hook_lit_add() {
    local t="$1"
    [ -n "$t" ] || return 0
    t="${t%\"}"; t="${t#\"}"; t="${t%\'}"; t="${t#\'}"
    # shellcheck disable=SC2088 # the patterns match a literal leading ~
    case "$t" in
        '$HOME'|'$HOME/'*) [ -n "${HOME:-}" ] || return 0; t="$HOME${t#\$HOME}" ;;
        '${HOME}'|'${HOME}/'*) [ -n "${HOME:-}" ] || return 0; t="$HOME${t#\$\{HOME\}}" ;;
        "~") [ -n "${HOME:-}" ] || return 0; t="$HOME" ;;
        "~/"*) [ -n "${HOME:-}" ] || return 0; t="$HOME/${t#\~/}" ;;
    esac
    case "$t" in
        ''|-*|"~"*) return 0 ;;
        *[\$\`\*\?\[\{\(\<\>\\\"\']*) return 0 ;;   # not a literal path: the literal scan skips it too
        *"$_hook_nl"*|*"	"*) return 0 ;;
    esac
    case "$_hook_nl$add" in *"${_hook_nl}U	$t$_hook_nl"*) return 0 ;; esac
    add="${add}U	$t$_hook_nl"
}

# _hook_cd_reader <command> <bash|perl> -- the reader behind hook_cd_records (see there)
_hook_cd_reader() {
    local cmd="$1" src="${2:-bash}" out rest m tok lines="" re_cd re_gc re_cp awkf lexf names box=""
    HOOK_CD_REC=""; HOOK_CD_WHY=""
    awkf="${_jur_lib_dir:-$_hook_lib_dir}/cd-words.awk"
    lexf="${_jur_lib_dir:-$_hook_lib_dir}/shell-words.awk"
    # the words reader runs under the shared time box when the hook has it (lib/bounded.sh);
    # a reader stopped by it leaves no `o end` record, and cd-words.awk then asks for the raw scan
    command -v devloop_bounded >/dev/null 2>&1 && box="devloop_bounded 20"
    if [ "${#cmd}" -le 65536 ] && [ -f "$lexf" ] && [ -f "$awkf" ]; then
        out=$(printf '%s' "$cmd" | $box awk -v marks=1 -f "$lexf" 2>/dev/null | $box awk -v mode=tok -f "$awkf" 2>/dev/null) || out=F
        if [ "$out" != F ]; then HOOK_CD_REC="$out"; return 0; fi
    fi
    if [ "$src" = perl ]; then
        out=$(devloop_cmd_dir_targets "$cmd") \
            || { HOOK_CD_WHY="has cd targets that cannot be read in time (more than 64, or perl is unavailable)"; return 2; }
        while IFS= read -r tok; do [ -z "$tok" ] || _hook_raw_line W "$tok"; done <<_HOOK_W
$out
_HOOK_W
        out=$(devloop_cmd_cdpath_values "$cmd") \
            || { HOOK_CD_WHY="has CDPATH assignments that cannot be read in time (more than 64, or perl is unavailable)"; return 2; }
        while IFS= read -r tok; do [ -z "$tok" ] || _hook_raw_line P "$tok"; done <<_HOOK_P
$out
_HOOK_P
    else
        # the raw scan: a cd/pushd word, its option and redirection words skipped (`cd -P 2>&1 /x`,
        # `cd 2> /dev/null /x`), then its directory; `-C <dir>` when the command mentions git
        # a target is read whole through its quotes (`cd "$W/my dir"`); only a quote it
        # opens and does not close stops there, and is read to the next blank (cd-words.awk then blocks)
        q="'"
        # shellcheck disable=SC1087 # $q is a quote character and the [ opens a bracket expression: no array here
        re_tg="((\"[^\"]*\"|$q[^$q]*$q|[^[:space:];&|\"$q])+|[\"$q][^[:space:];&|]*)"
        # option and redirection words are skipped on one line only (blanks, no newline),
        # so `cd -P` ending a line cannot take the next line's `cd` as its directory
        re_cd='(^|[^[:alnum:]_])(cd|pushd)((([[:blank:]]+(-[^[:space:];&|<>]*|[0-9]*&?[<>][<>&|]*([^[:space:];&|<>]+|[[:blank:]]+[^[:space:];&|<>]+)))+[[:blank:]]+)|[[:space:]]+)'"$re_tg"
        re_gc='(^|[[:space:]])-C[[:space:]]+'"$re_tg"
        # CDPATH as a whole word: an assignment (its value), `unset CDPATH` (no entry), any other mention (?)
        re_cp='(^|[^[:alnum:]_])(unset[[:space:]]+(-v[[:space:]]+)?)?CDPATH(\+?=('"$re_tg"'|)|[^[:alnum:]_=+]|$)'
        rest="$cmd"
        while [[ "$rest" =~ $re_cd ]]; do
            m="${BASH_REMATCH[0]}"; tok="${BASH_REMATCH[8]}"
            rest="${rest#*"$m"}"
            _hook_raw_line W "$tok"
        done
        if [[ "$cmd" == *git* ]]; then
            rest="$cmd"
            while [[ "$rest" =~ $re_gc ]]; do
                m="${BASH_REMATCH[0]}"; tok="${BASH_REMATCH[2]}"
                rest="${rest#*"$m"}"
                _hook_raw_line W "$tok"
            done
        fi
        if [[ "$cmd" == *CDPATH* ]]; then
            rest="$cmd"
            while [[ "$rest" =~ $re_cp ]]; do
                m="${BASH_REMATCH[0]}"
                rest="${rest#*"$m"}"
                if [ -z "${BASH_REMATCH[2]}" ]; then
                    case "${BASH_REMATCH[4]}" in
                        =*|+=*) _hook_raw_line P "${BASH_REMATCH[5]}" ;;
                        *) lines="${lines}P	?$_hook_nl" ;;   # read CDPATH, ${CDPATH}, printf -v CDPATH ...
                    esac
                fi
                # a `CDPATH` word ended by a boundary character consumed it: step back over it
                case "${BASH_REMATCH[4]}" in =*|+=*|'') ;; *) rest="${BASH_REMATCH[4]}$rest" ;; esac
            done
        fi
    fi
    [ -n "$lines" ] || return 0
    [ -f "$awkf" ] || { HOOK_CD_REC="B	has cd targets, and lib/cd-words.awk is missing"; return 0; }
    # the raw scan cannot tell real words from prose: the names the raw text visibly assigns, read
    # over-inclusively by perl; without perl every $VAR in a target fails closed (@noperl)
    names=$(hook_cmd_assigned_names "$cmd") || names="@noperl"
    HOOK_CD_REC=$(printf '%s' "$lines" | awk -v mode=raw -v names="$names" -f "$awkf" 2>/dev/null) \
        || HOOK_CD_REC="Z	has cd targets that could not be read"
    return 0
}

# hook_cmd_assigned_names <command> -- the names <command>'s raw text visibly
# assigns, space-separated, for lib/cd-words.awk: NAME= / NAME+= / NAME[..]=, ${NAME:=...} / ${NAME=...},
# every identifier after read, for, select, export, declare, local, typeset, readonly, the array readers (mapfil[e], readarra[y])
# or getopts (to the end of its segment), and printf -v NAME; plus `@pos` when it may set the positional
# parameters (set, shift, a function). Over-inclusive by design (prose counts too): a $NAME it lists in
# a cd target blocks, and one it does not list is skipped. One linear perl pass; rc 1 when perl is absent
# or fails (the caller then fails closed on every $VAR). Used by the raw scan only: the words reader
# tracks assignments on the command's real words, so prose there assigns nothing.
hook_cmd_assigned_names() {
    command -v perl >/dev/null 2>&1 || return 1
    printf '%s' "$1" | perl -e 'undef $/; my $c = <STDIN>; my %n;
while ($c =~ /(?<![A-Za-z0-9_])([A-Za-z_]\w*)(?:\[[^\]\n]{0,64}\])?\+?=/g) { $n{$1} = 1 }
while ($c =~ /\$\{([A-Za-z_]\w*):?=/g) { $n{$1} = 1 }
while ($c =~ /(?<![A-Za-z0-9_])(?:read|for|select|export|declare|local|typeset|readonly|mapfil[e]|readarra[y]|getopts)(?![A-Za-z0-9_])([^;&|\n]*)/g) {
    my $t = $1; while ($t =~ /(?<![A-Za-z0-9_\$-])([A-Za-z_]\w*)/g) { $n{$1} = 1 } }
while ($c =~ /(?<![A-Za-z0-9_])-v[\x20\x09]+([A-Za-z_]\w*)/g) { $n{$1} = 1 }
$n{"\@pos"} = 1 if $c =~ /(?<![A-Za-z0-9_])(?:set|shift|function)(?![A-Za-z0-9_])/ || $c =~ /\(\s*\)/;
print join(" ", sort keys %n)' 2>/dev/null
}

# _hook_raw_line <W|P> <word> -- append one raw-scan record to hook_cd_records' `lines`; a word that
# holds a newline or a tab (a quoted name read whole, or the perl passes' @@NL@@
# for one) cannot be one record: an N record, which cd-words.awk blocks on
_hook_raw_line() {
    case "$2" in
        *"$_hook_nl"*|*"	"*|*@@NL@@*|*[\;\&\|]*) lines="${lines}N	$_hook_nl" ;;
        *) lines="${lines}$1	$2$_hook_nl" ;;
    esac
}

# _hook_cd_judge_union <targets> <base> <multi> -- the U targets of
# _hook_cd_literal_union, judged as the literal scan judges its targets on this path, and never
# added to the reader's bases. Short path (<multi> empty): each from <base> (the payload cwd) only, an
# absolute one as is. Over the cap (<multi> 1): from <base> and from every distinct directory an earlier
# U target reached, by its logical and its physical path (the literal scan's over-cap pass), at most 256 of them.
# Each is entered by bash's own cd and judged by the physical path of that logical cd -- as the literal scan's
# hook_config_present is -- without its kernel `[ -d ]` precheck (the card's textual `..`); a name
# holding a newline blocks, and past 4096 lookups it blocks instead of running on (the literal scan allows up to
# 64 x 256). A directory that is there (`[ -d ]`) but that the logical cd cannot enter blocks, as the literal scan's
# "maybe" does. rc 1 with HOOK_CD_WHY when one reaches an adopted repository.
_hook_cd_judge_union() {
    local tgs="$1" ubases="$2$_hook_nl" multi="$3" t d b0 l p k v unew nu=1 nl=0
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        unew=""
        while IFS= read -r d; do
            [ -n "$d" ] || continue
            b0="$d"
            case "$t" in /*) d="$t" ;; *) d="$d/$t" ;; esac
            nl=$((nl + 1))
            if [ "$nl" -gt 4096 ]; then HOOK_CD_WHY="needs more than 4096 directory lookups to place its literal cd targets"; return 1; fi
            # entered by sw_cd_target (_hook_cd_enter): l the logical $PWD, p its physical path
            _hook_cd_enter "$b0" "$t" L || return 1
            # a directory that is there but cannot be entered (the literal scan's hook_config_present
            # answers "maybe" for it): which tree it holds cannot be told
            if [ -z "$p" ] && [ -d "$d" ]; then
                HOOK_CD_WHY="cds into $d, a directory it cannot enter, so which tree it runs in cannot be told"
                return 1
            fi
            if [ -n "$p" ]; then
                case "$p$l" in *"$_hook_nl"*) HOOK_CD_WHY="cds into a directory whose name holds a newline"; return 1 ;; esac
                if _hook_config_walk "$p"; then
                    HOOK_CD_WHY="cds into $p, a directory of an adopted repository, so which tree it runs in cannot be told"
                    return 1
                fi
                if [ -n "$multi" ]; then
                    for v in "$l" "$p"; do
                        case "$_hook_nl$ubases$unew" in *"$_hook_nl$v$_hook_nl"*) continue ;; esac
                        unew="$unew$v$_hook_nl"; nu=$((nu + 1))
                        if [ "$nu" -gt 256 ]; then HOOK_CD_WHY="reaches more than 256 directories by cd"; return 1; fi
                    done
                fi
            fi
            case "$t" in /*) break ;; esac
            [ -n "$multi" ] || break
        done <<_HOOK_UB
$ubases
_HOOK_UB
        ubases="$ubases$unew"
    done <<_HOOK_UT
$tgs
_HOOK_UT
    return 0
}

# _hook_cd_base_add <dir> -- add <dir> to the judge's bases (bases/new), once, counted in nb; rc 1 past 256
_hook_cd_base_add() {
    case "$_hook_nl$bases$new" in *"$_hook_nl$1$_hook_nl"*) return 0 ;; esac
    new="$new$1$_hook_nl"; nb=$((nb + 1))
    [ "$nb" -le 256 ] && return 0
    HOOK_CD_WHY="reaches more than 256 directories by cd and CDPATH"
    return 1
}

# hook_cd_targets_judge <records> <base> -- can any target in <records> (hook_cd_records:
# T<TAB>dir, B<TAB>clause, C<TAB>CDPATH value, U<TAB>dir from the literal union, Z<TAB>clause from a
# failed reader, which blocks once the U targets are judged) take the command into an adopted repository? Both the
# parse under the scan limit (_hook_chain_names_adopted) and guard-risk-tier.sh's over-cap path ask
# this. A B record (a target whose destination cannot be told) blocks at once; more than 64 targets
# block. Each T target is tried from <base> and from every distinct directory an earlier target
# reached (`cd /x; cd sub`), and a relative one also from every absolute CDPATH entry -- those the
# command assigns and the hook's own inherited $CDPATH. Bases and CDPATH entries together are at most
# 256, and at most 1024 directories are entered in all, so a verdict always arrives in seconds. A
# target is entered by bash's own cd, in one subshell, both logically (as cd and cd -L do:
# `a/link/../sub` is a/sub, and a later `..` climbs back through a link) and physically (cd -P, git
# -C), and judged by the physical paths. A literal target that reaches nothing is ignored. A relative
# target under a CDPATH that is not a literal list of absolute entries blocks.
# rc 0: none reaches an adopted repository. rc 1: HOOK_CD_WHY says why not, as a clause ("cds into
# <dir>, a directory of an adopted repository, ...").
HOOK_CD_WHY=""
hook_cd_targets_judge() {
    local recs="$1" bases="$2$_hook_nl" multi="${3:-}" t v e r l p k d b0 new="" nb=1 nf=0 nt=0 cpbad="" rel oifs tgs="" cps="" utgs="" late=""
    local -a parts=()
    HOOK_CD_WHY=""
    while IFS= read -r v; do
        case "$v" in
            B"	"*) HOOK_CD_WHY="${v#B	}"; return 1 ;;
            # Z -- the reader itself failed (macOS awk stops on non-ASCII text in a UTF-8 locale). It
            # blocks whatever the U targets say; they are judged first only so the reason can name an adopted tree
            Z"	"*) late="${v#Z	}" ;;
            T"	"*) tgs="$tgs${v#T	}$_hook_nl"; nt=$((nt + 1)) ;;
            U"	"*) utgs="$utgs${v#U	}$_hook_nl" ;;
            C"	"*) cps="$cps${v#C	}$_hook_nl" ;;
        esac
    done <<_HOOK_RECS
$recs
_HOOK_RECS
    if [ "$nt" -gt 64 ]; then HOOK_CD_WHY="names more than 64 directories, so which tree it runs in cannot be told"; return 1; fi
    # the literal union's targets, judged as the literal scan judges them, apart from the reader's
    if [ -n "$utgs" ]; then _hook_cd_judge_union "$utgs" "$2" "$multi" || return 1; fi
    if [ -n "$late" ]; then HOOK_CD_WHY="$late"; return 1; fi
    [ "$nt" -gt 0 ] || return 0
    # the hook's own CDPATH is literal text, not shell syntax: one more value
    [ -z "${CDPATH:-}" ] || cps="$CDPATH$_hook_nl$cps"
    # the CDPATH entries a relative target may be found under
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        if [ "$v" = "?" ]; then cpbad="CDPATH, which it does not set to a literal list"; continue; fi
        # split on `:` in one pass, with no glob expansion
        oifs="$IFS"; IFS=:
        # shellcheck disable=SC2206 # split on : on purpose, with globbing off
        case "$-" in *f*) parts=($v) ;; *) set -f; parts=($v); set +f ;; esac
        IFS="$oifs"
        for e in ${parts[@]+"${parts[@]}"}; do
            # shellcheck disable=SC2088 # the patterns match a literal leading ~
            case "$e" in
                ''|.) ;;
                "~") if [ -n "${HOME:-}" ]; then _hook_cd_base_add "$HOME" || return 1; else cpbad="CDPATH=$v"; fi ;;
                "~/"*) if [ -n "${HOME:-}" ]; then _hook_cd_base_add "$HOME/${e#\~/}" || return 1; else cpbad="CDPATH=$v"; fi ;;
                /*) _hook_cd_base_add "$e" || return 1 ;;
                *) cpbad="CDPATH=$v, whose entry $e is not an absolute directory" ;;
            esac
        done
    done <<_HOOK_CPS
$cps
_HOOK_CPS
    bases="$bases$new"; new=""
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        case "$t" in
            -*|"~"*) HOOK_CD_WHY="cds with '$t', whose destination cannot be told (an option with no directory after it, cd -, or a ~user, ~+ or ~- form)"; return 1 ;;
        esac
        rel=""
        case "$t" in /*) ;; *) rel=1 ;; esac
        if [ -n "$rel" ] && [ -n "$cpbad" ]; then
            HOOK_CD_WHY="cds into '$t' through $cpbad, so where it goes cannot be told"; return 1
        fi
        while IFS= read -r d; do
            [ -n "$d" ] || continue
            b0="$d"
            if [ -n "$rel" ]; then d="$d/$t"; else d="$t"; fi
            nf=$((nf + 1))
            if [ "$nf" -gt 1024 ]; then HOOK_CD_WHY="needs more than 1024 directory lookups to place its cd targets"; return 1; fi
            # one fork (sw_cd_target, through _hook_cd_enter): the logical path, its physical path, and
            # the path entered physically
            _hook_cd_enter "$b0" "$t" B || return 1
            # the logical cd failed on a directory that is there (no search permission):
            # which tree it holds cannot be told. The kernel test is only this failure-side signal, so a
            # textual `a/link/../sub` is still read as cd reads it
            if [ -z "$l" ] && [ -d "$d" ]; then
                HOOK_CD_WHY="cds into $d, a directory it cannot enter, so which tree it runs in cannot be told"
                return 1
            fi
            # judged by the physical paths (git's own view); the logical one is only a base for later targets
            for v in "p$p" "k$k" "l$l"; do
                e="${v#?}"
                [ -n "$e" ] || continue
                case "$e" in
                    *"$_hook_nl"*|*"$_hook_soh"*) HOOK_CD_WHY="cds into a directory whose name holds a newline"; return 1 ;;
                esac
                case "$v" in
                    l*) ;;
                    *)
                        if _hook_config_walk "$e"; then
                            HOOK_CD_WHY="cds into $e, a directory of an adopted repository, so which tree it runs in cannot be told"
                            return 1
                        fi
                        ;;
                esac
                _hook_cd_base_add "$e" || return 1
            done
            [ -n "$rel" ] || break   # an absolute target reaches the same place from every base
        done <<_HOOK_BASES
$bases
_HOOK_BASES
        bases="$bases$new"; new=""
    done <<_HOOK_TGS
$tgs
_HOOK_TGS
    return 0
}

# hook_payload_unadopted <payload> <payload_cwd> -- for a gate hook's paths where it could not read
# the payload normally (so <payload_cwd> may be empty because the reader failed, not because the
# payload names none): rc 0 when the directory the payload names positively has no
# .claude/maxine-agents.json. The cwd is taken from <payload_cwd>, else sniffed from the raw text; a
# "cwd" key that cannot be read cleanly (an escaped path) answers rc 1 -- only git can say, so the
# caller blocks; a payload naming none is judged from the hook process's cwd. Sets HOOK_PAYLOAD_CWD, the
# directory it judged ("" = the process cwd), for a caller that must then enter it.
hook_payload_unadopted() {
    local p="$1" c="${2:-}" re='"cwd"[[:space:]]*:[[:space:]]*"([^"\\]*)"'
    HOOK_PAYLOAD_CWD=""
    if [ -z "$c" ]; then
        if [[ "$p" =~ $re ]]; then
            c="${BASH_REMATCH[1]}"
        elif [[ "$p" == *'"cwd"'* ]]; then
            return 1
        fi
    fi
    # shellcheck disable=SC2034 # read by the hook that sources this file
    HOOK_PAYLOAD_CWD="$c"
    hook_config_present "$c" && return 1
    return 0
}

# hook_enter_payload_cwd <dir> -- cd into the payload's cwd. rc 0 entered (or <dir> empty: the
# hook's own cwd stands); 1 when <dir> is positively absent (its parent can be entered and holds no
# such entry: the hook's own cwd stands); 2 when it exists or may exist but cannot be
# entered -- `[ -d ]` is false for a directory under a parent the hook cannot search, so that test
# alone would have judged the command against the wrong tree.
hook_enter_payload_cwd() {
    local dir="$1"
    [ -n "$dir" ] || return 0
    if [ -d "$dir" ]; then
        cd "$dir" 2>/dev/null && return 0
        HOOK_EVAL_STEP="enter the payload cwd"; HOOK_EVAL_ERR="cd $dir failed"
        return 2
    fi
    if _hook_dir_positively_absent "$dir"; then
        return 1
    fi
    HOOK_EVAL_STEP="enter the payload cwd"
    HOOK_EVAL_ERR="$dir cannot be reached (not a directory, or a parent cannot be searched)"
    return 2
}

# hook_cwd_in_consumer_root -- rc 0 when the current directory is the consumer repo root (the one
# holding .claude/maxine-agents.json) or under it. A gate hook that is told "not a git repository" for
# such a directory has a contradiction, not a clean answer, and must not exit 0 on it.
hook_cwd_in_consumer_root() {
    local root here
    root=$(_devloop_repo_root 2>/dev/null) || return 1
    root=$(cd "$root" 2>/dev/null && pwd -P) || return 1
    here=$(pwd -P 2>/dev/null) || return 0   # cannot even say where we are: not a clean answer
    case "$here" in
        "$root"|"$root"/*) return 0 ;;
    esac
    return 1
}

# hook_devloop_enabled: devloop_enabled (lib/config.sh, sourced first), with the repo root resolved through hook_git,
# so a failing git is not read as "not configured". rc 0 enabled; 1 cleanly not enabled (no maxine-agents.json, or
# enabled:false); 2 could not evaluate.
hook_devloop_enabled() {
    local r root
    if [ -z "${_MAXINE_AGENTS_ROOT_CACHE:-}" ]; then
        hook_git "resolve the repo root" rev-parse --git-common-dir
        r=$?
        case "$r" in
            0)
                root=$(cd "$HOOK_GIT_OUT/.." 2>/dev/null && pwd) || root=""
                # shellcheck disable=SC2034 # HOOK_EVAL_STEP and HOOK_EVAL_ERR are read by the hook that sources this file
                if [ -z "$root" ]; then
                    HOOK_EVAL_STEP="resolve the repo root"
                    HOOK_EVAL_ERR="cannot enter $HOOK_GIT_OUT/.."
                    return 2
                fi
                _MAXINE_AGENTS_ROOT_CACHE="$root"
                export _MAXINE_AGENTS_ROOT_CACHE
                ;;
            1) ;;   # not a repository: config.sh's own fallback (show-toplevel, then pwd) decides
            *) return 2 ;;
        esac
    fi
    devloop_enabled
}
