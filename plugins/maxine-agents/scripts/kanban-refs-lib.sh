#!/bin/bash
# scripts/kanban-refs-lib.sh -- git-native refs-backed kanban. Cards live as blobs on refs/maxine-agents/kanban/<id> on a TRACKER
# REMOTE (tracker.remote, default origin; any bare git repo works, so repo-less codebases and shared multi-repo trackers are possible).
# No gh anywhere: bash 3.2 + git IS this backend's whole floor. Encoding: the payload blob is the card .md VERBATIM (front-matter included,
# so card_field/card_deps/card_requires work unchanged on a materialized copy); commit message line 1 is {"id","state","ts","actor"}
# (machine-safe tokens only; the title always comes from the payload); every write chains to the previous tip and every UPDATE is
# compare-and-swap against the observed tip (refstore_publish_cas), creation create-only (refstore_acquire), so `git log <cache-ref>` is
# the card's audit trail: a concurrent loser is REFUSED loudly (REFS_LAST_ERROR names the race; re-sync and retry), never silently orphaned.
# Shared with the other backends (cannot drift): _kanban_claimed, gate_ok / gate_ok_value, caps_satisfied, card_specificity; only
# dependencies resolve against THIS plane (a dep is done iff its card ref's state is "done").
# Discovery: ONE `git fetch --prune <remote> '+refs/maxine-agents/kanban/*:refs/maxine-agents-cache/kanban/*'` refreshes the whole board
# (refs/maxine-agents-cache/* is a non-heads local namespace, invisible to branch tooling). Offline: READS degrade to the stale cache with a loud stderr
# notice; WRITES refuse loudly (rc nonzero), never fabricate, never queue. Globals: REFS_LAST_ERROR (cause), REFS_LAST_ACTION (created|updated). Needs kanban-lib.sh, lib/ref-store.sh, lib/session-id.sh first. bash-3.2-safe; sourced.

REFS_LAST_ERROR=""
REFS_LAST_ACTION=""

# _refs_remote -- the tracker remote (name, path, or URL; git accepts all
# three wherever a remote is expected). The value reaches git as an argument,
# so one git could read as an option (a leading `-`) or a command transport
# (`ext::`) is refused, as is anything that is not a configured remote, an
# existing directory or a URL: rc 1, the reason on stderr, nothing on stdout.
_refs_remote() {
    local r root
    r=$(devloop_config tracker.remote "origin")
    root=$(_kanban_repo_root 2>/dev/null) || root=.
    if _refs_remote_ok "$root" "$r"; then printf '%s\n' "$r"; return 0; fi
    echo "kanban-refs: refusing tracker.remote '$(printf '%s' "$r" | tr -c 'A-Za-z0-9._:/@~+-' '?')': not a configured remote, an existing directory or a URL" >&2
    return 1
}

# _refs_remote_ok <repo-root> <value> -- rc 0 iff <value> is safe to hand git as a remote
_refs_remote_ok() {
    case "$2" in ''|-*|*::*) return 1 ;; esac
    git -C "$1" remote get-url -- "$2" >/dev/null 2>&1 && return 0
    (cd "$1" && [ -d "$2" ]) && return 0
    case "$2" in https://?*|http://?*|ssh://?*|git://?*|file://?*) return 0 ;; esac
    [[ "$2" =~ ^([A-Za-z0-9._-]+@)?[A-Za-z0-9][A-Za-z0-9.-]*:[^:] ]]
}

# _refs_store <refstore-fn> <args...> -- run one ref-store primitive
# against the tracker remote. Subshell so REFSTORE_REMOTE never leaks.
_refs_store() {
    (
        REFSTORE_REMOTE="$(_refs_remote)" || exit 1
        export REFSTORE_REMOTE
        "$@"
    )
}

_REFS_CACHE_PREFIX="refs/maxine-agents-cache/kanban"

