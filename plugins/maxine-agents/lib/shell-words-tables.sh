#!/bin/bash
# lib/shell-words-tables.sh -- the one copy of the shell-word tables (plan:
# docs/plans/shell-words.md Design 2): the wrappers and the options of each that take a value, the commands that
# only treat their arguments as data, and the "shell-run" forms whose argument string is itself a command.
# Source it; it defines functions and table variables only, reads no config and runs nothing.
# No caller reads these tables yet (the merge path, the reviewer hook, check-pre-pr and
# command-shape migrate to them); tests/check-shell-words-tables.sh compares the four tables that exist today with this one
# and names each diverging entry, expected to differ per table until that table's card lands.
# sw_is_wrapper <word>                  rc 0 for a wrapper: a command that runs the command word after its own options.
#                                       Bare words, or the same word under /usr/bin /bin /usr/local/bin /usr/sbin /sbin
#                                       (`/usr/bin/env`); any other path-prefixed word may be anything.
# Tables as variables, so the selftest can enumerate every entry: _SW_WRAPPERS, _SW_DATA, _SW_SHELLS, _SW_RUN_KINDS,
# and per wrapper _SW_OPTV_<w> (option takes the next word) and _SW_OPTF_<w> (option takes no value), via

_SW_WRAPPERS=" env command exec nohup time sudo nice timeout stdbuf builtin ionice chrt taskset "
_SW_SHELLS=" sh bash zsh dash ksh mksh fish ash csh tcsh "
_SW_DATA=" cat grep egrep fgrep rg head tail wc sort uniq cut tr tee jq nl fold paste column true false echo printf read diff cmp man which type ls tldr "
# commands that run another command but are not modelled as wrappers (their options and operands are not read): a
# command word in this list, in any path form, resolves as unresolved (sw_commands: `c U runner <word>`), so callers
# fail closed; gtimeout, gstdbuf and gnice are the GNU-prefixed spellings of timeout, stdbuf and nice
_SW_RUNNERS=" xargs flock setsid watch parallel gtimeout gstdbuf gnice doas unbuffer script strace ltrace chroot nsenter firejail setarch su runuser pkexec caffeinate arch unshare chpst numactl systemd-run sg eatmydata setpriv fakeroot busybox "
# commands that run another command only when one of these predicates is among their arguments (`find -exec`); a plain
# `find` is an ordinary command. Read by sw_runner_by_args.
_SW_COND_RUNNERS=" find "
_SW_COND_RUNNER_ARGS=" -exec -execdir -ok -okdir "
# variables whose value a program runs as a command (a pager, an editor, an ssh command, a startup file hook)
# (GIT_CONFIG_PARAMETERS and GIT_CONFIG_VALUE_<n> can carry `alias.*=!cmd`: any assignment to one is read as dynamic. The
# entry GIT_CONFIG_VALUE_ stands for every GIT_CONFIG_VALUE_<n>.)
_SW_CMDVARS=" GIT_PAGER PAGER GH_PAGER GIT_SSH_COMMAND GIT_SSH GIT_EDITOR EDITOR VISUAL GH_EDITOR BASH_ENV ENV PROMPT_COMMAND GIT_EXTERNAL_DIFF LESSOPEN LESSCLOSE GIT_ASKPASS SSH_ASKPASS GIT_SEQUENCE_EDITOR GIT_PROXY_COMMAND MANPAGER PS4 GIT_CONFIG_PARAMETERS GIT_CONFIG_VALUE_ "
_SW_RUN_KINDS=" env-cmd trap sh-c eval stdin git-alias git-pager git-config-cmd git-exec git-filter git-transport git-bisect-run git-submodule-foreach git-config-env gh-graphql gh-graphql-opaque gh-rest-create gh-rest-merge gh-api-opaque "

