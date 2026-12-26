#!/bin/bash
# tests/check-vsm-sync.sh -- selftest for
# plugins/maxine-agents/scripts/vsm-sync.sh + hooks/sync-vsm-telemetry.sh
# (AI-team V3): the durable cross-VM telemetry plane.
#
#   - publish pushes one ref per existing (actor, stream) --
#     refs/maxine-agents/vsm/<actor>/<stream> -- whose payload blob
#     round-trips the local JSONL verbatim; absent streams are skipped.
#   - skip-if-unchanged: a second publish with no new bytes pushes nothing
#     (ref sha unchanged); appending a line publishes again.
#   - fetch (from a SECOND clone -- the fresh-VM stand-in) materializes
#     every actor-stream under .git/maxine-agents/vsm-fetch/ with the records
#     intact, and never touches the working tree.
#   - the Stop hook is silent, exit 0, publishes when enabled, and is a
#     no-op under vsm.durable=false, without a default for it, or without
#     maxine-agents.json.
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
# LOOP361: the published identity is <machine token>/agent/<id>, never host/user.
devloop_machine_token() ( . "$repo_root/plugins/maxine-agents/lib/session-id.sh"; devloop_machine_token )
plugin_root="$repo_root/plugins/maxine-agents"
sync="$plugin_root/scripts/vsm-sync.sh"
hook="$plugin_root/hooks/sync-vsm-telemetry.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-vsm-sync-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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
check_rc() {
    if [ "$3" = "$2" ]; then report "$1" 0; else report "$1 (expected rc=$2, got rc=$3)" 1; fi
}

# =============================================================================
# Fixture: bare origin + work clone, dev-loop on, seeded telemetry.
# =============================================================================
origin="$tmp/origin.git"
work="$tmp/work"
# vsm-sync.sh resolves each stream from its env var first, and this check's fixtures live at the fixture
# root's default <work>/.claude/.<stream>.jsonl paths, so the suite-wide scratch sinks the lib exports
# (LOOP181) would hide them. Point the three at those explicit fixture paths instead of unsetting them:
# unset would re-open the <repo root>/.claude/ fallback of the operator's checkout for this process tree.
MODEL_SPEND_LOG="$work/.claude/.model-spend.jsonl"
ESCALATIONS_LOG="$work/.claude/.escalations.jsonl"
INTERVENTIONS_LOG="$work/.claude/.interventions.jsonl"
export MODEL_SPEND_LOG ESCALATIONS_LOG INTERVENTIONS_LOG
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Sync Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude"
printf '{"enabled":true,"vsm":{"durable":true}}' > "$work/.claude/maxine-agents.json"
printf '.claude/.*.jsonl\n' > "$work/.gitignore"
: > "$work/README.md"
git -C "$work" add README.md .gitignore
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main

printf '{"ts":"2026-08-27T01:00:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s"}\n' > "$work/.claude/.vsm.jsonl"
printf '{"ts":"2026-08-27T01:05:00Z","card":"FIX1","model":"sonnet","tokens":100,"tool_uses":9,"duration_ms":1,"outcome":"merged","retries":0}\n' > "$work/.claude/.model-spend.jsonl"
# escalations / interventions / review-catches deliberately absent.

sid_env="MAXINE_AGENTS_SESSION_ID=testsid1"
actor="$(devloop_machine_token)/agent/testsid1"

# =============================================================================
# 1. Publish: refs per existing stream; payload round-trips; skips absent.
# =============================================================================
out=$(cd "$work" && env $sid_env "$sync" publish); rc=$?
check_rc "publish exits 0" 0 "$rc"
case "$out" in
    *"2 published"*) report "publish reports exactly the 2 existing streams" 0 ;;
    *) report "publish should report 2 published (got: $out)" 1 ;;
esac
git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | grep -q . \
    && report "vsm stream ref exists on origin" 0 \
    || report "expected maxine-agents/vsm/$actor/vsm ref" 1
git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/escalations" | grep -q . \
    && report "an absent stream must not publish a ref" 1 \
    || report "an absent stream publishes no ref" 0

