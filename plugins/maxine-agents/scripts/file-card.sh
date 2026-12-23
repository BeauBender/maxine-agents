#!/bin/bash
# scripts/file-card.sh -- file a single ad-hoc backlog card end-to-end.
# Usage: file-card.sh [--prefix PREFIX | --id FULL-ID] --origin SLUG --file /path/to/card.md [options, see usage below]
# A card from a review names its finding; docs/review-contract.md says which findings get a card (review.findingDoor).
# PREFIX mode mints the next free <PREFIX><N> id (scanning kanban/ on the working tree and origin/main, plus
# the Issues plane's id:<prefix>N labels in issues mode) and claims it through claim-card.sh; a lost race
# retries the next number. FULL-ID mode claims the given id directly. The card file must live OUTSIDE the repo.
# It injects the id into the front matter, stages via kanban.sh, and (files mode) pull-rebases and pushes the
# kanban commit to origin/main before releasing the claim. Every mutation targets the MAIN checkout, which
# must be on 'main' (refused before any mutation otherwise); run it from any worktree.
# Exit 3: this repo has not opted in (no .claude/maxine-agents.json); nothing is written.
# Selftest: tests/check-file-card.sh
set -eu

script_dir=$(cd "$(dirname "$0")" && pwd)
MAX_RETRIES="${FILE_CARD_MAX_RETRIES:-10}"

die()  { printf 'file-card: %s\n' "$*" >&2; exit 1; }
info() { printf 'file-card: %s\n' "$*"; }

usage() {
    cat >&2 <<'USAGE'
Usage:
  file-card.sh [--prefix PREFIX] --origin SLUG --file /path/to/card.md [--kebab short-slug] [--source files|issues|refs]
  file-card.sh --id FULL-ID       --origin SLUG --file /path/to/card.md [--kebab short-slug] [--source files|issues|refs]

Options:
  --prefix PREFIX   numeric-suffix prefix (e.g. FIX). Default: the first
                    entry of the configured cardPrefixes (devloop_config).
  --id FULL-ID      full explicit card id (slug-style, e.g. CHORE-foo-bar)
  --file PATH       path to the authored card file (must be outside the repo)
  --kebab SLUG      short kebab filename slug (default: derived from card title)
  --source MODE     files|issues|refs -- which kanban.sh backend files the
                    card (default: KANBAN_SOURCE env, or devloop_config
                    kanban.source, or issues -- see kanban-lib.sh's
                    _kanban_effective_source)
  --origin SLUG     required: which flow filed this card -- an origin:SLUG label
                    in issues mode (best-effort) + a card_filed telemetry event
  --finding PASS:ID@COMMIT
                    with --origin review or pre-pr-review: the finding, as the
                    saved report of that commit names it (security:O1@1a2b3c4)
  --override TEXT   file a finding that gets no card all the same, for this reason
  --found-in ID     the card the fault was found in, a found-in:ID label; for a
                    finding it comes from the saved report

The card file must have YAML front-matter with: epic, depends_on, gate,
requires, model, kind (feature | fix | harness | docs | chore | decision). The id: field is injected by this script (do not set it).
Optional: minPlugin: maxine-agents>=0.6.0 (or a [list]) -- the minimum plugin
version an agent needs to pull the card.
USAGE
    exit 1
}

# ── Argument parsing (bash-3.2-safe, POSIX [ ] throughout) ──────────────────
prefix=""
full_id=""
card_file=""
kebab=""
source_arg=""
origin_slug=""
finding=""
override=""
found_in=""

