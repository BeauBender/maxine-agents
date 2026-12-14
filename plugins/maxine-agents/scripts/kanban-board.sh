#!/bin/bash
# scripts/kanban-board.sh -- generate a self-contained read-only HTML kanban board (ALL card-derived text HTML-escaped; no network requests, works via file://). Bash 3.2-safe.
#   ./scripts/kanban-board.sh [--kanban-dir <dir>] [--output <file>] [--no-ready-check] [--source=files|issues|refs]
#   --source=...      backend to render from, via kanban-lib.sh::_kanban_effective_source (the seam claim-card.sh/kanban.sh use: flag >
#                     KANBAN_SOURCE > kanban.source > "issues", with the gh-absent degrade-to-files notice).
#   --kanban-dir <d>  directory holding backlog/ staged/ in-progress/ review/ done/ (default <repo-root>/kanban via _kanban_repo_root);
#                     KANBAN_ROOT is set to its parent. Only meaningful with --source=files (issues mode reads no local kanban/).
#   --output <file>   where to write the HTML (default kanban-board.html next to the resolved KANBAN_ROOT).
#   --no-ready-check  skip the per-card claim/ready VERDICT (the `git ls-remote` / gh calls _kanban_claimed and gate_ok_value make per
#                     backlog card); backlog dots are omitted. With files this is fully offline; with issues the board's OWN gh fetch
#                     (its data source) still happens.
# Reuses kanban-lib.sh for ALL parsing and readiness logic (card_field, card_ready, card_block_reasons, _kanban_claimed, ...) and
# kanban-issues-lib.sh for the Issues readiness verdict (issues_card_ready_verdict, _kanban_issues_repo).
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# shellcheck source=/dev/null
. "$SCRIPT_DIR/kanban-lib.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/kanban-refs-lib.sh"

die() { echo "kanban-board: $*" >&2; exit 1; }

KANBAN_DIR=""
OUTPUT=""
NO_READY_CHECK=0
SOURCE_ARG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --kanban-dir)     KANBAN_DIR="$2"; shift 2 ;;
        --output)         OUTPUT="$2";     shift 2 ;;
        --no-ready-check) NO_READY_CHECK=1; shift ;;
        --source=*)       SOURCE_ARG="$1"; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done

if [ -n "$KANBAN_DIR" ]; then
    # Parent of the given kanban dir becomes the root kanban-lib.sh's
    # functions resolve $root/kanban/<state>/ against.
    KANBAN_ROOT="$(cd "$(dirname "$KANBAN_DIR")" && pwd)"
else
    KANBAN_ROOT="$(_kanban_repo_root)" || die "not inside a git repo (pass --kanban-dir, or run inside a repo)"
    KANBAN_DIR="$KANBAN_ROOT/kanban"
fi
export KANBAN_ROOT

OUTPUT="${OUTPUT:-$KANBAN_ROOT/kanban-board.html}"

SOURCE=$(_kanban_effective_source "$SOURCE_ARG") \
    || die "invalid source '${SOURCE_ARG:-${KANBAN_SOURCE:-}}' (want --source=files|issues|refs, or set KANBAN_SOURCE, or devloop_config kanban.source)"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# html_escape: print string with & < > " ' escaped for safe HTML inclusion
html_escape() {
    printf '%s' "$1" | sed \
        -e 's/&/\&amp;/g' \
        -e 's/</\&lt;/g'  \
        -e 's/>/\&gt;/g'  \
        -e 's/"/\&quot;/g' \
        -e "s/'/\&#39;/g"
}

# card_title_text <file>: extract first "# " heading from card body (after front-matter)
card_title_text() {
    # Delegates to kanban-lib.sh's single definition -- see card_title_stdin
    # there for why every backend must agree on what "the title" is.
    card_title_file "$1"
}