# value-taking options (the value is the next word) and flag options, per wrapper. Short options also match when
# glued to their value (`-n5`) through the cluster rule; long options match `--name=value`.
_SW_OPTV_env=" -u -C -P -L -U -a --unset --chdir --argv0 "
_SW_OPTF_env=" -i -0 -v --ignore-environment --null --debug "
_SW_OPTV_exec=" -a "
_SW_OPTF_exec=" -c -l "
_SW_OPTV_nice=" -n --adjustment "
_SW_OPTF_nice=" "
_SW_OPTV_timeout=" -s -k --signal --kill-after "
_SW_OPTF_timeout=" -v --verbose --foreground --preserve-status "
_SW_OPTV_stdbuf=" -i -o -e --input --output --error "
_SW_OPTF_stdbuf=" "
_SW_OPTV_sudo=" -u -g -h -p -C -D -r -t -U -T -R -c --user --group --host --prompt --close-from --chdir --role --type --other-user --command-timeout --chroot --login-class "
_SW_OPTF_sudo=" -E -H -n -P -S -k -A -B -b --preserve-env --non-interactive --set-home --preserve-groups --stdin --background "
_SW_OPTV_command=" "
_SW_OPTF_command=" -p "
_SW_OPTV_time=" -f -o --format --output "
_SW_OPTF_time=" -p -a -v --portability --append --verbose "
_SW_OPTV_nohup=" "
_SW_OPTF_nohup=" "
_SW_OPTV_builtin=" "
_SW_OPTF_builtin=" "
_SW_OPTV_ionice=" -c -n --class --classdata "
_SW_OPTF_ionice=" -t --ignore "
_SW_OPTV_chrt=" -T -P -D --sched-runtime --sched-period --sched-deadline "
_SW_OPTF_chrt=" -b -f -i -o -r -R -d -m -v --batch --fifo --idle --other --rr --reset-on-fork --deadline --max --verbose "
_SW_OPTV_taskset=" "
_SW_OPTF_taskset=" -c -a --cpu-list --all-tasks "

