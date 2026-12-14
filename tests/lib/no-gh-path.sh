# shellcheck shell=bash
# tests/lib/no-gh-path.sh -- manufacture gh-ABSENCE hermetically (LOOP73).
#
# The suite's gh-absent arms (auto-degrade to --source=files, merge-queue's
# pushed-not-merged exit 15, harvest's skip notice, claim-card's ready
# notices) used to rely on the AMBIENT absence of gh -- true on the boxes
# that authored them, false on GitHub Actions runners, which preinstall a
# real (unauthenticated) gh in /usr/bin. A `PATH="/usr/bin:/bin"` pin does
# not help: that IS where the runner's gh lives. First real-runner
# execution of the suite failed 5/93 on exactly this class.
#
# `command -v gh` succeeds on the first EXECUTABLE match anywhere in PATH,
# so absence cannot be shadowed -- it must be REMOVED. This lib computes
# and exports MAXINE_AGENTS_PATH_SANS_GH: the current PATH with every entry that
# contains an executable gh replaced by a shadow directory symlinking
# every other entry in it. Under that PATH the whole toolchain still
# resolves, and `command -v gh` fails -- on any machine, whatever it has
# installed. If no shadow dir can be made for an entry, that entry is
# dropped (with a warning on stderr) rather than kept: gh is never
# re-added, at the cost of that entry's other tools being unreachable.
#
# Usage (a check, after sourcing hermetic-git.sh):
#   . "$script_dir/lib/no-gh-path.sh"
#   PATH="$MAXINE_AGENTS_PATH_SANS_GH"        # baseline: gh is absent
# Fake-gh sections keep working -- they prepend their shim dir per call
# (PATH="$gh_bin:$PATH"), which now layers over a gh-free base.
#
# SOURCED, not executed: no `set -e`/`set -u` here (fixture-repo.sh /
# hermetic-git.sh convention). bash-3.2-safe: IFS-split PATH walk (no
# arrays needed beyond it), no process substitution, no mapfile.
#
# No EXIT trap (hermetic-git.sh rationale: bash keeps ONE EXIT handler; a
# lib trap would clobber the check's own). Each shadow dir is made with
# `mkdir -p ${TMPDIR:-/tmp}` then
# `mktemp -d ${TMPDIR:-/tmp}/devloop-no-gh.XXXXXX`, so a TMPDIR that does not
# exist yet still gets its shadow dir. The dir is always fresh, uniquely
# named, and never reused: a dir left by an earlier process (whose PID a
# later process may reuse) cannot hold stale or dangling links that make
# `ln -s` skip names and hide a tool. An entry whose shadow dir cannot be
# made (TMPDIR unusable) is dropped with a warning, never kept, so gh is
# never re-added. If every entry is dropped, the result is the path
# /nonexistent-devloop-no-gh, never empty: an empty PATH makes bash search
# the current directory, so a gh in the cwd would run.
#
# Cleanup: each shadow dir is appended as one line to the file named by
# MAXINE_AGENTS_SHADOW_LIST, when the caller has set it. The record must go to a
# file, not a variable, so the record survives any child process or subshell
# that sources this lib (this lib is sourced at top level, but a check may
# also source it inside a bash -c child). The caller owns the file and its
# EXIT trap: a check sets MAXINE_AGENTS_SHADOW_LIST after sourcing hermetic-git.sh (which
# scrubs inherited MAXINE_AGENTS_* vars) and calls tests/lib/shadow-dirs.sh's
# devloop_remove_shadows from its own trap. The lib never deletes anything.
#
# Recomputed whenever MAXINE_AGENTS_PATH_SANS_GH is unset/empty. hermetic-git.sh
# scrubs inherited MAXINE_AGENTS_* at source time, so a check sourcing both (in
# that order) always computes fresh for its own PATH.

if [ -z "${MAXINE_AGENTS_PATH_SANS_GH:-}" ]; then
    _ngp_result=""
    _ngp_old_ifs="$IFS"
    IFS=:
    for _ngp_dir in $PATH; do
        IFS="$_ngp_old_ifs"
        [ -n "$_ngp_dir" ] || continue
        if [ -x "$_ngp_dir/gh" ] && [ -f "$_ngp_dir/gh" ]; then
            # Create TMPDIR first so a TMPDIR that does not exist yet gets
            # its shadow dir. A fresh mktemp dir every time: never reuse a
            # leftover dir.
            # `|| :`: a caller under set -e must survive an unusable TMPDIR
            # and reach the drop path below.
            mkdir -p "${TMPDIR:-/tmp}" 2>/dev/null || :
            _ngp_shadow=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-gh.XXXXXX") || _ngp_shadow=""
            if [ -n "$_ngp_shadow" ]; then
                # Record the dir for the caller's cleanup before anything else.
                if [ -n "${MAXINE_AGENTS_SHADOW_LIST:-}" ]; then
                    # Record the PHYSICAL path (cd -P) so the cleanup helper can
                    # tell a real parent from a symlinked one. The brace group
                    # keeps the shell's own error for an unwritable list off
                    # stderr (redirections apply left to right).
                    # shellcheck disable=SC1007 # CDPATH= empties CDPATH for this cd alone
                    _ngp_rec=$(CDPATH= cd -P "$_ngp_shadow" 2>/dev/null && pwd -P) || _ngp_rec="$_ngp_shadow"
                    { printf '%s\n' "$_ngp_rec" >> "$MAXINE_AGENTS_SHADOW_LIST"; } 2>/dev/null || :
                    unset _ngp_rec
                fi
                # Bulk-symlink the entry's contents, then drop gh. ln errors
                # (dangling names, self-links) are non-fatal noise.
                ln -s "$_ngp_dir"/* "$_ngp_shadow"/ 2>/dev/null || true
                rm -f "$_ngp_shadow/gh"
                _ngp_result="${_ngp_result:+$_ngp_result:}$_ngp_shadow"
            else
                # No shadow dir: DROP this entry. Keeping it would leave gh
                # visible, which breaks the promise above; the cost is that
                # the entry's other tools are unreachable through it too.
                echo "no-gh-path: no shadow dir under ${TMPDIR:-/tmp} for $_ngp_dir; gh and that entry's other tools are NOT reachable through it (entry dropped)" >&2
            fi
        else
            _ngp_result="${_ngp_result:+$_ngp_result:}$_ngp_dir"
        fi
        IFS=:
    done
    IFS="$_ngp_old_ifs"
    # Every entry dropped: never export an empty PATH (cwd would be searched).
    [ -n "$_ngp_result" ] || _ngp_result="/nonexistent-devloop-no-gh"
    MAXINE_AGENTS_PATH_SANS_GH="$_ngp_result"
    export MAXINE_AGENTS_PATH_SANS_GH
    unset _ngp_result _ngp_dir _ngp_shadow _ngp_old_ifs
fi
