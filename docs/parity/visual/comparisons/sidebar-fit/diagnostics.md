# Sidebar failure attribution

The base is `d56dcb0`: main `40a54ca` merged with timeline `9ccb58b` and acceptance `f994e21`, before any sidebar changes. The base run used a private git archive and the 28 exact reported names as filters. All 28 named tests failed. The runner also counted 8 passing module/import checks. The original branch run was at `30a3134`, with the same code and fixtures as `dcce850`. No full suite was run for attribution.

The first differing draw-list line or failing assertion is below. `Base` and `queued` specify the observed value, not the expectation. Lines refer to the frame record, not source code.

| # | Full test name | Base: first error | Queued `dcce850`: first error |
|---:|---|---|---|
| 1 | `screens_test.test.app frame: the terminal form, all three cards at 150 columns` | `48: rectangle 28,1 77x1 color=background radius=none tag=center_tabs` | `48: rectangle 28,1 77x1 color=background radius=none tag=center_tabs` |
| 2 | `screens_test.test.center: tabs, bubble and working line` | `15: scissor_start 1,2 78x23` | `15: scissor_start 1,2 78x23` |
| 3 | `screens_test.test.timeline: show work fold and script rows` | `15: scissor_start 1,2 78x17` | `15: scissor_start 1,2 78x17` |
| 4 | `screens_test.test.app timeline: messages, a code block, nested tool rows, and Enter opens a call` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` |
| 5 | `screens_test.test.app timeline: an edit's diff block shows 8 lines and Enter shows all, in cells` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` |
| 6 | `screens_test.test.app timeline: an edit's diff block shows 8 lines and Enter shows all, in pixels` | `46: scissor_start 188,80 586x260` | `12: rectangle 2,34 206x444 color=surface radius=card` |
| 7 | `screens_test.test.app timeline: a codemode call shows its script in the colors of its code spans and its edit's diff, in cells` | `1: frame cell 80x24` | `1: frame cell 80x24` |
| 8 | `screens_test.test.app timeline: a codemode call shows its script in the colors of its code spans and its edit's diff, in pixels` | `assert: try testing.expect(std.mem.find(u8, t.recorded(), "color=diff_add") != null);` | `assert: try testing.expect(std.mem.find(u8, t.recorded(), "color=diff_add") != null);` |
| 9 | `screens_test.test.app timeline: the patches of a script, of a direct edit, and the fallback, in cells` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` |
| 10 | `screens_test.test.app timeline: the patches of a script, of a direct edit, and the fallback, in pixels` | `46: scissor_start 188,80 586x420` | `12: rectangle 2,34 206x604 color=surface radius=card` |
| 11 | `screens_test.test.app timeline: an agent message shows the markdown subset, in cells` | `42: rectangle 28,1 92x1 color=background radius=none tag=center_tabs` | `42: rectangle 28,1 92x1 color=background radius=none tag=center_tabs` |
| 12 | `screens_test.test.app timeline: an agent message shows the markdown subset, in pixels` | `46: scissor_start 188,80 586x180` | `12: rectangle 2,34 206x364 color=surface radius=card` |
| 13 | `screens_test.test.app timeline: long messages wrap at the width and again after a resize, in cells` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` |
| 14 | `screens_test.test.app timeline: long messages wrap at the width and again after a resize, in pixels` | `46: scissor_start 148,80 586x580` | `12: rectangle 2,34 206x764 color=surface radius=card` |
| 15 | `screens_test.test.app right pane: the terminal form at 150 columns` | `48: rectangle 28,1 77x1 color=background radius=none tag=center_tabs` | `48: rectangle 28,1 77x1 color=background radius=none tag=center_tabs` |
| 16 | `composer_test.test.app composer: new lines and a refused send, in cells` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 17 | `composer_test.test.status row and prompt footer: chips open their lists; send and stop use the session` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 18 | `host_test.test.app: a real host: n makes a session, a turn shows in the timeline` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` | `11: rectangle 0,1 80x1 color=background radius=none tag=center_tabs` |
| 19 | `popup_test.test.app card: an approval traps the keys and y answers once, in cells` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 20 | `popup_test.test.app card: an approval traps the keys and y answers once, in pixels` | `38: scissor_start 284,80 590x280` | `38: scissor_start 284,80 590x280` |
| 21 | `popup_test.test.app card: a select dialog in the flow, 2 picks, Escape cancels, in cells` | `34: rectangle 28,1 74x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 74x1 color=background radius=none tag=center_tabs` |
| 22 | `popup_test.test.app card: a select dialog in the flow, 2 picks, Escape cancels, in pixels` | `38: scissor_start 284,80 590x140` | `38: scissor_start 284,80 590x140` |
| 23 | `popup_test.test.app slash menu: the rows above the prompt, /settings opens the navigation, in cells` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 24 | `popup_test.test.app mention: the @ path lists files and Tab picks one, in cells` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 25 | `popup_test.test.app skills menu: Skills (N) opens it; Available opens the others; Enter puts /skill:NAME` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 26 | `popup_test.test.app shell line: !! shows its tag before Enter, in cells` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 27 | `popup_test.test.app status: model, mode, tokens, cost; the spinner needs the focus, in cells` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` | `34: rectangle 28,1 72x1 color=background radius=none tag=center_tabs` |
| 28 | `popup_test.test.app status: model, mode, tokens, cost; the spinner needs the focus, in pixels` | `38: scissor_start 284,80 590x280` | `38: scissor_start 284,80 590x280` |

