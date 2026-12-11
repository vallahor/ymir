# GUI window observations

These are Debug work counters, not speed comparisons. The baseline executables were built at
`ddd76a88ad400a0534cece95f67c942379dbcb41` with direct Zig 0.17.1 on arm64 macOS 26.6.2
(Apple M4). GUI SHA-256: `a57f2c3790b3caef5e7e7d5641be836314f30a527d5c763c87443dfba40f3d16`;
server: `842551f7af46e0a917c64d1049be5fae6c5ec294a3fe47ba94a5cc757a3785ae`.
The GUI uses the normal SDL window renderer with VSync interval 1. No GPU trace was taken.

Use a short private `TMPDIR`, a private `HOME`, `ZIG_LOCAL_CACHE_DIR` and install prefix; `ZIG`
stands for the absolute path to the Zig executable. Build with `"$ZIG" build -j1 --prefix "$OUT"`.
`SERVER="$OUT/bin/ymir-server"` and `GUI="$OUT/bin/ymir"` below must be absolute paths.
The idle check (`tools/gui_idle.zig`) runs on the server and app of the same build. It starts a
private host, state directory, socket and project. It requires macOS Accessibility permission to
resize its test process's window. It never activates a window. STDERR_FILE must be new and
outside any Git repository.

```
"$ZIG" build gui_idle -Dgui -- 5 "$TMPDIR/five-seconds.log"
"$ZIG" build gui_idle -Dgui -- 60 "$TMPDIR/minute.log"
"$GUI" --size 960x540 --frames 1 --metrics --fixture ui/gui/testdata/app_fixture.json
```

* [Five seconds](five-seconds.log) and [one minute](minute.log): once settled, no build and no
  present in 5.081 s and 60.080 s. Both stayed at 2. The resize produced frame and present 3,
  reason `input`, drawable `960x540` to `961x508`. The [minute receipt](minute.txt) measures the
  interval, not the event-wait duration. Load averages at start: 9.65 / 11.67 / 12.12; at end:
  11.30 / 11.72 / 12.10. This does not measure GPU power or the window server's activity.
* [Fixture startup](fixture-startup.log): one forced, cold fixture frame. Fixture SHA-256:
  `68d2d118d0f6e2062275a71b3a162685c5b199624add71d788a5877174a52243`. It emitted 105 ymui
  commands and 336 SDL atlas texture calls; 118 upload calls wrote 4,252,736 RGBA bytes.
  These are not 336 hardware draws. This run does not exercise a warm edit, scroll or stream.
* [Host pilot](host-pilot.log): the window manager constrained the `1920x1080` request to
  `1920x1018` logical and drawable. Frame 2 had zero atlas uploads but still made 192 atlas
  texture calls. It was a settling frame, not an idle-minute test.

## Cached composer edit

At `c6ce173`, `"$ZIG" build gui_cache_test -Dgui -j1` compared nine pairs of SDL software frames
(1280 × 360, density 1, font scale 98%, reduced motion, fixed clock). Each pair compared every
RGBA byte, not PNG sizes or a sample of pixels. After settling, a GUI text event changed `Cache`
to `Caches`. Four of 120 physical 64 × 64 tiles were dirty: `(4,3) (5,3) (4,4) (5,4)` (column,
row from the top left). **Zero** dirty tiles intersected the sidebar card and **zero** intersected
the Diff card. The edit replayed 12 fills and 23 atlas images plus **one separate composite**;
all 1,843,200 bytes matched direct full paint. The stable frame made no repaint calls, but still
composited once. The offscreen target had no window present.

The cache does not skip the app frame, Clay solve, measurement callbacks or traversal of paint
commands. It compares the ordered, clipped, physical fill and atlas-image inputs on each tile;
at the measured revision, a hash collision could hide damage. The review fix confirms exact
ordered primitive inputs before reusing pixels; an inconclusive comparison repaints the tile.
The renderer retains a texture independent of the window backbuffer.
A change to an atlas entry during reset can invalidate recorded coordinates: that frame uses
direct full paint. `--full-paint` selects the direct reference independently of the cache.
These pixels and CPU submissions do **not** establish a GPU execution time or hardware draw count.

### Recovery and idle checks

