#!/bin/bash
# Stop hook. On-switch: devloop_enabled. Kept to the two structurally portable halves plus generic probes.
# Safety half (always runs, every Stop, regardless of pull mode): reports uncommitted work in the main
# checkout and any held kanban claims (claim-card.sh list; this session's claims in full, every other
# holder folded to one line each by lib/claims-summary.sh). Visibility only, never a hard requirement.
# Generic probes: each entry in probes.stillActionable (default []; empty just reports less, never fails)
# is run as a shell command; any non-empty stdout line is collected as an advisory line.
# Continuation-nudge half, gated on pull mode: see the block after `set` below.
# While the installed plugin is below the repo's minPluginVersion, the state report repeats the
# update-and-reload line on every Stop (reported, not a blocking signal; the PR create/merge guards are
# where it blocks).
set -uo pipefail

# Continuation-nudge half, pull-mode gated (off by default). Precedence: .claude/.pull-mode (gitignored
# per-machine state file, first line) -> pullMode.default config (default "off") -> "off".
#   - off: safety-half state is still reported (stderr), but the hook NEVER blocks Stop or nudges.
#   - on: if there is uncommitted work OR any probe produced an advisory line, BLOCK the stop (exit 2) with
#     a continuation nudge; otherwise exit 0. A clean tree with no stalled lane is honoured at the
#     concurrency cap (backpressure + probes.apiThrottleCap live spawns) or on a declared live wait in
#     pullMode.waitSentinel; see the stop-reason block below.
# Worktree branches holding commits that are not on the remote are listed on every Stop ("unpushed:
# <branch> +N"). In pull-mode=on they count like uncommitted work: the stop is refused (same
# pullMode.maxRefusalsPerTurn cap, never an idle re-stop) until `branch-push.sh final --worktrees`
# published them or the owner lists them in branchPush.localOnly. Pull-mode off: the lines only.
# Held claims are visibility only: uncommitted work and probe output are the two signals that can force a
# continuation in pull-mode=on.

_csa_dir=$(cd "$(dirname "$0")" && pwd)
# printed recovery commands name this absolute root: ${CLAUDE_PLUGIN_ROOT} is unset in the Bash tool that runs them
_csa_root=$(cd "$_csa_dir/.." && pwd)
# shellcheck source=/dev/null
. "$_csa_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_csa_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_csa_dir/../lib/pull-mode.sh"
# shellcheck source=/dev/null
[ -f "$_csa_dir/../lib/num-knob.sh" ] && . "$_csa_dir/../lib/num-knob.sh"
# shellcheck source=/dev/null
. "$_csa_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_csa_dir/../lib/claims-summary.sh"
# shellcheck source=/dev/null
. "$_csa_dir/../lib/plugin-version.sh"   # the repo minimum is repeated while unmet

devloop_enabled || exit 0
devloop_heartbeat "check-still-actionable.sh"

# Capture the hook payload on stdin. transcript_path (below) feeds the
# api-backpressure probe; older revisions drained + discarded it.
_csa_payload=$(cat 2>/dev/null || true)

repo_root=$(_devloop_repo_root) || exit 0
[ -n "$repo_root" ] || exit 0
cd "$repo_root" 2>/dev/null || exit 0

# --- safety half: uncommitted work -----------------------------------------
# Excludes the plugin-hook heartbeat file itself (lib/heartbeat.sh's
# own write target): this hook's devloop_heartbeat call
# above just wrote/touched it, and disposable liveness telemetry must never
# read back as "actionable uncommitted work" to lose -- even on a consumer
# repo that hasn't (yet) added a .claude/.*.jsonl gitignore line (this repo
# itself has one; a bare fixture/fresh adopter may not). Every exemption is a whole,
# non-rename porcelain entry (`^.. <path>$`), so a renamed-into or nested path is still work.
# The untracked files hooks/untracked-baseline.sh listed at session start are not this
# session's work; without a readable list, every entry counts.
_csa_base=$(_devloop_getpath "$_csa_payload" session_id 2>/dev/null || true)
case "$_csa_base" in ''|*[!A-Za-z0-9_-]*) _csa_base="" ;; *) _csa_g=$(git rev-parse --git-common-dir 2>/dev/null) && [ -n "$_csa_g" ] && _csa_base="$_csa_g/maxine-agents/untracked-baseline/$_csa_base" || _csa_base="" ;; esac
uncommitted=$(if [ -s "$_csa_base" ] && [ ! -L "$_csa_base" ] && [ -r "$_csa_base" ]; then
        git status --porcelain -uall 2>/dev/null | _CSA_BASE="$_csa_base" LC_ALL=C awk '
            BEGIN { f = ENVIRON["_CSA_BASE"]; while ((getline l < f) > 0) seen[l] } !($0 in seen)' # hashed: grep -f is quadratic on macOS
    else git status --porcelain 2>/dev/null; fi | grep -v -e '^.. \.claude/\.plugin-hook-heartbeat\.jsonl$' -e '^.. \.claude/\.stop-refusals\.log$' -e '^.. \.claude/\.idle-nudge\.log$' -e '^.. \.claude/\.idle-nudge\.[A-Za-z0-9]\{6\}\.log$' || true)
