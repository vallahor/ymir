# Usage meter reads the Claude Code login, not CLAUDE_CODE_OAUTH_TOKEN

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

The claude-code usage read got HTTP 403 oauth_scope_insufficient (user:profile).

## Cause

CLAUDE_CODE_OAUTH_TOKEN in ~/.ymir/env is an inference token for the native Claude provider (claude setup-token); the usage endpoint needs user:profile. The reference reads that variable first (src/gui/app_usage.odin:121-127).

## Fix

User decision 2026-12-03: the usage read uses the normal Claude Code login (Keychain or ~/.claude/.credentials.json). CLAUDE_CODE_OAUTH_TOKEN is only for the native Claude provider's model calls. Approved difference from the reference.
