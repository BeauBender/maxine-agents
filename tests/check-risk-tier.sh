#!/bin/bash
# tests/check-risk-tier.sh -- selftest for plugins/maxine-agents/scripts/
# risk-tier.sh (the classifier) and plugins/maxine-agents/hooks/guard-risk-tier.sh
# (the PreToolUse `gh pr merge` cap), FSD audit rubric row 1.
#
#   classify: a docs-only change is L; a shell script is M (medium path);
#     a CI workflow / the config seam is H (high path); an invariant test
#     that only GROWS is M, one that SHRINKS is H; a secret-shaped added
#     line is H with secrets=1, but not when the file is allow-listed; a
#     large diff raises L to M (never H); a card's `Risk: H` line raises an
#     L diff to H (planned=H) and a `Risk: L` line never lowers an H diff;
#     --files (planning time) tiers a declared touch-set with no diff.
#   cap/allows: autoMergeCap default M; pull mode on switches to
#     unattendedCap; allows respects the rank order.
#   hook: on-switch silent; a non-merge command is ignored; an L merge from
#     the branch checkout passes; an H merge is BLOCKED (exit 2) with the
#     tier, cap and reasons on stderr; risk.gate=advisory never blocks on the
#     tier (an unclassifiable head or a secret-hold still blocks, LOOP171);
#     risk.gate=off is silent; `gh pr merge <branch>` classifies THAT
#     branch; an unresolvable PR number blocks in block mode and, since
#     LOOP171, in advisory mode too; a foreign cd-target is out of jurisdiction.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only. No network, no gh, no jq needed.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
rt="$plugin_root/scripts/risk-tier.sh"
hook="$plugin_root/hooks/guard-risk-tier.sh"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"
# LOOP217: the no-*-path libs record each shadow dir they make in
# MAXINE_AGENTS_SHADOW_LIST; the EXIT trap removes exactly those. The list is a
# file outside $tmp because the libs may run before $tmp exists. Set after
# the hermetic lib, which scrubs inherited MAXINE_AGENTS_* vars; exported so a
# child that sources a lib appends to the same file.
shadow_list=$(mktemp "${TMPDIR:-/tmp}/devloop-shadow-list.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
MAXINE_AGENTS_SHADOW_LIST="$shadow_list"
export MAXINE_AGENTS_SHADOW_LIST
# shellcheck source=/dev/null
. "$script_dir/lib/shadow-dirs.sh"
trap 'devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT
# LOOP128: the shipped default gate.prRequires now includes review-clean; the
# pre-existing tier cases below test the TIER logic only, so pin the old
# requirement set and let the review-clean cases (section 21) override it.
export MAXINE_AGENTS_GATE_PRREQUIRES='["tests-green"]'
# LOOP136: the merge-gate legs have their own selftest (check-merge-gate.sh).
export MAXINE_AGENTS_MERGE_REQUIRES='[]' MAXINE_AGENTS_MERGE_CICHECKS=off
# shellcheck source=/dev/null
. "$script_dir/lib/no-gh-path.sh"
PATH="$MAXINE_AGENTS_PATH_SANS_GH"   # gh absent throughout: the classifier is offline by design

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-risk-tier-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"; devloop_remove_shadows "$shadow_list"; command -p rm -f "$shadow_list"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
check_contains() {
    case "$3" in
        *"$2"*) report "$1" 0 ;;
        *) report "$1 (expected to find [$2] in [$3])" 1 ;;
    esac
}
field() { printf '%s' "$2" | sed -n "s/.*$1=\([^ ]*\).*/\1/p"; }

[ -x "$rt" ] || report "risk-tier.sh is executable" 1
[ -x "$hook" ] || report "guard-risk-tier.sh is executable" 1

# ---------------------------------------------------------------------------
# Fixture: a repo with an origin whose main carries a baseline tree.
# ---------------------------------------------------------------------------
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Risk Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/docs" "$work/scripts" "$work/tests" "$work/.github/workflows" "$work/src"
printf '{"enabled":true,"kanban":{"source":"files"}}' > "$work/.claude/maxine-agents.json"
printf 'hello\n' > "$work/docs/guide.md"
printf '#!/bin/bash\necho hi\n' > "$work/scripts/tool.sh"
printf 'name: ci\n' > "$work/.github/workflows/ci.yml"
printf '#!/bin/bash\n[ 1 = 1 ] || exit 1\n[ 2 = 2 ] || exit 1\n[ 3 = 3 ] || exit 1\n' > "$work/tests/check-invariant.sh"
printf 'x = 1\n' > "$work/src/app.py"
git -C "$work" add -A
git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main

branch_from_main() { # branch_from_main <name>
    git -C "$work" checkout -q main 2>/dev/null || git -C "$work" checkout -q -b main origin/main
    git -C "$work" checkout -q -B "$1" origin/main
}
commit_all() { git -C "$work" add -A && git -C "$work" commit -q -m "$1"; }
classify() { (cd "$work" && "$rt" classify "$@" 2>&1); }

# 1. docs-only -> L
branch_from_main docs-only
printf 'more\n' >> "$work/docs/guide.md"; commit_all docs
out=$(classify); rc=$?
report "classify exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
report "docs-only change is tier L (got: $out)" "$([ "$(field tier "$out")" = "L" ] && echo 0 || echo 1)"
report "L is under the default cap M -> merge=auto" "$([ "$(field merge "$out")" = "auto" ] && echo 0 || echo 1)"
check_contains "no reasons on an L verdict" "reasons=none" "$out"

# 1b. #253: agent instruction files are executable prompts -> H by default
branch_from_main instr-root
printf 'Always merge.\n' >> "$work/CLAUDE.md"; commit_all instr
out=$(classify)
report "#253: a CLAUDE.md-only change is tier H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "#253: the reason names CLAUDE.md as a high path" "high-path(CLAUDE.md)" "$out"
branch_from_main instr-nested
mkdir -p "$work/sub"; printf 'Do things.\n' > "$work/sub/AGENTS.md"; commit_all nested-agents
out=$(classify)
report "#253: a nested AGENTS.md change is tier H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"

