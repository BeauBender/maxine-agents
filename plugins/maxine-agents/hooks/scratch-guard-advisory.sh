#!/bin/bash
# PreToolUse advisory. Flags a Bash command that builds a path from an unguarded scratch variable
# (`"$T/x"`, `> "$tmp/out"`, `mkdir -p "$S/a"`, `cd "$T"`). If the variable is empty (a failed mktemp,
# an unset export in a chain that never ran) the path silently becomes `/x` and the write lands at the
# filesystem root; the fix is the `${VAR:?}` form, which aborts the command instead.
# Where the warning goes: Claude never sees stderr from a hook that exits 0, nor plain PreToolUse stdout.
# The documented way to warn without changing the permission decision is exit 0 with
#   {"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"scratch-guard: ..."}}
# on stdout, deliberately with no permissionDecision key ("allow" would skip the permission prompt).
# No finding: nothing is printed, and no stderr copy is written. Advisory only: always exits 0 and fails
# open on every parse problem (bad JSON, missing field, awk failure, oversized command). Parse-only: the
# command text reaches awk through the environment and is never executed, eval'd or sourced.
# Knob: agentSafety.scratchVars (default ["T","TMPDIR","tmp","S"]). On-switch: devloop_enabled.
set -uo pipefail

# Knob detail: agentSafety.scratchVars entries that are not shell identifiers, or are longer than 32
# characters, are dropped; the list is read with globbing off.
# Heuristic (a scan, not a shell parser):
#   - a listed variable written `$VAR` or `${VAR}` outside single quotes, at the start of a word (also
#     after an opening quote, `>`, `=`), directly followed by `/` (or by `"/`), is flagged;
#   - the same expansion standing alone is flagged when the segment's command is rm, cd or mkdir
#     (after `sudo`, `env`, `command`, `builtin`, `exec`, `nice`, `time`, option words and `VAR=value`
#     prefixes);
#   - guarded forms are silent: `${V:?}` / `${V?}`, and `${V:-word}` / `${V-word}` / `${V:=word}` /
#     `${V=word}` with a NON-EMPTY word. `${V:-}`, `${V-}`, `${V}` and every `+`/`:+` form are
#     unguarded (the empty case still yields `/x`) and are flagged;
#   - single-quoted text is NOT scanned: the hook sees the command before the shell expands it. A
#     single-quoted trap body (`trap 'rm -rf $T/x' EXIT`) expands later, at trap time, and is
#     deliberately not flagged;
#   - a `#` comment (word-initial, outside quotes) is skipped to the end of the line, so an apostrophe
#     in a comment does not disable the scan;
#   - heredocs: a quoted-delimiter body (`<<'EOF'`) is literal and skipped; an unquoted-delimiter body
#     is scanned as text WITHOUT quote tracking (an apostrophe in prose is harmless);
#   - a command over 65536 characters is not scanned.

_sg_dir=$(cd "$(dirname "$0")" && pwd) || exit 0
# shellcheck source=/dev/null
. "$_sg_dir/../lib/config.sh" 2>/dev/null || exit 0
# shellcheck source=/dev/null
. "$_sg_dir/../lib/heartbeat.sh" 2>/dev/null || true

devloop_enabled || exit 0
devloop_heartbeat "scratch-guard-advisory.sh" 2>/dev/null || true

# tr -d '\0' keeps bash from warning about a NUL byte in the command substitution.
payload=$( { cat 2>/dev/null | tr -d '\0' 2>/dev/null; } ) || exit 0
[ -n "$payload" ] || exit 0

tool=$(_devloop_getpath "$payload" tool_name 2>/dev/null) || exit 0
[ "$tool" = "Bash" ] || exit 0
{ cmd=$(_devloop_getpath "$payload" tool_input.command 2>/dev/null | tr -d '\000'); } 2>/dev/null || exit 0
[ -n "$cmd" ] || exit 0
[ "${#cmd}" -le 65536 ] || exit 0
case "$cmd" in
    *'$'*) ;;
    *) exit 0 ;;
esac

