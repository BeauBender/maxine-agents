#!/bin/bash
# tests/check-gh-rest.sh -- LOOP170: the `gh` REST transport. On a host where every GitHub GraphQL
# call is refused (HTTP 403 "GraphQL is not available"), `gh issue|pr|label|repo ...` are dead
# while `gh api` (REST) works. plugins/maxine-agents/lib/gh-shim/gh stands in for `gh` on PATH and translates
# the subcommand surface the plugin uses into REST calls through the REAL gh;
# scripts/gh-transport.sh decides (probe/on/off/status/env) and lib/config.sh puts lib/gh-shim/ first on
# PATH when the transport is `rest`.
#
# A fake REAL gh (an executable `gh` in its own PATH dir) logs its argv (one arg per line, `--`
# between calls), answers `api graphql` per $FAKE_GRAPHQL, serves canned JSON per endpoint, fails
# on demand ($FAKE_STATUS), REFUSES `--slurp` together with `--jq` (like gh 2.89) and REFUSES
# `--paginate` (the target host's proxy refuses the numeric-ID Link URL it follows), so a list read
# here is one `gh api` per page, `-F per_page=100 -F page=N`, served from `<ep>.page-N.json`. Where a
# system jq exists the fake evaluates --jq, so the projections and page sentinels are run for real;
# without jq the paged-read legs are skipped with a note.
#
# Cases (numbers follow the card, 2b/19 the review rework):
#   1  no real gh -> 127; 1b when it translates (rest/native/auto)
#   2  issue list   2b paged reads (join, short-page stop, exact cap, PRs crowding, 3 pages)
#   3  issue view   4 issue create   5 issue edit/close/reopen/comment (404 narrowing, '.' segments)
#   6  label create/list   7 pr create   8 pr view   9 pr list (pulls-list search, merged:>=DATE, labels)
#   10 pr checks   11 pr merge   12 pr edit/comment/diff   13 repo view/set-default   14 passthrough
#   15 repository resolution, refusals   16 scripts/gh-transport.sh   17 lib/config.sh seam (real-gh guard)
#   19 slug/ref hardening, '@' bodies, probe, risk tier of lib/gh-shim/gh, the in-repo list-call pin
#   18 the three suite scans list plugins/*/lib/gh-shim/*
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in
# MAXINE_AGENTS_SHADOW_LIST; the EXIT trap removes exactly those. The list is a
# file outside $tmp because the libs may run before $tmp exists. Set after
# the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars; exported so a
# child that sources a lib appends to the same file.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
. "$script_dir/lib/no-gh-path.sh"
# hermetic-git.sh pins MAXINE_AGENTS_GH_TRANSPORT=native for every check; this one sets its own per case
unset MAXINE_AGENTS_GH_TRANSPORT

gh_bin="$plugin_root/lib/gh-shim/gh"
transport="$plugin_root/scripts/gh-transport.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-gh-rest.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
note() { echo "skip - $1"; }

orig_path="$PATH"
have_jq=0
command -v jq >/dev/null 2>&1 && have_jq=1
US=$(printf '\037')

# ---- the fake REAL gh ---------------------------------------------------------------------------
fake_bin="$tmp/real-bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/gh" <<'FAKEEOF'
#!/bin/bash
log="${FAKE_LOG:?}"
{ for a in "$@"; do printf '%s\n' "$a"; done; echo '--'; } >> "$log"
if [ "${1:-}" != api ]; then
    case "${1:-}" in
        --version) echo "gh version 0.0.0-fake"; exit 0 ;;
    esac
    echo "fake-gh passthrough: $*"
    exit "${FAKE_RC:-0}"
fi
shift
ep=""; method=""; jq=""; slurp=0; state=""; hasfield=0; page=""; paginate=0
while [ $# -gt 0 ]; do
    case "$1" in
        -X|--method) method="$2"; shift 2 ;;
        -f|-F|--field|--raw-field)
            hasfield=1
            case "$2" in
                state=*) state="${2#state=}" ;;
                page=*) page="${2#page=}" ;;
            esac
            shift 2 ;;
        --paginate) paginate=1; shift ;;
        -H|--header|--hostname|--input|--cache|-t|--template|-p|--preview) shift 2 ;;
        --jq|-q) jq="$2"; shift 2 ;;
        --slurp) slurp=1; shift ;;
        -*) shift ;;
        *) [ -n "$ep" ] || ep="$1"; shift ;;
    esac
done
if [ "$slurp" = 1 ] && [ -n "$jq" ]; then
    echo 'the `--slurp` option is not supported with `--jq` or `--template`' >&2
    exit 1
fi
if [ "$paginate" = 1 ]; then
    # the target host: --paginate follows a numeric-ID Link URL, which its proxy refuses
    echo 'gh: Numeric-ID repository paths (repositories/{id}/...) are not supported through this proxy. Use repos/{owner}/{repo}/... endpoints instead. (HTTP 403)' >&2
    exit 1
fi
if [ "$ep" = graphql ]; then
    case "${FAKE_GRAPHQL:-ok}" in
        ok) echo '{"data":{"viewer":{"login":"x"}}}'; exit 0 ;;
        blocked) echo 'HTTP 403: GitHub GraphQL is not available from Claude Code sessions; use the REST API (gh api repos/{owner}/{repo}/...)' >&2; exit 1 ;;
        offline) echo 'error connecting to api.github.com' >&2; exit 1 ;;
    esac
fi
if [ -z "$method" ]; then
    if [ "$hasfield" = 1 ]; then method=POST; else method=GET; fi
fi
if [ -n "${FAKE_STATUS:-}" ]; then
    case "$method $ep" in
        ${FAKE_STATUS_MATCH:-*})
            case "$FAKE_STATUS" in
                405) msg="Pull Request is not mergeable" ;;
                422) msg="Validation Failed" ;;
                404) msg="Not Found" ;;
                *) msg="fake failure" ;;
            esac
            msg="${FAKE_MSG:-$msg}"
            printf '{"message":"%s"}\n' "$msg"
            echo "gh: $msg (HTTP $FAKE_STATUS)" >&2
            exit 1 ;;
    esac
fi
name=$(printf '%s' "$ep" | tr '/?' '__')
dir="${FAKE_DIR:-/nonexistent}"
file=""
case "$page" in
    ''|1) suffix="" ;;
    *) suffix=".page-$page" ;;
esac
for c in "${method}_${name}${state:+.state-$state}${suffix}.json" "${method}_${name}${suffix}.json" "${name}${state:+.state-$state}${suffix}.json" "${name}${suffix}.json"; do
    if [ -f "$dir/$c" ]; then file="$dir/$c"; break; fi
done
# FAKE_ENDLESS: a server that answers every page with page 1 (the 100-page cap case)
if [ -z "$file" ] && [ -n "${FAKE_ENDLESS:-}" ] && [ -n "$suffix" ]; then
    for c in "${method}_${name}.json" "${name}.json"; do
        if [ -f "$dir/$c" ]; then file="$dir/$c"; break; fi
    done
fi
# FAKE_FAIL_PAGE=N: the call for page N fails (a walk that dies half way)
if [ -n "${FAKE_FAIL_PAGE:-}" ] && [ "${page:-1}" = "$FAKE_FAIL_PAGE" ]; then
    echo '{"message":"Server Error"}'
    echo "gh: Server Error (HTTP 500)" >&2
    exit 1
fi
if [ -n "$jq" ] && command -v jq >/dev/null 2>&1; then
    if [ -n "$file" ]; then jq -r -c "$jq" < "$file"; else echo "[]" | jq -r -c "$jq"; fi
    exit $?
fi
if [ -n "$jq" ]; then
    # no system jq: canned answers for the programs bin/gh sends, enough for the call-count and
    # -F page=N legs (the projection legs skip). The fixtures are written for these seds.
    case "$jq" in
        *' as $p | '*)
            # the page sentinel "<raw rows> <projected rows>", counted from the fixture
            raw=0; proj=0
            if [ -n "$file" ]; then
                case "$ep" in
                    */issues)
                        raw=$(grep -o '{"number":[0-9]*,"title"' "$file" | wc -l | tr -d ' ')
                        prs=$(grep -o '"pull_request"' "$file" | wc -l | tr -d ' ')
                        proj=$((raw - prs)) ;;
                    */labels)
                        raw=$(grep -o '{"name":"[^"]*","color"' "$file" | wc -l | tr -d ' ')
                        proj=$raw ;;
                    */check-runs)
                        raw=$(grep -o '{"name":"[^"]*","status"' "$file" | wc -l | tr -d ' ')
                        proj=$raw ;;
                esac
            fi
            echo "$raw $proj" ;;
        '.default_branch')
            [ -z "$file" ] || sed -n 's/.*"default_branch":"\([^"]*\)".*/\1/p' "$file"
            exit 0 ;;
        '.html_url')
            [ -z "$file" ] || sed -n 's/.*"html_url":"\([^"]*\)".*/\1/p' "$file" | sed -n 1p
            exit 0 ;;
        '.html_url, .number')
            if [ -n "$file" ]; then
                sed -n 's/.*"html_url":"\([^"]*\)".*/\1/p' "$file" | sed -n 1p
                sed -n 's/.*"number":\([0-9]*\).*/\1/p' "$file" | sed -n 1p
            fi
            exit 0 ;;
        '.[0].number // empty')
            [ -z "$file" ] || sed -n 's/^\[{"number":\([0-9]*\).*/\1/p' "$file" | sed -n 1p
            exit 0 ;;
        '.head.sha')
            [ -z "$file" ] || sed -n 's/.*"head":{[^}]*"sha":"\([^"]*\)".*/\1/p' "$file" | sed -n 1p
            exit 0 ;;
        '.head.ref, .base.ref, (.head.repo.full_name // "")')
            if [ -n "$file" ]; then
                sed -n 's/.*"head":{"ref":"\([^"]*\)".*/\1/p' "$file" | sed -n 1p
                sed -n 's/.*"base":{"ref":"\([^"]*\)".*/\1/p' "$file" | sed -n 1p
                sed -n 's/.*"repo":{"full_name":"\([^"]*\)".*/\1/p' "$file" | sed -n 1p
            fi
            exit 0 ;;
    esac
fi
if [ -n "$file" ]; then cat "$file"; else echo '[]'; fi
exit 0
FAKEEOF
chmod +x "$fake_bin/gh"

fake_log="$tmp/fake.log"
fake_dir="$tmp/fx"
export FAKE_LOG="$fake_log" FAKE_DIR="$fake_dir"

fx_reset() { rm -rf "${fake_dir:?}"; mkdir -p "$fake_dir"; }
fx() { cat > "$fake_dir/$1"; }

# ---- the fixture repo: origin = https://github.com/o/r.git ---------------------------------------
repo="$tmp/repo"
git init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name "Devloop Test"
: > "$repo/.keep"
git -C "$repo" add .keep
git -C "$repo" commit -q -m "fixture: initial commit"
git -C "$repo" branch -M main
git -C "$repo" remote add origin https://github.com/o/r.git
git -C "$repo" checkout -q -b feature-x
marker="$repo/.git/maxine-agents/gh-transport-rest"

