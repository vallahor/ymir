# The codemode description carries every call; signature() is only a fallback

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

CPP proposed to drop the git{history=...} line from the description to match the reference bytes (81 B).

## Cause

User 2026-12-05: each signature() call costs at least 2 rounds and resends the whole context.

## Fix

Keep every call form the model needs in the payload description. signature()/contract() stay as tools, but the model must not need them for normal work. Byte parity with the reference never removes a needed line.
