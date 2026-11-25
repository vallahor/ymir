# Parity goal: harness input and output equal, entity communication works

- Created: 2026-11-24
- Updated: 2026-11-24
- Verified: not yet

## Symptom

What must be equal to the reference, and what may differ?

## Cause

User 2026-11-24: the harness texts are what worked in fine tuning.

## Fix

Harness input and output are equal to the reference: accepted arguments, results, error messages and every other model-visible text, byte for byte. Improvements inside the harness are welcome only when input and output stay equal. Communication between server entities (host, runner, workers, mail, plans, policy) must work correctly end to end. Internal differences that come from newer specs or references are allowed; record each one. Overall behavior is the same as the reference and must work as expected.
