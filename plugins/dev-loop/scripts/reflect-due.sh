#!/bin/bash
# scripts/reflect-due.sh -- reflection-cadence trigger. Exit 0 ("due") when a reflect pass is due, 1 ("not due")
# otherwise; prints the reason to stdout either way. ONLY the due-check: it does not run the reflect skill. The
# caller runs it when this exits 0, then records the pass with `reflect-due.sh record` so the cadence clock resets.
# A first check with no marker writes one as a baseline and is not due (while that write fails, every check says
# `baseline NOT recorded`, warns on stderr and stays not due). Due when >= --merge-cadence (cadence.reflect.merges, 10) commits
# have landed on the default branch (origin/HEAD, origin/main, origin/master, else main) since the last one, counted
# on origin's copy (`gh pr merge` never fast-forwards the local one; a failed fetch degrades to the cached origin ref,
# then the local branch, then HEAD), OR >= --max-age-hours (cadence.reflect.maxAgeHours, 24) have passed since the last one.
# Marker: <main-repo>/.claude/.last-reflect, `{"ts":"<ISO8601>","merge_count":<N>}` (a baseline keys base_ts; a
# symlink there is refused), shared by worktrees via the common dir. cadence.reflect.mode: auto, nudge (`nudge: reflect -- <reason>`, exit 1) or off.
# Usage: scripts/reflect-due.sh [check] [--merge-cadence N] [--max-age-hours H] [--repo <root>] [--now <ISO8601>]
#        scripts/reflect-due.sh record [--repo <root>] [--now <ISO8601>]  (--now/--repo: test-only). bash-3.2-safe.
set -u

_rd_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rd_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rd_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_rd_dir/../lib/bounded.sh"

# devloop-config-key: cadence.reflect.merges cadence.reflect.maxAgeHours cadence.reflect.mode
cmd="check"
case "${1:-}" in
    check|record) cmd="$1"; shift ;;
esac

repo=""
merge_cadence=""
max_age_hours=""
now_override=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --merge-cadence) merge_cadence="$2"; shift 2 ;;
        --max-age-hours) max_age_hours="$2"; shift 2 ;;
        --now) now_override="$2"; shift 2 ;;
        *) echo "reflect-due.sh: unknown arg '$1'" >&2; exit 2 ;;
    esac
done

_rd_num() {
    local v
    v=$(devloop_config "cadence.reflect.$1" 2>/dev/null) || v=""
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    printf '%s' "$v"
}
[ -n "$merge_cadence" ] || merge_cadence=$(_rd_num merges 10)
[ -n "$max_age_hours" ] || max_age_hours=$(_rd_num maxAgeHours 24)

mode=$(devloop_config "cadence.reflect.mode" 2>/dev/null) || mode=""
case "$mode" in
    ""|auto|nudge|off) ;;
    *) echo "reflect-due.sh: unknown cadence.reflect.mode '$(printf '%s' "$mode" | tr -cd 'A-Za-z0-9_-')' -- reading it as auto" >&2; mode=auto ;;
esac
[ -n "$mode" ] || mode=auto

if [ -z "$repo" ]; then
    repo=$(git rev-parse --show-toplevel 2>/dev/null)
    [ -n "$repo" ] || repo="$(pwd)"
fi

now_iso="$now_override"
[ -n "$now_iso" ] || now_iso=$(date -u +%FT%TZ 2>/dev/null || echo "1970-01-01T00:00:00Z")

# Resolve the MAIN checkout (shared across worktrees).
main_root="$repo"
common_dir=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
[ -n "$common_dir" ] && main_root=$(dirname "$common_dir")

marker="$main_root/.claude/.last-reflect"

default_branch=$(devloop_default_branch_local "$repo")

# Keep origin/$default_branch fresh with a cheap, quiet fetch -- only when an
# `origin` remote actually exists (the hermetic test fixtures below have
# none, and that's not "offline", just "not applicable"). Time-boxed so an
# unreachable remote can't hang the check;
# any fetch failure is non-fatal -- we degrade to whatever the default branch is
# already cached locally, then local main, then HEAD.
if git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    devloop_bounded 10 git -C "$repo" fetch origin "$default_branch" -q 2>/dev/null \
        || echo "reflect-due.sh: fetch origin/$default_branch failed -- using cached ref (offline?)" >&2
fi

merge_ref="refs/remotes/origin/$default_branch"   # full ref: a short "origin/main" resolves to a local branch or tag first
git -C "$repo" rev-parse --verify -q "$merge_ref" >/dev/null 2>&1 || merge_ref="refs/heads/$default_branch"
git -C "$repo" rev-parse --verify -q "$merge_ref" >/dev/null 2>&1 || merge_ref="HEAD"
current_merges=$(git -C "$repo" rev-list --count "$merge_ref" 2>/dev/null)
case "$current_merges" in ''|*[!0-9]*) current_merges=0 ;; esac

