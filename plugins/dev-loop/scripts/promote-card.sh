#!/bin/bash
# scripts/promote-card.sh -- promote a consumer repo's local candidate:plugin-labeled Issue into a real card on the
# plugin (target) repo, with provenance + a cross-repo dedup guard (docs/plans/dev-loop-plugin.md, "3. Promotion").
# Usage: promote-card.sh <LOCAL-ID> [--file <generalized.md>] [--to owner/repo] [--force]
#   LOCAL-ID the consumer's own card id (its Issue's id:<LOCAL-ID> label); must carry candidate:plugin unless --force.
#   --file   the GENERALIZED card body (omitted => a verbatim copy of the Issue body).  --to  the target owner/repo, overriding promotion.repo; neither set => stop.
# Dedup: search the TARGET repo (open + closed) for a body with a `Promoted-From: <consumer>#<n> ` line for THIS source, or a
# title that normalizes (lowercase, non-alnum runs to one space, trimmed) to the same string. A match => comment "also observed
# in <consumer>#<n>" + label origin:<consumer-short> on it, no new issue; no match => file via file-card.sh (KANBAN_ISSUES_REPO /
# CLAIM_GH_REPO scoped to that one call) + that label. EITHER WAY the consumer Issue gets a back-link comment, candidate:plugin
# is swapped for state:promoted and it is closed (a deduped card is still a confirmed recurrence, not a no-op).
# Two repos, one process: gh calls pass -R explicitly (_pc_issue_* wrappers); only the create path's file-card.sh call is
# env-scoped. gh output is read only via gh's own --jq. Exit 3: repo not opted in, checked before any tracker access.
set -eu

script_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$script_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$script_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$script_dir/../lib/normalize-title.sh"

die()  { printf 'promote-card: %s\n' "$*" >&2; exit 1; }
info() { printf 'promote-card: %s\n' "$*"; }

usage() {
    cat >&2 <<'USAGE'
Usage: promote-card.sh <LOCAL-ID> [--file <generalized.md>] [--to owner/repo] [--force]
USAGE
    exit 1
}

# ── argument parsing (bash-3.2-safe positional collection, claim-card.sh's idiom) ──
file_arg=""
to_arg=""
force=0
positional=()
while [ $# -gt 0 ]; do
    case "$1" in
        --file)   [ -n "${2:-}" ] || die "--file needs a path"; file_arg="$2"; shift 2 ;;
        --file=*) file_arg="${1#--file=}"; shift ;;
        --to)     [ -n "${2:-}" ] || die "--to needs owner/repo"; to_arg="$2"; shift 2 ;;
        --to=*)   to_arg="${1#--to=}"; shift ;;
        --force)  force=1; shift ;;
        -h|--help) usage ;;
        --*) die "unknown flag: $1" ;;
        *) positional+=("$1"); shift ;;
    esac
done
set -- "${positional[@]+"${positional[@]}"}"
local_id="${1:-}"
[ -n "$local_id" ] || usage
_kanban_require_optin

if [ -n "$file_arg" ]; then
    [ -f "$file_arg" ] || die "--file not found: $file_arg"
fi

# ── small explicit-repo gh wrappers (see header: this script never leans
# on kanban-issues-lib.sh's ambient-env repo resolution for cross-repo
# calls -- both repos are live in the same process) ────────────────────────
_pc_issue_view() {  # <repo> <num> <jq-expr>
    _issues_rest_view "$1" "$2" "$3" 2>/dev/null
}
# _pc_issue_edit/_pc_issue_comment/_pc_issue_close -- "best-effort notices": these are secondary bookkeeping mutations (a
# comment, a label swap, a close) run AFTER the primary mutation (the
# promoted card's own filing, already confirmed) has succeeded -- a
# failure here must not blow up an otherwise-successful promotion, but
# must not be silently invisible either. Each ALWAYS returns 0; a failure
# prints one stderr-bound notice via info() naming what failed and gh's
# own error text.
_pc_issue_edit() {  # <repo> <num> [gh issue edit flags...]
    local repo="$1" num="$2" out
    shift 2
    out=$(gh issue edit "$num" -R "$repo" "$@" 2>&1) \
        || info "warning -- gh issue edit ${repo}#${num} failed (non-fatal): ${out}"
    return 0
}
_pc_issue_comment() {  # <repo> <num> <body>
    local repo="$1" num="$2" body="$3" out
    out=$(gh issue comment "$num" -R "$repo" --body "$body" 2>&1) \
        || info "warning -- gh issue comment ${repo}#${num} failed (non-fatal): ${out}"
    return 0
}
_pc_issue_close() {  # <repo> <num>
    local repo="$1" num="$2" out
    out=$(gh issue close "$num" -R "$repo" 2>&1) \
        || info "warning -- gh issue close ${repo}#${num} failed (non-fatal): ${out}"
    return 0
}
_pc_ensure_label() {  # <repo> <label> -- idempotent label creation, same
    # silent-best-effort contract as kanban-issues-lib.sh's own
    # _issues_ensure_labels (the create/edit call that follows is what
    # actually gets reported on).
    gh label create "$2" -R "$1" --color ededed --force >/dev/null 2>&1 || true
}
# The normalizer lives in lib/normalize-title.sh so the
# promotion dedup guard and kanban-groom.sh's duplicate detection share
# ONE definition of "the same title". This wrapper keeps every existing
# call site (and the --jq expression built from its output) unchanged.
_pc_normalize_title() {
    devloop_normalize_title "$1"
}

