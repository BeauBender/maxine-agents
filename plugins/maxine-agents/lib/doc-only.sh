# shellcheck shell=bash
# lib/doc-only.sh -- devloop_is_doc_only_diff and the default-branch resolver, shared by
# hooks/check-pre-pr.sh and scripts/review-stamp.sh (the same doc-only grace), and
# devloop_contained_head, the one "merging the default branch changes nothing" test.
# SOURCED, not executed: no `set -e`/`set -u`. bash-3.2 safe. Requires
# lib/config.sh to have been sourced (devloop_config).
_dod_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# shellcheck source=/dev/null
[ -f "$_dod_dir/committed-config.sh" ] && . "$_dod_dir/committed-config.sh"

# devloop_doc_only_exclude_default -- the built-in gate.docOnlyExclude list, as JSON.
#   Executable prompts: agent/command/skill markdown (plugin
#   and consumer layouts) and the CLAUDE.md / AGENTS.md instruction files. Kept
#   in sync with plugins/maxine-agents/defaults.json by tests/check-defaults-complete.sh.
devloop_doc_only_exclude_default() {
    printf '%s' '["plugins/*/agents/*", "plugins/*/commands/*", "plugins/*/skills/*", ".claude/agents/*", ".claude/commands/*", ".claude/skills/*", "CLAUDE.md", "*/CLAUDE.md", "AGENTS.md", "*/AGENTS.md"]'
}

# devloop_first_non_doc_path <base> <tip>
#   THE doc-only classifier: print the first file changed between <base> and
#   <tip> that is not doc-only -- it matches no gate.docOnlyGlobs entry, OR it
#   matches a gate.docOnlyExclude entry (applied after docOnlyGlobs: an excluded
#   path is never doc-only, whatever docOnlyGlobs says). Nothing when every
#   changed path is doc-only; "(diff unreadable)" fails closed. Every doc-only
#   grace (review-stamp check, check-pre-pr tests-green grace paths 1 and 2)
#   goes through this, via devloop_is_doc_only_diff.
# _dl_doc_only_cfg <key> [default] -- the doc-only knobs. At merge time (DL_RISK_FROM_COMMITTED=1,
# exported by guard-risk-tier and merge-queue) they decide the review-stamp grace, so they come from
# the default branch's committed config, never the checkout: a PR must not widen gate.docOnlyGlobs to
# make its own later commits count as doc-only. Otherwise the working tree.
# The merge-time read is STRICT -- a git that cannot answer for the committed defaults.json returns 2 with no
# output, never the on-disk copy (the PR branch's own when the plugin root is the checkout); the caller then refuses
# the grace.
_dl_doc_only_cfg() {
    if [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ]; then
        if ! command -v devloop_committed_config_strict >/dev/null 2>&1; then
            # shellcheck source=/dev/null
            . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/committed-config.sh"
        fi
        devloop_committed_config_strict "$@"
    else
        devloop_config "$@"
        return 0   # the working-tree read never refuses: its rc is never consulted
    fi
}
# devloop-config-key: gate.docOnlyGlobs gate.docOnlyExclude

devloop_first_non_doc_path() {
    local globs excl
    # a knob that cannot be read (the strict merge-time read, rc 2) fails closed like an unreadable diff
    globs=$(_dl_doc_only_cfg gate.docOnlyGlobs '["docs/*", "*.md", ".gitignore", ".gitattributes"]') \
        || { printf '%s\n' "(doc-only config unreadable)"; return 0; }
    excl=$(_dl_doc_only_cfg gate.docOnlyExclude "$(devloop_doc_only_exclude_default)") \
        || { printf '%s\n' "(doc-only config unreadable)"; return 0; }
    _devloop_first_non_doc_with "$1" "$2" "$globs" "$excl"
}

# devloop_is_doc_only_diff <base> <tip>
#   Echo 1 when every file changed between <base> and <tip> is doc-only
#   (devloop_first_non_doc_path prints nothing), else 0 (also 0 when the diff
#   cannot be read).
devloop_is_doc_only_diff() {
    local miss
    miss=$(devloop_first_non_doc_path "$1" "$2")
    if [[ -z "$miss" ]]; then echo 1; else echo 0; fi
}