# ---- helpers ------------------------------------------------------------------------------------
slurp_seen=0
paginate_seen=0
# run <gh args...> -- bin/gh in the fixture repo, real gh = the fake; rc, $tmp/out, $tmp/err.
# MAXINE_AGENTS_GH_TRANSPORT is rest unless RUN_TRANSPORT says otherwise (RUN_TRANSPORT=unset: not set)
run() {
    : > "$fake_log"
    (
        cd "$repo" || exit 1
        PATH="$fake_bin:$orig_path"
        if [ "${RUN_TRANSPORT-rest}" = unset ]; then
            unset MAXINE_AGENTS_GH_TRANSPORT
        else
            MAXINE_AGENTS_GH_TRANSPORT="${RUN_TRANSPORT-rest}"
            export MAXINE_AGENTS_GH_TRANSPORT
        fi
        exec "$gh_bin" "$@"
    ) > "$tmp/out" 2> "$tmp/err" < /dev/null
    rc=$?
    if grep -qx -e '--slurp' "$fake_log" 2>/dev/null; then slurp_seen=1; fi
    if grep -qx -e '--paginate' "$fake_log" 2>/dev/null; then paginate_seen=1; fi
}
J() {
    local o="" a first=1
    for a in "$@"; do
        if [ "$first" -eq 1 ]; then o="$a"; first=0; else o="$o$US$a"; fi
    done
    printf '%s' "$o"
}
ncalls() { grep -c -x -e '--' "$fake_log" 2>/dev/null; }
# call_line <n> -- the n-th logged call, args joined by US
call_line() {
    local l
    l=$(awk -v n="$1" -v us="$US" '
        BEGIN { c = 1; first = 1; line = "" }
        $0 == "--" { if (c == n) { print line; exit } c++; line = ""; first = 1; next }
        { if (first) { line = $0; first = 0 } else { line = line us $0 } }' "$fake_log")
    # a paged read puts the closing ")" of its jq program on a line of its own (so a "# comment" in
    # the caller's expression cannot swallow it): fold that back for the argv assertions
    case "$l" in *"$US)") l="${l%"$US)"})" ;; esac
    printf '%s\n' "$l"
}
show() { printf '%s' "$1" | tr "$US" ' '; }
# assert_call <n> <desc> <exact J string>
assert_call() {
    local got
    got=$(call_line "$1")
    if [ "$got" = "$3" ]; then report "$2" 0; else
        report "$2" 1
        echo "   want: $(show "$3")" >&2
        echo "   got:  $(show "$got")" >&2
    fi
}
# assert_jqcall <n> <desc> <J prefix through --jq> <suffix of the expression>
assert_jqcall() {
    local got
    got=$(call_line "$1")
    case "$got" in
        "$3$US"*"$4") report "$2" 0 ;;
        *)
            report "$2" 1
            echo "   want: $(show "$3") <expr> ...$4" >&2
            echo "   got:  $(show "$got")" >&2 ;;
    esac
}
assert_calls() {
    local n
    n=$(ncalls)
    if [ "$n" = "$2" ]; then report "$1" 0; else report "$1 ($n calls, want $2)" 1; fi
}
assert_rc() { if [ "$rc" = "$2" ]; then report "$1" 0; else report "$1 (rc $rc, want $2)" 1; fi; }
assert_out() {
    local got
    got=$(cat "$tmp/out")
    if [ "$got" = "$2" ]; then report "$1" 0; else
        report "$1" 1
        echo "   want: $2" >&2
        echo "   got:  $got" >&2
    fi
}
# jq legs: only where a system jq can evaluate the fake's --jq
assert_out_jq() {
    if [ "$have_jq" -eq 1 ]; then assert_out "$1" "$2"; else note "$1 (no system jq)"; fi
}
assert_err_has() {
    if grep -qF -e "$2" "$tmp/err"; then report "$1" 0; else report "$1" 1; echo "   stderr: $(cat "$tmp/err")" >&2; fi
}

# ===== 1. no real gh; native =========================================================================
run_nogh() {
    ( cd "$repo" && MAXINE_AGENTS_GH_TRANSPORT=rest PATH="$MAXINE_AGENTS_PATH_SANS_GH" "$gh_bin" "$@" ) > "$tmp/out" 2> "$tmp/err" < /dev/null
    rc=$?
}
run_nogh issue list
assert_rc "1 no real gh: exit 127" 127
assert_err_has "1 no real gh: the stderr line" "gh-rest: no real gh on PATH"
fx_reset
RUN_TRANSPORT=native run --version
assert_rc "1 native --version: exit 0" 0
assert_call 1 "1 native --version: execs the real gh unchanged" "--version"
RUN_TRANSPORT=native run issue list -R o/r
assert_call 1 "1 native: even a translatable command is a plain exec" "$(J issue list -R o/r)"

# ===== 1b. when it translates: rest always, native never, unset/auto = lib/config.sh's decision =====
# (the safety net: a bin/ that reaches PATH some other way never takes over a gh that works)
rm -f "$marker"
rm -f "$repo/.claude/maxine-agents.json"
RUN_TRANSPORT="unset" run issue close 12 -R o/r
assert_call 1 "1b unset, no marker, no config: the real gh, argv unchanged" "$(J issue close 12 -R o/r)"
RUN_TRANSPORT=auto run issue close 12 -R o/r
assert_call 1 "1b auto, no marker, no config: the real gh, argv unchanged" "$(J issue close 12 -R o/r)"
RUN_TRANSPORT=rest run issue close 12 -R o/r
assert_call 1 "1b rest: translated whatever the marker says" "$(J api repos/o/r/issues/12 -X PATCH -f state=closed)"
mkdir -p "$repo/.git/maxine-agents"
: > "$marker"
RUN_TRANSPORT="unset" run issue close 12 -R o/r
assert_call 1 "1b unset with the marker: translated" "$(J api repos/o/r/issues/12 -X PATCH -f state=closed)"
RUN_TRANSPORT=auto run issue close 12 -R o/r
assert_call 1 "1b auto with the marker: translated" "$(J api repos/o/r/issues/12 -X PATCH -f state=closed)"
RUN_TRANSPORT=native run issue close 12 -R o/r
assert_call 1 "1b native beats the marker" "$(J issue close 12 -R o/r)"
rm -f "$marker"
mkdir -p "$repo/.claude"
printf '{"gh":{"transport":"rest"}}\n' > "$repo/.claude/maxine-agents.json"
RUN_TRANSPORT="unset" run issue close 12 -R o/r
assert_call 1 "1b unset with gh.transport=rest in the repo config: translated" "$(J api repos/o/r/issues/12 -X PATCH -f state=closed)"
rm -f "$repo/.claude/maxine-agents.json"

# ===== 2. issue list =================================================================================
fx_reset
fx GET_repos_o_r_issues.json <<'EOF'
[
 {"number":1,"title":"One","body":"b1","state":"open","html_url":"https://github.com/o/r/issues/1","user":{"login":"u"},"labels":[{"name":"id:A","color":"ededed"},{"name":"state:backlog","color":"ededed"}]},
 {"number":2,"title":"Two","body":"b2","state":"open","html_url":"https://github.com/o/r/issues/2","user":{"login":"u"},"labels":[{"name":"id:B"},{"name":"state:backlog"}]},
 {"number":3,"title":"A PR","state":"open","html_url":"https://github.com/o/r/pull/3","pull_request":{"url":"x"},"labels":[{"name":"id:PR"}]}
]
EOF
run issue list -R o/r --label state:backlog --state open --limit 500 --json labels --jq '.[] | [.labels[].name] | join(",")'
assert_rc "2 issue list: exit 0" 0
assert_calls "2 issue list: ONE gh call" 1
assert_jqcall 1 "2 issue list: GET, labels/state fields, per_page + page (no --paginate, no --slurp), the user expr last" \
    "$(J api repos/o/r/issues -X GET -f labels=state:backlog -f state=open -F per_page=100 -F page=1 --jq)" \
    ' | .[0:500] | .[] | [.labels[].name] | join(","))'
assert_out_jq "2 issue list: the two issues, not the PR" "id:A,state:backlog
id:B,state:backlog"
got=$(call_line 1)
case "$got" in *"select(.pull_request == null)"*) r=0 ;; *) r=1 ;; esac
report "2 issue list: the projection drops pull requests" $r
run issue list -R o/r --label a --label b --state all --limit 100 --json number --jq '.[].number'
assert_jqcall 1 "2 issue list: two --label join with a comma; --state all; limit 100" \
    "$(J api repos/o/r/issues -X GET -f labels=a,b -f state=all -F per_page=100 -F page=1 --jq)" \
    ' | .[0:100] | .[].number)'
assert_out_jq "2 issue list: numbers" "1
2"
run issue list -R o/r --label id:A --state all --limit 1 --json number --jq '.[0].number // empty'
assert_jqcall 1 "2 issue list: --limit 1 caps with .[0:1] before the user expr" \
    "$(J api repos/o/r/issues -X GET -f labels=id:A -f state=all -F per_page=100 -F page=1 --jq)" \
    ' | .[0:1] | .[0].number // empty)'
assert_out_jq "2 issue list: --limit 1 first number" "1"
run issue list -R o/r --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in *"$US--jq$US"*'| .[0:30] | .[].number)') r=0 ;; *) r=1 ;; esac
report "2 issue list: the default limit is 30" $r
case "$got" in *"-f${US}state=open"*) r=0 ;; *) r=1 ;; esac
report "2 issue list: the default state is open" $r

