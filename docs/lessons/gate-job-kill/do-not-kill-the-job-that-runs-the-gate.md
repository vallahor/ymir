# Do not kill the job that runs the gate

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

The gate on a48cb3e42 stopped after one minute and no summary came; an hour passed before anyone noticed.

## Cause

The merge-check job also started the gate as its last step; main killed that job by id after reading its check lines, and the gate died with it.

## Fix

Start the gate as its own background job with its own id (store gate_job), and kill a check job only after its END line, never while it hosts a gate.
