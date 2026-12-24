#!/bin/bash
# scripts/receipt.sh -- the evidence receipt: a compact, structured record that lets a person reconstruct WHY a change was accepted,
# assembled from what the loop already logs and attached to the PR (the PR is the audit record; a transcript is not a receipt). One
# receipt per change at <repo>/.claude/.receipts/<card>-<sha7>.json (tier-c, gitignored), rendered as markdown for the PR comment.
#   build <card> [--pr N] [--branch B] [--base <ref>] [--head <ref>] [--reviewed-head <sha>] [--reviewers "a,b"] [--approver <who>] [--check k=v ...] [--md]
#       assemble the receipt; prints the JSON path (or the markdown with --md); the sections are listed above the `build` arm
#   attach <card> <pr>       post the receipt markdown as a PR comment (`gh pr comment --body-file`, pinned to origin's repo with -R);
#                            best-effort: no gh -> "skipped", exit 0; a gh failure names the repo and gh's first stderr line, exit 0
#   sample <card> [--head <ref>] [--tier <T>]   the platform-selected human-review sample: rc 0 = sampled, rc 1 = not (see the `sample` arm)
#   file-sample <card> <pr>                     file a human-review card for a merged PR (see the `file-sample` arm); best-effort
#   digest [--since ISO8601 | --days N]         one line per receipt since the cutoff (default 1 day); always exit 0
# Exit codes: 0 ok, 1 (`sample` only: not sampled), 2 usage / not a git repo. No jq (pure printf JSON), no network except `attach`'s gh
# call and the reads lib/redact.sh makes when a review stamp has older faults, Notes or a list of places. bash-3.2-safe.
set -u

_rc_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rc_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/branch-slug.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/origin-slug.sh"
# shellcheck source=/dev/null
. "$_rc_dir/../lib/doc-only.sh"        # devloop_default_base_ref
# shellcheck source=/dev/null
. "$_rc_dir/../lib/redact.sh"

die() { echo "receipt: $*" >&2; exit 2; }

_rc_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}
_rc_int() { case "${1:-}" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$1" ;; esac; }
_rc_now() { date -u +%FT%TZ 2>/dev/null || printf '1970-01-01T00:00:00Z'; }
_rc_jfield() { printf '%s' "$1" | sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p' | head -1; }
_rc_jnum() { printf '%s' "$1" | sed -n 's/.*"'"$2"'":\([0-9][0-9]*\).*/\1/p' | head -1; }

root=$(_devloop_repo_root) || die "not in a git repo"
[ -n "$root" ] || die "not in a git repo"
rdir="${RECEIPT_DIR:-$root/.claude/.receipts}"
spend_log="${MODEL_SPEND_LOG:-$root/.claude/.model-spend.jsonl}"
catch_log="${REVIEW_CATCH_LOG:-$root/.claude/.review-catches.jsonl}"
loop_log="${LOOP_TELEMETRY_LOG:-$root/.claude/.loop-telemetry.jsonl}"
esc_log="${ESCALATIONS_LOG:-$root/.claude/.escalations.jsonl}"

# _rc_writable -- the tier-c coverage guard (vsm.sh's posture): on the
# default path write only when the dir is gitignored; RECEIPT_DIR bypasses.
_rc_writable() {
    [ -n "${RECEIPT_DIR:-}" ] && return 0
    git -C "$root" check-ignore -q ".claude/.receipts/x" 2>/dev/null
}

_rc_sample_rate() { # _rc_sample_rate <tier>
    local r
    # devloop-config-key: risk.sampleRate.L risk.sampleRate.M risk.sampleRate.H
    r=$(devloop_config "risk.sampleRate.$1" 2>/dev/null) || r=""
    case "$r" in ''|*[!0-9]*) case "$1" in L) r=5 ;; M) r=20 ;; *) r=0 ;; esac ;; esac
    printf '%s' "$r"
}

_rc_sample_decide() { # _rc_sample_decide <card> <head-sha> <tier> -> prints "<sampled> <rate> <roll>"
    local rate roll hex
    rate=$(_rc_sample_rate "$3")
    hex=$(printf '%s:%s:%s' "$1" "$2" "$(date -u +%F)" | git hash-object --stdin 2>/dev/null | cut -c1-6)
    [ -n "$hex" ] || hex="ffffff"
    roll=$(( 0x$hex % 100 ))
    if [ "$roll" -lt "$rate" ]; then printf 'true %s %s\n' "$rate" "$roll"; else printf 'false %s %s\n' "$rate" "$roll"; fi
}

_rc_head_sha() { # _rc_head_sha <ref-or-empty>
    local ref="${1:-HEAD}" sha
    sha=$(git rev-parse --verify -q "$ref^{commit}" 2>/dev/null) || sha=$(git -C "$root" rev-parse --verify -q "$ref^{commit}" 2>/dev/null) || sha=""
    printf '%s' "$sha"
}

_rc_receipt_path() { # _rc_receipt_path <card> <head-sha>
    printf '%s/%s-%s.json' "$rdir" "$1" "$(printf '%s' "$2" | cut -c1-7)"
}

_rc_latest_receipt() { # _rc_latest_receipt <card> -> newest receipt path for the card
    ls -t "$rdir/$1"-*.json 2>/dev/null | head -1
}

