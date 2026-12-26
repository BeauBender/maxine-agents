#!/bin/bash
# Stop hook. On-switch: devloop_enabled. Kept to the two structurally portable halves plus generic probes.
# Safety half (always runs, every Stop, regardless of pull mode): uncommitted work in the main checkout and any held
# kanban claims (claim-card.sh list; this session's claims in full, every other holder folded to one line each by
# lib/claims-summary.sh), named when they change and at least once an hour, else one line. Visibility only.
# Generic probes: each entry in probes.stillActionable (default []; empty just reports less, never fails)
# is run as a shell command; any non-empty stdout line is collected as an advisory line.
# Continuation-nudge half, gated on pull mode: see the block after `set` below.
# While the installed plugin is below the repo's minPluginVersion, each full state report repeats the
# update-and-reload line (reported, not a blocking signal; the PR create/merge guards are where it blocks).
set -uo pipefail

# Continuation-nudge half, pull-mode gated (off by default). Precedence: .claude/.pull-mode (gitignored
# per-machine state file, first line) -> pullMode.default config (default "off") -> "off".
#   - off: safety-half state is still reported (stderr), but the hook NEVER blocks Stop or nudges.
#   - on: if there is uncommitted work OR any probe produced an advisory line OR a card in the run scope that
#     swarm-scheduler.sh next would spawn, BLOCK the stop (exit 2) with a continuation nudge; otherwise exit 0.
#     A clean tree with no stalled lane is honoured at the concurrency cap (backpressure + probes.apiThrottleCap
#     live spawns) or on a declared live wait in pullMode.waitSentinel; see the stop-reason block below.
#     A stop whose only reason is a ready card is refused the first time even with a live wait; the idle
#     re-stop after it is allowed, because the wait is a wake source.
# Worktree branches holding commits that are not on the remote are in the state report ("unpushed:
# <branch> +N"), so named like the rest of it. In pull-mode=on they count like uncommitted work: the stop is refused (same
# pullMode.maxRefusalsPerTurn cap, never an idle re-stop) until `branch-push.sh final --worktrees`
# published them or the owner lists them in branchPush.localOnly. Pull-mode off: the lines only.
# Held claims are visibility only: uncommitted work, unpushed branches, probe output and a ready card are the
# signals that can force a continuation in pull-mode=on.
# What a session has read is not printed again: a state it has seen is one line, the rule text comes once, and both
# come again after a compaction (report_state). That changes text only, never the verdict or a count.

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
. "$_csa_dir/../lib/plugin-version.sh"   # the repo minimum is repeated while unmet
# shellcheck source=/dev/null
. "$_csa_dir/../lib/owner-rows.sh"

devloop_enabled || exit 0
devloop_heartbeat "check-still-actionable.sh"

# Capture the hook payload on stdin. transcript_path (below) feeds the
# api-backpressure probe; older revisions drained + discarded it.
_csa_payload=$(cat 2>/dev/null || true)

repo_root=$(_devloop_repo_root) || exit 0
[ -n "$repo_root" ] || exit 0
cd "$repo_root" 2>/dev/null || exit 0

# This session's files in the git dir: the list of untracked files from its start, and the state of its last stop.
_csa_sess=$(_devloop_getpath "$_csa_payload" session_id 2>/dev/null || true)
_csa_g=$(git rev-parse --git-common-dir 2>/dev/null) || _csa_g=""
_csa_base=""; _csa_st=""
case "$_csa_sess" in
    ''|*[!A-Za-z0-9_-]*) ;;
    *)
        if [ -n "$_csa_g" ]; then
            _csa_base="$_csa_g/maxine-agents/untracked-baseline/$_csa_sess"
            _csa_st="$_csa_g/maxine-agents/stop-state/$_csa_sess"
        fi ;;
