#!/bin/bash
# tests/check-access-apply.sh -- selftest for plugins/maxine-agents/scripts/access-apply.sh (LOOP118).
#
# Also the selftest of plugins/maxine-agents/lib/access.sh (devloop_access_lock_now, through --sweep;
# devloop_access_lock on create is covered in tests/check-kanban-issues-lib.sh).
#
# A PATH-stubbed gh answers the interaction-limits, issue-list and lock endpoints from files under
# $st and logs every call. Cases: the default "off" makes no gh call; no limit set, a different
# limit, or one inside the renew window is (re)set with expiry=six_months and reported; one far
# from expiry is left alone (no write); a private repository is reported, not warned; a token
# without permission warns once and exits 0 (read or write); --sweep locks exactly the unlocked
# conversations; status reports coverage. Mutation probes: a copy of the script with one condition
# broken must fail the case that pins it.
#
# bash-3.2-safe: no associative arrays, no mapfile, no process substitution, no ${var^^}.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
plugin_root="$repo_root/plugins/maxine-agents"
. "$script_dir/lib/fixture-repo.sh"
. "$script_dir/lib/hermetic-git.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-access-apply.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
tmp=$(cd "${tmp:?}" && pwd -P) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT

fail=0
report() {
    if [ "$2" -eq 0 ]; then
        echo "ok - $1"
    else
        fail=$((fail + 1))
        echo "FAIL - $1" >&2
    fi
}
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

st="$tmp/st"; bin="$tmp/bin"; mkdir -p "$st" "$bin"
cat > "$bin/gh" <<'GH'
#!/bin/bash
st="$ACCESS_STUB"
printf '%s\n' "$*" >> "$st/calls"
method=GET; path=""; limit=""
while [ $# -gt 0 ]; do
    case "$1" in
        api) shift ;;
        -X) method="$2"; shift 2 ;;
        -f) case "$2" in limit=*) limit="${2#limit=}" ;; esac; shift 2 ;;
        --paginate) echo "stub gh: HTTP 403 Numeric-ID repository paths are not supported through this proxy" >&2; exit 1 ;;
        --jq|--silent) [ "$1" = "--jq" ] && shift; shift ;;
        *) [ -z "$path" ] && path="$1"; shift ;;
    esac
done
case "$method $path" in
    "GET repos/"*"/interaction-limits")
        if [ -f "$st/private" ]; then
            echo '{"message":"Server Error","errors":"Interaction limits are not available for private repositories.","status":"405"}'
            echo "gh: Interaction limits are not available for private repositories. (Server Error)" >&2; exit 1
        fi
        [ -f "$st/deny-get" ] && { echo '{"message":"Must have admin rights to Repository.","status":"403"}'; echo "gh: Must have admin rights to Repository. (HTTP 403)" >&2; exit 1; }
        cat "$st/limit.json" 2>/dev/null || echo '{}'
        ;;
    "PUT repos/"*"/interaction-limits")
        [ -f "$st/deny-put" ] && { echo "gh: Must have admin rights to Repository. (HTTP 403)" >&2; exit 1; }
        printf '{"limit":"%s","origin":"repository","expires_at":"%s"}\n' "$limit" "$(cat "$st/new-expiry")" | tee "$st/limit.json"
        ;;
    "GET repos/"*"/issues?state=all&per_page=100&page="*)
        # LOOP214: REST pages only (the proxy refuses --paginate); the page's --jq output is "<count>" then one
        # "<number> <locked>" line per item, sliced from issues.txt 100 to a page. list-fail fails every page;
        # list-fail-2 only page 2; list-short drops the last line of every page (a truncated read)
        pg="${path##*page=}"
        [ -f "$st/list-fail" ] && { echo "gh: HTTP 502 (canned)" >&2; exit 1; }
        [ "$pg" = 2 ] && [ -f "$st/list-fail-2" ] && { echo "gh: HTTP 502 (canned page 2)" >&2; exit 1; }
        body=$(sed -n "$(( (pg - 1) * 100 + 1 )),$(( pg * 100 ))p" "$st/issues.txt")
        cnt=0; [ -z "$body" ] || cnt=$(printf '%s\n' "$body" | grep -c '')
        printf '%s\n' "$cnt"
        if [ -f "$st/list-short" ]; then [ -z "$body" ] || printf '%s\n' "$body" | sed '$d'; else [ -z "$body" ] || printf '%s\n' "$body"; fi
        ;;
    "GET repos/"*"/issues?state=all&per_page=100")
        echo "stub gh: an unpaged issues list (--paginate is refused by the cloud proxy)" >&2; exit 1 ;;
    "PUT repos/"*"/issues/"*"/lock")
        n="${path%/lock}"; n="${n##*/}"
        [ -f "$st/lock-fail-$n" ] && { echo "gh: HTTP 403 (canned)" >&2; exit 1; }
        echo "$n" >> "$st/locked"
        ;;
    *) echo "stub gh: unhandled $method $path" >&2; exit 1 ;;
