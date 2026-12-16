# shellcheck shell=bash
# lib/plugin-version.sh -- installed plugin version + minimum-version checks. SOURCED, not executed: do not
# add `set -e`/`set -u` here -- it would leak into the caller's shell. bash-3.2 safe: no declare -A, no
# mapfile, no ${var^^}, no process substitution. Needs lib/config.sh (sourced below when its functions are
# not already defined). maxine-agents only (not vendored).
# A card (front-matter `minPlugin:` / Issues label `min:<spec>`) or a repo (`minPluginVersion` in
# .claude/maxine-agents.json) can name the minimum plugin version it needs. A running session does not pick up an
# update by itself: `claude plugin update <plugin>@<marketplace>` fetches it and `/reload-plugins` loads it.
# A spec is `<plugin>>=<version>` (e.g. `maxine-agents>=0.6.0`); a bare version means maxine-agents; a list is comma- or
# space-separated, optionally in [ ]. Versions compare as semver (an optional leading v and -prerelease, +build
# ignored). A version that does not parse is UNKNOWN and never meets a minimum: the check fails closed.
# Public API (contracts above each definition): devloop_installed_version, devloop_cached_version,
# devloop_plugin_marketplace, devloop_version_ge, devloop_min_*, devloop_repo_min_specs, devloop_env_min_specs.

if ! command -v _devloop_getpath >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
fi

_DL_PV_DEFAULT_PLUGIN="maxine-agents"

# _devloop_pv_name_ok <name> -- rc 0 iff <name> is a plain plugin/marketplace name
# ([A-Za-z0-9._-]+): every name reaches a sed/grep pattern or a printed command.
_devloop_pv_name_ok() {
    case "${1:-}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    return 0
}

# _devloop_pv_own_root -- this lib's own plugin root (the copy that runs).
_devloop_pv_own_root() {
    (cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)
}

# _devloop_pv_manifest_field <plugin-root> <field> -- a top-level string field
# of <plugin-root>/.claude-plugin/plugin.json; rc 1 when absent.
_devloop_pv_manifest_field() {
    local f="$1/.claude-plugin/plugin.json" v
    [ -f "$f" ] || return 1
    v=$(_devloop_getpath "$(cat "$f" 2>/dev/null)" "$2" 2>/dev/null)
    [ -n "$v" ] || return 1
    printf '%s\n' "$v"
}

# _devloop_pv_root_version <plugin-root> <plugin> -- the version in that
# root's plugin.json when its name is <plugin>.
_devloop_pv_root_version() {
    local root="$1" name
    [ -n "$root" ] || return 1
    name=$(_devloop_pv_manifest_field "$root" name) || return 1
    [ "$name" = "$2" ] || return 1
    _devloop_pv_manifest_field "$root" version
}

# _devloop_pv_installed_file -- the install-record file: MAXINE_AGENTS_INSTALLED_PLUGINS_FILE, else installed_plugins.json under
# Claude Code's configuration directory (CLAUDE_CONFIG_DIR when set, else ~/.claude).
_devloop_pv_installed_file() {
    printf '%s\n' "${MAXINE_AGENTS_INSTALLED_PLUGINS_FILE:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json}"
}