# ===== 2b. paged list reads (no --paginate: the target host refuses its numeric-ID Link URLs) =========
# gen_issues <from> <to> [pr-upto] -- a JSON array of issues numbered from..to; numbers <= pr-upto are PRs
gen_issues() {
    local i="$1" to="$2" prupto="${3:-0}" out="" sep="" row
    while [ "$i" -le "$to" ]; do
        if [ "$i" -le "$prupto" ]; then
            row="{\"number\":$i,\"title\":\"PR $i\",\"state\":\"open\",\"html_url\":\"u$i\",\"pull_request\":{\"url\":\"x\"},\"labels\":[]}"
        else
            row="{\"number\":$i,\"title\":\"I $i\",\"state\":\"open\",\"html_url\":\"u$i\",\"labels\":[{\"name\":\"x\"}]}"
        fi
        out="$out$sep$row"
        sep=","
        i=$((i + 1))
    done
    printf '[%s]\n' "$out"
}
gen_labels() {
    local i="$1" to="$2" out="" sep=""
    while [ "$i" -le "$to" ]; do
        out="$out$sep{\"name\":\"$i\",\"color\":\"ededed\"}"
        sep=","
        i=$((i + 1))
    done
    printf '[%s]\n' "$out"
}
nums() { awk -v a="$1" -v b="$2" 'BEGIN { for (i = a; i <= b; i++) print i }'; }
{
    # (without a system jq the fake canns the page sentinel from the fixture, so the call counts and
    # -F page=N legs still run; the output legs are assert_out_jq)
    fx_reset
    gen_issues 1 100 > "$fake_dir/GET_repos_o_r_issues.json"
    gen_issues 101 150 > "$fake_dir/GET_repos_o_r_issues.page-2.json"
    run issue list -R o/r --state all --limit 1000 --json number --jq '.[].number'
    assert_out_jq "2b (a) two pages are joined: 150 rows, in order" "$(nums 1 150)"
    assert_calls "2b (a)/(b) a short second page stops the walk: exactly two calls" 2
    assert_jqcall 2 "2b (a) page 2 is -F page=2 on the same repos/o/r path (no --paginate)" \
        "$(J api repos/o/r/issues -X GET -f state=all -F per_page=100 -F page=2 --jq)" ' | .[0:900] | .[].number)'
    run issue list -R o/r --state all --limit 120 --json number --jq '.[].number'
    assert_out_jq "2b (c) --limit 120 over 150 available rows: exactly 120 rows" "$(nums 1 120)"
    assert_calls "2b (c) --limit 120: two calls" 2
    assert_jqcall 2 "2b (c) the last page is capped with the REMAINING count (.[0:20])" \
        "$(J api repos/o/r/issues -X GET -f state=all -F per_page=100 -F page=2 --jq)" ' | .[0:20] | .[].number)'
    run issue list -R o/r --state all --limit 5 --json number --jq '.[].number'
    assert_out_jq "2b (d) --limit 5 on a full first page: 5 rows" "$(nums 1 5)"
    assert_calls "2b (d) --limit 5 on a full first page: ONE api call" 1
    gen_issues 1 12 > "$fake_dir/GET_repos_o_r_issues.json"
    rm -f "$fake_dir/GET_repos_o_r_issues.page-2.json"
    run issue list -R o/r --state all --limit 5 --json number --jq '.[].number'
    assert_out_jq "2b (d) --limit 5 with one short page: 5 rows" "$(nums 1 5)"
    assert_calls "2b (d) --limit 5 with one short page: ONE api call" 1
    run issue list -R o/r --state all --limit 1000 --json number --jq '.[].number'
    assert_out_jq "2b a short first page: all 12 rows" "$(nums 1 12)"
    assert_calls "2b a short first page: ONE api call" 1
    gen_issues 1 100 > "$fake_dir/GET_repos_o_r_issues.json"
    run issue list -R o/r --state all --limit 1000 --json number --jq '.[].number'
    assert_out_jq "2b exactly 100 rows: the 100, then an empty page 2 ends the walk" "$(nums 1 100)"
    assert_calls "2b exactly 100 rows: two calls" 2
    # I2: --limit counts PROJECTED rows; PRs crowding a page just fetch the next one
    gen_issues 1 100 60 > "$fake_dir/GET_repos_o_r_issues.json"
    gen_issues 101 130 > "$fake_dir/GET_repos_o_r_issues.page-2.json"
    run issue list -R o/r --state all --limit 50 --json number --jq '.[].number'
    assert_out_jq "2b/I2 PRs crowding page 1 (60 of 100): 40 issues there, 10 more from page 2 = --limit 50" "$(nums 61 110)"
    assert_calls "2b/I2 the next page is fetched when the projected rows are below --limit" 2
    run issue list -R o/r --state all --limit 100 --json number --jq '.[].number'
    assert_out_jq "2b/I2 --limit 100 with 70 issues in all: 70 rows, not the 40 of page 1" "$(nums 61 130)"
    run issue list -R o/r --state all --limit 30 --json number --jq '.[].number'
    assert_out_jq "2b/I2 --limit 30 is met inside page 1 (40 issues there): 30 rows" "$(nums 61 90)"
    assert_calls "2b/I2 --limit 30: ONE call" 1
    # label list pages the same way
    fx_reset
    gen_labels 1 100 > "$fake_dir/GET_repos_o_r_labels.json"
    gen_labels 101 130 > "$fake_dir/GET_repos_o_r_labels.page-2.json"
    run label list -R o/r --limit 200 --json name --jq '.[].name'
    assert_out_jq "2b label list: 130 labels over two pages" "$(nums 1 130)"
    # pr checks pages its two reads
    sha2=feed000000000000000000000000000000000000
    fx_reset
    fx GET_repos_o_r_pulls_41.json <<EOF
{"number":41,"state":"open","merged_at":null,"head":{"ref":"feat/x","sha":"$sha2"},"base":{"ref":"main"}}
EOF
    fx "GET_repos_o_r_commits_${sha2}_check-runs.json" <<'EOF'
{"total_count":2,"check_runs":[{"name":"a","status":"completed","conclusion":"success"},{"name":"b","status":"completed","conclusion":"failure"}]}
EOF
    fx "GET_repos_o_r_commits_${sha2}_status.json" <<'EOF'
{"state":"success","statuses":[]}
EOF
    run pr checks 41 -R o/r --json name,bucket --jq '.[] | .bucket + " " + .name'
    assert_out_jq "2b pr checks: the short pages end the walks" "pass a
fail b"
    assert_calls "2b pr checks: the PR, the check runs, the statuses = three calls" 3
}

# ===== 3. issue view ================================================================================
fx_reset
fx GET_repos_o_r_issues_12.json <<'EOF'
{"number":12,"title":"T12","body":"hello body","state":"open","html_url":"https://github.com/o/r/issues/12","user":{"login":"u"},"labels":[{"name":"a"},{"name":"b"}]}
EOF
run issue view 12 -R o/r --json body --jq .body
assert_calls "3 issue view: ONE gh call" 1
assert_jqcall 1 "3 issue view: GET issues/12 with the projection and the user expr" \
    "$(J api repos/o/r/issues/12 --jq)" ' | .body'
assert_out_jq "3 issue view: the body" "hello body"
run issue view 12 -R o/r --json labels --jq '[.labels[].name] | join(",")'
assert_out_jq "3 issue view: the label names" "a,b"
run issue view https://github.com/o/r/issues/12 -R o/r --json title --jq .title
assert_out_jq "3 issue view: an issue URL resolves to its number" "T12"
run issue view '#12' -R o/r --json title --jq .title
assert_out_jq "3 issue view: #12" "T12"
run issue view 12 -R o/r --json state --jq .state
assert_out_jq "3 issue view: state is upper-case" "OPEN"
run issue view -R o/r
assert_rc "3 issue view: no number is refused" 2

# ===== 4. issue create ==============================================================================
fx_reset
fx POST_repos_o_r_issues.json <<'EOF'
{"html_url":"https://github.com/o/r/issues/77","number":77}
EOF
run issue create -R o/r --title T --body B --label a,b
assert_rc "4 issue create: exit 0" 0
assert_calls "4 issue create: ONE gh call" 1
assert_call 1 "4 issue create: POST title/body/labels[], prints html_url" \
    "$(J api repos/o/r/issues -X POST -f title=T -f body=B -f 'labels[]=a' -f 'labels[]=b' --jq .html_url)"
assert_out_jq "4 issue create: prints the URL (its trailing number is what kanban-issues-lib parses)" "https://github.com/o/r/issues/77"
printf 'body from file\n' > "$tmp/body.md"
run issue create -R o/r --title T --body-file "$tmp/body.md"
assert_call 1 "4 issue create: --body-file reads the file (gh api -F body=@file)" \
    "$(J api repos/o/r/issues -X POST -f title=T -F "body=@$tmp/body.md" --jq .html_url)"
run issue create -R o/r --body B
assert_rc "4 issue create: --title is required" 2

# ===== 5. issue edit / close / reopen / comment =====================================================
fx_reset
run issue edit 12 -R o/r --body B
assert_call 1 "5 issue edit --body: PATCH body" "$(J api repos/o/r/issues/12 -X PATCH -f body=B)"
assert_out "5 issue edit prints the issue URL" "https://github.com/o/r/issues/12"
run issue edit 12 -R o/r --title T
assert_call 1 "5 issue edit --title: PATCH title" "$(J api repos/o/r/issues/12 -X PATCH -f title=T)"
run issue edit 12 -R o/r --title T --body B
assert_calls "5 issue edit --title --body: one PATCH" 1
assert_call 1 "5 issue edit --title --body" "$(J api repos/o/r/issues/12 -X PATCH -f title=T -f body=B)"
run issue edit 12 -R o/r --add-label x --add-label y
assert_calls "5 issue edit --add-label: one POST" 1
assert_call 1 "5 issue edit --add-label x --add-label y" "$(J api repos/o/r/issues/12/labels -X POST -f 'labels[]=x' -f 'labels[]=y')"
run issue edit 12 -R o/r --remove-label x
assert_call 1 "5 issue edit --remove-label: DELETE the label" "$(J api repos/o/r/issues/12/labels/x -X DELETE)"
FAKE_STATUS=404 FAKE_MSG='Label does not exist' FAKE_STATUS_MATCH='DELETE *' run issue edit 12 -R o/r --remove-label x
assert_rc "5 issue edit --remove-label: GitHub's 'Label does not exist' 404 (label not on the issue) is swallowed" 0
FAKE_STATUS=404 FAKE_STATUS_MATCH='DELETE *' run issue edit 12 -R o/r --remove-label x
assert_rc "5 issue edit --remove-label: any other 404 (vanished issue, invisible repo) fails like the native gh" 1
assert_err_has "5 issue edit --remove-label: the other 404's message passes through" "Not Found"
FAKE_STATUS=404 FAKE_MSG='Label does not exist' FAKE_STATUS_MATCH='DELETE *' run pr edit 41 -R o/r --remove-label x
assert_rc "5 pr edit --remove-label: the same narrow swallow" 0
FAKE_STATUS=404 FAKE_STATUS_MATCH='DELETE *' run pr edit 41 -R o/r --remove-label x
assert_rc "5 pr edit --remove-label: any other 404 fails" 1
run issue edit 12 -R o/r --remove-label .
assert_rc "5 issue edit --remove-label '.': REFUSED (labels/. and labels/%2E both canonicalize to the whole collection on the target host): exit 2" 2
assert_calls "5 issue edit --remove-label '.': no api call" 0
assert_err_has "5 issue edit --remove-label '.': says why" "bad path segment '.'"
run issue edit 12 -R o/r --remove-label ..
assert_rc "5 issue edit --remove-label '..': refused too" 2
assert_calls "5 issue edit --remove-label '..': no api call" 0
run pr edit 41 -R o/r --remove-label .
assert_rc "5 pr edit --remove-label '.': refused" 2
assert_calls "5 pr edit --remove-label '.': no api call" 0
FAKE_STATUS=422 FAKE_STATUS_MATCH='POST repos/o/r/labels' run label create . -R o/r --color ededed --force
assert_rc "5 label create --force on a 422 with the name '.': the PATCH path segment is refused" 2
assert_calls "5 label create '.': the POST only, no PATCH" 1
FAKE_STATUS=500 FAKE_STATUS_MATCH='DELETE *' run issue edit 12 -R o/r --remove-label x
assert_rc "5 issue edit --remove-label: any other failure is not" 1
run issue edit 12 -R o/r --add-label state:review --remove-label state:in-progress --remove-label gate:g
assert_calls "5 issue edit: add then one DELETE per removed label" 3
assert_call 1 "5 issue edit: the add first (a card is never stateless)" "$(J api repos/o/r/issues/12/labels -X POST -f 'labels[]=state:review')"
assert_call 2 "5 issue edit: first removal, ':' stays literal" "$(J api repos/o/r/issues/12/labels/state:in-progress -X DELETE)"
run issue edit 12 -R o/r --remove-label 'origin:o/r'
assert_call 1 "5 issue edit: a '/' in a label name is percent-encoded" "$(J api 'repos/o/r/issues/12/labels/origin:o%2Fr' -X DELETE)"
run issue close 12 -R o/r
assert_call 1 "5 issue close: PATCH state=closed" "$(J api repos/o/r/issues/12 -X PATCH -f state=closed)"
run issue reopen 12 -R o/r
assert_call 1 "5 issue reopen: PATCH state=open" "$(J api repos/o/r/issues/12 -X PATCH -f state=open)"
run issue comment 12 -R o/r --body-file "$tmp/body.md"
assert_call 1 "5 issue comment --body-file: POST -F body=@F" "$(J api repos/o/r/issues/12/comments -X POST -F "body=@$tmp/body.md")"
run issue comment 12 -R o/r --body B
assert_call 1 "5 issue comment --body: POST -f body=B" "$(J api repos/o/r/issues/12/comments -X POST -f body=B)"

# ===== 6. label ====================================================================================
fx_reset
fx GET_repos_o_r_labels.json <<'EOF'
[{"name":"state:backlog","color":"ededed","node_id":"L1"},{"name":"id:A","color":"ededed","node_id":"L2"}]
EOF
run label create NAME -R o/r --color ededed --force
assert_rc "6 label create: exit 0" 0
assert_call 1 "6 label create: POST name+color" "$(J api repos/o/r/labels -X POST -f name=NAME -f color=ededed)"
FAKE_STATUS=422 FAKE_STATUS_MATCH='POST repos/o/r/labels' run label create NAME -R o/r --color ededed --force
assert_rc "6 label create --force: a 422 (exists) updates and exits 0" 0
assert_calls "6 label create --force on a 422: POST then PATCH" 2
assert_call 2 "6 label create --force: PATCH the existing label" "$(J api repos/o/r/labels/NAME -X PATCH -f color=ededed)"
FAKE_STATUS=422 FAKE_STATUS_MATCH='POST repos/o/r/labels' run label create NAME -R o/r --color ededed
assert_rc "6 label create without --force: a 422 is an error" 1
assert_calls "6 label create without --force: no PATCH" 1
FAKE_STATUS=422 FAKE_STATUS_MATCH='POST repos/o/r/labels' run label create 'origin:o/r' -R o/r --color '#ededed' --force
assert_call 2 "6 label create: the '#' of a color is dropped, '/' in the name is encoded in the PATCH path" "$(J api 'repos/o/r/labels/origin:o%2Fr' -X PATCH -f color=ededed)"
run label list -R o/r --limit 200 --json name --jq '.[].name'
assert_calls "6 label list --limit 200 on a short page: ONE call" 1
assert_jqcall 1 "6 label list: GET labels, per_page + page, the cap, the user expr" \
    "$(J api repos/o/r/labels -X GET -F per_page=100 -F page=1 --jq)" ' | .[0:200] | .[].name)'
