# Tab centers and Diff glyph sizes

[All 69 measurements, including passes](sizes-8d37ebd.tsv). Reference: `a0301b53d`.
Candidate: `8d37ebd`. The first pair is 1920 × 1080 pt at density 1. The second is the
original 1400 × 900 pt at density 2. **Both Diff panes are 540 pt wide.**
Coordinates and offsets are in points, ink extents in physical pixels. No image was resized.

## Findings

- At 1×, the center of Main's ink is **0.5 pt above** the strip midpoint in the reference
  and **0.5 pt below** it in Zig. At 2× it is on the midpoint in the reference and 1.25 pt below
  in Zig. A role and a line box do not specify a raster baseline.
- There is **no center Plus in the pinned reference**. The approved addition must align with the
  reference Main centerline. The candidate Plus is 2 pt above the strip midpoint at both scales.
  The positive control measures Main **and** the separate right Plus (−2 pt at both scales);
  it does not pass off that right button as a center launcher.
- Copy / Open at 1×: 12×12 / 10×12 px in the reference; 14×14 / 12×14 in Zig. At 2×:
  22×22 / 18×22 versus 30×30 / 24×30. These are ink, not the 20 pt reference hit areas.
- The six toolbar action glyphs use 14 pt boxes, not Zig's 16 pt. At 1× the reference Wrap
  ink sits 0.5 pt above the button center; the candidate's sits 1.5 pt below it.
- Branch labels really are **12 pt** and file names **14 pt** in both builds. At 1× the `main`
  branch ink even matches (25×9 px). At 2× `main.odin` is 122×21 versus 120×20 px. Smaller
  ink or a different baseline is not evidence that the candidate selected a larger font.
- The order in this fixture is **Changes ▾ feat → main ▾**. `feat` is a label. Only a pane
  at or below 320 pt substitutes localized `diff_vs` for the arrow. No narrow case is claimed.

The live scale was also measured, not inferred from the image file. The production window
reported density 1, UI scale 1 on the 1920 × 1080 main display. In a 1400 × 900 logical window,
readback before SDL present gave `feat` 22×9, `main` 25×9, `src/` 23×12, `main.odin` 61×10,
and `notes.txt` 55×9 px. The 1920 × 1080 offscreen scene at 1× agrees on all five. At the
requested 2× density, the default logical font sizes are still 12/14, or 24/28 physical px.
There is no hidden font-scale increase in these measurements. These are defaults in private
state, not an inspection of user settings. See `ui/gui/window.zig:173–185,217–233`,
`settings.zig:12–27`, and `paint.zig:428–437,460–463` at the candidate pin.

## What fixes each expectation

Paths below are relative to the pinned reference's `src/`. `draw` refers to the line in
`../reference/draw.txt` (2×); the 1× file is `../reference/1x/draw.txt`. The per-glyph raster
spec pairs each line number with its measured extent at that density. These are not estimates
from a screenshot of a scaled window.

| Subject | Source for expected layout, font or icon |
|---|---|
| Main | `gui/app_tabs.odin:25–31,194–201,284–298,312–319`; draw 8 at both scales. |
| Centerline | `paint/painter.odin:804–812`: capital-band or glyph center, not texture top. |
| Right Plus | `gui/app_panel.odin:116–120`, `gui/app_surfaces.odin:228–231`; draw 10. |
| Center Plus | Product addition F08/F10 (`docs/gui-parity.md`); use Main's measured center. |
| Changes, its chevron | `gui/app_panel.odin:164–168,348–350`; Ui, Small icon; pad 7/5, gap 4. |
| Head, separator, base | `gui/app_panel.odin:358–366,554`; Small, Icon_Sm, Small. |
| Base chevron | `gui/app_panel.odin:164–168,366`: the same compound picker, not a head menu. |
| Toolbar centers | `gui/app_panel.odin:312–327,150–158,552`; centered row, 24 pt squares. |
| Collapse | `gui/app_panel.odin:393–399`; draw 23 at 2× or 26 at 1×. |
| Stacked, Split | `gui/app_panel.odin:409–416`; 20 pt squares. Draw 24–25 or 27–28. |
| Wrap, Whitespace, Tree | `gui/app_panel.odin:419,425,438–441`; draw 26–28 or 29–31. |
| Icon size | `ymui/components.odin:43–47,190–192`, `paint/painter.odin:214–216`: 14 pt. |
| Both copy glyphs | `gui/app_diff.odin:872–875,889–899`: 20 pt button, centered Icon_Sm. |
| Both open glyphs | `gui/app_diff.odin:872–883`: next 20 pt button, Icon_Sm File, not badge. |
| Paths | `gui/app_diff.odin:869–875,1019–1026,1042–1045`: Ui, folder then name. |
| Face sizes | `paint/painter.odin:108,163–177,214–217`: Ui 14, Small 12, code 13 at 100%. |

