#!/bin/bash
# PreToolUse hook for `gh pr create` and a REST create (`gh api` POST to repos/<o>/<r>/pulls): the marker-plane
# reader half; the PostToolUse hooks stamp-tests-green.sh and stamp-coverage.sh are the writers. Blocks with
# exit 2 and the reason on stderr, else exits 0. On-switch: devloop_enabled, judged from the directory the
# command runs in -- a leading `cd` target, else the payload cwd, else the hook process's cwd -- never from
# where the hook process itself was started. Config-gated legs: plugin-version (when minPluginVersion is
# set), tests-green and review-clean (gate.prRequires), lint (gate.lint, optional), coverage
# (gate.coverage.*). The legs and the doc-only grace are described right after `set` below, then which
# commands reach the gate and the spellings that still never do (fail closed by design).
# Selftest: tests/check-marker-plane.sh, tests/check-prepr-fastpaths.sh, tests/check-hook-fail-closed.sh.
set -uo pipefail

# Legs (each config-gated; each blocks with exit 2):
#   - plugin-version: runs before the others whenever the repo sets minPluginVersion: an installed plugin below
#     it (or of unreadable version) blocks with the update-and-reload line (lib/plugin-version.sh).
#   - tests-green marker: enforced iff "tests-green" is a member of gate.prRequires (default ["tests-green","review-clean"]).
#     Blocks unless a tests-green marker exists and its sha matches the cwd's HEAD (or the doc-only grace
#     applies). Lookup order: sha-<head>-tests-green.json, then the branch marker, then the legacy
#     HEAD-tests-green.json. The markers are written by the PostToolUse stamp-tests-green.sh hook.
#   - lint: an OPTIONAL gate.lint command. Absent (the default, no defaults.json entry) means skipped entirely;
#     configured means run unconditionally whenever this hook gates a `gh pr create`, blocking on non-zero exit.
#     Per-language scoping (e.g. "only if *.swift changed") is a swift-gates-layer concern, not this generic
#     plugin's.
#   - coverage: armed iff gate.coverage.command is non-empty and the committed gate.coverage.floor is not null
#     (floor null, with or without gate.coverage.reason, is the recorded "no coverage" decision: never gated
#     here; an absent floor is the default 0, report-only). Requires a coverage stamp for the gated head
#     (written by the PostToolUse stamp-coverage.sh hook when that command exits 0 with a total on its last
#     stdout line; same lookup order and ancestry/doc-only grace as tests-green, plus gate.coverage.scope:
#     commits touching no scoped path keep the stamp valid) and blocks when the stamped total is below
#     gate.coverage.floor, or when the floor is present but not a number. A doc-only (or out-of-scope) BRANCH is
#     allowed without reading a total.
#
# Doc-only grace: a green run describes the code at the stamped SHA. Commits that land after the stamp but touch
# ONLY files matching gate.docOnlyGlobs cannot change any compiled artifact or test input, so the stamp is still
# valid for them. The glob list is flat and config-driven (default in defaults.json, deliberately narrow: there
# is no generic way to know which scripts are gate-harness-critical for an arbitrary consumer).
# gate.docOnlyExclude (default: agent/command/skill prompts, CLAUDE.md, AGENTS.md) is applied after the globs --
# an executable prompt is never doc-only; lib/doc-only.sh is the one classifier. Grace path 1: the stamped SHA
# is an ANCESTOR of HEAD (linear, no rebase) and the cumulative diff is a subset of the doc globs. Grace path 2:
# the whole branch's diff vs its merge-base is doc-only (rebase/squash-resilient; it also applies when no stamp
# file exists at all). Anything else falls through to strict equality.
#
# Worktree note: hooks may run with cwd inside a linked worktree. The marker is always read from the MAIN repo's
# `.claude/.pr-checks/` (resolved via `git rev-parse --git-common-dir`), so the writer (stamp hook) and the
# reader (this gate) agree on one canonical path regardless of whose cwd kicked off the tool call.
#
# Which commands reach the gate. devloop_cmd_runs_gh_pr (lib/command-shape.sh) reads gh as the command word
# after any separator or `(`, behind assignments (quoted, escaped or $( ) values too), keywords (then, do, `{`,
# `!`, coproc ...) and env/command/exec/nohup/time/sudo/nice/timeout/stdbuf wrappers, with gh's own flags before
# pr (`gh -R o/r pr create`) and create flags between pr and create (`gh pr --head x create`), for create and
# its alias new. When it misses and the text could spell a create (gh and pr, quotes or backslashes inside
# allowed, and create or new), the lexer's top-level words are asked too (_cpp_lex_runs_create): a quoted `"gh"`
# or `g''h`, an assignment the pattern cannot read, a keyword or wrapper, a `$( )` or backquote holding a
# create, a string handed to `bash -c` / `sh -c` / eval (behind a wrapper too: `env bash -c`, `sudo sh -c`) or
# piped into a shell, a here-string fed to a command that may run it, and a command the lexer cannot read at all
# (a top-level subshell, group, case or function body) whose text spells a create.
#
# Bounds. That costs the awk lexer and a word loop for a command that passes the filter, so a command over 64 KB
# is never read word by word. The hook must not outlive its timeout (a timed-out hook lets the command through),
# so it blocks, fail closed, when the matcher hit or its de-quoted text holds the whole words gh, pr and
# create/new in that order (anything between them); one without them (prose holding "high", "project", "new")
# passes unread. A command the lexer cannot read uses the same test bounded to one simple command (no ; & | ( )
# or newline between the words, outside quotes and backslash escapes), then the over-cap reading (escapes
# decoded, spans dropped; a create there counts, and gh then pr in one simple command with a subcommand slot
# that is not a plain word spelled there blocks -- macOS awk fails on a few KB of multibyte text); under the cap
# a non-ASCII command over 16 KB is lexed under a time box that ends 20 s into the hook, and a lex it stops
# counts as a create. A shell -c / eval string is read by the lexer (any quoted gap value); a quoted string with
# no shell word before it is held and read only if a pipe carries it into a shell. A string is read only if it
# holds the whole words gh and pr, and the lexer is forked for at most 64 strings per command: past that a
# string counts as a create (fail closed), so padding cannot make the hook fork for every word. The
# ordered-words reader joins a backslash-newline first, as bash does, and the cheap filter reads a copy of the
# command with each one joined (the lexer joins one on its own, and the matcher reads the text as written, with
# its newlines as separators: what it misses there the lexer reads). If the ordered-words reader itself fails
# (awk missing or failing), the command blocks: an error is never "no words". A shape whose head cannot be told
# blocks (see _cpp_create_flags), including a shell -c or eval string, or a pipe into a shell, that runs a
# create next to a plain one.
#
# Deliberately fail closed: a here-string or redirection target that holds gh pr blocks unless it is one quoted
# literal read by a data command (cat grep head tail wc sort jq echo printf ...): an allowlist of readers, not a
# list of interpreters, since any unknown command may run what it reads. A REST create (`gh api` POST to
# repos/<o>/<r>/pulls, read from the lexer's words by _cpp_api_word) is a matched create, gated on its head=
# field, its base= checked against the default branch; behind a word that is not a listed wrapper, or in a
# string a shell runs, it is refused as a create this gate cannot place. Run-time-decoded text (`base64 -d |
# sh`, `printf '\x..' | sh`) stays a residual: obfuscation is out of scope (the header of lib/merge-cmd.sh says
# the same for merges).
#
# Slot rules (top level; _CPP_SAFE, _cpp_lit). A quote-split create/new inside a `$( )` or a heredoc (`$(gh pr
# "create")`) has only gh and pr decoded; inside a -c string the whole string is decoded and the quote-split
# verb is looked for without its quotes. At the top level the rule is an allowlist, not a list of spellings: a
# word in the gh, pr or subcommand slot made of letters, digits and `_ . / = : + @ % , -`, or of quoted spans of
# plain text ('...', "...", $'...' without a backslash inside, $"...") and backslashed ordinary characters, is
# read as the plain word it spells (`gh p'r' create`, `gh pr "create"`, `cr''eate`, `$'create'`, `$"new"`,
# `c\reate`, `g\h`): a lone create so spelled is gated on its head, a second one blocks ("one PR create per
# command"). Any other character left unquoted in such a word -- an expansion, backquote, brace or pathname
# pattern, `~`, `!` -- or an escape inside quotes makes it undecodable, and the hook fails closed (an "esc"
# block, "write gh, pr and the subcommand as plain words"): always in gh pr's subcommand slot, whatever the word
# spells (`gh pr {create,}`, `gh pr [c]reate`, `gh pr @(create)`, `gh pr cr$()eate`, `gh pr "$sub"`, `gh pr
# $'cr\x65ate'`, `gh pr ${X:-create}`, `gh pr cr${E}ate`); in the gh slot when the word's letters (with ${ } and
# $( ) spans dropped) spell gh then pr (`{gh,pr} create`, at once) or its last path component spells gh
# (`~/bin/gh`, `$HOME/bin/gh`, `g$()h`, `g${E}h`: only once pr and create/new, or an undecodable subcommand,
# follow -- `~/bin/gh pr view 5` passes, and so does any other command whose letters merely hold gh,
# `~/highlight.sh`); in the pr slot when they spell the word pr, or pr with gh before or create/new after it
# (`gh {pr,create}`, `gh p$()r`, `gh p${E}r`; `gh -R "$org/$proj" pr view 5` passes). Brace alternatives in a
# slot word are judged word by word, a brace sequence or a second brace group in it is taken to spell the slot
# word (fail closed), and a glob in gh's last path component or in the pr slot is matched as a pattern
# (_cpp_slot_spells).
#
# The boundary of the slot rules: they read what the lexer shows at the top level -- plain text, quoted spans,
# backslashes, one level of brace alternatives, a glob pattern, and the LETTERS of a word with its ${ } and $( )
# spans dropped -- and evaluate nothing. A word whose value exists only at run time and is not spelled in the
# letters around it is beyond them, fail OPEN: a variable, substitution or arithmetic result standing for gh or
# pr (`$GH pr create`, `gh $x create`, `gh ${X:-pr} create`, `gh $'p\x72' create`, `c=$(...); $c pr create`),
# such a text holding no gh or pr to reach the lexer; a glob that matches a file (`gh p? create` is caught as a
# pattern, `gh ./p? create` is not); an extglob pattern (`@(gh)`, `!(x)`: shopt -s extglob is off in
# non-interactive bash, so the slot rules do not read one); and any of these, or a quote-split, brace or
# backslash spelling, inside a `$( )` or a heredoc, where only gh and pr are decoded (a -c string is read by
# this same slot rule, so `bash -c '{gh,pr} create'` fails closed on the brace; a glob pattern or a brace
# sequence inside a -c string passes: `bash -c 'g? pr create'`, `bash -c 'gh p? create'`, `bash -c '{g..g}h pr
# create'`). Within the boundary a word the rules cannot read fails closed (the esc block); outside it the
# review contract's read-before-run rule is the defence. A quoted span that only mentions the letters (`gh pr
# list --search 'create'`, `gh pr '"'create`, which runs the subcommand "create) is text, not a create. A flag's
# VALUE before the subcommand that is not plain is refused the same way (`gh pr --repo "$r" view 5`, `gh pr -R
# "$r" create`): which word a flag takes as its value depends on the flag (none for a boolean -d or --draft, one
# for -R, its own for a glued -Ro/r), which the hook does not know, so it refuses an undecodable word after any
# flag; a plain word after a flag is read as gh's flag parser (pflag) would (the value of a --long flag, an
# exactly-two-character short flag or a cluster's last letter; a glued value holds its own). Write `--repo="$r"`
# or put the flag after the subcommand. Over 64 KB nothing reads the slots: a command that names gh then pr and
# holds a shell-active character blocks unread, one with neither passes (`gh pr view 5` behind a long echo);
# _cpp_words_in_order reads the text as written and with each ${ } / $( ) span dropped, so neither a splice
# (`g${E}h`) nor a create inside a span hides them.
#
# Unlisted wrappers. A wrapper before gh that the matcher does not list (`ionice gh pr create`, `flock /tmp/x gh
# pr create`, `chrt`, `doas`, `caffeinate`, `setsid`, `chronic`, `unbuffer`): the lexer reads the run as a
# mention, and a mention is data ONLY behind a BARE data-only command word (_cpp_data_cw: echo, printf, grep,
# cat ...: `echo gh pr create` passes unread; `./echo gh pr create` and `/bin/echo` do not). Behind any other
# word the run goes to the gate and blocks, fail closed, whenever a gate.prRequires leg is armed ("mentions gh
# pr create outside command position ... behind a word this gate does not read as a wrapper"), alone or as a
# second create. The gh of such a run is decoded like a command word (`ionice "gh" pr create`, `'gh'`, `g''h`,
# `\gh`, `$'gh'`, and a gh spelled with an escape, expansion, brace or pattern by the slot rule: `~/bin/gh`,
# `g$()h`, `{gh,pr} create`, `"$gh"`), so a quoting trick does not turn the run back into text; behind echo
# those spellings stay text. The wrapper list is not grown: what an unlisted word does with its arguments is
# unknown (ssh, docker exec), so it is refused, never gated on the local head. A QUOTED string that runs a
# create is read the same way when a command that is not a shell runs it through one: after, or glued to, a -c /
# --command flag (or a letter cluster ending in c, below) of a command word that is not a data command (`flock
# /tmp/x -c '...'`, `flock -c '...' /tmp/x`, `script -qc '...' /dev/null`, `su --command='...' me`, `python3 -c
# '...os.system("gh pr create")'`; `bash -c'...'` is a string handed to a shell), or as any argument of ssh or
# watch (`ssh host '...'`, `watch -n1 '...'`): "a string that runs gh pr create is handed to <word> ... which
# may run it as a shell". Any other quoted create-string behind a non-data word is still data (`git commit -m
# 'gh pr create'`, `gh pr create --body 'gh pr create'`); `tmux send-keys '...'`, `parallel '...'` and `at now
# <<< '...'` are known limits. Still open: a PLAIN-word mention behind a data command that a pipe carries into a
# shell or an executor (`echo gh pr create | sh`, `echo gh pr create | xargs env`: only a QUOTED string is held
# for a later shell stage, _ch_cand, and xargs is not read as one), and an undecodable pr or subcommand slot
# inside a mention run (`ionice gh pr $sub`, `ionice gh pr {create,}`); a data command that itself runs its
# arguments is not on the data list, so `xargs gh pr create` and `find . -exec gh pr create \;` block.
#
# -c clusters. A cluster of one-letter options ending in c, of any length (`script -efqc '...' /dev/null`, `su
# -Pfmc`, `flock -sxnc`), is -c behind every non-data command word EXCEPT a bare compiler, assembler, linker or
# build driver (_cpp_build_cw), whose one-letter options take a glued value (`gcc -Isrc '...'`, `cc -Isrc'...'`,
# `gcc -static x.c`, `g++ -pedantic` pass) -- and git (none of git's letter clusters hands a string to a shell:
# its -c is a setting, read on its own below, and its grep/log clusters end in c: `git grep -inwc '...'`, `git
# log --all -inEc '...'` pass). The exemption is for the long form only (a compiler's exact `-c` or `-lc` before
# a create-string blocks), bare words only (`./gcc -Isrc '<create>'` blocks, as `./echo` is not echo), and
# letters only (`-Dfoo=abc`, `-abc=d` are not clusters). A tool not on the list whose `-Isrc`-style option
# precedes a create-string (`mytool -Isrc '...'`) is read as -c and blocks, fail closed: a string that runs gh
# pr create behind an unknown tool's option is refused, not trusted. A listed wrapper's value-taking short
# option inside a letter cluster is read as getopt reads it.
#
# Decoding reader contracts live above their functions: _cpp_hid_val and _cpp_shell_var, _cpp_hid_spans and
# _cpp_lit_ansi ($'...' escapes, the `${_}` marker), _cpp_hid_dec, _cpp_hid_inner_ansi, _cpp_hid_span_cut and
# _cpp_unread_ansi (inner shells and substitutions with quotes inside), _cpp_git_copt, _cpp_git_cflag,
# _cpp_git_cfg, _cpp_git_shopt and _cpp_git_alias (git's -c, --config, the shell-run subcommand options and `-c
# alias.*`); values a program hands to a shell as a command (PAGER-class variables, the key=value after `git
# -c`, man's pager) are read the same way. The rule they share: a value or string a shell will run is decoded as
# the shell delivers it, then read like a -c string; anything the decoders cannot read, and whose raw text could
# spell gh pr, fails closed ("holding an ANSI-C escape this gate does not decode"), and a literal expansion in
# gh pr's subcommand slot inside such a string fails closed too. Over the 64 KB cap nothing decodes: the four
# letters' \xHH and \NNN forms are written as the letters first, and a command holding a $' span with a \u or \U
# escape inside it blocks unread.
#
# git. The hook tracks git's SUBCOMMAND (_ch_gsub): the words between git and it are its global options -- -C,
# -c and a --long option without `=` take the next word as a value, git's documented boolean long options and
# every other -word do not -- and the first word that is none of these is the subcommand. A word the decoder
# cannot read poisons the tracker (_ch_gsub=2: the subcommand is never seen, every later -c is a setting).
# Before the subcommand, and under a poisoned tracker, -c is git's setting; after it, -c is the subcommand's
# boolean flag only for the allowlist in _cpp_git_cflag, so `git log -c '...'` and `git grep -c 'pattern'` pass
# while `git clone -c core.sshCommand='gh pr create #' url` (which WRITES the setting into the clone, where git
# runs it) blocks. Conservative on purpose: an option misread as valued keeps the subcommand unseen, so a later
# -c stays a setting (a false block at worst), never a flag (a create unread). The relaxation is for the bare
# word git (`./git log -c '<create>'` still blocks, as `./git` may be anything), and `git -c '<create>' log` (no
# `=`) blocks.
#
# Nested strings. A shell-run string's records go through _cpp_hid_step too (_cpp_str_runs_create, with the
# outer command's hidden-create state saved around it and put back, the fork budget shared), so what the INNER
# shell hands on is read as the top level reads a command: a -c or shell string nested to any depth the budget
# allows, a git -c setting or --config inside it, a PAGER-class assignment, man's pager, a string piped into a
# shell inside it, and the git options above. An expansion in gh's subcommand slot inside a shell-run string
# (`bash -c 'gh "$P" create'`: the inner shell's variable may be pr) fails closed once create or new follows it
# (_cs_pq, _cs_instr); `bash -c 'gh "$SUB" list'` stays a gap. Two false blocks by construction: a MENTION
# behind a non-data word inside a nested string (`bash -c 'bash -c "mytool gh pr create"'`) and a clone value
# letter glued before a c whose value spells a create (`git clone -ocore.sshCommand='gh pr create #' u`).
#
# Known limits (spellings that still never reach the gate on their own; the review contract's read-before-run
# rule is the main defence, and covering them would take a shell interpreter):
#   - a create built at run time: words from variables or expansions (`$GH pr create`, `gh $SUB create`,
#     `cr$(printf e)ate`), base64 or a file written and then run;
#   - a git setting that reaches git without being spelled in the command: GIT_CONFIG_COUNT with
#     GIT_CONFIG_KEY_<n>/GIT_CONFIG_VALUE_<n>, GIT_CONFIG_PARAMETERS, `git --config-env=key=VAR`, a pager,
#     editor or alias set in a config file or defined by its own `git config alias.x '!...'` command (`git -c
#     credential.helper='!...'` IS read, like every -c value); a create whose words come from an expansion
#     inside a value (`PAGER="$(printf gh) pr create"`); man's abbreviated long option (`man --pag '...'`), `man
#     -H` with BROWSER, a man pager given through MANOPT; the other variables a program runs through a shell
#     (BROWSER, GIT_PROXY_COMMAND, SHELL, FCEDIT, PROMPT_COMMAND); an alias to a shell-run subcommand defined
#     through GIT_CONFIG_*, and a chain link holding a blank under a poisoned tracker;
#   - `env -S '...'`, a shell given the create through a file or a process it starts itself, a heredoc INSIDE a
#     shell-run string (the string reader reads its words, not its heredoc bodies), and `bash -c '$GH pr
#     create'`; an inner `$'...'` is refused, not decoded, so a harmless `bash -c 'printf "%s" $'\''\x41'\'''`
#     blocks too;
#   - a heredoc fed to an interpreter other than bash/sh/zsh/eval (`python3 <<EOF` with `os.system("gh pr create
#     ...")`): strip_data_heredocs drops its body as data;
#   - a PR opened through the GraphQL API (a createPullRequest mutation, `gh api graphql`): this gate reads `gh
#     pr create` and the REST create (`gh api` POST to repos/<o>/<r>/pulls); the merge guard reads the REST PUT
#     .../pulls/<n>/merge and refuses a GraphQL mergePullRequest mutation;
#   - `gh` or `pr` written with a backslash, a brace or a pattern inside a `$( )` (`$(g\h pr create)`), unless
#     the lexer cannot read the command at all; at the top level, and inside a -c string, such a word is decoded
#     or blocked by the slot rule, but a glob pattern or a brace sequence inside a -c string is not (`bash -c
#     'g? pr create'`, `bash -c '{g..g}h pr create'` pass).

# a hook resolves its own repo root and config: a cache inherited from the environment must not
# steer them
unset _MAXINE_AGENTS_ROOT_CACHE _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_EXISTS _MAXINE_AGENTS_CFG_JSON
_cpp_dir=$(cd "$(dirname "$0")" && pwd)
# A lib that fails to source is recorded, not fatal: this hook runs on every Bash command, so a
# damaged install must not block `ls`; only a command that names gh is refused (_cpp_libfail_check).
_cpp_libfail=""
_cpp_libfail_check() { # <text>: block when a lib failed to load and the text names gh
    [ -n "$_cpp_libfail" ] || return 0
    case "$1" in
        *gh*)
            echo "Pre-PR gate could not evaluate (lib/$_cpp_libfail missing or unreadable); blocking." >&2
            exit 2 ;;
    esac
    return 0
}
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/config.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-config.sh}"
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/heartbeat.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-heartbeat.sh}"
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/jurisdiction.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-jurisdiction.sh}"
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/branch-slug.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-branch-slug.sh}"
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/doc-only.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-doc-only.sh}"
# shellcheck source=../lib/command-shape.sh
. "$_cpp_dir/../lib/command-shape.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-command-shape.sh}"
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/origin-slug.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-origin-slug.sh}"   # devloop_origin_slug + devloop_bounded (the stacked parent's PR)
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/gh-pr-rest.sh" 2>/dev/null || true   # the parent-PR read is REST (GraphQL is refused in cloud sessions); a missing lib reads as "no open parent" below

# shellcheck source=/dev/null
. "$_cpp_dir/../lib/hook-eval.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-hook-eval.sh}"
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/plugin-version.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-plugin-version.sh}"   # the minimum plugin version leg
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/hook-advise.sh" 2>/dev/null || true   # exit-0 "[gate]" notes reach the agent as additionalContext JSON

# Once the command is a matched `gh pr create`, an internal failure on any early path
# (a git error, fork/EAGAIN under load, a cwd that cannot be entered) BLOCKS, naming the step.
# Only a clean answer -- no .claude/maxine-agents.json, enabled:false, a different repo, not a
# repository, an unborn HEAD -- lets the command through unchecked.
_cpp_cannot_evaluate() { # <step> <detail> [<second line>: a block that is not of a matched create]
    {
        echo "Pre-PR gate could not evaluate ($1): ${2:-no detail}"
        echo "${3:-A matched gh pr create is blocked when the gate cannot check it. Retry; if it persists, fix the cause above.}"
    } >&2
    exit 2
}

# The payload is read with the `read` builtin (no fork), and the command is matched before any git
# call, so nothing on the way to the match can fail open. The on-switch comes AFTER the
# match, and is judged from the directory the command runs in (the leading-cd target, else the
# payload's cwd, else the hook process's cwd), not from wherever the hook process was started: a
# process in a non-repo directory with a payload cwd inside an adopted repo would otherwise exit 0 ungated.
payload=""
IFS= read -r -d '' payload || true
command=$(_devloop_getpath "$payload" tool_input.command) || command=""
payload_cwd=$(_devloop_getpath "$payload" cwd) || payload_cwd=""
# the payload reader lives in a lib: when it is gone the raw payload stands in for the command text
if [ -n "$_cpp_libfail" ] && [ -z "$command" ]; then _cpp_libfail_check "$payload"; else _cpp_libfail_check "$command"; fi
if [[ -z "$command" ]]; then
    case "$payload" in
        *gh*pr*create*)
            # a directory that positively has no .claude/maxine-agents.json is not ours: never blocked.
            # The reader failed, so payload_cwd may be empty for that reason: the cwd is sniffed
            # from the raw text, not assumed to be the hook process's
            hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
            _cpp_cannot_evaluate "read tool_input.command" "the payload mentions gh pr create but no command could be read from it" ;;
    esac
    exit 0
fi
# a payload that names no cwd runs in the hook process's own: one absolute base for every relative
# cd below (a relative leading cd would otherwise be resolved again from inside itself)
[[ -n "$payload_cwd" ]] || payload_cwd="$PWD"

