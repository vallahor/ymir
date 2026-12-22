# Page migration to the kit

This file tells a page lane which kit call replaces each hand-drawn piece. The examples come from
`ui/ymui/titan/testing/kit_story.zig`, which compiles and runs in `kit_story_test.zig` in pixels,
in a narrow window and in cells. Read that file for the full context of an example. Application
code imports `titan`; `components` below is `titan.components`. Paths in the tables are below
`ui/app/`; a line number is the start of the function or of the call. When a line moved, search
for the function name.

## Rules

- Move the piece, then delete the old function. Do not wrap it (D11).
- Keep the tag, the accessible name, the Tab order and the keys of the old piece.
- Use a token for each inset, gap, radius and width. Do not write a raw number or a hex color.
- Do not make a control larger to pass the target rule. The kit gives each button, toggle, tab
  and menu row a hit area of 24 points when there is free space beside it. Give the free space:
  a row of compact or default icon buttons has the gap `.sm`, not `.xs` (20 + 4 = 24).
- An app row that calls `element.interact` gets the same hit area when its box has a control
  role in `.semantic` (`.button`, `.checkbox`, `.menu_item`, and so on).
- List each frame record that your change moves. Do not commit it.

## Tokens

| Use | Token |
|---|---|
| Gap between an icon and its label, between small buttons | `.sm` |
| Gap between the parts of a row or of a card | `.sm`, or `.md` for larger parts |
| Gap between groups | `.lg` or more |
| Gap between the rows of a list or a menu (A11) | `.menu_row_gap` |
| Inset between a popover edge and its rows (A11) | `.menu_hover_inset` |
| Inset of a page or a dialog | `.xxl` |
| Inset of a pane or of a card | `.md`; `.lg` for a card with one large value |
| Inset of a field | `.field_side_pad` |
| Width of a control in a form | `ctx.metrics.control_width(.number, .short, .medium, .long or .field)` |
| Width of a popover list | `.narrow`, `.medium` or `.wide` (`PopoverList.Width`) |
| Height of a control | `.compact` 18, `.default` 22, `.medium` 28, `.large` 32 (`ControlSize`) |
| Corners of a card, a button and a chip | `.card`, `.round`, `.chip` |

`Space` in `ui/ymui/metrics.zig` has all the names; `Metrics.gap(.sm)` gives the number.

## Tab strip and one-of-N choice

Old form: a row of subtle buttons with `.on`, or an `interact` for each tab. Each one is a Tab stop
and the arrow keys do nothing.

```zig
const result = try components.Tabs.new(&selected, &.{ "Summary", "Timeline", "Files" })
    .tag("pr_views")
    .accessible_label("Pull request views")
    .show(ctx, @src());
```

Use `closable_items` for a close button and `content` for an icon or a count. Use
`components.Segmented.new(&selected, &names)` for a filter with two to four short values; `show`
returns true when the value changed.

| Page | Where | New |
|---|---|---|
| Git | `pages/source_control/git_panel.zig:1120` `draw_tabs` | `Tabs` with the count in `content` |
| Pull requests | `pages/source_control/pull_requests_view.zig:17` `tabs` | `Tabs`, `closable_items` |
| Pull requests | `pages/source_control/pull_requests_view.zig:166` `who_filters`, `:181` `filters` | `Segmented` |
| Pull requests | `pages/source_control/pull_requests_view.zig:398` `detail_sections` | `Tabs` |
| Profiler | `pages/profiler/profiler_view.zig:1189` `draw_tabs` | `Tabs` |
| Image preview | `layouts/overlays/ImagePreview.zig:156` `draw_tabs`, with `diff_view.strip_begin` | `Tabs` |
| Diff | `pages/diff/diff_view.zig:1266` `strip_begin`: delete it after the last caller moved | - |

## Find bar

Old form: a row or a card with a field, a count and three buttons.

```zig
const response = try components.FindBar.show(ctx, @src(), &query, .{
    .input_tag = "find",
    .close_tag = "find_close",
    .matches = .{ .at = 1, .total = 3 },
});
switch (response.action) {
    .none => {},
    .previous => story.find_steps -= 1,
    .next => story.find_steps += 1,
    .close => story.finding = false,
}
```

`query` is a `TextField.TextBuffer`. Text and Enter can arrive in one frame: search for the new
query first, then do the action. Escape gives `.close` from the field and from each button. The
page gives the focus back to its content on `.close`.

| Page | Where |
|---|---|
| Chat | `pages/chat/timeline/timeline_find.zig`, the bar that starts near line 228 |
| Diff | `pages/diff/diff_find.zig:226` `draw_bar` |
| Terminal | `pages/terminal/TerminalTabs.zig:118` `draw_bar` |

