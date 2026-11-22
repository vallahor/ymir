# GUI window observations

These are Debug work counters, not speed comparisons. The baseline executables were built at
`ddd76a88ad400a0534cece95f67c942379dbcb41` with direct Zig 0.17.1 on arm64 macOS 26.6.2
(Apple M4). GUI SHA-256: `a57f2c3790b3caef5e7e7d5641be836314f30a527d5c763c87443dfba40f3d16`;
server: `842551f7af46e0a917c64d1049be5fae6c5ec294a3fe47ba94a5cc757a3785ae`.
The GUI uses the normal SDL window renderer with VSync interval 1. No GPU trace was taken.

Use a short private `TMPDIR`, a private `HOME`, `ZIG_LOCAL_CACHE_DIR` and install prefix; `ZIG`
stands for the absolute path to the Zig executable. Build with `"$ZIG" build -j1 --prefix "$OUT"`.
`SERVER="$OUT/bin/ymir-server"` and `GUI="$OUT/bin/ymir"` below must be absolute paths.
The idle script starts a private host, state directory, socket and project. It requires macOS
Accessibility permission to resize its test process's window. It never activates a window.

```
"$SERVER" script tools/gui_idle.lua "$SERVER" "$GUI" 5 "$TMPDIR/five-seconds.log"
"$SERVER" script tools/gui_idle.lua "$SERVER" "$GUI" 60 "$TMPDIR/minute.log"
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