# _rc_render_md <receipt-json-text> -- the receipt's own part of the PR comment.
_rc_render_md() {
    local j="$1"
    printf '## Evidence receipt -- %s\n\n' "$(_rc_jfield "$j" card)"
    printf '| | |\n|---|---|\n'
    printf '| Task | `%s` %s (PR #%s, branch `%s`) |\n' "$(_rc_jfield "$j" card)" "$(_rc_jfield "$j" title)" "$(_rc_jnum "$j" pr)" "$(_rc_jfield "$j" branch)"
    printf '| Versions | base `%s` -> head `%s`; maxine-agents %s |\n' "$(_rc_jfield "$j" base_sha | cut -c1-7)" "$(_rc_jfield "$j" head_sha | cut -c1-7)" "$(_rc_jfield "$j" plugin_version)"
    printf '| Actors | author `%s`, session `%s`, reviewers `%s`, approver `%s` |\n' "$(_rc_jfield "$j" author)" "$(_rc_jfield "$j" session)" "$(_rc_jfield "$j" reviewers)" "$(_rc_jfield "$j" approver)"
    printf '| Assets | %s file(s), %s line(s); risk tier **%s** (planned %s, cap %s) -- %s |\n' "$(_rc_jnum "$j" files)" "$(_rc_jnum "$j" lines)" "$(_rc_jfield "$j" tier)" "$(_rc_jfield "$j" planned)" "$(_rc_jfield "$j" cap)" "$(_rc_jfield "$j" reasons)"
    printf '| Checks | tests-green stamp: %s; test runs on head: %s pass / %s fail; gate.lint: %s%s |\n' "$(_rc_jfield "$j" stamp)" "$(_rc_jnum "$j" test_pass)" "$(_rc_jnum "$j" test_fail)" "$(_rc_jfield "$j" lint)" "$(_rc_jfield "$j" checks_extra)"
    printf '| Findings | %s review-catch row(s): %s |\n' "$(_rc_jnum "$j" findings)" "$(_rc_jfield "$j" findings_summary)"
    printf '| Approvals | merge=%s; sampled for human review: %s (rate %s%%); branch protection: %s |\n' "$(_rc_jfield "$j" merge)" "$(_rc_jfield "$j" sampled)" "$(_rc_jnum "$j" sample_rate)" "$(_rc_jfield "$j" branch_protection)"
    printf '| Rollback | %s; verified: %s |\n' "$(_rc_jfield "$j" rollback)" "$(_rc_jfield "$j" rollback_verified)"
    printf '| Cost | %s tokens, %s tool uses, %s ms, %s escalation(s) |\n' "$(_rc_jnum "$j" tokens)" "$(_rc_jnum "$j" tool_uses)" "$(_rc_jnum "$j" duration_ms)" "$(_rc_jnum "$j" escalations)"
    printf '\n<sub>Generated by maxine-agents `scripts/receipt.sh` at %s. Streams: %s.</sub>\n' "$(_rc_jfield "$j" ts)" "$(_rc_jfield "$j" streams)"
}

# _rc_findings_md -- `review-stamp.sh show --findings` on stdin, as an indented code block. The words are a model's: in such a block
# GitHub renders no HTML, heading, table, link or @name, and it has no closing marker a quoted line could forge. A bot that searches
# the raw comment still sees a quoted @name, so a space parts the two. A long line breaks at spaces.
_rc_findings_md() {
    LC_ALL=C sed 's/@\([A-Za-z0-9]\)/@ \1/g' | LC_ALL=C awk '
        function out(s) { print "    " s }
        {
            n = index($0, "\t"); pass = substr($0, 1, n - 1); s = substr($0, n + 1); s = substr(s, index(s, "\t") + 1)
            if (pass != last) { if (last != "") print ""; out(pass ":"); last = pass }
            while (length(s) > 116) {
                match(s, /^ */)
                for (p = 116; p > RLENGTH && substr(s, p, 1) != " "; p--) ;
                if (p <= RLENGTH) { p = index(substr(s, 117), " "); if (!p) break; p += 116 }
                out(substr(s, 1, p - 1)); s = substr(s, p + 1)
            }
            out(s)
        }'
}

# _rc_known_private -- rc 0 when the pull request's repository is private and the list of private repositories is under a day old: an older
# list may still name a repository made public since. A list that is due is fetched again first, in the time box of _rc_findings ($secs).
_rc_known_private() {
    local slug
    slug=$(devloop_origin_slug "$root")
    devloop_redact_all_private "$slug" || return 1
    (cd "$root" && devloop_bounded "$secs" /bin/bash "$_rc_dir/redact.sh" --list) >/dev/null 2>&1 </dev/null
    [ $(( $(date +%s) - $(_redact_num_file "$(_redact_state)/private-repos.at") )) -lt 86400 ] && devloop_redact_all_private "$slug"
}

# _rc_box_why <exit code of a time-boxed step> -- why the step gave no result; nothing for 0
_rc_box_why() {
    case "$1" in (0) ;; (124) printf 'it did not finish in %s s' "$secs" ;; (*) printf 'it ended with exit code %s' "$1" ;; esac
}

