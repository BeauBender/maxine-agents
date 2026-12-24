#!/bin/bash
# scripts/kanban.sh -- path-scoped kanban state driver. Every subcommand commits ONLY kanban paths (files mode) or mutates
# ONLY the mirror Issue (issues mode): staging, moving or promoting a card never touches or waits on in-flight code.
#   kanban.sh stage <card-file> [backlog|staged] | stage-batch <path>... | move <id> <state> [--adopt] | gate-clear <id> |
#   gate-status <id> | show <id> | init | audit       (each takes [--source=files|issues|refs])
# States: backlog | staged | in-progress | review | done. `init` (from scripts/init-generate.sh) bootstraps the kanban PLANE
# idempotently: issues mode creates the label vocabulary (docs/kanban-schema.md); files mode creates the five state dirs under
# <repo>/kanban/ with a placeholder so an empty dir survives `git add`. `audit` is a read-only parity guard (see its arm below).
# --source= (or KANBAN_SOURCE, or kanban.source) picks the backend (precedence and the gh-absent degrade-to-files rule:
# kanban-lib.sh::_kanban_effective_source). issues: the gh mutation ONLY (issues_upsert_card / issues_set_state /
# issues_clear_gate_label), no git mv, file write or kanban commit; refs: the card-ref publish ONLY (kanban-refs-lib.sh, over
# refs/maxine-agents/kanban/* on tracker.remote), no gh. In both a failure is LOUD (stderr, non-zero): a state change that did not happen must not look like it did.
# files: a path-scoped git mv/add + commit against kanban/ (plus the optional KANBAN_DUAL_WRITE=1 best-effort Issues mirror).
set -eu

# an inherited root cache could name another repo; the opt-in guard resolves the root afresh
unset _MAXINE_AGENTS_ROOT_CACHE

_kanban_sh_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_kanban_sh_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_kanban_sh_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_kanban_sh_dir/../lib/ref-store.sh"     # refstore_* (refs backend)
# shellcheck source=/dev/null
. "$_kanban_sh_dir/../lib/session-id.sh"    # actor identity (refs metadata)
# shellcheck source=/dev/null
. "$_kanban_sh_dir/kanban-refs-lib.sh"
# shellcheck source=/dev/null
. "$_kanban_sh_dir/vsm.sh"   # vsm_phase (best-effort value-stream emits)

die() { echo "kanban: $*" >&2; exit 1; }

# _vsm_phase_for_state <state> -- the value-stream phase a kanban state
# transition maps to (docs/vsm-schema.md's vocabulary).
_vsm_phase_for_state() {
    case "$1" in
        in-progress) printf 'implement' ;;
        review)      printf 'review_start' ;;
        *)           printf '%s' "$1" ;;
    esac
}

# _dual_write_card <file> <state> <what> -- best-effort Issue sync after a
# file-side commit already landed. Never touches the file result; on any gh
# failure emits ONE loud stderr warning and returns 0 regardless --
# dual-write NEVER blocks or reports failure on the writer's own exit status.
_dual_write_card() {
    local file="$1" state="$2" what="$3"
    issues_dual_write_requested || return 0
    if ! issues_upsert_card "$file" "$state"; then
        echo "kanban-issues: warning -- dual-write failed to sync ${what} (state:${state}) to Issues: ${ISSUES_LAST_ERROR:-<no detail>}" >&2
    fi
    return 0
}

issues_dual_write_requested() {
    case "${KANBAN_DUAL_WRITE:-}" in
        1 | true | yes) return 0 ;;
        *) return 1 ;;
    esac
}

# Kanban transitions commit to the branch checked out in the CURRENT
# worktree, not necessarily the shared main checkout. Pin KANBAN_ROOT to the
# cwd's worktree toplevel so card_file + the git mv/commit all target it. An
# externally-set KANBAN_ROOT (tests) is respected.
export KANBAN_ROOT="${KANBAN_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
root=$(_kanban_repo_root) || die "not inside a git repo"
sub="${1:-}"
VALID_STATES="backlog staged in-progress review done"