# _is_card_id <text> -- the characters of a card id, and so of a label; a report's or a caller's text is nothing else
_is_card_id() {
    local LC_ALL=C
    case "$1" in (''|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) [ -n "${2:-}" ] || die "--prefix needs a value"; prefix="$2"; shift 2 ;;
        --id)     [ -n "${2:-}" ] || die "--id needs a value"; full_id="$2"; shift 2 ;;
        --file)   [ -n "${2:-}" ] || die "--file needs a path"; card_file="$2"; shift 2 ;;
        --kebab)  [ -n "${2:-}" ] || die "--kebab needs a value"; kebab="$2"; shift 2 ;;
        --source) [ -n "${2:-}" ] || die "--source needs files|issues|refs"; source_arg="--source=$2"; shift 2 ;;
        --source=*) source_arg="$1"; shift ;;
        --origin) [ -n "${2:-}" ] || die "--origin needs a slug"
                  case "$2" in *[!A-Za-z0-9._-]*) die "--origin slug must be [A-Za-z0-9._-]" ;; esac
                  origin_slug="$2"; shift 2 ;;
        --finding) [[ "${2:-}" =~ ^(correctness|security|spec):[A-Z][0-9]+@[0-9a-f]{7,64}$ ]] || die "--finding must be <pass>:<id>@<commit>, e.g. security:O1@1a2b3c4"
                  finding="$2"; shift 2 ;;
        --override) [ -n "${2:-}" ] || die "--override needs a reason"
                  override=$(printf '%s' "$2" | LC_ALL=C tr '[:cntrl:]' ' '); shift 2 ;;
        --found-in) _is_card_id "${2:-}" || die "--found-in must be a card id ([A-Za-z0-9._-])"
                  found_in="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$card_file" ] || usage
[ -f "$card_file" ] || die "card file not found: $card_file"
[ -z "$prefix" ] || [ -z "$full_id" ] || die "--prefix and --id are mutually exclusive"

# an inherited root cache could name another repo; the opt-in guard resolves the root afresh
unset _MAXINE_AGENTS_ROOT_CACHE

# ── Source the kanban libs (pure function/variable definitions -- zero gh
# invocations from sourcing alone; safe before anything below is resolved).
# shellcheck source=/dev/null
. "$script_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$script_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$script_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$script_dir/kanban-refs-lib.sh"

# ── Anchor to the main checkout (never reimplement -- kanban-lib.sh owns
# this; worktree-correct via git-common-dir, same as kanban.sh's own
# `root=$(_kanban_repo_root) || die "not inside a git repo"`).
root=$(_kanban_repo_root) || die "not inside a git repo"
export KANBAN_ROOT="$root"
_kanban_require_optin

# Fail loudly BEFORE any mutation (no claim minted, no card staged, no
# rebase) if the main checkout isn't parked on 'main'.
main_branch=$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null) \
    || die "cannot determine the main checkout's current branch at $root"
_kanban_default_branch >/dev/null
default_branch=$_KANBAN_DEFAULT_BRANCH
[ "$main_branch" = "$default_branch" ] || \
    die "main checkout at $root is on branch '$main_branch', not '$default_branch' -- refusing before any mutation (git -C \"$root\" checkout $default_branch first; if the remote's default branch was renamed, refresh the recorded one: git -C \"$root\" remote set-head origin -a)"

# ── Resolve the effective source mode EARLY (shared with kanban.sh/
# claim-card.sh -- picks up the gh-absent auto-degrade for free).
effective_source=$(_kanban_effective_source "$source_arg") \
    || die "invalid --source '${source_arg#--source=}' (want files|issues|refs)"
# Propagate to child claim-card.sh calls (they read the KANBAN_SOURCE env,
# not a --source flag) so an explicit files-mode parent can't have a child
# claim default back to issues.
export KANBAN_SOURCE="$effective_source"

# ── cardPrefixes parsing -- same bracket-strip idiom as card_deps/
# card_requires (kanban-lib.sh), plus a per-element quote-strip: devloop_
# config's array values are JSON-quoted (`["FIX","LOOP"]`, and jq -r
# pretty-prints a non-string result across multiple lines -- the strip
# below is newline-agnostic by construction) while depends_on:/requires:
# elements in a card's YAML front-matter are not.
_card_prefixes_list() {
    local raw
    raw=$(devloop_config cardPrefixes '["FIX"]')
    raw="${raw#[}"
    raw="${raw%]}"
    printf '%s' "$raw" | tr ',' '\n' \
        | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
        | sed 's/^"//;s/"$//' \
        | grep -v '^$' || true
}

if [ -z "$prefix" ] && [ -z "$full_id" ]; then
    prefix=$(_card_prefixes_list | head -1)
    [ -n "$prefix" ] || die "no cardPrefixes configured (devloop_config cardPrefixes) and no --prefix/--id given"
fi

