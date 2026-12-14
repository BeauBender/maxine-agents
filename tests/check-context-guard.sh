#!/bin/bash
# tests/check-context-guard.sh -- selftest for plugins/maxine-agents/hooks/context-guard.sh (LOOP169, #212):
# the main-session context guard.
#
#   - a whole read of an over-size file, and of a log-shaped file at any size, is refused (enforce)
#   - the same read from a subagent payload (non-empty agent_id) is allowed and not counted
#   - a ranged read (Read limit, head -n, tail -n, sed -n) up to rangeMaxLines is allowed; over the cap it is judged whole
#   - once the session total reaches sessionBudgetKB only ranged reads pass
#   - the simple Bash forms (cat of one file) are refused; any shape the parser cannot follow is allowed
#   - the running total advances on every allowed read (no freeze) and resets at SessionStart compact
#   - the Stop notice prints once per threshold crossing, not on every stop
#   - fail open: a bad payload, a missing path, a directory, a missing jq all allow (and the first ones log)
#   - texts carry no card ids; advisory mode refuses nothing; mode off is silent; telemetry rows land
#
# Every behaviour check also runs against a MUTANT copy of the hook with the one rule broken; the check
# must fail there, so none of them can pass vacuously.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
. "$script_dir/lib/no-tool-path.sh"
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-context-guard.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

hook_real="$plugin_root/hooks/context-guard.sh"
[ -x "$hook_real" ] || { echo "FAIL - context-guard.sh is not executable" >&2; exit 1; }
H="$hook_real"
PR="$plugin_root"
export LOOP_TELEMETRY_LOG="${tmp:?}/telemetry.jsonl"

# --- fixtures -----------------------------------------------------------------------------------
mk_data() { # mk_data <repo>
    mkdir -p "${1:?}/data"
    awk 'BEGIN { for (i = 0; i < 2000; i++) printf "line %05d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i }' > "${1:?}/data/big.txt"
    cp "${1:?}/data/big.txt" "${1:?}/data/lines.txt"
    cp "${1:?}/data/big.txt" "${1:?}/data/glob*.txt"
    awk 'BEGIN { pad = sprintf("%50s", ""); gsub(/ /, "x", pad); for (i = 0; i < 1024; i++) printf "mid %04d %s\n", i, pad }' > "${1:?}/data/mid.txt"
    awk 'BEGIN { for (i = 0; i < 16; i++) printf "small %02d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i }' > "${1:?}/data/small.txt"
    awk 'BEGIN { for (i = 0; i < 40; i++) printf "2026-01-01 log line %d\n", i }' > "${1:?}/data/big.log"
    head -c 300000 "${1:?}/data/big.txt" > "${1:?}/data/shot.png"
    awk 'BEGIN { for (i = 0; i < 40000; i++) printf "pdfbytes %05d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i }' > "${1:?}/data/spec.pdf"
    awk 'BEGIN { for (i = 0; i < 5242880 / 64; i++) printf "%063d", 0 }' > "${1:?}/data/oneline.txt"
    cp "${1:?}/data/oneline.txt" "${1:?}/data/oneline.log"
}
Re="${tmp:?}/re"; make_fixture_repo "${Re:?}" '{"enabled": true, "contextGuard": {"mode": "enforce"}}'
Rb="${tmp:?}/rb"; make_fixture_repo "${Rb:?}" '{"enabled": true, "contextGuard": {"mode": "enforce", "sessionBudgetKB": 100, "adviceStepKB": 50}}'
Ra="${tmp:?}/ra"; make_fixture_repo "${Ra:?}" '{"enabled": true}'
Ro="${tmp:?}/ro"; make_fixture_repo "${Ro:?}" '{"enabled": true, "contextGuard": {"mode": "off"}}'
Rx="${tmp:?}/rx"; make_fixture_repo "${Rx:?}"
for r in "${Re:?}" "${Rb:?}" "${Ra:?}" "${Ro:?}" "${Rx:?}"; do mk_data "${r:?}"; done
[ "$(wc -c < "${Re:?}/data/mid.txt" | tr -d ' ')" -eq 61440 ] || report "fixture: mid.txt is 60 KB" 1
[ "$(wc -c < "${Re:?}/data/small.txt" | tr -d ' ')" -eq 1024 ] || report "fixture: small.txt is 1 KB" 1

