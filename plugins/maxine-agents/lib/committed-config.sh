# shellcheck shell=bash
# lib/committed-config.sh -- merge-time config reads. SOURCED, not executed; requires lib/config.sh
# (_devloop_getpath); devloop_default_base lives in lib/doc-only.sh. bash 3.2 safe.
# Entry points (contracts above each definition): devloop_committed_config[_strict] <dotted.key>
# [default], devloop_committed_enabled, devloop_committed_defaults_check, devloop_committed_memo_reset,
# devloop_scrubbed_run <dir> <timeout-seconds> <command>.
# Keys read here: gate.merge, gate.test, merge.requires, merge.ciChecks, merge.allowedDrift, risk.gate,
# gate.prRequires and, under DL_RISK_FROM_COMMITTED=1, every risk.* criterion and cap,
# gate.docOnlyGlobs/docOnlyExclude and pullMode.default. merge.postMerge is NOT here: it is read from the
# trusted merged head (lib/postmerge.sh).
# Selftest: tests/check-merge-knobs-committed.sh

# _devloop_committed_json -- the default branch's committed .claude/maxine-agents.json, from the NEWER
# of the local branch and its <remote>/<default> remote-tracking ref (origin, or the chosen
# non-origin remote): the loop only ever fetches into refs/remotes, so a local <default> nobody
# fast-forwards goes stale, and a stale
# local main would judge merges with config the default branch no longer has. origin/<default> is
# read when it is at or ahead of the local branch (or the local branch is missing), and also when the
# two have diverged but the local-only commits never touched .claude/maxine-agents.json (the shared-memory
# hook keeps unpushed `memory: sync` commits on local main -- they must not pin a stale config); the
# local branch only when its own commits changed the config (an unpushed config change). The other
# ref is the fallback when the chosen one lacks the file; a clone with neither never falls through to the (weaker) plugin defaults while one exists.
#
# Three outcomes, never conflated:
#   rc 0  the config is in $_DL_COMMITTED_JSON (not printed: a command substitution would lose
#         $DL_COMMITTED_ERR below), whatever its length (an EMPTY committed file is "present", as it is
#         to the on-switch);
#   rc 1  POSITIVELY absent -- the ref does not exist (rev-parse rc 1 with NOTHING on stderr: no real
#         git warns about a plain absent ref), or it resolves and its tree has no .claude/maxine-agents.json
#         (ls-tree rc 0, no entry), or git REFUSES the repository for ownership ("detected dubious
#         ownership" -- a repo under a git that will not read it must still
#         answer "no") or finds no repository at all ("not a git repository (or any ..."; then
#         $DL_COMMITTED_NOREPO=1, so a caller can tell that from an absent file). Git is asked about the
#         TREE, never its message: no wording is matched for "absent" (git <= 2.25 capitalises "Path ...
#         does not exist", a corrupt root tree prints "exists on disk, but not in");
#   rc 2  git failed to answer -- anything else: a rev-parse that fails for any reason but the three above
#         (cannot fork, a killed git, a broken ref with only a warning:), a merge-base / diff of the
#         ref selection that fails, an ls-tree or cat-file that exits non-zero (`not a tree object`, `bad
#         object`), or an entry that is a symlink / not a blob. $DL_COMMITTED_ERR holds git's first
#         fatal:/error: line (never a leading `warning:`) for the caller to quote. A caller that treated
#         this as "no config" would let an adopted tree whose checkout deleted the config merge ungated.
#         Deliberate: a repo that never adopted maxine-agents is blocked by a git that fails at ANY step of the
#         read, the ref lookup included -- the same answer, but for ownership / no repository, passes.
#         The same rules govern the ref SELECTION below: a refused ref, a failing merge-base or diff is rc
#         2, never read as "no such ref" / "not an ancestor" / "no change" (which would let an older
#         readable ref's config judge the merge).
#
# Memoization (opt): a caller that sets `_DL_COMMITTED_MEMO=1` (not exported -- children never
# inherit it) has every rc 0 AND rc 1 answer (and $DL_COMMITTED_NOREPO) cached for the current $PWD, so a run
# of devloop_committed_config calls reads git once and cannot be told a different story by a later transient
# failure. rc 2 is never cached.
_devloop_committed_json() {
    local rc
    if [ "${_DL_COMMITTED_MEMO:-}" = "1" ] && [ "${_DL_COMMITTED_CACHE_KEY+x}" = "x" ] \
       && [ "$_DL_COMMITTED_CACHE_KEY" = "$PWD" ]; then
        _DL_COMMITTED_JSON="$_DL_COMMITTED_CACHE_JSON"
        DL_COMMITTED_ERR=""
        DL_COMMITTED_NOREPO="$_DL_COMMITTED_CACHE_NOREPO"
        _DL_COMMITTED_REMOTE="$_DL_COMMITTED_CACHE_REMOTE"
        _DL_COMMITTED_SEL1="$_DL_COMMITTED_CACHE_SEL1"
        _DL_COMMITTED_SEL2="$_DL_COMMITTED_CACHE_SEL2"
        _DL_COMMITTED_BASE="$_DL_COMMITTED_CACHE_BASE"
        return "$_DL_COMMITTED_CACHE_RC"
    fi
    _devloop_committed_read; rc=$?
    if [ "${_DL_COMMITTED_MEMO:-}" = "1" ] && [ "$rc" -ne 2 ]; then
        _DL_COMMITTED_CACHE_KEY="$PWD"
        _DL_COMMITTED_CACHE_JSON="$_DL_COMMITTED_JSON"
        _DL_COMMITTED_CACHE_NOREPO="${DL_COMMITTED_NOREPO:-}"
        _DL_COMMITTED_CACHE_RC="$rc"
        _DL_COMMITTED_CACHE_SEL1="${_DL_COMMITTED_SEL1:-}"
        _DL_COMMITTED_CACHE_SEL2="${_DL_COMMITTED_SEL2:-}"
        _DL_COMMITTED_CACHE_BASE="${_DL_COMMITTED_BASE:-}"
        _DL_COMMITTED_CACHE_REMOTE="${_DL_COMMITTED_REMOTE:-}"
        unset _DL_DEFS_CACHE_KEY
    fi
    return "$rc"
}

