#!/bin/bash
# tests/check-doc-tables.sh -- LOOP63/AR-18: semantic doc TABLES had no
# guard at all. check-doc-lint.sh polices a doc's shape, check-command-
# refs.sh proves every ${CLAUDE_PLUGIN_ROOT}/... path exists, check-doc-
# code-consistency.sh proves every config key is documented -- but the
# tables that carry the actual claims ("this command exists", "this script
# emits that event", "this exit code means that") were checked by nobody.
# That is the same blind-spot class AR-17 closed for config keys: a table
# cell is machine-extractable, so drift in it is machine-detectable, and
# until something extracts it the drift ships through a green suite.
#
# Five cross-checks (the fourth, the skills table, since LOOP76; the fifth, the
# README hooks table against hooks/hooks.json, in both directions), each over the REAL tree (no fixtures -- this is a
# static-consistency guard, same shape as check-manifest-complete.sh and
# check-tierc-gitignore-coverage.sh):
#
#   1. COMMANDS TABLE, bidirectional. Every plugins/maxine-agents/commands/*.md
#      has a row in plugins/maxine-agents/README.md's commands table, and every
#      row names a command doc that exists. A row may name several
#      commands -- `/maxine-agents:ship-card` / `handoff-card` / ..., or the four-way
#      lifecycle-helpers row -- so the first cell is parsed as a LIST of
#      backticked tokens, each normalised by dropping a leading
#      `/maxine-agents:` or `/`. The forward direction is the one that bites:
#      a command doc landing without a README row is invisible to a user
#      reading the plugin's front page. (It bit already -- /maxine-agents:doctor
#      shipped with no row; this check is what found it.)
#
#   2. VSM EMITTERS. Every `Emitted by` cell in
#      plugins/maxine-agents/docs/vsm-schema.md that names a script must name a
#      script that EXISTS, that carries an emit idiom (vsm_phase / vsm_mark
#      / emit_*), and that mentions at least one of that row's event names.
#      "At least one" is deliberate: a row may split its events across a
#      script and command prose (`review_start` comes from kanban.sh,
#      `review_end` from the orchestrator's prose), so demanding all of
#      them would be a false positive. Cells naming no `*.sh` token at all
#      ("command prose") are correctly skipped -- prose is not a phantom
#      emitter, it is an honest one.
#
#   3. EXIT-CODE TABLES. A script whose header documents its exit codes
#      must document exactly the codes it can actually exit with, both
#      ways: an `exit N` with no header row, and a header row with no
#      `exit N`, are both drift. Scripts are DISCOVERED by header shape
#      (>= 2 lines of `# exit <N> ...`) rather than by a hardcoded
#      filename, so the next script that grows an exit table is covered on
#      the day it lands. Body mining strips comment lines first (LOOP28) --
#      merge-queue.sh's own body carries the sentence "must not fall
#      through to the state=merged/exit 0 below", which is prose, not an
#      exit.
#
#   4. SKILLS TABLE, bidirectional: every skills/*/SKILL.md has a row in
#      the README skills table and every row names a skill that exists.
#
#   5. HOOKS TABLE, bidirectional: every script hooks/hooks.json runs has a
#      row in the README hooks table and every row names a script it runs;
#      a row that can block must carry a non-empty "Turn off" cell.
#
# Floor-count guards on all three: a miner that silently stops matching
# after a doc reformat must read as BROKEN, never as "zero problems found".
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}. jq is not needed here (no JSON in scope).
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

# _dt_backticked <text> -- one backtick-delimited token per line, backticks
# stripped. The one parsing primitive all three cross-checks share: every
# claim these tables make is written in backticks.
_dt_backticked() {
    printf '%s\n' "$1" | grep -oE '`[^`]+`' 2>/dev/null | sed 's/^`//; s/`$//'
}

# ---------------------------------------------------------------------------
# 1. commands table <-> commands/*.md, bidirectional
# ---------------------------------------------------------------------------
echo "commands table (plugins/maxine-agents/README.md) <-> plugins/maxine-agents/commands/*.md"

readme="$repo_root/plugins/maxine-agents/README.md"
cmd_dir="$repo_root/plugins/maxine-agents/commands"

if [ ! -f "$readme" ] || [ ! -d "$cmd_dir" ]; then
    bad "FATAL — $readme or $cmd_dir missing"
