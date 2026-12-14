#!/bin/bash
# scripts/prune-card-branches.sh -- after a card's PR merged, delete the card's other remote branches whose work it holds.
#   prune-card-branches.sh <card> <pr> [--apply]     dry-run without --apply; best effort: exit 0 unless the usage is wrong
# Candidates on the default branch's remote: a name holding the card id in any case, not preceded by a letter or digit and
# not followed by a digit; every journal branch; a worktree-agent-* branch any of whose own commits starts with the card id.
# Proof, H the merged head, T its tree, F a tip's fork point from the default branch D (all in H), M the base H merged on: the
# content proof is F in H and the tip's tree T, or replaying F..tip onto M (renames, precomposed Unicode off) writing exactly T,
# every path both sides changed differently a union file F, M and the tip hold that the tip only inserted into. A candidate
# also passes as H, an ancestor of H, or an ancestor of a proven candidate or the journal's queued_tip (never deleted), unless
# weak (an own commit unreadable, or its subject blank or lacking the card id; none is not weak): the content proof only, never ancestry. Else, errors too: kept.
# Never deleted: D, guards.protectedBranches, claim/*, gate-clear/*, devloop/*, the merged PR's base, an open PR's head or base.
# A bad config or a branchPrune that is no object deletes nothing. A delete leases the planned sha (`skip moved`); a local
# branch at that sha goes unless checked out. One line per candidate: delete, keep <why>, skip <why>.
set -u

usage() { echo "usage: prune-card-branches.sh <card> <pr> [--apply]" >&2; exit 2; }
[ $# -ge 2 ] && [ $# -le 3 ] || usage
card="$1"; pr="$2"; apply=0
case "${3:-}" in '') ;; --apply) apply=1 ;; *) usage ;; esac
case "$pr" in ''|*[!0-9]*) usage ;; esac

_pcb_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_pcb_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_pcb_dir/../lib/doc-only.sh"          # _devloop_default_base_resolve: the remote and default branch merge-queue uses
# shellcheck source=/dev/null
. "$_pcb_dir/../lib/committed-config.sh"
# shellcheck source=/dev/null
. "$_pcb_dir/../lib/gh-pr-rest.sh"        # PR reads over REST, each one time-boxed

stop() { echo "prune-card-branches: $* -- nothing deleted"; exit 0; }
# cfg_parses: no repo config (the defaults apply), or one that both of config.sh's readers parse; devloop_config reads a
# file that does not parse as absent and answers from defaults.json, which would turn an opt-out back on
cfg_parses() {
    local rc=0
    _devloop_slurp_repo_config || return 0
    [ -n "$_MAXINE_AGENTS_CFG_JSON" ] || return 1
    _devloop_json_is_null "$_MAXINE_AGENTS_CFG_JSON" branchPrune.afterMerge 2>/dev/null || rc=$?
    [ "$rc" -ne 2 ] || return 1
    ! _devloop_has_jq || _devloop_jq_getpath "$_MAXINE_AGENTS_CFG_JSON" branchPrune >/dev/null
}
# bp_object: branchPrune is absent or an object. The awk reader prints a scalar or a flat array, and refuses an object with
# rc 2 and a message saying so; false, a string, an array or null holds no afterMerge, so the readers would answer the default
bp_object() {
    local e rc=0
    _devloop_slurp_repo_config || return 0
    e=$(_devloop_awk_getpath "$_MAXINE_AGENTS_CFG_JSON" branchPrune 2>&1 >/dev/null) || rc=$?
    case "$rc" in
        1) ! _devloop_json_is_null "$_MAXINE_AGENTS_CFG_JSON" branchPrune 2>/dev/null ;;
        2) case "$e" in *"nested object"*) return 0 ;; *) return 1 ;; esac ;;
        *) return 1 ;;
    esac
}
cfg_parses || stop ".claude/maxine-agents.json does not parse"
bp_object || stop "branchPrune in .claude/maxine-agents.json is not an object"
# from the top level, so the caller's cwd never changes what a git call lists
top=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] && cd "$top" 2>/dev/null || stop "not inside a git work tree"

