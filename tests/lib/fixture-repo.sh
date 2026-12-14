# shellcheck shell=bash
# tests/lib/fixture-repo.sh — shared scratch-git-repo builders for the
# plugins-repo test harness (LOOP3). Consolidates the fixture setup that
# used to be hand-rolled inline in check-config-resolver.sh (LOOP2) so every
# consumer (present and future) builds fixtures the same way.
#
# SOURCED, not executed: do not add `set -e`/`set -u` here — it would leak
# into the caller's shell (same convention as plugins/*/lib/config.sh).
# bash-3.2 safe: no `declare -A`, no `mapfile`, no `${var^^}`, no process
# substitution.
#
# Public API:
#   make_fixture_repo <dir> [maxine-agents.json content]
#       git init + test identity + one committed placeholder file (so HEAD
#       exists and make_fixture_worktree can branch from it). If a second
#       arg is given, writes it verbatim to <dir>/.claude/maxine-agents.json and
#       `git add`s it (staged, not committed — lib/config.sh reads the file
#       straight off disk regardless of git state, so this also exercises
#       the common real-world case of an as-yet-uncommitted config).
#   make_fixture_worktree <main-dir> <worktree-dir> [branch]
#       `git worktree add` a linked worktree off <main-dir>. branch
#       defaults to "devloop-test-wt".
#   make_fixture_installed_plugins <dir> [plugin-name] [version] [install-path]
#       Writes <dir>/installed_plugins.json shaped like the real
#       ~/.claude/plugins/installed_plugins.json (a "<name>@some-marketplace"
#       array entry with the given installPath/version). Defaults match the
#       resolver test's original fixture: demo-plugin, 9.9.9,
#       /fixture/plugins/demo-plugin/9.9.9. Prints the written file's path
#       on stdout.

make_fixture_repo() {
    dir="$1"
    git init -q "$dir"
    git -C "$dir" config user.email test@example.com
    git -C "$dir" config user.name "Devloop Test"
    : > "$dir/.fixture-keep"
    git -C "$dir" add .fixture-keep
    git -C "$dir" commit -q -m "fixture: initial commit"
    if [ "$#" -ge 2 ]; then
        mkdir -p "$dir/.claude"
        printf '%s' "$2" > "$dir/.claude/maxine-agents.json"
        git -C "$dir" add .claude/maxine-agents.json
    fi
}

make_fixture_worktree() {
    main_dir="$1"
    wt_dir="$2"
    branch="${3:-devloop-test-wt}"
    git -C "$main_dir" worktree add -q -b "$branch" "$wt_dir" >/dev/null 2>&1
}