# _emit_card_html <state> <raw_id> <raw_title> <raw_epic> <raw_model>
#   <raw_gate> <reqs-newline-list> <claimed:0|1> <ready:0|1> <raw_block_reasons>
# Shared renderer for ONE card's HTML block, fed by either the files-mode
# emit_card (below) or the issues-mode emit_card_issues (further down) -- the
# two card sources differ only in HOW they collect these ten fields; the HTML
# itself must never diverge between them (that's what keeps --source=files
# byte-identical regardless of which backend the repo normally runs). All
# *raw_* args are UNESCAPED; this is the only place html_escape runs for
# card body text.
_emit_card_html() {
    local state="$1" raw_id="$2" raw_title="$3" raw_epic="$4" raw_model="$5" raw_gate="$6"
    local reqs="$7" claimed="$8" ready="$9" block_reasons_raw="${10}"
    local id title epic model gate chips_html req
    local claimed_class ready_class ready_title

    id=$(html_escape "$raw_id")
    title=$(html_escape "$raw_title")
    epic=$(html_escape "$raw_epic")
    model=$(html_escape "$raw_model")
    gate=$(html_escape "$raw_gate")

    # Dot visibility/class
    claimed_class="dot claimed"
    ready_class="dot blocked"
    ready_title=""
    if [ "$state" = "backlog" ] && [ "$NO_READY_CHECK" -eq 0 ]; then
        if [ "$ready" -eq 1 ]; then
            ready_class="dot ready"
            ready_title="Ready"
        else
            ready_title="$(html_escape "${block_reasons_raw:-Blocked}")"
        fi
    fi

    # Build requires + gate chip HTML (string-concatenated; no arrays needed)
    chips_html=""
    while IFS= read -r req; do
        [ -z "$req" ] && continue
        chips_html="${chips_html}<span class=\"chip requires\">$(html_escape "$req")</span>"
    done <<EOF_REQS
$reqs
EOF_REQS
    if [ -n "$gate" ]; then
        chips_html="${chips_html}<span class=\"chip gate\">${gate}</span>"
    fi

    printf '        <div class="card" data-state="%s" data-id="%s" data-epic="%s" data-ready="%s" data-title="%s">\n' \
        "$state" "$id" "$epic" "$ready" "$title"
    printf '          <div class="card-top">\n'
    printf '            <code class="card-id">%s</code>\n' "$id"
    printf '            <div class="card-badges">\n'
    if [ -n "$epic" ]; then
        printf '              <span class="badge epic" data-epic="%s">%s</span>\n' "$epic" "$epic"
    fi
    if [ -n "$model" ]; then
        printf '              <span class="badge model">%s</span>\n' "$model"
    fi
    printf '            </div>\n'
    printf '            <div class="card-dots">\n'
    if [ "$claimed" -eq 1 ]; then
        printf '              <span class="%s" title="Claimed"></span>\n' "$claimed_class"
    fi
    if [ "$state" = "backlog" ] && [ "$NO_READY_CHECK" -eq 0 ]; then
        printf '              <span class="%s" title="%s"></span>\n' "$ready_class" "$ready_title"
    fi
    printf '            </div>\n'
    printf '          </div>\n'
    if [ -n "$title" ]; then
        printf '          <div class="card-title">%s</div>\n' "$title"
    fi
    if [ -n "$chips_html" ]; then
        printf '          <div class="card-chips">%s</div>\n' "$chips_html"
    fi
    printf '        </div>\n'
}

# emit_card <file> <state>: write one card's HTML block to stdout (files mode)
emit_card() {
    local file="$1" state="$2"
    local raw_id raw_title raw_epic raw_model raw_gate reqs
    local claimed ready block_reasons

    raw_id=$(_kanban_card_id "$file")
    raw_title=$(card_title_text "$file")
    raw_epic=$(card_field "$file" epic)
    raw_model=$(card_field "$file" model)
    raw_gate=$(card_field "$file" gate)
    reqs=$(card_requires "$file")

    # Readiness / claim dots: only for backlog cards; skip when --no-ready-check.
    # Avoids O(N) network calls against done/, in-progress/, review/.
    claimed=0
    ready=0
    block_reasons=""

    if [ "$NO_READY_CHECK" -eq 0 ] && [ "$state" = "backlog" ]; then
        if _kanban_claimed "$raw_id" 2>/dev/null; then
            claimed=1
        fi
        if card_ready "$file" 2>/dev/null; then
            ready=1
        else
            block_reasons=$(card_block_reasons "$file" 2>/dev/null \
                | head -5 | tr '\n' ';' | sed 's/;$//' || true)
        fi
    fi

    _emit_card_html "$state" "$raw_id" "$raw_title" "$raw_epic" "$raw_model" "$raw_gate" \
        "$reqs" "$claimed" "$ready" "$block_reasons"
}

