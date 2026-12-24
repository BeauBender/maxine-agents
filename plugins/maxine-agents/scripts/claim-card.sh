#!/bin/bash
# scripts/claim-card.sh -- cross-session kanban card claims. The lock is the ref refs/maxine-agents/claim/<CARDID>,
# created by `git push origin <commit>:refs/maxine-agents/claim/<id>` (atomic; needs only push access) or, with
# CLAIM_GH_REPO=<owner/repo>, through that repo's Git Data API (2xx wins, 422 = lost race, DELETE releases).
# Usage: claim-card.sh claim <id> [--mint] | check <id> | release <id> [--force | --minted <n>] | list |
#   ready [--source=files|issues|refs] | heartbeat <id> | adopt <id> | reap [--apply] | guard <id> [<branch>|-] [--adopt]
#   claim: exit 1 = lost race or not ready. check: holder + timestamp, exit 0 iff claimed. release: another
#   session's LIVE claim is refused without --force; a refused delete leaves a TOMBSTONE commit (`released <id>
#   by <releaser> at <ISO>`, an unclaimed state); --minted leaves one that stays TAKEN for a mint for
#   CLAIM_MINTED_KEEP_HOURS (48). ready hides, and claim refuses, a card whose minPlugin is unmet. adopt takes
#   over a claim of this machine token (no liveness check). reap releases provably-stale claims (dry-run
#   unless --apply) and deletes tombstones. Every delete after a READ is leased on the sha it read. guard: may this session work
#   on the card? exit 0 yes, 19 another session's, 14 cannot tell. Exit 3 = not opted in. Selftest: tests/check-claim-card.sh
set -eu

# an inherited root cache could name another repo; the opt-in guard resolves the root afresh
unset _MAXINE_AGENTS_ROOT_CACHE

_claim_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_claim_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_claim_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_claim_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$_claim_dir/kanban-refs-lib.sh"
# shellcheck source=/dev/null
. "$_claim_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_claim_dir/../lib/origin-slug.sh"   # devloop_origin_slug: reap's PR probe pins the CODE repo (#211)
# shellcheck source=/dev/null
. "$_claim_dir/../lib/bounded.sh"   # devloop_bounded: reap's gh probe is a bounded API read
# shellcheck source=/dev/null
. "$_claim_dir/../lib/gh-pr-rest.sh"   # devloop_pr_rest_list: reap's open-PR probe rides REST
# shellcheck source=/dev/null
. "$_claim_dir/vsm.sh"   # vsm_phase (best-effort value-stream emits)

CLAIM_LEASE_HOURS="${CLAIM_LEASE_HOURS:-6}"
CLAIM_READ_TIMEOUT="${CLAIM_READ_TIMEOUT:-30}"   # seconds, for each read of the remote `guard` makes
case "$CLAIM_READ_TIMEOUT" in *[!0-9]*) CLAIM_READ_TIMEOUT=30 ;; esac

# _claim_holder_is_self <holder> -- rc 0 iff <holder> is THIS session.
# Accepts (a) an exact 3-part "<machine token>/agent/<sid>" match against
# devloop_session_identity, or (b) a 2-part "<machine token>/agent" holder
# (no version writes one; accepted so a hand-made one can be re-stamped to the
# clone's nonce) matching this session's machine token.
# A 3-part holder sharing our machine token but carrying a DIFFERENT sid is a
# DIFFERENT session on this machine and is refused — that distinction is
# the entire point of the sid component. Also accepted, (c): a holder
# "<machine token>/agent/<the clone's nonce>" is also ours -- the id every session of
# the clone used before the harness id (CLAUDE_CODE_SESSION_ID) was read, and
# the one a session with no harness id still uses (lib/session-id.sh).
_claim_holder_is_self() {
    devloop_identity_is_self "$1"
}

# _claim_may_take <holder> -- heartbeat: the holder is this session. adopt: the
# holder is ANY session of this machine token (a crashed session's claim, taken over by its
# replacement under a new harness id); another machine token is never adopted.
_claim_may_take() {
    _claim_holder_is_self "$1" && return 0
    [ "$cmd" = adopt ] || return 1
    local tok
    tok=$(devloop_machine_token 2>/dev/null) || return 1
    case "$1" in "$tok/agent/"?*) return 0 ;; esac
    return 1
}

die() { echo "claim-card: $*" >&2; exit 1; }

# _claim_push_reason <git push stderr> -- the one line that says why a push
# failed: the remote's own words first, then git's rejected-ref line, then
# an error, never a warning or hint. Control bytes are stripped (a remote's
# text can carry escapes or a CR that overwrites the line) and it is capped.
_claim_push_reason() {
    local clean line esc bel
    esc=$(printf '\033'); bel=$(printf '\007')
    # CR -> newline (git's sideband splits there too); whole CSI/OSC escape
    # sequences out; any control byte left over out
    clean=$(printf '%s\n' "$1" | tr '\r' '\n' \
        | LC_ALL=C sed -e "s/${esc}\[[0-9;?]*[A-Za-z]//g" -e "s/${esc}][^${bel}]*${bel}//g" \
        | LC_ALL=C tr -d '\000-\010\013-\037\177' | grep -v '^[[:space:]]*$' || true)
    line=$(printf '%s\n' "$clean" | grep -m1 -E '^remote: +[^ ]' || true)
    [ -n "$line" ] || line=$(printf '%s\n' "$clean" | grep -m1 '^ ! \[' || true)
    [ -n "$line" ] || line=$(printf '%s\n' "$clean" | grep -m1 -E '^(error|fatal): ' || true)
    [ -n "$line" ] || line=$(printf '%s\n' "$clean" | grep -v -E '^(warning|hint): ' | head -1)
    line=$(printf '%s' "$line" | sed 's/[[:space:]]*$//' | cut -c1-300)
    printf '%s' "${line:-no output from git push}"
}

positional=()
while [ $# -gt 0 ]; do
    case "$1" in
        --caps)   [ -n "${2:-}" ] || die "--caps needs a label set"
                  export CLAUDE_AGENT_CAPS="$2"; shift 2 ;;
        --caps=*) export CLAUDE_AGENT_CAPS="${1#--caps=}"; shift ;;
        *)        positional+=("$1"); shift ;;
    esac
done
set -- "${positional[@]+"${positional[@]}"}"
cmd="${1:-}"
card="${2:-}"

[ -n "$cmd" ] || die "usage: claim-card.sh [--caps SET] {claim|check|release|list|ready|heartbeat|adopt|reap|guard} [CARDID|--apply|--force]; exit 3 = this repo has not opted in (a write verb without .claude/maxine-agents.json)"

# release <id> [--force]: --force may stand anywhere after the verb
force=0
# `release <id> --minted <issue-number>` leaves a MINTED tombstone (never a delete);
# `claim <id> --mint` is the id-mint's claim: a minted tombstone counts as TAKEN for it
_claim_minted=""
mint_claim=0
if [ "$cmd" = release ]; then
    card=""
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --force)  force=1 ;;
            --minted) case "${2:-}" in ''|*[!0-9]*|0*) die "release: --minted needs an issue number" ;; esac
                      _claim_minted="$2"; shift ;;
            *)        [ -n "$card" ] || card="$1" ;;
        esac
        shift
    done
elif [ "$cmd" = claim ]; then
    card=""
    shift
    for _cl_arg in "$@"; do
        case "$_cl_arg" in
            --mint) mint_claim=1 ;;
            *)      [ -n "$card" ] || card="$_cl_arg" ;;
        esac
    done
fi

# --- files-mode id -> file lookups (front-matter id first, else the
# <id>-*.md / <id>.md filename convention). Claiming an id with no backlog
# card stays allowed (a number reservation).
#
# The `$id-*.md` filename-glob fallback below can
# match a LONGER, unrelated id's file -- `ABC12` globs `ABC12-*.md`, which
# also matches `ABC12-extra-work.md` if some OTHER card's id genuinely is
# `ABC12-extra-work` (a hyphen-delimited longer id, not `ABC12`'s own slug
# file). card_file (called first, above) is already front-matter-id-exact
# and unaffected -- this only guards the RESIDUAL case where card_file
# found nothing (no file has front-matter id == $id) and the code would
# otherwise trust a bare filename match blindly. Fix: a glob hit is only
# trusted when the matched file has NO front-matter id of its own (a
# legacy/id-less file, the filename-convention fallback this loop exists
# for) OR its front-matter id agrees EXACTLY with $id -- never when a
# DIFFERENT id's front matter is present, which means the glob found some
# OTHER card's file, not this one.
backlog_file_for() {
    local id="$1" root f hit fm_id
    root=$(_kanban_repo_root) || return 0
    hit=$(card_file "$id" 2>/dev/null || true)
    if [ -n "$hit" ]; then
        # Physical on both sides -- same logical-vs-physical trap
        # card_ready hit on macOS's symlinked $TMPDIR.
        local root_p hit_p
        root_p=$(cd "$root" 2>/dev/null && pwd -P) || root_p="$root"
        hit_p="$(cd "$(dirname "$hit")" 2>/dev/null && pwd -P)/$(basename "$hit")"
        case "$hit_p" in
            "$root_p/kanban/backlog/"*) printf '%s' "$hit"; return 0 ;;
        esac
    fi
    for f in "$root"/kanban/backlog/"$id"-*.md "$root"/kanban/backlog/"$id".md; do
        [ -e "$f" ] || continue
        fm_id=$(card_field "$f" id 2>/dev/null || true)
        [ -n "$fm_id" ] && [ "$fm_id" != "$id" ] && continue
        printf '%s' "$f"
        return 0
    done
    return 0
}

done_file_for() {
    local id="$1" root f hit fm_id
    root=$(_kanban_repo_root) || return 0
    hit=$(card_file "$id" 2>/dev/null || true)
    if [ -n "$hit" ]; then
        case "$hit" in
            "$root/kanban/done/"*) printf '%s' "$hit"; return 0 ;;
        esac
    fi
    for f in "$root"/kanban/done/"$id"-*.md "$root"/kanban/done/"$id".md; do
        [ -e "$f" ] || continue
        fm_id=$(card_field "$f" id 2>/dev/null || true)
        [ -n "$fm_id" ] && [ "$fm_id" != "$id" ] && continue
        printf '%s' "$f"
        return 0
    done
    return 0
}

