#!/bin/bash
# tests/check-stack-pr.sh -- selftest for plugins/maxine-agents/scripts/stack-pr.sh and the
# stacked-PR leg of hooks/check-pre-pr.sh (LOOP203, part of LOOP149):
#   1. available: on when GET .../stacks answers; off when it does not, under prs.stacking
#      off, and for a host that is not github.com;
#   2. plan: a stack root targets the default branch; a stacked child targets its parent's
#      open PR branch; a parent with no open PR, only a fork's PR, or a `waits` line means
#      the card waits (rc 3); two open PRs for the parent refuse (rc 2); a parent branch
#      that is not a plain ref refuses; stacking off falls back with a notice;
#   3. link: adds to the parent's stack when it has one, else creates one, and does
#      nothing (a notice) when stacking is off;
#   4. check-pre-pr: `gh pr create --base <parent>` with no refs/remotes/origin/<parent>
#      blocks; with it but no open parent PR the stamp is checked against the default
#      branch; with an open parent PR a child stamped against its parent passes, which the
#      same command without --base refuses (the fork leg). A repeated --base/-B/--head, a
#      non-literal word in flag position and a quoted "--base" in the body are handled as
#      gh reads them; plan also refuses a second PR and a parent PR by another author.
#      LOOP208: with the tests-green leg alone, a repeated or clustered --head blocks too, and
#      one --head (or none) is gated as before; a data heredoc before the create does not hide its
#      --head, a create inside $( ) blocks, and with prRequires [] (no leg armed) nothing new blocks.
#      LOOP259 (#456): a create whose gh, pr or create is quoted, quote-split, ANSI-C/locale-quoted or
#      backslashed (`gh p'r' create`, `gh pr "create"`, `cr''eate`, `$'create'`, `$"new"`, `c\reate`,
#      `g\h`) is read as the plain words: a lone one is gated on its head (an unstamped head blocks,
#      where it ran ungated before), a second one blocks ("one PR create per command") instead of
#      falling back to the default-branch stamp. The rule is an allowlist (round 3): a word in the gh, pr
#      or subcommand slot that keeps any unquoted character outside letters, digits and `_./=:+@%,-`
#      (an expansion, backquote, brace, bracket or extglob pattern: `{gh,pr}`, `g$()h`, `g${E}h`,
#      `{create,}`, `[c]reate`, `@(create)`, `cr$()eate`, `"$sub"`, `$'cr\x65ate'`) blocks, fail closed.
#      A flag's value before the subcommand gets no excuse (round 4: `gh pr -Ro/r {create,}`, `gh pr -d
#      {create,}`, `gh pr --repo "$r" view 5` block; `--repo="$r"` passes), each ${ } / $( ) span is
#      dropped on its own when a skeleton is built (`g${E}h${F}`), and over 64 KB a command naming gh then
#      pr with a shell-active character blocks unread. A create mentioned only as data (a quoted --body
#      value, a quoted echo argument) still passes with the LOOP257 note, and ordinary gh pr commands
#      (`gh pr view "$n"`, `--search 'create'`, `gh pr checks 12`, `gh api ...`) pass.
#      LOOP260 (#459): a create behind a word the matcher does not list as a wrapper (`ionice gh pr create`,
#      `flock /tmp/x gh pr create`, `doas`, `caffeinate`, `setsid`, `chronic`) was a mention run, and a mention
#      run passed: on an unstamped head it exited 0 ungated. A mention is now data only behind a data-only
#      command word (echo, printf, grep, cat ...); behind any other word it blocks, fail closed, alone or as a
#      second create, while `echo gh pr create`, a quoted --body or grep pattern and a heredoc body that
#      mention it still pass. Rework (the review of 847d498): the command word is the one resolved behind
#      keywords and listed wrappers (`time echo gh pr create`, `if true; then echo ...; fi` pass; `./echo`
#      does not), a quoted or escaped gh behind an unlisted wrapper is gh (`ionice "gh" pr create` blocks), and
#      a quoted create-string after a -c/--command flag of a non-data command, or given to ssh or watch
#      (`flock /tmp/x -c '...'`, `script -qc`, `su -c`, `ssh host '...'`, `watch -n1 '...'`) blocks, while
#      `git commit -m '...'` and `gh pr comment --body '...'` stay data.
#      LOOP262 (#463): a four-or-more-letter cluster ending in c (`script -efqc '...'`, spaced or glued) is -c too,
#      behind every command word but a bare compiler or build tool (`gcc -Isrc '...'` passes, `mytool -Isrc
#      '<create>'` now blocks); a wrapper's value-taking option inside a cluster takes the next word when it is the
#      last letter (`env -iP echo ionice gh pr create` blocks, `env -iP /bin echo gh pr create` passes); and a value
#      a program runs through a shell -- PAGER / GIT_PAGER / MANPAGER / EDITOR ... assignments, `git -c key=value`,
#      man's -P / --pager -- is read as a -c string (`PAGER='gh pr create #' git log` blocks, `PAGER=less git log`,
#      `git -c core.pager=cat log`, `git -c alias.st=status st` pass).
#      LOOP265 (#469): an inner-shell `$'…'` inside a shell-run string or value (`bash -c "echo hi; \$'\x67h' pr
#      create"`), a literal expansion in the subcommand slot there (`bash -c 'gh pr $SUB'`, `PAGER='gh pr $SUB #'`),
#      and a `$( )` cut at a quoted closer (`bash -c $(echo "')'")': ; '$'\x67h pr create'`) each fail closed, and a
#      `${ }` with a quote inside it, which the lexer refuses, blocks when a `$'…'` span escapes a letter or digit;
#      after git's subcommand `-c` is a boolean flag, so `git log -c --grep='gh pr create'`, `git grep -c '...'` and
#      `git log -c '...'` pass.
#      LOOP269 (#478): clone's glued `-ccore.sshCommand=…` and clusters `-qc …` / `-qccore…` are the setting they are;
#      the strings git rebase -x/--exec, difftool -x/--extcmd, grep -O/--open-files-in-pager (glued or `=`) and
#      submodule foreach run through a shell are read as -c strings; a quote-split verb inside a shell-run string
#      (`bash -c 'gh pr cr"e"ate'`) is read; a shell-run string's records go through the hidden-create reader too, so
#      a nested -c string, a git -c setting, --config, a PAGER-class assignment, man -P or a pipe into a shell INSIDE the
#      string is read as the top level reads it; an eval whose unquoted arguments hold a backslash and could spell gh pr
#      fails closed (`eval gh pr cr\\eate`); an expansion in gh's subcommand slot inside a string followed by create/new
#      fails closed (`bash -c 'gh "$P" create'`); and a shell or eval word spelled with a backslash or quote-split is a
#      shell. Ordinary `git rebase -i`, `git grep -O x`, `bash -c 'echo "a"b'`, `bash -c 'git commit -m "x"'` pass.
#      LOOP270 (#480): filter-branch's --setup/--*-filter strings, the upload-pack and receive-pack commands of fetch, pull,
#      ls-remote, clone (-u), push and archive (bare, `=`-joined or glued, abbreviated), and a `-c alias.<name>=<value>` to a
#      subcommand with a shell-run option invoked in the same command (`git -c alias.r=rebase r -x '…'`, `alias.r='rebase -x "gh
#      pr create"' r`) are read as the strings git runs through a shell; a backslash-newline inside the letters of gh or pr is
#      joined before the words are read, at the top level and inside every shell-run string (`bash -c 'g\<NL>h pr create'`);
#      and an eval whose quote-split arguments could spell gh pr (`eval g'h pr' create`) fails closed. `git filter-branch
#      --msg-filter 'sed s/a/b/' HEAD`, `git fetch origin`, `git -c alias.co=checkout co main`, `eval ls 'my dir'` pass.
#   5. LOOP210: every PR read is REST (repos/{o}/{r}/pulls, explicit pages). The gh on PATH
#      answers `gh api` REST only (tests/lib/fake-gh-rest.sh plus the stacks endpoints) and refuses
#      `gh pr ...` as GraphQL does in a cloud session; a failed, truncated, capped or timed-out
#      read is a failed lookup (plan: no stacking; check-pre-pr: not a stacked parent, fail closed).
# The gh on PATH is a stub (never the real one). bash-3.2-safe; no `set -e`.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
sp="$plugin_root/scripts/stack-pr.sh"
rs="$plugin_root/scripts/review-stamp.sh"
prepr="$plugin_root/hooks/check-pre-pr.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
# shellcheck source=/dev/null
. "$script_dir/lib/fixture-repo.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/hermetic-git.sh"
# shellcheck source=/dev/null
. "$script_dir/lib/fake-gh-rest.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-stack-pr-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then echo "ok - $1"; else fail=$((fail + 1)); echo "FAIL - $1" >&2; fi
}
check_eq() { if [ "$2" = "$3" ]; then report "$1" 0; else report "$1 (want [$(printf '%s' "$2" | tr '\n' '|')] got [$(printf '%s' "$3" | tr '\n' '|')])" 1; fi; }
nl='
'

if ! command -v jq >/dev/null 2>&1; then
    echo "ok - skipped: no jq on PATH (the gh stub applies --jq with it)"
    echo "check-stack-pr: ok"
    exit 0
fi

# --- the gh stub -------------------------------------------------------------------------
# REST only: the stacks endpoints here, everything else (user, pulls) from tests/lib/fake-gh-rest.sh
make_fake_gh_rest "$tmp/bin/rest"
cat > "$tmp/bin/gh" <<'GH'
#!/bin/bash
q=""; args="$*"
prev=""; for a in "$@"; do [ "$prev" = "--jq" ] && q="$a"; prev="$a"; done
case "$args" in
    "api repos/"*"/stacks?per_page=1"*) printf '%s\n' "$*" >> "$FAKE_GH_LOG"; [ "${FAKE_STACKS_RC:-0}" = 0 ] || exit 1; echo '[]' ;;
    "api repos/"*"/stacks?pull_request="*) printf '%s\n' "$*" >> "$FAKE_GH_LOG"; exec jq -r "$q" "$FAKE_STACK_FOR_JSON" ;;
    "api -X POST repos/"*"/stacks/"*"/add"*) printf '%s\n' "$*" >> "$FAKE_GH_LOG"; echo '{"number":7}' ;;
    "api -X POST repos/"*"/stacks "*) printf '%s\n' "$*" >> "$FAKE_GH_LOG"; echo 8 ;;
    *) exec "$(dirname "$0")/rest/gh" "$@" ;;
esac
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_GH_LOG="$tmp/gh.log"
: > "$FAKE_GH_LOG"
printf '[]\n' > "$tmp/prs-none.json"
printf '[]\n' > "$tmp/stack-none.json"
export FAKE_GH_PULLS="$tmp/prs-none.json" FAKE_STACK_FOR_JSON="$tmp/stack-none.json"
# the open-PR fixtures, REST-shaped (mk_rest_pr <number> <title> <head> <base> <login> <state> [fork] [merged]):
{ mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open; mk_rest_pr 12 "FIX10: other" fix10 main loopbot open; } | jq -s . > "$tmp/prs-one.json"
mk_rest_pr 13 "FIX1: from a fork" fix1 main loopbot open fork | jq -s . > "$tmp/prs-fork.json"
{ mk_rest_pr 11 "FIX1: a" a main loopbot open; mk_rest_pr 14 "FIX1: b" b main loopbot open; } | jq -s . > "$tmp/prs-two.json"
mk_rest_pr 11 "FIX1: a" "x;rm -rf y" main loopbot open | jq -s . > "$tmp/prs-bad.json"
mk_rest_pr 99 "FIX1: not ours" evil main someone open | jq -s . > "$tmp/prs-foreign.json"
{ mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open; mk_rest_pr 21 "FIX2: already open" fix2 fix1-parent loopbot open; } | jq -s . > "$tmp/prs-own.json"
mk_rest_pr 50 "FIX2: squat" sq main mallory open | jq -s . > "$tmp/prs-squat.json"
mk_rest_pr 11 "FIX1: a" x.lock main loopbot open | jq -s . > "$tmp/prs-lock.json"

# --- a repo on "github.com/o/r" with a files backlog -------------------------------------
w="$tmp/work"
make_fixture_repo "$w" '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"], "gate": {"prRequires": ["review-clean"]}}'
cd "$w" || exit 1
git commit -q -m "config"
git branch -M main
git remote add origin https://github.com/o/r
git update-ref refs/remotes/origin/main HEAD
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
mkdir -p kanban/backlog kanban/in-progress
mk() { # <dir> <id> <epic> <deps csv>
    printf -- '---\nid: %s\nepic: %s\ndepends_on: [%s]\ngate: ""\nrequires: []\n---\n# %s\n' "$2" "$3" "$4" "$2" > "kanban/$1/$2-x.md"
}
mk in-progress FIX1 alpha ""
mk backlog FIX2 alpha "FIX1"
mk backlog FIX4 alpha "FIX1"
mk backlog FIX5 beta ""

# 1. available
out=$("$sp" available 2>&1); rc=$?
check_eq "available: on when the stacks API answers" "0:stacking on" "$rc:$out"
out=$(FAKE_STACKS_RC=1 "$sp" available 2>&1); rc=$?
case "$rc:$out" in "1:stacking off GET repos/o/r/stacks did not answer 200"*) report "available: off when the stacks API does not answer" 0 ;; *) report "available: off on a non-200 (got $rc:$out)" 1 ;; esac
out=$(MAXINE_AGENTS_PRS_STACKING=off "$sp" available 2>&1); rc=$?
check_eq "available: off under prs.stacking off" "1:stacking off prs.stacking is off" "$rc:$out"
git remote set-url origin https://ghe.example.com/o/r
out=$("$sp" available 2>&1); rc=$?
# (the slug parser itself refuses a host gh does not know: either reason is off)
case "$rc:$out" in "1:stacking off origin is not on github.com"*|"1:stacking off no origin slug") report "available: off for a host that is not github.com" 0 ;; *) report "available: off for GHES (got $rc:$out)" 1 ;; esac
git remote set-url origin https://github.com/o/r

# 2. plan
out=$("$sp" plan FIX5 2>&1); rc=$?
check_eq "plan: a card with no stack parent targets the default branch" "0:base main" "$rc:$out"
out=$("$sp" plan FIX1 2>&1); rc=$?
check_eq "plan: a stack root targets the default branch" "0:base main" "$rc:$out"
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a stacked child targets its parent's open PR branch" "0:base fix1-parent${nl}parent FIX1 11" "$rc:$out"
case "$(cat "$FAKE_GH_LOG")" in *"api repos/o/r/pulls?state=open&per_page=100&page=1 "*) report "plan: reads the open PRs of origin over REST (repos/o/r/pulls, explicit page)" 0 ;; *) report "plan: pulls read (log: $(cat "$FAKE_GH_LOG"))" 1 ;; esac
out=$("$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a parent with no open PR means the card waits" "3:waits FIX1" "$rc:$out"
out=$(FAKE_GH_PULLS="$tmp/prs-fork.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a fork's PR is never a parent" "3:waits FIX1" "$rc:$out"
out=$(FAKE_GH_PULLS="$tmp/prs-two.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: two open PRs for the parent refuse" "2" "$rc"
out=$(FAKE_GH_PULLS="$tmp/prs-bad.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a parent branch that is not a plain ref refuses" "2" "$rc"
out=$(FAKE_GH_PULLS="$tmp/prs-foreign.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a parent PR by another author is never a parent (the card waits)" "3:waits FIX1" "$rc:$out"
out=$(FAKE_GH_PULLS="$tmp/prs-own.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a card that already has an open PR gets no second one, and its PR's base for a review" "4:has-pr 21${nl}base fix1-parent" "$rc:$out"
out=$(FAKE_GH_PULLS="$tmp/prs-squat.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a PR titled for the card by someone else does not take its slot, but is named" "3:notice an open PR #50 titled \"FIX2: ...\" is not by loopbot: check it is not this card before opening another${nl}waits FIX1" "$rc:$out"
out=$(FAKE_GH_PULLS="$tmp/prs-lock.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: a parent branch name git refuses (x.lock) refuses" "2" "$rc"
out=$(FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX4 2>&1); rc=$?
check_eq "plan: a fork's second child waits for the parent" "3:waits FIX1" "$rc:$out"
# LOOP213: the read-everything limit is derived from the page cap (devloop_pr_rest_all_limit = pages * 100 + 1):
# 150 open PRs with a cap of one page FAIL the strict read (no stacking, with a notice), where the default cap reads them whole
{ i=100; while [ "$i" -lt 250 ]; do mk_rest_pr "$i" "OTHER$i: filler" "filler$i" main loopbot open; i=$((i + 1)); done; } | jq -s . > "$tmp/prs-many.json"
out=$(MAXINE_AGENTS_PR_MAXPAGES=1 FAKE_GH_PULLS="$tmp/prs-many.json" "$sp" plan FIX2 2>&1); rc=$?
case "$rc:$out" in "0:base main${nl}notice could not list the open PRs for FIX2: no stacking") report "plan: the card's own-PR read fails strict at a one-page cap with 150 open PRs (no stacking, notice)" 0 ;; *) report "plan: capped own-PR read (got $rc:$out)" 1 ;; esac
out=$(FAKE_GH_PULLS="$tmp/prs-many.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "plan: the same 150 PRs under the default cap are read whole (the parent has none: the card waits)" "3:waits FIX1" "$rc:$out"
{ mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open; i=100; while [ "$i" -lt 250 ]; do mk_rest_pr "$i" "OTHER$i: filler" "filler$i" main loopbot open; i=$((i + 1)); done; } | jq -s . > "$tmp/prs-many-parent.json"
out=$(MAXINE_AGENTS_PR_MAXPAGES=1 FAKE_GH_PULLS="$tmp/prs-many-parent.json" "$sp" plan FIX2 2>&1); rc=$?
case "$rc:$out" in "0:base main${nl}notice could not list the open PRs for FIX2: no stacking") report "plan: ...and a parent PR on page 1 does not turn a capped read into a short list" 0 ;; *) report "plan: capped parent read (got $rc:$out)" 1 ;; esac
# ...and the PARENT read is strict on its own: FIX2's own-PR read (the first pulls call) is served a short list that
# fits the one-page cap, the parent read (the second) the 150-PR list that does not -- no stacking, with a notice
mkdir -p "$tmp/bin2"
cat > "$tmp/bin2/gh" <<'GH2'
#!/bin/bash
case "$*" in
    *"/pulls?"*) [ "$(grep -c 'pulls?' "$FAKE_GH_LOG" 2>/dev/null)" -lt 1 ] || export FAKE_GH_PULLS="$FAKE_GH_PULLS_2" ;;
esac
exec "$REAL_GH" "$@"
GH2
chmod +x "$tmp/bin2/gh"
: > "$FAKE_GH_LOG"
out=$(PATH="$tmp/bin2:$PATH" REAL_GH="$tmp/bin/gh" MAXINE_AGENTS_PR_MAXPAGES=1 FAKE_GH_PULLS="$tmp/prs-none.json" FAKE_GH_PULLS_2="$tmp/prs-many.json" "$sp" plan FIX2 2>&1); rc=$?
case "$rc:$out" in "0:base main${nl}notice could not list the open PRs for parent FIX1: no stacking") report "plan: the parent read fails strict at a one-page cap with 150 open PRs (no stacking, notice) after the own-PR read fit" 0 ;; *) report "plan: capped parent read (got $rc:$out)" 1 ;; esac
case "$(grep -c 'pulls?' "$FAKE_GH_LOG")" in 2|3) report "plan: ...and it was the second list read that failed (own-PR read passed)" 0 ;; *) report "plan: pulls reads (log: $(grep 'pulls?' "$FAKE_GH_LOG"))" 1 ;; esac
out=$(FAKE_STACKS_RC=1 FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
case "$rc:$out" in "0:base main${nl}notice stacking off: "*) report "plan: stacking off falls back to the default branch with a notice" 0 ;; *) report "plan: off fallback (got $rc:$out)" 1 ;; esac
mk backlog FIX6 beta "FIX1"
out=$(FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX6 2>&1); rc=$?
check_eq "plan: a cross-epic dep that is still open makes the card wait (auto counts no such edge)" "3:waits FIX1" "$rc:$out"
rm -f kanban/backlog/FIX6-x.md
out=$(FAKE_GH_USER='loop-app[bot]' FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX5 2>&1); rc=$?
check_eq "plan: a GitHub App identity (name[bot]) is accepted" "0:base main" "$rc:$out"
out=$("$sp" plan FIX99 2>&1); rc=$?
case "$rc:$out" in "0:base main${nl}notice could not read the open cards"*) report "plan: a card the open-card listing does not show falls back with a notice" 0 ;; *) report "plan: unreadable cards (got $rc:$out)" 1 ;; esac
# LOOP211: the backlog read itself fails (swarm-scheduler stacks exits 3; a refused Issues repo is a
# failed read): the notice names that read and passes the read's reason through, and blames no cycle
out=$(KANBAN_SOURCE=issues KANBAN_ISSUES_REPO="not a repo" "$sp" plan FIX5 2>/dev/null); rc=$?
case "$rc:$out" in
    "0:base main${nl}notice the backlog read for the stack plan failed (swarm-scheduler stacks: "*"refusing repo"*"): no stacking")
        case "$out" in *cycle*) report "plan: a failed backlog read is not blamed on a cycle (got $out)" 1 ;; *) report "plan: a failed backlog read (exit 3) is named as the read, with its reason, not a cycle" 0 ;; esac ;;
    *) report "plan: failed backlog read (got $rc:$out)" 1 ;;
esac
# LOOP216: the notice's reason is sanitized and capped. A copy of the plugin whose swarm-scheduler.sh is a
# stub (stack-pr.sh finds it beside itself) fails `stacks` with the stderr and exit code the case sets
mkdir -p "$tmp/plug"
cp -R "$plugin_root/." "$tmp/plug/"
cat > "$tmp/plug/scripts/swarm-scheduler.sh" <<'STUB'
#!/bin/bash
if [ "$1" = stacks ]; then printf '%b' "$STUB_ERR" >&2; exit "${STUB_RC:-3}"; fi
exit 0
STUB
chmod +x "$tmp/plug/scripts/swarm-scheduler.sh"
esc=$(printf '\033')
out=$(STUB_RC=3 STUB_ERR='read failed\r\033[31mred\033[0m\vend\n' "$tmp/plug/scripts/stack-pr.sh" plan FIX5 2>&1); rc=$?
check_eq "plan: CR, ESC and other control bytes in a failed read's stderr become spaces (one clean notice line)" "0:base main${nl}notice the backlog read for the stack plan failed (swarm-scheduler stacks: read failed [31mred [0m end): no stacking" "$rc:$out"
case "$out" in *"$esc"*|*"$(printf '\r')"*) report "plan: no ESC or CR reaches the output (got $out)" 1 ;; *) report "plan: no ESC or CR reaches the output" 0 ;; esac
long=$(awk 'BEGIN { for (i = 0; i < 100; i++) printf "word%03d ", i }')
out=$(STUB_RC=3 STUB_ERR="$long" "$tmp/plug/scripts/stack-pr.sh" plan FIX5 2>&1); rc=$?
reason=${out#*swarm-scheduler stacks: }; reason=${reason%%): no stacking*}
check_eq "plan: a long failed-read reason is cut at 300 characters plus an ellipsis" "303" "${#reason}"
case "$reason" in *...) report "plan: the cut reason ends with ..." 0 ;; *) report "plan: cut reason ends with ... (got $reason)" 1 ;; esac
out=$(STUB_RC=3 STUB_ERR="short reason" "$tmp/plug/scripts/stack-pr.sh" plan FIX5 2>&1)
case "$out" in *"(swarm-scheduler stacks: short reason): no stacking") report "plan: a short reason is not touched or ellipsized" 0 ;; *) report "plan: short reason (got $out)" 1 ;; esac
out=$(STUB_RC=1 STUB_ERR="cycle: A B" "$tmp/plug/scripts/stack-pr.sh" plan FIX5 2>&1); rc=$?
check_eq "plan: a non-3 failure of stacks (exit 1) gets the depends_on-cycle notice" "0:base main${nl}notice the stack plan failed (a depends_on cycle?): no stacking" "$rc:$out"
out=$("$sp" link "" 11 2>&1); rc=$?
check_eq "link: an empty child PR number refuses" "2" "$rc"
out=$("$sp" plan 'FIX2;x' 2>&1); rc=$?
check_eq "plan: a card id that is not [A-Za-z0-9_-] refuses" "2" "$rc"

# 3. link
: > "$FAKE_GH_LOG"
printf '[{"number":7,"pull_requests":[{"number":11}]}]\n' > "$tmp/stack-seven.json"
out=$(FAKE_STACK_FOR_JSON="$tmp/stack-seven.json" "$sp" link 20 11 2>&1); rc=$?
check_eq "link: adds the child to the parent's stack" "0:linked #20 onto stack 7 (after #11)" "$rc:$out"
case "$(cat "$FAKE_GH_LOG")" in *"stacks?pull_request=11"*"POST repos/o/r/stacks/7/add -F pull_requests[]=20"*) report "link: POSTs the child to .../stacks/7/add" 0 ;; *) report "link: add call (log: $(cat "$FAKE_GH_LOG"))" 1 ;; esac
: > "$FAKE_GH_LOG"
out=$("$sp" link 20 11 2>&1); rc=$?
check_eq "link: creates a stack when the parent has none" "0:linked #11 and #20 as stack 8" "$rc:$out"
case "$(cat "$FAKE_GH_LOG")" in *"POST repos/o/r/stacks -F pull_requests[]=11 -F pull_requests[]=20"*) report "link: creates it parent first" 0 ;; *) report "link: create call (log: $(cat "$FAKE_GH_LOG"))" 1 ;; esac
: > "$FAKE_GH_LOG"
out=$(FAKE_STACKS_RC=1 "$sp" link 20 11 2>&1); rc=$?
case "$rc:$out" in "0:notice stacking off: "*"(nothing linked)") report "link: stacking off is a no-op with a notice" 0 ;; *) report "link: off (got $rc:$out)" 1 ;; esac
case "$(cat "$FAKE_GH_LOG")" in *POST*) report "link: off makes no POST (log: $(cat "$FAKE_GH_LOG"))" 1 ;; *) report "link: off makes no POST" 0 ;; esac
out=$("$sp" link 20 20 2>&1); rc=$?
check_eq "link: a PR cannot stack on itself" "2" "$rc"

# 4. check-pre-pr with --base <parent>
mkr() { # <file> <pass> <head7>
    printf '## review-%s -- LOOP203 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\nCounted: 0 notes total, 0 unproven observations dropped\n' "$2" "$3" > "$1"
}
git checkout -q -b fix1-parent
printf 'int p;\n' > p.c; git add p.c; git commit -q -m "FIX1 parent"
P=$(git rev-parse HEAD)
git checkout -q -b fix2-child
printf 'int c;\n' > c.c; git add c.c; git commit -q -m "FIX2 child"
C=$(git rev-parse HEAD); C7=$(printf '%s' "$C" | cut -c1-7)
mkdir -p "$tmp/r"
for pass in correctness security spec; do mkr "$tmp/r/$pass.md" "$pass" "$C7"; done
"$rs" write --head "$C" --base "$P" --card FIX2 --pass correctness="$tmp/r/correctness.md" --pass security="$tmp/r/security.md" --pass spec="$tmp/r/spec.md" >/dev/null 2>&1 \
    || report "write the child's stamp against its parent" 1
hook() { printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$w" | (cd "$w" && "$prepr") 2>&1; }
# hookj escapes the command into JSON (double quotes, newlines) with jq
hookj() { jq -n --arg c "$1" --arg d "$w" '{tool_input: {command: $c}, cwd: $d}' | (cd "$w" && "$prepr") 2>&1; }
# LOOP320: the boundedness rows time with perl Time::HiRes (as check-run-dir-shapes.sh does), never `date +%s`:
# a ~2.3 s hook call that straddles a second boundary scored 3 s against a whole-second `-le 2` and flaked.
# Each bound is a few times the cost measured on the dev host (stated at the row), so a quadratic regression
# (the cost grows with the square of the command's length) still breaks it.
hr_now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
hr_dt() { perl -e 'printf "%.2f", $ARGV[1] - $ARGV[0]' "$1" "$2"; }   # hr_dt <t0> <t1> -> seconds
hr_le() { perl -e 'exit($ARGV[0] <= $ARGV[1] ? 0 : 1)' "$1" "$2"; }   # hr_le <secs> <bound>
# LOOP335 rework: hookcpu <command> runs the hook as hookj does and sets out, rc and cpu (the user+sys seconds of the hook
# and everything it waited for). A CPU bound still breaks on a quadratic cost but not on a loaded host: the 70 KB row
# measured 54-79 s wall and about 8 s CPU at load 240. The perl watcher also kills the hook at 300 s wall (rc 137).
hookcpu() {
    jq -n --arg c "$1" --arg d "$w" '{tool_input: {command: $c}, cwd: $d}' > "$tmp/hookcpu.json"
    cpu=$(cd "$w" && perl -e 'my ($in, $of) = splice(@ARGV, 0, 2); my $pid = fork(); defined $pid or exit 125; if (!$pid) { open(STDIN, "<", $in) or exit 125; open(STDOUT, ">", $of) or exit 125; open(STDERR, ">&", \*STDOUT) or exit 125; exec { $ARGV[0] } @ARGV; exit 127 } local $SIG{ALRM} = sub { kill 9, $pid }; alarm 300; waitpid($pid, 0); my $st = $?; alarm 0; my @t = times; printf "%.2f %d", $t[2] + $t[3], ($st & 127) ? 128 + ($st & 127) : $st >> 8' "$tmp/hookcpu.json" "$tmp/hookcpu.out" "$prepr")
    rc=${cpu#* }; cpu=${cpu% *}; out=$(cat "$tmp/hookcpu.out")
}
out=$(hook "gh pr create --base fix1-parent --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no refs/remotes/origin/fix1-parent"*"fork moved"*) report "check-pre-pr: an unfetched --base is checked against the default branch (refused for a stacked child)" 0 ;; *) report "check-pre-pr: an unfetched --base should fall back and refuse (got $rc: $out)" 1 ;; esac
# with the review leg off, --base is not read at all (a PR to an unfetched develop passes, as before)
cp .claude/maxine-agents.json "$tmp/cfg.json"
printf '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"], "gate": {"prRequires": []}}' > .claude/maxine-agents.json
out=$(hook "gh pr create --base release/1.x --title t --body b"); rc=$?
check_eq "check-pre-pr: with the review leg off, an unfetched --base passes as before" "0" "$rc"
cp "$tmp/cfg.json" .claude/maxine-agents.json
git update-ref refs/remotes/origin/fix1-parent "$P"
out=$(hook "gh pr create --base fix1-parent --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*"fork moved"*) report "check-pre-pr: a --base with no open parent PR is checked against the default branch (refused)" 0 ;; *) report "check-pre-pr: no open parent PR should fall back and refuse (got $rc: $out)" 1 ;; esac
# LOOP257: when the stamp then checks CLEAN against the default branch, the fallback note is PreToolUse
# additionalContext JSON on stdout with an empty stderr (exit-0 stderr never reaches the agent)
git checkout -q -b fix3-solo refs/remotes/origin/main
printf 'int s;\n' > s.c; git add s.c; git commit -q -m "FIX3 solo"
S3=$(git rev-parse HEAD); S37=$(printf '%s' "$S3" | cut -c1-7)
mkdir -p "$tmp/r3"
for pass in correctness security spec; do mkr "$tmp/r3/$pass.md" "$pass" "$S37"; done
"$rs" write --head "$S3" --base "$(git rev-parse refs/remotes/origin/main)" --card FIX3 --pass correctness="$tmp/r3/correctness.md" --pass security="$tmp/r3/security.md" --pass spec="$tmp/r3/spec.md" >/dev/null 2>&1 \
    || report "write a stamp against the default branch" 1
hook_split() { printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$w" | (cd "$w" && "$prepr") 2>"${tmp:?}/hook-err"; }
adv_note() { # adv_note <label> <needle> <stdout> <stderr> <rc>
    local ok=1
    case "$3" in '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"'*"$2"*'"}}') ok=0 ;; esac
    case "$3" in *permissionDecision*) ok=1 ;; esac
    [ -z "$4" ] || ok=1
    [ "$5" -eq 0 ] || ok=1
    report "$1" "$ok"
    [ "$ok" -eq 0 ] || echo "  rc=$5 stdout=[$3] stderr=[$4]" >&2
    if [ "$ok" -eq 0 ] && command -v python3 >/dev/null 2>&1; then
        printf '%s' "$3" | python3 -c 'import sys,json; d=json.load(sys.stdin)["hookSpecificOutput"]; assert d["hookEventName"]=="PreToolUse" and "permissionDecision" not in d and sys.argv[1] in d["additionalContext"]' "$2" 2>/dev/null
        report "$1: the JSON parses" "$?"
    fi
}
out=$(hook_split "gh pr create --base nofetch-parent --title t --body b"); rc=$?; err=$(cat "${tmp:?}/hook-err")
adv_note "check-pre-pr: an unfetched --base, stamp clean against the default branch -> note is additionalContext JSON" "has no refs/remotes/origin/nofetch-parent here" "$out" "$err" "$rc"
out=$(hook_split "gh pr create --base fix1-parent --title t --body b"); rc=$?; err=$(cat "${tmp:?}/hook-err")
adv_note "check-pre-pr: a --base with no open parent PR, stamp clean -> note is additionalContext JSON" "has no single open PR on o/r, so it is not a stacked parent" "$out" "$err" "$rc"
git checkout -q fix2-child
mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open | jq -s . > "$tmp/head-one.json"
export FAKE_GH_PULLS="$tmp/head-one.json"
: > "$FAKE_GH_LOG"
# LOOP259 (#456): a real open parent PR, and fix3-solo is stamped clean against the default branch, so a
# default-branch fallback would PASS -- yet bash runs the second create of each of these for real (a quoted or
# quote-split pr / create is the same word to the shell). The lexer now reads them as the plain words, so the
# command runs gh pr create twice and blocks before any stamp is read; neither PR is opened on one gated head.
# (Before LOOP259 the p'r', p"r" and 'pr' rows exited 0 with the "mentions create 2 times" note; the "create",
# cr''eate and 'new' rows exited 0 with no note at all, since the text held no plain word create.) The ANSI-C
# and locale quotings ($'create', $"create", $'pr', $'new', cr$''eate) and the unquoted backslash spellings
# (c\reate, p\r, n\ew, g\h), which bash reads as the same plain words, count the same way.
git checkout -q fix3-solo
for c in "gh pr create --base fix1-parent --title t; gh p'r' create --title u" "gh pr create --base fix1-parent --title t; gh p\"r\" create --title u" \
    "gh pr \"create\" --base fix1-parent --title t; gh pr cr''eate --title u" "gh pr create --base fix1-parent --title t && gh 'pr' create --title u" \
    "gh pr create --base fix1-parent --title t; gh pr 'new' --title u" \
    "gh pr create --base fix1-parent --title t; gh pr \$'create' --title u" "gh pr create --base fix1-parent --title t; gh \$'pr' create --title u" \
    "gh pr create --base fix1-parent --title t; gh pr \$\"create\" --title u" "gh pr create --base fix1-parent --title t; gh pr \$'new' --title u" \
    "gh pr create --base fix1-parent --title t; gh pr cr\$''eate --title u" "gh pr create --base fix1-parent --title t; gh pr c\\reate --title u" \
    "gh pr create --base fix1-parent --title t; gh p\\r n\\ew --title u"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create 2 times: one PR create per command"*) report "check-pre-pr: a second create with a quoted, quote-split or escaped pr/create blocks, no default-branch fallback ($c)" 0 ;; *) report "check-pre-pr: quoted second create ($c) (got $rc: $out)" 1 ;; esac
done
# a second create whose gh is escaped (`g\h`) is refused one step earlier, by the run-dir resolver (LOOP161: a
# command word that is not spelled plainly), which is exit 2 as well; before LOOP259 it passed with the note
out=$(hookj "gh pr create --base fix1-parent --title t; g\\h p\\r n\\ew --title u"); rc=$?
case "$rc:$out" in "2:"*"spelled plainly"*|"2:"*"runs gh pr create 2 times"*) report "check-pre-pr: a second create with an escaped gh blocks (the run-dir resolver or the count)" 0 ;; *) report "check-pre-pr: escaped gh second create (got $rc: $out)" 1 ;; esac
# a second create whose subcommand holds an escape or expansion the reader does not decode blocks too, as
# fail-closed: what runs cannot be told, so no stamp is read
for c in "gh pr create --base fix1-parent --title t; gh pr cr\$()eate --title u" "gh pr create --base fix1-parent --title t; gh pr \"cr\\eate\" --title u"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"spelled with an escape, expansion or pattern"*"plain words"*) report "check-pre-pr: a second create spelled with an undecoded escape blocks ($c)" 0 ;; *) report "check-pre-pr: escaped second create ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "gh pr create --base fix1-parent --title t; gh pr \"\$sub\" --title u"); rc=$?
case "$rc:$out" in "2:"*"the word after gh pr is spelled with an escape, expansion or pattern"*) report "check-pre-pr: an expansion in gh pr's subcommand slot beside a create blocks" 0 ;; *) report "check-pre-pr: expansion subcommand (got $rc: $out)" 1 ;; esac
# LOOP259 round 3: a brace or pathname pattern in a slot is undecodable too (bash expands `{create,}` to
# create): the second create blocks, fail closed, instead of passing on the one gated head
for c in "gh pr create --base fix1-parent --title t; gh pr {create,} --title u" "gh pr create --base fix1-parent --title t; {gh,pr} create --title u" \
    "gh pr create --base fix1-parent --title t; gh pr [c]reate --title u" "gh pr create --base fix1-parent --title t; gh pr -Ro/r {create,} --title u"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*plain*) report "check-pre-pr: a second create spelled with a brace or pathname pattern blocks ($c)" 0 ;; *) report "check-pre-pr: pattern second create ($c) (got $rc: $out)" 1 ;; esac
