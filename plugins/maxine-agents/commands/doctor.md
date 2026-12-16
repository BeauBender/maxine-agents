---
description: Diagnose a repo's maxine-agents setup — verifies every config knob resolves, the gate entry point exists and runs, kanban labels are present, hooks are live, and the memory bridge is intact. Read-only; prints OK/WARN advisories. Use after /maxine-agents:init, after editing .claude/maxine-agents.json, or whenever the loop misbehaves.
---

You are running maxine-agents' doctor. The user invoked `/maxine-agents:doctor`.

Run the doctor engine and relay its findings:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/devloop-doctor.sh"
```

It runs a series of independent, best-effort checks (one broken check never hides
the rest) and prints one line per check:

- **OK** — the check passed.
- **WARN** — an advisory (e.g. durable memory was declined, or a PR gate that can
  never be satisfied because `gate.prRequires` demands a marker `gate.stampCommands`
  never writes) — not fatal, but worth surfacing.

## Steps

1. Run the command above from the repo root.
2. Summarize for the user: lead with anything that **WARN**ed and the concrete fix
   (usually a `.claude/maxine-agents.json` key to set), then confirm the rest is healthy.
   When the closing line says git is unavailable, give the user the fix and say the other checks did not run;
   do not say the rest is healthy; run the doctor again after git is installed.
3. If the script exits non-zero (a hard error, not a WARN), surface its stderr
   verbatim — do **not** report success.

## Prompt audit

The `-- prompt audit --` section is a pointer, not a probe (LOOP101): the prose a repo hands the model
(CLAUDE.md, `.claude/rules/`, skills) reads best as judgement statements with a reason, and ritual phrasing
or caps-lock rules cost tokens and turns. Relay the note as-is — run Claude Code's `/doctor prompt-audit`
for the repo's own prose.

## Notes

- Doctor is **read-only** — it never mutates config, the kanban, or git state.
- It is the same engine referenced by the config spec's knob table; a knob that
  doesn't resolve here is a real configuration gap, not a doctor bug.
