#!/bin/bash
# review-stamp.sh -- the review-panel stamp: the review-plane WRITER (write/amend) and READER (check/show) in one script, the same marker-plane idea
# as the tests-green stamp. /maxine-agents:review writes it; hooks/check-pre-pr.sh (gh pr create) and hooks/guard-risk-tier.sh (gh pr merge) read it;
# scripts/receipt.sh quotes it. Everything lives under the MAIN checkout's .claude/ (via `git rev-parse --git-common-dir`), so writer and readers agree
# from any worktree. The stamp records the tier computed at write time (`tier`); check takes the HIGHER of that and a fresh classification, so
# repointing the base cannot lower it; a tier that cannot be classified (risk-tier.sh gives nothing) is H (all three passes): the check fails closed.
#   write --head <sha> --base <sha> [--card <id>] --pass <name>=<report-file> ... [--accepted "<pass>:<Ix>: <reason>" ...] [--no-search "<reason>"]   |   places <card> --search '<regular expression>' [--head <ref>] [--base <ref>] -- <paths from the root of the repository>   (the list of every place with the same fault)
#   amend --head <new> --from <old> --accepted "<pass>:<Ix>: fixed in <sha7> | <reason>" ...
#   amend --rebased --from <old> --head <new> [--base <ref>]   |   amend --rebased --old-base <sha> --from <old> --head <new> [--base <ref>]
#   check --head <sha> [--base <ref>] [--card <id>] [--tier L|M|H]   |   show --head <sha> [--findings]   (print the stamp JSON, or the text of its older faults and Notes; rc 1 if none)   |   heading --head <sha> --pass <pass>:<id>   |   rounds <card>   (panels with findings since the last merge; rc 3 at the cap, rc 4 at the uncounted cap)
# Each subcommand's contract is documented above its arm below. Each passes[] entry is one JSON line (with important_ids), so the reader needs no jq;
# scalars are read via _devloop_getpath. amend copies each carried report to the new head's name; reports are pruned only once their stamp is gone
# (stamps after 7 days). bash 3.2 safe.
set -uo pipefail

_rs_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$_rs_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_rs_dir/../lib/doc-only.sh"
# the committed-config memo is plain variables; none inherited from the environment may plant a "hit"
! command -v devloop_committed_memo_reset >/dev/null 2>&1 || devloop_committed_memo_reset

cmd=""
# every refusal ends in _rs_stop: one of amend goes on to say what to run instead
_rs_stop() { [ "$cmd" != amend ] || _rs_next_panel; exit 2; }
die() { echo "review-stamp: $*" >&2; _rs_stop; }

gc=$(git rev-parse --git-common-dir 2>/dev/null) || die "not in a git repo"
gc_abs=$(cd "$gc" 2>/dev/null && pwd) || die "not in a git repo"
main_root=$(dirname "$gc_abs")
checks_dir="$main_root/.claude/.pr-checks"
reviews_dir="$checks_dir/reviews"

# _rs_json_str: JSON-escape one string. Backslash and quote are escaped, TAB
# becomes \t, NEWLINE becomes \n, every other control byte is stripped -- a
# raw control byte would make the stamp unparseable JSON.
_rs_tab=$(printf '\t'); _rs_rs=$(printf '\036')
_rs_json_str() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n' '\036' | tr -d '\000-\010\013-\035\037\177' \
        | sed "s/$_rs_tab/\\\\t/g; s/$_rs_rs/\\\\n/g"
}
_rs_bs=$(printf '\001')
_rs_unjson() {
    printf '%s' "$1" | sed "s/\\\\\\\\/$_rs_bs/g; s/\\\\\"/\"/g; s/\\\\n/ /g; s/\\\\t/ /g; s/$_rs_bs/\\\\/g"
}
# _rs_progress <card> <head> -- refresh the progress block of the open PR whose head is the stamped commit, wherever this
# checkout stands; best-effort, silent, never fails the stamp
_rs_progress() {
    [ -n "$1" ] && [ -n "$2" ] && [ -x "$_rs_dir/pr-progress.sh" ] || return 0
    "$_rs_dir/pr-progress.sh" sync-head "$1" "$2" >/dev/null 2>&1 </dev/null || true
    return 0
}
_rs_sha() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'; }
_rs_resolve() { git rev-parse --verify -q "$1^{commit}" 2>/dev/null || printf '%s' "$1"; }
_rs_stamp_path() { printf '%s/review-%s.json' "$checks_dir" "$1"; }
_rs_valid_pass() { case "$1" in correctness|security|spec) return 0 ;; *) return 1 ;; esac; }

# _rs_compute_tier <base> <head> <card> -- sets RS_TIER (L|M|H) and RS_TIER_NOTE.
# An unresolvable base or an unclassifiable diff is tier H (fail closed).
_rs_compute_tier() {
    local b="$1" h="$2" c="$3"
    local -a targs=()
    RS_TIER_NOTE=""
    if [ -z "$b" ] || ! git rev-parse --verify -q "$b^{commit}" >/dev/null 2>&1; then
        # no resolvable base = no diff to classify (risk-tier.sh would say L)
        RS_TIER=H; RS_TIER_NOTE=" (base '${b:-none}' does not resolve: tier forced to H)"
        return 0
    fi
    targs=(classify --base "$b" --head "$h")
    [ -n "$c" ] && targs+=(--card "$c")
    local v vre
    v=$("$_rs_dir/risk-tier.sh" "${targs[@]}" 2>/dev/null | grep '^tier=' | tail -1)
    # anchored on the verdict's fixed leading fields: a changed path's name inside reasons=(...)
    # cannot supply the tier (a file named "x tier=L y" lowered the panel a greedy sed chose)
    vre='^tier=([LMH]) planned=[^ ]* computed=[^ ]* cap=([LMH]) merge=(auto|human) files=[0-9]+ lines=[0-9]+ secrets=([0-9]+) '
    RS_TIER=""
    [[ "$v" =~ $vre ]] && RS_TIER="${BASH_REMATCH[1]}"
    [ -n "$RS_TIER" ] || { RS_TIER=H; RS_TIER_NOTE=" (tier unclassifiable: forced to H)"; }
}
_rs_tier_rank() { case "$1" in L) echo 1 ;; M) echo 2 ;; H) echo 3 ;; *) echo 0 ;; esac; }
# _rs_tier_max <a> <b> -- the higher tier; a non-empty invalid value reads as H
_rs_tier_max() {
    local a="$1" b="$2" ra rb
    [ -n "$a" ] && [ "$(_rs_tier_rank "$a")" -eq 0 ] && a=H
    [ -n "$b" ] && [ "$(_rs_tier_rank "$b")" -eq 0 ] && b=H
    ra=$(_rs_tier_rank "$a"); rb=$(_rs_tier_rank "$b")
    if [ "$ra" -ge "$rb" ]; then printf '%s' "$a"; else printf '%s' "$b"; fi
}

# _rs_need <tier> <card> -- the passes the tier needs
_rs_need() { case "$1" in L) printf 'correctness%s' "${2:+,spec}" ;; *) printf 'correctness,security,spec' ;; esac; }
# _rs_next_panel -- the way on after a refused amend: the passes that the tier of the change at the head needs (all three when
# it cannot be computed) and the write line for their reports, with capitals in place of what is not known. Without --base, a
# change that was reviewed against a parent (its two recorded forks differ) keeps the base its stamp records while the head stands
# on that parent and the default branch does not hold it; after that its base is not known, and the default branch is no guess for it
_rs_next_panel() {
    local h b c="$card" j fork dfork parent="" need line p reason
    j=$(cat "$(_rs_stamp_path "$(_rs_resolve "$from")")" 2>/dev/null)
    [ -n "$c" ] || c=$(_devloop_getpath "$j" card)
    h=$(git rev-parse --verify -q "$head^{commit}" 2>/dev/null)
    fork=$(_devloop_getpath "$j" fork); dfork=$(_devloop_getpath "$j" dfork)
    [ -z "$base" ] && [ -n "$dfork" ] && [ "$fork" != "$dfork" ] && parent=$(_devloop_getpath "$j" base)
    b=$(git rev-parse --verify -q "${base:-${parent:-$(devloop_default_base_ref)}}^{commit}" 2>/dev/null)
    if [ -n "$parent" ]; then
        ! git merge-base --is-ancestor "$b" "$(devloop_default_base_ref)" 2>/dev/null && git merge-base --is-ancestor "$fork" "$h" 2>/dev/null || b=""
    fi
    RS_TIER=H; RS_TIER_NOTE=" (--head does not resolve: tier forced to H)"
    [ -z "$h" ] || _rs_compute_tier "$b" "$h" "$c"
    [ -z "$parent" ] || [ -n "$b" ] \
        || RS_TIER_NOTE=" (the change was reviewed against a parent that is merged, gone or no longer under the head: put the commit it stands on now in place of BASE-SHA; the tier counts as H without it)"
    need=$(_rs_need "$RS_TIER" "$c")
    line="$(printf '%q' "$_rs_dir/review-stamp.sh") write --head ${h:-HEAD-SHA} --base ${b:-BASE-SHA}"
    [ -z "$c" ] || line="$line --card $(printf '%q' "$c")"
    for p in $(printf '%s' "$need" | tr ',' ' '); do line="$line --pass $p=REPORT-$p"; done
    reason=$(_devloop_getpath "$j" no_search)
    [ -z "$reason" ] || line="$line --no-search $(printf '%q' "$reason")"
    echo "review-stamp: the change is tier $RS_TIER and needs the passes $need$RS_TIER_NOTE; once /maxine-agents:review has run them on that head, stamp it with this line, each REPORT-<pass> replaced by the file of that pass's report:" >&2
    printf '  %s\n' "$line" >&2
}
# _rs_go_back <from> <head> -- for a stamp with nothing open: the advice to amend from the panel's own stamp behind it; nothing
# when the one behind it is gone, has no open Important to accept (as that stamp itself), or is no ancestor of the head
_rs_go_back() {
    local own="$1" p n=0 open
    [ "$(_devloop_getpath "$(cat "$(_rs_stamp_path "$own")")" important_open)" = 0 ] || return 0
    while [ "$n" -lt 50 ]; do
        p=$(_devloop_getpath "$(cat "$(_rs_stamp_path "$own")" 2>/dev/null)" amended_from)
        [ -n "$p" ] || break
        own="$p"; n=$((n + 1))
    done
    open=$(_devloop_getpath "$(cat "$(_rs_stamp_path "$own")" 2>/dev/null)" important_open)
    [ "${open:-0}" != 0 ] && git merge-base --is-ancestor "$own" "$2" 2>/dev/null || return 0
    printf ' -- nothing is open in the stamp for %s, which was amended itself: amend from the stamp of the panel, --from %s, with an --accepted entry for each of its open Importants' \
        "$(printf '%s' "$1" | cut -c1-7)" "$own"
}

# _rs_pass_lines <stamp-file> -- the passes[] entries, one per line
_rs_pass_lines() { grep '^    {"name":' "$1" 2>/dev/null | sed 's/,$//'; }
_rs_pfield() { printf '%s' "$1" | sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p"; }
_rs_pnum() { printf '%s' "$1" | sed -n "s/.*\"$2\":\\([0-9][0-9]*\\).*/\\1/p"; }
_rs_pids() { printf '%s' "$1" | sed -n 's/.*"important_ids":\[\([^]]*\)\].*/\1/p' | tr -d '"' | tr ',' ' '; }
# _rs_accepted_lines <stamp-file> -- the raw accepted[] strings, unescaped
_rs_accepted_lines() {
    awk '/^  "accepted": \[/{f=1;next} f&&/^  \]/{f=0} f{print}' "$1" 2>/dev/null \
        | sed 's/^    "//; s/",\{0,1\}$//' | while IFS= read -r l; do _rs_unjson "$l"; echo; done
}

# _rs_ids <report> <section-heading> <letter> -- bullet ids (B1/I1/N1) under a
# heading. Tolerant on purpose (a report that merely LOOKS different must not
# stamp clean): the heading is any `##`..`####` line whose text, after
# stripping #, spaces and ** , starts with <section-heading>; the items are
# `- B1`, `* B1`, `+ B1` or `1. B1` bullets (indented, bold ok). The section
# runs until the next heading of the same or a higher level: a deeper
# sub-heading (`#### Detail` inside `### Blockers`) does not end it.
_rs_ids() {
    awk -v h="$2" -v L="$3" '
        /^#+/ {
            n = 0; t = $0
            while (substr(t, 1, 1) == "#") { n++; t = substr(t, 2) }
            if (insec && n > secn) next
            sub(/^[ \t*]+/, "", t)
            insec = (n >= 2 && n <= 4 && index(t, h) == 1)
            secn = insec ? n : 0
            next
        }
        insec && (match($0, "^[ \t]*[-*+][ \t]+\\**" L "[0-9]+") || match($0, "^[ \t]*[0-9]+\\.[ \t]+\\**" L "[0-9]+")) {
            t = substr($0, RSTART, RLENGTH)
            sub(/^[ \t]*([-*+]|[0-9]+\.)[ \t]+\**/, "", t)
            print t
        }' "$1"
}

