#!/bin/bash
# scripts/receipt.sh -- the evidence receipt: a compact, structured record that lets a person reconstruct WHY a change was accepted,
# assembled from what the loop already logs and attached to the PR (the PR is the audit record; a transcript is not a receipt). One
# receipt per change at <repo>/.claude/.receipts/<card>-<sha7>.json (tier-c, gitignored), rendered as markdown for the PR comment.
#   build <card> [--pr N] [--branch B] [--base <ref>] [--head <ref>] [--reviewers "a,b"] [--approver <who>] [--check k=v ...] [--md]
#       assemble the receipt; prints the JSON path (or the markdown with --md); the sections are listed above the `build` arm
#   attach <card> <pr>       post the receipt markdown as a PR comment (`gh pr comment --body-file`, pinned to origin's repo with -R);
#                            best-effort: no gh -> "skipped", exit 0; a gh failure names the repo and gh's first stderr line, exit 0
#   sample <card> [--head <ref>] [--tier <T>]   the platform-selected human-review sample: rc 0 = sampled, rc 1 = not (see the `sample` arm)
#   file-sample <card> <pr>                     file a human-review card for a merged PR (see the `file-sample` arm); best-effort
#   digest [--since ISO8601 | --days N]         one line per receipt since the cutoff (default 1 day); always exit 0
# Exit codes: 0 ok, 1 (`sample` only: not sampled), 2 usage / not a git repo. No jq (pure printf JSON), no network except `attach`'s gh
# call. bash-3.2-safe.
set -u

_rc_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rc_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/branch-slug.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/doc-only.sh"        # devloop_default_base_ref

die() { echo "receipt: $*" >&2; exit 2; }

_rc_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}
_rc_int() { case "${1:-}" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$1" ;; esac; }
_rc_now() { date -u +%FT%TZ 2>/dev/null || printf '1970-01-01T00:00:00Z'; }
_rc_jfield() { printf '%s' "$1" | sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p' | head -1; }
_rc_jnum() { printf '%s' "$1" | sed -n 's/.*"'"$2"'":\([0-9][0-9]*\).*/\1/p' | head -1; }

root=$(_devloop_repo_root) || die "not in a git repo"
[ -n "$root" ] || die "not in a git repo"
rdir="${RECEIPT_DIR:-$root/.claude/.receipts}"
spend_log="${MODEL_SPEND_LOG:-$root/.claude/.model-spend.jsonl}"
catch_log="${REVIEW_CATCH_LOG:-$root/.claude/.review-catches.jsonl}"
loop_log="${LOOP_TELEMETRY_LOG:-$root/.claude/.loop-telemetry.jsonl}"
esc_log="${ESCALATIONS_LOG:-$root/.claude/.escalations.jsonl}"

# _rc_writable -- the tier-c coverage guard (vsm.sh's posture): on the
# default path write only when the dir is gitignored; RECEIPT_DIR bypasses.
_rc_writable() {
    [ -n "${RECEIPT_DIR:-}" ] && return 0
    git -C "$root" check-ignore -q ".claude/.receipts/x" 2>/dev/null
}

_rc_sample_rate() { # _rc_sample_rate <tier>
    local r
    # devloop-config-key: risk.sampleRate.L risk.sampleRate.M risk.sampleRate.H
    r=$(devloop_config "risk.sampleRate.$1" 2>/dev/null) || r=""
    case "$r" in ''|*[!0-9]*) case "$1" in L) r=5 ;; M) r=20 ;; *) r=0 ;; esac ;; esac
    printf '%s' "$r"
}

_rc_sample_decide() { # _rc_sample_decide <card> <head-sha> <tier> -> prints "<sampled> <rate> <roll>"
    local rate roll hex
    rate=$(_rc_sample_rate "$3")
    hex=$(printf '%s:%s:%s' "$1" "$2" "$(date -u +%F)" | git hash-object --stdin 2>/dev/null | cut -c1-6)
    [ -n "$hex" ] || hex="ffffff"
    roll=$(( 0x$hex % 100 ))
    if [ "$roll" -lt "$rate" ]; then printf 'true %s %s\n' "$rate" "$roll"; else printf 'false %s %s\n' "$rate" "$roll"; fi
}

