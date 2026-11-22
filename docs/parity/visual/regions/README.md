# First-screen region checks

Step 2 extends the [composer and slash record](../README.md). It uses the same session, real Git patch, reference PNG, logical coordinates and approved differences. The first four pins are fixed at the start of this pass. A fifth pin adds the timeline owner's final spacing changes; it does not replace the initial timeline measurement. No result describes a moving branch tip.

| Role | Production SHA |
|---|---|
| Main | `92cb75c745d0314c46bce360676a2b0635ef3e50` |
| Timeline | `817ede208180961cadba5a44cfd9dd51ffa5e33a` |
| Diff | `975bd5fa261e37188ea1874c744cc95e3c1634ec` |
| Foundation | `07cebf8c2f47b2635cb24670e8715a0d4ca4f2b8` |
| Timeline, final (tabs, bubble, work, rich reply only) | `9ccb58b35d15acfb938d7a280ce755082ac0c7b8` |

`region_test.zig` in the parent directory runs one Zig test per region. Each test loads a fresh production app, expands the work header if drawn, clicks the editor, types `/`, and checks the focused open menu. Each region then measures this frame and runs its own input cases. Results are independent; a collapse, resize or focus change in one test cannot affect another. A reported `missing` box is not a zero-sized shape. Tagged draw commands and actual input outcomes serve different purposes. Neither establishes pixel-level approval of a complete region.

**Replay:** In a disposable source clone at a listed SHA, copy `region_test.zig`, `scene.zig`, `scene_highlights.zig`, `regions/*.zig`, `inputs/snapshot.json`, `inputs/highlights.json` and `inputs/highlights.sha256` from the same audit revision, preserving their paths. Record the hash of the sidecar used in the assertion receipt. Server span offsets address the original message or individual file patch, not a crop or a rendered line. Original executable captures and older matched frames do not establish which spans an assertion run consumed. Insert only the `var region_options = main_options;` through `dependOn(&b.addRunArtifact(region_tests).step);` stanza of the audit's `build.zig` immediately before `const main = b.createModule(main_options);`. Do not replace any production module. Use the pin's dependencies, direct Zig 0.17.1, private HOME/state/caches, native macOS arm64, Debug, `LC_ALL=C`, `TZ=UTC`, and one builder:

```
/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig build visual_regions -Dgui -Dfilter='visual regions:' -j1
```

`REG` records the region, assertion, expected value, tolerance, measured value and result. `TOTAL` ends each region and reports checked and failed counts. An expected red decision requires actual output, not just a failed process. Pass/fail applies to the named check, not the whole window. Read the region documents for the independent expectations and any limits on what the captured scene exercises.