# ── Front-matter validation (before claiming anything) ───────────────────────
# Checks for required fields: epic, depends_on, gate, requires, model, and a kind: from CARD_KINDS.
# id: is intentionally excluded here -- it will be injected.
validate_frontmatter() {
    local f="$1"
    local in_fm=0 fm_closed=0
    local has_epic=0 has_depends=0 has_gate=0 has_requires=0 has_model=0
    local lineno=0
    while IFS= read -r line; do
        lineno=$((lineno + 1))
        if [ "$lineno" -eq 1 ]; then
            if [ "$line" = "---" ]; then
                in_fm=1
            else
                die "card has no YAML front-matter (first line must be ---)"
            fi
            continue
        fi
        if [ "$in_fm" -eq 1 ] && [ "$line" = "---" ]; then
            fm_closed=1
            break
        fi
        if [ "$in_fm" -eq 1 ]; then
            case "$line" in
                epic:*)       has_epic=1 ;;
                depends_on:*) has_depends=1 ;;
                gate:*)       has_gate=1 ;;
                requires:*)   has_requires=1 ;;
                model:*)      has_model=1 ;;
            esac
        fi
    done < "$f"
    [ "$in_fm" -eq 1 ] || die "card has no YAML front-matter (missing opening ---)"
    [ "$fm_closed" -eq 1 ] || die "card front-matter not closed (missing closing ---)"
    local missing=""
    [ "$has_epic" -eq 1 ]     || missing="${missing} epic"
    [ "$has_depends" -eq 1 ]  || missing="${missing} depends_on"
    [ "$has_gate" -eq 1 ]     || missing="${missing} gate"
    [ "$has_requires" -eq 1 ] || missing="${missing} requires"
    [ "$has_model" -eq 1 ]    || missing="${missing} model"
    [ -z "$missing" ] || die "card is missing required front-matter fields:${missing}"
    local kind
    kind=$(card_field "$f" kind)
    [ -n "$kind" ] || die "card has no kind: -- add one of: ${CARD_KINDS// /, } (e.g. kind: fix)"
    card_kind_valid "$kind" || die "card kind: '$kind' is not one of: ${CARD_KINDS// /, }"
}

validate_frontmatter "$card_file"

# The optional minPlugin: field (a minimum plugin version, `maxine-agents>=0.6.0`,
# list form `[maxine-agents>=0.6.0, swift-gates>=0.3.0]`) must parse: a typo would otherwise
# hide the card from every agent (an unreadable minimum is never met).
# A minPlugin: key whose one line is empty (no value, or a multi-line YAML list below
# it, which card_field does not read) would demand nothing: refused, not filed open.
if awk 'NR==1 && $0!="---" { exit } NR==1 { next } $0=="---" { exit } /^minPlugin:/ { found=1 } END { exit !found }' "$card_file" \
    && [ -z "$(card_field "$card_file" minPlugin)" ]; then
    die "card minPlugin: has no value on its own line -- write it on one line, e.g. minPlugin: maxine-agents>=0.6.0 or minPlugin: [maxine-agents>=0.6.0, swift-gates>=0.3.0] (a multi-line YAML list is not read); drop the key for no minimum"
fi
_fc_min_specs=$(card_min_specs "$card_file")
if [ -n "$_fc_min_specs" ]; then
    while IFS= read -r _fc_spec; do
        [ -n "$_fc_spec" ] || continue
        devloop_min_parse "$_fc_spec" \
            || die "card minPlugin: entry '$_fc_spec' does not parse -- write it as <plugin>>=<version>, e.g. maxine-agents>=0.6.0"
    done <<FCMINEOF
$_fc_min_specs
FCMINEOF
fi

# ── The origin, and the door for review findings (before an id is taken) ─────
# loop-telemetry.sh is best effort: a missing or failing emit never changes an answer
# shellcheck source=/dev/null
. "$script_dir/loop-telemetry.sh" 2>/dev/null || true
_telemetry() { ! command -v emit >/dev/null 2>&1 || emit "$@" >/dev/null 2>&1 || true; }

door_mode=""; door_mark=""; door_note=""   # door_mark: the door:<mark> label; door_note: the card's line that explains it
_door_row() { _telemetry card_door "answer=$1" "reason=$2" "mode=$door_mode" "origin=$origin_slug" "finding=$finding"; }
_refuse()   { _door_row refused "$1"; die "refused: $1"; }