# _rc_secrets <file> <scratch file> -- each private key and each match of risk.secretPatterns in the file becomes [redacted], in the time
# box of _rc_findings ($secs); prints the reason when that cannot be done. The shipped pattern for a key finds its header only, so a key
# goes first, from its header to its END line or the end of its item. grep finds the other matches, as in risk-tier.sh, and must find
# none afterwards. A pattern can end inside a password, so a match takes what stands behind it up to a blank or a quote. In the search for the
# same fault elsewhere (id Q) and the reason for having none (R), the syntax of an expression can part what a pattern looks for: each such line
# is looked at once more without it, and a match there turns all that the line says into [redacted].
_rc_secrets() {
    local raw pats
    raw=$(cd "$root" && devloop_config risk.secretPatterns 2>/dev/null) || { printf 'risk.secretPatterns could not be read'; return; }
    pats=$(printf '%s' "$raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//' | grep -v '^$')
    case "${pats:+has}$(printf '%s' "$raw" | tr -d '[:space:]')" in
        ('[]'|'has['*']') ;;
        (*) printf 'risk.secretPatterns is not a list of patterns'; return ;;
    esac
    printf '%s' "${pats:+$pats
}" > "$2" || { printf 'no scratch file could be written'; return; }
    devloop_bounded "$secs" perl -e '
        my ($f, $p) = @ARGV; my (%h, @out); my ($end, $last) = ("", ""); $ENV{LC_ALL} = "C";
        open(my $l, "<", $f) or exit 3;
        while (<$l>) {
            chomp; my ($start, $pass, $id, $s) = /^(([^\t]*)\t([^\t]*)\t)(.*)$/ or exit 3;
            $end = "" if length $id || $pass ne $last;
            my ($in, $o) = (length $end, ""); $last = $pass;
            while (1) {
                if (length $end) { $s =~ s/^.*?$end//i or last; $end = "" }
                $s =~ s/^(.*?)-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)//i or do { $o .= $s; last };
                $o .= "$1\[redacted]"; $end = "-----END \Q$2\E[A-Z ]*-----";
            }
            push @out, "$start$o\n" unless $in && $o !~ /\S/;
        }
        sub save { open(my $o, ">", $f) or exit 3; print $o @out; close $o or exit 3 }
        sub hits { open(my $g, "-|", "grep", "-a", $_[0], "-i", "-E", "-f", $p, "--", $_[1]) or exit 3; my @g = <$g>; close $g; exit 3 if ($? & 127) || ($? >> 8) > 1; return @g }
        close $l; save();
        if (-s $p) {
            for (hits("-o", $f)) { chomp; $h{$_} = 1 if length }
            my $rx = join "|", map { quotemeta } sort { length $b <=> length $a } keys %h;
            if (%h) { s/(?:$rx)[^ \t\n"\x27\x60]*/[redacted]/g for @out }
        }
        my @w = grep { $out[$_] =~ /^same places\t[QR]\t/ } 0 .. $#out;
        if (@w) {
            my @bare = @out[@w];
            for (@bare) { s/\[\[:(?:space|blank):\]\]|\[ \]|\\s/ /g; s/\\(.)/$1/g; s/ (?:[*+?]|\{[0-9,]*\})/ /g }
            open(my $c, ">", "$p.bare") or exit 3; print $c @bare; close $c or exit 3;
            my @cut = grep { $bare[$_] =~ /-----BEGIN [A-Z0-9 ]*PRIVATE KEY/i } 0 .. $#bare;
            if (-s $p) { /^([0-9]+):/ and push @cut, $1 - 1 for hits("-n", "$p.bare") }
            $out[$w[$_]] =~ s/^([^:]*: ).*/$1\[redacted]/ for @cut;
        }
        save();
        exit 0 unless -s $p;
        exit((system("grep", "-a", "-q", "-i", "-E", "-f", $p, "--", $f) >> 8) == 1 ? 0 : 3)' "$1" "$2" >/dev/null 2>&1 </dev/null
    _rc_box_why "$?"
}

# _rc_findings <text of show --findings> <sha of its stamp> [first line] -- the comment's last section, or one line that says why it is
# left out. No hook sees the gh call of `attach`, so the words are judged here. A credential becomes [redacted] for every repository. Then
# the rules hooks/guard-redact.sh has for a gh write: a private repository gets the rest as it is; for a public or unknown one every hit
# becomes [redacted] and the home directory ~, and the items of the security pass, which can tell how to use a hole that is still open,
# give way to a line that counts them. So do the search for the same fault elsewhere, its paths and the reason for having none: a private
# name written as an expression passes the check for names. Only the counts (id S) are shown. Without a finished check the words stay out.
# Escape sequences and control bytes go first: one beside or inside a name would hide it from the check, and a bare CR ends a line in
# markdown. The home directory is replaced as $HOME has it and as its links resolve. One of one word (/root) is replaced only where a path
# starts with it; a longer one holds the account's name and is replaced wherever it stands, also with a dash for every other character, as
# Claude Code names its project folders.
_rc_findings() {
    local t f secs esc held=0 why="" what="Older faults and Notes"
    [ -n "$1" ] || return 0
    case "$1" in
        (*"same places"$'\t'*) what="$what, and the search for the same fault elsewhere" ;;
    esac
    case "${MAXINE_AGENTS_REDACT_SECONDS:-}" in ([1-9]|1[0-9]) secs="$MAXINE_AGENTS_REDACT_SECONDS" ;; (*) secs=20 ;; esac
    t=$(mktemp -d "${TMPDIR:-/tmp}/devloop-receipt.XXXXXX" 2>/dev/null) || t=""
    f="$t/words"; esc=$(printf '\033')
    if [ -z "$t" ] || ! printf '%s\n' "$1" | LC_ALL=C sed "s:${esc}\[[0-?]*[ -/]*[@-~]::g;s:${esc}[#%()*+]\{0,1\}[0-Zc]::g" | LC_ALL=C tr -d '\000-\010\013-\037\177' > "$f" \
        || [ ! -s "$f" ]; then why="no scratch file could be written"
    elif ! command -v perl >/dev/null 2>&1; then why="perl is not on PATH"
    elif why=$(_rc_secrets "$f" "$t/patterns"); [ -n "$why" ]; then :
    elif _rc_known_private; then :
    elif ! devloop_redact_known; then why="the list of private repositories has never been fetched on this machine: run scripts/redact.sh --refresh"
    else
        held=$(LC_ALL=C awk -F '\t' '$1 == "security" && $2 != "" { n++ } END { print n + 0 }' "$f")
        LC_ALL=C awk -F '\t' '
            $1 == "security" { if ($2 != "") n++; if (n) next }
            $1 == "same places" && $2 != "S" {
                if (!said++) print $1 "\tS\t" ($2 == "R" ? "no search was made: a reason was given, and it" : "the search") " stands in the stamp on the machine that wrote it"
                next
            }
            { print }' "$f" > "$t/shown" \
            && (cd "$root" && TMPDIR="$t" devloop_bounded "$secs" /bin/bash "$_rc_dir/redact.sh" --apply "$t/shown") >/dev/null 2>&1 </dev/null \
            && perl -pe 'use Cwd ();
                BEGIN { for ($ENV{HOME} || "", Cwd::realpath($ENV{HOME} || "/") || "") { (my $p = $_) =~ s{/+$}{}; $homes{$p} = 1 if length $p } }
                for $h (sort { length $b <=> length $a } keys %homes) {
                    ($d = $h) =~ s{[^A-Za-z0-9]}{-}g; $l = $h =~ m{/.*/} ? "" : "(?<![A-Za-z0-9.])";
                    s{\Q$d\E(?![A-Za-z0-9])[A-Za-z0-9-]*}{~}g unless $l;
                    s{$l\Q$h\E(?![_-]*[A-Za-z0-9])}{~}g
                }' "$t/shown" > "$t/checked"
        why=$(_rc_box_why "$?")
        f="$t/checked"
    fi
    if [ -n "$why" ]; then
        printf '%s are left out: the check for credentials and private names could not be made (%s).\n' "$what" "$why"
    else
        printf '### %s\n\n' "$what"
        [ -z "${3:-}" ] || printf '%s\n\n' "$3"
        [ "$held" = 0 ] || printf 'The older faults and Notes of the security review (%s) are left out, because this repository may be public: `review-stamp.sh show --findings --head %s` prints them on this machine until the saved report is removed.\n\n' "$held" "$2"
        _rc_findings_md < "$f"
    fi
    [ -z "$t" ] || rm -rf "${t:?}"
}

# _rc_md <receipt-json-text> <section of _rc_findings> -- the PR comment body: the receipt, then the reviewers' words, so a cut (GitHub
# refuses a comment over 65536 characters) takes the words first.
_rc_md() {
    {
        _rc_render_md "$1"
        [ -z "$2" ] || printf '\n%s\n' "$2"
    } | LC_ALL=C awk '
        { n += length($0) + 1 }
        n > 65000 { if (!cut++) print "\nCut here: the receipt reached the GitHub limit for a comment. The rest is in the saved review reports."; next }
        { print }'
}

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: receipt.sh {build <card> [opts]|attach <card> <pr>|sample <card> [--head <ref>] [--tier <T>]|file-sample <card> <pr>|digest [--since ISO|--days N]}"
shift

case "$cmd" in
# build: sections are task (card, title, pr, branch), actors (author = the implementer model from .model-spend.jsonl, session identity,
# reviewers, approver), versions (base/head sha, plugin version), assets (files, the risk-tier.sh verdict), checks (the tests-green stamp
# vs head, test_run rows for head from loop telemetry, gate.lint configured, plus every --check k=v the caller supplies; the merge queue
# passes gate=pass), findings (.review-catches.jsonl rows for the card), approvals (auto|human per the tier cap; sampled flag + rate;
# branch protection: unknown, the plugin cannot see it), rollback (strategy; verified=false, honestly), cost (tokens, tool uses,
# wall-clock, escalations for the card). The markdown also ends with the text of the stamp's older faults and Notes, and how many places
# with the same fault a fix found and answered (the search itself only in a private repository, see _rc_findings). A head without a stamp of its own shows those of the --reviewed-head stamp, whose commit the first
# line names; without either, one line says so.
build)
    card="${1:-}"; [ -n "$card" ] || die "build <card> [--pr N] [--branch B] [--base <ref>] [--head <ref>] [--reviewed-head <sha>] [--reviewers a,b] [--approver who] [--check k=v ...] [--md]"
    shift
    pr=""; branch=""; base=""; head=""; reviewed=""; reviewers=""; approver=""; checks_extra=""; md=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --pr) pr="${2:-}"; shift 2 ;;
            --branch) branch="${2:-}"; shift 2 ;;
            --base) base="${2:-}"; shift 2 ;;
            --head) head="${2:-}"; shift 2 ;;
            --reviewed-head) reviewed="${2:-}"; shift 2 ;;
            --reviewers) reviewers="${2:-}"; shift 2 ;;
            --approver) approver="${2:-}"; shift 2 ;;
            --check) checks_extra="${checks_extra:+$checks_extra, }${2:-}"; shift 2 ;;
            --md) md=1; shift ;;
            *) die "build: unknown argument '$1'" ;;
        esac
    done
    [ -n "$head" ] || head="${branch:-HEAD}"
    head_sha=$(_rc_head_sha "$head")
    [ -n "$head_sha" ] || head_sha=$(_rc_head_sha HEAD)
    [ -n "$head_sha" ] || die "cannot resolve a head commit"
    if [ -z "$base" ]; then
        # the default branch as an exact full ref, else the head itself
        base=$(cd "$root" && devloop_default_base_ref 2>/dev/null) || base=""
        [ -n "$base" ] || base="$head_sha"
    fi
    base_sha=$(_rc_head_sha "$base"); [ -n "$base_sha" ] || base_sha="$head_sha"
    [ -n "$branch" ] || branch=$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "-")
    case "$pr" in ''|*[!0-9]*) pr=0 ;; esac

    # task
    title=""
    if [ -x "$_rc_dir/kanban.sh" ]; then
        title=$(cd "$root" && "$_rc_dir/kanban.sh" show "$card" 2>/dev/null | sed -n 's/^# *//p' | head -1)
    fi
    # assets: the risk verdict
    verdict=$(cd "$root" && "$_rc_dir/risk-tier.sh" classify --base "$base_sha" --head "$head_sha" --card "$card" --json 2>/dev/null) || verdict=""
    tier=$(_rc_jfield "$verdict" tier); [ -n "$tier" ] || tier="-"
    planned=$(_rc_jfield "$verdict" planned); [ -n "$planned" ] || planned="-"
    cap=$(_rc_jfield "$verdict" cap); [ -n "$cap" ] || cap="-"
    merge=$(_rc_jfield "$verdict" merge); [ -n "$merge" ] || merge="-"
    files=$(_rc_jnum "$verdict" files); lines=$(_rc_jnum "$verdict" lines)
    reasons=$(_rc_jfield "$verdict" reasons); [ -n "$reasons" ] || reasons="none"
    changed=$(git -C "$root" diff --name-only "$base_sha...$head_sha" 2>/dev/null | head -50 | tr '\n' ' ')
    # actors
    author="session"
    if [ -f "$spend_log" ]; then
        last_spend=$(grep -F "\"card\":\"$card\"" "$spend_log" 2>/dev/null | tail -1)
        m=$(_rc_jfield "$last_spend" model); [ -n "$m" ] && author="$m"
    fi
    session=$(devloop_session_identity 2>/dev/null || echo "-")
    if [ -z "$reviewers" ] && [ -f "$catch_log" ]; then
        reviewers=$(grep -F "\"card\":\"$card\"" "$catch_log" 2>/dev/null | sed -n 's/.*"tier":"\([^"]*\)".*/orchestrator(\1)/p' | sort -u | paste -sd, - 2>/dev/null)
    fi
    [ -n "$reviewers" ] || reviewers="orchestrator"
    if [ -z "$approver" ]; then
        if [ "$merge" = "human" ]; then approver="human-required"; else approver="agent:$session"; fi
    fi
    pv=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_rc_dir/../.claude-plugin/plugin.json" 2>/dev/null | head -1)
    [ -n "$pv" ] || pv="-"
    # checks
    stamp="missing"
    bslug=$(devloop_branch_slug "$branch")
    # the per-sha marker first (it can only hold its own sha), then the
    # branch marker, then the shared HEAD marker (last-writer-wins across lanes).
    for mk in "$root/.claude/.pr-checks/sha-${head_sha}-tests-green.json" "$root/.claude/.pr-checks/branch-${bslug}-tests-green.json" "$root/.claude/.pr-checks/HEAD-tests-green.json"; do
        [ -f "$mk" ] || continue
        msha=$(_rc_jfield "$(cat "$mk" 2>/dev/null)" sha)
        if [ "$msha" = "$head_sha" ]; then stamp="matches head"; break; else stamp="stale ($(printf '%s' "$msha" | cut -c1-7))"; fi
    done
    test_pass=0; test_fail=0
    if [ -f "$loop_log" ]; then
        rows=$(grep -F '"event":"test_run"' "$loop_log" 2>/dev/null | grep -F "\"sha\":\"$head_sha\"" || true)
        [ -n "$rows" ] && test_pass=$(printf '%s\n' "$rows" | grep -c '"outcome":"pass"' || true)
        [ -n "$rows" ] && test_fail=$(printf '%s\n' "$rows" | grep -c '"outcome":"fail"' || true)
        case "$test_pass" in ''|*[!0-9]*) test_pass=0 ;; esac
        case "$test_fail" in ''|*[!0-9]*) test_fail=0 ;; esac
    fi
    lint="not configured"; devloop_config gate.lint >/dev/null 2>&1 && lint="configured"
    # the review stamp (scripts/review-stamp.sh) is the authority
    # for the review row; a free-text --check review=... is still accepted
    # and appended for compatibility.
    rsj=$(cd "$root" && "$_rc_dir/review-stamp.sh" show --head "$head_sha" 2>/dev/null) || rsj=""
    rs_head="$head_sha"; rs_note=""
    if [ -z "$rsj" ] && [ -n "$reviewed" ]; then
        reviewed=$(_rc_head_sha "$reviewed")
        if [ -n "$reviewed" ] && (cd "$root" && "$_rc_dir/review-stamp.sh" show --head "$reviewed" >/dev/null 2>&1); then
            rs_head="$reviewed"
            rs_note="From the review of $(printf '%s' "$reviewed" | cut -c1-7), before the merge queue rebuilt this change."
        fi
    fi
    rs_text=$(cd "$root" && "$_rc_dir/review-stamp.sh" show --findings --head "$rs_head" 2>/dev/null) || rs_text=""
    rs_text=$(_rc_findings "$rs_text" "$rs_head" "$rs_note")
    [ -n "$rsj$rs_note" ] || rs_text="No review stamp for this head, so no older faults or Notes are shown."
    if [ -n "$rsj" ]; then
        # whose text the report is, only as one of the three words that write gives; a stamp of an older version has none
        rs_passes=$(printf '%s\n' "$rsj" | grep '^    {"name":' \
            | sed -E -e 's/.*"name":"([^"]*)","verdict":"([^"]*)".*"source":"(handed-in|not-matched|unknown)".*/\1=\2 (\3)/' \
                -e 's/.*"name":"([^"]*)","verdict":"([^"]*)".*/\1=\2/' | paste -sd, - 2>/dev/null)
        rs_acc=$(printf '%s\n' "$rsj" | awk '/^  "accepted": \[/{f=1;next} f&&/^  \]/{f=0} f&&/"/{n++} END{print n+0}')
        rs_from=$(_devloop_getpath "$rsj" amended_from)
        rs_line="review stamp: ${rs_passes}, blockers_open $(_devloop_getpath "$rsj" blockers_open), important_open $(_devloop_getpath "$rsj" important_open), accepted ${rs_acc}"
        [ -n "$rs_from" ] && rs_line="${rs_line}, amended from $(printf '%s' "$rs_from" | cut -c1-7)"
        checks_extra="${rs_line}${checks_extra:+; $checks_extra}"
        [ -n "$checks_extra" ] && checks_extra="; $checks_extra"
    else
        [ -n "$checks_extra" ] && checks_extra="; $checks_extra"
    fi
    # findings
    findings=0; findings_summary="none"
    if [ -f "$catch_log" ]; then
        frows=$(grep -F "\"card\":\"$card\"" "$catch_log" 2>/dev/null || true)
        if [ -n "$frows" ]; then
            findings=$(printf '%s\n' "$frows" | grep -c . || true)
            findings_summary=$(printf '%s\n' "$frows" | sed -n 's/.*"catch_type":"\([^"]*\)","severity":"\([^"]*\)","rounds":\([0-9]*\).*/\1\/\2\/r\3/p' | paste -sd, - 2>/dev/null)
        fi
    fi
    # approvals: the sample decision (H is human-gated already)
    # shellcheck disable=SC2046 # word-split on purpose: the helper prints space-separated fields
    set -- $(_rc_sample_decide "$card" "$head_sha" "$tier")
    sampled="${1:-false}"; sample_rate="${2:-0}"; sample_roll="${3:-0}"
    # cost
    tokens=0; tool_uses=0; duration_ms=0; escalations=0
    if [ -f "$spend_log" ]; then
        # shellcheck disable=SC2046 # word-split on purpose: the helper prints space-separated fields
        set -- $(grep -F "\"card\":\"$card\"" "$spend_log" 2>/dev/null | awk '
            { t=0; u=0; d=0
              if (match($0, /"tokens":[0-9]+/)) t=substr($0, RSTART+9, RLENGTH-9)
              if (match($0, /"tool_uses":[0-9]+/)) u=substr($0, RSTART+12, RLENGTH-12)
              if (match($0, /"duration_ms":[0-9]+/)) d=substr($0, RSTART+14, RLENGTH-14)
              T+=t; U+=u; D+=d }
            END { printf "%d %d %d\n", T, U, D }')
        tokens="${1:-0}"; tool_uses="${2:-0}"; duration_ms="${3:-0}"
    fi
    [ -f "$esc_log" ] && escalations=$(grep -cF "\"card\":\"$card\"" "$esc_log" 2>/dev/null || true)
    case "$escalations" in ''|*[!0-9]*) escalations=0 ;; esac
    streams="model-spend,review-catches,loop-telemetry,escalations,pr-checks"

    json=$(printf '{"ts":%s,"card":%s,"title":%s,"pr":%s,"branch":%s,"base_sha":%s,"head_sha":%s,"plugin_version":%s,"author":%s,"session":%s,"reviewers":%s,"approver":%s,"files":%s,"lines":%s,"changed":%s,"tier":%s,"planned":%s,"cap":%s,"merge":%s,"reasons":%s,"stamp":%s,"test_pass":%s,"test_fail":%s,"lint":%s,"checks_extra":%s,"findings":%s,"findings_summary":%s,"sampled":%s,"sample_rate":%s,"sample_roll":%s,"branch_protection":%s,"rollback":%s,"rollback_verified":%s,"tokens":%s,"tool_uses":%s,"duration_ms":%s,"escalations":%s,"streams":%s}' \
        "$(_rc_json_str "$(_rc_now)")" "$(_rc_json_str "$card")" "$(_rc_json_str "$title")" "$(_rc_int "$pr")" "$(_rc_json_str "$branch")" \
        "$(_rc_json_str "$base_sha")" "$(_rc_json_str "$head_sha")" "$(_rc_json_str "$pv")" \
        "$(_rc_json_str "$author")" "$(_rc_json_str "$session")" "$(_rc_json_str "$reviewers")" "$(_rc_json_str "$approver")" \
        "$(_rc_int "$files")" "$(_rc_int "$lines")" "$(_rc_json_str "$changed")" \
        "$(_rc_json_str "$tier")" "$(_rc_json_str "$planned")" "$(_rc_json_str "$cap")" "$(_rc_json_str "$merge")" "$(_rc_json_str "$reasons")" \
        "$(_rc_json_str "$stamp")" "$(_rc_int "$test_pass")" "$(_rc_int "$test_fail")" "$(_rc_json_str "$lint")" "$(_rc_json_str "$checks_extra")" \
        "$(_rc_int "$findings")" "$(_rc_json_str "$findings_summary")" \
        "$sampled" "$(_rc_int "$sample_rate")" "$(_rc_int "$sample_roll")" "$(_rc_json_str "unknown (not visible to the plugin; readiness G4 probes it)")" \
        "$(_rc_json_str "git revert of the squash-merge commit")" "$(_rc_json_str "false")" \
        "$(_rc_int "$tokens")" "$(_rc_int "$tool_uses")" "$(_rc_int "$duration_ms")" "$(_rc_int "$escalations")" "$(_rc_json_str "$streams")")

    if _rc_writable; then
        mkdir -p "$rdir" 2>/dev/null || true
        out=$(_rc_receipt_path "$card" "$head_sha")
        printf '%s\n' "$json" > "$out" 2>/dev/null || out=""
        _rc_md "$json" "$rs_text" > "${out%.json}.md" 2>/dev/null || true
    else
        out=""
    fi
    if [ "$md" -eq 1 ]; then
        _rc_md "$json" "$rs_text"
    elif [ -n "$out" ]; then
        printf '%s\n' "$out"
    else
        echo "receipt: .claude/.receipts/ is not gitignored here (run /maxine-agents:init) -- receipt not persisted; use --md to print it" >&2
        _rc_md "$json" "$rs_text"
    fi
    exit 0
    ;;
