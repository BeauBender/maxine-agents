#!/bin/bash
# tests/check-doc-code-consistency.sh -- marketplace-readiness. Keeps command
# docs honest against the code + spec they describe, catching three precise
# drift classes this review found shipped ((b) and (c) below, then (d) -- the
# escalation contract between orchestrate.md/swarm-pull.md and escalate-card.sh
# + model-telemetry.sh, LOOP47 -- documented at its pass near the end):
#
#   (b) an unqualified in-repo doc PATH (`docs/foo.md`) inside a command doc.
#       Once installed, the plugin lives in a cache dir and the session CWD is
#       the *consumer's* repo, so a bare `docs/...md` resolves to nothing (or
#       the wrong file). A reference is valid only if it is
#       `${CLAUDE_PLUGIN_ROOT}`-qualified AND the target actually ships;
#       external references must be named in prose, not written as a path a
#       model will try to open. (check-command-refs.sh separately proves that
#       every ${CLAUDE_PLUGIN_ROOT}/... target exists.)
#
#   (c) a `devloop_config <key>` read whose key is undocumented in
#       docs/config-spec.md (the spec's own "undocumented config is a bug"
#       rule).
#
# (c) is mined in THREE deliberately-distinct passes (LOOP63/AR-17 -- the
# guard blind spot that let a whole family of keys ship unguarded):
#
#   1. CALL SITES. Comment lines (`^[[:space:]]*#`) are dropped in full
#      FIRST (LOOP28's lesson: prose that merely CONTAINS the literal
#      string "devloop_config" is not a call site -- that is exactly how
#      `keys` used to be mined out of required-keys.txt's own header
#      sentence, "devloop_config keys this plugin's scripts call"), and
#      only then are FULLY-LITERAL keys taken. Before AR-17 the pattern
#      allowed no quotes at all, so every `devloop_config "some.key"` was
#      invisible: `cadence.lockStaleMinutes` was read in code and its
#      config-spec.md row could have been deleted with the suite still
#      green. The quoted branches REQUIRE the closing quote on the same
#      match, so an INTERPOLATED key (`devloop_config "cadence.$1.$2"`)
#      does not degrade into a truncated literal (`cadence`, which
#      resolves as an object and passes vacuously -- the second half of
#      the same blind spot); it matches nothing here and is handled by
#      pass 3 instead.
#
#   2. REGISTRATIONS -- the opposite pass, mined FROM comments. A key a
#      miner cannot statically resolve is declared next to the read with
#
#          # devloop-config-key: <key> [<key> ...]
#
#      (one or more space-separated dotted keys; repeat the line as often
#      as you like). Registered keys are then treated exactly as if they
#      were literal call sites. The two passes must not be collapsed: pass
#      1 is comment-BLIND on purpose, pass 2 is comment-ONLY on purpose.
#
#   3. FAIL-CLOSED on unresolvable reads. A file containing a read whose
#      key argument is or interpolates a variable -- `devloop_config
#      "$key"`, a knob wrapper's `devloop_config "$1" "$2"`,
#      `devloop_config "cadence.$1.$2"` -- and carrying NO registration
#      line is itself a FAILURE. Without this the convention would be
#      advisory, and the next dynamic read added anywhere under plugins/
#      would silently reopen the hole this card closed.
#
# A documented-flag-vs-script check was prototyped and dropped: this codebase
# mixes script-backed commands with prompt-driven ones (whose flags are
# model-facing, never parsed by a script) and command prose is full of git/gh
# flags in examples, so a flag-existence check is inherently false-positive
# prone. The --strict-dedup class it would target is instead prevented by
# rewording + review.
#
# bash-3.2-safe, dependency-free (grep/sed only). Auto-discovered by run-all.
set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
. "$script_dir/lib/hermetic-git.sh"
spec="$repo_root/plugins/maxine-agents/docs/config-spec.md"

fail=0

