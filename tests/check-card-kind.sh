#!/bin/bash
# tests/check-card-kind.sh -- selftest for the card kind (kanban-lib.sh card_kind / card_kind_from,
# kanban-issues-lib.sh's kind:<k> label): the recorded kind wins, a Type line or legacy label or id
# prefix yields a kind tagged `derived`, and a card with no evidence is `unclassified`, never guessed.
# bash-3.2-safe; no `set -e` (checks run commands that are supposed to fail).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
export CLAUDE_PLUGIN_ROOT="$repo_root/plugins/maxine-agents"
export KANBAN_LIB="$repo_root/plugins/maxine-agents/scripts/kanban-lib.sh"
export KANBAN_ISSUES_LIB="$repo_root/plugins/maxine-agents/scripts/kanban-issues-lib.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-card-kind.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
check() { # <name> <want> <got>
    if [ "$2" = "$3" ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1: want '$2', got '$3'" >&2; fi
}
call() { /bin/bash -c '. "$KANBAN_LIB" && . "$KANBAN_ISSUES_LIB" && "$@"' _ "$@" 2>/dev/null; }

check "kind-label-wins over a Type line" "docs" "$(call card_kind_from "kind:docs,state:backlog" '**Type:** bug' LOOP1)"
check "kind-label-wins over the prefix" "decision" "$(call card_kind_from "kind:decision" "" FIX9)"
check "type-line-derived: bug -> fix, tagged" "fix derived" "$(call card_kind_from "state:backlog" '**Type:** bug (x) · **Risk:** M' LOOP1)"
check "type-line-derived: test -> harness" "harness derived" "$(call card_kind_from "" 'Type: test' LOOP1)"
check "type-line-derived: refactor -> chore" "chore derived" "$(call card_kind_from "" '**Type:** refactor' LOOP1)"
check "type-line-derived: doc -> docs" "docs derived" "$(call card_kind_from "" '**Type:** doc' LOOP1)"
check "type-line-derived: prevention -> harness" "harness derived" "$(call card_kind_from "" '**Type:** prevention' LOOP1)"
check "legacy label derives" "fix derived" "$(call card_kind_from "bug,state:done" "no type here" LOOP1)"
check "the generic FIX prefix is not a kind" "unclassified" "$(call card_kind_from "" "" FIX12)"
check "BUG-<n> prefix derives" "fix derived" "$(call card_kind_from "" "" BUG12)"
check "BUGLE is not a BUG prefix" "unclassified" "$(call card_kind_from "" "" BUGLE1)"
check "card_kind_valid refuses two words" "no" "$(call card_kind_valid "fix harness" && echo yes || echo no)"
check "card_kind_valid accepts one word" "yes" "$(call card_kind_valid harness && echo yes || echo no)"
glob="$tmp/glob"; mkdir -p "$glob"; : > "$glob/fix"
check "a * label is not pathname-expanded" "unclassified" "$(cd "$glob" && call card_kind_from '*' "" LOOP1)"
check "a spaced label stays whole" "unclassified" "$(call card_kind_from "not a bug" "" LOOP1)"
check "unclassified-not-guessed" "unclassified" "$(call card_kind_from "state:backlog,epic:x" "a body with no type" LOOP1)"
check "an unknown Type word is not guessed" "unclassified" "$(call card_kind_from "" '**Type:** quasar' LOOP1)"
check "an invalid kind label is ignored" "unclassified" "$(call card_kind_from "kind:bogus" "" LOOP1)"

# files backend: the recorded front-matter kind, then derivation from the card text
root="$tmp/repo"
mkdir -p "$root/kanban/backlog" "$root/.claude"
git init -q "$root"
printf -- '---\nid: LOOP1\nkind: harness\n---\n\n# t\n**Type:** bug\n' > "$root/kanban/backlog/LOOP1-a.md"
printf -- '---\nid: LOOP2\n---\n\n# t\n**Type:** bug\n' > "$root/kanban/backlog/LOOP2-b.md"
printf -- '---\nid: LOOP3\n---\n\n# t\nno type\n' > "$root/kanban/backlog/LOOP3-c.md"
check "files card: recorded kind: bare" "harness" "$(KANBAN_ROOT="$root" call card_kind LOOP1)"
check "files card: Type line derived" "fix derived" "$(KANBAN_ROOT="$root" call card_kind LOOP2)"
check "files card: no evidence unclassified" "unclassified" "$(KANBAN_ROOT="$root" call card_kind LOOP3)"

# issues backend: the kind front-matter field becomes a kind:<k> label
printf -- '---\nid: LOOP4\nepic: e\nkind: feature\n---\n\n# t\n' > "$tmp/c4.md"
labels=$(KANBAN_ROOT="$root" call _issues_labels_for "$tmp/c4.md" backlog)
case "$labels" in
    (*"kind:feature"*) check "issues labels carry kind:<k>" ok ok ;;
    (*) check "issues labels carry kind:<k>" ok "$labels" ;;
esac

# re-staging: a card with no kind: leaves the Issue's kind label; a changed kind swaps it
stub='
_kanban_issues_repo() { echo o/r; }
_issues_number_for_id() { echo 7; }
_issues_ensure_labels() { :; }
devloop_access_lock() { :; }
_issues_rest_view() { case "$3" in (*title*) echo t ;; (*) echo "id:LOOP4,state:backlog,epic:e,kind:fix" ;; esac; }
gh() { echo "$*" >> "$GHLOG"; }
'
printf -- '---\nid: LOOP4\nepic: e\n---\n\n# t\n' > "$tmp/nokind.md"
printf -- '---\nid: LOOP4\nepic: e\nkind: docs\n---\n\n# t\n' > "$tmp/newkind.md"
export GHLOG="$tmp/gh.log"
: > "$GHLOG"
KANBAN_ROOT="$root" /bin/bash -c ". \"\$KANBAN_LIB\" && . \"\$KANBAN_ISSUES_LIB\" && $stub issues_upsert_card \"$tmp/nokind.md\" backlog" >/dev/null 2>&1
case "$(cat "$GHLOG")" in (*"--remove-label kind:fix"*) check "no-kind re-stage keeps the kind label" keep removed ;; (*) check "no-kind re-stage keeps the kind label" keep keep ;; esac
: > "$GHLOG"
KANBAN_ROOT="$root" /bin/bash -c ". \"\$KANBAN_LIB\" && . \"\$KANBAN_ISSUES_LIB\" && $stub issues_upsert_card \"$tmp/newkind.md\" backlog" >/dev/null 2>&1
case "$(cat "$GHLOG")" in (*"--remove-label kind:fix"*) check "a changed kind removes the old label" removed removed ;; (*) check "a changed kind removes the old label" removed "$(cat "$GHLOG")" ;; esac

if [ "$fail" -eq 0 ]; then echo "check-card-kind: ok (all checks passed)"; exit 0; fi
echo "check-card-kind: $fail check(s) failed" >&2
exit 1
