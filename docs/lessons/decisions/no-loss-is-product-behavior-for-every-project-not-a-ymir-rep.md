# No-loss is product behavior for every project, not a ymir-repo convention

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Requests, queue, decisions and lane state lost on folds; first fixes were planned as ymir-repo rules and files.

## Cause

Durability depended on the main session remembering rules and on this repo's .ymir/local/runs files, which other projects do not have.

## Fix

ymir is a code agent: the host keeps requests, decisions, queue, lane state, branch disposition, review verdicts, evidence and cost in each project's project.db, written automatically where possible. Acceptance tests run in a fresh temp project. Repo rules are secondary. (user 2026-12-06)
