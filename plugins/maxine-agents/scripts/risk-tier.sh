#!/bin/bash
# scripts/risk-tier.sh -- explicit risk tiering for a change. Every unit of work carries a tier, L | M | H, computed from EXPLICIT criteria (path
# patterns, invariant tests touched, secret-shaped added lines, change size as a floor-raiser only), never a model's confidence or diff size alone.
# The tier decides what the loop may do unattended: at or under `risk.autoMergeCap` (default M) the orchestrator merges; above it a HUMAN merges
# (hooks/guard-risk-tier.sh blocks `gh pr merge`, merge-queue.sh exits 16 and leaves the PR open). A secret-shaped added line is merge=human with a
# secret-hold reason WHATEVER the cap (held in every risk.gate mode but off).
#   classify [--base <ref>] [--head <ref>] [--card <id>] [--card-file <f>] [--files <list-file>] [--json]   (see the classify note below)
#   cap | allows <tier> | max <tier> <tier>   the effective cap (see _rt_cap); rc 0 iff <tier> is at or under it, rc 1 above; the higher of two tiers
# Criteria: see the block above `_rt_list`. Exit codes: 0 verdict/ok, 1 (`allows` only: above cap), 2 usage / not a git repo / the diff cannot
# be read (numstat failed). Deterministic and offline: no network, no gh, no jq (grep/awk/git only). bash-3.2-safe.
set -u

_rt_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rt_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rt_dir/../lib/pull-mode.sh"
# shellcheck source=/dev/null
. "$_rt_dir/../lib/doc-only.sh"          # devloop_default_base (committed-config's branch), devloop_default_base_ref (the classify base)
# shellcheck source=/dev/null
. "$_rt_dir/../lib/committed-config.sh"  # devloop_committed_config

# _rt_cfg <key> [default] -- every risk.* knob this script reads. At merge time the callers that
# judge a merge (guard-risk-tier.sh, merge-queue.sh) export DL_RISK_FROM_COMMITTED=1: the tier
# criteria and caps then come from the default branch's COMMITTED config, so a PR cannot narrow
# risk.highPaths or raise risk.autoMergeCap to lower the bar for its own merge. Otherwise
# (planning, a plain shell) the working-tree config.
_rt_cfg() {
    if [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ]; then
        devloop_committed_config_strict "$@"
    else
        devloop_config "$@"
    fi
}

die() { echo "risk-tier: $*" >&2; exit 2; }

_rt_rank() { case "${1:-}" in H) echo 3 ;; M) echo 2 ;; L) echo 1 ;; *) echo 0 ;; esac; }
_rt_norm() {
    # Accept l/m/h in any case, "low|medium|high" words; anything else -> "".
    case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
        h|high) echo H ;; m|med|medium) echo M ;; l|low) echo L ;; *) echo "" ;;
    esac
}
_rt_max() {
    local a="$1" b="$2"
    if [ "$(_rt_rank "$a")" -ge "$(_rt_rank "$b")" ]; then echo "$a"; else echo "$b"; fi
}

