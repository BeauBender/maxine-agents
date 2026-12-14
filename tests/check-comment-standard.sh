#!/bin/bash
# tests/check-comment-standard.sh — the shipped-shell comment standard, rules 2 and 3:
# no card or issue ids in a comment-only line, and a leading header of at most 12 lines
# (the contract headers listed below keep their longer block). Heredoc bodies are skipped.
# Rule 1b: no id token anywhere in the shipped shell (code, strings, trailing comments, heredoc bodies),
# except the example values the prompts use. Also caps every shipped non-image, non-font file under plugins/ below 245760 bytes (the directory holds a larger one for
# review; check-pre-pr.sh is the one near it). Output is <repo-relative file>:<line>: <rule>.
# The guard fails closed: an unclosed heredoc, an awk failure, a missing size subject and a
# scan of fewer than 100 files are each a violation. bash-3.2-safe: no process substitution.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

# Contract headers (paths under plugins/maxine-agents/) allowed to exceed 12 lines.
contract_headers=" scripts/plugin-update.sh scripts/redact.sh scripts/access-apply.sh scripts/stack-order.sh
scripts/pr-read.sh scripts/session-proficiency.sh scripts/readiness-apply.sh scripts/agentic-readiness.sh
scripts/init-detect.sh scripts/init-generate.sh scripts/vsm.sh scripts/log-review-catch.sh
scripts/model-telemetry.sh scripts/escalate-card.sh scripts/swarm-lane.sh scripts/pre-push-guard.sh
scripts/merge-queue.sh "
contract_headers=$(echo $contract_headers)

# list_files <plugin-root>: the shipped shell under hooks, lib and scripts, one path per line.
list_files() {
  (cd "$1" 2>/dev/null && find hooks lib scripts -type f \( -name '*.sh' -o -name '*.awk' -o -name '*.pl' -o -path 'lib/gh-shim/gh' \) 2>/dev/null | sort)
}

# inventory_ok <plugin-root> <floor>: a scan that finds fewer files than the floor is vacuous.
inventory_ok() {
  n=$(list_files "$1" | wc -l | tr -d ' ')
  [ "$n" -ge "$2" ]
}

# size_check <file>: the size cap; a missing file is its own failure.
size_check() {
  if [ ! -f "$1" ]; then echo "$1:1: file missing, size cap cannot be checked"; return; fi
  sz=$(wc -c < "$1" | tr -d ' ')
  if [ "$sz" -ge 245760 ]; then echo "$1:1: $sz bytes, not below 245760"; fi
}

# size_scan <root> <path-prefix>: size_check on every non-image, non-font file under root. In a git work
# tree the tracked files are the shipped set; elsewhere (a fixture) every file is. A scan that reads no
# file fails, so a failed listing cannot pass for a clean tree.
size_scan() {
  ss_list=$( (cd "$1" 2>/dev/null && { git ls-files 2>/dev/null | while IFS= read -r f; do [ -f "$f" ] && printf '%s\n' "$f"; done; } ) | sort)
  if [ -z "$ss_list" ]; then
    ss_list=$( (cd "$1" 2>/dev/null && find . -type f | sed 's#^\./##') | sort)
  fi
  ss_list=$(printf '%s\n' "$ss_list" | grep -iv -E '\.(png|jpe?g|gif|ico|webp|woff2?|ttf|otf)$')
  if [ -z "$ss_list" ]; then echo "${2}: no file to size-check, scan is vacuous"; return; fi
  printf '%s\n' "$ss_list" | while IFS= read -r rel; do
    size_check "$1/$rel" | sed "s#^$1/#$2#"
  done
}