assert_out_jq "6 label list: the names" "state:backlog
id:A"

# Cases 7-11 feed one gh call's --jq output (a default branch, a PR number, a head sha, the branch
# names) into the next call: without a system jq the fake answers those few programs from the
# fixtures with sed; the projection legs are assert_out_jq.
# ===== 7. pr create ================================================================================
fx_reset
fx POST_repos_o_r_pulls.json <<'EOF'
{"html_url":"https://github.com/o/r/pull/99","number":99}
EOF
fx GET_repos_o_r.json <<'EOF'
{"name":"r","full_name":"o/r","default_branch":"trunk","has_issues":true,"owner":{"login":"o"},"private":false,"fork":false,"html_url":"https://github.com/o/r"}
EOF
run pr create -R o/r --title T --body B --head h --base main
assert_rc "7 pr create: exit 0" 0
assert_calls "7 pr create: ONE call when head and base are given" 1
assert_call 1 "7 pr create: POST pulls" "$(J api repos/o/r/pulls -X POST -f title=T -f body=B -f head=h -f base=main --jq '.html_url, .number')"
assert_out_jq "7 pr create: prints html_url only" "https://github.com/o/r/pull/99"
run pr create -R o/r --title T --body B
assert_calls "7 pr create without --base: one GET repo first" 2
assert_call 1 "7 pr create without --base: GET repos/o/r for the default branch" "$(J api repos/o/r --jq .default_branch)"
assert_jqcall 2 "7 pr create: base = the default branch, head = the current branch" \
    "$(J api repos/o/r/pulls -X POST -f title=T -f body=B -f head=feature-x -f base=trunk --jq)" ".number"
run pr create -R o/r --title T --body-file "$tmp/body.md" --head h --base main --draft
assert_call 1 "7 pr create: --body-file and --draft" "$(J api repos/o/r/pulls -X POST -f title=T -F "body=@$tmp/body.md" -f head=h -f base=main -F draft=true --jq '.html_url, .number')"
run pr create -R o/r --title T --body B --head h --base main --label x
assert_calls "7 pr create --label: the create, then one label POST" 2
assert_call 2 "7 pr create --label: POST issues/<n>/labels, n from the response" "$(J api repos/o/r/issues/99/labels -X POST -f 'labels[]=x')"
if [ "$have_jq" -eq 1 ]; then
    assert_out "7 pr create --label: still prints the URL" "https://github.com/o/r/pull/99"
fi

# ===== 8. pr view ==================================================================================
fx_reset
fx GET_repos_o_r_pulls_41.json <<'EOF'
{"number":41,"title":"PR41","body":"pb","state":"closed","merged_at":"2026-01-01T00:00:00Z","draft":false,"html_url":"https://github.com/o/r/pull/41","head":{"ref":"feat/x","sha":"cafe0000000000000000000000000000000000aa","repo":{"full_name":"o/r"}},"base":{"ref":"main"},"user":{"login":"u"},"labels":[{"name":"risk:M"}]}
EOF
fx GET_repos_o_r_pulls_42.json <<'EOF'
{"number":42,"state":"open","merged_at":null,"draft":true,"html_url":"https://github.com/o/r/pull/42","head":{"ref":"h42","sha":"beef"},"base":{"ref":"main"},"labels":[]}
EOF
fx GET_repos_o_r_pulls_43.json <<'EOF'
{"number":43,"state":"closed","merged_at":null,"html_url":"https://github.com/o/r/pull/43","head":{"ref":"h43","sha":"f00d"},"base":{"ref":"main"},"labels":[]}
EOF
run pr view 41 -R o/r --json state --jq .state
assert_calls "8 pr view N: ONE call" 1
assert_jqcall 1 "8 pr view 41: GET pulls/41" "$(J api repos/o/r/pulls/41 --jq)" ' | .state'
assert_out_jq "8 pr view: MERGED when merged_at is set" "MERGED"
run pr view 42 -R o/r --json state --jq .state
assert_out_jq "8 pr view: OPEN" "OPEN"
run pr view 43 -R o/r --json state --jq .state
assert_out_jq "8 pr view: CLOSED" "CLOSED"
run pr view 41 -R o/r --json headRefOid --jq .headRefOid
assert_out_jq "8 pr view: headRefOid is head.sha" "cafe0000000000000000000000000000000000aa"
run pr view 42 -R o/r --json isDraft,headRefName,baseRefName --jq '[.isDraft, .headRefName, .baseRefName] | join(",")'
assert_out_jq "8 pr view: isDraft, headRefName, baseRefName" "true,h42,main"
# by branch: open first, then any state, then the PR
fx GET_repos_o_r_pulls.state-open.json <<'EOF'
[]
EOF
fx GET_repos_o_r_pulls.state-all.json <<'EOF'
[{"number":41}]
EOF
run pr view some-branch -R o/r --json number --jq .number
assert_calls "8 pr view <branch>, no open PR: open lookup, any-state lookup, the PR" 3
assert_jqcall 1 "8 pr view <branch>: open lookup" "$(J api repos/o/r/pulls -X GET -f head=o:some-branch -f state=open -F per_page=1 --jq)" ".[0].number // empty"
assert_jqcall 2 "8 pr view <branch>: any-state lookup" "$(J api repos/o/r/pulls -X GET -f head=o:some-branch -f state=all -F per_page=1 --jq)" ".[0].number // empty"
assert_jqcall 3 "8 pr view <branch>: GET the PR" "$(J api repos/o/r/pulls/41 --jq)" " | .number"
assert_out_jq "8 pr view <branch>: the number" "41"
fx GET_repos_o_r_pulls.state-open.json <<'EOF'
[{"number":42}]
EOF
run pr view some-branch -R o/r --json number --jq .number
assert_calls "8 pr view <branch> with an open PR: two calls" 2
assert_out_jq "8 pr view <branch>: the open PR wins" "42"
fx GET_repos_o_r_pulls.state-open.json <<'EOF'
[]
EOF
fx GET_repos_o_r_pulls.state-all.json <<'EOF'
[]
EOF
run pr view some-branch -R o/r --json number --jq .number
assert_rc "8 pr view <branch>: no PR -> exit 1" 1
assert_err_has "8 pr view <branch>: the message" 'no pull requests found for branch "some-branch"'
assert_calls "8 pr view <branch>: no PR -> two lookups, no GET of a PR" 2
run pr view -R o/r --json number --jq .number
assert_jqcall 1 "8 pr view (no ref): the current branch is looked up" "$(J api repos/o/r/pulls -X GET -f head=o:feature-x -f state=open -F per_page=1 --jq)" ".[0].number // empty"

# ===== 9. pr list ==================================================================================
fx_reset
fx GET_repos_o_r_pulls.state-closed.json <<'EOF'
[
 {"number":10,"state":"closed","title":"LOOP5 first","body":"","merged_at":"2026-01-01T00:00:00Z","head":{"ref":"a","sha":"s1"},"base":{"ref":"main"},"labels":[{"name":"risk:M"}]},
 {"number":11,"state":"closed","title":"other","body":"mentions loop5 in the body","merged_at":null,"head":{"ref":"b","sha":"s2"},"base":{"ref":"main"},"labels":[]},
 {"number":12,"state":"closed","title":"third","body":null,"merged_at":"2026-02-02T00:00:00Z","head":{"ref":"c-LOOP9","sha":"s3"},"base":{"ref":"main"},"labels":[]}
]
EOF
fx GET_repos_o_r_pulls.state-open.json <<'EOF'
[{"number":13,"state":"open","title":"say \"hi\" \\ back","body":"b","merged_at":null,"head":{"ref":"d","sha":"s4"},"base":{"ref":"main"},"labels":[{"name":"risk:L"}]}]
EOF
fx GET_search_issues.json <<'EOF'
{"total_count":2,"items":[{"number":5,"state":"open","title":"LOOP5 one","pull_request":{"merged_at":null},"labels":[]},{"number":6,"state":"open","title":"LOOP5 two","pull_request":{"merged_at":null},"labels":[]}]}
EOF
run pr list -R o/r --state merged --json headRefName -q '.[].headRefName' -L 1000
assert_calls "9 pr list: ONE call" 1
assert_jqcall 1 "9 pr list --state merged: closed pulls, per_page + page (no --paginate)" \
    "$(J api repos/o/r/pulls -X GET -f state=closed -F per_page=100 -F page=1 --jq)" ' | .[0:1000] | .[].headRefName)'
got=$(call_line 1)
case "$got" in *"select(.merged_at != null)"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --state merged: the projection keeps merged ones" $r
assert_out_jq "9 pr list --state merged: merged head refs" "a
c-LOOP9"
run pr list -R o/r --state closed --json headRefName,mergedAt -q '.[] | select(.mergedAt == null) | .headRefName' -L 1000
got=$(call_line 1)
case "$got" in *"select(.merged_at == null)"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --state closed: the projection keeps unmerged ones" $r
assert_out_jq "9 pr list --state closed: the unmerged head ref" "b"
run pr list -R o/r --state open --json headRefName -q '.[].headRefName' -L 1000
assert_jqcall 1 "9 pr list --state open: state=open" \
    "$(J api repos/o/r/pulls -X GET -f state=open -F per_page=100 -F page=1 --jq)" ' | .[0:1000] | .[].headRefName)'
assert_out_jq "9 pr list --state open: open head refs" "d"
run pr list -R o/r --state open --head h --json number --jq '.[].number'
assert_jqcall 1 "9 pr list --head: -f head=o:h, default cap 30" \
    "$(J api repos/o/r/pulls -X GET -f state=open -f head=o:h -F per_page=100 -F page=1 --jq)" ' | .[0:30] | .[].number)'
# --search: qualifier-free text is served from the pulls list (the target host refuses search/issues)
run pr list -R o/r --search LOOP5 --state closed --json number --jq '.[].number'
assert_calls "9 pr list --search text: ONE call, the pulls list" 1
assert_jqcall 1 "9 pr list --search LOOP5 --state closed: pulls, state=closed, the text filter" \
    "$(J api repos/o/r/pulls -X GET -f state=closed -F per_page=100 -F page=1 --jq)" ' | .[0:30] | .[].number)'
got=$(call_line 1)
case "$got" in *'contains("loop5")'*'select(.merged_at == null)'*|*'select(.merged_at == null)'*'contains("loop5")'*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search text: a case-insensitive substring filter over title, body and head ref, plus the unmerged filter" $r
assert_out_jq "9 pr list --search LOOP5 --state closed: matches the unmerged PR whose body says loop5" "11"
run pr list -R o/r --search loop9 --state merged --json number --jq '.[].number'
assert_out_jq "9 pr list --search loop9 --state merged: matches the head ref (and the case differs)" "12"
run pr list -R o/r --search 'say "hi" \ back' --state open --json number --jq '.[].number'
assert_out_jq "9 pr list --search: a double quote and a backslash in the text are escaped for the jq literal" "13"
run pr list -R o/r --search 'LOOP5 first' --state merged --json number --jq '.[].number'
assert_out_jq "9 pr list --search: several words are one substring" "10"
run pr list -R o/r --state merged --search 'merged:>=2026-02-01' --limit 50 --json number --jq '.[].number'
assert_calls "9 pr list --search merged:>=DATE: ONE call, the pulls list" 1
assert_jqcall 1 "9 pr list --search merged:>=DATE --state merged: state=closed and merged_at >= DATE" \
    "$(J api repos/o/r/pulls -X GET -f state=closed -F per_page=100 -F page=1 --jq)" ' | .[0:50] | .[].number)'
