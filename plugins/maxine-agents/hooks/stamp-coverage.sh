#!/bin/bash
# PostToolUse hook for Bash tool calls: the coverage marker plane's writer half, the sibling of
# stamp-tests-green.sh for the generic gate.coverage leg every consumer gets, whatever its language.
# On-switch: devloop_enabled. Active when gate.coverage.command is set (empty, the default, means the leg
# is OFF; so does a committed gate.coverage.floor of null, the "no coverage" decision) and the
# just-executed command is that command and it exited 0. Then the total is read from its stdout and
# written under <main-root>/.claude/.pr-checks/ as sha-<full40sha>-coverage.json (per commit; looked up
# first), branch-<slug>-coverage.json (per lane branch; non-protected only) and HEAD-coverage.json (the
# shared last-resort marker), each `{"sha","total","floor","command","timestamp"[,"branch"]}`.
# check-pre-pr.sh (the reader half) requires a marker for the head being PR'd and blocks `gh pr create`
# when its total is below gate.coverage.floor. No-op on any other command, a non-zero exit, a foreign
# cd-target, or outside a git worktree. bash-3.2-safe: no associative arrays, no mapfile, no ${var^^},
# no process substitution. Match, parsing and stamp semantics: the block after `set` below.
set -uo pipefail

# The match is stricter than stamp-tests-green.sh because the total is read from the tool call's WHOLE
# stdout: optional leading `cd <dir> &&` links, then the command as the only other segment, its stdout not
# redirected, no VAR=value/env prefix (see _sc_cmd_matches).
# Coverage command contract (docs/config-spec.md, gate.coverage.command): the LAST non-empty line of its
# stdout is one total percentage -- `73.4`, `73.4%` or `73` -- nothing else on that line. Parsed strictly:
# a last line that is not a number is NOT a pass: no marker is written and the agent gets a PostToolUse
# note saying why (lib/hook-advise.sh). The total is read from the payload's tool_response.stdout
# (tool_response.output as a fallback); a payload carrying neither cannot be stamped and says so.
# The stamp records the measured total whatever the floor: the floor comparison is the reader's job at
# `gh pr create` time, so a floor edited after the run is judged on the config at that time, not a stale
# verdict. A run below the floor still gets a note here, so the agent learns before the PR is refused.
# Telemetry (best-effort, loop-telemetry.sh's contract): every stamped run emits one `coverage` event
# {total, floor, delta, sha, command}; a run whose total could not be read emits none.
# Worktree note: markers anchor at the MAIN repo's .claude/.pr-checks/ (git rev-parse --git-common-dir);
# the directory the gate ran in is resolved from the LEADING `cd <dir> &&` chain only
# (hook_leading_cd_target), as stamp-tests-green.sh does, so writer and reader agree on one path.

_sc_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_sc_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_sc_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_sc_dir/../lib/hook-advise.sh" 2>/dev/null || true
# shellcheck source=/dev/null
. "$_sc_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_sc_dir/../lib/branch-slug.sh"
# shellcheck source=/dev/null
. "$_sc_dir/../lib/command-shape.sh"

devloop_enabled || exit 0
devloop_heartbeat "stamp-coverage.sh"

cov_cmd=$(devloop_config gate.coverage.command "")
[[ -n "$cov_cmd" ]] || exit 0   # the leg is off: nothing to stamp, ever

# The floor as set in the on-disk .claude/maxine-agents.json of the main checkout (what devloop_config
# reads -- not the merged default, which turns null into 0; jq or not, via devloop_config_is_null): `null` is the recorded
# "no coverage" decision and turns the leg off (review correctness I4); absent is the documented
# default 0 (report-only); anything else that is not a number ("80%") is NOT read as 0 (review
# security I2): the total is still stamped, with `"floor":null`, and check-pre-pr blocks on it.
_sc_floor_state=absent _sc_floor=0
# "is it null" and "what is it" from the same awk reader on every host
_sc_frc=0
devloop_config_is_null gate.coverage.floor 2>/dev/null || _sc_frc=$?
[ "$_sc_frc" -eq 0 ] && exit 0   # exactly that key, jq or not
_sc_floor=""
if [ "$_sc_frc" -eq 1 ]; then
    _sc_floor=$(_devloop_awk_getpath "${_MAXINE_AGENTS_CFG_JSON:-}" gate.coverage.floor 2>/dev/null) || _sc_frc=$?
    [ "$_sc_frc" -eq 1 ] && { [ -n "$_sc_floor" ] || _sc_floor=0; }
fi
[ "$_sc_frc" -gt 1 ] && _sc_floor="unreadable"
case "$_sc_floor" in
    *[!0-9.]*|.*|*.|*.*.*) _sc_floor_state=invalid ;;
    *) _sc_floor_state=number ;;
esac

