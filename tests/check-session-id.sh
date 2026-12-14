#!/bin/bash
# tests/check-session-id.sh -- selftest for plugins/maxine-agents/lib/session-id.sh
# (AI-team F1): the <machine token>/agent/<sid> session identity that claim-card.sh
# (and, as later phases land, telemetry actors and swarm lanes) stamp into
# durable state.
#
#   - env precedence: MAXINE_AGENTS_SESSION_ID > CLAUDE_CODE_SESSION_ID (LOOP162) >
#     CLAUDE_SESSION_ID > minted nonce,
#     with the env branches read LIVE (an env override never mints a file).
#   - sanitization: components are stripped to [A-Za-z0-9._-] so the
#     identity stays space-free (claim messages are parsed `by \([^ ]*\) at`).
#   - mint path: no env -> an 8-hex nonce persisted INSIDE the checkout's
#     git dir (<git-common-dir>/maxine-agents/session-nonce), stable across
#     calls (cross-process identity), and -- the LOOP25 regression class --
#     the WORKING TREE stays byte-clean (`git status --porcelain` empty):
#     minting state that dirties a consumer's tree is exactly what moved
#     the nonce out of .claude/ and into .git/.
#   - worktree anchoring: a linked worktree resolves the MAIN checkout's
#     nonce (git-common-dir anchor), so a session and its lanes share one
#     identity.
#   - distinct checkouts mint distinct sids.
#   - devloop_session_identity is "<machine token>/agent/<sid>".
#
# Every resolution runs in a fresh /bin/bash subprocess (mirroring
# check-config-resolver.sh's resolver_call) so lib/session-id.sh's exported
# nonce cache can't leak between fixtures. bash-3.2-safe: no associative
# arrays, no mapfile, no process substitution, no ${var^^}. Deliberately no
# `set -e` -- some checks assert on files that must NOT exist.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# LOOP361: the published identity is <machine token>/agent/<id>, never host/user.
devloop_machine_token() ( . "$repo_root/plugins/maxine-agents/lib/session-id.sh"; devloop_machine_token )
plugin_root="$repo_root/plugins/maxine-agents"
session_lib="$plugin_root/lib/session-id.sh"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-session-id-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
# LOOP361: the machine token lives under HOME; keep it (and its mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_eq() {
    # check_eq <label> <expected> <actual>
    if [ "$3" = "$2" ]; then
        report "$1" 0
    else
        report "$1 (expected [$2], got [$3])" 1
    fi
}

# run_sid <dir> <MAXINE_AGENTS_SESSION_ID-val> <CLAUDE_SESSION_ID-val> [<CLAUDE_CODE_SESSION_ID-val>] -- resolve
# devloop_session_id from <dir> in a fresh subprocess. Empty env values
# behave as unset (the lib tests [ -n ]), so passing "" explicitly clears
# whatever the ambient harness environment carries -- hermetic by
# construction, matching run-all.sh's MAXINE_AGENTS_* scrub posture.
run_sid() {
    (cd "$1" && env SESSION_LIB="$session_lib" \
        MAXINE_AGENTS_SESSION_ID="$2" CLAUDE_SESSION_ID="$3" CLAUDE_CODE_SESSION_ID="${4:-}" \
        /bin/bash -c '. "$SESSION_LIB" && devloop_session_id')
}
run_identity() {
    (cd "$1" && env SESSION_LIB="$session_lib" \
        MAXINE_AGENTS_SESSION_ID="$2" CLAUDE_SESSION_ID="$3" CLAUDE_CODE_SESSION_ID="${4:-}" \
        /bin/bash -c '. "$SESSION_LIB" && devloop_session_identity')
}
# run_lib <dir> <CLAUDE_CODE_SESSION_ID-val> <shell snippet> -- the lib sourced, the rest unset
run_lib() {
    (cd "$1" && env SESSION_LIB="$session_lib" MAXINE_AGENTS_SESSION_ID= CLAUDE_SESSION_ID= \
        CLAUDE_CODE_SESSION_ID="$2" /bin/bash -c ". \"\$SESSION_LIB\" && $3")
}

# =============================================================================
# Fixtures: two independent repos + a linked worktree off the first.
# =============================================================================
r1="$tmp/repo1"
r2="$tmp/repo2"
wt="$tmp/repo1-wt"
make_fixture_repo "$r1"
make_fixture_repo "$r2"
make_fixture_worktree "$r1" "$wt"

# =============================================================================
# 1. Env precedence.
# =============================================================================
nonce_file="$r1/.git/maxine-agents/session-nonce"

out=$(run_sid "$r1" "fromdevloop" "")
check_eq "MAXINE_AGENTS_SESSION_ID wins when set" "fromdevloop" "$out"
[ ! -f "$nonce_file" ] \
    && report "an env-resolved sid mints NO nonce file" 0 \
    || report "an env-resolved sid must not mint a nonce file" 1

out=$(run_sid "$r1" "" "fromclaude")
check_eq "CLAUDE_SESSION_ID used when MAXINE_AGENTS_SESSION_ID is unset" "fromclaude" "$out"

out=$(run_sid "$r1" "fromdevloop" "fromclaude")
check_eq "MAXINE_AGENTS_SESSION_ID beats CLAUDE_SESSION_ID when both set" "fromdevloop" "$out"

