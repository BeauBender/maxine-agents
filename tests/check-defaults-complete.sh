#!/bin/bash
# tests/check-defaults-complete.sh — every literal devloop_config key
# referenced by a script under plugins/<name>/ must resolve in that
# plugin's defaults.json, or be listed as an intentional exemption in
# plugins/<name>/required-keys.txt (repo-required knobs with no sane
# universal default, e.g. gate.test, kanban.repo — see docs/config-spec.md
# "Undocumented-default exemptions").
#
# Dynamic call sites (devloop_config "$var", devloop_config "cadence.$1.$2",
# a knob wrapper forwarding its own "$1") can't be resolved statically, so
# they REGISTER their concrete keys in a comment next to the read
# (LOOP63/AR-17):
#
#     # devloop-config-key: <key> [<key> ...]
#
# The miner ingests registered keys exactly as if they were literal call
# sites, and the registration is MANDATORY: a file with an unresolvable
# read and no registration line fails this check. Before AR-17 those reads
# were merely "skipped, not flagged", which is how an entire family of
# knobs (cadence.*, swarm.maxAgents/throttledMaxAgents/loadThreshold) was
# invisible to every config guard in the suite. Worse than invisible:
# `devloop_config "cadence.$1.$2"` was TRUNCATED by the old pattern to the
# key `cadence`, which resolves in defaults.json as an object and so
# passed vacuously. The literal pattern now demands the closing quote on
# the same match, so an interpolated key mines nothing at all and falls to
# the fail-closed rule instead of degrading into a false pass.
#
# Comment-blind by design (LOOP28 / Issue #51): the miner strips every
# `^[[:space:]]*#` line BEFORE grepping for `devloop_config <word>` call
# sites. Two real incidents mined a phantom key out of prose that merely
# CONTAINED the literal string "devloop_config" inside a header/docstring
# comment: PR #49's "...hands devloop_config when the knob is absent..."
# mined `when`, and a LOOP22 comment mined `would` — both failed the gate
# until the prose was reworded, which is a workaround, not a fix, and
# leaves the next such comment free to break the gate again. _dc_selftest
# below pins the regression against a synthetic fixture carrying that
# exact shape (a misleading comment sentence + one real call site) before
# the real scan runs.
#
# The scan is active: scripts across all three plugins call devloop_config with
# literal keys (dozens of call sites), each of which must resolve in that
# plugin's defaults.json or be listed in required-keys.txt. (Historically —
# LOOP2 — only lib/config.sh shipped, which merely DEFINES devloop_config, so
# the scan found zero keys and passed trivially; that is no longer the case.)
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution,
# no ${var^^}.
set -eu

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

_dc_sq="'"
_dc_keypat='[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*'
# A FULLY-LITERAL key: bare, or wrapped in matching quotes. Both quoted
# branches require the closing quote inside the same match, so an
# interpolated key ("cadence.$1.$2") matches nothing rather than
# truncating to its literal prefix.
_dc_call_re='devloop_config[[:space:]]+("'"$_dc_keypat"'"|'"$_dc_sq$_dc_keypat$_dc_sq"'|'"$_dc_keypat"')'
# An UNRESOLVABLE read: the key argument is, or interpolates, a variable.
_dc_dyn_re='devloop_config[[:space:]]+("[^"]*\$|\$)'
# The registration convention (see header).
_dc_reg_sed='s/^[[:space:]]*#[[:space:]]*devloop-config-key:[[:space:]]*//p'

