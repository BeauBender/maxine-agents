# shellcheck shell=bash
# lib/bounded.sh -- the ONE time box for a command that may hang: a `gh` call against a remote
# that never answers, an ssh probe, a push.
# SOURCED, not executed: no `set -e`/`set -u` here. bash-3.2 safe, no process substitution.
# maxine-agents-only (reached cross-plugin via `devloop_plugin_root maxine-agents`).
# Why: the idiom `perl -e 'alarm N; exec @ARGV' cmd` does not bound a Go program such as gh.
# After the exec the alarm goes to gh itself, and the Go runtime ignores SIGALRM.
#   devloop_bounded <seconds> <cmd> [args...]; exit: the command's own, 124 on the bound,
#   127 cannot start, 125 the box cannot start. _DL_BOX_PERL is the watcher, also run by
#   lib/committed-config.sh devloop_scrubbed_run. Selftest: tests/check-bounded.sh

# The time-box watcher. Layout: watcher W (this perl, stays in the CALLER's
# process group) -> child C (own group, exec's the command) + sentinel S (in
# C's group, holds the read end of a pipe whose write end only W keeps). Any
# way W ends -- normal exit, timeout (124), TERM/INT/HUP, SIGKILL of W or of
# the caller's whole group, or the caller dying (getppid changes) -- closes the
# pipe, S sees EOF and TERMs then KILLs C's whole group (background children
# included). The write end is close-on-exec, so the command never holds it.
# (read, not $(cat <<...): bash 3.2 scans a heredoc body inside $( ) for quotes and parentheses)
IFS= read -r -d '' _DL_BOX_PERL <<'PERL' || :
use POSIX ":sys_wait_h";
BEGIN { eval { require Time::HiRes; Time::HiRes->import("time"); 1 } }
my $t = shift;
pipe(my $r, my $w) or exit 125;
my $ppid = getppid();
my $c = fork();
defined $c or exit 125;
if (!$c) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV; exit 127 }
setpgrp($c, $c);
my $s = fork();
defined $s or do { kill "KILL", -$c; exit 125 };
if (!$s) {
    close $w;
    # joined the command group, or it is already gone: then there is nothing to kill
    exit 0 unless setpgrp(0, $c) && getpgrp() == $c;
    # no stdio of its own, so a caller that captures the output of the box does not wait on it
    open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null");
    $SIG{TERM} = "IGNORE"; $SIG{INT} = "IGNORE"; $SIG{HUP} = "IGNORE";
    my $b; sysread($r, $b, 1);
    kill "TERM", -$c; select(undef, undef, undef, 1); kill "KILL", -$c;
    exit 0;
}
close $r;
$SIG{TERM} = sub { exit 143 }; $SIG{INT} = sub { exit 130 }; $SIG{HUP} = sub { exit 129 };
my $deadline = time + $t;
my $nap = 0.01;
while (1) {
    my $x = waitpid($c, WNOHANG);
    if ($x == $c) { my $st = $?; exit(($st & 127) ? 128 + ($st & 127) : ($st >> 8)); }
    exit 124 if time >= $deadline;
    exit 143 if getppid() != $ppid;
    select(undef, undef, undef, $nap);
    $nap = $nap * 2 > 0.25 ? 0.25 : $nap * 2;
}
PERL

# devloop_bounded <seconds> <cmd> [args...]: runs <cmd> in its own process group, TERMed then KILLed
# whole at the bound or whenever the watcher ends (TERM/INT/HUP, SIGKILL, the caller dying).
# Exit: the command's own, 124 on the bound, 127 cannot start, 125 the box cannot start.
devloop_bounded() {
    local secs="$1"
    shift
    if command -v perl >/dev/null 2>&1; then
        # an empty program (the heredoc above not materialised) would make `perl -e ""` run
        # nothing and exit 0 -- a silent success; the box failed, so say so
        [ -n "${_DL_BOX_PERL:-}" ] || return 125 # GUARD:boxprog
        perl -e "$_DL_BOX_PERL" "$secs" "$@"
    elif command -v timeout >/dev/null 2>&1; then timeout -k 1 "$secs" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout -k 1 "$secs" "$@"
    else "$@"
    fi
}
