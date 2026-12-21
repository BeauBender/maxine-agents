#!/bin/bash
# scripts/release-verified.sh -- a consumer's release step calls this before it tags a commit.
# Usage: release-verified.sh check <sha>    (sha: 40 hex)
# Exit 0 releasable, 1 refused, 2 usage. Releasable only when a SCHEDULED run of the workflow file named
# by release.verifiedRun, on exactly <sha>, completed `success` with every job `success` (a skipped,
# cancelled, neutral, failed, timed-out or missing conclusion refuses). A pull_request or push run never
# counts. The name is read from the default branch's committed config. Exit 1 on every refusal: a commit with
# no verifying run is refused naming the last verified commit; an unset key, a config the key cannot be read
# from or a lookup error is refused naming its cause. REST only (`gh api`), one bounded page per lookup.
# Selftest: tests/check-release-verified.sh
set -u

_rv_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rv_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rv_dir/../lib/bounded.sh"
# shellcheck source=/dev/null
. "$_rv_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_rv_dir/../lib/committed-config.sh"

die()    { printf 'release-verified: %s\n' "$*" >&2; exit 2; }
refuse() { printf 'release-verified: refused: %s\n' "$*" >&2; exit 1; }

[ "${1:-}" = "check" ] && [ $# -eq 2 ] || die "usage: release-verified.sh check <sha>"
sha="$2"
case "$sha" in
    (*[!0123456789abcdef]*) die "sha must be 40 lowercase hex characters" ;;
esac
[ "${#sha}" -eq 40 ] || die "sha must be 40 lowercase hex characters"

# the name comes from the default branch's COMMITTED config (an uncommitted local edit cannot redirect the check)
wf=$(devloop_committed_config_strict "release.verifiedRun" "" 2>/dev/null); rc=$?
[ "$rc" -eq 0 ] || refuse "git could not read the committed config, so release.verifiedRun is unknown"
[ -n "$wf" ] || refuse "release.verifiedRun is unset, so no commit is releasable"
_rv_re='^[A-Za-z0-9._-]+\.ya?ml$'
[[ $wf =~ $_rv_re ]] || refuse "release.verifiedRun is not a workflow file name (letters, digits, . _ - and a .yml or .yaml suffix)"

# _rv_api <endpoint> <jq program>: one bounded REST page filtered by gh's own jq (the plugin may not
# have a system jq); prints the result, fails on a gh error or a body gh cannot filter.
_rv_api() {
    devloop_bounded 60 gh api "$1" --jq "$2" </dev/null 2>/dev/null
}

# a scheduled run that concluded success: "<id> <head_sha>" lines (sha and workflow name are validated above)
_rv_okruns='.workflow_runs[]? | select(.event == "schedule" and .conclusion == "success") | "\(.id) \(.head_sha)"'

# _rv_jobs_ok <run id>: 0 every job success, 1 not, 2 lookup failed.
_rv_jobs_ok() {
    local v
    v=$(_rv_api "repos/{owner}/{repo}/actions/runs/$1/jobs?per_page=100" '
        if ((.jobs | type) != "array") or ((.jobs | length) == 0)
           or ((.total_count // 0) != (.jobs | length)) or ([.jobs[] | select(.conclusion != "success")] | length) > 0
        then "bad" else "ok" end') || return 2
    [ "$v" = "ok" ]
}

base="repos/{owner}/{repo}/actions/workflows/$wf/runs?event=schedule&status=completed&per_page=100"

# _rv_last_verified: prints the newest verified scheduled sha, or why none is known.
_rv_last_verified() {
    local rows id rsha n=0
    rows=$(_rv_api "$base" "$_rv_okruns") || { echo "unknown (the run listing failed)"; return 0; }
    while read -r id rsha; do
        [ -n "$id" ] || continue
        n=$((n + 1))
        [ "$n" -le 10 ] || break
        _rv_jobs_ok "$id" && { echo "$rsha"; return 0; }
    done <<EOT
$rows
EOT
    echo "none found"
}

rows=$(_rv_api "$base&head_sha=$sha" "$_rv_okruns") || refuse "the run lookup for $sha failed (gh api actions/workflows/$wf/runs)"

n=0
while read -r id rsha; do
    [ -n "$id" ] && [ "$rsha" = "$sha" ] || continue
    n=$((n + 1))
    [ "$n" -le 10 ] || break   # the bound: at most 10 candidate runs are checked
    _rv_jobs_ok "$id"; rc=$?
    case "$rc" in
        (0) printf 'release-verified: %s verified by scheduled run %s of %s\n' "$sha" "$id" "$wf"; exit 0 ;;
        (2) refuse "the job lookup for run $id failed (gh api actions/runs/$id/jobs)" ;;
    esac
done <<EOT
$rows
EOT

refuse "no scheduled $wf run on $sha completed with every job success; last verified commit: $(_rv_last_verified)"
