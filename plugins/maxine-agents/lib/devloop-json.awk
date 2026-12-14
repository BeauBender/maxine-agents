# devloop-json.awk — the zero-dependency JSON parser behind lib/config.sh's awk fallback. Invoked via
# `awk -v key=... -v mode=... -f devloop-json.awk`, never sourced. Vendored BYTE-IDENTICALLY into every
# scripted plugin (tests/check-config-lib-sync.sh). NOT a general JSON parser: our constrained
# maxine-agents.json / defaults.json subset only (object nesting, scalars, FLAT string arrays; `\uXXXX` is
# decoded); a value on the path outside it is a LOUD failure (stderr diagnostic, exit 2). Contract:
# docs/config-spec.md's Dependencies section.
# Modes (-v mode=): getpath (-v key="a.b.c") prints the leaf, rc 0; nothing, rc 1 if absent or null; rc 2
#   on a subset violation. isnull (same key) prints `null`, rc 0, iff the key is PRESENT with a JSON null
#   (getpath cannot tell absent from null); rc 1 otherwise; rc 2 as getpath. pluginroot (-v prefix="name@")
#   walks installed_plugins.json's `.plugins["<name>@<marketplace>"]` records and prints the first non-empty
#   installPath, rc 0; nothing, rc 1 if none. One tokenizer and one generic skipper serve all modes.

BEGIN { HIGHBYTES = "\200\201\202\203\204\205\206\207\210\211\212\213\214\215\216\217\220\221\222\223\224\225\226\227\230\231\232\233\234\235\236\237\240\241\242\243\244\245\246\247\250\251\252\253\254\255\256\257\260\261\262\263\264\265\266\267\270\271\272\273\274\275\276\277\300\301\302\303\304\305\306\307\310\311\312\313\314\315\316\317\320\321\322\323\324\325\326\327\330\331\332\333\334\335\336\337\340\341\342\343\344\345\346\347\350\351\352\353\354\355\356\357\360\361\362\363\364\365\366\367\370\371\372\373\374\375\376\377" }

# --- \uXXXX decoding -----------------------------------------------
# JSON strings may carry any character as a \uXXXX escape (jq decodes them,
# and a hook payload's tool_input.command can contain \u0000 or \u001b), so
# the fallback must too. Output bytes: U+0000 is dropped (a shell string cannot
# hold NUL, and jq's raw output would carry one the shell then loses); < 0x80
# is the byte itself; 0x80-0x7FF 2-byte, 0x800-0xFFFF 3-byte, a surrogate
# pair 4-byte UTF-8; a lone surrogate becomes U+FFFD.
# Bytes >= 0x80 come from the octal-escape literal HIGHBYTES, not from
# sprintf("%c", n): mawk emits the raw byte there, but gawk (UTF-8 locale) and
# the 2nd-edition BWK awk emit the UTF-8 ENCODING of code point n instead.
# Octal escapes in a string literal are the one POSIX spelling of a raw byte.
function byte_of(n) {
    if (n < 128) return sprintf("%c", n)
    return substr(HIGHBYTES, n - 127, 1)
}