# _cpp_unesc <raw> -- sets _cpp_u to a lexer record's raw text, decoded (\\ \n \t); rc 1 when it cannot be.
# bash 3.2 copies the rest of the text on each match of ${s//P/R}, so a text over 1 KB is decoded in C-locale pieces
# of 256 bytes or more that never end in a backslash: every escape stays inside one piece, and in UTF-8 and one-byte
# locales a backslash byte is never part of a multibyte character, so the pieces decode as the whole text does. In
# Shift-JIS, Big5 or GBK it can be a character's second byte, so there (_cpp_lockind: o) the whole text is decoded.
_cpp_unesc() {
    local s="$1" so=$'\001'
    case "$s" in *"$so"*) _cpp_u=""; return 1 ;; *\\*) ;; *) _cpp_u=$s; return 0 ;; esac
    if [ "${#s}" -gt 1024 ]; then _cpp_unesc_c "$s"; return 0; fi
    s=${s//"\\\\"/$so}; s=${s//"\\n"/$'\n'}; s=${s//"\\t"/$'\t'}; _cpp_u=${s//"$so"/"\\"}
    return 0
}
_cpp_unesc_c() {
    local s="$1" so=$'\001' n i=0 l p
    local -a out=()
    _cpp_lockind
    case "$_cpp_lkv" in u|b) ;; *) s=${s//"\\\\"/$so}; s=${s//"\\n"/$'\n'}; s=${s//"\\t"/$'\t'}; _cpp_u=${s//"$so"/"\\"}; return 0 ;; esac
    local LC_ALL=C IFS=$' \t\n'
    n=${#s}
    while [ "$i" -lt "$n" ]; do
        l=256
        while [ $((i + l)) -lt "$n" ] && [ "${s:$((i + l - 1)):1}" = '\' ]; do l=$((l + 1)); done
        p=${s:i:l}; p=${p//"\\\\"/$so}; p=${p//"\\n"/$'\n'}; p=${p//"\\t"/$'\t'}; out[${#out[@]}]=${p//"$so"/"\\"}
        i=$((i + l))
    done
    printf -v _cpp_u '%s' "${out[@]}"
}
# _cpp_subl <literal> <replacement> <text> -- _cpp_sl: ${text//"<literal>"/"<replacement>"} for a literal of ASCII
# characters that cannot overlap itself, in C-locale pieces of 256 bytes or more that never end in a character of the
# literal's head (so no match is split), and in another locale kind the plain expansion, as _cpp_unesc_c;
# _cpp_dq <text> -- _cpp_d1: the text with each backslash-newline joined and every quote and backslash removed;
# _cpp_dl1 <pattern> <text> -- _cpp_d1: ${text//<pattern>/}. Over 1 KB _cpp_dq and _cpp_dl1 run in time linear in the
# text (_cpp_subl, _cpp_del1) in UTF-8 and one-byte locales, as the plain expansion does not.
_cpp_subl() {
    _cpp_lockind
    case "$_cpp_lkv" in u|b) ;; *) _cpp_sl=${3//"$1"/"$2"}; return 0 ;; esac
    local LC_ALL=C IFS=$' \t\n' s="$3" hd=${1%?} n i=0 l p
    local -a out=()
    case "$s" in *"$1"*) ;; *) _cpp_sl=$s; return 0 ;; esac
    n=${#s}
    while [ "$i" -lt "$n" ]; do
        l=256
        while [ $((i + l)) -lt "$n" ]; do case "$hd" in *"${s:$((i + l - 1)):1}"*) l=$((l + 1)) ;; *) break ;; esac; done
        p=${s:i:l}; out[${#out[@]}]=${p//"$1"/"$2"}; i=$((i + l))
    done
    printf -v _cpp_sl '%s' "${out[@]}"
}
_cpp_dl1() {
    if [ "${#2}" -le 1024 ]; then _cpp_d1=${2//$1/}; else _cpp_del1 "$1" "$2"; fi
}
_cpp_dq() {
    if [ "${#1}" -le 1024 ]; then _cpp_d1=${1//"$_CPP_BNL"/}; _cpp_d1=${_cpp_d1//\'/}; _cpp_d1=${_cpp_d1//\"/}; _cpp_d1=${_cpp_d1//\\/}; return 0; fi
    _cpp_subl "$_CPP_BNL" "" "$1"; _cpp_del1 "'" "$_cpp_sl"; _cpp_del1 '"' "$_cpp_d1"; _cpp_del1 '\\' "$_cpp_d1"
}
# A create spelled anywhere in a text: gh, any of gh's flags (each with an optional value word; a
# $, quote or backquote word may expand to one), pr, any create flags, then create or its alias new, with
# quotes inside gh, pr and the verb allowed (`g''h`, `"gh"`). No command position is needed: it is read
# only in text a shell runs (a -c or eval string, a $( ) or backtick, a here-string fed to a command
# that may run it, a command the lexer cannot read).
_CPP_Q='["'"'"']*'
_CPP_GAP='([[:space:]\]+[-$"'"'"'`][^[:space:]]*([[:space:]\]+[^[:space:]]+)?)*'
_CPP_CORE="${_CPP_Q}g${_CPP_Q}h${_CPP_Q}${_CPP_GAP}"'[[:space:]\]+'"${_CPP_Q}p${_CPP_Q}r${_CPP_Q}${_CPP_GAP}"'[[:space:]\]+'"${_CPP_Q}"'(create|new)([^A-Za-z0-9_-]|$)'
_CPP_LOOSE='(^|[^A-Za-z0-9_.-])'"$_CPP_CORE"
# inside a live $( ) or backquote: nothing between the opener and gh may be its closer (`)` or a backquote),
# so a mention after a closed `$(date)` or an escaped \` is not inside one; escaped
# backquotes and \$ are removed first (_cpp_live_sub)
_CPP_LOOSE_SUB='(\$\(|`)([^)`]*[^A-Za-z0-9_.-])?'"$_CPP_CORE"
# _cpp_live_sub <decoded word> -- rc 0 when a live $( ) or backquote in the word runs a create
_cpp_live_sub() {
    local t="$1"
    case "$t" in *[gG]*[hH]*[pP]*[rR]*) ;; *) return 1 ;; esac
    if [ "${#t}" -le 1024 ]; then t=${t//\\\`/}; t=${t//\\\$/}; else _cpp_subl '\`' "" "$t"; _cpp_subl '\$' "" "$_cpp_sl"; t=$_cpp_sl; fi
    [[ "$t" =~ $_CPP_LOOSE_SUB ]]
}
# _cpp_dequoted_create <text> -- rc 0 when the text, with every quote and backslash removed, spells a create
_cpp_dequoted_create() {
    local t
    _cpp_dl1 "'" "$1"; _cpp_dl1 '"' "$_cpp_d1"; _cpp_dl1 '\\' "$_cpp_d1"; t=$_cpp_d1
    [[ "$t" =~ $_CPP_LOOSE ]]
}
# _cpp_words_in_order <text> -- rc 0 when the text, with every quote and backslash removed, holds the whole
# words gh, pr and create (or new), in that order, with anything between them. Unlike
# _CPP_LOOSE it does not depend on the shape of what sits between them (a quoted value with blanks, any
# number of words), so it is the trigger wherever the command is not read word by word: over the size cap
# and when the lexer cannot read it. Words are runs of letters, digits, _ . - (unbounded: letters, digits, _ only), so prose that only holds the
# letters ("high", "project", "new") has no word gh or pr. One awk pass, linear in the text. The text is read
# as one record (RS is \001, which no word holds, so a record break never cuts one; the state carries
# across records), the whole input is read (no early exit, so the pipe cannot fail on SIGPIPE), and a
# backslash-newline is removed before anything else, so a word split by a line
# continuation (`cre\<newline>ate`) is joined where bash and the lexer join it.
# rc 0: found; rc 1: not found; anything else (awk missing or failing, a failed fork) is an error that each
# caller turns into a block, never into "not found".
# With a second argument `bounded`, the three words must sit in one simple command: a ; & | ) or newline
# between them (after the backslash-newline join, and outside quotes and backslash escapes) starts over, so `(cd x && gh pr view 5); mkdir new` is no
# create. That form is the trigger for a command the lexer cannot read (the unbounded one blocked
# ordinary subshells); the unbounded form stays the over-cap trigger, where nothing else reads the text.
# An opening `(` does not start over: the lexer refuses an extglob or glued paren in a word
# (`gh pr @(create)`), and the words of that command are still gh, pr, create in one simple command.
# A third argument `pr` asks only for gh then pr in order (the over-cap reader).
# The single quote reaches awk through -v, not as an octal escape in a bracket (portable to one-true-awk).
_cpp_words_in_order() {
    printf '%s' "$1" | LC_ALL=C awk -v bounded="${2:+1}" -v need="${3:-create}" -v sq="'" '
# devloop-words-in-order (a marker the selftest stub keys on to fail only this program)
function feed(x) {
    if (x == "") return
    if (st == 0 && x == "gh") st = 1
    else if (st == 1 && x == "pr") { st = 2; if (need == "pr") found = 1 }
    else if (st == 2 && (x == "create" || x == "new")) found = 1
}
BEGIN { RS = "\001"; q = ""; wd = "" }
{
    gsub(/\\\n/, "")
    if (!bounded) {
        gsub(/["\\]/, "")
        gsub(sq, "")
        n = split($0, w, /[^A-Za-z0-9_]+/)   # unbounded (over the cap): `-` and `.` split too, so `${y:-gh ...}` with its active characters deleted (y:-gh) yields gh, and `p{r..r}` (pr..r) yields pr
        for (i = 1; i <= n && !found; i++) feed(w[i])
        next
    }
    # bounded: one walk with a quote state, so a ; & | ( ) or newline inside quotes, or escaped
    # by a backslash, is text, not a separator. Quotes and backslashes are dropped from words (a quote-split
    # word is joined);
    # each word is fed as it ends, so nothing copies the whole text (linear)
    n = length($0)
    for (i = 1; i <= n && !found; i++) {
        c = substr($0, i, 1); lit = 0
        if (c == "\\" && q != sq) { i++; c = substr($0, i, 1); lit = 1 }
        if (!lit && q == "" && (c == sq || c == "\"")) { q = c; continue }
        if (!lit && q != "" && c == q) { q = ""; continue }
        if (c == sq || c == "\"" || c == "\\") continue
        if (c ~ /[A-Za-z0-9_.-]/) { wd = wd c; continue }
        feed(wd); wd = ""
        if (!lit && q == "" && c ~ /[;&|)\n]/) st = 0
    }
}
END { feed(wd); exit(found ? 0 : 1) }'
}
# _cpp_str_runs_create <string> -- rc 0 when a string a shell runs (a -c or eval string, a pipe into a shell)
# runs a create as the lexer reads a command: its top-level words through _cpp_seg_step, so a quoted value of
# any length between gh, pr and create is a gap (`bash -c 'gh pr --title "a b" create`),
# while a mention (`eval 'echo gh pr create'`) is not. A string the lexer cannot read falls back to
# _cpp_words_in_order (fail closed). The caller's _cs_* state is saved and restored around it.
_cpp_str_runs_create() {
    local recs k a v rc=1 lrc o1="$_cs_st" o2="$_cs_cmdpos" o3="$_cs_gap" o4="$_cs_pskip" o5="$_cs_wv" o6="$_cs_w" o7="$_cs_wd" o8="$_cs_alt" o9="$_cs_hit" o10="$_cs_esc" o11="${_cs_cw:-}" o12="${_cs_pq:-0}" o13="${_cs_pqw:-}" o14="${_cs_instr:-0}"
    # The string's records go through _cpp_hid_step too, so what the INNER shell hands on is
    # read as the top level reads a command -- a -c or shell string nested a second time (`git clone -c core.sshCommand='sh -c
    # "gh pr create"' u`, `PAGER='sh -c "gh pr create"' git log`, `bash -c 'script -qc "gh pr create" /dev/null'`), a git -c
    # setting or --config inside the string (`bash -c 'git -c core.pager="gh pr create #" log'`, `bash -c 'git log; git -c
    # alias.x="!gh pr create" x'`), a shell-run variable (`bash -c 'PAGER="gh pr create #" git log'`), man's pager, a string
    # piped into a shell inside the string, and the git shell-run options above. The reader's own
    # hidden-create state (_ch_*: the segment's shell word, held strings, flags, git tracker) belongs to the OUTER command and
    # is saved here and put back after; the fork budget (_ch_forks, _ch_capped) is one for the whole command and is kept.
    # Recursion ends: each level reads a string strictly inside the previous one, and the budget caps the lexer forks.
    # _ch_du too: the caller holds it as the pipe candidate AFTER
    # this read when the string runs no create (`ssh h 'grep -c "gh pr create" f' | bash`), and the nested read would leave
    # the inner string's last word in it, so the held string would be wrong.
    # _ch_evq (the eval quote-split rule) and _ch_gal (the -c alias table) too
    local h_cw="${_ch_cw:-}" h_shc="${_ch_shc:-0}" h_why="${_ch_why:-}" h_nc="${_ch_nc:-0}" h_pstart="${_ch_pstart:-0}" h_done="${_ch_done:-0}" h_piped="${_ch_piped:-0}" h_cfl="${_ch_cfl:-0}" h_vfl="${_ch_vfl:-}" h_gsub="${_ch_gsub:-0}" h_gval="${_ch_gval:-0}" h_gsc="${_ch_gsc:-}" h_hsw="${_ch_hsw:-}" h_gsf="${_ch_gsf:-0}" h_evb="${_ch_evb:-0}" h_evt="${_ch_evt:-}" h_undec="${_ch_undec:-0}" h_du="${_ch_du:-}" h_forks="${_ch_forks:-0}" h_capped="${_ch_capped:-0}" h_evq="${_ch_evq:-0}" h_gal="${_ch_gal:-}" hi=0
    local -a h_cand=()
    while [ "$hi" -lt "$h_nc" ]; do h_cand[$hi]="${_ch_cand[$hi]}"; hi=$((hi + 1)); done
    _cs_instr=1   # (the slot rules know they read a string)
    # (rc 3 is a lex that ran out of time: the string counts as a create, never as one that runs none)
    recs=$(_jur_lex "$1" 2>/dev/null); lrc=$?
    if [ "$lrc" -eq 3 ]; then
        rc=0
    elif [ "$lrc" -eq 0 ]; then
        _cpp_seg_reset; _cpp_hid_reset; _ch_forks="$h_forks"; _ch_capped="$h_capped"
        while IFS=$'\t' read -r k a v; do
            _cpp_hid_step "$k" "$a" "$v"
            [ -z "$_ch_why" ] || { rc=0; break; }
            case "$k" in
                o) _cpp_seg_reset ;;
                e) _cpp_words_in_order "$1" bounded; [ "$?" -eq 1 ] || rc=0; break ;;   # an error counts as a create
                w) _cpp_seg_step "$a" "$v"
                   case "$_cs_hit" in
                       cmd|lex|esc) rc=0; break ;;
                       # The mention rule applies inside the string too: a gh pr create run
                       # behind a word that is not a data command (`PAGER='ionice gh pr create #' git log`, `flock
                       # /tmp/x -c '/bin/x gh pr create'`, `bash -c 'doas gh pr create'`) is a create the string may
                       # run; behind echo, grep, cat ... it is text (`flock /tmp/x -c 'echo gh pr create'` passes)
                       ment) _cpp_data_cw "$_cs_cw" || { rc=0; break; } ;;
                   esac ;;
            esac
        done <<CPPSRCEOF