# _claim_done_match <id> -- prints a short descriptor iff <id> matches a
# DONE/closed card on the active source; prints nothing + rc 1 otherwise,
# including on any lookup failure -- this only backs an advisory warning, so
# "cannot tell" must never manufacture a false positive.
_claim_done_match() {
    local id="$1" match num source_mode
    source_mode=$(_kanban_effective_source "") || source_mode=files
    case "$source_mode" in
        files)
            match=$(done_file_for "$id")
            [ -n "$match" ] || return 1
            printf 'kanban/done/%s' "$(basename "$match")"
            ;;
        refs)
            # Explicit arm: the wildcard below is the gh path, which a
            # refs source must never fall into.
            [ "$(_refs_state "$id" 2>/dev/null)" = "done" ] || return 1
            printf 'refs:%s (state:done)' "$id"
            ;;
        *)
            command -v gh >/dev/null 2>&1 || return 1
            num=$(_issues_done_number_for_id "$id" 2>/dev/null) || return 1
            [ -n "$num" ] || return 1
            printf '#%s' "$num"
            ;;
    esac
}

# =============================================================================
# CLAIM_GH_REPO backend -- claim refs via the Git Data API instead of a
# local git push. All --jq, never piped to system jq.
# =============================================================================

# _claim_gh_tip -- prints "<sha><TAB><tree-sha>" for CLAIM_GH_REPO's default
# branch tip.
_claim_gh_tip() {
    local branch
    branch=$(gh api "repos/${CLAIM_GH_REPO}" --jq '.default_branch' 2>/dev/null) || return 1
    [ -n "$branch" ] || return 1
    local tipline
    tipline=$(gh api "repos/${CLAIM_GH_REPO}/commits/${branch}" --jq '[.sha, .commit.tree.sha] | @tsv' 2>/dev/null) || return 1
    printf '%s\n' "$tipline"
}

# _claim_gh_msg <id> [holder] [lease-hours] -- the claim commit message, in
# the SAME shape the git-push backend uses ("claim <id> by <holder> at
# <ISO8601> (lease <N>h)") so heartbeat/reap/check parse either backend
# identically. Holder defaults to the 3-part "<machine token>/agent/<sid>" session
# identity (lib/session-id.sh) -- space-free by that lib's contract, so the
# `by \([^ ]*\) at` parsers stay valid.
# _claim_took <old-holder> -- the success line of heartbeat / adopt
_claim_took() {
    if [ "$cmd" = adopt ] && [ "$1" != "$my_id" ]; then
        echo "adopt: took over claim/${card} from ${1} (holder=${my_id}, lease=${lease}h)"
    else
        echo "heartbeat: refreshed claim/${card} (holder=${new_holder:-$my_id}, lease=${lease}h)"
    fi
}

# _claim_new_holder <old-holder> -- who holds the claim after heartbeat / adopt. adopt: this
# session. heartbeat of this session's own claim: this session. heartbeat of a claim held under
# the clone's nonce or a legacy 2-part holder -- one every session of the clone may refresh
# stays with the CLONE (<machine token>/agent/<nonce>): re-stamping it to this session's
# harness id would lock every other conversation of the clone out of it.
_claim_new_holder() {
    if [ "$cmd" = heartbeat ] && [ "$1" != "$my_id" ]; then devloop_clone_identity; else printf '%s\n' "$my_id"; fi
}

# _claim_since_kept <old-holder> <new-holder> <old-message> -- the `[since:]` suffix, only when
# the holder stays the same identity. A claim that changes hands (adopt) starts its `since`
# over: branch-push.sh reads a lane made before `since` as its holder's own, and the PREVIOUS
# holder's lanes are exactly those.
_claim_since_kept() {
    [ "$1" = "$2" ] || return 0
    _claim_since_suffix "$3"
}

# _claim_since_suffix <old-message> -- " [since:<ts>]": when the claim was FIRST made, carried
# forward by heartbeat, which re-stamps `at` (branch-push.sh tells a lane made after
# the claim from one that predates it). The old message's own `[since:]`, else its `at`.
_claim_since_suffix() {
    local s
    s=$(printf '%s' "$1" | sed -n 's/.*\[since:\([0-9TZ:-]*\)\].*/\1/p')
    [ -n "$s" ] || s=$(printf '%s' "$1" | sed -n 's/^claim [^ ]* by [^ ]* at \([0-9TZ:-]*\) .*/\1/p')
    [ -n "$s" ] && printf ' [since:%s]' "$s"
    return 0
}

_claim_gh_msg() {
    local id="$1" holder="${2:-$(devloop_session_identity)}" lease="${3:-$CLAIM_LEASE_HOURS}"
    # the nonce keeps a re-claim in the same second from minting a sha the claim already had
    printf 'claim %s by %s at %s (lease %sh) [nonce:%s]' "$id" "$holder" "$(date -u +%FT%TZ)" "$lease" "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
}

# _claim_gh_create <id> <message> -- atomic create. rc 0 = created, rc 1 =
# the ref already exists (lost race / already claimed -- the expected,
# common failure), rc 2 = a harder failure (repo/branch unresolvable, a gh
# error unrelated to a plain conflict).
_claim_gh_create() {
    local id="$1" msg="$2" tip sha tree new_sha
    tip=$(_claim_gh_tip) || return 2
    sha="${tip%%$'\t'*}"
    tree="${tip#*$'\t'}"
    [ -n "$sha" ] && [ -n "$tree" ] || return 2
    new_sha=$(gh api "repos/${CLAIM_GH_REPO}/git/commits" -f message="$msg" -f tree="$tree" -f "parents[]=$sha" --jq '.sha' 2>/dev/null) || return 2
    [ -n "$new_sha" ] || return 2
    gh api "repos/${CLAIM_GH_REPO}/git/refs" -f "ref=refs/maxine-agents/claim/${id}" -f "sha=${new_sha}" >/dev/null 2>&1
}

# _claim_gh_message_for <id> -- print the claim ref's commit message, or
# nothing + rc 1 if unclaimed / unreadable.
_claim_gh_message_for() {
    local id="$1" sha
    sha=$(_claim_gh_sha "$id") || return 1
    [ -n "$sha" ] || return 1
    _claim_gh_commit_message "$sha"
}

_claim_gh_release() {
    local id="$1"
    gh api -X DELETE "repos/${CLAIM_GH_REPO}/git/refs/maxine-agents/claim/${id}" >/dev/null 2>&1
}

# _claim_gh_update_ref <id> <new-commit-sha> -- move an existing claim ref. Outside refs/heads/ the
# API overwrites whatever force says, so a caller holds the claim's turn (below) first.
_claim_gh_update_ref() {
    local id="$1" new_sha="$2"
    gh api -X PATCH "repos/${CLAIM_GH_REPO}/git/refs/maxine-agents/claim/${id}" -f "sha=${new_sha}" -F force=true >/dev/null 2>&1
}

# The turn. Over REST nothing guards a PATCH or DELETE of a claim ref; only a create is atomic
# (POST git/refs answers 422 when the ref exists). So a session moves or deletes claim/<id> off
# <sha> only after it creates refs/maxine-agents/claim-turn/<id>/<sha> (one session wins it) and
# re-reads the claim still at <sha>; it deletes its turn afterwards. A commit sha never comes back,
# so a session that wins a turn given up since reads a newer sha and writes nothing. The turn points
# at a commit whose message is "turn <id> <sha> at <epoch>" (the API gives a ref no date), so reap
# can delete a turn a stopped session left once it is older than _CLAIM_TURN_TTL_S. When that
# commit cannot be made no turn is created and the write is refused, so it can be retried.
_CLAIM_TURN_TTL_S=300
# _claim_gh_take_turn <id> <sha> -- rc 0 = the turn is held and the claim still reads <sha>.
_claim_gh_take_turn() {
    local cur tree turn_sha
    tree=$(_claim_gh_tomb_tree) || return 1
    turn_sha=$(gh api "repos/${CLAIM_GH_REPO}/git/commits" -f message="turn ${1} ${2} at $(date -u +%s)" -f tree="$tree" -f "parents[]=${2}" --jq '.sha' 2>/dev/null) || return 1
    [ -n "$turn_sha" ] || return 1
    gh api "repos/${CLAIM_GH_REPO}/git/refs" -f "ref=refs/maxine-agents/claim-turn/${1}/${2}" -f "sha=${turn_sha}" >/dev/null 2>&1 || return 1
    cur=$(_claim_gh_sha "$1") || cur=""
    [ "$cur" = "$2" ] && return 0
    _claim_gh_end_turn "$1" "$2"
    return 1
}

_claim_gh_end_turn() {
    gh api -X DELETE "repos/${CLAIM_GH_REPO}/git/refs/maxine-agents/claim-turn/${1}/${2}" >/dev/null 2>&1 || true
}

# _claim_gh_list_refs -- prints "<id><TAB><sha><TAB><message>" per current claim/* ref
# (a tombstone included -- the callers classify). The API matches a string prefix, so the
# claim-turn refs are filtered out.
# rc 1 = the listing itself failed.
_claim_gh_list_refs() {
    local refs ref sha id msg
    refs=$(gh api "repos/${CLAIM_GH_REPO}/git/matching-refs/maxine-agents/claim" --jq '.[] | [.ref, .object.sha] | @tsv' 2>/dev/null) || return 1
    [ -z "$refs" ] && return 0
    while IFS=$'\t' read -r ref sha; do
        case "$ref" in refs/maxine-agents/claim/?*) ;; *) continue ;; esac
        id="${ref#refs/maxine-agents/claim/}"
        msg=$(_claim_gh_commit_message "$sha") || msg=""
        printf '%s\t%s\t%s\n' "$id" "$sha" "$msg"
    done <<EOF
$refs
EOF
}

# =============================================================================
# Tombstones. A tombstone is a commit whose message
# starts `released` (on the empty tree where the host allows it); a ref whose
# message does not start `released` is held (fail-safe);
# devloop_claim_is_tombstone (lib/claim-tombstone.sh, shared with the readiness
# filter and the Stop-hook summary) is the one classifier.
# =============================================================================

# _claim_holder_of <claim commit message> -- the holder named in a live claim's message
_claim_holder_of() {
    printf '%s' "$1" | sed -n 's/claim [^ ]* by \([^ ]*\) at.*/\1/p'
}

# _claim_tomb_msg <id> <holder> -- the tombstone's message: who released it and when; a claim
# of another session (a forced release, a reap) also names the holder it was.
_claim_tomb_msg() {
    local id="$1" was="$2"
    printf 'released %s by %s at %s' "$id" "$(devloop_session_identity)" "$(date -u +%FT%TZ)"
    if [ -n "$was" ] && ! _claim_holder_is_self "$was"; then printf ' (was %s)' "$was"; fi
    if [ -n "$_claim_minted" ]; then printf ' (minted %s)' "$_claim_minted"; fi   # always last
}

