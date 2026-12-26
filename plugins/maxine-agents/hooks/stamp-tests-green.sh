#!/bin/bash
# PostToolUse hook for Bash tool calls: the marker-plane writer half. On-switch: devloop_enabled. When the
# just-executed command matched one of gate.stampCommands (default [] = never stamps, a harmless no-op)
# and exited 0, write the tests-green markers: sha-<sha>-tests-green.json (per commit),
# branch-<slug>-tests-green.json (per lane branch) and the legacy shared HEAD-tests-green.json.
# check-pre-pr.sh (the reader half) reads them to allow `gh pr create`, gated on "tests-green" being in
# gate.prRequires. gate.stampCommands (a list of command substrings) is the only matcher; a consumer
# names whatever gate command(s) count as a green run (e.g. ["tests/run-all.sh"]). Wrapper scripts that
# self-stamp in-process are a swift-gates-layer concern, out of scope here.
# Worktree note: markers are anchored at the MAIN repo's `.claude/.pr-checks/` (resolved via
# `git rev-parse --git-common-dir`) so writer and reader agree on one path from any cwd.
# No-op on any other command, a non-zero exit, a run that has not finished, missing jq, or outside a git worktree.
set -uo pipefail

_stg_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_stg_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_stg_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_stg_dir/../lib/hook-advise.sh" 2>/dev/null || true
# shellcheck source=/dev/null
. "$_stg_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_stg_dir/../lib/branch-slug.sh"
# shellcheck source=/dev/null
. "$_stg_dir/../lib/command-shape.sh"

devloop_enabled || exit 0
devloop_heartbeat "stamp-tests-green.sh"

payload=$(cat)
# A backgrounded dispatch fires PostToolUse at launch, when HEAD may predate
# a commit landing while the test runs. Skip stamping it.
if [[ "$(_devloop_getpath "$payload" tool_input.run_in_background)" == "true" ]]; then exit 0; fi
# A run that Claude Code moved to the background is still going, and an interrupted one did not finish: the response
# carries no exit code, so neither may be read as a success.
if [[ -n "$(_devloop_getpath "$payload" tool_response.backgroundTaskId)" ]]; then exit 0; fi
if [[ "$(_devloop_getpath "$payload" tool_response.interrupted)" == "true" ]]; then exit 0; fi
command=$(_devloop_getpath "$payload" tool_input.command)
exit_code=$(_devloop_getpath "$payload" tool_response.exit_code)
[[ -n "$exit_code" ]] || exit_code=$(_devloop_getpath "$payload" tool_response.exitCode)
[[ -n "$exit_code" ]] || exit_code=0
payload_cwd=$(_devloop_getpath "$payload" cwd)

# NB: no early exit on a non-zero exit_code any more (AI-team V2) — a RED
# run of a stamp command is still a test_run (outcome=fail) for telemetry;
# only the STAMP below stays green-run-only.

# Whole-command match, not substring. Plain-data heredoc
# bodies are stripped first (strip_data_heredocs), then the command is split
# on &&, ;, | and newlines; a segment (whitespace-trimmed, after any leading
# VAR=value / env / time / nohup / bash -x prefixes) matches the entry when
# it IS the entry, the entry plus " <args>", or the entry behind a ./, sh ,
# bash  or /bin/bash  prefix. Quoted spans ("..." / '...', also multi-line)
# are blanked first (strip_quoted_spans), so a commit message with
# `scripts/test.sh` on its own line is text, not a run. Not stamped either: a
# match that is not the LAST stage of a pipeline (`scripts/test.sh | tail`
# swallows the exit code without pipefail) and one that is backgrounded
# (`scripts/test.sh &` exits 0 before the test runs). So `cat scripts/test.sh`, `echo scripts/test.sh`
# and `grep x scripts/test.sh` do not stamp, and neither does a run whose
# failure is swallowed: ANY `||` in the (stripped) command refuses the stamp
# (`true || scripts/test.sh`, `scripts/test.sh || true`).
# The matched segment must also be the LAST command -- anything
# after it (`;`, a newline, `&&`, `|`, `&`) refuses the stamp, because the tool's
# exit code (what this hook stamps from) is then the LAST command's, not the
# gate's (`gate; echo rc=$?` exits 0 on a red gate), or HEAD may have moved
# after the gate ran (`gate && git checkout other`). Segments BEFORE the gate
# are limited to plain simple commands by hook_leading_cd_target below (`cd <dir> && gate`). Both the HEAD and the branch
# marker come from this one matcher. (The merge stamp has no command parse at
# all -- scripts/merge-gate.sh runs the gate itself -- so there is no shared
# helper to reuse.)
_stg_cmd_matches() {
    local cmd="$1" entry="$2" seg pre changed cand=0 ok
    cmd=$(strip_data_heredocs "$cmd")
    cmd=$(strip_quoted_spans "$cmd")
    case "$cmd" in *"||"*) return 1 ;; esac
    # `|` becomes its own "|PIPE" line: a matched segment followed by one is
    # a non-last pipe stage (its exit code is swallowed without pipefail).
    cmd=$(printf '%s' "$cmd" | sed 's/&&/\
/g; s/;/\
/g; s/|/\
|PIPE\
/g')
    while IFS= read -r seg; do
        seg="${seg#"${seg%%[![:space:]]*}"}"
        seg="${seg%"${seg##*[![:space:]]}"}"
        [[ -n "$seg" ]] || continue
        # A candidate stands only if NOTHING follows it -- no pipe
        # stage (swallowed exit code), no `;`/newline command (its exit code
        # replaces the gate's: `gate; echo rc=$?`), no `&&` command (it can
        # move HEAD after the gate ran: `gate && git checkout other`). The
        # gate segment is the last segment; a trailing `;` or newline (no
        # further command) is harmless.
        if [[ "$cand" -eq 1 ]]; then cand=0; fi
        [[ "$seg" == "|PIPE" ]] && continue
        changed=1
        while [[ "$changed" -eq 1 ]]; do
            changed=0
            if [[ "$seg" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+(.*)$ ]]; then
                seg="${BASH_REMATCH[1]}"; changed=1
            else
                for pre in "env " "time " "nohup " "bash -x "; do
                    case "$seg" in "$pre"*) seg="${seg#"$pre"}"; seg="${seg#"${seg%%[![:space:]]*}"}"; changed=1; break ;; esac
                done
            fi
        done
        # backgrounded (`cmd &`, `cmd & other`): exits 0 before the test runs
        if [[ "$seg" =~ (^|[[:space:]])\&([[:space:]]|$) ]]; then continue; fi
        ok=0
        for pre in "" "./" "sh " "bash " "/bin/bash "; do
            case "$seg" in
                "$pre$entry"|"$pre$entry "*) ok=1 ;;
            esac
        done
        [[ "$ok" -eq 1 ]] && cand=1
    done <<STGEOF