# make_fake_gh <bin_dir> <state_dir> -- writes an executable `gh` shim into
# <bin_dir>/gh backed by <state_dir> (LOOP4). Prepend <bin_dir> to PATH
# ahead of any real gh so scripts under test pick up the shim. Every
# invocation's argv is appended (one call per line, tab-free -- $* joined
# with single spaces) to <state_dir>/calls.log, so a test can assert "zero
# gh calls" (files-backend fallback) or inspect exactly what ran.
#
# Simulates two surfaces used by dev-loop's kanban plane:
#   - `gh issue list/view/create/edit/close/reopen`, `gh label create`
#     (kanban-issues-lib.sh) -- backed by <state_dir>/issues/<n>.json
#     (title/body/state/labels-as-flat-strings). Uses a REAL system jq
#     under the hood to build/reshape responses and apply whatever --jq
#     expression the caller passed -- this is a TEST DOUBLE, not shipped
#     plugin code, so the "never pipe gh output to system jq" rule (which
#     scopes to plugins/**) does not apply to it.
#   - `gh api ... repos/<R>/git/...` (claim-card.sh's CLAIM_GH_REPO
#     backend) -- backed by <state_dir>/refs/claim-<id> (one file per live
#     claim ref, holding its head commit sha) and <state_dir>/commits/
#     (message-by-sha), simulating the real Git Data API's
#     create-ref-fails-if-the-ref-exists semantics (a re-POST of the same
#     ref returns nonzero, standing in for the real API's 422).
#     LOOP168 (tombstones): DELETE on a claim ref fails while
#     <state_dir>/refs-delete-fail exists (a host that refuses ref deletes);
#     `POST .../git/trees` answers the empty tree (4b825dc...) -- or fails
#     while <state_dir>/trees-refuse-empty exists, the body saved in
#     <state_dir>/last-tree-body; every created commit records its
#     tree/parents beside its message (<sha>.tree, <sha>.parents); like the
#     real API, GET is served only on git/ref/<ref>, PATCH and DELETE only on
#     git/refs/<ref>, and PATCH without force=true is fast-forward-only under
#     refs/heads/ alone (outside it a PATCH always overwrites); any other ref
#     under refs/maxine-agents/ is kept in <state_dir>/refs/other/; and
#     <state_dir>/patch-race-sha, when present, moves the ref to that sha
#     just before the next claim-ref PATCH (a rival that won in between);
#     <state_dir>/before-write-cmd, when present, is run once (by /bin/bash)
#     just before the next claim-ref PATCH or DELETE: a whole rival session;
#     <state_dir>/patch-fail, commit-fail and tip-fail make every claim-ref
#     PATCH, every POST git/commits and the default-branch tip read fail;
#     <state_dir>/tomb-commit-fail fails only a POST git/commits whose message starts "released ";
#     <state_dir>/after-list-move ("<id> <sha>") re-points <id> just after
#     the next matching-refs listing (a rival that re-claimed after a scan);
#     <state_dir>/ref-get-fail makes every GET git/ref/<ref> fail and
#     <state_dir>/claim-list-fail the matching-refs listing of maxine-agents/claim.
#     Every canned API failure also prints a JSON error body on STDOUT (and exits 1), as the real
#     `gh api` does: a caller that decides on non-empty stdout instead of the exit status reads an
#     HTTP error as an answer (LOOP168).
#   - `gh api user` (answers {login} unless <state_dir>/api-user-fail exists) and
#     `gh auth status` (succeeds unless <state_dir>/auth-fail exists).
#   - LOOP210: `gh api repos/<o>/<r>/pulls?...` answers the REST array in <state_dir>/pulls.json
#     (default []; fails while <state_dir>/pulls-fail exists) and `gh api repos/{owner}/{repo}` answers
#     {full_name} (FAKE_GH_PLACEHOLDER_REPO).
#   - LOOP213: PR reads are REST only, like a cloud session: `gh pr list|view` is GraphQL and is REFUSED
#     (exit 9). With no pulls.json, the REST pulls LIST finds the lane's PR whenever <state_dir>/pr-state
#     exists (written by `gh pr create`) and <state_dir>/pr-absent does not -- a PR whose head is the branch
#     the request names, number <pr-number> (default 42), open or merged per pr-state -- and the single-PR
#     read `pulls/<n>` answers the full REST object (head sha <state_dir>/pr-head-sha, else 40 zeros; 404
#     while pr-absent exists) plus `merged` for the merge-queue confirm. <state_dir>/pr-view-fail makes
#     the single-PR read exit 1 (a 502); <state_dir>/pr-view-empty makes it exit 0 printing nothing.
#
# Before first use, seed <state_dir>/default-branch (defaults to "main" if
# absent) and <state_dir>/commits/HEAD-sha + HEAD-tree (arbitrary 40-hex
# placeholders if absent) -- callers normally don't need to, the defaults
# are fine for a single-repo fixture.
make_fake_gh() {
    bin_dir="$1"
    state_dir="$2"
    mkdir -p "$bin_dir" "$state_dir/issues" "$state_dir/refs" "$state_dir/commits"
    [ -s "$state_dir/issue-counter" ] || echo 0 > "$state_dir/issue-counter"
    : > "$state_dir/calls.log"
    cat > "$bin_dir/gh" <<'GHEOF'
#!/bin/bash
# Fake gh -- see tests/lib/fixture-repo.sh::make_fake_gh for the contract.
set -u
STATE_DIR="${FAKE_GH_STATE_DIR:?FAKE_GH_STATE_DIR not set}"
printf '%s\n' "$*" >> "$STATE_DIR/calls.log"

sub="${1:-}"
[ $# -gt 0 ] && shift

case "$sub" in
auth)
    [ -f "$STATE_DIR/auth-fail" ] && exit 1
    exit 0
    ;;
label)
    exit 0
    ;;
pr)
    # `gh pr list|view` are GraphQL and REFUSED here (exit 9), as in a Claude Code
    # cloud session (LOOP213): the PR reads are the REST `api` stub below.
    # `gh pr create|merge` (AI-team S4, the merge-queue surface): create
    # records $STATE_DIR/pr-state= OPEN + echoes a URL ending in the canned
    # pr-number (default 42); merge flips pr-state to MERGED; the REST
    # `pulls/<n>` read answers .state from pr-state -- so ship-finish.sh's real
    # verify-merged gate passes only after a real `pr merge` call.
    pr_action="${1:-list}"
    [ $# -gt 0 ] && shift
    pr_jq=""
    pr_args="$*"
    pr_headarg=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --jq) pr_jq="${2:-.}"; shift 2 ;;
            --head) pr_headarg="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    pr_num=$(cat "$STATE_DIR/pr-number" 2>/dev/null || echo 42)
    case "$pr_action" in
        list|view)
            # LOOP213: GraphQL -- refused, as in a Claude Code cloud session (the PR reads are REST)
            echo "GraphQL refused: gh pr $pr_action -- HTTP 403: GitHub GraphQL is not available from Claude Code sessions; use the REST API" >&2
            exit 9
            ;;
        create)
            printf 'OPEN' > "$STATE_DIR/pr-state"
            [ -z "$pr_headarg" ] || printf '%s' "$pr_headarg" > "$STATE_DIR/pr-head-ref"
            rm -f "$STATE_DIR/pr-absent"
            echo "https://github.com/fake/repo/pull/$pr_num"
            ;;
        merge)
            # FIX415 (merge-queue's REST-confirm-before-failing path): two
            # DISTINCT ways a merge call can fail, so a caller that reads
            # both `gh pr merge`'s own exit code AND a REST lookup
            # afterward can be tested against each. pr-merge-fail-merged
            # simulates the real-world race this fix responds to -- the
            # squash-merge landed on GitHub, but the CLI call itself still
            # failed (e.g. a GraphQL secondary rate limit tripping right
            # after the merge mutation) -- so state flips to MERGED even
            # though this exits nonzero. pr-merge-fail is a genuine
            # failure: state is left untouched (still OPEN). Both write a
            # distinctive stderr line so a test can assert the caller
            # surfaced it instead of discarding it.
            if [ -f "$STATE_DIR/pr-merge-fail-merged" ]; then
                echo "fake-gh: secondary rate limit exceeded after merge (canned)" >&2
                printf 'MERGED' > "$STATE_DIR/pr-state"
                exit 1
            fi
            [ -f "$STATE_DIR/pr-merge-fail" ] && { echo "fake-gh: merge refused (canned)" >&2; exit 1; }
            printf 'MERGED' > "$STATE_DIR/pr-state"
            ;;
        *) : ;;
    esac
    exit 0
    ;;
