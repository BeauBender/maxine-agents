#!/bin/bash
# scripts/branch-push.sh -- push every feature branch of a clone's worktrees to the remote on a timer,
# with no model in the loop; one process outside the agents sees every tip (`git worktree list`).
# Usage: branch-push.sh tick | loop | ensure | status | check | unpushed | final [--worktrees] [<branch>...]
#   tick: one locked pass. loop: tick, then every branchPush.intervalSeconds; exits after
#   branchPush.idleExitMinutes with no eligible tip change. ensure: start `loop` detached unless running.
#   check: exit 0 silent, or exit 1 with one line per stale branch (max five). unpushed: no network;
#   `unpushed:`/`local-only:`/`remote-deleted:` lines. final: publish now through push_branch (plain
#   push, never the default branch, never forced): `ok:` `skipped:` `published:` `merged:` `other-lane:`
#   lines, `refused:` lines exit 1. A named branch lifts the baseline and not-adopted holds.
# branchPush.localOnly: names or globs kept off the remote (status says `ignored: local-only`).
# Pushes are plain or leased, never bare --force; pre-push hooks run unless branchPush.noVerify; protected branches are refused.
# Selftest: tests/check-branch-push.sh
set -u

_bp_self_dir=$(cd "$(dirname "$0")" && pwd)
_bp_self="$_bp_self_dir/$(basename "$0")"
# shellcheck source=/dev/null
. "$_bp_self_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_bp_self_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_bp_self_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_bp_self_dir/../lib/bounded.sh"   # devloop_bounded, behind run_bounded

die() { echo "branch-push: $*" >&2; exit 1; }

is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# num10 <digits> -- decimal value (a leading zero is not octal), capped at twelve
# digits so the arithmetic below never overflows (an epoch has ten).
num10() {
    if [ "${#1}" -gt 12 ]; then printf '999999999999'; else printf '%s' "$((10#$1))"; fi
}

now() {
    if is_num "${BRANCH_PUSH_NOW:-}"; then num10 "$BRANCH_PUSH_NOW"; else date +%s; fi
}

# cfg_num <key> <default> <max> -- a non-negative decimal integer (leading zeros
# normalised, never octal), capped at <max>, else the default.
# devloop-config-key: branchPush.intervalSeconds branchPush.timeoutSeconds branchPush.hookTimeoutSeconds branchPush.idleExitMinutes branchPush.maxTipAgeDays
cfg_num() {
    local v
    v=$(devloop_config "$1" "$2" 2>/dev/null || true)
    is_num "$v" || v="$2"
    v=$(num10 "$v")
    [ "$v" -le "$3" ] || v="$3"
    printf '%s' "$v"
}

g() { git --git-dir="$GCD" "$@"; }

resolve_gcd() {
    local c
    if [ -n "${BRANCH_PUSH_GCD:-}" ] && [ -d "$BRANCH_PUSH_GCD" ]; then
        GCD=$(cd "$BRANCH_PUSH_GCD" && pwd -P); return 0
    fi
    c=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
    [ -n "$c" ] || return 1
    GCD=$(cd "$c" 2>/dev/null && pwd -P) || return 1
    [ -n "$GCD" ]
}

load_config() {
    INTERVAL=$(cfg_num branchPush.intervalSeconds 300 86400)
    TIMEOUT=$(cfg_num branchPush.timeoutSeconds 60 3600)
    [ "$TIMEOUT" -ge 1 ] || TIMEOUT=60
    HOOK_TIMEOUT=$(cfg_num branchPush.hookTimeoutSeconds 900 86400)
    [ "$HOOK_TIMEOUT" -ge 1 ] || HOOK_TIMEOUT=900
    IDLE_MIN=$(cfg_num branchPush.idleExitMinutes 120 525600)
    MAXAGE_DAYS=$(cfg_num branchPush.maxTipAgeDays 3 36500)
    REMOTE=$(devloop_config branchPush.remote origin 2>/dev/null || true)
    case "$REMOTE" in ''|-*|*[!A-Za-z0-9._/-]*) REMOTE=origin ;; esac
    NOVERIFY=$(devloop_config branchPush.noVerify false 2>/dev/null || true)
    PROTECTED=$(devloop_config guards.protectedBranches '["main"]' 2>/dev/null || true)
    LOCALONLY=$(devloop_config branchPush.localOnly '[]' 2>/dev/null || true)
}

# reload_config -- the config cache (lib/config.sh keeps the repo's maxine-agents.json
# text in exported variables) is dropped first, so an edit to the file, and the
# `enabled` switch, reach a long-running loop on its next pass.
reload_config() {
    unset _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_JSON _MAXINE_AGENTS_CFG_EXISTS _MAXINE_AGENTS_ROOT_CACHE # GUARD:cfgreload
    load_config
}

SD=""
setup_state() {
    SD="$GCD/maxine-agents/branch-push"
    mkdir -p "$SD" 2>/dev/null || return 1
    [ -d "$SD" ] && [ -w "$SD" ]
}

log_line() {
    [ -n "$SD" ] && [ -d "$SD" ] || return 0
    printf '%s %s\n' "$(now)" "$*" >>"$SD/log" 2>/dev/null || true
    if [ -f "$SD/log" ] && [ "$(wc -c <"$SD/log" 2>/dev/null || echo 0)" -gt 65536 ]; then
        tail -n 100 "$SD/log" >"$SD/log.tmp.$$" 2>/dev/null && mv "$SD/log.tmp.$$" "$SD/log" 2>/dev/null
    fi
    return 0
}

# Mirrors hooks/guard-push-protected.sh (`protected=` + `_gpp_is_protected`):
# the list is normalised (brackets/quotes stripped, split on commas, blanks
# dropped) and a branch is protected only on an EXACT name match (grep -x).
# Kept as a mirror, not shared, so the guard's behaviour cannot change.
protected_names() {
    printf '%s' "$PROTECTED" | tr -d '[]"' | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$' || true
}
is_protected() {
    [ -n "$1" ] || return 1
    protected_names | grep -qxF -- "$1"
}

# branchPush.localOnly: branch names or globs the user keeps off the remote.
# Same list reading as the protected list; a glob is matched with `case` (never executed).
# A local-only branch is never pushed by the timer or by `final`, and is named wherever
# it would otherwise have been pushed.
is_local_only() {
    local pat
    [ -n "$1" ] || return 1
    while IFS= read -r pat; do
        [ -n "$pat" ] || continue
        # shellcheck disable=SC2254 # the pattern is a branchPush.localOnly glob on purpose
        case "$1" in $pat) return 0 ;; esac # GUARD:localonly
    done <<EOF
$(printf '%s' "$LOCALONLY" | tr -d '[]"' | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$' || true)
EOF
    return 1
}

# --- per-branch record -------------------------------------------------------
# R_* hold the record of the branch being handled (rec_load / rec_save).
R_BRANCH=""; R_SHA=""; R_PUSHED_AT=""; R_STATE=""; R_FAIL_CLASS=""; R_FAIL_AT=""
R_FIRST_FAIL_AT=""; R_DIV_SHA=""; R_BASE_SHA=""; R_FAIL_N=""; R_FAIL_SHA=""; R_NEXT_TRY=""
rec_file() {
    local safe sum
    safe=$(printf '%s' "$1" | sed 's/[^A-Za-z0-9._-]/_/g')
    sum=$(printf '%s' "$1" | cksum | awk '{print $1}')
    printf '%s/b.%s.%s' "$SD" "$safe" "$sum"
}
rec_get() { [ -f "$1" ] && sed -n "s/^$2=//p" "$1" | head -1; }
rec_load() { # file -> R_*
    local k v
    R_BRANCH=""; R_SHA=""; R_PUSHED_AT=""; R_STATE=""; R_FAIL_CLASS=""; R_FAIL_AT=""
    R_FIRST_FAIL_AT=""; R_DIV_SHA=""; R_BASE_SHA=""; R_FAIL_N=""; R_FAIL_SHA=""; R_NEXT_TRY=""
    R_OTHER_SHA=""; R_OTHER_BY=""; R_OTHER_FOR=""
    [ -f "$1" ] || return 0
    while IFS='=' read -r k v || [ -n "$k" ]; do
        case "$k" in
            branch) R_BRANCH="$v" ;; sha) R_SHA="$v" ;; pushed_at) R_PUSHED_AT="$v" ;;
            state) R_STATE="$v" ;; fail_class) R_FAIL_CLASS="$v" ;; fail_at) R_FAIL_AT="$v" ;;
            first_fail_at) R_FIRST_FAIL_AT="$v" ;; div_sha) R_DIV_SHA="$v" ;; base_sha) R_BASE_SHA="$v" ;;
            fail_n) R_FAIL_N="$v" ;; fail_sha) R_FAIL_SHA="$v" ;; next_try) R_NEXT_TRY="$v" ;;
            other_sha) R_OTHER_SHA="$v" ;; other_by) R_OTHER_BY="$v" ;; other_for) R_OTHER_FOR="$v" ;;
        esac
    done <"$1"
    return 0
}
rec_save() { # file -- written whole through a temp file and a rename
    local f="$1" t
    t="$f.tmp.$$"
    {
        printf 'branch=%s\n' "$R_BRANCH"; printf 'sha=%s\n' "$R_SHA"; printf 'pushed_at=%s\n' "$R_PUSHED_AT"
        printf 'state=%s\n' "$R_STATE"; printf 'fail_class=%s\n' "$R_FAIL_CLASS"; printf 'fail_at=%s\n' "$R_FAIL_AT"
        printf 'first_fail_at=%s\n' "$R_FIRST_FAIL_AT"; printf 'div_sha=%s\n' "$R_DIV_SHA"
        printf 'base_sha=%s\n' "$R_BASE_SHA"; printf 'fail_n=%s\n' "$R_FAIL_N"
        printf 'fail_sha=%s\n' "$R_FAIL_SHA"; printf 'next_try=%s\n' "$R_NEXT_TRY"
        printf 'other_sha=%s\n' "${R_OTHER_SHA:-}"; printf 'other_by=%s\n' "${R_OTHER_BY:-}"
        printf 'other_for=%s\n' "${R_OTHER_FOR:-}"
    } >"$t" 2>/dev/null && mv "$t" "$f" 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
}

