#!/bin/bash
# tests/check-hook-advise.sh -- selftest for plugins/maxine-agents/lib/hook-advise.sh and for the hooks that use it
# (LOOP257, #453). The hooks reference says "Claude never sees stderr from a hook that exits 0", so a
# non-blocking note for the agent is JSON on stdout (hookSpecificOutput.additionalContext), exit 0.
#
#   1. the helper: escaping (\ " newline tab CR control chars, UTF-8 untouched), one JSON line, the right
#      event name, no permissionDecision, empty text prints nothing, a bad event name prints nothing
#   2. collect + emit: several advisories become ONE JSON object (two JSON lines on stdout are a parse
#      failure per the docs); emit clears the pending text
#   3. the converted hooks (check-pre-pr stamp-still-valid note, stamp-tests-green "not stamping") print the
#      JSON on stdout with an empty stderr and exit 0
#   4. the guard: no hook prints a known advisory marker to stderr (">&2" on the line, or in a "{ ... } >&2"
#      group); fixtures prove the guard catches both shapes and ignores blocking text
#
# JSON is parsed with python3 when present, else a structural grep. No jq. bash-3.2-safe; `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
lib="$plugin_root/lib/hook-advise.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-hook-advise-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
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

have_py=0
command -v python3 >/dev/null 2>&1 && have_py=1

# json_text <json> -> the decoded additionalContext (python3), for exact-text comparison
json_text() {
    printf '%s' "$1" | python3 -c 'import sys,json; sys.stdout.write(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])' 2>/dev/null
}
# valid_json <label> <event> <stdout>: one line, parses (python3) or matches the structural shape, no permissionDecision
valid_json() {
    local l="$1" ev="$2" o="$3" ok=0
    [ "$(printf '%s\n' "$o" | grep -c .)" -eq 1 ] || ok=1
    case "$o" in
        '{"hookSpecificOutput":{"hookEventName":"'"$ev"'","additionalContext":"'*'"}}') ;;
        *) ok=1 ;;
    esac
    case "$o" in *permissionDecision*|*'"decision"'*) ok=1 ;; esac
    if [ "$ok" -eq 0 ] && [ "$have_py" -eq 1 ]; then
        printf '%s' "$o" | python3 -c 'import sys,json; d=json.load(sys.stdin); h=d["hookSpecificOutput"]; assert list(d)==["hookSpecificOutput"] and sorted(h)==["additionalContext","hookEventName"] and h["hookEventName"]==sys.argv[1]' "$ev" 2>/dev/null || ok=1
    fi
    report "$l" "$ok"
    [ "$ok" -eq 0 ] || echo "  got: [$o]" >&2
}

[ -f "$lib" ] || { report "lib/hook-advise.sh exists" 1; exit 1; }
# shellcheck source=../plugins/maxine-agents/lib/hook-advise.sh
. "$lib"

# --- 1. the helper ----------------------------------------------------------
out=$(hook_advise PreToolUse 'plain text'); rc=$?
report "helper: rc 0" "$rc"
[ "$out" = '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"plain text"}}' ] \
    && report "helper: exact JSON shape" 0 || report "helper: exact JSON shape (got: $out)" 1
valid_json "helper: PreToolUse plain text is valid" PreToolUse "$out"
out=$(hook_advise PostToolUse 'x')
valid_json "helper: PostToolUse event name is used" PostToolUse "$out"

