# A failed parent never cancels its children; work is never lost

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Three supervisors failed on provider errors; each time all live children were cancelled 'parent ended' and resume did not restart the supervisor.

## Cause

actor.zig end() kills every live child of a run that ends in any state but done (1205-1213); resume of a failed run answers failed (net_wire.zig:187).

## Fix

User 2026-12-03: losing work must not happen. A parent that fails or dies keeps its children running; their end mail goes to the nearest live ancestor; only an explicit cancel cascades. A transient provider failure stays resumable. This landed with P3 (d8dccc132, 2026-12-06): main delegates multi-slice work to a supervisor again (lesson 228). Lanes are workers whose kind picks a lane strategy. Lane CL yw_af6faaf0b7a7cc1b.