$cmd
STGEOF
    [[ "$cand" -eq 1 ]] && return 0
    return 1
}

stamp_cmds_raw=$(devloop_config gate.stampCommands '[]')
matched=""
if [[ -n "$stamp_cmds_raw" && -n "$command" ]]; then
    entries=$(printf '%s' "$stamp_cmds_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        if _stg_cmd_matches "$command" "$entry"; then matched="$entry"; break; fi
    done <<EOF
$entries
EOF
fi
# The resolved gate.merge (default: gate.test) and gate.test always
# count as stamp commands for tests-green, in addition to gate.stampCommands.
# (The MERGE stamp is NOT written here: scripts/merge-gate.sh is its only
# writer, so no command line is parsed to decide what was tested.)
merge_suite=$(devloop_config gate.merge "")
test_suite=$(devloop_config gate.test "")
[[ -n "$merge_suite" ]] || merge_suite="$test_suite"
if [[ -z "$matched" && -n "$command" ]]; then
    for entry in "$merge_suite" "$test_suite"; do
        [[ -n "$entry" ]] || continue
        if _stg_cmd_matches "$command" "$entry"; then matched="$entry"; break; fi
    done
fi
[[ -n "$matched" ]] || exit 0

# Jurisdiction pre-check — skip entirely when the command's effective target
# positively, cleanly resolves OUTSIDE this repo. Without this, a green run
# against a FOREIGN repo (cwd pinned to this repo regardless of the
# command's own cd) would stamp THIS repo's own HEAD as tests-green — a
# false pass, not merely an over-block.
#
# Stamp the tree the gate actually ran in. The payload cwd is the
# session's cwd (often the MAIN checkout); a `cd <review-worktree> && gate`
# command ran in the worktree, whose HEAD and branch are what check-pre-pr.sh
# (which resolves the same leading-cd chain) will look up. The tree is resolved
# ONLY from LEADING `cd <dir> &&` links, applied in order (`cd a && cd b &&
# gate` ran in b), and only when the whole command has a shape the resolver
# can prove (an allowlist -- see hook_leading_cd_target). Anything
# else means the gate's tree is not knowable: no stamp (a stamp for the wrong
# tree is a false pass; no stamp is only a re-run).
if ! eff_target=$(hook_leading_cd_target "$command" "$payload_cwd"); then
    # A "no stamp" warning is for the agent, so it goes out as PostToolUse additionalContext JSON
    # (lib/hook-advise.sh), not exit-0 stderr. The "tests-green for <sha>" confirmations below stay on stderr.
    hook_advise PostToolUse "[stamp] not stamping: the directory the gate ran in cannot be told from the command. Run it as \"cd <dir> && <gate>\" (cd links joined by && only), with every command word spelled plainly: no quote, backslash, line continuation inside the word or expansion in it (\"cd\", \\cd, c\"''\"d, \$x), and no cd/pushd/popd/source/eval/git -C, keyword or subshell after the leading chain" 2>/dev/null || true
    exit 0
fi
hook_in_jurisdiction "$eff_target" || exit 0
if [[ -n "$payload_cwd" && -d "$payload_cwd" ]]; then
    cd "$payload_cwd" || exit 0
fi
# A resolved tree that is not an enterable directory gets no stamp (falling
# back to the payload cwd would stamp the wrong tree whenever the cd had moved)
if [[ -z "$eff_target" ]] || ! cd "$eff_target" 2>/dev/null; then
    hook_advise PostToolUse "[stamp] not stamping: ${eff_target:-the resolved tree} is not a directory that can be entered" 2>/dev/null || true
    exit 0
fi

git_common=$(git rev-parse --git-common-dir 2>/dev/null) || exit 0
git_common_abs=$(cd "$git_common" 2>/dev/null && pwd) || exit 0
main_root=$(dirname "$git_common_abs")

sha=$(git rev-parse HEAD 2>/dev/null || echo "")
[[ -z "$sha" ]] && exit 0

# AI-team V2: every finished stamp-command run — pass AND fail — is a
# test_run loop-telemetry event (suite, outcome, sha, duration when the
# payload carries one). This is the event xrepo-telemetry.sh's
# escalation-rate denominator reads; until now nothing produced it, so the
# rate was structurally n/a. Best-effort by loop-telemetry's contract
# (incl. its tier-c coverage guard — an un-inited consumer stays clean).
dur_ms=$(_devloop_getpath "$payload" tool_response.duration_ms)
dur_s=0
case "$dur_ms" in
    ''|*[!0-9]*) dur_s=0 ;;
    *) dur_s=$((dur_ms / 1000)) ;;