_valid_state() { case " $VALID_STATES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# The PreToolUse commit-branch guard only inspects commands containing the
# literal `git commit`; it won't see kanban.sh's internal commit. Replicate
# its `.expected-branch` check so a kanban transition still honors it.
_guard_branch() {
    # Multi-line sentinel: ANY non-empty, non-# line is an
    # allowed branch; a single-line file names just one.
    local sentinel="$root/.claude/.expected-branch" cur line first="" any=0
    [ -f "$sentinel" ] || return 0
    cur=$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
    while IFS= read -r line; do
        line=$(printf '%s' "$line" | tr -d '[:space:]')
        [ -z "$line" ] && continue
        case "$line" in \#*) continue ;; esac
        any=1
        [ -n "$first" ] || first="$line"
        [ "$cur" = "$line" ] && return 0
    done < "$sentinel"
    [ "$any" -eq 0 ] && return 0
    die "branch guard: on '$cur' but .claude/.expected-branch allows '$first'(+) -- switch back or update the sentinel"
}

# _extract_source <argv...> -- print the first --source=X token found among
# the given args (empty if none).
_extract_source() {
    local a
    for a in "$@"; do
        case "$a" in
            --source=*) printf '%s' "$a"; return 0 ;;
        esac
    done
    printf ''
}

case "$sub" in
stage|stage-batch|move|init|gate-clear) _kanban_require_optin ;;
esac

case "$sub" in
stage)
    file="${2:-}"
    [ -n "$file" ] && [ -f "$file" ] || die "stage <card-file> [backlog|staged] [--source=files|issues|refs]"
    state="backlog"
    source_arg=$(_extract_source "${@:3}")
    for a in "${@:3}"; do
        case "$a" in
            --source=*) ;;
            *) state="$a" ;;
        esac
    done
    _valid_state "$state" || die "invalid state '$state' (want: $VALID_STATES)"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "stage: invalid source '${source_arg:-$KANBAN_SOURCE}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"
    if [ "$source_mode" = issues ]; then
        id=$(_kanban_card_id "$file")
        [ -n "$id" ] || die "stage --source=issues: card has no resolvable id: $file"
        if issues_upsert_card "$file" "$state"; then
            echo "staged ${id} -> issues (state:${state}, ${ISSUES_LAST_ACTION} #${ISSUES_LAST_NUMBER})"
        else
            die "stage --source=issues: gh mutation failed for ${id}: ${ISSUES_LAST_ERROR:-<no detail>}"
        fi
    elif [ "$source_mode" = refs ]; then
        id=$(_kanban_card_id "$file")
        [ -n "$id" ] || die "stage --source=refs: card has no resolvable id: $file"
        if refs_upsert_card "$file" "$state"; then
            echo "staged ${id} -> refs (state:${state}, ${REFS_LAST_ACTION})"
        else
            die "stage --source=refs: card-ref publish failed for ${id}: ${REFS_LAST_ERROR:-<no detail>}"
        fi
    else
        _guard_branch
        base=$(basename "$file")
        dest_rel="kanban/$state/$base"
        dest="$root/$dest_rel"
        [ -e "$dest" ] && die "destination already exists: $dest_rel"
        mkdir -p "$(dirname "$dest")"
        if git -C "$root" ls-files --error-unmatch "$file" >/dev/null 2>&1; then
            # Tracked, in-repo source -- preserve history; commit BOTH
            # halves of the rename.
            git -C "$root" mv "$file" "$dest"
            git -C "$root" commit -q -m "kanban: stage $base into $state" -- "$file" "$dest_rel"
        else
            mv "$file" "$dest"
            git -C "$root" add -- "$dest_rel"
            git -C "$root" commit -q -m "kanban: stage $base into $state" -- "$dest_rel"
        fi
        _dual_write_card "$dest" "$state" "$base"
        echo "staged $base -> kanban/$state/"
    fi
    ;;
