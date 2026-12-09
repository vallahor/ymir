# Never use real usernames, personal handles, emails, or home paths in tests, fixtures, or code

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Unit tests in forge_github.zig used the user's real GitHub handle instead of synthetic placeholders.

## Cause

Model copied the local repo owner/path from environment context into test fixtures.

## Fix

Always use generic synthetic placeholders (e.g. acme/widget, octocat/demo, /tmp/project, alice, bob) in all tests, fixtures, comments, and docs. Never leak the user's handle, email, or home directory path into committed files.

## Where

- `server/src/subagent/forge_github.zig`
- `server/src/subagent/forge_ref.zig`
