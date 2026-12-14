#!/bin/bash
# tests/check-no-gh-path.sh -- selftest for tests/lib/no-gh-path.sh
# (LOOP73): manufactured gh-absence must hold even when a real gh sits in
# a PATH entry (the GitHub-runner condition that broke 5 checks on the
# first real-runner suite execution), and must not cost anything on a
# gh-less box.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/shadow-dirs.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-gh-path-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# Every shadow dir this run makes is recorded in shadow_list (the libs append
# to it; subshells and bash -c children inherit the exported name). The trap
# removes exactly those dirs, never a glob. Set after hermetic-git.sh, which
# scrubs inherited MAXINE_AGENTS_* vars.
shadow_list="$tmp/shadows.list"
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -rf "${tmp:?}"' EXIT
# Run-private TMPDIR: every shadow dir a case makes lands here (or in a
# per-case TMPDIR below), so the leftover assertion at the end looks at the
# directories themselves, not at the list the libs write.
shadow_tmp="$tmp/shadow-tmp"
mkdir -p "$shadow_tmp"
TMPDIR="$shadow_tmp"
export TMPDIR

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

# 1. Runner emulation: a "system" dir carrying git-adjacent tools AND a
# real-looking gh, pinned into PATH. The lib must yield a PATH where gh is
# gone but the other tools still resolve from that same entry.
sysdir="$tmp/sysbin"
mkdir -p "$sysdir"
printf '#!/bin/sh\necho "gh version 99 (test stub)"\nexit 4\n' > "$sysdir/gh"
printf '#!/bin/sh\necho "canary-tool ran"\n' > "$sysdir/devloop-canary-tool"
chmod +x "$sysdir/gh" "$sysdir/devloop-canary-tool"

probe_out=$(PATH="$sysdir:$PATH" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    . "$1/lib/no-gh-path.sh"
    PATH="$MAXINE_AGENTS_PATH_SANS_GH"
    if command -v gh >/dev/null 2>&1; then echo "GH_PRESENT $(command -v gh)"; else echo "GH_ABSENT"; fi
    command -v git >/dev/null 2>&1 && echo "GIT_OK" || echo "GIT_LOST"
    devloop-canary-tool 2>/dev/null || echo "CANARY_LOST"
' _ "$script_dir")

case "$probe_out" in
    *GH_ABSENT*) report "gh is absent under MAXINE_AGENTS_PATH_SANS_GH despite a gh-bearing PATH entry" 0 ;;
    *) report "gh should be absent under MAXINE_AGENTS_PATH_SANS_GH (got: $probe_out)" 1 ;;
esac
case "$probe_out" in
    *GIT_OK*) report "git still resolves under the filtered PATH" 0 ;;
    *) report "git must still resolve (got: $probe_out)" 1 ;;
esac
case "$probe_out" in
    *"canary-tool ran"*) report "non-gh tools from the SAME shadowed entry still resolve" 0 ;;
    *) report "the shadowed entry's other tools must still resolve (got: $probe_out)" 1 ;;
esac

# 2. Layering: a fake-gh shim dir prepended to the filtered PATH wins --
# the idiom every issues-mode fixture section uses.
shim="$tmp/shim"
mkdir -p "$shim"
printf '#!/bin/sh\necho "fake-gh answered"\n' > "$shim/gh"
chmod +x "$shim/gh"
layer_out=$(PATH="$sysdir:$PATH" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    . "$1/lib/no-gh-path.sh"
    PATH="$2:$MAXINE_AGENTS_PATH_SANS_GH"
    gh 2>/dev/null
' _ "$script_dir" "$shim")
case "$layer_out" in
    *"fake-gh answered"*) report "a prepended fake-gh shim layers over the gh-free base" 0 ;;
    *) report "fake-gh shim should win over the filtered base (got: $layer_out)" 1 ;;
esac