# --- helpers ------------------------------------------------------------------------------------
# run <kind> <repo> <payload> -- sets out, err, rc
run() {
    out=$(printf '%s' "$3" | (cd "$2" && CLAUDE_PLUGIN_ROOT="$PR" "$H" "$1") 2>"${tmp:?}/err")
    rc=$?
    err=$(cat "${tmp:?}/err")
}
p_read() { # p_read <repo> <relfile> [offset limit] [agent_id] [pages]
    local extra=""
    [ -n "${6:-}" ] && extra="$extra,\"pages\":\"$6\""
    [ -n "${3:-}" ] && extra="$extra,\"offset\":$3"
    [ -n "${4:-}" ] && extra="$extra,\"limit\":$4"
    local ag=""
    [ -n "${5:-}" ] && ag="\"agent_id\":\"$5\","
    printf '{%s"session_id":"s1","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"%s/%s"%s}}' "$ag" "$1" "$1" "$2" "$extra"
}
p_bash() { # p_bash <repo> <command>
    printf '{"session_id":"s1","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"%s"}}' "$1" "$2"
}
p_stop='{"session_id":"s1","hook_event_name":"Stop","stop_hook_active":false}'
p_session() { printf '{"session_id":"s1","hook_event_name":"SessionStart","source":"%s"}' "$1"; }
reset() { rm -f "${1:?}/.git/maxine-agents/context-guard/s1" "${1:?}/.git/maxine-agents/context-guard/s1.level"; rm -f "${1:?}/.claude/.context-guard.log"; }
state_bytes() { awk '{ s += $1 } END { printf "%.0f\n", s }' "${1:?}/.git/maxine-agents/context-guard/s1" 2>/dev/null; }
want() { # want <label> <want-rc> -- compares the global rc; sets _ok=1 on mismatch
    [ "$rc" -eq "$2" ] || { _ok=1; echo "  ($1: rc $rc, wanted $2; err: $err)" >&2; }
}

