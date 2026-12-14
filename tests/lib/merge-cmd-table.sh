# shellcheck shell=bash
# tests/lib/merge-cmd-table.sh -- LOOP346: table-drive the merge-command lexer cases in-process.
# SOURCED by exactly two checks, tests/check-merge-own-command.sh and tests/check-run-dir-shapes.sh; bash-3.2 safe.
# (tests/check-hook-fail-closed.sh and tests/check-marker-plane.sh do not use it: the first spawns the real hook,
# the second drives check-pre-pr.sh's `gh pr create` recognition, not the merge-command lexer.)
#
# A check that spawns guard-risk-tier.sh once per command shape pays ~0.45 s a row to test what is a pure
# function of the command text. mct_verdict <command> answers what the guard answers at the same points,
# from plugins/maxine-agents/lib/merge-cmd.sh sourced once into the caller's shell:
#   free         the guard exits 0 before the merge gate (no merge, no unreadable $'...')
#   own-command  DL_MERGE_OWN_BAD: refused, reason=merge-not-own-command (DL_MERGE_OWN_WHY says why)
#   unparsed     reason=merge-unparsed (a quoted mention of `; gh pr merge`, an unterminated quote)
#   multiple     reason=merge-multiple
#   merge        exactly one readable merge: it reaches the tier logic and the on-switch
#   too-long     over the guard's 32 KB scan cap: never tokenized, only a real hook run can say
# The steps and their order mirror hooks/guard-risk-tier.sh from the 4096-byte prefilter to the multiple check.
# The callers keep a sampled hook spawn per shape class, so the hook wiring is still exercised.
#
# mct_init <plugin_root>   source the libs the guard sources (once)
# mct_verdict <command>    sets MCT_VERDICT (and DL_MERGE_OWN_WHY, DL_MERGE_COUNT ...)
# mct_emulate <command>    sets rc and out as the hook would for an adopted tree under risk.gate=advisory
#                          (rc 3 for too-long: the caller spawns)
# mct_rundir <cmd> <cwd>   after a "merge" verdict: the on-switch verdict for the directory the merge runs in
#                          (hook_resolve_run_dir + hook_onswitch_present): sets rc 0 (adopted/unjudgeable:
#                          the guard goes on to gate it) or 1 (positively unadopted: the guard exits 0)

mct_init() {
    local r="$1"
    # shellcheck source=/dev/null
    . "$r/lib/config.sh"
    # shellcheck source=/dev/null
    . "$r/lib/jurisdiction.sh"
    # shellcheck source=/dev/null
    . "$r/lib/merge-cmd.sh"
    # shellcheck source=/dev/null
    . "$r/lib/hook-eval.sh"
}

# shellcheck disable=SC2034 # DL_MERGE_GRAPHQL=0 is the guard's own reset; merge-cmd.sh's scan sets it
mct_verdict() {
    local command="$1" raw_hit=0 raw_n bsnl j nb
    MCT_VERDICT=free
    if [ "${#command}" -gt 4096 ] && devloop_merge_cannot_spell "$command"; then return 0; fi
    nb=$(printf '%s' "$command" | LC_ALL=C wc -c | tr -d ' ')
    if [ "$nb" -gt 32768 ]; then MCT_VERDICT=too-long; return 0; fi
    DL_MERGE_COUNT=0; DL_MERGE_OWN_BAD=0; DL_MERGE_UNPARSED=0; DL_MERGE_GRAPHQL=0
    devloop_is_pr_merge_cmd "$command" && raw_hit=1
    devloop_merge_scan "$command"
    if [ "$raw_hit" -ne 1 ] && [ "$DL_MERGE_COUNT" -lt 1 ] && [ "$DL_MERGE_OWN_BAD" -lt 1 ]; then
        bsnl='\
'
        j="${command//"$bsnl"/}"
        if [ "$DL_MERGE_UNPARSED" = "1" ] && { [[ "$j" == *"\$'"* ]] || [[ "$j" == *'$"'* ]]; }; then :; else return 0; fi
    fi
    if [ "$DL_MERGE_OWN_BAD" -ge 1 ]; then MCT_VERDICT=own-command; return 0; fi
    raw_n=$(devloop_raw_merge_count "$command")
    if [ "$DL_MERGE_COUNT" -lt 1 ] || [ "$DL_MERGE_UNPARSED" = "1" ] || [ "$raw_n" -gt "$DL_MERGE_COUNT" ]; then MCT_VERDICT=unparsed; return 0; fi
    if [ "$DL_MERGE_COUNT" -gt 1 ]; then MCT_VERDICT=multiple; return 0; fi
    MCT_VERDICT=merge
}

# shellcheck disable=SC2034 # out and rc are the results, read by the sourcing check
mct_emulate() {
    mct_verdict "$1"
    out=""
    case "$MCT_VERDICT" in
        free) rc=0 ;;
        own-command) rc=2; out="[guard-risk-tier] BLOCKED: merge gate: merge must be its own command: $DL_MERGE_OWN_WHY [reason=merge-not-own-command]" ;;
        unparsed) rc=2; out="[guard-risk-tier] BLOCKED: merge gate: this command looks like a PR merge but could not be parsed as exactly one merge invocation [reason=merge-unparsed]" ;;
        multiple) rc=2; out="[guard-risk-tier] BLOCKED: merge gate: this command contains $DL_MERGE_COUNT merge invocations [reason=merge-multiple]" ;;
        merge) rc=2; out="[guard-risk-tier] BLOCKED: merge gate: one merge, held at the tier logic (gh absent) [reason=unresolved]" ;;
        *) rc=3 ;;
    esac
}

# shellcheck disable=SC2034 # rc is the result, read by the sourcing check
mct_rundir() {
    local cmd="$1" pcwd="$2"
    ( cd "$pcwd" 2>/dev/null || exit 9
      hook_resolve_run_dir "$cmd" "$pcwd"
      hook_onswitch_present
      case $? in 1) exit 1 ;; *) exit 0 ;; esac )
    rc=$?
}
