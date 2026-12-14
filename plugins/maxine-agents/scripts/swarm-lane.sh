#!/bin/bash
# scripts/swarm-lane.sh -- swarm lane journal: one single-line JSON file per in-flight lane at
# <git-common-dir>/maxine-agents/swarm/lanes/<CARD>.json (INSIDE the git dir: never dirties a consumer tree, needs no gitignore entry, shared
# across worktrees). The journal is a CHEAP REBUILDABLE INDEX, never the system of record: authoritative state stays durable (claims =
# refs, code = pushed worktree-agent-* branches, card state = kanban, merge truth = origin/main), which `recover` rebuilds from.
#
# Lane record fields (all optional except card):
#   card, branch, branches (every earlier branch of the lane, space-separated; kept by set, never set by hand), state, model, worktree, transcript, touches (csv), spawn_ts, updated_ts, rounds, pr, tier, src, head, base (the merge
#   queue's proven trio for a ci-wait re-entry), queued_tip (the tip the merge queue rebased; prune-card-branches.sh proves from it), last_bytes, nudged_ts, phase (the implementer's own mark: tdd-red | tdd-green | gate |
#   committing), agent_id (the harness agent id, the worktree suffix after "agent-"), progress (one short free-text line of where the lane is).
# state vocabulary: spawned | implementing | reviewing | rework | queued
#                   | merging | merged | escalated | failed | pushed
#                   | human-gate (PR open above the risk cap -- a person
#                     merges; ship-finish once verify-merged sees MERGED)
#                   | ci-wait (PR open, its checks pending or absent -- the
#                     queue exits 17; re-add on a later pass)
# "active" (the scheduler's WIP set) = spawned|implementing|reviewing|rework.
#
#   set <card> k=v ...      upsert; spawn_ts stamped on create, updated_ts on every set; ONLY the documented keys are kept
#                           (an undocumented k=v is dropped; integers emit as JSON numbers).
#   get <card> [<field>]    print the record line, or one field's value (rc 1 absent).     list [--state S]   one record per line (S filters).
#   active                  the active lanes (the WIP set).          stalled --minutes N   active lanes whose updated_ts is older than N minutes.
#   clear <card>            drop the journal entry (the lane's durable artifacts are untouched).
#   recover                 read-only resume view: journal vs local+remote worktree-agent-* branches, worktrees and claims (ACTION lines: see the `recover` arm).
# bash-3.2-safe; every subcommand exits 0 except get-absent (1) and an invalid card id (2, from set/get/clear; recover skips an invalid claim id instead).
set -u

_sl_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_sl_dir/kanban-lib.sh"

die() { echo "swarm-lane: $*" >&2; exit 2; }

root=$(_kanban_repo_root) || die "not in a git repo"
gc=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
[ -n "$gc" ] || die "cannot resolve the git dir"
lanes="$gc/maxine-agents/swarm/lanes"

ACTIVE_STATES="spawned implementing reviewing rework"

_sl_check_card() {
    # The one card-id validator: every subcommand that builds a path from a card
    # id runs it. The accepted set is [A-Za-z0-9._-], but an id may not
    # start with a dot or a dash (-rf would read as an option), so `.`, `..` and dotfiles never name a lane file.
    # LC_ALL=C: under bash 3.2 a UTF-8 collation range [A-Za-z] also accepts non-ASCII letters
    local LC_ALL=C
    case "$2" in
        *[!A-Za-z0-9._-]*|.*|-*) die "invalid card id '$2' ($1)" ;;
    esac
}

