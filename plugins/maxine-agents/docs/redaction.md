# Redaction: nothing about a private repository reaches a public one

LOOP148. The existence of a private repository stays secret, so any text about one is kept out
of every public repository by a deterministic check, not by an agent remembering to. The check
blocks and names what it found. It never rewrites text silently, with one exception: the receipt on
a pull request replaces what it finds instead of blocking.

## The pieces

| Piece | Role |
|---|---|
| `lib/redact.sh` | The one deny-list, its per-machine cache, the matcher (a small perl program) and the visibility lookup. Everything below uses it, so cleanup and enforcement cannot disagree. |
| `lib/redact-cmd.pl` | The guard's command reader: it lexes a Bash command the way bash does and lists the gh writes, commits and pushes in it. It never runs the command. |
| `hooks/guard-redact.sh` | PreToolUse on Bash. It checks gh writes, `git commit` and `git push`. |
| `hooks/sync-shared-memory.sh` | It scans the memory notes before committing into a repository whose origin is not private. |
| `scripts/redact.sh` | `--check [--target <slug>]`, `--apply`, `--list`, `--refresh`, for cleaning existing text. |
| `scripts/receipt.sh` | It replaces what the check finds in the reviewers' older faults and Notes before it posts them on a pull request, also with `redact.enabled` false. |
| `scripts/devloop-doctor.sh` | Its `-- redaction --` section WARNs when the list was never fetched, or when no card-id prefix is denied. |
| `scripts/release.sh` (repo-level) | Every gh write it makes (Origin comments, Release notes, the release PR) goes through `redact.sh --check --target <this repo>` first. |

Selftest: `tests/check-redact.sh`. It runs against a gh stub that refuses GraphQL, as cloud sessions do.

## The deny-list

- **Private repositories**, read over REST only, because cloud sessions refuse GraphQL:
  `gh api user/repos?visibility=private`, or `orgs/<o>/repos?type=private` for each
  `redact.owners` entry (a user owner falls back to the signed-in account's list, filtered to that
  owner). The guard asks for explicit pages of 100 (never `--paginate`), up to 50 pages. Each
  call is time-boxed at 20 s by `lib/bounded.sh`. The list is cached under `~/.claude/maxine-agents/redact/`
  and refreshed at most once a day; a failed attempt is retried after an hour. A failure keeps
  the last list, a partial failure only adds names, and an empty answer never empties a list we
  had.
- **Never fetched counts as unknown.** Until one full fetch succeeds, a write into a repository
  that is not private is blocked: "could not evaluate". On a machine where gh cannot list
  repositories, write `~/.claude/maxine-agents/redact-extras.txt`, even empty, to declare the list by hand.
- **Distinctive names only.** A repository name that holds `-`, `_`, `.` or a digit and has at
  least 4 characters is matched bare, in any case, and not inside a longer `[A-Za-z0-9_-]` word.
  That covers `name#12` references and path segments. Any other name, a common word such as
  `ReadMe`, is matched only as `owner/name` (and so in a URL), with the name in its exact case.
  So a private `ReadMe` never blocks a `README` mention. To match such a name bare, add it as a term.
- **Matched forms**: `owner/name` slugs, `owner/name#N`, GitHub URLs, bare distinctive names,
  card ids (`<prefix><digits>`, exact case), and absolute paths into private checkouts.
- **A shared prefix:** if a public consumer uses the same card prefix as a private repo (two
  repos both on `FIX`, say), the consumer's own card ids are blocked too; add `allow:FIX` to the
  extras file when that prefix is not private.
- **Card prefixes and terms reach a public consumer without being committed there.** For every
  registered repository (`~/.claude/maxine-agents/repos.list`) whose origin is private, the refresh
  reads its committed `.claude/maxine-agents.json` (`HEAD`) and denies its `cardPrefixes`,
  `redact.cardPrefixes` and `redact.terms` everywhere. So a session in a public consumer blocks a
  private repo's card ids with nothing written into the consumer. Doctor WARNs when no prefix is
  denied at all.
- **The session's own config**: `redact.terms` and `redact.cardPrefixes`. Use these only in a
  private repository. In a public one they would publish the names, and the push guard blocks that.
- **Per-machine extras**, `~/.claude/maxine-agents/redact-extras.txt`, one entry per line, `#` for comments:
  `term:<word>` (or a bare word), `prefix:<P>`, `path:<abs>`, `repo:<owner>/<name>` (a private
  repo the list cannot see) and `allow:<token>` (drops a token from every source).
