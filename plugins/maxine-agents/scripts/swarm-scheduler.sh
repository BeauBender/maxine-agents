#!/bin/bash
# scripts/swarm-scheduler.sh -- the deterministic spawn/throttle decision. The orchestrator consults `next` each loop tick; the OUTPUT
# is the whole contract: zero or more "spawn <id>" lines plus one trailing "# cap=.. active=.. throttle=.. load=.. picked=.. live=.." audit
# line. It never claims, spawns or mutates: it DECIDES, the orchestrator acts. `next` always exits 0 (the other subcommands do not).
#   next [--transcript <path>] [--only "<ids and epic:<name>>"]   the admission rules are documented above the `next` arm
#   lint                              the planner's DAG validator over the open backlog: exit 1 on a depends_on cycle (named), warn
#                                     lines for dangling deps (an id that is neither a live card nor done). Read-only.
#   stacks [--mode auto|always|off]   the PR stack plan for the open cards (the `stack` / `single` / `waits` lines of stack-order.sh)
#   cards                             the open-card lines `stacks` reads. lint, stacks and cards exit 3 with "<cmd>: backlog read
#                                     failed -- not an empty backlog" when the Issues read itself failed (never an empty backlog).
# No eval anywhere; every knob is a number. bash-3.2-safe.
set -u

_ss_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_ss_dir/kanban-lib.sh"
# shellcheck source=/dev/null
. "$_ss_dir/kanban-issues-lib.sh"
# shellcheck source=/dev/null
. "$_ss_dir/../lib/ref-store.sh"
# shellcheck source=/dev/null
. "$_ss_dir/kanban-refs-lib.sh"
# shellcheck source=/dev/null
. "$_ss_dir/../lib/pull-mode.sh"   # devloop_pull_mode_scope_valid, devloop_pull_mode_in_scope (--only)

die() { echo "swarm-scheduler: $*" >&2; exit 2; }

root=$(_kanban_repo_root) || die "not in a git repo"

cmd="${1:-next}"
shift 2>/dev/null || true
transcript="${MAXINE_AGENTS_TRANSCRIPT:-}"
stack_mode=""
only=""; has_only=""
while [ $# -gt 0 ]; do
    case "$1" in
        --transcript) [ $# -ge 2 ] || die "--transcript needs a path"; transcript="$2"; shift 2 ;;
        --mode) [ $# -ge 2 ] || die "--mode needs a value"; stack_mode="$2"; shift 2 ;;
        --only) [ $# -ge 2 ] || die "--only needs its items"; only=$(printf '%s\n' "$2" | tr -s ' \t\n' '   ' | sed 's/^ //; s/ $//')
            has_only=1; shift 2 ;;
        *) die "unknown arg '$1'" ;;
    esac
done
if [ -n "$has_only" ]; then
    devloop_pull_mode_scope_valid "$only" || die "--only '$only': give card ids and epic:<name> items, space-separated"
fi

# _ss_knob <key> <fallback> -- numeric knob wrapper. It FORWARDS its first
# argument to devloop_config, so the concrete keys live at the call sites
# below, invisible to a static miner looking at this line. The config
# guards (tests/check-doc-code-consistency.sh, tests/check-defaults-
# complete.sh) read the registration line below as if each key were a
# literal call site; a wrapper that registers nothing fails both, by design.
# devloop-config-key: swarm.maxAgents swarm.throttledMaxAgents swarm.loadThreshold
_ss_knob() {
    local v
    v=$(devloop_config "$1" "$2")
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    printf '%s' "$v"
}