$recs
CPPSRCEOF
    else
        _cpp_words_in_order "$1" bounded; [ "$?" -eq 1 ] || rc=0   # an error counts as a create
        # (and the escape-decoded copies, as for a top-level command the lexer cannot read)
        [ "$rc" -eq 0 ] || { _cpp_unread_words "$1"; [ "$?" -eq 1 ] || rc=0; }
    fi
    _cs_st="$o1"; _cs_cmdpos="$o2"; _cs_gap="$o3"; _cs_pskip="$o4"; _cs_wv="$o5"; _cs_w="$o6"; _cs_wd="$o7"; _cs_alt="$o8"; _cs_hit="$o9"; _cs_esc="$o10"; _cs_cw="$o11"; _cs_pq="$o12"; _cs_pqw="$o13"; _cs_instr="$o14"
    _ch_cw="$h_cw"; _ch_shc="$h_shc"; _ch_why="$h_why"; _ch_nc="$h_nc"; _ch_pstart="$h_pstart"; _ch_done="$h_done"; _ch_piped="$h_piped"; _ch_cfl="$h_cfl"; _ch_vfl="$h_vfl"; _ch_gsub="$h_gsub"; _ch_gval="$h_gval"; _ch_gsc="$h_gsc"; _ch_hsw="$h_hsw"; _ch_gsf="$h_gsf"; _ch_evb="$h_evb"; _ch_evt="$h_evt"; _ch_undec="$h_undec"; _ch_du="$h_du"; _ch_evq="$h_evq"; _ch_gal="$h_gal"
    hi=0; while [ "$hi" -lt "$h_nc" ]; do _ch_cand[$hi]="${h_cand[$hi]}"; hi=$((hi + 1)); done
    return "$rc"
}
# _cpp_r_literal <decoded redirection target> -- rc 0 when it is one quoted literal: '...', or "..." with no
# $, backquote or backslash in it (nothing in it expands)
_cpp_r_literal() {
    local b
    case "$1" in
        \'*\') b="${1:1:${#1}-2}"; case "$b" in *\'*) return 1 ;; esac; return 0 ;;
        \"*\") b="${1:1:${#1}-2}"; case "$b" in *[\"\$\`\\]*) return 1 ;; esac; return 0 ;;
    esac
    return 1
}
# _cpp_data_cw <command word> -- rc 0 for a command that only reads its input as data (never runs it). Bare words
# only: a path-prefixed one (`./echo`, `/bin/echo`) may be anything. man, which, type, ls and
# tldr describe or list their arguments and never run them.
_cpp_data_cw() {
    case "$1" in
        cat|grep|egrep|fgrep|rg|head|tail|wc|sort|uniq|cut|tr|tee|jq|nl|fold|paste|column|true|false|echo|printf|read|diff|cmp|man|which|type|ls|tldr) return 0 ;;
    esac
    return 1
}

# _cpp_hid_reset / _cpp_hid_step <k> <a> <v> -- per-record reading of text a shell runs, shared by
# _cpp_lex_runs_create and _cpp_create_flags. Global state (_ch_*): the segment's command word (_ch_cw, the
# first word that is not an assignment), whether a shell (bash sh zsh dash ksh mksh fish, quoted or path-
# prefixed) or eval word has been seen in the segment (_ch_shc), and the quoted strings held, unread, by the
# earlier stages of the pipeline (_ch_cand, read only if a later stage is a shell). Each step sets _ch_why:
# empty, or the reason a create runs hidden: a quoted string (an S or X word) that runs a create
# (_cpp_hid_str_create: the matcher as written and de-quoted, then the lexer), after a shell or eval word in its segment
# (`bash -c 'gh pr create'`, `env bash -c "..."`, `eval '...'`, `sudo sh -c '...'`), or a shell word in a
# pipeline whose earlier stage carries such a string (`echo 'gh pr create' | sh`).
# A command that is not a shell may still run a quoted string through one. The rule is narrow
# and fail closed: a quoted string that runs a create blocks when the segment's command word is not a data command
# (_cpp_data_cw) and the string follows a -c / --command flag or a short cluster ending in c (`flock /tmp/x -c
# '...'`, `flock -c '...' /tmp/x`, `script -qc '...' /dev/null`, `su -c '...' me`, `python3 -c '...os.system("gh pr
# create")'`), or the command word is ssh or watch, which run every string argument (`ssh host '...'`, `watch -n1
# '...'`). The broad rule (any create-string behind a non-data word) would refuse `git commit -m 'gh pr create'`
# and `gh pr create --body 'gh pr create'`, so those, and `gh pr comment --body`, stay data. _ch_cfl: the word just
# read was such a flag. The flag's glued forms carry the value in the flag word itself (`--command='...'`,
# `-qc'...'`, `-c'...'`), which the word-before rule does not see: the value after
# the = or the c is read under the same rule (_ch_gl), and glued to a shell's -c (`bash -c'...'`) it is the string
# handed to the shell. The command word the rule reads is _cs_cw (resolved by _cpp_seg_step behind keywords and
# listed wrappers, as written), not _ch_cw, so `env grep -c 'gh pr create' f` is grep (data) and `timeout 5 ssh
# host '...'` is ssh.
# The cluster bound is gone (_ch_cfl / _ch_gl = 2 for four or more letters ending in c), with a bare
# compiler or build tool (_cpp_build_cw) as the exemption instead; and a value a program hands to a shell is read
# like a -c string (_cpp_hid_val): an assignment of a listed shell-run variable (_cpp_shell_var: PAGER, GIT_PAGER,
# MANPAGER, EDITOR ...), the key=value after `git -c` (_ch_vfl=git, an alias value's leading `!` dropped), and man's
# pager after -P / --pager, in a cluster ending in P, or glued (_ch_vfl=man). Each sets _ch_why on a hit.
_cpp_hid_reset() { _ch_cw=""; _ch_shc=0; _ch_why=""; _ch_nc=0; _ch_pstart=0; _ch_done=0; _ch_piped=0; _ch_forks=0; _ch_capped=0; _ch_cfl=0; _ch_vfl=""; _ch_gsub=0; _ch_gval=0; _ch_gsc=""; _ch_hsw="an ANSI-C escape"; _ch_gsf=0; _ch_evb=0; _ch_evt=""; _ch_evq=0; _ch_gal=""; }
# _cpp_git_copt <resolved word> -- git's -c as parse-options reads it: the first `c` in the word's
# leading run of option letters and digits is -c, and what follows it is its value. rc 0: bare (`-c`, or a cluster ending in
# c, `-qc`: the next word is the key=value); rc 2: glued (`-ccore.sshCommand=…`, `-qccore.sshCommand=…`: the key=value is
# the rest, set in _cpp_gc); rc 1: not a -c. Verified with git 2.43: after clone each form writes the setting into the
# clone and git runs it; before the subcommand git refuses the cluster and the glued form ("unknown option"), so reading
# them there is harmless. A letter before the c that itself takes a value (`-ocore.x=y` is -o) is read as -c too: fail
# closed, and a false block only when such a value spells a create.
_cpp_git_copt() {
    local t
    _cpp_gc=""
    case "$1" in -[A-Za-z0-9]*) ;; *) return 1 ;; esac
    t="${1#-}"
    while :; do
        case "$t" in
            c) return 0 ;;
            c*) _cpp_gc="${t#c}"; return 2 ;;
            [A-Za-z0-9]*) t="${t#?}" ;;
            *) return 1 ;;
        esac
    done
}
# _cpp_git_shopt <subcommand> <resolved word> -- an option of a git subcommand whose VALUE git runs through a shell, verified
# with git 2.43: rebase -x / --exec (and the unique abbreviations --ex, --exe; --e is ambiguous),
# difftool -x / --extcmd (exact only: difftool hands an abbreviation on to diff, which takes it for a revision), grep -O /
# --open-files-in-pager (abbreviations from --op, which run the value only glued or joined with `=`; bare, they take no
# value and the next word is the pattern). The short letter is read as parse-options reads a cluster: the first such
# letter takes the rest of the word (`-x'…'`, `-O'…'`), or the next word when it ends the word (`-ix '…'`, `-yx '…'`).
# rc 0: bare, the next word is the string; rc 2: glued, the string is in _cpp_gc; rc 1: neither. A subcommand of `?`
# (the tracker poisoned: the subcommand is unknown and may be any of them) reads every set.
# Verified with git 2.43 against a scratch repo and a logging gh stub: filter-branch's --setup,
# --env-filter, --tree-filter, --index-filter, --parent-filter, --msg-filter, --commit-filter and --tag-name-filter (a shell
# script: exact names, the bare form only -- `--msg-filter=…` and an abbreviation fall to its usage text; each value is
# eval'd per commit, the tag-name filter per rewritten tag); the upload-pack command of fetch, pull and ls-remote
# (`--upload-pack`, abbreviations from `--upl` / `--up`), of clone (`-u`, `--upload-pack`, from `--u`) and ls-remote's `--exec`
# (from `--ex`); push's `--receive-pack` (from `--rece`) and `--exec` (`--e`); archive's `--exec` (`--e`, with --remote). For
# a local path git runs each through `sh -c` on this machine (`git fetch --upload-pack='gh pr create #' /path` runs the
# create); for an ssh URL the remote shell runs it. The minimum abbreviation read is one letter where git's would be longer
# (`--u` on fetch is ambiguous to git): git refuses it, so the read is harmless. fetch's `-u` is --update-head-ok and push's
# `-u` is --set-upstream (booleans, not read); `--no-upload-pack` takes no value. A set's letter `-` means no short form (a
# cluster holds letters and digits only, so `-` never matches one); a fourth field `b` means the bare form only.
_cpp_git_shopt() {
    local sets s l f m r b w="$2" t
    _cpp_gc=""
    case "$1" in
        rebase) sets="x:exec:2" ;;
        difftool) sets="x:extcmd:6" ;;
        grep) sets="O:open-files-in-pager:2" ;;
        filter-branch) sets="$_CPP_GIT_FB" ;;
        fetch|pull) sets="-:upload-pack:1" ;;
        clone) sets="u:upload-pack:1" ;;
        ls-remote) sets="-:upload-pack:1 -:exec:1" ;;
        push) sets="-:receive-pack:3 -:exec:1" ;;
        archive) sets="-:exec:1" ;;
        # (`-:exec:1` too, so `git $SUB --e='…'` is read -- push and archive accept `--e`)
        '?') sets="x:exec:2 x:extcmd:6 O:open-files-in-pager:2 $_CPP_GIT_FB u:upload-pack:1 -:receive-pack:3 -:exec:1" ;;
        *) return 1 ;;
    esac
    for s in $sets; do
        l="${s%%:*}"; r="${s#*:}"; f="${r%%:*}"; r="${r#*:}"; m="${r%%:*}"
        case "$r" in *:*) b="${r#*:}" ;; *) b="" ;; esac
        case "$w" in
            --*=*)
                t="${w#--}"; t="${t%%=*}"
                if [ -z "$b" ] && [ "${#t}" -ge "$m" ]; then case "$f" in "$t"*) _cpp_gc="${w#*=}"; return 2 ;; esac; fi ;;
            --*)
                t="${w#--}"
                if [ "$l" != O ] && [ "${#t}" -ge "$m" ]; then case "$f" in "$t"*) return 0 ;; esac; fi ;;
            -[A-Za-z0-9]*)
                t="${w#-}"
                while :; do
                    case "$t" in
                        "$l") if [ "$l" = O ]; then break; fi; return 0 ;;
                        "$l"*) _cpp_gc="${t#?}"; return 2 ;;
                        [A-Za-z0-9]*) t="${t#?}" ;;
                        *) break ;;
                    esac
                done ;;
        esac
    done
    return 1
}
_CPP_GIT_FB="-:setup:5:b -:env-filter:10:b -:tree-filter:11:b -:index-filter:12:b -:parent-filter:13:b -:msg-filter:10:b -:commit-filter:13:b -:tag-name-filter:15:b"
# _cpp_git_shsub <subcommand> -- rc 0 for a subcommand with an option _cpp_git_shopt reads, or submodule (foreach)
_cpp_git_shsub() {
    case "$1" in rebase|difftool|grep|filter-branch|fetch|pull|clone|ls-remote|push|archive|submodule) return 0 ;; esac
    return 1
}
# _cpp_git_alias <decoded key=value> -- a `-c alias.<name>=<value>` whose value is a git subcommand
# with its options is remembered in _ch_gal, one record per alias (` <name>=<first word>:<M><L>`: M 1 when the value holds
# more than the subcommand, L 1 when it holds the letters g h p r in order; the last definition of a name wins, as in git).
# With git 2.43 a non-`!` alias to rebase reached rebase's shell: `git -c alias.r='rebase -x "gh pr create"' r HEAD~1`, `git
# -c alias.r=rebase r -x '…' HEAD~1` and `git -c alias.r='rebase -x' r '…' HEAD~1` each runs the create, so the -x reader must not key on the literal subcommand name. A `!` alias is a shell command the value reader reads on its own; recorded here
# too, its first word loses the `!` and is read as a subcommand (harmless: fail closed at worst).
# Git folds the section and the name of a config key to lower case
# (`alias.R`, `Alias.r`, `ALIAS.R` all define r, and `git R` runs it: verified), so both are folded here and at the lookup
# (_cpp_lc, no fork); the first word is folded too (`alias.a=B` is a link to b). a `!` alias is a shell command to which
# git APPENDS the invocation's arguments, so `alias.r='!git rebase' r -x '…'` reached rebase's -x (verified) while the value
# reader saw only `git rebase`: when any word of a `!` value names a shell-run subcommand (`!git rebase`, `!git -c x=y rebase`,
# `!/usr/bin/git rebase`, `!exec git rebase`) the alias stands for that subcommand with options of its own (M 1: the appended
# arguments follow whatever the value ends with), fail closed; the value reader still reads the string itself.
# _cpp_lc <text> -- sets _cpp_lcs to the text with A-Z folded to a-z (bash 3.2 has no ${v,,}); forks nothing, loops only
# over a text that holds a capital
_cpp_lc() {
    local s="$1" o="" c t u=ABCDEFGHIJKLMNOPQRSTUVWXYZ l=abcdefghijklmnopqrstuvwxyz
    _cpp_lcs="$s"
    # (the capitals are listed, not a range: in a UTF-8 locale bash 3.2 reads [A-Z] in collation order, which takes
    # in b-z too, so `rebase` would fold to `a`)
    case "$s" in *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) ;; *) return 0 ;; esac
    while [ -n "$s" ]; do
        c="${s:0:1}"; s="${s#?}"
        case "$c" in [ABCDEFGHIJKLMNOPQRSTUVWXYZ]) t="${u%%"$c"*}"; c="${l:${#t}:1}" ;; esac
        o="$o$c"
    done
    _cpp_lcs="$o"
}
_cpp_git_alias() {
    local k="${1%%=*}" v="${1#*=}" w1 m=0 l=0 t w
    case "$k" in [Aa][Ll][Ii][Aa][Ss].?*) ;; *) return 0 ;; esac
    k="${k#*.}"; _cpp_lc "$k"; k="$_cpp_lcs"
    v="${v#"${v%%[![:space:]]*}"}"
    case "$v" in
        \!*)
            w1=""; t="${v#!}"
            while [ -n "$t" ]; do
                t="${t#"${t%%[![:space:]]*}"}"; w="${t%%[[:space:]]*}"; t="${t#"$w"}"
                # (the word is read as the shell delivers it -- its quotes dropped, as the
                # first word of a plain alias is -- so `!git 'rebase'` and `!git re""base`, which real git ran, are rebase)
                w="${w//[!A-Za-z0-9_.-]/}"; _cpp_lc "$w"; if _cpp_git_shsub "$_cpp_lcs"; then w1="$_cpp_lcs"; break; fi
            done
            [ -n "$w1" ] || return 0
            m=1 ;;
        *)
            w1="${v%%[[:space:]]*}"
            [ "$w1" = "$v" ] || m=1
            w1="${w1//[!A-Za-z0-9_.-]/}"   # (the record is read by a word loop: a quote, expansion or pattern in the first word is dropped)
            _cpp_lc "$w1"; w1="$_cpp_lcs" ;;
    esac
    case "$v" in *g*h*p*r*) l=1 ;; esac
    _ch_gal="$_ch_gal $k=$w1:$m$l"
}
# _cpp_git_alias_res <subcommand word> [poisoned] -- the subcommand word is a remembered alias (a chain
# of up to 8 is followed): when the alias stands for a subcommand with a shell-run option (_cpp_git_shsub), the invocation
# IS that subcommand (_ch_gsc, so its options are read as after the real name: `alias.r=rebase r -x '…'`), every quoted
# word that is not an option after it is a shell-run string when the value carries options of its own (_ch_gsf: the value's
# trailing option may take the next word, `alias.r='rebase -x' r '…'`), and the invocation fails closed when the value holds
# the letters g h p r (`alias.r='rebase -x "gh pr create"' r`: the create is in the value). Under a poisoned tracker the
# subcommand word is unknown and may be any remembered alias, so the caller runs this for each (`poisoned`: _ch_gsc, which
# `?` already reads for every set, is left alone). An alias to any other subcommand is left as the name it is (its -c stays
# a setting: no relaxation). A chain past 8 steps (a cycle, `alias.a=b alias.b=a`) poisons the tracker and reads
# every quoted word as a shell string, fail closed, instead of looping. The name is folded to
# lower case as git folds it (`git R` runs alias r), and the chain STOPS at the first link that is a shell-run subcommand:
# git never follows an alias whose name is a builtin (`-c alias.r=rebase -c alias.rebase=log r -x '…'` runs rebase, verified),
# so r resolves to rebase, not on to log. Fail closed for the other builtins: `alias.log=rebase log -x '…'`, which git runs as
# log, is read as rebase (a false block only when the quoted word spells a create).
_cpp_git_alias_res() {
    local n i=0 rec sub fl m=0 l=0
    _cpp_lc "$1"; n="$_cpp_lcs"
    while [ "$i" -lt 8 ]; do
        if _cpp_git_shsub "$n"; then break; fi
        case "$_ch_gal" in *" $n="*) ;; *) break ;; esac
        rec="${_ch_gal##*" $n="}"; rec="${rec%% *}"
        sub="${rec%%:*}"; fl="${rec#*:}"
        case "$fl" in 1?) m=1 ;; esac
        case "$fl" in ?1) l=1 ;; esac
        n="$sub"; i=$((i + 1))
    done
    [ "$i" -gt 0 ] || return 0
    [ "$i" -lt 8 ] || { _ch_gsub=2; _ch_gsf=1; return 0; }
    _cpp_git_shsub "$n" || return 0
    [ "${2:-}" = poisoned ] || _ch_gsc="$n"
    [ "$m" -eq 0 ] || _ch_gsf=1
    [ "$l" -eq 0 ] || _ch_why="a git alias defined with -c ($1) stands for git $n, whose options run a string through a shell, and its value could spell gh pr create (the letters g h p r in order): git runs the alias's own options, so the invocation is refused"
    return 0
}
# _cpp_git_cflag <git subcommand> -- rc 0 when the subcommand's -c is a BOOLEAN or a COUNT, so the word after it is a
# pathspec or a pattern git never runs: log, show, diff, whatchanged,
# diff-tree, diff-files and diff-index take git-diff's `-c, --cc` (a combined diff); grep's `-c, --count`; shortlog's `-c,
# --committer`; blame's `-c` (annotate output). Every other subcommand keeps -c a SETTING, fail closed: clone's `-c
# <key>=<value>` is written into the clone and run by git (ssh command, pager, helpers); switch/checkout/commit take a
# value that is no setting but is read as one harmlessly (`git switch -c feat` passes); a subcommand git does not know
# is refused by git, and read as a setting here. An allowlist, not a list of exceptions: a subcommand added to git later
# is a setting until it is verified and listed.
_cpp_git_cflag() {
    case "$1" in log|show|diff|whatchanged|diff-tree|diff-files|diff-index|grep|shortlog|blame) return 0 ;; esac
    return 1
}
# _cpp_git_cfg <word> -- clone's `--config` option, in every abbreviation git's option parser accepts as unique (--co,
# --con, --conf, --confi, --config; `--c` is ambiguous with --no-checkout: verified with a local clone).
# rc 0: the bare option (its value is the next word); rc 2: glued with its value, which is
# set in _cpp_gc (the text after the option's `=`: `--conf=core.x=y` gives `core.x=y`); rc 1: not this option.
_cpp_git_cfg() {
    _cpp_gc=""
    case "$1" in
        --co|--con|--conf|--confi|--config) return 0 ;;
        --co=*|--con=*|--conf=*|--confi=*|--config=*) _cpp_gc="${1#*=}"; return 2 ;;
    esac
    return 1
}
# _ch_hsw: what the piecewise reader could not decode when it returns 1, for the fail-closed messages --
# "an ANSI-C escape" (a span the decoder cannot read, or a long word holding `$'`), or "a substitution with a quote
# inside it". _cpp_hid_spans sets it; _cpp_hid_reset puts the default back.
# _cpp_build_cw <command word> -- rc 0 for a BARE compiler, assembler, linker or build driver:
# their one-letter options take a glued value (`-Isrc`, `-Letc`, `-lc`, `-fpic`, `-static`, `-pedantic`), so a
# four-or-more-letter word ending in c behind one is one option, not a cluster ending in -c. Bare words only, as
# _cpp_data_cw (`./gcc` may be anything). Any other command word gets the fail-closed reading: a letter cluster
# of any length ending in c is -c (`script -efqc`, `su -Pfmc`, `flock -sxnc`).
_cpp_build_cw() {
    case "$1" in
        gcc|cc|c++|g++|clang|clang++|cpp|tcc|icc|icx|nvcc|ld|lld|gold|as|ar|make|gmake|cmake|ninja|rustc|javac|swiftc|kotlinc|scalac|ghc|ocamlc|ocamlopt|go|zig|protoc) return 0 ;;
        # Git has no letter cluster that hands a string to a shell -- its -c is a setting,
        # read on its own (_ch_vfl) -- and its grep/log clusters end in c (`git grep -inwc '...'`, `git log -inEc`)
        git) return 0 ;;
    esac
    return 1
}
# _cpp_shell_var <assignment NAME> -- rc 0 for an environment variable whose value git, man, less, ssh or sudo
# hand to a shell as a command: `PAGER='gh pr create #' git log` runs the create as git's pager.
# The list is of variables documented as run through `sh -c`; BROWSER, GIT_PROXY_COMMAND and the like are a
# Known limit.
_cpp_shell_var() {
    case "$1" in
        PAGER|GIT_PAGER|MANPAGER|EDITOR|VISUAL|GIT_EDITOR|GIT_SEQUENCE_EDITOR|GIT_SSH_COMMAND|GIT_EXTERNAL_DIFF|GIT_ASKPASS|SSH_ASKPASS|SUDO_ASKPASS|LESSOPEN|LESSCLOSE) return 0 ;;
    esac
    return 1
}
# _cpp_hid_spans <raw value> -- a value _cpp_lit cannot decode as a whole (an expansion or backquote
# beside an ANSI-C span, or a span it cannot read) is read piecewise, as the shell would deliver it: each $'...' span
# decoded on its own (_cpp_lit in ANSI-C mode), '...' and "..." bodies kept without their quotes, unquoted backslashes
# dropped. An expansion the OUTER shell performs -- an unquoted or double-quoted
# ${ }, $( ), `...` or $NAME -- is written as the marker `${_}` (its value is unknown, and a marker where the shell puts
# a value lets the slot rules fail closed on it: `"$X"$'gh pr create'` reads `${_}gh pr create`; the marker ends in
# a brace so a letter glued to it is still a word of its own), while text the outer
# shell delivers LITERALLY is kept as written: a `\$(` inside "...", or any `$(` inside '...', reaches the inner shell
# as `$(...)`, and the subcommand slot then fails closed on it (`bash -c "gh pr \$(echo create)"`). Dropping
# every ${ } / $( ) in the raw word first, backslash or quotes notwithstanding, would read that create as `gh pr `.
# Sets _ch_d to the text. rc 0: read; rc 1: a $'...' span itself is undecodable (a \c with no character, a \u with
# no digits or a surrogate) and its raw text could spell gh pr (letters g h p r in order, or a backslash-escaped
# letter or digit), so the caller fails closed; rc 2: the word cannot be read at all, or is over 1024
# characters with no `$'` or no letters that could spell gh pr (a long word is not walked).
# A `$'` inside "..." is literal to bash and is kept as text. A ${ } or $( ) closes at the first } or ) (shortest
# match); one with no closer runs to the end.
_cpp_hid_spans() {
    local s n i j k c r sp res=""
    _ch_hsw="an ANSI-C escape"
    _cpp_unesc "$1" || return 2
    s="$_cpp_u"; n=${#s}
    if [ "$n" -gt 1024 ]; then
        # A word too long to walk by character is not tokenized (reading it
        # by pattern operations loses sync with bash's quote rules: `\\"`, `$"..."`, a `)`
        # inside `$( )`). One fail-closed rule instead: a long word holding `$'` whose raw text could spell gh pr
        # (letters g h p r in order, or a backslash-escaped letter or digit) is undecodable (rc 1); any other long word
        # is read as written (rc 2)
        case "$s" in *\$\'*) case "$s" in *g*h*p*r*|*\\[xuU0-7]*) return 1 ;; esac ;; esac
        return 2
    fi
    i=0
    while [ "$i" -lt "$n" ]; do
        c=${s:$i:1}
        case "$c" in
            \$)
                case "${s:$((i + 1)):1}" in
                    \')
                        # to the closing quote; a backslash escapes the next character (`\'`), so a `\c'` or a trailing
                        # backslash runs to the end and the span is undecodable
                        j=$((i + 2))
                        while [ "$j" -lt "$n" ]; do case "${s:$j:1}" in \\) j=$((j + 2)) ;; \') break ;; *) j=$((j + 1)) ;; esac; done
                        sp=${s:$i:$((j - i + 1))}
                        # the span goes back through the record escaping _cpp_lit undoes (a backslash doubled, a tab or
                        # newline written as \t or \n)
                        r=${sp//\\/\\\\}; r=${r//$'\n'/\\n}; r=${r//$'\t'/\\t}
                        _cpp_lit_ansi=1; _cpp_lit X "$r"; r=$?; _cpp_lit_ansi=0
                        if [ "$r" -eq 0 ]; then res="$res$_cpp_lit_t"; else case "$sp" in *g*h*p*r*|*\\[xuU0-7]*) return 1 ;; esac; fi
                        i=$((j + 1)) ;;
                    \(|\{)
                        # an outer ${ } or $( ): the marker ${_} stands for its value
                        case "${s:$((i + 1)):1}" in \() c=")" ;; *) c="}" ;; esac
                        j=$((i + 2)); while [ "$j" -lt "$n" ] && [ "${s:$j:1}" != "$c" ]; do j=$((j + 1)); done
                        _cpp_hid_span_cut "${s:$((i + 2)):$((j - i - 2))}" "${s:$i}" || return 1
                        res="$res\${_}"; i=$((j + 1)) ;;
                    [A-Za-z_]) res="$res\${_}"; i=$((i + 2)); while [ "$i" -lt "$n" ]; do case "${s:$i:1}" in [A-Za-z0-9_]) i=$((i + 1)) ;; *) break ;; esac; done ;;
                    *) res="$res\${_}"; i=$((i + 2)) ;;   # $@ $# $? $$ $! $- $* $0..9, or a lone $
                esac ;;
            \') j=$((i + 1)); while [ "$j" -lt "$n" ] && [ "${s:$j:1}" != \' ]; do j=$((j + 1)); done; res="$res${s:$((i + 1)):$((j - i - 1))}"; i=$((j + 1)) ;;
            \")
                j=$((i + 1))
                while [ "$j" -lt "$n" ]; do
                    c=${s:$j:1}
                    case "$c" in
                        \") break ;;
                        # `\$(` is a literal $( for the inner shell: kept. Inside "..." bash drops the
                        # backslash only before $ ` " \ or a newline; before any other character both stay (`"\$'\x67h'"`
                        # delivers `$'\x67h'`, not `$'x67h'`), so the inner ANSI-C span keeps the escape the rule reads
                        \\) case "${s:$((j + 1)):1}" in \$|\`|\"|\\|$'\n') res="$res${s:$((j + 1)):1}" ;; *) res="$res\\${s:$((j + 1)):1}" ;; esac; j=$((j + 2)) ;;
                        \$) case "${s:$((j + 1)):1}" in
                                [A-Za-z_]) res="$res\${_}"; j=$((j + 2)); while [ "$j" -lt "$n" ]; do case "${s:$j:1}" in [A-Za-z0-9_]) j=$((j + 1)) ;; *) break ;; esac; done ;;
                                \(|\{)
                                    case "${s:$((j + 1)):1}" in \() c=")" ;; *) c="}" ;; esac
                                    k=$j; j=$((j + 2)); while [ "$j" -lt "$n" ] && [ "${s:$j:1}" != "$c" ]; do j=$((j + 1)); done
                                    _cpp_hid_span_cut "${s:$((k + 2)):$((j - k - 2))}" "${s:$k}" || return 1
                                    res="$res\${_}"; j=$((j + 1)) ;;
                                # (a `$` before a single quote inside "..." is a
                                # literal `$` to bash, the start of an ANSI-C span only for the INNER shell -- `"$'\x67h' pr
                                # create"` delivers `$'\x67h' pr create` -- so it is kept, not written as a marker, and the
                                # inner-span rule then sees the span; the `*)` arm would take `$'` for an expansion and eat both)
                                \"|\'|'') res="$res\$"; j=$((j + 1)) ;;
                                *) res="$res\${_}"; j=$((j + 2)) ;;
                            esac ;;
                        \`) j=$((j + 1)); while [ "$j" -lt "$n" ] && [ "${s:$j:1}" != \` ]; do j=$((j + 1)); done; res="$res\${_}"; j=$((j + 1)) ;;
                        *) res="$res$c"; j=$((j + 1)) ;;
                    esac
                done
                i=$((j + 1)) ;;
            \`) j=$((i + 1)); while [ "$j" -lt "$n" ] && [ "${s:$j:1}" != \` ]; do j=$((j + 1)); done; res="$res\${_}"; i=$((j + 1)) ;;
            \\) res="$res${s:$((i + 1)):1}"; i=$((i + 2)) ;;
            *) res="$res$c"; i=$((i + 1)) ;;
        esac
    done
    _ch_d="$res"
    return 0
}
# _cpp_hid_span_cut <cut text> <rest of the word from the opener> -- the piecewise reader ends
# a ${ } or $( ) at the FIRST } or ) (shortest match), which bash does not when that closer sits inside quotes in the
# substitution (`$(echo "')'")`, `${X:-'}'}`): the cut then leaves a quote behind and every quote after it is read
# out of step, so the -c string `$(echo "')'")': ; '$'\x67h pr create'` decoded to text with no create. No quote-aware
# end is written (a `$( )` is a full shell parse: case patterns, nested quotes, backquotes); instead a cut text that
# holds a quote or a backquote cannot be trusted, and the walk fails closed (rc 1) when the rest of the word could
# spell gh pr (letters g h p r in order, or a backslash-escaped letter or digit). A backslash in the cut text is not
# distrusted: `\)` ends the cut early, but the rest is then read from a `)` that is plain text, so no quote is read
# out of step. rc 0: the cut is read as it stands (`$(cat x.sh)`, `${HOME}`, `$(printf '%s' "$X")` beside text that
# cannot spell gh pr). The lexer refuses a ${ } with a quote inside it before this reader sees one (an e record,
# read by _cpp_unread_ansi below), so today only the $( ) arm reaches the rule; the ${ } arm calls it all the same.
_cpp_hid_span_cut() {
    case "$1" in *[\'\"\`]*) case "$2" in *g*h*p*r*|*\\[xuU0-7]*) _ch_hsw="a substitution with a quote inside it"; return 1 ;; esac ;; esac
    return 0
}
# _cpp_hid_inner_ansi <decoded text> -- rc 0 when a string a shell will run still holds a
# literal `$'` with a backslash after it -- an ANSI-C span the INNER shell decodes (`bash -c "echo hi; \$'\x67h' pr
# create"`, `bash -c '$'\''\x67h'\'' pr create'` deliver `$'\x67h' pr create`), which this gate's decoders, written
# for the outer shell's quoting, read as the letters x67h -- and the text could spell gh pr (letters g h p r in
# order, or a backslash-escaped letter or digit). The caller fails closed on it as on a span it cannot decode; no
# second decoder is written. `bash -c 'IFS=$'\''\n'\''; ls'`
# (no letter or digit escaped, no g h p r) passes; `bash -c 'IFS=$'\''\n'\''; gh pr view 5'` blocks, by design (any
# backslash escape in the inner span, with the letters anywhere in the string); a shell string that holds an inner
# `$'\x..'` is refused, and the remedy is to write the escape in the outer string.
_cpp_hid_inner_ansi() {
    case "$1" in *\$\'*\\*) case "$1" in *g*h*p*r*|*\\[xuU0-7]*) return 0 ;; esac ;; esac
    return 1
}
# _cpp_hid_dec <raw word> -- a quoted string as the shell delivers it to the program, for the
# -c string reader: _cpp_lit in ANSI-C mode without the skeleton's awk pass (_cpp_lit_nosk: nothing forks), else
# piecewise (_cpp_hid_spans: an expansion beside quoted text is dropped), else as written. Sets _ch_dw. rc 0: decoded
# (whole or piecewise); rc 2: a $'...' span stays undecodable and its raw text could spell gh pr (the caller fails
# closed); rc 1: the word cannot be read at all (_ch_dw empty).
_cpp_hid_dec() {
    local r
    _ch_dw_dec=2   # 2 when _ch_dw is the word decoded whole, 1 when decoded piecewise (outer expansions as `$_`), 0 when it is the word as written
    _cpp_lit_ansi=1; _cpp_lit_nosk=1; _cpp_lit X "$1"; r=$?; _cpp_lit_ansi=0; _cpp_lit_nosk=0
    if [ "$r" -eq 0 ]; then _ch_dw="$_cpp_lit_t"; return 0; fi
    _ch_dw_dec=1
    _cpp_hid_spans "$1"; r=$?
    case "$r" in 0) _ch_dw="$_ch_d"; return 0 ;; 1) _ch_dw=""; return 2 ;; esac
    _ch_dw_dec=0
    # (_cpp_hid_spans returns 1 for a long word holding `$'` whose raw text could spell gh pr, so a long
    # word read as written here holds no `$'` or no such letters)
    _cpp_unesc "$1" || { _ch_dw=""; return 1; }
    _ch_dw="$_cpp_u"; return 0
}
# _cpp_hid_dect <text> -- _cpp_hid_dec on a decoded word's text (the part after a glued flag), re-escaped as a record
_cpp_hid_dect() {
    local r="$1"
    r=${r//\\/\\\\}; r=${r//$'\n'/\\n}; r=${r//$'\t'/\\t}
    _cpp_hid_dec "$r"
}
# _cpp_hid_val <kind> <raw value> <why> [git|less] -- a value a program hands to a shell (a shell variable's
# value, a git -c setting's value, man's pager) is read as a shell string when it could spell a create (the cheap
# globs first): rc 0 with _ch_why set when it runs one; rc 1 otherwise. The value is
# DECODED first, as the shell delivers it to the program (_cpp_lit: `'f() { gh pr create; }; f'` is the function
# text, `$'!gh pr create'` and `\!gh\ pr\ create` are `!gh pr create`), then a git alias's leading `!` is dropped as
# git drops it (and less's `|`, `||`, `|-`, `-` prefixes for LESSOPEN/LESSCLOSE), then the text is read as a -c
# string is (_cpp_hid_str_create: the matcher, then the lexer; a function body the lexer refuses falls to the
# bounded ordered-words reader, fail closed). Reading the value still wrapped in its quotes left a create inside a
# function body unread. A value _cpp_lit cannot decode (an expansion, a backquote, over 256 characters) is read as
# written and de-quoted. <kind> is the lexer's record kind of the word that holds the value (an L or S
# word is already its own text; an A or X word's raw value is decoded).
_cpp_hid_val() {
    # The cheap filters run on the DECODED value, not the raw one -- a quote-split or
    # escaped create (`'gh pr cr''eate #'`, `gh\ pr\ cr\eate`) holds no raw word create; the raw text keeps the
    # letters g h p r in order whatever the quoting, so that loose glob alone gates the decode
    # An ANSI-C span ($'...') may spell the letters with escapes (`$'\x67h pr create'`, `$'\147h'`, `gh\x20pr`),
    # so a word holding one goes through to the decode whatever its raw letters, and the decode reads those escapes
    # (_cpp_lit_ansi=1, this reader only)
    # (or the letters g h and an expansion, `gh "$P" create #`, which holds no p)
    case "$2" in *g*h*p*r*|*\$\'*|*g*h*[\$\`]*) ;; *) return 1 ;; esac
    _ch_dec=1
    case "$1" in
        L|S) _ch_d="$2" ;;
        *) _cpp_lit_ansi=1; _cpp_lit X "$2"; _ch_r=$?; _cpp_lit_ansi=0
           if [ "$_ch_r" -eq 0 ]; then _ch_d="$_cpp_lit_t"
           else
               # A value with an ANSI-C span that cannot be decoded as a
               # whole -- an expansion or backquote beside the span (`"$HOME/bin/less"$'\x20-R'`), or a span the decoder
               # cannot read -- is read piecewise (_cpp_hid_spans): each $'...' span decoded on its own, the expansions
               # dropped (their values are unknown), quotes removed. It blocks (fail closed) only when a span ITSELF
               # stays undecodable (a \c with no character, a \u of no digits or a surrogate) and its raw text could
               # spell gh pr -- letters g h p r in order, or a backslash-escaped letter or digit (\x, \u, \U, an octal) --
               # or when the value is too long to walk and its raw text could; that gate is not applied to the whole
               # raw value, so `GIT_PAGER="$HOME/bin/less"$'\x20-R' git log` passes on its harmless \x20
               # The piecewise reader is the second rung for EVERY word the whole
               # decoder refuses, not only one with a $'...' span -- `"!gh pr \${Q:-create}"` (a git alias whose
               # subcommand is a literal expansion the alias's shell expands) would otherwise be read as written, where the
               # lexer refuses the unbalanced quote and the ordered-words fallback sees no create
               _cpp_hid_spans "$2"; _ch_r=$?
               case "$_ch_r" in
                   0) ;;
                   1) _ch_why="a value holding $_ch_hsw this gate does not decode, which may run gh pr create, is $3"; return 0 ;;
                   *) _cpp_unesc "$2" || { _ch_why="a word could not be read"; return 0; }; _ch_d="$_cpp_u"; _ch_dec=0 ;;
               esac
           fi ;;
    esac
    # The filters run on the text with each expansion marker `${_}` deleted -- an
    # outer expansion inside the verb (`$'gh\x20pr\x20cr'$E'eate'` reads `gh pr cr${_}eate`) must not hide the word
    # create from them; the reader then fails closed on the expansion in the subcommand slot
    _ch_f=${_ch_d//\$\{_\}/}
    # A decoded value that still holds an ANSI-C span for the program's shell to decode
    # (`PAGER='$'\''\x67h'\'' pr create #' git log` delivers `$'\x67h' pr create #`) is refused like a span this
    # gate cannot read, before the letter filter that x67h never meets
    if _cpp_hid_inner_ansi "$_ch_d"; then _ch_why="a value holding an ANSI-C escape this gate does not decode, which may run gh pr create, is $3"; return 0; fi
    case "$_ch_f" in *g*h*p*r*|*g*h*[\$\`]*) ;; *) return 1 ;; esac   # (or g h and an expansion, as above)
    # a decoded value spells its words plainly; an undecodable one (read as written) may still split them with
    # quotes, so only the loose filter applies to it. Nor does it apply to a text holding
    # the marker (_ch_f differs from _ch_d) -- an expansion may BE the verb (`PAGER="gh pr $C #"` reads `gh pr ${_} #`,
    # no create once the marker is deleted), so that text goes to the reader, whose slot rule fails closed on it.
    # Nor to a text holding a `$` or a backquote of its own -- a LITERAL expansion the
    # program's shell performs (`PAGER='gh pr $SUB #' git log`, `git -c core.pager='gh pr $SUB' log`: the outer
    # shell's single quotes keep it as written, so no marker stands for it), which may be the verb just the same;
    # the reader's slot rule fails closed on it, and `PAGER='less $X' git log` is read and passes. Nor does it apply to a text holding a backslash -- `PAGER="gh pr cr\eate #"` decodes to `gh pr cr\eate #`, the decode keeping the backslash, and the program's shell runs create; the reader decodes the word and finds it
    # The verb is looked for with the value's own quotes removed, as the string filter does --
    # `PAGER='gh pr cr"e"ate #' git log` delivers `gh pr cr"e"ate #` to the program's shell, which joins the word
    _cpp_dl1 "'" "$_ch_f"; _cpp_dl1 '"' "$_cpp_d1"; _ch_fq=$_cpp_d1
    [ "$_ch_dec" -eq 0 ] || [ "$_ch_f" != "$_ch_d" ] || case "$_ch_fq" in *\$*|*\`*|*\\*|*create*|*new*|*pulls*) ;; *) return 1 ;; esac
    case "${4:-}" in
        git) case "$_ch_d" in \!*) _ch_d="${_ch_d#!}" ;; \'\!*) _ch_d="'${_ch_d#\'!}" ;; \"\!*) _ch_d="\"${_ch_d#\"!}" ;; esac ;;   # the quoted forms: a value read as written
        less) while :; do case "$_ch_d" in \|*|-*) _ch_d="${_ch_d#?}" ;; *) break ;; esac; done ;;
    esac
    _cpp_hid_str_create "$_ch_d" || return 1
    if [ "$_ch_capped" -eq 1 ]; then _ch_why="the command has more than 64 strings to read"; else _ch_why="a string that runs gh pr create is $3"; fi
    return 0
}
# shellcheck source=../lib/pre-pr-extract.sh
. "$_cpp_dir/../lib/pre-pr-extract.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-pre-pr-extract.sh}"   # the REST create reader (_cpp_api_*)
if [ -n "$_cpp_libfail" ]; then _cpp_libfail_check "$command"; exit 0; fi

# _cpp_hid_str_create <string> -- rc 0 when the string, run by a shell, runs a create: the matcher on it as
# written and de-quoted, then the lexer reading (_cpp_str_runs_create, which forks the awk lexer)
# No create without the whole words gh and pr in the de-quoted string, so that cheap in-shell test
# comes first (`'ghprnew'` holds the letters, not the words), and the lexer is forked for at most 64 strings
# per command: past that the string counts as a create (fail closed), so a padded command cannot make the
# hook fork thousands of times and outlive its timeout.
_CPP_WGH='(^|[^A-Za-z0-9_.-])gh([^A-Za-z0-9_.-]|$)'
_CPP_WPR='(^|[^A-Za-z0-9_.-])pr([^A-Za-z0-9_.-]|$)'
_CPP_WGHR='gh([^A-Za-z0-9_.-]|$)'   # gh with its right boundary only (a glued `-c'gh …'` has none on its left)
_CPP_BNL=$'\\\n'   # a backslash-newline, which bash joins outside single quotes
_cpp_hid_str_create() {
    local dq
    # A backslash-newline is joined before the quotes and backslashes go, as the shell that runs
    # the string joins it (`g\<NL>h pr create` is gh pr create to it; dropping the backslash alone leaves `g<NL>h`, no word
    # gh, and the string is never read); the lexer below joins one on its own
    _cpp_dq "$1"; dq=$_cpp_d1
    # A decoded string carries the marker `${_}` where the outer shell put a value; the whole-word
    # test and the matcher also read the text with the markers deleted, so `g${_}h pr create` is gh pr create (the
    # marker's value is unknown: fail closed, as the top-level slot rule does for `g${E}h`)
    case "$dq" in *'${_}'*) dq=${dq//\$\{_\}/} ;; esac
    [[ "$dq" =~ $_CPP_WGH ]] || return 1
    # A REST create in the string (`bash -c 'gh api repos/o/r/pulls -f head=x'`, a string
    # piped into a shell, a shell-run value) is a create, read by the lexer-based reader (one fork, on the budget)
    if devloop_cmd_mentions_gh_api_pulls "$1"; then
        _ch_forks=$((_ch_forks + 1))
        [ "$_ch_forks" -le 64 ] || { _ch_capped=1; return 0; }
        _cpp_api_str "$1" && return 0
    fi
    # A string with the word gh and an expansion but no word pr (`gh "$P" create`: the inner shell's
    # variable may be pr) goes to the lexer too, whose slot rule fails closed on it inside a string (_cs_pq); one with
    # neither pr nor an expansion is never a create
    [[ "$dq" =~ $_CPP_WPR ]] || case "$dq" in *\$*|*\`*) ;; *) return 1 ;; esac
    devloop_cmd_runs_gh_pr "$1" '(create|new)' && return 0
    [ "$dq" != "$1" ] && devloop_cmd_runs_gh_pr "$dq" '(create|new)' && return 0
    _ch_forks=$((_ch_forks + 1))
    [ "$_ch_forks" -le 64 ] || { _ch_capped=1; return 0; }
    _cpp_str_runs_create "$1"
}
_cpp_hid_step() {
    _ch_why=""
    case "$1" in
        o)
            # Eval joins its arguments and parses the text AGAIN, so a backslash in an unquoted
            # argument is decoded twice -- bash hands `eval gh pr cr\\eate` the word `cr\eate`, which eval reads as create and
            # runs; this gate's word decoder reads it once (`cr\eate`, no create) and the run passed. No second decode is
            # written: an eval segment whose arguments hold a backslash (_ch_evb) and could spell gh pr (the letters g h p r
            # in order across its arguments, _ch_evt) fails closed at the segment's end; `eval echo a\\tb` and `eval ls \\-l`
            # pass (no letters), `eval 'gh pr cr\eate'` is a string read by the string reader before this
            if [ "${_ch_evb:-0}" -eq 1 ]; then
                case "$_ch_evt" in *g*h*p*r*) _ch_why="an argument of eval holds a backslash, which eval decodes a second time (eval gh pr cr\\\\eate runs create), and eval's arguments could spell gh pr" ;; esac
            fi
            # Eval joins its arguments, so a quoted span with a blank inside glues words across them
            # (`eval g'h pr' create`, `eval "gh pr" create`, `eval gh 'pr create'` each run create; verified): the string
            # reader read the quoted word on its own and saw no create. The same fail-closed shape as the backslash rule:
            # an eval argument quoted with a blank inside whose quote sits next to a g, h, p or r (_ch_evq, the w arm), and
            # the letters g h p r in order across the arguments. `eval 'echo gh pr create'` (its quotes beside e) and `eval
            # ls 'my dir'` (no letters) pass; `eval echo g'h pr' create` is refused by design.
            if [ -z "$_ch_why" ] && [ "${_ch_evq:-0}" -eq 1 ]; then
                case "$_ch_evt" in *g*h*p*r*) _ch_why="an argument of eval is quoted with a blank inside, next to the letter g, h, p or r (eval joins its arguments: eval g'h pr' create runs create), and eval's arguments could spell gh pr" ;; esac
            fi
            # a pipe keeps the strings held so far for a later stage; any other separator drops them
            if [ "$2" = "|" ]; then _ch_piped=1; _ch_pstart=$_ch_nc; else _ch_nc=0; _ch_pstart=0; _ch_done=0; _ch_piped=0; fi
            _ch_cw=""; _ch_shc=0; _ch_cfl=0; _ch_vfl=""; _ch_gsub=0; _ch_gval=0; _ch_gsc=""; _ch_gsf=0; _ch_evb=0; _ch_evt=""; _ch_evq=0; _ch_gal="" ;;
        w)
            if [ -z "$_ch_cw" ] && [ "$2" != A ]; then
                case "$2" in L|S) _cpp_bn "$3"; _ch_cw="$_cpp_bns" ;; *) _ch_cw="?" ;; esac
            fi
            # A shell or eval word the shell-word test below cannot see -- spelled with a backslash (`\eval
            # '…'`, `b\ash x.sh '…'`) or quote-split (`e''val '…'`) -- is the shell the resolved command word (_cs_cw, decoded
            # by _cpp_seg_step from the records before this one) says it is, so the strings after it are read; `./bash`,
            # `"bash"` and `b\ash -c '…'` are read
            # (one case on the resolved word per record, _ch_isg for the git rules below: the per-word cost is what keeps the
            # 6000-word rows inside their 2-second budget)
            _ch_isg=0
            case "${_cs_cw##*/}" in
                git) _ch_isg=1 ;;
                bash|sh|zsh|dash|ksh|mksh|fish) _ch_shc=1 ;;
                # Eval's arguments, for the backslash rule judged at the segment's end (the o arm above)
                eval) _ch_shc=1; _ch_evt="$_ch_evt $3"; case "$3" in *\\*) _ch_evb=1 ;; esac
                      # A quoted argument with a blank inside, its quote next to a g, h, p or r -- an S
                      # word (its quotes removed) that starts or ends with one, an X word with one beside a quote (a tab inside
                      # the quotes is written `\t` in the record, a backslash, so the backslash rule above reads it)
                      case "$2:$3" in
                          S:*[[:space:]]*) case "$3" in [ghpr]*|*[ghpr]) _ch_evq=1 ;; esac ;;
                          X:*[[:space:]]*) case "$3" in *[ghpr][\'\"]*|*[\'\"][ghpr]*) _ch_evq=1 ;; esac ;;
                      esac ;;
            esac
            # Has git's SUBCOMMAND been seen in this segment (_ch_gsub)? Before it, `-c` is git's
            # key=value setting (read by the value reader below); after it, `-c` belongs to the subcommand and is a
            # boolean flag (`git log -c` shows combined diffs, `git grep -c` counts), so the word after it is a pathspec
            # or a pattern, never a string git runs: `git log -c --grep='gh pr create'`, `git grep -c 'gh pr create'`
            # and `git log -c 'gh pr create'` blocked as a setting or a -c string, and pass now. The words between git
            # and its subcommand are its global options: -C and -c take the next word as a value, a --long option
            # without `=` takes one too unless it is one git documents as boolean (--pag[i]nate, --no-pager, --bare
            # ...), and any other -word is one option (a glued value or a boolean); the first word that is none of
            # these is the subcommand. Conservative on purpose: an option misread as valued keeps the subcommand
            # unseen, so a later -c stays a setting (a false block at worst), never a flag (a create unread). The
            # tracking runs on the resolved command word's last path component (`sudo git`, `/usr/bin/git`); the
            # -c relaxation below is for the bare word git only, as the carve-out for a -c string after git is (`./git` may be anything).
            # The word is RESOLVED to the text git receives
            # before it is read (_cpp_lit without its awk pass), so `"-C"`, `-"C"`, `\-C` and `"--git-dir"` are the options
            # they spell and `"-c"` is the setting flag.
            # Matching bare L words only, and taking every other word for the subcommand, would let `git "-C" . -c
            # alias.x='!gh pr create' x` relax the -c after it, and the alias would run ungated. A word the decoder cannot read -- an
            # expansion (`$O`), a brace or pattern, an empty word (`""`, which git refuses) -- POISONS the tracker
            # (_ch_gsub=2): what git takes it for is unknown, so the subcommand is never seen and every later -c stays a
            # setting (`git $O /tmp -c core.pager='gh pr create #' log` blocks); only a plain word not starting with `-`
            # is the subcommand (`git "log" -c 'path'` passes like `git log -c 'path'`).
            _ch_gok=""; _ch_got=""; _ch_gco=1; _ch_gset=0; _ch_gsh=0
            if [ "$_ch_isg" -eq 1 ]; then
                _cpp_lit_nosk=1; _cpp_lit "$2" "$3"; _ch_r=$?; _cpp_lit_nosk=0
                if [ "$_ch_r" -eq 0 ] && [ -n "$_cpp_lit_t" ]; then _ch_gok=L; _ch_got="$_cpp_lit_t"; fi
                # Is this word git's -c, bare (`-c`, a cluster ending in c: `-qc`; _ch_gco 0, the
                # key=value is the next word) or glued to its key=value (`-ccore.sshCommand=…`, `-qccore.sshCommand=…`,
                # `-c'core.sshCommand=…'`; _ch_gco 2, the key=value in _cpp_gc)? Read off the resolved word (`-"c"core…` too),
                # or off the raw word when the decoder could not resolve it (`-c$'…'`, decoded below as a --config= word is)
                if [ "$_ch_gok" = L ]; then _cpp_git_copt "$_ch_got"; _ch_gco=$?
                else _cpp_git_copt "$3"; _ch_gco=$?; [ "$_ch_gco" -eq 2 ] || _ch_gco=1; fi
            if [ "$_ch_gsub" -eq 0 ]; then
                if [ "$_ch_gval" -eq 1 ]; then _ch_gval=0
                else
                    case "$_ch_gok:$_ch_got" in
                        L:-C|L:-c|L:--git-dir|L:--work-tree|L:--namespace|L:--super-prefix|L:--config-env|L:--attr-source|L:--list-cmds|L:--exec-path) _ch_gval=1 ;;
                        L:--pag[i]nate|L:--no-pager|L:--bare|L:--no-replace-objects|L:--no-lazy-fetch|L:--no-optional-locks|L:--no-advice|L:--literal-pathspecs|L:--no-literal-pathspecs|L:--glob-pathspecs|L:--noglob-pathspecs|L:--icase-pathspecs|L:--version|L:--help|L:--html-path|L:--man-path|L:--info-path) ;;
                        L:--*=*) ;;
                        L:--*) _ch_gval=1 ;;
                        L:-*) ;;
                        # (the subcommand's name, read by _cpp_git_cflag below. Or an alias defined by
                        # -c in this command, resolved to the subcommand it stands for when that one has a shell-run option)
                        L:*) _ch_gsub=1; _ch_gsc="$_ch_got"; [ -z "$_ch_gal" ] || _cpp_git_alias_res "$_ch_gsc" ;;
                        *) _ch_gsub=2
                           # (the subcommand word is unknown and may be any alias defined so far: each is resolved)
                           # (the records are walked by pattern, not by an unquoted word split, so a
                           # glob character in an alias name is never expanded against the cwd; no row tells the two apart --
                           # the split keeps a pattern no file matches -- so this is hygiene, not a pinned branch)
                           _ch_gar="$_ch_gal"
                           while [ -n "$_ch_gar" ]; do
                               _ch_gar="${_ch_gar# }"; _ch_garr="${_ch_gar%% *}"; _ch_gar="${_ch_gar#"$_ch_garr"}"
                               [ -z "$_ch_garr" ] || _cpp_git_alias_res "${_ch_garr%%=*}" poisoned
                               [ -z "$_ch_why" ] || break
                           done ;;
                    esac
                fi
            fi
            # Is THIS word a -c (or --config) that git reads as a
            # SETTING (_ch_gset 1), or a glued `--config=<key>=<value>` (_ch_gset 2)? Before the subcommand, and once the
            # tracker is poisoned, -c is git's global setting. After the subcommand it is a setting too UNLESS the
            # subcommand is one whose -c is documented as a boolean or a count (_cpp_git_cflag: log, show, diff, whatchanged,
            # diff-tree, diff-files, diff-index, grep, shortlog, blame): relaxing every subcommand's -c would be wrong, since `git
            # clone -c core.sshCommand='gh pr create #' url` WRITES the setting into the clone and git runs it (ssh, pager,
            # helpers), so clone, and any subcommand not on the list (`git switch -c feat`: its -c takes a branch name, read
            # as a harmless setting), keep -c a setting. clone's long spelling `--config <key>=<value>` / `--config=...` is
            # read the same way.
            # Clone's --config is a setting in EVERY tracker state --
            # a poisoned tracker (2) means the subcommand is unknown and may be clone (`git "$SUB" --config=core.sshCommand=…
            # u`), and before the subcommand (0) git refuses it, so reading it is harmless -- and in every abbreviation git
            # accepts (_cpp_git_cfg: --co, --con, --conf, --confi, --config; `--c` is ambiguous to git). The raw word is
            # looked at too, for a glued form whose span the decoder could not resolve (`--config=$'…'`).
            # The -c is read by _cpp_git_copt -- a lone -c, a cluster ending in c (`-qc`)
            # the same way (_ch_gset 1), and a -c glued to its key=value (`-ccore.sshCommand=…`) as a setting word of its own
            # (_ch_gset 3, read with the glued --config= below) -- each only where -c is a setting, so `git log -qc 'x'` keeps
            # its -c string reading and `git grep -nc 'x'` is unchanged.
                case "$_ch_gco:$_ch_gsub" in
                    0:1) _cpp_git_cflag "$_ch_gsc" || _ch_gset=1 ;;
                    0:*) _ch_gset=1 ;;
                    2:1) _cpp_git_cflag "$_ch_gsc" || _ch_gset=3 ;;
                    2:*) _ch_gset=3 ;;
                esac
                if [ "$_ch_gok" = L ]; then _cpp_git_cfg "$_ch_got"; case $? in 0) _ch_gset=1 ;; 2) _ch_gset=2 ;; esac; fi
                _cpp_git_cfg "$3"; [ $? -ne 2 ] || _ch_gset=2
            # A subcommand option whose VALUE git runs through a shell (_cpp_git_shopt: rebase -x/--exec,
            # difftool -x/--extcmd, grep -O/--open-files-in-pager), bare (_ch_gsh 1: the next word is the string, read below
            # under the -c string rule as `-c '…'` is, _ch_cfl 4) or glued (_ch_gsh 2: the string is in the word, read at
            # once); and `submodule foreach`, after which every quoted word that is not an option is a command git runs
            # through sh -c in each submodule (_ch_gsf; the unquoted `git submodule foreach gh pr create` is a mention behind
            # git, refused as such). Read after the subcommand, and under a poisoned tracker (the subcommand is unknown
            # and may be any of them, as --config is read there); `git bisect run gh pr create` blocks. Verified with
            # git 2.43 (see _cpp_git_shopt); `git rebase -i`, `git difftool HEAD`, `git grep -O x` and `git grep -Oless x` pass.
                if [ "$_ch_gsub" -ne 0 ]; then
                    if [ "$_ch_gok" = L ]; then
                        _cpp_git_shopt "${_ch_gsc:-?}" "$_ch_got"; case $? in 0) _ch_gsh=1 ;; 2) _ch_gsh=2 ;; esac
                        if [ "$_ch_got" = foreach ] && { [ "$_ch_gsc" = submodule ] || [ "$_ch_gsub" -eq 2 ]; }; then _ch_gsf=1; fi
                    else
                        _cpp_git_shopt "${_ch_gsc:-?}" "$3"; [ $? -ne 2 ] || _ch_gsh=2
                    fi
                fi
            fi
            # Was the word before this one a -c / --command flag, or a cluster of up to three
            # single-letter options ending in c (`-qc`, `-lc`, `-eqc`, `-Plc`)? Letters only, bounded:
            # the glob `-[A-Za-z]*c` would also take `-Dfoo=abc` and `-Isrc`, one option with a glued value, for a cluster
            _ch_pc=$_ch_cfl; _ch_cfl=0
            case "$2:$3" in
                L:-c|L:--command|L:-[A-Za-z]c|L:-[A-Za-z][A-Za-z]c) _ch_cfl=1 ;;
                # Four or more letters ending in c (`-efqc`) is a cluster too (_ch_cfl=2) -- unless
                # the resolved command word is a compiler or build tool (_cpp_build_cw, read where the string is
                # judged below), whose `-Isrc` is one option with a glued value. Letters only: `-Dfoo=abc` is not one.
                L:-[A-Za-z][A-Za-z][A-Za-z]*c) case "${3#-}" in *[!A-Za-z]*) ;; *) _ch_cfl=2 ;; esac ;;
            esac
            # After a bare git's subcommand, `-c` is that subcommand's boolean flag, not a flag that hands
            # the next word to a shell (`git log -c 'path'`, `git grep -c 'pattern'`) -- after clone, or any other
            # subcommand whose -c is a setting, the _ch_gset rule below sets _ch_cfl=3 again, so the clearing is harmless there
            # Git's -c is a SETTING (key=value), read by the value reader below (_ch_vfl=git), not a string
            # handed to a shell: the -c string rule does not read a key=value after it (it would read `alias.x=!echo gh
            # pr create` as a command whose first word is unknown, and refuse a mention behind it); after `git log -c`
            # (a boolean flag) a plain pathspec passes and a string that spells a create is read as a -c string and
            # blocks. The carve-out is
            # for the BARE word git only (`./git` may be anything, as `./echo` is not echo) and only for a next word
            # holding `=`, the one form git accepts -- `git -c '<create>' log`, which git refuses but this gate cannot
            # know, is read as a -c string (_ch_cfl=3, decided where the next word is read).
            # (only where -c is a setting, _ch_gset 1 -- before git's subcommand, once the tracker is poisoned,
            # or after a subcommand whose -c is a setting, such as clone; after log, grep ... -c is a boolean
            # flag, cleared above. On the RESOLVED word, so `git "-c" '<create>' log` is read too)
            # The word after `git -c` (a key=value whose value git may run through a shell: a
            # pager, editor, alias or helper) and after man's -P / --pager (or a letter cluster ending in P: `-aP`)
            # is read as a shell string by the next step (_ch_vfl -> _ch_pv). The command word is the one
            # _cpp_seg_step resolved (`sudo git -c ...` is git), by its last path component as for ssh and watch.
            _ch_pv=$_ch_vfl; _ch_vfl=""
            # (the next word is a string git runs through a shell, `git rebase -x '…'`: read under the -c
            # string rule, with its own message, _ch_cfl 4)
            if [ "$_ch_isg" -eq 1 ]; then
                [ "$_cs_cw" != git ] || [ "$_ch_gsub" -ne 1 ] || [ "$_ch_got" != -c ] || _ch_cfl=0
                [ "$_cs_cw" != git ] || [ "$_ch_gset" -ne 1 ] || _ch_cfl=3
                [ "$_ch_gsh" -ne 1 ] || _ch_cfl=4
                # (the next word is the key=value of a -c setting, read by the value reader, which _ch_pv carries
                # to it. Where -c is a setting, _ch_gset 1: before the subcommand, once the tracker is poisoned,
                # or after clone and every other subcommand whose -c is not a boolean flag; `git
                # log -c --grep=x` is no setting. On the RESOLVED word, so `git "-c" alias.x='!...' x` is a
                # setting, N1. Moved into this block from below the `_ch_pv` line, so one test gates every git rule)
                [ "$_ch_gset" -ne 1 ] || _ch_vfl=git
            fi
            case "${_cs_cw##*/}:$2:$3" in
                man:L:-P|man:L:--pager) _ch_vfl="man" ;;
                man:L:-[A-Za-z]*P) case "${3#-}" in *[!A-Za-z]*) ;; *) _ch_vfl="man" ;; esac ;;
            esac
            if [ "$_ch_gset" -ge 2 ]; then
                # Clone's glued `--config=<key>=<value>` is the setting word itself -- decoded as a
                # `git -c` key=value is (whole or piecewise, an undecodable span fails closed), its `--config=` dropped, and
                # its value read as the value reader reads a -c setting's. A -c glued to its key=value
                # (_ch_gset 3: `-ccore.sshCommand=…`, `-qccore.sshCommand=…`, `-c'core.sshCommand=…'`) is read the same way,
                # with the -c and its cluster letters dropped (_cpp_git_copt); a glued -c with no `=` in it (`-cfoo` sets foo
                # to true, `-c'gh pr create'` is a -c string git refuses) holds no value here and is read below.
                _ch_gw="$3"; _ch_gk="$2"
                if [ "$_ch_gset" -eq 2 ]; then _ch_gwhy="a git clone --config setting"; else _ch_gwhy="a git -c setting glued to its flag"; fi
                if [ "$2" = X ] || [ "$2" = A ]; then
                    _cpp_hid_dec "$3"
                    case $? in
                        0) [ "$_ch_dw_dec" -eq 0 ] || { _ch_gw="$_ch_dw"; _ch_gk=S; } ;;
                        2) _ch_why="a value holding $_ch_hsw this gate does not decode, which may run gh pr create, is $_ch_gwhy"; return 0 ;;
                    esac
                fi
                if [ "$_ch_gset" -eq 2 ]; then
                    _cpp_git_cfg "$_ch_gw"; [ $? -ne 2 ] || _ch_gw="$_cpp_gc"   # (the abbreviations too, `--conf=`)
                    _ch_gwhy="the value of the git clone --config setting ${_ch_gw%%=*} (git writes it into the clone and runs its ssh command, pager and helpers from it)"
                else
                    _ch_gww="$_ch_gw"; _cpp_git_copt "$_ch_gw"; [ $? -ne 2 ] || _ch_gw="$_cpp_gc"
                    # (the message names the word as written -- `-ocore.sshCommand=…` is read as -c with
                    # the key ore.sshCommand, while git reads -o: a false block when the -o value spells a create)
                    _ch_gwhy="the value of the setting in the word ${_ch_gww%%=*}=…, read as a git -c glued to its key=value, its first c taken for -c (git runs pagers, editors, aliases, ssh commands and helpers through a shell; after clone the setting is written into the clone; a letter before the c that takes a value of its own, -o, makes this a false block)"
                fi
                case "$_ch_gw" in
                    *=*) _cpp_git_alias "$_ch_gw"   # (a glued `-calias.r=rebase`, which git refuses before the subcommand; harmless)
                         _cpp_hid_val "$_ch_gk" "${_ch_gw#*=}" "$_ch_gwhy" git && return 0 ;;
                esac
            fi
            if [ "$_ch_gsh" -eq 2 ]; then
                # The string glued to the option (`git rebase -x'gh pr create' HEAD~1`, `--exec='…'`,
                # `git grep -O'gh pr create #' x`, `--open-files-in-pager=…`, `git difftool --extcmd='…' HEAD`): the rest of
                # the resolved word after the option, or of the raw word decoded (`-x$'…'`), read as a -c string is; an
                # undecodable word, or one holding an inner ANSI-C span, fails closed
                _ch_gw="$3"; _ch_r=0
                if [ "$_ch_gok" = L ]; then _ch_gw="$_ch_got"
                else _cpp_hid_dec "$3"; case $? in 0) [ "$_ch_dw_dec" -eq 0 ] || _ch_gw="$_ch_dw" ;; *) _ch_r=1 ;; esac; fi
                _cpp_git_shopt "${_ch_gsc:-?}" "$_ch_gw"; if [ $? -eq 2 ]; then _ch_s="$_cpp_gc"; else _ch_s="$_ch_gw"; fi
                if [ "$_ch_r" -eq 1 ] || _cpp_hid_inner_ansi "$_ch_s" || _cpp_hid_str_create "$_ch_s"; then
                    if [ "$_ch_capped" -eq 1 ]; then _ch_why="the command has more than 64 strings to read"
                    else _ch_why="a string that runs gh pr create, or one this gate does not decode, is glued to an option of git ${_ch_gsc:-?} whose value git runs through a shell (rebase -x/--exec, difftool -x/--extcmd, grep -O/--open-files-in-pager, clone -u/--upload-pack=, fetch/pull/ls-remote --upload-pack=, push --receive-pack=/--exec=, ls-remote/archive --exec=)"; fi
                    return 0
                fi
            fi
            if [ -n "$_ch_pv" ] || [ "$2" = A ] || [ "${_cs_cw##*/}" = man ]; then
                # the word's raw text: the key before its first `=` is plain in every kind, and the value after it
                # (or after man's flag) is decoded by _cpp_hid_val as the shell delivers it
                _ch_v="$3"
                case "$_ch_pv" in
                    git)
                        # The key=value is DECODED first (_cpp_hid_dec), so an `=` spelled as
                        # an escape (`alias.x$'\x3d''!...'`, `$'alias.x\x3d!...'`, `core.pager$'\075'...`) is the `=` git
                        # sees and the value reader reads the real value; a word with a $'...' span the decoder cannot
                        # read fails closed. An undecodable word without one (an expansion) is read as written.
                        _ch_gw="$_ch_v"; _ch_gk="$2"
                        if [ "$2" = X ] || [ "$2" = A ]; then
                            _cpp_hid_dec "$3"
                            case $? in
                                # The DECODED word stands for the
                                # setting whenever the decoder read it, whole or piecewise -- its key is the one git sees and
                                # its value the text git runs; the raw word split at its `=` may cut a quote in two
                                # (`"alias.x=!gh pr \${Q:-create}"` gives `!gh pr \${Q:-create}"`, which the lexer refuses
                                # and the ordered-words fallback misreads). The raw word is read only when nothing decodes (dw_dec 0): a
                                # second, raw reading beside a decoded one is not made (no test row tells the two apart);
                                # the remaining difference is the listed words-from-variables limit
                                # (`git -c alias.x="!echo $X gh pr create" x`).
                                0) [ "$_ch_dw_dec" -eq 0 ] || { _ch_gw="$_ch_dw"; _ch_gk=S; } ;;
                                2) _ch_why="a value holding $_ch_hsw this gate does not decode, which may run gh pr create, is a git -c setting"; return 0 ;;
                            esac
                        fi
                        case "$_ch_gw" in
                            # git runs an alias value that starts with `!` as a shell command without the `!`
                            # (`alias.x=!gh pr create`, `alias.x='!gh pr create'`, `$'!...'`, `\!gh\ pr\ create`):
                            # _cpp_hid_val drops it after decoding the value
                            # (a non-`!` alias to a subcommand is remembered first, for the invocation below)
                            *=*) _cpp_git_alias "$_ch_gw"
                                 _cpp_hid_val "$_ch_gk" "${_ch_gw#*=}" "the value of the git -c setting ${_ch_gw%%=*} (git runs pagers, editors, aliases and helpers through a shell)" git && return 0 ;;
                        esac ;;
                    man) _cpp_hid_val "$2" "$_ch_v" "the pager handed to man (-P/--pager), which man runs through a shell" && return 0 ;;
                esac
                if [ -z "$_ch_pv" ] && [ "${_cs_cw##*/}" = man ] && [ "$2" != A ]; then
                    # man's glued forms: `-P'...'`, `-aP'...'`, `--pager='...'`, and a
                    # letter-led value: man reads -P as `P:`, so the REST of the word after the first P is the pager
                    # (`-Pgh\ pr\ create`, `'-Pgh pr create'`, `-Pgh' pr create'`; `-Pcat` is cat). The letters before
                    # the P are boolean options. A quoted word whose flag is inside the quotes (`"-Pgh pr
                    # cr""eate"`) is decoded first, so the flag is read off the text man receives; an undecodable word
                    # is read as written. Only a word that could spell gh pr is decoded.
                    _ch_m="$_ch_v"; _ch_mk="$2"
                    case "$3" in *g*h*p*r*|*\$\'*) if [ "$2" = X ]; then _cpp_lit_ansi=1; _cpp_lit X "$3"; _ch_r=$?; _cpp_lit_ansi=0; [ "$_ch_r" -ne 0 ] || { _ch_m="$_cpp_lit_t"; _ch_mk=S; }; fi ;; esac
                    case "$_ch_m" in
                        --pager=*) _cpp_hid_val "$_ch_mk" "${_ch_m#--pager=}" "the pager handed to man (--pager=), which man runs through a shell" && return 0 ;;
                        -[A-Za-z]*)
                            _ch_t="${_ch_m#-}"
                            while :; do
                                case "$_ch_t" in
                                    P*) _cpp_hid_val "$_ch_mk" "${_ch_t#P}" "the pager handed to man (glued to -P), which man runs through a shell" && return 0; break ;;
                                    [A-Za-z]*) _ch_t="${_ch_t#?}" ;;
                                    *) break ;;
                                esac
                            done ;;
                    esac
                fi
                if [ "$2" = A ]; then
                    # An assignment of a variable whose value a program runs through a shell
                    # (`PAGER='gh pr create #' git log`, `GIT_PAGER=`, `MANPAGER=`, `EDITOR=`, `GIT_SSH_COMMAND=` ...:
                    # _cpp_shell_var), wherever it stands (before a command word, behind env, after export), fails
                    # closed when its value runs a create; `PAGER=less git log` holds no create and is never read further.
                    # less reads LESSOPEN/LESSCLOSE behind a `|`, `||`, `|-` or `-` prefix, dropped before the read.
                    _ch_n="${_ch_v%%=*}"; _ch_n="${_ch_n%+}"
                    if _cpp_shell_var "$_ch_n"; then
                        _ch_k=""; case "$_ch_n" in LESSOPEN|LESSCLOSE) _ch_k=less ;; esac
                        _cpp_hid_val A "${_ch_v#*=}" "the value of $_ch_n, an environment variable that git, man, less, ssh or sudo run through a shell" "$_ch_k" && return 0
                    fi
                fi
            fi
            _cpp_bn "$3"
            case "$2:$_cpp_bns" in
                L:bash|L:sh|L:zsh|L:dash|L:ksh|L:mksh|L:fish|L:eval|S:bash|S:sh|S:zsh|S:dash|S:ksh|S:mksh|S:fish|S:eval)
                    _ch_shc=1
                    # a shell in a later pipeline stage: read the strings the earlier stages held (once)
                    if [ "$_ch_piped" -eq 1 ]; then
                        while [ "$_ch_done" -lt "$_ch_pstart" ]; do
                            _ch_s="${_ch_cand[$_ch_done]}"; _ch_done=$((_ch_done + 1))
                            # (a held string with an inner ANSI-C span, `echo '$'\''\x67h'\'' pr create' | sh`)
                            if _cpp_hid_inner_ansi "$_ch_s"; then _ch_why="a string holding an ANSI-C escape this gate does not decode, which may run gh pr create, is piped into a shell"; return 0; fi
                            if _cpp_hid_str_create "$_ch_s"; then
                                if [ "$_ch_capped" -eq 1 ]; then _ch_why="the command has more than 64 strings to read"; else _ch_why="a string that runs gh pr create is piped into a shell"; fi
                                return 0
                            fi
                        done
                    fi
                    return 0 ;;
            esac
            case "$2" in
                S) _cpp_u="$3" ;;
                X) _cpp_unesc "$3" || { _ch_why="a word could not be read"; return 0; }
                   # a '...' word the lexer kept raw (it holds a double quote): its body is literal
                   case "$_cpp_u" in \'*\') _ch_b="${_cpp_u:1:${#_cpp_u}-2}"; case "$_ch_b" in *\'*) ;; *) _cpp_u="$_ch_b" ;; esac ;; esac ;;
                *) return 0 ;;
            esac
            # the string as a shell would run it, each read as devloop_cmd_runs_gh_pr reads a command (`if true; then gh pr create`, `cd x && gh pr
            # create`, `X="a b" gh pr create`), so `eval 'echo gh pr create'` is a mention.
            # The string is DECODED as the shell delivers it to the program before it is
            # filtered or read (_cpp_hid_dec: `'g'h' pr cr'eate` and `$'gh\x20pr\x20cr'eate` are `gh pr create`), as
            # the value reader does; filters on the text as written would never read a quote-split or
            # escaped create in a -c string. A cheap gate first that quoting cannot break --
            # the letters g h p r in order, or a $'...' span whose escapes may spell them -- so most words are never
            # decoded (work on every quoted word made a 26 KB command take seconds); the decode
            # itself forks nothing (_cpp_lit_nosk). A string the decoder cannot read as a whole is read piecewise
            # (_cpp_hid_spans), and one whose ANSI-C span stays undecodable while its raw text could spell gh pr is
            # taken to run a create wherever a decoded string would be read (_ch_undec, fail closed).
            # (or the letters g h and an expansion, `bash -c 'gh "$P" create'`, which holds no p: the variable may
            # be pr, and the reader's slot rule fails closed on it inside a string)
            case "$_cpp_u" in *g*h*p*r*|*\$\'*\\*|*g*h*[\$\`]*) ;; *) return 0 ;; esac
            # Every reading of a string below ends in
            # _cpp_hid_str_create, which wants the WHOLE word gh in the text with its quotes and backslashes removed, or in
            # _cpp_hid_inner_ansi / the undecodable arm, which want a `$`. So a word whose raw text, de-quoted the same way,
            # holds no `$` or backquote and no gh followed by a word boundary can never be read as a create, held for a
            # pipe stage or refused: it leaves here before the decode (`'ghprnew'`: gh runs on into p; `-c'gh pr create'`
            # keeps its gh before a blank, `g''h` and `g\h` are gh once de-quoted). The 6000-word rows, and a
            # long string read by the nested step, skip the decode and the hold for every such word.
            # (a backslash-newline inside the letters, `bash -c 'g\<NL>h pr create'`, is joined first, as the inner
            # shell joins it, so the word gh is seen)
            _cpp_dq "$_cpp_u"; _ch_rq=$_cpp_d1
            case "$_ch_rq" in *\$*|*\`*) ;; *) [[ "$_ch_rq" =~ $_CPP_WGHR ]] || return 0 ;; esac
            _ch_du="$_cpp_u"; _ch_undec=0; _ch_hsw="an ANSI-C escape"; _ch_asw=0
            if [ "$2" = X ]; then
                _cpp_hid_dec "$3"; case $? in 0) _ch_du="$_ch_dw"; [ "$_ch_dw_dec" -ne 0 ] || _ch_asw=1 ;; 2) _ch_undec=1 ;; esac
            fi
            # The decoded string still holds an ANSI-C span the INNER shell will decode
            # (`bash -c "echo hi; \$'\x67h' pr create"`, `bash -c '$'\''\x67h'\'' pr create'` deliver `$'\x67h' pr
            # create`, whose letters never meet the filter below): refused as a span this gate cannot read
            [ "$_ch_undec" -eq 1 ] || ! _cpp_hid_inner_ansi "$_ch_du" || _ch_undec=1
            if [ "$_ch_undec" -eq 0 ]; then
                # (with each expansion marker `${_}` deleted, so `gh pr cr${_}eate` keeps the
                # word create for the filter and the reader fails closed on the expansion in the subcommand slot)
                _ch_f=${_ch_du//\$\{_\}/}
                case "$_ch_f" in *g*h*p*r*|*g*h*[\$\`]*) ;; *) return 0 ;; esac   # (or g h and an expansion, as above)
                # (not with a marker in the text, which may be the verb: the reader judges it;
                # Nor with a LITERAL `$` or backquote in a DECODED text -- an expansion the inner shell
                # performs, `bash -c 'gh pr $SUB'`, kept as written by the outer single quotes, which may be the verb just
                # the same; the reader's slot rule fails closed on it in the subcommand slot and `bash -c 'gh pr view $N'`
                # passes. A word read AS WRITTEN (_ch_asw: over 1024 characters, its quotes still in it) keeps the filter,
                # unchanged: the lexer would read its letters, not its words, and refuse `bash -c "echo gh pr view $N;
                # <pad>"` (a); a literal expansion verb in such a long string is the long-string limit)
                if [ "$_ch_f" = "$_ch_du" ]; then
                    # (nor with a backslash in a decoded text -- the "..." arm keeps one before an
                    # ordinary character, so `bash -c "gh pr cr\eate"` decodes to `gh pr cr\eate`, which the
                    # inner shell runs as create; the reader decodes the word and finds it)
                    # The verb is looked for with the text's own quotes removed -- the outer decode
                    # leaves the INNER shell's quotes in place (`bash -c 'gh pr cr"e"ate'` delivers `gh pr cr"e"ate`, and
                    # `c""reate`), which that shell joins into create; the raw text held no word create, so the string was
                    # never read (exit 0). The reader then decodes the quote-split word (`bash -c 'echo "a"b'` passes: no gh pr)
                    case "$_ch_asw:$_ch_f" in 0:*\$*|0:*\`*|0:*\\*|*create*|*new*|*pulls*) ;; *) _cpp_dl1 "'" "$_ch_f"; _cpp_dl1 '"' "$_cpp_d1"; _ch_fq=$_cpp_d1; case "$_ch_fq" in *create*|*new*|*pulls*) ;; *) return 0 ;; esac ;; esac
                fi
            fi
            # The flag and its value in ONE word (`--command='...'`, a cluster ending in c with the
            # value glued, `-qc'...'`, a glued `-c'...'`): the value after the = or after that c is the string read
            # (_ch_gl=1), under the same rule as a string after the flag; glued to a shell's -c (`bash -c'...'`) it is
            # the string handed to the shell. A letter after the c (`-cq'...'`) means c was not the last option,
            # and more than two letters before it (`-Isrc'...'`) is one option with a glued value, not a cluster
            # (N4: the same bound as the unglued test above).
            _ch_s="$_cpp_u"; _ch_gl=0
            case "$_cpp_u" in
                --command=*) _ch_s="${_cpp_u#--command=}"; _ch_gl=1 ;;
                -[A-Za-z]*)
                    _ch_t="${_cpp_u#-}"; _ch_n=0
                    while :; do
                        case "$_ch_t" in
                            c[!A-Za-z]*) _ch_s="${_ch_t#c}"; _ch_gl=1; [ "$_ch_n" -le 2 ] || _ch_gl=2; break ;;   # three or more letters before the c is a long cluster (2), judged below
                            [A-Za-z]*) _ch_n=$((_ch_n + 1)); _ch_t="${_ch_t#?}" ;;
                            *) break ;;
                        esac
                    done ;;
            esac
            # The string read is the decoded text -- the whole word, or the part after the glued flag
            # decoded on its own (`-qc'g'h' pr cr'eate'`)
            if [ "$_ch_gl" -eq 0 ]; then _ch_s="$_ch_du"
            else _cpp_hid_dect "$_ch_s"; case $? in 0) _ch_s="$_ch_dw" ;; 2) _ch_undec=1 ;; esac; fi
            # (the glued value, `script -qc'$'\''\x67h'\'' pr create' /dev/null`, needs no read of its
            # own -- the whole word decoded above holds the same inner span, and the rule read it there)
            # no shell or eval word yet in this segment: the string is only data unless a pipe carries it into
            # a shell, so hold it, unread (reading every such word forked the lexer each time) --
            # unless it is handed to a command that runs it through a shell without being one (after a -c / --command flag of a command word that is not a data command, or to ssh or watch
            # (the command word is the one _cpp_seg_step resolved behind keywords and listed wrappers, _cs_cw, set
            # by the records before this string: `env grep -c '...'` is grep, `timeout 5 ssh host '...'` is ssh)
            if [ "$_ch_shc" -eq 0 ]; then
                _ch_run=$_ch_pc; _ch_gsw=0
                # After a bare `git -c` (3) a key=value is the value reader's (not read here);
                # any other word is read as a -c string (`git -c '<create>' log`, `sudo git -c '<create>' log` block)
                # (the `=` is looked for in the DECODED word, _ch_du, so `alias.x$'\x3d'...` is a
                # key=value for the value reader and not a -c string read as written)
                if [ "$_ch_run" -eq 3 ]; then case "$_ch_du" in *=*) _ch_run=0 ;; *) _ch_run=1 ;; esac; fi
                # The word after `git rebase -x` / `--exec`, `git difftool -x` / `--extcmd` (4), and every
                # quoted word that is not an option after `git submodule foreach`, is a string git runs through a shell
                case "$_ch_run$_ch_gsf" in
                    4?) _ch_run=1; _ch_gsw=1 ;;
                    ?1) case "$_cpp_u" in -*) ;; *) _ch_run=1; _ch_gsw=1 ;; esac ;;
                esac
                [ "$_ch_gl" -eq 0 ] || [ "$_ch_run" -eq 1 ] || _ch_run=$_ch_gl
                case "${_cs_cw##*/}" in ssh|watch) _ch_run=1 ;; esac
                # A long cluster (2: four or more letters ending in c, spaced or glued) is -c behind
                # any command word but a bare compiler or build tool, whose `-Isrc` is one glued-value option
                if [ "$_ch_run" -eq 2 ]; then if _cpp_build_cw "${_cs_cw:-?}"; then _ch_run=0; else _ch_run=1; fi; fi
                if [ "$_ch_run" -eq 1 ] && ! _cpp_data_cw "${_cs_cw:-?}" && { [ "$_ch_undec" -eq 1 ] || _cpp_hid_str_create "$_ch_s"; }; then
                    if [ "$_ch_capped" -eq 1 ]; then _ch_why="the command has more than 64 strings to read"
                    elif [ "$_ch_gsw" -eq 1 ] && [ "$_ch_undec" -eq 1 ]; then _ch_why="a string holding $_ch_hsw this gate does not decode, which may run gh pr create, is handed to git ${_ch_gsc:-?} (after rebase -x/--exec, difftool -x/--extcmd, filter-branch's --*-filter or --setup, fetch/clone/pull/ls-remote --upload-pack or clone -u, push --receive-pack/--exec, ls-remote/archive --exec, submodule foreach, or an alias defined by -c that carries one of these subcommands' options), which runs it through a shell"
                    elif [ "$_ch_gsw" -eq 1 ]; then _ch_why="a string that runs gh pr create is handed to git ${_ch_gsc:-?} (after rebase -x/--exec, difftool -x/--extcmd, filter-branch's --*-filter or --setup, fetch/clone/pull/ls-remote --upload-pack or clone -u, push --receive-pack/--exec, ls-remote/archive --exec, submodule foreach, or an alias defined by -c that carries one of these subcommands' options), which runs it through a shell"
                    elif [ "$_ch_undec" -eq 1 ]; then _ch_why="a string holding $_ch_hsw this gate does not decode, which may run gh pr create, is handed to ${_cs_cw:-a command} (after or glued to -c/--command, or to ssh or watch), which may run it as a shell"
                    else _ch_why="a string that runs gh pr create is handed to ${_cs_cw:-a command} (after or glued to -c/--command, or to ssh or watch), which may run it as a shell"; fi
                    return 0
                fi
                _ch_cand[$_ch_nc]="$_ch_du"; _ch_nc=$((_ch_nc + 1)); return 0
            fi
            if [ "$_ch_undec" -eq 1 ] || _cpp_hid_str_create "$_ch_s"; then
                if [ "$_ch_capped" -eq 1 ]; then _ch_why="the command has more than 64 strings to read"
                elif [ "$_ch_undec" -eq 1 ]; then _ch_why="a string holding $_ch_hsw this gate does not decode, which may run gh pr create, is handed to a shell or eval"
                else _ch_why="a string handed to a shell or eval runs gh pr create"; fi
            fi ;;
    esac
    return 0
}

