#!/bin/bash
# tests/check-shellcheck-fetch.sh -- selftest for how tests/check-shellcheck.sh gets its shellcheck. The check
# runs in a scratch repository with a fake python3 on PATH that plays pip, so no row reaches the network and
# none writes to this clone's git dir.
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution.
set -u
script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
. "$script_dir/lib/shadow-dirs.sh"
. "$script_dir/lib/no-tool-path.sh"
. "$repo_root/plugins/maxine-agents/lib/bounded.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/check-shellcheck-fetch.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${T:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fails=0
ok()  { printf '  ok   -- %s\n' "$1"; }
bad() { printf '  FAIL -- %s\n' "$1" >&2; fails=$((fails + 1)); }

nosc_path=$(devloop_path_sans_tool shellcheck)
devloop_path_has_tool "$nosc_path" shellcheck && bad "vacuity: shellcheck is still on the fixture PATH"

# the scratch repository: the real check and the two libs it sources, over one tracked script
r="$T/r"; cache="$r/.git/maxine-agents/shellcheck"; script="$r/tests/check-shellcheck.sh"
mkdir -p "${r:?}/tests/lib" "${r:?}/plugins/maxine-agents/lib" "${T:?}/bin" "${T:?}/onpath" "${T:?}/oldpath" "${T:?}/slowrm"
cp "$script_dir/check-shellcheck.sh" "${script:?}"
cp "$script_dir/lib/hermetic-git.sh" "${r:?}/tests/lib/"
cp "$repo_root/plugins/maxine-agents/lib/bounded.sh" "${r:?}/plugins/maxine-agents/lib/"
git init -q "$r"
printf '#!/bin/bash\n: PLANTED\n' > "${r:?}/x.sh"
git -C "$r" add x.sh

# fake shellchecks: they warn about the word PLANTED
fake_sc() { # <version> <path>
    printf '%s\n' '#!/bin/sh' "[ \"\$1\" = --version ] && { echo 'version: $1'; exit 0; }" \
        'shift' 'grep -n PLANTED "$@" && exit 1' 'exit 0' > "${2:?}"
    chmod +x "$2"
}
fake_sc 0.11.0 "$T/sc-good"
fake_sc 0.10.0 "$T/sc-old"
cp "$T/sc-good" "${T:?}/onpath/shellcheck"
cp "$T/sc-old" "${T:?}/oldpath/shellcheck"

# fake python3 -m pip install: logs its arguments and its one-line requirements file, then acts as FAKE_FETCH says
# (cut = the binary is in place but the install did not finish; term = the check's process group gets a TERM)
printf '%s\n' '#!/bin/sh' 'args=$*' \
    'while [ $# -gt 0 ]; do case "$1" in --target) t=$2 ;; -r) r=$2 ;; esac; shift; done' \
    'printf "%s | %s\n" "$args" "$(cat "${r:-/dev/null}")" >> "$FAKE_LOG"' \
    'case "$FAKE_FETCH" in offline) echo "no network" >&2; exit 1 ;; hang) exec sleep 30 ;;' \
    'term) kill -s TERM -- "-$(ps -o pgid= -p $PPID | tr -d " ")"; exec sleep 30 ;; esac' \
    'mkdir -p "${t:?}/bin"' \
    'if [ "$FAKE_FETCH" = old ]; then cp "$FAKE_DIR/sc-old" "$t/bin/shellcheck"; else cp "$FAKE_DIR/sc-good" "$t/bin/shellcheck"; fi' \
    '[ "$FAKE_FETCH" != cut ]' > "${T:?}/bin/python3"
chmod +x "$T/bin/python3"
printf '%s\n' '#!/bin/sh' 'sleep 0.3' 'exec /bin/rm "$@"' > "${T:?}/slowrm/rm"
chmod +x "$T/slowrm/rm"