esac
# session-id.sh notes an old home folder on stderr when it is sourced: once per session is enough
[ -z "$_csa_st" ] || [ ! -f "$_csa_st" ] || export _MAXINE_AGENTS_OLD_HOME_NOTED=1
# shellcheck source=/dev/null
. "$_csa_dir/../lib/session-id.sh"
# shellcheck source=/dev/null
. "$_csa_dir/../lib/claims-summary.sh"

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
# The report's text (_csa_doc, _csa_adv_doc) is lines, each marked by its first character: _csa_a a heading, _csa_b a
# heading whose list holds ages, _csa_c the command that prints all of the list that follows, _csa_k a line that is only
# compared, never printed; any other line is an entry.
_csa_a=$'\034'; _csa_b=$'\035'; _csa_c=$'\036'; _csa_k=$'\037'
_csa_plain() { # <text> -> $_csa_txt: the text without those bytes, so that no line from elsewhere passes for one of the report's
    _csa_txt="$1"
    case "$1" in *["$_csa_a$_csa_b$_csa_c$_csa_k"]*) _csa_txt=$(printf '%s' "$1" | LC_ALL=C tr -d '\034-\037') ;; esac
}
_csa_nl='
'
_csa_adv_doc=""
_csa_advise() { # <command that prints all of them> <lines>
    local cmd
    _csa_plain "$1"; cmd="$_csa_txt"
    _csa_plain "$2"
    advisory_lines="$advisory_lines
$_csa_txt"
    _csa_adv_doc="$_csa_adv_doc$_csa_c$cmd
$_csa_txt
"
}
probes_raw=$(devloop_config probes.stillActionable '[]')
advisory_lines=""
if [ -n "$probes_raw" ]; then
    probe_cmds=$(printf '%s' "$probes_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    while IFS= read -r pcmd; do
        [ -z "$pcmd" ] && continue
        pout=$(eval "$pcmd" 2>/dev/null || true)
        [ -z "$pout" ] || _csa_advise "$pcmd" "$pout"
    done <<EOF
$probe_cmds
EOF
fi

# --- built-in api-backpressure probe ---------------------------------------
# A transcript-scanning advisory: it needs the Stop payload's transcript_path,
# which the generic config-probe mechanism above can't supply (probe commands
# are eval'd without it). Config-gated (probes.apiThrottle, default true);
# threshold/window are env-overridable on the probe itself. Fail-silent and
# always exit 0, so it can never break the Stop hook.
_csa_transcript=$(_devloop_getpath "$_csa_payload" transcript_path 2>/dev/null || true)
export MAXINE_AGENTS_TRANSCRIPT="$_csa_transcript"
if [ -n "$_csa_transcript" ] && [ "$(devloop_config probes.apiThrottle 'true')" != "false" ]; then
    # Count only events fresher than probes.apiThrottleMinutes.
    _csa_at_min=$(devloop_config probes.apiThrottleMinutes 15)
    _csa_at=$("$_csa_dir/../scripts/check-api-throttle.sh" --transcript "$_csa_transcript" --minutes "$_csa_at_min" 2>/dev/null || true)
    [ -z "$_csa_at" ] || _csa_advise "" "$_csa_at"
fi

# --- built-in swarm-liveness probe (AI-team S3, R-LIVENESS) ----------------
_csa_lane_stalled=0; _csa_active=0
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
            _csa_advise "" "swarm: ${_csa_active} lane(s) active, ${_csa_stalled} quiet past ${_csa_soft}m -- run agent-liveness.sh scan and act (nudge / stand down / recover); never idle on stalled lanes"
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
case "$_csa_sess" in *[!A-Za-z0-9._-]*) _csa_sess="" ;; esac
_csa_wd_all="\"$_csa_root/scripts/agent-watchdog.sh\" unwatched${_csa_sess:+ --session $_csa_sess}"
if [ "$_csa_wd_mode" != "off" ] && [ -x "$_csa_dir/../scripts/agent-watchdog.sh" ]; then
    if [ -n "$_csa_sess" ]; then
        _csa_wd_lines=$("$_csa_dir/../scripts/agent-watchdog.sh" unwatched --session "$_csa_sess" 2>/dev/null || true)
    else
        _csa_wd_lines=$("$_csa_dir/../scripts/agent-watchdog.sh" unwatched 2>/dev/null || true)
    fi
    if [ -n "$_csa_wd_lines" ] && [ "$_csa_wd_mode" = "advise" ]; then
        _csa_advise "$_csa_wd_all" "$_csa_wd_lines"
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

