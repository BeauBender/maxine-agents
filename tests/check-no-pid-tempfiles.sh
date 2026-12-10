#!/bin/bash
# tests/check-no-pid-tempfiles.sh -- no script writes to a pid-named path under ${TMPDIR:-/tmp} or
# a hardcoded /tmp (LOOP219, #375; the same bug class as LOOP185, LOOP215, LOOP217).
#
# A name built from the shell's pid (the double-dollar variable) is predictable. In a shared /tmp a
# planted symlink at that name is written through, and a file another user pre-created is reused.
# Temp files come from `mktemp` / `mktemp -d` (honouring ${TMPDIR:-/tmp}), which are created
# atomically, 0600/0700 and unguessable, and fail closed when they cannot be made.
#
# What is flagged, per non-comment line of every *.sh under scripts/, plugins/ and tests/, plus the
# extension-less executables under plugins/*/lib/gh-shim and plugins/*/hooks (whole-line comments are skipped).
# The rule is word-based: a single shell word (a run of non-blanks, after splitting the line at `;`, `|`,
# `||`, `&&`, `(`, `)` and backticks) that contains a pid token (the shell pid variable, its braced form,
# or the BASHPID variable) AND `TMPDIR` or `/tmp`. That covers every write form at once -- an assignment
# (`err="${TMPDIR:-/tmp}/x.<pid>"`), a redirection (`>`, `>>`, `2>`, `&>`, `: >`, `cat >`), `tee`, a
# `|| echo <word>` fallback, and the write-target verbs cp, mv, ln, install, mkdir, touch, `sort -o`, dd.
# The INDIRECT form is flagged too: within one file, a variable assigned a value that contains TMPDIR or
# /tmp (`d="${TMPDIR:-/tmp}"`; a `d=$(mktemp ...)` is not such a value) and later a word `$d/...<pid>...`
# or `${d}/...<pid>...` (a two-pass awk over the file).
# Exemptions (kept deliberately small): the word is only READ or REMOVED -- the line's command is `rm`,
# `cat`, `test`, `[` or `[[`, or the word follows `<` -- and no write redirection targets the word. Such a
# line never creates the name. A pid-named name next to a data file (`"$f.tmp.<pid>"`) is out of scope: it
# is not under TMPDIR or /tmp, and a pid-file write that is not under TMPDIR or /tmp is not flagged.
#
# Usage: tests/check-no-pid-tempfiles.sh [root]   -- root defaults to the repo this script lives in
# (a scratch checkout/`git archive` can be passed to prove the guard fails on an old tree).
#
# Self-reference-safe: the pid variable is never spelled out in this file; the self-test fixture is
# built at runtime from a placeholder, in a mktemp -d outside the scanned roots. bash-3.2-safe: no
# associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
. "$script_dir/lib/hermetic-git.sh"