stage-batch)
    # For a plan/breakdown flow: land a whole epic at once -- a persisted
    # plan anchor (docs/plans/*) plus N backlog cards -- in one path-scoped
    # commit. Commits ONLY the explicit paths handed to it, never `git add
    # -A`, so it can't sweep a concurrent session's in-flight code.
    args=("${@:2}")
    paths=()
    source_arg=$(_extract_source "${args[@]+"${args[@]}"}")
    for a in "${args[@]+"${args[@]}"}"; do
        case "$a" in
            --source=*) ;;
            *) paths+=("$a") ;;
        esac
    done
    [ "${#paths[@]}" -ge 1 ] || die "stage-batch <path>... [--source=files|issues|refs] (each under kanban/ or docs/plans/)"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "stage-batch: invalid source '${source_arg:-$KANBAN_SOURCE}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"
    if [ "$source_mode" = issues ] || [ "$source_mode" = refs ]; then
        # Remote-plane mutation (Issue upsert, or card-ref publish) for
        # each card path; kanban/ itself is untouched. A non-card path
        # (e.g. a docs/plans/<epic>.md anchor) has no remote mirror -- but
        # docs/plans/ is a normal tracked path, so it is committed via the
        # same path-scoped mechanics the files-mode branch uses, BEFORE
        # any remote mutation is attempted.
        anchor_paths=()
        card_paths=()
        for f in "${paths[@]}"; do
            [ -f "$f" ] || die "no such file: $f"
            case "$f" in
                */kanban/*/*.md | kanban/*/*.md) card_paths+=("$f") ;;
                *) anchor_paths+=("$f") ;;
            esac
        done
        anchor_count=0
        if [ "${#anchor_paths[@]}" -ge 1 ]; then
            _guard_branch
            anchor_rel_paths=()
            for f in "${anchor_paths[@]+"${anchor_paths[@]}"}"; do
                case "$f" in
                    /*)
                        case "$f" in
                            "$root"/*) rel="${f#"$root"/}" ;;
                            *) die "path outside repo: $f" ;;
                        esac
                        ;;
                    *) rel="${f#./}" ;;
                esac
                [ -f "$root/$rel" ] || die "no such file: $rel"
                case "$rel" in
                    kanban/*|docs/plans/*) ;;
                    *) die "refusing to commit path outside kanban/ or docs/plans/: $rel" ;;
                esac
                anchor_rel_paths+=("$rel")
            done
            git -C "$root" add -- "${anchor_rel_paths[@]}"
            git -C "$root" commit -q -m "kanban: stage batch anchor(s) (${#anchor_rel_paths[@]} file(s))" -- "${anchor_rel_paths[@]}"
            anchor_count=${#anchor_rel_paths[@]}
        fi
        count=0
        fail=0
        for f in "${card_paths[@]+"${card_paths[@]}"}"; do
            id=$(_kanban_card_id "$f")
            state_guess=$(printf '%s' "$f" | sed -n 's#.*kanban/\([^/]*\)/[^/]*\.md$#\1#p')
            if ! _valid_state "$state_guess"; then
                echo "kanban-${source_mode}: ERROR -- stage-batch: unrecognized state directory '${state_guess}' for ${f} (want: $VALID_STATES) -- refusing to guess, skipping remote sync" >&2
                fail=1
                continue
            fi
            if [ "$source_mode" = refs ]; then
                if refs_upsert_card "$f" "$state_guess"; then
                    count=$((count + 1))
                else
                    echo "kanban-refs: warning -- stage-batch failed to publish ${id:-$f}: ${REFS_LAST_ERROR:-<no detail>}" >&2
                    fail=1
                fi
            elif issues_upsert_card "$f" "$state_guess"; then
                count=$((count + 1))
            else
                echo "kanban-issues: warning -- stage-batch failed to sync ${id:-$f} to Issues: ${ISSUES_LAST_ERROR:-<no detail>}" >&2
                fail=1
            fi
        done
        [ "$fail" -eq 0 ] || die "stage-batch --source=${source_mode}: one or more remote mutations failed (see warnings above)"
        echo "staged batch: ${count} card(s) to ${source_mode}, ${anchor_count} anchor file(s) committed"
    else
        _guard_branch
        rel_paths=()
        for f in "${paths[@]}"; do
            case "$f" in
                /*)
                    case "$f" in
                        "$root"/*) rel="${f#"$root"/}" ;;
                        *) die "path outside repo: $f" ;;
                    esac
                    ;;
                *) rel="${f#./}" ;;
            esac
            [ -f "$root/$rel" ] || die "no such file: $rel"
            case "$rel" in
                kanban/*|docs/plans/*) ;;
                *) die "refusing to commit path outside kanban/ or docs/plans/: $rel" ;;
            esac
            rel_paths+=("$rel")
        done
        git -C "$root" add -- "${rel_paths[@]}"
        git -C "$root" commit -q -m "kanban: stage batch (${#rel_paths[@]} file(s))" -- "${rel_paths[@]}"
        for rel in "${rel_paths[@]}"; do
            case "$rel" in
                kanban/*/*.md)
                    batch_state="${rel#kanban/}"
                    batch_state="${batch_state%%/*}"
                    if ! _valid_state "$batch_state"; then
                        echo "kanban-issues: warning -- stage-batch: unrecognized state directory '${batch_state}' for ${rel} (want: $VALID_STATES) -- skipping dual-write label sync (file commit already landed)" >&2
                        continue
                    fi
                    _dual_write_card "$root/$rel" "$batch_state" "$rel"
                    ;;
            esac
        done
        echo "staged batch: ${#rel_paths[@]} file(s)"
    fi
    ;;