## List row

Old form: a box with `interact`, a fill for hover and selected, and labels with widths by hand.

```zig
const row = try components.ListRow.begin(ctx, @src(), .{
    .key = .{ .number = index },
    .tag = "row",
    .lead = .{ .file = command.FileIcon.from_path(path) },
    .title = path,
    .detail = "2 min ago",
});
if (try components.IconButton.button(ctx, @src(), .plus, .{
    .tag = "stage",
    .tooltip_text = "Stage",
})) story.stage += 1;
if (try components.ListRow.end(ctx, row)) story.row_opened += 1;
```

The controls between `begin` and `end` take their click and their focus before the row. The lead is
`.icon`, `.file`, `.status`, `.space` (keeps the column) or `.none`. Put the rows in a column with
the gap `.menu_row_gap`. When the list has the Tab stop and the arrow keys, set `.tab_stop = false`.
For a long list use `components.List`, which draws only the rows in view.

| Page | Where |
|---|---|
| Pull requests | `pages/source_control/pull_requests_view.zig:255` `row_draw` |
| Start | `pages/start/start_view.zig:493` and `:531` `draw_projects_column`, `:964` `draw_worktrees`, `:1197` `draw_session_row` |
| Sidebar | `layouts/sidebar/sidebar.zig:2428` `draw_waiting_section`, `:3629` `draw_project`, `:3707` `draw_loose`, `:3998` `draw_session_body`, `:4775` `draw_child`, `:5043` `draw_btw` |
| Sidebar card | `layouts/sidebar/sidebar_card.zig:738` `draw_rows` |
| Workflow | `pages/chat/timeline/workflow_opening.zig:643` `draw_member_row` |
| Switcher | `layouts/overlays/quick_switcher.zig:687`, with `.tab_stop = false` |

The rows of the command palette (`layouts/overlays/palette.zig:1946`, `:2337`, `:2894`) have a
geometry that A9 fixes. Move them only when the frame stays the same.

## Section header

Old form: a small bold or muted label with its own insets, and a control at its end.

```zig
const section = components.SectionHeader.new("Providers").tag("section");
try section.begin(ctx, @src());
if (try components.Button.draw(ctx, @src(), "Add", .{ .tag = "add", .size = .compact }))
    story.adds += 1;
try section.end(ctx);
try components.SectionHeader.new("Recent").tag("group").compact(true).show(ctx, @src());
```

Use `show` when the row has no control. Use `compact(true)` in a pane, a card or a popover. A long
title is cut and shows in full in a tooltip.

| Page | Where |
|---|---|
| Palette | `layouts/overlays/palette.zig:1915` `draw_picker_heading`, `:2375` `draw_heading` (A9: keep the geometry) |
| Breadcrumb | `layouts/shell/crumb_menu.zig:537` `draw_menu_head` (a `.heading` item of `PopoverList`) |
| Sidebar | `layouts/sidebar/sidebar.zig`, the head in `draw_waiting_section` (near line 2377) |
| Ask card | `pages/chat/ask/ask_card.zig:1054` `draw_header`: only the title row |
| Workflow | `pages/chat/timeline/workflow_opening.zig`, the head near line 554 |

## Toolbar

Old form: a row of buttons, each with its own Tab stop.

```zig
const picked = try toolbar.toolbar_begin(ctx, @src(), .{
    .accessible_label = "Branch",
    .tag = "bar",
    .commands = &.{
        .{ .icon = .git_branch, .label = "main", .tag = "branch" },
        .{ .kind = .text, .label = "1 ahead, 2 behind", .tag = "sync" },
        .{ .icon = .refresh, .tooltip_text = "Fetch", .tag = "fetch" },
        .{ .label = "Push", .variant = .secondary, .tag = "push" },
    },
});
toolbar.toolbar_end(ctx);
```

Application code calls `titan.toolbar_begin` and `titan.toolbar_end`. The result is the index in `commands`. The bar is one Tab
stop with arrow keys. A `.text` command is passive, takes the free width and is cut; with an empty
label it is a spacer. A bar whose Tab stops are a user decision (the chat, CHAT-05) stays as it is.

| Page | Where |
|---|---|
| Git | `pages/source_control/git_panel.zig:1000` `draw_toolbar` |
| Diff | `pages/diff/diff_view.zig`, the bar near line 2684, and `:2961` `toolbar_views` (`Segmented`) |
| Chat block | `pages/chat/timeline/rich_block_view.zig`, the bar near line 227 |
| Status bar | `layouts/status/status_more.zig:547` `draw_bar`, with `Button` compact for `:514` `draw_status_button` |

