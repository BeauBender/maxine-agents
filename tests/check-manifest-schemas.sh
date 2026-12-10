#!/bin/bash
# tests/check-manifest-schemas.sh — schema/consistency checks for the
# marketplace + plugin manifests:
#   .claude-plugin/marketplace.json:
#     - top-level "name" present
#     - every plugins[] entry's "source" path exists on disk
#     - every plugins[] entry's "name" equals the "name" in the plugin.json
#       at that entry's source (the directory name is only a path)
#   plugins/*/.claude-plugin/plugin.json:
#     - "name" present
#     - the directory is the source of exactly one marketplace entry
#     - "version" present and semver-shaped (X.Y.Z, optional
#       -prerelease/+build metadata)
#     - "description" present (non-empty)
#   Planted trees under a temp root prove the name pairing and the
#   one-entry-per-directory rules fail when they should.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process
# substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"

fail=0
checked=0

fail_at() {
    echo "check-manifest-schemas: FAIL — $1" >&2
    fail=1
}

semver_shaped() {
    # semver_shaped <version-string> — rc 0 iff it looks like X.Y.Z with
    # optional -prerelease and/or +build metadata.
    printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
}

# check_root <root> — runs every manifest check against the tree at <root>.
check_root() {
    root="$1"
    marketplace="$root/.claude-plugin/marketplace.json"
    if [ ! -f "$marketplace" ]; then
        fail_at "missing $marketplace"
    else
        checked=$((checked + 1))
        mp_name=$(jq -r '.name // empty' "$marketplace" 2>/dev/null)
        if [ -z "$mp_name" ]; then
            fail_at "marketplace.json: missing/empty top-level \"name\""
        fi

        entry_count=$(jq -r '.plugins | length' "$marketplace" 2>/dev/null)
        entry_count="${entry_count:-0}"
        i=0
        while [ "$i" -lt "$entry_count" ]; do
            checked=$((checked + 1))
            entry_name=$(jq -r --argjson i "$i" '.plugins[$i].name // empty' "$marketplace" 2>/dev/null)
            entry_source=$(jq -r --argjson i "$i" '.plugins[$i].source // empty' "$marketplace" 2>/dev/null)

            if [ -z "$entry_name" ]; then
                fail_at "marketplace.json: plugins[$i] missing \"name\""
            fi
            if [ -z "$entry_source" ]; then
                fail_at "marketplace.json: plugins[$i] (\"$entry_name\") missing \"source\""
            else
                source_path="$root/${entry_source#./}"
                if [ ! -e "$source_path" ]; then
                    fail_at "marketplace.json: plugins[$i] (\"$entry_name\") source path does not exist: $entry_source"
                fi
                src_name=$(jq -r '.name // empty' "$source_path/.claude-plugin/plugin.json" 2>/dev/null)
                if [ -z "$src_name" ]; then
                    fail_at "marketplace.json: plugins[$i] (\"$entry_name\") source has no plugin.json name: $entry_source"
                elif [ -n "$entry_name" ] && [ "$entry_name" != "$src_name" ]; then
                    fail_at "marketplace.json: plugins[$i] name \"$entry_name\" does not match the plugin.json name \"$src_name\" at its source"
                fi
            fi
            i=$((i + 1))
        done
    fi

    for plugin_dir in "$root"/plugins/*/; do
        plugin_dir="${plugin_dir%/}"
        plugin=$(basename "$plugin_dir")
        manifest="$plugin_dir/.claude-plugin/plugin.json"

        checked=$((checked + 1))
        if [ ! -f "$manifest" ]; then
            fail_at "$plugin: missing .claude-plugin/plugin.json"
            continue
        fi

        pj_name=$(jq -r '.name // empty' "$manifest" 2>/dev/null)
        pj_version=$(jq -r '.version // empty' "$manifest" 2>/dev/null)
        pj_desc=$(jq -r '.description // empty' "$manifest" 2>/dev/null)

        if [ -z "$pj_name" ]; then
            fail_at "$plugin/.claude-plugin/plugin.json: missing \"name\""
        fi

        claims=0
        if [ -f "$marketplace" ]; then
            claims=$(jq -r --arg d "plugins/$plugin" '[.plugins[]? | select(((.source // "") | sub("^\\./"; "") | sub("/$"; "")) == $d)] | length' "$marketplace" 2>/dev/null)
            claims="${claims:-0}"
        fi
        if [ "$claims" -ne 1 ]; then
            fail_at "$plugin: directory is the source of $claims marketplace entries (expected exactly 1)"
        fi

        if [ -z "$pj_version" ]; then
            fail_at "$plugin/.claude-plugin/plugin.json: missing \"version\""
        elif ! semver_shaped "$pj_version"; then
            fail_at "$plugin/.claude-plugin/plugin.json: version \"$pj_version\" is not semver-shaped (X.Y.Z)"
        fi

        if [ -z "$pj_desc" ]; then
            fail_at "$plugin/.claude-plugin/plugin.json: missing/empty \"description\""
        fi
    done
}

check_root "${MANIFEST_ROOT:-$repo_root}"

# planted_case <label> <expected: pass|fail> <tree-root> — runs the checks in
# a subshell so the real run's counters stay untouched.
planted_case() {
    out=$( (fail=0; check_root "$3") 2>&1 )
    if printf '%s' "$out" | grep -q 'FAIL'; then got=fail; else got=pass; fi
    if [ "$got" != "$2" ]; then
        echo "check-manifest-schemas: planted case $1: expected $2, got $got" >&2
        printf '%s\n' "$out" >&2
        fail=1
    else
        echo "check-manifest-schemas: planted case $1: $got as expected"
    fi
}

# plant_tree <root> <entry-name> <plugin.json-name> <dir>
plant_tree() {
    mkdir -p "${1:?}/.claude-plugin" "${1:?}/plugins/${4:?}/.claude-plugin"
    printf '{"name":"mp","plugins":[{"name":"%s","source":"./plugins/%s"}]}\n' "$2" "$4" > "${1:?}/.claude-plugin/marketplace.json"
    printf '{"name":"%s","version":"1.0.0","description":"d"}\n' "$3" > "${1:?}/plugins/${4:?}/.claude-plugin/plugin.json"
}

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/manifest-schemas.XXXXXX") || { echo "check-manifest-schemas: FAIL — mktemp" >&2; exit 1; }
trap 'rm -rf "${tmp_root:?}"' EXIT
plant_tree "${tmp_root:?}/a" alpha beta a
planted_case "a (entry name differs from plugin.json name)" fail "${tmp_root:?}/a"
plant_tree "${tmp_root:?}/b" beta beta a
planted_case "b (renamed directory, names agree)" pass "${tmp_root:?}/b"
plant_tree "${tmp_root:?}/c" beta beta a
mkdir -p "${tmp_root:?}/c/plugins/c/.claude-plugin"
printf '{"name":"c","version":"1.0.0","description":"d"}\n' > "${tmp_root:?}/c/plugins/c/.claude-plugin/plugin.json"
planted_case "c (directory without a marketplace entry)" fail "${tmp_root:?}/c"

if [ "$fail" -eq 0 ]; then
    echo "check-manifest-schemas: ok ($checked manifest(s)/entries checked)"
    exit 0
fi
echo "check-manifest-schemas: FAILED (see FAIL lines above)." >&2
exit 1