esac
outcome=pass
[[ "$exit_code" == "0" ]] || outcome=fail
lt_helper="$_stg_dir/../scripts/loop-telemetry.sh"
if [[ -f "$lt_helper" ]]; then
    # shellcheck source=/dev/null
    . "$lt_helper" 2>/dev/null || true
    if command -v emit_test_run >/dev/null 2>&1; then
        emit_test_run "$matched" "$dur_s" "$outcome" "$sha" 2>/dev/null || true
    fi
fi

# The STAMP itself remains strictly green-run-only.
[[ "$exit_code" == "0" ]] || exit 0

mkdir -p "$main_root/.claude/.pr-checks"

ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
marker="$main_root/.claude/.pr-checks/HEAD-tests-green.json"
printf '{"sha":"%s","suite":"%s","timestamp":"%s"}\n' "$sha" "$matched" "$ts" > "$marker"

printf '[stamp] tests-green for %s -> %s\n' "$sha" "$marker" >&2   # stderr-ok: success receipt, nothing for the agent to do

# The HEAD marker above is ONE file for the whole repo, so parallel
# worktrees overwrite each other (last writer wins) -- and a detached-HEAD
# run has no branch marker to fall back on. ALSO write a marker keyed by the
# exact commit: sha-<full40sha>-tests-green.json (same JSON), which
# check-pre-pr.sh / receipt.sh look up FIRST for the sha they are checking.
# HEAD-tests-green.json stays for older readers. Old sha markers are pruned
# by mtime (14 days) so the directory stays bounded.
sha_marker="$main_root/.claude/.pr-checks/sha-${sha}-tests-green.json"
cp "$marker" "$sha_marker" 2>/dev/null || true
find "$main_root/.claude/.pr-checks" -name 'sha-*-tests-green.json' -mtime +14 -exec rm -f {} \; 2>/dev/null || true

# AI-team F4: ALSO write a PER-BRANCH marker, so N in-flight lane branches
# can each hold a valid stamp — the single HEAD marker above goes stale
# the moment any other lane stamps, which is what forced one-card-at-a-
# time merges. Written from the branch checked out where the gate
# actually ran (the worktree); skipped when detached or on a protected
# branch (guards.protectedBranches, default ["main"] — the single-lane
# main-checkout flow keeps pure legacy semantics). Slug: "/" -> "__",
# any other non-[A-Za-z0-9._-] byte -> "_" — via lib/branch-slug.sh's
# devloop_branch_slug, which check-pre-pr.sh and
# merge-queue.sh also source, so all three can never disagree.
# Old branch markers are pruned by mtime so the plane can't grow
# unbounded.
branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD")
if [[ -n "$branch" && "$branch" != "HEAD" ]]; then
    protected_raw=$(devloop_config guards.protectedBranches '["main"]')
    if ! printf '%s' "$protected_raw" | grep -qF "\"$branch\""; then
        branch_slug=$(devloop_branch_slug "$branch")
        branch_json=$(printf '%s' "$branch" | sed 's/\\/\\\\/g; s/"/\\"/g')   # escape the JSON string
        branch_marker="$main_root/.claude/.pr-checks/branch-${branch_slug}-tests-green.json"
        printf '{"sha":"%s","suite":"%s","timestamp":"%s","branch":"%s"}\n' \
            "$sha" "$matched" "$ts" "$branch_json" > "$branch_marker"
        printf '[stamp] tests-green (branch %s) for %s -> %s\n' "$branch" "$sha" "$branch_marker" >&2   # stderr-ok: success receipt, nothing for the agent to do
        find "$main_root/.claude/.pr-checks" -name 'branch-*-tests-green.json' -mtime +7 -exec rm -f {} \; 2>/dev/null || true
    fi
fi

exit 0
