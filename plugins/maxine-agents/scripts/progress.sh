#!/bin/bash
# scripts/progress.sh -- what is done, what is left and where the time went, as text charts for the conversation.
#   progress.sh [--epic <slug> | --run | --days N] [--card <id>] [--no-fetch]
# Renders progress-data.sh output and recomputes no figure except "in flight", the sum of claimed and merge-queue: a
# header of at most four lines, the drift of the fix cards (pile, family, origin) with its limits or "not known", a
# cumulative flow chart, a burn-up, effort by kind and a stage waterfall (--card: one card, a bar per round, no drift).
# Every line is at most 80 columns of printable ASCII, shapes not colour. Under 5 done cards or 3 days it prints the
# header, the drift and the card ids only. A stage with no figure prints "no data"; a measured zero prints 0s. Read-only; the arguments pass to progress-data.sh. Exit 0, or 2 on a usage error.
set -u

_pg_dir=$(cd "$(dirname "$0")" && pwd)

card=""
prev=""
for a in "$@"; do
    [ "$prev" = "--card" ] && card="$a"
    prev="$a"
done

data=$(/bin/bash "$_pg_dir/progress-data.sh" "$@")
rc=$?
if [ "$rc" -eq 2 ]; then
    exit 2
fi
if [ -z "$data" ]; then
    echo "progress: no data (progress-data.sh printed nothing)"
    [ -n "$card" ] || echo "drift: not known -- progress-data.sh printed nothing"
    exit 0
fi

