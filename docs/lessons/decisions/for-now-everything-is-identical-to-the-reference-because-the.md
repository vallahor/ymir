# For now everything is identical to the reference, because the reference is validated

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Main ruled payload rows 1 and 2 (HTTP header names, order, `connection`, `authorization`) as "transport, no lane" and asked the user. User, 2026-11-26: "por enquanto siga tudo identico ao ymir odin. pq ele ja foi validado que funciona".

## Cause

Main sorted differences into "matters to the model" and "does not matter" on its own. The reference is the only validated behavior; each difference is an unvalidated risk.

## Fix

Every observable behavior follows the reference at a0301b53d: harness, codemode, provider payload, HTTP transport, host wire methods, store, workers. Main never files a measured difference as "no lane"; it gets an owner. Where a design spec differs from the reference, the reference wins (no more STOP for the user). Kept: only the differences the user approved by name before this order; main lists them for the user and adds none. "Better" is the Zig implementation only.
