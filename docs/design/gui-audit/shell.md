# GUI audit: shell

Date: 2026-12-22. Base: 014356a3e. Area: `ui/app/layouts/**`. Tool: `zig build headless -Dui=both` with the fake server.

**Limit of the evidence:** this run could not open PNG files, so no person or model looked at the captures. The evidence is the `dump` output (x, y, width, height of each drawn text and icon, in logical px), failed expects, and SHA-256 comparison of captures. Color, contrast, radius, shadow and general look are not judged.

All sizes are logical px. `proved` means that the fault occurred on the fake server in this run.

## Findings

| Id | Severity | Type | What the user sees | Steps or script | Evidence | Source | State |
|---|---|---|---|---|---|---|---|
| SHELL-01 | broken | function | Cmd+P opens the quick switcher, but the typed text goes into the composer. The list does not filter. A click on Search works. | `uxa_shell_switcher_focus` | The placeholder "Jump to session..." stays; the typed text is drawn at 280,800 (composer) | `ui/app/app.zig:7012`: the composer `.focused` condition does not test the quick switcher (cause read in source, not tested with a fix) | proved |
| SHELL-02 | broken | function | In a 600 px window the left panel button does nothing. | `uxa_shell_narrow_toggle` | "Search" is not drawn after the click | `ui/app/layouts/shell/frame_layout.zig:277`: `width - center_min` (640) is below 0, so the sidebar gets 0 px | proved |
| SHELL-03 | broken | layout | Between about 655 and 820 px the sidebar shrinks to a strip that cannot be used. | `uxa_shell_narrow_sidebar` | Header chevron x: 223 at 1000 px, 147 at 820, 67 at 740, 61 at 680. Titles at 740 are "b…" and "al…"; at 680 no session title is drawn | `ui/app/layouts/shell/frame_layout.zig:276-277`; the sidebar has no least width here. It must hide or overlay | proved |
| SHELL-04 | broken | layout | A long error line in the chat goes out of its pane, and its close button is not visible. | `uxa_shell_notice_clip` | Text at x 284, width 1746, in a 1400 px window; the notice `<X>` is not drawn | `ui/app/pages/chat/timeline/timeline_view.zig:10605-10655`, `.whitespace_nowrap()` (chat area owns the fix) | proved |
| SHELL-05 | wrong | layout | In a 480 x 420 window the quick switcher is taller than the window. The last rows and the key hints are lost. | `uxa_shell_switcher_clip` | Last row y 406 + 22 = 428, more than 420; "Esc close" is not drawn | `ui/app/layouts/overlays/quick_switcher.zig:655`: the row count does not use the window height | proved |
| SHELL-06 | wrong | a11y | Open Usage with the footer icon, press Escape, type: the text is lost. | `uxa_shell_return_usage` | "a1" is not drawn | `ui/app/app.zig:7769`, `:7775`: focus is set to none, and close does not restore it (likely cause: the click also moves the pane to the sidebar) | proved |
| SHELL-07 | polish | consistency | After Escape, the model and Auto menus give the keyboard to the composer, but the "..." menu gives it to its button. | Click `...`, Escape, type "d4" | "d4" is not drawn; "b2" and "c3" after the other two menus are | `ui/app/layouts/status/status_more.zig:160-195`. Focus on the opener is a valid pattern; select one rule for all menus | proved |
| SHELL-08 | wrong | consistency | "End this session?" names the session by its id, not by its title. | `uxa_shell_end_title` | Draws "aaa"; the title is "alpha one" | `ui/app/app.zig:3924`, `ui/app/layouts/overlays/EndSession.zig:180` | proved |
| SHELL-09 | wrong | layout | The quick switcher moves down while the user types. | `uxa_shell_switcher_jump` | Field y: 230 with all rows, 395 with one row: a move of 165 px; expected 0 | `ui/app/layouts/overlays/quick_switcher.zig`: the panel is centered on its content height | proved |
| SHELL-10 | wrong | spacing | Titles in the quick switcher do not align. | `uxa_shell_switcher_columns` | Title x: Folder 455, Project 460, Session 463, Command 477. Spread 22; D3 permits 1 | `ui/app/layouts/overlays/quick_switcher.zig:670`: the badge has the width of its text; it needs a fixed lead column | proved |
| SHELL-11 | wrong | a11y | Tab goes only to the sidebar, the timeline and the composer. The timeline shows no focus mark. Tab does not reach the title strip, center tabs or footer. | 16 Tab presses, captures of 5 regions after each | Only 3 different states, in a cycle. In the timeline state, all regions are equal to an unfocused state. | `ui/app/app.zig:9121-9128`; `.tab = null` at the `element.interact` calls of the sidebar. The pane cycle is intentional; the missing mark (D7) and the missing keyboard path are the fault | proved |
| SHELL-12 | wrong | a11y | The two panel buttons at the top right have no tooltip. | `uxa_shell_panel_tips` | Pointer at 1361,17 for 900 ms: no new text | `ui/app/layouts/shell/title_strip.zig` `icon_box`: empty tooltip text, no accessible label, not a tab stop | proved |
| SHELL-13 | wrong | consistency | The breadcrumb names a subagent "del_3"; its tab says "Task number 3 for the strip", and the chat header says "planner". | `uxa_shell_crumb_id` | "del_3" at 578,6 | `ui/app/layouts/shell/title_strip.zig:83-100` | proved |
| SHELL-14 | polish | consistency | One palette shortcut has the signs in a different order. | `uxa_shell_shortcut_order` | "⇧⌘U"; all others are "⌘⇧N", "⌘⇧R" | `ui/app/layouts/overlays/palette.zig:1123` | proved |
| SHELL-15 | wrong | spacing | Toasts are too near the window edge, and their padding is too small (A7). | `agent` set_model failure at 1400 and 420 px | Window margin: expected 24, actual 16. Padding: expected 16, actual 12 (text x 1016 in a frame that starts at 1004). Tokens: `xxl` and `xl` | `ui/ymui/titan/overlays/toast_card.zig:17`, `ui/ymui/titan/overlays/toast_card.zig:33`. `ui/app/layouts/shell/toasts.zig:564` (margin `xl`). The frame edge is computed from the source and the text x, not read from pixels | proved |
| SHELL-16 | polish | spacing | Sidebar columns are 2 px apart. | Default window; pointer on a session row | "Search" x 48, project name x 50. Row pin x 221, project chevron x 223. D3 permits 1 | `ui/app/layouts/sidebar/sidebar.zig:3066-3070` | proved |
| SHELL-17 | wrong | consistency | One failed command shows the same error two times: a chat line and a toast. | `agent` set_model failure | Same text at 284,80 and in the toast | `ui/app/pages/chat/timeline/timeline_view.zig:10605`, `ui/app/layouts/shell/toasts.zig` | proved |
| SHELL-18 | wrong | layout | A long row in the quick switcher is cut with no "…", and its detail text goes out of the panel. | Rename a session to 88 characters, open the switcher | Title x 463 to 1029, detail at 1033; the panel ends near 1000. D9 needs "…" and a tooltip | `ui/app/layouts/overlays/quick_switcher.zig:670`: `.whitespace_nowrap()` with no width limit | proved |
| SHELL-19 | polish | state | No result in the switcher or palette is one line of small text, with no next action (D8). | Type "zzzzqq" | "No match" in the palette, "No matches" in the switcher | `ui/app/layouts/overlays/quick_switcher.zig:650` | palette proved; switcher read in source |
| SHELL-20 | wrong | layout | With the right panel open, a 400 px window keeps both panes, and neither is usable. | Open the right panel at 600 px, resize to 400 | Center 0 to 312, panel about 84 px; the "Changes" heading is "C…" (x 317, width 21) | `ui/app/layouts/shell/frame_layout.zig:71-73` (`center_keep` 300) | proved |
| SHELL-21 | polish | function | "Reset layout" operates immediately. The toast says "Reset layout" and has no Undo. | Palette, "reset layout", Enter | Toast at 1016,855 has only a close button | `ui/app/layouts/overlays/palette.zig` | proved |
| SHELL-22 | polish | layout | A session title moves 2 px when rename starts. | Row menu, Rename | Title x 58, field text x 60; D7 permits no move | `ui/app/layouts/sidebar/sidebar.zig:3741-3796` | proved |

