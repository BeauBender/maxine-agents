# shellcheck shell=bash
# tests/lib/fake-gh-rest.sh -- a `gh` that behaves like a Claude Code cloud session (LOOP209): REST
# works, GraphQL is refused.
#
# SOURCED, not executed (no `set -e`/`set -u` here). bash-3.2 safe, no process substitution. The
# stub is a TEST DOUBLE, so it may use a system jq to apply the caller's --jq; the plugin scripts
# under test never do.
#
#   make_fake_gh_rest <bin_dir>
#       Writes <bin_dir>/gh. It answers ONLY `gh api repos/<o>/<r>/issues[?state=&labels=&per_page=
#       &page=]` and `gh api repos/<o>/<r>/issues/<n>`, from the REST-shaped JSON array in
#       $FAKE_GH_JSON (number, title, body, state "open"|"closed", labels [{name}], optional
#       pull_request, updated_at), applying the --jq to each page as gh does. `--paginate` is
#       refused (the proxy refuses the numeric-ID Link URL it follows). Any other `gh api` path
#       exits 1 with a 404; any `gh issue ...` / `gh pr ...` / other subcommand exits 9 with
#       "GraphQL refused". Knobs: FAKE_GH_FAILPAGE=N (page N of a list exits 1 with a 502), FAKE_GH_TRUNCATE=1
#       (a clean-exit read that lost its last line), FAKE_GH_BADHEADER=1 (a non-JSON body),
#       FAKE_GH_SLEEP=N (each list page takes N seconds).
#       LOOP210: it also answers `repos/<o>/<r>/pulls[?state=&head=<owner>:<branch>&base=&sort=&per_page=&page=]`
#       and `.../pulls/<n>` from the REST-shaped array in $FAKE_GH_PULLS (number, title, body, state,
#       merged_at, user.login, head {ref, sha, user.login, repo.full_name}, base {ref, repo.full_name},
#       updated_at; mk_rest_pr below writes one), `gh api user` ($FAKE_GH_USER), and refuses `search/...`
#       with the cloud proxy's 403. The same FAILPAGE/TRUNCATE/BADHEADER/SLEEP knobs apply, plus
#       FAKE_GH_FAILCALL=N (the Nth pulls-list call in $FAKE_GH_LOG fails). Every call's argv is appended, one line per call, to $FAKE_GH_LOG.
#       LOOP213: single-PR failure knobs FAKE_GH_FAILVIEW=1 (`pulls/<n>` exits 1 with a 502) and FAKE_GH_VIEWEMPTY=1 (exits 0, prints
#       nothing); `repos/{owner}/{repo}` (gh's cwd resolution: $FAKE_GH_SLUG, else o/r; FAKE_GH_NOSLUG=1 fails it), `repos/<o>/<r>`
#       (the repository object: the JSON file $FAKE_GH_REPOJSON, else full_name/name/default_branch/has_issues; FAKE_GH_REPO_FAIL=1
#       fails it), the placeholder object also carries html_url ($FAKE_GH_HTMLURL, else https://github.com/<slug>), `repos/<o>/<r>/commits/<sha>/check-runs|status`
#       ($FAKE_GH_CHECKRUNS / $FAKE_GH_STATUSES arrays, FAKE_GH_CHECKS_FAIL=1 fails them) and `repos/<o>/<r>/labels` (paged from the REST array file $FAKE_GH_LABELS; FAILPAGE applies).
make_fake_gh_rest() {
    mkdir -p "$1"
    cat > "$1/gh" <<'GHEOF'
#!/bin/bash
[ -n "${FAKE_GH_LOG:-}" ] && printf '%s\n' "$*" >> "$FAKE_GH_LOG"
if [ "${1:-}" != "api" ]; then
    echo "GraphQL refused: gh $* -- HTTP 403: GitHub GraphQL is not available from Claude Code sessions; use the REST API" >&2
    exit 9
fi
shift
ep=""; q="."
while [ $# -gt 0 ]; do
    case "$1" in
        --jq|-q) q="$2"; shift 2 ;;
        --paginate) echo "gh: HTTP 403: Numeric-ID repository paths are not supported through this proxy" >&2; exit 1 ;;
        -X|-f|-F|--hostname) shift 2 ;;
        -*) shift ;;
        *) [ -n "$ep" ] || ep="$1"; shift ;;
    esac
