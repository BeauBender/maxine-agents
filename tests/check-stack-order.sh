#!/bin/bash
# tests/check-stack-order.sh -- selftest for plugins/maxine-agents/scripts/stack-order.sh
# and swarm-scheduler.sh `stacks` (LOOP202, part of LOOP149):
#   1. a linear chain in one epic is one stack;
#   2. a fork continues with its first child by id, the others wait for the parent;
#   3. a diamond's join waits for both sides;
#   4. auto ignores cross-epic and no-epic edges, always counts them, off counts none;
#   5. a dep that is not an open card (already merged) is ignored;
#   6. a cycle exits 1 and names its cards; a duplicate card and a bad mode exit 2;
#   7. with no --mode the knob prs.stacking decides;
#   8. swarm-scheduler.sh stacks reads the files backlog (id, epic, depends_on), lint
#      reads no epic as a dep, and a flag missing its value exits 2 instead of looping;
#   8b. stacks reads every open card (an in-progress parent stacks), not done ones;
#   9. the Issues reader (a fake gh applying the real --jq filter): an epic label's first
#      word only, and an Issue with no id: label is skipped.
# bash-3.2-safe; deliberately no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
so="$plugin_root/scripts/stack-order.sh"
sched="$plugin_root/scripts/swarm-scheduler.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-stack-order-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_eq() { # <label> <want> <got>
    if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (want [$(printf '%s' "$2" | tr '\n' '|')] got [$(printf '%s' "$3" | tr '\n' '|')])" 1; fi
}
plan() { # <mode> <input lines...> -> stdout of stack-order.sh; rc in $prc
    local mode="$1"; shift
    pout=$(printf '%s\n' "$@" | (cd "$tmp" && "$so" --mode "$mode") 2>&1); prc=$?
}
nl='
'

# 1. linear chain
plan auto "A e1" "B e1 A" "C e1 B"
check_eq "linear chain in one epic is one stack" "stack A B C" "$pout"

# 2. fork: B and D both depend on A; B (first by id) continues, D waits
plan auto "A e1" "B e1 A" "D e1 A"
check_eq "a fork continues with its first child; the other waits" "stack A B${nl}single D${nl}waits D A" "$pout"

# 3. diamond: D depends on B and C, both on A
plan auto "A e1" "B e1 A" "C e1 A" "D e1 B C"
check_eq "a diamond's join waits for both sides" "stack A B${nl}single C${nl}single D${nl}waits C A${nl}waits D B C" "$pout"

# 4. epics
plan auto "A e1" "B e2 A" "C - A"
check_eq "auto: cross-epic and no-epic edges are not stacked" "single A${nl}single B${nl}single C" "$pout"
plan always "A e1" "B e2 A"
check_eq "always: a cross-epic edge stacks" "stack A B" "$pout"
plan off "A e1" "B e1 A"
check_eq "off: every card is its own PR" "single A${nl}single B" "$pout"

# 5. a dep that is not an open card is taken as merged
plan auto "A e1 DONE7" "B e1 A DONE8"
check_eq "a merged (absent) dep is ignored" "stack A B" "$pout"

# 6. errors
plan auto "A e1 C" "B e1 A" "C e1 B" "D e1"
check_eq "a cycle exits 1" "1" "$prc"
case "$pout" in *"CYCLE"*"A B C"*) report "the cycle names its cards" 0 ;; *) report "the cycle names its cards (got [$pout])" 1 ;; esac
case "$pout" in *" D"*) report "a card outside the cycle is not named (got [$pout])" 1 ;; *) report "a card outside the cycle is not named" 0 ;; esac
plan auto "A e1 A" "B e1"
check_eq "a self-dependency is a cycle (exit 1), as lint says" "1" "$prc"
case "$pout" in *"CYCLE"*" A"*) report "the self-cycle names its card" 0 ;; *) report "the self-cycle names its card (got [$pout])" 1 ;; esac
plan off "A e1 A"
check_eq "off counts no edge, so a self-dependency is single" "single A" "$pout"
plan auto "  # an indented comment" "A e1"
check_eq "an indented comment line is skipped" "single A" "$pout"
plan auto "A e1" "A e1"
check_eq "a duplicate card exits 2" "2" "$prc"
plan sideways "A e1"
check_eq "a bad mode exits 2" "2" "$prc"
help=$("$so" --help)
case "$help" in *"Read-only, no network, bash 3.2."*) report "--help prints the whole header" 0 ;; *) report "--help prints the whole header (got [$help])" 1 ;; esac
# order does not depend on input order
pout1=$(printf 'C e1 B\nB e1 A\nA e1\n' | "$so" --mode auto)
check_eq "input order does not change the plan" "stack A B C" "$pout1"

