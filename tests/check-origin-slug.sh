#!/bin/bash
# tests/check-origin-slug.sh -- #211: lib/origin-slug.sh, the one place that
# answers "which repository is this checkout's CODE repository" for every
# repo-scoped gh call. On a fork whose origin has an upstream parent, gh's
# own default resolves to the PARENT, so callers pin `-R <origin slug>`.
#
# Covers the URL parser (https, ssh://, scp-style, a GitHub Enterprise host,
# `.git` suffix, userinfo/port, trailing slash, non-remote shapes) and the
# checkout reader (devloop_origin_slug: configured remote.origin.url, no
# origin, not a repo, an insteadOf rewrite).
#
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
lib="$repo_root/plugins/maxine-agents/lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-origin-slug.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

if [ ! -f "$lib" ]; then
    report "lib/origin-slug.sh exists" 1
    echo "check-origin-slug: $fail failed"
    exit 1
fi
# shellcheck source=/dev/null
. "$lib"

# The alias resolver (`ssh -G`) and the host probe (`gh auth status --hostname`) are
# test seams: fake commands, never the real ssh config or the network.
fakes="$tmp/fakes"
mkdir -p "$fakes"
cat >"$fakes/fake-ssh" <<'EOF'
#!/bin/bash
# fake `ssh -G <host>`: an ssh_config with three aliases
h=""
for a in "$@"; do h="$a"; done
echo "user git"
case "$h" in
    github-work) echo "hostname github.com" ;;
    ghe-alias) echo "hostname ghe.example.com" ;;
    mystery-alias) echo "hostname mystery.example.org" ;;
    *) echo "hostname $h" ;;
esac
echo "port 22"
EOF
cat >"$fakes/fake-gh" <<'EOF'
#!/bin/bash
# fake `gh auth status --hostname <host>`: gh is logged in to github.com and ghe.example.com only
echo "$*" >>"${FAKE_GH_LOG:-/dev/null}"
[ "${1:-}" = auth ] && [ "${2:-}" = status ] && [ "${3:-}" = --hostname ] || exit 2
case "${4:-}" in
    github.com|ghe.example.com) exit 0 ;;
esac
echo "You are not logged into any accounts on ${4:-}" >&2
exit 1
EOF
chmod +x "$fakes/fake-ssh" "$fakes/fake-gh"
export MAXINE_AGENTS_ORIGIN_SSH_CMD="$fakes/fake-ssh" MAXINE_AGENTS_ORIGIN_GH_CMD="$fakes/fake-gh"

# want<label> <url> <expected-slug-or-empty>
want() {
    local got rc
    got=$(devloop_origin_slug_parse "$2"); rc=$?
    if [ -z "$3" ]; then
        if [ -z "$got" ] && [ "$rc" -ne 0 ]; then report "$1 -> no slug" 0
        else report "$1 -> expected no slug, got '$got' (rc=$rc)" 1; fi
    else
        if [ "$got" = "$3" ] && [ "$rc" -eq 0 ]; then report "$1 -> $3" 0
        else report "$1 -> expected '$3', got '$got' (rc=$rc)" 1; fi
    fi
}