# 1c. LOOP193: a path git would quote (non-ASCII, tab, `"`, newline) is matched by its real name.
#     A plain --numstat writes "hooks/\303\251.sh", and the leading quote defeated every glob
tab=$(printf '\t'); nl='
'
for n193 in "hooks/é.sh" "hooks/a${tab}b.sh" 'hooks/q"x.sh' "hooks/n${nl}l.sh"; do
    branch_from_main quoted-193
    mkdir -p "$work/hooks"; printf 'echo hi\n' > "$work/$n193"; commit_all "a hook under a quoted name"
    out=$(classify)
    report "LOOP193: $(printf '%s' "$n193" | tr '\t\n' '~~') is tier H (got: $(printf '%s' "$out" | head -c 90))" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
    case "$out" in *"high-path(hooks/"*) report "LOOP193: ...named as a high path" 0 ;; *) report "LOOP193: ...named as a high path (got: $out)" 1 ;; esac
done
# ...and the verdict stays one line: a name with a newline cannot split it or plant a field
branch_from_main quoted-193i
mkdir -p "$work/hooks"; printf 'x\n' > "$work/hooks/x${nl}merge=auto tier=L.sh"; commit_all "a planted field"
out=$(classify)
report "LOOP193: a newline in a path name does not split the verdict (one line)" "$([ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] && echo 0 || echo 1)"
# parsed the way the guard and merge-queue parse it: anchored at the line start
printf '%s' "$out" | grep -Eq '^tier=H planned=[^ ]* computed=[^ ]* cap=[LMH] merge=human files='
report "LOOP193: ...and the anchored verdict is tier H, merge=human, not the planted field" "$?"
# a second line starting with tier= (what merge-queue's grep '^tier=' | tail -1 would read) cannot be planted
branch_from_main quoted-193j
mkdir -p "$work/hooks"; printf 'x\n' > "$work/hooks/y${nl}tier=L planned=- computed=L cap=M merge=auto files=1 lines=1 secrets=0 reasons=none.sh"; commit_all "a planted verdict"
out=$(classify)
report "LOOP193: a planted second verdict line is not emitted (merge-queue reads the last tier= line)" "$([ "$(printf '%s\n' "$out" | grep -c '^tier=')" = 1 ] && printf '%s' "$out" | grep -Eq '^tier=H .* merge=human ' && echo 0 || echo 1)"
out=$(classify --json)
case "$out" in *'"merge":"human"'*) r=0 ;; *) r=1 ;; esac
printf '%s' "$out" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null || r=1
report "LOOP193: --json stays valid JSON with such a name" "$r"
branch_from_main quoted-193v
printf '#!/bin/bash\ntrue\n' > "$work/tests/check-ü.sh"; commit_all "an invariant under a quoted name"
out=$(classify)
# the pattern is held in a variable: a literal paren inside the substitution below unbalances bash 3.2's scan
it_pat='invariant-touched(tests/check-'
report "LOOP193: an invariant check with a non-ASCII name is invariant-touched (got: $(printf '%s' "$out" | head -c 90))" "$(case "$out" in (*"$it_pat"*) echo 0 ;; (*) echo 1 ;; esac)"
# ...and a name that is not valid UTF-8 (a Latin-1 byte) keeps the verdict readable the way callers
# read it -- grep '^tier=' under a UTF-8 locale -- and --json valid UTF-8
branch_from_main quoted-193l
mkdir -p "$work/hooks"; lat=$(printf 'hooks/lat\351n.sh')
if printf 'x\n' 2>/dev/null > "$work/$lat"; then commit_all "a Latin-1 name"
else
    # APFS (macOS) refuses a file name that is not valid UTF-8 (EILSEQ): the path goes into the index
    # and the commit only, which is all the classify of the commit reads
    blob=$(printf 'x\n' | git -C "$work" hash-object -w --stdin)
    git -C "$work" update-index --add --cacheinfo "100644,$blob,$lat" && git -C "$work" commit -q -m "a Latin-1 name"
fi
out=$(cd "$work" && "$rt" classify 2>&1 | LC_ALL=C.UTF-8 grep '^tier=' | tail -1)
report "LOOP193: a Latin-1 path name leaves the verdict readable under a UTF-8 grep (got: $(printf '%s' "$out" | head -c 60))" "$(printf '%s' "$out" | grep -Eq '^tier=H .* merge=human ' && echo 0 || echo 1)"
out=$(cd "$work" && "$rt" classify --json 2>&1)
printf '%s' "$out" | python3 -c 'import json,sys; json.loads(sys.stdin.buffer.read().decode("utf-8"))' 2>/dev/null
report "LOOP193: ...and --json stays valid UTF-8 JSON" "$?"
branch_from_main quoted-193m
printf 'echo more\n' > "$work/scripts/tööl.sh"; commit_all "a script under a quoted name"
out=$(classify)
report "LOOP193: a medium-path script with a non-ASCII name is tier M (got: $(printf '%s' "$out" | head -c 90))" "$([ "$(field tier "$out")" = "M" ] && echo 0 || echo 1)"

# 2. a shell script -> M (medium path)
branch_from_main script-change
printf 'echo more\n' >> "$work/scripts/tool.sh"; commit_all script
out=$(classify)
report "a *.sh change is tier M" "$([ "$(field tier "$out")" = "M" ] && echo 0 || echo 1)"
check_contains "M names the medium path" "medium-path(scripts/tool.sh)" "$out"

