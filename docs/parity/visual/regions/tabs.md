# Center tabs: frozen scene oracle

Use `region_test.zig` on 92cb75c, 817ede2, 975bd5f and 07cebf8, not a branch tip. Predictions below are not replay results. Coordinates are window-relative logical points at 1400 × 900, density 2. Reference paths are at `a0301b53d`; `draw.txt` is `../reference/draw.txt` in this audit. Contract: `docs/design/zig-port/15a-visual-parity.md` §2, lines 24, 30, 37.

| `tabs.` assertion | Independent expectation |
|---|---|
| `strip` | `src/gui/app_layout.odin:116–150,165–189`, `src/gui/app_tabs.odin:21–33,176–201`: center spans x=260..856, strip y=32..64. Exact edges. |
| `Main`, `Main-face`, `active-tab` | Draw row 8: Small Main, not the session title. Compare all four run fields within 0.5 pt (one physical pixel). Tab starts at strip left, 2 pt down, extends to card, 10 pt either side of the rounded 28 pt label; same tolerance on its edges. `app_tabs.odin:284–318`. |
| `active-surface`, `active-radius` | Same source lines: active tab uses panel fill, mapped to `surface`, with 6 pt upper radius. Compare the actual rectangle, not just its layout node. Exact. The uniform radius field cannot certify square bottom corners or the concave feet (`app_tabs.odin:466–480`); review these at the card seam in `../reference/scene.png`. |
| `plus-after-Main`, `plus-ink` | Approved change, **not** a reference glyph coordinate: `d064efb:docs/gui-parity.md:60,62` (F08/F10). Require the plus icon within the center strip, after the resolved Main edge and within one strip height (32 pt) of it. This is an adjacency bound, not a pixel target. Muted idle action ink follows the existing Plus at draw row 10. |
| `right-plus-not-launcher` | Draw rows 9–11,16: File_Diff and Diff identify the right strip. Its Plus at (1352,39,14,14) is a separate control, **not** evidence for the approved center addition. Compare within 0.5 pt; never click the right control as a fallback. Rows 7,12–15 are sidebar, not center actions either. |
| `click-opens-view-menu`, contingent `escape-closes-view-menu` | §2 line 30, F08/F10 above. After dismissing slash, click the actual center Plus. Require newly drawn Files **and** Plan choices in the center, then dismiss and require both gone. No click without the target, no dismissal credit without an opened menu. This distinguishes a passive glyph (see `817ede2:ui/app/tabs.zig:23–29`) from a launcher. No new session or synthetic model mutation. |

One Main tab cannot exercise multi-tab traversal, preview replacement, drag or split. The color check concerns semantic fill, not Odin RGB. Geometry does not verify raster fidelity. Use the full frames under `../candidates/<pin>/` for review; this check neither regenerates captures nor approves a crop.

## Step 2 results

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/92cb75c.txt) | 0 | 10 | 1 | 1 |
| [`817ede2`](../observations/regions/817ede2.txt) | 5 | 5 | 1 | 1 |
| [`975bd5f`](../observations/regions/975bd5f.txt) | 5 | 5 | 1 | 1 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 5 | 5 | 1 | 1 |
| [`9ccb58b`](../observations/regions/9ccb58b.txt) | 5 | 5 | 1 | 1 |

The center launcher did not open Files and Plan on any pin. Escape dismissal was therefore blocked. Do not count the right-pane Plus as a center control.