# --- remote / default branch ---------------------------------------------------
DEFAULT=""
NOREMOTE_WHY=""
NODEFAULT=0
resolve_remote() {
    DEFAULT=""; NOREMOTE_WHY=""; NODEFAULT=0
    if ! g remote get-url "$REMOTE" >/dev/null 2>&1; then
        NOREMOTE_WHY="no remote named '$REMOTE'"; return 1
    fi
    local h n
    h=$(g symbolic-ref -q "refs/remotes/$REMOTE/HEAD" 2>/dev/null || true)
    DEFAULT="${h#refs/remotes/$REMOTE/}"
    # a dangling origin/HEAD (the default branch was renamed upstream and pruned)
    # names nothing: only a ref that exists is accepted
    if [ -n "$h" ] && [ -n "$DEFAULT" ] && g show-ref --verify -q "refs/remotes/$REMOTE/$DEFAULT" 2>/dev/null; then # GUARD:danglinghead
        return 0
    fi
    DEFAULT=""
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        if g show-ref --verify -q "refs/remotes/$REMOTE/$n" 2>/dev/null; then DEFAULT="$n"; return 0; fi
    done <<EOF
$(protected_names)
EOF
    NODEFAULT=1
    NOREMOTE_WHY="the default branch of '$REMOTE' is unknown, so no feature branch is being pushed (run: git remote set-head $REMOTE -a)"
    return 1
}

# push_remote_of <branch> -- where a plain `git push` of the branch would go
push_remote_of() {
    local r
    r=$(g config --get "branch.$1.pushRemote" 2>/dev/null || true)
    [ -n "$r" ] || r=$(g config --get remote.pushDefault 2>/dev/null || true)
    [ -n "$r" ] || r=$(g config --get "branch.$1.remote" 2>/dev/null || true)
    [ -n "$r" ] || r="$REMOTE"
    printf '%s' "$r"
}

# --- eligible branches -> lines "branch<TAB>sha<TAB>worktree path" in $1 ----------
IGNORED_FILE=""
WT_P=""; WT_B=""; WT_S=""
list_eligible() {
    local out="$1" wtf raw mode
    : >"$out"
    [ -n "$IGNORED_FILE" ] && : >"$IGNORED_FILE"
    wtf="$SD/wt.tmp.$$"
    mode=z
    if ! g worktree list --porcelain -z >"$wtf" 2>/dev/null || [ ! -s "$wtf" ]; then
        # git older than 2.36 has no -z: newline format, every entry re-verified
        # shellcheck disable=SC2209 # nl is a word value here, not the command
        mode=nl
        g worktree list --porcelain >"$wtf" 2>/dev/null || true
        [ -s "$wtf" ] || { rm -f "$wtf"; return 1; }
    fi
    WT_P=""; WT_B=""; WT_S=""
    if [ "$mode" = z ]; then
        while IFS= read -r -d '' raw || [ -n "$raw" ]; do
            wt_field "$raw" "$out" "$mode"
        done <"$wtf"
    else
        while IFS= read -r raw || [ -n "$raw" ]; do
            wt_field "$raw" "$out" "$mode"
        done <"$wtf"
    fi
    [ -n "$WT_B" ] && consider_branch "$WT_B" "$WT_S" "$WT_P" "$out" "$mode"
    rm -f "$wtf"
    return 0
}

wt_field() { # raw out mode -- one porcelain field; an empty one ends the entry
    case "$1" in
        "worktree "*) WT_P="${1#worktree }" ;;
        "HEAD "*) WT_S="${1#HEAD }" ;;
        "branch refs/heads/"*) WT_B="${1#branch refs/heads/}" ;;
        "")
            [ -n "$WT_B" ] && consider_branch "$WT_B" "$WT_S" "$WT_P" "$2" "$3"
            WT_P=""; WT_B=""; WT_S=""
            ;;
    esac
}

consider_branch() { # branch sha path outfile mode
    local b="$1" sha="$2" p="$3" out="$4" mode="$5" cnt ct rf pr tab nlc
    tab=$(printf '\t'); nlc='
'
    [ -n "$b" ] && [ -n "$sha" ] && [ -n "$p" ] || return 0
    if [ "$mode" = nl ] && [ "$(g rev-parse -q --verify "refs/heads/$b^{commit}" 2>/dev/null)" != "$sha" ]; then
        return 0 # a path with a newline can forge entries in the old format
    fi
    is_protected "$b" && return 0 # GUARD:protected
    [ "$b" = "$DEFAULT" ] && return 0 # GUARD:default
    cnt=$(g rev-list --count "refs/remotes/$REMOTE/$DEFAULT..$sha" 2>/dev/null || echo 0)
    is_num "$cnt" || cnt=0
    [ "$cnt" -gt 0 ] || return 0
    if is_local_only "$b"; then # GUARD:localonlyskip
        [ -n "$IGNORED_FILE" ] && printf '%s\t%s\t%s\n' "$b" "$sha" "local-only (branchPush.localOnly)" >>"$IGNORED_FILE"
        return 0
    fi
    pr=$(push_remote_of "$b")
    if [ "$pr" != "$REMOTE" ]; then # GUARD:pushremote
        [ -n "$IGNORED_FILE" ] && printf '%s\t%s\t%s\n' "$b" "$sha" "pushes to '$pr', not '$REMOTE'" >>"$IGNORED_FILE"
        return 0
    fi
    case "$p" in
        *"$tab"*|*"$nlc"*) log_line "skip $b: its worktree path holds a tab or newline"; return 0 ;;
    esac
    [ -d "$p" ] || return 0
    if [ "$MAXAGE_DAYS" -gt 0 ]; then
        rf=$(rec_file "$b")
        if [ -z "$(rec_get "$rf" sha)" ]; then
            ct=$(g log -1 --format=%ct "$sha" 2>/dev/null || echo "")
            if is_num "$ct" && [ $(( $(now) - ct )) -gt $(( MAXAGE_DAYS * 86400 )) ]; then
                [ -n "$IGNORED_FILE" ] && printf '%s\t%s\t%s\n' "$b" "$sha" "old tip (older than branchPush.maxTipAgeDays=$MAXAGE_DAYS, never pushed)" >>"$IGNORED_FILE"
                return 0
            fi
        fi
    fi
    printf '%s\t%s\t%s\n' "$b" "$sha" "$p" >>"$out"
}

# --- bounded child ----------------------------------------------------------------
# run_bounded <secs> <stderr-file> <stdout-file> cmd... -- run in its own process group; on the
# bound the whole group is ended and the exit status is 124.
run_bounded() {
    local secs="$1" errf="$2" outf="$3"
    shift 3
    devloop_bounded "$secs" "$@" </dev/null >"$outf" 2>"$errf"
}

classify() { # rc errfile -> class
    local rc="$1" ef="$2" txt
    [ "$rc" -eq 124 ] && { echo timeout; return; }
    txt=$(cat "$ef" 2>/dev/null || true)
    case "$txt" in
        *"hook declined"*|*"pre-push hook"*|*"hook failed"*) echo hook; return ;;
        *"stale info"*|*"non-fast-forward"*|*"fetch first"*|*"already exists"*) echo diverged; return ;;
    esac
    # A failing pre-push hook leaves only the hook's own output plus git's
    # "failed to push some refs": no `! [..]` ref-status line, no `fatal:`.
    case "$txt" in
        *"failed to push some refs"*)
            case "$txt" in *"! ["*|*"fatal:"*) ;; *) echo hook; return ;; esac ;;
    esac
    case "$txt" in
        *rejected*) echo rejected; return ;;
        *"Authentication failed"*|*"could not read Username"*|*"Permission denied"*|*"terminal prompts disabled"*|*"403"*|*"401"*) echo auth; return ;;
        *"Could not resolve host"*|*"unable to access"*|*"Connection"*|*"timed out"*|*"Could not read from remote"*|*"unable to connect"*) echo network; return ;;
    esac
    echo other
}