# Strings are JSON-escaped: \\ \" \t \n \r, and every other control byte (\001-\037, DEL) as \u00XX. The reader is not a general JSON
# decoder: it decodes exactly what the writer emits, so \u00XX is honoured below 0x80 only. recover re-escapes the decoded fields it prints
# (_sl_safe): \ as \\, control bytes as \u00XX, and C1 bytes (raw \200-\237 and UTF-8 \302\200-\302\237) as \u00XX. The C1 escape is on
# output only, NOT in the encoder: the decoder takes \u00XX below 0x80 only, so an encoder that wrote \u009b would not round-trip.
# Valid UTF-8 (e.g. e-acute) prints unchanged.
_sl_json_str() {
    # One awk pass (no bash pattern substitution: its backslash handling differs
    # between bash 3.2 and 5.x). \ " tab newline CR escape; every other control
    # byte (\001-\037 and DEL \177) becomes \u00XX so the line is strict JSON and
    # no ESC reaches a terminal; JSON allows DEL raw, but escaping it is
    # harmless and keeps the rule one range); every other byte is
    # copied as is. The input gets a trailing sentinel x that awk strips at END,
    # so $(...) cannot eat trailing newlines.
    local s
    s=$(printf '%sx' "$1" | LC_ALL=C awk '
        BEGIN {
            out = ""
            for (k = 1; k < 32; k++) ctl[sprintf("%c", k)] = sprintf("\\u%04x", k)
            ctl[sprintf("%c", 127)] = "\\u007f"
        }
        {
            if (NR > 1) out = out "\\n"
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c == "\\") c = "\\\\"
                else if (c == "\"") c = "\\\""
                else if (c == "\t") c = "\\t"
                else if (c == "\r") c = "\\r"
                else if (c in ctl) c = ctl[c]
                out = out c
            }
        }
        END { printf "%s", substr(out, 1, length(out) - 1) }')
    printf '"%s"' "$s"
}

_sl_safe() {
    # Print-safe form of free text for recover's ACTION lines.
    # In one awk pass: \ becomes \\ (so the output is reversible: a real newline
    # prints \u000a, the literal text \u000a prints \\u000a); every control byte
    # (\001-\037 and DEL, newline included) becomes \u00XX, so a decoded field
    # can neither add a line nor send ESC to a terminal; and every C1 control
    # (U+0080-U+009F) becomes \u00XX too, both the raw byte (\200-\237 on its
    # own) and its UTF-8 form (\302\200-\302\237) -- an 8-bit CSI (\233) is
    # live on some terminals. Valid UTF-8 (e.g. \303\251) prints unchanged, and
    # a \200-\237 byte that is a continuation byte of a valid sequence stays
    # part of it. The C1 escape lives HERE, on output only, not in
    # _sl_json_str: the decoder (_sl_field) honours \u00XX below 0x80 only, so
    # an encoder that wrote \u009b would not round-trip. Same sentinel trick as
    # _sl_json_str; no quoting.
    local s
    s=$(printf '%sx' "$1" | LC_ALL=C awk '
        BEGIN {
            out = ""
            for (k = 1; k < 32; k++) ctl[sprintf("%c", k)] = sprintf("\\u%04x", k)
            ctl[sprintf("%c", 127)] = "\\u007f"
            for (k = 1; k < 256; k++) ord[sprintf("%c", k)] = k
        }
        {
            if (NR > 1) out = out "\\u000a"
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c == "\\") c = "\\\\"
                else if (c in ctl) c = ctl[c]
                else {
                    v = ord[c] + 0
                    if (v >= 194 && v <= 244) {
                        need = (v < 224) ? 1 : ((v < 240) ? 2 : 3)
                        ok = (i + need <= n)
                        b1 = 0
                        for (j = 1; ok && j <= need; j++) {
                            b = ord[substr($0, i + j, 1)] + 0
                            if (j == 1) b1 = b
                            if (b < 128 || b > 191) ok = 0
                        }
                        if (ok && ((v == 224 && b1 < 160) || (v == 237 && b1 > 159) || (v == 240 && b1 < 144) || (v == 244 && b1 > 143))) ok = 0
                        if (ok) {
                            if (v == 194 && b1 < 160) c = sprintf("\\u%04x", b1)
                            else c = substr($0, i, 1 + need)
                            i += need
                        }
                    } else if (v >= 128 && v < 160) c = sprintf("\\u%04x", v)
                }
                out = out c
            }
        }
        END { printf "%s", substr(out, 1, length(out) - 1) }')
    printf '%s' "$s"
}