No test changed from passing to failing. In 24 tests even the first failing record/assertion was identical. Four pixel fixtures (#6, #10, #12, #14) exposed a new sidebar-width mismatch before their pre-existing timeline mismatch. The old card was already too wide in these narrow frames. The 16 pt icon tile made it two points wider because the Search caption imposed an intrinsic minimum.
The fix in `b886f1c` sets the pixel sidebar to its allocated width and fits the Search caption after reserving the icon, insets, gaps and three 32 pt targets. Only the toolbar can exceed a clipped card. At `a0301b53d`, `src/gui/app_layout.odin:124–133` computes the sidebar width, `src/gui/app_sidebar.odin:1152–1154` gives it to both boxes, and lines 575–582 and 1074–1079 limit the caption and reserve the toolbar minimum. For a frame 800 pt wide the sidebar gets 160 pt, not 204 or 206. In the 760 and 700 pt fixtures it gets 120 and 60 pt. Only the sidebar draw commands changed in the seven narrow goldens; they do not accept the unrelated timeline or center-tab differences.

After the fix, the 28 named tests still fail. For each test the first expected and observed draw commands (or failed assertion) now match the base. Omitting a caption that does not fit changes the line number of the later timeline mismatch, not the mismatch itself. The separate sidebar filter passed 30 of 30 tests, including the narrow-card regression test.

## Sidebar pixel clusters

Mask: a physical pixel changes when its largest absolute RGBA channel delta exceeds 16. Components use 8-neighbor connectivity on the unchanged 520 × 1740 pixel crop. Each box is `[x0, y0, x1, y1)` relative to its top left. To convert to absolute logical frame coordinates, use `(x / 2, 30 + y / 2)`. `Mode` is the most frequent exact RGB pair in the component.

| Pixels | Crop box | Landmark | Mode: reference → Zig | Pixels at mode |
|---:|---|---|---|---:|
| 27576 | `28, 148, 492, 208` | Selected session row | `#1f2626` → `#3b3d4f` | 23625 |
| 20332 | `0, 0, 520, 1740` | Outer frame (edge band) | `#060706` → `#1e1e2e` | 20240 |
| 449 | `39, 1677, 65, 1706` | Settings gear | `#929a92` → `#a6adc8` | 86 |
| 347 | `101, 109, 127, 128` | Project name | `#dfe6df` → `#f5e0dc` | 51 |
| 289 | `39, 27, 65, 53` | Search icon | `#929a92` → `#a6adc8` | 59 |
| 266 | `50, 104, 78, 128` | Project folder icon | `#929a92` → `#a6adc8` | 151 |
| 266 | `128, 109, 144, 132` | Project name | `#dfe6df` → `#f5e0dc` | 42 |
| 264 | `85, 28, 101, 52` | Search caption | `#929a92` → `#181825` | 39 |
| 235 | `387, 28, 413, 51` | New-folder icon | `#929a92` → `#a6adc8` | 90 |
| 208 | `145, 109, 161, 128` | Project name | `#dfe6df` → `#f5e0dc` | 34 |
| 203 | `102, 33, 117, 52` | Search caption | `#929a92` → `#181825` | 29 |
| 202 | `118, 33, 131, 52` | Search caption | `#929a92` → `#181825` | 31 |
| 187 | `159, 28, 173, 51` | Search caption | `#929a92` → `#a6adc8` | 43 |
| 186 | `456, 28, 480, 52` | Compose icon | `#929a92` → `#a6adc8` | 65 |
| 174 | `319, 30, 345, 50` | Eye icon | `#929a92` → `#a6adc8` | 65 |
| 170 | `142, 33, 157, 52` | Search caption | `#929a92` → `#181825` | 25 |
| 140 | `188, 111, 201, 126` | Branch caption | `#878885` → `#7f849c` | 13 |
| 139 | `462, 27, 481, 46` | Compose icon | `#929a92` → `#a6adc8` | 63 |
| 137 | `202, 111, 214, 126` | Branch caption | `#878885` → `#7f849c` | 14 |
| 102 | `133, 33, 143, 51` | Search caption | `#0f1516` → `#585b6e` | 14 |
| 84 | `215, 107, 223, 126` | Branch caption | `#878885` → `#7f849c` | 13 |
| 82 | `180, 106, 188, 125` | Branch caption | `#878885` → `#7f849c` | 16 |
| 66 | `451, 111, 469, 121` | Project disclosure icon | `#656664` → `#7f849c` | 32 |
| 63 | `327, 35, 337, 45` | Eye icon | `#929a92` → `#a6adc8` | 25 |
| 42 | `395, 36, 405, 46` | New-folder icon | `#929a92` → `#a6adc8` | 20 |
The two large components account for 47,908 pixels. The first follows the selected-row surface and contains its title, status icon and age. The second is a connected band around the pane, not a filled bounding box. Their dominant color pairs alone account for 43,865 pixels; they cannot be explained by text rasterization or icon placement.

The remaining 4,301 pixels split into 2,392 in text components (Search, project name and branch) and 1,909 in icon components. The matched text and icon boxes pass the geometry checks. Some glyph interiors clearly have different theme ink (`#929a92` → `#a6adc8`, `#dfe6df` → `#f5e0dc`). Other text edges map foreground to background, consistent with different glyph placement or rasterization inside the matched boxes. The icon clusters follow the drawn marks; their ink differs, and the masks alone do not distinguish icon outline from antialiasing. These text/icon counts exclude the selected row, where they belong to the connected fill.
