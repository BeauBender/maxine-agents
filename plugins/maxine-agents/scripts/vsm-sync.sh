#!/bin/bash
# scripts/vsm-sync.sh -- durable telemetry sync. Every telemetry stream is tier-c (machine-local, gitignored), so
# other machines cannot see it; this publishes each stream's retained window to a per-actor durable ref and fetches
# every actor's copies back (lib/ref-store.sh): refs/maxine-agents/vsm/<machine token>/agent/<sid>/<stream>
# One ref per (actor, stream); each publish REPLACES that ref with the full retained window (no merge problem, refs
# never contend, the emitters' retention rotation bounds the payload). The local JSONLs stay the write-through
# cache and the freshest view of SELF; readers fetch, concatenate and de-duplicate exact lines (`sort -u` is safe).
# Streams (path resolution mirrors each emitter's env override), each .claude/.<stream>.jsonl: vsm (VSM_LOG),
# model-spend (MODEL_SPEND_LOG), escalations (ESCALATIONS_LOG), interventions (INTERVENTIONS_LOG), review-catches
# (REVIEW_CATCH_LOG), review-feedback (REVIEW_FEEDBACK_LOG). Usage: vsm-sync.sh publish [--quiet] (push this actor's streams, skipping absent or unchanged
# ones: a per-stream byte-size stamp inside .git keeps Stop-hook publishes cheap) | vsm-sync.sh fetch [--quiet] (pull
# EVERY actor's refs into <git-common-dir>/maxine-agents/vsm-fetch/; never touches the working tree).
# Gating: devloop_enabled AND vsm.durable exactly true. BEST-EFFORT: rc 0 always for publish (a Stop-hook leg must never block); fetch returns rc 1 only when the remote is unreachable. bash-3.2-safe.
set -u

_vs_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_vs_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_vs_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_vs_dir/../lib/ref-store.sh"
_vs_root="$(_devloop_repo_root)"

quiet=0
cmd="${1:-}"
case "$cmd" in
    publish|fetch) shift ;;
    *) echo "usage: vsm-sync.sh {publish|fetch} [--quiet]" >&2; exit 2 ;;
esac
[ "${1:-}" = "--quiet" ] && quiet=1

_vs_say() { [ "$quiet" -eq 1 ] || echo "$*"; }

_vs_enabled() {
    devloop_enabled || return 1
    [ "$(devloop_config vsm.durable "false")" = "true" ]
}

# stream registry: "<stream-name> <env-var> <default-relpath>" per line.
_vs_streams() {
    cat <<'EOF'
vsm VSM_LOG .claude/.vsm.jsonl
model-spend MODEL_SPEND_LOG .claude/.model-spend.jsonl
escalations ESCALATIONS_LOG .claude/.escalations.jsonl
interventions INTERVENTIONS_LOG .claude/.interventions.jsonl
review-catches REVIEW_CATCH_LOG .claude/.review-catches.jsonl
review-feedback REVIEW_FEEDBACK_LOG .claude/.review-feedback.jsonl
EOF
}

_vs_stream_path() {
    # _vs_stream_path <env-var> <default-relpath>
    local v="${!1:-}"
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    printf '%s/%s' "$_vs_root" "$2"
}

_vs_git_common() {
    git -C "$_vs_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null
}

if ! _vs_enabled; then
    _vs_say "vsm-sync: disabled (maxine-agents off, or vsm.durable is not true) -- nothing to do"
    exit 0
fi

# one ref set per CLONE: each publish replaces the actor's refs, so a per-conversation actor would leave one set
# per conversation on the remote for good. Each record's own `actor` field keeps the session.
# An explicit MAXINE_AGENTS_SESSION_ID still names the actor (wiring, tests).
if [ -n "${MAXINE_AGENTS_SESSION_ID:-}" ]; then actor=$(devloop_session_identity 2>/dev/null) || actor=""; else actor=$(devloop_clone_identity 2>/dev/null) || actor=""; fi
# no machine token, no actor: publish nothing rather than a ref named with an empty token
if [ -z "$actor" ] && [ "$cmd" = publish ]; then
    _vs_say "vsm-sync: no machine token -- publish skipped"
    exit 0
fi

case "$cmd" in
publish)
    gc=$(_vs_git_common) || { _vs_say "vsm-sync: not a git checkout -- skipped"; exit 0; }
    stampdir="$gc/maxine-agents/vsm-published"
    mkdir -p "$stampdir" 2>/dev/null || true
    published=0; skipped=0; failed=0
    streams=$(_vs_streams)
    while read -r sname senv srel; do
        [ -n "$sname" ] || continue
        spath=$(_vs_stream_path "$senv" "$srel")
        [ -s "$spath" ] || { skipped=$((skipped + 1)); continue; }
        size=$(wc -c < "$spath" 2>/dev/null | tr -d ' ')
        stamp="$stampdir/$sname"
        if [ -f "$stamp" ] && [ "$(head -1 "$stamp" 2>/dev/null)" = "$size" ]; then
            skipped=$((skipped + 1))
            continue
        fi
        lines=$(grep -c . "$spath" 2>/dev/null || echo 0)
        if refstore_publish vsm "$actor/$sname" \
            "vsm-sync $sname by $actor at $(date -u +%FT%TZ) ($lines lines)" "$spath"; then
            printf '%s\n' "$size" > "$stamp" 2>/dev/null || true
            published=$((published + 1))
            _vs_say "published: $sname ($lines lines) -> refs/maxine-agents/vsm/$actor/$sname"
        else
            failed=$((failed + 1))
            _vs_say "publish FAILED (offline?): $sname -- local cache remains authoritative for self"
        fi
    done <<EOF
$streams
EOF
    _vs_say "vsm-sync publish: $published published, $skipped skipped (absent/unchanged), $failed failed"
    exit 0
    ;;
fetch)
    gc=$(_vs_git_common) || { _vs_say "vsm-sync: not a git checkout -- skipped"; exit 0; }
    outdir="$gc/maxine-agents/vsm-fetch"
    mkdir -p "$outdir" 2>/dev/null || true
    listing=$(refstore_list vsm) || { _vs_say "vsm-sync fetch: remote unreachable"; exit 1; }
    [ -n "$listing" ] || { _vs_say "vsm-sync fetch: no durable telemetry refs yet"; exit 0; }
    fetched=0
    while IFS=$'\t' read -r key _; do
        [ -n "$key" ] || continue
        flat=$(printf '%s' "$key" | sed 's|/|__|g')
        if refstore_read_file vsm "$key" > "$outdir/$flat.jsonl" 2>/dev/null; then
            fetched=$((fetched + 1))
        else
            rm -f "$outdir/$flat.jsonl" 2>/dev/null || true
        fi
    done <<EOF
$listing
EOF
    _vs_say "vsm-sync fetch: $fetched actor-stream file(s) -> $outdir"
    exit 0
    ;;
esac