# escaping: each row is  label | raw text | expected JSON-escaped text
nl='
'
tab=$(printf '\t'); cr=$(printf '\r'); ctl=$(printf '\001'); esc=$(printf '\033')
check_esc() { # check_esc <label> <raw> <expected escaped body>
    local o
    o=$(hook_advise PreToolUse "$2")
    if [ "$o" = '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"'"$3"'"}}' ]; then
        report "escape: $1" 0
    else
        report "escape: $1 (got: $o)" 1
    fi
    valid_json "escape: $1 is valid JSON" PreToolUse "$o"
    if [ "$have_py" -eq 1 ] && [ -z "${4:-}" ]; then
        [ "$(json_text "$o")" = "$2" ] && report "escape: $1 round-trips" 0 || report "escape: $1 round-trips (got: $(json_text "$o"))" 1
    fi
}
check_esc "double quote" 'say "hi"' 'say \"hi\"'
check_esc "backslash" 'a\b\\c' 'a\\b\\\\c'
check_esc "backslash then quote" 'x\"y' 'x\\\"y'
check_esc "newline" "line1${nl}line2" 'line1\nline2'
check_esc "blank line" "a${nl}${nl}b" 'a\n\nb'
check_esc "tab" "a${tab}b" 'a\tb'
check_esc "carriage return" "a${cr}b" 'a\rb'
check_esc "control char 0x01" "a${ctl}b" 'a\u0001b'
check_esc "escape char 0x1b" "a${esc}b" 'a\u001bb'
# bytes >= 0x80 become "?" (as risk-tier.sh does): no multi-byte or invalid-UTF-8 sequence reaches the JSON
check_esc "UTF-8 bytes become ?" 'caf'"$(printf '\303\251')"' -- ok' 'caf?? -- ok' lossy
check_esc "an invalid UTF-8 byte (0xff) becomes ?" "a$(printf '\377')b" 'a?b' lossy
check_esc "DEL (0x7f) is ASCII and passes" "a$(printf '\177')b" "a$(printf '\177')b"
check_esc "shell metacharacters stay literal" '$(touch x) `y` $HOME && ; |' '$(touch x) `y` $HOME && ; |'
check_esc "braces and slashes" '{"a":"b/c"}' '{\"a\":\"b/c\"}'

# a trailing newline survives (the awk record reader would drop it)
out=$(hook_advise PreToolUse "trail${nl}")
case "$out" in *'"additionalContext":"trail\n"}}') report "escape: a trailing newline is kept as \\n" 0 ;; *) report "escape: trailing newline (got: $out)" 1 ;; esac

# edge cases print nothing
out=$(hook_advise PreToolUse ''); rc=$?
[ -z "$out" ] && [ "$rc" -eq 0 ] && report "helper: empty text prints nothing, rc 0" 0 || report "helper: empty text (rc=$rc out=$out)" 1
out=$(hook_advise 'Pre"Tool' 'x'); rc=$?
[ -z "$out" ] && [ "$rc" -eq 1 ] && report "helper: an event name that is not letters prints nothing, rc 1" 0 || report "helper: bad event (rc=$rc out=$out)" 1
out=$(hook_advise '' 'x'); rc=$?
[ -z "$out" ] && [ "$rc" -eq 1 ] && report "helper: empty event prints nothing, rc 1" 0 || report "helper: empty event (rc=$rc out=$out)" 1

# never a permission decision, whatever the text says
out=$(hook_advise PreToolUse 'permissionDecision allow')
case "$out" in '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"permissionDecision allow"}}') report "helper: the text is data, it never becomes a key" 0 ;; *) report "helper: text leaked (got: $out)" 1 ;; esac
out=$(hook_advise PreToolUse 'note')
case "$out" in *'"permissionDecision"'*|*'"decision"'*) report "helper: no permissionDecision/decision key" 1 ;; *) report "helper: no permissionDecision/decision key" 0 ;; esac
grep -q 'permissionDecision"' "$lib" && report "helper source never writes a permissionDecision key" 1 || report "helper source never writes a permissionDecision key" 0

# stderr stays silent
hook_advise PreToolUse 'quiet' >"${tmp:?}/o" 2>"${tmp:?}/e"
[ ! -s "${tmp:?}/e" ] && report "helper: nothing on stderr" 0 || report "helper: stderr not empty" 1