# _dc_mine_keys <dir> -- one devloop_config dotted key per line, mined from
# every *.sh file under <dir>, from TWO deliberately-opposite passes:
#
#   call sites   -- comment-BLIND. A `^[[:space:]]*#` line is dropped in
#                   full BEFORE the call-site pattern is matched against
#                   it, so prose that merely mentions the literal string
#                   "devloop_config" inside a comment can never mine a
#                   phantom key (LOOP28).
#   registrations -- comment-ONLY. The `# devloop-config-key:` lines, which
#                   exist precisely because the call site they annotate is
#                   unmineable.
#
# The two must stay distinct; collapsing them would either re-admit LOOP28's
# phantom keys or lose every registered key. No process substitution:
# find|xargs pipes straight into grep instead of a `while read < <(...)`
# loop.
_dc_mine_keys() {
  {
    find "$1" -type f -name '*.sh' -print0 \
        | xargs -0 grep -hv '^[[:space:]]*#' 2>/dev/null \
        | grep -Eho "$_dc_call_re" 2>/dev/null \
        | sed -E 's/^devloop_config[[:space:]]+//' | tr -d "\"'" || true
    find "$1" -type f -name '*.sh' -print0 \
        | xargs -0 sed -n "$_dc_reg_sed" 2>/dev/null \
        | tr ' \t' '\n\n' || true
  } | grep -Ex "$_dc_keypat" | sort -u || true
}

# _dc_unregistered_dyn <dir> -- every *.sh file under <dir> that performs an
# unresolvable devloop_config read yet registers no key. Fail-closed: this
# list must always be empty. Candidates are narrowed with a filename-
# preserving grep, then re-tested comment-stripped so a header comment that
# merely QUOTES the shape is not mistaken for a read.
_dc_unregistered_dyn() {
  local f cands
  cands=$(find "$1" -type f -name '*.sh' -print0 \
      | xargs -0 grep -lE "$_dc_dyn_re" 2>/dev/null | LC_ALL=C sort -u || true)
  for f in $cands; do
    [ -f "$f" ] || continue
    grep -v '^[[:space:]]*#' "$f" 2>/dev/null | grep -Eq "$_dc_dyn_re" || continue
    sed -n "$_dc_reg_sed" "$f" 2>/dev/null | grep -Eq "$_dc_keypat" && continue
    printf '%s\n' "$f"
  done
}

# _dc_selftest -- regression fixture for the comment-blind fix (LOOP28):
# one scratch script carries BOTH a comment sentence containing the
# literal string "devloop_config" followed by a non-key English word (the
# PR #49 shape: "...hands devloop_config when the knob is absent...", and
# a LOOP22-shaped "...devloop_config would...") AND a real call site.
# Mining it must find the real key and must NOT find "when"/"would" as a
# phantom key.
#
# LOOP63/AR-17 widens the same fixture to pin the four new behaviours in
# one place: a QUOTED literal must be mined (it was invisible before), an
# INTERPOLATED key must mine nothing at all (it used to truncate to a
# prefix that resolved as an object and passed vacuously), a REGISTERED
# key must be ingested as if it were a call site, and an unresolvable read
# with no registration must be reported by _dc_unregistered_dyn while a
# registered one must not.
_dc_selftest() {
  local fx mined unreg rc=0
  fx=$(mktemp -d -t check-defaults-complete-selftest-XXXXXX) || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
  cat > "$fx/fixture.sh" <<'FIXEOF'
#!/bin/bash
# This helper hands devloop_config when the knob is absent, falling back
# to a repo-required default; see plugins/maxine-agents/scripts/config.sh.
# It would devloop_config the value straight through in an older revision.
real_value=$(devloop_config selftest.real.key)
quoted_value=$(devloop_config "selftest.quoted.key")
# devloop-config-key: selftest.registered.key
dyn_value=$(devloop_config "selftest.dyn.$leaf")
FIXEOF
  cat > "$fx/unregistered.sh" <<'FIXEOF'
#!/bin/bash
bare_dyn=$(devloop_config "$some_key")
FIXEOF
  mined=$(_dc_mine_keys "$fx")
  if printf '%s\n' "$mined" | grep -qxF 'when'; then
    echo "check-defaults-complete: SELFTEST FAILED — comment-embedded phrase mined phantom key 'when' (PR #49 regression)" >&2
    rc=1
  fi
  if printf '%s\n' "$mined" | grep -qxF 'would'; then
    echo "check-defaults-complete: SELFTEST FAILED — comment-embedded phrase mined phantom key 'would' (LOOP22 regression)" >&2
    rc=1
  fi
  if ! printf '%s\n' "$mined" | grep -qxF 'selftest.real.key'; then
    echo "check-defaults-complete: SELFTEST FAILED — real call site 'selftest.real.key' was not mined" >&2
    rc=1
  fi
  if ! printf '%s\n' "$mined" | grep -qxF 'selftest.quoted.key'; then
    echo "check-defaults-complete: SELFTEST FAILED — quoted call site 'selftest.quoted.key' was not mined (AR-17 regression: the miner is blind to quoted keys again)" >&2
    rc=1
  fi
  if ! printf '%s\n' "$mined" | grep -qxF 'selftest.registered.key'; then
    echo "check-defaults-complete: SELFTEST FAILED — '# devloop-config-key:' registration was not ingested (AR-17 regression)" >&2
    rc=1
  fi
  if printf '%s\n' "$mined" | grep -qxE 'selftest|selftest\.dyn'; then
    echo "check-defaults-complete: SELFTEST FAILED — an interpolated key ('selftest.dyn.\$leaf') truncated to a literal prefix; such a prefix resolves as an OBJECT in defaults.json and would pass vacuously (AR-17 regression)" >&2
    rc=1
  fi
  unreg=$(_dc_unregistered_dyn "$fx")
  if ! printf '%s\n' "$unreg" | grep -qF 'unregistered.sh'; then
    echo "check-defaults-complete: SELFTEST FAILED — an unresolvable read with no registration comment was NOT flagged; the fail-closed rule is not fail-closed (AR-17 regression)" >&2
    rc=1
  fi
  if printf '%s\n' "$unreg" | grep -qF '/fixture.sh'; then
    echo "check-defaults-complete: SELFTEST FAILED — a REGISTERED unresolvable read was flagged; the fail-closed rule is a false positive (AR-17 regression)" >&2
    rc=1
  fi
  rm -rf "${fx:?}"
  return "$rc"
}