# _devloop_remotes_for_msg <git remote output> -- the remote names for an error message, control characters as spaces
_devloop_remotes_for_msg() {
    printf '%s' "$1" | LC_ALL=C tr '\000-\037\177' '?' | tr '?' ' ' | sed 's/ *$//'
}

# _devloop_pick_remote <git remote output> -- the remote that names the default branch, into $DL_DEFAULT_REMOTE:
# origin when it is one of them; else the only remote (git clone -o upstream); else the one
# checkout.defaultRemote names; else the one remote R whose default branch (refs/remotes/R/HEAD's target, else main)
# has branch.<that>.remote = R. rc 0 chosen; rc 2 none is -- several remotes and none chosen, a checkout.defaultRemote
# naming no remote, a name no remote-tracking ref can carry, or a git that failed -- with DL_DEFAULT_BASE_ERR. Never a
# local branch: with any remote a local main may be the PR head itself.
_devloop_pick_remote() {
    local rem="$1" line n=0 cand="" cfg rc sym b found nhit=0 hit=""
    DL_DEFAULT_REMOTE=""
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        if [ "$line" = "origin" ]; then DL_DEFAULT_REMOTE=origin; return 0; fi
        n=$((n + 1)); cand="$line"
    done <<PREOF
$rem
PREOF
    if [ "$n" -ne 1 ]; then
        cand=""
        cfg=$(LC_ALL=C git config --get checkout.defaultRemote 2>&1); rc=$?
        if [ "$rc" -eq 0 ]; then
            found=0
            while IFS= read -r line; do [ "$line" = "$cfg" ] && found=1; done <<PCEOF
$rem
PCEOF
            if [ "$found" -ne 1 ]; then
                DL_DEFAULT_BASE_ERR="checkout.defaultRemote names $(_devloop_remotes_for_msg "$cfg"), which is not a remote (remotes: $(_devloop_remotes_for_msg "$rem")): the default branch cannot be resolved"
                return 2
            fi
            cand="$cfg"
        elif [ "$rc" -ne 1 ] || [ -n "$cfg" ]; then
            line=$(_devloop_git_errline "$cfg")
            DL_DEFAULT_BASE_ERR="${line:-git config checkout.defaultRemote exited $rc}"
            return 2
        else
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                git check-ref-format "refs/remotes/$line/HEAD" >/dev/null 2>&1 || continue
                sym=$(LC_ALL=C git symbolic-ref -q "refs/remotes/$line/HEAD" 2>&1); rc=$?
                b=main
                if [ "$rc" -eq 0 ]; then
                    sym=${sym##*$'\n'}
                    case "$sym" in "refs/remotes/$line/"?*) b=${sym#"refs/remotes/$line/"} ;; esac
                elif ! { [ "$rc" -eq 1 ] && [ -z "$sym" ]; }; then
                    sym=$(_devloop_git_errline "$sym")
                    DL_DEFAULT_BASE_ERR="${sym:-git symbolic-ref refs/remotes/$line/HEAD exited $rc}"
                    return 2
                fi
                git check-ref-format "refs/heads/$b" >/dev/null 2>&1 || continue
                cfg=$(LC_ALL=C git config --get "branch.$b.remote" 2>&1); rc=$?
                if [ "$rc" -eq 0 ]; then
                    if [ "$cfg" = "$line" ]; then nhit=$((nhit + 1)); hit="$line"; fi
                elif [ "$rc" -ne 1 ] || [ -n "$cfg" ]; then
                    cfg=$(_devloop_git_errline "$cfg")
                    DL_DEFAULT_BASE_ERR="${cfg:-git config branch.$b.remote exited $rc}"
                    return 2
                fi
            done <<PBEOF
$rem
PBEOF
            [ "$nhit" -ne 1 ] || cand="$hit"
        fi
        if [ -z "$cand" ]; then
            DL_DEFAULT_BASE_ERR="no remote named origin (remotes: $(_devloop_remotes_for_msg "$rem")) and none is chosen (checkout.defaultRemote, or branch.<default>.remote naming one): the default branch cannot be resolved"
            return 2
        fi
    fi
    # a name that starts with "-" would read as an option to git fetch / ls-remote / push: never chosen
    case "$cand" in
        -*) DL_DEFAULT_BASE_ERR="the remote $(_devloop_remotes_for_msg "$cand") starts with '-': the default branch cannot be resolved"
            return 2 ;;
    esac
    if ! git check-ref-format "refs/remotes/$cand/HEAD" >/dev/null 2>&1; then
        DL_DEFAULT_BASE_ERR="the remote $(_devloop_remotes_for_msg "$cand") has a name no remote-tracking ref can carry: the default branch cannot be resolved"
        return 2
    fi
    DL_DEFAULT_REMOTE="$cand"
    return 0
}

