# Image scaling uses stb, the versions the reference builds with, vendored PNG-only

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Row harness:273 read_image_scaled: the reference shrinks PNGs above 1568 px with stb (src/attach/shrink.odin:10-35) and keeps the original when the new PNG is not smaller, so the encoder decides a model-visible outcome.

## Cause

User 2026-11-29: follow what Odin uses unless zignal is much better. stb (public domain or MIT) is what the reference links: Odin vendor stb_image v2.32, stb_image_resize2 v2.50, stb_image_write v1.18. Same bytes: same PNG and keep-original choice. Supersedes zignal.

## Fix

Lane C3 copies the three headers from /Users/vallahor/projects/odin/lang/vendor/stb/src (record the Odin lang commit) into a server vendor folder with a comment on source and why; compile one C file with STBI_ONLY_PNG, no stdio; check dimensions with info_from_memory before decode; install the stb licence. build.zig.zon stb (GUI stb_truetype) stays as it is. Reference test read_image_test.odin:72-99 first.

## Where

- `docs/lessons/decisions/image-scaling-in-the-server-uses-zignal-mit-for-png-decode-r.md`
