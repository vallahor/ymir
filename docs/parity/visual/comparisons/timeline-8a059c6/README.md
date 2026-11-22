# Timeline regions: `8a059c6`

[Reference on the left / candidate on the right](reference-left.png) · [Measured assertions](assertions.tsv) · [Historical baseline](../../observations/regions/9ccb58b.txt)

Both sides show the expanded-work scene at 1400 × 900 pt, density 2. The candidate uses the production renderer, the Mocha theme and the known server highlight sidecar. The reference uses its frozen theme. The pair copies **x = [258, 858), y = [30, 645) pt** from each full frame without scaling, registration or masking. It shows the center strip, conversation and table. The right strip and the hover-only controls are tested but not in this crop.

| Region | Baseline `9ccb58b` pass / fail | Candidate pass / fail | Change in this scene |
|---|---:|---:|---|
| Tabs | 5 / 5 | 11 / 0 | Main is Small. The active tab width changed from 50.987 to 47.5 pt (reference: 48). The right plus moved from x = 947.160 to 1352. The center plus opens the view menu, so Escape dismissal can now be exercised. |
| User bubble | 6 / 11 | 17 / 0 | Width changed from 152.352 to 153.5 pt; the left edge is 678.5 pt. The outline is 1 pt and the radius is 10 pt. The Small time and Copy appear on hover without moving the next reply. Copy returns the message. |
| Work | 23 / 7 | 30 / 0 | The file badge moved from x = 348.867 to 353 pt. Read is at (312, 219.5), with a 21.5 pt line. Collapse removes the child rows and their space; reopening restores the same boxes. |
| Rich reply | 24 / 29 | 53 / 0 | The heading height changed from 21.5 to 27.5 pt. The code fence, formerly missing, is 548 × 118 pt at (284, 400.5). The table is 120 × 67 pt at (284, 528.5), with horizontal and vertical rules. The code colors, exact copied source, Wrap state and file-chip navigation pass. |

The counts are the checks actually exercised. They do not score the whole GUI. The baseline used the original receipt; it was not rescored. The candidate uses acceptance commit `bb6344e`, which checks each printed draw field to 0.5 pt. Raster edges and exact restoration keep their original comparisons. The independent [rounding audit](../../observations/rounding/README.md) explains the change.

## Capture identity

| Input or output | Revision or SHA-256 |
|---|---|
| Reference revision | `a0301b53d` |
| Reference full frame | `26a8eac3ccafa3d8442b3c3979ccbea673e20a7c5fc19b31c6ee9aef57d689a7` |
| Candidate production HEAD | `8a059c66bc78ad9d6c1299b035e88beaccc00711` |
| Candidate scene executable | `84b795092d08b9de4082279b16254a88b91d7d88110d4c0f322814fcdce238d0` |
| Candidate full frame, density 2 | `bc4b94bd914d988741f832d6df031481fece0b1f322362682f9d8b8c97897be0` |
| Candidate full frame, density 1 | `aa8c930b1edce7ed01db679299d50b2f03b9cb68e30aad16a50cf6167848bc16` |
| Reference-left pair | `71e2b7dfacdddc0fb0a32f5c3c82ea8c31c57bb3ec8e7cd3b02bbb3e70d2b007` |
| Input snapshot | `4dfce8a25deca38bf21313fca11534ea1fb1466174bfffd1dab1cb4fede2c964` |
| Highlight sidecar | `d8dfd06f95355a854e7120c0d8f0ed694d6df9cdc3147c38e62f2a8129d90721` |

## Reproduce and interpret

With Zig 0.17.1, a private HOME and state root, and two existing output directories, run `zig build visual_scene -Dgui -j1 -- OUT2 2`, then `zig-out/bin/visual-scene OUT1 1`. Run `zig build visual_regions -Dgui -j1` with a separate `-Dfilter='visual regions: NAME'` for `tabs`, `bubble`, `work` and `rich`.

Strict `ymir --diff` on the four existing timeline crop windows reports different RGB samples: tabs 86,400 of 86,400; bubble 360,000 of 360,000; work 446,027 of 446,400; reply 1,199,259 of 1,200,000. The windows overlap. Different theme grounds dominate these counts. They do not measure layout accuracy. The pair and the assertions are complementary evidence, not a claim of identical pixels.

The implementation references are the components, their placement and their tests at `a0301b53d`: the user card and footer in `src/gui/app_layout.odin` and `app_msg_actions.odin`; the work captions in `app_tools.odin`; the center strip in `app_tabs.odin`; and the fence, chip and grid in `app_markdown.odin`, with inline run placement in `src/ui/rich.odin`. Relevant test boundaries are in `app_layout_test.odin`, `app_msg_actions_test.odin`, `app_tools_test.odin`, `app_headless_tabs_test.odin` and `app_markdown_test.odin`. These are source references, not tests run against the reference executable.

Outside this capture, the user card does not implement the long-message expander or held-Alt display of all times. The pixel code block starts in wrapped mode; it does not yet initialize the per-block choice from the wrap-lines setting. The two short code strings fit in either state. The tab menu leaves unimplemented views disabled. Passing the scene does not remove these limits.

The results cover this input, the default font roles and these interactions on macOS. They do not establish glyph silhouettes, complex-script shaping, long localized messages, wide tables, long code or runtime behavior on other platforms. Linux and Windows were compile-checked only. The full project test, conformance and documentation gate belongs to main integration.
