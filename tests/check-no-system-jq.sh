#!/bin/bash
# tests/check-no-system-jq.sh — LOOP18 (widened LOOP5): a bare system `jq`
# call is only sanctioned inside a marked "devloop-jq-fastpath" block. jq is
# an accelerator, not the zero-dependency floor (git + bash) — every
# UNMARKED script under plugins/**/*.sh must resolve config through
# devloop_config (which degrades to the awk parser when jq is absent, see
# lib/config.sh and lib/devloop-json.awk) or, for Issues-plane output,
# `gh --jq` (gh's OWN embedded jq — not a system-jq dependency).
#
# The marker started (LOOP18) as lib/config.sh's own fast-path block; LOOP5
# widened its scope (per docs/config-spec.md's own LOOP9 heads-up: "get its
# own accelerator-tier skip-with-notice design") to any call site with a
# DIFFERENT, non-config/non-gh justification for a real jq dependency,
# PROVIDED it (a) probes `command -v jq` before ever calling it and (b)
# degrades gracefully (exits cleanly, never a hard failure) when jq is
# absent — e.g. scripts/detect-budget-blown.sh / detect-dead-wait.sh /
# intervention-detector.sh, which parse arbitrary Claude Code transcript
# JSONL (nothing to do with THIS plugin's own config or Issues-plane data,
# so devloop_config/gh --jq do not apply) and silently no-op when jq isn't
# on PATH. Each such site names its own justification inline at the marker
# — the marker is a reviewed, auditable escape hatch, not a blanket opt-out
# for a whole file.
#
# Scope is plugins/**/*.sh plus the extension-less plugins/*/lib/gh-shim/* executables (the dev-loop
# lib/gh-shim/gh, LOOP170) only. tests/**/*.sh is this repo's own CI/dev
# tooling (check-defaults-complete.sh, check-manifest-schemas.sh,
# check-no-personal-hardcodes.sh all call jq directly today) — it is not
# shipped plugin code a user's machine has to run, so it is allowed to
# assume a full contributor toolchain; scanning it is out of scope here.
#
# Detection: comment-stripped scan for `jq` used as a COMMAND — either the
# target of a pipe (`| jq`) or at a command-start position (start of line,
# or after `;`/`&`/`(`/backtick) followed by a flag (`-x`) or a quoted
# program (`'...'`/`"..."`). This intentionally does NOT match:
#   - `--jq` (gh's own flag, e.g. `gh issue list --jq '...'` — sanctioned)
#   - `_devloop_jq_getpath` / `_MAXINE_AGENTS_HAS_JQ` etc. (jq flanked by
#     identifier characters, not a standalone word)
#   - the word "jq" appearing in human-readable prose/output strings, e.g.
#     deps.sh's dependency-tier table (`jq: config fast path ...`) — no
#     whitespace+flag/quote immediately follows "jq" there.
# Every marked block (between "# devloop-jq-fastpath: BEGIN" and
# "# devloop-jq-fastpath: END", in ANY scanned file, any number of
# BEGIN/END pairs per file) is excluded from the scan entirely (blanked
# out, preserving line numbers, before the jq-call regex runs) — a marked
# block also covers its own `command -v jq` probe, so the probe itself
# never needs to dodge the detection heuristic above.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

begin_marker="# devloop-jq-fastpath: BEGIN"
end_marker="# devloop-jq-fastpath: END"

# Command-position jq: start-of-line/`;`/`&`/`(`/backtick, optional
# whitespace, "jq", required whitespace, then a flag-dash or a quote —
# matches real invocations (`jq -r ...`, `jq '...'`) without matching
# `--jq` (gh's flag) or bare mentions of the word.
pattern_cmdstart='(^|[;&(`])[[:space:]]*jq[[:space:]]+[-'"'"'\"]'
# Pipe-to-jq: `| jq` (optionally followed by more, or nothing).
pattern_pipe='\|[[:space:]]*jq([[:space:]]|$)'

fail=0
fail_count=0
scanned=0

check_file() {
    local f="$1" blocked stripped hits
    scanned=$((scanned + 1))

    # Blank out the marked fast-path block (preserving line numbers) so its
    # jq calls + probe never reach the grep below. Substring match, not
    # exact-line: the marker lines carry trailing prose (they're normal
    # comments that happen to start with the marker), e.g.
    # "# devloop-jq-fastpath: BEGIN — ...".
    blocked=$(awk -v b="$begin_marker" -v e="$end_marker" '
        index($0, b) == 1 { print ""; skip=1; next }
        skip && index($0, e) == 1 { print ""; skip=0; next }
        skip { print ""; next }
        { print }
    ' "$f")

    stripped=$(printf '%s\n' "$blocked" | sed 's/#.*$//')

    hits=$(printf '%s\n' "$stripped" | grep -nE "$pattern_cmdstart|$pattern_pipe")
    if [ -n "$hits" ]; then
        fail=1
        while IFS= read -r hitline; do
            [ -z "$hitline" ] && continue
            fail_count=$((fail_count + 1))
            lineno="${hitline%%:*}"
            echo "check-no-system-jq: FAIL — $f:$lineno — bare 'jq' call outside the declared fast path; use gh --jq for Issues-plane output, or the config resolver" >&2
        done <<EOF
$hits
EOF
    fi
}

files=$(find "$repo_root/plugins" -type f \( -name '*.sh' -o -path '*/plugins/*/lib/gh-shim/*' \) 2>/dev/null | LC_ALL=C sort)

for f in $files; do
    [ -f "$f" ] || continue
    check_file "$f"
done

if [ "$fail" -eq 0 ]; then
    echo "check-no-system-jq: ok ($scanned script(s) scanned)"
    exit 0
fi
echo "check-no-system-jq: FAILED — bare jq call(s) found: $fail_count hit(s) across $scanned script(s) scanned (see FAIL lines above)." >&2
exit 1