# Criteria (every list is a devloop_config string array of shell globs matched against the repo-relative path with `case`, so `*` crosses `/`):
#   risk.highPaths       -> H   the config seam and permissions, CI workflows, hook dirs, auth/secret/payment/crypto/security path segments, migrations,
#                               infrastructure; includes the tiering knobs' own home (.claude/maxine-agents.json): changing the tiering logic is itself H-tier.
#   risk.mediumPaths     -> M   shell scripts, build manifests and lockfiles, API/schema paths.
#   risk.invariantPaths  -> M   an invariant test touched; H when the diff SHRINKS one (deletions exceed additions: an assertion removed, the
#                               agent-specific reward-hacking mode); edits and additions stay M.
#   gate.coverage.floor  -> H   the committed floor at the head is lower than at the merge-base, or a numeric floor became null/absent:
#                               invariant-weakened, reported as coverage-floor-lowered(<b>-><h>). Diff mode only; raising it adds nothing. Also H:
#                               gate.coverage.command emptied (coverage-command-emptied) and gate.coverage.scope narrowed while the leg stays on
#                               (coverage-scope-narrowed).
#   risk.secretPatterns  -> H   an ERE matching an ADDED diff line (case-insensitive), outside risk.secretAllowPaths (fixtures and docs). Reported as
#                               secrets=N; any hit also forces merge=human (secret-hold), whatever the cap.
#   gitlink (mode 160000, a submodule pointer added/bumped/removed) -> H, reason gitlink(<path>); diff mode only: --files carries no modes.
#   risk.largeDiffLines  -> M   added+deleted lines over this raise L to M (0 disables). Size never reaches H alone.
#   risk.autoMergeCap / risk.unattendedCap / risk.gate: see `cap` and docs/config-spec.md.
# _rt_list <key> -- one glob/pattern per line from a string-array knob
# (JSON-escaped text, same extraction idiom as check-pre-pr's docOnlyGlobs).
# at merge time a strict read that cannot answer (rc 2, a memo miss: the up-front probe
# below already answered) dies -- an empty list there would classify an H change L. The caller runs
# this in a command substitution, so it adds `|| exit 2`. Outside a merge, unchanged.
_rt_list() {
    local raw rc=0
    raw=$(_rt_cfg "$1" 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$rc" -ne 2 ] || [ "${DL_RISK_FROM_COMMITTED:-}" != "1" ] \
            || die "cannot classify: $1 could not be read from the committed config"
        raw=""
    fi
    [ -n "$raw" ] || return 0
    printf '%s' "$raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//'
}
# devloop-config-key: risk.highPaths risk.mediumPaths risk.invariantPaths risk.secretPatterns risk.secretAllowPaths

# _rt_match <path> <globs...newline-separated> -- rc 0 iff any glob matches.
# the globs in $_rt_icase_globs (the pull-mode state file, and .claude itself -- a committed .claude symlink
# redirects the state file) also match in any letter case: on a case-folding filesystem (macOS APFS) .claude/.PULL-MODE
# and .Claude/.pull-mode ARE that file. Every other glob stays case-sensitive.
_rt_icase_globs=' .claude .claude/.pull-mode */.claude/.pull-mode '
_rt_match() {
    local path="$1" globs="$2" g lc=""
    [ -n "$globs" ] || return 1
    while IFS= read -r g; do
        [ -n "$g" ] || continue
        # shellcheck disable=SC2254 # $g is a glob by design: this arm is the match
        case "$path" in
            $g) return 0 ;;
        esac
        case "$_rt_icase_globs" in
            *" $g "*)
                [ -n "$lc" ] || lc=$(printf '%s' "$path" | LC_ALL=C tr '[:upper:]' '[:lower:]')
                # shellcheck disable=SC2254
                case "$lc" in $g) return 0 ;; esac ;;
        esac
    done <<EOF
$globs
EOF
    return 1
}

# _rt_cap_for <on|off> -- the cap pull mode <mode> picks: risk.unattendedCap for on, else
# risk.autoMergeCap; an unparsable value is M. At merge time a strict read that cannot answer dies, never the M fallback.
_rt_cap_for() {
    local key=risk.autoMergeCap v rc=0 cap
    [ "$1" != "on" ] || key=risk.unattendedCap
    v=$(_rt_cfg "$key" M) || rc=$?
    if [ "$rc" -eq 2 ] && [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ]; then
        die "cannot pick the cap: $key could not be read from the committed config"
    fi
    cap=$(_rt_norm "$v")
    [ -n "$cap" ] || cap=M
    printf '%s\n' "$cap"
}
# devloop-config-key: risk.autoMergeCap risk.unattendedCap

# _rt_cap -- the effective cap. At merge time (DL_RISK_FROM_COMMITTED=1) pull mode comes from
# devloop_pull_mode_merge (lib/pull-mode.sh): the owner's state file in the main worktree when git does
# not track it, else the default branch's committed pullMode.default (strict: exit 2 when it cannot be
# read); a state file the judged branch could have planted yields two modes, and the STRICTER of their
# caps judges. Every call site runs this in a command substitution and adds `|| exit 2`.
_rt_cap() {
    local pm cap modes m c
    if [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ]; then
        pm=$(devloop_pull_mode_merge) \
            || die "cannot pick the cap: the committed pullMode.default could not be read"
        modes="${pm%% *}"
        cap=""
        for m in $(printf '%s' "$modes" | tr ',' ' '); do
            c=$(_rt_cap_for "$m") || exit 2
            if [ -z "$cap" ] || [ "$(_rt_rank "$c")" -lt "$(_rt_rank "$cap")" ]; then cap="$c"; fi
        done
        [ -n "$cap" ] || die "cannot pick the cap: no pull mode resolved"
        printf '%s\n' "$cap"
        return 0
    fi
    pm=$(devloop_pull_mode_effective "$(_devloop_repo_root)" 2>/dev/null || echo off)
    pm="${pm%% *}"
    if [ "$pm" = "on" ]; then
        cap=$(_rt_norm "$(_rt_cfg risk.unattendedCap M)")
    else
        cap=$(_rt_norm "$(_rt_cfg risk.autoMergeCap M)")
    fi
    [ -n "$cap" ] || cap=M
    printf '%s\n' "$cap"
}