# --- 2. collect + emit ------------------------------------------------------
HOOK_ADVICE=""
hook_advice_add "first note"
hook_advice_add ""
hook_advice_add "second \"note\""
out=$(hook_advice_emit PostToolUse)
valid_json "collect: two advisories make ONE valid JSON object" PostToolUse "$out"
[ "$(printf '%s\n' "$out" | grep -c '^{')" -eq 1 ] && report "collect: exactly one object on stdout" 0 || report "collect: more than one object" 1
case "$out" in *'"additionalContext":"first note\nsecond \"note\""}}') report "collect: texts joined with a newline, empty add ignored" 0 ;; *) report "collect: join (got: $out)" 1 ;; esac
# emit in a subshell cannot clear the parent's text, so check the clearing in this shell
hook_advice_emit PostToolUse >"${tmp:?}/o"
[ -z "$HOOK_ADVICE" ] && report "emit: clears the pending text" 0 || report "emit: pending text not cleared" 1
out=$(hook_advice_emit PostToolUse)
[ -z "$out" ] && report "emit: nothing pending prints nothing" 0 || report "emit: nothing pending (got: $out)" 1

# --- 3. hooks ---------------------------------------------------------------
# 3a. stamp-tests-green: a command whose directory cannot be told gets no stamp and a PostToolUse note
stamp="$plugin_root/hooks/stamp-tests-green.sh"
w1="${tmp:?}/w1"
make_fixture_repo "$w1" '{"enabled":true,"gate":{"test":"tests/run-all.sh"}}'
git -C "$w1" commit -q -m cfg
payload=$(printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":0},"cwd":"%s"}' 'cd $SOMEDIR && tests/run-all.sh' "$w1")
out=$(printf '%s' "$payload" | (cd "$w1" && "$stamp") 2>"${tmp:?}/e"); rc=$?
err=$(cat "${tmp:?}/e")
report "stamp: an unprovable directory exits 0" "$rc"
valid_json "stamp: the 'not stamping' note is PostToolUse additionalContext JSON" PostToolUse "$out"
case "$out" in *"[stamp] not stamping: the directory the gate ran in cannot be told"*) report "stamp: the note says why" 0 ;; *) report "stamp: note text (got: $out)" 1 ;; esac
[ -z "$err" ] && report "stamp: stderr is empty" 0 || report "stamp: stderr not empty ($err)" 1
[ "$have_py" -eq 1 ] && { json_text "$out" | grep -qF 'c"'"''"'"d' && report "stamp: the quoting examples survive the JSON round-trip" 0 || report "stamp: quoting examples lost" 1; }
[ ! -f "$w1/.claude/.pr-checks/HEAD-tests-green.json" ] && report "stamp: no marker was written" 0 || report "stamp: marker written" 1

# 3b. check-pre-pr: a doc-only catch-up passes (exit 0) with ONE PreToolUse note, nothing on stderr
prepr="$plugin_root/hooks/check-pre-pr.sh"
w2="${tmp:?}/w2"
make_fixture_repo "$w2" '{"enabled":true,"kanban":{"source":"files"},"gate":{"prRequires":["tests-green"],"docOnlyGlobs":["*.md"]}}'
git -C "$w2" commit -q -m cfg
a_sha=$(git -C "$w2" rev-parse HEAD)
mkdir -p "$w2/.claude/.pr-checks"
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"2020-01-01T00:00:00Z"}\n' "$a_sha" > "$w2/.claude/.pr-checks/HEAD-tests-green.json"
printf '# notes\n' > "$w2/NOTES.md"
git -C "$w2" add NOTES.md
git -C "$w2" commit -q -m "docs only"
payload=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' 'gh pr create --title t --body b' "$w2")
out=$(printf '%s' "$payload" | (cd "$w2" && "$prepr") 2>"${tmp:?}/e"); rc=$?
err=$(cat "${tmp:?}/e")
report "check-pre-pr: a doc-only catch-up exits 0" "$rc"
valid_json "check-pre-pr: 'stamp still valid' is PreToolUse additionalContext JSON" PreToolUse "$out"
case "$out" in *"stamp still valid."*) report "check-pre-pr: the note says the stamp is still valid" 0 ;; *) report "check-pre-pr: note text (got: $out)" 1 ;; esac
[ -z "$err" ] && report "check-pre-pr: stderr is empty on the exit-0 path" 0 || report "check-pre-pr: stderr not empty ($err)" 1
# the blocking path is unchanged: a code change after the stamp is exit 2 with stderr, no JSON
printf 'int x;\n' > "$w2/x.c"
git -C "$w2" add x.c
git -C "$w2" commit -q -m "code"
out=$(printf '%s' "$payload" | (cd "$w2" && "$prepr") 2>"${tmp:?}/e"); rc=$?
err=$(cat "${tmp:?}/e")
[ "$rc" -eq 2 ] && report "check-pre-pr: a stale stamp still blocks with exit 2" 0 || report "check-pre-pr: expected exit 2 (rc=$rc)" 1
[ -z "$out" ] && report "check-pre-pr: the block prints nothing on stdout" 0 || report "check-pre-pr: block stdout not empty ($out)" 1
case "$err" in *"Pre-PR gate"*) report "check-pre-pr: the block reason stays on stderr" 0 ;; *) report "check-pre-pr: block stderr (got: $err)" 1 ;; esac

