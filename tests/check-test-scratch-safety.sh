#!/bin/bash
# tests/check-test-scratch-safety.sh -- guard for LOOP255 (#449): a selftest's scratch setup must fail
# closed. `tmp=$(mktemp -d ...)` with no failure exit leaves tmp empty when mktemp fails (TMPDIR
# unwritable), `cd ""` stays put, tmp becomes the checkout, and the EXIT trap's `rm -rf "$tmp"` deletes it.
#
# SCOPE. This guard targets ACCIDENTAL unsafe idioms in the tests our own agents write. Deliberately
# obfuscated invocations -- a command built from variables (`MK=mktemp; "$MK" -d`), `mk\temp`, `mk'te'mp`,
# `${m}temp`, code piped or sourced from a generated string -- are out of scope: no static lint can close
# those, and review does.
#
# It is an ALLOWLIST of canonical forms, not a deny-list of spellings: anything that touches mktemp, a
# scratch-variable cd re-resolve, a trap or a trap-named cleanup function either matches a canonical form
# below or is a violation. Scanned: tests/check-*.sh, tests/lib/*.sh, tests/run-all.sh, tests/e2e-*.sh (this
# file excluded: its selftest fixtures spell the defects). One awk pass per file tokenizes the shell (quotes,
# $(...), backticks, comments, heredocs) so a word inside a string or comment is never mistaken for code.
# Command words are normalised first (`/bin/rm`, `\rm`, `"rm"` all count as rm; `builtin X` / `command X` and the
# wrappers `nice|nohup|sudo|env|exec|timeout|xargs X` count as X, LOOP261), and any `eval` whose text names
# trap/rm/mktemp/cd, or assigns a scratch name from ANY scanned file (the whole-scan set, LOOP261), is a violation
# ("no eval in scratch handling").
#
#   rule     canonical form (every other use is a violation)
#   -------  ----------------------------------------------------------------------------------------------
#   mktemp   a line with mktemp as a command (any spelling: command/env/path/backtick/quoted) must be the
#            WHOLE line:
#              VAR=$(mktemp [-d] ("<template>" | -t <name>)) || { echo "<msg>" >&2; exit|return N; }
#              VAR=$(mktemp [-d] ("<template>" | -t <name>)) || exit|return N               (N = 1..9)
#            <template> is a quoted string without $(...) or backticks. No local/export/readonly (the
#            builtin's rc masks mktemp's), no `|| true`, no `|| exit 0`, no chained statements.
#   prose    a quoted mention of mktemp is prose only under report/ok/bad/echo/printf/denied/allowed/
#            check_contains/check_eq/fail/pass/skip (any argument) or run_case (its 1st argument, the label; its
#            2nd is run), or in a `for ... in` list, and only when the statement is not piped into
#            sh/bash/eval/source/. . A heredoc fed to bash/sh/eval is code and is scanned like code.
#   cd       a cd/pushd whose operand is a scratch variable (assigned from mktemp in that file, or from a cd
#            re-resolve of one), inside a pwd-producing $(...) / backtick, must be exactly
#              X=$(cd "${SCRATCH:?}" && pwd[ -P]) || exit N      (no suffix: not "$tmp/", "$tmp"/., "${tmp}/x")
#            Any bare-variable operand re-resolved through pwd needs "${V:?}", scratch or not. `pushd $scratch`
#            needs ${..:?}. `cd "$tmp"; tmp=$PWD` / `tmp=$(pwd)` on a scratch variable is a violation.
#   trap     every `trap` command is one of
#              trap '<item>[; <item>...]' SIG...     items: rm -rf "${V:?}"[/sub] | rm -f "$V" |
#                                                    devloop_remove_shadows "$V" | kill|wait "$V" 2>/dev/null |
#                                                    chmod -R u+rwx "$V" 2>/dev/null | [ -z|-n "${V:-}" ] |||&& <item> |
#                                                    if [ -n "${V:-}" ] / then <item> / fi  (optionally command -p rm)
#              trap NAME SIG...                      NAME defined in the same file as NAME() or `function NAME`
#              trap - SIG...  /  trap '' SIG...      removal-free
#            SIG is one of EXIT INT TERM ALRM HUP QUIT XFSZ (no `0`, no `--`, no quoted function name).
#   body     in EVERY definition of each function a trap names, and in each helper function (same file) those
#            bodies call (one level), each statement containing rm / find / unlink / -delete, or a bare $VAR as
#            the command, must be   rm -rf "${V:?}"[/sub] [2>/dev/null]  (or rm -f "$V").
#   assign   a scratch variable is assigned ONLY by its canonical mktemp line and its canonical cd re-resolve
#            line: any other `V=`, `V+=`, `for V in`, `read ... V`, `printf -v V`, `declare|typeset|export|
#            readonly|let V=`, `getopts ... V`, the array-reading builtins `V` is a violation ("scratch var reassigned; use a
#            new name"), unless it sits in a function that has `local V` (or `declare|typeset V` without -g) before
#            it. `unset V` is fine (`${V:?}` then aborts at trap time). A multi-line `V=$(` re-resolve is rejected.
#   scratch  in every rm -rf "${V:?}" (trap item or body) V is in the file's scratch set -- assigned from mktemp,
#            or cd-re-resolved from one -- and the subpath is only [A-Za-z0-9._/*-] with no `..` segment: "${HOME:?}", "${tmp:?}/.." and "${tmp:?}/$sub"
#            are violations.
#
#   sourced  (rule 6, LOOP256) a function in a tests/lib/*.sh file must not assign a scratch name without `local`:
#            the scratch set is built across the WHOLE scan (every file's mktemp-assigned and cd-re-resolved
#            names), and any non-`local` assignment to one of those names inside a lib function changes the
#            caller's global through dynamic scope. A lib's own deliberate global is an explicit `libglobal` EXC.
#   rmvar    (rule 7, LOOP256) every recursive rm (`rm -r*`, `-fr`, `-R`) anywhere in the scan -- bare, behind
#            command/builtin/nice/nohup/sudo/env/exec/timeout/xargs, or after a leading redirection (`2>/dev/null rm`,
#            `>| /dev/null rm`; LOOP261) -- whose operand STARTS with a variable
#            must spell it "${V:?}" -- `rm -rf "${tmp:?}"`, `"${tmp:?}/sub"`, `"${1:?}"` (a positional $1.., not $0,
#            is fine here, LOOP261) -- inside or outside a trap or cleanup function; an operand starting with a literal
#            (`/tmp/x.$n`) is not checked. No operand may hold a `..` segment (`"${tmp:?}/.."`, `../x`; LOOP261).
#   unclosed (fail-closed backstop, LOOP256) the reader ending the file inside a quote, ${...}, $(...) or a
#            trailing backslash is a violation, for the same reason as `heredoc` below.
#   heredoc  (fail-closed backstop, LOOP256) a heredoc still open at end of file is a violation: the tokenizer
#            lost the rest of the file, so it is reported instead of silently skipped.
#
# Known limits (reviewed, out of scope):
#   (i)   A function defined in a tests/check-*.sh or other sourced file OUTSIDE tests/lib is only checked per
#         file; rule 6 covers the tests/lib helpers. The plugin libs a test sources (`plugins/*/lib/*.sh`,
#         `plugins/*/scripts/*.sh`) are not scanned at all: they are shipped code with their own selftests, and
#         scanning them would subject them to every rule here (LOOP261 kept them out).
#   (ii)  Rule 5 rejects assignments inside subshells, $(...), env-prefix assignments (`V=x cmd`) and
#         `f() ( ... )` even though they cannot change the parent shell: conservative by design.
#   (iii) Nested function definitions, `select V in ...` and `(( V = ... ))` are not checked.
#   (iv)  Deliberate obfuscation (see SCOPE above).
#   (v)   Deletes inside a literal `bash -c '...'` body and `find -delete` are not scanned by rule 7 (it reads `rm`
#         as the command word of a statement, resolved behind the listed wrappers). Behind a wrapper the reader
#         skips option words, the separate value of a listed short option (`env -u X`, `sudo -u X`, `nice -n N`,
#         `timeout -s S`, `xargs -I R`, ...), `NAME=value` words, a timeout duration and redirections (a bare
#         operator's target too: `nice > /dev/null rm`, `sudo <<< x rm`); any other separate option value
#         (`xargs --max-args 2 rm`) is read as the command word and that delete is not checked.
#   (vi)  Quotes inside `${...}` and inside an array literal `=( ... )` are tracked (LOOP261: `${v:-'a}b'}` ends at its
#         own brace, `arr=( ')' )` at its own parenthesis; inside both `$'it\'s'` is an ANSI-C quote (escapes honoured),
#         and inside `=( ... )` an unquoted `#` at a word start is a comment). Such a quote is read within ONE line: a
#         quote opened inside `${...}` or `=( ... )` and still open at the end of its line is an `[unclosed]` violation
#         (the reader drops it and reads on).
#   (vii) A `<<` followed by a digit is read as a shift only while an unquoted `((` opened earlier on the SAME line
#         is still open at the `<<` (`$((1 << 2))`, `(( x = 1 << 2 ))`; judged within that line, no cross-line
#         state); there a non-numeric operand (`$((1 << n))`) is read as a heredoc and fails closed as
#         `[heredoc] ... never closes`. Anywhere else `<<` + a digit is a heredoc operator (`cat <<1E`,
#         `(( y = 1 )); cat <<1`, `echo "(("; cat <<1`).
#   (viii) Rule 7 does not require the variable of a PLAIN recursive delete to be in the scratch set: at LOOP261 the
#         tree held ~45 legitimate `rm -rf "${work:?}/..."`-style deletes of sub-directories kept in their own
#         variables (`work`, `pc23`, `lock_dir`, `ctmp`, `shim_root`, ...), so a plain `rm -rf "${HOME:?}"` passes
#         rule 7 (its `..` check does apply). The scratch-set check runs on trap items and cleanup bodies (rule 5).
# A cd re-resolve line is canonical only for its own scratch dir: X == Y (in place), or X a NEW name that was
# never assigned before in the file (X then joins the scratch set). `tmp=$(cd "${repo_root:?}" && pwd -P)` is not.
#
# Exceptions (EXC below): exact whole-line matches against the comment-stripped line, each tagged with the ONE
# rule it exempts and justified; plus one heredoc (tag AND consumer command: a `sed` line with no pipe into a
# shell) of scanner fixture text. Helper functions are followed ONE level (a helper's own helpers are not).
# Usage: check-test-scratch-safety.sh [root]   (root defaults to this checkout; with a root the selftest is
# skipped, which also keeps the selftest's own child run from recursing).
# bash-3.2-safe (no arrays, no process substitution); awk is POSIX (no gensub, no delete-array, no intervals).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

root="${1:-$repo_root}"
fail=0
report() { # <name> <rc: 0 = ok>
    if [ "$2" -eq 0 ]; then echo "PASS - $1"; else echo "FAIL - $1"; fail=$((fail + 1)); fi
}