# (b) unqualified in-repo doc paths in command docs
docs=$(find "$repo_root/plugins" -type f -path '*/commands/*.md' 2>/dev/null | LC_ALL=C sort)
for doc in $docs; do
    [ -f "$doc" ] || continue
    rel="${doc#$repo_root/}"
    line_no=0
    while IFS= read -r line; do
        line_no=$((line_no + 1))
        # strip the qualified forms first so a legitimate
        # ${CLAUDE_PLUGIN_ROOT}/docs/...md never trips the bare-path match.
        stripped=$(printf '%s' "$line" | sed 's#${CLAUDE_PLUGIN_ROOT}/docs/[A-Za-z0-9_/.-]*##g')
        if printf '%s' "$stripped" | grep -Eq '(^|[^A-Za-z0-9_/.])docs/[A-Za-z0-9_/-]+\.md'; then
            fail=$((fail + 1))
            echo "FAIL - $rel:$line_no unqualified in-repo doc path 'docs/...md' -- qualify with \${CLAUDE_PLUGIN_ROOT}/ and ship it, or name it in prose" >&2
        fi
    done < "$doc"
done

# (c) devloop_config keys read in code must be documented in config-spec.md
_dcc_sq="'"
_dcc_keypat='[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*'
# pass 1 pattern: a literal key, bare or inside matching quotes.
_dcc_call_re='devloop_config[[:space:]]+("'"$_dcc_keypat"'"|'"$_dcc_sq$_dcc_keypat$_dcc_sq"'|'"$_dcc_keypat"')'
# pass 3 pattern: the key argument is, or interpolates, a variable.
_dcc_dyn_re='devloop_config[[:space:]]+("[^"]*\$|\$)'
# pass 2 extractor: the registration-comment convention.
_dcc_reg_sed='s/^[[:space:]]*#[[:space:]]*devloop-config-key:[[:space:]]*//p'

# _dcc_files -- every file shipped under plugins/, one per line. Not
# narrowed to *.sh on purpose: command docs carry executable bash blocks
# that call devloop_config for real (e.g. plan.md's
# `repo="${KANBAN_ISSUES_REPO:-$(devloop_config kanban.repo)}"`), and those
# are call sites a model will run.
# The config reference is left out: it documents keys (and is what _dcc_documented
# reads), its prose quotes devloop_config calls, and it is not a call site.
_dcc_files() {
    find "$repo_root/plugins" -type f -not -path '*/node_modules/*' \
        -not -path "$repo_root/plugins/maxine-agents/docs/config-spec.md" 2>/dev/null | LC_ALL=C sort
}

# _dcc_documented <key> -- rc 0 iff docs/config-spec.md documents <key>.
# Literal substring first. Then the spec's own ROW-SHORTHAND convention: a
# row may spell one sibling in full and abbreviate the rest to their leaf,
#
#   | `cadence.groom.merges` / `.maxAgeHours` / `.loc` | number | ... |
#
# so `cadence.groom.maxAgeHours` IS documented by that row even though the
# full dotted string never appears anywhere in the file. Accept when a
# single line carries both a FULLY-SPELLED sibling under the same parent
# (`cadence.groom.<leaf>`, backtick-delimited on both ends) and the bare
# leaf `.maxAgeHours` in backticks -- deleting the row (the drift this
# check exists to catch) removes both halves at once, so the shorthand
# path cannot mask it.
#
# The sibling must be a real leaf, NOT a glob: those same rows carry the
# prose "Same durable-marker mechanics as `cadence.groom.*`", and a looser
# prefix match accepted that sentence as documentation -- with the groom
# row deleted, `cadence.groom.maxAgeHours` and `.loc` both still "resolved"
# off the archReview/harvest rows. Requiring `<parent>.<word>` closed by a
# backtick is what keeps the fallback honest.
_dcc_documented() {
    local key="$1" parent leaf esc
    grep -qF "$key" "$spec" && return 0
    case "$key" in *.*) ;; *) return 1 ;; esac
    leaf="${key##*.}"
    parent="${key%.*}"
    esc=$(printf '%s' "$parent" | sed 's/\./\\./g')
    grep -E "\`$esc\.[A-Za-z_][A-Za-z0-9_]*\`" "$spec" 2>/dev/null \
        | grep -qF "\`.$leaf\`" && return 0
    return 1
}