# sample: deterministic, so neither the agent nor the reviewer picks: git hash-object over "<card>:<head-sha>:<utc-day>" mod 100 <
# risk.sampleRate.<T>; the receipt records the decision. Limitation: the head sha is agent-produced, so a determined agent could grind
# commits to dodge a sample; the receipt (many amends, same day) would show it, and a CI-side sampler can take this job over later
# without changing the contract.
attach)
    card="${1:-}"; pr="${2:-}"
    [ -n "$card" ] && [ -n "$pr" ] || die "attach <card> <pr>"
    command -v gh >/dev/null 2>&1 || { echo "receipt: attach skipped (gh absent)"; exit 0; }
    latest=$(_rc_latest_receipt "$card")
    [ -n "$latest" ] && [ -f "${latest%.json}.md" ] || { echo "receipt: attach skipped (no receipt for $card -- run build first)"; exit 0; }
    # pin the CODE repo (origin's owner/repo). On a fork gh's default is
    # the PARENT; with no slug (no/odd origin) keep gh's own resolution.
    rc_slug=$(devloop_origin_slug "$root" 2>/dev/null || true)
    if rc_err=$(cd "$root" && gh pr comment "$pr" ${rc_slug:+-R "$rc_slug"} --body-file "${latest%.json}.md" 2>&1 >/dev/null); then
        echo "receipt: attached to PR #$pr ($latest)"
    else
        rc_first=$(printf '%s\n' "$rc_err" | sed -n '1p')
        [ -n "$rc_first" ] || rc_first="(gh printed nothing)"
        rc_where="$rc_slug"
        [ -n "$rc_where" ] || rc_where="the gh default repo"
        echo "receipt: attach to PR #$pr in $rc_where failed: $rc_first -- receipt kept at $latest" >&2
    fi
    exit 0
    ;;
