# Idle alarm to the parent is an approved difference

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

The reference has no idle notice or setting; a supervisor sat idle 50 min with 0 lanes and nobody was told.

## Cause

Waits blocked mail and no host alarm existed (analysis-1128/supervisor-stall.md).

## Fix

User 2026-11-28 approved: notice to the parent '<name> (<id>): idle <N> min, 0 running children' (kind notice, priority first); setting idle_alarm_min default 20, 0 = off; refusal '"idle_alarm_min": the value must be an integer from 0 to 4294967295'. Lane yw_b724b1c5 tip 293043c4.

## Where

- `.ymir/local/runs/yw_b724b1c5f68e39a2/handoff.md`