if [ -f "$spec" ]; then
    # pass 3 first, so an unregistered dynamic read is reported as the
    # convention violation it is rather than as a silent absence of keys.
    # Narrow with a filename-preserving grep, then re-test each candidate
    # comment-stripped (a header comment quoting the shape is not a read).
    dyn_candidates=$(_dcc_files | tr '\n' '\0' | xargs -0 grep -lE "$_dcc_dyn_re" 2>/dev/null | LC_ALL=C sort -u)
    for f in $dyn_candidates; do
        [ -f "$f" ] || continue
        grep -v '^[[:space:]]*#' "$f" 2>/dev/null | grep -Eq "$_dcc_dyn_re" || continue
        if sed -n "$_dcc_reg_sed" "$f" 2>/dev/null | grep -Eq "$_dcc_keypat"; then
            continue
        fi
        fail=$((fail + 1))
        echo "FAIL - ${f#$repo_root/} reads devloop_config with a non-literal key and registers nothing -- add '# devloop-config-key: <key> ...' naming the concrete keys it can resolve to (fail-closed: an unregistered dynamic read is invisible to every config miner)" >&2
    done

    keys=$(
        _dcc_files | tr '\n' '\0' | xargs -0 grep -hv '^[[:space:]]*#' 2>/dev/null \
            | grep -Eo "$_dcc_call_re" | sed -E 's/^devloop_config[[:space:]]+//' | tr -d "\"'"
        _dcc_files | tr '\n' '\0' | xargs -0 sed -n "$_dcc_reg_sed" 2>/dev/null | tr ' \t' '\n\n'
    )
    keys=$(printf '%s\n' "$keys" | grep -Ex "$_dcc_keypat" | LC_ALL=C sort -u)

    mined=0
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        mined=$((mined + 1))
        if _dcc_documented "$key"; then
            :
        else
            fail=$((fail + 1))
            echo "FAIL - config key '$key' is read in code (devloop_config) but not documented in docs/config-spec.md" >&2
        fi
    done <<EOF
$keys
EOF

    # A silently-broken miner (a regex that stops matching after a
    # refactor) must not read as "0 undocumented keys -- pass". 40 is a
    # safe floor well under the ~67 keys plugins/ resolves today.
    if [ "$mined" -lt 40 ]; then
        fail=$((fail + 1))
        echo "FAIL - the devloop_config miner found only $mined key(s) -- expected >= 40; the miner itself is probably broken" >&2
    fi
else
    # a missing spec would skip the whole key check (c): that is a failure, never a pass
    fail=$((fail + 1))
    echo "FAIL - the config spec is missing: $spec" >&2
fi

# (d) the escalation contract: command docs vs. escalate-card.sh +
# model-telemetry.sh (LOOP47 / MR-15, deferred from the 2026-07-19 review).
#
# Since LOOP58 escalate-card.sh stages the pickup card itself (kanban.sh
# stage, under the effective backend) and prints the staged card's path
# (files) or id (issues/refs). The docs once described the older flow --
# escalate-card.sh writes a file, the caller stages it -- and the scripts
# stopped agreeing with the flagship command's own walk-through with no
# check noticing. This pass pins the four seams a user following the doc
# literally would hit:
#
#   1. every `escalate-card.sh` INVOCATION in a command doc (or SKILL.md --
#      the doc universe of this pass only) passes a positional-arg count
#      inside the range escalate-card.sh's own `usage:` line declares
#      (`<req>` tokens .. plus `[opt]` tokens that are not `--flags`), and
#      only flags that usage line names (whole `--name` tokens: `--sourc`
#      and `--s` are not `--source`; a `=value` is not checked);
#   2. every `model-telemetry.sh escalation` invocation does the same
#      against model-telemetry.sh's header usage line for that subcommand
#      (positional arity AND flags -- that usage declares no flags);
#   3. orchestrate.md carries the stage-once statement ("stages the pickup
#      card ... itself" + "NOT stage ... second time") AND escalate-card.sh
#      really has a `kanban.sh stage` call outside comment lines -- both
#      must hold, so the doc can never claim what the script stopped
#      doing; no doc may tell the caller to stage after, before or around
#      escalate-card.sh ("escalate-card.sh + stage", "kanban.sh stage
#      $(escalate-card.sh ...)", and the MR-15 shape "capture the output,
#      then stage it": `c=$(escalate-card.sh ...) && kanban.sh stage "$c"`);
#   4. orchestrate.md's statement of what escalate-card.sh prints (path for
#      files, id for issues/refs) matches the words in the script's header.
#
# An INVOCATION is a doc line naming the script (not just as a backticked
# bare name) followed by arguments: `"${CLAUDE_PLUGIN_ROOT}/scripts/x.sh"
# <ID> "<quoted placeholder counts as one arg>" ...`. SUPPORTED shape:
# quoted or unquoted simple arguments and `--flag[=value]`, on ONE doc line.
# The argument list ends at a backtick or a shell control token (`;` `|`
# `&` `)` `#`). NOT parsed: a `$(...)` argument carrying its own flags, `\`
# line continuations, redirects. The pass is fail-closed: an unparsable
# usage line, or zero invocations across every doc, is itself a FAILURE,
# and a built-in self-test plants each drift into a scratch copy and
# requires the pass to trip on it.