esac
GH
chmod +x "$bin/gh"

work="$tmp/work"
make_fixture_repo "$work" '{"kanban":{"repo":"o/r"}}'
iso() { perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime(time + $ARGV[0] * 86400))' "$1"; }
FAR=$(iso 100); NEAR=$(iso 10); NEW=$(iso 182)
reset() { rm -rf "${st:?}"; mkdir -p "$st"; : > "$st/calls"; printf '%s' "$NEW" > "$st/new-expiry"; }
limit_json() { printf '{"limit":"%s","origin":"repository","expires_at":"%s"}\n' "$1" "$2" > "$st/limit.json"; }
AA="$plugin_root/scripts/access-apply.sh"
run() { # run <script> <args...> -- in the fixture, stub gh first; extra env via RUN_ENV
    local s="$1"; shift
    # shellcheck disable=SC2086 # RUN_ENV is a list of env assignments
    (cd "$work" && env PATH="$bin:$PATH" ACCESS_STUB="$st" LOOP_TELEMETRY_LOG="$tmp/telemetry.jsonl" ${RUN_ENV:-} /bin/bash "$s" "$@") 2>&1
}
puts() { grep -c '^api -X PUT repos/o/r/interaction-limits' "$st/calls" 2>/dev/null || true; }

# --- apply ---------------------------------------------------------------------------------------
reset
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && has "$out" "interaction limit off"; }
report "apply: default access.interactionLimit off -> no gh call (rc $rc; $out)" $?

RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only"
reset
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(puts)" -eq 1 ] && has "$out" "set collaborators_only for six months (no limit set); expires $NEW" \
    && grep -q 'expiry=six_months' "$st/calls"; }
report "apply: no limit set -> PUT collaborators_only, expiry=six_months, new expires_at reported ($out)" $?
grep -q '"event":"access_limit"' "$tmp/telemetry.jsonl" 2>/dev/null
report "apply: the renewal is emitted to loop telemetry (access_limit)" $?

reset; limit_json collaborators_only "$FAR"
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(puts)" -eq 0 ] && has "$out" "nothing to do"; }
report "apply: same limit, 100 days left -> no write (idempotent; $out)" $?

reset; limit_json collaborators_only "$NEAR"
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(puts)" -eq 1 ] && has "$out" "within 30 days"; }
report "apply: same limit, 10 days left -> renewed ($out)" $?

reset; limit_json collaborators_only "$FAR"
RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only MAXINE_AGENTS_ACCESS_INTERACTIONLIMITRENEWDAYS=120"
out=$(run "$AA")
[ "$(puts)" -eq 1 ]; report "apply: access.interactionLimitRenewDays=120 renews a limit with 100 days left ($out)" $?
RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only MAXINE_AGENTS_ACCESS_INTERACTIONLIMITRENEWDAYS=soon"
reset; limit_json collaborators_only "$FAR"
out=$(run "$AA")
[ "$(puts)" -eq 0 ]; report "apply: a non-number renewDays reads as 30: 100 days left, no write ($out)" $?
reset; limit_json collaborators_only "$NEAR"
out=$(run "$AA")
[ "$(puts)" -eq 1 ]; report "apply: a non-number renewDays reads as 30: 10 days left, renewed ($out)" $?
RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only"

reset; limit_json existing_users "$FAR"
out=$(run "$AA")
{ [ "$(puts)" -eq 1 ] && has "$out" "the limit is existing_users"; }
report "apply: a different limit -> re-set ($out)" $?

reset; limit_json collaborators_only "$(perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%S+02:00", gmtime(time + 100 * 86400))')"
out=$(run "$AA")
[ "$(puts)" -eq 0 ]; report "apply: an expires_at with a +02:00 offset is read, not treated as unreadable ($out)" $?

reset; : > "$st/private"
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(puts)" -eq 0 ] && has "$out" "not available for private repositories" && ! has "$out" "WARNING"; }
report "apply: a private repository is reported, not warned, no write ($out)" $?

reset; : > "$st/deny-get"
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(puts)" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c WARNING)" -eq 1 ] \
    && has "$out" "(HTTP 403)" && ! has "$out" '{"message"'; }
