#!/bin/bash
# tests/check-deny-reviewer-mutation.sh -- selftest of how plugins/maxine-agents/hooks/deny-reviewer-mutation.sh
# is wired, when it acts, and what a line that names a loop script may do. Its other deny rules are covered
# by tests/check-review-agents.sh.
#
#   1. hooks/hooks.json registers it under PreToolUse with matcher Bash (an agent file's `hooks:` is
#      ignored for a plugin agent, so that is the only place it runs).
#   2. Through that registered command string: a payload whose agent_type names one of the plugin's
#      four read-only agents, bare or plugin-prefixed, is denied for git push / git commit / gh pr merge.
#   3. The same command with no agent_type, or another agent's type, exits 0 with empty stdout and stderr.
#   4. That pass-through spawns no subprocess: it still holds with PATH set to an empty directory.
#   5. No agent file under agents/ carries a `hooks:` block.
#   6. LOOP679: a line that names a loop script passes only when it does nothing but read (one row per
#      class of command), a line that names none keeps its scratch writes, and mutants pin the rules.
#      LOOP684: each name on a line needs its own read-only verb, a name is found through quotes and
#      backslashes, a brace list that can make a `..` is no scratch path, and >&file is a write.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
hooks_json="$plugin_root/hooks/hooks.json"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-deny-reviewer.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}

