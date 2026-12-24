#!/bin/bash
# PreToolUse hook for `gh pr merge`: the risk-tier cap, enforced at the moment of damage. When the command
# is a PR merge (`gh pr merge ...`, or a REST `gh api .../pulls/<n>/merge`), it classifies the change with
# scripts/risk-tier.sh and BLOCKS (exit 2) when its tier is above the effective cap (`risk-tier.sh cap`:
# risk.autoMergeCap, or risk.unattendedCap while pull mode is on). A blocked merge is not a failure: it is
# the human gate. The PR stays open with its receipt and `risk:<T>` label for a person to merge on GitHub;
# the loop moves on. On-switch: devloop_enabled; risk.gate "advisory" (default), "block" or "off" (see
# the block after `set` below, with the scope rules, the head resolution and the order of the legs).
# Emits one loop-telemetry `risk_gate` event per gated merge (best-effort) so /maxine-agents:reflect can
# report how often the cap fires per tier.
set -uo pipefail

# Scope. devloop_enabled is judged from the directory the command runs in -- a leading `cd` target, else
# the payload cwd, else the hook process's cwd -- never from where the hook process itself was started.
# That directory's "not ours" holds only for a merge of its own repository: one that names another (`-R`,
# a PR URL, GH_REPO) blocks there, whether or not that repository adopted maxine-agents, unless the session
# itself is outside every adopted repository (neither the payload cwd's tree nor the hook's start
# directory's tree adopted, _grt_session_adopted): there it exits 0. Quoted body text and gh's
# `{owner}/{repo}`/`:owner/:repo` name none; a value it cannot read (a `$var`, code nested too deep)
# blocks; `eval`/`bash -c` are read as the code they run; a tree whose configured origin is the named
# repo is trusted as that repo.
# Knob: risk.gate (default "advisory": report an above-cap tier on stderr without blocking, the shadow
# mode; "block" enforces the cap; "off" skips entirely). In every mode but "off" the review-clean and
# merge legs and a secret-shaped added line or an unclassifiable head still block.
# A merge the guard cannot read the PR and head of is refused (reason=merge-not-own-command): gh's flags
# between gh, pr and merge (`gh -R o/r pr merge 5`) and a `gh api graphql` mergePullRequest /
# enablePullRequestAutoMerge mutation or a query read from a file. From an unadopted tree in an adopted
# session the -R form blocks when it names another repo and the GraphQL form always does (its PR is a
# node id, so the repository it merges in cannot be read); from a session outside every adopted
# repository neither blocks.
# Which head is classified:
#   - `gh pr merge` with no PR argument -> the cwd's HEAD.
#   - `gh pr merge <branch>` -> that local branch (or `origin/<branch>`).
#   - `gh pr merge <number|url>` -> the PR's REST head sha (lib/gh-pr-rest.sh; time-boxed, offline-safe).
#     An unresolvable head is itself a block in every mode but "off": an unclassifiable merge may not slip
#     under the cap, nor be shown to carry no secret-shaped line.
#   Every head is diffed against the default branch as an exact full ref: origin/HEAD's target; else, with
#   an origin remote, the branch the remote's own HEAD names (git ls-remote --symref, bounded, fetched if
#   missing); else, in a repo with no remote at all, refs/heads/main. None resolving, or a remote that
#   cannot answer, blocks [merge-cannot-evaluate].
# Deliberately NOT bypassable by an env var or a flag: a hostile agent is stopped only by branch
# protection (readiness G4 probes for it and the receipt records whether it was on), but a well-behaved
# one is stopped here, and intervention-detector.sh flags a post-block workaround as friction. The one
# legitimate way to lower a tier is a reviewed change to risk.highPaths / risk.autoMergeCap in
# .claude/maxine-agents.json -- itself an H-tier path. Every knob that judges a merge -- risk.gate,
# gate.prRequires, and (through DL_RISK_FROM_COMMITTED) the risk.* tier criteria and caps risk-tier.sh
# classifies with -- is read from the default branch's COMMITTED config (lib/committed-config.sh), never
# the checkout, so such a change takes effect only after it has merged: a PR cannot lower the bar that
# judges its own merge (nor say enabled:false about itself, nor delete the config; the residual,
# deliberate local ref surgery, is in lib/committed-config.sh).
# Order of the legs, each in every mode but "off": first, a session whose installed plugin is below the
# repo's minPluginVersion (read from the default branch's committed config, like every knob that judges a
# merge) is blocked with the update-and-reload line, since the gate contract the repo relies on may be
# absent from the older copy (the plugin-version leg below); before any tier logic, a merge whose head has
# no clean review stamp is blocked when gate.prRequires lists "review-clean" (the review-clean leg
# below); after that, the merge gate legs (main-current, merge-gate, head-pinned, CI; the merge legs below).

# a hook resolves its own repo root and config: a cache inherited from the environment must not
# steer them
unset _MAXINE_AGENTS_ROOT_CACHE _MAXINE_AGENTS_CFG_LOADED _MAXINE_AGENTS_CFG_EXISTS _MAXINE_AGENTS_CFG_JSON
_grt_dir=$(cd "$(dirname "$0")" && pwd)
_grt_start_pwd=${PWD-}   # the directory the hook process started in, before it enters any other (_grt_session_adopted); empty when it is gone and no PWD was inherited (set -u must not kill the guard on that)
# a sourced lib reads $PWD under set -u at source time; _grt_start_pwd above already holds what was inherited
PWD=${PWD-}
_grt_too_long=0   # set below once the command is read; the named-repo check reads it at the "not ours" exits
# shellcheck source=/dev/null
. "$_grt_dir/../lib/config.sh"
# shellcheck source=/dev/null
. "$_grt_dir/../lib/heartbeat.sh"
# shellcheck source=/dev/null
. "$_grt_dir/../lib/jurisdiction.sh"
# shellcheck source=/dev/null
. "$_grt_dir/../lib/doc-only.sh"
# shellcheck source=/dev/null
. "$_grt_dir/../lib/merge-cmd.sh"
# shellcheck source=/dev/null
. "$_grt_dir/../lib/committed-config.sh"   # also devloop_bounded (lib/bounded.sh): gh ignores a plain alarm

# shellcheck source=../lib/hook-eval.sh
. "$_grt_dir/../lib/hook-eval.sh"
# shellcheck source=/dev/null
. "$_grt_dir/../lib/plugin-version.sh"   # the minimum plugin version leg
# shellcheck source=/dev/null
. "$_grt_dir/../lib/hook-advise.sh" 2>/dev/null || true   # non-blocking notes reach the agent as additionalContext JSON
# shellcheck source=/dev/null
. "$_grt_dir/../lib/origin-slug.sh"   # devloop_origin_slug: the judged tree's own repo
# shellcheck source=/dev/null
. "$_grt_dir/../lib/gh-pr-rest.sh" 2>/dev/null || true   # the head read is REST; a missing lib leaves the head unresolved, which blocks
# The committed-config memo is plain variables; none inherited from the environment may plant a "hit"
devloop_committed_memo_reset

# Once the command is a matched merge, an internal failure on any early path (a git
# error, fork/EAGAIN under load, a cwd that cannot be entered) BLOCKS in every mode, naming the
# step: the review and merge legs block in advisory mode too, so they may not be skipped by an
# error. Only a clean answer -- a different repo, not a repository, risk.gate=off, or a default
# branch whose committed config is absent or says enabled:false (the checkout's own
# config cannot switch the guard off) -- lets the command through unchecked.
_grt_cannot_evaluate() { # <step> <detail>
    {
        echo "[guard-risk-tier] BLOCKED: merge gate could not evaluate ($1): ${2:-no detail} [reason=merge-cannot-evaluate]"
        echo "  A matched merge is blocked when the guard cannot check it. Retry; if it persists, fix the cause above."
    } >&2
    exit 2
}

# _grt_not_nested_in_adopted -- called when the committed read of the current tree says "not ours"
# (no config in the working tree, none committed on this repo's default branch). That
# answer is the repo's OWN: a repository NESTED in a tree whose default branch does adopt maxine-agents
# (a `git init`, or a gitfile-backed submodule, under a root whose working-tree config is gone) has no
# default branch to ask, so it is not "not ours" -- the enclosing root governed it.
# Blocks when _grt_nest_walk says the tree's "no" is not its own. Ref reads only, and only after the
# tree's own "no", so a tree with no enclosing repository (an unadopted one) is still left alone.
_grt_not_nested_in_adopted() {
    _grt_nest_walk
    case $? in
        3) _grt_cannot_evaluate "read the committed config" "git says $(pwd -P) is not a repository, but $_grt_nest_dir/.git is above it" ;;
        4) _grt_cannot_evaluate "judge the on-switch" "$(pwd -P) is a repository nested under $_grt_nest_dir, whose default branch adopts maxine-agents; cannot tell which repo's gate applies" ;;
        5) _grt_cannot_evaluate "read the committed config" "the enclosing repository $_grt_nest_dir: ${DL_COMMITTED_ERR:-git did not answer}" ;;
        6) _grt_cannot_evaluate "judge the on-switch" "cannot enter $_grt_nest_dir to read its committed config" ;;
        7) _grt_cannot_evaluate "judge the on-switch" "cannot return to $_grt_nest_here after reading the committed config of $_grt_nest_dir" ;;
    esac
    return 0
}

# _grt_nest_walk -- the test behind _grt_not_nested_in_adopted, without exiting, so the session predicate
# asks the same question. Called right after the committed read of the current directory said "no" (rc 1).
# Walks up from the current directory, past the repo it is in, and answers: 0 the "no" is the tree's own;
# 3 git said the current directory is no repository at all (a discovery stop: a mount point or
# GIT_CEILING_DIRECTORIES below the root, or a git environment variable that breaks discovery) while a .git
# sits at or above it -- that is not "no config"; 4 a strictly enclosing repository's default branch adopts;
# 5 that read could not answer; 6 that repository could not be entered; 7 the walk could not return to the
# current directory. Sets _grt_nest_dir (the .git holder it stopped at) and _grt_nest_here.
_grt_nest_walk() {
    local d own=0 rc
    _grt_nest_dir=""
    _grt_nest_here=""
    d=$(pwd -P 2>/dev/null) || return 0
    while :; do
        if [ -e "$d/.git" ]; then
            _grt_nest_dir=$d
            if [ "$own" -eq 0 ]; then
                [ "${DL_COMMITTED_NOREPO:-}" = "1" ] && return 3
                own=1   # the repository the current directory is in
            else
                _grt_nest_here=$PWD
                CDPATH='' cd "$d" 2>/dev/null || return 6
                devloop_committed_enabled; rc=$?
                CDPATH='' cd "$_grt_nest_here" 2>/dev/null || return 7
                case $rc in
                    0) return 4 ;;
                    2) return 5 ;;
                esac
            fi
        fi
        [ "$d" = "/" ] && break
        d="${d%/*}"
        [ -n "$d" ] || d="/"
    done
    return 0
}