# _rs_items <report> <heading, lower case> <letter> -- the items under a heading with their text, one line per report line:
# "<id><TAB><line>" opens an item, "<TAB><line>" continues it. Unlike _rs_ids it reads code blocks: a heading or a bullet
# quoted in one is text, and so is a bullet nested in an item. The report's closing lines end the last item. A block that is never
# closed hides a heading behind it: a last "<TAB>" line says so.
# With a 4th argument it prints "line <n>: <line>" for what no item holds instead: text before the first item other than "none" (also
# with a reason: "None. I looked at X."), a bullet or an id beside the items, a bullet with an id behind a `# ` or closing line that ended the section, and a code block never closed when
# the section stands before or in it.
_rs_items() {
    LC_ALL=C awk -v h="$2" -v L="$3" -v un="${4:+1}" '
        function put(id) { if (un) return; for (; gap > 0; gap--) print "\t"; print id "\t" $0 }
        function name(s) { if (!named++) print s }
        {
            sub(/\r$/, ""); t = $0; sub(/^[ \t]+/, "", t); ind = length($0) - length(t)
            code = (fence != "")
            if (!code) sub(/^([-*+]|[0-9]+\.)[ \t]+/, "", t)
            c = substr(t, 1, 1); n = 0
            if (c == "`" || c == "~") while (substr(t, n + 1, 1) == c) n++
            t = substr(t, n + 1)
            if (code) { if (c == fence && n >= flen && t ~ /^[ \t]*$/) fence = "" }
            else if (n >= 3 && (c == "~" || index(t, "`") == 0)) { fence = c; flen = n; code = 1; hid = 0; opened = "line " NR ": " $0 }
        }
        /^(##|#[ \t])/ {
            n = 0; t = $0
            while (substr(t, 1, 1) == "#") { n++; t = substr(t, 2) }
            sub(/^[ \t*]+/, "", t); ours = (n >= 2 && n <= 4 && index(tolower(t), h) == 1)
            if (code) hid += ours
            else if (!insec || n <= secn) { lost = (n == 1 && (insec || lost)); insec = ours; seen += ours; secn = n; item = gap = 0; next }
        }
        !code && /^\**(Counted|Retrieval|Coverage):/ { if (insec) lost = 1; insec = 0 }
        !insec { if (un && lost && !code && $0 ~ ("^[ \t]*([-*+]|[0-9]+\\.)[ \t]+\\**" L "[0-9]")) name("line " NR ": " $0); next }
        !code && (!item || ind < first + 2) && match($0, "^[ \t]*([-*+]|[0-9]+\\.)[ \t]+\\**" L "[0-9]+") {
            t = substr($0, RSTART, RLENGTH)
            sub(/^[ \t]*([-*+]|[0-9]+\.)[ \t]+\**/, "", t)
            item = 1; first = ind; gap = 0; put(t)
            next
        }
        un {
            t = tolower($0); gsub(/[^a-z0-9\200-\377]/, "", t)
            why = (!item && !code && tolower($0) ~ /^[ \t*(]*([-+][ \t]+)?[ \t*(]*none[ \t*]*([.,:;-]|\342\200[\223\224])/)
            if (t != "" && t != "none" && !why && (!item || !code && ind < first + 2 && $0 ~ ("^([ \t]*([-*+]|[0-9]+\\.)[ \t]|[^A-Za-z0-9]*" L "[0-9])"))) name("line " NR ": " $0)
        }
        item { if ($0 ~ /^[ \t]*$/) gap++; else put("") }
        END {
            if (un && fence != "" && (seen || hid)) name(opened)
            if (!un && fence != "" && hid && !(insec && item))
                print "\tthe code block opened at " substr(opened, 1, index(opened, ":") - 1) " is never closed, so the items behind it are not shown"
        }' "$1"
}
# _rs_unproven -- of the items on stdin (_rs_items), the ids without a proof line: `Proof:`, `Proof.` or `Proof (run):` with
# text behind it, or on the next line when that is not the fix; "none", a dash with nothing behind it and the fix are no text
_rs_unproven() {
    LC_ALL=C awk '
        function hollow(s) {
            s = tolower(s); gsub(/\342\200[\223\224]/, "-", s)
            return s ~ /^[ \t*]*([-+][ \t]+)?(none|-+)([ \t*.,;]*$|[ \t*.,;]+(-+([ \t]|$)|fix[^a-z]))/ || s ~ /^[ \t*]*fix\**:/
        }
        function judge() { if (id != "" && !ok) printf "%s ", id }
        { t = $0; sub(/^[^\t]*\t/, "", t) }
        !/^\t/ { judge(); id = substr($0, 1, index($0, "\t") - 1); ok = want = 0 }
        t ~ /^[ \t]*$/ { next }
        want { want = 0; if (t !~ /^[ \t]*([-*+][ \t]+)?\**Fix([^A-Za-z]|$)/ && !hollow(t)) ok = 1 }
        match(t, /(^|[^A-Za-z])Proofs?\**([:.,]| \()/) {
            t = substr(t, RSTART + RLENGTH - 1); sub(/^(\([^)]*\))?[ \t*:.,]*/, "", t)
            if (t == "") want = 1; else if (t !~ /^-- / && !hollow(t)) ok = 1
        }
        END { judge() }'
}

_rs_acc_id() { # <accepted string> -> "<pass>:<Ix>" prefix
    printf '%s' "$1" | sed -n 's/^\([a-z]*:[A-Za-z0-9]*\):.*/\1/p'
}

# _rs_recompute <stamp-file> <accepted-file> -- prints "open_important unaccepted-list"
# (unaccepted-list is "pass:Ix,pass:Iy"); every accepted id must match an
# Important id or rc 2 + the offender on stderr.
_rs_recompute() {
    local stamp="$1" accf="$2" pl name ids id total=0 un="" a key found
    local all=""
    while IFS= read -r pl; do
        [ -n "$pl" ] || continue
        name=$(_rs_pfield "$pl" name)
        ids=$(_rs_pids "$pl")
        for id in $ids; do all="$all $name:$id"; done
    done <<RSE1
$(_rs_pass_lines "$stamp")
RSE1
    while IFS= read -r a; do
        [ -n "$a" ] || continue
        key=$(_rs_acc_id "$a")
        printf '%s' "$key" | grep -qE '^[a-z]+:[A-Za-z0-9]+$' || { echo "review-stamp: accepted entry '$a' is not '<pass>:<Ix>: <reason>'" >&2; return 2; }
        case " $all " in
            *" $key "*) ;;
            *) echo "review-stamp: accepted entry '$a' matches no Important id in that pass's report" >&2; return 2 ;;
        esac
    done < "$accf"
    for key in $all; do
        total=$((total + 1))
        found=0
        while IFS= read -r a; do
            [ -n "$a" ] || continue
            [ "$(_rs_acc_id "$a")" = "$key" ] && { found=1; break; }
        done < "$accf"
        if [ "$found" -eq 0 ]; then un="${un:+$un,}$key"; fi
    done
    local open=0
    if [ -n "$un" ]; then open=$(printf '%s' "$un" | tr ',' '\n' | grep -c .); fi
    printf '%s %s\n' "$open" "$un"
}

# _rs_branch_patch <from> <to> -- the change as a patch, independent of the
# operator's diff config and cwd. Every knob that can hide a path
# from the diff is pinned off: diff.relative (cwd-relative output),
# diff.ignoreSubmodules and a .gitmodules `ignore =` (gitlinks). The index
# lines keep their mode but lose the blob ids, so a symlink retarget and a
# same-text file edit stay distinct.
_rs_branch_patch() {
    git -c diff.noprefix=false -c diff.mnemonicPrefix=false -c core.quotePath=true \
        -c diff.relative=false -c diff.ignoreSubmodules=none \
        diff --no-ext-diff --no-textconv --no-color --no-renames --no-relative \
        --ignore-submodules=none --binary --full-index "$1" "$2" > "$tmpd/patch_raw" || return 1
    sed 's/^index [0-9a-f]*\.\.[0-9a-f]*/index/' "$tmpd/patch_raw"
}

# _rs_union_replay_diff <replay-tree> <head-tree> <attr-tree-ish> --:
# is <head-tree> the replay tree except for union-merged line ORDER? `git merge`
# and `git merge-tree --write-tree` put the two sides' entries of a merge=union
# file (CHANGELOG.md) in opposite orders, so a clean merge of the default
# branch into a lane never replays byte-identically through one. Returns 0 when
# every path that differs is (1) a regular file that .gitattributes in
# <attr-tree-ish> marks `merge=union`, with the same mode on both sides and the
# same sorted multiset of lines (`sort | uniq -c`, byte-compared; a difference
# in the final newline alone compares equal), and (2) a DOC-ONLY path
# (gate.docOnlyGlobs minus gate.docOnlyExclude, from the default branch's
# committed config). Returns 1 and prints the reason on stdout otherwise; a path
# that is not union-merged is always the one named, ahead of a union-merged path
# that failed.
# Where the attribute comes from: the tree <attr-tree-ish> (the DEFAULT BRANCH's,
# never the head's own, which a lane could edit to loosen the comparison), read
# from the main checkout so an anchored pattern (`/CHANGELOG.md`) matches whatever
# directory amend runs from (an unanchored one, `CHANGELOG.md`, matches at any
# depth), with the system and global attributes files switched off. Git's
# $GIT_DIR/info/attributes has no off switch, so (2) is the backstop: no code path
# is ever compared as a multiset, whatever an attribute source says. Git without
# `check-attr --source`, an unlistable or empty listing all fail closed (refuse).
_rs_union_replay_diff() {
    local ta="$1" tb="$2" attrs="$3" meta p val st om nm oid nid ubad="" n=0 nd
    git -c diff.relative=false diff-tree -r -z --raw --no-abbrev --no-renames \
        --no-relative --no-ext-diff --ignore-submodules=none "$ta" "$tb" > "$tmpd/ut_list" 2>/dev/null \
        || { echo "differs in a path the tree comparison could not list"; return 1; }
    # -z: NUL-separated ":<modes> <ids> <status>" and path, so a path with a tab,
    # a newline or a non-ASCII letter reaches check-attr as itself, unquoted
    while IFS= read -r -d '' meta && IFS= read -r -d '' p; do
        n=$((n + 1))
        # shellcheck disable=SC2086
        set -- $meta
        om="${1#:}"; nm="$2"; oid="$3"; nid="$4"; st="$5"
        val=$(GIT_ATTR_NOSYSTEM=1 git -C "$main_root" -c core.attributesFile=/dev/null \
            check-attr --source="$attrs" merge -- "$p" 2>/dev/null) \
            || { echo "cannot read the merge attribute from $attrs (git >= 2.40)"; return 1; }
        if [ "${val##*: }" != "union" ]; then
            echo "differs in $p, which is not union-merged"; return 1
        fi
        [ -z "$ubad" ] || continue
        case "$st:$om:$nm" in
            M:100644:100644|M:100755:100755) ;;
            *) ubad="differs in $p, a union-merged file whose mode or presence differs"; continue ;;
        esac
        { git cat-file blob "$oid" | LC_ALL=C sort | LC_ALL=C uniq -c; } > "$tmpd/ut_a" 2>/dev/null \
            && { git cat-file blob "$nid" | LC_ALL=C sort | LC_ALL=C uniq -c; } > "$tmpd/ut_b" 2>/dev/null \
            && cmp -s "$tmpd/ut_a" "$tmpd/ut_b" \
            || ubad="differs in $p, a union-merged file whose lines are not the same multiset"
    done < "$tmpd/ut_list"
    if [ "$n" -eq 0 ]; then echo "differs in no listable path"; return 1; fi
    if [ -n "$ubad" ]; then echo "$ubad"; return 1; fi
    # the doc-only backstop; names with a tab, newline, quote or backslash stay quoted
    # by git, match no glob, and refuse
    nd=$(git() { command git -c core.quotePath=false -c diff.relative=false "$@"; }
         DL_RISK_FROM_COMMITTED=1 devloop_first_non_doc_path "$ta" "$tb")
    if [ -n "$nd" ]; then
        echo "differs in $nd, which is not union-merged as a doc-only path (it matches no gate.docOnlyGlobs entry, or an excluded one)"
        return 1
    fi
    return 0
}

# _rs_version_replay <old-fork> <new-base> <old-head> -- the replay of <old-fork>..<old-head> onto
# <new-base> when its only conflict is the "version" line of plugin manifests (.claude-plugin/plugin.json),
# a line the change itself leaves alone and the new base changed (a release bump). That line is set to
# the new base's in the old fork and the old head, the replay is redone on those trees and must be clean.
# Prints the replay tree and writes the resolved paths to $tmpd/vr_paths; any other conflict, a manifest
# with no or several version lines, or a change that edits the line returns 1 (git >= 2.45 takes trees).
_rs_version_replay() {
    local mbo="$1" mbn="$2" from="$3" p c lo ln lf mode blob tb tf
    git merge-tree --write-tree --name-only --no-messages --merge-base="$mbo" "$mbn" "$from" > "$tmpd/vr_out" 2>/dev/null
    [ "$?" -eq 1 ] || return 1
    sed 1d "$tmpd/vr_out" | LC_ALL=C sort -u | grep . > "$tmpd/vr_paths" || return 1
    rm -f "$tmpd/vr_idx_o" "$tmpd/vr_idx_f"
    GIT_INDEX_FILE="$tmpd/vr_idx_o" git read-tree "$mbo" 2>/dev/null || return 1
    GIT_INDEX_FILE="$tmpd/vr_idx_f" git read-tree "$from" 2>/dev/null || return 1
    while IFS= read -r p; do
        case "$p" in
            (.claude-plugin/plugin.json|*/.claude-plugin/plugin.json) ;;
            (*) return 1 ;;
        esac
        for c in "$mbo" "$mbn" "$from"; do
            [ "$(git show "$c:$p" 2>/dev/null | grep -c -E '^[[:space:]]*"version"[[:space:]]*:')" = "1" ] || return 1
        done
        lo=$(git show "$mbo:$p" | grep -E '^[[:space:]]*"version"[[:space:]]*:')
        ln=$(git show "$mbn:$p" | grep -E '^[[:space:]]*"version"[[:space:]]*:')
        lf=$(git show "$from:$p" | grep -E '^[[:space:]]*"version"[[:space:]]*:')
        { [ "$lf" = "$lo" ] && [ "$ln" != "$lo" ]; } || return 1
        for c in o f; do
            if [ "$c" = o ]; then tb="$mbo"; else tb="$from"; fi
            mode=$(git ls-tree "$tb" -- "$p" | cut -d' ' -f1)
            case "$mode" in (100644|100755) ;; (*) return 1 ;; esac
            blob=$(git show "$tb:$p" | VR_LINE="$ln" awk '/^[[:space:]]*"version"[[:space:]]*:/ { print ENVIRON["VR_LINE"]; next } { print }' \
                | git hash-object -w --stdin) || return 1
            GIT_INDEX_FILE="$tmpd/vr_idx_$c" git update-index --cacheinfo "$mode,$blob,$p" || return 1
        done
    done < "$tmpd/vr_paths"
    tb=$(GIT_INDEX_FILE="$tmpd/vr_idx_o" git write-tree) || return 1
    tf=$(GIT_INDEX_FILE="$tmpd/vr_idx_f" git write-tree) || return 1
    git merge-tree --write-tree --merge-base="$tb" "$mbn" "$tf" 2>/dev/null
}

# _rs_default_fork <head> -- merge-base(head, the default branch), or nothing
_rs_default_fork() {
    local d
    d=$(devloop_default_base_ref)
    [ -n "$d" ] || return 0
    git merge-base "$1" "$d" 2>/dev/null || true
}

# _rs_is_default <ref> -- rc 0 when <ref> is the default branch's commit
_rs_is_default() {
    local d
    d=$(devloop_default_base_ref)
    [ -n "$d" ] && [ "$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null)" = "$(git rev-parse --verify -q "$d^{commit}" 2>/dev/null)" ]
}