roundtrip=$(cd "$work" && env $sid_env REF_LIB="$plugin_root/lib/ref-store.sh" \
    /bin/bash -c '. "$REF_LIB" && refstore_read_file vsm "'"$actor"'/vsm"')
[ "$roundtrip" = "$(cat "$work/.claude/.vsm.jsonl")" ] \
    && report "published payload round-trips the local JSONL verbatim" 0 \
    || report "payload mismatch: [$roundtrip]" 1

# LOOP162: under the harness's per-conversation id the actor stays the CLONE's -- two
# conversations publish one ref set, not one each
printf '{"ts":"2026-08-27T01:06:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s"}\n' >> "$work/.claude/.vsm.jsonl"
(cd "$work" && CLAUDE_CODE_SESSION_ID=conv-1 "$sync" publish) >/dev/null 2>&1
printf '{"ts":"2026-08-27T01:07:00Z","event":"phase","card":"FIX1","phase":"pull","actor":"h/u/s"}\n' >> "$work/.claude/.vsm.jsonl"
(cd "$work" && CLAUDE_CODE_SESSION_ID=conv-2 "$sync" publish) >/dev/null 2>&1
git ls-remote "$origin" "refs/maxine-agents/vsm/*/conv-*" | grep -q . \
    && report "a harness session id must not become a vsm actor (one ref set per conversation)" 1 \
    || report "two conversations publish under the clone's actor, not one actor each" 0
n_actor=$(git ls-remote "$origin" 'refs/maxine-agents/vsm/*' | sed -n 's|.*refs/maxine-agents/vsm/\(.*\)/[^/]*$|\1|p' | sort -u | grep -vc "/testsid1$")
check_rc "the two conversations share ONE clone actor" 1 "$n_actor"

# =============================================================================
# 2. Skip-if-unchanged, republish-on-append.
# =============================================================================
sha1=$(git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1)
out=$(cd "$work" && env $sid_env "$sync" publish)
sha2=$(git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1)
[ "$sha1" = "$sha2" ] && report "unchanged stream: second publish pushes nothing (sha stable)" 0 \
    || report "second publish should have been skipped ($sha1 vs $sha2)" 1
case "$out" in
    *"0 published"*) report "second publish reports 0 published" 0 ;;
    *) report "second publish should report 0 published (got: $out)" 1 ;;
esac

printf '{"ts":"2026-08-27T02:00:00Z","event":"phase","card":"FIX1","phase":"done","actor":"h/u/s"}\n' >> "$work/.claude/.vsm.jsonl"
out=$(cd "$work" && env $sid_env "$sync" publish)
sha3=$(git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1)
[ "$sha3" != "$sha2" ] && report "an appended line republishes (sha moves)" 0 \
    || report "expected a new sha after append" 1

