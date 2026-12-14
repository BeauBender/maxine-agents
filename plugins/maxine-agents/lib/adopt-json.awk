# adopt-json.awk — the top-level object splitter behind scripts/adopt-apply.sh's config MERGE.
# Invoked via `awk -v mode=... -f adopt-json.awk <file>`, never sourced.
# Why a second awk program: lib/devloop-json.awk is a dotted-path READER and cannot enumerate an
# object's keys, so it cannot rewrite a config while preserving keys the writer knows nothing about.
# This one splits ONE object into (key, raw value text) pairs in document order, values VERBATIM.
# Not a general JSON parser: the constrained maxine-agents.json subset of lib/devloop-json.awk, but a value
# is skipped structurally (quote- and depth-aware), never validated. Structural failures (no root
# object, unterminated string, unbalanced braces): stderr diagnostic, exit 2.
# Modes (-v mode=): keys prints every top-level key, one per line, rc 0 (even for `{}`);
#   get (-v key="name") prints that key's raw value text, rc 0 found, rc 1 (nothing printed) absent.
# Keys match on the DECODED string. BSD-awk portable: no gensub/asort/strtonum, no length(array).

function fail(msg) {
    print "devloop-adopt-json: " msg > "/dev/stderr"
    ERRORED = 1
    exit 2
}

function skip_ws(   c) {
    while (P <= L) {
        c = substr(S, P, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r") { P++ } else { return }
    }
}

# Reads a JSON string starting at the opening quote; leaves P just past the
# closing quote; returns the DECODED contents.
function read_string(   c, e, buf) {
    if (substr(S, P, 1) != "\"") { fail("expected a string at offset " P) }
    P++
    buf = ""
    while (1) {
        if (P > L) { fail("unterminated string") }
        c = substr(S, P, 1)
        if (c == "\"") { P++; return buf }
        if (c == "\\") {
            P++
            if (P > L) { fail("unterminated escape") }
            e = substr(S, P, 1)
            if (e == "n") { buf = buf "\n" }
            else if (e == "t") { buf = buf "\t" }
            else if (e == "r") { buf = buf "\r" }
            else { buf = buf e }
            P++
            continue
        }
        buf = buf c
        P++
    }
}

# Advances P past exactly one value (of any shape), quote- and depth-aware.
# Never validates the value's interior — it is copied out verbatim by the
# caller, which is the whole point of this program.
function skip_value(   c, depth) {
    skip_ws()
    if (P > L) { fail("unexpected end of input where a value was expected") }
    c = substr(S, P, 1)
    if (c == "\"") { read_string(); return }
    if (c == "{" || c == "[") {
        depth = 0
        while (P <= L) {
            c = substr(S, P, 1)
            if (c == "\"") { read_string(); continue }
            if (c == "{" || c == "[") { depth++; P++; continue }
            if (c == "}" || c == "]") {
                depth--
                P++
                if (depth == 0) { return }
                if (depth < 0) { fail("unbalanced closing bracket at offset " P) }
                continue
            }
            P++
        }
        fail("unterminated object/array")
    }
    # bare scalar: number / true / false / null — runs to the next
    # structural delimiter at this level.
    while (P <= L) {
        c = substr(S, P, 1)
        if (c == "," || c == "}" || c == "]" || c == " " || c == "\t" || c == "\n" || c == "\r") { return }
        P++
    }
}

function trim(s) {
    sub(/^[ \t\r\n]+/, "", s)
    sub(/[ \t\r\n]+$/, "", s)
    return s
}

{ S = S $0 "\n" }

END {
    if (ERRORED) { exit 2 }
    if (mode != "keys" && mode != "get") {
        fail("unknown mode '" mode "' (want: keys|get)")
    }
    L = length(S)
    P = 1
    skip_ws()
    if (substr(S, P, 1) != "{") { fail("input does not start with a JSON object") }
    P++
    found = 0
    while (1) {
        skip_ws()
        if (P > L) { fail("unterminated root object") }
        if (substr(S, P, 1) == "}") { break }
        k = read_string()
        skip_ws()
        if (substr(S, P, 1) != ":") { fail("expected ':' after key \"" k "\"") }
        P++
        skip_ws()
        vstart = P
        skip_value()
        raw = trim(substr(S, vstart, P - vstart))
        if (mode == "keys") {
            print k
        } else if (k == key) {
            print raw
            found = 1
        }
        skip_ws()
        if (P > L) { fail("unterminated root object") }
        c = substr(S, P, 1)
        if (c == ",") { P++; continue }
        if (c == "}") { break }
        fail("expected ',' or '}' after the value for key \"" k "\"")
    }
    if (mode == "get" && found == 0) { exit 1 }
    exit 0
}
