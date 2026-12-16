# shellcheck shell=bash
# lib/origin-slug.sh -- the ONE "which repository is this checkout's CODE repository" answer for every
# repo-scoped `gh` call that acts on pull requests, runs or the REST repo API. SOURCED, not executed: no
# `set -e`/`set -u` here. bash-3.2 safe, no jq, no process substitution. maxine-agents-only (reached cross-plugin
# via `devloop_plugin_root maxine-agents`).
# Why: on a fork whose `origin` has an upstream parent, `gh` resolves its default repository to the PARENT
# unless `gh repo set-default` was run, so a bare `gh pr create|comment|view|checks|merge|list` targets the
# wrong repository. Pinning `-R "<origin slug>"` makes the target the checkout's own origin. This is the CODE
# repository, NOT `kanban.repo` (the tracker, which may be a different repo).
# Slug shape is gh's `-R` shape, `[HOST/]OWNER/REPO`: `owner/repo` for github.com (also ssh.github.com and
# www.github.com), `host/owner/repo` for any other host. Use: gh pr view 41 ${slug:+-R "$slug"} (empty -> no -R).
# API: devloop_origin_slug_parse <url>, devloop_origin_slug [dir] (contracts above each definition).

# _devloop_origin_bounded <seconds> <cmd> [args...] -- run under lib/bounded.sh's
# devloop_bounded (the one shared time box, with its process-group bound): a plain
# `alarm; exec` does not stop a Go program such as gh, which ignores SIGALRM.
# Exit 124 on the bound, 127 when the command cannot be started.
# shellcheck source=/dev/null
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bounded.sh"
_devloop_origin_bounded() {
    devloop_bounded "$@"
}

# _devloop_origin_resolve_host <host> -- the real host behind an ssh Host alias. Prints
# <host> unchanged when ssh is absent, prints no hostname, or <host> looks like an option.
_devloop_origin_resolve_host() {
    local host="$1" ssh_cmd="${MAXINE_AGENTS_ORIGIN_SSH_CMD:-ssh}" real
    case "$host" in ''|-*|*[!A-Za-z0-9._-]*) printf '%s' "$host"; return 0 ;; esac
    command -v "$ssh_cmd" >/dev/null 2>&1 || { printf '%s' "$host"; return 0; }
    real=$(_devloop_origin_bounded 5 "$ssh_cmd" -G "$host" 2>/dev/null </dev/null | awk '/^hostname /{print $2; exit}')
    case "$real" in ''|*[!A-Za-z0-9._-]*) real="$host" ;; esac
    printf '%s' "$real"
}

# _devloop_origin_gh_knows <host> -- rc 0 unless gh is present and has no account on
# <host>. No gh: nothing to judge by, rc 0.
_devloop_origin_gh_knows() {
    local gh_cmd="${MAXINE_AGENTS_ORIGIN_GH_CMD:-gh}"
    command -v "$gh_cmd" >/dev/null 2>&1 || return 0
    _devloop_origin_bounded 15 "$gh_cmd" auth status --hostname "$1" >/dev/null 2>&1 </dev/null
}

