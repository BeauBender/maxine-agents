# cd-words.awk -- the cd/pushd/`git -C` targets and CDPATH assignments of a command, for hook_cd_records (lib/hook-eval.sh).
# POSIX awk (mawk, gawk, BSD awk). Invariant: a literal target the base scan would judge is always judged; hook_cd_records adds
# a base-equivalent raw scan (hook-eval.sh _hook_cd_literal_union) beside these records.
# mode=tok: stdin is lib/shell-words.awk's token stream (format above _jur_lex in lib/jurisdiction.sh). Only real words count: `cd`/`pushd`
#   in command position (after an operator, assignments, a keyword, or a `command`/`builtin`/`time`/`nohup` wrapper), then its first non-option
#   word, and `-C <dir>` after git; quoted arguments, heredocs and prose are data. A command it cannot read prints `F`: the caller reads the raw text.
# mode=raw: stdin is lines `W<TAB><word>` (a raw-scan target) and `P<TAB><value>` (a CDPATH value, or `?`); -v names="..." lists the names the raw text assigns.
# Output, one record per line:
#   T<TAB><dir>     a literal target, unquoted ($HOME and ~ expanded, $PWD read as `.`)
#   B<TAB><clause>  a target whose destination cannot be told: the caller blocks (fail closed)
#   C<TAB><value>   a CDPATH value, unquoted; `?` when it cannot be read
#   F               (mode=tok) read the raw text instead

BEGIN {
    FS = "\t"; home = ENVIRON["HOME"]; nt = 0; nc = 0; flag_f = 0; cmdpos = 1; want = 0; segcmd = ""; nctx = ""
    lastwrap = ""; sawend = 0; nsub = 0
    # mode=raw only: names= (hook_cmd_assigned_names, space-separated) is every name the raw text
    # visibly assigns, `@pos` when it may set the positional parameters, `@noperl` when that could not
    # be read (every $VAR then fails). mode=tok tracks assignments on its own real words
    if (mode == "raw") { nn = split(names, na, " "); for (i = 1; i <= nn; i++) assigned[na[i]] = 1 }
    # the shell's own result variables: set by a match, read, getopts, mapfile, coproc, the last
    # argument, pushd and cd -- never the caller's value
    ns = split("BASH_REMATCH REPLY _ OPTARG OPTIND MAPFILE COPROC DIRSTACK OLDPWD PIPESTATUS", sa, " ")
    for (i = 1; i <= ns; i++) shellset[sa[i]] = 1
}
# strictly(nm): rc 1 when a $nm in a target cannot be read as the caller's own value
function strictly(nm) { return (nm in assigned) || (nm in shellset) || ("@noperl" in assigned) || ("@nameref" in assigned) }
function whyvar(nm) {
    if (nm in assigned) return "$" nm ", a variable the command assigns"
    if (nm in shellset) return "$" nm ", a variable the shell itself sets"
    if ("@nameref" in assigned) return "$" nm ", a variable a nameref (declare -n) in the command may set"
    return "$" nm ", a variable it cannot check without perl"
}