# _refs_valid_id <id> -- fail-closed id charset guard for the READ side.
# The write path is protected by ref-store's `git check-ref-format`, but
# the read helpers splice the id into a rev string (`<cache-ref>/<id>` and
# `...^{commit}`), where git's REVISION syntax applies: an id like
# `~1` or `^` silently resolves to a DIFFERENT point in a real
# card's history, so a `depends_on: [~1]` entry would read a stale
# state and misreport a dependency as done. Card ids are
# [A-Za-z0-9._-] by construction (see kanban-schema.md), so anything else
# is refused rather than interpreted.
_refs_valid_id() {
    case "${1:-}" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
        -*) return 1 ;;
        *..*) return 1 ;;
    esac
    return 0
}

# _refs_git <git-args...> -- time-boxed git for this lib's network calls
# (perl alarm first: the macOS floor ships no GNU `timeout`). Without it a
# wedged tracker remote hangs every refs-mode read, including the ones a
# Stop hook and `claim-card.sh ready` make.
_refs_git() {
    local secs="${REFS_TIMEOUT:-15}"
    case "$secs" in ''|*[!0-9]*) secs=15 ;; esac
    if command -v perl >/dev/null 2>&1; then
        perl -e 'alarm shift; exec @ARGV' "$secs" git "$@"
    else
        git "$@"
    fi
}

# _refs_sync -- the one fetch refreshing the local card cache. rc 1 when
# the tracker remote is unreachable (callers decide: stale-read or refuse).
_refs_sync() {
    local root remote
    root=$(_kanban_repo_root) || return 1
    remote=$(_refs_remote) || return 1
    _refs_git -C "$root" fetch --prune "$remote" \
        "+refs/maxine-agents/kanban/*:${_REFS_CACHE_PREFIX}/*" >/dev/null 2>&1
}

# _refs_sync_or_warn -- best-effort sync for READ paths: on failure, one
# loud stderr notice, rc 0 (the stale cache still answers).
_refs_sync_or_warn() {
    _refs_sync && return 0
    echo "kanban-refs: warning -- tracker remote '$(_refs_remote)' unreachable; reading the last-synced cache" >&2
    return 0
}

# _refs_cache_sha <id> -- the cache ref's commit sha: the tip THIS
# session's reads are based on, and therefore the compare-and-swap basis
# for its writes. rc 1 when absent.
_refs_cache_sha() {
    local root ref
    root=$(_kanban_repo_root) || return 1
    ref=$(_refs_cache_ref "$1") || return 1
    git -C "$root" rev-parse --verify --quiet "$ref" 2>/dev/null
}

# _refs_cas_publish <id> <expected-sha> <meta> [<file>] -- CAS write of a
# card ref against the tracker remote. rc 0 landed; rc 10 lost the race
# (sets REFS_LAST_ERROR); rc 1 other failure (caller words the error).
_refs_cas_publish() {
    local id="$1" expected="$2" meta="$3" file="${4:-}" rc
    if [ -n "$file" ]; then
        _refs_store refstore_publish_cas kanban "$id" "$expected" "$meta" "$file"; rc=$?
    else
        _refs_store refstore_publish_cas kanban "$id" "$expected" "$meta"; rc=$?
    fi
    if [ "$rc" = "10" ]; then
        REFS_LAST_ERROR="lost a concurrent-update race for ${id} (another session wrote it first) -- re-run to retry on the new tip"
    fi
    return $rc
}

# _refs_cache_ref <id> -- the local cache ref, rc 1 when absent.
_refs_cache_ref() {
    local root ref
    _refs_valid_id "$1" || return 1
    ref="${_REFS_CACHE_PREFIX}/$1"
    root=$(_kanban_repo_root) || return 1
    git -C "$root" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1 || return 1
    printf '%s' "$ref"
}

# _refs_ids -- every cached card id, one per line (post-sync view).
_refs_ids() {
    local root
    root=$(_kanban_repo_root) || return 1
    git -C "$root" for-each-ref --format='%(refname)' "${_REFS_CACHE_PREFIX}/*" 2>/dev/null \
        | sed "s#^${_REFS_CACHE_PREFIX}/##"
}

