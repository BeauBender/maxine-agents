#!/bin/bash
# lib/shell-words.sh -- the shared shell-word reader: a bash 3.2 wrapper around lib/shell-words.awk. Source it; it
# defines functions only and reads no config. bash-3.2-safe: no associative arrays, mapfile, process substitution or ${var^^}.
# shell_words <command>   the extended token stream of <command> (awk -v sw=1), one record per line, and rc 0; rc 1 when the
#                         reader refuses (its last record is `e<TAB><reason>`) or the reader file is missing (then
#                         `e<TAB>reader missing` is printed), or awk is missing or fails, or the stream does not end `o<TAB>end` (`e<TAB>reader failed`). The record format is documented above shell_words.
# shell_words_jur <command> [marks]   the jur-lex stream, byte for byte what lib/jur-lex.awk printed (the format documented above
#                         _jur_lex in lib/jurisdiction.sh; `marks` = -v marks=1); rc as shell_words.
# sw_commands <command>   one group of records per simple command (tables in lib/shell-words-tables.sh); rc 0, or rc 1 with the
#                         reader's `e<TAB><reason>` record when it refuses. Records are documented above sw_commands.
# sw_cd_target ... the cd/pushd resolver, documented above its definition.
# Test-only oracle: tests/check-shell-words.sh compares the command and separator structure with
# bash's own parse (declare -f), over the repository's corpus file only -- never on live input.

if [ -n "${__MAXINE_AGENTS_SHELL_WORDS_SH_SOURCED:-}" ] && type sw_cd_target >/dev/null 2>&1; then return 0 2>/dev/null || true; fi
__MAXINE_AGENTS_SHELL_WORDS_SH_SOURCED=1

_sw_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)

# _sw_run <awk args...> -- feeds $_sw_cmd to the reader; rc 0 only when awk exits 0 and the stream
# ends with `o<TAB>end`; rc 1 on a refusal record, a missing reader, or awk missing or failing
_sw_run() {
    local out rc
    [ -f "$_sw_lib_dir/shell-words.awk" ] || { printf 'e\treader missing\n'; return 1; }
    out=$(printf '%s' "$_sw_cmd" | awk "$@" -f "$_sw_lib_dir/shell-words.awk" 2>/dev/null; printf 'x%s' "$?")
    rc="${out##*x}"; out="${out%x*}"
    case "$out" in
        "e	"*|*"
e	"*) printf '%s' "$out"; return 1 ;;
    esac
    case "$rc:$out" in
        "0:o	end
"|"0:"*"
o	end
") printf '%s' "$out"; return 0 ;;
    esac
    printf 'e\treader failed\n'
    return 1
}

# The extended stream extends the jur-lex format (<raw> and <value> escape backslash, tab and newline as \\, \t, \n):
#   w<TAB>L<TAB><text> a literal word as written; w<TAB>S<TAB><value> one '...' or "..." span of plain text; w<TAB>A<TAB><raw>[<TAB><value>] a
#   NAME=value / NAME+=value word; w<TAB>X<TAB><raw>[<TAB><value>] any other word. r<TAB><raw><TAB><op><TAB><fd>[<TAB><value>] a redirection right where
#   its target ends: <op> one of < > >> >| <> >& <& <<< &> &>> << <<- (a heredoc opener, <raw> its delimiter); <fd> the number or {name} written before
#   the operator, else 0 for an input operator, 1 for an output one, 1+2 for &>, &>> and >& to a static target that is no number and not -. h<TAB><q|u><TAB><raw> a heredoc body after
#   the newline ending its opener's line. o<TAB><op> is && || ; | |& & nl, or end (always last). e<TAB><reason> the reader refuses; nothing follows.
# <value> is present when the word holds no expansion: the text after quote removal, with backslash escapes and $'...' decoded; a $"...", glob, brace, tilde,
# `$NAME`, `$( )`, backtick or a locale-dependent $'...' escape leaves it out. Backslash-newline is joined wherever bash joins it (not inside '...' or $'...');
# a trailing backslash refuses. The reader refuses where it could disagree with bash about where a construct ends (rules above _jur_lex) and on `>2>f`.
shell_words() {
    local _sw_cmd="$1"
    _sw_run -v sw=1
}

shell_words_jur() {
    local _sw_cmd="$1"
    if [ -n "${2:-}" ]; then _sw_run -v marks=1; else _sw_run; fi
}

. "$_sw_lib_dir/shell-words-tables.sh"