# 3. Fast path: with no gh anywhere in a minimal PATH, the lib returns it
# unchanged (no shadow dirs built).
mkdir -p "$tmp/empty-bin"
fast_out=$(PATH="$tmp/empty-bin" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    . "$1/lib/no-gh-path.sh"
    printf "%s" "$MAXINE_AGENTS_PATH_SANS_GH"
' _ "$script_dir")
[ "$fast_out" = "$tmp/empty-bin" ] \
    && report "gh-less PATH passes through unchanged (fast path)" 0 \
    || report "expected pass-through PATH '$tmp/empty-bin', got '$fast_out'" 1

# 4. Stale shadow survives PID reuse (LOOP215). A shadow dir left by an
# earlier process can sit at the name a later process would pick. The
# shell below is a fresh bash, so its `$$` is the PID the library reads;
# it pre-creates that process's `.1` shadow with a dangling canary link,
# then sources the lib. The lib must not reuse that dir: the canary has to
# resolve to the real tool in the gh-bearing entry.
stale_tmp="$tmp/stale-tmp"
mkdir -p "$stale_tmp"
stale_out=$(TMPDIR="$stale_tmp" PATH="$sysdir:$PATH" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    mkdir -p "$TMPDIR/devloop-no-gh.$$.1"
    ln -s "$TMPDIR/vanished/devloop-canary-tool" "$TMPDIR/devloop-no-gh.$$.1/devloop-canary-tool"
    . "$1/lib/no-gh-path.sh"
    PATH="$MAXINE_AGENTS_PATH_SANS_GH"
    devloop-canary-tool 2>/dev/null || echo "CANARY_LOST"
    rm -rf "$TMPDIR/devloop-no-gh.$$.1"
' _ "$script_dir")
case "$stale_out" in
    *"canary-tool ran"*) report "a stale shadow dir from a reused PID does not hide the shadowed entry's tools" 0 ;;
    *) report "stale shadow dir must not be reused (got: $stale_out)" 1 ;;
esac

# 5. TMPDIR does not exist yet (LOOP215 r1). mktemp -d cannot make a shadow
# under a missing parent, so the lib creates TMPDIR first: gh stays absent
# and the entry's other tools still resolve from the shadow dir.
notyet_tmp="$tmp/notyet/sub"
notyet_out=$(TMPDIR="$notyet_tmp" PATH="$sysdir:$PATH" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    . "$1/lib/no-gh-path.sh"
    PATH="$MAXINE_AGENTS_PATH_SANS_GH"
    if command -v gh >/dev/null 2>&1; then echo "GH_PRESENT $(command -v gh)"; else echo "GH_ABSENT"; fi
    devloop-canary-tool 2>/dev/null || echo "CANARY_LOST"
' _ "$script_dir" 2>&1)
case "$notyet_out" in
    *GH_ABSENT*) report "gh is absent when TMPDIR does not exist yet" 0 ;;
    *) report "gh must be absent when TMPDIR does not exist yet (got: $notyet_out)" 1 ;;
esac
case "$notyet_out" in
    *"canary-tool ran"*) report "the other tools of the shadowed entry resolve when TMPDIR does not exist yet" 0 ;;
    *) report "the shadowed entry's other tools must resolve when TMPDIR does not exist yet (got: $notyet_out)" 1 ;;
esac

# 6. TMPDIR is unusable (LOOP215 r1): a regular file, so no shadow dir can
# be made under it. The gh-bearing entry is DROPPED, never kept: gh stays
# absent, and the lib warns on stderr (captured here via 2>&1).
blocked_tmp="$tmp/not-a-dir"
printf 'not a directory\n' > "$blocked_tmp"
blocked_out=$(TMPDIR="$blocked_tmp" PATH="$sysdir:$PATH" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    . "$1/lib/no-gh-path.sh"
    PATH="$MAXINE_AGENTS_PATH_SANS_GH"
    if command -v gh >/dev/null 2>&1; then echo "GH_PRESENT $(command -v gh)"; else echo "GH_ABSENT"; fi
' _ "$script_dir" 2>&1)
case "$blocked_out" in
    *GH_ABSENT*) report "gh is absent when no shadow dir can be made (entry dropped)" 0 ;;
    *) report "gh must not be re-added when no shadow dir can be made (got: $blocked_out)" 1 ;;
