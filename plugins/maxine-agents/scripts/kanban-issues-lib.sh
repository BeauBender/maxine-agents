#!/bin/bash
# scripts/kanban-issues-lib.sh -- Issues-backed kanban read/write. Card encoding on an Issue: open + label state:backlog = in backlog;
# closed + label state:done = done (the dep-done signal); labels id:<ID> depends:<ID> gate:<gate> requires:<cap> carry the front-matter.
# Shared LOCAL logic with the files backend (cannot drift): _kanban_claimed (claim check), gate_ok_value, caps_satisfied_labels,
# _label_weight (rarest-first order). Offline: every successful fetch caches to .claude/.issues-ready-cache.tsv; when the API is
# unreachable the last-known snapshot is used (stderr warning); no cache + no network => the caller degrades to --source=files.
# BINDING RULE (Issue #4): every gh call that needs structured output uses gh's OWN --jq flag; this file never pipes gh output to a
# separate system `jq`. KANBAN_ISSUES_REPO resolves via the config seam (env > devloop_config kanban.repo > derived from
# `git remote get-url origin`), never a hardcoded default. Requires kanban-lib.sh sourced first (for _kanban_repo_root et al).

# devloop_bounded: the Issues-plane list reads run under the one time box, since `gh`
# ignores a plain alarm -- a remote that never answers must not hang `ready` or the board
_kil_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$_kil_dir/../lib/bounded.sh"
# shellcheck source=/dev/null
. "$_kil_dir/../lib/access.sh"   # devloop_access_lock (access.lockConversations)

# _issues_gh_read <gh-args...> -- one read-only gh call bounded by ISSUES_TIMEOUT seconds (1-99999,
# no leading zero; anything else means the default, 30), stdin closed. Exit status: gh's own, 124
# at the bound (lib/bounded.sh), which also prints "timed out after Ns (ISSUES_TIMEOUT)" on stderr so
# every caller's failure message names it. Every Issues read (`gh api repos/<repo>/issues`) in this
# file and kanban-board.sh goes through here or _issues_gh_read_for (tests/check-issues-bounded.sh
# scans for it).
_issues_read_timeout() {
    case "${ISSUES_TIMEOUT:-}" in
        ''|*[!0-9]*|0*|??????*) echo 30 ;;   # GUARD:timeoutnum -- never a perl switch, inf, 0 or huge
        *) echo "$ISSUES_TIMEOUT" ;;
    esac
}
# _issues_gh_read_for <box-secs> <ISSUES_TIMEOUT-secs> <gh-args...> -- the same bounded read with
# an explicit box (what is left of a multi-page read's one deadline); the timeout message names the
# whole-read bound.
_issues_gh_read_for() {
    local pt="$1" t="$2" rc=0
    shift 2
    devloop_bounded "$pt" gh "$@" </dev/null || rc=$?
    [ "$rc" -eq 124 ] && echo "gh timed out after ${t}s (ISSUES_TIMEOUT)" >&2
    return "$rc"
}
_issues_gh_read() {
    local t
    t=$(_issues_read_timeout)
    _issues_gh_read_for "$t" "$t" "$@"
}