# _devloop_git_errline <git stderr text> -- the first fatal:/error: line, else the first non-empty line
# (a leading "warning:" is not the failure). Pure parameter expansion: no fork, no temp file.
_devloop_git_errline() {
    local rest="$1" line first=""
    while [ -n "$rest" ]; do
        line=${rest%%$'\n'*}
        case "$rest" in *$'\n'*) rest=${rest#*$'\n'} ;; *) rest="" ;; esac
        [ -n "$line" ] || continue
        case "$line" in "fatal:"*|"error:"*) printf '%s' "$line"; return 0 ;; esac
        [ -n "$first" ] || first="$line"
    done
    printf '%s' "$first"
}

# _devloop_ref_state <ref> -- does that EXACT ref exist (not a branch or tag named after it)? rc 0 yes; rc 1 no such ref (rev-parse rc 1, nothing on
# stderr) or git refuses the repository for ownership or finds no repository (the last sets
# DL_COMMITTED_NOREPO=1); rc 2 anything else, with DL_COMMITTED_ERR. The ref is NOT peeled (^{commit} would
# fail silently, rc 1, on an unreadable tip commit and read as "no such ref"). The only wordings read are the
# two anchored refusals of this rev-parse, run under LC_ALL=C as hook_git does.
_devloop_ref_state() {
    local ref="$1" err line rc
    err=$(LC_ALL=C git rev-parse --verify -q "$ref" 2>&1 >/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then
        # rev-parse resolves a MISSING refs/remotes/origin/main to a local branch or tag of that literal
        # name (refs/heads/refs/remotes/origin/main): only the exact ref counts. --symbolic-full-name
        # names the ref it resolved without reading its object (a missing tip stays "could not answer" below);
        # with a literal-named ref BESIDE the real one the name is ambiguous, and rev-parse then prints
        # nothing unless the warning is off -- the exact ref still wins git's resolution order
        [ "$(LC_ALL=C git -c core.warnAmbiguousRefs=false rev-parse --symbolic-full-name "$ref" 2>/dev/null)" = "$ref" ] && return 0
        return 1
    fi
    if [ "$rc" -eq 1 ] && [ -z "$err" ]; then return 1; fi
    line=$(_devloop_git_errline "$err")
    case "$line" in
        "fatal: detected dubious ownership"*) return 1 ;;
        "fatal: not a git repository (or any "*) DL_COMMITTED_NOREPO=1; return 1 ;;
    esac
    DL_COMMITTED_ERR="${line:-git rev-parse $ref exited $rc}"
    return 2
}

