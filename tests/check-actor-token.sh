#!/bin/bash
# tests/check-actor-token.sh -- selftest for LOOP361: the identity the loop publishes
# (claim refs and their messages, a gate-clear commit, the receipt's Actors row) is
# "<random machine token>/agent/<id>", never the host or user name.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
claim="$plugin_root/scripts/claim-card.sh"
kanban_sh="$plugin_root/scripts/kanban.sh"
rcpt="$plugin_root/scripts/receipt.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/hermetic-git.sh"
# this check points HOME at its own scratch folders and reads the token there, so the helper's pin is lifted
unset MAXINE_AGENTS_HOME_DIR

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-actor-token-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

# Stubs: the host and the user name are distinctive strings that must never be published.
mkdir -p "${tmp:?}/stub" "${tmp:?}/home"
printf '#!/bin/sh\necho leakyhost\n' > "${tmp:?}/stub/hostname"
printf '#!/bin/sh\necho leakyuser\n' > "${tmp:?}/stub/whoami"
chmod +x "${tmp:?}/stub/hostname" "${tmp:?}/stub/whoami"
PATH="${tmp:?}/stub:$PATH"
HOME="${tmp:?}/home"
MAXINE_AGENTS_SESSION_ID=s1
export PATH HOME MAXINE_AGENTS_SESSION_ID

origin="${tmp:?}/origin.git"
work="${tmp:?}/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/kanban/backlog"
printf '{"enabled":true,"vsm":{"durable":true},"kanban":{"source":"files"},"cardPrefixes":["X"]}' > "$work/.claude/maxine-agents.json"
for c in X1 X2 X3 X4; do
    printf -- '---\nid: %s\n---\n# %s -- the card\n' "$c" "$c" > "$work/kanban/backlog/$c-x.md"
done
printf '.claude/.receipts/\n' > "$work/.gitignore"
git -C "$work" add -A && git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

(cd "$work" && "$claim" claim X1) >/dev/null 2>&1; rc=$?
report "claim X1 succeeds" "$rc"
(cd "$work" && "$claim" heartbeat X1) >/dev/null 2>&1; rc=$?
report "heartbeat by the same session succeeds (self check knows its own token)" "$rc"
chk=$(cd "$work" && "$claim" check X1 2>&1)
(cd "$work" && "$kanban_sh" gate-clear X1) >/dev/null 2>&1; rc=$?
report "gate-clear succeeds" "$rc"
rec=$(cd "$work" && RECEIPT_DIR="${tmp:?}/receipts" KANBAN_SOURCE=files "$rcpt" build X1 --md --pr 1 --branch main --head "$(git -C "$work" rev-parse HEAD)" 2>&1)
case "$rec" in *"/agent/s1"*) report "receipt text carries <token>/agent/<id>" 0 ;;
    *) report "receipt text carries <token>/agent/<id>" 1 ;; esac
(cd "$work" && "$claim" release X1) >/dev/null 2>&1; rc=$?
report "release by the same session succeeds" "$rc"

refs=$(git -C "$origin" for-each-ref 2>&1)
logs=$(git -C "$origin" log --all --format=%B 2>&1)
all="$refs
$logs
$chk
$rec"
case "$all" in *leakyhost*|*leakyuser*) report "origin refs, log and receipt carry neither the host nor the user name" 1 ;;
    *) report "origin refs, log and receipt carry neither the host nor the user name" 0 ;; esac
case "$chk" in *" by "*"/agent/s1"*) report "claim message holds <token>/agent/<id>" 0 ;;
    *) report "claim message holds <token>/agent/<id>" 1 ;; esac

tf="$HOME/.claude/maxine-agents/machine-token"
[ -f "$tf" ]; report "machine-token file exists" "$?"
mode=$(stat -c %a "$tf" 2>/dev/null || stat -f %Lp "$tf" 2>/dev/null)
[ "$mode" = 600 ]; report "machine-token mode is 600 (got $mode)" "$?"
t1=$(cat "$tf")
(cd "$work" && "$claim" claim X1 && "$claim" release X1) >/dev/null 2>&1
t2=$(cat "$tf")
[ -n "$t1" ] && [ "$t1" = "$t2" ]; report "machine-token unchanged across runs" "$?"
case "$t1" in *leaky*) report "token is not derived from the names" 1 ;; *) report "token is not derived from the names" 0 ;; esac

