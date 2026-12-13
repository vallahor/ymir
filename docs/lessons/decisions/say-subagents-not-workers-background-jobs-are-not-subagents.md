# Say subagents, not workers; background jobs are not subagents

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Main ended replies with 'Workers: N rodando' and counted background jobs (m-check, gate, builds) in it; the sidebar showed 1 subagent while the reply said 2.

## Cause

The old term 'workers' mixed subagent runs with shell jobs.

## Fix

User 2026-12-10: the term is subagents. End replies with 'Subagents: ...' listing only subagent runs (what the sidebar shows), and list background jobs (gate, m-check, builds) on a separate 'Jobs: ...' line.
