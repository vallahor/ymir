# Model-visible text may change to do better; it no longer has to match the old payload

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

Lanes kept the default description and results byte-identical to the older payload and pushed improvements behind prompt_variant switches.

## Cause

The old rule protected parity with the reference server; the port is done.

## Fix

User decision 2026-12-05: the goal is to do better, not to stay 100% as before. A model-visible text change may change the default payload. It still needs user approval with the old and the new text, and the same commit updates its tests.

## Where

- `server/src/codemode/description.zig`

User addition 2026-12-05: keep a change only if it brings better results. Measure it (bench v4: calls, cost, time); if the results are worse, go back to the old text.
