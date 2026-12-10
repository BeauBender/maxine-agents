# shellcheck shell=bash
# tests/lib/scout-fixtures.sh -- fixture builders for the talent-scout
# selftests (tests/check-scout-*.sh).
#
# SOURCED, not executed: no `set -e`/`set -u` here (fixture-repo.sh /
# hermetic-git.sh convention). bash-3.2-safe: no associative arrays, no
# mapfile, no process substitution, no ${var^^}. No EXIT trap (bash keeps
# ONE EXIT handler; a lib trap would clobber the check's own).
#
# Public API:
#   make_scout_git_fixture <dir> [handle]
#       A real git repository whose history exercises every role and
#       marker collect-git-remote.sh knows, with backdated commits
#       (GIT_AUTHOR_DATE / GIT_COMMITTER_DATE, mixed +0000 and -0700
#       offsets). handle defaults to "octoscout"; the candidate's author
#       identity is "<handle>@users.noreply.github.com". Contents:
#         - 40 commits on 2026-08-29 (local -0700) by the candidate, each
#           carrying a Claude Code co-author trailer + a Claude-Session
#           trailer, spread over hours 05..23           (T1/T5/A1/A5)
#         - 5 commits AUTHORED by "Claude <noreply@anthropic.com>" and
#           committed by the candidate on the same day    (A3 agent-author)
#         - one commit each with an aider subject, a Codex co-author, a
#           Cursor Made-with trailer, a Copilot co-author, a Jules
#           co-author, a Gemini co-author, a Devin co-author and a
#           generic Generated-by trailer                  (A2 distinct tools)
#         - a Revert commit, a merge commit, a dependabot[bot] commit,
#           3 commits by a stranger, 3 candidate commits a year earlier
#           (2025-08-29..31)                              (info / G1 / roles)
#         - a second branch `feature/burst` whose tip lands on 2026-08-29 (O3)
#         - tree: CLAUDE.md, .claude/settings.json, .cursor/rules/x.mdc,
#           .mcp.json, .claude-plugin/plugin.json, docs/plans/p.md,
#           tests/t.sh, .github/workflows/ci.yml, README.md,
#           .worktreeinclude                              (every tree signal)
#       uploadpack.allowFilter is set so `git clone --filter=blob:none`
#       from the file:// URL takes the partial-clone path.
#   make_fake_curl <bin_dir> <fixture_dir>
#       A `curl` shim that serves the same fixture layout
#       lib/scout-cache.sh reads (sanitized-name .json/.status/.headers,
#       optional urlmap.tsv), honours -o/-D/-w '%{http_code}', and logs
#       every URL to <fixture_dir>/curl-calls.log -- for the LIVE code path
#       of _scout_http_get (pacing, retries, cache store) without a
#       network. A miss answers 404 with an empty body.
#   make_fake_gh_scout <bin_dir> <fixture_dir>
#       A `gh` shim for `gh api <path>` and `gh api graphql -f ...`
#       backed by the same fixture layout under
#       api.github.com_<path>.json, logging argv to
#       <fixture_dir>/gh-calls.log; a fixture ".status" of 403/404/429
#       exits 1 with "HTTP <status>" on stderr the way real gh does.
#       `gh auth status` succeeds unless <fixture_dir>/auth-fail exists.

# _sf_commit <repo> <iso-date-with-offset> <author-name> <author-email> <subject> [body] [committer-name] [committer-email]
_sf_commit() {
    _sf_repo="$1"; _sf_date="$2"; _sf_an="$3"; _sf_ae="$4"; _sf_subject="$5"; _sf_body="${6:-}"
    _sf_cn="${7:-$_sf_an}"; _sf_ce="${8:-$_sf_ae}"
    _sf_msg="$_sf_subject"
    [ -n "$_sf_body" ] && _sf_msg="$_sf_subject

$_sf_body"
    GIT_AUTHOR_NAME="$_sf_an" GIT_AUTHOR_EMAIL="$_sf_ae" GIT_AUTHOR_DATE="$_sf_date" \
    GIT_COMMITTER_NAME="$_sf_cn" GIT_COMMITTER_EMAIL="$_sf_ce" GIT_COMMITTER_DATE="$_sf_date" \
        git -C "$_sf_repo" commit -q --allow-empty -m "$_sf_msg" >/dev/null 2>&1
}

