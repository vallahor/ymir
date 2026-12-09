# SURFACE goals: lose nothing, manage better, host-side determinism, models think less

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 12-06 states the goal of the workflow + agent + subagent route.

## Cause

Branches, requests and data were lost by wrong deletes and forgotten steps; models had to remember which functions to run.

## Fix

G1 lose nothing: the route owns branch ledger, request/commitment rows and evidence-checked cleanup. G2 manage tasks, models, slots and disk through the route. G3 deterministic: handoffs, prefetch, checks, merge checks, reports and cleanup run host-side, not by model memory. G4 description + guide + typed results that name the next call, so models think less and answer right faster.