# _card_known <id> -- rc 0 iff the tracker was read and holds a card with exactly this id
_card_known() {
    local labels
    case "$effective_source" in
        issues) labels=$(_issues_rest_list "$(_kanban_issues_repo)" all "id:$1" 1 '.labels[].name' 2>/dev/null) || return 1
                printf '%s\n' "$labels" | grep -xF -- "id:$1" >/dev/null ;;
        refs)   refs_card_exists "$1" ;;
        *)      card_file "$1" >/dev/null ;;
    esac
}

# _door_decide -- prints "<filed|refused|overridden|unresolved> <reason>". The heading that holds the finding decides
# ($found_under; empty: not found, for the reason $lookup_why), and for a Blocker or an Important whether a review round is left.
_door_decide() {
    local why
    if [ -z "$finding" ]; then
        why="a card from a review names its finding: --finding <pass>:<id>@<commit>"
    else
        case "$found_under" in
            '')    echo "unresolved $lookup_why"; return ;;
            older) echo "filed an older fault"; return ;;
            notes) why="a Note gets no card, the pull request holds its text" ;;
            *)     if ! "$script_dir/review-stamp.sh" rounds "$report_card" >/dev/null 2>&1; then echo "filed no review round is left"; return; fi
                   why="fix it in this change, a review round is left" ;;
        esac
    fi
    if [ -n "$override" ]; then echo "overridden $override"; else echo "refused $why"; fi
}

# _door -- acts on the answer: one telemetry row, then file, file with a mark, or refuse
_door() {
    local decision answer why
    door_mode=$(devloop_config review.findingDoor report)
    case "$door_mode" in
        report|block) ;;
        off) return 0 ;;
        *) echo "file-card: review.findingDoor is '$door_mode', not report, block or off -- read as report" >&2; door_mode=report ;;
    esac
    decision=$(_door_decide); answer="${decision%% *}"; why="${decision#* }"
    case "$answer" in
        refused)
            [ "$door_mode" = report ] || _refuse "$why (--override \"<reason>\" files it all the same)"
            echo "file-card: this card would be refused with review.findingDoor \"block\": $why" >&2 ;;
        overridden) door_mark=override ;;
        unresolved) door_mark=unresolved ;;
    esac
    [ -z "$door_mark" ] || door_note="**door:$door_mark** $why"
    _door_row "$answer" "$why"
}

[ -n "$origin_slug" ] || _refuse "a card says where it came from: --origin <slug>, usually one of review, pre-pr-review, arch-review, harvest, reflect, friction, inform, promotion, adopt-scan, doc-regen, review-sample, work (found while working on a card, with --found-in) or owner (a person asked for it)"
[ -z "$found_in" ] || _card_known "$found_in" || _refuse "--found-in $found_in: the tracker holds no such card, or could not be read"
case "$origin_slug" in review|pre-pr-review)
    found_under=""; report_card=""; lookup_why=""
    if [ -n "$finding" ]; then
        if heading=$("$script_dir/review-stamp.sh" heading --head "${finding#*@}" --pass "${finding%@*}" 2>/dev/null); then
            found_under="${heading%%$'\t'*}"; report_card="${heading#*$'\t'}"
            if _is_card_id "$report_card" && _card_known "$report_card"; then found_in="$report_card"; fi
        else
            lookup_why="${heading:-the saved report could not be read}"
        fi
    fi
    _door ;;
esac