# _ss_backlog_cards <out-file> [backlog|open] -- one line per card:
# "<id> <epic or -> [<dep> ...]", from the effective kanban source. `backlog`
# (the default, lint's DAG) reads backlog cards only; `open` (stacks)
# reads every card that is not done -- backlog, staged, in progress and in
# review -- so a parent that is already being worked is still a stack parent,
# not a dep taken as merged.
_ss_card_line() { # <card file> <out-file>
    local f="$1" id ep deps
    id=$(_kanban_card_id "$f")
    [ -n "$id" ] || return 0
    ep=$(card_field "$f" epic 2>/dev/null); ep="${ep%% *}"; [ -n "$ep" ] || ep=-
    deps=$(card_deps "$f" 2>/dev/null | tr '\n' ' ')
    printf '%s %s %s\n' "$id" "$ep" "$deps" >> "$2"
}
_ss_backlog_cards() {
    local out="$1" scope="${2:-backlog}" source_mode refs_lint_dir f st states repo_slug
    case "$scope" in
        open) states="backlog staged in-progress review" ;;
        *) states="backlog" ;;
    esac
    source_mode=$(_kanban_effective_source "") || source_mode=files
    if [ "$source_mode" = refs ]; then
        refs_lint_dir=$(mktemp -d "${TMPDIR:-/tmp}/swarm-lint-refs.XXXXXX") || return 0
        _refs_sync_or_warn
        for st in $states; do
            mkdir -p "$refs_lint_dir/$st"
            _refs_materialize "$st" "$refs_lint_dir/$st"
            for f in "$refs_lint_dir/$st"/*.md; do
                [ -e "$f" ] || continue
                _ss_card_line "$f" "$out"
            done
        done
        rm -rf "$refs_lint_dir"
    elif [ "$source_mode" = issues ] && command -v gh >/dev/null 2>&1; then
        repo_slug=$(_kanban_issues_repo 2>/dev/null) || repo_slug=""
        [ -n "$repo_slug" ] || return 0
        # an open Issue is a card that is not done; `backlog` narrows to state:backlog
        if [ "$scope" = open ]; then
            set -- ""
        else
            set -- "state:backlog"
        fi
        _issues_rest_list "$repo_slug" open "$1" 500 \
            '([.labels[].name | select(startswith("id:")) | ltrimstr("id:")][0] // "") as $id | select($id != "") | $id + " " + (([.labels[].name | select(startswith("epic:")) | ltrimstr("epic:")][0] // "-") | split(" ")[0] | if . == "" then "-" else . end) + " " + ([.labels[].name | select(startswith("depends:")) | ltrimstr("depends:")] | join(" "))' \
            > "$out" || return $?   # stderr stays visible: a strict read that hit its cap says why
    else
        for st in $states; do
            for f in "$root/kanban/$st"/*.md; do
                [ -e "$f" ] || continue
                _ss_card_line "$f" "$out"
            done
        done
    fi
    return 0
}

case "$cmd" in
# next: 1. cap = the effective agent cap (agent-cap.sh: swarm.maxAgents, default 3, or a lower unexpired override). 2. API backpressure: check-api-throttle.sh over --transcript / $MAXINE_AGENTS_TRANSCRIPT; its
# advisory firing drops the cap to swarm.throttledMaxAgents (default 1); the shipped probe IS the sensor. 3. Machine load:
# swarm.loadThreshold (default 0 = off) is a per-core factor: 1-min loadavg > ncpu*threshold means no new spawns this tick
# ("# hold: load"). 4. budget = cap - the larger of the active lanes (swarm-lane.sh active) and the live subagents of every kind in
# the spawn ledger (agent-cap.sh live=); <= 0 => "# hold: at-cap". 5. Candidates from
# `claim-card.sh ready` IN ORDER (rarest-first is preserved): skip undeclared touch-sets ("# undeclared: <id>"); skip any card whose set
# overlaps an ACTIVE lane's stored set or an already-picked candidate's ("# conflict: <id> <other>"). An active lane with an EMPTY stored
# set, one holding only swarm.overlapExempt entries (`swarm-touchset.sh nonexempt` exits 1), or one whose stored touches hold an escape
# (`\"`/`\\`) counts as undeclared and conflicts with every candidate; an exempt-only CANDIDATE is admitted only when no lane is active
# and nothing else is picked this tick, and once picked it blocks the rest; pick up to budget. With --only, the ready list keeps
# only the cards the items list or whose epic they name (the open cards' epics, read as `cards` reads them) before any of
# this, so a card outside the run neither takes the budget nor conflicts; a failed epic read keeps the listed ids and says so
# in one `# scope:` line.
next)
    cap=$(_ss_knob swarm.maxAgents 3)
    throttled_cap=$(_ss_knob swarm.throttledMaxAgents 1)
    load_threshold=$(_ss_knob swarm.loadThreshold 0)
    acap_line=$("$_ss_dir/agent-cap.sh" show 2>/dev/null)
    acap=$(printf '%s' "$acap_line" | sed -n 's/^agent-cap: cap=\([0-9][0-9]*\) .*/\1/p')
    live=$(printf '%s' "$acap_line" | sed -n 's/^agent-cap: cap=[0-9]* .* live=\([0-9][0-9]*\)$/\1/p')
    case "$live" in ''|*[!0-9]*) live=0 ;; esac
    case "$acap" in ''|*[!0-9]*) ;; *) [ "$acap" -lt "$cap" ] && cap="$acap" ;; esac

    throttle=0
    if [ -n "$transcript" ] && [ -f "$_ss_dir/check-api-throttle.sh" ]; then
        advisory=$(LOOP_TELEMETRY_LOG="${LOOP_TELEMETRY_LOG:-}" /bin/bash "$_ss_dir/check-api-throttle.sh" --transcript "$transcript" --minutes "$(devloop_config probes.apiThrottleMinutes 15)" 2>/dev/null)
        if [ -n "$advisory" ]; then
            throttle=1
            [ "$throttled_cap" -lt "$cap" ] && cap="$throttled_cap"
        fi
    fi

    load_state=ok
    if [ "$load_threshold" -gt 0 ]; then
        load1=$(uptime 2>/dev/null | sed -n 's/.*load average[s]*: *\([0-9][0-9.]*\).*/\1/p' | cut -d. -f1)
        case "$load1" in ''|*[!0-9]*) load1=0 ;; esac
        ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
        case "$ncpu" in ''|*[!0-9]*) ncpu=1 ;; esac
        if [ "$load1" -gt $((ncpu * load_threshold)) ]; then
            load_state=high
        fi
    fi

    active_lines=$("$_ss_dir/swarm-lane.sh" active 2>/dev/null)
    active=0
    [ -n "$active_lines" ] && active=$(printf '%s\n' "$active_lines" | grep -c .)

    work=$(mktemp -d "${TMPDIR:-/tmp}/swarm-sched.XXXXXX") || exit 0
    trap 'rm -rf "$work"' EXIT

    # Active lanes' touch-sets (stored csv in the journal).
    n=0
    if [ -n "$active_lines" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            n=$((n + 1))
            traw=$(printf '%s' "$line" | LC_ALL=C sed -En 's/.*"touches":"(([^"\\]|\\.)*)".*/\1/p')
            # An escaped value (\" or \\) fails CLOSED: an empty set is undeclared,
            # which conflicts with everything.
            case "$traw" in *\\*) traw="" ;; esac
            printf '%s' "$traw" | tr ',' '\n' | grep -v '^$' > "$work/active-$n.set"
            printf '%s' "$line" | LC_ALL=C sed -n 's/.*"card":"\([^"]*\)".*/\1/p' > "$work/active-$n.card"
        done <<EOF
