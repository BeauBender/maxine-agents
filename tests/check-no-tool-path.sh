#!/bin/bash
# tests/check-no-tool-path.sh -- selftest for tests/lib/no-tool-path.sh
# (LOOP76; mktemp shadow dirs, fail-closed drops, and caller-side cleanup
# from LOOP217, the sibling of LOOP215's no-gh-path fix).
#
# Covers: the basic absence + layering, a stale leftover dir at the name an
# earlier PID would have used (never reused), a TMPDIR that does not exist
# yet, an unusable TMPDIR (entry dropped, never kept; sentinel PATH when
# every entry drops), set -e survival, and that a run leaves no
# devloop-no-* dir of its own behind.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/no-tool-path.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-no-tool-path-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
# the shadow-dir hardening refuses a line whose parent is not its physical path; on macOS
# $TMPDIR is under /var -> /private/var, so resolve the scratch root once
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# Every shadow dir this run makes is recorded in shadow_list (the lib appends
# to it; $(...) subshells and bash -c children inherit the exported name).
# The trap removes exactly those dirs, never a glob. Set after
# hermetic-git.sh, which scrubs inherited MAXINE_AGENTS_* vars.
shadow_list="$tmp/shadows.list"
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -rf "${tmp:?}"' EXIT
# Run-private TMPDIR: every shadow dir a case makes lands here (or in a
# per-case TMPDIR below), so the leftover assertion at the end looks at the
# directories themselves, not at the list the lib writes.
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

# A hermetic "system" bin dir: a jq stub and a canary tool, plus symlinks to
# the tools the lib and the children need (mkdir, mktemp, ln, rm, git). With
# PATH pinned to this dir alone, nothing from the box leaks into the cases.
bin="$tmp/bin"
mkdir -p "$bin"
printf '#!/bin/sh\necho "jq stub ran"\nexit 4\n' > "$bin/jq"
printf '#!/bin/sh\necho "canary-tool ran"\n' > "$bin/devloop-canary-tool"
chmod +x "$bin/jq" "$bin/devloop-canary-tool"
for t in mkdir mktemp ln rm git; do
    tp=$(command -v "$t")
    if [ -n "$tp" ]; then
        ln -s "$tp" "$bin/$t"
    fi
done

# 1. Basic absence: jq is gone from the printed PATH, git and the canary
# from the SAME shadowed entry still resolve.
nojq=$(PATH="$bin" /bin/bash -c '. "$1/lib/no-tool-path.sh"; devloop_path_sans_tool jq' _ "$script_dir")
if devloop_path_has_tool "$nojq" jq; then
    report "jq is absent under the printed PATH" 1
else
    report "jq is absent under the printed PATH" 0
fi
devloop_path_has_tool "$nojq" git \
    && report "git still resolves under the sans-jq PATH" 0 \
    || report "git must still resolve under the sans-jq PATH" 1
canary_out=$(PATH="$nojq" /bin/bash -c 'devloop-canary-tool 2>/dev/null || echo CANARY_LOST')
case "$canary_out" in
    *"canary-tool ran"*) report "the shadowed entry's other tools still resolve" 0 ;;
    *) report "the shadowed entry's other tools must resolve (got: $canary_out)" 1 ;;
esac

# 2. Stale leftover at the old PID-named location (LOOP217). The child
# pre-creates the dir the pre-LOOP217 scheme would have picked for its own
# PID, with a dangling canary link inside it, then runs the lib. The lib must
# not reuse that dir: the canary still resolves and the stale dir does not
# appear in the printed PATH.
stale_tmp="$tmp/stale-tmp"
mkdir -p "$stale_tmp"
stale_out=$(TMPDIR="$stale_tmp" PATH="$bin" /bin/bash -c '
    stale="$TMPDIR/devloop-no-jq.$$.1"
    mkdir -p "$stale"
    ln -s "$TMPDIR/vanished/devloop-canary-tool" "$stale/devloop-canary-tool"
    . "$1/lib/no-tool-path.sh"
    nojq=$(devloop_path_sans_tool jq)
    case ":$nojq:" in
        (*":$stale:"*) echo "REUSED_STALE" ;;
    esac
    PATH="$nojq" devloop-canary-tool 2>/dev/null || echo "CANARY_LOST"
    rm -rf "$stale"
' _ "$script_dir" 2>&1)
case "$stale_out" in
    *REUSED_STALE*) report "a stale PID-named shadow dir is never reused" 1 ;;
    *) report "a stale PID-named shadow dir is never reused" 0 ;;