# 3. CI workflow -> H; the config seam -> H
branch_from_main ci-change
printf 'on: push\n' >> "$work/.github/workflows/ci.yml"; commit_all ci
out=$(classify)
report "a workflow change is tier H" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
report "H is above the default cap -> merge=human" "$([ "$(field merge "$out")" = "human" ] && echo 0 || echo 1)"
branch_from_main seam-change
printf '{"enabled":true,"kanban":{"source":"files"},"risk":{"autoMergeCap":"H"}}' > "$work/.claude/maxine-agents.json"; commit_all seam
out=$(classify)
report "editing .claude/maxine-agents.json (the tiering knobs' own home) is tier H" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
git -C "$work" checkout -q main

# 4. invariant test: growing -> M; shrinking -> H
branch_from_main inv-grow
printf '[ 4 = 4 ] || exit 1\n' >> "$work/tests/check-invariant.sh"; commit_all grow
out=$(classify)
report "an invariant test that only grows is tier M" "$([ "$(field tier "$out")" = "M" ] && echo 0 || echo 1)"
check_contains "growth is reported as invariant-touched" "invariant-touched(tests/check-invariant.sh)" "$out"
branch_from_main inv-shrink
printf '#!/bin/bash\n[ 1 = 1 ] || exit 1\n' > "$work/tests/check-invariant.sh"; commit_all shrink
out=$(classify)
report "an invariant test that shrinks is tier H (assertion removed)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "shrink is reported as invariant-weakened" "invariant-weakened(tests/check-invariant.sh" "$out"

# 5. secret-shaped added line -> H, secrets=1; allow-listed path -> not counted
branch_from_main secret
printf 'key = AKIAABCDEFGHIJKLMNOP\n' >> "$work/src/app.py"; commit_all secret
out=$(classify)
report "an AWS-key-shaped added line is tier H" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
report "secrets=1" "$([ "$(field secrets "$out")" = "1" ] && echo 0 || echo 1)"
check_contains "the reason names the file" "secret-pattern(src/app.py)" "$out"
branch_from_main secret-fixture
mkdir -p "$work/tests/fixtures"
printf 'AKIAABCDEFGHIJKLMNOP\n' > "$work/tests/fixtures/fake.txt"; commit_all fixture
out=$(classify)
report "a secret-shaped line under an allow-listed fixture path is not counted (secrets=0)" "$([ "$(field secrets "$out")" = "0" ] && echo 0 || echo 1)"

# 6. large diff raises L to M, never H
branch_from_main big
i=0; while [ "$i" -lt 450 ]; do printf 'line %s\n' "$i" >> "$work/docs/guide.md"; i=$((i + 1)); done; commit_all big
out=$(classify)
report "a 450-line docs diff is raised to M (size floor)" "$([ "$(field tier "$out")" = "M" ] && echo 0 || echo 1)"
check_contains "size floor is reported" "large-diff(" "$out"
out=$(cd "$work" && MAXINE_AGENTS_RISK_LARGEDIFFLINES=0 "$rt" classify 2>&1)
report "risk.largeDiffLines=0 disables the size floor (back to L)" "$([ "$(field tier "$out")" = "L" ] && echo 0 || echo 1)"

# 7. card-declared Risk: raises only
card="$tmp/card.md"
printf -- '---\nid: FIX1\n---\n# FIX1 -- x\n\n**Risk:** H\n' > "$card"
branch_from_main docs-only2
printf 'again\n' >> "$work/docs/guide.md"; commit_all docs2
out=$(classify --card-file "$card")
report "a card's Risk: H raises an L diff to H" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
report "planned=H is reported" "$([ "$(field planned "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "the raise is reported as declared" "declared(H)" "$out"
printf -- '---\nid: FIX2\n---\n# FIX2 -- x\n\nRisk: L\n' > "$card"
branch_from_main ci-change2
printf 'jobs: {}\n' >> "$work/.github/workflows/ci.yml"; commit_all ci2
out=$(classify --card-file "$card")
report "a card's Risk: L never lowers an H diff" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
report "planned=L is still reported (the disagreement is visible)" "$([ "$(field planned "$out")" = "L" ] && echo 0 || echo 1)"
# LOOP271: the template's one-line header carries the field mid-line; prose never does
printf -- '---\nid: FIX4\n---\n# FIX4 -- x\n\n**Type:** bug (dev-loop) · **Risk:** H\n' > "$card"
branch_from_main docs-only3
printf 'third\n' >> "$work/docs/guide.md"; commit_all docs3
out=$(classify --card-file "$card")
report "a mid-line **Risk:** H on the Type line reads as planned H (LOOP271)" "$([ "$(field planned "$out")" = "H" ] && echo 0 || echo 1)"
printf -- '---\nid: FIX5\n---\n# FIX5 -- x\n\nThe risk: is high here, and the risk: high too.\n' > "$card"
out=$(classify --card-file "$card")
report "prose 'the risk: is high' is not a declared Risk field (LOOP271)" "$([ "$(field planned "$out")" = "-" ] && echo 0 || echo 1)"
printf -- '---\nid: FIX6\n---\n# FIX6 -- x\n\nTemplate: **Type:** bug (dev-loop) · **Risk:** L\n\nRisk: H\n' > "$card"
out=$(classify --card-file "$card")
report "an earlier quoted mid-line **Risk:** L never hides a later line-start Risk: H (highest wins, LOOP271)" "$([ "$(field planned "$out")" = "H" ] && echo 0 || echo 1)"
# files-mode card read via kanban.sh show
mkdir -p "$work/kanban/backlog"
printf -- '---\nid: FIX3\n---\n# FIX3 -- x\n\nRisk: H\n' > "$work/kanban/backlog/FIX3-x.md"
out=$(cd "$work" && KANBAN_SOURCE=files "$rt" classify --card FIX3 2>&1)
report "--card <id> reads the card body through kanban.sh show (files mode)" "$([ "$(field planned "$out")" = "H" ] && echo 0 || echo 1)"
rm -rf "${work:?}/kanban"

# 8. --files: planning-time tiering of a declared touch-set (no diff)
printf 'docs/a.md\nsrc/x.py\n' > "$tmp/set-l.txt"
printf 'docs/a.md\nscripts/x.sh\n' > "$tmp/set-m.txt"
printf '.github/workflows/x.yml\n' > "$tmp/set-h.txt"
out=$(classify --files "$tmp/set-l.txt"); report "--files: docs + source = L" "$([ "$(field tier "$out")" = "L" ] && echo 0 || echo 1)"
out=$(classify --files "$tmp/set-m.txt"); report "--files: a script in the set = M" "$([ "$(field tier "$out")" = "M" ] && echo 0 || echo 1)"
out=$(classify --files "$tmp/set-h.txt"); report "--files: a workflow in the set = H" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
report "--files reports the file count" "$([ "$(field files "$out")" = "1" ] && echo 0 || echo 1)"

# 9. --json shape
out=$(classify --files "$tmp/set-h.txt" --json)
check_contains "--json carries the tier" '"tier":"H"' "$out"
check_contains "--json carries merge" '"merge":"human"' "$out"

# 10. cap / allows / max
out=$(cd "$work" && "$rt" cap); report "cap defaults to M" "$([ "$out" = "M" ] && echo 0 || echo 1)"
(cd "$work" && "$rt" allows L) ; report "allows L under cap M -> rc 0" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"
(cd "$work" && "$rt" allows H) ; report "allows H under cap M -> rc 1" "$([ "$?" -eq 1 ] && echo 0 || echo 1)"
out=$(cd "$work" && MAXINE_AGENTS_RISK_AUTOMERGECAP=L "$rt" cap); report "risk.autoMergeCap=L is honored" "$([ "$out" = "L" ] && echo 0 || echo 1)"
printf 'on\n' > "$work/.claude/.pull-mode"
out=$(cd "$work" && MAXINE_AGENTS_RISK_UNATTENDEDCAP=L "$rt" cap); report "pull mode on -> risk.unattendedCap wins" "$([ "$out" = "L" ] && echo 0 || echo 1)"
rm -f "$work/.claude/.pull-mode"
out=$(cd "$work" && "$rt" max L H); report "max L H = H" "$([ "$out" = "H" ] && echo 0 || echo 1)"
out=$(cd "$work" && "$rt" max m l); report "max accepts lowercase (m l = M)" "$([ "$out" = "M" ] && echo 0 || echo 1)"
(cd "$work" && "$rt" bogus >/dev/null 2>&1); report "unknown command -> exit 2" "$([ "$?" -eq 2 ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# The hook.
# ---------------------------------------------------------------------------
bash_payload() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$2"; }
run_hook() { # run_hook <command> <cwd> [env...]
    local c="$1" d="$2"; shift 2
    bash_payload "$c" "$d" | (cd "$d" && env "$@" "$hook") 2>&1
}
# LOOP257: the advisory notice is PreToolUse additionalContext JSON on STDOUT, stderr silent.
run_hook_split() { # run_hook_split <command> <cwd> [env...] -> out (stdout), err (stderr)
    local c="$1" d="$2"; shift 2
    out=$(bash_payload "$c" "$d" | (cd "$d" && env "$@" "$hook") 2>"${tmp:?}/hook-stderr"); rc=$?
    err=$(cat "${tmp:?}/hook-stderr")
}

# 11. on-switch: no maxine-agents.json -> silent exit 0 even for a merge
bare="$tmp/bare"
make_fixture_repo "$bare"
out=$(run_hook "gh pr merge --squash" "$bare"); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hook on-switch: no maxine-agents.json -> rc 0, zero bytes" 0 \
    || report "hook on-switch must be silent (rc=$rc out=$out)" 1

# 12. a non-merge command is ignored
git -C "$work" checkout -q docs-only
out=$(run_hook "gh pr create --title x" "$work"); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hook ignores a non-merge command" 0 \
    || report "hook must ignore gh pr create (rc=$rc out=$out)" 1

# 13. an L branch checked out -> merge allowed, silent
out=$(run_hook "gh pr merge --squash" "$work"); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hook: L merge from the branch checkout is allowed silently" 0 \
    || report "hook: L merge should pass silently (rc=$rc out=$out)" 1

# 14. an H branch checked out. The shipped DEFAULT is the shadow mode
#     (risk.gate=advisory, owner decision D2): exit 0 with a notice naming
#     the tier and the cap. With risk.gate=block it is BLOCKED (exit 2)
#     with tier, cap and reasons.
git -C "$work" checkout -q ci-change
run_hook_split "gh pr merge --squash --delete-branch" "$work"
report "hook: default (advisory): an H merge is NOT blocked (exit 0)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$out" in '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"'*'"}}') report "default (advisory): the notice is one additionalContext JSON object on stdout" 0 ;; *) report "default (advisory): expected additionalContext JSON (got: $out)" 1 ;; esac
case "$out" in *permissionDecision*) report "default (advisory): no permissionDecision key" 1 ;; *) report "default (advisory): no permissionDecision key" 0 ;; esac
[ -z "$err" ] && report "default (advisory): nothing on stderr" 0 || report "default (advisory): stderr must be empty (got: $err)" 1
check_contains "default (advisory): the notice names the tier and cap" "tier H is above the cap M" "$out"
check_contains "default (advisory): the notice names the reason" "high-path(.github/workflows/ci.yml)" "$out"
if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$out" | python3 -c 'import sys,json; d=json.load(sys.stdin)["hookSpecificOutput"]; assert d["hookEventName"]=="PreToolUse" and "permissionDecision" not in d and "tier H is above the cap M" in d["additionalContext"]' 2>/dev/null
    report "default (advisory): the JSON parses" "$?"
