#!/bin/bash
# PreToolUse (Bash) guard: no force-push, no deletion, no mirror of a protected branch from an agent
# session. Why: the server-side ruleset that would refuse these (.github/rulesets/main-protect.json: no
# non-fast-forward, no deletion of `main`) is a paid GitHub feature on a private repository under a
# personal Free plan, so this hook is the client-side stand-in for the agent's side of that rule. It
# binds every Bash call an agent makes through Claude Code in this repo; it does not bind a human's
# terminal (scripts/pre-push-guard.sh, wired as a git pre-push hook, does) and is not server protection
# (the readiness scanner does not credit it as such).
# On-switch: devloop_enabled. Knob: guards.protectedBranches (default ["main"], the list
# guard-commit-branch.sh reads); an empty or unresolved list means nothing is protected (safe no-op).
# Blocks with exit 2 and the reason on stderr; emits one loop-telemetry `push_guard` event per block
# (best-effort). bash-3.2-safe; no process substitution. What it blocks and leaves alone: see below.
set -uo pipefail

# What it BLOCKS (exit 2, reason on stderr), for a protected branch P:
#   - `git push` with -f / --force / --force-with-lease[=..] / --force-if-includes and a refspec whose
#     destination is P (`main`, `HEAD:main`, `x:refs/heads/main`), or a `+<refspec>` to P;
#   - the same force flags with NO refspec while the effective cwd's current branch is P (push.default
#     would push P);
#   - `git push --delete P` / `-d P` / `:P` / `:refs/heads/P`;
#   - `git push --mirror` (force-updates and prunes EVERY remote ref);
#   - `git push --all` together with a force flag (P is among "all");
#   - `gh api` DELETE on `.../git/refs/heads/P`, or PATCH/POST/PUT on it carrying `force=true` (the REST
#     spelling of a force-update).
# What it never touches: a plain fast-forward push to P (the require-PR rule is a separate, deferred
# decision; see .github/rulesets/README.md), pushes to any other ref (lane branches,
# `refs/maxine-agents/*`, tags), and `--force-with-lease` to a lane branch (merge-queue.sh's own idiom).
# Refspecs carrying an unexpanded variable (`HEAD:refs/heads/$branch`) name no literal branch, so they
# are not matched: this guard proves the literal case; the pre-push hook is the backstop for the
# expanded one.

_gpp_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_gpp_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_gpp_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_gpp_dir/../lib/jurisdiction.sh"

devloop_enabled || exit 0
devloop_heartbeat "guard-push-protected.sh"

payload=$(cat)
cmd=$(_devloop_getpath "$payload" tool_input.command)
[ -n "$cmd" ] || exit 0
case "$cmd" in
    *push*|*"gh api"*|*"gh  api"*) ;;
    *) exit 0 ;;
esac

payload_cwd=$(_devloop_getpath "$payload" cwd)
hook_in_jurisdiction "$(hook_effective_target "$cmd" "$payload_cwd")" || exit 0

