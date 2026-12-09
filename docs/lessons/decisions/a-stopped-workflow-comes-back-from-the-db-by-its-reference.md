# A stopped workflow comes back from the db by its reference

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

After a shutdown, stopped work has to be rebuilt by hand from mail, branches and memory.

## Cause

The run tree, the workflow and its step states were not one durable record that the host can replay.

## Fix

User 2026-12-06: the run tree, the workflow script, its journal and every step state live in the db. After a shutdown or a crash, workflow.resume{ref=} (id or stable name) rebuilds the tree by deterministic replay of the journal and continues from the first step not done; done steps are not run again, so the cost is only the tokens of the steps that resume (subagents restart from their handoff packet). The host resumes live workflows at start. This is in W1, not later; name= is the stable reference.