## Empty, loading and error states

Old form: a centered label, or a spinner and a label.

```zig
try components.LoadingRow.show(ctx, @src(), "Loading runs", .{});
switch (try components.EmptyState.failure("Cannot load the pull requests")
    .description("The network does not answer.")
    .variant(.compact)
    .action_tag("retry")
    .second_action("Open on the web", "web")
    .pick(ctx, @src())) {
    .none => {},
    .action => story.retries += 1,
    .second => story.web += 1,
}
```

`EmptyState.new(title)` is the empty state. With one action, or none, call `show`, which returns
true on a press. Absence, loading and failure are three different states (D8).

| Page | Where | New |
|---|---|---|
| Chat | `pages/chat/timeline/timeline_view.zig:5774` `draw_empty` | `EmptyState` |
| Files | `pages/files/files_view.zig:440` `draw_loading` | `LoadingRow` |
| Files | `pages/files/files_view.zig:450` `draw_empty_project` | already `EmptyState` |
| Git | `pages/source_control/git_panel.zig:977` `draw_loading` | `LoadingRow` |
| Jujutsu | `pages/source_control/jj_panel.zig:476` `draw_bare_notice` | `EmptyState`, `.compact` |
| Pull requests | `pages/source_control/pull_requests_view.zig:99` `notice`, `:433` `summary` | `EmptyState` with two actions; `LoadingRow` |
| Profiler | `pages/profiler/profiler_view.zig:601` `draw_empty` | `EmptyState`; `LoadingRow` |
| Breadcrumb | `layouts/shell/crumb_menu.zig:353` | `.state = .loading` of `PopoverList` |

## Meter

Old form: a track and a fill on a canvas.

```zig
try progress.progress_bar(ctx, @src(), 0.7, .{
    .tag = "meter",
    .tone = .warning,
    .track = .medium,
    .tick = 0.5,
});
```

Application code calls `titan.progress_bar`. The value and the tick are shares from 0 to 1. The tick
follows the width of the track in the same frame. Write the value as text beside the bar (D6).

| Page | Where |
|---|---|
| Status bar | `layouts/status/status.zig:1526` `draw_cost_bar` |
| Usage | `pages/usage/usage_view.zig:185` `draw_meter`, `:341` `draw_bar` |

`pages/usage/UsagePage.zig:1396` `draw_share_bar` has several segments with a pointer target each.
It is one piece, not a copy, and stays.

## Stat tile

Old form: a bordered box with a name, a value and a note.

```zig
try components.StatTile.show(ctx, @src(), "Turns", "128", .{ .detail = "today" });
```

`.tone` colors the value and `.width` sets the share of the row.

| Page | Where |
|---|---|
| Profiler | `pages/profiler/profiler_view.zig:629` `draw_tiles` |

## Status dot

Old form: a filled box or a `●` label with a color only.

```zig
try components.StatusDot.show(ctx, @src(), .success, "Running", .{ .text = true });
```

Without `.text = true` the name shows in a tooltip. Use the `.status` lead for a dot in a list row.

| Page | Where |
|---|---|
| Profiler | `pages/profiler/profiler_view.zig:1325` `draw_dot` |
| Shell | `layouts/shell/frame_layout.zig:814` `dot` |
| Chat | `pages/chat/timeline/timeline_view.zig:11503` `working_dot`; keep its pulse until the user decides |

## Chip

Old form: a rounded box with an icon, a cut name and a remove button.

```zig
_ = try components.Tag.draw(ctx, @src(), LONG, .{
    .tag = "chip",
    .file_icon = command.FileIcon.from_path(LONG),
    .cut = true,
    .remove_tag = "chip_remove",
});
_ = try components.Tag.draw(ctx, @src(), "main", .{
    .icon = .git_branch,
    .removable = false,
});
```

A chip can be removed by default. With `.cut = true` a long name is cut and its tooltip has the full
text. The result has `clicked` and `removed`. The upload and attachment cards (A3, A4, A5) are not
chips: do not change them.

| Page | Where |
|---|---|
| Ask card | `pages/chat/ask/ask_card.zig:2322` `draw_chip` |
| Chat | `pages/chat/timeline/timeline_layout.zig:545` `draw_image_chips` |
| Composer | `pages/chat/composer/mention_chips.zig:613` `draw_chip`: already `Tag`, the model to follow |

## Popover list

Old form: a card with rows, each with `interact` and `.tab = null`, and keys read by the page.

