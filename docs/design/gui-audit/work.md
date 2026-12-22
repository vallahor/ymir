# GUI audit: work pages (2026-12-22)

Scope: `ui/app/pages/diff`, `files`, `source_control`, `plan`, `profiler` and `terminal`.
This audit finds faults. It does not correct them.

## Method and limits

- All results come from the fake server: `zig build headless -Dui=both -- <script names>`.
- Window: 1400 x 900 at scale 1. The narrow windows are 900 x 640, 800 x 600 and 760 x 600.
- Positions are logical px from the `dump` command: `x`, `y`, `width` of the text layout box. The
  right pane ends at x = 1400.
- **The captures were made, but nobody looked at them.** The auditor had no image viewer. Thus this
  report gives no result for color, contrast, focus rings, icon ink or general appearance.
- `proved`: a script reproduced the fault, or a dump measured it. `unverified`: the source shows
  the fault, but no run did.
- A script with a finding id fails today. It is in `SKIP` with that id. Capture names are
  `build/headless-shots/uxa_work_<name>.png`; the runner deletes them with its work folder.

## Findings

| Id | Severity | Type | What the user sees | Steps or script | Evidence | Source |
|---|---|---|---|---|---|---|
| WORK-01 | broken | layout | In the diff, a file with a long path has no Copy path, Open, Viewed or line counts in its header. The file name is cut with no `…`. | `uxa_work_diff_long_path` | proved. The name box is x 1310 to 1537: 137 px past the pane edge. The second `<File>` button is not drawn. | `ui/app/pages/diff/diff_view.zig:4096`, `:4170` |
| WORK-02 | wrong | layout | In the diff file tree, a deep file with a long name shows no line counts and no status letter. The name is cut with no `…` (it has a tooltip). | `uxa_work_diff` (capture `diff_tree`) | proved by dump. The name box is x 1226 to 1424: 24 px past the pane edge. Counts and `M` are not drawn. | `diff_view.zig:4459-4465` |
| WORK-03 | wrong | function | Cmd+F after a press in a markdown preview opens "Find in conversation" in the chat. A source file opens "Find in file". | `uxa_work_files_md_find` | proved. "Find in file" is not drawn. | `ui/app/app.zig:8652` |
| WORK-04 | broken | function | With the terminal find bar open, a double click selects the word one row below the pointer. | `uxa_work_term_find_click` | proved. Double click on `bbb2`, then Cmd+C: the clipboard is `ccc3`. The bar moves the rows down; the hit test does not include the bar. | `ui/app/pages/terminal/TerminalTabs.zig:488` (`hit_at`) |
| WORK-05 | broken | function | The wheel does nothing in the terminal. The user cannot see output that left the screen. | `uxa_work_term_scroll` | proved. After `seq 1 200` and two wheel moves to the start, `200` stays drawn. | `TerminalTabs.zig:340-404` (no wheel case) |
| WORK-06 | wrong | function | Terminal find says "No results" for text that the command printed, when that text is above the screen. | `uxa_work_term_history` | proved. After `seq 1 200`, find `150` gives "No results"; `199` gives 1/1. | `TerminalTabs.zig` `draw` (`find.sync(tab.text())`) |
| WORK-07 | broken | function | Filter results in Files do not scroll. The user cannot reach the matches below the window. | `uxa_work_files_long` | proved. 51 matches, wheel to the end: match 60 is not drawn. | `ui/app/pages/files/files_view.zig:588` (`draw_matches`) |
| WORK-08 | wrong | consistency | When Plan opens beside Git, the Git tab gets the name "Diff". A click on "Diff" then shows the Git page. | `uxa_work_tab_label` | proved. `=Git` is not drawn. The dump after the click on "Diff" shows the Git loading text. | `ui/app/layouts/shell/dock.zig:33` |
| WORK-09 | wrong | a11y | In the Files filter, Down does not move the selection. Enter always opens the first match. | `uxa_work_files_arrow` | proved. Filter `m`, Down, Enter opens `README.md`, not `src/main.txt`. | `files_view.zig` `draw_matches` (`i == 0`) |
| WORK-10 | wrong | function | An image in Files shows only "Binary file, 1 KB". There is no preview and no next action. | `uxa_work_files_image` | proved. | `files_view.zig:843` |
| WORK-11 | polish | consistency | The Plan page shows the same counts two times, 36 px apart. | `uxa_work_plan_twice` | proved. "Skipped 0" is drawn at y 98 and y 134. | `ui/app/pages/plan/plan_view.zig:1120`, `:1167` |
| WORK-12 | polish | a11y | Escape in the Files filter does not clear the filter. | `uxa_work_files_esc` | proved. "No matching files" stays drawn. | `files_view.zig` filter input |
| WORK-13 | wrong | a11y | The Open button of a diff file header has no tooltip; the Viewed button beside it has one. Copy and Stage have the same code. | `uxa_work_diff_tooltip` | proved for Open. `unverified` for Copy and Stage: hover them and expect a tooltip. | `diff_view.zig:4102-4117` |
| WORK-14 | polish | spacing | On the Plan page, the second line of a step does not align with the step title. | `uxa_work_plan` (capture `plan`) | proved by dump, scale 1. Title x = 886, second line x = 878. Expected offset 20 px, actual 12 px (`Space.lg`). Use the icon width plus `Space.sm`, as the title row does. | `plan_view.zig:1020`, `:1029` |
| WORK-15 | polish | layout | In the empty Plan page the icon and title are centered, but the description is not: its second line starts at the left edge of the text. | `uxa_work_launcher` (capture `launcher_plan`) | proved by dump. Title center x = 1127; the second line starts at x = 885. | `plan_view.zig:1098` (`EmptyState` in the kit) |
| WORK-16 | polish | consistency | Empty pages do not agree. Plan has an icon, a title and a next step. Diff has only small faint text with no next step (D8). | `uxa_work_launcher` | proved by dump: "No recorded patches." is the only text of the page. | `diff_view.zig:4164` |
| WORK-17 | polish | layout | A long run name in the profiler tables is cut with no `…` (D9). The timeline above cuts the same name correctly. | `uxa_work_profiler` (capture `profiler_narrow`) | proved by dump at 900 px. The name box is x 55 to 402; the Turns column starts at x = 165. The cell clips it. | `ui/app/pages/profiler/profiler_view.zig:1208` (`draw_cell`) |
| WORK-18 | polish | consistency | The profiler shows "1000k" tokens, not "1.0M". | `uxa_work_profiler` | proved by dump of the Tokens tile. | `profiler_view.zig:604` (`draw_tiles`) |
| WORK-19 | polish | consistency | Profiler zoom uses the words "Zoom -" and "Zoom +"; the other work pages use icon buttons with tooltips. | `uxa_work_profiler` | proved by dump. | `profiler_view.zig:538` |
| WORK-20 | polish | state | With three terminals open, the Terminal menu item still looks enabled. A click only shows "Close a terminal before opening another". | `uxa_work_terminal` | proved: the script waits for that notice. | `ui/app/app.zig:8238` |
| WORK-21 | wrong | state | After a shell exits, the page shows only "Shell exited (3)". It gives no action to start a new shell there (D8). | `uxa_work_terminal` (capture `terminal_exited`) | proved by dump: no action is drawn. In an exploratory run, not in this script, Enter did nothing. | `TerminalTabs.zig` `draw`, status text |
| WORK-22 | polish | function | The launcher has an "Image" item that is always disabled, with no reason. | `uxa_work_launcher` (capture `launcher_menu`) | proved by source: `disabled = true` is a constant. | `diff_view.zig:2478` |
| WORK-23 | wrong | a11y | The keyboard cannot reach Copy path in Files, or Copy, Open, Viewed and Stage in a diff header. | Probe: press Tab through the page and record the focus after each step. | unverified. The source removes these buttons from the Tab order. Viewed has the `v` key. | `files_view.zig` (`copy_path`, `.tab = false`), `diff_view.zig:4103-4116` |
| WORK-24 | wrong | state | When the profile read fails, the page says "No model calls to show" and "Send a prompt" below the error line. | Probe: a fake `session/profile` error, then `expect-not "No model calls to show"`. | unverified. | `profiler_view.zig:585` (`draw_empty`) |
| WORK-25 | wrong | layout | The end of a plan with long briefs can be out of reach. The scroll height counts 1.5 lines for each brief, also when the brief wraps to more lines. | Probe: a plan with 10 briefs of 600 characters; scroll to the end; expect the last "other plan" row. | unverified. | `plan_view.zig:1208` (`estimate_body_height`) |
| WORK-26 | wrong | a11y | When the "Find project files" dialog closes, focus goes to nothing, not to the control that had it. | Probe: type in the composer, open and close the dialog, type again, expect the text in the composer. | unverified. | `files_view.zig:654` (`close_finder`) |