# ── Derive kebab from card title if not supplied ──────────────────────────────
# Ahead of ID minting so dest_filename is ready once an id is claimed.
if [ -z "$kebab" ]; then
    # Find the first "# " heading line after the front-matter.
    title_line=$(awk '
        BEGIN { s=0 }
        NR==1 && /^---/ { s=1; next }
        s==1 && /^---/ { s=2; next }
        s==2 && /^# /  { print; exit }
    ' "$card_file")
    # Strip "# " prefix, then optional "ID — " prefix (handles "# ABC12 — Title")
    title=$(printf '%s' "$title_line" \
        | sed 's/^# //' \
        | sed 's/^[A-Z][A-Z0-9_-]* — //')
    # Lower-case; collapse non-alphanumeric runs to single dash; strip edges
    kebab=$(printf '%s' "$title" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -cs 'a-z0-9' '-' \
        | sed 's/^-*//;s/-*$//')
    # Truncate to 50 chars to keep filenames manageable
    kebab="${kebab:0:50}"
    # Fallback if derivation produced nothing
    [ -n "$kebab" ] || kebab="card"
fi

# ── ID minting / claiming ─────────────────────────────────────────────────────
card_id=""
remint_note=""   # set by the collision re-mint (below): names the Issue and shared id if the re-mint cannot claim

# mint_card_id -- scan for the highest <PREFIX><N> and claim <PREFIX><N+1> (sets card_id). A
# function so the post-filing collision re-check (below) can re-mint through the very
# same live scan.
mint_card_id() {
    local highest_sources highest next attempt candidate issues_fetch_err issues_ids fetch_err refs_ids
    card_id=""   # never hand back a stale id: the guard at the end fires unless a claim below succeeds
    # Numeric-suffix mode: scan kanban/ (working tree + origin/main, time-
    # boxed) for the highest <PREFIX><N>, PLUS (issues mode) the tracker's
    # id: labels via _issues_all_card_ids -- --state all, NO state filter.
    # NOT _issues_fetch's state-bucketed snapshot: that misses open
    # staged/in-progress/review cards and state-anomalous ones (closed while
    # still labeled state:backlog),
    # and a mint must see every id EVER used. Try <PREFIX><N+1>, retry on
    # collision (the claim attempt itself is the collision guard).
    #
    # The label check is LIVE, always. _issues_all_card_ids is a strict REST
    # read (kanban-issues-lib.sh): a failed or capped read aborts the mint with a message, and the
    # ready cache (.claude/.issues-ready-cache.tsv -- only _issues_fetch replays it, for `ready`
    # and the board) is never consulted. The claim is `claim-card.sh claim --mint`, which treats
    # the MINTED tombstone a finished filing leaves behind as taken: an id filed a minute ago is
    # skipped even when the label index has not caught up.
    highest_sources=$(
        {
            find "$root/kanban" -maxdepth 2 -name "${prefix}[0-9]*.md" 2>/dev/null || true
            _kanban_git_tb -C "$root" ls-tree -r --name-only "refs/remotes/origin/$default_branch" -- kanban || true
        }
    )
    if [ "$effective_source" = issues ]; then
        issues_fetch_err=$(mktemp "${TMPDIR:-/tmp}/file-card-issues-fetch-err.XXXXXX" 2>/dev/null) \
            || die "cannot create a private temp file (mktemp) to enumerate Issues; nothing was minted"
        if issues_ids=$(_issues_all_card_ids 2>"$issues_fetch_err"); then
            rm -f "$issues_fetch_err"
            highest_sources=$(printf '%s\n%s\n' "$highest_sources" "$issues_ids")
        else
            fetch_err=$(cat "$issues_fetch_err" 2>/dev/null)
            rm -f "$issues_fetch_err"
            die "cannot enumerate Issues to mint safely (a live read; the mint never falls back to the cached snapshot) -- check network or use --source=files (${fetch_err:-<no detail>})"
        fi
    elif [ "$effective_source" = refs ]; then
        # Same fail-closed posture as issues: a mint that cannot see every
        # id ever used on the tracker remote must not guess.
        if refs_ids=$(refs_all_card_ids); then
            highest_sources=$(printf '%s\n%s\n' "$highest_sources" "$refs_ids")
        else
            die "cannot enumerate card refs to mint safely -- check the tracker remote or use --source=files (${REFS_LAST_ERROR:-<no detail>})"
        fi
    fi
    highest=$(printf '%s\n' "$highest_sources" | grep -oE "${prefix}[0-9]+" | grep -oE "[0-9]+$" | sort -n | tail -1 || true)
    next=$((${highest:-0} + 1))
    attempt=0
    while [ "$attempt" -lt "$MAX_RETRIES" ]; do
        candidate="${prefix}${next}"
        # Suppress stderr/stdout on failed claims (expected during collision retries)
        if "$script_dir/claim-card.sh" claim --mint "$candidate" >/dev/null 2>&1; then
            card_id="$candidate"
            break
        fi
        next=$((next + 1))
        attempt=$((attempt + 1))
    done
    [ -n "$card_id" ] || \
        die "could not claim an ID for prefix '${prefix}' after ${MAX_RETRIES} retries${remint_note:+; $remint_note}"
}

if [ -n "$prefix" ]; then
    mint_card_id
else
    # Explicit full-ID mode: claim directly, let claim-card.sh surface errors.
    "$script_dir/claim-card.sh" claim "$full_id" \
        || die "failed to claim $full_id (lost race, not-ready, or missing git access)"
    card_id="$full_id"
fi

# From here we hold the claim. Release on any exit (including errors).
# Once an Issue carries id:<card_id> (minted_num is set by the collision re-mint below) the id is
# spent, so every exit path leaves the minted tombstone, never a plain release.
minted_num=""
_release_claim() {
    [ -n "$card_id" ] || return 0   # nothing held (a re-mint that failed to claim): the old id was handed off already
    if [ -n "$minted_num" ]; then
        "$script_dir/claim-card.sh" release "$card_id" --minted "$minted_num" >/dev/null 2>&1 || true
    else
        "$script_dir/claim-card.sh" release "$card_id" >/dev/null 2>&1 || true
    fi
}
trap '_release_claim' EXIT

dest_filename="${card_id}-${kebab}.md"

# ── Write the card to a temp file with id: injected in front-matter ──────────
tmp_dir=$(mktemp -d -t file-card-XXXXXX)
kept_made=""   # the re-mint's card copy (below); survives only the "not re-staging" die
kept_keep=0
_cleanup() {
    rm -rf "$tmp_dir"
    if [ -n "$kept_made" ] && [ "$kept_keep" -ne 1 ]; then rm -f "$kept_made"; fi
    _release_claim
}
trap '_cleanup' EXIT

tmp_card="$tmp_dir/$dest_filename"

# Inject id: as the first field immediately after the opening "---".
# Skip any existing id: line in the front-matter to avoid duplicates.
# (a function: the collision re-mint below rewrites the card with its new id)
_write_tmp_card() {
    local local_lineno=0 in_fm=0 line
    {
        while IFS= read -r line; do
            local_lineno=$((local_lineno + 1))
            if [ "$local_lineno" -eq 1 ] && [ "$line" = "---" ]; then
                printf '%s\n' "$line"
                in_fm=1
                # Inject id: immediately after opening ---
                printf 'id: %s\n' "$card_id"
                continue
            fi
            if [ "$in_fm" -eq 1 ] && [ "$line" = "---" ]; then
                in_fm=0
            fi
            # Drop any existing id: line in front-matter (we injected ours above)
            if [ "$in_fm" -eq 1 ]; then
                case "$line" in
                    id:*|id\ :*) continue ;;
                esac
            fi
            printf '%s\n' "$line"
        done < "$card_file"
        [ -z "$finding" ] || printf '\n**Finding:** %s\n' "$finding"
        [ -z "$door_note" ] || printf '\n%s\n' "$door_note"
    } > "$tmp_card"
}
_write_tmp_card

