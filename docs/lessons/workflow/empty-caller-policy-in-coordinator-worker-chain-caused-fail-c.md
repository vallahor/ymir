# Empty caller policy in Coordinator.worker_chain caused fail-closed deny on all workflow subagents

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Every subagent started from a workflow failed immediately with 'Blocked by the worker policy: the policy does not parse, so it denies every action (worker : not JSON)', forcing the top session to fall back and edit all files serially (7 top calls on w1-three-slices).

## Cause

Coordinator.worker_chain passed coordinator.caller.policy (empty slice '') as non-null into Policy.load when the caller had no policy rules; Policy.load treated '' as invalid JSON and emitted fail-closed deny-all rules for the child.

## Fix

Pass null when coordinator.caller.policy.len == 0 in server/src/workers/tools.zig (commit 086c56ead). On w1-three-slices-workflow, subagents executed in parallel and top calls dropped 7 [6-7] -> 5 [4-6] with 3/3 first-delivery pass; w2-multi-verify-workflow passed 3/3.

## Where

- `server/src/workers/tools.zig`
- `server/src/workflow/workflow_test.zig`
