# An orchestrator removes all its residue after accept and merge

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Ended lanes leave worktrees, caches, branches and worker rows behind; main cleans them by hand; the first rule named only Zig caches.

## Cause

No role owns cleanup after a merge, and cleanup was described per language.

## Fix

User 2026-12-06: for every project (any language, with or without git), after accept and merge into the target, the orchestrator removes what it created and its own. Product behavior, not a Zig rule. Safe: delete only what the engine recorded as created by the run (worktree or copy, temp folder, branch, run row), never by name pattern; build outputs (zig-out, target, node_modules, .venv) go with the worktree or copy. No git: the isolation is a recorded copy, merge is apply to the target. Evidence moves first; delete only after the target is confirmed.