_rc_head_sha() { # _rc_head_sha <ref-or-empty>
    local ref="${1:-HEAD}" sha
    sha=$(git rev-parse --verify -q "$ref^{commit}" 2>/dev/null) || sha=$(git -C "$root" rev-parse --verify -q "$ref^{commit}" 2>/dev/null) || sha=""
    printf '%s' "$sha"
}

_rc_receipt_path() { # _rc_receipt_path <card> <head-sha>
    printf '%s/%s-%s.json' "$rdir" "$1" "$(printf '%s' "$2" | cut -c1-7)"
}

_rc_latest_receipt() { # _rc_latest_receipt <card> -> newest receipt path for the card
    ls -t "$rdir/$1"-*.json 2>/dev/null | head -1
}

# _rc_render_md <receipt-json-text> -- the PR comment body.
_rc_render_md() {
    local j="$1"
    printf '## Evidence receipt -- %s\n\n' "$(_rc_jfield "$j" card)"
    printf '| | |\n|---|---|\n'
    printf '| Task | `%s` %s (PR #%s, branch `%s`) |\n' "$(_rc_jfield "$j" card)" "$(_rc_jfield "$j" title)" "$(_rc_jnum "$j" pr)" "$(_rc_jfield "$j" branch)"
    printf '| Versions | base `%s` -> head `%s`; maxine-agents %s |\n' "$(_rc_jfield "$j" base_sha | cut -c1-7)" "$(_rc_jfield "$j" head_sha | cut -c1-7)" "$(_rc_jfield "$j" plugin_version)"
    printf '| Actors | author `%s`, session `%s`, reviewers `%s`, approver `%s` |\n' "$(_rc_jfield "$j" author)" "$(_rc_jfield "$j" session)" "$(_rc_jfield "$j" reviewers)" "$(_rc_jfield "$j" approver)"
    printf '| Assets | %s file(s), %s line(s); risk tier **%s** (planned %s, cap %s) -- %s |\n' "$(_rc_jnum "$j" files)" "$(_rc_jnum "$j" lines)" "$(_rc_jfield "$j" tier)" "$(_rc_jfield "$j" planned)" "$(_rc_jfield "$j" cap)" "$(_rc_jfield "$j" reasons)"
    printf '| Checks | tests-green stamp: %s; test runs on head: %s pass / %s fail; gate.lint: %s%s |\n' "$(_rc_jfield "$j" stamp)" "$(_rc_jnum "$j" test_pass)" "$(_rc_jnum "$j" test_fail)" "$(_rc_jfield "$j" lint)" "$(_rc_jfield "$j" checks_extra)"
    printf '| Findings | %s review-catch row(s): %s |\n' "$(_rc_jnum "$j" findings)" "$(_rc_jfield "$j" findings_summary)"
    printf '| Approvals | merge=%s; sampled for human review: %s (rate %s%%); branch protection: %s |\n' "$(_rc_jfield "$j" merge)" "$(_rc_jfield "$j" sampled)" "$(_rc_jnum "$j" sample_rate)" "$(_rc_jfield "$j" branch_protection)"
    printf '| Rollback | %s; verified: %s |\n' "$(_rc_jfield "$j" rollback)" "$(_rc_jfield "$j" rollback_verified)"
    printf '| Cost | %s tokens, %s tool uses, %s ms, %s escalation(s) |\n' "$(_rc_jnum "$j" tokens)" "$(_rc_jnum "$j" tool_uses)" "$(_rc_jnum "$j" duration_ms)" "$(_rc_jnum "$j" escalations)"
    printf '\n<sub>Generated by maxine-agents `scripts/receipt.sh` at %s. Streams: %s.</sub>\n' "$(_rc_jfield "$j" ts)" "$(_rc_jfield "$j" streams)"
}

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: receipt.sh {build <card> [opts]|attach <card> <pr>|sample <card> [--head <ref>] [--tier <T>]|file-sample <card> <pr>|digest [--since ISO|--days N]}"
shift