if [ $# -gt 0 ]; then
    repo_root=$(cd "$1" && pwd) || exit 2
else
    repo_root=$(cd "$script_dir/.." && pwd)
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/check-no-pid-tempfiles.XXXXXX") || { echo "cannot create a scratch dir" >&2; exit 2; }
trap 'rm -rf "${work:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

# --- the scanner: an awk program written to $work (POSIX awk: no gawk extensions, runs on macOS awk) --
cat > "$work/scan.awk" <<'AWK'
function sepnorm(t) {
    gsub(/>\|/, ">", t)
    gsub(/\|\|/, " ; ", t)
    gsub(/&&/, " ; ", t)
    gsub(/[;|()`]/, " ; ", t)
    return t
}
function iscomment(t) { return (t ~ /^[ \t]*#/) }
# a word that contains a pid token AND TMPDIR or /tmp, or (indirect) $var/ or ${var}/ for a TMPDIR var
function hit(wd,    k, n, va) {
    if (wd !~ pidre) return 0
    if (wd ~ /TMPDIR/ || wd ~ /\/tmp/) return 1
    n = split(vars, va, " ")
    for (k = 1; k <= n; k++) {
        if (wd ~ ("[$]" va[k] "/") || wd ~ ("[$][{]" va[k] "[}]/")) return 1
    }
    return 0
}
function isskip(wd) { return (wd == "if" || wd == "then" || wd == "elif" || wd == "else" || wd == "while" || wd == "until" || wd == "do" || wd == "!" || wd == "{" || wd == "time") }
FNR == NR {
    if (iscomment($0)) next
    n = split(sepnorm($0), w, /[ \t]+/)
    for (i = 1; i <= n; i++) {
        if (w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*[+]?=/) {
            nm = w[i]; sub(/[+]?=.*/, "", nm)
            val = w[i]; sub(/^[^=]*=/, "", val)
            if ((val ~ /TMPDIR/ || val ~ /\/tmp/) && val !~ pidre && (" " vars " ") !~ (" " nm " ")) vars = vars " " nm
        }
    }
    next
}
{
    if (iscomment($0)) next
    n = split(sepnorm($0), w, /[ \t]+/)
    newcmd = 1; cmd = ""; prev = ""; flagged = 0
    for (i = 1; i <= n; i++) {
        wd = w[i]
        if (wd == "") continue
        if (wd == ";") { newcmd = 1; cmd = ""; prev = ""; continue }
        if (newcmd) {
            if (isskip(wd)) { prev = wd; continue }
            cmd = wd; newcmd = 0
        }
        if (!flagged && hit(wd)) {
            redir = (prev ~ /^[0-9&]*>>?$/ || wd ~ /^[0-9&]*>/)
            exempt = 0
            if (!redir) {
                if (prev == "<" || wd ~ /^</) exempt = 1
                else if (cmd == "rm" || cmd == "/bin/rm" || cmd == "cat" || cmd == "test" || cmd == "[" || cmd == "[[") exempt = 1
            }
            if (!exempt) { print FNR ":" $0; flagged = 1 }
        }
        prev = wd
    }
}
AWK
# the pid tokens as bracket expressions, so this file never spells one
pidre='[$][$]|[$][{][$][}]|[$]BASHPID|[$][{]BASHPID[}]'

# --- allowlist: "<path relative to the root>|<fixed string the line must contain>|<reason>" ----------
# Only justified exceptions. Each one plants or models the OLD predictable name inside a private
# mktemp -d TMPDIR on purpose, to prove a library no longer uses it.
allow_list='tests/check-hermetic-git.sh|devloop-hermetic-git.|plants a file/symlink at the OLD pid-named gitconfig path inside a private scratch TMPDIR to prove tests/lib/hermetic-git.sh neither writes through nor adopts it (LOOP185)
tests/check-no-tool-path.sh|devloop-no-jq.|pre-creates the OLD pid-named shadow dir in a private scratch TMPDIR to prove lib/no-tool-path.sh does not reuse it (LOOP217)
tests/check-no-gh-path.sh|devloop-no-gh.|models the OLD pid-named shadow dir inside a private scratch TMPDIR to prove lib/no-gh-path.sh does not reuse or write through it (LOOP215, LOOP217)'

# is_allowed <relpath> <line text> -- rc 0 when an allowlist entry covers it.
is_allowed() {
    local rel="$1" text="$2" row arel aneedle
    while IFS= read -r row; do
        [ -n "$row" ] || continue
        arel=${row%%|*}
        aneedle=${row#*|}; aneedle=${aneedle%%|*}
        if [ "$arel" = "$rel" ]; then
            case "$text" in *"$aneedle"*) return 0 ;; esac
        fi
    done <<EOF
$allow_list
EOF
    return 1
}

# scan_file <file> <label> -- print "<label>:<line>: <text>" for each violation not allowlisted.
scan_file() {
    local f="$1" label="$2" hit n text
    awk -v pidre="$pidre" -f "$work/scan.awk" "$f" "$f" 2>/dev/null > "$work/hits.txt" || true
    while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        n=${hit%%:*}
        text=${hit#*:}
        is_allowed "$label" "$text" && continue
        printf '%s:%s: %s\n' "$label" "$n" "$text"
    done < "$work/hits.txt"
}

# =============================================================================
# 1. Self-test: a known-bad fixture is caught, a known-good one is not.
# =============================================================================
pid='$'; pid="$pid$pid"              # the pid variable, assembled so this file never spells it
pidb='$''{''$''}'                     # its braced form
bashpid='$BASH''PID'                  # and the BASHPID variable
fx="$work/fixture.sh"
sed -e "s/@PIDB@/$pidb/g" -e "s/@BP@/$bashpid/g" -e "s/@PID@/$pid/g" > "$fx" <<'FIXTURE'
err="${TMPDIR:-/tmp}/foo-err.@PID@"
echo x > "${TMPDIR:-/tmp}/foo.@PID@.md"
cmd 2>/tmp/foo-err.@PID@
printf x | tee -a "$TMPDIR/foo.@PID@" >/dev/null
local scratch="${TMPDIR}/foo.@PID@.json"
: > /tmp/foo-lock.@PID@
x="$(mktemp -t foo.XXXXXX 2>/dev/null || echo /tmp/foo.@PID@)"
cp "$src" "/tmp/foo.@PID@"
mkdir -p "$TMPDIR/d.@PID@"
ln -s /x "$TMPDIR/d.@PID@/l"
sort -o "${TMPDIR:-/tmp}/s.@PID@" in
d="${TMPDIR:-/tmp}"; echo x > "$d/y.@PID@"
> "${TMPDIR:-/tmp}/b.@PIDB@"
> "/tmp/c.@BP@"
err=$(mktemp "${TMPDIR:-/tmp}/foo-err.XXXXXX") || exit 1
tmp="$file.tmp.@PID@"
# err="${TMPDIR:-/tmp}/foo-err.@PID@"
    # echo x > /tmp/foo.@PID@
printf '%s\n' "@PID@" > "$lock/pid"
[ "$(head -1 "$pidfile")" != "@PID@" ] && cat "${TMPDIR:-/tmp}/foo.@PID@"
rm -f "${TMPDIR:-/tmp}/old.@PID@"
x=$TMPDIR; y=@PID@
w=$(mktemp -d "${TMPDIR:-/tmp}/w.XXXXXX"); echo x > "$w/y.@PID@"
[ -e "$TMPDIR/foo.@PID@" ] && rm -rf "/tmp/bar.@PID@"
FIXTURE
nbad=14
nall=$(wc -l < "$fx" | tr -d ' ')
scan_file "$fx" "fixture.sh" > "$work/fx-out.txt"
fx_ok=1
n=1
while [ "$n" -le "$nall" ]; do
    if [ "$n" -le "$nbad" ]; then
        grep -q "^fixture.sh:$n: " "$work/fx-out.txt" || { fx_ok=0; echo "  fixture line $n (known bad) was NOT caught" >&2; }
    elif grep -q "^fixture.sh:$n: " "$work/fx-out.txt"; then
        fx_ok=0; echo "  fixture line $n (known good) was flagged" >&2
    fi
    n=$((n + 1))
done
report "self-test: the known-bad lines (assignment, >, 2>, tee, local, : >, || echo, cp, mkdir, ln, sort -o, indirect \$d/, braced pid, BASHPID) are caught and the mktemp / rm / read / non-TMPDIR / comment / pid-compare lines are not" $((1 - fx_ok))

# an allowlist entry covers only its own file and fixed string
is_allowed "tests/check-hermetic-git.sh" 'x > "$TMPDIR/devloop-hermetic-git.@PID@"' && al1=0 || al1=1
is_allowed "tests/check-other.sh" 'x > "$TMPDIR/devloop-hermetic-git.@PID@"' && al2=1 || al2=0
is_allowed "tests/check-hermetic-git.sh" 'x > "$TMPDIR/another.@PID@"' && al3=1 || al3=0
report "self-test: an allowlist entry covers only its own file and fixed string" $((al1 + al2 + al3))

# =============================================================================
# 2. The repo scan: scripts/, plugins/, tests/.
# =============================================================================
list="$work/files.txt"
: > "$list"
for d in scripts plugins tests; do
    [ -d "$repo_root/$d" ] || continue
    find "$repo_root/$d" -type f -name '*.sh' >> "$list" 2>/dev/null
done
for d in "$repo_root"/plugins/*/lib/gh-shim "$repo_root"/plugins/*/hooks; do
    [ -d "$d" ] || continue
    find "$d" -type f ! -name '*.*' >> "$list" 2>/dev/null
done
sort -u "$list" > "$work/files.sorted"

scanned=0
: > "$work/violations.txt"
while IFS= read -r f; do
    [ -n "$f" ] || continue
    scanned=$((scanned + 1))
    scan_file "$f" "${f#"$repo_root"/}" >> "$work/violations.txt"
done < "$work/files.sorted"

nviol=$(grep -c . "$work/violations.txt" || true)
if [ "$nviol" -eq 0 ]; then
    report "no script writes to a pid-named path under TMPDIR or /tmp ($scanned file(s) scanned)" 0
else
    report "$nviol pid-named temp write(s) under TMPDIR or /tmp; use mktemp / mktemp -d (LOOP219) -- or add a justified allowlist entry" 1
    cat "$work/violations.txt" >&2
fi
[ "$scanned" -gt 0 ] || report "the scan found no files under $repo_root" 1

if [ "$fail" -ne 0 ]; then
    echo "check-no-pid-tempfiles: $fail failure(s)" >&2
    exit 1
fi
echo "check-no-pid-tempfiles: all passed"
