#!/bin/bash
# scripts/escalate-card.sh -- cheap-model-thrash escalation to the top-tier
# model. The filing is source-aware -- see the dedicated section below.
#
# When an implementer subagent thrashes or repeatedly fails the
# orchestrator's review, the top-tier model does NOT keep grinding
# cheap-model tokens: it files a top-tier-only pickup card, leaving the
# implementer's committed WIP branch in place for reference. Never blocks on
# the user.
#
#   scripts/escalate-card.sh <orig-id> <wip-branch> <reason> [requires-csv] [--source=files|issues|refs]
#
# Stages ESCALATE-<orig-id> (model: <topTier>) into the REAL kanban board's
# backlog via `kanban.sh stage` -- a card built at a scratch path and
# removed right after, same shape as kanban-recovery.sh's handoff/
# verify-card (read that script's `handoff` subcommand first; this one now
# mirrors its per-backend arms). Prints, on success:
#   --source=files          the staged card's file path (unchanged contract)
#   --source=issues|refs    the staged card's id (ESCALATE-<orig-id>) --
#                           there is no local file to point at in either
#                           backend, so naming it by path would lie.
# A caller must NOT separately `kanban.sh stage` the result: commands/orchestrate.md and commands/swarm-pull.md describe
# this stage-once flow, and this script lands the card itself, under
# whichever backend is actually live.
#
# Source-aware filing and original-card metadata read:
# writing straight to `$root/kanban/backlog/<id>-pickup.md` and reading the
# original card via card_file/card_field/card_requires is correct only for
# --source=files; under --source=issues|refs the escalation card would never
# reach the real board and the original's epic/requires carry-forward would
# come up empty (the original lives in Issues or on a card ref, not as a
# file). So this script mirrors kanban-recovery.sh's shape:
#   - the source is resolved ONCE via _kanban_effective_source (an anywhere
#     --source=X token wins; else KANBAN_SOURCE env; else devloop_config
#     kanban.source; else the gh-absent auto-degrade-to-files floor) --
#     the same precedence kanban.sh/kanban-recovery.sh use, so this script
#     can never disagree with them about which backend is live.
#   - the original card's epic + requires are read per-backend, mirroring
#     kanban-recovery.sh:handoff's three arms exactly: card_file is tried
#     FIRST regardless of source_mode (a files-mode original is
#     discoverable this way even when the escalation itself targets a
#     different backend); if that comes up empty and source_mode is
#     issues, _issues_labels_csv_for_id + _issues_label_value read the
#     mirror Issue's labels; if refs, refs_body_only materializes the card
#     ref to a scratch file and the same card_field/card_requires run
#     against it. A genuine backend-read FAILURE (not just "no local file
#     -- expected off the files backend") is LOUD (die) in issues/refs
#     mode, matching handoff's posture: in those modes the backend read is
#     the ONLY source of truth, so a failure there must not be swallowed
#     into a silently-wrong "escalation" epic. Files-mode "not found" stays
#     the original QUIET degrade (an unknown id still files a card, epic
#     falls back to "escalation") -- unchanged, byte-compatible.
#   - the pickup card is built at a scratch path (a private mktemp -d dir under
#     ${TMPDIR:-/tmp}, holding the same bare id-based basename the files
#     backend would have used) and landed via
#     `kanban.sh stage <scratch> backlog --source=<mode>` -- the SAME
#     primitive kanban-recovery.sh uses, so this script inherits its
#     KANBAN_ROOT worktree pin, its files-mode git-mv+commit, its
#     issues-mode gh mutation, and its refs-mode card-ref publish for free,
#     instead of a bespoke direct-write that only ever worked for one
#     backend. No direct `kanban/backlog/` write remains.
#   - one deliberate departure from kanban-recovery.sh's own shape: in
#     files mode, any STALE pickup card already staged for this exact
#     escid is removed (rm -f) before re-staging. kanban.sh stage's files
#     arm is intentionally create-only (a protect-history guard against
#     clobbering an unrelated card at the same path), but re-escalating
#     the SAME original id is a legitimate flow (an
#     orchestrator re-files ESCALATE-<id> with updated notes/requires
#     after digging further) and issues/refs mode already upsert natively
#     (issues_upsert_card / refs_upsert_card) -- this keeps files mode at
#     parity instead of a spurious "destination already exists" failure.
#     kanban.sh stage's own output is discarded (`>/dev/null`) for the same
#     reason: this script's stdout contract is ONE line (a path or an id),
#     never kanban.sh's own "staged ... -> ..." confirmation text.
#
# Design notes:
#   1. Repo-root via _kanban_repo_root (kanban-lib.sh), now under the same
#      KANBAN_ROOT worktree pin kanban.sh/kanban-recovery.sh set (a
#      worktree-run escalation must resolve + land against THAT worktree's
#      branch).
#   2. Sibling scripts resolved via $(dirname "$0"): kanban-lib.sh plus the same libs
#      kanban-recovery.sh sources (kanban-issues-lib.sh, ../lib/
#      ref-store.sh, ../lib/session-id.sh, kanban-refs-lib.sh) and a
#      kanban.sh sub-invocation for landing -- never a hardcoded/assumed
#      layout.
#   3. The pickup card's model is `<devloop_config topTier>`
#      (fallback "opus", matching defaults.json); the escalation target is
#      whatever this repo's config names as its top tier.
#   4. Dropped the model-telemetry.sh source + log_escalation call --
#      .claude/.escalations.jsonl telemetry is maxine-agents' model-routing
#      surface (model-telemetry.sh/model-routing.sh), a separate card's
#      scope: the orchestrator logs the escalation there itself.
#      The AI-team V1 value-stream `escalated` mark below is that
#      concern's script-side heir (best-effort, never gates the filing).
#   5. No DIRECT gh calls in this script, ever (unchanged) -- an
#      issues-mode metadata read routes through kanban-issues-lib.sh's own
#      functions, and the actual landing routes through kanban.sh, exactly
#      mirroring kanban-recovery.sh's own "no gh calls of its own" shape.
#   6. bash-3.2 style: `[ ]` throughout (not `[[ ]]`).
#   7. No process substitution. A `for a in "$@"` loop now parses args (an
#      anywhere --source=X token, plus the 4 original positionals) --
#      matching kanban-recovery.sh's own arg-loop convention; still no
#      stdin-consuming loop body.
#   8. No personal hardcodes.
#   9. n/a -- no stdin-consuming loop bodies here.
#  10. `devloop_config topTier "opus"` resolves via defaults.json's
#      existing `topTier: "opus"` entry -- no new key needed.
set -eu