# ---- REST reads ---------------------------------------------------------------------------------
# `gh issue list|view --json --jq` ride GraphQL, which a Claude Code cloud session refuses ("403 ...
# GitHub GraphQL is not available from Claude Code sessions; use the REST API"). Every Issues READ
# in the maxine-agents scripts goes through the two helpers below instead: `gh api repos/<repo>/issues`
# (REST), each call under the ISSUES_TIMEOUT bound. They call REST directly, not through lib/gh-shim/gh's
# `issue list` translation: that only translates when its transport probe says `rest`, and
# the read must work on a bare session with no probe, no PATH shim and no config.
#
# The row shape is what `gh issue list --json number,title,body,labels,state` returned, so a
# caller's expression is unchanged:
#   {number, title, body, labels: [{name}], state: "OPEN"|"CLOSED", updatedAt}   (body "" when null)
# Pull requests (REST returns them in /issues) are dropped.
#
# The filter is a PER-ELEMENT jq expression (the old `.[] | EXPR` minus its `.[] |`): it is run by
# gh's built-in --jq, page by page, so no standalone `jq` binary is needed. A caller that used an
# aggregate over the whole array (`.[0].number`, `length`) writes the per-element form instead
# (`.number`, with limit 1) and reduces in the shell. What the filter prints (raw strings, JSON,
# nothing, several lines) comes back as gh --jq printed it, rows in the API's order (newest first),
# with one difference: the control characters U+001D and U+001E are deleted from string outputs
# (they are the framing below, so no title or body can forge it).
#
# Arguments are validated: <repo> must be [HOST/]OWNER/REPO (as `gh -R` took it; owner and repo
# [A-Za-z0-9._-], neither a "." or ".." segment; HOST a dotted name with an optional :port, no "..",
# no "_" -- a GitHub Enterprise host, passed on as `gh api --hostname HOST`), <state>
# open|closed|all, <number> digits; anything else returns 1 with a reason, so no value reaches the
# API path. The label is percent-encoded byte by byte.
#
# Paging: ONE `gh api` per page (`per_page=100&page=N`), never `--paginate` -- gh follows the
# response's Link header, a numeric-ID URL (repositories/<id>/...) the cloud-session proxy refuses,
# so a list over 100 rows would die after page one (the reason plugins/maxine-agents/bin/gh pages by
# hand too). Each page's --jq prints, in order: the RAW item count (PRs included), then for every
# non-PR row a U+001E line followed by the filter's output, then a last line U+001D + the number of
# non-PR rows. A page whose last line is not that end marker, or whose separator count differs from
# its row count, is a short or partial read and FAILS the whole read (rc 1): a caller never decides
# on a partial list. <limit> counts ROWS, not output lines; paging stops at <limit>, at a short
# page (< 100 raw items), or at ISSUES_REST_MAXPAGES pages (default 100 = 10000 RAW items, pull
# requests included -- a repo with many PRs reaches it before it has many issues). At the cap a
# `strict` read (the default; anything whose truncation is unsafe: ready/done buckets, id mint, id
# lookups, the board) fails with rc 1 and prints nothing; a `partial` read (the 6th argument: the
# best-effort callers) prints what it read, warns on stderr and returns rc 3 -- "capped", the
# structural signal; a caller that only wants best effort accepts 0 and 3.
#
# ONE deadline per read: ISSUES_TIMEOUT seconds for the whole list, each page boxed at what is left
# of it; spent, the read fails with 124 and "gh timed out after Ns (ISSUES_TIMEOUT)". A failing page
# fails the whole read: nothing on stdout, gh's stderr and status pass through. The pages are held
# in shell variables, so a killed read leaves no temp file.
#
# _issues_rest_list <repo> <state open|closed|all> <label-or-empty> <limit> <element-filter> [strict|partial]
# _issues_rest_view <repo> <number> <element-filter>
_ISSUES_REST_PROJ='{number: .number, title: .title, body: (.body // ""), labels: [(.labels // [])[] | {name: .name}], updatedAt: .updated_at, state: (if .state == "open" then "OPEN" else "CLOSED" end)}'
# _issues_urlenc <text> -- percent-encode every byte outside [A-Za-z0-9._~-]
_issues_urlenc() {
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
# _issues_repo_parse <repo> -- split [HOST/]OWNER/REPO into _issues_ir_host (empty for the default
# host) and _issues_ir_slug (OWNER/REPO); rc 1 for anything else (no path, query, placeholder, dot
# segment, empty part or fourth part). Globals, so call it in the current shell, not in $( ).
_issues_repo_parse() {
    local r="$1" rest owner name host hn port
    _issues_ir_host=""; _issues_ir_slug=""
    case "$r" in ''|*[!A-Za-z0-9._:/-]*|/*|*/|*//*|*/*/*/*) return 1 ;; esac
    case "$r" in
        */*/*) host="${r%%/*}"; rest="${r#*/}" ;;
        */*) host=""; rest="$r" ;;
        *) return 1 ;;
    esac
    owner="${rest%%/*}"; name="${rest#*/}"
    case "$owner" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
    case "$name" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
    if [ -n "$host" ]; then
        hn="${host%%:*}"; port=""
        case "$host" in
            *:*) port="${host#*:}"; case "$port" in ''|*[!0-9]*) return 1 ;; esac ;;
        esac
        case "$hn" in ''|*[!A-Za-z0-9.-]*|[.-]*|*[.-]|*..*) return 1 ;; esac
    fi
    _issues_ir_host="$host"
    _issues_ir_slug="${owner}/${name}"
    return 0
}
# _issues_rest_all_limit -- the <limit> of a STRICT read-everything call: ISSUES_REST_MAXPAGES * 100 + 1
# (default 10001). A limit AT the cap's row count would end the read quietly (rc 0) when it is reached,
# before the cap check; one more leaves a still-unfinished read to fail strict at the cap, and raising
# the cap keeps that so.
_issues_rest_all_limit() {
    local maxp
    case "${ISSUES_REST_MAXPAGES:-}" in ''|*[!0-9]*|0*) maxp=100 ;; *) maxp="$ISSUES_REST_MAXPAGES" ;; esac
    echo $((maxp * 100 + 1))
}
_issues_rest_list() {
    local repo="$1" state="$2" label="$3" limit="$4" filt="$5" mode="${6:-strict}"
    local rs gs page_n=1 remaining total=0 q first last nrows seps rawn taken kept acc="" page prog
    local t start now left rc maxp capped=0 host
    _issues_repo_parse "$repo" || { echo "kanban-issues: refusing repo '$(printf '%s' "$repo" | tr -c 'A-Za-z0-9._:/-' '?')' -- want [HOST/]OWNER/REPO" >&2; return 1; }
    case "$state" in open|closed|all) ;; *) echo "kanban-issues: refusing state '${state}' -- want open|closed|all" >&2; return 1 ;; esac
    case "$limit" in ''|*[!0-9]*|0) limit=30 ;; esac
    case "${ISSUES_REST_MAXPAGES:-}" in ''|*[!0-9]*|0*) maxp=100 ;; *) maxp="$ISSUES_REST_MAXPAGES" ;; esac
    rs=$(printf '\036'); gs=$(printf '\035')
    q="repos/${_issues_ir_slug}/issues?state=${state}&per_page=100"
    host="$_issues_ir_host"
    [ -n "$label" ] && q="${q}&labels=$(_issues_urlenc "$label")"
    # one line, so a gh call logs as one line (a filter must not end in a "# comment")
    prog=". as \$all | [.[] | select(.pull_request | not)] as \$rows | (\$all | length), (\$rows[] | ${_ISSUES_REST_PROJ} | \"\\u001e\", ((${filt}) | if type == \"string\" then gsub(\"[\\u001d\\u001e]\"; \"\") else tojson end)), \"\\u001d\" + (\$rows | length | tostring)"
    t=$(_issues_read_timeout)
    start=$(date +%s)
    while :; do
        now=$(date +%s)
        left=$((t - (now - start)))
        if [ "$left" -lt 1 ]; then
            echo "gh timed out after ${t}s (ISSUES_TIMEOUT)" >&2
            return 124
        fi
        remaining=$((limit - total))
        rc=0
        page=$(_issues_gh_read_for "$left" "$t" api ${host:+--hostname "$host"} "${q}&page=${page_n}" --jq "$prog") || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        first="${page%%$'\n'*}"
        last="${page##*$'\n'}"
        case "$first" in
            ''|*[!0-9]*)
                echo "kanban-issues: unexpected REST page header '$(printf '%s' "$first" | cut -c1-60 | tr -c '[:print:]' '?')' from gh api" >&2
                return 1 ;;
        esac
        rawn="$first"
        nrows="${last#"$gs"}"
        case "$last" in "$gs"[0-9]*) ;; *) nrows="" ;; esac
        case "$nrows" in ''|*[!0-9]*) nrows="" ;; esac
        seps=$(printf '%s\n' "$page" | grep -c "^${rs}\$" || true)
        if [ -z "$nrows" ] || [ "$seps" != "$nrows" ] || [ "$nrows" -gt "$rawn" ]; then
            echo "kanban-issues: incomplete REST page ${page_n} from gh api (end marker missing or row count mismatch) -- refusing a partial list" >&2
            return 1
        fi
        # keep this page's rows, at most <remaining>; the trailing x keeps the last row's newlines
        kept=$(printf '%s\n' "$page" | awk -v rs="$rs" -v gs="$gs" -v rem="$remaining" \
            'NR == 1 || substr($0, 1, 1) == gs { next } $0 == rs { n++; next } n <= rem { print }'; printf x)
        acc="${acc}${kept%x}"
        taken="$nrows"
        [ "$taken" -gt "$remaining" ] && taken="$remaining"
        total=$((total + taken))
        [ "$total" -ge "$limit" ] && break
        [ "$rawn" -lt 100 ] && break
        if [ "$page_n" -ge "$maxp" ]; then
            if [ "$mode" = partial ]; then
                echo "kanban-issues: warning -- stopped after ${page_n} page(s) (${rawn} raw items on the last; up to $((page_n * 100)) raw items read, pull requests included) with the list unfinished; using the ${total} row(s) read" >&2
                capped=1
                break
            fi
            echo "kanban-issues: stopped after ${page_n} page(s) ($((page_n * 100)) raw items, pull requests included) with the list unfinished -- refusing a truncated list; narrow the query (a label, a state)" >&2
            return 1
        fi
        page_n=$((page_n + 1))
    done
    printf '%s' "$acc"
    [ "$capped" -eq 1 ] && return 3
    return 0
}
_issues_rest_view() {
    local repo="$1" num="$2"
    _issues_repo_parse "$repo" || { echo "kanban-issues: refusing repo '$(printf '%s' "$repo" | tr -c 'A-Za-z0-9._:/-' '?')' -- want [HOST/]OWNER/REPO" >&2; return 1; }
    case "$num" in ''|*[!0-9]*) echo "kanban-issues: refusing issue number '$(printf '%s' "$num" | tr -c '0-9' '?')'" >&2; return 1 ;; esac
    _issues_gh_read api ${_issues_ir_host:+--hostname "$_issues_ir_host"} "repos/${_issues_ir_slug}/issues/${num}" --jq "${_ISSUES_REST_PROJ} | (${3})"
}