# write_marker <ts-key>; both callers refuse a symlink at the marker path first, so nothing is written through one.
write_marker() {
    mkdir -p "$main_root/.claude" 2>/dev/null \
        && { printf '{"%s":"%s","merge_count":%s}\n' "$1" "$now_iso" "$current_merges" > "$marker"; } 2>/dev/null
}

if [ "$cmd" = "record" ]; then
    [ -L "$marker" ] && { echo "reflect-due.sh: refusing to write through the symlink at $marker" >&2; exit 1; }
    write_marker ts || { echo "reflect-due.sh: failed to write $marker" >&2; exit 1; }
    echo "recorded reflect: ts=$now_iso merge_count=$current_merges -> $marker"
    exit 0
fi

# _rd_due <reason> -- a due verdict: exit 0, or under mode nudge a `nudge:` line and exit 1.
_rd_due() {
    if [ "$mode" = "nudge" ]; then echo "nudge: reflect -- $1"; exit 1; fi
    echo "due: $1"; exit 0
}

# -- check --------------------------------------------------------------
# A first check starts the clock instead of firing on a fresh repo; a failed write still answers not due, and says so
# every time. The baseline keys "base_ts", never a real pass's "ts", so reflect.md's 48h fallback holds until `record`.
[ "$mode" != "off" ] || exit 1
# 0 disables a leg; both 0 is a cadence that never fires (the same rule cadence-due.sh applies).
if [ "$merge_cadence" = "0" ] && [ "$max_age_hours" = "0" ]; then
    echo "not due: merges and maxAgeHours are both 0 (cadence disabled)"
    exit 1
fi
if [ -L "$marker" ]; then
    echo "reflect-due.sh: WARNING -- $marker is a symlink; refusing to read or write through it" >&2
    echo "not due: baseline NOT recorded ($marker is a symlink)"
    exit 1
fi
if [ ! -f "$marker" ]; then
    if write_marker base_ts; then
        echo "not due: first check, baseline recorded ($marker)"
    else
        echo "reflect-due.sh: WARNING -- cannot write the baseline to $marker; it stays not due until that path is writable" >&2
        echo "not due: first check, baseline NOT recorded ($marker unwritable)"
    fi
    exit 1
fi

marker_ts=$(sed -n 's/.*"ts":"\([^"]*\)".*/\1/p' "$marker")
[ -n "$marker_ts" ] || marker_ts=$(sed -n 's/.*"base_ts":"\([^"]*\)".*/\1/p' "$marker")
marker_merges=$(sed -n 's/.*"merge_count":\([0-9]*\).*/\1/p' "$marker")

if [ -z "$marker_ts" ] || [ -z "$marker_merges" ]; then
    _rd_due "marker unparseable ($marker) -- treating as never-reflected"
fi

merges_since=$((current_merges - marker_merges))
[ "$merges_since" -lt 0 ] && merges_since=0

if [ "$merge_cadence" != "0" ] && [ "$merges_since" -ge "$merge_cadence" ]; then
    _rd_due "$merges_since merges since last reflect (>= cadence $merge_cadence)"
fi

# Age check (the session-boundary fallback): lexical ISO8601 comparison can't
# express "N hours apart" without epoch math, so convert both timestamps to
# epoch seconds. GNU `-d` first, then BSD `-j -f` (macOS production shell).
# Never crash the caller if neither date flavor parses -- degrade to "not due
# on age" and say so.
now_epoch=$(date -u -d "$now_iso" +%s 2>/dev/null \
    || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$now_iso" +%s 2>/dev/null)
marker_epoch=$(date -u -d "$marker_ts" +%s 2>/dev/null \
    || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$marker_ts" +%s 2>/dev/null)

if [ -n "${now_epoch:-}" ] && [ -n "${marker_epoch:-}" ]; then
    age_hours=$(( (now_epoch - marker_epoch) / 3600 ))
    if [ "$max_age_hours" != "0" ] && [ "$age_hours" -ge "$max_age_hours" ]; then
        _rd_due "session boundary -- ${age_hours}h since last reflect (>= max-age ${max_age_hours}h)"
    fi
    echo "not due: $merges_since merges since last reflect (< cadence $merge_cadence), ${age_hours}h since last reflect (< max-age ${max_age_hours}h)"
    exit 1
fi

echo "not due: $merges_since merges since last reflect (< cadence $merge_cadence); age unavailable (date parse failed)"
exit 1
