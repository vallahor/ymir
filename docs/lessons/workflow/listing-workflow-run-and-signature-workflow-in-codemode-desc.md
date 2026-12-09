# Listing workflow.run and signature('workflow') in codemode description TAIL cut turns, cache read, wall time and cost

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Top sessions spent 1-2 extra turns calling contract('workflow.run') and then signature('workflow.run') to discover workflow bindings because codemode description TAIL omitted workflow helpers.

## Cause

server/src/codemode/description.zig TAIL listed plan, subagent, and start but did not mention workflow.run/resume/patch or signature('workflow').

## Fix

Add one line naming workflow.run/resume/patch and signature('workflow') to TAIL in server/src/codemode/description.zig. Across 3 runs each: w1-three-slices wall dropped 83 s -> 71 s, tree calls 18 -> 15, cache read 216k -> 166k; w2-multi-verify top calls dropped 6 -> 5, wall 84 s -> 75 s, top cost $0.249 -> $0.146, tree cost $0.532 -> $0.442, both 3/3 pass.

## Where

- `server/src/codemode/description.zig`