- **Private checkout paths**: every registered private repository's checkout and its worktrees.

## Target visibility

`gh api repos/<slug> --jq .visibility` (`--hostname` for another host), time-boxed at 10 s.

- **Caching:** a public or private answer is cached for 24 h; unknown is cached for 10 minutes,
  so an unreachable gh does not cost every command another wait.
- **No answer:** when gh cannot answer, a stale public answer still stands, but a stale private
  answer becomes unknown: it is no longer proof.
- **Without a call:** a repository on the private list is private. `internal` counts as private,
  and so does a local path or `file://` remote.
- **Host:** only a `github.com/` host prefix is dropped when comparing with the list, so
  `other.host/o/r` is never the listed `o/r`.
- **Everything else is unknown, and unknown counts as public:** no gh, offline, an unknown
  repository, or a remote URL that names no GitHub repository. That is the fail-closed rule.

## Reading the command

`lib/redact-cmd.pl` reads the command the way bash does. It follows quotes, `$'...'`, escapes,
comments, heredocs, here-strings and redirections. It reads `$(...)`, backquotes, `<(...)`,
`sh -c` / `bash -c` strings, `eval` arguments and heredocs fed to a shell as the commands they
run. It finds gh and git by their command word, whatever the path prefix or quoting, and also
behind `env`, `command`, `exec`, `nohup`, `sudo`, `nice`, `stdbuf`, `timeout`, `time`, a keyword
or leading assignments.

- **gh**: every subcommand that is not a known read is judged as a write. That covers an alias
  (`issue new`), `label create`, `repo edit`, `release upload` and `gist create`. The reads are
  issue/pr list|view|status (and pr checks|diff|checkout), api GET, run/workflow views, auth status
  and the like. `-R`/`--repo` may sit before the group, between group and verb, or after it.
- **git**: the global options before the subcommand are read (`-C`, `-c`, `-P`, `--no-pager`, ...).
- **Directories**: the leading `cd x &&` chain is resolved by `hook_leading_cd_target` (not when
  `CDPATH` is set). Every directory a later `cd`, `pushd`, `-C` or `env -C` may reach is checked.
  What the hook sees on disk holds only until the command runs something this guard cannot vouch
  for, since any program (a script, `python3`, `ditto`, `make`) may create a directory or a repo:
  - **Vouched commands:** `cd`, `pushd`, assignments, `true`, `false`, `:`, `echo`, `printf`,
    `test`/`[`/`[[` and `exit`. Every command bash runs while it expands a word counts as a
    command that ran, wherever it sits: `$(...)`, a backquote, `<(...)`, and one nested inside
    `$((...))`, a `${...}` operand (`${x:-$(cmd)}`), an array index or an unquoted heredoc body.
  - **While only those have run:** an existing directory is itself, in a repo or not, since a git
    op outside a repo has nothing to send. A missing `cd` target is dropped: that `cd` fails and
    the shell stays where it was (`cd <missing> || exit 1` passes).
  - **Once anything else has run:** a missing directory, or an existing one outside a repo, makes
    the set unresolvable.
  - **`-C` and `env -C`:** a missing target is unresolvable always. An absolute `-C <existing
    repo>` resolves on its own, whatever came before.
  - **gh outside a repo:** a gh write from a directory outside any repo, with no `-R`/`GH_REPO`,
    has no default remote. Its target is unknown (`no-repository-here`), so private text in it
    blocks.
  - **When a cd moves the shell:** the start directory is dropped only by a `cd`/`pushd` to one
    literal existing path at true top level. That means not in a subshell, a pipeline, a
    `{ }` group, a function body, `if`/`while`/`until`/`for`/`case`/`select`, `coproc` or a
    wrapper such as `env`/`sudo`, and not behind `&&`/`||`. It also needs a command that defines
    no function or `trap` and has run no `source`, since those could `cd` again unseen.
  - **Traps:** a `trap` body runs later: DEBUG before every command, RETURN, ERR, a signal or EXIT.
    This guard cannot place it. A body that may change directory (`cd`, `pushd`, `popd`, `source`,
    `eval`, `exec`, a function), that names git or gh, or that has an expansion in command position
    makes the set unresolvable; a literal body is also read as code there. A harmless body
    (`trap 'rm -rf "$T"' EXIT`, `trap - DEBUG`) makes nothing unresolvable. But any `trap` still
    stops a later `cd` from moving the shell and turns variable tracking off.
  - **When a cd adds a directory:** any other `cd`, one whose target came from a variable, and
    every `-C` or `env -C` add the directory to the set, and every directory in it is judged.
  - **When the set becomes unresolvable:** `cd -`, `popd`, a bare `pushd`, `pushd +N`, a `cd` with
    more than one argument (after `--`), a `source`, a bare `cd` or `~` after `HOME` is assigned, and a relative
    `cd` while `CDPATH` is set (in the environment, the command or a prefix). This guard keeps no
    directory stack.