done
# ...while a command that only MENTIONS create as data (a quoted --body value, a quoted echo argument) runs one
# create: it passes as before, with the LOOP257 note that the parent is not trusted and the stamp was checked
# against the default branch (additionalContext JSON on stdout, empty stderr)
for c in "gh pr create --base fix1-parent --title t --body 'then create another'" "gh pr create --base fix1-parent --title t; echo 'gh pr create --title u'"; do
    out=$(hook_split "$c"); rc=$?; err=$(cat "${tmp:?}/hook-err")
    adv_note "check-pre-pr: 'mentions create 2 times' as data, stamp clean -> passes with the additionalContext note ($c)" '2 times, so a second create cannot be ruled out' "$out" "$err" "$rc"
done
git checkout -q fix2-child
out=$(hook "gh pr create --base fix1-parent --title t --body b"); rc=$?
check_eq "check-pre-pr: --base <parent> passes a child stamped against its parent" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
out=$(hook "gh pr create -B fix1-parent --title t --body b"); rc=$?
check_eq "check-pre-pr: -B <parent> is read the same way" "0" "$rc"
out=$(hook "gh pr create --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"fork moved"*) report "check-pre-pr: without --base the same stamp is refused (fork leg)" 0 ;; *) report "check-pre-pr: no --base should refuse (got $rc: $out)" 1 ;; esac
out=$(hook "gh pr create --base main --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"fork moved"*) report "check-pre-pr: --base <the default branch> checks against it" 0 ;; *) report "check-pre-pr: --base main (got $rc: $out)" 1 ;; esac
out=$(hook "gh pr create --base fix1-parent --base main --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"--base is given 2 times"*) report "check-pre-pr: a repeated --base blocks (gh keeps the last)" 0 ;; *) report "check-pre-pr: repeated --base (got $rc: $out)" 1 ;; esac
out=$(hook "gh pr create --title t --body x -B fix1-parent -B main"); rc=$?
case "$rc:$out" in "2:"*"--base is given 2 times"*) report "check-pre-pr: a repeated -B blocks" 0 ;; *) report "check-pre-pr: repeated -B (got $rc: $out)" 1 ;; esac
out=$(hook "gh pr create --head fix2-child --head fix1-parent --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"--head is given 2 times"*) report "check-pre-pr: a repeated --head blocks too" 0 ;; *) report "check-pre-pr: repeated --head (got $rc: $out)" 1 ;; esac
out=$(hook "gh pr create --title t --body 'x --base fix1-parent y'"); rc=$?
case "$rc:$out" in "2:"*"fork moved"*) report "check-pre-pr: a --base inside a quoted body is text, not the base" 0 ;; *) report "check-pre-pr: quoted --base (got $rc: $out)" 1 ;; esac
for c in "bash -c 'gh pr create --title u'; gh pr create --base fix1-parent --title t" "gh pr create --base fix1-parent --title t; echo 'gh pr create --title u' | sh"; do
    out=$(hook "$c"); rc=$?
    # LOOP228: a create in a shell -c string or piped into sh is a hidden create and blocks before any stamp
    # is read (the quote-split second create blocks the same way since LOOP259, rows above)
    case "$rc:$out" in "2:"*"handed to a shell"*|"2:"*"piped into a shell"*) report "check-pre-pr: a second create handed to a shell blocks ($c)" 0 ;; *) report "check-pre-pr: shell-string create ($c) (got $rc: $out)" 1 ;; esac
done
for c in "gh pr create -B fix1-parent -dBmain --title t --body b" "gh pr create -B fix1-parent -wBmain" "gh pr create -dHfix1-parent --title t --body b"; do
    out=$(hook "$c"); rc=$?
    case "$rc:$out" in "2:"*"clustered short flag"*) report "check-pre-pr: a clustered short flag carrying B/H blocks ($c)" 0 ;; *) report "check-pre-pr: cluster ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP208: --head is read by the same lexer for every leg, so the tests-green leg alone (no review leg)
# blocks a repeated or clustered --head too. The cwd's HEAD (fix2-child) is stamped tests-green and
# fix1-parent is not: a first-wins scan of `--head fix2-child --head fix1-parent` gated the stamped
# head while gh opens the PR from fix1-parent, and saw no --head in `-dHfix1-parent` at all
cp .claude/maxine-agents.json "$tmp/cfg.json"
printf '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"], "gate": {"prRequires": ["tests-green"]}}' > .claude/maxine-agents.json
mkdir -p .claude/.pr-checks
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"t","branch":"fix2-child"}\n' "$C" > ".claude/.pr-checks/sha-$C-tests-green.json"
for c in "gh pr create --head fix2-child --head fix1-parent --title t --body b" "gh pr create -H fix2-child -Hfix1-parent --title t" "gh pr create --head=fix2-child --head fix1-parent --title t"; do
    out=$(hook "$c"); rc=$?
    case "$rc:$out" in "2:"*"--head is given 2 times"*) report "check-pre-pr tests-green alone: a repeated --head blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: repeated --head ($c) (got $rc: $out)" 1 ;; esac
done
for c in "gh pr create -dHfix1-parent --title t --body b" "gh pr create -dH fix1-parent --title t" "gh pr create -wdHfix2-child"; do
    out=$(hook "$c"); rc=$?
    case "$rc:$out" in "2:"*"clustered short flag"*"carries --head"*) report "check-pre-pr tests-green alone: a clustered -H blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: clustered -H ($c) (got $rc: $out)" 1 ;; esac
done
for c in "gh pr create --title t --body b" "gh pr create --head fix2-child --title t" "gh pr create -H fix2-child --title t" "gh pr create -Hfix2-child --title t" "gh pr create --head=fix2-child --title t" "gh pr create --head o:fix2-child --title t" "gh pr create -tHotfix --body b" "gh pr create -dt Hotfix --body b"; do
    out=$(hook "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: no --head, or one --head naming the stamped head, passes as before ($c)" "0" "$rc"
done
for c in "gh pr create --head fix1-parent --title t" "gh pr create -Hfix1-parent --title t" "gh pr create --title t --body b --head=fix1-parent"; do
    out=$(hook "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr tests-green alone: one --head naming an unstamped branch is gated on it, as before ($c)" 0 ;; *) report "check-pre-pr tests-green alone: unstamped --head ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP324 (#563): a merge-gate stamp (merge-<head>.json: sha + suite) for the exact head also satisfies
# tests-green with no tests-green marker at all; another sha, another suite, garbage JSON or a stamp filed
# under a different head's name falls through to the missing-marker block.
rm -f ".claude/.pr-checks/sha-$C-tests-green.json" ".claude/.pr-checks/HEAD-tests-green.json"
# the fixture commits no gate suite: the env override is the same resolution the hook reads first
mgsuite="tests/run-all.sh"; export MAXINE_AGENTS_GATE_MERGE="$mgsuite"
mgstamp=".claude/.pr-checks/merge-$C.json"
printf '{"sha":"%s","suite":"%s","timestamp":"t"}\n' "$C" "$mgsuite" > "$mgstamp"
out=$(hook "gh pr create --title t --body b"); rc=$?
check_eq "check-pre-pr LOOP324: a matching merge-gate stamp satisfies tests-green with no marker" "0" "$rc"
printf '{"sha":"%s","suite":"%s","timestamp":"t"}\n' "$P" "$mgsuite" > "$mgstamp"
out=$(hook "gh pr create --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP324: a merge stamp with another sha does not satisfy tests-green" 0 ;; *) report "check-pre-pr LOOP324: other sha (got $rc: $out)" 1 ;; esac
printf '{"sha":"%s","suite":"other-suite.sh","timestamp":"t"}\n' "$C" > "$mgstamp"
out=$(hook "gh pr create --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP324: a merge stamp for another suite does not satisfy tests-green" 0 ;; *) report "check-pre-pr LOOP324: other suite (got $rc: $out)" 1 ;; esac
printf 'not json {{{\n' > "$mgstamp"
out=$(hook "gh pr create --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP324: a garbage merge stamp does not satisfy tests-green" 0 ;; *) report "check-pre-pr LOOP324: garbage stamp (got $rc: $out)" 1 ;; esac
rm -f "$mgstamp"
printf '{"sha":"%s","suite":"%s","timestamp":"t"}\n' "$C" "$mgsuite" > ".claude/.pr-checks/merge-$P.json"
out=$(hook "gh pr create --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP324: a merge stamp filed under a different head's name does not satisfy tests-green" 0 ;; *) report "check-pre-pr LOOP324: other file name (got $rc: $out)" 1 ;; esac
rm -f ".claude/.pr-checks/merge-$P.json"
# LOOP324: a set-but-empty gate.merge falls back to gate.test; a set gate.merge outranks it
export MAXINE_AGENTS_GATE_MERGE="" MAXINE_AGENTS_GATE_TEST="$mgsuite"
printf '{"sha":"%s","suite":"%s","timestamp":"t"}\n' "$C" "$mgsuite" > "$mgstamp"
out=$(hook "gh pr create --title t --body b"); rc=$?
check_eq "check-pre-pr LOOP324: gate.merge empty -> the stamp's suite is matched against gate.test" "0" "$rc"
export MAXINE_AGENTS_GATE_MERGE="other-merge.sh"
out=$(hook "gh pr create --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP324: a set gate.merge outranks gate.test" 0 ;; *) report "check-pre-pr LOOP324: gate.merge outranks gate.test (got $rc: $out)" 1 ;; esac
# the writer strips control characters from the suite: a configured suite differing only by a trailing tab still matches
MAXINE_AGENTS_GATE_MERGE="$mgsuite$(printf '\t')"
export MAXINE_AGENTS_GATE_MERGE MAXINE_AGENTS_GATE_TEST=""
out=$(hook "gh pr create --title t --body b"); rc=$?
check_eq "check-pre-pr LOOP324: a configured suite differing only by a control character still matches the stamp" "0" "$rc"
rm -f "$mgstamp"; unset MAXINE_AGENTS_GATE_TEST
unset MAXINE_AGENTS_GATE_MERGE
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"t","branch":"fix2-child"}\n' "$C" > ".claude/.pr-checks/sha-$C-tests-green.json"
out=$(hook "gh pr create --base fix1-parent --base main --title t"); rc=$?
check_eq "check-pre-pr tests-green alone: a repeated --base is not read without the review leg (passes as before)" "0" "$rc"
# LOOP201 (#339): a REST create (gh api POSTing to repos/<o>/<r>/pulls) is a matched create. It goes through the
# same legs as gh pr create, gated on the head its head= field names: the stamped head passes, an unstamped one
# is gated on it. A GET of .../pulls, a .../pulls/<n> call and a mention pass.
for c in "gh api -X POST repos/o/r/pulls -f title=t -f head=fix2-child -f base=main" "gh api repos/o/r/pulls -f title=t" \
    "gh api repos/o/r/pulls -F head=o:fix2-child -f title=t"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201: a REST create on the stamped head passes the legs ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
for c in "gh api -X POST repos/o/r/pulls -f title=t -f head=fix1-parent" "gh api -XPOST repos/o/r/pulls -f head=fix1-parent" \
    "gh api --method POST repos/o/r/pulls -f head=fix1-parent" "gh api --method=POST /repos/o/r/pulls -f head=fix1-parent" \
    "gh api repos/o/r/pulls -X POST -f head=fix1-parent" "gh api repos/o/r/pulls -f title=t -f head=fix1-parent" \
    "gh api repos/o/r/pulls -F head=fix1-parent" "gh api repos/o/r/pulls --raw-field head=fix1-parent" "gh api repos/o/r/pulls -fhead=fix1-parent" \
    "gh api repos/{owner}/{repo}/pulls -f head=fix1-parent" "gh api https://api.github.com/repos/o/r/pulls -f head=fix1-parent" \
    "gh -R o/r api repos/o/r/pulls -f head=fix1-parent" "sudo -u me gh api repos/o/r/pulls -f head=fix1-parent" \
    "true && gh api repos/o/r/pulls -f head=fix1-parent"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP201: a REST create on an unstamped head is gated on it ($c)" 0 ;; *) report "check-pre-pr LOOP201: REST create ($c) (got $rc: $out)" 1 ;; esac
done
for c in "gh api repos/o/r/pulls --input body.json:--input" "gh api repos/o/r/pulls -f head=\$B:not a literal" "gh api repos/o/r/pulls -F head=@h.txt:from a file" \
    "gh api repos/o/r/pulls -f head=fix2-child -f head=fix1-parent:given 2 times" \
    "gh api repos/o/r/pulls -f head=fix2-child; gh api repos/o/r/pulls -f head=fix2-child:2 pull requests" \
    "gh pr create --head fix2-child; gh api repos/o/r/pulls -f head=fix2-child:one PR create per command"; do
    want=${c##*:}; c=${c%:*}
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"$want"*) report "check-pre-pr LOOP201: a REST create whose head cannot be told blocks ($c)" 0 ;; *) report "check-pre-pr LOOP201: untold REST head ($c) (got $rc: $out)" 1 ;; esac
done
for c in "gh api repos/o/r/pulls" "gh api repos/o/r/pulls --jq '.[] | .number'" "gh api 'repos/o/r/pulls?state=open&head=o:fix1-parent'" \
    "gh api -X GET repos/o/r/pulls -f head=fix1-parent" "gh api repos/o/r/pulls/5" "gh api -X POST repos/o/r/pulls/5/comments -f body=x" \
    "gh api -X PATCH repos/o/r/pulls/5 -f title=t" "echo gh api -X POST repos/o/r/pulls -f head=fix1-parent" \
    "git commit -m \"gh api -X POST repos/o/r/pulls -f head=fix1-parent\"" "cat <<'EOF'${nl}gh api -X POST repos/o/r/pulls -f head=fix1-parent${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201: a GET, a .../pulls/<n> call or a mention is no create ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP201 fix round 1. B1: the REST reader reads the lexer's words, so a `(`, `&`, `;`, `|` or newline inside a quoted
# field value no longer ends the call (each of these was gated on the cwd's stamped HEAD, or not at all, at 7d6d60b)
for c in "gh api repos/o/r/pulls -f 'title=Fix (LOOP1)' -f head=fix1-parent" "gh api repos/o/r/pulls -f 'body=a & b' -f head=fix1-parent" \
    "gh api repos/o/r/pulls -f 'title=a; b' -f head=fix1-parent" "gh api repos/o/r/pulls -f 'title=a | b' -f head=fix1-parent" \
    "gh api repos/o/r/pulls -f \"title=a${nl}b\" -f head=fix1-parent" "gh api -f 'title=Fix (x)' repos/o/r/pulls -f head=fix1-parent" \
    "gh api -X=POST repos/o/r/pulls -f head=fix1-parent" "gh api -X=post repos/o/r/pulls -f head=fix1-parent" \
    "gh api repos/o/r/pulls --method==POST -f head=fix1-parent"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP201 round 1 (B1/B4): a REST create is gated on its head= ($c)" 0 ;; *) report "check-pre-pr LOOP201 round 1: REST create ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "gh api repos/o/r/pulls -f head=fix2-child -f 'title=a; b' -f head=fix1-parent"); rc=$?
case "$rc:$out" in "2:"*"head field is given 2 times"*) report "check-pre-pr LOOP201 round 1 (B1): a second head= after a quoted ; is read (repeated head blocks)" 0 ;; *) report "check-pre-pr LOOP201 round 1: steered head (got $rc: $out)" 1 ;; esac
# B3: a REST create behind a word that is not a listed wrapper, or in a string a shell runs, is refused (LOOP260's
# rule and the -c / pipe string readers, as for gh pr create); a mention inside such a string passes
for c in "bash -c 'gh api repos/o/r/pulls -f head=fix1-parent'" "sh -c \"gh api -X POST repos/o/r/pulls -f head=fix1-parent\"" \
    "echo 'gh api repos/o/r/pulls -f head=fix1-parent' | sh" "xargs gh api repos/o/r/pulls -f head=fix1-parent" \
    "find . -exec gh api repos/o/r/pulls -f head=fix1-parent \\;" "ionice gh api repos/o/r/pulls -f head=fix1-parent" \
    "flock /tmp/x gh api repos/o/r/pulls -f head=fix1-parent" "PAGER='gh api repos/o/r/pulls -f head=fix1-parent #' git log" \
    "bash <<'EOF'${nl}gh api repos/o/r/pulls -f head=fix1-parent${nl}EOF" "x=\$(gh api -X POST repos/o/r/pulls -f head=fix2-child)" \
    "(gh api repos/o/r/pulls -f head=fix2-child)"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 1 (B3): a REST create behind an unlisted word or in a shell-run string is refused ($c)" "2" "$rc"
done
for c in "bash -c 'echo gh api -X POST repos/o/r/pulls'" "echo 'gh api repos/o/r/pulls -f head=fix1-parent' | grep pulls" \
    "gh api repos/o/r/issues -f head=fix1-parent; gh api repos/o/r/pulls -f title=t"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 1 (B3/N1): a mention in a string, data only, or a head= of another call does not steer the create ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP201 fix round 2. A $( ) or backquote is judged by its inner text: a read-only GET in one passes (each was
# refused at 854ae64), a POST create in one is refused
for c in "n=\$(gh api repos/o/r/pulls --jq length)" "n=\$(gh api repos/o/r/pulls/5 --jq .head.ref)" \
    "echo \"open: \$(gh api repos/o/r/pulls -X GET -f state=open --jq length)\"" \
    "for p in \$(gh api repos/o/r/pulls --jq '.[].number'); do echo \$p; done" "n=\`gh api repos/o/r/pulls --jq length\`" \
    "bash -c \"bash -c 'gh api repos/o/r/pulls --jq length'\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 2: a GET in a substitution or a nested string passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# a REST create one shell level deeper (each passed at 854ae64), in a backquote, or behind a shorthand cluster that
# carries the field is refused
for c in "bash -c \"bash -c 'gh api repos/o/r/pulls -f head=fix1-parent'\"" "bash -c \"sh -c 'gh api repos/o/r/pulls -f head=fix1-parent'\"" \
    "sh -c 'eval \"gh api repos/o/r/pulls -f head=fix1-parent\"'" "bash -c 'echo \"gh api repos/o/r/pulls -f head=fix1-parent\" | sh'" \
    "n=\`gh api -X POST repos/o/r/pulls -f head=fix2-child\`"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 2: a REST create nested a shell level deeper or in a backquote is refused ($c)" "2" "$rc"
done
out=$(hookj "gh api repos/o/r/pulls -ifhead=fix2-child -X POST"); rc=$?
case "$rc:$out" in "2:"*"short-flag cluster"*) report "check-pre-pr LOOP201 round 2: a shorthand cluster carrying the head field blocks" 0 ;; *) report "check-pre-pr LOOP201 round 2: cluster -ifhead (got $rc: $out)" 1 ;; esac
# the fail-closed paths: a REST create the lexer cannot read (an unpaired quote), and one over 64 KB
out=$(hookj "gh api repos/o/r/pulls -f head=fix2-child -f \"title=x"); rc=$?
case "$rc:$out" in "2:"*"could not be read"*|"2:"*"could not evaluate (find the tree"*) report "check-pre-pr LOOP201 round 2: a REST create the lexer cannot read blocks" 0 ;; *) report "check-pre-pr LOOP201 round 2: unreadable REST create (got $rc: $out)" 1 ;; esac
pad201=$(awk 'BEGIN { for (i = 0; i < 7000; i++) printf "word%05d ", i }')
out=$(hookj "gh api repos/o/r/pulls -f head=fix2-child -f \"body=$pad201\""); rc=$?
case "$rc:$out" in "2:"*"names gh api and pulls"*) report "check-pre-pr LOOP201 round 2: a REST create over 64 KB blocks unread" 0 ;; *) report "check-pre-pr LOOP201 round 2: over-cap REST create (got $rc: ${out:0:300})" 1 ;; esac
# boundedness: a ~57 KB REST create (520 fields of 100 characters each) is read word by word and gated on its head (it
# passes on the stamped head). Measured about 1.4 s on the dev host; bound 5 s (about 3.5x), so a quadratic regression
# (the cost growing with the square of the length) breaks it
pad201=$(awk 'BEGIN { v = sprintf("%0100d", 0); for (i = 0; i < 520; i++) printf " -f k%04d=%s", i, v }')
hookcpu "gh api repos/o/r/pulls -f head=fix2-child$pad201"; t201=$cpu   # LOOP336: CPU seconds (hookcpu), not wall clock
{ [ "$rc" -eq 0 ] && hr_le "$t201" 5; }; report "check-pre-pr LOOP201 round 2: a ~57 KB REST create is read in bounded time (rc $rc, ${t201}s; bound 5 s)" $?
# a heredoc body a shell may run but the lexer cannot read (a function definition) is read line by line: a body that
# only mentions gh, api and pulls passes (it was refused at 854ae64), one whose line runs gh api on pulls is refused
out=$(hookj "cat > f.sh <<'EOF'${nl}f() { x gh; y api; z pulls; }${nl}EOF${nl}bash f.sh"); rc=$?
check_eq "check-pre-pr LOOP201 round 2: an unreadable heredoc body that only mentions gh api pulls passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
out=$(hookj "bash <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls -f head=fix1-parent${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP201 round 2: an unreadable heredoc body fed to bash that runs gh api on pulls is refused" "2" "$rc"
# LOOP201 fix round 3: a heredoc body strip_data_heredocs keeps (fed to bash, or `cat > f.sh` then run) that the lexer
# cannot read as a whole is read line by line: each line that runs gh api on pulls -- gh after any non-word character,
# a case arm's `x) gh` too, backslash-newlines joined -- is read by its method, and one that cannot be lexed fails closed
# (a body fed to python is dropped as data by strip_data_heredocs: the hook header's known limit)
for c in "bash <<'EOF'${nl}case x in${nl}  x) gh api repos/o/r/pulls -f head=fix1-parent ;;${nl}esac${nl}EOF" \
    "bash <<'EOF'${nl}gh api \\${nl}repos/o/r/pulls -f head=fix1-parent${nl}EOF" \
    "cat > f.sh <<'EOF'${nl}case x in x) gh api repos/o/r/pulls -f head=fix1-parent ;; esac${nl}EOF${nl}bash f.sh" \
    "cat > f.sh <<'EOF'${nl}f() { :; }${nl}gh api \\${nl}repos/o/r/pulls -f head=fix1-parent${nl}EOF${nl}bash f.sh"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 3: a heredoc body that runs gh api on pulls is refused ($c)" "2" "$rc"
done
out=$(hookj "bash <<'EOF'${nl}gh api repos/o/r/pulls --jq length${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP201 round 3: a readable GET in a heredoc fed to bash passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
# a flagged line of an unreadable body is judged by its method: a GET listing passes, kept or fed to bash (both were
# refused at cde1754)
for c in "cat > s.sh <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls --jq length${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls --jq length${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 3: a GET line in an unreadable heredoc body passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP201 fix round 4: a flagged line of an unreadable body is judged as a whole (a leading case-arm pattern and a
# trailing ;; dropped), so a GET in a $( ), a for loop, a case arm, an echo of usage text and a backslash-continued
# $( ) GET pass (each was refused at 2068231); a line is flagged by words, so a quoted `;` no longer hides pulls
for c in "n=\$(gh api repos/o/r/pulls --jq length)" "for p in \$(gh api repos/o/r/pulls --jq '.[].number'); do echo \$p; done" \
    "case \$1 in${nl}  l) gh api repos/o/r/pulls --jq length ;;${nl}esac" \
    "n=\$(gh api \\${nl}repos/o/r/pulls --jq length)"; do
    out=$(hookj "cat > s.sh <<'EOF'${nl}f() { :; }${nl}$c${nl}EOF"); rc=$?
    check_eq "check-pre-pr LOOP201 round 4: a GET or a mention line in an unreadable heredoc body passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
for c in "bash <<'EOF'${nl}case x in${nl}  x) gh api -f 'title=a; b' repos/o/r/pulls -f head=fix1-parent ;;${nl}esac${nl}EOF" \
    "bash <<'EOF'${nl}case x in${nl}  x) gh api -X POST repos/o/r/pulls -f head=fix1-parent ;;${nl}esac${nl}EOF" \
    "cat > s.sh <<'EOF'${nl}f() { :; }${nl}x=\$(gh api -X POST repos/o/r/pulls -f head=fix1-parent)${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 4: a REST create line in an unreadable heredoc body is refused ($c)" "2" "$rc"
done
# LOOP201 fix round 5: the union rule. A flagged line is ALSO read quote-blind from its gh ... api on, so a `(` the
# line does not close, or a quote opened on an earlier line, cannot hide a create (each passed at 1cfda1b)
for c in "cat > s.sh <<'EOF'${nl}f() { :; }${nl}(${nl}gh api repos/o/r/pulls -f head=fix1-parent)${nl}EOF" \
    "bash <<'EOF'${nl}case x in${nl}  x)${nl}(${nl}gh api repos/o/r/pulls -f head=fix1-parent) ;;${nl}esac${nl}EOF" \
    "cat > s.sh <<'EOF'${nl}f() { :; }${nl}x='a${nl}b'; gh api repos/o/r/pulls -f head=fix1-parent  # don't${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}gh api -X POST repos/o/r/pulls -f head=fix1-parent  # step 2)${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}( cd .${nl}gh api -X POST repos/o/r/pulls -f head=fix1-parent )${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}x=\$(${nl}gh api -X POST repos/o/r/pulls -f head=fix1-parent)${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}gh api -X POST repos/o/r/pulls -f head=fix1-parent || exit 1 )${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls -f title=Fix\\) -f head=fix1-parent${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls -f head=fix1-parent -f title=x\\)${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 5: a create behind an unclosed ( or a quote from an earlier line is refused ($c)" "2" "$rc"
done
# the accepted residual of the quote-blind reading: in a body the lexer cannot read, echoed usage text that spells a
# REST create is refused too (fail closed; it passed at 1cfda1b)
out=$(hookj "cat > s.sh <<'EOF'${nl}f() { :; }${nl}echo \"usage: gh api -X POST repos/o/r/pulls -f head=x\"${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP201 round 5: echoed REST-create text in an unreadable heredoc body is refused (accepted residual)" "2" "$rc"
out=$(hookj "cat > s.sh <<'EOF'${nl}f() { :; }${nl}printf '%s\\n' 'gh api -X POST repos/o/r/pulls (later)'${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP201 round 5: printf'd REST-create text in an unreadable heredoc body is refused (accepted residual)" "2" "$rc"
# fix round 6: in an unreadable body every `gh ... api` stretch (to the next blank-preceded | || && ; > <, the next gh,
# or the end of the line) is judged quote-blind, comment lines included, so a quote opened on an earlier line cannot
# hide a line through the comment skip, a GET in an earlier call on the line cannot hide a field, and a field before a
# quoted `|` is still in the stretch (each passed at 43f80f0). A real `#` comment spelling a REST create is refused too
# (the accepted residual; round 5 let it pass)
for c in "bash <<'EOF'${nl}f() { :; }${nl}case x in${nl}  x)${nl}x='a${nl}#'; gh api repos/o/r/pulls -f head=fix1-parent${nl}  ;;${nl}esac${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}x='a${nl}b'; gh api -X GET repos/o/r/pulls/1; gh api repos/o/r/pulls -f head=fix1-parent # don't${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}x=\"${nl}# \$(gh api -X POST repos/o/r/pulls -f head=fix1-parent)\"${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls -f head=fix1-parent -f 'title=a|b'${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}  # gh api -X POST repos/o/r/pulls -f head=x${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 6: a REST create stretch in an unreadable body is refused ($c)" "2" "$rc"
done
# fix round 7: a quote-state pass over an unreadable body; a line that runs gh api on pulls inside a quote opened on an
# earlier line, or across a quote boundary, fails closed with its own message (both passed at 251731c). The round-5
# and round-6 multi-line-quote rows above stay pinned; a single-line GET next to an unrelated multi-line quote passes
for c in "bash <<'EOF'${nl}f() { :; }${nl}case x in${nl}  x)${nl}x='a${nl}b'; gh api repos/o/r/pulls -f head=fix1-parent # not -X GET, don't${nl}  ;;${nl}esac${nl}EOF" \
    "bash <<'EOF'${nl}f() { :; }${nl}case x in${nl}  x)${nl}x='a${nl}b'; gh api -f title='a ; b' repos/o/r/pulls -f head=fix1-parent # don't${nl}  ;;${nl}esac${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"sits in a multi-line quote, so it cannot be read"*) report "check-pre-pr LOOP201 round 7: a gh api pulls line closing a quote from an earlier line fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP201 round 7: multi-line quote ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "bash <<'EOF'${nl}f() { :; }${nl}x='a${nl}b'${nl}gh api repos/o/r/pulls --jq length${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP201 round 7: a single-line GET next to an unrelated multi-line quote passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
# a later command's flag is not a field of the gh api call: these read-only listings pass (refused at 43f80f0)
for c in "gh api repos/o/r/pulls --jq '.[].head.ref' | grep -F main" "gh api repos/o/r/pulls > prs.json && rm -f old.json" \
    "gh api repos/o/r/pulls --jq length | sort -f" "b=\$(gh api repos/o/r/pulls --jq '.[].number' | grep -F \"\$1\")" \
    "gh api repos/o/r/pulls --jq '.[].number' | cut -f 1"; do
    out=$(hookj "cat > s.sh <<'EOF'${nl}f() { :; }${nl}$c${nl}EOF"); rc=$?
    check_eq "check-pre-pr LOOP201 round 6: a GET piped or chained to a command with -f passes in an unreadable body ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# I1: an endpoint that is an expansion, with a field, is a REST create whose endpoint cannot be told (both passed at
# 43f80f0, at the top level); with no field and no POST it is a GET and passes, as does an issues endpoint
for c in "ep=repos/o/r/pulls; gh api \"\$ep\" -f head=fix2-child" "gh api \"\$EP\" -f head=fix2-child" "gh api \"repos/\$R/pulls\" -f head=fix2-child"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"endpoint is an expansion"*) report "check-pre-pr LOOP201 round 6: a REST call with fields to an expanded endpoint blocks ($c)" 0 ;; *) report "check-pre-pr LOOP201 round 6: expanded endpoint ($c) (got $rc: $out)" 1 ;; esac
done
for c in "gh api \"\$EP\" --jq length" "gh api \"repos/\$O/\$R/issues\" -f title=t"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 6: an expanded endpoint with no field, or a literal non-pulls one, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# fix round 7: the expanded-endpoint rule covers only an endpoint that could be repos/<o>/<r>/pulls, and the gh + api +
# expansion trigger is an extra reader, never a new refusal: a statuses POST, a function or case running a GET that the
# lexer cannot read, and an issues call over 64 KB pass (each was refused at 251731c)
for c in "gh api \"repos/\$R/statuses/\$SHA\" -f state=success" "gh api repos/o/r/statuses/\$SHA -f state=success" \
    "f() { gh api user --jq .login; }; f \"\$x\"" "case \$x in a) gh api user --jq .login;; esac"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 7: a non-pulls endpoint or an unreadable GET passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# fix round 8: --input takes its file as a value, and only the first positional word is the endpoint, so an issue
# create whose --input file is an expansion passes, with or without a data heredoc before it that mentions a REST
# create in prose (both were refused at 1ed44fe: the file was read as an expanded endpoint)
for c in "gh api -X POST repos/o/r/issues --input \"\${S:?}/loop323.json\" --jq .number" \
    "S=/x && python3 - \"\${S:?}\" <<'EOF'${nl}print('see gh api -X POST repos/o/r/pulls -f head=X')${nl}EOF${nl}gh api -X POST repos/o/r/issues --input \"\${S:?}/loop323.json\" --jq .number"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 8: an issue create with an expanded --input file passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# fix round 9: a letter cluster ending in a value-taking letter is that flag, and a literal .../pulls in any positional
# word counts, so the cluster's value cannot hide the endpoint (the -iX and -iH rows passed at e13c331)
for c in "gh api -iX POST repos/o/r/pulls -f head=fix1-parent" "gh api -iH 'Accept: x' repos/o/r/pulls -f head=fix1-parent" \
    "gh api -iF head=fix1-parent repos/o/r/pulls"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP201 round 9: a cluster ending in a value-taking letter is read as that flag ($c)" 0 ;; *) report "check-pre-pr LOOP201 round 9: cluster ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "gh api -X POST repos/o/r/issues --input \"\${S:?}/x.json\""); rc=$?
check_eq "check-pre-pr LOOP201 round 9: an issue create with an expanded --input file still passes" "0" "$rc"
# fix round 10: a cluster is read from the left, as pflag reads it: the first value-taking letter takes the rest of the
# cluster as its glued value, and the next word only when it is the last letter (the three refused rows passed at 20198d5)
for c in "gh api -iqX repos/o/r/pulls -f head=fix1-parent" "gh api -iHX repos/o/r/pulls -f head=fix1-parent" "gh api -iqf repos/o/r/pulls -f head=fix1-parent"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP201 round 10: a cluster's glued value never consumes the endpoint ($c)" 0 ;; *) report "check-pre-pr LOOP201 round 10: glued cluster ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "gh api -iq .x repos/o/r/pulls"); rc=$?
check_eq "check-pre-pr LOOP201 round 10: a GET with a clustered -q value passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
out=$(hookj "gh api -X POST repos/o/r/pulls --input \"\$F\""); rc=$?
case "$rc:$out" in "2:"*"--input"*) report "check-pre-pr LOOP201 round 8: a REST create with an expanded --input file still blocks" 0 ;; *) report "check-pre-pr LOOP201 round 8: expanded --input on pulls (got $rc: $out)" 1 ;; esac
pad207=$(awk 'BEGIN { for (i = 0; i < 7000; i++) printf "word%05d ", i }')
# (LOOP335: timed too. Over the cap the prefilter and the ordered-words copies delete characters from the whole
# command; bash 3.2's ${s//[class]/} costs about the square of the length per match and this row spun for hours.
# Measured about 4.8 s CPU on the dev host under bash 3.2; bound 15 s CPU)
hookcpu "gh api repos/o/r/issues -f body=\"\$HOME $pad207\""
check_eq "check-pre-pr LOOP201 round 7: an issues call with an expansion over 64 KB passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: ${out:0:300}" >&2
hr_le "$cpu" 15; report "check-pre-pr LOOP335: a ~70 KB command over the cap is read in bounded time (${cpu}s CPU; bound 15 s)" $?
# LOOP335 rework (B1): a command holding multibyte characters went to the plain bash 3.2 expansion, about 7 s CPU at 3 KB and
# over 86 s at 7 KB (a hook that outlives its timeout lets the command through). A brace-spelled create (it blocks) with a
# body of words holding an e-acute: measured 0.42 s CPU at 3 KB (bound 4 s) and 5.7 s CPU at 70 KB (bound 20 s)
mb3=$(awk 'BEGIN { for (i = 1; i <= 280; i++) printf "caf\303\251 w%d ", i }')
hookcpu "{gh,pr} create --title t --body \"$mb3\""
case "$rc" in 2) report "check-pre-pr LOOP335: a ~3 KB brace-spelled create with multibyte text blocks" 0 ;; *) report "check-pre-pr LOOP335: 3 KB multibyte create (got $rc: ${out:0:200})" 1 ;; esac
hr_le "$cpu" 4; report "check-pre-pr LOOP335: ...and is read in bounded time (${cpu}s CPU; bound 4 s)" $?
mb70=$(awk 'BEGIN { for (i = 1; i <= 5900; i++) printf "caf\303\251 w%d ", i }')
hookcpu "{gh,pr} create --title t --body \"$mb70\""
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP335: a ~70 KB brace-spelled create with multibyte text blocks unread" 0 ;; *) report "check-pre-pr LOOP335: 70 KB multibyte create (got $rc: ${out:0:200})" 1 ;; esac
hr_le "$cpu" 20; report "check-pre-pr LOOP335: ...and is read in bounded time (${cpu}s CPU; bound 20 s)" $?
# LOOP335 rework 1b: under the cap a non-ASCII command over 16 KB is lexed under a time box that ends 20 s into the hook
# (_JUR_LEX_SECS in lib/jurisdiction.sh); a lex it stops, or does not start, returns 3 and every caller blocks on it.
# MAXINE_AGENTS_TEST_LEX_SECS=0 spends the budget up front: a ~29 KB create in each spelling blocks, and a non-ASCII command
# that names no gh pr passes, unlexed, as it always did
mbc=$(awk 'BEGIN { for (i = 1; i <= 2500; i++) printf "caf\303\251 w%d ", i }')
export MAXINE_AGENTS_TEST_LEX_SECS=0
for c in "{gh,pr} create --title t --body \"$mbc\"" "gh pr create --head fix2-child --title t --body \"$mbc\"" \
    "gh api repos/o/r/pulls -f head=fix2-child -f body=\"$mbc\""; do
    hookcpu "$c"
    case "$rc:$out" in "2:"*"could not"*) report "check-pre-pr LOOP335: with the lex budget spent, a ~29 KB non-ASCII create blocks ($(printf '%s' "$c" | cut -c1-24)...)" 0 ;; *) report "check-pre-pr LOOP335: lex budget spent ($(printf '%s' "$c" | cut -c1-24)...) (got $rc: ${out:0:200})" 1 ;; esac
