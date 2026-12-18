# Harness advance fires tasks in time order and drivers release only their own keys

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

An animation test passed or failed by the size of the `advance` step, and a key held by one test leaked into the next input driver.

## Cause

`advance` jumped the clock to the end and fired every due task after one frame, so a timer due before an animation step was seen after it. The input driver released every key it saw as down, including keys that another driver pressed.

## Fix

`TestHarness.advance` now moves to each due time in order and draws a frame at each fire time. `InputDriver` keeps the set of keys it pressed and releases only those.
