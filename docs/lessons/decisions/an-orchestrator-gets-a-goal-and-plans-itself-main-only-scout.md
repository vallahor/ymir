# An orchestrator gets a goal and plans itself; main only scouts and injects context

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Main wrote every slice, brief and order itself and gave orchestrators finished plans.

## Cause

Main kept planning instead of delegating it.

## Fix

User 2026-12-06: main gives an orchestrator a goal (objective, acceptance, limits) plus what main already knows: a good scout (cloned id) and injected facts. The orchestrator writes the plan (plan{}), splits slices, briefs and starts workers, reviews, integrates and escalates. Main does not pre-plan slices for it.