payload=$(cat)
if [[ "$(_devloop_getpath "$payload" tool_input.run_in_background)" == "true" ]]; then exit 0; fi
# moved to the background or interrupted: the run did not finish, and the response carries no exit code
if [[ -n "$(_devloop_getpath "$payload" tool_response.backgroundTaskId)" ]]; then exit 0; fi
if [[ "$(_devloop_getpath "$payload" tool_response.interrupted)" == "true" ]]; then exit 0; fi
command=$(_devloop_getpath "$payload" tool_input.command)
[[ -n "$command" ]] || exit 0
exit_code=$(_devloop_getpath "$payload" tool_response.exit_code)
[[ -n "$exit_code" ]] || exit_code=$(_devloop_getpath "$payload" tool_response.exitCode)
[[ -n "$exit_code" ]] || exit_code=0
payload_cwd=$(_devloop_getpath "$payload" cwd)

# _sc_advise <text> -- a non-blocking note for the agent (exit-0 stderr is never shown, so
# the note goes out as PostToolUse additionalContext JSON on stdout).
_sc_advise() { hook_advise PostToolUse "$1" 2>/dev/null || true; }

# _sc_cmd_plain <entry> -- rc 0 iff gate.coverage.command keeps its contract: one command word
# plus plain arguments, no shell operator, redirect, quote, expansion or newline (wrap anything
# more in a script). A command outside it can never be matched below, so it never stamps.
_sc_cmd_plain() {
    case "$1" in
        *[\;\&\|\<\>\(\)\$\`\"\'\\]*) return 1 ;;
    esac
    case "$1" in *"
"*) return 1 ;; esac
    return 0
}

# _sc_cmd_matches <command> <entry> -- rc 0 iff the tool call ran EXACTLY the coverage command,
# so the call's whole stdout is that command's stdout (the total is read from it).
# Stricter than stamp-tests-green.sh's gate.stampCommands match,
# which trusts only an exit code: data heredocs and quoted spans are blanked first, then the
# command must be a single line of `cd <dir> &&` links (optional, joined by && only) followed by
# ONE segment that is the entry, the entry plus args, or the entry behind ./, sh, bash or
# /bin/bash. Refused anywhere: `;`, `|`, `||`, a lone `&` (background, `&>`, `>&`), `(`, `)`,
# a newline or heredoc, any backslash, and any `$` or backquote outside single quotes (checked on the raw
# command: double quotes do not make a substitution inert). Refused in the command segment: any
# redirect of fd 1 (`>`, `1>`, `>>`) -- `2>file` and `2>&1` are allowed -- and any VAR=value / env / time / nohup
# prefix (`COVERAGE_TEST_COMMAND=true scripts/coverage.sh` would measure a no-op test run;
# review correctness N5). On a refusal that names the command, _sc_why says why.
_sc_why=""
_sc_cmd_matches() {
    local cmd="$1" entry="$2" seg last="" n=0 i=0 pre ok rest raw sq
    _sc_why=""
    raw="$1"
    cmd=$(strip_data_heredocs "$cmd")
    cmd=$(strip_quoted_spans "$cmd")
    case "$cmd" in *"$entry"*) ;; *) return 1 ;; esac
    # on the RAW command: double quotes and unquoted heredoc
    # bodies do not make `$(...)`, `$x` or a backquote inert -- bash still runs a substitution
    # there, and a background writer it starts can append a forged total to stdout. Only a
    # single-quoted span is inert, so any `$` or backquote outside one refuses, and so does a
    # heredoc (its body is a second line).
    case "$raw" in *"
"*) _sc_why="the command spans more than one line (a heredoc or a newline)"; return 1 ;; esac
    # any backslash refuses: an escaped \' outside quotes is a literal quote
    # to bash, but the single-quote strip below would read it as a span delimiter and hide a
    # substitution between two of them. A plain coverage run needs no backslash.
    case "$raw" in *\\*) _sc_why="the command has a backslash (an escaped quote or character would hide what runs)"; return 1 ;; esac
    sq=$(printf '%s' "$raw" | sed "s/'[^']*'//g")
    case "$sq" in *'$'*|*'`'*) _sc_why="the command has a \$ or a backquote outside single quotes (a substitution or expansion runs even inside double quotes)"; return 1 ;; esac
    # `2>&1` merges stderr into stdout and the total is still the last line: allowed;
    # it is removed before the & check, so `2>&1 >file` still refuses on the stdout redirect below
    cmd=$(printf '%s' "$cmd" | sed -E 's/(^|[[:space:]])2>&1([[:space:]]|$)/\1\2/g; s/(^|[[:space:]])2>&1([[:space:]]|$)/\1\2/g')
    case "$cmd" in
        *"
"*) _sc_why="the command spans more than one line"; return 1 ;;
        *"||"*|*";"*|*"|"*) _sc_why="the coverage command is chained with ; | or || (only leading \`cd <dir> &&\` links may come before it, and nothing after it)"; return 1 ;;
        *'$('*|*'`'*|*'('*|*')'*) _sc_why="the command has a subshell or a command substitution"; return 1 ;;
    esac
    cmd=$(printf '%s' "$cmd" | sed 's/&&/\
/g')
    case "$cmd" in *"&"*) _sc_why="the command backgrounds or redirects with & (&, &>, >&)"; return 1 ;; esac
    n=$(printf '%s\n' "$cmd" | wc -l | tr -d ' ')
    while IFS= read -r seg; do
        i=$((i + 1))
        seg="${seg#"${seg%%[![:space:]]*}"}"
        seg="${seg%"${seg##*[![:space:]]}"}"
        if [ "$i" -lt "$n" ]; then
            case "$seg" in
                cd|"cd "*) case "$seg" in *">"*) _sc_why="a leading cd link redirects"; return 1 ;; esac ;;
                *) _sc_why="only \`cd <dir> &&\` links may come before the coverage command"; return 1 ;;
            esac
        else
            last="$seg"
        fi
    done <<SCEOF