# _claim_mint_taken <id> <subject> -- rc 0 (and the reason on stderr) iff this is a mint claim and
# <subject> is a MINTED tombstone: the id was minted and filed already, so the mint moves on
_claim_mint_taken() {
    local n
    [ "$mint_claim" -eq 1 ] || return 1
    n=$(devloop_claim_minted_number "$2") || return 1
    echo "claim-card: ${1} was already minted (issue #${n}) -- a mint never reuses it" >&2
    return 0
}

# The drop helpers release a claim ref and say how, in two globals:
#   _claim_drop_how   deleted | tombstone | already (it was a tombstone and the delete is refused)
#   _claim_drop_err   on rc 1: the reason(s), the delete's first
# rc 0 = the ref is gone or a tombstone now; rc 1 = it is still as it was. <observed-sha> (reap)
# is the sha the caller judged: if the ref moved since, nothing is written.

# _claim_git_sha <id> -- the sha refs/maxine-agents/claim/<id> has on origin: prints it ("" when the ref is
# absent) and returns 0; returns 1, printing nothing, when ls-remote itself FAILED -- an unreachable
# origin is not an absent ref
_claim_git_sha() {
    local out
    out=$(git ls-remote origin "refs/maxine-agents/claim/${1}" 2>/dev/null) || return 1
    printf '%s\n' "$out" | awk -v r="refs/maxine-agents/claim/${1}" '$2 == r { print $1; exit }'
}

# _claim_git_subject <id> <sha> -- first line of that claim commit's message (fetched when it is not local)
_claim_git_subject() {
    local m
    m=$(git log -1 --format='%s' "$2" 2>/dev/null || true)
    if [ -z "$m" ]; then
        devloop_bounded "$CLAIM_READ_TIMEOUT" git fetch origin "refs/maxine-agents/claim/${1}" --quiet 2>/dev/null </dev/null || true
        m=$(git log -1 --format='%s' "$2" 2>/dev/null || true)
    fi
    printf '%s' "$m"
}

_claim_git_drop() {
    local id="$1" observed="${2:-}" ref del_err push_err cur subj tip lease=""
    ref="refs/maxine-agents/claim/${id}"
    _claim_drop_how=""; _claim_drop_err=""
    # A refused delete (a remote that accepts creates but not deletes, a network drop)
    # reports why. push.negotiate off: a delete-only push has no negotiation tips, and with it
    # on git leads with a recovered "--negotiate-only" fatal. Given the sha the caller read, the
    # delete is leased on it too: a ref that moved since is never deleted.
    # (a third argument `leased` leases it on ABSENCE when <observed> is empty: the ref was read and
    # was not there, so one that appears before the push is not deleted)
    if [ -n "$observed" ] || [ "${3:-}" = leased ]; then lease="--force-with-lease=${ref}:${observed}"; fi
    if [ -n "$_claim_minted" ]; then
        # A minted release never deletes -- the tombstone IS the point (it reserves the id)
        _claim_drop_err="a minted release writes a tombstone, never a delete"
    else
        if del_err=$(git -c push.negotiate=false push ${lease:+"$lease"} origin ":${ref}" 2>&1 >/dev/null); then
            _claim_drop_how=deleted
            return 0
        fi
        _claim_drop_err=$(_claim_push_reason "$del_err")
        case "$del_err" in
            *"stale info"*)   # the lease refused: the ref is no longer what was read (gone, or another claim)
                _claim_drop_err="${_claim_drop_err}; claim/${id} moved since it was read, left alone"
                return 1 ;;
        esac
    fi
    cur=$(_claim_git_sha "$id") || cur=""
    [ -n "$cur" ] || return 1   # nothing there to tombstone, or origin unreachable: the delete's reason stands
    if [ -n "$lease" ] && [ "$observed" != "$cur" ]; then
        _claim_drop_err="${_claim_drop_err}; claim/${id} moved since it was read, left alone"
        return 1
    fi
    subj=$(_claim_git_subject "$id" "$cur")
    # (an ordinary tombstone is upgraded by a minted release; a minted one is left as it is)
    if devloop_claim_is_tombstone "$subj" && { [ -z "$_claim_minted" ] || devloop_claim_minted_number "$subj" >/dev/null; }; then _claim_drop_how=already; return 0; fi
    # the tombstone: a commit on the empty tree, force-pushed over the claim it read -- the lease
    # means a release can never clobber a claim it did not read
    tip=$(git commit-tree "$(git hash-object -w -t tree /dev/null)" -m "$(_claim_tomb_msg "$id" "$(_claim_holder_of "$subj")")") \
        || { _claim_drop_err="${_claim_drop_err}; tombstone fallback failed too: could not create the commit"; return 1; }
    if push_err=$(git -c push.negotiate=false push --force-with-lease="${ref}:${cur}" origin "${tip}:${ref}" 2>&1 >/dev/null); then
        _claim_drop_how=tombstone
        return 0
    fi
    _claim_drop_err="${_claim_drop_err}; tombstone fallback failed too: $(_claim_push_reason "$push_err")"
    return 1
}

# _claim_gh_sha <id> -- the sha of the claim ref in CLAIM_GH_REPO; empty/rc 1 when absent
_claim_gh_sha() {
    local out
    out=$(gh api "repos/${CLAIM_GH_REPO}/git/ref/maxine-agents/claim/${1}" --jq '.object.sha' 2>/dev/null) || return 1
    printf '%s' "$out"
}

# _claim_gh_commit_message <sha> -- the first line of that commit's message: a claim is one line, and what follows it is
# neither parsed nor shown
_claim_gh_commit_message() {
    local out
    out=$(gh api "repos/${CLAIM_GH_REPO}/git/commits/${1}" --jq '.message' 2>/dev/null) || return 1
    printf '%s' "${out%%$'\n'*}"
}

# _claim_gh_tomb_sha <id> -- prints the claim ref's sha iff the ref is a tombstone
_claim_gh_tomb_sha() {
    local sha msg
    sha=$(_claim_gh_sha "$1") || return 0
    [ -n "$sha" ] || return 0
    msg=$(_claim_gh_commit_message "$sha") || msg=""
    if devloop_claim_is_tombstone "$msg"; then printf '%s' "$sha"; fi
    return 0
}

# _claim_gh_tomb_tree -- the tree a tombstone sits on: the empty tree, created through POST
# git/trees with the body {"tree":[]}; if the API refuses an empty tree, the base tree of the
# default branch's head instead (the message, not the tree, is what marks a tombstone).
_claim_gh_tomb_tree() {
    local t tip
    t=$(printf '{"tree":[]}' | gh api -X POST "repos/${CLAIM_GH_REPO}/git/trees" --input - --jq '.sha' 2>/dev/null) || t=""
    if [ -n "$t" ]; then printf '%s' "$t"; return 0; fi
    tip=$(_claim_gh_tip) || return 1
    printf '%s' "${tip#*$'\t'}"
}

# _claim_git_tomb_delete <id> <sha> -- delete a tombstone `reap` scanned at <sha>, leased on it:
# git refuses (stale info) if the ref moved since -- a rival that re-claimed the tombstone keeps
# its claim. rc 0 = deleted, 1 = the remote refused the delete, 2 = the ref moved since the scan.
_claim_git_tomb_delete() {
    local id="$1" sha="$2" ref err cur
    ref="refs/maxine-agents/claim/${id}"
    if err=$(git -c push.negotiate=false push --force-with-lease="${ref}:${sha}" origin ":${ref}" 2>&1 >/dev/null); then
        return 0
    fi
    case "$err" in *"stale info"*) return 2 ;; esac
    cur=$(_claim_git_sha "$id") || cur=""
    if [ -n "$cur" ] && [ "$cur" != "$sha" ]; then return 2; fi
    return 1
}

# _claim_gh_tomb_delete <id> <sha> -- the same on the gh backend, holding the claim's turn on <sha>
# (a DELETE has no precondition in the API).
_claim_gh_tomb_delete() {
    local id="$1" sha="$2" rc=0
    _claim_gh_take_turn "$id" "$sha" || return 2
    _claim_gh_release "$id" || rc=1
    _claim_gh_end_turn "$id" "$sha"
    return "$rc"
}

# _claim_gh_drop <id> [observed-sha] -- the drop on the gh backend: every write holds the claim's turn
_claim_gh_drop() {
    local id="$1" observed="${2:-}" cur msg rc=0
    _claim_drop_how=""; _claim_drop_err=""
    cur=$(_claim_gh_sha "$id") || cur=""
    if [ -z "$cur" ]; then
        _claim_drop_err="claim/${id} is absent or unreadable"
        return 1
    fi
    if [ -n "$observed" ] && [ "$observed" != "$cur" ]; then
        _claim_drop_err="claim/${id} moved since it was read, left alone"
        return 1
    fi
    msg=$(_claim_gh_commit_message "$cur") || msg=""
    # (an ordinary tombstone is upgraded by a minted release; a minted one is left as it is)
    if [ -n "$_claim_minted" ] && devloop_claim_minted_number "$msg" >/dev/null; then _claim_drop_how=already; return 0; fi
    if ! _claim_gh_take_turn "$id" "$cur"; then
        _claim_drop_err="claim/${id} moved since it was read, or another session is writing it; left alone"
        return 1
    fi
    _claim_gh_drop_held "$id" "$cur" "$msg" || rc=1
    _claim_gh_end_turn "$id" "$cur"
    return "$rc"
}

# _claim_gh_drop_held <id> <sha> <message> -- delete the claim, else tombstone it; the turn is held
_claim_gh_drop_held() {
    local id="$1" cur="$2" msg="$3" tree new_sha
    if [ -n "$_claim_minted" ]; then
        # A minted release never deletes -- the tombstone IS the point (it reserves the id)
        _claim_drop_err="a minted release writes a tombstone, never a delete"
    else
        if _claim_gh_release "$id"; then _claim_drop_how=deleted; return 0; fi
        _claim_drop_err="the ref delete was refused"
        if devloop_claim_is_tombstone "$msg"; then _claim_drop_how=already; return 0; fi
    fi
    tree=$(_claim_gh_tomb_tree) || { _claim_drop_err="${_claim_drop_err}; tombstone fallback failed too: no tree for the commit"; return 1; }
    new_sha=$(gh api "repos/${CLAIM_GH_REPO}/git/commits" -f message="$(_claim_tomb_msg "$id" "$(_claim_holder_of "$msg")")" -f tree="$tree" -f "parents[]=$cur" --jq '.sha' 2>/dev/null) || new_sha=""
    [ -n "$new_sha" ] || { _claim_drop_err="${_claim_drop_err}; tombstone fallback failed too: could not create the commit"; return 1; }
    if _claim_gh_update_ref "$id" "$new_sha"; then _claim_drop_how=tombstone; return 0; fi
    _claim_drop_err="${_claim_drop_err}; tombstone fallback failed too: the ref update was refused"
    return 1
}