_sl_branch() {
    # A branch name for an ACTION line: the _sl_safe form, and when that
    # holds any byte outside [A-Za-z0-9._/-] (or starts with -) it is wrapped in
    # single quotes with '\'' for an embedded quote, so a name like
    # worktree-agent-$(id) or x;id can be pasted into a shell as one inert word.
    # Ordinary names print unchanged. The quoted text is the ESCAPED name: a name
    # with a backslash or control byte shows its escapes inside the quotes, so
    # pasting it can only fail to resolve a branch, never execute anything.
    # LC_ALL=C: bash 3.2 reads [A-Za-z] in a UTF-8 locale as a collation range, so a non-ASCII
    # letter (e-acute) would match it and the name would print unquoted
    local s LC_ALL=C
    # An empty name prints nothing, so the caller's ${pbr:-<no-branch>} fallback fires.
    [ -n "$1" ] || return 0
    s=$(_sl_safe "$1")
    case "$s" in
        -*|*[!A-Za-z0-9._/-]*)
            s=$(printf '%s' "$s" | LC_ALL=C sed "s/'/'\\\\''/g")
            printf "'%s'" "$s" ;;
        *) printf '%s' "$s" ;;
    esac
}

_sl_in_list() {
    # _sl_in_list <newline-joined list> <name>: exact whole-line match.
    # -F fixed text, -x whole line, -- ends options (a name may start with -).
    # An empty name, or one holding a newline (git ref names cannot), never
    # matches: a newline would make grep read several patterns.
    case "$2" in ''|*'
'*) return 1 ;; esac
    printf '%s\n' "$1" | LC_ALL=C grep -qxF -- "$2"
}

_sl_now() { date -u +%FT%TZ 2>/dev/null || printf '1970-01-01T00:00:00Z'; }

_sl_field() {
    # _sl_field <line> <key> -- string or bare-number value.
    local line="$1" key="$2" v n
    # The value may hold \" and \\ (_sl_json_str): read to the first UNESCAPED
    # quote, then decode, so a stored touch-set round-trips whole.
    v=$(printf '%s' "$line" | LC_ALL=C sed -En 's/.*"'"$key"'":"(([^"\\]|\\.)*)".*/\1/p')
    if [ -n "$v" ]; then
        # One awk pass, no marker and no bash pattern substitution (their
        # backslash handling differs between bash 3.2 and 5.x): \" \\ \t \n \r
        # decode, and \u00XX decodes to its byte (\u0000, a value >= 0x80 and a
        # malformed \u stay a plain u, the encoder never writes those); any other escape \x decodes to x (the backslash is dropped), and
        # every non-escape character is copied verbatim. A trailing
        # sentinel x keeps trailing newlines through $(...); bash strips it.
        v=$(printf '%s' "$v" | LC_ALL=C awk '
        function hx(t,    j, k, r) {
            r = 0
            for (j = 1; j <= 4; j++) {
                k = index("0123456789abcdef", tolower(substr(t, j, 1)))
                if (k == 0) return 0
                r = r * 16 + k - 1
            }
            return (r < 128) ? r : 0
        }
        {
            out = ""; n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c == "\\" && i < n) {
                    i++; d = substr($0, i, 1)
                    if (d == "t") c = "\t"
                    else if (d == "n") c = "\n"
                    else if (d == "r") c = "\r"
                    else if (d == "u" && i + 4 <= n && (h = hx(substr($0, i + 1, 4))) > 0) {
                        c = sprintf("%c", h); i += 4
                    }
                    else c = d
                }
                out = out c
            }
            printf "%sx", out
        }')
        v="${v%x}"
        printf '%s' "$v"
        return 0
    fi
    # C locale and no trailing newline (the set call-site sentinel must stay last).
    n=$(printf '%s' "$line" | LC_ALL=C sed -n 's/.*"'"$key"'":\([0-9][0-9]*\).*/\1/p')
    printf '%s' "$n"
}