# LOOP162: the Claude Code harness's id, the one every tool call of a conversation carries
out=$(run_sid "$r1" "" "" "fromharness")
check_eq "CLAUDE_CODE_SESSION_ID used when MAXINE_AGENTS_SESSION_ID is unset" "fromharness" "$out"
out=$(run_sid "$r1" "" "fromclaude" "fromharness")
check_eq "CLAUDE_CODE_SESSION_ID beats CLAUDE_SESSION_ID" "fromharness" "$out"
out=$(run_sid "$r1" "fromdevloop" "" "fromharness")
check_eq "MAXINE_AGENTS_SESSION_ID beats CLAUDE_CODE_SESSION_ID" "fromdevloop" "$out"
[ ! -f "$nonce_file" ] \
    && report "a harness-resolved sid mints NO nonce file" 0 \
    || report "a harness-resolved sid must not mint a nonce file" 1

# =============================================================================
# 2. Sanitization: spaces/slashes/colons stripped, [A-Za-z0-9._-] kept.
# =============================================================================
out=$(run_sid "$r1" "has spaces/and:slashes_ok-1.2" "")
check_eq "sid is sanitized to the space-free identity charset" "hasspacesandslashes_ok-1.2" "$out"

# =============================================================================
# 3. Mint path: no env -> hex nonce, persisted, stable across processes.
# =============================================================================
sid1=$(run_sid "$r1" "" "")
[ -n "$sid1" ] && report "mint path produces a non-empty sid" 0 \
    || report "mint path produced an empty sid" 1
case "$sid1" in
    *[!0-9a-f]*) report "minted sid is lowercase hex (got [$sid1])" 1 ;;
    *)           report "minted sid is lowercase hex" 0 ;;
esac
[ -f "$nonce_file" ] \
    && report "mint path persists <git-common-dir>/maxine-agents/session-nonce" 0 \
    || report "mint path should persist $nonce_file" 1
nonce_on_disk=$(head -1 "$nonce_file" 2>/dev/null)
check_eq "persisted nonce matches the printed sid" "$sid1" "$nonce_on_disk"

tree_status=$(git -C "$r1" status --porcelain 2>/dev/null)
if [ -z "$tree_status" ]; then
    report "minting leaves the WORKING TREE byte-clean (LOOP25 class)" 0
else
    report "minting dirtied the working tree: [$tree_status]" 1
fi

sid1b=$(run_sid "$r1" "" "")
check_eq "a second process resolves the SAME minted sid (stability)" "$sid1" "$sid1b"

# =============================================================================
# 4. Worktree anchoring: the linked worktree shares the main checkout's sid.
# =============================================================================
sid_wt=$(run_sid "$wt" "" "")
check_eq "a linked worktree resolves the MAIN checkout's sid" "$sid1" "$sid_wt"
if [ -d "$r1/.git/worktrees" ] && find "$r1/.git/worktrees" -name session-nonce 2>/dev/null | grep -q .; then
    report "the worktree must not mint its own nonce under .git/worktrees/" 1
else
    report "the worktree gets NO nonce file of its own" 0
fi

# =============================================================================
# 5. Distinct checkouts mint distinct sids.
# =============================================================================
sid2=$(run_sid "$r2" "" "")
if [ -n "$sid2" ] && [ "$sid2" != "$sid1" ]; then
    report "a distinct checkout mints a distinct sid" 0
else
    report "distinct checkouts should mint distinct sids (r1=[$sid1] r2=[$sid2])" 1
fi

# =============================================================================
# 6. Identity shape.
# =============================================================================
identity=$(run_identity "$r1" "" "")
check_eq "devloop_session_identity is <machine token>/agent/<sid>" \
    "$(devloop_machine_token)/agent/$sid1" "$identity"

# =============================================================================
# 7. LOOP162: devloop_identity_is_self / devloop_session_id_explicit.
# =============================================================================
hu="$(devloop_machine_token)/agent"
run_lib "$r1" "conv-a" "devloop_identity_is_self '$hu/conv-a'"; report "is_self: this session's own identity" $?
run_lib "$r1" "conv-a" "devloop_identity_is_self '$hu'"; report "is_self: a 2-part holder of this machine token" $?
run_lib "$r1" "conv-a" "devloop_identity_is_self '$hu/$sid1'"; report "is_self: a holder under the clone's nonce (pre-LOOP162 claims)" $?
run_lib "$r1" "conv-a" "! devloop_identity_is_self '$hu/conv-b'"; report "is_self: another conversation of this clone is NOT this session" $?
run_lib "$r1" "conv-a" "! devloop_identity_is_self 'otherhost/agent/conv-a'"; report "is_self: another host is NOT this session" $?
run_lib "$r2" "conv-a" "! devloop_identity_is_self '$hu/$sid1'"; report "is_self: another clone's nonce is NOT this session" $?
a_id=$(run_identity "$r1" "" "" "conv-a"); b_id=$(run_identity "$r1" "" "" "conv-b")
[ -n "$a_id" ] && [ "$a_id" != "$b_id" ]; report "two conversations of one clone get two identities ([$a_id] vs [$b_id])" $?
run_lib "$r1" "conv-a" "devloop_session_id_explicit"; report "explicit: the harness id counts" $?
run_lib "$r1" "" "! devloop_session_id_explicit"; report "explicit: the nonce does not" $?

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-session-id: ok (all checks passed)"
    exit 0
fi
echo "check-session-id: $fail check(s) failed" >&2
exit 1