# _dcc_esc_flat <file> -- the file as one whitespace-normalized line, so a
# statement wrapped across doc lines still matches one regex.
_dcc_esc_flat() {
    tr '\n\t' '  ' < "$1" | tr -s ' '
}

# _dcc_usage_rest <file> <anchor-ERE> -- the argument list of the first line
# matching <anchor>, cut at a closing double quote (the `echo "usage: ..."
# >&2` form). Empty output = no such usage line.
_dcc_usage_rest() {
    ANCHOR="$2" awk '
        match($0, ENVIRON["ANCHOR"]) {
            rest = substr($0, RSTART + RLENGTH)
            q = index(rest, "\""); if (q) rest = substr(rest, 1, q - 1)
            print rest; exit
        }' "$1"
}

# _dcc_usage_arity -- stdin: a usage argument list; stdout: "<min> <max>"
# positional arity. `<x>` tokens before the first `[` are required; each
# `[x]` is one optional positional unless it is a `[--flag]`.
_dcc_usage_arity() {
    awk '{
        n = split($0, t, /[[:space:]]+/); req = 0; opt = 0; seen = 0
        for (i = 1; i <= n; i++) {
            w = t[i]; if (w == "") continue
            c = substr(w, 1, 1)
            if (c == "<") { if (!seen) req++ }
            else if (c == "[") { seen = 1; if (substr(w, 1, 3) != "[--") opt++ }
        }
        print req, req + opt
    }'
}

# _dcc_flag_declared <usage-rest> <--name> -- rc 0 iff <--name> is a WHOLE
# flag token of the usage line (`[`, `]` and `|` read as separators, so
# `[--source=files|issues|refs]` declares `--source`; `--sourc`, `--s` and a
# bare `--` do not match by prefix).
_dcc_flag_declared() {
    case " $(printf '%s' "$1" | sed 's/[][|]/ /g') " in
        *" $2 "*|*" $2="*) return 0 ;;
    esac
    return 1
}

# _dcc_check_flags <doc> <line> <script-name> <usage-rest> <flags> -- one
# FAIL line per flag the usage line does not declare. Globbing is off while
# the flag list is word-split, so a `--*` flag name stays a literal.
_dcc_check_flags() {
    local rel="$1" line_no="$2" label="$3" usage="$4" flags="$5" f
    set -f
    for f in $flags; do
        _dcc_flag_declared "$usage" "$f" \
            || echo "FAIL - $rel:$line_no $label invocation passes flag '$f' that its usage line does not declare"
    done
    set +f
}