# fork_in_h <sha>: sets F, the tip's first fork point from D; rc 0 when every fork point (merge commits on D can give more
# than one) is H or an ancestor of H. A branch cut from main after the merge (a revert, a branch that drops another card's
# file) forks outside H, so H's tree or a replay proves nothing
fork_in_h() {
    local all f
    all=$(git merge-base --all "$1" "$D" 2>/dev/null) || return 1
    [ -n "$all" ] || return 1
    for f in $all; do
        [ "$f" = "$H" ] || git merge-base --is-ancestor "$f" "$H" 2>/dev/null || return 1
    done
    F="${all%%"$nl"*}"
}
# entry <rev> <path>: the path's tree entry at rev as "<mode> <type> <object>", empty when rev has no such path
entry() {
    local e
    e=$("${pin[@]}" ls-tree --full-tree -z "$1" -- "$2" 2>/dev/null </dev/null | tr -d '\000'; exit "${PIPESTATUS[0]}") \
        || return 1
    # an answer for another path (a pathspec git normalized, `..` for one) is a failed read
    [ -z "$e" ] || [ "${e#*"$tab"}" = "$2" ] || return 1
    printf '%s' "${e%%"$tab"*}"
}
# overlap_ok <sha>: no path the tip changed since F leaves git a choice between two changes. With renames off, a path main
# left alone since F is taken whole from the tip, and one both sides changed identically is taken as is; a path both sides
# changed otherwise (both deleting it included) passes only as a union text file that F, M and the tip all hold and the
# tip only inserted into, since union keeps every line of both sides. Anything else, or a failed read, proves nothing
overlap_ok() {
    local st
    "${pin[@]}" "--attr-source=$D" diff --name-only --no-renames --ignore-submodules=none -z "$F" "$1" 2>/dev/null </dev/null | {
        while IFS= read -r -d '' p; do
            ef=$(entry "$F" "$p") && em=$(entry "$M" "$p") && et=$(entry "$1" "$p") || exit 1
            # diff listed it, so it exists at F or at the tip: two empty reads mean git looked up other bytes
            [ -n "$ef$et" ] || exit 1
            [ "$ef" = "$em" ] && continue
            [ -n "$et" ] && [ "$et" = "$em" ] && continue
            for e in "$ef" "$em" "$et"; do
                case "$e" in *" blob "*) ;; *) exit 1 ;; esac
            done
            a=$("${pin[@]}" -C "$top" check-attr "--source=$D" merge -- "$p" 2>/dev/null </dev/null) || exit 1
            [ "${a##*: }" = union ] || exit 1
            # added, deleted: a binary change counts "-" for both
            n=$("${pin[@]}" "--attr-source=$D" diff --numstat -z --no-renames --no-textconv --no-ext-diff \
                --ignore-submodules=none "$F" "$1" -- "$p" 2>/dev/null </dev/null | tr -d '\000'; exit "${PIPESTATUS[0]}") || exit 1
            n="${n#*"$tab"}"
            [ "${n%%"$tab"*}" = 0 ] || exit 1
        done
        exit 0
    }
    st="${PIPESTATUS[0]} ${PIPESTATUS[1]}"
    [ "$st" = "0 0" ]
}
# replay_proven <sha>: replaying the tip's own work onto M, the base H was merged on, writes exactly T: what the merge
# queue's rebase did to the lane. A conflict, a git without these options, or any other output proves nothing
replay_proven() {
    local out
    [ "$replay_on" -eq 1 ] && overlap_ok "$1" || return 1
    out=$(devloop_bounded 60 "${pin[@]}" "--attr-source=$D" merge-tree --write-tree "--merge-base=$F" "$M" "$1" \
        2>/dev/null </dev/null) || return 1
    [ "$out" = "$T" ]
}
# content_proven <sha>: the merged content holds the tip's work, whatever H's ancestry: F is in H, and the tip's tree is T
# or the replay writes exactly T. The only proof a weak candidate gets: H's history can hold a commit H's tree dropped
content_proven() {
    fork_in_h "$1" || return 1
    [ "$(git rev-parse -q --verify "$1^{tree}" 2>/dev/null)" = "$T" ] && return 0
    replay_proven "$1"
}
direct_proven() {
    [ "$1" = "$H" ] && return 0
    git merge-base --is-ancestor "$1" "$H" 2>/dev/null && return 0
    content_proven "$1"
}
LC_ALL=C; export LC_ALL GIT_TERMINAL_PROMPT=0
nl='
'; tab='	'
# every git call of the replay leg: attributes only from D's committed tree and $GIT_DIR/info/attributes (which overlap_ok
# reads too), no renormalizing, the text driver where no merge attribute is set, literal pathspecs; no rename detection, so
# each path merges on its own and overlap_ok's per-path entries are what the merge sees; root-relative paths; precomposed
# Unicode off, so a path read from a tree reaches git as the tree's own bytes; every submodule change listed
pin=(env GIT_ATTR_NOSYSTEM=1 GIT_LITERAL_PATHSPECS=1 git -c core.attributesFile=/dev/null -c merge.renormalize=false
    -c merge.default=text -c merge.renames=false -c diff.relative=false -c core.precomposeUnicode=false
    -c diff.ignoreSubmodules=none)