done
hookcpu "git commit -m \"$mbc\""
check_eq "check-pre-pr LOOP335: with the lex budget spent, a ~29 KB non-ASCII command that names no gh pr passes" "0" "$rc"
unset MAXINE_AGENTS_TEST_LEX_SECS
# the same create with the budget as shipped: it blocks, in bounded time (measured 4.4 s CPU on the dev host; bound 20 s)
hookcpu "{gh,pr} create --title t --body \"$mbc\""
case "$rc" in 2) report "check-pre-pr LOOP335: a ~29 KB non-ASCII create blocks under the shipped lex budget" 0 ;; *) report "check-pre-pr LOOP335: 29 KB non-ASCII create (got $rc: ${out:0:200})" 1 ;; esac
hr_le "$cpu" 20; report "check-pre-pr LOOP335: ...in bounded time (${cpu}s CPU; bound 20 s)" $?
# rework 1b, the call-site audit: macOS awk in a UTF-8 locale fails (`towc: multibyte conversion failure`) on a non-ASCII
# text of a few KB, and the ordered-words fallback read `$'\x67h' pr create` as no create -- that create, with an 8 KB
# e-acute body, exited 0 ungated on an unstamped head. The escape-decoded copies (_cpp_unread_words) now read it; a command
# that names no gh pr still passes
mb8=$(awk 'BEGIN { for (i = 1; i <= 800; i++) printf "caf\303\251 w%d ", i }')
hookcpu "\$'\\x67h' pr create --head fix1-parent --title t --body \"$mb8\""
case "$rc:$out" in "2:"*"could not"*) report "check-pre-pr LOOP335: an escape-spelled create with an 8 KB non-ASCII body the lexer cannot read blocks" 0 ;; *) report "check-pre-pr LOOP335: escape-spelled create, unreadable body (got $rc: ${out:0:200})" 1 ;; esac
hookcpu "git log --oneline; echo \"\$HOME $mb8\""
check_eq "check-pre-pr LOOP335: an 8 KB non-ASCII command the lexer cannot read that names no gh pr passes" "0" "$rc"
# rework 2 (C-I1): gh then pr counts only in one simple command, and a plain subcommand spelled there passes; prose in a
# commit message, `gh pr comment` and `gh pr view` with an unreadable non-ASCII tail pass again (1b blocked all three)
for c in "git commit -m \"docs: how gh lists a pr (#12) $mb8\"" "gh pr comment 5 --body \"Done (see #12). $mb8\"" "gh pr view 5; echo \"\$HOME $mb8\""; do
    hookcpu "$c"
    { [ "$rc" -eq 0 ] && hr_le "$cpu" 10; }; r=$?; report "check-pre-pr LOOP335: an unreadable non-ASCII command that runs no create passes ($(printf '%s' "$c" | cut -c1-28)...; rc $rc, ${cpu}s CPU, bound 10 s)" $r
done
# The rows below assume this platform's awk cannot read the 8 KB non-ASCII body (macOS awk in a UTF-8 locale); GNU awk,
# mawk and any awk under LC_ALL=C read it. One probe decides: the hook's own lexer, in this locale, over a row's command.
mb8_unread=0
printf '%s' "a=gh; \$a pr create --head fix1-parent --title t --body \"$mb8\"" | awk -f "$plugin_root/lib/shell-words.awk" >/dev/null 2>&1 || mb8_unread=1
# ...while a subcommand slot the command does not spell plainly still blocks, with a message that does not call it a create
# (where awk reads the body, the lexer's own refusal of the spelled word blocks it instead)
for c in "gh pr \"\$SUB\" --head fix1-parent --body \"$mb8\"" "gh pr \$'cr\\x65ate' --head fix1-parent --body \"$mb8\""; do
    hookcpu "$c"
    case "$mb8_unread:$rc:$out" in
        (?":2:"*"names gh pr with a character that could spell its subcommand"*"not shown to run gh pr create"*) r=0 ;;
        ("0:2:"*"the word after gh pr is spelled with an escape, expansion or pattern"*) r=0 ;;
        (*) r=1 ;;
    esac
    [ "$r" -eq 0 ] && report "check-pre-pr LOOP335: an unreadable gh pr with a spelled subcommand slot blocks ($(printf '%s' "$c" | cut -c1-22)...)" 0 || report "check-pre-pr LOOP335: spelled slot ($(printf '%s' "$c" | cut -c1-22)...) (got $rc: ${out:0:240})" 1
done
# and every create spelling the security pass checked still blocks with that tail (a backslash-newline inside gh, pr, create)
for c in "gh pr create --head fix1-parent --title t" "bash -c 'gh pr create --head fix1-parent --title t'" "eval 'gh pr create --head fix1-parent --title t'" \
    "\$'\\x67\\x68' \$'\\x70\\x72' create --head fix1-parent --title t" "gh pr \$(echo create) --head fix1-parent --title t" \
    "echo 'gh pr create --head fix1-parent --title t' | sh" "g\\${nl}h pr create --head fix1-parent --title t" "gh p\\${nl}r create --head fix1-parent --title t" \
    "gh pr cr\\${nl}eate --head fix1-parent --title t" "gh\${IFS}pr\${IFS}create --head fix1-parent --title t" "/usr/local/bin/gh pr create --head fix1-parent --title t" \
    "gh pr cr\"\"eate --head fix1-parent --title t" "gh -R o/r pr create --head fix1-parent --title t" "a=gh; \$a pr create --head fix1-parent --title t"; do
    case "$mb8_unread:$c" in
        ("0:a=gh; "*) echo "note - not asserted here: '$c' with the 8 KB non-ASCII body is blocked only where awk cannot read the body, and this awk reads it"; continue ;;
    esac
    hookcpu "$c --body \"$mb8\""
    { [ "$rc" -eq 2 ] && hr_le "$cpu" 10; }; r=$?; report "check-pre-pr LOOP335: a create spelled $(printf '%s' "$c" | tr '\n' '~' | cut -c1-30)... with an unreadable non-ASCII body blocks (rc $rc, ${cpu}s CPU)" $r
done
out=$(hookj "cat > s.sh <<'EOF'${nl}f() { :; }${nl}gh api repos/o/r/pulls -f head=fix2-child -f \"title=x${nl}EOF"); rc=$?
case "$rc:$out" in "2:"*"cannot be read"*) report "check-pre-pr LOOP201 round 4: a flagged line that cannot be lexed, in an unreadable body, fails closed" 0 ;; *) report "check-pre-pr LOOP201 round 4: unlexable flagged line (got $rc: $out)" 1 ;; esac
# the gh pr create reader is skipped only through a gh api call in command position: a find -exec gh api, then a
# second -exec gh pr create after the `\;`, is read and refused (it passed at cde1754)
out=$(hookj "find . -maxdepth 0 -exec gh api repos/o/r/pulls/5 \\; -exec gh pr create --head fix1-parent \\;"); rc=$?
check_eq "check-pre-pr LOOP201 round 3: a gh pr create after a find -exec gh api is refused" "2" "$rc"
# LOOP201: the wrapper and spelling shapes the card lists, each pinned as gated (all were already gated at
# 2fb08ef: LOOP228/LOOP259/LOOP260), on an unstamped --head so a pass would be a bypass; and their mentions
# (echo, a commit message, a data heredoc in one payload) pass
for c in "env -C /x gh pr create --head fix1-parent" "env --chdir=/x gh pr create --head fix1-parent" "timeout 60 gh pr create --head fix1-parent" \
    "nice gh pr create --head fix1-parent" "stdbuf -oL gh pr create --head fix1-parent" "sudo -u me gh pr create --head fix1-parent" \
    "/usr/bin/env gh pr create --head fix1-parent" "xargs gh pr create --head fix1-parent" "gh -R o/r pr create --head fix1-parent" \
    "gh --repo o/r pr create --head fix1-parent" "gh pr cre''ate --head fix1-parent" "bash -c 'gh pr cr\\eate --head fix1-parent'" \
    "bash -c 'gh pr cr\"\"eate'" "bash <<< 'gh pr create --head fix1-parent'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201: a card shape is gated ($c)" "2" "$rc"
done
for c in "echo gh pr create --head fix1-parent" "git commit -m \"gh pr create --head fix1-parent\"" "cat <<'EOF'${nl}gh pr create --head fix1-parent${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201: a mention still passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# a create the matcher sees but the lexer does not see at the top level (after a data heredoc, inside a
# substitution) is not gated on the cwd's HEAD: the lexer reads the raw command, so a heredoc before
# the create is read through, and a create inside $( ) blocks. hookj escapes the newlines into JSON.
hd="cat <<EOF >/dev/null${nl}x${nl}EOF${nl}"
out=$(hookj "${hd}gh pr create --head fix1-parent --title t"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr tests-green alone: a data heredoc before the create does not hide its --head" 0 ;; *) report "check-pre-pr tests-green alone: heredoc + --head (got $rc: $out)" 1 ;; esac
out=$(hookj "${hd}gh pr create --head fix2-child --head fix1-parent --title t"); rc=$?
case "$rc:$out" in "2:"*"--head is given 2 times"*) report "check-pre-pr tests-green alone: a data heredoc before a repeated --head still blocks" 0 ;; *) report "check-pre-pr tests-green alone: heredoc + repeated --head (got $rc: $out)" 1 ;; esac
out=$(hookj "${hd}gh pr create -dHfix1-parent --title t"); rc=$?
case "$rc:$out" in "2:"*"clustered short flag"*) report "check-pre-pr tests-green alone: a data heredoc before a clustered -H still blocks" 0 ;; *) report "check-pre-pr tests-green alone: heredoc + cluster (got $rc: $out)" 1 ;; esac
out=$(hookj "${hd}gh pr create --head fix2-child --title t"); rc=$?
check_eq "check-pre-pr tests-green alone: a data heredoc before one --head naming the stamped head passes" "0" "$rc"
for c in "X=\$(gh pr create --head fix1-parent --title t)" "gh pr create --title \"\$(gh pr create --head fix1-parent)\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"inside a substitution"*) report "check-pre-pr tests-green alone: a create inside a substitution blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: substitution ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "gh pr create --title t && gh pr create --head fix1-parent"); rc=$?
case "$rc:$out" in "2:"*"runs gh pr create 2 times"*) report "check-pre-pr tests-green alone: two creates in one command block" 0 ;; *) report "check-pre-pr tests-green alone: two creates (got $rc: $out)" 1 ;; esac
# LOOP259: the tests-green leg alone counts a quoted, quote-split or escaped second create too
for c in "gh pr create --title t; gh p'r' create --title u" "gh pr \"create\" --title t && gh pr cr''eate --head fix1-parent" \
    "gh pr create --title t; gh pr \$'create' --title u" "gh pr create --title t && gh pr c\\reate --head fix1-parent"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create 2 times: one PR create per command"*) report "check-pre-pr tests-green alone: a quoted second create blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: quoted second create ($c) (got $rc: $out)" 1 ;; esac
done
# ...and a LONE create spelled so is gated like the plain one: on the stamped cwd HEAD it passes, on an
# unstamped --head it blocks. Before LOOP259 every one of these ran ungated (exit 0, nothing read): the
# gate-entry prefilter wanted the plain text create/new, and the matcher read a quoted pr/create as a gap.
for c in "gh p'r' create --title t" "gh pr \"create\" --title t" "gh pr \$'create' --title t" "gh pr c\\reate --title t"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: one quoted create is gated on the stamped head and passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
for c in "gh p'r' create --head fix1-parent --title t" "gh pr \"create\" --head fix1-parent --title t" "gh pr cr''eate --head fix1-parent --title t" \
    "gh pr n''ew --head fix1-parent --title t" "gh pr \$'create' --head fix1-parent --title t" "gh \$'pr' create --head fix1-parent --title t" \
    "gh pr \$\"create\" --head fix1-parent --title t" "gh pr \$'new' --head fix1-parent --title t" "gh pr cr\$''eate --head fix1-parent --title t" \
    "gh pr c\\reate --head fix1-parent --title t" "gh p\\r create --head fix1-parent --title t" "gh pr n\\ew --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr tests-green alone: one quoted or escaped create on an unstamped head blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: lone quoted create, unstamped ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP260 (#459): gh pr create behind a word the matcher does not list as a wrapper (ionice, flock <file>, doas,
# caffeinate, setsid, chronic) is a top-level run the lexer read as a mention, and a mention run was "no
# create", so a lone one exited 0 ungated on an unstamped head, where the same create in command position
# blocks. The run is now a create the gate cannot place -- what an unlisted command does with its arguments is
# unknown (ssh and docker exec run them elsewhere) -- so it blocks, fail closed, before any stamp is read,
# unless the segment's command word is a data-only command (_cpp_data_cw: echo, printf, grep, cat ...), whose
# arguments are text. fix3-solo holds no tests-green stamp (the control row proves the head is unstamped).
git checkout -q fix3-solo
out=$(hookj "gh pr create --title t"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP260: control -- a plain create on the unstamped head blocks on the stamp" 0 ;; *) report "check-pre-pr LOOP260: control (got $rc: $out)" 1 ;; esac
for c in "ionice gh pr create --title t" "flock /tmp/x gh pr create --title t" "doas gh pr create --title t" "caffeinate gh pr create --title t" \
    "ionice -c 3 gh pr create --title t" "cd . && setsid gh pr create --title t" "X=1 chronic gh pr create --title t" "/usr/bin/ionice gh pr new --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"outside command position"*"does not read as a wrapper"*) report "check-pre-pr LOOP260: a create behind an unlisted wrapper on an unstamped head blocks ($c)" 0 ;; *) report "check-pre-pr LOOP260: unlisted wrapper ($c) (got $rc: $out)" 1 ;; esac
done
# ...while a mention that is only data (the segment's command word reads its arguments, never runs them)
# passes unread, stamp or no stamp: an unquoted echo or printf argument, a quoted grep or git log pattern, a
# heredoc body that mentions it
for c in "echo gh pr create" "printf '%s\\n' gh pr create" "echo gh pr create --title t > notes.txt" "grep 'gh pr create' notes.txt" "git log --grep 'gh pr create'" \
    "cat <<EOF${nl}ionice gh pr create --title t${nl}EOF${nl}" \
    "if true; then echo gh pr create --title t; fi" "for x in a; do echo gh pr create; done" "while false; do printf %s gh pr create; done" "! grep gh pr create notes.txt" \
    "time echo gh pr create" "env echo gh pr create" "nohup cat gh pr create" "sudo grep gh pr create notes.txt" "command echo gh pr create" \
    "man gh pr create" "ls gh pr create" "which gh pr create" "\"echo\" gh pr create" "cd . && time echo gh pr create"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP260: a data mention passes on the unstamped head ($(printf '%s' "$c" | tr '\n' '|'))" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
git checkout -q fix2-child
# a quoted --body that mentions it is text beside one gated create: on the stamped head it passes
for c in "gh pr create --title t --body 'gh pr create'" "gh pr create --title t --body 'ionice gh pr create --title u'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP260: a quoted --body mentioning a create passes on the stamped head ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# a second create behind an unlisted wrapper, before or after a gated one on the stamped head, blocks too
for c in "gh pr create --title t; ionice gh pr create --title u" "flock /tmp/x gh pr create --title t && gh pr create --title u" "gh pr create --title t | cat; doas gh pr create --title u"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"outside command position"*"does not read as a wrapper"*) report "check-pre-pr LOOP260: a second create behind an unlisted wrapper blocks ($c)" 0 ;; *) report "check-pre-pr LOOP260: second create behind a wrapper ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP260 rework (security review I1): behind an unlisted wrapper a QUOTED or escaped gh is gh too (`ionice "gh" pr
# create`, `'gh'`, `g''h`, `\gh`, `$'gh'`): the mention reader took only a plain word as gh, so these ran ungated
# (exit 0). They are now decoded like a command word (_cpp_lit) and block on one of the fail-closed paths: the
# mention block, the run-dir resolver's "spelled plainly" (LOOP161), or the esc block for a gh spelled with a
# brace, pattern or expansion (`ionice {gh,pr} create`, `ionice ~/bin/gh pr create`, `ionice g\$()h pr create`:
# LOOP259's rule, kept in the mention reader). Also the data mention stays free (`echo "gh" pr create`).
git checkout -q fix3-solo
for c in "ionice \"gh\" pr create --title t" "ionice 'gh' pr create --title t" "ionice g''h pr create --title t" "ionice \\gh pr create --title t" \
    "ionice \$'gh' pr create --title t" "echo x; ionice \"gh\" pr create --title t" "ionice {gh,pr} create --title t" "ionice ~/bin/gh pr create --title t" \
    "ionice g\$()h pr create --title t" "flock /tmp/x \"gh\" pr new --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"outside command position"*|"2:"*"spelled plainly"*|"2:"*"escape, expansion or pattern"*) report "check-pre-pr LOOP260 I1: a quoted or escaped gh behind an unlisted wrapper blocks ($c)" 0 ;; *) report "check-pre-pr LOOP260 I1: quoted gh behind a wrapper ($c) (got $rc: $out)" 1 ;; esac
done
for c in "echo \"gh\" pr create" "echo 'gh' pr create --title t" "printf '%s' g''h pr create"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP260 I1: a quoted gh in a data mention passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP260 rework (I2): a quoted string that runs a create, handed to a command that runs it through a shell
# without being one (`flock -c`, `script -qc`, `su -c`, `watch`, `ssh`), passed as data. The rule is narrow
# (the broad one, "any quoted create-string behind a non-data command word", would block `git commit -m 'gh pr
# create'` and `gh pr create --body 'gh pr create'`): a string that runs a create blocks when it follows a -c /
# --command flag (or a short cluster ending in c: -qc) of a command word that is not a data command, or is any
# argument of ssh or watch. Rows prove each shape, and that the everyday data uses still pass.
for c in "flock /tmp/x -c 'gh pr create --title t'" "flock -c 'gh pr create --title t' /tmp/x" "flock /tmp/x -c \"gh pr create --title t\"" \
    "script -qc 'gh pr create --title t' /dev/null" "su -c 'gh pr create --title t' me" "watch -n1 'gh pr create --title t'" "ssh host 'gh pr create --title t'" \
    "ssh -p 22 host \"cd r && gh pr create --title t\"" "python3 -c 'import os; os.system(\"gh pr create --title t\")'" "flock /tmp/x --command 'gh pr new --title t'" \
    "cd . && flock /tmp/x -c 'gh pr create --title t'" "timeout 5 ssh host 'gh pr create --title t'" "setsid script -qc 'gh pr create --title t' /dev/null"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"handed to"*"may run it"*) report "check-pre-pr LOOP260 I2: a create-string after -c, or given to ssh/watch, blocks ($c)" 0 ;; *) report "check-pre-pr LOOP260 I2: shell-running command ($c) (got $rc: $out)" 1 ;; esac
done
# behind a keyword the run-dir resolver (LOOP161) refuses the shape first; either way exit 2, never ungated
out=$(hookj "if true; then ssh host 'gh pr create --title t'; fi"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP260 I2: an ssh create-string behind a keyword blocks (the resolver or the string rule)" 0 ;; *) report "check-pre-pr LOOP260 I2: keyword + ssh string (got $rc: $out)" 1 ;; esac
for c in "git commit -m 'gh pr create --title t'" "gh pr comment 5 --body 'run gh pr create --title t'" "grep -c 'gh pr create' notes.txt" "wc -c 'gh pr create'" \
    "flock /tmp/x -c 'echo hi'" "ssh host 'gh pr view 5'" "watch -n1 'gh pr list --search create'" "git -c core.pager=cat log --grep 'gh pr create'" \
    "flock /tmp/x -c 'echo gh pr create'" "su -c 'gh pr list --search create' me" "env grep -c 'gh pr create' notes.txt" "time git commit -m 'gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP260 I2: a data string, or a -c string with no create, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# N2: a data command word is data only when bare: `./echo gh pr create` may be anything
for c in "./echo gh pr create --title t" "/bin/echo gh pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"outside command position"*) report "check-pre-pr LOOP260 N2: a path-prefixed data command word is not a data command ($c)" 0 ;; *) report "check-pre-pr LOOP260 N2: path-prefixed echo ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP260 round 3 (security I1): the glued forms of the same flag -- `--command='...'`, a cluster ending in c with
# its value glued (`-qc'...'`), a glued `-c'...'` -- carry the string in the flag word itself, where the "word
# before this one" rule did not see it, so script and su ran these ungated (exit 0 at 71c0d73). The value after
# `=` or after the c is read under the same rule (the resolved command word not a data command); glued to a shell
# (`bash -c'...'`) it is a string handed to a shell, as the unglued form was.
for c in "script -q --command='gh pr create --title t' /dev/null" "script -qc'gh pr create --title t' /dev/null" "su --command='gh pr create --title t' me" \
    "su -c'gh pr create --title t' me" "script -qc\"gh pr create --title t\" /dev/null" "env script -qc'gh pr new --title t' /dev/null" \
    "su -lc 'gh pr create --title t' me" "su -Plc'gh pr create --title t' me"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"handed to"*"may run it"*) report "check-pre-pr LOOP260 round 3: a create-string glued to -c/--command blocks ($c)" 0 ;; *) report "check-pre-pr LOOP260 round 3: glued -c ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "bash -c'gh pr create --title t'"); rc=$?
case "$rc:$out" in "2:"*"handed to a shell"*) report "check-pre-pr LOOP260 round 3: a create-string glued to a shell's -c blocks" 0 ;; *) report "check-pre-pr LOOP260 round 3: bash -c'...' (got $rc: $out)" 1 ;; esac
# ...and (N4) a cluster is letters only and at most three options long: `-Dfoo=abc` and `-Isrc` are one option with a
# glued value, not a cluster ending in c, so the string after them (or glued to them) is data
# (LOOP262: the letter bound is gone and the compiler is the exemption, so the `-Isrc` rows are on compiler words
# here; `mytool -Isrc '<create>'`, which passed under the bound, blocks below)
for c in "script -q --command='echo hi' /dev/null" "grep -c'gh pr create' notes.txt" "wc -c'gh pr create'" "script -qc'gh pr list --search create' /dev/null" "tar -czf 'gh pr create.tgz' x" \
    "gcc -Isrc 'gh pr create --title t'" "mytool -Dfoo=abc 'gh pr create --title t'" "cc -Isrc'gh pr create --title t'" "mytool -cq 'gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP260 round 3: a glued value with no create, on a data command, or after a non-cluster option, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP260 round 3 (security N1): a listed wrapper's value-taking options the table lacked (env -P/-L/-U/-a, sudo
# -T/-R/-c and the long forms) made the resolved command word land on the option's VALUE: `env -P echo ionice gh
# pr create` resolved echo (data) and passed (exit 0 at 71c0d73, 2 at 847d498)
for c in "env -P echo ionice gh pr create --title t" "env -L echo ionice gh pr create --title t" "sudo -T echo ionice gh pr create --title t" \
    "env -U echo ionice gh pr create --title t" "env -a echo ionice gh pr create --title t" "sudo -R echo ionice gh pr create --title t" "sudo -c echo ionice gh pr create --title t" \
    "sudo --user echo ionice gh pr create --title t" "sudo --command-timeout echo ionice gh pr create --title t" "env --argv0 echo ionice gh pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    # (an env option the run-dir resolver, LOOP161, does not read as valued is refused by it first, "does not
    # prove which directory": exit 2 either way, never an ungated create)
    case "$rc:$out" in "2:"*"outside command position"*"does not read as a wrapper"*|"2:"*"does not prove which directory"*) report "check-pre-pr LOOP260 round 3: a wrapper option's value is not the command word ($c)" 0 ;; *) report "check-pre-pr LOOP260 round 3: option value ($c) (got $rc: $out)" 1 ;; esac