# 3c. stamp-tests-green: a resolved directory that cannot be entered gets no stamp and a PostToolUse note
payload=$(printf '{"tool_input":{"command":"%s"},"tool_response":{"exit_code":0},"cwd":"%s"}' 'cd /devloop-no-such-dir-257 && tests/run-all.sh' "$w1")
out=$(printf '%s' "$payload" | (cd "$w1" && "$stamp") 2>"${tmp:?}/e"); rc=$?
err=$(cat "${tmp:?}/e")
report "stamp: an unenterable directory exits 0" "$rc"
valid_json "stamp: the 'not a directory that can be entered' note is PostToolUse additionalContext JSON" PostToolUse "$out"
case "$out" in *"[stamp] not stamping: /devloop-no-such-dir-257 is not a directory that can be entered"*) report "stamp: the note names the directory" 0 ;; *) report "stamp: unenterable note text (got: $out)" 1 ;; esac
[ -z "$err" ] && report "stamp: stderr is empty (unenterable)" 0 || report "stamp: stderr not empty ($err)" 1

# 3d. check-pre-pr: a doc-only BRANCH (no usable stamp ancestry) passes with the 'no code to gate' note as JSON
w3="${tmp:?}/w3"
make_fixture_repo "$w3" '{"enabled":true,"kanban":{"source":"files"},"gate":{"prRequires":["tests-green"],"docOnlyGlobs":["*.md"]}}'
git -C "$w3" commit -q -m cfg
git -C "$w3" branch -M main
git -C "$w3" update-ref refs/remotes/origin/main HEAD
git -C "$w3" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
mkdir -p "$w3/.claude/.pr-checks"
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"2020-01-01T00:00:00Z"}\n' "ffffffffffffffffffffffffffffffffffffffff" > "$w3/.claude/.pr-checks/HEAD-tests-green.json"
printf '# notes\n' > "$w3/NOTES.md"
git -C "$w3" add NOTES.md
git -C "$w3" commit -q -m "docs only"
payload=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' 'gh pr create --title t --body b' "$w3")
out=$(printf '%s' "$payload" | (cd "$w3" && "$prepr") 2>"${tmp:?}/e"); rc=$?
err=$(cat "${tmp:?}/e")
report "check-pre-pr: a doc-only branch exits 0" "$rc"
valid_json "check-pre-pr: the 'no code to gate' note is PreToolUse additionalContext JSON" PreToolUse "$out"
case "$out" in *"matches gate.docOnlyGlobs"*"no code to gate; allowing despite stamp SHA"*) report "check-pre-pr: the note says no code to gate" 0 ;; *) report "check-pre-pr: no-code note text (got: $out)" 1 ;; esac
[ -z "$err" ] && report "check-pre-pr: stderr is empty (doc-only branch)" 0 || report "check-pre-pr: stderr not empty ($err)" 1
# (the stacked-parent fallback notes with a clean stamp are asserted in tests/check-stack-pr.sh, which owns that fixture)