# _sw_base <word> -- sets _sw_b to the word, or its basename when it is a system-directory path form. Repeated slashes
# and `/./` segments are collapsed first (`/usr/bin//env`, `/usr/./bin/env`); rc 1 for a path that is not that form
_sw_base() {
    _sw_b="$1"
    case "$1" in
        /*)
            _sw_p="$1"
            while :; do case "$_sw_p" in *//*) _sw_p="${_sw_p%%//*}/${_sw_p#*//}" ;; */./*) _sw_p="${_sw_p%%/./*}/${_sw_p#*/./}" ;; *) break ;; esac; done
            case "$_sw_p" in
                /usr/bin/*|/bin/*|/usr/local/bin/*|/usr/sbin/*|/sbin/*)
                    case "${_sw_p##*/}" in "") return 1 ;; esac
                    _sw_rest="${_sw_p#/usr/bin/}"; _sw_rest="${_sw_rest#/bin/}"; _sw_rest="${_sw_rest#/usr/local/bin/}"
                    _sw_rest="${_sw_rest#/usr/sbin/}"; _sw_rest="${_sw_rest#/sbin/}"
                    case "$_sw_rest" in */*) return 1 ;; esac
                    _sw_b="$_sw_rest" ;;
            esac ;;
    esac
    return 0
}

# sw_is_runner <word> -- rc 0 for a command that runs another command and is not modelled (system-path forms too)
sw_is_runner() {
    case "$1" in "") return 1 ;; esac
    _sw_base "$1" || return 1
    case "$_SW_RUNNERS" in *" $_sw_b "*) return 0 ;; esac
    return 1
}

sw_is_wrapper() {
    case "$1" in "") return 1 ;; esac
    _sw_base "$1" || return 1
    case "$_SW_WRAPPERS" in *" $_sw_b "*) return 0 ;; esac
    return 1
}

# sw_wrapper_options <v|f> <wrapper> -- prints the wrapper's value-taking (v) or flag (f) options, space-separated
sw_wrapper_options() {
    case "$1:$2" in
        v:env) printf '%s' "$_SW_OPTV_env" ;;       f:env) printf '%s' "$_SW_OPTF_env" ;;
        v:exec) printf '%s' "$_SW_OPTV_exec" ;;     f:exec) printf '%s' "$_SW_OPTF_exec" ;;
        v:nice) printf '%s' "$_SW_OPTV_nice" ;;     f:nice) printf '%s' "$_SW_OPTF_nice" ;;
        v:timeout) printf '%s' "$_SW_OPTV_timeout" ;; f:timeout) printf '%s' "$_SW_OPTF_timeout" ;;
        v:stdbuf) printf '%s' "$_SW_OPTV_stdbuf" ;; f:stdbuf) printf '%s' "$_SW_OPTF_stdbuf" ;;
        v:sudo) printf '%s' "$_SW_OPTV_sudo" ;;     f:sudo) printf '%s' "$_SW_OPTF_sudo" ;;
        v:command) printf '%s' "$_SW_OPTV_command" ;; f:command) printf '%s' "$_SW_OPTF_command" ;;
        v:time) printf '%s' "$_SW_OPTV_time" ;;     f:time) printf '%s' "$_SW_OPTF_time" ;;
        v:nohup) printf '%s' "$_SW_OPTV_nohup" ;;   f:nohup) printf '%s' "$_SW_OPTF_nohup" ;;
        v:builtin) printf '%s' "$_SW_OPTV_builtin" ;; f:builtin) printf '%s' "$_SW_OPTF_builtin" ;;
        v:ionice) printf '%s' "$_SW_OPTV_ionice" ;; f:ionice) printf '%s' "$_SW_OPTF_ionice" ;;
        v:chrt) printf '%s' "$_SW_OPTV_chrt" ;;     f:chrt) printf '%s' "$_SW_OPTF_chrt" ;;
        v:taskset) printf '%s' "$_SW_OPTV_taskset" ;; f:taskset) printf '%s' "$_SW_OPTF_taskset" ;;
        *) return 1 ;;
    esac
}

# sw_wrapper_positionals <wrapper> -- the number of words a wrapper takes, after its options, before the command word (`timeout` DURATION,
# `chrt` PRIORITY, `taskset` MASK; 0 for the others).
sw_wrapper_positionals() {
    _sw_base "$1" || { echo 0; return; }
    case "$_sw_b" in timeout|chrt|taskset) echo 1 ;; *) echo 0 ;; esac
}

# sw_wrapper_takes_value <wrapper> <option> -- rc 0: the option's value is the NEXT word; rc 1: it takes none, or has its value glued on
# (`-n5`, `--unset=X`, a cluster like `-i0`); rc 2: the option is unknown to the table, or makes the wrapper not run the next word as a
# command (`sudo -s`, `env -S`, `ionice -p`): callers fail closed on 2. A cluster of one-letter options is read as getopt reads it.
sw_wrapper_takes_value() {
    local w o v f cl l rest
    _sw_base "$1" || return 2
    w="$_sw_b"; o="$2"
    case "$_SW_WRAPPERS" in *" $w "*) ;; *) return 2 ;; esac
    v=$(sw_wrapper_options v "$w"); f=$(sw_wrapper_options f "$w")
    case "$o" in
        --) return 1 ;;
        -) [ "$w" = env ] && return 1; return 2 ;;
    esac
    # the options that make the wrapper run something else than the next word
    case "$w:$o" in
        env:-S*|env:--split-string*|sudo:-s|sudo:-i|sudo:-l|sudo:-e|sudo:-K|sudo:-v|sudo:-V|sudo:--*shell*|sudo:--login|sudo:--list|sudo:--edit) return 2 ;;
        ionice:-p|ionice:-P|ionice:-u|ionice:-p*|ionice:-P*|ionice:-u*|chrt:-p|chrt:-p*|taskset:-p|taskset:-p*) return 2 ;;
        command:-v|command:-V|command:-v*|command:-V*) return 2 ;;
    esac
    case "$v" in *" $o "*) return 0 ;; esac
    case "$f" in *" $o "*) return 1 ;; esac
    case "$o" in
        --*=*)
            case "$v" in *" ${o%%=*} "*) return 1 ;; esac
            case "$f" in *" ${o%%=*} "*) return 1 ;; esac
            case "$w:${o%%=*}" in sudo:--preserve-env) return 1 ;; esac
            return 2 ;;
        --*) case "$w:$o" in sudo:--preserve-env) return 1 ;; esac; return 2 ;;
    esac
    case "$w:$o" in
        sudo:--preserve-env) return 1 ;;
        nice:-[0-9]*) return 1 ;;
    esac
    # a cluster of short options (-iP, -n5, -s9): getopt order
    case "$o" in
        -[A-Za-z0-9]*)
            cl="${o#-}"
            while [ -n "$cl" ]; do
                l="${cl%"${cl#?}"}"; cl="${cl#?}"
                case "$v" in
                    *" -$l "*) [ -n "$cl" ] && return 1; return 0 ;;
                esac
                case "$f" in *" -$l "*) continue ;; esac
                return 2
            done
            return 1 ;;
    esac
    return 2
}

# sw_is_data_command <word> -- rc 0 for a command that only reads its arguments as data (never runs them). Bare words only: `./echo` and
# `/bin/echo` may be anything.
sw_is_data_command() {
    case "$1" in "") return 1 ;; esac
    case "$1" in */*) return 1 ;; esac
    case "$_SW_DATA" in *" $1 "*) return 0 ;; esac
    return 1
}

