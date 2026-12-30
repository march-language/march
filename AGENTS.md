# Agent guide

The instructions for this repository are in [`CLAUDE.md`](CLAUDE.md). Read it first: it covers
building, testing, the specs and changelog rules, and what CI enforces. It applies to every
coding agent, not only Claude.

The skills it lists are plain Markdown files, `.claude/skills/<name>/SKILL.md`. Open the one that
matches the task.

For a question about a whole March project (dead code, who reaches what, why a capability is
needed, what an upgrade breaks, which tests a change affects), ask `forge` before you read the
source: `.claude/skills/forge-ask/SKILL.md`.