# --- behaviour checks: return 0 when the hook behaves, against the hook in $H ------------------
c_deny_size() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.txt)"; want "size" 2
    case "$err" in *"Explore agent"*"offset and limit"*) ;; *) _ok=1 ;; esac
    run pre "${Re:?}" "$(p_read "${Re:?}" data/small.txt)"; want "small whole read" 0
    return $_ok
}
c_deny_log() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.log)"; want "log" 2
    run pre "${Re:?}" "$(p_read "${Re:?}" data/small.txt)"; want "non-log" 0
    return $_ok
}
c_subagent() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.txt "" "" agent-7)"; want "subagent size" 0
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.log "" "" agent-7)"; want "subagent log" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/big.txt' | sed 's/^{/{"agent_id":"agent-7",/')"; want "subagent bash" 0
    [ -z "$(state_bytes "${Re:?}")" ] || [ "$(state_bytes "${Re:?}")" = "0" ] || _ok=1   # not counted
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.txt)"; want "main thread same read" 2
    return $_ok
}
c_ranged() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/lines.txt 100 50)"; want "ranged read of a big file" 0
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.log 1 20)"; want "ranged read of a log" 0
    run pre "${Re:?}" "$(p_read "${Re:?}" data/big.txt 1 501)"; want "over the range cap is judged whole" 2
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'head -n 20 data/big.log')"; want "head -n" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" "sed -n '5,9p' data/big.txt")"; want "sed -n" 0
    [ "$(state_bytes "${Re:?}")" -gt 0 ] || { _ok=1; echo "  (sed -n 5,9p was not counted)" >&2; }
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'tail -n 30 data/big.log')"; want "tail -n" 0
    return $_ok
}
c_budget() {
    _ok=0; reset "${Rb:?}"
    run pre "${Rb:?}" "$(p_read "${Rb:?}" data/mid.txt)"; want "first mid read" 0
    run pre "${Rb:?}" "$(p_read "${Rb:?}" data/mid.txt)"; want "second mid read" 0
    run pre "${Rb:?}" "$(p_read "${Rb:?}" data/small.txt)"; want "whole read past the budget" 2
    case "$err" in *"line-range"*) ;; *) _ok=1 ;; esac
    run pre "${Rb:?}" "$(p_read "${Rb:?}" data/small.txt 1 5)"; want "ranged read past the budget" 0
    return $_ok
}
c_bash_refused() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/big.txt')"; want "cat" 2
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'less data/big.log')"; want "less of a log" 2
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'head -n 5000 data/big.txt')"; want "head over the cap" 2
    case "$err" in *"This command"*) ;; *) _ok=1 ;; esac
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/small.txt')"; want "cat of a small file" 0
    return $_ok
}
c_bash_args() { # the argument-count rule alone
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/big.txt data/small.txt')"; want "two files" 0
    return $_ok
}
c_bash_meta() { # the metacharacter rule alone: a file literally named glob*.txt
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/glob*.txt')"; want "glob" 0
    return $_ok
}
c_bash_unparsed() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/big.txt | wc -c')"; want "pipe" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat -n data/big.txt')"; want "option" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'tail -f data/big.log')"; want "tail -f" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'grep line data/big.txt')"; want "grep" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/big.txt > data/copy.txt')"; want "redirect" 0
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat $HOME_X/data/big.txt')"; want "variable" 0
    return $_ok
}
c_freeze() { # every allowed read advances the total, however many came before
    _ok=0; reset "${Ra:?}"
    local i=1 b
    while [ "$i" -le 8 ]; do
        run pre "${Ra:?}" "$(p_read "${Ra:?}" data/small.txt)"
        b=$(state_bytes "${Ra:?}")
        [ "$b" = "$((i * 1024))" ] || { _ok=1; echo "  (read $i: total $b, wanted $((i * 1024)))" >&2; }
        i=$((i + 1))
    done
    return $_ok
}
c_reset() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/mid.txt)"
    [ "$(state_bytes "${Re:?}")" = "61440" ] || _ok=1
    run session "${Re:?}" "$(p_session startup)"
    [ "$(state_bytes "${Re:?}")" = "61440" ] || _ok=1      # a plain start keeps the total
    run session "${Re:?}" "$(p_session compact)"
    [ "$(state_bytes "${Re:?}")" = "0" ] || _ok=1
    return $_ok
}
c_advice() { # step 50 KB: 60 KB prints once; a second stop is silent; 120 KB prints again
    _ok=0; reset "${Rb:?}"
    run pre "${Rb:?}" "$(p_read "${Rb:?}" data/mid.txt)"
    run stop "${Rb:?}" "$p_stop"; want "stop 1" 0
    case "$out" in *"directly since its last compaction"*) ;; *) _ok=1; echo "  (stop 1 printed: $out)" >&2 ;; esac
    run stop "${Rb:?}" "$p_stop"
    [ -z "$out" ] || { _ok=1; echo "  (stop 2 repeated: $out)" >&2; }
    run pre "${Rb:?}" "$(p_read "${Rb:?}" data/mid.txt)"
    run stop "${Rb:?}" "$p_stop"
    case "$out" in *"directly since its last compaction"*) ;; *) _ok=1; echo "  (second crossing silent)" >&2 ;; esac
    run stop "${Rb:?}" "$p_stop"
    [ -z "$out" ] || _ok=1
    return $_ok
}