# --- branch identity ----------------------------------------------------------------
# reflog_local_commit <branch> <sha> -- was the move of the CURRENT refs/heads/<branch>
# to <sha> made by a local commit-creating operation (not creation, reset, pull,
# fetch, checkout, a fast-forward merge/cherry-pick, or a rebase onto <sha> itself)?
reflog_local_commit() {
    local lines
    lines=$(g reflog show --format='%H %gs' "refs/heads/$1" 2>/dev/null | grep "^$2 " | grep -v " onto $2" | grep -vi ': fast-forward$') || return 1
    printf '%s\n' "$lines" | grep -E "^$2 (commit|rebase|cherry-pick|revert)" >/dev/null && return 0
    printf '%s\n' "$lines" | grep -E "^$2 merge " | grep -v ': Fast-forward$' >/dev/null && return 0
    return 1
}

reflog_has() { # branch sha -- is sha in the CURRENT refs/heads/<branch> reflog
    g reflog show --format=%H "refs/heads/$1" 2>/dev/null | grep -qxF -- "$2"
}

# adoptable <branch> <remote tip> -- may a never-pushed branch whose name exists on
# the remote at <remote tip> be adopted? Only a branch created in THIS clone from
# something that is not a remote-tracking ref, whose own local commit made that tip.
adoptable() {
    local b="$1" x="$2" first start r ce ue
    reflog_local_commit "$b" "$x" || return 1 # GUARD:adoptcommit
    # and the tip must be the owner's own work: its committer is this clone's user (a
    # colleague's commit that a fast-forwarded cherry-pick/rebase landed on is not)
    ce=$(g log -1 --format=%ce "$x" 2>/dev/null)
    ue=$(g config user.email 2>/dev/null)
    [ -n "$ue" ] && [ "$ce" = "$ue" ] || return 1 # GUARD:adoptcommitter
    first=$(g reflog show --format=%gs "refs/heads/$b" 2>/dev/null | tail -n 1)
    case "$first" in
        "branch: Created from "*) ;;
        *) return 1 ;;
    esac
    start="${first#branch: Created from }"
    case "$start" in refs/remotes/*) return 1 ;; esac # GUARD:adoptorigin
    for r in $(g remote 2>/dev/null); do case "$start" in "$r"/*) return 1 ;; esac; done # GUARD:adoptorigin
    return 0
}

# hook_present <worktree> -- HP=1 and PUSH_TIMEOUT=hookTimeoutSeconds when a pre-push
# hook is installed for that worktree (resolved the way git resolves it)
HP=0; PUSH_TIMEOUT=60
hook_present() {
    local hp
    HP=0; PUSH_TIMEOUT="$TIMEOUT"
    hp=$(git -C "$1" rev-parse --git-path hooks/pre-push 2>/dev/null || true)
    case "$hp" in '') return 0 ;; /*) ;; *) hp="$1/$hp" ;; esac
    if [ -x "$hp" ]; then HP=1; PUSH_TIMEOUT="$HOOK_TIMEOUT"; fi
    return 0
}

# --- lock --------------------------------------------------------------------------
LOCK_HELD=0
pid_alive() { is_num "${1:-}" && kill -0 "$1" 2>/dev/null; }
file_mtime() { perl -e 'my @s = stat($ARGV[0]); print defined $s[9] ? $s[9] : ""' "$1" 2>/dev/null; }
lock_touch() { [ "$LOCK_HELD" -eq 1 ] && touch "$SD/tick.lock" 2>/dev/null; return 0; }
# lock_bound <seconds> -- the longest this holder may go without touching the lock
lock_bound() { [ "$LOCK_HELD" -eq 1 ] && printf '%s\n' "$1" >"$SD/tick.lock/bound" 2>/dev/null; return 0; }
take_lock() {
    local lk="$SD/tick.lock" holder moved mt age bound own hb
    own=$(( 2 * TIMEOUT + 60 ))
    if mkdir "$lk" 2>/dev/null; then :; else
        holder=$(cat "$lk/pid" 2>/dev/null || true)
        mt=$(file_mtime "$lk")
        age=0
        is_num "$mt" && age=$(( $(date +%s) - mt ))
        # the bound the HOLDER recorded (its own timeouts), else ours
        bound="$own"
        hb=$(cat "$lk/bound" 2>/dev/null || true)
        is_num "$hb" && bound=$(num10 "$hb")
        # a live pid holds the lock only while the lock keeps being touched: a
        # crashed holder's pid may have been reused by an unrelated process
        if pid_alive "$holder" && [ "$age" -le "$bound" ]; then return 1; fi # GUARD:lockage
        if [ -z "$holder" ] && [ "$age" -le "$bound" ]; then
            # the holder may not have written its pid yet
            sleep 0.2
            holder=$(cat "$lk/pid" 2>/dev/null || true)
            pid_alive "$holder" && return 1
        fi
        # take over by renaming the stale lock away: only one taker's mv succeeds
        rm -rf "$lk.stale.$$" 2>/dev/null # a leftover of an earlier pid reuse would make mv nest
        mv "$lk" "$lk.stale.$$" 2>/dev/null || return 1
        moved=$(cat "$lk.stale.$$/pid" 2>/dev/null || true)
        if [ "$moved" != "$holder" ]; then
            # what moved is not the lock that was judged stale: put it back
            mv "$lk.stale.$$" "$lk" 2>/dev/null || rm -rf "$lk.stale.$$" 2>/dev/null
            return 1
        fi
        rm -rf "$lk.stale.$$" 2>/dev/null
        mkdir "$lk" 2>/dev/null || return 1
    fi
    printf '%s\n' "$own" >"$lk/bound" 2>/dev/null
    printf '%s\n' "$$" >"$lk/pid" 2>/dev/null
    LOCK_HELD=1
    return 0
}
drop_lock() {
    [ "$LOCK_HELD" -eq 1 ] && [ "$(cat "$SD/tick.lock/pid" 2>/dev/null)" = "$$" ] && rm -rf "$SD/tick.lock" 2>/dev/null
    LOCK_HELD=0
    return 0
}

# --- tick ------------------------------------------------------------------------
TICK_CHANGED=0

# Pushes never prompt: no terminal prompt, no credential-manager UI, no askpass.
# MAXINE_AGENTS_BRANCH_PUSH=1 lets a repo's pre-push hook recognise a timer push.
git_net() { # <git args...> -- run in the branch's own worktree, bounded by NET_TIMEOUT
    GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never SSH_ASKPASS_REQUIRE=never LC_ALL=C MAXINE_AGENTS_BRANCH_PUSH=1 \
        run_bounded "$NET_TIMEOUT" "$EF" "$NET_OUT" git -C "$WTP" "$@" # GUARD:wtcwd
}

# push_once <git push args...> -- bounded; sets PUSH_RC / PUSH_CLASS
PUSH_RC=0; PUSH_CLASS=""
WTP=""; NET_OUT="/dev/null"; NET_TIMEOUT=60
push_once() {
    : >"$EF"
    NET_OUT=/dev/null NET_TIMEOUT="$PUSH_TIMEOUT" git_net "$@"
    PUSH_RC=$?
    lock_touch
    PUSH_CLASS=""
    [ "$PUSH_RC" -eq 0 ] || PUSH_CLASS=$(classify "$PUSH_RC" "$EF")
}

# ls_remote_tip <branch> -- LS_RC, LS_CLASS, LS_X (the remote tip, empty when absent)
LS_RC=0; LS_CLASS=""; LS_X=""
ls_remote_tip() {
    : >"$LSF"; : >"$EF"
    NET_OUT="$LSF" NET_TIMEOUT="$TIMEOUT" git_net ls-remote "$REMOTE" "refs/heads/$1"
    LS_RC=$?
    lock_touch
    LS_CLASS=""; LS_X=""
    if [ "$LS_RC" -ne 0 ]; then
        LS_CLASS=$(classify "$LS_RC" "$EF")
        [ "$LS_CLASS" = "diverged" ] && LS_CLASS=other
    else
        LS_X=$(awk -v r="refs/heads/$1" '$2 == r { print $1; exit }' "$LSF")
    fi
}

# record_failure <recfile> <branch> <sha> <class> <rc> <push|ls> -- R_* hold the loaded record.
# Network failures, and timeouts of anything but a push that runs a pre-push hook, are
# transient: capped exponential back-off (2x, then 4x the interval), never stalled.
# Every other class stalls on the third consecutive failure on one tip.
record_failure() {
    local rf="$1" b="$2" sha="$3" cls="$4" t n=0 m transient=0
    t=$(now)
    [ -n "$R_FIRST_FAIL_AT" ] || R_FIRST_FAIL_AT="$t"
    R_FAIL_CLASS="$cls"; R_FAIL_AT="$t"
    case "$cls" in
        network) transient=1 ;;
        timeout) { [ "$6" = push ] && [ "$HP" -eq 1 ]; } || transient=1 ;;
    esac
    if [ "$cls" = "diverged" ]; then
        R_STATE=diverged; R_DIV_SHA="$sha"; R_FAIL_N=""; R_FAIL_SHA=""; R_NEXT_TRY=""
    else
        if [ "$R_FAIL_SHA" = "$sha" ] && is_num "$R_FAIL_N"; then n=$((R_FAIL_N + 1)); else n=1; fi
        [ "$n" -le 1000 ] || n=1000
        R_FAIL_SHA="$sha"; R_FAIL_N="$n"
        if [ "$n" -ge 3 ] && [ "$transient" -eq 0 ]; then
            # the third failure on one tip: wait for the tip to change, like diverged
            R_STATE=stalled; R_DIV_SHA="$sha"; R_NEXT_TRY=""
        else
            R_STATE=failed; R_DIV_SHA=""
            if [ "$n" -ge 2 ]; then m=4; else m=2; fi
            R_NEXT_TRY=$((t + INTERVAL * m))
        fi
    fi
    rec_save "$rf" || log_line "record write failed for $b"
    log_line "push failed $b class=$cls n=$n rc=$5"
}

# baseline_all -- the first tick: the tip of EVERY local branch is recorded as its
# baseline (nothing is pushed), so a branch that is not in a worktree today and is
# checked out tomorrow publishes nothing until it gets a new commit.
baseline_all() {
    local bf="$SD/heads.tmp.$$" ref sha b rf
    g for-each-ref --format='%(refname) %(objectname)' refs/heads/ >"$bf" 2>/dev/null # GUARD:baselineall
    awk '{print $2}' "$bf" | sort -u >"$SD/baseline.shas.tmp.$$" 2>/dev/null \
        && mv "$SD/baseline.shas.tmp.$$" "$SD/baseline.shas" 2>/dev/null
    while read -r ref sha; do
        b="${ref#refs/heads/}"
        [ -n "$b" ] && [ -n "$sha" ] || continue
        rf=$(rec_file "$b")
        [ -f "$rf" ] && continue
        rec_load "$rf"
        R_BRANCH="$b"; R_STATE=baseline; R_BASE_SHA="$sha"
        rec_save "$rf"
    done <"$bf"
    rm -f "$bf"
    log_line "baseline of every local branch recorded"
}

# baseline_covered <sha> -- is sha equal to, or an ancestor of, a baseline tip?
baseline_covered() {
    local bs f="$SD/baseline.shas"
    [ -f "$f" ] || return 1
    while read -r bs; do
        [ -n "$bs" ] || continue
        [ "$bs" = "$1" ] && return 0
        g merge-base --is-ancestor "$1" "$bs" 2>/dev/null && return 0
    done <"$f"
    return 1
}

# push_branch <branch> <sha> <recfile> <retry 0|1> -- the one per-branch push, shared by
# the timer's pass and by `final`. The caller holds the lock, has loaded the record
# (rec_load) and set WTP, EF and LSF. Leaves PUSH_RC / PUSH_CLASS and PB_RESULT
# (pushed | not-adopted | failed) behind. FINAL_LIFT=1 (set by `final` for a branch the
# user named) lifts only the not-adopted hold: the push is still plain, so a remote tip
# this clone never had is reported as diverged, never overwritten.
FINAL_LIFT=0
PB_RESULT=""
push_branch() {
    local b="$1" sha="$2" rf="$3" retry="$4" t lease plain x
    PB_RESULT=failed; PUSH_RC=1; PUSH_CLASS=other
    [ "$retry" -eq 1 ] || TICK_CHANGED=1 # a retry of a failed tip is not activity
    hook_present "$WTP"
    lock_bound $(( 2 * PUSH_TIMEOUT + 60 )) # a pre-push hook may legitimately run for hookTimeoutSeconds
    if [ -z "$R_SHA" ]; then
        # never pushed by this script: a name that already exists on the remote
        # is somebody's branch, not adopted (unless this clone created it and
        # its owner pushed it first: a fast-forward adoption)
        ls_remote_tip "$b"
        if [ "$LS_RC" -ne 0 ]; then
            PUSH_RC=$LS_RC; PUSH_CLASS=$LS_CLASS
            record_failure "$rf" "$b" "$sha" "$LS_CLASS" "$LS_RC" ls
            return 0
        fi
        if [ -n "$LS_X" ] && ! adoptable "$b" "$LS_X" && [ "$FINAL_LIFT" -ne 1 ]; then # GUARD:adopt
            R_STATE=not-adopted; R_DIV_SHA="$sha"; R_FAIL_CLASS=""; R_FAIL_AT=""
            R_FAIL_N=""; R_FAIL_SHA=""; R_NEXT_TRY=""
            rec_save "$rf" || log_line "record write failed for $b"
            log_line "not adopted $b: the name exists on '$REMOTE' and was never pushed by this script"
            PB_RESULT=not-adopted; PUSH_CLASS=not-adopted
            return 0
        fi
    fi
    plain="" # GUARD:plain
    set -- push --no-follow-tags --recurse-submodules=no
    [ "$NOVERIFY" = "true" ] && set -- "$@" --no-verify
    [ -n "$plain" ] && set -- "$@" "$plain"
    set -- "$@" "$REMOTE" "$sha:refs/heads/$b"
    push_once "$@"
    if [ "$PUSH_RC" -ne 0 ] && [ "$PUSH_CLASS" = "diverged" ]; then
        # refused as non-fast-forward: replace the remote tip only when it is
        # exactly the tip this script itself last pushed for the branch
        ls_remote_tip "$b"
        if [ "$LS_RC" -ne 0 ]; then
            PUSH_RC=$LS_RC; PUSH_CLASS=$LS_CLASS
            [ "$PUSH_CLASS" = timeout ] && HP=0 # the ls-remote ran no hook
        elif [ -n "$LS_X" ] && [ -n "$R_SHA" ] && [ "$LS_X" = "$R_SHA" ] && reflog_has "$b" "$R_SHA"; then # GUARD:ownsha
            lease="--force-with-lease=refs/heads/$b:$LS_X" # GUARD:lease
            set -- push --no-follow-tags --recurse-submodules=no
            [ "$NOVERIFY" = "true" ] && set -- "$@" --no-verify
            set -- "$@" "$lease" "$REMOTE" "$sha:refs/heads/$b"
            x="$LS_X"
            push_once "$@"
            [ "$PUSH_RC" -eq 0 ] && log_line "replaced $x with $sha on $b"
        fi
    fi
    t=$(now)
    if [ "$PUSH_RC" -eq 0 ]; then
        R_SHA="$sha"; R_PUSHED_AT="$t"; R_STATE=ok; R_FAIL_CLASS=""; R_FAIL_AT=""
        R_FIRST_FAIL_AT=""; R_DIV_SHA=""; R_BASE_SHA=""; R_FAIL_N=""; R_FAIL_SHA=""; R_NEXT_TRY=""
        rec_save "$rf" || log_line "record write failed for $b"
        log_line "pushed $b $sha"
        TICK_CHANGED=1
        PB_RESULT=pushed
    else
        record_failure "$rf" "$b" "$sha" "$PUSH_CLASS" "$PUSH_RC" push
    fi
    return 0
}

EF=""; LSF=""
tick_pass() {
    local list b sha rf t retry base_mode
    TICK_CHANGED=0
    resolve_remote || { log_line "skip: $NOREMOTE_WHY"; return 0; }
    base_mode=0
    [ -f "$SD/baselined" ] || base_mode=1
    # fail closed: a baselined clone whose baseline set is gone is baselined afresh
    # (every branch without a record gets one and publishes nothing on this pass)
    if [ "$base_mode" -eq 1 ] || [ ! -f "$SD/baseline.shas" ]; then baseline_all; fi
    list="$SD/eligible.tmp.$$"
    if ! list_eligible "$list"; then log_line "skip: no worktrees listed"; rm -f "$list"; return 0; fi
    EF="$SD/err.tmp.$$"; LSF="$SD/ls.tmp.$$"
    while IFS="	" read -r b sha WTP; do
        [ -n "$b" ] || continue
        rf=$(rec_file "$b")
        rec_load "$rf"
        R_BRANCH="$b"
        lock_touch
        t=$(now)
        if [ "$base_mode" -eq 1 ] && [ -z "$R_STATE" ]; then
            # first tick for this clone: remember where the branch is, push nothing
            R_STATE=baseline; R_BASE_SHA="$sha"
            rec_save "$rf" && log_line "baseline $b $sha"
            continue
        fi
        retry=0
        case "$R_STATE" in
            diverged|stalled|not-adopted|baseline-only) [ "$R_DIV_SHA" = "$sha" ] && continue ;;
            ok) [ "$R_SHA" = "$sha" ] && continue ;;
            baseline) [ "$R_BASE_SHA" = "$sha" ] && continue ;;
            failed)
                if [ "$R_FAIL_SHA" = "$sha" ]; then
                    retry=1
                    is_num "$R_NEXT_TRY" && [ "$t" -lt "$R_NEXT_TRY" ] && continue
                fi
                ;;
        esac
        if [ -z "$R_SHA" ] && baseline_covered "$sha"; then # GUARD:baselinecov
            # a new name on work that predates the timer: nothing of its own to push yet
            R_STATE=baseline-only; R_DIV_SHA="$sha"; R_FAIL_CLASS=""; R_FAIL_AT=""
            R_FAIL_N=""; R_FAIL_SHA=""; R_NEXT_TRY=""
            rec_save "$rf" || log_line "record write failed for $b"
            log_line "baseline-only $b $sha"
            continue
        fi
        push_branch "$b" "$sha" "$rf" "$retry"
    done <"$list"
    [ "$base_mode" -eq 1 ] && : >"$SD/baselined" 2>/dev/null
    rm -f "$list" "$EF" "$LSF"
    return 0
}

cmd_tick() {
    resolve_gcd || return 0
    load_config
    [ "$INTERVAL" -gt 0 ] || return 0
    setup_state || die "cannot create state directory under $GCD/maxine-agents"
    take_lock || return 0
    trap 'drop_lock' EXIT
    tick_pass
    drop_lock
    trap - EXIT
    return 0
}

# --- loop --------------------------------------------------------------------------
loop_alive() {
    local rf="$SD/loop.pid" pid="" i=0 cmd
    [ -f "$rf" ] || return 1
    while [ $i -lt 5 ]; do
        pid=$(head -1 "$rf" 2>/dev/null || true)
        [ -n "$pid" ] && break
        sleep 0.1; i=$((i + 1))
    done
    pid_alive "$pid" || return 1
    cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
    # this clone's loop only: the command line carries the physical git common dir
    case "$cmd" in *"branch-push.sh loop $GCD"|*"branch-push.sh loop $GCD "*) return 0 ;; esac
    return 1
}

loop_release() {
    [ "$(head -1 "$SD/loop.pid" 2>/dev/null)" = "$$" ] && rm -f "$SD/loop.pid" "$SD/loop.script"
    drop_lock
}

# self_stamp -- the cksum of this script file: a loop started from another version
# of it must not live on beside (or instead of) the new one.
self_stamp() { cksum <"$_bp_self" 2>/dev/null | awk '{print $1}'; }

# loop_current -- a live loop that runs THIS script, unchanged since it started
loop_current() {
    local i=0
    loop_alive || return 1
    # a loop writes its record right after claiming loop.pid: give a fresh one a moment
    while [ ! -s "$SD/loop.script" ] && [ $i -lt 10 ]; do sleep 0.05; i=$((i + 1)); done
    [ "$(sed -n 1p "$SD/loop.script" 2>/dev/null)" = "$_bp_self" ] || return 1
    [ "$(sed -n 2p "$SD/loop.script" 2>/dev/null)" = "$(self_stamp)" ]
}

cmd_loop() {
    resolve_gcd || exit 0
    cd "$GCD" 2>/dev/null || exit 1
    reload_config
    devloop_enabled || exit 0
    [ "$INTERVAL" -gt 0 ] || exit 0
    setup_state || exit 1
    if loop_alive && [ "$(head -1 "$SD/loop.pid" 2>/dev/null)" != "$$" ]; then exit 0; fi
    rm -f "$SD/loop.pid"
    ( set -C; printf '%s\n' "$$" >"$SD/loop.pid" ) 2>/dev/null || exit 0
    trap 'loop_release' EXIT
    trap 'exit 0' TERM INT HUP
    local idle_s last_change n stamp
    stamp=$(self_stamp)
    printf '%s\n%s\n' "$_bp_self" "$stamp" >"$SD/loop.script" 2>/dev/null
    last_change=$(now)
    while :; do
        # every pass re-reads the config: the off switches and the protected
        # branches / remote are the repo's current ones, not those of the start
        reload_config
        devloop_enabled || exit 0
        [ "$INTERVAL" -gt 0 ] || exit 0
        [ "$(head -1 "$SD/loop.pid" 2>/dev/null)" = "$$" ] || exit 0
        # a plugin update replaced this script: stop running the old code
        [ -f "$_bp_self" ] && [ "$(self_stamp)" = "$stamp" ] || exit 0
        if is_num "${BRANCH_PUSH_IDLE_EXIT_SECONDS:-}"; then idle_s=$(num10 "$BRANCH_PUSH_IDLE_EXIT_SECONDS"); else idle_s=$((IDLE_MIN * 60)); fi
        TICK_CHANGED=0
        if take_lock; then
            tick_pass
            drop_lock
        fi
        [ "$TICK_CHANGED" -eq 1 ] && last_change=$(now)
        if [ "$idle_s" -gt 0 ] && [ $(( $(now) - last_change )) -ge "$idle_s" ]; then exit 0; fi
        n=0
        while [ "$n" -lt "$INTERVAL" ]; do
            # the record is gone (clone removed, or a person cleared it): stop now
            [ -f "$SD/loop.pid" ] || exit 0
            sleep 1; n=$((n + 1))
        done
    done
}

cmd_ensure() {
    resolve_gcd || return 0
    load_config
    [ "$INTERVAL" -gt 0 ] || return 0
    setup_state || die "cannot create state directory under $GCD/maxine-agents"
    loop_current && return 0
    local old i=0 cur
    if loop_alive; then
        # a loop of another script (an older plugin version): replace it
        old=$(head -1 "$SD/loop.pid" 2>/dev/null || true)
        # TERM only: a loop in the middle of a push finishes it (every push is bounded
        # by its own timeout) and exits; the tick lock keeps the new loop's passes off
        # the same branch meanwhile. A hook must not block, so wait only briefly.
        kill "$old" 2>/dev/null
        # from a hook (BRANCH_PUSH_HOOK) do not wait at all: SessionStart must stay fast
        if [ -z "${BRANCH_PUSH_HOOK:-}" ]; then
            while [ $i -lt 100 ] && pid_alive "$old"; do sleep 0.05; i=$((i + 1)); done
        fi
        rm -f "$SD/loop.pid" "$SD/loop.script"
        i=0
    fi
    old=$(head -1 "$SD/loop.pid" 2>/dev/null || true)
    export BRANCH_PUSH_GCD="$GCD"
    # the loop re-reads the config itself: it must not inherit this process's cache
    unset _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_JSON _MAXINE_AGENTS_CFG_EXISTS _MAXINE_AGENTS_ROOT_CACHE # GUARD:cfgstrip
    # a hook/git environment must not point the loop at another repository
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
    perl -e '
        use POSIX qw(setsid);
        my $p = fork();
        exit 0 if $p;
        setsid();
        open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null");
        chdir shift @ARGV;
        POSIX::close($_) for 3 .. 1023;
        exec @ARGV; exit 127;
    ' "$GCD" /bin/bash "$_bp_self" loop "$GCD" </dev/null >/dev/null 2>&1
    # wait (bounded) for the new loop to claim the record
    while [ $i -lt 60 ]; do
        cur=$(head -1 "$SD/loop.pid" 2>/dev/null || true)
        if [ -n "$cur" ] && [ "$cur" != "$old" ] && pid_alive "$cur"; then return 0; fi
        sleep 0.05; i=$((i + 1))
    done
    return 0
}

# --- status / check -------------------------------------------------------------------
fmt_age() { # seconds
    local s="$1"
    if [ "$s" -lt 120 ]; then printf '%ss' "$s"; elif [ "$s" -lt 7200 ]; then printf '%sm' $((s / 60)); else printf '%sh' $((s / 3600)); fi
}

cmd_status() {
    resolve_gcd || die "not inside a git repository"
    load_config
    if [ "$INTERVAL" -eq 0 ]; then echo "branch-push: off (branchPush.intervalSeconds is 0)"; return 0; fi
    setup_state || die "cannot create state directory under $GCD/maxine-agents"
    if loop_alive; then echo "loop: running (pid $(head -1 "$SD/loop.pid"))"; else echo "loop: not running"; fi
    if ! resolve_remote; then echo "branch-push: nothing to do -- $NOREMOTE_WHY"; return 0; fi
    local list b sha rf why
    list="$SD/eligible.tmp.$$"
    IGNORED_FILE="$SD/ignored.tmp.$$"
    list_eligible "$list" || echo "branch-push: no worktrees listed"
    while IFS="	" read -r b sha _; do
        [ -n "$b" ] || continue
        rf=$(rec_file "$b")
        rec_load "$rf"
        printf '%s tip=%s pushed=%s at=%s state=%s fail=%s\n' "$b" "$(printf '%.9s' "$sha")" \
            "$(printf '%.9s' "$R_SHA")" "$R_PUSHED_AT" "$R_STATE" "$R_FAIL_CLASS@$R_FAIL_AT"
    done <"$list"
    while IFS="	" read -r b sha why; do
        [ -n "$b" ] && echo "$b tip=$(printf '%.9s' "$sha") ignored: $why"
    done <"$IGNORED_FILE"
    rm -f "$list" "$IGNORED_FILE"
}

# na_ahead <branch> <sha> -- rc 0 when a not-adopted branch holds commits its remote
# tracking ref lacks (or there is no tracking ref to say otherwise)
na_ahead() {
    local tr="refs/remotes/$REMOTE/$1"
    g show-ref --verify -q "$tr" 2>/dev/null || return 0
    ! g merge-base --is-ancestor "$2" "$tr" 2>/dev/null
}

# cmd_check -- silent exit 0 when nothing eligible has sat unpushed past twice the interval; else one line per
# stale branch (max five) and exit 1.
cmd_check() {
    resolve_gcd || return 0
    load_config
    [ "$INTERVAL" -gt 0 ] || return 0
    if ! setup_state; then echo "branch-push: cannot write state under $GCD/maxine-agents (feature cannot run)"; return 1; fi
    if ! resolve_remote; then
        if [ "$NODEFAULT" -eq 1 ]; then echo "branch-push: $NOREMOTE_WHY"; return 1; fi
        return 0
    fi
    local list b sha rf ct age limit shown=0 stale=0 why t
    list="$SD/eligible.tmp.$$"
    list_eligible "$list" || { rm -f "$list"; return 0; }
    t=$(now); limit=$((INTERVAL * 2))
    while IFS="	" read -r b sha _; do
        [ -n "$b" ] || continue
        rf=$(rec_file "$b")
        rec_load "$rf"
        case "$R_STATE" in
            ok) [ "$R_SHA" = "$sha" ] && continue ;;
            baseline) [ "$R_BASE_SHA" = "$sha" ] && continue ;; # work that predates the timer
            baseline-only) [ "$R_DIV_SHA" = "$sha" ] && continue ;;
            not-adopted) [ "$R_DIV_SHA" = "$sha" ] && ! na_ahead "$b" "$sha" && continue ;; # somebody's branch: said only while it is ahead
        esac
        ct=$(g log -1 --format=%ct "$sha" 2>/dev/null || echo "$t")
        is_num "$ct" || ct="$t"
        age=$((t - ct)); [ "$age" -ge 0 ] || age=0
        [ "$age" -gt "$limit" ] || continue
        stale=$((stale + 1))
        if [ "$shown" -lt 5 ]; then
            why="no push attempted"
            case "$R_STATE" in
                ''|baseline) ;;
                ok) why="new commits since the last push" ;;
                not-adopted) why="not-adopted: the branch exists on '$REMOTE' and was not created by the timer; push it yourself" ;;
                *) why="$R_STATE: $R_FAIL_CLASS" ;;
            esac
            echo "branch-push: $b tip $(printf '%.9s' "$sha") unpushed for $(fmt_age "$age") ($why)"
            shown=$((shown + 1))
        fi
    done <"$list"
    rm -f "$list"
    [ "$stale" -eq 0 ]
}

# --- unpushed / final --------------------------------------------------------------------
# unpushed_count <sha> -- commits of <sha> that no remote-tracking ref of $REMOTE holds
# (what the last push or fetch left behind; no network).
unpushed_count() {
    local n
    n=$(g rev-list --count "$1" --not --remotes="$REMOTE" 2>/dev/null) || n=0
    is_num "$n" || n=0
    printf '%s' "$n"
}

# worktree_of <branch> -- the worktree that has it checked out, else the main worktree
worktree_of() {
    local out p="" first="" line
    out=$(g worktree list --porcelain 2>/dev/null) || return 1
    while IFS= read -r line; do
        case "$line" in
            "worktree "*) p="${line#worktree }"; [ -n "$first" ] || first="$p" ;;
            "branch refs/heads/$1") printf '%s' "$p"; return 0 ;;
        esac
    done <<EOF
$out
EOF
    printf '%s' "$first"
}

# baseline_held <sha> -- R_* loaded: is this tip work that predates the timer (not
# something the session made)? Same reading as the tick's two baseline holds.
baseline_held() {
    case "$R_STATE" in
        baseline) [ "$R_BASE_SHA" = "$1" ] && return 0 ;;
        baseline-only) [ "$R_DIV_SHA" = "$1" ] && return 0 ;;
    esac
    [ -z "$R_SHA" ] && baseline_covered "$1" && return 0
    return 1
}

# timer_published <sha> -- R_* loaded: is this exact tip one the timer itself already pushed
# (record state ok at this sha)? Then it is published for good: if no remote-tracking ref
# holds it any more, the remote deleted the branch (a squash merge) and it is never pushed
# back or listed as unpushed.
timer_published() {
    [ "$R_STATE" = ok ] && [ -n "$R_SHA" ] && [ "$R_SHA" = "$1" ]
}

# remote_deleted_unmerged <sha> -- a timer-published tip with no remote-tracking ref: was the
# remote branch deleted WITHOUT the work reaching the remote default branch (a prune, a manual
# delete)? True when the tip is not an ancestor of refs/remotes/<remote>/<default>. A squash
# merge also reads true (its commits are not ancestors); that is only a non-blocking notice.
remote_deleted_unmerged() {
    [ -n "$DEFAULT" ] || return 0
    g merge-base --is-ancestor "$1" "refs/remotes/$REMOTE/$DEFAULT" 2>/dev/null && return 1
    return 0
}

# unpushed -- one line per worktree branch holding commits no remote-tracking ref has:
#   unpushed: <branch> +<n>       (the Stop hook lists these, and blocks on them in pull-mode)
#   local-only: <branch> +<n>     (branchPush.localOnly: named, never counted as a problem)
# No network. Silent until the clone has a baseline (work that predates the timer cannot
# be told from the session's own). rc 1 when an `unpushed:` line was printed.
cmd_unpushed() {
    resolve_gcd || return 0
    load_config
    setup_state || return 0
    [ -f "$SD/baselined" ] && [ -f "$SD/baseline.shas" ] || return 0
    resolve_remote || return 0
    local list b sha why n me found=0
    list="$SD/eligible.tmp.$$"
    IGNORED_FILE="$SD/ignored.tmp.$$"
    me=$(devloop_session_identity 2>/dev/null) || me=""
    list_eligible "$list" || { rm -f "$list" "$IGNORED_FILE"; return 0; }
    while IFS="	" read -r b sha _; do
        [ -n "$b" ] || continue
        rec_load "$(rec_file "$b")"
        baseline_held "$sha" && continue
        n=$(unpushed_count "$sha")
        [ "$n" -gt 0 ] || continue
        if timer_published "$sha"; then
            # the timer pushed this very tip; a missing tracking ref means the remote deleted
            # it. Never pushed back and never blocking, but when the tip never reached the
            # default branch its commits may exist only here: say so.
            remote_deleted_unmerged "$sha" && echo "remote-deleted: $b +$n"
            continue
        fi
        if [ -n "$me" ] && [ -n "$R_OTHER_SHA" ] && [ "$R_OTHER_SHA" = "$sha" ] && [ "$R_OTHER_FOR" = "$me" ]; then # GUARD:otherfor
            # THIS session's `final` found this very tip to be another session's lane
            # (the record names who decided it): not this session's to publish, so not a
            # blocking `unpushed:` line (the Stop hook would
            # otherwise send the session back to a `final` that has nothing left to do)
            echo "other-lane: $b +$n card ${R_OTHER_BY%% *} is claimed by ${R_OTHER_BY#* }"
            continue
        fi
        echo "unpushed: $b +$n"
        found=1
    done <"$list"
    while IFS="	" read -r b sha why; do
        case "$why" in local-only*) ;; *) continue ;; esac
        n=$(unpushed_count "$sha")
        [ "$n" -gt 0 ] && echo "local-only: $b +$n"
    done <"$IGNORED_FILE"
    rm -f "$list" "$IGNORED_FILE"
    [ "$found" -eq 0 ]
}

# final_links <branch> -- " url=<tree> compare=<compare>" for the push remote's web
# address (nothing when the remote is not a recognisable host/owner/repo URL)
final_links() {
    local slug u c
    slug=$(devloop_origin_slug_parse "$(g config --get "remote.$REMOTE.url" 2>/dev/null)" 2>/dev/null) || return 0
    u=$(devloop_origin_branch_url "$slug" "$1") || return 0
    printf ' url=%s' "$u"
    c=$(devloop_origin_compare_url "$slug" "$DEFAULT" "$1") && printf ' compare=%s' "$c"
}

# A swept branch (not named) that is another session's lane does not refuse this
# session's handoff. Demoting a refusal is the dangerous direction (this session's own work
# would read as safe while it exists only locally), so it takes POSITIVE evidence, all of:
#   - the branch belongs to a claimed card: the id is a whole token of the branch name
#     (`lane/<id>-x`, case-insensitive) or the clone's swarm journal
#     (<gcd>/maxine-agents/swarm/lanes/<card>.json) records the branch for it; only card ids count
#     -- one of the repo's `cardPrefixes` then digits -- never a reserved word such as `fix`,
#     `158` or `v2`;
#   - the holder is another session OF THIS MACHINE TOKEN (`<machine token>/agent/<sid>`, the
#     only kind that can own a lane in this clone) whose sid is neither this session's nor
#     the clone's persisted nonce (an env override that came and went is still us); a holder
#     of another machine token is a reclaim or a drifted name, so the branch stays ours;
#   - the branch was created at or after that claim was first made (its reflog's first entry
#     vs the claim's `[since:]`, which heartbeat carries forward, else its `at`): a branch
#     older than the claim predates it -- this session's lane whose card was reclaimed;
#   - the claim is live: its latest `at` is inside its lease (a dead session's claim proves
#     nothing -- this session may have taken its lane over under a fresh id), and its times
#     are well-formed;
#   - this session has an explicit id (MAXINE_AGENTS_SESSION_ID, the harness's CLAUDE_CODE_SESSION_ID
#     or CLAUDE_SESSION_ID): under the
#     clone's shared nonce it cannot tell itself from another session of the clone, nor from
#     the id it claimed under when an override came and went, so nothing is demoted;
#   - it is not the branch checked out where `final` runs.
# Sessions are told apart by lib/session-id.sh: two Claude Code conversations in one clone
# carry two harness ids (CLAUDE_CODE_SESSION_ID); a session run with no id at all
# uses the clone's shared nonce and demotes nothing.
# Any card this session holds wins. Claims are read once per run (claim-card.sh list,
# bounded by timeoutSeconds); none readable means nothing is demoted.
CLAIMS_LOADED=0; CLAIMS=""
# devloop-config-key: cardPrefixes
load_claims() {
    local out="$SD/claims.tmp.$$" err="$SD/claims-err.tmp.$$" plist line id holder at since lease ts nowe ae
    [ "$CLAIMS_LOADED" -eq 1 ] && return 0
    CLAIMS_LOADED=1
    lock_touch
    run_bounded "$TIMEOUT" "$err" "$out" "$_bp_self_dir/claim-card.sh" list || { rm -f "$out" "$err"; return 0; }
    plist=" $(devloop_config cardPrefixes '["FIX"]' 2>/dev/null | grep -o '"[^"]*"' | tr -d '"' | tr '\n' ' ') "
    nowe=$(now)
    while IFS= read -r line; do
        id=$(printf '%s' "$line" | sed -n 's/^\([A-Za-z][A-Za-z]*[0-9][0-9]*\): claim .*/\1/p')
        [ -n "$id" ] || continue
        case "$plist" in *" ${id%%[0-9]*} "*) ;; *) continue ;; esac # a card id, not a reserved word
        holder=$(printf '%s' "$line" | sed -n 's/^[^ ]* claim [^ ]* by \([^ ]*\) at .*/\1/p')
        at=$(printf '%s' "$line" | sed -n 's/^[^ ]* claim [^ ]* by [^ ]* at \([^ ]*\) .*/\1/p')
        lease=$(printf '%s' "$line" | sed -n 's/.*(lease \([0-9][0-9]*\)h).*/\1/p')
        since=$(printf '%s' "$line" | sed -n 's/.*\[since:\([^]]*\)\].*/\1/p')
        ts="${since:-$at}"
        # a malformed time is no evidence: drop the claim (nothing is demoted for it)
        is_iso "$ts" && is_iso "$at" && is_num "$lease" && [ -n "$holder" ] || continue # GUARD:liveclaim
        # a claim past its lease is a dead session's: its lane may be the one THIS session
        # took over (a resumed crash under a fresh id), so it proves nothing either
        ae=$(claim_epoch "$at")
        [ "$ae" -gt 0 ] && [ $((nowe - ae)) -le $((10#$lease * 3600)) ] || continue # GUARD:liveclaim
        CLAIMS="$CLAIMS$id $holder $ts
"
    done <"$out"
    rm -f "$out" "$err"
}
# is_iso <ts> -- rc 0 for a claim time of the YYYY-MM-DDTHH:MM:SSZ shape claim-card.sh writes
is_iso() {
    case "${1:-}" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) return 0 ;;
    esac
    return 1
}
# claim_epoch <ISO8601Z> -- epoch seconds, 0 when unparseable (BSD date first, then GNU)
claim_epoch() {
    TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null \
        || date -u -d "$1" +%s 2>/dev/null \
        || echo 0
}
# branch_created <branch> -- epoch of the branch's first reflog entry, empty when unknown
branch_created() {
    g reflog show --date=unix --format=%gd "refs/heads/$1" -- 2>/dev/null | tail -n 1 \
        | sed -n 's/.*@{\([0-9][0-9]*\)}$/\1/p'
}
# branch_names_card <branch> <card-id> -- rc 0 when the id is a whole token of the name
branch_names_card() {
    local b i
    b=$(printf '%s' "$1" | tr 'A-Z' 'a-z'); i=$(printf '%s' "$2" | tr 'A-Z' 'a-z')
    [ -n "$i" ] || return 1
    case "$b" in
        "$i"|"$i"[!a-z0-9]*|*[!a-z0-9]"$i"|*[!a-z0-9]"$i"[!a-z0-9]*) return 0 ;;
    esac
    return 1
}
# journal_card_of <branch> -- the cards the swarm journal records this branch for
journal_card_of() {
    local f line c br
    for f in "$GCD"/maxine-agents/swarm/lanes/*.json; do
        [ -f "$f" ] || continue
        line=$(head -1 "$f" 2>/dev/null)
        br=$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"branch": *"\([^"]*\)".*/\1/p')
        [ "$br" = "$1" ] || continue
        c=$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"card": *"\([^"]*\)".*/\1/p')
        [ -n "$c" ] && printf '%s\n' "$c"
    done
}
# other_lane_holder <branch> -- prints "<card> <holder>" and rc 0 when the branch is another
# session's lane (above); rc 1 otherwise.
other_lane_holder() {
    local b="$1" id holder ts host user sid nonce jc cur created ce hit=""
    devloop_session_id_explicit || return 1 # GUARD:envid
    load_claims
    [ -n "$CLAIMS" ] || return 1
    cur=$(git symbolic-ref -q --short HEAD 2>/dev/null)
    [ "$cur" = "$b" ] && return 1 # GUARD:curbranch
    host=$(devloop_machine_token 2>/dev/null) || return 1; user=agent; sid=$(devloop_session_id)
    nonce=$(head -1 "$GCD/maxine-agents/session-nonce" 2>/dev/null | tr -cd 'A-Za-z0-9._-')
    created=$(branch_created "$b")
    jc=$(journal_card_of "$b")
    while read -r id holder ts; do
        [ -n "$id" ] || continue
        if ! branch_names_card "$b" "$id" && ! printf '%s\n' "$jc" | grep -qxF -- "$id"; then continue; fi
        case "$holder" in
            "$host/$user"|"$host/$user/$sid") return 1 ;; # GUARD:ownlane
            "$host/$user/"*) ;;
            *) return 1 ;; # GUARD:otherhost: a reclaim or a drifted machine token
        esac
        [ -n "$nonce" ] && [ "$holder" = "$host/$user/$nonce" ] && return 1 # GUARD:noncesid
        # GUARD:createdafter: a branch older than the claim is not that claim's lane
        ce=$(claim_epoch "$ts")
        if [ -z "$created" ] || [ "$ce" -eq 0 ] || [ "$created" -lt "$ce" ]; then return 1; fi
        [ -n "$hit" ] || hit="$id $holder"
    done <<EOF