case "$cmd" in
# build: sections are task (card, title, pr, branch), actors (author = the implementer model from .model-spend.jsonl, session identity,
# reviewers, approver), versions (base/head sha, plugin version), assets (files, the risk-tier.sh verdict), checks (the tests-green stamp
# vs head, test_run rows for head from loop telemetry, gate.lint configured, plus every --check k=v the caller supplies; the merge queue
# passes gate=pass), findings (.review-catches.jsonl rows for the card), approvals (auto|human per the tier cap; sampled flag + rate;
# branch protection: unknown, the plugin cannot see it), rollback (strategy; verified=false, honestly), cost (tokens, tool uses,
# wall-clock, escalations for the card).
build)
    card="${1:-}"; [ -n "$card" ] || die "build <card> [--pr N] [--branch B] [--base <ref>] [--head <ref>] [--reviewers a,b] [--approver who] [--check k=v ...] [--md]"
    shift
    pr=""; branch=""; base=""; head=""; reviewers=""; approver=""; checks_extra=""; md=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --pr) pr="${2:-}"; shift 2 ;;
            --branch) branch="${2:-}"; shift 2 ;;
            --base) base="${2:-}"; shift 2 ;;
            --head) head="${2:-}"; shift 2 ;;
            --reviewers) reviewers="${2:-}"; shift 2 ;;
            --approver) approver="${2:-}"; shift 2 ;;
            --check) checks_extra="${checks_extra:+$checks_extra, }${2:-}"; shift 2 ;;
            --md) md=1; shift ;;
            *) die "build: unknown argument '$1'" ;;
        esac
    done
    [ -n "$head" ] || head="${branch:-HEAD}"
    head_sha=$(_rc_head_sha "$head")
    [ -n "$head_sha" ] || head_sha=$(_rc_head_sha HEAD)
    [ -n "$head_sha" ] || die "cannot resolve a head commit"
    if [ -z "$base" ]; then
        # the default branch as an exact full ref, else the head itself
        base=$(cd "$root" && devloop_default_base_ref 2>/dev/null) || base=""
        [ -n "$base" ] || base="$head_sha"
    fi
    base_sha=$(_rc_head_sha "$base"); [ -n "$base_sha" ] || base_sha="$head_sha"
    [ -n "$branch" ] || branch=$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "-")
    case "$pr" in ''|*[!0-9]*) pr=0 ;; esac

    # task
    title=""
    if [ -x "$_rc_dir/kanban.sh" ]; then
        title=$(cd "$root" && "$_rc_dir/kanban.sh" show "$card" 2>/dev/null | sed -n 's/^# *//p' | head -1)
    fi
    # assets: the risk verdict
    verdict=$(cd "$root" && "$_rc_dir/risk-tier.sh" classify --base "$base_sha" --head "$head_sha" --card "$card" --json 2>/dev/null) || verdict=""
    tier=$(_rc_jfield "$verdict" tier); [ -n "$tier" ] || tier="-"
    planned=$(_rc_jfield "$verdict" planned); [ -n "$planned" ] || planned="-"
    cap=$(_rc_jfield "$verdict" cap); [ -n "$cap" ] || cap="-"
    merge=$(_rc_jfield "$verdict" merge); [ -n "$merge" ] || merge="-"
    files=$(_rc_jnum "$verdict" files); lines=$(_rc_jnum "$verdict" lines)
    reasons=$(_rc_jfield "$verdict" reasons); [ -n "$reasons" ] || reasons="none"
    changed=$(git -C "$root" diff --name-only "$base_sha...$head_sha" 2>/dev/null | head -50 | tr '\n' ' ')
    # actors
    author="session"
    if [ -f "$spend_log" ]; then
        last_spend=$(grep -F "\"card\":\"$card\"" "$spend_log" 2>/dev/null | tail -1)
        m=$(_rc_jfield "$last_spend" model); [ -n "$m" ] && author="$m"
    fi
    session=$(devloop_session_identity 2>/dev/null || echo "-")
    if [ -z "$reviewers" ] && [ -f "$catch_log" ]; then
        reviewers=$(grep -F "\"card\":\"$card\"" "$catch_log" 2>/dev/null | sed -n 's/.*"tier":"\([^"]*\)".*/orchestrator(\1)/p' | sort -u | paste -sd, - 2>/dev/null)
    fi
    [ -n "$reviewers" ] || reviewers="orchestrator"
    if [ -z "$approver" ]; then
        if [ "$merge" = "human" ]; then approver="human-required"; else approver="agent:$session"; fi
    fi
    pv=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_rc_dir/../.claude-plugin/plugin.json" 2>/dev/null | head -1)
    [ -n "$pv" ] || pv="-"
    # checks
    stamp="missing"
    bslug=$(devloop_branch_slug "$branch")
    # the per-sha marker first (it can only hold its own sha), then the
    # branch marker, then the shared HEAD marker (last-writer-wins across lanes).
    for mk in "$root/.claude/.pr-checks/sha-${head_sha}-tests-green.json" "$root/.claude/.pr-checks/branch-${bslug}-tests-green.json" "$root/.claude/.pr-checks/HEAD-tests-green.json"; do
        [ -f "$mk" ] || continue
        msha=$(_rc_jfield "$(cat "$mk" 2>/dev/null)" sha)
        if [ "$msha" = "$head_sha" ]; then stamp="matches head"; break; else stamp="stale ($(printf '%s' "$msha" | cut -c1-7))"; fi
    done
    test_pass=0; test_fail=0
    if [ -f "$loop_log" ]; then
        rows=$(grep -F '"event":"test_run"' "$loop_log" 2>/dev/null | grep -F "\"sha\":\"$head_sha\"" || true)
        [ -n "$rows" ] && test_pass=$(printf '%s\n' "$rows" | grep -c '"outcome":"pass"' || true)
        [ -n "$rows" ] && test_fail=$(printf '%s\n' "$rows" | grep -c '"outcome":"fail"' || true)
        case "$test_pass" in ''|*[!0-9]*) test_pass=0 ;; esac
        case "$test_fail" in ''|*[!0-9]*) test_fail=0 ;; esac
    fi
    lint="not configured"; devloop_config gate.lint >/dev/null 2>&1 && lint="configured"
    # the review stamp (scripts/review-stamp.sh) is the authority
    # for the review row; a free-text --check review=... is still accepted
    # and appended for compatibility.
    rsj=$(cd "$root" && "$_rc_dir/review-stamp.sh" show --head "$head_sha" 2>/dev/null) || rsj=""
    if [ -n "$rsj" ]; then
        rs_passes=$(printf '%s\n' "$rsj" | grep '^    {"name":' | sed 's/.*"name":"\([^"]*\)","verdict":"\([^"]*\)".*/\1=\2/' | paste -sd, - 2>/dev/null)
        rs_acc=$(printf '%s\n' "$rsj" | awk '/^  "accepted": \[/{f=1;next} f&&/^  \]/{f=0} f&&/"/{n++} END{print n+0}')
        rs_from=$(_devloop_getpath "$rsj" amended_from)
        rs_line="review stamp: ${rs_passes}, blockers_open $(_devloop_getpath "$rsj" blockers_open), important_open $(_devloop_getpath "$rsj" important_open), accepted ${rs_acc}"
        [ -n "$rs_from" ] && rs_line="${rs_line}, amended from $(printf '%s' "$rs_from" | cut -c1-7)"
        checks_extra="${rs_line}${checks_extra:+; $checks_extra}"
        [ -n "$checks_extra" ] && checks_extra="; $checks_extra"
    else
        [ -n "$checks_extra" ] && checks_extra="; $checks_extra"
    fi
    # findings
    findings=0; findings_summary="none"
    if [ -f "$catch_log" ]; then
        frows=$(grep -F "\"card\":\"$card\"" "$catch_log" 2>/dev/null || true)
        if [ -n "$frows" ]; then
            findings=$(printf '%s\n' "$frows" | grep -c . || true)
            findings_summary=$(printf '%s\n' "$frows" | sed -n 's/.*"catch_type":"\([^"]*\)","severity":"\([^"]*\)","rounds":\([0-9]*\).*/\1\/\2\/r\3/p' | paste -sd, - 2>/dev/null)
        fi
    fi
    # approvals: the sample decision (H is human-gated already)
    # shellcheck disable=SC2046 # word-split on purpose: the helper prints space-separated fields
    set -- $(_rc_sample_decide "$card" "$head_sha" "$tier")
    sampled="${1:-false}"; sample_rate="${2:-0}"; sample_roll="${3:-0}"
    # cost
    tokens=0; tool_uses=0; duration_ms=0; escalations=0
    if [ -f "$spend_log" ]; then
        # shellcheck disable=SC2046 # word-split on purpose: the helper prints space-separated fields
        set -- $(grep -F "\"card\":\"$card\"" "$spend_log" 2>/dev/null | awk '
            { t=0; u=0; d=0
              if (match($0, /"tokens":[0-9]+/)) t=substr($0, RSTART+9, RLENGTH-9)
              if (match($0, /"tool_uses":[0-9]+/)) u=substr($0, RSTART+12, RLENGTH-12)
              if (match($0, /"duration_ms":[0-9]+/)) d=substr($0, RSTART+14, RLENGTH-14)
              T+=t; U+=u; D+=d }
            END { printf "%d %d %d\n", T, U, D }')
        tokens="${1:-0}"; tool_uses="${2:-0}"; duration_ms="${3:-0}"
    fi
    [ -f "$esc_log" ] && escalations=$(grep -cF "\"card\":\"$card\"" "$esc_log" 2>/dev/null || true)
    case "$escalations" in ''|*[!0-9]*) escalations=0 ;; esac
    streams="model-spend,review-catches,loop-telemetry,escalations,pr-checks"

    json=$(printf '{"ts":%s,"card":%s,"title":%s,"pr":%s,"branch":%s,"base_sha":%s,"head_sha":%s,"plugin_version":%s,"author":%s,"session":%s,"reviewers":%s,"approver":%s,"files":%s,"lines":%s,"changed":%s,"tier":%s,"planned":%s,"cap":%s,"merge":%s,"reasons":%s,"stamp":%s,"test_pass":%s,"test_fail":%s,"lint":%s,"checks_extra":%s,"findings":%s,"findings_summary":%s,"sampled":%s,"sample_rate":%s,"sample_roll":%s,"branch_protection":%s,"rollback":%s,"rollback_verified":%s,"tokens":%s,"tool_uses":%s,"duration_ms":%s,"escalations":%s,"streams":%s}' \
        "$(_rc_json_str "$(_rc_now)")" "$(_rc_json_str "$card")" "$(_rc_json_str "$title")" "$(_rc_int "$pr")" "$(_rc_json_str "$branch")" \
        "$(_rc_json_str "$base_sha")" "$(_rc_json_str "$head_sha")" "$(_rc_json_str "$pv")" \
        "$(_rc_json_str "$author")" "$(_rc_json_str "$session")" "$(_rc_json_str "$reviewers")" "$(_rc_json_str "$approver")" \
        "$(_rc_int "$files")" "$(_rc_int "$lines")" "$(_rc_json_str "$changed")" \
        "$(_rc_json_str "$tier")" "$(_rc_json_str "$planned")" "$(_rc_json_str "$cap")" "$(_rc_json_str "$merge")" "$(_rc_json_str "$reasons")" \
        "$(_rc_json_str "$stamp")" "$(_rc_int "$test_pass")" "$(_rc_int "$test_fail")" "$(_rc_json_str "$lint")" "$(_rc_json_str "$checks_extra")" \
        "$(_rc_int "$findings")" "$(_rc_json_str "$findings_summary")" \
        "$sampled" "$(_rc_int "$sample_rate")" "$(_rc_int "$sample_roll")" "$(_rc_json_str "unknown (not visible to the plugin; readiness G4 probes it)")" \
        "$(_rc_json_str "git revert of the squash-merge commit")" "$(_rc_json_str "false")" \
        "$(_rc_int "$tokens")" "$(_rc_int "$tool_uses")" "$(_rc_int "$duration_ms")" "$(_rc_int "$escalations")" "$(_rc_json_str "$streams")")

    if _rc_writable; then
        mkdir -p "$rdir" 2>/dev/null || true
        out=$(_rc_receipt_path "$card" "$head_sha")
        printf '%s\n' "$json" > "$out" 2>/dev/null || out=""
        _rc_render_md "$json" > "${out%.json}.md" 2>/dev/null || true
    else
        out=""
    fi
    if [ "$md" -eq 1 ]; then
        _rc_render_md "$json"
    elif [ -n "$out" ]; then
        printf '%s\n' "$out"
    else
        echo "receipt: .claude/.receipts/ is not gitignored here (run /maxine-agents:init) -- receipt not persisted; use --md to print it" >&2
        _rc_render_md "$json"
    fi
    exit 0
    ;;