# devloop_default_remote -- the remote the default branch is read from, for a message or a hint: the one
# _devloop_pick_remote chooses, else origin (no remote, or several with none chosen). Never a trust decision.
devloop_default_remote() {
    local rem
    rem=$(git remote 2>/dev/null) || rem=""
    if [ -n "$rem" ] && _devloop_pick_remote "$rem" >/dev/null 2>&1; then printf '%s\n' "$DL_DEFAULT_REMOTE"; else printf 'origin\n'; fi
}

# _devloop_remote_base <remote> -- the default branch from that remote's tracking refs alone: refs/remotes/<remote>/HEAD's
# target (only under refs/remotes/<remote>/, and that exact ref must exist), else refs/remotes/<remote>/main. rc 0
# DL_DEFAULT_BASE set ("<remote>/<branch>"); rc 1 neither ref; rc 2 git failed (DL_DEFAULT_BASE_ERR); rc 3 git refuses
# the repository for ownership or finds none (positively no default branch, the caller stops).
_devloop_remote_base() {
    local rmt="$1" out sym rc line r
    out=$(LC_ALL=C git symbolic-ref -q "refs/remotes/$rmt/HEAD" 2>&1); rc=$?
    if [ "$rc" -eq 0 ]; then
        sym=${out##*$'\n'}
        case "$sym" in
            "refs/remotes/$rmt/"?*)
                _devloop_ref_state "$sym"; r=$?
                if [ "$r" -eq 0 ]; then DL_DEFAULT_BASE="${sym#refs/remotes/}"; return 0; fi
                if [ "$r" -eq 2 ]; then DL_DEFAULT_BASE_ERR="$DL_COMMITTED_ERR"; return 2; fi ;;
        esac
    elif ! { [ "$rc" -eq 1 ] && [ -z "$out" ]; }; then
        line=$(_devloop_git_errline "$out")
        case "$line" in
            "fatal: detected dubious ownership"*|"fatal: not a git repository (or any "*) return 3 ;;
        esac
        DL_DEFAULT_BASE_ERR="${line:-git symbolic-ref refs/remotes/$rmt/HEAD exited $rc}"
        return 2
    fi
    _devloop_ref_state "refs/remotes/$rmt/main"; r=$?
    if [ "$r" -eq 0 ]; then DL_DEFAULT_BASE="$rmt/main"; return 0; fi
    if [ "$r" -eq 2 ]; then DL_DEFAULT_BASE_ERR="$DL_COMMITTED_ERR"; return 2; fi
    return 1
}