# --- the protected list -----------------------------------------------------
protected_raw=$(devloop_config guards.protectedBranches '["main"]')
protected=$(printf '%s' "$protected_raw" | tr -d '[]"' | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$' || true)
[ -n "$protected" ] || exit 0

_gpp_is_protected() { # _gpp_is_protected <ref-or-name> -> rc 0 when it names a protected branch
    local n="$1"
    n="${n#\"}"; n="${n%\"}"; n="${n#\'}"; n="${n%\'}"
    n="${n#+}"
    n="${n#refs/heads/}"
    [ -n "$n" ] || return 1
    printf '%s\n' "$protected" | grep -qxF -- "$n"
}

lt_helper="$_gpp_dir/../scripts/loop-telemetry.sh"
_gpp_emit() {
    [ -f "$lt_helper" ] || return 0
    # shellcheck source=/dev/null
    . "$lt_helper" 2>/dev/null || return 0
    command -v emit >/dev/null 2>&1 && emit push_guard "$@" 2>/dev/null
    return 0
}

_gpp_block() { # _gpp_block <what> <segment>
    {
        echo "[guard-push-protected] BLOCKED: $1"
        echo "  in: $2"
        echo "This repo's protected branches ($(printf '%s' "$protected" | tr '\n' ' ')) accept fast-forward pushes only:"
        echo "no force, no delete, no mirror -- the client-side stand-in for a branch ruleset"
        echo "(guards.protectedBranches; .github/rulesets/README.md). Push a branch and open a PR"
        echo "instead; if history on a protected branch truly must change, a human does it"
        echo "outside the agent session."
    } >&2
    _gpp_emit "decision=block" "reason=$3" || true
    exit 2
}

# --- walk the command one simple-command segment at a time ------------------
# Split on the shell's list/pipe operators and subshell parens so a
# `cd x && git push ...` or `$(git push ...)` is seen as its own segment.
segments=$(printf '%s' "$cmd" | tr '\n' ';' | sed -E 's/(&&|\|\||;|\||\$\(|\(|\))/\n/g')

while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    case "$seg" in
        *git*push*|*gh*api*) ;;
        *) continue ;;
    esac

    # ---- gh api on a protected ref --------------------------------------
    if [[ "$seg" =~ (^|[[:space:]])gh[[:space:]]+api([[:space:]]|$) ]]; then
        method="GET"
        if [[ "$seg" =~ (-X|--method)[=[:space:]]+\"?([A-Za-z]+) ]]; then
            method=$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:lower:]' '[:upper:]')
        fi
        if [[ "$seg" =~ git/refs/heads/([^[:space:]\"\'\)]+) ]]; then
            api_ref="${BASH_REMATCH[1]}"
            if _gpp_is_protected "$api_ref"; then
                case "$method" in
                    DELETE) _gpp_block "REST delete of refs/heads/$api_ref" "$seg" "api-delete" ;;
                    PATCH|POST|PUT)
                        if [[ "$seg" =~ (-f|-F|--field|--raw-field)[=[:space:]]+\"?force=true ]]; then
                            _gpp_block "REST force-update of refs/heads/$api_ref" "$seg" "api-force"
                        fi
                        ;;
                esac
            fi
        fi
        continue
    fi

    # ---- git push --------------------------------------------------------
    [[ "$seg" =~ (^|[[:space:]])git([[:space:]]+(-C[[:space:]]+[^[:space:]]+|-c[[:space:]]+[^[:space:]]+|--git-dir=[^[:space:]]+|--work-tree=[^[:space:]]+|--no-pager))*[[:space:]]+push([[:space:]]|$) ]] || continue
    rest="${seg#*push}"
    # Everything after the first `push` token is the argument list.
    force=0; delete=0; mirror=0; all=0; skip_next=0
    remote=""; refspecs=""
    # shellcheck disable=SC2086 # word-split on purpose: the tokens are the point
    set -- $rest
    for tok in "$@"; do
        if [ "$skip_next" -eq 1 ]; then skip_next=0; continue; fi
        case "$tok" in
            -o|--push-option|--receive-pack|--exec|--repo) skip_next=1 ;;
            --push-option=*|--receive-pack=*|--exec=*|--repo=*|--recurse-submodules=*|--signed=*) ;;
            --force|--force-with-lease|--force-with-lease=*|--force-if-includes) force=1 ;;
            --delete) delete=1 ;;
            --mirror) mirror=1 ;;
            --all|--branches) all=1 ;;
            --*) ;;
            -[A-Za-z]*)
                # a short-flag cluster: -f, -fu, -nf, -d ...
                case "$tok" in *f*) force=1 ;; esac
                case "$tok" in *d*) delete=1 ;; esac
                ;;
            *)
                if [ -z "$remote" ]; then remote="$tok"; else refspecs="$refspecs $tok"; fi
                ;;
        esac
    done

    [ "$mirror" -eq 1 ] && _gpp_block "'git push --mirror' force-updates and prunes every remote ref, protected branches included" "$seg" "mirror"

    if [ "$all" -eq 1 ] && [ "$force" -eq 1 ]; then
        _gpp_block "'git push --all' with a force flag rewrites every branch, protected ones included" "$seg" "all-force"
    fi

    matched_ref=0
    for rs in $refspecs; do
        rs_force=0
        case "$rs" in +*) rs_force=1; rs="${rs#+}" ;; esac
        case "$rs" in
            *:*) dst="${rs#*:}"; src="${rs%%:*}" ;;
            *)   dst="$rs"; src="$rs" ;;
        esac
        _gpp_is_protected "$dst" || continue
        matched_ref=1
        if [ "$delete" -eq 1 ] || [ -z "$src" ]; then
            _gpp_block "deleting protected branch '${dst#refs/heads/}' on '$remote'" "$seg" "delete"
        fi
        if [ "$force" -eq 1 ] || [ "$rs_force" -eq 1 ]; then
            _gpp_block "force-pushing protected branch '${dst#refs/heads/}' on '$remote'" "$seg" "force"
        fi
    done

    # No refspec at all: git pushes the current branch (push.default).
    if [ -z "$refspecs" ] && [ "$force" -eq 1 ] && [ "$matched_ref" -eq 0 ]; then
        target=$(hook_effective_target "$seg" "$payload_cwd")
        cur=""
        if [ -n "$target" ] && [ -d "$target" ]; then
            cur=$(git -C "$target" symbolic-ref --short -q HEAD 2>/dev/null || echo "")
        elif [ -n "$payload_cwd" ] && [ -d "$payload_cwd" ]; then
            cur=$(git -C "$payload_cwd" symbolic-ref --short -q HEAD 2>/dev/null || echo "")
        fi
        if [ -n "$cur" ] && _gpp_is_protected "$cur"; then
            _gpp_block "force-pushing the current branch '$cur', which is protected" "$seg" "force-current"
        fi
    fi
done <<EOF
$segments
EOF

exit 0