# _sw_out <line> -- one output line, kept in _swo so a heredoc body that arrives after its command can fill in its record
_sw_out() { _swo[${#_swo[@]}]="$1"; }

# _sw_cmd_flush -- ends the simple command gathered in _swc_*: appends its records to _swo
_sw_cmd_flush() {
    local i n k idx kind v flag="" base hd j rec
    # every heredoc of this command is queued, in order, for the h record that carries its body
    base=${#_swq[@]}
    # shellcheck disable=SC2034 # the loop counts the queued heredocs; hd itself is unused
    for hd in $_swc_hd; do _swq[${#_swq[@]}]=-1; done
    # a group or compound that ends here is fed (a pipe into it, or a redirect of fd 0 on its closer): every shell
    # inside it that reads stdin may be reading that feed, and is marked unknown
    if [ "$_swc_gstart" -ge 0 ] && { [ "$_swc_gfed" -eq 1 ] || [ "$_swc_sk" != none ]; }; then
        for j in ${_swp[@]+"${_swp[@]}"}; do
            [ "$j" -ge "$_swc_gstart" ] && [ -z "${_swo[$j]}" ] && _swo[$j]="m	stdin	0	"
        done
    fi
    if [ -z "$_swc_cw" ] && [ -z "$_swc_why" ]; then
        # nothing ran: assignments, keywords, or a wrapper with no command word
        [ -n "$_swc_wl" ] || { _sw_cmd_reset; return 0; }
        _swc_why="wrapper without a command word"
    fi
    if [ -z "$_swc_why" ]; then
        # a runner by its arguments (find -exec): the command it runs is not read
        v=$(sw_runner_by_args "$_swc_cw" ${_swc_av[@]+"${_swc_av[@]}"}) && _swc_why="runner $v"
        # ... and one whose arguments are not all known may carry such a predicate: fail closed
        if [ -z "$_swc_why" ] && sw_is_cond_runner "$_swc_cw"; then
            for v in ${_swc_ak[@]+"${_swc_ak[@]}"}; do [ "$v" = u ] && { _swc_why="runner $_sw_b"; break; }; done
        fi
    fi
    if [ -n "$_swc_why" ]; then printf -v rec 'c\tU\t%s' "$_swc_why"; else printf -v rec 'c\tR\t%s' "$_swc_cw"; fi
    _sw_out "$rec"
    for k in $_swc_wl; do _sw_out "w	$k"; done
    [ "$_swc_pipe" -eq 1 ] && _sw_out "p	stdin"
    n=${#_swc_av[@]}; i=0
    while [ "$i" -lt "$n" ]; do
        if [ "${_swc_ak[$i]}" = g ]; then _sw_out "g	${_swc_av[$i]}"; else _sw_out "u	${_swc_av[$i]}"; fi
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#_swc_en[@]}" ]; do
        _sw_out "${_swc_ek[$i]}	env-cmd	$((i + 1))	${_swc_ev[$i]}	${_swc_en[$i]}"
        i=$((i + 1))
    done
    if [ -z "$_swc_why" ]; then
        flag=--stdin
        while IFS="	" read -r idx kind strip; do
            [ -n "$kind" ] || continue
            if [ "$idx" -eq 0 ]; then
                if [ "$_swc_pipe" -eq 0 ] && [ "$_swc_sk" = none ]; then
                    # not fed here: a placeholder, filled in only if a group around the command is fed
                    _sw_out ""; _swp[${#_swp[@]}]=$((${#_swo[@]} - 1)); continue
                fi
                case "$_swc_sk" in
                    none) _sw_out "m	$kind	0	" ;;
                    here) if [ -n "$_swc_sv" ]; then _sw_out "n	$kind	0	$_swc_sv"; else _sw_out "m	$kind	0	$_swc_sr"; fi ;;
                    hd) _sw_out "m	$kind	0	"; _swq[$((base + _swc_shd))]=$((${#_swo[@]} - 1)) ;;
                    *) _sw_out "m	$kind	0	$_swc_sr" ;;
                esac
                continue
            fi
            v="${_swc_av[$((idx - 1))]}"
            # a glued option prefix (fish -cV, --command=V) is not part of the string
            [ -n "$strip" ] && v="${v#"$strip"}"
            if [ "${_swc_ak[$((idx - 1))]}" = g ]; then _sw_out "n	$kind	$idx	$v"
            else _sw_out "m	$kind	$idx	$v"; fi
        done <<SW_RUN_EOF
$(sw_shell_run_form $flag "$_swc_cw" ${_swc_av[@]+"${_swc_av[@]}"})
SW_RUN_EOF
    fi
    _sw_cmd_reset
}

_sw_cmd_reset() {
    _swc_cw=""; _swc_why=""; _swc_wl=""; _swc_mode=pre; _swc_w=""; _swc_skip=0; _swc_opts=1; _swc_pos=0
    _swc_hd=""; _swc_sk=none; _swc_sv=""; _swc_sr=""; _swc_shd=0; _swc_gstart=-1; _swc_gfed=0; _swc_kwok=1
    _swc_av=(); _swc_ak=(); _swc_en=(); _swc_ev=(); _swc_ek=()
}

# group and compound tracking: _sw_gpush at an opener (if while until for case select {), _sw_gpop at a closer
# (fi done esac }); a pipe into a group feeds the group (every shell in it is unknown) and is still reported (`p stdin`)
# on the group's first command
_sw_gpush() { _swg_s[$_swg_n]=${#_swo[@]}; _swg_f[$_swg_n]="$_swc_pipe"; _swg_n=$((_swg_n + 1)); }
_sw_gpop() {
    if [ "$_swg_n" -gt 0 ]; then _swg_n=$((_swg_n - 1)); _swc_gstart="${_swg_s[$_swg_n]}"; _swc_gfed="${_swg_f[$_swg_n]}"
    else _swc_gstart=0; _swc_gfed=1; fi
}

# _sw_pick_cw <word> -- the command word is <word>, unless it is a runner or a path form of a wrapper or runner the
# table does not recognise: then the command is unresolved
_sw_pick_cw() {
    local v="$1" bb
    _swc_mode=args
    if sw_is_runner "$v"; then _swc_why="runner $v"; return 0; fi
    case "$v" in
        */*)
            bb="${v##*/}"
            case "$_SW_WRAPPERS$_SW_RUNNERS" in
                *" $bb "*) if ! sw_is_wrapper "$v"; then _swc_why="path form of $bb is not a system path"; return 0; fi ;;
            esac ;;
    esac
    _swc_cw="$v"
}

# _sw_cmd_word <kind> <value|""> <raw> -- one word of the current command
_sw_cmd_word() {
    local k="$1" v="$2" raw="$3" rt="${4:-X}" r kw=""
    # the reader's record type: only an unquoted literal (L) is a keyword, a quoted or escaped one is a command word
    # and only as the first word of its simple command: after an assignment or a redirection it is a command word
    [ "$rt" = L ] && [ "$_swc_kwok" -eq 1 ] && kw="$v"
    # arguments of the resolved command, and of an unresolvable one
    if [ "$_swc_mode" = args ]; then
        if [ -n "$v" ] || [ "$k" = known ]; then _swc_av[${#_swc_av[@]}]="$v"; _swc_ak[${#_swc_ak[@]}]=g
        else _swc_av[${#_swc_av[@]}]="$raw"; _swc_ak[${#_swc_ak[@]}]=u; fi
        return 0
    fi
    if [ "$_swc_skip" -eq 1 ]; then _swc_skip=0; return 0; fi
    if [ "$k" = unknown ]; then
        _swc_why="command word has no static value"; _swc_mode=args
        _swc_av[${#_swc_av[@]}]="$raw"; _swc_ak[${#_swc_ak[@]}]=u; return 0
    fi
    if [ "$_swc_mode" = pre ]; then
        # shellcheck disable=SC1010 # the patterns name shell keywords as words
        case "$kw" in
            if|while|until|'{') _sw_gpush; return 0 ;;
            then|elif|else|do|'!'|coproc) return 0 ;;
            fi|done|'}'|esac) _swc_mode=skip; _sw_gpop; return 0 ;;
            for|case|select) _sw_gpush; _swc_why="compound command ($v)"; _swc_mode=args; return 0 ;;
            function) _swc_why="compound command ($v)"; _swc_mode=args; return 0 ;;
        esac
        if sw_is_wrapper "$v"; then
            _sw_base "$v"; _swc_w="$_sw_b"; _swc_wl="$_swc_wl $_sw_b"; _swc_mode=wrap; _swc_opts=1
            _swc_pos=$(sw_wrapper_positionals "$_swc_w"); return 0
        fi
        _sw_pick_cw "$v"; return 0
    fi
    [ "$_swc_mode" = skip ] && return 0
    # `time while ...; do ...; done`: a keyword after the time keyword opens its compound
    if [ "$_swc_mode" = wrap ] && [ "$_swc_w" = time ]; then
        case "$kw" in if|while|until|'{'|for|case|select) _swc_mode=pre; _sw_cmd_word "$k" "$v" "$raw" "$rt"; return 0 ;; esac
    fi
    # inside a wrapper: its options, its positionals, then the command word
    if [ "$_swc_opts" -eq 1 ]; then
        case "$v" in
            --) _swc_opts=0; return 0 ;;
            -*)
                sw_wrapper_takes_value "$_swc_w" "$v"; r=$?
                case "$r" in
                    0) _swc_skip=1 ;;
                    1) ;;
                    *) _swc_why="unknown $_swc_w option $v"; _swc_mode=args ;;
                esac
                # taskset -c LIST: the list is still the mask positional; nothing else to track
                return 0 ;;
        esac
    fi
    _swc_opts=0
    if [ "$_swc_pos" -gt 0 ]; then _swc_pos=$((_swc_pos - 1)); return 0; fi
    if sw_is_wrapper "$v"; then
        _sw_base "$v"; _swc_w="$_sw_b"; _swc_wl="$_swc_wl $_sw_b"; _swc_opts=1
        _swc_pos=$(sw_wrapper_positionals "$_swc_w"); return 0
    fi
    _sw_pick_cw "$v"
}

# sw_commands <command> -- records per simple command: c<TAB>R<TAB><cw> its effective command word, after assignments, keywords and wrappers;
# c<TAB>U<TAB><why> a command word that cannot be told (no static value, a wrapper option unknown to the table, a wrapper with no command word, a
# compound; also a path-form wrapper or runner outside the system directories, or a runner such as xargs or flock): callers fail closed; w<TAB><wrapper> each wrapper peeled, outermost first; p<TAB>stdin when fed by a
# pipe; g<TAB><value> / u<TAB><raw> an argument with / without a static value; n<TAB>env-cmd<TAB><idx><TAB><value><TAB><NAME> an assignment of a variable
# whose value a program runs (`m` instead of `n` when dynamic); n<TAB><kind><TAB><idx><TAB><value> a nested string to recurse into (<idx> the 1-based
# argument, 0 for stdin; <kind> from sw_shell_run_form, incl. gh-graphql-opaque for a query read from a file or built by an expansion; `m` when the argument has no static value). Keyword-only and assignment-only commands print
# nothing; a $( ) or subshell is not walked.
sw_commands() {
    # shellcheck disable=SC2034 # declared local and unread; the declaration keeps a callee's line out of the global scope
    local stream rc k t a b c line pend
    stream=$(shell_words "$1"); rc=$?
    if [ "$rc" -ne 0 ]; then printf '%s\n' "$stream"; return 1; fi
    _swg_n=0; _swg_s=(); _swg_f=(); _swp=()
    _sw_cmd_reset; _swc_pipe=0; _swo=(); _swq=(); _swqh=0
    while IFS="	" read -r k t a b c; do
        case "$k" in
            w)
                case "$t" in
                    A) _swc_kwok=0
                       # before the command word an assignment is a prefix, unless a wrapper option's value or
                       # positional is waiting for a word (`env -C A=1 timeout 5 ls`); after it, an argument
                       if [ "$_swc_mode" != args ] && [ "$_swc_skip" -eq 0 ] && [ "$_swc_pos" -eq 0 ]; then
                           k="${a%%=*}"; k="${k%+}"
                           case "$_SW_CMDVARS" in
                               *" $k "*|*" ${k%%_[0-9]*}_ "*)
                                   _swc_en[${#_swc_en[@]}]="$k"
                                   # GIT_CONFIG_PARAMETERS and GIT_CONFIG_VALUE_<n> can carry alias.*=!cmd in a form not read here
                                   if [ "${k#GIT_CONFIG_}" != "$k" ]; then _swc_ev[${#_swc_ev[@]}]="$a"; _swc_ek[${#_swc_ek[@]}]=m
                                   elif [ -n "${b+x}" ] && [ -n "$b" ]; then _swc_ev[${#_swc_ev[@]}]="${b#*=}"; _swc_ek[${#_swc_ek[@]}]=n
                                   else _swc_ev[${#_swc_ev[@]}]="$a"; _swc_ek[${#_swc_ek[@]}]=m; fi ;;
                           esac
                           continue
                       fi
                       if [ "$_swc_mode" != args ]; then _sw_cmd_word known "$a" "$a" A
                       elif [ -n "${b+x}" ] && [ -n "$b" ]; then _sw_cmd_word known "$b" "$a" A; else _sw_cmd_word unknown "" "$a" A; fi ;;
                    L) _sw_cmd_word known "$a" "$a" L ;;
                    S) _sw_cmd_word known "$a" "$a" S ;;
                    X) if [ -n "${b+x}" ] && [ -n "$b" ]; then _sw_cmd_word known "$b" "$a" X; else _sw_cmd_word unknown "" "$a" X; fi ;;
                esac ;;
            r)
                _swc_kwok=0
                # a redirection of fd 0 feeds the command's stdin: t raw, a operator, b fd, c value (when static)
                # shellcheck disable=SC2209 # file is a word value here, not the command
                case "$a" in
                    "<<<") if [ "$b" = 0 ]; then _swc_sk=here; _swc_sv="$c"; _swc_sr="$t"; fi ;;
                    "<<"|"<<-")
                        if [ "$b" = 0 ]; then _swc_sk=hd; _swc_shd=$(set -- $_swc_hd; echo $#); _swc_hd="$_swc_hd 1"; _swc_sr="$t"
                        else _swc_hd="$_swc_hd 0"; fi ;;
                    "<"|"<>") if [ "$b" = 0 ]; then _swc_sk=file; _swc_sr="$t"; fi ;;
                    "<&") if [ "$b" = 0 ]; then _swc_sk=dup; _swc_sr="$t"; fi ;;
                esac ;;
            h)
                # a heredoc body: it belongs to the first heredoc not yet given one
                if [ "$_swqh" -lt "${#_swq[@]}" ]; then
                    pend="${_swq[$_swqh]}"; _swqh=$((_swqh + 1))
                    if [ "$pend" -ge 0 ]; then
                        case "$t:$a" in
                            q:*) _swo[$pend]="n	stdin	0	$a" ;;
                            *:*'$'*|*:*'`'*|*:*'\\'*) _swo[$pend]="m	stdin	0	$a" ;;
                            *) _swo[$pend]="n	stdin	0	$a" ;;
                        esac
                    fi
                fi ;;
            o)
                _sw_cmd_flush
                case "$t" in
                    "|"|"|&") _swc_pipe=1 ;;
                    *) _swc_pipe=0 ;;
                esac ;;
        esac
    done <<SW_STREAM_EOF