# _rs_parent_base_ok <base> <head> -- a non-default --base must be a real
# stacked parent: a branch with commits the default branch does not have (an old
# default-branch commit as "parent" would let the replay hide a revert of later
# default-branch commits), and not the head itself or anything that contains it
# (which would make the fork leg pass trivially). Prints the reason.
_rs_parent_base_ok() {
    local b d
    b=$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null) || { echo "--base '$1' does not resolve to a commit"; return 1; }
    d=$(devloop_default_base_ref)
    [ -n "$d" ] || { echo "no default branch resolves to check --base '$1' against"; return 1; }
    if git merge-base --is-ancestor "$b" "$d" 2>/dev/null; then
        echo "--base '$1' is already on $d, so it is not an open stacked parent (use the default branch)"
        return 1
    fi
    if git merge-base --is-ancestor "$2" "$b" 2>/dev/null; then
        echo "--base '$1' contains the head itself, so it is not the head's parent"
        return 1
    fi
    return 0
}

# _rs_dfork_ok <stamp-json> <head> -- with a non-default --base, the stamp's
# recorded default-branch fork (`dfork`) must still be an ancestor of the head's
# merge-base with the default branch. A --base of the caller's choosing can then
# never hide a rewrite of the default branch under the stamp.
# A stamp without `dfork` fails closed. Prints the reason.
_rs_dfork_ok() {
    local df nf d
    df=$(_devloop_getpath "$1" dfork)
    [ -n "$df" ] || { echo "the stamp records no default-branch fork (an old stamp format, or no default branch), so a non-default --base cannot be checked"; return 1; }
    d=$(devloop_default_base_ref)
    [ -n "$d" ] || { echo "no default branch resolves to check the stamp's default-branch fork against"; return 1; }
    nf=$(git merge-base "$2" "$d" 2>/dev/null || true)
    if [ -z "$nf" ] || ! git merge-base --is-ancestor "$df" "$nf" 2>/dev/null; then
        echo "$d was rewritten under the stamp (its default-branch fork $(printf '%s' "$df" | cut -c1-7) is not an ancestor of $(printf '%s' "${nf:-nothing}" | cut -c1-7))"
        return 1
    fi
    return 0
}

# _rs_purged_ok <head> [<recorded-tips>] -- the head must not reach a commit the
# default branch once held and no longer contains. "Once held" comes from two sources:
#   - the tips the stamp recorded (`dtip`, space-separated: the default tip at write, plus
#     every earlier recorded tip an amend found the current tip no longer contains), which
#     covers, with no reflog at all, a later rewrite of commits the default branch held when
#     the stamp was written or last amended (a commit that landed after that is reflog-only);
#   - the default ref's reflog, both columns (a fresh clone logs no entry for its clone-time
#     tip; the first fetch after a rewrite logs it only as the OLD value). Unreachable
#     entries expire after gc.reflogExpireUnreachable (30 days by default) at the next gc.
# The purged set is every commit those tips reach minus what the current tip reaches, so it
# is empty unless the default branch was rewritten. A lane that merges a ref from before
# the rewrite (a stale local main) reaches into it even when its fork from the rewritten
# branch is unchanged (sees only the fork). A merge of the advanced default branch,
# a stacked parent's branch or unpushed local commits brings in nothing the default branch
# held and dropped, so it passes. No default branch: nothing to compare, nothing refused.
# A reflog line that is not a sha, or a git that cannot answer, refuses (fail closed).
# Matches commit ids, not content. Prints the reason.
_rs_purged_ok() {
    local d hit lf
    d=$(devloop_default_base_ref)
    [ -n "$d" ] || return 0
    : > "$tmpd/ptips"
    # the stamp's recorded tips: split by awk (no unquoted expansion, so no globbing); a token
    # that is not a commit id refuses, as a bad reflog line does
    printf '%s\n' "${2:-}" | awk '{for (i = 1; i <= NF; i++) print $i}' > "$tmpd/ptips"
    if LC_ALL=C grep -qvE '^[0-9a-f]{40}([0-9a-f]{24})?$' "$tmpd/ptips"; then
        echo "the stamp's dtip holds a token that is not a commit id, so purged history cannot be ruled out"; return 1
    fi
    if git reflog exists "$d" 2>/dev/null; then
        lf="$(git rev-parse --git-common-dir 2>/dev/null)/logs/$d"
        if [ -f "$lf" ]; then
            awk '{print $1; print $2}' "$lf" > "$tmpd/ptoks" 2>/dev/null \
                || { echo "cannot read the reflog of $d to look for purged history"; return 1; }
        else
            # no loose log file (reftable): new values only
            git -c log.showSignature=false log -g --format=%H "$d" > "$tmpd/ptoks" 2>/dev/null \
                || { echo "cannot read the reflog of $d to look for purged history"; return 1; }
        fi
        if LC_ALL=C grep -qvE '^[0-9a-f]{40}([0-9a-f]{24})?$' "$tmpd/ptoks"; then
            echo "the reflog of $d holds a line that is not a commit id, so purged history cannot be ruled out"; return 1
        fi
        LC_ALL=C grep -vE '^0+$' "$tmpd/ptoks" >> "$tmpd/ptips"
    fi
    [ -s "$tmpd/ptips" ] || return 0
    printf '^%s\n' "$d" >> "$tmpd/ptips"
    git -c log.showSignature=false rev-list --ignore-missing --stdin < "$tmpd/ptips" > "$tmpd/purged_raw" 2>/dev/null \
        || { echo "git rev-list failed while computing what $d no longer contains, so purged history cannot be ruled out"; return 1; }
    LC_ALL=C sort -u "$tmpd/purged_raw" > "$tmpd/purged"
    [ -s "$tmpd/purged" ] || return 0
    git rev-list "$1" "^$d" > "$tmpd/lane_raw" 2>/dev/null \
        || { echo "git rev-list failed on $(printf '%s' "$1" | cut -c1-7) ^$d, so purged history cannot be ruled out"; return 1; }
    LC_ALL=C sort -u "$tmpd/lane_raw" > "$tmpd/lane"
    hit=$(LC_ALL=C comm -12 "$tmpd/purged" "$tmpd/lane" | head -n 1)
    [ -z "$hit" ] && return 0
    echo "$(printf '%s' "$1" | cut -c1-7) reaches $(printf '%s' "$hit" | cut -c1-7), a commit $d once held and no longer contains (the default branch was rewritten and a ref from before the rewrite was merged)"
    return 1
}

# _rs_dtips <prior-dtip-list> -- the tips a new stamp records: the current default
# tip, plus each prior recorded tip it no longer contains (the evidence of a rewrite). It
# covers only commits the default branch held at write or amend time: a commit that lands
# later and is purged later is seen through the reflog alone.
_rs_dtips() {
    local d cur t out
    d=$(devloop_default_base_ref)
    [ -n "$d" ] || return 0
    cur=$(git rev-parse --verify -q "$d^{commit}" 2>/dev/null) || return 0
    out="$cur"
    # split by awk, not an unquoted expansion; only a 40- or 64-hex commit id is kept (amend
    # has already refused a stamp whose dtip holds anything else, in _rs_purged_ok)
    printf '%s\n' "${1:-}" | awk '{for (i = 1; i <= NF; i++) print $i}' > "$tmpd/dtips_in"
    while IFS= read -r t; do
        printf '%s\n' "$t" | LC_ALL=C grep -qE '^[0-9a-f]{40}([0-9a-f]{24})?$' || continue
        case " $out " in *" $t "*) continue ;; esac
        git merge-base --is-ancestor "$t" "$cur" 2>/dev/null && continue
        out="$out $t"
    done < "$tmpd/dtips_in"
    printf '%s' "$out"
}

# --- the list of places: every hit of one search on the commit the branch started from, a row each (file, line, text, answer).
# It stands beside the reports of its head, as <head>-places.tsv: "# <key><TAB><value>" lines, the line $_rs_cols, then the rows.
# write runs the search again, so a row that was taken out or changed by hand comes back without an answer. The answers were written by
# hand: no command loses one without saying so and without leaving it where it was.
_rs_cols="file${_rs_tab}line${_rs_tab}text${_rs_tab}answer"
_rs_test_globs='test/* */test/* tests/* */tests/* Tests/* */Tests/* *Tests/* spec/* */spec/* __tests__/* */__tests__/* test_* */test_* *_test.* *.test.* *_spec.* *.spec.* *-test.* *Test.* *Tests.*'
_rs_places_path() { printf '%s/%s-places.tsv' "$reviews_dir" "$1"; }
# _rs_places_field <list> <key> -- the values of a key, one per line
_rs_places_field() {
    LC_ALL=C awk -F '\t' -v k="# $2" '{ sub(/\r$/, "") } $1 == "file" && $2 == "line" && $3 == "text" { exit } $1 == k { print $2 }' "$1" 2>/dev/null
}
_rs_places_rows() { LC_ALL=C sed "1,/^$_rs_cols\$/d" "$1"; }
_rs_places_answers() { _rs_places_rows "$1" | LC_ALL=C awk -F '\t' '$4 != "" { n++ } END { print n + 0 }'; }

# _rs_places_read <list> -- the list as write and places make it, in $tmpd/read: an editor may have left CRLF, and a command that answers every
# row may have changed the line of column names too, so its first three fields are enough. The mark of an earlier look goes. rc 1 and a line that
# names the file (once) when it is damaged: nobody can tell then which answers it holds, and it is left as it is.
_rs_places_read() {
    local why
    : > "$tmpd/read"
    why=$(RS_OUT="$tmpd/read" LC_ALL=C awk -F '\t' '
        BEGIN { out = ENVIRON["RS_OUT"] }
        { sub(/\r$/, "") }
        !rows && $1 == "file" && $2 == "line" && $3 == "text" { rows = 1; print "file\tline\ttext\tanswer" > out; next }
        !rows {
            if ($1 ~ /^# (card|branch|start|search)$/) { if (seen[$1]++) { why = "it has a second line \"" $1 "\""; exit } val[$1] = $2 }
            print > out; next
        }
        /^[ \t]*$/ { next }
        NF < 3 { why = "line " NR " is no row"; exit }
        {
            a = $4; for (i = 5; i <= NF; i++) a = a " " $i
            gsub(/[\001-\037\177]+/, " ", a); gsub(/^ +| +$/, "", a)
            if (a ~ /^(test|card):/) sub(/ \((not in the tree|no such card|not checked)\)$/, "", a)
            if (match(a, /^(safe|test|card): */)) a = substr(a, 1, 5) " " substr(a, RLENGTH + 1)
            sub(/ $/, "", a); print $1 "\t" $2 "\t" $3 "\t" a > out
        }
        END {
            if (why == "" && !rows) why = "it has no line of column names (file, line, text, answer)"
            if (why == "" && val["# card"] == "") why = "it does not name its card"
            if (why == "" && val["# search"] == "") why = "it does not name its search"
            print why
        }' "$1" 2>/dev/null) || why="it cannot be opened"
    [ -n "$why" ] || return 0
    : > "$tmpd/read"
    [ "${RS_SAID:-}" = "$1" ] || echo "review-stamp: the list of places $1 is damaged ($why): its answers do not count, and it is left as it is. Repair it, or delete it and run places again" >&2
    RS_SAID="$1"
    return 1
}

# _rs_box <cmd> [args...] -- the command under the time limit of the list of places, 124 when it is reached
_rs_box() {
    # shellcheck source=/dev/null
    command -v devloop_bounded >/dev/null 2>&1 || . "$_rs_dir/../lib/bounded.sh"
    case "${REVIEW_STAMP_PLACES_TIMEOUT:-}" in (''|*[!0-9]*|0*|????*) set -- 20 "$@" ;; (*) set -- "$REVIEW_STAMP_PLACES_TIMEOUT" "$@" ;; esac
    devloop_bounded "$@"
}

# _rs_mode <key> -- review.<key> (environment, main checkout, defaults): report, block or off; any other value is named and read as report
# devloop-config-key: review.reportSource review.samePlaces
_rs_mode() {
    local m
    m=$(devloop_config "review.$1" report)
    case "$m" in
        report|block|off) ;;
        *) echo "review-stamp: review.$1 is '$m', not report, block or off -- read as report" >&2; m=report ;;
    esac
    printf '%s' "$m"
}

# _rs_tracker <id>... -- "<id> <kind>" for each of the cards that the tracker holds, with one read for all of them; rc 1 when it could not
# be read in the time limit. The kind is empty when none is recorded.
_rs_tracker() {
    _rs_box /bin/bash -c '
        cd "$1" || exit 1; d="$2"; shift 2; unset _MAXINE_AGENTS_ROOT_CACHE; export KANBAN_ROOT="${KANBAN_ROOT:-$PWD}"
        . "$d/kanban-lib.sh" && . "$d/kanban-issues-lib.sh" && . "$d/../lib/ref-store.sh" && . "$d/../lib/session-id.sh" && . "$d/kanban-refs-lib.sh" || exit 1
        src=$(_kanban_effective_source "") || exit 1
        case "$src" in
            issues)
                repo=$(_kanban_issues_repo) || exit 1
                if [ $# -eq 1 ]; then label="id:$1"; n=1; else label=""; n=$(_issues_rest_all_limit); fi
                rows=$(_issues_rest_list "$repo" all "$label" "$n" "[.labels[].name] | [(.[] | select(startswith(\"id:\")) | .[3:]), (.[] | select(startswith(\"kind:\")) | .[5:])] | join(\" \")") || exit 1 ;;
            refs) rows=$(refs_all_card_ids) || exit 1 ;;
            *) rows="" ;;
        esac
        for id in "$@"; do
            case "$src" in
                issues) printf "%s\n" "$rows" | awk -v id="$id" "\$1 == id { print id, \$2; exit }" ;;
                refs) if printf "%s\n" "$rows" | grep -qxF -- "$id"; then f=$(mktemp) && _refs_show_payload "$id" > "$f"; echo "$id $(card_field "$f" kind)"; rm -f "$f"; fi ;;
                *) if f=$(card_file "$id"); then echo "$id $(card_field "$f" kind)"; fi ;;
            esac
        done
        exit 0' _ "$main_root" "$_rs_dir" "$@" 2>/dev/null </dev/null
}