$cmd
SCEOF
    ok=0
    for pre in "" "./" "sh " "bash " "/bin/bash "; do
        case "$last" in
            "$pre$entry"|"$pre$entry "*) ok=1 ;;
        esac
    done
    if [ "$ok" -ne 1 ]; then
        case "$last" in
            *"$entry"*) _sc_why="the last segment is not the coverage command itself (a VAR=value, env, time or nohup prefix, or another command word)" ;;
            *) _sc_why="the coverage command is not the last segment" ;;
        esac
        return 1
    fi
    # stdout must reach the tool call: `2>file` / `2>>file` are allowed, every other `>` is not
    rest=$(printf '%s' "$last" | sed -E 's/(^|[[:space:]])2>>?[[:space:]]*[^[:space:]>]+//g')
    case "$rest" in *">"*) _sc_why="the coverage command's stdout is redirected"; return 1 ;; esac
    return 0
}

if ! _sc_cmd_plain "$cov_cmd"; then
    # a compound or quoted gate.coverage.command can never be matched (review correctness I2): say so
    # when the run names it, instead of leaving `gh pr create` blocked with no word why
    case "$command" in
        *"$cov_cmd"*) _sc_advise "[stamp] not stamping coverage: gate.coverage.command ('$cov_cmd') is not one command word plus plain arguments -- shell operators, redirects and quotes are outside its contract (docs/config-spec.md). Wrap it in a script (e.g. scripts/coverage.sh) and set gate.coverage.command to that script" ;;
    esac
    exit 0
fi
if ! _sc_cmd_matches "$command" "$cov_cmd"; then
    [ -n "$_sc_why" ] && _sc_advise "[stamp] not stamping coverage: $_sc_why. Only \`[cd <dir> && ]$cov_cmd [args]\` with stdout left to the tool call is stamped (its last stdout line is the total)"
    exit 0
fi

# The tree the coverage command ran in (the rules shared with stamp-tests-green.sh).
if ! eff_target=$(hook_leading_cd_target "$command" "$payload_cwd"); then
    _sc_advise "[stamp] not stamping coverage: the directory the coverage command ran in cannot be told from the command. Run it as \"cd <dir> && <command>\" (cd links joined by && only), with every command word spelled plainly"
    exit 0
fi
hook_in_jurisdiction "$eff_target" || exit 0
if [[ -n "$payload_cwd" && -d "$payload_cwd" ]]; then
    cd "$payload_cwd" || exit 0
fi
if [[ -z "$eff_target" ]] || ! cd "$eff_target" 2>/dev/null; then
    _sc_advise "[stamp] not stamping coverage: ${eff_target:-the resolved tree} is not a directory that can be entered"
    exit 0
fi

git_common=$(git rev-parse --git-common-dir 2>/dev/null) || exit 0
git_common_abs=$(cd "$git_common" 2>/dev/null && pwd) || exit 0
main_root=$(dirname "$git_common_abs")
sha=$(git rev-parse HEAD 2>/dev/null || echo "")
[[ -z "$sha" ]] && exit 0

if [[ "$exit_code" != "0" ]]; then
    _sc_advise "[stamp] not stamping coverage: '$cov_cmd' exited $exit_code"
    exit 0
fi

# The total: the LAST non-empty stdout line, a bare percentage (a trailing % and whitespace allowed).
stdout=$(_devloop_getpath "$payload" tool_response.stdout)
[[ -n "$stdout" ]] || stdout=$(_devloop_getpath "$payload" tool_response.output)
if [[ -z "$stdout" ]]; then
    _sc_advise "[stamp] not stamping coverage: the hook payload carries no stdout for '$cov_cmd', so its total cannot be read"
    exit 0
