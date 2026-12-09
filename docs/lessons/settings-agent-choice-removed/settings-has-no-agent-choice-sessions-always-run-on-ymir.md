# Settings has no Agent choice; sessions always run on ymir

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Settings > General > Tool calls showed an Agent choice (ymir, Claude Code, Antigravity) from the early Odin development.

## Cause

The choice let a whole session run as claude -p or agy instead of ymir's own agent.

## Fix

User decision 2026-12-04: remove the Agent setting; new sessions always run on ymir. Backend model routes (claude-code/*, antigravity/*) stay as models inside ymir. Also: the Settings modal is too large (nearly the whole window, content column centered with wide empty margins); make it smaller and use its width better.