done
for c in "env -P /bin echo gh pr create" "sudo -T 5 grep gh pr create notes.txt" "env -a x cat gh pr create" "sudo --user me echo gh pr create"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP260 round 3: a data command behind a valued wrapper option passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP262 (#463), the LOOP260 security review's notes N1-N3; every block row here exited 0 (ungated) on the hook at
# 17be35d, on this unstamped head; 14 of the 19 round-2 rows (the LOOP262 reviews of 52333f7: a create inside a
# function body, `$'!...'`, `\!gh\ pr\ create`, man's letter-led `-Pgh ...`) exited 0 at 52333f7 too, and the 6
# round-3 rows (a quote-split or escaped create in a value) at e52ce22.
# (1) A letter cluster of four or more options ending in c, spaced or glued, was not
# read as -c: the three-letter bound kept `-Isrc` from being a cluster. The bound is gone; the exemption is a BARE
# compiler or build tool as the command word (_cpp_build_cw), whose one-letter options take a glued value.
for c in "script -efqc 'gh pr create --title t' /dev/null" "script -efqc'gh pr create --title t' /dev/null" "script -efqc \"gh pr new --title t\" /dev/null" \
    "su -Pfmc 'gh pr create --title t' me" "flock -sxnc 'gh pr create --title t' /tmp/x" "env script -efqc 'gh pr create --title t' /dev/null" \
    "setsid script -efqc 'gh pr create --title t' /dev/null" "mytool -Isrc 'gh pr create --title t'" "mytool -Isrc'gh pr create --title t'" "./gcc -Isrc 'gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"handed to"*"may run it"*) report "check-pre-pr LOOP262: a create-string after a four-or-more-letter cluster ending in c blocks ($c)" 0 ;; *) report "check-pre-pr LOOP262: long -c cluster ($c) (got $rc: $out)" 1 ;; esac
done
# ...while a compiler's glued-value option, a cluster whose c is not last, one holding a non-letter, a data command,
# and a long -c string with no create in it pass (the everyday commands beside the rule)
for c in "gcc -Isrc 'gh pr create --title t'" "cc -Isrc'gh pr create --title t'" "clang -Isrc -o x 'gh pr create.c'" "gcc -static 'gh pr create.c'" "g++ -pedantic 'gh pr create.cc'" \
    "make -Isrc 'gh pr create'" "make -C 'gh pr create'" "script -efqc 'echo hi' /dev/null" "script -efqc 'gh pr list --search create' /dev/null" "script -efqc 'echo gh pr create' /dev/null" \
    "mytool -Dfoo=abc 'gh pr create --title t'" "mytool -abc=d 'gh pr create --title t'" "mytool -efqcx 'gh pr create --title t'" "grep -inwc 'gh pr create' notes.txt" \
    "git commit -m 'gh pr create --title t'" "gh pr comment 5 --body 'gh pr create --title t'" \
    "git grep -inwc 'gh pr create'" "git grep -nEic 'gh pr create --title t'" "git log --all -inEc 'gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP262: a compiler's -Isrc, a non-cluster, a data command, git's grep/log clusters or a create-free string passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (2) A listed wrapper's value-taking short option inside a letter cluster took no value word, so the resolved command
# word landed on the value (`env -iP echo ionice gh pr create`: echo, data, and the create behind ionice passed). A
# cluster is read as getopt reads it: the first value-taking letter takes the next word when it is last.
for c in "env -iP echo ionice gh pr create --title t" "env -iP echo ionice gh pr new --title t" "sudo -ET echo ionice gh pr create --title t" "sudo -Eu echo ionice gh pr create --title t" \
    "env -ia echo ionice gh pr create --title t" "env -iu echo ionice gh pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"outside command position"*"does not read as a wrapper"*|"2:"*"does not prove which directory"*) report "check-pre-pr LOOP262: a wrapper option's value inside a cluster is not the command word ($c)" 0 ;; *) report "check-pre-pr LOOP262: clustered option value ($c) (got $rc: $out)" 1 ;; esac
done
# ...and the data command the cluster's value word used to hide is read right (these blocked as "does not prove"
# before, the value taken for the command word): a cluster's last letter takes the next word. (An earlier letter
# takes the rest of the cluster, `-Pi` is -P with the value i, so no word is skipped; such a shape, `env -Pi echo
# gh pr create`, is matched by the command-shape pattern as a flag-and-value before gh and refused by the run-dir
# resolver on every version of the hook, so it is not pinned as a pass.)
for c in "env -iP /bin echo gh pr create" "sudo -ET 5 grep gh pr create notes.txt" "env -ia x cat gh pr create" "sudo -Eu me echo gh pr create"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP262: a data command behind a clustered valued option passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (3) A value a program hands to a shell as a command passed as data: an assignment of PAGER / GIT_PAGER / MANPAGER /
# EDITOR ... (wherever it stands), the key=value after `git -c` (any key; an alias's leading `!` dropped as git drops
# it), and man's pager (-P / --pager, spaced, glued or in a cluster). Each is read as the -c strings are.
for c in "PAGER='gh pr create --title t #' git log" "GIT_PAGER='gh pr create --title t #' git log" "MANPAGER='gh pr create --title t #' man ls" "GIT_EDITOR='gh pr create --title t #' git commit" \
    "EDITOR=\"gh pr create --title t #\" git commit --amend" "export PAGER='gh pr create --title t #'; git log" "env PAGER='gh pr create --title t #' git log" \
    "PAGER=gh\\ pr\\ create\\ --title\\ t\\ # git log" "cd . && PAGER='gh pr create --title t #' git log" "GIT_SSH_COMMAND='gh pr create --title t #' git fetch" \
    "man -P 'gh pr create --title t #' ls" "man --pager 'gh pr create --title t #' ls" "man -P'gh pr create --title t #' ls" "man --pager='gh pr create --title t #' ls" "man -aP 'gh pr create --title t #' ls" \
    "git -c core.pager='gh pr create --title t #' log" "git -c 'alias.x=!gh pr create --title t' x" "git -c alias.x='!gh pr create --title t' x" "git -c x='!gh pr create --title t' x" \
    "git -c core.editor='gh pr create --title t #' commit" "git -c \"core.pager=gh pr create --title t #\" log" "git -c pager.log='gh pr create --title t #' log" \
    "sudo git -c core.pager='gh pr create --title t #' log" "/usr/bin/git -c core.pager='gh pr create --title t #' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*"through a shell"*) report "check-pre-pr LOOP262: a pager, editor, alias or git -c value that runs a create blocks ($c)" 0 ;; *) report "check-pre-pr LOOP262: shell-run value ($c) (got $rc: $out)" 1 ;; esac
done
# ...while the ordinary values pass: a pager or editor name, a value with no create, an alias that is a mention, a
# quoted --grep or -m beside them
for c in "PAGER=less git log" "PAGER='less -R' git log --grep 'gh pr create'" "GIT_PAGER=cat git log --grep 'gh pr create'" "PAGER= git log" "PAGER=less man gh" \
    "git -c core.pager=cat log" "git -c core.pager=cat log --grep 'gh pr create'" "git -c core.pager='less -R' log" "git -c core.pager= log" "git -c alias.st=status st" \
    "git -c alias.x='!echo gh pr create' x" "git -c 'alias.x=!echo gh pr create' x" "GIT_PAGER=cat git log -c" "EDITOR=vim git commit -m 'gh pr create --title t'" \
    "man -P cat ls" "man -P 'less -R' gh" "man -P'less -R' ls" "man -Pcat ls" "man gh pr create"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP262: an ordinary pager, editor or git -c value passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP262 round 2 (the security review of 52333f7, I1/I2): the value was handed to the reader still wrapped in its
# shell quotes, so a create inside a function body was unread (`'f() { gh pr create; }; f'`: the reader saw a quoted
# word), `$'!...'` kept its `!`, and `\!gh\ pr\ create` kept its backslashes -- each ran ungated (exit 0 at 52333f7;
# git runs all of them). The value is now decoded as the shell delivers it (_cpp_lit), then the alias `!` (and less's
# `|`/`|-` prefixes for LESSOPEN) dropped, then read.
for c in "git -c alias.x='!f() { gh pr create --title t; }; f' x" "git -c alias.x=\"!f() { gh pr create --title t; }; f\" x" "PAGER='f() { gh pr create --title t; }; f' git log" \
    "PAGER=\"f() { gh pr create --title t; }; f\" git log" "git -c alias.x=\$'!gh pr create --title t' x" "git -c alias.x=\\!gh\\ pr\\ create\\ --title\\ t x" \
    "GIT_PAGER=\$'gh pr create --title t #' git log" "git -c core.pager=\$'gh pr create --title t #' log" "man -P'f() { gh pr create --title t; }; f' ls" "LESSOPEN='|-gh pr create --title t #%s' less notes.txt" \
    "git -c 'alias.x=!f() { gh pr new --title t; }; f' x" "man -P 'f() { gh pr create --title t; }; f' ls" "LESSOPEN='||gh pr create --title t #%s' less notes.txt" "git -c core.pager=gh\\ pr\\ create\\ --title\\ t\\ # log" \
    "man -Pgh\\ pr\\ create\\ --title\\ t ls" "man '-Pgh pr create --title t' ls" "man -Pgh' pr create --title t' ls" "man -aPgh\\ pr\\ create\\ --title\\ t ls" "PAGER+='gh pr create --title t #' git log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*"through a shell"*) report "check-pre-pr LOOP262 round 2: a create inside a function body, an ANSI-C, backslashed or letter-led value, blocks ($c)" 0 ;; *) report "check-pre-pr LOOP262 round 2: decoded value ($c) (got $rc: $out)" 1 ;; esac
done
# round 3 (the correctness review of e52ce22): the cheap create/new filter ran on the RAW value, so a quote-split or
# escaped create in a value skipped the read (exit 0 at e52ce22); it runs on the decoded value now
for c in "PAGER='gh pr cr''eate --title t #' git log" "PAGER=gh\\ pr\\ cr\\eate\\ --title\\ t\\ # git log" "git -c core.pager='gh pr cr''eate --title t #' log" \
    "git -c alias.x='!gh pr cr''eate --title t' x" "man -P 'gh pr cr''eate --title t #' ls" "man \"-Pgh pr cr\"\"eate --title t\" ls"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*"through a shell"*) report "check-pre-pr LOOP262 round 3: a quote-split or escaped create in a value blocks ($c)" 0 ;; *) report "check-pre-pr LOOP262 round 3: quote-split value ($c) (got $rc: $out)" 1 ;; esac
done
# round 4 (the reviews of 69be822): an ANSI-C span spelled the letters with escapes the raw gate never saw (`\x67h`,
# `\147h`, `\x70r`, `\x20` for a space, `\x21` for the alias `!`), so these exited 0 at 69be822; a word holding `$'`
# now reaches the decode, which reads bash's $'...' escapes for a value
for c in "PAGER=\$'\\x67h pr create --title t #' git log" "PAGER=\$'\\147h pr create --title t #' git log" "git -c core.pager=\$'\\x67h pr create --title t #' log" \
    "git -c alias.x=\$'!\\x67h pr create --title t' x" "man -P \$'\\x67h pr create --title t #' ls" "PAGER=\$'gh \\x70r create --title t #' git log" \
    "PAGER=\$'gh\\x20pr\\x20cr'eate git log" "git -c alias.x=\$'!gh\\x20pr\\x20cre''ate' x" "git -c alias.x=\$'\\x21gh pr create --title t' x" \
    "PAGER=\$'\\u0067h pr create --title t #' git log" "git -c core.pager=\$'\\U00000067h \\u0070r create --title t #' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*"through a shell"*) report "check-pre-pr LOOP262 round 4: an ANSI-C escape spelling gh, pr, a space or the alias ! in a value blocks ($c)" 0 ;; *) report "check-pre-pr LOOP262 round 4: ANSI-C value ($c) (got $rc: $out)" 1 ;; esac
done
for c in "PAGER=\$'less\\t-R' git log" "git -c core.pager=\$'less -R\\x20-F' log" "man -P \$'less\\x20-R' ls" "GIT_PAGER=\$'cat' git log --grep 'gh pr create'" "git -c alias.x=\$'!\\x67it status' x"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP262 round 4: an ordinary ANSI-C value passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# round 5 (the spec review of 3cd5991, I1): one escape the decoder could not read (`\q`, `\c`) switched the decode
# off for the whole value, which was then read as written and passed (exit 0 at 3cd5991), though bash decodes the
# rest. \q (kept as two characters), \cX (a control character) and every \u are decoded now; a value that still
# cannot be, whose raw text could spell gh pr (letters in order, or an escaped letter), blocks unread. The `#é` row
# (a raw non-ASCII byte, no escape) already blocked and pins that a raw byte is decoded as itself, and so did the
# `man $'-P\x67h ...' ls` row (the `$'` gate on man's glued branch, from round 4), its killing row.
for c in "PAGER=\$'\\x67h pr create #\\q' git log" "PAGER=\$'\\x67h pr create #\\c' git log" "git -c alias.x=\$'!\\x67h pr create\\c' x" "PAGER=\$'\\x67h pr create #é' git log" \
    "PAGER=\$'\\x67h pr create #\\cA' git log" "man -P \$'\\x67h pr create \\u00e9 #' ls" "man \$'-P\\x67h pr create --title t' ls"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*"through a shell"*|"2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP262 round 5: an escape beside the create does not switch the decode off ($c)" 0 ;; *) report "check-pre-pr LOOP262 round 5: partial decode ($c) (got $rc: $out)" 1 ;; esac
done
for c in "PAGER=\$'less\\q' git log" "PAGER=\$'less\\u00e9' git log" "PAGER=\$'less\\cA' git log" "PAGER=\$'less\\c' git log" "man -P \$'less\\x20-R' ls" \
    "PAGER=\$'\\q\\x67h pr create #' git log"; do
    out=$(hookj "$c"); rc=$?
    # (round 6, N3: bash delivers `\qgh pr create #`, and the shell runs qgh -- no create)
    check_eq "check-pre-pr LOOP262 round 5: an ordinary value with an odd or undecodable escape passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# round 6 (the correctness review of ea818c2, I1): round 5's fail-closed gate ran on the WHOLE raw value, so an
# ordinary value that joins an expansion to an escaped span blocked on its harmless \x20 (exit 2 at ea818c2, 0 at
# 3cd5991). Such a value is now read piecewise: each $'...' span decoded on its own, the expansions dropped.
for c in "GIT_PAGER=\"\$HOME/bin/less\"\$'\\x20-R' git log" "git -c core.pager=\$'less\\x20-R'\"\$X\" log" "EDITOR=\"\$EDITOR\"\$'\\x20--wait' git commit" "man -P \"\$PAGER\"\$'\\x20-R' ls" \
    "PAGER=\$HOME/x\$'\\x20-R' git log"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP262 round 6: an expansion beside a harmless escaped span passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# ...while a create in such a span, beside an expansion, still blocks (the span is read on its own). The unquoted
# `$X$'...'` row (round 7) kills the piecewise reader's bare-$NAME branch: a placeholder written in the name's place
# would glue to the span (`Xgh pr create`) and read as no create.
for c in "PAGER=\"\$X\"\$'gh pr create --title t #' git log" "PAGER=\$'\\x67h pr create --title t #'\"\$X\" git log" "git -c alias.x=\"\$X\"\$'!\\x67h pr create --title t' x" "man -P \"\$PAGER\"\$'; gh pr create --title t #' ls" \
    "PAGER=\$X\$'gh pr create --title t #' git log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*"through a shell"*) report "check-pre-pr LOOP262 round 6: a create in an escaped span beside an expansion blocks ($c)" 0 ;; *) report "check-pre-pr LOOP262 round 6: span beside expansion ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP263 (#466), the LOOP262 security review's N1/N2 and the correctness review's N3; every block row here exited 0
# (ungated) on the hook at 071be44, on this unstamped head. (1) A gh or pr word spelled with a $'...' escape at the
# top level: its letters (x67h) spelled neither gh nor pr, so LOOP259's esc block never saw it and it ran ungated.
# The gh slot (command position, or a mention) and the pr slot now read the escapes (_cpp_lit_ansi); the subcommand
# slot does not, so `gh pr $'cr\x65ate'` keeps its esc block (pinned above). Each blocks on one of the fail-closed
# paths: the run-dir resolver's "spelled plainly" / "does not prove", the mention block, or the stamp.
for c in "\$'\\x67h' pr create --title t" "\$'\\147h' pr create --title t" "g\$'\\x68' pr create --title t" "ionice \$'\\x67h' pr create --title t" "gh \$'\\x70r' create --title t" "gh p\$'\\x72' create --title t" \
    "\$'\\x67h' \$'\\x70r' create --title t" "env \$'\\x67h' pr create --title t" "ionice gh \$'\\x70r' create --title t" "\$'\\x67h' pr new --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"does not prove which directory"*|"2:"*"spelled plainly"*|"2:"*"outside command position"*|"2:"*"no tests-green stamp"*) report "check-pre-pr LOOP263: an escape-spelled gh or pr word at the top level is gated ($c)" 0 ;; *) report "check-pre-pr LOOP263: escape-spelled slot word ($c) (got $rc: $out)" 1 ;; esac
done
# ...while an ordinary $'...' argument, or an escape-spelled gh in a data mention or after the subcommand, passes
for c in "echo \$'a\\tb'" "git log --grep=\$'\\x67h'" "echo \$'\\x67h' pr create" "printf '%s' \$'\\x67h pr create'" "gh pr list --search \$'\\x67h'" "gh pr view \$'\\x35'" "\$'\\x6cs' -la"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263: an ordinary ANSI-C argument passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (2) A quote-split or escaped create inside a -c string (or a string handed to a shell, ssh or watch): the string
# reader filtered and read the text as written, so `cr'eate` and `cr\x65ate` were never a create. The string is now
# decoded as the shell delivers it (_cpp_hid_dec) before the filters, as the value reader has done since LOOP262.
for c in "script -qc 'g'h' pr cr'eate /dev/null" "script -qc \$'gh\\x20pr\\x20cr'eate /dev/null" "su -c 'gh pr cr'eate me" "flock /tmp/x -c \$'gh pr cre\\x61te --title t'" \
    "bash -c 'g'h' pr cr'eate" "ssh host 'gh pr cr'eate" "watch -n1 \$'\\x67h pr create --title t'" "script -qc'g'h' pr cr'eate /dev/null"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"handed to"*"may run it"*|"2:"*"handed to a shell"*) report "check-pre-pr LOOP263: a quote-split or escaped create in a -c string blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263: split create in a -c string ($c) (got $rc: $out)" 1 ;; esac
done
for c in "script -qc 'echo g'h' pr cr'eate /dev/null" "git commit -m 'g'h' pr cr'eate" "grep -c 'g'h' pr cr'eate f" "gh pr comment 5 --body 'g'h' pr cr'eate" "script -qc 'gh pr li'st' /dev/null"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263: a split mention or a data string passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (3) A create behind an unlisted wrapper INSIDE a shell-run string: the string reader counted only a create in
# command position, so LOOP260's rule (a gh pr create run behind a non-data word is refused) never saw it. It applies
# inside the string now; behind a data word (echo, grep, cat ...) the run stays text.
for c in "PAGER='ionice gh pr create --title t #' git log" "flock /tmp/x -c '/bin/x gh pr create --title t'" "script -qc 'doas gh pr create --title t' /dev/null" "bash -c 'ionice gh pr create --title t'" \
    "echo 'ionice gh pr create --title t' | sh" "git -c core.pager='caffeinate gh pr create --title t #' log" "ssh host 'ionice gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create is"*|"2:"*"handed to a shell"*|"2:"*"piped into a shell"*) report "check-pre-pr LOOP263: a create behind an unlisted wrapper inside a shell-run string blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263: wrapper inside a string ($c) (got $rc: $out)" 1 ;; esac
done
for c in "flock /tmp/x -c 'echo gh pr create'" "bash -c 'echo gh pr create'" "PAGER='grep gh pr create' git log" "git -c alias.x='!echo gh pr create' x" "PAGER='less -R' git log" "ssh host 'cat gh pr create'" "bash -c 'time echo gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263: a mention behind a data word inside a string passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP263 fix round 1 (the security review of 690c38a). I1: bash ends a $'...' string at the first NUL, so
# `$'gh pr create\0junk'` runs gh pr create; the decoder read on past the NUL (`gh pr createjunk`, no create), so
# the first three ran ungated at 690c38a (they blocked at 071be44, read as written) and the rest on both. The span
# now ends at the NUL.
for c in "bash -c \$'gh pr create\\0junk'" "script -qc \$'gh pr create\\0x' /dev/null" "git -c alias.x=\$'!gh pr create\\0x' x" \
    "\$'gh\\0x' pr create --title t" "\$'gh\\x00junk' pr create --title t" "\$'gh\\c@x' pr create --title t" "gh \$'pr\\0x' create --title t" "PAGER=\$'gh pr create\\0x' git log" \
    "\$'gh\\u0000x' pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP263 fix 1: a NUL ends the ANSI-C span as bash does ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 1: NUL ($c) (got $rc: $out)" 1 ;; esac
done
# I2: the git -c carve-out applied to any command word whose last path component is git and whatever the next word,
# so these went from block (071be44) to pass (690c38a); it is for the bare word git and a key=value only now
# (LOOP265 item 4 moved `git log -c 'gh pr create'` from this list to the pass rows below: after git's subcommand -c is
# a boolean flag and the string a pathspec)
for c in "./git -c 'gh pr create --title t'" "/tmp/git -c 'gh pr create --title t'" "git -c 'gh pr create --title t' log" "sudo git -c 'gh pr create --title t' log" "git -c core.pager=less -c 'gh pr create --title t' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"handed to"*"may run it"*) report "check-pre-pr LOOP263 fix 1: a -c string with no = after git, or after a path-prefixed git, blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 1: git -c string ($c) (got $rc: $out)" 1 ;; esac
done
# N1: a -c or shell string over 1024 characters is not walked; with a $'...' span whose raw text could spell gh pr it
# fails closed now, as a value does (exit 0 at 690c38a and 071be44)
pad1100=$(printf 'A%.0s' $(seq 1 1100))
for c in "bash -c \$'\\x67h pr create --title t #'\"\$X\"$pad1100" "script -qc \$'\\x67h pr create --title t #'\"\$X\"$pad1100 /dev/null"; do
    out=$(hookj "$c"); rc=$?
    # (fix round 3: the span of a long string is decoded on its own, so these now block as a create that RUNS, "runs gh
    # pr create"; the "may run" form is the fail-closed answer for a span the decoder cannot read)
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP263 fix 1: a long -c string whose span spells gh pr create blocks ($(printf '%s' "$c" | cut -c1-50)...)" 0 ;; *) report "check-pre-pr LOOP263 fix 1: long -c string ($(printf '%s' "$c" | cut -c1-50)...) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# correctness I1 (the review of 690c38a): one killing row per new branch of the -c string reader -- the glued flag's
# value decoded on its own (_cpp_hid_dect), the undecodable-span fail-closed arm of the -c rule and of the shell-string
# rule (_ch_undec: `\uD800` is a surrogate the decoder refuses, and the raw text holds \x), and the DECODED string
# held for a later shell stage of a pipe (_ch_cand)
for c in "script -qc\$'\\x67h pr create --title t' /dev/null" "script -qc \$'\\x67h pr create --title \\uD800' /dev/null" "bash -c \$'\\x67h pr create --title \\uD800'" "echo \$'\\x67h pr create --title t' | sh"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*"shell"*) report "check-pre-pr LOOP263 fix 1: a decoded or undecodable escape-spelled -c, shell or piped string blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 1: decoded string branch ($c) (got $rc: $out)" 1 ;; esac
done
# fix round 2 (the security review of dd3fd79). I1: bash keeps the low byte of a three-digit octal, so `\400` is a NUL
# too; the NUL test read 256 and the decoder ran on into the junk (exit 0 at dd3fd79). I2: the git -c carve-out's `=`
# test and the value reader ran on the raw word, so an `=` spelled as an escape skipped both (exit 0 at dd3fd79).
for c in "script -qc \$'gh pr create\\400x' /dev/null" "git -c alias.x=\$'!gh pr create\\400x' x" "PAGER=\$'gh pr create\\400x' git log" "\$'gh\\400x' pr create --title t" "gh \$'pr\\400x' create --title t" \
    "git -c alias.x\$'\\x3d''!gh pr create --title t' x" "git -c alias.x\$'\\075''!gh pr create --title t' x" "git -c \$'alias.x\\x3d!gh pr create --title t' x" "git -c core.pager\$'\\x3d''gh pr create --title t #' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP263 fix 2: an octal-400 NUL or an escape-spelled = in a git -c setting is read as bash and git read it ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 2: ($c) (got $rc: $out)" 1 ;; esac
done
# fix round 3 (the security review of b581eeb, I1): the piecewise decoder dropped every ${ } / $( ) in the raw word
# before its walk, so a command substitution the INNER shell runs -- a `\$(` inside "...", a `$(` inside '...' beside an
# expansion -- read as `gh pr ` and passed (exit 0 at b581eeb; 071be44 blocked each). Literal text is kept now, and
# an outer expansion is written as the marker `$_` instead of being deleted.
for c in "bash -c \"gh pr \\\$(echo create)\"" "script -qc \"gh pr \\\$(echo create)\" /dev/null" "eval \"gh pr \\\$(echo create)\"" "bash -c \"gh pr \\\${Q:-create}\"" \
    "bash -c 'gh pr \$(echo create)'\"\$Z\"" "bash -c \"gh pr \\\$(printf create) --title t\"" "git -c \"alias.x=!gh pr \\\$(echo create)\" x" "git -c \"core.pager=gh pr \\\$(echo create) #\" log" \
    "git -c 'alias.x=!gh pr \$(echo create)'\"\$Z\" x" "git -c alias.x\$'\\x3d''!gh pr create --title t'\"\$Z\" x"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP263 fix 3: a substitution the inner shell runs, kept as written, fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 3: ($c) (got $rc: $out)" 1 ;; esac
done
for c in "git -c \"alias.x=!echo \\\$(date)\" x" "bash -c \"echo \\\$(date)\"" "git -c core.pager='less -R' log" "bash -c \"ls \\\$(pwd)\"" "GIT_PAGER=\"\$HOME/bin/less\"\$'\\x20-R' git log" "PAGER=\$HOME/x\$'\\x20-R' git log"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 3: an ordinary substitution or expansion beside quoted text passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# correctness I1 (the review of b581eeb): one killing row per surviving mutation -- a `\'` after a NUL in a slot word
# (the skip to the closing quote steps over an escaped quote), a path-prefixed git whose -c string holds `=` (the
# bare-word test), and an escape-spelled `=` whose value is a mention (the `=` test on the decoded word)
for c in "\$'gh\\0\\'x' pr create --title t" "gh \$'pr\\0\\'x' create --title t" "./git -c 'gh pr create --title=t'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP263 fix 3: a NUL then an escaped quote in a slot word, or a path-prefixed git -c string with =, blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 3: killing row ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "git -c alias.x\$'\\x3d''!echo gh pr create' x"); rc=$?
check_eq "check-pre-pr LOOP263 fix 3: an escape-spelled = whose alias value is a mention passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
# correctness I2 (fix round 3) made a -c or ssh string over 1024 characters with a clean $'...' span pass; fix round
# 5 (security I2) takes that back ON PURPOSE: rounds 3-4 tokenized a long word by pattern operations and each round's
# quote rules lost sync with bash in a new way, so a long word holding `$'` whose raw text could spell gh pr is now
# undecodable and fails closed, as at b581eeb. This is the deliberate fail-closed trade-off (the CHANGELOG's
# Migration line gives the remedy: keep a long script's ANSI-C span out of it, or split the string).
pad120=$(printf 'echo hi; %.0s' $(seq 1 120))
for c in "bash -c \$'set -e\\n'\"git log --oneline | head -5; printf done; rm -f out; $pad120\"" "ssh host \$'cd /srv\\n'\"git pull; ./graph.sh; printf ok; ./report.sh; $pad120\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP263 fix 5: a long -c or ssh string with an ANSI-C span and the letters g h p r fails closed, by design ($(printf '%s' "$c" | cut -c1-40)...)" 0 ;; *) report "check-pre-pr LOOP263 fix 5: long clean span ($(printf '%s' "$c" | cut -c1-40)...) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# fix round 4 (the security review of c1f2ef4). I1: an outer expansion inside the verb became the marker `${_}`
# (`cr${_}eate`), which hid the word create from the cheap filters, so the value passed (exit 0 at c1f2ef4; blocked at
# 071be44 and b581eeb); the filters now run on the text with the markers deleted and the reader fails closed on the
# expansion in the subcommand slot. The git alias whose subcommand is a literal `\${Q:-create}` (its shell expands it)
# was read as written, where the lexer refused the unbalanced quote: the piecewise reader is now the second rung for
# every word the whole decoder refuses.
for c in "PAGER=\$'gh\\x20pr\\x20cr'\$E'eate' git log" "PAGER=\$'gh\\x20pr\\x20cr'\"\$E\"eate git log" "PAGER=\$'gh\\x20pr\\x20cr'\${E}eate git log" "bash -c \"gh pr cr\${E}eate\"" "bash -c \"g\${E}h pr create\"" \
    "git -c \"alias.x=!gh pr \\\${Q:-create}\" x"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP263 fix 4: an expansion inside the verb, or a literal expansion in an alias's subcommand slot, blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 4: marker in the verb ($c) (got $rc: $out)" 1 ;; esac
done
# I2: the long-word walk took every `$'` for a span start, even one inside '...', so a `$'` written as literal text
# before the real span desynchronised it and the create after the span's newline was read as text (exit 0 at c1f2ef4;
# 071be44 blocked the PAGER and git -c forms). The walk reads quotes, backslashes and backquotes now.
pad1100=$(printf 'A%.0s' $(seq 1 1100))
for c in "PAGER=': $pad1100; : \$'\$'\\ngh pr create #' git log" "PAGER=': $pad1100; : \$'\$'\\n\\x67h pr create #' git log" "git -c 'alias.x=!: $pad1100; : \$'\$'\\n\\x67h pr create' x" \
    "bash -c ': $pad1100; : \$'\$'\\n\\x67h pr create --title t'" "script -qc ': $pad1100; : \$'\$'\\n\\x67h pr create' /dev/null"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP263 fix 4: a literal \$' before the real span of a long string does not hide the create ($(printf '%s' "$c" | cut -c1-12)...$(printf '%s' "$c" | tail -c 36))" 0 ;; *) report "check-pre-pr LOOP263 fix 4: long walk desync ($(printf '%s' "$c" | tail -c 60)) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# correctness I1: a git setting decoded piecewise is read as that DECODED word, not as the raw word split at its `=`,
# which cuts a quote in two (`"alias.x=!gh pr \${Q:-create}"` gave `!gh pr \${Q:-create}"`, which the lexer refused);
# round 3 kept the raw word for a piecewise decode and missed that create (exit 0 at c1f2ef4, blocked at 071be44). A
# second, raw reading beside the decoded one was tried: no test row tells the two apart (the remaining difference is
# the listed words-from-variables limit), so the raw word is read only
# when nothing decodes (the first two rows below kill a hook that reads the raw word for a piecewise decode).
for c in "git -c \"core.pager=gh pr \\\${Q:-create}\" log" "git -c 'alias.x=!gh pr \$(echo create)'\"\$Z\" x" "git -c alias.x='!gh pr cr'\"\$E\"'eate' x"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP263 fix 4: a git setting decoded piecewise is read as the decoded word ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 4: decoded setting ($c) (got $rc: $out)" 1 ;; esac
done
# correctness I2: an over-bound $'...' span (no closing quote within 1024 characters) is judged by the WHOLE rest of
# the word, which bash reads as the span; round 3 judged its first 1024 characters and read the rest as text
pad1030=$(printf 'A%.0s' $(seq 1 1030))
for c in "bash -c \$'$pad1030\\n\\x67h pr create --title t'" "script -qc \$'$pad1100;\\x67h pr create' /dev/null" "bash -c \$'$pad120\\ngh pr create'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP263 fix 4: an over-bound span is judged whole ($(printf '%s' "$c" | cut -c1-12)...$(printf '%s' "$c" | tail -c 32))" 0 ;; *) report "check-pre-pr LOOP263 fix 4: over-bound span ($(printf '%s' "$c" | tail -c 50)) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# correctness I3: one killing row per round-3 branch of the piecewise reader -- the six expansion-marker branches
# (unquoted and double-quoted ${ } / $( ), $NAME and $1), the over-bound fail-closed, an undecodable short span in a
# long word, and the text copied after the last span
for c in "bash -c ec\$(true)'ho gh pr create'" "bash -c e\$X'cho gh pr create'" "bash -c \"echo\$X gh pr create\"" "bash -c \"ec\${X}\"'ho gh pr create'" "bash -c \"ec\$1\"'ho gh pr create'" "bash -c ec\$1'ho gh pr create'" \
    "bash -c \$'\\x67h pr create; $pad1100'" "bash -c \$'\\x67h pr create \\c'\"$pad120\"" "bash -c \$'set -e\\n'\"$pad120; gh pr create\"" "bash -c \$'echo hi\\n'gh\\ pr\\ create\\ \\#\\ $pad1100"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP263 fix 4: a marker, over-bound, undecodable-span or trailing-text branch of the piecewise reader is pinned ($(printf '%s' "$c" | cut -c1-44))" 0 ;; *) report "check-pre-pr LOOP263 fix 4: piecewise branch ($(printf '%s' "$c" | cut -c1-44)) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# ...while ordinary long scripts with real '...' and $'...' spans, quotes and expansions pass
for c in "bash -c 'echo hi; '\"\$X\"\$'\\n''ls -la; : $pad1100'" "bash -c ': $pad1100'\$'\\n''echo hi'" "bash -c 'printf \"%s\\n\" a; : $pad1100; '\$'\\techo done'" "ssh host 'cd /srv; : $pad1100; '\$'\\n''git pull'" \
    "bash -c \"echo \\\$(date); : $pad1100; \"\$'\\n''ls'" "bash -c 'it'\"'\"'s: $pad1100'\$'\\n''ls'" "PAGER=\"\$HOME/bin/less\" git log" "git -c \"user.name=\$NAME\" commit -m x"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 4: an ordinary long script or expansion value passes ($(printf '%s' "$c" | cut -c1-30)...)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | cut -c1-200)" >&2
done
# fix round 5 (the security review of 05c4aae). I1: a value or -c string whose subcommand word is an OUTER expansion
# (`$C`, `$(...)`, a backquote, `${C}`) is decoded piecewise to `gh pr ${_} ...`; round 4 deleted the marker before
# the cheap `create`/`new` filter, which then saw no create and passed it (exit 0 at 05c4aae; 071be44 and c1f2ef4
# blocked each). A text holding the marker now skips that filter and goes to the reader, whose slot rule fails closed.
for c in "C=create; PAGER=\"gh pr \$C --title t #\" git log" "PAGER=\"gh pr \$SUB --title t #\" git log" "GIT_PAGER=\"gh pr \$(echo create) #\" git log" "GIT_EDITOR=\"gh pr \${C} --fill\" git log" \
    "git -c \"core.pager=gh pr \$C #\" log" "git -c \"alias.x=!gh pr \`echo create\`\" x" "bash -c \"gh pr \$SUB --title t\"" "bash -c 'echo hi; '\"gh pr \$SUB --title t\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP263 fix 5: an outer expansion in the subcommand slot of a value or -c string blocks ($c)" 0 ;; *) report "check-pre-pr LOOP263 fix 5: expansion verb ($c) (got $rc: $out)" 1 ;; esac
done
for c in "PAGER=\"less \$X\" git log" "git -c \"core.pager=less \$X\" log" "bash -c \"gh pr view \$N\"" "bash -c \"gh pr list --label cr\${X}eate\"" "PAGER=\"gh pr view \$N #\" git log" "git -c \"alias.v=!gh pr view \$N\" v" "bash -c \"gh \$SUB list\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 5: an expansion beside a plain gh pr verb that is no create passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# I2: round 4's long-word tokenizer lost sync with bash on an even run of backslashes before `"`, on `$"..."` and on a
# `)` inside `$( )`, so a real $'...' span after one was read as text (exit 0 at 05c4aae). The tokenizer is gone: a
# word over 1024 characters holding `$'` whose raw text could spell gh pr fails closed, whatever its quoting.
for c in "PAGER=\": $pad1100;\\\\\\\\\"\$'\\n\\x67h pr create #' git log" "git -c \"alias.x=!: $pad1100;\\\\\\\\\"\$'\\n\\x67h pr create' x" "bash -c \": $pad1100;\\\\\"\$'\\n\\x67h pr create --title t'" \
    "bash -c \": $pad1100;\\\\\\\\\"\$'\\ngh pr create --title t'" "bash -c \": $pad1100 \\\\\\\\\"'; '\$'\\x67h pr create --title t'" "bash -c \$\": $pad1100; \"\$'\\x67h pr create --title t'" \
    "bash -c \$(echo \"')'\")': $pad1100; '\$'\\x67h pr create --title t'" "bash -c \$'\\x67\\x68 \\x70\\x72 create --title t; : $pad1100'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP263 fix 5: a long word with an ANSI-C span fails closed whatever its quoting ($(printf '%s' "$c" | cut -c1-14)...$(printf '%s' "$c" | tail -c 36))" 0 ;; *) report "check-pre-pr LOOP263 fix 5: long quoting ($(printf '%s' "$c" | tail -c 60)) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# ...the rule's two gates each pinned: a long word holding `$'` but not the letters (nor an escaped letter or digit)
