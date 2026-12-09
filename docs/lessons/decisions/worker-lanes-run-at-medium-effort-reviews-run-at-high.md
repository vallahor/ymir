# Worker lanes run at medium effort; reviews run at high

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

Worker lanes ran at high effort and were slow; the GUI does not show a worker's effort.

## Cause

The supervisor set effort=high on every code lane by habit.

## Fix

User 2026-12-05: code lanes use effort medium (faster); reviews and design use high. After start{}, call worker{id,model=...,effort='medium'} for a code lane (effort needs model). The GUI should show the effort next to the model of a worker (queued as EFFORT-UI).