# _rt_card_risk <card-body-text> -- the declared `Risk: <T>` field: the HIGHEST tier among every field in the body (a
# declaration only raises, so an earlier quoted `**Risk:** L` can never hide a later `Risk: H`). At line start the label
# may be plain or bold; mid-line (the template's `**Type:** bug (x) · **Risk:** M`) only the bold label form
# counts, and the value must be a tier word/letter, so prose like "the risk: is high" never matches.
_rt_card_risk() {
    local m v t best="" br=0 r
    m=$(printf '%s\n' "$1" | grep -o -i -E '(^[[:space:]]*(\*\*)?|[^[:alnum:]]\*\*)risk(:\*\*|\*\*:|:)[[:space:]]*(high|medium|med|low|[lmh])([^[:alnum:]]|$)')
    [ -n "$m" ] || return 0
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        t=$(printf '%s\n' "$v" | sed -E 's/^.*(:|\*\*)[[:space:]]*([A-Za-z]+).*$/\2/')
        r=$(_rt_rank "$(_rt_norm "$t")")
        if [ -z "$best" ] || [ "$r" -gt "$br" ]; then best="$t"; br="$r"; fi
    done <<RTEOF
$m
RTEOF
    printf '%s\n' "$best"
}

# at merge time the criteria come from the default branch's committed config AND committed defaults.json.
# A git that cannot answer for the latter must not read as "no criteria" (empty lists classify an H change L): probe
# once here, at top level, memoized, so the command substitutions below all see the same answer -- else exit 2.
if [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ] && [ "${1:-}" != "max" ]; then
    # the memo is plain variables; none inherited from the environment (merge-queue runs this directly) may
    # plant a "hit"
    ! command -v devloop_committed_memo_reset >/dev/null 2>&1 || devloop_committed_memo_reset
    _DL_COMMITTED_MEMO=1
    # layer 2 (the repo's own committed config) first; a git that cannot read it must not let the
    # strict reads below fall through to the plugin defaults. The probe fills the memo, so they all agree.
    _devloop_committed_json || { [ $? -ne 2 ] || die "cannot classify: the committed config could not be read (${DL_COMMITTED_ERR:-git failed})"; }
    devloop_committed_defaults_check || die "cannot classify: the committed defaults.json could not be read (${DL_COMMITTED_ERR:-git failed})"
fi

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: risk-tier.sh {classify [opts]|cap|allows <tier>|max <a> <b>}"
shift

# classify: computes the tier of base...head (three-dot: the merge-base; a head contained in the base, from the base's tip). --base defaults to the default branch as an exact full ref (origin/HEAD's
# target, else refs/remotes/origin/main, else refs/heads/main with no remote at all), --head to HEAD; the merge guard passes its own --base (it asks
# the remote when origin/HEAD is unset). --card/--card-file read the card body for a `Risk: <T>` line (the PLANNED tier, declared at breakdown time):
# it can only RAISE the computed tier, never lower it. --files classifies a newline-separated path list instead of a diff (planning time: a card's
# declared touch-set), so no secret scan, invariant-weakening or size legs run there. Prints ONE line:
#   tier=<T> planned=<T|-> computed=<T> cap=<T> merge=<auto|human> files=<n> lines=<n> secrets=<n> reasons=<kind(path);...>
# (one ASCII line: a control byte or a byte past ASCII in a path prints as "?"; an unparsable numstat record is "unparsable-numstat-record", tier H;
# a --raw record with no path after it is "unparsable-raw-record", tier H) or a JSON object with --json. Always exit 0 on a verdict.
# cap: prints the effective cap: risk.unattendedCap when pull mode is on (an unattended block), else risk.autoMergeCap. At merge time
# (DL_RISK_FROM_COMMITTED=1) a .claude/.pull-mode that git tracks (a branch committed it) is not trusted: the stricter of the two modes' caps judges.
case "$cmd" in
cap)
    _rt_cap || exit 2
    exit 0
    ;;
