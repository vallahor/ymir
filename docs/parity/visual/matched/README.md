# Matched app frames

These are **scene-driver captures, not original `ymir` binary captures**. Each directory names the production revision. The driver uses that revision's `App`, SDL offscreen target, font measurement and paint code. Only the executable entry point and its build step are added. No host, live session, provider, native window or desktop input is involved. A matching event state is not visual acceptance.

## Replay

Use a private source export (`git archive REV`) under `$YMIR_SCRATCH`. Do not build in a candidate worktree. For the original capture sets, copy `scene.zig`, `visual_scene.zig` and `inputs/snapshot.json` from `d064efb` into `docs/parity/visual/` with the same relative paths. Apply **only** the `visual_scene` build-step insertion before `const main = b.createModule(main_options);` in the exported `build.zig`. This retains each revision's own GUI dependencies, including native font linkage. Use the dependencies pinned in its `build.zig.zon`.

Set `HOME`, `XDG_STATE_HOME`, `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `ZIG_LOCAL_CACHE_DIR` and `ZIG_GLOBAL_CACHE_DIR` to private directories under `$YMIR_SCRATCH`; set `LC_ALL=C`. From each export, one at a time, with existing output directories and the direct Zig 0.17.1 binary:

```
/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig build visual_scene -Dgui -Doptimize=Debug -j1 -- "$OUT"
zig-out/bin/visual-scene "$OUT/1x" 1
```

`driver.sha256` identifies the actual installed **visual-scene** executable for both runs. Debug binary hashes can depend on build paths. `frame.png` is the physical raster. `boxes.json` contains `Context.find_tag` → `Context.box_of` outer boxes in **logical points**, relative to the window, top left origin. Multiply edges by density to place them on the PNG. `null` means no resolved public box, not zero size or a guess from neighboring pixels. Content, clipping, baseline, resolved glyph face and inset fields are not available through this lookup. `trace.txt` records the input state and the final draw commands from the frame that was captured.

## Controls and limitations

- Input: `30416e4:docs/parity/visual/inputs/snapshot.json`, SHA-256 `ada96e28d0cb16ccd53b4af51dc3d9136ca078fe916fdbc2551fd7a54d48aa8b`. Session `scene`; sidebar time from input; reduced motion, fixed 1000 ms frame clock. No wheel events. Native 1400 × 900 logical window at density 2; `1x/` repeats at density 1, not a change in UI zoom or font scale.
- Load the project, selected session, timeline, sidebar, palette commands, settings and disk free through production methods. `DiffView.load` opens both files. Its `FileInput` has path and counts but **no patch field** on these pins. The JSON contains both patches; the right pane cannot render their hunk lines. The driver does not simulate them.
- Do not load `draft`. After initial layout, click the center of the rendered `Show Work` caption if present and check that it becomes `Hide Work`. Click the rendered prompt and type `/` without submitting. Check focus, draft, open menu, selection index 0, both files open and no toast before capture. `work_press=null` means no rendered `Show Work` caption was available. It does not mean that work was expanded.
- Environment: macOS 26.6.2 (25G83), arm64. Use the production window theme (Catppuccin Mocha), default font and UI scales. Bundled faces are Source Sans 3 regular/semibold and Source Code Pro regular. On `6d74454`, `07cebf8`, `817ede2` and `975bd5f` the renderer requests macOS system regular, semibold and monospaced faces with CoreText fallback. No grammar was installed or changed for this capture. The trace records what the app actually drew, not an independently verified tree-sitter grammar or per-glyph font identity.
## Observed differences

`1921157` and `817ede2` rendered a work disclosure in this scene. Their final traces show `Hide Work · 2 tools`, `Read` and `Listed`. Only `7ad3d3e` resolved all 14 requested tags. On every other revision, `prompt_card`, `composer_footer`, `attach`, `model`, `access`, `mic` and `send` were absent at both densities. The exports do not invent boxes for them. Debug builds also logged duplicate element IDs in the production diff view; use the two open flags and the frame trace, not a repeated file tag, to identify the two files.

### Four-pin audit (base `d064efb`)

Compare `92cb75c` (main), `817ede2` (timeline), `975bd5f` (Diff) and `07cebf8` (foundation). The first and last reuse their existing captures. The two new captures use the same frozen input, loader and driver.

`975bd5f` has a standalone patch parser (`ui/app/diff_patch.zig`, `Store.load`), but no public patch setter on `App` or `DiffView`. `DiffView.load` accepts path, added count and removed count (`ui/app/diff_view.zig:42,171`); `draw_files` only draws file headers. Loading a separate store in the driver would not feed the right pane. Both file sections are open, with no rendered hunk rows. The PNG is byte-identical to `07cebf8` at each density.

`revision.txt` contains the full production commit ID. From this directory use `shasum -a 256 -c SHA256SUMS` to verify the stored evidence.