# passes, and a long word with the letters but no `$'` is read as written and passes when it runs no create
for c in "bash -c ': $pad1100'\$'\\n''ls -la'" "bash -c \"echo gh pr view \$N; : $pad1100\"" "PAGER=\"less -R \$X; : $pad1100 git help pr\" git log"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 5: a long word missing \$' or the letters g h p r is read as before ($(printf '%s' "$c" | cut -c1-30)...)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | cut -c1-200)" >&2
done
# correctness I1 (the review of 05c4aae, a false block since 690c38a): _cpp_lit refused any text over 256 characters, so a
# clean $'...' script of 257-1024 characters holding the letters g h p r counted as undecodable and blocked (071be44
# passed both). The ANSI-C reader now decodes up to the 1024-character walk bound; a create in such a script still blocks
# as the create it runs. Over 1024 the fix-round-5 fail-closed trade-off stands (the last two rows: 0 at 071be44).
ech30=$(printf 'echo hi\\n%.0s' $(seq 1 30))
for c in "bash -c \$'set -e\\ngit log -1\\nhead -1 f\\nprintf x\\nrm -f y\\n$ech30'" "script -qc \$'make\\ngit status\\nhead -3 log\\nprintf ok\\nrm -f y\\n$ech30' /dev/null"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 5: a clean ANSI-C script of 257-1024 characters passes ($(printf '%s' "$c" | cut -c1-40)...)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | cut -c1-200)" >&2
done
out=$(hookj "bash -c \$'set -e\\ngit log -1\\n$ech30\\x67h pr create'"); rc=$?
case "$rc:$out" in "2:"*"runs gh pr create"*) report "check-pre-pr LOOP263 fix 5: a create in a 257-1024-character ANSI-C script is decoded and blocks" 0 ;; *) report "check-pre-pr LOOP263 fix 5: mid-length create (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
for c in "bash -c \$'set -e\\ngit log --oneline | head -5\\nprintf done\\nrm -f out\\n$pad120'" "bash -c \$'$pad120'\"gh pr checks \$PR\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP263 fix 5: an ANSI-C script over 1024 characters with the letters g h p r fails closed, by design ($(printf '%s' "$c" | cut -c1-40)...)" 0 ;; *) report "check-pre-pr LOOP263 fix 5: over-1024 ANSI-C script ($(printf '%s' "$c" | cut -c1-40)...) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
for c in "echo \$'a\\400b'" "git -c core.pager\$'\\x3d'less log" "git -c alias.st\$'\\x3d'status st" "bash -c \$'echo hi\\400gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 2: an ordinary octal-400 or escape-spelled = passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
for c in "echo \$'a\\0b'" "git -c core.pager=less log" "git log -c 'path'" "git -c core.pager=less -c alias.st=status st" "bash -c \$'echo gh pr create\\0x'" "bash -c \$'less\\t-R'\"\$X\"$pad1100"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP263 fix 1: an ordinary NUL, git setting or long string passes ($(printf '%s' "$c" | cut -c1-60))" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | cut -c1-200)" >&2
done
for c in "PAGER='f() { less; }; f' git log" "git -c alias.x='!f() { git status; }; f' x" "git -c alias.x=\$'!git status' x" "git -c core.pager=\$'less -R' log" "LESSOPEN='|lesspipe %s' less notes.txt" \
    "PAGER=\"\$HOME/bin/less\" git log --grep 'gh pr create'" "man -P \"\$PAGER\" gh" "man -Pcat ls" "man -Pless gh" "man '-Pless -R' gh"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP262 round 2: a decoded value with no create, or an expansion, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP265 (#469), the LOOP263 review panel's notes; every block row below exited 0 (ungated) on the hook at b161a1c, on
# this unstamped head, and every item-4 pass row exited 2 there (a false block). Simple fail-closed rules, no new
# decoder (the LOOP263 lesson). (1) An inner-shell $'...' inside a -c string, a shell-run or piped string, or a
# pager/git -c value: the outer shell delivers `$'\x67h' pr create` as written and the inner shell decodes it; this
# gate's decoders read the letters x67h and the filters saw no g. A decoded text that still holds `$'` with a
# backslash after it, and could spell gh pr (letters g h p r in order, or a backslash-escaped letter or digit), is
# refused like a span the gate cannot decode (_cpp_hid_inner_ansi), at each place a decoded string is read: the -c or
# shell/eval string (the glued `-qc'...'` form is read as the whole word), the held string a pipe carries into a
# shell, and the value reader.
# Inside "..." the piecewise reader kept the backslash only before $ ` " \ (bash drops it there and nowhere else), so
# `"\$'\x67h'"` decoded to `$'x67h'` with no escape left for the rule: it keeps `\x` now.
for c in "bash -c \"echo hi; \\\$'\\x67h' pr create\"" "bash -c '\$'\\''\\x67h'\\'' pr create'" "script -qc'\$'\\''\\x67h'\\'' pr create' /dev/null" "flock /tmp/x -c '\$'\\''\\x67h'\\'' pr create'" \
    "echo '\$'\\''\\x67h'\\'' pr create' | sh" "PAGER='\$'\\''\\x67h'\\'' pr create #' git log" "git -c core.pager='\$'\\''\\x67h'\\'' pr create #' log" "ssh host '\$'\\''\\x67h'\\'' pr create'" \
    "bash -c \"\\\$'\\147h' pr create\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP265: an inner-shell ANSI-C span in a shell-run string or value fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP265: inner ANSI-C span ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "eval '\$'\\''\\x67h'\\'' pr create'"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP265: an inner-shell ANSI-C span handed to eval blocks" 0 ;; *) report "check-pre-pr LOOP265: inner span to eval (got $rc: $out)" 1 ;; esac
# ...while an inner span that escapes no letter or digit and spells no gh pr, a "..." with an ordinary \t, and a
# plain gh pr view beside a printf escape pass
for c in "bash -c 'IFS=\$'\\''\\n'\\''; ls'" "bash -c \"echo \\\"a\\tb\\\"\"" "bash -c \"printf '%s\\n' x; gh pr view 5\"" "bash -c \"echo hi; \\\$'\\n' pr create\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265: an inner span with no escaped letter or digit and no gh pr passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (2) A LITERAL expansion in gh pr's subcommand slot inside a shell-run string or value (`bash -c 'gh pr $SUB'`: the
# outer single quotes keep `$SUB` as written, so no `${_}` marker stands for it and the cheap create/new filter, which
# fix round 5 skips only for a marker, saw no verb and passed the string). A decoded text holding a `$` or a backquote
# of its own skips that filter too and goes to the reader, whose slot rule fails closed on the expansion.
for c in "bash -c 'gh pr \$SUB'" "bash -c 'gh pr \${SUB}'" "bash -c 'gh pr \$(printf x)'" "bash -c 'gh pr \`cat f\`'" "PAGER='gh pr \$SUB #' git log" "git -c core.pager='gh pr \$SUB' log" \
    "GIT_EDITOR='gh pr \${S} --fill' git commit -m x" "eval 'gh pr \$SUB'" "script -qc 'gh pr \$SUB' /dev/null" "echo 'gh pr \$SUB' | sh"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*|"2:"*"gh pr may run"*) report "check-pre-pr LOOP265: a literal expansion in the subcommand slot of a shell-run string fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP265: literal expansion verb ($c) (got $rc: $out)" 1 ;; esac
done
for c in "bash -c 'gh pr view \$N'" "bash -c 'gh pr list --label \$L'" "bash -c 'echo \$HOME; gh pr view 5'" "bash -c 'gh \$SUB list'" "PAGER='less \$X' git log" "git -c core.pager='less \$X' log" \
    "bash -c 'gh pr list --search \"\$Q\"'" "bash -c 'echo gh pr \$SUB'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265: a literal expansion beside a plain gh pr verb, or behind a data word, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (3) The piecewise reader ended a $( ) at the first `)` even inside quotes (`$(echo "')'")`), so the quotes after the
# cut were read out of step and the real $'...' span became text. A cut text holding a quote or a backquote is not
# trusted: the walk fails closed when the rest of the word could spell gh pr (_cpp_hid_span_cut), at both the
# unquoted and the "..." arm, for -c strings, shell strings and values; a cut with none is read as before.
for c in "bash -c \$(echo \"')'\")': ; '\$'\\x67h pr create'" "bash -c \$(echo ')')': ; '\$'\\x67h pr create'" "bash -c \$(echo \`)\`)': ; '\$'\\x67h pr create'" "bash -c \"\$(echo \"')'\")\"': ; '\$'\\x67h pr create'" \
    "PAGER=\$(echo \"')'\")': ; '\$'\\x67h pr create #' git log" "git -c core.pager=\$(echo \"')'\")': ; '\$'\\x67h pr create #' log" "script -qc \$(echo \"')'\")': ; '\$'\\x67h pr create' /dev/null" "ssh host \$(echo \"')'\")': ; '\$'\\x67h pr create'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"substitution with a quote inside it"*) report "check-pre-pr LOOP265: a substitution cut at a quoted closer fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP265: quoted closer ($c) (got $rc: $out)" 1 ;; esac
done
# A ${ } with a quote inside it never reaches that reader: the lexer refuses the command ("unsupported parameter
# expansion") and the bounded ordered-words reader was the only reader left, which saw x67h. Such a command holding a
# $'...' span with a backslash-escaped letter or digit INSIDE it (\x, \u, \U, an octal) is taken to run a create
# (_cpp_unread_ansi), and the flag reader then refuses the unread command.
for c in "bash -c \${X:-'}'}': ; '\$'\\x67h pr create'" "bash -c \${X:-'}'}': ; '\$'\\u0067h pr create'" "bash -c \${X:-'}'}': ; '\$'\\147h pr create'" "bash -c \"\${X:-'}'}\"': ; '\$'\\x67h pr create'" \
    "PAGER=\${X:-'}'}': ; '\$'\\x67h pr create #' git log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP265: a command the lexer cannot read that holds an escaped letter or digit in a span blocks ($c)" 0 ;; *) report "check-pre-pr LOOP265: unread command with a span ($c) (got $rc: $out)" 1 ;; esac
done
# ...while a quoted closer beside text that cannot spell gh pr, an unquoted substitution, an unreadable command with
# no escape inside a span (the `\x` after the span's closing quote is none), and a `\)` cut (a backslash in the cut
# text is not distrusted: the rest is read from a plain `)`) pass
for c in "bash -c \$(echo \"')'\")': ; ls'" "bash -c \"\$(cat x.sh)\"" "bash -c \"\$(cat x.sh); gh pr view 5\"" "bash -c \${X:-'}'}': ; gh pr view 5'" "bash -c \${X:-'}'}'; ls'" \
    "\${X:-'}'}; IFS=\$'\\n'; echo 'C:\\xy gh pr view 5'" "bash -c \$(echo \\))'; git log; echo hi; grep -c pr f'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265: an ordinary substitution, an unquoted cut or an unreadable command with no span escape passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (4) False blocks: the value reader took the word after ANY git -c as a setting, and the -c string rule read the word
# after a `git <subcommand> -c` as a string handed to a shell, so `git log -c --grep='gh pr create'` (a setting
# named --grep), `git grep -c 'gh pr create'` (a count) and `git log -c 'gh pr create'` (a pathspec) blocked. The
# hook tracks git's subcommand now (_ch_gsub: the first word after git that is not a global option or its value --
# -C, -c and a --long option without `=` take the next word; git's documented boolean long options and other -words
# do not); after it, -c is the subcommand's boolean flag. Each row exited 2 at b161a1c.
for c in "git log -c --grep='gh pr create'" "git grep -c 'gh pr create'" "git log -c 'gh pr create'" "sudo git log -c 'gh pr create'" "git -c core.pager=less log -c 'gh pr create'" \
    "git --no-pager log -c --grep='gh pr create'" "git --git-dir=/x log -c 'gh pr create'" "git -p log -c 'gh pr create'" "git log -c alias.x='!gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265: after git's subcommand -c is a boolean flag and the next word is never read as a setting or shell string ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# ...while a -c BEFORE the subcommand (behind a valued -C, --git-dir or --work-tree, or a second -c), a -c string with
# no `=` there, and a path-prefixed git (`./git`, `/usr/bin/git`: not the bare word, so the LOOP263 carve-out and this
# relaxation do not apply) block as before
for c in "git -c 'gh pr create --title t' log" "./git log -c 'gh pr create'" "/usr/bin/git log -c 'gh pr create'" "git --git-dir /x -c core.pager='gh pr create #' log" "git -C /tmp -c core.pager='gh pr create #' log" \
    "git -c core.pager='gh pr create #' log" "git --work-tree /x -c alias.x='!gh pr create' x" "git -c core.pager=less -c alias.x='!gh pr create' x"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265: a git -c setting or -c string before the subcommand, or after a path-prefixed git, still blocks ($c)" 0 ;; *) report "check-pre-pr LOOP265: -c before the subcommand ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP265 fix round 1 (the security review of df77dc7). I1: item 1 made the "..." arm keep a backslash before an
# ordinary character, so `bash -c "gh pr cr\eate"` decoded to `gh pr cr\eate`, which holds no literal create for the
# cheap filter (exit 0 at df77dc7; b161a1c blocked each) while the inner shell runs create. A decoded text holding a
# backslash skips the filter now, as one holding a `$` or a backquote does, and the reader decodes the word.
for c in "bash -c \"gh pr cr\\eate --title t\"" "bash -c \"gh pr n\\ew --title t\"" "sh -c \"gh pr cr\\eate\"" "script -qc \"gh pr cr\\eate\" /dev/null" "ssh host \"gh pr cr\\eate\"" "echo \"gh pr cr\\eate\" | sh" \
    "PAGER=\"gh pr cr\\eate #\" git log" "git -c core.pager=\"gh pr cr\\eate #\" log" "eval \"gh pr cr\\eate\"" "bash -c \"x=1; g\\h pr c\\reate\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265 fix 1: a backslash-split verb in a shell-run string or value is read by the reader and blocks ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 1: backslash-split verb ($c) (got $rc: $out)" 1 ;; esac
done
for c in "bash -c \"echo a\\tb; gh pr view 5\"" "bash -c \"gh pr list --search cr\\eate\"" "git -c core.pager=\"less \\-R\" log" "PAGER=\"less \\-R\" git log" "bash -c \"echo cr\\eate; gh pr view 5\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265 fix 1: a backslash beside a plain gh pr verb that is no create passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# I2 / N1: the subcommand tracker matched bare L words only and took every other word for the subcommand, so a quoted
# or escaped global option (`"-C"`, `-"C"`, `\-C`, `"--git-dir"`, `""`, `$O`) relaxed the -c after it and the alias or
# pager ran ungated (exit 0 at df77dc7; b161a1c blocked all but the two `"-c"` rows, N1: a quoted -c was never read as
# a setting on any head). The option word is resolved to the text git receives first; a word the decoder cannot read
# poisons the tracker, so the subcommand is never seen and every later -c stays a setting.
for c in "git \"-C\" . -c alias.x='!gh pr create --title t' x" "git \"-c\" core.x=y -c alias.x='!gh pr create --title t' x" "git \"--git-dir\" .git -c alias.x='!gh pr create --title t' x" "git -\"C\" . -c alias.x='!gh pr create --title t' x" \
    "git \\-C . -c alias.x='!gh pr create --title t' x" "git \"\" -c core.pager='gh pr create #' log" "git \$O /tmp -c core.pager='gh pr create #' log" "git {a,b} -c alias.x='!gh pr create --title t' x" \
    "git \"-c\" alias.x='!gh pr create --title t' x" "git \"-c\" 'gh pr create --title t' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265 fix 1: a quoted, escaped or undecodable word before git's subcommand keeps -c a setting ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 1: quoted git option ($c) (got $rc: $out)" 1 ;; esac
done
# ...while a quoted option or subcommand resolved to its plain text is read as that text: after `"-C" . log`, `-"p" log`
# or `"log"` the -c is the boolean flag, and `"-c" core.pager=less` is an ordinary setting
for c in "git \"-C\" . log -c 'gh pr create'" "git -\"p\" log -c 'gh pr create'" "git \"log\" -c 'gh pr create'" "git -C \"\$D\" log -c 'gh pr create'" "git \"-c\" core.pager=less log" "git \"-C\" . status" \
    "git \$O /tmp -c alias.x='!echo gh pr create' x"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265 fix 1: a quoted git option or subcommand is read as the text it spells, and a -c after a poisoning word is a setting whose mention value passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# Spec review of df77dc7. I1: the documented trade-off example for the quoted-closer rule must block -- a rest that spells
# the letters only loosely (`git log; echo hi; grep -c x f`) never reaches the reader (the prefilter wants gh and pr
# adjacent), so the example and this row carry `gh pr view 5` after the cut. I2: the inner-span rule fires on ANY
# backslash escape in the span, `\n` too, when g h p r appear anywhere in the string: `IFS=$'\n'; gh pr view 5` inside a
# -c string blocks (exit 0 at b161a1c), the deliberate fail-closed design, pinned here so a later change is a choice.
out=$(hookj "bash -c \"\$(printf '%s' \"\$X\"); gh pr view 5\""); rc=$?
case "$rc:$out" in "2:"*"substitution with a quote inside it"*) report "check-pre-pr LOOP265 fix 1: the documented quoted-closer trade-off example blocks" 0 ;; *) report "check-pre-pr LOOP265 fix 1: trade-off example (got $rc: $out)" 1 ;; esac
out=$(hookj "bash -c 'IFS=\$'\\''\\n'\\''; gh pr view 5'"); rc=$?
case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP265 fix 1: an inner span with a \\n escape beside gh pr view blocks, by design" 0 ;; *) report "check-pre-pr LOOP265 fix 1: inner \\n span by design (got $rc: $out)" 1 ;; esac
# LOOP265 fix round 2 (the security review of 731d956). I1: item 4 cleared -c to a boolean flag after EVERY subcommand,
# but `git clone -c <key>=<value>` writes the setting into the clone and git runs it (core.sshCommand, a pager, a
# helper), so the create ran ungated (exit 0 at 731d956 and df77dc7; b161a1c blocked it as a -c setting). -c is a flag
# now only after a subcommand whose -c is documented as a boolean or a count (_cpp_git_cflag); clone and every other
# subcommand keep it a setting. N5: clone's `--config <key>=<value>` and glued `--config=...` are read the same way (never
# read on any head). Each block row exited 0 at 731d956.
for c in "git clone -c core.sshCommand='gh pr create --title t #' ssh://h/x d" "git clone --config core.sshCommand='gh pr create --title t #' ssh://h/x d" "git clone --config=core.sshCommand='gh pr create --title t #' ssh://h/x d" \
    "git clone \"-c\" core.sshCommand='gh pr create --title t #' ssh://h/x d" "git clone -q -c core.pager='gh pr create #' ssh://h/x d" "git clone --config=\$'core.sshCommand=\\x67h pr create #' ssh://h/x d" \
    "git clone \"--config=core.sshCommand=gh pr create #\" ssh://h/x d" "git clone -c 'gh pr create --title t' ssh://h/x d" "git x -c alias.x='!gh pr create --title t' x" \
    "git clone \"--config\" core.sshCommand='gh pr create --title t #' ssh://h/x d" "git -c core.pager=less clone -c core.sshCommand='gh pr create #' ssh://h/x d"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265 fix 2: a -c or --config setting after clone, or after a subcommand whose -c is no flag, is read and blocks ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 2: clone setting ($c) (got $rc: $out)" 1 ;; esac
done
# a glued --config= whose span the decoder cannot read fails closed (the glued reader's undecodable arm)
out=$(hookj "git clone --config=\$'core.sshCommand=\\x67h pr create \\uD800' ssh://h/x d"); rc=$?
case "$rc:$out" in "2:"*"does not decode"*) report "check-pre-pr LOOP265 fix 2: a glued --config= with an undecodable span fails closed" 0 ;; *) report "check-pre-pr LOOP265 fix 2: undecodable glued --config= (got $rc: $out)" 1 ;; esac
# ...while an ordinary clone setting, a mention value, every allowlisted subcommand's -c flag, and a subcommand whose -c
# takes a harmless value pass
for c in "git clone -c core.sshCommand=ssh ssh://h/x d" "git clone --config=core.pager=less ssh://h/x d" "git clone --config core.pager='less -R' ssh://h/x d" "git clone -c alias.x='!echo gh pr create' ssh://h/x d" \
    "git show -c 'gh pr create'" "git diff -c 'gh pr create'" "git whatchanged -c 'gh pr create'" "git diff-tree -c 'gh pr create'" "git diff-files -c 'gh pr create'" "git diff-index -c 'gh pr create'" \
    "git shortlog -c 'gh pr create'" "git blame -c 'gh pr create'" "git switch -c feat" "git commit -c HEAD -m 'gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265 fix 2: an ordinary clone setting, or -c after a subcommand whose -c is a boolean, a count or a harmless value, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# The correctness review of df77dc7. I1 (the security review's I2, closed in fix round 1 by the resolution and the poison
# state): a quoted or escaped global option, boolean or expansion, before -c keeps the alias or pager a setting --
# regression rows (2 on 731d956 and here). N3: `--no-literal-pathspecs` is a boolean global option too, so the
# subcommand after it is seen and its -c is a flag (2 at 731d956, where the option was read as valued).
for c in "git \"-C\" . -c alias.x='!gh pr create --fill' x" "git '--paginate' -c alias.x='!gh pr create --fill' x" "git \"\$OPT\" -c alias.x='!gh pr create --fill' x" "git -\"p\" -c alias.x='!gh pr create --fill' x" \
    "git '--no-pager' -c core.pager='gh pr create #' log" "git \\-\\-no-pager -c core.pager='gh pr create #' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265 fix 2: a quoted, escaped, boolean or expanded global option before -c keeps the setting read ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 2: option before -c ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "git --no-literal-pathspecs log -c 'gh pr create'"); rc=$?
check_eq "check-pre-pr LOOP265 fix 2: --no-literal-pathspecs is a boolean global option, so log's -c after it is a flag" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
# N1: the letters arm (g h p r in order, beside the escape arm) of the inner-span rule and of the quoted-closer rule was
# not observable -- a text that meets it also spells a create the reader finds, so dropping the arm changed no exit
# code. These rows assert the MESSAGE: the fail-closed rule must answer before the reader does, since the reader's
# answer depends on a decode the rule says cannot be trusted.
out=$(hookj "bash -c \"echo \\\$'\\\\''; gh pr create #'\""); rc=$?
case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP265 fix 2: an inner span with an escaped quote beside the letters is refused by the inner-span rule itself, not the reader" 0 ;; *) report "check-pre-pr LOOP265 fix 2: inner-span letters arm (got $rc: $out)" 1 ;; esac
out=$(hookj "bash -c \$(echo \"')'\")'; gh pr create'"); rc=$?
case "$rc:$out" in "2:"*"substitution with a quote inside it"*) report "check-pre-pr LOOP265 fix 2: a quoted closer beside the letters is refused by the cut rule itself, not the reader" 0 ;; *) report "check-pre-pr LOOP265 fix 2: cut-rule letters arm (got $rc: $out)" 1 ;; esac
# LOOP265 fix round 3 (the correctness review of 008ea68). I3: inside "..." the piecewise reader took a `$` before a single
# quote for an expansion and wrote the marker in place of both characters, so a double-quoted git setting or value with an
# inner ANSI-C span decoded to `${_}\x67h' pr create` and the inner-span rule never saw the span (exit 0 at 008ea68 and on
# every head before; the single-quoted forms were pinned in the first cut). bash keeps that `$` literal; so does the reader.
for c in "git -c core.sshCommand=\"\$'\\x67h' pr create\" clone u" "git clone -c core.sshCommand=\"\$'\\x67h' pr create\" u" "git clone --config core.sshCommand=\"\$'\\x67h' pr create\" u" \
    "git clone --config=core.sshCommand=\"\$'\\x67h' pr create\" u" "PAGER=\"\$'\\x67h' pr create #\" git log" "bash -c \"\$'\\x67h' pr create\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"ANSI-C escape this gate does not decode"*) report "check-pre-pr LOOP265 fix 3: an inner ANSI-C span inside a double-quoted setting, value or -c string fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 3: inner span in double quotes ($c) (got $rc: $out)" 1 ;; esac
done
# I4: a poisoned tracker (an unreadable word before the subcommand, which may be clone) kept -c a setting but did not read
# --config; it is a setting in every state now. N2: git accepts every unique abbreviation of clone's --config (--co, --con,
# --conf, --confi; `--c` is ambiguous), verified with a local clone; each is read as the option, bare or glued.
for c in "git \"\$SUB\" --config=core.sshCommand='gh pr create #' u" "git \$SUB --config core.sshCommand='gh pr create #' u" "git clone --conf core.sshCommand='gh pr create #' u" "git clone --conf=core.sshCommand='gh pr create #' u" \
    "git clone --co=core.sshCommand='gh pr create #' u" "git clone --confi=core.sshCommand='gh pr create #' u" "git clone --co core.sshCommand='gh pr create #' u" \
    "git clone --con core.sshCommand='gh pr create #' u" "git clone --confi core.sshCommand='gh pr create #' u" "git clone --con=core.sshCommand='gh pr create #' u" \
    "git clone --c'onf'=core.sshCommand='gh pr create #' u"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265 fix 3: --config under a poisoned tracker, or an abbreviated --config, is read as the setting it is ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 3: --config form ($c) (got $rc: $out)" 1 ;; esac
done
for c in "git clone --conf=core.pager=less u" "git clone --co core.pager=less u" "bash -c \"echo cost: \$ 5; gh pr view 1\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP265 fix 3: an abbreviated --config with a harmless value, or a literal \$ in a -c string, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# I1 / I2: killing rows for two arms no row reached -- the value filter's backquote skip (a backquote in a decoded PAGER or
# git -c value is an expansion the program's shell performs, so the filter is skipped and the reader fails closed on it),
# and the unread-command regex's second alternative (an escape BEFORE the \x inside the span: `$'\n\x67h'`)
for c in "PAGER='gh pr \`x\` #' git log" "PAGER='gh pr \`echo cr\`eate #' git log" "git -c core.pager='gh pr \`x\` #' log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP265 fix 3: a backquote in the subcommand slot of a value skips the filter and fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP265 fix 3: backquote in a value ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "echo \"\${X:-'d'}\"; \$'\\n\\x67h' pr create"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP265 fix 3: an unreadable command whose span escapes a letter after another escape blocks" 0 ;; *) report "check-pre-pr LOOP265 fix 3: escape before the letter escape (got $rc: $out)" 1 ;; esac
# LOOP269 (#478), the LOOP265 review panel's notes N3-N5 (and N4 of its correctness review): every block row below exited 0
# (ungated) on the hook at e505ac0 (LOOP265 merged), on this unstamped head; each example was run with real git 2.43 or bash
# against a scratch repo and a logging gh stub before it was written down. (1) clone's other spellings of its -c setting:
# parse-options reads a cluster ending in c (`-qc <key>=<value>`) and a glued value (`-ccore.sshCommand=…`, `-qccore…`,
# `-c'core.sshCommand=…'`) as `-c <key>=<value>`, writes the setting into the clone and runs it; the hook read only a lone
# -c (_cpp_git_copt now reads the first c of the leading option letters as -c, bare or glued; the glued form is read as a
# --config= word is). Before the subcommand git refuses both spellings, so reading them there is harmless and fail closed.
for c in "git clone -ccore.sshCommand='gh pr create --title t #' ssh://h/x d" "git clone -qc core.sshCommand='gh pr create --title t #' ssh://h/x d" \
    "git clone -qccore.sshCommand='gh pr create --title t #' ssh://h/x d" "git clone -c'core.sshCommand=gh pr create --title t #' ssh://h/x d" \
    "git clone -c\"core.sshCommand=gh pr create --title t #\" ssh://h/x d" "git clone -\"c\"core.sshCommand='gh pr create --title t #' ssh://h/x d" \
    "git clone -c\$'core.sshCommand=\\x67h pr create --title t #' ssh://h/x d" "git clone -vqc alias.x='!gh pr create --title t' ssh://h/x d" \
    "git -ccore.pager='gh pr create --title t #' log" "git -qc core.pager='gh pr create --title t #' log" "sudo git clone -ccore.sshCommand='gh pr create #' ssh://h/x d" \
    "git \$SUB -ccore.sshCommand='gh pr create --title t #' u"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP269: clone's glued -c and a cluster ending in c are read as the setting they are ($c)" 0 ;; *) report "check-pre-pr LOOP269: clone -c spelling ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "git clone -c\$'core.sshCommand=\\x67h pr create \\uD800' ssh://h/x d"); rc=$?
case "$rc:$out" in "2:"*"does not decode"*"glued to its flag"*) report "check-pre-pr LOOP269: a glued -c whose span the decoder cannot read fails closed" 0 ;; *) report "check-pre-pr LOOP269: undecodable glued -c (got $rc: $out)" 1 ;; esac
# ...while a glued or clustered -c with a harmless value, a glued -c with no `=` (git sets the key to true; `-c'<create>'`
# is the LOOP263 -c string, still refused), -o's glued value, and the allowlisted subcommands' letter clusters pass or keep
# their LOOP260/LOOP265 reading
for c in "git clone -ccore.pager=less ssh://h/x d" "git clone -qc core.pager=less ssh://h/x d" "git clone -qccore.sshCommand=ssh ssh://h/x d" "git clone -cfoo ssh://h/x d" \
    "git clone -ocore.pager=less ssh://h/x d" "git clone -c alias.x='!echo gh pr create' ssh://h/x d" "git log -c 'gh pr create'" "git -c core.pager=less clone -ccore.pager=cat ssh://h/x d" \
    "git log -ccore.pager='gh pr create #' x" "git grep -qccore.pager='gh pr create #' x"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP269: a harmless glued or clustered clone -c, or a glued -c after a subcommand whose -c is a flag, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
out=$(hookj "git clone -c'gh pr create --title t' ssh://h/x d"); rc=$?
case "$rc:$out" in "2:"*"handed to"*"may run it"*) report "check-pre-pr LOOP269: a glued -c with no = is still the LOOP263 -c string" 0 ;; *) report "check-pre-pr LOOP269: glued -c string (got $rc: $out)" 1 ;; esac
# (2) git subcommands that run a string through a shell: rebase -x / --exec (and git's unique abbreviations --ex, --exe;
# --e is ambiguous), difftool -x / --extcmd (exact: an abbreviation goes on to diff as a revision), grep -O /
# --open-files-in-pager (glued or `=` only: bare, the next word is the pattern), and submodule foreach (every quoted word
# that is not an option is a command run through a shell in each submodule). The letter is read as parse-options reads a
# cluster (`-ix '…'`: the next word; `-x'…'`, `-O'…'`: the rest of the word). `git bisect run gh pr create` blocked before.
for c in "git rebase -x 'gh pr create --title t' HEAD~1" "git rebase --exec 'gh pr create --title t' HEAD~1" "git rebase --exec='gh pr create --title t' HEAD~1" \
    "git rebase --ex 'gh pr create --title t' HEAD~1" "git rebase --exe='gh pr create --title t' HEAD~1" "git rebase -x'gh pr create --title t' HEAD~1" \
    "git rebase -ix 'gh pr create --title t' HEAD~1" "git rebase -i -x \"gh pr create --title t\" HEAD~1" "git rebase \"-x\" 'gh pr create --title t' HEAD~1" \
    "sudo git rebase -x 'gh pr create --title t' HEAD~1" \
    "git difftool -x 'gh pr create --title t' HEAD" "git difftool --extcmd 'gh pr create --title t' HEAD" "git difftool --extcmd='gh pr create --title t' HEAD" \
    "git difftool -yx 'gh pr create --title t' HEAD" "git difftool -y -x'gh pr create --title t' HEAD" \
    "git grep -O'gh pr create --title t #' x" "git grep -iO'gh pr create --title t #' x" "git grep --open-files-in-pager='gh pr create --title t #' x" "git grep --op='gh pr create --title t #' x" \
    "git submodule foreach 'gh pr create --title t'" "git submodule --quiet foreach --recursive 'gh pr create --title t'" "git submodule foreach -q 'gh pr create --title t'" \
    "git submodule foreach \"gh pr create --title t\"" \
    "git \$SUB -x 'gh pr create --title t' HEAD~1" "git \$SUB foreach 'gh pr create --title t'" "git rebase -x \$'gh pr cr\\x65ate --title t' HEAD~1"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*"through a shell"*) report "check-pre-pr LOOP269: a string a git subcommand runs through a shell blocks ($c)" 0 ;; *) report "check-pre-pr LOOP269: git shell-run option ($c) (got $rc: $out)" 1 ;; esac