else
    # Rows of the commands table, identified by shape rather than by
    # locating the "## Commands" heading: a table row whose first cell
    # opens with a backticked `/maxine-agents:` token IS a commands-table row,
    # and nothing else in the README has that shape.
    table_rows=$(grep -nE '^\|[[:space:]]*`/maxine-agents:' "$readme" 2>/dev/null)

    table_cmds=""
    row_count=0
    while IFS= read -r numbered; do
        [ -z "$numbered" ] && continue
        row_count=$((row_count + 1))
        lineno="${numbered%%:*}"
        row="${numbered#*:}"
        first_cell=$(printf '%s' "$row" | sed -E 's/^\|([^|]*)\|.*/\1/')
        for tok in $(_dt_backticked "$first_cell"); do
            name="${tok#/maxine-agents:}"
            name="${name#/}"
            case "$name" in
                ''|*[!A-Za-z0-9_-]*) continue ;;
            esac
            table_cmds="$table_cmds
$name"
            if [ -f "$cmd_dir/$name.md" ]; then
                :
            else
                bad "README.md:$lineno commands table names '/maxine-agents:$name' but plugins/maxine-agents/commands/$name.md does not exist"
            fi
        done
    done <<EOF
$table_rows
EOF

    table_cmds=$(printf '%s\n' "$table_cmds" | grep -v '^$' | LC_ALL=C sort -u)

    doc_count=0
    for doc in "$cmd_dir"/*.md; do
        [ -f "$doc" ] || continue
        base=$(basename "$doc" .md)
        doc_count=$((doc_count + 1))
        if printf '%s\n' "$table_cmds" | grep -qxF "$base"; then
            :
        else
            bad "plugins/maxine-agents/commands/$base.md ships but has no row in README.md's commands table -- the command is invisible on the plugin's front page"
        fi
    done

    if [ "$row_count" -ge 12 ] && [ "$doc_count" -ge 15 ]; then
        ok "commands table: $row_count row(s) naming $(printf '%s\n' "$table_cmds" | grep -c .) command(s), $doc_count command doc(s) -- both directions checked, neither side vacuously empty"
    else
        bad "commands-table miner found only $row_count row(s) / $doc_count doc(s) -- expected >= 12 / >= 15; the miner itself is probably broken"
    fi
fi

# ---------------------------------------------------------------------------
# 2. vsm-schema "Emitted by" cells name real emitters
# ---------------------------------------------------------------------------
echo ""
echo "vsm-schema.md 'Emitted by' cells -> real emitters"

vsm_doc="$repo_root/plugins/maxine-agents/docs/vsm-schema.md"

if [ ! -f "$vsm_doc" ]; then
    bad "FATAL — $vsm_doc missing"
else
    # Fields: a leading '|' makes $1 empty, $2 the event cell and $4 the
    # "Emitted by" cell. Cells further right may contain an escaped pipe
    # (`outcome=pass\|fail`), which cannot shift a field to its LEFT, so
    # reading only $2/$4 is safe. Header and separator rows carry no
    # backticked token in $2 and drop out on their own.
    vsm_rows=$(awk -F'|' 'NF>=5 && $1=="" && $2 ~ /`/ {print NR "\t" $2 "\t" $4}' "$vsm_doc" 2>/dev/null)

    emitter_rows=0
    while IFS= read -r vrow; do
        [ -z "$vrow" ] && continue
        vline=$(printf '%s' "$vrow" | cut -f1)
        events=$(printf '%s' "$vrow" | cut -f2)
        emitted=$(printf '%s' "$vrow" | cut -f3)

        scripts=$(printf '%s' "$emitted" | grep -oE '[A-Za-z0-9_-]+\.sh' 2>/dev/null | LC_ALL=C sort -u)
        [ -z "$scripts" ] && continue

        for s in $scripts; do
            emitter_rows=$((emitter_rows + 1))
            path=$(find "$repo_root/plugins" -type f -name "$s" 2>/dev/null | LC_ALL=C sort | head -1)
            if [ -z "$path" ]; then
                bad "vsm-schema.md:$vline names '$s' as the emitter of $events, but no such script ships under plugins/ -- phantom emitter"
                continue
            fi
            if grep -qE 'vsm_phase|vsm_mark|emit_[a-z_]+' "$path" 2>/dev/null; then
                :
            else
                bad "vsm-schema.md:$vline names '$s' as the emitter of $events, but $s carries no emit idiom (vsm_phase / vsm_mark / emit_*) -- phantom emitter"
                continue
            fi
            hit=""
            for ev in $(_dt_backticked "$events"); do
                case "$ev" in
                    ''|*[!A-Za-z0-9_]*) continue ;;
                esac
                if grep -qw -- "$ev" "$path" 2>/dev/null; then
                    hit="$ev"
                    break
                fi
            done
            if [ -n "$hit" ]; then
                ok "vsm-schema.md:$vline $events <- $s (emits '$hit')"
            else
                bad "vsm-schema.md:$vline names '$s' as the emitter of $events, but $s never mentions any of those event names -- phantom emitter, fix the table"
            fi
        done
    done <<EOF
$vsm_rows
EOF

    if [ "$emitter_rows" -ge 6 ]; then
        ok "emitter miner resolved $emitter_rows script-named 'Emitted by' cell(s) (not vacuously zero)"
    else
        bad "emitter miner resolved only $emitter_rows script-named cell(s) -- expected >= 6; the miner itself is probably broken"
    fi
fi

# ---------------------------------------------------------------------------
# 3. header exit-code tables <-> the exits the script can actually take
# ---------------------------------------------------------------------------
echo ""
echo "header exit-code tables <-> actual 'exit N' statements"

exit_table_scripts=0
for f in $(find "$repo_root/plugins" -type f -name '*.sh' 2>/dev/null | LC_ALL=C sort); do
    [ -f "$f" ] || continue
    documented=$(grep -E '^#[[:space:]]*exit[[:space:]]+[0-9]+' "$f" 2>/dev/null \
        | sed -E 's/^#[[:space:]]*exit[[:space:]]+([0-9]+).*/\1/' | LC_ALL=C sort -un)
    doc_n=$(printf '%s\n' "$documented" | grep -c '[0-9]' 2>/dev/null || true)
    case "$doc_n" in ''|*[!0-9]*) doc_n=0 ;; esac
    [ "$doc_n" -ge 2 ] || continue

    exit_table_scripts=$((exit_table_scripts + 1))
    rel="${f#$repo_root/}"

    # Comment lines stripped BEFORE mining exits (LOOP28): prose mentioning
    # "exit 0" is not an exit. Only literal numeric exits are mined; an
    # `exit "$rc"` is not a code this table could enumerate.
    actual=$(grep -v '^[[:space:]]*#' "$f" 2>/dev/null \
        | grep -oE '(^|[^A-Za-z0-9_])exit[[:space:]]+[0-9]+' \
        | sed -E 's/.*exit[[:space:]]+([0-9]+)/\1/' | LC_ALL=C sort -un)

    for n in $actual; do
        if printf '%s\n' "$documented" | grep -qxF "$n"; then
            :
        else
            bad "$rel exits with code $n but its header exit table does not document it"
        fi
    done
    for n in $documented; do
        if printf '%s\n' "$actual" | grep -qxF "$n"; then
            :
        else
            bad "$rel documents exit code $n in its header table but never exits with it"
        fi
    done
    ok "$rel: $(printf '%s\n' "$documented" | grep -c '[0-9]') documented / $(printf '%s\n' "$actual" | grep -c '[0-9]') actual exit code(s), both directions checked"
