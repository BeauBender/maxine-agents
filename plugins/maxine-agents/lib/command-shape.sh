# shellcheck shell=bash
# lib/command-shape.sh -- helpers for reading a Bash tool command as text.
# SOURCED, not executed; bash 3.2 safe. Shared by
# hooks/check-pre-pr.sh and hooks/stamp-tests-green.sh so both look at the
# same "what would actually execute" view of a command.

# strip_data_heredocs <command> -- prints the command with the BODY of every
# plain-data heredoc removed, so a heredoc that merely MENTIONS a command
# (`cat <<EOF ... gh pr create ... EOF`) is not mistaken for running it. A
# heredoc fed to an interpreter (bash/sh/zsh/eval) would execute its body
# and is left untouched.
strip_data_heredocs() {
    local awk_prog
    # (read, not $(cat <<...): bash 3.2 scans a heredoc body inside $( ) for quotes and parentheses)
    IFS= read -r -d '' awk_prog <<'AWK_PROG' || :
# Prints the command with the body of every plain-data heredoc removed. Rules:
# - Quote-aware: a `<<` starts a heredoc only outside "...", '...' and $'...' (whose
#   backslash escapes are honoured). Quote state carries across lines.
# - `<<<` (a here-string) and a `<<` in a `#` comment open no heredoc.
# - Nor does a `<<` inside arithmetic, an expansion, a subscript or `[[ ]]` (`$((1<<X))`,
#   `${x:-<<X}`, `a[1<<X]=1`), which may span lines. These constructs are
#   tracked with a stack of closers across lines; inside one, every `(`, `{`, `[` and
#   backquote nests and only the matching closer pops, so a stray closer leaves the
#   construct open (over-reads, never closes early). A `<<` while one is open opens no
#   heredoc and stops the scan of its line, leaving the construct open for good.
# - A backquote at the top level opens such a construct too (`` `cat <<X` `` has an empty
#   body in bash).
# - An opener line ending in a backslash opens no heredoc; its "body" stays in the command
#   (over-reads, never hides).
# - A subshell or `$(...)` is no such context: `$(cat <<'EOF'` still opens one.
# - A `<<` after `NAME=(` on its line opens none: bash rejects it as a syntax error and then
#   runs the following lines as commands.
# - A body still open at EOF means something was mis-parsed: the ORIGINAL command is
#   printed unchanged, so the callers fail closed.
BEGIN { in_body = 0; delim = ""; strip_tabs = 0; q = ""; n = 0; sp = 0 }
{
    orig[++n] = $0
    line = $0
    if (in_body) {
        chk = line
        # an unquoted delimiter's body joins backslash-newline lines before bash compares
        # them with the delimiter: a body line ending in an odd backslash run is a mis-parse
        # risk, so fail closed
        if (!dquoted && chk ~ /\\$/) { nb = 0; while (nb < length(chk) && substr(chk, length(chk) - nb, 1) == "\\") nb++; if (nb % 2) bad = 1 }
        if (strip_tabs) sub(/^\t+/, "", chk)
        if (chk == delim) { in_body = 0; delim = "" }
        next
    }
    len = length(line)
    hd = 0
    for (i = 1; i <= len; i++) {
        c = substr(line, i, 1)
        if (q == "\042") {
            if (c == "\\") i++
            else if (c == "\042") q = ""
            continue
        }
        if (q == "\047") {
            if (c == "\047") q = ""
            continue
        }
        if (q == "E") {
            if (c == "\\") i++
            else if (c == "\047") q = ""
            continue
        }
        if (c == "\\") { i++; continue }
        if (c == "$" && substr(line, i + 1, 1) == "\047") { q = "E"; i++; continue }
        if (c == "\042" || c == "\047") { q = c; continue }
        two = substr(line, i, 2)
        if (sp > 0) {
            top = stk[sp]
            if ((top == "))" && two == "))") || (top == "]]" && two == "]]")) { sp--; i++; continue }
            if (c == top) { sp--; continue }
            if (c == "(") { stk[++sp] = ")"; continue }
            if (c == "{") { stk[++sp] = "}"; continue }
            if (c == "[") { stk[++sp] = "]"; continue }
            if (c == "`") { stk[++sp] = "`"; continue }
        } else {
            # `)` too: `(true)# <<X` is a comment to bash; treating a glued `#` as one only
            # over-reads
            if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;&|()]/)) break
            if (two == "((") { stk[++sp] = "))"; i++; continue }
            if (two == "[[") { stk[++sp] = "]]"; i++; continue }
            if (two == "${" || two == "$[") { stk[++sp] = (two == "${") ? "}" : "]"; i++; continue }
            if (c == "[" && i > 1 && substr(line, i - 1, 1) ~ /[A-Za-z0-9_]/) { stk[++sp] = "]"; continue }
            if (c == "`") { stk[++sp] = "`"; continue }
        }
        if (c == "<" && two == "<<") {
            if (sp > 0) break
            if (substr(line, i, 3) == "<<<") { i += 2; continue }
            rest = substr(line, i)
            if (match(rest, /^<<-?[ \t]*[\047\042]?[A-Za-z_][A-Za-z0-9_]*[\047\042]?/)) {
                matched = substr(rest, 1, RLENGTH)
                prefix = substr(line, 1, i - 1)
                is_dash = (matched ~ /^<<-/)
                d = matched
                dq = (matched ~ /[\047\042]/)
                sub(/^<<-?[ \t]*/, "", d)
                gsub(/[\047\042]/, "", d)
                if (prefix ~ /(^|[^A-Za-z0-9_])(bash|sh|zsh|eval)([^A-Za-z0-9_]|$)/) break
                # inside a compound assignment (`x=(a <<X`) bash reports a syntax error and runs
                # the "body" lines as commands: open no heredoc (over-reads)
                if (prefix ~ /[A-Za-z0-9_\]]\+?=\(/) break
                hd = 1
                break
            }
            i++
        }
    }
    out[n] = line
    # an opener line ending in an unescaped backslash continues onto the next line, which
    # bash reads as part of the command, not the body: open no heredoc
    if (hd) { nb = 0; while (nb < length(line) && substr(line, length(line) - nb, 1) == "\\") nb++; if (nb % 2) hd = 0 }
    if (hd) { in_body = 1; delim = d; strip_tabs = is_dash; dquoted = dq }
}
END {
    if (in_body || bad) { for (j = 1; j <= n; j++) print orig[j]; exit }
    for (j = 1; j <= n; j++) if (j in out) print out[j]
}
AWK_PROG
    printf '%s' "$1" | awk "$awk_prog"
}