# _claim_gh_claim_over <id> <message> <tombstone-sha> -- claim over a tombstone, holding its turn:
# of two claimers racing over one tombstone exactly one wins the turn. rc 0 = won, rc 1 = lost,
# rc 2 = could not build the commit or the API refused the move.
_claim_gh_claim_over() {
    local id="$1" msg="$2" tomb="$3" tip tree new_sha rc=0
    tip=$(_claim_gh_tip) || return 2
    tree="${tip#*$'\t'}"
    [ -n "$tree" ] || return 2
    new_sha=$(gh api "repos/${CLAIM_GH_REPO}/git/commits" -f message="$msg" -f tree="$tree" -f "parents[]=$tomb" --jq '.sha' 2>/dev/null) || return 2
    [ -n "$new_sha" ] || return 2
    _claim_gh_take_turn "$id" "$tomb" || return 1
    _claim_gh_update_ref "$id" "$new_sha" || rc=2
    _claim_gh_end_turn "$id" "$tomb"
    return "$rc"
}

# =============================================================================
# guard: whose card is it? The one answer the merge queue, kanban.sh and the loop act on.
# =============================================================================

# _claim_ls <remote> <ref>... -- one bounded read of those refs
_claim_ls() { GIT_TERMINAL_PROMPT=0 devloop_bounded "$CLAIM_READ_TIMEOUT" git ls-remote -- "$@" 2>/dev/null </dev/null; }

# _claim_ask <id> [<branch> <its remote>] -- one read of the remote (a second one fetches a claim commit made elsewhere, or
# reads the branch where its remote is not origin, which holds the claims). Sets
#   ask_state   mine: the rule of heartbeat and release, whatever the lease; free: no claim, a tombstone, or another
#               session's claim past its lease; foreign: another session's live claim; unreadable: anything unclear
#   ask_holder  the live claim's holder; ask_why: why the state is unreadable
#   ask_tip     the remote head of <branch>; ask_head: the same when this clone neither pushed it nor builds on it
_claim_ask() {
    local id="$1" branch="${2:-}" rmt="${3:-origin}" out sha="" msg at lease epoch=0 limit=" (CLAIM_READ_TIMEOUT, now ${CLAIM_READ_TIMEOUT} s, is the limit of one read)"
    local c_ref="refs/maxine-agents/claim/${id}" b_ref="${branch:+refs/heads/$branch}"
    ask_state=unreadable; ask_holder=""; ask_tip=""; ask_head=""; ask_why=""
    git rev-parse --git-dir >/dev/null 2>&1 || { ask_why="not in a git repository"; return 0; }
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || { ask_why="CLAIM_GH_REPO is set but gh is not on PATH"; return 0; }
        # a listing answers an absent ref with an empty list; a read of the ref itself fails for it as for a dead network
        out=$(devloop_bounded "$CLAIM_READ_TIMEOUT" gh api "repos/${CLAIM_GH_REPO}/git/matching-refs/maxine-agents/claim/${id}" --jq '.[] | [.object.sha, .ref] | @tsv' 2>/dev/null </dev/null) \
            || { ask_why="GitHub did not answer$limit"; return 0; }
        sha=$(printf '%s\n' "$out" | awk -v r="refs/maxine-agents/claim/${id}" '$2 == r { print $1; exit }')
    fi
    if ! git remote get-url origin >/dev/null 2>&1; then
        c_ref=""   # claims over git live on origin alone
        if [ -n "$b_ref" ] && [ "$rmt" = origin ]; then
            [ -z "$(git remote 2>/dev/null || echo '?')" ] \
                || { ask_why="no remote is named origin and none is chosen (git config checkout.defaultRemote <name>), so the head of ${branch} cannot be read"; return 0; }
            b_ref=""   # a clone with no remote at all has no head to ask about
        fi
    fi
    [ -z "${CLAIM_GH_REPO:-}" ] || c_ref=""
    out=""
    if [ -n "$c_ref" ] && [ "$rmt" != origin ]; then
        out=$(_claim_ls origin "$c_ref") || { ask_why="the remote did not answer$limit"; return 0; }
        c_ref=""
    fi
    if [ -n "$c_ref$b_ref" ]; then
        out="$out"$'\n'$(_claim_ls "$rmt" ${c_ref:+"$c_ref"} ${b_ref:+"$b_ref"}) || { ask_why="the remote did not answer$limit"; return 0; }
    fi
    [ -n "${CLAIM_GH_REPO:-}" ] || sha=$(printf '%s\n' "$out" | awk -v r="refs/maxine-agents/claim/${id}" '$2 == r { print $1; exit }')
    if [ -n "$b_ref" ]; then
        ask_tip=$(printf '%s\n' "$out" | awk -v r="$b_ref" '$2 == r { print $1; exit }')
        if [ -n "$ask_tip" ] && ! _claim_head_is_ours "$branch" "$ask_tip" "$rmt"; then ask_head="$ask_tip"; fi
    fi
    if [ -z "$sha" ]; then ask_state=free; return 0; fi
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        msg=$(devloop_bounded "$CLAIM_READ_TIMEOUT" gh api "repos/${CLAIM_GH_REPO}/git/commits/${sha}" --jq '.message' 2>/dev/null </dev/null) || msg=""
        msg="${msg%%$'\n'*}"
    else
        msg=$(_claim_git_subject "$id" "$sha")
    fi
    if [ -z "$msg" ]; then ask_why="the claim's commit could not be read$limit"; return 0; fi
    if devloop_claim_is_tombstone "$msg"; then ask_state=free; return 0; fi
    case "$msg" in "claim ${id} by "*) ask_holder=$(_claim_holder_of "$msg") ;; esac
    if [ -z "$ask_holder" ]; then ask_why="the claim's message names no holder"; return 0; fi
    if _claim_holder_is_self "$ask_holder"; then ask_state=mine; return 0; fi
    at=$(printf '%s' "$msg" | sed -n 's/^claim [^ ]* by [^ ]* at \([0-9TZ:-]*\) .*/\1/p')
    lease=$(printf '%s' "$msg" | sed -n 's/.*(lease \([0-9][0-9]*\)h).*/\1/p')
    [ -z "$at" ] || epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$at" +%s 2>/dev/null || date -d "$at" +%s 2>/dev/null || echo 0)
    if [ "$epoch" -eq 0 ] || [ -z "$lease" ]; then ask_why="the claim's time or lease cannot be read"; return 0; fi
    if [ $(($(date -u +%s) - epoch)) -gt $((10#$lease * 3600)) ]; then ask_state=free; ask_holder=""; return 0; fi
    # an expired claim is free whoever held it, so only a live one needs the token (the library says which file to repair)
    devloop_machine_token >/dev/null || { ask_why="this machine has no token to compare the holder with (see above)"; return 0; }
    ask_state=foreign
}

# _claim_head_is_ours <branch> <sha> <remote> -- rc 0 when this clone pushed <sha> to <branch> there, builds on it or
# adopted it: the local branch holds it or once did, a push moved the remote-tracking ref to it (a fetch is no evidence), or
# the push timer, the queue or `guard --adopt` recorded it (the queue before it pushes, since a push whose answer is lost
# moves no tracking ref; the timer's and the queue's records also serve a clone that tracks no lane branch).
_claim_head_is_ours() {
    local d
    git merge-base --is-ancestor "$2" "refs/heads/$1" 2>/dev/null && return 0
    git reflog show --format=%H "refs/heads/$1" -- 2>/dev/null | grep -qxF -- "$2" && return 0
    git reflog show --format='%H %gs' "refs/remotes/$3/$1" -- 2>/dev/null | grep -qxF -- "$2 update by push" && return 0
    d=$(git rev-parse --git-common-dir 2>/dev/null)/maxine-agents
    cat "$d"/branch-push/b.* 2>/dev/null | grep -qxF -- "sha=$2" && return 0
    _claim_head_unanswered "$2" && return 0
    cat "$d"/swarm/spec-* 2>/dev/null | cut -f2 | grep -qxF -- "$2" && return 0
    cat "$d"/swarm/lanes/*.json 2>/dev/null | grep -qF -- "\"head\":\"$2\"" && return 0
    _claim_head_set_aside "$1" "$2"
}
_claim_head_unanswered() { cat "$(git rev-parse --git-common-dir 2>/dev/null)"/maxine-agents/swarm/pushing-* 2>/dev/null | grep -qxF -- "$1"; }   # the queue's record
_claim_head_set_aside() { grep -qF -- "the remote head $2 of $1	" "$(_claim_log)" 2>/dev/null; }   # by `guard --adopt`

# _claim_log -- the clone's log of claims reaped and adopted, one tab-separated line each
_claim_log() { printf '%s/.claude/.claim-reap.log' "$(_kanban_repo_root)"; }

# _claim_shown <holder> -- the holder as a message may name it. The published form carries a random token and a session
# id; one in another form (an old "<host>/<user>/<id>") is named by its checksum, so no host or account is printed.
_claim_shown() {
    if printf '%s\n' "$1" | LC_ALL=C grep -Eq '^[A-Za-z0-9]+/agent(/[A-Za-z0-9._-]+)?$'; then
        printf '%s' "$1"
    else
        printf 'old-form-%s' "$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
    fi
}

# _claim_held_key <holder> -- the value `--facts` names a holder by and `--held-by` takes. No message shows it, so the text
# of a refusal does not hand over a way past it that nothing records.
_claim_held_key() { printf 'held by %s' "$1" | cksum | cut -d' ' -f1; }

# _claim_guard_adopt <branch> -- after _claim_ask: go on past what stops this step and record it, in the log, which keeps
# every record and is what the head is known by later, and in the lane's journal, whose one field shows the last.
# A claim changes hands by adopt's own rule only; one that rule refuses stays as it is, and only this step goes on.
_claim_guard_adopt() {
    # adopt makes about eleven calls, and one cut in the middle would leave its turn on the claim behind
    local what="" me limit=$((10#$CLAIM_READ_TIMEOUT * 12))
    me=$(devloop_session_identity) || return 1
    if [ "$ask_state" = foreign ]; then
        what="adopted the claim of $(_claim_shown "$ask_holder")"
        if (cmd=adopt; _claim_may_take "$ask_holder"); then
            devloop_bounded "$limit" "$_claim_dir/${0##*/}" adopt "$card" >&2 </dev/null \
                || { [ $? -ne 124 ] || echo "claim-card: adopt ${card} did not end within ${limit} s, 12 times CLAIM_READ_TIMEOUT (now ${CLAIM_READ_TIMEOUT} s)" >&2; return 1; }
            ask_holder="$me"
        fi
    fi
    if [ -n "$ask_head" ]; then what="${what:+$what and }set aside the remote head $ask_head of $1"; fi
    [ -n "$what" ] || return 0
    mkdir -p "$(dirname "$(_claim_log)")" && printf '%s\tadopted\t%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$card" "$what" "$me" >> "$(_claim_log)" || return 1
    "$_claim_dir/swarm-lane.sh" set "$card" "progress=$what by $me at $(date -u +%FT%TZ)" >/dev/null || return 1
}

# A repo that has not opted in is never written to.
case "$cmd" in
claim|heartbeat|release|adopt) _kanban_require_optin ;;
guard) case " $* " in *" --adopt "*) _kanban_require_optin ;; esac ;;
reap) case " $* " in *" --apply "*) _kanban_require_optin ;; esac ;;
esac

