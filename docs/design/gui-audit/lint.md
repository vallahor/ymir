# GUI audit: layout lint

Scope: the faults that `expect-layout` finds in the drawn frame of each main page. Base commit
`88682e3b4`. Date 2026-12-22. Method: the `uxa_lint_*` scripts in `ui/gui/testdata/headless/` on the
fake server. Most scripts check three sizes: 600x420, 1400x900 and 2200x1300. The rules are in
[docs/titan/testing.md](../../titan/testing.md#layout-lint).

How to read this report:

- Each finding is `proved` by a rendered rect in the output of its script. The numbers are logical
  px at density 1, as `x,y widthxheight`.
- An entry in `SKIP` names the finding ids that stop its script. When you fix the last one, remove
  the line.
- A fault is in the list one time, also when each page shows it.

## 1. Findings

| Id | Rule | What the user sees | Evidence | Source | Scripts |
|---|---|---|---|---|---|
| LINT-01 | small_target | Icon buttons have a hit box of 20x20, and the message actions of 18x18. | `toggle_side` 551,7 20x20; `side_settings` 10,866 20x20; `copy_link` 120,163 18x18; `toast_x` 20x36 | `title_strip.zig:189`, `:205`, `:210`; `sidebar.zig:3092`, `:3118`, `:3127`; `diff_view.zig:2381`, `:2407`; `status_more.zig:432`; `timeline_view.zig:9761`; the extra small icon size of the kit | all but `chat_ask` and `focus` |
| LINT-02 | small_target | The close button of a tab is 14x14. | `tab_close` 914,42 14x14 | `Tab.zig:186` | all pages with tabs |
| LINT-03 | small_target | Toggles, menu rows, compact fields and compact text buttons are 18 to 22 px high. | `set_tree_sitter` 44x22; `session_rename` 158x22; `ask_answer` 518x22; `qs_tab_all` 24x18; `settings_close` 88x22 | the control heights of the kit; `menu.zig:865`; `number_input.zig:368`; `quick_switcher.zig:615`; `plan_view.zig:1125` | settings, menus, `switcher`, `palette`, `plan`, `chat_ask` |
| LINT-04 | unnamed | Attach, microphone, Send and Stop of the composer have no accessible name. They have only a tooltip. | `attach` 18,370 28x28 `""` | `prompt_footer.zig`; `elements.zig:1823` does not use the tooltip as the name | all pages with a composer |
| LINT-05 | unnamed | At 600x420 the page rail of Settings shows only icons, and no icon has a name. | `appearance` 13,113 20x30 `""`, and all the other pages | the rail in `ui/app/pages/settings/` | `settings_*` |
| LINT-06 | unnamed | Five segmented controls of Security have no name. | `access_policy_enabled`, `access_policy_default`, `access_sandbox_enabled`, `access_sandbox_net`, `access_sandbox_bash` | `SandboxView.zig:1479`, `:1516`, `:1832`, `:1923`, `:2036` | `settings_security` |
| LINT-07 | unnamed | A row of the quick switcher that is not in view has no name. | `qs_row_11` 17,432 550x28 `""` in a window 420 high | `quick_switcher.zig:663` | `switcher` |
| LINT-08 | outside, cut_text | A long path in a file header of Changes pushes Copy, Open and Viewed out of the pane, also at 2200 wide. The path has no ellipsis. | `copy_1` 1542,272 shows nothing in a window 1400 wide; path 226 wide shows 88 | the file header in `diff_view.zig` | `diff`, `diff_tree` |
| LINT-09 | outside, cut_text | A long path in an edit card of the chat hides the `+1 -1` counts, and has no ellipsis. | `+1` 1028,395 shows nothing; path 632 wide shows 448 | the edit card in `timeline_view.zig`; `diff_stat.zig:43` | `diff`, `diff_tree` |
| LINT-10 | cut_text | The file tree of Changes cuts a folder path and a file name with no ellipsis. | folder 414 wide shows 160; file 198 wide shows 164 | the tree rows in `diff_view.zig` | `diff_tree` |
| LINT-11 | cut_text | The summary line of Plan is cut with no ellipsis, also at 2200 wide. | 499 wide shows 352: "Review failed" is not visible | the summary in `plan_view.zig` | `plan` |
| LINT-12 | outside, overlap | At 600x420 the Fit and Refresh buttons of the profiler are out of the window, and Zoom + is below Close. | `profiler_refresh` 660,15 shows nothing; `profiler_close` 559,14 20x20 on `profiler_zoom_in` 538,15 74x28 | `profiler_view.zig:543`; `dialog_header.zig:52` | `profiler`, `profiler_runs` |
| LINT-13 | cut_text, outside | At 600x420 the figures of the profiler are cut with no ellipsis, and the rows of the table are out of view with no scroll in the list of the context. | `56k` 26 wide shows 8; `bash` 43,307 shows nothing | `profiler_view.zig:637`, `:643`, `:1220` | `profiler`, `profiler_runs` |
| LINT-14 | outside | The fold arrow of a lane loses 1 px at the top. It is a Tab stop with no role. | `▾` 55,233 6x18 shows 6x17 | `profiler_view.zig:984` | `profiler`, `profiler_runs` |
| LINT-15 | outside | At 600x420 a part of the options of an ask and its text field are out of view. The body scrolls with its own wheel code, so the context does not know the scroll. | `ask_answer` 50,295 shows nothing | `open_scroll_clip` in `ask_card.zig:836` | `chat_ask` |
| LINT-16 | cut_text | A long code line of the chat is cut. It moves sideways with its own wheel code, so the context does not know the scroll. | 820 wide shows 520 | `markdown.zig:962`; `WheelRouter` in `rich_view.zig` | `diff`, `diff_tree` |
| LINT-17 | outside | At the end of a short chat the timeline records that it cannot move up, but a wheel step moves it 8 px. | `go` 26,72 548x70 shows 548x62; its text is at y 80, and at y 88 after `wheel` 3 | the pin to the end after `scroll_list_begin`, `timeline_view.zig:6385` to `:6582`; the record is in `scroll.zig` | `chat`, `diff`, `diff_tree` |

## 2. Other observations

- LINT-18, no rule: `dump-roles` shows identifiers as names: `panel_left`, `panel_right`, `plus`,
  `expand`, `collapse_all`, `stacked`, `whitespace`. A screen reader reads them. The cause is
  the same place as LINT-04: an icon button with no label takes the name of its icon.
- Not a fault: Tab in the main window goes to the next pane (the `switch_pane` command), so
  `expect-tab-walk` has a loop only in a dialog. `uxa_lint_focus` proves the loop of Settings.
- Not a fault: Settings opens with the focus on its window, not on the search field.

## 3. Limits

- The text of a canvas names no element (`ui/ymui/canvas.zig`, `text`), so the lint does not check
  its clip. The model map in Settings > Subagents is such a text. The fix is `.parent = canvas.id`
  in the paint data.
- Behind an open modal, the lint does not check the page: the script of that page does.
- Menus of the title bar, the update dialogs, the approval card and the TUI have no lint script.