$stream
SW_STREAM_EOF
    k=0
    while [ "$k" -lt "${#_swo[@]}" ]; do [ -n "${_swo[$k]}" ] && printf '%s\n' "${_swo[$k]}"; k=$((k + 1)); done
    return 0
}

# --- the cd/pushd resolver -------------------------------------------------------------------------
# One resolver for "which directory does this cd move the shell to", for every hook that asks (lib/jurisdiction.sh
# _jur_resolve_raw and hook_effective_target, lib/hook-eval.sh hook_cd_targets_judge and _hook_cd_judge_union, which
# hooks/guard-risk-tier.sh's over-cap path also calls). It never guesses: what bash's cd would do is either worked out,
# or the resolver fails closed.
#
# sw_cd_target <command> <base>
#     The directory <command> runs in, starting from <base> (an absolute directory: the payload cwd), when that can be
#     proven. A cd target is trusted only when it is the LEADING cd/pushd chain and nothing after the chain can move the
#     shell. The command is read by the reader above (shell_words). The chain: from the first
#     command, cd/pushd commands (also `builtin cd`, `command cd`), assignment-only commands, export/declare/typeset/
#     readonly/local, unset, and a set/shopt that cannot move a cd, joined by `&&`, `;` or a newline; the first other
#     command ends it. Every command after the chain -- and every command, when the first one is no chain member -- is
#     scanned: a move-capable one fails closed (rc 1). Move-capable (_sw_cd_mover): cd, pushd, popd, eval, source, `.`,
#     trap, exec, alias, unalias, enable, a function or coproc definition, mapfile/readarray with -C (its callback
#     runs in this shell) or a dynamic word, a command word with no static value (unless it keeps a leading `/` no
#     expansion can remove, _sw_cd_pathword: such a path never runs a builtin or a function), `set` with -P / -o physical / a dynamic word, `shopt` naming
#     cdable_vars or physical or a dynamic word; a keyword
#     (if then else while do { ! time ...) ends the chain, so a cd inside a block is a later cd. Inside the chain a
#     popd, a move-capable set/shopt or a keyword-led cd fails closed, and so does a cd that fails (rc 2: bash's cd
#     fails there; with cdable_vars or another inherited option bash may not stay put).
#     When the reader refuses the command, only the leading chain prefix is resolved (the longest prefix that ends at
#     `&&`, `;` or a newline, lexes, and holds chain members only), and only when the raw text after it holds no
#     move-capable word as a whole word (cd pushd popd eval source shopt set trap exec function coproc alias enable,
#     `.` in command position, or `()`) and no quote, backslash, `$` or backtick (which can spell one: c''d, \cd,
#     "$C", $'\x63d'); otherwise rc 1.
#     rc 0: the directory is printed. rc 1: it cannot be told (fail closed): the reason is printed. rc 2: a chain cd
#     fails: the reason is printed. rc 3: the command runs no cd and no move-capable command (the base stands).
# sw_cd_target -w [-c <cdpath> | -C] [-m L|P|B] <base> <cd|pushd> [<word>...]
#     One cd/pushd command, given as its words (no reader call: for a caller that already holds them). Each <word> is
#     `g<TAB><value>` (a word whose value is known, the bytes bash passes) or `u<TAB><raw>` (a word with no static
#     value, as sw_commands prints it). CDPATH: `-c <value>` the value in effect (empty: none), `-C` set to a value
#     that cannot be read; neither: the process's own $CDPATH. `-m` forces the mode: L or P, or B for both (a caller
#     whose reader dropped the option). It sets SW_CD_DIR (the logical $PWD after the cd), SW_CD_PHYS (its physical
#     path, pwd -P), SW_CD_PDIR (with -m B: the $PWD after `cd -P`) and SW_CD_WHY, and prints SW_CD_DIR (or, with
#     -m B, the first of SW_CD_DIR and SW_CD_PDIR that is set); rc as above (0, 1, 2). Called without $( ), it forks
#     once.
# What a cd word means, as bash 3.2 and 5 read it:
#   - options `-P`, `-L` (the last one wins, `-L` when none), `-e` (no effect on the directory), combined (`-Pe`),
#     ended by `--`; `-@` (extended attributes, an invalid option where bash has no O_XATTR) and any other option fail
#     closed. pushd takes `-n` (the directory does not change) and `--`; `+N`/`-N` (a stack rotation), any other
#     option, and pushd with no directory (it swaps the stack) fail closed.
#   - no directory: $HOME, when it is set, absolute, and not assigned by the command. `cd -` ($OLDPWD), an empty
#     word, more than one directory (bash 5: too many arguments) fail closed.
#   - `~` and `~/x` (unquoted) expand to $HOME, `~+` and `~+/x` to the current directory; `~-` and `~user` fail
#     closed. A quoted "~" is the directory named ~.
#   - a word with no static value ($x, $( ), a backtick, a glob, a brace) fails closed; `$'..'` and `$'\x2e\x2e'` are
#     `..` (the reader decodes them).
#   - textual `..` is logical under -L (`a/link/../sub` is a/sub) and physical under -P, because bash's own cd does
#     the resolving: in one subshell, from <base>, with CDPATH set to the value in effect. A relative target that does
#     not start with `.`, `..`, `./` or `../` is looked up through that CDPATH as bash does; a CDPATH that cannot be
#     read fails closed for such a target.
#   - a resulting name that holds a newline (or \001) fails closed.
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
SW_CD_DIR=""; SW_CD_PHYS=""; SW_CD_PDIR=""; SW_CD_WHY=""
_swd_nl='
'
_swd_soh=$(printf '\001')

