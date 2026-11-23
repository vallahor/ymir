# What changes when the GUI draws a frame?

On Zig main `999edd1`, an idle app can skip a frame, and a timeline edit can reuse the
layout of unchanged rows. **Once a frame is due, the GUI clears the target and paints the
whole command list.** Neither a text cache hit nor a small PNG diff means the renderer
submitted only the changed pixels. This is a source baseline, not a timing result.

## Answer on the retained-target branch

For the `Cache` → `Caches` edit, **four of 120 tiles need fresh paint**. The app still runs,
Clay still solves the layout, and the painter still resolves the command stream. Neither the
sidebar card nor the Diff card intersects a dirty tile. The following are work counts, not FPS.

| Stage | Work avoided | Work that remains |
|---|---|---|
| App layout | The existing timeline cache keeps wrapped lines of unchanged rows. A settled idle app need not build a frame. | A due edit runs the app and Clay. Screen damage does not skip the sidebar's layout. |
| Text measurement | Clay can satisfy a previous measurement without a new renderer callback. | App measurements and Clay misses still walk font runs. A clean tile does not suppress them. |
| Paint | The edit replays 12 fills and 23 atlas images in the four dirty tiles. Unchanged tiles retain their pixels. | Resolve and compare the ordered, clipped primitives; clear and replay changed regions. Atlas hits save rasterization, not this traversal. |
| Submission | The SDL backend receives no tile repaint calls for the unchanged sidebar or Diff. A valid whole-pixel timeline scroll can copy previously painted pixels instead of painting them again. | Dirty regions still submit SDL calls. Copies are submissions too. These counts do not measure hardware draws, GPU time or bandwidth. |
| Presentation | During the corrected 60-second idle probe there was no new build or SDL present. | A due cached window frame copies the entire retained texture to the backbuffer and calls `SDL_RenderPresent`. An expose can copy and present without building. There is no partial-present claim. |

The full and cached SDL software outputs match at every compared byte. Their agreement establishes
paint correctness for those cases, not hardware execution. See the [work receipts](gui-window/README.md).

## Scene inventory at the baseline revision

| Tree | Evidence | Use |
|---|---|---|
| Main, `ui/gui/testdata/` | `app_fixture.json`; `app_1280x800_s{1,2}.png`, `gallery_1280x800_s{1,2}.png`, `app_frame_1400x900_s2.png`; `02-composer-typing.{json,png}`, `06-slash-menu.json` | App and gallery pixels, and specific UI states. `ui/gui/golden_test.zig` checks the stored screens; it does not measure repaint work. |
| Main, `ui/gui/testdata/headless/` | `gui_compose.txt`, `gui_resize.txt`, `diff_hscroll.txt`, `table_scroll.txt`, `tabs_scroll_reverse.txt` | Input and scroll scenarios, not incremental-vs-full raster oracles. |
| Worker, `70aa043:docs/parity/visual/` | `reference/{scene.txt,draw.txt,scene.png}`, `inputs/{snapshot.json,events.jsonl,changes.patch,slash.txt,highlights.json}`, scene drivers, `matched/` and `comparisons/` | Frozen 1400 × 900 logical scene, density 2 reference: user prompt, expanded tool work, rich reply, diff and open slash menu. Matched replays also have 1× records. Not in main. |
| Worker revisions | `63cc6d0:docs/parity/visual/matched/9ccb58b/` pins the timeline revision, inputs and driver. Corner checks: `ea49dcb` composer, `adb1c63` timeline, `216f5f4` diff/sidebar, `d0b2281` tabs. | Use `git show REV:PATH` for records at a specific revision. Do not treat worker pixels or assertions as results for main. |

For a repeatable **main** control, use the same revision and executable, fonts, theme and
settings, no host, and the same capture flags ([GUI capture flags](../gui.md)):

```
ymir --fixture ui/gui/testdata/app_fixture.json --size 1280x800 --scale 1 --capture app.png
```