# sample: deterministic, so neither the agent nor the reviewer picks: git hash-object over "<card>:<head-sha>:<utc-day>" mod 100 <
# risk.sampleRate.<T>; the receipt records the decision. Limitation: the head sha is agent-produced, so a determined agent could grind
# commits to dodge a sample; the receipt (many amends, same day) would show it, and a CI-side sampler can take this job over later
# without changing the contract.
attach)
    card="${1:-}"; pr="${2:-}"
    [ -n "$card" ] && [ -n "$pr" ] || die "attach <card> <pr>"
    command -v gh >/dev/null 2>&1 || { echo "receipt: attach skipped (gh absent)"; exit 0; }
    latest=$(_rc_latest_receipt "$card")
    [ -n "$latest" ] && [ -f "${latest%.json}.md" ] || { echo "receipt: attach skipped (no receipt for $card -- run build first)"; exit 0; }
    # pin the CODE repo (origin's owner/repo). On a fork gh's default is
    # the PARENT; with no slug (no/odd origin) keep gh's own resolution.
    rc_slug=$(devloop_origin_slug "$root" 2>/dev/null || true)
    if rc_err=$(cd "$root" && gh pr comment "$pr" ${rc_slug:+-R "$rc_slug"} --body-file "${latest%.json}.md" 2>&1 >/dev/null); then
        echo "receipt: attached to PR #$pr ($latest)"
    else
        rc_first=$(printf '%s\n' "$rc_err" | sed -n '1p')
        [ -n "$rc_first" ] || rc_first="(gh printed nothing)"
        rc_where="$rc_slug"
        [ -n "$rc_where" ] || rc_where="the gh default repo"
        echo "receipt: attach to PR #$pr in $rc_where failed: $rc_first -- receipt kept at $latest" >&2
    fi
    exit 0
    ;;