# _grt_named_repos -- the repositories the merge NAMES, one per line, read by ONE linear perl pass over
# the whole command (every merge in it, at any length), not by the tokenizer, whose -R reader
# missed spellings gh accepts. Line continuations are joined first. The command is cut into
# `;`/`&`/`|`/newline segments; a quoted word without whitespace reads as its content (`-R "o/r"` is
# o/r), and a quoted span holding whitespace is one opaque word -- body text names nothing. A segment
# whose command words (those before gh) evaluate its words as code (`eval`, `sh`/`bash -c`, `ssh`, `su`,
# `env -S`, `python -c` ...) is also read again as the code it runs: its words and quoted contents joined as the shell joins
# them (`bash -c 'gh pr merge 5 -R '"$R"`, `eval gh pr merge 5 "--squash -R o/r"`, positional arguments
# after `-c`), up to three levels deep. In any other segment a quoted span is one argument: one that is
# itself a merge (the word `gh` followed later by `merge`, a `pulls/...merge` path or `mergePullRequest`)
# is read as a command (its words count, and so do the outer words after it), one ending in a dangling
# -R cannot be read, and one that starts with -R/--repo is an -R gh cannot be shown not to read. Then,
# per segment: in a segment that runs `gh` (however spelled) or has the word `merge`, any
# `-<flags>R <v>`/`-R<v>`/`-R=<v>`, `--repo`, `--hostname` and `OWNER/REPO#N`; in any segment, a PR URL
# (`.../<o>/<r>/pull/<n>...`), a REST `repos/<o>/<r>/pulls` path (with or without a scheme and host) and
# a `GH_REPO=`/`GH_HOST=` assignment. A value the reader cannot read -- a quoted -R/--repo value
# holding whitespace (`"$(...)"`), a `$var`, code nested deeper, GH_REPO/GH_HOST set by other than an
# assignment (`read`, `printf -v`, `${X:=v}` -- each mention is judged; a read, `unset`, `env -u` and
# `export X` set nothing), a REST path whose repo is not literal or is a numeric id -- is named as a
# placeholder (or as itself) that matches no origin, so it blocks even where it would resolve to the
# own repo; only gh's literal `{owner}/{repo}` and `:owner/:repo` name no repo. The hook's own GH_REPO,
# and a GH_HOST other than github.com, count too (the command inherits them). Prints nothing when it
# names none; a perl that fails prints a placeholder that matches no origin.
_GRT_NAMED_PL='
my %s; my @o; my %flagvar; my %expany; my %expsplit; my $arr; my $add; my $unk = sub { $add->("(" . shift . ")") };
$add = sub { my $x = shift; return if $x =~ /^["\x27]?(?:\{owner\}\/\{repo\}|:owner\/:repo)["\x27]?$/;
    $x =~ s/[)`]+$// unless $x =~ /^\(/;                  # a command substitution ending in --repo o/r) names o/r
    $x = "(a -R/--repo value the reader cannot read: quoted text)" if $x =~ /\x01/; push @o, $x unless $s{$x}++ };
my $evalctx = qr/(?:^|[\s(`])(?:[^\s=]*\/)?(?:eval|ssh|su|watch|parallel)(?:\s|$)|(?:^|[\s(`])(?:[^\s=]*\/)?(?:ba|z|da|k|fi|c|tc|mk|y)?sh\s(?:\S+\s+)*?-[A-Za-z]*c[A-Za-z]*(?:\s|$)|(?:^|[\s(`])(?:[^\s=]*\/)?(?:python[0-9.]*|perl|ruby|node)\s(?:\S+\s+)*?-[A-Za-z]*[ce](?:\s|$)|(?:^|[\s(`])(?:[^\s=]*\/)?env\s(?:\S+\s+)*?(?:-[A-Za-z]*S|--split-string)(?:[\s=]|$)/;
my $ghword = qr/(?:^|[\s(`\/"\x27\\])gh["\x27]?(?:\s|$)/;
my $mergeq0 = qr/(?:^|[\s(`\/\x27"\x5c;&|])gh["\x27]?\s|pulls\//;
my $ismerge = sub { my $t = shift; my $m = rindex($t, "merge"); return 0 if $m < 0;   # a merge in one quoted span:
    return 1 if index($t, "mergePullRequest") >= 0;                                   # a gh word (or pulls/) before
    return substr($t, 0, $m) =~ $mergeq0 ? 1 : 0 };                                    # its last "merge" -- linear
my $tok; $tok = sub {                                     # the command as segments of words
    my ($raw, $depth) = @_; my @seg = (""); my @code = (""); my @q = ([]); my $x = ""; my $t;
    while ($raw =~ /\G(\x27[^\x27]*\x27|"(?:[^"\\]|\\.)*"|\\.|[;&|\n]+|[^\x27"\x5c;&|\n]+|.)/gs) {
        $t = $1;
        if ($t =~ /^[;&|\n]+$/) { push @seg, ""; push @code, ""; push @q, []; next }
        if ($t =~ /^\x27/) { }                                # expansions: single quotes make none; inside
        elsif ($t =~ /^"/) {                                  # double quotes only ${F[@]} splits into words
            $expany{$1} = 1 while $t =~ /\$\{?!?([A-Za-z_][A-Za-z0-9_]*)/g;
        } else {
            while ($t =~ /\$\{?!?([A-Za-z_][A-Za-z0-9_]*)/g) { $expany{$1} = 1; $expsplit{$1} = 1 }
            if ($t =~ /([A-Za-z_][A-Za-z0-9_]*)(?:\[(?:\$\{[^}\n]{0,64}\}|\$(?!\{)|[^]\n\$]){0,64}+\])?\+?=\([^)]*$/) { $arr = $1 }   # an array literal, across lines
            elsif (defined $arr && $t =~ /\)/) { undef $arr }
        }
        if (length($t) > 1 && $t =~ /^([\x27"]).*\1$/s) {
            my $in = substr($t, 1, -1); $in =~ s/\\(.)/$1/gs if substr($t, 0, 1) eq "\"";
            $code[$#code] .= $in;                             # what an evaluating command runs
            if ($t =~ /\s/) {                             # one opaque argument; glued to `=` it is that value
                $unk->("a merge quoted in pieces")         # \x27gh pr merge \x27"5 -R o/r" under trap, flock, ...
                    if substr($raw, pos($raw), 1) =~ /^[\x27"]$/ && $ismerge->($t);
                my $holdsR = $in =~ /(?:^|\s)(?:-[ac-su-zB-EG-Z]*R|--repo(?![A-Za-z-]))/;          # A="--squash -R o/r", F=(".. -R o/r"):
                my $kind = $in =~ /^\s*(?:-[ac-su-zB-EG-Z]*R|--repo(?![A-Za-z-]))/ ? "any" : "split";                          # judged below by how it is expanded
                if ($seg[$#seg] =~ /(?:^|[\s(])([A-Za-z_][A-Za-z0-9_]*)(?:\[(?:\$\{[^}\n]{0,64}\}|\$(?!\{)|[^]\n\$]){0,64}+\])?\+?=\$?$/) { my $n = $1; $flagvar{$n} = $kind if $holdsR }
                elsif (defined $arr && $holdsR) { $flagvar{$arr} = $kind }
                $seg[$#seg] .= ($seg[$#seg] =~ /=$/ ? "" : " ") . "\x01 "; push @{$q[$#q]}, [$t, $in];
            }
            else { $seg[$#seg] .= $in }                      # `\x27-R\x27`, "gh"
        } else { $seg[$#seg] .= $t; $code[$#code] .= ($t =~ /^\\./s ? substr($t, 1) : $t) }   # the shell drops an escape
    }
    for my $i (0 .. $#seg) {
        my $cmd = $seg[$i]; $cmd = substr($cmd, 0, $-[0]) if $cmd =~ $ghword;   # its command words: those before gh
        if (length($cmd) > 1024 || $cmd =~ $evalctx) {    # eval, sh -c, ssh ...: its words are code (past
                                                          # 1 KB of command words, read as code anyway)
            while ($code[$i] =~ /\$\{?!?([A-Za-z_][A-Za-z0-9_]*)/g) { $expany{$1} = 1; $expsplit{$1} = 1 }   # eval \x27$A\x27 expands
            next if $code[$i] eq $seg[$i];                # nothing quoted: read once is enough
            if ($depth < 3) { $x .= "\n" . $tok->($code[$i], $depth + 1) . "\n" } else { $unk->("code quoted too deeply to read") }
            next;
        }
        for my $p (@{$q[$i]}) {
            my ($t, $in) = @$p;
            if ($ismerge->($t)) {                         # a merge as one argument (an unknown wrapper)
                $seg[$i] .= " merge ";                    # the words after it are its arguments
                $unk->("a merge quoted in pieces") if $in =~ /(?:^|\s)(?:-[A-Za-z]*R|--repo)=?\s*$/;
                if ($depth < 3) { $x .= "\n" . $tok->($in, $depth + 1) . "\n" } else { $unk->("code quoted too deeply to read") }
            } elsif ($t =~ /^.\s*(?:-[A-Za-z]*R|--repo)(?:=|\s|.$)/s) {
                $seg[$i] .= " \x02 ";                     # an argument "-R o/r" is still an -R to gh
            }
            $unk->("GH_REPO or GH_HOST assigned inside a quoted string") if $t =~ /GH_(?:REPO|HOST)\s*=/;   # export \x27GH_REPO= o/r\x27
        }
    }
    return join("\n", @seg) . $x;                         # read after the command, never spliced into it
};
my $raw = $_; $raw =~ s/\\\n//g;                        # a line continuation joins its lines first
my $c = $tok->($raw, 0);
my $setother = 0;                                         # each GH_REPO/GH_HOST mention, judged on its own:
while ($c =~ /GH_(?:REPO|HOST)(?![A-Za-z0-9_])/g) {
    my ($b, $e) = ($-[0], $+[0]); my $pre = substr($c, $b > 48 ? $b - 48 : 0, $b > 48 ? 48 : $b); my $post = substr($c, $e, 2);
    next if $pre =~ /\$\{?$/ && $post !~ /^:?=/;                                     # a read ($X, ${X}, ${X:-d})
    next if $pre =~ /(?:^|\s)(?:-u[ \t]*|--unset=)$/;                                # env -u X
    next if $post =~ /^=/ && $pre =~ /(?:^|[\s(;&|])(?:export[ \t]+|declare[ \t]+-x[ \t]+)?$/;   # X=v (read below)
    next if $post !~ /^=/ && $pre =~ /(?:^|[\s(;&|])export[ \t]+$/;                 # export X
    next if $post !~ /^=/ && $pre =~ /(?:^|[;&|\n(])[ \t]*unset(?:[ \t]+-v)?(?:[ \t]+[A-Za-z_][A-Za-z0-9_]*)*[ \t]+$/;   # unset X
    $setother = 1; last;                                  # anything else may set it (read, printf -v, ${X:=v})
}
$unk->("GH_REPO or GH_HOST set by other than an assignment") if $setother;
$flagvar{$1} = "any" while $c =~ /(?:^|[\s(;&|])([A-Za-z_][A-Za-z0-9_]*)(?:\[(?:\$\{[^}\n]{0,64}\}|\$(?!\{)|[^]\n\$]){0,64}+\])?\+?=\((?:[^)]{0,4096}?\s)?(?:-[ac-su-zB-EG-Z]*R|--repo(?![A-Za-z-]))/g;   # F=(-R o/r), across lines
for my $g (split /[;&|\n]+/, $c) {
    if ($g =~ /(?:^|[\s(`\/"\x27\\])gh["\x27]?(?:\s|$)/ || $g =~ /(?<![A-Za-z0-9_\/.-])merge(?![A-Za-z0-9_\/.-])/) {
        $unk->("a -R/--repo inside a quoted string") if $g =~ /\x02/;
        $unk->("a -R/--repo whose value is not in the command") if $g =~ /(?:^|\s)(?:-[ac-su-zB-EG-Z]*R|--repo)=?\s*$/;   # xargs, stdin
        $add->($1) while $g =~ /(?:^|\s)-[ac-su-zB-EG-Z]*R(?:=|[ \t]+)?([^\s=][^\s]*)/g;   # not -tR.. / -bR..: a value
        $add->($1) while $g =~ /(?:^|\s)--repo(?:=|[ \t]+)(\S+)/g;
        $add->($1) while $g =~ /(?:^|\s)["\x27]?([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)#[0-9]+/g;
        while ($g =~ /(?:^|\s)--hostname(?:=|[ \t]+)(\S+)/g) { $add->("--hostname=$1") }
    }
    $add->(lc($1) . "/$2/$3") while $g =~ m{https?://([^/\s]+)/([^/\s]+)/([^/\s]+)/pull/[0-9]}gi;
    $flagvar{$1} = "any" while $g =~ /(?:^|[\s(])([A-Za-z_][A-Za-z0-9_]*)(?:\[(?:\$\{[^}\n]{0,64}\}|\$(?!\{)|[^]\n\$]){0,64}+\])?\+?=\$?(?:-[ac-su-zB-EG-Z]*R|--repo(?![A-Za-z-]))/g;   # A=-Ro/r
    $unk->("set -- with -R/--repo (\"\$@\")") if $g =~ /(?:^|[\s(])set[ \t]+--[ \t]+(?:\S+[ \t]+)*?(?:-[ac-su-zB-EG-Z]*R|--repo)/;
    my $rest = sub { my ($r, $h) = @_;                    # a REST path: its repo, with a URL host other than api.github.com
        if ($r eq "{owner}/{repo}" || $r eq ":owner/:repo") { $add->($r) }
        elsif ($r =~ m{^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$}) { $add->(defined $h && $h !~ /^api\.github\.com$/i ? "$h/$r" : $r) }
        else { $unk->("a REST path whose repo is not literal: repos/$r") } };
    $rest->($2, $1) while $g =~ m{https?://([^/\s"\x27]+)(?:/[^/\s"\x27]+)*?/repos/(\S*?)/pulls/}gi;
    (my $nourl = $g) =~ s{https?://\S+}{ }gi;              # a URL read above names no host-less repo too
    $rest->($1) while $nourl =~ m{(?:^|[\s/"\x27=])repos/(\S*?)/pulls/}g;
    $unk->("a REST path by repository id") if $g =~ m{repositories/[0-9]+/pulls/};
    $add->($1) while $g =~ /(?:^|[\s(])(?:export[ \t]+|declare[ \t]+-x[ \t]+)?GH_REPO=(\S+)/g;
    while ($g =~ /(?:^|[\s(])(?:export[ \t]+|declare[ \t]+-x[ \t]+)?GH_HOST=(\S+)/g) { $add->("GH_HOST=$1") }
}
for my $v (sort keys %flagvar) {                          # a flags variable gh can see: one the command expands --
    $unk->("a variable holding -R/--repo: $v")            # into words ($A, ${F[@]}), or at all when the value is
        if $expsplit{$v} || ($flagvar{$v} eq "any" && $expany{$v});   # itself a flag (A=-Ro/r); LESS=-R alone is none
}
print map { "$_\n" } @o'
_grt_named_repos() {
    local v rc r a
    # A GraphQL merge mutation names its PR by node id, so the repository it merges in cannot be
    # read from the command: a placeholder that matches no origin (blocks). The tokenizer flagged it
    # (DL_MERGE_GRAPHQL, at the top level or in text a shell runs); a command over the scan cap is never
    # tokenized, so its raw text is read instead (glob tests, no fork): a merge mutation, or a query read
    # from a file, stdin or a command substitution (each glob has one inner `*`, so each test is linear)
    a=0
    if [ "${DL_MERGE_GRAPHQL:-0}" = "1" ]; then a=1
    elif [ "$_grt_too_long" -eq 1 ] && [[ "$command" == *graphql* ]]; then
        if [[ "$command" == *mergePullRequest* || "$command" == *enablePullRequestAutoMerge* || "$command" == *enqueuePullRequest* \
            || "$command" == *query=@* || "$command" == *--input* ]]; then a=1
        elif [[ "$command" == *query=* ]] && [[ "$command" == *'$('* || "$command" == *'`'* ]]; then a=1
        fi
    fi
    if [ "$a" -eq 1 ]; then
        printf '%s\n' "(a GraphQL merge mutation, gh api graphql: its PR is a node id, so its repository cannot be read)"
    fi
    if ! command -v perl >/dev/null 2>&1; then
        # no perl (it is optional): the tokenizer reads the first merge's spaced -R/--repo
        # or --repo=, host-less REST path or PR URL, under the scan cap, plus the inherited GH_REPO/GH_HOST
        # -- not -Ro/r, an assignment, OWNER/REPO#N or a second merge; over the cap nothing can be read,
        # so the merge names "unknown"
        if [ "$_grt_too_long" -eq 1 ]; then printf '%s\n' "(a repository the merge may name: perl is unavailable)"; return 0; fi
        r=$(devloop_merge_repo "$command")
        if [ -z "$r" ]; then
            a=$(devloop_merge_pr_arg "$command")
            if [[ "$a" =~ ^https?://([^/]+)/([^/]+/[^/]+)/pull/[0-9]+ ]]; then r="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"; fi
        fi
        [ -n "$r" ] && printf '%s\n' "$r"
        [ -n "${GH_REPO:-}" ] && printf '%s\n' "$GH_REPO"
        case "${GH_HOST:-github.com}" in github.com|www.github.com) ;; *) printf '%s\n' "GH_HOST=$GH_HOST" ;; esac
        return 0
    fi
    # time-boxed: a padded command can stretch the reader past the hook timeout, and a timed-out hook
    # lets the call through; a reader that does not finish in 120 s names a placeholder (blocks)
    v=$(printf '%s' "$command" | devloop_bounded 120 perl -0777 -ne "$_GRT_NAMED_PL" 2>/dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then printf '%s\n' "(a repository the merge may name: the reader failed)"; return 0; fi
    [ -n "$v" ] && printf '%s\n' "$v"
    [ -n "${GH_REPO:-}" ] && printf '%s\n' "$GH_REPO"
    case "${GH_HOST:-github.com}" in github.com|www.github.com) ;; *) printf '%s\n' "GH_HOST=$GH_HOST" ;; esac
    return 0
}

# _grt_norm_repo <repo> -- [HOST/]OWNER/REPO as gh reads it, for comparing: quotes, a scheme, a
# github.com host, `.git` and a trailing `/` dropped; lower case (GitHub names are case-insensitive)
_grt_norm_repo() {
    local r="$1"
    r="${r#[\"\']}"; r="${r%[\"\']}"
    r="${r#http://}"; r="${r#https://}"; r="${r#github.com/}"; r="${r#www.github.com/}"
    r="${r%/}"; r="${r%.git}"
    printf '%s' "$r" | tr '[:upper:]' '[:lower:]'
}

# _grt_foreign_or_exit -- where the guard would exit 0 because the tree the merge runs in is not its
# business (unadopted, a different repo, no repo at all): that answer is about THIS tree, so it holds
# only when the merge acts on this tree's own repository. A merge that names another one
# (`gh pr merge 5 -R o/adopted` run from an unadopted directory) may merge a PR of an adopted repo, and
# this tree cannot say whether that repo gates its merges: it is blocked -- whether or not the named
# repo adopted maxine-agents, which cannot be told from here -- with the fix. No named repo, or only the
# tree's own origin named, exits 0. Not asked from a session outside every adopted repository
# (_grt_session_adopted, at its one caller that such a session reaches): that exits 0 first.
_grt_foreign_or_exit() {
    local names n o d on fix u host rest samehost=0
    names=$(_grt_named_repos)
    [ -n "$names" ] || exit 0
    # each name costs forks below, and a hook that outruns its timeout lets the call through: a merge
    # naming more than 64 repositories or hosts is not compared, it is blocked
    if [ "$(printf '%s\n' "$names" | wc -l)" -gt 64 ]; then
        _grt_cannot_evaluate "find the repository the merge targets" "the merge names more than 64 repositories or hosts -- name the one it targets (-R OWNER/REPO) and retry"
    fi
    d=$(pwd -P 2>/dev/null) || d="$PWD"
    o=$(devloop_origin_slug "$d" 2>/dev/null) || o=""
    # the origin's host and [host/]owner/repo straight from its URL, for a GHE host gh does not know
    # (devloop_origin_slug answers nothing there) and for GH_HOST/--hostname naming that same host:
    # `scheme://[user@]host[:port]/owner/repo` or `[user@]host:owner/repo`; a path that is not exactly
    # owner/repo leaves the origin unknown
    u=$(git -C "$d" config --get remote.origin.url 2>/dev/null) || u=""
    case "$u" in
        *://*) u="${u#*://}"; rest="${u#*/}"; [ "$rest" != "$u" ] || rest=""
            u="${u%%/*}"; u="${u##*@}"; host="${u%%:*}" ;;
        *:*) u="${u##*@}"; host="${u%%:*}"; rest="${u#*:}" ;;
        *) host=""; rest="" ;;
    esac
    rest="${rest%/}"; rest="${rest%.git}"
    if [ -z "$o" ] && [ -n "$host" ] && [[ "$rest" =~ ^[^/]+/[^/]+$ ]]; then
        case "$host" in github.com|www.github.com) o="$rest" ;; *) o="$host/$rest" ;; esac
    fi
    on=$(_grt_norm_repo "$o")
    # a GH_HOST/--hostname naming the origin's own host makes a bare owner/repo name a repo on that host
    while IFS= read -r n; do
        case "$n" in
            GH_HOST=*|--hostname=*)
                [ -n "$host" ] && [ "$(_grt_norm_repo "${n#*=}")" = "$(_grt_norm_repo "$host")" ] && samehost=1 ;;
        esac
    done <<_GRT_NAMES
$names
_GRT_NAMES
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        case "$n" in
            GH_HOST=*|--hostname=*)
                [ -n "$host" ] && [ "$(_grt_norm_repo "${n#*=}")" = "$(_grt_norm_repo "$host")" ] && continue
                # github.com names no other host when the origin is a github.com repo (no host prefix)
                case "$(_grt_norm_repo "${n#*=}")" in github.com|www.github.com) case "$on" in */*/*) ;; ?*) continue ;; esac ;; esac ;;
        esac
        if [ "$samehost" -eq 1 ] && [[ "$n" =~ ^[\"\']?[^/:]+/[^/]+$ ]]; then n="$host/$n"; fi
        if [ -z "$o" ] || [ "$(_grt_norm_repo "$n")" != "$on" ]; then
            case "$n" in
                GH_HOST=*|--hostname=*) fix="run the merge from a checkout of a repository on ${n#*=}, or without ${n%%=*} -- or, if it is only mentioned in text the command carries (a heredoc or a body), move that text into a file (gh pr merge --body-file <file>)" ;;
                "("*|*'$'*) fix="run the merge from a checkout of the repository it targets, naming that repository literally (-R OWNER/REPO) -- or, if the merge is only mentioned in text the command carries (a heredoc or a body), move that text into a file (gh pr merge --body-file <file>)" ;;
                *) fix="run the merge from a checkout of $n -- or, if $n is only mentioned in text the command carries (a heredoc or a body), move that text into a file (gh pr merge --body-file <file>)" ;;
            esac
            _grt_cannot_evaluate "find the repository the merge targets" "the merge names $n (-R/--repo, OWNER/REPO#N, a PR URL, a REST repos/<o>/<r>/pulls path, GH_REPO, GH_HOST or --hostname) but runs in $d, which is not a checkout of it (origin: ${o:-none}), so whether it gates its merges cannot be told here -- $fix"
        fi
    done <<_GRT_NAMES
$names
_GRT_NAMES
    exit 0
}

# _grt_committed_or_exit -- the default branch's committed config decides whether this tree is ours
#. Returns when it adopts maxine-agents. Exits 0 on a POSITIVE "no" (rc 1: no committed config, or
# enabled:false -- unless a repository enclosing this one adopts). A git that could not answer the read
# (rc 2) BLOCKS: the exit 0 of a "no" is clean and the EXIT trap cannot see it, so an adopted
# tree whose checkout deleted the config would otherwise merge ungated under a git whose `show` fails.
_grt_committed_or_exit() {
    devloop_committed_enabled
    case $? in
        0) return 0 ;;
        1) _grt_not_nested_in_adopted; _grt_session_adopted || exit 0; _grt_foreign_or_exit ;;
        *) _grt_cannot_evaluate "${DL_COMMITTED_STEP:-read the committed config}" "${DL_COMMITTED_ERR:-git did not answer}" ;;
    esac
}

# _grt_session_adopted -- rc 1 only when the session is outside every adopted repository: neither the
# payload cwd's tree nor the tree the hook process started in has a working-tree .claude/maxine-agents.json
# (hook_config_present) or a default branch whose committed config adopts (devloop_committed_enabled,
# so a checkout whose branch deleted the file still counts). What cannot be judged counts as adopted: a
# start directory that is unknown (gone, and no PWD inherited), a directory that cannot be entered, a
# committed read git cannot answer, GIT_DIR-style variables, and the two answers _grt_nest_walk gives for
# the tree a command runs in (git says "not a repository" with a .git at or above the directory; a
# repository nested in one whose default branch adopts or cannot answer). A repository git refuses for
# ownership reads as not adopted, as the committed read does everywhere. Only then does the
# named-repository comparison stay out of a repository that never ran init; a directory change is judged
# before this, and one inside `sh -c`, `env -C` or a GIT_DIR= assignment was never judged as one.
_grt_session_adopted() {
    local d rc here
    [ -n "$_grt_start_pwd" ] || return 0
    here=$PWD
    for d in "$payload_cwd" "$_grt_start_pwd"; do
        [ -n "$d" ] || continue
        hook_config_present "$d" && return 0
        CDPATH='' cd "$d" 2>/dev/null || return 0
        devloop_committed_enabled; rc=$?
        if [ "$rc" -eq 1 ]; then _grt_nest_walk || rc=0; fi
        CDPATH='' cd "$here" 2>/dev/null || _grt_cannot_evaluate "judge the on-switch" "cannot return to $here after reading the committed config of $d"
        [ "$rc" -eq 1 ] || return 0
    done
    return 1
}

# The payload is read with the `read` builtin (no fork), and the command is matched before any git
# call, so nothing on the way to the match can fail open. The on-switch comes AFTER the
# match, and is judged from the directory the command runs in (the leading-cd target, else the
# payload's cwd, else the hook process's cwd), not from wherever the hook process was started: a
# process in a non-repo directory with a payload cwd inside an adopted repo would otherwise exit 0 ungated.
payload=""
IFS= read -r -d '' payload || true

# A tree with no .claude/maxine-agents.json (judged without git) is not ours unless the default branch's
# committed config says it is: a PR branch that DELETES the config, checked out in the main checkout,
# must not switch the guard off for its own merge. So the command still goes through
# the git-free merge detectors below (the tokenizer sees `g''h pr merge`, which no substring test
# would), and only a matched merge pays for the committed read -- made, after the on-switch below,
# from the tree the merge runs in.
command=$(_devloop_getpath "$payload" tool_input.command) || command=""
payload_cwd=$(_devloop_getpath "$payload" cwd) || payload_cwd=""
if [ -z "$command" ]; then
    case "$payload" in
        *gh*pr*merge*|*pulls*merge*)
            # a tree with no config is ours only if the committed config says so.
            # The reader failed, so payload_cwd may be empty for that reason: the cwd is sniffed
            # from the raw text, not assumed to be the hook process's, and the
            # committed config is read from that tree
            if hook_payload_unadopted "$payload" "$payload_cwd"; then
                hook_enter_payload_cwd "$HOOK_PAYLOAD_CWD"
                case $? in
                    0|1) ;;   # entered, or positively absent (the hook's own cwd stands)
                    *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
                esac
                _grt_committed_or_exit
            fi
            _grt_cannot_evaluate "read tool_input.command" "the payload mentions a merge but no command could be read from it" ;;
    esac
    exit 0
fi
# a payload that names no cwd runs in the hook process's own: one absolute base for every relative
# cd below (a relative leading cd would otherwise be resolved again from inside itself)
[ -n "$payload_cwd" ] || payload_cwd="${PWD-}"
# From here, until the matched-merge trap below replaces it, an exit that is neither the allow (0) nor
# the block (2) -- a bash error in detection, which would otherwise exit 1 and let the command through --
# blocks, unless perl proves the command text cannot spell a merge. The check runs only on that failure
# path, so an allowed command pays nothing; the check runs in a subshell so an error inside it reads as
# "not proven" and blocks; without perl nothing is proven and the error blocks.
# shellcheck disable=SC2154 # the trap body sets _grt_x first
trap '_grt_x=$?; if [ "$_grt_x" -ne 0 ] && [ "$_grt_x" -ne 2 ]; then if ( devloop_merge_cannot_spell "$command" ); then exit 0; fi; echo "[guard-risk-tier] BLOCKED: merge gate could not evaluate (unexpected exit $_grt_x) [reason=merge-cannot-evaluate]" >&2; exit 2; fi' EXIT   # stderr-ok: exit-2 block path

# _grt_git_env_init -- set _grt_git_env, the env every boxed git call to origin runs under. Such a
# call runs in a background process group, where a prompt on /dev/tty stops it (SIGTTIN) until its
# bound: none may prompt. Prompts off for git, a credential manager and askpass, as
# scripts/branch-push.sh does; ssh BatchMode unless the operator set their own ssh command
# (GIT_SSH_COMMAND, GIT_SSH or core.sshCommand), which is left alone. Called on the merge path
# only, from the repo, so a command that is no merge pays nothing
_grt_git_env=()
_grt_git_env_init() {
    [ "${#_grt_git_env[@]}" -gt 0 ] && return 0
    _grt_git_env=(GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never SSH_ASKPASS_REQUIRE=never)
    if [ -z "${GIT_SSH_COMMAND:-}" ] && [ -z "${GIT_SSH:-}" ] && [ -z "$(git config --get core.sshCommand 2>/dev/null)" ]; then
        _grt_git_env+=("GIT_SSH_COMMAND=ssh -o BatchMode=yes")
    fi
}

# The detectors below are quadratic in bash (a 1 MB heredoc fed to a shell took minutes).
# A long command that perl shows cannot spell a merge in any word is not one: exit before them. Any
# doubt (perl absent or failing, a "merge" spelling, $'...' quoting) runs the detectors --
# up to _GRT_MAX_SCAN bytes (about 85 s through the guard for a 32 KB merge dense in `;` segments
# on a loaded host, about 160 s for short lines under UTF-8: they run more than once, and the
# run-dir parse below is per segment). A longer command that may spell a merge -- with perl
# absent, any longer command -- is never scanned: the scan could outlast the hook timeout, and a
# killed hook lets the command through. It is treated as a matched merge: an adopted tree BLOCKS it
# (after the on-switch and risk.gate) and an unadopted one exits 0, unless it may change directory
# into an adopted one, names more than 64 cd targets or 256 directories, reaches a directory whose
# name holds a newline, or perl is unavailable (below) -- or it names a repository other than the
# tree's own origin (_grt_foreign_or_exit) from an adopted session.
_GRT_MAX_SCAN=32768
_grt_too_long=0
# _grt_bytes <text> -- its length in bytes, whatever the locale (${#} counts characters under UTF-8,
# and multibyte text must not stretch the cap); no fork
_grt_bytes() { local LC_ALL=C; _grt_nbytes=${#1}; }
_grt_nbytes=${#command}
if [ "${#command}" -gt 4096 ] && devloop_merge_cannot_spell "$command"; then exit 0; fi
[ "${#command}" -gt 4096 ] && _grt_bytes "$command" 2>/dev/null   # a restored locale that is not installed warns
[ "$_grt_nbytes" -gt "$_GRT_MAX_SCAN" ] && _grt_too_long=1

# enter when EITHER detector fires: the raw regex (segment-start `gh pr merge`)
# or the tokenizer (finds `true & gh pr merge`, `then gh pr merge`, `"gh" pr merge`)
raw_hit=0
DL_MERGE_COUNT=0; DL_MERGE_OWN_BAD=0; DL_MERGE_UNPARSED=0; DL_MERGE_GRAPHQL=0
if [ "$_grt_too_long" -eq 0 ]; then
    devloop_is_pr_merge_cmd "$command" && raw_hit=1
    devloop_merge_scan "$command"
fi
[ "$_grt_too_long" -eq 1 ] || [ "$raw_hit" -eq 1 ] || [ "$DL_MERGE_COUNT" -ge 1 ] || [ "$DL_MERGE_OWN_BAD" -ge 1 ] || {
    # $'...' / $"..." quoting can spell the command words; when it could not be
    # decoded (an escape perl cannot read, an unterminated quote) fail CLOSED on
    # ANY command containing it, whatever words it shows
    # A backslash-newline between the $ and the quote is joined by bash first
    _grt_bsnl='\
'
    _grt_j="${command//"$_grt_bsnl"/}"
    if [ "$DL_MERGE_UNPARSED" = "1" ] && { [[ "$_grt_j" == *"\$'"* ]] || [[ "$_grt_j" == *'$"'* ]]; }; then :; else exit 0; fi
}
# from here on the command is a matched merge: an exit that is neither the allow (0) nor the block
# (2) -- a bash error the code above never saw -- blocks too
# A pending non-blocking note is printed with the block, since exit 2 is the path whose stderr the agent sees
trap '_grt_x=$?; if [ "$_grt_x" -ne 0 ] && [ "$_grt_x" -ne 2 ]; then echo "[guard-risk-tier] BLOCKED: merge gate could not evaluate (unexpected exit $_grt_x) [reason=merge-cannot-evaluate]" >&2; exit 2; elif [ "$_grt_x" -eq 2 ] && [ -n "${HOOK_ADVICE:-}" ]; then printf "%s\n" "$HOOK_ADVICE" >&2; fi' EXIT   # stderr-ok: exit-2 block path

# The on-switch, judged from the directory the merge runs in -- never from where the hook
# process happens to be. Land in it first, so the repo root and config that hook_devloop_enabled, the
# committed-config reads and everything after them resolve are that directory's, not the process's.
# A command too long to scan is not parsed for its run dir either (the leading-cd and moved-dir parse is
# per segment and unbounded in the command: a dense `a;a;...` megabyte outlasted the hook timeout).
# It runs where the payload says, provably, unless it may change directory
# (devloop_cmd_may_move_dir, one linear pass): then it is an unprovable chain, judged as the parse
# judges one -- the hook process's own cwd counts too (hook_onswitch_present), and so does every
# literal cd target (below the on-switch).
_grt_nl=$'\n'
if [ "$_grt_too_long" -eq 1 ]; then
    HOOK_RUN_DIR="$payload_cwd"; HOOK_RUN_CMD=""; HOOK_RUN_PROVABLE=1
    devloop_cmd_may_move_dir "$command" && HOOK_RUN_PROVABLE=0
else
    hook_resolve_run_dir "$command" "$payload_cwd"
fi
hook_onswitch_present
_grt_on=$?
case "$_grt_on" in
    0|1) ;;   # 1: the directory the merge runs in positively has no .claude/maxine-agents.json (git-free)
    *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
# The over-cap stand-in for _hook_chain_names_adopted, at the point where hook_onswitch_present would
# have called it (neither the payload cwd nor the hook process's cwd is adopted, the chain is
# unprovable): the same hook_cd_records and hook_cd_targets_judge (lib/hook-eval.sh). Up to 64 KB the
# command is read by its words (lib/shell-words.awk, linear); past that, or where the lexer refuses or a
# command word runs a string as code, every literal cd/pushd/`git -C` target and CDPATH assignment is
# found in one linear perl pass each (lib/merge-cmd.sh). Each target is tried from the payload cwd, from
# every distinct directory an earlier target reached (`cd /x && cd sub`) and from each CDPATH entry
# (assigned, or the hook's inherited $CDPATH), by its logical and its physical path as bash's `cd` reads
# it -- entered by lib/shell-words.sh sw_cd_target, the one cd resolver -- (`a/link/../sub` is a/sub; `cd -P`/`-L`/`--` and redirection words reach the directory
# after them). An adopted target, more than 64 targets, more than 256 directories and CDPATH entries
# together, more than 1024 directory lookups (about 1 s), a name holding a newline, a cd whose
# destination cannot be told (`cd -`, ~user/~+/~-, an empty word, a backslash, glob or brace, an
# unpaired quote, a variable the command assigns, a CDPATH that is no literal list) or no perl past the
# words reader blocks: which tree the merge runs in cannot be told in time.
if [ "$_grt_too_long" -eq 1 ] && [ "$HOOK_RUN_PROVABLE" -eq 0 ] && [ "$_grt_on" -eq 1 ]; then
    _grt_fix="move the long text into a file (gh pr merge --body-file <file>, a heredoc written by its own command) and retry"
    case "$payload_cwd" in *"$_grt_nl"*) _grt_cannot_evaluate "find the tree the command runs in" "it is $_grt_nbytes bytes, may spell a merge and runs in a directory whose name holds a newline -- $_grt_fix" ;; esac
    hook_cd_records "$command" perl \
        || _grt_cannot_evaluate "find the tree the command runs in" "it is $_grt_nbytes bytes, may spell a merge, may change directory and $HOOK_CD_WHY -- $_grt_fix"
    hook_cd_targets_judge "$HOOK_CD_REC" "$payload_cwd" 1 \
        || _grt_cannot_evaluate "find the tree the command runs in" "it is $_grt_nbytes bytes, may spell a merge and $HOOK_CD_WHY -- $_grt_fix"
fi
hook_enter_payload_cwd "$HOOK_ONSWITCH_DIR"
case $? in
    0|1) ;;   # entered, or positively absent (the hook's own cwd stands)
    *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac

# From here every committed-config read of THIS tree is memoized for the run (lib/committed-config.sh;
# not exported, so risk-tier.sh and the other children never inherit it): the on-switch below, the probe before
# the knob reads and every devloop_committed_config after it see ONE answer, and a transient git failure
# between two reads cannot swap a committed risk.gate=block for the plugin default.
_DL_COMMITTED_MEMO=1

if [ "$_grt_on" -eq 1 ]; then
    # no config in the tree: only the committed config can make this ours (a git that refuses an
    # unadopted repo just answers "no", never a block). Unless a repository enclosing
    # this one adopts: a nested repo has no default branch of its own to ask
    _grt_committed_or_exit
else
    hook_devloop_enabled
    case $? in
        0) ;;
        1)
            # the checkout says enabled:false: a PR branch checked out where the merge runs may say
            # that about itself -- the default branch decides; a nested repo's planted
            # enabled:false is no better than its missing config
            _grt_committed_or_exit
            ;;
        *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
    esac
fi
devloop_heartbeat "guard-risk-tier.sh"

# The knobs that judge this merge come from the default branch's committed config
# (env, then the newer of refs/heads/<default> and origin/<default>, then defaults), never the
# checkout the merge runs from;
# risk-tier.sh and review-stamp.sh (run below) inherit the same rule
export DL_RISK_FROM_COMMITTED=1
# Probe the committed config ONCE before the first knob read. devloop_committed_config falls to the
# plugin defaults when the committed read does not answer, which is right for a repo with no committed config but
# would judge a committed risk.gate=block / autoMergeCap=L as advisory / M when git merely failed (a tree whose
# working-tree config is present never needed the committed read before this point). rc 0/1 are memoized.
# (scripts/risk-tier.sh runs as its own process and probes its own committed reads.)
# Layer 3 too. Knobs the committed config leaves unset (risk.gate, gate.prRequires, merge.requires in a
# repo that keeps the shipped defaults) come from the plugin's defaults.json -- the default branch's committed copy
# when the plugin root is inside the repository. Each knob read below runs in a $( ) subshell, so a layer-3 read
# made there is not memoized for the next one, and a git failure on it falls back to the ON-DISK defaults.json (the
# PR branch's own copy when the plugin root is the checkout). Probed once here, at top level, the answer is memoized
# for every later read in this tree, and a git that cannot answer blocks.
_grt_probe_committed() {
    _devloop_committed_json
    case $? in
        2) _grt_cannot_evaluate "${DL_COMMITTED_STEP:-read the committed config}" "${DL_COMMITTED_ERR:-git did not answer}" ;;
    esac
    devloop_committed_defaults_check \
        || _grt_cannot_evaluate "read the committed defaults.json" "${DL_COMMITTED_ERR:-git did not answer}"
}
_grt_probe_committed
gate=$(devloop_committed_config risk.gate advisory)
case "$gate" in
    off) exit 0 ;;
    advisory|block) ;;
    *) gate=block ;;