# file-sample: file SAMPLE-<card>, a human-review card gated `manual:<owner>` (risk.sampleOwner, else pullMode.owner, else the literal
# "owner"), so no agent ever pulls it as work; slug-id mode makes re-filing a no-op. The owner reviews the merged PR against its
# receipt and clears the gate (`kanban.sh gate-clear SAMPLE-<card>`) or files friction. Best-effort.
sample)
    card="${1:-}"; [ -n "$card" ] || die "sample <card> [--head <ref>] [--tier <T>]"
    shift
    head=""; tier=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --head) head="${2:-}"; shift 2 ;;
            --tier) tier="${2:-}"; shift 2 ;;
            *) die "sample: unknown argument '$1'" ;;
        esac
    done
    head_sha=$(_rc_head_sha "${head:-HEAD}")
    if [ -z "$tier" ]; then
        latest=$(_rc_latest_receipt "$card")
        [ -n "$latest" ] && tier=$(_rc_jfield "$(cat "$latest")" tier)
        [ -n "$tier" ] || tier=$(_rc_jfield "$(cd "$root" && "$_rc_dir/risk-tier.sh" classify --head "$head_sha" --json 2>/dev/null)" tier)
        [ -n "$tier" ] || tier=L
    fi
    # shellcheck disable=SC2046 # word-split on purpose: the helper prints space-separated fields
    set -- $(_rc_sample_decide "$card" "$head_sha" "$tier")
    echo "sample: $card tier=$tier sampled=$1 (rate ${2}%, roll $3)"
    [ "$1" = "true" ] && exit 0
    exit 1
    ;;
