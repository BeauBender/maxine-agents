#!/bin/bash
# scripts/cadence-due.sh -- generic, durable cadence trigger: a named recurring activity (groom,
# archReview, harvest, drift) gets a due-check and a recorded marker, run from the loop's step-1 slot.
# Usage: cadence-due.sh check <name> [--merge-cadence N] [--max-age-hours H] [--loc-cadence L] | claim <name> | record <name> | all | default-branch
#   check: exit 0 due, 1 not due; with no marker it writes a local-cache baseline and is not due; while that
#   write fails, every check says `baseline NOT recorded` (and warns on stderr) and stays not due.
#   record: reset the clock. all: a `due:` or `nudge: <name> -- <reason>` line per cadence, exit 0. Mode knob: cadence.<name>.mode.
#   claim: after a due verdict, take a create-only lock refs/maxine-agents/cadence-lock/<name>-<window>
#   (window = marker sha8, `genesis` with no sha); exit 0 owns this firing, 10 another session does.
#   A lock older than cadence.lockStaleMinutes (default 240; 0 never) is stolen.
# Marker: {"ts":"<ISO8601>","merge_count":<N>,"sha":"<default branch sha>"}; a baseline keys base_ts/base_sha.
# drift has no clock: progress-data.sh --drift judges the fix cards on the tracker. claim prints what is due and keeps it in the
# lock, record writes that as "spoke"; both check and claim exit 3 when it is not known. --repo R, --now ISO: test-only. Selftest: tests/check-cadence-due.sh
set -u

_cd_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cd_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_cd_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_cd_dir/../lib/session-id.sh"
_cd_ref_lib="$_cd_dir/../lib/ref-store.sh"

CADENCE_NAMES="groom archReview harvest"

die() { echo "cadence-due.sh: $*" >&2; exit 2; }

cmd="${1:-}"
case "$cmd" in
    check|claim|record) name="${2:-}"; [ -n "$name" ] || die "$cmd requires a cadence name"; shift 2 ;;
    all|default-branch) name=""; shift ;;
    *) die "usage: cadence-due.sh {check <name>|claim <name>|record <name>|all|default-branch} [--merge-cadence N] [--max-age-hours H] [--loc-cadence L] [--repo R] [--now ISO]" ;;
esac

case "${name:-ok}" in
    *[!A-Za-z0-9_-]*) die "invalid cadence name '$name'" ;;
esac

repo=""
merge_cadence=""
max_age_hours=""
loc_cadence=""
now_override=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --merge-cadence) merge_cadence="$2"; shift 2 ;;
        --max-age-hours) max_age_hours="$2"; shift 2 ;;
        --loc-cadence) loc_cadence="$2"; shift 2 ;;
        --now) now_override="$2"; shift 2 ;;
        *) die "unknown arg '$1'" ;;
    esac
done

if [ -z "$repo" ]; then
    repo=$(git rev-parse --show-toplevel 2>/dev/null)
    [ -n "$repo" ] || repo="$(pwd)"
fi

[ "$cmd" != "default-branch" ] || { devloop_default_branch_local "$repo"; exit 0; }

now_iso="$now_override"
[ -n "$now_iso" ] || now_iso=$(date -u +%FT%TZ 2>/dev/null || echo "1970-01-01T00:00:00Z")

# Resolve the git dir (shared across worktrees) for the local cache.
_cd_git_common() {
    git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null
}

# _cd_knob <name> <leaf> <builtin> -- config-resolved knob, numeric floor.
#
# The key is assembled at runtime ("cadence.$1.$2"), so no static miner can
# see it -- the config guards (tests/check-doc-code-consistency.sh,
# tests/check-defaults-complete.sh) read the registration lines below as if
# each were a literal call site. Keep them in sync with the cadences this
# script is invoked for (docs/config-spec.md's cadence.* rows and
# defaults.json's "cadence" object are the two contracts). Registering
# nothing here is a hard failure of both guards, by design.
# devloop-config-key: cadence.groom.merges cadence.groom.maxAgeHours cadence.groom.loc
# devloop-config-key: cadence.archReview.merges cadence.archReview.maxAgeHours cadence.archReview.loc cadence.archReview.exclude
# devloop-config-key: cadence.harvest.merges cadence.harvest.maxAgeHours cadence.harvest.loc
# devloop-config-key: cadence.groom.mode cadence.archReview.mode cadence.harvest.mode cadence.drift.mode
_cd_knob() {
    local v
    v=$(devloop_config "cadence.$1.$2" 2>/dev/null) || v=""
    [ -n "$v" ] || v="$3"
    case "$v" in ''|*[!0-9]*) v="$3" ;; esac
    printf '%s' "$v"
}