c_sed() { # a sed range over the cap is judged whole; a small one counts its own bytes
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" "sed -n '1,2000p' data/big.txt")"; want "sed -n over the cap" 2
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'sed -n 1,2000p data/big.txt')"; want "sed -n unquoted over the cap" 2
    reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" "sed -n '5,9p' data/big.txt")"; want "sed -n 5,9p" 0
    [ "$(state_bytes "${Re:?}")" = "$(sed -n '5,9p' "${Re:?}/data/big.txt" | wc -c | tr -d ' ')" ] || { _ok=1; echo "  (5,9p counted $(state_bytes "${Re:?}"))" >&2; }
    return $_ok
}
c_image_pdf() {
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/shot.png)"; want "image" 0
    run pre "${Re:?}" "$(p_read "${Re:?}" data/spec.pdf "" "" "" "1-2")"; want "pdf with pages" 0
    [ -z "$(state_bytes "${Re:?}")" ] || [ "$(state_bytes "${Re:?}")" = "0" ] || { _ok=1; echo "  (image/pdf counted)" >&2; }
    run pre "${Re:?}" "$(p_read "${Re:?}" data/spec.pdf)"; want "pdf without pages is judged by size" 2
    return $_ok
}
c_measure_cap() { # a ranged read of a single-line file counts at most lines x 4096 bytes
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/oneline.txt 1 10)"; want "ranged read of one long line" 0
    [ "$(state_bytes "${Re:?}")" -le 40960 ] || { _ok=1; echo "  (counted $(state_bytes "${Re:?}"))" >&2; }
    reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'tail -n 5 data/oneline.txt')"; want "tail of one long line" 0
    [ "$(state_bytes "${Re:?}")" -le 20480 ] || { _ok=1; echo "  (tail counted $(state_bytes "${Re:?}"))" >&2; }
    reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'head -n 5 data/oneline.log')"; want "head of one long line" 0
    [ "$(state_bytes "${Re:?}")" -le 20480 ] || { _ok=1; echo "  (head counted $(state_bytes "${Re:?}"))" >&2; }
    return $_ok
}
c_measure_huge() { # a sparse 1 GB file is not measured at all (over 256 MB)
    _ok=0; reset "${Re:?}"
    dd if=/dev/null of="${Re:?}/data/huge.txt" bs=1 count=0 seek=1073741824 2>/dev/null
    run pre "${Re:?}" "$(p_read "${Re:?}" data/huge.txt 1 10)"; want "ranged read of a 1 GB file" 0
    [ "$(state_bytes "${Re:?}")" -le 40960 ] || { _ok=1; echo "  (counted $(state_bytes "${Re:?}"))" >&2; }
    rm -f "${Re:?}/data/huge.txt"
    return $_ok
}
c_parallel() { # 12 concurrent Reads lose no increment
    _ok=0; reset "${Ra:?}"
    local i=1
    while [ "$i" -le 12 ]; do
        ( printf '%s' "$(p_read "${Ra:?}" data/small.txt)" | (cd "${Ra:?}" && CLAUDE_PLUGIN_ROOT="$PR" "$H" pre) >/dev/null 2>&1 ) &
        i=$((i + 1))
    done
    wait
    [ "$(state_bytes "${Ra:?}")" = "$((12 * 1024))" ] || { _ok=1; echo "  (total $(state_bytes "${Ra:?}"), wanted $((12 * 1024)))" >&2; }
    return $_ok
}
c_sid() { # a session id of . .. or a dotfile name keeps no counter and escapes nowhere
    _ok=0
    local gcd="${Re:?}/.git/maxine-agents/context-guard"
    for sid in . .. .hidden; do
        printf '%s' "$(p_read "${Re:?}" data/small.txt)" | sed "s/\"session_id\":\"s1\"/\"session_id\":\"$sid\"/" | (cd "${Re:?}" && CLAUDE_PLUGIN_ROOT="$PR" "$H" pre) >/dev/null 2>&1
    done
    [ ! -e "$gcd/.hidden" ] || _ok=1
    # shellcheck disable=SC2010 # the directories hold only names this test and the guard write
    [ -z "$(ls -A "${Re:?}/.git/maxine-agents" 2>/dev/null | grep -v '^context-guard$')" ] || _ok=1
    # shellcheck disable=SC2010 # the directories hold only names this test and the guard write
    [ -z "$(ls -A "$gcd" 2>/dev/null | grep -v '^s1')" ] || _ok=1
    return $_ok
}
c_log_link() { # the log is never written through a symlink
    _ok=0; reset "${Re:?}"
    mkdir -p "${Re:?}/.claude"; : > "${tmp:?}/victim"
    ln -s "${tmp:?}/victim" "${Re:?}/.claude/.context-guard.log"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/does-not-exist.txt)"; want "missing file" 0
    [ ! -s "${tmp:?}/victim" ] || { _ok=1; echo "  (wrote through the link)" >&2; }
    rm -f "${Re:?}/.claude/.context-guard.log"
    return $_ok
}
c_prune() { # state files untouched for over a week are removed when a new session starts
    _ok=0; reset "${Re:?}"
    mkdir -p "${Re:?}/.git/maxine-agents/context-guard"
    : > "${Re:?}/.git/maxine-agents/context-guard/old-session"
    touch -t 202001010000 "${Re:?}/.git/maxine-agents/context-guard/old-session"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/small.txt)"
    [ ! -e "${Re:?}/.git/maxine-agents/context-guard/old-session" ] || { _ok=1; echo "  (old file kept)" >&2; }
    [ -f "${Re:?}/.git/maxine-agents/context-guard/s1" ] || _ok=1
    return $_ok
}
c_logglobs_space() { # a glob with a space is kept as written
    _ok=0
    local R="${tmp:?}/rg"; rm -rf "${R:?}"
    make_fixture_repo "${R:?}" '{"enabled": true, "contextGuard": {"mode": "enforce", "logGlobs": ["*my notes*"]}}'; mk_data "${R:?}"
    cp "${R:?}/data/small.txt" "${R:?}/data/my notes.txt"
    run pre "${R:?}" "$(p_read "${R:?}" "data/my notes.txt")"; want "space glob" 2
    run pre "${R:?}" "$(p_read "${R:?}" data/small.txt)"; want "other file" 0
    return $_ok
}
c_bash_prefilter() { # the prefilter looks at the command, not the rest of the payload
    _ok=0; reset "${Re:?}"
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'cat data/big.txt')"; want "cat" 2
    run pre "${Re:?}" "$(p_bash "${Re:?}" 'ls data/head_tail_cat')"; want "ls with reader words" 0
    return $_ok
}