report "apply: a token that cannot read the limit -> one warning naming gh's error line, not the JSON body, exit 0 ($out)" $?

reset; : > "$st/deny-put"
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c WARNING)" -eq 1 ] && has "$out" "administration permission" \
    && ! has "$out" "invite" && ! has "$out" "add a collaborator"; }
report "apply: a token that cannot set the limit -> one warning, exit 0, no collaborator advice ($out)" $?

RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=everyone"
reset
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && has "$out" "is not off|existing_users"; }
report "apply: an unknown access.interactionLimit -> warning, no gh call ($out)" $?
RUN_ENV=""

# --- sweep and status ----------------------------------------------------------------------------
reset; printf '1 false\n2 true\n3 false\n' > "$st/issues.txt"
out=$(run "$AA" --sweep); rc=$?
{ [ "$rc" -eq 0 ] && [ "$(sort "$st/locked" | tr '\n' ' ')" = "1 3 " ] && has "$out" "locked 2, failed 0, 1 already locked"; }
r=$?; report "sweep: locks exactly the unlocked conversations (locked: $(tr '\n' ' ' < "$st/locked" 2>/dev/null); $out)" $r
reset; printf '1 false\n2 false\n' > "$st/issues.txt"; : > "$st/lock-fail-2"
out=$(run "$AA" --sweep); rc=$?
{ [ "$rc" -eq 1 ] && has "$out" "could not lock o/r#2" && has "$out" "locked 1, failed 1"; }
report "sweep: a failed lock is named and the sweep exits 1 (rc $rc; $out)" $?
# LOOP214: explicit per_page=100&page=N paging, never --paginate; 250 conversations = three pages
reset; i=1; while [ "$i" -le 250 ]; do echo "$i false"; i=$((i + 1)); done > "$st/issues.txt"
out=$(run "$AA" --sweep); rc=$?
{ [ "$rc" -eq 0 ] && has "$out" "swept 250 conversation(s): locked 250, failed 0" && [ "$(wc -l < "$st/locked" | tr -d ' ')" = 250 ]; }
report "sweep: 250 conversations are read in three explicit pages and all locked (rc $rc; $out)" $?
{ grep -q '^api repos/o/r/issues?state=all&per_page=100&page=1 ' "$st/calls" && grep -q '&page=3 ' "$st/calls" && ! grep -q -e '--paginate' "$st/calls" && ! grep -q '&page=4 ' "$st/calls"; }
report "sweep: pages 1-3 were asked for, no --paginate, no page 4" $?
reset; i=1; while [ "$i" -le 250 ]; do echo "$i false"; i=$((i + 1)); done > "$st/issues.txt"; : > "$st/list-fail-2"
out=$(run "$AA" --sweep); rc=$?
{ [ "$rc" -eq 1 ] && has "$out" "cannot list the issues" && [ ! -s "$st/locked" ]; }
report "sweep: a failing page 2 fails the whole read and locks nothing (rc $rc; $out)" $?
reset; printf '1 false\n2 false\n' > "$st/issues.txt"; : > "$st/list-short"
out=$(run "$AA" --sweep); rc=$?
{ [ "$rc" -eq 1 ] && has "$out" "cannot list the issues" && [ ! -s "$st/locked" ]; }
report "sweep: a truncated page is refused, nothing is locked (rc $rc; $out)" $?
reset; i=1; while [ "$i" -le 250 ]; do echo "$i false"; i=$((i + 1)); done > "$st/issues.txt"
RUN_ENV="AA_LOCKS_MAXPAGES=2"; out=$(run "$AA" --sweep); rc=$?; RUN_ENV=""
{ [ "$rc" -eq 1 ] && has "$out" "cannot list the issues" && [ ! -s "$st/locked" ]; }
report "sweep: the page cap fails the read instead of sweeping a part (rc $rc; $out)" $?

reset; limit_json collaborators_only "$FAR"; printf '1 true\n2 false\n3 true\n' > "$st/issues.txt"
out=$(run "$AA" status); rc=$?
{ [ "$rc" -eq 0 ] && has "$out" "o/r: interaction limit collaborators_only, expires $FAR; conversations locked 2/3"; }
report "status: limit, expiry and lock coverage on one line ($out)" $?

