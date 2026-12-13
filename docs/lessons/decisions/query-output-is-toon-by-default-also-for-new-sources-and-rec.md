# query{} output is TOON by default, also for new sources and recovery

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Design C described a short text table for query{} results.

## Cause

Main forgot the current default.

## Fix

User 12-10: query{} returns TOON by default. New sources, call results, fallback rows, notes, via line, more/qid go into the TOON header or fields; no second free-text format. Tune TOON variants only.

## Where

- `.ymir/local/runs/night-1209/design.md`