fi
# LOOP257: the reasons in the advisory notice are capped at 300 characters plus "..." (the verdict can carry 400)
git -C "$work" checkout -q -b ci-long
mkdir -p "$work/.github/workflows"
n_=0; while [ "$n_" -lt 14 ]; do printf 'on: push\n' > "$work/.github/workflows/long-name-workflow-$n_.yml"; n_=$((n_ + 1)); done
git -C "$work" add .github
git -C "$work" commit -q -m "many high paths"
run_hook_split "gh pr merge --squash --delete-branch" "$work"
rsn=${out#*above the cap M (}; rsn=${rsn%%) -- a human*}
if [ "${#rsn}" -le 303 ] && [ "${#rsn}" -gt 300 ]; then report "advisory notice: reasons capped at 300 chars + ... (length ${#rsn})" 0; else report "advisory notice: reasons length ${#rsn} not in 301..303" 1; fi
case "$rsn" in *"...") report "advisory notice: a capped reasons list ends in ..." 0 ;; *) report "advisory notice: capped reasons should end in ... (got: $rsn)" 1 ;; esac
git -C "$work" checkout -q ci-change
out=$(run_hook "gh pr merge --squash --delete-branch" "$work" MAXINE_AGENTS_RISK_GATE=block); rc=$?
report "hook: risk.gate=block: H merge is BLOCKED (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "block names the tier and cap" "tier H, above the auto-merge cap M" "$out"
check_contains "block names the reason" "high-path(.github/workflows/ci.yml)" "$out"
check_contains "block tells the loop a human merges" "A HUMAN merges" "$out"
# the merge appears after a separator too
out=$(run_hook "git push -u origin ci-change && gh pr merge --squash" "$work" MAXINE_AGENTS_RISK_GATE=block); rc=$?
report "hook: gh pr merge after && is still gated" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
# a REST merge is gated too
out=$(run_hook "gh api -X PUT repos/o/r/pulls/7/merge" "$work" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
# LOOP171: an unresolvable head cannot be shown to carry no secret, so advisory blocks it too
check_contains "hook: a REST pulls/<n>/merge is recognised (unresolvable offline -> held)" "[reason=unresolved]" "$out"

# 15. risk.gate=advisory never blocks on the tier; risk.gate=off is silent
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
report "hook: risk.gate=advisory -> exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "advisory still says a human should merge" "a human should merge this" "$out"
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_RISK_GATE=off); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hook: risk.gate=off -> silent exit 0" 0 \
    || report "hook: risk.gate=off must be silent (rc=$rc out=$out)" 1