Repeat at `--scale 2` as a separate control. Record logical size, density, font scale,
font files/fallback and renderer with each image. This specifies a static offscreen frame,
not a replay of the worker scene or a measurement of window present. For a changed-region
comparison, start from identical state, apply one input (e.g. type one character), and
compare the resulting frame with a full repaint of **that same state**. Count work separately
on the cold frame, unchanged warm frame, edit, scroll and resize. No paired incremental
renderer or stage-by-stage measurements are supplied on main.

At integrated main `8d37ebd`, `visual_test` (composer/slash) and `visual_regions`
(tabs, bubble, work, rich reply, sidebar, Diff) are present. The [region inventory](../parity/visual/regions/README.md)
lists the fixture, replay, checks and historical failures. Presence is not acceptance. The
retained-target differential ran composer/slash, tabs and Diff at the pinned scene; it did not
re-grade all seven regions against the reference. The same-scene hardware timeline and GPU
execution counters were not present in that oracle.

## Work by stage at the baseline revision (`999edd1`)

| Stage | Work on a due frame | What to count separately |
|---|---|---|
| App | `ui/gui/main.zig:602–638` runs the screen when dirty or scheduled. `ui/app/timeline_view.zig:334–380` consults the revision log, checks changed/new rows and updates line starts. Width or measure changes invalidate the wrap cache. This saves row layout, not the rest of the frame build. | Wakes vs frames built; rows checked vs laid out; visible rows emitted. |
| Clay and text measure | `ui/ymui/context.zig` (`begin`, `end`) starts and ends a Clay layout and converts its render commands. Clay retains text measurements across layouts; a measure-generation change resets that cache. The GUI updates the generation from font/scale state (`ui/gui/paint.zig:117–136`, `ui/gui/window.zig:247–263`). | Elements laid out, commands emitted, measure callbacks and cache resets. A hit does not skip layout. |
| Paint | `ui/gui/window.zig:274–281` clears the whole target; `ui/gui/paint.zig:154–170` dispatches the frame, applies clips and then draws the caret. Clips restrict coverage, not traversal. Glyph and mask atlas reuse saves rasterization, not drawing. | Commands visited, primitives emitted, atlas misses/resets and dirty upload area. Atlas damage is not screen damage. |
| Submission | `ui/gui/window.zig:512–593` translates fills, clips, atlas updates and tinted images to SDL calls. A logical text or round-rect command can submit many primitives. `paint.zig` flushes before overwriting atlas pixels on reset. | SDL fills, texture draws, update bytes and flushes; these are not GPU execution counts. |
| Present | `ui/gui/window.zig:282–287` presents the window, or flushes the software surface without a present. There is no damage rectangle in the window call. | Window presents vs offscreen flushes; distinguish present wait from CPU submission and GPU work. |

`ui/gui/frame_stats.zig:22–74` reports elapsed build-through-present and counts **frame
commands** by kind, plus atlas occupancy and resets. Its 120-frame summary cannot attribute
cost to the five stages or tell how many pixels were reused.

## G-R2: shapes, tiles and scroll

The Odin design calls for shapes, text roles, tiles and scroll blit, checked against
same-theme gallery shots (`c9aa4e633:docs/design/zig-port/15-gui.md`, §5). Odin paths
below refer to that separate repository revision.

* **Shape path.** Odin `docs/ui-clay.md:166–183`, `src/paint/{shapes.odin,gpu.odin,sdf.metal}`:
  a shape paint emits a bounded `.Shape` command. The GPU path uploads an 80-byte command
  and shades a quad; it supports per-corner radii, strokes, gradients, shadows and shape
  groups. Software fallback does not exercise the full shader language. On main Zig,
  `ui/gui/paint.zig:190–372` converts a logical radius to pixels (capped by half each
  side and 128 px), takes a disc or uniform-border ring from `ui/gui/font.zig:818–831`,
  draws mask quarters and fills straight bands. Square-bottom fills replace the lower
  quarters; unequal border widths use bands. Text uses role fonts and atlas images.
  A passing rounded-corner check is not evidence of an SDF pipeline or tile reuse.