has_uncommitted=0
[ -n "$uncommitted" ] && has_uncommitted=1

# --- safety half: held claims ----------------------------------------------
claim_script="$_csa_dir/../scripts/claim-card.sh"
held_claims=""
_csa_claims_note=""
if [ -x "$claim_script" ] || [ -f "$claim_script" ]; then
    # Bounded at 15s, with no stdin, so a stalled origin must not hold the Stop. Set for this one call:
    # git's terminal prompt off, the credential manager non-interactive, ssh in batch mode with no
    # askpass. An operator's own GIT_ASKPASS or core.askPass program still runs, inside the 15s. An
    # operator's GIT_SSH_COMMAND, GIT_SSH or core.sshCommand is left alone; otherwise ssh runs with
    # BatchMode=yes (a key unlocked only through askpass reads as "not checked"), as the merge guard's
    # boxed git calls do. The failed-list note below covers the git backend: with CLAIM_GH_REPO a
    # failed gh api read still lists nothing and exits 0, so it reads "no held claims"; only a stall
    # is reported there. The subshell keeps the exports local.
    . "$_csa_dir/../lib/bounded.sh"
    _csa_crc=0
    held_claims=$(
        export GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never SSH_ASKPASS_REQUIRE=never
        if [ -z "${GIT_SSH_COMMAND:-}" ] && [ -z "${GIT_SSH:-}" ] && [ -z "$(git config --get core.sshCommand 2>/dev/null)" ]; then
            export GIT_SSH_COMMAND="ssh -o BatchMode=yes"
        fi
        devloop_bounded 15 bash "$claim_script" list </dev/null 2>/dev/null
    ) || _csa_crc=$?
    if [ "$_csa_crc" -ne 0 ]; then
        held_claims=""
        if [ "$_csa_crc" -eq 124 ]; then
            _csa_claims_note="held claims: not checked (the list did not finish in 15s)"
        elif [ -n "${CLAIM_GH_REPO:-}" ] || git remote get-url origin >/dev/null 2>&1; then
            _csa_claims_note="held claims: not checked (the list failed, exit $_csa_crc)"
        fi # no origin and no API repo: the list has nothing to read, which is not a failure
    fi
fi
has_claims=0
if [ -n "$held_claims" ] && ! printf '%s' "$held_claims" | grep -qiE '^(no |none)'; then
    has_claims=1
    # This session's claims in full; each other live holder and the
    # other expired claims folded to one line each (lib/claims-summary.sh).
    # Display only -- nothing is released here; the expired line names the
    # reap command and reaping stays an explicit act.
    held_claims=$(devloop_claims_summarize "$held_claims" \
        "\"$_csa_root/scripts/claim-card.sh\" reap" 2>/dev/null || printf '%s' "$held_claims")
fi

