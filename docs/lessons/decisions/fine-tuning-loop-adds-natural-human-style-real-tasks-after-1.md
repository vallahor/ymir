# Fine-tuning loop adds natural human-style real tasks after 100% criteria pass

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Synthetic criteria checks and explicit API prompts miss how models actually behave on vague, real-world requests (over-writing scripts, under-using helpers, redundant reads, wrong discovery).

## Cause

Explicit task checklists tell models which tools to reach for; real user prompts state only the concept and goal, exposing true discovery, verbosity, and ergonomics flaws.

## Fix

- Loop: acceptance criteria -> fix -> criteria 100% -> natural human-style real tasks -> fix -> repeat several rounds -> run bench + peer bench targeting fewer peer calls and lower model time.
- When gains plateau on current tasks, expand to untested criteria and new real tasks; stay alert for new helper opportunities and measure each one.
- After stabilization, branch into two tracks: (1) profiling and internal optimization of codemode helpers, (2) fine-tuning model-facing result formats (citing model-text.md and Odin/Ymir result lessons).

## Where

- `docs/codemode-fine-tuning.md`
- `server/src/prompts/codemode.zig`