# _rs_places_old <card> -- sets RS_OLD to the newest list of the card that belongs to the branch of $head, and reads it into $tmpd/read; both are
# empty when there is none. It is the head's own, that of an earlier commit of the branch, or one made on a branch that now holds the head (its
# commits were rebased since). RS_KEEP is not empty when the head has a list that nothing may write over: a damaged one, or another card's.
_rs_places_old() {
    local own f s b
    RS_OLD=""; RS_KEEP=""; : > "$tmpd/read"
    own=$(_rs_places_path "$head")
    if [ -e "$own" ]; then
        if ! _rs_places_read "$own"; then RS_KEEP="the list of $head7 is damaged: repair or delete $own"
        elif [ "$(_rs_places_field "$own" card)" != "$1" ]; then
            RS_KEEP="$head7 has the list of $(_rs_places_field "$own" card) already: $own"; : > "$tmpd/read"
        else RS_OLD="$own"; fi
        return 0
    fi
    # shellcheck disable=SC2012 # by age, and the names are a sha and a suffix
    ls -t "$reviews_dir"/*-places.tsv > "$tmpd/lists" 2>/dev/null
    while IFS= read -r f; do
        s=$(_rs_places_field "$f" card | sed -n 1p)
        [ "$s" = "$1" ] || [ -z "$s" ] || continue
        s=${f##*/}; b=$(_rs_places_field "$f" branch | grep '^refs/heads/' | sed -n 1p)
        git merge-base --is-ancestor "${s%-places.tsv}" "$head" 2>/dev/null \
            || { [ -n "$b" ] && git merge-base --is-ancestor "$head" "$b" 2>/dev/null; } || continue
        if _rs_places_read "$f"; then RS_OLD="$f"; return 0; fi
    done < "$tmpd/lists"
}

# _rs_places_save <list> -- the list becomes that of $head. When it has fewer answers than the one it was made from ($RS_OLD, in $tmpd/read),
# that one is kept beside it as it was, and the message says how many are missing. Each copy has a name of its own (.old, .old2, .old3 ...): the
# answers in an earlier one are in no other file
_rs_places_save() {
    local own lost keep last="" i=1
    own=$(_rs_places_path "$head")
    lost=$(( $(_rs_places_answers "$tmpd/read") - $(_rs_places_answers "$1") ))
    if [ "$lost" -gt 0 ]; then
        keep="$own.old"
        while [ -e "$keep" ]; do last="$keep"; i=$((i + 1)); keep="$own.old$i"; done
        { [ -n "$last" ] && cmp -s "$RS_OLD" "$last" && keep="$last"; } || cp "$RS_OLD" "$keep" || return 1
        echo "review-stamp: $lost answer(s) of the list of places could not be taken over, because their lines changed or are not among the hits any more; the list as it was: $keep" >&2
    fi
    # by a rename, so that a full disk does not leave half a list
    cp "$1" "$own.new" && mv -f "$own.new" "$own" || { rm -f "$own.new"; return 1; }
}

# _rs_places_prune -- a list without a stamp goes after 7 days, and its copies with it, but not while the branch it was made on exists: a lane can
# wait longer than that for its review. Copies whose list is gone go by the same rule. A file that goes with answers in it is named, with their
# number, counted without the line of column names: a damaged list may have lost it. What a killed run left as .new is a copy: its age is enough.
_rs_places_prune() {
    local f s b n
    find "$reviews_dir" -type f -name '*-places.tsv.new' -mtime +7 -exec rm -f {} + 2>/dev/null
    for f in "$reviews_dir"/*-places.tsv "$reviews_dir"/*-places.tsv.old*; do
        [ -f "$f" ] || continue
        s="${f%-places.tsv*}-places.tsv"
        [ "$s" = "$f" ] || [ ! -f "$s" ] || continue
        s=${f##*/}; s=${s%-places.tsv*}
        [ "$s" != "$head" ] && [ ! -f "$(_rs_stamp_path "$s")" ] && [ -n "$(find "$f" -mtime +7)" ] || continue
        b=$(_rs_places_field "$f" branch | grep '^refs/heads/' | sed -n 1p)
        [ -z "$b" ] || ! git show-ref --verify -q "$b" || continue
        for s in "$f" "$f".old*; do
            [ -f "$s" ] || continue
            n=$(LC_ALL=C awk -F '\t' '{ sub(/\r$/, "") } $2 ~ /^[0-9]+$/ && $4 != "" { n++ } END { print n + 0 }' "$s")
            rm -f "$s" || continue
            [ "$n" = 0 ] || echo "review-stamp: removed a list of places with $n answer(s), because it is older than 7 days, its head has no stamp and it names no branch that still exists: $s" >&2
        done
    done
}

# _rs_places_make -- runs $search over ${paths[@]} (from the root of the repository) on the merge base of $head and
# $base, and writes the list to $tmpd/places, with the answers of the old list ($tmpd/read): by file and text, the same text twice in a file in its
# order; when the number of such lines changed, nobody can tell which is which, and they lose their answers. rc 1 + RS_WHY when it is refused:
# no hit on a line that the branch changes (the old side of its diff, so a renamed file counts with its old name), too many hits, a failure.
# Added lines change no old line; they count for the two they stand between, since a check put before a faulty line leaves the line as it is.
_rs_places_make() {
    local start top b p
    local -a st=()
    RS_WHY=""
    command -v perl >/dev/null 2>&1 || { RS_WHY="perl is not on PATH"; return 1; }
    start=$(git merge-base "$head" "$base" 2>/dev/null) || { RS_WHY="$head7 and '$base' have no commit in common"; return 1; }
    top=$(git rev-parse --show-toplevel 2>/dev/null) || top=.
    _rs_box git -C "$top" diff --no-ext-diff --no-textconv --no-color --no-relative --ignore-submodules=none -M -U0 \
        --inter-hunk-context=0 --src-prefix=a/ --dst-prefix=b/ "$start" "$head" > "$tmpd/places_diff" 2>/dev/null \
        || { RS_WHY="the diff from $(printf '%s' "$start" | cut -c1-7) could not be read in time"; return 1; }
    # bytes, not letters: in another locale a line that is no valid text is no hit
    LC_ALL=C _rs_box git -C "$top" grep -nzIE --full-name --no-color --no-column --no-recurse-submodules -e "$search" "$start" -- \
        ${paths[@]+"${paths[@]}"} 2> "$tmpd/places_err" | LC_ALL=C perl -e '
        my ($start, $diff, $old, $cols) = @ARGV; my (@hit, %ch, %was, %now, %at); my ($f, $skip, $in, $on) = ("", 0, 0, 0);
        sub clean {
            my $s = shift; $s =~ s/\r\z//; my $all = $s; my $u = $s;
            $s =~ s/([\x80-\xff])/sprintf "\\x%02x", ord $1/ge unless utf8::decode($u);
            $s =~ s/\t/\\t/g; $s =~ s/([\x00-\x1f\x7f])/sprintf "\\x%02x", ord $1/ge;
            if (length $s > 300) {
                my $h = 7; $h = ($h * 31 + $_) % 4294967291 for unpack "C*", $all;
                $s = substr($s, 0, 300); $s =~ s/[\xc0-\xff][\x80-\xbf]*\z//; $s .= sprintf " [cut: %d bytes, checksum %08x]", length $all, $h;
            }
            return $s;
        }
        while (<STDIN>) {
            /\A\Q$start\E:([^\0]*)\0([0-9]+)[\0:](.*?)\n?\z/s or exit 4;   # older git ends the number with a colon
            push @hit, [$1, $2, clean($3)]; exit 5 if @hit > 100;
        }
        exit 3 unless @hit;
        open(my $d, "<", $diff) or exit 4;
        while (<$d>) {
            if ($skip) { $skip-- unless /^\\/ }
            elsif (/^--- (.*?)\t?\n/) {
                $f = $1;
                $f =~ s/\\([0-7]{3}|.)/my $c = $1; $c =~ m{^[0-7]{3}} ? chr oct $c : ({a => "\a", b => "\b", t => "\t", n => "\n", v => "\x0b", f => "\f", r => "\r"}->{$c} || $c)/ge if $f =~ s/^"(.*)"\z/$1/;
                $f =~ s{^a/}{};
            }
            elsif (/^\@\@ -([0-9]+)(?:,([0-9]+))? \+[0-9]+(?:,([0-9]+))? \@\@/) {
                my ($a, $n, $m) = ($1, defined $2 ? $2 : 1, defined $3 ? $3 : 1);
                $skip = $n + $m; $ch{$f}{$_} = 1 for $a .. $a + ($n ? $n - 1 : 1);
            }
        }
        $on ||= $ch{$_->[0]}{$_->[1]} for @hit; exit 3 unless $on;
        open(my $o, "<", $old) or exit 4;
        while (<$o>) {
            chomp; if (!$in) { $in = $_ eq $cols; next }
            my ($p, $l, $t, $a) = split /\t/, $_, 4; push @{$was{"$p\t$t"}}, $a;
        }
        $_->[0] = clean($_->[0]), $now{"$_->[0]\t$_->[2]"}++ for @hit;
        for (@hit) {
            my $k = "$_->[0]\t$_->[2]"; my $w = $was{$k}; my $i = $at{$k}++;
            print join("\t", @$_, $w && @$w == $now{$k} ? $w->[$i] : ""), "\n";
        }' "$start" "$tmpd/places_diff" "$tmpd/read" "$_rs_cols" > "$tmpd/places_rows"
    st=("${PIPESTATUS[@]}")
    case "${st[1]}:${st[0]}" in
        5:*) RS_WHY="it finds more than 100 places: narrow the search or cut the card"; return 1 ;;
        *:124) RS_WHY="it did not finish in time: narrow the search or its paths"; return 1 ;;
        0:0) ;;
        3:0|3:1) RS_WHY="none of its hits on $(printf '%s' "$start" | cut -c1-7) lies on a line that the commits up to $head7 change, so it does not describe the fault that was fixed (a change that is not committed does not count, and the paths are read from the root of the repository)"; return 1 ;;
        *) RS_WHY=$(LC_ALL=C tr -d '\000-\010\013-\037\177' < "$tmpd/places_err" | sed -n 1p); RS_WHY="${RS_WHY:-its hits could not be read (git grep ${st[0]}, perl ${st[1]})}"; return 1 ;;
    esac
    b=$(git symbolic-ref -q HEAD 2>/dev/null)
    [ "$(git rev-parse HEAD 2>/dev/null)" = "$head" ] || b=""
    [ -n "$b" ] || b=$(_rs_places_field "$tmpd/read" branch)
    {
        printf '# Each row is a place with the same fault, as it stood where the branch started. Put an answer behind the last tab of every row: fixed, safe: <reason>, test: <name of a test> or card: <ID>\n'
        printf '# %s\t%s\n' card "$card" branch "$b" start "$start" search "$search"
        for p in ${paths[@]+"${paths[@]}"}; do printf '# path\t%s\n' "$p"; done
        printf '%s\n' "$_rs_cols"
        cat "$tmpd/places_rows"
    } > "$tmpd/places"
}

# _rs_places_tests <file of names> -- those of the names that the tree of $head has as a test: the path of a test file, or a word in one. One
# look for all the words; rc 1 when it could not be made in the time limit
_rs_places_tests() {
    local n g rc
    local -a specs=()
    while IFS= read -r g; do specs+=(":(top)$g"); done <<RSG
$(printf '%s' "$_rs_test_globs" | tr ' ' '\n')
RSG
    while IFS= read -r n; do
        [ "$(git cat-file -t "$head:$n" 2>/dev/null)" = blob ] || continue
        for g in "${specs[@]}"; do
            # shellcheck disable=SC2254 # the glob is meant as one
            case "$n" in (${g#":(top)"}) printf '%s\n' "$n"; break ;; esac
        done
    done < "$1"
    [ -s "$1" ] || return 0
    LC_ALL=C _rs_box git grep -hIwF --no-line-number --no-column --no-color --no-recurse-submodules -f "$1" "$head" -- "${specs[@]}" > "$tmpd/test_lines" 2>/dev/null
    rc=$?
    # the whole lines, since -o gives only the first of two names that overlap
    LC_ALL=C _rs_box awk '
        FILENAME == ARGV[1] { want[$0]; next }
        { for (n in want) for (at = 0; i = index(substr($0, at + 1), n); at += i) {
            if (at + i > 1 && substr($0, at + i - 1, 1) ~ /[A-Za-z0-9_]/ || substr($0, at + i + length(n), 1) ~ /[A-Za-z0-9_]/) continue
            print n; delete want[n]; break
        } }' "$1" "$tmpd/test_lines" || return 1
    [ "$rc" -le 1 ]
}

# _rs_places_judge <list> -- the list on stdout with a mark behind each answer that does not hold: a test that the tree of $head does not have, a
# card that the tracker does not have. One that could not be looked up is marked as not checked, and that row stays answered.
_rs_places_judge() {
    local ids looked=1 tested=1
    : > "$tmpd/known"
    _rs_places_rows "$1" | LC_ALL=C awk -F '\t' '$4 ~ /^test: ./ { print substr($4, 7) }' | LC_ALL=C sort -u > "$tmpd/names"
    _rs_places_tests "$tmpd/names" > "$tmpd/held" || tested=0
    ids=$(_rs_places_rows "$1" | sed -n "s/^.*${_rs_tab}card: //p" | grep -xE '[A-Za-z0-9][A-Za-z0-9._-]*' | sort -u)
    # shellcheck disable=SC2086 # split on purpose: each id is one word of letters, digits, ".", "_" and "-"
    [ -z "$ids" ] || _rs_tracker $ids > "$tmpd/known" || looked=0
    LC_ALL=C awk -F '\t' -v OFS='\t' -v cols="$_rs_cols" -v tested="$tested" -v looked="$looked" '
        FILENAME == ARGV[1] { held[$0]; next }
        FILENAME == ARGV[2] { sub(/ .*/, ""); known[$0]; next }
        !rows { rows = ($0 == cols); print; next }
        $4 ~ /^test: ./ && !(substr($4, 7) in held) { $4 = $4 (tested ? " (not in the tree)" : " (not checked)") }
        $4 ~ /^card: ./ && (!looked || !(substr($4, 7) in known)) { $4 = $4 (looked ? " (no such card)" : " (not checked)") }
        { print }' "$tmpd/held" "$tmpd/known" "$1"
}

# _rs_places_count <list> -- "<rows> <fixed> <safe> <test> <card> <not checked> <without an answer that holds> <file:line of the first of those>"
_rs_places_count() {
    _rs_places_rows "$1" | LC_ALL=C awk -F '\t' '
        { n++ }
        $4 == "fixed" { f++; next }
        $4 ~ /^safe: ./ { s++; next }
        $4 ~ /^test: ./ && $4 !~ / \(not in the tree\)$/ { t++; if ($4 ~ / \(not checked\)$/) u++; next }
        $4 ~ /^card: ./ && $4 !~ / \(no such card\)$/ { c++; if ($4 ~ / \(not checked\)$/) u++; next }
        { if (!o++) first = $1 ":" $2 }
        END { printf "%d %d %d %d %d %d %d %s\n", n, f, s, t, c, u, o, first }'
}

# _rs_places_json <searched: true|false> -- the stamp's line for the list of $head; false when the search was not run again for it
_rs_places_json() {
    local f n fixed safe tested carded unread open first
    f=$(_rs_places_path "$head")
    read -r n fixed safe tested carded unread open first <<RSC
$(_rs_places_count "$f")
RSC
    printf '  "places": {"rows":%s,"fixed":%s,"safe":%s,"test":%s,"card":%s,"not_checked":%s,"open":%s,"searched":%s,"report":".claude/.pr-checks/reviews/%s","sha256":"%s"},' \
        "$n" "$fixed" "$safe" "$tested" "$carded" "$unread" "$open" "$1" "${f##*/}" "$(_rs_sha "$f")"
}

# _rs_same_places <mode> -- write's part: sets STAMP_PLACES, and says what is missing for a card of `kind: fix` whose change touches more than
# tests and documents. review.samePlaces: report (the default) stamps all the same, block refuses, off looks nothing up.
_rs_same_places() {
    local mode="$1" why="" n start kind globs searched=true
    [ "$mode" != off ] && [ -n "$card" ] && [ -z "$no_search" ] || return 0
    _rs_places_old "$card"
    if [ -z "$RS_OLD" ]; then
        why="nothing shows the search for the same fault elsewhere: ${RS_KEEP:-run 'review-stamp.sh places $card --search <regular expression> -- <paths>' and answer its rows}, or give write --no-search \"<reason>\""
    else
        search=$(_rs_places_field "$tmpd/read" search); paths=()
        while IFS= read -r n; do [ -z "$n" ] || paths+=("$n"); done <<RSP
$(_rs_places_field "$tmpd/read" path)
RSP
        if ! _rs_places_make; then
            searched=false; cp "$tmpd/read" "$tmpd/places"
            why="the search for the same fault elsewhere could not be run again for $head7: $RS_WHY"
        fi
        _rs_places_judge "$tmpd/places" > "$tmpd/places_judged" && _rs_places_save "$tmpd/places_judged" || die "cannot save the list of places to $(_rs_places_path "$head")"
        read -r _ _ _ _ _ _ n start <<RSF
$(_rs_places_count "$tmpd/places_judged")
RSF
        [ "$n" = 0 ] || why="${why:+$why; }$n of the places with the same fault have no answer that holds (the first is $start): answer them in $(_rs_places_path "$head") and run write again"
        STAMP_PLACES=$(_rs_places_json "$searched")
    fi
    [ -n "$why" ] || return 0
    start=$(git merge-base "$head" "$base" 2>/dev/null) || start="$base"
    globs="$(devloop_config gate.docOnlyGlobs '["docs/*", "*.md", ".gitignore", ".gitattributes"]') $(printf '%s' "$_rs_test_globs" | tr ' ' '\n' | sed 's/.*/"&"/')"
    [ -n "$(_devloop_first_non_doc_with "$start" "$head" "$globs" "$(devloop_config gate.docOnlyExclude "$(devloop_doc_only_exclude_default)")")" ] || return 0
    kind=$(_rs_tracker "$card") || kind=""
    case "$kind" in
        "$card fix") ;;
        "$card "?*) return 0 ;;
        *) echo "review-stamp: the kind of $card could not be read, so no list of places with the same fault is asked for" >&2; return 0 ;;
    esac
    [ "$mode" != block ] || die "$card is a fix, and $why (review.samePlaces is block)"
    echo "review-stamp: $card is a fix, and $why; stamped all the same" >&2
}