esac
case "$stale_out" in
    *"canary-tool ran"*) report "a stale shadow dir does not hide the shadowed entry's tools" 0 ;;
    *) report "a stale shadow dir must not hide the tools (got: $stale_out)" 1 ;;
esac

# 3. TMPDIR does not exist yet (LOOP217). The lib creates TMPDIR before the
# mktemp call, so the shadow dir lands under it and the tools still resolve.
notyet_tmp="$tmp/notyet/sub"
notyet_out=$(TMPDIR="$notyet_tmp" PATH="$bin" /bin/bash -c '
    . "$1/lib/no-tool-path.sh"
    devloop_path_sans_tool jq
' _ "$script_dir" 2>&1)
case "$notyet_out" in
    "$notyet_tmp"/devloop-no-jq.*) report "the shadow dir is made under a TMPDIR that did not exist yet" 0 ;;
    *) report "expected a shadow under the not-yet TMPDIR (got: $notyet_out)" 1 ;;
esac
[ -d "$notyet_tmp" ] && report "the not-yet TMPDIR was created" 0 \
    || report "the not-yet TMPDIR must be created" 1
if devloop_path_has_tool "$notyet_out" jq; then
    report "jq is absent when TMPDIR did not exist yet" 1
else
    report "jq is absent when TMPDIR did not exist yet" 0
fi

# 4. TMPDIR is unusable (LOOP217): a regular file, so no shadow dir can be
# made under it. The jq-bearing entry is DROPPED with a stderr warning, never
# kept, and since every entry is dropped the printed PATH is the sentinel
# that does not exist, never empty (an empty PATH would search the cwd).
blocked_tmp="$tmp/not-a-dir"
printf 'not a directory\n' > "$blocked_tmp"
blocked_out=$(TMPDIR="$blocked_tmp" PATH="$bin" /bin/bash -c '
    . "$1/lib/no-tool-path.sh"
    devloop_path_sans_tool jq
' _ "$script_dir" 2>"$tmp/blocked.err")
blocked_err=$(cat "$tmp/blocked.err")
[ "$blocked_out" = "/nonexistent-devloop-no-jq" ] \
    && report "every entry dropped gives the sentinel PATH, not an empty one" 0 \
    || report "expected the sentinel PATH /nonexistent-devloop-no-jq (got '$blocked_out')" 1
[ -e "$blocked_out" ] \
    && report "the sentinel path must not exist" 1 \
    || report "the sentinel path does not exist" 0
if devloop_path_has_tool "$blocked_out" jq; then
    report "jq is absent when no shadow dir can be made" 1
else
    report "jq is absent when no shadow dir can be made" 0
fi
case "$blocked_err" in
    *"no-tool-path:"*) report "the lib warns on stderr when it drops an entry" 0 ;;
    *) report "expected a no-tool-path warning on stderr (got: $blocked_err)" 1 ;;
esac

# 4b. A jq in the cwd does not run under the sentinel PATH: nothing on the
# printed PATH resolves to it, because the sentinel is not a directory.
cwdbin="$tmp/cwdbin"
mkdir -p "$cwdbin"
printf '#!/bin/sh\necho "cwd jq ran"\n' > "$cwdbin/jq"
chmod +x "$cwdbin/jq"
if ( cd "$cwdbin" && devloop_path_has_tool "$blocked_out" jq ); then
    report "a jq in the cwd is not found under the sentinel PATH" 1