# --- github.com shapes -------------------------------------------------------
want "https with .git"            "https://github.com/fork-owner/proj.git"          "fork-owner/proj"
want "https without .git"         "https://github.com/fork-owner/proj"              "fork-owner/proj"
want "https trailing slash"       "https://github.com/fork-owner/proj/"             "fork-owner/proj"
want "https with userinfo"        "https://user:tok@github.com/fork-owner/proj.git" "fork-owner/proj"
want "http"                       "http://github.com/fork-owner/proj.git"           "fork-owner/proj"
want "scp-style ssh"              "git@github.com:o/r.git"                          "o/r"
want "scp-style, no user"         "github.com:o/r"                                  "o/r"
want "ssh:// url"                 "ssh://git@github.com/o/r"                        "o/r"
want "ssh:// url with port + .git" "ssh://git@github.com:22/o/r.git"                "o/r"
want "ssh.github.com:443 maps to github.com" "ssh://git@ssh.github.com:443/o/r.git" "o/r"
want "dots, dashes, underscores"  "git@github.com:my-org/some_repo.v2.git"          "my-org/some_repo.v2"
# --- GitHub Enterprise / any other host: host-qualified (gh -R HOST/OWNER/REPO)
want "GHE https"                  "https://ghe.example.com/o/r.git"                 "ghe.example.com/o/r"
want "GHE ssh://"                 "ssh://git@ghe.example.com/o/r"                   "ghe.example.com/o/r"
want "GHE ssh:// with port"       "ssh://git@ghe.example.com:2222/o/r.git"          "ghe.example.com/o/r"
want "GHE scp-style"              "git@ghe.example.com:o/r.git"                     "ghe.example.com/o/r"
# --- ssh Host aliases (#211 review): resolve through `ssh -G`, then map the real host
want "alias -> github.com (scp-style)"   "git@github-work:o/r.git"                 "o/r"
want "alias -> github.com (ssh://)"      "ssh://git@github-work/o/r.git"           "o/r"
want "alias -> GHE host gh knows"        "git@ghe-alias:o/r.git"                   "ghe.example.com/o/r"
want "alias -> GHE host (ssh://, port)"  "ssh://git@ghe-alias:2222/o/r"            "ghe.example.com/o/r"
want "alias -> host gh does not know"    "git@mystery-alias:o/r.git"               ""
want "unknown https host gh does not know" "https://mystery.example.org/o/r.git"   ""
want "unaliased unknown ssh host"        "git@git.unknown.test:o/r.git"            ""
want "github.com never asks ssh or gh"   "git@github.com:o/r.git"                  "o/r"
# ssh absent: the host is kept as is (and then the gh probe judges it)
r=$(MAXINE_AGENTS_ORIGIN_SSH_CMD="$tmp/no-such-ssh" devloop_origin_slug_parse "git@ghe.example.com:o/r.git")
[ "$r" = "ghe.example.com/o/r" ] && report "ssh absent -> host kept as is" 0 || report "ssh absent gave '$r'" 1
r=$(MAXINE_AGENTS_ORIGIN_SSH_CMD="$tmp/no-such-ssh" devloop_origin_slug_parse "git@github-work:o/r.git")
[ -z "$r" ] && report "ssh absent + alias -> not a host gh knows -> no slug" 0 || report "ssh absent alias gave '$r'" 1
# gh absent: nothing to judge by, the mapped host stands
r=$(MAXINE_AGENTS_ORIGIN_GH_CMD="$tmp/no-such-gh" devloop_origin_slug_parse "git@mystery-alias:o/r.git")
[ "$r" = "mystery.example.org/o/r" ] && report "gh absent -> the resolved host stands" 0 || report "gh absent gave '$r'" 1
# the checkout reader and the branch link builder see the same answer
fa="$tmp/fa"
git init -q "$fa"
git -C "$fa" remote add origin "git@github-work:acme/widgets.git"
r=$(devloop_origin_slug "$fa")
[ "$r" = "acme/widgets" ] && report "devloop_origin_slug resolves an alias origin" 0 || report "alias origin gave '$r'" 1
git -C "$fa" remote set-url origin "git@mystery-alias:acme/widgets.git"
r=$(devloop_origin_slug "$fa"); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "an origin on a host gh does not know -> no slug (callers keep gh's own resolution)" 0 || report "unknown-host origin gave '$r' rc=$rc" 1
# branch-push final: no slug -> no link printed
fb="$tmp/fb"
git init -q "$fb"
git -C "$fb" remote add origin "git@mystery-alias:acme/widgets.git"
git -C "$fb" -c user.email=a@b.invalid -c user.name=n commit -q --allow-empty -m init
git -C "$fb" branch -M main
git -C "$fb" branch lane
bare="$tmp/fb-remote.git"
git init -q --bare "$bare"
git -C "$fb" config "url.$bare.insteadOf" "git@mystery-alias:acme/widgets.git"
git -C "$fb" push -q origin main 2>/dev/null
git -C "$fb" remote set-head origin main >/dev/null 2>&1
out=$(cd "$fb" && "$repo_root/plugins/maxine-agents/scripts/branch-push.sh" final lane 2>&1 </dev/null)
case "$out" in
    *"ok: lane"*) case "$out" in *"url="*|*"compare="*) report "final prints no link for an empty slug (got: $out)" 1 ;; *) report "final prints no link for an empty slug" 0 ;; esac ;;
    *) report "final on the unknown-host fixture should answer ok: lane (got: $out)" 1 ;;
esac

# --- things that are not a two-segment remote repository --------------------
want "empty"                      ""                                                ""
want "absolute local path"        "/srv/git/proj.git"                               ""
want "relative local path"        "../origin.git"                                   ""
want "file:// url"                "file:///srv/git/proj.git"                        ""
want "owner only"                 "https://github.com/onlyowner"                    ""
want "three segments (nested group)" "https://gitlab.example.com/g/sub/r.git"       ""
want "host only"                  "https://github.com"                              ""

# --- the checkout reader -----------------------------------------------------
fx="$tmp/fx"
git init -q "$fx"
r=$(devloop_origin_slug "$fx"); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "no origin remote -> no slug" 0 || report "no origin gave '$r' rc=$rc" 1
git -C "$fx" remote add origin "https://github.com/fork-owner/proj.git"
r=$(devloop_origin_slug "$fx")
[ "$r" = "fork-owner/proj" ] && report "origin https URL -> fork-owner/proj" 0 || report "origin read gave '$r'" 1
r=$(cd "$fx" && devloop_origin_slug)
[ "$r" = "fork-owner/proj" ] && report "no argument -> the current directory" 0 || report "cwd read gave '$r'" 1
git -C "$fx" remote add upstream "https://github.com/upstream-owner/proj.git"
r=$(devloop_origin_slug "$fx")
[ "$r" = "fork-owner/proj" ] && report "an upstream remote does not matter, origin does" 0 || report "with upstream gave '$r'" 1
# a per-machine insteadOf rewrite (mirror/proxy) must not change the identity
git -C "$fx" config "url.$tmp/mirror.git.insteadOf" "https://github.com/fork-owner/proj.git"
r=$(devloop_origin_slug "$fx")
[ "$r" = "fork-owner/proj" ] && report "an insteadOf rewrite does not change the slug" 0 || report "insteadOf gave '$r'" 1
git -C "$fx" remote set-url origin "$tmp/origin.git"
r=$(devloop_origin_slug "$fx"); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "a local-path origin -> no slug (callers keep gh's default)" 0 || report "local origin gave '$r'" 1
r=$(devloop_origin_slug "$tmp/not-a-dir"); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "a missing directory -> no slug" 0 || report "missing dir gave '$r'" 1
mkdir -p "$tmp/plain"
r=$(GIT_CEILING_DIRECTORIES="$tmp" devloop_origin_slug "$tmp/plain"); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "a directory that is not a repo -> no slug" 0 || report "non-repo gave '$r'" 1

