# Provider stream idle timeout is an approved difference

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

A worker runner held a CLOSED provider socket for about 50 min with no new turn (integrator yw_2b681b19, 2026-11-28).

## Cause

Only first-byte (90 s) and total (900 s) limits exist, as in the reference; a stream that stops mid-answer waits for the total.

## Fix

User 2026-11-28 ('pode fazer o que for melhor'): add a mid-stream idle limit (no bytes for 120 s after the head) that cuts the socket and retries like a timeout. Main coordinates the remaining ledger lanes directly (no new supervisor).

## Where

- `server/src/providers/transport.zig`