# scan <plugin-root> <path-prefix>: print violations for hooks, lib and scripts under it,
# each path printed as prefix + path under the plugin root.
scan() {
  root=$1
  pfx=$2
  list_files "$root" | while IFS= read -r rel; do
    skip=0
    case " $contract_headers " in (*" $rel "*) skip=1 ;; esac
    awk -v f="$pfx$rel" -v skiphdr="$skip" '
      BEGIN { tag = ""; hdr = 0; inhdr = 1; started = 0 }
      {
        line = $0
        if (tag != "") {
          t = line
          if (dash) sub(/^\t+/, "", t)
          if (t == tag) tag = ""
          next
        }
        iscomment = (line ~ /^[ \t]*#/)
        if (iscomment && line ~ /(LOOP|FIX|PERF|HANDOFF|INFORM)[0-9][0-9]*|#[0-9][0-9][0-9]*/ && !(NR == 1 && line ~ /^#!/))
          printf "%s:%d: comment carries an id\n", f, NR
        if (inhdr && !(NR == 1 && line ~ /^#!/)) {
          if (iscomment) { started = 1; if (line !~ /^[ \t]*# shellcheck/) hdr++ }
          else if (started || line !~ /^[ \t]*$/) {
            inhdr = 0
            if (hdr > 12 && !skiphdr) printf "%s:1: header is %d lines, over 12\n", f, hdr
          }
        }
        if (!iscomment && match(line, /<<-?[ \t]*\\?["\047]?[A-Za-z_][A-Za-z_0-9]*/) && !(RSTART > 1 && substr(line, RSTART - 1, 1) == "<")) {
          op = substr(line, RSTART, RLENGTH)
          dash = (op ~ /^<<-/)
          sub(/^<<-?[ \t]*\\?["\047]?/, "", op)
          tag = op
          openline = NR
        }
      }
      END {
        if (inhdr && hdr > 12 && !skiphdr) printf "%s:1: header is %d lines, over 12\n", f, hdr
        if (tag != "") printf "%s:%d: heredoc %s never closes\n", f, openline, tag
      }
    ' "$root/$rel"
    rc=$?
    if [ "$rc" -ne 0 ]; then printf '%s:1: awk exited %s\n' "$pfx$rel" "$rc"; fi
  done
}

# id_scan <plugin-root> <path-prefix>: rule 1b. The example values the prompts use are not ids.
id_scan() {
  list_files "$1" | while IFS= read -r rel; do
    sed -E 's/(FIX26|FIX42|LOOP7)([^0-9]|$)/\2/g' "$1/$rel" | grep -nE '(LOOP|FIX|PERF|HANDOFF|INFORM)[0-9]+' | sed "s#^\([0-9]*\):.*#$2$rel:\1: carries an id (rule 1b)#"
  done
}

fail=0
plugin="$repo_root/plugins/maxine-agents"
out=$(scan "$plugin" "plugins/maxine-agents/")
if [ -n "$out" ]; then printf '%s\n' "$out"; echo "FAIL: shipped shell breaks the comment standard"; fail=1; fi

out=$(id_scan "$plugin" "plugins/maxine-agents/")
if [ -n "$out" ]; then printf '%s\n' "$out"; echo "FAIL: shipped shell carries a card id (rule 1b)"; fail=1; fi

if ! inventory_ok "$plugin" 100; then echo "FAIL: inventory is vacuous (fewer than 100 files under plugins/maxine-agents)"; fail=1; fi

sz_out=$(size_scan "$repo_root/plugins" "plugins/")
if [ -n "$sz_out" ]; then printf '%s\n' "$sz_out"; fail=1; fi
[ -f "$plugin/hooks/check-pre-pr.sh" ] || { echo "plugins/maxine-agents/hooks/check-pre-pr.sh:1: file missing, size cap cannot be checked"; fail=1; }

# Teeth: each rule has a planted case that must trip, and a skip must end where bash ends it.
T=$(mktemp -d "${TMPDIR:-/tmp}/comment-std.XXXXXX") || exit 1
trap 'rm -rf "${T:?}"' EXIT
mkdir -p "${T:?}/hooks" "${T:?}/lib" "${T:?}/scripts"
printf '%s\n' '#!/bin/bash' '# a reason' ': ok' > "${T:?}/scripts/clean.sh"
[ -z "$(scan "$T" "")" ] || { echo "FAIL teeth: clean file flagged"; fail=1; }
printf '%s\n' '#!/bin/bash' '# fixes LOOP123' ': ok' > "${T:?}/scripts/id.sh"
scan "$T" "" | grep -q '^scripts/id.sh:2: comment carries an id' || { echo "FAIL teeth: planted id not caught"; fail=1; }
scan "$T" "pre/" | grep -q '^pre/scripts/id.sh:2:' || { echo "FAIL teeth: path prefix not applied"; fail=1; }
rm -f "${T:?}/scripts/id.sh"
{ printf '%s\n' '#!/bin/bash'; i=0; while [ $i -lt 13 ]; do printf '# line %s\n' "$i"; i=$((i+1)); done; echo ': ok'; } > "${T:?}/scripts/long.sh"
scan "$T" "" | grep -q 'long.sh:1: header is 13 lines' || { echo "FAIL teeth: 13-line header not caught"; fail=1; }
rm -f "${T:?}/scripts/long.sh"
# the heredoc skip: ids inside are ignored, the id after the closer is caught (quoted-tag form)
printf '%s\n' '#!/bin/bash' '# a reason' "cat <<'EOT'" '# LOOP123 and #456' 'EOT' '# after LOOP124' > "${T:?}/scripts/here.sh"
[ "$(scan "$T" "")" = "scripts/here.sh:6: comment carries an id" ] || { echo "FAIL teeth: heredoc skip wrong"; fail=1; }
# the bare-tag form and the tab-stripping <<- form end too
printf '%s\n' '#!/bin/bash' '# a reason' 'cat <<EOT' '# LOOP123' 'EOT' '# after LOOP124' > "${T:?}/scripts/here.sh"
[ "$(scan "$T" "")" = "scripts/here.sh:6: comment carries an id" ] || { echo "FAIL teeth: bare heredoc skip wrong"; fail=1; }
printf '%s\n' '#!/bin/bash' '# a reason' 'cat <<-EOT' '	# LOOP123' '	EOT' '# after LOOP124' > "${T:?}/scripts/here.sh"
[ "$(scan "$T" "")" = "scripts/here.sh:6: comment carries an id" ] || { echo "FAIL teeth: dash heredoc skip wrong"; fail=1; }
# an unclosed heredoc is a violation
printf '%s\n' '#!/bin/bash' '# a reason' 'cat <<EOT' '# LOOP123' > "${T:?}/scripts/here.sh"
[ "$(scan "$T" "")" = "scripts/here.sh:3: heredoc EOT never closes" ] || { echo "FAIL teeth: unclosed heredoc not caught"; fail=1; }
# a here-string opens no heredoc
printf '%s\n' '#!/bin/bash' '# a reason' 'read -r a <<<word' '# after LOOP124' > "${T:?}/scripts/here.sh"
[ "$(scan "$T" "")" = "scripts/here.sh:4: comment carries an id" ] || { echo "FAIL teeth: here-string treated as heredoc"; fail=1; }
rm -f "${T:?}/scripts/here.sh"
# a file name with a space is scanned whole
printf '%s\n' '#!/bin/bash' '# fixes LOOP123' > "${T:?}/scripts/a b.sh"
scan "$T" "" | grep -q '^scripts/a b.sh:2: comment carries an id' || { echo "FAIL teeth: spaced file name not scanned"; fail=1; }
rm -f "${T:?}/scripts/a b.sh"
# an unreadable file is a violation, not a pass (skipped where chmod 000 still reads, as root)
printf '%s\n' '#!/bin/bash' ': ok' > "${T:?}/scripts/noread.sh"
chmod 000 "${T:?}/scripts/noread.sh"
if [ ! -r "${T:?}/scripts/noread.sh" ]; then
  scan "$T" "" 2>/dev/null | grep -q 'noread.sh:1: awk exited' || { echo "FAIL teeth: awk failure not caught"; fail=1; }
fi
rm -f "${T:?}/scripts/noread.sh"
# rule 1b: an id in a string, a trailing comment and a heredoc body each trip; an example value does not
printf '%s\n' '#!/bin/bash' 'echo "see LOOP123"' ': ok # about FIX229' 'cat <<EOT' 'PERF88' 'EOT' 'echo FIX26 FIX42 LOOP7' > "${T:?}/scripts/ids.sh"
[ "$(id_scan "$T" "" | cut -d: -f2 | tr '\n' ' ')" = "2 3 5 " ] || { echo "FAIL teeth: rule 1b lines wrong"; fail=1; }
printf '%s\n' '#!/bin/bash' 'echo FIX26 FIX42 LOOP7' 'echo LOOP79' > "${T:?}/scripts/ids.sh"
[ "$(id_scan "$T" "")" = "scripts/ids.sh:3: carries an id (rule 1b)" ] || { echo "FAIL teeth: rule 1b example allowance wrong"; fail=1; }
rm -f "${T:?}/scripts/ids.sh"
# a vacuous inventory and a missing size subject each fail
if inventory_ok "$T" 100; then echo "FAIL teeth: tiny inventory accepted"; fail=1; fi
if inventory_ok "${T:?}/nonexistent" 1; then echo "FAIL teeth: missing plugin root accepted"; fail=1; fi
size_check "${T:?}/hooks/check-pre-pr.sh" | grep -q 'file missing' || { echo "FAIL teeth: missing check-pre-pr.sh not caught"; fail=1; }
# a non-image file at the cap trips, one under it and an image over it do not
mkdir -p "${T:?}/big"
head -c 245760 /dev/zero > "${T:?}/big/over.txt"
head -c 245759 /dev/zero > "${T:?}/big/under.txt"
head -c 300000 /dev/zero > "${T:?}/big/pic.png"
head -c 300000 /dev/zero > "${T:?}/big/PIC.PNG"
head -c 300000 /dev/zero > "${T:?}/big/f.woff2"
[ "$(size_scan "${T:?}/big" "p/")" = "p/over.txt:1: 245760 bytes, not below 245760" ] || { echo "FAIL teeth: size cap fixture wrong"; fail=1; }
head -c 245760 /dev/zero > "${T:?}/big/over.svg"
[ "$(size_scan "${T:?}/big" "p/" | grep -c 'over.svg')" = "1" ] || { echo "FAIL teeth: an svg over the cap passed"; fail=1; }
mkdir -p "${T:?}/empty"
size_scan "${T:?}/empty" "e/" | grep -q 'vacuous' || { echo "FAIL teeth: a scan of no file passed"; fail=1; }

if [ "$fail" -ne 0 ]; then exit 1; fi
echo "check-comment-standard: OK"
