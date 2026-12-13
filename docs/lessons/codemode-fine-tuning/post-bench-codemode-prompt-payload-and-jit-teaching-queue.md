# Post-bench codemode prompt payload and JIT teaching queue

- Created: 2026-12-07
- Updated: 2026-12-13
- Verified: partial 2026-12-13 (JIT `signature()`/`contract()` discovery, per-session discovery dedup in `server/src/codemode/discovery.zig`, `Error:`/`Next step:` guidance, and `lean` prompt variant in `server/src/codemode/description.zig` landed on main; hard `<2048`-char default always-on description cap remains pending)

## Symptom

Long static tool descriptions and generic errors cause bad codemode calls and wasted retry turns.

## Cause

Dumping full API manuals upfront instead of compact always-on instructions plus JIT snippets and corrective errors.

## Fix

Post-BENCH-WF queue (bench-validated): 1) Cap always-on codemode description (<2048 chars, tested) with 1 canonical call path + 3-4 line Lua skeleton; 2) JIT discovery via signature()/contract()/MCP returning copy-paste Lua snippets + compact input types (<=500 chars with required fields); 3) Per-session boilerplate dedup on repeated discovery calls; 4) Error-as-prompt format (Error: ... / Next step: ...) for Lua syntax, identical loops, hop-vs-compute timeouts, and structured truncation asking for Lua projection.

## Where

- `server/src/codemode/codemode.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/discovery.zig`
- `server/src/codemode/capability_search.zig`
