# A gate hold deadlocks on a dead slot holder and on its own zb-slot builds

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

11-30 00:05-00:27: integrator gate, S3a and plugins lanes waited 22 min; slots 1 and 3 held by gate-hold, slot-2 by a dead pid, gate-hold.reserve present.

## Cause

A killed gate launch left slot-2 with a dead pid. gate-hold.sh did not free dead slots, and zb-slot.sh skips its stale check while the reserve file exists. The integrator also ran its own build through zb-slot.sh under its own hold.

## Fix

gate-hold.sh now frees a slot whose pid is dead. The gate runs build/test steps through zb-slot.sh without a hold, and holds only around the replay, running replay commands directly. Check for an idle worker: slot pids alive (kill -0), gate-hold.reserve age, cache-trim.log.