# sw_runner_by_args <command word> [argument...] -- rc 0, printing the word, when the command runs another command by one
# of its arguments (`find . -exec ...`): the word is a conditional runner and a runner predicate is among the arguments
sw_runner_by_args() {
    local w="$1" a
    shift
    _sw_base "$w" || return 1
    case "$_SW_COND_RUNNERS" in *" $_sw_b "*) ;; *) return 1 ;; esac
    for a in "$@"; do
        case "$_SW_COND_RUNNER_ARGS" in *" $a "*) printf '%s' "$_sw_b"; return 0 ;; esac
    done
    return 1
}

# sw_is_cond_runner <word> -- rc 0 for a conditional runner (find); sets _sw_b
sw_is_cond_runner() {
    case "$1" in "") return 1 ;; esac
    _sw_base "$1" || return 1
    case "$_SW_COND_RUNNERS" in *" $_sw_b "*) return 0 ;; esac
    return 1
}

sw_shell_run_kinds() { printf '%s' "$_SW_RUN_KINDS"; }

# _sw_run_shell <args...> -- a shell word's arguments: sets _sw_shell_idx to the index of the -c string (0 for none)
# and _sw_shell_operand to 1 when a script file or -c string was found; rc 0 when there is a -c string
_sw_run_shell() {
    local i=0 a cseen=0 sseen=0 skip=0 stringidx=0 endopts=0
    _sw_shell_operand=0; _sw_shell_reads=0; _sw_shell_strip=""
    for a in "$@"; do
        i=$((i + 1))
        if [ "$skip" -eq 1 ]; then skip=0; continue; fi
        if [ "$endopts" -eq 0 ] && [ "$_sw_shell_fish" -eq 1 ]; then
            # fish takes its string glued too: --command=V and -cV
            case "$a" in
                --command=*) cseen=1; stringidx="$i"; _sw_shell_operand=1; _sw_shell_strip="--command="; break ;;
                -c?*) cseen=1; stringidx="$i"; _sw_shell_operand=1; _sw_shell_strip="-c"; break ;;
            esac
        fi
        if [ "$endopts" -eq 0 ]; then
            case "$a" in
                --) endopts=1; continue ;;   # ends the options; it is no operand
                -o|+o|-O|+O|--rcfile|--init-file) skip=1; continue ;;
                --command) cseen=1; continue ;;
                -[A-Za-z]*)
                    case "${a#-}" in *[!A-Za-z]*) continue ;; esac
                    case "${a#-}" in *c*) cseen=1 ;; esac
                    case "${a#-}" in *s*) sseen=1 ;; esac
                    continue ;;
                -*|+*) continue ;;
            esac
        fi
        # the first operand: the -c string, or a script file (with -s, the first positional parameter)
        _sw_shell_operand=1
        [ "$cseen" -eq 1 ] && stringidx="$i"
        break
    done
    # bash reads its program from stdin when it has no -c string and no script file, or when -s says the operands
    # are positional parameters
    if [ "$cseen" -eq 0 ] && { [ "$_sw_shell_operand" -eq 0 ] || [ "$sseen" -eq 1 ]; }; then _sw_shell_reads=1; fi
    _sw_shell_idx="$stringidx"
    [ "$stringidx" -gt 0 ]
}

# _sw_git_cfgkind <name> -- the kind of a `-c name=value` whose value a program runs, or rc 1
_sw_git_cfgkind() {
    local n
    n=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$n" in
        alias.*) echo git-alias ;;
        core.pager|pager.*) echo git-pager ;;
        core.editor|sequence.editor|core.sshcommand|core.fsmonitor|diff.external|core.askpass|gpg.program|gpg.*.program|credential.helper|credential.*.helper|ssh.variant|merge.*.driver|diff.*.textconv|diff.*.command|filter.*.clean|filter.*.smudge|filter.*.process|difftool.*.cmd|mergetool.*.cmd) echo git-config-cmd ;;
        *) return 1 ;;
    esac
}