IFS= read -r -d '' prog <<'AWK'
function dur(s,    h, m) {
    if (s == "" || s == "-") return "no data"
    if (s < 60) return s "s"
    if (s < 3600) return int(s / 60) "m"
    h = int(s / 3600); m = int((s - h * 3600) / 60)
    return h "h" (m < 10 ? "0" : "") m "m"
}
function tok(n) {
    if (n == "" || n + 0 <= 0) return "no data"
    if (n >= 1000000) return sprintf("%.1fM", n / 1000000)
    if (n >= 1000) return sprintf("%.0fk", n / 1000)
    return n
}
function rep(c, n,    s) { s = ""; while (n-- > 0) s = s c; return s }
function pad(s, w) { while (length(s) < w) s = s " "; return s }
function scaled(v, max, w) { if (max <= 0 || v <= 0) return 0; v = int(v * w / max + 0.5); return v < 1 ? 1 : v }
function out(s) { gsub(/[^ -~]/, "?", s); print substr(s, 1, 80) }
function title(s) { out(""); out("== " s " ==") }
function wrap(label, list, n,    i, line) {
    line = label
    for (i = 1; i <= n; i++) {
        if (length(line) + 1 + length(list[i]) > 80) { out(line); line = "  " list[i] } else line = line " " list[i]
    }
    out(line)
}
function drift(    i, n, w) {
    out("")
    if (!ndr) out("drift: not known -- progress-data.sh gave no answer")
    for (i = 1; i <= ndr; i++) { n = split(dt[i], w, " "); wrap(dl[i], w, n) }
}
BEGIN { FS = "\t"; W = 40; DAYS = 14 }
/^## / { sec = substr($0, 4); next }
sec == "meta" {
    if ($1 == "generated") gen = $2
    else if ($1 == "scope") scope = $2
    else if ($1 == "issues") issues = $2
    else if ($1 == "done_cards") donecards = $2
    else if ($1 == "thin_history") thin = $2
    else if ($1 == "span_days") span = $2
    else if ($1 == "note" && note == "") note = $2
    next
}
sec == "drift" && $1 != "spoke" { ndr++; dl[ndr] = ($1 == "not_known" ? "drift: not known --" : "drift " $1 ":"); dt[ndr] = $3; next }
sec == "cfd" && $1 != "date" { nc++; cd[nc] = $1; cb[nc] = $2; cc[nc] = $3; cq[nc] = $4; cn[nc] = $5; next }
sec == "burnup" && $1 == "forecast" { if ($2 != "done_per_day") { fr = $2; fe = $4; fl = $5 } next }
sec == "burnup" && $1 != "date" { nu++; ud[nu] = $1; us[nu] = $2; un[nu] = $3; next }
sec == "kind" && $1 != "kind" { nk++; kn[nk] = $1; kc[nk] = $2; kt[nk] = $3; next }
sec == "stages" && $1 == "row" && $2 != "card" {
    nr++; rc[nr] = $2; rs[nr] = $3; rsec[nr] = $5; rf[nr] = $6
    if (!($2 in seen)) { seen[$2] = 1; ids[++ni] = $2 }
    next
}
sec == "stages" && $1 == "agg" && $2 != "stage" { na++; as[na] = $2; an[na] = $3; am[na] = $4; ap[na] = $5; has[$2] = na; next }
END {
    if (card != "") {
        out("card " card "  (" substr(gen, 1, 10) ")")
        r = 0; w = 0
        for (i = 1; i <= nr; i++) { if (rs[i] ~ /^review#/) r++; if (rs[i] ~ /^rework#/) w++ }
        out("rounds: " r " review, " w " rework; stages: " (nr + 0))
        out("data: logs; Issues " (issues == "" ? "no data" : issues))
        title("stage waterfall, one bar per round (# = time spent)")
        if (nr == 0) { out("no data"); exit }
        total = 0
        for (i = 1; i <= nr; i++) total += (rsec[i] + 0 > 0 ? rsec[i] + 0 : 0)
        off = 0
        for (i = 1; i <= nr; i++) {
            v = rsec[i] + 0
            if (rsec[i] == "" || rsec[i] == "-" || (v <= 0 && rf[i] == "approx")) { out(pad(rs[i], 12) " no data" (rf[i] == "approx" ? " (start approximate)" : "")); continue }
            l = scaled(v, total, W)
            o = (total > 0 ? int(off * W / total + 0.5) : 0); if (o + l > W) o = W - l
            out(pad(rs[i], 12) "|" rep(" ", o) rep("#", l) rep(" ", W - o - l) "| " dur(v))
            off += v
        }
        exit
    }
    last = nc
    done = (last > 0 ? cn[last] : 0); fly = (last > 0 ? cc[last] + cq[last] : 0); left = (last > 0 ? cb[last] : 0)
    out("progress: " done " done / " fly " in flight / " left " left  (" scope ", " substr(gen, 1, 10) ")")
    if (fe != "" && fe != "-") out("forecast: " fe " at " fr " done/day (" fl ")")
    else out("forecast: no data")
    best = 0; slow = ""
    for (i = 1; i <= na; i++) if (am[i] + 0 > best) { best = am[i] + 0; slow = as[i] }
    out("slowest stage: " (slow == "" ? "no data" : slow ", median " dur(best)))
    out("data: logs; Issues " (issues == "" ? "no data" : issues) (note != "" ? " (scope and forecast from logs)" : ""))
    drift()
    if (thin ~ /^yes/) {
        out("")
        out("charts start at 5 done cards over 3 days (" donecards " done, " span + 0 " day(s) so far)")
        if (ni > 0) wrap("cards with stage data:", ids, ni)
        else out("cards with stage data: none")
        exit
    }
    title("cumulative flow  # done  = in flight  . left")
    mx = 0
    for (i = 1; i <= nc; i++) { t = cb[i] + cc[i] + cq[i] + cn[i]; if (t > mx) mx = t }
    for (i = (nc > DAYS ? nc - DAYS + 1 : 1); i <= nc; i++) {
        d = scaled(cn[i], mx, W); f = scaled(cc[i] + cq[i], mx, W); l = scaled(cb[i], mx, W)
        out(substr(cd[i], 6) " |" rep("#", d) rep("=", f) rep(".", l) rep(" ", W + 3 - d - f - l) "| " cn[i] "/" (cc[i] + cq[i]) "/" cb[i])
    }
    title("burn-up  # done  . scope")
    mx = 0
    for (i = 1; i <= nu; i++) if (us[i] + 0 > mx) mx = us[i] + 0
    for (i = (nu > DAYS ? nu - DAYS + 1 : 1); i <= nu; i++) {
        d = scaled(un[i], mx, W); l = scaled(us[i], mx, W) - d; if (l < 0) l = 0
        out(substr(ud[i], 6) " |" rep("#", d) rep(".", l) rep(" ", W - d - l) "| " un[i] "/" us[i])
    }
    title("effort by kind  cards #  tokens =")
    mc = 0; mt = 0
    for (i = 1; i <= nk; i++) { if (kc[i] + 0 > mc) mc = kc[i] + 0; if (kt[i] + 0 > mt) mt = kt[i] + 0 }
    for (i = 1; i <= nk; i++)
        out(pad(substr(kn[i], 1, 12), 13) pad(kc[i], 5) pad(rep("#", scaled(kc[i], mc, 12)), 13) pad(tok(kt[i]), 8) rep("=", scaled(kt[i], mt, 12)))
    title("cycle-time waterfall  median per stage (p90, cards)")
    split("implement review#1 rework#1 queue gate post-gate", base, " ")
    n = 0
    for (i = 1; i <= na; i++) { n++; ord[n] = as[i] }
    for (i = 1; i <= 6; i++) bidx[base[i]] = i
    for (k = 1; k <= 6; k++) {
        if (base[k] in has) continue
        p = 0
        for (i = 1; i <= n; i++) if ((ord[i] in bidx) && bidx[ord[i]] < k) p = i
        for (i = n; i > p; i--) ord[i + 1] = ord[i]
        ord[p + 1] = base[k]; n++
    }
    total = 0
    for (i = 1; i <= n; i++) if (ord[i] in has) total += am[has[ord[i]]] + 0
    off = 0
    for (i = 1; i <= n; i++) {
        s = ord[i]
        if (!(s in has) || am[has[s]] == "" || am[has[s]] == "-") { out(pad(s, 12) " no data"); continue }
        k = has[s]; v = am[k] + 0
        l = scaled(v, total, W); o = (total > 0 ? int(off * W / total + 0.5) : 0); if (o + l > W) o = W - l
        out(pad(s, 12) "|" rep(" ", o) rep("#", l) rep(" ", W - o - l) "| " dur(v) " (" dur(ap[k]) ", " an[k] ")")
        off += v
    }
}
AWK

printf '%s\n' "$data" | awk -v card="$card" "$prog"
exit 0