esac
# A command too long to scan that may spell a merge (above) is blocked in an adopted tree
if [ "$_grt_too_long" -eq 1 ]; then
    _grt_cannot_evaluate "match the command" "it is $_grt_nbytes bytes and may spell a merge; the merge detectors check at most $_GRT_MAX_SCAN bytes within the hook timeout -- move the long text into a file (gh pr merge --body-file <file>, a heredoc written by its own command) and retry"
fi

# Jurisdiction cross-check. The on-switch above has already judged, and entered, the
# tree the merge runs in -- a leading `cd` into a DIFFERENT adopted repo is gated by THAT repo's
# config, and only an unadopted target exits there -- so the repo root compared against here is that
# tree's own and "a different repo" is not reachable on a provable chain; the check stays as a
# fail-closed backstop (an unreadable identity still blocks).
# A cd or `git -C` that is not part of a leading chain (`gh pr merge 5; cd /x`) is
# ambiguous (HOOK_RUN_PROVABLE=0), so the merge is gated
if [ "$HOOK_RUN_PROVABLE" -eq 1 ]; then jur_target="$HOOK_RUN_DIR"; else jur_target=""; fi
hook_in_jurisdiction "$jur_target"
case $? in
    0) ;;
    1) _grt_foreign_or_exit ;;   # positively a different repo, or not a repository (unless the merge names another)
    *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac

# Land in the tree the merge will ACTUALLY run in: a provable leading cd's target, else the
# payload cwd -- the on-switch above judged that same directory.
hook_enter_payload_cwd "$HOOK_RUN_DIR"
case $? in
    0|1) ;;   # entered, or positively absent (the hook's own cwd stands)
    *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
hook_git "read the git dir" rev-parse --git-dir
case $? in
    0) ;;
    1)
        # not a repository: nothing to gate -- unless this is inside the consumer repo itself
        hook_cwd_in_consumer_root && _grt_cannot_evaluate "read the git dir" "git says $(pwd) is not a repository, but it is inside the maxine-agents repo"
        _grt_foreign_or_exit
        ;;
    *) _grt_cannot_evaluate "$HOOK_EVAL_STEP" "$HOOK_EVAL_ERR" ;;
esac
# The memo is keyed by the directory, and the tree entered above may not be the one the on-switch judged
# (an unprovable chain judged by the process cwd): probe again before the knob reads below. In the same directory
# this is a memo hit -- no git call.
_grt_probe_committed

# --- which head? ------------------------------------------------------------
# The first bare argument after `gh pr merge` (flags and their values
# skipped) names the PR: a branch, a number, or a URL. Absent -> HEAD.
pr_arg=$(devloop_merge_pr_arg "$command")
pr_repo=$(devloop_merge_repo "$command")
# The repository every PR read of this run acts on (the head, the checks): the merge's own -R (a URL
# spelling normalised), else the one gh resolves for it. Set once by _grt_resolve_repo; empty = unresolvable.
_grt_rr=""; _grt_rr_done=0; _grt_pr_oid=""
_grt_resolve_repo() {
    [ "$_grt_rr_done" -eq 0 ] || return 0
    _grt_rr_done=1
    if [ -n "$pr_repo" ]; then
        _grt_rr=$(devloop_repo_normalize "$pr_repo" 2>/dev/null) || _grt_rr=""
    else
        _grt_rr=$(MAXINE_AGENTS_PR_TIMEOUT=10 devloop_pr_rest_gh_slug . 2>/dev/null </dev/null) || _grt_rr=""
    fi
    return 0
}