# _cd_mode <name> -- auto | nudge | off; an unknown value warns on stderr and reads as auto.
_cd_mode() {
    local m
    m=$(devloop_config "cadence.$1.mode" 2>/dev/null) || m=""
    case "$m" in
        ""|auto) m=auto ;;
        nudge|off) ;;
        *) echo "cadence-due.sh: unknown cadence.$1.mode '$(printf '%s' "$m" | tr -cd 'A-Za-z0-9_-')' -- reading it as auto" >&2; m=auto ;;
    esac
    printf '%s' "$m"
}

# _cd_drift_rows -- progress-data.sh's drift rows as of now, given the alarms the marker says were heard.
_cd_drift_rows() {
    PROGRESS_NOW="$now_iso" /bin/bash "$_cd_dir/progress-data.sh" --drift \
        "$(_cd_marker_line drift | sed -n 's/.*"spoke":"\([^"]*\)".*/\1/p')" 2>/dev/null
}

# _cd_drift_check <rows> -- one `due:` or `not due:` line, and a `drift:` line for what could not be told. rc 3 = not
# known: the tracker was not read, or nothing is due and the family could not be told.
_cd_drift_check() {
    printf '%s\n' "$1" | awk -F'\t' '
        $1 == "not_known" { why = $3 }
        $1 == "pile" || $1 == "family" { n++; t = $1 ": " $3; all = all (all == "" ? "" : "; ") t; if ($2 == 1) due = due (due == "" ? "" : "; ") t }
        $1 == "family" && $3 ~ /^no(t known|thing to count):/ { note = "drift: family " $3; unknown = ($3 ~ /^not known:/) }
        END {
            if (!n) { print "drift: not known -- " (why == "" ? "progress-data.sh gave no answer" : why); exit 3 }
            if (due != "") print "due: drift -- " due
            else if (!unknown) print "not due: drift -- " all
            if (note != "") print note
            exit (due != "" ? 0 : (unknown ? 3 : 1))
        }'
}

# _cd_ident -- the holder that a lock message starts with.
_cd_ident() {
    local ident
    ident=$(devloop_session_identity 2>/dev/null)
    printf '%s' "${ident:-unknown}"
}

# _cd_claim_drift -- the firing lock, then a second look under it: a session that saw the alarm before another one
# recorded it gets a free lock, and must not act again. What the look says is due is printed, and its "spoke" value is
# kept in the lock for the record. rc 3 = not known, or not kept: the lock is let go, and nothing is heard. An
# uncoordinated claim ends at once: the lock that a later call finds may be another session's.
_cd_claim_drift() {
    local out rc win rows said spoke sha lost="drift: not known -- the lock could not keep what this claim would say (remote unreachable or timed out)"
    out=$(_cd_claim_one drift); rc=$?
    case "$rc/$out" in
        0/*uncoordinated*) printf '%s\n' "$lost"; return 3 ;;
        0/*) ;;
        *) printf '%s\n' "$out"; return "$rc" ;;
    esac
    win="${out#*window=}"; win="${win%% *}"
    rows=$(_cd_drift_rows)
    said=$(_cd_drift_check "$rows"); rc=$?
    if [ "$rc" = "0" ]; then
        spoke=$(printf '%s\n' "$rows" | awk -F'\t' '$1 == "spoke" { print $3 }')
        sha=$(_cd_refstore refstore_sha cadence-lock "drift-$win")
        if _cd_refstore refstore_steal cadence-lock "drift-$win" "$sha" "$(_cd_ident) ts=$now_iso spoke=$spoke"; then
            printf '%s\n%s\n' "$out" "$said"
            return 0
        fi
        said="$lost"; rc=3
    elif [ "$rc" = "1" ]; then
        said="held: drift window=$win -- not due any more: another session has recorded it, or it is over"; rc=10
    fi
    _cd_refstore refstore_delete cadence-lock "drift-$win" >/dev/null 2>&1
    printf '%s\n' "$said"
    return "$rc"
}

# _cd_moded <name> <knobs...> -- _cd_check_one under the cadence's mode: off is silent and not due; nudge turns a
# due line into `nudge: <name> -- <reason>` and answers not due.
_cd_moded() {
    local n="$1" mode out rc
    shift
    mode=$(_cd_mode "$n")
    [ "$mode" != "off" ] || return 1
    out=$(_cd_check_one "$n" "$@"); rc=$?
    if [ "$rc" = "0" ] && [ "$mode" = "nudge" ]; then
        printf 'nudge: %s -- %s\n' "$n" "${out#due: $n -- }"
        return 1
    fi
    printf '%s\n' "$out"
    return "$rc"
}

# _cd_refstore <fn> <plane> <args...> -- run one ref-store function from a
# timeout-bounded subshell so a dead remote can't hang the loop. The rc is
# the function's own (refstore_acquire's 0/10/1 contract survives; a
# timeout kill lands in the "cannot say" bucket).
_cd_refstore() {
    _cd_timebox 10 /bin/bash -c 'cd "$1" && lib="$2" && shift 2 && . "$lib" && "$@"' _ "$repo" "$_cd_ref_lib" "$@" 2>/dev/null
}

# _cd_timebox <secs> <cmd...> -- portable time box. perl's alarm FIRST:
# macOS (the bash-3.2 floor this repo targets) ships no GNU `timeout`, so a
# `command -v timeout` guard with an unbounded fallback is a no-op exactly
# where it is needed most. Same idiom as kanban-lib.sh's _kanban_git_tb.
_cd_timebox() {
    local secs="$1"; shift
    if command -v perl >/dev/null 2>&1; then
        perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
    elif command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        "$@"
    fi
}

# _cd_ref_read <name> -- print the durable marker line, rc 1 when absent
# or unreachable.
_cd_ref_read() {
    _cd_refstore refstore_read cadence "$1"
}

# _cd_ref_publish <name> <marker-line> -- best-effort durable publish.
_cd_ref_publish() {
    _cd_refstore refstore_publish cadence "$1" "$2"
}

# _cd_iso_epoch <ISO8601Z> -- epoch seconds via GNU or BSD date; rc 1 when
# unparseable.
_cd_iso_epoch() {
    date -u -d "$1" +%s 2>/dev/null \
        || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null
}

# Mainline freshness + merge counting: identical posture to reflect-due.sh.
default_branch=$(devloop_default_branch_local "$repo")
if git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    _cd_timebox 10 git -C "$repo" fetch origin "$default_branch" -q 2>/dev/null \
        || echo "cadence-due.sh: fetch origin/$default_branch failed -- using cached ref (offline?)" >&2
fi
merge_ref="refs/remotes/origin/$default_branch"   # full ref: a short "origin/main" resolves to a local branch or tag first
git -C "$repo" rev-parse --verify -q "$merge_ref" >/dev/null 2>&1 || merge_ref="refs/heads/$default_branch"
git -C "$repo" rev-parse --verify -q "$merge_ref" >/dev/null 2>&1 || merge_ref="HEAD"
current_merges=$(git -C "$repo" rev-list --count "$merge_ref" 2>/dev/null)
case "$current_merges" in ''|*[!0-9]*) current_merges=0 ;; esac
current_sha=$(git -C "$repo" rev-parse "$merge_ref" 2>/dev/null || echo "")

_cd_cache_file() {
    local gc
    gc=$(_cd_git_common) || return 1
    [ -n "$gc" ] || return 1
    printf '%s/maxine-agents/cadence/%s\n' "$gc" "$1"
}

# _cd_marker_line <name> -- the current marker line, ref-first then local
# cache; prints nothing when neither exists. A ref that answers refreshes the cache.
_cd_marker_line() {
    local n="$1" m cache
    cache=$(_cd_cache_file "$n" 2>/dev/null) || cache=""
    m=$(_cd_ref_read "$n")
    if [ -z "$m" ]; then
        [ -n "$cache" ] && [ -f "$cache" ] && m=$(head -1 "$cache" 2>/dev/null)
    elif [ -n "$cache" ]; then
        { mkdir -p "$(dirname "$cache")" && printf '%s\n' "$m" > "$cache"; } 2>/dev/null
    fi
    printf '%s' "$m"
}

# _cd_window_sha8 <name> -- the current due window's identity: first 8 hex
# of the marker's recorded sha, or "genesis" before any recorded run (a
# baseline carries no "sha", so clones whose baselines differ agree).
# Every session reading the same marker computes the same window, so the
# window-keyed lock ref is contended by exactly the sessions racing to
# fire the same window.
_cd_window_sha8() {
    local sha8
    sha8=$(_cd_marker_line "$1" | sed -n 's/.*"sha":"\([0-9a-f]\{8\}\)[0-9a-f]*".*/\1/p')
    [ -n "$sha8" ] || sha8="genesis"
    printf '%s' "$sha8"
}

# _cd_claim_one <name> -- take this window's firing lock. rc is the
# caller's dispatch: 0 = this session owns the firing (run the activity,
# then `record`); 10 = another session owns it (skip this pass).
_cd_claim_one() {
    local n="$1" win lockkey lockmsg rc lockline holder lock_ts lock_sha
    local stale_min now_epoch lock_epoch age_min
    win=$(_cd_window_sha8 "$n")
    lockkey="${n}-${win}"
    lockmsg="$(_cd_ident) ts=$now_iso"
    _cd_refstore refstore_acquire cadence-lock "$lockkey" "$lockmsg"; rc=$?
    if [ "$rc" = "0" ]; then
        echo "claimed $n window=$win"
        return 0
    fi
    if [ "$rc" != "10" ]; then
        echo "cadence-due.sh: NOTICE -- could not determine lock state (remote unreachable or timed out); proceeding uncoordinated -- a peer MAY also be running '$n'" >&2
        echo "claimed $n window=$win (uncoordinated -- lock plane unreachable)"
        return 0
    fi
    # Held. Steal only past cadence.lockStaleMinutes (0 = never steal).
    stale_min=$(devloop_config "cadence.lockStaleMinutes" 2>/dev/null) || stale_min=""
    [ -n "$stale_min" ] || stale_min=240
    case "$stale_min" in ''|*[!0-9]*) stale_min=240 ;; esac
    lockline=$(_cd_refstore refstore_read cadence-lock "$lockkey")
    holder="${lockline%% ts=*}"
    [ -n "$holder" ] || holder="unknown"
    lock_ts=$(printf '%s' "$lockline" | sed -n 's/.* ts=\([^ ]*\).*/\1/p')
    age_min=""
    if [ -n "$lock_ts" ] \
        && now_epoch=$(_cd_iso_epoch "$now_iso") \
        && lock_epoch=$(_cd_iso_epoch "$lock_ts"); then
        age_min=$(( (now_epoch - lock_epoch) / 60 ))
        [ "$age_min" -lt 0 ] && age_min=0
    fi
    # A lock whose timestamp can't be read can't be proven fresh; only a
    # broken writer produces one (the format is ours), so it steals too.
    if [ "$stale_min" -gt 0 ] && { [ -z "$age_min" ] || [ "$age_min" -ge "$stale_min" ]; }; then
        # COMPARE-AND-SWAP, never delete-then-acquire: two sessions judging
        # the SAME stale lock both reach this branch, and a plain delete has
        # no notion of "the commit I judged stale" -- the second stealer
        # would delete the first's brand-new lock and then acquire the
        # now-absent ref, leaving both convinced they own the firing.
        # refstore_steal only lands while the ref still holds the sha we
        # read, so exactly one stealer wins and the loser sees rc 10.
        lock_sha=$(_cd_refstore refstore_sha cadence-lock "$lockkey")
        if [ -z "$lock_sha" ]; then
            echo "held: $n window=$win -- lock present but its sha could not be read; not stealing blind"
            return 10
        fi
        _cd_refstore refstore_steal cadence-lock "$lockkey" "$lock_sha" "$lockmsg"; rc=$?
        if [ "$rc" = "0" ]; then
            echo "claimed $n window=$win (stole stale lock from $holder, ${age_min:-unknown}m >= ${stale_min}m)"
            return 0
        fi
        echo "held: $n window=$win -- lost the steal race to another session"
        return 10
    fi
    echo "held: $n by $holder (${age_min:-unknown}m old, stale at ${stale_min}m) window=$win"
    return 10
}

_cd_record_one() {
    local n="$1" marker cache oldwin extra="" lock
    # The window being CLOSED, read before the marker moves -- its firing
    # lock is deleted below as best-effort hygiene (correctness never
    # depends on it: the next window keys a different lock ref).
    oldwin=$(_cd_window_sha8 "$n")
    # Heard is what the claim printed, never a new look: an alarm that nobody was told about must still speak.
    if [ "$n" = "drift" ]; then
        lock=$(_cd_refstore refstore_read cadence-lock "drift-$oldwin")
        case "$lock" in
            "$(_cd_ident) ts="*" spoke="*) extra=",\"spoke\":\"${lock#* spoke=}\"" ;;
            *) echo "cadence-due.sh: drift not recorded -- no lock of this session holds what its claim printed (not claimed, stolen, or not readable)" >&2; exit 1 ;;
        esac
    fi
    marker=$(printf '{"ts":"%s","merge_count":%s,"sha":"%s"%s}' "$now_iso" "$current_merges" "$current_sha" "$extra")
    cache=$(_cd_cache_file "$n") || { echo "cadence-due.sh: not a git checkout -- cannot record" >&2; exit 1; }
    mkdir -p "$(dirname "$cache")" 2>/dev/null || { echo "cadence-due.sh: cannot create $(dirname "$cache")" >&2; exit 1; }
    printf '%s\n' "$marker" > "$cache" || { echo "cadence-due.sh: failed to write $cache" >&2; exit 1; }
    if _cd_ref_publish "$n" "$marker"; then
        _cd_refstore refstore_delete cadence-lock "${n}-${oldwin}" >/dev/null 2>&1
        echo "recorded $n: ts=$now_iso merge_count=$current_merges sha=$current_sha (durable ref + cache)"
    else
        echo "cadence-due.sh: WARNING -- durable publish failed for '$n' (offline?); marker recorded LOCALLY only, other machines will still see this cadence as due" >&2
        echo "recorded $n: ts=$now_iso merge_count=$current_merges sha=$current_sha (local cache only)"
    fi
    return 0
}

