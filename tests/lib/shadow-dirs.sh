# shellcheck shell=bash
# tests/lib/shadow-dirs.sh -- caller-side cleanup for the shadow dirs that
# tests/lib/no-gh-path.sh and tests/lib/no-tool-path.sh create (LOOP217).
#
# The libs never delete anything and never install an EXIT trap (bash keeps
# ONE EXIT handler per process). Instead, when a caller sets
# MAXINE_AGENTS_SHADOW_LIST to a file it owns, each shadow dir the libs create is
# appended to that file, one path per line. A check calls
# devloop_remove_shadows from its own EXIT trap (or explicitly, to assert):
#
#   list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX")   # NOT inside $tmp
#   MAXINE_AGENTS_SHADOW_LIST="$list"; export MAXINE_AGENTS_SHADOW_LIST
#   trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$list"; command -p rm -f "$list"' EXIT
#
# The list must live OUTSIDE every dir the trap removes before the helper
# runs: the helper runs last (B1, below), and a list deleted with "$tmp"
# first would make it a silent no-op, leaking every shadow dir.
#
# devloop_remove_shadows removes ONLY the paths recorded in that file, and
# only those whose basename matches the shadow shape (devloop-no-*) and that
# are real directories, not symlinks. It never globs, never walks TMPDIR,
# and never touches a dir the recording process did not make. A line is
# honoured only when it is absolute, has no //, /./ or /../ component, and
# its parent resolves (cd -P) to its own literal spelling, so a hostile or
# garbled line cannot steer rm elsewhere; the libs record the physical path.
# A missing
# list file is a no-op. The list file itself is the caller's to remove,
# after the helper (`command -p rm -f "$list"`, as in the trap above).
#
# PATH-independent (B1): when gh sits in the same PATH dir as rm, a check that
# sets PATH to the sans-gh shadow dir resolves rm THROUGH that shadow dir. The
# helper therefore runs LAST in a trap, and every removal is `command -p rm`
# (the system PATH, never the caller's), so deleting a shadow dir cannot break
# the next rm. `pwd -P` and `cd` are builtins; no other external is used.
#
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2-safe: a
# while-read over a file (no process substitution, no mapfile, no arrays).

devloop_remove_shadows() {
    _dsh_list="${1:-}"
    [ -n "$_dsh_list" ] && [ -f "$_dsh_list" ] || return 0
    # bash 3.2's `command -p rm` still runs a HASHED rm: once the caller ran rm
    # through a shadow dir, deleting that dir breaks every later `command -p rm`.
    # Forget that location first; the next lookup searches the system PATH and
    # hashes the real rm, which the caller's trailing `command -p rm` then reuses.
    hash -d rm 2>/dev/null
    while IFS= read -r _dsh_dir || [ -n "$_dsh_dir" ]; do
        # Only absolute, normalized lines: no relative path, no //, /./, /../
        # or trailing /. /.. component (a recorded line must never steer rm
        # out of the dir it names).
        case "$_dsh_dir" in
            /*) ;;
            *) continue ;;
        esac
        case "$_dsh_dir" in
            *//*|*/./*|*/../*|*/.|*/..) continue ;;
        esac
        # Match the BASENAME: a parent dir named devloop-no-* must not make
        # an unrelated child look like a shadow dir.
        case "${_dsh_dir##*/}" in
            devloop-no-*) ;;
            *) continue ;;
        esac
        # The parent must be a real path: if resolving it (cd -P) lands
        # somewhere else than its literal spelling, an intermediate
        # component is a symlink and the dir is not what the line says.
        # The libs record the physical path, so a TMPDIR that is itself a
        # symlink (macOS /var -> /private/var) still matches.
        _dsh_parent="${_dsh_dir%/*}"
        [ -n "$_dsh_parent" ] || continue
        # shellcheck disable=SC1007 # CDPATH= empties CDPATH for this cd alone
        _dsh_real=$(CDPATH= cd -P "${_dsh_parent:?}" 2>/dev/null && pwd -P) || continue
        [ "$_dsh_real" = "$_dsh_parent" ] || continue
        if [ -d "$_dsh_dir" ] && [ ! -L "$_dsh_dir" ]; then
            command -p rm -rf "${_dsh_dir:?}"
        fi
    done < "$_dsh_list"
    unset _dsh_list _dsh_dir _dsh_parent _dsh_real
    return 0
}