got=$(call_line 1)
case "$got" in *'select(.merged_at != null and .merged_at >= "2026-02-01")'*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search merged:>=DATE: the merged_at >= DATE filter" $r
assert_out_jq "9 pr list --search merged:>=2026-02-01: only the PR merged on or after the date" "12"
run pr list -R o/r --state merged --search 'merged:>=2026-01-01 LOOP5' --json number --jq '.[].number'
assert_out_jq "9 pr list --search merged:>=DATE plus free text: both filters" "10"
run pr list -R o/r --state all --search 'merged:>=2026-01-01' --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in *"-f${US}state=closed"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search merged:>=DATE --state all: state=closed" $r
run pr list -R o/r --label risk:M --state merged --json number --jq '.[].number'
assert_out_jq "9 pr list --label: a filter on the PR's labels (no search API)" "10"
assert_calls "9 pr list --label: ONE call, the pulls list" 1
# anything else stays search/issues
run pr list -R o/r --search 'author:someone' --state open --json number --jq '.[].number'
assert_jqcall 1 "9 pr list --search author:x: search/issues, with the repo/is:pr/state qualifiers" \
    "$(J api search/issues -X GET -f 'q=repo:o/r is:pr is:open author:someone' -F per_page=100 -F page=1 --jq)" ' | .[0:30] | .[].number)'
got=$(call_line 1)
case "$got" in *"[.items[] |"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search author:x: the projection runs over .items" $r
assert_out_jq "9 pr list --search author:x: numbers" "5
6"
run pr list -R o/r --state open --search 'merged:>=2026-01-01' --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in "api${US}search/issues"*"q=repo:o/r is:pr is:open merged:>=2026-01-01"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search merged:>=DATE with --state open: search/issues (nothing in the pulls list says it)" $r
run pr list -R o/r --state closed --search 'LOOP5 label:x' --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in *"q=repo:o/r is:pr is:closed is:unmerged LOOP5 label:x"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search with a qualifier --state closed: is:closed is:unmerged and the text as given" $r
run pr list -R o/r --state all --search 'X head:y' --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in *"q=repo:o/r is:pr X head:y"*) r=0 ;; *) r=1 ;; esac
report "9 pr list --search with a qualifier --state all: no state qualifier" $r

# ===== 10. pr checks ===============================================================================
fx_reset
sha=cafe0000000000000000000000000000000000aa
fx GET_repos_o_r_pulls_41.json <<EOF
{"number":41,"state":"open","merged_at":null,"head":{"ref":"feat/x","sha":"$sha"},"base":{"ref":"main"}}
EOF
fx "GET_repos_o_r_commits_${sha}_check-runs.json" <<'EOF'
{"total_count":6,"check_runs":[
 {"name":"build","status":"completed","conclusion":"success","html_url":"u1","app":{"name":"GitHub Actions"}},
 {"name":"lint","status":"completed","conclusion":"failure"},
 {"name":"deploy","status":"in_progress","conclusion":null},
 {"name":"docs","status":"completed","conclusion":"cancelled"},
 {"name":"opt","status":"completed","conclusion":"skipped"},
 {"name":"nt","status":"completed","conclusion":"neutral"}]}
EOF
fx "GET_repos_o_r_commits_${sha}_status.json" <<'EOF'
{"state":"failure","statuses":[{"context":"ci/a","state":"success"},{"context":"ci/b","state":"pending"},{"context":"ci/c","state":"error"}]}
EOF
run pr checks 41 -R o/r --json name,bucket --jq '.[] | select(.bucket=="fail") | .name'
assert_rc "10 pr checks: exit 0" 0
assert_calls "10 pr checks: the PR (for the sha), the check runs, the statuses" 3
assert_call 1 "10 pr checks: GET the PR for its head sha" "$(J api repos/o/r/pulls/41 --jq .head.sha)"
assert_jqcall 2 "10 pr checks: GET the commit's check runs (per_page + page, no --paginate)" "$(J api "repos/o/r/commits/$sha/check-runs" -X GET -F per_page=100 -F page=1 --jq)" ' | .[] | select(.bucket=="fail") | .name)'
assert_jqcall 3 "10 pr checks: GET the commit's statuses (per_page + page, no --paginate)" "$(J api "repos/o/r/commits/$sha/status" -X GET -F per_page=100 -F page=1 --jq)" ' | .[] | select(.bucket=="fail") | .name)'
assert_out_jq "10 pr checks: the failing checks (a run and a status)" "lint
ci/c"
run pr checks 41 -R o/r --json bucket,name --jq '.[] | .bucket + " " + .name'
assert_out_jq "10 pr checks: every bucket" "pass build
fail lint
pending deploy
cancel docs
skipping opt
skipping nt
pass ci/a
pending ci/b
fail ci/c"
# LOOP214: no in-repo caller reads checks through `gh pr checks` (GraphQL) any more, and none pages with
# `--paginate` (gh follows a numeric-ID Link URL the cloud proxy refuses): scripts, hooks, lib and bin carry
# neither on an executable line (comment lines are skipped). bin/gh's own translation of `pr checks` above is a
# case label, not a command line.
bad=""
for f in "$plugin_root"/scripts/*.sh "$plugin_root"/hooks/* "$plugin_root"/lib/* "$plugin_root"/lib/gh-shim/*; do
    [ -f "$f" ] || continue
    case "$f" in *.md) continue ;; esac
    hit=$(grep -nE 'gh[[:space:]]+pr[[:space:]]+checks|--paginate' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
    [ -n "$hit" ] && bad="$bad ${f#"$plugin_root"/}:$(printf '%s' "$hit" | cut -d: -f1 | tr '\n' ',')"
done
[ -z "$bad" ]; report "10 pr checks: no executable gh pr checks or --paginate in plugins/maxine-agents scripts, hooks, lib or bin${bad:+ (found:$bad)}" $?
# the guard sees what it should: a sample is caught, a comment is not
printf '%s\n' '# gh pr checks 4' '  x=$(gh pr checks 4 --json name)' '  y=$(gh api --paginate repos/o/r/issues)' '  z=$(gh pr view 4)' > "$tmp/c10-probe.sh"
n=$(grep -nE 'gh[[:space:]]+pr[[:space:]]+checks|--paginate' "$tmp/c10-probe.sh" | grep -cvE '^[0-9]+:[[:space:]]*#')
[ "$n" = 2 ]; report "10 pr checks: the ban catches gh pr checks and --paginate lines and skips comments (got $n)" $?
# the queue and the guard read the checks over REST (devloop_pr_rest_checks)
for f in "$plugin_root/scripts/merge-queue.sh" "$plugin_root/hooks/guard-risk-tier.sh"; do
    m=$(grep -v '^[[:space:]]*#' "$f" | grep -c 'devloop_pr_rest_checks' || true)
    [ "$m" -ge 1 ]; report "10 pr checks: ${f##*/} reads the checks over REST (devloop_pr_rest_checks)" $?
done

# ===== 11. pr merge ================================================================================
fx_reset
fx GET_repos_o_r_pulls_41.json <<'EOF'
{"number":41,"state":"open","merged_at":null,"head":{"ref":"feat/x","sha":"cafe","repo":{"full_name":"o/r"}},"base":{"ref":"main"}}
EOF
fx PUT_repos_o_r_pulls_41_merge.json <<'EOF'
{"merged":true,"sha":"abc"}
EOF
run pr merge 41 -R o/r --squash --match-head-commit SHA
assert_rc "11 pr merge: exit 0" 0
assert_calls "11 pr merge N: ONE call" 1
assert_call 1 "11 pr merge: PUT merge_method + sha" "$(J api repos/o/r/pulls/41/merge -X PUT -f merge_method=squash -f sha=SHA)"
FAKE_STATUS=405 FAKE_STATUS_MATCH='PUT *' run pr merge 41 -R o/r --squash --match-head-commit SHA --delete-branch
assert_rc "11 pr merge: a 405 -> exit 1" 1
assert_err_has "11 pr merge: the 405 message on stderr" "Pull Request is not mergeable"
assert_calls "11 pr merge: a 405 -> no branch deletion (nothing after the PUT)" 1
run pr merge 41 -R o/r --merge --subject S --body B
assert_call 1 "11 pr merge --merge --subject --body" "$(J api repos/o/r/pulls/41/merge -X PUT -f merge_method=merge -f commit_title=S -f commit_message=B)"
run pr merge 41 -R o/r --rebase
assert_call 1 "11 pr merge --rebase" "$(J api repos/o/r/pulls/41/merge -X PUT -f merge_method=rebase)"
run pr merge 41 -R o/r
assert_rc "11 pr merge: a method is required" 2
run pr merge 41 -R o/r --squash --merge
assert_rc "11 pr merge: two methods are refused" 2
# --delete-branch: the remote ref (a 422 = already gone is swallowed), the local branch
git -C "$repo" branch feat/x main 2>/dev/null
run pr merge 41 -R o/r --squash --delete-branch
assert_rc "11 pr merge --delete-branch: exit 0" 0
assert_calls "11 pr merge --delete-branch: merge, read the branches, delete the ref" 3
assert_call 3 "11 pr merge --delete-branch: DELETE git/refs/heads/<head>" "$(J api repos/o/r/git/refs/heads/feat/x -X DELETE)"
if [ -z "$(git -C "$repo" branch --list feat/x)" ]; then r=0; else r=1; fi
report "11 pr merge --delete-branch: the local branch (not checked out) is deleted" $r
git -C "$repo" branch feat/x main 2>/dev/null
FAKE_STATUS=422 FAKE_STATUS_MATCH='DELETE *' run pr merge 41 -R o/r --squash --delete-branch
assert_rc "11 pr merge --delete-branch: a 422 on the ref delete is swallowed" 0
git -C "$repo" branch feat/x main 2>/dev/null
git -C "$repo" checkout -q feat/x
run pr merge 41 -R o/r --squash --delete-branch
cur=$(git -C "$repo" rev-parse --abbrev-ref HEAD)
if [ "$cur" = main ] && [ -z "$(git -C "$repo" branch --list feat/x)" ]; then r=0; else r=1; fi
report "11 pr merge --delete-branch: the checked-out head -> checkout base first, then delete (now on '$cur')" $r
git -C "$repo" checkout -q feature-x
# by branch name
fx GET_repos_o_r_pulls.state-open.json <<'EOF'
[{"number":41}]
EOF
run pr merge feat/x -R o/r --squash --match-head-commit SHA
assert_calls "11 pr merge <branch>: lookup, then the PUT" 2
assert_call 2 "11 pr merge <branch>: the resolved number is merged" "$(J api repos/o/r/pulls/41/merge -X PUT -f merge_method=squash -f sha=SHA)"
# cross-repo head: no remote delete
fx GET_repos_o_r_pulls_41.json <<'EOF'
{"number":41,"state":"open","merged_at":null,"head":{"ref":"feat/y","sha":"cafe","repo":{"full_name":"fork/r"}},"base":{"ref":"main"}}
EOF
run pr merge 41 -R o/r --squash --delete-branch
assert_calls "11 pr merge --delete-branch on a fork PR: no remote delete" 2