[ -f "$tmp_card" ] || die "failed to create temp card file"

# ── Stage via kanban.sh (handles path-scoped git commit + branch guard, or —
#     in issues mode — the gh mutation only). KANBAN_ROOT pins kanban.sh's
#     target to the MAIN checkout, not whatever worktree $PWD happens to be.
#     The output is kept: in issues mode its `#<n>` is this card's Issue number.
_stage_card() {
    if [ -n "$source_arg" ]; then
        KANBAN_ROOT="$root" "$script_dir/kanban.sh" stage "$tmp_card" backlog "$source_arg"
    else
        KANBAN_ROOT="$root" "$script_dir/kanban.sh" stage "$tmp_card" backlog
    fi
}
stage_out=$(_stage_card)
printf '%s\n' "$stage_out"
my_num=""
if [ "$effective_source" = "issues" ]; then
    my_num=$(printf '%s\n' "$stage_out" | sed -n 's/.*[ ]#\([0-9][0-9]*\))$/\1/p' | tail -1)
fi

# ── Pull-rebase and push the kanban-plane commit — FILES MODE ONLY ───────────
# Targets the main checkout, never the invoking worktree's branch. Issues
# mode made no commit above -- there is nothing to push.
if [ "$effective_source" = "files" ]; then
    git -C "$root" pull --rebase -- origin "$default_branch"
    git -C "$root" push -- origin "$default_branch"
fi