* **Tile path.** Odin `src/paint/tiles.odin` hashes command values and text bytes in
  draw order over the clipped tiles they touch, including the antialias fringe.
  `src/paint/painter.odin:render` retains a target, bins commands for dirty tiles,
  merges adjacent dirty cells and replays intersecting commands in order. Resize drops
  old target pixels. Even a local repaint still needs command inspection and, for a
  window, a full-target copy and present. `paint_test.odin` checks first/stable frames,
  a local change, text bytes, clip, resize and a rounded edge crossing a tile boundary.
* **Scroll rules.** Odin `src/paint/scroll.odin:validate_hints, plan_region` accepts
  bounded, whole-pixel, non-overlapping regions with matching, balanced clips. It hashes
  content in content coordinates. An integer scroll can copy overlapping pixels if the
  old visible cell covers the new one, its hash matches and static ink at source or
  destination does not interfere (an opaque uniform underlay interior is safe). Repaint
  exposed, changed and obstructed cells. First frame, changed region, large jump or
  invalid hint cannot reuse that scroll overlap. `src/paint/scroll_test.odin` compares
  RGBA bytes at each offset against cache-off full repaint, including reverse motion,
  a sticky item, popup, nested clip and content edit; it also requires actual blits
  and rejects bad hints. A scroll-position assertion alone proves none of this.

Baseline `999edd1` has neither the retained target nor a scroll-blit equivalence check.
On the retained-target branch, the oracle checks both complete RGBA equality and nonzero work
reuse. A static gallery comparison can establish shape correctness, not the execution path.

### What the shape path implements

| Operation | Reference path | Zig path on this branch |
|---|---|---|
| Backgrounds, panels, separators | `src/gui/app_layout.odin:113–115` omits the title band when transparent. `src/ui/clay.odin:183–204` omits empty boxes and absent border edges. | Clay still lays out visible content. A square rectangle or border becomes fills; dirty tiles determine which fills reach SDL. Suppressing paint is not suppressing layout. |
| Caret and selection | `src/ui/text_area.odin:431–481` skips invisible selection bands; the caret paints after the text. | Selection and caret ink participate in damage. The old location must also be repaired. A focus change does not imply a free frame. |
| Rounded panel or stroke | `src/ui/clay.odin:174–204` can merge matching rectangle/border commands. `src/paint/painter.odin:720–783` has a rounded geometry path. | Straight bands plus quarter-disc or quarter-ring atlas masks. Reusing a mask saves rasterization and upload; replay can still submit each quarter. Not a single SDF command. |
| Shape effects and group opacity | The shape shader handles per-corner radii, gradients, shadows and groups; group opacity can require a separate target and composite (`src/paint/painter.odin:607–633`). | No corresponding general GPU shape pipeline. Ordinary alpha-blended fills and popup contents work, but the overlay markers do not implement reference group opacity. No equivalent shader result measured. |
| Text and icons | Warm shaped text/glyphs feed quads to a geometry submission per text command (`src/paint/text.odin:769–816`). | A warm atlas avoids rasterization, but visible glyph images can still require separate SDL calls. Geometry batching would change submission, not shape support. |

There is no GPU timing or identical-scene hardware draw measurement in this comparison. A
reference command count is not a count of physical draws on either implementation.

For measured baseline window counters and the cached composer edit, see the
[raw records and reproduction commands](gui-window/README.md).

## Next change: measure short runs before batching text

The [bounded measurement trial](gui-window/measure-trial-debug.txt) uses the production app
frame, not a static text gallery. It compares 64 exact-key slots against the direct font walk.
Three unchanged layouts still called the measurement API 39 times in total: the trial avoided
all 39 font walks (261 bytes). During three streaming edits it avoided 73 of 81 walks; it
measured 75 bytes instead of 483. A cache hit saves the walk, not the layout or the callback.