- **Variables**: a literal `NAME=value` (or `export`) that surely runs, by the same rule as `cd`,
  is substituted into `cd`/`pushd`/`-C` targets, `-R`, `GH_REPO`, push remotes and api endpoints.
  So `W=<dir>; git -C "$W" ...` and `S=o/r; gh api "repos/$S/..."` are judged on the real directory
  or repo. The variable becomes unknown when:
  - its value is not literal (`$(...)`, an unset name);
  - `NAME+=v` appends to an untracked name (to a tracked literal it appends);
  - it is an array (`NAME=(...)`, `NAME[i]=v`);
  - the assignment may not run, or runs in a subshell (`(W=x)`, `false && W=x`, `W=x | cat`);
  - `unset`, `read`, `for`, `select`, `getopts`, `printf -v`, `mapfile`, `readarray`, `wait -p`
    or `declare`/`local` without a value names it;
  - it carries an attribute (`readonly`, `declare -r/-i/-l/-u`) or appears in `${W:=...}`.

  Nothing is tracked at all when the command defines a function, sets a `trap`, uses a nameref,
  arithmetic (`((...))`, `let`) or a `source`, or `eval`s an expansion. A `cd` to an unknown
  variable makes the set unresolvable, and an api endpoint built from it is an unknown target.
  Write the slug literally into a private repo too.
- **The pre-filter** that skips the reader for commands that cannot touch gh or git is a superset
  of what bash runs. It looks for the word gh or git after removing quotes and backslashes (bash
  runs `g""h` and `g\it` as gh and git). It also sends on any `$'...'`/`$"..."`, and any expansion
  next to a gh or git verb word, because the command word may be built at run time.

It fails closed with "could not evaluate (<why>)", whatever the text, on anything that redirects
where git or gh writes:

- git `-c alias.*`, `remote.*`, `url.*`, `branch.*`, `push.*` or `include*`;
- `--git-dir`, `--work-tree` or `--namespace`;
- a redirecting variable: `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`,
  `GIT_NAMESPACE`, `GIT_COMMON_DIR`, `GIT_CONFIG*` (other `GIT_*`, such as `GIT_EDITOR`, are fine);
- a dynamic command word;
- an `sh -c` or `eval` string built from expansions;
- `sh`/`bash` reading commands from a pipe or redirect (`echo 'git push' | sh`);
- `env -S`, which splits a string into a command;
- commands nested more than four levels deep;
- a push refspec shaped like an option;
- an opaque runner (`xargs`, `parallel`, `watch`, `find -exec`/`-execdir`) running `git push`, an
  unknown git subcommand, a gh that is not a known read, or a shell string naming git or gh. The
  runner's input (`-a <file>`, a pipe, a redirect, `{}`) may name any target;
- a shell (`!`) git alias, an alias whose body is not one plain command (several commands, a
  redirect or an expansion), aliases nested more than eight deep, or a git subcommand that is not
  a builtin in a directory this guard cannot resolve.

`echo main | xargs git push origin` therefore blocks even in a private checkout: spell the push
out literally (`git push origin main`) and it is judged like any other.

A configured git alias is read in each directory it may run in, and `git <body> <args>` is judged
there, so `alias.ci = commit` is judged as a commit and `alias.ship = push <url> HEAD` as a push.
A subcommand that is neither a builtin nor an alias is an external `git-<sub>` (`git absorb`,
`git town ship`), which may push. It passes only by the soft rule below: every directory it may
run in has only private remotes, and the command names no other target.

One opaque case is softer: `find -exec git commit` (not `-ok`) or `watch git commit`, with no git option before
`commit`, no pipe or redirect into the runner, and not under `xargs`, `parallel` or `-execdir`. It
passes when the command names no other target (`-R`, `--repo`, `GH_REPO`, a `GIT_*` variable,
`repos/`, a URL, `pushurl`, `insteadOf`, `--git-dir`), and every directory it may run in has only
private remotes (or none). `git ls-files | xargs git add` and `find -exec git log` are local and
never judged.