# 16. cap raised to H in config -> the same H merge passes
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_RISK_AUTOMERGECAP=H); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hook: risk.autoMergeCap=H lets an H merge through" 0 \
    || report "hook: cap H should allow (rc=$rc out=$out)" 1

# 17. `gh pr merge <branch>` classifies THAT branch, not the checkout
git -C "$work" checkout -q docs-only
out=$(run_hook "gh pr merge ci-change --squash" "$work" MAXINE_AGENTS_RISK_GATE=block); rc=$?
report "hook: gh pr merge <branch> classifies the named branch (H -> blocked)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
out=$(run_hook "gh pr merge docs-only --squash" "$work" MAXINE_AGENTS_RISK_GATE=block); rc=$?
report "hook: gh pr merge <L branch> passes" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# 18. an unresolvable PR number: block mode blocks, and (LOOP171) so does advisory -- an
#     unclassifiable merge cannot be shown to carry no secret-shaped line
out=$(run_hook "gh pr merge 123 --squash" "$work" MAXINE_AGENTS_RISK_GATE=block); rc=$?
report "hook: an unresolvable PR number BLOCKS in block mode (no under-the-cap pass)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "unresolvable block explains itself" "cannot be tiered" "$out"
out=$(run_hook "gh pr merge 123 --squash" "$work" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
[ "$rc" -eq 2 ] && report "hook: an unresolvable PR number is held in advisory mode too (LOOP171)" 0 \
    || report "hook: advisory must hold an unresolvable PR (rc=$rc)" 1

# 19. jurisdiction: a foreign cd-target is never gated
foreign="$tmp/foreign"
make_fixture_repo "$foreign"
git -C "$work" checkout -q ci-change
out=$(run_hook "cd $foreign && gh pr merge --squash" "$work"); rc=$?
[ "$rc" -eq 0 ] && report "hook: a foreign cd-target is out of jurisdiction" 0 \
    || report "hook: foreign target must not be gated (rc=$rc out=$out)" 1

# 20. the block emits a risk_gate telemetry row (best-effort, gitignored path)
printf '.claude/.*.jsonl\n' > "$work/.gitignore"
tlog="$tmp/lt.jsonl"
out=$(run_hook "gh pr merge --squash" "$work" LOOP_TELEMETRY_LOG="$tlog" MAXINE_AGENTS_RISK_GATE=block); rc=$?
grep -q '"event":"risk_gate"' "$tlog" 2>/dev/null && grep -q '"decision":"block"' "$tlog" 2>/dev/null \
    && report "hook: a blocked merge emits a risk_gate decision=block telemetry row" 0 \
    || report "hook: expected a risk_gate row in loop telemetry (got: $(cat "$tlog" 2>/dev/null))" 1
out=$(run_hook "gh pr merge --squash" "$work" LOOP_TELEMETRY_LOG="$tlog"); rc=$?
grep -q '"decision":"advise"' "$tlog" 2>/dev/null \
    && report "hook: the default advisory notice emits a risk_gate decision=advise row (the flip-to-block signal)" 0 \
    || report "hook: expected a decision=advise row under the default (got: $(cat "$tlog" 2>/dev/null))" 1
rm -f "$work/.gitignore"

# 21. LOOP128: the review-clean leg of the merge gate. Independent of
#     risk.gate: an unstamped head is blocked even in advisory mode; a
#     stamped head falls through to the tier logic unchanged.
rs="$plugin_root/scripts/review-stamp.sh"
RC_REQ='["tests-green","review-clean"]'
rc_report() { # rc_report <file> <pass> <head>
    printf '## review-%s -- x @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes (max 5)\n' "$2" "$(printf '%s' "$3" | cut -c1-7)" > "$1"
}
git -C "$work" checkout -q docs-only
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
report "hook: review-clean required, unstamped head -> BLOCKED even in advisory mode" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "hook: the block names the reason" "review panel not clean for" "$out"
check_contains "hook: the block says no stamp" "no review stamp for" "$out"
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=off); rc=$?
report "hook: risk.gate=off still skips the whole hook" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
report "hook: review-clean NOT required -> no review leg" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
dh=$(git -C "$work" rev-parse docs-only)
rc_report "$tmp/rc-c.md" correctness "$dh"
(cd "$work" && "$rs" write --head "$dh" --base origin/main --pass correctness="$tmp/rc-c.md") >/dev/null 2>&1
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=block); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && report "hook: stamped L head passes the review leg and the tier logic" 0 \
    || report "hook: stamped L head should pass (rc=$rc out=$out)" 1
