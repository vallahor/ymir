# Never copy stale codemode API fixtures (old/new, offset/limit, tools.*) into new code or tests

- Created: 2026-12-13
- Updated: 2026-12-13
- Verified: not yet

## Symptom

New tests copied legacy edit old/new fixtures from neighboring lines in guide_test.zig, and runtime shell hints still suggested read{offset, limit}.

## Cause

Existing non-deprecation tests and shell_hints templates retained pre-unified codemode field shapes with no lint or parity check blocking them.

## Fix

Use canonical lines={a,b}/replace, line=N/before|after, and tail=N forms; enforce via contract parity 8 in contract_parity_test.zig and stale_codemode_api in tools/diff_lint.zig.

## Where

- `server/src/prompts/hints.zig`
- `server/src/codemode/contract_parity_test.zig`
- `tools/diff_lint.zig`