_rs_emit_json() { # <out> <head> <base> <card> <passes-file> <accepted-file> <amended_from> <diffstat>
    local out="$1" head="$2" base="$3" card="$4" pf="$5" af="$6" from="$7" ds="$8"
    # shellcheck disable=SC2034 # declared local and unread; the declaration keeps a callee's io out of the global scope
    local ver bo=0 rec io n a first p b
    ver=$(_devloop_getpath "$(cat "$_rs_dir/../.claude-plugin/plugin.json" 2>/dev/null)" version)
    [ -n "$ver" ] || ver="unknown"
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        b=$(_rs_pnum "$p" blockers); bo=$((bo + ${b:-0}))
    done < "$pf"
    {
        printf '{\n'
        printf '  "head": "%s",\n  "base": "%s",\n  "card": "%s",\n' "$head" "$(_rs_json_str "$base")" "$(_rs_json_str "$card")"
        printf '  "tier": "%s",\n' "$STAMP_TIER"
        # the fork point the reviewed change was measured from
        [ -n "$STAMP_FORK" ] && printf '  "fork": "%s",\n' "$STAMP_FORK"
        # the head's fork from the DEFAULT branch, kept even when the stamp's base
        # is a stacked card's parent, so a rewrite of the default branch is still caught
        [ -n "$STAMP_DFORK" ] && printf '  "dfork": "%s",\n' "$STAMP_DFORK"
        # the default branch's tip(s) at review time, so a later rewrite is seen without a reflog
        [ -n "$STAMP_DTIP" ] && printf '  "dtip": "%s",\n' "$STAMP_DTIP"
        printf '  "ts": "%s",\n  "plugin_version": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ver"
        [ -n "$from" ] && printf '  "amended_from": "%s",\n  "amend_diffstat": "%s",\n' "$from" "$(_rs_json_str "$ds")"
        [ -z "$STAMP_PLACES" ] || printf '%s\n' "$STAMP_PLACES"
        printf '  "passes": [\n'
        n=$(grep -c . "$pf"); i=0
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            i=$((i + 1))
            if [ "$i" -lt "$n" ]; then printf '%s,\n' "$p"; else printf '%s\n' "$p"; fi
        done < "$pf"
        printf '  ],\n  "accepted": [\n'
        n=$(grep -c . "$af"); i=0
        while IFS= read -r a; do
            [ -n "$a" ] || continue
            i=$((i + 1))
            if [ "$i" -lt "$n" ]; then printf '    "%s",\n' "$(_rs_json_str "$a")"; else printf '    "%s"\n' "$(_rs_json_str "$a")"; fi
        done < "$af"
        printf '  ],\n'
        printf '  "blockers_open": %s,\n  "important_open": %s\n}\n' "$bo" "$IMPORTANT_OPEN"
    } > "$out"
}

head=""; base=""; card=""; from=""
cmd="${1:-}"
[ -n "$cmd" ] || die "usage: review-stamp.sh {write|places|amend|check|show|heading|rounds} ..."
shift

# rounds <card>: the card's panels (an amend is not a panel) written after the card's last commit on the default branch's first-parent
# line (subject "<card>:" or "<card> ", read from the local ref, never fetched; a commit dated in the future is ignored, since its
# author sets the date; none: every stamp counts). A panel whose passes found a Blocker or an
# Important is counted against review.maxRounds; any other is uncounted, against review.maxRefresh. Prints
# "round <n> of <cap>, uncounted <u> of <refresh>"; rc 4 once u reaches the refresh cap (hold), else rc 3 once n reaches the cap.
_rs_knob_cap() {
    # a leading zero or a non-number reads as 3; 10+ digits would overflow the integer test, so they read as a ceiling
    case "$1" in (''|*[!0123456789]*|0*) echo 3 ;; (??????????*) echo 999999999 ;; (*) echo "$1" ;; esac
}
if [ "$cmd" = "rounds" ]; then
    rcard="${1:-}"
    [ -n "$rcard" ] && [ $# -eq 1 ] || die "usage: review-stamp.sh rounds <card>"
    rcap=$(_rs_knob_cap "$(devloop_config review.maxRounds 3 2>/dev/null)")
    rref=$(_rs_knob_cap "$(devloop_config review.maxRefresh 3 2>/dev/null)")
    # an escalation pickup gets one panel with findings, then is held, whatever the configured cap
    case "$rcard" in (ESCALATE-*) rcap=1 ;; esac
    # the committer time of the card's newest commit the default branch recorded itself (a squash or merge commit, not one a merged
    # side branch brought in), as UTC text the stamp's ts compares with
    rmerged=""
    rdef=$(devloop_default_base_ref)
    if [ -n "$rdef" ]; then
        rnow=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        rmerged=$(TZ=UTC git -c log.showSignature=false log --first-parent --format='%cd %s' --date='format-local:%Y-%m-%dT%H:%M:%SZ' "$rdef" -- 2>/dev/null \
            | RS_CARD="$rcard" RS_NOW="$rnow" LC_ALL=C awk '
                BEGIN { c = ENVIRON["RS_CARD"]; n = length(c); now = ENVIRON["RS_NOW"] }
                {
                    s = substr($0, index($0, " ") + 1); nx = substr(s, n + 1, 1)
                    if (substr(s, 1, n) == c && (nx == ":" || nx == " ") && $1 <= now && $1 > best) best = $1
                }
                END { print best }')
    fi
    rn=0; ru=0
    for rf in "$checks_dir"/review-*.json; do
        [ -f "$rf" ] || continue
        grep -qxF "  \"card\": \"$(_rs_json_str "$rcard")\"," "$rf" || continue
        grep -q '^  "amended_from":' "$rf" && continue
        if [ -n "$rmerged" ]; then
            rts=$(sed -n 's/^  "ts": "\([^"]*\)",$/\1/p' "$rf")
            [ "$rts" \> "$rmerged" ] || continue
        fi
        if grep -qE '^    [{]"name":.*"(blockers|important)":[1-9]' "$rf"; then rn=$((rn + 1)); else ru=$((ru + 1)); fi
    done
    echo "round $rn of $rcap, uncounted $ru of $rref"
    [ "$ru" -lt "$rref" ] || exit 4
    [ "$rn" -lt "$rcap" ] || exit 3
    exit 0
fi

if [ "$cmd" = "places" ]; then
    case "${1:-}" in (''|-*) die "usage: review-stamp.sh places <card> --search '<regular expression>' [--head <ref>] [--base <ref>] -- <paths from the root of the repository>" ;; esac
    card="$1"; shift
    head=HEAD; base=$(devloop_default_base_ref)
fi
search=""; no_search=""; paths=()
tier=""; STAMP_TIER=""; STAMP_FORK=""; STAMP_DFORK=""; STAMP_DTIP=""; STAMP_PLACES=""; rebased=0; findings=0; old_base=""; union_relaxed=0; version_paths=""
tmpd=$(mktemp -d "${TMPDIR:-/tmp}/review-stamp-XXXXXX") || die "mktemp failed"
trap 'rm -rf "$tmpd"' EXIT
: > "$tmpd/pass_args"; : > "$tmpd/accepted"
while [ $# -gt 0 ]; do
    case "$1" in
        --head|--base|--card|--from|--tier|--pass|--accepted|--old-base|--search|--no-search)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --head) head="${2:-}"; shift 2 ;;
        --base) base="${2:-}"; shift 2 ;;
        --card) card="${2:-}"; shift 2 ;;
        --from) from="${2:-}"; shift 2 ;;
        --tier) tier="${2:-}"; shift 2 ;;
        --rebased) rebased=1; shift ;;
        --findings) findings=1; shift ;;
        --old-base) old_base="${2:-}"; [ -n "$old_base" ] || die "--old-base needs a commit"; shift 2 ;;
        --pass) printf '%s\n' "${2:-}" >> "$tmpd/pass_args"; shift 2 ;;
        --accepted) printf '%s\n' "${2:-}" >> "$tmpd/accepted"; shift 2 ;;
        --search) [ "$cmd" = places ] || die "--search is only for 'places'"; search="$2"; shift 2 ;;
        --no-search)
            [ "$cmd" = write ] || die "--no-search is only for 'write'"
            # the stamp holds valid text: control bytes go, and so do bytes above ASCII when they are no UTF-8
            no_search=$(printf '%s' "$2" | LC_ALL=C tr -d '\000-\010\013-\037\177')
            printf '%s' "$no_search" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || no_search=$(printf '%s' "$no_search" | LC_ALL=C tr '\200-\377' '?')
            [[ "$no_search" =~ [^[:space:]] ]] || die "--no-search needs a reason"
            shift 2 ;;
        --) [ "$cmd" = places ] || die "unknown argument '--'"; shift; paths=("$@"); break ;;
        *) die "unknown argument '$1'" ;;
    esac
done
[ -n "$head" ] || die "--head is required"
if [ -n "$old_base" ] && { [ "$cmd" != "amend" ] || [ "$rebased" -ne 1 ]; }; then
    die "--old-base is only for 'amend --rebased'"
fi
case "$cmd" in
    write|amend)
        while IFS= read -r a; do
            [ -n "$a" ] || continue
            printf '%s' "$(_rs_acc_id "$a")" | grep -qE '^[a-z]+:[A-Za-z0-9]+$' \
                || die "accepted entry '$a' is not '<pass>:<Ix>: <reason>'"
        done < "$tmpd/accepted"
        ;;
esac
case "$cmd" in
    write|amend|check|places)
        rh=$(git rev-parse --verify -q "$head^{commit}" 2>/dev/null) || die "--head '$head' does not resolve to a commit"
        head="$rh"
        ;;
    *) head=$(_rs_resolve "$head") ;;
esac
head7=$(printf '%s' "$head" | cut -c1-7)