$CLAIMS
EOF
    [ -n "$hit" ] || return 1
    printf '%s\n' "$hit"
}

FINAL_NAMED=1; FINAL_SHA=""
final_refuse() { # branch n reason -- inside final_one, `rf` is that branch's record file
    local who
    if [ "$FINAL_NAMED" -eq 0 ] && who=$(other_lane_holder "$1"); then
        echo "other-lane: $1 +$2 unpushed commit(s) not published: $3; card ${who%% *} is claimed by ${who#* }, another session's lane, so it does not block this one (if that session is gone and this one carries its work on, \`claim-card.sh adopt ${who%% *}\` makes the lane this session's)"
        # remembered for `unpushed` (the Stop hook's list), for this tip only
        # (the record is the clone's; the demotion is the WRITER's view, so it names the writer)
        if [ -n "${rf:-}" ]; then R_OTHER_SHA="$FINAL_SHA"; R_OTHER_BY="$who"; R_OTHER_FOR="$(devloop_session_identity 2>/dev/null)"; rec_save "$rf" || true; fi
        return 0
    fi
    echo "refused: $1 +$2 unpushed commit(s): $3; the commits stay on the local branch"
    FINAL_RC=1
    if [ -n "${rf:-}" ] && [ -n "${R_OTHER_SHA:-}" ]; then R_OTHER_SHA=""; R_OTHER_BY=""; R_OTHER_FOR=""; rec_save "$rf" || true; fi
}

