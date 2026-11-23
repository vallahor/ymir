# Center tabs: frozen scene oracle

Run the `visual regions: tabs` filter on the working branch. The four old pins below are historical results only. Coordinates are window-relative logical points at 1400 × 900, density 2. Reference paths are at `a0301b53d`; `draw.txt` is `../reference/draw.txt` in this audit. Contract: `docs/design/zig-port/15a-visual-parity.md` §2, lines 24, 30, 37.

| `tabs.` assertion | Independent expectation |
|---|---|
| `strip` | `src/gui/app_layout.odin:116–150,165–189`, `src/gui/app_tabs.odin:21–33,176–201`: center spans x=260..856, strip y=32..64. Exact edges. |
| `Main`, `Main-face`, `active-tab` | Draw row 8: Small Main, not the session title. Compare all four run fields within 0.5 pt (one physical pixel). Tab starts at strip left, 2 pt down, extends to card, 10 pt either side of the rounded 28 pt label; same tolerance on its edges. `app_tabs.odin:284–318`. |
| `active-surface`, `active-radius` | Same source lines: active tab uses panel fill, mapped to `surface`, with 6 pt upper radius. Compare the actual rectangle, not just its layout node. Exact. The uniform radius field cannot certify square bottom corners or the concave feet (`app_tabs.odin:466–480`); the raster checks below measure these separately. |
| `plus-after-Main`, `plus-ink` | Approved change, **not** a reference glyph coordinate: `d064efb:docs/gui-parity.md:60,62` (F08/F10). Require the plus icon within the center strip, after the resolved Main edge and within one strip height (32 pt) of it. This is an adjacency bound, not a pixel target. Muted idle action ink follows the existing Plus at draw row 10. |
| `right-plus-not-launcher` | Draw rows 9–11,16: File_Diff and Diff identify the right strip. Its Plus at (1352,39,14,14) is a separate control, **not** evidence for the approved center addition. Compare within 0.5 pt; never click the right control as a fallback. Rows 7,12–15 are sidebar, not center actions either. |
| `click-opens-view-menu`, contingent `escape-closes-view-menu` | §2 line 30, F08/F10 above. After dismissing slash, click the actual center Plus. Require newly drawn Files **and** Plan choices in the center, then dismiss and require both gone. No click without the target, no dismissal credit without an opened menu. This distinguishes a passive glyph (see `817ede2:ui/app/tabs.zig:23–29`) from a launcher. No new session or synthetic model mutation. |

### Painted background and seam

At `a0301b53d`, `src/gui/app_layout.odin:174–181` puts `center_tabs` above the card. `src/gui/app_tabs.odin:21–35,176–198,249–259,279–311,340–348,366–388` places Main first, then the visible worker tabs. `testdata/headless/center_tabs.txt:1–25` exercises the switch to a running worker. The frozen reference uses the folder-tab theme, **not** the flat `tab_active` branch at lines 286–295.

| State | Required paint inside and beside the resolved tab |
|---|---|
| Active | Panel fill; 6 pt upper quarter-circles, square lower corners. At the seam Main squares the card's upper left corner. The right foot (and the left foot for the worker) is a 5 pt square of panel minus a quarter-circle of strip. Neither tab ends at the right edge of this strip. See `app_tabs.odin:466–515,546–559`. |
| Inactive, pointer over tab | Four **5 pt** hover corners. The pill starts 2 pt below the tab top and is 25 pt high. Both gaps show the strip. See `app_tabs.odin:297–310,542–544`. |
| Inactive, pointer elsewhere | No pill, no active panel fill: strip color at the side padding, side edges and gaps. |