# _dcc_doc_calls <doc> <anchor-ERE> -- one "<line> <nargs> [<--flag> ...]"
# row (flag NAMES only, any `=value` stripped) per invocation of <anchor> in
# <doc>. The anchor must end right after
# the script (or subcommand) name; a following backtick, or a name char,
# means a bare-name prose mention and is skipped.
_dcc_doc_calls() {
    ANCHOR="$2" awk '
        function tokenize(s,    len, i, c, tok, j, e, stop) {
            nargs = 0; flags = ""; len = length(s); i = 1; stop = 0
            while (i <= len) {
                c = substr(s, i, 1)
                if (c == " " || c == "\t") { i++; continue }
                tok = ""
                while (i <= len) {
                    c = substr(s, i, 1)
                    if (c == "\"") {
                        j = index(substr(s, i + 1), "\"")
                        if (j == 0) { tok = tok substr(s, i); i = len + 1; break }
                        tok = tok substr(s, i, j + 1); i += j + 1; continue
                    }
                    if (c == " " || c == "\t") break
                    # an unquoted shell control char ends the command, even
                    # when glued to the last argument: `"<why>")` / `"<why>";`
                    if (c == ";" || c == "|" || c == "&" || c == ")") { stop = 1; break }
                    tok = tok c; i++
                }
                if (tok != "") {
                    if (substr(tok, 1, 1) == "#") break
                    if (substr(tok, 1, 2) == "--") {
                        e = index(tok, "="); if (e) tok = substr(tok, 1, e - 1)
                        flags = flags " " tok
                    } else nargs++
                }
                if (stop) break
            }
        }
        match($0, ENVIRON["ANCHOR"]) {
            rest = substr($0, RSTART + RLENGTH)
            c = substr(rest, 1, 1)
            if (c == "`" || c ~ /[A-Za-z0-9_.-]/) next
            b = index(rest, "`"); if (b) rest = substr(rest, 1, b - 1)
            tokenize(rest)
            print NR, nargs flags
        }' "$1"
}