# _refs_meta_field <id> <field> -- one field off the metadata line (empty
# when the card or field is absent).
_refs_meta_field() {
    local root ref
    root=$(_kanban_repo_root) || return 1
    ref=$(_refs_cache_ref "$1") || return 1
    git -C "$root" log -1 --format=%s "$ref" 2>/dev/null \
        | sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p'
}

# _refs_state <id> -- the card's current state ("" when absent).
_refs_state() {
    _refs_meta_field "$1" state
}

# _refs_dep_done <id> -- the refs plane's dep-done signal.
_refs_dep_done() {
    [ "$(_refs_state "$1")" = "done" ]
}

# _refs_title_stdin -- delegates to kanban-lib.sh's card_title_stdin, the
# single shared definition of a card's title (callers fall back to the bare
# id when empty). Never re-implement it here: the clobber guard below and
# the groom dupe probe must agree byte-for-byte on what a title is.
_refs_title_stdin() {
    card_title_stdin
}

# _refs_show_payload <id> -- print the cached payload blob, rc 1 absent.
_refs_show_payload() {
    local root ref
    root=$(_kanban_repo_root) || return 1
    ref=$(_refs_cache_ref "$1") || return 1
    git -C "$root" show "${ref}:payload" 2>/dev/null
}

# _refs_meta_line <id> <state> -- build the metadata line (machine-safe
# tokens only; never user text).
_refs_meta_line() {
    local actor
    actor=$(devloop_session_identity 2>/dev/null)
    [ -n "$actor" ] || actor="unknown"
    printf '{"id":"%s","state":"%s","ts":"%s","actor":"%s"}' \
        "$1" "$2" "$(date -u +%FT%TZ)" "$actor"
}

# refs_body_only <id> -- print the card file (front-matter + body,
# verbatim -- the files-mode `show` contract). Best-effort fresh.
refs_body_only() {
    _refs_sync_or_warn
    _refs_show_payload "$1"
}

# refs_card_exists <id> -- rc 0 iff a card ref exists (best-effort fresh).
refs_card_exists() {
    _refs_sync_or_warn
    _refs_cache_ref "$1" >/dev/null 2>&1
}

# refs_all_card_ids -- every card id, one per line. FAIL-CLOSED for the
# id-mint path: rc 1 with no output when the tracker remote is
# unreachable (a mint that can't see existing ids must not guess).
refs_all_card_ids() {
    if ! _refs_sync; then
        REFS_LAST_ERROR="tracker remote '$(_refs_remote)' unreachable -- cannot enumerate ids"
        return 1
    fi
    _refs_ids
}

