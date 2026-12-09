# Post-bench queue: audit tools.bash wrapper overuse in codemode and add missing native helpers

- Created: 2026-12-07
- Updated: 2026-12-07
- Verified: not yet

## Symptom

Models frequently wrap shell pipelines, loops, or file/git/stat queries inside tools.bash{command=...} inside codemode instead of composing native Lua helpers.

## Cause

Missing native helpers for common ops (e.g. stat/size/disk/mv/rm/git mutations/multi-file filters), plus description lacks concrete Lua composition idioms and bash-overuse nudges.

## Fix

- Mine recent transcripts/runs to rank the exact commands models pass to tools.bash{command=...} inside codemode.
- Add small, typed native Zig helpers for top recurring gaps (instead of shell wrappers) and keep bash strictly for builds, git commit/merge, and project scripts.
- Add soft hints/guide nudges when tools.bash runs commands already covered by native helpers (cat/grep/find/git read/jq/wc).
- Show 2-3 high-signal Lua composition recipes in JIT discovery/help and validate bash-call reduction + total time-to-correct via bench.

## Where

- `server/src/codemode/codemode.zig`
- `server/src/codemode/helpers.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/hint.zig`