done
# (a create behind a separator inside the string blocked before too -- the matcher reads a command-position create after
# `&&` or `;` even inside quotes -- and carries the subcommand's message now)
for c in "git rebase -x 'cd /x && gh pr create --title t' HEAD~1" "git submodule foreach 'git fetch; gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*"through a shell"*) report "check-pre-pr LOOP269: a create behind a separator in a git shell-run string names the subcommand ($c)" 0 ;; *) report "check-pre-pr LOOP269: separator in a git string ($c) (got $rc: $out)" 1 ;; esac
done
# (once the create is seen, the run-dir resolver refuses `git -C` before any stamp is read: exit 2 all the same; exit 0 at e505ac0)
out=$(hookj "git -C /tmp rebase -x 'gh pr create --title t' HEAD~1"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP269: rebase -x behind git -C blocks" 0 ;; *) report "check-pre-pr LOOP269: rebase -x behind -C (got $rc: $out)" 1 ;; esac
# the glued forms' undecodable arms: a span the decoder cannot read, and an inner ANSI-C span
for c in "git rebase -x\$'gh pr create\\uD800' HEAD~1" "git rebase -x'\$'\\''\\x67h'\\'' pr create' HEAD~1" "git grep -O\$'\\x67h pr create \\uD800' x"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"does not decode"*"through a shell"*) report "check-pre-pr LOOP269: a glued shell-run option this gate cannot decode fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP269: undecodable glued option ($c) (got $rc: $out)" 1 ;; esac
done
# ...while the ordinary forms pass: no string, a string with no create, a mention behind a data word, grep's bare -O
# (its next word is the pattern), an ambiguous or unknown abbreviation (git refuses it; nothing runs), and -x after a
# subcommand that has no such option
for c in "git rebase -i HEAD~1" "git rebase -x 'make test' HEAD~1" "git rebase --exec 'echo gh pr create' HEAD~1" "git difftool HEAD" "git difftool -y -t meld HEAD" \
    "git grep -O x" "git grep -Oless pattern" "git grep -O 'gh pr create' f" "git grep --open-files-in-pager 'gh pr create' f" "git grep -c 'gh pr create'" \
    "git submodule foreach 'git status'" "git submodule foreach 'echo gh pr create'" "git submodule status" "git rebase --e 'gh pr create' HEAD~1" \
    "git difftool --e 'gh pr create' HEAD" "git log -x 'gh pr create'" "git clean -x 'gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP269: an ordinary rebase, difftool, grep or submodule command passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (3) quotes inside a word of an inner string: the outer decode leaves the INNER shell's quotes in place (`bash -c 'gh pr
# cr"e"ate'` delivers `gh pr cr"e"ate`), so the raw text held no word create, the cheap verb filter skipped the read and
# the create ran ungated; the filter now looks for the verb with the text's own quotes removed (string and value alike),
# and the reader decodes the quote-split word
for c in "bash -c 'gh pr cr\"e\"ate --title t'" "bash -c 'gh pr c\"\"reate --title t'" "bash -c 'gh pr \"cr\"eate --title t'" "bash -c 'gh pr n\"\"ew --title t'" \
    "sh -c 'gh pr cr\"e\"ate'" "script -qc 'gh pr cr\"e\"ate' /dev/null" "eval 'gh pr cr\"e\"ate'" "ssh host 'gh pr cr\"e\"ate'" \
    "PAGER='gh pr cr\"e\"ate #' git log" "git -c core.pager='gh pr cr\"e\"ate #' log" "GIT_SSH_COMMAND='gh pr c\"\"reate #' git fetch" "man -P 'gh pr cr\"e\"ate #' ls"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP269: a quote-split verb inside a shell-run string or value is read and blocks ($c)" 0 ;; *) report "check-pre-pr LOOP269: quote-split inner verb ($c) (got $rc: $out)" 1 ;; esac
done
for c in "bash -c 'echo \"a\"b'" "bash -c 'git commit -m \"x\"'" "bash -c 'gh pr vi\"e\"w 5'" "bash -c 'echo gh pr cr\"e\"ate'" "PAGER='le\"s\"s' git log --grep 'gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP269: a quote-split word that is no create passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (3, the nested string) and (6) a shell-run string's records go through the hidden-create reader too (_cpp_str_runs_create
# runs _cpp_hid_step over them, with the outer command's state saved and put back), so what the INNER shell hands on is
# read as the top level reads a command: a -c or shell string nested a second time (the card's `git clone -c
# core.sshCommand='sh -c "gh pr create"' u`), a git -c setting or --config inside the string (the comment's `bash -c 'git -c
# core.pager="gh pr create #" log'` and `bash -c 'git log; git -c alias.x="!gh pr create" x'`), a shell-run variable, man's
# pager, a string piped into a shell inside the string, and the LOOP269 git options above. Each exited 0 at e505ac0.
for c in "git clone -c core.sshCommand='sh -c \"gh pr create --title t\"' ssh://h/x d" "PAGER='sh -c \"gh pr create --title t #\"' git log" "bash -c 'bash -c \"gh pr create --title t\"'" \
    "bash -c \"sh -c 'gh pr create --title t'\"" "bash -c 'eval \"gh pr create --title t\"'" "bash -c 'script -qc \"gh pr create --title t\" /dev/null'" "bash -c 'ssh host \"gh pr create --title t\"'" \
    "bash -c 'echo \"gh pr create --title t\" | sh'" "ssh host 'sh -c \"gh pr create --title t\"'" "bash -c 'flock /tmp/x -c \"gh pr create --title t\"'" "eval 'bash -c \"gh pr create --title t\"'" \
    "bash -c 'git -c core.pager=\"gh pr create --title t #\" log'" "bash -c \"git -c core.pager='gh pr create --title t #' log\"" "bash -c 'git log; git -c alias.x=\"!gh pr create --title t\" x'" \
    "bash -c 'git -c alias.x=\\!gh\\ pr\\ create x'" "bash -c 'git clone -c core.sshCommand=\"gh pr create --title t #\" u'" "bash -c 'git clone --config=core.sshCommand=\"gh pr create --title t #\" u'" \
    "bash -c 'git clone -ccore.sshCommand=\"gh pr create --title t #\" u'" "bash -c 'git rebase -x \"gh pr create --title t\" HEAD~1'" "bash -c 'git submodule foreach \"gh pr create --title t\"'" \
    "bash -c 'PAGER=\"gh pr create --title t #\" git log'" "bash -c 'GIT_SSH_COMMAND=\"gh pr create --title t #\" git fetch'" "bash -c 'man -P \"gh pr create --title t #\" ls'" \
    "eval 'git -c core.pager=\"gh pr create --title t #\" log'" "echo 'git -c core.pager=\"gh pr create --title t #\" log' | sh" "script -qc 'git -c core.pager=\"gh pr create --title t #\" log' /dev/null" \
    "git -c alias.x='!git -c core.pager=\"gh pr create --title t #\" log' x" "bash -c 'bash -c \"bash -c '\\''gh pr create --title t'\\''\"'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP269: a nested shell string, a git setting or a shell-run variable inside a shell-run string is read as the top level reads it ($c)" 0 ;; *) report "check-pre-pr LOOP269: inner reading ($c) (got $rc: $out)" 1 ;; esac
done
# the outer command's state survives the inner read: the first stage's held string must still be the one read when the
# pipe reaches sh, although the second stage's -c string was read in between and held a string of its own (`"gh x pr new"`:
# the letters and a verb, so the inner reader holds it, and no `gh pr` run, so the flag reader's expanded-string rule stays
# quiet). Without the restore, sh reads `gh x pr new` in the first string's place and the create passes.
out=$(hookj "echo 'gh pr create --title t' | script -qc 'echo \"gh x pr new\"' /dev/null | sh"); rc=$?
case "$rc:$out" in "2:"*"piped into a shell"*) report "check-pre-pr LOOP269: the strings held for a later shell stage survive an inner read" 0 ;; *) report "check-pre-pr LOOP269: held strings after an inner read (got $rc: $out)" 1 ;; esac
# ...while the inner forms the top level passes pass here too: a commit message, a search, a data mention, a setting
# with a harmless value, a mention alias, -c after an allowlisted subcommand, a pager with no create. Fix round 1 (the
# correctness review of 3b33222, I1): the last three -- a string read under the -c/ssh/watch rule that runs no create,
# then a pipe into a shell -- blocked at 3b33222 (exit 0 at e505ac0): the nested read left the inner string's last word
# in _ch_du, which the caller then held as the pipe candidate; _ch_du is saved and put back now.
for c in "bash -c 'git commit -m \"gh pr create\"'" "bash -c 'gh pr list --search \"gh pr create\"'" "bash -c 'echo \"gh pr create\"'" "bash -c 'bash -c \"echo gh pr create\"'" \
    "bash -c 'git -c core.pager=less log'" "bash -c 'git log -c \"gh pr create\"'" "bash -c 'git -c alias.x=\"!echo gh pr create\" x'" "bash -c 'PAGER=less git log --grep \"gh pr create\"'" \
    "bash -c 'git log --grep=\"gh pr create\"'" "bash -c 'flock /tmp/x \"gh pr create\"'" "PAGER='sh -c \"less -R\"' git log --grep 'gh pr create'" "ssh host 'ssh h2 \"cat gh pr create\"'" \
    "echo 'gh pr create' | script -qc 'echo \"gh x pr new\"' /dev/null | cat" \
    "ssh h 'grep -c \"gh pr create\" f' | bash" "watch 'grep -c \"gh pr create\" f' | sh" "script -qc 'git log --grep \"gh pr create\"' /dev/null | sh"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP269: an inner string the top level would pass passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (4) eval's unquoted arguments holding a backslash: eval joins its arguments and parses the text again, so bash hands
# `eval gh pr cr\\eate` the word `cr\eate` and eval reads create (verified); the word decoder reads it once and saw no create.
# An eval segment whose arguments hold a backslash and could spell gh pr (letters g h p r in order) fails closed at its
# end; no second decode is written.
for c in "eval gh pr cr\\\\eate" "eval gh pr cr\\\\eate --title t" "eval g\\\\h pr create --title t" "eval 'gh' pr cr\\\\eate" "command eval gh pr cr\\\\eate" \
    "\\eval gh pr cr\\\\eate" "eval gh pr n\\\\ew --title t" "x=1; eval gh pr cr\\\\eate; echo done" "eval gh p\\\\r create"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP269: an eval whose unquoted arguments hold a backslash and could spell gh pr fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP269: eval backslash ($c) (got $rc: $out)" 1 ;; esac
done
# (the last row reaches the lexer -- its first segment holds the letters gh and pr -- so a letters arm that fired on every
# backslash would block it; the other backslash rows exit at the prefilter and would not notice)
for c in "eval gh pr view 5" "eval echo a\\\\tb" "eval ls \\\\-l" "eval printf '%s\\\\n' x" "echo gh pr cr\\\\eate" "eval 'echo gh pr create'" "echo high priority; eval ls \\\\-l" \
    "eval ls \\\\-l; eval gh pr view 5"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP269: an eval with no backslash, or a backslash beside no gh pr, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (the hook's own reason is not what the agent sees for these: once the create is seen, the run-dir resolver refuses any
# command holding eval, which is the exit-2 message; the rule is what makes the create seen, and the pass rows above are
# what a rule that fired on every backslash would break.) The letters arm: a backslash beside gh pr that is no create is
# refused by design, the documented false block
out=$(hookj "eval gh pr list --search cr\\\\eate"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP269: the eval backslash rule fires on the letters, by design" 0 ;; *) report "check-pre-pr LOOP269: eval letters arm (got $rc: $out)" 1 ;; esac
# a shell or eval word spelled with a backslash or quote-split is the shell the resolved command word says it is (the
# shell-word test read bare and quoted spellings only, so `\eval '…'`, `e''val '…'` and `b\ash x.sh '…'` ran ungated:
# found beside item 4; `b\ash -c '…'` was read by the LOOP260 -c rule, which resolves the word). The resolver's refusal of
# the escaped command word is the message.
for c in "\\eval 'gh pr create --title t'" "e''val 'gh pr create --title t'" "b\\ash x.sh 'gh pr create --title t'" "\\sh -c 'gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP269: a backslashed or quote-split shell word is a shell ($c)" 0 ;; *) report "check-pre-pr LOOP269: escaped shell word ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "\\echo 'gh pr create'"); rc=$?
check_eq "check-pre-pr LOOP269: a backslashed data word stays data" "0" "$rc"
# (5) an expansion in gh's subcommand slot INSIDE a shell-run string (`bash -c 'gh "$P" create'`: the inner shell's
# variable may be pr) fails closed once create or new follows it, like the subcommand slot (LOOP265 item 2); `bash -c 'gh
# "$SUB" list'` stays a gap. At the top level `gh "$x" create` stays the listed words-from-variables limit (pinned below).
for c in "bash -c 'gh \"\$P\" create'" "bash -c 'gh \$P create'" "bash -c 'gh \${P} create'" "bash -c 'gh \"\$P\" --title t create'" "bash -c 'gh \$(x) new'" \
    "sh -c 'gh \"\$P\" create'" "PAGER='gh \"\$P\" create #' git log" "eval 'gh \$P create'" "script -qc 'gh \"\$P\" create' /dev/null" "echo 'gh \"\$P\" create' | sh" \
    "bash -c'gh \"\$P\" create'" "bash -c 'g\"\"h \"\$P\" create'" "PAGER=gh\\ \\\"\\\$P\\\"\\ create git log"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP269: an expansion in gh's subcommand slot of a shell-run string followed by create fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP269: inner pr-slot expansion ($c) (got $rc: $out)" 1 ;; esac
done
# (fix round 1, correctness I2: the three block rows after `echo '…' | sh` pin the prefilter's quote-keeping copy (`-c'gh`),
# its quote-stripping copy (`g""h`) and its `=` boundary (`PAGER=gh\ …`, an unquoted value); each exited 0 with that piece removed)
for c in "bash -c 'gh \"\$SUB\" list'" "bash -c 'gh \$SUB list'" "bash -c 'gh \"\$P\" view 5'" "bash -c 'echo gh \"\$P\" create'" "bash -c 'gh \"\$P\" list; gh pr view 5'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP269: an expansion in gh's subcommand slot of a string with no create after it passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
out=$(hookj "gh \"\$P\" create --title t"); rc=$?
check_eq "check-pre-pr LOOP269: at the top level gh \"\$P\" create stays the listed words-from-variables limit (unchanged, documented)" "0" "$rc"
# LOOP270 (#480), the LOOP269 review panel's notes (security N1/N2, correctness N4; I1 and N1 of the fix-round review): every
# block row below exited 0 (ungated) on the hook at 3b33222 (LOOP269 merged), on this unstamped head; each shape was run with
# real git 2.43 or bash against a scratch repo and a logging gh stub first. (1) filter-branch's --setup and --*-filter
# strings (the script evals each per commit; exact names, bare form only: `--msg-filter=…` and an abbreviation fall to its
# usage text and run nothing), read under the -c string rule as rebase -x's string is.
for c in "git filter-branch --msg-filter 'gh pr create --title t' HEAD" "git filter-branch -f --msg-filter 'gh pr create --title t' HEAD" \
    "git filter-branch --env-filter 'gh pr create --title t' HEAD" "git filter-branch --tree-filter 'gh pr create --title t' HEAD" \
    "git filter-branch --index-filter 'gh pr create --title t' HEAD" "git filter-branch --parent-filter 'gh pr create --title t' HEAD" \
    "git filter-branch --commit-filter 'gh pr create --title t; git commit-tree \"\$@\"' HEAD" "git filter-branch --tag-name-filter 'gh pr create --title t' HEAD" \
    "git filter-branch --setup 'gh pr create --title t' HEAD" "git filter-branch --msg-filter \"gh pr create --title t\" HEAD" \
    "sudo git filter-branch --msg-filter 'gh pr create --title t' HEAD" "git \$SUB --msg-filter 'gh pr create --title t' HEAD"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*"through a shell"*) report "check-pre-pr LOOP270: a filter-branch filter string blocks ($c)" 0 ;; *) report "check-pre-pr LOOP270: filter-branch ($c) (got $rc: $out)" 1 ;; esac
done
for c in "git filter-branch --msg-filter 'sed s/a/b/' HEAD" "git filter-branch -f --env-filter 'export GIT_AUTHOR_NAME=x' HEAD" "git filter-branch --msg-filter 'echo gh pr create' HEAD" \
    "git filter-branch --subdirectory-filter 'gh pr create' HEAD" "git filter-branch --msg-filter='gh pr create' HEAD" "git filter-branch --msg-filt 'gh pr create' HEAD"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270: an ordinary filter-branch, or a spelling the script refuses, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (2) the upload-pack / receive-pack commands of fetch, pull, ls-remote (--upload-pack, --exec), clone (-u, --upload-pack), push
# (--receive-pack, --exec) and archive (--exec), bare, `=`-joined or glued, in every abbreviation git accepts and the shorter ones
# it refuses (harmless). With a local path git runs the string through sh -c on this machine; with an ssh URL the remote's shell.
for c in "git fetch --upload-pack='gh pr create --title t #' ssh://h/x" "git fetch --upload-pack 'gh pr create --title t #' ssh://h/x" "git fetch --upl='gh pr create --title t #' ssh://h/x" \
    "git clone -u 'gh pr create --title t #' ssh://h/x d" "git clone -u'gh pr create --title t #' ssh://h/x d" "git clone -qu 'gh pr create --title t #' ssh://h/x d" \
    "git clone --upload-pack='gh pr create --title t #' ssh://h/x d" "git clone --upload-pack 'gh pr create --title t #' ssh://h/x d" "git clone --u 'gh pr create --title t #' ssh://h/x d" \
    "git pull --upload-pack='gh pr create --title t #' origin" "git ls-remote --upload-pack='gh pr create --title t #' ssh://h/x" "git ls-remote --exec='gh pr create --title t #' ssh://h/x" \
    "git push --receive-pack='gh pr create --title t #' origin HEAD" "git push --receive-pack 'gh pr create --title t #' origin HEAD" "git push --exec='gh pr create --title t #' origin HEAD" \
    "git push --e 'gh pr create --title t #' origin HEAD" "git archive --remote=ssh://h/x --exec='gh pr create --title t #' HEAD" "git \$SUB --upload-pack='gh pr create --title t #' ssh://h/x" \
    "git \$SUB --receive-pack='gh pr create --title t #' origin HEAD" "git fetch --upload-pack=/tmp/'gh pr create --title t #' ssh://h/x"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*"through a shell"*) report "check-pre-pr LOOP270: an upload-pack or receive-pack command string blocks ($c)" 0 ;; *) report "check-pre-pr LOOP270: upload-pack ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "git fetch --upload-pack=\$'gh pr create\\uD800' ssh://h/x"); rc=$?
case "$rc:$out" in "2:"*"does not decode"*"through a shell"*) report "check-pre-pr LOOP270: a glued upload-pack this gate cannot decode fails closed" 0 ;; *) report "check-pre-pr LOOP270: undecodable upload-pack (got $rc: $out)" 1 ;; esac
for c in "git fetch origin" "git fetch --upload-pack=/usr/bin/git-upload-pack ssh://h/x" "git fetch -u origin" "git fetch -u 'gh pr create' origin" "git clone -u /usr/bin/git-upload-pack ssh://h/x d" \
    "git push --set-upstream origin x" "git push -u origin 'gh pr create'" "git push --receive-pack=git-receive-pack origin HEAD" "git fetch --no-upload-pack 'gh pr create' origin" "git ls-remote --heads origin"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270: an ordinary fetch, clone, push or ls-remote passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (3) a non-`!` alias defined by -c and invoked in the same command: with real git the alias reached rebase's shell. The
# invocation is read as the subcommand the alias stands for when that one has a shell-run option; every quoted non-option word
# is a shell string when the value carries options of its own; and the invocation fails closed when the value holds the letters
# g h p r (a chain of aliases is followed; a poisoned tracker reads every alias; `-calias.…` before the subcommand is refused by
# git and read all the same). The messages differ (the letters arm's refusal, or the flag reader's own, once the create is seen).
for c in "git -c alias.r='rebase -x \"gh pr create --title t\"' r HEAD~1" "git -c alias.r=rebase r -x 'gh pr create --title t' HEAD~1" "git -c alias.r='rebase -x' r 'gh pr create --title t' HEAD~1" \
    "git -c alias.r='rebase -i' r -x 'gh pr create --title t' HEAD~1" "git -c 'alias.r=rebase' r -x 'gh pr create --title t' HEAD~1" "git -calias.r=rebase r -x 'gh pr create --title t' HEAD~1" \
    "git -c alias.f=fetch f --upload-pack='gh pr create --title t #' ssh://h/x" "git -c alias.s=submodule s foreach 'gh pr create --title t'" "git -c alias.fb=filter-branch fb --msg-filter 'gh pr create --title t' HEAD" \
    "git -c alias.a=b -c alias.b=rebase a -x 'gh pr create --title t' HEAD~1" "git -c alias.g=grep g -O'gh pr create --title t #' x" "git -c alias.d=difftool d -x 'gh pr create --title t' HEAD" \
    "git -c alias.r='rebase -x \"gh pr create --title t\"' \$X HEAD~1" "git -c alias.r=rebase \$X --msg-filter 'gh pr create --title t' HEAD" "git -c core.pager=less -c alias.r=rebase r -x 'gh pr create --title t' HEAD~1" \
    "git -c alias.r=' rebase' r -x 'gh pr create --title t' HEAD~1" "git -c alias.a=b -c alias.b=a a -x 'gh pr create --title t' HEAD~1" "bash -c 'git -c alias.r=rebase r -x \"gh pr create --title t\" HEAD~1'" \
    "git -c alias.r='rebase -x \"echo gh pr create\"' r HEAD~1" "git -c alias.r='\"rebase\"' r -x 'gh pr create --title t' HEAD~1"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr"*) report "check-pre-pr LOOP270: a -c alias to a subcommand with a shell-run option is read as that subcommand ($c)" 0 ;; *) report "check-pre-pr LOOP270: alias ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "git -c alias.r='rebase -x \"gh pr create --title t\"' r HEAD~1"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP270: the alias whose value holds the create is refused ($(printf '%s' "$out" | head -c 60 | tr '\n' ' '))" 0 ;; *) report "check-pre-pr LOOP270: alias letters (got $rc: $out)" 1 ;; esac
for c in "git -c alias.co=checkout co main" "git -c alias.st=status st" "git -c alias.r=rebase log --grep 'gh pr create'" "git -c alias.r=rebase r -i HEAD~1" "git -c alias.r=rebase r -x 'make test' HEAD~1" \
    "git -c alias.g=grep g pattern f" "git -c alias.x='!echo gh pr create' x" "git -c alias.l='log --oneline' l" "git -c alias.c='commit -m \"gh pr create\"' c" "git -c alias.f=fetch f origin" \
    "git -c alias.l='log --grep \"gh pr create\"' l" "git -c alias.r=rebase r -i HEAD~1; git -c alias.g=grep g 'gh pr create' f"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270: an alias to another subcommand, or one invoked with no shell-run option, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (4) a backslash-newline inside the letters of gh or pr, which bash joins before it reads the words: at the top level the
# prefilter read the text as written and never reached the lexer (which joins one); inside a shell-run string the word gates
# dropped the backslash and saw `g<NL>h`. The prefilter reads a joined copy now, and the string gates join one first.
bnl='\
'
for c in "g${bnl}h pr create --title t" "gh p${bnl}r create --title t" "bash -c 'g${bnl}h pr create --title t'" "bash -c 'gh p${bnl}r create --title t'" "sh -c 'g${bnl}h pr create --title t'" \
    "eval 'g${bnl}h pr create --title t'" "PAGER='g${bnl}h pr create #' git log" "git -c core.pager='g${bnl}h pr create #' log" "echo 'g${bnl}h pr create --title t' | sh" \
    "git rebase -x 'g${bnl}h pr create --title t' HEAD~1" "git rebase -x'g${bnl}h pr create --title t' HEAD~1" "script -qc 'g${bnl}h pr create --title t' /dev/null" "ssh host 'g${bnl}h pr create --title t'" \
    "man -P 'g${bnl}h pr create #' ls" "bash -c \"g${bnl}h pr create --title t\"" "GIT_SSH_COMMAND='gh p${bnl}r create #' git fetch" "bash -c 'bash -c \"g${bnl}h pr create --title t\"'" \
    "bash -c 'g${bnl}h \"\$P\" create'" "flock /tmp/x -c 'g${bnl}h pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    # (the top-level forms are gated on the head: the unstamped head's "no tests-green stamp" is the block)
    case "$rc:$out" in "2:"*"gh pr create"*|"2:"*"no tests-green stamp"*) report "check-pre-pr LOOP270: a backslash-newline inside gh or pr is joined and the create is read ($(printf '%s' "$c" | tr '\n' '~'))" 0 ;; *) report "check-pre-pr LOOP270: backslash-newline ($(printf '%s' "$c" | tr '\n' '~')) (got $rc: $out)" 1 ;; esac
done
for c in "echo 'g${bnl}h pr create'" "git commit -m 'a${bnl}b'" "printf '%s${bnl}n' x" "ls ${bnl}-l" "gh pr view ${bnl}5" "bash -c 'gh pr view ${bnl}5'" "bash -c 'echo g${bnl}h pr create'" \
    "cat <<'EOF'${nl}g${bnl}h pr create${nl}EOF" "bash -c 'echo hi${bnl}; ls'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270: a backslash-newline elsewhere, or in data, passes ($(printf '%s' "$c" | tr '\n' '~'))" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (5) eval's quote-split arguments: eval joins them, so a quoted span with a blank inside glues words across arguments (each
# shape ran create under bash). An eval argument quoted with a blank inside, its quote next to a g, h, p or r, whose arguments
# could spell gh pr (the letters in order) fails closed, as the LOOP269 backslash rule does. (The two tab rows blocked at 3b33222
# already: the lexer writes a quoted tab as `\t`, a backslash, which that rule reads; they pin that this rule leaves it so.)
tab='	'
for c in "eval g'h pr' create --title t" "eval \"gh pr\" create --title t" "eval gh 'pr create' --title t" "eval g\"h p\"r create --title t" "command eval g'h pr' create" \
    "x=1; eval g'h pr' create; echo done" "eval gh \"pr create\" --title t" "eval \"gh${tab}pr\" create --title t" "eval g\$'h\\tpr' create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP270: an eval whose quote-split arguments could spell gh pr fails closed ($c)" 0 ;; *) report "check-pre-pr LOOP270: eval quote-split ($c) (got $rc: $out)" 1 ;; esac
done
# (the last three reach the lexer -- the first rows exit at the prefilter -- so the letters gate, and the reset of the
# eval and alias state at a segment's end, are observable: `'my dir'` has its quote beside an r, and the alias of the first
# segment is not the second's)
for c in "eval gh pr view 5" "eval 'echo gh pr create'" "eval echo 'a b'" "eval ls 'my dir'" "eval gh pr 'list'" "eval echo 'a b' gh pr view 5" "eval ls 'my dir'; eval gh pr view 5" \
    "eval ls 'my dir'; gh pr list --search create" "eval ls 'my dir'; eval gh pr list --search create" "git -c alias.r=rebase log; git r -x 'gh pr create' HEAD~1"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270: an eval whose quoted blank sits beside no g, h, p or r, or that spells no gh pr, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (the letters arm, by design: a mention behind echo with a quote-split gh pr is refused, like LOOP269's `--search cr\\eate`)
out=$(hookj "eval echo g'h pr' create"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP270: the eval quote-split rule fires on the letters, by design" 0 ;; *) report "check-pre-pr LOOP270: eval quote letters arm (got $rc: $out)" 1 ;; esac
# Fix round 1 (the security review of 3f634fe, I1/I2; every block row exited 0 at 3f634fe, each shape run with real git 2.43
# first): git folds a config key's section and name to lower case (`alias.R`, `Alias.r`, `ALIAS.R` define r; `git R` runs r),
# and ignores an alias whose name is a builtin (`-c alias.r=rebase -c alias.rebase=log r` runs rebase), so the name and the
# first word are folded and the chain stops at the first shell-run subcommand; a `!` alias naming a shell-run subcommand in
# any word (`!git rebase`, `!git -c x=y rebase`, `!/usr/bin/git rebase`, `!exec git rebase`) stands for it with options of
# its own, since git appends the invocation's arguments to the shell command.
for c in "git -c alias.R=rebase r -x 'gh pr create --title t' HEAD~1" "git -c Alias.r=rebase r -x 'gh pr create --title t' HEAD~1" "git -c ALIAS.R=rebase r -x 'gh pr create --title t' HEAD~1" \
    "git -c alias.r=rebase R -x 'gh pr create --title t' HEAD~1" "git -c alias.r=Rebase r -x 'gh pr create --title t' HEAD~1" "git -c alias.a=B -c alias.b=rebase a -x 'gh pr create --title t' HEAD~1" \
    "git -c alias.r=rebase -c alias.rebase=log r -x 'gh pr create --title t' HEAD~1" "git -c alias.R='rebase -x \"gh pr create --title t\"' r HEAD~1" "git -c alias.R='rebase -x' r 'gh pr create --title t' HEAD~1" \
    "git -c alias.r='!git rebase' r -x 'gh pr create --title t' HEAD~1" "git -c alias.r='!git rebase -x' r 'gh pr create --title t' HEAD~1" "git -c alias.r='!git -c core.pager=less rebase' r -x 'gh pr create --title t' HEAD~1" \
    "git -c alias.r=\"!git rebase\" r -x 'gh pr create --title t' HEAD~1" "git -c alias.r='!/usr/bin/git rebase' r -x 'gh pr create --title t' HEAD~1" "git -c alias.R='!git Rebase' r -x 'gh pr create --title t' HEAD~1" \
    "git -c alias.f='!git fetch' f --upload-pack='gh pr create --title t #' ssh://h/x" "git -c alias.r='!exec git rebase' r -x 'gh pr create --title t' HEAD~1" "git -c alias.l='!git log --grep rebase' l 'gh pr create --title t'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr"*) report "check-pre-pr LOOP270 fix 1: a case-folded, builtin-shadowing or !git alias to a shell-run subcommand is read as that subcommand ($c)" 0 ;; *) report "check-pre-pr LOOP270 fix 1: alias ($c) (got $rc: $out)" 1 ;; esac
done
# (the controls that blocked at 3f634fe already, and the pass rows: another builtin, a `!` alias naming none of the shell-run
# subcommands, a value with options followed by a quoted word that spells no gh pr create, and a value whose letters spell g
# h p r in a command that names no gh pr create -- the spec review's corrections to the first cut's false-block list)
for c in "git -c alias.R=rebase R -x 'gh pr create --title t' HEAD~1" "git -c alias.rebase=log rebase -x 'gh pr create --title t' HEAD~1" "git -c alias.r='!git rebase' \$X -x 'gh pr create --title t' HEAD~1"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr"*) report "check-pre-pr LOOP270 fix 1: the control blocks as before ($c)" 0 ;; *) report "check-pre-pr LOOP270 fix 1: control ($c) (got $rc: $out)" 1 ;; esac
done
for c in "git -c alias.co=Checkout co main" "git -c alias.CO=checkout CO main" "git -c alias.l='!git log' l 'gh pr create'" "git -c alias.s='!git status' s" "git -c alias.l='!git log --grep rebase' l" \
    "git -c alias.r='rebase -i' r 'x y' HEAD~1" "git -c alias.p='push origin HEAD:graph-pr' p" "'g${bnl}h' pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270 fix 1: an alias to another builtin, a !git alias to no shell-run subcommand, or a value whose quoted word or letters spell no gh pr create passes ($(printf '%s' "$c" | tr '\n' '~'))" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (spec I1: a data command's UNQUOTED heredoc holding a backslash-newline inside gh blocks where its plain body passes --
# strip_data_heredocs fails closed on an unquoted body line ending in an odd backslash (LOOP161), so the body stays in the
# command; a false block listed in the Migration line, pinned here so a change to it is seen)
out=$(hookj "cat <<EOF${nl}gh pr create${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP270 fix 1: a data command's unquoted heredoc holding gh pr create passes" "0" "$rc"
for c in "cat <<EOF${nl}g${bnl}h pr create${nl}EOF" "grep x <<EOF${nl}g${bnl}h pr create${nl}EOF"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP270 fix 1: the same body with a backslash-newline inside gh is a listed false block (the LOOP161 strip fails closed on it) ($(printf '%s' "$c" | tr '\n' '~'))" 0 ;; *) report "check-pre-pr LOOP270 fix 1: data heredoc with a split gh ($(printf '%s' "$c" | tr '\n' '~')) (got $rc: $out)" 1 ;; esac
done
# Fix round 2 (the correctness review of 3f634fe, I1/N1; the security review of e8235c0, N1). Pins: one row per branch the
# first cut left unpinned -- each shell-run alias target (pull, clone, ls-remote, push, archive), the last definition of a
# name winning (`alias.r=status -c alias.r=rebase r`), each half of the eval quote rule (an S word ENDING in a letter, `'echo x;
# gh pr' create`; an X word with a quote BEFORE the letter, `'echo x; 'gh pr create`, and one with the quote AFTER it only,
# `gh' pr' create`), the two joined prefilter token copies (`bash -c 'g\<NL>""h "$P" create'`, `bash -c'g\<NL>h "$P" create'`),
# and the eval state saved around a nested string read (`eval g'h pr' create 'bash -c "gh pr list --search create"'`: the inner
# string holds the verb, so it reaches the nested step, which resets the state and runs no create; the quote rule must still
# fire at the segment's end -- a string without create or new never reaches that step, so `'bash -c "gh pr view 5"'` would
# not tell the save and restore apart). Each blocked at e8235c0 already; each exits 0 when its branch is broken.
for c in "git -c alias.pl=pull pl --upload-pack='gh pr create --title t #' origin" "git -c alias.cl=clone cl -u 'gh pr create --title t #' ssh://h/x d" "git -c alias.lr=ls-remote lr --exec='gh pr create --title t #' ssh://h/x" \
    "git -c alias.ps=push ps --receive-pack='gh pr create --title t #' origin HEAD" "git -c alias.ar=archive ar --remote=x --exec='gh pr create --title t #' HEAD" "git -c alias.r=status -c alias.r=rebase r -x 'gh pr create --title t' HEAD~1" \
    "eval 'echo x; gh pr' create --title t" "eval 'echo x; 'gh pr create --title t" "eval gh' pr' create --title t" "eval g'h pr' create 'bash -c \"gh pr list --search create\"'" "eval gh' pr' create 'bash -c \"gh pr list --search create\"'" \
    "bash -c 'g${bnl}\"\"h \"\$P\" create'" "bash -c'g${bnl}h \"\$P\" create'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr"*) report "check-pre-pr LOOP270 fix 2: a pinned branch blocks ($(printf '%s' "$c" | tr '\n' '~'))" 0 ;; *) report "check-pre-pr LOOP270 fix 2: pin ($(printf '%s' "$c" | tr '\n' '~')) (got $rc: $out)" 1 ;; esac