_ec_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ec_dir/kanban-lib.sh"          # card_file, card_field, card_requires, _kanban_repo_root, _kanban_effective_source, devloop_config
# shellcheck source=/dev/null
. "$_ec_dir/kanban-issues-lib.sh"   # _issues_labels_csv_for_id, _issues_label_value (issues-mode original-card read)
# shellcheck source=/dev/null
. "$_ec_dir/../lib/ref-store.sh"    # refstore_* (kanban-refs-lib.sh's own dependency)
# shellcheck source=/dev/null
. "$_ec_dir/../lib/session-id.sh"   # devloop_session_identity (kanban-refs-lib.sh's own dependency)
# shellcheck source=/dev/null
. "$_ec_dir/kanban-refs-lib.sh"     # refs_body_only (refs-mode original-card read)
# shellcheck source=/dev/null
. "$_ec_dir/vsm.sh"                 # vsm_mark (best-effort value-stream emit)

die() { echo "escalate-card: $*" >&2; exit 1; }

# Same worktree pin as kanban.sh/kanban-recovery.sh: an escalation running
# inside a linked worktree must resolve the original card + land its
# kanban.sh sub-call against THAT worktree's checked-out branch, not
# silently fall back to the main checkout. An externally-set KANBAN_ROOT
# (tests) is respected.
export KANBAN_ROOT="${KANBAN_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
root=$(_kanban_repo_root) || die "not in a git repo"

# Positional args (orig, branch, reason, [requires-csv]) plus an anywhere
# --source=X token -- kept separate from the positional chain so it can
# land before, between, or after them without disturbing "keep existing
# args working".
orig=""; branch=""; reason=""; reqs=""; source_arg=""
for a in "$@"; do
    case "$a" in
        --source=*) source_arg="$a" ;;
        *)
            if [ -z "$orig" ]; then orig="$a"
            elif [ -z "$branch" ]; then branch="$a"
            elif [ -z "$reason" ]; then reason="$a"
            elif [ -z "$reqs" ]; then reqs="$a"
            else die "unexpected extra argument '$a'"
            fi
            ;;
    esac
done
if [ -z "$orig" ] || [ -z "$branch" ] || [ -z "$reason" ]; then
    echo "usage: escalate-card.sh <orig-id> <wip-branch> <reason> [requires-csv] [--source=files|issues|refs]" >&2
    exit 2
fi

source_mode=$(_kanban_effective_source "$source_arg") \
    || die "invalid source '${source_arg:-${KANBAN_SOURCE:-}}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"