case "$cmd" in
# write: validate each report (the first non-empty line must be `## review-<name> -- <anything> @ <head7>`, plus a `Verdict:` line), count
# Blocker/Important/Note bullets and older faults (each needs an id and a proof line; none is an open finding), save the report to
# <main>/.claude/.pr-checks/reviews/<head>-<name>.md with its sha256, and write <main>/.claude/.pr-checks/review-<head>.json. rc 2 on a bad report.
# A report is read and saved as `agent-watchdog.sh report` prints it (white space at the ends and a shared indentation gone), and its checksum is
# looked for among those the spawn-ledger hook recorded for that pass and commit from an agent whose type ends in review-<pass> (any other agent can
# hand in a report that it condensed): the pass is marked handed-in, not-matched, or unknown when there is no such record. review.reportSource (read
# like every review.* key: environment, main checkout, defaults): block refuses not-matched, off looks nothing up.
write)
    [ -n "$base" ] || die "write: --base is required"
    base=$(_rs_resolve "$base")
    [ -s "$tmpd/pass_args" ] || die "write: at least one --pass <name>=<report-file>"
    mkdir -p "$checks_dir" "$reviews_dir"
    # prune old stamps/reports (same mtime idiom as the branch markers)
    find "$checks_dir" -name 'review-*.json' -mtime +7 -exec rm -f {} \; 2>/dev/null || true
    # a saved report is pruned only once its stamp is gone (amend re-copies
    # the reports it carries, so a live stamp's reports are never orphaned)
    for f in "$reviews_dir"/*.md; do
        [ -f "$f" ] || continue
        b=$(basename "$f" .md)
        [ -f "$(_rs_stamp_path "${b%-*}")" ] || rm -f "$f"
    done
    source_mode=$(_rs_mode reportSource)
    : > "$tmpd/passes"
    while IFS= read -r pa; do
        [ -n "$pa" ] || continue
        name="${pa%%=*}"; rf="${pa#*=}"
        _rs_valid_pass "$name" || die "unknown pass '$name' (want correctness|security|spec)"
        [ -f "$rf" ] || die "report file '$rf' not found"
        "$_rs_dir/agent-watchdog.sh" report < "$rf" > "$tmpd/report" || die "cannot read report file '$rf'"
        rf="$tmpd/report"
        first=$(grep -m1 -v '^[[:space:]]*$' "$rf")
        case "$first" in
            "## review-$name -- "*" @ $head7") ;;
            *) die "report for pass '$name' is not bound to head $head7 (first line: '$first'; want '## review-$name -- <card> @ $head7')" ;;
        esac
        verdicts=$(sed -nE 's/^[[:space:]]*\**Verdict:\**[[:space:]]*(BLOCK|ACCEPT-WITH-FINDINGS|CLEAN).*/\1/p' "$rf" | sort -u)
        [ "$(printf '%s\n' "$verdicts" | grep -c .)" -le 1 ] \
            || die "report for pass '$name' has conflicting Verdict lines ($(printf '%s' "$verdicts" | tr '\n' ' '))"
        verdict="$verdicts"
        [ -n "$verdict" ] || die "report for pass '$name' has no 'Verdict: BLOCK|ACCEPT-WITH-FINDINGS|CLEAN' line"
        nb=$(_rs_ids "$rf" Blockers B | grep -c .)
        ni_ids=$(_rs_ids "$rf" Important I | tr '\n' ' ')
        ni=$(_rs_ids "$rf" Important I | grep -c .)
        nn=$(_rs_ids "$rf" Notes N | grep -c .)
        no=$(_rs_items "$rf" "older fault" O | grep -c '^O')
        # an inconsistent report is the orchestrator's to fix, never stamped
        if [ "$verdict" = "BLOCK" ] && [ "$nb" -eq 0 ]; then
            die "report for pass '$name' says Verdict: BLOCK but no Blocker bullets were counted (use '### Blockers' with '- B1 ...' bullets)"
        fi
        if [ "$verdict" = "ACCEPT-WITH-FINDINGS" ] && [ "$ni" -eq 0 ]; then
            die "report for pass '$name' says Verdict: ACCEPT-WITH-FINDINGS but no Important bullets were counted (use '### Important' with '- I1 ...' bullets)"
        fi
        if [ "$verdict" != "BLOCK" ] && [ "$nb" -gt 0 ]; then
            die "report for pass '$name' says Verdict: $verdict but $nb Blocker bullet(s) were counted (first: '$(_rs_ids "$rf" Blockers B | head -1)')"
        fi
        uncounted=$(_rs_items "$rf" "older fault" O uncounted | LC_ALL=C cut -c1-160)
        [ -z "$uncounted" ] \
            || die "report for pass '$name' has text under its older faults that is no counted item ($uncounted): write each one as '- O1 <title> -- <file:line> -- Proof: <proof> -- Fix: <fix>', or only 'none', and close every code block"
        unproven=$(_rs_items "$rf" "older fault" O | _rs_unproven)
        [ -z "$unproven" ] \
            || die "report for pass '$name' has an older fault without a proof: $unproven(give each a 'Proof: ...' line, or drop it and count it as unproven)"
        idjson=""
        for i in $ni_ids; do idjson="${idjson:+$idjson,}\"$i\""; done
        sum=$(_rs_sha "$rf"); mark=""
        if [ "$source_mode" != off ]; then
            known=$(grep -h "\"type\":\"[^\"]*review-$name\"" "$gc_abs"/maxine-agents/agents/*.json 2>/dev/null | grep -o "$name@$head7=[0-9a-f]*")
            case "$known" in
                "") mark=unknown ;;
                *"=${sum:-none}"*) mark=handed-in ;;
                *) mark=not-matched
                    why="the report for pass '$name' is not the text its reviewer handed in for $head7: save it again exactly as it was handed in, nothing cut or reworded, and run write again"
                    [ "$source_mode" != block ] || die "$why (review.reportSource is block)"
                    echo "review-stamp: $why; stamped as not-matched" >&2 ;;
            esac
        fi
        dest="$reviews_dir/$head-$name.md"
        cp "$rf" "$dest" || die "cannot save report to $dest"
        printf '    {"name":"%s","verdict":"%s","blockers":%s,"important":%s,"notes":%s,"older":%s,"important_ids":[%s],"report":".claude/.pr-checks/reviews/%s-%s.md","sha256":"%s"%s}\n' \
            "$name" "$verdict" "$nb" "$ni" "$nn" "$no" "$idjson" "$head" "$name" "$sum" "${mark:+,\"source\":\"$mark\"}" >> "$tmpd/passes"
        names="${names:-}${names:+,}$name"
    done < "$tmpd/pass_args"
    # the stamp reader needs the passes file shaped like a stamp, so
    # recompute against a throwaway stamp made of the pass lines
    { echo '{'; echo '  "passes": ['; sed 's/$/,/' "$tmpd/passes"; echo '  ]'; echo '}'; } > "$tmpd/tmpstamp"
    rc=0; res=$(_rs_recompute "$tmpd/tmpstamp" "$tmpd/accepted") || rc=$?
    [ "$rc" -eq 0 ] || exit 2
    IMPORTANT_OPEN="${res%% *}"
    places_mode=$(_rs_mode samePlaces)
    if [ -n "$no_search" ] && [ "$places_mode" = off ]; then
        echo "review-stamp: review.samePlaces is off, so the reason given with --no-search is not recorded" >&2; no_search=""
    fi
    [ -z "$no_search" ] || STAMP_PLACES="  \"no_search\": \"$(_rs_json_str "$no_search")\","
    _rs_same_places "$places_mode"
    # only now: the list this head needs may be the one that is due
    _rs_places_prune
    out=$(_rs_stamp_path "$head")
    _rs_compute_tier "$base" "$head" "$card"; STAMP_TIER="$RS_TIER"
    STAMP_FORK=$(git merge-base "$head" "$base" 2>/dev/null || true)
    STAMP_DFORK=$(_rs_default_fork "$head")
    STAMP_DTIP=$(_rs_dtips "")
    _rs_emit_json "$out" "$head" "$base" "$card" "$tmpd/passes" "$tmpd/accepted" "" ""
    bo=$(_devloop_getpath "$(cat "$out")" blockers_open)
    echo "review-stamp: wrote $head7 passes ${names:-} blockers_open $bo important_open $IMPORTANT_OPEN -> $out"
    if [ -n "$no_search" ]; then
        n=$(for f in "$checks_dir"/review-*.json; do ! grep -q '^  "no_search": "' "$f" || sed -n 's/^  "card": "\(.*\)",$/\1/p' "$f"; done | sort -u | grep -c .)
        echo "review-stamp: stamped without a search for the same fault elsewhere; the stamps of the last 7 days on this machine say so for $n card(s)"
    fi
    _rs_progress "$card" "$head"
    # the panel is done with its marked scratch worktrees at this head: best effort and time-boxed, the stamp is written
    ( . "$_rs_dir/../lib/bounded.sh" \
        && devloop_bounded "${REVIEW_STAMP_SWEEP_TIMEOUT:-20}" "$_rs_dir/worktree-sweep.sh" remove-review-at "$head" ) \
        >/dev/null 2>&1 </dev/null || true
    ;;

# amend --head <new> --from <old>: a REWORK round that addressed Importants only: copy a stamp with blockers_open == 0 to a new head. A BLOCK stamp
# is refused: a Blocker needs a fresh panel on the new head. The recorded `fork` moves to merge-base(<new>, default) when the old fork is its ancestor
# (a rework that merged the default branch); otherwise the default branch was rewritten under the stamp and amend refuses. With --base <parent>, a
# stacked card's fork is checked against its parent's branch instead of the default branch.
# amend --rebased --from <old> --head <new> [--base <ref>]: carry a CLEAN stamp (no open Blocker/Important, no --accepted lines) across a rebase.
# Allowed only when `git diff <merge-base(old, base)> <old>` replayed onto the new base (git merge-tree --write-tree) is exactly <new>'s tree;
# otherwise refused (a rebase that changed the diff needs a panel). --base defaults to the default branch; for a stacked card it is the parent
# branch, against which the replay, the fork point and the "sits on the tip" rule are measured, while union-merge attributes stay the default
# branch's. A path that differs between the replay and <new>, is marked `merge=union` in the default branch's .gitattributes (CHANGELOG.md) and
# is doc-only (gate.docOnlyGlobs minus gate.docOnlyExclude) is compared as a sorted LINE MULTISET (same lines, same counts, same mode on both
# sides; a difference in the final newline alone compares equal), because `git merge` and `git merge-tree --write-tree` order the two sides'
# entries of a union-merged file differently, so a clean `git merge` of the default branch never replays byte-identically through it. Every other
# path stays byte-identical, and the refusal names the first such path ("differs in <path>, which is not union-merged"). The attribute is read from
# the default branch's TREE (`git check-attr --source`, run from the main checkout so an anchored pattern like `/CHANGELOG.md` matches from any
# directory; an unanchored `CHANGELOG.md` matches at any depth), never the head's own, with the system and global attributes files switched off.
# $GIT_DIR/info/attributes cannot be switched off, so the doc-only requirement is the backstop: a code path is never compared as a multiset,
# whatever an attribute source says. Also refused when the stamp's recorded `fork` is not merge-base(old, base): the default branch was rewritten
# (use --old-base). A head contained in the default branch that does not descend from it (merging the branch changes nothing: a lane built
# on lanes that have since squash-merged) has the old change replayed onto the branch's tip instead of the merge-base; the fork stays the merge-base.
# A replay whose only conflict is the `version` line of a plugin manifest (.claude-plugin/plugin.json), which the change leaves
# alone and the new base bumped, is resolved to the new base's line (see _rs_version_replay) and the stamp's amend_diffstat names the manifests;
# any other conflict refuses.
# amend --rebased --old-base <sha> ...: the same carry across a HISTORY REWRITE of the default branch, where <old> and the rewritten base share
# nothing after the fork point and the replay above conflicts. <sha> must be the fork point the stamp was reviewed against (its recorded `fork`;
# for a stamp with none, the merge-base of <old> and its recorded base when that base is a full commit sha), <new> must sit on the default branch's
# current tip, and the branch patch `<sha>..<old>` must be byte-identical to `<tip>..<new>` (diff config and cwd pinned, submodules never ignored,
# blob ids dropped, modes kept). Anything else refuses. Every amend form also refuses a head that reaches a commit the default branch once held
# and no longer contains (see check).
amend)
    [ -n "$from" ] || die "amend: --from <old-sha> is required"
    rf=$(git rev-parse --verify -q "$from^{commit}" 2>/dev/null) || die "amend: --from '$from' does not resolve to a commit"
    from="$rf"
    old=$(_rs_stamp_path "$from")
    [ -f "$old" ] || die "amend: no stamp for $from"
    if [ "$rebased" -eq 1 ]; then
        [ ! -s "$tmpd/accepted" ] || die "amend --rebased: --accepted is not allowed (a rebase carries a stamp unchanged)"
    else
        [ -s "$tmpd/accepted" ] || die "amend: at least one --accepted entry$(_rs_go_back "$from" "$head")"
    fi
    oj=$(cat "$old")
    [ "$(_devloop_getpath "$oj" blockers_open)" = "0" ] || die "amend refused: stamp for $(printf '%s' "$from" | cut -c1-7) has open blockers -- a BLOCK verdict needs a fresh panel on the new head"
    if [ "$rebased" -eq 1 ]; then
        # a rebase rewrites history, so --from is NOT an ancestor.
        # Carry only when the branch diff (old tip vs its merge-base with the
        # base, new tip vs its own) is the same change replayed (see merge-tree below).
        [ "$(_devloop_getpath "$oj" important_open)" = "0" ] \
            || die "amend --rebased refused: stamp for $(printf '%s' "$from" | cut -c1-7) has open Importants -- only a clean stamp is carried"
        db=$(devloop_default_base_ref)
        [ -n "$db" ] || die "amend --rebased: no default-branch ref resolves ($(devloop_default_remote)/<default>)"
        # a stacked card is compared against its PARENT's branch (--base <parent>);
        # without --base, against the default branch. Union-merge attributes are
        # still read from the default branch's tree, never from a parent branch.
        rb="$db"
        if [ -n "$base" ]; then
            git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1 || die "amend --rebased: --base '$base' does not resolve to a commit"
            rb="$base"
            if ! _rs_is_default "$base"; then
                why=$(_rs_parent_base_ok "$base" "$head") || die "amend --rebased refused: $why"
                why=$(_rs_dfork_ok "$oj" "$head") || die "amend --rebased refused: $why -- run /maxine-agents:review on $head7"
                # a stacked child is rebased ONTO its parent: the head must contain the parent's
                # tip, or the replay below would be measured from an older fork and could hide
                # changes (a branch off that fork with one unrelated commit would pass as "parent")
                [ "$(git merge-base "$head" "$rb" 2>/dev/null)" = "$(git rev-parse --verify -q "$rb^{commit}" 2>/dev/null)" ] \
                    || die "amend --rebased refused: $head7 does not sit on the tip of --base $base -- rebase it onto its parent first"
            fi
        fi
        mbn=$(git merge-base "$head" "$rb" 2>/dev/null) || die "amend --rebased: no merge-base of $head7 and $rb"
        if [ -n "$old_base" ]; then
            # a rewritten base. The old fork point is not reachable
            # from the new base, so the operator names it -- and it must be
            # the fork point the panel reviewed against. An older commit
            # would widen the "change" with base commits nobody reviewed
            # (for instance the very content a rewrite removed).
            mbo=$(git rev-parse --verify -q "$old_base^{commit}" 2>/dev/null) || die "amend --rebased: --old-base '$old_base' does not resolve to a commit"
            rec=$(_devloop_getpath "$oj" fork)
            # a stamp with no recorded fork: its base sha gives
            # one only if it was never carried by an amend -- a carried stamp
            # keeps its ORIGINAL base, whose merge-base with the carried head
            # is older than the base the head was carried onto
            if [ -z "$rec" ] && [ -z "$(_devloop_getpath "$oj" amended_from)" ]; then
                sb=$(_devloop_getpath "$oj" base)
                if printf '%s' "$sb" | grep -qE '^[0-9a-f]{40}$' && git cat-file -e "$sb^{commit}" 2>/dev/null; then
                    rec=$(git merge-base "$from" "$sb" 2>/dev/null || true)
                fi
            fi
            [ -n "$rec" ] || die "amend --rebased refused: the stamp for $(printf '%s' "$from" | cut -c1-7) records no fork point (and no base sha it can be derived from: none, a ref, or a stamp already carried by an amend) -- --old-base cannot be checked; run /maxine-agents:review on $head7"
            [ "$mbo" = "$rec" ] || die "amend --rebased refused: --old-base $(printf '%s' "$mbo" | cut -c1-7) is not the fork point the stamp was reviewed against ($(printf '%s' "$rec" | cut -c1-7))"
            git merge-base --is-ancestor "$mbo" "$from" 2>/dev/null || die "amend --rebased refused: --old-base is not an ancestor of $(printf '%s' "$from" | cut -c1-7)"
            [ "$mbn" = "$(git rev-parse --verify -q "$rb^{commit}" 2>/dev/null)" ] \
                || die "amend --rebased refused: $head7 does not sit on the current $rb tip -- rebase it onto $rb first"
        else
            mbo=$(git merge-base "$from" "$rb" 2>/dev/null) || die "amend --rebased: no merge-base of $(printf '%s' "$from" | cut -c1-7) and $rb"
            # the replay below measures the old change from mbo; if the stamp
            # recorded a different fork point, the default branch was
            # rewritten under it and mbo..from would include base commits
            # nobody reviewed (e.g. content the rewrite purged)
            rec=$(_devloop_getpath "$oj" fork)
            [ -z "$rec" ] || [ "$mbo" = "$rec" ] \
                || die "amend --rebased refused: the fork point moved ($(printf '%s' "$rec" | cut -c1-7) reviewed, $(printf '%s' "$mbo" | cut -c1-7) now) -- $rb was rewritten; replay the branch's own commits onto it and use --old-base $(printf '%s' "$rec" | cut -c1-7), or run /maxine-agents:review on $head7"
        fi
        # the replay target: the merge-base, except for a head contained in the default branch that does not descend from it (a
        # lane built on lanes that have since squash-merged), whose change is replayed onto the branch's tip; the fork stays mbn
        mbr="$mbn"
        if [ -z "$old_base" ] && _rs_is_default "$rb" && ! git merge-base --is-ancestor "$rb" "$head" 2>/dev/null \
            && devloop_contained_head "$rb" "$head"; then
            mbr=$(git rev-parse --verify -q "$rb^{commit}" 2>/dev/null) || die "amend --rebased: $rb does not resolve to a commit"
        fi
        if git -c diff.relative=false diff --quiet --no-relative --ignore-submodules=none "$mbo" "$from" 2>/dev/null \
            || git -c diff.relative=false diff --quiet --no-relative --ignore-submodules=none "$mbr" "$head" 2>/dev/null; then
            die "amend --rebased refused: the branch diff is empty on one side (nothing to compare)"
        fi
        # TREE IDENTITY, not a text digest: replay the old change (mb_old..old)
        # onto the new base (mb_new) and require the result to be exactly the
        # new head's tree. A hunk that moved to a different function, a
        # whitespace edit, a binary change or any conflict all refuse. Needs
        # git merge-tree --write-tree with --merge-base (git >= 2.40): an older
        # git cannot prove it, so it refuses (fail closed).
        if [ -n "$old_base" ]; then
            # BYTE-IDENTICAL branch patch: the old change and the new one, each
            # against its own fork point, with every config-dependent knob
            # pinned and the blob ids dropped from the index lines. The
            # preimage of a hunk is base content: equal context lines are
            # checked, the rest of a rewritten base file is not.
            _rs_branch_patch "$mbo" "$from" > "$tmpd/patch_old" || die "amend --rebased: cannot diff $(printf '%s' "$mbo" | cut -c1-7)..$(printf '%s' "$from" | cut -c1-7)"
            _rs_branch_patch "$mbn" "$head" > "$tmpd/patch_new" || die "amend --rebased: cannot diff $(printf '%s' "$mbn" | cut -c1-7)..$head7"
            cmp -s "$tmpd/patch_old" "$tmpd/patch_new" \
                || die "amend --rebased refused: the branch patch changed across the rewrite ($(printf '%s' "$mbo" | cut -c1-7)..$(printf '%s' "$from" | cut -c1-7) vs $(printf '%s' "$mbn" | cut -c1-7)..$head7) -- run /maxine-agents:review on $head7"
        else
        if ! mt=$(git merge-tree --write-tree --merge-base="$mbo" "$mbr" "$from" 2>/dev/null); then
            mt=$(_rs_version_replay "$mbo" "$mbr" "$from") \
                || die "amend --rebased refused: the old change does not replay cleanly onto the new base (conflict, or git too old for merge-tree --write-tree --merge-base) -- run /maxine-agents:review on $head7"
            version_paths=$(tr '\n' ' ' < "$tmpd/vr_paths" | sed 's/ $//')
        fi
        mt_tree=$(printf '%s\n' "$mt" | head -1)
        new_tree=$(git rev-parse --verify -q "$head^{tree}" 2>/dev/null)
        if [ -z "$mt_tree" ] || [ -z "$new_tree" ]; then
            die "amend --rebased refused: the new head's tree is not the old change replayed onto the new base (the diff changed across the rebase) -- run /maxine-agents:review on $head7"
        fi
        if [ "$mt_tree" != "$new_tree" ]; then
            # byte-identical, except that a union-merged file only
            # needs the same lines (git merge and merge-tree order them differently)
            why=$(_rs_union_replay_diff "$mt_tree" "$new_tree" "$db") \
                || die "amend --rebased refused: the new head's tree is not the old change replayed onto the new base (the diff changed across the rebase: $why) -- run /maxine-agents:review on $head7"
            union_relaxed=1
        fi
        fi
        STAMP_FORK="$mbn"
    else
        # an amend carries a stamp FORWARD along one line of history only
        git merge-base --is-ancestor "$from" "$head" 2>/dev/null \
            || die "amend: $(printf '%s' "$from" | cut -c1-7) is not an ancestor of $head7"
        # the fork point moves with the head: a rework that merged the
        # default branch forks at the newer base, and the change measured
        # from there is exactly the PR's diff. Keeping the old fork would
        # let a later --old-base carry count those base commits as the
        # branch's change. A merge-base the old fork is NOT an ancestor of
        # means the default branch was rewritten under the stamp:
        # the head's diff against it can re-add what the rewrite purged, so
        # the rework is refused, not carried.
        STAMP_FORK=$(_devloop_getpath "$oj" fork)
        if [ -n "$STAMP_FORK" ]; then
            # a stacked card's fork is its parent's branch (--base <parent>)
            if [ -n "$base" ]; then
                git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1 || die "amend: --base '$base' does not resolve to a commit"
                hb="$base"
                if ! _rs_is_default "$base"; then
                    why=$(_rs_parent_base_ok "$base" "$head") || die "amend refused: $why"
                    why=$(_rs_dfork_ok "$oj" "$head") || die "amend refused: $why -- a stamp with open Importants cannot be carried across a rewrite; run /maxine-agents:review on $head7"
                fi
            else
                hb=$(devloop_default_base_ref)
            fi
            nf=""
            [ -n "$hb" ] || die "amend refused: the stamp records a fork point but no default branch resolves to check it against (set one: git remote set-head $(devloop_default_remote) -a)"
            nf=$(git merge-base "$head" "$hb" 2>/dev/null || true)
            { [ -n "$nf" ] && git merge-base --is-ancestor "$STAMP_FORK" "$nf" 2>/dev/null; } \
                || die "amend refused: $hb was rewritten under the stamp for $(printf '%s' "$from" | cut -c1-7) (reviewed from fork $(printf '%s' "$STAMP_FORK" | cut -c1-7), $head7 forks at $(printf '%s' "${nf:-nothing}" | cut -c1-7)) -- a stamp with open Importants cannot be carried across a rewrite; run /maxine-agents:review on $head7"
            STAMP_FORK="$nf"
        fi
    fi
    # a fork that did not move is not enough -- the head must not reach a commit
    # the default branch was rewritten to drop (a merge of a ref from before the rewrite)
    why=$(_rs_purged_ok "$head" "$(_devloop_getpath "$oj" dtip)") || die "amend refused: $why -- run /maxine-agents:review on $head7"
    # an id the --from stamp already accepted may not be accepted a second time
    _rs_accepted_lines "$old" | grep . > "$tmpd/old_accepted" || true
    while IFS= read -r a; do
        [ -n "$a" ] || continue
        k=$(_rs_acc_id "$a")
        while IFS= read -r oa; do
            [ -n "$oa" ] || continue
            [ -n "$k" ] && [ "$(_rs_acc_id "$oa")" = "$k" ] && die "amend: $k is already accepted in the stamp for $(printf '%s' "$from" | cut -c1-7)$(_rs_go_back "$from" "$head")"
        done < "$tmpd/old_accepted"
    done < "$tmpd/accepted"
    ds=$(git diff --shortstat "$from" "$head" 2>/dev/null | sed 's/^ *//')
    [ "$rebased" -eq 1 ] && ds="rebased (tree identical to the replayed change)"
    [ "$union_relaxed" -eq 1 ] && ds="rebased (tree identical to the replayed change; union-merged files as line multisets)"
    [ -n "$old_base" ] && ds="rebased across a rewritten base (branch patch byte-identical)"
    [ -z "$version_paths" ] || ds="$ds; version line resolved to the new base's in $version_paths"
    _rs_pass_lines "$old" > "$tmpd/passes"
    # old accepted first, then the new ones
    { _rs_accepted_lines "$old"; cat "$tmpd/accepted"; } | grep . > "$tmpd/accepted_all" || true
    rc=0; res=$(_rs_recompute "$old" "$tmpd/accepted_all") || rc=$?
    [ "$rc" -eq 0 ] || _rs_stop
    IMPORTANT_OPEN="${res%% *}"
    # carry the reports: copy each to the NEW head's name (fresh mtime) and
    # point the pass line at the copy, so the 7-day prune of the old head's
    # files cannot orphan this stamp. The source must still match its hash.
    mkdir -p "$reviews_dir"
    : > "$tmpd/passes2"
    while IFS= read -r pl; do
        [ -n "$pl" ] || continue
        name=$(_rs_pfield "$pl" name); rp=$(_rs_pfield "$pl" report); sum=$(_rs_pfield "$pl" sha256)
        { [ -f "$main_root/$rp" ] && [ "$(_rs_sha "$main_root/$rp")" = "$sum" ]; } \
            || die "amend: report $rp for pass '$name' is missing or does not match its hash"
        dest="$reviews_dir/$head-$name.md"
        cp "$main_root/$rp" "$dest" || die "amend: cannot copy report to $dest"
        nrp=".claude/.pr-checks/reviews/$head-$name.md"
        printf '%s\n' "$pl" | sed "s#\"report\":\"[^\"]*\"#\"report\":\"$nrp\"#; s#\"sha256\":\"[^\"]*\"#\"sha256\":\"$(_rs_sha "$dest")\"#" >> "$tmpd/passes2"
    done < "$tmpd/passes"
    cp "$tmpd/passes2" "$tmpd/passes"
    # the list of places goes along like a report: the branch's newest, so one made after the old stamp counts, else the one that stamp names.
    # Its answers are looked at again, since the new commit can have lost a test; the search is not run again, and the stamp says so. A
    # reason for having no search stays unless the new head has a list of its own.
    if [ "$(_rs_mode samePlaces)" != off ]; then
        STAMP_PLACES=$(grep -E '^  "(places|no_search)": ' "$old")
        _rs_places_old "$(_devloop_getpath "$oj" card)"
        case "$STAMP_PLACES" in
            (*'"no_search"'*) [ "$RS_OLD" = "$(_rs_places_path "$head")" ] || RS_OLD="" ;;
            ('') ;;
            (*) STAMP_PLACES=$(_rs_pfield "$STAMP_PLACES" report)
                if [ -n "$RS_KEEP" ]; then echo "review-stamp: the new stamp has no list of places: $RS_KEEP" >&2
                elif [ -n "$RS_OLD" ]; then :
                elif [ ! -f "$main_root/$STAMP_PLACES" ]; then
                    echo "review-stamp: the list of places of $(printf '%s' "$from" | cut -c1-7) is gone, so the new stamp has none" >&2
                elif _rs_places_read "$main_root/$STAMP_PLACES"; then RS_OLD="$main_root/$STAMP_PLACES"; fi
                STAMP_PLACES="" ;;
        esac
        if [ -n "$RS_OLD" ]; then
            _rs_places_judge "$tmpd/read" > "$tmpd/places" && _rs_places_save "$tmpd/places" || die "amend: cannot copy the list of places to $(_rs_places_path "$head")"
            STAMP_PLACES=$(_rs_places_json false)
        fi
    fi
    out=$(_rs_stamp_path "$head")
    _rs_compute_tier "$(_devloop_getpath "$oj" base)" "$head" "$(_devloop_getpath "$oj" card)"
    STAMP_TIER=$(_rs_tier_max "$(_devloop_getpath "$oj" tier)" "$RS_TIER")
    # the carried stamp's default-branch fork is the new head's (every path above has
    # already checked that the default branch was not rewritten under the old one)
    STAMP_DFORK=$(_rs_default_fork "$head")
    STAMP_DTIP=$(_rs_dtips "$(_devloop_getpath "$oj" dtip)")
    _rs_emit_json "$out" "$head" "$(_devloop_getpath "$oj" base)" "$(_devloop_getpath "$oj" card)" "$tmpd/passes" "$tmpd/accepted_all" "$from" "$ds"
    echo "review-stamp: amended $(printf '%s' "$from" | cut -c1-7) -> $head7 important_open $IMPORTANT_OPEN -> $out"
    _rs_progress "${card:-$(_devloop_getpath "$oj" card)}" "$head"
    ;;

# places <card> --search '<regular expression>' -- <paths>: the list for the head (see _rs_places_make), with the answers of the branch's last one.
# The expression and the paths are data for git grep -E; the list holds them in one line each, so neither may have a control byte.
places)
    [ -n "$search" ] || die "places: --search '<regular expression>' is required"
    [ -n "$base" ] || die "places: no default branch resolves to tell where the branch started: give --base <ref>"
    case "$search${paths[*]-}" in
        (*[[:cntrl:]]*) die "places: the search and each path are one line, without a tab or another control byte ([[:blank:]] finds a tab)" ;;
    esac
    out=$(_rs_places_path "$head")
    _rs_places_old "$card"
    [ -z "$RS_KEEP" ] || die "places: $RS_KEEP"
    _rs_places_make || die "places: the search is refused: $RS_WHY"
    mkdir -p "$reviews_dir" && _rs_places_save "$tmpd/places" || die "places: cannot save the list to $out"
    read -r n _ _ _ _ _ open _ <<RSN
