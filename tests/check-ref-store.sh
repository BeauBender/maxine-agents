#!/bin/bash
# tests/check-ref-store.sh -- selftest for plugins/maxine-agents/lib/ref-store.sh
# (AI-team F2): durable state on refs/maxine-agents/<plane>/<key>.
#
#   - publish/read round-trip of a message payload (incl. embedded quotes +
#     a multi-line body) against a real bare `origin`.
#   - publish REPLACES (last-writer-wins) -- a second publish of the same
#     key reads back the new message.
#   - file payloads: publish with a file -> refstore_read_file returns the
#     bytes verbatim; refstore_read_file on a message-only ref fails (rc1).
#   - refstore_list prints "<key><TAB><sha>" per ref under the plane,
#     including a key that itself contains "/" (actor-shaped keys).
#   - refstore_delete removes the ref; deleting an absent key still rc0.
#   - refstore_acquire is a create-only mutex: first acquire rc0, second
#     rc10 with the ORIGINAL message intact, delete reopens it, a bad
#     name rc1, an unreachable remote rc1 (never a fabricated 10).
#   - refstore_publish_chained accumulates per-key HISTORY: first commit
#     parentless, later ones parented on the previous tip (git log shows
#     the whole trail); read/read_file return the newest; unreachable
#     remote refuses (rc1) instead of orphaning.
#   - REFSTORE_REMOTE targets a different remote (a bare path works):
#     traffic lands there and the default origin is untouched.
#   - fail-closed name validation: a key git check-ref-format rejects is
#     refused with NOTHING pushed.
#   - absent-key read: rc1, empty output.
#   - unreachable remote: publish/read/list fail with honest nonzero rc
#     (no hang, no fabricated success).
#
# Every call runs in a fresh /bin/bash subprocess (resolver_call idiom) so
# nothing cached leaks between cases; cwd is inside the work clone because
# the lib (like kanban-lib's git helpers) never passes -C.
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. Deliberately no `set -e` -- several checks
# assert on commands that are SUPPOSED to fail.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
plugin_root="$repo_root/plugins/maxine-agents"
ref_lib="$plugin_root/lib/ref-store.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-ref-store-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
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
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}
check_eq() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected [$2], got [$3])" 1; fi
}

rs() {
    # rs <fn> [args...] -- run one ref-store function from inside $work.
    (cd "$work" && env REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && "$@"' _ "$@")
}

# =============================================================================
# Fixture: bare origin + work clone (the claim-card recipe).
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Refstore Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
: > "$work/README.md"
git -C "$work" add README.md
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main

# =============================================================================
# 1. Message publish/read round-trip (JSON with quotes, then multi-line).
# =============================================================================
marker='{"ts":"2026-08-27T00:00:00Z","merge_count":7,"sha":"abc123"}'
rs refstore_publish cadence groom "$marker"; rc=$?
check_rc "publish (message-only) succeeds" 0 "$rc"
out=$(rs refstore_read cadence groom); rc=$?
check_rc "read of a published key succeeds" 0 "$rc"
check_eq "message round-trips byte-identically (JSON w/ quotes)" "$marker" "$out"

multi="line one
line two"
rs refstore_publish cadence multiline "$multi"
out=$(rs refstore_read cadence multiline)
check_eq "a multi-line message round-trips" "$multi" "$out"

# =============================================================================
# 2. Publish REPLACES (last-writer-wins).
# =============================================================================
rs refstore_publish cadence groom '{"merge_count":9}'
out=$(rs refstore_read cadence groom)
check_eq "a second publish replaces the first" '{"merge_count":9}' "$out"

# =============================================================================
# 3. File payloads.
# =============================================================================
printf 'a\tb\nrow2 "quoted"\n' > "$tmp/payload.jsonl"
rs refstore_publish vsm "host/user/abcd1234" "vsm chunk" "$tmp/payload.jsonl"; rc=$?
check_rc "publish with a file payload succeeds (actor-shaped key with slashes)" 0 "$rc"
out=$(rs refstore_read_file vsm "host/user/abcd1234"); rc=$?
check_rc "read_file of a file-payload ref succeeds" 0 "$rc"
check_eq "file payload round-trips verbatim" "$(cat "$tmp/payload.jsonl")" "$out"

rs refstore_read_file cadence groom >/dev/null 2>&1; rc=$?
check_rc "read_file on a message-only ref fails (rc1)" 1 "$rc"

# =============================================================================
# 4. List.
# =============================================================================
rs refstore_publish cadence archReview '{"merge_count":1}'
list_out=$(rs refstore_list cadence); rc=$?
check_rc "list exits 0" 0 "$rc"
case "$list_out" in
    *groom*) report "list includes key 'groom'" 0 ;;
    *) report "list should include 'groom' (got: $list_out)" 1 ;;
