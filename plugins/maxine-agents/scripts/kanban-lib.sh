# shellcheck shell=bash
# scripts/kanban-lib.sh — files-backend kanban engine + backend-shared readiness primitives. SOURCED, not executed.
# bash-3.2 safe (no declare -A, mapfile, ${var^^} or process substitution). Pure bash + git + perl (a portable alarm(): macOS
# ships no GNU `timeout`); no jq of its own (jq enters only via lib/config.sh, sourced below).
# Card front-matter (a flat YAML block fenced by `---`, all keys optional):
#   id: <authoritative card id> (absent -> ${name%%-*}) | epic: <group> | depends_on: [ID, ID] | gate: "<gate>" (grammar:
#   docs/kanban-schema.md) | requires: [label, label] (capability labels, see caps_satisfied) | model: <tier> (routing hint, NOT read here)
# A card is READY iff: it is in kanban/backlog/, unclaimed (no refs/maxine-agents/claim/<id>, in EITHER claim backend: _kanban_claimed),
# every depends_on id is in kanban/done/ on origin/main, its gate is clear, and its requires: labels are satisfied. Readiness is
# computed, never stored; a card without front-matter is actionable iff unclaimed.
# _kanban_repo_root delegates to lib/config.sh's _devloop_repo_root (the git-common-dir anchor), honoring a KANBAN_ROOT override for
# worktree-scoped kanban.sh commits. _agent_caps reads ONLY $CLAUDE_AGENT_CAPS; _label_weight is a uniform 1 per label.
# _kanban_claimed checks the CLAIM_GH_REPO gh-api backend when that env var is set (as claim-card.sh does), else git ls-remote on origin.

_kanban_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$_kanban_lib_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_kanban_lib_dir/../lib/claim-tombstone.sh"
# devloop_bounded: every FETCH here runs under it. A git killed by _kanban_git_tb's SIGALRM
# mid ref-transaction leaves refs/maxine-agents-cache/claim/<id>.lock in the checkout, after which a plain
# `git fetch origin` there fails with "cannot lock ref"; devloop_bounded TERMs (git removes its locks)
# then KILLs. The read-only ls-remote / log / ls-tree calls stay on _kanban_git_tb.
# shellcheck source=/dev/null
. "$_kanban_lib_dir/../lib/bounded.sh"
# a card's minimum plugin version (minPlugin: / min:<spec>) is a readiness input
# shellcheck source=/dev/null
. "$_kanban_lib_dir/../lib/plugin-version.sh"
# _KANBAN_SKIP_MIN=1 is set only as a prefix on the inner card_ready probes below (list_ready,
# refs_list_ready), never by a caller: one inherited from the environment is dropped here.
unset _KANBAN_SKIP_MIN
# The default-branch memo is this process's own answer; one inherited from the environment is dropped, not trusted.
unset _KANBAN_DEFAULT_BRANCH
# The ref table is read by this process (_kanban_ref_table_load); one inherited from the environment could forge "unclaimed".
unset _KANBAN_REF_TABLE _KANBAN_REF_TABLE_SET

# _kanban_repo_root -- the kanban plane's root (worktree-correct). Honors an
# explicit KANBAN_ROOT override (kanban.sh sets this to the cwd's worktree
# toplevel so a kanban transition commits to THAT worktree's branch, not
# necessarily the main checkout) -- unset -> _devloop_repo_root's anchor.
_kanban_repo_root() {
    if [ -n "${KANBAN_ROOT:-}" ]; then
        printf '%s\n' "$KANBAN_ROOT"
        return 0
    fi
    _devloop_repo_root
}

# _kanban_require_optin -- exit 3 with one line unless the repo carries .claude/maxine-agents.json or the old .claude/dev-loop.json (at the kanban root
# or the main checkout). The write scripts call it before any commit, push or ref, so an un-opted repo stays inert.
_kanban_require_optin() {
    local r
    for r in "$(_kanban_repo_root 2>/dev/null)" "$(_devloop_repo_root 2>/dev/null)"; do
        [ -n "$r" ] && { [ -f "$r/.claude/maxine-agents.json" ] || [ -f "$r/.claude/dev-loop.json" ]; } && return 0
    done
    echo "maxine-agents: this repo has not opted in; run /maxine-agents:init" >&2
    exit 3
}