```zig
const anchor = ctx.find_tag("opener") orelse return;
const items = [_]PopoverList.Item{
    .{ .kind = .heading, .label = "Open" },
    .{ .label = "Alpha", .tag = "alpha", .detail = "2 min ago" },
    .{ .label = "Beta", .tag = "beta", .checked = true, .actions = &.{
        .{ .icon = .close, .label = "Remove", .tag = "remove" },
    } },
    .{ .kind = .rule },
    .{ .label = "Gamma", .disabled = true },
};
const result = try PopoverList.show(ctx, @src(), anchor, &story.open, &items, .{
    .tag = "choices",
    .state = .{ .empty = "No sessions" },
});
if (result.picked) |index| story.picked = index;
if (result.action) |action| story.removed = action.item;
```

- `anchor` is the control that opens the list: the list gives the focus back to it. Call `show` in
  each frame, also when `open` is false.
- The list is one Tab stop. Up, Down, Home, End and typed letters move; Enter picks and closes;
  Delete fires the first action of the row; Escape and a press outside close.
- The loading, failed and empty states show when `items` is empty.
- A list has at most `PopoverList.ITEMS_MAX` items.
- Use `Menu` for commands with shortcuts or submenus, and `Popover` for free content.

| Page | Where |
|---|---|
| Breadcrumb | `layouts/shell/crumb_menu.zig:319` and `:373` `draw_subagents`, `:456` and `:483` `draw_project` |
| Skills (A10) | `pages/chat/composer/skills_menu.zig:245` `draw_card`: the list of loaded skills; the submenu stays a `Menu` |
| Mentions | `pages/chat/composer/mention_chips.zig:995` `draw_nav_chooser` |
| Access and model | `layouts/overlays/palette.zig:1750` `draw_access_popup`, `:1669` `draw_model_popup` when it has no search |

A popover with free content (usage `layouts/status/status_more.zig:769`, payload `:980`, cost
`layouts/status/status.zig:1487`, context `:1203`, `pages/usage/usage_view.zig:279`) uses
`Popover.new()...begin` and `end` in place of its own card.

## Rename field

Old form: an editor that the page draws and whose keys the page reads.

```zig
const response = try components.RenameField.show(ctx, @src(), &name, .{
    .label = "Name of the terminal",
    .tag = "rename",
});
if (response != .editing) story.renaming = false;
```

`name` is a `TextField.TextBuffer`. The field takes the focus and selects the name. The response is
`.editing`, `.commit` (Enter or a press elsewhere) or `.cancel` (Escape). Set `.role` to the role
of the label that the field replaces.

| Page | Where |
|---|---|
| Sidebar | `layouts/sidebar/sidebar.zig:3742` `side_rename_field` |
| Settings | `pages/settings/SubagentProfiles.zig:396` `rename_row` |

## Card

Old form: a box with a fill, a border and the radius `.card`.

```zig
_ = try components.Card.new().tag("card").variant(.filled).padding(.lg).width(.grow)
    .begin(ctx, @src());
defer components.Card.end(ctx);
```

`.padding` has the default `.md` and `.gap` the default `.sm`. Do not put a card in a card (D2).

| Page | Where |
|---|---|
| Profiler | `pages/profiler/profiler_view.zig:731` `draw_strip`, `:804` `draw_timeline`, `:1090` `draw_plot`, `:1523` `draw_info` |
| Workflow | `pages/chat/timeline/workflow_opening.zig:453` `draw`, `:730` `draw_script_preview` |
| Chat | `pages/chat/timeline/timeline_view.zig:8334` `draw_output_box`, `:11578` `draw_card`; `pages/chat/Continuation.zig:136` |
| Start | `pages/start/start_view.zig:800` `draw_start_phase_banner`, `:822` `draw_worktree_form` |
| Git | `pages/source_control/git_panel.zig:1826` `draw_worktrees_tab` |
| Settings | `pages/settings/settings_window.zig:850` `restore_confirm` |
| Diff | `pages/diff/diff_body.zig:859` `draw_comment_box` |

The frames of the shell (`layouts/shell/frame_layout.zig:713` `card_begin`, `:758`, `:770`) are the
regions of the window, not cards. They stay.

## Small button

| Page | Where | New |
|---|---|---|
| Chat | `pages/chat/timeline/timeline_view.zig:11428` `text_button` | `Button`, `.variant = .subtle`, `.size = .compact` |
| Chat | `pages/chat/timeline/timeline_view.zig:9863` `icon_button_face` | `IconButton` |
| Sidebar | `layouts/sidebar/sidebar.zig:4265` `side_target_button` | `IconButton` |

When a row must read the button before it draws, give the result of `element.interact` in
`.interaction` of the button.