# _kanban_issues_repo -- resolve the Issues-plane owner/repo. KANBAN_ISSUES_REPO
# env wins outright over config (it stays an override ABOVE config); else devloop_config kanban.repo; else derive from the
# working tree's `origin` remote (GitHub URLs only -- this whole plane talks
# to GitHub's API). Empty output (rc 1) means genuinely unresolvable -- the
# caller must report that plainly, not guess.
_kanban_issues_repo() {
    if [ -n "${KANBAN_ISSUES_REPO:-}" ]; then
        printf '%s\n' "$KANBAN_ISSUES_REPO"
        return 0
    fi
    local v root url
    v=$(devloop_config kanban.repo 2>/dev/null) || v=""
    if [ -n "$v" ]; then
        printf '%s\n' "$v"
        return 0
    fi
    root=$(_kanban_repo_root) || return 1
    url=$(git -C "$root" remote get-url origin 2>/dev/null) || return 1
    v=$(printf '%s' "$url" | sed -E \
        -e 's#^git@github\.com:##' \
        -e 's#^https://github\.com/##' \
        -e 's#^ssh://git@github\.com/##' \
        -e 's#\.git$##')
    [ -n "$v" ] || return 1
    printf '%s\n' "$v"
}

_issues_cache_file() {
    local root
    root=$(_kanban_repo_root) || return 1
    printf '%s' "$root/.claude/.issues-ready-cache.tsv"
}

# _issues_cache_ensure_gitignore -- the ready cache is tier-c machine state: regenerated on every successful fetch, it must
# never get committed. A repo that predates this line (or never ran
# `/maxine-agents:init --refresh` to pick up init-generate.sh's own
# .claude/.*.tsv pattern) would otherwise get its tree dirtied on the very
# first fetch. Ensures the literal
# entry itself, called from the writer so coverage doesn't depend on the
# consumer having re-run init-generate.sh. Same idiom as init-generate.sh's
# ensured-entries block: touch-then-grep-qxF-then-append, quiet, idempotent
# (a second call is a no-op once the line exists). Tolerates a missing or
# read-only .gitignore (or an unwritable repo root) by no-op-ing -- this is
# best-effort bookkeeping, and must never fail the fetch it rides along
# with.
#
# `git check-ignore -q <cache-path>` is the single source of
# truth for "already ignored" (no pattern parsing in shell). rc 0 => some rule
# (e.g. a covering `.claude/.*.tsv` glob) already ignores the path: return
# without touching anything, so a tracked .gitignore is never dirtied by a
# redundant line. rc 1 => a work tree that does not ignore it: append the
# line and print ONE stderr line naming the edit, so the dirty tree is
# explained. Any other rc (128: root is not a git work tree, or git itself
# failed) means the ignore state is unknowable; fall back to the previous
# behaviour (append, quietly -- with no work tree there is nothing to
# commit), and never fail the fetch.
_issues_cache_ensure_gitignore() {
    local root gi rc line='.claude/.issues-ready-cache.tsv'
    root=$(_kanban_repo_root) || return 0
    gi="$root/.gitignore"
    # "Already ignored" includes machine-local rules (core.excludesFile,
    # .git/info/exclude), so a tracked entry may then legitimately be absent.
    # $line is relative to -C "$root", so a relative KANBAN_ROOT is safe.
    git -C "$root" check-ignore -q "$line" 2>/dev/null
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    touch "$gi" 2>/dev/null
    [ -w "$gi" ] || return 0
    if ! grep -qxF "$line" "$gi" 2>/dev/null; then
        # Terminate an unterminated last rule first, or the append would glue
        # onto it and corrupt it (if-form: safe under set -e).
        if [ -s "$gi" ] && [ -n "$(tail -c1 "$gi" 2>/dev/null)" ]; then
            printf '\n' >> "$gi" 2>/dev/null
        fi
        if printf '%s\n' "$line" >> "$gi" 2>/dev/null && [ "$rc" -eq 1 ]; then
            echo "kanban-issues: added $line to .gitignore -- commit it" >&2
        fi
    fi
    return 0
}

# _issues_mkerr -- print a fresh private stderr-capture file (mktemp, never a
# predictable pid-named path: a planted symlink in a shared TMPDIR could
# redirect the write). Rc 1 when none can be created; callers
# fail closed. The caller removes it. A SOURCED lib: no trap, per-call rm.
_issues_mkerr() {
    mktemp "${TMPDIR:-/tmp}/kanban-issues-err.XXXXXX" 2>/dev/null
}

# _issues_fetch -- one Issues query per state bucket, emitted as TSV:
#   backlog<TAB><csv-of-labels>   (open  + state:backlog)
#   done<TAB><csv-of-labels>      (closed + state:done)
# On success the fresh result is emitted directly (never round-tripped
# through the cache) and the cache is refreshed best-effort. On query
# failure the cache is replayed with a warning naming gh's stderr + the
# snapshot age; no cache => return 1 loudly.
_issues_fetch() {
    local repo cache gh_err out_backlog out_done snapshot cache_tmp n
    repo=$(_kanban_issues_repo) || { echo "kanban-issues: cannot resolve the Issues repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)" >&2; return 1; }
    cache=$(_issues_cache_file) || return 1
    # stderr capture only: when no private file can be made, discard it (never a predictable name)
    gh_err=$(_issues_mkerr) || gh_err=/dev/null
    if out_backlog=$(_issues_rest_list "$repo" open "state:backlog" 500 \
            '[.labels[].name] | join(",")' 2>"$gh_err") \
       && out_done=$(_issues_rest_list "$repo" closed "state:done" 1000 \
            '[.labels[].name] | join(",")' 2>>"$gh_err"); then
        [ "$gh_err" = /dev/null ] || rm -f "$gh_err"
        n=$(printf '%s' "$out_backlog" | grep -c . || true)
        [ "$n" -ge 500 ] && echo "# kanban-issues: warning -- backlog query returned the --limit (${n}); results may be truncated" >&2
        n=$(printf '%s' "$out_done" | grep -c . || true)
        [ "$n" -ge 1000 ] && echo "# kanban-issues: warning -- done query returned the --limit (${n}); dep resolution may be missing older done cards" >&2
        snapshot=$(
            [ -n "$out_backlog" ] && printf '%s\n' "$out_backlog" | sed 's/^/backlog\t/'
            [ -n "$out_done" ]    && printf '%s\n' "$out_done"    | sed 's/^/done\t/'
            true
        )
        cache_tmp="${cache}.tmp.$$"
        if mkdir -p "$(dirname "$cache")" 2>/dev/null \
           && printf '%s\n' "$snapshot" > "$cache_tmp" 2>/dev/null \
           && mv "$cache_tmp" "$cache" 2>/dev/null; then
            _issues_cache_ensure_gitignore
        else
            rm -f "$cache_tmp" 2>/dev/null
            echo "kanban-issues: warning -- could not refresh cache at ${cache}; the offline fallback will stay stale" >&2
        fi
        printf '%s\n' "$snapshot"
        return 0
    fi
    local gh_said cache_age=""
    gh_said=$(tail -2 "$gh_err" 2>/dev/null | tr '\n' ' ')
    [ "$gh_err" = /dev/null ] || rm -f "$gh_err"
    if [ -f "$cache" ]; then
        local mtime now
        mtime=$(stat -c %Y "$cache" 2>/dev/null || stat -f %m "$cache" 2>/dev/null || echo "")
        case "$mtime" in *[!0-9]*) mtime="" ;; esac
        now=$(date +%s)
        [ -n "$mtime" ] && cache_age=", $(((now - mtime) / 60)) min old"
        echo "# drift: issues query failed -- using cached snapshot (${cache}${cache_age}); this ready list may be STALE. gh said: ${gh_said:-<no stderr>}" >&2
        cat "$cache"
        return 0
    fi
    echo "# kanban-issues: Issues query failed and no cached snapshot -- cannot compute Issues-backed ready. gh said: ${gh_said:-<no stderr>}" >&2
    return 1
}

