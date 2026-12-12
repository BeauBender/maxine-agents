# shellcheck shell=bash
# tests/lib/ratchet.sh -- ratchet helpers (LOOP104, #170): metrics that can only improve.
#
# SOURCED, not executed: no `set -e`/`set -u` here (it would leak into the caller's shell; same
# convention as tests/lib/hermetic-git.sh). bash-3.2-safe: no associative arrays, no mapfile, no
# process substitution, no ${var^^}.
#
# The ceilings live in tests/ratchets.txt: one `name = <non-negative integer>` per line, `#` comments
# and blank lines ignored. EVERY RATCHET IS LOWER-IS-BETTER: the value is a ceiling, a measured value
# above it is a regression, below it an improvement to lock in by lowering the line.
#
# Public API (all print to stdout; return codes are the contract):
#   ratchet_ceiling <file> <name>            prints the ceiling; rc 1 when the file is missing or has
#                                            no single well-formed `<name> = <int>` line (fail closed)
#   ratchet_compare <name> <value> <ceiling> [file]
#                                            rc 1 on value > ceiling, printing
#                                              `ratchet <name>: <value> > ceiling <ceiling>`
#                                            rc 0 otherwise; below the ceiling it also prints the hint
#                                              `ratchet <name>: <value> < ceiling <ceiling> -- lower it: set '<name> = <value>' in <file>`
#                                            rc 2 on a non-integer value or ceiling
#   ratchet_check <file> <name> <value>      ceiling lookup + compare in one call; a missing or garbled
#                                            ceiling prints `ratchet <name>: no usable ceiling in <file>`
#                                            and returns 1
#   ratchet_lower <file> <name> <value>      (name `[A-Za-z][A-Za-z0-9_-]*`, matched literally; the rewrite is
#                                            linted before it replaces the file) rewrite the `<name>` line to <value> only when <value> is
#                                            below the current ceiling (never raises); rc 0 written,
#                                            rc 1 nothing to lower, unreadable, or <file> is a symlink
#                                            (never written through); the scratch copy is a mktemp
#                                            file under TMPDIR, removed before return
#   ratchet_lint <file>                      prints `<file>:<n>: <line>` for every line that is neither blank,
#                                            a `#` comment nor exactly `name = <integer>`; rc 1 when any
#   ratchet_prompt_files <root>              the shipped prompt files: every *.md under
#                                            <root>/plugins/*/{commands,agents,skills}, sorted
#   ratchet_max_prompt_lines <root>          line count of the longest of those files, TRACKED files only when
#                                            <root> is a git work tree (an untracked scratch file never moves
#                                            the metric); falls back to the file walk outside git (0 when none)
#   ratchet_shellcheck_findings <root>       `shellcheck -f gcc` findings over the tracked *.sh files;
#                                            rc 3 (nothing printed) when shellcheck is not installed --
#                                            nothing is ever installed

# _ratchet_is_int <s> -- rc 0 for a non-empty run of digits.
_ratchet_is_int() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# _ratchet_name_ok <name> -- rc 0 for a plain metric name (`[A-Za-z][A-Za-z0-9_-]*`): a name is matched
# literally everywhere, and one carrying regex metacharacters is refused outright.
_ratchet_name_ok() {
    case "${1:-}" in
        ''|[!A-Za-z]*|*[!A-Za-z0-9_-]*) return 1 ;;
        *) return 0 ;;
    esac
}

ratchet_ceiling() {
    [ -f "${1:-}" ] || return 1
    _rc_name="${2:-}"
    _ratchet_name_ok "$_rc_name" || return 1
    _rc_v=$(sed -n "s/^${_rc_name}[[:space:]]*=[[:space:]]*\\([0-9][0-9]*\\)[[:space:]]*\$/\\1/p" "$1")
    [ -n "$_rc_v" ] || return 1
    [ "$(printf '%s\n' "$_rc_v" | grep -c .)" -eq 1 ] || return 1
    printf '%s\n' "$_rc_v"
}

ratchet_compare() {
    _rcmp_name="${1:-}"; _rcmp_val="${2:-}"; _rcmp_ceil="${3:-}"; _rcmp_file="${4:-tests/ratchets.txt}"
    if ! _ratchet_is_int "$_rcmp_val" || ! _ratchet_is_int "$_rcmp_ceil"; then
        echo "ratchet $_rcmp_name: not an integer (value '$_rcmp_val', ceiling '$_rcmp_ceil')"
        return 2
    fi
    if [ "$_rcmp_val" -gt "$_rcmp_ceil" ]; then
        echo "ratchet $_rcmp_name: $_rcmp_val > ceiling $_rcmp_ceil"
        return 1
    fi
    if [ "$_rcmp_val" -lt "$_rcmp_ceil" ]; then
        echo "ratchet $_rcmp_name: $_rcmp_val < ceiling $_rcmp_ceil -- lower it: set '$_rcmp_name = $_rcmp_val' in $_rcmp_file"
    else
        echo "ratchet $_rcmp_name: $_rcmp_val at ceiling $_rcmp_ceil"
    fi
    return 0
}

