#!/bin/bash
# tests/check-shellcheck.sh -- warnings-as-errors for every shell script in the
# repo: `shellcheck --severity=warning` over `git ls-files '*.sh'` plus the
# extension-less sh/bash hooks under .githooks/ (by shebang -- the directory's
# README is documentation) exits 0, so a warning fails the gate the same way a
# failing test does. The options every file shares live in .shellcheckrc at the
# repo root; any other code is disabled only next to the line it concerns, as
# `# shellcheck disable=SCnnnn # reason` (a `-- reason` form does not parse).
#
# The binary: ShellCheck 0.11.0, the public CI's version. When PATH does not have
# it, it is fetched once into <git common dir>/maxine-agents/shellcheck, never
# installed anywhere else. When the fetch fails (offline, or a platform with no
# checksum below), whatever version PATH has is used, with a notice; with none ->
# SKIP-with-notice, exit 0, so the suite still runs. A hosted runner
# (publish/ci.yml: its Linux image ships ShellCheck) never fetches.
# Selftest: tests/check-shellcheck-fetch.sh.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
# Usage: /bin/bash tests/check-shellcheck.sh
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
. "$script_dir/lib/hermetic-git.sh"
repo_root=$(cd "$script_dir/.." && pwd)
cd "$repo_root" || exit 1

. "$repo_root/plugins/maxine-agents/lib/bounded.sh" || exit 1

want=0.11.0
version_of() { "$1" --version 2>/dev/null | sed -n 's/^version: //p'; }

# a time box sends its group a second TERM, which would kill the rm: ignored here, it is ignored in the rm too
remove_tmp() {
    trap '' TERM INT HUP
    rm -rf "${tmp:?}"
}

# fetch_shellcheck -- prints the path of the cached binary, fetching it first when the cache has none that
# reports $want. The install lands in a temporary folder beside it and a rename puts it in place, so neither a
# fetch that is cut off nor two runs at once leave a partial binary there. pip refuses a file whose checksum is
# not listed. Call it in a subshell: its EXIT trap, which bash also runs on INT, TERM and HUP, removes the folder.
fetch_shellcheck() {
    local dir bin
    dir=$(git rev-parse --git-common-dir) || return 1
    dir="$dir/maxine-agents/shellcheck"
    bin="$dir/shellcheck-$want"
    if [ "$(version_of "$bin")" != "$want" ]; then
        mkdir -p "$dir" || return 1
        tmp=$(mktemp -d "$dir/tmp.XXXXXX") || return 1
        trap remove_tmp EXIT
        # sha256 of the wheels for macOS arm64, macOS x86_64 and manylinux x86_64
        printf 'shellcheck-py==%s.1 --hash=sha256:%s --hash=sha256:%s --hash=sha256:%s\n' "$want" \
            6b88d0a244c82ed07e06a53e444da841f69330ca59ae15d4a66c391655dae7a0 \
            b6a3fee28efda2e16e38d6e6d59faf7224300256456639727370d404730849e8 \
            1b274df81de5b000ff78db433e7328b87e52e3c38481c60f8e488c3095beef05 > "$tmp/requirements.txt"
        devloop_bounded 120 python3 -m pip install -q --disable-pip-version-check --no-cache-dir --no-deps \
            --only-binary :all: --require-hashes --target "$tmp" -r "$tmp/requirements.txt" >&2 \
            && [ "$(version_of "$tmp/bin/shellcheck")" = "$want" ] && mv -f "$tmp/bin/shellcheck" "$bin"
    fi
    [ "$(version_of "$bin")" = "$want" ] && printf '%s\n' "$bin"
}

sc=$(command -v shellcheck)
why="shellcheck absent"
if [ "$(version_of "$sc")" != "$want" ] && [ -z "${GITHUB_ACTIONS:-}" ]; then
    if fetched=$(fetch_shellcheck); then
        sc=$fetched
    else
        failed="the fetch of $want failed (offline, or no pinned build for this platform?)"
        why="$why and $failed"
        [ -z "$sc" ] || echo "check-shellcheck: $failed; using the version on PATH"
    fi
fi
if [ -z "$sc" ]; then
    echo "check-shellcheck: SKIP — $why; the public CI runs this gate on its Linux runners (brew install shellcheck / apt-get install shellcheck to run it here)"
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
version=$(version_of "$sc")
echo "check-shellcheck: shellcheck ${version:-?} over $n file(s), --severity=warning"
# shellcheck disable=SC2086 # one path per word: the tracked paths here never carry spaces
if "$sc" --severity=warning $files; then
    echo "check-shellcheck: ok — $n file(s) clean at --severity=warning"
    exit 0
fi
echo "check-shellcheck: FAIL — the warnings above are errors here (fix them, or disable the code next to the line with a reason)" >&2
exit 1