else
    report "a jq in the cwd is not found under the sentinel PATH" 0
fi

# 5. set -e survival (LOOP217): a caller under errexit with an unusable TMPDIR
# must reach the drop path, not die on the bare mkdir -p. The function is
# called DIRECTLY in the errexit shell, not inside $( ): bash does not
# inherit errexit into command substitutions by default, so a $( ) call
# would never exercise the lib under set -e.
errexit_out=$(TMPDIR="$blocked_tmp" PATH="$bin" /bin/bash -c '
    set -e
    . "$1/lib/no-tool-path.sh"
    devloop_path_sans_tool jq > "$2"
    IFS= read -r nojq < "$2"
    echo "SURVIVED $nojq"
' _ "$script_dir" "$tmp/errexit.out" 2>/dev/null)
case "$errexit_out" in
    "SURVIVED /nonexistent-devloop-no-jq") report "set -e caller survives an unusable TMPDIR and gets the sentinel" 0 ;;
    *) report "set -e caller must survive the lib (got: $errexit_out)" 1 ;;
esac

# 6. The cleanup helper removes only recorded shadow dirs. An unrelated dir
# that is not on the list, and is not a shadow shape, must survive it.
keep_dir="$tmp/unrelated-dir"
mkdir -p "$keep_dir"
keep_list="$tmp/keep.list"
printf '%s\n' "$keep_dir" > "$keep_list"
devloop_remove_shadows "$keep_list"
[ -d "$keep_dir" ] && report "the cleanup helper leaves an unrelated dir alone" 0 \
    || report "the cleanup helper must not remove an unrelated dir" 1

# 7. Hardening of the cleanup helper (LOOP217 security pass). A recorded line
# that is relative, carries a `..`, `.` or `//` component, or sits under a
# symlinked parent must be KEPT, even though its basename has the shadow
# shape: otherwise a hostile or garbled list could steer rm elsewhere.
hard="$tmp/hard"
mkdir -p "$hard/real/devloop-no-dotdot" "$hard/other/devloop-no-via-link" \
    "$hard/real/devloop-no-plain" "$hard/real/devloop-no-dot" "$hard/real/devloop-no-dslash"
ln -s "$hard/other" "$hard/linkparent"
# Relative path, run from inside $hard.
hard_list="$hard/hard.list"
{
    printf '%s\n' "$hard/real/../real/devloop-no-dotdot"
    printf '%s\n' "$hard/linkparent/devloop-no-via-link"
    printf '%s\n' "$hard/real/./devloop-no-dot"
    printf '%s\n' "$hard/real//devloop-no-dslash"
    printf '%s\n' "real/devloop-no-plain"
} > "$hard_list"
( cd "$hard" && devloop_remove_shadows "$hard_list" )
for kept in real/devloop-no-dotdot other/devloop-no-via-link real/devloop-no-dot \
    real/devloop-no-dslash real/devloop-no-plain; do
    [ -d "$hard/$kept" ] \
        && report "hardening: the unsafe recorded line for $kept is kept" 0 \
        || report "hardening: $kept must NOT be removed through an unsafe line" 1
done
# The same helper still removes a clean, absolute, real-parent line.
printf '%s\n' "$hard/real/devloop-no-plain" > "$hard_list"
devloop_remove_shadows "$hard_list"
[ -d "$hard/real/devloop-no-plain" ] \
    && report "hardening: a clean absolute line is removed" 1 \
    || report "hardening: a clean absolute line is removed" 0