# _devloop_git_status <git args...> -- run git with stdout dropped; rc 0 / 1 are git's own answers (merge-base
# --is-ancestor, diff --quiet), rc >= 2 is a failure and sets DL_COMMITTED_ERR.
_devloop_git_status() {
    local err rc
    err=$(git "$@" 2>&1 >/dev/null); rc=$?
    if [ "$rc" -ge 2 ]; then
        DL_COMMITTED_ERR=$(_devloop_git_errline "$err")
        [ -n "$DL_COMMITTED_ERR" ] || DL_COMMITTED_ERR="git $1 exited $rc"
    fi
    return "$rc"
}

_devloop_committed_read() {
    local base def first second rc mb swap rmt
    _DL_COMMITTED_JSON=""
    _DL_COMMITTED_SEL1=""; _DL_COMMITTED_SEL2=""
    DL_COMMITTED_ERR=""
    DL_COMMITTED_NOREPO=""
    DL_COMMITTED_STEP=""
    base=""; rmt=""
    # the NAME of the default branch is part of the read. A lookup that fails (rc 2) is rc 2 here -- never the
    # name "main", whose lookup would answer "no such ref" on a repository whose default is trunk/master. Positive
    # absence (rc 1: no origin/HEAD, no origin/main, no remote or no answer-able HEAD) keeps the "main" default.
    if command -v _devloop_default_base_resolve >/dev/null 2>&1; then
        _devloop_default_base_resolve; rc=$?
        if [ "$rc" -eq 2 ]; then
            DL_COMMITTED_ERR="${DL_DEFAULT_BASE_ERR:-git did not answer}"
            # shellcheck disable=SC2034 # read by the sourcing script, with DL_COMMITTED_ERR
            DL_COMMITTED_STEP="resolve the default branch"
            return 2
        fi
        [ "$rc" -ne 0 ] || base="$DL_DEFAULT_BASE"
        rmt="${DL_DEFAULT_REMOTE:-}"
    fi
    # the remote whose tracking ref is read -- origin, or the one non-origin remote the lookup chose
    # (git clone -o upstream); positively no remote keeps origin, whose refs then answer "no such ref"
    [ -n "$rmt" ] || rmt=origin
    _DL_COMMITTED_BASE="$base"   # the default branch this read resolved (empty: positively none), for callers that need its name too
    _DL_COMMITTED_REMOTE="$rmt"  # ...and its remote, for the guard's merge legs
    def="${base#"$rmt"/}"; [ -n "$def" ] || def=main
    first="refs/heads/$def"; second="refs/remotes/$rmt/$def"
    # The ref SELECTION fails closed like the read: a ref lookup, merge-base or diff that fails for any reason
    # but its own "no" is rc 2 (an older readable ref must not judge because the newer one was refused).
    swap=0
    _devloop_ref_state "$second"; rc=$?
    [ "$rc" -ne 2 ] || return 2
    if [ "$rc" -eq 0 ]; then
        _devloop_ref_state "$first"; rc=$?
        [ "$rc" -ne 2 ] || return 2
        if [ "$rc" -eq 1 ]; then
            swap=1                      # no local branch: origin's is the only candidate
        else
            _devloop_git_status merge-base --is-ancestor "$first" "$second"; rc=$?
            [ "$rc" -lt 2 ] || return 2
            if [ "$rc" -eq 0 ]; then
                swap=1                  # origin is at or ahead of the local branch
            else
                _devloop_git_status merge-base --is-ancestor "$second" "$first"; rc=$?
                [ "$rc" -lt 2 ] || return 2
                if [ "$rc" -eq 1 ]; then
                    # diverged: origin's config is the current one when the local-only commits leave it alone
                    mb=$(git merge-base "$first" "$second" 2>/dev/null); rc=$?
                    if [ "$rc" -ge 2 ]; then
                        _devloop_git_status merge-base "$first" "$second"
                        [ -n "$DL_COMMITTED_ERR" ] || DL_COMMITTED_ERR="git merge-base exited $rc"
                        return 2
                    fi
                    if [ "$rc" -eq 0 ] && [ -n "$mb" ]; then
                        _devloop_git_status diff --quiet "$mb" "$first" -- .claude/maxine-agents.json .claude/dev-loop.json; rc=$?
                        [ "$rc" -lt 2 ] || return 2
                        [ "$rc" -ne 0 ] || swap=1
                    fi
                fi
            fi
        fi
    fi
    if [ "$swap" -eq 1 ]; then first="refs/remotes/$rmt/$def"; second="refs/heads/$def"; fi
    _DL_COMMITTED_SEL1="$first"; _DL_COMMITTED_SEL2="$second"   # the chosen order, for layer 3
    _devloop_committed_ref "$first"; rc=$?
    [ "$rc" -eq 1 ] || return "$rc"     # 0: found; 2: git could not answer -- no fallback to the other ref
    _devloop_committed_ref "$second"
}

