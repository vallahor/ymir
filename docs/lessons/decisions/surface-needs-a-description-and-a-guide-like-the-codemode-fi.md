# SURFACE needs a description and a guide, like the codemode fine-tuning

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 12-06: it needs description + guide, the same as the codemode fine-tuning lessons.

## Cause

Codemode reached its results with both a tuned description and state-driven [ymir guide] lines; a description alone does not steer each next call.

## Fix

Every route call (workflow.*, agent.*, subagent.*) gets a tuned description (help, codemode description, role text) and guide lines in guide.zig/guide_phase.zig: trigger state, exact text, the next call with fields, a test that it fires and a test that it stays silent. Tuned one line at a time by bench, first-delivery pass first.