# LOOP146: web links for a handoff note, built from the slug
r=$(devloop_origin_branch_url "acme/widgets" "feat/x")
[ "$r" = "https://github.com/acme/widgets/tree/feat/x" ] && report "branch url, github.com slug" 0 || report "branch url gave '$r'" 1
r=$(devloop_origin_compare_url "acme/widgets" "main" "feat/x")
[ "$r" = "https://github.com/acme/widgets/compare/main...feat/x" ] && report "compare url, github.com slug" 0 || report "compare url gave '$r'" 1
r=$(devloop_origin_branch_url "ghe.example.com/acme/widgets" "fix-1")
[ "$r" = "https://ghe.example.com/acme/widgets/tree/fix-1" ] && report "branch url, GHE slug" 0 || report "GHE branch url gave '$r'" 1
r=$(devloop_origin_compare_url "ghe.example.com/acme/widgets" "develop" "fix-1")
[ "$r" = "https://ghe.example.com/acme/widgets/compare/develop...fix-1" ] && report "compare url, GHE slug" 0 || report "GHE compare url gave '$r'" 1
r=$(devloop_origin_branch_url "acme/widgets" "a#b%c")
[ "$r" = "https://github.com/acme/widgets/tree/a%23b%25c" ] && report "branch url percent-encodes # and %" 0 || report "encoded url gave '$r'" 1
r=$(devloop_origin_branch_url "" "x"); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "no slug -> no url" 0 || report "empty slug gave '$r'" 1
r=$(devloop_origin_branch_url "acme/widgets" ""); rc=$?
{ [ -z "$r" ] && [ "$rc" -ne 0 ]; } && report "no branch -> no url" 0 || report "empty branch gave '$r'" 1

# LOOP157 (#254 item 3): with no timeout/gtimeout on PATH (stock macOS), the bound falls back
# to perl, which forks the command into its own process group and TERM/KILLs it, instead of
# running unbounded (a plain alarm+exec does not stop a program that ignores SIGALRM, like gh)
pbin="$tmp/perl-only-bin"; mkdir -p "$pbin"
for t in perl sleep; do p=$(command -v "$t" 2>/dev/null) && ln -s "$p" "$pbin/$t"; done
# a command that ignores SIGALRM, like a Go binary (gh): a plain alarm+exec cannot stop it
printf '#!%s\n$SIG{ALRM} = "IGNORE"; sleep 10;\n' "$(command -v perl)" > "$pbin/alrm-proof"; chmod +x "$pbin/alrm-proof"
if [ -x "$pbin/perl" ] && [ -x "$pbin/sleep" ]; then
    SECONDS=0
    ( PATH="$pbin"; _devloop_origin_bounded 1 sleep 10 ); brc=$?
    took=$SECONDS
    { [ "$brc" -ne 0 ] && [ "$took" -lt 6 ]; } && report "bound without timeout/gtimeout stops a hung command (rc $brc, ${took}s)" 0 \
        || report "bound without timeout/gtimeout ran ${took}s (rc $brc)" 1
    ( PATH="$pbin"; _devloop_origin_bounded 5 sleep 0 ); brc=$?
    [ "$brc" -eq 0 ] && report "...and passes a quick command's rc 0 through" 0 || report "quick command under the perl bound gave rc $brc" 1
    SECONDS=0
    ( PATH="$pbin"; _devloop_origin_bounded 1 alrm-proof ); brc=$?
    took=$SECONDS
    { [ "$brc" -eq 124 ] && [ "$took" -lt 6 ]; } && report "...and stops a command that ignores SIGALRM (rc $brc, ${took}s)" 0 \
        || report "a command ignoring SIGALRM ran ${took}s under the perl bound (rc $brc)" 1
    ( PATH="$pbin"; _devloop_origin_bounded 2 no-such-command-xyz ) 2>/dev/null; brc=$?
    [ "$brc" -ne 0 ] && report "...and a command that cannot start is not a success (rc $brc)" 0 || report "a missing command under the perl bound gave rc 0" 1
else
    report "fixture: perl and sleep found for the perl-bound case" 1
fi

echo "check-origin-slug: $fail failed"
[ "$fail" -eq 0 ] && exit 0
exit 1