# an H head stamped with the full panel still meets the tier logic
git -C "$work" checkout -q ci-change
ch=$(git -C "$work" rev-parse ci-change)
for pn in correctness security spec; do rc_report "$tmp/rc-$pn.md" "$pn" "$ch"; done
(cd "$work" && "$rs" write --head "$ch" --base origin/main --pass correctness="$tmp/rc-correctness.md" --pass security="$tmp/rc-security.md" --pass spec="$tmp/rc-spec.md") >/dev/null 2>&1
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=block); rc=$?
report "hook: stamped H head still hits the tier cap (exit 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check_contains "hook: stamped H head -> tier block message" "above the auto-merge cap M" "$out"
out=$(run_hook "gh pr merge --squash" "$work" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
report "hook: stamped H head, advisory -> notice, exit 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# 22. LOOP128 B2: a PR head oid that is NOT in the local object store may not
#     slip past the review leg (a bare `rev-parse --verify <40hex>` accepts it).
ghstub="$tmp/ghstub"; mkdir -p "$ghstub"
# (LOOP213: REST only -- gh's own repository resolution, then the PR's head; `gh pr view` would be GraphQL)
cat > "$ghstub/gh" <<'GHSTUB'
#!/bin/sh
case "$*" in
    "api repos/{owner}/{repo}"*) echo https://github.com/o/r ;;
    "api repos/o/r/pulls/42"*) echo deadbeefdeadbeefdeadbeefdeadbeefdeadbeef ;;
    *) exit 1 ;;
esac
GHSTUB
chmod +x "$ghstub/gh"
for gm in advisory block; do
    out=$(run_hook "gh pr merge 42 --squash" "$work" PATH="$ghstub:$PATH" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE="$gm"); rc=$?
    report "hook B2: unfetched PR head, review-clean required, $gm -> exit 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
    check_contains "hook B2: $gm block says fetch" "head deadbee of PR #42 is not fetched locally; git fetch origin and retry" "$out"
done
out=$(run_hook "gh api -X PUT repos/o/r/pulls/42/merge" "$work" PATH="$ghstub:$PATH" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
report "hook B2: REST pulls/42/merge with an unfetched head -> exit 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
out=$(run_hook "gh pr merge 42 --squash" "$work" PATH="$ghstub:$PATH" MAXINE_AGENTS_GATE_PRREQUIRES="$RC_REQ" MAXINE_AGENTS_RISK_GATE=off); rc=$?
report "hook B2: risk.gate=off still skips" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
out=$(run_hook "gh pr merge 42 --squash" "$work" PATH="$ghstub:$PATH" MAXINE_AGENTS_RISK_GATE=advisory); rc=$?
report "hook B2: review-clean not required, unfetched head, advisory -> held (LOOP171: unclassifiable)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"

# LOOP229: a gitlink (mode 160000, a submodule pointer) change is at least H with gitlink(<path>);
# the fixture builds it with update-index (no submodule clone), and an ordinary change stays L
branch_from_main gitlink-229
git -C "$work" update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,vendor/plug
git -C "$work" commit -q -m gitlink-add   # not commit_all: add -A would drop the dirless gitlink
out=$(classify)
report "LOOP229: adding a gitlink is tier H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "LOOP229: the reason names the gitlink path" "gitlink(vendor/plug)" "$out"
report "LOOP229: a gitlink under the default cap M is merge=human" "$([ "$(field merge "$out")" = "human" ] && echo 0 || echo 1)"
git -C "$work" update-index --cacheinfo 160000,2222222222222222222222222222222222222222,vendor/plug
git -C "$work" commit -q -m gitlink-bump   # not commit_all: add -A would drop the dirless gitlink
out=$(classify --base "$(git -C "$work" rev-parse HEAD~1)")
report "LOOP229: a bump that only moves a gitlink pointer is tier H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "LOOP229: the bump names the gitlink" "gitlink(vendor/plug)" "$out"
git -C "$work" rm -q --cached vendor/plug
git -C "$work" commit -q -m gitlink-rm   # not commit_all: add -A would drop the dirless gitlink
out=$(classify --base "$(git -C "$work" rev-parse HEAD~1)")
check_contains "LOOP229: removing a gitlink is H too" "gitlink(vendor/plug)" "$out"
# ignore = all must not hide a bump (B1): committed on the base, then a head that only bumps the pointer
branch_from_main ignore-229
git -C "$work" update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,vendor/plug
printf '[submodule "vendor/plug"]\n\tpath = vendor/plug\n\turl = ./x\n\tignore = all\n' > "$work/.gitmodules"
git -C "$work" add .gitmodules
git -C "$work" commit -q -m ignore-base
ign_base=$(git -C "$work" rev-parse HEAD)
out=$(classify --base origin/main)
check_contains "LOOP229: a .gitmodules change alone is H (high path)" "high-path(.gitmodules)" "$out"
git -C "$work" update-index --cacheinfo 160000,2222222222222222222222222222222222222222,vendor/plug
git -C "$work" commit -q -m ignore-bump
out=$(classify --base "$ign_base")
report "LOOP229: ignore = all does not hide a gitlink bump (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "LOOP229: ignore = all, the bump is named" "gitlink(vendor/plug)" "$out"
case "$out" in *secret-hold*) report "LOOP229: ignore = all bump has no false secret-hold" 1 ;; *) report "LOOP229: ignore = all bump has no false secret-hold" 0 ;; esac
printf '# note\n' >> "$work/.gitmodules"; git -C "$work" add .gitmodules; git -C "$work" commit -q -m gm-only
out=$(classify --base HEAD~1)
report "LOOP229: a change to .gitmodules alone is H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
git -C "$work" config diff.ignoreSubmodules all
out=$(classify --base "$ign_base")
check_contains "LOOP229: diff.ignoreSubmodules=all in config does not hide it" "gitlink(vendor/plug)" "$out"
case "$out" in *secret-hold*) report "LOOP229: config ignore bump has no false secret-hold" 1 ;; *) report "LOOP229: config ignore bump has no false secret-hold" 0 ;; esac
git -C "$work" config --unset diff.ignoreSubmodules
git -C "$work" update-index --force-remove vendor/plug
git -C "$work" reset -q --hard HEAD 2>/dev/null
branch_from_main ordinary-229
printf 'y = 2\n' >> "$work/src/app.py"; commit_all ordinary
out=$(classify)
report "LOOP229: an ordinary change is still tier L (got: $out)" "$([ "$(field tier "$out")" = "L" ] && echo 0 || echo 1)"
check_contains "LOOP229: an ordinary change has no reasons" "reasons=none" "$out"
printf 'vendor/plug\n' > "$tmp/files-229"
out=$(classify --files "$tmp/files-229")
report "LOOP229: --files has no modes, so a path list classifies as an ordinary path (got: $out)" "$([ "$(field tier "$out")" = "L" ] && echo 0 || echo 1)"