move)
    id="${2:-}"
    state=""; adopt=""
    source_arg=$(_extract_source "${@:3}")
    for a in "${@:3}"; do
        case "$a" in
            --source=*) ;;
            --adopt) adopt="$a" ;;
            *) state="$a" ;;
        esac
    done
    [ -n "$id" ] && [ -n "$state" ] || die "move <id> <state> (states: $VALID_STATES) [--source=files|issues|refs] [--adopt]"
    _valid_state "$state" || die "invalid state '$state' (want: $VALID_STATES)"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "move: invalid source '${source_arg:-$KANBAN_SOURCE}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"
    if [ "$state" = in-progress ]; then
        # work starts here, so never on a card another session holds; the exit is guard's (19 another session's, 14 cannot tell)
        (cd "$root" && "$_kanban_sh_dir/claim-card.sh" guard "$id" ${adopt:+"$adopt"}) \
            || { rc=$?; echo "kanban: $id was not moved" >&2; exit "$rc"; }
    fi
    if [ "$source_mode" = issues ]; then
        # gh mutation ONLY -- state:* label + open/closed, no body rewrite.
        # Deliberately does NOT require a local kanban/ file to exist.
        if issues_set_state "$id" "$state"; then
            vsm_phase "$id" "$(_vsm_phase_for_state "$state")" "via=kanban.sh" || true
            echo "moved ${id} -> issues:${state}"
        else
            die "move --source=issues: gh mutation failed for ${id}: ${ISSUES_LAST_ERROR:-<no detail>}"
        fi
    elif [ "$source_mode" = refs ]; then
        # Card-ref re-publish ONLY -- new metadata line, payload untouched.
        # Like issues mode, needs no local kanban/ file.
        if refs_set_state "$id" "$state"; then
            vsm_phase "$id" "$(_vsm_phase_for_state "$state")" "via=kanban.sh" || true
            echo "moved ${id} -> refs:${state}"
        else
            die "move --source=refs: card-ref publish failed for ${id}: ${REFS_LAST_ERROR:-<no detail>}"
        fi
    else
        src=$(card_file "$id") || die "no card found with id '$id'"
        [ -n "$src" ] || die "no card found with id '$id'"
        dest="$root/kanban/$state/$(basename "$src")"
        if [ "$src" = "$dest" ]; then
            echo "$id already in $state"
            exit 0
        fi
        _guard_branch
        mkdir -p "$(dirname "$dest")"
        git -C "$root" mv "$src" "$dest"
        git -C "$root" commit -q -m "kanban: move $id -> $state" -- "$src" "$dest"
        _dual_write_card "$dest" "$state" "$id"
        vsm_phase "$id" "$(_vsm_phase_for_state "$state")" "via=kanban.sh" || true
        echo "moved $id -> kanban/$state/"
    fi
    ;;
    # gate-clear's gate-open signal (the gate-clear/<id> git ref) is SHARED and pushed in EITHER mode: both backends'
    # readiness evaluators read that ref. issues mode additionally strips a stale gate:* label off the mirrored Issue (best-effort).