# 8. An unwritable MAXINE_AGENTS_SHADOW_LIST (LOOP217 security pass): the lib's
# redirection error must not reach stderr and a set -e caller must survive.
unw_err="$tmp/unw.err"
unw_out=$(MAXINE_AGENTS_SHADOW_LIST=/nonexistent/x PATH="$bin" /bin/bash -c '
    set -e
    . "$1/lib/no-tool-path.sh"
    devloop_path_sans_tool jq > "$2"
    echo SURVIVED
' _ "$script_dir" "$tmp/unw.path" 2>"$unw_err")
unw_text=$(cat "$unw_err")
[ "$unw_out" = "SURVIVED" ] \
    && report "an unwritable MAXINE_AGENTS_SHADOW_LIST does not fail a set -e caller" 0 \
    || report "an unwritable list must not fail the caller (got: $unw_out)" 1
[ -z "$unw_text" ] \
    && report "an unwritable MAXINE_AGENTS_SHADOW_LIST prints no error text" 0 \
    || report "expected no stderr for an unwritable list (got: $unw_text)" 1
# That child made a shadow it could not record; remove it by name from the
# path the child printed (it is under shadow_tmp and ours to clean).
if [ -f "$tmp/unw.path" ]; then
    IFS= read -r unw_path < "$tmp/unw.path"
    unw_path="${unw_path%%:*}"
    case "${unw_path##*/}" in
        devloop-no-*) [ -d "$unw_path" ] && [ ! -L "$unw_path" ] && rm -rf "${unw_path:?}" ;;
    esac
fi

# 9. Repo-level guard (LOOP217 r1): every tests/check-*.sh that SOURCES
# no-gh-path.sh or no-tool-path.sh must also reference devloop_remove_shadows,
# or its shadow dirs leak. unwired_checks <dir> prints the offenders. It is
# proved on a probe dir first (a sourcing check with no cleanup MUST be
# reported, a wired one must not), then run on the real tests/ dir.
unwired_checks() {
    for _uc_f in "$1"/check-*.sh; do
        [ -f "$_uc_f" ] || continue
        if grep -Eq '^[[:space:]]*(\.|source)[[:space:]].*(no-gh-path|no-tool-path)\.sh' "$_uc_f"; then
            grep -q 'devloop_remove_shadows' "$_uc_f" || echo "${_uc_f##*/}"
        fi
    done
}
# B1 (LOOP217 r2): the EXIT trap must END with the helper call, followed only
# by the list removal. The helper deletes the shadow dir a global
# PATH="$MAXINE_AGENTS_PATH_SANS_GH" resolves rm through, so any cleanup after it
# would fail. badtrap_checks <dir> prints every check whose trap line that
# mentions the helper does not end that way. The two lib selftests keep their
# list inside their own temp dir and are exempt by name.
badtrap_checks() {
    for _bt_f in "$1"/check-*.sh; do
        [ -f "$_bt_f" ] || continue
        case "${_bt_f##*/}" in
            check-no-gh-path.sh|check-no-tool-path.sh) continue ;;
        esac
        grep -Eq '^[[:space:]]*(\.|source)[[:space:]].*(no-gh-path|no-tool-path)\.sh' "$_bt_f" || continue
        _bt_n=$(grep -c "^trap .*devloop_remove_shadows" "$_bt_f")
        _bt_ok=$(grep -Ec "^trap '.*devloop_remove_shadows \"[^\"]*\"(; command -p rm -f \"[^\"]*\")?' EXIT\$" "$_bt_f")
        if [ "$_bt_n" -eq 0 ] || [ "$_bt_n" -ne "$_bt_ok" ]; then
            echo "${_bt_f##*/}"
        fi
    done
}
probe="$tmp/guard-probe"
mkdir -p "$probe"
printf '#!/bin/bash\n. "$script_dir/lib/hermetic-git.sh"\n. "$script_dir/lib/no-gh-path.sh"\n' > "$probe/check-probe-bad.sh"
printf '#!/bin/bash\n. "$script_dir/lib/no-tool-path.sh"\n' > "$probe/check-probe-bad-tool.sh"
printf '#!/bin/bash\n. "$script_dir/lib/no-gh-path.sh"\ntrap '"'"'devloop_remove_shadows "$l"'"'"' EXIT\n' > "$probe/check-probe-good.sh"
printf '#!/bin/bash\n# mentions tests/lib/no-gh-path.sh in a comment only\n' > "$probe/check-probe-mention.sh"
probe_hits=$(unwired_checks "$probe" | tr '\n' ' ')
[ "$probe_hits" = "check-probe-bad-tool.sh check-probe-bad.sh " ] \
    && report "guard: a probe check that sources a lib with no cleanup is reported (and a wired or merely mentioning one is not)" 0 \
    || report "guard: expected the two unwired probes only (got: $probe_hits)" 1