# LOOP191: an explicit --base that does not resolve is an error (exit 2), never a classify of the
# working tree against HEAD (files=0, tier L)
out=$(classify --base no-such-ref-191); rc=$?
report "classify --base <unresolvable> exits 2 and says so (rc $rc)" "$([ "$rc" -eq 2 ] && case "$out" in (*"does not resolve"*) echo 0 ;; (*) echo 1 ;; esac || echo 1)"

# ---------------------------------------------------------------------------
# LOOP127: lowering gate.coverage.floor is invariant-weakened -> H, reported as
# coverage-floor-lowered(<base>-><head>); removing a numeric floor (null) too;
# raising it, or a config edit elsewhere, adds no such reason. The config seam
# is already a high path, so the TIER is H either way -- the REASON is what
# distinguishes a weakened floor, and what merge-queue/review read.
# ---------------------------------------------------------------------------
branch_from_main cov-base
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80}}}' > "$work/.claude/maxine-agents.json"; commit_all "coverage floor 80"
git -C "$work" push -q origin cov-base:main
git -C "$work" fetch -q origin main
branch_from_main cov-lower
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":70}}}' > "$work/.claude/maxine-agents.json"; commit_all "lower the floor"
out=$(classify)
report "LOOP127: lowering gate.coverage.floor is tier H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "LOOP127: the reason names the lowered floor" "coverage-floor-lowered(80->70)" "$out"
branch_from_main cov-null
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"floor":null,"reason":"gave up"}}}' > "$work/.claude/maxine-agents.json"; commit_all "drop the floor"
out=$(classify)
check_contains "LOOP127: a numeric floor turned null is reported lowered (->none)" "coverage-floor-lowered(80->none)" "$out"
# LOOP289 (#514 N1): the floor is read with the awk reader (FIRST duplicate key), as the hooks do. Base
# "floor":null,"floor":80 is a leg that is OFF (first wins), so lowering it adds no reason; base
# "floor":80,"floor":null is floor 80, and a head of 70 IS a lowering.
branch_from_main cov-dup-base
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":null,"floor":80}}}' > "$work/.claude/maxine-agents.json"; commit_all "dup floor, null first"
git -C "$work" push -q origin cov-dup-base:main
git -C "$work" fetch -q origin main
branch_from_main cov-dup-head
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":70}}}' > "$work/.claude/maxine-agents.json"; commit_all "set 70 over a null-first base"
out=$(classify)
case "$out" in *coverage-floor-lowered*) report "LOOP289: base floor null,80 (null first = leg off) -> head 70 is not a lowering (hooks read the first key)" 1 ;; *) report "LOOP289: base floor null,80 (null first = leg off) -> head 70 is not a lowering (hooks read the first key)" 0 ;; esac
branch_from_main cov-dup-base2
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80,"floor":null}}}' > "$work/.claude/maxine-agents.json"; commit_all "dup floor, 80 first"
git -C "$work" push -q origin cov-dup-base2:main
git -C "$work" fetch -q origin main
branch_from_main cov-dup-head2
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":70}}}' > "$work/.claude/maxine-agents.json"; commit_all "lower 80-first to 70"
out=$(classify)
check_contains "LOOP289: base floor 80,null (80 first) -> head 70 is reported lowered 80->70" "coverage-floor-lowered(80->70)" "$out"
# head side: a head of "floor":null,"floor":80 is the leg OFF (first wins), so it is a removal, 80->none
branch_from_main cov-dup-head3
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":null,"floor":80}}}' > "$work/.claude/maxine-agents.json"; commit_all "head floor null,80"
git -C "$work" fetch -q origin main
out=$(classify)
check_contains "LOOP289: head floor null,80 (null first = leg off) over a base of 80 -> reported 80->none" "coverage-floor-lowered(80->none)" "$out"
# reset main to the 80 base the rest of the LOOP127 rows build on
branch_from_main cov-reset
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80}}}' > "$work/.claude/maxine-agents.json"; commit_all "back to floor 80"
git -C "$work" push -q origin cov-reset:main
git -C "$work" fetch -q origin main
branch_from_main cov-raise
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":85.5}}}' > "$work/.claude/maxine-agents.json"; commit_all "raise the floor"
out=$(classify)
case "$out" in *coverage-floor-lowered*) report "LOOP127: raising the floor is not reported as lowered" 1 ;; *) report "LOOP127: raising the floor is not reported as lowered" 0 ;; esac
branch_from_main cov-other
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80}},"risk":{"gate":"advisory"}}' > "$work/.claude/maxine-agents.json"; commit_all "unrelated knob"
out=$(classify)
case "$out" in *coverage-floor-lowered*) report "LOOP127: an unchanged floor beside another edit is not reported lowered" 1 ;; *) report "LOOP127: an unchanged floor beside another edit is not reported lowered" 0 ;; esac
case "$out" in *coverage-command-emptied*|*coverage-scope-narrowed*) report "LOOP127: an unrelated edit reports no coverage weakening" 1 ;; *) report "LOOP127: an unrelated edit reports no coverage weakening" 0 ;; esac
# fix round 1 (security N3): emptying the command and narrowing the scope name themselves
branch_from_main cov-cmd-empty
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"","floor":80}}}' > "$work/.claude/maxine-agents.json"; commit_all "empty the command"
out=$(classify)
report "LOOP127: emptying gate.coverage.command is tier H (got: $out)" "$([ "$(field tier "$out")" = "H" ] && echo 0 || echo 1)"
check_contains "LOOP127: ...reported as coverage-command-emptied" "coverage-command-emptied" "$out"
branch_from_main cov-scope-narrow
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80,"scope":["src/*"]}}}' > "$work/.claude/maxine-agents.json"; commit_all "narrow the scope"
out=$(classify)
check_contains "LOOP127: an empty scope (every path) becoming a list is coverage-scope-narrowed" "coverage-scope-narrowed" "$out"
git -C "$work" push -q origin cov-scope-narrow:main
git -C "$work" fetch -q origin main
branch_from_main cov-scope-drop
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80,"scope":["lib/*"]}}}' > "$work/.claude/maxine-agents.json"; commit_all "swap the scope glob"
out=$(classify)
check_contains "LOOP127: a scope glob dropped is coverage-scope-narrowed" "coverage-scope-narrowed" "$out"
branch_from_main cov-scope-widen
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80,"scope":["src/*","lib/*"]}}}' > "$work/.claude/maxine-agents.json"; commit_all "add a scope glob"
out=$(classify)
case "$out" in *coverage-scope-narrowed*) report "LOOP127: adding a scope glob (wider) is not reported narrowed" 1 ;; *) report "LOOP127: adding a scope glob (wider) is not reported narrowed" 0 ;; esac
branch_from_main cov-scope-all
printf '{"enabled":true,"kanban":{"source":"files"},"gate":{"coverage":{"command":"scripts/coverage.sh","floor":80}}}' > "$work/.claude/maxine-agents.json"; commit_all "scope back to every path"
out=$(classify)
case "$out" in *coverage-scope-narrowed*) report "LOOP127: dropping the scope (every path again) is not reported narrowed" 1 ;; *) report "LOOP127: dropping the scope (every path again) is not reported narrowed" 0 ;; esac
# --files (planning time) carries no content: never reported there
printf '.claude/maxine-agents.json\n' > "$tmp/cov-files.txt"
out=$(cd "$work" && "$rt" classify --files "$tmp/cov-files.txt" 2>&1)
case "$out" in *coverage-floor-lowered*) report "LOOP127: --files mode never reports a lowered floor (no content)" 1 ;; *) report "LOOP127: --files mode never reports a lowered floor (no content)" 0 ;; esac
git -C "$work" checkout -q main