# _sw_cd_one <base> <cd|pushd> [word...] -- the word form, reading _swd_cpm (none|lit|dyn), _swd_cpv, _swd_hm (1: HOME
# is assigned by the command) and _swd_force (""|L|P|B)
_sw_cd_one() {
    local base="$1" cw="$2" k v m="" nosw=0 t="" tk="" have=0 opts=1 c rest cp="" modes md r e1 e2 got=0
    shift 2
    SW_CD_DIR=""; SW_CD_PHYS=""; SW_CD_PDIR=""; SW_CD_WHY=""
    case "$base" in
        /*) ;;
        *) SW_CD_WHY="the directory it starts from ('$base') is not absolute"; return 1 ;;
    esac
    case "$base" in *"$_swd_nl"*|*"$_swd_soh"*) SW_CD_WHY="the directory it starts from holds a newline"; return 1 ;; esac
    while [ "$#" -gt 0 ]; do
        k="${1%%	*}"; v="${1#*	}"; shift
        if [ "$opts" -eq 1 ]; then
            if [ "$k" = u ]; then
                case "$v" in -*) SW_CD_WHY="$cw has an option built by an expansion ($v)"; return 1 ;; esac
            elif [ "$cw" = pushd ]; then
                case "$v" in
                    --) opts=0; continue ;;
                    -n) nosw=1; continue ;;
                    [+-][0-9]*) SW_CD_WHY="pushd $v rotates the directory stack"; return 1 ;;
                    -?*) SW_CD_WHY="pushd $v is not an option it takes"; return 1 ;;
                esac
            else
                case "$v" in
                    --) opts=0; continue ;;
                    -?*)
                        rest="${v#-}"
                        while [ -n "$rest" ]; do
                            c="${rest%"${rest#?}"}"; rest="${rest#?}"
                            case "$c" in
                                P|L) m="$c" ;;
                                e) ;;
                                @) SW_CD_WHY="cd -@ opens a file's extended attributes (an invalid option where bash has none)"; return 1 ;;
                                *) SW_CD_WHY="cd $v is not an option cd takes"; return 1 ;;
                            esac
                        done
                        continue ;;
                esac
            fi
            opts=0
        fi
        if [ "$have" -eq 1 ]; then SW_CD_WHY="$cw is given more than one directory"; return 1; fi
        have=1; tk="$k"; t="$v"
    done
    if [ "$have" -eq 0 ]; then
        if [ "$cw" = pushd ]; then SW_CD_WHY="pushd with no directory swaps the directory stack"; return 1; fi
        if [ "${_swd_hm:-0}" -eq 1 ]; then SW_CD_WHY="cd with no directory goes to \$HOME, which the command assigns"; return 1; fi
        case "${HOME:-}" in
            /*) t="$HOME"; tk=g ;;
            *) SW_CD_WHY="cd with no directory goes to \$HOME, which is not an absolute directory"; return 1 ;;
        esac
    fi
    [ "$nosw" -eq 1 ] && { t=.; tk=g; m=L; }   # pushd -n: the shell stays
    if [ "$tk" = u ]; then
        case "$t" in
            *[\\\"\'\$\`\*\?\[\]\{\}\(\)\<\>\|\;\&]*|*"$_swd_nl"*|*"	"*)
                SW_CD_WHY="$cw to '$t', a word with no static value"; return 1 ;;
        esac
        # shellcheck disable=SC2088 # the patterns match a literal leading ~
        case "$t" in
            "~"|"~/"*)
                if [ "${_swd_hm:-0}" -eq 1 ]; then SW_CD_WHY="$cw to '$t', and the command assigns \$HOME"; return 1; fi
                case "${HOME:-}" in /*) ;; *) SW_CD_WHY="$cw to '$t', and \$HOME is not an absolute directory"; return 1 ;; esac
                t="$HOME${t#\~}" ;;
            "~+"|"~+/"*) t="$base${t#\~+}" ;;
            "~-"*) SW_CD_WHY="$cw to '$t' goes to \$OLDPWD, which cannot be told"; return 1 ;;
            "~"*) SW_CD_WHY="$cw to '$t', a ~user form, which cannot be told"; return 1 ;;
            *) SW_CD_WHY="$cw to '$t', a word with no static value"; return 1 ;;
        esac
    fi
    case "$t" in
        '') SW_CD_WHY="$cw to an empty word"; return 1 ;;
        -) SW_CD_WHY="$cw - goes to \$OLDPWD, which cannot be told"; return 1 ;;
        *"$_swd_nl"*|*"$_swd_soh"*) SW_CD_WHY="$cw to a name that holds a newline"; return 1 ;;
    esac
    # bash looks a relative name up through CDPATH unless it starts with ., .. or /
    case "$t" in
        /*|.|..|./*|../*) ;;
        *)
            case "${_swd_cpm:-none}" in
                dyn) SW_CD_WHY="$cw to '$t' through a CDPATH whose value cannot be read"; return 1 ;;
                lit) cp="$_swd_cpv" ;;
            esac ;;
    esac
    [ -n "$m" ] || m=L
    case "${_swd_force:-}" in L|P) m="$_swd_force" ;; esac
    if [ "${_swd_force:-}" = B ]; then modes="L P"; else modes="$m"; fi
    # bash's own cd, from <base>, in one subshell: O<pwd>\001<pwd -P>\001 per mode, F\001\001 when it fails, B when
    # <base> itself cannot be entered
    r=$(CDPATH=''
        for md in $modes; do
            cd -L -- "$base" >/dev/null 2>&1 || { printf 'B'; exit 0; }
            if CDPATH="$cp" cd "-$md" -- "$t" >/dev/null 2>&1; then
                printf 'O%s\001' "$PWD"; pwd -P 2>/dev/null; printf '\001'
            else
                printf 'F\001\001'
            fi
        done)
    case "$r" in
        B*) SW_CD_WHY="$cw cannot start from $base: it cannot be entered"; return 2 ;;
        '') SW_CD_WHY="$cw: the subshell that runs it failed"; return 1 ;;
    esac
    for md in $modes; do
        e1="${r%%"$_swd_soh"*}"; r="${r#*"$_swd_soh"}"
        e2="${r%%"$_swd_soh"*}"; r="${r#*"$_swd_soh"}"
        e2="${e2%"$_swd_nl"}"
        case "$e1" in
            O*)
                e1="${e1#O}"
                case "$e1$e2" in *"$_swd_nl"*) SW_CD_WHY="$cw into a directory whose name holds a newline"; return 1 ;; esac
                got=1
                # shellcheck disable=SC2034 # read by the caller
                if [ "${_swd_force:-}" = B ] && [ "$md" = P ]; then SW_CD_PDIR="$e1"
                else SW_CD_DIR="$e1"; SW_CD_PHYS="$e2"; fi ;;
        esac
    done
    if [ "$got" -eq 0 ]; then SW_CD_WHY="$cw cannot enter '$t' from $base"; return 2; fi
    return 0
}

# _sw_cd_unesc <text> -- a reader value with its escapes (\\ \t \n) decoded, in _swd_u
_sw_cd_unesc() {
    local s="$1" c
    _swd_u=""
    case "$s" in *'\'*) ;; *) _swd_u="$s"; return 0 ;; esac
    while [ -n "$s" ]; do
        c="${s%"${s#?}"}"; s="${s#?}"
        if [ "$c" = '\' ]; then
            c="${s%"${s#?}"}"; s="${s#?}"
            case "$c" in t) c="	" ;; n) c="$_swd_nl" ;; esac
        fi
        _swd_u="$_swd_u$c"
    done
}

# _sw_cd_assign <static:0|1> <word> -- an assignment of CDPATH/HOME/PWD/OLDPWD seen in the command, applied to
# the walker's state (_swd_cpm/_swd_cpv, _swd_hm); <value> is the whole decoded word NAME=value
_sw_cd_assign() {
    local st="$1" w="$2" n
    n="${w%%=*}"
    case "$n" in
        CDPATH+) _swd_cpm=dyn ;;
        CDPATH)
            if [ "$st" -eq 1 ]; then
                _swd_cpv="${w#*=}"
                if [ -n "$_swd_cpv" ]; then _swd_cpm=lit; else _swd_cpm=none; fi
            else
                _swd_cpm=dyn
            fi ;;
        HOME|HOME+|PWD|PWD+|OLDPWD|OLDPWD+) _swd_hm=1 ;;
    esac
}

sw_cd_target() {
    if [ "${1:-}" = -w ]; then
        shift
        local _swd_cpm=none _swd_cpv="" _swd_hm=0 _swd_force="" rc
        if [ -n "${CDPATH:-}" ]; then _swd_cpm=lit; _swd_cpv="$CDPATH"; fi
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -c) _swd_cpv="${2-}"; if [ -n "$_swd_cpv" ]; then _swd_cpm=lit; else _swd_cpm=none; fi; shift 2 ;;
                -C) _swd_cpm=dyn; shift ;;
                -m) _swd_force="${2-}"; shift 2 ;;
                *) break ;;
            esac
        done
        _sw_cd_one "$@"; rc=$?
        if [ "$rc" -eq 0 ]; then printf '%s\n' "${SW_CD_DIR:-$SW_CD_PDIR}"; else printf '%s\n' "$SW_CD_WHY"; fi
        return "$rc"
    fi
    local cmd="$1" base="$2" stream rc
    case "$base" in /*) ;; *) SW_CD_WHY="the directory it starts from ('$base') is not absolute"; printf '%s\n' "$SW_CD_WHY"; return 1 ;; esac
    if stream=$(shell_words "$cmd"); then
        _sw_cd_walk "$stream" "$base" 0; rc=$?
    else
        _sw_cd_prefix "$cmd" "$base" "${stream##*e	}"; rc=$?
    fi
    [ "$rc" -eq 0 ] || { SW_CD_WHY="$SW_CD_DIR"; SW_CD_DIR=""; }
    if [ "$rc" -eq 0 ]; then printf '%s\n' "$SW_CD_DIR"; else printf '%s\n' "$SW_CD_WHY"; fi
    return "$rc"
}

# _sw_cd_pathword <raw> -- rc 0 when a command word with no static value (its raw text) still starts with a `/` that no
# expansion can remove, so bash runs it as a path: a literal leading `/`, `./`, `../` or `~/`; or,
# quoted -- the whole word in one "...", or the variable alone in "..." -- a plain `$NAME`, `${NAME}` or `${NAME:?msg}`
# directly followed by a literal `/`. Any other parameter operator (`${X#/}`, `${X%/*}`, `${X:-/}` ...), a `$( )` or a
# backtick before that `/`, or an unquoted variable (word splitting) leaves it a possible builtin.
_sw_cd_pathword() {
    local w="$1" in
    local n='[A-Za-z_][A-Za-z0-9_]*'
    local v='(\$'"$n"'|\$\{'"$n"'\}|\$\{'"$n"':\?[^}$`"\\]*\})'
    local re_lit='^(/|\./|\.\./|~/)'
    local re_var="^$v/"
    local re_qvar='^"'"$v"'"/'
    [[ "$w" =~ $re_lit ]] && return 0
    [[ "$w" =~ $re_qvar ]] && return 0
    case "$w" in
        '"'*'"')
            in="${w#\"}"; in="${in%\"}"
            case "$in" in *'"'*) return 1 ;; esac
            [[ "$in" =~ $re_lit ]] && return 0
            [[ "$in" =~ $re_var ]] && return 0 ;;
    esac
    return 1
}

# _sw_cd_mover <cw> [word...] -- rc 0 when the command (its command word, then its argument records) may move the shell
# or change how a later cd resolves
_sw_cd_mover() {
    local cw="$1" w v
    shift
    case "$cw" in
        cd|pushd|popd|eval|source|.|trap|exec|alias|unalias|enable|function|coproc) return 0 ;;
        mapfil[e]|readarra[y])
            # -C <callback> runs code in this shell, glued (-Ccb) or in a cluster too
            for w in "$@"; do
                v="${w#*	}"
                [ "${w%%	*}" = g ] || return 0
                case "$v" in --) break ;; -*C*) return 0 ;; esac
            done ;;
        set)
            for w in "$@"; do
                v="${w#*	}"
                [ "${w%%	*}" = g ] || return 0
                case "$v" in physical) return 0 ;; [-+]*P*) case "$v" in --*) ;; *) return 0 ;; esac ;; esac
            done ;;
        shopt)
            for w in "$@"; do
                v="${w#*	}"
                [ "${w%%	*}" = g ] || return 0
                case "$v" in cdable_vars|physical) return 0 ;; esac
            done ;;
    esac
    return 1
}

# _sw_cd_walk <stream> <base> <prefix:0|1> -- the walker behind sw_cd_target (see there). Sets SW_CD_DIR (the directory,
# or the reason when rc is not 0). <prefix> 1: the stream is a prefix of a refused command, and any command that is no
# chain member answers rc 4 (the prefix is not a pure chain).
_sw_cd_walk() {
    local stream="$1" cur="$2" pfx="$3" k t a b c v
    local _swd_cpm=none _swd_cpv="" _swd_hm=0 _swd_force=""
    local found=0 phase=lead prev="" mode=pre cw="" cwu=0 wrap="" kw=0 rc pc pv ph lookup=0
    local -a args=() pre=()
    if [ -n "${CDPATH:-}" ]; then _swd_cpm=lit; _swd_cpv="$CDPATH"; fi
    args=(); pre=()
    while IFS="	" read -r k t a b c; do
        case "$k" in
            w)
                if [ "$mode" = pre ]; then
                    if [ "$t" = A ] && [ -z "$wrap" ]; then
                        if [ -n "$b" ]; then pre[${#pre[@]}]="1	$b"; else pre[${#pre[@]}]="0	$a"; fi
                        continue
                    fi
                    case "$t" in
                        L|S) v="$a"; cwu=0 ;;
                        *) if [ -n "$b" ]; then _sw_cd_unesc "$b"; v="$_swd_u"; cwu=0; else v=""; cwu=1; fi ;;
                    esac
                    # a command word that keeps a literal `/` whatever it expands to runs as a path,
                    # never as a builtin or a function (`"$T/run.sh"`, `"${S:?}/x.sh"`): no mover (_sw_cd_pathword)
                    if [ "$cwu" -eq 1 ] && _sw_cd_pathword "$a"; then v="$a"; cwu=0; fi
                    if [ "$t" = L ] && [ -z "$wrap" ] && [ "${#pre[@]}" -eq 0 ]; then
                        # shellcheck disable=SC1010 # the patterns name shell keywords as words
                        case "$v" in
                            if|then|elif|else|fi|while|until|do|done|for|case|select|esac|'!'|'{'|'}'|time|in) kw=1; continue ;;
                        esac
                    fi
                    if [ -n "$wrap" ] && [ "$cwu" -eq 0 ]; then
                        # shellcheck disable=SC2209 # command is a word value here, not the command
                        case "$wrap:$v" in
                            *:--|command:-p) continue ;;
                            command:-v|command:-V) lookup=1; cw=command; mode=args; continue ;;   # a lookup runs nothing
                            *:-*) cw="$wrap"; cwu=1; mode=args; continue ;;   # an option it does not know: unknown
                        esac
                    fi
                    if [ "$cwu" -eq 0 ] && [ -z "$wrap" ]; then
                        case "$v" in builtin|command) wrap="$v"; continue ;; esac
                    fi
                    cw="$v"; mode=args; continue
                fi
                case "$t" in
                    L) case "$a" in "~"*|*[\*\?\[\{]*) args[${#args[@]}]="u	$a" ;; *) args[${#args[@]}]="g	$a" ;; esac ;;
                    S) args[${#args[@]}]="g	$a" ;;
                    *) if [ -n "$b" ]; then _sw_cd_unesc "$b"; args[${#args[@]}]="g	$_swd_u"; else args[${#args[@]}]="u	$a"; fi ;;
                esac ;;
            o)
                if [ "$t" = nl ] && [ "$mode" = pre ] && [ "${#pre[@]}" -eq 0 ] && [ -z "$wrap" ] && [ "$kw" -eq 0 ]; then
                    continue   # an empty line, or a newline continuing an && / || / | list
                fi
                # a keyword-led command (`if cd x`, `then cd y`, `{ cd z; }`) is a block: the leading chain is over
                [ "$kw" -eq 1 ] && phase=after
                if [ "$mode" = pre ] && [ "$cwu" -eq 0 ] && [ -z "$cw" ]; then
                    # assignments only (or a keyword alone): they set shell variables
                    for pv in ${pre[@]+"${pre[@]}"}; do _sw_cd_assign "${pv%%	*}" "${pv#*	}"; done
                elif [ "$phase" = after ]; then
                    if [ "$pfx" -eq 1 ]; then SW_CD_DIR="not a chain"; return 4; fi
                    if [ "$cwu" -eq 1 ] || { [ "$lookup" -eq 0 ] && _sw_cd_mover "$cw" ${args[@]+"${args[@]}"}; }; then
                        if [ "$cwu" -eq 1 ]; then v="a command word with no static value"; else v="$cw"; fi
                        if [ "$found" -eq 1 ]; then SW_CD_DIR="$v runs after the leading cd chain, so it may move the shell"
                        else SW_CD_DIR="$v runs, and no leading cd chain comes first, so where the command runs cannot be told"; fi
                        return 1
                    fi
                elif [ "$cwu" -eq 0 ] && [ "$lookup" -eq 0 ] && { [ "$cw" = cd ] || [ "$cw" = pushd ]; }; then
                    case "$prev:$t" in
                        "|:"*|"|&:"*|*":|"|*":|&"|*":&")
                            SW_CD_DIR="$cw runs in a pipeline or in the background, so it does not move the shell"; return 1 ;;
                        "||:"*)
                            SW_CD_DIR="$cw runs only when the command before it fails"; return 1 ;;
                    esac
                    pc="$_swd_cpm"; pv="$_swd_cpv"; ph="$_swd_hm"
                    for c in ${pre[@]+"${pre[@]}"}; do _sw_cd_assign "${c%%	*}" "${c#*	}"; done
                    _sw_cd_one "$cur" "$cw" ${args[@]+"${args[@]}"}; rc=$?
                    _swd_cpm="$pc"; _swd_cpv="$pv"; _swd_hm="$ph"
                    case "$rc" in
                        0) cur="$SW_CD_DIR"; found=1 ;;
                        2) SW_CD_DIR="$SW_CD_WHY"; return 2 ;;
                        *) SW_CD_DIR="$SW_CD_WHY"; return 1 ;;
                    esac
                elif [ "$cwu" -eq 0 ] && [ "$lookup" -eq 0 ] && { [ "$cw" = set ] || [ "$cw" = shopt ]; }; then
                    if _sw_cd_mover "$cw" ${args[@]+"${args[@]}"}; then
                        SW_CD_DIR="$cw may change how cd resolves a directory (-P, physical, cdable_vars)"; return 1
                    fi
                elif [ "$cwu" -eq 0 ] && [ "$lookup" -eq 0 ] && { [ "$cw" = popd ] || _sw_cd_mover "$cw" ${args[@]+"${args[@]}"}; }; then
                    SW_CD_DIR="$cw may move the shell, so where the command runs cannot be told"; return 1
                elif [ "$cwu" -eq 1 ]; then
                    SW_CD_DIR="a command word with no static value may move the shell"; return 1
                elif [ "$lookup" -eq 0 ]; then
                    case "$cw" in
                        export|declare|typeset|readonly|local)
                            for c in ${args[@]+"${args[@]}"}; do
                                case "${c#*	}" in
                                    CDPATH=*|CDPATH+=*|HOME=*|HOME+=*|PWD=*|OLDPWD=*)
                                        if [ "${c%%	*}" = g ]; then _sw_cd_assign 1 "${c#*	}"; else _sw_cd_assign 0 "${c#*	}"; fi ;;
                                    *CDPATH*|*HOME*) _swd_cpm=dyn; _swd_hm=1 ;;
                                    -*n*) _swd_cpm=dyn; _swd_hm=1 ;;   # a nameref can land on any name
                                esac
                            done ;;
                        unset)
                            v=v
                            for c in ${args[@]+"${args[@]}"}; do
                                case "${c%%	*}:${c#*	}" in
                                    g:-f) v=f ;;
                                    g:-v) v=v ;;
                                    g:-n|g:-vn|g:-nv) v=v ;;
                                    g:-*) _swd_cpm=dyn ;;
                                    g:CDPATH) [ "$v" = v ] && _swd_cpm=none ;;
                                    g:HOME) [ "$v" = v ] && _swd_hm=1 ;;
                                    u:*) _swd_cpm=dyn; _swd_hm=1 ;;
                                esac
                            done ;;
                        *)
                            # any other command ends the leading chain; one that names CDPATH may set it
                            for c in ${args[@]+"${args[@]}"}; do
                                case "${c#*	}" in *CDPATH*) _swd_cpm=dyn ;; esac
                            done
                            [ "$pfx" -eq 1 ] && { SW_CD_DIR="not a chain"; return 4; }
                            phase=after ;;
                    esac
                else
                    [ "$pfx" -eq 1 ] && { SW_CD_DIR="not a chain"; return 4; }
                    phase=after
                fi
                [ "$t" = end ] && break
                prev="$t"; mode=pre; cw=""; cwu=0; wrap=""; kw=0; lookup=0; args=(); pre=() ;;
        esac
    done <<SW_CD_EOF
$stream
SW_CD_EOF
    if [ "$found" -eq 1 ]; then SW_CD_DIR="$cur"; return 0; fi
    SW_CD_DIR="the command runs no cd or pushd"
    return 3
}

# _sw_cd_prefix <command> <base> <why> -- the reader refused <command> (<why>): resolve its leading cd chain prefix only,
# when the raw text after it holds no move-capable word (see sw_cd_target). Sets SW_CD_DIR; rc as sw_cd_target.
_sw_cd_prefix() {
    local cmd="$1" base="$2" why="$3" i=0 n c pos=-1 dir="" st rc rest re_w re_dot re_def tries=0
    n=${#cmd}
    [ "$n" -gt 8192 ] && n=8192
    while [ "$i" -lt "$n" ]; do
        c="${cmd:$i:1}"
        case "$c" in
            ';'|"$_swd_nl"|'&')
                if [ "$c" = '&' ]; then
                    [ "${cmd:$((i + 1)):1}" = '&' ] || { i=$((i + 1)); continue; }
                fi
                tries=$((tries + 1)); [ "$tries" -gt 64 ] && break
                if st=$(shell_words "${cmd:0:$i}"); then
                    _sw_cd_walk "$st" "$base" 1; rc=$?
                    case "$rc" in
                        0) pos="$i"; dir="$SW_CD_DIR" ;;
                        3) ;;
                        4) break ;;
                        *) return "$rc" ;;
                    esac
                fi
                [ "$c" = '&' ] && i=$((i + 1)) ;;
        esac
        i=$((i + 1))
    done
    if [ "$pos" -lt 0 ]; then
        SW_CD_DIR="the reader refuses the command ($why), and it starts with no cd chain it can read"
        return 1
    fi
    rest="${cmd:$pos}"
    # a quote, backslash, `$` or backtick can spell a move word the word scan below cannot see
    # (c''d, \cd, "$C", $'\x63d', `...`): the rest must be plain text
    case "$rest" in
        *[\$\`\'\"\\]*)
            SW_CD_DIR="the reader refuses the command ($why), and the text after its leading cd chain holds a quote, backslash, \$ or backtick, which may spell a move word"
            return 1 ;;
    esac
    re_w='(^|[^[:alnum:]_.-])(cd|pushd|popd|eval|source|shopt|set|trap|exec|function|coproc|alias|enable|mapfil[e]|readarra[y])([^[:alnum:]_.-]|$)'
    re_dot='(^|[;&|({!'"$_swd_nl"'])[[:blank:]]*\.[[:blank:]]'
    re_def='\([[:blank:]]*\)'
    if [[ "$rest" =~ $re_w ]] || [[ "$rest" =~ $re_dot ]] || [[ "$rest" =~ $re_def ]]; then
        SW_CD_DIR="the reader refuses the command ($why), and the text after its leading cd chain may move the shell"
        return 1
    fi
    SW_CD_DIR="$dir"
    return 0
}