esac
case "$list_out" in
    *archReview*) report "list includes key 'archReview'" 0 ;;
    *) report "list should include 'archReview' (got: $list_out)" 1 ;;
esac
vsm_list=$(rs refstore_list vsm)
check_eq "a slash-carrying key lists back intact" "host/user/abcd1234" "${vsm_list%%$'\t'*}"

empty_list=$(rs refstore_list nosuchplane); rc=$?
check_rc "list of an empty plane exits 0" 0 "$rc"
[ -z "$empty_list" ] && report "list of an empty plane prints nothing" 0 \
    || report "list of an empty plane should be empty (got: $empty_list)" 1

# =============================================================================
# 5. Delete.
# =============================================================================
rs refstore_delete cadence multiline; rc=$?
check_rc "delete succeeds" 0 "$rc"
rs refstore_read cadence multiline >/dev/null 2>&1; rc=$?
check_rc "read after delete fails (rc1)" 1 "$rc"
rs refstore_delete cadence multiline; rc=$?
check_rc "deleting an already-absent key still rc0 (gone is gone)" 0 "$rc"

# =============================================================================
# 5b. Acquire — create-only mutual exclusion.
# =============================================================================
rs refstore_acquire cadence-lock alpha "holder-one ts=2026-01-01T00:00:00Z"; rc=$?
check_rc "first acquire of a fresh key succeeds (rc0)" 0 "$rc"
rs refstore_acquire cadence-lock alpha "holder-two ts=2026-01-01T00:05:00Z"; rc=$?
check_rc "second acquire of a held key is refused (rc10)" 10 "$rc"
out=$(rs refstore_read cadence-lock alpha)
check_eq "the loser did NOT clobber the holder's message" \
    "holder-one ts=2026-01-01T00:00:00Z" "$out"
rs refstore_delete cadence-lock alpha
rs refstore_acquire cadence-lock alpha "holder-three"; rc=$?
check_rc "acquire after delete succeeds again (rc0)" 0 "$rc"
rs refstore_acquire cadence-lock "bad name" msg >/dev/null 2>&1; rc=$?
check_rc "acquire with an invalid key is rc1 (fail closed, not held)" 1 "$rc"

# =============================================================================
# 5c. Steal — compare-and-swap (the lock-steal primitive).
# =============================================================================
rs refstore_acquire cadence-lock beta "holder-one ts=old"
beta_sha=$(rs refstore_sha cadence-lock beta); rc=$?
check_rc "refstore_sha reads the current sha" 0 "$rc"
[ -n "$beta_sha" ] && report "refstore_sha printed a sha" 0 || report "refstore_sha printed nothing" 1
rs refstore_steal cadence-lock beta "$beta_sha" "stealer-A ts=new"; rc=$?
check_rc "steal with the observed sha succeeds (rc0)" 0 "$rc"
out=$(rs refstore_read cadence-lock beta)
check_eq "the stealer's message is now the lock" "stealer-A ts=new" "$out"
# THE RACE: a second stealer that judged the SAME original sha must lose.
rs refstore_steal cadence-lock beta "$beta_sha" "stealer-B ts=new"; rc=$?
check_rc "a second stealer holding the STALE sha is refused (rc10)" 10 "$rc"
out=$(rs refstore_read cadence-lock beta)
check_eq "the losing stealer did NOT clobber the winner" "stealer-A ts=new" "$out"
rs refstore_steal cadence-lock nosuchlock "$beta_sha" "msg" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "stealing an absent ref does not succeed" 0 \
    || report "stealing an absent ref must not succeed" 1

