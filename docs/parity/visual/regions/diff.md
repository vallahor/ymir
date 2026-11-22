# Diff: stacked branch changes

Expected values are independent of the candidate: `85cf67b:docs/parity/visual/reference/draw.txt` (line numbers below), `scene.png`, and the literal context/removal/additions in `30416e4:docs/parity/visual/inputs/changes.patch`. Reference app `a0301b53d`, 1400 × 900 pt, density 2. Same oracle for `92cb75c`, `817ede2`, `975bd5f`, `07cebf8`.

| Checks (all prefixed `diff-`) | Reference and measurement |
|---|---|
| tab, source, head, base, total-add/del, toolbar-* | Draw 9, 18–28: text boxes, font family/role and six visible toolbar icon identities/boxes. Check the branch names in the Diff pane, not the sidebar. |
| added-file, folder, name, notes/main-add/del, arrow/file-icon/copy | Draw 37–46, 52–60: notes above main, basename and path prefix, count labels, disclosure and row artwork. Copy icon here means file-header action, **not** a selected line. |
| note, context, blank-gutter, declaration, removed, added-hello/world, end | Draw 49–50, 61–63, 67, 70–78, 82–87, 91–96, 98–105. Inspect gutter position and color, left/top of code, monospace runs and the exact assembled row. Include the four displayed spaces on each `println`; no raw patch marks or metadata. Syntax spans are not required to split identically for the line-text check. |
| syntax-package/hi/hello/world | Draw 62, 86, 95, 102. Require `keyword_import` for `package` and `string` for each quoted literal. At `a0301b53d`, `src/syntax_tree/queries/odin/highlights.scm:11–12,274` and `src/syntax_tree/syntax_tree.odin:217,225` fix those roles. `src/themes/presets.odin:46,49,59` shows why the shared purple pixel cannot distinguish the two keyword roles. For the declaration (draw 70–78), `proc` is `@keyword.function` (query line 31); `capture_kind` falls back to `keyword` at lines 218,232–234. Its punctuation need not share a command. Use the unique visible `3` gutter to locate the row, then check the assembled bytes, both positions, gutter ink and mono face. No coordinate tolerance changes. |
| notes/main-click-target, stable-header, closed/restores-chevron, hides/restores-material, keeps-sibling | 15a §2 Diff; expanded draw 37–60, 98–103. Click the rendered basename, not a model flag. Header label box must not jump on its own collapse. Where initially drawn, the file's material must disappear, the other file's must stay, and a second click must restore the material's exact bounds. |
| copy-code-only | `a0301b53d:testdata/headless/diff_copy.txt:1–3,23–24`: drag across displayed note text and issue Cmd+C. Read the driver clipboard; do not inspect a selection index. Requires the note text to be drawn. |

Logical geometry allows 0.5 pt per printed field (the dump rounds each field to integral points); same-candidate restoration requires zero drift. Exact text, icon identities, mono-vs-UI roles and semantic colors; not exact RGB across palettes. Mono_Sm uses the `mono` family check plus the reference dimensions. Reference `src/gui/app_diff.odin:1053–1063` distinguishes the number ink from the background tint. Mocha (`ui/ymui/themes.zig:421–427` on `975bd5f`) maps green/red **ink** on the counts, filename and gutters to `success`/`danger`; reserve `diff_add`/`diff_remove` for the low-contrast **fills** behind the changed lines. The row-fill checks require the same visible rectangle behind the code and in the unused right side of its row (24 pt inside the pane). Grey context numbers map to `faint`, and dim paths to `muted`. Measured commands must sit in the actual diff pane. Glyph shape and the full-row tint need raster comparison; command identities and semantic gutter colors alone do not prove them. This short fixture fits without overflow; independent scrolling requires another fixture and is **not verified** here. Missing material fails its expanded-frame checks; it cannot earn a hide/restore/copy pass. The oracle makes no candidate verdict without a driver run.

## Radius audit (frozen frame, before clicks)

Sources below are at `a0301b53d`. Draw rows locate controls; they do not report fill or radius. Coordinates are logical points. The sampled fills are from the existing `scene.png`.

| Painted surface and state | Assertion and reference |
|---|---|
| Diff tab, active, no file tab over it | `diff-tab-top-r6`, `diff-tab-square-base`: the tab spans x=858..933.5, y=34..64. Compare both upper curves against a 6 pt arc and both lower corners against solid fill in the rendered frame, excluding the antialias fringe. `src/gui/app_panel.odin:75–89` places it; `app_tabs.odin:27,284–302,466–468,488–505` paints the folder tab and joins it to the card. The concave foot outside the tab is not one of its corners. |
| Stacked/Split group and toggles | `diff-views-well`: 46 × 24 pt input well (`#0e0f0e`), radius 8. `diff-on-stacked/wrap/ws`: separate selected fills (`#1f2626`), radius 6. Stacked is 20 × 20; Wrap and Pilcrow are 24 × 24. See draw rows 23–28, `app_panel.odin:150–159,312–327,405–430,552`, `src/ui/style.odin:258–263`, `src/ymui/components.odin:123–145` and the late-state painter `src/ui/clay.odin:183–195`. `src/ui/style_test.odin:6–22` tests normal, on, disabled and hover looks and the base radius. The oracle requires a nontransparent rectangle of the expected bounds and radius for each fill. |
| Idle toolbar controls | `diff-rest-clear-*`: no individual fill on Split (the well remains), Refresh, Collapse All, Tree, Changes or base. Head branch and totals are labels, not pills. See `app_panel.odin:162–172,346–379,382–399,405–435`; `testdata/headless/diff_toolbar.txt:4–16,20–32` exercises the toolbar, not the corner geometry. |
| Both expanded file headers | `diff-square-head-notes/main`: full-width **square** code fills (`#161c1d`), 540 × 32 pt at (858,98) and (858,150). `src/gui/app_diff.odin:27,607–611,838–845,853–861`; `src/paint/cmds.odin:68` defaults radius to zero. `app_diff_test.odin:172–177` checks equal open/closed height. `diff-rest-clear-copy_*/open_*`: no fill under the four glyphs at draw rows 45–46,59–60. Hover alone draws the 4 pt Copy/Open fill or the square left stripe (`app_diff.odin:872–899`). After dismissing slash, move the pointer over each Copy/Open control and check its 4 pt hover radius before the collapse tests. |

The square file backgrounds are distinct from the outer panel card (`app_panel.odin:39–47`). The audit does not apply the card radius to the headers. The historical counts below predate the radius audit.

## Step 2 results

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/diff-92cb75c.txt) | 20 | 84 | 7 | 1 |
| [`817ede2`](../observations/regions/diff-817ede2.txt) | 20 | 84 | 7 | 1 |
| [`975bd5f`](../observations/regions/diff-975bd5f.txt) | 20 | 84 | 7 | 1 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 20 | 84 | 7 | 1 |

Each pin drew file headers and supported their collapse and reopen actions. None drew the hunk material. The changed-row fills, source text, gutters and syntax runs therefore failed; selection/copy and material hide/restore did not earn credit. The known sidecar contained 23 Odin patch spans: this is not a no-grammar result. These results do not describe a later Diff tip.