# --- 1. the real hook passes every behaviour check ------------------------------------------------
for c in c_deny_size c_deny_log c_subagent c_ranged c_budget c_bash_refused c_bash_args c_bash_meta c_bash_unparsed c_freeze c_reset c_advice c_sed c_image_pdf c_measure_cap c_measure_huge c_parallel c_sid c_log_link c_prune c_logglobs_space c_bash_prefilter; do
    $c; rc2=$?
    report "$c (real hook)" "$rc2"
done

# --- 2. mutation probes: each broken rule makes its check fail ------------------------------------
mutant_n=0
mutate() { # mutate <label> <sed-expr> <check>
    mutant_n=$((mutant_n + 1))
    local m="${tmp:?}/mut$mutant_n"
    mkdir -p "${m:?}/hooks"
    ln -s "$plugin_root/lib" "${m:?}/lib"
    ln -s "$plugin_root/scripts" "${m:?}/scripts"
    ln -s "$plugin_root/defaults.json" "${m:?}/defaults.json"
    sed "$2" "$hook_real" > "${m:?}/hooks/context-guard.sh"
    chmod +x "${m:?}/hooks/context-guard.sh"
    if cmp -s "$hook_real" "${m:?}/hooks/context-guard.sh"; then
        report "mutant [$1] changes the hook" 1
        return
    fi
    H="${m:?}/hooks/context-guard.sh"; PR="${m:?}"
    $3 >/dev/null 2>&1; local mrc=$?
    H="$hook_real"; PR="$plugin_root"
    [ "$mrc" -ne 0 ]; report "mutant [$1] is caught by $3" $?
}
mutate "size rule removed" 's/-gt \$((_cg_readmax \* 1024))/-gt 99999999999/' c_deny_size
mutate "log rule removed" 's/_cg_reason=log; break/_cg_reason=; break/' c_deny_log
mutate "subagent exemption removed" 's/"agent_id"/"zz_id"/g; s/"agentId"/"zz_id2"/g' c_subagent
mutate "ranged reads judged as whole" 's/\[ "\$_cg_lines" -le "\$_cg_rangemax" \]/[ "$_cg_lines" -le -1 ]/' c_ranged
mutate "budget ignored" 's/-ge \$((_cg_budget \* 1024))/-ge 99999999999999/' c_budget
mutate "cat form not parsed" 's/cat|less|more)/catx|lessx|morex)/' c_bash_refused
mutate "argument count not checked" 's/\[ \$# -eq 1 \] || exit 0/[ $# -ge 1 ] || exit 0/' c_bash_args
mutate "metacharacter shapes parsed" "s/\*'\*'\*|\*'?'\*/*'zz'*|*'zy'*/" c_bash_meta
mutate "total frozen" 's/_cg_state_add "\$_cg_sf" "\$_cg_size"/:/g' c_freeze
mutate "counter add not atomic" 's|printf .%s\\n. "\$2" >> "\$1" 2>/dev/null \|\| true|cur=$(awk "{s+=\\$1} END{print s+0}" "$1" 2>/dev/null); sleep 0.3; printf "%s\\n" $((cur + $2)) > "$1"|' c_parallel
mutate "sed range arms swapped" 's/\[0-9\]\*,\[0-9\]\*p) _cg_a=/[0-9]*zzp) _cg_a=/' c_sed
mutate "image exemption removed" 's/\*\.png|\*\.jpg/*.pngx|*.jpgx/' c_image_pdf
mutate "pdf pages exemption removed" 's/\[ -z "\$_cg_pg" \] || exit 0/:/' c_image_pdf
mutate "measurement uncapped" 's/_cg_cap=\$((_cg_lines \* 4096))/_cg_cap=99999999999/' c_measure_cap
mutate "dotted session id kept" 's/case "\$s" in \.\*) s="" ;; esac/:/' c_sid
mutate "log followed through a link" 's/\[ ! -L "\$f" \] || return 0/:/' c_log_link
mutate "old sessions kept" 's/-mtime +7/-mtime +7000/' c_prune
mutate "glob words rewritten on spaces" 's/print cur; cur = ""; ins = 0/gsub(" ", "_", cur); print cur; cur = ""; ins = 0/' c_logglobs_space
mutate "no reset at compact" 's/compact|clear) ;;/zzcompact) ;;/' c_reset
mutate "advice at every stop" 's/\[ "\$_cg_now" -gt "\$_cg_level" \] || exit 0/[ "$_cg_now" -gt 0 ] || exit 0/' c_advice