# --- first mint is atomic: concurrent first callers agree on the one persisted token ---
sid_lib="$plugin_root/lib/session-id.sh"
rh="${tmp:?}/racehome"; mkdir -p "$rh"
for i in 1 2 3 4; do
    HOME="$rh" /bin/bash -c '. "$1"; devloop_machine_token' _ "$sid_lib" > "${tmp:?}/race.$i" 2>/dev/null &
done
wait
[ "$(cat "${tmp:?}"/race.* | sort -u | wc -l | tr -d ' ')" = 1 ] && [ "$(cat "${tmp:?}/race.1")" = "$(head -1 "$rh/.claude/maxine-agents/machine-token")" ]
report "concurrent first callers print the one persisted token" "$?"
# deterministic lost race: a stub for the temp-file tool writes the winner's token before the real tool
# runs, so the caller's `ln` finds the file taken; it must print the winner's token and leave the file alone
mkt=mktem; mkt="${mkt}p"
dh="${tmp:?}/dethome"; st="${tmp:?}/racestub"; mkdir -p "$dh" "$st"; real_mk=$(command -v "$mkt")
printf '%s\n' '#!/bin/sh' "d=\"$dh/.claude/maxine-agents\"" 'mkdir -p "$d"' \
    '[ -e "$d/machine-token" ] || printf "%s\n" winnerwinner0001 > "$d/machine-token"' \
    "exec \"$real_mk\" \"\$@\"" > "$st/$mkt"
chmod +x "$st/$mkt"
out=$(PATH="$st:$PATH" HOME="$dh" /bin/bash -c '. "$1"; devloop_machine_token' _ "$sid_lib" 2>/dev/null)
[ "$out" = winnerwinner0001 ] && [ "$(head -1 "$dh/.claude/maxine-agents/machine-token")" = winnerwinner0001 ]
report "a caller that loses the first-mint race prints the winner's token and leaves the file alone" "$?"

# --- a token that cannot be read back is never printed: nothing on stdout, a path on stderr, rc 1 ---
# a HOME below a regular file can be neither created nor written, for uid 0 as well (chmod 555 is not)
printf x > "${tmp:?}/notadir"
rohome="${tmp:?}/notadir/home"
out=$(HOME="$rohome" /bin/bash -c '. "$1"; devloop_machine_token' _ "$sid_lib" 2>"${tmp:?}/ro.err"); rc=$?
[ -z "$out" ] && [ "$rc" -ne 0 ] && grep -q 'machine-token' "${tmp:?}/ro.err"
report "read-only HOME: no token printed, rc non-zero, stderr names the path" "$?"
# no path is derived from a missing HOME: a mkdir stub records any call, and none may happen
mkdir -p "${tmp:?}/mkstub"
printf '#!/bin/sh\necho called > "%s/mkdir.called"\nexit 1\n' "${tmp:?}" > "${tmp:?}/mkstub/mkdir"
chmod +x "${tmp:?}/mkstub/mkdir"
out=$(PATH="${tmp:?}/mkstub:$PATH" env -u HOME /bin/bash -c '. "$1"; devloop_machine_token' _ "$sid_lib" 2>"${tmp:?}/unset.err"); rc=$?
[ -z "$out" ] && [ "$rc" -ne 0 ] && grep -q 'machine token' "${tmp:?}/unset.err" && [ ! -e "${tmp:?}/mkdir.called" ]
report "unset HOME: no token printed, rc non-zero, stderr says why, mkdir never called" "$?"
out=$(PATH="${tmp:?}/mkstub:$PATH" HOME='' /bin/bash -c '. "$1"; devloop_machine_token' _ "$sid_lib" 2>/dev/null); rc=$?
[ -z "$out" ] && [ "$rc" -ne 0 ] && [ ! -e "${tmp:?}/mkdir.called" ]
report "empty HOME: no token printed, rc non-zero, mkdir never called" "$?"
out=$(HOME="$rohome" /bin/bash -c '. "$1"; devloop_session_identity' _ "$sid_lib" 2>/dev/null); rc=$?
[ -z "$out" ] && [ "$rc" -ne 0 ]
report "read-only HOME: devloop_session_identity prints nothing and fails" "$?"
(cd "$work" && HOME="$rohome" "$claim" claim X2) >"${tmp:?}/ro.claim.out" 2>"${tmp:?}/ro.claim.err"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'machine' "${tmp:?}/ro.claim.err"
report "read-only HOME: claim refuses with a message" "$?"
[ -z "$(git -C "$origin" for-each-ref refs/maxine-agents/claim/X2)" ]
report "read-only HOME: claim created no claim ref on origin" "$?"
for c in heartbeat release adopt; do
    (cd "$work" && HOME="$rohome" "$claim" "$c" X1) >/dev/null 2>"${tmp:?}/ro.$c.err"; rc=$?
    [ "$rc" -ne 0 ] && grep -q 'machine' "${tmp:?}/ro.$c.err"
    report "read-only HOME: $c refuses with a message" "$?"