allows)
    t=$(_rt_norm "${1:-}")
    [ -n "$t" ] || die "allows <L|M|H>"
    cap=$(_rt_cap) || exit 2
    [ "$(_rt_rank "$t")" -le "$(_rt_rank "$cap")" ] && exit 0
    exit 1
    ;;
max)
    a=$(_rt_norm "${1:-}"); b=$(_rt_norm "${2:-}")
    [ -n "$a" ] && [ -n "$b" ] || die "max <L|M|H> <L|M|H>"
    _rt_max "$a" "$b"
    exit 0
    ;;
classify) ;;
*) die "unknown command '$cmd' (want classify|cap|allows|max)" ;;
esac

base=""; head="HEAD"; card=""; card_file=""; files_from=""; json=0
while [ $# -gt 0 ]; do
    case "$1" in
        --base) base="${2:-}"; shift 2 ;;
        --head) head="${2:-}"; shift 2 ;;
        --card) card="${2:-}"; shift 2 ;;
        --card-file) card_file="${2:-}"; shift 2 ;;
        --files) files_from="${2:-}"; shift 2 ;;
        --json) json=1; shift ;;
        *) die "classify: unknown argument '$1'" ;;
    esac
done

root=$(_devloop_repo_root) || die "not in a git repo"
[ -n "$root" ] || die "not in a git repo"

# --- the file list (+ per-file added/deleted counts from a diff) -----------
# numstat records, NUL-terminated in a file: "<added>\t<deleted>\t<path>" (binary: "-\t-\t<path>").
# -z: git never quotes a name there, so the path globs see the real path -- a plain --numstat writes
# "hooks/\303\251.sh" (core.quotePath) and the leading quote defeated every glob.
# --no-renames: a rename is its delete plus its add, so both real paths are matched.
_rt_ns=$(mktemp "${TMPDIR:-/tmp}/risk-tier-numstat.XXXXXX" 2>/dev/null) || die "cannot create a temp file"
_rt_raw=$(mktemp "${TMPDIR:-/tmp}/risk-tier-raw.XXXXXX" 2>/dev/null) || die "cannot create a temp file"
trap 'rm -f "$_rt_ns" "$_rt_raw"' EXIT
# the same range also read as --raw (modes), to spot a gitlink (160000, a submodule bump), which
# numstat shows as a one-line text change. A raw read that fails fails the whole range read (exit 2).
_rt_numstat() {
    # diff.ignoreSubmodules / a .gitmodules `ignore =` would drop a gitlink from BOTH reads with exit 0
    # (the bump then classifies L): force them off, as review-stamp.sh does. _rt_failed names the read that failed.
    _rt_failed=numstat
    git -C "$root" -c diff.ignoreSubmodules=none diff --numstat -z --no-renames --ignore-submodules=none "$@" > "$_rt_ns" 2>/dev/null \
        || return 1
    _rt_failed=raw
    git -C "$root" -c diff.ignoreSubmodules=none diff --raw -z --no-renames --ignore-submodules=none "$@" > "$_rt_raw" 2>/dev/null
}
mode="diff"
if [ -n "$files_from" ]; then
    mode="files"
    # --files carries paths only, no modes: a gitlink in a declared touch-set cannot be told from a file
    # here (planning time; the real diff is classified again at merge time, where the modes are read)
    [ -f "$files_from" ] || die "--files: no such file '$files_from'"
    grep -v '^[[:space:]]*$' "$files_from" | sed 's/^/0	0	/' | tr '\n' '\000' > "$_rt_ns"
