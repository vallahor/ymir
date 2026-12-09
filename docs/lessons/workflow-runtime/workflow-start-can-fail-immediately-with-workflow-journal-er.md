# workflow.start can fail immediately with workflow journal error: Busy under concurrent DB writes

- Created: 2026-12-07
- Updated: 2026-12-07
- Verified: not yet

## Symptom

workflow.start run yw_cf3ff18062ffd462 failed at turn 0 with (failed: workflow journal error: Busy) when started right after agent.orchestrator in the same script.

## Cause

SQLite busy contention on the workflow journal DB write without sufficient busy_timeout or transient Busy retry.

## Fix

Ensure workflow journal SQLite connections set busy_timeout and retry transient SQLITE_BUSY writes.
