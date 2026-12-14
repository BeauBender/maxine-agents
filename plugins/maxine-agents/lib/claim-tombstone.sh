# shellcheck shell=bash
# lib/claim-tombstone.sh -- the ONE rule that tells a claim-ref TOMBSTONE from a live claim.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe: no
# `declare -A`, no `mapfile`, no `${var^^}`, no process substitution.
# On a host that refuses to delete a remote ref, `claim-card.sh release` force-updates
# refs/maxine-agents/claim/<id> to a tombstone instead: a commit whose message starts
# `released <id> by <releaser> at <ISO-UTC>`. A claim ref is classified by the FIRST WORD of
# its commit message: `released` = tombstone = unclaimed; `claim`, or anything else (an
# unreadable, empty or unknown message included) = held -- the fail-safe side.
# Used by scripts/kanban-lib.sh (_kanban_claimed, the readiness filter), scripts/claim-card.sh
# (every verb) and lib/claims-summary.sh (the Stop-hook summary). Selftest: tests/check-claim-card.sh

# devloop_claim_is_tombstone <subject> -- rc 0 iff the claim commit's subject (or whole message)
# is a tombstone's
devloop_claim_is_tombstone() {
    case "$1" in
        released|released\ *) return 0 ;;
    esac
    return 1
}

# the MINTED tombstone. `file-card.sh` releases the claim of an id it just minted and
# filed as `released <id> by <releaser> at <ISO-UTC> (minted <issue-number>)`: still a tombstone,
# so every ordinary reader and `claim` treat it as FREE, but the id-MINT (`claim-card.sh claim
# --mint`) treats it as TAKEN -- the ref keeps reserving the id after the release, whatever a
# lagging label index says. A forced release of another session's claim appends ` (was <holder>)`
# before it; the `(minted N)` suffix is always last.

# devloop_claim_minted_number <subject> -- prints the issue number and returns 0 iff <subject> is a
# tombstone carrying the `(minted <digits>)` suffix; returns 1, printing nothing, otherwise.
devloop_claim_minted_number() {
    local n
    devloop_claim_is_tombstone "$1" || return 1
    n=$(printf '%s\n' "$1" | sed -n '1s/^released .* (minted \([0-9][0-9]*\))$/\1/p')
    [ -n "$n" ] || return 1
    printf '%s' "$n"
}