Checked, and not a fault: Cmd+F after a press in the diff opens "Find in changes" (`uxa_work_diff`).
At 800 px the Files page opens and closes with its shortcut and its title bar button.

## Gaps of the fake server and the runner

These are not GUI faults.

- Git: the page stays at "Loading repository…" for the whole run (3 s in a real repository). The
  fake server gives no Git status. Status, Files, Branches, Commits, Stash and Worktrees had no test.
- Pull requests: the fixtures have no GitHub project. The launcher item does not appear.
- Profiler: `profile-reply` can give a good reply. No failed reply was tested.
- `audit-frame` passes on the diff with the long path (WORK-01). It does not find a text box that
  goes past its pane.
- Fixtures are chosen by script name. The new scripts needed their names in
  `tools/gate/headless_check.zig` and `tools/gate/headless_fixture.zig`.

## Hand-drawn pieces

| Piece | Where | Replace with |
|---|---|---|
| Diff file header, with fixed parts and no shrink order | `diff_view.zig:4067` | `containers/list_row.zig` with a path text that cuts with `…`. The kit needs a path label that keeps the file name and cuts the folder. |
| Diff file tree rows | `diff_view.zig:4397` | `containers/tree.zig` with a trailing slot for the counts and the letter |
| Diff empty text | `diff_view.zig:4164` | `content/empty_state.zig` |
| Diff find bar, `WIDTH = 320`, `HEIGHT = 34` | `ui/app/pages/diff/diff_find.zig:15` | The kit has no find bar. Add one for diff, files, terminal and chat, with `controls/input_group.zig`. |
| Terminal find bar | `TerminalTabs.zig:117` | The same new find bar, drawn over the content so that the rows do not move |
| Comment box, selection bar and plus button with raw sizes (128, 28, 14, 8, 1.5) | `ui/app/pages/diff/diff_body.zig:24-28`, `:150-154` | `controls/editor.zig`, `overlays/overlay_bar.zig`, `controls/icon_button.zig`; named tokens for the sizes |
| Files filter results | `files_view.zig:588` | `layout/List.zig` with the keyboard selection of `controls/combobox.zig` |
| Files tree row height 26 | `files_view.zig:21` | `containers/tree.zig` and a `ControlSize` token |
| Plan header with `+ 44` for each button width | `plan_view.zig:1112` | `shell/toolbar.zig`, with flex width for the title |
| Plan scroll body with an estimated height | `plan_view.zig:1148`, `:1208` | `layout/ScrollArea.zig` with a measured height, or `layout/MeasuredList.zig` |
| Plan steps | `plan_view.zig:1003` | `controls/stepper.zig`; examine whether it can show a brief and links |
| Profiler tables | `profiler_view.zig:1208`, `:1227`, `:1309` | `containers/data_table.zig` |
| Profiler tabs | `profiler_view.zig:1164` | `containers/tabs.zig` or `controls/segmented.zig` |
| Profiler empty state | `profiler_view.zig:585` | `content/empty_state.zig` |
| Profiler timeline | `profiler_view.zig:776-1062` | The kit has no lane timeline. `content/plot.zig` can supply the axis. |
| Pull request bars, `FILTER_BAR = 40`, `SECOND_BAR = 36` | `ui/app/pages/source_control/pull_requests_view.zig:14` | `shell/toolbar.zig` and its height token |
| Git loading row | `ui/app/pages/source_control/git_panel.zig:978` | One kit loading state for Git, Files and the profiler |

