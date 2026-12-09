# Caller scout IDs do not cross into a workflow session; WORKFLOW_GUIDE tips cut tree calls 16 -> 12

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Models calling workflow.run either failed on nested brackets/worktree/scout_skip or wasted a workflow run passing scout={{clone=ID}} from the caller's session, which failed with 'unknown or expired scout id'.

## Cause

Workflows run in their own session without access to the caller's scout cache, and WORKFLOW_GUIDE originally lacked practical tips and later suggested scout={{clone=ID}}.

## Fix

Add workflow tips in WORKFLOW_GUIDE and specify scout={{paths={...}}} (not clone) in server/src/codemode/help.zig (commits e15319ba0, beaa017ee). On w1-three-slices-workflow, top calls dropped 9 -> 7, tree calls 16 -> 12, wall time 106 s -> 81 s, and tree cost $0.462 -> $0.331 with 3/3 pass.

## Where

- `server/src/codemode/help.zig`
- `server/src/codemode/helpers_test.zig`
