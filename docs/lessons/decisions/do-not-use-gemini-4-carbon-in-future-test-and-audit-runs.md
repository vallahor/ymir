# Do not use gemini-4-carbon in future test and audit runs

- Created: 2026-12-17
- Updated: 2026-12-17
- Verified: not yet

## Symptom

gemini-4-carbon runs stall or stay paused and block multi-model test suites.

## Cause

User decided on 2026-12-17 to drop antigravity/gemini-4-carbon from future test and benchmark matrices.

## Fix

Exclude antigravity/gemini-4-carbon from all future cold-start audits, benchmarks, and multi-model test suites.