make_scout_git_fixture() {
    _sf_dir="$1"
    _sf_handle="${2:-octoscout}"
    _sf_me="Octo Scout"
    _sf_mail="$_sf_handle@users.noreply.github.com"
    _sf_claude="Co-Authored-By: Claude Opus 4 <noreply@anthropic.com>
Claude-Session: https://claude.ai/code/session_fixture01"
    git init -q -b main "$_sf_dir"
    git -C "$_sf_dir" config uploadpack.allowFilter true
    git -C "$_sf_dir" config uploadpack.allowAnySHA1InWant true
    mkdir -p "$_sf_dir/.claude" "$_sf_dir/.cursor/rules" "$_sf_dir/.claude-plugin" "$_sf_dir/docs/plans" "$_sf_dir/tests" "$_sf_dir/.github/workflows"
    printf '# fixture\n' > "$_sf_dir/README.md"
    printf '# CLAUDE.md\nRun tests/t.sh before every commit.\n' > "$_sf_dir/CLAUDE.md"
    printf '{"permissions":{"allow":["Bash(tests/t.sh)"]}}\n' > "$_sf_dir/.claude/settings.json"
    printf 'rule\n' > "$_sf_dir/.cursor/rules/x.mdc"
    printf '{"mcpServers":{}}\n' > "$_sf_dir/.mcp.json"
    printf '{"name":"fixture-plugin","version":"0.0.1"}\n' > "$_sf_dir/.claude-plugin/plugin.json"
    printf '# Plan\n' > "$_sf_dir/docs/plans/p.md"
    printf '#!/bin/bash\nexit 0\n' > "$_sf_dir/tests/t.sh"
    printf 'name: ci\non: [push]\njobs: {}\n' > "$_sf_dir/.github/workflows/ci.yml"
    printf 'docs/\n' > "$_sf_dir/.worktreeinclude"
    git -C "$_sf_dir" add -A >/dev/null 2>&1
    # -- a year earlier: three plain candidate commits (G1's prior window)
    GIT_AUTHOR_NAME="$_sf_me" GIT_AUTHOR_EMAIL="$_sf_mail" GIT_AUTHOR_DATE="2025-08-29T10:00:00+0000" \
    GIT_COMMITTER_NAME="$_sf_me" GIT_COMMITTER_EMAIL="$_sf_mail" GIT_COMMITTER_DATE="2025-08-29T10:00:00+0000" \
        git -C "$_sf_dir" commit -q -m "initial tree" >/dev/null 2>&1
    _sf_commit "$_sf_dir" "2025-08-30T10:00:00+0000" "$_sf_me" "$_sf_mail" "chore: early work"
    _sf_commit "$_sf_dir" "2025-08-31T10:00:00+0000" "$_sf_me" "$_sf_mail" "chore: more early work"
    # -- a stranger and a bot
    _sf_commit "$_sf_dir" "2026-08-20T10:00:00+0000" "Stranger" "stranger@example.com" "docs: typo"
    _sf_commit "$_sf_dir" "2026-08-21T10:00:00+0000" "Stranger" "stranger@example.com" "docs: another typo"
    _sf_commit "$_sf_dir" "2026-08-22T10:00:00+0000" "Stranger" "stranger@example.com" "docs: third typo"
    _sf_commit "$_sf_dir" "2026-08-23T10:00:00+0000" "dependabot[bot]" "49699333+dependabot[bot]@users.noreply.github.com" "build(deps): bump x"
    # -- the burst day, local time -0700, 40 commits over hours 05..23
    _sf_n=0
    for _sf_h in 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 21 22 23 05; do
        for _sf_m in 03 31; do
            _sf_n=$((_sf_n + 1))
            _sf_commit "$_sf_dir" "2026-08-29T${_sf_h}:${_sf_m}:00-0700" "$_sf_me" "$_sf_mail" "feat: burst step $_sf_n" "$_sf_claude"
        done
    done
    # -- 5 agent-authored commits, committed by the candidate
    for _sf_i in 1 2 3 4 5; do
        _sf_commit "$_sf_dir" "2026-08-29T14:0${_sf_i}:00-0700" "Claude" "noreply@anthropic.com" "fix: agent pass $_sf_i" "Generated with [Claude Code](https://claude.com/claude-code)" "$_sf_me" "$_sf_mail"
    done
    # -- one commit per other tool
    _sf_commit "$_sf_dir" "2026-08-30T09:00:00-0700" "$_sf_me" "$_sf_mail" "aider: refactor the parser"
    _sf_commit "$_sf_dir" "2026-08-30T10:00:00-0700" "$_sf_me" "$_sf_mail" "feat: codex pass" "Co-authored-by: Codex <codex@openai.com>"
    _sf_commit "$_sf_dir" "2026-08-30T11:00:00-0700" "$_sf_me" "$_sf_mail" "feat: cursor pass" "Made-with: Cursor"
    _sf_commit "$_sf_dir" "2026-08-30T12:00:00-0700" "$_sf_me" "$_sf_mail" "feat: copilot pass" "Co-authored-by: Copilot <175728472+Copilot@users.noreply.github.com>"
    _sf_commit "$_sf_dir" "2026-08-30T13:00:00-0700" "$_sf_me" "$_sf_mail" "feat: jules pass" "Co-authored-by: google-labs-jules[bot] <161369871+google-labs-jules[bot]@users.noreply.github.com>"
    _sf_commit "$_sf_dir" "2026-08-30T14:00:00-0700" "$_sf_me" "$_sf_mail" "feat: gemini pass" "Co-authored-by: Gemini <gemini-code-assist@google.com>"
    _sf_commit "$_sf_dir" "2026-08-30T15:00:00-0700" "$_sf_me" "$_sf_mail" "feat: devin pass" "Co-authored-by: devin-ai-integration[bot] <158243242+devin-ai-integration[bot]@users.noreply.github.com>"
    _sf_commit "$_sf_dir" "2026-08-30T16:00:00-0700" "$_sf_me" "$_sf_mail" "feat: generic pass" "Generated-by: some-assistant 1.0"
    # -- a revert, a squash-style commit (committer only), a merge
    _sf_commit "$_sf_dir" "2026-08-31T09:00:00+0000" "$_sf_me" "$_sf_mail" "Revert \"feat: generic pass\"" "This reverts commit deadbeef."
    _sf_commit "$_sf_dir" "2026-08-31T10:00:00+0000" "Stranger" "stranger@example.com" "feat: contributed via web squash" "" "$_sf_me" "$_sf_mail"
    git -C "$_sf_dir" checkout -q -b feature/burst >/dev/null 2>&1
    _sf_commit "$_sf_dir" "2026-08-29T20:00:00-0700" "$_sf_me" "$_sf_mail" "feat: branch work" "$_sf_claude"
    git -C "$_sf_dir" checkout -q main >/dev/null 2>&1
    git -C "$_sf_dir" checkout -q -b feature/merged >/dev/null 2>&1
    _sf_commit "$_sf_dir" "2026-08-31T11:00:00+0000" "$_sf_me" "$_sf_mail" "feat: side branch"
    git -C "$_sf_dir" checkout -q main >/dev/null 2>&1
    GIT_AUTHOR_NAME="$_sf_me" GIT_AUTHOR_EMAIL="$_sf_mail" GIT_AUTHOR_DATE="2026-08-31T12:00:00+0000" \
    GIT_COMMITTER_NAME="$_sf_me" GIT_COMMITTER_EMAIL="$_sf_mail" GIT_COMMITTER_DATE="2026-08-31T12:00:00+0000" \
        git -C "$_sf_dir" merge -q --no-ff -m "Merge branch 'feature/merged'" feature/merged >/dev/null 2>&1
    git -C "$_sf_dir" branch -q -D feature/merged >/dev/null 2>&1
    unset _sf_dir _sf_handle _sf_me _sf_mail _sf_claude _sf_n _sf_h _sf_m _sf_i
}