# ── Confirm Issues visibility before releasing the claim ───────────
# The claim is held until the Issue is visible by its id: label, so a concurrent mint cannot reuse
# the id; a timeout keeps the claim (the safe side).
release_claim=1
if [ "$effective_source" = "issues" ]; then
    if ! _issues_wait_visible "$card_id"; then
        release_claim=0
        echo "file-card: WARNING -- ${card_id} was filed but could not be confirmed visible via its id: label within ${FILE_CARD_VISIBILITY_RETRIES:-10}x${FILE_CARD_VISIBILITY_DELAY:-2}s -- holding claim/${card_id} so a concurrent mint cannot reuse this id. Confirm with: gh api \"repos/<repo>/issues?state=all&labels=id%3A${card_id}\" -- then release manually: scripts/claim-card.sh release ${card_id}" >&2
    fi
fi

# ── Re-check the label index once more after filing ────────────────
# The mint scan can lag (eventual consistency of the label index) and a session that predates the
# minted tombstone leaves no ref behind, so two mints can still land on one id. Now that this
# card is filed, ask the index (a live, strict read, never the ready cache) which Issues carry
# id:<card_id>. More than one: the LOWEST number filed first and keeps the id; this card, the
# later filer, yields -- it re-mints a fresh id and re-labels its OWN Issue. Both filers compute
# the same winner from the same list, so exactly one of them yields.

# _wait_issue_numbers <id> <issue-number> -- prints the ascending Issue numbers carrying id:<id>
# once <issue-number> is among them (an index that lags our own write is waited out, bounded like
# _issues_wait_visible); rc 1 if the read fails or the index never shows <issue-number>
_wait_issue_numbers() {
    local wid="$1" wnum="$2" tries="${FILE_CARD_VISIBILITY_RETRIES:-10}" delay="${FILE_CARD_VISIBILITY_DELAY:-2}" got n=0 nums
    while :; do
        nums=$(_issues_numbers_for_id "$wid") || return 1
        got=$(printf '%s\n' "$nums" | grep -cx "$wnum" || true)
        if [ "$got" -ge 1 ]; then printf '%s\n' "$nums"; return 0; fi
        n=$((n + 1))
        [ "$n" -lt "$tries" ] || return 1
        sleep "$delay"
    done
}

if [ "$effective_source" = "issues" ] && [ "$release_claim" -eq 1 ] && [ -n "$prefix" ] && [ -n "$my_num" ]; then
    recheck_round=0
    while :; do
        if ! recheck_nums=$(_wait_issue_numbers "$card_id" "$my_num" 2>/dev/null); then
            # Could not settle it: keep the minted tombstone (it still reserves the id) and say so.
            echo "file-card: WARNING -- could not re-check the id: label index for ${card_id} (issue #${my_num}) after filing; the minted claim ref still reserves it. Verify there is exactly one Issue labeled id:${card_id}." >&2
            break
        fi
        recheck_winner=$(printf '%s\n' "$recheck_nums" | head -1)
        if [ "$recheck_winner" = "$my_num" ]; then break; fi   # we filed first (or alone)
        recheck_round=$((recheck_round + 1))
        [ "$recheck_round" -le "$MAX_RETRIES" ] \
            || die "id collision on ${card_id}: still sharing it after ${MAX_RETRIES} re-mints (issue #${my_num} vs #${recheck_winner}) -- relabel #${my_num} by hand"
        old_id="$card_id"
        info "id collision: ${old_id} is also on issue #${recheck_winner} (filed first) -- re-minting issue #${my_num}"
        # the old id's claim first, before anything below can fail (even the re-mint): this card
        # never owned the id, so hand it to the Issue that did (else the winner's id stays a live
        # claim of a dead session, or is released plainly by the exit trap)
        "$script_dir/claim-card.sh" release "$old_id" --minted "$recheck_winner" || true
        card_id=""   # the old id is the winner's now: nothing below, and no exit trap, may touch it as ours
        minted_num=""   # the Issue carries no id of ours until the re-label below: the trap must not tombstone the new id for it
        remint_note="issue #${my_num} still carries id:${old_id}, shared with #${recheck_winner} -- re-label it by hand"
        mint_card_id   # sets card_id to a fresh, claimed id (the trap releases whichever is held)
        remint_note=""
        _write_tmp_card
        # a copy the user can recover from if the "not re-staging" die below fires; kept only on
        # that path (_cleanup removes it on every other exit). mktemp: 0600, O_EXCL, no symlink follow
        kept_card=""
        if kept_made=$(mktemp "${TMPDIR:-/tmp}/file-card-kept-XXXXXX" 2>/dev/null) && cp "$tmp_card" "$kept_made" 2>/dev/null; then
            kept_card="$kept_made"
        else
            [ -z "$kept_made" ] || rm -f "$kept_made"
            kept_made=""
            kept_card="$card_file"
        fi
        recheck_repo=$(_kanban_issues_repo) || die "cannot resolve the Issues repo to re-label #${my_num}"
        _issues_ensure_labels "id:${card_id}"
        gh issue edit "$my_num" -R "$recheck_repo" --add-label "id:${card_id}" --remove-label "id:${old_id}" >/dev/null \
            || die "could not re-label issue #${my_num} from id:${old_id} to id:${card_id}; it still carries id:${old_id} (the Issue ${recheck_winner} owns it) -- fix the label by hand"
        minted_num="$my_num"   # the Issue now carries the new id: every exit leaves its minted tombstone
        # the edit may lag the index too: stage only once it shows our Issue under the new label
        _wait_issue_numbers "$card_id" "$my_num" >/dev/null 2>&1 \
            || { kept_keep=1; die "re-labeled issue #${my_num} to id:${card_id} but the index does not show it yet -- not re-staging (would risk a duplicate Issue); the card copy is kept at ${kept_card}; re-run: scripts/kanban.sh stage ${kept_card} backlog --source=issues"; }
        stage_out=$(_stage_card)
        printf '%s\n' "$stage_out"
        my_num=$(printf '%s\n' "$stage_out" | sed -n 's/.*[ ]#\([0-9][0-9]*\))$/\1/p' | tail -1)
        [ -n "$my_num" ] || die "re-staged ${card_id} but could not read its issue number"
        minted_num="$my_num"
        [ -z "$kept_made" ] || rm -f "$kept_made" 2>/dev/null || true
        kept_made=""
    done
