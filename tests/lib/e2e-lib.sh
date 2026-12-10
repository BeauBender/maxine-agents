# shellcheck shell=bash
# tests/lib/e2e-lib.sh -- shared primitives for scripted end-to-end
# scenarios (LOOP15's tests/e2e-swift-hello.sh is the first consumer).
# Generic here on purpose: assertion/reporting/cleanup-tracking helpers
# that any future cross-repo E2E scenario can reuse -- the swift-hello-
# specific phase logic stays in the scenario script itself.
#
# SOURCED, not executed: do not add `set -e`/`set -u` here -- it would leak
# into the caller's shell (same convention as plugins/*/lib/config.sh and
# tests/lib/fixture-repo.sh).
#
# bash-3.2-safe: no associative arrays, no mapfile, no ${var^^}, no
# negative array indices, no process substitution.
#
# Public API:
#   e2e_pass <description>
#       Record one passing assertion (increments E2E_ASSERTS) and print it.
#   e2e_fail <phase> <what>
#       Print "e2e: FAIL <phase>: <what>" to stderr and exit 1 -- the EXIT
#       trap the caller registers (run_cleanup in tests/e2e-swift-hello.sh)
#       still fires, since this is a plain `exit`, not a signal.
#   e2e_assert_eq   <phase> <description> <expected> <actual>
#   e2e_assert_rc   <phase> <description> <expected-rc> <actual-rc>
#   e2e_assert_true <phase> <description> <actual-rc>       (expects 0)
#   e2e_assert_contains  <phase> <description> <haystack> <needle>
#   e2e_assert_not_contains <phase> <description> <haystack> <needle>
#   e2e_assert_not_empty <phase> <description> <value>
#   e2e_assert_file      <phase> <description> <path>
#   e2e_assert_exec      <phase> <description> <path>       (file -x)
#   e2e_track <kind> <field1> [field2] [field3]
#       Append one line to CLEANUP_LOG (kind<TAB>f1<TAB>f2<TAB>f3). The
#       scenario script's own run_cleanup reads this back (populate-array-
#       then-for, never a pipe -- see that script's header) and dispatches
#       on <kind>.
#   e2e_note <message>
#       Plain informational line (not counted as an assertion).

E2E_ASSERTS=0
CLEANUP_LOG=""

e2e_pass() {
    E2E_ASSERTS=$((E2E_ASSERTS + 1))
    printf 'e2e: ok — %s\n' "$1"
}

e2e_fail() {
    printf 'e2e: FAIL %s: %s\n' "$1" "$2" >&2
    exit 1
}

e2e_note() {
    printf 'e2e: note — %s\n' "$1"
}

e2e_assert_eq() {
    if [ "$3" = "$4" ]; then
        e2e_pass "$2"
    else
        e2e_fail "$1" "$2 -- expected '$3', got '$4'"
    fi
}

e2e_assert_rc() {
    if [ "$4" -eq "$3" ]; then
        e2e_pass "$2"
    else
        e2e_fail "$1" "$2 -- expected exit $3, got $4"
    fi
}

e2e_assert_true() {
    if [ "$3" -eq 0 ]; then
        e2e_pass "$2"
    else
        e2e_fail "$1" "$2 -- expected exit 0, got $3"
    fi
}

e2e_assert_contains() {
    case "$3" in
        *"$4"*) e2e_pass "$2" ;;
        *) e2e_fail "$1" "$2 -- expected to find '$4'" ;;
    esac
}

e2e_assert_not_contains() {
    case "$3" in
        *"$4"*) e2e_fail "$1" "$2 -- did not expect to find '$4'" ;;
        *) e2e_pass "$2" ;;
    esac
}

e2e_assert_not_empty() {
    if [ -n "$3" ]; then
        e2e_pass "$2"
    else
        e2e_fail "$1" "$2 -- value was empty"
    fi
}

e2e_assert_file() {
    if [ -f "$3" ]; then
        e2e_pass "$2"
    else
        e2e_fail "$1" "$2 -- file not found: $3"
    fi
}

e2e_assert_exec() {
    if [ -x "$3" ]; then
        e2e_pass "$2"
    else
        e2e_fail "$1" "$2 -- not found or not executable: $3"
    fi
}

# e2e_track <kind> <field1> [field2] [field3] -- see the header for the
# contract. Never fails; pure accumulation into CLEANUP_LOG.
e2e_track() {
    CLEANUP_LOG="${CLEANUP_LOG}${1}	${2:-}	${3:-}	${4:-}
"
}