For each icon compare its **own** drawn square, ink width and height, and ink-center displacement
from its resolved button. The two picker buttons include text, so their expected horizontal
offsets are **not zero**. The bare branch arrow has a slot but no button. Draw 18–31 resolves
the six resting toolbar glyphs, arrow and pickers. Refresh is spinning here: the 13 pt arc
(`gui/app_panel.odin:153–157,382–389`) is not a seventh static icon and has no glyph draw row.
The file buttons follow the rendered basename, not fixture index order (draw 37,45–46,52–53,
59–60). The left and right padding and gaps in those sources fix the target centers; `control`
records them separately from the measured ink. `find` uses the candidate commands and tags,
never reference coordinates, to locate its targets. A missing target fails its check.

**Raster rule.** Within the glyph's draw box, include pixels at or above the midpoint between
the brightest and darkest RGB sums. This avoids exact theme colors and excludes faint fringes.
Reject uniform or near-uniform crops. Use half-open pixel edges for the ink extent and midpoint.
For the two tab center checks scan the strip height, not the label line. `-font-pt` is the
renderer-selected pixel size for the run divided by density, not inferred from cap height.
Check the pinned box sizes and ink extents exactly; allow 0.5 pt on optical center offsets.
A one-pixel extent difference records a raster difference, not a diagnosis of its cause.
No existing threshold changed.

## Repeat

Use private HOME and state roots, Zig 0.17.1, and `zig build visual_regions -Dgui -j2` with
`-Dfilter='visual sizes: reference control'`, `-Dfilter='visual sizes: 1x'`,
`-Dfilter='visual regions: tabs'`, or `-Dfilter='visual regions: diff'`. This is a red-until-fixed
visual acceptance target, separate from `test` and `ui_test`. Both references pass all their
controls. A candidate that gets a font or separator right must pass that assertion.

| Region | 2× existing pass/fail | 2× new pass/fail | 1× new pass/fail |
|---|---:|---:|---:|
| Tabs | 74/0 | 0/2 | 0/2 |
| Diff | 33/93 | 31/36 | 34/33 |

For the 1× reference, follow `../reference/README.md` using its exact executable, fresh repo,
HOME and state. In a scratch copy of `scene.txt` change `density 2` to `density 1` and insert
`size 1920 1080` then `settle` just before `dump-color`. This preserves the existing script's
pointer and slash-menu preconditions. The final draw and PNG are both **after** the resize.
The layout preserves the saved Diff width (`gui/app_layout.odin:142–150`). Its left edge moves
from x=858 to 1378. The 1× candidate asserts that width before scoring. SHA-256 of replay inputs
and new outputs (the original 2× capture is unchanged):

```
525971cc0ac903cef7066c9dc769a110aa5aab5849474bf1f98b5c328b1c3005  1x script
53b289454e7741509ce98e36e947119e539acf4da73b8776ebaa5538af0ed308  reference executable
40129f3308da4310c8edb38c5464e0210c7f45fb29ca355d5b48c2e4a83d349f  1x scene.png
72c614a466d28f5f7c170a68e31031be45f4bb9c8fc4825f44d02b343180a5c0  1x draw.txt
```