When the target is not private it also fails closed on text it cannot read:

- `$(...)` or `$VAR` in a gh argument or a commit message;
- a pipe or `-` on stdin;
- a `--body-file`, `--input` or `field=@file` that does not exist, unless the same command writes
  it;
- `gh pr create --fill`;
- a binary file in a commit, a push or an upload.

## Enforcement points

- **gh writes**: the guard scans every argument (title, body, fields), heredoc bodies and
  here-strings, every file named by `--body-file`, `-F`, `--notes-file`, `--template`, `--input`,
  `field=@file` or a `< file` redirect, a `--input` file decoded as JSON (`\u` escapes included),
  and base64 `content` fields decoded. The target is `-R`/`--repo` or `GH_REPO` (a prefix, `env`,
  an earlier `export`, or the environment the hook runs in). For api it is the literal
  `repos/<o>/<r>` endpoint, whatever `GH_REPO` says (it fills only `{owner}`/`{repo}`): an endpoint built
  from a variable is unknown, and a `repos/` word anywhere else is not a target. Without one, the
  target is every GitHub remote of every directory in the set, and all of them must be private.
  The paths given to `cd`/`-C` and to file flags are not scanned as text, because they are not sent.
- **`git commit`**: the guard scans the `-m`/`--trailer` text, the `-F`/`-t` file and the staged
  diff: added lines (read by hunk counts, so a line that starts with `++` is still content) and
  every path, including an empty new file. Under `-a`/`-i`/`-o` or a pathspec it also scans
  `git diff HEAD`. The target is every remote. A local path or `file://` remote is not public, and
  a repository with no remote has nowhere to leak to, so it passes; the push is the backstop.
- **`git push`**: the guard scans the messages (records split by NUL, so a `diff --git` line in a
  message cannot end it), added lines and paths of every commit being pushed. That includes
  commits made outside the guard. "Already there" means reachable from a remote-tracking ref of a
  remote whose fetch URL is the same repository as the target. So a push by URL, `--repo`, or a
  `pushurl` that points elsewhere scans private history that origin already holds. The target is
  every push URL of the remote (`--repo` included), or the URL pushed to. Revisions are resolved
  to shas before `git log` sees them, so text can never become one of its options. A deletion
  sends nothing.
- **Memory sync**: see the decision below.
- **The receipt**: no hook sees the `gh pr comment` that `receipt.sh` runs, so it checks the reviewers'
  older faults and Notes itself, also with the guard off. It replaces instead of blocking: every hit
  becomes `[redacted]` and the home directory `~`. When it cannot check (no perl, a list never
  fetched, a failure, the time limit) it leaves the text out and says so. A private repository gets
  the private names as they are, but only while the private list is under a day old. An older list is
  fetched again first; when that fails, the text is checked as for a public repository. Unless the
  repository is known to be private, the items of the security pass are only counted. For every
  repository, a private key and whatever matches `risk.secretPatterns` become `[redacted]` too.
  The receipt also tells how many places a fix's search for the same fault found and how they are answered.
  The search expression, its paths and the reason of `--no-search` are shown only when the repository is known
  to be private: a name written as an expression (`pay\.vault`) passes the check for names. Elsewhere one line
  says that the search, or that a reason was given, stands in the stamp on the machine that wrote it. Where they are shown, the
  credential patterns also look at a copy of each of these lines without the syntax of an expression (`\X` read
  as `X`, a class of blanks as a blank, a quantifier behind a blank dropped); a match there turns
  what the line says into `[redacted]`.
- **Plugin pin** (LOOP151): a pin in `.claude/settings.json` names its marketplace, and
  `extraKnownMarketplaces` its repository. `devloop_redact_pin_verdict` allows one only when the
  marketplace is public or every remote of the repository is private; unknown counts as public for
  the repository and as not public for the marketplace, so an answer gh cannot give writes no pin.
  Every fetch and push URL of every remote is judged, and a local-path remote is unknown here (a
  mirror pushes on to wherever it points). Remotes are read through `git remote get-url --all` / `--push --all`,
  so `insteadOf` rewrites count. The marketplace leg never trusts a cached `public`: gh is asked
  each time, a cached `private` or `unknown` still answers, and no answer is cached as `unknown` for
  600 s, replacing a stale `public` instead of re-stamping it. So for up to ten minutes after a
  failed lookup the pin stays waived, even if the marketplace has just turned public or gh is back.
  `readiness-apply.sh` then writes no pin and no marketplace name or repository anywhere, and the
  readiness scanner reports C7 as `waived: private marketplace`. `devloop_redact_marketplace_repo`
  finds a marketplace's repository from `extraKnownMarketplaces` and `known_marketplaces.json`.