# ===== 12. pr edit / comment / diff =================================================================
fx_reset
run pr edit 41 -R o/r --add-label risk:M
assert_calls "12 pr edit --add-label: ONE call" 1
assert_call 1 "12 pr edit --add-label: POST issues/41/labels" "$(J api repos/o/r/issues/41/labels -X POST -f 'labels[]=risk:M')"
run pr edit 41 -R o/r --title T --body B
assert_call 1 "12 pr edit --title --body: PATCH pulls/41" "$(J api repos/o/r/pulls/41 -X PATCH -f title=T -f body=B)"
run pr edit 41 -R o/r --remove-label risk:M
assert_call 1 "12 pr edit --remove-label: DELETE" "$(J api repos/o/r/issues/41/labels/risk:M -X DELETE)"
run pr comment 41 -R o/r --body-file "$tmp/body.md"
assert_call 1 "12 pr comment --body-file: POST issues/41/comments -F body=@F" "$(J api repos/o/r/issues/41/comments -X POST -F "body=@$tmp/body.md")"
run pr comment 41 -R o/r --body B
assert_call 1 "12 pr comment --body" "$(J api repos/o/r/issues/41/comments -X POST -f body=B)"
run pr diff 41 -R o/r
assert_call 1 "12 pr diff: the diff media type" "$(J api repos/o/r/pulls/41 -H 'Accept: application/vnd.github.diff')"

# ===== 13. repo view / set-default ==================================================================
fx_reset
fx GET_repos_o_r.json <<'EOF'
{"name":"r","full_name":"o/r","default_branch":"trunk","has_issues":true,"owner":{"login":"o"},"private":false,"fork":false,"html_url":"https://github.com/o/r"}
EOF
run repo view o/r --json hasIssuesEnabled --jq .hasIssuesEnabled
assert_calls "13 repo view: ONE call" 1
assert_jqcall 1 "13 repo view o/r: GET repos/o/r" "$(J api repos/o/r --jq)" ' | .hasIssuesEnabled'
assert_out_jq "13 repo view: hasIssuesEnabled" "true"
run repo view o/r --json defaultBranchRef -q .defaultBranchRef.name
assert_out_jq "13 repo view: defaultBranchRef.name is default_branch" "trunk"
run repo view o/r --json nameWithOwner --jq .nameWithOwner
assert_out_jq "13 repo view: nameWithOwner is full_name" "o/r"
run repo view --json nameWithOwner --jq .nameWithOwner
assert_jqcall 1 "13 repo view (no slug): the origin remote's slug" "$(J api repos/o/r --jq)" ' | .nameWithOwner'
run repo set-default o/r
assert_rc "13 repo set-default: exit 0" 0
assert_calls "13 repo set-default: no gh call at all" 0
got=$(git -C "$repo" config --get remote.origin.gh-resolved)
[ "$got" = "o/r" ]; report "13 repo set-default: remote.origin.gh-resolved = o/r" $?
run repo set-default --view
assert_out "13 repo set-default --view: prints it" "o/r"
run repo set-default --unset
got=$(git -C "$repo" config --get remote.origin.gh-resolved 2>/dev/null || true)
[ -z "$got" ]; report "13 repo set-default --unset" $?
run repo set-default --view
assert_rc "13 repo set-default --view with none set: exit 0" 0
assert_err_has "13 repo set-default --view with none set: says so" "no default repository has been set"

# ===== 14. passthrough ==============================================================================
fx_reset
run api repos/o/r/issues -X GET -f state=open
assert_call 1 "14 passthrough: api" "$(J api repos/o/r/issues -X GET -f state=open)"
run auth status
assert_call 1 "14 passthrough: auth status" "$(J auth status)"
run --version
assert_call 1 "14 passthrough: --version" "$(J --version)"
run issue status -R o/r
assert_call 1 "14 passthrough: an unlisted issue subcommand" "$(J issue status -R o/r)"
run pr checkout 41
assert_call 1 "14 passthrough: an unlisted pr subcommand" "$(J pr checkout 41)"
run gist list
assert_call 1 "14 passthrough: an unrelated command" "$(J gist list)"
run issue list --help
assert_call 1 "14 passthrough: --help goes to the real gh" "$(J issue list --help)"
FAKE_RC=3 run auth status
assert_rc "14 passthrough: the real gh's exit status" 3
assert_out "14 passthrough: the real gh's stdout" "fake-gh passthrough: auth status"

# ===== 15. repository resolution and refusals ======================================================
fx_reset
fx GET_repos_o_r_issues.json <<'EOF'
[]
EOF
run issue list --json number --jq '.[].number'
assert_jqcall 1 "15 no -R: the slug is the origin remote's (devloop_origin_slug)" "$(J api repos/o/r/issues -X GET -f state=open -F per_page=100 -F page=1 --jq)" ' | .[0:30] | .[].number)'
GH_REPO=x/y run issue list --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in "api${US}repos/x/y/issues"*) r=0 ;; *) r=1 ;; esac
report "15 GH_REPO is honoured when -R is absent" $r
run issue list -R github.com/o/r --json number
assert_rc "15 a host-prefixed slug is refused (github.com only): exit 2" 2
assert_err_has "15 a host-prefixed slug: the message" "github.com"
assert_calls "15 a host-prefixed slug: no gh call" 0
run issue list -R ghe.example.com/o/r --json number
assert_rc "15 a GHE slug is refused too" 2
run issue list -R o/r --assignee me
assert_rc "15 an unsupported flag is refused: exit 2" 2
assert_err_has "15 an unsupported flag: names it" "unsupported flag --assignee"
assert_calls "15 an unsupported flag: no gh call" 0
run issue list -R o/r --json number --template '{{.}}'
assert_rc "15 --template is refused: exit 2" 2
run issue list -R o/r -L5 --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in *'| .[0:5] | .[].number)') r=0 ;; *) r=1 ;; esac
report "15 an attached short-flag value (-L5)" $r
run issue list -R o/r --limit=5 --json number --jq '.[].number'
got=$(call_line 1)
case "$got" in *'| .[0:5] | .[].number)') r=0 ;; *) r=1 ;; esac
report "15 --flag=value" $r
run issue list -R o/r --limit 0
assert_rc "15 --limit 0 is refused" 2
if [ "$slurp_seen" -eq 0 ]; then r=0; else r=1; fi
report "15 no call ever combined --slurp with --jq (gh 2.89 refuses it)" $r

# ===== 16. scripts/gh-transport.sh ===================================================================
marker="$repo/.git/maxine-agents/gh-transport-rest"
rm -f "$marker"
trun() {
    ( cd "$repo" && PATH="$fake_bin:$orig_path" /bin/bash "$transport" "$@" ) > "$tmp/out" 2> "$tmp/err" < /dev/null
    rc=$?
}
: > "$fake_log"
FAKE_GRAPHQL=blocked trun probe
assert_rc "16 probe (blocked): exit 0" 0
assert_out "16 probe (blocked): prints rest" "rest"
[ -f "$marker" ]; report "16 probe (blocked): the marker is written (<git-common-dir>/maxine-agents/gh-transport-rest)" $?
assert_call 1 "16 probe: one REAL gh api graphql call" "$(J api graphql -f 'query=query{viewer{login}}')"
FAKE_GRAPHQL=ok trun probe
assert_out "16 probe (ok): prints native" "native"
[ ! -f "$marker" ]; report "16 probe (ok): the marker is removed" $?
FAKE_GRAPHQL=blocked trun probe
FAKE_GRAPHQL=offline trun probe
assert_rc "16 probe (offline): exit 0" 0
assert_out "16 probe (offline, marker present): prints the current decision, rest" "rest"
[ -f "$marker" ]; report "16 probe (offline): the marker is left alone" $?
FAKE_GRAPHQL=ok trun probe
FAKE_GRAPHQL=offline trun probe
assert_out "16 probe (offline, no marker): prints native" "native"
[ ! -f "$marker" ]; report "16 probe (offline, no marker): no marker appears" $?
trun status
assert_out "16 status (nothing set): native default" "native default"
trun on
[ -f "$marker" ]; report "16 on: writes the marker" $?
trun status
assert_out "16 status (marker): rest marker" "rest marker"
MAXINE_AGENTS_GH_TRANSPORT=native trun status
assert_out "16 status: env beats the marker" "native env"
MAXINE_AGENTS_GH_TRANSPORT=rest trun status
assert_out "16 status: env rest" "rest env"
trun off
[ ! -f "$marker" ]; report "16 off: removes the marker" $?
mkdir -p "$repo/.claude"
printf '{"gh":{"transport":"rest"}}\n' > "$repo/.claude/maxine-agents.json"
trun status
assert_out "16 status: gh.transport in the repo config" "rest config"
printf '{"gh":{"transport":"native"}}\n' > "$repo/.claude/maxine-agents.json"
trun on
trun status
assert_out "16 status: config native beats the marker" "native config"
trun off
rm -f "$repo/.claude/maxine-agents.json"
trun env
case "$(cat "$tmp/out")" in
    "export PATH=\"$plugin_root/lib/gh-shim:\$PATH\"") r=0 ;;
    *) r=1 ;;
esac
report "16 env: one export PATH line with <plugin>/lib/gh-shim first (got: $(cat "$tmp/out"))" $r
[ "$(wc -l < "$tmp/out" | tr -d ' ')" = 1 ]; report "16 env: exactly one line" $?
trun bogus
assert_rc "16 an unknown subcommand: exit 2" 2
grep -q 'devloop_bounded 30' "$transport"; report "16 probe runs under devloop_bounded 30 (scan)" $?
if [ "$(grep -vc '^[[:space:]]*#' "$transport")" -gt 0 ] \
   && ! grep -v '^[[:space:]]*#' "$transport" | grep -E '(^|[^_[:alnum:]])gh[[:space:]]+api[[:space:]]+graphql' | grep -vq devloop_bounded; then r=0; else r=1; fi
report "16 the probe's gh api graphql call is only ever made through devloop_bounded" $r

