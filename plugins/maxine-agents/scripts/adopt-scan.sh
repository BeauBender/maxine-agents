#!/bin/bash
# scripts/adopt-scan.sh -- stage 2 of `/maxine-agents:adopt`: mine an existing repo's written-down debt into
# spec-shaped backlog cards. Default is a DRY RUN that prints the cards it would file and writes nothing
# (not even the ledger); `--file` mints them through scripts/file-card.sh.
# Usage: adopt-scan.sh [--repo-root PATH] [--file] [--prefix PREFIX] [--source files|issues|refs]
#   [--limit N] [--max-per-file N] [--no-issues] [--ledger PATH] [--epic EPIC] [--model MODEL]
# Markers (line-wise ERE, case-sensitive): comment markers TODO|FIXME|HACK|XXX at a word start followed by
# `:` `(` `[` `-` or space/end (title = the text after it, owner parenthetical dropped, 80 chars); skipped
# tests (XCTSkip, @pytest.mark.skip, t.Skip(, it.skip(, xit(, @Ignore, #[ignore]) titled "Re-enable skipped
# test: <name>"; and open issues unless --no-issues.
# Selftest: tests/check-adopt-scan.sh
set -uo pipefail

_as_dir=$(cd "$(dirname "$0")" && pwd)
_as_lib_dir=$(cd "$_as_dir/../lib" && pwd)
# shellcheck source=../lib/config.sh
. "$_as_lib_dir/config.sh"
# shellcheck source=../lib/normalize-title.sh
. "$_as_lib_dir/normalize-title.sh"
# shellcheck source=../lib/origin-slug.sh
. "$_as_lib_dir/origin-slug.sh"   # devloop_origin_slug (#211); also devloop_bounded
# shellcheck source=../lib/gh-pr-rest.sh
. "$_as_lib_dir/gh-pr-rest.sh"   # devloop_pr_rest_slug: gh's own repo resolution over REST
# shellcheck source=./kanban-lib.sh
. "$_as_dir/kanban-lib.sh"
# shellcheck source=./kanban-issues-lib.sh
. "$_as_dir/kanban-issues-lib.sh"   # _issues_rest_list: Issues reads over REST, no GraphQL

die()  { echo "adopt-scan: ERROR — $*" >&2; exit 1; }
note() { echo "adopt-scan: NOTE — $*" >&2; }
info() { echo "adopt-scan: $*"; }

usage() {
    cat >&2 <<'USAGE'
Usage:
  adopt-scan.sh [--repo-root PATH] [--file] [--prefix PREFIX]
                [--source files|issues|refs] [--limit N] [--max-per-file N]
                [--no-issues] [--ledger PATH] [--epic EPIC] [--model MODEL]
                [--readiness | --readiness-tsv PATH]

  (no flags)        DRY RUN -- list the cards that would be filed, write nothing.
  --file            actually mint each card via scripts/file-card.sh.
  --prefix PREFIX   card id prefix (default: file-card.sh's own default,
                    the first configured cardPrefixes entry).
  --source MODE     files|issues|refs -- the kanban backend to file into
                    (default: the effective source, same resolution
                    kanban.sh uses).
  --limit N         cap on cards produced this run (default 25; 0 = no cap).
  --max-per-file N  cap per source file (default 5; 0 = no cap) -- one
                    TODO-riddled legacy file must not eat the whole budget.
  --no-issues       never mine open GitHub issues, even when gh is authed.
  --ledger PATH     dedup ledger (default: <repo>/.claude/.adopt-scan.jsonl).
  --epic EPIC       card front-matter epic (default: adoption-backlog).
  --model MODEL     card front-matter model (default: sonnet).
  --readiness       also mine agentic-readiness.sh --tsv findings:
                    one READINESS candidate per failed criterion, fingerprint
                    <id>|READINESS|<normalized action> -- line-free, stable
                    across rubric versions.
  --readiness-tsv PATH
                    same, from an already-captured --tsv file (tests; offline).
USAGE
    exit 2
}

repo_root=""
do_file=false
prefix=""
source_mode=""
limit=25
max_per_file=5
mine_issues=true
ledger=""
epic="adoption-backlog"
model="sonnet"
readiness=false
readiness_tsv=""