ratchet_check() {
    _rck_file="${1:-}"; _rck_name="${2:-}"; _rck_val="${3:-}"
    _rck_ceil=$(ratchet_ceiling "$_rck_file" "$_rck_name") || {
        echo "ratchet $_rck_name: no usable ceiling in $_rck_file (missing file, or not exactly one '$_rck_name = <integer>' line)"
        return 1
    }
    ratchet_compare "$_rck_name" "$_rck_val" "$_rck_ceil" "$_rck_file"
    [ $? -eq 0 ]
}

ratchet_lower() {
    _rl_file="${1:-}"; _rl_name="${2:-}"; _rl_val="${3:-}"
    _ratchet_is_int "$_rl_val" || return 1
    _ratchet_name_ok "$_rl_name" || return 1
    # a symlinked ceiling file would be written through to its target: refuse
    [ -L "$_rl_file" ] && return 1
    _rl_cur=$(ratchet_ceiling "$_rl_file" "$_rl_name") || return 1
    [ "$_rl_val" -lt "$_rl_cur" ] || return 1
    local _rl_tmp
    _rl_tmp=$(mktemp "${TMPDIR:-/tmp}/ratchet-lower.XXXXXX") || return 1
    # the name is compared literally (field 1), never as a pattern
    awk -v n="$_rl_name" -v v="$_rl_val" '
        { if (NF == 3 && $1 == n && $2 == "=" && $3 ~ /^[0-9]+$/) print n " = " v; else print }
    ' "$_rl_file" > "$_rl_tmp" || { rm -f "${_rl_tmp:?}"; return 1; }
    # the rewrite must leave a well-formed file, else the original stays untouched
    ratchet_lint "$_rl_tmp" >/dev/null || { rm -f "${_rl_tmp:?}"; return 1; }
    cat "$_rl_tmp" > "$_rl_file" || { rm -f "${_rl_tmp:?}"; return 1; }
    rm -f "${_rl_tmp:?}"
    return 0
}

ratchet_prompt_files() {
    _rpf_root="${1:-.}"
    for _rpf_dir in "$_rpf_root"/plugins/*/commands "$_rpf_root"/plugins/*/agents "$_rpf_root"/plugins/*/skills; do
        [ -d "$_rpf_dir" ] || continue
        find "$_rpf_dir" -type f -name '*.md' 2>/dev/null
    done | LC_ALL=C sort
}

ratchet_max_prompt_lines() {
    _rml_root="${1:-.}"
    _rml_files=$(cd "$_rml_root" 2>/dev/null && git ls-files -z -- 'plugins/*/commands/*.md' 'plugins/*/agents/*.md' 'plugins/*/skills/*.md' 2>/dev/null | tr '\0' '\n')
    if [ -n "$_rml_files" ]; then
        # NUL-separated through xargs so a path with a space stays one path; wc prints a per-file count
        # (and a `total` line for several files, which we skip), awk takes the maximum.
        (cd "$_rml_root" && printf '%s\n' "$_rml_files" | tr '\n' '\0' | xargs -0 wc -l 2>/dev/null) \
            | awk '$2 != "total" { if ($1 + 0 > m) m = $1 + 0 } END { print m + 0 }'
        return 0
    fi
    _rml_files=$(ratchet_prompt_files "$_rml_root")
    if [ -z "$_rml_files" ]; then echo 0; return 0; fi
    printf '%s\n' "$_rml_files" | tr '\n' '\0' | xargs -0 wc -l 2>/dev/null \
        | awk '$2 != "total" { if ($1 + 0 > m) m = $1 + 0 } END { print m + 0 }'
}

ratchet_lint() {
    [ -f "${1:-}" ] || return 1
    _rli_bad=$(awk -v f="$1" '
        /^[ \t]*$/ { next }
        /^#/ { next }
        /^[A-Za-z][A-Za-z0-9_-]* = [0-9]+$/ { next }
        { printf "%s:%d: %s\n", f, NR, $0 }' "$1")
    [ -z "$_rli_bad" ] && return 0
    printf '%s\n' "$_rli_bad"
    return 1
}

ratchet_shellcheck_findings() {
    command -v shellcheck >/dev/null 2>&1 || return 3
    _rsf_root="${1:-.}"
    _rsf_list=$(git -C "$_rsf_root" ls-files '*.sh' 2>/dev/null)
    if [ -z "$_rsf_list" ]; then
        _rsf_list=$(cd "$_rsf_root" && find . -type f -name '*.sh' -not -path './.git/*' 2>/dev/null | LC_ALL=C sort)
    fi
    if [ -z "$_rsf_list" ]; then echo 0; return 0; fi
    # ShellCheck exits non-zero when it finds something: only its output matters.
    (cd "$_rsf_root" && printf '%s\n' "$_rsf_list" | tr '\n' '\0' | xargs -0 shellcheck -f gcc 2>/dev/null) \
        | grep -cE ': (error|warning|note): '
    return 0
}