# rule|file|kind|value      kind=line: the comment-stripped, trimmed line; kind=heredoc: "<TAG>|<consumer>"
EXC='mktemp|tests/check-marketplace-readiness.sh|line|_fx=$(mktemp -d "${TMPDIR:-/tmp}/mkt-donor.XXXXXX") || _fx=""
mktemp|tests/lib/no-gh-path.sh|line|_ngp_shadow=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-gh.XXXXXX") || _ngp_shadow=""
mktemp|tests/lib/no-tool-path.sh|line|_npt_shadow=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-$_npt_tool.XXXXXX") || _npt_shadow=""
libglobal|tests/lib/no-tool-path.sh|line|_npt_shadow=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-$_npt_tool.XXXXXX") || _npt_shadow=""
mktemp|tests/lib/hermetic-git.sh|line|_devloop_hermetic_logs=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hermetic-logs.XXXXXX") || {
mktemp|tests/check-escalate-card.sh|line|(cd "$work" && TMPDIR="/nonexistent/x" "$esc" FIX999 br "no mktemp" >/dev/null 2>"$tmp/esc5c.err")
cd|tests/lib/no-gh-path.sh|line|_ngp_rec=$(CDPATH= cd -P "$_ngp_shadow" 2>/dev/null && pwd -P) || _ngp_rec="$_ngp_shadow"
cd|tests/lib/no-tool-path.sh|line|_npt_rec=$(CDPATH= cd -P "$_npt_shadow" 2>/dev/null && pwd -P) || _npt_rec="$_npt_shadow"
body|tests/e2e-swift-hello.sh|line|/*"$RUN_ID"*|/*e2e-*) rm -rf "${_ck_f1:?}" 2>/dev/null || true ;;
mktemp|tests/check-no-pid-tempfiles.sh|heredoc|FIXTURE|sed'
# - marketplace-readiness:191 and the two shadow-dir libs: `|| VAR=""` leaves VAR empty; every consumer tests
#   `[ -n ... ]` before touching it (the marketplace trap is `if [ -n "${_fx:-}" ]; then rm -rf "${_fx:?}"; fi`).
# - check-escalate-card.sh:122 passes the prose "no mktemp" as an argument to the script under test.
# - the two shadow libs' `_rec=$(CDPATH= cd -P "$shadow" ... && pwd -P) || _rec="$shadow"`: a best-effort
#   physical-path lookup whose failure falls back to the (already non-empty, mktemp-created) path itself.
# - libglobal no-tool-path.sh:72: `_npt_shadow` is the lib's own deliberate global (its `_npt_` prefix is private
#   to the lib; the caller's cleanup reads it back through MAXINE_AGENTS_SHADOW_LIST). No check file assigns that name.
# - hermetic-git.sh:92 opens a multi-line `|| { echo ...; exit 1; }` block whose exit is on the next lines.
# - e2e-swift-hello.sh cleanup: _ck_f1 is a path read back from the run's own tracked-scratch log; the `case`
#   arm only lets paths containing the run id or `e2e-` (so never empty) reach the rm.
# - check-no-pid-tempfiles.sh <<'FIXTURE' consumed by sed: text fed to the pid-tempfile scanner, never executed
#   (a `bash <<FIXTURE` there would NOT be exempt).

read -r -d '' AWKPROG <<'AWKEOF'
# One pass per file: tokenize shell (quotes, $(), backticks, heredocs) into lines + statements, then apply the
# four allowlist rules. Output: one violation per line.
BEGIN {
    NM = "[A-Za-z_][A-Za-z0-9_]*"
    RM1 = "(command -p )?rm -rf \"[$][{]" NM ":[?][^}\"]*[}](/[A-Za-z0-9._/*-]*)?\""
    RM2 = "(command -p )?rm -f \"[$]" NM "\""
    I3 = "devloop_remove_shadows \"[$]" NM "\""
    I4 = "(kill|wait) \"[$]" NM "\" 2>/dev/null"
    I5 = "chmod -R u[+]rwx \"[$]" NM "\" 2>/dev/null"
    ANYREM = "(" RM1 "|" RM2 "|" I3 "|" I4 "|" I5 ")"
    GATE = "\\[ -[zn] \"[$][{]" NM ":-[}]\" \\] (\\|\\||&&) "
    ITEM = "^(" ANYREM "|" GATE ANYREM "|if \\[ -n \"[$][{]" NM ":-[}]\" \\]|then " ANYREM "|fi)$"
    SIGS = "^(EXIT|INT|TERM|ALRM|HUP|QUIT|XFSZ)( (EXIT|INT|TERM|ALRM|HUP|QUIT|XFSZ))*$"
    FNREM = "^(" RM1 "|" RM2 ")( 2>/dev/null)?$"
    DOTDOT = "(^|[/\"])[.][.]([/\"]|$)"
    TPL = "(-t [A-Za-z0-9._-]+|\"([^\"`$\\\\]|[$][{][^}]*[}]|[$]" NM ")*\")"
    MSG = "\"([^\"`$\\\\]|[$][{]0##[*]/[}])*\""
    MKCANON = "^" NM "=[$]\\(mktemp( -d)? " TPL "\\) \\|\\| ([{] echo " MSG " >&2; (exit|return) [1-9]; [}]|(exit|return) [1-9])$"
    # inert command words: a quoted mention of mktemp under one of these is prose, not a command (unless the
    # statement is piped into a shell). run_case only treats its FIRST argument (the label) as prose: it runs its 2nd.
    n = split("report ok bad echo printf denied allowed check_contains check_eq fail pass skip", ia, " ")
    for (k = 1; k <= n; k++) INERT[ia[k]] = 1
    INERT1["run_case"] = 1
    n = split("sh bash zsh dash ksh eval source .", ia, " ")
    for (k = 1; k <= n; k++) SHELLS[ia[k]] = 1
    # wrappers whose next non-option word is the real command (LOOP261), like builtin/command; WOPT lists each
    # wrapper's short options that take a SEPARATE value (that value is skipped too)
    n = split("nice nohup sudo env exec timeout xargs", ia, " ")
    for (k = 1; k <= n; k++) WRAP[ia[k]] = 1
    WOPT["env"] = "u S C P"; WOPT["sudo"] = "u g h p C r t U D T R"; WOPT["nice"] = "n"; WOPT["timeout"] = "s k"
    WOPT["xargs"] = "I n P L s d E a R S"; WOPT["exec"] = "a"
    EXC = ENVIRON["GUARD_EXC"]
    n = split(EXC, ea, "\n")
    for (k = 1; k <= n; k++) if (ea[k] != "") EX[ea[k]] = 1
}
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function nrm(w) { gsub(/['"\\]/, "", w); sub(/^.*\//, "", w); return w }
function exempt(rule, file, kind, val) { return ((rule "|" file "|" kind "|" val) in EX) }
function viol(rule, ln, msg, txt) { printf "%s:%d: [%s] %s: %s\n", file, ln, rule, msg, txt }

function newframe(kind) {
    sp++; fpa[sp] = 0; fk[sp] = kind; fpd[sp] = (kind == "U") ? 1 : 0
    fcmd[sp] = ""; fexp[sp] = 1; ftxt[sp] = ""; fsl[sp] = 0; fdang[sp] = 0; fwc[sp] = 0
    fwd[sp] = ""; fwu[sp] = ""; fwq[sp] = ""; fqm[sp] = 0; fpb[sp] = 0; fpbq[sp] = 0; fpaq[sp] = 0; fpaw[sp] = 0
    fpend[sp] = ""; fprevpend[sp] = ""; fpipe[sp] = 0; fprev[sp] = ""; fg[sp] = 0; fwl[sp] = 0; fws[sp] = 0; fskip[sp] = 0
}
# rec(name, kind): remember a shell-variable assignment (kind assign|for|read|printf|getopts|decl|local)
function rec(name, kind, wl) {
    if (inhd || !(name ~ /^[A-Za-z_][A-Za-z0-9_]*$/)) return
    an++; an_name[an] = name; an_line[an] = (wl > 0) ? wl : ln; an_kind[an] = kind
}
function endstmt(f, sepc) {
    if (ftxt[f] != "" && !inhd) {
        sn++; sline[sn] = fsl[f]; stxt[sn] = ftxt[f]; scmd[sn] = fcmd[f]; sdang[sn] = fdang[f]
    }
    if (ftxt[f] != "" || fcmd[f] != "") {
        if (sepc == "|") { fprevpend[f] = fpend[f]; fpipe[f] = 1 } else { fprevpend[f] = ""; fpipe[f] = 0 }
    }
    ftxt[f] = ""; fcmd[f] = ""; fexp[f] = 1; fdang[f] = 0; fsl[f] = 0; fwc[f] = 0; fpend[f] = ""; fprev[f] = ""; fg[f] = 0; fskip[f] = 0
}
function markpend(list,    m, a, k) {
    m = split(list, a, " ")
    for (k = 1; k <= m; k++) lact[a[k] + 0] = 1
}
# ansic(w): 1 when a quote following w opens $'...': the run of `$` right before it is odd once an escaping
# backslash is accounted for (`$$'a\'` and `\$'a\'` are plain quotes)
function ansic(w,    k, run, b) {
    k = length(w); while (k > 0 && substr(w, k, 1) == "$") k--
    run = length(w) - k; b = 0
    while (k > 0 && substr(w, k, 1) == "\\") { b++; k-- }
    if (b % 2) run--
    return (run % 2 == 1)
}
# arith_open(col): 1 when an unquoted `((` opened earlier on the CURRENT line (curline) is still open at column col --
# a stateless, per-line test (LOOP261: a closed `(( y = 1 ))` or a quoted `"(("` no longer counts). There a `<<`
# followed by a digit is a shift; anywhere else `<<` + a digit is a heredoc operator (`cat <<1E`). col 0 = unknown
# (the word began on an earlier line): read as a heredoc.
function arith_open(col,    j, c, sq, dq, d) {
    if (col < 1) return 0
    sq = 0; dq = 0; d = 0
    for (j = 1; j < col; j++) {
        c = substr(curline, j, 1)
        if (sq) { if (c == "'") sq = 0; continue }
        if (c == "\\") { j++; continue }
        if (dq) {    # `"$((x << 2))"` is live arithmetic inside double quotes (LOOP261 round 2); a bare `"(("` is text
            if (c == "$" && substr(curline, j + 1, 2) == "((") { d++; j += 2; continue }
            if (c == ")" && substr(curline, j + 1, 1) == ")" && d > 0) { d--; j++; continue }
            if (c == "\"") dq = 0
            continue
        }
        if (c == "'") { sq = 1; continue }
        if (c == "\"") { dq = 1; continue }
        if (c == "(" && substr(curline, j + 1, 1) == "(") { d++; j++; continue }
        if (c == ")" && substr(curline, j + 1, 1) == ")" && d > 0) { d--; j++; continue }
    }
    return (d > 0)
}
# hdpos(w, col): position of an unquoted `<<` (not part of `<<<`) inside word w, or 0; col is the line column of w's
# first character (0 when unknown), so the shift test is judged at the `<<` itself
function hdpos(w, col,    j, n, c, sq, dq) {
    n = length(w); sq = 0; dq = 0
    for (j = 1; j < n; j++) {
        c = substr(w, j, 1)
        if (sq) { if (c == "'") sq = 0; continue }
        if (c == "\\") { j++; continue }
        if (dq) { if (c == "\"") dq = 0; continue }
        if (c == "'") { sq = 1; continue }
        if (c == "\"") { dq = 1; continue }
        if (c == "<" && substr(w, j + 1, 1) == "<" && substr(w, j + 2, 1) != "<" && (j == 1 || substr(w, j - 1, 1) != "<") && !(substr(w, j + 2) ~ /^-?[0-9]/ && arith_open(col ? col + j - 1 : 0))) return j
    }
    return 0
}
function finishword(f,    w, u, q, act, cw, w2, cmdn, nm0, wl, hp, col) {
    w = fwd[f]
    if (w == "") return
    wl = fwl[f]; col = (wl == ln) ? fws[f] : 0
    u = fwu[f]; q = fwq[f]
    fwd[f] = ""; fwu[f] = ""; fwq[f] = ""
    if (hdwait && !inhd) {
        hdwait = 0
        if (hdarith && w ~ /^[0-9]/) { hdarith = 0; return }    # `(( x << 2 ))`: a shift, not a heredoc tag
        hdarith = 0; hdnext = w; gsub(/['"\\]/, "", hdnext); return
    }
    if (!inhd && (hp = hdpos(w, col)) > 1) {
        # `cat<<EOF`, `cmd >f<<EOF`: finish the part before the operator as its own word, then read the operator
        fwd[f] = substr(w, 1, hp - 1); fwu[f] = fwd[f]; fwq[f] = ""
        finishword(f)
        w = substr(w, hp); if (col) col += hp - 1
    }
    if (!inhd && ((w ~ /^<<-?[^<]/ && !(w ~ /^<<-?[0-9]/ && arith_open(col))) || w == "<<" || w == "<<-")) {
        t = substr(w, 3); hddash = 0
        if (substr(t, 1, 1) == "-") { hddash = 1; t = substr(t, 2) }
        if (t == "") { hdwait = 1; hdarith = arith_open(col) } else { hdnext = t; gsub(/['"\\]/, "", hdnext) }
        hdcons = fcmd[f]
        return
    }
    cw = nrm(w)
    if (fexp[f]) {
        # before the command word is known (at statement start, or behind builtin/command/a WRAP word): a redirection is
        # not a command. An attached one (`2>/dev/null`, `>f`, `&>f`, `<<<"x"`) is one word; a bare operator (`>`, `2>>`,
        # `>|`, `>&`, `&>`, `<<<`) takes the NEXT word as its target, skipped through fskip (rounds 3-4)
        if (fskip[f]) { fskip[f] = 0; return }
        if (w ~ /^[0-9]*(<|>|>>|<>|>\||>&|<&|<<<)$/ || w ~ /^&>>?$/) { fskip[f] = 1; return }
        if (w ~ /^[0-9]*[<>]/ || w ~ /^&>/) return
    }
    if (fexp[f] == 2) {
        # after `builtin` / `command` / a WRAP word (LOOP261): skip option words (and the separate value of a listed
        # short option), NAME=value words and a timeout duration; the next word is the real command -- itself
        # possibly a wrapper (`exec env X=1 cmd`)
        if (w ~ /^-/) { if (w ~ /^-[A-Za-z]$/ && index(" " WOPT[fcmd[f]] " ", " " substr(w, 2) " ")) fskip[f] = 1; return }
        if (w ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || (fcmd[f] == "timeout" && w ~ /^[0-9]/)) return
        if (w ~ /^"?[$][{]?[A-Za-z_][A-Za-z0-9_]*[}]?"?$/) fdang[f] = 1
        fexp[f] = (cw in WRAP) ? 2 : 0; fcmd[f] = cw; ftxt[f] = ""; fwc[f] = 0; w = cw
        if (cw in SHELLS && fpipe[f]) { markpend(fprevpend[f]); if (hdnext != "" || hdwait) hdbad = 1 }
    } else if (fexp[f]) {
        if (w ~ /^[A-Za-z_][A-Za-z0-9_]*[+]?=/) { nm0 = w; sub(/[+]?=.*$/, "", nm0); rec(nm0, "assign", wl); return }
        if (w == "if" || w == "then" || w == "else" || w == "elif" || w == "while" || w == "until" || w == "do" || w == "!" || w == "time" || w == "{" || w == "}") return
        fcmd[f] = cw
        if (cw == "builtin" || cw == "command" || (cw in WRAP)) fexp[f] = 2; else fexp[f] = 0
        if (w ~ /^"?[$][{]?[A-Za-z_][A-Za-z0-9_]*[}]?"?$/) fdang[f] = 1
        if (cw in SHELLS && fpipe[f]) { markpend(fprevpend[f]); if (hdnext != "" || hdwait) hdbad = 1 }
        if (fexp[f] == 0 && cw ~ /^(rm|find|unlink)$/) fdang[f] = 1
        w = cw
    }
    if (ftxt[f] == "") fsl[f] = ln
    ftxt[f] = (ftxt[f] == "" ? "" : ftxt[f] " ") w
    fwc[f]++
    w2 = w; gsub(/['"\\]/, "", w2)
    cmdn = fcmd[f]
    if (fwc[f] >= 2) {
        if (cmdn == "for" && fwc[f] == 2) rec(w2, "for", wl)
        else if ((cmdn == "read" || cmdn == "map" "file" || cmdn == "read" "array") && w2 !~ /^-/) rec(w2, "read", wl)
        else if (cmdn == "getopts" && fwc[f] == 3) rec(w2, "getopts", wl)
        else if (cmdn == "printf" && fprev[f] == "-v") rec(w2, "printf", wl)
        else if ((cmdn == "export" || cmdn == "readonly" || cmdn == "let") && w2 ~ /^[A-Za-z_][A-Za-z0-9_]*[+]?=/) { nm0 = w2; sub(/[+]?=.*$/, "", nm0); rec(nm0, "assign", wl) }
        else if (cmdn == "local" && w2 !~ /^-/) { nm0 = w2; sub(/=.*$/, "", nm0); rec(nm0, "local", wl) }
        else if (cmdn == "declare" || cmdn == "typeset") {
            if (w2 ~ /^-/) { if (w2 ~ /g/) fg[f] = 1 }
            else { nm0 = w2; sub(/[+]?=.*$/, "", nm0); rec(nm0, (w2 ~ /=/) ? (fg[f] ? "assign" : "decl") : "local", wl) }
        }
    }
    fprev[f] = w2
    if (w2 ~ /^(rm|find|unlink|-delete)$/ || w2 ~ /^\/.*\/(rm|find|unlink)$/) fdang[f] = 1
    act = 0
    if (u ~ /(^|\/)mktemp$/ && fcmd[f] != "for") act = 1
    if (index(q, "mktemp")) {
        if (fcmd[f] in INERT) { fpend[f] = fpend[f] " " ln }
        else if ((fcmd[f] in INERT1) && fwc[f] == 2) { fpend[f] = fpend[f] " " ln }
        else act = 1
    }
    if (act) lact[ln] = 1
}
function pop() {
    sp--
    fwd[sp] = fwd[sp] "$(S)"
}
function tokline(line,    n, i, c, nx, top, pv) {
    n = length(line); i = 1; cont = 0; cpos = 0; curline = line
    while (i <= n) {
        c = substr(line, i, 1); nx = substr(line, i + 1, 1); top = sp
        if (fwd[top] == "" && c != " " && c != "\t") { fwl[top] = ln; fws[top] = i }
        if (fqm[top] == 1) {
            fwd[top] = fwd[top] c; fwq[top] = fwq[top] c
            if (c == "'") fqm[top] = 0
            i++; continue
        }
        if (fqm[top] == 3) {    # $'...': a backslash escapes the next character, so \' does not close it
            if (c == "\\") { fwd[top] = fwd[top] c nx; fwq[top] = fwq[top] c nx; i += 2; continue }
            fwd[top] = fwd[top] c; fwq[top] = fwq[top] c
            if (c == "'") fqm[top] = 0
            i++; continue
        }
        if (fqm[top] == 2) {
            if (c == "\\") { fwd[top] = fwd[top] c nx; fwq[top] = fwq[top] nx; i += 2; continue }
            if (c == "\"") { fwd[top] = fwd[top] c; fqm[top] = 0; i++; continue }
            if (c == "$" && nx == "(") { fwd[top] = fwd[top] "$("; i += 2; newframe("U"); continue }
            if (c == "`") { fwd[top] = fwd[top] c; i++; newframe("B"); continue }
            fwd[top] = fwd[top] c; fwq[top] = fwq[top] c; i++; continue
        }
        if (fpa[top] > 0) {    # inside an array literal `=( ... )` (LOOP261): '...', "..." and $'...' are tracked so a quoted
            # `)` does not close it; an unquoted `#` at a word start is a comment to end of line (round 2); a quote
            # still open at the end of its line is an [unclosed] violation (tokline's tail). fpaw is the reader's own
            # "at a word start" flag (round 3): 1 right after `=(`, an UNESCAPED blank/tab, a `(` or a newline, 0 after any
            # other character including an escaped pair (`a\ #b` is one word) -- never read off the raw previous char
            if (fpaq[top] == 1) { fwd[top] = fwd[top] c; if (c == "'") fpaq[top] = 0; i++; continue }
            if (fpaq[top] == 3) {    # $'...': a backslash escapes the next character
                if (c == "\\") { fwd[top] = fwd[top] c nx; i += 2; continue }
                fwd[top] = fwd[top] c; if (c == "'") fpaq[top] = 0; i++; continue
            }
            if (c == "\\") { fwd[top] = fwd[top] c nx; fpaw[top] = (nx == "") ? -1 : 0; i += 2; continue }
            if (fpaq[top] == 2) { fwd[top] = fwd[top] c; if (c == "\"") fpaq[top] = 0; i++; continue }
            if (c == "#" && fpaw[top] == 1) { cpos = i; break }
            if (c == "'") { fpaq[top] = ansic(fwd[top]) ? 3 : 1; fwd[top] = fwd[top] c; fpaw[top] = 0; i++; continue }
            fwd[top] = fwd[top] c
            fpaw[top] = (c == " " || c == "\t" || c == "(") ? 1 : 0
            if (c == "\"") fpaq[top] = 2
            else if (c == "(") fpa[top]++; else if (c == ")") fpa[top]--
            i++; continue
        }
        if (c == "(" && fwd[top] ~ /=$/) { fwd[top] = fwd[top] c; fpa[top] = 1; fpaw[top] = 1; i++; continue }
        if (fpb[top] > 0) {    # inside ${...} (LOOP261): '...', "..." and $'...' are tracked, so `${v:-'a}b'}` ends at its own brace
            if (fpbq[top] == 1) { fwd[top] = fwd[top] c; if (c == "'") fpbq[top] = 0; i++; continue }
            if (fpbq[top] == 3) {    # $'...': a backslash escapes the next character (round 2)
                if (c == "\\") { fwd[top] = fwd[top] c nx; i += 2; continue }
                fwd[top] = fwd[top] c; if (c == "'") fpbq[top] = 0; i++; continue
            }
            if (c == "\\") { fwd[top] = fwd[top] c nx; i += 2; continue }
            if (fpbq[top] == 2) { fwd[top] = fwd[top] c; if (c == "\"") fpbq[top] = 0; i++; continue }
            if (c == "'") { fpbq[top] = ansic(fwd[top]) ? 3 : 1; fwd[top] = fwd[top] c; i++; continue }
            fwd[top] = fwd[top] c
            if (c == "\"") fpbq[top] = 2
            else if (c == "{") fpb[top]++; else if (c == "}") fpb[top]--
            i++; continue
        }
        if (c == "\\") {
            if (i == n) { cont = 1; i++; continue }
            fwd[top] = fwd[top] c nx; fwu[top] = fwu[top] c nx; i += 2; continue
        }
        if (c == "'") { fqm[top] = ansic(fwd[top]) ? 3 : 1; fwd[top] = fwd[top] c; i++; continue }
        if (c == "\"") { fqm[top] = 2; fwd[top] = fwd[top] c; i++; continue }
        if (c == "$" && nx == "(") { fwd[top] = fwd[top] "$("; i += 2; newframe("U"); continue }
        if (c == "$" && nx == "{") { fwd[top] = fwd[top] "${"; fpb[top] = 1; i += 2; continue }
        if (c == "`") {
            if (fk[top] == "B") { finishword(top); endstmt(top, ""); pop(); i++; continue }
            fwd[top] = fwd[top] c; i++; newframe("B"); continue
        }
        if (c == " " || c == "\t") { finishword(top); i++; continue }
        if (c == "#" && fwd[top] == "") { cpos = i; break }
        if (c == "|" && fwd[top] ~ />$/ && !(fwd[top] ~ /\\>$/)) { fwd[top] = fwd[top] c; fwu[top] = fwu[top] c; i++; continue }    # `>|` (round 4)
        if (c == ";" || c == "|" || c == "(") {
            if (c == "(" && fk[top] == "U") fpd[top]++
            finishword(top)
            pv = (i > 1) ? substr(line, i - 1, 1) : ""
            endstmt(top, (c == "|" && nx != "|" && pv != "|") ? "|" : "")
            i++; continue
        }
        if (c == "&") {
            pv = (i > 1) ? substr(line, i - 1, 1) : ""
            if (pv == ">" || pv == "<" || nx == ">") { fwd[top] = fwd[top] c; fwu[top] = fwu[top] c; i++; continue }
            finishword(top); endstmt(top, ""); i++; continue
        }
        if (c == ")") {
            if (fk[top] == "U") {
                fpd[top]--
                finishword(top); endstmt(top, "")
                if (fpd[top] == 0) pop()
                i++; continue
            }
            finishword(top); endstmt(top, ""); i++; continue
        }
        fwd[top] = fwd[top] c; fwu[top] = fwu[top] c; i++
    }
    top = sp
    # fail closed (LOOP261 round 2): a quote opened inside `=( ... )` or `${...}` is read per line; one still open here
    # is recorded as [unclosed] for this line (reported in processfile) and the quote state is dropped so the lines
    # after it are read, not swallowed
    if (fpa[top] > 0 && fpaq[top] != 0) { aq_bad[ln] = "an array literal =( ... )"; fpaq[top] = 0 }
    if (fpa[top] > 0) fpaw[top] = (fpaw[top] == -1) ? 0 : 1    # a newline is a word break, a backslash-newline is not
    if (fpb[top] > 0 && fpbq[top] != 0) { aq_bad[ln] = "${...}"; fpbq[top] = 0 }
    if (fqm[top] == 0 && fpb[top] == 0 && !cont) { finishword(top); endstmt(top, "") }
    else if (cont) finishword(top)
}

# plainrm_bad(text): 1 when a recursive rm has an operand that STARTS with a variable that is not ${NAME:?...} or
# ${N:?...} (a positional, LOOP261); 2 when any operand holds a `..` segment (`"${tmp:?}/.."`, `../x`; LOOP261)
# (rule 7). Operands that start with a literal (`/tmp/x.$n`, `"${tmp:?}/$sub"`'s subpath) are not otherwise checked.
function plainrm_bad(text,    n, a, i, isrec, w) {
    n = split(text, a, " "); isrec = 0
    for (i = 2; i <= n; i++) if (a[i] ~ /^-[A-Za-z]*[rR]/ || a[i] == "--recursive") isrec = 1
    if (!isrec) return 0
    for (i = 2; i <= n; i++) {
        w = a[i]
        if (w ~ /^-/) continue
        sub(/^["']*/, "", w)
        if (w ~ /(^|\/)[.][.](\/|["']|$)/) return 2
        if (w ~ /^[$][$]/) continue
        if (w ~ /^[$]/ && !(w ~ ("^[$][{](" NM "|[1-9][0-9]*):[?]"))) return 1
    }
    return 0
}
# rmvar_bad(text): 1 when a guarded rm in text removes a variable outside the file's scratch set, or a path with ..
function rmvar_bad(text,    v) {
    if (text ~ /rm -rf "[$][{]/ ) {
        if (text ~ DOTDOT) return 1
        v = text; sub(/^.*rm -rf "[$][{]/, "", v); sub(/[:}].*$/, "", v)
        if (!(v in scr)) return 1
    }
    return 0
}
# defrange: finds the def of fn starting at/after line from; sets dstart/dend; returns 0 when none
function nextdef(fnm, from,    ln3, ln2, ind, d) {
    d = 0
    for (ln3 = from; ln3 <= nl && !d; ln3++) {
        if (lkind[ln3] != "" && lkind[ln3] !~ /^H:/) continue
        if (lstr[ln3] ~ ("^function[ \t]+" fnm "([ \t]*[(][)])?[ \t]*([{]|$)") || lstr[ln3] ~ ("^" fnm "[ \t]*[(][)][ \t]*([{]|$)")) d = ln3
    }
    if (!d) return 0
    match(L[d], /^[ \t]*/); ind = RLENGTH; dstart = d; dend = d
    if (!(lstr[d] ~ /[{].*[}]$/)) {
        for (ln2 = d + 1; ln2 <= nl; ln2++) {
            dend = ln2
            if (L[ln2] ~ /^[ \t]*[}][ \t]*$/) { match(L[ln2], /^[ \t]*/); if (RLENGTH <= ind) break }
        }
    }
    return 1
}
function checkbody(fnm, why, collect,    from, st) {
    from = 1
    while (nextdef(fnm, from)) {
        for (st = 1; st <= sn; st++) {
            if (sline[st] < dstart || sline[st] > dend) continue
            if (collect && scmd[st] != "" && (scmd[st] in ALLDEF)) helper[scmd[st]] = 1
            if (!sdang[st]) continue
            if ((!(stxt[st] ~ FNREM) || rmvar_bad(stxt[st])) && !exempt("body", file, "line", lstr[sline[st]]))
                viol("body", sline[st], "cleanup body" why ": removals must be rm -rf \"${SCRATCH:?}\" (a scratch variable, no ..)", stxt[st])
        }
        from = dend + 1
    }
}

# assigned_before(nm, l): an assignment to nm on a line before l
function assigned_before(nm, l,    j) {
    for (j = 1; j <= an; j++) if (an_name[j] == nm && an_line[j] < l) return 1
    return 0
}
function infn(l,    r) {
    for (r = 1; r <= fr_n; r++) if (frS[r] <= l && l <= frE[r]) return 1
    return 0
}
# haslocal(nm, l, self): a `local nm` / `declare nm` earlier in a function enclosing line l
function haslocal(nm, l, self,    r, j) {
    for (r = 1; r <= fr_n; r++) {
        if (!(frS[r] <= l && l <= frE[r])) continue
        for (j = 1; j <= an; j++)
            if (an_name[j] == nm && (an_kind[j] == "local" || an_kind[j] == "decl") && an_line[j] >= frS[r] && an_line[j] <= l && j != self) return 1
    }
    return 0
}
function processfile(    k, s, t, nm, re, m, body, ni, items, ok, sg, fnm, st, hd, op, head, rest, guarded, bare, insub, repw, cmdw, isp, tt, ccount, ex2, rb) {
    if (nl == 0) return
    # ---- tokenize
    sp = 0; newframe("C"); sn = 0; hdnext = ""; hdactive = ""; hdwait = 0; hdarith = 0; hdcons = ""; inhd = 0; hdbad = 0; an = 0; hsn = 0
    for (k in mkviol) delete mkviol[k]
    for (k in aq_bad) delete aq_bad[k]
    for (ln = 1; ln <= nl; ln++) {
        raw = L[ln]
        lkind[ln] = ""; lstr[ln] = ""
        if (hdactive != "") {
            t = raw; if (hddashA) sub(/^\t+/, "", t)
            if (t == hdactive) {
                lkind[ln] = "E"
                if (hsn > 0) {    # a nested heredoc inside a shell-fed body ends: resume the outer body
                    hdactive = hs_tag[hsn]; hddashA = hs_dash[hsn]; hdexec = hs_exec[hsn]; hdcons2 = hs_cons[hsn]; hsn--
                } else hdactive = ""
                continue
            }
            lkind[ln] = "H:" hdactive "|" hdcons2
            if (hdexec) {
                # a heredoc fed to a shell is code: tokenized in the main stream
                tokline(raw)
                lstr[ln] = (cpos > 0) ? trim(substr(raw, 1, cpos - 1)) : trim(raw)
                if (hdnext != "") {    # ...and may open a nested heredoc: its body is text up to its own terminator
                    hsn++; hs_tag[hsn] = hdactive; hs_dash[hsn] = hddashA; hs_exec[hsn] = hdexec; hs_cons[hsn] = hdcons2
                    hdactive = hdnext; hddashA = hddash; hdnext = ""
                    hdexec = (hdcons in SHELLS) || hdbad; hdcons2 = hdcons; hdbad = 0
                }
            } else {
                sp = 0; newframe("C"); inhd = 1; tokline(raw); inhd = 0; lstr[ln] = trim(raw)
                sp = 0; newframe("C")
            }
            continue
        }
        tokline(raw)
        if (cpos > 0) lstr[ln] = trim(substr(raw, 1, cpos - 1)); else lstr[ln] = trim(raw)
        if (lstr[ln] == "") lkind[ln] = "N"
        if (hdnext != "") {
            hdactive = hdnext; hddashA = hddash; hdnext = ""
            hdcons2 = hdcons; hdexec = (hdcons in SHELLS) || hdbad
            if (hdbad) hdcons2 = hdcons "+shell"
            hdbad = 0
        }
    }
    # ---- backstop (fail closed): the reader ends the file inside a quote, ${...}, $(...) or a continuation
    if (sp != 1 || fqm[sp] != 0 || fpb[sp] != 0 || fpbq[sp] != 0 || fpa[sp] != 0 || fpaq[sp] != 0 || cont)
        viol("unclosed", nl, "the guard's reader ends the file inside a quote, ${...} or $(...); it cannot read the rest of the file", "")
    for (k = 1; k <= nl; k++) if (k in aq_bad)
        viol("unclosed", k, "a quote opened inside " aq_bad[k] " is still open at the end of its line; the guard reads such a quote within one line, so close it there", lstr[k])
    # ---- backstop (fail closed): a heredoc still open at end of file means the tokenizer lost the rest of it
    if (hdactive != "" || hdnext != "" || hdwait)
        viol("heredoc", nl, "heredoc <<" (hdactive != "" ? hdactive : hdnext) " never closes; the guard cannot read the rest of the file", "")
    # ---- scratch variables: assigned from an active mktemp in this file, then re-resolved from one by cd
    for (k in scr) delete scr[k]
    for (ln = 1; ln <= nl; ln++) {
        if (lkind[ln] == "N" || !lact[ln]) continue
        s = lstr[ln]
        if (match(s, "^" NM "=")) { nm = substr(s, 1, RLENGTH - 1); scr[nm] = 1 }
    }
    for (k = 0; k < 2; k++) for (ln = 1; ln <= nl; ln++) {
        s = lstr[ln]
        if (s ~ "^" NM "=[$]\\(cd \"[$][{]" NM ":[?][}]\" && pwd") {
            nm = s; sub(/=.*$/, "", nm)
            t = s; sub(/^[^{]*[{]/, "", t); sub(/:.*$/, "", t)
            if ((t in scr) && (nm == t || !assigned_before(nm, ln))) scr[nm] = 1
        }
    }
    for (k in scr) gscr[k] = 1
    for (k in ALLDEF) delete ALLDEF[k]
    for (ln = 1; ln <= nl; ln++) {
        if (lkind[ln] != "" && lkind[ln] !~ /^H:/) continue
        s = lstr[ln]
        if (match(s, "^function[ \t]+" NM)) { nm = substr(s, 1, RLENGTH); sub(/^function[ \t]+/, "", nm); ALLDEF[nm] = 1 }
        else if (match(s, "^" NM "[ \t]*[(][)]")) { nm = substr(s, 1, RLENGTH); sub(/[ \t]*[(][)]$/, "", nm); ALLDEF[nm] = 1 }
    }
    for (ln = 1; ln <= nl; ln++) {
        if (lkind[ln] == "N" || lkind[ln] == "E") continue
        s = lstr[ln]; hd = ""
        if (lkind[ln] ~ /^H:/) hd = substr(lkind[ln], 3)
        # rule 1: mktemp
        if (lact[ln]) {
            if (!(s ~ MKCANON)) {
                if (!exempt("mktemp", file, "line", s) && !(hd != "" && exempt("mktemp", file, "heredoc", hd))) {
                    mkviol[ln] = 1
                    viol("mktemp", ln, "use the canonical form  VAR=$(mktemp -d \"<template>\") || { echo \"...\" >&2; exit 1; }", s)
                }
            }
        }
        # rule 2: cd / pushd operands
        insub = (s ~ /[$][(]|`/); repw = (s ~ /(^|[^A-Za-z0-9_])(pwd|PWD)([^A-Za-z0-9_]|$)/)
        tt = s; ok = 1
        while (match(tt, /(^|[^A-Za-z0-9_.\/-])(cd|pushd)[ \t]+/)) {
            cmdw = substr(tt, RSTART, RLENGTH); isp = (cmdw ~ /pushd/)
            tt = substr(tt, RSTART + RLENGTH)
            op = tt
            while (op ~ /^-[A-Za-z-]*[ \t]+/) sub(/^-[A-Za-z-]*[ \t]+/, "", op)
            if (!match(op, "^\"?[$][{]?" NM)) continue
            head = substr(op, 1, RLENGTH); rest = substr(op, RLENGTH + 1)
            nm = head; gsub(/^"?[$][{]?/, "", nm)
            guarded = (rest ~ /^:[?]/)
            bare = (rest ~ /^(:[?][^}]*)?[}]?"?([ \t&;)]|$)/)
            if (nm in scr) {
                if (insub && repw) {
                    re = "^" NM "=[$]\\(cd \"[$][{]" NM ":[?][}]\" && pwd( -P)?\\) \\|\\| exit [1-9]$"
                    if (!(s ~ re)) ok = 0
                } else if (isp && !guarded) ok = 0
            } else if (insub && repw && bare && !guarded) ok = 0
        }
        # V=$PWD / V=$(pwd) re-resolve of a scratch variable
        tt = s
        while (match(tt, "(^|[ \t;&|({])" NM "=\"?([$]PWD|[$][(]pwd)")) {
            nm = substr(tt, RSTART, RLENGTH); sub(/^[ \t;&|({]/, "", nm); sub(/=.*$/, "", nm)
            if (nm in scr) ok = 0
            tt = substr(tt, RSTART + RLENGTH)
        }
        if (!ok && !exempt("cd", file, "line", s) && !(hd != "" && exempt("cd", file, "heredoc", hd)))
            viol("cd", ln, "re-resolve a scratch dir only as  X=$(cd \"${SCRATCH:?}\" && pwd -P) || exit 1  (and any cd operand re-resolved via pwd needs \"${VAR:?}\")", s)
    }
    # ---- rule 5: a scratch variable is assigned only by its canonical mktemp / cd re-resolve line
    for (k in canon) delete canon[k]
    for (ln = 1; ln <= nl; ln++) {
        s = lstr[ln]
        if (lact[ln] && (s ~ MKCANON || exempt("mktemp", file, "line", s)) && match(s, "^" NM "=")) canon[ln] = substr(s, 1, RLENGTH - 1)
        else if (s ~ ("^" NM "=[$]\\(cd \"[$][{]" NM ":[?][}]\" && pwd( -P)?\\) \\|\\| exit [1-9]$") && match(s, "^" NM "=")) {
            # canonical only for its OWN scratch dir: X == Y (re-resolve in place) or X a new name (never assigned before)
            nm = substr(s, 1, RLENGTH - 1); t = s; sub(/^[^{]*[{]/, "", t); sub(/:.*$/, "", t)
            if ((t in scr) && (nm == t || !assigned_before(nm, ln))) canon[ln] = nm
        }
    }
    fr_n = 0
    for (nm in ALLDEF) { k = 1; while (nextdef(nm, k)) { fr_n++; frS[fr_n] = dstart; frE[fr_n] = dend; k = dend + 1 } }
    for (st = 1; st <= an; st++) {
        nm = an_name[st]; ln = an_line[st]
        if (!(nm in scr) || an_kind[st] == "local") continue
        if (canon[ln] == nm) continue
        if (an_kind[st] == "decl" && infn(ln)) continue
        if (haslocal(nm, ln, st)) continue
        s = lstr[ln]
        if (exempt("scratch", file, "line", s) || mkviol[ln]) continue
        if (s ~ /([$][(]|`)$/) viol("scratch", ln, "re-resolve of a scratch dir must be ONE line: X=$(cd \"${SCRATCH:?}\" && pwd -P) || exit 1", s)
        else if (!assigned_before(nm, ln)) viol("scratch", ln, "scratch var assigned outside its canonical mktemp / cd re-resolve line (" nm ")", s)
        else viol("scratch", ln, "scratch var reassigned; use a new name (only its canonical mktemp / cd re-resolve line may assign " nm ")", s)
    }
    # ---- rule 6 (collected here, judged in END once every file's scratch set is known): a function in a
    # tests/lib file assigning a name without `local`
    if (file ~ /^tests\/lib\//) for (st = 1; st <= an; st++) {
        nm = an_name[st]; ln = an_line[st]
        if (an_kind[st] == "local" || an_kind[st] == "decl" || !infn(ln) || haslocal(nm, ln, st)) continue
        lg_n++; lg_name[lg_n] = nm; lg_file[lg_n] = file; lg_line[lg_n] = ln; lg_txt[lg_n] = lstr[ln]
    }
    # ---- statements: trap, eval
    for (k in trapfn) delete trapfn[k]
    for (st = 1; st <= sn; st++) {
        hd = ""; if (lkind[sline[st]] ~ /^H:/) hd = substr(lkind[sline[st]], 3)
        # an eval assigning a scratch name is judged in END against the WHOLE scan's scratch set (gscr), so a
        # tests/lib function's `eval tmp=/x` is caught too (LOOP261)
        if (scmd[st] == "eval") { ev_n++; ev_file[ev_n] = file; ev_line[ev_n] = sline[st]; ev_txt[ev_n] = stxt[st]; ev_lstr[ev_n] = lstr[sline[st]] }
        if (scmd[st] == "eval" && stxt[st] ~ /(^|[^A-Za-z0-9_])(trap|rm|mktemp|cd)([^A-Za-z0-9_]|$)/) {
            if (!exempt("eval", file, "line", lstr[sline[st]]))
                viol("eval", sline[st], "no eval in scratch handling", stxt[st])
        }
        if (scmd[st] == "rm" && (rb = plainrm_bad(stxt[st])) && !exempt("rmvar", file, "line", lstr[sline[st]]))
            viol("rmvar", sline[st], (rb == 2) ? "a recursive rm must not name a .. path" : "a recursive rm of a variable path must use \"${VAR:?}\" (e.g. rm -rf \"${tmp:?}/sub\")", stxt[st])
        if (scmd[st] != "trap") continue
        t = stxt[st]; ok = 0
        if (t ~ /^trap - (EXIT|INT|TERM|ALRM|HUP|QUIT|XFSZ)( (EXIT|INT|TERM|ALRM|HUP|QUIT|XFSZ))*$/) ok = 1
        else if (match(t, "^trap " NM " ") && substr(t, RSTART + RLENGTH) ~ SIGS) {
            fnm = substr(t, 6, RLENGTH - 6); trapfn[fnm] = sline[st]; ok = 1
        } else if (match(t, /^trap '[^']*' /)) {
            body = substr(t, 7, RLENGTH - 8); sg = substr(t, RLENGTH + 1)
            if (sg ~ SIGS) {
                ok = 1
                if (body != "") {
                    ni = split(body, items, "; ")
                    for (k = 1; k <= ni; k++) if (!(items[k] ~ ITEM) || rmvar_bad(items[k])) ok = 0
                }
            }
        }
        if (!ok) {
            if (!exempt("trap", file, "line", lstr[sline[st]]) && !(hd != "" && exempt("trap", file, "heredoc", hd)))
                viol("trap", sline[st], "use a canonical trap: trap '<rm -rf \"${SCRATCH:?}\"; ...>' EXIT, trap NAME EXIT, or trap - EXIT", t)
        }
    }
    # ---- rule 4: bodies of every definition of each function a trap names, plus one level of helpers
    for (k in helper) delete helper[k]
    for (k in h2) delete h2[k]
    for (fnm in trapfn) {
        if (!nextdef(fnm, 1)) { viol("body", trapfn[fnm], "trap names a function not defined in this file", fnm); continue }
        checkbody(fnm, "", 1)
    }
    for (fnm in helper) h2[fnm] = 1
    for (fnm in h2) if (!(fnm in trapfn)) checkbody(fnm, " (helper)", 0)
    for (fnm in h2) delete h2[fnm]
}
FNR == 1 {
    if (file != "") { processfile() }
    file = FILENAME; nl = 0
    for (k in lact) delete lact[k]
}
{ nl++; L[nl] = $0 }
END {
    if (file != "") processfile()
    # whole-word match (round 2): with `x` in the scratch set, `eval "max=3"` is not an assignment of x
    for (k = 1; k <= ev_n; k++) for (nm in gscr) if (match(ev_txt[k], "(^|[^A-Za-z0-9_])" nm "[+]?=") && !exempt("eval", ev_file[k], "line", ev_lstr[k]))
        printf "%s:%d: [eval] no eval in scratch handling (assigns scratch var %s): %s\n", ev_file[k], ev_line[k], nm, ev_txt[k]
    for (k = 1; k <= lg_n; k++) {
        if (!(lg_name[k] in gscr)) continue
        if (exempt("libglobal", lg_file[k], "line", lg_txt[k])) continue
        printf "%s:%d: [libglobal] a lib function assigns scratch name %s without local (changes the caller's variable through dynamic scope; add `local %s`): %s\n", lg_file[k], lg_line[k], lg_name[k], lg_name[k], lg_txt[k]
    }
}
AWKEOF

# scan_root <root>: prints one violation per line; rc 0 always.
scan_root() {
    local r="$1" files
    # this file is excluded: its selftest fixtures spell the very defects it hunts
    # shellcheck disable=SC2010 # a list of this repository's own check file names
    files=$(cd "$r" && ls tests/check-*.sh tests/lib/*.sh tests/run-all.sh tests/e2e-*.sh 2>/dev/null | grep -v '^tests/check-test-scratch-safety\.sh$')
    [ -n "$files" ] || { echo "no scripts found under $r/tests"; return 0; }
    # shellcheck disable=SC2086
    (cd "$r" && GUARD_EXC="$EXC" awk "$AWKPROG" $files)
}

out=$(scan_root "$root")
if [ -z "$out" ]; then
    report "every mktemp, scratch cd, trap and trap-cleanup body is a canonical form ($root/tests)" 0
else
    printf '%s\n' "$out" | head -40
    report "scratch setup is not canonical ($(printf '%s\n' "$out" | wc -l | tr -d ' ') violation(s))" 1
fi

# A run pointed at an explicit root only scans it (the selftest below re-invokes this script that way; the
# env flag is a second stop so the child can never recurse).
if [ $# -gt 0 ] || [ "${SCRATCH_SAFETY_CHILD:-}" = 1 ]; then
    [ "$fail" -eq 0 ] || exit 1
    exit 0
fi

# --- selftest: every fail-open spelling is rejected, the canonical forms accepted ---------------------------
fx=$(mktemp -d "${TMPDIR:-/tmp}/check-scratch-safety.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${fx:?}"' EXIT
fx_n=0
fx_name=check-x.sh
mkfx() { # <dir> <content>: a fresh one-file tree (file name $fx_name) under <dir>, which is under $fx
    mkdir -p "${1:?}/tests" || return 1
    printf '%s\n' "$2" > "${1:?}/tests/${fx_name:?}"
}
expect_reject() { # <label> <content>
    local d o
    fx_n=$((fx_n + 1)); d="${fx:?}/$fx_n"
    mkfx "$d" "$2" || { report "selftest: $1 (fixture)" 1; return; }
    o=$(scan_root "$d")
    report "selftest rejects: $1" "$([ -n "$o" ] && echo 0 || echo 1)"
}
expect_accept() {
    local d o
    fx_n=$((fx_n + 1)); d="${fx:?}/$fx_n"
    mkfx "$d" "$2" || { report "selftest: $1 (fixture)" 1; return; }
    o=$(scan_root "$d")
    report "selftest accepts: $1" "$([ -z "$o" ] && echo 0 || echo 1)"
    [ -z "$o" ] || printf '%s\n' "$o"
}
P='tmp=$(mktemp -d "${TMPDIR:-/tmp}/x.XXXXXX") || { echo "x: mktemp failed" >&2; exit 1; }'
NL='
'
# -- mktemp
expect_reject 'bare mktemp after set -u' 'set -u; tmp=$(mktemp -d)'
expect_reject 'no failure exit' 'tmp=$(mktemp -d)'
expect_reject '|| true' 'tmp=$(mktemp -d) || true'
expect_reject '|| exit 0' 'tmp=$(mktemp -d) || exit 0'
expect_reject '|| tmp=' 'tmp=$(mktemp -d) || tmp='
expect_reject 'a || only in a comment' 'tmp=$(mktemp -d) # || exit 1'
expect_reject 'exit only inside the message quotes' 'tmp=$(mktemp -d) || { echo "will not exit"; }'
expect_reject 'mktemp fallback inside the substitution' 'tmp=$(mktemp -d || echo .) || exit 1'
expect_reject 'local VAR=$(mktemp) || { exit 1; }' 'f() { local tmp=$(mktemp) || { exit 1; }; }'
expect_reject 'export VAR=$(mktemp -d)' 'export tmp=$(mktemp -d)'
expect_reject 'readonly VAR=$(mktemp -d) || exit 1' 'readonly tmp=$(mktemp -d) || exit 1'
expect_reject 'backtick mktemp' 'tmp=`mktemp -d` || exit 1'
expect_reject 'TMPDIR=... mktemp' 'tmp=$(TMPDIR=/x mktemp -d) || exit 1'
expect_reject 'command mktemp' 'tmp=$(command mktemp -d) || exit 1'
expect_reject '/usr/bin/mktemp' 'tmp=$(/usr/bin/mktemp -d) || exit 1'
expect_reject 'quoted "$(mktemp)" assignment' 'tmp="$(mktemp -d)" || exit 1'
expect_reject 'mktemp chained after ;' 'cd /x; tmp=$(mktemp -d) || exit 1'
expect_reject 'mktemp chained before ;' "$P; echo hi"
expect_reject 'eval of a mktemp string' "eval 'tmp=\$(mktemp -d)'"
expect_reject 'bash -c of a mktemp string' "bash -c 'tmp=\$(mktemp -d)'"
# -- cd re-resolve
expect_reject 'quoted tmp="$(cd "$tmp" ...)"' "$P${NL}"'tmp="$(cd "$tmp" && pwd -P)" || exit 1'
expect_reject 'cd re-resolve without :?' "$P${NL}"'tmp=$(cd "$tmp" && pwd -P) || exit 1'
expect_reject 'cd re-resolve unquoted' "$P${NL}"'tmp=$(cd $tmp && pwd -P) || exit 1'
expect_reject 'cd -P re-resolve' "$P${NL}"'tmp=$(cd -P "$tmp" && pwd) || exit 1'
expect_reject 'cd -- re-resolve' "$P${NL}"'tmp=$(cd -- "$tmp" && pwd) || exit 1'
expect_reject 'CDPATH= cd -- re-resolve' "$P${NL}"'tmp=$(CDPATH= cd -- "$tmp" && pwd) || exit 1'
expect_reject 'cd re-resolve with no failure exit' "$P${NL}"'tmp=$(cd "${tmp:?}" && pwd -P)'
# -- trap
expect_reject 'trap with unquoted rm -rf $tmp' "$P${NL}trap 'rm -rf \$tmp' EXIT"
expect_reject 'trap with rm -rf "$tmp"' "$P${NL}trap 'rm -rf \"\$tmp\"' EXIT"
expect_reject 'trap with rm -fr' "$P${NL}trap 'rm -fr \"\$tmp\"' EXIT"
expect_reject 'trap with rm -r -f' "$P${NL}trap 'rm -r -f \"\$tmp\"' EXIT"
expect_reject 'trap with rm -R "${tmp}"' "$P${NL}trap 'rm -R \"\${tmp}\"' EXIT"
expect_reject 'trap with command -p rm -rf "$tmp"' "$P${NL}trap 'command -p rm -rf \"\$tmp\"' EXIT"
expect_reject 'double-quoted trap' "$P${NL}"'trap "rm -rf \"${tmp:?}\"" EXIT'
expect_reject 'trap with find -delete' "$P${NL}trap 'find \"\${tmp:?}\" -delete' EXIT"
expect_reject 'trap with $RM' "$P${NL}"'trap '"'"'$RM -rf "${tmp:?}"'"'"' EXIT'
expect_reject 'multi-line trap string' "$P${NL}trap 'rm -rf \"\${tmp:?}\"${NL}rm -rf \"\$tmp\"' EXIT"
expect_reject "trap 'cleanup' EXIT" "$P${NL}cleanup() {${NL}    rm -rf \"\${tmp:?}\"${NL}}${NL}trap 'cleanup' EXIT"
expect_reject 'trap cleanup 0' "$P${NL}cleanup() {${NL}    rm -rf \"\${tmp:?}\"${NL}}${NL}trap cleanup 0"
expect_reject 'trap -- cleanup EXIT' "$P${NL}cleanup() {${NL}    rm -rf \"\${tmp:?}\"${NL}}${NL}trap -- cleanup EXIT"
expect_reject "trap 'kill 0; cleanup' EXIT" "$P${NL}cleanup() {${NL}    rm -rf \"\${tmp:?}\"${NL}}${NL}trap 'kill 0; cleanup' EXIT"
expect_reject 'trap naming an undefined function' "$P${NL}trap nosuchfn EXIT"
# -- cleanup bodies
expect_reject 'cleanup() with bare rm -rf "$tmp"' "$P${NL}cleanup() {${NL}    kill 0 2>/dev/null${NL}    rm -rf \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject 'function cleanup { with bare rm' "$P${NL}function cleanup {${NL}    rm -rf \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject 'cleanup body with find -delete' "$P${NL}cleanup() {${NL}    find \"\${tmp:?}\" -delete${NL}}${NL}trap cleanup EXIT"
expect_reject 'cleanup body with $RM' "$P${NL}cleanup() {${NL}    \$RM -rf \"\${tmp:?}\"${NL}}${NL}trap cleanup EXIT"
expect_reject 'cleanup body with unlink' "$P${NL}cleanup() {${NL}    unlink \"\$tmp/x\"${NL}}${NL}trap cleanup EXIT"
# -- accepted canonical forms
expect_accept 'canonical mktemp, cd, removal trap with "${tmp:?}/sub" and ${tmp:?msg}' "$P${NL}"'tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
s=$(mktemp "${TMPDIR:-/tmp}/y.XXXXXX") || exit 2
w=$(mktemp -d -t check-x-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap '"'"'rm -rf "${tmp:?}/sub"; rm -rf "${tmp:?msg}"; devloop_remove_shadows "$s"; command -p rm -f "$s"'"'"' EXIT
# trap '"'"'rm -rf "$tmp"'"'"' EXIT  (a comment)
echo '"'"'tmp=$(mktemp) is only prose here'"'"'
for t in mkdir mktemp rm; do :; done'
expect_accept 'canonical trap NAME EXIT with a guarded cleanup body (NAME() and function NAME)' "$P${NL}"'cleanup() {
    local p
    for p in $PIDS; do { kill "$p"; wait "$p"; } 2>/dev/null; done
    rm -rf "${tmp:?}"
}
trap cleanup EXIT
function other {
    case "$1" in /*e2e-*) rm -rf "${tmp:?}" 2>/dev/null || true ;; esac
}
trap other INT TERM QUIT
trap - EXIT
trap '"''"' ALRM TERM'

# -- round 4: command-word normalisation, eval, cd/pushd, every definition, helpers, scratch set, heredocs, pipes
CLEAN="cleanup() {${NL}    rm -rf \"\${tmp:?}\"${NL}}"
expect_reject '/bin/rm in a cleanup body' "$P${NL}cleanup() {${NL}    /bin/rm -rf \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject '\rm in a cleanup body' "$P${NL}cleanup() {${NL}    \\rm -rf \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject '"rm" quoted in a cleanup body' "$P${NL}cleanup() {${NL}    \"rm\" -rf \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject 'command rm in a cleanup body' "$P${NL}cleanup() {${NL}    command rm -rf \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject 'builtin trap' "$P${NL}builtin trap 'rm -rf \"\$tmp\"' EXIT"
expect_reject 'command trap' "$P${NL}command trap 'rm -rf \"\$tmp\"' EXIT"
expect_reject 'eval trap' "$P${NL}eval \"trap 'rm -rf \\\"\$tmp\\\"' EXIT\""
expect_reject 'eval of a cd' "$P${NL}"'eval "tmp=\$(cd \"\$tmp\" && pwd)"'
expect_reject 'cd "$tmp/" re-resolve' "$P${NL}"'tmp=$(cd "$tmp/" && pwd -P) || exit 1'
expect_reject 'cd "$tmp"/. re-resolve' "$P${NL}"'tmp=$(cd "$tmp"/. && pwd -P) || exit 1'
expect_reject 'cd "${tmp}/x" re-resolve' "$P${NL}"'tmp=$(cd "${tmp}/x" && pwd -P) || exit 1'
expect_reject 'backtick cd re-resolve' "$P${NL}"'tmp=`cd "$tmp" && pwd -P` || exit 1'
expect_reject 'cd "$tmp"; tmp=$PWD' "$P${NL}"'cd "$tmp"; tmp=$PWD'
expect_reject 'tmp=$(pwd) after a cd' "$P${NL}"'cd "${tmp:?}" && tmp=$(pwd -P)'
expect_reject 'pushd of a scratch variable' "$P${NL}"'pushd "$tmp" >/dev/null'
expect_reject 'unguarded cd re-resolve of a non-scratch variable' 'phys=$(cd "$dir" && pwd -P) || exit 1'
expect_reject 'a second, unsafe definition of the cleanup function' "$P${NL}${CLEAN}${NL}trap cleanup EXIT${NL}cleanup() {${NL}    rm -rf \"\$tmp\"${NL}}"
expect_reject 'a helper nuke "$1" called from the cleanup' "$P${NL}nuke() {${NL}    rm -rf \"\$1\"${NL}}${NL}cleanup() {${NL}    nuke \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reject '"${tmp:?}/.." in a trap' "$P${NL}"'trap '"'"'rm -rf "${tmp:?}/.."'"'"' EXIT'
expect_reject '"${HOME:?}" in a trap' "$P${NL}"'trap '"'"'rm -rf "${HOME:?}"'"'"' EXIT'
expect_reject '"${HOME:?}" in a cleanup body' "$P${NL}cleanup() {${NL}    rm -rf \"\${HOME:?}\"${NL}}${NL}trap cleanup EXIT"
expect_reject 'a trap on a variable never assigned from mktemp' 'trap '"'"'rm -rf "${tmp:?}"'"'"' EXIT'
expect_reject 'echo "mktemp -d" | sh' 'echo "mktemp -d" | sh'
expect_reject 'printf mktemp | bash -s' 'printf "%s\n" "tmp=$(mktemp -d)" | bash -s'
expect_reject 'run_case running a quoted mktemp string' 'run_case "label" "tmp=$(mktemp -d)"'
fx_name=check-no-pid-tempfiles.sh
expect_reject 'bash <<FIXTURE with an unsafe trap, in check-no-pid-tempfiles.sh' "bash <<FIXTURE${NL}tmp=\$(mktemp -d)${NL}trap 'rm -rf \$tmp' EXIT${NL}FIXTURE"
expect_reject 'cat <<FIXTURE (not sed) with a bare mktemp, in check-no-pid-tempfiles.sh' "cat <<'FIXTURE'${NL}tmp=\$(mktemp -d)${NL}FIXTURE"
expect_accept 'sed ... <<FIXTURE with scanner text, in check-no-pid-tempfiles.sh' "sed -e s/a/b/ > \"\$x\" <<'FIXTURE'${NL}tmp=\$(mktemp -d)${NL}FIXTURE"
fx_name=check-x.sh
expect_accept '|| return 1, and cleanup() with { on the next line' "f() {${NL}    w=\$(mktemp -d \"\${TMPDIR:-/tmp}/w.XXXXXX\") || return 1${NL}}${NL}$P${NL}"'cleanup()
{
    rm -rf "${tmp:?}"
    rm -rf "${tmp:?}/sub"
}
trap cleanup EXIT'
expect_accept 'run_case with a prose label; scratch cd with pushd guarded; helper with a guarded body' "$P${NL}"'pushd "${tmp:?}" >/dev/null
nuke() {
    rm -rf "${tmp:?}"
}
cleanup() {
    nuke
}
trap cleanup EXIT
run_case "the body goes through mktemp" case_fn'
expect_accept 'scope boundary: an obfuscated MK=mktemp is out of scope (documented in the header)' 'MK=mktemp  # deliberate obfuscation: not a static-lint target, caught by review'

# -- round 5: a scratch variable is single-assignment
for asg in 'tmp=/' 'tmp=.' 'tmp=$(git rev-parse --show-toplevel)' 'tmp=$(dirname "$tmp")' 'tmp=""' 'tmp+=x' 'for tmp in a b; do :; done' 'read -r a tmp' 'printf -v tmp %s x' 'f() { tmp="$1"; }' 'declare tmp=/' 'export tmp=/' 'readonly tmp=/' 'getopts o tmp' 'map''file tmp' 'let tmp=1' 'f() {
    tmp="$1"
}'; do
    expect_reject "scratch var reassigned: $(printf '%s' "$asg" | tr '\n' ' ')" "$P${NL}trap 'rm -rf \"\${tmp:?}\"' EXIT${NL}$asg"
done
expect_reject 'cd re-resolve that rebinds a scratch var to another dir' "$P${NL}"'tmp=$(cd "${repo_root:?}" && pwd -P) || exit 1'
expect_reject 'cd re-resolve into an already-assigned other name' "$P${NL}"'phys=x
phys=$(cd "${tmp:?}" && pwd -P) || exit 1
trap '"'"'rm -rf "${phys:?}"'"'"' EXIT'
expect_reject 'eval assigning a scratch var' "$P${NL}"'eval '"'"'tmp=/'"'"
expect_reject 'eval with a double-quoted assignment of a scratch var' "$P${NL}"'eval "tmp=$x"'
expect_accept 'cd re-resolve in place and into a new name' "$P${NL}"'tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
phys=$(cd "${tmp:?}" && pwd -P) || exit 1
trap '"'"'rm -rf "${tmp:?}"; rm -rf "${phys:?}/sub"'"'"' EXIT'
expect_reject 'scratch var assigned before its mktemp' "tmp=/${NL}$P"
expect_reject '"${tmp:?}/$sub" in a trap' "$P${NL}"'trap '"'"'rm -rf "${tmp:?}/$sub"'"'"' EXIT'
expect_reject 'multi-line tmp=$( cd re-resolve' "$P${NL}"'tmp=$(
    cd "${tmp:?}" && pwd -P
) || exit 1'
fx_name=check-no-pid-tempfiles.sh
expect_reject "sed ... <<'FIXTURE' | bash, in check-no-pid-tempfiles.sh" "sed -e s/a/b/ <<'FIXTURE' | bash${NL}tmp=\$(mktemp -d)${NL}FIXTURE"
fx_name=check-x.sh
expect_accept 'unset tmp; f() { local tmp; tmp=x; }; a different variable name' "$P${NL}trap 'rm -rf \"\${tmp:?}\"' EXIT${NL}unset tmp${NL}f() { local tmp; tmp=x; }${NL}g() {${NL}    local tmp${NL}    tmp=\$1${NL}}${NL}other=/ "'; for t in a; do :; done'

# -- LOOP256: sourced helpers and plain deletes
mklib() { # <dir> <check content> <lib content>: a two-file tree, tests/check-x.sh plus tests/lib/helper.sh
    mkdir -p "${1:?}/tests/lib" || return 1
    printf '%s\n' "$2" > "${1:?}/tests/check-x.sh"
    printf '%s\n' "$3" > "${1:?}/tests/lib/helper.sh"
}
expect_lib() { # <reject|accept> <label> <check content> <lib content>
    local d o
    fx_n=$((fx_n + 1)); d="${fx:?}/$fx_n"
    mklib "$d" "$3" "$4" || { report "selftest: $2 (fixture)" 1; return; }
    o=$(scan_root "$d")
    if [ "$1" = reject ]; then report "selftest rejects: $2" "$([ -n "$o" ] && echo 0 || echo 1)"
    else report "selftest accepts: $2" "$([ -z "$o" ] && echo 0 || echo 1)"; [ -z "$o" ] || printf '%s\n' "$o"; fi
}
expect_reason() { # <label> <regex that the violation output must match> <content>
    local d o
    fx_n=$((fx_n + 1)); d="${fx:?}/$fx_n"
    mkfx "$d" "$3" || { report "selftest: $1 (fixture)" 1; return; }
    o=$(scan_root "$d")
    report "selftest rejects with $2: $1" "$(printf '%s\n' "$o" | grep -q "$2" && echo 0 || echo 1)"
}
TRAP="trap 'rm -rf \"\${tmp:?}\"' EXIT"
expect_lib reject 'a lib function reassigning a scratch name without local' "$P${NL}$TRAP" "reset_scratch() {${NL}    tmp=\"\$1\"${NL}}"
expect_lib reject 'a lib function assigning a scratch name via for without local' "$P${NL}$TRAP" "f() {${NL}    for tmp in a b; do :; done${NL}}"
expect_lib accept 'a lib function with local for the scratch name, and a global of another name' "$P${NL}$TRAP" "f() {${NL}    local tmp${NL}    tmp=\$1${NL}    other=\$2${NL}}"
expect_lib accept 'a lib assignment to a scratch name outside any function' "$P${NL}$TRAP" 'tmp_default=x'
expect_reject 'bare rm -rf "$var" outside a trap' "$P${NL}"'rm -rf "$tmp/sub"'
expect_reject 'bare rm -rf "${var}" outside a trap' "$P${NL}"'rm -rf "${tmp}"'
expect_reject 'bare rm -fr "$var" in a function' "$P${NL}"'f() { rm -fr "$tmp"; }'
expect_reject 'bare rm -r -f "$var" after &&' "$P${NL}"'[ -d "$tmp" ] && rm -r -f "$tmp"'
expect_reject 'rm -rf with a later bare variable operand' "$P${NL}"'rm -rf "${tmp:?}/a" "$other"'
NQ="cat <<'EOF'${NL}cat <<'IDEOF'${NL}inner${NL}IDEOF${NL}EOF"
expect_reject "a nested <<'X' inside a quoted heredoc, then a bare recursive delete (hidden from the old tokenizer)" "$P${NL}$NQ${NL}:${NL}"'rm -rf "$tmp/after"'
expect_accept "a nested <<'X' inside a quoted heredoc, then a guarded delete" "$P${NL}$NQ${NL}:${NL}"'rm -rf "${tmp:?}/after"'
expect_accept 'guarded and literal-led recursive deletes, non-recursive rm, git rm' "$P${NL}$TRAP"'
rm -rf "${tmp:?}/sub" "${tmp:?}/x/$n"
rm -rf "/tmp/fixed.$$"
rm -f "$tmp/file"
git -C "$tmp" rm -rq .claude
f() { rm -rf "${tmp:?}"; }'

# -- LOOP256 round 3: a nested heredoc inside a shell-fed body, and a heredoc that never closes
expect_reason "bash <<'EOF' with a nested cat <<'IN', then a bad trap (old tokenizer dropped the rest)" '\[trap\]' "bash <<'EOF'${NL}cat <<'IN'${NL}inner${NL}IN${NL}EOF${NL}:${NL}trap 'rm -rf \"\$tmp\"' EXIT"
expect_accept "bash <<'EOF' with a nested cat <<'IN', then a canonical trap" "bash <<'EOF'${NL}cat <<'IN'${NL}inner${NL}IN${NL}EOF${NL}:${NL}$P${NL}$TRAP"
expect_reject "a heredoc that never closes" "cat <<'EOF'${NL}text${NL}:"
expect_reject "a heredoc opener on the last line" "cat <<'EOF'"

expect_reason "an escaped quote inside \$'...' then a trap" '\[trap\]' "echo \$'it\\'s'${NL}trap \"echo x\" EXIT"
expect_reason "a quote inside \${...} then a trap" '\[trap\]' "y=\${v:-'a}b'}${NL}trap \"echo x\" EXIT"
expect_reason "an open quote at end of file" '\[unclosed\]' "echo 'abc"
expect_reason "an open \${ at end of file" '\[unclosed\]' 'echo ${abc'
expect_accept "a \$'...' with an escaped quote, then a canonical trap" "echo \$'it\\'s'${NL}$P${NL}$TRAP"

# -- LOOP256 round 5: heredoc operator glued inside a word, $' with an escaped or doubled $, arithmetic shifts
HT='trap "echo x" EXIT'"${NL}# it's"
expect_reason "cat<<EOF glued, then a bad trap and an apostrophe comment" '\[trap\]' "cat<<'EOF'${NL}it's${NL}EOF${NL}$HT"
expect_reason "cmd >f<<EOF glued, then a bad trap and an apostrophe comment" '\[trap\]' "cat >f<<'EOF'${NL}it's${NL}EOF${NL}$HT"
expect_reason "echo \$\$'a\\' (pid, then a plain quote), then a bad trap" '\[trap\]' "echo \$\$'a\\'${NL}$HT"
expect_reason "echo \\\$'a\\' (escaped dollar, plain quote), then a bad trap" '\[trap\]' "echo \\\$'a\\'${NL}$HT"
HB="cat <<'EOF'${NL}it's${NL}EOF${NL}$HT"
expect_reason "a subshell starting a line, then a heredoc with an apostrophe and a bad trap" '\[trap\]' "(cd / && true)${NL}$HB"
expect_reason "an unclosed (( on a line, then a heredoc with an apostrophe and a bad trap" '\[trap\]' "x = ((1, 2), 3)${NL}((cd /; true) && true)${NL}$HB"
expect_reason "(( a numeric shift, then a heredoc with an apostrophe and a bad trap" '\[trap\]' "y=\$((1 << 2))${NL}(( x = 1 << 2 ))${NL}$HB"
expect_reason "y=\$(((1+2)*3)) then a heredoc with an apostrophe and a bad trap" '\[trap\]' "y=\$(((1+2)*3))${NL}$HB"
expect_reason "((x=(1+2)*3)) then a heredoc with an apostrophe and a bad trap" '\[trap\]' "((x=(1+2)*3))${NL}$HB"
expect_reason "a heredoc body holding :-(( then a heredoc with an apostrophe and a bad trap" '\[trap\]' "cat <<'ONE'${NL}\${v:-((}${NL}ONE${NL}$HB"
expect_reason "((cd /); true) then a heredoc with an apostrophe and a bad trap" '\[trap\]' "((cd /); true)${NL}$HB"
expect_reason "a heredoc with a digit-led tag, then a bad trap and an apostrophe comment" '\[trap\]' "cat <<1E${NL}it's${NL}1E${NL}$HT"
expect_reason "a heredoc with an all-digit tag, then a bad trap and an apostrophe comment" '\[trap\]' "cat <<12${NL}it's${NL}12${NL}$HT"
expect_accept 'a here-string <<< and arithmetic shifts are not heredocs' 'cat <<< "x"
cat<<<"y"
y=$((1 << 2))
y=$((1<<2))
(( x = 1 << 2 ))
((x=1<<2))'

# -- LOOP261: follow-ups from the LOOP256 review -- quotes inside ${...} and =( ... ), wrapped deletes, "${N:?}",
#    `..` in plain deletes, an eval in a lib function, and the (( shift judged at the << itself
expect_reason "a quote inside \${...} then a bad trap, rebalanced by a later apostrophe (passed silently before)" '\[trap\]' "y=\${v:-'a}b'}${NL}$HT"
expect_reason "a double quote inside \${...} then a bad trap and an apostrophe comment" '\[trap\]' "y=\${v:-\"a}b\"}${NL}$HT"
expect_accept "quotes and an escaped brace inside \${...}, then a canonical trap" "y=\${v:-'a}b'}; z=\${v:-\"c}d\"}; w=\${v//\\}/x}${NL}$P${NL}$TRAP"
expect_reason "arr=( ')' ) then a bad trap, rebalanced by a later apostrophe (passed silently before)" '\[trap\]' "arr=( ')' )${NL}$HT"
expect_reason "arr=( \")\" ) then a bad trap and an apostrophe comment" '\[trap\]' "arr=( \")\" )${NL}$HT"
expect_accept "array literals with quoted and escaped parentheses, then a canonical trap" "arr=( ')' \")\" \\) \"\$(echo ')')\" )${NL}arr+=(x)${NL}$P${NL}$TRAP"
for wr in 'sudo' 'nice -n 10' 'nohup' 'env -u X Y=1' 'exec' 'timeout -s KILL 5' 'xargs -0 -I{}' 'exec env' 'command -p'; do
    expect_reason "a bare recursive delete behind $wr" '\[rmvar\]' "$P${NL}$TRAP${NL}$wr rm -rf \"\$tmp/sub\""
done
expect_accept 'guarded recursive deletes behind the wrappers; exec with a redirection or a variable command' "$P${NL}$TRAP"'
sudo rm -rf "${tmp:?}/a"
nice -n 10 rm -rf "${tmp:?}/b"
env -u X Y=1 rm -rf "${tmp:?}/c"
timeout -s KILL 5 rm -rf "${tmp:?}/d"
printf "%s\n" "${tmp:?}/e" | xargs -0 rm -rf
exec 3>&1
exec "$cmd" "$@"'
expect_accept 'rm -rf "${1:?}/sub" (a guarded positional) outside any trap' "$P${NL}$TRAP${NL}"'nuke() { rm -rf "${1:?}/sub"; }'
expect_reject 'rm -rf "${1:?}" in a helper the trap cleanup calls (a positional is not a scratch variable)' "$P${NL}nuke() {${NL}    rm -rf \"\${1:?}\"${NL}}${NL}cleanup() {${NL}    nuke \"\$tmp\"${NL}}${NL}trap cleanup EXIT"
expect_reason 'a plain rm -rf "${tmp:?}/.." outside any trap' '\[rmvar\] a recursive rm must not name a \.\. path' "$P${NL}$TRAP${NL}"'rm -rf "${tmp:?}/.."'
expect_reason 'a plain rm -rf ../x' '\[rmvar\] a recursive rm must not name a \.\. path' 'rm -rf ../x'
expect_reason 'a plain rm -rf "$d/../y"' '\[rmvar\] a recursive rm must not name a \.\. path' 'rm -rf "$d/../y"'
expect_accept 'plain deletes of dotted sub paths that are not a .. segment' "$P${NL}$TRAP${NL}"'rm -rf "${tmp:?}/..x" "${tmp:?}/x.." "${tmp:?}/.hidden" "${tmp:?}/a..b"'
expect_lib reject 'a lib function with eval assigning a scratch name (judged against the whole scan)' "$P${NL}$TRAP" "f() {${NL}    eval tmp=/x${NL}}"
expect_lib accept 'a lib function with eval assigning a non-scratch name' "$P${NL}$TRAP" "f() {${NL}    eval other=/x${NL}}"
expect_reason "(( y = 1 )); cat <<1 (a closed ((), then a bad trap and an apostrophe comment" '\[trap\]' "(( y = 1 )); cat <<1${NL}it's${NL}1${NL}$HT"
expect_reason "echo \"((\"; cat <<1 (a quoted ((), then a bad trap and an apostrophe comment" '\[trap\]' "echo \"((\"; cat <<1${NL}it's${NL}1${NL}$HT"
expect_reason "cat <<1; (( y = 1 )) (the (( after the <<), then a bad trap and an apostrophe comment" '\[trap\]' "cat <<1; (( y = 1 ))${NL}it's${NL}1${NL}$HT"
expect_reason ": \$((1)); cat <<1E then a bad trap and an apostrophe comment" '\[trap\]' ": \$((1)); cat <<1E${NL}it's${NL}1E${NL}$HT"
expect_accept 'shifts inside an open (( on the same line as a closed one' 'y=$((1 << 2)); (( x = 1 << 2 ))
(( a = 1 )); (( b = a << 1 ))'
# -- LOOP261 round 2 (security review): comments and $'...' inside a multi-line array literal, a quote open at the end
#    of its line inside =( ... ) / ${...}, live "$((...))" arithmetic inside double quotes, exec -a, "${0:?}"
RP=')'    # spliced in so the bare `pattern)` arm below does not read as an unbalanced paren to check-bash32-safety
AT="trap \"echo BADTRAP-RAN\" EXIT${NL}# it's fine${NL}case \"\${1:-x}\" in${NL}    x${RP} : ;;${NL}esac"
expect_reason "a multi-line array with an apostrophe in a comment, then a bad trap, an apostrophe and a case pattern (passed silently before)" '\[trap\]' "arr=(${NL}    a   # do not touch the user's files${NL})${NL}$AT"
expect_reason "arr=( \$'it\\'s' ) then a bad trap, an apostrophe and a case pattern (passed silently before)" '\[trap\]' "arr=( \$'it\\'s' )${NL}$AT"
expect_accept "a multi-line array with a comment, \$'...' and a quoted ), then a canonical trap" "arr=(${NL}    a   # the user's files${NL}    \$'it\\'s' ')' \"x\"   #)${NL})${NL}$P${NL}$TRAP"
expect_reason "a quote opened inside =( ... ) that is still open at the end of its line" '\[unclosed\]' "arr=( 'a${NL}b' )${NL}$P${NL}$TRAP"
expect_reason "a quote opened inside \${...} that is still open at the end of its line" '\[unclosed\]' "y=\${v:-'a${NL}b'}${NL}$P${NL}$TRAP"
expect_accept 'live arithmetic shifts inside double quotes are not heredocs' 'x=1
echo "$((x << 2))"
echo "$(( (1<<2) + 1 ))"
echo done'
expect_reason "echo \"\$((1 << 2))\" then a bad trap and a line holding 2 (the shift read as a heredoc tag hid the trap before)" '\[trap\]' "echo \"\$((1 << 2))\"${NL}trap \"echo x\" EXIT${NL}2"
expect_reason 'a bare recursive delete behind exec -a NAME' '\[rmvar\]' "$P${NL}$TRAP${NL}exec -a nuke rm -rf \"\$tmp/sub\""
expect_reason 'rm -rf "${0:?}" (the script path is not a positional)' '\[rmvar\]' 'rm -rf "${0:?}"'
expect_accept 'rm -rf "${10:?}/x" (a two-digit positional)' "$P${NL}$TRAP${NL}"'nuke() { rm -rf "${10:?}/x"; }'
# -- LOOP261 round 2 (correctness review): the same comment gap with a case pattern after, $'...' inside ${...}, a
#    whole-word eval match, a killing fixture for each new reader piece, a redirection behind a wrapper
expect_reason "arr=( / a # it's / b / ) then a bad trap, an apostrophe and a case pattern (passed silently before)" '\[trap\]' "arr=(${NL}  a # it's${NL}  b${NL})${NL}trap \"echo TRAP-RAN\" EXIT${NL}# it's${NL}x=a${NL}case \$x in a) : ;; esac"
expect_reason "y=\${v:-\$'a\\'b'} in a function, then a bad trap and an apostrophe (passed silently before)" '\[trap\]' "g() {${NL}  y=\${v:-\$'a\\'b'}${NL}  trap \"echo TRAP-RAN\" EXIT${NL}  # it's${NL}}${NL}g"
expect_accept "y=\${v:-\$'a\\'b'} then a canonical trap" "y=\${v:-\$'a\\'b'}${NL}$P${NL}$TRAP"
expect_lib accept 'a lib eval "max=3" while x is a scratch name in another file (whole-word match)' "x=\$(mktemp -d \"\${TMPDIR:-/tmp}/x.XXXXXX\") || exit 1${NL}trap 'rm -rf \"\${x:?}\"' EXIT" "f() {${NL}    eval \"max=3\"${NL}}"
expect_lib reject 'a lib eval "x=3" while x is a scratch name in another file' "x=\$(mktemp -d \"\${TMPDIR:-/tmp}/x.XXXXXX\") || exit 1${NL}trap 'rm -rf \"\${x:?}\"' EXIT" "f() {${NL}    eval \"x=3\"${NL}}"
expect_reason "y=\${v:-\\'} (an escaped quote inside \${...}) then a bad trap and an apostrophe" '\[trap\]' "y=\${v:-\\'}${NL}$HT"
expect_reason "arr=( \\' ) (an escaped quote inside an array) then a bad trap and an apostrophe" '\[trap\]' "arr=( \\' )${NL}$HT"
expect_reason "echo '(('; cat <<1 (a single-quoted ((), then a bad trap and an apostrophe comment" '\[trap\]' "echo '(('; cat <<1${NL}it's${NL}1${NL}$HT"
expect_reason "(( y = 1 )); cat << 1 (spaced operator after a closed ((), then a bad trap and an apostrophe comment" '\[trap\]' "(( y = 1 )); cat << 1${NL}it's${NL}1${NL}$HT"
expect_reason 'a bare recursive delete behind nice 2>/dev/null' '\[rmvar\]' "$P${NL}$TRAP${NL}nice 2>/dev/null rm -rf \"\$tmp/sub\""
expect_reason 'a bare recursive delete behind timeout 2>/dev/null 5 (the redirection is not a duration)' '\[rmvar\]' "$P${NL}$TRAP${NL}timeout 2>/dev/null 5 rm -rf \"\$tmp/sub\""
# -- LOOP261 round 3 (correctness review): a killing fixture for each round-2 reader piece, a bare redirection operator
expect_reason "arr=( 'x / y' ) (a quote open at the end of line 1 inside an array), then a bad trap, an apostrophe and a case pattern" ':1: \[unclosed\] a quote opened inside an array literal .* still open at the end of its line' "arr=( 'x${NL}y' )${NL}trap \"echo TRAP-RAN\" EXIT${NL}# it's${NL}x=a${NL}case \$x in a) : ;; esac"
expect_reason "y=\${v:-'x / y'} in a function (a quote open at the end of line 2 inside \${...}), then a bad trap" ':2: \[unclosed\] a quote opened inside .* still open at the end of its line' "g() {${NL}  y=\${v:-'x${NL}y'}${NL}  trap \"echo TRAP-RAN\" EXIT${NL}}${NL}g"
expect_reason "echo \"\$((1))\"; cat <<1 (a closed \$(( inside double quotes), then a bad trap and an apostrophe comment" '\[trap\]' "echo \"\$((1))\"; cat <<1${NL}it's${NL}1${NL}$HT"
expect_reason "arr=( \${#x} a ) (a # inside \${...} is not a comment), then a bad trap and a case pattern" '\[trap\]' "x=abc${NL}arr=( \${#x} a )${NL}trap \"echo TRAP-RAN\" EXIT${NL}case \$x in abc${RP} : ;; esac"
expect_reason 'a bare recursive delete behind nice &>/dev/null' '\[rmvar\]' "$P${NL}$TRAP${NL}nice &>/dev/null rm -rf \"\$tmp/sub\""
expect_reason 'a bare recursive delete behind nice > /dev/null (a bare operator, its target the next word)' '\[rmvar\]' "$P${NL}$TRAP${NL}nice > /dev/null rm -rf \"\$tmp/sub\""
expect_reason 'a bare recursive delete behind timeout 2>> /dev/null 5' '\[rmvar\]' "$P${NL}$TRAP${NL}timeout 2>> /dev/null 5 rm -rf \"\$tmp/sub\""
# -- LOOP261 round 4 (correctness + security reviews): killing fixtures for the round-3 pieces, `>|` kept as one word,
#    `<<<` as a bare operator, a redirection before the command word at statement start
expect_reason "arr=( ''#x ) (a # right after a quote is not a comment), then a bad trap and a case pattern" '\[trap\]' "arr=( ''#x ); trap \"echo TRAP-RAN\" EXIT${NL}echo \"\${arr[0]}\"${NL}x=a${NL}case \$x in a${RP} : ;; esac"
for rd in '&> /dev/null' '< /dev/null' '>& /dev/null' '<> /dev/null' '>| /dev/null' '2>| /dev/null' '<<< x'; do
    expect_reason "a bare recursive delete behind nice $rd (a bare operator, its target the next word)" '\[rmvar\]' "$P${NL}$TRAP${NL}nice $rd rm -rf \"\$tmp/sub\""
done
expect_reason 'a bare recursive delete behind sudo <<< x' '\[rmvar\]' "$P${NL}$TRAP${NL}sudo <<< x rm -rf \"\$tmp/x\""
expect_reason 'echo \>|rm -rf "$tmp/sub" (an escaped > then a real pipe)' '\[rmvar\]' "$P${NL}$TRAP${NL}echo \\>|rm -rf \"\$tmp/sub\""
expect_reason 'a bare recursive delete after a leading >| /dev/null (no wrapper)' '\[rmvar\]' "$P${NL}$TRAP${NL}>| /dev/null rm -rf \"\$tmp/sub\""
expect_reason 'a bare recursive delete after a leading 2>/dev/null (no wrapper)' '\[rmvar\]' "$P${NL}$TRAP${NL}2>/dev/null rm -rf \"\$tmp/sub\""
expect_accept 'redirections after the command word, a pipe after a quoted >, and a here-string stay ordinary' "$P${NL}$TRAP"'
echo a >| "${tmp:?}/f"
echo ">" | cat
printf %s x >"${tmp:?}/g" 2>&1
read -r v <<< "y"'
# -- LOOP261 round 3 (security review): an escaped blank before `#` inside =( ... ) is not a word start
expect_reason "arr=( a\\ #b ); then a bad trap, an apostrophe and a case pattern (a\\ #b is one word; passed silently before)" '\[trap\]' "arr=( a\\ #b ); trap \"echo BADTRAP-RAN\" EXIT${NL}echo \"\${arr[0]}\"${NL}# it's${NL}case \"\${1:-x}\" in${NL}    x${RP} : ;;${NL}esac"
expect_accept "arr=( a #c / b ) with a real comment, and arr=( a\\ #b ) with an escaped blank, then a canonical trap" "arr=( a #c${NL}b )${NL}arr2=( a\\ #b )${NL}$P${NL}$TRAP"
expect_reason "arr=( a\\ / #b ) (a backslash-newline joins the word, #b is not a comment), then a bad trap, an apostrophe and a case pattern" '\[trap\]' "arr=( a\\${NL}#b ); trap \"echo BADTRAP-RAN\" EXIT${NL}# it's${NL}case \"\${1:-x}\" in${NL}    x${RP} : ;;${NL}esac"

fx_n=$((fx_n + 1)); bad="${fx:?}/$fx_n"
mkfx "$bad" 'tmp=$(mktemp -d)' && SCRATCH_SAFETY_CHILD=1 /bin/bash "$0" "$bad" >/dev/null 2>&1; rc=$?
report "selftest: the guard exits non-zero when pointed at a bad tree" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

[ "$fail" -eq 0 ] || { echo "FAILED: $fail"; exit 1; }
echo "OK"