gate-clear)
    # Clear a manual: gate by creating the atomic gate-clear/<id> ref (same
    # trick as a claim). The ref push is the SHARED, actual gate-open
    # signal -- it happens in EITHER source mode. issues mode additionally
    # does a best-effort label sync (never changes this command's exit
    # status; the ref push above already succeeded).
    id="${2:-}"
    source_arg=$(_extract_source "${@:3}")
    [ -n "$id" ] || die "gate-clear <id> [--source=files|issues|refs]"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "gate-clear: invalid source '${source_arg:-$KANBAN_SOURCE}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"
    _kanban_default_branch >/dev/null
    git -C "$root" fetch --quiet -- origin "$_KANBAN_DEFAULT_BRANCH" 2>/dev/null || true
    mtok=$(devloop_machine_token) || die "gate-clear: refusing -- no machine token (see above); nothing was published"
    tip=$(git -C "$root" commit-tree "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH^{tree}" \
        -p "$(git -C "$root" rev-parse "refs/remotes/origin/$_KANBAN_DEFAULT_BRANCH")" \
        -m "gate-clear ${id} by ${mtok}/agent at $(date -u +%FT%TZ)")
    if ! git -C "$root" push origin "${tip}:refs/maxine-agents/gate-clear/${id}" 2>/dev/null; then
        echo "kanban: gate-clear/${id} already exists (or push failed)" >&2
        exit 1
    fi
    if [ "$source_mode" = issues ]; then
        issues_clear_gate_label "$id" \
            || echo "kanban-issues: warning -- gate-clear label sync failed for ${id}: ${ISSUES_LAST_ERROR:-<no detail>}" >&2
    fi
    echo "gate cleared: ${id}"
    ;;
gate-status)
    # Read-only gate DECLARATION lookup, dispatched by source like `show`.
    # The gate-open SIGNAL (refs/maxine-agents/gate-clear/<id>) is already
    # backend-shared -- only the declaration read (where does "gate:
    # manual:owner" itself come from) is backend-bound, so it is resolved
    # per source below; evaluation is gate_ok_value in every arm, never
    # reimplemented.
    id="${2:-}"
    source_arg="${3:-}"
    [ -n "$id" ] || die "gate-status <id> [--source=files|issues|refs]"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "gate-status: unknown argument '$source_arg' (usage: gate-status <id> [--source=files|issues|refs])"
    case "$source_mode" in
        files)
            src=$(card_file "$id") || die "no card found with id '$id'"
            gate=$(card_field "$src" gate)
            ;;
        issues)
            labels=$(_issues_labels_csv_for_id "$id") \
                || die "gate-status: could not read $id's Issues metadata: ${ISSUES_LAST_ERROR:-<no detail>}"
            gate=$(_issues_label_value "$labels" gate | head -1)
            ;;
        refs)
            tmp=$(mktemp "${TMPDIR:-/tmp}/kanban-gate-status.XXXXXX") || die "gate-status: mktemp failed"
            if refs_body_only "$id" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
                gate=$(card_field "$tmp" gate)
                rm -f "$tmp"
            else
                rm -f "$tmp"
                die "no card ref found for '$id' on the tracker remote"
            fi
            ;;
    esac
    if [ -z "$gate" ]; then
        echo "$id: no gate (open)"
    elif gate_ok_value "$id" "$gate"; then
        echo "$id: gate '$gate' is CLEAR (open)"
    else
        echo "$id: gate '$gate' is BLOCKING"
    fi
    ;;
