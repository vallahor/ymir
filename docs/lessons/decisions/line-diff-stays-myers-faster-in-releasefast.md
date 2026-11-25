# Line diff stays Myers (faster in ReleaseFast)

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Histogram diff with line ids was proposed for readability.

## Cause

User: pick the fastest, the UI must not feel slow. ReleaseFast bench: histogram 1.2-1.5x slower on typical edits (2k/5 edits 0.04 vs 0.05 ms; 20k/200 edits 0.50 vs 0.70 ms); faster only on share-nothing; Myers+interning slower on 4 of 5.

## Fix

Myers stays on main (c791cdb). Histogram kept on branch ymir/yw_9114bfcadd91cf24 as a later readability option.