make_fake_curl() {
    _fc_bin="$1"; _fc_fx="$2"
    mkdir -p "$_fc_bin" "$_fc_fx"
    : > "$_fc_fx/curl-calls.log"
    cat > "$_fc_bin/curl" <<'CURLEOF'
#!/bin/bash
# Fake curl -- see tests/lib/scout-fixtures.sh::make_fake_curl.
set -u
FX="${SCOUT_FAKE_CURL_DIR:?SCOUT_FAKE_CURL_DIR not set}"
out=""; hdr=""; wfmt=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -D) hdr="$2"; shift 2 ;;
        -w) wfmt="$2"; shift 2 ;;
        -m|-H|-X|-d|--data|-u|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
printf '%s\n' "$url" >> "$FX/curl-calls.log"
name=$(printf '%s' "${url#https://}" | sed 's/^http:\/\///; s/[^A-Za-z0-9._-]/_/g')
status=200; body=""; headers=""
if [ -f "$FX/urlmap.tsv" ]; then
    while IFS= read -r line; do
        case "$line" in ''|'#'*) continue ;; esac
        re="${line%%	*}"
        if printf '%s' "$url" | grep -Eq -- "$re"; then
            body="$FX/$(printf '%s' "$line" | awk -F'\t' '{print $2}')"
            status=$(printf '%s' "$line" | awk -F'\t' '{print $3}')
            h=$(printf '%s' "$line" | awk -F'\t' '{print $4}')
            [ -n "$h" ] && headers="$FX/$h"
            break
        fi
    done < "$FX/urlmap.tsv"