# final_one <branch> <sha> <named 0|1> -- ensure one branch's tip is on the remote, pushing
# it through push_branch (plain push, never forced) when it is not.
FINAL_RC=0
final_one() {
    local b="$1" sha="$2" named="$3" n rf reason created
    FINAL_NAMED="$named"; FINAL_SHA="$sha"
    rf=$(rec_file "$b")
    rec_load "$rf"; R_BRANCH="$b"
    n=$(unpushed_count "$sha")
    if [ "$n" -gt 0 ] && timer_published "$sha"; then # GUARD:timerpublished
        # the timer pushed this very tip. Whatever the remote did since (a squash merge
        # deleting the branch) is not ours to undo: nothing is pushed, and no remote branch
        # link is claimed (the line is not an `ok:` one, so a note does not list it). A tip
        # that never reached the remote default branch (a prune, a manual delete) may exist
        # only on this disk: `remote-deleted:` says so, for a named branch and a sweep alike.
        if remote_deleted_unmerged "$sha"; then
            echo "remote-deleted: $b $(printf '%.9s' "$sha") +$n was pushed by the timer, but '$REMOTE/$b' was deleted without reaching '$DEFAULT'; not pushed again, the commits may exist only locally"
        elif [ "$named" -eq 1 ]; then
            echo "published: $b $(printf '%.9s' "$sha") was pushed by the timer; nothing pushed again (a missing '$REMOTE/$b' means the remote deleted it)"
        fi
        return 0
    fi
    if [ "$n" -eq 0 ]; then
        # a swept branch that is already published is not news. A NAMED branch must also
        # exist on the remote under its own name (a handoff links it), unless it is one
        # that is never pushed from here anyway and its commits are all there.
        if [ "$named" -eq 0 ]; then return 0; fi
        # the timer pushed this very tip and the remote branch is gone: merged
        # (fast-forward / merge commit, so nothing is left unpushed) and deleted.
        # Re-creating it is not ours to do either.
        if timer_published "$sha" && ! g show-ref --verify -q "refs/remotes/$REMOTE/$b" 2>/dev/null; then # GUARD:timerpublishedmerged
            echo "published: $b $(printf '%.9s' "$sha") was pushed by the timer and nothing is left unpushed; '$REMOTE/$b' was deleted, nothing pushed again"
            return 0
        fi
        if is_protected "$b" || [ "$b" = "$DEFAULT" ] \
            || { g show-ref --verify -q "refs/remotes/$REMOTE/$b" 2>/dev/null \
                && g merge-base --is-ancestor "$sha" "refs/remotes/$REMOTE/$b" 2>/dev/null; }; then
            echo "ok: $b $(printf '%.9s' "$sha") on $REMOTE (already there)$(final_links "$b")"
            return 0
        fi
        # The branch has commits of its own (its reflog moved past where it was
        # created), they are all in the remote default branch, and the remote branch is gone
        # (a merge the timer did not push, then a delete): nothing to publish, and re-creating
        # the deleted name is not ours to do. A branch with no commits of its own (made with
        # `git branch` at the default tip) is still published, so a handoff can link it.
        created=$(g reflog show --format=%H "refs/heads/$b" -- 2>/dev/null | tail -n 1)
        if [ -n "$DEFAULT" ] && [ -n "$created" ] && [ "$created" != "$sha" ] && ! g show-ref --verify -q "refs/remotes/$REMOTE/$b" 2>/dev/null && g merge-base --is-ancestor "$sha" "refs/remotes/$REMOTE/$DEFAULT" 2>/dev/null; then # GUARD:mergednotrecreated
            echo "merged: $b $(printf '%.9s' "$sha") is already in '$DEFAULT'; nothing to publish ('$REMOTE/$b' is not on the remote)"
            return 0
        fi
    fi
    if [ "$named" -eq 0 ] && baseline_held "$sha"; then return 0; fi # pre-timer work, not the session's
    if is_local_only "$b"; then # GUARD:localonlyfinal
        echo "skipped: $b +$n local-only (branchPush.localOnly), not pushed"
        return 0
    fi
    if is_protected "$b" || [ "$b" = "$DEFAULT" ]; then # GUARD:finalprotected
        final_refuse "$b" "$n" "a protected or default branch is never pushed from here"
        return 0
    fi
    if [ "$(push_remote_of "$b")" != "$REMOTE" ]; then # GUARD:finalpushremote
        final_refuse "$b" "$n" "it pushes to '$(push_remote_of "$b")', not '$REMOTE'"
        return 0
    fi
    WTP=$(worktree_of "$b")
    if [ -z "$WTP" ] || [ ! -d "$WTP" ]; then
        final_refuse "$b" "$n" "no worktree to push from"
        return 0
    fi
    lock_touch
    FINAL_LIFT="$named"
    push_branch "$b" "$sha" "$rf" 0
    FINAL_LIFT=0
    case "$PB_RESULT" in
        pushed) echo "ok: $b $(printf '%.9s' "$sha") on $REMOTE (pushed $n commit(s) as $b)$(final_links "$b")" ;;
        not-adopted) final_refuse "$b" "$n" "the name exists on '$REMOTE' and was not created by the timer; push it yourself or list it in branchPush.localOnly" ;;
        *)
            case "$PUSH_CLASS" in
                auth) reason="authentication failed pushing to '$REMOTE'" ;;
                network) reason="'$REMOTE' is unreachable (offline?)" ;;
                diverged) reason="'$REMOTE' holds commits this branch lacks (non-fast-forward); never overwritten: merge or rebase it, or push it yourself" ;;
                hook) reason="a pre-push hook declined the push" ;;
                *) reason="the push failed (${PUSH_CLASS:-other})" ;;
            esac
            final_refuse "$b" "$n" "$reason"
            ;;
    esac
}

