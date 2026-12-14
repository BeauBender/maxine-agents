#!/bin/bash
# scripts/kanban-recovery.sh -- capability-aware kanban recovery flows for a heterogeneous agent fleet.
#   kanban-recovery.sh handoff <id> [--branch B] [--add-requires "l1 l2"] [--note "..."] [--source=files|issues|refs]
#     The agent found MID-FLIGHT it cannot finish <id> (a hidden capability requirement surfaced). It: 1. pushes the current dev
#     branch (preserve WIP; no PR; a CODE branch, so in EITHER source mode); 2. files HANDOFF-<id>, linking branch+sha and carrying
#     the original `requires:` PLUS the new label(s) so the next puller is filtered correctly; 3. resolves the original card -> done
#     with a "superseded by HANDOFF-<id>" note; 4. releases the claim on <id>. Requires a clean working tree (commit the WIP first).
#   kanban-recovery.sh verify-card <id> --requires "l1 l2" [--suites "s1 s2"] [--note "..."] [--source=files|issues|refs]
#     A lower-tier agent merged <id> but could not run the higher-tier verification: files VERIFY-<id> (requires: the higher labels, depends_on: [<id>]).
# Both take the same --source= seam as kanban.sh (KANBAN_SOURCE, kanban.source; see kanban-lib.sh::_kanban_effective_source).
# HANDOFF-/VERIFY- land via `kanban.sh stage`; handoff resolves the original card with issues_append_body_note + issues_set_state (issues)
# or a local note then `kanban.sh move <id> done` (files). A gh failure in issues mode is LOUD (die, non-zero): a silent swallow would strand the recovery.
set -eu

_kr_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_kr_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_kr_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_kr_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$_kr_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_kr_dir/kanban-refs-lib.sh"

die() { echo "kanban-recovery: $*" >&2; exit 1; }

# Same worktree pin as kanban.sh: a recovery running inside a linked
# worktree must resolve cards + land its kanban.sh sub-calls against THAT
# worktree's checked-out branch, not silently fall back to the main
# checkout (_kanban_repo_root's default without this pin). An externally-set
# KANBAN_ROOT (tests) is respected.
export KANBAN_ROOT="${KANBAN_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
ROOT=$(_kanban_repo_root) || die "not inside a git repo"

sub="${1:-}"; shift || true
[ -n "$sub" ] || die "usage: kanban-recovery.sh {handoff|verify-card} <id> [opts] [--source=files|issues|refs]"

id=""; branch=""; add_requires=""; req_set=""; suites=""; note=""; source_arg=""
while [ $# -gt 0 ]; do
    case "$1" in
        --branch)        branch="$2"; shift 2 ;;
        --add-requires)  add_requires="$2"; shift 2 ;;
        --requires)      req_set="$2"; shift 2 ;;
        --suites)        suites="$2"; shift 2 ;;
        --note)          note="$2"; shift 2 ;;
        --source=*)      source_arg="$1"; shift ;;
        --*)             die "unknown option '$1'" ;;
        *)               [ -z "$id" ] && id="$1" || die "unexpected arg '$1'"; shift ;;
    esac