fi

# ── Labels for the origin, the card it was found in, and the door ────────────
# Issues mode, best effort and one by one: the card is already filed, so a label that fails warns and loses no other label.
# In every mode the card_filed telemetry row carries the origin (vsm-report.sh counts cards by it).
if [ "$effective_source" = "issues" ] && command -v gh >/dev/null 2>&1; then
    _fc_repo=$(_kanban_issues_repo 2>/dev/null) || _fc_repo=""
    _fc_num=$(_issues_number_for_id "$card_id" 2>/dev/null) || _fc_num=""
    if [ -n "$_fc_repo" ] && [ -n "$_fc_num" ]; then
        for _fc_label in "origin:$origin_slug" ${found_in:+"found-in:$found_in"} ${door_mark:+"door:$door_mark"}; do
            _issues_ensure_labels "$_fc_label"
            gh issue edit "$_fc_num" -R "$_fc_repo" --add-label "$_fc_label" >/dev/null 2>&1 \
                || echo "file-card: warning -- could not add the label $_fc_label to ${card_id} (non-fatal)" >&2
        done
    fi
fi
_telemetry card_filed "card=$card_id" "origin=$origin_slug"

# ── Release the claim (card is filed; not being worked) ───────────────────────
trap - EXIT
rm -rf "$tmp_dir"
if [ "$release_claim" -eq 1 ]; then
    if [ -n "$my_num" ] && [ -n "$prefix" ]; then
        # A MINTED tombstone, not a delete -- `released <id> (minted <n>)`. An ordinary
        # claim treats it as free; the next mint treats the id as taken even if the label index lags.
        "$script_dir/claim-card.sh" release "$card_id" --minted "$my_num" \
            || echo "file-card: WARNING -- ${card_id} is filed (issue #${my_num}) but its claim could not be released as a minted tombstone; claim/${card_id} stays held until reap." >&2
    else
        "$script_dir/claim-card.sh" release "$card_id" >/dev/null
    fi
fi

if [ "$effective_source" = "files" ]; then
    info "filed ${card_id} as kanban/backlog/${dest_filename}"
elif [ "$effective_source" = "refs" ]; then
    info "filed ${card_id} as a card ref on the tracker remote (state:backlog)"
else
    info "filed ${card_id} as a GitHub Issue (state:backlog)"
fi