else
    git -C "$root" rev-parse --git-dir >/dev/null 2>&1 || die "not in a git repo"
    # Resolve refs in the CALLER's checkout first: a linked worktree's HEAD
    # (or a branch name it has checked out) is not the main checkout's, and
    # every git call below anchors on $root (the main checkout). Objects
    # are shared, so the resolved sha is valid from either.
    if r=$(git rev-parse --verify -q "$head^{commit}" 2>/dev/null) && [ -n "$r" ]; then head="$r"; fi
    if [ -n "$base" ]; then
        # an explicit --base that does not resolve is an error, not "no base": classifying
        # the tree against HEAD instead gives files=0, tier L
        r=$(git rev-parse --verify -q "$base^{commit}" 2>/dev/null) && [ -n "$r" ] \
            || die "--base '$base' does not resolve to a commit"
        base="$r"
    fi
    if [ -z "$base" ]; then
        # the default branch as an exact full ref (lib/doc-only.sh devloop_default_base_ref:
        # origin/HEAD's target, else refs/remotes/origin/main, else refs/heads/main with no remote)
        # A local branch named "origin/main" must not stand in for the remote.
        base=$(devloop_default_base_ref 2>/dev/null) || base=""
    fi
    if [ -n "$base" ] && git -C "$root" rev-parse --verify -q "$base" >/dev/null 2>&1 \
        && git -C "$root" rev-parse --verify -q "$head" >/dev/null 2>&1; then
        # a head contained in the base (merging the base changes nothing, a lane whose lanes under it squash-merged) is
        # measured from the base's tip: the older merge-base would count what the base already holds as this change
        head=$(devloop_contained_tip "$base" "$head")
        # a numstat that fails is a classify error (exit 2), never an empty change: the scan below
        # runs only when files>0, so "no files" would let a secret through
        if ! _rt_numstat "$base...$head"; then
            _rt_numstat "$base" "$head" \
                || die "git diff --$_rt_failed $base $head failed: the change cannot be classified"
        fi
    else
        # No usable base (a fresh repo, an unborn branch): classify the
        # working tree against HEAD so the verdict is never vacuous.
        _rt_numstat HEAD \
            || die "git diff --$_rt_failed HEAD failed: the change cannot be classified"
    fi
fi

# Read one knob in this shell first: the $( ) reads below are subshells, and a note or cache set inside one is lost to the next.
_rt_cfg risk.largeDiffLines 400 >/dev/null || true
high=$(_rt_list risk.highPaths) || exit 2
medium=$(_rt_list risk.mediumPaths) || exit 2
invariant=$(_rt_list risk.invariantPaths) || exit 2
secret_pats=$(_rt_list risk.secretPatterns) || exit 2
secret_allow=$(_rt_list risk.secretAllowPaths) || exit 2
_rt_rc=0
large=$(_rt_cfg risk.largeDiffLines 400) || _rt_rc=$?
if [ "$_rt_rc" -eq 2 ] && [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ]; then
    die "cannot classify: risk.largeDiffLines could not be read from the committed config"
fi
case "$large" in ''|*[!0-9]*) large=400 ;; esac

tier=L
reasons=""
files=0
lines=0
secrets=0
_rt_cfg_changed=0
_rt_reason() { reasons="${reasons:+$reasons;}$1"; }

_rt_tab='	'
while IFS= read -r -d '' rec; do
    [ -n "$rec" ] || continue
    files=$((files + 1))
    case "$rec" in
        *"$_rt_tab"*"$_rt_tab"*) ;;
        *) tier=H; _rt_reason "unparsable-numstat-record"; continue ;;   # fail closed
    esac
    add="${rec%%"$_rt_tab"*}"; rest="${rec#*"$_rt_tab"}"
    del="${rest%%"$_rt_tab"*}"; path="${rest#*"$_rt_tab"}"
    [ -n "$path" ] || { tier=H; _rt_reason "unparsable-numstat-record"; continue; }
    case "$add" in ''|*[!0-9]*) add=0 ;; esac
    case "$del" in ''|*[!0-9]*) del=0 ;; esac
    lines=$((lines + add + del))
    _rt_is_cfg=0
    case "$path" in (.claude/maxine-agents.json|.claude/dev-loop.json) _rt_cfg_changed=1; _rt_is_cfg=1 ;; esac
    if _rt_match "$path" "$high" || [ "$_rt_is_cfg" = 1 ]; then
        tier=$(_rt_max "$tier" H); _rt_reason "high-path($path)"
    elif _rt_match "$path" "$medium"; then
        tier=$(_rt_max "$tier" M); _rt_reason "medium-path($path)"
    fi
    if _rt_match "$path" "$invariant"; then
        if [ "$mode" = "diff" ] && [ "$del" -gt "$add" ]; then
            tier=$(_rt_max "$tier" H); _rt_reason "invariant-weakened($path:+$add/-$del)"
        else
            tier=$(_rt_max "$tier" M); _rt_reason "invariant-touched($path)"
        fi
    fi