# the card id must be one of this repo's prefixes then digits: the id becomes a regex below, and a short or
# foreign id would match branches of other cards
pfx="${card%%[0-9]*}"
case "$pfx" in ''|*[!A-Za-z]*) stop "'$card' is not a card id" ;; esac
case "${card#"$pfx"}" in ''|*[!0-9]*) stop "'$card' is not a card id" ;; esac
plist=" $(devloop_config cardPrefixes '["FIX"]' 2>/dev/null | grep -o '"[^"]*"' | tr -d '"' | tr '\n' ' ') "
case "$plist" in *" $pfx "*) ;; *) stop "$pfx is not one of this repo's cardPrefixes" ;; esac

_devloop_default_base_resolve || stop "cannot resolve the default branch (${DL_DEFAULT_BASE_ERR:-no default branch ref})"
rmt="${DL_DEFAULT_REMOTE:-}"
case "$rmt" in ''|-*) stop "the default branch has no usable remote" ;; esac
def="${DL_DEFAULT_BASE#"$rmt"/}"
[ -n "$def" ] && [ "$def" != "$DL_DEFAULT_BASE" ] || stop "cannot resolve the default branch"
prot=$(devloop_config guards.protectedBranches '["main"]' 2>/dev/null | tr -d '[]"' | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$')

repo="${MAXINE_AGENTS_PR_REPO:-${KANBAN_ISSUES_REPO:-}}"
[ -n "$repo" ] || repo=$(devloop_pr_rest_slug . 2>/dev/null) || repo=""
[ -n "$repo" ] || stop "cannot resolve the repository of PR #$pr"
view=$(devloop_pr_rest_view "$repo" "$pr" '.state + " " + .headRefOid + " " + .baseRefName' 2>/dev/null </dev/null) \
    || view=""
pb="${view##* }"; view="${view% *}"
case "$view" in "MERGED "?*) H="${view#MERGED }" ;; *) stop "PR #$pr is not confirmed merged" ;; esac
case "$H" in *[!0-9a-f]*) stop "PR #$pr has no usable head sha" ;; esac

# the plan: every branch and its sha as the remote holds them now; the open-PR set is read after it, so a PR
# opened meanwhile still protects its head
heads=$(devloop_bounded 60 git ls-remote --heads -- "$rmt" 2>/dev/null </dev/null) || stop "cannot list the branches of $rmt"
devloop_bounded 120 git fetch -q --no-tags -- "$rmt" "+refs/heads/*:refs/remotes/$rmt/*" >/dev/null 2>&1 </dev/null \
    || stop "cannot fetch $rmt"
git cat-file -e "$H^{commit}" 2>/dev/null || stop "the merged head $H is not in this clone"
T=$(git rev-parse "$H^{tree}")
D="refs/remotes/$rmt/$def"
git rev-parse -q --verify "$D^{commit}" >/dev/null 2>&1 || stop "$D is not in this clone"
replay_on=1
M=$(git merge-base "$H" "$D" 2>/dev/null) || M=""
[ -n "$M" ] || replay_on=0
# git looks a driver's name up among the configured drivers before the built-ins, so a configured text, union or binary
# driver would stand in for the built-in one
drv=$("${pin[@]}" config --get-regexp '^merge\.(text|union|binary)\.driver$' 2>/dev/null </dev/null); drc=$?
[ "$drc" -eq 1 ] && [ -z "$drv" ] || replay_on=0
# one line per open PR, its head then its base: a stacked child PR needs its base branch too
open=$(devloop_pr_rest_list "$repo" open "" "" 1000 '.headRefName + " " + .baseRefName' 2>/dev/null </dev/null) \
    || stop "cannot read the open pull requests"
[ "$(printf '%s\n' "$open" | grep -c .)" -lt 1000 ] || stop "1000 or more open pull requests; the set may be truncated"
open=$(printf '%s\n' "$open" | tr ' ' '\n')
jb=$("$_pcb_dir/swarm-lane.sh" get "$card" branch 2>/dev/null) || jb=""
jbs=$("$_pcb_dir/swarm-lane.sh" get "$card" branches 2>/dev/null) || jbs=""
jbs=" $jb $jbs "
q=$("$_pcb_dir/swarm-lane.sh" get "$card" queued_tip 2>/dev/null) || q=""
case "$q" in *[!0-9a-f]*) q="" ;; esac
wtb=$(git worktree list --porcelain 2>/dev/null | sed -n 's|^branch refs/heads/||p')