# ── resolve the consumer repo + the LOCAL-ID's Issue ────────────────────────
consumer_repo=$(_kanban_issues_repo) || die "cannot resolve the consumer repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)"
command -v gh >/dev/null 2>&1 || die "gh is required (Issues-plane promotion has no files-mode fallback)"

num=$(_issues_number_for_id "$local_id") || die "issue lookup failed for ${local_id} in ${consumer_repo}"
[ -n "$num" ] || die "no Issue found for id:${local_id} in ${consumer_repo}"

consumer_title=$(_pc_issue_view "$consumer_repo" "$num" '.title')
consumer_body=$(_pc_issue_view "$consumer_repo" "$num" '.body')
consumer_labels_csv=$(_pc_issue_view "$consumer_repo" "$num" '[.labels[].name] | join(",")')

case ",${consumer_labels_csv}," in
    *,candidate:plugin,*) ;;
    *)
        [ "$force" -eq 1 ] || die "refusing to promote ${local_id} (#${num}) -- missing the candidate:plugin label (pass --force to override)"
        ;;
esac

epic=$(_issues_label_value "$consumer_labels_csv" epic | head -1)
[ -n "$epic" ] || epic="promoted"
model=$(_issues_label_value "$consumer_labels_csv" model | head -1)
[ -n "$model" ] || model="sonnet"
requires_yaml=$(_issues_label_value "$consumer_labels_csv" requires | paste -sd, - 2>/dev/null || true)

# ── resolve the target repo ─────────────────────────────────────────────────
target_repo=""
if [ -n "$to_arg" ]; then
    target_repo="$to_arg"
else
    target_repo=$(devloop_config promotion.repo 2>/dev/null) || target_repo=""
fi
[ -n "$target_repo" ] || die "cannot resolve a promotion target -- pass --to owner/repo or set promotion.repo"