done < "$_rt_ns"

# --- gate.coverage.floor lowered: H --------------------------------------------
# The coverage floor is an invariant like a tests/check-*.sh assertion: a diff that lowers it
# (or removes a numeric floor) weakens the gate that judges every later change, so it is
# invariant-weakened whatever else the diff does. Judged on the committed config at both ends
# of the diff (the merge-base's .claude/maxine-agents.json against the head's), never the working
# tree; diff mode only (--files carries no content). Raising the floor, or a floor that was
# never numeric (null with a reason, absent), adds nothing.
_rt_cov_floor() { # <rev> -> the committed gate.coverage.floor at <rev>, or nothing
    local txt v
    txt=$(git -C "$root" show "$1:.claude/maxine-agents.json" 2>/dev/null || git -C "$root" show "$1:.claude/dev-loop.json" 2>/dev/null) || return 0
    [ -n "$txt" ] || return 0
    # The hooks read the floor with the awk reader (FIRST duplicate key); read it the same
    # way here, and an explicit null at that key is "no numeric floor" even if a later duplicate is a number
    _devloop_json_is_null "$txt" gate.coverage.floor 2>/dev/null && return 0
    v=$(_devloop_awk_getpath "$txt" gate.coverage.floor 2>/dev/null) || v=""
    case "$v" in ''|*[!0-9.]*|.*|*.|*.*.*) return 0 ;; esac
    printf '%s\n' "$v"
}
_rt_cov_key() { # <rev> <dotted-key> -> the committed value at <rev> (raw), or nothing
    local txt
    txt=$(git -C "$root" show "$1:.claude/maxine-agents.json" 2>/dev/null || git -C "$root" show "$1:.claude/dev-loop.json" 2>/dev/null) || return 0
    [ -n "$txt" ] || return 0
    _devloop_getpath "$txt" "$2" 2>/dev/null || true
}
if [ "$mode" = "diff" ] && [ "$_rt_cfg_changed" -eq 1 ] && [ -n "$base" ]; then
    _rt_cov_base=$(git -C "$root" merge-base "$base" "$head" 2>/dev/null) || _rt_cov_base="$base"
    [ -n "$_rt_cov_base" ] || _rt_cov_base="$base"
    _rt_bf=$(_rt_cov_floor "$_rt_cov_base")
    _rt_hf=$(_rt_cov_floor "$head")
    if [ -n "$_rt_bf" ]; then
        if [ -z "$_rt_hf" ] || awk -v b="$_rt_bf" -v h="$_rt_hf" 'BEGIN { exit !(h + 0 < b + 0) }'; then
            tier=H; _rt_reason "coverage-floor-lowered($_rt_bf->${_rt_hf:-none})"
        fi
    fi
    # the two other ways to weaken the leg: emptying
    # gate.coverage.command turns it off; narrowing gate.coverage.scope (an empty scope -- every
    # path -- becoming a list, or a glob dropped or changed) widens the grace every stale stamp gets
    _rt_bc=$(_rt_cov_key "$_rt_cov_base" gate.coverage.command)
    _rt_hc=$(_rt_cov_key "$head" gate.coverage.command)
    if [ -n "$_rt_bc" ] && [ -z "$_rt_hc" ]; then
        tier=H; _rt_reason "coverage-command-emptied"
    fi
    _rt_bs=$(_rt_cov_key "$_rt_cov_base" gate.coverage.scope | grep -o '"[^"]*"' | sort -u)
    _rt_hs=$(_rt_cov_key "$head" gate.coverage.scope | grep -o '"[^"]*"' | sort -u)
    # an empty head scope counts every path again (wider, not narrower): only a non-empty one narrows
    if [ -n "$_rt_bc" ] && [ -n "$_rt_hc" ] && [ -n "$_rt_hs" ] && [ "$_rt_bs" != "$_rt_hs" ]; then
        _rt_narrow=0
        if [ -z "$_rt_bs" ]; then
            _rt_narrow=1
        else
            while IFS= read -r _rt_g; do
                [ -n "$_rt_g" ] || continue
                printf '%s\n' "$_rt_hs" | grep -qxF -- "$_rt_g" || _rt_narrow=1
            done <<RTSCOPE
$_rt_bs
RTSCOPE
        fi
        if [ "$_rt_narrow" -eq 1 ]; then
            tier=H; _rt_reason "coverage-scope-narrowed"
        fi
    fi