# --- 3. fail open ----------------------------------------------------------------------------------
reset "${Re:?}"
run pre "${Re:?}" 'this is not json'; ok=0; [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] || ok=1
report "malformed payload: allowed, silent (rc $rc)" "$ok"
run pre "${Re:?}" '{"tool_name":"Read","tool_input":{"file_path":'; ok=0; [ "$rc" -eq 0 ] || ok=1
report "truncated payload: allowed (rc $rc)" "$ok"
run pre "${Re:?}" '{"tool_name":"Read","tool_input":{}}'; ok=0; [ "$rc" -eq 0 ] || ok=1
lg=$(cat "${Re:?}/.claude/.context-guard.log" 2>/dev/null)
case "$lg" in *"could not parse"*) ;; *) ok=1 ;; esac
report "Read without a path: allowed and logged (rc $rc)" "$ok"
reset "${Re:?}"
run pre "${Re:?}" "$(p_read "${Re:?}" data/does-not-exist.txt)"; ok=0; [ "$rc" -eq 0 ] || ok=1
lg=$(cat "${Re:?}/.claude/.context-guard.log" 2>/dev/null)
case "$lg" in *"not a readable regular file"*) ;; *) ok=1 ;; esac
report "missing file: allowed and logged (rc $rc)" "$ok"
reset "${Re:?}"
run pre "${Re:?}" "$(p_read "${Re:?}" data)"; ok=0; [ "$rc" -eq 0 ] || ok=1
lg=$(cat "${Re:?}/.claude/.context-guard.log" 2>/dev/null)
case "$lg" in *"not a readable regular file"*) ;; *) ok=1 ;; esac
report "a directory: allowed and logged (rc $rc)" "$ok"
if [ "$(id -u)" -ne 0 ]; then
    cp "${Re:?}/data/big.txt" "${Re:?}/data/locked.txt"; chmod 000 "${Re:?}/data/locked.txt"
    reset "${Re:?}"
    run pre "${Re:?}" "$(p_read "${Re:?}" data/locked.txt)"; ok=0; [ "$rc" -eq 0 ] || ok=1
    chmod 644 "${Re:?}/data/locked.txt"
    report "unreadable file: allowed (rc $rc)" "$ok"
fi
nojq=$(devloop_path_sans_tool jq)
ok=0
devloop_path_has_tool "$nojq" jq && ok=1
devloop_path_has_tool "$nojq" git || ok=1
report "vacuity: the no-jq PATH really lacks jq and keeps git" "$ok"
reset "${Re:?}"
out=$(p=$(p_read "${Re:?}" data/big.txt); printf '%s' "$p" | (cd "${Re:?}" && PATH="$nojq" CLAUDE_PLUGIN_ROOT="$PR" "$H" pre) 2>"${tmp:?}/err"); rc=$?
err=$(cat "${tmp:?}/err")
ok=0; [ "$rc" -eq 2 ] || ok=1
report "no jq: the guard still works (rc $rc)" "$ok"
rm -rf "${Rx:?}/.git/maxine-agents"
run pre "${Rx:?}" "$(p_read "${Rx:?}" data/big.txt)"; ok=0; [ "$rc" -eq 0 ] && [ -z "$err" ] || ok=1
report "repo without dev-loop config: silent (rc $rc)" "$ok"