fi
if [ -z "$body" ]; then
    if [ -f "$FX/$name.json" ] || [ -f "$FX/$name.status" ]; then
        body="$FX/$name.json"
        [ -f "$FX/$name.status" ] && status=$(cat "$FX/$name.status")
        [ -f "$FX/$name.headers" ] && headers="$FX/$name.headers"
    else
        status=404
    fi
fi
[ -n "$out" ] && { [ -n "$body" ] && [ -f "$body" ] && cp "$body" "$out" || : > "$out"; }
if [ -n "$hdr" ]; then
    printf 'HTTP/1.1 %s OK\r\n' "$status" > "$hdr"
    [ -n "$headers" ] && [ -f "$headers" ] && cat "$headers" >> "$hdr"
    printf '\r\n' >> "$hdr"
fi
case "$wfmt" in *http_code*) printf '%s' "$status" ;; esac
[ "$status" = "000" ] && exit 7
exit 0
CURLEOF
    chmod +x "$_fc_bin/curl"
    unset _fc_bin _fc_fx
}

make_fake_gh_scout() {
    _fg_bin="$1"; _fg_fx="$2"
    mkdir -p "$_fg_bin" "$_fg_fx"
    : > "$_fg_fx/gh-calls.log"
    cat > "$_fg_bin/gh" <<'GHEOF'
#!/bin/bash
# Fake gh for talent-scout -- see tests/lib/scout-fixtures.sh::make_fake_gh_scout.
set -u
FX="${SCOUT_FAKE_GH_DIR:?SCOUT_FAKE_GH_DIR not set}"
printf '%s\n' "$*" >> "$FX/gh-calls.log"
sub="${1:-}"; [ $# -gt 0 ] && shift
case "$sub" in
    auth) [ -f "$FX/auth-fail" ] && exit 1; exit 0 ;;
    api) ;;
    *) echo "fake-gh: unhandled subcommand '$sub'" >&2; exit 1 ;;
esac
path=""; vars=""
while [ $# -gt 0 ]; do
    case "$1" in
        -f|-F) case "$2" in query=@*) ;; *) vars="$vars&$2" ;; esac; shift 2 ;;
        --jq|-X|-H) shift 2 ;;
        --paginate|-i|--include) shift ;;
        *) [ -z "$path" ] && path="$1"; shift ;;
    esac
done
if [ "$path" = "graphql" ]; then
    key="api.github.com/graphql?q=github-contributions.graphql${vars}"
else
    key="api.github.com/$path"
fi
name=$(printf '%s' "$key" | sed 's/[^A-Za-z0-9._-]/_/g')
if [ -f "$FX/$name.status" ]; then
    st=$(cat "$FX/$name.status")
    case "$st" in
        200) ;;
        *) echo "gh: HTTP $st: fixture (canned)" >&2; exit 1 ;;
    esac
fi
if [ -f "$FX/$name.json" ]; then cat "$FX/$name.json"; exit 0; fi
echo "gh: HTTP 404: Not Found (no fixture for $key)" >&2
exit 1
GHEOF
    chmod +x "$_fg_bin/gh"
    unset _fg_bin _fg_fx
}

# make_scout_candidate <cand-dir> <git-fixture-dir> [<PATH>] -- one fully
# collected and banded candidate for the renderer / orchestrator tests:
# intake (github:octoscout + a file:// clone of make_scout_git_fixture),
# the GitHub profile collector from the recorded fixtures, absorb, the git
# collector on the local repo only (never a network clone), then score.sh.
# Needs SCOUT_TODAY=2026-09-27 exported by the caller (the fixture windows).
make_scout_candidate() {
    local cand="$1" fx="$2" path="${3:-$PATH}" plugin
    plugin=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../plugins/talent-scout" && pwd)
    [ -d "$fx" ] || make_scout_git_fixture "$fx"
    PATH="$path" "$plugin/scripts/intake.sh" --cand-dir "$cand" classify github:octoscout "file://$fx" </dev/null >/dev/null 2>&1
    SCOUT_FIXTURE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../fixtures/talent-scout/github" && pwd)" PATH="$path" \
        "$plugin/scripts/collect-github-user.sh" --cand-dir "$cand" --all-pending </dev/null >/dev/null 2>&1
    PATH="$path" "$plugin/scripts/intake.sh" --cand-dir "$cand" absorb </dev/null >/dev/null 2>&1
    PATH="$path" "$plugin/scripts/collect-git-remote.sh" --cand-dir "$cand" --source-id s2 </dev/null >/dev/null 2>&1
    PATH="$path" "$plugin/scripts/score.sh" --cand-dir "$cand" --brief </dev/null >/dev/null 2>&1
}