# final [--worktrees] [<branch>...] -- publish now, for a handoff or a stop (never forced).
#   <branch>      a branch the caller names (a handoff naming a branch is the user's
#                 consent to publish it): the baseline hold and the not-adopted hold are
#                 lifted for it, nothing else. The push stays a plain one, so a remote tip
#                 this clone never had reads `diverged` and is left alone.
#   --worktrees   every other worktree branch holding commits the timer's baseline does not
#                 cover (work made after it): the same rules as the timer, no holds lifted.
# Lines: `ok:` (tip is on the remote, with url= and compare= when the remote is a
# recognisable host/owner/repo), `skipped:` (branchPush.localOnly), `refused:` (names the
# branch and the unpushed commit count; the commits stay local), `other-lane:` (a swept
# branch of another session's claimed card that could not be published; not a refusal).
# rc 1 when anything was refused; 0 otherwise. Independent of branchPush.intervalSeconds.
cmd_final() {
    # shellcheck disable=SC2034 # declared local and unread; the declaration keeps a callee's a out of the global scope
    local sweep=0 named="" a b sha list why n i=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --worktrees) sweep=1 ;;
            -*) echo "usage: branch-push.sh final [--worktrees] [<branch>...]" >&2; return 2 ;;
            *) named="$named$1
" ;;
        esac
        shift
    done
    if [ "$sweep" -eq 0 ] && [ -z "$named" ]; then
        echo "usage: branch-push.sh final [--worktrees] [<branch>...]" >&2; return 2
    fi
    resolve_gcd || die "not inside a git repository"
    load_config
    setup_state || die "cannot create state directory under $GCD/maxine-agents"
    if ! resolve_remote; then
        if [ -n "$named" ]; then
            while IFS= read -r b; do
                [ -n "$b" ] || continue
                echo "refused: $b +? unpushed commit(s): $NOREMOTE_WHY; the commits stay on the local branch"
            done <<EOF