top_tier=$(devloop_config topTier "opus")
# The id names the pickup card's basename: a path separator or a dot-only id would escape the private
# scratch dir below.
case "$orig" in
    */*|.|..) die "invalid card id '$orig' (a card id cannot contain '/' or be '.' or '..')" ;;
esac
escid="ESCALATE-${orig}"

# Carry the original card's epic + capability requirements forward when the
# original is discoverable (the top-tier model still needs the same host
# caps to run the gate; this is a thrash escalation, NOT a capability
# handoff). An explicit requires-csv arg wins over the carried-forward
# value. Per-backend read mirrors kanban-recovery.sh:handoff's three arms
# (see the header section above for the quiet-vs-die rationale).
epic="escalation"; origpath=""
if origpath=$(card_file "$orig" 2>/dev/null) && [ -n "$origpath" ]; then
    e=$(card_field "$origpath" epic)
    [ -n "$e" ] && epic="$e"
    if [ -z "$reqs" ]; then
        reqs=$(card_requires "$origpath" | paste -sd, - 2>/dev/null || true)
    fi
elif [ "$source_mode" = "issues" ]; then
    orig_labels=$(_issues_labels_csv_for_id "$orig") \
        || die "could not read $orig's Issues metadata: ${ISSUES_LAST_ERROR:-<no detail>}"
    e=$(_issues_label_value "$orig_labels" epic | head -1)
    [ -n "$e" ] && epic="$e"
    if [ -z "$reqs" ]; then
        reqs=$(_issues_label_value "$orig_labels" requires | paste -sd, - 2>/dev/null || true)
    fi
elif [ "$source_mode" = "refs" ]; then
    refs_scratch=$(mktemp "${TMPDIR:-/tmp}/escalate-orig.XXXXXX" 2>/dev/null) \
        || die "cannot create a private temp file (mktemp) to read $orig's card ref"
    if refs_body_only "$orig" > "$refs_scratch" 2>/dev/null && [ -s "$refs_scratch" ]; then
        e=$(card_field "$refs_scratch" epic)
        [ -n "$e" ] && epic="$e"
        if [ -z "$reqs" ]; then
            reqs=$(card_requires "$refs_scratch" | paste -sd, - 2>/dev/null || true)
        fi
        rm -f "$refs_scratch"
    else
        rm -f "$refs_scratch"
        die "could not read $orig's card ref: ${REFS_LAST_ERROR:-tracker unreachable or no such card}"
    fi
fi

# The pickup card names the WIP branch, so a branch that exists locally must have
# its tip on the remote before the card is staged (branch-push.sh final: plain push, never
# the default/protected branch, never forced). A name that is no local branch is left as it
# was (it may live on the remote only). A refusal names the branch and its unpushed commit
# count and stages nothing.
wip_link=""
if git -C "$root" rev-parse -q --verify "refs/heads/$branch^{commit}" >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$_ec_dir/../lib/final-push.sh"
    # shellcheck disable=SC2034 # read by lib/final-push.sh
    MAXINE_AGENTS_FINAL_DIR="$root"
    final_rc=0
    devloop_final_push "$branch" || final_rc=$? # GUARD:escalatepush
    if [ "$final_rc" -ne 0 ]; then
        printf '%s\n' "$MAXINE_AGENTS_FINAL_OUT" >&2
        die "escalation refused: the WIP branch is not on the remote yet; no card was staged"
    fi
    wip_link=$(devloop_final_link_for "$branch")
fi

# Private mktemp -d dir; the basename stays <escid>-pickup.md (the files-mode stager derives the id
# from it) but no predictable path under TMPDIR is written.
scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/escalate-pickup.XXXXXX" 2>/dev/null) \
    || die "cannot create a private temp dir (mktemp -d) for the pickup card"
scratch="$scratch_dir/${escid}-pickup.md"
{
    echo '---'
    echo "id: ${escid}"
    echo "epic: ${epic}"
    echo "depends_on: []"
    echo 'gate: ""'
    echo "requires: [${reqs}]"
    echo "model: ${top_tier}"
    echo '---'
    echo
    echo "# ${escid} -- top-tier pickup after implementer thrash/repeated failure"
    echo
    echo "**Original card:** ${orig}${origpath:+ (\`$origpath\`)}"
    echo "**WIP branch:** \`${branch}\` -- may reference, need NOT reuse."
    [ -z "$wip_link" ] || echo "**Remote branch:** ${wip_link}"
    echo "**Why escalated:** ${reason}"
    echo
    echo "A cheaper-model implementer thrashed or repeatedly failed review on"
    echo "\`${orig}\`. The top-tier model (\`${top_tier}\`) is spawned to pick this up."
    echo "Inspect the WIP branch for partial progress, but starting fresh is fine."
    echo
    echo "## Acceptance criteria"
    echo "- [ ] Re-read the original card \`${orig}\` and the recorded review findings."
    echo "- [ ] Implement to the original acceptance criteria (model: ${top_tier})."
    echo "- [ ] Fix each open Blocker, or cut the blocked part out of the change and name it in your hand-back so the orchestrator files it as a new card."
    echo "- [ ] Gate green; card shipped. Code with an open Blocker never merges."
    echo
    echo "## Notes"
    echo "Filed by \`scripts/escalate-card.sh\`."
} > "$scratch"

if [ "$source_mode" = "files" ]; then
    # kanban.sh stage's files arm is create-only; remove a STALE pickup
    # from a previous escalation of this same original id first so
    # re-escalating stays an update, at parity with issues/refs mode's
    # native upsert (see the header note above).
    rm -f "$root/kanban/backlog/${escid}-pickup.md"
fi
if ! "$_ec_dir/kanban.sh" stage "$scratch" backlog "--source=$source_mode" >/dev/null; then
    rm -rf -- "$scratch_dir"
    die "could not stage $escid"
fi
rm -rf -- "$scratch_dir"

vsm_mark "$orig" escalated "wip_branch=${branch}" "via=escalate-card" || true

if [ "$source_mode" = "files" ]; then
    echo "$root/kanban/backlog/${escid}-pickup.md"
else
    echo "$escid"
fi
