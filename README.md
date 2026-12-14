# maxine-agents

An Issues-backed kanban with git-ref claims, an orchestrator that routes work by model tier, a three-pass review panel and a gated merge, plus the agentic-readiness, agentic-proficiency and progress skills. The PR flow needs GitHub and an authenticated gh. Runs in Claude Code only, not in claude.ai or Cowork.

## Install

From the Anthropic plugin directory: once `maxine-agents` is added from the directory on claude.ai, it loads in Claude Code as `maxine-agents@synced`, with no marketplace to add ([plugins/maxine-agents/README.md](plugins/maxine-agents/README.md) says what it needs).

From the marketplace:

```
/plugin marketplace add BeauBender/maxine-agents
/plugin install maxine-agents@maxine-agents
```

Documentation: [plugins/maxine-agents/README.md](plugins/maxine-agents/README.md).
