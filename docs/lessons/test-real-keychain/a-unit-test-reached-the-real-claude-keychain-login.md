# A unit test reached the real Claude keychain login

- Created: 2026-11-23
- Updated: 2026-11-23
- Verified: not yet

## Symptom

Gate test log under env -i with a private HOME printed 'The Claude Code login expired: asking Claude Code to renew it' in a workers tools test.

## Cause

ClaudeLogin falls back to the macOS keychain item 'Claude Code-credentials', which is global and not isolated by HOME; the renew path spawns claude -p.

## Fix

Inject the keychain reader and the renew command; test builds refuse the real ones; a test counts that no keychain read or spawn happens.

## Where

- `server/src/workers/tools_test.zig`
