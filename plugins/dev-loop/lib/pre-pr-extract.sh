#!/bin/bash
# pre-pr-extract.sh -- the REST create reader of hooks/check-pre-pr.sh, sourced by it at top level.
# Contract: defines functions and _CPP_* patterns only; sourcing it only defines functions and constants, and it needs the hooks
# lexer helpers (_cpp_*) and _ch_* state, which exist by the time any function here is called.

# --- REST create reader --------------------------------------------------------------------------------------
# A `gh api` call that POSTs to repos/<o>/<r>/pulls opens a PR with no gh pr create in it. It is read from the
# LEXER's words (shell-words.awk: quotes followed, so a `(`, `;`, `&`, `|` or newline inside a quoted field value is
# part of the value, never the end of the call), one simple command at a time:
#   _cpp_api_reset            -- before a command (or a string) is read: clears the per-command counts
#   _cpp_api_word <a> <v>     -- one w record of the current simple command
#   _cpp_api_end              -- at each o record: judges the simple command just read
# A simple command holds a REST create when it has a word gh (its basename; quotes removed), then gh's own flags,
# then api, and among api's words an endpoint repos/<o>/<r>/pulls (a leading `/`, a URL, a `?query`, a trailing
# `/` allowed; `{owner}`/`{repo}` placeholders are words like any other; never pulls/<n>/...) with the method POST:
# the last -X / --method value (`-X POST`, `-XPOST`, `-X=POST`, `--method POST`, `--method=POST`; a leading `=`
# is dropped), or no method and a field (-f, -F, --field, --raw-field, glued or not) or --input,
# which gh sends as a POST. A method that is not a literal word counts as POST (fail closed).
# Where the gh stands decides what the create is:
#   - in command position (behind assignments, keywords and the listed wrappers env command exec nohup time sudo
#     nice stdbuf timeout with their flags, as devloop_cmd_runs_gh_pr reads them): a top-level REST create
#     (_ca_ncmd), whose head= and base= field values are copied out (_ca_head, _ca_base, _ca_rbad) only on that
#     hit (the values of a call that is no create never leak into a later one);
#   - behind any other word (xargs, find -exec, ionice, flock, an unknown program):
#     a create this gate cannot place (_ca_nment), unless that word is a data-only command (_cpp_data_cw: `echo gh
#     api -X POST repos/o/r/pulls` is text).
# The head or base cannot be told (_ca_rbad) for --input (the fields come from a file), a head= or base= value that
# is not a literal (an expansion, a backslash, -F head=@file), and a repeated head= or base= (gh sends the last of a
# repeated plain field), and a short-flag cluster carrying a field (`-ifhead=x`).
# _cpp_api_str <text> -- rc 0 when text a shell runs (a -c / eval string, a string piped into a shell, a heredoc
# body fed to one) holds a REST create in any position but behind a data-only command; read in a subshell, so the
# caller's _ca_* state is kept. A text the lexer cannot read is taken to hold one (it is only asked because its
# words name gh, api and pulls). A string nested in the string (another -c / eval string, a pipe into a shell) and a
# $( ) or backquote in it are read again the same way, on the command's one 64-fork budget.
# _cpp_api_str <text> body: a heredoc body; one the lexer cannot read goes to _cpp_api_lines.
# _cpp_api_str <text> line: one body line; rc 2 (not 0) when the lexer cannot read it, so the caller can try its slice.
_cpp_api_reset() { _ca_ncmd=0; _ca_nment=0; _ca_head=""; _ca_base=""; _ca_rbad=""; _cpp_api_seg; }
_cpp_api_seg() {
    _ca_st=0; _ca_pre=0; _ca_cw=""; _ca_wr=0; _ca_cmdpos=0; _ca_gv=0; _ca_exp=""
    _ca_ep=0; _ca_epx=0; _ca_npos=0; _ca_meth=""; _ca_par=0; _ca_nh=0; _ca_nb=0; _ca_h=""; _ca_b=""; _ca_bad=""
}
# _cpp_api_field <kind> <rough value> <raw> -- one field (`name=value`) of a gh api call
_cpp_api_field() {
    case "$2" in
        head=*|base=*)
            case "$1:$3" in X:*\$*|X:*\`*|X:*\\*) _ca_bad="a head= or base= field is not a literal value, so it cannot be told"; return 0 ;; esac ;;
        *) return 0 ;;
    esac
    case "$2" in
        head=*) _ca_nh=$((_ca_nh + 1)); _ca_h="${2#head=}" ;;
        base=*) _ca_nb=$((_ca_nb + 1)); _ca_b="${2#base=}" ;;
    esac
}
_cpp_api_word() {
    local r="$2" ct cp cc cr
    # shellcheck disable=SC2154 # _cpp_dl1, defined by the sourcing hook, sets _cpp_d1
    case "$1" in
        L|S) ;;
        *) _cpp_unesc "$2" || _cpp_u="?"; _cpp_dl1 "'" "$_cpp_u"; _cpp_dl1 '"' "$_cpp_d1"; r=$_cpp_d1 ;;
    esac
    case "$_ca_st" in
        0)
            # shellcheck disable=SC2154 # _cpp_bn sets _cpp_bns; it lives in the hook that sources this file
            if [ "$1" != A ] && { _cpp_bn "$r"; [ "$_cpp_bns" = gh ]; }; then
                _ca_st=1; _ca_gv=0; if [ "$_ca_pre" -eq 0 ]; then _ca_cmdpos=1; else _ca_cmdpos=0; fi
                return 0
            fi
            [ "$_ca_pre" -eq 0 ] || return 0
            [ "$1" != A ] || return 0
            case "$r" in
                if|then|elif|else|while|until|do|coproc|!|\{) return 0 ;;
                env|command|exec|nohup|time|sudo|nice|stdbuf) _ca_wr=1; return 0 ;;
                timeout) _ca_wr=3; return 0 ;;
            esac
            if [ "$_ca_wr" -ge 1 ]; then
                case "$r" in
                    -*=*) [ "$_ca_wr" -eq 3 ] || _ca_wr=1; return 0 ;;
                    -*) [ "$_ca_wr" -eq 3 ] || _ca_wr=2; return 0 ;;
                esac
                case "$_ca_wr" in 2|3) _ca_wr=1; return 0 ;; esac
            fi
            _ca_pre=1; _cpp_bn "$r"; _ca_cw="$_cpp_bns" ;;
        1)
            # gh's own flags before api (`gh -R o/r api ...`); any other word is another subcommand
            if [ "$r" = api ]; then _ca_st=2; return 0; fi
            case "$r" in
                -*=*) _ca_gv=0 ;;
                -*) _ca_gv=1 ;;
                *) if [ "$_ca_gv" -eq 1 ]; then _ca_gv=0; else _ca_st=9; fi ;;
            esac ;;
        2)
            if [ -n "$_ca_exp" ]; then
                case "$_ca_exp" in
                    meth) case "$1" in L|S) _ca_meth="${r#=}" ;; *) _ca_meth="?" ;; esac ;;
                    field) _cpp_api_field "$1" "$r" "$2" ;;
                esac
                _ca_exp=""; return 0
            fi
            case "$r" in
                -X|--method) _ca_exp=meth ;;
                -X*) case "$1" in L|S) _ca_meth="${r#-X}"; _ca_meth="${_ca_meth#=}" ;; *) _ca_meth="?" ;; esac ;;
                --method=*) case "$1" in L|S) _ca_meth="${r#--method=}"; _ca_meth="${_ca_meth#=}" ;; *) _ca_meth="?" ;; esac ;;
                # (--input takes the next word, the file, as its value: never the endpoint)
                --input) _ca_par=1; _ca_exp=skip; _ca_bad="gh api reads the request body from --input, so its head cannot be told" ;;
                --input=*) _ca_par=1; _ca_bad="gh api reads the request body from --input, so its head cannot be told" ;;
                -f|-F|--field|--raw-field) _ca_par=1; _ca_exp=field ;;
                --field=*|--raw-field=*) _ca_par=1; _cpp_api_field "$1" "${r#*=}" "$2" ;;
                -f*|-F*) _ca_par=1; r="${r#-?}"; _cpp_api_field "$1" "${r#=}" "$2" ;;
                # (a shorthand cluster whose later letter is f or F, `-ifhead=x`, is -i then -f with the rest
                # as the field: not read, so the head cannot be told -- fail closed. A word led by a letter that takes a
                # value, `-Hfoo`, `-qf`, `-XGET`, holds its value, not a cluster)
                # (a short-flag cluster is read as pflag reads it, from the LEFT: the letters before the
                # first value-taking one (X H q t p f F) are booleans; that letter takes the rest of the cluster as its
                # glued value when anything follows it (`-iqX` is -i, then -q with the value X), and the next word only
                # when it is the last letter (`-iX POST`, `-iH 'Accept: x'`, `-iF head=x`). X reads the method, H q t p
                # skip their value, f F read a field -- a glued field (`-ifhead=x`) is not read: fail closed. So a value
                # word never becomes the endpoint, and an endpoint is never taken for a value)
                -[!-fFXHqtp]*[XHqtpfF]*)
                    ct="${r#-}"; cp="${ct%%[XHqtpfF]*}"; cc="${ct:${#cp}:1}"; cr="${ct:$((${#cp} + 1))}"
                    case "$cp" in
                        *[!A-Za-z]*) case "${r%%=*}" in -[A-Za-z]*[fF]*) _ca_par=1; _ca_bad="a short-flag cluster ($r) carries a field, so the head cannot be told; write -f head=<branch> on its own" ;; esac ;;
                        *)
                            case "$cc:$cr" in
                                X:) _ca_exp=meth ;;
                                X:*) case "$1" in L|S) _ca_meth="${cr#=}" ;; *) _ca_meth="?" ;; esac ;;
                                [Hqtp]:) _ca_exp=skip ;;
                                [Hqtp]:*) ;;
                                [fF]:) _ca_par=1; _ca_exp=field ;;
                                [fF]:*) _ca_par=1; _ca_bad="a short-flag cluster ($r) carries a field, so the head cannot be told; write -f head=<branch> on its own" ;;
                            esac ;;
                    esac ;;
                -q|--jq|-t|--template|-H|--header|-p|--preview|--hostname|--cache) _ca_exp=skip ;;
                -*) ;;
                *)
                    # (only the FIRST positional word is read for an expanded endpoint -- gh api takes one; a
                    # later word, such as a value this reader does not know takes one, is not. A literal
                    # repos/<o>/<r>/pulls in ANY positional word still counts, so a value word read as positional 1 cannot
                    # hide the real endpoint)
                    _ca_npos=$((_ca_npos + 1))
                    r="${r%%\?*}"; r="${r%/}"
                    # (an endpoint that is an expansion and could be repos/<o>/<r>/pulls -- `gh api "$EP"`,
                    # `"$BASE/pulls"`, `repos/o/r/$KIND`, `repos/$R/pulls` (_cpp_api_epx) -- with a POST, or a field and no
                    # other method, is a REST create whose endpoint cannot be told, fail closed)
                    case "$_ca_npos:$1:$r" in
                        1:X:*\$*|1:X:*\`*) _cpp_api_epx "$r" && _ca_epx=1 ;;
                    esac
                    case "$r" in
                        repos/*/*/pulls|/repos/*/*/pulls|http*://*/repos/*/*/pulls)
                            r="${r#*repos/}"; case "$r" in */*/*/*) ;; *) _ca_ep=1 ;; esac ;;
                    esac ;;
            esac ;;
    esac
    return 0
}
# _cpp_api_epx <endpoint text, quotes removed, holding an expansion> -- rc 0 when the endpoint could be repos/<o>/<r>/pulls
# (`gh api "repos/$R/statuses/$SHA" -f state=success` is no create). It could when
# it holds no literal `repos/` at all (`$EP`, `$BASE/$X`), or when after `repos/` there are at most three segments, the
# last an expansion or pulls, and no literal segment but that last one follows an expansion (an expansion may hold
# several segments: `repos/$R/pulls` could be pulls, `repos/$R/statuses/$SHA` and `repos/o/r/statuses/$SHA` cannot).
_cpp_api_epx() {
    local t="$1" seg n=0 sawx=0 last
    case "$t" in *repos/*) ;; *) return 0 ;; esac
    t="${t#*repos/}"
    last="${t##*/}"
    case "$last" in *\$*|*\`*|pulls) ;; *) return 1 ;; esac
    while :; do
        seg="${t%%/*}"; n=$((n + 1))
        [ "$n" -le 3 ] || return 1
        case "$seg" in
            *\$*|*\`*) sawx=1 ;;
            *) [ "$sawx" -eq 0 ] || [ "$t" = "$seg" ] || return 1 ;;
        esac
        [ "$t" != "$seg" ] || break
        t="${t#*/}"
    done
    return 0
}
_cpp_api_end() {
    if [ "$_ca_st" -eq 2 ] && { [ "$_ca_ep" -eq 1 ] || [ "$_ca_epx" -eq 1 ]; }; then
        case "$_ca_meth" in
            [Pp][Oo][Ss][Tt]|\?) _ca_hit=1 ;;
            '') _ca_hit=$_ca_par ;;
            *) _ca_hit=0 ;;
        esac
        if [ "$_ca_hit" -eq 1 ]; then
            [ "$_ca_ep" -eq 1 ] || _ca_bad="the gh api endpoint is an expansion, so whether the call opens a pull request, and its head, cannot be told; write the endpoint as a literal repos/<o>/<r>/pulls"
            [ "$_ca_nh" -le 1 ] || _ca_bad="the head field is given $_ca_nh times (gh sends the last), so the head cannot be told"
            [ "$_ca_nb" -le 1 ] || _ca_bad="the base field is given $_ca_nb times (gh sends the last), so the base cannot be told"
            case "$_ca_h:$_ca_b" in
                @*|*:@*) _ca_bad="a head or base field is read from a file (-F head=@file), so it cannot be told" ;;
                *[\$\`\\\"\'\(\)\{\}\*\?\[]*) _ca_bad="a head= or base= field is not a literal value, so it cannot be told" ;;
            esac
            if [ "$_ca_cmdpos" -eq 1 ]; then
                _ca_ncmd=$((_ca_ncmd + 1)); _ca_head="$_ca_h"; _ca_base="$_ca_b"; [ -z "$_ca_bad" ] || _ca_rbad="$_ca_bad"
            elif ! _cpp_data_cw "$_ca_cw"; then
                _ca_nment=$((_ca_nment + 1))
            fi
        fi
    fi
    _cpp_api_seg
}
# _cpp_api_body <body> -- rc 0 when a heredoc body strip_data_heredocs kept (fed to a shell or interpreter, or kept
# for another reason, `cat > f.sh <<'EOF'`) holds a REST create: read by _cpp_api_str in body mode, one fork on the
# command's 64 budget.
_cpp_api_body() {
    _ch_forks=$((${_ch_forks:-0} + 1))
    [ "$_ch_forks" -le 64 ] || { _ch_capped=1; return 0; }
    _cpp_api_str "$1" body
}
# _cpp_api_lines <body> -- the body-mode fallback for a body the lexer cannot read as a whole (a function definition, a
# case statement). Backslash-newlines are joined first (`gh api \<NL>repos/o/r/pulls`). The body holds a create when
# EITHER reading finds one (the union rule, as on):
#   (a) each line whose words name gh, api and pulls (devloop_cmd_mentions_gh_api_pulls), a comment line excepted, read
#       whole by _cpp_api_str in line mode after a leading case-arm pattern (one word, or |-joined words, with no blank
#       and none of ( ) " ' ` $ \ ; & | < >, then `)`) and a trailing `;;` are dropped -- a $( ) or backquote span judged
#       by its method, echo text as data; a line it cannot read finds nothing here;
#   (b) a quote-blind stretch test over every `gh ... api` in the body, comment lines included (a quote
#       opened on one line and closed on another makes per-line quote and comment state wrong). A stretch runs from its
#       gh to the first blank-preceded | || && ; > or <, the next word gh, or the end of the line, so a later command's
#       flag (`| grep -F main`, `&& rm -f x`, `| cut -f 1`) is not a field of the call. It is a create when it names
#       pulls and either the rest of its line has a POST method (-X POST, -XPOST, -X=POST, --method POST, --method=POST,
#       any case) or the stretch has a field or input (-f, -F, --field, --raw-field, --input, a glued -fx=) and no GET
#       method.
# (b) reads no quotes, so text the shell never runs is judged too: in a body the lexer cannot read, an echoed or printf'd
# REST create, a `#` comment that spells one, and a non-GET field call on any .../pulls/... path (a PATCH of a PR, a
# comment POST) are refused (accepted fail-closed residuals). A GET (`n=$(gh api .../pulls --jq length)`, a for loop, a
# case-arm GET, `gh api .../pulls --jq ... | grep -F x`) passes both. First a quote-state pass
# (_cpp_qscan) over the body; a flagged line that starts inside a quote opened on an earlier line, or whose quote state
# at its end differs from its start, cannot be read by either reading: rc 3 (fail closed). rc 0: a create.
# the quote-blind POST and field tests of a gh api call
_CPP_APOST='(^|[[:space:]])(-X|--method)([[:space:]]+|=)?["'"'"']?[Pp][Oo][Ss][Tt]([^A-Za-z]|$)'
_CPP_AFLD='(^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]=]|$)|(^|[[:space:]])-[fF][^[:space:]]*='
# _cpp_qscan <line> -- the quote-state pass: advances _cq (the quote open at the line's start:
# empty, ' or ") over one line -- single quotes, double quotes, a backslash outside single quotes (it escapes the next
# character), and a `#` that starts a word outside quotes (the rest of the line is a comment). No lexing beyond that.
_cpp_qscan() {
    local LC_ALL=C
    local s="$1" n i=0 c p=" "
    n=${#s}
    while [ "$i" -lt "$n" ]; do
        c="${s:$i:1}"
        case "$_cq" in
            \') [ "$c" != "'" ] || _cq="" ;;
            \") case "$c" in \\) i=$((i + 1)) ;; \") _cq="" ;; esac ;;
            *)
                case "$c" in
                    \\) i=$((i + 1)) ;;
                    \'|\") _cq="$c" ;;
                    \#) case "$p" in [[:space:]]|\;|\&|\||\(|\)) return 0 ;; esac ;;
                esac ;;
        esac
        p="$c"; i=$((i + 1))
    done
}
_cpp_api_lines() {
    local body line l rest s t r q0 _cq="" bnl='\
'
    local re_arm='^[[:space:]]*[^][:space:]()"'"'"'`$\;&|<>[]+(\|[^][:space:]()"'"'"'`$\;&|<>[]+)*\)(.*)$'
    local re_gh='(^|[^A-Za-z0-9_.-])(([^[:space:]]*/)?gh([[:space:]]+-[^[:space:]]*([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+api([^A-Za-z0-9_.-].*)?)$'
    local re_post="$_CPP_APOST"
    local re_get='(^|[[:space:]])(-X|--method)([[:space:]]+|=)?["'"'"']?[Gg][Ee][Tt]([^A-Za-z]|$)'
    local re_fld="$_CPP_AFLD"
    body=${1//"$bnl"/}
    while IFS= read -r line; do
        # the quote state at the line's start and end: a line that runs gh api on pulls inside a quote
        # opened on an earlier line, or across a quote that opens or closes at its boundary, cannot be read: rc 3
        q0="$_cq"
        case "$line" in *[\'\"\\#]*) _cpp_qscan "$line" ;; esac
        devloop_cmd_mentions_gh_api_pulls "$line" || continue
        if [ -n "$q0" ] || [ "$_cq" != "$q0" ]; then return 3; fi
        # (b) every gh ... api stretch on the line, comments included
        rest="$line"
        while [[ "$rest" =~ $re_gh ]]; do
            s="${BASH_REMATCH[2]}"
            t="${s#*gh}"                       # after this gh: where the next one is looked for
            r="$t"
            r="${r%%[[:space:]]|*}"; r="${r%%[[:space:]]&&*}"; r="${r%%[[:space:]];*}"
            r="${r%%[[:space:]]>*}"; r="${r%%[[:space:]]<*}"
            r="${r%%[!A-Za-z0-9_.-]gh[!A-Za-z0-9_.-]*}"; r="${r%%[!A-Za-z0-9_.-]gh}"
            case "$r" in
                *pulls*)
                    [[ "$t" =~ $re_post ]] && return 0
                    if [[ "$r" =~ $re_fld ]] && ! [[ "$r" =~ $re_get ]]; then return 0; fi ;;
            esac
            rest="$t"
        done
        # (a) the whole line, a comment line excepted
        l="${line#"${line%%[![:space:]]*}"}"
        case "$l" in '#'*) continue ;; esac
        l="$line"
        [[ "$l" =~ $re_arm ]] && l="${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"
        l="${l%"${l##*[![:space:]]}"}"; l="${l%;;}"
        _ch_forks=$((${_ch_forks:-0} + 1))
        [ "$_ch_forks" -le 64 ] || { _ch_capped=1; return 0; }
        _cpp_api_str "$l" line; r=$?
        [ "$r" -ne 0 ] || return 0
    done <<CPPAPILEOF
$body
CPPAPILEOF
    return 1
}
_CPP_NL_E=$'\n'
_cpp_api_str() {
    # (the string's records also go through the hidden-string reader, _cpp_hid_step, so a -c / eval string
    # or a piped string NESTED in this one is handed back here through _cpp_hid_str_create -- `bash -c "bash -c 'gh api
    # ...'"` -- and a $( ) or backquote word in it is judged by _cpp_api_sub. The read runs in a command substitution
    # that hands back the fork budget it used (_ch_forks, _ch_capped: one 64-fork budget for the whole command; past it
    # a string counts as a create), so the caller's _ca_*, _cs_* and _ch_* state is kept.)
    local out
    out=$(
        f="${_ch_forks:-0}"; c="${_ch_capped:-0}"
        # (a heredoc body, $2 = body, that the lexer cannot read -- a function definition, a case statement -- is read
        # line by line by _cpp_api_lines instead of counting as a create)
        # (a lex that ran out of time, rc 3, counts as a create in every mode)
        recs=$(_jur_lex "$1" 2>/dev/null); lrc=$?
        [ "$lrc" -ne 3 ] || { echo "$f $c 0"; exit 0; }
        if [ "$lrc" -ne 0 ] || { [ "${2:-}" = body ] && case "$recs" in (*"${_CPP_NL_E}e	"*|"e	"*) true ;; (*) false ;; esac; }; then
            if [ "${2:-}" = body ]; then
                _ch_forks="$f"; _ch_capped="$c"
                _cpp_api_lines "$1"; r=$?; case "$r" in (0|3) ;; (*) r=1 ;; esac
                echo "${_ch_forks:-0} ${_ch_capped:-0} $r"
            elif [ "${2:-}" = line ]; then
                echo "$f $c 2"   # (line mode: the line cannot be read -- the caller decides)
            else
                echo "$f $c 0"
            fi
            exit 0
        fi
        _cpp_seg_reset; _cpp_hid_reset; _ch_forks="$f"; _ch_capped="$c"
        _cpp_api_reset; r=1
        while IFS=$'\t' read -r k a v; do
            _cpp_hid_step "$k" "$a" "$v"
            [ -z "$_ch_why" ] || { r=0; break; }
            case "$k" in
                (o) _cpp_api_end; [ "$((_ca_ncmd + _ca_nment))" -eq 0 ] || { r=0; break; }; _cpp_seg_reset ;;
                (w)
                    case "$a" in (A|X) if _cpp_unesc "$v" && _cpp_api_sub "$_cpp_u"; then r=0; break; fi ;; esac
                    _cpp_api_word "$a" "$v"; { [ "$_ca_st" -eq 2 ] && [ "$_ca_cmdpos" -eq 1 ]; } || _cpp_seg_step "$a" "$v" ;;
                (e) if [ "${2:-}" = line ]; then r=2; else r=0; fi; break ;;
            esac
        done <<CPPAPIEOF
$recs
CPPAPIEOF
        if [ "$r" -eq 1 ]; then _cpp_api_end; [ "$((_ca_ncmd + _ca_nment))" -eq 0 ] || r=0; fi
        echo "${_ch_forks:-0} ${_ch_capped:-0} $r"
    )
    case "$out" in
        *[!0-9\ ]*|'') return 0 ;;   # the read itself failed: fail closed
    esac
    set -- $out
    [ "$#" -eq 3 ] || return 0
    _ch_forks="$1"; _ch_capped="$2"
    return "$3"
}
# _cpp_api_sub <unescaped word> -- rc 0 when a $( ) or backquote span in the word runs a REST create. Each top-level
# span's inner text (found with quotes and escapes followed; a span nested in it is read by the recursion) is judged
# by _cpp_api_str, which reads the method and the endpoint, so `n=$(gh api repos/o/r/pulls --jq length)` is a GET and
# passes (refusing every span that names gh, api and pulls would be wrong). Fail closed: a span that is
# not closed, or one past the fork budget, counts as a create. Only a word holding a $( ) or backquote and the words
# gh, api and pulls is scanned; the scan is one pass in the C locale (byte offsets).
_cpp_api_sub() {
    case "$1" in *'$('*|*\`*) ;; *) return 1 ;; esac
    devloop_cmd_mentions_gh_api_pulls "$1" || return 1
    local LC_ALL=C
    local t="$1" n i s c q d
    n=${#t}; i=0
    while [ "$i" -lt "$n" ]; do
        c="${t:$i:1}"
        case "$c" in
            \\) i=$((i + 2)); continue ;;
            \`)
                s=$((i + 1)); i=$s
                while [ "$i" -lt "$n" ]; do
                    c="${t:$i:1}"
                    case "$c" in \\) i=$((i + 2)); continue ;; \`) break ;; esac
                    i=$((i + 1))
                done
                [ "$i" -lt "$n" ] || return 0
                _cpp_api_span "${t:$s:$((i - s))}" && return 0 ;;
            \$)
                if [ "${t:$((i + 1)):1}" = "(" ]; then
                    s=$((i + 2)); i=$s; d=1; q=""
                    while [ "$i" -lt "$n" ]; do
                        c="${t:$i:1}"
                        if [ "$q" = "'" ]; then
                            [ "$c" != "'" ] || q=""
                        elif [ "$q" = '"' ]; then
                            case "$c" in \\) i=$((i + 1)) ;; \") q="" ;; esac
                        else
                            case "$c" in
                                \\) i=$((i + 1)) ;;
                                \'|\") q="$c" ;;
                                \() d=$((d + 1)) ;;
                                \)) d=$((d - 1)); [ "$d" -gt 0 ] || break ;;
                            esac
                        fi
                        i=$((i + 1))
                    done
                    [ "$i" -lt "$n" ] || return 0
                    _cpp_api_span "${t:$s:$((i - s))}" && return 0
                fi ;;
        esac
        i=$((i + 1))
    done
    return 1
}
_cpp_api_span() {
    devloop_cmd_mentions_gh_api_pulls "$1" || return 1
    _ch_forks=$((${_ch_forks:-0} + 1))
    [ "$_ch_forks" -le 64 ] || { _ch_capped=1; return 0; }
    _cpp_api_str "$1"
}
