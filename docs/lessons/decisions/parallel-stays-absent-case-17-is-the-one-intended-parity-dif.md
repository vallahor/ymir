# parallel stays absent; case 17 is the one intended parity difference

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Reference has lib_parallel only for golden case 17.

## Cause

The reference itself treats parallel as removed (its HELP says parallel is gone); rule B5 in 03-codemode-harness.md section 2.12.

## Fix

User decision 2026-11-22: option A. A call to parallel gives the normal unknown-name result: `[string "codemode"]:N: attempt to call a nil value (global 'parallel')` then the PRE_CHECK_NOTE 'no code ran: the check before the run found it'. No special helper-list hint. signature("parallel") gives the normal unknown-name result. Parity target: 107/108.
