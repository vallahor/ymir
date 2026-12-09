# Image scaling in the server uses zignal (MIT) for PNG decode, resize and encode

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Row harness:273 test_read_image_scaled: the reference scales PNGs above 1568 px (src/attach/shrink.odin:10-35: stb decode, sRGB resize, write_png, keep the original if not smaller). Zig has no codec in server/ (agent/read_image.zig:7).

## Cause

User offered zignal or zigimg (both MIT). zigimg has no resize. zignal 57099d2: no deps, Zig 0.17.1, PNG decode (palette, tRNS, 16-bit, Adam7, limits), encode and resize in one package. GUI keeps wuffs.

## Fix

Lane C3 adds zignal pinned at a commit (hash via a private ZIG_GLOBAL_CACHE_DIR, AGENTS.md), installs its LICENSE with the release, uses PNG decode limits, Mitchell with explicit b=c=1.0/3.0 (zignal's default writes 1 / 3, an integer division = 0). Reference test read_image_test.odin:72-99 first.

## Where

- `.ymir/local/runs/yw_de8e122bc5bc60b3/laneC.md`

## Superseded (2026-11-29)

The user asked to follow what the reference uses. Image scaling uses stb at the reference versions: see the lesson "Image scaling uses stb, the versions the reference builds with, vendored PNG-only".