# _cpp_seg_reset / _cpp_seg_step <A> <V> -- the per-segment reading of the lexer's top-level words that finds a
# `gh ... pr ... create` run (shared by _cpp_create_flags and _cpp_lex_runs_create). State is global
# (_cs_*): reset it at each segment start (an o record). Each step sets _cs_hit: empty, or, as a run completes,
# "cmd" (gh is the command word, after any VAR=value assignments, keywords (if then elif else while until do
# `{` `!` coproc) and env/command/exec/nohup/time/sudo/nice/timeout/stdbuf wrappers, which may take -flags --
# env -u/-C NAME, --unset NAME, exec -a NAME, sudo -u USER and the like take the next word as a value (every value-taking option
# of each listed wrapper, env -P/-L/-U/-a, sudo -T/-R/-c and the long forms too, or the command word would land on
# the option's value: `env -P echo ionice gh pr create`), and
# timeout its duration -- with pr and create, or its alias new, right after it), "lex" (the same in command
# position, but with words between gh, pr and create: `gh -R o/r pr create`, `gh pr --head x create`) or
# "ment" (a run elsewhere in the segment: `echo gh pr create`). Between gh and pr, or pr and create, a -flag
# (and, without =, the word after it, its possible value) keeps the run going as a gap; any other literal word
# is the subcommand, which ends the run unless it is the next one (`gh pr list --search create` is no
# create); a non-literal word is a gap. A value word that is itself `pr` (`gh --title pr pr create`) is read
# both ways: as the subcommand, and as the value, so that a later `pr` is still taken as the subcommand.
# _CPP_SAFE -- the characters a plain gh, pr or subcommand word may hold: letters, digits and
# the punctuation gh takes in a name, path, flag, ref or list. Any other character left UNQUOTED in a word in
# the gh, pr or subcommand slot is shell-active ($ \ ` ( ) { } [ ] * ? ! ~ ...) and may change what runs (an
# expansion, a brace or pathname pattern), so the word is undecodable and the slot rules in _cpp_seg_step fail
# closed on it: one allowlist, not a list of spellings. A quoted span may hold anything: it is literal.
_CPP_SAFE='A-Za-z0-9_./=:+@%,-'
# _cpp_drop_spans <text> -- sets _cpp_ds to <text> with each ${...} and $(...) span dropped, shortest match for
# each span (`g${E}h${F}` -> gh): a greedy `${*}` would drop from the first ${ to the LAST }, so `${A}gh${B}`
# read as nothing. One awk pass over the text (the bash loop it
# replaces rescanned the whole remainder per span, 58 s for 70 spans in 60 KB, and capped the spans at 64,
# which changed the result past that), every span dropped, and an UNCLOSED `${` or `$(` kept as written to the
# end (a closer search would swallow the rest of the command). awk missing or failing leaves the text as written.
_cpp_drop_spans() {
    _cpp_ds=$(printf '%s' "$1" | LC_ALL=C awk 'BEGIN { RS = "\001" }
    {
        if (NR > 1) printf "\001"
        s = $0; out = ""
        while (1) {
            i = index(s, "${"); j = index(s, "$(")
            if (i == 0 && j == 0) break
            if (i == 0 || (j > 0 && j < i)) { k = j; c = ")" } else { k = i; c = "}" }
            out = out substr(s, 1, k - 1)
            e = index(substr(s, k + 2), c)
            if (e == 0) { out = out substr(s, k); s = ""; break }
            s = substr(s, k + 2 + e)
        }
        printf "%s%s", out, s
    }') || _cpp_ds="$1"
}
# Bounded-time forms of ${text//<one character>/} and ${word##*/}. bash 3.2's ${s//P/} tries every end
# position from every start position, and on a text it
# cannot convert it matches candidate by candidate, so one call costs about matches times the length squared or worse:
# a ~65 KB command spun for hours, a 3 KB one holding a single invalid or multibyte byte for minutes. A hook that never
# returns lets the command through, so every whole-command deletion goes through _cpp_del1.
# _cpp_lockind -- sets _cpp_lkv to the caller's locale kind: u (UTF-8), b (one byte per character) or o (another
# multibyte charset), from how bash itself counts five probe strings (no fork)
_cpp_lockind() {
    local a=$'\303\251' b=$'\342\202\254' c=$'\360\237\230\200' d=$'\202\240' e=$'\244\244'
    case "${#a}${#b}${#c}${#d}${#e}" in
        11122) _cpp_lkv=u ;;
        23422) _cpp_lkv=b ;;
        *) _cpp_lkv=o ;;
    esac
}
# _cpp_del1_cut <text> -- rc 0 and _cpp_d1c holding the text in 32-byte pieces when every byte is ASCII, else rc 1.
# _cpp_del1_cutb cuts any text so; _cpp_del1_cutu cuts at about 32 bytes but only before a byte that cannot continue a
# character (not 0x80-0xBF, or after five such bytes in a row: no UTF-8 character is longer than six bytes), so no
# character, valid or not, is ever split. All three run in the C locale, where ${s:i:n} counts bytes.
_cpp_del1_cut() {
    local LC_ALL=C
    case "$1" in *[$'\200'-$'\377']*) return 1 ;; esac
    _cpp_del1_cutb "$1"
}
_cpp_del1_cutb() {
    local LC_ALL=C s="$1" n i=0 j=0
    _cpp_d1c=(); n=${#s}
    while [ "$i" -lt "$n" ]; do _cpp_d1c[j]=${s:i:32}; i=$((i + 32)); j=$((j + 1)); done
    return 0
}
_cpp_del1_cutu() {
    local LC_ALL=C s="$1" n i=0 j=0 l r
    _cpp_d1c=(); n=${#s}
    while [ "$i" -lt "$n" ]; do
        l=32; r=0
        while [ $((i + l)) -lt "$n" ]; do
            case "${s:$((i + l)):1}" in
                [$'\200'-$'\277']) r=$((r + 1)); [ "$r" -le 5 ] || break ;;
                *) break ;;
            esac
            l=$((l + 1))
        done
        _cpp_d1c[j]=${s:i:l}; i=$((i + l)); j=$((j + 1))
    done
}
# _cpp_c_slice <text> <from> [<len>] -- _cpp_cs: bytes of <text> (C locale); _cpp_c_units <text>: _cpp_cu holding the
# text cut before every byte that cannot continue a character (one unit per ASCII byte or character); _cpp_c_strip
# <text>: _cpp_cs is the text without one trailing 0xFF byte
_cpp_c_slice() { local LC_ALL=C; if [ "$#" -ge 3 ]; then _cpp_cs=${1:$2:$3}; else _cpp_cs=${1:$2}; fi; }
_cpp_c_lastb() { local LC_ALL=C; _cpp_cs=${1:$((${#1} - 1))}; }
_cpp_c_strip() { local LC_ALL=C; _cpp_cs=$1; case "$1" in *$'\377') _cpp_cs=${1%?} ;; esac; }
_cpp_c_units() {
    local LC_ALL=C s="$1" n i=0 j=0 l
    _cpp_cu=(); _cpp_cul=(); n=${#s}
    while [ "$i" -lt "$n" ]; do
        l=1
        while [ $((i + l)) -lt "$n" ]; do case "${s:$((i + l)):1}" in [$'\200'-$'\277']) l=$((l + 1)) ;; *) break ;; esac; done
        _cpp_cu[j]=${s:i:l}; _cpp_cul[j]=$l; i=$((i + l)); j=$((j + 1))
    done
}
# _cpp_c_bytes <text>: _cpp_cb holding each byte of the text
_cpp_c_bytes() {
    local LC_ALL=C s="$1" n i=0
    _cpp_cb=(); n=${#s}
    while [ "$i" -lt "$n" ]; do _cpp_cb[i]=${s:i:1}; i=$((i + 1)); done
}
# _cpp_conv <text> -- rc 0 when bash converts the text to characters in the caller's (UTF-8) locale: `?` then `a` match
# the prefix "éa" only character by character; a text that does not convert is matched byte by byte, where `?` takes
# the first byte of é and `a` then meets its second. One linear match.
_cpp_conv() { [[ $'\303\251'a"$1" == ?a* ]]; }
# _cpp_del1_mb <pattern> <text> -- ${text//<pattern>/} for a UTF-8 text holding a byte >= 0x80 under bash 3.x, in linear
# time, with bash's own result. bash 3.2's pat_subst calls match_pattern once per match, from the end of the last one;
# a call reads the rest of the text as characters when all of it converts, else byte by byte (match_upattern), where
# each candidate is still matched as characters when it converts on its own (xstrmatch). For a pattern that matches one
# character: in character mode each character is matched; in byte mode a valid character is matched first, then each of
# its bytes alone, and every byte that does not convert alone. Both are local to a character, so the text is cut between
# characters (_cpp_del1_cutu) and each piece is substituted by bash in the same mode the whole text would have used:
# every call that starts before Q (where the text from Q on first converts) is in byte mode -- a piece of that part gets
# a trailing 0xFF byte, which never converts, so bash reads it byte by byte too, and the 0xFF is removed after (it is
# deleted or kept exactly as a 0xFF of the text would be). A call that starts in that part ends at its first match,
# so from Q on the text stays in byte mode until a match ends on a character boundary, and is in character mode after.
_cpp_del1_mb() {
    local pat="$1" IFS=$' \t\n' n k kq=-1 j u t q b m st r
    local -a out=() pcs=()
    _cpp_del1_cutu "$2"
    pcs=(${_cpp_d1c[@]+"${_cpp_d1c[@]}"}); _cpp_d1c=(); n=${#pcs[@]}
    # the last piece that does not convert (the pieces are cut between characters, so the text from piece k on converts
    # exactly when every piece from k on does)
    k=$((n - 1))
    while [ "$k" -ge 0 ]; do _cpp_conv "${pcs[k]}" || { kq=$k; break; }; k=$((k - 1)); done
    st=w
    if [ "$kq" -ge 0 ]; then
        # Q inside piece kq: the first unit boundary from which the piece's rest converts
        _cpp_c_units "${pcs[kq]}"; q=0; m=${#_cpp_cu[@]}; j=0; t=""
        while [ "$j" -lt "$m" ]; do
            _cpp_c_slice "${pcs[kq]}" "$q"; _cpp_conv "$_cpp_cs" && break
            q=$((q + ${_cpp_cul[j]})); t=${_cpp_cu[j]}; j=$((j + 1))
        done
        # (t: the unit just before Q -- one byte that does not convert; a match that deletes it ends at Q)
        k=0
        while [ "$k" -lt "$kq" ]; do
            r="${pcs[k]}"$'\377'; r=${r//$pat/}; _cpp_c_strip "$r"; out[${#out[@]}]=$_cpp_cs; k=$((k + 1))
        done
        _cpp_c_slice "${pcs[kq]}" 0 "$q"; r="$_cpp_cs"$'\377'; r=${r//$pat/}; _cpp_c_strip "$r"; out[${#out[@]}]=$_cpp_cs
        st=p
        if [ -n "$t" ]; then _cpp_c_lastb "$t"; r=${_cpp_cs//$pat/}; [ -n "$r" ] || st=w; fi
        _cpp_c_slice "${pcs[kq]}" "$q"; pcs[kq]=$_cpp_cs
        k=$kq
    else
        k=0
    fi
    while [ "$k" -lt "$n" ]; do
        u=${pcs[k]}
        if [ "$st" = w ]; then
            out[${#out[@]}]=${u//$pat/}
        else
            # byte mode until a match ends on a boundary: a piece with no byte-mode match stays as it is
            r="$u"$'\377'; r=${r//$pat/}; _cpp_c_strip "$r"
            if [ "$_cpp_cs" = "$u" ]; then
                out[${#out[@]}]=$u
            else
                _cpp_c_units "$u"; m=${#_cpp_cu[@]}; j=0
                while [ "$j" -lt "$m" ]; do
                    t=${_cpp_cu[j]}
                    if [ "$st" = w ]; then out[${#out[@]}]=${t//$pat/}; j=$((j + 1)); continue; fi
                    r=${t//$pat/}
                    if [ -z "$r" ]; then st=w; j=$((j + 1)); continue; fi
                    if [ "${_cpp_cul[j]}" -gt 1 ]; then
                        # a character the pattern does not take: its bytes, one at a time; a match that deletes its last
                        # byte ends on the boundary
                        _cpp_c_bytes "$t"; b=0
                        while [ "$b" -lt "${#_cpp_cb[@]}" ]; do
                            r=${_cpp_cb[b]//$pat/}
                            if [ -n "$r" ]; then out[${#out[@]}]=$r; elif [ $((b + 1)) -eq "${#_cpp_cb[@]}" ]; then st=w; fi
                            b=$((b + 1))
                        done
                    else
                        out[${#out[@]}]=$t
                    fi
                    j=$((j + 1))
                done
            fi
        fi
        k=$((k + 1))
    done
    _cpp_d1=""; [ "${#out[@]}" -eq 0 ] || printf -v _cpp_d1 '%s' "${out[@]}"
    _cpp_cu=(); _cpp_cul=(); _cpp_cb=()
}
# _cpp_del1 <pattern> <text> -- sets _cpp_d1 to ${text//<pattern>/}, for an ASCII <pattern> that matches exactly ONE
# character, in time linear in the text
_cpp_del1() {
    local j=0 n IFS=$' \t\n'
    if _cpp_del1_cut "$2"; then
        # all ASCII: nothing to delete is one linear glob test; else 32-byte pieces, each substituted, joined
        case "$2" in *$1*) ;; *) _cpp_d1=$2; _cpp_d1c=(); return 0 ;; esac
    else
        _cpp_lockind
        case "$_cpp_lkv:$1" in
            b:*) _cpp_del1_cutb "$2" ;;
            # an ASCII list with no negation, range or class never matches a byte >= 0x80 in any mode, and matches its
            # ASCII characters the same in every mode: bytes, in the C locale
            u:\[^*|u:\[!*|u:*-*|u:*\[:*) [ "${BASH_VERSINFO[0]}" -lt 4 ] || { _cpp_d1=${2//$1/}; return 0; }
                _cpp_del1_mb "$1" "$2"; return 0 ;;
            u:*) _cpp_del1_bytes "$1" "$2"; return 0 ;;
            *) _cpp_d1=${2//$1/}; return 0 ;;
        esac
    fi
    n=${#_cpp_d1c[@]}
    while [ "$j" -lt "$n" ]; do _cpp_d1c[j]=${_cpp_d1c[j]//$1/}; j=$((j + 1)); done
    _cpp_d1=""; [ "$n" -eq 0 ] || printf -v _cpp_d1 '%s' "${_cpp_d1c[@]}"
    _cpp_d1c=()
}
_cpp_del1_bytes() {
    local LC_ALL=C IFS=$' \t\n' j=0 n
    _cpp_del1_cutb "$2"; n=${#_cpp_d1c[@]}
    while [ "$j" -lt "$n" ]; do _cpp_d1c[j]=${_cpp_d1c[j]//$1/}; j=$((j + 1)); done
    _cpp_d1=""; [ "$n" -eq 0 ] || printf -v _cpp_d1 '%s' "${_cpp_d1c[@]}"
    _cpp_d1c=()
}
# _cpp_bn <word> -- sets _cpp_bns to ${word##*/}. Bash 3.2 tries every end position for ##*/, each an O(length)
# match, so a 60 KB word cost seconds per call and the per-word readers called it on every word. No slash: the word; a
# short word, or a locale that is neither UTF-8 nor one byte per character: the expansion itself. Else the bytes after
# the last `/` byte, found in 32-byte pieces in the C locale: in those locales a `/` byte is only ever the character `/`,
# and ##*/ ends at the last one whether bash reads the word as characters or (it does not convert) as bytes.
_cpp_bn() {
    case "$1" in */*) ;; *) _cpp_bns=$1; return 0 ;; esac
    if [ "${#1}" -le 1024 ]; then _cpp_bns=${1##*/}; return 0; fi
    _cpp_lockind
    case "$_cpp_lkv" in u|b) _cpp_bn_c "$1" ;; *) _cpp_bns=${1##*/} ;; esac
}
_cpp_bn_c() {
    local LC_ALL=C IFS=$' \t\n' j n
    _cpp_del1_cutb "$1"
    n=${#_cpp_d1c[@]}; j=$((n - 1))
    while [ "$j" -gt 0 ]; do case "${_cpp_d1c[j]}" in */*) break ;; esac; j=$((j - 1)); done
    _cpp_bns=${_cpp_d1c[j]##*/}
    j=$((j + 1))
    if [ "$j" -lt "$n" ]; then printf -v _cpp_bnt '%s' "${_cpp_d1c[@]:j}"; _cpp_bns="$_cpp_bns$_cpp_bnt"; fi
    _cpp_d1c=()
}
# _cpp_ghpr_slots <copy> -- for each gh then pr in ONE simple command of a de-escaped copy (gh's
# own flags and one value word each may sit between them, `gh -R o/r pr`), the word in gh pr's subcommand slot: one
# line `S <word>` when it is a plain lowercase word other than create or new, `!` when it is anything else. A word
# between gh and pr that is not a flag or its value (`how gh lists a pr`) ends the match, so prose that merely holds
# the words gh and pr yields nothing. The bounded walk of _cpp_words_in_order: a ; & | ) or newline outside quotes
# and backslash escapes ends the simple command; quotes and backslashes are dropped from words. rc 0 / 1: as awk exits.
# Each line is printed once: the caller's verdict reads only which lines occur, and tests each against the whole text.
_cpp_ghpr_slots() {
    printf '%s' "$1" | LC_ALL=C awk -v sq="'" '
function feed(x) {
    if (x == "") return
    if (st == 1) {
        if (x ~ /^-/) { fv = (x ~ /=/) ? 0 : 1; return }
        if (fv) { fv = 0; return }
        if (x == "pr") { st = 2; return }
        st = 0
    } else if (st == 2) {
        x = (x ~ /^[a-z][a-z0-9-]*$/ && x != "create" && x != "new") ? "S " x : "!"
        if (!(x in seen)) { seen[x] = 1; print x }
        st = 0; return
    }
    if (x == "gh") { st = 1; fv = 0 }
}
BEGIN { RS = "\001"; q = ""; wd = ""; st = 0 }
{
    gsub(/\\\n/, "")
    n = length($0)
    for (i = 1; i <= n; i++) {
        c = substr($0, i, 1); lit = 0
        if (c == "\\" && q != sq) { i++; c = substr($0, i, 1); lit = 1 }
        if (!lit && q == "" && (c == sq || c == "\"")) { q = c; continue }
        if (!lit && q != "" && c == q) { q = ""; continue }
        if (c == sq || c == "\"" || c == "\\") continue
        if (c ~ /[A-Za-z0-9_.\/:=@%,+-]/) { wd = wd c; continue }
        feed(wd); wd = ""
        if (!lit && q == "" && c ~ /[;&|)\n]/) st = 0
    }
}
END { feed(wd) }'
}
# _cpp_unread_words <command> -- what the over-cap reader decides, for a command the lexer could not
# read (macOS awk in a UTF-8 locale fails, `towc: multibyte conversion failure`, on a non-ASCII text of a few KB, and
# a lex can run out of time). The ordered-words fallback alone would read `$'\x67h' pr create` as no create, so that command
# with a long non-ASCII body would run ungated. Two copies, as over the cap: the \xHH / \NNN spellings of g h p r written as
# the letters, the shell-active characters deleted, one with each ${ } / $( ) span dropped. rc 0: gh pr create/new in
# order in either (a create); rc 2: gh then pr in one simple command (_cpp_ghpr_slots) whose subcommand slot is not a
# plain word spelled there as written, in a command holding a character outside the safe set, or a $' span with a
# \u / \U escape -- either could spell the subcommand (cannot be read); rc 1: neither (the command runs none).
_cpp_unread_words() {
    local c="$1" t e w1 w2 r sa='[][$`(){}*?!~]' ure="[$]'([^'\\\\]|\\\\[^uU])*\\\\[uU]"
    t="$c"
    for e in 'x67 147 g' 'x68 150 h' 'x70 160 p' 'x72 162 r'; do
        set -- $e
        t=${t//"\\$1"/$3}; t=${t//"\\$2"/$3}
    done
    _cpp_del1 "$sa" "$t"; w1=$_cpp_d1
    _cpp_drop_spans "$t"; _cpp_del1 "$sa" "$_cpp_ds"; w2=$_cpp_d1
    for e in "$w1" "$w2"; do _cpp_words_in_order "$e"; r=$?; [ "$r" -eq 1 ] || { [ "$r" -eq 0 ] && return 0; return 2; }; done
    # (gh then pr in one simple command, not anywhere -- a commit message that mentions both must pass.
    # A plain subcommand word in the slot passes when the command spells it there as written,
    # `pr view`: then no expansion, quote or escape can be what bash reads in that slot; any other slot fails closed)
    for e in "$w1" "$w2"; do
        r=$(_cpp_ghpr_slots "$e") || return 2
        while IFS= read -r t; do
            case "$t" in
                "S "*) [[ "$c" =~ (^|[^A-Za-z0-9_.-])pr[[:space:]]+${t#S }([^A-Za-z0-9_.-]|$) ]] && continue ;;
                "") continue ;;
            esac
            # shellcheck disable=SC2101 # the class is inside the outer []
            case "$c" in *[![:space:]\;\|\&\'\"${_CPP_SAFE}]*) return 2 ;; esac
        done <<CPPUWEOF
$r
CPPUWEOF
    done
    [[ "$c" =~ $ure ]] && return 2
    return 1
}
# _cpp_slot_spells <span-dropped word> <gh|pr> -- rc 0 when the word, or any of the words its first brace expands
# to (each alternative joined with the word's prefix and suffix, as bash joins them: `{gh,-Ro/r}` is gh and -Ro/r,
# `p{r,}` is pr and p, `{p,x}r` is pr and xr; one brace level: a word that still holds a brace group, sibling or
# nested, spells the slot word, fail closed), spells <what>
# as the shell may run it. For gh: letters gh then pr anywhere (`{gh,pr}`), a last path
# component whose letters are gh (`~/bin/gh`, `g${E}h`), or one holding a glob that matches gh as a pattern
# (`/usr/local/bin/g?`, `[g]h`: no filesystem is read). For pr: letters that are pr, or hold ghpr / prcreate /
# prnew, or a glob matching pr (`p?`). Whole words, not letters anywhere, so `"$org/$proj"`, `~/highlight.sh` and
# `$HOME/.ghcup/bin/ghc` spell neither. Sets _cpp_ss_now=1 when the gh word must block AT ONCE rather than enter
# the gh state pending: a brace word (it expands to more than one word, so the slots after it cannot be followed:
# `{gh,-R} o/r pr create`) or letters gh then pr.
_cpp_slot_spells() {
    local words w l last pre rest body suf found=0 brace=0 nl=$'\n'
    _cpp_ss_now=0
    case "$1" in
        *\{*\}*)
            brace=1
            pre=${1%%\{*}; rest=${1#*\{}; body=${rest%%\}*}; suf=${rest#*\}}
            # A sequence expression (`{h..h}`, `{1..3}`, `{a..z..2}`) expands to words this reader does
            # not enumerate, so a slot word holding one is taken to spell the slot word, fail closed (`g{h..h} pr
            # create`, `gh p{r..r} create`); a value slot (`gh pr list --label {1..3}`) never reaches here
            case "$body" in *..*) _cpp_ss_now=1; return 0 ;; esac
            words=""
            # (the newline comes from a variable: bash 3.2 keeps $'\n' literal inside a here-document, so
            # `{gh,pr}` would read as the one word gh$'\n'pr and a brace-spelled gh pr create would run ungated)
            while IFS= read -r w; do words="$words$pre$w$suf"$'\n'; done <<CPPSSEOF
${body//,/$nl}
CPPSSEOF
            ;;
        *) words="$1" ;;
    esac
    while IFS= read -r w; do
        [ -n "$w" ] || continue
        # A word the first brace expands to that still holds a brace group -- a sibling group
        # (`{,}{gh,-R}`) or a nested one (`{{gh,x},y}`) -- is not expanded further: the word is taken to
        # spell the slot word, fail closed
        case "$w" in *\{*\}*) _cpp_ss_now=1; return 0 ;; esac
        _cpp_del1 '[^A-Za-z0-9]' "$w"; l=$_cpp_d1
        case "$2" in
            gh)
                case "$l" in *ghpr*) _cpp_ss_now=1; return 0 ;; esac
                _cpp_bn "$w"; last=$_cpp_bns; _cpp_del1 '[^A-Za-z0-9]' "$last"
                case "$_cpp_d1" in gh) found=1 ;; esac
                # shellcheck disable=SC2053 # $last is a glob by contract
                case "$last" in *[\*\?\[]*) [[ gh == $last ]] && found=1 ;; esac ;;
            pr)
                case "$l" in pr|*ghpr*|*prcreate*|*prnew*) return 0 ;; esac
                # shellcheck disable=SC2053,SC1014 # $w is a glob by contract; pr is a word, not a command
                case "$w" in *[\*\?\[]*) [[ pr == $w ]] && return 0 ;; esac ;;
        esac
    done <<CPPSSEOF
$words
CPPSSEOF
    [ "$found" -eq 1 ] || return 1
    [ "$brace" -eq 0 ] || _cpp_ss_now=1
    return 0
}
# _cpp_lit <kind> <raw> -- a word in the gh, pr or subcommand slot as the shell runs it. Sets
# _cpp_lit_w, the word as written; _cpp_lit_ds, the text with ${...} and $(...) spans dropped, which the slot
# reader reads for what the word could spell (`g$()h` and `g${E}h` -> gh); and _cpp_lit_t, its text when it is plain.
# rc 0: plain -- an L record of _CPP_SAFE characters, an S record, or an X record made of _CPP_SAFE
# characters, '...' spans, "..." or $"..." spans with no $, backquote or backslash inside, $'...' spans with no
# backslash inside, and unquoted backslashes before an ordinary character, which bash drops (`p'r'`,
# `$'create'`, `c\reate`, `g\h`, `$"new"`, `'{a,b}'`). rc 1: undecodable -- an unquoted character outside
# _CPP_SAFE (a brace or pathname pattern, `~`, `!`), an expansion or backquote, an escape inside quotes
# (`{create,}`, `[c]reate`, `@(create)`, `cr$()eate`, `"$sub"`, `$'cr\x65ate'`, `"cr\eate"`), an A record, or
# an X record over 256 characters (no plain subcommand is that long, and the walk is per character; 1024 in
# ANSI-C mode).
_cpp_lit() {
    local s i n c nx b j e h nul res="" esc=0
    _cpp_lit_t=""; _cpp_lit_w="$2"; _cpp_lit_ds="$2"
    case "$1" in
        L|S)
            [ "$1" = L ] && case "$2" in *[!$_CPP_SAFE]*) return 1 ;; esac
            _cpp_lit_t="$2"; return 0 ;;
        X) ;;
        *) return 1 ;;
    esac
    _cpp_unesc "$2" || return 1
    s="$_cpp_u"; _cpp_lit_w="$s"
    # A reader that needs only the decoded text (_cpp_hid_dec) sets _cpp_lit_nosk=1 and skips the
    # span-dropping awk pass, so decoding a quoted word forks nothing
    if [ "${_cpp_lit_nosk:-0}" -eq 1 ]; then _cpp_lit_ds="$s"; else _cpp_drop_spans "$s"; _cpp_lit_ds="$_cpp_ds"; fi
    n=${#s}
    # (the ANSI-C reader of a -c, shell or value string decodes up to the
    # 1024-character bound _cpp_hid_spans walks; 256 is for the slot words, so a clean 300-character script was
    # refused as undecodable)
    [ "$n" -le 256 ] || { [ "${_cpp_lit_ansi:-0}" -eq 1 ] && [ "$n" -le 1024 ]; } || return 1
    i=0
    while [ "$i" -lt "$n" ]; do
        c=${s:$i:1}
        case "$c" in
            \'|\$)
                nx=""; [ "$c" = \$ ] && nx=${s:$((i + 1)):1}
                if [ "$c" = \' ] || [ "$nx" = \' ]; then
                    # '...' (literal) or $'...' (literal unless a backslash escape is inside)
                    [ "$c" = \$ ] && i=$((i + 1))
                    j=$((i + 1)); b=""
                    if [ "$c" = \$ ] && [ "${_cpp_lit_ansi:-0}" -eq 1 ]; then
                        # A shell-run VALUE (_cpp_hid_val) is decoded as bash decodes $'...': \xHH,
                        # \NNN octal, \uHHHH / \UHHHHHHHH as UTF-8, \cX as a control character, \n \t \a \b \e \E \f \r \v,
                        # \\ \' \" \?, and an escape bash does not know kept as its two characters. A \c with
                        # no character, a \u with no digits or a surrogate, or a trailing backslash leaves the word
                        # undecodable. The slot rules keep their fail-closed
                        # reading of any escape (`gh pr $'cr\x65ate'` is still an esc block): this mode is theirs to
                        # leave off.
                        # Bash ENDS a $'...' string at the first NUL (`\0`, `\x00`,
                        # `\c@`, `\u0000`), so `$'gh pr create\0junk'` is delivered as `gh pr create`; a decoder that
                        # appended nothing and read on would see `gh pr createjunk`, no create. On a NUL the span's text ends there
                        # and the walk skips to the closing quote (nul=1), wherever the decoder is used.
                        nul=0
                        while [ "$j" -lt "$n" ]; do
                            nx=${s:$j:1}
                            case "$nx" in
                                \') break ;;
                                \\)
                                    e=${s:$((j + 1)):1}; j=$((j + 2))
                                    case "$e" in
                                        x)
                                            h=""; while [ "${#h}" -lt 2 ]; do case "${s:$j:1}" in [0-9A-Fa-f]) h="$h${s:$j:1}"; j=$((j + 1)) ;; *) break ;; esac; done
                                            if [ -z "$h" ]; then esc=1; elif [ "$((0x$h & 255))" -eq 0 ]; then nul=1; else printf -v e "\\x$h"; b="$b$e"; fi ;;
                                        [0-7])
                                            # Bash keeps the LOW BYTE of a three-digit octal (`\400` is
                                            # NUL, `\441` is !), so the value is masked before the NUL test and the character
                                            h="$e"; while [ "${#h}" -lt 3 ]; do case "${s:$j:1}" in [0-7]) h="$h${s:$j:1}"; j=$((j + 1)) ;; *) break ;; esac; done
                                            h=$((8#$h & 255))
                                            if [ "$h" -eq 0 ]; then nul=1; else printf -v e '\\%03o' "$h"; printf -v e "$e"; b="$b$e"; fi ;;
                                        u|U)
                                            # A \u or \U code point is written as its UTF-8 bytes (`g` is g,
                                            # `é` is é); no digits, a surrogate or a value past U+10FFFF leaves the word
                                            # undecodable. macOS's bash 3.2 does not know \u / \U and leaves them literal, so
                                            # on it this decode over-reads: that can only make a value block, never pass.
                                            case "$e" in u) h=4 ;; *) h=8 ;; esac; nx=""
                                            while [ "${#nx}" -lt "$h" ]; do case "${s:$j:1}" in [0-9A-Fa-f]) nx="$nx${s:$j:1}"; j=$((j + 1)) ;; *) break ;; esac; done
                                            if [ -z "$nx" ]; then esc=1
                                            else
                                                h=$((0x$nx)); e=""
                                                if [ "$h" -eq 0 ]; then nul=1
                                                elif [ "$h" -lt 128 ]; then printf -v e '\\%03o' "$h"
                                                elif [ "$h" -lt 2048 ]; then printf -v e '\\%03o\\%03o' "$((192 | h >> 6))" "$((128 | h & 63))"
                                                elif [ "$h" -ge 55296 ] && [ "$h" -le 57343 ]; then esc=1
                                                elif [ "$h" -lt 65536 ]; then printf -v e '\\%03o\\%03o\\%03o' "$((224 | h >> 12))" "$((128 | h >> 6 & 63))" "$((128 | h & 63))"
                                                elif [ "$h" -lt 1114112 ]; then printf -v e '\\%03o\\%03o\\%03o\\%03o' "$((240 | h >> 18))" "$((128 | h >> 12 & 63))" "$((128 | h >> 6 & 63))" "$((128 | h & 63))"
                                                else esc=1; fi
                                                if [ -n "$e" ]; then printf -v e "$e"; b="$b$e"; fi
                                            fi ;;
                                        c)
                                            # \cX is the control character of X (`\cA` is ^A, `\c?` is DEL); a \c
                                            # with no character before the closing quote, or before a backslash, is not
                                            # modelled and leaves the word undecodable
                                            nx=${s:$j:1}
                                            case "$nx" in ''|\'|\\) esc=1 ;;
                                                \?) b="$b$(printf '\177')"; j=$((j + 1)) ;;
                                                *) printf -v h '%d' "'$nx"; j=$((j + 1)); if [ "$((h & 31))" -eq 0 ]; then nul=1; else printf -v e '\\%03o' "$((h & 31))"; printf -v e "$e"; b="$b$e"; fi ;;
                                            esac ;;
                                        n|t|a|b|e|f|r|v) printf -v e "\\$e"; b="$b$e" ;;
                                        E) b="$b$(printf '\033')" ;;
                                        \\|\'|\"|\?) b="$b$e" ;;
                                        '') esc=1 ;;                 # a backslash that ends the text
                                        *) b="$b\\$e" ;;             # an escape bash does not know (`\q`) stays as the two characters, as bash keeps it
                                    esac
                                    if [ "$nul" -eq 1 ]; then
                                        # the string ended at the NUL: skip the rest of the span to its closing quote (a
                                        # backslash still escapes the next character, `\'`)
                                        while [ "$j" -lt "$n" ]; do case "${s:$j:1}" in \\) j=$((j + 2)) ;; \') break ;; *) j=$((j + 1)) ;; esac; done
                                        break
                                    fi ;;
                                *) b="$b$nx"; j=$((j + 1)) ;;
                            esac
                        done
                    else
                        while [ "$j" -lt "$n" ] && [ "${s:$j:1}" != \' ]; do b="$b${s:$j:1}"; j=$((j + 1)); done
                        [ "$c" = \$ ] && case "$b" in *\\*) esc=1 ;; esac
                    fi
                    [ "$j" -lt "$n" ] || esc=1
                    res="$res$b"; i=$((j + 1))
                elif [ "$nx" = \" ]; then
                    i=$((i + 1)); c=\"   # $"...": read as "..." below
                else
                    esc=1; i=$((i + 1)); continue   # a parameter, command or arithmetic expansion
                fi ;;
        esac
        case "$c" in
            \")
                # "..." : literal unless $, a backquote or a backslash is inside (an escape or an expansion)
                j=$((i + 1)); b=""
                while [ "$j" -lt "$n" ]; do
                    nx=${s:$j:1}
                    case "$nx" in
                        \") break ;;
                        \\) b="$b$nx${s:$((j + 1)):1}"; j=$((j + 2)); continue ;;
                    esac
                    b="$b$nx"; j=$((j + 1))
                done
                [ "$j" -lt "$n" ] || esc=1
                case "$b" in *[\$\`\\]*) esc=1 ;; esac
                res="$res$b"; i=$((j + 1)) ;;
            \`) esc=1; i=$((i + 1)) ;;
            \\)
                nx=${s:$((i + 1)):1}
                case "$nx" in
                    '') esc=1 ;;              # a trailing backslash
                    $'\n') ;;                 # a backslash-newline: bash drops both
                    *) res="$res$nx" ;;       # bash drops the backslash and keeps the character
                esac
                i=$((i + 2)) ;;
            \'|\$) ;;   # consumed above
            *) case "$c" in [$_CPP_SAFE]) res="$res$c" ;; *) esc=1 ;; esac   # an unquoted shell-active character
               i=$((i + 1)) ;;
        esac
    done
    [ "$esc" -eq 0 ] || return 1
    _cpp_lit_t="$res"
    return 0
}
# _cs_cw: the command word this reader RESOLVES when it leaves pre|wrap for other -- the word behind
# the keywords and listed wrappers (`time echo` -> echo, `env ./echo` -> ./echo, as written), "?" for a word it
# cannot decode, "" while no such word has been seen (a gh run, or nothing yet). The data-mention rule and the
# -c/ssh/watch rule read it, not _ch_cw (the segment's FIRST word, which is the keyword or wrapper itself: a
# wrong: `time echo gh pr create` and `if true; then echo gh pr create; fi` would block).
_cpp_seg_reset() { _cs_st=pre; _cs_cmdpos=0; _cs_gap=0; _cs_pskip=0; _cs_wv=0; _cs_w=""; _cs_wd=0; _cs_alt=0; _cs_hit=""; _cs_esc=""; _cs_cw=""; _cs_pq=0; _cs_pqw=""; }
_cpp_seg_step() {
    _cs_hit=""
    case "$_cs_st" in
        pre|wrap)
            if [ "$_cs_wv" -eq 1 ]; then _cs_wv=0; return 0; fi   # a wrapper option's value word
            if [ "$1" = A ]; then _cs_st=pre; return 0; fi
            # A command word that is not a plain word (an L record of _CPP_SAFE characters) is read as
            # the shell runs it (_cpp_lit): a quoted, quote-split or escaped gh (`"gh"`, `g''h`, `$'gh'`, `g\h`)
            # is gh (the run-dir resolver refuses a quoted command word, so reaching the gate is enough).
            # One that stays undecodable -- an expansion, backquote, brace or pathname pattern in it --
            # is read by what it spells (a command word whose letters merely
            # hold gh is not refused: `~/highlight.sh --print x`, `$HOME/.ghcup/bin/ghc`): one whose
            # letters spell gh followed by pr (`{gh,pr}`, which bash runs as gh pr) is an "esc" hit at once; one
            # whose LAST path component spells gh (`~/bin/gh`, `$HOME/bin/gh`, `g$()h`, `` g``h ``, `g${E}h`) is
            # gh with the esc reason PENDING: the run it starts is an esc hit only if pr and create/new (or an
            # undecodable subcommand) follow, so `~/bin/gh pr view 5` passes and `~/bin/gh pr create` blocks (what
            # it runs cannot be told, fail closed). Any other such word is some other command (an L word falls
            # through to the keyword reading: `{` and `!` are keywords).
            case "$1:$2" in L:*[!$_CPP_SAFE]*|S:*|X:*) _cs_plain=0 ;; *) _cs_plain=1 ;; esac
            if [ "$_cs_plain" -eq 0 ]; then
                _cs_cw="?"
                # The command word is decoded with the $'...' escapes read (_cpp_lit_ansi), so
                # `$'\x67h' pr create`, `$'\147h' pr create` and `g$'\x68' pr create` are gh (their letters, x67h,
                # spell neither gh nor pr, so the slot rule's esc block would not see them)
                _cpp_lit_ansi=1; _cpp_lit "$1" "$2"; _cs_lr=$?; _cpp_lit_ansi=0
                if [ "$_cs_lr" -eq 0 ]; then
                    case "$_cpp_lit_t" in gh|*/gh) _cs_st=gh; _cs_cmdpos=1; _cs_gap=0; _cs_pskip=0; _cs_alt=0; _cs_pq=0; return 0 ;; esac
                    _cs_cw="$_cpp_lit_t"   # a decoded plain word (`"echo"`) is that command
                else
                    # Each brace alternative is judged (`{gh,-R} o/r pr create` runs gh -R o/r pr create),
                    # and a brace word blocks at once: it expands to more than one word, so the slots after it
                    # cannot be followed (`{gh,pr} create`). A glob in the last component (`/usr/local/bin/g?`) is
                    # matched against gh as a pattern. Any other word spelling gh is pending.
                    if _cpp_slot_spells "$_cpp_lit_ds" gh; then
                        if [ "$_cpp_ss_now" -eq 1 ]; then
                            _cs_esc="the command word is spelled with an escape, expansion or pattern ($_cpp_lit_w) and may run gh pr"
                            _cs_hit=esc; _cs_st=other; return 0
                        fi
                        _cs_esc="the command word is spelled with an escape, expansion or pattern ($_cpp_lit_w) and may run gh"
                        _cs_st=gh; _cs_cmdpos=1; _cs_gap=0; _cs_pskip=0; _cs_alt=0; _cs_pq=0; return 0
                    fi
                fi
                [ "$1" = L ] || { _cs_st=other; return 0; }
            fi
            if [ "$1" = L ]; then
                case "$2" in
                    if|then|elif|else|while|until|do|'{'|'!'|coproc) _cs_st=pre; return 0 ;;
                    env|command|exec|nohup|time|sudo|nice|timeout|stdbuf) _cs_st=wrap; _cs_w="$2"; _cs_wd=0; [ "$2" = timeout ] && _cs_wd=1; return 0 ;;
                    gh|*/gh) _cs_st=gh; _cs_cmdpos=1; _cs_gap=0; _cs_pskip=0; _cs_alt=0; _cs_pq=0; return 0 ;;
                esac
                if [ "$_cs_st" = wrap ]; then
                    case "$_cs_w:$2" in
                        # Every value-taking option of a listed wrapper, short and long (env -P/-L/-U
                        # altpath or user, -a/--argv0; sudo -T/-R/-c and the long forms of each), or the resolved command
                        # word lands on the option's VALUE (`env -P echo ionice gh pr create` resolved echo and passed)
                        env:-u|env:-C|env:--unset|env:--chdir|env:-P|env:-L|env:-U|env:-a|env:--argv0|exec:-a|nice:-n|nice:--adjustment|timeout:-s|timeout:-k|timeout:--signal|timeout:--kill-after|stdbuf:-i|stdbuf:-o|stdbuf:-e|stdbuf:--input|stdbuf:--output|stdbuf:--error) _cs_wv=1; return 0 ;;
                        sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-D|sudo:-r|sudo:-t|sudo:-U|sudo:-T|sudo:-R|sudo:-c) _cs_wv=1; return 0 ;;
                        sudo:--user|sudo:--group|sudo:--host|sudo:--prompt|sudo:--close-from|sudo:--chdir|sudo:--role|sudo:--type|sudo:--other-user|sudo:--command-timeout|sudo:--chroot|sudo:--login-class) _cs_wv=1; return 0 ;;
                        env:--unset=*|env:--chdir=*) return 0 ;;
                    esac
                    # A cluster of one-letter options (`-iP`, `-ET`) is read as getopt reads it: the
                    # first letter that takes a value takes the REST of the cluster when letters follow it (`-Pi`:
                    # -P with the value i, self-contained) and the NEXT WORD when it is the last letter (`env -iP echo
                    # ionice gh pr create`: -i, then -P with echo as its value, so the command word is ionice, not
                    # echo). Letters only; the exact two-character forms are the table above.
                    case "$2" in
                        -[A-Za-z][A-Za-z]*)
                            case "${2#-}" in
                                *[!A-Za-z]*) ;;
                                *)
                                    _cs_cl="${2#-}"
                                    while [ -n "$_cs_cl" ]; do
                                        _cs_l="${_cs_cl%"${_cs_cl#?}"}"; _cs_cl="${_cs_cl#?}"
                                        case "$_cs_w:$_cs_l" in
                                            env:u|env:C|env:P|env:L|env:U|env:a|exec:a|nice:n|timeout:s|timeout:k|stdbuf:i|stdbuf:o|stdbuf:e|sudo:u|sudo:g|sudo:h|sudo:p|sudo:C|sudo:D|sudo:r|sudo:t|sudo:U|sudo:T|sudo:R|sudo:c)
                                                [ -n "$_cs_cl" ] || _cs_wv=1; break ;;
                                        esac
                                    done
                                    return 0 ;;
                            esac ;;
                    esac
                    case "$2" in
                        -|-*[!A-Za-z0-9=-]*) ;;
                        -?*) return 0 ;;
                        *) if [ "$_cs_wd" -eq 1 ]; then _cs_wd=0; return 0; fi ;;   # timeout's duration
                    esac
                fi
            fi
            _cs_cw="$2"   # the resolved command word, as written (N2: `./echo` is not echo)
            _cs_st=other ;;
        other)
            # a mention run starts at a word that is gh. A word that is not plain is decoded as
            # the pre/wrap branch decodes a command word (_cpp_lit: `"gh"`, `'gh'`, `g''h`, `\gh`, `$'gh'` are gh), so
            # `ionice "gh" pr create` is the mention it is and does not pass unread; one that stays undecodable
            # and spells gh by the slot rule (_cpp_slot_spells: `~/bin/gh`, `g$()h`, `{gh,pr}`, `"$gh"`) starts
            # the run too, and a brace word that spells gh then pr, or expands to several words, completes it AT
            # ONCE as a mention (`ionice {gh,pr} create`: bash runs ionice gh pr create). Every one of these is a
            # "ment" hit, never an esc hit, so the data-command rule still applies to it: `echo {gh,pr} create` and
            # `echo ~/bin/gh pr create` pass as text, `ionice {gh,pr} create` blocks as a create behind an unlisted
            # word. Only a word whose letters could spell gh is decoded (one awk fork per decoded quoted word).
            [ "$1" != A ] || return 0
            # A $'...' span may spell gh with escapes (`ionice $'\x67h' pr create`), so a word holding
            # one is decoded too (with the escapes read, _cpp_lit_ansi), not only one whose letters hold g and h
            case "$2" in *g*h*|*\$\'*\\*) ;; *) return 0 ;; esac
            case "$1:$2" in L:*[!$_CPP_SAFE]*|S:*|X:*) _cs_plain=0 ;; *) _cs_plain=1 ;; esac
            if [ "$_cs_plain" -eq 0 ]; then
                _cpp_lit_ansi=1; _cpp_lit "$1" "$2"; _cs_lr=$?; _cpp_lit_ansi=0
                if [ "$_cs_lr" -eq 0 ]; then
                    case "$_cpp_lit_t" in gh|*/gh) _cs_st=gh; _cs_cmdpos=0; _cs_gap=0; _cs_pskip=0; _cs_alt=0; _cs_pq=0 ;; esac
                elif _cpp_slot_spells "$_cpp_lit_ds" gh; then
                    if [ "$_cpp_ss_now" -eq 1 ]; then
                        # at once only for a BRACE word (`{gh,pr}`, `{gh,x}`): outside command position the other
                        # at-once case, letters gh then pr anywhere in an undecodable word, is a quoted message
                        # with an expansion or backquote in it (`-m "Release $(date): document gh pr create"`,
                        # `-m "explain \`gh pr create\` gating"`), which is text
                        case "$_cpp_lit_ds" in *\{*\}*) _cs_hit=ment ;; esac
                        return 0
                    fi
                    _cs_st=gh; _cs_cmdpos=0; _cs_gap=0; _cs_pskip=0; _cs_alt=0; _cs_pq=0
                fi
                return 0
            fi
            case "$2" in gh|*/gh) _cs_st=gh; _cs_cmdpos=0; _cs_gap=0; _cs_pskip=0; _cs_alt=0; _cs_pq=0 ;; esac ;;
        gh|pr)
            # A word after gh, or after gh pr, that is not a plain word (an L record of _CPP_SAFE
            # characters) is read as the shell runs it (_cpp_lit). A decoded plain word is that word (`$'pr'`,
            # `"create"`, `cr''eate`, `c\reate`, `$"new"`, `'view'`, a quoted `'-R'`): it is counted as a
            # create, read as a flag, or ends the run exactly as the plain spelling would. A -flag however it
            # is spelled (`--repo="$r"`, `-R"$r"`) and a flag's value word (`gh -R "$r" pr create`, `gh pr
            # --title "$t" create`, `--label {a,b}`) are gaps, and never read further. A word that
            # stays undecodable -- an unquoted character outside _CPP_SAFE (a brace or pathname pattern), an
            # expansion, a backquote, an escape inside quotes -- is an "esc" hit at once, fail closed: (a) in gh
            # pr's SUBCOMMAND slot whatever it spells (`gh pr {create,}`, `gh pr [c]reate`, `gh pr @(create)`,
            # `gh pr cr$()eate`, `gh pr "$sub"`, `gh pr $cmd`, `gh pr $'cr\x65ate'`): nothing here can rule
            # out a create spelled at run time, so an expansion or escape as gh pr's subcommand is refused
            # whenever a gate.prRequires leg is armed, even one that runs no create (`gh pr $cmd 5`); (b) in
            # gh's own subcommand slot when its skeleton spells the word pr, or pr with gh before or create/new
            # after it (`gh {pr,create}`, `gh p$()r`, `gh p${E}r`; whole words, so `gh -R "$org/$proj" pr
            # view 5` passes). A word there whose skeleton does not (`gh "$x" create`) stays a gap: a variable
            # as gh's subcommand is the "built at run time" limit, and such a text holds no pr to reach this reader.
            # A flag's VALUE gets no excuse. Which word a flag before the subcommand takes as its value
            # depends on the flag (a boolean -d or --draft takes none, -R takes one, a glued -Ro/r holds its own),
            # which this hook does not know, so the word after any flag may be the subcommand (`gh pr -Ro/r
            # {create,}`, `gh pr -d {create,}`): an undecodable word there is an esc hit like any other (`gh pr
            # --repo "$r" view 5` is refused; write `--repo="$r"`, or put the flag after the subcommand). A PLAIN
            # word after a flag is read as gh's flag parser (pflag) would, below.
            # In a mention (not command position) nothing new fires; the mention rule below still applies.
            _cs_k="$1"; _cs_v="$2"
            case "$_cs_k:$_cs_v" in L:*[!$_CPP_SAFE]*|S:*|X:*|A:*) _cs_plain=0 ;; *) _cs_plain=1 ;; esac
            if [ "$_cs_plain" -eq 0 ]; then
                # In the pr slot (the word after gh) the $'...' escapes are read (`gh $'\x70r' create`,
                # `gh p$'\x72' create` are gh pr); in gh pr's SUBCOMMAND slot they are not, so `gh pr $'cr\x65ate'` keeps
                # its fail-closed esc block
                [ "$_cs_st" != gh ] || _cpp_lit_ansi=1
                _cpp_lit "$_cs_k" "$_cs_v"; _cs_lr=$?; _cpp_lit_ansi=0
                if [ "$_cs_lr" -eq 0 ]; then
                    _cs_k=L; _cs_v="$_cpp_lit_t"
                else
                    _cs_r=1   # undecodable: a gap, unless it sits in a subcommand slot (below)
                    case "$_cpp_lit_w" in -*) _cs_r=0 ;; esac   # a flag, however spelled
                    [ "$_cs_cmdpos" -eq 1 ] || _cs_r=0           # a mention
                    if [ "$_cs_r" -eq 1 ] && [ "$_cs_st" = pr ]; then
                        _cs_esc="the word after gh pr is spelled with an escape, expansion or pattern ($_cpp_lit_w) and may run create"
                        _cs_hit=esc; _cs_st=other; return 0
                    fi
                    if [ "$_cs_r" -eq 1 ]; then
                        # whole words, not letters anywhere: `"$org/$proj"` as -R's value is no pr; each
                        # brace alternative and a glob are judged (`{pr,-Ro/r}`, `{-Ro/r,pr}`, `p?`)
                        if _cpp_slot_spells "$_cpp_lit_ds" pr; then
                            _cs_esc="the word after gh is spelled with an escape, expansion or pattern ($_cpp_lit_w) and may run pr"
                            _cs_hit=esc; _cs_st=other; return 0
                        fi
                        # INSIDE a shell-run string the undecodable word in gh's subcommand slot is
                        # remembered (_cs_pq), and the run fails closed below if create or new follows it (`bash -c 'gh "$P"
                        # create'`: the inner shell's variable may be pr); `bash -c 'gh "$SUB" list'` stays a gap and passes. At
                        # the top level `gh "$x" create` stays the listed words-from-variables limit, unchanged.
                        [ "${_cs_instr:-0}" -ne 1 ] || { _cs_pq=1; _cs_pqw="$_cpp_lit_w"; }
                    fi
                    _cs_gap=1; _cs_pskip=0; return 0
                fi
            fi
            set -- "$_cs_k" "$_cs_v"
            if [ "$1" != L ]; then _cs_gap=1; _cs_pskip=0
            elif [ "$_cs_st" = gh ] && [ "$_cs_pq" -eq 1 ] && { [ "$2" = create ] || [ "$2" = new ]; }; then
                # (inside a string, an expansion stands in gh's subcommand slot and create/new follows it)
                _cs_esc="inside a string a shell runs, the word after gh is spelled with an escape, expansion or pattern ($_cs_pqw) and $2 follows it, so it may run gh pr $2"
                _cs_hit=esc; _cs_st=other; return 0
            elif [ "$_cs_st" = gh ] && [ "$2" = pr ]; then
                _cs_st="pr"
                if [ "$_cs_pskip" -eq 1 ]; then _cs_alt=1; _cs_gap=1; fi   # `-t pr`: also the flag's value
                _cs_pskip=0
            elif [ "$_cs_st" = pr ] && [ "$2" = pr ] && [ "$_cs_alt" -eq 1 ]; then
                _cs_alt=0; _cs_pskip=0   # the value reading: this pr is the subcommand
            elif [ "$_cs_st" = pr ] && { [ "$2" = create ] || [ "$2" = new ]; }; then
                _cs_st=other
                if [ "$_cs_cmdpos" -eq 0 ]; then _cs_hit=ment
                elif [ -n "$_cs_esc" ]; then _cs_hit=esc   # gh spelled with a pending escape or expansion (`~/bin/gh pr create`)
                elif [ "$_cs_gap" -eq 1 ]; then _cs_hit="lex"
                else _cs_hit=cmd; fi
            else
                case "$2" in
                    -*=*) _cs_gap=1; _cs_pskip=0 ;;
                    --?*|-?) _cs_gap=1; _cs_pskip=1 ;;   # gh (cobra) takes the next word as the value of a --long flag or an exactly-two-character short flag
                    -?*)
                        # A plain word after a flag is read as gh's flag parser (pflag) reads
                        # the flag: a glued value (-Ro/r, -t1: a non-letter after the first letter) holds its own,
                        # so the next word is the subcommand (`gh pr -Ro/r view create` runs view); a cluster of
                        # letters (-dR) gives its LAST letter the next word when that flag takes one, so the next
                        # word is a value. (cobra picks the subcommand as if a cluster were self-contained too, so
                        # `gh pr -dR o/r create` runs no create at all; the value reading only keeps the run going,
                        # and that command blocks as a gapped create rather than passing: fail closed.)
                        _cs_gap=1
                        case "$2" in -[A-Za-z]*[!A-Za-z]*) _cs_pskip=0 ;; *) _cs_pskip=1 ;; esac ;;
                    *) if [ "$_cs_pskip" -eq 1 ]; then _cs_gap=1; _cs_pskip=0; else _cs_st=other; fi ;;
                esac
            fi ;;
    esac
    return 0
}
# _cpp_lex_runs_create <raw command> -- rc 0 when the command may run gh pr create (or new) where
# devloop_cmd_runs_gh_pr's pattern did not see it. Read from the lexer's top-level words:
#   - a run in command position (a "cmd" or "lex" run): behind an assignment the pattern cannot read
#     (`X="$(echo "a b")" gh pr create`), a quoted gh (`"gh" pr create`), a keyword or wrapper;
#   - a hidden create (_cpp_hid_step): a string handed to a shell or eval, or piped into a shell;
#   - an assignment or non-literal word with a $( ) or backquote that spells a create (`` X=`gh pr create` ``);
#   - a here-string or other redirection target that spells one, unless it is one quoted literal read by a
#     data command (_cpp_r_literal, _cpp_data_cw);
#   - a command the lexer cannot read (an e record, or the lexer failed: a top-level subshell, group, case
#     or function body) whose text, with quotes and backslashes removed, spells a create;
#   - a "ment" run -- plain words gh, pr and create/new at the top level, after another word
#     in the same simple command -- unless the segment's command word (_ch_cw: the first word that is not an
#     assignment) is a data-only command (_cpp_data_cw: echo, printf, grep, cat, git is NOT one). `echo gh pr
#     create` is text and passes unread; `ionice gh pr create`, `flock /tmp/x gh pr create`, `doas`,
#     `caffeinate`, `setsid`, `chronic` -- any word the matcher does not list as a wrapper -- hands its
#     arguments to a command this hook does not know (ssh and docker exec would run them elsewhere), so the run
#     goes to the gate, where _cpp_create_flags blocks it as a create it cannot place (fail closed) whenever a
#     gate.prRequires leg is armed. The wrapper list is not grown: an unlisted word is refused, not trusted.
# Each sends the command on to the gate, whose own reading then blocks or gates it.
# _cpp_unread_ansi <command> -- rc 0 when the text holds a $'...' span with a backslash-escaped
# letter or digit inside it (\x, \u, \U, an octal), which could spell gh or pr. For a command the lexer cannot read
# (a -c string written `${X:-'}'}': ; '$'\x67h pr create'`: "unsupported parameter expansion"), where the bounded ordered-words
# reader is the only reader and sees x67h, not gh: the caller fails closed instead (the over-64-KB reader's \u rule,
# _cpp_ure, with the \xHH / \NNN forms added rather than rewritten). The span's inside only: a `\x` after the closing
# quote (`IFS=$'\n'; echo 'C:\xy'`) is no escape.
_cpp_unread_ansi() {
    local re="[$]'([^'\\\\]|\\\\[^xuU0-7])*\\\\[xuU0-7]"
    [[ "$1" =~ $re ]]
}
# _cpp_api_unread <command> -- rc 0 when a command the lexer cannot read is taken to run a REST create (fail closed): it
# names gh, api and pulls (_cpp_api_p), or it reached the reader through the expansion trigger and its text,
# quote-blind, has a POST method or a field / --input (`f() { gh api user --jq .login; }; f "$x"`
# and a case arm running a GET pass, through _cpp_words_in_order)
_cpp_api_unread() {
    [ "${_cpp_api:-0}" -eq 1 ] || return 1
    [ "${_cpp_api_p:-0}" -eq 0 ] || return 0
    [[ "$1" =~ $_CPP_APOST ]] || [[ "$1" =~ $_CPP_AFLD ]]
}
_cpp_lex_runs_create() {
    local recs k a v skip=0
    # (a command the cheap filter sent here for its gh api ... pulls words, _cpp_api, that the lexer cannot
    # read is taken to run a REST create: fail closed, as the ordered-words reader does for gh pr create)
    # (rc 3, a lex that ran out of time, counts as a create; the flag reader then cannot read it either)
    # (when the ordered words find no create either, _cpp_unread_words reads the escape-decoded, span-dropped
    # copies as over the cap: a create there counts, and gh pr with a character that could spell the subcommand is rc 5)
    recs=$(_jur_lex "$1" 2>/dev/null) || {
        [ "$?" -ne 3 ] || return 0; _cpp_api_unread "$1" && return 0
        _cpp_words_in_order "$1" bounded; skip=$?; [ "$skip" -eq 1 ] || return "$skip"
        _cpp_unread_words "$1"; case "$?" in 0) return 0 ;; 2) return 5 ;; esac
        return 1
    }
    _cpp_seg_reset; _cpp_hid_reset; _cpp_api_reset
    while IFS=$'\t' read -r k a v; do
        _cpp_hid_step "$k" "$a" "$v"
        [ -z "$_ch_why" ] || return 0
        case "$k" in
            # A REST create in the simple command just read -- in command position, or behind a word that is
            # not a data-only command (B3) -- goes to the gate, whose own reading gates or refuses it
            o) _cpp_api_end; [ "$((_ca_ncmd + _ca_nment))" -eq 0 ] || return 0
               _cpp_seg_reset; skip=0 ;;
            # (a heredoc body a shell runs, strip_data_heredocs kept, that holds a REST create)
            h) _cpp_unesc "$v" || return 0
               if devloop_cmd_mentions_gh_api_pulls "$_cpp_u" && [[ "$stripped_command" == *"$_cpp_u"* ]]; then
                   _cpp_api_body "$_cpp_u"; case $? in 0|3) return 0 ;; esac
               fi ;;
            # (a command the lexer cannot read to its end that holds an ANSI-C escape of a letter or
            # digit is taken to run a create, fail closed; _cpp_create_flags then refuses the unread command)
            e) _cpp_unread_ansi "$1" && return 0; _cpp_api_unread "$1" && return 0; _cpp_words_in_order "$1" bounded; return ;;
            r)
                _cpp_unesc "$a" || return 0
                if [[ "$_cpp_u" =~ $_CPP_LOOSE ]]; then
                    _cpp_r_literal "$_cpp_u" && _cpp_data_cw "$_ch_cw" || return 0
                fi ;;
            w)
                case "$a" in
                    A|X) _cpp_unesc "$v" || return 0; _cpp_live_sub "$_cpp_u" && return 0; _cpp_api_sub "$_cpp_u" && return 0 ;;
                esac
                _cpp_api_word "$a" "$v"
                [ "$skip" -eq 0 ] || continue
                # (a gh api call's arguments are its own, never a gh pr create run, so the create
                # reader is not stepped through them -- a 57 KB REST create read every word twice through it)
                # (only for a gh api call in command position -- `find . -exec gh api ... \; -exec gh pr create
                # \;` keeps _ca_st at 2 across the `\;`, and the create after it went unread)
                [ "$_ca_st" -ne 2 ] || [ "$_ca_cmdpos" -ne 1 ] || continue
                _cpp_seg_step "$a" "$v"
                case "$_cs_hit" in
                    cmd|lex|esc) return 0 ;;
                    # A mention is data only behind a data-only command word; behind any other word
                    # (an unlisted wrapper) it is a create the gate must refuse
                    ment) _cpp_data_cw "$_cs_cw" || return 0; skip=1 ;;
                esac ;;
        esac
    done <<CPPLRCEOF