done
[ -n "$id" ] || die "$sub requires a card id"
# The id names the scratch card's basename (HANDOFF-<id>.md / VERIFY-<id>.md): a path separator or a
# dot-only id would escape the private scratch dir.
case "$id" in
    */*|.|..) die "invalid card id '$id' (a card id cannot contain '/' or be '.' or '..')" ;;
esac

source_mode=$(_kanban_effective_source "$source_arg") \
    || die "invalid source '${source_arg:-${KANBAN_SOURCE:-}}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"

# _union_labels <a> <b> -- union two whitespace/comma label lists -> "a, b, c"
# (sorted-unique), for a `requires: [...]` front-matter line.
_union_labels() {
    printf '%s %s' "$1" "$2" | tr ', ' '\n\n' \
        | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;/^$/d' | sort -u | paste -sd, - | sed 's/,/, /g'
}

case "$sub" in
handoff)
    [ -n "$branch" ] || branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
    [ "$branch" != "HEAD" ] || die "detached HEAD -- pass --branch <name>"
    [ -z "$(git -C "$ROOT" status --porcelain)" ] \
        || die "commit your WIP before handoff (a clean tree is required so nothing is swept or lost)"
    # the handoff names this branch and every note below points at it, so the
    # branch's tip -- and the tip of every worktree branch holding work this session made --
    # must be on the remote BEFORE anything is posted. branch-push.sh's `final` is the one
    # pusher (plain push, never the default/protected branch, never forced); a refusal names
    # the branch and its unpushed commit count and nothing below runs. A --branch that does
    # not exist yet names HEAD's WIP: it becomes a local branch at HEAD first. This is a CODE
    # branch, not kanban state, so it happens in EITHER source mode.
    if ! git -C "$ROOT" rev-parse -q --verify "refs/heads/$branch^{commit}" >/dev/null 2>&1; then
        git -C "$ROOT" branch "$branch" HEAD >/dev/null 2>&1 \
            || die "could not create local branch '$branch' at HEAD"
    fi
    sha=$(git -C "$ROOT" rev-parse "refs/heads/$branch")
    # shellcheck source=/dev/null
    . "$_kr_dir/../lib/final-push.sh"
    # shellcheck disable=SC2034 # read by lib/final-push.sh
    MAXINE_AGENTS_FINAL_DIR="$ROOT"
    final_rc=0
    devloop_final_push "$branch" || final_rc=$? # GUARD:handoffpush
    if [ "$final_rc" -ne 0 ]; then
        printf '%s\n' "$MAXINE_AGENTS_FINAL_OUT" >&2
        die "handoff refused: the work is not on the remote yet; nothing was posted and the claim is still held"
    fi
    final_link=$(devloop_final_link_for "$branch")
    pushed_txt="pushed, not merged"
    case "$MAXINE_AGENTS_FINAL_OUT" in
        *"skipped: $branch "*) pushed_txt="NOT pushed: the owner lists it in branchPush.localOnly" ;;
        *"remote-deleted: $branch "*) pushed_txt="remote branch deleted before the work reached the default branch; the commits may exist only locally" ;;
        *"merged: $branch "*) pushed_txt="already in the default branch; the remote branch was deleted" ;;
        *"published: $branch "*) pushed_txt="pushed by the timer, nothing left unpushed; the remote branch was deleted" ;;
    esac

    epic=""; merged_req=""
    origfile=$(card_file "$id" 2>/dev/null || true)
    if [ -n "$origfile" ]; then
        epic=$(card_field "$origfile" epic)
        merged_req=$(_union_labels "$(card_requires "$origfile" | paste -sd, -)" "$add_requires")
    elif [ "$source_mode" = "issues" ]; then
        orig_labels=$(_issues_labels_csv_for_id "$id") \
            || die "handoff: could not read $id's Issues metadata: ${ISSUES_LAST_ERROR:-<no detail>}"
        epic=$(_issues_label_value "$orig_labels" epic | head -1)
        merged_req=$(_union_labels "$(_issues_label_value "$orig_labels" requires | paste -sd, -)" "$add_requires")
    elif [ "$source_mode" = "refs" ]; then
        refs_scratch=$(mktemp "${TMPDIR:-/tmp}/kr-orig.XXXXXX" 2>/dev/null) \
            || die "handoff: cannot create a private temp file (mktemp) to read $id's card ref"
        if refs_body_only "$id" > "$refs_scratch" 2>/dev/null && [ -s "$refs_scratch" ]; then
            epic=$(card_field "$refs_scratch" epic)
            merged_req=$(_union_labels "$(card_requires "$refs_scratch" | paste -sd, -)" "$add_requires")
            rm -f "$refs_scratch"
        else
            rm -f "$refs_scratch"
            die "handoff: could not read $id's card ref: ${REFS_LAST_ERROR:-tracker unreachable or no such card}"
        fi
    else
        merged_req=$(_union_labels "" "$add_requires")
    fi

    # A private mktemp -d dir holds the card: the basename stays HANDOFF-<id>.md (the files-mode stager
    # derives the id from it) but no predictable path under TMPDIR is ever written.
    handoff_dir=$(mktemp -d "${TMPDIR:-/tmp}/kr-handoff.XXXXXX" 2>/dev/null) \
        || die "handoff: cannot create a private temp dir (mktemp -d) for the HANDOFF card"
    handoff_scratch="$handoff_dir/HANDOFF-${id}.md"
    {
        echo '---'
        echo "id: HANDOFF-$id"
        echo "epic: ${epic:-recovery}"
        echo "depends_on: []"
        echo 'gate: ""'
        echo "requires: [$merged_req]"
        echo '---'
        echo "# HANDOFF-$id -- continue $id (handed off: capability gap)"
        echo
        echo "The agent that claimed **$id** discovered mid-flight it could not finish it"
        echo "(a capability it lacks). Work-in-progress is preserved on a pushed branch;"
        echo "a capable agent should continue from there."
        echo
        echo "- **WIP branch:** \`$branch\` @ \`$sha\` ($pushed_txt)"
        [ -z "$final_link" ] || echo "- **Remote branch:** $final_link"
        if [ -n "$MAXINE_AGENTS_FINAL_LINKS" ]; then
            echo "- **On the remote:**"
            printf '%s\n' "$MAXINE_AGENTS_FINAL_LINKS" | sed 's/^/  /'
        fi
        echo "- **Original card:** $id (resolved -> done, superseded by this card)"
        echo "- **Added requirement(s):** ${add_requires:-(none recorded)}"
        [ -n "$note" ] && { echo; echo "**Handoff note:** $note"; }
        echo
        echo "## To continue"
        echo "1. \`git fetch && git checkout $branch\`"
        echo "2. Finish the work; run the gate your tier supports."
        echo "3. Open the PR as usual; release any claim on HANDOFF-$id."
    } > "$handoff_scratch"
    if ! "$_kr_dir/kanban.sh" stage "$handoff_scratch" backlog "--source=$source_mode"; then
        rm -rf -- "$handoff_dir"
        die "could not stage HANDOFF-$id"
    fi
    rm -rf -- "$handoff_dir"

    note_text=$(printf '> **Superseded by HANDOFF-%s** -- handed off (capability gap); WIP on branch `%s` @ `%s`.' \
        "$id" "$branch" "$sha")
    [ -z "$final_link" ] || note_text="$note_text Remote branch: $final_link."
    if [ "$source_mode" = "issues" ]; then
        issues_append_body_note "$id" "$note_text" \
            || die "could not append superseded-by note to $id: ${ISSUES_LAST_ERROR:-<no detail>}"
        issues_set_state "$id" "done" \
            || die "could not close $id's Issue: ${ISSUES_LAST_ERROR:-<no detail>}"
    elif [ "$source_mode" = "refs" ]; then
        refs_append_body_note "$id" "$note_text" \
            || die "could not append superseded-by note to $id's card ref: ${REFS_LAST_ERROR:-<no detail>}"
        refs_set_state "$id" "done" \
            || die "could not move $id's card ref to done: ${REFS_LAST_ERROR:-<no detail>}"
    else
        [ -n "$origfile" ] || die "no local card file found for '$id' -- --source=files needs one to append the resolution note to and move to done/"
        printf '\n%s\n' "$note_text" >> "$origfile"
        "$_kr_dir/kanban.sh" move "$id" "done" --source=files \
            || die "could not move $id to done"
    fi

    # Release the claim (common to both modes; the card is now resolved).
    # Best-effort: claim-card.sh release exits 1 when the remote refuses or
    # cannot be reached, which must not fail the recovery that
    # already succeeded above.
    "$_kr_dir/claim-card.sh" release "$id" >/dev/null 2>&1 || true

    echo "handoff complete: $id -> HANDOFF-$id (branch '$branch' $pushed_txt; original resolved; claim released)"
    ;;

verify-card)
    [ -n "$req_set" ] || die "verify-card requires --requires \"<labels>\" (the higher tier)"
    reqs=$(_union_labels "$req_set" "")

    epic=""
    origfile=$(card_file "$id" 2>/dev/null || true)
    if [ -n "$origfile" ]; then
        epic=$(card_field "$origfile" epic)
    elif [ "$source_mode" = "issues" ]; then
        # Unlike handoff, verify-card never MUTATES the original card -- a
        # failed/missing metadata lookup only affects the epic fallback
        # text below, so it degrades quietly rather than dying.
        orig_labels=$(_issues_labels_csv_for_id "$id" 2>/dev/null || true)
        [ -n "$orig_labels" ] && epic=$(_issues_label_value "$orig_labels" epic | head -1)
    elif [ "$source_mode" = "refs" ]; then
        # Same quiet degrade as issues: the lookup only feeds the epic text.
        refs_scratch=$(mktemp "${TMPDIR:-/tmp}/kr-verify.XXXXXX" 2>/dev/null) || refs_scratch=""
        if [ -n "$refs_scratch" ] && refs_body_only "$id" > "$refs_scratch" 2>/dev/null && [ -s "$refs_scratch" ]; then
            epic=$(card_field "$refs_scratch" epic)
        fi
        [ -z "$refs_scratch" ] || rm -f "$refs_scratch"
    fi

    verify_dir=$(mktemp -d "${TMPDIR:-/tmp}/kr-verifycard.XXXXXX" 2>/dev/null) \
        || die "verify-card: cannot create a private temp dir (mktemp -d) for the VERIFY card"
    verify_scratch="$verify_dir/VERIFY-${id}.md"
    {
        echo '---'
        echo "id: VERIFY-$id"
        echo "epic: ${epic:-verification}"
        echo "depends_on: [$id]"
        echo 'gate: ""'
        echo "requires: [$reqs]"
        echo '---'
        echo "# VERIFY-$id -- higher-tier verification of $id"
        echo
        echo "$id was implemented and merged by an agent whose tier could not run the"
        echo "full verification. A capable agent (requires: $reqs) should run the"
        echo "suites below against the merged change and report results on this card."
        echo
        echo "- **Suites still to run:** ${suites:-the full test gate for this repo}"
        [ -n "$note" ] && { echo; echo "**Note:** $note"; }
    } > "$verify_scratch"
    if ! "$_kr_dir/kanban.sh" stage "$verify_scratch" backlog "--source=$source_mode"; then
        rm -rf -- "$verify_dir"
        die "could not stage VERIFY-$id"
    fi
    rm -rf -- "$verify_dir"
    echo "filed VERIFY-$id (requires: [$reqs], depends_on: [$id])"
    ;;

*)
    die "unknown subcommand '$sub' (want: handoff | verify-card)"
    ;;
esac