head_ref=""
unresolved=""
unfetched_oid=""; unfetched_pr=""
if [ -z "$pr_arg" ]; then
    head_ref="HEAD"
else
    case "$pr_arg" in
        *[!0-9]*)
            # a URL ending in /pull/<n> is a number too
            if [[ "$pr_arg" =~ ^https?://([^/]+)/([^/]+/[^/]+)/pull/([0-9]+)$ ]]; then
                if [ -z "$pr_repo" ]; then
                    if [ "${BASH_REMATCH[1]}" = "github.com" ]; then pr_repo="${BASH_REMATCH[2]}"; else pr_repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"; fi
                fi
                pr_arg="${BASH_REMATCH[3]}"
            elif [[ "$pr_arg" =~ /pull/([0-9]+)$ ]]; then
                pr_arg="${BASH_REMATCH[1]}"
            else
                stripped="${pr_arg#\"}"; stripped="${stripped%\"}"
                if git rev-parse --verify -q "$stripped" >/dev/null 2>&1; then head_ref="$stripped"
                elif _devloop_ref_state "refs/remotes/${_DL_COMMITTED_REMOTE:-origin}/$stripped"; then head_ref="refs/remotes/${_DL_COMMITTED_REMOTE:-origin}/$stripped"   # the resolved remote, as an exact ref
                else unresolved="branch '$stripped' does not resolve locally"
                fi
            fi
            ;;
    esac
    if [ -z "$head_ref" ] && [ -z "$unresolved" ]; then
        oid=""
        # The head over REST (`gh pr view --json` is GraphQL, refused in cloud sessions), one read
        # boxed at the same 10 s. The repository is the one the merge acts on: its -R, else what gh itself
        # resolves (_grt_resolve_repo: GH_REPO/GH_HOST, a gh-resolved remote, the parent of a fork) --
        # never origin's slug, which can name another repository. An unreadable PR -- no gh or lib, no
        # repository, a failed, empty or missing read -- leaves $oid empty, which is "cannot resolve", and
        # that blocks below (fail-closed).
        if command -v gh >/dev/null 2>&1 && command -v devloop_pr_rest_view >/dev/null 2>&1; then
            _grt_resolve_repo
            if [ -n "$_grt_rr" ]; then
                oid=$(MAXINE_AGENTS_PR_TIMEOUT=10 devloop_pr_rest_view "$_grt_rr" "$pr_arg" .headRefOid 2>/dev/null </dev/null || true)
            fi
        fi
        _grt_pr_oid="$oid"
        if [ -n "$oid" ] && git rev-parse --verify -q "$oid^{commit}" >/dev/null 2>&1; then
            head_ref="$oid"
        elif [ -n "$oid" ]; then
            unfetched_oid="$oid"; unfetched_pr="$pr_arg"
            unresolved="PR #$pr_arg head $oid is not fetched locally (git fetch origin first)"
        else
            unresolved="cannot resolve PR '$pr_arg' to a head (gh absent, offline, or not a PR)"
        fi
    fi
fi

lt_helper="$_grt_dir/../scripts/loop-telemetry.sh"
_grt_emit() {
    [ -f "$lt_helper" ] || return 0
    # shellcheck source=/dev/null
    . "$lt_helper" 2>/dev/null || return 0
    command -v emit >/dev/null 2>&1 && emit risk_gate "$@" 2>/dev/null
    return 0
}

# --- one merge per command ---------------------------------------------------
# Only the FIRST merge invocation is gated below (its head, its pin), so a
# command carrying several would let the rest through unchecked: refuse it.
devloop_merge_scan "$command"
# Merge text the guard cannot reason about (a merge on the right of a pipe, nested
# in $( ) / backticks / ( ), or handed to an interpreter as a quoted word -- `sh -c "gh pr
# merge 6"`) is refused, not skipped. Quoted mentions in a commit message / echo stay free.
if [ "$DL_MERGE_OWN_BAD" -ge 1 ]; then
    {
        echo "[guard-risk-tier] BLOCKED: merge gate: merge must be its own command: $DL_MERGE_OWN_WHY [reason=merge-not-own-command]"
        echo "  Run it as a plain command of its own, not piped, nested or wrapped in sh -c/eval: gh pr merge <n> --squash --match-head-commit <sha>"
    } >&2
    _grt_emit "decision=block" "reason=merge-not-own-command" || true
    exit 2
fi
# The raw-regex detector matched, so this LOOKS like a merge. If the tokenizer
# finds no real merge invocation (quoted text such as `git commit -m "...; gh
# pr merge 1"`) or could not parse the command (an unterminated quote), we
# cannot tell a mention from a merge hidden by a parse desync: fail CLOSED.
# Accepted false positive (documented): a command that merely mentions
# `; gh pr merge` inside quotes is refused too.
raw_n=$(devloop_raw_merge_count "$command")
if [ "$DL_MERGE_COUNT" -lt 1 ] || [ "$DL_MERGE_UNPARSED" = "1" ] || [ "$raw_n" -gt "$DL_MERGE_COUNT" ]; then
    {
        echo "[guard-risk-tier] BLOCKED: merge gate: this command looks like a PR merge but could not be parsed as exactly one merge invocation (quoted mention, comment, or unterminated quote) [reason=merge-unparsed]"
        echo "  Run the merge as its own command, with no other text around it, and avoid \$'...' quoting in merge commands: gh pr merge <n> --squash --match-head-commit <sha>"
    } >&2
    _grt_emit "decision=block" "reason=merge-unparsed" || true
    exit 2
fi
if [ "$DL_MERGE_COUNT" -gt 1 ]; then
    {
        echo "[guard-risk-tier] BLOCKED: merge gate: this command contains $DL_MERGE_COUNT merge invocations; only one merge per command is allowed [reason=merge-multiple]"
        echo "  Run each merge as its own command so each head is checked."
    } >&2
    _grt_emit "decision=block" "reason=merge-multiple" || true
    exit 2
fi

# --- plugin-version leg -------------------------------------------------------
# The repo's minPluginVersion, from the env override (MAXINE_AGENTS_MINPLUGINVERSION, the user's own shell) or
# else the default branch's committed config (a PR branch cannot lower it), against the copy of the plugin
# running this hook. An installed version that cannot be read never meets a minimum (fail closed).
if [ -n "${MAXINE_AGENTS_MINPLUGINVERSION:-}" ]; then
    _grt_min_specs=$(devloop_env_min_specs)
else
    _grt_min_specs=$(devloop_repo_min_specs "${_DL_COMMITTED_JSON:-}")
fi
if [ -n "$_grt_min_specs" ] \
    && _grt_min_lines=$(devloop_min_unmet_lines "this repo (minPluginVersion)" "$_grt_min_specs"); then
    {
        echo "[guard-risk-tier] BLOCKED: plugin below the repo's minimum [reason=plugin-below-minimum]"
        printf '%s\n' "$_grt_min_lines" | sed 's/^/  /'
        echo "  The merge gate this repo relies on may be absent from the older copy. Update, reload, then retry."
    } >&2
    _grt_emit "decision=block" "reason=plugin-below-minimum" || true
    exit 2
fi

# --- review-clean leg --------------------------------------------------------
# Independent of risk.gate's advisory/block mode (only "off" skips the whole
# hook): when gate.prRequires lists "review-clean", a head without a clean
# review stamp (scripts/review-stamp.sh check) may not be merged at all. A
# head that cannot be resolved to a LOCAL commit has nothing to look a stamp
# up by, so it is itself a block here (every mode but "off", which exited
# above): the review requirement must not be dodged by an unfetched PR head.
pr_requires_raw=$(devloop_committed_config gate.prRequires '["tests-green","review-clean"]')
# the key is defaulted, so it never reads empty unless a MAXINE_AGENTS_GATE_PRREQUIRES set to "" says so:
# empty is a failed read (or an unusable override), not "no legs" -- block
[ -n "$pr_requires_raw" ] || _grt_cannot_evaluate "read gate.prRequires" "the config read returned nothing"
if [[ "$pr_requires_raw" == *'"review-clean"'* ]]; then
    rc_head=""
    [ -n "$head_ref" ] && rc_head=$(git rev-parse --verify -q "$head_ref^{commit}" 2>/dev/null || true)
    if [ -z "$rc_head" ]; then
        if [ -n "$unfetched_oid" ]; then
            rc_why="head ${unfetched_oid:0:7} of PR #$unfetched_pr is not fetched locally; git fetch origin and retry"
        else
            rc_why="${unresolved:-head of this merge does not resolve to a local commit}; fetch it and retry"
        fi
        {
            echo "[guard-risk-tier] BLOCKED: review panel: $rc_why [reason=review-head-unresolved]"
            echo "  A merge whose head cannot be checked for a clean review stamp is refused"
            echo "  (gate.prRequires has review-clean), even with risk.gate=advisory."
        } >&2
        _grt_emit "decision=block" "reason=review-head-unresolved" || true
        exit 2
    fi
    rc_base=$(devloop_default_base_ref)   # an exact full ref
    rc_cargs=(check --head "$rc_head")
    [ -n "$rc_base" ] && rc_cargs+=(--base "$rc_base")
    if ! rc_reason=$("$_grt_dir/../scripts/review-stamp.sh" "${rc_cargs[@]}" 2>&1); then
        rc_reason=$(printf '%s' "$rc_reason" | head -1)
        {
            echo "[guard-risk-tier] BLOCKED: review panel not clean for ${rc_head:0:7}: $rc_reason [reason=review-not-clean]"
            echo "  An unreviewed head may not be merged (gate.prRequires has review-clean),"
            echo "  even with risk.gate=advisory. Run /maxine-agents:review ${rc_head:0:7}, then retry."
        } >&2
        _grt_emit "decision=block" "reason=review-not-clean" || true
        exit 2
    fi
fi

# --- merge legs ----------------------------------------------------------------
# Same stance as the review leg: every mode but "off" blocks. The merged tree
# must be the tested tree: head contains fresh origin/<default> (main-current),
# the full local gate (gate.merge, else gate.test) passed on exactly that head
# with a clean tree (merge-gate), the merge command pins that head
# (head-pinned), and CI is not red or pending (merge.ciChecks, unless off).
#   main-current passes when origin/<default> is an ancestor of the head, OR the
#   head is contained (lib/doc-only.sh devloop_contained_head: merging origin/<default>
#   into it changes nothing, so the tree that merges is the tested tree), OR
#   every file main changed since the merge-base matches merge.allowedDrift
#   (default .claude/memory/*; NOT gate.docOnlyGlobs): the shared-memory hook pushes `memory: sync` commits
#   to main constantly, which must not make every PR stale. A main commit
#   touching any path outside merge.allowedDrift blocks (the first such path is
#   logged to .claude/.pr-checks/merge-guard.log, never echoed into the notice).
# Known race: main can still move between this check and the merge on a plan
# without branch protection; the next merge's check catches the drift.
_grt_mblock() { # <reason-token> <message> <recovery>
    {
        echo "[guard-risk-tier] BLOCKED: merge gate: $2 [reason=$1]"
        echo "  $3"
    } >&2
    _grt_emit "decision=block" "reason=$1" || true
    exit 2
}
# merge-time keys come from the default branch's committed config (the newer of the local default branch and <remote>/<default>),
# never the working tree: a checked-out PR branch cannot weaken the checks that judge it
merge_requires=$(devloop_committed_config merge.requires '["main-current","merge-gate","head-pinned"]')
# an empty read (a failed $(...) under load, or a set-but-empty value) would require no legs at all:
# block, as gate.prRequires does; `[]` is how a repo requires none
[ -n "$merge_requires" ] || _grt_cannot_evaluate "read merge.requires" "the config read returned nothing (set merge.requires to [] to require no merge legs)"
ci_mode=$(devloop_committed_config merge.ciChecks wait)
# a builtin match, no fork: a pipeline that fails under load (fork/EAGAIN) must not read as "this
# leg is not required" and skip it
has_req() { [[ "$merge_requires" == *"\"$1\""* ]]; }
if has_req main-current || has_req merge-gate || has_req head-pinned || [ "$ci_mode" != "off" ]; then
    mg_head=""
    [ -n "$head_ref" ] && mg_head=$(git rev-parse --verify -q "$head_ref^{commit}" 2>/dev/null || true)
    if [ -z "$mg_head" ]; then
        _grt_mblock merge-head-unresolved "${unresolved:-head of this merge does not resolve to a local commit}" \
            "Fetch the PR head (git fetch origin), or run the merge from the PR's branch checkout, and retry."
    fi
    mg_h7=${mg_head:0:7}
    mg_gc=$(git rev-parse --git-common-dir 2>/dev/null || true)
    mg_root=$(cd "$mg_gc" 2>/dev/null && cd .. && pwd)
    # The default branch's name is the one the committed read above resolved (a lookup that failed already
    # blocked there; positive absence leaves it empty and main stands) -- no second lookup, no second ls-remote
    mg_base="${_DL_COMMITTED_BASE:-}"
    # ...and its remote: origin, or the one non-origin remote the lookup chose (git clone -o upstream)
    mg_rmt="${_DL_COMMITTED_REMOTE:-origin}"
    mg_def="${mg_base#"$mg_rmt"/}"; [ -n "$mg_def" ] || mg_def=main
    # main-current compares against refs/remotes/$mg_rmt/$mg_def as a FULL ref: a short "origin/main"
    # resolves to a local branch of that name first
    mg_suite=$(devloop_committed_config gate.merge "")
    [ -n "$mg_suite" ] || mg_suite=$(devloop_committed_config gate.test "")

    _grt_fetch_base() { # <what cannot be verified without it>
        _grt_git_env_init
        devloop_bounded 60 env "${_grt_git_env[@]}" git fetch -q -- "$mg_rmt" "+refs/heads/$mg_def:refs/remotes/$mg_rmt/$mg_def" >/dev/null 2>&1 </dev/null \
            || _grt_mblock merge-fetch-failed "git fetch $mg_rmt $mg_def failed or timed out, so $1 cannot be verified" \
                "Restore network access to $mg_rmt and retry the merge."
    }
    if has_req main-current; then
        _grt_fetch_base main-current
        if ! git merge-base --is-ancestor "refs/remotes/$mg_rmt/$mg_def" "$mg_head" 2>/dev/null \
            && ! devloop_contained_head "refs/remotes/$mg_rmt/$mg_def" "$mg_head"; then
            mg_mb=$(git merge-base "$mg_head" "refs/remotes/$mg_rmt/$mg_def" 2>/dev/null || true)
            if [ -n "$mg_mb" ]; then
                mg_nondoc=$(devloop_first_non_allowed_path "$mg_mb" "refs/remotes/$mg_rmt/$mg_def")
            else
                mg_nondoc="(no merge-base)"
            fi
            if [ -n "$mg_nondoc" ]; then
                mg_behind=$(git rev-list --count "$mg_head..refs/remotes/$mg_rmt/$mg_def" 2>/dev/null || echo "?")
                # a path taken from the remote is data, not notice text: log it, do not echo it
                mkdir -p "$mg_root/.claude/.pr-checks" 2>/dev/null
                printf '%s merge-behind-main head %s first path outside merge.allowedDrift: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$mg_h7" "$mg_nondoc" >> "$mg_root/.claude/.pr-checks/merge-guard.log" 2>/dev/null
                _grt_mblock merge-behind-main "head $mg_h7 is $mg_behind commit(s) behind $mg_rmt/$mg_def and main changed a path outside merge.allowedDrift (first one logged in .claude/.pr-checks/merge-guard.log)" \
                    "Rebase onto $mg_rmt/$mg_def, re-run the merge gate (${CLAUDE_PLUGIN_ROOT:-<plugin>}/scripts/merge-gate.sh <new head>), carry the review (review-stamp.sh amend --rebased --from <old> --head <new>), push, then retry the merge."
            fi
        fi
    fi

    # A head the merge queue built on lanes waiting on CI (the last line of a spec-<card> record names it) carries their
    # commits: it merges only once the default branch holds each lane head under it. No record: not speculative. A
    # record that cannot be read or parsed blocks; the queue's half-written .tmp is not one yet. Reads the queue's own
    # records only (a set-aside spec-<card>.prev.* included); writes nothing.
    mg_sre=$'^[A-Za-z0-9_-]+\t([0-9a-f]{40})$'
    mg_sfix="Let the merge queue merge it once the lanes under it have merged (merge-queue.sh add <card> <branch>), or rebuild the branch on $mg_rmt/$mg_def."
    for mg_sf in "$mg_gc"/maxine-agents/swarm/spec-*; do
        case "$mg_sf" in (*.tmp) continue ;; esac
        [ -e "$mg_sf" ] || continue
        mg_sr=$(cat "$mg_sf" 2>/dev/null) || mg_sr=""; mg_sl=""
        while IFS= read -r mg_l; do
            [[ "$mg_l" =~ $mg_sre ]] && mg_sl="$mg_sl ${BASH_REMATCH[1]}" || { mg_sl=""; break; }
        done <<< "$mg_sr"
        [ -n "$mg_sl" ] || _grt_mblock merge-speculative "the merge queue's record $(cd "${mg_sf%/*}" 2>/dev/null && pwd)/${mg_sf##*/} cannot be read, so $mg_h7 cannot be shown to carry no unmerged lane" "Re-add the lane its name carries to the merge queue (merge-queue.sh add <card> <branch>: it rebuilds that lane and drops the record), or remove the file if that lane has no open PR, then retry."
        [ "${mg_sl##* }" = "$mg_head" ] || continue
        for mg_sh in ${mg_sl% *}; do
            devloop_contained_head "$mg_sh" "refs/remotes/$mg_rmt/$mg_def" \
                || _grt_mblock merge-speculative "head $mg_h7 was built by the merge queue on lane head ${mg_sh:0:7}, which $mg_rmt/$mg_def does not hold yet" "$mg_sfix"
        done
    done

    if has_req merge-gate; then
        if [ -z "$mg_suite" ]; then
            _grt_mblock merge-gate-unconfigured "merge-gate is required but neither gate.merge nor gate.test is set, so no head can have a merge stamp" \
                "Set gate.merge or gate.test, or remove merge-gate from merge.requires, in .claude/maxine-agents.json."
        else
            mg_stamp="$mg_root/.claude/.pr-checks/merge-$mg_head.json"
            mg_sj=""; [ -f "$mg_stamp" ] && mg_sj=$(cat "$mg_stamp" 2>/dev/null)
            mg_ssha=$(_devloop_getpath "$mg_sj" sha)
            # A stamp that names another commit was taken over from that one (merge.reuseSameTree). The stamp only names
            # it: everything else is proven here again, from git, against the default branch as it is now.
            if [ -n "$mg_sj" ] && [ "$mg_ssha" != "$mg_head" ] && [ "$(devloop_committed_config_strict merge.reuseSameTree false)" = "true" ]; then
                has_req main-current || _grt_fetch_base "the merge-gate stamp"  # GUARD:st-fetch
                mg_gap=$(devloop_committed_memo_reset; devloop_same_tree_gap "$mg_head" "$mg_ssha" "${mg_stamp%/*}") \
                    || _grt_mblock merge-gate-not-taken-over "the merge-gate stamp of $mg_h7 names another commit, which does not cover it: ${mg_gap:-the check failed}" \
                        "Run: ${CLAUDE_PLUGIN_ROOT:-<plugin>}/scripts/merge-gate.sh $mg_head   (it runs $mg_suite at that exact head when no stamp covers it), then retry the merge."
                mg_ssha="$mg_head"
            fi
            if [ -z "$mg_sj" ]; then
                _grt_mblock merge-gate-missing "no merge-gate stamp for $mg_h7 (the full gate has not passed on this exact head with a clean tree)" \
                    "Run: ${CLAUDE_PLUGIN_ROOT:-<plugin>}/scripts/merge-gate.sh $mg_head   (it runs $mg_suite in a clean worktree at that exact head and stamps it), then retry the merge."
            elif [ "$mg_ssha" != "$mg_head" ]; then
                _grt_mblock merge-gate-stale "merge-gate stamp does not match head $mg_h7" \
                    "Run: ${CLAUDE_PLUGIN_ROOT:-<plugin>}/scripts/merge-gate.sh $mg_head   (it runs $mg_suite in a clean worktree at that exact head and stamps it), then retry the merge."
            elif [ "$(_devloop_getpath "$mg_sj" suite)" != "$(printf '%s' "$mg_suite" | tr -d '\000-\037\177')" ]; then
                _grt_mblock merge-gate-suite "merge-gate stamp for $mg_h7 is for suite '$(_devloop_getpath "$mg_sj" suite)', not '$mg_suite'" \
                    "Run: ${CLAUDE_PLUGIN_ROOT:-<plugin>}/scripts/merge-gate.sh $mg_head   (it runs $mg_suite in a clean worktree at that exact head and stamps it), then retry the merge."
            fi
        fi
    fi

    if has_req head-pinned; then
        mg_pin="$DL_MERGE_PIN"
        if [ "$mg_pin" != "$mg_head" ]; then
            if [ -z "$mg_pin" ]; then mg_why="the merge command does not pin the head"; else mg_why="the merge pins ${mg_pin:0:7}, not the checked head $mg_h7"; fi
            _grt_mblock merge-head-not-pinned "$mg_why" \
                "Retry with: gh pr merge <n> --squash --match-head-commit $mg_head   (REST: -f sha=$mg_head)"
        fi
    fi

    if [ "$ci_mode" != "off" ]; then
        ci_target="$pr_arg"
        ci_out=""; ci_rc=0; ci_ok=1
        if command -v gh >/dev/null 2>&1 && command -v devloop_pr_rest_checks >/dev/null 2>&1; then
            # The checks over REST (the GraphQL pr-checks read is not used), of the very head the guard classified
            # and pins ($mg_head; for a PR number, the head read above), in the repository that head was read from.
            # No PR is looked up again: a lookup by head branch misses a fork's (cross-repo) PR. A sha GitHub has
            # no checks for (never pushed) reads as unavailable, never as none. No repository or head is "unavailable".
            # The pin test runs BEFORE the repository test, so an unpinned merge by branch name or with
            # no argument blocks whether or not gh can name the repository (that would read as "CI unavailable",
            # only a notice under merge.ciChecks=wait)
            ci_sha=""
            case "$ci_target" in
                *[!0-9]*|'')
                    # the local tip stands for the commit GitHub will merge ONLY when the merge pins it
                    # (--match-head-commit): unpinned, a stale local branch could pass CI while gh merges a
                    # newer, failing head -- and no second PR lookup is made (it misses a fork's PR)
                    if [ -n "$mg_head" ] && [ "$DL_MERGE_PIN" = "$mg_head" ]; then
                        ci_sha="$mg_head"
                    else
                        _grt_mblock merge-ci-unpinned "the merge does not pin its head, so CI for the commit GitHub will merge cannot be confirmed" \
                            "Pin it with --match-head-commit ${mg_head:-<sha>} (REST: -f sha=<sha>), then retry."
                    fi ;;
                *) ci_sha="$_grt_pr_oid" ;;
            esac
            _grt_resolve_repo
            [ -n "$_grt_rr" ] || ci_sha=""
            if [ -n "$ci_sha" ]; then
                ci_out=$(MAXINE_AGENTS_PR_TIMEOUT=30 devloop_pr_rest_checks "$_grt_rr" "$ci_sha" 2>/dev/null </dev/null) || ci_rc=$?
            else
                ci_rc=1
            fi
            # Zero rows with rc 0 is "none reported"; a non-zero exit is "unavailable" (read error, truncated
            # or page-capped list, timeout, no such PR) whatever rows came before it -- but a bad row printed
            # before the cut still blocks: the row checks below run first.
            if [ "$ci_rc" -ne 0 ]; then ci_ok=0; fi
        else
            ci_ok=0
        fi
        ci_bad=$(printf '%s\n' "$ci_out" | grep -E '^(fail|cancel) ' | head -1 || true)
        ci_pend=$(printf '%s\n' "$ci_out" | grep -E '^pending ' | head -1 || true)
        if [ -n "$ci_bad" ]; then
            _grt_mblock merge-ci-failing "a CI check is failing: ${ci_bad#* }" \
                "Fix the failure (list the checks of ${ci_sha:-the PR head}: gh api repos/${_grt_rr:-<owner>/<repo>}/commits/${ci_sha:-<sha>}/check-runs), push, re-run the merge gate, and retry."
        elif [ -n "$ci_pend" ]; then
            _grt_mblock merge-ci-pending "a CI check is still pending: ${ci_pend#* }" \
                "Wait for CI to finish (re-read gh api repos/${_grt_rr:-<owner>/<repo>}/commits/${ci_sha:-<sha>}/check-runs until none is pending) and retry."
        elif [ "$ci_ok" -eq 0 ]; then
            if [ "$ci_mode" = "require" ]; then
                _grt_mblock merge-ci-unavailable "CI status could not be read (gh unavailable, offline, or timed out) and merge.ciChecks=require" \
                    "Restore gh access and retry, or set merge.ciChecks to wait/off in .claude/maxine-agents.json (an H-tier change)."
            fi
            hook_advice_add "[guard-risk-tier] notice: CI status could not be read -- not blocking (merge.ciChecks=wait)"
        elif [ -z "$ci_out" ] && [ "$ci_mode" = "require" ]; then
            _grt_mblock merge-ci-none "no CI checks reported and merge.ciChecks=require" \
                "Wait for CI to report, or set merge.ciChecks to wait/off in .claude/maxine-agents.json (an H-tier change)."
        fi
    fi