$recs
CPPLRCEOF
    return 1
}

# Match `gh pr create` as the COMMAND WORD: at the start of the command or
# after a shell separator (&&, ||, ;, |, &, `(`, a NEWLINE), through any
# env/command/exec/nohup/time wrapper, VAR=val prefix or path-prefixed gh
# (devloop_cmd_runs_gh_pr in lib/command-shape.sh) — a mere mention
# (`echo "gh pr create"`) is not a command word. strip_data_heredocs() removes the BODY of any plain-data
# heredoc first, so a heredoc that merely MENTIONS "gh pr create" as text
# (not executed) doesn't false-positive; a heredoc piped into an
# interpreter (bash/sh/zsh/eval) that would actually EXECUTE it is left
# alone.
stripped_command=$(strip_data_heredocs "$command") || stripped_command=""
if [[ -z "$stripped_command" ]]; then
    # stripping never empties a non-empty command: it failed
    case "$command" in
        *gh*pr*create*)
            hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
            _cpp_cannot_evaluate "strip heredoc bodies" "strip_data_heredocs returned nothing" ;;
    esac
    exit 0
fi
_cpp_matched=0
devloop_cmd_runs_gh_pr "$stripped_command" '(create|new)' && _cpp_matched=1
# A REST create -- `gh api` POSTing to repos/<o>/<r>/pulls -- opens a PR with no gh pr create in it.
# A command whose words name gh, api and pulls (devloop_cmd_mentions_gh_api_pulls, a cheap text filter: _cpp_api=1)
# skips the prefilter below and is read by the lexer (_cpp_lex_runs_create, _cpp_api_word); a REST
# create found there is a matched create, which _cpp_create_flags reads for its head= and base= (_cpp_rest=1).
_cpp_api=0; _cpp_api_p=0
devloop_cmd_mentions_gh_api_pulls "$command" && { _cpp_api=1; _cpp_api_p=1; }
# (or the words gh and api with an expansion, which may be the endpoint: `gh api "$EP" -f head=x`. Fix
# Only under the 64 KB cap -- over it the pulls filter alone decides, so a long `gh api .../issues -f body="$X
# ..."` is not blocked as naming pulls -- and with its own flag: _cpp_api_p stays 0, so a command the lexer cannot
# read is refused for it only when its text has a POST or a field (_cpp_api_unread), never as a new refusal)
_cpp_lb() { local LC_ALL=C; _cpp_lbn=${#1}; }
_cpp_lb "$command" 2>/dev/null || _cpp_lbn=${#command}
if [[ "$_cpp_api" -eq 0 && "$_cpp_lbn" -le 65536 ]]; then
    case "$command" in
        *\$*|*\`*)
            # (through _cpp_del1, bounded on a command holding thousands of quotes under bash 3.2)
            _cpp_del1 "'" "$command"; _cpp_del1 '"' "$_cpp_d1"; _cpp_del1 '\\' "$_cpp_d1"; _cpp_t=$_cpp_d1
            [[ "$_cpp_t" =~ (^|[^A-Za-z0-9_.-])gh([^A-Za-z0-9_.-]|$) ]] && [[ "$_cpp_t" =~ (^|[^A-Za-z0-9_.-])api([^A-Za-z0-9_.-]|$) ]] && _cpp_api=1
            unset _cpp_t ;;
    esac
fi
_cpp_rest=0
# A backslash-newline inside the letters of gh or pr (`g\<NL>h pr create`, `gh p\<NL>r create`) is
# joined by bash before the words are read; the matcher reads the text with its newlines as separators and the prefilter below
# read it as written, so neither saw the word gh and the create ran ungated (the lexer joins one, as bash does, but was never
# reached). The prefilter reads a copy with each backslash-newline joined (_cpp_cj), so the lexer is reached; the matcher is
# not changed (what it misses, the lexer reads). The copy joins inside single quotes too, where bash does not: the inner
# shell joins it there (`bash -c 'g\<NL>h pr create'`); a command word written `'g\<NL>h'` is read by the lexer as the literal
# it is (no gh: it passes, as bash runs a command so named); a `\\<NL>` (an escaped backslash, then a separator)
# joins to `\`+word in the copy, which only widens what is read. A data command's unquoted heredoc holding `g\<NL>h pr create`
# (`cat <<EOF`) blocks where its plain body passes: strip_data_heredocs fails closed on an unquoted body line that ends in an
# odd backslash, so the body stays in the command and the lexer is reached -- a false block listed in the
# Migration line (not cheaply excluded, since the strip is what would have to read the join).
_cpp_cj="$command"
case "$command" in *"$_CPP_BNL"*) _cpp_subl "$_CPP_BNL" "" "$command"; _cpp_cj=$_cpp_sl ;; esac
if [[ "$_cpp_matched" -eq 0 && "$_cpp_api" -eq 0 ]]; then
    # The lexer's top-level words are asked too (_cpp_lex_runs_create), but only when the text could
    # spell a create at all, so an ordinary command never pays for the lexer. The test runs on
    # copies with every character that is not a letter, digit, whitespace or command separator (; | & newline)
    # deleted -- one strip, not a list of spellings, so no quoting, escape, expansion, brace or pathname
    # pattern (`cr''eate`, `$'create'`, `c\reate`, `{gh,pr}`, `[c]reate`, `g$()h`) hides a word from it; the
    # second copy first drops ${...} and $(...) spans, as _cpp_lit's skeleton does, so `g${E}h` reads as gh.
    # A copy must hold gh and pr, and create or new; or, failing create and new, the raw command must hold a
    # character outside _CPP_SAFE, whitespace, separators and quotes (a shell-active one), since an
    # undecodable word in gh pr's subcommand slot (`gh pr "$sub"`, `gh pr $'cr\x65ate'`) is read by the matcher
    # too (an esc hit). A command with neither gh nor pr in either copy never reaches the lexer.
    # (copy 1 is made of the copy with each backslash-newline joined, _cpp_cj, so `g\<NL>h` is gh here too)
    # (each deletion runs through _cpp_del1, the same substitution in bounded time under bash 3.2)
    _cpp_del1 "[^A-Za-z0-9[:space:];|&]" "$_cpp_cj"; _cpp_pf=$_cpp_d1
    # copy 2 drops each ${...} / $(...) span, shortest match (_cpp_drop_spans, one awk pass), so `g${E}h` and
    # `g${E}h${F}` read as gh. Copy 1 is the load-bearing one: it keeps every letter of the command, so a word
    # inside a span (`x=$(gh pr create)`) is still in copy 1; copy 2 only ADDS the spliced spellings.
    _cpp_drop_spans "$command"; _cpp_del1 "[^A-Za-z0-9[:space:];|&]" "$_cpp_ds"; _cpp_pf2=$_cpp_d1
    _cpp_pf="$_cpp_pf;$_cpp_pf2"
    # A glob or a brace may spell gh or pr (`/usr/local/bin/g? pr create`, `gh p? create`, `{g,x}h pr
    # create`, `gh {p,x}r create`), so a command holding a glob character or a brace needs only one of gh and
    # pr in a copy; every other command needs both
    case "$command" in
        # An ANSI-C escape may spell gh or pr with no letter g or p in the text (`PAGER=$'\x67h pr
        # create #' git log`, `$'\147h'`, `$'gh \x70r'`), so a command holding `$'` and a backslash goes to the lexer
        # whatever its letters (the value reader decodes the escapes; $ is a shell-active character, so the
        # create/new test below is met too)
        *\$\'*\\*) ;;
        *[\*\?\[\{]*) [[ "$_cpp_pf" == *gh* || "$_cpp_pf" == *pr* ]] || exit 0 ;;
        # A command holding an expansion or backquote and the WORD gh goes to the lexer without pr,
        # since the expansion may be pr (the string reader then fails closed on it inside a string). The word is a token
        # of two letters-only copies that keep `=` and, in the second, the quotes as word boundaries (`bash -c 'gh "$P"
        # create'` reads `bash c gh P create`, `PAGER='gh "$P" create #'` reads `PAGER=gh P create`, `bash -c'gh "$P"
        # create'` reads `bash c'gh "P" create'`; `echo "$high"` has no such token and exits here)
        *[\$\`]*)
            if [[ "$_cpp_pf" != *gh* || "$_cpp_pf" != *pr* ]]; then
                _cpp_tb=' ;|&="'"'"
                _cpp_del1 "[^A-Za-z0-9[:space:];|&=]" "$_cpp_cj"; _cpp_pfa=$_cpp_d1
                _cpp_del1 "[^A-Za-z0-9[:space:];|&='\"]" "$_cpp_cj"; _cpp_pfb=$_cpp_d1
                # shellcheck disable=SC2101 # the class is inside the outer []
                case ";$_cpp_pfa;$_cpp_pfb;" in *[[:space:]$_cpp_tb]gh[[:space:]$_cpp_tb]*) ;; *) exit 0 ;; esac
                unset _cpp_tb _cpp_pfa _cpp_pfb
            fi ;;
        *) [[ "$_cpp_pf" == *gh* && "$_cpp_pf" == *pr* ]] || exit 0 ;;
    esac
    # shellcheck disable=SC2101 # the class is inside the outer []
    case "$_cpp_pf" in
        *create*|*new*) ;;
        *) case "$command" in *[![:space:]\;\|\&\'\"${_CPP_SAFE}]*) ;; *) exit 0 ;; esac ;;
    esac
    unset _cpp_pf _cpp_pf2
fi
# A size cap. The lexer and the flag reader are linear but run a bash loop per word, and a
# hook that outlives its timeout lets the command through, so a command over 64 KB is never read word by
# word. One that may run a create -- the matcher hit, or its text, with quotes and backslashes removed, holds
# the whole words gh, pr and create/new in that order with anything between them (_cpp_words_in_order, one
# linear awk pass, independent of what sits between them) -- blocks (fail closed), unless its
# directory positively has no .claude/maxine-agents.json. Prose that merely holds the letters ("high",
# "project", "new") has no such words and passes unread.
_cpp_bytes() { local LC_ALL=C; _cpp_nbytes=${#1}; }
_cpp_bytes "$command" 2>/dev/null || _cpp_nbytes=${#command}
if [[ "$_cpp_nbytes" -gt 65536 ]]; then
    # (over the cap a REST create is not read either: one whose words name gh, api and pulls blocks)
    if [[ "$_cpp_matched" -eq 0 && "$_cpp_api" -eq 1 ]]; then
        hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
        _cpp_cannot_evaluate "read a command this long" "the command is $_cpp_nbytes bytes (over 64 KB) and names gh api and pulls, so a REST pull-request create in it is not read; run it as a short command of its own"
    fi
    if [[ "$_cpp_matched" -eq 0 ]]; then
        # The words are read with the shell-active characters ($ ` ( ) { } [ ] * ? ! ~) deleted,
        # as the prefilter and _cpp_lit read a word (`g$()h` is gh, `{gh,pr}` is gh pr); quotes and backslashes
        # the reader drops itself. Two copies: the text as written, and the text with each ${ } / $( )
        # span dropped (_cpp_drop_spans: `g${E}h` is gh); a hit in EITHER counts, so neither a splice nor a span
        # that holds the create (`x=$(gh pr create)`) or an unclosed `${` before it hides the words. The class
        # is held in a variable: written inline, its `}` ends the ${ } early and nothing is deleted.
        _cpp_sa='[][$`(){}*?!~]'
        # An ANSI-C escape may spell a letter of gh or pr (`$'\x67h pr create'`, `\147h`): the four
        # letters' \xHH and \NNN forms (fixed width: \x takes two hex digits, an octal three, so these are the only
        # spellings) are written as the letters first, so the ordered-words reader sees them (bash substitutions,
        # linear in the text). A \u / \U escape takes one to four / one to eight digits (`\u67h`, `\u0067h`), which no
        # rewrite covers: a command over the cap holding a $' span with one blocks unread below.
        _cpp_cmd_t="$command"
        for _cpp_e in 'x67 147 g' 'x68 150 h' 'x70 160 p' 'x72 162 r'; do
            set -- $_cpp_e
            _cpp_cmd_t=${_cpp_cmd_t//"\\$1"/$3}; _cpp_cmd_t=${_cpp_cmd_t//"\\$2"/$3}
        done
        _cpp_del1 "$_cpp_sa" "$_cpp_cmd_t"; _cpp_wio1=$_cpp_d1
        _cpp_drop_spans "$_cpp_cmd_t"; _cpp_del1 "$_cpp_sa" "$_cpp_ds"; _cpp_wio2=$_cpp_d1
        _cpp_wrc=1
        for _cpp_w in "$_cpp_wio1" "$_cpp_wio2"; do
            _cpp_words_in_order "$_cpp_w"; _cpp_r=$?
            [[ "$_cpp_r" -eq 1 ]] || { _cpp_wrc=$_cpp_r; break; }   # a create in order (0), or the reader failed
        done
        if [[ "$_cpp_wrc" -eq 1 ]]; then
            # no gh pr create in order. Over the cap nothing reads gh pr's subcommand slot, so a command that names
            # gh then pr AND holds a shell-active character -- which could spell the subcommand at run time (`gh pr
            # $'cr\x65ate'`, `gh pr "$sub"`, `gh pr cr$()eate`) -- blocks, fail closed; one with neither passes
            # (`gh pr view 5`). A mention is not told apart over the cap: `echo gh pr "$x"` blocks too.
            _cpp_prc=1
            for _cpp_w in "$_cpp_wio1" "$_cpp_wio2"; do
                _cpp_words_in_order "$_cpp_w" "" pr; _cpp_r=$?
                [[ "$_cpp_r" -eq 1 ]] || { _cpp_prc=$_cpp_r; break; }
            done
            if [[ "$_cpp_prc" -eq 1 ]]; then
                # No gh pr in order, but a $' span with a \u or \U escape could spell either with
                # a digit count the rewrite above does not cover (`PAGER=$'\u67h pr create #' git log`): fail closed
                # (the \u must sit INSIDE a $'...' span -- `IFS=$'\n'; echo 'C:\Users\me'` holds one after
                # the span's closing quote and is not an escape. A regex, not a glob: between the opening $' and the \u
                # only characters that are not a quote, or a backslash before a character that is not u/U, may stand,
                # which a glob cannot say; `\'` inside the span does not end it)
                _cpp_ure="[$]'([^'\\\\]|\\\\[^uU])*\\\\[uU]"
                if [[ "$command" =~ $_cpp_ure ]]; then _cpp_ure=1; else _cpp_ure=0; fi
                case "$_cpp_ure" in
                    1)
                        hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
                        _cpp_cannot_evaluate "read a command this long" "the command is $_cpp_nbytes bytes (over 64 KB) and holds an ANSI-C \\u or \\U escape, which could spell gh pr and is not decoded at this size; run gh pr create as a short command of its own, with a long body in --body-file" ;;
                esac
                exit 0
            fi
            if [[ "$_cpp_prc" -eq 0 ]]; then
                # shellcheck disable=SC2101 # the class is inside the outer []
                case "$command" in *[![:space:]\;\|\&\'\"${_CPP_SAFE}]*) ;; *) exit 0 ;; esac
                hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
                _cpp_cannot_evaluate "read a command this long" "the command is $_cpp_nbytes bytes (over 64 KB), names gh pr and holds an expansion, pattern or escape that could spell gh pr's subcommand, so it is not read; run gh pr as a short command of its own, with a long body in --body-file"
            fi
            _cpp_wrc=$_cpp_prc   # the reader failed: blocked below
        fi
        if [[ "$_cpp_wrc" -ne 0 ]]; then
            hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
            _cpp_cannot_evaluate "read the command's words" "the ordered-words reader failed (rc $_cpp_wrc) on a ${_cpp_nbytes}-byte command"
        fi
    fi
    hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
    _cpp_cannot_evaluate "read a command this long" "the command is $_cpp_nbytes bytes (over 64 KB) and spells gh pr create, so it is not read; run gh pr create as a short command of its own, with a long body in --body-file"
fi
if [[ "$_cpp_matched" -eq 0 ]]; then
    # rc 0: a create; rc 1: none; anything else is the ordered-words reader failing on a command the lexer
    # could not read: that blocks, never passes
    _cpp_lex_runs_create "$command"; _cpp_lrc=$?
    [[ "$_cpp_lrc" -eq 1 ]] && exit 0
    if [[ "$_cpp_lrc" -eq 5 ]]; then
        hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
        _cpp_cannot_evaluate "read the command's words" "the lexer could not read the command, which names gh pr with a character that could spell its subcommand" \
            "The command was not shown to run gh pr create: it is blocked because it could not be read. Run gh pr as a short command of its own, with a long body in --body-file."
    fi
    if [[ "$_cpp_lrc" -ne 0 ]]; then
        hook_payload_unadopted "$payload" "$payload_cwd" && exit 0
        _cpp_cannot_evaluate "read the command's words" "the lexer could not read the command and the ordered-words reader failed (rc $_cpp_lrc)"
    fi
fi
# from here on the command is a matched gh pr create: an exit that is neither the allow (0) nor
# the block (2) -- a bash error the code above never saw -- blocks too
# A pending non-blocking note is printed with any block, since exit 2 is the path whose stderr the agent sees
# shellcheck disable=SC2154 # the trap body sets _cpp_x first
trap '_cpp_x=$?; if [ "$_cpp_x" -ne 0 ] && [ "$_cpp_x" -ne 2 ]; then echo "Pre-PR gate could not evaluate (unexpected exit $_cpp_x); blocking." >&2; exit 2; elif [ "$_cpp_x" -eq 2 ] && [ -n "${HOOK_ADVICE:-}" ]; then printf "%s\n" "$HOOK_ADVICE" >&2; fi' EXIT   # stderr-ok: exit-2 block path

# The on-switch. A directory that positively has no .claude/maxine-agents.json (judged without
# git) is not ours: exit before any git call. Then land in it, so the repo root and config that
# hook_devloop_enabled and everything after it resolve are that directory's, not the process's.
hook_resolve_run_dir "$command" "$payload_cwd"
hook_onswitch_present
case $? in
    0) ;;
    1) exit 0 ;;   # the directory the command runs in positively has no .claude/maxine-agents.json
    *) _cpp_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
hook_enter_payload_cwd "$HOOK_ONSWITCH_DIR"
case $? in
    0|1) ;;   # entered, or positively absent (the hook's own cwd stands)
    *) _cpp_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac

hook_devloop_enabled
case $? in
    0) ;;
    1) exit 0 ;;   # no .claude/maxine-agents.json, or enabled:false
    *) _cpp_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
devloop_heartbeat "check-pre-pr.sh"

# Jurisdiction cross-check. The on-switch above has already judged, and entered, the
# tree the command runs in -- a leading `cd` into a DIFFERENT adopted repo is gated by THAT repo's
# config, and only an unadopted target exits there -- so the repo root compared against here is that
# tree's own and "a different repo" is not reachable on a provable chain; the check stays as a
# fail-closed backstop (an unreadable identity still blocks).
# Leading `cd <dir> &&` segments apply in order (`cd a && cd b && gh pr
# create` runs in b, the tree the stamp hook stamped); hook_resolve_run_dir resolved that once, as an
# absolute path (HOOK_RUN_DIR). A command whose cds/`git -C` are not all leading (`gh pr
# create; cd /x`, `git -C /x log; gh pr create`) is ambiguous: it is blocked below.
if [[ "$HOOK_RUN_PROVABLE" -eq 1 ]]; then
    lead_target="$HOOK_RUN_DIR"
    jur_target="$lead_target"
else
    lead_target=""
    jur_target=""   # ambiguous -> in jurisdiction (enforce)
fi
hook_in_jurisdiction "$jur_target"
case $? in
    0) ;;
    1) exit 0 ;;   # positively a different repo, or not a repository
    *) _cpp_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac

# Land in the working tree where `gh pr create` will ACTUALLY run.
hook_enter_payload_cwd "$payload_cwd"
case $? in
    0|1) ;;   # entered, or positively absent (the hook's own cwd stands)
    *) _cpp_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
# An unprovable command is blocked, not guessed at: falling back to the first `cd` anywhere (a regex
# that cannot see `"cd" wtB` or `c''d wtB`) would admit every shape the resolver refused on the
# payload cwd's stamp.
if [[ "$HOOK_RUN_PROVABLE" -ne 1 ]]; then
    _cpp_cannot_evaluate "find the tree gh pr create runs in" \
        "the command's shape does not prove which directory gh pr create runs in. Run it as 'cd <dir> && gh pr create ...' (cd links joined by && only), with every command word spelled plainly (no quote, backslash or expansion in it: \"cd\", \\cd, c''d, \$x) and no cd/pushd/popd/source/eval/git -C, keyword or subshell after the leading chain"
fi
[[ -n "$lead_target" && -d "$lead_target" ]] && cd "$lead_target" 2>/dev/null || true

hook_git "read the git-common-dir" rev-parse --git-common-dir
case $? in
    0) git_common="$HOOK_GIT_OUT" ;;
    1)
        # not a repository: nothing to gate -- unless this is inside the consumer repo itself
        hook_cwd_in_consumer_root && _cpp_cannot_evaluate "read the git-common-dir" "git says $(pwd) is not a repository, but it is inside the maxine-agents repo"
        exit 0
        ;;
    *) _cpp_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
git_common_abs=$(cd "$git_common" 2>/dev/null && pwd) || _cpp_cannot_evaluate "resolve the git-common-dir" "cannot enter $git_common"
main_root=$(dirname "$git_common_abs")

# _cpp_head_unborn -- rc 0 only when HEAD names a branch that does not exist at all (no packed
# entry, no loose file): a fresh repo or orphan branch. A loose ref file that does not parse is a
# corrupt ref, not an unborn one (git prints the same message for both).
_cpp_head_unborn() {
    local ref
    hook_git "read HEAD's ref" symbolic-ref -q HEAD || return 1
    ref="$HOOK_GIT_OUT"
    [[ -n "$ref" ]] || return 1
    LC_ALL=C git show-ref --verify -q "$ref" 2>/dev/null && return 1
    hook_git "locate HEAD's ref" rev-parse --git-path "$ref" || return 1
    [[ -n "$HOOK_GIT_OUT" && ! -e "$HOOK_GIT_OUT" ]] || return 1
    return 0
}
head_sha=""; head_unborn=0
hook_git "resolve HEAD" rev-parse --verify HEAD
case $? in
    0) head_sha="$HOOK_GIT_OUT" ;;
    *)
        if _cpp_head_unborn; then
            head_unborn=1   # no commit to gate; an explicit --head below is still gated
        else
            _cpp_cannot_evaluate "resolve HEAD" "$HOOK_EVAL_ERR"
        fi
        ;;
esac
[[ -n "$head_sha" || "$head_unborn" -eq 1 ]] || _cpp_cannot_evaluate "resolve HEAD" "git printed no sha"
gate_branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD")

# `gh pr create --head <ref>` / `-H <ref>` / `--head=<ref>` opens the PR from
# THAT branch, not the cwd's HEAD: gate the named ref's sha (and its branch
# marker). An unresolvable ref is a block -- there is nothing to look a stamp
# up by. (`owner:branch` is accepted; the owner prefix is dropped.)
# The flags are read from the command's top-level words (lib/jurisdiction.sh's lexer), not from
# whitespace-split text: a `--head` or `--base` inside a quoted --body is a word, not a flag. gh keeps the
# LAST of a repeated flag, and reads a short-flag cluster as boolean letters up to the first that takes a
# value (`-dHb` is -d plus -H b), while a first-wins scan keeps the first and sees no flag in a cluster.
# --head is resolved here, once, for every leg (a first-wins whitespace scan read by the tests-green leg
# would misread shapes that only the review-clean leg blocked). What
# leaves the head untold blocks whenever gate.prRequires arms a leg (tests-green or review-clean; an
# observe/advisory [] is not armed): a repeated --head, a cluster carrying H, a --head value that is not
# one literal word, a word in flag position that is not a literal (an expansion could become a flag), more
# than one gh pr create, a command the lexer cannot read to its end, a `gh ... pr ... create` run that is
# not in command position (a mention: `echo gh pr create`) or has words between gh, pr and create
# (`gh -R o/r pr create`), and a hidden create: any top-level assignment or non-literal word (an A or X
# record) whose raw text has `gh`, whitespace and `pr` in it, with any of gh's flags between them and
# quotes inside either word (`X=$(gh pr create ...)`, `"$(gh pr ...)"`, a backtick, `$(gh -R o/r pr ...)`,
# `$(g''h pr ...)`), any redirection target (an r record, `2>"$(gh pr ...)"`, `<<< "$(...)"`) with the same in
# it, any unquoted heredoc body with a $( ) or backtick followed by gh and pr (its expansions run even
# for cat; a plain mention in the body is text), and any heredoc body (an h record, quoted or not) that
# runs gh pr create as devloop_cmd_runs_gh_pr reads it and that strip_data_heredocs keeps (a body fed to
# an interpreter, or any body inside a $( ), which strip_data_heredocs does not strip, so a body line
# that starts with gh pr create inside `$(cat <<B ...)` blocks too: fail closed). The hidden create is looked for
# directly, not by comparing how many creates the lexer and the matcher each see: the counts can tie
# while each sees a create the other misses. A literal quoted word (`--title "a; gh pr create"`, a commit
# message that says gh pr create) is text and passes; so does a $( ) whose heredoc body only mentions it
# in running text (`--body "$(cat <<'B' ... see gh pr create ...)"`: the body is its own h record, and
# the matcher needs gh at the start of a line or after a separator). The spellings the matcher still
# misses, so that the hook never fires on them alone, are listed under "Known limits" at the top
#. A --base problem (repeated, in a cluster, not one literal word) blocks only in the
# review-clean leg, the only one that reads the base. The lexer reads the raw command (heredoc bodies
# included, as hook_resolve_run_dir does: the stripped text keeps a `<<EOF` opener with no body, which the
# lexer cannot read past); the stripped text (<stripped command>) only tells a data heredoc body from a
# run one.
_cpp_create_flags() { # <raw command> <stripped command>; prints "bad <reason>", or "head <value>" then "base <value>" / "basebad <reason>"
    local recs k a v i j c n=0 incr=0 nb=0 nh=0 ncmd=0 nlex=0 nment=0 val="" hval="" bbad="" expect="" w ended=0
    # gh, then any of gh's own flags (each with an optional value word; a $, quote or backquote word may expand
    # to one), then pr
    local ghgap='([[:space:]\]+[-$"'"'"'`][^[:space:]]*([[:space:]\]+[^[:space:]]+)?)*'
    local q="[\"']*"   # quotes inside gh and pr (`g''h`, `"gh"`) spell the same words to the shell
    local hidre="(^|[^A-Za-z0-9_.-])${q}g${q}h${q}${ghgap}[[:space:]\\]+${q}p${q}r"
    local hexpre="(\\\$\\(|\`)(.*[^A-Za-z0-9_.-])?${q}g${q}h${q}${ghgap}[[:space:]\\]+${q}p${q}r"   # an expansion in an unquoted body that runs gh pr

    local -a K=() A=() V=()
    recs=$(_jur_lex "$1") || { echo "bad the command could not be read"; return 0; }
    while IFS=$'\t' read -r k a v; do K[n]="$k"; A[n]="$a"; V[n]="$v"; n=$((n + 1)); done <<CPPLEXEOF
$recs
CPPLEXEOF
    i=0
    _cpp_seg_reset; _cpp_hid_reset; _cpp_api_reset
    while [ "$i" -lt "$n" ]; do
        k="${K[i]:-}"; a="${A[i]:-}"; v="${V[i]:-}"; i=$((i + 1))
        # The REST create reader sees every word and judges each simple command at its end
        case "$k" in o) _cpp_api_end ;; w) _cpp_api_word "$a" "$v" ;; esac
        # a shell -c / eval string or a pipe into a shell that runs a create
        _cpp_hid_step "$k" "$a" "$v"
        if [ -n "$_ch_why" ]; then echo "bad ${_ch_why}, so its head cannot be told"; return 0; fi
        if [ "$k" = e ]; then echo "bad the command could not be read to its end ($a), so its head cannot be told"; return 0; fi
        if [ "$k" = o ]; then _cpp_seg_reset; incr=0; expect=""; [ "$a" = end ] && ended=1; continue; fi
        if [ "$k" = h ]; then
            # a heredoc body (a = q|u, v = the body): data unless it runs gh pr create and
            # strip_data_heredocs keeps it, or it is unquoted and one of its expansions runs gh pr
            _cpp_unesc "$v" || { echo "bad a heredoc body could not be read, so its head cannot be told"; return 0; }
            if [ "$a" != q ] && [[ "$_cpp_u" =~ $hexpre ]]; then
                echo "bad gh pr may run inside a substitution in an unquoted heredoc body, so its head cannot be told"; return 0
            fi
            if devloop_cmd_runs_gh_pr "$_cpp_u" '(create|new)' && [[ "$2" == *"$_cpp_u"* ]]; then
                echo "bad a heredoc body that is not stripped as data (fed to an interpreter, or inside \$( )) runs gh pr create, so its head cannot be told"; return 0
            fi
            if devloop_cmd_mentions_gh_api_pulls "$_cpp_u" && [[ "$2" == *"$_cpp_u"* ]]; then
                _cpp_api_body "$_cpp_u"
                case $? in
                    0) echo "bad a heredoc body that is not stripped as data runs a REST pull-request create (gh api POST .../pulls), or has a line that runs gh api on pulls and cannot be read, so its head cannot be told"; return 0 ;;
                    3) echo "bad a line that runs gh api on pulls sits in a multi-line quote, so it cannot be read"; return 0 ;;
                esac
            fi
            continue
        fi
        if [ "$k" = r ]; then
            # a redirection target: its $( ) or backtick runs like any word's
            _cpp_unesc "$a" || { echo "bad a redirection target could not be read, so its head cannot be told"; return 0; }
            # one quoted literal read by a data command (`grep x <<< "see gh pr view"`) runs nothing
            if [[ "$_cpp_u" =~ $hidre ]] && ! { _cpp_r_literal "$_cpp_u" && _cpp_data_cw "$_ch_cw"; }; then
                echo "bad gh pr may run inside a substitution in a redirection target, so its head cannot be told"; return 0
            fi
            continue
        fi
        [ "$k" = w ] || continue
        case "$a" in
            A|X)
                _cpp_unesc "$v" || { echo "bad a word could not be read, so its head cannot be told"; return 0; }
                # (the regex only for a word whose letters hold g h p r in order, which every hidre
                # match does -- a REST create's thousands of name=value fields are assignment-shaped words, and the
                # regex on each one was most of its cost)
                if case "$_cpp_u" in *g*h*p*r*) true ;; *) false ;; esac && [[ "$_cpp_u" =~ $hidre ]]; then
                    echo "bad gh pr may run inside a substitution, backtick or expanded string, so its head cannot be told"; return 0
                fi
                if _cpp_api_sub "$_cpp_u"; then
                    echo "bad a REST pull-request create (gh api ... pulls) may run inside a substitution or backtick, so its head cannot be told"; return 0
                fi ;;
        esac
        if [ "$incr" -eq 0 ]; then
            # find each `gh ... pr ... create` run in the segment (_cpp_seg_step): a command (ncmd), one with
            # words between gh, pr and create (nlex), or a mention (nment). Both of the latter block below.
            # (not through a gh api call's arguments, as in _cpp_lex_runs_create)
            [ "$_ca_st" -ne 2 ] || [ "$_ca_cmdpos" -ne 1 ] || continue
            _cpp_seg_step "$a" "$v"
            case "$_cs_hit" in
                cmd) incr=1; ncmd=$((ncmd + 1)) ;;
                lex) incr=1; nlex=$((nlex + 1)) ;;
                ment) incr=1; nment=$((nment + 1)) ;;
                # Gh, pr or the subcommand spelled with an escape or expansion the reader does not
                # decode, or an expansion in the subcommand slot: what runs cannot be told, so block (fail closed)
                esc) echo "bad ${_cs_esc}; write gh, pr and the subcommand as plain words"; return 0 ;;
            esac
            continue
        fi
        # inside a gh pr create's arguments
        if [ -n "$expect" ]; then
            case "$expect" in
                base) case "$a" in L|S) val="$v" ;; *) [ -n "$bbad" ] || bbad="the --base value is not one literal word" ;; esac ;;
                head) case "$a" in L|S) hval="$v" ;; *) echo "bad the --head value is not one literal word"; return 0 ;; esac ;;
            esac
            expect=""; continue
        fi
        case "$a" in
            L|S) w="$v" ;;
            *) echo "bad a gh pr create argument in flag position is not a literal word, so its base and head cannot be told"; return 0 ;;
        esac
        # a cluster of short flags: boolean letters up to the first that takes a value. An H or B there
        # (`-dHb` is -d plus -H b) blocks; the attached forms -Hx / -Bx, and a value that merely holds the
        # letter (-tHotfix is a title), are not clusters
        case "$w" in
            --*|-) ;;
            -?*)
                j=1; c=""
                while [ "$j" -lt "${#w}" ]; do
                    c="${w:$j:1}"
                    case "$c" in a|b|B|F|H|l|m|p|R|r|T|t) break ;; esac
                    c=""; j=$((j + 1))
                done
                if [ "$j" -gt 1 ]; then
                    case "$c" in
                        H) echo "bad a clustered short flag ($w) carries --head"; return 0 ;;
                        B) [ -n "$bbad" ] || bbad="a clustered short flag ($w) carries --base"
                           [ "$((j + 1))" -lt "${#w}" ] || expect=skip ;;   # `-dB main`: gh takes the next word as the base
                        ?) [ "$((j + 1))" -lt "${#w}" ] || expect=skip ;;   # `-dt Title`: the next word is the value
                    esac
                    continue
                fi
                ;;
        esac
        case "$w" in
            --base|-B) nb=$((nb + 1)); expect=base ;;
            --base=*) nb=$((nb + 1)); val="${w#--base=}" ;;
            -B=*) nb=$((nb + 1)); val="${w#-B=}" ;;   # gh reads -B=x as x
            -B?*) nb=$((nb + 1)); val="${w#-B}" ;;
            --head|-H) nh=$((nh + 1)); expect="head" ;;
            --head=*) nh=$((nh + 1)); hval="${w#--head=}" ;;
            -H=*) nh=$((nh + 1)); hval="${w#-H=}" ;;   # gh reads -H=x as x, not =x
            -H?*) nh=$((nh + 1)); hval="${w#-H}" ;;
            -a|--assignee|-b|--body|-F|--body-file|-l|--label|-m|--milestone|-p|--project|-R|--repo|-r|--reviewer|-T|--template|-t|--title|--recover) expect=skip ;;
        esac
    done
    [ "$ended" -eq 1 ] || { echo "bad the command could not be read to its end, so its head cannot be told"; return 0; }
    # A REST create counts as a create: one per command, never behind a word this gate does not read as a
    # wrapper (xargs, find -exec, ionice, flock ...), and gated on its head= / base= fields
    [ "$_ca_ncmd" -eq 0 ] || [ "$((ncmd + nlex + _ca_ncmd))" -le 1 ] || { echo "bad the command opens $((ncmd + nlex + _ca_ncmd)) pull requests (gh pr create, gh api POST .../pulls): one PR create per command"; return 0; }
    [ "$_ca_nment" -eq 0 ] || { echo "bad the command runs gh api POST .../pulls (a REST pull-request create) behind a word this gate does not read as a wrapper (as in xargs gh api ... or find -exec gh api ...), so the create it runs cannot be told; run it as the command word, alone or behind env, command, exec, nohup, time, sudo, nice, timeout or stdbuf"; return 0; }
    if [ "$_ca_ncmd" -eq 1 ]; then
        [ "$nment" -eq 0 ] || { echo "bad the command mentions gh pr create outside command position next to a REST create, so the create it runs cannot be told"; return 0; }
        [ -z "$_ca_rbad" ] || { echo "bad $_ca_rbad"; return 0; }
        printf 'head %s\nbase %s\nrest 1\n' "$_ca_head" "$_ca_base"
        return 0
    fi
    # A second create counts however its pr or create is quoted (`gh p'r' create`, `gh pr "create"`,
    # _cpp_seg_step), so two creates never reach the stacked-base leg's default-branch fallback below
    [ "$((ncmd + nlex))" -le 1 ] || { echo "bad the command runs gh pr create $((ncmd + nlex)) times: one PR create per command"; return 0; }
    # The mention may be a create behind a word the matcher does not read as a wrapper (`ionice gh pr
    # create`): what that word does with its arguments is unknown, so the block names both readings
    [ "$nment" -eq 0 ] || { echo "bad the command mentions gh pr create outside command position (behind a word this gate does not read as a wrapper, as in ionice gh pr create, or as text, as in echo gh pr create), so the create it runs cannot be told; run gh pr create as the command word, alone or behind env, command, exec, nohup, time, sudo, nice, timeout or stdbuf, and put such text in --body-file"; return 0; }
    [ "$nlex" -eq 0 ] || { echo "bad gh pr create is written with words between gh, pr and create (gh -R o/r pr create); put gh's flags after create"; return 0; }
    # the matcher saw a create, but the lexer found none in command position: only a phantom is left by
    # the checks above (`x\<newline>gh pr create`, which bash joins into one word): fail closed
    if [ "$ncmd" -eq 0 ]; then
        echo "bad gh pr create runs inside a substitution, heredoc or quoted string, so its head cannot be told"; return 0
    fi
    [ "$nh" -le 1 ] || { echo "bad --head is given $nh times (gh keeps the last; this gate cannot tell which was meant)"; return 0; }
    [ "$nb" -le 1 ] || [ -n "$bbad" ] || bbad="--base is given $nb times (gh keeps the last; this gate cannot tell which was meant)"
    printf 'head %s\n' "$hval"
    if [ -n "$bbad" ]; then printf 'basebad %s\n' "$bbad"; else printf 'base %s\n' "$val"; fi
    return 0
}
# --- plugin-version leg ----------------------------------------------------
# The installed plugin below the repo's minPluginVersion (a string or a map per plugin in
# .claude/maxine-agents.json; env MAXINE_AGENTS_MINPLUGINVERSION overrides) blocks the create with the
# update-and-reload line, whatever gate.prRequires arms: the gate contract the repo relies on may
# be absent from the older copy. An installed version that cannot be read never meets a minimum.
if _cpp_min_lines=$(devloop_repo_min_unmet); then
    {
        echo "Pre-PR gate: plugin below this repo's minimum -- update before opening a PR:"
        printf '%s\n' "$_cpp_min_lines" | sed 's/^/  /'
    } >&2
    exit 2