# file-sample: file SAMPLE-<card>, a human-review card gated `manual:<owner>` (risk.sampleOwner, else pullMode.owner, else the literal
# "owner"), so no agent ever pulls it as work; slug-id mode makes re-filing a no-op. The owner reviews the merged PR against its
# receipt and clears the gate (`kanban.sh gate-clear SAMPLE-<card>`) or files friction. Best-effort.
sample)
    card="${1:-}"; [ -n "$card" ] || die "sample <card> [--head <ref>] [--tier <T>]"
    shift
    head=""; tier=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --head) head="${2:-}"; shift 2 ;;
            --tier) tier="${2:-}"; shift 2 ;;
            *) die "sample: unknown argument '$1'" ;;
        esac
    done
    head_sha=$(_rc_head_sha "${head:-HEAD}")
    if [ -z "$tier" ]; then
        latest=$(_rc_latest_receipt "$card")
        [ -n "$latest" ] && tier=$(_rc_jfield "$(cat "$latest")" tier)
        [ -n "$tier" ] || tier=$(_rc_jfield "$(cd "$root" && "$_rc_dir/risk-tier.sh" classify --head "$head_sha" --json 2>/dev/null)" tier)
        [ -n "$tier" ] || tier=L
    fi
    # shellcheck disable=SC2046 # word-split on purpose: the helper prints space-separated fields
    set -- $(_rc_sample_decide "$card" "$head_sha" "$tier")
    echo "sample: $card tier=$tier sampled=$1 (rate ${2}%, roll $3)"
    [ "$1" = "true" ] && exit 0
    exit 1
    ;;