# _devloop_default_base_resolve -- the default branch's SHORT name into $DL_DEFAULT_BASE ("<remote>/<default>", or
# "main" in a repo with no remote at all) and the remote into $DL_DEFAULT_REMOTE (origin, or the one remote
# _devloop_pick_remote chooses; empty with no remote), in the CURRENT shell (a $( ) would lose DL_DEFAULT_BASE_ERR).
# rc 0 resolved; rc 1 POSITIVELY absent (every probe answered "no such ref", git said so for each; DL_DEFAULT_REMOTE
# still names the remote a caller defaults main on); rc 2 git failed to answer, the remote could not be asked, or
# no remote can be chosen -- DL_DEFAULT_BASE_ERR holds the first fatal:/error: line and DL_DEFAULT_BASE is empty.
# The chain advances only on a positive "no": a refused `symbolic-ref` would read as "no origin/HEAD",
# the name fell back to "main", and on a repository whose default is trunk/master the committed read then asked a
# nonexistent main and found it positively absent (a merge exiting 0 ungated). Order: origin/HEAD's target under
# refs/remotes/origin/ (that exact ref must exist), else refs/remotes/origin/main, else -- with no remote at all --
# refs/heads/main, else the remote _devloop_pick_remote chooses (origin when it is one; else the only
# remote, checkout.defaultRemote, or branch.<default>.remote) -- its <remote>/HEAD target, its <remote>/main, then,
# when that remote has been fetched but its HEAD is unset here, the branch `git ls-remote --symref <remote> HEAD`
# names (bounded, GIT_TERMINAL_PROMPT=0), a remote that cannot answer being rc 2. Several remotes, none origin and
# none chosen, stay rc 2 whether or not a local main exists: a local main is never a fallback with a
# remote. Every ref probe goes through _devloop_ref_state (lib/committed-config.sh): rc 1 no such ref, rc 2 a
# failing git.
_devloop_default_base_resolve() {
    local rem rc line r rmt rh rb sshcmd
    DL_DEFAULT_BASE=""; DL_DEFAULT_BASE_ERR=""; DL_DEFAULT_REMOTE=""
    _devloop_remote_base origin; r=$?
    case "$r" in
        0) DL_DEFAULT_REMOTE=origin; return 0 ;;
        2) return 2 ;;
        3) return 1 ;;
    esac
    rem=$(LC_ALL=C git remote 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        DL_DEFAULT_BASE_ERR=$(_devloop_git_errline "$rem"); [ -n "$DL_DEFAULT_BASE_ERR" ] || DL_DEFAULT_BASE_ERR="git remote exited $rc"
        return 2
    fi
    if [ -z "$rem" ]; then
        # a local main is the default branch only in a repo with no remote at all
        _devloop_ref_state refs/heads/main; r=$?
        if [ "$r" -eq 0 ]; then DL_DEFAULT_BASE="main"; return 0; fi
        if [ "$r" -eq 2 ]; then DL_DEFAULT_BASE_ERR="$DL_COMMITTED_ERR"; return 2; fi
        return 1
    fi
    # With remotes, only a remote names the default branch. A local main is NOT a fallback: it may be
    # the PR head itself (git branch -f main <head>), which would make the lane choose its own config.
    _devloop_pick_remote "$rem" || return 2
    rmt="$DL_DEFAULT_REMOTE"
    if [ "$rmt" != "origin" ]; then
        _devloop_remote_base "$rmt"; r=$?
        case "$r" in
            0) return 0 ;;
            2) DL_DEFAULT_REMOTE=""; return 2 ;;
            3) DL_DEFAULT_REMOTE=""; return 1 ;;
        esac
    fi
    # <remote>/HEAD is unset (or dangling) and <remote>/main is not a ref here. When the remote has been FETCHED (some
    # refs/remotes/<remote>/* exists) its default branch may be any of them -- the remote knows which. A remote never
    # fetched (git init + remote add) holds no remote-tracking state to misjudge, so it is asked nothing (no network
    # for an unadopted checkout), like a repo with no remote.
    rh=$(LC_ALL=C git for-each-ref --count=1 --format='%(refname)' "refs/remotes/$rmt/" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        line=$(_devloop_git_errline "$rh")
        DL_DEFAULT_BASE_ERR="${line:-git for-each-ref refs/remotes/$rmt/ exited $rc}"
        DL_DEFAULT_REMOTE=""
        return 2
    fi
    [ -n "$rh" ] || return 1
    # Run ssh in batch mode, so a passphrase or host-key prompt fails at once instead of waiting out the 20 s box.
    # GIT_SSH with neither GIT_SSH_COMMAND nor core.sshCommand names a program git runs as-is: leave ssh alone. Otherwise keep the operator's
    # command (GIT_SSH_COMMAND, else core.sshCommand, else ssh) and append the option.
    sshcmd="${GIT_SSH_COMMAND:-}"
    [ -n "$sshcmd" ] || sshcmd=$(git config --get core.sshCommand 2>/dev/null) || sshcmd=""
    if [ -z "$sshcmd" ] && [ -n "${GIT_SSH:-}" ]; then
        rh=$(LC_ALL=C devloop_bounded 20 env GIT_TERMINAL_PROMPT=0 git ls-remote --symref -- "$rmt" HEAD 2>&1 </dev/null); rc=$?
    else
        [ -n "$sshcmd" ] || sshcmd=ssh
        rh=$(LC_ALL=C devloop_bounded 20 env GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$sshcmd -o BatchMode=yes" git ls-remote --symref -- "$rmt" HEAD 2>&1 </dev/null); rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        line=$(_devloop_git_errline "$rh")
        DL_DEFAULT_BASE_ERR="${line:-git ls-remote --symref $rmt HEAD exited $rc}"
        DL_DEFAULT_REMOTE=""
        return 2
    fi
    rb=$(printf '%s\n' "$rh" | sed -n 's#^ref: refs/heads/\([^[:space:]]*\)[[:space:]]*HEAD$#\1#p' | head -1)
    # an answer naming no branch (an empty remote, a detached HEAD) is a positive "none"
    [ -n "$rb" ] || return 1
    if ! git check-ref-format "refs/heads/$rb" >/dev/null 2>&1; then
        DL_DEFAULT_BASE_ERR="the remote's HEAD names an invalid branch: $rb"
        DL_DEFAULT_REMOTE=""
        return 2
    fi
    DL_DEFAULT_BASE="$rmt/$rb"
    return 0
}

# devloop_default_base -- the default branch's SHORT name ("<remote>/<default>", or "main" in a repo with no remote),
# for callers that only strip "<remote>/" to get the branch name (the remote is DL_DEFAULT_REMOTE; a caller
# that needs it calls _devloop_default_base_resolve in its own shell). rc 0 and the name on stdout; rc 1 and nothing
# when none positively resolves; rc 2 and nothing when git (or the remote) failed to answer -- DL_DEFAULT_BASE_ERR is
# set only when this runs in the caller's shell (not inside $( )), so a caller that must report why calls
# _devloop_default_base_resolve itself. Candidates count only when that exact ref exists (a local
# branch or tag literally named "origin/main" would satisfy a short-name probe). Never hand the short name to git: it
# resolves "origin/main" to refs/heads/origin/main first -- diff against devloop_default_base_ref.
devloop_default_base() {
    local rc
    _devloop_default_base_resolve; rc=$?
    [ "$rc" -eq 0 ] && printf '%s\n' "$DL_DEFAULT_BASE"
    return "$rc"
}

# devloop_default_branch_local [<repo>] -- the default branch's short name from origin's LOCAL refs only (never a
# network call, so a Stop hook cannot wait on one): origin/HEAD's target when that ref exists, else origin/main,
# else origin/master, else main. A name led by a dash or "@", holding a character outside [A-Za-z0-9._/-], or one
# git rejects as a branch would reach git as an option or be unsafe to print: it falls back to main.
devloop_default_branch_local() {
    local repo="${1:-.}" b
    b=$(git -C "$repo" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) || b=""
    case "$b" in (refs/remotes/origin/?*) b=${b#refs/remotes/origin/} ;; (*) b="" ;; esac
    [ -z "$b" ] || git -C "$repo" show-ref -q --verify "refs/remotes/origin/$b" || b=""
    if [ -n "$b" ]; then :
    elif git -C "$repo" show-ref -q --verify refs/remotes/origin/main; then b=main
    elif git -C "$repo" show-ref -q --verify refs/remotes/origin/master; then b=master
    fi
    case "$b" in (-*|@*|*[!A-Za-z0-9._/-]*) b="" ;; esac
    [ -z "$b" ] || git -C "$repo" check-ref-format --branch "$b" >/dev/null 2>&1 || b=""
    printf '%s\n' "${b:-main}"
}

# devloop_default_base_ref -- the default branch as a FULL ref name, every candidate resolved as a
# full ref: the target of refs/remotes/origin/HEAD (only when it lies under refs/remotes/origin/),
# else refs/remotes/origin/main, else -- only in a repo with no remote at all -- refs/heads/main,
# else with no origin but one remote _devloop_pick_remote chooses (the only one,
# checkout.defaultRemote, branch.<default>.remote) the same two probes under refs/remotes/<remote>/;
# nothing when none exists. With a remote, anything but <remote>/HEAD's target is a guess:
# guard-risk-tier.sh then asks the remote for its HEAD. A candidate counts
# only when that EXACT ref exists (`git show-ref --verify`): rev-parse resolves a missing
# "refs/remotes/origin/main" -- or a short "origin/main" -- to a local branch or tag of that literal
# name (gh pr checkout of a PR whose head branch is named so), which made the PR head its own base.
# Callers that diff against the default branch, or hand it to git, use this; callers that only strip
# "<remote>/" use devloop_default_base.
devloop_default_base_ref() {
    local sym rem rmt
    sym=$(git symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null || true)
    case "$sym" in
        refs/remotes/origin/?*)
            if git show-ref --verify -q "$sym" 2>/dev/null; then printf '%s\n' "$sym"; return 0; fi ;;
    esac
    if git show-ref --verify -q refs/remotes/origin/main 2>/dev/null; then
        printf 'refs/remotes/origin/main\n'; return 0
    fi
    # a local main is the default branch only in a repo with no remote at all: with any remote (an
    # origin whose default is not resolvable here, or one named upstream), a local "main" may be the
    # PR head itself (gh pr checkout of a head branch named main) -- print nothing and let the caller
    # fail closed or ask the remote
    rem=$(git remote 2>/dev/null) || return 0
    if [ -z "$rem" ]; then
        if git show-ref --verify -q refs/heads/main 2>/dev/null; then printf 'refs/heads/main\n'; fi
        return 0
    fi
    # no origin -- the one remote that can be chosen (never a local branch); several and none chosen: nothing
    _devloop_pick_remote "$rem" >/dev/null 2>&1 || return 0
    rmt="$DL_DEFAULT_REMOTE"
    [ "$rmt" != "origin" ] || return 0
    sym=$(git symbolic-ref -q "refs/remotes/$rmt/HEAD" 2>/dev/null || true)
    case "$sym" in
        "refs/remotes/$rmt/"?*)
            if git show-ref --verify -q "$sym" 2>/dev/null; then printf '%s\n' "$sym"; return 0; fi ;;
    esac
    if git show-ref --verify -q "refs/remotes/$rmt/main" 2>/dev/null; then
        printf 'refs/remotes/%s/main\n' "$rmt"
    fi
    return 0
}