# refs_upsert_card <file> <state> -- create/refresh the card ref from the
# card file. Refuses offline; refuses to clobber a DIFFERENT card that
# owns the id (title-mismatch guard, the issues backend's mint/claim-race
# posture). Sets REFS_LAST_ACTION=created|updated.
refs_upsert_card() {
    local file="$1" state="$2" id meta cur_title new_title existed=0 expected rc
    REFS_LAST_ERROR=""
    [ -f "$file" ] || { REFS_LAST_ERROR="no such file: $file"; return 1; }
    id=$(_kanban_card_id "$file")
    [ -n "$id" ] || { REFS_LAST_ERROR="card has no resolvable id: $file"; return 1; }
    if ! _refs_sync; then
        REFS_LAST_ERROR="tracker remote '$(_refs_remote)' unreachable -- refusing to write blind"
        return 1
    fi
    if _refs_cache_ref "$id" >/dev/null 2>&1; then
        existed=1
        cur_title=$(_refs_show_payload "$id" | _refs_title_stdin)
        new_title=$(_refs_title_stdin < "$file")
        if [ -n "$cur_title" ] && [ -n "$new_title" ] && [ "$cur_title" != "$new_title" ]; then
            REFS_LAST_ERROR="refusing to clobber ${id}: existing card is titled '${cur_title}', incoming file says '${new_title}'"
            return 1
        fi
    fi
    meta=$(_refs_meta_line "$id" "$state")
    if [ "$existed" = 1 ]; then
        # UPDATE: compare-and-swap against the tip our title-guard read
        # was based on, so two concurrent updates can't silently merge or
        # orphan each other.
        expected=$(_refs_cache_sha "$id")
        if [ -z "$expected" ]; then
            REFS_LAST_ERROR="could not resolve ${id}'s current tip for a safe update"
            return 1
        fi
        _refs_cas_publish "$id" "$expected" "$meta" "$file"; rc=$?
        if [ "$rc" != "0" ]; then
            [ "$rc" = "10" ] || REFS_LAST_ERROR="publish of ${id} failed (tracker remote unreachable?)"
            return 1
        fi
    else
        # CREATE: create-only push -- of two concurrent first-time
        # upserts exactly one wins; the loser is told to re-run (the
        # title guard then applies against what actually landed).
        _refs_store refstore_acquire kanban "$id" "$meta" "$file"; rc=$?
        if [ "$rc" = "10" ]; then
            REFS_LAST_ERROR="${id} was created concurrently by another session -- re-run to update it instead"
            return 1
        elif [ "$rc" != "0" ]; then
            REFS_LAST_ERROR="publish of ${id} failed (tracker remote unreachable or invalid id?)"
            return 1
        fi
    fi
    _refs_sync >/dev/null 2>&1 || true
    # shellcheck disable=SC2034 # outcome global, read by the sourcing script (see the header)
    [ "$existed" = 1 ] && REFS_LAST_ACTION="updated" || REFS_LAST_ACTION="created"
    return 0
}

# refs_set_state <id> <state> -- re-publish metadata with the payload
# byte-unchanged (a state move never rewrites the body).
refs_set_state() {
    local id="$1" state="$2" meta tmp expected rc
    REFS_LAST_ERROR=""
    if ! _refs_sync; then
        REFS_LAST_ERROR="tracker remote '$(_refs_remote)' unreachable -- refusing to write blind"
        return 1
    fi
    if ! _refs_cache_ref "$id" >/dev/null 2>&1; then
        REFS_LAST_ERROR="no card ref for '${id}' on the tracker remote"
        return 1
    fi
    tmp=$(mktemp "${TMPDIR:-/tmp}/devloop-refs-move.XXXXXX") || {
        REFS_LAST_ERROR="mktemp failed"; return 1; }
    if ! _refs_show_payload "$id" > "$tmp"; then
        rm -f "$tmp"
        REFS_LAST_ERROR="could not read ${id}'s payload from the cache"
        return 1
    fi
    expected=$(_refs_cache_sha "$id")
    if [ -z "$expected" ]; then
        rm -f "$tmp"
        REFS_LAST_ERROR="could not resolve ${id}'s current tip for a safe state move"
        return 1
    fi
    meta=$(_refs_meta_line "$id" "$state")
    _refs_cas_publish "$id" "$expected" "$meta" "$tmp"; rc=$?
    if [ "$rc" != "0" ]; then
        rm -f "$tmp"
        [ "$rc" = "10" ] || REFS_LAST_ERROR="publish of ${id} state move failed (tracker remote unreachable?)"
        return 1
    fi
    rm -f "$tmp"
    _refs_sync >/dev/null 2>&1 || true
    return 0
}