# _devloop_pv_absent <path> -- rc 0 iff <path> is provably absent: it does not exist and the nearest existing folder
# above it can be searched. A path under a folder that cannot be searched may exist, so it is not absent.
_devloop_pv_absent() {
    local d="$1"
    [ ! -e "$d" ] || return 1
    while :; do
        case "$d" in */*) d=${d%/*}; [ -n "$d" ] || d=/ ;; *) d=. ;; esac
        if [ -e "$d" ] || [ "$d" = / ] || [ "$d" = . ]; then break; fi
    done
    [ -x "$d" ]
}

# devloop_cached_version <plugin> -- the version in the installed cache: installed_plugins.json's installPath for <plugin>@*
# (the file _devloop_pv_installed_file names), read from <installPath>/.claude-plugin/plugin.json, else the record's
# own "version" field. rc 1 when none.
devloop_cached_version() {
    local plugin="${1:-}" root file v
    _devloop_pv_name_ok "$plugin" || return 1
    if root=$(MAXINE_AGENTS_INSTALLED_PLUGINS_FILE="$(_devloop_pv_installed_file)" devloop_plugin_root "$plugin" 2>/dev/null) \
        && [ -n "$root" ]; then
        if v=$(_devloop_pv_manifest_field "$root" version); then
            printf '%s\n' "$v"; return 0
        fi
    fi
    # the install record's own "version" (the first record of the first <plugin>@* key)
    file=$(_devloop_pv_installed_file)
    [ -f "$file" ] || return 1
    v=$(tr -d '\n' < "$file" 2>/dev/null \
        | grep -o "\"${plugin}@[^\"]*\"[[:space:]]*:[[:space:]]*\[\{0,1\}[[:space:]]*{[^}]*}" | head -n 1 \
        | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$v" ] || return 1
    printf '%s\n' "$v"
}

# devloop_installed_version <plugin> -- the version of the copy that RUNS: ${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json when
# its name is <plugin>, else the plugin.json beside this lib when its name is <plugin> (a script run from a plain shell, where
# CLAUDE_PLUGIN_ROOT is unset), else devloop_cached_version. rc 1, no output, when none answers.
devloop_installed_version() {
    local plugin="${1:-}" v
    [ -n "$plugin" ] || return 1
    if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && v=$(_devloop_pv_root_version "$CLAUDE_PLUGIN_ROOT" "$plugin"); then
        printf '%s\n' "$v"; return 0
    fi
    if v=$(_devloop_pv_root_version "$(_devloop_pv_own_root)" "$plugin"); then
        printf '%s\n' "$v"; return 0
    fi
    devloop_cached_version "$plugin"
}

# _DL_PV_NO_RECORD_ADVICE -- how a running copy with no install record is updated: one added from the plugin
# directory loads as <name>@synced with no install record, and a --plugin-dir copy has none either.
_DL_PV_NO_RECORD_ADVICE='this copy was not installed from a marketplace: one added from the directory updates by account sync when Claude Code starts; a `--plugin-dir` copy is updated where it lives'

# devloop_plugin_marketplace <plugin> -- how <plugin> was installed: the marketplace of its install record (the
# installed_plugins.json key's @suffix), rc 0. With no record in a file that is provably absent or readable: rc 3 and
# no output when a copy of <plugin> runs (devloop_installed_version answers). Otherwise, an unreadable file or folder
# included, the pluginVersion.marketplace knob.
devloop_plugin_marketplace() {
    local plugin="${1:-$_DL_PV_DEFAULT_PLUGIN}" file m="" key=""
    _devloop_pv_name_ok "$plugin" || return 1
    file=$(_devloop_pv_installed_file)
    if [ -f "$file" ]; then
        key=$(grep -o "\"${plugin}@[^\"]*\"" "$file" 2>/dev/null | head -n 1)
        m=$(printf '%s' "$key" | sed 's/^"[^@]*@//; s/"$//')
        if _devloop_pv_name_ok "$m"; then printf '%s\n' "$m"; return 0; fi
    fi
    if [ -z "$key" ] && { _devloop_pv_absent "$file" || { [ -f "$file" ] && [ -r "$file" ]; }; } \
        && devloop_installed_version "$plugin" >/dev/null 2>&1; then
        return 3
    fi
    # a marketplace that is not a plain name is refused (it is printed as a command to run)
    m=$(devloop_config pluginVersion.marketplace 2>/dev/null) || m=""
    _devloop_pv_name_ok "$m" || return 1
    printf '%s\n' "$m"
}

# _devloop_semver_split <version> -- sets _DL_SV_MAJ _DL_SV_MIN _DL_SV_PAT
# _DL_SV_PRE; rc 1 when <version> does not parse.
_devloop_semver_split() {
    local v="${1:-}" core pre="" a b c rest
    v="${v#[vV]}"
    v="${v%%+*}"
    case "$v" in *-*) pre="${v#*-}"; core="${v%%-*}" ;; *) core="$v" ;; esac
    [ -n "$core" ] || return 1
    case "$core" in *[!0-9.]*|.*|*.|*..*) return 1 ;; esac
    a="${core%%.*}"; rest=""
    [ "$a" = "$core" ] || rest="${core#*.}"
    b="${rest%%.*}"; c=""
    [ "$b" = "$rest" ] || c="${rest#*.}"
    case "$c" in *.*) return 1 ;; esac
    [ -n "$b" ] || b=0
    [ -n "$c" ] || c=0
    case "$pre" in *[!0-9A-Za-z.-]*|.*|*.|*..*) return 1 ;; esac
    case "$v" in *-) return 1 ;; esac   # a dangling "-": no prerelease after it
    # strip leading zeros so bash arithmetic never reads octal; cap the width
    [ "${#a}" -le 9 ] && [ "${#b}" -le 9 ] && [ "${#c}" -le 9 ] || return 1
    _DL_SV_MAJ=$((10#$a)); _DL_SV_MIN=$((10#$b)); _DL_SV_PAT=$((10#$c)); _DL_SV_PRE="$pre"
    return 0
}

# _devloop_pre_cmp <a> <b> -- semver prerelease precedence of two NON-EMPTY
# prerelease strings: prints -1, 0 or 1.
_devloop_pre_cmp() {
    local a="$1" b="$2" x y xn yn
    while :; do
        [ -z "$a" ] && [ -z "$b" ] && { echo 0; return; }
        [ -z "$a" ] && { echo -1; return; }
        [ -z "$b" ] && { echo 1; return; }
        x="${a%%.*}"; y="${b%%.*}"
        if [ "$x" = "$a" ]; then a=""; else a="${a#*.}"; fi
        if [ "$y" = "$b" ]; then b=""; else b="${b#*.}"; fi
        case "$x" in *[!0-9]*) xn=0 ;; *) xn=1 ;; esac
        case "$y" in *[!0-9]*) yn=0 ;; *) yn=1 ;; esac
        if [ "$xn" -eq 1 ] && [ "$yn" -eq 1 ]; then
            # numeric: strip leading zeros, then the longer number is the larger, then text order
            while [ "${#x}" -gt 1 ] && [ "${x#0}" != "$x" ]; do x="${x#0}"; done
            while [ "${#y}" -gt 1 ] && [ "${y#0}" != "$y" ]; do y="${y#0}"; done
            [ "${#x}" -lt "${#y}" ] && { echo -1; return; }
            [ "${#x}" -gt "${#y}" ] && { echo 1; return; }
            [ "$x" \< "$y" ] && { echo -1; return; }
            [ "$x" \> "$y" ] && { echo 1; return; }
        elif [ "$xn" -eq 1 ]; then echo -1; return
        elif [ "$yn" -eq 1 ]; then echo 1; return
        else
            [ "$x" \< "$y" ] && { echo -1; return; }
            [ "$x" \> "$y" ] && { echo 1; return; }
        fi
    done
}

# devloop_version_ge <a> <b> -- rc 0 iff a >= b, rc 1 iff a < b, rc 2 when either does not parse.
devloop_version_ge() {
    local am an ap apre bm bn bp bpre c
    _devloop_semver_split "${1:-}" || return 2
    am=$_DL_SV_MAJ; an=$_DL_SV_MIN; ap=$_DL_SV_PAT; apre=$_DL_SV_PRE
    _devloop_semver_split "${2:-}" || return 2
    bm=$_DL_SV_MAJ; bn=$_DL_SV_MIN; bp=$_DL_SV_PAT; bpre=$_DL_SV_PRE
    [ "$am" -gt "$bm" ] && return 0; [ "$am" -lt "$bm" ] && return 1
    [ "$an" -gt "$bn" ] && return 0; [ "$an" -lt "$bn" ] && return 1
    [ "$ap" -gt "$bp" ] && return 0; [ "$ap" -lt "$bp" ] && return 1
    # same core: a release outranks any prerelease of it
    [ -z "$apre" ] && return 0
    [ -z "$bpre" ] && return 1
    c=$(_devloop_pre_cmp "$apre" "$bpre")
    [ "$c" -ge 0 ]
}

# devloop_min_specs <raw> -- one spec per line from a raw field value (`[a>=1, b>=2]`, `a>=1 b>=2`).
devloop_min_specs() {
    local raw="${1:-}"
    raw="${raw#[}"; raw="${raw%]}"
    printf '%s\n' "$raw" | tr ', ' '\n\n' | sed "s/^[\"']//; s/[\"']\$//" | grep -v '^[[:space:]]*$' \
        | sed "/>=/!s/^/${_DL_PV_DEFAULT_PLUGIN}>=/" || true
}

# devloop_min_parse <spec> -- sets DL_MIN_PLUGIN / DL_MIN_VERSION; rc 1 when
# the spec is not `<plugin>>=<version>` (or a bare version) with a parseable version.
devloop_min_parse() {
    local s="${1:-}"
    case "$s" in
        *'>='*) DL_MIN_PLUGIN="${s%%>=*}"; DL_MIN_VERSION="${s#*>=}" ;;
        *) DL_MIN_PLUGIN="$_DL_PV_DEFAULT_PLUGIN"; DL_MIN_VERSION="$s" ;;
    esac
    case "$DL_MIN_PLUGIN" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    _devloop_semver_split "$DL_MIN_VERSION" || return 1
    return 0
}

# devloop_min_check <spec> -- rc 0 met, rc 1 unmet (installed older, unknown, or not installed), rc 2 the spec itself does not
# parse (callers treat it as unmet). Sets DL_MIN_PLUGIN, DL_MIN_VERSION, DL_MIN_INSTALLED.
devloop_min_check() {
    local inst
    DL_MIN_PLUGIN=""; DL_MIN_VERSION=""; DL_MIN_INSTALLED=""
    devloop_min_parse "${1:-}" || return 2
    if ! inst=$(devloop_installed_version "$DL_MIN_PLUGIN") || [ -z "$inst" ]; then
        DL_MIN_INSTALLED="not installed"
        return 1
    fi
    DL_MIN_INSTALLED="$inst"
    devloop_version_ge "$inst" "$DL_MIN_VERSION"
    case $? in
        0) return 0 ;;
        1) return 1 ;;
        *) DL_MIN_INSTALLED="$inst, unknown version"; return 1 ;;
    esac
}

# devloop_min_line <subject> <spec> -- the one update-and-reload line: `<subject> needs maxine-agents>=0.6.0 (installed 0.5.0): run
# `claude plugin update maxine-agents@<marketplace>` then `/reload-plugins`; a running copy with no install record gets
# _DL_PV_NO_RECORD_ADVICE after the colon instead.
devloop_min_line() {
    local subject="${1:-}" spec="${2:-}" rc mkt
    devloop_min_check "$spec"; rc=$?
    if [ "$rc" -eq 2 ]; then
        printf '%s has an unreadable minimum plugin version %s: write it as <plugin>>=<version>, e.g. maxine-agents>=0.6.0\n' "$subject" "$spec"
        return 0
    fi
    mkt=$(devloop_plugin_marketplace "$DL_MIN_PLUGIN" 2>/dev/null); rc=$?
    if [ "$rc" -eq 3 ]; then
        printf '%s needs %s>=%s (installed %s): %s\n' "$subject" "$DL_MIN_PLUGIN" "$DL_MIN_VERSION" "$DL_MIN_INSTALLED" \
            "$_DL_PV_NO_RECORD_ADVICE"
        return 0
    fi
    [ "$rc" -eq 0 ] || mkt="<marketplace>"
    printf '%s needs %s>=%s (installed %s): run `claude plugin update %s@%s` then `/reload-plugins`\n' \
        "$subject" "$DL_MIN_PLUGIN" "$DL_MIN_VERSION" "$DL_MIN_INSTALLED" "$DL_MIN_PLUGIN" "$mkt"
}

# devloop_min_unmet_lines <subject> <specs, one per line> -- devloop_min_line for every unmet spec; rc 0 iff at least one is unmet.
devloop_min_unmet_lines() {
    local subject="$1" specs="$2" s any=1
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        devloop_min_check "$s" && continue
        devloop_min_line "$subject" "$s"
        any=0
    done <<EOF
$specs
EOF
    return "$any"
}

# _DL_PV_UNREADABLE -- the sentinel version of a minimum that is set but cannot be
# read (it never parses, so devloop_min_check answers rc 2 and every surface
# reports it as unreadable and blocks: a malformed minimum fails closed).
_DL_PV_UNREADABLE="<unreadable>"

# _devloop_pv_specs_or_sentinel <raw> -- devloop_min_specs, or the sentinel when a
# non-empty value yields no specs.
_devloop_pv_specs_or_sentinel() {
    local out
    out=$(devloop_min_specs "$1")
    if [ -z "$out" ]; then
        printf 'minPluginVersion>=%s\n' "$_DL_PV_UNREADABLE"
    else
        printf '%s\n' "$out"
    fi
}

# _devloop_pv_toplevel <mode> [<key>] -- a depth-aware scan of the JSON text on stdin
# that reads only the members of its TOP-LEVEL object (a key nested anywhere below is
# never seen). It always runs to the end of the text. Every top-level key is compared
# DECODED (the simple escapes and \uXXXX), so an escaped spelling of <key> is still
# <key>. mode=value: the raw text of top-level member <key>'s value (nothing when
# absent, or when the text is empty or whitespace), or the single byte \001 (BAD) when
# the answer cannot be trusted: <key> occurs more than once at the top level, <key> is
# spelled with an escape, a top-level key's escape cannot be decoded, <key> has no value
# (`{"<key>":}`, `{"<key>"}`), the text is not an object yet holds <key>, or the text
# ends before the top-level object closes (truncated, with or without a trailing comma).
# An escaped key that decodes to anything else is ignored like any other key.
# mode=pairs: one "<key><TAB><first character of its value>" line per member (raw key:
# one holding a backslash is never a plain name, so the caller reports it unreadable).
# Strings and escapes are skipped as tokens, so a brace or quote inside one never counts.
_devloop_pv_toplevel() {
    LC_ALL=C awk -v mode="$1" -v want="${2:-}" '
        function emit(k, v) {
            sub(/[ \t\r\n]+$/, "", v)
            if (mode == "value") { if (k == want) { cnt++; if (cnt == 1) val = v } }
            else print k "\t" substr(v, 1, 1)
        }
        # dec(raw) -- the decoded key, or "\001" when an escape does not decode. A \u
        # above 0x7f decodes to a byte no plain key holds (it cannot spell an ASCII name).
        function dec(r,   o, j, m, e, h, x, d) {
            o = ""; m = length(r)
            for (j = 1; j <= m; j++) {
                e = substr(r, j, 1)
                if (e != "\\") { o = o e; continue }
                j++; if (j > m) return "\001"
                e = substr(r, j, 1)
                if (e == "\"" || e == "\\" || e == "/") o = o e
                else if (e == "b") o = o "\b"
                else if (e == "f") o = o "\f"
                else if (e == "n") o = o "\n"
                else if (e == "r") o = o "\r"
                else if (e == "t") o = o "\t"
                else if (e == "u") {
                    if (j + 4 > m) return "\001"
                    x = 0
                    for (h = 1; h <= 4; h++) {
                        d = index("0123456789abcdef", tolower(substr(r, j + h, 1)))
                        if (d == 0) return "\001"
                        x = x * 16 + d - 1
                    }
                    j += 4
                    if (x >= 32 && x < 127) o = o sprintf("%c", x); else o = o "\377"
                }
                else return "\001"
            }
            return o
        }
        { buf = buf $0 "\n" }
        END {
            t = buf; gsub(/[ \t\r\n]/, "", t)
            if (t == "") exit                       # an empty or whitespace config: no minimum
            if (substr(t, 1, 1) != "{") {           # not an object: BAD only when it holds the key
                if (mode == "value" && index(buf, want) > 0) printf "\001"
                exit
            }
            n = length(buf); depth = 0; instr = 0; esc = 0; state = "key"; key = ""; closed = 0; opened = 0; bad = 0
            for (i = 1; i <= n && !closed; i++) {
                c = substr(buf, i, 1)
                if (instr) {
                    if (esc) { esc = 0; continue }
                    if (c == "\\") { esc = 1; continue }
                    if (c == "\"") {
                        instr = 0
                        if (depth == 1 && state == "key") {
                            key = substr(buf, ts + 1, i - ts - 1); state = "colon"
                            if (mode == "value" && index(key, "\\") > 0) {
                                dk = dec(key)
                                if (dk == "\001" || dk == want) bad = 1
                                if (dk != want) key = "\001escaped"
                            }
                        }
                    }
                    continue
                }
                if (c == "\"") { instr = 1; ts = i; if (depth == 1 && state == "val0") { vs = i; state = "val" }; continue }
                if (c == "{" || c == "[") { if (depth == 1 && state == "val0") { vs = i; state = "val" }; depth++; opened = 1; continue }
                if (c == "}" || c == "]") {
                    if (depth == 1 && (state == "colon" || state == "val0") && key == want) bad = 1   # a member with no value
                    depth--
                    if (depth == 0) { if (state == "val") emit(key, substr(buf, vs, i - vs)); closed = 1 }
                    continue
                }
                if (depth == 1) {
                    if (c == ":" && state == "colon") { state = "val0"; continue }
                    if (c == "," && (state == "colon" || state == "val0") && key == want) bad = 1
                    if (c == "," && state == "val") { emit(key, substr(buf, vs, i - vs)); state = "key"; continue }
                    if (state == "val0" && c !~ /[ \t\r\n]/) { vs = i; state = "val" }
                }
            }
            if (mode == "value") {
                if (!opened || !closed || bad || cnt > 1) printf "\001"
                else if (cnt == 1) printf "%s", val
            }
        }'
}

# devloop_repo_min_specs [<json-text>] -- the repo's minPluginVersion as specs, one per line. Reads <json-text> when given
# (guard-risk-tier.sh passes the default branch's committed config), else env MAXINE_AGENTS_MINPLUGINVERSION, else the main checkout's
# .claude/maxine-agents.json. The knob is a string (`"0.6.0"`, or `"maxine-agents>=0.6.0, swift-gates>=0.3.0"`) or a flat map of plugin name
# to version. Only the TOP-LEVEL key counts. Absent, null, "" and {} mean none; a value set but malformed, a duplicate or escaped
# key, or a truncated object yields the sentinel `<key>>=<unreadable>`, which never parses: reported unreadable, never met.
devloop_repo_min_specs() {
    local json v top pairs k fc out=""
    if [ "$#" -ge 1 ]; then
        json="$1"
    else
        if [ -n "${MAXINE_AGENTS_MINPLUGINVERSION:-}" ]; then
            _devloop_pv_specs_or_sentinel "$MAXINE_AGENTS_MINPLUGINVERSION"
            return 0
        fi
        _devloop_slurp_repo_config || return 0
        json="$_MAXINE_AGENTS_CFG_JSON"
    fi
    [ -n "$json" ] || return 0
    # the form, from the TOP-LEVEL member only; every value is then read through _devloop_getpath
    top=$(printf '%s' "$json" | _devloop_pv_toplevel value minPluginVersion)
    case "$top" in
        "$(printf '\001')")
            # duplicate top-level key, an escaped key, or a truncated object: fail closed
            printf 'minPluginVersion>=%s\n' "$_DL_PV_UNREADABLE"
            return 0 ;;
        ''|null|'""')
            # absent, null, "": no minimum -- unless the shared reader sees a value the scan did not
            v=$(_devloop_getpath "$json" minPluginVersion 2>/dev/null) || v=""
            [ -z "$v" ] || printf 'minPluginVersion>=%s\n' "$_DL_PV_UNREADABLE"
            return 0 ;;
        '{'*)
            # the map form: a flat object of "<plugin>": "<version>" pairs; {} (any whitespace) is none
            pairs=$(printf '%s' "$top" | _devloop_pv_toplevel pairs)
            if [ -z "$pairs" ]; then
                [ -z "$(printf '%s' "${top#\{}" | tr -d '}[:space:]')" ] && return 0
                printf 'minPluginVersion>=%s\n' "$_DL_PV_UNREADABLE"
                return 0
            fi
            while IFS="$(printf '\t')" read -r k fc; do
                v=""
                if [ "$fc" = '"' ] && _devloop_pv_name_ok "$k"; then
                    case "$k" in *.*) ;; *) v=$(_devloop_getpath "$json" "minPluginVersion.$k" 2>/dev/null) || v="" ;; esac
                fi
                _devloop_pv_name_ok "$k" || k="minPluginVersion"
                out="${out}${k}>=${v:-$_DL_PV_UNREADABLE}
"
            done <<EOF
$pairs
EOF
            printf '%s' "$out"
            return 0 ;;
        '['*)
            # an array (the card list form) is not a repo form: unreadable, never ignored
            printf 'minPluginVersion>=%s\n' "$_DL_PV_UNREADABLE"
            return 0 ;;
    esac
    v=$(_devloop_getpath "$json" minPluginVersion 2>/dev/null) || v=""
    [ -n "$v" ] || { printf 'minPluginVersion>=%s\n' "$_DL_PV_UNREADABLE"; return 0; }
    _devloop_pv_specs_or_sentinel "$v"
    return 0
}

# devloop_env_min_specs -- the env override MAXINE_AGENTS_MINPLUGINVERSION as specs, through the
# same sentinel rule (a non-empty value with no spec is unreadable); nothing when unset.
devloop_env_min_specs() {
    [ -n "${MAXINE_AGENTS_MINPLUGINVERSION:-}" ] || return 0
    _devloop_pv_specs_or_sentinel "$MAXINE_AGENTS_MINPLUGINVERSION"
}

# devloop_repo_min_unmet [<json-text>] -- devloop_min_unmet_lines for the repo's minimum (subject: `this repo (minPluginVersion)`);
# rc 0 iff unmet.
devloop_repo_min_unmet() {
    local specs
    specs=$(devloop_repo_min_specs "$@")
    [ -n "$specs" ] || return 1
    devloop_min_unmet_lines "this repo (minPluginVersion)" "$specs"
}