# 7. the knob decides when --mode is absent
k="$tmp/knob"
make_fixture_repo "$k" '{"enabled": true, "prs": {"stacking": "off"}}'
out=$(printf 'A e1\nB e1 A\n' | (cd "$k" && "$so") 2>&1)
check_eq "prs.stacking off from the repo config" "single A${nl}single B" "$out"
make_fixture_repo "$tmp/knob2" '{"enabled": true}'
out=$(printf 'A e1\nB e1 A\n' | (cd "$tmp/knob2" && "$so") 2>&1)
check_eq "prs.stacking defaults to auto" "stack A B" "$out"

# 8. swarm-scheduler.sh stacks over a files backlog
w="$tmp/work"
make_fixture_repo "$w" '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"]}'
mkdir -p "$w/kanban/backlog"
mk() { # <id> <epic> <deps csv>
    printf -- '---\nid: %s\nepic: %s\ndepends_on: [%s]\ngate: ""\nrequires: []\n---\n# %s -- fixture\n' "$1" "$2" "$3" "$1" > "$w/kanban/backlog/$1-x.md"
}
mk FIX1 alpha ""
mk FIX2 alpha "FIX1"
mk FIX3 beta "FIX1"
out=$(cd "$w" && "$sched" stacks 2>&1); rc=$?
check_eq "stacks exits 0" "0" "$rc"
check_eq "stacks plans the backlog by epic" "stack FIX1 FIX2${nl}single FIX3" "$out"
out=$(cd "$w" && "$sched" stacks --mode always 2>&1)
check_eq "stacks --mode always" "stack FIX1 FIX2${nl}single FIX3${nl}waits FIX3 FIX1" "$out"
# a flag with its value missing fails fast (it used to spin forever: shift 2 on one arg)
out=$(cd "$w" && "$sched" stacks --mode 2>&1); rc=$?
check_eq "stacks --mode with no value exits 2" "2" "$rc"
out=$(cd "$w" && "$sched" lint --transcript 2>&1); rc=$?
check_eq "--transcript with no value exits 2" "2" "$rc"
out=$(cd "$w" && "$sched" lint 2>&1); rc=$?
check_eq "lint still reads the same backlog (epic column skipped)" "0" "$rc"
case "$out" in *"3 card(s), DAG acyclic"*) report "lint counts the cards" 0 ;; *) report "lint counts the cards (got [$out])" 1 ;; esac
# the epic column must not be read as a dep: alpha/beta are not card ids, so a misread warns
case "$out" in *"warn:"*) report "lint reads no epic as a dep (got [$out])" 1 ;; *) report "lint reads no epic as a dep" 0 ;; esac

# 8b. stacks reads every open card: a parent already in progress is still a stack parent
#     (not a dep taken as merged), and a done card is not read
mkdir -p "$w/kanban/in-progress" "$w/kanban/done"
printf -- '---\nid: FIX4\nepic: gamma\ndepends_on: []\n---\n# FIX4\n' > "$w/kanban/in-progress/FIX4-x.md"
printf -- '---\nid: FIX9\nepic: gamma\ndepends_on: []\n---\n# FIX9\n' > "$w/kanban/done/FIX9-x.md"
mk FIX5 gamma "FIX4"
mk FIX6 gamma "FIX9"
out=$(cd "$w" && "$sched" stacks 2>&1)
check_eq "an in-progress parent stacks; a done dep is merged" "stack FIX1 FIX2${nl}single FIX3${nl}stack FIX4 FIX5${nl}single FIX6" "$out"