# _dcc_escalation_pass <escalate-card.sh> <model-telemetry.sh> <orchestrate.md> <command-doc>...
# Prints one "FAIL - <doc>:<line> <reason>" line per drift on stdout; no
# output = the escalation contract holds.
_dcc_escalation_pass() {
    local ec="$1" mt="$2" orch="$3" doc rel line_no nargs flags f
    local u_ec u_mt ec_lo ec_hi mt_lo mt_hi n_ec=0 n_mt=0 calls flat
    shift 3
    u_ec=$(_dcc_usage_rest "$ec" 'usage: escalate-card\.sh[[:space:]]+')
    u_mt=$(_dcc_usage_rest "$mt" 'scripts/model-telemetry\.sh[[:space:]]+escalation[[:space:]]+')
    [ -n "$u_ec" ] || echo "FAIL - ${ec#$repo_root/}: no 'usage: escalate-card.sh ...' line found -- the escalation pass cannot read the declared arity"
    [ -n "$u_mt" ] || echo "FAIL - ${mt#$repo_root/}: no 'scripts/model-telemetry.sh escalation ...' usage line found -- the escalation pass cannot read the declared arity"
    read -r ec_lo ec_hi <<EOF
$(printf '%s\n' "$u_ec" | _dcc_usage_arity)
EOF
    read -r mt_lo mt_hi <<EOF
$(printf '%s\n' "$u_mt" | _dcc_usage_arity)
EOF
    for doc in "$@"; do
        [ -f "$doc" ] || continue
        rel="${doc#$repo_root/}"
        if [ -n "$u_ec" ]; then
            calls=$(_dcc_doc_calls "$doc" '(^|[^A-Za-z0-9_-])escalate-card\.sh"?')
            while read -r line_no nargs flags; do
                [ -n "$line_no" ] || continue
                n_ec=$((n_ec + 1))
                if [ "$nargs" -lt "$ec_lo" ] || [ "$nargs" -gt "$ec_hi" ]; then
                    echo "FAIL - $rel:$line_no escalate-card.sh invocation passes $nargs positional arg(s), but its usage line declares $ec_lo..$ec_hi (usage: $u_ec)"
                fi
                _dcc_check_flags "$rel" "$line_no" escalate-card.sh "$u_ec" "$flags"
            done <<EOF
$calls
EOF
        fi
        if [ -n "$u_mt" ]; then
            calls=$(_dcc_doc_calls "$doc" '(^|[^A-Za-z0-9_-])model-telemetry\.sh"?[[:space:]]+escalation')
            while read -r line_no nargs flags; do
                [ -n "$line_no" ] || continue
                n_mt=$((n_mt + 1))
                if [ "$nargs" -lt "$mt_lo" ] || [ "$nargs" -gt "$mt_hi" ]; then
                    echo "FAIL - $rel:$line_no model-telemetry.sh escalation invocation passes $nargs positional arg(s), but its usage line declares $mt_lo..$mt_hi (usage: $u_mt)"
                fi
                _dcc_check_flags "$rel" "$line_no" "model-telemetry.sh escalation" "$u_mt" "$flags"
            done <<EOF
$calls
EOF
        fi
        # (3b) no doc may route the caller into staging again. Three shapes:
        #   - "escalate-card.sh + stage" / "then stage" (operator right after);
        #   - `kanban.sh stage "$(escalate-card.sh ...)"` (stage first);
        #   - MR-15's "capture the output, then stage it": the invocation
        #     closes (`)`, `;`, `&&`, `|`) and a `kanban.sh stage` follows in
        #     the same backtick-free run (a `./scripts/` prefix included).
        if _dcc_esc_flat "$doc" | grep -Eq 'escalate-card\.sh[`"]*[[:space:]]*(\+|then|and|&&|;|[|])[[:space:]]*`*(kanban\.sh[`"]*[[:space:]]+)?stage([[:space:]]|`|$)|kanban\.sh"?[[:space:]]+stage([^.`]|\./)*escalate-card|escalate-card\.sh"?[^`]*(\)|;|&&|[|])[^`]*kanban\.sh"?[[:space:]]+stage'; then
            echo "FAIL - $rel double-stage: escalate-card.sh already stages the pickup card (kanban.sh stage) -- the doc must not tell the caller to stage it again"
        fi
    done
    [ "$n_ec" -ge 1 ] || echo "FAIL - no command doc invokes escalate-card.sh with arguments -- the arity pass would be vacuous"
    [ "$n_mt" -ge 1 ] || echo "FAIL - no command doc invokes 'model-telemetry.sh escalation' with arguments -- the arity pass would be vacuous"

    # (3) stage-once: the doc statement AND the script's real stage call.
    flat=$(_dcc_esc_flat "$orch")
    printf '%s' "$flat" | grep -Eq 'escalate-card\.sh`? stages the pickup card[^.]*itself' \
        && printf '%s' "$flat" | grep -Eq 'NOT stage[^.]*second time' \
        || echo "FAIL - ${orch#$repo_root/}: the stage-once statement is missing (escalate-card.sh 'stages the pickup card ... itself' + 'Do NOT stage its output a second time')"
    # The real call shape is `"$_ec_dir/kanban.sh" stage "$scratch" backlog ...`:
    # a quoted $var/kanban.sh path, `stage`, then a $variable card path.
    # Trailing comments are stripped first, so a `die "see kanban.sh stage"`
    # string or a `# kanban.sh stage ...` tail cannot satisfy it.
    sed 's/[[:space:]]#.*$//' "$ec" 2>/dev/null | grep -v '^[[:space:]]*#' \
        | grep -Eq '"\$[A-Za-z_][A-Za-z0-9_]*/kanban\.sh"[[:space:]]+stage[[:space:]]+"?\$' \
        || echo "FAIL - ${ec#$repo_root/} makes no kanban.sh stage call (comment lines excluded), yet the docs say it stages the pickup card itself"

    # (4) the printed-output contract, doc words pinned to the script header.
    if grep -Eq "^#[[:space:]]+--source=files[[:space:]]+the staged card's file path" "$ec" 2>/dev/null \
        && grep -Eq "^#[[:space:]]+--source=issues[|]refs[[:space:]]+the staged card's id" "$ec" 2>/dev/null; then
        printf '%s' "$flat" | grep -Eq "prints the staged card's (file )?path \(files\) or id \(issues/refs\)" \
            || echo "FAIL - ${orch#$repo_root/}: the doc's output contract no longer matches the escalate-card.sh header (files -> the staged card's file path; issues|refs -> the staged card's id)"
    else
        echo "FAIL - ${ec#$repo_root/}: header output contract changed (expected '--source=files  the staged card's file path' and '--source=issues|refs  the staged card's id') -- update the escalation pass and orchestrate.md together"
    fi
}

