# shell-words.awk -- the shared shell-word reader, grown from jur-lex.awk,
# the lexer behind hook_leading_cd_target (lib/jurisdiction.sh). Reads a Bash tool command
# on stdin and prints its top-level token stream. Kept in its own file (run with awk -f) so no shell
# parser has to find the end of it. POSIX awk: runs under mawk, gawk and the BSD awk of macOS.
# Two output modes, one reader:
#   default (the jur-lex stream): the record format and the refusal rules documented above _jur_lex in
#     lib/jurisdiction.sh, byte for byte what jur-lex.awk printed; _jur_lex and hook_cd_records read it.
#     -v marks=1 (hook_cd_records): each r record carries its operator as a third field (`r<TAB><target><TAB><`, `<<<`, `>`, `>>`,
#     `<&` ...), and a heredoc opener also prints an r record with `<<`, so a reader can tell a segment whose stdin is fed.
#   -v sw=1 (lib/shell-words.sh): the extended stream documented there. Linear in the command's length under every awk: a long
#     line is read through a window, and words, bodies and escapes are built in chunks.
function err(r) { print "e\t" r; failed = 1; exit }
# esc(s): s with each backslash doubled and each tab and newline written as \t and \n, so a record
# stays one line. Built a run at a time: gsub replacement escapes differ between awks.
function esc(s,   r, b, q, ch, st, m, off, piece, pl) {
    if (!(index(s, "\\") || index(s, "\t") || index(s, "\n"))) return s
    # read in 1024-character pieces, so no substr runs over the whole word per character
    r = ""; b = ""; m = length(s)
    for (off = 1; off <= m; off += 1024) {
        piece = substr(s, off, 1024); pl = length(piece); st = 1
        for (q = 1; q <= pl; q++) {
            ch = substr(piece, q, 1)
            if (ch == "\\" || ch == "\t" || ch == "\n") {
                b = b substr(piece, st, q - st) (ch == "\\" ? "\\\\" : (ch == "\t" ? "\\t" : "\\n")); st = q + 1
            }
        }
        b = b substr(piece, st)
        if (length(b) > 1024) { r = r b; b = "" }
    }
    return r b
}
function out(s) { print s }
function push(t) { ct[++sp] = t; cdp[sp] = 0 }
function pop() { sp-- }
function popc(   k) {
    # a $( ) closing with a heredoc still pending at its level: bash and this reader may
    # disagree about where the body is, so refuse
    if (np > 0 && maxplev >= sp) for (k = 1; k <= np; k++) if (plev[k] >= sp) err("heredoc opener in a closed substitution")
    sp--
}
# a word's raw text is built in a chunk buffer (wb), flushed into wraw before wraw is read
function app(s) { if (inw) { wb = wb s; if (length(wb) > 1024) { wraw = wraw wb; wb = "" } } }
function startw() { if (!inw) { inw = 1; wraw = ""; wb = "" } }
function wflush() { if (wb != "") { wraw = wraw wb; wb = "" } }
function literal(s) {
    return !(index(s, "\047") || index(s, "\042") || index(s, "\\") || index(s, "$") || index(s, "`") || index(s, "\n") || index(s, "\t"))
}
function plaindelim(s) {
    return (s ~ /^[A-Za-z0-9_.-]+$/ || s ~ /^\047[A-Za-z0-9_.-]+\047$/ || s ~ /^"[A-Za-z0-9_.-]+"$/ || s ~ /^\\[A-Za-z0-9_.-]+$/)
}
function reg(dw,   d) {
    if (!plaindelim(dw)) err("heredoc delimiter is not a plain word")
    d = dw; gsub(/[\042\047\\]/, "", d)
    np++; pd[np] = d; pdash[np] = edash; plev[np] = sp; pq[np] = (d != dw)
    if (sp > maxplev) maxplev = sp
}
# the window: line holds part of the current line (KEEP characters already read, then at least LOOK
# ahead unless the line ends sooner); rest holds the part not yet in the window. fill() moves it on.
function fill(   cut, d) {
    if (rest == "" || len - i >= LOOK) return
    if (i > KEEP + 1) {
        cut = i - KEEP - 1
        d = substr(line, 1, cut)
        # the last character that is not a digit among those dropped (the heredoc glue test looks back)
        if (match(d, /[^0-9][0-9]*$/)) cutnd = substr(d, RSTART, 1)
        wcut = 1
        line = substr(line, cut + 1); i -= cut; escat -= cut
    }
    line = line substr(rest, 1, W); rest = substr(rest, W + 1); len = length(line)
}
function eol() { i = len + 1; rest = "" }
# sw mode: line[len] is a backslash that bash joins to the next line; drop it and read on there
function splice() {
    if (ln >= n) err("backslash-newline at the end of the input")
    line = substr(line, 1, len - 1); len--; ln++; rest = L[ln]; fill()
}
# pk(j): the character j places after line[i]. sw mode joins a backslash-newline at that place
# first; the caller has read line[i+1..i+j-1] as operator characters, so that backslash is unescaped.
function pk(j) {
    if (sw) while (i + j == len && rest == "" && substr(line, len, 1) == "\\") splice()
    return substr(line, i + j, 1)
}
# a backslash at line[i] in a context bash joins backslash-newline in: at the end of the line,
# continue (compat: setcont; sw: splice) and return 1
function bsnl() {
    if (i != len) return 0
    if (sw) splice(); else { setcont(); i++ }
    return 1
}
# a backslash-newline joins this line to the next: the character bash sees before the next
# line's first character is the one before the backslash (or, for a lone `\`, the one carried
# in from before), and it was escaped if an escape ended right there
function setcont() {
    if (len >= 2) { lp = substr(line, len - 1, 1); lpesc = (escln == lid && escat == len) }
    cont = 1
}
# fdnum(w): w is all digits and at most 2147483647, so bash reads it as an fd before < or >
function fdnum(w,   d) {
    if (w !~ /^[0-9]+$/) return 0
    d = w; sub(/^0+/, "", d)
    return (length(d) < 10 || (length(d) == 10 && d <= "2147483647"))
}
function chkexp() { if (expect != "") err("redirection without a target") }
# sval(raw): the value bash gives a word with no expansion in it -- quotes removed, backslash escapes
# and $'...' decoded -- and svok = 1; svok = 0 when the word holds an
# expansion, a $"..." (gettext may translate it), a glob, brace or tilde, or a $'...' escape this reader does not decode to plain ASCII
# (\u, \U, a byte above 127); a NUL ends the value, as bash ends the string there. A
# character-driven state machine, read in chunks.
function svput(s) { svb = svb s; if (length(svb) > 1024) { svv = svv svb; svb = "" } }
function sval(raw,   m, off, piece, pl, q, ch, again, h) {
    svv = ""; svb = ""; svok = 1; st = "T"; m = length(raw)
    for (off = 1; off <= m && svok; off += 1024) {
        piece = substr(raw, off, 1024); pl = length(piece)
        for (q = 1; q <= pl && svok; q++) {
            ch = substr(piece, q, 1)
            again = 1
            while (again && svok) {
                again = 0
                if (st == "T") {
                    if (ch == "\\") st = "TB"
                    else if (ch == "\047") st = "S"
                    else if (ch == "\042") st = "D"
                    else if (ch == "$") st = "T$"
                    else if (index("`*?[{~", ch)) svok = 0
                    else svput(ch)
                } else if (st == "TB") { svput(ch); st = "T" }
                else if (st == "S") { if (ch == "\047") st = "T"; else svput(ch) }
                else if (st == "D") {
                    if (ch == "\\") st = "DB"
                    else if (ch == "\042") st = "T"
                    else if (ch == "$") st = "D$"
                    else if (ch == "`") svok = 0
                    else svput(ch)
                } else if (st == "DB") {
                    if (ch == "$" || ch == "`" || ch == "\042" || ch == "\\") svput(ch); else svput("\\" ch)
                    st = "D"
                } else if (st == "D$") { if (ch == "\042") { svput("$"); st = "T" } else svok = 0 }
                else if (st == "T$") {
                    if (ch == "\047") st = "E"
                    else svok = 0   # $"..." may be translated by gettext: no value
                } else if (st == "E") {
                    if (ch == "\\") st = "EB"
                    else if (ch == "\047") st = "T"
                    else svput(ch)
                } else if (st == "EB") {
                    st = "E"
                    if (ch in ESC) svput(ESC[ch])
                    else if (ch ~ /[0-7]/) { st = "EO"; ev = ch + 0; ec = 1 }
                    else if (ch == "x") { st = "EX"; ev = 0; ec = 0 }
                    else if (ch == "c") st = "EC"
                    else if (ch == "u" || ch == "U") svok = 0
                    else svput("\\" ch)
                } else if (st == "EO") {
                    if (ch ~ /[0-7]/ && ec < 3) { ev = ev * 8 + ch; ec++ }
                    else { st = "E"; svchr(ev % 256); again = 1 }
                } else if (st == "EC") {
                    # \cX: the control character of X (\c? is DEL); a \c that ends the word stays
                    if (ch == "\047") { svput("\\c"); st = "T" }
                    else if (ch == "\\" || !(toupper(ch) in ORD)) svok = 0
                    else { st = "E"; svchr(ch == "?" ? 127 : ORD[toupper(ch)] % 32) }
                } else if (st == "EZ") {
                    # after a NUL bash drops the rest of the $'...'
                    if (ch == "\\") st = "EZB"; else if (ch == "\047") st = "T"
                } else if (st == "EZB") st = "EZ"
                else if (st == "EX") {
                    h = index("0123456789abcdef", tolower(ch))
                    if (h > 0 && ec < 2) { ev = ev * 16 + h - 1; ec++ }
                    else { st = "E"; if (ec == 0) svput("\\x"); else svchr(ev); again = 1 }
                }
            }
        }
    }
    if (st == "T$") { svput("$"); st = "T" }
    if (st != "T") svok = 0
    return svv svb
}
# a decoded byte: a NUL ends the $'...' value (bash drops the rest), a byte above 127 is not decoded
function svchr(v) { if (v == 0) st = "EZ"; else if (v > 127) svok = 0; else svput(CHR[v]) }
# outv(raw): the decoded-value field (a leading tab) for a static word in sw mode, else nothing
function outv(raw,   v) { v = sval(raw); return svok ? "\t" esc(v) : "" }
# sw mode's r record: target, operator, fd (the number or {name} written before it, else 0 for an
# input operator, 1 for an output one, 1+2 for &> and &>>), then the target's value when it is static
function outr(raw, op,   fd, v) {
    fd = rfd; v = outv(raw)
    if (fd == "") fd = (op ~ /^&/) ? "1+2" : ((op ~ /^</) ? "0" : "1")
    # `>&file` (no fd written, a static target that is no number and not -) is `&>file`
    if (rfd == "" && op == ">&" && svok && v !~ /^\t[0-9]+$/ && v != "\t-") fd = "1+2"
    out("r\t" esc(raw) "\t" op "\t" fd v)
    rfd = ""
}
function emit_word(   kind, v) {
    if (!inw) return
    wflush()
    inw = 0
    if (expect != "") {
        if (expect == "h") { reg(wraw); if (sw) outr(wraw, edash ? "<<-" : "<<"); else if (marks) out("r\t" esc(wraw) "\t<<") }
        else if (sw) outr(wraw, rop)
        else out("r\t" esc(wraw) (marks ? "\t" rop : ""))   # a redirection target: it can hold a $( ) that runs
        expect = ""; wraw = ""; return
    }
    if (wraw ~ /^[A-Za-z_][A-Za-z0-9_]*\+?=/) { out("w\tA\t" esc(wraw) (sw ? outv(wraw) : "")); return }
    if (literal(wraw)) { out("w\tL\t" wraw); return }
    if (length(wraw) >= 2) {
        v = substr(wraw, 2, length(wraw) - 2)
        if (substr(wraw, 1, 1) == "\047" && substr(wraw, length(wraw), 1) == "\047" && literal(v)) { out("w\tS\t" v); return }
        if (substr(wraw, 1, 1) == "\042" && substr(wraw, length(wraw), 1) == "\042" && literal(v)) { out("w\tS\t" v); return }
    }
    out("w\tX\t" esc(wraw) (sw ? outv(wraw) : ""))
}
# a `$` at line[i] in context t (T, C, D, A or P)
function dollar(t,   n2) {
    n2 = pk(1)
    if (n2 == "(") {
        if (pk(2) == "(") { push("A"); cdp[sp] = 2; app("$(("); i += 3; return }
        push("C"); cdp[sp] = 1; app("$("); i += 2; return
    }
    if (n2 == "{") { push("P"); app("${"); i += 2; return }
    if (n2 == "\047" || n2 == "\042") {
        if (t == "D") { app("$"); i++; return }
        if (t == "A" || t == "P") err("quote inside an arithmetic or parameter expansion")
        push(n2 == "\047" ? "E" : "D"); app("$" n2); i += 2; return
    }
    app("$"); i++
}
BEGIN {
    n = 0
    # the window (a test may shrink it with -v W=..., KEEP=..., LOOK=...; LOOK must stay >= 3)
    if (!W) W = 1024
    if (!KEEP) KEEP = 64
    if (!LOOK) LOOK = 8
    if (sw) {
        for (k = 1; k < 128; k++) { CHR[k] = sprintf("%c", k); ORD[CHR[k]] = k }
        ESC["a"] = CHR[7]; ESC["b"] = CHR[8]; ESC["e"] = CHR[27]; ESC["E"] = CHR[27]; ESC["f"] = CHR[12]
        ESC["n"] = "\n"; ESC["r"] = CHR[13]; ESC["t"] = "\t"; ESC["v"] = CHR[11]
        ESC["\\"] = "\\"; ESC["\047"] = "\047"; ESC["\042"] = "\042"; ESC["?"] = "?"
    }
}
{ L[++n] = $0 }
END {
    if (failed) exit
    sp = 0; inw = 0; wraw = ""; wb = ""; expect = ""; np = 0; maxplev = 0; edash = 0; rfd = ""; lid = 0
    ln = 1
    while (ln <= n) {
        line = ""; rest = L[ln]; len = 0; i = 1; wcut = 0; cutnd = ""; lid++
        if (!cont) { lp = " "; lpesc = 0 }   # a fresh line: its first character starts a word
        cont = 0
        while (1) {
            fill()
            if (i > len) break
            c = substr(line, i, 1)
            t = (sp > 0) ? ct[sp] : "T"
            if (t == "S") {
                app(c); i++
                if (c == "\047") pop()
                continue
            }
            if (t == "E" || t == "B") {
                if (c == "\\") {
                    # bash keeps a backslash-newline inside $'...' (sw mode); compat joins it
                    if (sw && t == "E" && i == len) { app(c); i++; continue }
                    if (bsnl()) continue
                    app(substr(line, i, 2)); i += 2; continue
                }
                app(c); i++
                if ((t == "E" && c == "\047") || (t == "B" && c == "`")) pop()
                continue
            }
            if (t == "D") {
                if (c == "\\") { if (bsnl()) continue; app(substr(line, i, 2)); i += 2; continue }
                if (c == "\042") { app(c); i++; pop(); continue }
                if (c == "`") { push("B"); app(c); i++; continue }
                if (c == "$") { dollar("D"); continue }
                app(c); i++; continue
            }
            if (t == "P") {
                if (c == "}") { app(c); i++; pop(); continue }
                if (sw && c == "\\" && i == len) { splice(); continue }
                if (c == "$") {
                    n2 = pk(1)
                    if (n2 == "{") { push("P"); app("${"); i += 2; continue }
                    if (n2 ~ /[A-Za-z_]/) { app(c); i++; continue }
                    err("unsupported parameter expansion")
                }
                if (c ~ /[A-Za-z0-9_#%:\/@*!?+=.,^~ \[\]-]/) { app(c); i++; continue }
                err("unsupported parameter expansion")
            }
            if (t == "A") {
                if (c == "(") { cdp[sp]++; app(c); i++; continue }
                if (c == ")") { cdp[sp]--; app(c); i++; if (cdp[sp] == 0) pop(); continue }
                if (sw && c == "\\" && i == len) { splice(); continue }
                if (c == "$") { dollar("A"); continue }
                if (c ~ /[A-Za-z0-9_ \t+*\/%<>=!&|^~?:,.#\[\]-]/) { app(c); i++; continue }
                err("unsupported character in arithmetic")
            }
            if (t == "C") {
                if (c == "\\") { if (bsnl()) continue; app(substr(line, i, 2)); i += 2; escln = lid; escat = i; continue }
                if (c == "\047") { push("S"); app(c); i++; continue }
                if (c == "\042") { push("D"); app(c); i++; continue }
                if (c == "`") { push("B"); app(c); i++; continue }
                if (c == "$") { dollar("C"); continue }
                # after `)` a `#` is a comment if the `)` closed a subshell, but part of a word if
                # it closed a `$( )`: refuse rather than guess
                if (c == "#") {
                    pch = (i == 1) ? lp : substr(line, i - 1, 1)
                    pesc = (i == 1) ? lpesc : (escln == lid && escat == i)
                }
                if (c == "#" && !pesc && pch == ")") err("# right after ) inside a substitution")
                # a `#` right after an escaped character (`a\ #b`) is part of that word
                if (c == "#" && !pesc && pch ~ /[ \t;&|(]/) { eol(); continue }
                if (c == "(") {
                    if (pk(1) == "(") { push("A"); cdp[sp] = 2; app("(("); i += 2; continue }
                    cdp[sp]++; app(c); i++; continue
                }
                if (c == ")") { cdp[sp]--; app(c); i++; if (cdp[sp] == 0) popc(); continue }
                if (c == "<" && pk(1) == "<" && pk(2) == "<") { app("<<<"); i += 3; continue }
                if (c == "<" && pk(1) == "<") {
                    p = i - 1
                    while (p >= 1 && substr(line, p, 1) ~ /[0-9]/) p--
                    pc = (p >= 1) ? substr(line, p, 1) : (wcut ? cutnd : "")
                    if (pc != "" && pc !~ /[ \t;&|(]/) err("heredoc opener glued to a word")
                    edash = 0
                    if (pk(2) == "-") { edash = 1; i += 3 } else i += 2
                    while (1) {
                        fill(); ch = substr(line, i, 1)
                        if (sw && ch == "\\" && i == len) { splice(); continue }
                        if (ch != " " && ch != "\t") break
                        i++
                    }
                    dw = ""; db = ""
                    while (1) {
                        fill()
                        if (i > len) break
                        ch = substr(line, i, 1)
                        if (sw && ch == "\\" && i == len) { splice(); continue }
                        if (ch ~ /[ \t;&|()<>]/) break
                        db = db ch; i++
                        if (length(db) > 1024) { dw = dw db; db = "" }
                    }
                    dw = dw db
                    reg(dw); app("<<" dw)
                    continue
                }
                app(c); i++; continue
            }
            # t == "T": the top level
            if (c == " " || c == "\t") { emit_word(); i++; continue }
            if (c == "\\") {
                if (bsnl()) continue
                startw(); app(substr(line, i, 2)); i += 2; continue
            }
            if (c == "#" && !inw) { eol(); continue }
            if (c == "\047") { startw(); app(c); push("S"); i++; continue }
            if (c == "\042") { startw(); app(c); push("D"); i++; continue }
            if (c == "`") { startw(); app(c); push("B"); i++; continue }
            if (c == "$") { startw(); dollar("T"); continue }
            if (c == ";") {
                n2 = pk(1)
                if (n2 == ";" || n2 == "&") err("case terminator at the top level")
                emit_word(); chkexp(); out("o\t;"); i++; continue
            }
            if (c == "&") {
                n2 = pk(1)
                emit_word(); chkexp()
                if (n2 == "&") { out("o\t&&"); i += 2; continue }
                if (n2 == ">") {
                    if (pk(2) == ">") { i += 3; rop = sw ? "&>>" : ">" } else { i += 2; rop = sw ? "&>" : ">" }
                    expect = "r"; rfd = ""; continue
                }
                out("o\t&"); i++; continue
            }
            if (c == "|") {
                n2 = pk(1)
                emit_word(); chkexp()
                if (n2 == "|") { out("o\t||"); i += 2; continue }
                if (n2 == "&") { out(sw ? "o\t|&" : "o\t|"); i += 2; continue }
                out("o\t|"); i++; continue
            }
            if (c == "(" || c == ")") err("subshell, group or function definition at the top level")
            if (c == "<" || c == ">") {
                nfd = ""   # the fd of this redirection; rfd still holds a pending target's own fd
                if (inw) {
                    wflush()
                    if (!sw) {
                        if (wraw !~ /^[0-9]+$/ || expect != "") err("redirection glued to a word")
                        inw = 0; wraw = ""
                    } else if (expect != "") {
                        # `>a>b` is two redirections; `>2>b` is a syntax error to bash, while after
                        # `>&` or `<&` a number is the target (`2>&1>f`)
                        if (wraw ~ /^[0-9]+$/ && rop != ">&" && rop != "<&") err("redirection glued to a redirection target")
                        emit_word()
                    } else if (fdnum(wraw) || wraw ~ /^\{[A-Za-z_][A-Za-z0-9_]*\}$/) {
                        # the fd it applies to: `2>`, `{fd}>`; a number past bash's int range is a word
                        nfd = wraw; if (nfd ~ /^[0-9]+$/) { sub(/^0+/, "", nfd); if (nfd == "") nfd = "0" }
                        inw = 0; wraw = ""
                    } else emit_word()                   # a glued word ends here: `a>f` is `a` then `>f`
                }
                rfd = nfd
                chkexp()
                if (c == "<" && pk(1) == "<" && pk(2) == "<") { i += 3; expect = "r"; rop = "<<<"; continue }
                if (c == "<" && pk(1) == "<") {
                    edash = 0
                    if (pk(2) == "-") { edash = 1; i += 3 } else i += 2
                    expect = "h"; continue
                }
                two = c pk(1)
                if (two == ">>" || two == ">|" || two == "<>" || two == ">&" || two == "<&") { i += 2; expect = "r"; rop = two; continue }
                rop = c; i++; expect = "r"; continue
            }
            startw(); app(c); i++
        }
        if (cont) { ln++; continue }
        # end of a line: a newline character in context t
        t = (sp > 0) ? ct[sp] : "T"
        if (t == "P" || t == "A") err("newline inside an arithmetic or parameter expansion")
        if (t == "T") { emit_word(); chkexp(); out("o\tnl") } else app("\n")
        if (np > 0) {
            if (t != "T" && t != "C") err("heredoc body after a newline inside quotes")
            for (k = 1; k <= np; k++) {
                if (plev[k] != sp) err("heredoc opener at another nesting level")
                found = 0; body = ""; bb = ""; bodyn = 0
                while (ln < n) {
                    ln++; chk = L[ln]
                    # an unquoted delimiter's body joins backslash-newline lines before bash
                    # compares them with the delimiter (`X\` + an empty line ends it): refuse
                    if (!pq[k] && match(chk, /\\+$/) && RLENGTH % 2) err("backslash-newline in an unquoted heredoc body")
                    if (pdash[k]) sub(/^\t+/, "", chk)
                    if (chk == pd[k]) { found = 1; break }
                    bb = bb (bodyn++ ? "\n" : "") L[ln]
                    if (length(bb) > 1024) { body = body bb; bb = "" }
                }
                if (!found) err("unterminated heredoc")
                out("h\t" (pq[k] ? "q" : "u") "\t" esc(body bb))
            }
            np = 0; maxplev = 0
        }
        ln++
    }
    if (sp > 0) err("unterminated quote or substitution")
    if (np > 0) err("heredoc without a body")
    emit_word(); chkexp()
    out("o\tend")
}
