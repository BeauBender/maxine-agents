#!/bin/bash
# tests/check-pr-advice.sh -- selftest for plugins/maxine-agents/scripts/pr-advice.sh: one line of advice when a pull
# request changes more lines than prs.adviseLines and its text has no "Size:" line (rows at 999, 1000 and 1001 lines), and
# one when it closes tickets that do not name each other. It never refuses: every row also checks for exit 0.
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
advice="$plugin_root/scripts/pr-advice.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-pr-advice-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}

make_fake_gh "$tmp/bin" "$tmp/state" >/dev/null
work="$tmp/work"
git init -q -b main "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Advice Test"
git -C "$work" remote add origin "https://github.com/fake/fake.git"
mkdir -p "$work/.claude"
printf '{"enabled":true}' > "$work/.claude/maxine-agents.json"
git -C "$work" add -A && git -C "$work" commit -q -m init
git -C "$work" update-ref refs/remotes/origin/main HEAD

# eq <label> <want> <text of the pull request, printf escapes> [script args] -- stdout and stderr are the want, and exit 0
eq() {
    local label="$1" want="$2" out rc
    printf "$3" > "$tmp/text.md"
    shift 3
    out=$(cd "$work" && FAKE_GH_STATE_DIR="$tmp/state" PATH="$tmp/bin:$PATH" "$advice" "$tmp/text.md" "$@" 2>&1); rc=$?
    [ "$rc" -eq 0 ] && [ "$out" = "$want" ] && report "$label" 0 || report "$label (expected rc=0 [$want], got rc=$rc [$out])" 1
}
size() { printf 'size: this pull request changes %s lines, over the limit of %s (prs.adviseLines): split it, or say why it is one change on a line that starts with "Size:"' "$1" "$2"; }
branch_of() { # branch_of <n> -- a branch that changes n lines
    git -C "$work" checkout -q -B "lines-$1" main
    awk -v n="$1" 'BEGIN { for (i = 1; i <= n; i++) print i }' > "$work/big.txt"
    git -C "$work" add big.txt && git -C "$work" commit -q -m "$1 lines"
}

branch_of 999
eq "999 changed lines: no advice" "" 'Summary\n'
branch_of 1000
eq "1000 changed lines: no advice" "" 'Summary\n'
branch_of 1001
eq "1001 changed lines: one line that names the number" "$(size 1001 1000)" 'Summary\n'
eq "a line that starts with Size: answers it" "" 'Summary\nSize: one generated table\n'
eq "Size: in the middle of a line does not" "$(size 1001 1000)" 'About the Size: large\n'
MAXINE_AGENTS_PRS_ADVISELINES=0; export MAXINE_AGENTS_PRS_ADVISELINES
eq "the limit 0 switches it off" "" 'Summary\n'
MAXINE_AGENTS_PRS_ADVISELINES=500
eq "the limit is a setting" "$(size 1001 500)" 'Summary\n'
MAXINE_AGENTS_PRS_ADVISELINES=many
eq "a limit that is no number is the default" "$(size 1001 1000)" 'Summary\n'
unset MAXINE_AGENTS_PRS_ADVISELINES
git -C "$work" checkout -q -b child
echo more >> "$work/big.txt"; git -C "$work" commit -q -am "one line more"
eq "--base counts a stacked change from its parent" "" 'Summary\n' --base lines-1001

git -C "$work" checkout -q main
# ticket <n> <labels, comma-separated> <body>
ticket() {
    jq -n --arg b "$3" --arg l "$2" '{title: "t", body: $b, state: "open", labels: ($l | split(","))}' > "$tmp/state/issues/$1.json"
}
apart() { printf 'tickets: this pull request closes %s, and %s neither names another of them nor is named by one: one pull request per ticket, or say in the ticket why they belong together' "$1" "$2"; }
ticket 12 "id:AB12" "on its own"
ticket 13 "id:AB13" "see #123 and AB124"
ticket 14 "id:AB14" "goes with
#12"
ticket 15 "id:AB15" "goes with AB12."
ticket 16 "id:AB16,depends:AB12" "x"
eq "one ticket: no advice" "" 'Closes #12\n'
grep -q 'issues/12' "$tmp/state/calls.log" 2>/dev/null && report "one ticket is not read" 1 || report "one ticket is not read" 0
eq "two tickets, neither names the other" "$(apart '#12 #13' '#12')" 'Closes #12\nfixes: #13\n'
eq "the same ticket twice is one" "" 'Closes #12, resolves #12\n'
eq "a mention closes nothing" "" 'Closes #12, see #13\n'
eq "one names the other by number" "" 'Closes #12\nCloses #14\n'
eq "one names the other by card id" "" 'Closes #12\nCloses #15\n'
eq "one depends on the other by its label" "" 'Closes #12\nCloses #16\n'
eq "three tickets: the one that stands apart is named" "$(apart '#12 #14 #13' '#13')" 'Closes #12\nCloses #14\nCloses #13\n'
out=$(cd "$work" && printf 'Closes #12\nCloses #999\n' > "$tmp/text.md" && FAKE_GH_STATE_DIR="$tmp/state" PATH="$tmp/bin:$PATH" "$advice" "$tmp/text.md" 2>/dev/null); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "a ticket that cannot be read gives no advice, exit 0" 0 || report "a ticket that cannot be read gives no advice, exit 0 (rc=$rc [$out])" 1
(cd "$work" && "$advice" "$tmp/no-such-file") >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && report "no text file: exit 0" 0 || report "no text file: exit 0 (rc=$rc)" 1
grep -Eq '^(pr|issue|label) |(DELETE|PATCH|POST)|graphql' "$tmp/state/calls.log" && report "reads one ticket at a time over REST, changes nothing" 1 \
    || report "reads one ticket at a time over REST, changes nothing" 0
mkdir -p "$tmp/no-repo" "$tmp/no-gh"; printf '#!/bin/bash\nexit 1\n' > "$tmp/no-gh/gh"; chmod +x "$tmp/no-gh/gh"
out=$(cd "$tmp/no-repo" && printf 'Closes #12\nCloses #13\n' > "$tmp/text.md" && MAXINE_AGENTS_PRS_ADVISELINES=0 GIT_CEILING_DIRECTORIES="$tmp" \
    PATH="$tmp/no-gh:$PATH" "$advice" "$tmp/text.md" 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$out" = "pr-advice.sh: the repository cannot be resolved -- no advice on the tickets" ] \
    && report "a repository that cannot be resolved: one line on stderr, exit 0" 0 || report "a repository that cannot be resolved: one line on stderr, exit 0 (rc=$rc [$out])" 1
# check-pre-pr.sh takes a stacked parent as the base only when the command says the word once, its comments included
n=$(awk '/^ *```/ { if (inside && block ~ /--body-file/) printf "%s", block; inside = !inside; block = ""; next } inside { block = block $0 "\n" }' \
    "$plugin_root/commands/pre-pr.md" | grep -oE '(^|[^A-Za-z0-9_-])create([^A-Za-z0-9_-]|$)' | grep -c .)
[ "$n" -eq 1 ] && report "the pre-PR step's creation block says the word create once" 0 || report "the pre-PR step's creation block says the word create once (got $n)" 1
grep -q 'scripts/pr-advice.sh" ' "$plugin_root/commands/pre-pr.md" && report "the pre-PR step runs it" 0 || report "the pre-PR step runs it" 1

if [ "$fail" -eq 0 ]; then echo "check-pr-advice: ok (all checks passed)"; exit 0; fi
echo "check-pr-advice: $fail check(s) failed" >&2
exit 1