fi

# A merge that cannot be classified cannot be shown to carry no secret-shaped line, so it
# blocks in every mode but "off" (which exited above), advisory included -- not only under "block"
if [ -n "$unresolved" ]; then
    {
        echo "[guard-risk-tier] BLOCKED: $unresolved [reason=unresolved] -- the merge cannot be tiered, and an"
        echo "unclassifiable merge may not pass under the cap. Merge from the PR's branch"
        echo "checkout (gh pr checkout <n>, then gh pr merge) or name the local branch."
    } >&2
    _grt_emit "decision=block" "reason=unresolved" || true
    exit 2
fi

# A classifier that fails or prints nothing cannot say the tier is under the cap -- nor
# that the change adds no secret-shaped line, so it blocks in every mode but "off"
# The base is the default branch, named explicitly as an exact full ref: with no base classify would
# diff the working tree, not the merged head, and see nothing (a repo on master or
# trunk would merge a secret-carrying branch at rc 0). devloop_default_base_ref trusts origin/HEAD's
# target; anything else it offers with an origin remote (the refs/remotes/origin/main fallback) is a
# guess -- an origin whose default is master, with origin/HEAD unset (init + remote add + fetch),
# made the PR's own branch named main, or a branch stacked on it, the "base".
# So when origin/HEAD did not name the base, ask the remote for its HEAD (bounded, no
# prompt), fetch that branch if it is missing, and diff against it; a remote that cannot answer
# blocks. With no remote at all the base is the local main (devloop_default_base_ref). With no
# origin the same steps run against the one remote the committed read chose (the single remote, or the
# one checkout.defaultRemote / branch.<default>.remote names); a local branch is never the base.
cl_base=$(devloop_default_base_ref)
# The remote the committed read chose (origin, or the one non-origin remote: git clone -o upstream)
cl_rmt="${_DL_COMMITTED_REMOTE:-origin}"
cl_sym=$(git symbolic-ref -q "refs/remotes/$cl_rmt/HEAD" 2>/dev/null || true)
if git remote get-url "$cl_rmt" >/dev/null 2>&1 && { [ -z "$cl_base" ] || [ "$cl_base" != "$cl_sym" ]; }; then
    _grt_git_env_init
    cl_rh=$(devloop_bounded 30 env "${_grt_git_env[@]}" \
        git ls-remote --symref -- "$cl_rmt" HEAD 2>/dev/null </dev/null || true)
    cl_rb=$(printf '%s\n' "$cl_rh" | sed -n 's#^ref: refs/heads/\([^[:space:]]*\)[[:space:]]*HEAD$#\1#p' | head -1)
    if [ -z "$cl_rb" ] || ! git check-ref-format "refs/heads/$cl_rb" >/dev/null 2>&1; then
        _grt_emit "decision=block" "reason=tier-unclassified" || true
        _grt_cannot_evaluate "classify the head's risk tier" "$cl_rmt/HEAD is not set and the remote's default branch could not be read, so the merged head cannot be diffed -- run: git remote set-head $cl_rmt -a"
    fi
    if ! git show-ref --verify -q "refs/remotes/$cl_rmt/$cl_rb" 2>/dev/null; then
        devloop_bounded 60 env "${_grt_git_env[@]}" \
            git fetch -q -- "$cl_rmt" "+refs/heads/$cl_rb:refs/remotes/$cl_rmt/$cl_rb" >/dev/null 2>&1 </dev/null || true
        if ! git show-ref --verify -q "refs/remotes/$cl_rmt/$cl_rb" 2>/dev/null; then
            _grt_emit "decision=block" "reason=tier-unclassified" || true
            _grt_cannot_evaluate "classify the head's risk tier" "the remote's default branch $cl_rb could not be fetched, so the merged head cannot be diffed"
        fi
    fi
    cl_base="refs/remotes/$cl_rmt/$cl_rb"