All ten cached-measurement frames matched uncached measurement in all 3,456,000 RGBA bytes
per frame. The scene had fallback text and icons. Scale and font-role changes invalidated
sizes. A separate atlas reset forced a 4,300,872-byte upload without changing measurement
generation. A size cache does not validate atlas coordinates or avoid that upload.

A warm frame had 40 text commands (26 icons) and 214 SDL texture calls across all paint,
not 214 hardware draws. The per-command geometry alternative groups glyph quads but must still
build them, honor clip and blend order, and flush before an atlas reset. It does not replace
the shape path above. **Keep the size cache experimental**: the work reduction warrants a
matched release timing run before enabling it. No release timing slot or GPU timing was used.
There is no evidence here to justify cross-widget batching or a multipage atlas.

For fixture coverage, failures and the remaining merge gate, see the
[fixture inventory](gui-window/fixture-gates.md).

## Reading a window trace

`--metrics` writes local, flushed records on stderr. It does not turn on continuous drawing.
Use `--size WxH` for the *requested logical* size. Record `metrics_target` for the **actual**
logical and drawable sizes and VSync interval; at 2× density request `960x540` to target
1920 × 1080 drawable pixels. A window manager may give another size.

* `metrics_wait` gives the requested wait, not a render. `metrics_wake` counts batches in which
  SDL actually returned at least one event. It records the scheduler's result separately. A
  timeout with zero SDL events is not an event wake. The wake's `present` count also includes
  an exposure that restored a cached window without a frame build. The watch's socket poll is not a build.
* `metrics_frame` is emitted after a successful build. `build` increments on entry to frame
  construction, `present` after `SDL_RenderPresent` returns success. This counts SDL API
  successes; it does not prove that the pixels reached the display. `reason` records the cause
  that won the frame check. Dirty app state takes precedence over an input or a scheduled deadline.
  `refresh` (if present) and `wake_at_ms` are requests made by the newly built frame.
* Durations are monotonic wall-clock nanoseconds on the GUI thread, **not GPU timings**.
  `frame` contains `app` (`screen.run`), `clay` (`Clay_EndLayout`), `paint` (clear and encode,
  including uploads/explicit flushes), `composite` (the full-target copy on a cached frame),
  and `present` (time inside `SDL_RenderPresent`, including any wait). These subzones do not overlap.
  Setup, command conversion and frame extras also take time. **Do not add `measure` to these**:
  the renderer's measure callbacks run inside their callers. Measurement counters exclude Clay cache hits.
  GPU work can run concurrently with all CPU zones. Present duration is not isolated VSync wait or scanout.
* `ymui_commands` and `cmd_*` count emitted commands. `sdl_*` counts successful painter API
  calls; `sdl_tint` counts the two mod calls separately. `sdl_upload_rgba_bytes` sums pitch
  times rows for successful `SDL_UpdateTexture` calls (including full uploads). Atlas misses
  include glyphs, icons and shape masks, even entries with no pixels. Misses and resets are
  lifetime totals; subtract successive values to get per-frame counts. A reset of the device
  requires a texture upload but is not an eviction of the CPU atlas.
* `metrics_summary` uses exact nearest-rank p50/p95 and max over the stated number of frames
  (at most 120). The final short window is emitted on normal exit. Per-frame `allocations`
  counts successful new allocations and moved remaps at the GUI's Zig allocator boundary
  during frame construction and drawing. Live and peak bytes are requested lengths since
  startup, not RSS; these exclude native fonts, SDL/driver, OS and process startup allocations.
  The trace writer and percentile sort run **outside** `frame`. Clocks and allocation accounting
  still add overhead when enabled.
* This SDL renderer API exposes neither GPU timestamps nor hardware draw counters. Both are
  `na`, not zero. SDL can batch a series of texture calls or flush them during an upload.
  No backend name or offscreen trace identifies the hardware draw count.
