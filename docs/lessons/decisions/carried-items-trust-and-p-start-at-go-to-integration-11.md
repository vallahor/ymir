# Carried items --trust and -p start_at go to integration-11

- Created: 2026-11-24
- Updated: 2026-11-24
- Verified: not yet

## Symptom

User 2026-11-24: chose option A for the two approved carried items that had no owner (--trust DIR process-only with --trust-save; ymir-server -p uses start_at).

## Cause

They are approved improvements over the reference (00-phases.md Carried items), not part of the measured bench scenario; a lane in integration-10 would delay the gate and compete for disk.

## Fix

Do them in integration-11 with one worker, started only after the bench has started; no builds while the bench-active marker exists.