$named
EOF
            return 1
        fi
        # a repository with no such remote has nothing to publish to; an unknown default
        # branch is not knowable, so the worktrees cannot be checked: fail closed
        if [ "$NODEFAULT" -eq 1 ]; then echo "refused: worktree branches: $NOREMOTE_WHY"; return 1; fi
        return 0
    fi
    while ! take_lock; do
        i=$((i + 1))
        if [ "$i" -gt 60 ]; then echo "refused: another branch-push pass holds the push lock; retry in a moment"; return 1; fi
        sleep 0.5
    done
    trap 'drop_lock' EXIT
    EF="$SD/err.tmp.$$"; LSF="$SD/ls.tmp.$$"
    FINAL_RC=0
    if [ "$sweep" -eq 1 ] && { [ ! -f "$SD/baselined" ] || [ ! -f "$SD/baseline.shas" ]; }; then
        # the first pass of a clone: remember where every branch is, publish nothing of it
        baseline_all
        : >"$SD/baselined" 2>/dev/null
    fi
    while IFS= read -r b; do
        [ -n "$b" ] || continue
        case "$b" in -*|*[!A-Za-z0-9._/@+-]*) final_refuse "$b" "?" "not a usable branch name"; continue ;; esac
        sha=$(g rev-parse -q --verify "refs/heads/$b^{commit}" 2>/dev/null) || { echo "refused: $b +? unpushed commit(s): no such local branch"; FINAL_RC=1; continue; }
        final_one "$b" "$sha" 1
    done <<EOF
