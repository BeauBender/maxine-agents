# scripts/progress-data.awk -- the aggregation engine behind scripts/progress-data.sh. Portable to BSD awk and gawk
# (no mktime, systime, gensub, ARGIND or whole-array delete); times are UTC epoch seconds from the civil-from-days
# algorithm below. Inputs are classified by FILENAME against -v f_vsm (merged .vsm.jsonl), f_spend (merged
# .model-spend.jsonl), f_issues (TSV: id created closed done epic kindlabels typeword), f_kmap (TSV: kindlabels typeword idclass kind)
# and f_idkind (TSV: id kind; wins over f_kmap). f_loop (.loop-telemetry.jsonl): see idle(). A closed Issue not done leaves scope on its close date. f_drift: see drift().
# -v now=<ISO>, days=<N|"">, epic=<slug|"">, card_filter=<id|"">, run=<0|1>, issues=<fetched|skipped|unavailable|files>.
# Output: sections introduced by a "## <name>" line, tab-separated rows under it.
# A stage time is the vsm phase residence when one exists, else the spend rows' duration_ms; a stage start is the
# vsm mark, else the spend row's ts minus its duration_ms. A rework round with no rework mark starts at its own ts minus
# duration (exact enough, not flagged), else at the end of the stage before it, which is flagged approx; consecutive review rows are one review round. A card's pull is the last pull at or before its first implement
# start, so a claim minted only to reserve the id (no implement, queue or done after it) never counts as work.

