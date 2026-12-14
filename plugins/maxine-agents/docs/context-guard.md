# Main-session context guard

`hooks/context-guard.sh` keeps big reads out of the main session's context. A read that would put a
lot of text there, or a log, is refused before it runs, with a message saying what to do instead.
Subagents (Explore included) are never gated and never counted.

## Which calls are the main thread

A hook payload from inside a subagent carries a non-empty `agent_id`; a main-thread payload never
does. `hooks/agent-spawn-ledger.sh` keys on the same field. The guard exits on its first lines when
it sees one, before it sources anything.

## Rules

| Read | Result |
|---|---|
| ranged: `Read` with `limit`, `head -n`, `tail -n`, `sed -n 'a,bp'`, at most `rangeMaxLines` lines | always allowed; counts the bytes of those lines. A ranged `Read` satisfies the harness's read-before-edit rule, so editing still works |
| whole, path matches `logGlobs` | refused, at any size |
| whole, file over `readMaxKB` | refused |
| whole, the session total has reached `sessionBudgetKB` | refused (only ranged reads pass from then on) |
| anything else | allowed, counted |
| an image file, or a PDF read with `pages` | neither judged nor counted: offset and limit do not apply to them |

Modes (`contextGuard.mode`): `off` (silent), `advisory` (default: nothing refused; the text a refusal
would carry goes to the model as a note, and the Stop notice prints), `enforce` (refused: exit 2,
the reason on stderr). Turn it off with one line: `"contextGuard": {"mode": "off"}`. The rollout
presets (`adopt-apply.sh --intensity`) map observe to `off`, advisory to `advisory`, gate to `enforce`.

## Shell reads

The same rule for `cat`, `less`, `more` (whole file), `head`, `tail` (`-n N`, `-nN`, `-N`) and
`sed -n 'N,Mp'` with one plain path. The parser never runs or evaluates the text, and a command it
cannot follow is allowed. It does not see: pipes, redirects, `;` `&&` `||`, substitutions, globs, `~`,
a quoted path with a space, several files, other options (`tail -f`, `cat -n`, `head -c`), awk, grep,
perl, python, xargs, find, a leading `cd`, wrappers (env, sudo, time) and here-documents.

## The running total and the Stop notice

Bytes the main thread reads directly are kept per session in `<git-common-dir>/maxine-agents/context-guard/<session>`:
one appended line per read (counted when the read is allowed; a whole read counts the file size, a
ranged one its lines, measured over at most `lines x 4096` bytes, so a file of huge lines is never read
whole), summed when needed. An append is atomic, so Reads that run in parallel lose nothing. The level
the Stop notice last printed is `<session>.level`; files of sessions untouched for 7 days are removed. It
resets at SessionStart with source `compact` or `clear`.

At Stop the hook prints, once each time the total crosses another multiple of `adviceStepKB`, one plain
sentence with the volume read since the last compaction. It is a `systemMessage`: it is shown to the
owner, not added to the model's context, so it is worded for the owner. It never repeats at the same level.
A session id of `.`, `..` or one starting with a dot keeps no counter.

## Fail open

| Situation | Disposition |
|---|---|
| jq missing | nothing changes and nothing is logged, since nothing failed: payload and config reads use the awk parser (one read per key instead of one for the whole `contextGuard` object), and the guard keeps enforcing |
| payload that cannot be parsed, or a `Read` with no path | allowed, one line in `.claude/.context-guard.log` (never written through a symlink or to a non-regular file) |
| path not a readable regular file, or its size cannot be read | allowed, logged |
| no git dir or session id for the counter | the size rules still apply; nothing is counted |
| unknown `mode` value | treated as `advisory` |
| non-numeric or zero threshold | the default |

## Telemetry

Through `scripts/loop-telemetry.sh`: `read_denied` (`tool`, `reason` = size, log or budget, `kb`,
`mode`; written in advisory mode too, where the read went ahead) and `read_allowed_ranged` (`tool`,
`kb`). Reflect and the value-stream report can total main-thread read KB per session from them.
