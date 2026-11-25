# Inline-code refusal: pre-run for literal held calls, dispatch for computed

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Reference refuses inline interpreter scripts only at dispatch; the Zig design question was when.

## Cause

07 section 9 defines what to refuse; 07 section 8 defines when.

## Fix

Zig refuses at pre-run when the bash call is literal and effects are held (no file written, command not started, one inline_code audit row). Computed arguments: refused at dispatch, no rollback claim. Dispatch refusal text byte-equal to the reference; the pre-run report keeps its own format. The reference dispatch-only behavior is an upstream finding, not a Zig parity failure.
