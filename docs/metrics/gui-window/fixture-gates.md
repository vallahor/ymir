# GUI fixture gates: what actually ran

**Integrated main inspected:** `c10d713224aec5835cffa6b19cb8b8847b32d804`, commit time
2026-11-22 21:03:51 −03:00. **Render candidate:** `52a4427`, not that main tree. The shell
oracle receipts below ran on `6d23b4f`; main added the inventory docs. They are not a new
run on either tip. This inventory did not build, capture or change any fixture.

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
