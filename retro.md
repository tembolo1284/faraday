---
description: Review recent Claude Code sessions for this project and propose memory updates
argument-hint: [days back, default 7]
---

Run a retro on this project's Claude Code sessions.

Scope: the last $ARGUMENTS days by file mtime. If no number was given, use 7.

1. Locate transcripts at `~/.claude/projects/<encoded-cwd>/*.jsonl`, where the
   directory name is this project's absolute path with `/` replaced by `-`.
   List the files in scope with sizes first. If there are none, say so and stop.

2. Do not read whole transcripts into context. Use `jq`, `grep`, or a short
   throwaway script to extract only:
   - my corrections and repeated instructions ("no", "don't", "I said", "again", "stop")
   - tool calls that errored or were retried, and commands I rejected
   - hook firings, and whether your next action changed afterward
   - token usage per session, summed from the `usage` fields on assistant messages

3. Report in under 40 lines:
   - things I had to tell you more than once
   - recurring failures, with root cause
   - rules in CLAUDE.md that were ignored or never relevant
   - token totals per session, flagging outliers

4. Propose changes as a diff against CLAUDE.md or the auto memory directory.
   - One line per rule.
   - Only for patterns seen in 2 or more sessions.
   - Prefer editing or deleting an existing rule over adding a new one.
   Wait for my approval before writing anything.

5. Never copy secrets, credentials, customer data, or query results out of
   transcripts into the report or memory files. Record the lesson, not the data.
