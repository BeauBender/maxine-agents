#!/bin/bash
# tests/check-no-procsub.sh — no process substitution in any shipped or
# test script (plugins/**/*.sh, tests/**/*.sh, and the extension-less plugins/*/lib/gh-shim/*
# executables such as the dev-loop lib/gh-shim/gh, LOOP170). Ported from the upstream repository's
# scripts/check-no-procsub-in-gates.sh: process substitution (`< <(cmd)` /
# `> >(cmd)`) is syntactically valid in macOS bash 3.2 and usually works
# standalone, but bash 3.2 can intermittently SIGSEGV setting up the
# process-substitution FIFO under accumulated fd pressure — nondeterministic,
# so only a static guard catches it reliably (a hermetic rerun always looks
# clean). Replace with a plain pipeline captured by command substitution:
# out=$(cmd | while read x; do ...; done), or a heredoc/here-string for
# line-iteration (see tests/check-bash32-safety.sh's report_hits for the
# house pattern).
#
# Scans comment-stripped lines (`#...` stripped first via sed) so prose
# like this header explaining the banned syntax never trips the scan.
#
# Self-reference-safe: this script scans its own directory tree (it lives
# under tests/), so the banned redirect syntax is assembled at RUNTIME from
# single-character fragments rather than spelled out contiguously anywhere
# in this file's own source — a literal `< <(` fixed-string grep pattern
# would otherwise match itself and false-positive on this very check.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

fail=0
fail_count=0
scanned=0

# --- Assemble the banned redirect forms from split fragments (self-safety) -
_lt="<"; _gt=">"; _sp=" "; _op="("
pattern_in="${_lt}${_sp}${_lt}${_op}"   # "< <("
pattern_out="${_gt}${_sp}${_gt}${_op}"  # "> >("

files=$(find "$repo_root/plugins" "$repo_root/tests" "$repo_root/scripts" -type f \( -name '*.sh' -o -path '*/plugins/*/lib/gh-shim/*' \) 2>/dev/null | LC_ALL=C sort)

for f in $files; do
    [ -f "$f" ] || continue
    scanned=$((scanned + 1))
    hits=$(sed 's/#.*$//' "$f" | grep -nF -e "$pattern_in" -e "$pattern_out")
    if [ -n "$hits" ]; then
        fail=1
        while IFS= read -r hitline; do
            [ -z "$hitline" ] && continue
            fail_count=$((fail_count + 1))
            lineno="${hitline%%:*}"
            echo "check-no-procsub: FAIL — $f:$lineno — process substitution used as a redirect can intermittently SIGSEGV setting up its FIFO under bash 3.2 fd pressure; replace with a plain pipeline captured by command substitution." >&2
        done <<EOF
$hits
EOF
    fi
done

if [ "$fail" -eq 0 ]; then
    echo "check-no-procsub: ok ($scanned script(s) scanned)"
    exit 0
fi
echo "check-no-procsub: FAILED — process substitution found: $fail_count hit(s) across $scanned script(s) scanned (see FAIL lines above)." >&2
exit 1
