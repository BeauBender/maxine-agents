#!/bin/bash
# tests/check-release-verified.sh -- selftest for plugins/maxine-agents/scripts/release-verified.sh.
# A fake `gh` on PATH serves canned run and job pages and logs every call. Cases: releasable only for a
# scheduled run on the exact sha with every job success; a skipped, cancelled or failed job, a
# pull_request run or no run is refused naming the last verified sha; an unset/empty/unparsable config, a
# failing gh and malformed JSON are refused naming their cause (exit 1 in every case); the workflow name is read
# from the committed config only; a malformed sha exits 2; a bad workflow name refuses before any API call.
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
rv="${RV_SCRIPT:-$repo_root/plugins/maxine-agents/scripts/release-verified.sh}"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/release-verified-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
HOME="${tmp:?}/home"; mkdir -p "${HOME:?}"; export HOME

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else echo "not ok - $1"; fail=1; fi
}

bin="${tmp:?}/bin"; fix="${tmp:?}/fix"; repo="${tmp:?}/repo"
mkdir -p "${bin:?}" "${fix:?}" "${repo:?}/.claude"
git init -q "${repo:?}"

# fake gh: `gh api <endpoint> --jq <program>` (the program runs through jq, as gh's own does); jobs -> jobs-<id>.json, head_sha= -> runs-sha.json, else runs-all.json
printf '%s\n' '#!/bin/bash' \
 'printf "%s\n" "$*" >> "${FAKE_DIR:?}/calls"' \
 '[ -z "${FAKE_FAIL:-}" ] || exit 1' \
 '[ "$1" = "api" ] || exit 9' \
 'ep="$2"' \
 'case "$ep" in' \
 '  (*/runs/*/jobs*) id=${ep#*/runs/}; id=${id%%/*}; f="${FAKE_DIR:?}/jobs-$id.json" ;;' \
 '  (*head_sha=*) f="${FAKE_DIR:?}/runs-sha.json" ;;' \
 '  (*) f="${FAKE_DIR:?}/runs-all.json" ;;' \
 'esac' \
 '[ -f "$f" ] || exit 1' \
 '[ "${3:-}" = "--jq" ] || exit 9' \
 'jq -r "$4" "$f"' > "${bin:?}/gh"
chmod +x "${bin:?}/gh"

SHA=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222