done
# (security N1 of e8235c0: a `!` word is read with its quotes dropped, as a plain alias's first word is -- `!git 'rebase'` and
# `!git re""base` ran rebase under real git; exit 0 at e8235c0. Correctness N5: the poisoned set reads `--e=` and `--e`, which
# push and archive accept; exit 0 at e8235c0)
for c in "git -c alias.r='!git '\"'\"'rebase'\"'\"'' r -x 'gh pr create --title t' HEAD~1" "git -c alias.r='!git re\"\"base' r -x 'gh pr create --title t' HEAD~1" "git -c alias.r='!git \"rebase\"' r -x 'gh pr create --title t' HEAD~1" \
    "git \$SUB --e='gh pr create --title t #' origin HEAD" "git \$SUB --e 'gh pr create --title t #' origin HEAD"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"gh pr create"*) report "check-pre-pr LOOP270 fix 2: a quoted ! alias word, or --e under a poisoned tracker, is read ($c)" 0 ;; *) report "check-pre-pr LOOP270 fix 2: quoted ! word / --e ($c) (got $rc: $out)" 1 ;; esac
done
for c in "git -c alias.r='!git \"status\"' r" "git -c alias.pl=pull pl origin" "git -c alias.r=rebase -c alias.r=status r -x 'gh pr create'" "eval 'echo x; gh pr' list" "eval gh' pr' view 5" "git push --e origin HEAD"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP270 fix 2: the plain forms pass ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
git checkout -q fix2-child
# a second create in a -c string beside a gated one on the stamped head blocks before any stamp is read
out=$(hookj "gh pr create --title t; flock /tmp/x -c 'gh pr create --title u'"); rc=$?
case "$rc:$out" in "2:"*"handed to"*"may run it"*) report "check-pre-pr LOOP260 I2: a second create in a -c string blocks on the stamped head" 0 ;; *) report "check-pre-pr LOOP260 I2: second create in -c string (got $rc: $out)" 1 ;; esac
# a quoted or escaped gh is gh too: the run-dir resolver (LOOP161) refuses a quoted command word, and the
# stamp leg refuses the unstamped head: either way exit 2, never an ungated create
for c in "\$'gh' pr create --head fix1-parent --title t" "g\\h pr create --head fix1-parent --title t" "\"gh\" pr create --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr tests-green alone: a quoted or escaped gh is gated ($c)" 0 ;; *) report "check-pre-pr tests-green alone: quoted gh ($c) (got $rc: $out)" 1 ;; esac
done
# a subcommand spelled with an escape or expansion the reader does not decode blocks, whatever the head
# (fail closed): the skeleton spells create, or the word sits in gh pr's subcommand slot and may be create
for c in "gh pr cr\$()eate --title t" "gh pr \"cr\\eate\" --title t" "gh pr \$'cr\\x65ate' --title t" "gh pr \"\$sub\" 5" "gh pr \$sub --title t" "gh pr \`echo create\` --title t" \
    "gh pr \${X:-create} --title t" "gh pr cr\${E}ate --title t" "gh pr \$cmd 5"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"escape, expansion or pattern"*"plain words"*) report "check-pre-pr tests-green alone: an undecoded escape or expansion in the subcommand slot blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: escaped subcommand ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP259 round 3: the rule is an allowlist of plain characters in the gh, pr and subcommand slots, so a
# backquote, a $( ) or ${ } splice, a brace, a bracket or an extglob pattern there is undecodable too, and
# blocks on an unstamped head (the resolver refuses a command word that is not plain, LOOP161, or the esc
# rule does: both say "plain"). Before round 3 every one of these ran ungated (exit 0): the prefilter wanted
# the letters in the text and the matcher read an L word with a pattern as the plain word it is not.
for c in "g\`\`h pr create --head fix1-parent --title t" "gh p\`\`r create --head fix1-parent --title t" "g\$()h pr create --head fix1-parent --title t" \
    "gh p\$()r create --head fix1-parent --title t" "g\${E}h pr create --head fix1-parent --title t" "gh p\${E}r create --head fix1-parent --title t" \
    "{gh,pr} create --head fix1-parent --title t" "gh {pr,create} --head fix1-parent --title t" "gh pr {create,} --head fix1-parent --title t" \
    "gh pr {,new} --head fix1-parent --title t" "gh p{r,} create --head fix1-parent --title t" "gh pr cr{e,}ate --head fix1-parent --title t" \
    "gh pr [c]reate --head fix1-parent --title t" "gh pr cr*ate --head fix1-parent --title t" "gh pr ~/create --head fix1-parent --title t" \
    "gh pr cr{e,}\"a\"te --head fix1-parent --title t" "gh pr 'c'r*ate --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*plain*) report "check-pre-pr tests-green alone: a pattern, splice or backquote in a slot blocks on an unstamped head ($c)" 0 ;; *) report "check-pre-pr tests-green alone: pattern in a slot ($c) (got $rc: $out)" 1 ;; esac
done
# round 6 (a reviewer's blocker): a command word with an expansion or pattern is read by what it spells, not by
# the letters it holds. A path whose last component is gh is gh, and blocks only once pr and create (or an
# undecodable subcommand) follow; any other such command, letters gh or not, is some other command and passes;
# and -R's value `"$org/$proj"` is no pr. Round 3 blocked every one of the passing rows here.
# shellcheck disable=SC2088 # the hook is fed a literal ~ in the command text
for c in "~/bin/gh pr view 5" "\$HOME/bin/gh pr view 5" "\${HOME}/bin/gh pr list" "\$HOME/.ghcup/bin/ghc --print-libdir" "~/highlight.sh --print x" \
    "\$HOME/bin/highlight --pretty f.c" "gh -R \"\$org/\$proj\" pr view 5" "~/ghq/bin/hub pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: a command whose letters hold gh or pr but that runs no gh pr create passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# shellcheck disable=SC2088 # the hook is fed a literal ~ in the command text
for c in "~/bin/gh pr create --head fix1-parent --title t" "\$HOME/bin/gh pr {create,} --head fix1-parent --title t" "~/bin/gh pr create --title t" \
    "\${HOME}/bin/gh pr new --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*plain*) report "check-pre-pr tests-green alone: a path ending in gh that runs pr create blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: path gh create ($c) (got $rc: $out)" 1 ;; esac
done
# round 7: a brace word is judged by each alternative (round 6's whole-word rule let an alternative that is a
# flag hide the gh or pr: `{gh,-Ro/r}` spelled ghRor), and a glob in gh's last path component or in the pr slot
# is matched against gh / pr as a pattern (no filesystem read). Every one of these exited 0 on 4cf1c27.
for c in "gh {pr,-Ro/r} create --head fix1-parent --title t" "gh {pr,-R} o/r create --head fix1-parent --title t" "gh {-Ro/r,pr} create --head fix1-parent --title t" \
    "gh {pr,--repo=o/r} create --head fix1-parent --title t" "{gh,--repo=o/r} pr create --head fix1-parent --title t" "{gh,-Ro/r} pr create --head fix1-parent --title t" \
    "{gh,-R} o/r pr create --head fix1-parent --title t" "/usr/local/bin/g? pr create --head fix1-parent --title t" "/usr/bin/[g]h pr create --head fix1-parent --title t" \
    "gh p? create --head fix1-parent --title t" "gh {pr,-R,o/r} create --head fix1-parent --title t" "{gh,-Ro/r,pr} create --head fix1-parent --title t" \
    "gh {p,x}r create --head fix1-parent --title t" "{g,x}h pr create --head fix1-parent --title t" \
    "g{h..h} pr create --head fix1-parent --title t" "gh p{r..r} create --head fix1-parent --title t" "{g..g}h pr create --head fix1-parent --title t" \
    "gh {p..p}r create --head fix1-parent --title t" \
    "{,}{gh,-R} o/r pr create --head fix1-parent --title t" "gh {,}{pr,-R} o/r create --head fix1-parent --title t" \
    "{{gh,x},y} pr create --head fix1-parent --title t" "gh {{pr,x},y} create --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    # (round 8: a brace sequence expression, `{h..h}`, is not enumerated: a slot word holding one spells the slot word;
    # round 9: so does a word that still holds a brace group after the first expansion -- a sibling or nested group)
    case "$rc:$out" in "2:"*plain*) report "check-pre-pr tests-green alone: a brace alternative, sequence or glob spelling gh or pr blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: brace/glob ($c) (got $rc: $out)" 1 ;; esac
done
for c in "/usr/local/bin/g? pr view 5" "/usr/bin/[g]h pr list" "gh pr list --label {1..3}" "gh pr list --label {a,b}{c,d}"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: a glob spelling gh that runs no create passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# an extglob (`@(create)`) has a top-level paren the lexer refuses: the ordered-words reader then sees gh, pr,
# create in one simple command (an opening paren no longer starts it over), and the gate blocks a command
# it cannot read (fail closed); before round 3 it exited 0
out=$(hookj "gh pr @(create) --head fix1-parent --title t"); rc=$?
case "$rc:$out" in "2:"*"could not be read"*|"2:"*plain*) report "check-pre-pr tests-green alone: an extglob in the subcommand slot blocks" 0 ;; *) report "check-pre-pr tests-green alone: extglob (got $rc: $out)" 1 ;; esac
# LOOP259 round 4: a flag's value gets no excuse. Which word a flag before the subcommand takes as its value
# depends on the flag (none for a boolean -d or --draft, one for -R, its own for a glued -Ro/r), which the hook
# does not know, so the word after a flag may be the subcommand:
# an undecodable word there blocks like any other (before round 4 every one of these exited 0, ungated)
for c in "gh pr -Ro/r {create,} --title t" "gh pr -Ro/r \$'cr\\x65ate' --title t" "gh -Ro/r {pr,create} --title t" "gh -Ro/r p\$()r create --title t" \
    "gh pr -d {create,} --title t" "gh pr --draft \$'cr\\x65ate' --title t" "gh pr -R \"\$r\" {create,} --title t" "gh pr --repo \"\$r\" view 5"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*plain*) report "check-pre-pr tests-green alone: an undecodable word after a flag blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: after a flag ($c) (got $rc: $out)" 1 ;; esac
done
# ...and a plain create behind a glued, spaced or = flag is still counted as the create it is: a flag between
# pr and create is the LOOP228 "words between gh, pr and create" block (put gh's flags after create), never
# a value that swallows the subcommand
# (round 6: a glued value holds its own, so after -Ro/r the next plain word is the subcommand: the lexer reads
# `view create` as view with an argument and counts no create, while the LOOP228 text matcher saw one, so the
# gate blocks it as the phantom it is -- "inside a substitution, heredoc or quoted string" -- rather than as a
# gapped create, which a value reading of -Ro/r would have given ("words between gh, pr and create"))
out=$(hookj "gh pr -Ro/r view create --head fix1-parent"); rc=$?
case "$rc:$out" in "2:"*"inside a substitution, heredoc or quoted string"*) report "check-pre-pr tests-green alone: a glued short flag does not take the next word, so view is the subcommand (phantom block)" 0 ;; *) report "check-pre-pr tests-green alone: -Ro/r view create (got $rc: $out)" 1 ;; esac
for c in "gh pr -Ro/r create --title t" "gh pr -R o/r create --title t" "gh pr --repo=o/r create --title t" "gh pr -dR o/r create --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    # (round 5: a cluster's last letter takes the next word, as pflag reads -dR o/r, so o/r is a value and the
    # create is the gapped create, not a phantom "inside a substitution, heredoc or quoted string")
    case "$rc:$out" in "2:"*"words between gh, pr and create"*) report "check-pre-pr tests-green alone: a plain create behind a flag is counted and blocks as a gapped create ($c)" 0 ;; *) report "check-pre-pr tests-green alone: create behind a flag ($c) (got $rc: $out)" 1 ;; esac
done
# round 4 blocker: each ${ } / $( ) span is dropped on its own when the skeleton is built (a greedy strip read
# `${A}gh${B}` as nothing, and these four exited 0 on an unstamped head)
for c in "\${A}gh\${B} pr create --head fix1-parent --title t" "g\${E}h\${F} pr create --head fix1-parent --title t" \
    "gh p\${E}r\${F} create --head fix1-parent --title t" "gh p\$(true)r\$(true) create --head fix1-parent --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*plain*) report "check-pre-pr tests-green alone: two spliced spans in one slot word block ($c)" 0 ;; *) report "check-pre-pr tests-green alone: two spans ($c) (got $rc: $out)" 1 ;; esac
done
# round 4: over the 64 KB cap nothing reads the slots, so a command that names gh then pr and holds a
# shell-active character blocks unread (before: exit 0), while one with neither still passes
pad=$(printf 'echo %070000d; ' 0)
for c in "gh pr \$'cr\\x65ate' --title t" "gh pr \"\$sub\" 5" "gh pr cr\$()eate --title t"; do
    out=$(hookj "${pad}$c"); rc=$?
    # (either over-cap block: "could spell gh pr's subcommand", or, once the spans are dropped and the active
    # characters deleted so that cr$()eate reads as create, "spells gh pr create")
    case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr tests-green alone: over the cap, gh pr with a shell-active character blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: over the cap ($c) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
for c in "gh pr view 5" "gh pr checks 12 --repo o/r"; do
    out=$(hookj "${pad}$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: over the cap, a plain gh pr command passes ($c)" "0" "$rc"
done
# LOOP262 round 4: over the cap an ANSI-C escape spelling a letter of gh or pr is written as the letter before the
# words are read, so a pager value so spelled blocks unread (it holds $, a shell-active character); an escape that
# spells no gh pr still passes
for c in "PAGER=\$'\\x67h pr create --title t #' git log" "git -c core.pager=\$'\\147h \\u0070r create --title t #' log" "PAGER=\$'\\u67h pr create --title t #' git log"; do
    out=$(hookj "${pad}$c"); rc=$?
    # (round 5, I1: a \u / \U escape takes one to eight digits, which no rewrite covers, so over the cap a $' span
    # holding one blocks unread; `\u67h` exited 0 at 3cd5991)
    case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP262 round 4: over the cap, an escape-spelled gh pr blocks unread ($c)" 0 ;; *) report "check-pre-pr LOOP262 round 4: over the cap, escaped ($c) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
out=$(hookj "${pad}PAGER=\$'less\\t-R' git log"); rc=$?
check_eq "check-pre-pr LOOP262 round 4: over the cap, an ANSI-C value with no gh pr passes" "0" "$rc"
# round 6 (N2): the over-cap \u block wants the \u INSIDE a $'...' span; a \U after the span's closing quote is a
# plain backslash-U (a Windows path) and passes (exit 2 at ea818c2)
out=$(hookj "${pad}IFS=\$'\\n'; echo 'C:\\Users\\me'"); rc=$?
check_eq "check-pre-pr LOOP262 round 6: over the cap, a backslash-U outside the ANSI-C span passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | cut -c1-200)" >&2
# round 5: over the cap a create whose gh or pr is spliced or quote-split is read as gh pr create (the spans
# dropped, the shell-active characters deleted, in a class held in a variable: written inline, its } ended
# the ${ } early and nothing was deleted, so these two exited 0)
for c in "gh p\$()r create --title t" "g\${E}h pr create --title t" "{gh,pr} create --title t" "gh p{r..r} create --title t"; do
    out=$(hookj "${pad}$c"); rc=$?
    case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr tests-green alone: over the cap, a spliced gh pr create blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: over the cap, spliced ($c) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# round 6 (a reviewer's blocker): over the cap the words are read on the text as written AND with the spans
# dropped; round 5 read only the span-dropped copy, so a create inside a $( ), or any create after an unclosed
# `${` or `$(` (which swallowed the rest of the command), exited 0. padq/padp end the pad in a quoted `${` / `$(`.
padq=$(printf "echo '%070000d\${'; " 0); padp=$(printf "echo '%070000d\$('; " 0)
for c in "${padq}g\\h pr create --title t" "${pad}x=\$(g''h pr create --title t)" "${pad}x=\$(gh pr {create,} --title t)" \
    "${padq}gh pr \$'cr\\x65ate'" "${padp}gh pr \$'cr\\x65ate'" "${pad}x=\${y:-\$(gh p'r' create --title t)}"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr tests-green alone: over the cap, a create inside or after a span blocks ($(printf '%s' "$c" | cut -c1-14)...$(printf '%s' "$c" | tail -c 45))" 0 ;; *) report "check-pre-pr tests-green alone: over the cap, span ($(printf '%s' "$c" | tail -c 45)) (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
done
# round 6: the span drop is one awk pass with no cap: 70 spans before gh still read as gh over the cap (round 5
# stopped after 64 and read `${y}gh` as ygh), and 70 spans in a 60 KB command under the cap finish in bounded time
spans=$(printf '${y}%.0s' $(seq 1 70))
out=$(hookj "${pad}${spans}gh pr create --title t"); rc=$?
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr tests-green alone: over the cap, 70 spans before gh still read as gh" 0 ;; *) report "check-pre-pr tests-green alone: 70 spans over the cap (got $rc: $(printf '%s' "$out" | cut -c1-200))" 1 ;; esac
pad60=$(printf 'echo %060000d; ' 0); many=$(printf 'echo ${a}; %.0s' $(seq 1 70))
# measured ~2.4 s on the dev host; bound 8 s
hookcpu "${pad60}${many}gh pr view 5"; t6=$cpu   # LOOP336: CPU seconds (hookcpu), not wall clock
{ [ "$rc" -eq 0 ] && hr_le "$t6" 8; } && report "check-pre-pr tests-green alone: 70 spans in a 60 KB command under the cap pass in bounded time (${t6}s)" 0 \
    || report "check-pre-pr tests-green alone: 70 spans under the cap (rc $rc in ${t6}s: $(printf '%s' "$out" | cut -c1-200))" 1
unset pad padq padp spans pad60 many
# ...and ordinary gh pr commands are untouched: an expansion in an argument or a flag's value, a quoted
# subcommand that is not create, a literal that only mentions create, a quote that is itself the literal
# (gh pr '"'create runs the subcommand "create, which gh refuses: no create)
for c in "gh pr view \"\$n\"" "gh pr list --search 'create'" "gh pr --repo=\"\$r\" view 5" "gh pr view --repo \"\$r\" 5" "gh pr create -R \"\$r\" --title t" "gh pr create --title \"\$t\"" \
    "gh pr 'view' \"\$n\"" "gh pr '\"'create --head fix1-parent" "gh pr checks \$'new' --head fix1-parent" "gh pr checks 12" "gh api repos/o/r/pulls --jq '.[].number'" \
    "gh pr view 5 > out.txt" "gh pr create --label a,b --title t" "gh pr create --title t --body '{a,b} [c] \$x'" "gh pr '{create,}' --title t" "gh pr create --head fix2-child --title t 2>&1 | tee log.txt" \
    "gh pr \$'view' 5" "gh pr \"diff\" 5 --color=never"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: an ordinary gh pr command passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
out=$(hookj "gh pr create \$FLAGS"); rc=$?
case "$rc:$out" in "2:"*"not a literal word"*) report "check-pre-pr tests-green alone: gh pr create \$FLAGS blocks" 0 ;; *) report "check-pre-pr tests-green alone: \$FLAGS (got $rc: $out)" 1 ;; esac
# a cluster ending in B takes the next word as the base, as gh does: -Hfix1-parent is that value, not a
# head, to the lexer. The pre-LOOP208 scan read it as --head fix1-parent, and the gate stays a superset of
# that scan (rework 5), so it blocks as it did before
out=$(hookj "gh pr create -dB -Hfix1-parent --title t"); rc=$?
case "$rc:$out" in "2:"*"names --head 'fix1-parent'"*) report "check-pre-pr tests-green alone: -dB -Hfix1-parent blocks on the old scan's --head (the lexer reads it as the base)" 0 ;; *) report "check-pre-pr tests-green alone: -dB -Hx (got $rc: $out)" 1 ;; esac
# a decoy create the matcher does not count (a mention, or gh's own flags before pr) cannot offset a
# create hidden in $( ): the lexer counts only command-position creates, and blocks on a mention or gap
for c in "echo gh pr create; X=\$(gh pr create --head fix1-parent --title t)" ": gh pr create; URL=\"\$(gh pr create --head fix1-parent)\"" \
    "echo gh pr create; true \"\$(gh pr create -H fix1-parent)\"" "gh -R o/r pr create --title t; true \"\$(gh pr create -H fix1-parent)\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"mentions gh pr create"*|"2:"*"words between gh, pr and create"*|"2:"*"inside a substitution"*) report "check-pre-pr tests-green alone: a decoy does not offset a hidden create ($c)" 0 ;; *) report "check-pre-pr tests-green alone: decoy + hidden create ($c) (got $rc: $out)" 1 ;; esac
done
# LOOP208 rework 3: the hidden create is looked for directly (an A/X word whose raw text has gh pr in it,
# a heredoc body fed to an interpreter), not by tying the lexer's count to the matcher's: each of these
# has one create the lexer sees and the matcher misses, and one the matcher sees and the lexer misses
for c in "X=\$(gh pr create --head fix1-parent --title u) gh pr create --title t" "gh pr \\${nl}create --title t; X=\$(gh pr create --head fix1-parent)" \
    "X=\"a b\" gh pr create --title t; Y=\$(gh pr create --head fix1-parent)" "X+=1 gh pr create --title t; Y=\$(gh pr create --head fix1-parent)"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"inside a substitution"*) report "check-pre-pr tests-green alone: a create hidden in a word blocks, whatever the counts ($(printf '%s' "$c" | tr '\n' '|'))" 0 ;; *) report "check-pre-pr tests-green alone: hidden create ($(printf '%s' "$c" | tr '\n' '|')) (got $rc: $out)" 1 ;; esac
done
out=$(hookj "X=\"a b\" gh pr create --title t; bash <<B${nl}gh pr create --head fix1-parent${nl}B"); rc=$?
case "$rc:$out" in "2:"*"not stripped as data"*) report "check-pre-pr tests-green alone: a heredoc fed to an interpreter that runs gh pr create blocks" 0 ;; *) report "check-pre-pr tests-green alone: interpreter heredoc (got $rc: $out)" 1 ;; esac
# LOOP208 rework 4: a redirection target and an unquoted heredoc body's expansions run too
for c in "gh pr create --title t 2>\"\$(gh pr create --head fix1-parent)\"" "cat <<< \"\$(gh pr create --head fix1-parent)\"; gh pr create --title t" \
    "cat > b.md <<EOF${nl}\$(gh pr create --head fix1-parent --title u)${nl}EOF${nl}gh pr create --body-file b.md --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"inside a substitution"*) report "check-pre-pr tests-green alone: a create in a redirection target or an unquoted heredoc's \$( ) blocks ($(printf '%s' "$c" | tr '\n' '|'))" 0 ;; *) report "check-pre-pr tests-green alone: redirect/heredoc \$( ) ($(printf '%s' "$c" | tr '\n' '|')) (got $rc: $out)" 1 ;; esac
done
for c in "cat > b.md <<'B'${nl}see gh pr create --head x and \$(gh pr create)${nl}B${nl}gh pr create --head fix2-child --body-file b.md" \
    "cat > b.md <<B${nl}see gh pr create --head x${nl}B${nl}gh pr create --head fix2-child --body-file b.md" \
    "gh pr create --title t 2>err.log" "gh pr create --head fix2-child > out.txt"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: a quoted body, a plain mention in an unquoted body, a plain redirection pass ($(printf '%s' "$c" | tr '\n' '|'))" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP208 rework 6: the first --head the pre-LOOP208 rule reads after the leftmost `gh pr create` in the
# text (no separator needed) must name the gated head, exactly as that rule read it
for c in "bash -c 'gh pr create -H fix1-parent'; gh pr create --title t" "sh -c \"gh pr create --head fix1-parent\" && gh pr create --title t" \
    "bash -c 'gh pr create -H fix1-parent' || gh pr create --title t" "echo 'gh pr create -H fix1-parent' && gh pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"names --head 'fix1-parent'"*|"2:"*"handed to a shell"*) report "check-pre-pr tests-green alone: the old rule's leftmost create is read, separator or not ($c)" 0 ;; *) report "check-pre-pr tests-green alone: leftmost old-rule create ($c) (got $rc: $out)" 1 ;; esac
done
# ...and only its FIRST --head, as before: a later --head in prose adds no block
for c in "gh pr create --head fix2-child --title \"docs: --head fix1-parent is ignored\"" "gh pr create --head fix2-child --body \"the gate reads --head foo now\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: a later --head in prose passes, as the old rule read only the first ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# a second create spelled so that neither the lexer nor the hidden-create pattern reads it still blocks:
# its --head is the first one the old rule reads after the real create
for c in "gh pr create --title t 2>\$(g''h pr create -H fix1-parent)" "gh pr create --title t --body \"\$(g''h pr create -H fix1-parent)\"" \
    "gh pr create --title t --body \"\$(\"gh\" pr create -H fix1-parent)\"" "gh pr create --title t --body \"\$(gh -R o/r pr create -H fix1-parent)\"" \
    "gh pr create --title t --body \"\$(gh --repo o/r pr create --head fix1-parent)\""; do
    out=$(hookj "$c"); rc=$?
    # LOOP228: gh -R / --repo inside $( ) is now a hidden create too, so those two block on that, earlier
    case "$rc:$out" in "2:"*"names --head 'fix1-parent'"*|"2:"*"inside a substitution"*) report "check-pre-pr tests-green alone: a --head the old scan reads, inside the create's own words, blocks ($c)" 0 ;; *) report "check-pre-pr tests-green alone: old-scan --head ($c) (got $rc: $out)" 1 ;; esac
done
# prose that says --head <ref> in a title: the old scan gated <ref> too (an unresolvable one blocked), so
# this blocks as it did before; prose naming the head actually gated passes
out=$(hookj "gh pr create --title \"use --head x\""); rc=$?
check_eq "check-pre-pr tests-green alone: --title \"use --head x\" blocks, as the old scan did (x does not resolve)" "2" "$rc"
out=$(hookj "gh pr create --head fix2-child --title \"use --head fix2-child\""); rc=$?
check_eq "check-pre-pr tests-green alone: prose naming the gated head passes" "0" "$rc"
out=$(hookj "gh pr create --head fix2-child --title t --body \"\$(cat <<'B'${nl}Steps:${nl}gh pr create --fill${nl}B${nl})\""); rc=$?
case "$rc:$out" in "2:"*"not stripped as data"*) report "check-pre-pr tests-green alone: a \$(cat <<'B') body line that starts with gh pr create blocks (fail closed)" 0 ;; *) report "check-pre-pr tests-green alone: \$(cat) body line (got $rc: $out)" 1 ;; esac
# ...while text that only mentions it, and an assignment with no gh pr in it, pass on the stamped head
for c in "gh pr create --head fix2-child --title t --body \"\$(cat <<'B'${nl}see gh pr create --head x${nl}B${nl})\"" "git commit -m \"then gh pr create\" && gh pr create --head fix2-child" \
    "X=\$(true) gh pr create --head fix2-child" "GH_TOKEN=x gh pr create --head fix2-child" "cat > notes.md <<B${nl}gh pr create --fill${nl}B${nl}gh pr create --head fix2-child"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: a mention or a plain assignment passes ($(printf '%s' "$c" | tr '\n' '|'))" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# command-position creates the matcher reads (after a separator, assignments, a wrapper, a path) pass on the stamped head
for c in "true && gh pr create --head fix2-child" "env X=1 gh pr create --head fix2-child" "X=1 gh pr create --head fix2-child" "time gh pr create --head fix2-child" \
    "nohup gh pr create --head fix2-child" "/usr/bin/gh pr create --head fix2-child" "git log | cat; gh pr create --head fix2-child" "gh pr create --head fix2-child; gh pr list --search create"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr tests-green alone: a command-position create on the stamped head passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP228 (#395): spellings the matcher used to miss, so that the hook never fired on them. gh takes a create
# flag between pr and create (`gh pr --head x create`) and its own flags before pr (`gh -R o/r pr create`):
# both now reach the lexer, which blocks words between gh, pr and create
for c in "gh pr --head fix1-parent create --title t" "gh pr -H fix1-parent create --title t" "gh pr --head=fix1-parent create --title t" \
    "gh -R o/r pr create --head fix1-parent --title t" "gh --repo o/r pr create --title t" "gh --repo=o/r pr create --head fix2-child" \
    "gh -R o/r pr --head fix1-parent create" "true && gh -R o/r pr create --title t" "/usr/bin/gh --repo o/r pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"words between gh, pr and create"*) report "check-pre-pr LOOP228: flags between gh, pr and create reach the gate and block ($c)" 0 ;; *) report "check-pre-pr LOOP228: gap spelling ($c) (got $rc: $out)" 1 ;; esac
done
# a quoted or escaped assignment, a $( ) assignment with blanks, and env -u NAME / env NAME=val / exec -a NAME
# before gh: the create is in command position, so its --head is gated (an unstamped head blocks). env with an
# option and exec -a are refused by the run-dir resolver (LOOP161: not a provable chain), which also blocks
for c in "X=\"a b\" gh pr create --head fix1-parent --title t" "X='a b' gh pr create --head fix1-parent --title t" \
    "env -u X gh pr create --head fix1-parent --title t" "env NAME=val gh pr create --head fix1-parent" "env -u X NAME=\"a b\" gh pr create -H fix1-parent" \
    "env --unset=X gh pr create -H fix1-parent" "exec -a name gh pr create -H fix1-parent" "X=a\\ b gh pr create -H fix1-parent" \
    "X=\$(echo a b) gh pr create -H fix1-parent" "X=\"\$(echo \"a b\")\" gh pr create -H fix1-parent" "X=\`echo a b\` Y='c d' gh pr create -H fix1-parent"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"no tests-green stamp"*|"2:"*"find the tree gh pr create runs in"*) report "check-pre-pr LOOP228: a create behind a quoted assignment or env/exec option is gated on its --head ($c)" 0 ;; *) report "check-pre-pr LOOP228: prefixed create ($c) (got $rc: $out)" 1 ;; esac
done
# ...and the same shapes on the stamped head pass
for c in "X=\"a b\" gh pr create --head fix2-child --title t" "X='a b' gh pr create --title t" "env NAME=\"a b\" gh pr create -H fix2-child" \
    "X=a\\ b gh pr create -H fix2-child" "X=\"\$(echo \"a b\")\" gh pr create -H fix2-child"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228: a prefixed create on the stamped head passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
for c in "env -u X gh pr create --head fix2-child" "exec -a name gh pr create -H fix2-child"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"find the tree gh pr create runs in"*) report "check-pre-pr LOOP228: env -u / exec -a reach the gate and fail closed on the run dir, stamped head or not ($c)" 0 ;; *) report "check-pre-pr LOOP228: env -u / exec -a ($c) (got $rc: $out)" 1 ;; esac
done
# the decoy pair from the card: the first create sits behind an assignment the old matcher could not read, the
# second hides in $( ): it blocks (the hidden create is looked for directly)
out=$(hookj "X=\"a b\" gh pr create --title t; true \"\$(gh pr create -H fix1-parent)\""); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228: the decoy pair (quoted assignment create; \"\$(gh pr create -H x)\") blocks" 0 ;; *) report "check-pre-pr LOOP228: decoy pair (got $rc: $out)" 1 ;; esac
# gh's own flags before pr inside $( ), alone or after a plain top-level create, and in a heredoc fed to bash
for c in "gh pr create --title t; X=\$(gh -R o/r pr create -H fix1-parent)" "gh pr create --title t; X=\$(gh --repo o/r pr create -H fix1-parent)" \
    "X=\$(gh -R o/r pr create -H fix1-parent)" "X=\"\$(gh --repo=o/r pr --head fix1-parent create)\"" \
    "gh pr create --title t; bash <<B${nl}gh -R o/r pr create -H fix1-parent${nl}B" "bash <<B${nl}gh -R o/r pr create -H fix1-parent${nl}B"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228: gh -R / --repo inside \$( ) or an interpreter heredoc blocks ($(printf '%s' "$c" | tr '\n' '|'))" 0 ;; *) report "check-pre-pr LOOP228: hidden gap create ($(printf '%s' "$c" | tr '\n' '|')) (got $rc: $out)" 1 ;; esac
done
# a quoted or quote-split gh as the command word, a create in a single-quoted string handed to a shell's -c or to
# eval, and a quote-split gh inside $( ): each reaches the gate and blocks (the run dir of a quoted command word
# cannot be proven; a create only inside a string is no command-position create; a hidden create)
for c in "\"gh\" pr create -H fix2-child --title t" "g''h pr create -H fix2-child" "bash -c 'gh pr create -H fix1-parent'" \
    "sh -c 'gh -R o/r pr create'" "bash -lc 'gh pr --head x create'" "eval 'gh pr create -H fix1-parent'" \
    "gh pr create --title t; X=\$(g''h pr create -H fix1-parent)" "gh pr create --title t; X=\"\$(\"gh\" pr create -H fix1-parent)\"" \
    "gh pr create --title t; true \"\$(g''h -R o/r p''r create)\""; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228: a quoted gh, a shell -c / eval string, or a quote-split hidden create blocks ($c)" 0 ;; *) report "check-pre-pr LOOP228: quoted gh / -c string ($c) (got $rc: $out)" 1 ;; esac