$(_rs_places_count "$out")
RSN
    echo "review-stamp: $n place(s) with the same fault, $open without an answer -> $out"
    ;;

# heading --head <sha> --pass <pass>:<id>: prints "<blockers|important|older|notes><TAB><card>": the heading under which the saved report of that
# pass holds the item, whatever its letter, and the card on the report's first line (a model's text). rc 1 + ONE reason line when the head has no
# stamp, the report is not the stamped one, or it holds no such item.
heading)
    IFS= read -r want < "$tmpd/pass_args" || true
    name="${want%%:*}"; id="${want#*:}"
    _rs_valid_pass "$name" && [[ "$id" =~ ^[A-Z][0-9]+$ ]] || die "heading: --pass <correctness|security|spec>:<id> is required"
    sp=$(_rs_stamp_path "$head")
    [ -f "$sp" ] || { echo "no review stamp for $head7"; exit 1; }
    pl=$(_rs_pass_lines "$sp" | grep "^    {\"name\":\"$name\",")
    [ -n "$pl" ] || { echo "the stamp for $head7 has no $name pass"; exit 1; }
    rp="$main_root/$(_rs_pfield "$pl" report)"; sum=$(_rs_pfield "$pl" sha256)
    [ "$(_rs_sha "$rp")" = "${sum:-none}" ] || { echo "the saved $name report for $head7 is missing or does not match its hash"; exit 1; }
    for h in blockers important "older fault" notes; do
        # grep reads to the end: an early exit would break the pipe and lose the answer
        _rs_items "$rp" "$h" "${id%%[0-9]*}" | cut -f1 | grep -xF -- "$id" >/dev/null || continue
        first=$(grep -m1 -v '^[[:space:]]*$' "$rp"); first="${first#"## review-$name -- "}"
        printf '%s\t%s\n' "${h%% *}" "${first% @ *}"
        exit 0
    done
    echo "the $name report for $head7 has no item $id"; exit 1
    ;;