done
before=$(git -C "$origin" for-each-ref 2>&1)
(cd "$work" && HOME="$rohome" "$claim" reap --apply) >/dev/null 2>"${tmp:?}/ro.reap.err"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'machine' "${tmp:?}/ro.reap.err" && [ "$(git -C "$origin" for-each-ref 2>&1)" = "$before" ]
report "read-only HOME: reap --apply refuses with a message and leaves origin's refs alone" "$?"
printf '{"ts":"2026-08-27T01:00:00Z","event":"phase","card":"X1","phase":"pull","actor":"x"}\n' > "${tmp:?}/sync.vsm.jsonl"
out=$(cd "$work" && HOME="$rohome" VSM_LOG="${tmp:?}/sync.vsm.jsonl" "$plugin_root/scripts/vsm-sync.sh" publish 2>&1); rc=$?
case "$out" in *"publish skipped"*) [ "$rc" -eq 0 ] && [ -z "$(git -C "$origin" for-each-ref refs/maxine-agents/vsm/)" ]; report "read-only HOME: vsm-sync publish skips (rc 0) and publishes no ref" "$?" ;;
    *) report "read-only HOME: vsm-sync publish skips (rc 0) and publishes no ref (got: $out)" 1 ;; esac
rm -f "${tmp:?}/x1.vsm.jsonl"
(cd "$work" && HOME="$rohome" VSM_LOG="${tmp:?}/x1.vsm.jsonl" "$plugin_root/scripts/vsm.sh" phase X1 pull) >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && grep -q '"actor":"unknown"' "${tmp:?}/x1.vsm.jsonl" 2>/dev/null
report "read-only HOME: vsm.sh phase exits 0 and logs the actor as unknown" "$?"

# --- a mint that produced nothing (od fails) refuses the same way ---
mkdir -p "${tmp:?}/odstub" "${tmp:?}/odhome"
printf '#!/bin/sh\nexit 1\n' > "${tmp:?}/odstub/od"; chmod +x "${tmp:?}/odstub/od"
out=$(PATH="${tmp:?}/odstub:$PATH" HOME="${tmp:?}/odhome" /bin/bash -c '. "$1"; devloop_machine_token' _ "$sid_lib" 2>"${tmp:?}/od.err"); rc=$?
[ -z "$out" ] && [ "$rc" -ne 0 ] && grep -q 'machine-token' "${tmp:?}/od.err"
report "failing od: no token printed, rc non-zero, stderr names the path" "$?"
[ ! -s "${tmp:?}/odhome/.claude/maxine-agents/machine-token" ]
report "failing od: no empty or partial token file left behind" "$?"
(cd "$work" && PATH="${tmp:?}/odstub:$PATH" HOME="${tmp:?}/odhome" "$claim" claim X3) >/dev/null 2>"${tmp:?}/od.claim.err"; rc=$?
[ "$rc" -ne 0 ] && [ -z "$(git -C "$origin" for-each-ref refs/maxine-agents/claim/X3)" ]
report "failing od: claim refuses and creates no claim ref" "$?"
(cd "$work" && PATH="${tmp:?}/odstub:$PATH" HOME="${tmp:?}/odhome" "$kanban_sh" gate-clear X4) >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && [ -z "$(git -C "$origin" for-each-ref refs/maxine-agents/gate-clear/X4)" ]
report "failing od: gate-clear refuses and publishes nothing" "$?"

[ "$fail" -eq 0 ] && echo "check-actor-token: all passed" || echo "check-actor-token: $fail FAILED" >&2
[ "$fail" -eq 0 ]
