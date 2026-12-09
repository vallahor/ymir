# Workers are ephemeral: they exist for their task and leave no rows behind

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

The project db kept 1619 runs (8 live); the sidebar showed old workers and cut the new ones.

## Cause

User 2026-12-04: 'os workers deveriam ser como as nets, efemeros. eles so deveriam aparecer pra fazer a task e desaparecer, nao ficar guardados no db.'

## Fix

A worker lives while it works. When it ends and its result reaches the parent (end notice delivered: answer, status, commits/branch), its run row, events, mail, session data and run folder are removed; the parent's transcript keeps the result. A worker whose branch is unmerged or whose worktree holds uncommitted work keeps only what cleanup needs until that is resolved. The UI shows only live workers. Old rows are removed by a maintenance action the user runs. Data removal gets an independent review lane.
