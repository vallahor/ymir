# Codemode output must equal the reference server byte for byte

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Zig codemode texts differ from the reference server in 39 of 108 parity cases.

## Cause

The model results come from fine-tuning on the reference harness: its exact output texts are what works.

## Fix

User decision 2026-11-22: match the reference server's live codemode output first (texts, errors, hints, guide, trace, helper fields, coordination texts). Improvements of our own come later, only with a fine-tuning measurement. Only environment noise (paths, ms, spill) is normalized. Open exception: the legacy `parallel` helper (earlier decision: unknown name).
