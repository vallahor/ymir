# Refuse a second concurrent raw subagent.code lane from main

- Created: 2026-12-15
- Updated: 2026-12-15
- Verified: not yet

## Symptom

Main spawns multiple raw subagent.code lanes in parallel instead of using orchestrator > workflow > subagents

## Cause

When main spawns concurrent raw subagent.code lanes directly, it bypasses durable workflows, independent review, and orchestrator supervision (lesson 411). The user explicitly decided (2026-12-15) that the host should refuse a second concurrent raw subagent.code lane from main rather than only warn.

## Fix

Refuse a second concurrent raw subagent.code start from main with an error giving the exact workflow.start or subagent.orchestrator replacement call (CORRECTNESS > SPEED > TOKENS).

## Where

- `docs/lessons/decisions/multi-agent-hierarchy-is-orchestrator-workflow-subagents.md`
- `server/src/runner/coordination.zig`