fi
if [ -z "$cl_base" ]; then
    _grt_emit "decision=block" "reason=tier-unclassified" || true
    _grt_cannot_evaluate "classify the head's risk tier" "no default branch resolves (origin/HEAD, the remote's HEAD, or main in a repo with no remote), so the merged head cannot be diffed -- with a remote, run: git remote set-head $cl_rmt -a"
fi
verdict=$("$_grt_dir/../scripts/risk-tier.sh" classify --base "$cl_base" --head "$head_ref" 2>&1) || verdict_rc=$?
if [ "${verdict_rc:-0}" -ne 0 ] || [ -z "$verdict" ] || ! printf '%s' "$verdict" | grep -q 'merge='; then
    why="risk-tier.sh classify exited ${verdict_rc:-0}: $(printf '%s' "$verdict" | tail -1)"
    _grt_emit "decision=block" "reason=tier-unclassified" || true
    _grt_cannot_evaluate "classify the head's risk tier" "$why"
fi
verdict=$(printf '%s\n' "$verdict" | grep '^tier=' | tail -1)
# anchored on the fixed leading fields: a changed path's name inside reasons=(...) cannot supply
# them (a file named "x merge=auto y" would flip a greedy parse)
_grt_vre='^tier=([LMH]) planned=[^ ]* computed=[^ ]* cap=([LMH]) merge=(auto|human) files=[0-9]+ lines=[0-9]+ secrets=([0-9]+) '
if [[ "$verdict" =~ $_grt_vre ]]; then
    tier="${BASH_REMATCH[1]}"; cap="${BASH_REMATCH[2]}"; merge="${BASH_REMATCH[3]}"; secrets="${BASH_REMATCH[4]}"