# --- built-in reviewed-and-not-merged probe -----------------------------------
# A lane whose newest review stamp is clean and that has not merged for merge.staleHours (0 is off), and one line when no
# lane has merged for that long while some are queued. Read from the lane journal, the stamps and the queue's files, no
# network. Never added to advisory_lines: it cannot change the verdict. The queue records no exit code, so the code is the
# one that leaves a lane in its state (scripts/merge-queue.sh lists them); a gate log that is not older than the lane's
# record is the red gate that sent it back. A stamp counts for the lane only when it is newer than the card's last commit on
# the default branch, as in review-stamp.sh rounds: that commit is looked up only when a lane would be named.
_csa_clock=$(date '+%s %m-%d %H:%M' 2>/dev/null) || _csa_clock="0 ?"
_csa_stale_lines=""
_csa_swarm="$_csa_g/maxine-agents/swarm"
set -- "$_csa_swarm"/lanes/*.json
if [ -n "$_csa_g" ] && [ -f "$1" ]; then
    # the ceiling is the 7 days a stamp is kept
    _csa_hours=$(devloop_num_knob "$(devloop_config merge.staleHours 6 2>/dev/null)" 6 168 2>/dev/null) || _csa_hours=6
    if [ "$_csa_hours" -gt 0 ]; then
        _csa_red=" "
        for _csa_l in "$_csa_swarm"/gate-*.log; do
            _csa_id="${_csa_l##*/gate-}"; _csa_id="${_csa_id%.log}"
            [ ! -f "$_csa_l" ] || [ "$_csa_swarm/lanes/$_csa_id.json" -nt "$_csa_l" ] || _csa_red="$_csa_red$_csa_id "
        done
        for _csa_l in "$_csa_g"/../.claude/.pr-checks/review-*.json "$_csa_swarm/merge-queue.txt"; do
            [ ! -f "$_csa_l" ] || set -- "$@" "$_csa_l"
        done
        _csa_stale() { # [-] <files> -- with - the default branch's commits come on stdin, "<time> <subject>" each
            CSA_NOW="${_csa_clock%% *}" CSA_HOURS="$_csa_hours" CSA_RED="$_csa_red" CSA_SWARM="$_csa_swarm" LC_ALL=C awk '
            function str(k,   t) { if (!match($0, "\"" k "\": ?\"[^\"]*\"")) return ""; t = substr($0, RSTART, RLENGTH); sub(/^"[^"]*": ?"/, "", t); return substr(t, 1, length(t) - 1) }
            function num(k,   t) { if (!match($0, "\"" k "\": ?[0-9]+")) return ""; t = substr($0, RSTART, RLENGTH); sub(/^.*: ?/, "", t); return t }
            function epoch(t,   y, m) { # ISO 8601 UTC, 0 when it is none
                if (t !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/) return 0
                y = substr(t, 1, 4) + 0; m = substr(t, 6, 2) + 0; if (m < 3) { y--; m += 12 }
                return (365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (m - 3) + 2) / 5) + substr(t, 9, 2) - 719469) * 86400 \
                    + substr(t, 12, 2) * 3600 + substr(t, 15, 2) * 60 + substr(t, 18, 2)
            }
            function endstamp(   t) {
                t = epoch(sts)
                if (scard != "" && t > mg[scard] + 0) { if (sopen == "00" && !sblock) { ncl++; clts[ncl] = t; clcard[ncl] = scard } else if (t > bad[scard] + 0) bad[scard] = t }
                scard = sts = sopen = ""; sblock = 0
            }
            function why(c, s) {
                if (s == "ci-wait") return "queue exit 17, its checks had not finished"
                if (s == "human-gate") return "queue exit 16, held for a person"
                if (s == "pushed") return "queue exit 15, pushed with no pull request"
                if (s == "failed") return "queue exit 14 or 20"
                if (s == "queued") return (c in inq) ? "waiting in the queue" : "queue exit 14, not in the queue any more"
                if (s == "rework" && prog[c] ~ /^merge refused/) return "queue exit 19, " substr(prog[c], 1, 100)
                if (s == "rework" && index(ENVIRON["CSA_RED"], " " c " ")) return "queue exit 11, red gate: " ENVIRON["CSA_SWARM"] "/gate-" c ".log"
                if (s == "rework") return "sent back (queue exit 10, 11 or 18)"
                return "state " s ", not in the queue"
            }
            FNR == 1 { endstamp(); kind = FILENAME ~ /\/lanes\/[^\/]*$/ ? "lane" : FILENAME ~ /\/merge-queue\.txt$/ ? "queue" : FILENAME ~ /\// ? "stamp" : "merge" }
            kind == "merge" { sub(/:.*/, "", $2); if ($1 <= ENVIRON["CSA_NOW"] + 0 && $1 > mg[$2] + 0) mg[$2] = $1; next }
            kind == "queue" { inq[$1] = 1; next }
            kind == "lane" { if (FNR == 1) { n++; card[n] = str("card"); state[n] = str("state"); pr[n] = num("pr"); upd[n] = epoch(str("updated_ts")); prog[card[n]] = str("progress") } next }
            scard == "" && /"card":/ { scard = str("card") }
            sts == "" && /"ts":/ { sts = str("ts") }
            /"verdict": ?"BLOCK"/ { sblock = 1 }
            /"blockers_open":/ { sopen = num("blockers_open") sopen }
            /"important_open":/ { sopen = sopen num("important_open") }
            END {
                endstamp(); now = ENVIRON["CSA_NOW"] + 0; lim = ENVIRON["CSA_HOURS"] * 3600
                for (i = 1; i <= ncl; i++) { c = clcard[i]; if (clts[i] > bad[c] + 0 && (!(c in start) || clts[i] < start[c])) start[c] = clts[i] }
                for (i = 1; i <= n; i++) {
                    c = card[i]; w = (c in start) ? start[c] : 0
                    if (state[i] == "merged") { if (upd[i] > last) last = upd[i]; continue }
                    if (w && now - w >= lim && state[i] != "spawned" && state[i] != "implementing") { for (j = ++no; j > 1 && start[card[o[j - 1]]] > w; j--) o[j] = o[j - 1]; o[j] = i }
                    if (state[i] == "queued") { nq++; if (!w || upd[i] < w) w = upd[i]; if (!oldest || w < oldest) oldest = w }
                }
                if (oldest > last) last = oldest
                if (nq && oldest && now - last >= lim) printf "%d lane(s) queued, and no merge in the lane journal for %dh\n", nq, (now - last) / 3600
                for (j = 1; j <= no; j++) { i = o[j]; c = card[i]; printf "%s%s: reviewed clean %dh ago, not merged: %s\n", c, (pr[i] > 0 ? " (PR #" pr[i] ")" : ""), (now - start[c]) / 3600, why(c, state[i]) }
            }' "$@" 2>/dev/null
        }
        _csa_stale_lines=$(_csa_stale "$@") || _csa_stale_lines=""
        case "$_csa_stale_lines" in *": reviewed clean "*)
            # the default branch from local refs, the first that exists; with none of them every stamp counts
            _csa_stale_lines=$(
                for _csa_l in remotes/origin/HEAD remotes/origin/main remotes/origin/master heads/main ""; do
                    [ -n "$_csa_l" ] || break
                    git -c log.showSignature=false log --first-parent --since="30 days ago" --format='%ct %s' "refs/$_csa_l" -- 2>/dev/null && break
                done | _csa_stale - "$@"
            ) || _csa_stale_lines="" ;;
        esac
    fi
fi
set --

has_advisory=0
[ -n "$advisory_lines" ] && has_advisory=1

# --- the installed plugin below the repo's minPluginVersion (reported, not blocking) ------------
_csa_min_lines=$(devloop_repo_min_unmet 2>/dev/null) || _csa_min_lines=""

# --- pull-mode precedence: state file -> pullMode.default -> off ----------
# Resolved via lib/pull-mode.sh -- shared with scripts/pull-mode.sh
# (the write side of /maxine-agents:pull and /maxine-agents:pull-stop) so the two can
# never drift apart. See that file for the exact precedence contract.
_csa_pm=$(devloop_pull_mode_effective "$repo_root")
pull_mode="${_csa_pm%% *}"
# An off with no proof line over an armed on reads as on (lib/pull-mode.sh): said in the report, recorded once per Stop.
_csa_unproven=0
if [ "${_csa_pm#* }" = unproven-off ]; then
    _csa_unproven=1
    if [ -f "$_csa_dir/../scripts/loop-telemetry.sh" ]; then
        # shellcheck source=/dev/null
        ( . "$_csa_dir/../scripts/loop-telemetry.sh" && emit pull_mode_unproven_off ) >/dev/null 2>&1 || true
    fi
fi

