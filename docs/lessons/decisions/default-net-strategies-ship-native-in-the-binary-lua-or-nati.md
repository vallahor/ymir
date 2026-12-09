# Default worker strategies ship native in the binary; Lua or native plugins override or add

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Lesson 173 left open how built-in worker strategies ship, given the AGENTS.md rule against embedded Lua.

## Cause

Nets carry Lua guard blocks; a built-in .md with Lua would be an embedded Lua prelude.

## Fix

User 2026-12-02: the strategies that work well are defaults in the binary, written as native Zig with net semantics. A Lua net (.md or db) or a native plugin overrides a default by name, and new strategies can be added. Goal: study what ran so far (supervisors, lanes, reviews, gates, stalls), improve it, and offer simple and complex orchestration from the same model. Extends lesson 173.