done

if [ "$exit_table_scripts" -ge 1 ]; then
    ok "exit-table discovery found $exit_table_scripts script(s) with a documented exit table (not vacuously zero)"
else
    bad "exit-table discovery found no script with a documented exit table -- expected >= 1 (merge-queue.sh); the discovery pattern is probably broken"
fi

# ---------------------------------------------------------------------------
# 4. skills table <-> skills/*/SKILL.md, bidirectional (LOOP76)
# ---------------------------------------------------------------------------
echo ""
echo "skills table (plugins/maxine-agents/README.md) <-> plugins/maxine-agents/skills/*/SKILL.md"

skills_dir="$repo_root/plugins/maxine-agents/skills"

if [ ! -f "$readme" ] || [ ! -d "$skills_dir" ]; then
    bad "FATAL — $readme or $skills_dir missing"
else
    # Rows between the "## Skills" heading and the next "## " heading whose
    # first cell opens with a backticked token. Skill rows deliberately
    # carry no `/maxine-agents:` prefix, so cross-check 1's commands miner never
    # sees them and this miner never sees a command row.
    skill_rows=$(awk '/^## Skills[[:space:]]*$/{f=1; next} f && /^## /{f=0} f && /^\|[[:space:]]*`/{print NR": "$0}' "$readme")

    table_skills=""
    srow_count=0
    while IFS= read -r numbered; do
        [ -z "$numbered" ] && continue
        srow_count=$((srow_count + 1))
        lineno="${numbered%%:*}"
        row="${numbered#*: }"
        first_cell=$(printf '%s' "$row" | sed -E 's/^\|([^|]*)\|.*/\1/')
        tok=$(_dt_backticked "$first_cell" | head -1)
        case "$tok" in
            (''|*[!A-Za-z0-9_-]*) continue ;;
        esac
        table_skills="$table_skills
$tok"
        if [ -f "$skills_dir/$tok/SKILL.md" ]; then
            :
        else
            bad "README.md:$lineno skills table names '$tok' but plugins/maxine-agents/skills/$tok/SKILL.md does not exist"
        fi
    done <<ROWS