# Every command that writes a holder needs the machine token; without one it would
# publish an identity no later call could match. Refuse before touching the remote.
case "$cmd" in
claim|heartbeat|release|adopt)
    devloop_machine_token >/dev/null || die "$cmd: refusing -- no machine token (see above); nothing was published"
    ;;
reap)   # a dry run only reports; --apply writes tombstones that name this session
    case " $* " in
    *" --apply "*) devloop_machine_token >/dev/null || die "reap: refusing -- no machine token (see above); nothing was published" ;;
    esac
    ;;
esac

case "$cmd" in
claim)
    [ -n "$card" ] || die "claim requires a CARDID (e.g. FIX26)"
    _kanban_default_branch >/dev/null
    git fetch --quiet -- origin "$_KANBAN_DEFAULT_BRANCH" 2>/dev/null || true
    # Readiness gate: a BACKLOG card that exists but is not ready (unmet
    # deps / open gate / already claimed / capability-blocked) is refused
    # BEFORE any claim attempt -- distinct from "lost race". Claiming an id
    # with no card file stays allowed (number reservation).
    claim_source=$(_kanban_effective_source "") || claim_source=files
    cardfile=""
    if [ "$claim_source" = refs ]; then
        # refs mode: the card lives on the tracker remote, so backlog_file_for
        # (a kanban/ glob) always comes back empty and the gate below would
        # silently never run -- exactly how a dep-blocked card that `ready`
        # withholds could still be claimed. Materialize the payload and apply
        # the refs-plane readiness composition (shared claim/gate/caps
        # invariants; deps resolved against card refs).
        refs_gate_tmp=$(mktemp "${TMPDIR:-/tmp}/devloop-claim-gate.XXXXXX") || refs_gate_tmp=""
        if [ -n "$refs_gate_tmp" ]; then
            if refs_body_only "$card" > "$refs_gate_tmp" 2>/dev/null && [ -s "$refs_gate_tmp" ]; then
                if [ "$(_refs_state "$card")" = "backlog" ] \
                    && ! _refs_card_ready "$refs_gate_tmp" "$card"; then
                    echo "claim-card: refusing -- ${card} is not ready:" >&2
                    _refs_block_reasons "$refs_gate_tmp" "$card" | sed 's/^/  - /' >&2
                    echo "  pick a ready card (scripts/claim-card.sh ready) -- this is NOT a lost race." >&2
                    rm -f "$refs_gate_tmp"
                    exit 1
                fi
                # A card ref exists: this is a work claim, not a bare number
                # reservation (cardfile stands in for "a card exists" below).
                cardfile="refs:$card"
            fi
            rm -f "$refs_gate_tmp"
        fi
    else
        cardfile=$(backlog_file_for "$card")
        if [ -n "$cardfile" ] && ! card_ready "$cardfile"; then
            echo "claim-card: refusing -- ${card} is not ready:" >&2
            card_block_reasons "$cardfile" | sed 's/^/  - /' >&2
            echo "  pick a ready card (scripts/claim-card.sh ready) -- this is NOT a lost race." >&2
            exit 1
        fi
    fi
    # In issues mode the card's min:<spec> labels gate the claim the way
    # minPlugin: does in the other two planes (card_ready). Fail closed: an id with
    # no Issue at all is a number reservation (allowed), but a lookup or label read
    # that FAILED cannot show the card demands no minimum, so the claim is refused.
    # Called outside $( ) so ISSUES_LAST_ERROR (which tells these apart) survives.
    # Which Issues repo: an explicit one (KANBAN_ISSUES_REPO, else kanban.repo) must be
    # [HOST/]OWNER/REPO or the claim is refused; only with no explicit repo AND an origin
    # that is not a GitHub URL (a local-path origin: no Issues plane, ready lists nothing)
    # is the check skipped, as it is without gh (the source then degrades to files).
    claim_issues_repo=""
    if [ "$claim_source" = issues ] && command -v gh >/dev/null 2>&1 \
        && [ -z "$cardfile" ] && [ "$mint_claim" != 1 ]; then
        claim_explicit_repo="${KANBAN_ISSUES_REPO:-}"
        [ -n "$claim_explicit_repo" ] || claim_explicit_repo=$(devloop_config kanban.repo 2>/dev/null || true)
        if [ -n "$claim_explicit_repo" ]; then
            claim_issues_repo="$claim_explicit_repo"
        else
            case "$(git -C "$(_kanban_repo_root 2>/dev/null || pwd)" remote get-url origin 2>/dev/null || true)" in
                *github.com[:/]*)   # the GitHub URL forms _kanban_issues_repo rewrites
                    claim_issues_repo=$(_kanban_issues_repo 2>/dev/null || true) ;;
            esac
        fi
        if [ -n "$claim_issues_repo" ] && ! _issues_repo_parse "$claim_issues_repo" 2>/dev/null; then
            echo "claim-card: refusing -- the Issues repo '$(printf '%s' "$claim_issues_repo" | tr -c 'A-Za-z0-9._:/-' '?')' (KANBAN_ISSUES_REPO / kanban.repo / origin) is not [HOST/]OWNER/REPO, so ${card}'s min: labels cannot be read" >&2
            echo "  fix the repo name and retry -- this is NOT a lost race." >&2
            exit 1
        fi
    fi
    if [ -n "$claim_issues_repo" ]; then
        claim_lbl_tmp=$(mktemp "${TMPDIR:-/tmp}/devloop-claim-labels.XXXXXX") \
            || die "cannot create a private temp file (mktemp) to read ${card}'s labels"
        claim_lbl_rc=0
        _issues_labels_csv_for_id "$card" > "$claim_lbl_tmp" 2>/dev/null || claim_lbl_rc=$?
        claim_labels=$(cat "$claim_lbl_tmp" 2>/dev/null || true)
        rm -f "$claim_lbl_tmp"
        if [ "$claim_lbl_rc" -ne 0 ]; then
            [ "${ISSUES_LAST_ERROR:-}" = "no Issue found for id:${card}" ] && claim_lbl_rc=0
            if [ "$claim_lbl_rc" -ne 0 ]; then
                echo "claim-card: refusing -- cannot read ${card}'s labels to check its minimum plugin version (min: label): ${ISSUES_LAST_ERROR:-the Issues read failed}" >&2
                echo "  retry once the Issues read works -- this is NOT a lost race." >&2
                exit 1
            fi
        elif ! issues_card_min_ok "$claim_labels"; then
            echo "claim-card: refusing -- ${card} is not ready:" >&2
            issues_card_min_lines "$claim_labels" "$card" | sed 's/^/  - /' >&2
            echo "  pick a ready card (scripts/claim-card.sh ready) -- this is NOT a lost race." >&2
            exit 1
        fi
    fi
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || die "CLAIM_GH_REPO is set but gh is not on PATH"
        msg=$(_claim_gh_msg "$card")
        claim_ok=0
        if _claim_gh_create "$card" "$msg"; then
            claim_ok=1
        else
            rc=$?
            if [ "$rc" -eq 2 ]; then
                die "gh backend error creating the claim ref for ${card} (CLAIM_GH_REPO=${CLAIM_GH_REPO})"
            fi
            # The ref exists; a tombstone is unclaimed -- fast-forward it to this claim
            tomb_sha=$(_claim_gh_tomb_sha "$card")
            if [ -n "$tomb_sha" ]; then
                # A minted tombstone is TAKEN for the id-mint
                if [ "$mint_claim" -eq 1 ]; then
                    # fail closed: a tombstone whose message cannot be read again may be a minted one
                    mint_msg=$(_claim_gh_commit_message "$tomb_sha") || mint_msg=""
                    if [ -z "$mint_msg" ]; then
                        echo "claim-card: ${card}: cannot re-read the tombstone's message -- treating the id as already minted (a mint never guesses)" >&2
                        exit 1
                    fi
                    if _claim_mint_taken "$card" "$mint_msg"; then exit 1; fi
                fi
                _claim_gh_claim_over "$card" "$msg" "$tomb_sha" && over_rc=0 || over_rc=$?
                [ "$over_rc" -ne 2 ] || die "gh backend error claiming over the tombstone of ${card} (CLAIM_GH_REPO=${CLAIM_GH_REPO})"
                [ "$over_rc" -ne 0 ] || claim_ok=1
            fi
        fi
        if [ "$claim_ok" -eq 1 ]; then
            echo "claimed ${card} (refs/maxine-agents/claim/${card} @ ${CLAIM_GH_REPO})"
        else
            echo "LOST RACE or already claimed:" >&2
            _claim_gh_message_for "$card" >&2 || true
            exit 1
        fi
    else
        ref="refs/maxine-agents/claim/${card}"
        # A high-entropy per-invocation nonce keeps the commit (and its sha)
        # unique even when two claims for the SAME id land in the same
        # wall-clock second -- without it, a byte-identical commit over the
        # same parent/tree pushes as a fast-forward no-op, silently
        # defeating the race lock (both callers would see "claimed").
        nonce=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
        tip=$(git commit-tree "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH^{tree}" -p "$(git rev-parse "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH")" \
            -m "claim ${card} by $(devloop_session_identity) at $(date -u +%FT%TZ) (lease ${CLAIM_LEASE_HOURS}h) [nonce:${nonce}]")
        claim_ok=0
        if git push origin "${tip}:${ref}" 2>/dev/null; then
            claim_ok=1
        else
            # The ref exists; a tombstone is unclaimed -- take it over, leased on the
            # tombstone it read, so of two claimers racing over one tombstone exactly one wins
            tomb_sha=$(_claim_git_sha "$card") || tomb_sha=""
            tomb_subj=""
            if [ -n "$tomb_sha" ]; then tomb_subj=$(_claim_git_subject "$card" "$tomb_sha"); fi
            # A minted tombstone is TAKEN for the id-mint
            if [ -n "$tomb_subj" ] && _claim_mint_taken "$card" "$tomb_subj"; then exit 1; fi
            if [ -n "$tomb_sha" ] && devloop_claim_is_tombstone "$tomb_subj" \
                && git push --force-with-lease="${ref}:${tomb_sha}" origin "${tip}:${ref}" 2>/dev/null; then
                claim_ok=1
            fi
        fi
        if [ "$claim_ok" -eq 1 ]; then
            echo "claimed ${card} (${ref})"
        else
            echo "LOST RACE or already claimed:" >&2
            git ls-remote origin "refs/maxine-agents/claim/${card}" >&2
            exit 1
        fi
    fi
    # Value-stream: the claim IS the pull event (queue time ends here).
    # Best-effort by vsm.sh's own contract; belt-and-suspenders || true.
    vsm_phase "$card" pull "via=claim-card" || true
    # An id with no backlog card is a deliberate number reservation -- but
    # if it ALSO matches an already-DONE/closed card, the claimer likely
    # believes they hold live work that shipped already. Non-blocking,
    # stderr-only, never touches the exit code.
    if [ -z "$cardfile" ]; then
        if done_match=$(_claim_done_match "$card"); then
            printf '# note: %s matches a DONE card (%s) -- this claim is a number reservation, not a work claim\n' \
                "$card" "$done_match" >&2
        fi
    fi
    ;;