while [ $# -gt 0 ]; do
    case "$1" in
        --repo-root) [ -n "${2:-}" ] || usage; repo_root="$2"; shift 2 ;;
        --file) do_file=true; shift ;;
        --prefix) [ -n "${2:-}" ] || usage; prefix="$2"; shift 2 ;;
        --source) [ -n "${2:-}" ] || usage; source_mode="$2"; shift 2 ;;
        --limit) [ -n "${2:-}" ] || usage; limit="$2"; shift 2 ;;
        --max-per-file) [ -n "${2:-}" ] || usage; max_per_file="$2"; shift 2 ;;
        --no-issues) mine_issues=false; shift ;;
        --ledger) [ -n "${2:-}" ] || usage; ledger="$2"; shift 2 ;;
        --epic) [ -n "${2:-}" ] || usage; epic="$2"; shift 2 ;;
        --model) [ -n "${2:-}" ] || usage; model="$2"; shift 2 ;;
        --readiness) readiness=true; shift ;;
        --readiness-tsv) [ -n "${2:-}" ] || usage; readiness=true; readiness_tsv="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "adopt-scan: unknown argument: $1" >&2; usage ;;
    esac
done

case "$limit" in (''|*[!0-9]*) die "--limit wants a non-negative integer, got '$limit'" ;; esac
case "$max_per_file" in (''|*[!0-9]*) die "--max-per-file wants a non-negative integer, got '$max_per_file'" ;; esac

[ -n "$repo_root" ] || repo_root=$(_devloop_repo_root 2>/dev/null || pwd)
[ -d "$repo_root" ] || die "repo root does not exist: $repo_root"
repo_root=$(cd "$repo_root" && pwd -P)

# Self-anchor: devloop_config / _kanban_effective_source resolve the repo
# from the CURRENT PROCESS cwd, not from --repo-root (lib/config.sh). Same
# fix devloop-doctor.sh / init-generate.sh / adopt-apply.sh carry.
cd "$repo_root" || die "cannot cd into $repo_root"

[ -n "$ledger" ] || ledger="$repo_root/.claude/.adopt-scan.jsonl"

eff_source=$(_kanban_effective_source "$source_mode" 2>/dev/null) || die "unknown --source '$source_mode' (want files|issues|refs)"

# The prefix file-card.sh will actually mint under -- resolved HERE, not left
# implicit, because the ledger records the minted card id and the only
# portable way to read it back out of file-card.sh's output is a
# "<prefix><N>" grep (BSD grep has no \b word-boundary escape, so a generic
# id pattern is not an option).
eff_prefix="$prefix"
if [ -z "$eff_prefix" ]; then
    eff_prefix=$(devloop_config cardPrefixes '["FIX"]' | grep -o '"[^"]*"' | head -1 | tr -d '"')
    [ -n "$eff_prefix" ] || eff_prefix="FIX"
fi

echo "== adopt-scan: $repo_root =="
run_mode="DRY-RUN"
[ "$do_file" = "true" ] && run_mode="file"
info "mode=$run_mode source=$eff_source limit=$limit max-per-file=$max_per_file"

scratch=$(mktemp -d -t adopt-scan-XXXXXX) || die "cannot create a scratch dir"
trap 'rm -rf "$scratch"' EXIT