$named
EOF
    if [ "$sweep" -eq 1 ]; then
        list="$SD/eligible.tmp.$$"
        IGNORED_FILE="$SD/ignored.tmp.$$"
        if list_eligible "$list"; then
            while IFS="	" read -r b sha WTP; do
                [ -n "$b" ] || continue
                printf '%s' "$named" | grep -qxF -- "$b" && continue
                final_one "$b" "$sha" 0
            done <"$list"
            while IFS="	" read -r b sha why; do
                case "$why" in local-only*) ;; *) continue ;; esac
                printf '%s' "$named" | grep -qxF -- "$b" && continue
                n=$(unpushed_count "$sha")
                [ "$n" -gt 0 ] && echo "skipped: $b +$n local-only (branchPush.localOnly), not pushed"
            done <"$IGNORED_FILE"
        else
            echo "refused: worktree branches: no worktrees could be listed"; FINAL_RC=1
        fi
        rm -f "$list" "$IGNORED_FILE"
    fi
    rm -f "$EF" "$LSF"
    drop_lock
    trap - EXIT
    return "$FINAL_RC"
}

case "${1:-}" in
    final) shift; cmd_final "$@"; exit $? ;;
    unpushed) cmd_unpushed; exit $? ;;
    tick) cmd_tick; exit $? ;;
    loop) cmd_loop; exit $? ;;
    ensure) cmd_ensure; exit $? ;;
    status) cmd_status; exit $? ;;
    check) cmd_check; exit $? ;;
    *) echo "usage: branch-push.sh {tick|loop|ensure|status|check|unpushed|final}" >&2; exit 2 ;;
esac