# --- generic advisory probes ------------------------------------------------
probes_raw=$(devloop_config probes.stillActionable '[]')
advisory_lines=""
if [ -n "$probes_raw" ]; then
    probe_cmds=$(printf '%s' "$probes_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    while IFS= read -r pcmd; do
        [ -z "$pcmd" ] && continue
        pout=$(eval "$pcmd" 2>/dev/null || true)
        [ -n "$pout" ] && advisory_lines="$advisory_lines
$pout"
    done <<EOF
$probe_cmds
EOF
fi

# --- built-in api-backpressure probe ---------------------------------------
# A transcript-scanning advisory: it needs the Stop payload's transcript_path,
# which the generic config-probe mechanism above can't supply (probe commands
# are eval'd without it). Exposed to any transcript-aware config probe too via
# MAXINE_AGENTS_TRANSCRIPT. Config-gated (probes.apiThrottle, default true);
# threshold/window are env-overridable on the probe itself. Fail-silent and
# always exit 0, so it can never break the Stop hook.
_csa_transcript=$(_devloop_getpath "$_csa_payload" transcript_path 2>/dev/null || true)
export MAXINE_AGENTS_TRANSCRIPT="$_csa_transcript"
if [ -n "$_csa_transcript" ] && [ "$(devloop_config probes.apiThrottle 'true')" != "false" ]; then
    # Count only events fresher than probes.apiThrottleMinutes.
    _csa_at_min=$(devloop_config probes.apiThrottleMinutes 15)
    _csa_at=$("$_csa_dir/../scripts/check-api-throttle.sh" --transcript "$_csa_transcript" --minutes "$_csa_at_min" 2>/dev/null || true)
    if [ -n "$_csa_at" ]; then
        advisory_lines="$advisory_lines
$_csa_at"
    fi
fi

# --- built-in swarm-liveness probe (AI-team S3, R-LIVENESS) ----------------
_csa_lane_stalled=0
# A fixed script, deliberately NOT an eval'd probes.* entry (no new eval
# surface). When the lane journal holds active lanes, report the count --
# and, when any have gone quiet past swarm.stallSoftMinutes, say so LOUDLY:
# an orchestrator must never idle while lanes are stalled ("patiently
# waited for days" is the failure mode this line exists to end).
# Fail-silent, never breaks the Stop hook.
if [ -x "$_csa_dir/../scripts/swarm-lane.sh" ]; then
    _csa_active=$("$_csa_dir/../scripts/swarm-lane.sh" active 2>/dev/null | grep -c . || true)
    case "$_csa_active" in ''|*[!0-9]*) _csa_active=0 ;; esac
    if [ "$_csa_active" -gt 0 ]; then
        _csa_soft=$(devloop_config swarm.stallSoftMinutes "15")
        if command -v devloop_num_knob >/dev/null 2>&1; then
            _csa_soft=$(devloop_num_knob "$_csa_soft" 15 1440) # same cap as every reader
        else
            # a missing lib falls back to a plain digit check: a valid value survives, never silence
            case "$_csa_soft" in ''|*[!0-9]*) _csa_soft=15 ;; esac
        fi
        _csa_stalled=$("$_csa_dir/../scripts/swarm-lane.sh" stalled --minutes "$_csa_soft" 2>/dev/null | grep -c . || true)
        case "$_csa_stalled" in ''|*[!0-9]*) _csa_stalled=0 ;; esac
        if [ "$_csa_stalled" -gt 0 ]; then
            _csa_lane_stalled=1
            advisory_lines="$advisory_lines
swarm: ${_csa_active} lane(s) active, ${_csa_stalled} quiet past ${_csa_soft}m -- run agent-liveness.sh scan and act (nudge / stand down / recover); never idle on stalled lanes"
        fi
    fi
fi

# --- built-in spawn-watchdog probe ------------------------------------------
# A fixed script, never a config-supplied command (no eval). An orchestrator
# that ends its turn while a background subagent is live and unwatched is never
# woken if that subagent stalls: `agent-watchdog.sh unwatched` lists live spawns
# with no armed watchdog or an un-acked verdict. swarm.watchdogEnforce:
#   block (default; any other value) -- exit 2 with pull mode on OR off
#   advise -- the lines join the advisory lines (pull-mode behaviour unchanged)
#   off    -- skipped
# A missing or failing script is silent and never blocks.
_csa_wd_mode=$(devloop_config swarm.watchdogEnforce "block" 2>/dev/null || true)
case "$_csa_wd_mode" in advise|off) ;; *) _csa_wd_mode=block ;; esac
# Session scope (R8): the ledger is shared by every session in the checkout, so
# the Stop payload's session_id narrows the probe to this session's spawns (and
# to session-less records). Absent or unsafe characters: unscoped.
_csa_wd_lines=""
_csa_sess=$(_devloop_getpath "$_csa_payload" session_id 2>/dev/null || true)
case "$_csa_sess" in *[!A-Za-z0-9._-]*) _csa_sess="" ;; esac
if [ "$_csa_wd_mode" != "off" ] && [ -x "$_csa_dir/../scripts/agent-watchdog.sh" ]; then
    if [ -n "$_csa_sess" ]; then
        _csa_wd_lines=$("$_csa_dir/../scripts/agent-watchdog.sh" unwatched --session "$_csa_sess" 2>/dev/null || true)
    else
        _csa_wd_lines=$("$_csa_dir/../scripts/agent-watchdog.sh" unwatched 2>/dev/null || true)
    fi
    if [ -n "$_csa_wd_lines" ] && [ "$_csa_wd_mode" = "advise" ]; then
        advisory_lines="$advisory_lines
$_csa_wd_lines"
        _csa_wd_lines=""
    fi
fi

# --- built-in branch-push probe -----------------------------------------------
# `branch-push.sh check` is silent unless a feature branch has sat unpushed past
# twice branchPush.intervalSeconds; its lines are relayed in the state report
# only. They are deliberately NOT added to advisory_lines: this probe can never
# change the verdict (pull-mode blocking keys off advisory_lines). Fixed script,
# no eval; a missing or failing script is silent.
_csa_bp_lines=""
if [ -x "$_csa_dir/../scripts/branch-push.sh" ]; then
    # restart a loop that died (silent; a fixed script; no effect on the verdict)
    "$_csa_dir/../scripts/branch-push.sh" ensure >/dev/null 2>&1 </dev/null || true
    _csa_bp_lines=$("$_csa_dir/../scripts/branch-push.sh" check 2>/dev/null </dev/null || true)
