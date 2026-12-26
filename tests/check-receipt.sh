#!/bin/bash
# tests/check-receipt.sh -- selftest for plugins/maxine-agents/scripts/receipt.sh
# (the evidence receipt, FSD audit rubric rows 7, 8, 10).
#
#   build: a receipt JSON lands under RECEIPT_DIR (and .md beside it) and
#     carries the task, the tier verdict, the tests-green stamp state, the
#     test_run pass/fail counts for the head, the review-catch findings,
#     the model-spend cost and escalation count, the sample decision, an
#     honest "unknown" branch-protection field and rollback verified=false;
#     --md renders a table; --check k=v lands in the checks cell; an
#     approver of human-required is recorded above the cap; on a repo
#     where .claude/.receipts/ is NOT gitignored nothing is written and
#     the markdown is printed with a notice (the LOOP25 tree-dirtying
#     class).
#   sample: deterministic (same inputs, same answer); rate 100 always
#     samples, rate 0 never; the rate comes from risk.sampleRate.<T>.
#   file-sample: files SAMPLE-<card> gated manual:<owner> (files mode),
#     idempotent on re-run; owner falls back to pullMode.owner.
#   attach: skipped silently without gh; with the fake gh a `pr comment`
#     call is recorded with the receipt's markdown.
#   digest: lists receipts since the cutoff and counts auto/human/sampled.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
rcpt="$plugin_root/scripts/receipt.sh"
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
# shellcheck source=/dev/null
. "$script_dir/lib/no-gh-path.sh"
PATH="$MAXINE_AGENTS_PATH_SANS_GH"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-receipt-test.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
# the machine token lives under HOME: keep it (and its first mint) inside this scratch
HOME="${tmp:?}/home"; mkdir -p "$HOME"; export HOME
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
jfield() { printf '%s' "$2" | sed -n 's/.*"'"$1"'":"\([^"]*\)".*/\1/p' | head -1; }
jnum() { printf '%s' "$2" | sed -n 's/.*"'"$1"'":\([0-9][0-9]*\).*/\1/p' | head -1; }

[ -x "$rcpt" ] || report "receipt.sh is executable" 1

# ---------------------------------------------------------------------------
# Fixture: origin + a work repo (files-mode kanban), one L branch, one H
# branch, and seeded telemetry streams for card FIX7.
# ---------------------------------------------------------------------------
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email t@example.com
git -C "$work" config user.name "Receipt Test"
git -C "$work" config commit.gpgsign false
git -C "$work" remote add origin "$origin"
mkdir -p "$work/.claude" "$work/src" "$work/kanban/backlog" "$work/.github/workflows"
printf '{"enabled":true,"kanban":{"source":"files"},"cardPrefixes":["FIX"]}' > "$work/.claude/maxine-agents.json"
printf 'a\n' > "$work/src/a.txt"
cat > "$work/kanban/backlog/FIX7-x.md" <<'EOF'
---
id: FIX7
---
# FIX7 -- the receipt's own card
EOF
git -C "$work" add -A && git -C "$work" commit -q -m init
git -C "$work" push -q origin HEAD:main
git -C "$work" fetch -q origin main
git -C "$work" checkout -q -b lane-l
printf 'b\n' >> "$work/src/a.txt"
git -C "$work" add -A && git -C "$work" commit -q -m "lane l"
l_sha=$(git -C "$work" rev-parse HEAD)
git -C "$work" checkout -q main
git -C "$work" checkout -q -b lane-h
printf 'name: ci\n' > "$work/.github/workflows/ci.yml"
git -C "$work" add -A && git -C "$work" commit -q -m "lane h"
h_sha=$(git -C "$work" rev-parse HEAD)
git -C "$work" checkout -q main

export RECEIPT_DIR="$tmp/receipts"
export MODEL_SPEND_LOG="$tmp/spend.jsonl" REVIEW_CATCH_LOG="$tmp/catch.jsonl" LOOP_TELEMETRY_LOG="$tmp/loop.jsonl" ESCALATIONS_LOG="$tmp/esc.jsonl"
printf '{"ts":"2026-09-27T00:00:00Z","card":"FIX7","model":"sonnet","tokens":1200,"tool_uses":30,"duration_ms":50000,"outcome":"merged","retries":0}\n' > "$MODEL_SPEND_LOG"
printf '{"ts":"2026-09-27T00:01:00Z","card":"FIX7","model":"sonnet","tokens":300,"tool_uses":5,"duration_ms":10000,"outcome":"reworked","retries":1}\n' >> "$MODEL_SPEND_LOG"
printf '{"ts":"2026-09-27T00:02:00Z","card":"FIX7","impl_model":"sonnet","tier":"standard","catch_type":"rework","severity":"minor","rounds":1,"description":"x","root_cause":"y","would_have_prevented":"better-brief"}\n' > "$REVIEW_CATCH_LOG"
printf '{"ts":"2026-09-27T00:03:00Z","event":"test_run","suite":"tests/run-all.sh","duration_s":12,"outcome":"pass","sha":"%s"}\n' "$l_sha" > "$LOOP_TELEMETRY_LOG"
printf '{"ts":"2026-09-27T00:04:00Z","event":"test_run","suite":"tests/run-all.sh","duration_s":11,"outcome":"fail","sha":"%s"}\n' "$l_sha" >> "$LOOP_TELEMETRY_LOG"
printf '{"ts":"2026-09-27T00:05:00Z","card":"FIX7","model":"sonnet","wip_branch":"lane-l","reason":"thrash"}\n' > "$ESCALATIONS_LOG"
mkdir -p "$work/.claude/.pr-checks"
printf '{"sha":"%s","suite":"tests/run-all.sh","timestamp":"2026-09-27T00:03:00Z","branch":"lane-l"}\n' "$l_sha" > "$work/.claude/.pr-checks/branch-lane-l-tests-green.json"

run() { (cd "$work" && KANBAN_SOURCE=files "$rcpt" "$@" 2>&1); }

# 1. build (L branch): the JSON lands and carries every section
out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --check "gate=pass"); rc=$?
report "build exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "build prints the receipt path" "$RECEIPT_DIR/FIX7-$(printf '%s' "$l_sha" | cut -c1-7).json" "$out"
j=$(cat "$out" 2>/dev/null)
[ -n "$j" ] && report "the receipt JSON exists" 0 || report "the receipt JSON is missing at $out" 1
[ -f "${out%.json}.md" ] && report "the markdown rendering lands beside it" 0 || report "expected ${out%.json}.md" 1
report "task: card recorded" "$([ "$(jfield card "$j")" = "FIX7" ] && echo 0 || echo 1)"
check_contains "task: title read from the card" "the receipt's own card" "$(jfield title "$j")"
report "task: pr recorded" "$([ "$(jnum pr "$j")" = "42" ] && echo 0 || echo 1)"
report "versions: head sha recorded" "$([ "$(jfield head_sha "$j")" = "$l_sha" ] && echo 0 || echo 1)"
report "versions: plugin version recorded (non-empty)" "$([ -n "$(jfield plugin_version "$j")" ] && [ "$(jfield plugin_version "$j")" != "-" ] && echo 0 || echo 1)"
report "actors: author is the implementer model from model-spend" "$([ "$(jfield author "$j")" = "sonnet" ] && echo 0 || echo 1)"
check_contains "actors: reviewers derived from review-catches" "orchestrator(standard)" "$(jfield reviewers "$j")"
check_contains "actors: approver is the agent session under the cap" "agent:" "$(jfield approver "$j")"
report "assets: tier L for a source-only change" "$([ "$(jfield tier "$j")" = "L" ] && echo 0 || echo 1)"
report "assets: files counted" "$([ "$(jnum files "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "assets: changed paths listed" "src/a.txt" "$(jfield changed "$j")"
report "checks: stamp matches head" "$([ "$(jfield stamp "$j")" = "matches head" ] && echo 0 || echo 1)"
report "checks: test_run pass count for head" "$([ "$(jnum test_pass "$j")" = "1" ] && echo 0 || echo 1)"
report "checks: test_run fail count for head" "$([ "$(jnum test_fail "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "checks: --check k=v recorded" "gate=pass" "$(jfield checks_extra "$j")"
report "findings: review-catch rows counted" "$([ "$(jnum findings "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "findings: summarised as type/severity/rounds" "rework/minor/r1" "$(jfield findings_summary "$j")"
report "cost: tokens summed across spend rows" "$([ "$(jnum tokens "$j")" = "1500" ] && echo 0 || echo 1)"
report "cost: tool uses summed" "$([ "$(jnum tool_uses "$j")" = "35" ] && echo 0 || echo 1)"
report "cost: escalations counted" "$([ "$(jnum escalations "$j")" = "1" ] && echo 0 || echo 1)"
check_contains "approvals: branch protection is honestly unknown" "unknown" "$(jfield branch_protection "$j")"
report "rollback: verified=false, never claimed" "$([ "$(jfield rollback_verified "$j")" = "false" ] && echo 0 || echo 1)"
case "$(printf '%s' "$j" | grep -oE '"sampled":(true|false)')" in '"sampled":true'|'"sampled":false') report "approvals: sampled is a bare boolean" 0 ;; *) report "approvals: sampled must be a bare true|false" 1 ;; esac

# 2. --md renders the table
out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --md)
check_contains "--md renders the receipt heading" "## Evidence receipt -- FIX7" "$out"
check_contains "--md renders the checks cell" "tests-green stamp: matches head" "$out"
check_contains "--md renders the cost cell" "1500 tokens" "$out"