check)
    [ -n "$card" ] || die "check requires a CARDID"
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || die "CLAIM_GH_REPO is set but gh is not on PATH"
        if msg=$(_claim_gh_message_for "$card"); then
            # A tombstone is unclaimed, and says nothing
            ! devloop_claim_is_tombstone "$msg" || exit 1
            echo "claimed: ${msg}"
        else
            echo "unclaimed"
            exit 1
        fi
    else
        line=$(git ls-remote origin "refs/maxine-agents/claim/${card}" | awk -v r="refs/maxine-agents/claim/${card}" '$2 == r { print; exit }' || true)
        if [ -z "$line" ]; then
            echo "unclaimed"
            exit 1
        fi
        sha="${line%%$'\t'*}"
        git fetch origin "refs/maxine-agents/claim/${card}" --quiet 2>/dev/null || true
        msg=$(git log -1 --format='%s (%cr)' "$sha" 2>/dev/null || echo "(metadata unavailable)")
        # A tombstone is unclaimed, and says nothing
        ! devloop_claim_is_tombstone "$msg" || exit 1
        echo "claimed: ${msg}"
    fi
    ;;
release)
    [ -n "$card" ] || die "release requires a CARDID"
    # Read the claim first -- to refuse another session's LIVE claim without --force, and
    # to lease the drop on what was read (a claim that lands in between is never deleted or
    # tombstoned; a ref read as ABSENT is leased on absence). A FAILED read is not "nothing there":
    # git: a failed ls-remote stops the release; any backend: a claim whose holder cannot be read is
    # refused without --force. (The gh API cannot tell a 404 from a failed read, so an unreadable gh
    # ref counts as absent -- and its DELETE has no precondition either.)
    rel_sha=""; rel_msg=""; rel_holder=""; rel_lease=""
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || die "CLAIM_GH_REPO is set but gh is not on PATH"
        rel_sha=$(_claim_gh_sha "$card") || rel_sha=""
        if [ -n "$rel_sha" ]; then rel_msg=$(_claim_gh_commit_message "$rel_sha") || rel_msg=""; fi
    else
        if rel_out=$(git ls-remote origin "refs/maxine-agents/claim/${card}" 2>&1); then
            rel_sha=$(printf '%s\n' "$rel_out" | awk -v r="refs/maxine-agents/claim/${card}" '$2 == r { print $1; exit }')
            rel_lease=leased
        else
            die "release: cannot read claim/${card} on origin: $(_claim_push_reason "$rel_out")"
        fi
        if [ -n "$rel_sha" ]; then rel_msg=$(_claim_git_subject "$card" "$rel_sha"); fi
    fi
    if [ -n "$rel_sha" ] && [ -z "$rel_msg" ] && [ "$force" -eq 0 ]; then
        die "release: cannot read the holder of claim/${card} (use --force)"
    fi
    if [ -n "$rel_msg" ] && ! devloop_claim_is_tombstone "$rel_msg"; then rel_holder=$(_claim_holder_of "$rel_msg"); fi
    if [ -n "$rel_holder" ] && [ "$force" -eq 0 ] && ! _claim_holder_is_self "$rel_holder"; then
        die "release: not your claim: held by ${rel_holder} (use --force)"
    fi
    # delete the ref; if the host refuses the delete, force-update it to a tombstone
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        _claim_gh_drop "$card" "$rel_sha" || die "release failed for ${card} (CLAIM_GH_REPO=${CLAIM_GH_REPO}): ${_claim_drop_err}"
    else
        _claim_git_drop "$card" "$rel_sha" "$rel_lease" || die "release failed for ${card}: ${_claim_drop_err}; the claim, if held, stays until its lease expires and reap clears it"
    fi
    case "$_claim_drop_how" in
        tombstone) if [ -n "$_claim_minted" ]; then echo "released ${card} (minted ${_claim_minted})"; else echo "released ${card} (tombstone: delete refused)"; fi ;;
        already)   if [ -n "$_claim_minted" ]; then echo "released ${card} (minted ${_claim_minted})"; else echo "released ${card} (already a tombstone: delete refused)"; fi ;;
        *)         if [ -z "$rel_sha" ] && [ -z "${CLAIM_GH_REPO:-}" ]; then echo "released ${card} (was not claimed)"; else echo "released ${card}"; fi ;;
    esac
    ;;
list)
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || die "CLAIM_GH_REPO is set but gh is not on PATH"
        out=$(_claim_gh_list_refs) || out=""
        [ -z "$out" ] && exit 0
        while IFS=$'\t' read -r id _sha msg; do
            [ -z "$id" ] && continue
            devloop_claim_is_tombstone "$msg" && continue   # a tombstone is not a claim
            echo "${id}: ${msg}"
        done <<EOF
$out
EOF
    else
        ls_out=$(git ls-remote origin "refs/maxine-agents/claim/*")
        [ -z "$ls_out" ] && exit 0
        while IFS=$'\t' read -r sha ref; do
            [ -z "$sha" ] && continue
            git fetch origin "${ref}" --quiet 2>/dev/null || true
            msg=$(git log -1 --format='%s (%cr)' "$sha" 2>/dev/null || echo "?")
            devloop_claim_is_tombstone "$msg" && continue   # a tombstone is not a claim
            echo "${ref#refs/maxine-agents/claim/}: ${msg}"
        done <<EOF
$ls_out
EOF
    fi
    ;;
ready)
    # The "what can I pull right now" command -- backlog cards whose deps
    # are done, gates clear, capabilities satisfied, and unclaimed.
    # Every branch prints a leading `# source: <mode>` line on
    # STDERR (never stdout -- stdout stays bare ids, rarest-first, for
    # scripting), so a human or script can tell which source actually
    # answered even under `2>&1`.
    source_mode=$(_kanban_effective_source "${card:-}") \
        || die "ready: unknown argument '${card}' (usage: ready [--source=files|issues|refs])"
    echo "# source: ${source_mode}" >&2
    if [ "$source_mode" = files ]; then
        root=$(_kanban_repo_root)
        if [ ! -d "$root/kanban" ]; then
            echo "# kanban: no kanban plane initialized at ${root}/kanban -- run kanban-init, or file the first card with scripts/file-card.sh" >&2
            exit 0
        fi
        list_ready
    elif [ "$source_mode" = refs ]; then
        refs_list_ready
    else
        issues_list_ready
    fi
    ;;
heartbeat|adopt)
    # Refresh the timestamp on a claim THIS session holds, so an active
    # long-running session's claim doesn't look stale to the reaper.
    # Refuses if the stored holder doesn't match this session's identity.
    # `adopt` is the same write for a claim of ANOTHER session of this machine token and
    # user -- a crashed session's, taken over by the session that replaces it.
    [ -n "$card" ] || die "$cmd requires a CARDID"
    my_id=$(devloop_session_identity)
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || die "CLAIM_GH_REPO is set but gh is not on PATH"
        hb_sha=$(_claim_gh_sha "$card") || hb_sha=""
        [ -n "$hb_sha" ] && msg=$(_claim_gh_commit_message "$hb_sha") || die "$cmd: no claim ref found for ${card} -- nothing to refresh"
        ! devloop_claim_is_tombstone "$msg" || die "$cmd: ${card} is not claimed (claim/${card} is a release tombstone)"
        holder=$(printf '%s' "$msg" | sed -n 's/claim [^ ]* by \([^ ]*\) at.*/\1/p')
        _claim_may_take "$holder" || die "$cmd: refusing -- claim/${card} is held by '${holder}', not this session ('${my_id}')"
        lease=$(printf '%s' "$msg" | sed -n 's/.*lease \([0-9]*\)h.*/\1/p')
        [ -n "$lease" ] || lease="$CLAIM_LEASE_HOURS"
        new_holder=$(_claim_new_holder "$holder")
        new_msg="$(_claim_gh_msg "$card" "$new_holder" "$lease")$(_claim_since_kept "$holder" "$new_holder" "$msg")"
        tip=$(_claim_gh_tip) || die "$cmd: could not resolve ${CLAIM_GH_REPO}'s default branch tip"
        sha="${tip%%$'\t'*}"
        tree="${tip#*$'\t'}"
        new_sha=$(gh api "repos/${CLAIM_GH_REPO}/git/commits" -f message="$new_msg" -f tree="$tree" -f "parents[]=$sha" --jq '.sha' 2>/dev/null) \
            || die "$cmd: could not create a refreshed commit for claim/${card}"
        _claim_gh_take_turn "$card" "$hb_sha" || die "$cmd: claim/${card} moved since it was read, or another session is writing it -- not refreshed"
        hb_rc=0
        _claim_gh_update_ref "$card" "$new_sha" || hb_rc=1
        _claim_gh_end_turn "$card" "$hb_sha"
        [ "$hb_rc" -eq 0 ] || die "$cmd: ref update failed for claim/${card}"
        _claim_took "$holder"
    else
        ref="refs/maxine-agents/claim/${card}"
        line=$(git ls-remote origin "refs/maxine-agents/claim/${card}" | awk -v r="refs/maxine-agents/claim/${card}" '$2 == r { print; exit }' || true)
        [ -n "$line" ] || die "$cmd: no claim ref found for ${card} -- nothing to refresh"
        sha="${line%%$'\t'*}"
        git fetch origin "${ref}" --quiet 2>/dev/null || true
        _kanban_default_branch >/dev/null
        git fetch --quiet -- origin "$_KANBAN_DEFAULT_BRANCH" 2>/dev/null || true
        msg=$(git log -1 --format='%s' "$sha" 2>/dev/null || true)
        [ -n "$msg" ] || die "$cmd: cannot read commit message for claim/${card}"
        ! devloop_claim_is_tombstone "$msg" || die "$cmd: ${card} is not claimed (claim/${card} is a release tombstone)"
        holder=$(printf '%s' "$msg" | sed -n 's/claim [^ ]* by \([^ ]*\) at.*/\1/p')
        _claim_may_take "$holder" || die "$cmd: refusing -- claim/${card} is held by '${holder}', not this session ('${my_id}')"
        lease=$(printf '%s' "$msg" | sed -n 's/.*lease \([0-9]*\)h.*/\1/p')
        [ -n "$lease" ] || lease="$CLAIM_LEASE_HOURS"
        new_holder=$(_claim_new_holder "$holder")
        new_tip=$(git commit-tree "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH^{tree}" -p "$(git rev-parse "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH")" \
            -m "claim ${card} by ${new_holder} at $(date -u +%FT%TZ) (lease ${lease}h)$(_claim_since_kept "$holder" "$new_holder" "$msg")")
        if git push --force-with-lease="${ref}:${sha}" origin "${new_tip}:${ref}" 2>/dev/null; then
            _claim_took "$holder"
        else
            die "$cmd: push failed for claim/${card} -- it moved since it was read, or the remote refused the write"
        fi
    fi
    ;;