# weak: own commits (D..tip) that cannot be read, or one whose subject is blank or lacks the card id; it may hold other work
cands=""; weak=""
while IFS="$tab" read -r sha ref; do
    b="${ref#refs/heads/}"
    [ -n "$sha" ] && [ "$b" != "$ref" ] || continue
    own=$(git rev-list --count "$D..$sha" 2>/dev/null) && ok=1 || { own=0; ok=0; }
    subj=""
    [ "$ok" -eq 0 ] || [ "$own" -eq 0 ] || subj=$(git log --format='s %s' "$D..$sha" 2>/dev/null) || ok=0
    if printf '%s\n' "$b" | grep -qiE "(^|[^a-z0-9])${card}([^0-9]|\$)" || case "$jbs" in (*" $b "*) true ;; (*) false ;; esac; then
        :
    else
        case "$b" in worktree-agent-*) ;; *) continue ;; esac
        printf '%s\n' "$subj" | grep -qiE "^s ${card}([^0-9]|\$)" || continue
    fi
    cands="$cands$sha $b$nl"
    if [ "$ok" -eq 0 ] || { [ -n "$subj" ] && printf '%s\n' "$subj" | grep -qviE "^s ${card}([^0-9]|\$)"; }; then weak="$weak$sha$nl"; fi
done <<EOF
$heads
EOF
# dsh: the candidates proven on their own
dsh=""
while read -r sha b; do
    [ -n "$sha" ] || continue
    if printf '%s' "$weak" | grep -qxF -- "$sha"; then
        content_proven "$sha" && dsh="$dsh$sha$nl"
    elif direct_proven "$sha"; then
        dsh="$dsh$sha$nl"
    fi
done <<EOF
$cands
EOF
anchors="$dsh"
if [ -n "$q" ] && git cat-file -e "$q^{commit}" 2>/dev/null && direct_proven "$q"; then anchors="$anchors$q$nl"; fi

refused=""
while read -r sha b; do
    [ -n "$sha" ] || continue
    case "$b" in
        "$def") echo "keep default-branch $b"; continue ;;
        claim/*|gate-clear/*|devloop/*) echo "keep protected $b"; continue ;;
    esac
    if printf '%s\n' "$prot" | grep -qxF -- "$b"; then echo "keep protected $b"; continue; fi
    if printf '%s\n' "$open" | grep -qxF -- "$b"; then echo "keep open-pr $b"; continue; fi
    if [ -n "$pb" ] && [ "$b" = "$pb" ]; then echo "keep merged-pr-base $b"; continue; fi
    proven=0
    if printf '%s' "$dsh" | grep -qxF -- "$sha"; then proven=1
    elif printf '%s' "$weak" | grep -qxF -- "$sha"; then :
    else
        for t in $anchors; do git merge-base --is-ancestor "$sha" "$t" 2>/dev/null && { proven=1; break; }; done
    fi
    [ "$proven" -eq 1 ] || { echo "keep unproven $b"; continue; }
    [ "$apply" -eq 1 ] || { echo "delete $b (dry-run)"; continue; }
    [ -z "$refused" ] || { echo "skip refused $b"; continue; }
    out=$(devloop_bounded 60 git push --porcelain "--force-with-lease=refs/heads/$b:$sha" "$rmt" ":refs/heads/$b" 2>&1 </dev/null) || {
        case "$out" in
            *"stale info"*) echo "skip moved $b" ;;
            *) refused=$(printf '%s\n' "$out" | grep -m1 -E 'rejected|denied|fatal:|error:' | tr '\t' ' ' | cut -c1-200)
               refused="${refused:-the push failed}"
               echo "skip refused $b: $rmt refuses branch deletes ($refused); no more deletes are tried" ;;
        esac
        continue
    }
    loc=""
    if [ "$(git rev-parse -q --verify "refs/heads/$b" 2>/dev/null)" = "$sha" ]; then
        if printf '%s\n' "$wtb" | grep -qxF -- "$b"; then loc=" (local kept: checked out in a worktree)"
        elif git branch -D -- "$b" >/dev/null 2>&1; then loc=" +local"
        fi
    fi
    echo "delete $b$loc"
done <<EOF
$cands
EOF
exit 0