# _issues_label_value <csv> <key> -- every value of `<key>:<value>` labels
# in a comma-separated label list, one per line. Builtins only: the ready scan calls it several times per card.
_issues_label_value() {
    local rest="$1," item
    while [ -n "$rest" ]; do
        item=${rest%%,*}
        rest=${rest#*,}
        case "$item" in "$2":*) printf '%s\n' "${item#"$2":}" ;; esac
    done
}

# _issues_all_card_ids -- every id:<ID> label value across the WHOLE tracker,
# --state all, NO state-label filter. Exists solely for id-mint safety
# (file-card.sh): _issues_fetch's snapshot is deliberately state-bucketed
# (open backlog + closed done) for ready/board semantics, which leaves three
# id-bearing populations invisible to a mint that reuses it -- open
# staged/in-progress/review cards, and any state-anomalous card (e.g. an
# Issue closed by external cleanup while still labeled state:backlog: a re-run would re-mint its
# id, and kanban.sh stage's overwrite guard would refuse it). Minting must be immune
# to state incoherence: enumerate ids unconditionally. Fails loud (rc 1) on
# a query failure -- caller decides; NEVER silently returns a partial list.
_issues_all_card_ids() {
    local repo out n
    repo=$(_kanban_issues_repo) || { echo "kanban-issues: cannot resolve the Issues repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)" >&2; return 1; }
    out=$(_issues_rest_list "$repo" all "" 1000 \
        '.labels[].name | select(startswith("id:")) | ltrimstr("id:")' strict 2>&1) || {
        echo "kanban-issues: --state all id enumeration failed: $(printf '%s' "$out" | tail -1)" >&2
        return 1
    }
    n=$(printf '%s' "$out" | grep -c . || true)
    [ "$n" -ge 1000 ] && echo "# kanban-issues: warning -- id enumeration returned the --limit (${n}); older ids may be missing from mint safety" >&2
    printf '%s\n' "$out"
}

# issues_card_ready_verdict <labels-csv> <done-ids> -- verdict string for
# one backlog issue: ready | claimed | dep-blocked:<id> | gate-blocked:<gate>
# | caps-blocked | min-blocked | no-id. min-blocked is judged last: a
# min:<spec> label the installed plugin does not meet, on a card otherwise ready.
issues_card_ready_verdict() {
    local labels="$1" done_ids="$2" id dep gate reqs deps_out gates_out
    id=$(_issues_label_value "$labels" id | head -1)
    [ -n "$id" ] || { echo "no-id"; return; }
    if _kanban_claimed "$id"; then echo "claimed"; return; fi
    deps_out=$(_issues_label_value "$labels" depends)
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        printf '%s\n' "$done_ids" | grep -qx "$dep" \
            || { echo "dep-blocked:${dep}"; return; }
    done <<EOF
$deps_out
EOF
    gates_out=$(_issues_label_value "$labels" gate)
    while IFS= read -r gate; do
        [ -z "$gate" ] && continue
        gate_ok_value "$id" "$gate" || { echo "gate-blocked:${gate}"; return; }
    done <<EOF
$gates_out
EOF
    reqs=$(_issues_label_value "$labels" requires)
    caps_satisfied_labels "$reqs" || { echo "caps-blocked"; return; }
    issues_card_min_ok "$labels" || { echo "min-blocked"; return; }
    echo "ready"
}

# issues_card_min_ok <labels-csv> -- rc 0 iff every min:<spec> label is met.
issues_card_min_ok() {
    local specs
    specs=$(_issues_label_value "$1" min)
    [ -n "$specs" ] || return 0
    ! devloop_min_unmet_lines "x" "$specs" >/dev/null
}

# issues_card_min_lines <labels-csv> <id> -- the update-and-reload line per unmet min:<spec>.
issues_card_min_lines() {
    local specs
    specs=$(_issues_label_value "$1" min)
    [ -n "$specs" ] || return 0
    devloop_min_unmet_lines "$2" "$specs" || true
}

# issues_list_ready -- the Issues-backed twin of list_ready: every ready
# backlog id, rarest-first (same _label_weight sum, then id).
issues_list_ready() {
    local snapshot done_ids labels id spec lbl verdict backlog_out reqs_out
    snapshot=$(_issues_fetch) || return 1
    # each done card's first id: value, in one process
    done_ids=$(printf '%s\n' "$snapshot" | awk 'index($0, "done\t") == 1 {
        n = split(substr($0, 6), l, ",")
        for (i = 1; i <= n; i++) if (index(l[i], "id:") == 1) { print substr(l[i], 4); break }
    }')
    backlog_out=$(printf '%s\n' "$snapshot" | sed -n $'s/^backlog\t//p')
    {
        # in this pipeline's subshell, so the table ends with the scan
        _kanban_ref_table_load
        while IFS= read -r labels; do
            [ -n "$labels" ] || continue
            verdict=$(issues_card_ready_verdict "$labels" "$done_ids")
            if [ "$verdict" = "no-id" ]; then
                echo "# kanban-issues: warning -- backlog issue with no id: label skipped (labels: ${labels})" >&2
                continue
            fi
            if [ "$verdict" = "min-blocked" ]; then
                issues_card_min_lines "$labels" "$(_issues_label_value "$labels" id | head -1)" >&2
                continue
            fi
            [ "$verdict" = "ready" ] || continue
            id=$(_issues_label_value "$labels" id | head -1)
            spec=0
            reqs_out=$(_issues_label_value "$labels" requires)
            while IFS= read -r lbl; do
                [ -z "$lbl" ] && continue
                spec=$((spec + $(_label_weight "$lbl")))
            done <<EOF
$reqs_out
EOF
            printf '%s\t%s\n' "$spec" "$id"
        done <<EOF
$backlog_out
EOF
    } | sort -k1,1nr -k2,2 | cut -f2-
}

# =============================================================================
# Issues-backed WRITE path.
#
# kanban.sh's --source=issues mutations call issues_upsert_card (full
# create-or-update from a card file) or the state-only helpers below
# (issues_set_state / issues_clear_gate_label) for a caller that must not
# require a local kanban/ file to exist at all. A gh failure here is the
# caller's ONLY mutation attempt, so it is LOUD (ISSUES_LAST_ERROR set) and
# callers must return non-zero -- a kanban state change that didn't happen
# must not look like it did.
# =============================================================================

