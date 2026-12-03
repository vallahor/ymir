 ymui kit: reusable components

Lane UK (2026-12-03). The user asked for our own components in the gpui-kit style, used by every
screen, so one implementation serves each widget and a bug has one place to fix.

Rules of the kit:

- One file per component in `ui/ymui/kit/<name>.zig`, re-exported from `ui/ymui/components.zig`.
- A component is a value with chained methods; `.element()` (or a method that takes the
  element) gives an `elements.Element`. It allocates nothing: the per-frame nodes of the
  `Window` hold it.
- A component draws with `ymui.elements` (div, text) and tokens. It does not wrap an old widget
  and keep both: when a component replaces an old widget or a hand-drawn copy, its callers move
  and the old code goes.
- Pixels stay the same: `ui/app/testdata` and the goldens do not change. Each replaced call
  site is checked with the frame record of the old and the new code (s1 and s2, rest and hover).

## 1. Widgets drawn by hand in more than one place in ui/app

Counts and lines come from `grep` on the merged base (d227c4ee). Test files are not counted.

| Component | Pattern | Call sites (path:line) | Close ymui code today |
|---|---|---|---|
| `SideRow` | A full-width list row: id read first (`interact`), fixed height, fill `.hover` on hover and `.selection` when selected, radius, centred items, left indent, leading icon tile, label, trailing slot, right-click menu | sidebar.zig:2179 (project), 2263 (No Project), 2392 (session), 2913 (worker), 3080 (/btw, Oracle); start_view.zig:271 (start session row); timeline_view.zig:7964 (turn card file row) | `component.list_item` (fixed look, no trailing slot), `components.ListItem` |
| `IconTile` | A fixed square box with one icon in its middle (`.icon_size = .medium`) | sidebar.zig:3534 (`side_icon`), 3559 (`side_glyph`), 2879 (`worker_arrow_icon`), 2897 (`worker_square_icon`); timeline_view.zig:6116, 6146 (copy buttons' face); status_more.zig:245; `IconTile.lane`: timeline_view.zig work rows (was `work_icon`) | `components.Icon` (no box) |
| `IconAction` | A small square button with a hover fill, an icon that goes from muted to strong on hover, and a tooltip | sidebar.zig:3480 (`icon_button_tip`), 3503 (`icon_button_box`); files_view.zig:275 (`icon_button`); composer.zig:1196 (notice close); ImagePipeline.zig:1062 (`img_hide`); ImagePreview.zig:189 (tab close); diff_view.zig:3130 (`square_with`, lane UY8) | `buttons.icon_only`, `components.IconButton` (other look: style `.icon`) |
| `Gap` | An empty box of a fixed width (or height) | sidebar.zig:3570 (`blank`), 3576 (`space`), 3583 (`gap_box`); diff_view.zig:3195, 3207; sidebar_card.zig:542; title_strip.zig:229; usage_view.zig:340; MarkdownPreview.zig:291; timeline_view.zig `horizontal_gap` | `component.spacer` (grows; not fixed) |
| `FoldSummary` | A folded group's tail: the status dot of its most urgent item and its item count | sidebar.zig:2239-2255 (project), 2292-2308 (No Project) | `badge.zig` (other look) |
| `TextLink` | A small text button: padding, round radius, muted text, `.raised` fill and strong text on hover | sidebar.zig:2111 (`link_element`, Show more / Show less); ImagePreview.zig:305 (caption link) | `buttons` `.link` variant (underline look) |
| `Chevron` | The mark of a fold: chevron_down open, chevron_right shut, muted unless given a color | ask_card.zig (ask_fold); timeline_view.zig (tool row, thought head, work fold); diff_view.zig (file row, group); files_view.zig; git_panel.zig; sidebar.zig (workers) | `components.Icon` (no fold state) |
| `Rule` | A line filled in `.border`, across a column (`h`) or down a row (`v`); `hairline` is 1 in pixels, 0 in cells | plan_view.zig (step bar, header line), crumb_menu.zig (2), diff_body.zig, palette.zig, skills_menu.zig; not lines: timeline_view.zig `grid_rule` (floating), usage_view.zig (meter track) | `component.divider` (a border side, not a fill) |
| `RightClick` | Read a right press on a row's target and open its menu | sidebar.zig:2191, 2674, 3126; diff_view.zig:1155; timeline_view.zig:4272; ImagePreview.zig:39; field_menu.zig:63 | none (each site loops `ctx.frame_events()`) |
| `SmallText` | One-line small label in a colour token | sidebar.zig:3565 (`small_text`), and about 200 `.role = .small, .wrap = .none` labels | `components.Label.small` |
| `SectionHeader` | A titled header above a group of rows | settings pages (SettingsPages.zig:452, 672, 705, 853; settings_about.zig:156, 181, 192; settings_window.zig:1118, 1129, 1345, 1439, 1486; …), ask_card.zig:1037, diff_view.zig:2462, timeline_view.zig:8716, toasts.zig:673 | done: `kit/section_header.zig` (the old `settings_row.section_header` and `component.section` are removed) |
| `Card` | A bordered box with radius `.card` | 34 sites, e.g. palette.zig:1454, 1511; queue.zig:944, 1020; timeline_view.zig:4415, 4746, 4969, 7904; skills_menu.zig:446, 895 | `card.zig` (not used by ui/app) |
| `Chip` / `Badge` | A small pill with a label (and an icon) | composer.zig, mention_chips.zig, prompt_footer.zig, ask_card.zig:1651-1668, diff_view.zig:2645-2804, net_panel.zig, timeline_view.zig:7124, 7982, 8013, 8202 | `badge.zig` (`badge`, `tag`) |
| `KeyHint` | A key name in a chip cap with mono text (a digit, Cmd+K), faint when disabled; replaces `badge.kbd` | ask_card.zig (option rows through `OptionRow`, Other row); ymui menu.zig (item shortcut), command_palette.zig (entry shortcut), gallery_kit.zig; not caps: palette.zig command row (muted small text), component.menu_item hint (small text), dialogs.zig `button_width` (a width only), git_panel.zig key hints (small text), settings_keyboard.zig `keycap` (other look: `.input` fill, hairline border, sm padding) | none (`badge.kbd` removed) |
| `OptionRow` | An answer choice: key hint, label and description on one line or stacked, `.selection` fill when picked or keyed, `.hover` under the pointer, strong label when picked or hot; a div that `Tree.begin` keeps open for the caller's chips and badge | ask_card.zig `draw_option` | none |
| `MenuRow` | A row of a context or action menu | sidebar.zig:2825, 2859, 2869, 3389-3435; diff_view.zig:1510-1573; files_view.zig:385, 662-667; skills_menu.zig:406, 520, 682; plan_view.zig:1277; ctx_menu.zig:648 | `component.list_item`, `component.menu_item` |
| `TabBody` | The body column of a panel tab: full width, `.sm` padding, `.sm` gap | git_panel.zig (Status, Files, Branches, Stash tabs); jj_panel.zig (Bookmarks, Operations tabs) | done: `kit/tab_body.zig` |
| `FoldEntry` | A list entry that opens in place: a column of its row button and, while open, an `actions()` row (`.sm` leading inset, `.xs` gap), `.xs` apart | git_panel.zig (branch, commit, stash rows); jj_panel.zig (bookmark, operation rows) | done: `kit/fold_entry.zig` |
| `EmptyState` | A centred line or two when a list has nothing | ask.zig:214; diff_view.zig:942, 1592; plan_view.zig:31, 1152; tool_row.zig:555, 573; jj_panel.zig:48; pull_requests_view.zig:448; toasts.zig:676 | `empty_state.zig` (one caller) |

Order of work (most call sites in the lane's files first): `Gap`, `IconTile`, `IconAction`,
`SideRow` with `FoldSummary`, `TextLink`, `RightClick`. `Chip`, `KeyHint`, `Card`,
`SectionHeader`, `MenuRow` and `EmptyState` touch the files of other lanes (composer, palette,
settings, diff_view) and come after them.

## 2. Old ymui widget files

Each old widget gets one implementation in the new style. "ymui files" counts the other non-test
ymui files that import it (the gallery counts). "ui/app uses" counts `ymui.<name>` in the non-test
ui/app files for the names that `root.zig` exports from the file.

| File | New component | ymui files | ui/app uses | Names used by ui/app |
|---|---|---|---|---|
| component.zig | `Row`/`Column` (div), `Spacer`, `Divider`, `ListItem`, `MenuRow`, `Toggle`, `Segmented`, `IconButton` | 20 | 1024 | row_begin 273, row_end 287, column_begin 143, column_end 153, spacer 71, toggle 30, list_item 27, icon_button 13, segmented 13, divider 4 |
| buttons.zig | `Button`, `IconButton` | 25 | 119 | buttons 118, icon_only 1 |
| tooltip.zig | `Tooltip` (element `.tooltip`) | 10 | 62 | tooltip 62 |
| layer.zig | `Layer` (core) | 10 | 68 | layer_begin 25, layer_end 26, layer 17 |
| text_input.zig | `Input` | 15 | 60 | text_input 60 |
| scroll.zig, scroll_area.zig | `ScrollArea` | 13, 2 | 35, 8 | |
| canvas.zig | `Canvas` | 6 | 20 | |
| badge.zig | `Badge`, `Tag`, `KeyHint` | 9 | 15 | badge 12, kbd 2, badges 1 |
| dialog.zig | `Dialog`, `Sheet` | 2 | 9 | dialog_begin 5, dialog_end 4 |
| checkbox.zig | `Checkbox` | 1 | 8 | |
| menu.zig | `Menu`, `ContextMenu`, `DropdownButton` | 4 | 8 | menus 4, menu 4 |
| image.zig | `Image` | 4 | 5 | |
| editor.zig | `Editor` | 1 | 5 | |
| alert.zig | `Alert` | 1 | 4 | |
| toast_card.zig | `ToastCard` | 2 | 4 | |
| slider.zig | `Slider` | 2 | 2 | slider_int 2 |
| empty_state.zig | done: `kit/empty_state.zig` `EmptyState`; the old file is removed | 1 | 1 | |
| chart.zig, plot.zig, table.zig, progress.zig | `Chart`, `Plot`, `Table`, `Progress`/`Spinner` | 1, 3, 2, 4 | 1 each | |
| tabs.zig | done: `kit/tabs.zig` `Tabs` (`show`, `.element()`, `panel_begin`, `panel`); the old file and the components wrapper are removed | 3 | 0 | |
| toggle.zig | `ToggleButton`, `ToggleGroup` | 2 | 0 | |
| select.zig | `Select`, `Combobox` | 1 | 0 | |
| settings_row.zig | done: `kit/settings_row.zig` `SettingsRow`, `kit/section_header.zig` `SectionHeader`, `kit/page_column.zig` `PageColumn`; the old file is removed | 2 | 0 | |
| card.zig | done: `kit/card.zig` `Card` (the group box is `variant(.group)`); the old file is removed | 1 | 0 | |
| list.zig, measured_list.zig | `List`, `MeasuredList` | 6, 5 | 0 | |
| popover.zig | `Popover`, `HoverCard` | 5 | 0 | |
| radio.zig | `RadioGroup` | 4 | 0 | |
| field.zig, form.zig, input_group.zig | `Field`, `Form`, `InputGroup` | 2, 1, 3 | 0 | |
| collapsible.zig | done: `kit/collapsible.zig` `Collapsible` and `Collapsible.accordion`; the old file is removed | 1 | 0 | |
| sidebar.zig, toolbar.zig, status_bar.zig, title_bar.zig, dock.zig, split.zig | `Sidebar`, `Toolbar`, `StatusBar`, `TitleBar`, `Dock`, `Split` | 1, 1, 1, 1, 1, 2 | 0 | |
| styled_label.zig | `Label.styled` | 2 | 0 | |
| attachment.zig, avatar.zig, breadcrumbs.zig, bubble.zig, calendar.zig, carousel.zig, clipboard.zig, color_picker.zig, command_palette.zig, data_table.zig, date_picker.zig, description_list.zig, diff.zig, grid_layout.zig, marker.zig, message.zig, message_scroller.zig, number_input.zig, otp_input.zig, pagination.zig, questionnaire.zig, rating.zig, shimmer.zig, skeleton.zig, stepper.zig, tags_input.zig, text_view.zig, time_field.zig, toast_host.zig, tree.zig | one component each, same name in PascalCase | 1 to 4 | 0 | gallery only |

Core files that are not widgets stay as they are: clay, metrics, event, command, id, state,
context, element (label, box), elements, style, themes, focus, drag, animation, renderer, cells,
capture, testing, conformance, view, text_wrap, text_edit, text_selection.

Groups for parallel lanes (no shared files):

1. component.zig + list.zig + measured_list.zig + menu.zig (rows, lists, menus): most ui/app uses.
2. buttons.zig + toggle.zig + badge.zig + clipboard.zig (buttons, chips, key hints).
3. text_input.zig + input_group.zig + field.zig + form.zig + select.zig + checkbox.zig + radio.zig
   + slider.zig + number_input.zig (inputs).
4. dialog.zig + popover.zig + layer.zig + tooltip.zig + toast_card.zig + toast_host.zig + alert.zig
   (overlays).
5. card.zig + collapsible.zig + tabs.zig + settings_row.zig + settings_page.zig + empty_state.zig
   (done; `settings_page.zig` is `kit/settings_page.zig` `SettingsPage`)
   (containers).
6. The gallery-only files (no ui/app use): move with their gallery page.
