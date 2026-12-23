#!/bin/bash
# scripts/file-friction.sh -- the `/friction` command's engine: files ONE prevention card via file-card.sh
# AND logs the intervention (.claude/.interventions.jsonl via model-telemetry.sh log_intervention, carded:true
# plus the minted id). The log act runs only when the card filed; on failure it exits non-zero, appends nothing.
# Usage: file-friction.sh --desc "<one-line description>" [--kind owner-correction|post-block-workaround|manual-surgery|other]
#   [--prefix PREFIX] [--epic EPIC] [--requires "label1 label2"] [--model haiku|sonnet|opus]
#   [--source files|issues|refs] [--scope repo|plugin-candidate]
# Defaults: --kind other, --prefix FIX, --epic inner-loop-optimization, --requires "", --model sonnet, --scope repo.
# --scope: "would this card make sense unchanged in a repo sharing none of this source?" repo is an ordinary
# local card; plugin-candidate marks it for promotion to the plugin repo.
# Selftest: tests/check-file-friction.sh
set -eu

script_dir="$(cd "$(dirname "$0")" && pwd)"

die()  { printf 'file-friction: %s\n' "$*" >&2; exit 1; }
info() { printf 'file-friction: %s\n' "$*"; }

usage() {
    cat >&2 <<'USAGE'
Usage:
  file-friction.sh --desc "one-line description" [--kind KIND] [--prefix PREFIX]
                    [--epic EPIC] [--requires "label1 label2"] [--model MODEL]
                    [--source files|issues|refs] [--scope repo|plugin-candidate]

  KIND    owner-correction | post-block-workaround | manual-surgery | other
          (default: other)
  PREFIX  numeric-suffix card prefix (default: FIX)
  EPIC    card epic (default: inner-loop-optimization)
  SCOPE   repo | plugin-candidate (default: repo) -- the portability litmus
USAGE
    exit 1
}

desc=""
kind="other"
prefix="FIX"
epic="inner-loop-optimization"
requires=""
model="sonnet"
source_arg=""
scope="repo"
repo_root_arg=""

while [ $# -gt 0 ]; do
    case "$1" in
        --desc)      [ -n "${2:-}" ] || die "--desc needs a value"; desc="$2"; shift 2 ;;
        --kind)      [ -n "${2:-}" ] || die "--kind needs a value"; kind="$2"; shift 2 ;;
        --prefix)    [ -n "${2:-}" ] || die "--prefix needs a value"; prefix="$2"; shift 2 ;;
        --epic)      [ -n "${2:-}" ] || die "--epic needs a value"; epic="$2"; shift 2 ;;
        --requires)  requires="${2:-}"; shift 2 ;;
        --model)     [ -n "${2:-}" ] || die "--model needs a value"; model="$2"; shift 2 ;;
        --source)    [ -n "${2:-}" ] || die "--source needs files|issues"; source_arg="--source=$2"; shift 2 ;;
        --source=*)  source_arg="$1"; shift ;;
        --scope)     [ -n "${2:-}" ] || die "--scope needs repo|plugin-candidate"; scope="$2"; shift 2 ;;
        --repo-root) [ -n "${2:-}" ] || die "--repo-root needs a path"; repo_root_arg="$2"; shift 2 ;;
        -h|--help)   usage ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$desc" ] || usage

case "$kind" in
    owner-correction|post-block-workaround|manual-surgery|other) ;;
    *) die "--kind must be one of owner-correction|post-block-workaround|manual-surgery|other (got: $kind)" ;;
esac

case "$scope" in
    repo|plugin-candidate) ;;
    *) die "--scope must be repo or plugin-candidate (got: $scope)" ;;
esac

# -- format requires as a YAML list (space-separated labels -> [a, b]) ------
requires_yaml=""
if [ -n "$requires" ]; then
    requires_yaml=$(printf '%s' "$requires" | tr -s ' ' ',' | sed -E 's/^,|,$//g' | sed 's/,/, /g')
fi

# -- derive a short title from the description (truncate; strip trailing
#    punctuation so "# Title." doesn't read oddly) --------------------------
title=$(printf '%s' "$desc" | sed -E 's/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//')
title="${title:0:80}"
title="${title%.}"
[ -n "$title" ] || die "--desc produced an empty title"

# -- author the card to a scratch path outside the repo ----------------------
tmp_dir=$(mktemp -d -t file-friction-XXXXXX)
trap 'rm -rf "$tmp_dir"' EXIT
card_file="$tmp_dir/card.md"

scope_fm_line=""
[ "$scope" = "plugin-candidate" ] && scope_fm_line="scope: plugin-candidate"

