# shellcheck shell=bash
# plugins/maxine-agents/lib/resolve-link.sh -- devloop_resolve_link: where a symlink chain PHYSICALLY ends.
# SOURCED, not executed; no set -e/-u here (it would leak into the caller's shell).
# Two scripts need the answer and must agree on it: adopt-apply.sh (a CLAUDE.md link is written through only
# when it ends inside the repo) and init-generate.sh (an AGENTS.md -> CLAUDE.md bridge is created only when
# CLAUDE.md does not itself end at AGENTS.md -- the pair would loop -- and does not leave the repo). Comparing
# the link TEXT is not enough: `./AGENTS.md`, an absolute target and a multi-hop chain all end in the same place.
#   devloop_resolve_link <path>
#       prints the physical path the chain ends at (the last component need not
#       exist: a dangling link in a real directory yields the path it names).
#       rc 1 on a loop, a chain longer than 40 hops, or a directory that cannot
#       be entered. Compare the result against a `pwd -P` root.
# bash-3.2 / BSD safe: no `readlink -f`, no `realpath`, no associative arrays, no mapfile, no process substitution.

devloop_resolve_link() {
    local p="$1" l d n=0
    while [ -L "$p" ]; do
        n=$((n + 1)); [ "$n" -le 40 ] || return 1
        l=$(readlink "$p") || return 1
        case "$l" in
            /*) p="$l" ;;
            *) p="$(dirname "$p")/$l" ;;
        esac
    done
    # cd -P: a ".." after a symlinked directory is resolved on disk, not as
    # text, or a crafted chain would be judged inside the repo
    d=$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P) || return 1
    printf '%s/%s' "$d" "$(basename "$p")"
}
