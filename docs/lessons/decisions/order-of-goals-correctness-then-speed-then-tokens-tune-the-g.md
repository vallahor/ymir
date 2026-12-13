# Order of goals: correctness, then speed, then tokens; tune the guide with benches of real tasks

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

User 12-09 night: finish the current tasks, implement the unhobbling analysis, run many benches (real tasks measured before first), watch behavior, fine-tune.

## Cause

Tuning without measurement and limits hidden from the model cost runs tonight.

## Fix

Priority is correctness > speed > tokens. Info reads (ps, stat, ls, disk, git) move into query{} tables, composable across sources, and only stay if benches show models write correct queries. The steps/time signal to subagents comes back (it existed before). Guide and prompt text change one block at a time, each with a bench arm against the base.
