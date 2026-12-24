#!/bin/bash
# lib/gh-pr-rest.sh -- pull-request READS over REST. SOURCED, not executed. Requires lib/bounded.sh and
# lib/origin-slug.sh (sourced here). bash 3.2; no process substitution, no system jq.
# `gh pr list|view --json` ride GraphQL, which a Claude Code cloud session refuses (403), so every PR read
# in the maxine-agents scripts, the check-pre-pr hook and the command docs goes through these helpers: `gh api
# repos/<repo>/pulls[...]` (REST), each call bounded by lib/bounded.sh. They call REST directly, not through
# the gh shim's translation, so a bare session with no probe, shim or config works.
#   devloop_pr_rest_list   <repo> <open|closed|all> <head-branch|""> <base-branch|""> <limit> <filter> [strict|partial]
#   devloop_pr_rest_find   <repo> <open|closed|all> <text> <limit> <filter> [strict|partial]
#   devloop_pr_rest_view   <repo> <number> <filter>
#   devloop_pr_rest_branch <repo> <branch> <filter>
# The row shape is what `gh pr list --json` printed (number, title, body, url, headRefName, baseRefName,
# headRefOid, author, isDraft, mergedAt, state OPEN|CLOSED|MERGED, ...); the contract is above devloop_pr_rest_list.

_ghpr_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$_ghpr_dir/bounded.sh"
# shellcheck source=/dev/null
. "$_ghpr_dir/origin-slug.sh"

# _ghpr_maxpages -- the page cap: MAXINE_AGENTS_PR_MAXPAGES (digits, no leading zero), else 100
_ghpr_maxpages() {
    case "${MAXINE_AGENTS_PR_MAXPAGES:-}" in ''|*[!0-9]*|0*) echo 100 ;; *) echo "$MAXINE_AGENTS_PR_MAXPAGES" ;; esac
}
# devloop_pr_rest_all_limit -- the <limit> of a STRICT read-everything call: MAXINE_AGENTS_PR_MAXPAGES * 100 + 1 (default
# 10001); one row past the cap's count, so an unfinished read fails strict at the cap instead of ending quietly.
devloop_pr_rest_all_limit() {
    echo $(( $(_ghpr_maxpages) * 100 + 1 ))
}
# devloop_repo_normalize <repo> -- a repository spelled as a URL (`http(s)://HOST/OWNER/REPO[.git][/]`, which
# gh's -R accepts) as [HOST/]OWNER/REPO (no HOST for github.com / www.github.com); anything else unchanged.
# rc 1 for a URL with no path. The one place the -R spellings are normalised; _ghpr_repo_parse
# runs it first, so every reader here takes the URL form, and the hooks call it for what they name.
_ghpr_norm() {
    local r="$1" rest host path
    _ghpr_normed="$r"
    case "$r" in
        http://*|https://*)
            rest="${r#*://}"
            case "$rest" in */*) ;; *) return 1 ;; esac
            host="${rest%%/*}"; path="${rest#*/}"
            path="${path%/}"; path="${path%.git}"
            case "$path" in */*/*|''|/*) return 1 ;; esac   # exactly OWNER/REPO after the host
            case "$path" in */*) ;; *) return 1 ;; esac
            case "$host" in *@*) return 1 ;; esac
            case "$host" in github.com|www.github.com) _ghpr_normed="$path" ;; *) _ghpr_normed="$host/$path" ;; esac
            ;;
    esac
    return 0
}
devloop_repo_normalize() {
    _ghpr_norm "$1" || { printf '%s\n' "$1"; return 1; }
    printf '%s\n' "$_ghpr_normed"
}

# devloop_pr_rest_gh_slug [dir] -- the repository gh ITSELF resolves for the checkout at <dir> (default .),
# the one a bare `gh pr merge <n>` acts on: GH_REPO / GH_HOST, a `gh-resolved=base` remote
# (`gh repo set-default`), else, on a fork, the PARENT -- `gh api repos/{owner}/{repo}`, boxed at
# MAXINE_AGENTS_PR_TIMEOUT, reduced to [HOST/]OWNER/REPO from the object's html_url (the host is kept). rc 1 and
# nothing when it cannot be read. The guard and post-merge-publish read the PR the merge acts on through this,
# never through origin's slug, which can name another repository.
devloop_pr_rest_gh_slug() {
    local u
    u=$(cd "${1:-.}" 2>/dev/null && devloop_bounded "$(_ghpr_timeout)" gh api 'repos/{owner}/{repo}' --jq '.html_url // empty' 2>/dev/null </dev/null) || return 1
    _ghpr_norm "$u" || return 1
    _ghpr_repo_parse "$_ghpr_normed" || return 1
    printf '%s\n' "$_ghpr_normed"
}
# devloop_pr_rest_slug [dir] -- the CODE repository's [HOST/]OWNER/REPO: origin's slug (lib/origin-slug.sh),
# else what gh resolves (devloop_pr_rest_gh_slug).
devloop_pr_rest_slug() {
    local s
    if s=$(devloop_origin_slug "${1:-.}" 2>/dev/null) && [ -n "$s" ]; then
        printf '%s\n' "$s"
        return 0
    fi
    devloop_pr_rest_gh_slug "${1:-.}"
}