show)
    # Body-only read wrapper. files mode: the card file's content
    # (front-matter + body, verbatim). issues mode: `gh issue view --json
    # body --jq .body` ONLY -- never raw metadata/labels/comments.
    id="${2:-}"
    source_arg="${3:-}"
    [ -n "$id" ] || die "show <id> [--source=files|issues|refs]"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "show: unknown argument '$source_arg' (usage: show <id> [--source=files|issues|refs])"
    case "$source_mode" in
        files)
            f=$(card_file "$id") || die "no card found with id '$id'"
            cat "$f"
            ;;
        issues)
            issues_body_only "$id" || die "could not read Issue body for $id"
            ;;
        refs)
            refs_body_only "$id" || die "no card ref found for '$id' on the tracker remote"
            ;;
    esac
    ;;
init)
    # Bootstrap the kanban PLANE (not a card). Idempotent either
    # way; never fails the caller (a repo can always fall back to lazy
    # per-card label/dir creation), so failures are notices, not `die`.
    source_arg="${2:-}"
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "init: unknown argument '$source_arg' (usage: init [--source=files|issues|refs])"
    case "$source_mode" in
        files)
            root=$(_kanban_repo_root)
            for st in backlog staged in-progress review "done"; do
                mkdir -p "$root/kanban/$st"
                [ -e "$root/kanban/$st/.gitkeep" ] || : > "$root/kanban/$st/.gitkeep"
            done
            echo "kanban-init: files mode -- kanban/{backlog,staged,in-progress,review,done}/ ensured under $root"
            ;;
        issues)
            issues_kanban_init || echo "kanban-init: issues mode did not complete (see notice above) -- labels will still be created lazily per-card" >&2
            ;;
        refs)
            refs_kanban_init || echo "kanban-init: refs mode did not complete (see notice above) -- card refs still publish lazily once the tracker remote is reachable" >&2
            ;;
    esac
    ;;
audit)
    # Read-only parity guard -- no <id> argument, no
    # mutation, no `die`-on-drift: drift found is a REPORTED outcome (each
    # line already named above by issues_audit_dependency_labels), not a
    # crash, so it is let through as this command's own exit status instead
    # of being wrapped in a generic "gh mutation failed" message that would
    # just repeat what was already printed.
    source_arg=$(_extract_source "${@:2}")
    source_mode=$(_kanban_effective_source "$source_arg") \
        || die "audit: invalid source '${source_arg:-$KANBAN_SOURCE}' (want --source=files|issues|refs, or set KANBAN_SOURCE)"
    case "$source_mode" in
        files)
            echo "kanban-audit: files mode is a no-op -- front-matter IS the source of truth there (no body/label split to drift)"
            ;;
        issues)
            issues_audit_dependency_labels || exit $?
            ;;
        refs)
            refs_audit
            ;;
    esac
    ;;
*)
    die "usage: kanban.sh {stage <card-file> [backlog|staged] | stage-batch <path>... | move <id> <state> [--adopt] | gate-clear <id> | gate-status <id> | show <id> | init | audit} [--source=files|issues|refs]; exit 3 = this repo has not opted in (a write verb without .claude/maxine-agents.json)"
    ;;
esac
