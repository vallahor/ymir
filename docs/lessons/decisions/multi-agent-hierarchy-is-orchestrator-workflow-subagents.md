# Multi-agent hierarchy is orchestrator -> workflow -> subagents

- Created: 2026-12-15
- Updated: 2026-12-15
- Verified: not yet

## Symptom

Main spawned raw loose subagent calls directly without workflows or an orchestrator, causing dropped reviews, model mismatches, and ad-hoc manual coordination.

## Cause

Delegation bypassed the orchestrator and durable workflow layers.

## Fix

Follow the hierarchy orchestrator -> workflow -> subagents: main delegates multi-step or multi-lane work to subagent.orchestrator{}, which drives durable workflows (workflow.run / workflow.start), which in turn manage subagents and independent reviews.

## Where

- `server/src/workflow/native.zig`
- `server/src/subagent/tools.zig`
