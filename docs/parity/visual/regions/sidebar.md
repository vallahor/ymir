# Sidebar: frozen scene oracle

Reference `a0301b53d:docs/design/zig-port/15a-visual-parity.md` §2 lines 24, 29 and 37. Below, `side` means that pin's `src/gui/app_sidebar.odin`; draw rows belong to `../reference/draw.txt`, paired with `../reference/scene.png`. Run on 92cb75c, 817ede2, 975bd5f and 07cebf8 with the frozen inputs. Candidate output is not the oracle.

| Assertion(s) | Reference and interpretation |
|---|---|
| `sidebar`, `search.hit`, `eye.hit`, `folder.hit`, `compose.hit` | `side:27–41,1071–1112,1134–1162`, `src/gui/app_layout.odin:116–150,165–189`: 256 pt pane at x=2, y=34..898. Inset 8, three 32 pt squares separated from each other and the growing search field by 2 pt; top aligned. Exact per edge. |
| `gear.hit` | `side:1114–1131`: 44 pt footer ends at 898; 32 pt target centered vertically, x=10. Exact. |
| `search.run/face/ink`, `oct_search`, `eye`, `folder_plus`, `square_pen` (`.icon/.ink`) | Draw rows 7,12–15 and `side:1083–1112`. Search is UI dim; four independent muted Icon_Md runs have centers at y=50. Rows 8–11,16 are tabs, not these controls. |
| `project.row`, `session.row` | `side:27–41,717–745,965–985,1154–1204`: x=2+8+4, width=256−2×(8+4). Project starts at 34+32+6, pitch 32; first session follows immediately, height 30. Exact. |
| `project`, `branch` (`.run/.face/.ink`); `oct_folder`, `oct_chevron_down` | Draw rows 32–35; `side:643–660,965–1010`. Bold strong project, Small secondary branch, folder and downward disclosure. Project chrome must not pass on a similarly named Diff branch or title breadcrumb. |
| `session`, `age` (`.run/.face/.ink`); `pyramid`, `session.fill/radius` | Draw rows 44,47,48; `side:136–149,191–201,712–795`. Current session has a selection fill and 6 pt corners; title Medium strong, trailing Small faint age, current status accent (Mocha `focus`). Copy and File at draw rows 45–46 belong to Diff and are outside this test. |
| `oct_gear.icon/ink` | Draw row 157 and `side:1114–1131`: muted bottom-left gear. |
| `project.click-folds`, contingent `project.fold-keeps-current`, `project.click-unfolds` | `side:971,1006`: the first click must change the project header disclosure from down to right; the second must change it back to down. `a0301b53d:src/state/sidebar.odin:97–101` keeps the current session listed when folded and excludes other sessions. Require the selected title in its sidebar row before and after the observed fold. The fixture has no non-selected session; its exclusion is outside this scene. |
| `eye.click-filters`, contingent `eye.filtered-icon`, `eye.click-restores` | `side:1100–1109`: click reference target center to toggle the real filter. Check the off-eye icon and inverse transition only if the first click enabled it. The open session may remain visible in active-only mode. |
| `gear.click-settings` | `side:1124–1130`: click reference gear center with navigation closed; require newly shown Settings navigation. Checks routing, not equivalence of Settings screen layout. |

All `.run` and `.icon` comparisons allow 0.5 logical pt per independently rounded field at density 2. `.run` requires the exact caption; `.icon` requires the named production icon, not a square/Unicode stand-in. Semantic ink and face, selected radius, state and repeat-frame comparisons are exact. Roles map color hierarchy, not Odin RGB. The frozen short title does not exercise ellipsis, pinned rows or workers. Folder picking needs a host; no picker completion is claimed. The glyph metadata does not certify the resolved font or raster contour: inspect `../candidates/<pin>/frame.png` against the reference. The checks do not regenerate captures or establish visual acceptance.

## Radius audit (frozen frame, before clicks)

At `a0301b53d`, `side:27–36,1152–1162,1189–1202,1213–1217,1227–1229` places a filled 240 pt wide project card at (10,72), behind **both** rows. Its header strip has 8 pt top corners and square bottom corners. Its last session strip has square top corners and 8 pt bottom corners, ending at y=138. `src/ui/clay.odin:183–195` and `src/ui/clay_fx.odin:105–116` actually paint the mixed radii. `card.top-r8`, `card.square-join` and `card.bottom-r8` inspect the rendered pixels: both outer curves and both edges at the join. They compare with the card's own flat fill, not a prescribed RGB value. The 2× silhouette checks skip the one-physical-pixel antialias fringe and the interior occupied by the inset row.

The project row itself is idle and has **no fill** (`project.rest-clear`), not a second visible 8 pt pill. `side:712–714,970–983` gives it a hover fill only when hot. The on-screen session, with no worker selected, gets a separate inset **selection** fill, radius **6**, even at rest (`session.fill/radius`; `side:721–727,740–749`). Draw rows 32–35,44,47–48 locate the contents; `scene.png` distinguishes card `#141a1b`, selection `#1f2626` and pane `#0f1516`. `testdata/headless/sidebar_fold_height.txt:1–9` checks placement when folded; `sidebar_dots.txt:1–5` distinguishes folded status indicators from the on-screen session. Neither test measures a radius. After the idle frame, move the pointer over the project row and check the 8 pt hover fill (`project.hover-r8`; `side:979–983`). No drag or drop pill is credited.

## Step 2 results

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/sidebar-92cb75c.txt) | 17 | 31 | 0 | 2 |
| [`817ede2`](../observations/regions/sidebar-817ede2.txt) | 34 | 14 | 0 | 2 |
| [`975bd5f`](../observations/regions/sidebar-975bd5f.txt) | 34 | 14 | 0 | 2 |
| [`07cebf8`](../observations/regions/sidebar-07cebf8.txt) | 34 | 14 | 0 | 2 |

At `07cebf8` the eye target filtered and restored the list, and the gear opened Settings. All four pins changed the disclosure from down to right, kept the selected title visible in its session row, and changed the disclosure back to down on the second click. The frozen scene cannot show whether a fold hides other sessions. The gear drawn at 16 × 16 pt did not match the 14 × 14 pt reference.