fi
last=$(printf '%s\n' "$stdout" | sed -e 's/[[:space:]]*$//' | grep -v '^$' | tail -n 1)
total="${last%\%}"
total="${total%"${total##*[![:space:]]}"}"
total="${total#"${total%%[![:space:]]*}"}"
case "$total" in
    ''|*[!0-9.]*|.*|*.|*.*.*)
        _sc_advise "[stamp] not stamping coverage: the last stdout line of '$cov_cmd' is not a single percentage (got: $(printf '%s' "$last" | cut -c1-80)). The contract is one total such as 73.4 or 73.4% on the last line (docs/config-spec.md, gate.coverage.command)"
        exit 0 ;;
esac

floor="$_sc_floor"
[ "$_sc_floor_state" = "invalid" ] && floor=null

ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
mkdir -p "$main_root/.claude/.pr-checks"
cmd_json=$(printf '%s' "$cov_cmd" | sed 's/\\/\\\\/g; s/"/\\"/g')
marker="$main_root/.claude/.pr-checks/HEAD-coverage.json"
printf '{"sha":"%s","total":%s,"floor":%s,"command":"%s","timestamp":"%s"}\n' \
    "$sha" "$total" "$floor" "$cmd_json" "$ts" > "$marker"
sha_marker="$main_root/.claude/.pr-checks/sha-${sha}-coverage.json"
cp "$marker" "$sha_marker" 2>/dev/null || true
find "$main_root/.claude/.pr-checks" -name 'sha-*-coverage.json' -mtime +14 -exec rm -f {} \; 2>/dev/null || true
printf '[stamp] coverage %s%% (floor %s) for %s -> %s\n' "$total" "$floor" "$sha" "$sha_marker" >&2   # stderr-ok: success receipt, nothing for the agent to do

branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD")
if [[ -n "$branch" && "$branch" != "HEAD" ]]; then
    protected_raw=$(devloop_config guards.protectedBranches '["main"]')
    if ! printf '%s' "$protected_raw" | grep -qF "\"$branch\""; then
        branch_slug=$(devloop_branch_slug "$branch")
        branch_json=$(printf '%s' "$branch" | sed 's/\\/\\\\/g; s/"/\\"/g')   # escape like cmd_json
        branch_marker="$main_root/.claude/.pr-checks/branch-${branch_slug}-coverage.json"
        printf '{"sha":"%s","total":%s,"floor":%s,"command":"%s","timestamp":"%s","branch":"%s"}\n' \
            "$sha" "$total" "$floor" "$cmd_json" "$ts" "$branch_json" > "$branch_marker"
        find "$main_root/.claude/.pr-checks" -name 'branch-*-coverage.json' -mtime +7 -exec rm -f {} \; 2>/dev/null || true
    fi
fi

# A total under the floor is told now, not first at `gh pr create`; a total that has climbed past
# the floor by more than gate.coverage.ratchetStep names the new floor (the ratchet, card scope:
# "a run above the floor prints the new floor"); a floor that is not a number is told as such.
if [ "$_sc_floor_state" = "invalid" ]; then
    _sc_advise "[coverage] gate.coverage.floor ('$_sc_floor') is not a number: the total $total% is stamped, but gh pr create is blocked until the floor is a number (or null for no coverage)"
elif awk -v t="$total" -v f="$floor" 'BEGIN { exit !(t + 0 < f + 0) }'; then
    _sc_advise "[coverage] $total% is below gate.coverage.floor ($floor): gh pr create will be blocked for $sha until coverage reaches the floor"
else
    _sc_ratchet=$(devloop_config gate.coverage.ratchet true)
    _sc_step=$(devloop_config gate.coverage.ratchetStep 1)
    case "$_sc_step" in ''|*[!0-9.]*|.*|*.|*.*.*) _sc_step=1 ;; esac
    if [ "$_sc_ratchet" != "false" ] \
        && awk -v t="$total" -v f="$floor" -v s="$_sc_step" 'BEGIN { exit !((t + 0) - (f + 0) > s + 0) }'; then
        _sc_advise "[coverage] ratchet: $total% is more than gate.coverage.ratchetStep ($_sc_step) above gate.coverage.floor ($floor) -- raise gate.coverage.floor to $total in .claude/maxine-agents.json (devloop-doctor nags until it is recorded; gate.coverage.ratchet false turns this off)"
    fi
fi

lt_helper="$_sc_dir/../scripts/loop-telemetry.sh"
if [[ -f "$lt_helper" ]]; then
    # shellcheck source=/dev/null
    . "$lt_helper" 2>/dev/null || true
    if [ "$_sc_floor_state" != "invalid" ] && command -v emit_coverage >/dev/null 2>&1; then
        emit_coverage "$total" "$floor" "$sha" "$cov_cmd" 2>/dev/null || true
    fi
fi

exit 0
