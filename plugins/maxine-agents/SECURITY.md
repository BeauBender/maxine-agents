# Security policy

## Reporting a vulnerability

Report it privately through GitHub private vulnerability reporting: open the repository's Security tab and choose
"Report a vulnerability". Please do not open a public issue for a vulnerability.

Include:

- the plugin version (`version` in `.claude-plugin/plugin.json`)
- your OS and shell
- the command or hook involved
- the output of the plugin's doctor command

## Supported versions

Only the latest release receives fixes.

## Scope

The hooks, the scripts they run, and the shell commands your `.claude/maxine-agents.json` configures.
The README says what runs and what is sent over the network.