printf '#!/bin/bash\n. "$script_dir/lib/no-gh-path.sh"\ntrap '"'"'devloop_remove_shadows "$l"; command -p rm -f "$l"; rm -rf "${t:?}"'"'"' EXIT\n' > "$probe/check-probe-late.sh"
printf '#!/bin/bash\n. "$script_dir/lib/no-gh-path.sh"\ntrap '"'"'rm -rf "${t:?}"; devloop_remove_shadows "$l"; command -p rm -f "$l"'"'"' EXIT\n' > "$probe/check-probe-last.sh"
badtrap_hits=$(badtrap_checks "$probe" | tr '\n' ' ')
[ "$badtrap_hits" = "check-probe-bad-tool.sh check-probe-bad.sh check-probe-late.sh " ] \
    && report "guard: a trap that does not END with devloop_remove_shadows (+ list removal) is reported" 0 \
    || report "guard: expected the two trap-less probes and the late-trap probe only (got: $badtrap_hits)" 1
real_hits=$(unwired_checks "$script_dir" | tr '\n' ' ')
real_bad=$(badtrap_checks "$script_dir" | tr '\n' ' ')
[ -z "$real_bad" ] \
    && report "guard: every wired check's EXIT trap ends with devloop_remove_shadows then the list removal" 0 \
    || report "guard: trap(s) do not end with devloop_remove_shadows: $real_bad" 1
[ -z "$real_hits" ] \
    && report "guard: every check that sources no-gh-path.sh or no-tool-path.sh calls devloop_remove_shadows" 0 \
    || report "guard: check(s) source a no-*-path lib without devloop_remove_shadows: $real_hits" 1

# 10. Leftover check (LOOP217): test the EFFECT, not the list. Cases above made
# shadow dirs under shadow_tmp, stale_tmp and notyet_tmp (the stale case
# removes its own hand-made dir). Count first so the assertion is not
# vacuous, call the caller's helper, then count again: nothing named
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

# 11. B1 (LOOP217 r2): the real-world environment. gh sits in the SAME PATH dir
# as rm (an apt-installed gh, /bin -> usr/bin), so a check that sets
# PATH="$MAXINE_AGENTS_PATH_SANS_GH" globally resolves rm THROUGH the shadow dir and
# bash hashes that location. Deleting that dir first used to break every later
# rm. F is the only PATH: symlinks to every /usr/bin entry plus gh and jq
# stubs. All of it lives under $tmp, which this check made.
fsys="$tmp/fakesys"
b1_tmp="$tmp/b1-tmp"
mkdir -p "$fsys" "$b1_tmp"
for _f in /usr/bin/*; do
    [ -e "$_f" ] && ln -s "$_f" "$fsys/${_f##*/}"
