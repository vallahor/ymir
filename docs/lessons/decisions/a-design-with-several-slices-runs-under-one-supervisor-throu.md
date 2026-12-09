# A design with several slices runs under one supervisor through workers, with review before escalation

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Main ran the KEEP slices as flat lanes by hand: start, wait, review on request, merge, m-check. No lane strategy ran and no reviewer ran before the lane reached main.

## Cause

Main kept supervision for itself instead of delegating it; the lane strategy (docs/nets/lane.md) has no review step, and no task kind picks it by default.

## Fix

Multi-slice work gets one supervisor run. Each slice is a worker whose kind picks the lane strategy with a review step (workers are nets; there are no nets outside workers, user 2026-12-06): worker done -> reviewer -> one rework -> re-review -> supervisor integrates a small batch with checks -> escalates to main. Main merges and gates only. (user 2026-12-06)