$active_lines
EOF
    fi
    active_n="$n"

    if [ "$load_state" = "high" ]; then
        echo "# hold: load (1m loadavg over ncpu*${load_threshold})"
        echo "# cap=$cap active=$active throttle=$throttle load=$load_state picked=0 live=$live"
        exit 0
    fi
    used="$active"; [ "$live" -gt "$used" ] && used="$live"
    budget=$((cap - used))
    if [ "$budget" -le 0 ]; then
        echo "# hold: at-cap"
        echo "# cap=$cap active=$active throttle=$throttle load=$load_state picked=0 live=$live"
        exit 0
    fi

    ready=$(cd "$root" && "$_ss_dir/claim-card.sh" ready 2>/dev/null)
    if [ -n "$has_only" ] && [ -n "$ready" ]; then
        : > "$work/cards"
        case " $only" in
            *" epic:"*)
                if ! _ss_backlog_cards "$work/cards" open 2>/dev/null; then
                    : > "$work/cards"
                    echo "# scope: the card epics could not be read; only the ids --only lists count"
                fi ;;
        esac
        ready=$(devloop_pull_mode_in_scope "$only" "$ready" "$(cat "$work/cards")" | tr ' ' '\n')
    fi
    picked=0
    pick_n=0
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        [ "$picked" -ge "$budget" ] && break
        if ! (cd "$root" && "$_ss_dir/swarm-touchset.sh" extract "$id") > "$work/cand.set" 2>/dev/null; then
            echo "# undeclared: $id (no touch-set -- decompose: follow the plugin's commands/plan.md by path)"
            continue
        fi
        [ -s "$work/cand.set" ] || { echo "# undeclared: $id (no touch-set -- decompose: follow the plugin's commands/plan.md by path)"; continue; }
        # An exempt-only candidate is the same blind spot from the
        # other side: overlap skips its entries, so it runs only alone.
        cand_ne=yes
        (cd "$root" && "$_ss_dir/swarm-touchset.sh" nonexempt "$work/cand.set") >/dev/null 2>&1 || cand_ne=no
        conflict=""
        i=1
        while [ "$i" -le "$active_n" ]; do
            # An active lane with an EMPTY touch-set is undeclared: it conflicts
            # with everything (fail closed) -- overlap on an empty file
            # would report "disjoint". So is an exempt-only set:
            # overlap skips exempt entries.
            if [ "$cand_ne" = no ] || [ ! -s "$work/active-$i.set" ] \
                || ! (cd "$root" && "$_ss_dir/swarm-touchset.sh" nonexempt "$work/active-$i.set") >/dev/null 2>&1 \
                || ! (cd "$root" && "$_ss_dir/swarm-touchset.sh" overlap "$work/cand.set" "$work/active-$i.set") >/dev/null 2>&1; then
                conflict=$(cat "$work/active-$i.card" 2>/dev/null)
                break
            fi
            i=$((i + 1))
        done
        if [ -z "$conflict" ]; then
            i=1
            while [ "$i" -le "$pick_n" ]; do
                if [ "$cand_ne" = no ] || [ "$(cat "$work/pick-$i.ne")" = no ] \
                    || ! (cd "$root" && "$_ss_dir/swarm-touchset.sh" overlap "$work/cand.set" "$work/pick-$i.set") >/dev/null 2>&1; then
                    conflict=$(cat "$work/pick-$i.card")
                    break
                fi
                i=$((i + 1))
            done
        fi
        if [ -n "$conflict" ]; then
            echo "# conflict: $id $conflict"
            continue
        fi
        pick_n=$((pick_n + 1))
        cp "$work/cand.set" "$work/pick-$pick_n.set"
        printf '%s' "$id" > "$work/pick-$pick_n.card"
        printf '%s' "$cand_ne" > "$work/pick-$pick_n.ne"
        echo "spawn $id"
        picked=$((picked + 1))
    done <<EOF