cmd="${1:-}"
shift 2>/dev/null || true

case "$cmd" in
set)
    card="${1:-}"; [ -n "$card" ] || die "set requires a card id"
    shift
    _sl_check_card set "$card"
    mkdir -p "$lanes" 2>/dev/null || die "cannot create $lanes"
    f="$lanes/$card.json"
    old=""
    [ -f "$f" ] && old=$(head -1 "$f" 2>/dev/null)
    spawn_ts=$(_sl_field "$old" spawn_ts)
    [ -n "$spawn_ts" ] || spawn_ts=$(_sl_now)
    # Merge: existing fields survive unless overridden by a k=v arg.
    line="{\"card\":$(_sl_json_str "$card"),\"spawn_ts\":$(_sl_json_str "$spawn_ts"),\"updated_ts\":$(_sl_json_str "$(_sl_now)")"
    # a branch=<b> that replaces another branch moves the old one into branches, so the cleanup after a merge sees every
    # branch the lane used; git ref names hold no space, so a space separates the list
    nbr=""
    for kv in "$@"; do case "$kv" in (branch=*) nbr="${kv#*=}" ;; esac; done
    obr=$(_sl_field "$old" branch); brs=$(_sl_field "$old" branches)
    if [ -n "$nbr" ] && [ -n "$obr" ] && [ "$nbr" != "$obr" ]; then
        case " $brs " in (*" $obr "*) ;; (*) brs="${brs:+$brs }$obr" ;; esac
    fi
    keys="branch branches state model worktree transcript touches rounds pr tier src head base queued_tip last_bytes nudged_ts phase agent_id progress"
    for k in $keys; do
        v=""
        for kv in "$@"; do
            case "$kv" in
                "$k"=*) v="${kv#*=}" ;;
            esac
        done
        [ "$k" != branches ] || v="$brs"
        if [ -z "$v" ]; then
            # Sentinel x after the call: $(...) would strip a trailing newline
            # from a free-text field such as progress.
            v=$(_sl_field "$old" "$k"; printf x)
            v="${v%x}"
        fi
        [ -n "$v" ] || continue
        case "$k" in
            rounds|pr|last_bytes)
                case "$v" in
                    ''|*[!0-9]*) line="$line,\"$k\":$(_sl_json_str "$v")" ;;
                    *) line="$line,\"$k\":$v" ;;
                esac ;;
            *) line="$line,\"$k\":$(_sl_json_str "$v")" ;;
        esac
    done
    line="$line}"
    printf '%s\n' "$line" > "$f" || die "cannot write $f"
    printf '%s\n' "$line"
    ;;
get)
    card="${1:-}"; [ -n "$card" ] || die "get requires a card id"
    _sl_check_card get "$card"
    f="$lanes/$card.json"
    [ -f "$f" ] || exit 1
    if [ -n "${2:-}" ]; then
        case "$2" in *[!a-z_]*) die "invalid field name '$2' (get)" ;; esac
        v=$(_sl_field "$(head -1 "$f")" "$2")
        [ -n "$v" ] || exit 1
        printf '%s\n' "$v"
    else
        head -1 "$f"
    fi
    ;;
