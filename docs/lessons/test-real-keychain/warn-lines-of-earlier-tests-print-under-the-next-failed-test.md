# Warn lines of earlier tests print under the next failed test

- Created: 2026-11-23
- Updated: 2026-11-23
- Verified: not yet

## Symptom

Gate log showed Claude login renewal warnings under a workers tools test failure; it looked like a real keychain read.

## Cause

zig test prints captured log lines with the next failure block; the lines came from the claude login tests, which used a fake secret reader and a fake script; no keychain read happened. Production runners still read the keychain when no CLAUDE_CONFIG_DIR is set.

## Fix

ymir/provider-auth d9cd6161: renew_run seam, refusals under builtin.is_test with counters, a test that proves no keychain read and no spawn. Spawned test hosts get the same refusal through the safe-root guard.

## Where

- `server/src/workers/tools_test.zig`
