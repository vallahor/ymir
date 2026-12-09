# The provider payload of Zig is the same as the reference's

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

User, 2026-11-26: "implemente isso o mais rapido possivel. alem de garantir que o payload do ymir zig eh o mesmo que o ymir odin".

## Cause

Call-count parity comes from equal model input. Only the last request body of a bench run was compared; headers, earlier requests, tools mode all, folds, workers and other providers were never compared.

## Fix

Payload = every byte sent to the provider (HTTP headers, body fields and order, system, cache marks, tools, messages). The reference at a0301b53d wins here too. Approved: the grammar list line and the default tools mode only. A repeatable script tools/payload_parity.lua compares all requests of fixed scenarios on both binaries; it joins the gate. Finish the work list (A, B groups) first, no bench or analysis lanes meanwhile.