list|active)
    want=""
    [ "${1:-}" = "--state" ] && want="${2:-}"
    for f in "$lanes"/*.json; do
        [ -e "$f" ] || continue
        line=$(head -1 "$f")
        st=$(_sl_field "$line" state)
        if [ "$cmd" = "active" ]; then
            case " $ACTIVE_STATES " in
                *" $st "*) printf '%s\n' "$line" ;;
            esac
        elif [ -n "$want" ]; then
            [ "$st" = "$want" ] && printf '%s\n' "$line"
        else
            printf '%s\n' "$line"
        fi
    done
    exit 0
    ;;
stalled)
    mins=""
    [ "${1:-}" = "--minutes" ] && mins="${2:-}"
    case "$mins" in ''|*[!0-9]*) die "stalled requires --minutes N" ;; esac
    now_epoch=$(date -u +%s)
    for f in "$lanes"/*.json; do
        [ -e "$f" ] || continue
        line=$(head -1 "$f")
        st=$(_sl_field "$line" state)
        case " $ACTIVE_STATES " in
            *" $st "*) ;;
            *) continue ;;
        esac
        up=$(_sl_field "$line" updated_ts)
        up_epoch=$(date -u -d "$up" +%s 2>/dev/null \
            || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$up" +%s 2>/dev/null || echo 0)
        [ "$up_epoch" -gt 0 ] || continue
        age_min=$(( (now_epoch - up_epoch) / 60 ))
        [ "$age_min" -ge "$mins" ] && printf '%s\n' "$line"
    done
    exit 0
    ;;
clear)
    card="${1:-}"; [ -n "$card" ] || die "clear requires a card id"
    _sl_check_card clear "$card"
    rm -f "$lanes/$card.json" 2>/dev/null
    echo "cleared $card"
    ;;
# recover: prints one ACTION line per lane/orphan:
#   revive <card> <branch>            (worktree alive)
#   respawn-from-wip <card> <branch>  (worktree gone, branch survives)
#   re-review <card> <branch>
#   re-queue <card> <branch>
#   finalize-or-clear <card>          (terminal state left behind)
#   orphan-branch <branch>            (branch, no journal entry)
#   release-candidate <card>          (claim held, no journal entry)
# A branch name outside [A-Za-z0-9._/-] (or starting with -) is printed SHELL-QUOTED (single quotes, '\'' for an embedded quote), so it
# pastes as one inert word; ordinary names print as is. A claim id that is not a valid card id is skipped, with a stderr line
# "swarm-lane: recover: skipping claim <id> -- ...". A lane file whose card field is not a valid card id, or is not the file's own name, is
# skipped the same way ("skipping lane file ..."): the card prints unquoted in every row, so it must be a plain id (a card id may not start
# with . or -; exit 2 from set/get/clear). A lane whose branch starts with - keeps its state row but prints <branch-invalid> for the branch,
# with a stderr line (even quoted it reads as an option when pasted); a quote inside a value in a stderr line prints as '\''.
recover)
    # Durable sources first: branches (local + remote) + claims.
    # ls-remote matches its pattern against the tail of a ref from any /, so
    # -x/worktree-agent-1 comes back too: strip exactly the leading
    # "<sha><TAB>refs/heads/" (not up to the last refs/heads/ in the name), then keep
    # only names that really start with worktree-agent-. The local listing uses the
    # full refname, not %(refname:short): a branch that shares its name with a tag
    # shortens to heads/<name> and would be dropped by that filter.
    _sl_tab=$(printf '\t')
    branches=$( (git -C "$root" branch --list 'worktree-agent-*' --format='%(refname)' 2>/dev/null \
                     | sed 's#^refs/heads/##';
                 git -C "$root" ls-remote --heads origin 'worktree-agent-*' 2>/dev/null \
                     | sed "s/^[^$_sl_tab]*$_sl_tab""refs\/heads\///") \
                 | LC_ALL=C grep '^worktree-agent-' | sort -u )
    claims=$("$_sl_dir/claim-card.sh" list 2>/dev/null | sed -n 's/^\([^:]*\):.*/\1/p')
    wt_list=$(git -C "$root" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')

    journaled_branches=""
    nl=$(printf '\nx'); nl="${nl%x}"
    for f in "$lanes"/*.json; do
        [ -e "$f" ] || continue
        line=$(head -1 "$f")
        card=$(_sl_field "$line" card)
        # The decoded card is printed in every ACTION line, so it must be a valid
        # card id AND the lane file's own name; a hand-written lane with card
        # $(...) or x;y would otherwise print a line that runs code when pasted.
        # Skipped, not fatal, reported on stderr.
        fbase="${f##*/}"; fbase="${fbase%.json}"
        if [ "$card" != "$fbase" ] || ! ( _sl_check_card recover "$card" ) >/dev/null 2>&1; then
            echo "swarm-lane: recover: skipping lane file $(_sl_safe "$fbase") -- card '$(_sl_safe "$card" | LC_ALL=C sed "s/'/'\\\\''/g")' is not a valid card id or does not match the file name" >&2
            continue
        fi
        st=$(_sl_field "$line" state)
        br=$(_sl_field "$line" branch)
        # A branch that starts with - would print as an option-looking word even
        # inside single quotes ('-fx'). The branch is dropped
        # (never journaled, never matched) and the state row still prints, with
        # <branch-invalid> where the branch would go, so the lane is not stranded.
        # Orphan names are filtered separately, below.
        br_bad=0
        case "$br" in
            -*)
                echo "swarm-lane: recover: lane file $(_sl_safe "$fbase") -- branch '$(_sl_safe "$br" | LC_ALL=C sed "s/'/'\\\\''/g")' starts with - and would read as an option; branch not printed" >&2
                br=""; br_bad=1 ;;
        esac
        wt=$(_sl_field "$line" worktree)
        # One name per line, matched whole-line below. A name holding a newline is
        # not a branch git could hold, so it is never added (it would split into
        # two entries and could hide a real orphan.
        if [ -n "$br" ]; then
            case "$br" in *"$nl"*) ;; *) journaled_branches="$journaled_branches$br$nl" ;; esac
        fi
        # Decoded free text is re-escaped before it is printed.
        pcard=$(_sl_safe "$card"); pbr=$(_sl_branch "$br")
        [ "$br_bad" -eq 1 ] && pbr="<branch-invalid>"
        wt_alive=0
        if [ -n "$wt" ] && [ -d "$wt" ]; then
            case "$wt_list" in *"$wt"*) wt_alive=1 ;; esac
        fi
        case "$st" in
            spawned|implementing|rework)
                if [ "$wt_alive" -eq 1 ]; then
                    echo "revive $pcard ${pbr:-<no-branch>}"
                elif _sl_in_list "$branches" "$br"; then
                    echo "respawn-from-wip $pcard $pbr"
                else
                    echo "respawn-from-wip $pcard <branch-lost -- re-implement from the card>"
                fi
                ;;
            reviewing) echo "re-review $pcard ${pbr:-<no-branch>}" ;;
            queued|merging|ci-wait) echo "re-queue $pcard ${pbr:-<no-branch>}" ;;
            merged|escalated|failed) echo "finalize-or-clear $pcard" ;;
        esac
    done

    while IFS= read -r b; do
        [ -n "$b" ] || continue
        # The listing keeps only worktree-agent-* names, so this is defence in
        # depth: a word starting with - would read as an option when pasted.
        case "$b" in
            -*)
                echo "swarm-lane: recover: skipping orphan branch $(_sl_safe "$b" | LC_ALL=C sed "s/'/'\\\\''/g") -- starts with - and would read as an option" >&2
                continue ;;
        esac
        _sl_in_list "$journaled_branches" "$b" || echo "orphan-branch $(_sl_branch "$b")"
    done <<EOF
$branches
EOF

    while IFS= read -r c; do
        [ -n "$c" ] || continue
        # A claim id that is not a valid card id is skipped, not fatal.
        # The signal is kept on stderr, in claim-card.sh reap's "skipping" style.
        if ! ( _sl_check_card recover "$c" ) >/dev/null 2>&1; then
            echo "swarm-lane: recover: skipping claim $(_sl_safe "$c") -- id is not a valid card id" >&2
            continue
        fi
        [ -f "$lanes/$c.json" ] || echo "release-candidate $c"
    done <<EOF
$claims
EOF
    exit 0
    ;;
*)
    die "unknown command '${cmd:-}' (want set|get|list|active|stalled|clear|recover)"
    ;;
esac
