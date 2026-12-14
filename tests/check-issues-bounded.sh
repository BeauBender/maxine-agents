#!/bin/bash
# tests/check-issues-bounded.sh -- LOOP163: the issues-mode `gh issue list` reads
# (plugins/maxine-agents/scripts/kanban-issues-lib.sh, kanban-board.sh) run under lib/bounded.sh's
# devloop_bounded, so a remote that never answers cannot hang `claim-card.sh ready` or the board.
#
#   1. `claim-card.sh ready --source=issues` against a gh that hangs (and ignores SIGALRM/TERM)
#      returns within the ISSUES_TIMEOUT bound and replays the cached snapshot with a `# drift:`
#      line that names the timeout.
#   2. With no cached snapshot it fails loudly, still within the bound.
#   3. The id lookups (_issues_number_for_id, _issues_done_number_for_id, _issues_all_card_ids)
#      fail within the bound, naming the timeout.
#   4. `kanban-board.sh --source=issues` fails within the bound and names the timeout.
#   5. No hung gh is left running after any of the above.
#   6. No `gh issue list` in the two files bypasses _issues_gh_read (scan), and the scan
#      finds raw calls in every command position in a fixture.
#   7. ISSUES_TIMEOUT outside 1-99999 (a perl switch, inf, 0, a huge value) falls back to 30.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-issues-bounded.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

# a gh that does not answer for 30 s (past every limit below, so an unbounded read still fails in
# minutes, not hours): it ignores ALRM and TERM (Go's runtime ignores the alarm), so only the box's
# group KILL ends it; each start records its pid for the leftover check
gh_bin="$tmp/gh-bin"
mkdir -p "$gh_bin"
cat > "$gh_bin/gh" <<'GHEOF'
#!/bin/bash
trap '' ALRM TERM
echo "$$" >> "$HANG_PIDS"
sleep 30
GHEOF
chmod +x "$gh_bin/gh"
export HANG_PIDS="$tmp/hang.pids"
: > "$HANG_PIDS"

root="$tmp/repo"
make_fixture_repo "$root" '{"kanban":{"source":"issues"}}'
mkdir -p "$root/.claude"
export KANBAN_ISSUES_REPO="fake-owner/fake-repo"
export KANBAN_ROOT="$root"
export ISSUES_TIMEOUT=1
unset CLAIM_GH_REPO
PATH="$gh_bin:$PATH"; export PATH

no_leftovers() {
    local p left="" n=0
    # poll until every recorded gh is gone (up to 3 s) instead of a fixed sleep
    while [ "$n" -lt 30 ]; do
        left=""
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            kill -0 "$p" 2>/dev/null && left="$left $p"
        done < "$HANG_PIDS"
        [ -z "$left" ] && break
        sleep 0.1; n=$((n + 1))
    done
    [ -z "$left" ]
}

# 1. ready with a cached snapshot: replayed, within the bound
printf 'backlog\tid:CACHED1,state:backlog\n' > "$root/.claude/.issues-ready-cache.tsv"
SECONDS=0
out=$(cd "$root" && /bin/bash "$plugin_root/scripts/claim-card.sh" ready --source=issues 2>"$tmp/r1.err"); rc=$?
took=$SECONDS
{ [ "$rc" -eq 0 ] && [ "$took" -lt 10 ]; }; report "ready: a hung gh returns within the bound (rc $rc, ${took}s)" $?
case "$out" in *CACHED1*) r=0 ;; *) r=1 ;; esac
report "ready: the cached snapshot is replayed (out: $out)" $r
grep -q '^# drift:.*timed out after 1s' "$tmp/r1.err"; report "ready: the drift line names the timeout" $?
no_leftovers; report "ready: no hung gh left running" $?

