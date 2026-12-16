# Filter Zig tests at runtime and keep check emit-free

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Changing -Dfilter recompiled and relinked test binaries (13+ s), and zig build check linked leaf binaries (11-22 s).

## Cause

Passing .filters to b.addTest bakes the filter into the compile hash; adding an artifact already passed to b.addRunArtifact into check forces binary emission.

## Fix

- Never pass .filters to b.addTest; filter at runtime over --listen=- in tools/test_impact.zig.
- Always attach a separate non-emitted b.addTest to check, never the runnable leaf_bin.
- Default -Dui is tui; use -Dfixtures=false or test_server_unit to skip rebuilding ymir-server and fake-* fixtures.

## Where

- `build.zig`
- `tools/test_impact.zig`
- `docs/testing.md`