fi

# --- built-in unpushed-branches probe -----------------------------------------------
# `branch-push.sh unpushed` (no network) lists every worktree branch holding commits that
# no remote-tracking ref has, as `unpushed: <branch> +<n>`, and the branches the owner keeps
# local (branchPush.localOnly) as `local-only: <branch> +<n>`. Pull-mode OFF: both lists are
# only reported (the verdict is unchanged). Pull-mode ON: an `unpushed:` line counts like
# uncommitted work -- the stop is refused (bounded by pullMode.maxRefusalsPerTurn, never an
# idle re-stop, never honoured as a wait) until `branch-push.sh final --worktrees` pushed
# them, or the owner lists them in branchPush.localOnly. Fixed script, no eval; a missing or
# failing script is silent. It is silent until the clone has a baseline, so work that
# predates the timer is never blamed on the session.
_csa_unpushed_lines=""
_csa_localonly_lines=""
_csa_remotedel_lines="" # remote branch deleted before the tip reached the default branch: reported, never blocks
has_unpushed=0
if [ -x "$_csa_dir/../scripts/branch-push.sh" ]; then
    _csa_up_raw=$("$_csa_dir/../scripts/branch-push.sh" unpushed 2>/dev/null </dev/null || true)
    _csa_unpushed_lines=$(printf '%s\n' "$_csa_up_raw" | grep '^unpushed: ' || true)
    _csa_localonly_lines=$(printf '%s\n' "$_csa_up_raw" | grep '^local-only: ' || true)
    _csa_remotedel_lines=$(printf '%s\n' "$_csa_up_raw" | grep '^remote-deleted: ' || true)
    [ -n "$_csa_unpushed_lines" ] && has_unpushed=1
fi

has_advisory=0
[ -n "$advisory_lines" ] && has_advisory=1

# --- the installed plugin below the repo's minPluginVersion (reported, not blocking) ------------
_csa_min_lines=$(devloop_repo_min_unmet 2>/dev/null) || _csa_min_lines=""

# --- pull-mode precedence: state file -> pullMode.default -> off ----------
# Resolved via lib/pull-mode.sh -- shared with scripts/pull-mode.sh
# (the /maxine-agents:pull on / off / status write side) so the two can
# never drift apart. See that file for the exact precedence contract.
_csa_pm=$(devloop_pull_mode_effective "$repo_root")
pull_mode="${_csa_pm%% *}"

report_state() {
    {
        echo "[check-still-actionable] state (pull-mode=$pull_mode):"
        if [ "$has_uncommitted" -eq 1 ]; then
            echo "  - uncommitted work in $repo_root:"
            printf '%s\n' "$uncommitted" | sed 's/^/      /'
        else
            echo "  - working tree clean"
        fi
        if [ "$has_claims" -eq 1 ]; then
            echo "  - held claim(s):"
            printf '%s\n' "$held_claims" | sed 's/^/      /'
        elif [ -n "$_csa_claims_note" ]; then
            echo "  - $_csa_claims_note"
        else
            echo "  - no held claims"
        fi
        if [ "$has_advisory" -eq 1 ]; then
            echo "  - advisory probe(s):"
            printf '%s\n' "$advisory_lines" | sed '/^$/d; s/^/      /'
        fi
        if [ -n "$_csa_unpushed_lines" ]; then
            echo "  - branches with commits that are not on the remote (publish: branch-push.sh final --worktrees):"
            printf '%s\n' "$_csa_unpushed_lines" | sed '/^$/d; s/^/      /'
        fi
        if [ -n "$_csa_localonly_lines" ]; then
            echo "  - kept local by branchPush.localOnly (not pushed, not blocking):"
            printf '%s\n' "$_csa_localonly_lines" | sed '/^$/d; s/^/      /'
        fi
        if [ -n "$_csa_remotedel_lines" ]; then
            echo "  - remote branch deleted before its commits reached the default branch (not pushed back, not blocking; they may exist only locally):"
            printf '%s\n' "$_csa_remotedel_lines" | sed '/^$/d; s/^/      /'
        fi
        if [ -n "$_csa_bp_lines" ]; then
            echo "  - unpushed feature branches (advisory only):"
            printf '%s\n' "$_csa_bp_lines" | sed '/^$/d; s/^/      /'
        fi
        if [ -n "$_csa_min_lines" ]; then
            echo "  - plugin below this repo's minimum (update before pulling; PR create/merge are blocked until then):"
            printf '%s\n' "$_csa_min_lines" | sed '/^$/d; s/^/      /'
        fi
    } >&2
}