function dec(s,   r, i, n, ch) {
    if (index(s, "\\") == 0) return s
    r = ""; n = length(s)
    for (i = 1; i <= n; i++) {
        ch = substr(s, i, 1)
        if (ch == "\\" && i < n) {
            i++; ch = substr(s, i, 1)
            if (ch == "n") ch = "\n"; else if (ch == "t") ch = "\t"
        }
        r = r ch
    }
    return r
}
# loose(w): the word with its quotes and backslashes dropped -- what a command word spells
function loose(w) { gsub(/[\042\047\\]/, "", w); return w }
function bad(why) { AK = "bad"; AR = why; return 0 }
function skip() { AK = "skip"; return 0 }
# analyze(w, isval): sets AK (lit|skip|bad), AV (the value) and AR (the reason). isval: a CDPATH value
# (no tilde expansion here: the judge expands ~ per entry)
function analyze(w, isval,   i, n, ch, c2, q, v, j, nm, base) {
    n = length(w); v = ""; q = ""
    if (n > (isval ? 65536 : 4096)) return bad("a word over " (isval ? 65536 : 4096) " characters")
    for (i = 1; i <= n; i++) {
        ch = substr(w, i, 1)
        if (q == "s") {
            if (ch == "\047") q = ""
            else if (ch == "\\") return bad("a backslash")
            else v = v ch
            continue
        }
        if (ch == "\\") return bad("a backslash")
        if (ch == "\047" && q == "") { q = "s"; continue }
        if (ch == "\042") { q = (q == "d") ? "" : "d"; continue }
        if (ch == "`") return skip()
        if (ch == "$") {
            c2 = substr(w, i + 1, 1)
            if (c2 == "(") return skip()
            if (c2 == "\047" && q == "") return bad("ANSI-C $'...' quoting")
            if (c2 == "\042" && q == "") continue        # $"..." is "..."
            nm = ""
            if (c2 == "{") {
                j = index(substr(w, i + 2), "}")
                if (j == 0) return bad("an unclosed ${")
                nm = substr(w, i + 2, j - 1); i = i + 1 + j
            } else if (c2 ~ /[A-Za-z_]/) {
                j = i + 1
                while (j <= n && substr(w, j, 1) ~ /[A-Za-z0-9_]/) { nm = nm substr(w, j, 1); j++ }
                i = j - 1
            } else if (c2 ~ /[0-9@*#]/) {
                nm = c2
            } else if (c2 ~ /[?$!-]/) {
                return skip()
            } else {
                v = v "$"; continue
            }
            # positional parameters: unknown unless the command may set them (`set --`, a function)
            if (nm ~ /^[#!]?[0-9@*#]/) {
                if ("@pos" in assigned) return bad("$" nm ", a positional parameter the command may set")
                if ("@noperl" in assigned) return bad("$" nm ", a positional parameter it cannot check without perl")
                return skip()
            }
            base = nm; sub(/^[#!]/, "", base)
            if (match(base, /^[A-Za-z_][A-Za-z0-9_]*/)) base = substr(base, 1, RLENGTH); else base = ""
            # assigned first: a command that sets HOME or PWD itself decides what they hold
            if (base != "" && strictly(base)) return bad(whyvar(base))
            if (nm == "HOME") { if (home == "") return skip(); v = v home; continue }
            if (nm == "PWD") { v = v "."; continue }
            return skip()
        }
        if (q == "") {
            if (ch ~ /[*?[]/) return bad("an unquoted glob")
            if (ch == "{") return bad("a brace")
            if (ch == "<" || ch == ">") return bad("a redirection glued to it")
            if (ch == "~" && i == 1 && !isval) {
                j = index(w "/", "/")
                if (j == 2) {
                    if (strictly("HOME")) return bad("~ while " whyvar("HOME"))
                    if (home == "") return skip()
                    v = home; continue
                }
                return bad("a ~user, ~+ or ~- form")
            }
        }
        v = v ch
    }
    if (q != "") return bad("a quote it opens and does not close")
    if (v ~ /[\n\t]/) return bad("a name holding a newline")
    if (v == "" && !isval) return bad("an empty word")
    AK = "lit"; AV = v
    return 1
}
# oneline(s): s with each newline and tab shown as \n and \t, so a B record stays one line
function oneline(s,   r, i, n, ch) {
    if (s !~ /[\n\t]/) return s
    r = ""; n = length(s)
    for (i = 1; i <= n; i++) {
        ch = substr(s, i, 1)
        if (ch == "\n") r = r "\\n"; else if (ch == "\t") r = r "\\t"; else r = r ch
    }
    return r
}
function addt(raw, kind) {
    if ((kind SUBSEP raw) in seen) return
    seen[kind SUBSEP raw] = 1
    nt++; tr[nt] = raw; tk[nt] = kind
}
function addc(raw) { nc++; cv[nc] = raw }
function endseg() {
    if (want == 1 && sawopt) addt("", "noarg")
    want = 0; cmdpos = 1; segcmd = ""; nctx = ""; segfed = 0; pv = 0; nref = 0; lastwrap = ""; wrapseg = 0; shpend = 0; shname = 0; skipval = 0; findseg = 0; argn = 0; lookup = 0
}

mode == "raw" {
    if ($1 == "N") nlbad = 1
    if ($1 == "W") addt($2, "R")
    else if ($1 == "P") addc($2)
    next
}

# --- mode=tok -------------------------------------------------------------------------------------
$1 == "e" { flag_f = 1; exit }
$1 == "o" {
    if ($2 == "end") sawend = 1
    if (shpend && (shname || segfed)) { flag_f = 1; exit }
    endseg()
    if ($2 == "|") segfed = 1   # the next segment reads the pipe (`|&` is an `|` record too)
    next
}
# a redirection that feeds stdin (marks=1 gives the operator): <, <<<, a heredoc, <&, <>
$1 == "r" { if ($3 ~ /^</) segfed = 1; next }
$1 == "h" { next }
# A target is analysed word by word as bash would expand it. It blocks (B) on a backslash, an unquoted glob or brace, a glued
# redirection, ANSI-C $'...' quoting, an unclosed quote, a ~user/~+/~- form, a $VAR the command assigns (HOME or PWD too, and
# then ~), a positional parameter when the command may set them, an empty word, or a name holding a newline. Any other $VAR, a $( )
# or a backtick substitution skips the target (a residual). Tok mode prints F (raw scan) for: a refused command (an `e` record) or a
# stream with no `o end` record; a command word that runs a string or stream as code in another process (a shell, ssh, sudo, env,
# xargs, find -exec, an interpreter: `cat x | sh`); in every segment but a lookup (`command -v`, which, type, man ...), a word naming
# a shell or interpreter, or built by an expansion (`$SHELL`), followed after options by a code flag (-c, -lc, -e, --command, --eval),
# or still waiting for code at the segment's end (no flag, no script file, -s included: it reads stdin); inside a known external
# wrapper's segment (timeout, stdbuf, flock, nice, setsid, nohup ...) any shell, interpreter or expansion-built word; a command word that
# runs code in this shell other than as itself (`.`/source, eval, exec, trap, alias, function, select, coproc, enable, shopt, mapfile -C,
# fc, bind, complete, caller); and a command word built by an expansion (`"$PY" -m pytest`), as which command runs is unknown. A
# residual: a command word whose expansion is itself cd (`x=cd; $x <dir>`) shows no cd to any text reader. A cd in a child process
# ($( ), a pipeline stage, `( )`) moves only that child.
# Variables: tok mode tracks assignments on its own real words (NAME=, read/export/declare/local/typeset/readonly/for/getopts NAME,
# printf -v NAME, ${NAME:=} anywhere, set/shift for positionals), so prose assigns nothing. After a nameref (`declare -n`) every $VAR
# in a target blocks; a word naming CDPATH in a segment that can assign it makes a relative target unplaceable. The shell's own result
# variables (BASH_REMATCH, REPLY, $_, OPTARG, OPTIND, MAPFILE, COPROC, DIRSTACK, OLDPWD, PIPESTATUS) always count as set.
$1 == "w" {
    ty = $2; raw = $3
    # a real word naming CDPATH may change it: an unquoted word or an assignment anywhere (`x=CDPATH`
    # for a later nameref), and any word of a command that can assign it (`for CDPATH in ...`, `declare
    # -n x=CDPATH`, `read CDPATH`). Not a quoted argument (S or X) of a command that cannot assign it
    # (`--body "unset CDPATH first"`), not an expansion that only reads it (`$CDPATH`, `${CDPATH:-x}`,
    # `${#CDPATH}`; `${CDPATH:=x}` is markdefaults'), not `unset CDPATH`, and not a longer name (CDPATH_X)
    if (index(raw, "CDPATH") && nctx != "unset" && !(ty == "A" && raw ~ /^CDPATH\+?=/)) {
        cpw = raw; gsub(/\$CDPATH|\$\{#?CDPATH([^}=]|:[^=])?[^}]*\}/, "", cpw)
        if (cpw ~ /(^|[^A-Za-z0-9_])CDPATH([^A-Za-z0-9_]|$)/ \
            && (ty == "L" || ty == "A" || segcmd ~ /^(declare|local|typeset|export|readonly|read|printf|getopts|for)$/)) addc("?")
    }
    lw = (length(raw) <= 256) ? loose(dec(raw)) : ""
    # after a shell or interpreter word: its options (and an option's value: -o pipefail, --rcfile f)
    # up to the first other word; a code flag among them runs a string (`bash -l -c`): the raw scan
    if (shpend) {
        if (skipval) skipval = 0
        else if (lw ~ /^(-[A-Za-z]*[ceE][A-Za-z]*|--command|--eval)$/) { flag_f = 1; exit }
        else if (lw ~ /^[-+][oO]$|^--(rcfile|init-file)$/) skipval = 1
        # stdin named as the script file is no script file
        else if (lw !~ /^[-+]/ && lw !~ /^(\/dev\/stdin|\/dev\/fd\/0|\/proc\/self\/fd\/0)$/) shpend = 0
    }
    # ${NAME:=...} / ${NAME=...} assign NAME in this shell, wherever the word is
    if (ty == "X" && index(raw, "${")) markdefaults(raw)
    if (want == 3) { if (segcmd == "git") addt(raw, ty); want = 0; next }
    if (want == 1 || want == 2) {
        if (want == 1 && ty == "L" && raw == "--") { want = 2; next }
        if (want == 1 && ty != "A" && loose(dec(raw)) ~ /^-./) { sawopt = 1; next }
        addt(raw, ty); want = 0; next
    }
    if (ty == "L" || ty == "S") val = raw
    else if (length(raw) <= 64) val = loose(dec(raw))
    else val = ""
    # b: val after its last "/". Not sub(/.*\//, "", b): macOS awk (onetrue awk 20200816) tries that
    # unanchored longest match from every position, so it is quadratic -- 7 s on a 40 KB quoted
    # argument with no "/" -- and val (an L or S word) has no length bound
    b = val; if (index(b, "/")) { nb = split(b, bparts, "/"); b = bparts[nb] }
    # an assignment whose subscript the lexer did not type A (`a[${i}]=x`) is still an assignment
    if (ty == "X" && cmdpos && raw ~ /^[A-Za-z_][A-Za-z0-9_]*\[[^]]*\]\+?=/) ty = "A"
    if (ty == "A") {
        nm = raw; sub(/\+?=.*/, "", nm); sub(/\[.*/, "", nm)
        assigned[nm] = 1
        if (nm == "CDPATH") { v = raw; sub(/^[^=]*=/, "", v); addc(v) }
        if (nref) assigned["@nameref"] = 1
        next
    }
    # an argument word: a shell or interpreter word may take a code flag next; xargs, env, sudo, ssh
    # and find -exec take a command; inside an external wrapper's segment (timeout, stdbuf, flock,
    # taskset ...: its option values cannot be told from its command) any such word is read as code
    # inside a wrapper's segment every argument type is tested (`timeout 9 "bash" -c`), and
    # one built by an expansion (`nice -n 5 $SHELL -c`) may be a shell: the raw scan
    if (!cmdpos && wrapseg) {
        if (ty == "X" && raw ~ /[$`]/) { flag_f = 1; exit }
        lb = lw; sub(/.*\//, "", lb)
        if (lb ~ /^(bash|sh|zsh|dash|ksh|mksh|ash|fish|csh|tcsh|busybox|python|python2|python3|perl|ruby|node|osascript|expect|eval|source|xargs|env|sudo|doas|ssh|su)$/) { flag_f = 1; exit }
    }
    if (!cmdpos && !lookup && ty != "A") {
        # (a lookup -- which, type, command -v, man ... -- never runs its argument; a shell word that is only an
        # argument counts through the code-flag rule: `grep bash f` is data)
        lb = lw; sub(/.*\//, "", lb)
        if (lb ~ /^(bash|sh|zsh|dash|ksh|mksh|ash|fish|csh|tcsh|busybox|python|python2|python3|perl|ruby|node|osascript|expect)$/) {
            shpend = 1; skipval = 0; shname = 1
        }
        # segment-wide: any word of any quoting that names a shell or interpreter (above),
        # or that an expansion builds (`uv run "$SHELL" -c`, `chronic $SHELL -c`), followed by a code
        # flag after its options runs a string: the raw scan
        if (ty == "X" && raw ~ /[$`]/ && !shpend) { shpend = 1; skipval = 0; shname = 0 }
    }
    if (!cmdpos && ty == "L") {
        if (raw !~ /^-/) argn++
        if (b ~ /^(xargs|env|sudo|doas|ssh|su|watch|parallel|script|tmux|screen|eval|source)$/ && (wrapseg || b !~ /^(eval|source)$/)) { flag_f = 1; exit }
        if (b == "find") findseg = 1
        if (findseg && raw ~ /^-(exec|execdir|ok|okdir)$/) { flag_f = 1; exit }
    }
    if (cmdpos) {
        # a command word built by an expansion (`$PY`, `${GIT:-git}`, `"$(command -v python3)"`): which
        # command runs is not known, so the raw scan reads the text (`x=cd; $x
        # <dir>`, which no text shows, stays a residual)
        if (ty == "X" && raw ~ /[$`]/) { flag_f = 1; exit }
        # the options of `command`/`builtin`/`time`, which run builtins in this shell; `command -v`/`-V`
        # only looks its argument up
        if (lastwrap == "command" && b ~ /^-[a-zA-Z]*[vV]/) { lastwrap = ""; cmdpos = 0; segcmd = "command"; lookup = 1; next }
        if (lastwrap && b ~ /^-/) next
        if (b ~ /^(then|do|else|elif|if|while|until|!|\{|\}|time|command|builtin)$/) {
            lastwrap = (b ~ /^(time|command|builtin)$/) ? b : ""
            next
        }
        # an external wrapper execs a program, which cannot run the cd builtin: the rest of its segment
        # is the wrapped command, read for shells and interpreters only (above)
        if (b ~ /^(nohup|timeout|gtimeout|nice|ionice|stdbuf|setsid|flock|taskset|chrt|numactl|prlimit|unbuffer|caffeinate|systemd-run|setarch|linux32|linux64|nsenter|unshare|chroot|firejail|fakeroot|proxychains|proxychains4)$/) {
            lastwrap = ""; cmdpos = 0; segcmd = b; wrapseg = 1
            next
        }
        lastwrap = ""; cmdpos = 0; segcmd = b
        # a command word that runs a string or a stream as code in another process (`bash -c ...`,
        # `cat x | sh`, `python3 x.py`): the raw scan reads the text instead
        if (b ~ /^(eval|bash|sh|zsh|dash|ksh|mksh|ash|fish|csh|tcsh|busybox|ssh|su|sudo|doas|xargs|env|watch|parallel|script|tmux|screen|find|python|python2|python3|perl|ruby|node|osascript|expect)$/) { flag_f = 1; exit }
        # a command word that runs code in this very shell later or elsewhere: a trap, an alias, a
        # function, `.`, select/coproc, a callback (mapfile -C), a loaded builtin, history and bindings
        if (b ~ /^(\.|source|eval|exec|trap|alias|unalias|function|select|coproc|enable|shopt|mapfile|readarray|fc|bind|complete|compgen|caller)$/) { flag_f = 1; exit }
        if (b == "set" || b == "shift") assigned["@pos"] = 1
        if (b ~ /^(which|type|whereis|hash|man|info|whatis|apropos)$/) lookup = 1
        if (b == "cd" || b == "pushd") { want = 1; sawopt = 0; next }
        if (b ~ /^(read|export|declare|local|typeset|readonly|for|getopts|printf|unset)$/) nctx = b
        next
    }
    if (segcmd == "git" && ty == "L" && raw == "-C") { want = 3; next }
    if (nctx ~ /^(declare|local|typeset)$/ && raw ~ /^-[A-Za-z]*n/) { nref = 1; assigned["@nameref"] = 1 }
    if (nctx != "" && nctx != "unset") {
        if (nctx == "printf") { if (raw == "-v") pv = 1; else if (pv) { assigned[val] = 1; pv = 0 }; next }
        if (val ~ /^[A-Za-z_][A-Za-z0-9_]*$/) assigned[val] = 1
        if (nctx == "for") nctx = ""
    }
    next
}
# markdefaults(w): mark each NAME of a ${NAME:=...} / ${NAME=...} in w as assigned (at most 256, then
# every $VAR fails: a word built to make this scan slow is not read further)
function markdefaults(w,   t, nm) {
    t = w
    while (match(t, /\$\{[A-Za-z_][A-Za-z0-9_]*:?=/)) {
        nm = substr(t, RSTART + 2, RLENGTH - 2); sub(/:?=$/, "", nm)
        assigned[nm] = 1
        if (nm == "CDPATH") addc("?")
        if (++nsub > 256) { assigned["@nameref"] = 1; return }
        t = substr(t, RSTART + RLENGTH)
    }
}

END {
    # a token stream cut short (the lexer was stopped by its time box) is no reading of the command
    # a shell or interpreter word whose watch is still open at the end -- no code flag and
    # no script file after it (`uv run bash <<< '...'`, `... | uv run bash`, `bash -s`) -- reads its code
    # from stdin
    if (shpend && (shname || segfed)) flag_f = 1
    if (flag_f || (mode != "raw" && !sawend)) { print "F"; exit }
    if (nlbad) print "B\tcds to a quoted word holding a newline, a tab or a command separator (; & |), so where it goes cannot be told"
    if (want == 1 && sawopt) addt("", "noarg")
    for (i = 1; i <= nt; i++) {
        if (tk[i] == "noarg") { print "B\tuses a cd option with no directory after it (it goes to $HOME, or wherever an option says)"; continue }
        w = tr[i]
        if (tk[i] == "S") { AK = "lit"; AV = w; if (w == "") { AK = "bad"; AR = "an empty word" } }
        else if (tk[i] == "R") analyze(w, 0)
        else analyze(dec(w), 0)
        if (AK == "lit" && AV == "-") { AK = "bad"; AR = "the bare word - (cd - goes to $OLDPWD)" }
        if (AK == "lit") print "T\t" AV
        else if (AK == "bad") print "B\tcds to '" oneline(tk[i] == "R" ? w : dec(w)) "', which has " AR ", so where it goes cannot be told"
    }
    for (i = 1; i <= nc; i++) {
        if (cv[i] == "?") { print "C\t?"; continue }
        analyze(mode == "raw" ? cv[i] : dec(cv[i]), 1)
        if (AK == "lit") print "C\t" AV; else print "C\t?"
    }
}