# _issues_number_for_id <id> -- the issue number carrying label id:<id> (any
# state), or empty if none exists yet (=> issues_upsert_card should CREATE).
# Exit status is load-bearing: nonzero means the LOOKUP ITSELF failed
# (gh down/unauthed/bad repo) -- callers must not treat that as "no issue
# exists yet", or a transient failure silently mints a duplicate mirror.
_issues_number_for_id() {
    local id="$1" repo
    repo=$(_kanban_issues_repo) || return 1
    _issues_rest_list "$repo" all "id:${id}" 1 '.number'
}

# _issues_numbers_for_id <id> -- EVERY Issue number (any state) carrying label id:<id>, ascending, one
# per line; empty when none. A STRICT live REST read (a failed or capped read is rc != 0 with nothing
# on stdout) and never the ready cache -- the id-mint's collision check decides on it.
_issues_numbers_for_id() {
    local id="$1" repo out
    repo=$(_kanban_issues_repo) || return 1
    out=$(_issues_rest_list "$repo" all "id:${id}" 1000 '.number' strict) || return 1
    printf '%s\n' "$out" | grep -E '^[0-9]+$' | sort -n || true
}

# _issues_done_number_for_id <id> -- the CLOSED issue number carrying label
# id:<id>, or empty if none is closed. Backs claim-card.sh's "claiming an id
# that matches an already-done card" advisory.
_issues_done_number_for_id() {
    local id="$1" repo
    repo=$(_kanban_issues_repo) || return 1
    _issues_rest_list "$repo" closed "id:${id}" 1 '.number'
}

# _issues_wait_visible <id> [retries] [delay-seconds] -- bounded poll for a
# just-created Issue to become visible via its own id: label lookup (the
# exact query the update path uses to decide create-vs-update). GitHub's
# issue list/search index can lag a `gh issue create` by seconds; a caller
# that releases a mint claim immediately lets a concurrent file-card.sh
# invocation -- whose own mint scan reads that SAME lagged index -- silently
# re-mint this exact id. Callers MUST NOT release the claim ref when this
# returns 1: the held ref is what actually prevents reuse.
_issues_wait_visible() {
    local id="$1"
    local retries="${2:-${FILE_CARD_VISIBILITY_RETRIES:-10}}"
    local delay="${3:-${FILE_CARD_VISIBILITY_DELAY:-2}}"
    local attempt=0 num
    while [ "$attempt" -lt "$retries" ]; do
        if num=$(_issues_number_for_id "$id" 2>/dev/null) && [ -n "$num" ]; then
            return 0
        fi
        attempt=$((attempt + 1))
        [ "$attempt" -lt "$retries" ] && sleep "$delay"
    done
    return 1
}

# _issues_card_title <file> <id> -- the first `# ...` heading after the
# front-matter, else a bare "<id>" fallback.
_issues_card_title() {
    local file="$1" id="$2" t
    t=$(awk '
        BEGIN { s = 0 }
        NR==1 && /^---/ { s = 1; next }
        s==1 && /^---/  { s = 2; next }
        s==2 && /^# /   { sub(/^# /, ""); print; exit }
    ' "$file")
    [ -n "$t" ] && printf '%s' "$t" || printf '%s' "$id"
}

# _issues_card_body <file> -- everything AFTER the closing front-matter
# `---`, 1:1. A legacy card with no front-matter falls back to the whole
# file content so its text still makes it onto the Issue.
_issues_card_body() {
    local file="$1" body
    body=$(awk '
        BEGIN { s = 0 }
        NR==1 && /^---/ { s = 1; next }
        s==1 && /^---/  { s = 2; next }
        s==2 { print }
    ' "$file")
    if [ -z "$body" ] && [ -s "$file" ]; then
        cat "$file"
    else
        printf '%s' "$body"
    fi
}

# _issues_labels_for <file> <state> -- every label the card's front-matter
# maps to, one per line: id/state/epic/kind/gate/model/requires:*/depends:*/min:*.
_issues_labels_for() {
    local file="$1" state="$2" id epic kind gate model lbl reqs_out deps_out
    id=$(_kanban_card_id "$file")
    epic=$(card_field "$file" epic)
    kind=$(card_field "$file" kind)
    gate=$(card_field "$file" gate)
    model=$(card_field "$file" model)
    [ -n "$id" ]    && printf 'id:%s\n' "$id"
    printf 'state:%s\n' "$state"
    [ -n "$epic" ]  && printf 'epic:%s\n' "$epic"
    if card_kind_valid "$kind"; then printf 'kind:%s\n' "$kind"; fi
    [ -n "$gate" ]  && printf 'gate:%s\n' "$gate"
    [ -n "$model" ] && printf 'model:%s\n' "$model"
    reqs_out=$(card_requires "$file")
    while IFS= read -r lbl; do
        [ -n "$lbl" ] && printf 'requires:%s\n' "$lbl"
    done <<EOF
$reqs_out
EOF
    deps_out=$(card_deps "$file")
    while IFS= read -r lbl; do
        [ -n "$lbl" ] && printf 'depends:%s\n' "$lbl"
    done <<EOF
$deps_out
EOF
    # minPlugin: -> one min:<plugin>>=<version> label per spec
    deps_out=$(card_min_specs "$file")
    while IFS= read -r lbl; do
        [ -n "$lbl" ] && printf 'min:%s\n' "$lbl"
    done <<EOF
$deps_out
EOF
}

# _issues_ensure_labels <newline-list> -- best-effort idempotent label
# creation (gh issue create/edit reject a label that doesn't already exist).
# Failure here is NOT fatal on its own -- the create/edit call that follows
# is what issues_upsert_card actually reports.
_issues_ensure_labels() {
    local labels="$1" lbl repo
    repo=$(_kanban_issues_repo) || return 0
    while IFS= read -r lbl; do
        [ -n "$lbl" ] || continue
        gh label create "$lbl" -R "$repo" --color ededed >/dev/null 2>&1 || true
    done <<EOF
$labels
EOF
}

# ISSUES_LAST_ERROR -- set by issues_upsert_card (and friends) on failure;
# callers fold gh's captured stderr into their one-line warning.
ISSUES_LAST_ERROR=""
# ISSUES_LAST_ACTION -- set on SUCCESS to "created" or "updated".
ISSUES_LAST_ACTION=""
# ISSUES_LAST_NUMBER -- set on SUCCESS to the Issue number written (file-card.sh's post-filing
# id re-check needs to know which of several same-id Issues is its own).
ISSUES_LAST_NUMBER=""

# issues_upsert_card <file> <state> -- create-or-update the Issue for
# <file>'s id: fresh labels + body 1:1 + open/closed per <state> (done =>
# closed, anything else => open/reopened). Returns 0 on success; 1 with
# gh's stderr captured in $ISSUES_LAST_ERROR on any failure -- this function
# never touches the file side.
issues_upsert_card() {
    local file="$1" state="$2" repo
    local id title body labels labels_csv num err created=0
    local remove_args=()
    ISSUES_LAST_ERROR=""
    ISSUES_LAST_ACTION=""
    ISSUES_LAST_NUMBER=""
    command -v gh >/dev/null 2>&1 || { ISSUES_LAST_ERROR="gh not found on PATH"; return 1; }
    repo=$(_kanban_issues_repo) || { ISSUES_LAST_ERROR="cannot resolve the Issues repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)"; return 1; }
    id=$(_kanban_card_id "$file")
    [ -n "$id" ] || { ISSUES_LAST_ERROR="card has no resolvable id: $file"; return 1; }
    title=$(_issues_card_title "$file" "$id")
    body=$(_issues_card_body "$file")
    labels=$(_issues_labels_for "$file" "$state")
    labels_csv=$(printf '%s\n' "$labels" | paste -sd, -)
    _issues_ensure_labels "$labels"

    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! num=$(_issues_number_for_id "$id" 2>"$err"); then
        ISSUES_LAST_ERROR="issue lookup failed: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi

    if [ -z "$num" ]; then
        local out
        if ! out=$(gh issue create -R "$repo" --title "$title" --body "$body" \
                --label "$labels_csv" 2>"$err"); then
            ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null); rm -f "$err"
            return 1
        fi
        num=$(printf '%s\n' "$out" | grep -oE '[0-9]+$' | tail -1)
        if [ -z "$num" ]; then
            ISSUES_LAST_ERROR="gh issue create produced no parseable issue number (output: ${out})"
            rm -f "$err"
            return 1
        fi
        created=1
        devloop_access_lock "$repo" "$num"   # no-op unless access.lockConversations
    else
        # Refuse to overwrite an Issue whose title doesn't match the card
        # being staged -- a mint/claim race can hand two DIFFERENT cards the
        # same id: label; landing here believing #$num is our own card would
        # silently clobber the first card's body + labels. `|| true` is
        # load-bearing under callers' `set -e`: a bare failed assignment
        # would abort instead of degrading to "can't verify, don't block".
        local cur_title
        cur_title=$(_issues_rest_view "$repo" "$num" '.title' 2>/dev/null || true)
        if [ -n "$cur_title" ] && [ "$cur_title" != "$title" ]; then
            ISSUES_LAST_ERROR="refusing to overwrite #${num} (id:${id}): its title \"${cur_title}\" does not match the card being staged (\"${title}\") -- looks like a DIFFERENT card reused this id (mint/claim race); resolve manually instead of restaging"
            rm -f "$err"
            return 1
        fi

        local cur cur_labels c
        if ! cur=$(_issues_rest_view "$repo" "$num" \
                '[.labels[].name] | join(",")' 2>"$err"); then
            ISSUES_LAST_ERROR="label read failed for #${num}: $(cat "$err" 2>/dev/null)"
            rm -f "$err"
            return 1
        fi
        cur_labels=$(printf '%s' "$cur" | tr ',' '\n')
        while IFS= read -r c; do
            [ -z "$c" ] && continue
            case "$c" in
                kind:*)
                    # a file with no kind: must not wipe the kind the Issue already records
                    if printf '%s\n' "$labels" | grep -q '^kind:'; then
                        printf '%s\n' "$labels" | grep -qxF "$c" || remove_args+=(--remove-label "$c")
                    fi
                    ;;
                id:* | state:* | epic:* | gate:* | model:* | requires:* | depends:* | min:*)
                    printf '%s\n' "$labels" | grep -qxF "$c" || remove_args+=(--remove-label "$c")
                    ;;
            esac
        done <<EOF