# --- the owner rejected a tool call or interrupted ----------------------------
# Runs before the unwatched-spawn refusal (stops are honoured there too), only when pull mode
# is on or that refusal would fire.
# Honoured until the owner's next message; only top-level fields of parsed main-thread rows count.
# Fields (887 transcripts): toolDenialKind "user-rejected" + toolUseResult (5 rows, all subagent; main
# thread per client code); interruptedMessageId (2). Owner: origin.kind human (105 + 24 attachments), or
# an origin-less string row (a slash command, 26). UNSUPPORTED: an interrupt with no message id, a rejection
# with a typed reason. No jq, a bad row, or no owner message in the last 16 MB: no owner stop is detected.
_csa_owner_stop() {
    [ -f "$_csa_transcript" ] && [ -r "$_csa_transcript" ] || return 1
    local cut=""
    [ "$(wc -c < "$_csa_transcript")" -le 16777216 ] || cut=1d # the first row of the tail is cut
# devloop-jq-fastpath: BEGIN -- accelerator-tier: transcript JSONL, not config; without jq, as before
    command -v jq >/dev/null 2>&1 || return 1
    tail -c 16777216 "$_csa_transcript" | LC_ALL=C sed "$cut" | jq -nRe '
        reduce (inputs | fromjson) as $r (null; . as $was | $r |
            if .isSidechain == true then $was
            elif .type == "user" and ((.interruptedMessageId | type) == "string"
                or (.toolDenialKind == "user-rejected" and .toolUseResult == "User rejected tool use"))
            then (if $was then "stop" else null end)
            elif (.type == "user" and (.origin.kind == "human" or (.origin == null and .isMeta != true
                    and .isCompactSummary != true and (.message.content | type) == "string")))
                or (.type == "attachment" and .attachment.origin.kind == "human")
            then "owner" else $was end) | . == "stop"' >/dev/null 2>&1
# devloop-jq-fastpath: END
}
if { [ "$pull_mode" = "on" ] || [ -n "$_csa_wd_lines" ]; } && _csa_owner_stop; then
    report_state
    echo "[check-still-actionable] stop honoured: the owner rejected a tool call or interrupted; wait for the owner's next message" >&2
    exit 0
fi

# An unwatched live spawn blocks regardless of pull mode.
if [ -n "$_csa_wd_lines" ]; then
    report_state
    {
        echo "[check-still-actionable] a background subagent is live and nobody is watching it."
        echo "Ending the turn now means a stalled implementer is never noticed. Fix each spawn:"
        while IFS= read -r _csa_l; do
            [ -n "$_csa_l" ] || continue
            _csa_id="${_csa_l%% *}"
            case "$_csa_l" in
                *' no-watchdog '*)
                    echo "  - $_csa_id: no-watchdog -- arm the watchdog as a BACKGROUND command (its exit re-invokes this session):"
                    echo "      \"$_csa_root/scripts/agent-watchdog.sh\" watch${_csa_sess:+ --session $_csa_sess}"
                    ;;
                *' pending-verdict='*)
                    _csa_v="${_csa_l#* pending-verdict=}"; _csa_v="${_csa_v%% *}"
                    case "$_csa_v" in
                        never-started|quiet) _csa_do="nudge it once (SendMessage, identity check first), then ack nudged" ;;
                        stalled) _csa_do="respawn from the WIP branch, then ack took-over" ;;
                        worktree-gone) _csa_do="review its branch, then ack took-over" ;;
                        *) _csa_do="decide, then ack (nudged|took-over|abandoned)" ;;
                    esac
                    echo "  - $_csa_id: pending-verdict=$_csa_v -- $_csa_do:"
                    echo "      \"$_csa_root/scripts/agent-watchdog.sh\" ack $_csa_id <nudged|took-over|abandoned>"
                    ;;
                *) echo "  - $_csa_l" ;;
            esac
        done <<EOF
$_csa_wd_lines
EOF
        echo "(swarm.watchdogEnforce=advise or off relaxes this.)"
    } >&2
    exit 2
fi

if [ "$pull_mode" != "on" ]; then
    report_state
    exit 0
fi