# 2. no cached snapshot: loud failure, still within the bound
rm -f "$root/.claude/.issues-ready-cache.tsv"
: > "$HANG_PIDS"
SECONDS=0
out=$(cd "$root" && /bin/bash "$plugin_root/scripts/claim-card.sh" ready --source=issues 2>"$tmp/r2.err"); rc=$?
took=$SECONDS
{ [ "$rc" -ne 0 ] && [ "$took" -lt 10 ]; }; report "ready, no cache: fails within the bound (rc $rc, ${took}s)" $?
grep -q 'no cached snapshot.*timed out after 1s' "$tmp/r2.err"; report "ready, no cache: the error names the timeout" $?
no_leftovers; report "ready, no cache: no hung gh left running" $?

# 3. the id lookups
: > "$HANG_PIDS"
for fn in "_issues_number_for_id X1" "_issues_done_number_for_id X1" "_issues_all_card_ids"; do
    SECONDS=0
    # shellcheck disable=SC2086 # fn carries its argument
    (cd "$root" && /bin/bash -c '. "$1/scripts/kanban-lib.sh" && . "$1/scripts/kanban-issues-lib.sh" && shift && "$@"' _ "$plugin_root" $fn) >/dev/null 2>"$tmp/id.err"; rc=$?
    took=$SECONDS
    { [ "$rc" -ne 0 ] && [ "$took" -lt 8 ]; }; report "${fn%% *}: a hung gh fails within the bound (rc $rc, ${took}s)" $?
    grep -q 'timed out after 1s (ISSUES_TIMEOUT)' "$tmp/id.err"; report "${fn%% *}: the failure names the timeout" $?
done
no_leftovers; report "id lookups: no hung gh left running" $?

# 4. the board
: > "$HANG_PIDS"
SECONDS=0
(cd "$root" && /bin/bash "$plugin_root/scripts/kanban-board.sh" --source=issues --output "$tmp/board.html") >/dev/null 2>"$tmp/b.err"; rc=$?
took=$SECONDS
{ [ "$rc" -ne 0 ] && [ "$took" -lt 10 ]; }; report "board: a hung gh fails within the bound (rc $rc, ${took}s)" $?
grep -q 'issue list (REST) failed for state:backlog: gh timed out after 1s (ISSUES_TIMEOUT)' "$tmp/b.err"; report "board: the error names the timeout" $?
no_leftovers; report "board: no hung gh left running" $?

# 6. scan: every `gh issue list` in the two files goes through _issues_gh_read
raw_list() {
    # gh in command position: line start, `$(`, a backquote, after ; & | ! (, after a keyword
    # (if/then/else/do/while/until/exec/command/time) or an env prefix (VAR=x) -- not a message
    grep -nE '(^[[:space:]]*|\$\(|`|[;&|!(][[:space:]]*|(^|[^[:alnum:]_])(if|then|else|elif|do|while|until|exec|command|time)[[:space:]]+|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)gh issue list' "$@" 2>/dev/null \
        | grep -vE '^([^:]+:)?[0-9]+:[[:space:]]*#' || true
}
left=$(raw_list "$plugin_root/scripts/kanban-issues-lib.sh" "$plugin_root/scripts/kanban-board.sh")
[ -z "$left" ]; report "no raw gh issue list in kanban-issues-lib.sh or kanban-board.sh${left:+ (left: $left)}" $?
# fixture: two lines the scan must skip (a comment, a message), then seven raw calls it must find
printf '%s\n' '# gh issue list in a comment is fine' '    echo "kanban: gh issue list failed for state:x"' \
    '    out=$(gh issue list -R "$repo" --json labels)' '    gh issue list -R "$repo" --state all \\' \
    '    if gh issue list -R "$repo" --label x >/dev/null; then' '    ids=`gh issue list -R "$repo"`' \
    '    then gh issue list -R "$repo"' '    GH_PAGER= gh issue list -R "$repo"' \
    '    x=1; y=$(true) && gh issue list -R "$repo"' > "$tmp/probe.sh"
hit=$(raw_list "$tmp/probe.sh")
n=$(printf '%s\n' "$hit" | grep -c .)
skipped=$(printf '%s\n' "$hit" | grep -cE '^[12]:' || true)
{ [ "$n" -eq 7 ] && [ "$skipped" -eq 0 ]; }
report "the scan finds all seven raw calls and skips the comment and the message (fixture: $n hit(s))" $?