guard)
    # guard <id> [<branch>|-] [--adopt] -- asked before a step that starts or lands work on the card. <branch>
    # is the lane's branch, by default the one its journal names; `-` asks about the claim alone. Exit 0: go on, nothing
    # printed. 19: another session holds a live claim, or somebody else's commit is the branch's head on the remote.
    # 14: it cannot be told. --adopt goes on past a 19 and records it. Three options are the queue's: --facts prints
    # holder=<a key for the live claim's> and head=<the one a push may replace> on stdout, with an exit 19 too;
    # --held-by=<key> takes a claim of the holder that --facts gave that key for this session's own; --remote=<name> is the
    # remote the lane is pushed to, by default the one of the default branch.
    card=""; guard_branch=""; guard_adopt=0; guard_print=0; guard_held=""; guard_remote=""; guard_rc=0
    shift
    for _cl_arg in "$@"; do
        case "$_cl_arg" in
            --adopt)  guard_adopt=1 ;;
            --facts)  guard_print=1 ;;
            --held-by=*) guard_held="${_cl_arg#*=}" ;;
            --remote=*) guard_remote="${_cl_arg#*=}" ;;
            *)        if [ -z "$card" ]; then card="$_cl_arg"; else guard_branch="$_cl_arg"; fi ;;
        esac
    done
    [ -n "$card" ] || die "guard requires a CARDID"
    case "$guard_branch" in
        "") guard_branch=$("$_claim_dir/swarm-lane.sh" get "$card" branch 2>/dev/null) || guard_branch="" ;;
        -)  guard_branch="" ;;
    esac
    [ -n "$guard_remote" ] || guard_remote=$(devloop_default_remote)
    # read before the question, so that it can never be a head that arrived after it
    guard_seen=""; [ -z "$guard_branch" ] || guard_seen=$(git rev-parse --verify -q "refs/remotes/$guard_remote/$guard_branch") || guard_seen=""
    _claim_ask "$card" "$guard_branch" "$guard_remote"
    if [ "$ask_state" = unreadable ]; then
        echo "claim-card: cannot tell whose card ${card} is: ${ask_why} -- stopped, nothing was changed; run it again once it can be read" >&2
        exit 14
    fi
    if [ "$ask_state" = foreign ] && [ "$(_claim_held_key "$ask_holder")" = "$guard_held" ]; then ask_state=mine; fi
    if [ "$guard_adopt" -eq 1 ]; then
        _claim_guard_adopt "$guard_branch" || { echo "claim-card: ${card} was not adopted, or the adoption was not recorded -- stopped" >&2; exit 14; }
    else
        if [ "$ask_state" = foreign ]; then
            guard_rc=19
            guard_who=$(_claim_shown "$ask_holder")
            echo "claim-card: ${card} is held by another session: ${guard_who} -- stopped, nothing was changed" >&2
            if (cmd=adopt; _claim_may_take "$ask_holder"); then
                echo "  session ${guard_who##*/} carries this machine's token but may be live in another clone or on another machine: only when it is gone, or was this one before a /clear, take the card over with claim-card.sh adopt ${card}" >&2
            else
                echo "  leave the card to it; --adopt lets this one step go on and records that in the lane's journal" >&2
            fi
        fi
        if [ -n "$ask_head" ]; then
            guard_rc=19
            echo "claim-card: the head of ${guard_branch} on the remote is ${ask_head}, a commit this clone neither pushed nor builds on -- stopped, nothing was changed" >&2
            echo "  to keep it, fetch it (git fetch ${guard_remote} ${guard_branch}), bring it into the local ${guard_branch} (fast-forward or rebase) and run this again" >&2
            echo "  --adopt goes on WITHOUT it: the queue then replaces it by the local branch, and if no other branch on the remote holds it only its sha is left, in the lane's journal and in .claude/.claim-reap.log" >&2
        fi
    fi
    if [ "$guard_print" -eq 1 ]; then
        # the head on the remote; where the remote-tracking ref shows another, the tracking ref's, so that a push leased on it
        # is refused as git's plain lease refuses it, unless this one was set aside or is the queue's own whose push went unanswered
        if [ -n "$ask_tip" ] && [ -n "$guard_seen" ] && ! _claim_head_unanswered "$ask_tip" && ! _claim_head_set_aside "$guard_branch" "$ask_tip"; then ask_tip="$guard_seen"; fi
        printf 'holder=%s\nhead=%s\n' "${ask_holder:+$(_claim_held_key "$ask_holder")}" "$ask_tip"
    fi
    exit "$guard_rc"
    ;;
reap)
    # Scan all claim/* refs; release any that are BOTH lease-expired AND
    # show no activity (no matching remote branch or open PR -- checked
    # against the code's own `origin`, regardless of claim backend).
    # Conservative: when in doubt, do NOT reap. Dry-run by default; --apply
    # actually releases. Every applied reap is logged to
    # .claude/.claim-reap.log.
    apply=0
    case "${card:-}" in
        --apply) apply=1 ;;
        "")      ;;
        *)       die "reap: unknown option '${card}'" ;;
    esac

    repo_root=$(_kanban_repo_root)
    audit_log=$(_claim_log)
    now_epoch=$(date -u +%s)

    # open PRs live in the CODE repo (origin), not gh's default (a fork's parent)
    reap_slug=$(devloop_origin_slug "$repo_root" 2>/dev/null) || reap_slug=""
    # gh is usable iff a real API read answers: a bounded `gh api user --jq .login`. NOT `gh auth status`
    # -- on a host whose proxy injects the credentials it prints "Failed to log in" while the API works
    gh_ok=0
    if command -v gh >/dev/null 2>&1; then
        # (the EXIT STATUS decides: gh prints an HTTP error's JSON body on stdout, so a non-empty
        # answer alone would read a 401 as "usable")
        if gh_login=$(devloop_bounded 30 gh api user --jq .login 2>/dev/null </dev/null) && [ -n "$gh_login" ]; then
            gh_ok=1
        fi
    fi

    reaped=0; skipped=0; active_count=0
    tomb_ids=""

    echo "claim-card reap -- mode: $([ "$apply" -eq 1 ] && echo APPLY || echo dry-run)"
    echo "----"

    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || die "CLAIM_GH_REPO is set but gh is not on PATH"
        claims_listed=1
        refs_out=$(_claim_gh_list_refs) || { refs_out=""; claims_listed=0; }
    else
        ls_raw=$(git ls-remote origin "refs/maxine-agents/claim/*")
        refs_out=""
        while IFS=$'\t' read -r sha ref; do
            [ -z "$sha" ] && continue
            git fetch origin "${ref}" --quiet 2>/dev/null || true
            msg=$(git log -1 --format='%s' "$sha" 2>/dev/null || true)
            refs_out="${refs_out}${ref#refs/maxine-agents/claim/}"$'\t'"${sha}"$'\t'"${msg}"$'\n'
        done <<EOF