- **Release tool**: the release tool writes only to its own repository (LOOP147). Its text is
  checked against that repository's visibility, so release notes that quote card ids publish
  only from a private repository. The release PR's own fixed body names no card id.

## Decision: memory for a public repository is scanned and held, not banned

The card left two options open for `sync-shared-memory.sh`: block a note that names a private
identifier, or keep memory for public repositories out of the repository entirely. Shipped: scan
and hold. When origin is not private, every dirty note is scanned before `git add`. Paths are read
NUL-separated, so a name git would quote is still scanned, and a listed note that cannot be read
holds the sync. On a hit, nothing is committed or pushed. One stderr line per hit names the note,
the line and the token, and the log gets a `redact fail` line (which doctor surfaces). The sync
is held too while the private-repository list has never been fetched. The next Stop retries.

Why: a ban would also drop the clean lessons that make memory durable across machines, which is
the point of `memory.shared`. The scan is the same deterministic check the commit and push guards
apply. A repository that wants no memory in it at all leaves `memory.shared` off, which is the
default.

## Known limits (accepted)

- **The on-switch is per session repository.** A session in an unadopted repo, or one whose
  config sets `redact.enabled: false`, runs without the guard.
- **What matches:** card ids match in their exact case with digits right after the prefix, so
  `loop148` and `LOOP-148` pass. Lookalike characters (a Unicode hyphen) and URL-encoded slugs
  (`acme%2Fsecret-app`) are not normalised. A bare name is not matched inside a longer hyphenated
  or underscored word: `docs/secret-app-notes.md` passes and `docs/secret-app.md` is blocked. That
  keeps short names from matching inside unrelated words.
- **CDPATH from a shell profile:** the hook sees `CDPATH` only when it is in its own environment
  or in the command. A `CDPATH` set only in the Bash tool's profile is not seen.
- **A scratch repository made and used in one command** (`mkdir s && cd s && git init && git
  commit ...`) is unresolvable, since `s` does not exist when the command is read. Split it in two.
- **Shell functions from a profile:** a function defined outside the command (in the Bash tool's
  profile) that runs `cd` is not seen, so a literal `cd` before calling it still moves the shell.
- **Shell aliases** (`alias g=gh`) are not expanded. The Bash tool's shell does not expand aliases,
  and an alias defined on the same line does not apply to that line.
- **Changing accounts:** a successful list from a different signed-in account replaces the
  earlier names. A list is capped at 50 pages of 100.
- **Scripts:** only the command an agent types is read. A script it runs (`bash x.sh`) is not
  read, and a release or merge script carries its own gate.

## Knobs

| Key | Default | Meaning |
|---|---|---|
| `redact.enabled` | `false` | The guard and the memory scan are both off until a repository sets it to `true`. |
| `redact.owners` | `[]` | The accounts or organisations whose private repositories are listed. Empty means the signed-in account. |
| `redact.terms` | `[]` | Extra bare words (a space or comma inside one is kept). |
| `redact.cardPrefixes` | `[]` | Card-id prefixes. |

Test seams, not config keys: `MAXINE_AGENTS_REDACT_HOME` (the state directory), `MAXINE_AGENTS_REDACT_GH`
(the gh command) and `MAXINE_AGENTS_REDACT_TOOL` (the release tool's path to `redact.sh`).
`MAXINE_AGENTS_HOME_DIR` is a fourth seam: it moves the machine-wide folder (redaction state, `repos.list` and
the machine token) and is used only when it is an absolute path.
`tests/lib/hermetic-git.sh` pins all three and writes an empty extras file there, so no check reads
the operator's cache or reaches the real API.

A command over 1 KB must be judged within 20 seconds (`MAXINE_AGENTS_REDACT_SECONDS`, 1 to 19, shortens that and
never lengthens it) and is refused when it is not. Then put the long text in a file (`gh api -F body=@<file>`,
`--body-file <file>`, `git commit -F <file>`) or split a command that makes many gh writes, and run it again.
The receipt has the same limit and the same variable, once each for the credentials in its text, for fetching an old
private list again and for the private names; a check that takes longer leaves the text out.
`MAXINE_AGENTS_REDACT_INNER` is internal: the guard sets it for its own second run, and set from outside it removes the
time limit.
