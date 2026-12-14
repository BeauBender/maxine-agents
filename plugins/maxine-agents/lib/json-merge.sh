# shellcheck shell=bash
# plugins/maxine-agents/lib/json-merge.sh -- depth-2 JSON merge on a string, no jq. Extracted from scripts/adopt-apply.sh;
# readiness-apply.sh merges into .claude/maxine-agents.json and .claude/settings.json the way adopt-apply.sh always has.
# One `<object>.<leaf>` or bare top-level key per call; every OTHER value is re-emitted verbatim, in document
# order, through lib/adopt-json.awk; arrays and nested objects pass through as raw JSON text. Depth 2 only.
# SOURCED, not executed: no set -e/-u. bash-3.2-safe: no arrays, mapfile, process substitution or ${var^^}.
# Usage (the caller owns the document in MAXINE_AGENTS_JSON; scratch under MAXINE_AGENTS_JSON_TMP when set):
#   . "$lib_dir/json-merge.sh"; MAXINE_AGENTS_JSON='{ "enabled": true }'
#   devloop_json_set docs.lint '"gate"'        # sets or appends docs.lint
#   devloop_json_set docs.lint '"off"' keep     # rc 3: the leaf exists, untouched
#   devloop_json_get docs.lint                  # prints the raw value; rc 1 when absent
#   devloop_json_keys [parent]                  # top-level keys, or one object's keys
# devloop_json_set rc: 0 written; 1 unparseable doc; 2 key deeper than two segments; 3 `keep` and the leaf exists; 4 parent not an object.

_MAXINE_AGENTS_JSON_AWK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/adopt-json.awk"

_djm_tmp() {
    [ -n "${MAXINE_AGENTS_JSON_TMP:-}" ] || MAXINE_AGENTS_JSON_TMP=$(mktemp -d "${TMPDIR:-/tmp}/devloop-json-merge.XXXXXX")
    printf '%s' "$MAXINE_AGENTS_JSON_TMP"
}
_djm_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
# _djm_obj_keys <file-with-one-json-object>
_djm_obj_keys() { awk -v mode=keys -f "$_MAXINE_AGENTS_JSON_AWK" "$1" 2>/dev/null; }
# _djm_obj_get <file-with-one-json-object> <key>   (prints nothing when absent)
_djm_obj_get()  { awk -v mode=get -v key="$2" -f "$_MAXINE_AGENTS_JSON_AWK" "$1" 2>/dev/null; }

# _djm_render_object <source-file> <indent> <set-key> <set-raw-value>
# Re-emits the object in <source-file>, in document order, replacing
# <set-key>'s value with <set-raw-value> (appending the key when absent).
_djm_render_object() {
    _dr_src="$1"; _dr_indent="$2"; _dr_key="$3"; _dr_val="$4"
    _dr_body=""; _dr_first=1; _dr_replaced=0
    _dr_keys=$(_djm_obj_keys "$_dr_src")
    while IFS= read -r _dr_k; do
        [ -z "$_dr_k" ] && continue
        if [ "$_dr_k" = "$_dr_key" ]; then
            _dr_raw="$_dr_val"; _dr_replaced=1
        else
            _dr_raw=$(_djm_obj_get "$_dr_src" "$_dr_k")
        fi
        if [ "$_dr_first" = 1 ]; then _dr_body="${_dr_indent}\"$(_djm_str "$_dr_k")\": $_dr_raw"; _dr_first=0
        else _dr_body="$_dr_body,
${_dr_indent}\"$(_djm_str "$_dr_k")\": $_dr_raw"
        fi
    done <<DJMEOF
$_dr_keys
DJMEOF
    if [ "$_dr_replaced" -eq 0 ]; then
        if [ "$_dr_first" = 1 ]; then _dr_body="${_dr_indent}\"$(_djm_str "$_dr_key")\": $_dr_val"
        else _dr_body="$_dr_body,
${_dr_indent}\"$(_djm_str "$_dr_key")\": $_dr_val"
        fi
    fi
    printf '%s' "$_dr_body"
}

# devloop_json_keys [parent] -- the document's top-level keys, or the keys of
# one top-level object; rc 1 when the parent is absent.
devloop_json_keys() {
    _dk_t=$(_djm_tmp)
    printf '%s\n' "$MAXINE_AGENTS_JSON" > "$_dk_t/keys.json"
    if [ -n "${1:-}" ]; then
        _dk_sub=$(_djm_obj_get "$_dk_t/keys.json" "$1")
        [ -n "$_dk_sub" ] || return 1
        printf '%s\n' "$_dk_sub" > "$_dk_t/keys-sub.json"
        _djm_obj_keys "$_dk_t/keys-sub.json"
    else
        _djm_obj_keys "$_dk_t/keys.json"
    fi
}

# devloop_json_get <dotted-key> -- the raw JSON value at a depth-1 or depth-2
# key (arrays/objects as their text); rc 1 when absent.
devloop_json_get() {
    _dg_t=$(_djm_tmp)
    printf '%s\n' "$MAXINE_AGENTS_JSON" > "$_dg_t/get.json"
    _dg_v=""
    case "$1" in
        (*.*)
            _dg_sub=$(_djm_obj_get "$_dg_t/get.json" "${1%%.*}")
            [ -n "$_dg_sub" ] || return 1
            printf '%s\n' "$_dg_sub" > "$_dg_t/get-sub.json"
            _dg_v=$(_djm_obj_get "$_dg_t/get-sub.json" "${1#*.}") ;;
        (*)
            _dg_v=$(_djm_obj_get "$_dg_t/get.json" "$1") ;;
    esac
    [ -n "$_dg_v" ] || return 1
    printf '%s\n' "$_dg_v"
}

# devloop_json_set <dotted-key> <raw-json-value> [keep] -- merge one key into
# MAXINE_AGENTS_JSON, preserving every other key. See the header for return codes.
devloop_json_set() {
    _ds_key="$1"; _ds_val="$2"; _ds_keep="${3:-}"
    _ds_t=$(_djm_tmp)
    _ds_top="$_ds_t/top.json"
    printf '%s\n' "$MAXINE_AGENTS_JSON" > "$_ds_top"
    _djm_obj_keys "$_ds_top" >/dev/null 2>&1 || return 1
    if [ "$_ds_keep" = "keep" ] && devloop_json_get "$_ds_key" >/dev/null 2>&1; then
        return 3
    fi
    case "$_ds_key" in
        (*.*)
            _ds_parent="${_ds_key%%.*}"
            _ds_leaf="${_ds_key#*.}"
            case "$_ds_leaf" in (*.*) return 2 ;; esac
            _ds_sub="$_ds_t/sub.json"
            _ds_sub_raw=$(_djm_obj_get "$_ds_top" "$_ds_parent")
            case "$_ds_sub_raw" in
                ('{'*|'') ;;
                (*) return 4 ;;
            esac
            if [ -z "$_ds_sub_raw" ]; then printf '{}\n' > "$_ds_sub"; else printf '%s\n' "$_ds_sub_raw" > "$_ds_sub"; fi
            _ds_new_sub=$(_djm_render_object "$_ds_sub" "    " "$_ds_leaf" "$_ds_val")
            _ds_new_sub="{
$_ds_new_sub
  }"
            _ds_body=$(_djm_render_object "$_ds_top" "  " "$_ds_parent" "$_ds_new_sub")
            ;;
        (*)
            _ds_body=$(_djm_render_object "$_ds_top" "  " "$_ds_key" "$_ds_val")
            ;;
    esac
    MAXINE_AGENTS_JSON="{
$_ds_body
}"
    return 0
}
