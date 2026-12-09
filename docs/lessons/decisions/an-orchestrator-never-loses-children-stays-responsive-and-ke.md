# An orchestrator never loses children, stays responsive and keeps mail low

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

KEEP supervisor cancelled reviews, merged lanes with no visible review, and sat in 600 s worker waits that do not wake on mail.

## Cause

The orchestrator role text is 4 lines and the engine lets an orchestrator block, cancel children with work and lose their records.

## Fix

User 2026-12-06: an orchestrator never loses a worker or reviewer (KEEP); answers messages instead of looping in waits (waits <= 60 s or wake on mail); coordinates the state of its slices; delegates evaluation so it is not blocked; keeps mail low: workers and reviewers are autonomous and message only at done or a real blocker. Engine fixes come from the ORCH audit.