$ls_raw
EOF
    fi

    while IFS=$'\t' read -r claim_id claim_sha msg; do
        [ -z "$claim_id" ] && continue
        if [ -z "$msg" ]; then
            echo "  skipping ${claim_id} -- cannot read commit message"
            skipped=$((skipped + 1))
            continue
        fi
        if devloop_claim_is_tombstone "$msg"; then
            # A MINTED tombstone keeps reserving its id for CLAIM_MINTED_KEEP_HOURS (default
            # 48) after the release, so a lagging label index cannot hand the id out again; older
            # ones are reaped like any tombstone (by then the label index has long caught up)
            if devloop_claim_minted_number "$msg" >/dev/null; then
                mint_ts=$(printf '%s' "$msg" | sed -n 's/^released [^ ]* by [^ ]* at \([^ ]*\).*/\1/p')
                mint_epoch=0
                # (GNU `date -d ""` is midnight, so an empty time must not reach the date calls)
                if [ -n "$mint_ts" ]; then
                    mint_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$mint_ts" +%s 2>/dev/null \
                                 || date -d "$mint_ts" +%s 2>/dev/null \
                                 || echo 0)
                fi
                case "${CLAIM_MINTED_KEEP_HOURS:-}" in ''|*[!0-9]*) mint_keep=48 ;; *) mint_keep="$CLAIM_MINTED_KEEP_HOURS" ;; esac
                # (a tombstone whose time cannot be read is reaped like a plain one: epoch 0 is "old")
                if [ $(( ($(date +%s) - mint_epoch) / 3600 )) -lt "$mint_keep" ]; then
                    continue
                fi
            fi
            # Not a claim; handled below, after the live ones
            tomb_ids="${tomb_ids}${claim_id}"$'\t'"${claim_sha}"$'\n'
            continue
        fi
        holder=$(printf '%s' "$msg" | sed -n 's/claim [^ ]* by \([^ ]*\) at.*/\1/p')
        ts=$(printf '%s' "$msg" | sed -n 's/.*at \([^ ]*\) .*/\1/p')
        lease_h=$(printf '%s' "$msg" | sed -n 's/.*lease \([0-9]*\)h.*/\1/p')
        if [ -z "$ts" ] || [ -z "$lease_h" ]; then
            echo "  skipping ${claim_id} -- malformed message (cannot parse ts/lease): ${msg}"
            skipped=$((skipped + 1))
            continue
        fi
        claim_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s 2>/dev/null \
                      || date -d "$ts" +%s 2>/dev/null \
                      || echo 0)
        if [ "$claim_epoch" -eq 0 ]; then
            echo "  skipping ${claim_id} -- cannot parse timestamp: ${ts}"
            skipped=$((skipped + 1))
            continue
        fi
        age_s=$((now_epoch - claim_epoch))
        lease_s=$((lease_h * 3600))
        if [ "$age_s" -le "$lease_s" ]; then
            echo "  active (within lease): ${claim_id} -- holder=${holder}, age=${age_s}s of ${lease_s}s"
            active_count=$((active_count + 1))
            continue
        fi
        age_h=$((age_s / 3600))
        branch_hit=$(git ls-remote --heads origin \
                     | grep "${claim_id}" \
                     | head -1 || true)
        if [ -n "$branch_hit" ]; then
            echo "  active (has branch): ${claim_id} -- holder=${holder}, age=${age_h}h, branch found"
            active_count=$((active_count + 1))
            continue
        fi
        if [ "$gh_ok" -eq 0 ]; then
            echo "  skipping ${claim_id} -- gh unavailable (cannot prove no open PR); holder=${holder}, age=${age_h}h"
            skipped=$((skipped + 1))
            continue
        fi
        # REST, not `gh pr list --json` (GraphQL, refused in cloud sessions): every open PR whose
        # title, body or head ref names the claim (lib/gh-pr-rest.sh), one bounded read. A failed or
        # truncated read, or no repository to ask, is "cannot prove no open PR": the claim is skipped.
        # (With no origin slug gh's own cwd resolution names the repo, as the old `gh pr list` did.)
        # an id outside [A-Za-z0-9_-] (any claim/* ref on origin) skips just this claim: it never reaches the regex
        case "$claim_id" in
            ''|*[!A-Za-z0-9_-]*)
                echo "  skipping ${claim_id} -- id is not [A-Za-z0-9_-]; holder=${holder}, age=${age_h}h"
                skipped=$((skipped + 1))
                continue ;;
        esac
        if [ -z "$reap_slug" ]; then
            reap_slug=$(devloop_bounded 30 gh api 'repos/{owner}/{repo}' --jq .full_name 2>/dev/null </dev/null) || reap_slug=""
        fi
        # (a list, not `find`: whole-token match decided in the filter, since a limit counted on substring matches could stop at a PR; an id outside [A-Za-z0-9_-] never reaches the regex)
        if pr_json=$(MAXINE_AGENTS_PR_TIMEOUT=30 devloop_pr_rest_list "$reap_slug" open "" "" "$(devloop_pr_rest_all_limit)" \
            "select((.title + \" \" + .body + \" \" + .headRefName) | test(\"(^|[^A-Za-z0-9])${claim_id}([^A-Za-z0-9]|\$)\"; \"i\")) | .number" 2>/dev/null); then
            [ -n "$pr_json" ] || pr_json="[]"
        else
            pr_json="ERROR"
        fi
        if [ "$pr_json" = "ERROR" ]; then
            echo "  skipping ${claim_id} -- the open-PR lookup (REST) failed; holder=${holder}, age=${age_h}h"
            skipped=$((skipped + 1))
            continue
        fi
        case "$pr_json" in
            "[]"|"") ;;
            *)
                echo "  active (has open PR): ${claim_id} -- holder=${holder}, age=${age_h}h"
                active_count=$((active_count + 1))
                continue
                ;;
        esac
        if [ "$apply" -eq 1 ]; then
            released=1
            if [ -n "${CLAIM_GH_REPO:-}" ]; then
                _claim_gh_drop "$claim_id" "$claim_sha" || released=0
            else
                _claim_git_drop "$claim_id" "$claim_sha" || released=0
            fi
            if [ "$released" -eq 1 ]; then
                reap_note=""
                [ "$_claim_drop_how" != tombstone ] || reap_note=", tombstone: delete refused"
                echo "  reaped: ${claim_id} -- holder=${holder}, age=${age_h}h, ts=${ts}${reap_note}"
                mkdir -p "$(dirname "$audit_log")" 2>/dev/null || true
                printf '%s\treaped\t%s\t%s\t%sh\t%s\n' \
                    "$(date -u +%FT%TZ)" "${claim_id}" "${holder}" "${age_h}" "${ts}" \
                    >> "$audit_log" 2>/dev/null || true
                reaped=$((reaped + 1))
            else
                echo "  FAILED to reap: ${claim_id} -- release failed: ${_claim_drop_err}" >&2
                skipped=$((skipped + 1))
            fi
        else
            echo "  would reap: ${claim_id} -- holder=${holder}, age=${age_h}h, expired-lease"
            reaped=$((reaped + 1))
        fi
    done <<EOF
$refs_out
EOF

    # Tombstones (released claims whose ref is still on the remote) -- a dry run lists
    # them, --apply deletes them wherever the remote allows deletes, each leased on the sha the
    # scan read (a tombstone a rival re-claimed since is left alone), and says so once where not
    if [ -n "$tomb_ids" ]; then
        if [ "$apply" -eq 1 ]; then
            tomb_deleted=0; tomb_kept=0; tomb_moved=0
            while IFS=$'\t' read -r tomb_id tomb_sha; do
                [ -n "$tomb_id" ] || continue
                if [ -n "${CLAIM_GH_REPO:-}" ]; then
                    _claim_gh_tomb_delete "$tomb_id" "$tomb_sha" && tomb_rc=0 || tomb_rc=$?
                else
                    _claim_git_tomb_delete "$tomb_id" "$tomb_sha" && tomb_rc=0 || tomb_rc=$?
                fi
                case "$tomb_rc" in
                    0) tomb_deleted=$((tomb_deleted + 1)) ;;
                    2) tomb_moved=$((tomb_moved + 1)) ;;
                    *) tomb_kept=$((tomb_kept + 1)) ;;
                esac
            done <<EOF
$tomb_ids
EOF
            [ "$tomb_deleted" -eq 0 ] || echo "  reaped ${tomb_deleted} tombstone(s)"
            [ "$tomb_kept" -eq 0 ] || echo "  ${tomb_kept} tombstone(s) kept: delete refused"
            [ "$tomb_moved" -eq 0 ] || echo "  ${tomb_moved} tombstone(s) kept: moved since it was read"
        else
            echo "  tombstones (released claims whose ref is still on the remote; --apply deletes them where the remote allows):"
            while IFS=$'\t' read -r tomb_id tomb_sha; do
                [ -n "$tomb_id" ] || continue
                echo "    would delete tombstone: ${tomb_id}"
            done <<EOF
$tomb_ids
EOF
        fi
    fi

    # Turns a REST session left behind (it stopped mid-write), judged only on reads that answered:
    # the claim listing above and the turn's own commit. One on a sha the listed claim has left goes
    # if it was made before that listing; one on the claim's current sha goes once it is older than
    # _CLAIM_TURN_TTL_S, since until then its session may still be writing. A failed listing, or a
    # turn whose time cannot be read, keeps the turn.
    if [ -n "${CLAIM_GH_REPO:-}" ] && [ "$claims_listed" -eq 1 ]; then
        turn_refs=$(gh api "repos/${CLAIM_GH_REPO}/git/matching-refs/maxine-agents/claim-turn" --jq '.[] | [.ref, .object.sha] | @tsv' 2>/dev/null) || turn_refs=""
        while IFS=$'\t' read -r turn_ref turn_obj; do
            case "$turn_ref" in refs/maxine-agents/claim-turn/?*/?*) ;; *) continue ;; esac
            turn_rest="${turn_ref#refs/maxine-agents/claim-turn/}"
            turn_id="${turn_rest%/*}"; turn_sha="${turn_rest##*/}"
            turn_cur=$(printf '%s\n' "$refs_out" | awk -F '\t' -v i="$turn_id" '$1 == i { print $2; exit }')
            turn_at=""
            if turn_msg=$(_claim_gh_commit_message "$turn_obj"); then
                turn_at=$(printf '%s' "$turn_msg" | sed -n 's/^turn [^ ]* [^ ]* at \([1-9][0-9]*\)$/\1/p')
            fi
            if [ -z "$turn_at" ]; then
                echo "  turn kept: ${turn_ref} carries no readable time (delete it if it stays)"
                continue
            fi
            if [ "$turn_cur" = "$turn_sha" ]; then
                if [ $((now_epoch - turn_at)) -le "$_CLAIM_TURN_TTL_S" ]; then
                    echo "  turn kept: claim/${turn_id} is still at the sha its turn names, and the turn is fresh"
                    continue
                fi
            elif [ "$turn_at" -ge "$now_epoch" ]; then
                echo "  turn kept: ${turn_ref} was made after the claims were listed"
                continue
            fi
            if [ "$apply" -eq 1 ]; then
                _claim_gh_end_turn "$turn_id" "$turn_sha"
                echo "  deleted a stale turn: ${turn_ref}"
            else
                echo "  would delete a stale turn: ${turn_ref}"
            fi
        done <<EOF
$turn_refs
EOF
    elif [ -n "${CLAIM_GH_REPO:-}" ]; then
        echo "  turns not checked: the claim listing failed"
    fi

    echo "----"
    if [ "$apply" -eq 1 ]; then
        echo "Reaped ${reaped} stale claim(s). Skipped=${skipped} (conservative). Active/fresh=${active_count}."
        echo "Audit log: ${audit_log}"
    else
        echo "${reaped} claim(s) would be reaped. Skipped=${skipped}. Active/fresh=${active_count}. Re-run with --apply to release."
    fi
    ;;
*)
    die "unknown command '$cmd'"
    ;;
esac