# --- doctor row ----------------------------------------------------------------------------------
dd="$plugin_root/scripts/devloop-doctor.sh"
reset
out=$(run "$dd");
has "$out" "-- access policy --"; r=$?
[ "$r" -ne 0 ]; report "doctor: no access-policy section while both knobs are off" $?
! grep -q interaction-limits "$st/calls"; report "doctor: ...and no interaction-limits call" $?
RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true"
reset; limit_json collaborators_only "$FAR"; printf '1 true\n2 false\n' > "$st/issues.txt"
out=$(run "$dd")
has "$out" "WARNING: access policy: o/r: interaction limit collaborators_only, expires $FAR; conversations locked 1/2 -- some conversations are unlocked"
report "doctor: an unlocked conversation under lockConversations -> warning naming --sweep" $?
reset; limit_json collaborators_only "$FAR"; printf '1 true\n2 true\n' > "$st/issues.txt"
out=$(run "$dd")
has "$out" "ok: access policy: o/r: interaction limit collaborators_only, expires $FAR; conversations locked 2/2"
report "doctor: limit in force and every conversation locked -> ok row" $?
reset; limit_json existing_users "$FAR"; printf '1 true\n' > "$st/issues.txt"
out=$(run "$dd")
has "$out" "WARNING: access policy:" && has "$out" "access.interactionLimit wants collaborators_only"
report "doctor: a different limit in force -> warning naming the wanted one" $?
reset; : > "$st/private"; printf '1 true\n' > "$st/issues.txt"
out=$(run "$dd")
has "$out" "ok: access policy:" && has "$out" "private repository" && ! has "$out" "WARNING: access policy"
report "doctor: a private repository (no interaction limits exist) is an ok row, not a warning" $?
RUN_ENV=""

# --- slug validation, lock <n>, doctor on a failed listing (LOOP118 security review) ----------------
RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only KANBAN_ISSUES_REPO=o/r/../../../orgs/EVIL"
reset
out=$(run "$AA"); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && has "$out" "is not an owner/name repo slug"; }
report "apply: a '..' repo slug is refused before any gh call ($out)" $?
RUN_ENV=""
reset
out=$(run "$AA" lock 7); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ]; }
report "lock <n>: default access.lockConversations=false -> no gh call (rc $rc)" $?
reset
out=$(run "$AA" lock ""); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && [ -z "$out" ]; }
report "lock <n>: with the default, even an empty number is a silent no-op ($out)" $?
RUN_ENV="MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true"
# the PR lives in origin, not in kanban.repo (o/r): a fork whose cards live upstream (#211)
git -C "$work" remote add origin https://github.com/fork-owner/proj.git
reset
out=$(run "$AA" lock 7); rc=$?
{ [ "$rc" -eq 0 ] && grep -qx 7 "$st/locked" 2>/dev/null && grep -q '^api -X PUT repos/fork-owner/proj/issues/7/lock' "$st/calls"; }
r=$?; report "lock <n>: with lockConversations=true the PR is locked in the origin repo, not kanban.repo (rc $rc; $(cat "$st/calls"))" $r
reset
out=$(run "$AA" lock 7 up-owner/proj); rc=$?
{ [ "$rc" -eq 0 ] && grep -q '^api -X PUT repos/up-owner/proj/issues/7/lock' "$st/calls"; }
r=$?; report "lock <n> <owner/repo>: the given repo wins (rc $rc; $(cat "$st/calls"))" $r
reset
out=$(run "$AA" lock 7 o/r/../../orgs/EVIL); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && has "$out" "is not an owner/name repo slug"; }
report "lock <n> <owner/repo>: a '..' slug argument is refused before any gh call ($out)" $?
git -C "$work" remote remove origin
reset
out=$(run "$AA" lock "7;x"); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && has "$out" "is not an issue or PR number"; }
report "lock <n>: a non-number is refused before any gh call ($out)" $?
reset
out=$(run "$AA" lock 7); rc=$?
{ [ "$rc" -eq 0 ] && [ ! -s "$st/calls" ] && has "$out" "cannot resolve the origin repo"; }
report "lock <n>: no origin remote and no repo given -> one warning, no gh call, never kanban.repo ($out)" $?
RUN_ENV="MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true"
reset; : > "$st/list-fail"
out=$(run "$dd")
has "$out" "WARNING: access policy:" && has "$out" "lock coverage could not be read"
report "doctor: a failed issue listing (?/?) is a warning, never ok" $?
RUN_ENV=""