The early idle measurements above used a wake row without a present count. They cannot rule
out an expose-only present. At `ef77e73`, both the frame **and wake** records report the
cumulative successful SDL presents. The revised tool checks builds and presents independently.
The [5-second trace](wake-five.log) and [minute trace](wake-minute.log) stayed at 2 builds and
2 presents for 5.075 s and 60.070 s, respectively. A resize of each test PID alone produced
build 3 / present 3 with reason `input` and changed the drawable from 960 × 540 to 961 × 508.
Neither observation measures monitor scanout or GPU time.

The cache submits the SDL queue while its target is still active, before publishing new damage
history. The atlas keeps its dirty area until a checked flush and upload succeed. See
`cache_target_test.zig`, `damage.zig`, and the `retry atlas transfer` tests in `paint_test.zig`.

### Window pacing

The [native window receipt](pacing-window.txt) ran on `fa84bbb` with probe `63808ee`.
The private, nonfocusable window changed its label and requested another frame immediately.
The production gallery loop started 19 background frames with a minimum gap of 35 ms. It
stayed hidden for 248 ms, drained an expose, and built and presented **zero** hidden frames.
The first rebuild started 2 ms after the show request. The loop did not force a frame count.
`frame_delay` gates both the gallery and host app loops; the probe exercised the gallery loop,
not a host stream. Reproduce with `zig build gui_pacing_probe -Dgui -j1` (it runs `tools/gui_pacing_probe.zig`).

The frame gate does not create work: an idle background window still blocks. It delays an
already-due frame until at least 33 ms after the last present. A hidden or minimized window
waits for events instead of consuming its animation deadline. A host event can still wake it.
The separate decoration clock in `1bdafb9` samples a visible foreground decoration every 33 ms
and steps it more slowly in the background. The animation tests cover early input, focus
changes and reduced motion.

### Scroll reuse at `3999b4e`

Run `zig build gui_cache_test -Dgui -j1 --summary all` (Debug). The [raw counters](scroll-cases.txt)
accompany 27 passing tests. The two 512 × 384 frames in each case below had different pixels;
cache-on and forced-full output matched at every byte in each frame. `copies` includes the save
to a separate scratch target and the copies back to the retained target. Copied pixels count
only the destinations reused, not the scratch traffic or the final whole-target composite.

| Case | Pixels copied | Pixels repainted | SDL copy submissions |
|---|---:|---:|---:|
| 13 px upward | 98,304 | 98,304 | 9 |
| 13 px downward | 98,304 | 98,304 | 9 |
| One changed row | 73,728 | 122,880 | 7 |
| Stationary popup | 81,920 | 114,688 | 13 |
| Jump, or no matching scissor | 0 | 196,608 | 0 |

A separate 31-frame, 300 × 400 sequence crosses clips, overlays and reversals: 25 frames reused
pixels, and all 31 matched full paint. The actual app wheel fixture (not a synthetic hint)
moved the list by 29.5 logical points at 2×. Of 212,992 dirty physical pixels, it copied
14,528 and repainted 198,464, with four SDL copy submissions. The remaining window pixels were
already clean. These are software-renderer counters; they do not establish a GPU speedup.

**Why this first scroll copied so little.** The production viewport was `(568,160) 696×320`.
The 212,992 denominator counts 52 dirty screen tiles, not that viewport. Of those pixels,
50,432 lay outside it, 41,064 were in the exposed band, 41,432 lay on incompletely covered
cell edges, 65,536 lay in complete cells whose translated paint records differed, and
14,528 were copied. Of 181,656 geometric overlap pixels, 60,160 were already clean.
On the 65,536 rejected interior pixels, 3,706 actually differed from the shifted reference;
the small differences invalidated entire cells. The truncated bubble kept its border, changed
width, and showed a copy action. The “Scroll to end” button stayed fixed. Lower content moved
57 px (the reply went from `y=343` to `286`); the old 59 px hint counted the retained top
border as removed. A correct result from this test did **not** imply near-total scroll reuse.

### Clipped scroll cells at `ad109bd`

The same [software pixel oracle](scroll-clipped.txt) matched full paint in all 27 tests.
For a pure 13 px translation in either direction, the overlap is 445 × (264 − 13) = 111,695 px.
The renderer copied 109,915 px (98.4%). Four rows were in a cell whose new visible interval
extended past its old clip. The renderer repainted them instead of reading unavailable pixels.
The 31-frame sequence matched full paint on every frame; 26 frames copied some pixels.