promo_prefix=$(devloop_config promotion.prefix FIX) || promo_prefix="FIX"
# The prefix reaches a claim ref path, a temp path and a regex, so only a plain card prefix is accepted.
case "$promo_prefix" in
    ([ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) ;;
    (*) die "promotion.prefix '${promo_prefix}' is not a card prefix ([A-Z][A-Z0-9]*)" ;;
esac
case "$promo_prefix" in
    (*[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]*) die "promotion.prefix '${promo_prefix}' is not a card prefix ([A-Z][A-Z0-9]*)" ;;
esac

# ── compose the promoted body: --file content, else verbatim consumer copy ──
if [ -n "$file_arg" ]; then
    raw_body=$(cat "$file_arg")
else
    raw_body="$consumer_body"
fi
extracted_title=$(printf '%s\n' "$raw_body" | awk '/^# /{sub(/^# /,""); print; exit}')
if [ -n "$extracted_title" ]; then
    promoted_title="$extracted_title"
    body_with_heading="$raw_body"
else
    promoted_title="$consumer_title"
    body_with_heading="# ${promoted_title}

${raw_body}"
fi
[ -n "$promoted_title" ] || die "could not derive a title for the promoted card (empty --file content and empty consumer title)"

promoted_on=$(date -u +%F)
provenance="Promoted-From: ${consumer_repo}#${num} (${local_id}) on ${promoted_on}"
full_body="${body_with_heading}

---
${provenance}"

ntitle=$(_pc_normalize_title "$promoted_title")
needle="Promoted-From: ${consumer_repo}#${num} "

# ── dedup guard: search the target repo ─────────────────────────────────────
# A genuine SEARCH FAILURE (network/gh-auth/repo-unresolvable) is distinct
# from "search succeeded, zero matches" -- and must NOT silently degrade to
# "no match" (that would risk minting a real duplicate Issue on a transient
# hiccup). rc 1 = the search itself failed; the caller dies rather than
# proceeding to create.
_pc_dedup_search() {
    # SAME-REPO promotions (promoting into the repo's own tracker, or a
    # sandboxed run redirecting --to the consumer repo) must exclude the
    # SOURCE issue itself: its title trivially normalizes to the promoted
    # title, so without the exclusion the dedup self-matches and the create
    # path is unreachable (the guard would "find" the very card being promoted).
    local target="$1" needle_esc ntitle_esc self_excl expr result
    needle_esc=$(printf '%s' "$needle" | sed 's/\\/\\\\/g; s/"/\\"/g')
    ntitle_esc=$(printf '%s' "$ntitle" | sed 's/\\/\\\\/g; s/"/\\"/g')
    self_excl=""
    [ "$target" = "$consumer_repo" ] && self_excl=".number != ${num} and "
    # a STREAMING expression (one number per match), first line taken here: the REST transport
    # (_issues_rest_list) pages a --limit above 100 and runs the expression per row
    expr='select( '"${self_excl}"'(((.body // "") | contains("'"${needle_esc}"'")) or (((.title // "") | ascii_downcase | gsub("[^a-z0-9]+";" ") | gsub("^ +| +$";"")) == "'"${ntitle_esc}"'")) ) | .number'
    result=$(_issues_rest_list "$target" all "" 200 "$expr" partial 2>/dev/null) || [ "$?" -eq 3 ] || return 1   # 3: the page cap (best effort, the rows read are used)
    printf '%s\n' "$result" | sed -n '1p'
}

match_num=$(_pc_dedup_search "$target_repo") \
    || die "dedup search against ${target_repo} failed (gh error or unreachable) -- refusing to risk creating a duplicate; check network/gh auth and retry"
consumer_short="${consumer_repo##*/}"
target_num=""
target_id_for_backlink=""

if [ -n "$match_num" ]; then
    info "dedup: ${target_repo}#${match_num} already covers this -- commenting + labeling instead of creating"
    _pc_issue_comment "$target_repo" "$match_num" "also observed in ${consumer_repo}#${num}"
    _pc_ensure_label "$target_repo" "origin:${consumer_short}"
    _pc_issue_edit "$target_repo" "$match_num" --add-label "origin:${consumer_short}"
    target_num="$match_num"
    target_id_for_backlink="${target_repo}#${match_num}"
else
    tmp_dir=$(mktemp -d -t promote-card-XXXXXX)
    trap 'rm -rf "$tmp_dir"' EXIT
    card_file="$tmp_dir/card.md"
    {
        echo '---'
        echo "epic: ${epic}"
        echo 'depends_on: []'
        echo 'gate: ""'
        echo "requires: [${requires_yaml}]"
        echo "model: ${model}"
        echo 'kind: harness'
        echo '---'
        echo
        printf '%s\n' "$full_body"
    } > "$card_file"

    file_card_rc=0
    file_card_out=$(KANBAN_ISSUES_REPO="$target_repo" CLAIM_GH_REPO="$target_repo" \
        "$script_dir/file-card.sh" --prefix "$promo_prefix" --file "$card_file" --source issues) || file_card_rc=$?
    # exit 3 is the opt-in refusal; file-card.sh already printed its one line on stderr
    [ "$file_card_rc" -ne 3 ] || exit 3
    [ "$file_card_rc" -eq 0 ] || die "file-card.sh failed to file the promoted card against ${target_repo}"
    printf '%s\n' "$file_card_out"

    new_id=$(printf '%s' "$file_card_out" | grep -oE "${promo_prefix}[0-9]+" | head -1)
    [ -n "$new_id" ] || die "file-card.sh succeeded but no ${promo_prefix}<N> id could be parsed from its output"

    new_num=$(KANBAN_ISSUES_REPO="$target_repo" _issues_number_for_id "$new_id") \
        || die "promoted card ${new_id} was filed but its Issue number could not be resolved in ${target_repo}"
    [ -n "$new_num" ] || die "promoted card ${new_id} was filed but has no visible Issue in ${target_repo} yet"

    _pc_ensure_label "$target_repo" "origin:${consumer_short}"
    _pc_issue_edit "$target_repo" "$new_num" --add-label "origin:${consumer_short}"
    target_num="$new_num"
    target_id_for_backlink="${target_repo}#${new_num} (${new_id})"

    rm -rf "$tmp_dir"
    trap - EXIT
fi

# ── back-link + terminal state on the consumer Issue (both paths) ──────────
_pc_issue_comment "$consumer_repo" "$num" "Promoted to ${target_id_for_backlink}."
_pc_ensure_label "$consumer_repo" "state:promoted"
_pc_issue_edit "$consumer_repo" "$num" --add-label "state:promoted" --remove-label "candidate:plugin"
_pc_issue_close "$consumer_repo" "$num"

info "promoted ${local_id} (${consumer_repo}#${num}) -> ${target_repo}#${target_num}"