# _board_issues_fetch -- ONE REST list read (_issues_rest_list) per board column (4 total,
# fixed regardless of card count -- O(1) total gh calls, never a per-card
# call). Emits TSV rows: <column-state>\t<title>\t<label-csv>. Same
# `--label state:X --state open|closed` shape
# kanban-issues-lib.sh's own _issues_fetch already uses for its backlog/done
# ready-only buckets -- this just parameterizes it over all four board
# columns and additionally asks for `title` (a field _issues_fetch's
# ready-only callers never needed) so cards can show their real title at
# zero extra gh-call cost, instead of falling back to the bare id.
_board_issues_fetch() {
    local repo state gh_state pair out err
    repo=$(_kanban_issues_repo) \
        || { echo "kanban-board: cannot resolve the Issues repo (set KANBAN_ISSUES_REPO, kanban.repo, or an 'origin' remote)" >&2; return 1; }
    err=$(mktemp "${TMPDIR:-/tmp}/kanban-board-issues-err.XXXXXX" 2>/dev/null) \
        || { echo "kanban-board: cannot create a private temp file (mktemp)" >&2; return 1; }
    for pair in "backlog:open" "in-progress:open" "review:open" "done:closed"; do
        state="${pair%%:*}"
        gh_state="${pair##*:}"
        # a read cut by ISSUES_TIMEOUT fails here too; _issues_gh_read names it in $err
        if ! out=$(_issues_rest_list "$repo" "$gh_state" "state:${state}" 500 \
                '.title + "\t" + ([.labels[].name] | join(","))' 2>"$err"); then
            printf 'kanban-board: issue list (REST) failed for state:%s: %s\n' \
                "$state" "$(cat "$err" 2>/dev/null)" >&2
            rm -f "$err"
            return 1
        fi
        [ -n "$out" ] && printf '%s\n' "$out" | sed "s/^/${state}\t/"
    done
    rm -f "$err" 2>/dev/null
    return 0
}

# emit_card_issues <state> <title> <label-csv> <done-ids>: write one card's
# HTML block to stdout (issues mode) -- the Issues-snapshot twin of emit_card.
# A backlog row with no `id:` label is skipped with a stderr warning, same
# as issues_list_ready's own no-id handling (never a silent drop).
emit_card_issues() {
    local bstate="$1" raw_title="$2" label_csv="$3" done_ids="$4"
    local raw_id raw_epic raw_model raw_gate reqs
    local claimed ready block_reasons verdict

    raw_id=$(_issues_label_value "$label_csv" id | head -1)
    if [ -z "$raw_id" ]; then
        printf 'kanban-board: warning -- issue with no id: label skipped (state:%s, labels: %s)\n' \
            "$bstate" "$label_csv" >&2
        return 0
    fi
    raw_epic=$(_issues_label_value "$label_csv" epic | head -1)
    raw_model=$(_issues_label_value "$label_csv" model | head -1)
    raw_gate=$(_issues_label_value "$label_csv" gate | head -1)
    reqs=$(_issues_label_value "$label_csv" requires)

    claimed=0
    ready=0
    block_reasons=""

    if [ "$NO_READY_CHECK" -eq 0 ] && [ "$bstate" = "backlog" ]; then
        verdict=$(issues_card_ready_verdict "$label_csv" "$done_ids")
        case "$verdict" in
            claimed) claimed=1 ;;
            ready)   ready=1 ;;
            dep-blocked:*)  block_reasons="waiting on ${verdict#dep-blocked:} (not done)" ;;
            gate-blocked:*) block_reasons="gate not clear: ${verdict#gate-blocked:}" ;;
            caps-blocked)   block_reasons="missing capability (not in this agent's tier)" ;;
            min-blocked)    block_reasons="needs a newer plugin: $(_issues_label_value "$label_csv" min | paste -sd' ' -) (min: label)" ;;
            *) : ;;   # no-id already handled above; any other verdict just shows "Blocked"
        esac
    fi

    _emit_card_html "$bstate" "$raw_id" "$raw_title" "$raw_epic" "$raw_model" "$raw_gate" \
        "$reqs" "$claimed" "$ready" "$block_reasons"
}

