# shellcheck shell=bash
# lib/pull-mode.sh -- pull-mode precedence resolver. SOURCED, not executed: do not add `set -e`/`set -u` here
# -- it would leak into the caller's shell (same convention as lib/config.sh / lib/jurisdiction.sh). bash-3.2
# safe: no declare -A, no mapfile, no ${var^^}, no process substitution.
# Single-copy (maxine-agents only): unlike lib/config.sh / lib/devloop-json.awk / lib/deps.sh, NOT vendored into
# swift-gates/swift-craft (tests/check-config-lib-sync.sh's scope is unchanged); a Stop-hook-only concern.
# The ONE place the toggle's precedence is decided: hooks/check-still-actionable.sh (the read side) and
# scripts/pull-mode.sh (the write side) source this file so the two cannot drift apart.
# Precedence: <repo_root>/.claude/.pull-mode (gitignored per-machine state file, first line, whitespace-
# stripped) -> pullMode.default (defaults.json ships "off") -> the literal "off" floor. A state file that
# EXISTS but strips to empty lands on the "off" floor, not on the config default.
# Public API (contracts above each definition): devloop_pull_mode_state_file, devloop_pull_mode_effective,
# devloop_pull_mode_merge.

if [ -n "${__MAXINE_AGENTS_PULL_MODE_SH_SOURCED:-}" ]; then return 0 2>/dev/null || true; fi
__MAXINE_AGENTS_PULL_MODE_SH_SOURCED=1

_pm_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
if [ -f "$_pm_lib_dir/config.sh" ]; then
    # shellcheck source=/dev/null
    . "$_pm_lib_dir/config.sh"
fi

# devloop_pull_mode_state_file [<repo_root>] -- echo the state file's path (repo_root defaults to _devloop_repo_root). Pure path
# arithmetic, no existence check. Non-zero rc and no output iff repo_root cannot be resolved.
devloop_pull_mode_state_file() {
    local root="${1:-}"
    [ -n "$root" ] || root=$(_devloop_repo_root 2>/dev/null)
    [ -n "$root" ] || return 1
    printf '%s/.claude/.pull-mode\n' "$root"
}

# devloop_pull_mode_effective [<repo_root>] -- echo "<mode> <source>" (one line; both single tokens). mode is whatever the winning
# source says, not validated (callers branch on = "on"); source is state-file, config-default, or built-in (the "off" floor).
# Always echoes and returns 0; an unresolvable repo_root reports "off built-in". A session-scoped "on" (a `scope: session`
# line, written by `pull-mode.sh on --session`) is "on" only for the session id the file records and "off state-file" for
# any other session, or when this process has no explicit session id (fail toward not nudging).
devloop_pull_mode_effective() {
    local root="${1:-}" f pm
    [ -n "$root" ] || root=$(_devloop_repo_root 2>/dev/null)
    if [ -z "$root" ]; then
        printf 'off built-in\n'
        return 0
    fi
    f="$root/.claude/.pull-mode"
    if [ -f "$f" ]; then
        pm=$(head -1 "$f" 2>/dev/null | tr -d '[:space:]')
        if [ -n "$pm" ]; then
            if [ "$pm" = on ] && _devloop_pm_scoped_elsewhere "$f"; then pm=off; fi
            printf '%s state-file\n' "$pm"
        else
            printf 'off built-in\n'
        fi
        return 0
    fi
    # No literal fallback arg here (deliberately -- see below): an empty
    # `pm` after this call means `devloop_config` itself came up empty at
    # all three of its own real tiers (env / repo maxine-agents.json / this
    # plugin's defaults.json, which ships pullMode.default="off" -- so in a
    # normal install this branch resolves "off" via that tier and reports
    # config-default, not built-in). Only a genuinely degraded lookup
    # (defaults.json missing/unreadable -- an unset
    # CLAUDE_PLUGIN_ROOT alone does not degrade it, the resolver falls
    # back to its own plugin's defaults.json) falls
    # through to the built-in floor below. Passing "off" as a 2nd-arg
    # fallback here would still leave the RESOLVED MODE identical in every
    # case (both paths land on "off" when nothing resolves) -- it would
    # only blur this source label, always reporting config-default even
    # when nothing actually configured it.
    # At merge time (DL_RISK_FROM_COMMITTED=1) the default picks which committed cap judges the merge,
    # so it is read from the default branch's committed config too. risk-tier.sh itself
    # resolves through devloop_pull_mode_merge below (strict, and a state file the judged
    # branch could have planted is never trusted); this branch stays for any other merge-time reader.
    if [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ] && command -v devloop_committed_config >/dev/null 2>&1; then
        pm=$(devloop_committed_config pullMode.default "")
    else
        pm=$(devloop_config pullMode.default)
    fi
    if [ -n "$pm" ]; then
        printf '%s config-default\n' "$pm"
    else
        printf 'off built-in\n'
    fi
}

# _devloop_pm_scoped_elsewhere <state file> -- rc 0 iff the file is session-scoped and this process is not the session it
# names: the recorded id is missing or unknown, this process has no explicit id, or the two differ.
_devloop_pm_scoped_elsewhere() {
    local owner
    sed -n '2,4p' "$1" 2>/dev/null | grep -qx 'scope: session' || return 1
    owner=$(sed -n '2,4s/^session: //p' "$1" 2>/dev/null | LC_ALL=C tr -cd 'A-Za-z0-9._-')
    [ -n "$owner" ] && [ "$owner" != unknown ] || return 0
    if ! command -v devloop_session_id_explicit >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        . "$_pm_lib_dir/session-id.sh" 2>/dev/null || return 0
    fi
    devloop_session_id_explicit || return 0
    [ "$(devloop_session_id)" != "$owner" ]
}

