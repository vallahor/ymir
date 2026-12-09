# Odin app on the Zig server proves third-party client compatibility only; the wire fingerprint may change

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Batch 4k: the pinned Odin app refused the Zig server after session/export changed the schema (wire e5fcb166026c vs 604a29dd2036).

## Cause

User 2026-11-29: the Odin GUI on the Zig server is only for compatibility with other GUI agents such as third-party wire clients; the user moves to the Zig GUI once it is good enough.

## Fix

Do not freeze the wire fingerprint for the pinned Odin app; schema changes follow the design (session/export in schema-v1.json). A client without the ymir fingerprint (third-party) must still connect and use the standard methods; that is the compatibility check.