$cur_labels
EOF
        if ! gh issue edit "$num" -R "$repo" --body "$body" \
                --add-label "$labels_csv" "${remove_args[@]+"${remove_args[@]}"}" >"$err" 2>&1; then
            ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null); rm -f "$err"
            return 1
        fi
    fi
    rm -f "$err" 2>/dev/null

    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if [ "$state" = "done" ]; then
        if ! gh issue close "$num" -R "$repo" >/dev/null 2>"$err"; then
            ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null); rm -f "$err"
            return 1
        fi
    elif [ "$created" != "1" ]; then
        if ! gh issue reopen "$num" -R "$repo" >/dev/null 2>"$err"; then
            ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null); rm -f "$err"
            return 1
        fi
    fi
    rm -f "$err" 2>/dev/null
    # shellcheck disable=SC2034 # outcome global, read by the sourcing script (see the header)
    ISSUES_LAST_ACTION=$([ "$created" = "1" ] && echo "created" || echo "updated")
    # shellcheck disable=SC2034 # outcome global, read by the sourcing script
    ISSUES_LAST_NUMBER="$num"
    return 0
}

# issues_set_state <id> <state> -- update ONLY the mirrored Issue's state:*
# label + open/closed status (no body/title rewrite) for an id that ALREADY
# has a mirror Issue. Backs `kanban.sh move --source=issues`.
issues_set_state() {
    local id="$1" state="$2" repo num err cur cur_labels c
    local remove_args=()
    ISSUES_LAST_ERROR=""
    command -v gh >/dev/null 2>&1 || { ISSUES_LAST_ERROR="gh not found on PATH"; return 1; }
    repo=$(_kanban_issues_repo) || { ISSUES_LAST_ERROR="cannot resolve the Issues repo"; return 1; }
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! num=$(_issues_number_for_id "$id" 2>"$err"); then
        ISSUES_LAST_ERROR="issue lookup failed: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    if [ -z "$num" ]; then
        ISSUES_LAST_ERROR="no Issue found for id:${id} -- nothing to move"
        rm -f "$err"
        return 1
    fi
    if ! cur=$(_issues_rest_view "$repo" "$num" \
            '[.labels[].name] | join(",")' 2>"$err"); then
        ISSUES_LAST_ERROR="label read failed for #${num}: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    cur_labels=$(printf '%s' "$cur" | tr ',' '\n')
    while IFS= read -r c; do
        [ -z "$c" ] && continue
        case "$c" in
            state:*) [ "$c" = "state:${state}" ] || remove_args+=(--remove-label "$c") ;;
        esac
    done <<EOF
$cur_labels
EOF
    rm -f "$err"
    _issues_ensure_labels "state:${state}"
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! gh issue edit "$num" -R "$repo" --add-label "state:${state}" \
            "${remove_args[@]+"${remove_args[@]}"}" >"$err" 2>&1; then
        ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null)
        rm -f "$err"
        return 1
    fi
    rm -f "$err"
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if [ "$state" = "done" ]; then
        if ! gh issue close "$num" -R "$repo" >/dev/null 2>"$err"; then
            ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null)
            rm -f "$err"
            return 1
        fi
    else
        if ! gh issue reopen "$num" -R "$repo" >/dev/null 2>"$err"; then
            ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null)
            rm -f "$err"
            return 1
        fi
    fi
    rm -f "$err" 2>/dev/null
    return 0
}