{
    echo '---'
    echo "epic: ${epic}"
    echo 'depends_on: []'
    echo 'gate: ""'
    echo "requires: [${requires_yaml}]"
    echo "model: ${model}"
    echo 'kind: harness'
    [ -n "$scope_fm_line" ] && echo "$scope_fm_line"
    echo '---'
    echo
    echo "# ${title}"
    echo
    echo "**Type:** prevention (filed via \`/friction\`, two-act discipline)"
    echo "**Intervention kind:** ${kind}"
    if [ "$scope" = "plugin-candidate" ]; then
        echo "**Scope:** plugin-candidate -- looks generic enough to belong in the"
        echo "shared plugin rather than staying repo-local; flagged for the next"
        echo "candidate-sweep review."
    fi
    echo
    echo "## What happened"
    echo "${desc}"
    echo
    echo "## Goal"
    echo "Prevent this class of manual intervention from recurring -- make the"
    echo "correct behavior the mechanical default (nudge + easy compliance +"
    echo "measurement), not something that depends on remembering a lesson."
    echo
    echo "## Acceptance criteria"
    echo "- [ ] The intervention described above cannot recur silently (a guard,"
    echo "      a hook nudge, a template change, or a doc fix that closes the gap)."
    echo "- [ ] The appropriate gate for the change is green."
    echo
    echo "## Notes"
    echo "Filed by \`scripts/file-friction.sh\`. Logged to"
    echo "\`.claude/.interventions.jsonl\` as the second of the two standing acts."
} > "$card_file"

# -- Act 1: file the prevention card via file-card.sh ------------------------
file_card_out=""
if [ -n "$source_arg" ]; then
    file_card_out=$("$script_dir/file-card.sh" --prefix "$prefix" --file "$card_file" --origin friction "$source_arg")
else
    file_card_out=$("$script_dir/file-card.sh" --prefix "$prefix" --file "$card_file" --origin friction)
fi
printf '%s\n' "$file_card_out"

card_id=$(printf '%s' "$file_card_out" | grep -oE "${prefix}[0-9]+" | head -1)
[ -n "$card_id" ] || die "file-card.sh succeeded but no ${prefix}<N> id could be parsed from its output"

# -- candidate:plugin label (issues mode only, best-effort) ------------------
# Detected from file-card.sh's own OUTPUT (not re-derived via
# _kanban_effective_source): file-card.sh may auto-degrade issues -> files
# (gh absent) even when --source issues was requested, and the label step
# must never disagree with what actually happened.
if [ "$scope" = "plugin-candidate" ] && printf '%s' "$file_card_out" | grep -q 'as a GitHub Issue'; then
    # shellcheck source=/dev/null
    . "$script_dir/kanban-lib.sh"
    # shellcheck source=/dev/null
    . "$script_dir/kanban-issues-lib.sh"
    label_num=""
    label_num=$(_issues_number_for_id "$card_id" 2>/dev/null) || label_num=""
    label_repo=""
    label_repo=$(_kanban_issues_repo 2>/dev/null) || label_repo=""
    if [ -n "$label_num" ] && [ -n "$label_repo" ]; then
        _issues_ensure_labels "candidate:plugin"
        if gh issue edit "$label_num" -R "$label_repo" --add-label "candidate:plugin" >/dev/null 2>&1; then
            info "added candidate:plugin label to #${label_num}"
        else
            info "warning -- could not add the candidate:plugin label to #${label_num} (non-fatal, card is already filed)"
        fi
    else
        info "warning -- could not resolve the Issue number/repo to add the candidate:plugin label (non-fatal, card is already filed)"
    fi
fi

# -- Act 2: log the intervention (carded: true, the minted id, scope) -------
# The intervention row belongs to the repo the friction is ABOUT. Ambient
# runs (no --repo-root) keep model-telemetry's own cwd-anchored resolution;
# a cross-repo filing (KANBAN_ISSUES_REPO pointing elsewhere while cwd sits
# in another repo) must pass --repo-root so the JSONL lands in the target
# repo's ledger, not the caller's.
if [ -n "${repo_root_arg:-}" ]; then
    [ -d "$repo_root_arg/.claude" ] || mkdir -p "$repo_root_arg/.claude"
    export INTERVENTIONS_LOG="$repo_root_arg/.claude/.interventions.jsonl"
fi
# shellcheck source=/dev/null
. "$script_dir/model-telemetry.sh"
if [ "$scope" = "plugin-candidate" ]; then
    log_intervention "$kind" "$desc" true "$card_id" "$scope"
else
    log_intervention "$kind" "$desc" true "$card_id"
fi

info "filed ${card_id} and logged intervention (kind: ${kind}, scope: ${scope})"