# _devloop_first_non_doc_with <base> <tip> <globs-json> [<exclude-json>]
#   Print the first file changed between <base> and <tip> that matches no entry
#   of the given glob list, or (optional 4th arg) matches an entry of
#   the exclude list; nothing when all match and none is excluded. Renames are
#   NOT detected (--no-renames), so a file moved out of a code path counts as a
#   change to the SOURCE path too. An unreadable diff prints "(diff unreadable)" so
#   callers fail closed. The one glob loop behind devloop_first_non_doc_path
#   (gate.docOnlyGlobs minus gate.docOnlyExclude) and
#   devloop_first_non_allowed_path (merge.allowedDrift, no exclude list).
_devloop_first_non_doc_with() {
    local base="$1" tip="$2" globs_raw="$3" excl_raw="${4:-}" changed path glob_list excl_list glob hit
    changed=$(git diff --no-renames --name-only "$base" "$tip" 2>/dev/null) || { echo "(diff unreadable)"; return 0; }
    glob_list=$(printf '%s' "$globs_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    excl_list=$(printf '%s' "$excl_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        hit=0
        while IFS= read -r glob; do
            [[ -n "$glob" ]] || continue
            # shellcheck disable=SC2254 # $glob is a pattern by design
            case "$path" in
                $glob) hit=2; break ;;
            esac
        done <<EXCLEOF
$excl_list
EXCLEOF
        if [[ "$hit" -eq 2 ]]; then printf '%s\n' "$path"; return 0; fi
        while IFS= read -r glob; do
            [[ -n "$glob" ]] || continue
            # shellcheck disable=SC2254 # $glob is a pattern by design
            case "$path" in
                $glob) hit=1; break ;;
            esac
        done <<GLOBEOF