# --- the PR prompts: each `lock` call follows the `gh pr view` that names its PR -------------------
# `gh pr view -R <slug>` with no PR or branch argument is refused ("argument required when using the
# --repo flag"), which left pr_number empty and the PR unlocked (LOOP118 review)
bad=""; n=0
# LOOP101 moved orchestrate's merge sequence into docs/orchestrate/ship.md, so the on-demand reference
# docs are prompts too: scanned with the command docs, same adjacency rule, same >= 3 floor (ship-card.md, pre-pr.md, docs/orchestrate/ship.md).
for f in "$plugin_root"/commands/*.md "$plugin_root"/docs/orchestrate/*.md; do
    [ -f "$f" ] || continue
    prev=""
    while IFS= read -r line; do
        case "$line" in *'access-apply.sh" lock '*)
            n=$((n + 1))
            case "$prev" in
                *'pr_number=$("${CLAUDE_PLUGIN_ROOT}/scripts/pr-read.sh" branch <origin-slug> "'*) case "$line" in *'lock "$pr_number" <origin-slug>'*) ;; *) bad="$bad $(basename "$f")" ;; esac ;;
                *) bad="$bad $(basename "$f")" ;;
            esac ;;
        esac
        prev="$line"
    done < "$f"
done
{ [ "$n" -ge 3 ] && [ -z "$bad" ]; }
r=$?; report "prompts (commands/*.md + docs/orchestrate/*.md): $n lock call(s), each right after a 'pr-read.sh branch <origin-slug> \"<branch>\"' (LOOP210: REST, not gh pr view) and passing <origin-slug> (bad:${bad:- none})" $r

# --- mutation probes: each broken condition fails its case ---------------------------------------
mut="$tmp/mut"
mutate() { # mutate <sed-expr> [file] -- a plugin copy with one broken condition (default: access-apply.sh)
    local f="${2:-scripts/access-apply.sh}"
    rm -rf "${mut:?}"; cp -R "$plugin_root" "$mut"
    sed -i.bak "$1" "$mut/$f" && rm -f "$mut/$f.bak"
    cmp -s "$plugin_root/$f" "$mut/$f" && echo "probe did not change $f: $1" >&2
}
RUN_ENV="MAXINE_AGENTS_ACCESS_INTERACTIONLIMIT=collaborators_only"
mutate 's/? "renew" : "keep"/? "keep" : "renew"/'
reset; limit_json collaborators_only "$FAR"; run "$mut/scripts/access-apply.sh" >/dev/null
[ "$(puts)" -ne 0 ]; report "probe: swapping renew/keep is caught by the far-expiry case (it writes)" $?
mutate 's/<= $d \* 86400/<= 0/'
reset; limit_json collaborators_only "$NEAR"; run "$mut/scripts/access-apply.sh" >/dev/null
[ "$(puts)" -eq 0 ]; report "probe: dropping the renew window is caught by the near-expiry case (it keeps)" $?
mutate 's/\*"not available for private repositories"\*) AA_RC=2/*"no such text"*) AA_RC=2/'
reset; : > "$st/private"; out=$(run "$mut/scripts/access-apply.sh")
has "$out" "WARNING"; report "probe: losing the private-repository match is caught (it warns)" $?
mutate 's/\[ "\$st" = "false" \] || continue/:/'
reset; printf '1 false\n2 true\n' > "$st/issues.txt"; run "$mut/scripts/access-apply.sh" --sweep >/dev/null
grep -qx 2 "$st/locked"; report "probe: locking already-locked conversations is caught (it re-locks #2)" $?
mutate 's/elif \[ "\$AA_LIMIT" != "\$limit" \]; then/elif false; then/'
reset; limit_json existing_users "$FAR"; run "$mut/scripts/access-apply.sh" >/dev/null
[ "$(puts)" -eq 0 ]; report "probe: ignoring a different limit is caught (it leaves existing_users)" $?
mutate 's/why="no limit set"/return 0/'
reset; run "$mut/scripts/access-apply.sh" >/dev/null
[ "$(puts)" -eq 0 ]; report "probe: skipping the write when no limit is set is caught (it writes nothing)" $?
mutate 's/warn "cannot read the interaction limit/: "cannot read the interaction limit/'
reset; : > "$st/deny-get"; out=$(run "$mut/scripts/access-apply.sh")
! has "$out" "WARNING"; report "probe: a silent permission failure is caught (no warning)" $?
RUN_ENV="MAXINE_AGENTS_ACCESS_LOCKCONVERSATIONS=true"
mutate 's#issues/$num/lock#issues/$num/nolock#' lib/access.sh
reset; run "$mut/scripts/access-apply.sh" lock 7 o/r >/dev/null
[ ! -s "$st/locked" ]; report "probe: a lock aimed at the wrong endpoint is caught (nothing locked)" $?
RUN_ENV=""

if [ "$fail" -gt 0 ]; then
    echo "check-access-apply: $fail check(s) FAILED" >&2
    exit 1
fi
echo "check-access-apply: ok"