# 6b. LOOP209: the Issues reads are `gh api repos/<repo>/issues` now, so the same scan runs on them.
# In the two files no `gh api` is in command position at all (the reads are _issues_rest_list /
# _issues_rest_view -> _issues_gh_read[_for], the one time box); across every script, a `gh api` of
# an issues LIST endpoint (".../issues?" or ".../issues" closing the word) must run under
# devloop_bounded on the same line, so a new unbounded REST read fails here.
raw_api() { # <regex-tail> files... -- `gh api` in command position (same prefix grammar as raw_list)
    local tail="$1"; shift
    grep -nE '(^[[:space:]]*|\$\(|`|[;&|!(][[:space:]]*|(^|[^[:alnum:]_])(if|then|else|elif|do|while|until|exec|command|time)[[:space:]]+|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)gh[[:space:]]+api'"$tail" "$@" 2>/dev/null \
        | grep -vE '^([^:]+:)?[0-9]+:[[:space:]]*#' || true
}
left=$(raw_api '' "$plugin_root/scripts/kanban-issues-lib.sh" "$plugin_root/scripts/kanban-board.sh")
[ -z "$left" ]; report "no raw gh api in kanban-issues-lib.sh or kanban-board.sh${left:+ (left: $left)}" $?
unbounded=""
for f in "$plugin_root"/scripts/*.sh "$plugin_root"/lib/*.sh; do
    [ -f "$f" ] || continue
    hit=$(raw_api '.*/issues([?"[:space:]]|$)' "$f" | grep -v 'devloop_bounded' | grep -vE 'issues/[0-9$]' || true)
    [ -n "$hit" ] && unbounded="$unbounded ${f#"$repo_root"/}"
done
[ -z "$unbounded" ]; report "every gh api issues-list read runs under devloop_bounded${unbounded:+ (unbounded:$unbounded)}" $?
printf '%s\n' '# gh api repos/o/r/issues in a comment' '    echo "from gh api repos/o/r/issues"' \
    '    out=$(gh api "repos/$repo/issues?state=all")' '    devloop_bounded 9 gh api "repos/$repo/issues?x=1"' \
    '    gh api repos/o/r/issues' > "$tmp/probe-api.sh"
hit=$(raw_api '.*/issues([?"[:space:]]|$)' "$tmp/probe-api.sh" | grep -v 'devloop_bounded')
n=$(printf '%s\n' "$hit" | grep -c .)
[ "$n" -eq 2 ]; report "the REST scan finds the two unbounded issues reads and skips the comment, the message and the bounded one (fixture: $n)" $?

# 7. ISSUES_TIMEOUT is a positive integer or the default: never a perl switch, inf, 0 or huge
bad=""
for v in "" abc 0 05 -5 '-MPOSIX;system(q(true))' inf nan 0x10 123456 99999999999999999999 '1 2'; do
    got=$(ISSUES_TIMEOUT="$v" /bin/bash -c '. "$1/scripts/kanban-lib.sh" && . "$1/scripts/kanban-issues-lib.sh" && _issues_read_timeout' _ "$plugin_root")
    [ "$got" = 30 ] || bad="$bad [$v]->$got"
done
for v in 1 7 99999; do
    got=$(ISSUES_TIMEOUT="$v" /bin/bash -c '. "$1/scripts/kanban-lib.sh" && . "$1/scripts/kanban-issues-lib.sh" && _issues_read_timeout' _ "$plugin_root")
    [ "$got" = "$v" ] || bad="$bad [$v]->$got"
done
[ -z "$bad" ]; report "ISSUES_TIMEOUT: only 1-99999 is taken, anything else is 30${bad:+ (bad:$bad)}" $?

if [ "$fail" -gt 0 ]; then
    echo "check-issues-bounded: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-issues-bounded: ok"
