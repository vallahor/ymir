# Release CLI contract: --help on stdout, one --version line, ymir -p in the ymir binary, vallahor/ymir

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Four P11 choices were open: --help stream and exit, the extra sqlite_version line of --version, the entry point of `ymir -p`, the public OWNER/REPO.

## Cause

Reference: --help on stderr, exit 2; one --version line; its `ymir` binary runs -p. Zig: usage on stdout, exit 2, extra sqlite_version line; release.lua reserves `ymir` for the optional GUI.

## Fix

User 2026-11-29 'o que for melhor'; main chose: (1) explicit --help: usage on stdout, exit 0; usage error: stderr, exit 2; synopsis lists only callable commands. Approved difference. (2) --version: one line, as the reference. (3) The installed `ymir` binary owns -p, before any window, via ui/tui/oneshot.zig; a build without GUI still ships `ymir`. (4) Release repo vallahor/ymir; no GitHub mutation without the user.

## Where

- `server/src/main.zig`
- `tools/release.lua`
- `.ymir/local/runs/yw_11120386a2109bb8/p11-inventory.md`