# _kanban_default_branch -- the repo's default branch short name ("master", "release/main", ...), built on
# devloop_default_base (origin/HEAD first) with the leading "origin/" stripped; prints "main" when the resolver
# cannot answer. The answer is kept in _KANBAN_DEFAULT_BRANCH
# (the resolver can call ls-remote, and dep_done runs once per dependency): a caller on a hot path runs
# `_kanban_default_branch >/dev/null` in its own shell first, since a $( ) call cannot set the parent's variable.
# shellcheck source=/dev/null
. "$_kanban_lib_dir/../lib/doc-only.sh"
_kanban_default_branch() {
    if [ -z "${_KANBAN_DEFAULT_BRANCH:-}" ]; then
        local root b
        root=$(_kanban_repo_root 2>/dev/null) || root=.
        b=$(cd "$root" 2>/dev/null && devloop_default_base 2>/dev/null) || b=""
        # Only origin is spoken to: another remote's answer is dropped. A name that begins with a dash would be
        # read by git as an option, one git does not accept as a branch name is no branch, and one holding any
        # character outside [A-Za-z0-9._/-] (a `;`, `$`, a backtick, a leading `+` that a refspec reads as force)
        # is not safe to print in a copy-and-run remedy or use as a refspec: all give "main".
        case "$b" in
        (origin/*) b=${b#origin/} ;;
        (*) b="" ;;
        esac
        case "$b" in
        (-*|@*|*[!A-Za-z0-9._/-]*) b="" ;;
        esac
        if [ -n "$b" ] && ! git check-ref-format --branch "$b" >/dev/null 2>&1; then b=""; fi
        _KANBAN_DEFAULT_BRANCH=${b:-main}
    fi
    printf '%s\n' "$_KANBAN_DEFAULT_BRANCH"
}

# Time-boxed git (3s). Portable box: macOS ships no GNU `timeout`; perl's
# alarm does (perl ships with macOS).
_kanban_git_tb() {
    perl -e 'alarm 3; exec @ARGV' git "$@" 2>/dev/null
}

# _kanban_ref_table_load -- read every claim and gate-clear ref on origin in ONE ls-remote, so a scan over
# every card costs one round trip, not one per card. Sets globals: call it in the shell that scans, and
# only in a subshell that ends with the scan, or a later claim decision reads a stale table. A failed read
# leaves the table empty: every card in that scan then looks unclaimed and every manual gate shut, so a
# reader of the ready list errs toward listing more cards; `claim` re-checks the ref at claim time.
_kanban_ref_table_load() {
    _KANBAN_REF_TABLE=$(_kanban_git_tb ls-remote origin 'refs/maxine-agents/claim/*' 'refs/maxine-agents/gate-clear/*') \
        || _KANBAN_REF_TABLE=""
    _KANBAN_REF_TABLE_SET=1
}

# _kanban_ls_remote <ref> -- what `git ls-remote origin <ref>` prints: the loaded table's lines that the
# pattern matches (the whole ref, or its tail from a slash), else a live read.
_kanban_ls_remote() {
    if [ "${_KANBAN_REF_TABLE_SET:-}" = 1 ]; then
        # every match ends a line with <ref>; most cards have none, and this answers them without a process
        case "${_KANBAN_REF_TABLE}"$'\n' in *"$1"$'\n'*) ;; *) return 0 ;; esac
        printf '%s\n' "$_KANBAN_REF_TABLE" \
            | awk -v r="$1" '$2 == r || (length($2) > length(r) && substr($2, length($2) - length(r)) == "/" r)'
        return 0
    fi
    _kanban_git_tb ls-remote origin "$1"
}

# card_field <file> <key> -- print one front-matter value (surrounding
# quotes stripped), or empty if absent / no front-matter.
card_field() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    awk -v k="$key" '
        NR==1 && $0!="---" { exit }
        NR==1 { infm=1; next }
        infm && $0=="---" { exit }
        infm {
            idx=index($0, ":")
            if (idx>0) {
                fkey=substr($0,1,idx-1); gsub(/^[ \t]+|[ \t]+$/,"",fkey)
                if (fkey==k) {
                    val=substr($0,idx+1); gsub(/^[ \t]+|[ \t]+$/,"",val)
                    gsub(/^["'\'']|["'\'']$/,"",val)
                    print val; exit
                }
            }
        }
    ' "$file"
}

# card_deps <file> -- print depends_on ids, one per line (empty if none).
card_deps() {
    local raw
    raw=$(card_field "$1" depends_on)
    raw="${raw#[}"
    raw="${raw%]}"
    printf '%s' "$raw" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true
}

# card_requires <file> -- print the card's requires: capability labels, one
# per line (empty if none/absent). Same [a, b] parsing as card_deps.
card_requires() {
    local raw
    raw=$(card_field "$1" requires)
    raw="${raw#[}"
    raw="${raw%]}"
    printf '%s' "$raw" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true
}

# card_min_specs <file> -- the card's minPlugin: specs, one per line
# (`maxine-agents>=0.6.0`; list form `[maxine-agents>=0.6.0, swift-gates>=0.3.0]`).
card_min_specs() {
    devloop_min_specs "$(card_field "$1" minPlugin)"
}

# card_min_ok <file> -- rc 0 iff every minPlugin: spec is met by the installed
# plugin (no minPlugin: is always met; an unknown installed version never is).
card_min_ok() {
    local specs
    specs=$(card_min_specs "$1")
    [ -n "$specs" ] || return 0
    ! devloop_min_unmet_lines "x" "$specs" >/dev/null
}

# card_min_lines <file> <id> -- the update-and-reload line for each unmet spec.
card_min_lines() {
    local specs
    specs=$(card_min_specs "$1")
    [ -n "$specs" ] || return 0
    devloop_min_unmet_lines "$2" "$specs" || true
}

# card_title_stdin -- the ONE definition of "a card's title": the first
# `# ` heading AFTER any front-matter block, read from stdin. Every backend
# and probe must agree on this or the planes disagree about card identity
# (a front-matter line like `# a yaml comment` is NOT a title; a probe that
# reads it produces phantom duplicate pairs).
card_title_stdin() {
    awk '
        NR==1 && $0 == "---" { infm=1; next }
        infm && $0 == "---"  { infm=0; next }
        infm                  { next }
        /^# /                 { sub(/^# /, ""); print; exit }
    '
}

# card_title_file <file> -- card_title_stdin against a path.
card_title_file() {
    [ -r "$1" ] || return 1
    card_title_stdin < "$1"
}

# _kanban_card_id <file> -- front-matter id, or the legacy ${name%%-*} fallback.
_kanban_card_id() {
    local file="$1" id name
    id=$(card_field "$file" id)
    if [ -z "$id" ]; then
        name=$(basename "$file" .md)
        id="${name%%-*}"
    fi
    printf '%s' "$id"
}

# card_file <id> -- path of the card whose front-matter id == <id>, searched
# across all states under <root>/kanban/. Front-matter id is authoritative.
card_file() {
    local id="$1" root d f
    root=$(_kanban_repo_root) || return 1
    for d in backlog staged in-progress review "done"; do
        [ -d "$root/kanban/$d" ] || continue
        for f in "$root/kanban/$d"/*.md; do
            [ -e "$f" ] || continue
            if [ "$(card_field "$f" id)" = "$id" ]; then
                printf '%s' "$f"
                return 0
            fi
        done
    done
    return 1
}

# CARD_KINDS -- the closed set a card's kind: front-matter field (and kind:<k> label) may hold.
# shellcheck disable=SC2034 # read by file-card.sh, which sources this file
CARD_KINDS="feature fix harness docs chore decision"

# card_kind_valid <kind> -- rc 0 iff <kind> is one of CARD_KINDS.
card_kind_valid() {
    case "$1" in (feature|fix|harness|docs|chore|decision) return 0 ;; esac
    return 1
}

# _card_kind_word <word> -- the kind a legacy type or label word stands for, empty when none.
_card_kind_word() {
    case "$1" in
        (feature|fix|harness|docs|chore|decision) printf '%s' "$1" ;;
        (bug|review) printf fix ;;
        (test|hardening|perf|prevention) printf harness ;;
        (refactor) printf chore ;;
        (doc) printf docs ;;
    esac
}

# card_kind_from <labels> <body> <id> -- the kind from evidence, never a guess. A kind:<k> label is a
# recorded kind and prints bare. Otherwise the first hit of: the body's **Type:** line, a legacy label,
# a specific id prefix (BUG, CHORE, DOC; never the generic FIX every card shares), prints
# `<kind> derived`; no evidence prints `unclassified`. <labels> is comma- or newline-separated.
card_kind_from() {
    local labels="$1" body="$2" id="$3" l t k=""
    labels=$(printf '%s' "$labels" | tr ',' '\n')
    l=$(printf '%s\n' "$labels" | sed -n 's/^kind://p' | head -1)
    if card_kind_valid "$l"; then printf '%s\n' "$l"; return 0; fi
    t=$(printf '%s\n' "$body" | sed -n 's/^[[:space:]]*\**Type:\**[[:space:]]*\**[[:space:]]*\([A-Za-z-]*\).*$/\1/p' | head -1 | tr '[:upper:]' '[:lower:]')
    k=$(_card_kind_word "$t")
    if [ -z "$k" ]; then
        while IFS= read -r l; do
            k=$(_card_kind_word "$l")
            [ -z "$k" ] || break
        done <<LABELS
$labels
LABELS
    fi
    if [ -z "$k" ]; then
        case "$id" in
            (BUG[0-9-]*) k=fix ;;
            (CHORE*) k=chore ;;
            (DOC*) k=docs ;;
        esac
    fi
    if [ -n "$k" ]; then printf '%s derived\n' "$k"; else printf 'unclassified\n'; fi
}

# card_kind <id> -- the card's kind via card_kind_from: the front-matter kind: of a files card, else the
# labels and body of the Issue carrying id:<id> (needs kanban-issues-lib.sh sourced), else unclassified.
card_kind() {
    local id="$1" f k labels="" body="" repo num
    if f=$(card_file "$id") && [ -n "$f" ]; then
        k=$(card_field "$f" kind)
        if card_kind_valid "$k"; then printf '%s\n' "$k"; return 0; fi
        body=$(cat "$f")
    elif command -v _issues_number_for_id >/dev/null 2>&1 \
        && repo=$(_kanban_issues_repo 2>/dev/null) \
        && num=$(_issues_number_for_id "$id" 2>/dev/null) && [ -n "$num" ]; then
        labels=$(_issues_rest_view "$repo" "$num" '[.labels[].name] | join(",")' 2>/dev/null) || labels=""
        body=$(_issues_rest_view "$repo" "$num" '.body' 2>/dev/null) || body=""
    fi
    card_kind_from "$labels" "$body" "$id"
}

# _agent_caps -- this agent's capability label set, one per line (empty if
# unknown). Reads ONLY $CLAUDE_AGENT_CAPS (comma/space separated) -- no
# probe-script tiering (see the deviation note at the top of this file).
# Empty output => "capabilities unknown" => caps_satisfied degrades to
# capable (a missing probe layer must never block work).
_agent_caps() {
    [ -n "${CLAUDE_AGENT_CAPS:-}" ] || return 0
    printf '%s' "$CLAUDE_AGENT_CAPS" \
        | tr ', ' '\n\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;/^$/d' | sort -u
}

# caps_satisfied <file> -- true iff the card's requires: labels are a subset
# of this agent's capabilities. A card requiring nothing is satisfied by
# anyone; unknown agent caps => treated as capable (safe degrade).
caps_satisfied() {
    caps_satisfied_labels "$(card_requires "$1")"
}

# caps_satisfied_labels <newline-list> -- the same predicate on a bare label
# list, so a non-file card source (Issues labels) can share it.
caps_satisfied_labels() {
    local reqs="$1" caps req
    [ -z "$reqs" ] && return 0
    caps=$(_agent_caps)
    [ -z "$caps" ] && return 0
    while IFS= read -r req; do
        [ -z "$req" ] && continue
        printf '%s\n' "$caps" | grep -qx "$req" || return 1
    done <<EOF
$reqs
EOF
    return 0
}

# _kanban_claimed <id> -- true iff the card is held: a claim ref exists AND is
# not a tombstone (lib/claim-tombstone.sh), in whichever claim backend
# is active. CLAIM_GH_REPO set => the gh-api backend (mirrors claim-card.sh's own
# backend selection so the two can never disagree on "is this claimed"); else the
# git-push-on-origin backend. A ref whose message cannot be read counts as held;
# an ls-remote that fails counts as unclaimed. The git backend reads
# the claim commit by the sha ls-remote just returned: from the object database
# when it is there, else after ONE fetch of every claim ref per process
# (_MAXINE_AGENTS_CLAIMS_FETCHED), else after a fetch of that ref alone -- so a `ready`
# scan over many claimed cards costs one ls-remote each, not two round trips.
_kanban_claimed() {
    local id="$1"
    if [ -n "${CLAIM_GH_REPO:-}" ]; then
        command -v gh >/dev/null 2>&1 || return 1
        local sha msg
        # the exit status decides, not the output: gh prints an HTTP error's JSON body on stdout
        sha=$(gh api "repos/${CLAIM_GH_REPO}/git/ref/maxine-agents/claim/${id}" --jq '.object.sha' 2>/dev/null) || return 1
        [ -n "$sha" ] || return 1
        msg=$(gh api "repos/${CLAIM_GH_REPO}/git/commits/${sha}" --jq '.message' 2>/dev/null) || msg=""
        devloop_claim_is_tombstone "$msg" && return 1
        return 0
    fi
    local out sha msg
    out=$(_kanban_ls_remote "refs/maxine-agents/claim/${id}")
    [ -n "$out" ] || return 1
    sha=$(printf '%s\n' "$out" | awk -v r="refs/maxine-agents/claim/${id}" '$2 == r { print $1; exit }')
    [ -n "$sha" ] || return 0
    msg=$(_kanban_git_tb log -1 --format=%s "$sha" || true)
    if [ -z "$msg" ] && [ -z "${_MAXINE_AGENTS_CLAIMS_FETCHED:-}" ]; then
        _MAXINE_AGENTS_CLAIMS_FETCHED=1
        export _MAXINE_AGENTS_CLAIMS_FETCHED
        devloop_bounded 3 git fetch --quiet origin '+refs/maxine-agents/claim/*:refs/maxine-agents-cache/claim/*' </dev/null >/dev/null 2>&1 || true
        msg=$(_kanban_git_tb log -1 --format=%s "$sha" || true)
    fi
    if [ -z "$msg" ]; then
        devloop_bounded 3 git fetch --quiet origin "refs/maxine-agents/claim/${id}" </dev/null >/dev/null 2>&1 || true
        msg=$(_kanban_git_tb log -1 --format=%s "$sha" || true)
    fi
    devloop_claim_is_tombstone "$msg" && return 1
    return 0
}

# dep_done <id> -- true iff a card for <id> is in kanban/done/ on
# origin/main. Best-effort refresh, then read the last-known origin/main ref
# (offline-safe). Filename convention: <id>-*.md or <id>.md.
dep_done() {
    local id="$1" b
    _kanban_default_branch >/dev/null
    b=$_KANBAN_DEFAULT_BRANCH
    devloop_bounded 3 git fetch -- origin "$b" </dev/null >/dev/null 2>&1 || true
    _kanban_git_tb ls-tree -r --name-only "refs/remotes/origin/$b" kanban/done/ \
        | grep -qE "kanban/done/${id}(-[^/]*)?\.md$"
}

# gate_ok <file> -- true iff the card's gate is clear.
gate_ok() {
    gate_ok_value "$(_kanban_card_id "$1")" "$(card_field "$1" gate)"
}

# gate_ok_value <id> <gate-string> -- the same evaluator on bare values, so
# a non-file card source (an Issue's gate: label) can share it.
#   (empty)                => open
#   manual:<owner>         => open iff refs/maxine-agents/gate-clear/<id> exists
#   check:<script>         => open iff <repo>/<script> exits 0 (time-boxed)
#   not-before:<ISO8601>   => open iff now >= the timestamp
# Anything else fails closed.
gate_ok_value() {
    local id="$1" gate="$2"
    [ -z "$gate" ] && return 0
    case "$gate" in
        manual:*)
            local out
            out=$(_kanban_ls_remote "refs/maxine-agents/gate-clear/${id}")
            [ -n "$out" ]
            ;;
        check:*)
            local script root path
            script="${gate#check:}"
            root=$(_kanban_repo_root) || return 1
            path="$root/$script"
            [ -f "$path" ] || return 1
            perl -e 'alarm 10; exec @ARGV' bash "$path" >/dev/null 2>&1
            ;;
        not-before:*)
            local ts now_epoch ts_epoch
            ts="${gate#not-before:}"
            now_epoch=$(date -u +%s)
            ts_epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s 2>/dev/null \
                || date -u -d "$ts" +%s 2>/dev/null || echo "")
            [ -n "$ts_epoch" ] || return 1
            [ "$now_epoch" -ge "$ts_epoch" ]
            ;;
        *)
            return 1
            ;;
    esac
}

# card_ready <file> -- the one shared readiness predicate.
card_ready() {
    local file="$1" root id abs deps_out dep
    root=$(_kanban_repo_root) || return 1
    # Compare PHYSICAL paths on both sides:
    # the root comes back LOGICAL (_devloop_repo_root does `cd "$gc/.." &&
    # pwd`), while a card path built from `git rev-parse --show-toplevel`
    # -- escalate-card.sh's KANBAN_ROOT pin, and so its printed card path
    # -- is PHYSICAL. On macOS $TMPDIR sits under /var -> /private/var, so
    # the two differ for the same file and the prefix case below refused a
    # plainly READY card. `pwd -P` collapses both to one form.
    root_p=$(cd "$root" 2>/dev/null && pwd -P) || root_p="$root"
    abs="$(cd "$(dirname "$file")" 2>/dev/null && pwd -P)/$(basename "$file")"
    # Must be in backlog/ -- UNLESS the caller is iterating cards
    # materialized from origin/main into a temp dir (list_ready does this so
    # a stale working-tree checkout can't hide newer cards).
    # KANBAN_FROM_REF=1 skips this working-tree prefix check; every other
    # check below still runs against the real repo + origin/main.
    if [ "${KANBAN_FROM_REF:-}" != 1 ]; then
        case "$abs" in
            "$root_p/kanban/backlog/"*) ;;
            *) return 1 ;;
        esac
    fi
    id=$(_kanban_card_id "$file")
    _kanban_claimed "$id" && return 1
    # Legacy cards (no front-matter id): actionable iff unclaimed (and any minPlugin: met).
    [ -n "$(card_field "$file" id)" ] || { [ "${_KANBAN_SKIP_MIN:-}" = 1 ] || card_min_ok "$file"; return $?; }
    deps_out=$(card_deps "$file")
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        dep_done "$dep" || return 1
    done <<EOF
$deps_out
EOF
    gate_ok "$file" || return 1
    caps_satisfied "$file" || return 1
    # last, so the hidden-card line in list_ready only names cards ready but for the plugin
    [ "${_KANBAN_SKIP_MIN:-}" = 1 ] || card_min_ok "$file" || return 1
    return 0
}

# card_block_reasons <file> -- print human-readable reasons a backlog card
# is not ready (one per line). Backs claim's refusal message.
card_block_reasons() {
    local file="$1" id dep gate deps_out caps req reqs_out
    id=$(_kanban_card_id "$file")
    if _kanban_claimed "$id"; then
        echo "already claimed (claim/$id exists)"
    fi
    deps_out=$(card_deps "$file")
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        dep_done "$dep" || echo "waiting on $dep (not in done/ on origin/$(_kanban_default_branch))"
    done <<EOF
$deps_out
EOF
    gate=$(card_field "$file" gate)
    if [ -n "$gate" ] && ! gate_ok "$file"; then
        echo "gate not clear: $gate"
    fi
    caps=$(_agent_caps)
    if [ -n "$caps" ]; then
        reqs_out=$(card_requires "$file")
        while IFS= read -r req; do
            [ -z "$req" ] && continue
            printf '%s\n' "$caps" | grep -qx "$req" \
                || echo "missing capability: $req (not in this agent's CLAUDE_AGENT_CAPS)"
        done <<EOF
$reqs_out
EOF
    fi
    card_min_lines "$file" "$id"
}

# _label_weight <label> -- static specificity weight for one capability
# label. Uniform 1 in this generic plugin (specificity = count of requires:
# labels) -- see the deviation note at the top of this file.
_label_weight() {
    echo 1
}

# card_specificity <file> -- sum of the weights of the card's requires:
# labels (0 when it requires nothing). The rarest-first sort key.
card_specificity() {
    local file="$1" lbl sum=0 reqs_out
    reqs_out=$(card_requires "$file")
    while IFS= read -r lbl; do
        [ -z "$lbl" ] && continue
        sum=$((sum + $(_label_weight "$lbl")))
    done <<EOF
$reqs_out
EOF
    printf '%s' "$sum"
}

# list_ready -- print the id of every ready backlog card, rarest-first
# (specificity descending, then id ascending as a tie-break).
list_ready() {
    local root f backlog_dir tmp="" from_ref="" path paths_out staged=0
    root=$(_kanban_repo_root) || return 1
    backlog_dir="$root/kanban/backlog"
    # Read the backlog from origin/main (the authoritative kanban state),
    # not the local working tree, so a stale local checkout can't hide
    # newer cards or show already-done ones. Falls back to the working tree
    # when origin/main can't be resolved (fresh clone, offline, a hermetic
    # test repo with no origin/main).
    _kanban_default_branch >/dev/null
    if git -C "$root" rev-parse --verify --quiet "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH" >/dev/null 2>&1 \
        && tmp=$(mktemp -d 2>/dev/null) && [ -n "$tmp" ]; then
        paths_out=$(git -C "$root" ls-tree -r --name-only "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH" kanban/backlog 2>/dev/null | grep '\.md$' || true)
        while IFS= read -r path; do
            [ -n "$path" ] || continue
            if git -C "$root" show "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH:$path" > "$tmp/$(basename "$path")" 2>/dev/null; then
                staged=1
            fi
        done <<EOF
$paths_out
EOF
        if [ "$staged" = 1 ]; then
            backlog_dir="$tmp"
            from_ref=1
        fi
    fi
    {
        for f in "$backlog_dir"/*.md; do
            [ -e "$f" ] || continue
            if KANBAN_FROM_REF="$from_ref" card_ready "$f"; then
                printf '%s\t%s\n' "$(card_specificity "$f")" "$(_kanban_card_id "$f")"
            elif ! card_min_ok "$f" && KANBAN_FROM_REF="$from_ref" _KANBAN_SKIP_MIN=1 card_ready "$f"; then
                # ready but for the installed plugin -- one line on stderr per hidden card
                card_min_lines "$f" "$(_kanban_card_id "$f")" >&2
            fi
        done
    } | sort -k1,1nr -k2,2 | cut -f2-
    [ -n "$tmp" ] && rm -rf "$tmp"
    return 0
}

# _kanban_effective_source [explicit-token] -- resolve to "files",
# "issues", or "refs". Precedence: an explicit --source=X token (or the
# bare legacy word) > KANBAN_SOURCE env > devloop_config kanban.source >
# "issues" built-in default. Then: gh-absent auto-degrade -- when the
# resolved source is "issues" but `gh` is not on PATH, degrade to "files"
# with a one-line stderr notice (the zero-install floor: binding
# rule that the files backend is the no-gh fallback). "refs" needs no gh
# at all, so the degrade rule never touches it. rc 1 (nothing printed) on
# an unrecognized explicit token -- the caller dies with its own usage
# message.
_kanban_effective_source() {
    local explicit="${1:-}" source
    case "$explicit" in
        files|--source=files)   source=files ;;
        issues|--source=issues) source=issues ;;
        refs|--source=refs)     source=refs ;;
        "")
            source="${KANBAN_SOURCE:-}"
            [ -z "$source" ] && source=$(devloop_config kanban.source "issues")
            ;;
        *) return 1 ;;
    esac
    case "$source" in
        files|issues|refs) ;;
        *) return 1 ;;
    esac
    if [ "$source" = "issues" ] && ! command -v gh >/dev/null 2>&1; then
        echo "# kanban: gh not found on PATH -- degrading to --source=files" >&2
        source=files
    fi
    printf '%s\n' "$source"
}

# =============================================================================
# Reconcile-drift helpers, for kanban-backfill-issues.sh's --drift-only mode.
# The caller passes an explicit --since <sha> (no stamped freeze-marker file is read).
# =============================================================================

# _kanban_changed_files_since <root> <sha> -- every kanban/{backlog,staged,
# in-progress,review,done}/*.md file added or modified since <sha> (vs
# HEAD), one repo-root-relative path per line (empty if none).
_kanban_changed_files_since() {
    local root="$1" sha="$2"
    git -C "$root" diff --name-only "$sha" HEAD -- \
        kanban/backlog kanban/staged kanban/in-progress kanban/review kanban/done 2>/dev/null \
        | grep '\.md$' || true
}

# _kanban_sha256 <file> -- portable sha256 hex digest of <file>'s current
# content, or empty (never dies) when unreadable / no hash tool available.
_kanban_sha256() {
    local file="$1" out
    [ -r "$file" ] || return 0
    if command -v shasum >/dev/null 2>&1; then
        out=$(shasum -a 256 "$file" 2>/dev/null) || return 0
    elif command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum "$file" 2>/dev/null) || return 0
    else
        return 0
    fi
    [ -n "$out" ] || return 0
    printf '%s\n' "${out%% *}"
}

# _kanban_drift_sidecar_path <root> -- the reconciled-drift sidecar's path.
# Overridable via KANBAN_DRIFT_SIDECAR (self-tests only) so a hermetic
# fixture can point both writer and reader at one throwaway scratch file.
_kanban_drift_sidecar_path() {
    local root="$1"
    printf '%s\n' "${KANBAN_DRIFT_SIDECAR:-$root/.claude/.kanban-drift-reconciled}"
}

# _kanban_drift_record_reconciled <root> <repo-relative-path> -- record that
# <repo-relative-path> was just reconciled, at its CURRENT content hash.
# Replaces any existing line for the same path; fails open/silent on any
# I/O error (a best-effort nudge-suppressor, never fatal to the caller).
_kanban_drift_record_reconciled() {
    local root="$1" relpath="$2" sidecar hash tmp
    sidecar=$(_kanban_drift_sidecar_path "$root")
    hash=$(_kanban_sha256 "$root/$relpath")
    [ -n "$hash" ] || return 0
    mkdir -p "$(dirname "$sidecar")" 2>/dev/null || return 0
    tmp="${sidecar}.tmp.$$"
    if [ -f "$sidecar" ]; then
        awk -F'\t' -v p="$relpath" '$1 != p' "$sidecar" > "$tmp" 2>/dev/null || : > "$tmp"
    else
        : > "$tmp"
    fi
    printf '%s\t%s\n' "$relpath" "$hash" >> "$tmp"
    mv "$tmp" "$sidecar" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    return 0
}

# _kanban_drift_is_reconciled <root> <repo-relative-path> -- true iff the
# sidecar has a line for <repo-relative-path> whose recorded hash matches
# the file's CURRENT content hash. Fail-open: any missing sidecar/entry/
# hash-tool returns false ("not proven reconciled") -- suppression requires
# positive evidence, never absence of it.
_kanban_drift_is_reconciled() {
    local root="$1" relpath="$2" sidecar current_hash recorded
    sidecar=$(_kanban_drift_sidecar_path "$root")
    [ -f "$sidecar" ] || return 1
    current_hash=$(_kanban_sha256 "$root/$relpath")
    [ -n "$current_hash" ] || return 1
    recorded=$(awk -F'\t' -v p="$relpath" '$1 == p { print $2; found=1 } END { if (!found) exit 1 }' "$sidecar" 2>/dev/null) || return 1
    [ -n "$recorded" ] && [ "$recorded" = "$current_hash" ]
}
