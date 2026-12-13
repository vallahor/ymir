# Post-bench queue: slim AGENTS.md to pointer index with doc_check cap and lean dev skills

- Created: 2026-12-07
- Updated: 2026-12-13
- Verified: partial 2026-12-13 (root `AGENTS.md` slimmed to 53 lines and `AGENTS_MD_MAX_LINES = 55` enforced in `tools/gate/doc_check.zig`; subfolder `AGENTS.md` pointers and additional dev skills remain pending)

## Symptom

Root AGENTS.md (113 lines) loads full build, review, worktree, and gate prose into every main, worker, and reviewer turn, wasting tokens and drifting from docs.

## Cause

Long operational rules live inline in AGENTS.md instead of linked docs/skills enforced by automated checks.

## Fix

- Slim root AGENTS.md to a compact pointer index (~30-45 lines: hard invariants + pointers to docs/testing.md, docs/architecture/primitives.zon, docs/gate.md, skills) and enforce a line cap in tools/gate/doc_check.zig.
- Add scoped subfolder AGENTS.md pointers where helpful (server/, ui/, tools/) instead of bloating root.
- Add lean dev skills: perf-bench (before/after ReleaseFast check), friction-log (durable papercut filing into commitments/lessons), and state-machine invariant check for concurrency/locks/replay.

## Where

- `AGENTS.md`
- `tools/gate/doc_check.zig`
- `docs/architecture/primitives.zon`