On the 2× app wheel the corrected hint was 57 px. Of 183,048 overlap px, 60,160 were already
clean. The renderer copied 71,800 of the 122,888 dirty overlap px (58.4%; 39.2% of the whole
overlap). It repainted 141,192 px in dirty tiles, including the newly exposed band and parts of
tiles outside the viewport. A cell that intersects stationary ink at either endpoint cannot move.
This pass proves identical pixels, not a GPU speedup. It still walks the frame's paint commands.

### Warm wheel: same scene, two independent checks

The probes use `testdata/app_fixture.json`, 1200 × 680 drawable pixels, density 1, 200% font
scale and reduced motion. Both visit rows 0 and 1, return to row 0, then move to row 1. The
absolute drawn offset and text anchor both move 58 px in magnitude. The viewport stays at
`(52,160) 1096×240`. The cached and direct software frames matched in all **3,264,000 RGBA
bytes** at each position; the positions differ. The separate native probe delivered a wheel
event through its own window's SDL queue. Two captures of that window show **66,053 of
263,040** timeline pixels changed in RGB, excluding the title bar. The native captures prove
a visible change; the independent full-paint comparison proves byte equality on software.

| Stage | Work on this wheel step |
|---|---|
| App and layout | Both paths built the frame and ran Clay; both emitted 57 commands. |
| Text measurement | Both made 11 renderer measure calls for 58 bytes. No saving here. |
| Paint traversal | The cache visited the commands to record resolved fills and images. |
| Retained target | 51 of 209 tiles were dirty. Of 208,896 dirty px, 163,768 needed repaint. |
| SDL painter calls | Full: 42 fills, 132 images. Cached: 80 fills, 80 images, 2 explicit flushes. |
| Texture copies | One scratch save, 7 restores and one whole-target composite on cached paint. |
| Atlas and present | Both warm paths uploaded zero bytes. The real window presented once (6→7). |

Of **199,472 geometric overlap px**, 126,080 were already clean and needed no copy. The
renderer copied **45,128 of 73,392 dirty overlap px** (61.49%; 22.62% of all overlap).
The remaining 28,264 dirty overlap px needed repaint. Clean plus copied is 85.83% of the
overlap, not the copy ratio. Repaint also covers the exposed strip and dirty tile parts outside
the viewport. The scratch save reads the whole overlap; it is not free. Fewer repainted pixels
do not imply fewer fills, less layout, GPU time saved, or partial display presentation.

Reproduce the [software counters](scroll-warm-software.txt) with
`zig build gui_cache_test -Dgui -j1 --summary all` at `f292a1c` (29/29). The second wheel
size and all 31 mixed-sequence frames also match full paint. When only a tile outside a
uniform scrolling viewport changed, the renderer made **zero** scratch saves and restores.

For the [real-window counters and hashes](scroll-warm-window.txt), run `zig build gui_scroll_probe`
with `-Dgui -j1` on macOS; it runs `tools/gui_scroll_probe.zig` on the probe. The run used
`a88718d`, the same renderer and probe as `f292a1c`. An earlier run on an occluded window
returned identical captures and failed. The passing probe orders only its own window forward,
without activating it, pumps Cocoa, checks visibility, and captures only that window ID.
These counts describe submissions to SDL, not hardware draws or scanout.

### Region checks on the same production head

The frozen composer/slash, tabs and Diff oracles from `ce8b674` ran on `c6ce173`, once cached and
once forced full. Each assertion record (expectation, tolerance, measurement, verdict) matched.
`cmp` found **41/41** complete 2800 × 1800 RGBA pairs equal, not just equal sampled regions.

| Oracle | Passed in each mode | Failed in each mode | Equal frame pairs |
|---|---:|---:|---:|
| Composer/slash | 23 | 27 | 19/19 |
| Tabs | 19 | 18 | 9/9 |
| Diff | 33 | 93 | 13/13 |

All four oracle invocations returned exit 1 on reference assertions. The 138 failures in both
modes are not visual acceptance; the missing worker-tab target did not produce a corner
measurement. Logs, build stanza, assertion records, per-image `cmp` receipts and hashes are in
`.ymir/local/runs/yw_49052f02f5a81d44/regions/`. This observation predates the cache review fixes.