show)
    sp=$(_rs_stamp_path "$head")
    [ -f "$sp" ] || exit 1
    [ "$findings" -eq 1 ] || { cat "$sp"; exit; }
    # each line of _rs_items behind "<pass><TAB>", older faults before Notes
    _rs_pass_lines "$sp" | while IFS= read -r pl; do
        name=$(_rs_pfield "$pl" name); rp=$(_rs_pfield "$pl" report); sum=$(_rs_pfield "$pl" sha256)
        _rs_valid_pass "$name" || continue
        if [ "$(_rs_sha "$main_root/$rp")" != "${sum:-none}" ]; then
            printf '%s\t\tthe saved report is missing or does not match its hash\n' "$name"; continue
        fi
        { _rs_items "$main_root/$rp" "older fault" O; _rs_items "$main_root/$rp" notes N; } | sed "s/^/$name$_rs_tab/"
    done
    # the search and its counts, never the text of a row; each line is an item of its own, so that none reads as part of the one before. The
    # receipt goes by the id: S is for everybody, Q (the search and its paths) and R (the reason) are text that somebody wrote
    row="same places${_rs_tab}S$_rs_tab"; q="same places${_rs_tab}Q$_rs_tab"
    pl=$(grep '^  "places": ' "$sp"); f="$main_root/$(_rs_pfield "$pl" report)"
    if [ -n "$pl" ]; then
        printf '%s%s place(s): %s fixed, %s safe, %s held by a test, %s with a card, %s without an answer; not checked: %s\n' "$row" \
            "$(_rs_pnum "$pl" rows)" "$(_rs_pnum "$pl" fixed)" "$(_rs_pnum "$pl" safe)" "$(_rs_pnum "$pl" test)" "$(_rs_pnum "$pl" card)" "$(_rs_pnum "$pl" open)" "$(_rs_pnum "$pl" not_checked)"
        case "$pl" in (*'"searched":false'*) printf '%sthe search was not run again for this head\n' "$row" ;; esac
        if [ "$(_rs_sha "$f")" = "$(_rs_pfield "$pl" sha256)" ]; then
            printf '%ssearch on %s: %s\n' "$q" "$(_rs_places_field "$f" start | cut -c1-7)" "$(_rs_places_field "$f" search)"
            _rs_places_field "$f" path | sed "s/^/${q}in: /"
        else
            printf '%sthe saved list is missing or does not match its hash\n' "$row"
        fi
    fi
    n=$(_devloop_getpath "$(cat "$sp")" no_search)
    [ -z "$n" ] || printf 'same places\tR\tno search: %s\n' "$(printf '%s' "$n" | tr '\t\n' '  ')"
    ;;

# check --head <sha>: rc 0 + `review-clean: ...` iff a stamp for exactly the head (or a doc-only ancestor's, same grace as tests-green) is intact,
# covers the passes the tier requires, has no open Blocker/Important, and its recorded `fork` (if any) is still an ancestor of merge-base(head, default);
# else the default branch was rewritten under it. With --base the fork is measured against that ref instead, so a stacked card stamped against its
# parent's branch checks against it. A non-default --base must be a real open parent (not already on the default branch, not containing the head), and
# the stamp's recorded default-branch fork (`dfork`) must still be an ancestor of merge-base(head, default); otherwise refused. The same two rules guard
# a non-default --base in both amend forms (for a stamp that records a fork), and `amend --rebased` with one also needs the head to sit on the base's
# tip. Hooks pass the default branch. check and both amend forms also refuse a head that reaches a commit the default branch once held and no longer
# contains (a merge of a ref from before a rewrite, which keeps the fork unchanged): "once held" is a tip the stamp recorded (`dtip`, written by write
# and amend) or a tip in the default ref's reflog; merges of the advanced default branch, a stacked parent or unpushed local commits are unaffected.
# The fresh tier of a head contained in the base (lib/doc-only.sh devloop_contained_tip) is measured from the base's tip, not the merge-base.
# Otherwise ONE reason line and rc 1.
check)
    sp=$(_rs_stamp_path "$head")
    if [ ! -f "$sp" ]; then
        # at merge time (DL_RISK_FROM_COMMITTED=1, exported by the merge guard) the doc-only knobs come from
        # the committed config, read strictly. Probe both committed layers ONCE here, memoized for every doc-only read
        # below (each runs in a $( ) subshell): a git that cannot answer refuses the grace (one reason line, rc 1),
        # never reads the branch's on-disk defaults.json, and a later transient failure cannot change the answer.
        rs_cfg_err=""
        if [ "${DL_RISK_FROM_COMMITTED:-}" = "1" ]; then
            _DL_COMMITTED_MEMO=1
            _devloop_committed_json
            if [ $? -eq 2 ]; then
                rs_cfg_err="${DL_COMMITTED_STEP:+cannot $DL_COMMITTED_STEP: }${DL_COMMITTED_ERR:-git did not answer}"
            elif ! devloop_committed_defaults_check; then
                rs_cfg_err="${DL_COMMITTED_ERR:-git did not answer}"
            fi
        fi
        # doc-only ancestor grace (same semantics as tests-green)
        best=""; bestn=""; anc=""
        for f in "$checks_dir"/review-*.json; do
            [ -f "$f" ] || continue
            s=$(basename "$f" .json); s="${s#review-}"
            git cat-file -e "${s}^{commit}" 2>/dev/null || continue
            git merge-base --is-ancestor "$s" "$head" 2>/dev/null || continue
            n=$(git rev-list --count "$s..$head" 2>/dev/null || echo 999999)
            if [ -z "$anc" ] || [ "$n" -lt "$ancn" ]; then anc="$s"; ancn="$n"; fi
            [ -z "$rs_cfg_err" ] || continue
            if [ "$(devloop_is_doc_only_diff "$s" "$head")" = "1" ]; then
                if [ -z "$best" ] || [ "$n" -lt "$bestn" ]; then best="$s"; bestn="$n"; fi
            fi
        done
        if [ -n "$best" ]; then
            sp=$(_rs_stamp_path "$best")
        elif [ -n "$anc" ] && [ -n "$rs_cfg_err" ]; then
            echo "stale: stamp $(printf '%s' "$anc" | cut -c1-7) cannot be carried to $head7 as a doc-only ancestor: the committed doc-only config could not be read ($rs_cfg_err)"; exit 1
        elif [ -n "$anc" ]; then
            echo "stale: stamp $(printf '%s' "$anc" | cut -c1-7) is not a doc-only ancestor of $head7"; exit 1
        else
            echo "no review stamp for $head7"; exit 1
        fi
    fi
    sj=$(cat "$sp")
    # an unreadable stamp (control bytes, truncation, hand edit) must never
    # read as "0 blockers" -> clean
    # (the writer escapes TAB/NEWLINE and strips every other control byte, so a
    # raw one in a stamp means corruption or a hand edit)
    if [ -z "$(_devloop_getpath "$sj" blockers_open)" ] || [ -z "$(_rs_pass_lines "$sp")" ] \
        || LC_ALL=C grep -q '[[:cntrl:]]' "$sp"; then
        echo "stamp unreadable: $(basename "$sp")"; exit 1
    fi
    [ -n "$card" ] || card=$(_devloop_getpath "$sj" card)
    # integrity: every recorded report exists and matches its hash
    stamped=""; blockpass=""; sources=""
    while IFS= read -r pl; do
        [ -n "$pl" ] || continue
        name=$(_rs_pfield "$pl" name); rp=$(_rs_pfield "$pl" report); sum=$(_rs_pfield "$pl" sha256)
        stamped="${stamped:+$stamped,}$name"
        mark=$(_rs_pfield "$pl" source); sources="${sources:+$sources,}${mark:-unknown}"
        if [ ! -f "$main_root/$rp" ] || [ "$(_rs_sha "$main_root/$rp")" != "$sum" ]; then
            echo "report $rp missing or hash mismatch"; exit 1
        fi
        [ "$(_rs_pfield "$pl" verdict)" = "BLOCK" ] && blockpass="${blockpass:-$name}"
    done <<RSE2
$(_rs_pass_lines "$sp")
RSE2
    # tier: an explicit --tier is taken as given; otherwise the HIGHER of the
    # tier recorded at write time and a fresh classification, so repointing
    # origin/HEAD (or any base) after the fact cannot lower it
    base_note=""
    fork_base="$base"   # the fork leg below measures against --base when it is given
    if [ -z "$tier" ]; then
        [ -n "$base" ] || base=$(devloop_default_base_ref)
        # a head contained in the base (merging the base changes nothing) is classified from the base's tip, not from an
        # older merge-base that would count changes the base already holds (lib/doc-only.sh devloop_contained_tip)
        ch=$(devloop_contained_tip "$base" "$head")
        _rs_compute_tier "$base" "${ch:-$head}" "$card"
        tier=$(_rs_tier_max "$(_devloop_getpath "$sj" tier)" "$RS_TIER")
        base_note="$RS_TIER_NOTE"
    fi
    case "$tier" in
        L|M|H) need=$(_rs_need "$tier" "$card") ;;
        *) die "bad --tier '$tier' (want L|M|H)" ;;
    esac
    missing=0
    for w in $(printf '%s' "$need" | tr ',' ' '); do
        case ",$stamped," in *",$w,"*) ;; *) missing=1 ;; esac
    done
    if [ "$missing" -eq 1 ]; then
        echo "tier $tier needs passes $need; stamped: ${stamped:-none}$base_note"; exit 1
    fi
    bo=$(_devloop_getpath "$sj" blockers_open)
    if [ "${bo:-0}" != "0" ]; then echo "open blocker(s): $bo"; exit 1; fi
    # a BLOCK verdict blocks whatever the counts say (hand-edited / mis-shaped stamp)
    if [ -n "$blockpass" ]; then echo "verdict BLOCK in pass $blockpass"; exit 1; fi
    _rs_accepted_lines "$sp" | grep . > "$tmpd/accepted" || true
    rc=0; res=$(_rs_recompute "$sp" "$tmpd/accepted") || rc=$?
    [ "$rc" -eq 0 ] || { echo "stamp has an accepted entry matching no Important"; exit 1; }
    open="${res%% *}"; un="${res#* }"
    if [ "$open" != "0" ]; then echo "unaccepted important(s): $un"; exit 1; fi
    # Last, so every other reason keeps its own message: the reviewed change was measured from the recorded fork. If
    # the head no longer forks from the default branch at (or after) it, the
    # default branch was rewritten under the stamp and the head's diff can
    # re-add what the rewrite purged: refuse until it is carried or reviewed.
    rec=$(_devloop_getpath "$sj" fork)
    if [ -n "$rec" ]; then
        # a stacked card was reviewed from its parent's branch, so a caller that
        # knows the PR's base is that parent passes it as --base (check-pre-pr, while the
        # parent PR is open); with no --base the fork is measured against the default branch
        if [ -n "$fork_base" ]; then
            db="$fork_base"
            git rev-parse --verify -q "$db^{commit}" >/dev/null 2>&1 || { echo "fork unchecked: --base '$db' does not resolve to a commit"; exit 1; }
            if ! _rs_is_default "$db"; then
                why=$(_rs_parent_base_ok "$db" "$head") || { echo "fork unchecked: $why"; exit 1; }
                why=$(_rs_dfork_ok "$sj" "$head") || { echo "fork moved: $why -- run /maxine-agents:review"; exit 1; }
            fi
        else
            db=$(devloop_default_base_ref)
        fi
        mb=""
        if [ -z "$db" ]; then
            echo "fork unchecked: the stamp records a fork point but no default branch resolves to check it against (set one: git remote set-head $(devloop_default_remote) -a)"; exit 1
        fi
        mb=$(git merge-base "$head" "$db" 2>/dev/null || true)
        if [ -z "$mb" ] || ! git merge-base --is-ancestor "$rec" "$mb" 2>/dev/null; then
            echo "fork moved: $db was rewritten under this stamp (reviewed from $(printf '%s' "$rec" | cut -c1-7), $head7 forks at $(printf '%s' "${mb:-nothing}" | cut -c1-7)) -- carry it with 'amend --rebased --old-base' or run /maxine-agents:review"; exit 1
        fi
    fi
    # the fork leg above sees only where the head forks; a merge of a ref from
    # before a rewrite keeps that fork and brings the purged commits back, so the head
    # (or the doc-only descendant the grace accepted) must not reach any of them
    why=$(_rs_purged_ok "$head" "$(_devloop_getpath "$sj" dtip)") || { echo "purged history: $why -- rebuild the lane on the default branch and run /maxine-agents:review"; exit 1; }
    echo "review-clean: head $head7 tier $tier passes $stamped, reports $sources$base_note"
    ;;

*) die "unknown subcommand '$cmd' (want write|places|amend|check|show|heading|rounds)" ;;
esac