# --- 4. modes, texts, telemetry --------------------------------------------------------------------
rm -f "${tmp:?}/telemetry.jsonl"
reset "${Ra:?}"
run pre "${Ra:?}" "$(p_read "${Ra:?}" data/big.txt)"; ok=0
[ "$rc" -eq 0 ] || ok=1
case "$out" in *'"additionalContext"'*"Explore agent"*) ;; *) ok=1 ;; esac
case "$out" in *permissionDecision*) ok=1 ;; esac
report "advisory (the default) allows and tells the model (rc $rc)" "$ok"
run pre "${Ro:?}" "$(p_read "${Ro:?}" data/big.txt)"; ok=0
[ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] || ok=1
report "mode off is silent (rc $rc)" "$ok"
run pre "${Re:?}" "$(p_read "${Re:?}" data/big.log)"
run pre "${Re:?}" "$(p_read "${Re:?}" data/big.log 1 5)"
tel=$(cat "${tmp:?}/telemetry.jsonl" 2>/dev/null)
ok=0
case "$tel" in *'"event":"read_denied"'*'"reason":"size"'*) ;; *) ok=1 ;; esac
case "$tel" in *'"reason":"log"'*) ;; *) ok=1 ;; esac
case "$tel" in *'"event":"read_allowed_ranged"'*) ;; *) ok=1 ;; esac
report "telemetry rows read_denied (size, log) and read_allowed_ranged" "$ok"

reset "${Rb:?}"
run pre "${Rb:?}" "$(p_read "${Rb:?}" data/big.txt)"; t1="$err"
run pre "${Re:?}" "$(p_read "${Re:?}" data/big.log)"; t2="$err"
run pre "${Rb:?}" "$(p_read "${Rb:?}" data/mid.txt)"; run pre "${Rb:?}" "$(p_read "${Rb:?}" data/mid.txt)"
run pre "${Rb:?}" "$(p_read "${Rb:?}" data/small.txt)"; t3="$err"
run stop "${Rb:?}" "$p_stop"; t4="$out"
ok=0
for t in "$t1" "$t2" "$t3" "$t4"; do
    [ -n "$t" ] || ok=1
    printf '%s' "$t" | grep -Eq '[A-Z]{2,}[0-9]+|#[0-9]|PERF|LOOP|FIX' && ok=1
done
report "refusal and advisory texts are plain: no card ids" "$ok"

# --- 5. registration -------------------------------------------------------------------------------
hj="$plugin_root/hooks/hooks.json"
ok=0
grep -q 'context-guard.sh\\" pre' "$hj" || ok=1
grep -q 'context-guard.sh\\" session' "$hj" || ok=1
grep -q 'context-guard.sh\\" stop' "$hj" || ok=1
grep -q '"contextGuard"' "$plugin_root/defaults.json" || ok=1
grep -q '"mode": "advisory"' "$plugin_root/defaults.json" || ok=1
report "registered on PreToolUse, SessionStart and Stop; default mode advisory" "$ok"

# the hook's built-in fallbacks equal defaults.json (a partial repo override takes them)
ok=0
dj="$plugin_root/defaults.json"
for kv in "readMaxKB 64" "rangeMaxLines 500" "sessionBudgetKB 2048" "adviceStepKB 1024" "mode advisory"; do
    k="${kv% *}"; v="${kv#* }"
    grep -Eq "\"$k\": \"?$v\"?,?\$" "$dj" || { ok=1; echo "  (defaults.json: $k != $v)" >&2; }
    grep -q "_cg_get $k $v)" "$hook_real" || { ok=1; echo "  (hook fallback: $k != $v)" >&2; }
done
for g in '*.log' '*.jsonl' '*.ndjson' '*/tasks/*.output' '*/transcripts/*'; do
    grep -qF "\"$g\"" "$dj" || ok=1
    grep -qF "\"$g\"" "$hook_real" || ok=1
done
report "built-in fallbacks equal defaults.json" "$ok"

[ "$fail" -eq 0 ] || { echo "check-context-guard: $fail failure(s)" >&2; exit 1; }
echo "check-context-guard: all passed"