# --- the state report ---------------------------------------------------------
# Printed in full when it differs from the one this session has read, else as one line. Compared are the findings and their
# entries, not ages, times or the order. In full again after a compaction (the transcript's compact summary: the session
# lost the text) and once an hour while work or a claim is held. Only a refusal reaches the model, so a report printed at a
# stop that was let through does not shorten a later refusal. The last stop's record is one line in _csa_st: checksum, time
# of the last full report, whether a refusal printed it, whether the rule text was printed (0|1 each), transcript size, start
# of this state. Without a session id, a readable transcript or a record that can be read and written the report is full:
# never silence. A link, a pipe or anything else in the record's place is left alone.
_csa_rd_done=0; _csa_ready_ids=""; _csa_hold=""; _csa_ready_note="" # set by _csa_ready_read
_csa_lw="" # set by _csa_lane_work's callers
_csa_same=0; _csa_rules=1; _csa_since="" # set by _csa_seen: this state was read before; the rule text is due; since when
_csa_doc=""
_csa_list() { # <heading mark> <heading> <command that prints all of it> <lines>
    local h c
    _csa_plain "$2"; h="$_csa_txt"
    _csa_plain "$3"; c="$_csa_txt"
    _csa_plain "$4"
    _csa_doc="$_csa_doc$1$h
$_csa_c$c
$_csa_txt
"
}
_csa_seen() { # <checksum> <report_state's argument>
    local now="${_csa_clock%% *}" size key="" full=0 shown=0 told=0 was=0 since="" d="${_csa_st%/*}"
    [ ! -L "$_csa_st" ] && { [ -f "$_csa_st" ] || [ ! -e "$_csa_st" ]; } || return 0
    [ -n "$1" ] && [ -n "$_csa_st" ] && [ -f "$_csa_transcript" ] && [ -r "$_csa_transcript" ] || return 0
    size=$(wc -c < "$_csa_transcript" 2>/dev/null) || return 0
    size="${size//[!0-9]/}"
    if [ -f "$_csa_st" ] && [ -r "$_csa_st" ]; then read -r key full shown told was since < "$_csa_st" || key=""; fi
    case "$full:$shown:$told:$was" in *[!0-9:]*|:*|*::*|*:) key=""; full=0; was=0 ;; esac
    if [ -n "$key" ] && { [ "$size" -lt "$was" ] \
        || [ "$(tail -c "+$((10#$was + 1))" "$_csa_transcript" 2>/dev/null | LC_ALL=C grep -c '"isCompactSummary": *true')" != 0 ]; }; then key=""; fi
    [ -n "$key" ] || { told=0; shown=0; }
    _csa_since="${_csa_clock#* }"
    if [ "$key" = "$1" ]; then
        _csa_since="$since"
        if [ -n "$2" ] && [ "$shown" != 1 ]; then :
        elif [ "$has_uncommitted$has_unpushed$has_claims" = 000 ] || { [ "$full" -le "$now" ] && [ "$full" -gt $((now - 3600)) ]; }; then _csa_same=1; fi
    fi
    [ "$_csa_same" -eq 1 ] || { full="$now"; shown=0; [ -z "$2" ] || shown=1; }
    [ "$told" != 1 ] || _csa_rules=0
    [ "$2" != rules ] || told=1
    if [ ! -f "$_csa_st" ]; then
        mkdir -p "$d" 2>/dev/null
        find "$d" -type f -mtime +7 -exec rm -f {} + >/dev/null 2>&1
    fi
    { printf '%s %s %s %s %s %s\n' "$1" "$full" "$shown" "$told" "$size" "$_csa_since" > "$_csa_st"; } 2>/dev/null || { _csa_same=0; _csa_rules=1; }
}
# report_state [refuse|rules]: with an argument the caller refuses the stop and, for a state this session has read, says all of
# it in one line itself (_csa_again); `rules` when it also prints the rule text if that is due.
report_state() {
    local sum script="\"$_csa_root/scripts"
    _csa_doc=""
    [ "$_csa_unproven" -eq 0 ] || _csa_list "$_csa_a" "an off without proof was ignored: the state file says off with no by: owner or by: drained line, over an armed on." "" \
        "To stop, the owner types /maxine-agents:pull-stop, or run $script/pull-mode.sh\" off once the loop is drained."
    if [ "$has_uncommitted" -eq 1 ]; then _csa_list "$_csa_a" "uncommitted work in $repo_root:" "git -C \"$repo_root\" status --short" "$uncommitted"
    else _csa_list "$_csa_a" "working tree clean" "" ""; fi
    if [ "$has_claims" -eq 1 ]; then _csa_list "$_csa_b" "held claim(s):" "$script/claim-card.sh\" list" "$held_claims"
    else _csa_list "$_csa_a" "${_csa_claims_note:-no held claims}" "" ""; fi
    [ "$has_advisory" -eq 0 ] || _csa_doc="$_csa_doc${_csa_b}advisory probe(s):$_csa_nl$_csa_adv_doc"
    [ -z "$_csa_stale_lines" ] || _csa_list "$_csa_b" "reviewed and not merged (advisory only):" "$script/swarm-lane.sh\" list" "$_csa_stale_lines"
    [ -z "$_csa_unpushed_lines" ] || _csa_list "$_csa_a" "branches with commits that are not on the remote (publish: branch-push.sh final --worktrees):" "$script/branch-push.sh\" unpushed" "$_csa_unpushed_lines"
    [ -z "$_csa_localonly_lines" ] || _csa_list "$_csa_a" "kept local by branchPush.localOnly (not pushed, not blocking):" "$script/branch-push.sh\" unpushed" "$_csa_localonly_lines"
    [ -z "$_csa_remotedel_lines" ] || _csa_list "$_csa_a" "remote branch deleted before its commits reached the default branch (not pushed back, not blocking; they may exist only locally):" "$script/branch-push.sh\" unpushed" "$_csa_remotedel_lines"
    [ -z "$_csa_bp_lines" ] || _csa_list "$_csa_b" "unpushed feature branches (advisory only):" "$script/branch-push.sh\" check" "$_csa_bp_lines"
    [ -z "$_csa_min_lines" ] || _csa_list "$_csa_a" "plugin below this repo's minimum (update before pulling; PR create/merge are blocked until then):" "$script/devloop-doctor.sh\"" "$_csa_min_lines"
    [ -z "$_csa_hold" ] || _csa_list "$_csa_a" "the scheduler holds: ${_csa_hold#\# hold: } (no card can start now)" "" ""
    [ -z "$_csa_ready_note" ] || _csa_list "$_csa_a" "$_csa_ready_note" "" ""
    # what the text after the report depends on
    _csa_doc="$_csa_doc${_csa_k}cap ${_csa_at_cap:-0}$_csa_nl$_csa_k${_csa_wd_lines//$_csa_nl/$_csa_nl$_csa_k}$_csa_nl$_csa_k${_csa_ready_ids// /$_csa_nl$_csa_k}$_csa_nl"
    [ -z "$_csa_hold" ] || _csa_doc="$_csa_doc$_csa_k${_csa_lw//$_csa_nl/$_csa_nl$_csa_k}$_csa_nl"
    sum=$(printf '%s' "$_csa_doc" | LC_ALL=C sed -E -e '/^$/d' -e "/^$_csa_c/d" -e "/^$_csa_b/,/^$_csa_a/ {
        s/^api backpressure .*/api backpressure/
        s/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z?/T/g
        s/(^|[^A-Za-z0-9_-])([0-9]+( ?(seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|weeks?)|[smhdw]) ?)+([^A-Za-z0-9_-]|\$)/\1T\5/g
    }" | LC_ALL=C sort | cksum) || sum=""
    _csa_seen "${sum// /-}" "${1:-}"
    local day="${_csa_clock#* }"
    _csa_since="unchanged since ${_csa_since#"${day%% *} "}, $_csa_active lane(s) running"
    if [ "$_csa_same" -eq 1 ]; then
        [ -n "${1:-}" ] || echo "[check-still-actionable] state (pull-mode=$pull_mode) $_csa_since" >&2
        return 0
    fi
    {
        echo "[check-still-actionable] state (pull-mode=$pull_mode):"
        printf '%s' "$_csa_doc" | LC_ALL=C awk -v a="$_csa_a" -v b="$_csa_b" -v c="$_csa_c" -v k="$_csa_k" '
            function rest() { if (n > 3) printf "      and %d more: %s\n", n - 3, cmd; n = 0 }
            { t = substr($0, 1, 1) }
            $0 == "" || t == k { next }
            t == a || t == b { rest(); print "  - " substr($0, 2); next }
            t == c { rest(); cmd = substr($0, 2); next }
            ++n <= 3 { print "      " $0 }
            END { rest() }'
    } >&2
}
_csa_first() { # <lines> <what prints all of them> -- at most 3 of them, then the number of the rest
    printf '%s\n' "$1" | CSA_ALL="$2" LC_ALL=C awk 'NF && ++n <= 3 { print } END { if (n > 3) printf "and %d more: %s\n", n - 3, ENVIRON["CSA_ALL"] }'
}

# --- the owner rejected a tool call or interrupted, or their stop waits in the queue ---
# Runs before the unwatched-spawn refusal (stops are honoured there too), only when pull mode
# is on or that refusal would fire. Honoured until the owner's next message; the row readers and
# their supported shapes live in lib/owner-rows.sh. A queued slash command runs only once the turn
# has ended, so refusing here would hold back the command that turns pull mode off.
_csa_owner_stop() { # sets _csa_honoured
    if devloop_owner_stop "$_csa_transcript"; then
        _csa_honoured="the owner rejected a tool call or interrupted; wait for the owner's next message"
    elif devloop_owner_stop_waiting "$_csa_transcript"; then
        _csa_honoured="the owner's /maxine-agents:pull-stop is waiting and runs when this turn ends; start nothing new"
    else return 1; fi
}
if { [ "$pull_mode" = "on" ] || [ -n "$_csa_wd_lines" ]; } && _csa_owner_stop; then
    report_state
    echo "[check-still-actionable] stop honoured: $_csa_honoured" >&2
    exit 0
fi

# An unwatched live spawn blocks regardless of pull mode.
if [ -n "$_csa_wd_lines" ]; then
    report_state refuse
    _csa_n=0; _csa_one=""
    {
        if [ "$_csa_same" -eq 0 ]; then
            echo "[check-still-actionable] a background subagent is live and nobody is watching it."
            echo "Ending the turn now means a stalled implementer is never noticed. Fix each spawn:"
        fi
        while IFS= read -r _csa_l; do
            [ -n "$_csa_l" ] || continue
            _csa_n=$((_csa_n + 1))
            _csa_id="${_csa_l%% *}"
            case "$_csa_l" in
                *' no-watchdog '*)
                    _csa_v="no-watchdog"
                    _csa_do="arm the watchdog as a BACKGROUND command (its exit re-invokes this session)"
                    _csa_cmd="\"$_csa_root/scripts/agent-watchdog.sh\" watch${_csa_sess:+ --session $_csa_sess}"
                    ;;
                *' pending-verdict='*)
                    _csa_v="${_csa_l#* pending-verdict=}"; _csa_v="${_csa_v%% *}"
                    case "$_csa_v" in
                        never-started|quiet) _csa_do="nudge it once (SendMessage, identity check first), then ack nudged" ;;
                        stalled) _csa_do="respawn from the WIP branch, then ack took-over" ;;
                        worktree-gone) _csa_do="review its branch, then ack took-over" ;;
                        *) _csa_do="decide, then ack (nudged|took-over|abandoned)" ;;
                    esac
                    _csa_v="pending-verdict=$_csa_v"
                    _csa_cmd="\"$_csa_root/scripts/agent-watchdog.sh\" ack $_csa_id <nudged|took-over|abandoned>"
                    ;;
                *) _csa_v="${_csa_l#* }"; _csa_do="look at it"; _csa_cmd="$_csa_wd_all" ;;
            esac
            [ "$_csa_n" -gt 1 ] || _csa_one="($_csa_id: $_csa_v). Next: $_csa_do: $_csa_cmd"
            if [ "$_csa_same" -eq 0 ] && [ "$_csa_n" -le 3 ]; then
                echo "  - $_csa_id: $_csa_v -- $_csa_do:"
                echo "      $_csa_cmd"
            fi
        done <<EOF