# 2b. LOOP128: a review stamp for the head drives the Checks row.
rsx="$plugin_root/scripts/review-stamp.sh"
printf '## review-correctness -- FIX7 @ %s\nVerdict: ACCEPT-WITH-FINDINGS\n### Blockers\n### Important\n- I1 thing -- a:1 -- Proof: x -- Fix: y\n### Notes (max 5)\n- N1 nit\n' "$(printf '%s' "$l_sha" | cut -c1-7)" > "$tmp/rv.md"
(cd "$work" && "$rsx" write --head "$l_sha" --base main --card FIX7 --pass correctness="$tmp/rv.md" --accepted "correctness:I1: tracked") >/dev/null 2>&1
out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --check "review=free-text" --md)
check_contains "review stamp: Checks row quotes the stamp and whose text the report is" "review stamp: correctness=ACCEPT-WITH-FINDINGS (unknown), blockers_open 0, important_open 0, accepted 1" "$out"
check_contains "review stamp: --check still accepted alongside" "review=free-text" "$out"
# mark_shown <what the stamp holds as the mark> <what the row shows behind the verdict>
cp "$work/.claude/.pr-checks/review-$l_sha.json" "$tmp/rs.json"
mark_shown() {
    sed "s/,\"source\":\"unknown\"/$1/" "$tmp/rs.json" > "$work/.claude/.pr-checks/review-$l_sha.json"
    out=$(run build FIX7 --pr 42 --branch lane-l --head "$l_sha" --md)
    check_contains "review stamp: the mark '$1' is shown as '$2'" "review stamp: correctness=ACCEPT-WITH-FINDINGS$2, blockers_open 0" "$out"
}
mark_shown ',"source":"handed-in"' " (handed-in)"
mark_shown ',"source":"not-matched"' " (not-matched)"
mark_shown '' ""
mark_shown ',"source":"handed-in | x"' ""
rm -f "$work/.claude/.pr-checks/review-$l_sha.json"