# hex4: the value of the 4 hex digits at S[pos..pos+3], or -1 if not exactly 4.
function hex4(pos,   h, i, v) {
    h = substr(S, pos, 4)
    if (h !~ /^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$/) return -1
    v = 0
    h = tolower(h)
    for (i = 1; i <= 4; i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
    return v
}

function utf8_of(cp) {
    if (cp == 0) return ""
    if (cp < 128) return byte_of(cp)
    if (cp < 2048) return byte_of(192 + int(cp / 64)) byte_of(128 + cp % 64)
    if (cp < 65536) return byte_of(224 + int(cp / 4096)) byte_of(128 + int(cp / 64) % 64) byte_of(128 + cp % 64)
    return byte_of(240 + int(cp / 262144)) byte_of(128 + int(cp / 4096) % 64) byte_of(128 + int(cp / 64) % 64) byte_of(128 + cp % 64)
}

# decode_u: P is at the 'u' of a \uXXXX escape. Sets UOUT to the UTF-8 bytes and
# leaves P on the LAST character consumed (the caller's P++ steps past it);
# UOUT stays "" and UBAD is set when the escape is malformed.
function decode_u(   h, lo) {
    UBAD = 0
    h = hex4(P + 1)
    if (h < 0) { UBAD = 1; return }
    P += 4
    if (h >= 55296 && h <= 56319) {
        lo = -1
        if (substr(S, P + 1, 2) == "\\u") lo = hex4(P + 3)
        if (lo >= 56320 && lo <= 57343) {
            P += 6
            UOUT = utf8_of(65536 + (h - 55296) * 1024 + (lo - 56320))
        } else {
            UOUT = utf8_of(65533)
        }
    } else if (h >= 56320 && h <= 57343) {
        UOUT = utf8_of(65533)
    } else {
        UOUT = utf8_of(h)
    }
}

function skip_ws(   c) {
    while (P <= L) {
        c = substr(S, P, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r") { P++ } else { break }
    }
}

function next_token(   c, buf, e, start) {
    skip_ws()
    if (P > L) { TTYPE = "eof"; TVAL = ""; return }
    c = substr(S, P, 1)
    if (c == "{") { TTYPE = "obj_open"; P++; return }
    if (c == "}") { TTYPE = "obj_close"; P++; return }
    if (c == "[") { TTYPE = "arr_open"; P++; return }
    if (c == "]") { TTYPE = "arr_close"; P++; return }
    if (c == ":") { TTYPE = "colon"; P++; return }
    if (c == ",") { TTYPE = "comma"; P++; return }
    if (c == "\"") {
        P++
        buf = ""
        while (1) {
            if (P > L) { TTYPE = "error"; TVAL = "unterminated string"; return }
            c = substr(S, P, 1)
            if (c == "\"") { P++; TTYPE = "string"; TVAL = buf; return }
            if (c == "\\") {
                P++
                if (P > L) { TTYPE = "error"; TVAL = "unterminated escape"; return }
                e = substr(S, P, 1)
                if (e == "n") { buf = buf "\n" }
                else if (e == "t") { buf = buf "\t" }
                else if (e == "r") { buf = buf "\r" }
                else if (e == "\"") { buf = buf "\"" }
                else if (e == "\\") { buf = buf "\\" }
                else if (e == "/") { buf = buf "/" }
                else if (e == "b") { buf = buf "\b" }
                else if (e == "f") { buf = buf "\f" }
                else if (e == "u") {
                    decode_u()
                    if (UBAD) { TTYPE = "error"; TVAL = "invalid \\u escape (needs 4 hex digits)"; return }
                    buf = buf UOUT
                }
                else { TTYPE = "error"; TVAL = "unsupported escape sequence"; return }
                P++
                continue
            }
            if (c == "\n" || c == "\r") { TTYPE = "error"; TVAL = "multi-line string (forbidden by subset)"; return }
            buf = buf c
            P++
        }
    }
    if (substr(S, P, 4) == "true") { TTYPE = "true"; TVAL = "true"; P += 4; return }
    if (substr(S, P, 5) == "false") { TTYPE = "false"; TVAL = "false"; P += 5; return }
    if (substr(S, P, 4) == "null") { TTYPE = "null"; TVAL = ""; P += 4; return }
    if (c == "-" || (c >= "0" && c <= "9")) {
        start = P
        P++
        while (P <= L) {
            c = substr(S, P, 1)
            if ((c >= "0" && c <= "9") || c == "." || c == "e" || c == "E" || c == "+" || c == "-") { P++ } else { break }
        }
        TTYPE = "number"; TVAL = substr(S, start, P - start); return
    }
    TTYPE = "error"; TVAL = "unexpected character '" c "'"
}

function skip_value() {
    if (PARSE_ERROR != "") return
    if (TTYPE == "obj_open") {
        next_token()
        if (TTYPE == "obj_close") { next_token(); return }
        while (1) {
            if (TTYPE != "string") { PARSE_ERROR = "expected object key"; return }
            next_token()
            if (TTYPE != "colon") { PARSE_ERROR = "expected ':'"; return }
            next_token()
            skip_value()
            if (PARSE_ERROR != "") return
            if (TTYPE == "comma") { next_token(); continue }
            if (TTYPE == "obj_close") { next_token(); return }
            PARSE_ERROR = "expected ',' or '}'"; return
        }
    } else if (TTYPE == "arr_open") {
        next_token()
        if (TTYPE == "arr_close") { next_token(); return }
        while (1) {
            skip_value()
            if (PARSE_ERROR != "") return
            if (TTYPE == "comma") { next_token(); continue }
            if (TTYPE == "arr_close") { next_token(); return }
            PARSE_ERROR = "expected ',' or ']'"; return
        }
    } else if (TTYPE == "string" || TTYPE == "number" || TTYPE == "true" || TTYPE == "false" || TTYPE == "null") {
        next_token()
        return
    } else if (TTYPE == "error") {
        PARSE_ERROR = TVAL
    } else {
        PARSE_ERROR = "unexpected token"
    }
}

function json_escape(s,   r) {
    r = s
    gsub(/\\/, "\\\\", r)
    gsub(/"/, "\\\"", r)
    gsub(/\n/, "\\n", r)
    gsub(/\t/, "\\t", r)
    gsub(/\r/, "\\r", r)
    return r
}

function capture_leaf(   n) {
    if (TTYPE == "string") { RTYPE = "string"; RVAL = TVAL; next_token(); return }
    if (TTYPE == "number") { RTYPE = "number"; RVAL = TVAL; next_token(); return }
    if (TTYPE == "true")   { RTYPE = "bool";   RVAL = "true"; next_token(); return }
    if (TTYPE == "false")  { RTYPE = "bool";   RVAL = "false"; next_token(); return }
    if (TTYPE == "null")   { RTYPE = "null";   RVAL = ""; next_token(); return }
    if (TTYPE == "arr_open") {
        n = 0
        next_token()
        if (TTYPE == "arr_close") { next_token(); RTYPE = "array"; NARR = 0; return }
        while (1) {
            if (TTYPE != "string") { PARSE_ERROR = "array element is not a string (subset allows flat string arrays only)"; return }
            n++
            ARR[n] = TVAL
            next_token()
            if (TTYPE == "comma") { next_token(); continue }
            if (TTYPE == "arr_close") { next_token(); break }
            PARSE_ERROR = "expected ',' or ']' in array"; return
        }
        RTYPE = "array"; NARR = n; return
    }
    if (TTYPE == "obj_open") {
        PARSE_ERROR = "requested key resolves to a nested object, not a leaf scalar/array (unsupported by design -- request a fully-qualified leaf key)"
        return
    }
    if (TTYPE == "error") { PARSE_ERROR = TVAL; return }
    PARSE_ERROR = "unexpected token where a value was expected"
}

function get_at_path(idx,   thiskey) {
    if (PARSE_ERROR != "") return
    if (TTYPE != "obj_open") { PARSE_ERROR = "expected object"; return }
    next_token()
    if (TTYPE == "obj_close") { next_token(); FOUND = 0; return }
    while (1) {
        if (TTYPE != "string") { PARSE_ERROR = "expected object key"; return }
        thiskey = TVAL
        next_token()
        if (TTYPE != "colon") { PARSE_ERROR = "expected ':'"; return }
        next_token()
        if (!FOUND && thiskey == segs[idx]) {
            if (idx == nsegs) {
                capture_leaf()
                if (PARSE_ERROR != "") return
                FOUND = 1
            } else if (TTYPE == "obj_open") {
                get_at_path(idx + 1)
                if (PARSE_ERROR != "") return
            } else {
                skip_value()
                if (PARSE_ERROR != "") return
            }
        } else {
            skip_value()
            if (PARSE_ERROR != "") return
        }
        if (TTYPE == "comma") { next_token(); continue }
        if (TTYPE == "obj_close") { next_token(); return }
        PARSE_ERROR = "expected ',' or '}'"; return
    }
}

# --- pluginroot mode: narrow traversal of installed_plugins.json's shape --
function extract_install_path_from_object(   k, got) {
    if (TTYPE != "obj_open") { PARSE_ERROR = "plugin record is not an object"; return }
    next_token()
    got = 0
    RVAL = ""
    if (TTYPE == "obj_close") { next_token(); return }
    while (1) {
        if (TTYPE != "string") { PARSE_ERROR = "expected key in plugin record"; return }
        k = TVAL
        next_token()
        if (TTYPE != "colon") { PARSE_ERROR = "expected ':'"; return }
        next_token()
        if (k == "installPath" && TTYPE == "string" && !got) {
            RVAL = TVAL
            got = 1
            next_token()
        } else {
            skip_value()
            if (PARSE_ERROR != "") return
        }
        if (TTYPE == "comma") { next_token(); continue }
        if (TTYPE == "obj_close") { next_token(); return }
        PARSE_ERROR = "expected ',' or '}'"; return
    }
}

function extract_install_path() {
    if (TTYPE == "arr_open") {
        next_token()
        if (TTYPE == "arr_close") { next_token(); RVAL = ""; return }
        if (TTYPE != "obj_open") { PARSE_ERROR = "array element is not an object"; return }
        extract_install_path_from_object()
        if (PARSE_ERROR != "") return
        while (TTYPE == "comma") {
            next_token()
            skip_value()
            if (PARSE_ERROR != "") return
        }
        if (TTYPE != "arr_close") { PARSE_ERROR = "expected ']'"; return }
        next_token()
        return
    } else if (TTYPE == "obj_open") {
        extract_install_path_from_object()
        return
    } else {
        PARSE_ERROR = "plugin record is neither array nor object"
    }
}

function find_in_plugins(   pkey, got) {
    next_token()
    if (TTYPE == "obj_close") { next_token(); FOUND = 0; return }
    got = 0
    while (1) {
        if (TTYPE != "string") { PARSE_ERROR = "expected plugin key"; return }
        pkey = TVAL
        next_token()
        if (TTYPE != "colon") { PARSE_ERROR = "expected ':'"; return }
        next_token()
        if (!got && index(pkey, prefix) == 1) {
            extract_install_path()
            if (PARSE_ERROR != "") return
            if (RVAL != "") { got = 1 }
        } else {
            skip_value()
            if (PARSE_ERROR != "") return
        }
        if (TTYPE == "comma") { next_token(); continue }
        if (TTYPE == "obj_close") { next_token(); FOUND = got; return }
        PARSE_ERROR = "expected ',' or '}'"; return
    }
}

function find_plugin_root(   thiskey) {
    if (TTYPE != "obj_open") { PARSE_ERROR = "expected object"; return }
    next_token()
    if (TTYPE == "obj_close") { next_token(); FOUND = 0; return }
    while (1) {
        if (TTYPE != "string") { PARSE_ERROR = "expected object key"; return }
        thiskey = TVAL
        next_token()
        if (TTYPE != "colon") { PARSE_ERROR = "expected ':'"; return }
        next_token()
        if (thiskey == "plugins" && TTYPE == "obj_open") {
            find_in_plugins()
            return
        }
        skip_value()
        if (PARSE_ERROR != "") return
        if (TTYPE == "comma") { next_token(); continue }
        if (TTYPE == "obj_close") { next_token(); FOUND = 0; return }
        PARSE_ERROR = "expected ',' or '}'"; return
    }
}

{
    gsub(/\r$/, "")
    S = S $0 "\n"
}

END {
    L = length(S)
    P = 1
    PARSE_ERROR = ""
    FOUND = 0
    next_token()
    if (mode == "getpath") {
        nsegs = split(key, segs, ".")
        if (nsegs < 1) { exit 1 }
        get_at_path(1)
        if (PARSE_ERROR == "" && TTYPE != "eof") { PARSE_ERROR = "trailing data after top-level JSON value" }
        if (PARSE_ERROR != "") {
            print "devloop-awk-config: " PARSE_ERROR > "/dev/stderr"
            exit 2
        }
        if (!FOUND) { exit 1 }
        if (RTYPE == "null") { exit 1 }
        if (RTYPE == "array") {
            line = "["
            for (i = 1; i <= NARR; i++) {
                if (i > 1) line = line ","
                line = line "\"" json_escape(ARR[i]) "\""
            }
            line = line "]"
            print line
            exit 0
        }
        print RVAL
        exit 0
    } else if (mode == "isnull") {
        nsegs = split(key, segs, ".")
        if (nsegs < 1) { exit 1 }
        get_at_path(1)
        if (PARSE_ERROR == "" && TTYPE != "eof") { PARSE_ERROR = "trailing data after top-level JSON value" }
        if (PARSE_ERROR != "") {
            print "devloop-awk-config: " PARSE_ERROR > "/dev/stderr"
            exit 2
        }
        if (FOUND && RTYPE == "null") { print "null"; exit 0 }
        exit 1
    } else if (mode == "pluginroot") {
        find_plugin_root()
        if (PARSE_ERROR != "") {
            print "devloop-awk-config: " PARSE_ERROR > "/dev/stderr"
            exit 2
        }
        if (!FOUND || RVAL == "") { exit 1 }
        print RVAL
        exit 0
    } else {
        print "devloop-awk-config: unknown mode '" mode "'" > "/dev/stderr"
        exit 2
    }
}