if _dc_selftest; then
  echo "check-defaults-complete: selftest ok (comments excluded from call-site mining; bare + quoted call sites and registered keys mined; interpolated keys never truncated; unregistered dynamic reads flagged)"
else
  echo "check-defaults-complete: 1 selftest FAILED" >&2
  exit 1
fi

fail=0
total_checked=0

for plugin_dir in "$repo_root"/plugins/*/; do
  plugin_dir="${plugin_dir%/}"
  plugin=$(basename "$plugin_dir")
  defaults="$plugin_dir/defaults.json"
  required="$plugin_dir/required-keys.txt"

  if [ ! -f "$defaults" ]; then
    echo "check-defaults-complete: $plugin: missing defaults.json" >&2
    fail=1
    continue
  fi

  # Fail-closed: an unresolvable read that registers nothing is invisible
  # to the miner below, so it is a failure in its own right rather than a
  # silently skipped call site (AR-17).
  while IFS= read -r dynfile; do
    [ -z "$dynfile" ] && continue
    echo "check-defaults-complete: $plugin: ${dynfile#$repo_root/} reads devloop_config with a non-literal key and registers nothing -- add '# devloop-config-key: <key> ...' beside the read naming the concrete keys it resolves to" >&2
    fail=1
  done <<DYN
$(_dc_unregistered_dyn "$plugin_dir")
DYN

  found_keys=$(_dc_mine_keys "$plugin_dir")

  if [ -z "$found_keys" ]; then
    continue
  fi

  while IFS= read -r key; do
    [ -z "$key" ] && continue
    total_checked=$((total_checked + 1))
    if jq -e --arg k "$key" '(getpath($k / ".")) != null' "$defaults" >/dev/null 2>&1; then
      continue
    fi
    if [ -f "$required" ] && grep -qxF "$key" "$required" 2>/dev/null; then
      continue
    fi
    echo "check-defaults-complete: $plugin: key '$key' has no defaults.json entry and is not listed in $plugin/required-keys.txt" >&2
    fail=1
  done <<KEYS
$found_keys
KEYS
done

# A silently-broken miner must not read as "0 unresolved keys -- pass". 40
# is a safe floor under the 66 keys plugins/ resolves today (AR-17).
if [ "$total_checked" -lt 40 ]; then
  echo "check-defaults-complete: the miner found only $total_checked key(s) -- expected >= 40; the miner itself is probably broken" >&2
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "check-defaults-complete: ok ($total_checked call-site key(s) checked)"
fi
exit "$fail"