file-sample)
    card="${1:-}"; pr="${2:-}"
    [ -n "$card" ] && [ -n "$pr" ] || die "file-sample <card> <pr>"
    owner=$(devloop_config risk.sampleOwner 2>/dev/null) || owner=""
    [ -n "$owner" ] || owner=$(devloop_config pullMode.owner 2>/dev/null) || owner=""
    [ -n "$owner" ] || owner="owner"
    latest=$(_rc_latest_receipt "$card")
    scratch=$(mktemp "${TMPDIR:-/tmp}/SAMPLE.XXXXXX" 2>/dev/null) || die "file-sample: cannot create a private temp file (mktemp)"
    {
        echo '---'
        echo "epic: review-sample"
        echo "depends_on: []"
        echo "gate: \"manual:${owner}\""
        echo "requires: []"
        echo "model: opus"
        echo "kind: chore"
        echo "type: sample"
        echo '---'
        echo
        echo "# SAMPLE-${card} -- human review of an automated approval (PR #${pr})"
        echo
        echo "**Type:** review sample (owner-gated; NOT implementer work)"
        echo
        echo "The loop merged \`${card}\` (PR #${pr}) on its own authority and the platform-selected"
        echo "sample picked it for a human look (FSD audit row 8: a risk-weighted sample of"
        echo "automated approvals is human-reviewed, forever). Review the PR against its receipt"
        echo "(the receipt comment on the PR${latest:+; local copy: \`$latest\`}). The question is a"
        echo "DECISION, not a code read: would you have approved this? If yes, clear the gate:"
        echo "\`kanban.sh gate-clear SAMPLE-${card}\` and move it to done. If no, file the miss as"
        echo "friction (\`/maxine-agents:friction --kind owner-correction\`) so the reviewer, the tier"
        echo "lists or the brief get fixed -- a disagreement here is the signal the whole loop"
        echo "exists to catch."
        echo
        echo "## Acceptance criteria"
        echo "- [ ] A human read the receipt and the diff of PR #${pr}"
        echo "- [ ] Verdict recorded: agree / disagree (+ friction card id when disagree)"
        echo
        echo "## Notes"
        echo "Filed by \`scripts/receipt.sh file-sample\`; gated \`manual:${owner}\` so no agent pulls it."
    } > "$scratch"
    if (cd "$root" && "$_rc_dir/file-card.sh" --id "SAMPLE-${card}" --file "$scratch" --kebab "review-sample" --origin review-sample) >/dev/null 2>&1; then
        echo "receipt: filed SAMPLE-${card} (gated manual:${owner})"
    else
        echo "receipt: could not file SAMPLE-${card} (already filed, or the kanban plane is unreachable) -- the receipt still records sampled=true" >&2
    fi
    rm -f "$scratch"
    exit 0
    ;;
