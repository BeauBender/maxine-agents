#!/bin/bash
# scripts/pre-push-guard.sh -- a git `pre-push` hook body: refuse to delete or non-fast-forward a protected
# branch from THIS checkout, whoever is typing. The human-side half of the client-side stand-in for a branch
# ruleset; the agent-side half is hooks/guard-push-protected.sh.
# STANDALONE on purpose: no lib/config.sh, no plugin root, no jq required, bash 3.2, so a consumer can copy it
# verbatim to .githooks/pre-push (wired with `git config core.hooksPath .githooks`).
# Protected branches, first hit wins: 1. $MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES (JSON array or space/comma list);
# 2. guards.protectedBranches in <toplevel>/.claude/maxine-agents.json (jq when present, a one-line extractor
# otherwise); 3. `main` (the plugin default).
# Contract (git calls it as `pre-push <remote-name> <remote-url>` and feeds
# `<local-ref> <local-sha> <remote-ref> <remote-sha>` lines on stdin):
#   exit 0   every update to a protected branch is a fast-forward (or the
#            push touches no protected branch at all) -- git proceeds.
#   exit 1   REFUSED (reason on stderr): a protected branch would be
#            deleted (local sha all zeros), or its remote tip is not an
#            ancestor of what is being pushed (a force/rewrite), or that
#            remote tip is unknown to this clone (fetch first -- a plain
#            push would be rejected anyway; a forced one is what this
#            stops). git aborts the whole push.
# Known limit: `git push --no-verify` skips every pre-push hook. That is a deliberate human act; the agent
# side has no such bypass (its guard is a PreToolUse hook, not a git hook).
set -u

zero=0000000000000000000000000000000000000000
top=$(git rev-parse --show-toplevel 2>/dev/null || pwd)

_ppg_list() { # normalise a JSON array or a space/comma list to one name per line
    printf '%s' "$1" | tr -d '[]"' | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$'
}

protected=""
if [ -n "${MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES:-}" ]; then
    protected=$(_ppg_list "$MAXINE_AGENTS_GUARDS_PROTECTEDBRANCHES")
elif [ -f "$top/.claude/maxine-agents.json" ] || [ -f "$top/.claude/dev-loop.json" ]; then
    _ppg_cfg="$top/.claude/maxine-agents.json"
    [ -f "$_ppg_cfg" ] || _ppg_cfg="$top/.claude/dev-loop.json"
# devloop-jq-fastpath: BEGIN -- accelerator-tier jq usage, tests/check-no-
    # system-jq.sh-sanctioned: this file is a STANDALONE git hook body (copied
    # verbatim into a consumer's .githooks/, no plugin root, so lib/config.sh
    # and devloop_config are unavailable by design). Gated by the `command -v
    # jq` probe; when jq is absent the one-line extractor below reads the same
    # key, so the hook never degrades to "unprotected".
    if command -v jq >/dev/null 2>&1; then
        protected=$(jq -r '.guards.protectedBranches // [] | .[]' "$_ppg_cfg" 2>/dev/null || true)
# devloop-jq-fastpath: END
    else
        protected=$(tr -d '\n' < "$_ppg_cfg" \
            | sed -n 's/.*"protectedBranches"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p')
        protected=$(_ppg_list "$protected")
    fi
fi
[ -n "$protected" ] || protected="main"

remote_name="${1:-origin}"
refused=0
while read -r local_ref local_sha remote_ref remote_sha; do
    [ -n "${remote_ref:-}" ] || continue
    case "$remote_ref" in refs/heads/*) ;; *) continue ;; esac
    name="${remote_ref#refs/heads/}"
    printf '%s\n' "$protected" | grep -qxF -- "$name" || continue

    if [ "$local_sha" = "$zero" ]; then
        echo "[pre-push-guard] REFUSED: deleting protected branch '$name' on '$remote_name'" >&2
        refused=1
        continue
    fi
    [ "$remote_sha" = "$zero" ] && continue   # creating it: nothing to rewrite
    if ! git cat-file -e "$remote_sha^{commit}" 2>/dev/null; then
        echo "[pre-push-guard] REFUSED: '$name' on '$remote_name' is at $remote_sha, which this clone does not have -- fetch first (a forced push would overwrite it)" >&2
        refused=1
        continue
    fi
    if ! git merge-base --is-ancestor "$remote_sha" "$local_sha" 2>/dev/null; then
        echo "[pre-push-guard] REFUSED: non-fast-forward push to protected branch '$name' on '$remote_name' ($local_ref -> $remote_ref would rewrite history)" >&2
        refused=1
        continue
    fi
done

if [ "$refused" -eq 1 ]; then
    {
        echo "Protected branches ($(printf '%s' "$protected" | tr '\n' ' ')) accept fast-forward pushes only"
        echo "(guards.protectedBranches; the client-side stand-in for a branch ruleset, see"
        echo ".github/rulesets/README.md). Push a branch and open a PR instead."
    } >&2
    exit 1
fi
exit 0