# --- 4. the guards: no stderr write on an exit-0 path of a Pre/PostToolUse hook ----------
# Guard A (known markers): no hook prints a known advisory marker to stderr.
# scan_hooks <dir> -> prints "file:line: text" for every advisory marker written to stderr. A marker is
# flagged when its own line carries ">&2", or when it sits inside a "{ ... } >&2" group. A comment line
# is skipped. Blocking text ("BLOCKED", "Pre-PR gate:") is not a marker.
markers='WARNING \(non-blocking\)|\[guard-risk-tier\] notice:|\[gate\] (stamp SHA|branch diff|--base)|\[doc-lint\] findings|\[stamp\] not stamping|not blocking \(risk\.gate=advisory\)|\[post-merge-publish\] (notice:|PR .* is not confirmed MERGED|publish waiting)'
scan_hooks() {
    local d="$1" f
    for f in "$d"/*.sh; do
        [ -f "$f" ] || continue
        MARKERS="$markers" awk -v file="${f##*/}" '
            BEGIN { n = 0 }
            function hit(s) { return match(s, ENVIRON["MARKERS"]) > 0 }
            /^[ \t]*#/ { next }
            /^[ \t]*\{[ \t]*$/ { inb = 1; nb = 0; next }
            inb && /^[ \t]*\}[ \t]*>&2/ { for (i = 1; i <= nb; i++) print file ":" bl[i]; inb = 0; next }
            inb && /^[ \t]*\}/ { inb = 0; next }
            inb { if (hit($0)) { nb++; bl[nb] = NR ": " $0 } next }
            { if (hit($0) && index($0, ">&2") > 0) print file ":" NR ": " $0 }
        ' "$f"
    done
}
found=$(scan_hooks "$plugin_root/hooks")
if [ -z "$found" ]; then
    report "guard A: no hook prints a known advisory marker to stderr" 0
else
    report "guard A: a hook prints an advisory marker to stderr; use hook_advise (lib/hook-advise.sh)" 1
    printf '%s\n' "$found" >&2
fi

