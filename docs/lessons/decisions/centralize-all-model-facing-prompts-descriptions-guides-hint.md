# Centralize all model-facing prompts, descriptions, guides, hints, and receipts under server/src/prompts/

- Created: 2026-12-12
- Updated: 2026-12-12
- Verified: not yet

## Symptom

Model-facing text (system prompts, roles, fold prompt, codemode description/help, guide notes, hints, coordination receipts) is scattered across ~20 large runtime files in 5 folders, slowing prompt tuning and refactors.

## Cause

Prose grew inline inside runtime modules (agent/prompt.zig, agent/guide*.zig, codemode/description.zig, codemode/help.zig, codemode/hint.zig, harness/*hint*.zig, runner/coordination.zig, subagent/*.zig).

## Fix

User decision 2026-12-12: centralize all model-facing prose into a pure-data package server/src/prompts/ (system.zig + roles/*.txt, codemode.zig, guides.zig, hints.zig, coordination.zig) with enum-indexed lookups and zero runtime logic. Migrate incrementally while keeping rendered model-visible bytes and goldens identical on extraction commits.

## Where

- `server/src/agent/prompt.zig`
- `server/src/agent/guide.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/help.zig`
- `server/src/codemode/hint.zig`
- `docs/architecture/model-text.md`