# issues_clear_gate_label <id> -- best-effort: remove any gate:* label from
# the mirrored Issue for <id>. The refs/maxine-agents/gate-clear/<id> ref is the ACTUAL
# shared gate-open signal -- this only keeps a mirrored Issue's DISPLAYED
# labels from lying about a gate that's already clear. A no-op (success) when
# <id> has no mirror Issue yet, or no gate:* label is present.
issues_clear_gate_label() {
    local id="$1" repo num err cur cur_labels c
    local remove_args=()
    ISSUES_LAST_ERROR=""
    command -v gh >/dev/null 2>&1 || { ISSUES_LAST_ERROR="gh not found on PATH"; return 1; }
    repo=$(_kanban_issues_repo) || { ISSUES_LAST_ERROR="cannot resolve the Issues repo"; return 1; }
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! num=$(_issues_number_for_id "$id" 2>"$err"); then
        ISSUES_LAST_ERROR="issue lookup failed: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    if [ -z "$num" ]; then
        rm -f "$err"
        return 0
    fi
    if ! cur=$(_issues_rest_view "$repo" "$num" \
            '[.labels[].name] | join(",")' 2>"$err"); then
        ISSUES_LAST_ERROR="label read failed for #${num}: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    rm -f "$err"
    cur_labels=$(printf '%s' "$cur" | tr ',' '\n')
    while IFS= read -r c; do
        [ -z "$c" ] && continue
        case "$c" in
            gate:*) remove_args+=(--remove-label "$c") ;;
        esac
    done <<EOF
$cur_labels
EOF
    [ ${#remove_args[@]} -eq 0 ] && return 0
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! gh issue edit "$num" -R "$repo" "${remove_args[@]}" >"$err" 2>&1; then
        ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null)
        rm -f "$err"
        return 1
    fi
    rm -f "$err" 2>/dev/null
    return 0
}

# issues_body_only <id> -- print ONLY the Issue body -- never labels/
# metadata/comments (context economy: never let a raw issue view
# payload reach agent context on the golden path). Backs `kanban.sh show`.
issues_body_only() {
    local id="$1" repo num err
    command -v gh >/dev/null 2>&1 || { echo "kanban-issues: gh not found on PATH" >&2; return 1; }
    repo=$(_kanban_issues_repo) || { echo "kanban-issues: cannot resolve the Issues repo" >&2; return 1; }
    err=$(_issues_mkerr) || { echo "kanban-issues: cannot create a private temp file (mktemp)" >&2; return 1; }
    if ! num=$(_issues_number_for_id "$id" 2>"$err"); then
        echo "kanban-issues: issue lookup failed for ${id}: $(cat "$err" 2>/dev/null)" >&2
        rm -f "$err"
        return 1
    fi
    if [ -z "$num" ]; then
        echo "kanban-issues: no Issue found for id:${id}" >&2
        rm -f "$err"
        return 1
    fi
    if ! _issues_rest_view "$repo" "$num" '.body' 2>"$err"; then
        echo "kanban-issues: could not read Issue #${num} body for ${id}: $(cat "$err" 2>/dev/null)" >&2
        rm -f "$err"
        return 1
    fi
    rm -f "$err" 2>/dev/null
}

# =============================================================================
# Issues-backed AUDIT (read-only): the
# filing path above (issues_upsert_card -> _issues_labels_for) derives
# depends:<id> labels from a card's depends_on: front-matter correctly WHEN
# that path is actually used -- but a card can still reach the tracker with
# its depends_on: info stuck in the Issue BODY instead: broken front-matter
# fencing in the source file (_issues_card_body's own fallback then posts
# the WHOLE raw file, front-matter and all, as the body -- see that
# function's header), or an Issue hand-crafted straight via `gh issue
# create`/the web UI, bypassing issues_upsert_card entirely. Either way the
# body carries a depends_on: the labels never got told about, which an orchestrator would otherwise have to notice and fix by hand. This section is the
# independent, read-only cross-check that catches it without relying on
# every future write going through the correct path.
# =============================================================================

# _audit_body_depends <body-text> -- extract depends_on: ids from a raw
# Issue BODY string (not a card file -- this lib has no local checkout to
# read a front-matter-fenced file from). Finds the FIRST line matching
# (optionally indented) `depends_on:` -- a front-matter leftover stranded in
# the posted body, per the section header above -- and parses its `[A, B]`
# value with the same bracket/comma/whitespace idiom kanban-lib.sh's
# card_deps uses on a real file. Empty output (not an error, rc 0) when the
# body has no such line at all -- that is the normal, healthy shape for
# every card actually filed through issues_upsert_card, since
# _issues_card_body strips the front-matter before it is ever posted.
_audit_body_depends() {
    local body="$1" raw
    raw=$(printf '%s\n' "$body" | sed -n 's/^[[:space:]]*depends_on:[[:space:]]*//p' | head -1)
    [ -n "$raw" ] || return 0
    raw="${raw#[}"
    raw="${raw%]}"
    printf '%s' "$raw" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true
}

# issues_audit_dependency_labels -- for every OPEN Issue carrying an id:
# label, diff the ids named by a stray depends_on: line in its BODY (empty
# when absent -- see _audit_body_depends) against its ACTUAL depends:<id>
# labels; an Issue whose body never mentions depends_on: at all is skipped
# entirely (nothing to reconcile, not a clean match of an empty set -- see
# the section header). Prints one "drift: <id> (#<num>) -- ..." line per
# disagreement found, in EITHER direction, to stdout. Returns 1 iff at least
# one drifted Issue was found, OR ANY lookup failed -- the top-level
# enumeration (gh absent, repo unresolvable, the list call erroring) OR a
# per-issue body/labels fetch (each counted and warned about individually,
# never silently treated as "nothing to reconcile") -- an audit that
# silently under-reports because it could not fetch is worse than a loud
# non-zero exit; 0 iff every checked Issue was actually fetched AND its body
# and labels agree (including "nothing needed checking").
issues_audit_dependency_labels() {
    local repo out n num errf capped=0 enum_rc
    command -v gh >/dev/null 2>&1 || { echo "kanban-issues: audit -- gh not found on PATH" >&2; return 1; }
    repo=$(_kanban_issues_repo) || { echo "kanban-issues: audit -- cannot resolve the Issues repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)" >&2; return 1; }
    # the enumeration's stderr is kept apart from its rows: a page-cap warning must never be read as
    # an issue number; it is re-printed, and a capped enumeration ends the audit INCOMPLETE
    errf=$(mktemp "${TMPDIR:-/tmp}/kanban-issues-audit-err.XXXXXX") || { echo "kanban-issues: audit -- cannot create a temp file" >&2; return 1; }
    enum_rc=0
    out=$(_issues_rest_list "$repo" open "" 500 \
        'select([.labels[].name] | any(startswith("id:"))) | .number' partial 2>"$errf") || enum_rc=$?
    case "$enum_rc" in
        0) ;;
        3) capped=1 ;;   # the cap, signalled by the return code (rows are still printed)
        *)
            echo "kanban-issues: audit -- issue enumeration failed: $(tail -1 "$errf")" >&2
            rm -f "$errf"
            return 1 ;;
    esac
    cat "$errf" >&2
    rm -f "$errf"
    n=$(printf '%s\n' "$out" | grep -c . || true)
    [ "$n" -ge 500 ] && echo "# kanban-issues: warning -- audit issue enumeration returned the --limit (${n}); results may be incomplete" >&2

    local checked=0 fetch_failed=0 drift=0 body body_rc labels_csv labels_rc id label_deps body_deps d
    while IFS= read -r num; do
        [ -n "$num" ] || continue
        checked=$((checked + 1))
        body=$(_issues_rest_view "$repo" "$num" '.body' 2>/dev/null); body_rc=$?
        labels_csv=$(_issues_rest_view "$repo" "$num" '[.labels[].name] | join(",")' 2>/dev/null); labels_rc=$?
        if [ "$body_rc" -ne 0 ] || [ "$labels_rc" -ne 0 ]; then
            echo "kanban-issues: audit -- warning: could not fetch issue #${num} (body_rc=${body_rc} labels_rc=${labels_rc}) -- skipped, NOT counted as clean" >&2
            fetch_failed=$((fetch_failed + 1))
            continue
        fi
        id=$(_issues_label_value "$labels_csv" id | head -1)
        [ -n "$id" ] || id="#${num}"
        body_deps=$(_audit_body_depends "$body")
        [ -n "$body_deps" ] || continue
        label_deps=$(_issues_label_value "$labels_csv" depends)
        while IFS= read -r d; do
            [ -z "$d" ] && continue
            printf '%s\n' "$label_deps" | grep -qxF "$d" || {
                echo "drift: ${id} (#${num}) -- depends_on ${d} appears in the body but no depends:${d} label is set"
                drift=1
            }
        done <<EOF