# Guard B (any stderr write): in a hook registered on PreToolUse or PostToolUse (read from hooks.json), every
# ">&2" write must be on an exit-2 path -- the statement is followed, within 3 code lines, by `exit 2` (or
# says `exit 2` itself) -- or carry "# stderr-ok: <reason>" on its line, the line above it, or (for a
# "{ ... } >&2" group or a heredoc) any line of the statement. Stop, SubagentStop, SessionStart and
# SubagentStart hooks are out of scope (their stderr/exit semantics are their own).
cat > "${tmp:?}/unexplained.awk" <<'AWK'
function trim(s) { sub(/^[ \t]+/, "", s); return s }
function iscomment(s) { return trim(s) ~ /^#/ }
function annotated(a, b,    k) { for (k = a; k <= b; k++) if (k >= 1 && L[k] ~ /# stderr-ok: ?[^ ]/) return 1; return 0 }
{ L[++n] = $0 }
END {
    for (i = 1; i <= n; i++) {
        s = L[i]
        if (iscomment(s) || s !~ />&2/) continue
        st = i; en = i
        if (s ~ /^[ \t]*\}[ \t]*>&2/) {
            for (j = i - 1; j >= 1; j--) if (L[j] ~ /^[ \t]*\{[ \t]*$/) { st = j; break }
        }
        if (s ~ /<<-?[ \t]*\\?["\047]?[A-Za-z_]+/) {
            h = s; sub(/.*<<-?[ \t]*\\?["\047]?/, "", h); sub(/[^A-Za-z_].*$/, "", h)
            for (j = i + 1; j <= n; j++) { t = L[j]; sub(/^\t+/, "", t); if (t == h) { en = j; break } }
        }
        ok = 0
        if (s ~ /exit 2/) ok = 1
        if (!ok) {
            seen = 0
            for (j = en + 1; j <= n && seen < 3; j++) {
                if (trim(L[j]) == "" || iscomment(L[j])) continue
                seen++
                if (L[j] ~ /exit/) { if (L[j] ~ /^[ \t]*exit 2([ \t;]|$)/) ok = 1; break }
            }
        }
        if (!ok && annotated(st - 1, en)) ok = 1
        if (!ok) print FILENAME ":" i ": " s
    }
}
AWK
# hooks_pre_post <plugin-root> -> the script paths (relative to the plugin root) registered on PreToolUse/PostToolUse
hooks_pre_post() {
    awk '
        /^    "[A-Za-z]+": \[/ { ev = $1; gsub(/[":]/, "", ev) }
        ev == "PreToolUse" || ev == "PostToolUse" {
            if (match($0, /\$\{CLAUDE_PLUGIN_ROOT\}\/[A-Za-z0-9_.\/-]+\.sh/)) {
                r = substr($0, RSTART + 22, RLENGTH - 22); print r
            }
        }
    ' "$1/hooks/hooks.json" | sort -u
}
unexplained_stderr() { # unexplained_stderr <plugin-root> -> "file:line: text" per unexplained write
    local pr="$1" rel
    for rel in $(hooks_pre_post "$pr"); do
        [ -f "$pr/$rel" ] || continue
        (cd "$pr" && awk -f "${tmp:?}/unexplained.awk" "$rel")
    done
}
regd=$(hooks_pre_post "$plugin_root")
case "$regd" in *hooks/guard-bare-stash.sh*hooks/post-merge-publish.sh*) report "guard B: hooks.json yields the Pre/PostToolUse hook list (found $(printf '%s\n' "$regd" | grep -c .))" 0 ;; *) report "guard B: hooks.json parse found no guard-bare-stash/post-merge-publish (got: $regd)" 1 ;; esac
regd_n=$(printf '%s\n' "$regd" | grep -c .)
[ "$regd_n" -ge 10 ] && report "guard B: the hooks.json parse found at least 10 Pre/PostToolUse scripts ($regd_n); a reformatted hooks.json would fail here, not pass vacuously" 0 || report "guard B: hooks.json parse found only $regd_n scripts (< 10): was hooks.json reformatted?" 1
case "$regd" in *hooks/check-still-actionable.sh*|*hooks/cleanup-agent-worktrees.sh*|*hooks/sync-shared-memory.sh*) report "guard B: Stop/SubagentStop hooks are out of scope" 1 ;; *) report "guard B: Stop/SubagentStop hooks are out of scope" 0 ;; esac
found=$(unexplained_stderr "$plugin_root")
if [ -z "$found" ]; then
    report "guard B: every >&2 in a Pre/PostToolUse hook is on an exit-2 path or marked # stderr-ok" 0
else
    report "guard B: an unexplained >&2 write in a Pre/PostToolUse hook (route a note through hook_advise; or mark # stderr-ok: <reason>)" 1
    printf '%s\n' "$found" >&2
fi

# fixtures: guard A catches both shapes and ignores blocking text and comments; guard B flags a new
# unannotated write and accepts exit-2 paths and annotated ones
gd="${tmp:?}/guardfix"
mkdir -p "${gd:?}"
printf '%s\n' '#!/bin/bash' 'echo "[x] WARNING (non-blocking): one" >&2' 'exit 0' > "${gd:?}/inline.sh"
printf '%s\n' '#!/bin/bash' '{' '    echo "[x] WARNING (non-blocking): grouped"' '    echo "more"' '} >&2' 'exit 0' > "${gd:?}/group.sh"
printf '%s\n' '#!/bin/bash' '{' '    echo "[guard-risk-tier] BLOCKED: nope"' '} >&2' 'exit 2' > "${gd:?}/block.sh"
printf '%s\n' '#!/bin/bash' '# echo "WARNING (non-blocking)" >&2 is mentioned in a comment' 'echo "WARNING (non-blocking): on stdout, no redirect"' 'exit 0' > "${gd:?}/quiet.sh"
printf '%s\n' '#!/bin/bash' 'printf "[stamp] not stamping: x\n" >&2' > "${gd:?}/stamp.sh"
printf '%s\n' '#!/bin/bash' 'echo "[guard-risk-tier] notice: y -- not blocking (risk.gate=advisory)" >&2' > "${gd:?}/notice.sh"
printf '%s\n' '#!/bin/bash' 'echo "[post-merge-publish] notice: z" >&2' > "${gd:?}/pmp.sh"
found=$(scan_hooks "${gd:?}")
for want in inline.sh group.sh stamp.sh notice.sh pmp.sh; do
    case "$found" in *"$want:"*) report "guard A fixture: $want is flagged" 0 ;; *) report "guard A fixture: $want must be flagged (found: $found)" 1 ;; esac
done
for nowant in block.sh quiet.sh; do
    case "$found" in *"$nowant:"*) report "guard A fixture: $nowant must not be flagged" 1 ;; *) report "guard A fixture: $nowant is not flagged" 0 ;; esac
done
gb="${tmp:?}/guardB"
mkdir -p "${gb:?}/hooks"
printf '%s\n' '{"hooks":{' '  "PreToolUse": [' '    {"hooks":[{"command":"\"${CLAUDE_PLUGIN_ROOT}/hooks/new-note.sh\""},{"command":"\"${CLAUDE_PLUGIN_ROOT}/hooks/ok.sh\""}]}' '  ],' '    "Stop": [' '    {"hooks":[{"command":"\"${CLAUDE_PLUGIN_ROOT}/hooks/stop-note.sh\""}]}' '  ]' '}}' > "${gb:?}/hooks/hooks.json"
printf '%s\n' '    "PreToolUse": [' '      {"command": "\"${CLAUDE_PLUGIN_ROOT}/hooks/new-note.sh\""},' '      {"command": "\"${CLAUDE_PLUGIN_ROOT}/hooks/ok.sh\""}' '    ],' '    "Stop": [' '      {"command": "\"${CLAUDE_PLUGIN_ROOT}/hooks/stop-note.sh\""}' '    ]' > "${gb:?}/hooks/hooks.json"
printf '%s\n' '#!/bin/bash' 'echo "a brand new unannotated warning" >&2' 'exit 0' > "${gb:?}/hooks/new-note.sh"
printf '%s\n' '#!/bin/bash' '# a block' 'echo "BLOCKED: x" >&2; exit 2' \
    '{' '    echo "BLOCKED: y"' '} >&2' 'true' 'exit 2' \
    'cat >&2 <<EOF' 'BLOCKED: z' 'EOF' 'exit 2' \
    'echo "receipt" >&2   # stderr-ok: success receipt' \
    '# stderr-ok: debug line' 'echo "debug" >&2' \
    'exit 0' > "${gb:?}/hooks/ok.sh"
printf '%s\n' '#!/bin/bash' 'echo "state report" >&2' 'exit 0' > "${gb:?}/hooks/stop-note.sh"
found=$(unexplained_stderr "${gb:?}")
case "$found" in *"hooks/new-note.sh:2:"*) report "guard B fixture: a new unannotated >&2 line is flagged" 0 ;; *) report "guard B fixture: new-note.sh must be flagged (found: $found)" 1 ;; esac
case "$found" in *ok.sh*) report "guard B fixture: exit-2 paths (inline, group, heredoc) and stderr-ok lines pass (found: $found)" 1 ;; *) report "guard B fixture: exit-2 paths (inline, group, heredoc) and stderr-ok lines pass" 0 ;; esac
case "$found" in *stop-note.sh*) report "guard B fixture: a Stop-only hook is out of scope" 1 ;; *) report "guard B fixture: a Stop-only hook is out of scope" 0 ;; esac

if [ "$fail" -ne 0 ]; then
    echo "check-hook-advise: $fail failure(s)" >&2
    exit 1
fi
echo "check-hook-advise: all checks passed"
exit 0
