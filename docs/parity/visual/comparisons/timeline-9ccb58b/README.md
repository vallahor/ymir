# Timeline comparison: `9ccb58b35d15acfb938d7a280ce755082ac0c7b8`

Each pair shows the reference on the left and the **matched** frame on the right. Windows are the same half-open logical-point rectangles used for the four earlier pins, copied without interpolation from 2800 × 1800 frames at density 2. Only these four timeline regions are in scope.

| Region | x, y, w, h (pt) | Aligned pair | Geometry |
|---|---|---|---|
| Main tabs | 258, 30, 600, 36 | [Pair](tabs/9ccb58b/pair.png) | [Plot](tabs/9ccb58b/geometry.png) |
| User bubble | 258, 30, 600, 150 | [Pair](bubble/9ccb58b/pair.png) | [Plot](bubble/9ccb58b/geometry.png) |
| Expanded work | 258, 86, 600, 186 | [Pair](work/9ccb58b/pair.png) | [Plot](work/9ccb58b/geometry.png) |
| Rich reply | 258, 145, 600, 500 | [Pair](reply/9ccb58b/pair.png) | [Plot](reply/9ccb58b/geometry.png) |

Solid cyan outlines are individual entries from the pinned reference `85cf67b:docs/parity/visual/reference/draw.txt`; dashed orange outlines use this pin's matched trace. `NO BOUND` means no separate recorded command, not a zero-sized box. The [source ledger](9ccb58b.tsv) gives line numbers and verbatim commands. The work caption starts at (312, 196) pt on both sides. The table still starts higher in the candidate: the `Name` text starts at y = 518.75 pt, versus 534 pt in the reference. These are label bounds, not container or hitbox measurements.

## Capture identities

- **Matched** (`crop.png` in each pin directory): `1ee95dda:docs/parity/visual/matched/9ccb58b/{frame.png,trace.txt}`. The scene driver uses corrected `2ce024d:inputs/snapshot.json` (adaptive thinking, default scope; SHA-256 `4dfce8a25deca38bf21313fca11534ea1fb1466174bfffd1dab1cb4fede2c964`) and the known Odin highlights from `be7d909` (`inputs/highlights.json`, SHA-256 `d8dfd06f95355a854e7120c0d8f0ed694d6df9cdc3147c38e62f2a8129d90721`). Input paths are under `docs/parity/visual/`. Driver SHA-256: `c4389912b27e6e3457a915a2f77d53dc91e7da4b9c377de965826528770bc75b`. The matched capture receipt names `6afddeb1` for the highlight file. The fence trace records `main` as `code=function` and `"hello"` as `code=string`.
- **Original executable** (`replay.png` and `static.png`): `1a2cc090:docs/parity/visual/candidates/9ccb58b/`. Executable SHA-256: `9fbaae51c1a8a137edfbd79a7e35882eb6a7ce786714b238e92e9d343bb861b1`. Replay used historical `events.jsonl` (`944b32d849d418296d0dfbf0ba8e13f25596f3c72bd4302e760956a22422f2cb`) and `slash.txt` (`2037366cbb631b7c55774850b8cad8a23e5959ffdd2027ce75ed734b43b8bbd1`). Static used historical `snapshot.json` (`ada96e28d0cb16ccd53b4af51dc3d9136ca078fe916fdbc2551fd7a54d48aa8b`). Neither supplies the matched trace. Do not treat these or the earlier timeline crop as same-input before/after comparisons.

[anchors.json](anchors.json) pins the reference PNG and draw dump, both executable PNGs, the matched PNG and trace. [SHA256SUMS](SHA256SUMS) covers the 24 output PNGs and the source ledger. From this directory run `shasum -a 256 -c SHA256SUMS` to verify them.

To regenerate, use the [private serial helper command](../regions/README.md#regenerate) with `-- timeline` appended (or `-- timeline MATCHED_ROOT CANDIDATES_ROOT` for separate capture worktrees). This mode writes only under `timeline-9ccb58b/`; it does not update the earlier sets.