# refs_append_body_note <id> <note> -- append one line to the card body
# and re-publish, state unchanged (kanban-recovery's resolve idiom).
refs_append_body_note() {
    local id="$1" note="$2" state tmp meta expected rc
    REFS_LAST_ERROR=""
    if ! _refs_sync; then
        REFS_LAST_ERROR="tracker remote '$(_refs_remote)' unreachable -- refusing to write blind"
        return 1
    fi
    state=$(_refs_state "$id")
    [ -n "$state" ] || { REFS_LAST_ERROR="no card ref for '${id}'"; return 1; }
    tmp=$(mktemp "${TMPDIR:-/tmp}/devloop-refs-note.XXXXXX") || {
        REFS_LAST_ERROR="mktemp failed"; return 1; }
    if ! _refs_show_payload "$id" > "$tmp"; then
        rm -f "$tmp"; REFS_LAST_ERROR="could not read ${id}'s payload"; return 1
    fi
    printf '\n%s\n' "$note" >> "$tmp"
    expected=$(_refs_cache_sha "$id")
    if [ -z "$expected" ]; then
        rm -f "$tmp"; REFS_LAST_ERROR="could not resolve ${id}'s current tip for a safe note append"; return 1
    fi
    meta=$(_refs_meta_line "$id" "$state")
    _refs_cas_publish "$id" "$expected" "$meta" "$tmp"; rc=$?
    if [ "$rc" != "0" ]; then
        rm -f "$tmp"
        # shellcheck disable=SC2034 # outcome global, read by the sourcing script (see the header)
        [ "$rc" = "10" ] || REFS_LAST_ERROR="publish of ${id} note failed (tracker remote unreachable?)"
        return 1
    fi
    rm -f "$tmp"
    _refs_sync >/dev/null 2>&1 || true
    return 0
}

# _refs_card_ready <file> <id> -- the refs-plane readiness composition:
# the SHARED primitives (claim ref, gate, caps) verbatim, deps against
# THIS plane. Mirrors card_ready clause-for-clause (incl. the legacy
# no-front-matter-id rule).
_refs_card_ready() {
    local file="$1" id="$2" deps_out dep
    _kanban_claimed "$id" && return 1
    [ -n "$(card_field "$file" id)" ] || { [ "${_KANBAN_SKIP_MIN:-}" = 1 ] || card_min_ok "$file"; return $?; }
    deps_out=$(card_deps "$file")
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        _refs_dep_done "$dep" || return 1
    done <<EOF
$deps_out
EOF
    gate_ok "$file" || return 1
    caps_satisfied "$file" || return 1
    [ "${_KANBAN_SKIP_MIN:-}" = 1 ] || card_min_ok "$file" || return 1
    return 0
}

# _refs_block_reasons <file> <id> -- card_block_reasons' refs twin: same
# claim/gate/caps lines (shared planes), deps resolved against THIS plane.
# Kept in lockstep with kanban-lib.sh's card_block_reasons by hand -- the
# one divergence is the dep predicate.
_refs_block_reasons() {
    local file="$1" id="$2" dep gate deps_out caps req reqs_out
    if _kanban_claimed "$id"; then
        echo "already claimed (claim/$id exists)"
    fi
    deps_out=$(card_deps "$file")
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        _refs_dep_done "$dep" || echo "waiting on $dep (card ref not state:done)"
    done <<EOF
$deps_out
EOF
    gate=$(card_field "$file" gate)
    if [ -n "$gate" ] && ! gate_ok "$file"; then
        echo "gate not clear: $gate"
    fi
    caps=$(_agent_caps)
    if [ -n "$caps" ]; then
        reqs_out=$(card_requires "$file")
        while IFS= read -r req; do
            [ -z "$req" ] && continue
            printf '%s\n' "$caps" | grep -qx "$req" \
                || echo "missing capability: $req (not in this agent's CLAUDE_AGENT_CAPS)"
        done <<EOF
$reqs_out
EOF
    fi
    card_min_lines "$file" "$id"
}

