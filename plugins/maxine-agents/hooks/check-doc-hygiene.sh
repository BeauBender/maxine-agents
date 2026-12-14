#!/bin/bash
# PostToolUse hook for Edit|Write|MultiEdit (AI-team D1) — advisory
# doc-lint on the just-edited markdown file.
#
# On-switch: devloop_enabled, then docs.lint != "off". When the edited
# file is a tracked *.md in this repo, run scripts/doc-lint.sh on just
# that file and surface AT MOST 5 finding lines as PostToolUse additionalContext JSON on
# stdout (lib/hook-advise.sh: exit-0 stderr never reaches the agent) — the editor
# hears about rot the moment it's introduced, deterministically, instead
# of at review. ALWAYS exit 0: PostToolUse cannot un-do the edit, so even
# in gate mode this hook only advises (the gate bites where a consumer
# wires doc-lint into its gate/lint commands).
set -uo pipefail

_cdh_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_cdh_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_cdh_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_cdh_dir/../lib/hook-advise.sh" 2>/dev/null || true

devloop_enabled || exit 0
devloop_heartbeat "check-doc-hygiene.sh"

payload=$(cat 2>/dev/null || true)
[ "$(devloop_config docs.lint "advisory")" = "off" ] && exit 0

file_path=$(_devloop_getpath "$payload" tool_input.file_path)
[ -n "$file_path" ] || exit 0
case "$file_path" in
    *.md) ;;
    *) exit 0 ;;
esac
[ -f "$file_path" ] || exit 0

root=$(_devloop_repo_root) || exit 0
case "$file_path" in
    "$root"/*) rel="${file_path#"$root"/}" ;;
    *) exit 0 ;;
esac
# Only TRACKED docs — a scratch/card file outside git is not documentation.
git -C "$root" ls-files --error-unmatch "$rel" >/dev/null 2>&1 || exit 0

lint="$_cdh_dir/../scripts/doc-lint.sh"
[ -f "$lint" ] || exit 0
out=$(/bin/bash "$lint" --repo "$root" --paths "$rel" 2>/dev/null | cut -c1-300 | head -5)   # each line capped at 300 chars
if [ -n "$out" ]; then
    hook_advise PostToolUse "[doc-lint] findings in $rel (advisory; docs.lint=$(devloop_config docs.lint "advisory")):
$out" 2>/dev/null || true
fi
exit 0
