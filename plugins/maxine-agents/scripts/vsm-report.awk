# scripts/vsm-report.awk -- the value-stream aggregation engine, driven by scripts/vsm-report.sh; its own file for
# the reason lib/devloop-json.awk is: bash 3.2's command-substitution parser mis-handles certain quote sequences
# inside $(cat <<'EOF' ...) heredocs. Portable to BSD/one-true-awk AND gawk (no mktime, gensub, ARGIND, interval
# regexes or whole-array delete); ISO8601Z -> epoch uses the civil-from-days algorithm below (UTC only, no DST).
# Inputs, classified by FILENAME against the -v file vars, never by read order: f_vsm (merged+deduped+sorted .vsm.jsonl),
# f_spend (.model-spend.jsonl), f_catch (.review-catches.jsonl), f_loop (.loop-telemetry.jsonl), f_feedback (merged
# .review-feedback.jsonl); since=<ISO|""> lexical ts floor; card_filter=<id|"">; mode=<text|csv>; pricing=<"model:usd_per_1M,...">.
# Phase residence (docs/vsm-schema.md): an event=phase record ENTERS a phase (residence accrues to the card's next phase record); event=mark annotates. A pull plus a done gives a lead time.
# Repeat-feedback rate: f_feedback records {ts,pr,author,path,comment,normal,repeat}; `repeat:true` means an earlier
# record already carried the same `normal` class (a lesson did not stick). De-duped by ts+pr+normal, not whole-line.
# TEXT MODE ONLY: the csv columns stay byte-compatible. Agent stalls: f_loop records with event=agent_stall (field
# `verdict`) are counted into one waste-signal line, "agent stalls: N -- <verdict>=<count> ..." (verdicts sorted).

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