# =============================================================================
# Candidate file list.
# =============================================================================
_as_skip_path() {
    case "$1" in
        (.git/*|*/.git/*) return 0 ;;
        (node_modules/*|*/node_modules/*) return 0 ;;
        (.build/*|*/.build/*) return 0 ;;
        (DerivedData/*|*/DerivedData/*) return 0 ;;
        (dist/*|*/dist/*) return 0 ;;
        (target/*|*/target/*) return 0 ;;
        (vendor/*|*/vendor/*) return 0 ;;
        (Pods/*|*/Pods/*) return 0 ;;
        (.venv/*|*/.venv/*) return 0 ;;
        (__pycache__/*|*/__pycache__/*) return 0 ;;
        (coverage/*|*/coverage/*) return 0 ;;
        (kanban/*) return 0 ;;
        (.claude/*) return 0 ;;
    esac
    return 1
}

files_raw="$scratch/files-raw.txt"
if git -C "$repo_root" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$repo_root" ls-files -c -o --exclude-standard > "$files_raw" 2>/dev/null || : > "$files_raw"
else
    note "not a git repo -- falling back to find (no .gitignore semantics available)"
    (cd "$repo_root" && find . -type f 2>/dev/null | sed 's|^\./||') > "$files_raw" 2>/dev/null || : > "$files_raw"
fi

files="$scratch/files.txt"
: > "$files"
while IFS= read -r f; do
    [ -n "$f" ] || continue
    _as_skip_path "$f" && continue
    [ -f "$repo_root/$f" ] || continue
    printf '%s\n' "$f" >> "$files"
done < "$files_raw"
file_count=$(grep -c . "$files" 2>/dev/null || true)
case "$file_count" in (''|*[!0-9]*) file_count=0 ;; esac
info "scanning $file_count file(s)"

# =============================================================================
# Existing-card titles (dedup plane 2).
# =============================================================================
titles="$scratch/existing-titles.txt"
: > "$titles"
_as_collect_titles() {
    local st f t
    if [ "$eff_source" = "files" ]; then
        for st in backlog staged in-progress review "done"; do
            [ -d "$repo_root/kanban/$st" ] || continue
            for f in "$repo_root/kanban/$st"/*.md; do
                [ -f "$f" ] || continue
                t=$(sed -n 's/^# //p' "$f" 2>/dev/null | head -1)
                [ -n "$t" ] && devloop_normalize_title "$t" >> "$titles"
            done
        done
    elif [ "$eff_source" = "issues" ]; then
        local repo_slug out
        repo_slug=$(devloop_config kanban.repo 2>/dev/null || true)
        if [ -z "$repo_slug" ]; then
            note "kanban.source is issues but kanban.repo is unresolved -- skipping the existing-card title dedup plane"
            return 0
        fi
        out=$(_issues_rest_list "$repo_slug" all "" 300 '.title' partial 2>/dev/null </dev/null || true)
        if [ -z "$out" ]; then
            note "could not list existing Issues on $repo_slug (offline, no auth, or none) -- ledger dedup still applies"
            return 0
        fi
        while IFS= read -r t; do
            [ -n "$t" ] && devloop_normalize_title "$t" >> "$titles"
        done <<EOF
$out
EOF
    else
        note "kanban.source is '$eff_source' -- no cheap card-title index; ledger dedup still applies"
    fi
}
_as_collect_titles
title_count=$(grep -c . "$titles" 2>/dev/null || true)
case "$title_count" in (''|*[!0-9]*) title_count=0 ;; esac
info "existing card titles known: $title_count"

# =============================================================================
# Ledger (dedup plane 1).
# =============================================================================
seen="$scratch/seen.txt"
: > "$seen"
if [ -f "$ledger" ]; then
    sed -n 's/.*"fingerprint": "\([^"]*\)".*/\1/p' "$ledger" > "$seen" 2>/dev/null || : > "$seen"
fi
seen_count=$(grep -c . "$seen" 2>/dev/null || true)
case "$seen_count" in (''|*[!0-9]*) seen_count=0 ;; esac
info "ledger fingerprints already recorded: $seen_count ($ledger)"

if [ "$do_file" = "true" ] && ! git -C "$repo_root" check-ignore -q "$ledger" 2>/dev/null; then
    note "$ledger is not covered by .gitignore -- run scripts/adopt-apply.sh (any intensity) or /maxine-agents:init to ensure the '.claude/.*.jsonl' pattern, or the dedup ledger will show up as a tracked change"
fi

# =============================================================================
# Helpers.
# =============================================================================
_json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# _as_clean_title <raw text> -- collapse whitespace, drop an owner
# parenthetical and leading separators, strip trailing comment punctuation,
# cap at 80 chars.
_as_clean_title() {
    printf '%s' "$1" \
        | sed -E 's/^\([^)]*\)//' \
        | sed -E 's/^[[:space:]:,.!-]+//' \
        | sed -E 's/(\*\/|-->|"""|#>|\*\)|\}\})[[:space:]]*$//' \
        | sed -E 's/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//' \
        | cut -c1-80 \
        | sed -E 's/[[:space:]]+$//'
}

_as_kebab() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-' \
        | sed -E 's/-+/-/g; s/^-//; s/-$//' | cut -c1-40 | sed -E 's/-$//'
}

# _as_context <file> <line> -- the marker line plus up to 3 lines either
# side, for the card's Context block.
_as_context() {
    local f="$1" ln="$2" start end
    start=$((ln - 3)); [ "$start" -lt 1 ] && start=1
    end=$((ln + 3))
    sed -n "${start},${end}p" "$repo_root/$f" 2>/dev/null \
        | sed -E 's/[[:cntrl:]]//g' | sed 's/```/~~~/g' | cut -c1-160
}

# _as_test_name <file> <line> -- what to call the skipped test, resolved in
# three tries:
#   1. the first quoted string on the MARKER LINE itself -- covers every
#      call-shaped marker (XCTSkip("..."), t.Skip("..."), it.skip('...'),
#      xit('...'), @pytest.mark.skip(reason="...")).
#   2. FORWARD, up to 5 lines: ANNOTATION-shaped markers (@Ignore,
#      #[ignore]) sit ABOVE the declaration they disable, so the name is
#      below the marker, not above it. Missing this is why the Java/Rust
#      fixtures first came back titled `file:line` -- a backward-only scan
#      structurally cannot see an annotation's own test.
#   3. BACKWARD, up to 12 lines: in-body markers whose enclosing test
#      declaration is above them and carries no quoted string.
# Empty when all three miss (the caller falls back to `file:line`).
_as_test_name() {
    local f="$1" ln="$2" start end out
    out=$(sed -n "${ln}p" "$repo_root/$f" 2>/dev/null | sed -n 's/.*"\([^"]\{1,80\}\)".*/\1/p' | head -1)
    if [ -z "$out" ]; then
        out=$(sed -n "${ln}p" "$repo_root/$f" 2>/dev/null | sed -n "s/.*'\([^']\{1,80\}\)'.*/\1/p" | head -1)
    fi
    if [ -z "$out" ]; then
        end=$((ln + 5))
        out=$(sed -n "$((ln + 1)),${end}p" "$repo_root/$f" 2>/dev/null \
            | grep -oE '(func|def|fn|void)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*' \
            | head -1 | sed -E 's/^(func|def|fn|void)[[:space:]]+//')
    fi
    if [ -z "$out" ]; then
        start=$((ln - 12)); [ "$start" -lt 1 ] && start=1
        out=$(sed -n "${start},${ln}p" "$repo_root/$f" 2>/dev/null \
            | grep -oE '(func|def|fn|void)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*' \
            | tail -1 | sed -E 's/^(func|def|fn|void)[[:space:]]+//')
    fi
    printf '%s' "$out"
}

# =============================================================================
# Card emission.
#
# Every candidate is appended to $cands as ONE tab-separated record:
#   marker <TAB> path <TAB> line <TAB> title
# so the mint/report pass below is a single well-defined loop rather than
# three near-copies.
# =============================================================================
cands="$scratch/candidates.tsv"
: > "$cands"

# The trailing class puts [:space:] FIRST inside the bracket expression:
# a bracket expression starting with ":" would begin a POSIX class name and
# never terminate where you meant it to. Literal members after it: ':', '(',
# '[', and a trailing '-'.
marker_re='(^|[^A-Za-z0-9_])(TODO|FIXME|HACK|XXX)([[:space:]:([-]|$)'
skip_re='XCTSkip|@pytest\.mark\.skip|t\.Skip\(|it\.skip\(|xit\(|@Ignore|#\[ignore\]'

_as_scan_file() {
    local f="$1" hits per_file=0 hitline lineno text title marker name
    hits=$(grep -InE "$marker_re" "$repo_root/$f" 2>/dev/null | head -50)
    while IFS= read -r hitline; do
        [ -n "$hitline" ] || continue
        [ "$max_per_file" -ne 0 ] && [ "$per_file" -ge "$max_per_file" ] && break
        lineno="${hitline%%:*}"
        text="${hitline#*:}"
        marker=$(printf '%s' "$text" | grep -oE '(TODO|FIXME|HACK|XXX)' | head -1)
        [ -n "$marker" ] || continue
        title=$(_as_clean_title "${text#*$marker}")
        [ -n "$title" ] || title="$marker at $f:$lineno"
        printf '%s\t%s\t%s\t%s\n' "$marker" "$f" "$lineno" "$title" >> "$cands"
        per_file=$((per_file + 1))
    done <<EOF
$hits
EOF

    per_file=0
    hits=$(grep -InE "$skip_re" "$repo_root/$f" 2>/dev/null | head -50)
    while IFS= read -r hitline; do
        [ -n "$hitline" ] || continue
        [ "$max_per_file" -ne 0 ] && [ "$per_file" -ge "$max_per_file" ] && break
        lineno="${hitline%%:*}"
        name=$(_as_test_name "$f" "$lineno")
        [ -n "$name" ] || name="$f:$lineno"
        title=$(_as_clean_title "Re-enable skipped test: $name")
        printf '%s\t%s\t%s\t%s\n' "SKIPPED-TEST" "$f" "$lineno" "$title" >> "$cands"
        per_file=$((per_file + 1))
    done <<EOF
$hits
EOF
}

while IFS= read -r f; do
    [ -n "$f" ] || continue
    _as_scan_file "$f"
done < "$files"

# --- open GitHub issues (gh present AND authenticated only) -----------------
if [ "$mine_issues" = "true" ]; then
    if ! command -v gh >/dev/null 2>&1; then
        note "gh not on PATH -- skipping the open-issues source"
    elif ! devloop_bounded 10 gh auth status >/dev/null 2>&1 </dev/null; then
        note "gh is present but not authenticated -- skipping the open-issues source"
    else
        issue_repo=$(devloop_config kanban.repo 2>/dev/null || true)
        # no kanban.repo -> origin's owner/repo (kanban's own fallback), never
        # gh's default, which on a fork is the PARENT. gh's own {owner}/{repo}
        # resolution (REST, `gh repo view --json` is GraphQL) only when
        # origin names no owner/repo.
        [ -n "$issue_repo" ] || issue_repo=$(devloop_origin_slug "$repo_root" 2>/dev/null || true)
        [ -n "$issue_repo" ] || issue_repo=$(MAXINE_AGENTS_PR_TIMEOUT=10 devloop_pr_rest_slug "$repo_root" 2>/dev/null </dev/null || true)
        if [ -z "$issue_repo" ]; then
            note "gh is authenticated but no target repo resolved (kanban.repo unset, no origin) -- skipping the open-issues source"
        else
            iss=$(_issues_rest_list "$issue_repo" open "" 200 '"\(.number)\t\(.title)"' partial 2>/dev/null </dev/null || true)
            if [ -z "$iss" ]; then
                note "no open issues resolved on $issue_repo -- skipping the open-issues source"
            else
                while IFS= read -r row; do
                    [ -n "$row" ] || continue
                    num="${row%%	*}"
                    ttl="${row#*	}"
                    ttl=$(_as_clean_title "$ttl")
                    [ -n "$ttl" ] || continue
                    printf '%s\t%s\t%s\t%s\n' "GH-ISSUE" "$issue_repo#$num" "0" "$ttl" >> "$cands"
                done <<EOF
$iss
EOF
            fi
        fi
    fi
fi

# --- agentic-readiness findings (opt-in) ------------------------------------
# Every failed criterion of scripts/agentic-readiness.sh --tsv becomes one
# READINESS candidate. The candidate's "path" is readiness:<id> and its line
# is 0 (a criterion has no file location); the finding's priority, action
# and evidence ride along in a side table for the card body. The ledger
# fingerprint therefore reads readiness:<id>|READINESS|<normalized action>:
# a criterion that keeps failing is the same debt on every re-scan, and a
# rubric bump that adds criteria mints only the NEW ones.
readiness_meta="$scratch/readiness-meta.tsv"
: > "$readiness_meta"
if [ "$readiness" = "true" ]; then
    rtsv="$readiness_tsv"
    if [ -z "$rtsv" ]; then
        rtsv="$scratch/readiness.tsv"
        if [ -x "$_as_dir/agentic-readiness.sh" ]; then
            "$_as_dir/agentic-readiness.sh" --repo-root "$repo_root" --tsv </dev/null > "$rtsv" 2>/dev/null || : > "$rtsv"
        else
            note "agentic-readiness.sh not found next to adopt-scan.sh -- skipping the readiness source"
        fi
    fi
    if [ -s "$rtsv" ]; then
        rcount=0
        while IFS="	" read -r rid rprio raction revidence; do
            [ -n "$rid" ] || continue
            short="${raction%% (+*}"
            ttl=$(_as_clean_title "readiness $rid: $short")
            printf '%s\t%s\t%s\t%s\n' "READINESS" "readiness:$rid" "0" "$ttl" >> "$cands"
            printf '%s\t%s\t%s\t%s\n' "$rid" "$rprio" "$raction" "$revidence" >> "$readiness_meta"
            rcount=$((rcount + 1))
        done < "$rtsv"
        info "readiness findings mined: $rcount"
    elif [ -n "$readiness_tsv" ]; then
        note "readiness TSV is empty or unreadable: $readiness_tsv"
    fi
fi

cand_total=$(grep -c . "$cands" 2>/dev/null || true)
case "$cand_total" in (''|*[!0-9]*) cand_total=0 ;; esac
info "raw marker hits: $cand_total"

# =============================================================================
# Dedup + emit.
# =============================================================================
_as_card_body() {
    # _as_card_body <marker> <path> <line> <title>
    local marker="$1" path="$2" lineno="$3" title="$4" rid rprio raction revidence rmeta
    echo '---'
    echo "epic: ${epic}"
    echo 'depends_on: []'
    echo 'gate: ""'
    echo 'requires: []'
    echo "model: ${model}"
    echo 'kind: chore'
    echo '---'
    echo ""
    echo "# ${title}"
    echo ""
    echo "**Type:** adoption backlog (seeded by \`/maxine-agents:adopt\`, scripts/adopt-scan.sh)"
    echo "**Marker:** ${marker}"
    case "$marker" in
        (GH-ISSUE)
            echo "**Provenance:** ${path} (open GitHub issue)" ;;
        (READINESS)
            rid="${path#readiness:}"
            rmeta=$(grep "^${rid}	" "$readiness_meta" 2>/dev/null | head -1)
            rprio=$(printf '%s' "$rmeta" | cut -f2)
            raction=$(printf '%s' "$rmeta" | cut -f3)
            revidence=$(printf '%s' "$rmeta" | cut -f4)
            echo "**Provenance:** agentic-readiness criterion ${rid} (priority ${rprio:-?}) — scripts/agentic-readiness.sh" ;;
        (*)
            echo "**Provenance:** ${path}:${lineno}" ;;
    esac
    echo ""
    case "$marker" in
        (GH-ISSUE) ;;
        (READINESS)
            echo "## Context"
            echo ""
            echo "- **Evidence:** ${revidence}"
            echo "- **Action:** ${raction}"
            echo "- **Why:** see the ${rid} entry in the maxine-agents plugin's docs/agentic-mechanisms/ catalogue (claim + sources)."
            echo "" ;;
        (*)
            echo "## Context"
            echo ""
            echo '```'
            _as_context "$path" "$lineno"
            echo '```'
            echo "" ;;
    esac
    echo "## Acceptance criteria"
    echo "- [ ] ${title}"
    case "$marker" in
        (GH-ISSUE)
            echo "- [ ] The originating issue (${path}) is closed, or explicitly re-scoped"
            echo "      with a comment saying why it stays open." ;;
        (READINESS)
            echo "- [ ] \`scripts/agentic-readiness.sh\` reports \`ok: ${rid}\` (re-run it; the score line rises by the"
            echo "      points the action promised), or the criterion is waived with a written reason." ;;
        (*)
            echo "- [ ] The \`${marker}\` marker at \`${path}:${lineno}\` is GONE — resolved, or"
            echo "      deliberately re-scoped with a written reason in its place."
            echo "- [ ] The surrounding behavior is covered by a test (the marker is the"
            echo "      evidence nobody covered it yet)." ;;
    esac
    echo "- [ ] The repo's configured gate (\`gate.test\`) is green."
    echo ""
    echo "## Exact files to touch"
    case "$marker" in
        (GH-ISSUE) echo "- (TBD — read ${path} and name them before starting.)" ;;
        (READINESS) echo "- The file(s) the action names (see Context); nothing outside them." ;;
        (*) echo "- \`${path}\` (the marker lives at line ${lineno})" ;;
    esac
    echo ""
    echo "## Notes"
    echo "Seeded mechanically from an existing marker; the title and criteria above"
    echo "are a DRAFT — sharpen them when the card is claimed. Fingerprinted in"
    echo "\`.claude/.adopt-scan.jsonl\` so re-scans never re-file it."
}

filed=0
skipped_ledger=0
skipped_title=0
skipped_limit=0
new_ledger="$scratch/new-ledger.jsonl"
: > "$new_ledger"
: > "$scratch/run-seen.txt"

while IFS="	" read -r marker path lineno title; do
    [ -n "$marker" ] || continue
    norm=$(devloop_normalize_title "$title")
    [ -n "$norm" ] || continue
    fp="$path|$marker|$norm"

    if grep -qxF "$fp" "$seen" 2>/dev/null; then
        skipped_ledger=$((skipped_ledger + 1))
        continue
    fi
    if grep -qxF "$norm" "$titles" 2>/dev/null; then
        skipped_title=$((skipped_title + 1))
        continue
    fi
    # Within-run dedup: two markers with the same normalized title in the
    # same file are one piece of debt, not two cards.
    if grep -qxF "$fp" "$scratch/run-seen.txt" 2>/dev/null; then
        skipped_ledger=$((skipped_ledger + 1))
        continue
    fi
    printf '%s\n' "$fp" >> "$scratch/run-seen.txt"

    if [ "$limit" -ne 0 ] && [ "$filed" -ge "$limit" ]; then
        skipped_limit=$((skipped_limit + 1))
        continue
    fi

    filed=$((filed + 1))
    if [ "$do_file" != "true" ]; then
        echo ""
        # GH-ISSUE candidates carry line 0 (an issue has no line); printing
        # "owner/repo#5:0" would read as a file location it is not.
        loc="$path"
        [ "$lineno" != "0" ] && loc="$path:$lineno"
        echo "--- [$filed] $marker  $loc"
        echo "    title: $title"
        echo "    fingerprint: $fp"
        continue
    fi

    card_file="$scratch/card-$filed.md"
    _as_card_body "$marker" "$path" "$lineno" "$title" > "$card_file"
    kebab=$(_as_kebab "$title")
    fc_out=""
    if [ -n "$prefix" ]; then
        fc_out=$("$_as_dir/file-card.sh" --prefix "$prefix" --file "$card_file" --kebab "$kebab" --source "$eff_source" --origin adopt-scan 2>&1)
    else
        fc_out=$("$_as_dir/file-card.sh" --file "$card_file" --kebab "$kebab" --source "$eff_source" --origin adopt-scan 2>&1)
    fi
    fc_rc=$?
    printf '%s\n' "$fc_out"
    if [ "$fc_rc" -ne 0 ]; then
        note "file-card.sh failed for '$title' (rc=$fc_rc) -- NOT recorded in the ledger, so the next run retries it"
        filed=$((filed - 1))
        continue
    fi
    card_id=$(printf '%s' "$fc_out" | grep -oE "${eff_prefix}[0-9]+" | head -1)
    printf '{"ts": "%s", "fingerprint": "%s", "path": "%s", "line": "%s", "marker": "%s", "title": "%s", "card": "%s"}\n' \
        "$(date -u +%FT%TZ)" \
        "$(_json_str "$fp")" \
        "$(_json_str "$path")" \
        "$(_json_str "$lineno")" \
        "$(_json_str "$marker")" \
        "$(_json_str "$title")" \
        "$(_json_str "${card_id:-unknown}")" >> "$new_ledger"
done < "$cands"

if [ "$do_file" = "true" ] && [ -s "$new_ledger" ]; then
    mkdir -p "$(dirname "$ledger")"
    cat "$new_ledger" >> "$ledger"
    ledger_added=$(grep -c . "$new_ledger" 2>/dev/null || true)
    case "$ledger_added" in (''|*[!0-9]*) ledger_added=0 ;; esac
    info "ledger: appended $ledger_added fingerprint(s) to $ledger"
fi

echo ""
if [ "$do_file" = "true" ]; then
    info "filed $filed card(s)"
else
    info "DRY RUN — $filed card(s) would be filed; re-run with --file to mint them"
fi
info "skipped: $skipped_ledger already in the ledger (or duplicated within this run), $skipped_title matching an existing card title, $skipped_limit over --limit"
echo "== adopt-scan: done =="
exit 0