# --- a stop the session has a reason to take --------------------------------
# Pull-mode refuses a stop while any advisory line fires, and the api-backpressure
# advisory is itself an advisory line: "back off" would force "pull another card".
# Two cases honour the stop (exit 0, with a line saying
# why), and only with a clean tree and no stalled swarm lane:
#  (A) at the cap: the backpressure advisory fired AND this session has at least
#      probes.apiThrottleCap (default 2) live ledger spawns whose worktree, when
#      recorded, still exists. Other advisories (a ready-card probe) do not
#      defeat it: at the cap the session cannot start another card anyway.
#  (B) a declared wait: the consumer's sentinel (pullMode.waitSentinel, default
#      .claude/.iteration-blocked; the grammar of a wait-note script) holds
#      a future `deadline:<ISO8601Z>` and one or more `waiting-on:` targets, and
#      EVERY target is live: pid:<n> (kill -0 succeeds and ps does not report a
#      zombie; a pid this user cannot signal reads as dead), agent-wt:<id> (the
#      worktree .claude/worktrees/agent-<id> exists, or a running ledger record
#      for <id> whose worktree exists), agent:<id> (a running ledger record).
#      Any other target (owner, an unknown kind, a malformed id) cannot be
#      verified here, so the wait is not honoured and the stop is refused as
#      before. The sentinel is only read: this hook never edits or removes it.
# Disposition of every error path: a missing, unreadable, linked or non-regular
# sentinel, a missing or unparseable or past deadline, no target, a failing
# ledger listing, a non-numeric cap -> not honoured (the stop is refused). Never a
# reason to block a stop: both cases only turn a refusal into an allow.
_csa_live_spawns() { # prints this session's live ledger spawns, one id per line
    [ -x "$_csa_dir/../scripts/agent-watchdog.sh" ] || return 0
    local recs line id sess wt
    recs=$("$_csa_dir/../scripts/agent-watchdog.sh" list --live 2>/dev/null) || return 0
    while IFS= read -r line; do
        case "$line" in *'"agent":"'*) ;; *) continue ;; esac
        id="${line#*\"agent\":\"}"; id="${id%%\"*}"
        sess=""; case "$line" in *'"session":"'*) sess="${line#*\"session\":\"}"; sess="${sess%%\"*}" ;; esac
        if [ -n "$_csa_sess" ] && [ -n "$sess" ] && [ "$sess" != "$_csa_sess" ]; then continue; fi
        case "$line" in
            *'"worktree":"'*) wt="${line#*\"worktree\":\"}"; wt="${wt%%\"*}"; [ -d "$wt" ] || continue ;;
            # No session to scope by: a record with no worktree may be another
            # session's stale entry, so it does not count toward a relaxation.
            *) [ -n "$_csa_sess" ] || continue ;;
        esac
        printf '%s\n' "$id"
    done <<EOF
$recs
EOF
}
_csa_epoch() { # ISO8601 UTC Z -> epoch seconds (BSD or GNU date), empty on failure
    date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null || true
}
_csa_wait_reason="" # set by _csa_declared_wait when it returns 0
_csa_declared_wait() { # 0 when the sentinel holds a live, unexpired wait
    local rel f line dl dl_epoch now targets t kind val live_ids st
    rel=$(devloop_config pullMode.waitSentinel ".claude/.iteration-blocked" 2>/dev/null || true)
    case "$rel" in ''|/*|..|../*|*/../*|*/..) return 1 ;; esac
    f="$repo_root/$rel"
    [ -f "$f" ] && [ ! -L "$f" ] && [ -r "$f" ] || return 1
    dl=""; targets=""
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            deadline:*) dl="${line#deadline:}"; dl="${dl# }" ;;
            waiting-on:*) t="${line#waiting-on:}"; t="${t# }"; targets="$targets $t" ;;
        esac
    done < "$f"
    [ -n "$dl" ] && [ -n "$targets" ] || return 1
    dl_epoch=$(_csa_epoch "$dl"); now=$(date -u +%s 2>/dev/null || true)
    case "$dl_epoch" in ''|*[!0-9]*) return 1 ;; esac
    case "$now" in ''|*[!0-9]*) return 1 ;; esac
    [ "$dl_epoch" -gt "$now" ] || return 1
    live_ids=$(_csa_live_spawns)
    for t in $targets; do
        kind="${t%%:*}"; val="${t#*:}"
        [ "$kind" != "$t" ] && [ -n "$val" ] || return 1
        case "$kind" in
            pid)
                case "$val" in *[!0-9]*) return 1 ;; esac
                [ "$val" -gt 1 ] 2>/dev/null || return 1
                kill -0 "$val" 2>/dev/null || return 1
                st=$(ps -o stat= -p "$val" 2>/dev/null || true)
                case "$st" in ''|Z*|*' Z'*) return 1 ;; esac ;;
            agent-wt|agent)
                case "$val" in *[!A-Za-z0-9_-]*) return 1 ;; esac
                if [ "$kind" = "agent-wt" ] && [ -d "$repo_root/.claude/worktrees/agent-$val" ]; then
                    :
                else
                    printf '%s\n' "$live_ids" | grep -qxF "$val" || return 1
                fi ;;
            *) return 1 ;;
        esac
    done
    _csa_wait_reason="a declared wait in $rel:${targets} live until $dl"
    return 0
}