$glob_list
GLOBEOF
        if [[ "$hit" -eq 0 ]]; then printf '%s\n' "$path"; return 0; fi
    done <<CHGEOF
$changed
CHGEOF
    return 0
}

# devloop_first_non_allowed_path <base> <tip>
#   The first changed path outside merge.allowedDrift
#   (default [".claude/memory/*"]), read from the default branch's
#   committed config (the newer of the local default branch and origin/<default>). This is the ONE drift list for the main-current leg and
#   the post-merge trust check: gate.docOnlyGlobs contains `*.md`, which would
#   let a bare push to CHANGELOG.md (read by release.sh) pass both. The
#   merge-gate stamp, the review-stamp grace and check-pre-pr keep using
#   gate.docOnlyGlobs.
devloop_first_non_allowed_path() {
    local globs
    globs=$(devloop_committed_config merge.allowedDrift '[".claude/memory/*"]')
    _devloop_first_non_doc_with "$1" "$2" "$globs"
}

# devloop_contained_head <base-ref> <head>
#   rc 0 when <head> already holds everything <base-ref> has: `git merge-tree --write-tree <base-ref> <head>`
#   exits 0 and the tree it prints is <head>'s own tree, so merging the base into the head changes nothing
#   and the tree that merges is the tree that was tested. rc 1 for every other outcome: a conflict, any
#   other exit, an empty or unparseable answer, a different tree, a ref that does not resolve, unrelated
#   histories, a git too old to know --write-tree, or a merge-tree past its 60 s box (devloop_bounded, from
#   lib/committed-config.sh; without it, rc 1). Runs in the current directory's repository, never fetches
#   and writes no ref (merge-tree stores only the objects of the tree it builds).
devloop_contained_head() {
    local b h ht out first
    [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
    command -v devloop_bounded >/dev/null 2>&1 || return 1
    b=$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null) || return 1
    h=$(git rev-parse --verify -q "$2^{commit}" 2>/dev/null) || return 1
    ht=$(git rev-parse --verify -q "$h^{tree}" 2>/dev/null) || return 1
    out=$(devloop_bounded 60 git merge-tree --write-tree "$b" "$h" 2>/dev/null </dev/null) || return 1
    first=${out%%$'\n'*}
    case "$first" in (''|*[!0-9a-f]*) return 1 ;; esac
    [ "$first" = "$ht" ]
}