$_csa_wd_lines
EOF
        if [ "$_csa_same" -eq 1 ]; then
            echo "[check-still-actionable] stop refused ($_csa_since): $_csa_n background subagent(s) live and nobody is watching $_csa_one"
        else
            [ "$_csa_n" -le 3 ] || echo "  - and $((_csa_n - 3)) more: $_csa_wd_all"
            echo "(swarm.watchdogEnforce=advise or off relaxes this.)"
        fi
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

# --- startable work: the cards swarm-scheduler.sh next would spawn ---------------
# Read at most once per Stop, and only where it is used: when nothing above refuses the stop (then an in-scope
# `spawn` line refuses it, as an advisory line would), for the refusal nudge (a `# hold:` line means no card
# can start, so the nudge names lane work instead), and for the refusal cap's message. A run scope
# (devloop_pull_mode_run_scope) goes to the scheduler as `next --only`, so a card outside it neither spawns nor
# takes a slot. One 20 s box holds the scheduler and the ready list's own exit (next exits 0 when that read fails;
# read alongside it, and left to the box's group kill at a hold). A timeout or a failed read gives no ready signal
# and one report line, so it never refuses a stop by itself; a hold wins over any spawn line.
_csa_ready_box() { # <scripts dir> <run scope> -- the fixed reads above, in one bounded process
    devloop_bounded 20 /bin/bash -c '
        "$1/claim-card.sh" ready >/dev/null 2>&1 </dev/null &
        r=$!
        if [ -n "$2" ]; then o=$("$1/swarm-scheduler.sh" next --only "$2" 2>/dev/null) || exit 3
        else o=$("$1/swarm-scheduler.sh" next 2>/dev/null) || exit 3; fi
        printf "%s\n" "$o"
        printf "%s\n" "$o" | grep -q "^# hold:" && exit 0
        wait "$r" || exit 4' _ "$1" "$2" </dev/null 2>/dev/null
}
_csa_ready_read() {
    local out rc=0 scope
    [ "$_csa_rd_done" -eq 0 ] || return 0
    _csa_rd_done=1
    [ -f "$_csa_dir/../scripts/swarm-scheduler.sh" ] || return 0
    command -v devloop_bounded >/dev/null 2>&1 || . "$_csa_dir/../lib/bounded.sh"
    scope=$(devloop_pull_mode_run_scope "$repo_root" 2>/dev/null) || scope=""
    out=$(_csa_ready_box "$_csa_dir/../scripts" "$scope") || rc=$?
    case "$rc" in
        0) ;;
        124) _csa_ready_note="the ready list could not be read (swarm-scheduler.sh next and claim-card.sh ready took over 20s): no card counted" ;;
        3) _csa_ready_note="the ready list could not be read (swarm-scheduler.sh next failed): no card counted" ;;
        4) _csa_ready_note="the ready list could not be read (claim-card.sh ready failed): no card counted" ;;
        *) _csa_ready_note="the ready list could not be read (exit $rc): no card counted" ;;
    esac
    [ "$rc" -eq 0 ] || return 0
    printf '%s\n' "$out" | grep -q '^# scope:' \
        && _csa_ready_note="the card epics could not be read (swarm-scheduler.sh next --only): only the ids the run scope lists count"
    _csa_hold=$(printf '%s\n' "$out" | grep '^# hold:' | head -n 1)
    [ -z "$_csa_hold" ] || return 0
    _csa_ready_ids=$(printf '%s\n' "$out" | sed -n 's/^spawn \([^ ]*\).*/\1/p' | tr '\n' ' ' | sed 's/ $//')
}
_csa_ready_few() { # the cards that can start, as they are printed: 3 of them, then the number of the rest
    set -f; set -- $_csa_ready_ids; set +f
    if [ $# -gt 3 ]; then printf '%s and %d more' "$1 $2 $3" $(($# - 3)); else printf '%s' "$*"; fi
}
_csa_lane_work() { # the lanes and queued merges waiting on the orchestrator, one line each
    "$_csa_dir/../scripts/swarm-lane.sh" list 2>/dev/null </dev/null \
        | LC_ALL=C sed -nE 's/.*"card":"([^"]+)".*"state":"(reviewing|queued|rework|conflict|ci-wait|human-gate)".*/lane \1 (\2)/p'
    command -v devloop_bounded >/dev/null 2>&1 || . "$_csa_dir/../lib/bounded.sh"
    devloop_bounded 10 "$_csa_dir/../scripts/merge-queue.sh" status 2>/dev/null </dev/null | sed -n 's/^  \(.*\)/merge queue: \1/p'
}
_csa_lw_all="\"$_csa_root/scripts/swarm-lane.sh\" list; \"$_csa_root/scripts/merge-queue.sh\" status"
has_ready=0
if [ "$has_uncommitted" -eq 0 ] && [ "$has_advisory" -eq 0 ] && [ "$has_unpushed" -eq 0 ]; then
    _csa_ready_read
    [ -z "$_csa_ready_ids" ] || has_ready=1
fi

# --- bound the refusals of one turn -----------------------------------------
# Pull-mode refuses a stop while work is ready. Unbounded, that traps a model
# that has nothing to do (dozens of refusals, each reprinting the nudge) or one
# that makes a single tool call per round (refused forever). Two rules, only on
# the paths that would REFUSE (uncommitted work, an advisory line, an unpushed
# branch or a ready card), and only ever turning a refusal into an allow:
#  IDLE re-stop: the payload's stop_hook_active is true (this stop follows a
#    Stop-hook refusal in the same turn) AND the transcript shows no tool_use
#    after the last refusal feedback record. Allowed (one short line) only when
#    something will wake the session (_csa_wake_source): a live spawn of this
#    session, a background task it started that has not ended, or a live
#    declared wait. With nothing to wake it the stop is refused and counted,
#    unless the cap below cannot end the turn (it is 0, or the count cannot be
#    saved): then it is allowed, so a session is never refused without bound.
#    stop_hook_active=true alone never lets a stop through: a productive
#    re-stop (a tool call since the refusal) is refused. Uncommitted
#    work is never an idle re-stop.
#  CAP: pullMode.maxRefusalsPerTurn (default 30; 0 disables) refusals in one
#    turn -> that stop is allowed, with one line listing the work left behind
#    and one stop_refusal_cap telemetry event naming it. Refusals are counted
#    in .claude/.stop-refusals.log ("<session> <n>", one line per session, at
#    most 50, per machine, gitignored like the other state files), rewritten
#    through a temp file under .git and mv; a stop whose stop_hook_active is not true
#    begins a new turn and restarts the count. An allowed stop zeroes it.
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
    _csa_nref=$(LC_ALL=C awk -v s="${_csa_sess:--}" '$1 == s { n = $2 } END { print n }' "$_csa_refusal_log" 2>/dev/null || true)
    case "$_csa_nref" in ''|*[!0-9]*) _csa_nref=0 ;; esac