_csa_at_cap=0
_csa_live_n=0
if [ -n "${_csa_at:-}" ]; then
    _csa_cap=$(devloop_config probes.apiThrottleCap 2 2>/dev/null || true)
    case "$_csa_cap" in ''|*[!0-9]*) _csa_cap=2 ;; esac
    [ "$_csa_cap" -ge 1 ] || _csa_cap=1
    _csa_live_n=$(_csa_live_spawns | grep -c . || true)
    case "$_csa_live_n" in ''|*[!0-9]*) _csa_live_n=0 ;; esac
    [ "$_csa_live_n" -ge "$_csa_cap" ] && _csa_at_cap=1
fi

if [ "$has_uncommitted" -eq 0 ] && [ "$_csa_lane_stalled" -eq 0 ] && [ "$has_unpushed" -eq 0 ]; then
    _csa_honour=""
    if [ "$_csa_at_cap" -eq 1 ]; then
        _csa_honour="at the concurrency cap: $_csa_live_n live spawn(s) of this session >= probes.apiThrottleCap=$_csa_cap while the api backpressure advisory fires; do not start another card"
    elif [ "$has_advisory" -eq 1 ] && _csa_declared_wait; then
        _csa_honour="$_csa_wait_reason"
    fi
    if [ -n "$_csa_honour" ]; then
        report_state
        echo "[check-still-actionable] pull-mode is ON; stop honoured: $_csa_honour" >&2
        exit 0
    fi
fi

# --- bound the refusals of one turn -----------------------------------------
# Pull-mode refuses a stop while work is ready. Unbounded, that traps a model
# that has nothing to do (dozens of refusals, each reprinting the nudge) or one
# that makes a single tool call per round (refused forever). Two rules, only on
# the paths that would REFUSE (uncommitted work or an advisory line), and only
# ever turning a refusal into an allow:
#  IDLE re-stop: the payload's stop_hook_active is true (this stop follows a
#    Stop-hook refusal in the same turn) AND the transcript shows no tool_use
#    after the last refusal feedback record -> one short line, stop allowed.
#    Background agents and a declared wait are how an idle session is
#    woken. stop_hook_active=true alone never lets a stop through: a productive
#    re-stop (a tool call since the refusal) is refused. Uncommitted
#    work is never an idle re-stop.
#  CAP: pullMode.maxRefusalsPerTurn (default 30; 0 disables) refusals in one
#    turn -> that stop is allowed, with a line saying so. Refusals are counted
#    in .claude/.stop-refusals.log ("<session> <n>", one line, per machine,
#    gitignored like the other state files); a stop whose stop_hook_active is
#    not true begins a new turn and restarts the count. An allowed stop
#    zeroes it.
# The refusal feedback record is found by the first line the refusal prints
# (_csa_refusal_tag), whole-file and fixed-string; a "stop honoured" line that
# shares the prefix is not a refusal. A missing, unreadable or marker-less
# transcript is "not idle" (today's behaviour). All fail-silent.
_csa_refusal_tag='[check-still-actionable] pull-mode is ON'
_csa_refusal_log="$repo_root/.claude/.stop-refusals.log"
_csa_hook_active=$(_devloop_getpath "$_csa_payload" stop_hook_active 2>/dev/null || true)
_csa_max=$(devloop_config pullMode.maxRefusalsPerTurn 30 2>/dev/null || true)
case "$_csa_max" in ''|*[!0-9]*) _csa_max=30 ;; esac
_csa_nref=0
if [ "$_csa_hook_active" = "true" ] && [ -f "$_csa_refusal_log" ] && [ ! -L "$_csa_refusal_log" ]; then
    _csa_ref_line=$(head -n 1 "$_csa_refusal_log" 2>/dev/null || true)
    if [ "${_csa_ref_line%% *}" = "${_csa_sess:--}" ]; then
        _csa_nref="${_csa_ref_line#* }"
        case "$_csa_nref" in ''|*[!0-9]*) _csa_nref=0 ;; esac
    fi