# _sw_gh_fieldkind <value of a gh api -f/-F field> -- prints gh-graphql for a query naming a PR mutation, gh-graphql-opaque
# for a query read from a file or built by an expansion (query=@f, query="$Q", query=`...`), else nothing
_sw_gh_fieldkind() {
    local t n
    case "$1" in
        *mergePullRequest*|*enablePullRequestAutoMerge*|*enqueuePullRequest*|*createPullRequest*|*disablePullRequestAutoMerge*) echo gh-graphql; return ;;
        *=@*) echo gh-graphql-opaque; return ;;
    esac
    # an expansion anywhere in a field whose name is query (or is itself built or quoted into shape): the quotes are
    # taken out first, wherever they sit (`"query=$Q"`, `q"uery"=$Q`, `=query="$Q"` of a glued -f=)
    case "$1" in
        *'$'*|*'`'*)
            t=$(printf '%s' "$1" | tr -d "\"'"); t="${t#=}"; n="${t%%=*}"
            case "$n" in query|*'$'*|*'`'*) echo gh-graphql-opaque ;; esac ;;
    esac
}

# sw_shell_run_form [--stdin] <command word> [argument...] -- prints one `<index><TAB><kind>` line (index: the 1-based argument that is itself a
# command, or 0 for the command's own stdin) per shell-run form the command carries; rc 0 when it printed any. `--stdin`: the command's stdin is
# fed, so a shell with no -c and no script file (or with -s) runs what it reads. Kinds: see sw_shell_run_kinds. Arguments of unknown value are not matched.
# shellcheck disable=SC2034 # gql and ei are reset with the per-command state; nothing reads them
sw_shell_run_form() {
    local stdin=0 cw b i a sub phase skip want out="" k endpoint="" ei=0 gql=0 prev=""
    if [ "${1:-}" = "--stdin" ]; then stdin=1; shift; fi
    cw="${1:-}"; [ $# -gt 0 ] && shift
    [ -n "$cw" ] || return 1
    b="${cw##*/}"
    out=""
    k=other
    case "$_SW_SHELLS" in *" $b "*) k=shell ;; esac
    case "$k:$b" in
        shell:*)
            _sw_shell_fish=0; [ "$b" = fish ] && _sw_shell_fish=1
            _sw_run_shell "$@" && out="$out$_sw_shell_idx	sh-c	$_sw_shell_strip
"
            # stdin fed (a pipe, a heredoc, a herestring or a file) and no -c string or script file (or -s): the shell runs
            # what it reads
            if [ "$stdin" -eq 1 ] && [ "$_sw_shell_reads" -eq 1 ]; then out="${out}0	stdin
"; fi ;;
        *:trap)
            # trap [-p|-l] ACTION SIGNAL...: ACTION is the first operand, a command unless it is - or a signal number
            i=0; skip=0
            for a in "$@"; do
                i=$((i + 1))
                case "$a" in -p|-l|--) continue ;; esac
                case "$a" in
                    -|"") ;;
                    *[!0-9]*) out="$out$i	trap
" ;;
                esac
                break
            done ;;
        *:eval)
            i=0
            for a in "$@"; do i=$((i + 1)); out="$out$i	eval
"; done ;;
        *:git)
            sub=""; phase=g; i=0; skip=0; want=""
            for a in "$@"; do
                i=$((i + 1))
                if [ -n "$want" ]; then
                    case "$want" in
                        cfg) k=$(_sw_git_cfgkind "${a%%=*}") && case "$a" in *=*) case "$k:${a#*=}" in git-alias:!*|git-pager:*|git-config-cmd:*) out="$out$i	$k
" ;; esac ;; esac ;;
                        cfgenv) k=$(_sw_git_cfgkind "${a%%=*}") && out="$out$i	git-config-env
" ;;
                        exec) out="$out$i	git-exec
" ;;
                        filter) out="$out$i	git-filter
" ;;
                        transport) out="$out$i	git-transport
" ;;
                        bisect) out="$out$i	git-bisect-run
" ;;
                        foreach) case "$a" in --recursive|--quiet|-q) continue ;; esac; out="$out$i	git-submodule-foreach