fi

# --- gitlink (submodule pointer) changes: at least H ---------------------------
# A bump swaps the code of a whole vendored tree (and its defaults.json) behind a one-line diff, and its
# on-disk copy lies outside this repo's committed reads. --raw -z: ":<old mode> <new mode> <shas> <status>",
# NUL, path, NUL; a gitlink on either side (added, bumped, removed, or swapped for a file) counts.
# Diff mode only: --files has no modes.
if [ "$mode" = "diff" ]; then
    while IFS= read -r -d '' _rt_meta; do
        # a meta record with no path after it is unreadable: fail closed like an unparsable numstat record
        if ! IFS= read -r -d '' _rt_gpath || [ -z "$_rt_gpath" ]; then
            tier=H; _rt_reason "unparsable-raw-record"; break
        fi
        case "$_rt_meta" in
            ":160000 "*|":"*" 160000 "*)
                tier=H; _rt_reason "gitlink($_rt_gpath)" ;;
        esac
    done < "$_rt_raw"
fi

# --- secret-shaped ADDED lines (diff mode only) ------------------------------
# The scan is a state machine over a TEXT diff, so an added line cannot fake a file
# header ("++ b/README.md" shows as "+++ b/README.md" AFTER the first @@ of its file, i.e. content),
# a NUL byte or a `-diff`/textconv attribute cannot hide a file (--text --no-textconv
# --no-ext-diff), and a name git would quote is still scanned (core.quotePath=false; a quoted
# header is unquoted, an unparsable one scans under "?", which no allow glob matches). The patterns
# run in ONE `grep -f` pass (linear), and a scan that cannot run counts as a hit (fail closed).
_rt_secret_fail() { secrets=$((secrets + 1)); tier=H; _rt_reason "secret-scan-failed($1)"; }
if [ "$mode" = "diff" ] && [ -n "$secret_pats" ] && [ "$files" -gt 0 ]; then
    # --no-color and explicit prefixes: an operator's color.ui=always or diff.noprefix must not turn
    # every line into one the state machine below does not recognise
    _rt_gd() { git -C "$root" -c core.quotePath=false -c diff.ignoreSubmodules=none diff --ignore-submodules=none --no-color --src-prefix=a/ --dst-prefix=b/ \
        --text --no-textconv --no-ext-diff --unified=0 "$@"; }
    if [ -n "$base" ] && git -C "$root" rev-parse --verify -q "$base" >/dev/null 2>&1; then
        diff_text=$(_rt_gd "$base...$head" 2>/dev/null || _rt_gd "$base" "$head" 2>/dev/null)
    else
        diff_text=$(_rt_gd HEAD 2>/dev/null)
    fi
    if _rt_sd=$(mktemp -d "${TMPDIR:-/tmp}/risk-tier-secrets.XXXXXX" 2>/dev/null); then
        printf '%s\n' "$secret_pats" | grep -v '^$' > "$_rt_sd/pats"
        : > "$_rt_sd/paths"; : > "$_rt_sd/content"
        # an empty diff where numstat counted changed files is a failed read, not "no added lines"
        [ -n "$diff_text" ] || _rt_secret_fail "diff empty"
        # LC_ALL=C + grep -a: bytes are matched as bytes -- under a UTF-8 locale GNU grep treats a
        # matching line with an invalid byte as binary, prints nothing and still exits 0 (review B1)
        printf '%s\n' "$diff_text" | LC_ALL=C awk -v P="$_rt_sd/paths" -v C="$_rt_sd/content" '
            /^diff --git / { hdr = 1; cur = "?"; next }
            hdr && /^\+\+\+ / {
                p = substr($0, 5)
                sub(/\t$/, "", p)   # git appends a TAB to a header path that contains a space
                if (p ~ /^"/) { p = substr(p, 2); sub(/"$/, "", p) }
                if (p ~ /^b\//) p = substr(p, 3); else p = "?"
                cur = p; next
            }
            hdr && /^@@/ { hdr = 0; next }
            hdr { next }
            /^\+/ { print cur > P; print substr($0, 2) > C; next }
        ' 2>/dev/null || _rt_secret_fail "diff unreadable"
        LC_ALL=C grep -a -n -iE -f "$_rt_sd/pats" "$_rt_sd/content" > "$_rt_sd/hits" 2>/dev/null
        _rt_grc=$?
        if [ "$_rt_grc" -gt 1 ]; then
            _rt_secret_fail "pattern error"
        elif [ "$_rt_grc" -eq 0 ]; then
            cut -d: -f1 "$_rt_sd/hits" > "$_rt_sd/nums"
            LC_ALL=C awk 'NR == FNR { m[$1] = 1; next } (FNR in m) { print }' "$_rt_sd/nums" "$_rt_sd/paths" > "$_rt_sd/hitpaths" \
                || _rt_secret_fail "hit mapping"
            # grep said "match": every hit line must map to a path, else the scan is not to be trusted
            _rt_nn=$(wc -l < "$_rt_sd/nums" | tr -d ' '); _rt_np=$(wc -l < "$_rt_sd/hitpaths" | tr -d ' ')
            { [ "$_rt_nn" -gt 0 ] && [ "$_rt_nn" = "$_rt_np" ]; } || _rt_secret_fail "hit mapping"
            _rt_seen=""
            while IFS= read -r cur; do
                [ "$cur" != "?" ] && _rt_match "$cur" "$secret_allow" && continue
                secrets=$((secrets + 1))
                tier=H
                case " $_rt_seen " in *" $cur "*) ;; *) _rt_seen="$_rt_seen $cur"; _rt_reason "secret-pattern($cur)" ;; esac
            done < "$_rt_sd/hitpaths"
        fi
        rm -rf "$_rt_sd"
    else
        _rt_secret_fail "no temp dir"
    fi
