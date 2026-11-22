# First-screen region checks

[Tab centers and Diff glyph sizes at 1× and 2×](sizes.md)

## Current GUI method

1. At reference commit `a0301b53d`, read the component, the code that places it, and its tests. Cite those paths when defining the region checks. Use captures to verify the result, not to infer the layout rules.
2. Use the same frozen scene in the reference app and the Zig app. On the working branch, run only the affected region oracle on your own `HEAD`. Do not run a revision matrix.
3. Make the acceptance decision on the **merged Zig app**. Capture the scene and measure the component in its actual layout against the reference. A branch result or a gallery widget alone does not establish acceptance.

## Radius audit: own-branch result

The [tabs](tabs.md) check now reads the final 2× surface for both Main and a running worker. The positive control passed on the pinned Odin PNG. The other radius checks are in [bubble](bubble.md), [work](work.md), [rich](rich.md), [sidebar](sidebar.md), [Diff](diff.md) and the [composer oracle](../oracle.md).

With the oracle changes applied to `63cc6d0`, the filtered `visual_regions` and `visual_test` compiled and ran in Debug with `-Dgui -j1`. Results below count assertions, not test functions:

| Region | Pass | Fail |
|---|---:|---:|
| Tabs | 0 | 19 |
| Bubble | 5 | 15 |
| Work | 1 | 24 |
| Rich | 19 | 46 |
| Sidebar | 20 | 33 |
| Diff | 30 | 96 |
| Composer/slash | 16 | 34 |

The own-branch app has no tagged center Main tab and does not apply the worker event. The worker paint states failed **before** sampling; they did not measure square corners. The run also lacked a matching bubble outline and separate composer card. The selected sidebar session returned 6 pt. A uniform patch is not proof of a square Diff tab base: the final check requires a resolved tab, a Diff label inside it and contrast above it. Only Sidebar and Diff were rerun after that guard changed. Full output: run `yw_50d9e32b38ebf42d`, `radius/both.log` and `radius/shape-targets.log`. These results do not revise the historical receipts or accept the merged app.

## Historical Step 2 evidence

Step 2 extends the [composer and slash record](../README.md). It uses the same session, real Git patch, reference PNG, logical coordinates and approved differences. The first four pins are fixed at the start of this pass. A fifth pin adds the timeline owner's final spacing changes; it does not replace the initial timeline measurement. No result describes a moving branch tip.

| Role | Production SHA |
|---|---|
| Main | `92cb75c745d0314c46bce360676a2b0635ef3e50` |
| Timeline | `817ede208180961cadba5a44cfd9dd51ffa5e33a` |
| Diff | `975bd5fa261e37188ea1874c744cc95e3c1634ec` |
| Foundation | `07cebf8c2f47b2635cb24670e8715a0d4ca4f2b8` |
| Timeline, final (tabs, bubble, work, rich reply only) | `9ccb58b35d15acfb938d7a280ce755082ac0c7b8` |

`region_test.zig` in the parent directory runs one Zig test per region. Each test loads a fresh production app, expands the work header if drawn, clicks the editor, types `/`, and checks the focused open menu. Each region then measures this frame and runs its own input cases. Results are independent; a collapse, resize or focus change in one test cannot affect another. A reported `missing` box is not a zero-sized shape. Tagged draw commands and actual input outcomes serve different purposes. Neither establishes pixel-level approval of a complete region.

**Historical replay recipe (provenance only):** The archived runs used the following procedure. In a disposable source clone at a listed SHA, copy `region_test.zig`, `scene.zig`, `scene_highlights.zig`, `regions/*.zig`, `inputs/snapshot.json`, `inputs/highlights.json` and `inputs/highlights.sha256` from the same audit revision, preserving their paths. Record the hash of the sidecar used in the assertion receipt. Server span offsets address the original message or individual file patch, not a crop or a rendered line. Original executable captures and older matched frames do not establish which spans an assertion run consumed. Insert only the `var region_options = main_options;` through `dependOn(&b.addRunArtifact(region_tests).step);` stanza of the audit's `build.zig` immediately before `const main = b.createModule(main_options);`. Do not replace any production module. Use the pin's dependencies, direct Zig 0.17.1, private HOME/state/caches, native macOS arm64, Debug, `LC_ALL=C`, `TZ=UTC`, and one builder:

```
/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig build visual_regions -Dgui -Dfilter='visual regions:' -j1
```

`REG` records the region, assertion, expected value, tolerance, measured value and result. `TOTAL` ends each region and reports checked and failed counts. An expected red decision requires actual output, not just a failed process. Pass/fail applies to the named check, not the whole window. Read the region documents for the independent expectations and any limits on what the captured scene exercises.

## Draw dump precision

At `a0301b53d:src/gui/app_headless.odin:1227–1228`, the reference prints `x`, `y`, `width` and `height` separately with zero decimal places after dividing by density. `draw_rect` therefore allows 0.5 pt per printed field, not per sum. A row at y=219.5 with height 21.5 fits a dump of `(220, 22)` even though its bottom is 241, not 242. PNG boundaries, layout-derived boxes and exact restoration still use edge comparisons.

## Measured candidate results

The table and ledger below retain the outcomes of the original pinned runs, before the dump rounding correction. They have not been rescored. See the [targeted current-head runs](../observations/rounding/README.md) for the corrected comparisons.

Each cell is **pass / fail** for exercised assertions. A dash means that the region was not requested on that pin. Click the region for its per-candidate table, including blocked interactions and checks outside the frozen scene. Only main can accept a region.

| Region | Main `92cb75c` | Timeline `817ede2` | Diff `975bd5f` | Foundation `07cebf8` | Timeline `9ccb58b` |
|---|---:|---:|---:|---:|---:|
| [Main tabs](tabs.md#step-2-results) | 0 / 10 | 5 / 5 | 5 / 5 | 5 / 5 | 5 / 5 |
| [User bubble](bubble.md#step-2-results) | 5 / 12 | 5 / 12 | 5 / 12 | 5 / 12 | 6 / 11 |
| [Work rows](work.md#step-2-results) | 1 / 21 | 20 / 10 | 1 / 21 | 1 / 21 | 23 / 7 |
| [Rich reply](rich.md#step-2-results) | 19 / 34 | 24 / 29 | 19 / 34 | 19 / 34 | 24 / 29 |
| [Sidebar](sidebar.md#step-2-results) | 17 / 31 | 34 / 14 | 34 / 14 | 34 / 14 | — |
| [Expanded Diff](diff.md#step-2-results) | 20 / 84 | 20 / 84 | 20 / 84 | 20 / 84 | — |

396 pass, 738 fail across 28 candidate-region runs. The [ledger](../../visual_ledger.tsv) also records 57 blocked dependent interactions and 27 unexercised scene cases. These are not passes or failures. All red processes reached their final count. See the [assertion and binary receipts](../observations/regions/README.md) for the corrected Diff and sidebar runs that supersede portions of the first run.

The [server receipt](../highlight-generator/README.md) verifies the unknown case first and identifies the known payload used here. The [four-pin crop index](../comparisons/regions/README.md) and [final timeline crop index](../comparisons/timeline-9ccb58b/README.md) separate original frames, matched frames and geometry plots. The first four sets were preserved; only the final timeline matched capture used the corrected setting and the known sidecar. Route timeline gaps to `yw_a6f9070d882319d1`, Diff gaps to `yw_9767ae69f7a95b70`, and sidebar/frame gaps to main for reassignment from foundation `07cebf8`.