# ===== 17. lib/config.sh seam =====================================================================
cfg_dl="$plugin_root/lib/config.sh"
cfg_sg="$repo_root/plugins/swift-gates/lib/config.sh"
cfg_ts="$repo_root/plugins/talent-scout/lib/config.sh"
# seam <config.sh> <transport env or ""> [times] [dir] -- the PATH after sourcing, in a clean subshell
seam() {
    (
        cd "${4:-$repo}" || exit 1
        unset MAXINE_AGENTS_GH_TRANSPORT _MAXINE_AGENTS_ROOT_CACHE _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_JSON _MAXINE_AGENTS_CFG_EXISTS
        [ -n "$2" ] && export MAXINE_AGENTS_GH_TRANSPORT="$2"
        PATH="${SEAM_PATH:-$base_path}"
        n="${3:-1}"
        # shellcheck source=../plugins/maxine-agents/lib/config.sh # one of the three identical config.sh copies
        while [ "$n" -gt 0 ]; do . "$1"; n=$((n - 1)); done
        printf '%s' "$PATH"
    )
}
# a PATH with a real (fake) gh on it: the seam only ever puts the translator first in front of a real gh
base_path="$fake_bin:/usr/bin:/bin"
got=$(seam "$cfg_dl" rest)
[ "$got" = "$plugin_root/lib/gh-shim:$base_path" ]; report "17 rest: PATH starts with <plugin>/lib/gh-shim (got: $got)" $?
# no real gh on PATH (the suite's gh-absent arms): the PATH stays gh-less, marker or not
mkdir -p "$repo/.git/maxine-agents"
: > "$marker"
got=$(SEAM_PATH="$MAXINE_AGENTS_PATH_SANS_GH" seam "$cfg_dl" "")
[ "$got" = "$MAXINE_AGENTS_PATH_SANS_GH" ]; report "17 marker present, no real gh on PATH: PATH unchanged (command -v gh keeps failing)" $?
got=$(SEAM_PATH="$MAXINE_AGENTS_PATH_SANS_GH" seam "$cfg_dl" rest)
[ "$got" = "$MAXINE_AGENTS_PATH_SANS_GH" ]; report "17 env rest, no real gh on PATH: PATH unchanged" $?
# shellcheck source=../plugins/maxine-agents/lib/config.sh
if (cd "$repo" && PATH="$MAXINE_AGENTS_PATH_SANS_GH" && MAXINE_AGENTS_GH_TRANSPORT=rest && export MAXINE_AGENTS_GH_TRANSPORT && . "$cfg_dl" && ! command -v gh >/dev/null 2>&1); then r=0; else r=1; fi
report "17 after sourcing config.sh on a gh-less PATH, 'command -v gh' still fails" $r
# a PATH whose only gh is a translator is gh-less too
mkdir -p "$tmp/only-translator"
cp "$gh_bin" "$tmp/only-translator/gh"
got=$(SEAM_PATH="$tmp/only-translator:$MAXINE_AGENTS_PATH_SANS_GH" seam "$cfg_dl" "")
[ "$got" = "$tmp/only-translator:$MAXINE_AGENTS_PATH_SANS_GH" ]; report "17 a translator is not a real gh: PATH unchanged" $?
got=$(SEAM_PATH="$fake_bin:$MAXINE_AGENTS_PATH_SANS_GH" seam "$cfg_dl" "")
[ "$got" = "$plugin_root/lib/gh-shim:$fake_bin:$MAXINE_AGENTS_PATH_SANS_GH" ]; report "17 marker present and a real gh on PATH: prepended" $?
rm -f "$marker"
got=$(seam "$cfg_dl" native)
[ "$got" = "$base_path" ]; report "17 native: PATH unchanged" $?
rm -f "$marker"
got=$(seam "$cfg_dl" auto)
[ "$got" = "$base_path" ]; report "17 auto without the marker: PATH unchanged" $?
got=$(seam "$cfg_dl" "")
[ "$got" = "$base_path" ]; report "17 unset (auto) without the marker: PATH unchanged" $?
mkdir -p "$repo/.git/maxine-agents"
: > "$marker"
got=$(seam "$cfg_dl" auto)
[ "$got" = "$plugin_root/lib/gh-shim:$base_path" ]; report "17 auto with the marker: prepended" $?
got=$(seam "$cfg_dl" "")
[ "$got" = "$plugin_root/lib/gh-shim:$base_path" ]; report "17 unset (auto) with the marker: prepended" $?
got=$(seam "$cfg_dl" native)
[ "$got" = "$base_path" ]; report "17 native beats the marker" $?
got=$(seam "$cfg_dl" rest 3)
[ "$got" = "$plugin_root/lib/gh-shim:$base_path" ]; report "17 sourcing three times prepends once" $?
got=$(seam "$cfg_sg" rest)
[ "$got" = "$base_path" ]; report "17 the swift-gates copy under rest: PATH unchanged (no bin/gh beside it)" $?
got=$(seam "$cfg_ts" rest)
[ "$got" = "$base_path" ]; report "17 the talent-scout copy under rest: PATH unchanged" $?
# from a linked worktree the marker is the main checkout's
wt="$tmp/wt"
git -C "$repo" worktree add -q "$wt" -b wt-branch >/dev/null 2>&1
got=$(seam "$cfg_dl" auto 1 "$wt")
[ "$got" = "$plugin_root/lib/gh-shim:$base_path" ]; report "17 auto from a linked worktree sees the common dir's marker" $?
# outside any repo: nothing to find, nothing to do
mkdir -p "$tmp/nogit"
got=$(seam "$cfg_dl" auto 1 "$tmp/nogit")
[ "$got" = "$base_path" ]; report "17 auto outside a git repo: PATH unchanged" $?
# the repo config knob
rm -f "$marker"
repo2="$tmp/repo2"
git init -q "$repo2"
mkdir -p "$repo2/.claude"
printf '{"gh":{"transport":"rest"}}\n' > "$repo2/.claude/maxine-agents.json"
got=$(seam "$cfg_dl" "" 1 "$repo2")
[ "$got" = "$plugin_root/lib/gh-shim:$base_path" ]; report "17 gh.transport=rest in .claude/maxine-agents.json: prepended" $?
got=$(seam "$cfg_dl" native 1 "$repo2")
[ "$got" = "$base_path" ]; report "17 env native beats the repo config" $?
printf '{"gh":{"transport":"native"}}\n' > "$repo2/.claude/maxine-agents.json"
mkdir -p "$repo2/.git/maxine-agents"; : > "$repo2/.git/maxine-agents/gh-transport-rest"
got=$(seam "$cfg_dl" "" 1 "$repo2")
[ "$got" = "$base_path" ]; report "17 gh.transport=native in the repo config beats the marker" $?
# sourcing must not pin the lazy caches (a script may source config.sh and cd afterwards)
# shellcheck source=../plugins/maxine-agents/lib/config.sh
got=$(cd "$repo" && unset _MAXINE_AGENTS_ROOT_CACHE _MAXINE_AGENTS_CFG_LOADED; MAXINE_AGENTS_GH_TRANSPORT=rest; export MAXINE_AGENTS_GH_TRANSPORT; . "$cfg_dl"; printf '%s|%s' "${_MAXINE_AGENTS_ROOT_CACHE:-}" "${_MAXINE_AGENTS_CFG_LOADED:-}")
[ "$got" = "|" ]; report "17 sourcing config.sh leaves the root/config caches unset (got: $got)" $?
# the seam moved the real translator onto PATH: the whole chain, through a real command
# shellcheck source=../plugins/maxine-agents/lib/config.sh
got=$(cd "$repo" && unset MAXINE_AGENTS_GH_TRANSPORT; MAXINE_AGENTS_GH_TRANSPORT=rest; export MAXINE_AGENTS_GH_TRANSPORT; PATH="$fake_bin:/usr/bin:/bin"; . "$cfg_dl"; : > "$fake_log"; FAKE_DIR="$tmp/none" gh issue close 12 -R o/r; echo "rc=$?")
case "$got" in *rc=0) r=0 ;; *) r=1 ;; esac
call=$(call_line 1)
[ "$call" = "$(J api repos/o/r/issues/12 -X PATCH -f state=closed)" ] && [ "$r" -eq 0 ]
report "17 end to end: after sourcing config.sh a bare 'gh issue close' is the REST PATCH" $?

# ===== 19. the review rework: slug/ref hardening, risk tier, probe, list-call pin ================
fx_reset
# the slug becomes part of every endpoint path: nothing that could rewrite it gets through
run issue list -R 'o/r?per_page=1' --json number
assert_rc "19 a slug with a character outside [A-Za-z0-9._/-] ('o/r?per_page=1') is refused: exit 2" 2
assert_calls "19 ... and no gh call is made" 0
run issue list -R 'o/r#frag' --json number
assert_rc "19 a slug with '#' is refused" 2
run issue list -R 'o/..' --json number
assert_rc "19 a slug ending in '..' is refused" 2
run issue list -R '../r' --json number
assert_rc "19 a slug starting with '..' is refused" 2
# a literal --body starting with '@' stays a raw string field
run issue create -R o/r --title T --body '@/etc/hostname'
assert_call 1 "19 issue create: a literal --body '@...' stays -f body=@... (never read as a file)" "$(J api repos/o/r/issues -X POST -f title=T -f 'body=@/etc/hostname' --jq .html_url)"
run issue comment 12 -R o/r --body '@x'
assert_call 1 "19 issue comment: a literal --body '@x' stays -f body=@x" "$(J api repos/o/r/issues/12/comments -X POST -f 'body=@x')"
run pr merge 41 -R o/r --squash --body '@x'
assert_call 1 "19 pr merge: a literal --body '@x' stays -f commit_message=@x" "$(J api repos/o/r/pulls/41/merge -X PUT -f merge_method=squash -f 'commit_message=@x')"
# a URL names its repository, and may carry trailing segments
run pr view https://github.com/x/y/pull/12/files -R o/r --json number --jq .number
assert_jqcall 1 "19 pr view <URL>/files: the number, and the URL's own repository replaces -R" "$(J api repos/x/y/pulls/12 --jq)" ' | .number'
run issue view https://github.com/x/y/issues/12/ -R o/r --json number --jq .number
assert_jqcall 1 "19 issue view <URL>/: the URL's repository" "$(J api repos/x/y/issues/12 --jq)" ' | .number'
run pr merge https://github.com/x/y/pull/12/commits --squash
assert_call 1 "19 pr merge <URL>/commits: the URL's repository, no -R needed" "$(J api repos/x/y/pulls/12/merge -X PUT -f merge_method=squash)"
run pr view https://ghe.example.com/x/y/pull/12 -R o/r --json number
assert_rc "19 a PR URL on another host is refused: exit 2" 2
assert_calls "19 ... and no gh call is made" 0
# probe on 'anything else' prints the EFFECTIVE decision (env, then config, then the marker)
mkdir -p "$repo/.git/maxine-agents" "$repo/.claude"
: > "$marker"
MAXINE_AGENTS_GH_TRANSPORT=native FAKE_GRAPHQL=offline trun probe
assert_out "19 probe (offline) with a marker but env native: prints native (the effective decision, not the marker's)" "native"
[ -f "$marker" ]; report "19 probe (offline): the marker is left alone" $?
rm -f "$marker"
printf '{"gh":{"transport":"rest"}}\n' > "$repo/.claude/maxine-agents.json"
FAKE_GRAPHQL=offline trun probe
assert_out "19 probe (offline) with gh.transport=rest and no marker: prints rest" "rest"
[ ! -f "$marker" ]; report "19 probe (offline): no marker is created" $?
rm -f "$repo/.claude/maxine-agents.json"
# bin/gh is tiered: risk-tier classify of a list holding only plugins/maxine-agents/lib/gh-shim/gh is M, not L
printf 'plugins/maxine-agents/lib/gh-shim/gh\n' > "$tmp/bin-only.txt"
out=$(cd "$repo" && /bin/bash "$plugin_root/scripts/risk-tier.sh" classify --files "$tmp/bin-only.txt" 2>&1)
case "$out" in "tier=M "*) r=0 ;; *) r=1 ;; esac
report "19 risk-tier classify --files <only plugins/maxine-agents/lib/gh-shim/gh> prints tier=M (got: $out)" $r
# _issues_all_card_ids (kanban-issues-lib.sh): --state all --limit 1000 --json labels over THREE pages
gen_idcards() {
    local i="$1" to="$2" out="" sep=""
    while [ "$i" -le "$to" ]; do
        out="$out$sep{\"number\":$i,\"title\":\"c$i\",\"state\":\"open\",\"html_url\":\"u$i\",\"labels\":[{\"name\":\"state:done\"},{\"name\":\"id:C$i\"}]}"
        sep=","
        i=$((i + 1))
    done
    printf '[%s]\n' "$out"
}
fx_reset
gen_idcards 1 100 > "$fake_dir/GET_repos_o_r_issues.json"
gen_idcards 101 200 > "$fake_dir/GET_repos_o_r_issues.page-2.json"
gen_idcards 201 284 > "$fake_dir/GET_repos_o_r_issues.page-3.json"
run issue list -R o/r --state all --limit 1000 --json labels --jq '.[] | .labels[].name | select(startswith("id:")) | ltrimstr("id:")'
if [ "$have_jq" -eq 1 ]; then
    n=$(grep -c . "$tmp/out")
    [ "$n" = 284 ]; report "19 three pages (100+100+84), the id enumeration of kanban-issues-lib: all 284 ids arrive (got $n)" $?
fi
assert_calls "19 three pages: exactly three api calls" 3
assert_jqcall 3 "19 the third page is -F page=3 on the repos/o/r path" \
    "$(J api repos/o/r/issues -X GET -f state=all -F per_page=100 -F page=3 --jq)" '.[0:800] | .[] | .labels[].name | select(startswith("id:")) | ltrimstr("id:"))'