# Self-test: every drift above is planted into a scratch copy and must trip
# the pass; the unmodified copy must stay silent. (Fixtures are copies of the
# REAL files, so a rewording of the real prose/usage surfaces here too.)
_dcc_esc_selftest() {
    local t="$1" ec mt orch n=0 d
    ec="$repo_root/plugins/maxine-agents/scripts/escalate-card.sh"
    mt="$repo_root/plugins/maxine-agents/scripts/model-telemetry.sh"
    orch="$repo_root/plugins/maxine-agents/commands/orchestrate.md"
    # _dcc_case <label> <want-fragment|""> <which: ec|mt|orch|append|skill> <sed-or-text>
    # (append = add a line to the orchestrate.md copy; skill = write a
    # SKILL.md fixture holding just that line, scanned as a further doc)
    _dcc_case() {
        local label="$1" want="$2" which="$3" arg="$4" out
        n=$((n + 1)); d="$t/c$n"; mkdir -p "$d"
        cp "$ec" "$d/escalate-card.sh"; cp "$mt" "$d/model-telemetry.sh"; cp "$orch" "$d/orchestrate.md"
        case "$which" in
            ec)   sed "$arg" "$ec" > "$d/escalate-card.sh" ;;
            mt)   sed "$arg" "$mt" > "$d/model-telemetry.sh" ;;
            orch) sed "$arg" "$orch" > "$d/orchestrate.md" ;;
            append) printf '%s\n' "$arg" >> "$d/orchestrate.md" ;;
            skill)  printf '%s\n' "$arg" > "$d/SKILL.md" ;;
        esac
        out=$(_dcc_escalation_pass "$d/escalate-card.sh" "$d/model-telemetry.sh" "$d/orchestrate.md" "$d/orchestrate.md" "$d/SKILL.md")
        if [ -z "$want" ]; then
            [ -z "$out" ] || echo "FAIL - selftest: the clean control tripped the escalation pass: $out"
        elif ! printf '%s\n' "$out" | grep -qF -- "$want"; then
            echo "FAIL - selftest: planted drift '$label' did not trip the escalation pass (wanted '$want')"
        fi
    }
    _dcc_case 'clean control' '' orch 's/zzz-no-match-zzz//'
    _dcc_case 'escalate-card 2 args' 'escalate-card.sh invocation passes 2 positional' orch 's/\(escalate-card\.sh" <ID> "<wip-branch>"\) "<why[^"]*"/\1/'
    _dcc_case 'escalate-card 5 args' 'escalate-card.sh invocation passes 5 positional' orch 's/\(escalate-card\.sh" <ID> "<wip-branch>" "<why[^"]*"\)/\1 "<csv>" extra/'
    _dcc_case 'escalate-card undeclared flag' "flag '--bogus'" orch 's/\(escalate-card\.sh" <ID>\)/\1 --bogus/'
    _dcc_case 'model-telemetry escalation 3 args' 'model-telemetry.sh escalation invocation passes 3 positional' orch 's/\(model-telemetry\.sh" escalation <ID> <TIER> "<wip-branch>"\) "<why>"/\1/'
    _dcc_case 'stage-once sentence dropped' 'stage-once statement is missing' orch 's/Do NOT stage its output a second time\.//'
    _dcc_case 'script stopped staging' 'makes no kanban.sh stage call' ec 's/kanban\.sh" stage/kanban.sh" move/'
    _dcc_case 'doc says escalate-card + stage' 'double-stage' append 'then `escalate-card.sh` + stage the card'
    _dcc_case 'doc output contract reworded' "doc's output contract" orch "s/prints the staged card/prints the board card/"
    _dcc_case 'script header output contract reworded' 'header output contract changed' ec "s/the staged card.s file path/the card/"
    # LOOP47 rework 1: the MR-15 capture-then-stage shape, with && / ; and a
    # bare ./scripts/ prefix.
    _dcc_case 'doc captures then stages (&&)' 'double-stage' append 'card=$("${CLAUDE_PLUGIN_ROOT}/scripts/escalate-card.sh" <ID> "<b>" "<why>") && "${CLAUDE_PLUGIN_ROOT}/scripts/kanban.sh" stage "$card" backlog'
    _dcc_case 'doc captures then stages (; ./scripts)' 'double-stage' append 'card=$(./scripts/escalate-card.sh <ID> "<b>" "<why>"); ./scripts/kanban.sh stage "$card" backlog'
    _dcc_case 'doc stages a captured ./scripts call' 'double-stage' append './scripts/kanban.sh stage "$(./scripts/escalate-card.sh <ID> "<b>" "<why>")" backlog'
    # flags: on BOTH invocations, whole tokens only, a valid --flag=value passes.
    _dcc_case 'model-telemetry undeclared flag' "flag '--bogus'" orch 's/\(model-telemetry\.sh" escalation <ID>\)/\1 --bogus/'
    _dcc_case 'escalate-card flag prefix --sourc' "flag '--sourc'" orch 's/\(escalate-card\.sh" <ID>\)/\1 --sourc/'
    _dcc_case 'escalate-card flag prefix --s' "flag '--s'" orch 's/\(escalate-card\.sh" <ID>\)/\1 --s/'
    _dcc_case 'escalate-card bare --' "flag '--'" orch 's/\(escalate-card\.sh" <ID>\)/\1 --/'
    _dcc_case 'escalate-card declared --source=issues passes' '' orch 's/\(escalate-card\.sh" <ID> "<wip-branch>" "<why[^"]*"\)/\1 --source=issues/'
    # the stage-call anchor: a string that merely says "kanban.sh stage" is not a call.
    _dcc_case 'stage call replaced by a string' 'makes no kanban.sh stage call' ec 's|"$_ec_dir/kanban\.sh" stage|echo "see kanban.sh stage"|'
    # a glued terminator (`"<why>")`, `"<why>";`) ends the argument list: a
    # capture with no stage after it counts 3 args and is clean.
    _dcc_case 'capture without a stage is clean' '' skill 'card=$("${CLAUDE_PLUGIN_ROOT}/scripts/escalate-card.sh" <ID> "<b>" "<why>"); echo "$card"'
    # SKILL.md is part of this pass's doc universe.
    _dcc_case 'SKILL.md 2-arg call' 'SKILL.md:1 escalate-card.sh invocation passes 2 positional' skill '"${CLAUDE_PLUGIN_ROOT}/scripts/escalate-card.sh" <ID> "<b>"'
}