issue)
    action="${1:-}"
    [ $# -gt 0 ] && shift
    ;;
api)
    action="api"
    ;;
*)
    echo "fake-gh: unhandled subcommand '$sub'" >&2
    exit 1
    ;;
esac

if [ "$sub" = "issue" ] && [ "$action" = "create" ]; then
    title=""; body=""; label_csv=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -R) shift 2 ;;
            --title) title="$2"; shift 2 ;;
            --body) body="$2"; shift 2 ;;
            --label) label_csv="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    n=$(cat "$STATE_DIR/issue-counter" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" > "$STATE_DIR/issue-counter"
    labels_json=$(printf '%s' "$label_csv" | tr ',' '\n' | grep -v '^$' | jq -R . | jq -s .)
    jq -n --arg title "$title" --arg body "$body" --argjson labels "$labels_json" \
        '{title:$title, body:$body, labels:$labels, state:"open"}' > "$STATE_DIR/issues/$n.json"
    echo "https://github.com/fake/repo/issues/$n"
    exit 0
fi

if [ "$sub" = "issue" ] && [ "$action" = "list" ]; then
    label_filter=""; state_filter="open"; jq_expr="."
    while [ $# -gt 0 ]; do
        case "$1" in
            -R) shift 2 ;;
            --label) label_filter="$2"; shift 2 ;;
            --state) state_filter="$2"; shift 2 ;;
            --json) shift 2 ;;
            --jq) jq_expr="$2"; shift 2 ;;
            --limit) shift 2 ;;
            *) shift ;;
        esac
    done
    all="[]"
    for f in "$STATE_DIR"/issues/*.json; do
        [ -e "$f" ] || continue
        num=$(basename "$f" .json)
        item=$(jq --argjson number "$num" '. + {number:$number}' "$f")
        match=0
        if [ "$state_filter" = "all" ]; then
            match=1
        else
            st=$(printf '%s' "$item" | jq -r .state)
            [ "$st" = "$state_filter" ] && match=1
        fi
        [ "$match" = 1 ] || continue
        if [ -n "$label_filter" ]; then
            has=$(printf '%s' "$item" | jq --arg l "$label_filter" '(.labels | index($l)) != null')
            [ "$has" = "true" ] || continue
        fi
        all=$(printf '%s' "$all" | jq --argjson it "$item" '. + [$it]')
    done
    shaped=$(printf '%s' "$all" | jq '[.[] | .labels = [.labels[] | {name: .}]]')
    printf '%s' "$shaped" | jq -r "$jq_expr"
    exit 0
fi

if [ "$sub" = "issue" ] && [ "$action" = "view" ]; then
    num="${1:-}"
    [ $# -gt 0 ] && shift
    jq_expr="."
    while [ $# -gt 0 ]; do
        case "$1" in
            -R) shift 2 ;;
            --json) shift 2 ;;
            --jq) jq_expr="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    f="$STATE_DIR/issues/$num.json"
    [ -f "$f" ] || { echo "fake-gh: issue #$num not found" >&2; exit 1; }
    item=$(jq --argjson number "$num" '. + {number:$number}' "$f")
    shaped=$(printf '%s' "$item" | jq '.labels = [.labels[] | {name: .}]')
    printf '%s' "$shaped" | jq -r "$jq_expr"
    exit 0
fi

if [ "$sub" = "issue" ] && [ "$action" = "edit" ]; then
    num="${1:-}"
    [ $# -gt 0 ] && shift
    has_body=0; body=""; add_csv=""; remove_list=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -R) shift 2 ;;
            --body) body="$2"; has_body=1; shift 2 ;;
            --add-label) add_csv="$2"; shift 2 ;;
            --remove-label) remove_list="${remove_list}${2}
"; shift 2 ;;
            *) shift ;;
        esac
    done
    f="$STATE_DIR/issues/$num.json"
    [ -f "$f" ] || { echo "fake-gh: issue #$num not found" >&2; exit 1; }
    tmp="$f.tmp"
    cp "$f" "$tmp"
    if [ "$has_body" = 1 ]; then
        jq --arg b "$body" '.body = $b' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
    fi
    if [ -n "$add_csv" ]; then
        add_json=$(printf '%s' "$add_csv" | tr ',' '\n' | grep -v '^$' | jq -R . | jq -s .)
        jq --argjson add "$add_json" '.labels = ((.labels + $add) | unique)' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
    fi
    if [ -n "$remove_list" ]; then
        while IFS= read -r rl; do
            [ -z "$rl" ] && continue
            jq --arg r "$rl" '.labels = [.labels[] | select(. != $r)]' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
        done <<EOF
$remove_list
EOF
    fi
    mv "$tmp" "$f"
    exit 0
fi

# Unified `issue comment` handler (LOOP12 + LOOP14 merged): LOOP12's
# check-release.sh asserts via the flat comments.log; LOOP14's
# check-promote-card.sh asserts via the issue JSON's .comments array.
# One handler records BOTH so neither test's view of a comment is missed
# (the rebase originally left two blocks — the first shadowed the second).
if [ "$sub" = "issue" ] && [ "$action" = "comment" ]; then
    num="${1:-}"
    [ $# -gt 0 ] && shift
    body=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -R) shift 2 ;;
            --body) body="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    f="$STATE_DIR/issues/$num.json"
    [ -f "$f" ] || { echo "fake-gh: issue #$num not found (404)" >&2; exit 1; }
    printf '%s\t%s\n' "$num" "$body" >> "$STATE_DIR/comments.log"
    jq --arg b "$body" '.comments = ((.comments // []) + [$b])' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    exit 0
fi

if [ "$sub" = "issue" ] && { [ "$action" = "close" ] || [ "$action" = "reopen" ]; }; then
    num="${1:-}"
    f="$STATE_DIR/issues/$num.json"
    [ -f "$f" ] || { echo "fake-gh: issue #$num not found" >&2; exit 1; }
    newstate="open"
    [ "$action" = "close" ] && newstate="closed"
    jq --arg s "$newstate" '.state = $s' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    exit 0
fi

if [ "$sub" = "api" ]; then
    method="GET"; path=""; jq_expr="."
    fmsg=""; ftree=""; fsha=""; fref=""; fparents=""; fforce=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -X) method="$2"; shift 2 ;;
            --jq) jq_expr="$2"; shift 2 ;;
            --input) shift 2; cat > "$STATE_DIR/last-tree-body" ;;
            -f | -F)
                key="${2%%=*}"; val="${2#*=}"
                case "$key" in
                    message) fmsg="$val" ;;
                    tree) ftree="$val" ;;
                    sha) fsha="$val" ;;
                    ref) fref="$val" ;;
                    force) fforce="$val" ;;
                    parents\[\]) fparents="$fparents $val" ;;
                esac
                shift 2 ;;
            *) [ -z "$path" ] && path="$1"; shift ;;
        esac
    done

    case "$path" in
        repos/*/*/issues/*/lock)
            # LOOP118 (lib/access.sh): lock a conversation -- marks issues/<n>.locked; fails while
            # <state_dir>/lock-fail exists. Must stay before the repos/*/* catch-all below.
            [ -f "$STATE_DIR/lock-fail" ] && { echo "fake-gh: HTTP 403 Resource not accessible (canned lock failure)" >&2; exit 1; }
            n="${path%/lock}"; n="${n##*/}"
            : > "$STATE_DIR/issues/$n.locked"
            exit 0
            ;;
        repos/*/*/issues\?* | repos/*/*/issues)
            # LOOP209: the REST issue list kanban-issues-lib.sh's _issues_rest_list reads (query
            # state/labels/per_page/page), backed by issues/<n>.json like `gh issue list` above.
            # Answers the REST row shape (labels as {name}, PRs kept so the caller's own drop is
            # exercised) and applies the --jq per page, as gh does. A --paginate is refused the
            # way the cloud-session proxy refuses its numeric-ID Link URL.
            case "$*" in *--paginate*) echo "fake-gh: HTTP 403 Numeric-ID repository paths are not supported through this proxy" >&2; exit 1 ;; esac
            q_state="open"; q_label=""; q_page=1; q_pp=30
            q_str="${path#*\?}"
            [ "$q_str" = "$path" ] && q_str=""
            old_ifs="$IFS"; IFS='&'
            for kv in $q_str; do
                case "$kv" in
                    state=*) q_state="${kv#state=}" ;;
                    labels=*) q_label=$(printf '%s' "${kv#labels=}" | sed 's/%3A/:/g') ;;
                    page=*) q_page="${kv#page=}" ;;
                    per_page=*) q_pp="${kv#per_page=}" ;;
                esac
            done
            IFS="$old_ifs"
            all="[]"
            for f in "$STATE_DIR"/issues/*.json; do
                [ -e "$f" ] || continue
                num=$(basename "$f" .json)
                item=$(jq --argjson number "$num" '. + {number:$number, title:(.title // ""), body:(.body // null), updated_at:(.updated_at // "2024-01-01T00:00:00Z")} | .labels = [(.labels // [])[] | {name: .}]' "$f")
                all=$(printf '%s' "$all" | jq --argjson it "$item" '. + [$it]')
            done
            printf '%s' "$all" | jq -c --arg st "$q_state" --arg lbl "$q_label" --argjson pg "$q_page" --argjson pp "$q_pp" \
                '[.[] | select($st == "all" or .state == $st) | select($lbl == "" or ([.labels[].name] | index($lbl)) != null)] | .[(($pg - 1) * $pp):($pg * $pp)]' \
                | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/issues/[0-9]*)
            # LOOP209: one issue over REST (the _issues_rest_view read)
            n="${path##*/issues/}"
            f="$STATE_DIR/issues/$n.json"
            [ -f "$f" ] || { echo "fake-gh: HTTP 404 issue #$n not found" >&2; printf '{"message":"Not Found","status":"404"}\n'; exit 1; }
            jq -c --argjson number "$n" '. + {number:$number, title:(.title // ""), body:(.body // null), updated_at:(.updated_at // "2024-01-01T00:00:00Z")} | .labels = [(.labels // [])[] | {name: .}]' "$f" \
                | jq -r "$jq_expr"
            exit 0
            ;;
        user)
            # `gh api user --jq .login` (claim-card reap's usability probe, LOOP168); fails
            # while <state_dir>/api-user-fail exists, independently of `gh auth status`
            [ -f "$STATE_DIR/api-user-fail" ] && { echo "fake-gh: HTTP 401 (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; }
            jq -n --arg l "fake-login" '{login:$l}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/pulls\?*)
            # LOOP210: the REST pull-request LIST (lib/gh-pr-rest.sh): <state_dir>/pulls.json, a
            # REST-shaped array (default []), sliced by per_page/page and put through --jq as gh does;
            # state/head/base are NOT applied here (seed only what the case should see). Fails while
            # <state_dir>/pulls-fail exists. Must stay before the pulls/[0-9]* arm below.
            [ -f "$STATE_DIR/pulls-fail" ] && { echo "fake-gh: HTTP 502 (canned pulls failure)" >&2; exit 1; }
            ppg=1; ppp=30
            for kv in $(printf '%s' "${path#*\?}" | tr '&' ' '); do
                case "$kv" in page=*) ppg="${kv#page=}" ;; per_page=*) ppp="${kv#per_page=}" ;; esac
            done
            if [ -f "$STATE_DIR/pulls.json" ]; then
                jq -c --argjson pg "$ppg" --argjson pp "$ppp" '.[(($pg - 1) * $pp):($pg * $pp)]' "$STATE_DIR/pulls.json" | jq -r "$jq_expr"
            elif [ -f "$STATE_DIR/pr-state" ] && [ ! -f "$STATE_DIR/pr-absent" ] && [ "$ppg" = 1 ]; then
                # LOOP213: the lane's PR (see the header): head = the <owner>:<branch> the request names
                pr_num=$(cat "$STATE_DIR/pr-number" 2>/dev/null || echo 42)
                hq=$(printf '%s' "${path#*\?}" | tr '&' '\n' | sed -n 's/^head=//p' | sed 's/%3A/:/g; s/%2F/\//g')
                hq_owner="fork-owner"; hq_ref="$hq"
                case "$hq" in *:*) hq_owner="${hq%%:*}"; hq_ref="${hq#*:}" ;; esac
                pst=$(cat "$STATE_DIR/pr-state" 2>/dev/null || echo OPEN)
                pm_at="null"; pst_rest="open"
                [ "$pst" = "MERGED" ] && { pm_at='"2026-10-20T00:00:00Z"'; pst_rest="closed"; }
                jq -n -c --argjson n "$pr_num" --arg st "$pst_rest" --argjson mat "$pm_at" --arg ref "$hq_ref" --arg ow "$hq_owner" \
                    '[{number: $n, title: "lane", body: null, state: $st, merged_at: $mat, draft: false, html_url: ("https://github.com/o/r/pull/" + ($n | tostring)),
                       user: {login: $ow}, head: {ref: $ref, sha: "0000000000000000000000000000000000000000", user: {login: $ow}, repo: {full_name: "o/r"}},
                       base: {ref: "main", sha: "1111111111111111111111111111111111111111", repo: {full_name: "o/r"}},
                       created_at: "2026-10-01T00:00:00Z", updated_at: "2026-10-01T00:00:00Z", closed_at: null}]' | jq -r "$jq_expr"
            else
                echo '[]' | jq -r "$jq_expr"
            fi
            exit 0
            ;;
        'repos/{owner}/{repo}')
            # gh's own placeholder resolution from the working tree's remote (a no-slug origin)
            jq -n --arg n "${FAKE_GH_PLACEHOLDER_REPO:-gh-resolved-owner/gh-resolved-repo}" '{full_name:$n, html_url: ("https://github.com/" + $n)}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/pulls/*/comments)
            # AI-team T3 (harvest): canned per-PR review comments --
            # $STATE_DIR/pr-<n>-comments.json (else []). Must stay BEFORE
            # the /git/... patterns' trailing catch-alls (glob-order rule
            # below).
            prn="${path##*/pulls/}"; prn="${prn%%/*}"
            resp=$(cat "$STATE_DIR/pr-${prn}-comments.json" 2>/dev/null || echo "[]")
            printf '%s' "$resp" | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/pulls/*/reviews)
            prn="${path##*/pulls/}"; prn="${prn%%/*}"
            resp=$(cat "$STATE_DIR/pr-${prn}-reviews.json" 2>/dev/null || echo "[]")
            printf '%s' "$resp" | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/pulls/[0-9]*)
            # FIX415: single-PR lookup -- merge-queue.sh confirms the true
            # server-side merge state via this REST path after a failed
            # `gh pr merge`, on the theory that a GraphQL secondary rate
            # limit failing the merge MUTATION doesn't also take this GET
            # down with it. Must stay AFTER the /comments and /reviews
            # patterns above (same glob-order rule as the /git/... block
            # below: `[0-9]*` also matches "42/comments"). pr-api-fail
            # simulates the confirmation call itself being rate limited --
            # callers must treat that as its own "unverifiable" outcome,
            # never silently read a failed lookup as "not merged".
            [ -f "$STATE_DIR/pr-api-fail" ] && { echo "fake-gh: api rate limited (canned)" >&2; exit 1; }
            # LOOP213: the full REST object lib/gh-pr-rest.sh projects (head sha <state_dir>/pr-head-sha), plus `merged`
            [ -f "$STATE_DIR/pr-view-fail" ] && { echo "fake-gh: HTTP 502 (canned PR read failure)" >&2; exit 1; }
            [ -f "$STATE_DIR/pr-view-empty" ] && exit 0
            [ -f "$STATE_DIR/pr-absent" ] && { echo "fake-gh: HTTP 404 Not Found (pull request, canned)" >&2; exit 1; }
            st=$(cat "$STATE_DIR/pr-state" 2>/dev/null || echo "OPEN")
            merged="false"; mat="null"; st_rest="open"
            [ "$st" = "MERGED" ] && { merged="true"; mat='"2026-10-20T00:00:00Z"'; st_rest="closed"; }
            prn="${path##*/pulls/}"; prn="${prn%%[!0-9]*}"
            psha=$(cat "$STATE_DIR/pr-head-sha" 2>/dev/null || echo 0000000000000000000000000000000000000000)
            jq -n -c --argjson m "$merged" --argjson n "$prn" --arg st "$st_rest" --argjson mat "$mat" --arg sha "$psha" --arg ref "$(cat "$STATE_DIR/pr-head-ref" 2>/dev/null || echo lane)" \
                '{merged: $m, number: $n, title: "lane", body: null, state: $st, merged_at: $mat, draft: false, html_url: ("https://github.com/o/r/pull/" + ($n | tostring)),
                  user: {login: "o"}, head: {ref: $ref, sha: $sha, user: {login: "o"}, repo: {full_name: "o/r"}},
                  base: {ref: "main", sha: "1111111111111111111111111111111111111111", repo: {full_name: "o/r"}},
                  created_at: "2026-10-01T00:00:00Z", updated_at: "2026-10-01T00:00:00Z", closed_at: null}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/git/commits/*)
            sha="${path##*/git/commits/}"
            msg=$(cat "$STATE_DIR/commits/$sha.msg" 2>/dev/null || echo "")
            jq -n --arg message "$msg" '{message:$message}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/git/commits)
            [ -f "$STATE_DIR/commit-fail" ] && { echo "fake-gh: commit refused (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; }
            case "$fmsg" in released\ *) [ -f "$STATE_DIR/tomb-commit-fail" ] && { echo "fake-gh: commit refused (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; } ;; esac
            n=$(cat "$STATE_DIR/commit-counter" 2>/dev/null || echo 0)
            n=$((n + 1))
            echo "$n" > "$STATE_DIR/commit-counter"
            newsha=$(printf 'fakecommit%030d' "$n")
            printf '%s' "$fmsg" > "$STATE_DIR/commits/$newsha.msg"
            printf '%s' "$ftree" > "$STATE_DIR/commits/$newsha.tree"
            printf '%s' "${fparents# }" > "$STATE_DIR/commits/$newsha.parents"
            jq -n --arg sha "$newsha" '{sha:$sha}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/git/trees)
            # LOOP168: the empty tree a tombstone commit sits on
            [ -f "$STATE_DIR/trees-refuse-empty" ] && { echo "fake-gh: tree refused (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; }
            jq -n --arg sha "4b825dc642cb6eb9a060e54bf8d69288fbee4904" '{sha:$sha}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*/git/ref/?*|repos/*/*/git/refs/?*)
            # As the real API: GET only on git/ref/<ref> (singular), PATCH and DELETE only on
            # git/refs/<ref>. A claim ref lives in refs/claim-<id>, any other in refs/other/<ref, / as %>.
            case "$path" in
                */git/ref/*) rname="${path#*/git/ref/}"; ok_methods=" GET " ;;
                *)           rname="${path#*/git/refs/}"; ok_methods=" PATCH DELETE " ;;
            esac
            case "$ok_methods" in *" $method "*) ;; *) echo "fake-gh: HTTP 404 $method is not served on $path" >&2; printf '{"message":"Not Found","status":"404"}\n'; exit 1 ;; esac
            case "$rname" in
                maxine-agents/claim/?*) reffile="$STATE_DIR/refs/claim-${rname#maxine-agents/claim/}" ;;
                *) mkdir -p "$STATE_DIR/refs/other"; reffile="$STATE_DIR/refs/other/$(printf '%s' "$rname" | tr '/' '%')" ;;
            esac
            # <state_dir>/before-write-cmd: a script run once just before the next PATCH or DELETE of a
            # claim ref that is not refused (a rival session acting between this session's read and its write)
            before_write() {
                case "$rname" in maxine-agents/claim/*) ;; *) return 0 ;; esac
                [ -f "$STATE_DIR/before-write-cmd" ] || return 0
                mv "$STATE_DIR/before-write-cmd" "$STATE_DIR/before-write-cmd.ran"
                /bin/bash "$STATE_DIR/before-write-cmd.ran" >> "$STATE_DIR/before-write-cmd.log" 2>&1 || true
            }
            case "$method" in
                GET)
                    [ -f "$STATE_DIR/ref-get-fail" ] && { echo "fake-gh: HTTP 502 (canned ref read failure)" >&2; printf '{"message":"canned failure","status":"5xx"}\n'; exit 1; }
                    [ -f "$reffile" ] || { printf '{"message":"Not Found","status":"404"}\n'; exit 1; }
                    sha=$(cat "$reffile")
                    jq -n --arg sha "$sha" '{object:{sha:$sha}}' | jq -r "$jq_expr"
                    ;;
                DELETE)
                    case "$rname" in
                        maxine-agents/claim/*) [ -f "$STATE_DIR/refs-delete-fail" ] && { echo "fake-gh: HTTP 403 (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; } ;;
                    esac
                    before_write
                    [ -f "$reffile" ] || { printf '{"message":"Not Found","status":"404"}\n'; exit 1; }
                    rm -f "$reffile"
                    ;;
                PATCH)
                    [ -f "$STATE_DIR/patch-fail" ] && { echo "fake-gh: ref update refused (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; }
                    before_write
                    [ -f "$reffile" ] || { printf '{"message":"Not Found","status":"404"}\n'; exit 1; }
                    if [ -f "$STATE_DIR/patch-race-sha" ]; then
                        cp "$STATE_DIR/patch-race-sha" "$reffile"
                        rm -f "$STATE_DIR/patch-race-sha"
                    fi
                    # The real API enforces force=false (fast-forward only) for branches alone: outside
                    # refs/heads/ a PATCH overwrites the ref whatever force says (probed on GitHub).
                    case "$rname" in
                        heads/*)
                            if [ "$fforce" != "true" ]; then
                                case " $(cat "$STATE_DIR/commits/$fsha.parents" 2>/dev/null) " in
                                    *" $(cat "$reffile") "*) ;;
                                    *) echo "fake-gh: Update is not a fast forward (422, canned)" >&2; printf '{"message":"Update is not a fast forward","status":"422"}\n'; exit 1 ;;
                                esac
                            fi ;;
                    esac
                    printf '%s' "$fsha" > "$reffile"
                    ;;
            esac
            exit 0
            ;;
        repos/*/*/git/refs)
            # POST (gh's default with fields); only the plugin's own namespace is created: a ref under
            # refs/heads/ is a test failure
            case "$fref" in
                refs/maxine-agents/claim/?*) reffile="$STATE_DIR/refs/claim-${fref#refs/maxine-agents/claim/}" ;;
                refs/maxine-agents/?*) mkdir -p "$STATE_DIR/refs/other"; reffile="$STATE_DIR/refs/other/$(printf '%s' "${fref#refs/}" | tr '/' '%')" ;;
                *) echo "fake-gh: unexpected ref name '$fref'" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1 ;;
            esac
            [ -f "$reffile" ] && { printf '{"message":"Reference already exists","status":"422"}\n'; exit 1; }
            printf '%s' "$fsha" > "$reffile"
            exit 0
            ;;
        repos/*/*/git/matching-refs/?*)
            # a string prefix, as the real API matches it (maxine-agents/claim also lists maxine-agents/claim-x/...)
            mprefix="refs/${path#*/git/matching-refs/}"
            if [ -f "$STATE_DIR/claim-list-fail" ] && [ "$mprefix" = refs/maxine-agents/claim ]; then
                echo "fake-gh: HTTP 502 (canned listing failure)" >&2; printf '{"message":"canned failure","status":"5xx"}\n'; exit 1
            fi
            out="[]"
            for rf in "$STATE_DIR"/refs/claim-* "$STATE_DIR"/refs/other/*; do
                [ -f "$rf" ] || continue
                case "$rf" in
                    "$STATE_DIR"/refs/claim-*) rn="refs/maxine-agents/claim/${rf#"$STATE_DIR"/refs/claim-}" ;;
                    *) rn="refs/$(basename "$rf" | tr '%' '/')" ;;
                esac
                case "$rn" in "$mprefix"*) ;; *) continue ;; esac
                csha=$(cat "$rf")
                out=$(printf '%s' "$out" | jq --arg ref "$rn" --arg sha "$csha" '. + [{ref:$ref, object:{sha:$sha}}]')
            done
            printf '%s' "$out" | jq -r "$jq_expr"
            # <state_dir>/after-list-move holds "<id> <sha>": a rival re-claims <id> just AFTER the next claim listing
            if [ -f "$STATE_DIR/after-list-move" ] && [ "$mprefix" = refs/maxine-agents/claim ]; then
                read -r mv_id mv_sha < "$STATE_DIR/after-list-move"
                printf '%s' "$mv_sha" > "$STATE_DIR/refs/claim-${mv_id}"
                rm -f "$STATE_DIR/after-list-move"
            fi
            exit 0
            ;;
        repos/*/*/commits/*/check-runs|repos/*/*/commits/*/check-runs\?*|repos/*/*/commits/*/status|repos/*/*/commits/*/status\?*)
            # LOOP214: the REST check reads lib/gh-pr-rest.sh's devloop_pr_rest_checks makes (merge-queue's
            # client-side required checks; `gh pr checks` is GraphQL and is not served). Canned
            # $STATE_DIR/pr-checks.json ([{name,bucket}...]) is served as check runs (pending -> in_progress;
            # pass -> success; skipping -> skipped; cancel -> cancelled; fail -> failure) and the status
            # endpoint answers no statuses; absent -> no checks. From the SECOND check-runs call on,
            # $STATE_DIR/pr-checks-then.json is served when present (a poll sees pending -> pass). Every
            # check-runs call is counted in $STATE_DIR/pr-checks-calls. $STATE_DIR/pr-checks-fail makes both
            # endpoints exit 1 with a 502. Must stay before the generic commits arm below.
            [ -f "$STATE_DIR/pr-checks-fail" ] && { echo "fake-gh: HTTP 502: Bad Gateway (canned checks failure)" >&2; printf '{"message":"canned failure","status":"5xx"}\n'; exit 1; }
            # $STATE_DIR/pr-status-fail fails ONLY the status endpoint (check runs still answer: a partial read).
            # $STATE_DIR/pr-status.json ([{context,state}...]) is served as commit statuses when present.
            case "$path" in
                */status|*/status\?*)
                    [ -f "$STATE_DIR/pr-status-fail" ] && { echo "fake-gh: HTTP 502: Bad Gateway (canned status failure)" >&2; printf '{"message":"canned failure","status":"5xx"}\n'; exit 1; }
                    if [ -f "$STATE_DIR/pr-status.json" ]; then
                        jq -c '{statuses: .}' "$STATE_DIR/pr-status.json" | jq -r "$jq_expr"
                    else
                        printf '{"statuses":[]}\n' | jq -r "$jq_expr"
                    fi
                    exit 0 ;;
            esac
            cn=$(cat "$STATE_DIR/pr-checks-calls" 2>/dev/null || echo 0)
            cn=$((cn + 1))
            echo "$cn" > "$STATE_DIR/pr-checks-calls"
            csrc="$STATE_DIR/pr-checks.json"
            [ "$cn" -ge 2 ] && [ -f "$STATE_DIR/pr-checks-then.json" ] && csrc="$STATE_DIR/pr-checks-then.json"
            if [ -f "$csrc" ]; then
                jq -c '{check_runs: [.[] | {name: .name, status: (if .bucket == "pending" then "in_progress" else "completed" end),
                    conclusion: (if .bucket == "pass" then "success" elif .bucket == "skipping" then "skipped" elif .bucket == "cancel" then "cancelled" elif .bucket == "fail" then "failure" else null end)}]}' "$csrc" | jq -r "$jq_expr"
            else
                printf '{"check_runs":[]}\n' | jq -r "$jq_expr"
            fi
            exit 0
            ;;
        repos/*/*/commits/*)
            [ -f "$STATE_DIR/tip-fail" ] && { echo "fake-gh: default branch tip unreadable (canned)" >&2; printf '{"message":"canned failure","status":"4xx"}\n'; exit 1; }
            # NOTE: must stay AFTER every /git/... pattern above -- case
            # globs match across "/" in bash, so e.g. ".../git/commits/X"
            # would otherwise also satisfy "*/commits/*" here and shadow
            # the more specific git/commits/<sha> reader (observed while
            # building this shim; the fix is pattern ORDER, most-specific
            # first, not the pattern text itself).
            sha=$(cat "$STATE_DIR/commits/HEAD-sha" 2>/dev/null || echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
            tree=$(cat "$STATE_DIR/commits/HEAD-tree" 2>/dev/null || echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            jq -n --arg sha "$sha" --arg tree "$tree" '{sha:$sha, commit:{tree:{sha:$tree}}}' | jq -r "$jq_expr"
            exit 0
            ;;
        repos/*/*)
            branch=$(cat "$STATE_DIR/default-branch" 2>/dev/null || echo main)
            jq -n --arg b "$branch" '{default_branch:$b}' | jq -r "$jq_expr"
            exit 0
            ;;
        *)
            echo "fake-gh: unhandled api path '$path' (method=$method)" >&2
            exit 1
            ;;
    esac
fi
GHEOF
    chmod +x "$bin_dir/gh"
    printf '%s\n' "$bin_dir/gh"
}

make_fixture_installed_plugins() {
    dir="$1"
    fx_name="${2:-demo-plugin}"
    fx_version="${3:-9.9.9}"
    fx_install_path="${4:-/fixture/plugins/${fx_name}/${fx_version}}"
    mkdir -p "$dir"
    cat > "$dir/installed_plugins.json" <<JSON
{
  "version": 2,
  "plugins": {
    "${fx_name}@some-marketplace": [
      { "scope": "user", "installPath": "${fx_install_path}", "version": "${fx_version}" }
    ]
  }
}
JSON
    printf '%s\n' "$dir/installed_plugins.json"
}