# =============================================================================
# 5d. publish_cas — chained compare-and-swap (the card-write primitive).
# =============================================================================
rs refstore_publish_chained kanban CASCARD '{"state":"backlog"}'
cas_base=$(rs refstore_sha kanban CASCARD)
rs refstore_publish_cas kanban CASCARD "$cas_base" '{"state":"staged"}'; rc=$?
check_rc "CAS with the observed tip lands (rc0)" 0 "$rc"
git -C "$work" fetch -q origin refs/maxine-agents/kanban/CASCARD
cas_parent=$(git -C "$work" log -1 --format=%P FETCH_HEAD)
check_eq "the CAS commit is PARENTED on the expected tip (linear history)" "$cas_base" "$cas_parent"
# A second writer still holding the OLD tip must lose -- loudly, not silently.
rs refstore_publish_cas kanban CASCARD "$cas_base" '{"state":"in-progress"}'; rc=$?
check_rc "CAS with a STALE tip is refused (rc10) -- the loser is TOLD" 10 "$rc"
out=$(rs refstore_read kanban CASCARD)
check_eq "the winner's write survived the losing attempt" '{"state":"staged"}' "$out"
git -C "$work" fetch -q origin refs/maxine-agents/kanban/CASCARD
cas_count=$(git -C "$work" rev-list --count FETCH_HEAD)
check_eq "history holds exactly the two ACCEPTED writes (nothing orphaned)" "2" "$cas_count"
rs refstore_publish_cas kanban NEVERWAS "$cas_base" 'msg' >/dev/null 2>&1; rc=$?
check_rc "CAS against an absent ref is rc1 (cannot say), not a fabricated land" 1 "$rc"

# =============================================================================
# 6. Fail-closed name validation + absent reads.
# =============================================================================
rs refstore_publish cadence "bad key" "msg" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "a key with a space is refused" 0 \
    || report "a key with a space must be refused" 1
rs refstore_publish cadence "a..b" "msg" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "a key with '..' is refused" 0 \
    || report "a key with '..' must be refused" 1
# Count REF NAMES only (column 2): ls-remote prints "<sha><TAB><ref>", and a
# 40-hex sha contains the substring "bad" roughly one time in a hundred, so
# grepping whole lines made this assertion flake (LOOP78's suite runs hit it).
badrefs=$(git ls-remote "$origin" 'refs/maxine-agents/cadence/*' | awk -F'\t' '{print $2}' | grep -c 'bad\|a\.\.b' || true)
check_eq "refused names pushed NOTHING" "0" "$badrefs"

out=$(rs refstore_read cadence nevermade 2>/dev/null); rc=$?
check_rc "read of an absent key rc1" 1 "$rc"
[ -z "$out" ] && report "read of an absent key prints nothing" 0 \
    || report "read of an absent key should print nothing (got: $out)" 1

