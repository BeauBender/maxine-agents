# shellcheck shell=bash
# lib/merge-cmd.sh -- is a Bash command a PR merge? Shared by hooks/guard-risk-tier.sh and
# hooks/post-merge-publish.sh so both detect merges the same way. SOURCED, not executed;
# bash 3.2 safe. Entry points: devloop_is_pr_merge_cmd, devloop_merge_scan, devloop_merge_pr_arg,
# devloop_merge_repo (contracts above each). Selftest: tests/check-merge-own-command.sh

# devloop_is_pr_merge_cmd <command>: rc 0 when the command is `gh pr merge ...` (at the start or
# after && || ;) or a REST `gh api .../pulls/<n>/merge`; else rc 1. Flags between gh, pr and merge
# and a `gh api graphql` merge mutation are the tokenizer's (devloop_merge_scan: DL_MERGE_OWN_BAD):
# a raw reader sees them in prose too (a heredoc PR body line, a commit message, a comment).
devloop_is_pr_merge_cmd() {
    local norm nl=$'\n'
    norm=${1//"$nl"/;}   # no fork
    # gh is the command word also when path-prefixed (/opt/homebrew/bin/gh, ./bin/gh): the
    # same reading as devloop_cmd_runs_gh_pr in command-shape.sh
    if [[ "$norm" =~ (^|\&\&|\|\||;)[[:space:]]*([^[:space:]]*/)?gh[[:space:]]+pr[[:space:]]+merge([[:space:]]|$) ]]; then
        return 0
    elif [[ "$norm" =~ gh[[:space:]]+api[[:space:]].*pulls/[0-9]+/merge ]] \
        && [[ "$norm" =~ (-X|--method)[[:space:]=]*[Pp][Uu][Tt] ]]; then
        return 0
    fi
    return 1
}

# _dml_raw_graphql_merge <text>: rc 0 when the text holds a `gh api` call whose endpoint is
# graphql (`graphql`, `graphql/`, `graphql?x=1`, or a URL whose path ends so) and that names a merge
# mutation (mergePullRequest, enablePullRequestAutoMerge, enqueuePullRequest) or reads its query from a
# file, stdin or a command substitution (query=@..., --input, query="$(cat q)", a backquote). Quotes are
# not followed. Used only on ONE quoted word (the own-command scan's quoted-text arm: `sh -c "..."`, a
# pipe into a shell); a top-level call is read by the tokenizer, _dml_api_graphql_merge.
_DML_GQL_EP_RE='gh[[:space:]]+api[[:space:]](.*[[:space:]"'"'"'/])?graphql([[:space:]"'"'"')`/?#]|$)'
_DML_GQL_MUT_RE='mergePullRequest|enablePullRequestAutoMerge|enqueuePullRequest|(^|[^A-Za-z0-9_]|-[A-Za-z]*[fF]=?)query=@|--input([[:space:]=]|$)'
_DML_GQL_QF_RE='(^|[^A-Za-z0-9_]|-[A-Za-z]*[fF]=?)query='
_DML_GQL_SUB_RE='[$][(]|`'
_dml_raw_graphql_merge() {
    [[ "$1" =~ $_DML_GQL_EP_RE ]] || return 1
    [[ "$1" =~ $_DML_GQL_MUT_RE ]] && return 0
    [[ "$1" =~ $_DML_GQL_QF_RE ]] && [[ "$1" =~ $_DML_GQL_SUB_RE ]]
}

# devloop_merge_cannot_spell <command>
#   rc 0 only when perl positively answers that no word of the command can spell a merge: no
#   "merge" (any case) even with quotes, backslashes, `$` and newlines between its letters (every
#   joint the tokenizer can close: m'e'rge, me\rge, mer\<newline>ge), and no $'...'/$"..." quoting
#   (an escape can spell any letter), and no `graphql` next to a `query=@`, an `--input`, an
#   enqueuePullRequest, or a `query=` anywhere with a `$(` or backquote anywhere (a query read from a
#   file, stdin or a command substitution, none of which spells "merge"). Each of these is
#   its own regex with no repetition next to another (`query=\S*(...)` retried \S* from
#   every `query=`, quadratic: 160 s at 480 KB), so the whole test stays linear.
#   Any doubt -- perl absent, a failed fork, other output -- is
#   rc 1, so a caller that skips the detectors on rc 0 can only skip a command none of them would
#   flag. Linear in the command: the bash char loop of devloop_shell_tokens costs ~25 us/char and
#   re-reads the whole string per char (quadratic), so a 1 MB command took minutes.
devloop_merge_cannot_spell() {
    local v
    command -v perl >/dev/null 2>&1 || return 1
    v=$(printf '%s' "$1" | perl -e 'undef $/; my $c = <STDIN>; my $j = qr/[\x27"\\\$\n]*/;
print(($c =~ /\$(?:\\\n)*[\x27"]/ || $c =~ /m${j}e${j}r${j}g${j}e/i
    || ($c =~ /graphql/i && ($c =~ /query=\@|--input|enqueuePullRequest/ || ($c =~ /query=/ && $c =~ /\$\(|`/)))) ? "maybe" : "clear")' 2>/dev/null) || return 1
    [ "$v" = "clear" ]
}

# devloop_cmd_may_move_dir <command> -- rc 0 unless perl shows that no word of <command> can change the
# directory a later part of it runs in: cd, pushd, popd or source (spelled with quotes, backslashes,
# `$`, `$NAME`/`${NAME}` or a newline between its letters too, any case), a `.` command word
# (quoted or backslashed, before a backtick or redirect, after `)`), a -C argument, --git-dir,
# --work-tree, GIT_DIR or GIT_WORK_TREE, or any $'...'/$"..." quoting. Over-inclusive by design:
# prose trips it too, and the caller then treats the command as an unprovable chain, exactly as
# the per-segment run-dir parse does (guard-risk-tier.sh). One linear pass; perl absent
# -> rc 0.
devloop_cmd_may_move_dir() {
    local v
    command -v perl >/dev/null 2>&1 || return 0
    v=$(printf '%s' "$1" | perl -e 'undef $/; my $c = <STDIN>;
my $j = qr/(?:[\x27"\\\n]|\$\{?\w*\}?)*/;
my $w = qr/(?:c${j}d|p${j}u${j}s${j}h${j}d|p${j}o${j}p${j}d|s${j}o${j}u${j}r${j}c${j}e)/i;
print(($c =~ /\$(?:\\\n)*[\x27"]/ || $c =~ /(?<![A-Za-z0-9_])$w(?![A-Za-z0-9_])/
    || $c =~ /(?:^|[\s;&|()`])[\x27"\\]*\.[\x27"\\]*(?![A-Za-z0-9_.\/~%+@:,=-])/
    || $c =~ /(?:^|\s)-C/ || $c =~ /--git-dir|--work-tree|GIT_DIR|GIT_WORK_TREE/i) ? "maybe" : "no")' 2>/dev/null) || return 0
    [ "$v" != "no" ]
}

# devloop_cmd_dir_targets <command> -- the literal cd/pushd targets of <command>, and its `-C`
# targets when it mentions git, one per line, each once, in command order: the matches of hook-eval.sh
# _hook_chain_names_adopted's own patterns, found in one linear perl pass instead of its loop (which
# re-scans the rest of the command for every match). Option words after cd/pushd (`-P`, `-L`, `--`)
# and redirection words (`2>/dev/null`, `2> /dev/null`, `2>&1`) are skipped to reach the directory; one with no
# directory after it is the target itself, which hook_cd_targets_judge cannot place. Whitespace is bash's C-locale [[:space:]], written
# as explicit bytes: perl's \v also matches 0x85, a UTF-8 continuation byte (as in "Å"), and would cut
# a target short. rc 2 when there are more than 64, or perl is
# absent or fails: the caller cannot check them all in time.
devloop_cmd_dir_targets() {
    local v
    command -v perl >/dev/null 2>&1 || return 2
    v=$(printf '%s' "$1" | perl -e 'undef $/; my $c = <STDIN>; my (%s, @o);
my $ws = qr/[\x20\x09-\x0d]/; my $wd = qr/[^\x20\x09-\x0d;&|<>]/;
my $tg = qr/(?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^\x20\x09-\x0d;&|\x22\x27])+|[\x22\x27][^\x20\x09-\x0d;&|]*/;
sub add { my $t = shift; $t = "\@\@NL\@\@" if $t =~ /[\n\t;&|]/; push @o, $t unless $s{$t}++ }
my $bl = qr/[\x20\x09]/;   # option and redirection words are skipped on one line only (fix round 10)
while ($c =~ /(?:^|[^A-Za-z0-9_])(?:cd|pushd)(?:(?:$bl+(?:-$wd*|[0-9]*&?[<>][<>&|]*(?:$wd+|$bl+$wd+)))+$bl+|$ws+)($tg)/g) { add($1) }
if ($c =~ /git/) { while ($c =~ /(?:^|[\x20\x09-\x0d])-C[\x20\x09-\x0d]+($tg)/g) { add($1) } }
if (@o > 64) { print "TOO-MANY\n"; exit 0 } print map { "$_\n" } @o' 2>/dev/null) || return 2
    case "$v" in TOO-MANY*) return 2 ;; esac
    printf '%s' "$v"
}

# devloop_cmd_literal_targets <command> -- the literal scan's reading of the cd/pushd
# targets (and `-C` targets when the command mentions git), for hook-eval.sh _hook_cd_literal_union:
# devloop_cmd_dir_targets pattern exactly (the whitespace-delimited word right after
# cd/pushd, no option skipping), one per line, each once, as written
# (quotes are not followed: the caller keeps only literal paths). One linear perl pass; rc 2 when there
# are more than 64, or perl is absent or fails.
devloop_cmd_literal_targets() {
    local v
    command -v perl >/dev/null 2>&1 || return 2
    v=$(printf '%s' "$1" | perl -e 'undef $/; my $c = <STDIN>; my (%s, @o);
while ($c =~ /(?:^|[^A-Za-z0-9_])(?:cd|pushd)[\x20\x09-\x0d]+([^\x20\x09-\x0d;&|]+)/g) { push @o, $1 unless $s{$1}++ }
if ($c =~ /git/) { while ($c =~ /(?:^|[\x20\x09-\x0d])-C[\x20\x09-\x0d]+([^\x20\x09-\x0d;&|]+)/g) { push @o, $1 unless $s{$1}++ } }
if (@o > 64) { print "TOO-MANY\n"; exit 0 } print map { "$_\n" } @o' 2>/dev/null) || return 2
    case "$v" in TOO-MANY*) return 2 ;; esac
    printf '%s' "$v"
}

# devloop_cmd_cdpath_values <command> -- the value of every CDPATH assignment in <command>
# (`CDPATH=...`, `export CDPATH=...`, `CDPATH+=...`), one per line, as written; `?` for a mention that
# assigns none (`read CDPATH`, `$CDPATH`), so hook_cd_targets_judge can refuse to place a relative cd
# target. CDPATH is matched as a whole word (not `CDPATH_X`), and `unset CDPATH` adds nothing. The match of _hook_chain_names_adopted's own pattern, in one linear perl pass. rc 2 when
# there are more than 64, or perl is absent or fails.
devloop_cmd_cdpath_values() {
    local v
    command -v perl >/dev/null 2>&1 || return 2
    v=$(printf '%s' "$1" | perl -e 'undef $/; my $c = <STDIN>; my @o;
my $tg = qr/(?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^\x20\x09-\x0d;&|\x22\x27])+|[\x22\x27][^\x20\x09-\x0d;&|]*/;
while ($c =~ /(?:^|[^A-Za-z0-9_])(unset[\x20\x09-\x0d]+(?:-v[\x20\x09-\x0d]+)?)?CDPATH(?:(\+?=)($tg|)|(?=[^A-Za-z0-9_=+]|\z))/g) { next if defined $1; my $v = defined $2 ? $3 : "?"; $v = "\@\@NL\@\@" if $v =~ /[\n\t]/; push @o, $v }
if (@o > 64) { print "TOO-MANY\n"; exit 0 } print map { "$_\n" } @o' 2>/dev/null) || return 2
    case "$v" in TOO-MANY*) return 2 ;; esac
    printf '%s' "$v"
}

# devloop_raw_merge_count <command>
#   A deliberately NAIVE count of merge invocations from the raw text (split on
#   ; & | newline, quotes ignored): `gh pr merge`, or `gh api` + pulls/N/merge +
#   a PUT method, anywhere in a segment. The guard cross-checks it against the
#   tokenizer's count: when the raw text shows MORE merges than the tokenizer
#   found, the tokenizer was desynced (or a merge is only mentioned in quoted
#   text) and the command is refused as unparsed.
_dml_seg_is_merge() {
    local seg="$1"
    if [[ "$seg" =~ gh[[:space:]]+pr[[:space:]]+merge([[:space:]]|$) ]]; then return 0; fi
    if [[ "$seg" =~ gh[[:space:]]+api[[:space:]].*pulls/[0-9]+/merge ]] && [[ "$seg" =~ (-X|--method)[[:space:]=]*[Pp][Uu][Tt] ]]; then return 0; fi
    return 1
}
devloop_raw_merge_count() {
    local norm seg n=0
    norm=$(printf '%s' "$1" | tr '\n&|' ';;;')
    while [[ "$norm" == *";"* ]]; do
        seg="${norm%%;*}"; norm="${norm#*;}"
        _dml_seg_is_merge "$seg" && n=$((n + 1))
    done
    _dml_seg_is_merge "$norm" && n=$((n + 1))
    printf '%s\n' "$n"
}

_dml_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# shellcheck source=/dev/null
[ -f "$_dml_dir/command-shape.sh" ] && . "$_dml_dir/command-shape.sh"

# _dml_ansi_decode <raw body of $'...'> -- prints the decoded text followed by one
# status char: G (every escape understood) or B (an escape perl could not decode)
_dml_ansi_decode() {
    printf '%s' "$1" | perl -e '
undef $/; $_ = <STDIN>; my $bad = 0; my $o = "";
my %m = (a => 7, b => 8, e => 27, f => 12, n => 10, r => 13, t => 9, v => 11);
# bash and zsh end an ANSI-C word at its first NUL; a control byte other than TAB/NEWLINE
# is never part of a word we can reason about: any escape decoding to one is ambiguous
sub add { my $c = shift; $bad = 1 if $c < 32 && $c != 9 && $c != 10; $o .= chr($c) }
while (length) {
    if (s/^\\x([0-9a-fA-F]{1,2})//) { add(hex $1) }
    elsif (s/^\\([0-7]{1,3})//) { add(oct($1) & 255) }
    elsif (s/^\\u([0-9a-fA-F]{1,4})//) { add(hex $1) }
    elsif (s/^\\U([0-9a-fA-F]{1,8})//) { add(hex $1) }
    elsif (s/^\\([abefnrtv])//) { add($m{$1}) }
    elsif (s/^\\([\\\x27"?])//) { $o .= $1 }
    elsif (s/^\\c(.)//s) { $bad = 1; $o .= "?" }
    elsif (s/^\\//) { $bad = 1; $o .= "\\" }
    else { s/^(.)//s; $o .= $1 }
}
binmode(STDOUT, ":utf8"); print $o, ($bad ? "B" : "G");'
}

# devloop_shell_tokens <command>
#   Fill the global array _DL_TOK with the command's shell words. Quotes are
#   honoured and removed (a quoted --body is ONE word), `$'...'` is read as
#   ANSI-C quoting, an unquoted `#` at a word start comments out the rest of
#   the line, plain-data heredoc bodies are dropped first, and each unquoted
#   `;` `&` `|` or newline run becomes a ";" separator word. An unterminated
#   quote sets DL_TOK_UNTERMINATED=1 (callers treat the command as unparsed:
#   fail closed). Not a full shell parser -- enough to tell a real flag from
#   quoted text. _DL_TOKRS[k]: where word k's raw text starts in _DL_TOKSRC, the text read.
_dml_ascii() { local LC_ALL=C; case "$1" in *[!$'\t\n'\ -~]*) return 1 ;; esac; return 0; }   # printable ASCII only
devloop_shell_tokens() {
    local ascii=0 run
    local cmd="$1" i=0 n ch q="" cur="" have=0 live=0 nx ab="" dec rd=0 prd=0 ts=0
    _DL_TOK=(); _DL_TOKPIPE=(); _DL_TOKLIVE=(); _DL_TOKRS=(); DL_TOK_UNTERMINATED=0; DL_TOK_AMBIG=0
    if command -v strip_data_heredocs >/dev/null 2>&1; then cmd=$(strip_data_heredocs "$cmd"); fi
    n=${#cmd}
    _dml_ascii "$cmd" && ascii=1
    while [ "$i" -lt "$n" ]; do
        ch="${cmd:$i:1}"
        i=$((i + 1))
        # rd: the previous character read was an UNQUOTED, unescaped > or < (only the
        # plain arm below sets it), so a following & belongs to a redirection like 2>&1.
        # A quoted or escaped ">" must not glue a real & onto the next word.
        prd=$rd; rd=0
        if [ -n "$q" ]; then
            if [ "$q" = "A" ]; then
                # $'...': collect the RAW body (a backslash keeps the next char), then
                # decode it (\xHH \NNN \uHHHH \n \t \e ... -- bash semantics) so the
                # tokenizer sees the words the shell will really run
                if [ "$ch" = '\' ]; then ab="$ab$ch${cmd:$i:1}"; i=$((i + 1)); continue; fi
                if [ "$ch" = "'" ]; then
                    q=""
                    dec=$(_dml_ansi_decode "$ab")
                    [ "${dec: -1}" = "G" ] || DL_TOK_AMBIG=1
                    cur="$cur${dec%?}"; ab=""
                else ab="$ab$ch"; fi
                continue
            fi
            [ "$q" = '"' ] && live=1      # text outside single quotes can run a $( ) / backtick
            if [ "$q" = '"' ] && [ "$ch" = '\' ]; then
                # bash: inside "..." a backslash escapes only " \ $ ` and newline
                nx="${cmd:$i:1}"
                case "$nx" in
                    '"'|'\'|'$'|'`') cur="$cur$nx"; i=$((i + 1)) ;;
                    '
') i=$((i + 1)) ;;
                    *) cur="$cur$ch" ;;
                esac
                continue
            fi
            if [ "$ch" = "$q" ]; then q=""; else cur="$cur$ch"; fi
            continue
        fi
        case "$ch" in
            '"'|"'") q="$ch"; have=1 ;;
            '$')
                nx="${cmd:$i:1}"
                # bash removes a backslash-newline before it reads $' / $", so
                # join any such continuations first (`$\<newline>'\x6d...'` is ANSI-C)
                while [ "$nx" = '\' ] && [ "${cmd:$((i + 1)):1}" = "
" ]; do i=$((i + 2)); nx="${cmd:$i:1}"; done
                if [ "$nx" = "'" ]; then q="A"; ab=""; have=1; i=$((i + 1))
                elif [ "$nx" = '"' ]; then q='"'; have=1; i=$((i + 1))     # $"..." is a double-quoted string
                else cur="$cur$ch"; have=1; live=1; fi ;;
            '#')
                if [ "$have" -eq 0 ]; then
                    while [ "$i" -lt "$n" ] && [ "${cmd:$i:1}" != "
" ]; do i=$((i + 1)); done
                else cur="$cur$ch"; live=1; fi ;;
            '\')
                nx="${cmd:$i:1}"
                if [ "$nx" = "
" ]; then i=$((i + 1)); [ "$have" -eq 1 ] || ts=$i   # backslash-newline: line continuation, removed
                else cur="$cur$nx"; i=$((i + 1)); have=1; live=1; fi ;;
            ' '|'	')
                if [ "$have" -eq 1 ]; then _DL_TOKRS[${#_DL_TOK[@]}]=$ts; _DL_TOKLIVE[${#_DL_TOK[@]}]=$live; _DL_TOK[${#_DL_TOK[@]}]="$cur"; cur=""; have=0; live=0; fi; ts=$i ;;
            ';'|'&'|'|'|'
')
                # `2>&1`, `>&2`, `<&3` and `&>file` are redirections, not separators;
                # splitting there hid a later `| sh` from the pipe check
                if [ "$ch" = "&" ] && { [ "$prd" -eq 1 ] || [ "${cmd:$i:1}" = ">" ]; }; then
                    cur="$cur$ch"; have=1; live=1; continue
                fi
                if [ "$have" -eq 1 ]; then _DL_TOKRS[${#_DL_TOK[@]}]=$ts; _DL_TOKLIVE[${#_DL_TOK[@]}]=$live; _DL_TOK[${#_DL_TOK[@]}]="$cur"; cur=""; have=0; live=0; fi
                ts=$i
                if [ "${#_DL_TOK[@]}" -gt 0 ] && [ "${_DL_TOK[${#_DL_TOK[@]}-1]}" != ";" ]; then _DL_TOK[${#_DL_TOK[@]}]=";"; fi
                # a LONE | (not ||) makes the separator a pipe: _DL_TOKPIPE[idx]=1
                if [ "$ch" = "|" ] && [ "${cmd:$i:1}" != "|" ] && [ "${cmd:$((i - 2)):1}" != "|" ] \
                    && [ "${#_DL_TOK[@]}" -gt 0 ] && [ "${_DL_TOK[${#_DL_TOK[@]}-1]}" = ";" ]; then
                    _DL_TOKPIPE[${#_DL_TOK[@]}-1]=1
                fi ;;
            *) cur="$cur$ch"; have=1; live=1
               case "$ch" in
                   '<'|'>') rd=1 ;;
                   # one ${cmd:$i:1} costs the length of the text before it, so a 23 KB word took 15 s of CPU
                   # on bash 3.2. The letters, digits and / : . _ - that follow would each come back to this arm:
                   # take them in one step (a printable-ASCII command only, where a character is a byte in every locale)
                   *) if [ "$ascii" -eq 1 ]; then
                          run="${cmd:$i:256}"
                          run="${run%%[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/:._-]*}"
                          cur="$cur$run"; i=$((i + ${#run}))
                      fi ;;
               esac ;;
        esac
    done
    [ -z "$q" ] || DL_TOK_UNTERMINATED=1
    if [ "$have" -eq 1 ]; then _DL_TOKRS[${#_DL_TOK[@]}]=$ts; _DL_TOKLIVE[${#_DL_TOK[@]}]=$live; _DL_TOK[${#_DL_TOK[@]}]="$cur"; fi
    _DL_TOKSRC="$cmd"
    return 0
}

# --- merge must be its own command --------------------------------
# The guard reasons about exactly ONE merge shape: a `gh pr merge` / REST PUT
# pulls/<n>/merge that the tokenizer finds at a command position of the
# top-level shell. Anything else that carries merge text cannot be reasoned
# about, so the scan flags it (DL_MERGE_OWN_BAD += 1, DL_MERGE_OWN_WHY = the
# first reason) and the hook refuses it: fail closed.
#   - a merge on the right of a lone `|` (a pipeline member runs in a subshell)
#   - a merge glued to `$(`, a backtick, `<(` or `(` (a nested command: the
#     tokenizer's words are `$(gh` / `(gh`, never `gh`)
#   - merge text inside ONE quoted word (`sh -c "gh pr merge 6"`, eval, ssh,
#     `bash <<< "..."`, `git commit -m "$(gh pr merge 6)"`) unless the word is a
#     plain argument of a DATA command (echo printf cat grep rg head tail wc ls
#     gh, and git commit|tag|notes|log|show|add|status|stash|diff|branch) whose
#     output is not piped into a command that may run it -- a commit message or an echo
#     that merely mentions the command stays free.
#   - a `gh api graphql` call whose words name mergePullRequest, enablePullRequestAutoMerge
#     or enqueuePullRequest, or whose query is read from a file, stdin or a command
#     substitution (-F query=@file, --input, -f query="$(cat q)", a backquote). A
#     query naming none of them, and a PR or issue body, commit message or comment that
#     mentions the mutation in prose, stay free.
#   - a merge whose command word is one plain variable ($GH, "${GH}"): _dml_cw_step
# Out of scope (documented): writing the text to a file and running the file,
# variables spelling any other word (a GraphQL query held in a plain $Q included),
# any obfuscation beyond the decode rule above, and the mergeBranch mutation and REST
# POST .../merges (branch merges, not PR merges).

# _dml_note_own <why>: record one own-command offence
_dml_note_own() {
    DL_MERGE_OWN_BAD=$((DL_MERGE_OWN_BAD + 1))
    [ -n "$DL_MERGE_OWN_WHY" ] || DL_MERGE_OWN_WHY="$1"
}

# _dml_seg_bounds <idx>: sets _DML_S (first token of idx's segment) and _DML_E
# (the separator token ending it, or the token count)
_dml_seg_bounds() {
    local k="$1" n=${#_DL_TOK[@]}
    while [ "$k" -gt 0 ] && [ "${_DL_TOK[$((k - 1))]}" != ";" ]; do k=$((k - 1)); done
    _DML_S=$k
    k="$1"
    while [ "$k" -lt "$n" ] && [ "${_DL_TOK[$k]}" != ";" ]; do k=$((k + 1)); done
    _DML_E=$k
}

# _dml_cmd_word <seg_start> <seg_end>: sets _DML_CWI (index of the command word:
# VAR=val assignments, env/command/exec/nohup/time/nice/sudo and their flags skipped)
# and _DML_CW (its basename)
_dml_cmd_word() {
    local k="$1" end="$2" t
    while [ "$k" -lt "$end" ]; do
        t="${_DL_TOK[$k]}"
        case "$t" in
            [A-Za-z_]*=*|-*|env|command|exec|nohup|time|nice|sudo|builtin) k=$((k + 1)) ;;
            *) break ;;
        esac
    done
    _DML_CWI=$k
    _DML_CW="${_DL_TOK[$k]:-}"; _DML_CW="${_DML_CW##*/}"
}

# _dml_data_cmd <seg_end>: rc 0 when the segment's command word (_DML_CWI/_DML_CW) is a
# data command, i.e. one that does not execute its arguments as shell text
_dml_data_cmd() {
    local k t sub=""
    case "$_DML_CW" in
        echo|printf|cat|grep|egrep|fgrep|rg|head|tail|wc|ls|true|false|gh) return 0 ;;
        git)
            k=$((_DML_CWI + 1))
            while [ "$k" -lt "$1" ]; do
                t="${_DL_TOK[$k]}"
                case "$t" in
                    -C) k=$((k + 1)) ;;
                    --no-pager|-P|--bare|--no-replace-objects|--git-dir=*|--work-tree=*|--namespace=*) ;;
                    -*) return 1 ;;      # -c alias.x='!cmd', --exec-path, ...: a hook for shell text
                    *) sub="$t"; break ;;
                esac
                k=$((k + 1))
            done
            case "$sub" in commit|tag|notes|log|show|add|status|stash|diff|branch|shortlog) return 0 ;; esac
            return 1 ;;
    esac
    return 1
}

# patterns for the leading ( { run and the trailing ) } run of a group-punctuated word
# (variables, so no brace or paren has to be spelled inside a ${...} expansion)
_DML_GOPEN='[!({]*'
_DML_GCLOSE='*[!)}]'

# _dml_piped_into_interp <seg_end>: rc 0 when the segment ends in a lone `|` and a later
# pipeline stage may run what it reads (`echo "gh pr merge 6" | sh`; see _dml_seg_interp)
_dml_piped_into_interp() {
    local e="$1" n=${#_DL_TOK[@]} s ne t depth lead trail
    while :; do
        [ "$e" -lt "$n" ] && [ "${_DL_TOKPIPE[$e]:-}" = "1" ] || return 1
        # the next pipeline stage: up to the next top-level separator; a ( or { group
        # keeps going until it closes, so `| (cat; sh)` and `| { tee x; bash; }` are one stage
        s=$((e + 1)); ne=$s; depth=0
        while [ "$ne" -lt "$n" ]; do
            t="${_DL_TOK[$ne]}"
            if [ "$t" = ";" ]; then
                [ "$depth" -gt 0 ] || break
            else
                lead="${t%%$_DML_GOPEN}"; trail="${t##$_DML_GCLOSE}"
                depth=$((depth + ${#lead} - ${#trail}))
            fi
            ne=$((ne + 1))
        done
        _dml_range_has_interp "$s" "$ne" && return 0
        e=$ne        # a later stage of the same pipeline counts too (`... | tee x | sh`)
    done
}

# _dml_range_has_interp <start> <end>: rc 0 when any simple command inside the token
# range (split on ";" separators, group punctuation ignored) may run its input
_dml_range_has_interp() {
    local k="$1" end="$2" ss
    ss=$k
    while [ "$k" -le "$end" ]; do
        if [ "$k" -eq "$end" ] || [ "${_DL_TOK[$k]}" = ";" ]; then
            [ "$k" -gt "$ss" ] && _dml_seg_interp "$ss" "$k" && return 0
            ss=$((k + 1))
        fi
        k=$((k + 1))
    done
    return 1
}

# _dml_seg_interp <start> <end>: rc 0 when the simple command in the token range may RUN
# the text piped into it. An allowlist, not an interpreter blocklist -- the
# stage is safe only when its command word is a known data filter (cat grep egrep fgrep
# rg head tail wc sort uniq cut tr tee jq nl fold paste column true false), also behind
# the wrappers env command exec nohup time nice stdbuf timeout sudo builtin (and their
# options), VAR=val prefixes, ( { group punctuation and a path prefix (/usr/bin/env).
# Anything else -- sh, awk, busybox, while/for/if, xargs, an unknown tool -- is unsafe,
# and so are a live command substitution anywhere in the stage (`| cat $(sh)`), a
# filter's process-substitution arguments (`tee >(sh)`), the options that run a program
# (`sort --compress-program` and its abbreviations, `rg --pre`, `env -S`), a wrapper
# option the guard does not know, and a wrapper with no command word (`sudo -s`).
_dml_seg_interp() {
    local k="$1" end="$2" t w="" waitdur=0 lead trail cw=""
    while [ "$k" -lt "$end" ]; do
        t="${_DL_TOK[$k]}"
        # a live command substitution anywhere in the stage (an argument, a VAR= prefix,
        # a wrapper's value) inherits the pipe's stdin: `| cat $(sh)`, `| X=$(sh) cat`
        if [ "${_DL_TOKLIVE[$k]:-0}" = "1" ] && _dml_has_subst "$t"; then return 0; fi
        lead="${t%%$_DML_GOPEN}"; trail="${t##$_DML_GCLOSE}"
        t="${t#"$lead"}"; t="${t%"$trail"}"
        k=$((k + 1))
        [ -n "$t" ] || continue
        if [ -n "$cw" ]; then
            # an argument of the data filter
            case "$t" in
                *'<('*|*'>('*) return 0 ;;
            esac
            case "$cw:$t" in
                sort:--co*|rg:--pre*) return 0 ;;     # --co* is only --compress-program (GNU abbreviates)
            esac
            continue
        fi
        if [ -n "$w" ]; then
            # inside a wrapper's options: skip them (and their values), then the command word
            case "$t" in
                [A-Za-z_]*=*) [ "$w" = env ] && continue ;;
            esac
            case "$t" in
                -*)
                    _dml_wrapper_opt "$w" "$t"
                    case "$_DML_WO" in
                        next) k=$((k + 1)) ;;
                        skip) ;;
                        *) return 0 ;;
                    esac
                    continue ;;
            esac
            if [ "$w" = timeout ] && [ "$waitdur" -eq 0 ]; then waitdur=1; continue; fi
            w=""
        fi
        case "$t" in
            [A-Za-z_]*=*) continue ;;
        esac
        # a command word with blanks in it is a string a wrapper splits (env -S): never a filter
        case "$t" in *[[:space:]]*) return 0 ;; esac
        t="${t##*/}"
        case "$t" in
            env|command|exec|nohup|time|nice|stdbuf|timeout|sudo|builtin)
                w="$t"; waitdur=0; continue ;;
            cat|grep|egrep|fgrep|rg|head|tail|wc|sort|uniq|cut|tr|tee|jq|nl|fold|paste|column|true|false)
                cw="$t"; continue ;;
        esac
        return 0
    done
    # a wrapper that never reached a command word may still run one (sudo -s, exec)
    [ -n "$w" ] && return 0
    return 1
}

# _dml_wrapper_opt <wrapper> <option> -- sets _DML_WO to how a wrapper's option is read: `skip` (no value, or
# its value attached), `next` (its value is the next word), or `bad` (it runs a shell or a
# string, or the guard does not know it, so the next word may not be the command). No fork: a scan calls it per option.
_dml_wrapper_opt() {
    local w="$1" o="$2" letters
    case "$w:$o" in
        *:--) _DML_WO=skip; return ;;
    esac
    case "$w" in
        env)
            case "$o" in
                -u|-C) _DML_WO=next ;;
                -u?*|-C?*|--unset=*|--chdir=*|--ignore-environment|--null|--debug) _DML_WO=skip ;;
                --*) _DML_WO=bad ;;
                *) letters="${o#-}"
                   case "$letters" in *[!i0v]*) _DML_WO=bad ;; *) _DML_WO=skip ;; esac ;;
            esac ;;
        sudo)
            case "$o" in
                -u|-g|-h|-p|-C|-D|-r|-t|-U) _DML_WO=next ;;
                --user=*|--group=*|--host=*|--prompt=*|--close-from=*|--chdir=*|--role=*|--type=*|--other-user=*|--preserve-env|--preserve-env=*|--non-interactive|--set-home|--preserve-groups|--stdin|--background) _DML_WO=skip ;;
                --*) _DML_WO=bad ;;
                -[ughpCDrtU]?*) _DML_WO=skip ;;
                *) letters="${o#-}"
                   case "$letters" in *[!EHnPSkAB]*) _DML_WO=bad ;; *) _DML_WO=skip ;; esac ;;
            esac ;;
        exec)
            case "$o" in -a) _DML_WO=next ;; -c|-l|-cl|-lc) _DML_WO=skip ;; *) _DML_WO=bad ;; esac ;;
        command|time)
            case "$o" in -p) _DML_WO=skip ;; *) _DML_WO=bad ;; esac ;;
        nice)
            case "$o" in -n) _DML_WO=next ;; -n?*|--adjustment=*|-[0-9]*) _DML_WO=skip ;; *) _DML_WO=bad ;; esac ;;
        timeout)
            case "$o" in
                -s|-k) _DML_WO=next ;;
                -s?*|-k?*|--signal=*|--kill-after=*|--foreground|--preserve-status|-v|--verbose) _DML_WO=skip ;;
                *) _DML_WO=bad ;;
            esac ;;
        stdbuf)
            case "$o" in
                -i|-o|-e) _DML_WO=next ;;
                -i?*|-o?*|-e?*|--input=*|--output=*|--error=*) _DML_WO=skip ;;
                *) _DML_WO=bad ;;
            esac ;;
        *) _DML_WO=bad ;;
    esac
}

# _dml_text_mentions <text>: rc 0 when the text spells a merge (`gh pr merge`, also with flags
# between gh, pr and merge: `gh -R o/r pr merge`; or a `gh api` PUT of .../pulls/<n>/merge)
_dml_text_mentions() {
    local gap='([[:space:]]+[-$"'"'"'`][^[:space:]]*([[:space:]]+[^[:space:]]+)?)*'
    [[ "$1" =~ gh${gap}[[:space:]]+pr${gap}[[:space:]]+merge([^A-Za-z0-9_-]|$) ]] && return 0
    [[ "$1" =~ gh[[:space:]]+api[[:space:]].*pulls/[0-9]+/merge ]] && [[ "$1" =~ (-X|--method)[[:space:]=]*[Pp][Uu][Tt] ]] && return 0
    _dml_raw_graphql_merge "$1" && return 0
    return 1
}

# _dml_has_subst <text>: rc 0 when the text carries a command-substitution opener
# (dollar-paren, backtick, less-paren). The paren is built with printf so the
# source never holds an unbalanced opener (tests/check-bash32-safety.sh counts parens).
_dml_has_subst() {
    local lp
    lp=$(printf '\050')
    case "$1" in *'$'"$lp"*|*'`'*|*'<'"$lp"*) return 0 ;; esac
    return 1
}

# _dml_gh_gap_to <idx> <verb> [2]: rc 0 when the gh word (2: a variable) at token idx is followed by `pr` and then <verb>
# with at least one flag-like word between gh and pr, or between pr and <verb> (gh takes
# its own flags before pr, `gh -R o/r pr merge 6`, and the verb's between pr and the verb, `gh pr -R o/r
# merge 6`). A flag-like word starts with - or holds a $ or backquote (it may expand to flags); a -flag
# without = may take the next word as its value. Any other word is a subcommand and ends the walk, so
# `gh -R o/r pr view 6` and `gh pr list --search merge` are no merge. A word that closes a $( ) or a
# backquote (`merge)`) is compared by its part before the closer, and nothing after it is read.
# Fails toward a match: a gap merge is never a checkable one, so the caller refuses it, and so is
# a walk past 32 words when the scanned command may spell <verb> anywhere, quotes, backslashes, `$`
# or blanks between its letters included (a run of flag-like words that long is not one the guard
# reads; the cap keeps a padded `gh -x gh -x ...` linear, under the hook timeout). A value word that
# is itself `pr` (`gh --subject pr pr merge 6`) is read both ways: as the subcommand, and as the
# flag's value, so that a later `pr` is still taken as the subcommand.
_DML_J='["'"'"'\$[:space:]]*'
_DML_MERGE_SPELL_RE="[Mm]${_DML_J}[Ee]${_DML_J}[Rr]${_DML_J}[Gg]${_DML_J}[Ee]"
_dml_gh_gap_to() {
    local k=$(($1 + 1)) n=${#_DL_TOK[@]} t tb want=pr gap=0 val=0 alt=0 re
    while [ "$k" -lt "$n" ]; do
        if [ "$k" -gt "$(($1 + 32))" ]; then
            [ "${3:-1}" = 2 ] && return 1   # after a variable (_dml_isgh 2) the words must be read: the guess is about gh
            # merge spelled with any joint the tokenizer closes (m'e'rge, me\rge, m"e"rge), any case
            re="$2"; [ "$2" = merge ] && re="$_DML_MERGE_SPELL_RE"
            [[ "${_DML_SCANTEXT:-$2}" =~ $re ]] && return 0
            return 1
        fi
        t="${_DL_TOK[$k]}"
        [ "$t" = ";" ] && return 1
        tb="${t%%[)\`]*}"
        if [ "$tb" = "$want" ]; then
            if [ "$want" = pr ]; then
                [ "$tb" = "$t" ] || return 1
                if [ "$val" -eq 1 ]; then alt=1; gap=1; fi   # `-t pr`: also the flag's value
                want="$2"; val=0
            else
                [ "$gap" -eq 1 ] && return 0
                return 1
            fi
        elif [ "$alt" -eq 1 ] && [ "$t" = pr ]; then
            alt=0; val=0   # the value reading: this pr is the subcommand
        elif [ "$tb" != "$t" ]; then
            return 1
        else
            case "$t" in
                -*=*|*'$'*|*'`'*) gap=1; val=0 ;;
                -?*) gap=1; val=1 ;;
                *) if [ "$val" -eq 1 ]; then val=0; else return 1; fi ;;
            esac
        fi
        k=$((k + 1))
    done
    return 1
}

# _dml_api_graphql_merge <start> <end>: rc 0 when the `gh api` invocation in the token range
# [start, end) sends a GraphQL request that may merge a PR. The endpoint is a word `graphql`, or one
# ending in `/graphql` (a full URL), either followed by `/`, `?` or `#` and anything; then either (a)
# some word names the mutation mergePullRequest, enablePullRequestAutoMerge (auto-merge lands the PR
# once checks pass, past this guard) or enqueuePullRequest (the merge queue lands it), or (b) the query
# is read from a file, stdin or a command substitution (`-F query=@file`, `--input file`,
# `-f query="$(cat q)"`, a backquote), whose text the guard cannot see: fail closed. A query that
# names none of them (`query { viewer { login } }`) is no merge; a plain `$Q` is out of scope.
# One pass over the range; a word that closes a $( ) or backquote is compared by its part before it.
_dml_api_graphql_merge() {
    local k="$1" end="$2" t v pre ep=0 mu=0 fl=0
    while [ "$k" -lt "$end" ]; do
        t="${_DL_TOK[$k]}"
        case "${t%%[)\`]*}" in graphql|graphql[/?#]*|*/graphql|*/graphql[/?#]*) ep=1 ;; esac
        case "$t" in
            *mergePullRequest*|*enablePullRequestAutoMerge*|*enqueuePullRequest*) mu=1 ;;
            --input|--input=*) fl=1 ;;
        esac
        # the query field itself, glued to its flag or as the word after -f/-F (not a
        # field that merely ends in query, `-F searchquery=$(cat terms)`). Every way pflag glues a value
        # to the flag: -Fquery=, -F=query=, a shorthand cluster ending in f/F (-iFquery=,
        # -iF=query=), --field=query=, --raw-field=query= (a long flag's value takes `=` or a blank only)
        v="$t"
        case "$t" in
            -*query=*)
                pre="${t%%query=*}"
                case "$pre" in
                    --field=|--raw-field=) v="query=${t#*query=}" ;;
                    --*) ;;
                    -*[fF]|-*[fF]=)
                        pre="${pre%=}"; pre="${pre#-}"
                        case "$pre" in *[!A-Za-z]*) ;; *) v="query=${t#*query=}" ;; esac ;;
                esac ;;
        esac
        case "$v" in query=@*|query=*'$('*|query=*'`'*) fl=1 ;; esac
        k=$((k + 1))
    done
    [ "$ep" -eq 1 ] && { [ "$mu" -eq 1 ] || [ "$fl" -eq 1 ]; }
}
_DML_GRAPHQL_WHY='a GraphQL mergePullRequest/enablePullRequestAutoMerge/enqueuePullRequest mutation (gh api graphql), or a GraphQL query read from a file, stdin or a command substitution, is a merge whose PR and head the guard cannot read; merge with gh pr merge instead'

_dml_own_command_scan() {
    local own0 tt i=0 n=${#_DL_TOK[@]} t t2 t3 k has_put kind_api seg_end
    while [ "$i" -lt "$n" ]; do
        t="${_DL_TOK[$i]}"
        # (1) a merge glued to a nesting construct: $(gh pr merge, (gh pr merge, `gh pr merge
        case "$t" in
            *\(gh|*\`gh|*\(*/gh|*\`*/gh)
                t2="${_DL_TOK[$((i + 1))]:-}"; t3="${_DL_TOK[$((i + 2))]:-}"
                if [ "$t2" = "pr" ] && [ "${t3%%[)\`]*}" = "merge" ]; then
                    _dml_note_own 'a merge nested in $( ), backticks or ( ) is not a command the guard can check'
                elif _dml_gh_gap_to "$i" merge; then
                    _dml_note_own 'a merge nested in $( ), backticks or ( ) is not a command the guard can check'
                elif [ "$t2" = "api" ]; then
                    _dml_seg_bounds "$i"; seg_end=$_DML_E; has_put=0; kind_api=0
                    for ((k = i; k < seg_end; k++)); do
                        case "${_DL_TOK[$k]}" in *pulls/[0-9]*/merge*) kind_api=1 ;; esac
                        case "${_DL_TOK[$k]}" in PUT*|put*|Put*|-XPUT*|-Xput*|--method=PUT*|--method=put*) has_put=1 ;; esac
                    done
                    if [ "$kind_api" -eq 1 ] && [ "$has_put" -eq 1 ]; then
                        _dml_note_own 'a merge nested in $( ), backticks or ( ) is not a command the guard can check'
                    elif _dml_api_graphql_merge "$i" "$seg_end"; then
                        _dml_note_own "$_DML_GRAPHQL_WHY"; DL_MERGE_GRAPHQL=1
                    fi
                fi ;;
        esac
        # (2) merge text inside one word (a quoted argument)
        case "$t" in
            *[[:space:]]*)
                if _dml_text_mentions "$t"; then
                    own0=$DL_MERGE_OWN_BAD
                    _dml_seg_bounds "$i"
                    _dml_cmd_word "$_DML_S" "$_DML_E"
                    tt="$t"
                    # a $(cat <<'EOF' ... EOF) commit message: drop the data-heredoc body first
                    if [ "${_DL_TOKLIVE[$i]:-0}" = "1" ] && _dml_has_subst "$t" \
                        && command -v strip_data_heredocs >/dev/null 2>&1; then
                        tt=$(strip_data_heredocs "$t")
                    fi
                    if ! _dml_data_cmd "$_DML_E"; then
                        _dml_note_own "merge text is an argument of '${_DML_CW:-?}', which may run it"
                    elif [ "$tt" != "$t" ] && ! _dml_text_mentions "$tt"; then
                        :       # only a data-heredoc body mentioned it
                    elif [ "${_DL_TOKLIVE[$i]:-0}" = "1" ] && _dml_has_subst "$tt"; then
                        _dml_note_own "merge text in a quoted word that runs a command substitution"
                    elif _dml_piped_into_interp "$_DML_E"; then
                        _dml_note_own "merge text is piped into a command that may run it"
                    fi
                    # a GraphQL merge handed to a shell names no repository either (its PR is a
                    # node id): flag it, so an unadopted tree blocks it as it does the top-level form
                    if [ "$DL_MERGE_OWN_BAD" -gt "$own0" ] && _dml_raw_graphql_merge "$tt"; then DL_MERGE_GRAPHQL=1; fi
                fi ;;
        esac
        i=$((i + 1))
    done
}

# _dml_note_piped <idx>: the merge whose first word is token idx counts against the
# own-command rule when the nearest separator before it is a lone `|`
_dml_note_piped() {
    local k=$(($1 - 1))
    while [ "$k" -ge 0 ] && [ "${_DL_TOK[$k]}" != ";" ]; do k=$((k - 1)); done
    if [ "$k" -ge 0 ] && [ "${_DL_TOKPIPE[$k]:-}" = "1" ]; then
        _dml_note_own "a merge on the right of a pipe runs in a pipeline subshell"
    fi
}

# _dml_cw_step <idx>: carries devloop_merge_scan's command-position state (cp=1 while the segment's prefix may
# go on) over token idx; the scan feeds it every token from a segment's start until the prefix ends, so the
# command word is decided once per segment and the scan stays linear. The prefix holds ( { group punctuation,
# the keywords command-shape.sh reads as a command position, VAR=val words, and the wrappers _dml_seg_interp
# looks through with the options _dml_wrapper_opt reads (cpv: the next word is an option's value; cpd:
# timeout's duration is due). The word that ends it is the command word: when that is one plain variable
# reference ($name or ${name}, bare or double-quoted), _dml_isgh=2.
_dml_cw_step() {
    local t="${_DL_TOK[$1]}" lead n o l
    if [ "$t" = ";" ]; then cp=1; cpw=""; cpv=0; cpd=0; cpk=1; return 0; fi
    lead="${t%%$_DML_GOPEN}"; t="${t#"$lead"}"
    [ -n "$t" ] || return 0
    if [ "$cpv" = 1 ]; then cpv=0; return 0; fi
    if [ -n "$cpw" ]; then
        case "$t" in
            -*) _dml_wrapper_opt "$cpw" "$t"
                case "$_DML_WO" in next) cpv=1 ;; skip) ;; *) cp=0 ;; esac
                return 0 ;;
        esac
        if [ "$cpd" = 1 ]; then cpd=0; return 0; fi
        cpw=""
    fi
    # a keyword is one only before any wrapper or assignment (cpk); an assignment is name= or name+=
    case "$t" in
        if|then|elif|else|while|until|do|coproc|!) [ "$cpk" = 1 ] && return 0 ;;
        *=*) n="${t%%=*}"; _dml_is_name "${n%+}" && { cpk=0; return 0; } ;;
    esac
    case "${t##*/}" in
        env|command|exec|nohup|time|nice|stdbuf|timeout|sudo|builtin)
            cpw="${t##*/}"; cpk=0; cpd=0; [ "$cpw" = timeout ] && cpd=1; return 0 ;;
    esac
    cp=0
    case "$t" in '${'*'}') n="${t#??}"; n="${n%?}" ;; '$'*) n="${t#?}" ;; *) return 0 ;; esac
    # read as written, so '$GH', \$GH, '$'GH, "$"GH and "$a"h (the same decoded word) are no variable
    o="${_DL_TOKRS[$1]:-0}"; l=$((${#lead} + ${#t} + 2))
    case "${_DL_TOKSRC:$o:$l}" in
        "$lead$t"*|"$lead\"$t\""*) _dml_is_name "$n" && _dml_isgh=2 ;;
    esac
    return 0
}
# _dml_is_name <word>: rc 0 for a shell name, [A-Za-z_][A-Za-z0-9_]*, its letters spelled out so every
# locale gives one answer (bash reads a bracket range in collation order, so é fell inside A-Z)
_DML_NAMECH=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_
_dml_is_name() { case "$1" in ''|[0123456789]*|*[!$_DML_NAMECH]*) return 1 ;; esac; }

# devloop_merge_scan <command>: sets DL_MERGE_COUNT (merge invocations, quoted text and comments excluded),
# DL_MERGE_PIN, DL_MERGE_UNPARSED (1 when the tokenizer could not parse: an unterminated quote, or a $'...'
# that cannot be decoded safely (a NUL, a control byte other than TAB/NEWLINE, `\cX` or an unknown escape), which DL_MERGE_AMBIG marks;
# the guard then fails closed on ANY command containing $' or $"), the first
# merge's bounds DL_MERGE_I, DL_MERGE_E and DL_MERGE_KIND (pr|api), and DL_MERGE_GRAPHQL=1 when a
# `gh api graphql` call may merge (refused through DL_MERGE_OWN_BAD, never counted: its PR is a node id).
# Decoded: $'...' bodies (\xHH, octal, \uHHHH, \n \t \\ \' \" \?); $"..." is a double-quoted string.
# Out of scope: a variable (other than a whole command word, _dml_cw_step) or command substitution, eval,
# a PATH=/LD_*=/BASH_ENV= prefix, a path-qualified
# or shadowed filter name in a pipeline stage (the write-it-and-run-it class).
devloop_merge_scan() {
    local i=0 n j seg_end t pin kind put _dml_isgh vw="" cp=1 cpw="" cpv=0 cpd=0 cpk=1
    _DML_SCANTEXT="$1"
    devloop_shell_tokens "$1"
    DL_MERGE_COUNT=0; DL_MERGE_PIN=""
    # shellcheck disable=SC2034 # no caller reads DL_MERGE_AMBIG; it is folded into DL_MERGE_UNPARSED below
    DL_MERGE_AMBIG="$DL_TOK_AMBIG"
    DL_MERGE_UNPARSED=0
    # shellcheck disable=SC2034 # the callers read DL_MERGE_UNPARSED
    [ "$DL_TOK_UNTERMINATED" = "1" ] || [ "$DL_TOK_AMBIG" = "1" ] && DL_MERGE_UNPARSED=1
    DL_MERGE_I=-1; DL_MERGE_E=-1; DL_MERGE_KIND=""
    DL_MERGE_OWN_BAD=0; DL_MERGE_OWN_WHY=""; DL_MERGE_GRAPHQL=0
    n=${#_DL_TOK[@]}
    while [ "$i" -lt "$n" ]; do
        kind=""
        # _dml_isgh 2: a variable command word, read as gh would be; a merge it makes is refused, never counted
        case "${_DL_TOK[$i]}" in gh|*/gh) _dml_isgh=1 ;; *) _dml_isgh=0 ;; esac
        if [ "$cp" = 1 ] || [ "${_DL_TOK[$i]}" = ";" ]; then _dml_cw_step "$i"; fi
        if [ "$_dml_isgh" -ge 1 ]; then
            if [ "${_DL_TOK[$((i + 1))]:-}" = "pr" ] && [ "${_DL_TOK[$((i + 2))]:-}" = "merge" ]; then kind="pr"; fi
            if [ "${_DL_TOK[$((i + 1))]:-}" = "api" ]; then kind=api; fi
            # flags between gh, pr and merge -- its PR and pin are read after `gh pr merge`, so
            # it is refused, never counted as a merge the guard checks
            if [ -z "$kind" ] && _dml_gh_gap_to "$i" merge "$_dml_isgh"; then
                if [ "$_dml_isgh" -eq 2 ]; then vw="${vw:-${_DL_TOK[$i]}}"
                else _dml_note_own "gh pr merge is written with words between gh, pr and merge (gh -R o/r pr merge), so its PR and pin cannot be read; put gh's flags after merge"
                fi
            fi
        fi
        if [ -n "$kind" ]; then
            seg_end=$i
            while [ "$seg_end" -lt "$n" ] && [ "${_DL_TOK[$seg_end]}" != ";" ]; do seg_end=$((seg_end + 1)); done
            if [ "$kind" = "api" ]; then
                kind=""; put=0
                for ((j = i; j < seg_end; j++)); do
                    t="${_DL_TOK[$j]}"
                    case "$t" in */pulls/[0-9]*/merge|pulls/[0-9]*/merge) kind=api ;; esac
                    case "$t" in
                        -XPUT|-Xput|--method=PUT|--method=put) put=1 ;;
                        -X|--method) case "${_DL_TOK[$((j + 1))]:-}" in PUT|put|Put) put=1 ;; esac ;;
                    esac
                done
                [ "$put" -eq 1 ] || kind=""
                # a GraphQL merge mutation is refused, never counted as a merge the guard checks; after a
                # variable only the REST PUT counts, since an unreadable query is a guess about gh
                # shellcheck disable=SC2034 # guard-risk-tier.sh reads DL_MERGE_GRAPHQL
                if [ -z "$kind" ] && [ "$_dml_isgh" -eq 1 ] && _dml_api_graphql_merge "$i" "$seg_end"; then
                    _dml_note_own "$_DML_GRAPHQL_WHY"; DL_MERGE_GRAPHQL=1
                fi
            fi
            if [ -n "$kind" ] && [ "$_dml_isgh" -eq 2 ]; then
                vw="${vw:-${_DL_TOK[$i]}}"
            elif [ -n "$kind" ]; then
                DL_MERGE_COUNT=$((DL_MERGE_COUNT + 1))
                _dml_note_piped "$i"
                if [ "$DL_MERGE_COUNT" -eq 1 ]; then
                    DL_MERGE_I=$i; DL_MERGE_E=$seg_end; DL_MERGE_KIND=$kind
                    for ((j = i; j < seg_end; j++)); do
                        t="${_DL_TOK[$j]}"
                        case "$t" in
                            --match-head-commit=*) DL_MERGE_PIN="${t#--match-head-commit=}" ;;
                            --match-head-commit) DL_MERGE_PIN="${_DL_TOK[$((j + 1))]:-}" ;;
                            -f|-F|--field|--raw-field)
                                pin="${_DL_TOK[$((j + 1))]:-}"
                                # shellcheck disable=SC2034 # the callers read DL_MERGE_PIN
                                case "$pin" in sha=*) DL_MERGE_PIN="${pin#sha=}" ;; esac ;;
                        esac
                    done
                fi
            fi
            [ "$_dml_isgh" -eq 2 ] && seg_end=$((i + 1))   # the rest of the segment is read as on a plain word
            i=$seg_end
        else
            i=$((i + 1))
        fi
    done
    _dml_own_command_scan
    # noted after the shape scan, so a command that scan refuses keeps its reason
    if [ -n "$vw" ]; then
        t="${vw%%$_DML_GOPEN}"
        _dml_note_own "the command word ${vw#"$t"} is a variable, so the guard cannot tell which program merges; spell gh as a plain word"
    fi
    return 0
}

# devloop_merge_pr_arg <command>: prints the PR of the FIRST merge invocation the scan finds (its first
# bare argument, flags and their values skipped; or the <n> of a REST pulls/<n>/merge); nothing if none.
devloop_merge_pr_arg() {
    local j t skip=0
    devloop_merge_scan "$1"
    [ "$DL_MERGE_COUNT" -ge 1 ] || return 0
    if [ "$DL_MERGE_KIND" = "api" ]; then
        for ((j = DL_MERGE_I; j < DL_MERGE_E; j++)); do
            t="${_DL_TOK[$j]}"
            case "$t" in */pulls/[0-9]*/merge) t="${t#*/pulls/}"; printf '%s\n' "${t%%/*}"; return 0 ;; esac
        done
        return 0
    fi
    for ((j = DL_MERGE_I + 3; j < DL_MERGE_E; j++)); do
        t="${_DL_TOK[$j]}"
        if [ "$skip" -eq 1 ]; then skip=0; continue; fi
        case "$t" in
            --body|-b|--subject|-t|--match-head-commit|--author-email|-A|-R|--repo|--body-file|-F) skip=1 ;;
            -*) ;;
            # A redirection word (`&>out.log`, `<<<`) is returned as-is: it never resolves to a
            # PR, so the guard fails closed. Skipping it would hand the guard the word AFTER the
            # operator -- a here-string `<<< 7` is stdin, not the PR gh merges.
            *) printf '%s\n' "$t"; return 0 ;;
        esac
    done
    return 0
}

# devloop_merge_repo <command>: prints the -R/--repo of the FIRST merge invocation the scan finds; nothing if none.
devloop_merge_repo() {
    local j t
    devloop_merge_scan "$1"
    [ "$DL_MERGE_COUNT" -ge 1 ] || return 0
    for ((j = DL_MERGE_I; j < DL_MERGE_E; j++)); do
        t="${_DL_TOK[$j]}"
        case "$t" in
            /repos/*/*/pulls/*|repos/*/*/pulls/*)
                t="${t#/}"; t="${t#repos/}"
                printf '%s/%s\n' "${t%%/*}" "$(printf '%s' "${t#*/}" | sed 's|/.*||')"; return 0 ;;
        esac
        case "$t" in
            --repo=*) printf '%s\n' "${t#--repo=}"; return 0 ;;
            -R|--repo) printf '%s\n' "${_DL_TOK[$((j + 1))]:-}"; return 0 ;;
        esac
    done
    return 0
}
