# Nets and orchestration use typed enums and structured results, never string matching, and aim at fewer rounds and tokens

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

Orchestration today matches text (exit lines, 'passed', log greps) and the model reruns and rereads; stalled workers cost money (a wait past the 5 min prompt cache rewrites the whole context).

## Cause

User 2026-11-30: do not depend on strings; use enums; also spend fewer tokens and rounds and be faster.

## Fix

Handler results are typed records: outcome enum, exit code integer, check kind enum with pass/fail counts, branch/tip/dirty fields; guards compare fields, never text. Worker reports and gate steps return the same typed records. Measure rounds, tokens and stall time per lane before and after (N6).
