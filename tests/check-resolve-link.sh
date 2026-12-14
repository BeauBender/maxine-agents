#!/bin/bash
# tests/check-resolve-link.sh -- selftest for
# plugins/maxine-agents/lib/resolve-link.sh (LOOP32), the one place that answers
# "where does this symlink chain physically end?" for adopt-apply.sh (is
# CLAUDE.md a link out of the repo?) and init-generate.sh (would an
# AGENTS.md -> CLAUDE.md bridge loop?).
#
# Pinned: every spelling of a link target resolves to the same physical file
# (relative, ./relative, absolute, multi-hop), a ".." after a symlinked
# directory is resolved on disk and not as text, a dangling link in a real
# directory still yields the path it names, and a loop, an over-long chain or
# an unresolvable directory fails (rc 1) rather than guessing.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
lib="$repo_root/plugins/maxine-agents/lib/resolve-link.sh"
. "$script_dir/lib/hermetic-git.sh"

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

[ -f "$lib" ] || { bad "FATAL — $lib missing"; echo "check-resolve-link: $fails FAILED"; exit 1; }
# shellcheck source=/dev/null
. "$lib"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/check-resolve-link-XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${scratch:?}"' EXIT
phys=$(cd "${scratch:?}" && pwd -P) || exit 1

# _eq <label> <path> <expected-physical-path>
_eq() {
    local got rc
    got=$(devloop_resolve_link "$2"); rc=$?
    if [ "$rc" -eq 0 ] && [ "$got" = "$3" ]; then ok "$1"; else bad "$1: rc=$rc got '$got' want '$3'"; fi
}
# _fails <label> <path>
_fails() {
    local got rc
    got=$(devloop_resolve_link "$2" 2>/dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then ok "$1"; else bad "$1: expected a failure, got '$got'"; fi
}

mkdir -p "$scratch/d" "$scratch/other"
printf 'x\n' > "$scratch/real.md"

_eq "a regular file resolves to itself" "$scratch/real.md" "$phys/real.md"
_eq "a not-yet-existing file in a real directory resolves to its path" "$scratch/absent.md" "$phys/absent.md"
ln -s real.md "$scratch/l-rel"
_eq "a relative link" "$scratch/l-rel" "$phys/real.md"
ln -s ./real.md "$scratch/l-dot"
_eq "a ./ link resolves like the plain one" "$scratch/l-dot" "$phys/real.md"
ln -s "$phys/real.md" "$scratch/l-abs"
_eq "an absolute link" "$scratch/l-abs" "$phys/real.md"
ln -s l-rel "$scratch/hop2"; ln -s hop2 "$scratch/hop3"
_eq "a three-hop chain" "$scratch/hop3" "$phys/real.md"
ln -s AGENTS.md "$scratch/l-dangling"
_eq "a dangling link in a real directory yields the path it names" "$scratch/l-dangling" "$phys/AGENTS.md"
ln -s ./AGENTS.md "$scratch/l-dangling-dot"
_eq "...whichever way it is spelled (./)" "$scratch/l-dangling-dot" "$phys/AGENTS.md"

# a ".." after a symlinked directory is resolved on disk: d/dl -> other/sub,
# link d/up -> dl/../real.md means other/real.md, not d/../real.md.
mkdir -p "$scratch/other/sub"; printf 'o\n' > "$scratch/other/real.md"
ln -s ../other/sub "$scratch/d/dl"
ln -s dl/../real.md "$scratch/d/up"
_eq "a .. after a symlinked directory is resolved on disk, not as text" "$scratch/d/up" "$phys/other/real.md"

# failures: a loop, an over-long chain, an unresolvable directory
ln -s loop-b "$scratch/loop-a"; ln -s loop-a "$scratch/loop-b"
_fails "a link loop fails" "$scratch/loop-a"
prev="real.md"; i=0
while [ "$i" -lt 45 ]; do i=$((i + 1)); ln -s "$prev" "$scratch/chain-$i"; prev="chain-$i"; done
_fails "a chain longer than the cap fails" "$scratch/chain-45"
ln -s /nonexistent-dir-for-resolve-link/x "$scratch/l-nodir"
_fails "a dangling link into a directory that does not exist fails" "$scratch/l-nodir"

echo ""
echo "check-resolve-link: $total check(s), $fails failed"
[ "$fails" -eq 0 ] && exit 0
exit 1
