# shellcheck shell=bash
# tests/lib/no-tool-path.sh -- manufacture the ABSENCE of any one tool
# hermetically (LOOP76; generalizes tests/lib/no-gh-path.sh, LOOP73).
#
# `command -v <tool>` succeeds on the first EXECUTABLE match anywhere in
# PATH, so absence cannot be shadowed by prepending -- it must be REMOVED.
# devloop_path_sans_tool prints the current PATH with every entry that
# contains an executable <tool> replaced by a shadow directory symlinking
# every OTHER file in that entry. Under the printed PATH the rest of the
# toolchain still resolves and `command -v <tool>` fails, whatever the
# box has installed (a real runner ships jq, gh and python3 in /usr/bin).
#
# Usage (a check, after sourcing hermetic-git.sh):
#   . "$script_dir/lib/no-tool-path.sh"
#   nojq_path=$(devloop_path_sans_tool jq)
#   PATH="$nojq_path" some-script-under-test ...
# Guard the arm against vacuity with devloop_path_has_tool -- it must
# report jq ABSENT and git still PRESENT under the printed PATH:
#   devloop_path_has_tool "$nojq_path" jq  && bad "vacuity"
#   devloop_path_has_tool "$nojq_path" git || bad "lost git"
# Never write the guard as a prefix assignment on the builtin
# (`PATH=... command -v jq`): bash answers `command -v`/`type` from its
# COMMAND HASH before it walks PATH, and bash 3.2 does not flush that hash
# for a temporary prefix assignment (bash 4+ does). A check that has run
# the tool itself in its own shell -- a bare `jq ...` row builder, not one
# inside a pipeline or $( ) -- has it hashed, and the guard then "resolves"
# it under the sans-tool PATH: the first macOS run of the LOOP77 selftest
# failed exactly there while Linux/bash 5 passed. devloop_path_has_tool
# evaluates in a subshell with the hash emptied (and PATH assigned as a
# plain statement, which every bash flushes on), matching what the script
# under test sees: a fresh process with no hash at all.
# tests/check-bash32-safety.sh flags the prefix form in tests/** and
# plugins/**.
#
# SOURCED, not executed: no `set -e`/`set -u` here (fixture-repo.sh /
# hermetic-git.sh convention). bash-3.2-safe: IFS-split PATH walk, no
# arrays, no process substitution, no mapfile. No EXIT trap (bash keeps
# ONE EXIT handler; a lib trap would clobber the check's own).
#
# Shadow dirs are made like no-gh-path.sh's (LOOP215): `mkdir -p
# ${TMPDIR:-/tmp}`, then `mktemp -d ${TMPDIR:-/tmp}/devloop-no-<tool>.XXXXXX`.
# A dir is always fresh and never reused, so a leftover dir from an earlier
# process (or a PID reused by a later one) cannot hide a tool. If no shadow
# dir can be made, that entry is DROPPED with a warning, never kept, so the
# tool is never re-added. If every entry is dropped, the printed PATH is
# /nonexistent-devloop-no-<tool>, never empty: an empty PATH makes bash
# search the current directory.
#
# Cleanup: each shadow dir is appended as one line to the file named by
# MAXINE_AGENTS_SHADOW_LIST, when the caller has set it. A file, not a variable,
# because devloop_path_sans_tool runs in $( ) and a variable set there dies
# with the subshell. The caller owns the file and its EXIT trap; see
# tests/lib/shadow-dirs.sh. A check sets MAXINE_AGENTS_SHADOW_LIST after sourcing
# hermetic-git.sh, which scrubs inherited MAXINE_AGENTS_* vars.
#
# no-gh-path.sh stays as it is: five checks source it for its exported
# MAXINE_AGENTS_PATH_SANS_GH baseline, and this lib deliberately does not touch
# that contract -- it is the function-shaped sibling for the next tool.

devloop_path_sans_tool() {
    _npt_tool="$1"
    _npt_result=""
    _npt_old_ifs="$IFS"
    IFS=:
    for _npt_dir in $PATH; do
        IFS="$_npt_old_ifs"
        [ -n "$_npt_dir" ] || continue
        if [ -x "$_npt_dir/$_npt_tool" ] && [ -f "$_npt_dir/$_npt_tool" ]; then
            # `|| :`: a caller under set -e must survive an unusable TMPDIR
            # and reach the drop path below.
            mkdir -p "${TMPDIR:-/tmp}" 2>/dev/null || :
            _npt_shadow=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-$_npt_tool.XXXXXX") || _npt_shadow=""
            if [ -n "$_npt_shadow" ]; then
                # Record the dir for the caller's cleanup before anything else.
                if [ -n "${MAXINE_AGENTS_SHADOW_LIST:-}" ]; then
                    # Record the PHYSICAL path (cd -P) so the cleanup helper can
                    # tell a real parent from a symlinked one. The brace group
                    # keeps the shell's own error for an unwritable list off
                    # stderr (redirections apply left to right).
                    # shellcheck disable=SC1007 # CDPATH= empties CDPATH for this cd alone
                    _npt_rec=$(CDPATH= cd -P "$_npt_shadow" 2>/dev/null && pwd -P) || _npt_rec="$_npt_shadow"
                    { printf '%s\n' "$_npt_rec" >> "$MAXINE_AGENTS_SHADOW_LIST"; } 2>/dev/null || :
                    unset _npt_rec
                fi
                # Bulk-symlink the entry's contents, then drop the tool. ln
                # errors (dangling names, self-links) are non-fatal noise.
                ln -s "$_npt_dir"/* "$_npt_shadow"/ 2>/dev/null || true
                rm -f "$_npt_shadow/$_npt_tool"
                _npt_result="${_npt_result:+$_npt_result:}$_npt_shadow"
            else
                # No shadow dir: DROP this entry. Keeping it would leave the
                # tool visible.
                echo "no-tool-path: no shadow dir under ${TMPDIR:-/tmp} for $_npt_dir; $_npt_tool and that entry's other tools are NOT reachable through it (entry dropped)" >&2
            fi
        else
            _npt_result="${_npt_result:+$_npt_result:}$_npt_dir"
        fi
        IFS=:
    done
    IFS="$_npt_old_ifs"
    # Every entry dropped: never print an empty PATH (cwd would be searched).
    [ -n "$_npt_result" ] || _npt_result="/nonexistent-devloop-no-$_npt_tool"
    printf '%s\n' "$_npt_result"
    unset _npt_tool _npt_result _npt_dir _npt_shadow _npt_old_ifs
}

# devloop_path_has_tool <path> <tool> -- exit 0 when <tool> resolves as an
# executable under <path>, evaluated the way a fresh process would: in a
# subshell, PATH assigned as a plain statement (bash flushes the command
# hash on that, 3.2 included) and the hash emptied outright with `hash -r`
# for good measure. See the header for why the prefix-assignment form is
# wrong under bash 3.2.
devloop_path_has_tool() {
    (
        PATH="$1"
        export PATH
        hash -r
        command -v "$2" >/dev/null 2>&1
    )
}
