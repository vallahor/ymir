# Naming wait{ids={run}} in the workflow.run receipt raised first-delivery pass rate from 1/3 to 3/3

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Baseline w1-three-slices-workflow passed only 1/3 runs because top sessions exited or polled instead of waiting on the workflow run.

## Cause

The workflow.run receipt mentioned only worker{id=...} status/cancel, not wait{ids={run}}.

## Fix

Add 'wait{ids={"<run>"}}: wait;' to the workflow.run receipt in server/src/runner/coordination.zig (commit 3597afb02). w1-three-slices-workflow pass rate rose from 1/3 to 3/3.

## Where

- `server/src/runner/coordination.zig`