# _devloop_pm_token <text> -- "on" for exactly on, else "off" (callers branch on = "on").
_devloop_pm_token() { if [ "$1" = "on" ]; then printf 'on'; else printf 'off'; fi; }

# devloop_pull_mode_merge -- the merge-time resolution for a caller that JUDGES a change (risk-tier.sh's cap under
# DL_RISK_FROM_COMMITTED=1). The state file is read only in the MAIN worktree from a fresh root, and trusted only when nothing a
# checked-out branch controls could have put it there (_devloop_pm_state_trusted); with no state file pullMode.default is read
# STRICT from the default branch's committed config. Echoes "<modes> <source>": <modes> is "on", "off", or "off,on" when the
# state file is present but untrusted (not read; the caller judges by the STRICTER cap); source is state-file, config-default,
# built-in or untrusted-state-file. rc 2, no output: the committed pullMode.default could not be read.
devloop_pull_mode_merge() {
    local gc root f pm dm rc
    if ! command -v devloop_committed_config_strict >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        . "$_pm_lib_dir/committed-config.sh"
    fi
    gc=$(git rev-parse --git-common-dir 2>/dev/null) || gc=""
    root=""
    [ -z "$gc" ] || root=$(cd "$gc/.." 2>/dev/null && pwd -P) || root=""
    if [ -z "$root" ]; then
        # nowhere to look for the owner's toggle: both caps, the stricter judges
        printf 'off,on untrusted-state-file\n'
        return 0
    fi
    f="$root/.claude/.pull-mode"
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
        dm=$(devloop_committed_config_strict pullMode.default ""); rc=$?
        [ "$rc" -ne 2 ] || return 2
        if [ -n "$dm" ]; then printf '%s config-default\n' "$(_devloop_pm_token "$dm")"; else printf 'off built-in\n'; fi
        return 0
    fi
    if _devloop_pm_state_trusted "$root"; then
        pm=$(head -1 "$f" 2>/dev/null | tr -d '[:space:]')
        if [ -n "$pm" ]; then printf '%s state-file\n' "$(_devloop_pm_token "$pm")"; else printf 'off built-in\n'; fi
        return 0
    fi
    # untrusted: its contents are the judged branch's to choose, so they are not read at all; the owner's real
    # setting is unknown, so both caps are candidates and the stricter judges
    printf 'off,on untrusted-state-file\n'
}

# _devloop_pm_git_icase -- rc 0 iff this git supports the :(icase) pathspec magic (git >= 1.9). An older git
# could read the magic as a literal path, list nothing, and so vouch for a tracked file.
_devloop_pm_git_icase() {
    local v maj min
    v=$(LC_ALL=C git version 2>/dev/null) || return 1
    v=${v#git version }
    maj=${v%%.*}; min=${v#*.}; min=${min%%.*}
    case "$maj" in ''|*[!0-9]*) return 1 ;; esac
    case "$min" in ''|*[!0-9]*) return 1 ;; esac
    [ "$maj" -gt 1 ] || { [ "$maj" -eq 1 ] && [ "$min" -ge 9 ]; }
}

# _devloop_pm_state_trusted <root> -- rc 0 iff <root>/.claude/.pull-mode can be the owner's own toggle, i.e. nothing a
# checked-out branch controls. All of: <root>/.claude is a real directory, not a symlink, whose physical
# path is <root>/.claude exactly (a case-folding filesystem answering for .Claude does not count); the file is a
# regular file, not a symlink; and git, asked case-insensitively, tracks neither .claude itself (a committed symlink)
# nor .claude/.pull-mode in any case (.claude/.PULL-MODE, .Claude/.pull-mode on APFS). A git that cannot answer, or
# lacks :(icase), is "not trusted".
_devloop_pm_state_trusted() {
    local root="$1" d out
    d="$root/.claude"
    [ -d "$d" ] && [ ! -L "$d" ] || return 1
    [ "$(cd "$d" 2>/dev/null && pwd -P)" = "$d" ] || return 1
    [ -f "$d/.pull-mode" ] && [ ! -L "$d/.pull-mode" ] || return 1
    _devloop_pm_git_icase || return 1
    # not -z: a command substitution drops NUL bytes. Neither name has a byte git would quote, so a hit always
    # prints bare; a quoted line is some other path.
    # an inherited GIT_*_PATHSPECS (GIT_LITERAL_PATHSPECS=1 turns every pathspec, magic included, into a literal path
    # that matches nothing) must not switch the magic off and so vouch for a tracked file
    out=$(env -u GIT_LITERAL_PATHSPECS -u GIT_ICASE_PATHSPECS -u GIT_GLOB_PATHSPECS -u GIT_NOGLOB_PATHSPECS \
        git -C "$root" ls-files -- ':(icase,literal).claude' ':(icase,literal).claude/.pull-mode' 2>/dev/null) || return 1
    # the .claude pathspec also lists every tracked file under the directory (.claude/maxine-agents.json): only an
    # entry that IS .claude or .claude/.pull-mode, in any case, is a hit
    out=$(printf '%s\n' "$out" | LC_ALL=C awk '{ p = tolower($0) } p == ".claude" || p == ".claude/.pull-mode" { print; exit }')
    [ -z "$out" ]
}