# =============================================================================
# 7. Unreachable remote: honest failure, no hang.
# =============================================================================
lonely="$tmp/lonely"
git init -q "$lonely"
git -C "$lonely" config user.email test@example.com
git -C "$lonely" config user.name "Refstore Test"
git -C "$lonely" remote add origin "$tmp/does-not-exist.git"
(cd "$lonely" && env REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && refstore_publish p k msg') >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "publish against an unreachable origin fails honestly" 0 \
    || report "publish against an unreachable origin must fail" 1
(cd "$lonely" && env REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && refstore_read p k') >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "read against an unreachable origin fails honestly" 0 \
    || report "read against an unreachable origin must fail" 1
(cd "$lonely" && env REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && refstore_list p') >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && report "list against an unreachable origin fails honestly" 0 \
    || report "list against an unreachable origin must fail" 1
(cd "$lonely" && env REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && refstore_acquire p k msg') >/dev/null 2>&1; rc=$?
check_rc "acquire against an unreachable origin is rc1 (cannot-say, never a fabricated held-10)" 1 "$rc"
(cd "$lonely" && env REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && refstore_publish_chained p k msg') >/dev/null 2>&1; rc=$?
check_rc "chained publish against an unreachable origin refuses (rc1, writes never fabricate)" 1 "$rc"

# =============================================================================
# 8. Chained publish — per-key history for audit-trail planes.
# =============================================================================
rs refstore_publish_chained kanban CARD9 '{"state":"backlog"}'; rc=$?
check_rc "first chained publish on an absent ref succeeds" 0 "$rc"
git -C "$work" fetch -q origin refs/maxine-agents/kanban/CARD9
first_parent=$(git -C "$work" log -1 --format=%P FETCH_HEAD)
[ -z "$first_parent" ] && report "first chained commit is parentless" 0 \
    || report "first chained commit should be parentless (parent=$first_parent)" 1
rs refstore_publish_chained kanban CARD9 '{"state":"staged"}'; rc=$?
check_rc "second chained publish succeeds" 0 "$rc"
out=$(rs refstore_read kanban CARD9)
check_eq "read returns the newest message" '{"state":"staged"}' "$out"
git -C "$work" fetch -q origin refs/maxine-agents/kanban/CARD9
count=$(git -C "$work" rev-list --count FETCH_HEAD)
check_eq "the ref accumulated history (2 commits)" "2" "$count"
hist=$(git -C "$work" log --format=%s FETCH_HEAD | tr '\n' '|')
check_eq "history preserves both states newest-first" '{"state":"staged"}|{"state":"backlog"}|' "$hist"

printf 'body v1\n' > "$tmp/card.md"
rs refstore_publish_chained kanban CARD10 'm1' "$tmp/card.md"
printf 'body v2\n' > "$tmp/card.md"
rs refstore_publish_chained kanban CARD10 'm2' "$tmp/card.md"
out=$(rs refstore_read_file kanban CARD10)
check_eq "a chained file payload reads back the newest bytes" 'body v2' "$out"

# =============================================================================
# 9. REFSTORE_REMOTE — retarget the store at a different remote.
# =============================================================================
origin2="$tmp/origin2.git"
git init -q --bare "$origin2"
rs2() {
    # rs2 <fn> [args...] -- like rs, but aimed at the override remote.
    (cd "$work" && env REFSTORE_REMOTE="$origin2" REF_LIB="$ref_lib" /bin/bash -c '. "$REF_LIB" && "$@"' _ "$@")
}
rs2 refstore_publish tracker T1 'tracker msg'; rc=$?
check_rc "publish via REFSTORE_REMOTE succeeds" 0 "$rc"
git ls-remote "$origin2" 'refs/maxine-agents/tracker/*' | grep -q 'T1' \
    && report "the ref landed on the override remote" 0 \
    || report "expected maxine-agents/tracker/T1 on the override remote" 1
git ls-remote "$origin" 'refs/maxine-agents/tracker/*' | grep -q . \
    && report "the default origin was NOT touched by the override publish" 1 \
    || report "the default origin was NOT touched by the override publish" 0
out=$(rs2 refstore_read tracker T1)
check_eq "read via the override remote round-trips" 'tracker msg' "$out"
rs refstore_read tracker T1 >/dev/null 2>&1; rc=$?
check_rc "a default-origin read does not see the override plane (rc1)" 1 "$rc"

# =============================================================================
# 10. The store is not in the branch list: after every publish above, the
# remote's only branch is the default one and the planes sit under refs/maxine-agents/.
# =============================================================================
heads_now=$(git ls-remote "$origin" 'refs/heads/*' | awk '{print $2}' | tr '\n' ' ')
check_eq "no ref-store plane is a branch (only the default branch is listed)" "refs/heads/main " "$heads_now"
git ls-remote "$origin" 'refs/maxine-agents/cadence/*' | grep -q 'refs/maxine-agents/cadence/groom$' \
    && report "a publish lands at refs/maxine-agents/<plane>/<key>" 0 \
    || report "expected refs/maxine-agents/cadence/groom on the remote" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-ref-store: ok (all checks passed)"
    exit 0
fi
echo "check-ref-store: $fail check(s) failed" >&2
exit 1