esac
case "$blocked_out" in
    *"no-gh-path:"*) report "the lib warns on stderr when it drops an entry" 0 ;;
    *) report "expected a no-gh-path warning on stderr (got: $blocked_out)" 1 ;;
esac

# 7. Every entry dropped (LOOP217, N1): the only PATH entry holds gh and no
# shadow dir can be made. The result must be a path that does not exist,
# never empty: an empty PATH makes bash search the cwd, so a gh there would
# run. The sentinel must not exist on disk. The bin dir carries gh plus
# symlinks to the tools the lib itself calls, so the drop comes from the
# unusable TMPDIR and nothing else.
alldrop_bin="$tmp/alldrop-bin"
mkdir -p "$alldrop_bin"
cp "$sysdir/gh" "$alldrop_bin/gh"
for t in mkdir mktemp ln rm printf; do
    tp=$(command -v "$t") && ln -s "$tp" "$alldrop_bin/$t"
done
all_dropped=$(TMPDIR="$blocked_tmp" PATH="$alldrop_bin" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    . "$1/lib/no-gh-path.sh"
    printf "%s" "$MAXINE_AGENTS_PATH_SANS_GH"
' _ "$script_dir" 2>/dev/null)
[ "$all_dropped" = "/nonexistent-devloop-no-gh" ] \
    && report "all-dropped PATH becomes /nonexistent-devloop-no-gh, not empty" 0 \
    || report "all-dropped PATH must be /nonexistent-devloop-no-gh (got '$all_dropped')" 1
[ -e "$all_dropped" ] \
    && report "the all-dropped sentinel path must not exist" 1 \
    || report "the all-dropped sentinel path does not exist" 0

# 8. set -e survival (LOOP217, N2): a caller under errexit with an unusable
# TMPDIR must reach the drop path, not die on the bare mkdir -p. Same
# condition as case 6, run with errexit on.
errexit_out=$(TMPDIR="$blocked_tmp" PATH="$alldrop_bin" MAXINE_AGENTS_PATH_SANS_GH="" /bin/bash -c '
    set -e
    . "$1/lib/no-gh-path.sh"
    echo "SURVIVED $MAXINE_AGENTS_PATH_SANS_GH"
' _ "$script_dir" 2>/dev/null)
case "$errexit_out" in
    "SURVIVED /nonexistent-devloop-no-gh") report "set -e caller survives an unusable TMPDIR and gets the sentinel" 0 ;;
    *) report "set -e caller must survive the lib (got: $errexit_out)" 1 ;;
esac

# 9. Leftover check (LOOP217): test the EFFECT, not the list. The cases above
# made shadow dirs under shadow_tmp, stale_tmp and notyet_tmp (the stale
# case removes its own hand-made dir). Count them first so the assertion is
# not vacuous, call the caller's helper, then count again: nothing named
# devloop-no-* may remain in any of those dirs.
count_shadows() {
    _cs_n=0
    for _cs_d in "$@"; do
        for _cs_e in "$_cs_d"/devloop-no-*; do
            if [ -e "$_cs_e" ] || [ -L "$_cs_e" ]; then
                _cs_n=$((_cs_n + 1))
            fi
        done
    done
    echo "$_cs_n"
}
before=$(count_shadows "$shadow_tmp" "$stale_tmp" "$notyet_tmp")
[ "$before" -gt 0 ] \
    && report "the run made shadow dirs ($before) before cleanup" 0 \
    || report "the run must make shadow dirs for the leftover check to mean anything" 1
devloop_remove_shadows "$shadow_list"
after=$(count_shadows "$shadow_tmp" "$stale_tmp" "$notyet_tmp")
[ "$after" -eq 0 ] \
    && report "no devloop-no-* shadow dir of this run is left behind" 0 \
    || report "$after devloop-no-* shadow dir(s) of this run were left behind" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-no-gh-path: ok (all checks passed)"
    exit 0
else
    echo "check-no-gh-path: $fail check(s) FAILED" >&2
    exit 1
fi
