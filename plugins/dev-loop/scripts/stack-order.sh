#!/bin/bash
# scripts/stack-order.sh [--mode auto|always|off] [--file <path>] -- turn the depends_on DAG of open cards
# into PR stacks (docs/plans/stacked-prs.md, D2 and D3). Input, one card per line, on stdin or from --file:
#     <id> <epic or -> [<dep id> ...]
# A dep that is not an input card is taken as already merged, so a caller that acts on the plan checks each dep's state itself. Output, in a stable order (ids sorted bytewise,
# LC_ALL=C): `stack <id1> <id2> ...` (a linear chain: id2's PR targets id1's branch), `single <id>` (a PR to the
# default branch), `waits <id> <dep> ...` (deps outside the card's own stack must merge before its PR opens).
# Rules (mode is --mode, else prs.stacking, default auto): an edge dep -> card counts when both are open cards and,
# under `auto`, share an epic (`-` shares none); under `always` every edge counts; under `off` none does. A card
# CONTINUES its parent's stack when the parent is its only counted dep and it is the first, in id order, of the
# parent's such dependents; every other card starts a stack. A card that depends on itself is a cycle, except under `off`.
# Exit 0 with the plan; 1 when the counted edges contain a cycle ("CYCLE: ..." names the cards); 2 on a usage
# error. Read-only, no network, bash 3.2.
set -u

_so_dir=$(cd "$(dirname "$0")" && pwd)

die() { echo "stack-order: $*" >&2; exit 2; }

mode=""
file=""
while [ $# -gt 0 ]; do
    case "$1" in
        --mode) [ $# -ge 2 ] || die "--mode needs a value"; mode="$2"; shift 2 ;;
        --file) [ $# -ge 2 ] || die "--file needs a path"; file="$2"; shift 2 ;;
        -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
        *) die "unknown arg '$1'" ;;
    esac
done
if [ -z "$mode" ]; then
    if [ -f "$_so_dir/../lib/config.sh" ]; then
        # shellcheck source=/dev/null
        . "$_so_dir/../lib/config.sh"
        mode=$(devloop_config prs.stacking auto 2>/dev/null) || mode=auto
    fi
    [ -n "$mode" ] || mode=auto
fi
case "$mode" in
    auto|always|off) ;;
    *) die "prs.stacking must be auto, always or off (got '$mode')" ;;
esac
if [ -n "$file" ]; then
    [ -r "$file" ] || die "cannot read $file"
    exec < "$file"
fi

# Sort first so every tie is broken by id (awk's for-in order is unspecified).
LC_ALL=C sort -k1,1 | LC_ALL=C awk -v mode="$mode" '
    NF == 0 { next }
    $1 ~ /^#/ { next }
    {
        id = $1
        if (id in seen) { printf "stack-order: duplicate card %s\n", id > "/dev/stderr"; bad = 1; next }
        seen[id] = 1; order[++n] = id
        epic[id] = (NF >= 2) ? $2 : "-"
        rawdeps[id] = ""
        for (i = 3; i <= NF; i++) rawdeps[id] = rawdeps[id] " " $i
    }
    END {
        if (bad) exit 2
        # counted edges: dep -> card
        for (k = 1; k <= n; k++) {
            id = order[k]
            m = split(rawdeps[id], d, " ")
            nd[id] = 0
            for (j = 1; j <= m; j++) {
                p = d[j]
                if (p == "" || !(p in seen)) continue
                if (mode == "off") continue
                # a card that depends on itself is a cycle of one, as lint says
                if (p == id) { if (!(id in selfcyc)) nself++; selfcyc[id] = 1; continue }
                if (mode == "auto" && (epic[id] == "-" || epic[id] != epic[p])) continue
                if ((id SUBSEP p) in has) continue
                has[id, p] = 1
                dep[id, ++nd[id]] = p
                indeg[id]++
                kids[p] = kids[p] " " id
            }
        }
        # cycle check (Kahn), ids in order so the output is stable
        qh = 0; qt = 0
        for (k = 1; k <= n; k++) { id = order[k]; deg[id] = indeg[id] + 0; if (deg[id] == 0) q[++qt] = id }
        while (qh < qt) {
            cur = q[++qh]
            c = split(kids[cur], r, " ")
            for (j = 1; j <= c; j++) if (r[j] != "") { deg[r[j]]--; if (deg[r[j]] == 0) q[++qt] = r[j] }
        }
        if (qt < n || nself > 0) {
            printf "CYCLE: depends_on graph has a cycle among:"
            for (k = 1; k <= n; k++) if (deg[order[k]] > 0 || (order[k] in selfcyc)) printf " %s", order[k]
            print ""
            exit 1
        }
        # continuation: the first (by id) single-dep child of each parent
        for (k = 1; k <= n; k++) {
            id = order[k]
            if (nd[id] != 1) continue
            p = dep[id, 1]
            if (!(p in next_of)) { next_of[p] = id; prev_of[id] = p }
        }
        # emit stacks from their roots (a card with no stack predecessor)
        for (k = 1; k <= n; k++) {
            id = order[k]
            if (id in prev_of) continue
            line = id; len = 1; cur = id
            while (cur in next_of) { cur = next_of[cur]; line = line " " cur; len++ }
            if (len >= 2) print "stack " line
            else print "single " id
        }
        # waits: counted deps that are not the stack predecessor
        for (k = 1; k <= n; k++) {
            id = order[k]
            w = ""
            for (j = 1; j <= nd[id]; j++) {
                p = dep[id, j]
                if ((id in prev_of) && prev_of[id] == p) continue
                w = w " " p
            }
            if (w != "") print "waits " id w
        }
    }'
rc=$?
exit "$rc"