# emit_column <state> <label>: write one board column (header + cards) to stdout
emit_column() {
    local state="$1" label="$2"
    local dir="$KANBAN_DIR/$state"
    [ -d "$dir" ] || return 0

    printf '      <div class="column" data-state="%s">\n' "$state"
    printf '        <div class="col-header">\n'
    printf '          <h2>%s</h2>\n' "$(html_escape "$label")"
    printf '          <span class="col-count">0</span>\n'
    printf '        </div>\n'
    printf '        <div class="cards">\n'
    printf '          <div class="empty-col" style="display:none">No cards</div>\n'

    local f
    for f in "$dir"/*.md; do
        [ -e "$f" ] || continue
        emit_card "$f" "$state"
    done

    printf '        </div>\n'
    printf '      </div>\n'
}

# emit_column_issues <state> <label>: write one board column (header + cards)
# to stdout, sourced from $BOARD_SNAPSHOT (issues mode) -- the Issues twin of
# emit_column. Unlike files mode's "skip the column entirely when the dir is
# missing", every column always renders here: there's no "missing bucket"
# concept for Issues, only "zero cards in this bucket right now" (the
# existing empty-col UI already covers that case).
emit_column_issues() {
    local state="$1" label="$2"

    printf '      <div class="column" data-state="%s">\n' "$state"
    printf '        <div class="col-header">\n'
    printf '          <h2>%s</h2>\n' "$(html_escape "$label")"
    printf '          <span class="col-count">0</span>\n'
    printf '        </div>\n'
    printf '        <div class="cards">\n'
    printf '          <div class="empty-col" style="display:none">No cards</div>\n'

    local bstate row_title row_labels
    while IFS=$'\t' read -r bstate row_title row_labels; do
        [ "$bstate" = "$state" ] || continue
        emit_card_issues "$bstate" "$row_title" "$row_labels" "$DONE_IDS"
    done <<EOF_SNAPSHOT
$BOARD_SNAPSHOT
EOF_SNAPSHOT

    printf '        </div>\n'
    printf '      </div>\n'
}

# emit_card_refs <file> <state>: emit_card's refs twin -- identical field
# extraction off the materialized payload; claim dot from the shared claim
# plane; ready/blocked from the refs-plane composition (deps resolve
# against card refs, not kanban/done/ files).
emit_card_refs() {
    local file="$1" state="$2"
    local raw_id raw_title raw_epic raw_model raw_gate reqs
    local claimed ready block_reasons

    raw_id=$(_kanban_card_id "$file")
    raw_title=$(card_title_text "$file")
    raw_epic=$(card_field "$file" epic)
    raw_model=$(card_field "$file" model)
    raw_gate=$(card_field "$file" gate)
    reqs=$(card_requires "$file")

    claimed=0
    ready=0
    block_reasons=""
    if [ "$NO_READY_CHECK" -eq 0 ] && [ "$state" = "backlog" ]; then
        if _kanban_claimed "$raw_id" 2>/dev/null; then
            claimed=1
        fi
        if _refs_card_ready "$file" "$raw_id" 2>/dev/null; then
            ready=1
        else
            block_reasons=$(_refs_block_reasons "$file" "$raw_id" 2>/dev/null \
                | head -5 | tr '\n' ';' | sed 's/;$//' || true)
        fi
    fi

    _emit_card_html "$state" "$raw_id" "$raw_title" "$raw_epic" "$raw_model" "$raw_gate" \
        "$reqs" "$claimed" "$ready" "$block_reasons"
}

# emit_column_refs <state> <label>: one board column off the materialized
# refs cache ($REFS_BOARD_DIR/<state>/). Like issues mode, every column
# always renders -- there is no "missing bucket" for refs, only empty.
emit_column_refs() {
    local state="$1" label="$2"

    printf '      <div class="column" data-state="%s">\n' "$state"
    printf '        <div class="col-header">\n'
    printf '          <h2>%s</h2>\n' "$(html_escape "$label")"
    printf '          <span class="col-count">0</span>\n'
    printf '        </div>\n'
    printf '        <div class="cards">\n'
    printf '          <div class="empty-col" style="display:none">No cards</div>\n'

    local f
    for f in "$REFS_BOARD_DIR/$state"/*.md; do
        [ -e "$f" ] || continue
        emit_card_refs "$f" "$state"
    done

    printf '        </div>\n'
    printf '      </div>\n'
}

# ---------------------------------------------------------------------------
# Generate HTML
# ---------------------------------------------------------------------------

BOARD_SNAPSHOT=""
DONE_IDS=""
REFS_BOARD_DIR=""
if [ "$SOURCE" = "refs" ]; then
    # ONE sync, then materialize the four rendered columns' payloads into a
    # temp per-state layout the emitters read locally (zero gh, O(1) network).
    _refs_sync_or_warn
    REFS_BOARD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kanban-board-refs-XXXXXX")" \
        || die "mktemp failed"
    for _st in backlog in-progress review "done"; do
        mkdir -p "$REFS_BOARD_DIR/$_st"
        _refs_materialize "$_st" "$REFS_BOARD_DIR/$_st"
    done
fi
if [ "$SOURCE" = "issues" ]; then
    BOARD_SNAPSHOT="$(_board_issues_fetch)" || exit 1
    # DONE_IDS: the `id:` of every done-column row, for issues_card_ready_verdict's
    # dep-satisfied check (same shape issues_list_ready builds for the ready path).
    DONE_IDS="$(printf '%s\n' "$BOARD_SNAPSHOT" | awk -F'\t' '$1=="done"{print $3}' \
        | while IFS= read -r lc; do _issues_label_value "$lc" id | head -1; done)"
fi

TMPFILE="$(mktemp "${TMPDIR:-/tmp}/kanban-board-XXXXXX.html")"

{
cat << 'HTMLHEAD'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Kanban Board</title>
  <style>
    :root {
      --bg:       #0f1117;
      --surface:  #1a1d24;
      --surface2: #22262f;
      --border:   #2e3340;
      --text:     #e4e6ed;
      --muted:    #7b8191;
      --accent:   #4f8ef7;
      --green:    #22c55e;
      --amber:    #f59e0b;
      --grey:     #4b5563;
      --r:        6px;
    }
    *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
      font-size: 13px;
      line-height: 1.45;
      min-height: 100vh;
    }
    /* Toolbar */
    #toolbar {
      position: sticky; top: 0; z-index: 100;
      display: flex; align-items: center; gap: 8px; flex-wrap: wrap;
      padding: 8px 14px;
      background: var(--surface);
      border-bottom: 1px solid var(--border);
    }
    #toolbar-title {
      font-weight: 700; font-size: 13px; color: var(--accent);
      white-space: nowrap; margin-right: 2px;
    }
    #search {
      flex: 1; min-width: 180px;
      padding: 5px 10px;
      background: var(--surface2); border: 1px solid var(--border);
      border-radius: var(--r); color: var(--text); font-size: 12px;
    }
    #search::placeholder { color: var(--muted); }
    #search:focus { outline: none; border-color: var(--accent); }
    select {
      padding: 5px 8px;
      background: var(--surface2); border: 1px solid var(--border);
      border-radius: var(--r); color: var(--text); font-size: 12px;
      cursor: pointer;
    }
    select:focus { outline: none; border-color: var(--accent); }
    .toggle {
      display: flex; align-items: center; gap: 5px;
      cursor: pointer; color: var(--muted); font-size: 12px;
      white-space: nowrap; user-select: none;
    }
    .toggle input { accent-color: var(--accent); cursor: pointer; }
    /* Board */
    #board {
      display: grid;
      grid-template-columns: repeat(4, 1fr);
      gap: 12px; padding: 14px;
      align-items: start;
    }
    @media (max-width: 1000px) { #board { grid-template-columns: repeat(2, 1fr); } }
    @media (max-width:  540px) { #board { grid-template-columns: 1fr; } }
    /* Column */
    .column {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: var(--r);
      overflow: hidden;
      min-width: 0;
    }
    .col-header {
      display: flex; align-items: center; justify-content: space-between;
      padding: 8px 12px;
      background: var(--surface2);
      border-bottom: 1px solid var(--border);
    }
    .col-header h2 {
      font-size: 11px; font-weight: 700;
      text-transform: uppercase; letter-spacing: .07em;
      color: var(--muted);
    }
    .col-count {
      background: var(--border); color: var(--text);
      font-size: 11px; font-weight: 600;
      padding: 1px 7px; border-radius: 9px;
    }
    .cards {
      padding: 8px; display: flex; flex-direction: column; gap: 5px;
      max-height: 82vh; overflow-y: auto;
    }
    .cards::-webkit-scrollbar { width: 4px; }
    .cards::-webkit-scrollbar-thumb { background: var(--border); border-radius: 2px; }
    .empty-col { padding: 14px 12px; text-align: center; color: var(--muted); font-size: 11px; }
    /* Card */
    .card {
      background: var(--surface2);
      border: 1px solid var(--border);
      border-radius: var(--r);
      padding: 8px 10px;
      transition: border-color .12s;
    }
    .card:hover { border-color: var(--accent); }
    .card[hidden] { display: none; }
    .card-top {
      display: flex; align-items: flex-start; gap: 5px;
      margin-bottom: 5px; flex-wrap: wrap;
    }
    .card-id {
      font-family: ui-monospace, "SF Mono", Menlo, Consolas, monospace;
      font-size: 11px; font-weight: 700;
      color: var(--accent); white-space: nowrap; flex-shrink: 0;
    }
    .card-badges { display: flex; gap: 3px; flex-wrap: wrap; flex: 1; min-width: 0; }
    .badge {
      font-size: 10px; font-weight: 600;
      padding: 1px 6px; border-radius: 4px;
      white-space: nowrap; line-height: 1.7;
    }
    .badge.model { background: var(--border); color: var(--muted); }
    .badge.epic  { color: #fff; }
    .card-dots { display: flex; gap: 4px; align-items: center; margin-left: auto; flex-shrink: 0; }
    .dot {
      width: 8px; height: 8px; border-radius: 50%;
      flex-shrink: 0; display: inline-block; cursor: default;
    }
    .dot.claimed { background: var(--amber); }
    .dot.ready   { background: var(--green); }
    .dot.blocked { background: var(--grey);  }
    .card-title  { font-size: 12px; color: var(--text); margin-bottom: 5px; word-break: break-word; }
    .card-chips  { display: flex; flex-wrap: wrap; gap: 3px; }
    .chip {
      font-size: 10px; line-height: 1.55;
      padding: 1px 5px; border-radius: 3px;
      font-family: ui-monospace, "SF Mono", Menlo, Consolas, monospace;
    }
    .chip.requires { background: #1e3a5f; color: #93c5fd; }
    .chip.gate     { background: #2d1b00; color: #fbbf24; }
  </style>
</head>
<body>
  <div id="toolbar">
    <span id="toolbar-title">Kanban</span>
    <input id="search" type="search" placeholder="Search id or title...">
    <select id="epic-filter"><option value="">All epics</option></select>
    <select id="state-filter">
      <option value="">All states</option>
      <option value="backlog">Backlog</option>
      <option value="in-progress">In Progress</option>
      <option value="review">Review</option>
      <option value="done">Done</option>
    </select>
    <label class="toggle"><input type="checkbox" id="ready-only"> Ready only</label>
  </div>
  <div id="board">
HTMLHEAD

    if [ "$SOURCE" = "issues" ]; then
        emit_column_issues "backlog"     "Backlog"
        emit_column_issues "in-progress" "In Progress"
        emit_column_issues "review"      "Review"
        emit_column_issues "done"        "Done"
    elif [ "$SOURCE" = "refs" ]; then
        emit_column_refs "backlog"     "Backlog"
        emit_column_refs "in-progress" "In Progress"
        emit_column_refs "review"      "Review"
        emit_column_refs "done"        "Done"
    else
        emit_column "backlog"     "Backlog"
        emit_column "in-progress" "In Progress"
        emit_column "review"      "Review"
        emit_column "done"        "Done"
    fi

cat << 'HTMLFOOT'
  </div>
  <script>
    (function () {
      // Deterministic hue from epic name -- same string always yields the same hue
      function epicHue(s) {
        var h = 0, i, c;
        for (i = 0; i < s.length; i++) {
          c = s.charCodeAt(i);
          h = ((h * 31) + c) % 360;
        }
        return (h + 360) % 360;
      }

      // Assign epic badge background colours
      var epicColors = {};
      document.querySelectorAll('.badge.epic').forEach(function (el) {
        var e = el.dataset.epic || el.textContent.trim();
        if (!epicColors[e]) {
          epicColors[e] = 'hsl(' + epicHue(e) + ',55%,38%)';
        }
        el.style.background = epicColors[e];
      });

      // Populate the epic filter dropdown from the live DOM
      var epicSel = document.getElementById('epic-filter');
      var epicSeen = {};
      document.querySelectorAll('.card').forEach(function (c) {
        var e = c.dataset.epic;
        if (e && !epicSeen[e]) { epicSeen[e] = 1; }
      });
      Object.keys(epicSeen).sort().forEach(function (e) {
        var opt = document.createElement('option');
        opt.value = e;
        opt.textContent = e;
        epicSel.appendChild(opt);
      });

      // Update visible-card count badges for each column
      function updateCounts() {
        document.querySelectorAll('.column').forEach(function (col) {
          var visible = col.querySelectorAll('.card:not([hidden])').length;
          var badge = col.querySelector('.col-count');
          if (badge) { badge.textContent = visible; }
          var empty = col.querySelector('.empty-col');
          if (empty) { empty.style.display = (visible === 0) ? '' : 'none'; }
        });
      }

      // Apply all active filters to the card list
      function applyFilters() {
        var search    = document.getElementById('search').value.toLowerCase();
        var epicF     = document.getElementById('epic-filter').value;
        var stateF    = document.getElementById('state-filter').value;
        var readyOnly = document.getElementById('ready-only').checked;

        document.querySelectorAll('.card').forEach(function (card) {
          var id    = (card.dataset.id    || '').toLowerCase();
          var title = (card.dataset.title || '').toLowerCase();
          var epic  = card.dataset.epic  || '';
          var state = card.dataset.state || '';
          var ready = (card.dataset.ready === '1');

          var show = true;
          if (search && id.indexOf(search) < 0 && title.indexOf(search) < 0) { show = false; }
          if (epicF   && epic  !== epicF)  { show = false; }
          if (stateF  && state !== stateF) { show = false; }
          if (readyOnly && !ready)          { show = false; }

          if (show) { card.removeAttribute('hidden'); }
          else      { card.setAttribute('hidden', ''); }
        });

        updateCounts();
      }

      document.getElementById('search').addEventListener('input', applyFilters);
      epicSel.addEventListener('change', applyFilters);
      document.getElementById('state-filter').addEventListener('change', applyFilters);
      document.getElementById('ready-only').addEventListener('change', applyFilters);

      updateCounts();
    })();
  </script>
</body>
</html>
HTMLFOOT

} > "$TMPFILE"

mv "$TMPFILE" "$OUTPUT"
[ -n "$REFS_BOARD_DIR" ] && rm -rf "$REFS_BOARD_DIR"
printf '%s\n' "$OUTPUT"