# devloop_contained_tip <base-ref> <head>
#   The commit a change is measured from. For a <head> contained in <base-ref> that does not descend from it, prints a
#   commit with <head>'s tree whose parents are the base and the head, so the three-dot diff <base>...<printed> is
#   exactly base-tip..head-tree and a change the base already holds is not counted again. Any other head is printed
#   as given. Writes one commit object and no ref; always rc 0.
devloop_contained_tip() {
    local ch
    if [ -n "${1:-}" ] && [ -n "${2:-}" ] && ! git merge-base --is-ancestor "$1" "$2" 2>/dev/null && devloop_contained_head "$1" "$2"; then
        ch=$(GIT_AUTHOR_NAME=maxine-agents GIT_AUTHOR_EMAIL=maxine-agents@localhost GIT_AUTHOR_DATE='@0 +0000' \
            GIT_COMMITTER_NAME=maxine-agents GIT_COMMITTER_EMAIL=maxine-agents@localhost GIT_COMMITTER_DATE='@0 +0000' \
            git commit-tree "$2^{tree}" -p "$1" -p "$2" -m "contained head on the base tip" </dev/null 2>/dev/null) && [ -n "$ch" ] \
            && { printf '%s\n' "$ch"; return 0; }
    fi
    printf '%s\n' "${2:-}"
}