# 8c. swarm-scheduler.sh cards lists the open cards stacks reads (stack-pr.sh re-checks deps with it)
out=$(cd "$w" && "$sched" cards 2>&1)
case "$out" in *"FIX4 gamma "*) report "cards lists an in-progress card" 0 ;; *) report "cards lists an in-progress card (got [$out])" 1 ;; esac
printf '%s\n' "$out" | grep -q '^FIX9 ' && report "cards does not list a done card (got [$out])" 1 || report "cards does not list a done card" 0
case "$out" in *"FIX5 gamma FIX4"*) report "cards carries each card's deps" 0 ;; *) report "cards carries deps (got [$out])" 1 ;; esac

# 9. the Issues reader, through a fake gh that answers REST only (a cloud session refuses GraphQL)
#    and applies the real --jq filter
if command -v jq >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$script_dir/lib/fake-gh-rest.sh"
    iw="$tmp/iwork"
    make_fixture_repo "$iw" '{"enabled": true, "kanban": {"source": "issues", "repo": "o/r"}, "cardPrefixes": ["FIX"]}'
    make_fake_gh_rest "$tmp/bin"
    cat > "$tmp/issues.json" <<'JSON'
[{"number":1,"state":"open","labels":[{"name":"id:FIX1"},{"name":"epic:alpha"},{"name":"state:backlog"}]},
 {"number":2,"state":"open","labels":[{"name":"id:FIX2"},{"name":"epic:alpha extra"},{"name":"depends:FIX1"}]},
 {"number":3,"state":"open","labels":[{"name":"epic:alpha"},{"name":"depends:FIX1"}]},
 {"number":4,"state":"open","labels":[{"name":"id:FIX3"},{"name":"depends:FIX1"}]}]
JSON
    export FAKE_GH_LOG="$tmp/gh.log"; : > "$FAKE_GH_LOG"
    out=$(cd "$iw" && PATH="$tmp/bin:$PATH" FAKE_GH_JSON="$tmp/issues.json" "$sched" stacks 2>&1)
    case "$(cat "$FAKE_GH_LOG")" in
        *"state%3Abacklog"*) report "issues: stacks lists every open Issue, not only state:backlog (got [$(cat "$FAKE_GH_LOG")])" 1 ;;
        *"issues?state=open"*) report "issues: stacks lists every open Issue, not only state:backlog" 0 ;;
        *) report "issues: stacks read the open Issues over REST (got [$(cat "$FAKE_GH_LOG")])" 1 ;;
    esac
    : > "$FAKE_GH_LOG"
    check_eq "issues: one-word epics, an Issue without id: skipped, no-epic card single" "stack FIX1 FIX2${nl}single FIX3" "$out"
    out=$(cd "$iw" && PATH="$tmp/bin:$PATH" FAKE_GH_JSON="$tmp/issues.json" "$sched" lint 2>&1); rc=$?
    case "$(cat "$FAKE_GH_LOG")" in
        *"labels=state%3Abacklog"*) report "issues: lint keeps the state:backlog filter" 0 ;;
        *) report "issues: lint keeps the state:backlog filter (got [$(cat "$FAKE_GH_LOG")])" 1 ;;
    esac
    check_eq "issues: lint exits 0" "0" "$rc"
    case "$out" in *"warn:"*|*"CYCLE"*) report "issues: lint reads no epic word as a dep (got [$out])" 1 ;; *) report "issues: lint reads no epic word as a dep" 0 ;; esac
else
    report "issues reader (skipped: no jq on PATH)" 0
fi

if [ "$fail" -eq 0 ]; then
    echo "check-stack-order: ok"
    exit 0
fi
echo "check-stack-order: $fail check(s) FAILED" >&2
exit 1
