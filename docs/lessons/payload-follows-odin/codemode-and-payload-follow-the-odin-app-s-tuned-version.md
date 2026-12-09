# Codemode and payload follow the Odin app's tuned version

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

User 2026-12-05: start{} scout enforcement was missing in Zig; the Odin payload and codemode came from hundreds of hours of fine tuning.

## Cause

The Zig port dropped or softened pieces of the Odin payload (system prompt, codemode description, guide hints, start contract, refusals).

## Fix

Use what the Odin app has (a0301b53d): restore its payload texts, guide hints, enforcement and start packet unless a recorded user decision says otherwise; differences are listed and closed, not kept as Zig choices.