# digest: one line per receipt since the cutoff (default 1 day): card, tier, merge mode, sampled, checks, pr; the switching-point
# report for an unattended run; always exit 0.
digest)
    since=""; days=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --since) since="${2:-}"; shift 2 ;;
            --days) days="${2:-}"; shift 2 ;;
            *) die "digest [--since ISO8601 | --days N]" ;;
        esac
    done
    if [ -z "$since" ]; then
        case "$days" in ''|*[!0-9]*) days=1 ;; esac
        since=$(date -u -d "-${days} days" +%FT%TZ 2>/dev/null || date -u -v "-${days}d" +%FT%TZ 2>/dev/null || echo "1970-01-01T00:00:00Z")
    fi
    n=0; auto=0; human=0; sampled=0; failed=0
    for f in "$rdir"/*.json; do
        [ -f "$f" ] || continue
        j=$(cat "$f")
        ts=$(_rc_jfield "$j" ts)
        [ "$ts" \< "$since" ] && continue
        n=$((n + 1))
        m=$(_rc_jfield "$j" merge); s=$(_rc_jfield "$j" sampled)
        [ "$m" = "human" ] && human=$((human + 1)) || auto=$((auto + 1))
        [ "$s" = "true" ] && sampled=$((sampled + 1))
        tf=$(_rc_jnum "$j" test_fail); [ "${tf:-0}" -gt 0 ] && failed=$((failed + 1))
        printf '%s  %-12s tier=%s merge=%-5s sampled=%-5s stamp=%s tests=%s/%s findings=%s pr=%s\n' \
            "$ts" "$(_rc_jfield "$j" card)" "$(_rc_jfield "$j" tier)" "$m" "$s" "$(_rc_jfield "$j" stamp)" \
            "$(_rc_jnum "$j" test_pass)" "$(_rc_jnum "$j" test_fail)" "$(_rc_jnum "$j" findings)" "$(_rc_jnum "$j" pr)"
    done
    echo "digest: $n receipt(s) since $since -- $auto auto-merged, $human held for a human, $sampled sampled for review, $failed with failing test runs"
    exit 0
    ;;
*)
    die "unknown command '$cmd' (want build|attach|sample|file-sample|digest)"
    ;;
esac