## Gaps of the test tools, not faults of the GUI

- The fake server gives no usage data ("Reading usage…" stays), so Usage was tested only for open and close.
- `click "<chart_no_axes_column>"` fails with `UnknownIcon`, although `dump` prints that name. The script uses the point 240,876.
- The checker prints only the last 8 lines of a failed script. The probes used a temporary larger limit, which is not in the commit.
- `expect-not-clip` passes for the text of SHELL-04. The script thus tests for the missing close button.
- 76 lines of SKIP are older than 14 days. Some describe parts that exist now: `qa2_narrow` says "no search field". Examine these lines again.

## Hand-drawn pieces

| Place | Titan replacement, or gap in the kit |
|---|---|
| `ui/app/layouts/sidebar/sidebar.zig:2939`, `:2982` filter and sort chips | Two copies of one chip. Use one Titan toggle or segmented control with a tab stop |
| `ui/app/layouts/sidebar/sidebar.zig:3052` search box | A Titan Button with a lead icon |
| `ui/app/layouts/sidebar/sidebar.zig` `side_view_controls_close` ("×" as text) | IconButton with `.close` |
| `ui/app/layouts/overlays/quick_switcher.zig:664` result rows | A list row with lead, title, detail and trailing slots. Verify that the kit has one with a fixed lead column |
| `ui/app/layouts/overlays/palette.zig:1739`, `:1935`, `:2326`, `:2882` | The same list row; the palette and the switcher must share it |
| `ui/app/layouts/shell/crumb_menu.zig:310`, `:365`, `:448`, `:475` | Menu item |
| `ui/app/layouts/shell/title_strip.zig:273` `icon_box` | IconButton; it needs a name and a tooltip (SHELL-12) |
| `ui/app/layouts/status/status_more.zig:434`, `:503`, `:604`, `:736` | Menu item with submenu |
| `ui/app/layouts/overlays/ImagePreview.zig:272` | IconButton or Dialog close: verify the use |