# strip_quoted_spans <command> -- prints the command with the CONTENTS of
# every "..." and '...' span blanked (the quotes stay; a multi-line span
# collapses onto one line), so text that is merely quoted -- a commit
# message that mentions `scripts/test.sh` on its own line -- cannot be
# mistaken for a command. $'...' spans honour their backslash escapes, and a
# `#` comment is dropped to the end of its line (either one would
# desync the quote state, so an apostrophe swallowed the commands after it).
# Run it AFTER strip_data_heredocs. An unterminated quote swallows the rest
# of the command (fails toward "not a command").
strip_quoted_spans() {
    local awk_prog
    # (read, not $(cat <<...): bash 3.2 scans a heredoc body inside $( ) for quotes and parentheses)
    IFS= read -r -d '' awk_prog <<'AWK_PROG' || :
BEGIN { q = ""; first = 1 }
{
    line = $0; len = length(line); o = ""; escend = 0
    if (!bcont) { lp = " "; lpesc = 0 }   # after a backslash-newline, bash's previous character carries over
    bcont = 0
    for (i = 1; i <= len; i++) {
        c = substr(line, i, 1)
        if (q == "\042") {
            if (c == "\\") i++
            else if (c == "\042") { q = ""; o = o c }
            continue
        }
        if (q == "\047") {
            if (c == "\047") { q = ""; o = o c }
            continue
        }
        if (q == "E") {
            if (c == "\\") i++
            else if (c == "\047") { q = ""; o = o c }
            continue
        }
        if (c == "\\") {
            if (i == len) { if (len >= 2) { lp = substr(line, len - 1, 1); lpesc = (escend == len) }; bcont = 1 }
            o = o c substr(line, i + 1, 1); i++; escend = i + 1; continue
        }
        # a comment ends the line: an apostrophe in it opens no quote. Not after `)`:
        # `$(x)#'` glues the `#` to the word and its quote opens; not right after an escaped
        # character either: `a\ #x` is one word
        if (c == "#") {
            pch = (i == 1) ? lp : substr(line, i - 1, 1)
            pesc = (i == 1) ? lpesc : (i == escend)
            if (!pesc && pch ~ /[ \t;&|(]/) break
        }
        if (c == "$" && substr(line, i + 1, 1) == "\047") { q = "E"; o = o c "\047"; i++; continue }
        if (c == "\042" || c == "\047") q = c
        o = o c
    }
    if (!first && !cont) printf "\n"
    printf "%s", o
    first = 0
    if (q != "") { cont = 1; next }
    cont = 0
}
END { printf "\n" }
AWK_PROG
    printf '%s' "$1" | awk "$awk_prog"
}

# Residual: devloop_cmd_runs_gh_pr, and check-pre-pr's REST create reader that
# devloop_cmd_mentions_gh_api_pulls feeds, read no run-time-decoded text (`base64 -d | sh`, `printf '\x..' | sh`),
# and the merge guard (lib/merge-cmd.sh) reads no escaped or quote-split merge verb inside sh -c / eval (`bash -c 'gh
# pr m\erge 6'`, `m""erge`): obfuscation, out of scope.
# devloop_cmd_runs_gh_pr <command> <verb> -- rc 0 when the command RUNS
# `gh pr <verb>`: `gh` is the command word, i.e. it sits at the start
# of the command or right after a separator (`&&` `||` `;` `|` a lone `&`
# `(` or a newline), optionally behind any of `env`, `command`, `exec`,
# `nohup`, `time`, `sudo`, `nice`, `stdbuf`, `timeout <duration>` (each with
# -flags, a flag possibly taking the next word as its value: `env -u NAME`,
# `exec -a NAME`), a keyword (`then`, `do`, `{`, `!`, `coproc` ...) and
# leading VAR=value assignments
# (a value may be quoted, backslash-escaped or a $( ) / backtick / ${ } with
# blanks in it: `X="a b"`), and optionally path-prefixed
# (`/opt/homebrew/bin/gh`). gh accepts its own flags before
# `pr` (`gh -R o/r pr create`) and the verb's flags between `pr` and the verb
# (`gh pr --head x create`), so each of those two gaps may hold -flags, each
# with an optional value word; a word starting with `$`, a quote or a
# backquote counts as a flag too (it may expand to one). Over-reading here
# only sends a command on to the hook's own checks, which fail closed. A
# bare mention (`echo gh pr create`, `grep 'gh pr create' f`, a commit
# message) is not a command word and does not match. Pass the output of
# strip_data_heredocs, not the raw command, so a data heredoc that merely
# mentions the command is skipped. <verb> is a literal word (create, merge)
# or a fixed alternation such as '(create|new)'; it is spliced into an ERE, so
# callers must never pass hook input or any other regex metacharacters.
# _devloop_gh_cmd_re -- sets _dl_ghpre (a separator, wrappers and the gh command word, as above) and
# _dl_ghgap (gh's flags with an optional value word), the pieces of devloop_cmd_runs_gh_pr's pattern
_devloop_gh_cmd_re() {
    local sep wrap gh asg flg
    sep='(^|&&|\|\||;|\||&|\()'
    asg='[A-Za-z_][A-Za-z0-9_]*[+]?=([^[:space:]"'\''`$\\]|\\.|"([^"\\]|\\.)*"|'\''[^'\'']*'\''|\$\([^)]*\)|`[^`]*`|\$\{[^}]*\}|\$)*'
    flg='(-[^[:space:]]*([[:space:]]+[^-[:space:]][^[:space:]]*)?[[:space:]]+)*'
    wrap="(${asg}[[:space:]]+|(env|command|exec|nohup|time|sudo|nice|stdbuf)[[:space:]]+${flg}|timeout[[:space:]]+${flg}[^-[:space:]][^[:space:]]*[[:space:]]+|(if|then|elif|else|while|until|do|coproc|!|\{)[[:space:]]+)*"
    gh='([^[:space:]]*/)?gh'
    _dl_ghpre="${sep}[[:space:]]*${wrap}${gh}"
    _dl_ghgap='([[:space:]]+[-$"'\''`][^[:space:]]*([[:space:]]+[^[:space:]]+)?)*'
}
# _devloop_nl_semi <text> -- sets _dl_norm to the text with each newline written as `;`, with no fork (a failed
# `tr` emptied it and the matcher passed). bash 3.2 copies the rest of the text on each match of ${s//P/R}, so a text
# over 1 KB is replaced in C-locale pieces of 32 bytes. A newline byte is never part of a multibyte character in any
# locale (no byte of a multibyte UTF-8, Shift-JIS, Big5, GBK or EUC character is below 0x30), so none needs the whole text.
_devloop_nl_semi() {
    local LC_ALL=C IFS=$' \t\n' s="$1" nl=$'\n' n i=0 p
    local -a out=()
    n=${#s}
    case "$s" in *"$nl"*) ;; *) _dl_norm=$s; return 0 ;; esac
    if [ "$n" -le 1024 ]; then _dl_norm=${s//"$nl"/;}; return 0; fi
    while [ "$i" -lt "$n" ]; do p=${s:i:32}; out[${#out[@]}]=${p//"$nl"/;}; i=$((i + 32)); done
    printf -v _dl_norm '%s' "${out[@]}"
}
devloop_cmd_runs_gh_pr() {
    local term
    _devloop_nl_semi "$1"
    term='([[:space:];&|)]|$)'
    # an assignment value: unquoted characters, an escape, "..." (escapes honoured), '...', $( ), `...`, ${ };
    # a wrapper's -flags (each with an optional value word); timeout also takes its duration word; a
    # keyword (then, do, `{`, `!`, coproc ...) is a command position too: _devloop_gh_cmd_re
    _devloop_gh_cmd_re
    [[ "$_dl_norm" =~ ${_dl_ghpre}${_dl_ghgap}[[:space:]]+pr${_dl_ghgap}[[:space:]]+${2}${term} ]]
}

# devloop_cmd_mentions_gh_api_pulls <text> -- rc 0 when the text, with its quotes and backslashes removed (and each
# backslash-newline joined), holds the whole words gh and api and the letters pulls: the cheap filter that sends a
# command to check-pre-pr's REST create reader. It reads no shape -- quoted values, positions and
# methods are the lexer-based reader's (_cpp_api_word in hooks/check-pre-pr.sh, a regex segment cut
# at a `(`, `;`, `&`, `|` or newline inside a quoted field let a create through) -- so over-matching here only
# costs a lexer run. No fork.
devloop_cmd_mentions_gh_api_pulls() {
    local t bnl='\
' w='(^|[^A-Za-z0-9_.-])'
    case "$1" in *pulls*) ;; *) return 1 ;; esac
    t=${1//"$bnl"/}; t=${t//\'/}; t=${t//\"/}; t=${t//\\/}
    [[ "$t" =~ ${w}gh([^A-Za-z0-9_.-]|$) ]] && [[ "$t" =~ ${w}api([^A-Za-z0-9_.-]|$) ]] && [[ "$t" == *pulls* ]]
}