file-sample)
    card="${1:-}"; pr="${2:-}"
    [ -n "$card" ] && [ -n "$pr" ] || die "file-sample <card> <pr>"
    owner=$(devloop_config risk.sampleOwner 2>/dev/null) || owner=""
    [ -n "$owner" ] || owner=$(devloop_config pullMode.owner 2>/dev/null) || owner=""
    [ -n "$owner" ] || owner="owner"
    latest=$(_rc_latest_receipt "$card")
    scratch=$(mktemp "${TMPDIR:-/tmp}/SAMPLE.XXXXXX" 2>/dev/null) || die "file-sample: cannot create a private temp file (mktemp)"
    {
        echo '---'
        echo "epic: review-sample"
        echo "depends_on: []"
        echo "gate: \"manual:${owner}\""
        echo "requires: []"
        echo "model: opus"
        echo "kind: chore"
        echo "type: sample"
        echo '---'
        echo
        echo "# SAMPLE-${card} -- human review of an automated approval (PR #${pr})"
        echo
        echo "**Type:** review sample (owner-gated; NOT implementer work)"
        echo
        echo "The loop merged \`${card}\` (PR #${pr}) on its own authority and the platform-selected"
        echo "sample picked it for a human look (FSD audit row 8: a risk-weighted sample of"
        echo "automated approvals is human-reviewed, forever). Review the PR against its receipt"
        echo "(the receipt comment on the PR${latest:+; local copy: \`$latest\`}). The question is a"
        echo "DECISION, not a code read: would you have approved this? If yes, clear the gate:"
        echo "\`kanban.sh gate-clear SAMPLE-${card}\` and move it to done. If no, file the miss as"
        echo "friction (\`/maxine-agents:friction --kind owner-correction\`) so the reviewer, the tier"
        echo "lists or the brief get fixed -- a disagreement here is the signal the whole loop"
        echo "exists to catch."
        echo
        echo "## Acceptance criteria"
        echo "- [ ] A human read the receipt and the diff of PR #${pr}"
        echo "- [ ] Verdict recorded: agree / disagree (+ friction card id when disagree)"
        echo
        echo "## Notes"
        echo "Filed by \`scripts/receipt.sh file-sample\`; gated \`manual:${owner}\` so no agent pulls it."
    } > "$scratch"
    if (cd "$root" && "$_rc_dir/file-card.sh" --id "SAMPLE-${card}" --file "$scratch" --kebab "review-sample" --origin review-sample) >/dev/null 2>&1; then
        echo "receipt: filed SAMPLE-${card} (gated manual:${owner})"
    else
        echo "receipt: could not file SAMPLE-${card} (already filed, or the kanban plane is unreachable) -- the receipt still records sampled=true" >&2
    fi
    rm -f "$scratch"
    exit 0
    ;;