$skill_rows
ROWS

    table_skills=$(printf '%s\n' "$table_skills" | grep -v '^$' | LC_ALL=C sort -u)

    skill_count=0
    for sk in "$skills_dir"/*/SKILL.md; do
        [ -f "$sk" ] || continue
        name=$(basename "$(dirname "$sk")")
        skill_count=$((skill_count + 1))
        if printf '%s\n' "$table_skills" | grep -qxF "$name"; then
            :
        else
            bad "plugins/maxine-agents/skills/$name/SKILL.md ships but has no row in README.md's skills table -- the skill is invisible on the plugin's front page"
        fi
    done

    if [ "$srow_count" -ge 2 ] && [ "$skill_count" -ge 2 ]; then
        ok "skills table: $srow_count row(s) naming $(printf '%s\n' "$table_skills" | grep -c .) skill(s), $skill_count SKILL.md -- both directions checked, neither side vacuously empty"
    else
        bad "skills-table miner found only $srow_count row(s) / $skill_count SKILL.md -- expected >= 2 / >= 2; the miner itself is probably broken"
    fi
fi

# ---------------------------------------------------------------------------
# 5. hooks table <-> hooks/hooks.json, bidirectional
# ---------------------------------------------------------------------------
echo ""
echo "hooks table (plugins/maxine-agents/README.md) <-> plugins/maxine-agents/hooks/hooks.json"

hooks_json="$repo_root/plugins/maxine-agents/hooks/hooks.json"
if [ ! -f "$readme" ] || [ ! -f "$hooks_json" ]; then
    bad "FATAL — $readme or $hooks_json missing"
else
    # Every distinct script a hook entry runs (the basename with ".sh").
    run_scripts=$(grep '"command"' "$hooks_json" | grep -oE '[A-Za-z0-9_-]+\.sh' | LC_ALL=C sort -u)
    # Rows between "## Hooks" and the next "## ": cells are script, event,
    # can block, network, writes, turn off.
    hook_rows=$(awk '/^## Hooks[[:space:]]*$/{f=1; next} f && /^## /{f=0} f && /^\|[[:space:]]*`/{print NR": "$0}' "$readme")
    table_hooks=""
    hrow_count=0
    while IFS= read -r numbered; do
        [ -z "$numbered" ] && continue
        hrow_count=$((hrow_count + 1))
        lineno="${numbered%%:*}"
        row="${numbered#*: }"
        first_cell=$(printf '%s' "$row" | awk -F'|' '{print $2}')
        tok=$(_dt_backticked "$first_cell" | head -1)
        table_hooks="$table_hooks
$tok"
        if printf '%s\n' "$run_scripts" | grep -qxF "$tok"; then
            :
        else
            bad "README.md:$lineno hooks table names '$tok' but hooks.json runs no such script"
        fi
        can_block=$(printf '%s' "$row" | awk -F'|' '{gsub(/[[:space:]]/, "", $4); print $4}')
        turn_off=$(printf '%s' "$row" | awk -F'|' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $7); print $7}')
        case "$can_block" in
            (yes*)
                [ -n "$turn_off" ] || bad "README.md:$lineno hooks table: '$tok' can block but its 'Turn off' cell is empty" ;;
        esac
    done <<ROWS
$hook_rows
ROWS
    for s in $run_scripts; do
        if printf '%s\n' "$table_hooks" | grep -qxF "$s"; then
            :
        else
            bad "hooks.json runs $s but README.md's hooks table has no row for it"
        fi
    done
    run_count=$(printf '%s\n' "$run_scripts" | grep -c .)
    if [ "$hrow_count" -ge 10 ] && [ "$run_count" -ge 10 ]; then
        ok "hooks table: $hrow_count row(s), $run_count script(s) in hooks.json -- both directions checked, blocking rows name a switch"
    else
        bad "hooks-table miner found only $hrow_count row(s) / $run_count script(s) -- expected >= 10 / >= 10; the miner itself is probably broken"
    fi
fi

# ---------------------------------------------------------------------------
# 6. LOOP459: no shipped file names a command that was cut before listing.
stale=$(grep -rlE 'start-slice|close-slice|parallel-fix|pull-start|pull-stop' "$repo_root/plugins/maxine-agents" 2>/dev/null); stale_rc=$?
if [ "$stale_rc" -ge 2 ]; then bad "removed-command grep failed (rc $stale_rc): cannot prove no shipped file names one"
elif [ -z "$stale" ]; then ok "no shipped file names a removed command (start-slice, close-slice, parallel-fix, pull-start, pull-stop)"
else bad "shipped file(s) name a removed command: $(printf '%s ' $stale)"; fi

# ---------------------------------------------------------------------------
echo ""
echo "check-doc-tables: $total check(s), $fails failed"
[ "$fails" -eq 0 ] && exit 0
exit 1