# no --jq: one array for all the pages
run issue list -R o/r --state all --limit 1000 --json number
if [ "$have_jq" -eq 1 ]; then
    n=$(grep -o '"number"' "$tmp/out" | wc -l | tr -d ' ')
    [ "$n" = 284 ]; report "19 no --jq: the three pages' rows are all there (got $n)" $?
    [ "$(wc -l < "$tmp/out" | tr -d ' ')" = 1 ] && [ "$(cut -c1 "$tmp/out")" = "[" ]; report "19 no --jq: ONE JSON array, not one per page" $?
fi
fx_reset
run pr list -R o/r --search nomatch --state open --json number
assert_out_jq "19 no --jq, nothing matches: exactly []" "[]"
# round 2: dot components, flag names, the user's trailing comment, buffered failures, the page cap, phrases
run issue list -R './r' --json number
assert_rc "19 a slug with a single-dot component ('./r') is refused" 2
run issue list -R 'o/.' --json number
assert_rc "19 a slug ending in a single-dot component ('o/.') is refused" 2
run issue list -R o/r '--state --limit' 5
assert_rc "19 a flag NAME with anything but letters and dashes ('--state --limit' in one word) is refused: exit 2" 2
assert_calls "19 ... and no gh call" 0
fx_reset
fx GET_repos_o_r_pulls_41.json <<'EOF'
{"number":41,"state":"open","merged_at":null,"head":{"ref":"a/../../x","sha":"cafe","repo":{"full_name":"o/r"}},"base":{"ref":"main"}}
EOF
run pr merge 41 -R o/r --squash --delete-branch
assert_rc "19 pr merge --delete-branch with a forged head ref a/../../x: refused (exit 2) per path component" 2
assert_calls "19 ... the merge and the branch read happened, no refs DELETE" 2
fx_reset
gen_issues 1 3 > "$fake_dir/GET_repos_o_r_issues.json"
run issue list -R o/r --json number --jq '.[].number # trailing comment'
assert_out_jq "19 a trailing # comment in the caller's expression stays valid" "1
2
3"
grep -qx -e ')' "$fake_log"; report "19 ... because the closing parenthesis of the jq program is on a line of its own" $?
# a walk that fails on page 2 prints nothing on stdout; the call's status and stderr pass through
gen_issues 1 100 > "$fake_dir/GET_repos_o_r_issues.json"
gen_issues 101 150 > "$fake_dir/GET_repos_o_r_issues.page-2.json"
FAKE_FAIL_PAGE=2 run issue list -R o/r --state all --limit 1000 --json number --jq '.[].number'
assert_rc "19 a walk that fails on page 2 exits with that call's status" 1
[ ! -s "$tmp/out" ]; report "19 ... and prints NOTHING on stdout (page 1's rows are not leaked)" $?
assert_err_has "19 ... and the call's stderr passes through" "Server Error"
assert_calls "19 ... page 1 and the failing page 2" 2
# the 100-page cap fails instead of passing off a truncated list as complete
gen_issues 1 100 > "$fake_dir/GET_repos_o_r_issues.json"
rm -f "$fake_dir/GET_repos_o_r_issues.page-2.json"
FAKE_ENDLESS=1 run issue list -R o/r --state all --limit 100000 --json number --jq '.[].number'
assert_rc "19 the 100-page cap exits non-zero" 1
assert_calls "19 ... after exactly 100 page calls" 100
assert_err_has "19 ... naming the cap" "stopped after 100 pages"
[ ! -s "$tmp/out" ]; report "19 ... and printing nothing" $?
# GitHub's quoted-phrase form
fx_reset
fx GET_repos_o_r_pulls.state-closed.json <<'EOF'
[{"number":10,"state":"closed","title":"LOOP5 first","body":"","merged_at":"2026-01-01T00:00:00Z","head":{"ref":"a","sha":"s1"},"base":{"ref":"main"},"labels":[]}]
EOF
run pr list -R o/r --search '"LOOP5 first"' --state merged --json number --jq '.[].number'
assert_out_jq "19 a search wrapped in ONE pair of double quotes is the phrase" "10"
got=$(call_line 1)
case "$got" in *'contains("loop5 first")'*) r=0 ;; *) r=1 ;; esac
report "19 ... the outer pair is stripped before the substring filter" $r
run pr list -R o/r --search '"say:x"' --state closed --json number
got=$(call_line 1)
case "$got" in "api${US}repos/o/r/pulls"*) r=0 ;; *) r=1 ;; esac
report "19 a quoted phrase holding a colon is text, not a qualifier: the pulls list, not search/issues" $r
# every in-repo issue/pr/label list call is safe under per-page --jq evaluation: a streaming '.[] |'
# form; or no --jq at all (nothing aggregates); or the ONE aggregate shape allowed, a server-side
# filter that keeps the raw page short (`--label id:<id> --limit 1` with '.[0].number // empty': the
# label narrows the rows on the server, and --limit 1 is met by the first projected row)
pin_bad=""
pin_n=0
for f in $(find "$plugin_root/scripts" "$plugin_root/hooks" "$plugin_root/lib" -type f -name '*.sh' | LC_ALL=C sort); do
    lines=$(awk '{ line = $0; while (line ~ /\\[ \t]*$/ && (getline nxt) > 0) { sub(/\\[ \t]*$/, "", line); line = line " " nxt } print line }' "$f" \
        | grep -v '^[[:space:]]*#' \
        | grep -E '(^|[^[:alnum:]_.-])(gh|_issues_gh_read)[[:space:]]+(issue|pr|label)[[:space:]]+list' || true)
    [ -n "$lines" ] || continue
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        pin_n=$((pin_n + 1))
        lim=$(printf '%s\n' "$l" | sed -n -E 's/.*([[:space:]]--limit|[[:space:]]-L)[ =]+([0-9]+).*/\2/p' | sed -n '1p')
        [ -n "$lim" ] || lim=30
        if printf '%s\n' "$l" | grep -Eq "(--jq|-q)[ =]+['\"]\.\[\]([ .|]|['\"])"; then continue; fi
        if ! printf '%s\n' "$l" | grep -Eq -e '(--jq|-q)[ =]'; then continue; fi
        if printf '%s\n' "$l" | grep -Eq -e '--label[ =]+"?id:' && [ "$lim" = 1 ]; then continue; fi
        # promote-card.sh keeps its (streaming) expression in $expr
        case "$f" in
            */promote-card.sh)
                if printf '%s\n' "$l" | grep -q -e '--jq "\$expr"' && grep -q -e "expr='\.\[\] | select(" "$f"; then continue; fi ;;
        esac
        pin_bad="$pin_bad ${f#$repo_root/}"
    done <<PINEOF
$lines
PINEOF
done
# (LOOP210/213 moved every PR, Issue, label and check list read onto REST helpers, so one `gh ... list` line is
# left -- readiness-apply's generated prose line; the floor is what is really there, and the REST helpers' own
# bounds are measured below)
{ [ -z "$pin_bad" ] && [ "$pin_n" -ge 1 ]; }; report "19 every in-repo issue/pr/label list call has a streaming '.[] |' --jq or --limit <= 100 ($pin_n scanned; offenders:$pin_bad)" $?

# the REST list helpers' bounds: every list call is an explicit per_page=100&page=N (never --paginate, which the
# proxy refuses), in the two helper libs
rest_n=0; pag=""
for f in "$plugin_root/lib/gh-pr-rest.sh" "$plugin_root/scripts/kanban-issues-lib.sh"; do
    c=$(grep -v '^[[:space:]]*#' "$f" | grep -c 'per_page=100' || true)
    rest_n=$((rest_n + c))
    grep -v '^[[:space:]]*#' "$f" | grep -q -e '--paginate' && pag="$pag ${f#$repo_root/}"
done
{ [ -z "$pag" ] && [ "$rest_n" -ge 4 ]; }; report "19 the REST list helpers (gh-pr-rest.sh, kanban-issues-lib.sh) read 100 rows per explicit page and never --paginate ($rest_n per_page=100 reads scanned; offenders:$pag)" $?

# ===== 18. shape =====================================================================================
/bin/bash -n "$gh_bin"; report "18 lib/gh-shim/gh parses" $?
/bin/bash -n "$transport"; report "18 gh-transport.sh parses" $?
head -1 "$gh_bin" | grep -qx '#!/bin/bash'; report "18 lib/gh-shim/gh: #!/bin/bash" $?
sed -n 2p "$gh_bin" | grep -qx '# devloop-gh-translator'; report "18 lib/gh-shim/gh: the translator marker is line 2" $?
[ -x "$gh_bin" ]; report "18 lib/gh-shim/gh is executable" $?
[ ! -e "$plugin_root/bin" ]; report "18 plugins/maxine-agents/bin is gone (claude plugin validate --strict)" $?
[ -x "$transport" ]; report "18 gh-transport.sh is executable" $?
# bin/gh has no .sh suffix: the suite's three scans (bash 3.2 constructs, process substitution, system jq)
# list plugins/*/lib/gh-shim/* beside the *.sh files -- pin that they still do, so bin/gh stays machine-scanned
for scan in check-bash32-safety check-no-procsub check-no-system-jq; do
    grep -q -e "-path '\*/plugins/\*/lib/gh-shim/\*'" "$script_dir/$scan.sh"; report "18 $scan.sh scans plugins/*/lib/gh-shim/* (bin/gh) beside the *.sh files" $?
done
grep -q -F '"$repo_root"/plugins/*/lib/gh-shim/*' "$script_dir/check-bash32-safety.sh"; report "18 check-bash32-safety.sh hdoc_in_scope lists plugins/*/lib/gh-shim/*" $?
grep -q -F '"$repo_root"/plugins/*/lib/gh-shim ' "$script_dir/check-no-pid-tempfiles.sh"; report "18 check-no-pid-tempfiles.sh scans plugins/*/lib/gh-shim" $?
grep -q -F '"$plugin_root"/lib/gh-shim/*' "$script_dir/check-issues-rest.sh"; report "18 check-issues-rest.sh ratchet scans lib/gh-shim/*" $?
! grep -q -E 'plugins/\*/bin(/\*)?["|) ]' "$script_dir/check-bash32-safety.sh" "$script_dir/check-no-procsub.sh" "$script_dir/check-no-system-jq.sh" "$script_dir/check-no-pid-tempfiles.sh"; report "18 no suite scan still lists plugins/*/bin on an executable line" $?
# the pieces other checks pin
grep -q 'lib/gh-shim/gh:x' "$plugin_root/manifest.txt"; report "18 manifest lists lib/gh-shim/gh:x" $?
grep -q 'scripts/gh-transport.sh:x' "$plugin_root/manifest.txt"; report "18 manifest lists scripts/gh-transport.sh:x" $?
grep -q '"transport": "auto"' "$plugin_root/defaults.json"; report "18 defaults.json carries gh.transport=auto" $?
grep -q 'gh-transport.sh' "$plugin_root/scripts/README.md"; report "18 scripts/README.md documents gh-transport.sh" $?
grep -q 'MAXINE_AGENTS_GH_TRANSPORT' "$repo_root/plugins/maxine-agents/docs/config-spec.md"; report "18 config-spec.md documents gh.transport / MAXINE_AGENTS_GH_TRANSPORT" $?

if [ "$slurp_seen" -eq 0 ]; then r=0; else r=1; fi
report "no call in the whole run combined --slurp with --jq (gh 2.89 refuses it)" $r
if [ "$paginate_seen" -eq 0 ]; then r=0; else r=1; fi
report "no call in the whole run used --paginate (the target host's proxy refuses the Link URL it follows)" $r

echo
if [ "$fail" -eq 0 ]; then
    echo "check-gh-rest: PASS"
    exit 0
fi
echo "check-gh-rest: FAIL ($fail)" >&2
exit 1