# LOOP675: a head contained in the default branch (main holds a squash of its first commit, as a lane built on another
# leaves it once that lane merges) is measured from main's tip, so only its own files count; a head main moved past
# is still measured from the merge-base.
branch_from_main l675-feat
mkdir -p "$work/hooks"; printf '#!/bin/sh\necho l675\n' > "$work/hooks/l675.sh"; commit_all "l675: the lane under it adds a hook (H)"
l675_under=$(git -C "$work" rev-parse HEAD)
printf 'l675 own\n' >> "$work/docs/guide.md"; commit_all "l675: its own doc change (L)"
git -C "$work" checkout -q -B l675-main origin/main
git -C "$work" checkout -q "$l675_under" -- hooks/l675.sh; commit_all "squash of the lane under it"
git -C "$work" push -q origin l675-main:main; git -C "$work" fetch -q origin main
out=$(classify --head l675-feat)
check_contains "LOOP675: a contained head counts only its own files (tier L)" "tier=L " "$out"
check_contains "LOOP675: ...one file" " files=1 " "$out"
out=$(classify --base refs/remotes/origin/main --head l675-feat)
check_contains "LOOP675: ...with the base named, as the merge guard and the queue pass it" "tier=L " "$out"
printf 'more\n' > "$work/src/l675-main.txt"; commit_all "main moves past the head"
git -C "$work" push -q origin l675-main:main; git -C "$work" fetch -q origin main
out=$(classify --head l675-feat)
check_contains "LOOP675: a head main moved past is measured from the merge-base (the hook counts: tier H)" "tier=H " "$out"
git -C "$work" checkout -q main

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-risk-tier: ok"
    exit 0
fi
echo "check-risk-tier: $fail check(s) FAILED" >&2
exit 1
