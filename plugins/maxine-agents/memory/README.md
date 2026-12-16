# Shipped loop-generic memory (tier b) — LOOP13

Versioned, read-only lessons (`loop_*.md` + the `MEMORY.md` index) that ship
IN the plugin, distinct from a consumer repo's own repo-tier memory
(`<repo>/.claude/memory/`, tier a) and from machine-local telemetry JSONLs
(tier c). Full contract: `docs/config-spec.md` "Tier-b memory".

- **Recall:** `hooks/emit-plugin-memory-index.sh` (SessionStart) prints
  `MEMORY.md`'s index into context every session, `${CLAUDE_PLUGIN_ROOT}`
  expanded to the real installed path — plus point-of-use references from
  inside skills that name a specific lesson relevant to that skill's task.
- **Write path:** plugin PRs only. A fix that ships from a promoted card
  carries its lesson (and a selftest) in the same PR; `reflect`'s tier
  routing can also produce a local `loop_candidate_*.md` in a consumer
  repo, promoted into a real `loop_*.md` here in a later batch sweep.
- **Budget:** `tests/check-plugin-memory-budget.sh` keeps the index at a
  glance-able size and every memory file within a hard line ceiling.
- **Dedup:** `scripts/check-memory-dedup.sh` is a consumer-facing script
  (not a hook) that fails when a consumer repo's own `.claude/memory/`
  contains a lesson whose `name:` collides with one already shipped here —
  `tests/check-plugin-memory-dedup.sh` is this repo's own fixture selftest
  of that script.

## Why the tier-a bridge stays alongside Claude Code auto-memory (LOOP108, #174)

Decision: **keep** the tier-a bridge (`memory.shared`, `setup-shared-memory.sh`,
`sync-shared-memory.sh`). Claude Code's auto-memory is not a competitor to it; it is the
store the bridge makes durable.

Primary source: <https://code.claude.com/docs/en/memory> (read 2026-11-08). Per that page,
auto-memory is notes Claude writes itself, kept in `~/.claude/projects/<project>/memory/`
(one directory per git repository, shared by its worktrees), with a `MEMORY.md` index whose
first 200 lines or 25KB load every session and topic files read on demand. It is **machine-local**:
"Files are not shared across machines or cloud environments." Nothing in it is committed, so
nothing is reviewed through a PR and no collaborator sees it.

| | Tier a (repo) | Tier b (plugin) | Tier c (telemetry) | Claude Code auto-memory |
|---|---|---|---|---|
| Stored | `<repo>/.claude/memory/` | `plugins/maxine-agents/memory/` | `<repo>/.claude/.*.jsonl` per checkout, gitignored | `~/.claude/projects/<project>/memory/` |
| Written by | agent or operator | plugin PRs only | hooks and scripts | Claude, on its own judgement |
| Committed / shared | yes, git; with `memory.shared` the Stop hook commits and pushes it, only when the main checkout is on a branch in `guards.protectedBranches` (default `main`) | yes, ships with the plugin | no | no, machine-local |
| Repo-scoped | yes | no, loop-generic | per checkout, machine-local | yes, per repo, across worktrees |
| Loads | when `memory.shared` is true, the harness auto-memory index at start (via the symlink), topic files on demand; otherwise the harness does not auto-load it | `SessionStart` hook prints the index; point-of-use citations in skills | read by scripts | `MEMORY.md` index at start, topic files on demand |
| Bridge | `setup-shared-memory.sh` symlinks the auto-memory directory to `.claude/memory/`; `sync-shared-memory.sh` commits and pushes it (protected branch only, as above) | none needed | none | this is the directory the symlink replaces |

Reasons to keep:

1. Cross-machine and collaborator durability is exactly what auto-memory lacks, and what the
   bridge adds by pointing the auto-memory directory at the git-tracked `.claude/memory/`.
   Dropping the bridge returns every consumer to per-machine memory.
2. The bridge feeds auto-memory rather than duplicating it, so the two never diverge: one
   directory, one index, loaded by the harness.
3. Tier b has no auto-memory equivalent (versioned, reviewed, shipped lessons), and tier c is
   telemetry, not memory.

With `memory.shared` false (the default) the bridge does nothing: auto-memory stays machine-local,
while maxine-agents still writes tier-a notes to the tracked `<repo>/.claude/memory/` (reflect,
harvest-feedback), which the harness does not auto-load.

The documented `autoMemoryDirectory` setting does not replace the symlink: the page says the value
must be an absolute path or start with `~/`, project-file use is subject to workspace trust, and
`permissions.blockReadsOutsideWorkingDirectories` blocks it, so it cannot name a repo-relative
committed location. A committed per-repo location still needs the bridge
(<https://code.claude.com/docs/en/memory>).

Costs that remain, and are already handled: the unreviewed-push trade-off (#197) and its doctor
WARN (how the bridge ships its commits stays a separate open card, #197), and the harness path derivation in `setup-shared-memory.sh`; the doctor checks the link at the derived path (it cannot detect a different harness key). If a
future Claude Code release shares auto-memory across machines by itself, or exposes a documented
repo-committed location that is loaded, revisit this: the bridge would then reduce to the
tier-a sync alone.