`tab_pixels.inspect` reads the final full-window 2× SDL surface, not a style token. On Zig the expected inks are Mocha base `#1e1e2e`, panel/mantle `#181825`, and hover `#2a2a3b`. On the reference the inks differ; the lengths do not. The arc check compares **every pixel** in each corner square against a circle at its pixel centers, with a one-physical-pixel antialias transition. It sums the absolute RGB error, normalizes by foreground/background contrast, and divides by density squared. Each corner allows 1 pt² error. A flat 6 pt corner differs by about 7.7 pt²; a missing 5 pt foot differs by about 5.4 pt². `tabs reference mask` independently checks the algorithm on `reference/scene.png`: the two upper Main arcs and the right foot at the measured x=260..307.5 pt. This is a positive control, not candidate credit.

**Replay the pair without changing the canonical snapshot.** After the original frozen frame and launcher checks, dismiss menus. Add one running worker (`yw_tab_review`) to session `scene`; Main stays selected. On Zig the event must not open a tab (`docs/gui-parity.md:29–35`). Click the center Plus, click the worker choice to open its preview, and click Main to leave `worker_tab_0` idle. Then move to worker, click worker, move to Main, and click Main. The reference already shows the running worker; measure the same six paint states there. `tab_states.run` sends the `worker.updated` transport event through the real decoder/app, moves/clicks the tabs and checks the view change separately from the pixels. A missing target or failed switch fails the dependent paint check. On Odin, replace only the final `quit` in a scratch copy of `reference/scene.txt` with [`worker-tabs-tail.txt`](worker-tabs-tail.txt); follow the private [reference replay](../reference/README.md). The tail uses the reference delegate events from `center_tabs.txt` for the same worker and pointer states. Worker reference shots are not part of the canonical capture. No drag, preview, split or merged-app acceptance is claimed here.

### Worker bar and tooltip

At `a0301b53d:src/gui/app_center.odin:114–126`, viewing a worker selects the read-only bar
instead of the composer. `src/gui/app_dialogs.odin:211–226,258–263` places **Back to main**
beside the worker objective. `worker_bar_bottom` changes the position, not the content.
For this unnamed delegate the objective is **Unnamed worker**, not the task or the run ID
(`src/gui/app_worker_activity.odin:11–21`). The tab text alone cannot prove the bar opened.

The reference tail checks that the second **Unnamed worker** and **Back to main** share a row.
It checks that **Runs on its own** is absent while the pointer is on the tab. Then it moves to
that second title, checks absence on entry, advances 500 ms, and waits for **Runs on its own ·
Running**. The phrase disappears on leaving the title, before the click on Main. Its source is
`a0301b53d:src/gui/app_dialogs.odin:238–248,258–263`; the cold-hover delay is in
`a0301b53d:src/ymui/tooltip.odin:15–16,53–66`. The waits in `testdata/headless/center_tabs.txt`
do not establish that this text is part of the bar. Replay the checked-in tail verbatim.

In Zig, `tab_states` looks for the title and return action inside the card but outside the tab
strip. The tooltip check uses the resolved title and the driver's clock. It cannot pass on a
permanent label. The paint checks still follow the selected worker independently: a missing
bar action is not a failed measurement of a tab corner.

On `10cd629`, the 2× tab oracle reports **73 pass / 8 fail**. Six failures concern the worker:
preview proof, bar title, return action, and the three tooltip checks. The candidate draws the run
ID and a permanent **Runs on its own** label. It has no matching bar title to hover. The other
two failures are the existing Main and Plus center offsets. The six tab paint states pass.
The pinned reference passes the complete tail, including the cold title hover and return to Main.

## Step 2 results

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/92cb75c.txt) | 0 | 10 | 1 | 1 |
| [`817ede2`](../observations/regions/817ede2.txt) | 5 | 5 | 1 | 1 |
| [`975bd5f`](../observations/regions/975bd5f.txt) | 5 | 5 | 1 | 1 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 5 | 5 | 1 | 1 |
| [`9ccb58b`](../observations/regions/9ccb58b.txt) | 5 | 5 | 1 | 1 |

The center launcher did not open Files and Plan on any pin. Escape dismissal was therefore blocked. Do not count the right-pane Plus as a center control.