_dcc_esc_tmp=$(mktemp -d "${TMPDIR:-/tmp}/devloop-doc-code-consistency.XXXXXX") || { echo "${0##*/}: mktemp failed" >&2; exit 1; }
if [ -z "$_dcc_esc_tmp" ] || [ ! -d "$_dcc_esc_tmp" ]; then
    echo "FAIL - mktemp -d failed; the escalation self-test needs a scratch dir" >&2
    exit 1
fi
trap 'rm -rf "${_dcc_esc_tmp:?}"' EXIT
# The doc universe of THIS pass only: command docs plus skills' SKILL.md.
_dcc_esc_docs=$(find "$repo_root/plugins" -type f \( -path '*/commands/*.md' -o -path '*/skills/*/SKILL.md' \) 2>/dev/null | LC_ALL=C sort)
_dcc_esc_out=$(
    _dcc_escalation_pass \
        "$repo_root/plugins/maxine-agents/scripts/escalate-card.sh" \
        "$repo_root/plugins/maxine-agents/scripts/model-telemetry.sh" \
        "$repo_root/plugins/maxine-agents/commands/orchestrate.md" \
        $_dcc_esc_docs
    _dcc_esc_selftest "$_dcc_esc_tmp"
)
if [ -n "$_dcc_esc_out" ]; then
    printf '%s\n' "$_dcc_esc_out" >&2
    fail=$((fail + $(printf '%s\n' "$_dcc_esc_out" | wc -l)))
fi

if [ "$fail" -eq 0 ]; then
    echo "check-doc-code-consistency: ok"
    exit 0
fi
echo "check-doc-code-consistency: $fail problem(s) FAILED" >&2
exit 1