else
    _grt_emit "decision=block" "reason=tier-unclassified" || true
    _grt_cannot_evaluate "classify the head's risk tier" "unreadable verdict: ${verdict:0:200}"
fi
reasons="${verdict#* reasons=}"
[ "$reasons" != "$verdict" ] || reasons=""
if [ "${#reasons}" -gt 400 ]; then reasons="${reasons:0:400}...(run scripts/risk-tier.sh classify for the full list)"; fi

# A secret-shaped added line is held for a person in every mode but "off" (which exited
# above), whatever the cap and even under risk.gate=advisory: a pushed credential cannot be undone
if [ "$secrets" -gt 0 ]; then
    {
        echo "[guard-risk-tier] BLOCKED: this change adds $secrets secret-shaped line(s) (risk.secretPatterns) [reason=secret-hold]"
        echo "  reasons: $reasons"
        echo "  Remove the credential from the branch and rotate it if it was real. Only a fake value in a"
        echo "  test fixture may move under a risk.secretAllowPaths glob -- never a real credential. Until"
        echo "  then a HUMAN decides this merge: leave the PR open and escalate to the owner. Do not route"
        echo "  around this block."
    } >&2
    _grt_emit "decision=block" "reason=secret-hold" "tier=$tier" "cap=$cap" || true
    exit 2
fi

if [ "$merge" != "human" ]; then
    _grt_emit "decision=allow" "tier=$tier" "cap=$cap" || true
    hook_advice_emit PreToolUse 2>/dev/null || true   # one JSON object: the CI notice, if any
    exit 0
fi

if [ "$gate" = "advisory" ]; then
    _grt_nr="$reasons"
    if [ "${#_grt_nr}" -gt 300 ]; then _grt_nr="${_grt_nr:0:300}..."; fi   # the notice text is capped
    hook_advice_add "[guard-risk-tier] notice: tier $tier is above the cap $cap ($_grt_nr) -- a human should merge this; not blocking (risk.gate=advisory)"
    _grt_emit "decision=advise" "tier=$tier" "cap=$cap" || true
    hook_advice_emit PreToolUse 2>/dev/null || true   # one JSON object: the notices joined
    exit 0
fi

{
    echo "[guard-risk-tier] BLOCKED: this change is tier $tier, above the auto-merge cap $cap. [reason=tier-cap]"
    echo "  reasons: $reasons"
    echo "  A HUMAN merges tier-$tier changes. Leave the PR open (it carries its receipt and"
    echo "  risk:$tier label), release nothing, and move on to the next card. The owner merges"
    echo "  on GitHub; ship-finish.sh then finalizes the card once verify-merged.sh sees MERGED."
    echo "  Do not route around this block (that is logged as friction). To change which"
    echo "  paths are tier-$tier or the cap, edit risk.* in .claude/maxine-agents.json -- itself an"
    echo "  H-tier path; the guard reads it from the default branch, so it applies once merged."
} >&2
_grt_emit "decision=block" "tier=$tier" "cap=$cap" || true
exit 2