# digest: one line per receipt since the cutoff (default 1 day): card, tier, merge mode, sampled, checks, pr; the switching-point
# report for an unattended run; always exit 0.
digest)
    since=""; days=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --since) since="${2:-}"; shift 2 ;;
            --days) days="${2:-}"; shift 2 ;;
            *) die "digest [--since ISO8601 | --days N]" ;;
        esac
    done
    if [ -z "$since" ]; then
        case "$days" in ''|*[!0-9]*) days=1 ;; esac
        since=$(date -u -d "-${days} days" +%FT%TZ 2>/dev/null || date -u -v "-${days}d" +%FT%TZ 2>/dev/null || echo "1970-01-01T00:00:00Z")
    fi
    n=0; auto=0; human=0; sampled=0; failed=0
    for f in "$rdir"/*.json; do
        [ -f "$f" ] || continue
        j=$(cat "$f")
        ts=$(_rc_jfield "$j" ts)
        [ "$ts" \< "$since" ] && continue
        n=$((n + 1))
        m=$(_rc_jfield "$j" merge); s=$(_rc_jfield "$j" sampled)
        [ "$m" = "human" ] && human=$((human + 1)) || auto=$((auto + 1))
        [ "$s" = "true" ] && sampled=$((sampled + 1))
        tf=$(_rc_jnum "$j" test_fail); [ "${tf:-0}" -gt 0 ] && failed=$((failed + 1))
        printf '%s  %-12s tier=%s merge=%-5s sampled=%-5s stamp=%s tests=%s/%s findings=%s pr=%s\n' \
            "$ts" "$(_rc_jfield "$j" card)" "$(_rc_jfield "$j" tier)" "$m" "$s" "$(_rc_jfield "$j" stamp)" \
            "$(_rc_jnum "$j" test_pass)" "$(_rc_jnum "$j" test_fail)" "$(_rc_jnum "$j" findings)" "$(_rc_jnum "$j" pr)"
    done
    echo "digest: $n receipt(s) since $since -- $auto auto-merged, $human held for a human, $sampled sampled for review, $failed with failing test runs"
    exit 0
    ;;
*)
    die "unknown command '$cmd' (want build|attach|sample|file-sample|digest)"
    ;;
esac
