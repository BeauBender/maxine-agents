#!/bin/bash
# tests/check-workflow-yaml.sh -- every .github/workflows/*.yml, and every workflow template a plugin ships under
# plugins/*/templates/workflows/ (LOOP673), must parse as YAML (LOOP80). GitHub reports an unparseable workflow as an instant
# "failure" run named after the file path, with no job to read, so the class
# is cheap to miss and expensive to debug. Two legs:
#   1. parse: python3 + PyYAML when present, else ruby's psych, else SKIP with
#      a notice (both CI legs have one of them);
#   2. always on: an inline `run:` plain scalar must not carry a second
#      `: ` -- YAML reads it as another mapping key ("mapping values are not
#      allowed here"), which is exactly how the shellcheck version step broke
#      tests.yml on the first push of LOOP80a. Quote the scalar or use a
#      `run: |` block instead.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}. `set -u` only.
# Usage: /bin/bash tests/check-workflow-yaml.sh
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
. "$script_dir/lib/hermetic-git.sh"
repo_root=$(cd "$script_dir/.." && pwd)
cd "$repo_root" || exit 1

fails=0
total=0
ok()  { total=$((total + 1)); printf '  ok   — %s\n' "$1"; }
bad() { total=$((total + 1)); printf '  FAIL — %s\n' "$1" >&2; fails=$((fails + 1)); }

parser=""
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
    parser="python3"
elif command -v ruby >/dev/null 2>&1 && ruby -ryaml -e '' >/dev/null 2>&1; then
    parser="ruby"
fi
[ -n "$parser" ] || echo "check-workflow-yaml: SKIP the parse leg — neither python3+PyYAML nor ruby+psych is available; the run: rule still applies"

files=$(git ls-files '.github/workflows/*.yml' '.github/workflows/*.yaml' \
    'plugins/*/templates/workflows/*.yml' 'plugins/*/templates/workflows/*.yaml' 2>/dev/null)
[ -n "$files" ] || { echo "check-workflow-yaml: no workflows tracked, ok"; exit 0; }

_saved_ifs=$IFS
IFS='
'
for f in $files; do
    IFS=$_saved_ifs
    case "$parser" in
        python3)
            if python3 -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))' "$f" >/dev/null 2>&1; then
                ok "$f parses (python3 yaml)"
            else
                bad "$f does not parse: $(python3 -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))' "$f" 2>&1 | tail -3 | tr '\n' ' ')"
            fi
            ;;
        ruby)
            if ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$f" >/dev/null 2>&1; then
                ok "$f parses (ruby yaml)"
            else
                bad "$f does not parse: $(ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$f" 2>&1 | tail -3 | tr '\n' ' ')"
            fi
            ;;
    esac
    # An inline run: value that is a plain scalar (not | > " ' [ {) with a
    # second ": " inside it.
    hits=$(grep -nE '^[[:space:]]*(- )?run:[[:space:]]+[^|>"'"'"'[{].*: ' "$f" 2>/dev/null || true)
    if [ -z "$hits" ]; then
        ok "$f: no inline run: scalar carries a second ': '"
    else
        bad "$f: an inline run: scalar carries a second ': ' (quote it or use run: |): $(printf '%s' "$hits" | tr '\n' ' ')"
    fi
done
IFS=$_saved_ifs

if [ "$fails" -eq 0 ]; then
    echo "check-workflow-yaml: ok (all $total checks passed)"
    exit 0
fi
echo "check-workflow-yaml: FAILED ($fails of $total)" >&2
exit 1
