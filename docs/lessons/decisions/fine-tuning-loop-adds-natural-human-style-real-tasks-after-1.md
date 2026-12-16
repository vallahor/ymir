# Fine-tuning loop adds natural human-style real tasks after 100% criteria pass

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Synthetic criteria checks and explicit API prompts miss how models actually behave on vague, real-world requests (over-writing scripts, under-using helpers, redundant reads, wrong discovery).

## Cause

Explicit task checklists tell models which tools to reach for; real user prompts state only the concept and goal, exposing true discovery, verbosity, and ergonomics flaws.

## Fix

- Run the closed fine-tuning loop: acceptance criteria -> refactor/fix -> criteria 100% -> natural human-style real tasks (small feature, refactor, bugfix in throwaway worktrees) -> audit full transcripts + agent feedback -> fix flaws -> re-verify criteria.
- Write real-task prompts casually as a human would (goal and concept, minimal tool hints), then inspect what models wrote too much or too little in codemode.

## Where

- `docs/codemode-fine-tuning.md`
- `server/src/prompts/codemode.zig`