This list comes from the `element.interact` calls. Each such call sets its own hover, focus and tab behavior.

## Test gaps

| User goal | Steps | Expected result |
|---|---|---|
| Find a session with the keyboard | Cmd+P, type a title, Enter | The session opens; the composer text does not change |
| Continue to write after each popup | Open each popup with mouse and with keys, Escape, type | One focus rule for all popups |
| Use the sidebar in a small window | 600, 655, 740, 820 px; click the panel button | The sidebar is hidden, or it has a usable width |
| Operate the shell with no mouse | Tab from the composer | Each control gets focus, with a visible mark |
| Read a long error | Send a 300 character error at 420 and 1400 px | Text wraps or has "…"; close is visible |
| Find an open subagent tab | Pin more tabs than the strip can show | Overflow is reachable (`tabs_scroll` in SKIP records this fault) |
| Drag the sidebar to its limit | Drag to 700 px in a 1400 px window | The center stays usable. Today it is about 302 px wide |

## New scripts

- Pass: `uxa_shell_menus`, `uxa_shell_palette`, `uxa_shell_tabs`.
- Fail today, in SKIP with the finding id: the scripts named in the table.
- `tools/gate/headless_fixture.zig`: the new scripts that need sessions or subagents are in the `USES` list.

## Not checked

- The look of the captures: colors, contrast (P6), radius, shadow, icon shape. No M3, M4 or M9 comparison was made.
- Approved geometry A9 (palette) and A10 (skills popover) against the reference.
- Display scale 1, light themes, reduced motion, screen reader output.
- Hover cards of the sidebar, HostStatus with a lost host, plan popup, image preview, install skills, cleanup and quit dialogs, layout save to its end.
- Tab strip with many pinned tabs, tab drag, and toast time limits.
- The real host and the `real_*` scripts (out of scope).