# =============================================================================
# 3. Fetch from a second clone (fresh-VM stand-in).
# =============================================================================
clone2="$tmp/clone2"
git clone -q "$origin" "$clone2" 2>/dev/null
git -C "$clone2" config user.email t2@example.com
git -C "$clone2" config user.name "Sync Test 2"
mkdir -p "$clone2/.claude"
printf '{"enabled":true,"vsm":{"durable":true}}' > "$clone2/.claude/maxine-agents.json"
before=$(git -C "$clone2" status --porcelain)
out=$(cd "$clone2" && "$sync" fetch); rc=$?
check_rc "fetch exits 0" 0 "$rc"
fetched_vsm=$(cat "$clone2"/.git/maxine-agents/vsm-fetch/*testsid1__vsm.jsonl 2>/dev/null)
case "$fetched_vsm" in
    *'"phase":"done"'*) report "fetched actor-stream carries the appended record" 0 ;;
    *) report "fetch should materialize the vsm stream (got: $fetched_vsm)" 1 ;;
esac
after=$(git -C "$clone2" status --porcelain)
[ "$before" = "$after" ] && report "fetch never touches the working tree" 0 \
    || report "fetch dirtied the tree: [$after]" 1

# =============================================================================
# 4. The Stop hook: silent, exit 0, publishes; gated off cleanly.
# =============================================================================
printf '{"ts":"2026-08-27T03:00:00Z","event":"mark","card":"FIX2","phase":"merged","actor":"h/u/s"}\n' >> "$work/.claude/.vsm.jsonl"
hook_out=$(printf '{}' | (cd "$work" && env $sid_env "$hook") 2>&1); rc=$?
check_rc "Stop hook exits 0" 0 "$rc"
[ -z "$hook_out" ] && report "Stop hook is byte-silent" 0 \
    || report "Stop hook must be silent (got: $hook_out)" 1
sha4=$(git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1)
[ "$sha4" != "$sha3" ] && report "Stop hook actually published the new record" 0 \
    || report "Stop hook should have published" 1

printf '{"enabled":true,"vsm":{"durable":false}}' > "$work/.claude/maxine-agents.json"
printf '{"ts":"2026-08-27T04:00:00Z","event":"mark","card":"FIX3","phase":"merged","actor":"h/u/s"}\n' >> "$work/.claude/.vsm.jsonl"
hook_out=$(printf '{}' | (cd "$work" && env $sid_env "$hook") 2>&1); rc=$?
check_rc "vsm.durable=false: hook still exits 0" 0 "$rc"
sha5=$(git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1)
[ "$sha5" = "$sha4" ] && report "vsm.durable=false: nothing published" 0 \
    || report "vsm.durable=false must not publish" 1

# Only the exact value true publishes, through the script and through the hook.
printf '{"enabled":true,"vsm":{"durable":"off"}}' > "$work/.claude/maxine-agents.json"
for leg in "$sync publish" "$hook"; do
    printf '{}' | (cd "$work" && env $sid_env $leg) >/dev/null 2>&1
    sha5=$(git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1)
    [ "$sha5" = "$sha4" ] && report "vsm.durable=\"off\": nothing published by ${leg##*/}" 0 \
        || report "vsm.durable=\"off\" must not publish (${leg##*/})" 1
done

# No default to read (a plugin copy without defaults.json, vsm.durable not set): neither the script nor the hook
# pushes. The same copy pushes once the owner sets vsm.durable, so the silence above is not a broken copy.
bare="$tmp/bare-plugin"
mkdir -p "${bare:?}"
cp -R "$plugin_root/lib" "$plugin_root/hooks" "$plugin_root/scripts" "${bare:?}/"
no_default_run() {
    (cd "$work" && env $sid_env CLAUDE_PLUGIN_ROOT="$bare" "$bare/scripts/vsm-sync.sh" publish) >/dev/null 2>&1
    printf '{}' | (cd "$work" && env $sid_env CLAUDE_PLUGIN_ROOT="$bare" "$bare/hooks/sync-vsm-telemetry.sh") >/dev/null 2>&1
    git ls-remote "$origin" "refs/maxine-agents/vsm/$actor/vsm" | cut -f1
}
printf '{"enabled":true}' > "$work/.claude/maxine-agents.json"
sha6=$(no_default_run)
[ "$sha6" = "$sha5" ] && report "no default for vsm.durable can be read: nothing published" 0 \
    || report "no default for vsm.durable can be read: nothing may be published" 1
printf '{"enabled":true,"vsm":{"durable":true}}' > "$work/.claude/maxine-agents.json"
printf '{"ts":"2026-08-27T05:00:00Z","event":"mark","card":"FIX4","phase":"merged","actor":"h/u/s"}\n' >> "$work/.claude/.vsm.jsonl"
sha7=$(no_default_run)
[ "$sha7" != "$sha6" ] && report "the same copy publishes once vsm.durable is true" 0 \
    || report "the copy without defaults.json should publish with vsm.durable true" 1

nodl="$tmp/nodl"
make_fixture_repo "$nodl"
hook_out=$(printf '{}' | (cd "$nodl" && "$hook") 2>&1); rc=$?
check_rc "no maxine-agents.json: hook exits 0" 0 "$rc"
[ -z "$hook_out" ] && report "no maxine-agents.json: hook is byte-silent" 0 \
    || report "no maxine-agents.json: hook must be silent" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-vsm-sync: ok (all checks passed)"
    exit 0
fi
echo "check-vsm-sync: $fail check(s) failed" >&2
exit 1
