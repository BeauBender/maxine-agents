#!/bin/bash
# plugins/maxine-agents/lib/merge-queue-ci.sh -- the merge queue's CI verdict as pure functions.
# Sourced by scripts/merge-queue.sh; selftest tests/check-merge-queue-ci.sh drives it on canned input.
# No I/O, no clock, no sleep: callers pass the rows, the time and the knobs in. bash 3.2.

# devloop_mq_decimal <digits>: strip leading zeros so the value is plain decimal ("08" -> 8, "00" -> 0). No 10# (it evaluates its operand).
devloop_mq_decimal() { _mqci_d=${1#"${1%%[!0]*}"}; printf '%s' "${_mqci_d:-0}"; }

# devloop_mq_cap <decimal> <cap>: clamp a normalised decimal to <cap>. The LENGTH is compared first, so a value too long for
# bash's 64-bit arithmetic (30 digits wraps negative in $(( )) and errors in [ -gt ]) is replaced before any number sees it.
devloop_mq_cap() { if [ "${#1}" -gt "${#2}" ]; then printf '%s' "$2"; elif [ "$1" -gt "$2" ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

# devloop_mq_ci_knob <raw> <default> <cap> <min>: one wait knob, normalised -- non-digits fall back to <default> (read as
# decimal, a leading zero is not octal), capped by length first, floored at <min> (a poll of 0 is a tight loop).
devloop_mq_ci_knob() {
    _mqci_v=$1
    case "$_mqci_v" in ''|*[!0-9]*) _mqci_v=$2 ;; esac
    _mqci_v=$(devloop_mq_decimal "$_mqci_v")
    _mqci_v=$(devloop_mq_cap "$_mqci_v" "$3")
    [ "$_mqci_v" -ge "$4" ] || _mqci_v=$4
    printf '%s' "$_mqci_v"
}

# devloop_mq_ci_verdict <rc> <rows> <repo>: sets ci_state (pass|fail|pending|none|unavailable), ci_failed, ci_detail from one
# checks read. <rows> is devloop_pr_rest_checks output ("bucket name" per line) and <rc> its exit status; <repo> is the slug the read
# used (empty = it could not be resolved, <rows> then carries the reason). A failed, truncated or capped read is "unavailable", never
# "none"; rows read before a cut still count (a fail or pending row wins over the cut).
# shellcheck disable=SC2034 # ci_state, ci_failed and ci_detail are the results, read by the caller
devloop_mq_ci_verdict() {
    ci_failed=$(printf '%s\n' "$2" | awk '$1=="fail"||$1=="cancel"{ b=$1; $1=""; sub(/^ /,""); printf "%s%s (%s)", (n++?", ":""), $0, b }')
    ci_detail=""
    if [ "$1" -ne 0 ]; then
        if [ -n "$ci_failed" ]; then ci_state=fail
        elif printf '%s\n' "$2" | awk '$1=="pending"{p=1} END{exit !p}'; then ci_state=pending
        elif [ -z "$3" ]; then ci_state=unavailable; ci_detail="$2"
        else ci_state=unavailable; ci_detail="REST checks read failed (rc=$1)"; fi
    elif [ -z "$(printf '%s' "$2" | tr -d '[:space:]')" ]; then
        ci_state=none
    elif [ -n "$ci_failed" ]; then ci_state=fail
    elif printf '%s\n' "$2" | awk '$1=="pending"{p=1} END{exit !p}'; then ci_state=pending
    else ci_state=pass; fi
}

# devloop_mq_ci_sleep <state> <mode> <now> <start> <deadline> <grace> <poll>: the wait decision after a read. Prints the seconds to
# sleep and returns 0 to read again; returns 1 (prints nothing) when the wait is over. pending waits to the deadline; none waits to the
# deadline under "require", else for the grace window (never sleeping past the grace still left); anything else ends it.
devloop_mq_ci_sleep() {
    case "$1" in
        (pending) [ "$3" -lt "$5" ] || return 1 ;;
        (none)
            if [ "$2" = "require" ]; then [ "$3" -lt "$5" ] || return 1
            else [ $(( $3 - $4 )) -lt "$6" ] || return 1; fi ;;
        (*) return 1 ;;
    esac
    _mqci_s=$7
    if [ "$1" = none ] && [ "$2" != "require" ]; then
        _mqci_left=$(( $6 - ($3 - $4) ))
        [ "$_mqci_left" -ge "$_mqci_s" ] || _mqci_s=$_mqci_left
        [ "$_mqci_s" -ge 1 ] || _mqci_s=1
    fi
    printf '%s' "$_mqci_s"
}

# devloop_mq_ci_action <state> <mode>: what the queue does with the settled state -- merge | fail (exit 18) | pending (exit 17, still
# running) | hold (exit 17, no checks and merge.ciChecks=require) | notice (merge on the local gate alone, with a notice).
devloop_mq_ci_action() {
    case "$1" in
        (pass) printf merge ;;
        (fail) printf fail ;;
        (pending) printf pending ;;
        (*) if [ "$2" = "require" ]; then printf hold; else printf notice; fi ;;
    esac
}