done
path="${ep%%\?*}"
query=""
case "$ep" in *\?*) query="${ep#*\?}" ;; esac
case "$path" in
    repos/*/*/issues)
        st=open; lbl=""; pg=1; pp=30
        old_ifs="$IFS"; IFS='&'
        for kv in $query; do
            case "$kv" in
                state=*) st="${kv#state=}" ;;
                labels=*) lbl=$(printf '%s' "${kv#labels=}" | sed 's/%3A/:/g') ;;
                page=*) pg="${kv#page=}" ;;
                per_page=*) pp="${kv#per_page=}" ;;
            esac
        done
        IFS="$old_ifs"
        [ -n "${FAKE_GH_SLEEP:-}" ] && sleep "$FAKE_GH_SLEEP"
        if [ "${FAKE_GH_FAILPAGE:-}" = "$pg" ]; then
            echo "gh: HTTP 502: Bad Gateway (canned failure on page $pg)" >&2
            exit 1
        fi
        if [ -n "${FAKE_GH_BADHEADER:-}" ]; then
            echo "<html>not json at all</html>"
            exit 0
        fi
        res=$(jq -c --arg st "$st" --arg lbl "$lbl" --argjson pg "$pg" --argjson pp "$pp" \
            '[.[] | select($st == "all" or .state == $st) | select($lbl == "" or ([.labels[].name] | index($lbl)) != null)] | .[(($pg - 1) * $pp):($pg * $pp)]' \
            "$FAKE_GH_JSON" | jq -r "$q")
        # FAKE_GH_TRUNCATE=1: a clean-exit short read -- the last line (the end marker) is lost
        if [ -n "${FAKE_GH_TRUNCATE:-}" ]; then
            printf '%s\n' "$res" | sed '$d'
        else
            printf '%s\n' "$res"
        fi
        ;;
    repos/*/*/issues/[0-9]*)
        n="${path##*/issues/}"
        one=$(jq -c --argjson n "$n" '[.[] | select(.number == $n)][0] // empty' "$FAKE_GH_JSON")
        [ -n "$one" ] || { echo "gh: HTTP 404: Not Found (issue #$n)" >&2; exit 1; }
        printf '%s\n' "$one" | jq -r "$q"
        ;;
    repos/*/*/pulls)
        st=open; pg=1; pp=30; hd=""; bs=""; srt=created
        old_ifs="$IFS"; IFS='&'
        for kv in $query; do
            case "$kv" in
                state=*) st="${kv#state=}" ;;
                head=*) hd=$(printf '%s' "${kv#head=}" | sed 's/%3A/:/g; s/%2F/\//g') ;;
                base=*) bs=$(printf '%s' "${kv#base=}" | sed 's/%2F/\//g') ;;
                page=*) pg="${kv#page=}" ;;
                per_page=*) pp="${kv#per_page=}" ;;
                sort=*) srt="${kv#sort=}" ;;
            esac
        done
        IFS="$old_ifs"
        [ -n "${FAKE_GH_SLEEP:-}" ] && sleep "$FAKE_GH_SLEEP"
        if [ "${FAKE_GH_FAILPAGE:-}" = "$pg" ]; then
            echo "gh: HTTP 502: Bad Gateway (canned failure on page $pg)" >&2
            exit 1
        fi
        # FAKE_GH_FAILCALL=N: the Nth pulls-list call in $FAKE_GH_LOG (this one included) fails
        if [ -n "${FAKE_GH_FAILCALL:-}" ] && [ "$(grep -c 'pulls?' "$FAKE_GH_LOG" 2>/dev/null)" = "$FAKE_GH_FAILCALL" ]; then
            echo "gh: HTTP 502: Bad Gateway (canned failure on pulls call $FAKE_GH_FAILCALL)" >&2
            exit 1
        fi
        if [ -n "${FAKE_GH_BADHEADER:-}" ]; then
            echo "<html>not json at all</html>"
            exit 0
        fi
        res=$(jq -c --arg st "$st" --arg hd "$hd" --arg bs "$bs" --arg srt "$srt" --argjson pg "$pg" --argjson pp "$pp" \
            '[.[] | select($st == "all" or .state == $st) | select($hd == "" or (.head.user.login + ":" + .head.ref) == $hd) | select($bs == "" or .base.ref == $bs)]
             | (if $srt == "updated" then sort_by(.updated_at) | reverse else . end) | .[(($pg - 1) * $pp):($pg * $pp)]' \
            "$FAKE_GH_PULLS" | jq -r "$q")
        if [ -n "${FAKE_GH_TRUNCATE:-}" ]; then
            printf '%s\n' "$res" | sed '$d'
        else
            printf '%s\n' "$res"
        fi
        ;;
    repos/*/*/pulls/[0-9]*)
        n="${path##*/pulls/}"
        [ -n "${FAKE_GH_SLEEP:-}" ] && sleep "$FAKE_GH_SLEEP"
        # FAKE_GH_FAILVIEW=1: a single-PR read that fails (502); FAKE_GH_VIEWEMPTY=1: one that exits 0 and prints nothing
        # (a number N > 1 lets the first N-1 single-PR reads in $FAKE_GH_LOG through and fails the Nth on)
        if [ -n "${FAKE_GH_FAILVIEW:-}" ]; then
            vn=$(grep -c 'pulls/[0-9]' "${FAKE_GH_LOG:-/dev/null}" 2>/dev/null); vn="${vn:-0}"
            if [ "$FAKE_GH_FAILVIEW" = 1 ] || [ "$vn" -ge "$FAKE_GH_FAILVIEW" ]; then
                echo "gh: HTTP 502: Bad Gateway (canned failure on pull request #$n)" >&2
                exit 1
            fi
        fi
        if [ -n "${FAKE_GH_VIEWEMPTY:-}" ]; then
            vn=$(grep -c 'pulls/[0-9]' "${FAKE_GH_LOG:-/dev/null}" 2>/dev/null); vn="${vn:-0}"
            if [ "$FAKE_GH_VIEWEMPTY" = 1 ] || [ "$vn" -ge "$FAKE_GH_VIEWEMPTY" ]; then exit 0; fi
        fi
        one=$(jq -c --argjson n "$n" '[.[] | select(.number == $n)][0] // empty' "$FAKE_GH_PULLS")
        [ -n "$one" ] || { echo "gh: HTTP 404: Not Found (pull request #$n)" >&2; exit 1; }
        printf '%s\n' "$one" | jq -r "$q"
        ;;
    repos/'{owner}'/'{repo}')
        # the placeholder form: gh resolves it from the cwd's repository ($FAKE_GH_SLUG, else o/r)
        [ -n "${FAKE_GH_NOSLUG:-}" ] && { echo "gh: no git remotes found for the placeholder" >&2; exit 1; }
        s="${FAKE_GH_SLUG:-o/r}"
        jq -n -c --arg s "$s" --arg u "${FAKE_GH_HTMLURL:-https://github.com/$s}" '{full_name: $s, html_url: $u, name: ($s | split("/") | last), default_branch: "main", has_issues: true}' | jq -r "$q"
        ;;
    repos/*/*/commits/*/check-runs|repos/*/*/commits/*/status)
        # LOOP213: the check results of a commit. $FAKE_GH_CHECKRUNS / $FAKE_GH_STATUSES: REST-shaped arrays
        # ({name,status,conclusion} / {context,state}); paged like the other lists; FAKE_GH_CHECKS_FAIL=1 fails every call
        pg=1; pp=30
        old_ifs="$IFS"; IFS='&'
        for kv in $query; do
            case "$kv" in
                page=*) pg="${kv#page=}" ;;
                per_page=*) pp="${kv#per_page=}" ;;
            esac
        done
        IFS="$old_ifs"
        [ -n "${FAKE_GH_CHECKS_FAIL:-}" ] && { echo "gh: HTTP 502: Bad Gateway (check results)" >&2; exit 1; }
        case "$path" in
            */check-runs) f="${FAKE_GH_CHECKRUNS:-}"; key=check_runs ;;
            *) f="${FAKE_GH_STATUSES:-}"; key=statuses ;;
        esac
        if [ -n "$f" ] && [ -f "$f" ]; then body=$(jq -c --argjson pg "$pg" --argjson pp "$pp" --arg k "$key" '{($k): .[(($pg - 1) * $pp):($pg * $pp)]}' "$f"); else body="{\"$key\":[]}"; fi
        printf '%s\n' "$body" | jq -r "$q"
        ;;
    repos/*/*/labels)
        # $FAKE_GH_LABELS: a REST-shaped array of {name}; paged like the other lists
        pg=1; pp=30
        old_ifs="$IFS"; IFS='&'
        for kv in $query; do
            case "$kv" in
                page=*) pg="${kv#page=}" ;;
                per_page=*) pp="${kv#per_page=}" ;;
            esac
        done
        IFS="$old_ifs"
        if [ "${FAKE_GH_FAILPAGE:-}" = "$pg" ]; then
            echo "gh: HTTP 502: Bad Gateway (canned failure on page $pg)" >&2
            exit 1
        fi
        res=$(jq -c --argjson pg "$pg" --argjson pp "$pp" '.[(($pg - 1) * $pp):($pg * $pp)]' "${FAKE_GH_LABELS:-/dev/null}" 2>/dev/null | jq -r "$q")
        if [ -n "${FAKE_GH_TRUNCATE:-}" ]; then
            printf '%s\n' "$res" | sed '$d'
        else
            printf '%s\n' "$res"
        fi
        ;;
    repos/*/*)
        # the repository object: $FAKE_GH_REPOJSON (a file) when set, else a default for <o>/<r>
        case "${path#repos/}" in */*/*) echo "gh: HTTP 404: Not Found ($path)" >&2; exit 1 ;; esac
        [ -n "${FAKE_GH_REPO_FAIL:-}" ] && { echo "gh: HTTP 502: Bad Gateway (repository read)" >&2; exit 1; }
        if [ -n "${FAKE_GH_REPOJSON:-}" ]; then
            jq -c . "$FAKE_GH_REPOJSON" | jq -r "$q"
        else
            jq -n -c --arg s "${path#repos/}" '{full_name: $s, name: ($s | split("/") | last), default_branch: "main", has_issues: true}' | jq -r "$q"
        fi
        ;;
    search/*)
        echo "gh: HTTP 403: sessions are bound to their configured repositories (search is not available)" >&2
        exit 1
        ;;
    user)
        printf '{"login":"%s"}\n' "${FAKE_GH_USER:-loopbot}" | jq -r "$q"
        ;;
    *)
        echo "gh: HTTP 404: Not Found ($path)" >&2
        exit 1
        ;;
esac
GHEOF
    chmod +x "$1/gh"
}

# mk_rest_pr <number> <title> <head-ref> <base-ref> <login> <open|closed> [fork] [merged] [body]
#   one REST-shaped pull request object on stdout (LOOP210). "fork" puts the head in another
#   repository; "merged" sets merged_at (a closed PR); updated_at is 2026-10-<number mod 28 + 1>.
mk_rest_pr() {
    local num="$1" title="$2" hd="$3" bs="$4" login="$5" st="$6" fork="${7:-}" merged="${8:-}" body="${9:-}"
    local hrepo="o/r" hlogin="o" mat="null" day
    [ "$fork" = fork ] && { hrepo="mallory/r"; hlogin="mallory"; }
    [ "$merged" = merged ] && mat='"2026-10-20T00:00:00Z"'
    day=$(printf '%02d' $(( num % 28 + 1 )))
    jq -n -c --argjson n "$num" --arg t "$title" --arg hd "$hd" --arg bs "$bs" --arg lg "$login" --arg st "$st" \
        --arg hr "$hrepo" --arg hl "$hlogin" --argjson mat "$mat" --arg b "$body" --arg day "$day" \
        '{number: $n, title: $t, body: (if $b == "" then null else $b end), state: $st, merged_at: $mat, draft: false,
          html_url: ("https://github.com/o/r/pull/" + ($n | tostring)), user: {login: $lg},
          head: {ref: $hd, sha: ("abc" + ($n | tostring)), user: {login: $hl}, repo: {full_name: $hr}},
          base: {ref: $bs, sha: "base000", repo: {full_name: "o/r"}},
          created_at: ("2026-10-" + $day + "T00:00:00Z"), updated_at: ("2026-10-" + $day + "T00:00:00Z"), closed_at: null}'
}