fi

# --- size floor-raiser (L -> M only) -----------------------------------------
if [ "$mode" = "diff" ] && [ "$large" -gt 0 ] && [ "$lines" -gt "$large" ] && [ "$tier" = "L" ]; then
    tier=M; _rt_reason "large-diff($lines>$large)"
fi
computed="$tier"

# --- the card's declared tier can only RAISE ---------------------------------
planned="-"
card_body=""
if [ -n "$card_file" ]; then
    [ -f "$card_file" ] && card_body=$(cat "$card_file")
elif [ -n "$card" ] && [ -x "$_rt_dir/kanban.sh" ]; then
    card_body=$(cd "$root" && "$_rt_dir/kanban.sh" show "$card" 2>/dev/null) || card_body=""
fi
if [ -n "$card_body" ]; then
    declared=$(_rt_norm "$(_rt_card_risk "$card_body")")
    if [ -n "$declared" ]; then
        planned="$declared"
        if [ "$(_rt_rank "$declared")" -gt "$(_rt_rank "$tier")" ]; then
            tier="$declared"; _rt_reason "declared($declared)"
        fi
    fi
fi

cap=$(_rt_cap) || exit 2
merge=auto
[ "$(_rt_rank "$tier")" -le "$(_rt_rank "$cap")" ] || merge=human
# a secret-shaped added line holds the merge for a person WHATEVER the cap -- a credential
# pushed to the remote cannot be taken back, so not even risk.autoMergeCap=H auto-merges it
if [ "$secrets" -gt 0 ]; then
    merge=human; _rt_reason "secret-hold"
fi
[ -n "$reasons" ] || reasons="none"
# the verdict is ONE line that callers parse (merge=, tier=): a path name holding a newline, CR or tab
# (read raw) must not split it or plant a field, so every control byte prints as "?";
# so does every byte past ASCII: a name that is not valid UTF-8 made callers' grep (under a UTF-8
# locale) read the verdict as binary and print nothing, and --json invalid. Reasons are display-only.
reasons=$(printf '%s' "$reasons" | LC_ALL=C tr '\000-\037\177-\377' '?')

if [ "$json" -eq 1 ]; then
    esc=$(printf '%s' "$reasons" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf '{"tier":"%s","planned":"%s","computed":"%s","cap":"%s","merge":"%s","files":%s,"lines":%s,"secrets":%s,"reasons":"%s"}\n' \
        "$tier" "$planned" "$computed" "$cap" "$merge" "$files" "$lines" "$secrets" "$esc"
else
    printf 'tier=%s planned=%s computed=%s cap=%s merge=%s files=%s lines=%s secrets=%s reasons=%s\n' \
        "$tier" "$planned" "$computed" "$cap" "$merge" "$files" "$lines" "$secrets" "$reasons"
fi
exit 0
