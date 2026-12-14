#!/bin/bash
# tests/check-bash-parse.sh -- every tracked shell script must PARSE under macOS's stock /bin/bash (LOOP335).
# Runs `/bin/bash -n` over every tracked *.sh file and every other tracked file whose first line is a
# bash/sh shebang (plugins/maxine-agents/bin/gh, .githooks/pre-push). tests/check-bash32-safety.sh greps for bash-4
# constructs; this check asks the real parser, so it also catches what grep cannot see: bash 3.2 scans a heredoc
# body inside $( ) for quotes and parentheses, and a `case` arm written `pat)` inside $( ) is a syntax error there
# (use `read -r -d ''` and `(pat)`). A hook file that does not parse blocks every Bash/Edit call in a consumer repo.
#
# Proves itself: two fixtures (a `pat)` arm inside $( ), an unbalanced quote in a heredoc inside $( )) must be
# rejected by /bin/bash -n when /bin/bash is 3.x; on a newer bash they parse and that assertion is skipped.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/check-bash-parse.XXXXXX") || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
checked=0

# first_error <file> -- bash's first diagnostic line for a file that fails to parse.
first_error() {
    /bin/bash -n "$1" 2>&1 | head -1
}

# --- Part 1: the tracked files ----------------------------------------------
list="${tmp:?}/files"
# (-z with quotepath off: a name with a space, a quote or a non-ASCII byte is read as it is, never C-quoted and skipped)
git -C "$repo_root" -c core.quotepath=off ls-files -z > "$list" || { echo "check-bash-parse: FAILED -- git ls-files failed" >&2; exit 1; }

while IFS= read -r -d '' f; do
    [ -n "$f" ] || continue
    path="$repo_root/$f"
    # a tracked symlink is not a script (its target, when tracked, is read on its own); any other tracked path that is
    # not a readable file is a failure, not a skip
    [ -L "$path" ] && continue
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        fail=1; echo "check-bash-parse: FAIL -- $f -- tracked but not a readable file" >&2; continue
    fi
    case "$f" in
        *.sh) ;;
        *)
            # every other tracked file is read for a shebang, a dotted name too (templates/coverage.sh.tmpl)
            IFS= read -r first < "$path" || first=""
            case "$first" in
                '#!'*bash*|'#!'*/sh|'#!'*/sh\ *|'#!'*env\ sh*) ;;
                *) continue ;;
            esac
            ;;
    esac
    checked=$((checked + 1))
    if ! err=$(/bin/bash -n "$path" 2>&1); then
        fail=1
        echo "check-bash-parse: FAIL -- $f -- $(printf '%s\n' "$err" | head -1)" >&2
    fi
done < "$list"

if [ "$checked" -eq 0 ]; then
    echo "check-bash-parse: FAILED -- no tracked shell files found (is this a git checkout?)" >&2
    exit 1
fi

# --- Part 2: the check proves itself ------------------------------------------
# The fixture bodies are written with printf so this file holds no hazard itself.
fix_case="${tmp:?}/case-in-comsub.sh"
fix_here="${tmp:?}/heredoc-in-comsub.sh"
printf '%s\n' 'x=$(' '    case "$1" in' '        a|b) echo ab ;;' '        *) echo other ;;' '    esac' ')' > "$fix_case"
printf '%s\n' "x=\$(cat <<'X'" "it's an unbalanced quote" 'X' ')' > "$fix_here"

bash_major=$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)
case "$bash_major" in
    3)
        for fx in "$fix_case" "$fix_here"; do
            if /bin/bash -n "$fx" >/dev/null 2>&1; then
                fail=1
                echo "check-bash-parse: FAIL -- fixture ${fx##*/} parsed under /bin/bash $bash_major; the check has no teeth" >&2
            fi
        done
        ;;
    *)
        echo "check-bash-parse: notice -- /bin/bash is version ${bash_major:-unknown}, which parses the 3.2-only hazard fixtures; skipping the teeth assertion (run on a Mac to exercise it)"
        ;;
esac

if [ "$fail" -eq 0 ]; then
    echo "check-bash-parse: ok ($checked file(s) parsed with /bin/bash -n)"
    exit 0
fi
echo "check-bash-parse: FAILED -- see FAIL lines above ($checked file(s) checked)." >&2
exit 1