" ;;
                    esac
                    want=""; continue
                fi
                if [ "$skip" -eq 1 ]; then skip=0; continue; fi
                if [ "$phase" = g ]; then
                    case "$a" in
                        -c) want=cfg; continue ;;
                        -c?*) a="${a#-c}"; k=$(_sw_git_cfgkind "${a%%=*}") && case "$a" in *=*) case "$k:${a#*=}" in git-alias:!*|git-pager:*|git-config-cmd:*) out="$out$i	$k
" ;; esac ;; esac; continue ;;
                        --config-env) want=cfgenv; continue ;;
                        --config-env=*) a="${a#--config-env=}"; k=$(_sw_git_cfgkind "${a%%=*}") && out="$out$i	git-config-env
"; continue ;;
                        -C|--git-dir|--work-tree|--namespace|--super-prefix|--attr-source|--exec-path-dir) skip=1; continue ;;
                        -*) continue ;;
                    esac
                    sub="$a"; phase=s; continue
                fi
                # after the subcommand
                # shellcheck disable=SC2209 # exec is a word value here, not the command
                case "$a" in
                    --upload-pack|--receive-pack) want=transport; continue ;;
                    --upload-pack=*|--receive-pack=*) out="$out$i	git-transport
"; continue ;;
                    --exec=*) case "$sub" in rebase) out="$out$i	git-exec
" ;; *) out="$out$i	git-transport
" ;; esac; continue ;;
                    --exec) case "$sub" in rebase) want=exec ;; *) want=transport ;; esac; continue ;;
                    --extcmd) want=exec; continue ;;
                    --extcmd=*) out="$out$i	git-exec
"; continue ;;
                esac
                # shellcheck disable=SC2209 # exec is a word value here, not the command
                case "$sub" in
                    rebase)
                        case "$a" in
                            -x) want=exec ;;
                            -x?*) out="$out$i	git-exec
" ;;
                        esac ;;
                    clone)
                        case "$a" in
                            -u) want=transport ;;
                            -u?*) case "$a" in --*) ;; *) out="$out$i	git-transport
" ;; esac ;;
                        esac ;;
                    difftool)
                        case "$a" in -x) want=exec ;; esac ;;
                    filter-branch)
                        case "$a" in
                            --env-filter|--tree-filter|--index-filter|--parent-filter|--msg-filter|--commit-filter|--tag-name-filter|--setup) want=filter ;;
                        esac ;;
                    bisect)
                        [ "$a" = run ] && want=bisect ;;
                    submodule)
                        [ "$a" = foreach ] && want=foreach ;;
                esac
            done ;;
        *:gh)
            sub=""; i=0; skip=0; gql=0; endpoint=""; ei=0
            for a in "$@"; do
                i=$((i + 1))
                if [ "$skip" -eq 1 ]; then
                    skip=0
                    case "$prev" in
                        -f|-F|--field|--raw-field)
                            k=$(_sw_gh_fieldkind "$a"); [ -n "$k" ] && out="$out$i	$k
" ;;
                    esac
                    continue
                fi
                if [ -z "$sub" ]; then
                    case "$a" in
                        -*) continue ;;
                    esac
                    sub="$a"; [ "$sub" = api ] || break
                    continue
                fi
                case "$a" in
                    -f?*|-F?*|--field=*|--raw-field=*)
                        case "$a" in --*) k="${a#*=}" ;; *) k="${a#-?}" ;; esac
                        k=$(_sw_gh_fieldkind "$k"); [ -n "$k" ] && out="$out$i	$k
"
                        continue ;;
                    -f|-F|--field|--raw-field|-X|--method|-H|--header|-q|--jq|-t|--template|--hostname|--cache|-p|--preview)
                        prev="$a"; skip=1; continue ;;
                    --input|--input=*) out="$out$i	gh-graphql-opaque
"; continue ;;
                    -*) continue ;;
                esac
                [ -n "$endpoint" ] && continue
                endpoint="$a"; ei="$i"
                case "$a" in
                    graphql|/graphql) ;;
                    *'$'*|*'`'*|'{'*) out="$out$i	gh-api-opaque
" ;;
                    *) k="${a%%\?*}"; k="${k#/}"; k="${k%/}"
                       case "$k" in
                           */pulls) out="$out$i	gh-rest-create
" ;;
                           */pulls/*/merge) out="$out$i	gh-rest-merge
" ;;
                       esac ;;
                esac
            done ;;
    esac
    [ -n "$out" ] || return 1
    printf '%s' "$out"
    return 0
}