# 2c. The words of every older fault and Note stand below the table, as text GitHub renders nothing in. Each row takes the
# receipt script under test, so the same row runs on the shipped one (expects 0) and on a mutated copy (expects red).
rp="$tmp/rcpt-plugin"; cp -R "$plugin_root" "$rp"
rv7=$(printf '%s' "$l_sha" | cut -c1-7)
findings_row() { if "$1" "$rcpt"; then report "findings: $2" 0; else report "findings: $2 ($1: $(tail -c 300 "$tmp/f.md" | tr '\n' ' '))" 1; fi; }
findings_mutant() { # <row> <sed program>
    sed "$2" "$rcpt" > "$rp/scripts/receipt.sh"
    if cmp -s "$rcpt" "$rp/scripts/receipt.sh"; then report "findings: the mutant of $1 changes the script" 1; return; fi
    if "$1" "$rp/scripts/receipt.sh"; then report "findings: $1 goes red on its mutant" 1; else report "findings: $1 goes red on its mutant" 0; fi
}
# findings_build <receipt.sh> <section text>: stamp a report that ends in the text, build the receipt, keep its .md in f.md
findings_build() {
    printf '## review-correctness -- FIX7 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n%s\n' "$rv7" "$2" > "$tmp/rv.md"
    (cd "$work" && "$rsx" write --head "$l_sha" --base main --card FIX7 --pass correctness="$tmp/rv.md") > "$tmp/f.md" 2>&1 || return 1
    (cd "$work" && KANBAN_SOURCE=files "$1" build FIX7 --pr 42 --branch lane-l --head "$l_sha") > "$tmp/f.out" 2>&1 || return 1
    cp "$(sed 's/\.json$/.md/' "$tmp/f.out")" "$tmp/f.md"
}
# what stands below the findings heading; the part above it is the receipt's own
f_has() { grep -qF -- "$1" "$tmp/f.md"; }
findings_part() { sed -n '/^### Older faults and Notes$/,$p' "$tmp/f.md" | sed 1d; }
hostile="### Older faults
- O1 closes the block \`\`\`\` </details></sub> --> -- a.c:1 -- Proof: \$(touch $tmp/ran) \`touch $tmp/ran\` -- Fix: y
  \`\`\`
### Older faults and Notes
## Evidence receipt -- FAKE
  \`\`\`
  <!-- hidden <img src=x onerror=alert(1)> | cell | cell |
  |---|---|
  mail @octocat, closes #1, [a](javascript:x)$(printf '\r')# after a bare CR
$(printf '\tafter a tab, \033[31mred\033[0m')
### Notes (max 5)
- N1 100% %s %n \\n \\t & \"quoted\" 'single' \\
Counted: 1 notes total, 0 unproven observations dropped
Coverage: not quoted"
row_findings_inert() {
    rm -f "$tmp/ran"; findings_build "$1" "$hostile" || return 1
    [ ! -e "$tmp/ran" ] || return 1
    grep -c '^### ' "$tmp/f.md" | grep -qx 1 && grep -c '^## ' "$tmp/f.md" | grep -qx 1 || return 1
    ! findings_part | grep -v '^$' | grep -qv '^    ' || return 1
    ! LC_ALL=C grep -q "$(printf '[\001-\010\013-\037]')" "$tmp/f.md"
}
findings_row row_findings_inert "hostile text runs nothing, and each of its lines stays in the indented block"
findings_mutant row_findings_inert "s/^        function out(s) { print \"    \" s }/        function out(s) { print s }/"
findings_mutant row_findings_inert "s/tr -d '[^']*'/cat/"
row_findings_whole() {
    findings_build "$1" "$hostile" || return 1
    findings_part > "$tmp/f.part"
    # `gh pr comment` gets this file: the saved report can go
    rm -f "$work/.claude/.pr-checks/reviews/$l_sha-correctness.md"
    for want in 'correctness:' '- O1 closes the block ```` </details></sub> --> -- a.c:1 -- Proof: $' '<!-- hidden <img src=x onerror=alert(1)> | cell | cell |' \
        'mail @ octocat, closes #1, [a](javascript:x)# after a bare CR' '## Evidence receipt -- FAKE' "- N1 100% %s %n \\n \\t & \"quoted\" 'single' \\"; do
        grep -qF -- "$want" "$tmp/f.part" || return 1
    done
    ! grep -q 'not quoted' "$tmp/f.part"
}
findings_row row_findings_whole "the receipt file holds the text of the older fault and the Note, word for word"
findings_mutant row_findings_whole 's/ --findings / /'

row_findings_wrapped() {
    findings_build "$1" "### Notes (max 5)
- N1 $(awk 'BEGIN { for (i = 0; i < 400; i++) printf "word%d ", i; for (i = 0; i < 300; i++) printf "\303\251"; print " end" }')" || return 1
    findings_part > "$tmp/f.part"
    [ "$(awk 'length($0) > 130' "$tmp/f.part" | wc -l | tr -d ' ')" -eq 1 ] || return 1
    grep -q "^    $(awk 'BEGIN { for (i = 0; i < 300; i++) printf "\303\251" }')\$" "$tmp/f.part" \
        && [ "$(grep -o 'word[0-9]*' "$tmp/f.part" | wc -l | tr -d ' ')" = 400 ]
}
findings_row row_findings_wrapped "a long line is broken at spaces only, and no word is lost"
findings_mutant row_findings_wrapped 's/^            while (length(s) > 116)/            while (0)/'

# GitHub refuses a comment over 65536 characters
row_findings_cut() {
    findings_build "$1" "### Notes (max 5)
$(awk 'BEGIN { for (i = 1; i <= 3000; i++) print "- N" i " a note of an ordinary length, long enough that three thousand of them cannot fit" }')" || return 1
    [ "$(wc -c < "$tmp/f.md" | tr -d ' ')" -le 65536 ] || return 1
    tail -1 "$tmp/f.md" | grep -q '^Cut here: .*limit' && [ "$(grep -c '^Cut here' "$tmp/f.md")" = 1 ] && grep -q '^| Cost |' "$tmp/f.md" && grep -q '^<sub>Generated by' "$tmp/f.md"
}
findings_row row_findings_cut "a receipt past GitHub's limit is cut, says so, and keeps its table"
findings_mutant row_findings_cut 's/ > 65000/ > 999999999/'

row_findings_none() {
    findings_build "$1" "### Notes (max 5)
none" || return 1
    ! grep -q 'Older faults' "$tmp/f.md" && [ "$(tail -1 "$tmp/f.md" | cut -c1-18)" = '<sub>Generated by ' ]
}
findings_row row_findings_none "a report with neither adds no section"
findings_mutant row_findings_none 's/^        \[ -z "$2" \] || printf/        printf/'
row_findings_lost() {
    findings_build "$1" "- N1 x" || return 1
    echo tampered >> "$work/.claude/.pr-checks/reviews/$l_sha-correctness.md"
    (cd "$work" && KANBAN_SOURCE=files "$1" build FIX7 --pr 42 --branch lane-l --head "$l_sha" --md) > "$tmp/f.md" 2>&1
    findings_part | grep -q '^    the saved report is missing or does not match its hash$'
}
findings_row row_findings_lost "a saved report that is not the stamped one is named, not read"
# the stamp sits on another head: its words are not this head's, and the receipt says why there are none
row_findings_no_stamp() {
    findings_build "$1" "### Older faults
- O1 on the other head -- a.c:1 -- Proof: x -- Fix: y" && f_has 'on the other head' || return 1
    (cd "$work" && KANBAN_SOURCE=files "$1" build FIX7 --pr 43 --branch lane-h --head "$h_sha" --md) > "$tmp/f.md" 2>&1
    [ "$(grep -c '^No review stamp for this head, so no older faults or Notes are shown\.$' "$tmp/f.md")" = 1 ] && f_has '| Cost |' && ! f_has 'on the other head' && ! f_has '### '
}
findings_row row_findings_no_stamp "a head without a review stamp gets one line that says so, and nothing of another head's stamp"
findings_mutant row_findings_no_stamp 's/^    \[ -n "$rsj$rs_note" \] || rs_text=/    : rs_text=/'

# 2d. No hook sees the gh call of `attach`, so the receipt judges these words itself, by the rules of hooks/guard-redact.sh. A stub
# answers for gh, git may use no network protocol, and the redaction state is this scratch's own.
# shellcheck source=/dev/null
. "$script_dir/lib/no-tool-path.sh"
rdh="${tmp:?}/redact-home"; rdbin="${tmp:?}/redact-bin"; mkdir -p "$rdh/redact" "${tmp:?}/redact-none" "$rdbin"
printf 'acme/secret-app\n' > "$rdh/redact/private-repos.txt"
printf '%s\n' "$HOME/Developer/plain" > "$rdh/redact/private-paths.txt"
cat > "$rdbin/redact-gh" <<'EOF'
#!/bin/sh
echo "$*" >> "$REDACT_GH_LOG"
case "$*" in
    "api repos/acme/pubrepo "*) echo public ;;
    "api repos/acme/privrepo "*) echo private ;;
    *user/repos*) [ -z "${REDACT_LIST_FAILS:-}" ] || exit 1; sleep 4; echo acme/secret-app ;;
    *) exit 1 ;;
esac
EOF
# a perl that cannot replace a name in a file, and can do everything else
cat > "$rdbin/perl" <<EOF
#!/bin/sh
case " \$* " in *" apply /"*) exit 3 ;; esac
exec "$(command -v perl)" "\$@"
EOF
chmod +x "$rdbin/redact-gh" "$rdbin/perl"
no_perl_path=$(devloop_path_sans_tool perl)
! devloop_path_has_tool "$no_perl_path" perl && devloop_path_has_tool "$no_perl_path" git
report "findings: the PATH without perl has no perl and still has git" $?
# findings_to <owner/repo> <receipt.sh> <section text>: findings_build for a pull request in that repository
findings_to() {
    git -C "$work" remote set-url origin "https://github.com/$1.git"
    : > "${tmp:?}/redact-gh.log"
    printf '%s\n' "${redact_at:-$(date +%s)}" > "$rdh/redact/private-repos.at"
    rm -f "$rdh/redact/private-repos.tried" "$rdh/redact/visibility.tsv"
    ( export GIT_ALLOW_PROTOCOL=file REDACT_GH_LOG="${tmp:?}/redact-gh.log" MAXINE_AGENTS_REDACT_GH="$rdbin/redact-gh" \
        MAXINE_AGENTS_REDACT_HOME="${redact_home:-$rdh}"
      "${f_with:-findings_build}" "$2" "$3" )
}
words="### Older faults
- O1 acme/secret-app#4 loses its file -- a.c:1 -- Proof: x -- Fix: y
### Notes (max 5)
- N1 $HOME/notes.md is old"
# the receipt without the words: its table, and one last line that says why
f_left_out() {
    f_has '| Cost |' && ! f_has 'loses its file' && ! f_has 'notes.md' && ! f_has '### ' || return 1
    tail -1 "$tmp/f.md" | grep -q "^Older faults and Notes are left out: .*$1"
}
row_private_name_in_fault() {
    findings_to acme/pubrepo "$1" "$words" && f_has '- O1 [redacted]#4 loses its file -- a.c:1 -- Proof: x -- Fix: y' && ! f_has secret-app \
        && ! grep -qv '^api repos/acme/pubrepo ' "$tmp/redact-gh.log"
}
findings_row row_private_name_in_fault "a private repository's name in an older fault is replaced on a public pull request"
findings_mutant row_private_name_in_fault 's/ --apply / --list /'
row_private_name_in_note() {
    findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 Secret-App is slow, and so is secret$(printf '\001')-app" && f_has '- N1 [redacted] is slow, and so is [redacted]'
}
findings_row row_private_name_in_note "a private name in a Note is replaced, also one that a control byte splits"
findings_mutant row_private_name_in_note "s/tr -d '[^']*'/cat/"
row_private_name_coloured() {
    findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 $(printf '\033[01;31m\033[Ksecret-app\033[m\033[K') is slow, and $(printf '\033[38;5;1msecret-app\033[0m')" && f_has '- N1 [redacted] is slow, and [redacted]'
}
findings_row row_private_name_coloured "a private name in coloured output is replaced, and nothing of the colour stays"
findings_mutant row_private_name_coloured 's/ | LC_ALL=C sed "s[^|]*| LC_ALL=C tr / | LC_ALL=C tr /'
# `tput sgr0` ends in ESC ( B, `tput sc` is ESC 7; an escape byte alone hides nothing of the name behind it
row_private_name_two_byte() {
    findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 $(printf '\033(Bsecret-app\033[m\033(B') is slow, $(printf '\0337secret-app\0338') too, and $(printf '\033secret-app')" \
        && f_has '- N1 [redacted] is slow, [redacted] too, and [redacted]'
}
findings_row row_private_name_two_byte "a private name behind a short escape sequence is replaced, and nothing of the sequence stays"
findings_mutant row_private_name_two_byte 's/;s:${esc}\[#[^"]*"/"/'
row_private_path() {
    findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 see $HOME/Developer/plain/x.c" && f_has '- N1 see [redacted]/x.c'
}
findings_row row_private_path "the path of a private checkout is replaced"
findings_mutant row_private_path 's/ --apply / --list /'
row_home_directory() {
    findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 $HOME/notes.md, _${HOME}_ and $HOME. Not ${HOME}work" && f_has "- N1 ~/notes.md, _~_ and ~." && f_has "${HOME}work"
}
findings_row row_home_directory "the home directory becomes ~, and a longer name that starts like it stays"
findings_mutant row_home_directory 's/{~}g/{$\&}g/'
# ~/.claude/projects names a folder after the project's path, each other character a dash
row_home_dashes() {
    local d; d=$(printf '%s' "$HOME" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
    findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 ~/.claude/projects/$d-Developer-secret-app/x.jsonl
- N2 $d
- N3 ${d}work" && f_has "- N1 ~/.claude/projects/~/x.jsonl" && f_has "- N2 ~" && f_has "- N3 ${d}work"
}
findings_row row_home_dashes "the home directory with dashes, as in Claude Code's project folders, becomes ~ with the rest of the folder's name"
findings_mutant row_home_dashes 's/s{\\Q$d\\E.*;$//'
row_home_root() {
    HOME=/root MAXINE_AGENTS_HOME_DIR="$tmp/root-home" findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 docs/root.md, src/root is, /root/notes.md, (/root), my-root-dir" && f_has '- N1 docs/root.md, src/root is, ~/notes.md, (~), my-root-dir'
}
findings_row row_home_root "a home directory of one word, /root, is replaced only where a path starts with it"
findings_mutant row_home_root 's/ : "(?<![^"]*"/ : ""/'
# git and `pwd -P` print the home directory with its links resolved
row_home_link() {
    local link="$tmp/link-home" real
    mkdir -p "$tmp/real-home"; [ -L "$link" ] || ln -s real-home "$link"
    real=$(cd "${link:?}" && pwd -P) || return 1
    HOME="$link" MAXINE_AGENTS_HOME_DIR="$tmp/root-home" findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 $real/notes.md and $link/notes.md" && [ "$real" != "$link" ] && f_has '- N1 ~/notes.md and ~/notes.md'
}
findings_row row_home_link "a home directory behind a link is replaced in both spellings"
findings_mutant row_home_link 's/, Cwd::realpath([^)]*) || "")/)/'
row_home_inside() { findings_to acme/pubrepo "$1" "### Notes (max 5)
- N1 cc -I$HOME/include /System/Volumes/Data$HOME/x" && ! f_has "$HOME"; }
findings_row row_home_inside "a longer home directory is replaced inside a flag or a longer path too: it holds the account's name"
findings_mutant row_home_inside 's/ ? "" : / ? "(?<![A-Za-z0-9.])" : /'
row_private_target() {
    findings_to acme/privrepo "$1" "$words" && f_has '- O1 acme/secret-app#4 loses its file' && f_has "$HOME/notes.md"
}
findings_row row_private_target "a private repository gets the words as they are"
findings_mutant row_private_target 's/elif _rc_known_private; /elif false; /'
# a credential is no private name: it goes for a private repository too. Built from two parts, so that no line here is shaped like one
f_cred="gh""p_$(printf '%036d' 7)"
f_secret="### Older faults
- O1 acme/secret-app prints $f_cred, and API_KEY = $f_cred too -- a.c:1 -- Proof: x -- Fix: y"
row_secret_private() { findings_to acme/privrepo "$1" "$f_secret" && f_has '- O1 acme/secret-app prints [redacted] and [redacted] too -- a.c:1' && ! f_has "$f_cred"; }
findings_row row_secret_private "a credential is replaced for a private repository, and the private name stays"
findings_mutant row_secret_private '/^    elif why=$(_rc_secrets /d'
row_secret_public() { findings_to acme/pubrepo "$1" "$f_secret" && f_has '- O1 [redacted] prints [redacted] and [redacted] too -- a.c:1' && ! f_has "$f_cred"; }
findings_row row_secret_public "a credential is replaced on a public pull request"
findings_mutant row_secret_public '/^    elif why=$(_rc_secrets /d'
# the shipped pattern for a password ends at the first character it does not know
row_secret_tail() {
    local word="passw""ord = abcdefghijkl"
    findings_to acme/privrepo "$1" "### Notes (max 5)
- N1 $word!mnop#qrst stays, \"$word@x\", '$word%y' and \`$word&z\` too" && f_has "- N1 [redacted] stays, \"[redacted]\", '[redacted]' and \`[redacted]\` too"
}
findings_row row_secret_tail "a credential goes up to the next blank or quote, and the word behind it stays"
findings_mutant row_secret_tail 's/(?:$rx)\[^[^]]*\]\*/$rx/'
row_secret_quoted() {
    local word="passw""ord"
    findings_to acme/privrepo "$1" "### Notes (max 5)
- N1 $word = \"abcdefghijklmnop\" stays, \"$word\": \"abcdefghijklmnop\" too, and $word = \"\" is none" \
        && f_has "- N1 [redacted]\" stays, \"[redacted]\" too, and $word = \"\" is none"
}
findings_row row_secret_quoted "a credential in quotes is replaced like a bare one, and an empty one stays"
# a pattern grep cannot read, and one that grep still finds after the replacement
row_secret_fails() {
    local to
    for to in acme/privrepo acme/pubrepo; do
        MAXINE_AGENTS_RISK_SECRETPATTERNS='["("]' findings_to "$to" "$1" "$words" && f_left_out 'exit code 3' || return 1
        MAXINE_AGENTS_RISK_SECRETPATTERNS='["loses|redacted"]' findings_to "$to" "$1" "$words" && f_left_out 'exit code 3' || return 1
    done
}
findings_row row_secret_fails "when the credentials cannot be replaced the words are left out, for a private repository too"
findings_mutant row_secret_fails 's/^    _rc_box_why "$?"$/    :/'
findings_mutant row_secret_fails 's/ == 1 ? 0 : 3)/ == 1 ? 0 : 0)/'
row_secret_slow() {
    printf '#!/bin/sh\ncase " $* " in *" -o -i -E -f "*) sleep 9 ;; esac\nexec "%s" "$@"\n' "$(command -v grep)" > "$tmp/slow-bin/grep"; chmod +x "$tmp/slow-bin/grep"
    PATH="$tmp/slow-bin:$PATH" MAXINE_AGENTS_REDACT_SECONDS=1 findings_to acme/privrepo "$1" "$words" && f_left_out 'did not finish in 1 s'
}
mkdir -p "$tmp/slow-bin"
findings_row row_secret_slow "a look for credentials that does not finish in time leaves the words out"
findings_mutant row_secret_slow 's/^    devloop_bounded "$secs" perl/    perl/'
# the pattern for a private key finds its header only: the key behind it goes too, also with every pattern switched off
f_key="-----BEGIN RSA PRIV""ATE KEY-----"; f_key_end="-----END RSA PRIV""ATE KEY-----"
key_row() { # <receipt.sh> <section text> <line expected>...: for a public and a private repository, with the shipped patterns and with none
    local to pats want rcpt_sh="$1" text="$2"
    shift 2
    for to in acme/pubrepo acme/privrepo; do
        for pats in "" "[]"; do
            MAXINE_AGENTS_RISK_SECRETPATTERNS="$pats" findings_to "$to" "$rcpt_sh" "$text" || return 1
            ! f_has MIIE && ! f_has 'RSA PRIV' && ! f_has 'left out' || return 1
            for want in "$@"; do grep -qxF -- "    $want" "$tmp/f.md" || return 1; done
        done
    done
}
row_key_lines() {
    key_row "$1" "### Older faults
- O1 a key is committed -- a.c:1 -- Proof: it prints
  > $f_key
  > MIIEfirst
  >
  > MIIEsecond
  > $f_key_end, says cat
  and more -- Fix: y
- O2 the next one -- a.c:2 -- Proof: x" '- O1 a key is committed -- a.c:1 -- Proof: it prints' '  > [redacted]' ', says cat' '  and more -- Fix: y' '- O2 the next one -- a.c:2 -- Proof: x' \
        && [ "$(grep -c 'redacted' "$tmp/f.md")" = 1 ]
}
findings_row row_key_lines "a private key over several lines becomes one [redacted], for every repository, and the text behind it stays"
row_key_one_line() {
    key_row "$1" "### Notes
- N1 \"$f_key\\nMIIEfirst\\n$f_key_end\" and '$f_key MIIEsecond $f_key_end' are one line" "- N1 \"[redacted]\" and '[redacted]' are one line"
}
findings_row row_key_one_line "a private key on one line is replaced, and the text around it stays"
row_key_open() {
    key_row "$1" "### Older faults
- O1 cut short -- a.c:1 -- Proof: $f_key

  MIIEfirst
- O2 the next one -- a.c:2 -- Proof: x
### Notes
- N1 a note" '- O1 cut short -- a.c:1 -- Proof: [redacted]' '- O2 the next one -- a.c:2 -- Proof: x' '- N1 a note'
}
findings_row row_key_open "a private key without its end goes to the end of the item, and the next item stays"
findings_mutant row_key_open 's/^            \$end = "" if .*/            ;/'
row_patterns_no_list() {
    local bad
    for bad in 'AKIA[0-9A-Z]{16}' '{"a":"b"}' false; do
        MAXINE_AGENTS_RISK_SECRETPATTERNS="$bad" findings_to acme/privrepo "$1" "$words" && f_left_out 'risk.secretPatterns is not a list of patterns' || return 1
    done
    MAXINE_AGENTS_RISK_SECRETPATTERNS='[ ]' findings_to acme/privrepo "$1" "$f_secret" && f_has "$f_cred"
}
findings_row row_patterns_no_list "risk.secretPatterns that is no list leaves the words out, and an empty list switches the patterns off"
findings_mutant row_patterns_no_list "s/^        (\*) printf 'risk.secretPatterns is not .*/        (*) ;;/"
# the reproduction of a hole that is still open does not go where everybody can read it; the line in its place says where it is
sec_build() { # <receipt.sh> <words of the security pass's section>
    printf '## review-correctness -- FIX7 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Notes\n- N1 seen by correctness\n' "$rv7" > "$tmp/rv.md"
    printf '## review-security -- FIX7 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n%s\n' "$rv7" "$2" > "$tmp/rv-s.md"
    (cd "$work" && "$rsx" write --head "$l_sha" --base main --card FIX7 --pass correctness="$tmp/rv.md" --pass security="$tmp/rv-s.md") > "$tmp/f.md" 2>&1 || return 1
    (cd "$work" && KANBAN_SOURCE=files "$1" build FIX7 --pr 42 --branch lane-l --head "$l_sha" --md) > "$tmp/f.md" 2>&1
}
sec_words="### Older faults
- O1 the hole -- a.c:1 -- Proof:
  run the exploit -- Fix: y
### Notes
- N1 a remark on the hole"
sec_held="The older faults and Notes of the security review (2) are left out, because this repository may be public: \`review-stamp.sh show --findings --head $l_sha\` prints them on this machine until the saved report is removed."
sec_left_out() { f_has '    - N1 seen by correctness' && [ "$(grep -cxF -- "$sec_held" "$tmp/f.md")" = 1 ] && ! f_has 'the hole' && ! f_has exploit && ! f_has 'security:'; }
row_security_public() {
    f_with=sec_build findings_to acme/pubrepo "$1" "$sec_words" && sec_left_out || return 1
    (cd "$work" && "$rsx" show --findings --head "$l_sha") | grep -q 'run the exploit' || return 1
    f_with=sec_build findings_to acme/pubrepo "$1" "### Notes" && f_has '    - N1 seen by correctness' && ! f_has 'security review'
}
findings_row row_security_public "on a public pull request a line that counts them stands for the security pass's items, and none gives no line"
findings_mutant row_security_public 's/if ($2 != "") n++; if (n) next/if (0) next/'
findings_mutant row_security_public 's/^        \[ "$held" = 0 \] || /        /'
row_security_unknown() { f_with=sec_build findings_to acme/unknown "$1" "$sec_words" && sec_left_out; }
findings_row row_security_unknown "so it is when nobody can tell whether the repository is public"
findings_mutant row_security_unknown 's/devloop_redact_all_private "$slug"/[ "$(devloop_redact_visibility "$slug")" != public ]/'
row_security_private() { f_with=sec_build findings_to acme/privrepo "$1" "$sec_words" && f_has '    - O1 the hole -- a.c:1' && f_has 'run the exploit' && f_has '    - N1 a remark on the hole' && ! f_has 'security review'; }
findings_row row_security_private "a private repository gets the security pass's items like the others"
findings_mutant row_security_private 's/elif _rc_known_private; /elif false; /'
row_mention() {
    findings_to acme/privrepo "$1" "### Notes (max 5)
- N1 @claude do it, @@Bot, a@b.c, and @ alone" && f_has '- N1 @ claude do it, @@ Bot, a@ b.c, and @ alone'
}
findings_row row_mention "a quoted @name is parted by a space, for a private repository too"
findings_mutant row_mention "s/LC_ALL=C sed 's.@[^|]*| //"
# the list still names a repository that has been made public since
row_old_list() {
    local rc
    printf 'acme/secret-app\nacme/pubrepo\n' > "$rdh/redact/private-repos.txt"
    redact_at=1 REDACT_LIST_FAILS=1 findings_to acme/pubrepo "$1" "$words" && f_has '- O1 [redacted]#4 loses its file' && f_has '- N1 ~/notes.md is old' \
        && grep -q user/repos "$tmp/redact-gh.log"
    rc=$?; printf 'acme/secret-app\n' > "$rdh/redact/private-repos.txt"; return "$rc"
}
export REDACT_LIST_FAILS=""
findings_row row_old_list "a target that only an old list calls private, and the list cannot be fetched again, is treated as public"
findings_mutant row_old_list 's/ -lt 86400 / -ge 0 /'
row_old_list_fetched() {
    redact_at=1 findings_to acme/privrepo "$1" "$words" && f_has '- O1 acme/secret-app#4 loses its file' && f_has "$HOME/notes.md" && grep -q user/repos "$tmp/redact-gh.log"
}
findings_row row_old_list_fetched "a private target gets the words as they are once an old list has been fetched again"
findings_mutant row_old_list_fetched 's/redact.sh" --list/redact.sh" --nothing/'
row_unknown_target() {
    findings_to acme/unknown "$1" "$words" && f_has '- O1 [redacted]#4 loses its file' && f_has '- N1 ~/notes.md is old' \
        && grep -q '^api repos/acme/unknown ' "$tmp/redact-gh.log"
}
findings_row row_unknown_target "a repository whose visibility nobody can tell counts as public"
findings_mutant row_unknown_target 's/devloop_redact_all_private "$slug"/[ "$(devloop_redact_visibility "$slug")" != public ]/'
row_no_list() {
    redact_home="$tmp/redact-none" findings_to acme/pubrepo "$1" "$words" && f_left_out 'never been fetched' && ! grep -q user/repos "$tmp/redact-gh.log"
}
findings_row row_no_list "with no list of private repositories the words are left out, the receipt says why, and nothing is fetched"
findings_mutant row_no_list 's/! devloop_redact_known/false/'
row_no_perl() { PATH="$no_perl_path" findings_to acme/pubrepo "$1" "$words" && f_left_out 'perl is not on PATH'; }
findings_row row_no_perl "without perl the words are left out"
findings_mutant row_no_perl 's/! command -v perl /! command -v git /'
row_check_fails() { PATH="$rdbin:$PATH" findings_to acme/pubrepo "$1" "$words" && f_left_out 'exit code 3'; }
findings_row row_check_fails "a check that fails leaves the words out"
findings_mutant row_check_fails 's/^            && perl -pe /            ; perl -pe /'
row_check_unfinished() { redact_at=1 MAXINE_AGENTS_REDACT_SECONDS=1 findings_to acme/pubrepo "$1" "$words" && f_left_out 'did not finish in 1 s'; }
findings_row row_check_unfinished "a check that does not finish in time leaves the words out"
findings_mutant row_check_unfinished 's/devloop_bounded "$secs" //'

# 2e. --reviewed-head: a lane the queue builds on another one has no stamp when its receipt is posted, only the tip it was built from has
rh_stamp() { # <sha> <words>: a stamp for that head whose report holds one older fault
    printf '## review-correctness -- FIX7 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n### Older faults\n- O1 %s -- a.c:1 -- Proof: x -- Fix: y\n' \
        "$(printf '%s' "$1" | cut -c1-7)" "$2" > "$tmp/rv.md"
    (cd "$work" && "$rsx" write --head "$1" --base main --card FIX7 --pass correctness="$tmp/rv.md") > "$tmp/f.md" 2>&1
}
rh_build() { # <receipt.sh> <words of the reviewed head's stamp, or none> [words of the head's own]
    rm -f "$work/.claude/.pr-checks/review-$l_sha.json" "$work/.claude/.pr-checks/review-$h_sha.json"
    [ -z "$2" ] || rh_stamp "$l_sha" "$2" || return 1
    [ -z "${3:-}" ] || rh_stamp "$h_sha" "$3" || return 1
    (cd "$work" && KANBAN_SOURCE=files "$1" build FIX7 --pr 43 --branch lane-h --head "$h_sha" --reviewed-head "$l_sha" --md) > "$tmp/f.md" 2>&1
}
row_reviewed_only() {
    f_with=rh_build findings_to acme/pubrepo "$1" "acme/secret-app#4 loses its file" || return 1
    [ "$(findings_part | grep -v '^$' | head -1)" = "From the review of $rv7, before the merge queue rebuilt this change." ] || return 1
    f_has '    - O1 [redacted]#4 loses its file -- a.c:1 -- Proof: x -- Fix: y' && ! f_has secret-app && ! f_has 'No review stamp' && ! f_has 'review stamp: '
}
findings_row row_reviewed_only "with a stamp on the reviewed head only, its words are shown, checked for private names, and the first line names that commit"
findings_mutant row_reviewed_only 's/ --head "$rs_head"/ --head "$head_sha"/'
findings_mutant row_reviewed_only 's/_rc_findings "$rs_text" "$rs_head" "$rs_note"/_rc_findings "$rs_text" "$rs_head"/'
row_reviewed_both() {
    rh_build "$1" "on the reviewed head" "on its own head" && f_has '- O1 on its own head' && ! f_has 'on the reviewed head' && ! f_has 'From the review of' && f_has 'review stamp: correctness=CLEAN'
}
# 2f. The search for the same fault elsewhere: the receipt shows the search and the number of rows for each answer, never a row. The fixture's
# line 1 of src/a.txt is `a`; lane-l adds a line behind it, so a hit on it counts.
places_build() { # <receipt.sh> <search> [build options...]; $places_old: the words of an older fault
    local at="$1" find="$2" words="${places_old:-}" h="$l_sha"; shift 2
    rm -f "$work/.claude/.pr-checks/review-$l_sha.json" "$work/.claude/.pr-checks/review-$h_sha.json" "$work/.claude/.pr-checks/reviews/"*-places.tsv
    (cd "$work" && "$rsx" places FIX7 --head "$l_sha" --base main --search "$find" -- src kanban) > "$tmp/f.md" 2>&1 || return 1
    sed 's/^\(src.*\)$/\1safe: ROWWORD acme\/secret-app/' "$work/.claude/.pr-checks/reviews/$l_sha-places.tsv" > "$tmp/pl.tsv" && cp "$tmp/pl.tsv" "$work/.claude/.pr-checks/reviews/$l_sha-places.tsv"
    printf '## review-correctness -- FIX7 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n%s\n' "$rv7" "${words:+### Older faults
- O1 $words -- a.c:1 -- Proof: x -- Fix: y}" > "$tmp/rv.md"
    (cd "$work" && "$rsx" write --head "$l_sha" --base main --card FIX7 --pass correctness="$tmp/rv.md") > "$tmp/f.md" 2>&1 || return 1
    case "$*" in (*--reviewed-head*) h="$h_sha" ;; esac
    (cd "$work" && KANBAN_SOURCE=files "$at" build FIX7 --pr 42 --branch lane-l --head "$h" --md "$@") > "$tmp/f.md" 2>&1
}
places_words="Older faults and Notes, and the search for the same fault elsewhere"
places_part() { sed -n "/^### $places_words\$/,\$p" "$tmp/f.md" | sed 1d; }
row_places_shown() {
    f_with=places_build findings_to acme/privrepo "$1" '^a$|#.*own card' || return 1
    places_part > "$tmp/f.part"
    grep -qxF '    same places:' "$tmp/f.part" && grep -qxF "    search on $(git -C "$work" rev-parse main | cut -c1-7): ^a\$|#.*own card" "$tmp/f.part" && grep -qxF '    in: src' "$tmp/f.part" && grep -qxF '    in: kanban' "$tmp/f.part" \
        && grep -qxF '    2 place(s): 0 fixed, 1 safe, 0 held by a test, 0 with a card, 1 without an answer; not checked: 0' "$tmp/f.part" && ! f_has ROWWORD && ! f_has "the receipt's own card'"
}
findings_row row_places_shown "in a repository known to be private the receipt holds the search, its paths and the number of rows for each answer, and no text of a row"
findings_mutant row_places_shown 's/^        (\*"same places".*/        (nothing) ;;/'
# a private name written as an expression passes the check for names, so where everybody may read it only the counts are shown
row_places_public() {
    local to
    for to in acme/pubrepo acme/unknown; do
        places_old="acme/secret-app#4 loses its file" f_with=places_build findings_to "$to" "$1" '^a$|acme/secret.app|secret\-app' || return 1
        places_part > "$tmp/f.part"
        f_has '- O1 [redacted]#4 loses its file' && grep -qxF '    same places:' "$tmp/f.part" && grep -qF '    1 place(s): 0 fixed, 1 safe' "$tmp/f.part" \
            && [ "$(grep -cxF '    the search stands in the stamp on the machine that wrote it' "$tmp/f.part")" = 1 ] || return 1
        ! f_has '^a$' && ! f_has 'search on' && ! f_has 'in: src' && ! f_has 'in: kanban' && ! grep -q 'secret.*app' "$tmp/f.md" || return 1
    done
}
findings_row row_places_public "unless the repository is known to be private the receipt shows the counts and where the search stands, neither the expression nor its paths"
findings_mutant row_places_public 's/^            $1 == "same places" \&\& $2 != "S" {/            0 {/'
row_places_checked() {
    # a pattern of risk.secretPatterns; a private key's header does not take the lines behind it along
    f_with=places_build findings_to acme/privrepo "$1" '^a$|acme/secret-app|AKIA''ABCDEFGHIJKLMNOP|-----BEGIN RSA PRIVATE'' KEY-----' || return 1
    f_has ': ^a$|acme/secret-app|[redacted]' && ! f_has AKIA && ! f_has 'BEGIN RSA' && f_has '    in: src' && f_has '    1 place(s): 0 fixed, 1 safe' || return 1
    # the same behind the syntax of an expression: no pattern finds it there, so the whole search goes; the counts and the paths stay
    local find
    for find in 'password *= *' 'password[[:space:]]*=[[:space:]]*' 'password\s*=\s*' 'password {0,2}= ?' 'password\ \=\ '; do
        f_with=places_build findings_to acme/privrepo "$1" "^a\$|${find}Tr0ub4dor3""xyzzy" || return 1
        grep -qxE '    search on [0-9a-f]{7}: \[redacted\]' "$tmp/f.md" && ! f_has Tr0ub && ! f_has '^a$' && f_has '    in: src' && f_has '    1 place(s): 0 fixed, 1 safe' || return 1
    done
    MAXINE_AGENTS_RISK_SECRETPATTERNS='[]' f_with=places_build findings_to acme/privrepo "$1" '^a$|-----BEGIN\ RSA\ PRIVATE'' KEY-----' && f_has ': [redacted]' && ! f_has 'BEGIN' || return 1
    # an expression without one stays as it was written
    f_with=places_build findings_to acme/privrepo "$1" '^a$|password *= *[A-Z]|x\.y' && f_has ': ^a$|password *= *[A-Z]|x\.y'
}
findings_row row_places_checked "a credential in the search is replaced, also one that stands behind the syntax of an expression"
findings_mutant row_places_checked 's/ s\/\\\\(\.)\/$1\/g;//'
findings_mutant row_places_checked 's/ s\/ (?:\[.*\/ \/g }$/ }/'
findings_mutant row_places_checked 's/ = grep { $bare.*PRIVATE KEY.*/;/'
row_places_inert() {
    rm -f "$tmp/ran"
    f_with=places_build findings_to acme/privrepo "$1" "^a\$|\`touch $tmp/ran\`|</sub> \$(touch $tmp/ran) @octocat | [|] | <img src=x>|### x" || return 1
    [ ! -e "$tmp/ran" ] && [ "$(grep -c '^### ' "$tmp/f.md")" = 1 ] && ! places_part | grep -v '^$' | grep -qv '^    ' && f_has '@ octocat | [|] | <img'
}
findings_row row_places_inert "a hostile search runs nothing and stays one line of the indented block"
row_places_unchecked() {
    PATH="$rdbin:$PATH" f_with=places_build findings_to acme/pubrepo "$1" '^a$' || return 1
    ! f_has '^a$' && ! f_has '### ' && tail -1 "$tmp/f.md" | grep -q "^$places_words are left out: .*exit code 3"
}
findings_row row_places_unchecked "a check that fails leaves the search out as well, and says so"
row_places_reviewed() {
    places_build "$1" '^a$' --reviewed-head "$l_sha" && [ "$(places_part | grep -v '^$' | head -1)" = "From the review of $rv7, before the merge queue rebuilt this change." ] && f_has '    1 place(s): 0 fixed, 1 safe'
}
none_build() { # <receipt.sh> <reason>
    printf '## review-correctness -- FIX7 @ %s\nVerdict: CLEAN\n### Blockers\n### Important\n' "$rv7" > "$tmp/rv.md"
    (cd "$work" && "$rsx" write --head "$l_sha" --base main --card FIX7 --no-search "$2" --pass correctness="$tmp/rv.md") > "$tmp/f.md" 2>&1 || return 1
    (cd "$work" && KANBAN_SOURCE=files "$1" build FIX7 --pr 42 --branch lane-l --head "$l_sha" --md) > "$tmp/f.md" 2>&1
}
row_places_none() {
    local to
    f_with=none_build findings_to acme/privrepo "$1" 'the `text` of | one message' && f_has '    no search: the `text` of | one message' && f_has "### $places_words" && ! f_has 'place(s)' || return 1
    f_with=none_build findings_to acme/privrepo "$1" 'password\ = Tr0ub4dor3''xyzzy' && f_has '    no search: [redacted]' && ! f_has Tr0ub || return 1
    for to in acme/pubrepo acme/unknown; do
        f_with=none_build findings_to "$to" "$1" 'only in secret.app' && ! f_has 'only in' && f_has '    no search was made: a reason was given, and it stands in the stamp on the machine that wrote it' || return 1
    done
}
git -C "$work" remote set-url origin "$origin"
findings_row row_reviewed_both "a head with a stamp of its own shows its own words, not the reviewed head's"
findings_mutant row_reviewed_both 's/if \[ -z "$rsj" \] \&\& \[ -n "$reviewed" \]/if [ -n "$reviewed" ]/'
findings_row row_places_reviewed "a head that the queue built on another lane shows the search of the reviewed head"
findings_row row_places_none "a change stamped without a search shows the reason in a repository known to be private, elsewhere only that one was given"
findings_mutant row_places_none 's/^            $1 == "same places" \&\& $2 != "S" {/            $1 == "same places" \&\& $2 == "Q" {/'
git -C "$work" remote set-url origin "$origin"
row_reviewed_neither() {
    rh_build "$1" "" && [ "$(tail -1 "$tmp/f.md")" = 'No review stamp for this head, so no older faults or Notes are shown.' ] && ! f_has 'From the review of' && ! f_has '### '
}
findings_row row_reviewed_neither "with a stamp on neither head the receipt says so, as without the option"
findings_mutant row_reviewed_neither 's/ \&\& (cd "$root" \&\& "$_rc_dir\/review-stamp.sh" show --head "$reviewed" [^)]*)//'
rm -f "$work/.claude/.pr-checks/review-$l_sha.json" "$work/.claude/.pr-checks/review-$h_sha.json"

# 3. build (H branch): approver human-required, stamp missing for that head
out=$(run build FIX7 --pr 43 --branch lane-h --head "$h_sha")
j=$(cat "$out")
report "H change: tier H recorded" "$([ "$(jfield tier "$j")" = "H" ] && echo 0 || echo 1)"
report "H change: merge=human recorded" "$([ "$(jfield merge "$j")" = "human" ] && echo 0 || echo 1)"
report "H change: approver is human-required" "$([ "$(jfield approver "$j")" = "human-required" ] && echo 0 || echo 1)"
case "$(jfield stamp "$j")" in
    missing|stale*) report "H change: stamp reported missing/stale for an unstamped head" 0 ;;
    *) report "H change: stamp must read missing or stale for an unstamped head (got '$(jfield stamp "$j")')" 1 ;;
esac
report "H change: --approver override respected" "$([ "$(jfield approver "$(cat "$(run build FIX7 --pr 43 --branch lane-h --head "$h_sha" --approver human:alice)")")" = "human:alice" ] && echo 0 || echo 1)"

# 4. not gitignored -> nothing persisted, markdown printed with a notice
out=$(cd "$work" && env -u RECEIPT_DIR KANBAN_SOURCE=files "$rcpt" build FIX7 --pr 1 --branch lane-l --head "$l_sha" 2>&1); rc=$?
report "un-inited repo: build still exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "un-inited repo: notice names the gitignore gap" "not gitignored" "$out"
check_contains "un-inited repo: the markdown is still printed" "## Evidence receipt" "$out"
[ ! -d "$work/.claude/.receipts" ] && report "un-inited repo: nothing written under .claude/.receipts" 0 \
    || report "un-inited repo: must not dirty the tree" 1
printf '.claude/.receipts/\n' > "$work/.gitignore"
out=$(cd "$work" && env -u RECEIPT_DIR KANBAN_SOURCE=files "$rcpt" build FIX7 --pr 1 --branch lane-l --head "$l_sha" 2>&1)
[ -f "$work/.claude/.receipts/FIX7-$(printf '%s' "$l_sha" | cut -c1-7).json" ] \
    && report "gitignored repo: receipt persisted under .claude/.receipts" 0 \
    || report "gitignored repo: expected the receipt under .claude/.receipts (out=$out)" 1
rm -rf "${work:?}/.claude/.receipts" "${work:?}/.gitignore"

# 5. sample: deterministic, rate-driven
a=$(run sample FIX7 --head "$l_sha" --tier L); ra=$?
b=$(run sample FIX7 --head "$l_sha" --tier L); rb=$?
[ "$ra" = "$rb" ] && [ "$a" = "$b" ] && report "sample is deterministic for the same inputs" 0 || report "sample must be deterministic ($a / $b)" 1
(cd "$work" && MAXINE_AGENTS_RISK_SAMPLERATE_L=100 "$rcpt" sample FIX7 --head "$l_sha" --tier L >/dev/null 2>&1); report "rate 100 always samples (rc 0)" "$([ "$?" -eq 0 ] && echo 0 || echo 1)"
(cd "$work" && MAXINE_AGENTS_RISK_SAMPLERATE_L=0 "$rcpt" sample FIX7 --head "$l_sha" --tier L >/dev/null 2>&1); report "rate 0 never samples (rc 1)" "$([ "$?" -eq 1 ] && echo 0 || echo 1)"
out=$(cd "$work" && MAXINE_AGENTS_RISK_SAMPLERATE_M=100 "$rcpt" sample FIX7 --head "$l_sha" --tier M 2>&1)
check_contains "sample reports tier, decision, rate and roll" "tier=M sampled=true (rate 100%" "$out"
out=$(run sample FIX7 --head "$h_sha" --tier H 2>&1); rc=$?
report "H is never sampled (already human-gated; default rate 0)" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

# 6. file-sample: an owner-gated card, idempotent, owner fallback
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_PULLMODE_OWNER=alice "$rcpt" file-sample FIX7 42 2>&1); rc=$?
report "file-sample exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "file-sample reports the owner gate (pullMode.owner fallback)" "gated manual:alice" "$out"
card=$(ls "$work"/kanban/backlog/SAMPLE-FIX7*.md 2>/dev/null | head -1)
[ -n "$card" ] && report "SAMPLE-FIX7 landed in backlog (files mode)" 0 || report "expected kanban/backlog/SAMPLE-FIX7*.md" 1
check_contains "the card is gated manual:<owner>" 'gate: "manual:alice"' "$(cat "$card" 2>/dev/null)"
check_contains "the card names the PR" "PR #42" "$(cat "$card" 2>/dev/null)"
check_contains "the card asks for a decision, not a code read" "DECISION, not a code read" "$(cat "$card" 2>/dev/null)"
n_before=$(ls "$work"/kanban/backlog/SAMPLE-FIX7*.md 2>/dev/null | wc -l | tr -d ' ')
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_PULLMODE_OWNER=alice "$rcpt" file-sample FIX7 42 2>&1)
n_after=$(ls "$work"/kanban/backlog/SAMPLE-FIX7*.md 2>/dev/null | wc -l | tr -d ' ')
[ "$n_before" = "$n_after" ] && report "re-filing the same sample is a no-op (slug-id mode)" 0 || report "file-sample must be idempotent" 1
out=$(cd "$work" && KANBAN_SOURCE=files MAXINE_AGENTS_RISK_SAMPLEOWNER=bob "$rcpt" file-sample FIX8 44 2>&1)
check_contains "risk.sampleOwner wins over pullMode.owner" "gated manual:bob" "$out"

# 7. attach: silent skip without gh; a pr comment with the fake gh
out=$(run attach FIX7 42); rc=$?
[ "$rc" -eq 0 ] && report "attach without gh exits 0" 0 || report "attach must not fail without gh" 1
check_contains "attach without gh says skipped" "skipped (gh absent)" "$out"
gh_bin="$tmp/gh-bin"; gh_state="$tmp/gh-state"
make_fake_gh "$gh_bin" "$gh_state" >/dev/null
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$rcpt" attach FIX7 42 2>&1); rc=$?
report "attach with gh exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q '^pr comment 42 --body-file ' "$gh_state/calls.log" 2>/dev/null \
    && report "attach posts the receipt markdown as a PR comment" 0 \
    || report "expected a 'pr comment 42 --body-file' call (calls: $(cat "$gh_state/calls.log" 2>/dev/null))" 1
check_contains "attach reports the PR" "attached to PR #42" "$out"

# 7b. #211: on a fork gh's default repo is the PARENT, so attach pins
# -R <origin slug> (the CODE repo). A failure names the repo it tried and
# gh's first stderr line instead of a bare "(offline?)". An origin that names
# no remote repo (a local path) keeps today's unpinned call.
git -C "$work" remote set-url origin "https://github.com/fork-owner/proj.git"
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$rcpt" attach FIX7 41 2>&1); rc=$?
report "attach on a fork exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
grep -q '^pr comment 41 -R fork-owner/proj --body-file ' "$gh_state/calls.log" 2>/dev/null \
    && report "attach pins -R fork-owner/proj (origin slug)" 0 \
    || report "expected 'pr comment 41 -R fork-owner/proj --body-file' (calls: $(cat "$gh_state/calls.log" 2>/dev/null))" 1
check_contains "attach on a fork reports the PR" "attached to PR #41" "$out"
gh_failbin="$tmp/gh-failbin"; mkdir -p "$gh_failbin"
cat > "$gh_failbin/gh" <<'GHEOF'
#!/bin/sh
echo "$*" >> "$FAKE_GH_LOG"
echo "GraphQL: Could not resolve to a PullRequest with the number of 41. (repository.pullRequest)" >&2
echo "second line of noise" >&2
exit 1
GHEOF
chmod +x "$gh_failbin/gh"
out=$(cd "$work" && FAKE_GH_LOG="$tmp/gh-fail.log" PATH="$gh_failbin:$PATH" "$rcpt" attach FIX7 41 2>&1); rc=$?
report "a failed attach still exits 0 (best-effort)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check_contains "failure names the PR and the repo it tried" "attach to PR #41 in fork-owner/proj failed: GraphQL: Could not resolve to a PullRequest" "$out"
case "$out" in *"second line of noise"*) report "failure shows only gh's first stderr line" 1 ;; *) report "failure shows only gh's first stderr line" 0 ;; esac
case "$out" in *"offline?"*) report "failure no longer says only (offline?)" 1 ;; *) report "failure no longer says only (offline?)" 0 ;; esac
check_contains "failure still says where the receipt is kept" "receipt kept at" "$out"
git -C "$work" remote set-url origin "$tmp/some/local/path.git"
: > "$gh_state/calls.log"
out=$(cd "$work" && FAKE_GH_STATE_DIR="$gh_state" PATH="$gh_bin:$PATH" "$rcpt" attach FIX7 41 2>&1)
grep -q '^pr comment 41 --body-file ' "$gh_state/calls.log" 2>/dev/null \
    && report "an origin with no repo slug keeps the unpinned call (no -R)" 0 \
    || report "expected an unpinned 'pr comment 41 --body-file' (calls: $(cat "$gh_state/calls.log" 2>/dev/null))" 1
git -C "$work" remote set-url origin "$origin"

# 8. digest
out=$(run digest --days 30)
check_contains "digest lists the receipt" "FIX7" "$out"
check_contains "digest counts held vs auto" "held for a human" "$out"
out=$(run digest --since 2999-01-01T00:00:00Z)
check_contains "digest with a future cutoff lists nothing" "0 receipt(s)" "$out"

# 9. usage errors
(cd "$work" && "$rcpt" >/dev/null 2>&1); report "no command -> exit 2" "$([ "$?" -eq 2 ] && echo 0 || echo 1)"
(cd "$work" && "$rcpt" build >/dev/null 2>&1); report "build without a card -> exit 2" "$([ "$?" -eq 2 ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
if [ "$fail" -eq 0 ]; then
    echo "check-receipt: ok"
    exit 0
fi
echo "check-receipt: $fail check(s) FAILED" >&2
exit 1
