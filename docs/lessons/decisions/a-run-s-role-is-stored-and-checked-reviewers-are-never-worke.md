# A run's role is stored and checked: reviewers are never workers

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Every run row has agent=worker: supervisors started with agent=supervisor and reviews started with kind=review; the GUI shows worker · worker; supervisors act like workers.

## Cause

start paths drop the agent field or map kind=review to reviewer only with of=; no test reads back the stored role or the loaded role prompt.

## Fix

User 2026-12-06: focus and mitigate. kind=review always gives role reviewer; agent=supervisor (orchestrator) is stored on every start path and loads its role prompt; an explicit agent that conflicts with kind is refused; red-first tests read the run row and the system prompt role for each path. ORCH-FIX owns it.