_ghpr_timeout() {
    case "${MAXINE_AGENTS_PR_TIMEOUT:-}" in
        ''|*[!0-9]*|0*|??????*) echo 30 ;;   # never a perl switch, inf, 0 or huge
        *) echo "$MAXINE_AGENTS_PR_TIMEOUT" ;;
    esac
}
# _ghpr_gh_for <box-secs> <whole-secs> <gh-args...> -- one bounded read, stdin closed; rc 124 at the
# bound, with a message naming the whole-read bound
_ghpr_gh_for() {
    local pt="$1" t="$2" rc=0
    shift 2
    devloop_bounded "$pt" gh "$@" </dev/null || rc=$?
    [ "$rc" -eq 124 ] && echo "gh timed out after ${t}s (MAXINE_AGENTS_PR_TIMEOUT)" >&2
    return "$rc"
}
# _ghpr_urlenc <text> -- percent-encode every byte outside [A-Za-z0-9._~-]
_ghpr_urlenc() {
    local LC_ALL=C s="$1" out="" c i=0 n h
    while [ "$i" -lt "${#s}" ]; do
        c="${s:$i:1}"
        case "$c" in
            [A-Za-z0-9._~-]) out="${out}${c}" ;;
            # bash 3.2 reads "'c" as a signed char: a UTF-8 byte (>= 0x80) prints as %FFFFFFFFFFFFFFC3
            # unless it is masked back to one byte
            *) printf -v n '%d' "'$c"; printf -v h '%%%02X' "$((n & 255))"; out="${out}${h}" ;;
        esac
        i=$((i + 1))
    done
    printf '%s' "$out"
}
# _ghpr_repo_parse <repo> -- split [HOST/]OWNER/REPO into _ghpr_host (empty for the default host),
# _ghpr_owner and _ghpr_slug (OWNER/REPO); rc 1 for anything else. Globals: call it in the current
# shell, not in $( ).
_ghpr_repo_parse() {
    local r rest name host hn port
    _ghpr_host=""; _ghpr_owner=""; _ghpr_slug=""
    _ghpr_norm "$1" || return 1
    r="$_ghpr_normed"
    case "$r" in ''|*[!A-Za-z0-9._:/-]*|/*|*/|*//*|*/*/*/*) return 1 ;; esac
    case "$r" in
        */*/*) host="${r%%/*}"; rest="${r#*/}" ;;
        */*) host=""; rest="$r" ;;
        *) return 1 ;;
    esac
    _ghpr_owner="${rest%%/*}"; name="${rest#*/}"
    case "$_ghpr_owner" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
    case "$name" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
    if [ -n "$host" ]; then
        hn="${host%%:*}"; port=""
        case "$host" in
            *:*) port="${host#*:}"; case "$port" in ''|*[!0-9]*) return 1 ;; esac ;;
        esac
        case "$hn" in ''|*[!A-Za-z0-9.-]*|[.-]*|*[.-]|*..*) return 1 ;; esac
    fi
    _ghpr_host="$host"
    _ghpr_slug="${_ghpr_owner}/${name}"
    return 0
}
# _ghpr_branch_ok <name> -- a plain ref name (the shape the callers already enforce before they act)
_ghpr_branch_ok() {
    case "$1" in ''|-*|*..*|*[!A-Za-z0-9_./-]*|*/|/*|*.lock) return 1 ;; esac
    return 0
}
_ghpr_refuse() { echo "gh-pr-rest: refusing $1" >&2; return 1; }
_ghpr_clean() { printf '%s' "$1" | cut -c1-60 | tr -c 'A-Za-z0-9._:/-' '?'; }

_GHPR_PROJ='{number: .number, title: .title, body: (.body // ""), url: .html_url, headRefName: .head.ref, baseRefName: .base.ref, headRefOid: .head.sha, baseRefOid: .base.sha, author: {login: (.user.login // "")}, isCrossRepository: ((.head.repo.full_name // "") != (.base.repo.full_name // "")), isDraft: (.draft // false), additions: .additions, deletions: .deletions, changedFiles: .changed_files, mergedAt: .merged_at, closedAt: .closed_at, createdAt: .created_at, updatedAt: .updated_at, state: (if .state == "open" then "OPEN" elif .merged_at != null then "MERGED" else "CLOSED" end)}'

# _ghpr_paged <host> <endpoint-with-query> <limit> <select-pred> <filter> <mode> -- the page loop.
# <select-pred> is a jq predicate over the projected row ("true" keeps every row).
_ghpr_paged() {
    local host="$1" q="$2" limit="$3" pred="$4" filt="$5" mode="$6"
    local rs gs page_n=1 remaining total=0 first last second nrows seps rawn taken kept acc="" page prog
    local t start now left rc maxp capped=0 since="" sort_updated=0
    case "$limit" in ''|*[!0-9]*|0) limit=30 ;; esac
    maxp=$(_ghpr_maxpages)
    rs=$(printf '\036'); gs=$(printf '\035')
    if [ "${MAXINE_AGENTS_PR_SORT:-}" = updated ]; then
        sort_updated=1
        q="${q}&sort=updated&direction=desc"
        case "${MAXINE_AGENTS_PR_UPDATED_SINCE:-}" in
            [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*) since="$MAXINE_AGENTS_PR_UPDATED_SINCE" ;;
        esac
    fi
    # one line, so a gh call logs as one line (a filter must not end in a "# comment")
    prog=". as \$all | [.[] | ${_GHPR_PROJ} | select(${pred})] as \$rows | (\$all | length), ((\$all | last | .updated_at) // \"\"), (\$rows[] | \"\\u001e\", ((${filt}) | if type == \"string\" then gsub(\"[\\u001d\\u001e]\"; \"\") else tojson end)), \"\\u001d\" + (\$rows | length | tostring)"
    t=$(_ghpr_timeout)
    start=$(date +%s)
    while :; do
        now=$(date +%s)
        left=$((t - (now - start)))
        if [ "$left" -lt 1 ]; then
            echo "gh timed out after ${t}s (MAXINE_AGENTS_PR_TIMEOUT)" >&2
            return 124
        fi
        remaining=$((limit - total))
        rc=0
        page=$(_ghpr_gh_for "$left" "$t" api ${host:+--hostname "$host"} "${q}&page=${page_n}" --jq "$prog") || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        first="${page%%$'\n'*}"
        last="${page##*$'\n'}"
        case "$first" in
            ''|*[!0-9]*)
                echo "gh-pr-rest: unexpected REST page header '$(printf '%s' "$first" | cut -c1-60 | tr -c '[:print:]' '?')' from gh api" >&2
                return 1 ;;
        esac
        rawn="$first"
        second=$(printf '%s\n' "$page" | sed -n 2p)
        nrows="${last#"$gs"}"
        case "$last" in "$gs"[0-9]*) ;; *) nrows="" ;; esac
        case "$nrows" in ''|*[!0-9]*) nrows="" ;; esac
        seps=$(printf '%s\n' "$page" | grep -c "^${rs}\$" || true)
        if [ -z "$nrows" ] || [ "$seps" != "$nrows" ] || [ "$nrows" -gt "$rawn" ]; then
            echo "gh-pr-rest: incomplete REST page ${page_n} from gh api (end marker missing or row count mismatch) -- refusing a partial list" >&2
            return 1
        fi
        # keep this page's rows, at most <remaining>; the trailing x keeps the last row's newlines
        kept=$(printf '%s\n' "$page" | awk -v rs="$rs" -v gs="$gs" -v rem="$remaining" \
            'NR <= 2 || substr($0, 1, 1) == gs { next } $0 == rs { n++; next } n <= rem { print }'; printf x)
        acc="${acc}${kept%x}"
        taken="$nrows"
        [ "$taken" -gt "$remaining" ] && taken="$remaining"
        total=$((total + taken))
        [ "$total" -ge "$limit" ] && break
        [ "$rawn" -lt 100 ] && break
        # newest-updated first: a page that ends on a PR older than <since> has nothing newer behind it
        if [ "$sort_updated" -eq 1 ] && [ -n "$since" ] && [ -n "$second" ] && [ "$second" \< "$since" ]; then
            break
        fi
        if [ "$page_n" -ge "$maxp" ]; then
            if [ "$mode" = partial ]; then
                echo "gh-pr-rest: warning -- stopped after ${page_n} page(s) ($((page_n * 100)) items read) with the list unfinished; using the ${total} row(s) read" >&2
                capped=1
                break
            fi
            echo "gh-pr-rest: stopped after ${page_n} page(s) ($((page_n * 100)) items) with the list unfinished -- refusing a truncated list; narrow the query (a state, a head branch)" >&2
            return 1
        fi
        page_n=$((page_n + 1))
    done
    printf '%s' "$acc"
    [ "$capped" -eq 1 ] && return 3
    return 0
}

# devloop_pr_rest_list: <filter> is a per-element jq expression run by gh's --jq, page by page (U+001D and U+001E are
# deleted from its string output: they frame the pages). Args are validated ([HOST/]OWNER/REPO, state, branch names)
# or it returns 1 with no call. One `gh api` per page, never --paginate; a short or partial page FAILS the read (rc 1).
# <limit> counts selected rows; a `strict` read at the MAXINE_AGENTS_PR_MAXPAGES cap (default 100) fails with rc 1, a `partial`
# one prints what it read and returns 3. One MAXINE_AGENTS_PR_TIMEOUT deadline (default 30 s; 124 when spent).
# find is a title/body/head-ref substring search over the listed PRs (search/issues is refused in a cloud session and
# its index lags); branch is the newest OPEN PR of THIS repository's <branch> (a fork's PR is not found), else any state.
devloop_pr_rest_list() {
    local repo="$1" state="$2" head="$3" base="$4" limit="$5" filt="$6" mode="${7:-strict}" q pred="true"
    _ghpr_repo_parse "$repo" || { _ghpr_refuse "repo '$(_ghpr_clean "$repo")' -- want [HOST/]OWNER/REPO"; return 1; }
    case "$state" in open|closed|all) ;; *) _ghpr_refuse "state '$(_ghpr_clean "$state")' -- want open|closed|all"; return 1 ;; esac
    q="repos/${_ghpr_slug}/pulls?state=${state}&per_page=100"
    if [ -n "$head" ]; then
        _ghpr_branch_ok "$head" || { _ghpr_refuse "head branch '$(_ghpr_clean "$head")' -- not a plain ref name"; return 1; }
        q="${q}&head=$(_ghpr_urlenc "${_ghpr_owner}:${head}")"
        pred=".headRefName == \"${head}\""
    fi
    if [ -n "$base" ]; then
        _ghpr_branch_ok "$base" || { _ghpr_refuse "base branch '$(_ghpr_clean "$base")' -- not a plain ref name"; return 1; }
        q="${q}&base=$(_ghpr_urlenc "$base")"
        pred="${pred} and .baseRefName == \"${base}\""
    fi
    _ghpr_paged "$_ghpr_host" "$q" "$limit" "$pred" "$filt" "$mode"
}

# _ghpr_jqstr <text> -- text as a jq string literal (backslash, quote and control bytes escaped)
_ghpr_jqstr() {
    local LC_ALL=C s="$1" out="" c i=0
    while [ "$i" -lt "${#s}" ]; do
        c="${s:$i:1}"
        case "$c" in
            '\') out="${out}\\\\" ;;
            '"') out="${out}\\\"" ;;
            [[:cntrl:]]) out="${out}$(printf '\\u%04x' "'$c")" ;;
            *) out="${out}${c}" ;;
        esac
        i=$((i + 1))
    done
    printf '"%s"' "$out"
}
devloop_pr_rest_find() {
    local repo="$1" state="$2" text="$3" limit="$4" filt="$5" mode="${6:-strict}" lit
    _ghpr_repo_parse "$repo" || { _ghpr_refuse "repo '$(_ghpr_clean "$repo")' -- want [HOST/]OWNER/REPO"; return 1; }
    case "$state" in open|closed|all) ;; *) _ghpr_refuse "state '$(_ghpr_clean "$state")' -- want open|closed|all"; return 1 ;; esac
    [ -n "$text" ] || { _ghpr_refuse "an empty search text"; return 1; }
    lit=$(_ghpr_jqstr "$text")
    _ghpr_paged "$_ghpr_host" "repos/${_ghpr_slug}/pulls?state=${state}&per_page=100" "$limit" \
        "((.title + \"\\n\" + .body + \"\\n\" + .headRefName) | ascii_downcase | contains(${lit} | ascii_downcase))" "$filt" "$mode"
}

devloop_pr_rest_view() {
    local repo="$1" num="$2" t
    _ghpr_repo_parse "$repo" || { _ghpr_refuse "repo '$(_ghpr_clean "$repo")' -- want [HOST/]OWNER/REPO"; return 1; }
    case "$num" in ''|*[!0-9]*) _ghpr_refuse "PR number '$(printf '%s' "$num" | cut -c1-20 | tr -c '0-9' '?')'"; return 1 ;; esac
    t=$(_ghpr_timeout)
    _ghpr_gh_for "$t" "$t" api ${_ghpr_host:+--hostname "$_ghpr_host"} "repos/${_ghpr_slug}/pulls/${num}" --jq "${_GHPR_PROJ} | (${3})"
}

# the newest OPEN PR of <branch>, else the newest of any state; prints the filter's output for it
devloop_pr_rest_branch() {
    local repo="$1" br="$2" filt="$3" out
    out=$(devloop_pr_rest_list "$repo" open "$br" "" 1 "$filt") || return $?
    if [ -z "$out" ]; then
        out=$(devloop_pr_rest_list "$repo" all "$br" "" 1 "$filt") || return $?
    fi
    [ -n "$out" ] || return 1
    printf '%s\n' "$out"
}

# --- repository-level reads --------------------------------------------------------------
# `gh repo view --json` and `gh label list` ride GraphQL too. These two are their REST twins, boxed and
# validated like the PR reads above (one MAXINE_AGENTS_PR_TIMEOUT deadline, [HOST/]OWNER/REPO only):
#   devloop_repo_rest_get    <repo> <filter>   the repository object (`gh api repos/<o>/<r>`) put through
#       gh's --jq <filter>: `.full_name`, `.has_issues`, `.default_branch` ... (REST names, not --json's
#       nameWithOwner / hasIssuesEnabled); what gh printed, gh's status on a failure
#   devloop_repo_rest_labels <repo>            every label name of the repository, one per line, paged
#       (`repos/<o>/<r>/labels?per_page=100&page=N`, one explicit call per page, never --paginate). A page
#       whose line count differs from its item count is a truncated read and FAILS the whole read (rc 1,
#       nothing printed), as does a failing page or the page cap (MAXINE_AGENTS_PR_MAXPAGES): a caller never
#       decides on a partial vocabulary.
devloop_repo_rest_get() {
    local repo="$1" filt="$2" t
    _ghpr_repo_parse "$repo" || { _ghpr_refuse "repo '$(_ghpr_clean "$repo")' -- want [HOST/]OWNER/REPO"; return 1; }
    [ -n "$filt" ] || { _ghpr_refuse "an empty filter"; return 1; }
    t=$(_ghpr_timeout)
    _ghpr_gh_for "$t" "$t" api ${_ghpr_host:+--hostname "$_ghpr_host"} "repos/${_ghpr_slug}" --jq "$filt"
}
devloop_repo_rest_labels() {
    local repo="$1" t start now left rc page_n=1 maxp page first nlines acc=""
    _ghpr_repo_parse "$repo" || { _ghpr_refuse "repo '$(_ghpr_clean "$repo")' -- want [HOST/]OWNER/REPO"; return 1; }
    maxp=$(_ghpr_maxpages)
    t=$(_ghpr_timeout)
    start=$(date +%s)
    while :; do
        now=$(date +%s)
        left=$((t - (now - start)))
        if [ "$left" -lt 1 ]; then
            echo "gh timed out after ${t}s (MAXINE_AGENTS_PR_TIMEOUT)" >&2
            return 124
        fi
        rc=0
        page=$(_ghpr_gh_for "$left" "$t" api ${_ghpr_host:+--hostname "$_ghpr_host"} "repos/${_ghpr_slug}/labels?per_page=100&page=${page_n}" --jq '(length | tostring), .[].name') || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        first="${page%%$'\n'*}"
        case "$first" in
            ''|*[!0-9]*)
                echo "gh-pr-rest: unexpected REST labels page header '$(printf '%s' "$first" | cut -c1-60 | tr -c '[:print:]' '?')' from gh api" >&2
                return 1 ;;
        esac
        if [ "$first" -eq 0 ]; then
            nlines=0
        else
            nlines=$(printf '%s\n' "$page" | sed 1d | grep -c '' || true)
        fi
        if [ "$nlines" != "$first" ]; then
            echo "gh-pr-rest: incomplete REST labels page ${page_n} from gh api (${nlines} names for ${first} items) -- refusing a partial list" >&2
            return 1
        fi
        [ "$first" -eq 0 ] || acc="${acc}$(printf '%s\n' "$page" | sed 1d)
"
        [ "$first" -lt 100 ] && break
        if [ "$page_n" -ge "$maxp" ]; then
            echo "gh-pr-rest: stopped after ${page_n} label page(s) with the list unfinished -- refusing a truncated list" >&2
            return 1
        fi
        page_n=$((page_n + 1))
    done
    printf '%s' "$acc"
}

# --- a commit's check results over REST ----------------------------------------------------
# _GHPR_NEWEST -- awk: which check runs of a commit a newer run of the same check replaced. Input is tab-separated,
# one line per workflow run (suite, run, run number, workflow, event, head repository, head branch) and one per
# result (id, suite, app, run, start, begun, name as JSON, "<bucket> <name>"); a field that is missing or malformed
# arrives empty, and none can hold a tab. A run that may still count must never be called replaced, so whatever is
# unknown, equal or contradictory replaces nothing and is not replaced.
#   Same check: app, workflow, event, head repository, head branch and raw name are equal. Only pull request events
#   qualify: two manual starts can differ in their inputs, and a pushed tag looks like a pushed branch of its name.
#   That the head belongs to one pull request only is for the caller to ask (mode=heads names the heads).
#   The workflow run is the one the job itself names. A workflow run that lists a name twice has two jobs of it.
#   A workflow run that has no check run yet has no influence: only results are judged.
#   Newer: a higher run number AND a higher id AND a later start. Starting an old workflow run again gives its jobs new
#   ids and starts, but it repeats the old event. A job that has not begun will start later than any that has.
#   A skipped or neutral run replaces nothing: it did not judge what the older run found.
# mode=ask     exit 0 when some run could be replaced, whatever the workflow runs say; else 1
# mode=heads   the "<head repository><tab><head branch>" of every replaced run, each once
# mode=rows    the last field of every result that counts, then a line "<tab><rows printed> <results read>"
# shellcheck disable=SC2016 # an awk program: its $ fields are not the shell's
_GHPR_NEWEST='
NF == 7 { run[$2] = (($2 in run) && run[$2] != $0) ? "" : $0; next }
{ n++; id[n] = $1 + 0; suite[n] = $2; app[n] = $3; from[n] = $4; start[n] = ($6 == "0") ? "~" : $5; name[n] = $7; row[n] = $NF
  known[n] = (NF == 8 && $1 != "" && $2 != "" && $3 != "" && $4 != "" && $6 != "" && start[n] != "" && $7 != "" && $8 !~ /^skipping /)
  jobs[$2 FS $7]++ }
END {
    for (i = 1; i <= n; i++) {
        if (!known[i] || jobs[suite[i] FS name[i]] > 1) continue
        if (mode == "ask") {
            k = key[i] = app[i] FS name[i]
            if (id[i] > topid[k]) topid[k] = id[i]
            if (start[i] > topstart[k]) topstart[k] = start[i]
            continue
        }
        split(run[from[i]], r, FS)
        if (r[1] != suite[i] || r[3] == "" || r[4] == "" || r[6] == "" || r[7] == "") continue
        if (r[5] != "pull_request" && r[5] != "pull_request_target") continue
        number[i] = r[3] + 0; head[i] = r[6] FS r[7]
        k = key[i] = app[i] FS r[4] FS r[5] FS head[i] FS name[i]
        if (!(k in top) || number[i] > number[top[k]]) top[k] = i
    }
    for (i = 1; i <= n; i++) {
        if ((i in key) && row[i] !~ /^pass /) {
            k = key[i]; t = top[k]
            if (mode == "ask") { if (topid[k] > id[i] && topstart[k] > start[i]) exit 0; continue }
            if (number[t] > number[i] && id[t] > id[i] && start[t] > start[i]) {
                if (mode == "heads" && !(head[i] in named)) print head[i]
                named[head[i]] = 1
                continue
            }
        }
        if (mode == "rows") { print row[i]; kept++ }
    }
    if (mode == "ask") exit 1
    if (mode == "rows") print FS (kept + 0) " " (n + 0)
}'
# _ghpr_pages <what> <endpoint-with-query-start> <array> <row-filter> -- append one line per item of a paged list to $acc,
# under the caller's page cap ($maxp) and deadline ($start, $t). rc != 0 (124 at the deadline) for a call that failed, a
# page whose line count differs from its item count, or the page cap; the pages before it are in $acc.
_ghpr_pages() {
    local ep="$1" url="$2" arr="$3" rowf="$4" now left page_n=1 page first nlines
    while :; do
        now=$(date +%s)
        left=$((t - (now - start)))
        if [ "$left" -lt 1 ]; then
            echo "gh timed out after ${t}s (MAXINE_AGENTS_PR_TIMEOUT)" >&2
            return 124
        fi
        page=$(_ghpr_gh_for "$left" "$t" api ${_ghpr_host:+--hostname "$_ghpr_host"} "repos/${_ghpr_slug}/${url}per_page=100&page=${page_n}" --jq "(${arr} | length | tostring), (${arr}[] | ${rowf})") || return $?
        first="${page%%$'\n'*}"
        case "$first" in
            ''|*[!0-9]*)
                echo "gh-pr-rest: unexpected REST ${ep} page header '$(printf '%s' "$first" | cut -c1-60 | tr -c '[:print:]' '?')' from gh api" >&2
                return 1 ;;
        esac
        if [ "$first" -eq 0 ]; then
            nlines=0
        else
            nlines=$(printf '%s\n' "$page" | sed 1d | grep -c '' || true)
        fi
        if [ "$nlines" != "$first" ]; then
            echo "gh-pr-rest: incomplete REST ${ep} page ${page_n} from gh api (${nlines} rows for ${first} items) -- unavailable" >&2
            return 1
        fi
        [ "$first" -eq 0 ] || acc="${acc}$(printf '%s\n' "$page" | sed 1d)
"
        [ "$first" -lt 100 ] && return 0
        if [ "$page_n" -ge "$maxp" ]; then
            echo "gh-pr-rest: stopped after ${page_n} ${ep} page(s) with the list unfinished -- unavailable" >&2
            return 1
        fi
        page_n=$((page_n + 1))
    done
}
# _ghpr_newest <mode> -- _GHPR_NEWEST over the caller's $runs and $checks
_ghpr_newest() { printf '%s' "${runs}${checks}" | LC_ALL=C awk -F '\t' -v mode="$1" "$_GHPR_NEWEST"; }
# _ghpr_checks_newest -- the rows of the caller's $checks (commit $sha) without the replaced runs. rc 1 and nothing when no
# run is replaced or any of it is uncertain: every run counts then. Each read is made only while it can still
# change the answer. GitHub ignores a head filter it cannot read and lists every pull request, so the one listed
# must carry the very head that was asked for.
_ghpr_checks_newest() {
    local runs="" acc="" heads out repo branch tab=$'\t' nl=$'\n'
    _ghpr_newest ask || return 1
    _ghpr_pages workflow-runs "actions/runs?head_sha=${sha}&" .workflow_runs '[(.check_suite_id, .id, .run_number, .workflow_id | '"$num"'), (.event | if type == "string" and test("\\A[a-z_]+\\z") then . else "" end), ((.head_repository.full_name? // null) | if type == "string" and test("\\A[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\\z") then . else "" end), (.head_branch | if type == "string" and test("\\A[^\\x00-\\x20\\x7f]+\\z") then . else "" end)] | join("\t")' || {
        echo "gh-pr-rest: the workflow runs of ${sha} could not be read, so every run of a repeated check counts" >&2
        return 1
    }
    runs="$acc"
    heads=$(_ghpr_newest heads) && [ -n "$heads" ] || return 1
    while IFS="$tab" read -r repo branch; do
        acc=""
        _ghpr_pages pulls "pulls?state=all&head=$(_ghpr_urlenc "${repo%%/*}:${branch}")&" . '(.head.repo.full_name? // "") + "\t" + (.head.ref? // "")' || {
            echo "gh-pr-rest: the pull requests of ${sha} could not be read, so every run of a repeated check counts" >&2
            return 1
        }
        [ "$acc" = "${repo}${tab}${branch}${nl}" ] || return 1
    done <<< "$heads" || return 1
    out=$(_ghpr_newest rows) || return 1
    [ "${out##*"$nl"}" = "${tab}$(printf '%s\n' "${out%"$nl"*}" | grep -c '') $(printf '%s' "$checks" | grep -c '')" ] || return 1
    printf '%s\n' "${out%"$nl"*}"
}
# devloop_pr_rest_checks <repo> <sha> -- the REST twin of `gh pr checks --json bucket,name`: one
# "<bucket> <name>" row per check run (`repos/<o>/<r>/commits/<sha>/check-runs`) and per commit status
# (`.../status`), buckets as the plugin's bin/gh translation gives them: a run that is not completed is
# pending; success is pass; neutral / skipped is skipping; cancelled is cancel; anything else is fail; a status
# is pass (success), pending, or fail (failure, error). One explicit page=N call per page (never --paginate),
# the whole read boxed at one MAXINE_AGENTS_PR_TIMEOUT deadline. Zero rows with rc 0 is "no checks reported". A
# failing call, a page whose line count differs from its item count, or the page cap (MAXINE_AGENTS_PR_MAXPAGES) is
# rc != 0 (124 at the deadline) -- "unavailable", never "none": the rows read so far ARE still printed, so a
# bad row seen before the cut can still be acted on.
# A red or pending run that a newer run of the same check replaced is not printed (_GHPR_NEWEST). Only when that
# could apply are the commit's workflow runs (`repos/<o>/<r>/actions/runs?head_sha=<sha>`) and then the pull requests
# of its heads (`.../pulls?state=all&head=<owner>:<branch>`) read too, inside the same deadline; if one of these
# cannot be read whole, every run is printed and the rc is still 0. A cut in the checks themselves leaves nothing out.
devloop_pr_rest_checks() {
    local repo="$1" sha="$2" t start rc=0 num maxp job acc="" checks kept
    _ghpr_repo_parse "$repo" || { _ghpr_refuse "repo '$(_ghpr_clean "$repo")' -- want [HOST/]OWNER/REPO"; return 1; }
    case "$sha" in
        *[!0-9a-fA-F]*|'') _ghpr_refuse "a commit that is not hex"; return 1 ;;
    esac
    case "${#sha}" in 40|64) ;; *) _ghpr_refuse "a commit that is not a full sha"; return 1 ;; esac
    maxp=$(_ghpr_maxpages)
    t=$(_ghpr_timeout)
    start=$(date +%s)
    # a whole number that jq and awk both hold exactly, else empty
    num='if type == "number" and . > 0 and . < 9007199254740992 and . == floor then tostring else "" end'
    # the workflow run a job names in its address, else empty: a check that a script made through the API is filed in
    # some suite of the commit, not in that of its workflow. A job's check has the id of the job.
    job="${_ghpr_host:-github.com}"
    job='(.id | tostring) as $id | (.details_url | if type == "string" then (capture("\\Ahttps://'"${job//./[.]}"'/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/actions/runs/(?<run>[1-9][0-9]{0,15})/job/(?<job>[1-9][0-9]{0,15})\\z")? // null) else null end) | if . != null and .job == $id then .run else "" end'
    _ghpr_pages check-runs "commits/${sha}/check-runs?" .check_runs '([.id, (.check_suite.id? // null), (.app.id? // null) | '"$num"'] + [('"$job"'), (.started_at | if type == "string" and test("\\A2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z") then . else "" end), (.status | if . == "completed" or . == "in_progress" then "1" elif . == "queued" or . == "waiting" or . == "requested" or . == "pending" then "0" else "" end), (.name | if type == "string" and . != "" then tojson else "" end)] | join("\t")) + "\t" + (if .status != "completed" then "pending" elif .conclusion == "success" then "pass" elif (.conclusion == "neutral" or .conclusion == "skipped") then "skipping" elif .conclusion == "cancelled" then "cancel" else "fail" end) + " " + ((.name // "") | gsub("[\\x00-\\x1f\\x7f]"; " "))' &&
        _ghpr_pages status "commits/${sha}/status?" .statuses '"\t\t\t\t\t\t\t" + (if .state == "success" then "pass" elif .state == "pending" then "pending" else "fail" end) + " " + ((.context // "") | gsub("[\\x00-\\x1f\\x7f]"; " "))' || rc=$?
    checks="$acc"
    if [ "$rc" -eq 0 ] && kept=$(_ghpr_checks_newest); then
        printf '%s\n' "$kept"
    else
        printf '%s' "$checks" | LC_ALL=C sed $'s/.*\t//'
    fi
    return "$rc"
}