# ---------------------------------------------------------------------------
# 1. Registered in hooks.json under PreToolUse / Bash.
# ---------------------------------------------------------------------------
# Prints "<event>|<matcher>|<command string, JSON-unescaped>" for each command naming the hook.
reg=$(awk '
    /^    "[A-Za-z]+": \[/ { ev = $1; gsub(/[":]/, "", ev); m = "" }
    /"matcher":/ { m = $0; sub(/.*"matcher":[[:space:]]*"/, "", m); sub(/".*/, "", m) }
    /"command":.*deny-reviewer-mutation\.sh/ {
        c = $0; sub(/.*"command":[[:space:]]*"/, "", c); sub(/"[[:space:]]*,?[[:space:]]*$/, "", c)
        gsub(/\\"/, "\"", c); print ev "|" m "|" c
    }' "$hooks_json")
case "$reg" in
    ("PreToolUse|Bash|"*) report "hooks.json registers deny-reviewer-mutation.sh under PreToolUse / Bash" 0 ;;
    (*) report "hooks.json must register deny-reviewer-mutation.sh under PreToolUse / Bash (got [$reg])" 1 ;;
esac
[ "$(printf '%s\n' "$reg" | grep -c .)" -eq 1 ] && report "it is registered exactly once" 0 \
    || report "it must be registered exactly once (got [$reg])" 1
cmdstr="${reg#*|*|}"
[ -n "$cmdstr" ] || cmdstr='"${CLAUDE_PLUGIN_ROOT}/hooks/deny-reviewer-mutation.sh"'

# ---------------------------------------------------------------------------
# 2-4. Run the registered command string as the host would (a shell, plugin root exported).
# ---------------------------------------------------------------------------
work="$tmp/work"
make_fixture_repo "$work"
emptybin="$tmp/emptybin"; mkdir -p "${emptybin:?}"
run_root="$plugin_root"     # section 6 points it at a mutated copy of the hook

# hook_run <agent_type or -> <command> [path]: sets rc, out (stdout), err (stderr)
hook_run() {
    local at="$1" c="$2" p="${3:-$PATH}" pl
    if [ "$at" = - ]; then
        pl=$(printf '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$c" "$work")
    else
        pl=$(printf '{"session_id":"s","agent_id":"a1","agent_type":"%s","tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$at" "$c" "$work")
    fi
    printf '%s' "$pl" > "${tmp:?}/payload"
    (cd "$work" && CLAUDE_PLUGIN_ROOT="$run_root" PATH="$p" /bin/bash -c "$cmdstr" \
        < "${tmp:?}/payload" > "${tmp:?}/out" 2> "${tmp:?}/err")
    rc=$?
    out=$(cat "${tmp:?}/out"); err=$(cat "${tmp:?}/err")
}

for at in review-correctness review-security review-spec plan-critic \
          maxine-agents:review-correctness renamed-plugin:plan-critic; do
    for c in "git push origin HEAD" "git commit -m x" "gh pr merge 12 --squash"; do
        hook_run "$at" "$c"
        if [ "$rc" -eq 2 ] && [ -n "$err" ]; then report "agent_type=$at: '$c' is denied" 0
        else report "agent_type=$at: '$c' must be denied (rc=$rc err=$err)" 1; fi
    done
done
hook_run review-spec "git diff origin/main...HEAD"
[ "$rc" -eq 0 ] && [ -z "$out$err" ] && report "agent_type=review-spec: a read passes silently" 0 \
    || report "agent_type=review-spec: a read must pass silently (rc=$rc out=$out err=$err)" 1

for at in - general-purpose Explore other-plugin:reviewer review-spec-extra maxine-agents:review; do
    for c in "git push origin HEAD" "git commit -m x" "gh pr merge 12 --squash"; do
        hook_run "$at" "$c"
        [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] && report "agent_type=$at: '$c' passes silently" 0 \
            || report "agent_type=$at: '$c' must exit 0 with no output (rc=$rc out=$out err=$err)" 1
        hook_run "$at" "$c" "$emptybin"
        [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ] && report "agent_type=$at, empty PATH: '$c' passes silently (no subprocess)" 0 \
            || report "agent_type=$at, empty PATH: the pass-through must run no external command (rc=$rc out=$out err=$err)" 1
    done
done
# A reviewer type spelled inside the command string is not the payload's agent_type.
hook_run general-purpose 'echo \"agent_type\":\"review-spec\"; git push'
[ "$rc" -eq 0 ] && [ -z "$out$err" ] && report "an agent_type spelled inside the command does not trigger the guard" 0 \
    || report "an agent_type inside the command must not trigger the guard (rc=$rc err=$err)" 1
[ ! -f "$work/.claude/.plugin-hook-heartbeat.jsonl" ] && report "the pass-through writes nothing" 0 \
    || report "the pass-through must not write a heartbeat" 1

# ---------------------------------------------------------------------------
# 5. No agent file carries a hooks: block (the field is ignored for plugin agents).
# ---------------------------------------------------------------------------
for a in "$plugin_root"/agents/*.md; do
    fm=$(awk 'NR==1{next} /^---[ \t]*$/{exit} {print}' "$a")
    if printf '%s\n' "$fm" | grep -q '^hooks:'; then
        report "agents/${a##*/} carries no hooks: block" 1
    else
        report "agents/${a##*/} carries no hooks: block" 0
    fi
done

# ---------------------------------------------------------------------------
# 6. Lines that name a loop script (LOOP679). One row each: <verdict> <label> <command>. In a command @Q, @C,
#    @L and @S stand for the paths of merge-queue.sh, claim-card.sh, swarm-lane.sh and review-stamp.sh, and
#    @M for the command that makes a scratch folder; \n, \t and \\ are escapes.
#    The commands are only parsed by the hook, never run.
# ---------------------------------------------------------------------------
cat > "${tmp:?}/rows" <<'ROWS'
allow  card-git-diff      git diff origin/main...HEAD -- @Q
allow  card-grep          grep -n push @Q
allow  card-selftest      timeout 600 /bin/bash tests/check-merge-queue.sh
allow  card-awk-ge        awk 'NR >= 300 && NR <= 340 || /x/ {print NR": "$0}' @Q
allow  awk-ge-no-name     awk 'NR>=10 && NR<=20' README.md
allow  card-guarded-write T=$(@M) && T=$(cd "${T:?}" && pwd -P) && git diff A...B > "${T:?}/d"
allow  guarded-write      T=/private/tmp/r; git diff A...B > "${T:?}/d"
allow  card-chmod         T=$(@M); chmod +x "${T:?}/mq.sh"
allow  read-git-show      git show HEAD:@Q | sed -n '10,40p'
allow  read-git-log       git --no-pager log --oneline -5 -- @Q
allow  read-git-blame     git -C /private/tmp/co blame -L 10,40 @Q
allow  read-git-grep      git grep -n push -- @Q
allow  read-sed           sed -n '/^main() {/,/^}/p;$p' @Q
allow  read-awk-F         awk -F ':' '$2 >= 5 {print $1}' @Q
allow  read-cat           cat @Q 2>/dev/null | wc -l
allow  read-head-tail     head -50 @C; tail -n 20 @L
allow  read-diff-ls       ls -l @Q && diff -u @Q /tmp/base.sh
allow  read-echo          echo '== merge-queue.sh'\ngrep -c "merge-queue.sh" README.md 2>&1 || echo none >/dev/null
allow  read-tilde-inside  git diff HEAD~1 -- @Q
allow  read-prefix        T=$(@M) && export TMPDIR=$T && grep -n x @Q
allow  read-prefix-quoted T=$(@M) && export TMPDIR="$T" && git diff HEAD -- @Q
allow  read-cd-temp       cd /var/folders/a/b/T/review-X && git diff A...B -- @Q
refuse run-queue          @Q process-one
refuse run-claim          @C claim FIX1
refuse run-lane           @L set FIX1 phase=gate
refuse run-bash           bash @Q process-one
refuse run-sh             cat a; sh @Q process-one
refuse run-env            env A=1 @Q process-one
refuse run-quoted         'plugins/maxine-agents/scripts/merge-queue.sh' process-one
refuse run-quoted-cat     cat a; 'cat' @Q
refuse run-timeout        timeout 5 cat @Q
refuse run-pipe           cat @Q | bash
refuse run-background     cat a & cat @Q
refuse planted-file       git show HEAD:@Q > /tmp/tests/check-a.sh; bash /tmp/tests/check-a.sh
refuse input-redirect     READNULLCMD=bash; < @Q
refuse number-glob        cat<1-9>/tmp/a @Q
refuse glob               cat plugins/maxine-agents/scripts/merge-queue.sh*
refuse test-t             test -t 'path[1]=5'; cat @C claim FIX1
refuse assignment         path=/tmp/evil; cat @Q process-one
refuse for-loop           for f do @Q process-one; done
refuse here-string        cat <<< '@Q process-one'
refuse scratch-write      cat @Q > /tmp/x.sh
refuse time-o             /usr/bin/time -o @Q cat a
refuse arithmetic         echo $((path[$(@Q drain)1]))
refuse arithmetic-word    X=@Q; printf %d 'psvar[$($X process-one)1]'
refuse alias-dir-status   cat @Q; git -C '/Volumes/Macintosh HD/private/tmp/x' status
refuse alias-dir-bash     cat @Q; bash /System/Volumes/Data/private/tmp/x/tests/check-a.sh
refuse no-index           git -C /System/Volumes/Data/private/tmp/x diff --no-index /dev/null @Q
refuse no-index-dashes    git diff --no-index -- /dev/null @Q
refuse git-diff-no-dashes git -C /private/tmp/co diff @Q
refuse git-output         git log --outp README.md -- @Q
refuse git-output-quoted  git diff A...B '--output=README.md' -- @Q
refuse git-ext-diff       git diff --ext-diff -- @Q
refuse git-textconv       git show --textconv HEAD:@Q
refuse git-grep-pager     git grep -nObash push -- @Q
refuse git-grep-pager-O   git grep -Obash x -- @Q
refuse git-grep-pager-l   git grep --open-files-in-pager=bash push -- @Q
refuse git-config         git -c diff.external=bash diff -- @Q
refuse sed-exec           sed -n '1p;1e' @Q
refuse sed-write          sed -n '/a/w README.md' @Q
refuse sed-no-n           sed '1e @Q process-one' a
refuse sed-late-option    sed -n 1p --file=x.sed @Q
refuse awk-system         awk 'BEGIN{system("@Q")}'
refuse awk-pipe           awk '{print | "sh"}' @Q
refuse awk-getline        awk 'BEGIN{while((getline l < "a")) print l}' @Q
refuse awk-at             awk '@load "x"; 1' @Q
refuse awk-write          awk '$1 >= 2 {print > "README.md"}' @Q
refuse awk-file           awk -f x.awk @Q
refuse awk-quoted-option  awk '-f' @Q
refuse awk-operand        awk '1' OFS='|' @Q
refuse grep-long          grep --file=a @Q
refuse diff-o             diff -o x @Q
refuse cd-late            cat a; cd /tmp/x; cat @Q
refuse cd-two             cd /tmp /private/tmp; cat @Q
refuse open-quote         cat @Q 'a
refuse tilde              cat @Q; cat ~/x
refuse equals             cat @Q =cat
refuse tilde-after-quote  awk ""~+ @Q
refuse equals-after-quote cat @Q ""=cat
refuse tilde-after-equals awk a=~+/'' @Q
refuse quoted-expansion   echo "$(@Q drain)"
refuse quoted-backtick    echo "`@Q drain`"
refuse control-char       cat @Q\r
refuse other-device       cat @Q 2>/dev/nullx
refuse named-chmod        @L get FIX1; chmod +x /tmp/a
refuse named-guarded      @L get FIX1; T=$(@M); T=$(cd "${T:?}" && pwd -P); echo x > "${T:?}/d"
allow  named-read-verb    @L get FIX1
refuse chmod-tree         chmod +x scripts/a.sh
refuse chmod-mode-only    ls scripts | xargs chmod +x 2>/dev/null
refuse chmod-xargs        ls scripts | xargs chmod +x /tmp/a
refuse chmod-brace        chmod +x /tmp/{a,../etc/x}
refuse chmod-reference    chmod +x /tmp/a --reference=/tmp/b
refuse guarded-tree       T=$HOME; echo x > "${T:?}/d"
refuse ge-target          cat a >=out
allow  verb-pipe          @L get FIX1 2>&1 | head -5
allow  verbs-only         @C list; @L active && @C check FIX1\n@L get FIX1
allow  verb-loop          for i in FIX1 FIX2; do @L get "$i"; done
allow  verb-and-read      @L get FIX1 | grep -n merge-queue.sh; git diff A...B -- @Q
refuse verb-then-queue    @L get FIX1; @Q process-one
refuse verb-then-line     plugins/maxine-agents/scripts/receipt.sh digest --days 1\n@C claim FIX1
refuse verb-same-script   @C check FIX1 && @C claim FIX1
refuse verb-of-another    @C check FIX1 && @L check FIX1
refuse verb-substitution  @L get "$(@Q drain)"
refuse stamp-write        @S write --head abc --base def --pass correctness=/tmp/r.md
refuse stamp-amend        @S amend --head abc --from def --accepted 'correctness:I1: fixed in abc1234'
refuse stamp-places       @S places FIX1 --search x -- tests
refuse stamp-check-write  @S check --head abc; @S write --head abc --base def
allow  stamp-check        @S check --head abc --base def --card FIX1
allow  stamp-show         @S show --head abc --findings | head -5
allow  stamp-heading      @S heading --head abc --pass correctness:I1
allow  stamp-rounds       @S rounds FIX1
allow  stamp-selftest     timeout 600 /bin/bash tests/check-review-stamp.sh
allow  split-read         cat plugins/maxine-agents/scripts/'merge-queue'.sh | head -5
allow  split-verb         "plugins/maxine-agents/scripts/swarm-lane.sh" get FIX1
allow  pattern-dot        grep -rn 'merge-queue\\.sh' tests/*.sh | sort
allow  pattern-dot-loop   cd "$W" && for f in tests/*.sh; do grep -cE "kanban\\.sh|merge-queue\\.sh" "$f"; done
allow  pattern-dot-note   # it's every caller of the queue\ngrep -rn 'merge-queue\\.sh' tests/*.sh
allow  pattern-dot-subst  n="$(grep -c 'merge-queue\\.sh' "$W/a.sh")"; echo "$n"
allow  pattern-dot-heredoc cat <<'E'\nit's\nE\ngrep -c 'merge-queue\\.sh' "$W/a.sh"
refuse split-quotes       plugins/maxine-agents/scripts/'merge-queue'.sh process-one
refuse split-backslash    merge-queu\\e.sh process-one
refuse split-dot          merge-queue\\.sh process-one
refuse split-dollar-quote merge-queu$''e.sh process-one
refuse split-glued-option bash -c'merge-queue.sh process-one'
refuse split-line-join    merge-\\\nqueue.sh process-one
refuse split-after-verb   @L get FIX1; "merge-queue".sh process-one
refuse name-in-capitals   plugins/maxine-agents/scripts/Merge-Queue.sh process-one
allow  brace-variable     T=/tmp/r; mkdir -p "${T:?}/a" ${T}/b; echo x > "${T:?}/a/{}.log"
allow  brace-xargs        ls tests | xargs -I{} sh -c 'cat tests/{} > /tmp/r/{}.log'
allow  brace-plain        mkdir -p /tmp/x/{a,b}; rm -rf /tmp/x/{a.txt,b.txt}; touch /tmp/x.{log,txt}
allow  brace-dots         mkdir -p /tmp/x/.claude/{.a,b}; rm /tmp/x/{a,b}.{log,txt} /tmp/x/{1..3}.txt
refuse brace-rm           rm /tmp/{a,../etc/x}
refuse brace-dot-after    rm /tmp/{a,.}./etc/x
refuse brace-dot-before   rm /tmp/.{.,a}/etc/x
refuse brace-range        rm /tmp/{-..0}{-..0}/etc/x
refuse brace-cut          rm /tmp/{a,'b;c',../etc/x}
refuse brace-cut-nested   rm /tmp/{a,{b,c},'d;e',../../etc/x}
refuse brace-cut-variable rm /tmp/{a,${b},'d;e',../../etc/x}
refuse brace-tee          echo x | tee /tmp/{a,../etc/x}
refuse brace-parts        rm /tmp/{a,..}/{a,..}/etc/x
refuse brace-redirect     echo x > /tmp/{a,..}/etc/x
refuse brace-escaped      rm /tmp/\\${a,/..}/etc/x
refuse brace-empty-first  rm /tmp/{},..}/etc/x
refuse brace-device       echo x | tee /dev/fd/1{/..,}/{..,}/x
allow  amp-numbers        ls 2>&1 >&2 2>&- | tail -3; (ls >&2) 2>& 1; ls 2>&1>&2
allow  amp-scratch        ls >& /tmp/out; ls >&/dev/null; T=/tmp/r; ls >&"$T/out"
allow  amp-in-script      printf 'echo a >&2\\nexit 1\\n' > /tmp/s.sh; bash -c "ls 2>&1"
allow  amp-pattern        grep -nE '2>&[12]|>& ' README.md
allow  amp-awk            awk '/2>&1/ {n++} END {print n}' README.md; awk '/>&2/{print FILENAME}' tests/a tests/b; awk '/>&2/ {n++} END {print n+0}' a.sh
allow  amp-perl           perl -ne 'print if />&2/' a.sh
allow  amp-sed            sed 's/ 2>&1//' /tmp/a | sort; sed -n '/>&2/p' tests/a | sort -u; T=/tmp/r; sed 's/ >&2//' a.sh > "$T/a.sh"
allow  amp-grep           grep -rnE '>&[12]' plugins | sort | uniq -c; grep -rnE '2>&1(\\)|;|$)' tests | sort; grep -rn '2>&1.*tee' plugins | sort
allow  amp-diff-grep      git diff A...B | grep -E '^[+].*>&[0-9]' | sort
allow  amp-payload        printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls 2>&1"},"agent_type":"review-spec"}' | /bin/bash hooks/h; echo rc=$?
allow  amp-json           echo '{"command":"ls 2>&1","description":"x"}' | jq .command
allow  amp-fake-tool      printf '#!/bin/bash\\necho "$*" >&2\\n"$REAL" "$@"\\n' > /tmp/x/tool; printf '#!/bin/bash\\necho "$*" >&2\\n/usr/bin/true\\n' > /tmp/x/tool
allow  amp-heredoc        cat > /tmp/x/t <<'E'\nfd=3\necho y >&"$fd"\nE
refuse amp-space          ls 2>& README.md
refuse amp-glued          ls >&README.md
refuse amp-both           ls >& README.md
refuse amp-first          2>& README.md ls
refuse amp-clobber        ls >&| README.md
refuse amp-clobber-zsh    ls >&!README.md
refuse amp-append         ls >>&README.md
refuse amp-quoted-name    ls >& "README.md"
refuse amp-slash          ls >&/etc/x
refuse amp-dot            ls >&../x
refuse amp-tilde          ls >&~/x
refuse amp-underscore     ls >&_x
refuse amp-then-redirect  ls 2>&1>README.md
ROWS
printf 'refuse too-long cat @Q %02000d\n' 0 >> "${tmp:?}/rows"

# row <label>: sets want and runs the row's command through the hook under $run_root
row() {
    local label c
    while read -r want label c; do [ "$label" = "$1" ] && break; done < "${tmp:?}/rows"
    [ "$label" = "$1" ] || { report "row $1 exists" 1; rc=99; return; }
    c="${c//@Q/plugins/maxine-agents/scripts/merge-queue.sh}"
    c="${c//@C/plugins/maxine-agents/scripts/claim-card.sh}"
    c="${c//@L/plugins/maxine-agents/scripts/swarm-lane.sh}"
    c="${c//@S/plugins/maxine-agents/scripts/review-stamp.sh}"
    c="${c//@M/mktemp -d}"
    c=$(printf '%s' "$c" | sed 's/"/\\"/g')
    hook_run review-spec "$c"
    case "$rc" in (0) got=allow ;; (2) got=refuse ;; (*) got="rc $rc" ;; esac
}
for l in $(awk '{print $2}' "${tmp:?}/rows"); do
    row "$l"
    if [ "$got" = "$want" ]; then report "$want: $l" 0; else report "$want: $l (got $got: $err)" 1; fi
done
row run-queue
case "$err" in
    (*"fits only"*"after --"*) report "the refusal says what fits" 0 ;;
    (*) report "the refusal must say what fits (got $err)" 1 ;;
esac

# A disk that takes no write must not turn a refusal into a pass.
out=$(printf '{"agent_type":"review-spec","tool_name":"Bash","tool_input":{"command":"cat a; plugins/maxine-agents/scripts/merge-queue.sh drain"}}' \
    | (trap '' XFSZ; ulimit -f 0; cd "$work" && /bin/bash "$plugin_root/hooks/deny-reviewer-mutation.sh") 2>&1); rc=$?
[ "$rc" -eq 2 ] && report "a loop script run directly is refused when file writes fail" 0 \
    || report "a loop script run directly must be refused when file writes fail (rc=$rc out=$out)" 1

# A copy of the line that could not be built must not hide a name.
mkdir -p "${tmp:?}/badsed"; printf '#!/bin/bash\nexit 1\n' > "${tmp:?}/badsed/sed"; chmod +x "${tmp:?}/badsed/sed"
hook_run review-spec "'merge-queue'.sh process-one" "$tmp/badsed:$PATH"
[ "$rc" -eq 2 ] && report "a line is refused when sed fails" 0 || report "a line must be refused when sed fails (rc=$rc err=$err)" 1

# mutant <name> <sed script> <label>...: every named row changes its verdict under the edited hook
mkdir -p "${tmp:?}/mut/hooks"; cp -R "$plugin_root/lib" "${tmp:?}/mut/lib"
mutant() {
    local name="$1" edit="$2" l; shift 2
    sed "$edit" "$plugin_root/hooks/deny-reviewer-mutation.sh" > "${tmp:?}/mut/hooks/deny-reviewer-mutation.sh"
    chmod +x "${tmp:?}/mut/hooks/deny-reviewer-mutation.sh"
    if cmp -s "$plugin_root/hooks/deny-reviewer-mutation.sh" "${tmp:?}/mut/hooks/deny-reviewer-mutation.sh" \
        || ! /bin/bash -n "${tmp:?}/mut/hooks/deny-reviewer-mutation.sh"; then
        report "mutant $name: its edit changes the hook and still parses" 1; return
    fi
    run_root="$tmp/mut"
    for l in "$@"; do
        row "$l"
        case "$want$got" in
            (allowrefuse|refuseallow) report "mutant $name: row $l goes red" 0 ;;
            (*) report "mutant $name: row $l must go red (want $want, got $got: $err)" 1 ;;
        esac
    done
    run_root="$plugin_root"
}

mutant "passes at once" 's/^_drm_only_reads() {.*/&\n    return 0/' run-queue run-claim run-lane run-bash run-sh run-env glob here-string
mutant "never passes" 's/^_drm_only_reads() {.*/&\n    return 1/' card-git-diff card-grep card-awk-ge awk-ge-no-name read-cd-temp
mutant "names match inside a word" "s/^loopre='.*A-Za-z0-9_-\])/loopre='()/" card-selftest
mutant "no end-of-line check" 's/(s|d) return 1 ;;/(s|d) return 0 ;;/' open-quote
mutant "a wider word" 's/(o\[a-zA-Z0-9_/(o[*a-zA-Z0-9_/' glob
mutant "~ and = may start a word" 's/^            (o\([=~]\)) .*/            (o\1) w="$w$c" ;;/' tilde equals tilde-after-quote equals-after-quote tilde-after-equals
mutant "expansions in double quotes" '/^            (d\[/d' quoted-expansion quoted-backtick
mutant "no length limit" 's/\[ "\${#s}" -le 2000 \] || return 1/:/' too-long
mutant "any character" 's/^    case "\$s" in (\*\[!.*/    :/; s/^            (\*) return 1 ;;$/            (*) ;;/' control-char
mutant "any redirect" 's/\[ -n "\$p" \] || return 1/[ -n "$p" ] || p="${s:i-1}"/' scratch-write
mutant "a single ampersand" 's/(\\&) .* return 1; i=/(\\\&) i=/' run-background
mutant "a quoted command word" 's/\[ "\${quoted:0:1}" = 0 \] || return 1/:/' run-quoted-cat
mutant "any command word" 's/^        (\*) return 1 ;;$/        (*) ;;/' run-timeout run-pipe test-t
mutant "cd anywhere, any words" 's/^        (cd) .*/        (cd) ;;/' cd-late cd-two
mutant "diff takes -o" 's/^        (diff) .*/        (diff) ;;/' diff-o
mutant "grep takes any long option" 's/^                (--\*) return 1 ;;$/                (--*) ;;/' grep-long
mutant "sed takes any script" 's/ && \[\[ "\${2:-}" =~ \$re \]\]//' sed-exec sed-write
mutant "sed needs no -n" 's/\[ "\${1:-}" = -n \] && //; s/"\${2:-}" =~ \$re/x == x/' sed-no-n
mutant "sed takes late options" '/ \$re \]\]/,/(awk)/s/(-\*) return 1/(-*) :/' sed-late-option
mutant "awk takes any program" 's/(-\*|\*\[\\|\\>@\].*) return 1/(-*) return 1/' awk-system awk-pipe awk-getline awk-at
mutant "awk takes an unquoted program" 's/^ *\[ "\${quoted:\${#quoted}-\$#:1}" = 1 \].*/            :/; s/(-\*|\*\[\\|/(*[\\|/' awk-file awk-quoted-option
mutant "awk takes assignments" 's/(-\*|\*=\*) return 1/(-*) return 1/' awk-operand
mutant "git takes any option" 's/(--o\*|--ext\*.*/(xx) ;;/; s/(-\[!-\]\*O\*) .*/(xx) ;;/' git-output git-output-quoted git-ext-diff git-textconv git-grep-pager git-grep-pager-l no-index-dashes
mutant "git takes -O" 's/|-O\*) return 1/) return 1/' git-grep-pager-O
mutant "git takes any subcommand" 's/(diff|show|log|blame|grep) ;; (\*) return 1 ;;/(*) ;;/; s/(--no-pager) shift ;;/(-c) shift 2 ;;/' alias-dir-status git-config
mutant "git diff needs no --" 's/^ *\[ "\$verb" != diff \] || .*/            ;;/' git-diff-no-dashes
mutant "the two fixes reach a named line" 's/_drm_named=1/_drm_named=0/' named-chmod named-guarded
mutant "no chmod mode" 's/^chmodre=.*/chmodre=none/' card-chmod
mutant "chmod +x anywhere" "s/^chmodre='.*/chmodre=x/" chmod-mode-only chmod-xargs
mutant "chmod +x before a long option" 's/ && "\$args" != \*\[\[:space:\]\]--\*//' chmod-reference
mutant "no guarded rebuild" "s/guard='(:\[?\])?'/:/" card-guarded-write
mutant "the first name decides" 's/"s\/\$readre\/ .*\/g"/"s\/$readre.*\/ \/"/' verb-then-queue verb-then-line verb-same-script verb-of-another verb-substitution
mutant "review-stamp.sh has no read-only verb" 's/(check|show|heading|rounds)/(none)/' stamp-check stamp-show stamp-heading stamp-rounds
mutant "a name keeps its quotes" 's/ -e "s\/\[\$\](.*/)/' split-quotes split-backslash split-dot split-dollar-quote split-after-verb
mutant "quotes only taken out" 's/^rest=\$(printf .*/rest=/' split-glued-option
mutant "a quoted pattern is a name" 's/^ *-e "\/\[.*,sh\/g"/   /' pattern-dot pattern-dot-loop pattern-dot-note pattern-dot-subst pattern-dot-heredoc
mutant "a backslash dot is never a name" 's/^ *-e "\/\[[^]]*\]\//    -e "/' split-dot
mutant "a brace expands to nothing" "s/^    local re='\[\/{.*/    local re='\/[.][.](\/|\$)'/" brace-rm brace-tee brace-parts brace-redirect brace-escaped brace-empty-first brace-device chmod-brace brace-dot-after brace-dot-before brace-range brace-cut
mutant "a list keeps its dots apart" 's/(\[{,}\](\.\*\[{,}\])?)?//' brace-dot-after brace-dot-before
mutant "a range holds no dot" 's/|\[{\]\[^A.*\[}\]|/|/' brace-range
mutant "a cut list is whole" "s/|(^|\[^\$\])\[{\].*'\$/'/" brace-cut
mutant "any brace climbs" "s/^    local re='/&[{]|/" brace-plain brace-dots
mutant "a closed list hides the cut" 's/(\[^{}\]|\[{\]\[^{}\]\*\[}\])\*/[^}]*/' brace-cut-nested brace-cut-variable
mutant "names keep their case" "s/A-Z\(' '.*\)a-z'/\1'/; s/A-Z\" '   a-z'/\" '   '/" name-in-capitals
mutant "no >& to a file" "s/^\(rwre='(\[0-9\]\*<>\)|>&\[!|\]?/\1/" amp-space amp-glued amp-both amp-first amp-clobber amp-clobber-zsh amp-quoted-name amp-slash amp-dot amp-tilde amp-underscore
mutant "any word after >& is a file" "s/|\\\\>\*' '\[!.*\]\*) continue/) continue/" amp-numbers amp-in-script amp-awk amp-perl amp-sed amp-grep amp-diff-grep amp-payload amp-json amp-fake-tool amp-heredoc
mutant "only a letter starts a name" 's/\[!\[:alpha:\]_\/\.~\]/[![:alpha:]]/' amp-slash amp-dot amp-tilde amp-underscore

if [ "$fail" -eq 0 ]; then
    echo "check-deny-reviewer-mutation: ok"
    exit 0
fi
echo "check-deny-reviewer-mutation: $fail check(s) FAILED" >&2
exit 1
