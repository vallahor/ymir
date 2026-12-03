# GUI fixture gates: what actually ran

**Integrated main inspected:** `c10d713224aec5835cffa6b19cb8b8847b32d804`, commit time
2026-11-22 21:03:51 −03:00. **Render candidate:** `52a4427`, not that main tree. The shell
oracle receipts below ran on `6d23b4f`; main added the inventory docs. They are not a new
run on either tip. This inventory did not build, capture or change any fixture.

## Frozen visual scene (SDL software, not a window)

From the repo root with Zig 0.17.1, Debug, private HOME/state and `-j1`:

- `zig build visual_test -Dgui -j1` runs `docs/parity/visual/composer_test.zig`.
- `zig build visual_regions -Dgui -j1` runs `docs/parity/visual/region_test.zig`. On main
  this is six independent production app runs at 1400 × 900 logical, density 2, plus the
  reference tab mask control. To isolate one, add `-Dfilter='visual regions: NAME'` with
  `tabs`, `bubble`, `work`, `rich`, `sidebar` or `diff` (`tabs` also selects its control).
  Each test loads `scene.zig` and its pinned snapshot/highlights, expands work, focuses the
  prompt and types `/` before its region interactions. A capture with `visual_scene`, a
  golden, or `tab_paint_test` is not a substitute for either assertion target (see `build.zig`).

| Fixture | What it checks (`regions/*.zig` or `composer_test.zig`) | Passed / failed on `6d23b4f` |
|---|---|---:|
| Composer/slash | Card, editor and footer geometry, radii, three suggestions, selection, arrow wrap, insertion and focus | 50 / 0 |
| Tabs | Main/worker strip geometry, launcher and transitions, active/inactive/hover paint and corners | 74 / 0 |
| Bubble | Right-aligned user card, outline, hover time and Copy without moving the reply | 20 / 0 |
| Work | Header and nested rows, icon/text spacing, collapse removes rows, reopen restores layout | 33 / 0 |
| Rich reply | Heading, bullet, code fence, syntax spans, copy/wrap, file chip and ruled table | 65 / 0 |
| Sidebar | Project/session rows, selection surface, disclosure, fold and selected-session visibility | 36 / 17 |
| Diff | Expanded file rows, toolbar, patch layout, highlight spans, controls and input | 33 / 93 |

Source: `.ymir/local/runs/yw_ed1ba6d0ab6be7a9/shell4-6d23b4f/` (`visual_test.log`,
`visual_regions.log`, `candidate.names`, `dropped.names`). **311 passing assertion names, no
drops; not seven green fixtures.** The region runner passed 5/7 Zig tests (including the mask
control). Sidebar and Diff reached their totals and failed. `regions-fetch-failed.log` is not
an assertion result. There is no seven-fixture receipt on `52a4427` in this inventory.

### Do not carry results between pins

- `c5e3425` passed the earlier 39 composer checks (main's `docs/parity/visual/observations/`
  and `comparisons/c5e3425/`). At `8a059c6`, tabs/bubble/work/rich passed 11/17/30/53
  assertions, respectively (`comparisons/timeline-8a059c6/`). Neither suite had all today's
  checks. The [historical matrix](../../parity/visual/regions/README.md) lists each older
  candidate, its selected regions, blocked interactions and superseded sidebar/Diff receipts.
- `7722ed2` passed 111 Diff assertions in a filtered worker run; `4d09f6a` passed 34 and
  failed 14 sidebar checks ([rounding receipts](../../parity/visual/observations/rounding/README.md)).
  Neither verdict replaces the integrated result above.
- At `c6ce173`, frozen `ce8b674` composer/tabs/Diff checks agreed between full and cached
  modes: 41/41 complete frame pairs equal, but 23/27, 19/18 and 33/93 assertions passed/failed
  in each mode. Bubble, work, rich and sidebar were not regraded by that differential.
- The render candidate also has `visual_regions` filters `visual sizes: reference control`
  and `visual sizes: 1x` (1920 × 1080); integrated `c10d713` does not. On `a2690e8`,
  the control passed; tabs passed 76/76 at 2× and 2/2 at 1×; Diff passed 199/200 and 66/67.
  See `.ymir/local/runs/yw_ac11b15a6957adb6/optical/a2690e8-{tabs,diff,sizes-1x,sizes-control}.log`.
  These are not updated results for main or for the other four regions.

## Scroll receipts and remaining gate

`zig build gui_cache_test -Dgui -j1 --summary all` compares cached with forced-full RGBA,
not with the frozen reference. The [software receipt](scroll-warm-software.txt) at `f292a1c`
passed 29/29: both wheel sizes, all 31 mixed frames and zero copies for unrelated damage.
The warm wheel copied 45,128 of 73,392 dirty overlap pixels. The separate [native receipt](scroll-warm-window.txt)
at `a88718d` used `zig build gui_scroll_probe -Dgui -j1 -p OUTPUT`, then `ymir-server script
tools/gui_scroll_probe.lua /abs/OUTPUT/bin/gui-scroll-probe` on macOS (now `tools/gui_scroll_probe.zig`). At 1200 × 680, density 1,
200% font scale, one wheel advanced present 6 → 7 and changed 66,053/263,040 timeline pixels
in two captures of the visible window. It did not compare native output against full paint.
These Debug counts are not timings, GPU draws or scanout. Timing needs a separate quiet slot,
matched scene, scale, build mode, warm state, VSync and load; do not compare elapsed times here.

**Owners.** The submitting worker supplies focused tests and `zig build check -Dgui -j1` on
native macOS and with `-Dtarget=x86_64-linux-gnu` and `-Dtarget=x86_64-windows-gnu` (compile
checks only; shell receipts: `yw_a5f24e6154cd4c13/approved-goldens/{native,linux,windows}.log`
under `.ymir/local/runs/`). The merge supervisor `yw_ed1ba6d0ab6be7a9` owns verification on
the combined SHA: all fixture names/no drops, native and cross checks, `zig fmt --check
--exclude zig-pkg .`, `zig build test`, `zig build conformance` and `zig build doc_check`.
Main supplies the external state receipt for a changed writer and the quiet slot for three
smoke runs. On the shell integration, conformance was 170/170, doc check had zero failures,
smoke was 35/35 three times; the full suite had one LSP crash-test failure that passed only
on isolated retry (`shell4-6d23b4f/{test,lsp-retry,conf,doc,quiet-smoke-*}.log`). None of
those runs discharges the merge owner's gate on the next combined SHA.