fi
_csa_refusals_write() { # <n> -- best effort; never fails the hook
    [ -d "$repo_root/.claude" ] || return 0
    printf '%s %s\n' "${_csa_sess:--}" "$1" > "$_csa_refusal_log" 2>/dev/null || true
}
_csa_refusal_cap_hit() { # 0 when this turn has used up its refusals
    [ "$_csa_max" -ge 1 ] && [ "$_csa_nref" -ge "$_csa_max" ]
}
_csa_idle_restop() { # 0 when this stop is an idle re-stop (see above)
    local last
    [ "$has_uncommitted" -eq 0 ] || return 1
    [ "$has_unpushed" -eq 0 ] || return 1 # unpushed work is never an idle re-stop
    [ "$_csa_hook_active" = "true" ] || return 1
    [ -n "$_csa_transcript" ] && [ -f "$_csa_transcript" ] && [ -r "$_csa_transcript" ] || return 1
    last=$(grep -nF -- "$_csa_refusal_tag" "$_csa_transcript" 2>/dev/null | grep -vF 'stop honoured' | tail -n 1 | cut -d: -f1)
    case "$last" in ''|*[!0-9]*) return 1 ;; esac
    awk -v s="$last" 'NR > s && /"type" *: *"tool_use"/ { f = 1; exit } END { exit f ? 1 : 0 }' "$_csa_transcript" 2>/dev/null
}
if [ "$has_uncommitted" -eq 1 ] || [ "$has_advisory" -eq 1 ] || [ "$has_unpushed" -eq 1 ]; then
    if _csa_refusal_cap_hit; then
        _csa_refusals_write 0
        echo "[check-still-actionable] stop allowed: pullMode.maxRefusalsPerTurn=$_csa_max reached ($_csa_nref refusals this turn); work may still be ready" >&2
        exit 0
    fi
    if _csa_idle_restop; then
        _csa_refusals_write 0
        echo "[check-still-actionable] stop allowed: idle re-stop (no tool call since the last refusal); background agents or a declared wait wake the session" >&2
        exit 0
    fi
    _csa_refusals_write $((_csa_nref + 1))
fi

# pull-mode=on: block the stop when there's something actionable.
if { [ "$has_uncommitted" -eq 1 ] || [ "$has_unpushed" -eq 1 ]; } && [ "$_csa_at_cap" -eq 1 ]; then
    report_state
    {
        echo "[check-still-actionable] pull-mode is ON, at the concurrency cap ($_csa_live_n live spawn(s) >= probes.apiThrottleCap=$_csa_cap) with uncommitted or unpushed work."
        echo "Do NOT start another card: commit the uncommitted work above (a WIP commit is fine) and publish the branches listed (branch-push.sh final --worktrees), then stop."
    } >&2
    exit 2
fi
if [ "$has_uncommitted" -eq 1 ] || [ "$has_advisory" -eq 1 ]; then
    report_state
    {
        echo "[check-still-actionable] pull-mode is ON and there is still actionable work."
        echo "You are the orchestrator on the top tier — RANK and PULL, do NOT ask:"
        echo "  - Do NOT ask the user which card, do NOT present a ranking as a choice,"
        echo "    do NOT offer 'X or Y'. Prioritizing the next card is YOUR call."
        echo "  - Rank via 'claim-card.sh ready' (rarest-capability-first) and pull the top"
        echo "    card you can execute; priority: value-stream-friction debt (flaky tests /"
        echo "    gate friction / framework gaps / docs rot) -> close in-flight features to a"
        echo "    thin shippable slice -> new features. Skip a card you can't take"
        echo "    (gate:manual / a capability you lack / already-done) with a one-line note."
        echo "  - NOT valid blockers: 'we shipped a lot' / 'natural breakpoint' / 'needs a"
        echo "    fresh head' / 'which large card is highest-value' / unquantified 'context"
        echo "    bloat'. A SOFT judgment about a card — collision-risk / marginal-value /"
        echo "    complexity / 'needs design input' / 'heavy' — is NOT a blocker either: it's"
        echo "    a reason to SCOPE the card down and PULL it, not to stop. Stop ONLY for a"
        echo "    genuine one-way door, owner-only input (a real-VM repro / a credential /"
        echo "    their checkout), or a truly empty executable queue."
        echo "    Also stop before anything destructive."
        echo "    Full rule: the **Keep going** rule in this repo's CLAUDE.md; this list is its fallback."
        if [ "$has_unpushed" -eq 1 ]; then
            echo "  - Also publish the unpushed branches listed above before stopping:"
            echo "    \"$_csa_root/scripts/branch-push.sh\" final --worktrees"
        fi
    } >&2
    exit 2
fi
if [ "$has_unpushed" -eq 1 ]; then
    report_state
    {
        echo "[check-still-actionable] pull-mode is ON and branch(es) hold commits that are not on the remote (listed above)."
        echo "Work that exists only on this disk is lost with it. Publish it, then stop:"
        echo "  \"$_csa_root/scripts/branch-push.sh\" final --worktrees"
        echo "(plain push; never the default branch, never forced; the refusal line names each branch it cannot publish."
        echo " To keep a branch local on purpose, the owner lists it in branchPush.localOnly in .claude/maxine-agents.json.)"
    } >&2
    exit 2
fi

report_state
exit 0