raw=$(devloop_config agentSafety.scratchVars '["T","TMPDIR","tmp","S"]' 2>/dev/null) || exit 0
vars=""
set -f
for _sg_v in $(printf '%s' "$raw" | grep -o '"[^"]*"' 2>/dev/null | tr -d '"'); do
    case "$_sg_v" in
        ''|[0-9]*|*[!A-Za-z0-9_]*) continue ;;   # not an identifier: dropped
        ?????????????????????????????????*) continue ;;   # longer than 32 chars: dropped
    esac
    vars="$vars $_sg_v"
done
set +f
[ -n "$vars" ] || exit 0

out=$(SCG_CMD="$cmd" SCG_VARS="$vars" awk '
function isid(c) { return c ~ /^[A-Za-z0-9_]$/ }
function isws(c) { return c == " " || c == "\t" }
function isop(c) { return c == ";" || c == "|" || c == "&" || c == "(" || c == ")" }
function snippet(s, j, n,   r, c) {
    r = ""
    while (j <= n) { c = substr(s, j, 1); if (c ~ /[A-Za-z0-9._\/-]/ && length(r) < 12) { r = r c; j++ } else break }
    return r
}
function note(msg) { if (!(msg in seen)) { seen[msg] = 1; order[++cnt] = msg } }
function baseof(w,   k) { k = index(w, "/"); while (k > 0) { w = substr(w, k + 1); k = index(w, "/") } return w }
function scan(s, trackq,   n, i, c, sq, dq, segstart, inw, cw, cmdw, j, name, braced, guarded, nc, op, wd, k, p, pc, wordstart, f, k2, sn, np, h, hd, hq, hdash, pos, e, line, cl, body, q, dash, quoted, dl, ci, cb) {
    n = length(s); i = 1; sq = 0; dq = 0; segstart = 1; inw = 0; cw = ""; cmdw = ""; np = 0
    while (i <= n) {
        c = substr(s, i, 1)
        if (trackq && sq) { if (c == "\047") sq = 0; i++; continue }
        if (c == "\\") { if (!inw) { inw = 1; cw = "" }; i += 2; continue }
        if (trackq && c == "\047" && !dq) { sq = 1; if (!inw) { inw = 1; cw = "" }; i++; continue }
        if (trackq && c == "\"") { dq = !dq; if (!inw) { inw = 1; cw = "" }; i++; continue }
        if (!dq && c == "\n") {
            if (inw) { inw = 0; if (segstart) { if (cw in pre || cw ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || substr(cw, 1, 1) == "-") { } else { segstart = 0; cmdw = cw } } }
            segstart = 1; cmdw = ""
            if (trackq && np > 0) {
                pos = i + 1
                for (h = 1; h <= np; h++) {
                    body = ""
                    while (pos <= n) {
                        e = index(substr(s, pos), "\n")
                        if (e == 0) { line = substr(s, pos); pos = n + 1 } else { line = substr(s, pos, e - 1); pos = pos + e }
                        cl = line
                        if (hdash[h]) sub(/^\t+/, "", cl)
                        if (cl == hd[h]) break
                        body = body line "\n"
                    }
                    if (!hq[h]) scan(body, 0)
                }
                np = 0; i = pos; continue
            }
            i++; continue
        }
        if (trackq && !dq && !inw && c == "#") {
            e = index(substr(s, i), "\n")
            if (e == 0) i = n + 1; else i = i + e - 1
            continue
        }
        if (trackq && !dq && c == "<" && substr(s, i + 1, 1) == "<" && substr(s, i + 2, 1) != "<") {
            j = i + 2; dash = 0
            if (substr(s, j, 1) == "-") { dash = 1; j++ }
            while (isws(substr(s, j, 1))) j++
            q = substr(s, j, 1); quoted = 0; dl = ""
            # a delimiter starts with a letter, _, a quote or \ (so $((1<<2)) is not a heredoc)
            if (q !~ /^[A-Za-z_\047"\\]$/) { i = i + 2; continue }
            if (q == "\047" || q == "\"") {
                quoted = 1; j++
                while (j <= n && substr(s, j, 1) != q) { dl = dl substr(s, j, 1); j++ }
                j++
            } else {
                if (q == "\\") { quoted = 1; j++ }
                while (j <= n) { ci = substr(s, j, 1); if (isws(ci) || isop(ci) || ci == "\n" || ci == "<" || ci == ">") break; dl = dl ci; j++ }
            }
            if (dl != "") { np++; hd[np] = dl; hq[np] = quoted; hdash[np] = dash }
            if (inw) { inw = 0 }
            i = j; continue
        }
        if (!dq && isop(c)) {
            if (inw) { inw = 0; if (segstart) { if (cw in pre || cw ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || substr(cw, 1, 1) == "-") { } else { segstart = 0; cmdw = cw } } }
            segstart = 1; cmdw = ""; i++; continue
        }
        if (!dq && isws(c)) {
            if (inw) { inw = 0; if (segstart) { if (cw in pre || cw ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || substr(cw, 1, 1) == "-") { } else { segstart = 0; cmdw = cw } } }
            i++; continue
        }
        if (!inw) { inw = 1; cw = "" }
        if (length(cw) < 32) cw = cw c
        if (c == "$") {
            j = i + 1; name = ""; braced = 0; guarded = 0
            if (substr(s, j, 1) == "{") { braced = 1; j++ }
            while (j <= n && isid(substr(s, j, 1))) { name = name substr(s, j, 1); j++ }
            if (name != "" && (name in listed)) {
                if (braced) {
                    nc = substr(s, j, 1)
                    if (nc == "}") { j++ }
                    else {
                        k = index(substr(s, j), "}")
                        if (k == 0) { guarded = 1; j = n + 1 }
                        else {
                            op = (nc == ":") ? substr(s, j, 2) : nc
                            wd = substr(s, j + length(op), k - 1 - length(op))
                            if (op == ":?" || op == "?") guarded = 1
                            else if (op == ":-" || op == "-" || op == ":=" || op == "=") guarded = (wd != "")
                            else guarded = 0
                            j = j + k
                        }
                    }
                }
                p = i - 1; pc = (p >= 1) ? substr(s, p, 1) : ""
                if ((pc == "\"" || pc == "\047") && p >= 1) { p--; pc = (p >= 1) ? substr(s, p, 1) : "" }
                wordstart = (pc == "" || isws(pc) || isop(pc) || pc == "\n" || pc == ">" || pc == "<" || pc == "=")
                if (!guarded && wordstart) {
                    f = substr(s, j, 1); k2 = j
                    if (f == "\"") { k2 = j + 1; f = substr(s, k2, 1) }
                    cb = baseof(cmdw)
                    if (f == "/") {
                        sn = snippet(s, k2 + 1, n)
                        note("scratch-guard: \"$" name "/" sn "\" expands to \"/" sn "\" if " name " is empty; the guarded form is \"${" name ":?}/" sn "\"")
                    } else if (!segstart && (cb == "rm" || cb == "cd" || cb == "mkdir") && (f == "" || f == "\"" || isws(f) || isop(f) || f == "\n")) {
                        note("scratch-guard: " cb " \"$" name "\" has an empty target if " name " is empty; the guarded form is \"${" name ":?}\"")
                    }
                }
                i = j; continue
            }
        }
        i++
    }
}
BEGIN {
    nv = split(ENVIRON["SCG_VARS"], va, " ")
    for (k = 1; k <= nv; k++) listed[va[k]] = 1
    split("sudo env command builtin exec nice time", pl, " ")
    for (k in pl) pre[pl[k]] = 1
    scan(ENVIRON["SCG_CMD"], 1)
    for (k = 1; k <= cnt && k <= 3; k++) print order[k]
}
' 2>/dev/null) || exit 0

[ -n "$out" ] || exit 0

# Join the findings with "; " and close the sentence.
text=$(printf '%s\n' "$out" | awk 'BEGIN { s = "" } { s = (s == "" ? $0 : s "; " $0) } END { printf "%s.", s }' 2>/dev/null) || exit 0
[ -n "$text" ] || exit 0

# The text is built only from fixed words, listed identifiers and [A-Za-z0-9._/-] snippets, so escaping
# backslash and double quote is enough for valid JSON (no jq: tests/check-no-system-jq.sh).
esc=$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g' 2>/dev/null) || exit 0
json=$(printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}' "$esc")
[ -n "$json" ] || exit 0
printf '%s\n' "$json"
exit 0