# _cd_exclude -- cadence.archReview.exclude, one glob per line; rc 1 when it is not a list of strings or the repo's
# config does not parse (the resolver then answers with the default, an empty list).
_cd_exclude() {
    local raw rc=0
    raw=$(devloop_config cadence.archReview.exclude 2>/dev/null) || raw=""
    case "$(printf '%s' "$raw" | sed 's/"[^"]*"//g' | tr -d ' ,\t\r\n')" in '[]') ;; *) return 1 ;; esac
    raw=$(printf '%s' "$raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    if [ -z "$raw" ] && _devloop_slurp_repo_config 2>/dev/null; then
        _devloop_getpath "$_MAXINE_AGENTS_CFG_JSON" cadence.archReview.exclude >/dev/null 2>&1 || rc=$?
        [ -n "$_MAXINE_AGENTS_CFG_JSON" ] && [ "$rc" -le 1 ] || return 1
    fi
    printf '%s' "$raw"
}

# _cd_left_out <path> <glob>... -- rc 0 when a glob matches the whole path; `*` crosses `/`, as in gate.docOnlyGlobs.
_cd_left_out() {
    local path="$1" g
    shift
    for g in "$@"; do
        # shellcheck disable=SC2254 # $g is a glob by design
        case "$path" in ($g) return 0 ;; esac
    done
    return 1
}

# _cd_split_lines <sha> <globs> -- "<counted> <left out>": the lines added and removed since <sha>, by path. A rename
# is a removal at the old path and an addition at the new one, each judged by its own path; a binary file counts as 0.
_cd_split_lines() {
    git -C "$repo" diff --numstat -z --no-renames "$1..$merge_ref" 2>/dev/null | {
        local tab rec add del path counted=0 left=0 IFS=$'\n'
        tab=$(printf '\t')
        # split once, not for each path; without -f a glob would turn into the files of the current directory
        set -f
        # shellcheck disable=SC2086 # one word per line by design
        set -- $2
        while IFS= read -r -d '' rec; do
            add="${rec%%"$tab"*}"; path="${rec#*"$tab"}"
            del="${path%%"$tab"*}"; path="${path#*"$tab"}"
            [ "$add" != "-" ] || continue
            if _cd_left_out "$path" "$@"; then left=$((left + add + del)); else counted=$((counted + add + del)); fi
        done
        printf '%s %s' "$counted" "$left"
    }
}

# _cd_check_one <name> <merges-knob> <age-knob> <loc-knob>
# Prints the verdict line; rc 0 = due, rc 1 = not due.
_cd_check_one() {
    local n="$1" k_merges="$2" k_age="$3" k_loc="$4"
    local marker="" src="" cache marker_ts marker_merges marker_sha

    [ "$n" != "drift" ] || { _cd_drift_check "$(_cd_drift_rows)"; return; }
    if [ "$k_merges" = "0" ] && [ "$k_age" = "0" ] && [ "$k_loc" = "0" ]; then
        echo "not due: $n -- all legs disabled (merges=0, maxAgeHours=0, loc=0)"
        return 1
    fi

    marker=$(_cd_ref_read "$n") && src="ref"
    if [ -z "$marker" ]; then
        cache=$(_cd_cache_file "$n" 2>/dev/null) || cache=""
        if [ -n "$cache" ] && [ -f "$cache" ]; then
            marker=$(head -1 "$cache" 2>/dev/null)
            src="cache"
        fi
    elif cache=$(_cd_cache_file "$n" 2>/dev/null) && [ -n "$cache" ]; then
        # Ref answered: refresh the local cache so a later offline check
        # falls back to the freshest known marker.
        mkdir -p "$(dirname "$cache")" 2>/dev/null && printf '%s\n' "$marker" > "$cache" 2>/dev/null
    fi

    # A cadence that never ran starts its clock here rather than firing on a
    # fresh repo. Cache only: the durable ref belongs to the first real
    # record. A failed write still answers not due, and says so every time.
    # The baseline never uses a real run's "ts"/"sha" keys, so every other
    # reader of the marker still finds no prior run.
    if [ -z "$marker" ]; then
        if [ -n "$cache" ] && mkdir -p "$(dirname "$cache")" 2>/dev/null \
            && { printf '{"base_ts":"%s","merge_count":%s,"base_sha":"%s","baseline":true}\n' \
                "$now_iso" "$current_merges" "$current_sha" > "$cache"; } 2>/dev/null; then
            echo "not due: $n -- first check, baseline recorded"
        else
            echo "cadence-due.sh: WARNING -- cannot write the baseline for '$n' to ${cache:-the local cache}; it stays not due until that path is writable" >&2
            echo "not due: $n -- first check, baseline NOT recorded (${cache:-local cache} unwritable)"
        fi
        return 1
    fi

    marker_ts=$(printf '%s' "$marker" | sed -n 's/.*"ts":"\([^"]*\)".*/\1/p')
    marker_merges=$(printf '%s' "$marker" | sed -n 's/.*"merge_count":\([0-9]*\).*/\1/p')
    marker_sha=$(printf '%s' "$marker" | sed -n 's/.*"sha":"\([^"]*\)".*/\1/p')
    [ -n "$marker_ts" ] || marker_ts=$(printf '%s' "$marker" | sed -n 's/.*"base_ts":"\([^"]*\)".*/\1/p')
    [ -n "$marker_sha" ] || marker_sha=$(printf '%s' "$marker" | sed -n 's/.*"base_sha":"\([^"]*\)".*/\1/p')

    if [ -z "$marker_ts" ] || [ -z "$marker_merges" ]; then
        echo "due: $n -- marker unparseable ($src) -- treating as never-run"
        return 0
    fi

    local merges_since
    merges_since=$((current_merges - marker_merges))
    [ "$merges_since" -lt 0 ] && merges_since=0
    if [ "$k_merges" -gt 0 ] && [ "$merges_since" -ge "$k_merges" ]; then
        echo "due: $n -- $merges_since merges since last run (>= cadence $k_merges) [$src]"
        return 0
    fi

    if [ "$k_loc" -gt 0 ] && [ -n "$marker_sha" ] \
        && git -C "$repo" rev-parse --verify -q "${marker_sha}^{commit}" >/dev/null 2>&1; then
        local shortstat ins del loc globs="" left=""
        if [ "$n" = "archReview" ]; then
            globs=$(_cd_exclude) \
                || echo "cadence-due.sh: cadence.archReview.exclude cannot be read as a list of globs -- every changed line counts" >&2
        fi
        if [ -n "$globs" ]; then
            loc=$(_cd_split_lines "$marker_sha" "$globs")
            left=", ${loc#* } lines left out by cadence.archReview.exclude"
            loc=${loc% *}
        else
            shortstat=$(git -C "$repo" diff --shortstat "${marker_sha}..${merge_ref}" 2>/dev/null)
            ins=$(printf '%s' "$shortstat" | sed -n 's/.*[^0-9]\([0-9][0-9]*\) insertion.*/\1/p')
            del=$(printf '%s' "$shortstat" | sed -n 's/.*[^0-9]\([0-9][0-9]*\) deletion.*/\1/p')
            loc=$(( ${ins:-0} + ${del:-0} ))
        fi
        if [ "$loc" -ge "$k_loc" ]; then
            echo "due: $n -- $loc changed lines since last run (>= loc cadence $k_loc)$left [$src]"
            return 0
        fi
    fi

    if [ "$k_age" -gt 0 ]; then
        local now_epoch marker_epoch age_hours
        now_epoch=$(_cd_iso_epoch "$now_iso")
        marker_epoch=$(_cd_iso_epoch "$marker_ts")
        if [ -n "${now_epoch:-}" ] && [ -n "${marker_epoch:-}" ]; then
            age_hours=$(( (now_epoch - marker_epoch) / 3600 ))
            if [ "$age_hours" -ge "$k_age" ]; then
                echo "due: $n -- session boundary: ${age_hours}h since last run (>= max-age ${k_age}h) [$src]"
                return 0
            fi
        fi
    fi

    echo "not due: $n -- $merges_since merges since last run (< $k_merges or disabled); age/loc within bounds [$src]"
    return 1
}

case "$cmd" in
record)
    _cd_record_one "$name"
    ;;
claim)
    if [ "$name" = "drift" ]; then _cd_claim_drift; else _cd_claim_one "$name"; fi
    ;;
check)
    k_m="${merge_cadence:-$(_cd_knob "$name" merges 0)}"
    k_a="${max_age_hours:-$(_cd_knob "$name" maxAgeHours 0)}"
    k_l="${loc_cadence:-$(_cd_knob "$name" loc 0)}"
    case "$k_m" in ''|*[!0-9]*) k_m=0 ;; esac
    case "$k_a" in ''|*[!0-9]*) k_a=0 ;; esac
    case "$k_l" in ''|*[!0-9]*) k_l=0 ;; esac
    _cd_moded "$name" "$k_m" "$k_a" "$k_l"
    ;;
all)
    for n in $CADENCE_NAMES; do
        k_m=$(_cd_knob "$n" merges 0)
        k_a=$(_cd_knob "$n" maxAgeHours 0)
        k_l=$(_cd_knob "$n" loc 0)
        out=$(_cd_moded "$n" "$k_m" "$k_a" "$k_l")
        case "$out" in (due:*|nudge:*) printf '%s\n' "$out" ;; esac
    done
    _cd_moded drift 0 0 0 | sed '/^not due:/d; /^$/d'
    exit 0
    ;;
esac