setcfg() { mkdir -p "${repo:?}/.claude"; printf '%s\n' "$1" > "${repo:?}/.claude/maxine-agents.json"; git -C "${repo:?}" add .claude/maxine-agents.json >/dev/null 2>&1; git -C "${repo:?}" commit -q -m cfg --allow-empty >/dev/null 2>&1; }
reset() {
    rm -f "${fix:?}"/*
    setcfg '{"release":{"verifiedRun":"nightly.yml"}}'
    printf '{"workflow_runs":[{"id":10,"event":"schedule","conclusion":"success","head_sha":"%s"}]}' "$SHA" > "${fix:?}/runs-sha.json"
    printf '{"workflow_runs":[{"id":10,"event":"schedule","conclusion":"success","head_sha":"%s"},{"id":9,"event":"schedule","conclusion":"success","head_sha":"%s"}]}' "$SHA" "$OLD" > "${fix:?}/runs-all.json"
    printf '{"total_count":2,"jobs":[{"conclusion":"success"},{"conclusion":"success"}]}' > "${fix:?}/jobs-10.json"
    printf '{"total_count":1,"jobs":[{"conclusion":"success"}]}' > "${fix:?}/jobs-9.json"
    : > "${fix:?}/calls"
}
run() { # <sha> [env assignments via FAKE_FAIL]; sets rc and out
    out=$(cd "${repo:?}" && env -u _MAXINE_AGENTS_ROOT_CACHE -u _MAXINE_AGENTS_CFG_LOADED PATH="${bin:?}:$PATH" FAKE_DIR="${fix:?}" "$rv" check "$1" 2>&1)
    rc=$?
}
expect() { # <label> <rc>
    [ "$rc" -eq "$2" ] && report "$1" 0 || { report "$1 (rc=$rc, want $2: $out)" 1; }
}

reset; run "$SHA"; expect "scheduled run, every job success -> releasable" 0

reset; printf '{"workflow_runs":[]}' > "${fix:?}/runs-sha.json"; run "$SHA"
expect "no run on the sha -> refused" 1
case "$out" in (*"last verified commit: $SHA"*) report "refusal names the last verified sha" 0 ;; (*) report "refusal names the last verified sha ($out)" 1 ;; esac

reset; printf '{"workflow_runs":[]}' > "${fix:?}/runs-sha.json"; printf '{"workflow_runs":[]}' > "${fix:?}/runs-all.json"; run "$SHA"
case "$out" in (*"none found"*) report "no verified run anywhere -> none found" 0 ;; (*) report "none found ($out)" 1 ;; esac

reset; printf '{"total_count":2,"jobs":[{"conclusion":"success"},{"conclusion":"skipped"}]}' > "${fix:?}/jobs-10.json"; run "$SHA"
expect "run success but one job skipped -> refused" 1
case "$out" in (*"last verified commit: $OLD"*) report "skipped run is not the last verified; the older full run is" 0 ;; (*) report "last verified is the older run ($out)" 1 ;; esac

reset; printf '{"total_count":2,"jobs":[{"conclusion":"cancelled"},{"conclusion":"failure"}]}' > "${fix:?}/jobs-10.json"; run "$SHA"
expect "one job cancelled, one failure -> refused" 1

reset; printf '{"total_count":1,"jobs":[{"conclusion":null}]}' > "${fix:?}/jobs-10.json"; run "$SHA"
expect "a job with no conclusion -> refused" 1

reset; printf '{"total_count":101,"jobs":[{"conclusion":"success"}]}' > "${fix:?}/jobs-10.json"; run "$SHA"
expect "more jobs than one page -> refused" 1

reset; printf '{"workflow_runs":[{"id":10,"event":"pull_request","conclusion":"success","head_sha":"%s"}]}' "$SHA" > "${fix:?}/runs-sha.json"; run "$SHA"
expect "pull_request run on the sha, all jobs success -> refused" 1

reset; printf '{"workflow_runs":[{"id":10,"event":"push","conclusion":"success","head_sha":"%s"}]}' "$SHA" > "${fix:?}/runs-sha.json"; run "$SHA"
expect "push run on the sha -> refused" 1

reset; printf '{"workflow_runs":[{"id":10,"event":"schedule","conclusion":"failure","head_sha":"%s"}]}' "$SHA" > "${fix:?}/runs-sha.json"; run "$SHA"
expect "failed scheduled run -> refused" 1

reset; git -C "${repo:?}" rm -q -f .claude/maxine-agents.json; git -C "${repo:?}" commit -q -m nocfg; run "$SHA"
expect "key unset (no config) -> refused" 1
case "$out" in (*unset*) report "refusal says the key is unset" 0 ;; (*) report "says unset ($out)" 1 ;; esac
reset; setcfg '{"release":{}}'; run "$SHA"; expect "key absent from config -> refused" 1
reset; setcfg '{"release":{"verifiedRun":""}}'; run "$SHA"; expect "key empty -> refused" 1
reset; setcfg '{"release":{"verifiedRun":'; run "$SHA"; expect "config unparsable -> refused" 1

reset; out=$(cd "${repo:?}" && env PATH="${bin:?}:$PATH" FAKE_DIR="${fix:?}" FAKE_FAIL=1 "$rv" check "$SHA" 2>&1); rc=$?
expect "gh failing -> refused" 1
reset; printf 'not json' > "${fix:?}/runs-sha.json"; run "$SHA"; expect "malformed run JSON -> refused" 1
reset; printf 'not json' > "${fix:?}/jobs-10.json"; run "$SHA"; expect "malformed jobs JSON -> refused" 1
reset; rm -f "${fix:?}/jobs-10.json"; run "$SHA"; expect "job lookup failing -> refused" 1

reset; run "abc"; expect "short sha -> usage" 2
reset; run "ZZZZ111111111111111111111111111111111111"; expect "non-hex sha -> usage" 2
reset; run '$(x)1111111111111111111111111111111111'; expect "shell-shaped sha -> usage" 2

reset; printf '{"total_count":0,"jobs":[]}' > "${fix:?}/jobs-10.json"; run "$SHA"
expect "a run with zero jobs -> refused" 1

reset; printf '{"workflow_runs":[{"id":10,"event":"schedule","conclusion":"success","head_sha":"%s"}]}' "$OLD" > "${fix:?}/runs-sha.json"; run "$SHA"
expect "scheduled success run whose head_sha is another sha -> refused" 1

reset; run "ABCDEF1111111111111111111111111111111111"; expect "uppercase sha -> usage" 2
reset; out=$(cd "${repo:?}" && env LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 PATH="${bin:?}:$PATH" FAKE_DIR="${fix:?}" "$rv" check "ABCDEF1111111111111111111111111111111111" 2>&1); rc=$?
expect "uppercase sha under en_US.UTF-8 -> usage" 2

reset; setcfg '{"release":{"verifiedRun":"../../x\nnightly.yml"}}'; run "$SHA"
expect "two-line workflow name -> refused" 1
[ ! -s "${fix:?}/calls" ] && report "no API call for a two-line workflow name" 0 || report "no API call for a two-line workflow name" 1

reset; printf '{"total_count":3,"jobs":[{"conclusion":"success"},{"conclusion":"success"}]}' > "${fix:?}/jobs-10.json"; run "$SHA"
expect "total_count above the jobs listed -> refused" 1

reset; printf '{"workflow_runs":[' > "${fix:?}/runs-sha.json"; i=21
while [ "$i" -le 31 ]; do
    [ "$i" -eq 21 ] || printf ',' >> "${fix:?}/runs-sha.json"
    printf '{"id":%s,"event":"schedule","conclusion":"success","head_sha":"%s"}' "$i" "$SHA" >> "${fix:?}/runs-sha.json"
    if [ "$i" -lt 31 ]; then printf '{"total_count":1,"jobs":[{"conclusion":"skipped"}]}' > "${fix:?}/jobs-$i.json"
    else printf '{"total_count":1,"jobs":[{"conclusion":"success"}]}' > "${fix:?}/jobs-$i.json"; fi
    i=$((i + 1))
done
printf ']}' >> "${fix:?}/runs-sha.json"; run "$SHA"
expect "only the first 10 candidate runs are checked (11th is green) -> refused" 1
grep -q 'runs/31/jobs' "${fix:?}/calls" && report "the 11th run was not looked up" 1 || report "the 11th run was not looked up" 0

reset; printf '%s\n' '{"release":{"verifiedRun":"other.yml"}}' > "${repo:?}/.claude/maxine-agents.json"; : > "${fix:?}/calls"; run "$SHA"
expect "committed nightly.yml, uncommitted edit names other.yml -> the committed name decides" 0
grep -q 'workflows/nightly.yml/' "${fix:?}/calls" && ! grep -q 'other.yml' "${fix:?}/calls" && report "gh queried nightly.yml only" 0 || report "gh queried nightly.yml only" 1
git -C "${repo:?}" checkout -q -- .claude/maxine-agents.json

reset; setcfg '{"release":{"verifiedRun":"../nightly.yml"}}'; run "$SHA"
expect "workflow name with / -> refused" 1
[ ! -s "${fix:?}/calls" ] && report "no API call for a bad workflow name" 0 || report "no API call for a bad workflow name" 1

[ "$fail" -eq 0 ] && echo "check-release-verified: ok" || { echo "check-release-verified: FAILED" >&2; exit 1; }