# devloop_origin_slug_parse <url>: prints the slug for a remote URL, nothing (rc 1) when it names no two-segment <owner>/<repo>
# path. Handles https/http (userinfo and port tolerated), ssh:// and git:// (port ignored), scp-style `[user@]host:owner/repo`,
# a trailing `/` and `.git`; local paths and file:// URLs print nothing. A host that is not a known GitHub host (an ssh alias)
# is resolved through `ssh -G <host>` first, and a result other than github.com must be a host gh knows (`gh auth status
# --hostname <host>`) or the answer is empty. Test seams: MAXINE_AGENTS_ORIGIN_SSH_CMD / MAXINE_AGENTS_ORIGIN_GH_CMD replace ssh / gh.
devloop_origin_slug_parse() {
    local url="${1:-}" scheme="" rest auth path host first second extra
    case "$url" in
        ''|/*|./*|../*|~*|file://*) return 1 ;;
        *://*)
            scheme="${url%%://*}"
            rest="${url#*://}"
            case "$rest" in */*) ;; *) return 1 ;; esac
            auth="${rest%%/*}"
            path="${rest#*/}"
            host="${auth##*@}"
            case "$scheme" in
                ssh|git|git+ssh|ssh+git) host="${host%%:*}" ;;
            esac
            ;;
        *:*)
            # scp-style: [user@]host:path (no slash before the colon)
            auth="${url%%:*}"
            case "$auth" in */*|*\\*) return 1 ;; esac
            path="${url#*:}"
            host="${auth##*@}"
            ;;
        *) return 1 ;;
    esac
    case "$path" in *\\*|*'?'*|*'#'*) return 1 ;; esac
    path="${path#/}"
    path="${path%/}"
    path="${path%.git}"
    [ -n "$host" ] || return 1
    first="${path%%/*}"
    case "$path" in */*) second="${path#*/}" ;; *) return 1 ;; esac
    case "$second" in */*) extra=1 ;; *) extra="" ;; esac
    [ -z "$extra" ] || return 1
    case "$first$second" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
    [ -n "$first" ] && [ -n "$second" ] || return 1
    case "$host" in
        github.com|www.github.com|ssh.github.com) ;;
        *)
            # an ssh transport may be a Host alias: ask ssh what it really connects to
            case "$scheme" in
                ''|ssh|git+ssh|ssh+git) host=$(_devloop_origin_resolve_host "$host") ;;
            esac
            ;;
    esac
    case "$host" in
        github.com|www.github.com|ssh.github.com) printf '%s/%s\n' "$first" "$second" ;;
        *)
            # a host gh has no account on cannot be pinned: stay silent, gh resolves it
            _devloop_origin_gh_knows "$host" || return 1
            printf '%s/%s/%s\n' "$host" "$first" "$second"
            ;;
    esac
    return 0
}

# devloop_origin_slug [dir]: the slug of `origin` for the checkout at <dir> (default: the current directory), read from the
# configured remote.origin.url (what the remote IS, not a per-machine `insteadOf` rewrite). Prints nothing (rc 1) when there is
# no origin or it does not parse; callers then keep gh's own resolution (no -R) instead of failing.
devloop_origin_slug() {
    local dir="${1:-.}" url
    [ -n "$dir" ] && [ -d "$dir" ] || return 1
    url=$(git -C "$dir" config --get remote.origin.url 2>/dev/null) || return 1
    devloop_origin_slug_parse "$url"
}

# --- web links for a remote branch ------------------------------------------
# A handoff names a branch; its reader needs a link, not a `git fetch` recipe. Built from
# the slug above, never from a hardcoded host or owner:
#   devloop_origin_web_base <slug>              https://github.com/<owner>/<repo> for a
#                                               two-segment slug, https://<host>/<owner>/<repo>
#                                               for a GHE-style three-segment one; rc 1 else
#   devloop_origin_branch_url <slug> <branch>   <base>/tree/<branch>
#   devloop_origin_compare_url <slug> <default> <branch>   <base>/compare/<default>...<branch>
# Branch names keep their `/`; `%`, `#`, `?` and spaces are percent-encoded.
_devloop_urlpath() {
    printf '%s' "${1:-}" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/?/%3F/g'
}

devloop_origin_web_base() {
    local slug="${1:-}" n
    case "$slug" in ''|*[!A-Za-z0-9_.:/-]*) return 1 ;; esac
    n=$(printf '%s' "$slug" | awk -F/ '{print NF}')
    case "$n" in
        2) printf 'https://github.com/%s\n' "$slug" ;;
        3) printf 'https://%s\n' "$slug" ;;
        *) return 1 ;;
    esac
}

devloop_origin_branch_url() {
    local base
    [ -n "${2:-}" ] || return 1
    base=$(devloop_origin_web_base "${1:-}") || return 1
    printf '%s/tree/%s\n' "$base" "$(_devloop_urlpath "$2")"
}

devloop_origin_compare_url() {
    local base
    [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 1
    base=$(devloop_origin_web_base "${1:-}") || return 1
    printf '%s/compare/%s...%s\n' "$base" "$(_devloop_urlpath "$2")" "$(_devloop_urlpath "$3")"
}