done
for c in "bash -c 'echo hi'" "sh -c 'gh pr list --search create'" "\"gh\" pr list --search create" "eval 'echo gh pr create'"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228: a shell -c / eval string or a quoted gh that runs no create passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP228 rework (security B1, I1, I2; correctness I2; spec I1). A string handed to a shell or eval, or piped
# into a shell, that runs a create blocks, also after a plain top-level create (the card's row), behind a
# wrapper (env/command/sudo bash -c), with shell flags before -c, double-quoted, or with keywords inside
for c in "gh pr create --title t; bash -c 'gh pr create -H fix1-parent'" "gh pr create -H fix2-child --title t; bash -c 'gh pr create -H fix1-parent'" \
    "gh pr create --title t && sh -c 'gh pr create -H fix1-parent'" "gh pr create --title t; zsh -c 'gh -R o/r pr create -H fix1-parent'" \
    "gh pr create --title t; bash -c \"gh pr create -H fix1-parent\"" "gh pr create --title t; env bash -c 'gh pr create -H fix1-parent'" \
    "gh pr create --title t; sudo bash -c 'gh pr create -H fix1-parent'" "gh pr create --title t; echo 'gh pr create -H fix1-parent' | sh" \
    "gh pr create --title t | bash -c 'gh pr create -H fix1-parent'" "gh pr create --title t; bash -c 'gh --title pr pr create -H fix1-parent'" \
    "env bash -c 'gh pr create -H fix1-parent'" "command bash -c 'gh pr create -H fix1-parent'" "sudo bash -c 'gh pr create -H fix1-parent'" \
    "X=1 bash -c 'gh pr create -H fix1-parent'" "bash --norc -c 'gh pr create -H fix1-parent'" "bash -o errexit -c 'gh pr create -H fix1-parent'" \
    "/bin/bash -c 'gh pr create -H fix1-parent'" "echo hi | bash -c 'gh pr create -H fix1-parent'" "bash -c 'if true; then gh pr create -H fix1-parent; fi'" \
    "bash -c 'X=\"a b\" gh pr create -H fix1-parent'" "sh -c 'cd /tmp && gh pr create -H fix1-parent'" "bash -c '\"gh\" pr create -H fix1-parent'" \
    "echo 'gh pr create -H fix1-parent' | bash" "bash -c 'gh pr new -H fix1-parent'" "eval 'true' 'gh pr create -H fix1-parent'"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 rework: a shell -c / eval string or a pipe into a shell that runs a create blocks ($c)" 0 ;; *) report "check-pre-pr LOOP228 rework: shell string ($c) (got $rc: $out)" 1 ;; esac
done
# a flag whose value word is pr (`--title pr`): both readings, so a later pr is still the subcommand
for c in "\"gh\" --title pr pr create -H fix1-parent" "g''h -t pr pr create -H fix1-parent" "\"gh\" -t pr pr create --title t"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 rework: a pr value word does not hide the subcommand ($c)" 0 ;; *) report "check-pre-pr LOOP228 rework: pr value word ($c) (got $rc: $out)" 1 ;; esac
done
# a command the lexer cannot read (a top-level subshell, case or function body) that spells a create
for c in "(:); \"gh\" pr create -H fix2-child" "(:); g''h pr create -H fix2-child" "(:); X=\"\$(echo \"a b\")\" gh pr create -H fix2-child" \
    "case a in a) gh pr create -H fix1-parent;; esac" "f() { gh pr create -H fix1-parent; }; f"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"could not be read"*|"2:"*"find the tree gh pr create runs in"*) report "check-pre-pr LOOP228 rework: a command the lexer cannot read that spells a create blocks ($c)" 0 ;; *) report "check-pre-pr LOOP228 rework: unreadable command ($c) (got $rc: $out)" 1 ;; esac
done
# gh pr new (create's alias), keywords, the sudo/nice/timeout/stdbuf wrappers, top-level backquotes, and a
# quoted gh hidden in $( ) as the only create
for c in "gh pr new -H fix1-parent --title t" "if true; then gh pr create -H fix1-parent; fi" "{ gh pr create -H fix1-parent; }" "! gh pr create -H fix1-parent" \
    "for i in 1; do gh pr create -H fix1-parent; done" "while true; do gh pr create -H fix1-parent; break; done" "coproc gh pr create -H fix1-parent" \
    "sudo gh pr create -H fix1-parent" "sudo -u root gh pr create -H fix1-parent" "nice gh pr create -H fix1-parent" "nice -n 5 gh pr create -H fix1-parent" \
    "timeout 60 gh pr create -H fix1-parent" "timeout -s KILL 60 gh pr create -H fix1-parent" "stdbuf -o0 gh pr create -H fix1-parent" \
    "stdbuf -o 0 gh pr create -H fix1-parent" "echo \`gh pr create -H fix1-parent\`" "X=\`gh pr create -H fix1-parent\`" \
    "X=\$(g''h pr create -H fix1-parent)" "X=\"\$(\"gh\" pr create -H fix1-parent)\"" "X=\$(gh pr new -H fix1-parent)" \
    "bash <<< \"gh pr create -H fix1-parent\"" "bash <<B${nl}if true; then gh pr create -H fix1-parent; fi${nl}B"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 rework: gh pr new, a keyword or wrapper, a backquote or a quoted gh in \$( ) reaches the gate and blocks ($(printf '%s' "$c" | tr '\n' '|'))" 0 ;; *) report "check-pre-pr LOOP228 rework: ($(printf '%s' "$c" | tr '\n' '|')) (got $rc: $out)" 1 ;; esac
done
# LOOP228 round 3 (correctness B1): a double-quoted message that mentions a create after an escaped backquote
# or a closed $( ) runs no create: it passes, as on base
for c in "git commit -m \"docs: explain \\\`gh pr create\\\` gating\"" "git commit -m \"Release \$(date +%F): document gh pr create\"" \
    "echo \"built \$(date) then gh pr new\""; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228 round 3: a message mentioning gh pr create after an escaped backquote or a closed \$( ) passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# (correctness I1) a 26 KB command of quoted words is read in bounded time, on the fallback path (it only
# mentions a create) and through the flag reader (it runs one on the stamped head)
pad3=""; n3=0; while [ "$n3" -lt 2000 ]; do pad3="$pad3 'a b' \"c \$d\""; n3=$((n3 + 1)); done
# measured ~0.9 s on the dev host; bound 4 s
hookcpu "echo gh pr create$pad3"; t3=$cpu   # LOOP336: CPU seconds (hookcpu), not wall clock
{ [ "$rc" -eq 0 ] && hr_le "$t3" 4; } && report "check-pre-pr LOOP228 round 3: a 26 KB quoted-word mention passes in bounded time (${t3}s)" 0 \
    || report "check-pre-pr LOOP228 round 3: 26 KB mention took ${t3}s (rc $rc)" 1
# measured ~2.0 s on the dev host; bound 6 s
hookcpu "gh pr create --head fix2-child; echo$pad3"; t3=$cpu   # LOOP336: CPU seconds (hookcpu), not wall clock
{ [ "$rc" -eq 0 ] && hr_le "$t3" 6; } && report "check-pre-pr LOOP228 round 3: a 26 KB quoted-word command with a create is read in bounded time (${t3}s)" 0 \
    || report "check-pre-pr LOOP228 round 3: 26 KB create took ${t3}s (rc $rc: $out)" 1
# a command over 64 KB that may run a create is not read: it blocks (fail closed); one that cannot spell a
# create passes without being read
pad3=""; n3=0; while [ "$n3" -lt 7000 ]; do pad3="$pad3 xxxxxxxxx"; n3=$((n3 + 1)); done
out=$(hookj "gh pr create --head fix2-child --title t; echo$pad3"); rc=$?
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP228 round 3: a create in a command over 64 KB blocks, unread" 0 ;; *) report "check-pre-pr LOOP228 round 3: 64 KB cap (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
out=$(hookj "echo 'see gh pr create'$pad3"); rc=$?
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP228 round 3: a mention in a command over 64 KB blocks too (fail closed)" 0 ;; *) report "check-pre-pr LOOP228 round 3: 64 KB mention (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
out=$(hookj "echo$pad3"); rc=$?
check_eq "check-pre-pr LOOP228 round 3: a command over 64 KB that cannot spell a create passes" "0" "$rc"
# LOOP228 round 4 (correctness B1): prose that merely holds the letters (high, project, new) is no create, so a
# 70 KB data heredoc or printf of it passes unread, as on base; the cap blocks only text that spells one
pad4=""; n4=0; while [ "$n4" -lt 1500 ]; do pad4="$pad4 The project has a high priority and new tests."; n4=$((n4 + 1)); done
out=$(hookj "cat > notes.md <<'EOF'${nl}${pad4}${nl}EOF"); rc=$?
check_eq "check-pre-pr LOOP228 round 4: a 70 KB data heredoc of prose (high, project, new) passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | head -c 200)" >&2
pad4=""; n4=0; while [ "$n4" -lt 3500 ]; do pad4="$pad4 right project renew"; n4=$((n4 + 1)); done
out=$(hookj "printf '%s\\n' \"$pad4\" > data.txt"); rc=$?
check_eq "check-pre-pr LOOP228 round 4: a 70 KB printf of prose (right, project, renew) passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $(printf '%s' "$out" | head -c 200)" >&2
# ...and the block names what it saw: the text spells gh pr create
out=$(hookj "echo 'see gh pr create'$pad3"); rc=$?
case "$rc:$out" in "2:"*"over 64 KB) and spells gh pr create"*) report "check-pre-pr LOOP228 round 4: the cap's block says the text spells gh pr create" 0 ;; *) report "check-pre-pr LOOP228 round 4: cap message (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
# LOOP228 round 5 (security B1): over the cap the trigger does not depend on the gap's shape. A quoted value
# with blanks between pr and create (one the one-value gap cannot read) still blocks, unread
out=$(hookj "gh pr --title \"a b c\" create --body \"$pad4\""); rc=$?
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP228 round 5: over 64 KB, gh pr --title \"a b c\" create blocks, unread" 0 ;; *) report "check-pre-pr LOOP228 round 5: over-cap gap value with blanks (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
# (correctness I1) the same shape with a create after it and padding, and its unpadded control, both block
out=$(hookj "gh pr --title \"fix the bug\" create -H fix1-parent; echo$pad3"); rc=$?
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP228 round 5: padded gh pr --title \"fix the bug\" create blocks over 64 KB" 0 ;; *) report "check-pre-pr LOOP228 round 5: padded quoted gap (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
out=$(hookj "gh pr --title \"fix the bug\" create -H fix1-parent"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 5: the unpadded control gh pr --title \"fix the bug\" create blocks" 0 ;; *) report "check-pre-pr LOOP228 round 5: unpadded control (got $rc: $out)" 1 ;; esac
# (security N4) below the cap, a shell -c string whose create has a blank-containing gap value is read by the
# lexer, not the one-value gap: it blocks next to a plain create
out=$(hookj "gh pr create --title t; bash -c 'gh pr --title \"a b\" create -H fix1-parent'"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 5: a -c string with a quoted gap value runs a create and blocks" 0 ;; *) report "check-pre-pr LOOP228 round 5: -c string gap value (got $rc: $out)" 1 ;; esac
# LOOP228 round 6 (security I1): over the cap a word split by a backslash-newline is joined where bash and the
# lexer join it, so the create still blocks unread
out=$(hookj "gh pr cre\\${nl}ate -H fix1-parent; echo$pad3"); rc=$?
case "$rc:$out" in "2:"*"over 64 KB"*) report "check-pre-pr LOOP228 round 6: over 64 KB, a create split by a backslash-newline blocks" 0 ;; *) report "check-pre-pr LOOP228 round 6: backslash-newline split over the cap (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
# ...and the unpadded control: below the cap the lexer joins it and gates the create on its --head
out=$(hookj "gh pr cre\\${nl}ate -H fix1-parent"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 6: the unpadded control, a create split by a backslash-newline, is gated" 0 ;; *) report "check-pre-pr LOOP228 round 6: unpadded backslash-newline control (got $rc: $out)" 1 ;; esac
# (security I2) the ordered-words reader failing is an error, never "no words": over the cap and on a command
# the lexer cannot read, it blocks. A stub awk in this test's own temp dir fails only that reader's program
# (every other awk call is passed to the real one)
real_awk=$(command -v awk)
mkdir -p "$tmp/awkfail"
printf '#!/bin/sh\ncase "$*" in *devloop-words-in-order*) exit 2 ;; esac\nexec "%s" "$@"\n' "$real_awk" > "$tmp/awkfail/awk"
chmod +x "$tmp/awkfail/awk"
for c in "echo 'see gh pr create'$pad3" "(:); \"gh\" pr create -H fix2-child"; do
    out=$(PATH="$tmp/awkfail:$PATH" hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*"read the command's words"*) report "check-pre-pr LOOP228 round 6: an ordered-words reader failure blocks ($(printf '%s' "$c" | head -c 40))" 0 ;; *) report "check-pre-pr LOOP228 round 6: reader failure ($(printf '%s' "$c" | head -c 40)) (got $rc: $(printf '%s' "$out" | head -c 200))" 1 ;; esac
done
# (spec I1) a shell -c string alone, no top-level create, whose create has a quoted gap value with a blank:
# only the lexer reading of the string (_cpp_str_runs_create) sees it
out=$(hookj "bash -c 'gh pr --title \"a b\" create -H fix1-parent'"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 6: bash -c 'gh pr --title \"a b\" create ...' alone blocks" 0 ;; *) report "check-pre-pr LOOP228 round 6: -c string alone with a quoted gap (got $rc: $out)" 1 ;; esac
# ...the matcher's gap reads `"a` as a flag-like word with `b"` as its value, so that row fits it by chance;
# a three-word value does not, and only the lexer reading of the string sees the create
out=$(hookj "bash -c 'gh pr --title \"a b c\" create -H fix1-parent'"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 6: bash -c 'gh pr --title \"a b c\" create ...' alone blocks" 0 ;; *) report "check-pre-pr LOOP228 round 6: -c string alone with a three-word gap (got $rc: $out)" 1 ;; esac
# (correctness B1) a command the lexer cannot read is read for the three words inside one simple command only:
# ordinary subshells, functions and case bodies that use gh pr view and say new elsewhere pass, as on base
for c in "(cd sub && gh pr view 5); mkdir new" "( gh pr checks 5 --watch ) && echo new build" "f() { gh pr view \"\$1\"; }; f 5; echo new" \
    "case x in x) gh pr status ;; esac; ls new" "(cd ../repo && gh pr view 12 --json title) && gh issue create --title x"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228 round 6: an unreadable command with gh pr in one place and the verb in another passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
out=$(hookj "(:); gh pr --title \"a b\" create -H fix1-parent"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 6: the control, an unreadable command whose create has a quoted gap value, blocks" 0 ;; *) report "check-pre-pr LOOP228 round 6: unreadable control (got $rc: $out)" 1 ;; esac
# (correctness I1) a quoted word that spells the letters is held, not read, unless a shell word makes it code:
# 6000 of them (under the cap) are read in bounded time
pad6=""; n6=0; while [ "$n6" -lt 6000 ]; do pad6="$pad6 'ghprnew'"; n6=$((n6 + 1)); done
# measured ~2.6 s on the dev host; bound 8 s
hookcpu "echo$pad6"; t6=$cpu   # LOOP336: CPU seconds (hookcpu), not wall clock
{ [ "$rc" -eq 0 ] && hr_le "$t6" 8; } && report "check-pre-pr LOOP228 round 6: 6000 quoted 'ghprnew' words pass in bounded time (${t6}s)" 0 \
    || report "check-pre-pr LOOP228 round 6: 6000 'ghprnew' words took ${t6}s (rc $rc)" 1
# LOOP228 round 7 (correctness I1): in a command the lexer cannot read, a ; & | ( ) inside quotes is text, not a
# separator, so it does not split the simple command the three words sit in
for c in "(cd x && gh pr --title \"fix the (LOOP1) bug\" create -H fix1-parent)" "(gh pr --title \"fix; the bug\" create -H fix1-parent)"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 7: a quoted separator does not split the create in an unreadable command ($c)" 0 ;; *) report "check-pre-pr LOOP228 round 7: quoted separator ($c) (got $rc: $out)" 1 ;; esac
done
# (correctness I2) strings held for a pipe into a shell are read cheaply: 6000 quoted 'ghprnew' words then | sh
# finish in bounded time; strings piped into a shell that do run a create still block
# measured ~2.6 s on the dev host; bound 8 s
hookcpu "echo$pad6 | sh"; t7=$cpu   # LOOP336: CPU seconds (hookcpu), not wall clock
{ [ "$rc" -eq 0 ] && hr_le "$t7" 8; } && report "check-pre-pr LOOP228 round 7: 6000 quoted 'ghprnew' words piped into sh pass in bounded time (${t7}s)" 0 \
    || report "check-pre-pr LOOP228 round 7: 6000 'ghprnew' words | sh took ${t7}s (rc $rc)" 1
for c in "echo 'gh pr create -H fix1-parent' | sh" "echo 'gh pr create -H fix1-parent' | tee f | sh" "echo 'gh pr create -H fix1-parent' |& bash" \
    "printf '%s\\0' 'gh pr create -H fix1-parent' | xargs -0 sh -c"; do
    out=$(hookj "$c"); rc=$?
    case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 7: a held string piped into a shell still blocks ($c)" 0 ;; *) report "check-pre-pr LOOP228 round 7: held string into a shell ($c) (got $rc: $out)" 1 ;; esac
done
# ...and the lexer is forked for at most 64 such strings: past that a string counts as a create (fail closed)
# (each says new, so it passes the entry filter and has to be read)
pad7=""; n7=0; while [ "$n7" -lt 70 ]; do pad7="$pad7 'gh pr view $n7 new'"; n7=$((n7 + 1)); done
out=$(hookj "echo$pad7 | sh"); rc=$?
case "$rc:$out" in "2:"*) report "check-pre-pr LOOP228 round 7: more than 64 gh pr strings piped into a shell block (fork cap, fail closed)" 0 ;; *) report "check-pre-pr LOOP228 round 7: fork cap (got $rc: $out)" 1 ;; esac
case "$rc:$out" in "2:"*"more than 64 strings to read, so its head cannot be told. Write"*) report "check-pre-pr LOOP248: the piped fork-cap block names the cap" 0 ;; *) report "check-pre-pr LOOP248: piped cap message (got $rc: $out)" 1 ;; esac
pad7b=""; n7=0; while [ "$n7" -lt 70 ]; do pad7b="$pad7b; bash -c 'gh pr view $n7 new'"; n7=$((n7 + 1)); done
out=$(hookj "true$pad7b"); rc=$?
case "$rc:$out" in "2:"*"more than 64 strings to read, so its head cannot be told. Write"*) report "check-pre-pr LOOP248: 70 bash -c strings block, naming the cap" 0 ;; *) report "check-pre-pr LOOP248: bash -c cap (got $rc: $out)" 1 ;; esac
out=$(hookj "echo 'gh pr create -H fix1-parent' | sh"); rc=$?
case "$rc:$out" in "2:"*"more than 64 strings"*) report "check-pre-pr LOOP248: one real piped create must not name the cap ($out)" 1 ;; "2:"*"piped into a shell"*) report "check-pre-pr LOOP248: one real piped create says piped into a shell" 0 ;; *) report "check-pre-pr LOOP248: real piped create (got $rc: $out)" 1 ;; esac
pad7=""; n7=0; while [ "$n7" -lt 60 ]; do pad7="$pad7 'gh pr view $n7 new'"; n7=$((n7 + 1)); done
out=$(hookj "echo$pad7 | sh"); rc=$?
check_eq "check-pre-pr LOOP228 round 7: 60 gh pr view strings piped into a shell (under the fork cap) pass" "0" "$rc"
# the sudo/nice/timeout/stdbuf wrappers are command position to the lexer too: on the stamped head they pass
for c in "nice gh pr create -H fix2-child" "nice -n 5 gh pr create -H fix2-child" "timeout 60 gh pr create -H fix2-child" "timeout -s KILL 60 gh pr create -H fix2-child" \
    "sudo -u root gh pr create -H fix2-child" "stdbuf -o 0 gh pr create -H fix2-child"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228 rework: a wrapped create on the stamped head passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# ...while gh pr new on the stamped head is gated like create and passes, and a here-string or a string that is
# only read as data passes (spec I1: a literal quoted here-string read by a data command runs nothing)
for c in "gh pr new -H fix2-child --title t" "grep x <<< \"see gh pr view\"; gh pr create --head fix2-child" "cat <<< 'see gh pr view'; gh pr create --head fix2-child" \
    "echo 'gh pr create -H x' > notes.txt" "git commit -m 'see gh pr create -H x'" "echo \"gh pr new\" | grep new" "grep -n 'gh pr new' docs/x.md"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228 rework: gh pr new on the stamped head, or text only read as data, passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# -H=x / -B=x: gh reads the value after the =, not "=x"
out=$(hookj "gh pr create -H=fix2-child --title t"); rc=$?
check_eq "check-pre-pr LOOP228: -H=<stamped head> is read as that head and passes" "0" "$rc"
[ "$rc" -eq 0 ] || echo "  out: $out" >&2
out=$(hookj "gh pr create -H=fix1-parent --title t"); rc=$?
case "$rc:$out" in "2:"*"no tests-green stamp"*) report "check-pre-pr LOOP228: -H=<unstamped> is gated on that head (not on '=x')" 0 ;; *) report "check-pre-pr LOOP228: -H=x (got $rc: $out)" 1 ;; esac
# mentions and other subcommands stay free: a gap spelling only counts when create follows
for c in "echo gh -R o/r pr create" "git commit -m \"use gh -R o/r pr create\"" "gh -R o/r pr list --search create" "gh pr -R o/r list --search create" \
    "gh pr list --search create" "gh -R o/r pr view 5 --json title"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP228: a mention or another subcommand passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# with no leg armed (observe/advisory: prRequires []), the widened shapes pass, as before LOOP208
printf '{"enabled": true, "kanban": {"source": "files"}, "cardPrefixes": ["FIX"], "gate": {"prRequires": []}}' > .claude/maxine-agents.json
for c in "gh pr create --title t \$X" "gh pr create --title t && gh pr create --head fix1-parent" "gh pr create --head fix2-child --head fix1-parent --title t" "gh pr create -fH main"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr prRequires []: an unarmed gate passes the widened shape as before ($c)" "0" "$rc"
done
out=$(hookj "gh pr create --head no-such-branch --title t"); rc=$?
case "$rc:$out" in "2:"*"does not resolve locally"*) report "check-pre-pr prRequires []: a literal unresolvable --head still blocks, as before" 0 ;; *) report "check-pre-pr prRequires []: unresolvable --head (got $rc: $out)" 1 ;; esac
rm -f ".claude/.pr-checks/sha-$C-tests-green.json"
cp "$tmp/cfg.json" .claude/maxine-agents.json
# review-clean armed: a value that merely holds the letter (-tBmain, -tHotfix: titles) is not a cluster
for c in "gh pr create --base fix1-parent -tBmain --body b" "gh pr create --base fix1-parent -tHotfix --body b"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr review-clean: a title holding B or H is not a clustered flag ($c)" "0" "$rc"
done
for c in "gh pr create --base fix1-parent --title t; gh pr create --title u" "gh pr create --title u && gh pr create --base fix1-parent --title t" "gh pr create --base fix1-parent --title t | cat; X=1 gh pr create --title u" \
    "gh pr create --base fix1-parent --title t; env gh pr create --title u" "gh pr create --base fix1-parent --title t; nohup gh pr create --title u" \
    "gh pr create --base fix1-parent --title t; time gh pr create --title u" "gh pr create --base fix1-parent --title t; gh -R o/r pr create --title u"; do
    out=$(hook "$c"); rc=$?
    case "$rc:$out" in "2:"*"runs gh pr create 2 times"*) report "check-pre-pr: two gh pr create in one command block ($c)" 0 ;; *) report "check-pre-pr: two creates ($c) (got $rc: $out)" 1 ;; esac
done
out=$(hook "gh pr create --title t \$X --body b"); rc=$?
case "$rc:$out" in "2:"*"not a literal word"*) report "check-pre-pr: a non-literal word in flag position blocks" 0 ;; *) report "check-pre-pr: non-literal flag word (got $rc: $out)" 1 ;; esac
out=$(hook "gh pr create --base ../x --title t --body b"); rc=$?
case "$rc:$out" in "2:"*"not a plain branch name"*) report "check-pre-pr: a --base that is not a plain branch name blocks" 0 ;; *) report "check-pre-pr: bad --base (got $rc: $out)" 1 ;; esac

# 5. LOOP210: the REST legs and their failure paths ---------------------------------------
# (the log is reset per case; the stub counts pulls calls in it for FAKE_GH_FAILCALL)
git checkout -q fix2-child 2>/dev/null || true
notice_off() { printf 'base main\nnotice could not list the open PRs for %s: no stacking' "$1"; }
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_FAILPAGE=1 FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "REST: a failed pulls page on the card's own lookup falls back (no stacking)" "0:$(notice_off FIX2)" "$rc:$out"
out=$(FAKE_GH_TRUNCATE=1 FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "REST: a truncated page (end marker lost) is a failed lookup, not an empty list" "0:$(notice_off FIX2)" "$rc:$out"
out=$(FAKE_GH_BADHEADER=1 FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "REST: a non-JSON answer is a failed lookup" "0:$(notice_off FIX2)" "$rc:$out"
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_FAILCALL=2 FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "REST: the own lookup passes but the parent lookup fails: no stacking, named for the parent" "0:base main${nl}notice could not list the open PRs for parent FIX1: no stacking" "$rc:$out"
# 250 unrelated open PRs, the parent among them on page 2 (explicit pages, never --paginate)
jq -n -c '[range(100; 350) | {number: ., title: ("noise \(.)"), body: null, state: "open", merged_at: null, user: {login: "x"}, head: {ref: ("n\(.)"), sha: "a", user: {login: "o"}, repo: {full_name: "o/r"}}, base: {ref: "main", sha: "d", repo: {full_name: "o/r"}}, created_at: "2026-10-01T00:00:00Z", updated_at: "2026-10-01T00:00:00Z"}]' > "$tmp/noise.json"
{ jq -c '.[0:120][]' "$tmp/noise.json"; mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open; jq -c '.[120:][]' "$tmp/noise.json"; } | jq -s . > "$tmp/prs-many.json"
: > "$FAKE_GH_LOG"
out=$(FAKE_GH_PULLS="$tmp/prs-many.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "REST: the parent on the second page of 251 open PRs is found" "0:base fix1-parent${nl}parent FIX1 11" "$rc:$out"
grep -q 'page=2 ' "$FAKE_GH_LOG" && grep -q 'page=3 ' "$FAKE_GH_LOG" && ! grep -q -e '--paginate' "$FAKE_GH_LOG"; report "REST: explicit page=2 and page=3 were requested, never --paginate" $?
out=$(MAXINE_AGENTS_PR_MAXPAGES=1 FAKE_GH_PULLS="$tmp/prs-many.json" "$sp" plan FIX2 2>&1); rc=$?
check_eq "REST: the page cap is strict: a list cut at the cap is a failed lookup, not a shorter list" "0:$(notice_off FIX2)" "$rc:$out"
# measured ~1.2 s idle and ~1.6 s under parallel load on the dev host (the fake gh sleeps 10 s per
# call, the timeout is 1 s and kills its process group, sleep included); bound 6 s, far under the 10 s an
# unbounded call would take (LOOP320)
t0=$(hr_now)
out=$(FAKE_GH_SLEEP=10 STACK_PR_TIMEOUT=1 FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 2>&1); rc=$?
took=$(hr_dt "$t0" "$(hr_now)")
{ [ "$rc" -eq 0 ] && [ "$out" = "$(notice_off FIX2)" ] && hr_le "$took" 6; }; report "REST: STACK_PR_TIMEOUT bounds the read (rc $rc, ${took}s)" $?
# no GraphQL, no search endpoint, no --paginate anywhere in the plan/link calls
: > "$FAKE_GH_LOG"
FAKE_GH_PULLS="$tmp/prs-one.json" "$sp" plan FIX2 >/dev/null 2>&1
FAKE_GH_PULLS="$tmp/prs-own.json" "$sp" plan FIX2 >/dev/null 2>&1
"$sp" link 20 11 >/dev/null 2>&1
{ ! grep -q '^pr ' "$FAKE_GH_LOG" && ! grep -q 'search/' "$FAKE_GH_LOG" && ! grep -q -e '--paginate' "$FAKE_GH_LOG"; }; report "REST: plan and link made no gh pr call, no search/ call and no --paginate" $?

# check-pre-pr's open-parent read (LOOP203 under LOOP210): exactly one open non-fork PR whose head is the parent
hook_base() { hook "gh pr create --base fix1-parent --title t --body b"; }
export FAKE_GH_PULLS="$tmp/head-one.json"
: > "$FAKE_GH_LOG"
out=$(hook_base); rc=$?
check_eq "check-pre-pr REST: one open parent PR passes" "0" "$rc"
# LOOP201: a REST create naming the open parent as its base= is not a stacked create: the command holds no word
# create, so the LOOP203 rule checks the stamp against the default branch, which refuses the child's stamp
out=$(hookj "gh api repos/o/r/pulls -f head=fix2-child -f base=fix1-parent -f title=t"); rc=$?
case "$rc:$out" in "2:"*"not read as a stacked create"*"fork moved"*) report "check-pre-pr LOOP201: a REST create with base=<parent> is checked against the default branch" 0 ;; *) report "check-pre-pr LOOP201: REST base=<parent> (got $rc: $out)" 1 ;; esac
# fix round 1, B2: the word create once in a title does not make a REST create stacked, and a repeated base= (gh
# sends the last) blocks -- at 7d6d60b both were checked against the parent and passed
out=$(hookj "gh api repos/o/r/pulls -f head=fix2-child -f base=fix1-parent -f 'title=create x'"); rc=$?
case "$rc:$out" in "2:"*"not read as a stacked create"*"fork moved"*) report "check-pre-pr LOOP201 round 1 (B2): a REST create whose title says create is still checked against the default branch" 0 ;; *) report "check-pre-pr LOOP201 round 1: REST create-in-title (got $rc: $out)" 1 ;; esac
out=$(hookj "gh api repos/o/r/pulls -f head=fix2-child -f base=fix1-parent -f 'title=create (x)' -f base=main"); rc=$?
case "$rc:$out" in "2:"*"base field is given 2 times"*) report "check-pre-pr LOOP201 round 1 (B2): a repeated base= blocks" 0 ;; *) report "check-pre-pr LOOP201 round 1: repeated base= (got $rc: $out)" 1 ;; esac
# fix round 1, I1: a GET whose -X GET / --method GET follows a quoted --jq holding `|` is no create (at 7d6d60b the
# cut at the `|` read it as a POST and refused it on the review leg)
for c in "gh api repos/o/r/pulls -f state=open --jq '.[] | .number' -X GET" "gh api repos/o/r/pulls -f state=open --jq '.[] | .number' --method GET" \
    "gh api repos/o/r/pulls -F per_page=5 -q '.[] | .title' -XGET"; do
    out=$(hookj "$c"); rc=$?
    check_eq "check-pre-pr LOOP201 round 1 (I1): a GET after a quoted --jq with a pipe passes ($c)" "0" "$rc"
    [ "$rc" -eq 0 ] || echo "  out: $out" >&2
done
# LOOP228: -B=x is read as the base x, as gh does (it was "=x", not a plain branch name)
out=$(hook "gh pr create -B=fix1-parent --title t --body b"); rc=$?
check_eq "check-pre-pr LOOP228: -B=<parent> is read as that base and passes like --base <parent>" "0" "$rc"
grep -q 'repos/o/r/pulls?state=open&per_page=100&head=o%3Afix1-parent&page=1' "$FAKE_GH_LOG"; report "check-pre-pr REST: the read is repos/o/r/pulls?state=open&head=o:fix1-parent, one explicit page" $?
{ ! grep -q '^pr ' "$FAKE_GH_LOG"; }; report "check-pre-pr REST: no gh pr call (GraphQL)" $?
out=$(FAKE_GH_FAILPAGE=1 hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: a failed read counts no parent (fails closed)" 0 ;; *) report "check-pre-pr REST: failed read (got $rc: $out)" 1 ;; esac
out=$(FAKE_GH_TRUNCATE=1 hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: a truncated page counts no parent (fails closed)" 0 ;; *) report "check-pre-pr REST: truncated read (got $rc: $out)" 1 ;; esac
out=$(FAKE_GH_BADHEADER=1 hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: a non-JSON answer counts no parent (fails closed)" 0 ;; *) report "check-pre-pr REST: bad answer (got $rc: $out)" 1 ;; esac
{ mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open; mk_rest_pr 15 "FIX1: again" fix1-parent main loopbot open; } | jq -s . > "$tmp/head-two.json"
out=$(FAKE_GH_PULLS="$tmp/head-two.json" hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: two open PRs for the head are not a single parent" 0 ;; *) report "check-pre-pr REST: two heads (got $rc: $out)" 1 ;; esac
mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot open fork | jq -c '.head.user.login = "o"' | jq -s . > "$tmp/head-forkquirk.json"
out=$(FAKE_GH_PULLS="$tmp/head-forkquirk.json" hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: a PR whose head repo is another repository is never the parent (even if the head filter let it through)" 0 ;; *) report "check-pre-pr REST: fork head (got $rc: $out)" 1 ;; esac
mk_rest_pr 11 "FIX1: parent" fix1-parent main loopbot closed | jq -s . > "$tmp/head-closed.json"
out=$(FAKE_GH_PULLS="$tmp/head-closed.json" hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: a closed PR is not an open parent" 0 ;; *) report "check-pre-pr REST: closed (got $rc: $out)" 1 ;; esac
mk_rest_pr 11 "FIX1: parent" fix1-parent2 main loopbot open | jq -s . > "$tmp/head-other.json"
out=$(FAKE_GH_PULLS="$tmp/head-other.json" hook_base); rc=$?
case "$rc:$out" in "2:"*"no single open PR"*) report "check-pre-pr REST: an open PR for another branch is not the parent" 0 ;; *) report "check-pre-pr REST: other head (got $rc: $out)" 1 ;; esac

if [ "$fail" -eq 0 ]; then
    echo "check-stack-pr: ok"
    exit 0
fi
echo "check-stack-pr: $fail check(s) FAILED" >&2
exit 1