# run <fetch mode> [PATH prefix] [VAR=value]: one run of the check, in its own process group; sets rc and out
log="$T/fetch.log"
run() {
    : > "${log:?}"
    out=$(cd "$r" && devloop_bounded 60 env -u GITHUB_ACTIONS PATH="${2:+$2:}$T/bin:$nosc_path" FAKE_LOG="$log" FAKE_DIR="$T" FAKE_FETCH="$1" \
        ${3:+"$3"} /bin/bash "$script" 2>&1)
    rc=$?
}
fetches() { grep -c . "$log"; }
has() { case "$out" in (*"$1"*) return 0 ;; esac; return 1; }
cached() { ls -A "$cache" 2>/dev/null | tr '\n' ' '; }
# emptied: the box returns when the check's main shell is dead, which can be before the clean-up of its subshell
# is done, so wait for an empty cache, 3 seconds at most
emptied() {
    local tries=30
    while [ -n "$(cached)" ]; do
        [ "$tries" -gt 0 ] || return 1
        tries=$((tries - 1))
        sleep 0.1
    done
}
# row <name> <condition's status>
row() { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1 (rc $rc, fetched [$(cat "$log")], cache [$(cached)]): $out"; fi; }

run ok
[ "$rc" -eq 1 ] && has PLANTED && has "FAIL"
row "no shellcheck on PATH: the fetched one runs and a planted warning fails the check" $?
grep -qE -- '--require-hashes .*--target [^ ]*\.git/maxine-agents/shellcheck/[^ ]* .*\| shellcheck-py==0\.11\.0\.1( --hash=sha256:[0-9a-f]{64}){3}$' "$log"
row "the fetch is pinned by version and checksum and goes under the git dir" $?
[ "$(cached)" = "shellcheck-0.11.0 " ]
row "the cache holds the one binary and no temporary folder" $?

printf '#!/bin/bash\n:\n' > "${r:?}/x.sh"
run offline
[ "$rc" -eq 0 ] && has "ok — 1 file(s) clean" && [ "$(fetches)" -eq 0 ]
row "a second run uses the cache, fetches nothing, and passes a clean tree" $?
printf '#!/bin/bash\n: PLANTED\n' > "${r:?}/x.sh"

mkdir -p "${cache:?}"
printf '#!/bin/sh\nexit 0\n' > "${cache:?}/shellcheck-0.11.0"
run ok
[ "$rc" -eq 1 ] && has PLANTED && [ "$(fetches)" -eq 1 ]
row "a cached binary that does not report 0.11.0 is fetched again" $?

for mode in offline cut old; do
    rm -rf "${cache:?}"
    run "$mode"
    [ "$rc" -eq 0 ] && has SKIP && has "fetch" && [ -z "$(cached)" ]
    row "fetch result '$mode': SKIP with the reason, exit 0, nothing cached" $?
done

# the same check with its bound cut to a second: without a bound the fake fetch would hold it for 30
sed 's/devloop_bounded [0-9][0-9]* /devloop_bounded 1 /' "$script_dir/check-shellcheck.sh" > "${script:?}"
SECONDS=0
run hang
[ "$rc" -eq 0 ] && has SKIP && [ "$SECONDS" -lt 25 ] && [ "$(fetches)" -eq 1 ] && [ -z "$(cached)" ]
row "a fetch that hangs is cut off: SKIP, exit 0 (${SECONDS}s)" $?
cp "$script_dir/check-shellcheck.sh" "${script:?}"
run term
[ "$rc" -eq 143 ] && [ "$(fetches)" -eq 1 ] && emptied
row "a TERM during the fetch leaves no temporary folder" $?
rm -rf "${cache:?}"
# the box sends its own TERM at most a quarter of a second after the first one: the slow rm is still at work then
run term "$T/slowrm"
[ "$rc" -eq 143 ] && [ "$(fetches)" -eq 1 ] && emptied
row "a second TERM does not cut the removal of the temporary folder off" $?
rm -rf "${cache:?}"

run ok "$T/onpath"
[ "$rc" -eq 1 ] && has PLANTED && [ "$(fetches)" -eq 0 ] && [ -z "$(cached)" ]
row "shellcheck 0.11.0 on PATH: used, no fetch" $?
run ok "" GITHUB_ACTIONS=true
[ "$rc" -eq 0 ] && has SKIP && [ "$(fetches)" -eq 0 ] && [ -z "$(cached)" ]
row "on a hosted CI runner without shellcheck: SKIP, no fetch" $?
run ok "$T/oldpath"
[ "$rc" -eq 1 ] && has "shellcheck 0.11.0 over" && [ "$(fetches)" -eq 1 ]
row "another version on PATH: 0.11.0 is fetched and used" $?
rm -rf "${cache:?}"
run offline "$T/oldpath"
[ "$rc" -eq 1 ] && has PLANTED && has "shellcheck 0.10.0 over" && [ "$(fetches)" -eq 1 ]
row "another version on PATH and the fetch fails: that version is used" $?
has "the fetch of 0.11.0 failed"
row "that run says the fetch failed" $?
run ok "$T/oldpath" GITHUB_ACTIONS=true
[ "$rc" -eq 1 ] && has PLANTED && has "shellcheck 0.10.0 over" && [ "$(fetches)" -eq 0 ] && [ -z "$(cached)" ]
row "another version on PATH on a hosted CI runner: that version is used, no fetch" $?

[ "$fails" -eq 0 ] || { echo "check-shellcheck-fetch: $fails failure(s)"; exit 1; }
echo "check-shellcheck-fetch: all passed"