# jval: a scalar whatever its JSON spelling -- a quoted string or a bare number (the coverage
# event's total/floor/delta are decimals, which loop-telemetry.sh emits as strings; an integer
# total arrives bare). Returns "" when the key is absent.
function jval(line, key,   re, v) {
    re = "\"" key "\":"
    if (match(line, re) == 0) return ""
    v = substr(line, RSTART + RLENGTH)
    if (substr(v, 1, 1) == "\"") {
        v = substr(v, 2)
        if (match(v, /"/) == 0) return ""
        return substr(v, 1, RSTART - 1)
    }
    if (match(v, /^-?[0-9.]+/) == 0) return ""
    return substr(v, RSTART, RLENGTH)
}

function jbool(line, key,   re) {
    re = "\"" key "\":true"
    return (match(line, re) > 0)
}

function iso2ep(s,   y, mo, d, h, mi, se, era, yoe, doy, doe, days) {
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
    days = era * 146097 + doe - 719468
    return days * 86400 + h * 3600 + mi * 60 + se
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

function fmt_dur(s) {
    if (s >= 3600) return sprintf("%.1fh", s / 3600)
    if (s >= 60) return sprintf("%.1fm", s / 60)
    return sprintf("%ds", s)
}

BEGIN {
    n_pricing = split(pricing, _pr, ",")
    for (_i = 1; _i <= n_pricing; _i++) {
        if (split(_pr[_i], _kv, ":") == 2) price_per_1m[_kv[1]] = _kv[2] + 0
    }
    have_pricing = (n_pricing > 0 && pricing != "")
}

{
    ts = jstr($0, "ts")
    if (since != "" && ts != "" && ts < since) next

    if (FILENAME == f_vsm) {
        card = jstr($0, "card"); phase = jstr($0, "phase"); ev = jstr($0, "event")
        if (card == "" || phase == "" || ev == "") next
        ep = iso2ep(ts); if (ep < 0) next
        seen[card] = 1
        if (ev == "phase") {
            if (last_phase[card] != "" && last_ep[card] > 0 && ep >= last_ep[card])
                residence[card "," last_phase[card]] += ep - last_ep[card]
            last_phase[card] = phase; last_ep[card] = ep
            if (phase == "pull" && pull_ep[card] == 0) pull_ep[card] = ep
            if (phase == "done" && done_ep[card] == 0) done_ep[card] = ep
            phases_seen[phase] = 1
        } else if (ev == "mark") {
            if (phase == "rework") rework[card]++
            if (phase == "escalated") escalated[card] = 1
            if (phase == "merged") { pr = jnum($0, "pr"); if (pr != "") merged_pr[card] = pr }
            if (phase == "conflict") conflicts++
        }
        next
    }

    if (FILENAME == f_spend) {
        card = jstr($0, "card"); if (card == "") next
        t = jnum($0, "tokens"); if (t != "") tokens[card] += t
        m = jstr($0, "model")
        if (m != "" && t != "") { model_tokens[m] += t; models_seen[m] = 1 }
        outc = jstr($0, "outcome")
        d = jnum($0, "duration_ms")
        if (outc == "implement" && d != "") sp_impl_ms[card] += d
        if (outc == "review" && d != "") sp_rev_ms[card] += d
        if (outc == "rework" || outc == "reworked") sp_rounds[card]++
        sp_rows[card]++
        if (outc == "reworked" || outc == "rework") spend_rework++
        spend_rows++
        next
    }

    if (FILENAME == f_catch) {
        ct = jstr($0, "catch_type"); if (ct == "") next
        catches[ct]++; catch_total++
        next
    }

    if (FILENAME == f_loop) {
        ev = jstr($0, "event"); if (ev == "") next
        if (ev == "wait_on_user") waits++
        # context guard: main-thread reads refused / allowed by line range, with their KB
        if (ev == "read_denied") { rd_n++; rd_kb += jnum($0, "kb") }
        if (ev == "read_allowed_ranged") { rr_n++; rr_kb += jnum($0, "kb") }
        if (ev == "api_throttle" || ev == "api_unavailable") { c = jnum($0, "count"); throttle_events += (c == "" ? 1 : c) }
        if (ev == "test_run") {
            test_runs++
            if (jstr($0, "outcome") == "pass") test_pass++
        }
        # coverage (stamp-coverage.sh): count the runs and keep the LATEST total/floor
        # (max ts; the file order is not time order once actor streams are merged).
        if (ev == "coverage") {
            cov_runs++
            if (cov_last_ts == "" || ts >= cov_last_ts) {
                cov_last_ts = ts
                cov_total = jval($0, "total"); cov_floor = jval($0, "floor")
            }
        }
        if (ev == "agent_stall") {
            sv = jstr($0, "verdict"); if (sv == "") sv = "unknown"
            if (!(sv in stall_by)) stall_names[++n_stall_names] = sv
            stall_by[sv]++; stall_total++
        }
        if (ev == "card_filed") {
            o = jstr($0, "origin"); if (o == "") o = "unspecified"
            filed_by[o]++
        }
        next
    }

    if (FILENAME == f_feedback) {
        pr = jnum($0, "pr"); normal = jstr($0, "normal")
        if (pr == "" || normal == "") next
        fb_key = ts SUBSEP pr SUBSEP normal
        if (fb_key in fb_seen) next
        fb_seen[fb_key] = 1
        fb_total++
        if (!(normal in fb_normal_total)) fb_classes++
        fb_normal_total[normal]++
        fb_pr_seen[normal, pr] = 1
        if (jbool($0, "repeat")) fb_repeat++
        next
    }
}

END {
    n_lead = 0
    for (c in seen) {
        if (pull_ep[c] > 0 && done_ep[c] > pull_ep[c]) {
            lead[c] = done_ep[c] - pull_ep[c]
            leads[++n_lead] = lead[c]
        }
        n_cards++
    }
    isort(leads, n_lead)

    if (mode == "csv") {
        print "card,lead_s,implement_s,review_s,merge_queued_s,rework_rounds,escalated,pr,tokens,cost_usd"
        for (c in seen) {
            if (card_filter != "" && c != card_filter) continue
            cost = ""
            printf "%s,%d,%d,%d,%d,%d,%d,%s,%d,%s\n", c, lead[c], \
                eff_impl(c), eff_review(c), residence[c ",merge_queued"], \
                eff_rounds(c), escalated[c] ? 1 : 0, (merged_pr[c] != "" ? merged_pr[c] : ""), tokens[c], cost
        }
        exit 0
    }

    printf "== value-stream report%s ==\n", (since != "" ? " (since " since ")" : "")
    printf "cards seen: %d   completed (pull->done): %d\n", n_cards, n_lead
    if (n_lead > 0)
        printf "lead time: median %s   p90 %s\n", fmt_dur(pctl(leads, n_lead, 50)), fmt_dur(pctl(leads, n_lead, 90))

    print ""
    print "per-card:"
    printf "  %-16s %8s %10s %8s %6s %4s %6s %9s\n", "CARD", "LEAD", "IMPLEMENT", "REVIEW", "ROUNDS", "ESC", "PR", "TOKENS"
    for (c in seen) {
        if (card_filter != "" && c != card_filter) continue
        printf "  %-16s %8s %10s %8s %6s %4s %6s %9d\n", c, \
            (lead[c] > 0 ? fmt_dur(lead[c]) : "-"), \
            (eff_impl(c) > 0 ? fmt_dur(eff_impl(c)) : "-"), \
            (eff_review(c) > 0 ? fmt_dur(eff_review(c)) : "-"), \
            (has_rounds_data(c) ? eff_rounds(c) "" : "-"), (escalated[c] ? "yes" : "-"), \
            (merged_pr[c] != "" ? merged_pr[c] : "-"), tokens[c]
    }

    print ""
    print "waste signals:"
    printf "  rework marks: %d   escalated cards: %d   conflicts: %d\n", _sum_rework(), _count_escal(), conflicts
    printf "  wait_on_user events: %d   api backpressure count: %d\n", waits, throttle_events
    if (rd_n + rr_n > 0)
        printf "  main-thread reads: %d refused or flagged (%d KB), %d by line range (%d KB)\n", rd_n, rd_kb, rr_n, rr_kb
    if (test_runs > 0)
        printf "  test runs: %d (pass rate %d%%)\n", test_runs, int(test_pass * 100 / test_runs)
    if (cov_runs > 0)
        printf "  coverage runs: %d (latest total %s%%, floor %s, delta %+.1f)\n", cov_runs, cov_total, cov_floor, (cov_total + 0) - (cov_floor + 0)
    if (spend_rows > 0)
        printf "  spawns logged: %d (rework %d)\n", spend_rows, spend_rework
    if (stall_total > 0) {
        isort(stall_names, n_stall_names)
        printf "  agent stalls: %d --", stall_total
        for (i = 1; i <= n_stall_names; i++) printf " %s=%d", stall_names[i], stall_by[stall_names[i]]
        print ""
    }
    if (catch_total > 0) {
        printf "  review catches: %d total --", catch_total
        for (k in catches) printf " %s=%d", k, catches[k]
        print ""
    }
    _n_filed = 0; for (k in filed_by) _n_filed++
    if (_n_filed > 0) {
        printf "  cards filed by origin:"
        for (k in filed_by) printf " %s=%d", k, filed_by[k]
        print ""
    }

    print ""
    if (have_pricing) {
        print "cost (tokens x vsm.pricing, per 1M):"
        total_cost = 0
        for (m in models_seen) {
            if (m in price_per_1m) {
                mc = model_tokens[m] * price_per_1m[m] / 1000000
                total_cost += mc
                printf "  %s: %d tokens -> $%.2f\n", m, model_tokens[m], mc
            } else {
                printf "  %s: %d tokens -> (no price configured)\n", m, model_tokens[m]
            }
        }
        printf "  total: $%.2f\n", total_cost
    } else {
        _tt = 0; for (m in model_tokens) _tt += model_tokens[m]
        printf "cost: %d tokens total (set vsm.pricing for dollars -- tokens-only report)\n", _tt
    }

    print ""
    if (fb_total == 0) {
        print "repeat-feedback: no records (.claude/.review-feedback.jsonl empty or missing)"
    } else {
        fb_rate = fb_repeat * 100.0 / fb_total
        printf "repeat-feedback:\n"
        printf "  total feedback records: %d   distinct classes: %d   repeats: %d   repeat rate: %.1f%%\n", \
            fb_total, fb_classes, fb_repeat, fb_rate
        n_recur = 0
        for (nm in fb_normal_total) {
            if (fb_normal_total[nm] > 1) { n_recur++; recur_name[n_recur] = nm; recur_count[n_recur] = fb_normal_total[nm] }
        }
        if (n_recur == 0) {
            print "  top recurring classes: (none)"
        } else {
            print "  top recurring classes:"
            top_n = (n_recur < 3) ? n_recur : 3
            for (i = 1; i <= top_n; i++) {
                best = 0
                for (j = 1; j <= n_recur; j++) {
                    if (recur_count[j] < 0) continue
                    if (best == 0 || recur_count[j] > recur_count[best] \
                        || (recur_count[j] == recur_count[best] && recur_name[j] < recur_name[best])) best = j
                }
                n_pr = 0
                for (k in fb_pr_seen) {
                    split(k, kp, SUBSEP)
                    if (kp[1] == recur_name[best]) pr_list[++n_pr] = kp[2] + 0
                }
                isort(pr_list, n_pr)
                prs_str = ""
                for (p = 1; p <= n_pr; p++) prs_str = prs_str (p > 1 ? ", " : "") pr_list[p]
                printf "    %s: %dx (PR %s)\n", recur_name[best], recur_count[best], prs_str
                recur_count[best] = -1
            }
        }
    }
}

# A stage time is the vsm phase residence when one exists, else the card's spend rows (outcome
# implement|review, duration_ms summed, rounded up to whole seconds); 0 means no data from either.
function ms2s(ms) { return (ms > 0) ? int((ms + 999) / 1000) : 0 }
function eff_impl(c) { return (residence[c ",implement"] > 0) ? residence[c ",implement"] : ms2s(sp_impl_ms[c]) }
function eff_review(c) { return (residence[c ",review_start"] > 0) ? residence[c ",review_start"] : ms2s(sp_rev_ms[c]) }
function eff_rounds(c) { return (rework[c] > 0) ? rework[c] : sp_rounds[c] + 0 }
function has_rounds_data(c) { return (rework[c] > 0 || sp_rows[c] > 0 || residence[c ",implement"] > 0 || residence[c ",review_start"] > 0) }
function _sum_rework(   c, s) { for (c in rework) s += rework[c]; return s }
function _count_escal(   c, s) { for (c in escalated) s += escalated[c] ? 1 : 0; return s }
