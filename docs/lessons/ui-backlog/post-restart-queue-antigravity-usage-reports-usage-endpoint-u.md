# Post-restart queue: Antigravity usage reports Usage endpoint unreachable while terminal works

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

GUI status popover displays 'Antigravity usage / Usage endpoint unreachable' ('Usage offline') even though the Antigravity usage endpoint works when queried from the terminal.

## Cause

Pending investigation after restart: check how Ymir queries the Antigravity usage endpoint (auth/socket/port/URL/env/timeout or stale host binary) versus the working terminal call.

## Fix

Compare Ymir's Antigravity provider usage fetch path against the working terminal command, fix endpoint discovery/auth/request handling, and add a regression test.

## Where

- `server/src/backend/usage.zig`
- `ui/app/ProviderUsage.zig`
- `ui/app/layouts/overlays/popup_test.zig`