fi

pr_requires_raw=$(devloop_config gate.prRequires '["tests-green","review-clean"]')
# the key is defaulted, so it never reads empty: empty is a failed read, not "no legs"
[[ -n "$pr_requires_raw" ]] || _cpp_cannot_evaluate "read gate.prRequires" "the config read returned nothing"
_cpp_armed=0
case "$pr_requires_raw" in *'"tests-green"'*|*'"review-clean"'*) _cpp_armed=1 ;; esac
_cpp_flags=$(_cpp_create_flags "$command" "$stripped_command")
pr_head_ref=""; pr_base=""; pr_base_bad=""
case "$_cpp_flags" in
    "bad "*)
        if [[ "$_cpp_armed" -eq 1 ]]; then
            echo "Pre-PR gate: ${_cpp_flags#bad }. Write gh pr create with each flag once and literal values." >&2
            exit 2
        fi
        _cpp_flags="" ;;   # no leg armed (observe/advisory): nothing reads the head or base
    "head "*) ;;
    *) _cpp_cannot_evaluate "read the gh pr create flags" "the flag reader printed no head line" ;;
esac
while IFS= read -r _cpp_line; do
    case "$_cpp_line" in
        "head "*) pr_head_ref="${_cpp_line#head }" ;;
        "base "*) pr_base="${_cpp_line#base }" ;;
        "basebad "*) pr_base_bad="${_cpp_line#basebad }" ;;
        "rest "*) _cpp_rest=1 ;;   # the create is a REST one (its base is never a stacked parent)
    esac
done <<CPPFLAGSEOF
$_cpp_flags
CPPFLAGSEOF
if [[ -n "$pr_head_ref" ]]; then
    pr_head_ref="${pr_head_ref#*:}"
    named_sha=$(git rev-parse --verify -q "refs/heads/$pr_head_ref^{commit}" 2>/dev/null \
        || git rev-parse --verify -q "refs/remotes/origin/$pr_head_ref^{commit}" 2>/dev/null \
        || git rev-parse --verify -q "$pr_head_ref^{commit}" 2>/dev/null || true)
    if [[ -z "$named_sha" ]]; then
        {
            echo "Pre-PR gate: gh pr create --head '$pr_head_ref' names a ref that does not resolve locally."
            echo "Fetch or create the branch (git fetch origin), run the gate against it, and try again."
        } >&2
        exit 2
    fi
    head_sha="$named_sha"
    gate_branch="$pr_head_ref"
fi

# _cpp_base_head <norm command> -- prints the --head value the replaced gate rule read, exactly by its rule
# (empty when it read none). It exists so that, for head reading, this gate is never weaker than the
# old one once a leg is armed: it blocks or gates on the same head the old one did. With
# gate.prRequires [] no leg is armed and this check does not run, so nothing is gated in that mode: an
# old-rule head that does not resolve no longer blocks there (only a literal --head the lexer reads does,
# below). The old rule took the LEFTMOST `gh pr create` anywhere in the
# text (no separator needed, so inside `bash -c '...'` or an echoed string too), cut the rest at the
# first `;`, `&&` or `||`, and took the FIRST --head / -H / --head= / -Hx among the whitespace-split
# tokens, $( ) and quoted text included. A second create spelled so that the lexer and the
# hidden-create pattern miss it (`--body "$(g''h pr create -H x)"`, `"$(gh -R o/r pr create -H x)"`)
# carries its --head among those tokens, so this rule still sees it, and a later --head in prose
# (`--title "docs: --head x is ignored"`) is not read, as it was not before.
_cpp_base_head() {
    local args="" tok take=0
    set -f   # this runs in $( ): the unquoted token loop must not glob, nor did it matter before
    if [[ "$1" =~ gh[[:space:]]+pr[[:space:]]+create[[:space:]]+(.*) ]]; then
        args="${BASH_REMATCH[1]}"
        args="${args%%;*}"; args="${args%%&&*}"; args="${args%%||*}"
    fi
    for tok in $args; do
        if [ "$take" -eq 1 ]; then printf '%s\n' "$tok"; return 0; fi
        case "$tok" in
            --head|-H) take=1 ;;
            --head=*) printf '%s\n' "${tok#--head=}"; return 0 ;;
            -H=*) printf '%s\n' "${tok#-H=}"; return 0 ;;   # as gh and the lexer read it
            -H?*) printf '%s\n' "${tok#-H}"; return 0 ;;
        esac
    done
    return 0
}
# when a leg is armed, the head the old rule reads must resolve to the head gated here: a value that
# does not resolve (the old gate blocked it), or names another commit (the old gate gated that one), blocks
if [[ "$_cpp_armed" -eq 1 ]]; then
    _devloop_nl_semi "$stripped_command"; _cpp_hv=$(_cpp_base_head "$_dl_norm")
    if [[ -n "$_cpp_hv" ]]; then
        _cpp_hv="${_cpp_hv#\"}"; _cpp_hv="${_cpp_hv%\"}"
        _cpp_hv="${_cpp_hv#\'}"; _cpp_hv="${_cpp_hv%\'}"
        _cpp_hv="${_cpp_hv#*:}"
        _cpp_hv="${_cpp_hv%)}"
        _cpp_hsha=$(git rev-parse --verify -q "refs/heads/$_cpp_hv^{commit}" 2>/dev/null \
            || git rev-parse --verify -q "refs/remotes/origin/$_cpp_hv^{commit}" 2>/dev/null \
            || git rev-parse --verify -q "$_cpp_hv^{commit}" 2>/dev/null || true)
        if [[ -z "$_cpp_hsha" || "$_cpp_hsha" != "$head_sha" ]]; then
            {
                echo "Pre-PR gate: the command names --head '$_cpp_hv' where this gate reads ${pr_head_ref:-no --head}, so its head cannot be told."
                echo "Write gh pr create with one --head (or none), outside any \$( ), backtick or quoted body."
            } >&2
            exit 2
        fi
    fi
fi
# an unborn HEAD with no --head: there is no commit to open a PR from, so nothing to gate
[[ -z "$head_sha" && "$head_unborn" -eq 1 ]] && exit 0

# --- lint leg (optional; absent = skipped) ---------------------------------
lint_cmd=$(devloop_config gate.lint)
if [[ -n "$lint_cmd" ]]; then
    wt_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "$main_root")
    if lint_out=$(cd "$wt_root" && eval "$lint_cmd" 2>&1); then
        :
    else
        {
            echo "Pre-PR gate: gate.lint ('$lint_cmd') reported a failure."
            echo "$lint_out"
        } >&2
        exit 2
    fi
fi

# Returns 0 when the branch diff (merge-base with the default branch .. $1) is wholly doc-only, and
# sets cpp_base_ref / cpp_mb for the caller's message. Fails closed (returns 1) when the default
# branch does not resolve, there is no merge-base, or the branch has no commits of its own.
_cpp_branch_doc_only() {
    # the default branch as an exact full ref: a short "origin/main" resolves to a local branch or tag of
    # that name first, which would let the PR head judge its own branch diff
    cpp_base_ref=$(devloop_default_base_ref)
    [[ -n "$cpp_base_ref" ]] || return 1
    cpp_mb=$(git merge-base "$cpp_base_ref" "$1" 2>/dev/null || echo "")
    [[ -n "$cpp_mb" && "$cpp_mb" != "$1" ]] || return 1
    [[ "$(devloop_is_doc_only_diff "$cpp_mb" "$1")" == "1" ]]
}

# --- tests-green marker leg (gated on gate.prRequires membership) ---------
# Wrapped in a function so the review-clean leg below can run
# after it; every success path is `return 0`, every block still `exit 2`.
_cpp_tests_green_leg() {
pr_requires_raw=$(devloop_config gate.prRequires '["tests-green","review-clean"]')
# the key is defaulted, so it never reads empty: empty is a failed read, not "no legs"
[[ -n "$pr_requires_raw" ]] || _cpp_cannot_evaluate "read gate.prRequires" "the config read returned nothing"
requires_tests_green=0
if [[ "$pr_requires_raw" == *'"tests-green"'* ]]; then
    requires_tests_green=1
fi

[[ "$requires_tests_green" -eq 1 ]] || return 0

# AI-team F4: per-branch marker fast path. When the CURRENT branch holds
# its own tests-green marker (written by stamp-tests-green.sh's F4 half)
# and its sha matches HEAD, the gate is satisfied regardless of the
# legacy HEAD marker's state — so N concurrent lanes can't invalidate
# each other's stamps. Anything short of an exact per-branch match falls
# through to the legacy logic below byte-for-byte (single-branch
# consumers see zero change). Slug: lib/branch-slug.sh's devloop_branch_slug
# — the same function the writer (stamp-tests-green.sh) and
# merge-queue.sh source, so this can never compute a different path than
# the one the marker was actually written at.
#
# The marker for the EXACT sha being gated is looked up first
# (sha-<full40sha>-tests-green.json, written on every stamp). The shared HEAD
# marker is one file for the whole repo -- parallel worktrees overwrite it --
# and a detached HEAD has no branch marker, so neither can be trusted to hold
# THIS sha; the sha marker can only ever hold its own. The JSON's sha must
# agree with the file name. HEAD-tests-green.json remains the last resort.
sha_marker="$main_root/.claude/.pr-checks/sha-${head_sha}-tests-green.json"
if [[ -f "$sha_marker" ]]; then
    sha_marker_sha=$(_devloop_getpath "$(cat "$sha_marker" 2>/dev/null)" sha)
    if [[ -n "$sha_marker_sha" && "$sha_marker_sha" == "$head_sha" ]]; then
        return 0
    fi
fi

# The merge-gate stamp (merge-<sha>.json, written only by scripts/merge-gate.sh) also proves
# tests-green for its exact head. A foreground cap below the suite's runtime can never write a
# tests-green marker, but merge-gate ran the same suite on this exact head in a clean worktree. The
# stamp's sha must equal the head and its suite the resolved committed suite (gate.merge, else
# gate.test, control chars stripped as guard-risk-tier.sh does); an empty suite, a missing or
# unparseable stamp, or any mismatch falls through to the logic below unchanged.
# shellcheck source=/dev/null
. "$_cpp_dir/../lib/committed-config.sh" 2>/dev/null || _cpp_libfail="${_cpp_libfail:-committed-config.sh}"
_cpp_libfail_check "$command"
# the stamp is read first: a create with no stamp pays no config cost
mg_stamp="$main_root/.claude/.pr-checks/merge-${head_sha}.json"
if [[ -n "$head_sha" && -s "$mg_stamp" ]]; then
    mg_suite=$(devloop_committed_config gate.merge "")
    [[ -n "$mg_suite" ]] || mg_suite=$(devloop_committed_config gate.test "")
    if [[ -n "$mg_suite" ]]; then
        mg_sj=$(cat "$mg_stamp" 2>/dev/null || true)
        if [[ -n "$mg_sj" && "$(_devloop_getpath "$mg_sj" sha)" == "$head_sha" \
           && "$(_devloop_getpath "$mg_sj" suite)" == "$(printf '%s' "$mg_suite" | tr -d '\000-\037\177')" ]]; then
            return 0
        fi
    fi
fi

cur_branch="$gate_branch"
if [[ -n "$cur_branch" && "$cur_branch" != "HEAD" ]]; then
    cur_branch_slug=$(devloop_branch_slug "$cur_branch")
    branch_marker="$main_root/.claude/.pr-checks/branch-${cur_branch_slug}-tests-green.json"
    if [[ -f "$branch_marker" ]]; then
        branch_marker_sha=$(_devloop_getpath "$(cat "$branch_marker" 2>/dev/null)" sha)
        if [[ -n "$branch_marker_sha" && "$branch_marker_sha" == "$head_sha" ]]; then
            return 0
        fi
    fi
fi

marker="$main_root/.claude/.pr-checks/HEAD-tests-green.json"

if [[ ! -f "$marker" ]]; then
    # no stamp at all: a branch that is doc-only against the default branch has no code to gate
    if _cpp_branch_doc_only "$head_sha"; then
        hook_advice_add "[gate] branch diff vs $cpp_base_ref (merge-base $cpp_mb) matches gate.docOnlyGlobs — no code to gate; allowing without a stamp."
        return 0
    fi
    cat >&2 <<EOF
Pre-PR gate: no tests-green stamp at $marker.

Run the configured gate.test command and try again. The PostToolUse
stamp-tests-green hook records HEAD when a gate.stampCommands run passes.
EOF
    exit 2
fi

marker_sha=$(_devloop_getpath "$(cat "$marker" 2>/dev/null)" sha)

if [[ "$marker_sha" == "$head_sha" ]]; then
    return 0
fi

# --- Grace path 1: linear doc-only catch-up ---
doc_only_ok=0
if [[ -n "$marker_sha" ]] && git cat-file -e "${marker_sha}^{commit}" 2>/dev/null \
   && git merge-base --is-ancestor "$marker_sha" "$head_sha" 2>/dev/null; then
    doc_only_ok=$(devloop_is_doc_only_diff "$marker_sha" "$head_sha")
fi

if [[ "$doc_only_ok" == "1" ]]; then
    hook_advice_add "[gate] stamp SHA $marker_sha != HEAD $head_sha, but all intervening commits match gate.docOnlyGlobs — stamp still valid."
    return 0
fi

# --- Grace path 2: doc-only BRANCH (rebase/squash-resilient) ---
if _cpp_branch_doc_only "$head_sha"; then
    hook_advice_add "[gate] branch diff vs $cpp_base_ref (merge-base $cpp_mb) matches gate.docOnlyGlobs — no code to gate; allowing despite stamp SHA $marker_sha."
    return 0
fi

cat >&2 <<EOF
Pre-PR gate: tests-green stamp is stale.
  stamp SHA: $marker_sha
  HEAD SHA:  $head_sha

There are code commits since the last green test run (or the branch was rebased).
Re-run the configured gate.test command and try again.
EOF
exit 2
}

_cpp_tests_green_leg

# --- coverage leg (armed by gate.coverage.command + a non-null floor) ------------------
# The generic coverage floor every consumer repo gets, whatever its language. Armed iff
# gate.coverage.command is non-empty AND the committed gate.coverage.floor is not null: the
# default command "" is the leg OFF, and floor null (with or without a reason) is the recorded
# "no coverage" decision -- also OFF, never gated here. An
# absent floor is the documented default 0 (report-only: a stamp is still required). A floor that
# is present but not a number ("80%") BLOCKS (fail closed, review security I2) -- it is never
# read as 0.
# Requires a coverage stamp for the gated head (written by hooks/stamp-coverage.sh when that
# command exits 0 with a parseable total on its last stdout line; lookup order as tests-green:
# sha-<head>-coverage.json, branch-<slug>-coverage.json, HEAD-coverage.json). Then:
#   - stamp sha == head: its total is judged against the floor;
#   - grace path 1 (the stamp sha is an ANCESTOR of the head and every commit since it is
#     doc-only, or -- with gate.coverage.scope set -- touches no scoped path): the stamp still
#     measures the head's code, so its total is judged against the floor;
#   - grace path 2 (the BRANCH diff vs the default branch is doc-only, or touches no scoped
#     path): there is no code to measure, so the leg ALLOWS (`return 0`) without reading the
#     total -- a stamp found here may be another lane's HEAD-coverage.json (review correctness
#     I1), exactly as the tests-green twin returns 0 on this path;
#   - otherwise the stamp is stale: BLOCK.
# A stamped total that is not a number blocks (fail closed). Every success path is
# `return 0`, every block `exit 2`.
_cpp_scope_untouched() { # <base> <tip> -- rc 0 iff gate.coverage.scope is non-empty and no changed path matches a scope glob
    local scope_raw globs f g files
    scope_raw=$(devloop_config gate.coverage.scope '[]')
    globs=$(printf '%s' "$scope_raw" | grep -o '"[^"]*"' | sed 's/^"//; s/"$//')
    [[ -n "$globs" ]] || return 1
    files=$(git diff --name-only "$1" "$2" 2>/dev/null) || return 1
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        while IFS= read -r g; do
            [[ -n "$g" ]] || continue
            # shellcheck disable=SC2053 # $g is a glob by contract
            [[ "$f" == $g ]] && return 1
        done <<CPPSCOPEG
$globs
CPPSCOPEG
    done <<CPPSCOPEF
$files
CPPSCOPEF
    return 0
}
_cpp_coverage_leg() {
local cov_cmd cov_floor cov_marker cov_json cov_sha cov_total cov_slug m cov_base cov_mb cov_grace
cov_cmd=$(devloop_config gate.coverage.command "")
[[ -n "$cov_cmd" ]] || return 0
# the floor as set in the on-disk .claude/maxine-agents.json of the main checkout (what devloop_config
# reads; the merged default would turn an explicit null into 0):
# floor null -- exactly the gate.coverage.floor key (devloop_config_is_null, the awk reader's isnull
# mode) -- is the leg OFF; otherwise the leaf, read by the SAME awk reader on every host (jq takes the last of duplicate keys, awk the first, so "is it null" and "what is
# it" must come from one reader); absent = the default 0. A config the awk subset cannot read at
# this key blocks (rc 2 is not "not null").
cov_floor_rc=0
devloop_config_is_null gate.coverage.floor 2>/dev/null || cov_floor_rc=$?
[[ "$cov_floor_rc" -eq 0 ]] && return 0
cov_floor=""
if [[ "$cov_floor_rc" -eq 1 ]]; then
    cov_floor=$(_devloop_awk_getpath "${_MAXINE_AGENTS_CFG_JSON:-}" gate.coverage.floor 2>/dev/null) || cov_floor_rc=$?
    [[ "$cov_floor_rc" -eq 1 ]] && { [[ -n "$cov_floor" ]] || cov_floor=0; }
fi
if [[ "$cov_floor_rc" -gt 1 ]]; then
    {
        echo "Pre-PR gate: gate.coverage.floor cannot be read from .claude/maxine-agents.json (the config reader refuses the value on that path)."
        echo "Set gate.coverage.floor to a plain number, or to null for no coverage gate; a floor that cannot be read is never treated as 0."
    } >&2
    exit 2
fi
case "$cov_floor" in
    ''|*[!0-9.]*|.*|*.|*.*.*)
        {
            echo "Pre-PR gate: gate.coverage.floor is not a number ('$cov_floor') in .claude/maxine-agents.json."
            echo "Set it to a percent (e.g. 80), or to null to record that this repo has no coverage gate (with gate.coverage.reason). A floor that cannot be read is never treated as 0."
        } >&2
        exit 2 ;;
esac

cov_marker=""
m="$main_root/.claude/.pr-checks/sha-${head_sha}-coverage.json"
if [[ -f "$m" ]] && [[ "$(_devloop_getpath "$(cat "$m" 2>/dev/null)" sha)" == "$head_sha" ]]; then
    cov_marker="$m"
fi
if [[ -z "$cov_marker" && -n "$gate_branch" && "$gate_branch" != "HEAD" ]]; then
    cov_slug=$(devloop_branch_slug "$gate_branch")
    m="$main_root/.claude/.pr-checks/branch-${cov_slug}-coverage.json"
    [[ -f "$m" ]] && cov_marker="$m"
fi
if [[ -z "$cov_marker" ]]; then
    m="$main_root/.claude/.pr-checks/HEAD-coverage.json"
    [[ -f "$m" ]] && cov_marker="$m"
fi
cov_json=""; cov_sha=""; cov_total=""
if [[ -n "$cov_marker" ]]; then
    cov_json=$(cat "$cov_marker" 2>/dev/null)
    cov_sha=$(_devloop_getpath "$cov_json" sha)
    cov_total=$(_devloop_getpath "$cov_json" total)
fi

if [[ "$cov_sha" != "$head_sha" ]]; then
    # --- grace path 1: the stamp measured an ancestor and nothing measurable changed since ---
    cov_grace=0
    if [[ -n "$cov_sha" ]] && git cat-file -e "${cov_sha}^{commit}" 2>/dev/null \
       && git merge-base --is-ancestor "$cov_sha" "$head_sha" 2>/dev/null; then
        if [[ "$(devloop_is_doc_only_diff "$cov_sha" "$head_sha")" == "1" ]]; then
            hook_advice_add "[gate] coverage stamp SHA $cov_sha != HEAD $head_sha, but all intervening commits match gate.docOnlyGlobs — coverage stamp still valid."
            cov_grace=1
        elif _cpp_scope_untouched "$cov_sha" "$head_sha"; then
            hook_advice_add "[gate] coverage stamp SHA $cov_sha != HEAD $head_sha, but no intervening commit touches a gate.coverage.scope path — coverage stamp still valid."
            cov_grace=1
        fi
    fi
    if [[ "$cov_grace" -eq 0 ]]; then
        # --- grace path 2: the branch has nothing to measure -- allow without reading any total ---
        cov_base=$(devloop_default_base_ref)
        if [[ -n "$cov_base" ]]; then
            cov_mb=$(git merge-base "$cov_base" "$head_sha" 2>/dev/null || echo "")
            if [[ -n "$cov_mb" && "$cov_mb" != "$head_sha" ]]; then
                if [[ "$(devloop_is_doc_only_diff "$cov_mb" "$head_sha")" == "1" ]]; then
                    hook_advice_add "[gate] branch diff vs $cov_base (merge-base $cov_mb) matches gate.docOnlyGlobs — no code to measure; coverage leg allows${cov_sha:+ despite coverage stamp SHA $cov_sha}."
                    return 0
                elif _cpp_scope_untouched "$cov_mb" "$head_sha"; then
                    hook_advice_add "[gate] branch diff vs $cov_base (merge-base $cov_mb) touches no gate.coverage.scope path — nothing in scope to measure; coverage leg allows${cov_sha:+ despite coverage stamp SHA $cov_sha}."
                    return 0
                fi
            fi
        fi
        if [[ -z "$cov_marker" ]]; then
            cat >&2 <<EOF
Pre-PR gate: no coverage stamp for ${head_sha:0:7} under $main_root/.claude/.pr-checks/.

gate.coverage.command is set ('$cov_cmd'): run it (its last stdout line is the
total percentage) and try again. The PostToolUse stamp-coverage hook records
the total for HEAD when the command exits 0.
EOF
            exit 2
        fi
        cat >&2 <<EOF
Pre-PR gate: coverage stamp is stale.
  stamp SHA: $cov_sha
  HEAD SHA:  $head_sha

There are code commits since the last coverage run (or the branch was rebased).
Re-run gate.coverage.command ('$cov_cmd') and try again.
EOF
        exit 2
    fi
fi

# the stamp measures the head's code (its sha, or an ancestor accepted by grace path 1)
case "$cov_total" in
    ''|*[!0-9.]*|.*|*.|*.*.*)
        echo "Pre-PR gate: the coverage stamp $cov_marker carries no numeric total ('$cov_total'); re-run gate.coverage.command ('$cov_cmd')." >&2
        exit 2 ;;
esac
if awk -v t="$cov_total" -v f="$cov_floor" 'BEGIN { exit !(t + 0 < f + 0) }'; then
    {
        echo "Pre-PR gate: coverage ${cov_total}% is below gate.coverage.floor (${cov_floor}%) for ${head_sha:0:7}."
        echo "Add tests until the total reaches the floor, re-run gate.coverage.command ('$cov_cmd'), and try again. The floor is not lowered to pass (risk-tier.sh classifies that H)."
    } >&2
    exit 2
fi
return 0
}
_cpp_coverage_leg

# --- review-clean leg (gated on gate.prRequires membership) ----------------
# The /maxine-agents:review panel writes a review stamp for the head
# (scripts/review-stamp.sh); an unreviewed or not-clean head may not get a
# PR. Runs after the tests-green leg; a head that already failed that leg
# never reaches here.
pr_requires_raw=$(devloop_config gate.prRequires '["tests-green","review-clean"]')
[[ -n "$pr_requires_raw" ]] || _cpp_cannot_evaluate "read gate.prRequires" "the config read returned nothing"
if [[ "$pr_requires_raw" == *'"review-clean"'* ]]; then
# `gh pr create --base <branch>` / `-B <branch>` / `--base=<branch>` opens a STACKED PR
# against a parent card's branch (docs/plans/stacked-prs.md). The review leg below then checks the
# stamp against that parent (review-stamp.sh check --base, which refuses a base that is
# already on the default branch or contains the head, and still catches a rewrite of the default
# branch). The base is read only as the exact remote-tracking ref refs/remotes/origin/<branch>,
# never a short name, and only when that branch is the head of exactly one open PR on
# origin (a stacked parent). Anything else -- unfetched, no open PR, a long-lived branch such as
# develop -- is checked against the default branch. All of this runs only in
# the review-clean leg, which is the only one that uses it. The base was read with the head, by
# _cpp_create_flags above; a base it could not tell blocks here.
if [[ -n "$pr_base_bad" ]]; then
    echo "Pre-PR gate: ${pr_base_bad}. Write gh pr create with each flag once and literal values." >&2
    exit 2
fi
pr_base_ref=""
if [[ -n "$pr_base" ]]; then
    pr_base="${pr_base#\"}"; pr_base="${pr_base%\"}"
    pr_base="${pr_base#\'}"; pr_base="${pr_base%\'}"
    pr_base="${pr_base%)}"
    def_ref=$(devloop_default_base_ref)
    if [[ "refs/remotes/origin/$pr_base" != "$def_ref" ]]; then
        case "$pr_base" in
            ''|-*|*..*|*[!A-Za-z0-9_./-]*)
                echo "Pre-PR gate: gh pr create --base '$pr_base' is not a plain branch name." >&2
                exit 2 ;;
        esac
        _cpp_open=0
        if ! git rev-parse --verify -q "refs/remotes/origin/$pr_base^{commit}" >/dev/null 2>&1; then
            hook_advice_add "[gate] --base $pr_base has no refs/remotes/origin/$pr_base here (git fetch origin $pr_base for a stacked parent): the review stamp is checked against the default branch"
            _cpp_open=-1
        fi
        # the parent's PR must be open on origin itself: only then is it a stacked parent.
        # Otherwise the stamp is checked against the default branch, which refuses a child stamped
        # against its parent (fails closed). One bounded REST read (lib/gh-pr-rest.sh:
        # repos/{o}/{r}/pulls?state=open&head=<owner>:<base>), not `gh pr list --json` (GraphQL).
        # The parent counts only when the read returns exactly ONE open PR whose head is exactly
        # <base> and is not a fork's; a read that fails, times out, is truncated or capped, or a
        # missing lib, counts none.
        _cpp_slug=$(devloop_origin_slug 2>/dev/null) || _cpp_slug=""
        if [[ "$_cpp_open" -eq 0 && -n "$_cpp_slug" ]] && command -v gh >/dev/null 2>&1 \
            && command -v devloop_pr_rest_list >/dev/null 2>&1; then
            _cpp_open=$(MAXINE_AGENTS_PR_TIMEOUT=20 devloop_pr_rest_list "$_cpp_slug" open "$pr_base" "" 5 \
                'select(.isCrossRepository | not) | .number' 2>/dev/null | grep -c .) || _cpp_open=0
        fi
        # a second create the lexer can see -- plain, quoted or quote-split (`gh p'r' create`), handed
        # to a shell (`bash -c '...'`, `... | sh`), inside a $( ) or a run heredoc -- blocked in
        # _cpp_create_flags above ("one PR create per command"), so it never reaches this
        # parent-checked stamp. What is left here is text the lexer reads as data (a --body or --title
        # that says create, a quoted `echo '...'`): a parent base is used only when the word `create`
        # occurs once in the (heredoc-stripped) command, else the stamp is checked against the default
        # branch with a note. This is a best-effort text check: a create spelled without the word
        # (`cr\eate`, base64 | sh) still passes it, and each such shape is ungated on its own anyway (the
        # known limits after `set` at the top: obfuscation is out of scope, so this rule stays).
        # A REST create (gh api POST .../pulls, gated since) holds no word create: always the default branch
        _cpp_ncreate=$(printf '%s' "$stripped_command" | grep -oE '(^|[^A-Za-z0-9_-])create([^A-Za-z0-9_-]|$)' | grep -c .)
        # A REST create is never a stacked create -- its base is always checked against the
        # default branch, however often the word create occurs (a title may say it once)
        if [[ "$_cpp_open" == 1 && "$_cpp_rest" -eq 1 ]]; then
            hook_advice_add "[gate] base=$pr_base: a REST pull-request create (gh api POST .../pulls) is not read as a stacked create: the review stamp is checked against the default branch (open a stacked PR with gh pr create --base $pr_base)"
            _cpp_open=-1
        fi
        if [[ "$_cpp_open" == 1 && "$_cpp_ncreate" -ne 1 ]]; then
            hook_advice_add "[gate] --base $pr_base: the command mentions \"create\" $_cpp_ncreate times, so a second create cannot be ruled out: the review stamp is checked against the default branch (use --body-file for a body that says create)"
            _cpp_open=-1
        fi
        if [[ "$_cpp_open" == 1 ]]; then
            pr_base_ref="refs/remotes/origin/$pr_base"
        elif [[ "$_cpp_open" != -1 ]]; then
            hook_advice_add "[gate] --base $pr_base has no single open PR on ${_cpp_slug:-origin}, so it is not a stacked parent: the review stamp is checked against the default branch"
        fi
    fi
fi
    rc_base=$(devloop_default_base_ref)   # an exact full ref
    # A stacked PR is checked against the parent it targets (see --base above)
    [[ -n "$pr_base_ref" ]] && rc_base="$pr_base_ref"
    rc_args=(check --head "$head_sha")
    [[ -n "$rc_base" ]] && rc_args+=(--base "$rc_base")
    if ! rc_reason=$("$_cpp_dir/../scripts/review-stamp.sh" "${rc_args[@]}" 2>&1); then
        rc_reason=$(printf '%s' "$rc_reason" | head -1)
        {
            # a block is exit 2, whose stderr the agent does see: the pending notes (before the reason, as
            # they were when they went to stderr as they happened) say which base the stamp was checked against
            [[ -z "${HOOK_ADVICE:-}" ]] || printf '%s\n' "$HOOK_ADVICE"   # stderr-ok: exit-2 block path
            HOOK_ADVICE=""   # printed here, so the EXIT trap does not repeat it
            echo "Pre-PR gate: review panel not clean for ${head_sha:0:7}: $rc_reason"
            echo "Run /maxine-agents:review ${head_sha:0:7} (it stamps the head), fix or accept the findings, and try again."
        } >&2
        exit 2
    fi
fi
# The exit-0 notes above (stamp still valid, stacked-parent fallbacks) go out as ONE
# PreToolUse additionalContext JSON object; with none pending nothing is printed.
hook_advice_emit PreToolUse 2>/dev/null || true
exit 0