# _refs_materialize <state> <dir> -- write every <state> card's payload to
# <dir>/<id>.md; prints nothing. (Payloads are verbatim card files, so
# card_field/card_deps/card_ready-style helpers work on the copies.)
_refs_materialize() {
    local state="$1" dir="$2" root id ids
    root=$(_kanban_repo_root) || return 1
    ids=$(_refs_ids)
    [ -n "$ids" ] || return 0
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        _refs_valid_id "$id" || continue
        [ "$(_refs_state "$id")" = "$state" ] || continue
        git -C "$root" show "${_REFS_CACHE_PREFIX}/${id}:payload" > "$dir/${id}.md" 2>/dev/null \
            || rm -f "$dir/${id}.md"
    done <<EOF
$ids
EOF
    return 0
}

# refs_list_ready -- id of every ready backlog card, rarest-first
# (specificity desc, id asc) -- list_ready's exact output contract.
refs_list_ready() {
    local tmp f id
    _refs_sync_or_warn
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-refs-ready.XXXXXX") || return 1
    _refs_materialize backlog "$tmp"
    {
        for f in "$tmp"/*.md; do
            [ -e "$f" ] || continue
            id=$(_kanban_card_id "$f")
            if _refs_card_ready "$f" "$id"; then
                printf '%s\t%s\n' "$(card_specificity "$f")" "$id"
            elif ! card_min_ok "$f" && _KANBAN_SKIP_MIN=1 _refs_card_ready "$f" "$id"; then
                card_min_lines "$f" "$id" >&2   # ready but for the installed plugin
            fi
        done
    } | sort -k1,1nr -k2,2 | cut -f2-
    rm -rf "$tmp"
    return 0
}

# refs_backlog_rows -- "<id>\t<title>\t<updated-epoch>" per backlog card
# (title falls back to the id; epoch = the cache ref's committer date) --
# kanban-groom.sh's _kg_backlog row shape.
refs_backlog_rows() {
    local root id title epoch ids
    root=$(_kanban_repo_root) || return 1
    _refs_sync_or_warn
    ids=$(_refs_ids)
    [ -n "$ids" ] || return 0
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        [ "$(_refs_state "$id")" = "backlog" ] || continue
        _refs_valid_id "$id" || continue
        epoch=$(git -C "$root" log -1 --format=%ct "${_REFS_CACHE_PREFIX}/${id}" 2>/dev/null)
        title=$(_refs_show_payload "$id" | _refs_title_stdin)
        [ -n "$title" ] || title="$id"
        printf '%s\t%s\t%s\n' "$id" "$title" "${epoch:-0}"
    done <<EOF
$ids
EOF
    return 0
}

# refs_emit_ids_in_state <state> -- bare ids in <state>, one per line.
# A thin public convenience over the cache; the board, scheduler lint and
# done-match each need MORE than bare ids (materialized payloads, or the
# metadata line) and so use _refs_materialize/_refs_state directly -- do
# not "fix" them to call this.
refs_emit_ids_in_state() {
    local id ids
    ids=$(_refs_ids)
    [ -n "$ids" ] || return 0
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        [ "$(_refs_state "$id")" = "$1" ] || continue
        printf '%s\n' "$id"
    done <<EOF
$ids
EOF
    return 0
}

# refs_audit -- parity guard analogue: a refs card's front-matter IS its
# only metadata source (no body/label split), so there is nothing to
# drift. Always rc 0.
refs_audit() {
    echo "kanban-refs: audit is a no-op -- the payload's front-matter is the single metadata source (no label mirror to drift)"
    return 0
}

# refs_kanban_init -- bootstrap = verify the tracker remote is reachable
# (the plane itself is lazy: refs appear on first upsert). Notice, never
# a hard failure (kanban.sh init's contract).
refs_kanban_init() {
    local remote
    remote=$(_refs_remote) || return 1
    if _refs_git ls-remote "$remote" >/dev/null 2>&1; then
        echo "kanban-init: refs mode -- tracker remote '$remote' reachable; cards will live at refs/maxine-agents/kanban/* there"
        return 0
    fi
    echo "kanban-init: refs mode -- tracker remote '$remote' NOT reachable right now; cards publish lazily once it is" >&2
    return 1
}