function jstr(line, key,   re, v) {
    re = "\"" key "\":\""
    if (match(line, re) == 0) return ""
    v = substr(line, RSTART + RLENGTH)
    if (match(v, /"/) == 0) return ""
    return substr(v, 1, RSTART - 1)
}

function jnum(line, key,   re, v) {
    re = "\"" key "\":"
    if (match(line, re) == 0) return ""
    v = substr(line, RSTART + RLENGTH)
    if (match(v, /^-?[0-9]+/) == 0) return ""
    return substr(v, RSTART, RLENGTH) + 0
}

function iso2ep(s,   y, mo, d, h, mi, se, era, yoe, doy, doe, dd) {
    if (length(s) != 20) return -1
    if (substr(s, 5, 1) != "-" || substr(s, 8, 1) != "-") return -1
    if (substr(s, 11, 1) != "T" || substr(s, 20, 1) != "Z") return -1
    y = substr(s, 1, 4) + 0; mo = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
    h = substr(s, 12, 2) + 0; mi = substr(s, 15, 2) + 0; se = substr(s, 18, 2) + 0
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return -1
    y -= (mo <= 2) ? 1 : 0
    era = int(((y >= 0) ? y : y - 399) / 400)
    yoe = y - era * 400
    doy = int((153 * (mo + ((mo > 2) ? -3 : 9)) + 2) / 5) + d - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    dd = era * 146097 + doe - 719468
    return dd * 86400 + h * 3600 + mi * 60 + se
}

function day2date(dn,   z, era, doe, yoe, y, doy, mp, d, m) {
    z = dn + 719468
    era = int(((z >= 0) ? z : z - 146096) / 146097)
    doe = z - era * 146097
    yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
    y = yoe + era * 400
    doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
    mp = int((5 * doy + 2) / 153)
    d = doy - int((153 * mp + 2) / 5) + 1
    m = mp + ((mp < 10) ? 3 : -9)
    if (m <= 2) y++
    return sprintf("%04d-%02d-%02d", y, m, d)
}

function ep2iso(e,   dn, r) {
    dn = int(e / 86400); r = e - dn * 86400
    return sprintf("%sT%02d:%02d:%02dZ", day2date(dn), int(r / 3600), int((r % 3600) / 60), r % 60)
}

function isort(arr, n,   i, j, t) {
    for (i = 2; i <= n; i++) {
        t = arr[i]; j = i - 1
        while (j >= 1 && arr[j] > t) { arr[j + 1] = arr[j]; j-- }
        arr[j + 1] = t
    }
}

function pctl(arr, n, p,   idx) {
    if (n == 0) return 0
    idx = int((p * (n - 1)) / 100 + 0.5) + 1
    if (idx > n) idx = n
    return arr[idx]
}

function ms2s(ms) { return (ms > 0) ? int((ms + 999) / 1000) : 0 }

function idclass(id) {
    if (id ~ /^BUG[0-9-]/) return "B"
    if (id ~ /^CHORE/) return "C"
    if (id ~ /^DOC/) return "D"
    return "O"
}

function emit(c, stage, start, secs, flag,   k) {
    printf "row\t%s\t%s\t%s\t%d\t%s\n", c, stage, (start > 0 ? ep2iso(start) : "-"), secs, flag
    k = stage
    agg_n[k]++
    agg_v[k, agg_n[k]] = secs
}

function min_set(arr, c, v) { if (!(c in arr) || v < arr[c]) arr[c] = v }

function state_at(c, e) {
    if (c in done_at && done_at[c] <= e) return "done"
    if ((c in gone_at) && gone_at[c] <= e) return ""
    if (c in mq_ep && mq_ep[c] <= e) return "queue"
    if (c in pull_at && pull_at[c] <= e) return "claimed"
    if (created_at[c] <= e) return "backlog"
    return ""
}

{
    if (FILENAME == f_kmap) { kmap[$1 SUBSEP $2 SUBSEP $3] = $4; next }
    if (FILENAME == f_idkind) { idkind[$1] = $2; next }
    if (FILENAME == f_drift) {
        d_asked[$1] = 1
        if (NF < 2) next
        if (iso2ep($2) < 0 || ($3 != "-" && iso2ep($3) < 0)) { d_bad = $1; next }
        d_n++; d_id[d_n] = $1; d_made[d_n] = iso2ep($2); d_shut[d_n] = iso2ep($3); d_up[d_n] = ($4 == "-" ? "" : $4)
        d_door[d_n] = $5 + 0; d_fix[d_n] = $6 + 0
        if (!($1 in d_row)) d_row[$1] = d_n
        next
    }
    if (FILENAME == f_issues) {
        id = $1; if (id !~ /^[A-Za-z0-9._-]+$/) next
        ep = iso2ep($2)
        universe[id] = 1
        if (ep >= 0) created_at[id] = ep
        cl = iso2ep($3)
        if (cl >= 0) { if ($4 == "1") closed_at[id] = cl; else gone_at[id] = cl }
        iss[id] = 1; i_epic[id] = $5; i_klabels[id] = $6; i_type[id] = $7
        next
    }
    ts = jstr($0, "ts"); ep = iso2ep(ts)
    if (ep < 0) next
    if (FILENAME == f_loop) {
        if (jstr($0, "event") == "pull_mode") { n_mode++; mode_ep[n_mode] = ep; mode_on[n_mode] = jstr($0, "value") }
        next
    }
    c = jstr($0, "card")
    if (c != "" && c !~ /^[A-Za-z0-9._-]+$/) next
    if (FILENAME == f_vsm) {
        if (!vsm_from || ep < vsm_from) vsm_from = ep
        ph = jstr($0, "phase"); ev = jstr($0, "event")
        if (ph == "swarm_target") {
            sq = jnum($0, "seq"); if (sq == "") sq = 0
            if (ts > run_ts || (ts == run_ts && sq >= run_seq)) { run_ts = ts; run_seq = sq; run_members = jstr($0, "members") }
            next
        }
        if (c == "" || ph == "" || ev == "") next
        universe[c] = 1
        min_set(first_ep, c, ep)
        if (!(c in last_ep) || ep > last_ep[c]) last_ep[c] = ep
        if (ev == "phase") {
            if ((c in cur_phase) && ep >= cur_ep[c]) residence[c, cur_phase[c]] += ep - cur_ep[c]
            cur_phase[c] = ph; cur_ep[c] = ep
            if (ph == "pull") { npull[c]++; pulls[c, npull[c]] = ep }
            if (ph == "implement") min_set(impl_phase, c, ep)
            if (ph == "merge_queued") min_set(mq_ep, c, ep)
            if (ph == "done") min_set(vdone, c, ep)
        } else if (ev == "mark") {
            if (ph == "spawn") min_set(spawn_ep, c, ep)
            if (ph == "rework") { nrw[c]++; rw_ep[c, nrw[c]] = ep }
            if (ph == "merged") min_set(merged_ep, c, ep)
            if (ph == "released") rel_ep[c] = ep
            if (ph == "gate_start" && !(c in gs1)) gs1[c] = ep
            if ((ph == "ci_pass" || ph == "gate_fail") && (c in gs1) && !(c in ge1)) ge1[c] = ep
            if (ph == "ci_pass") ci_pass[c] = ep
        }
        next
    }
    if (FILENAME == f_spend) {
        if (c == "") next
        universe[c] = 1
        min_set(first_ep, c, ep)
        if (!(c in last_ep) || ep > last_ep[c]) last_ep[c] = ep
        t = jnum($0, "tokens"); if (t != "") tokens[c] += t
        nsp[c]++
        sp_ts[c, nsp[c]] = ep; sp_out[c, nsp[c]] = jstr($0, "outcome"); sp_dur[c, nsp[c]] = jnum($0, "duration_ms") + 0
        next
    }
}

END {
    if (drift_only) { drift(); exit }
    now_ep = iso2ep(now)
    since = (days != "") ? now_ep - days * 86400 : -1
    n = 0
    for (c in universe) ids[++n] = c
    isort(ids, n)

    for (k = 1; k <= n; k++) {
        c = ids[k]
        impl_start[c] = 0; impl_secs[c] = 0
        if (c in impl_phase) impl_start[c] = impl_phase[c]
        for (i = 1; i <= nsp[c]; i++) if (sp_out[c, i] == "implement") {
            s = sp_ts[c, i] - ms2s(sp_dur[c, i])
            if (impl_start[c] == 0 || (!(c in impl_phase) && s < impl_start[c])) impl_start[c] = s
            impl_secs[c] += sp_dur[c, i]
        }
        if (impl_start[c] == 0 && (c in spawn_ep)) impl_start[c] = spawn_ep[c]
        d = 0
        if (c in vdone) d = vdone[c]; else if (c in merged_ep) d = merged_ep[c]; else if (c in closed_at) d = closed_at[c]
        if (d > 0) done_at[c] = d
        lim = 0
        if (impl_start[c] > 0) lim = impl_start[c]; else if (d > 0) lim = d; else if (c in mq_ep) lim = mq_ep[c]
        if (lim > 0) {
            best = 0; early = 0
            for (i = 1; i <= npull[c]; i++) {
                if (pulls[c, i] <= lim && pulls[c, i] > best) best = pulls[c, i]
                if (early == 0 || pulls[c, i] < early) early = pulls[c, i]
            }
            if (best == 0) best = early
            if (best > 0) pull_at[c] = best
        }
        created_at[c] = (c in created_at) ? created_at[c] : ((c in first_ep) ? first_ep[c] : (c in done_at ? done_at[c] : 0))
        if (created_at[c] == 0) created_at[c] = now_ep
    }

    for (k = 1; k <= n; k++) {
        c = ids[k]; ok = 1
        if (card_filter != "" && c != card_filter) ok = 0
        if (epic != "" && !(c in iss && i_epic[c] == epic)) ok = 0
        if (run) { inrun = 0; m = split(run_members, rm, ","); for (j = 1; j <= m; j++) if (rm[j] == c) inrun = 1; if (!inrun) ok = 0 }
        if (ok) { scope[c] = 1; nscope++; sc[nscope] = c }
    }

    d_done = 0; lo = 0; hi = 0
    for (k = 1; k <= nscope; k++) {
        c = sc[k]
        if (c in done_at) d_done++
        if (c in first_ep) {
            if (lo == 0 || first_ep[c] < lo) lo = first_ep[c]
            if (hi == 0 || last_ep[c] > hi) hi = last_ep[c]
        }
    }
    span = (lo > 0) ? int(hi / 86400) - int(lo / 86400) + 1 : 0

    print "## meta"
    printf "generated\t%s\n", now
    printf "scope\t%s\n", (card_filter != "" ? "card:" card_filter : (epic != "" ? "epic:" epic : (run ? "run" : (days != "" ? "days:" days : "all"))))
    printf "issues\t%s\n", issues
    if (run) printf "run\t%s\n", (run_ts == "" ? "no swarm recorded" : "swarm " run_ts)
    printf "cards\t%d\n", nscope
    printf "done_cards\t%d\n", d_done
    printf "span_days\t%d\n", span
    if (d_done < 5 || span < 3) printf "thin_history\tyes\tdone_cards=%d span_days=%d (under 5 done cards or 3 days)\n", d_done, span
    else printf "thin_history\tno\n"
    if (epic != "" && issues != "fetched") printf "note\tepic scope needs the Issues read; none was made\n"

    if (issues != "fetched" && card_filter == "") printf "note\tno Issues read: backlog, scope and forecast count every logged card not marked done\n"

    d1 = int(now_ep / 86400)
    d0 = d1
    for (k = 1; k <= nscope; k++) { dc = int(created_at[sc[k]] / 86400); if (dc < d0) d0 = dc }
    if (since >= 0 && int(since / 86400) > d0) d0 = int(since / 86400)
    if (d1 - d0 > 365) d0 = d1 - 365

    print "## cfd"
    print "date\tbacklog\tclaimed\tmerge_queue\tdone"
    for (dn = d0; dn <= d1; dn++) {
        e = (dn + 1) * 86400 - 1
        nb = 0; ncl = 0; nq = 0; nd = 0
        for (k = 1; k <= nscope; k++) {
            st = state_at(sc[k], e)
            if (st == "backlog") nb++; else if (st == "claimed") ncl++; else if (st == "queue") nq++; else if (st == "done") nd++
        }
        printf "%s\t%d\t%d\t%d\t%d\n", day2date(dn), nb, ncl, nq, nd
    }

    print "## burnup"
    print "date\tscope\tdone"
    for (dn = d0; dn <= d1; dn++) {
        e = (dn + 1) * 86400 - 1
        ns = 0; nd = 0
        for (k = 1; k <= nscope; k++) { st = state_at(sc[k], e); if (st != "") ns++; if (st == "done") nd++ }
        printf "%s\t%d\t%d\n", day2date(dn), ns, nd
        if (dn == d1) { total_scope = ns; done_now = nd }
    }
    done_7 = 0; done_nw = 0
    for (k = 1; k <= nscope; k++) {
        if (state_at(sc[k], now_ep - 7 * 86400) == "done") done_7++
        if (state_at(sc[k], now_ep) == "done") done_nw++
    }
    rate = (done_nw - done_7) / 7
    remaining = total_scope - done_now
    print "forecast\tdone_per_day\tremaining\teta_date\tlabel"
    if (rate > 0) printf "forecast\t%.2f\t%d\t%s\testimate\n", rate, remaining, day2date(d1 + int(remaining / rate + 0.999))
    else printf "forecast\t%.2f\t%d\t-\testimate\n", rate, remaining

    print "## kind"
    print "kind\tcards\ttokens\tderived_cards"
    for (k = 1; k <= nscope; k++) {
        c = sc[k]
        if (since >= 0 && (last_ep[c] + 0) < since && (c in done_at) && done_at[c] < since) continue
        if (c in idkind) kd = idkind[c]
        else kd = kmap[(i_klabels[c] == "" ? "-" : i_klabels[c]) SUBSEP (i_type[c] == "" ? "-" : i_type[c]) SUBSEP idclass(c)]
        if (kd == "") kd = "unclassified"
        dv = 0
        if (kd ~ / derived$/) { dv = 1; sub(/ derived$/, "", kd) }
        kn[kd]++; kt[kd] += tokens[c]; kdv[kd] += dv
        if (!(kd in kseen)) { kseen[kd] = 1; knames[++nk] = kd }
    }
    isort(knames, nk)
    for (j = 1; j <= nk; j++) printf "%s\t%d\t%d\t%d\n", knames[j], kn[knames[j]], kt[knames[j]], kdv[knames[j]]

    print "## stages"
    print "row\tcard\tstage\tstart\tseconds\tflag"
    maxr = 0
    for (k = 1; k <= nscope; k++) {
        c = sc[k]
        if (since >= 0 && (last_ep[c] + 0) < since && (c in done_at) && done_at[c] < since) continue
        if ((c in pull_at) && has_issue(c) && pull_at[c] >= created_at[c]) emit(c, "wait", created_at[c], pull_at[c] - created_at[c], "")
        isecs = (residence[c, "implement"] > 0) ? residence[c, "implement"] : ms2s(impl_secs[c])
        if (isecs > 0) emit(c, "implement", impl_start[c], isecs, "")
        rn = 0; wn = 0; prev_end = 0; inrev = 0
        for (i = 1; i <= nsp[c]; i++) {
            o = sp_out[c, i]; ds = ms2s(sp_dur[c, i]); st = sp_ts[c, i] - ds
            if (o == "review") {
                if (!inrev) { rn++; inrev = 1; rv_s = st; rv_e = sp_ts[c, i] }
                else { if (st < rv_s) rv_s = st; if (sp_ts[c, i] > rv_e) rv_e = sp_ts[c, i] }
                if (rn > maxr) maxr = rn
                prev_end = sp_ts[c, i]
            } else if (o == "rework" || o == "reworked" || o == "implement") {
                if (inrev) { emit(c, "review#" rn, rv_s, rv_e - rv_s, ""); inrev = 0 }
                if (o == "implement") { prev_end = sp_ts[c, i]; continue }
                wn++
                if (wn > maxr) maxr = wn
                if ((c, wn) in rw_ep) emit(c, "rework#" wn, rw_ep[c, wn], ds, "")
                else emit(c, "rework#" wn, (sp_dur[c, i] > 0 ? st : prev_end), ds, (sp_dur[c, i] > 0 ? "" : "approx"))
                prev_end = sp_ts[c, i]
            }
        }
        if (inrev) emit(c, "review#" rn, rv_s, rv_e - rv_s, "")
        if (rn == 0 && residence[c, "review_start"] > 0) { rn = 1; if (maxr < 1) maxr = 1; emit(c, "review#1", 0, residence[c, "review_start"], "") }
        if ((c in mq_ep) && (c in gs1) && gs1[c] >= mq_ep[c]) emit(c, "queue", mq_ep[c], gs1[c] - mq_ep[c], "")
        if ((c in gs1) && (c in ge1)) emit(c, "gate", gs1[c], ge1[c] - gs1[c], "")
        if ((c in ci_pass) && (c in done_at) && done_at[c] >= ci_pass[c]) emit(c, "post-gate", ci_pass[c], done_at[c] - ci_pass[c], "")
    }

    if (card_filter == "") idle()
    print "agg\tstage\tcards\tmedian_s\tp90_s"
    nm = 0
    names[++nm] = "wait"; names[++nm] = "implement"
    for (r = 1; r <= maxr; r++) { names[++nm] = "review#" r; names[++nm] = "rework#" r }
    names[++nm] = "queue"; names[++nm] = "gate"; names[++nm] = "post-gate"; names[++nm] = "idle"
    for (j = 1; j <= nm; j++) {
        s = names[j]; cnt = agg_n[s] + 0
        if (cnt == 0) continue
        for (i = 1; i <= cnt; i++) tmp[i] = agg_v[s, i]
        isort(tmp, cnt)
        printf "agg\t%s\t%d\t%d\t%d\n", s, cnt, pctl(tmp, cnt, 50), pctl(tmp, cnt, 90)
    }
    drift()
}

function has_issue(c) { return (c in iss) }

# idle(): the "idle" rows, one per stretch of time in which the loop did nothing, by the pull_mode events of this machine
# and the lanes of every card, whatever the scope: "off" (pull mode off), "on" (on, and no lane running) or "unknown"
# (before the first event; or on, and before the lanes' log begins, or while a lane whose end is in no log may still run).
# A lane runs from the pull or the first work to done, a closed Issue, a release or a move back to the backlog. Only off
# and on count in the stage's figures.
function idle(   i, j, k, c, s, e, x, y, from, nb, bound, st) {
    from = (since >= 0) ? since : now_ep
    if (since < 0) {
        for (c in first_ep) if (first_ep[c] < from) from = first_ep[c]
        if (n_mode && mode_ep[1] < from) from = mode_ep[1]
    }
    for (k = 1; k <= n; k++) {
        c = ids[k]
        if (c in pull_at) s = pull_at[c]
        else if (impl_start[c] > 0) s = impl_start[c]
        else if (c in mq_ep) s = mq_ep[c]
        else continue
        nl++; l_from[nl] = s; l_open[nl] = 0
        if (c in done_at) l_to[nl] = done_at[c]
        else if (c in gone_at) l_to[nl] = gone_at[c]
        else {
            l_to[nl] = last_ep[c]
            l_open[nl] = !(cur_phase[c] == "backlog" || cur_phase[c] == "staged" || ((c in rel_ep) && rel_ep[c] >= last_ep[c]))
        }
    }
    print "idle\tstart\tseconds\tstate"
    stretch(from, (n_mode && mode_ep[1] < now_ep) ? mode_ep[1] : now_ep, "unknown")
    for (i = 1; i <= n_mode; i++) {
        x = (mode_ep[i] > from) ? mode_ep[i] : from
        y = (i < n_mode && mode_ep[i + 1] < now_ep) ? mode_ep[i + 1] : now_ep
        if (y <= x) continue
        if (mode_on[i] != "on") { stretch(x, y, (mode_on[i] == "off") ? "off" : "unknown"); continue }
        nb = 0; bound[++nb] = x; bound[++nb] = y
        if (vsm_from > x && vsm_from < y) bound[++nb] = vsm_from
        for (j = 1; j <= nl; j++) {
            if (l_from[j] > x && l_from[j] < y) bound[++nb] = l_from[j]
            if (l_to[j] > x && l_to[j] < y) bound[++nb] = l_to[j]
        }
        isort(bound, nb)
        for (k = 1; k < nb; k++) {
            s = bound[k]; e = bound[k + 1]; st = (vsm_from && s >= vsm_from) ? "on" : "unknown"
            if (e <= s) continue
            for (j = 1; j <= nl; j++) {
                if (l_from[j] <= s && l_to[j] >= e) { st = "busy"; break }
                if (l_open[j] && l_to[j] <= s) st = "unknown"
            }
            stretch(s, e, st)
        }
    }
    stretch(now_ep, now_ep + 1, "busy")
}

# stretch(<from>, <to>, <state>): joins it to the one before when nothing changed; a finished one that is not busy is a row.
function stretch(s, e, st) {
    if (e <= s) return
    if (st == s_st && s == s_to) { s_to = e; return }
    if (s_st != "" && s_st != "busy") {
        printf "idle\t%s\t%d\t%s\n", ep2iso(s_from), s_to - s_from, s_st
        if (s_st != "unknown") agg_v["idle", ++agg_n["idle"]] = s_to - s_from
    }
    s_from = s; s_to = e; s_st = st
}

# drift(): the "## drift" section, rows <what> <1 = an alarm that is due> <text>, from f_drift (TSV: id created closed found-in
# door fix; a row with an id only is a card that was asked for and is not on the tracker). Days are steps of 24 hours back
# from now, so no time zone decides anything. -v pile_days, family_max (0 = off), spoke (the last "spoke" row: the alarms
# already heard), drift_why, family_why (why it was not read), ask=1 (print only the cards that are still to be asked for).
function drift(   i, k, n, t, w, q, at, ep, due, open, shut, heard, fam, order, nf, best, c, state, nnew, nodoor, carried) {
    now_ep = iso2ep(now)
    if (ask) { ask_for(); return }
    print "## drift"
    if (drift_why == "" && d_bad != "") drift_why = "card " d_bad " has a date that cannot be read"
    if (drift_why != "") { printf "not_known\t-\t%s\n", drift_why; return }
    n = split(spoke, w, " ")
    for (i = 1; i <= n; i++) {
        at = index(w[i], "@"); ep = iso2ep(substr(w[i], at + 1))
        if (at < 2 || ep < 0 || ep > now_ep) continue
        if (split(substr(w[i], 1, at - 1), q, /[=\/]/) == 3) { s_all = w[i]; s_open = q[2] + 0; s_shut = q[3] + 0; s_ep = ep }
        else if (now_ep - ep < 14 * 86400) { heard[substr(w[i], 1, at - 1)] = 1; state = state " " w[i] }
    }

    due = (pile_days > 0)
    for (k = 4; k >= 0; k--) if (!pile_over(now_ep - k * 86400)) due = 0
    open = p_open; shut = p_shut
    if (due && s_all != "") {
        due = (s_shut > 0) ? (open * s_shut >= 2 * s_open * shut) : (open >= 2 * s_open)
        for (t = now_ep - 5 * 86400; t > s_ep; t -= 86400) if (!pile_over(t)) due = 1
    }
    if (due) s_all = "pile=" open "/" shut "@" now
    if (d_n == 0) printf "pile\t0\tno card on the tracker has kind: fix"
    else printf "pile\t%d\t%d fix cards open, %s", due, open, (shut ? shut " closed in 7 days = " sprintf("%.0f", open * 7 / shut) " days of work" : "none closed in 7 days")
    printf " (limit %s, from 10 open)\n", (pile_days > 0 ? pile_days (shut || d_n == 0 ? "" : " days of work") : "off")

    for (i = 1; i <= d_n; i++) {
        if (d_fix[i] && d_up[i] != "") carried++
        if (!is_new(i)) continue
        nnew++
        if (!parent(i) || d_door[i]) nodoor++
        c = d_id[first_card(i)]
        if (!(c in fam)) order[++nf] = c
        fam[c]++
        if (best == "" || fam[c] > fam[best]) best = c
    }
    if (family_why != "") printf "family\t-\tnot known: %s\n", family_why
    else if (d_n && !carried) printf "family\t-\tnothing to count: no fix card carries a found-in: label (limit %s)\n", family_max
    else {
        k = 0
        for (i = 1; i <= nf; i++) if (family_max > 0 && fam[order[i]] >= family_max) {
            c = order[i]; k++; due = !(c in heard)
            printf "family\t%d\t%d fix cards made in 7 days go back to %s (limit %d)\n", due, fam[c], c, family_max
            if (due) state = state " " c "@" now
        }
        if (!k) printf "family\t0\t%s (limit %s)\n", (fam[best] > 1 ? fam[best] " fix cards made in 7 days go back to " best : "no two fix cards made in 7 days go back to one card"), (family_max > 0 ? family_max : "off")
    }
    if (family_why != "") printf "origin\t0\tnot known: %s\n", family_why
    else if (nnew) printf "origin\t0\t%d of %d fix cards made in 7 days (%.0f%%) name no origin or were filed past a refusal\n", nodoor, nnew, nodoor * 100 / nnew
    else printf "origin\t0\tno fix card was made in 7 days\n"
    printf "spoke\t0\t%s\n", s_all state
}

function is_new(i) { return d_fix[i] && d_made[i] <= now_ep && d_made[i] > now_ep - 7 * 86400 }

# pile_over(<epoch>): were at least 10 fix cards open then, and more than pile_days days of the 7 days before would close?
function pile_over(t,   i) {
    p_open = 0; p_shut = 0
    for (i = 1; i <= d_n; i++) {
        if (!d_fix[i] || d_made[i] > t) continue
        if (d_shut[i] < 0 || d_shut[i] > t) p_open++
        else if (d_shut[i] > t - 7 * 86400) p_shut++
    }
    return p_open >= 10 && p_open * 7 > pile_days * p_shut
}

# parent(<row>): the row of the card it was found in, 0 when it names none that is on the tracker.
function parent(i) { return (d_up[i] in d_row) ? d_row[d_up[i]] : 0 }

# first_card(<row>): the end of the found-in: chain; of a chain that runs in a circle, its oldest card.
function first_card(i,   seen, k, best) {
    while (parent(i) && !(i in seen)) { seen[i] = 1; i = parent(i) }
    if (!parent(i)) return i
    best = i
    for (k = parent(i); k != i; k = parent(k)) if (d_made[k] " " d_id[k] < d_made[best] " " d_id[best]) best = k
    return best
}

# ask_for(): the cards named in the chains of the new fix cards that no row answers for yet.
function ask_for(   i, k, seen, said, up) {
    for (i = 1; i <= d_n; i++) if (is_new(i)) {
        split("", seen)
        for (k = i; parent(k) && !(k in seen); k = parent(k)) seen[k] = 1
        up = d_up[k]
        if (up != "" && !(up in d_asked) && !(up in said)) { said[up] = 1; print up }
    }
}