fi
_csa_refusals_lines() { # <n> -- the other sessions' lines (the newest 49) and this session's
    if [ -f "$_csa_refusal_log" ]; then LC_ALL=C awk -v s="${_csa_sess:--}" '$1 != s' "$_csa_refusal_log" | tail -n 49; fi
    printf '%s %s\n' "${_csa_sess:--}" "$1"
}
_csa_refusals_write() { # <n> -- this session's line; rc 1 when the count cannot be saved (a link, a non-file, unwritable).
    # The temp file lives under .git/maxine-agents (same filesystem, so the mv is atomic, and never in the tree); with
    # no .git directory the log is rewritten in place.
    local t d="$repo_root/.git/maxine-agents" lines
    [ -d "$repo_root/.claude" ] && [ ! -L "$_csa_refusal_log" ] || return 1
    [ ! -e "$_csa_refusal_log" ] || { [ -f "$_csa_refusal_log" ] && [ -r "$_csa_refusal_log" ] && [ -w "$_csa_refusal_log" ]; } || return 1
    if [ ! -d "$repo_root/.git" ] || [ -L "$repo_root/.git" ]; then
        lines=$(_csa_refusals_lines "$1") || return 1
        { printf '%s\n' "$lines" > "$_csa_refusal_log"; } 2>/dev/null
        return
    fi
    mkdir -p "$d" 2>/dev/null && t=$(mktemp "$d/stop-refusals.XXXXXX" 2>/dev/null) || return 1
    if _csa_refusals_lines "$1" > "$t" 2>/dev/null && [ ! -L "$_csa_refusal_log" ] && mv -f "$t" "$_csa_refusal_log" 2>/dev/null; then
        return 0
    fi
    rm -f "$t" 2>/dev/null
    return 1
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
_csa_wake=""
_csa_wake_source() { # 0 when something will wake an idle session; _csa_wake names it
    local ids
    ids=$(_csa_live_spawns | tr '\n' ' ' | sed 's/ $//')
    if [ -n "$ids" ]; then _csa_wake="a live spawn of this session ($ids)"; return 0; fi
    if devloop_background_job_running "$_csa_transcript"; then _csa_wake="a background task of this session that has not ended"; return 0; fi
    if _csa_declared_wait; then _csa_wake="$_csa_wait_reason"; return 0; fi
    return 1
}
_csa_idle_refused=0
if [ "$has_uncommitted" -eq 1 ] || [ "$has_advisory" -eq 1 ] || [ "$has_unpushed" -eq 1 ] || [ "$has_ready" -eq 1 ]; then
    if _csa_refusal_cap_hit; then
        _csa_refusals_write 0
        _csa_ready_read
        _csa_lw=$(_csa_lane_work)
        report_state
        # every reason this turn's refusals had, one item each
        _csa_left=$( {
            [ "$has_uncommitted" -eq 0 ] || echo "uncommitted work ($(printf '%s\n' "$uncommitted" | grep -c .) path(s))"
            _csa_first "$_csa_unpushed_lines" "\"$_csa_root/scripts/branch-push.sh\" unpushed"
            [ "$has_advisory" -eq 0 ] || _csa_first "$advisory_lines" "the commands of probes.stillActionable" | sed 's/^[[:space:]]*/advisory: /'
            [ -z "$_csa_ready_ids" ] || echo "ready: $(_csa_ready_few)"
            _csa_first "$_csa_lw" "$_csa_lw_all"
        } | grep -v '^[[:space:]]*$' | grep -v '^advisory: $' | tr '\n' ';' | sed 's/;$//; s/;/; /g')
        if [ -f "$_csa_dir/../scripts/loop-telemetry.sh" ]; then
            # shellcheck source=/dev/null
            ( . "$_csa_dir/../scripts/loop-telemetry.sh" && emit stop_refusal_cap "refusals=$_csa_nref" \
                "cards=$(printf '%s' "$_csa_ready_ids" | tr ' ' ',')" \
                "lanes=$(printf '%s\n' "$_csa_lw" | sed -n 's/^lane \([^ ]*\) .*/\1/p; s/^merge queue: \([^ ]*\).*/\1/p' | tr '\n' ',' | sed 's/,$//')" \
            ) >/dev/null 2>&1 || true
        fi
        echo "[check-still-actionable] stop allowed: pullMode.maxRefusalsPerTurn=$_csa_max reached ($_csa_nref refusals this turn); work left behind: ${_csa_left:-see the state above}${_csa_ready_note:+ ($_csa_ready_note)}" >&2
        exit 0
    fi
    if _csa_idle_restop; then
        if _csa_wake_source; then
            _csa_refusals_write 0
            echo "[check-still-actionable] stop allowed: idle re-stop (no tool call since the last refusal); $_csa_wake wakes the session" >&2
            exit 0
        fi
        if [ "$_csa_max" -eq 0 ] || ! _csa_refusals_write $((_csa_nref + 1)); then
            echo "[check-still-actionable] stop allowed: idle re-stop with nothing to wake the session, but the refusal cap cannot end this turn (pullMode.maxRefusalsPerTurn=$_csa_max, or .claude/.stop-refusals.log cannot be written)" >&2
            exit 0
        fi
        _csa_idle_refused=1
    else
        _csa_refusals_write $((_csa_nref + 1))
    fi
fi

# A refusal the session has read: why, and the one step that comes next. The step alone stands for a rule text it has.
_csa_next() { # [<folder of the scripts>]: without it they go by name, the report the session has read gave the paths
    local a="${1:+\"$1/}" b="${1:+\"}"
    if [ "$has_uncommitted" -eq 1 ]; then printf 'commit it (git status --short)'
    elif [ "$has_unpushed" -eq 1 ]; then printf 'publish: %sbranch-push.sh%s final --worktrees' "$a" "$b"
    elif [ "$_csa_lane_stalled" -eq 1 ]; then printf 'act on the quiet lanes: %sagent-liveness.sh%s scan' "$a" "$b"
    elif [ -n "$_csa_hold" ] && [ -n "$_csa_lw" ]; then printf 'work what waits on you: %s' "${_csa_lw%%"$_csa_nl"*}"
    elif [ -n "$_csa_hold" ]; then printf 'act on the advisory lines, then stop'
    else printf 'rank and pull one, do not ask: %sclaim-card.sh%s ready' "$a" "$b"; fi
    [ -z "$_csa_hold" ] || printf '; the scheduler holds (%s), do NOT pull a card now' "${_csa_hold#\# hold: }"
    [ "$_csa_idle_refused" -eq 0 ] || printf '; nothing will wake this session, so do the work or start what you wait on in the background'
}
_csa_again() { # [<what else to say>]
    local w=""
    [ "$has_uncommitted" -eq 0 ] || w="uncommitted work"
    [ "$has_unpushed" -eq 0 ] || w="${w:+$w, }unpushed commits"
    [ "$has_advisory" -eq 0 ] || w="${w:+$w, }advisory lines"
    [ -z "$_csa_ready_ids" ] || w="${w:+$w, }ready $(_csa_ready_few)"
    echo "[check-still-actionable] pull-mode is ON, stop refused ($_csa_since): $w. Next: $(_csa_next)${1:-}." >&2
}

# pull-mode=on: block the stop when there's something actionable.
if { [ "$has_uncommitted" -eq 1 ] || [ "$has_unpushed" -eq 1 ]; } && [ "$_csa_at_cap" -eq 1 ]; then
    report_state refuse
    if [ "$_csa_same" -eq 1 ]; then _csa_again ", then stop; at the concurrency cap, do NOT start another card"; exit 2; fi
    {
        echo "[check-still-actionable] pull-mode is ON, at the concurrency cap ($_csa_live_n live spawn(s) >= probes.apiThrottleCap=$_csa_cap) with uncommitted or unpushed work."
        echo "Do NOT start another card: commit the uncommitted work above (a WIP commit is fine) and publish the branches listed (branch-push.sh final --worktrees), then stop."
    } >&2
    exit 2
fi
if [ "$has_uncommitted" -eq 1 ] || [ "$has_advisory" -eq 1 ] || [ "$has_ready" -eq 1 ]; then
    _csa_ready_read
    [ -z "$_csa_hold" ] || _csa_lw=$(_csa_lane_work)
    if [ -n "$_csa_hold" ]; then report_state refuse; else report_state rules; fi
    if [ "$_csa_same" -eq 1 ] && { [ -n "$_csa_hold" ] || [ "$_csa_rules" -eq 0 ]; }; then _csa_again; exit 2; fi
    {
        echo "[check-still-actionable] pull-mode is ON and there is still actionable work."
        [ -z "$_csa_ready_ids" ] || echo "Ready to start now (swarm-scheduler.sh next): $(_csa_ready_few)"
        if [ "$_csa_idle_refused" -eq 1 ]; then
            echo "This idle re-stop is refused: nothing will wake this session (no live spawn of it, no background task"
            echo "it started that is still running, no live declared wait). Do the work, or start what you wait on in the background."
        fi
    } >&2
    if [ -n "$_csa_hold" ]; then
        {
            echo "The scheduler holds (${_csa_hold#\# hold: }): do NOT pull a card now. Work what waits on the orchestrator instead:"
            if [ -n "$_csa_lw" ]; then _csa_first "$_csa_lw" "$_csa_lw_all" | sed 's/^/  - /'
            else echo "  - nothing listed: finish the work above (commit, publish), then stop."; fi
            if [ "$has_unpushed" -eq 1 ]; then
                echo "  - publish the unpushed branches listed above: \"$_csa_root/scripts/branch-push.sh\" final --worktrees"
            fi
        } >&2
        exit 2
    fi
    if [ "$_csa_rules" -eq 0 ]; then
        echo "Next: $(_csa_next "$_csa_root/scripts")." >&2
        exit 2
    fi
    {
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
    report_state refuse
    if [ "$_csa_same" -eq 1 ]; then _csa_again; exit 2; fi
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