# _devloop_committed_ref <ref> [path] -- one ref's committed <path> (default .claude/maxine-agents.json), into $_DL_COMMITTED_JSON;
# rc 0 found, rc 1 positively absent, rc 2 git failed to answer ($DL_COMMITTED_ERR); see the rules above.
# Three git calls on the happy path -- rev-parse (does the ref exist?), ls-tree (is the path in its tree?),
# cat-file (the blob) -- and no git message is ever matched to decide "absent". The stderr of a failed
# cat-file is fetched by one re-run, for the message only.
_devloop_committed_ref() {
    local ref="$1" cpath="${2:-}" rc
    if [ -n "$cpath" ]; then _devloop_committed_ref_at "$ref" "$cpath"; return $?; fi
    _devloop_committed_ref_at "$ref" .claude/maxine-agents.json; rc=$?
    [ "$rc" -eq 1 ] || return "$rc"
    # the old file inside THIS ref is read before the next ref is tried: an unpushed config change in the first ref beats a new file in the second
    _devloop_committed_ref_at "$ref" .claude/dev-loop.json; rc=$?
    [ "$rc" -ne 0 ] || _devloop_old_config_note
    return "$rc"
}

_devloop_committed_ref_at() {
    local ref="$1" cpath="$2" err line rc out rest entry mode etype sha
    _devloop_ref_state "$ref"; rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    # the pathspec environment knobs make ls-tree die ("pathspec magic not supported by this command"): the
    # read must not inherit them (unset inside the command substitution's own subshell: the caller's env stays)
    # -z (it turns core.quotePath off for the output): git must never C-quote the path (a non-ASCII or special-character plugin
    # directory printed as "pl\303\274gins/..." would not match $cpath and read as "absent", failing open). The NULs
    # become newlines and git's exit status rides in a trailing "rc=<n>" line (a pipeline would lose it).
    out=$(unset GIT_GLOB_PATHSPECS GIT_ICASE_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_LITERAL_PATHSPECS; { git ls-tree -z --full-tree "$ref" -- "$cpath"; printf 'rc=%s\n' "$?"; } 2>&1 | tr '\0' '\n')
    line=${out##*$'\n'}
    case "$line" in rc=[0-9]*) rc=${line#rc=}; out=${out%"$line"} ;; *) rc=2 ;; esac
    if [ "$rc" -ne 0 ]; then
        line=$(_devloop_git_errline "$out")
        DL_COMMITTED_ERR="${line:-git ls-tree $ref exited $rc}"
        return 2
    fi
    entry=""
    rest="$out"
    while [ -n "$rest" ]; do
        line=${rest%%$'\n'*}
        case "$rest" in *$'\n'*) rest=${rest#*$'\n'} ;; *) rest="" ;; esac
        case "$line" in
            [0-7][0-7][0-7][0-7][0-7][0-7]" "*$'\t'"$cpath") entry="$line"; break ;;
        esac
    done
    [ -n "$entry" ] || return 1                  # the tree has no such path: positively absent
    mode=${entry%% *}
    rest=${entry#* }
    etype=${rest%% *}
    sha=${rest#* }; sha=${sha%%$'\t'*}
    if [ "$mode" = "120000" ]; then
        DL_COMMITTED_ERR="$ref:$cpath is a symlink (mode 120000), not a config file"
        return 2
    fi
    case "$sha" in ""|*[!0-9a-f]*) etype="unreadable entry" ;; esac
    if [ "$etype" != "blob" ]; then
        DL_COMMITTED_ERR="$ref:$cpath is not a file in git's tree (git says: $etype)"
        return 2
    fi
    _DL_COMMITTED_JSON=$(git cat-file blob "$sha" 2>/dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then
        _DL_COMMITTED_JSON=""
        err=$(git cat-file blob "$sha" 2>&1 >/dev/null) || true
        line=$(_devloop_git_errline "$err")
        DL_COMMITTED_ERR="${line:-git cat-file blob $sha exited $rc}"
        return 2
    fi
    return 0
}

# _devloop_commondir <dir> -- the PHYSICAL path of <dir>'s repository (its git common dir, shared by every linked
# worktree), on stdout. rc 0 found; rc 1 <dir> is not in a repository (or does not exist, or git refuses it for
# ownership: the same "no" _devloop_ref_state gives); rc 2 git failed to answer.
_devloop_commondir() {
    local d="$1" out line rc
    [ -d "$d" ] || return 1
    out=$(cd "$d" 2>/dev/null && LC_ALL=C git rev-parse --git-common-dir 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        line=$(_devloop_git_errline "$out")
        case "$line" in
            "fatal: not a git repository (or any "*|"fatal: detected dubious ownership"*) return 1 ;;
        esac
        DL_COMMITTED_ERR="${line:-git rev-parse --git-common-dir exited $rc}"
        return 2
    fi
    out=${out##*$'\n'}
    [ -n "$out" ] || return 2
    case "$out" in /*) ;; *) out="$d/$out" ;; esac
    out=$(cd "$out" 2>/dev/null && pwd -P) || return 2
    printf '%s' "$out"
}

# _devloop_plugin_resolve <plugin-root> -- is the plugin root inside the repository the read runs in? The two are the
# same repository when their git common dirs are the same (a linked worktree of the repo counts as inside), and the
# repo-relative path of <root>/defaults.json is computed against the root's own worktree top. rc 0: inside, the
# path in $_DL_PLUGIN_REL; rc 1: outside (an installed plugin, or no repository): the caller keeps the on-disk read;
# rc 2: git failed to answer -- never read as "outside".
_devloop_plugin_resolve() {
    local root cd_root cd_cwd top rc err
    _DL_PLUGIN_REL=""
    root=$(cd "$1" 2>/dev/null && pwd -P) || return 1
    cd_root=$(_devloop_commondir "$root"); rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    cd_cwd=$(_devloop_commondir "$PWD"); rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    [ "$cd_root" = "$cd_cwd" ] || return 1
    top=$(cd "$root" && git rev-parse --show-toplevel 2>&1); rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$top" ]; then
        err=$(_devloop_git_errline "$top")
        DL_COMMITTED_ERR="${err:-git rev-parse --show-toplevel exited $rc}"
        return 2
    fi
    top=$(cd "$top" 2>/dev/null && pwd -P) || return 2
    if [ "$root" = "$top" ]; then
        _DL_PLUGIN_REL="defaults.json"
    else
        case "$root" in "$top"/*) _DL_PLUGIN_REL="${root#"$top"/}/defaults.json" ;; *) return 1 ;; esac
    fi
    return 0
}

# _devloop_plugin_dir -- this plugin's root into $_DL_PLUGIN_DIR (CLAUDE_PLUGIN_ROOT when it names a directory that has a
# defaults.json OR lies inside the repo -- a branch that DELETED the file must still be judged by the committed copy --
# else lib/..), and its resolution into $_DL_PLUGIN_RC (see _devloop_plugin_resolve).
_devloop_plugin_dir() {
    local own="${CLAUDE_PLUGIN_ROOT:-}" rc
    if [ "${_DL_COMMITTED_MEMO:-}" = "1" ] && [ "${_DL_PDIR_CACHE_KEY+x}" = "x" ] \
       && [ "$_DL_PDIR_CACHE_KEY" = "$PWD|$own" ]; then
        _DL_PLUGIN_DIR="$_DL_PDIR_CACHE_DIR"; _DL_PLUGIN_REL="$_DL_PDIR_CACHE_REL"; _DL_PLUGIN_RC="$_DL_PDIR_CACHE_RC"
        return 0
    fi
    _devloop_plugin_dir_read
    if [ "${_DL_COMMITTED_MEMO:-}" = "1" ] && [ "$_DL_PLUGIN_RC" -ne 2 ]; then
        _DL_PDIR_CACHE_KEY="$PWD|$own"; _DL_PDIR_CACHE_DIR="$_DL_PLUGIN_DIR"
        _DL_PDIR_CACHE_REL="$_DL_PLUGIN_REL"; _DL_PDIR_CACHE_RC="$_DL_PLUGIN_RC"
    fi
    return 0
}
_devloop_plugin_dir_read() {
    local own="${CLAUDE_PLUGIN_ROOT:-}" rc
    _DL_PLUGIN_DIR=""
    if [ -n "$own" ] && [ -d "$own" ]; then
        _devloop_plugin_resolve "$own"; rc=$?
        if [ -f "$own/defaults.json" ] || [ "$rc" -ne 1 ]; then _DL_PLUGIN_DIR="$own"; _DL_PLUGIN_RC=$rc; return 0; fi
    fi
    own=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd) || own=""
    _DL_PLUGIN_DIR="$own"
    if [ -n "$own" ]; then _devloop_plugin_resolve "$own"; _DL_PLUGIN_RC=$?; else _DL_PLUGIN_RC=1; fi
    return 0
}

# _devloop_committed_defaults <repo-relative path> -- the committed copy of the plugin's defaults.json, into
# $_DL_COMMITTED_DEFAULTS, read from the ref layer 2 chose (the newer of the default branch and its
# origin/ ref), the other as fallback. rc 0 found; rc 1 positively absent on both; rc 2 git could not answer.
# Memoized with the rest under _DL_COMMITTED_MEMO=1 (rc 2 never cached).
_devloop_committed_defaults() {
    local cpath="$1" rc saved
    _DL_COMMITTED_DEFAULTS=""
    if [ "${_DL_COMMITTED_MEMO:-}" = "1" ] && [ "${_DL_DEFS_CACHE_KEY+x}" = "x" ] \
       && [ "$_DL_DEFS_CACHE_KEY" = "$PWD|$cpath" ]; then
        _DL_COMMITTED_DEFAULTS="$_DL_DEFS_CACHE_JSON"
        return "$_DL_DEFS_CACHE_RC"
    fi
    _devloop_committed_json; rc=$?
    [ "$rc" -ne 2 ] || return 2
    [ -n "${_DL_COMMITTED_SEL1:-}" ] || return 2   # no ref was selected (not a repository): cannot answer
    saved="$_DL_COMMITTED_JSON"
    _devloop_committed_ref "$_DL_COMMITTED_SEL1" "$cpath"; rc=$?
    if [ "$rc" -eq 1 ]; then _devloop_committed_ref "$_DL_COMMITTED_SEL2" "$cpath"; rc=$?; fi
    [ "$rc" -ne 0 ] || _DL_COMMITTED_DEFAULTS="$_DL_COMMITTED_JSON"
    _DL_COMMITTED_JSON="$saved"
    if [ "${_DL_COMMITTED_MEMO:-}" = "1" ] && [ "$rc" -ne 2 ]; then
        _DL_DEFS_CACHE_KEY="$PWD|$cpath"; _DL_DEFS_CACHE_JSON="$_DL_COMMITTED_DEFAULTS"; _DL_DEFS_CACHE_RC="$rc"
    fi
    return "$rc"
}

# devloop_committed_defaults_check -- can layer 3 be answered? rc 0 yes (committed copy read, positively absent, or the
# plugin root is outside the repository); rc 2 git failed to answer ($DL_COMMITTED_ERR). A caller that judges a change
# (risk-tier.sh) runs it once up front, at top level, under _DL_COMMITTED_MEMO=1, so the answer is cached for the
# command substitutions that follow and a "could not answer" is never read as "no criteria".
devloop_committed_defaults_check() {
    _devloop_plugin_dir
    case "$_DL_PLUGIN_RC" in
        0) _devloop_committed_defaults "$_DL_PLUGIN_REL"; [ $? -ne 2 ] || return 2 ;;
        2) return 2 ;;
    esac
    return 0
}

# devloop_committed_memo_reset -- forget every memoized answer and the opt-in flag. A caller that turns the
# memo on runs this first: the cache lives in plain variables, so one inherited from the environment (an exported
# _DL_COMMITTED_CACHE_KEY naming this directory, a planted _DL_DEFS_CACHE_JSON) would otherwise be served as a "hit"
# without git ever being asked. An explicit list: bash 3.2 has no unset by prefix.
devloop_committed_memo_reset() {
    unset _DL_COMMITTED_MEMO \
        _DL_COMMITTED_CACHE_KEY _DL_COMMITTED_CACHE_JSON _DL_COMMITTED_CACHE_NOREPO _DL_COMMITTED_CACHE_RC \
        _DL_COMMITTED_CACHE_SEL1 _DL_COMMITTED_CACHE_SEL2 _DL_COMMITTED_SEL1 _DL_COMMITTED_SEL2 \
        _DL_COMMITTED_BASE _DL_COMMITTED_CACHE_BASE _DL_COMMITTED_REMOTE _DL_COMMITTED_CACHE_REMOTE \
        _DL_COMMITTED_JSON _DL_COMMITTED_DEFAULTS \
        _DL_PDIR_CACHE_KEY _DL_PDIR_CACHE_DIR _DL_PDIR_CACHE_REL _DL_PDIR_CACHE_RC \
        _DL_DEFS_CACHE_KEY _DL_DEFS_CACHE_JSON _DL_DEFS_CACHE_RC \
        _DL_PLUGIN_DIR _DL_PLUGIN_REL _DL_PLUGIN_RC
}

# devloop_committed_enabled -- rc 0 when the default branch's committed config exists and does not
# say enabled:false. A merge guard asks this when the CHECKOUT says "not enabled" (a PR branch that
# commits enabled:false, checked out where the merge runs): the default branch decides.
# rc 1: no, positively (no committed config, or enabled:false); rc 2: git could not answer
# -- $DL_COMMITTED_ERR has its first stderr line -- which a merge guard must treat as a block, never
# as the "no" of rc 1.
devloop_committed_enabled() {
    _devloop_committed_json || return $?
    [ "$(_devloop_getpath "$_DL_COMMITTED_JSON" enabled)" = "false" ] && return 1
    return 0
}

# devloop_committed_config <key> [default] -- the value of a key that judges a change or decides what runs after a merge. Order:
# the MAXINE_AGENTS_* env var if SET (even empty); the default branch's COMMITTED .claude/maxine-agents.json, never the working tree (the
# newer of refs/heads/<default> and refs/remotes/<remote>/<default>); the plugin's defaults.json (committed copy when it lies
# inside the repo); [default]. On a layer-3 git failure it reads the on-disk file (callers that judge with it probe git themselves); a layer-2 git failure falls through to layer 3, as if the repo had no committed value.
# Why committed: a checked-out PR branch must not weaken the checks that judge it. The env layer can come from the branch's own
# .claude/settings.json env block, so it is only as trustworthy as that file's review; the committed layer is what a PR branch cannot change.
# Out of scope: moving a local ref (`git branch -f`, `git update-ref`, repointing origin/HEAD); branch protection on the remote is the control.
devloop_committed_config() { _devloop_committed_config_core 0 "$@"; }

# devloop_committed_config_strict <key> [default] -- the same, for a caller that must never judge with criteria it
# could not read (risk-tier.sh, lib/doc-only.sh, lib/pull-mode.sh at merge time): when git cannot answer
# for layer 2 (the committed .claude/maxine-agents.json) or, once layer 3 is reached, for the committed
# defaults.json, it prints nothing and returns 2 instead of reading the on-disk file or answering [default].
devloop_committed_config_strict() { _devloop_committed_config_core 1 "$@"; }

_devloop_committed_config_core() {
    local strict="$1" key="${2:-}" fallback="${3:-}" env_name json v own rc
    [ -n "$key" ] || return 1
    env_name="MAXINE_AGENTS_$(printf '%s' "$key" | tr '.' '_' | tr '[:lower:]' '[:upper:]')"
    if [ "${!env_name+x}" = "x" ]; then printf '%s' "${!env_name}"; return 0; fi
    _devloop_committed_json; rc=$?
    # a strict caller never judges with defaults when git could not read the repo's own committed config
    if [ "$rc" -eq 2 ] && [ "$strict" = "1" ]; then return 2; fi
    # non-strict, rc 1/2 alike: no committed value; the defaults below answer
    json="$_DL_COMMITTED_JSON"
    if [ -n "$json" ]; then
        v=$(_devloop_getpath "$json" "$key")
        if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
    fi
    _devloop_plugin_dir
    own="$_DL_PLUGIN_DIR"
    rc="$_DL_PLUGIN_RC"
    if [ "$rc" -eq 0 ]; then
        # inside the repository: the default branch's committed copy decides, even when the
        # working tree's file is gone
        _devloop_committed_defaults "$_DL_PLUGIN_REL"; rc=$?
        if [ "$rc" -eq 0 ]; then
            v=$(_devloop_getpath "$_DL_COMMITTED_DEFAULTS" "$key")
            if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
            printf '%s' "$fallback"; return 0
        fi
    fi
    if [ "$rc" -eq 2 ] && [ "$strict" = "1" ]; then return 2; fi   # git could not answer: no criteria, no guess
    # outside the repository, positively absent on the default branch, or (non-strict) git failed: the on-disk file
    if [ -n "$own" ] && [ -f "$own/defaults.json" ]; then
        v=$(_devloop_getpath "$(cat "$own/defaults.json" 2>/dev/null)" "$key")
        if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
    fi
    printf '%s' "$fallback"
    return 0
}

# devloop_scrubbed_run <dir> <timeout-seconds> <command>: runs `sh -c <command>` in <dir> with stdin </dev/null,
# a time box, and every exported _MAXINE_AGENTS_* cache variable removed, so the child cannot inherit a config view
# of another checkout. Exit: the command's own, 124 on the bound, 125 when no watcher program is loaded.
devloop_scrubbed_run() {
    local dir="$1" secs="$2" cmd="$3" v rc
    [ -n "${_DL_BOX_PERL:-}" ] || return 125   # no watcher program: never a silent rc 0
    local -a unsets=()
    unsets=()
    for v in $(env | sed -n 's/^\(_MAXINE_AGENTS_[A-Za-z0-9_]*\)=.*/\1/p'); do
        unsets[${#unsets[@]}]="-u"; unsets[${#unsets[@]}]="$v"
    done
    # The watcher (perl) is exec'd as the background subshell itself, so $! is
    # the watcher's pid (DL_RUN_PID): a caller's trap kills it with
    # `kill -TERM $DL_RUN_PID`. `wait` is interruptible, so a TERM to the
    # caller runs its trap at once instead of after the gate finishes.
    # Fd 9 (the post-merge flock) is closed for the child so a dead holder's
    # lock is free even while an orphan lingers.
    (cd "$dir" && exec env ${unsets[@]+"${unsets[@]}"} perl -e "$_DL_BOX_PERL" "$secs" sh -c "$cmd" </dev/null) 9>&- &
    DL_RUN_PID=$!
    wait "$DL_RUN_PID"
    rc=$?
    DL_RUN_PID=""
    return "$rc"
}

# The time-box watcher (_DL_BOX_PERL) lives in lib/bounded.sh, shared with
# devloop_bounded.
# shellcheck source=/dev/null
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bounded.sh"
