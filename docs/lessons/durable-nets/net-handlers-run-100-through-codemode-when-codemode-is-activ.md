# Net handlers run 100 % through codemode when codemode is active

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

The nets spec had its own bash/check/worker handlers beside codemode.

## Cause

The handler table was designed as a separate engine API.

## Fix

User 11-30: when codemode is active, each net transition is the codemode call itself on the one evaluator (tools.bash, check, tests, start, msg, ask_user, wait), same policy, sandbox and structured results. The net engine only orders calls and stores typed results; no second handler implementation.