$ready
EOF
    echo "# cap=$cap active=$active throttle=$throttle load=$load_state picked=$picked live=$live"
    exit 0
    ;;
lint)
    # Edges over the open backlog's cards.
    tmpf=$(mktemp "${TMPDIR:-/tmp}/swarm-lint.XXXXXX") || exit 0
    trap 'rm -f "$tmpf"' EXIT
    _ss_backlog_cards "$tmpf" || { echo "lint: backlog read failed -- not an empty backlog" >&2; exit 3; }
    [ -s "$tmpf" ] || { echo "lint: empty backlog -- nothing to validate"; exit 0; }
    awk '
        {
            id = $1
            ids[id] = 1
            for (i = 3; i <= NF; i++) deps[id] = deps[id] " " $i
        }
        END {
            # Edge bookkeeping AFTER the read so forward references
            # resolve, and dangling deps (a target that is not a listed
            # backlog card -- fine when already done, readiness handles
            # it) warn WITHOUT entering the toposort (they would fake a
            # cycle otherwise).
            for (id in ids) {
                n = split(deps[id], d, " ")
                for (j = 1; j <= n; j++) {
                    if (d[j] == "") continue
                    if (d[j] in ids) { indeg[id]++; rev[d[j]] = rev[d[j]] " " id }
                    else warn[id " -> " d[j]] = 1
                }
            }
            for (w in warn) printf "warn: dangling depends_on %s (fine if already done)\n", w
            for (id in ids) if (indeg[id] == 0) q[++qt] = id
            processed = 0
            while (qh < qt) {
                cur = q[++qh]; processed++
                m = split(rev[cur], r, " ")
                for (j = 1; j <= m; j++) if (r[j] != "") { indeg[r[j]]--; if (indeg[r[j]] == 0) q[++qt] = r[j] }
            }
            total = 0; for (id in ids) total++
            if (processed < total) {
                printf "CYCLE: depends_on graph has a cycle among:"
                for (id in ids) if (indeg[id] > 0) printf " %s", id
                print ""
                exit 1
            }
            printf "lint: %d card(s), DAG acyclic\n", total
        }' "$tmpf"
    exit $?
    ;;
cards)
    # the open cards stacks reads, one "<id> <epic> [<dep> ...]" line each (stack-pr.sh
    # re-checks a card's own deps against this)
    tmpf=$(mktemp "${TMPDIR:-/tmp}/swarm-cards.XXXXXX") || exit 0
    trap 'rm -f "$tmpf"' EXIT
    _ss_backlog_cards "$tmpf" open || { echo "cards: backlog read failed -- not an empty backlog" >&2; exit 3; }
    cat "$tmpf"
    exit 0
    ;;
# stacks: reads the id, epic and depends_on of every card that is not done (backlog, staged, in progress, in review) and prints
# stack-order.sh's `stack` / `single` / `waits` lines (prs.stacking unless --mode); exit 1 on a cycle. Advisory: a dep on a done card,
# or on one past the Issues list limit (500), is treated as merged and gets no `waits` line; a caller that acts on the plan checks each
# dep's state itself.
stacks)
    tmpf=$(mktemp "${TMPDIR:-/tmp}/swarm-stacks.XXXXXX") || exit 0
    trap 'rm -f "$tmpf"' EXIT
    _ss_backlog_cards "$tmpf" open || { echo "stacks: backlog read failed -- not an empty backlog" >&2; exit 3; }
    [ -s "$tmpf" ] || { echo "stacks: no open cards -- nothing to plan"; exit 0; }
    if [ -n "$stack_mode" ]; then
        (cd "$root" && "$_ss_dir/stack-order.sh" --mode "$stack_mode" --file "$tmpf")
    else
        (cd "$root" && "$_ss_dir/stack-order.sh" --file "$tmpf")
    fi
    exit $?
    ;;
*)
    die "unknown command '${cmd:-}' (want next|lint|stacks|cards)"
    ;;
esac