## Test gaps

| User goal | Steps | Expected result |
|---|---|---|
| Commit from the Git page | Add a fake Git status with 3 files; stage one; type a message; commit | The file leaves the list and the message field is empty |
| See a Git failure | Make the fake Git status fail | An error with a Retry action, not a loading row without end |
| Read a pull request | Add a fake GitHub list and detail; open one; close it | Focus returns to the row of the list |
| Read a failed profile | Make the profile read fail | One error text and a Retry action |
| Read a long plan | A plan with long briefs; scroll to the end | The last row is visible |
| Use the pages with the keyboard only | Tab through each page | Each control gets focus in reading order |
| Use the project file finder | Open it with more matches than fit; scroll; press Escape | All matches can be reached; focus returns |

## Not checked

- Appearance in the captures, contrast, focus rings, icon ink, scale 2 and other themes.
- All Git tabs and the pull request pages with data; the jj pages.
- The Tab order. No finding on it is proved.
- Diff staging, comments, split view, branch sources and very large patches.
- Files: a loading file, a file that cannot be read, and a project with more than 500 files.
- The TUI and the real host.
- The five user skills were readable, but the output of the first read was cut. The parts of
  `accessibility-testing` and `web-interface-guidelines` that were visible were used. The full
  text of `ux-designer`, `exploratory-testing` and `visual-testing` was not read.