done
# macOS keeps rm, cat, mkdir and the rest in /bin, apart from /usr/bin: add what /usr/bin lacks
for _f in /bin/*; do
    [ -e "$_f" ] && [ ! -e "$fsys/${_f##*/}" ] && ln -s "$_f" "$fsys/${_f##*/}"
done
# gh is always a stub (never the operator's real one); jq stays the real
# symlink when /usr/bin has one (the harvest check needs a working jq) and is
# a stub only when it is absent, so the chained sans-jq pass has a jq to hide.
command -p rm -f "$fsys/gh"
printf '#!/bin/sh\nexit 0\n' > "$fsys/gh"
chmod +x "$fsys/gh"
if [ ! -e "$fsys/jq" ]; then
    printf '#!/bin/sh\nexit 0\n' > "$fsys/jq"
    chmod +x "$fsys/jq"
fi
b1_list="$tmp/b1.list"
b1_out=$(PATH="$fsys" TMPDIR="$b1_tmp" /bin/bash -c '
    list="$2"
    MAXINE_AGENTS_SHADOW_LIST="$list"; export MAXINE_AGENTS_SHADOW_LIST
    . "$1/lib/shadow-dirs.sh"
    . "$1/lib/no-gh-path.sh"
    . "$1/lib/no-tool-path.sh"
    PATH="$MAXINE_AGENTS_PATH_SANS_GH"
    nojq=$(devloop_path_sans_tool jq)
    PATH="$nojq"
    hash -r
    rm -f "$3/sentinel"
    n=0
    while IFS= read -r _l; do n=$((n + 1)); done < "$list"
    echo "recorded=$n"
    echo "rm=$(command -v rm)"
    devloop_remove_shadows "$list"
    command -p rm -f "$list"
    echo "rc=$?"
' _ "$script_dir" "$b1_list" "$b1_tmp" 2>&1)
case "$b1_out" in
    *recorded=2*) report "B1: two shadow dirs recorded under the fake system dir" 0 ;;
    *) report "B1: expected two recorded shadow dirs (got: $b1_out)" 1 ;;
esac
case "$b1_out" in
    *rm=*/devloop-no-*) report "B1: rm resolves through a shadow dir (the repro is not vacuous)" 0 ;;
    *) report "B1: rm should resolve through a shadow dir (got: $b1_out)" 1 ;;
esac
b1_left=$(count_shadows "$b1_tmp")
[ "$b1_left" -eq 0 ] \
    && report "B1: helper leaves no devloop-no-* dir behind when rm lives in a shadow dir" 0 \
    || report "B1: $b1_left devloop-no-* dir(s) left behind ($b1_out)" 1
[ ! -e "$b1_list" ] \
    && report "B1: the list file is removed" 0 \
    || report "B1: the list file was left behind" 1
case "$b1_out" in
    *"No such file"*) report "B1: no 'No such file' error from the cleanup ($b1_out)" 1 ;;
    *) report "B1: no 'No such file' error from the cleanup" 0 ;;
esac

# One real wired check under the same PATH: its own test dirs must go too.
b1_chk_tmp="$tmp/b1-chk-tmp"
mkdir -p "$b1_chk_tmp"
env -i PATH="$fsys" TMPDIR="$b1_chk_tmp" HOME="${HOME:-/nonexistent}" /bin/bash "$script_dir/check-harvest-review-comments.sh" > "$tmp/b1-chk.out" 2>&1
b1_chk_rc=$?
b1_chk_left=0
# devloop-hermetic-* is hermetic-git.sh's documented no-trap leftover (a
# different lib, not this fix); everything else is the check's own.
for _e in "$b1_chk_tmp"/devloop-*; do
    case "${_e##*/}" in devloop-hermetic-*) continue ;; esac
    if [ -e "$_e" ] || [ -L "$_e" ]; then b1_chk_left=$((b1_chk_left + 1)); fi
done
[ "$b1_chk_rc" -eq 0 ] \
    && report "B1: check-harvest-review-comments passes under the fake system dir" 0 \
    || report "B1: check-harvest-review-comments failed under the fake system dir (rc=$b1_chk_rc): $(head -c 600 "$tmp/b1-chk.out")" 1
[ "$b1_chk_left" -eq 0 ] \
    && report "B1: check-harvest-review-comments leaves no devloop-* dir of its own (hermetic-git excepted)" 0 \
    || report "B1: check-harvest-review-comments left $b1_chk_left devloop-* entr(ies) behind" 1

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-no-tool-path: ok (all checks passed)"
    exit 0
else
    echo "check-no-tool-path: $fail check(s) FAILED" >&2
    exit 1
fi
