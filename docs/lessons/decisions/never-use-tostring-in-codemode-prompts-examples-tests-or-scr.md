# Never use tostring() in codemode prompts, examples, tests, or scripts

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Models and Lua test scripts still write tostring(...) wrappers (e.g. tools_test.zig L937-938, data_helpers.zig L1860), adding boilerplate and teaching models to rely on tostring.

## Cause

Although the Lua VM keeps tostring() for compatibility, showing or writing it in prompts, tests, or scripts encourages models to wrap values unnecessarily instead of returning tables or concatenating directly.

## Fix

- Rule (user decision 2026-12-16): never write tostring() in codemode prompts, examples, helper docs, Lua scripts, or new/edited Lua test snippets (except tests specifically verifying VM tostring compatibility).
- Return tables directly for TOON rendering, inspect fields directly, or use direct concatenation / structured assertions instead of tostring().

## Where

- `server/src/prompts/codemode.zig`
- `server/src/codemode/data_helpers.zig`
- `server/src/subagent/tools_test.zig`