$body_deps
EOF
        while IFS= read -r d; do
            [ -z "$d" ] && continue
            printf '%s\n' "$body_deps" | grep -qxF "$d" || {
                echo "drift: ${id} (#${num}) -- depends:${d} label is set but ${d} is not named in the body's depends_on:"
                drift=1
            }
        done <<EOF
$label_deps
EOF
    done <<EOF
$out
EOF
    if [ "$drift" -eq 0 ] && [ "$fetch_failed" -eq 0 ] && [ "$capped" -eq 0 ]; then
        echo "kanban-issues: audit clean -- ${checked} open id-labeled issue(s) checked, no body/label depends_on drift"
        return 0
    fi
    [ "$capped" -gt 0 ] && echo "kanban-issues: audit -- the issue enumeration hit the page cap (${checked} issue(s) checked, more exist) -- this run is INCOMPLETE, not clean" >&2
    [ "$fetch_failed" -gt 0 ] && echo "kanban-issues: audit -- ${fetch_failed} of ${checked} issue(s) could not be fetched (see warnings above) -- this run is INCOMPLETE, not clean" >&2
    return 1
}

# =============================================================================
# Small readers/writers for kanban-recovery.sh.
# =============================================================================

# _issues_labels_csv_for_id <id> -- the label CSV of the Issue carrying
# id:<id> (any state), for a caller that needs an original card's metadata
# straight from its Issues mirror when no local kanban/ file exists.
_issues_labels_csv_for_id() {
    local id="$1" repo num err
    ISSUES_LAST_ERROR=""
    command -v gh >/dev/null 2>&1 || { ISSUES_LAST_ERROR="gh not found on PATH"; return 1; }
    repo=$(_kanban_issues_repo) || { ISSUES_LAST_ERROR="cannot resolve the Issues repo"; return 1; }
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! num=$(_issues_number_for_id "$id" 2>"$err"); then
        ISSUES_LAST_ERROR="issue lookup failed: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    if [ -z "$num" ]; then
        ISSUES_LAST_ERROR="no Issue found for id:${id}"
        rm -f "$err"
        return 1
    fi
    if ! _issues_rest_view "$repo" "$num" \
            '[.labels[].name] | join(",")' 2>"$err"; then
        ISSUES_LAST_ERROR="label read failed for #${num}: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    rm -f "$err" 2>/dev/null
    return 0
}

# issues_append_body_note <id> <note-text> -- read the mirror Issue's
# current body, append a blank line + <note-text>, write it back. Backs
# kanban-recovery.sh handoff's "append the superseded-by note" step.
issues_append_body_note() {
    local id="$1" note="$2" repo num err cur new
    ISSUES_LAST_ERROR=""
    command -v gh >/dev/null 2>&1 || { ISSUES_LAST_ERROR="gh not found on PATH"; return 1; }
    repo=$(_kanban_issues_repo) || { ISSUES_LAST_ERROR="cannot resolve the Issues repo"; return 1; }
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! num=$(_issues_number_for_id "$id" 2>"$err"); then
        ISSUES_LAST_ERROR="issue lookup failed: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    if [ -z "$num" ]; then
        ISSUES_LAST_ERROR="no Issue found for id:${id} -- nothing to append to"
        rm -f "$err"
        return 1
    fi
    if ! cur=$(_issues_rest_view "$repo" "$num" '.body' 2>"$err"); then
        ISSUES_LAST_ERROR="body read failed for #${num}: $(cat "$err" 2>/dev/null)"
        rm -f "$err"
        return 1
    fi
    rm -f "$err"
    new=$(printf '%s\n\n%s\n' "$cur" "$note")
    err=$(_issues_mkerr) || { ISSUES_LAST_ERROR="cannot create a private temp file (mktemp)"; return 1; }
    if ! gh issue edit "$num" -R "$repo" --body "$new" >"$err" 2>&1; then
        # shellcheck disable=SC2034 # outcome global, read by the sourcing script (see the header)
        ISSUES_LAST_ERROR=$(cat "$err" 2>/dev/null)
        rm -f "$err"
        return 1
    fi
    rm -f "$err" 2>/dev/null
    return 0
}

# issues_kanban_init -- `kanban.sh init` issues-mode leg: idempotent
# label-vocabulary bootstrap for a fresh Issues-backed kanban repo, so the
# five-state model + the promotion/candidate labels are visible/filterable
# in the GitHub UI before any card exists (docs/kanban-schema.md's "Two
# backends, one contract" + "Card front-matter" sections are the source of
# this vocabulary -- keep in sync by hand, it's a short fixed list).
# Referenced by name from claim-card.sh's "no kanban plane initialized"
# notice. Best-effort per label (mirrors _issues_ensure_labels): a single
# `gh label create` failure (an existing label included) never aborts the rest of the bootstrap. Returns
# 1 only when the Issues repo itself can't be resolved or `gh` is absent --
# both skip-with-notice conditions for the caller, never a hard requirement.
issues_kanban_init() {
    local repo lbl created=0 failed=0
    command -v gh >/dev/null 2>&1 || { echo "kanban-init: gh not on PATH -- skipping issues-mode label bootstrap (labels are created lazily per-card either way)" >&2; return 1; }
    repo=$(_kanban_issues_repo) || { echo "kanban-init: cannot resolve the Issues repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)" >&2; return 1; }
    for lbl in state:backlog state:staged state:in-progress state:review state:done state:promoted candidate:plugin; do
        if gh label create "$lbl" -R "$repo" --color ededed >/dev/null 2>&1; then
            created=$((created + 1))
        else
            failed=$((failed + 1))
        fi
    done
    echo "kanban-init: issues mode -- ${created} created, ${failed} not created (already present or failed) on ${repo}"
    return 0
}
