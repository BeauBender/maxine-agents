#!/bin/bash
# tests/check-shellcheck.sh -- warnings-as-errors for every shell script in the
# repo: `shellcheck --severity=warning` over `git ls-files '*.sh'` plus the
# extension-less sh/bash hooks under .githooks/ (by shebang -- the directory's
# README is documentation) exits 0, so a warning fails the gate the same way a
# failing test does. The options every file shares live in .shellcheckrc at the
# repo root; any other code is disabled only next to the line it concerns, as
# `# shellcheck disable=SCnnnn # reason` (a `-- reason` form does not parse).
#
# The binary is optional: absent -> SKIP-with-notice, exit 0, so a clone without
# it still runs the suite. The public CI (publish/ci.yml) runs it: its Linux
# runners ship ShellCheck, so that is where the gate is armed.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
# Usage: /bin/bash tests/check-shellcheck.sh
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
. "$script_dir/lib/hermetic-git.sh"
repo_root=$(cd "$script_dir/.." && pwd)
cd "$repo_root" || exit 1

if ! command -v shellcheck >/dev/null 2>&1; then
    echo "check-shellcheck: SKIP — shellcheck absent; the public CI runs this gate on its Linux runners (brew install shellcheck / apt-get install shellcheck to run it here)"
    exit 0
fi

# `.githooks/*` is matched by path, not extension, so it also yields the
# directory's README (the readiness scanner's own anticipated home for the
# `core.hooksPath` line) -- keep only files whose first line is an sh/bash
# shebang; documentation is not a script.
files=$(git ls-files '*.sh' '.githooks/*' 2>/dev/null | while IFS= read -r gf; do
    case "$gf" in
        (*.sh) printf '%s\n' "$gf" ;;
        (*) head -1 "$gf" 2>/dev/null | grep -qE '^#![^[:space:]]*/(env[[:space:]]+)?(ba)?sh([[:space:]]|$)' && printf '%s\n' "$gf" ;;
    esac
done)
if [ -z "$files" ]; then
    echo "check-shellcheck: no tracked shell scripts, ok"
    exit 0
fi
n=$(printf '%s\n' "$files" | grep -c .)
version=$(shellcheck --version 2>/dev/null | sed -n 's/^version: //p')
echo "check-shellcheck: shellcheck ${version:-?} over $n file(s), --severity=warning"
# shellcheck disable=SC2086 # one path per word: the tracked paths here never carry spaces
if shellcheck --severity=warning $files; then
    echo "check-shellcheck: ok — $n file(s) clean at --severity=warning"
    exit 0
fi
echo "check-shellcheck: FAIL — the warnings above are errors here (fix them, or disable the code next to the line with a reason)" >&2
exit 1
