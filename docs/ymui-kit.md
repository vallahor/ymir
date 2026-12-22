# Titan reusable components (migrated from ymui kit)

The legacy `ui/ymui/titan/` folder and `ui/ymui/titan/components.zig` have moved into `ui/ymui/titan/`
(WP9). For the design-system API and current catalog see [docs/titan/components.md](titan/components.md)
and [docs/titan/api-index.md](titan/api-index.md). Every screen in `ui/app/` imports `titan` (L3)
and `ui/app/components/` (L4) only, never `ymui` directly (`zig build layer_check`). The element
API under Titan is in [ymui-elements.md](ymui-elements.md).

## Rules

- One file per component under `ui/ymui/titan/{controls,overlays,containers,shell,content,layout}/<name>.zig`.
  Re-export it from that folder's `root.zig`, `ui/ymui/titan/components.zig`, and
  `ui/ymui/titan/root.zig` as `titan.<Name>` (and refresh `docs/titan/api-index.md` via
  `zig build titan_index`). `ui/ymui/titan/` is deleted and `ui/ymui/root.zig` holds L1 core only.
- An element component is a function that returns an `elements.Element`: a preset `div()`, or a
  `widget` with its own `lower`. Its chain is the `Element` chain, so layout, paint, `tag`,
  `tooltip` and `on_click` apply to it.
- A begin/end component is a value with chained setters and a `begin`/`end` pair or a `show`
  call (`Card`, `Collapsible`, `PageColumn`, `SettingsRow`, `SectionHeader`, `EmptyState`,
  `SettingsPage`).
- Many element components also have a begin/end form for screens that are not converted yet:
  `draw`, `button`, `put`, `put_w`, `put_h`. Both forms share one implementation.
- A component allocates nothing. The nodes and slots of the frame `Window` hold it.
- A component draws with `ymui.elements` and theme tokens. It does not wrap an old widget. When
  it replaces an old widget or a copy drawn by hand, all callers move and the old code goes.
- Menu and list rows keep a vertical gap (`metrics.Space.menu_row_gap`: 2 logical px in pixels,
  0 in cells) between adjacent rows. Hover and selected fills are rounded boxes (`.round`)
  inset from every popover or card edge by `metrics.Space.menu_hover_inset` (4 logical px in
  pixels, 1 cell in cells). A row fill never touches its neighbor row or the popover edge.
- Pixels stay the same on pure refactors. `ui/app/testdata` and the goldens do not change without
  a deliberate visual change. Check each converted call site with the frame record of the old
  and the new code (s1 and s2, rest and hover).

## How to count uses

The use counts below come from base `d1110e66`. They count calls `<Name>.<fn>(` in the non-test
files of `ui/app`:

```sh
n=Button; git grep -n -E "(^|[^A-Za-z0-9_])$n\.[a-z_]+\(" -- 'ui/app/*.zig' ':!*_test.zig' | wc -l
```

"Gallery" is the place that shows the component: `ui/ymui/titan/gallery/ComponentsPage.zig`
(element components) or `ui/ymui/titan/gallery/gallery_kit.zig` (begin/end components).

## Summary

| Component | File | Gallery | ui/app uses |
|---|---|---|---|
| `Button` | kit/button.zig | ComponentsPage.zig:120 | 204 |
| `IconButton` | kit/icon_button.zig | ComponentsPage.zig:214, 279, 281 | 44 |
| `Spinner` | kit/spinner.zig | ComponentsPage.zig:325 | 3 |
| `Badge` | kit/badge.zig | ComponentsPage.zig:321 | 1 |
| `Tag` | kit/tag.zig | ComponentsPage.zig:323 | 2 |
| `Toggle` | kit/toggle.zig | ComponentsPage.zig:326 | 30 |
| `Clipboard` | kit/clipboard.zig | ComponentsPage.zig:328 | 17 |
| `KeyHint` | kit/key_hint.zig | ComponentsPage.zig:227 | 1 |
| `OptionRow` | kit/option_row.zig | ComponentsPage.zig:205 | 1 |
| `ChoiceRow` | kit/choice_row.zig | ComponentsPage.zig section_kit | 4 |
| `SideRow` | kit/side_row.zig | ComponentsPage.zig:236, 241, 247 | 21 |
| `TextLine` | kit/text_line.zig | ComponentsPage.zig:252 | 5 |
| `ShimmerLabel` | kit/shimmer_label.zig | ComponentsPage.zig:254 | 3 |
| `TabBody` | kit/tab_body.zig | ComponentsPage.zig section_kit | 6 |
| `Tab` | kit/Tab.zig | ComponentsPage.zig section_kit | 7 |
| `FoldEntry` | kit/fold_entry.zig | ComponentsPage.zig section_kit | 10 |
| `Select` | kit/select.zig | ComponentsPage.zig:360 | 17 |
| `Segmented` | kit/segmented.zig | ComponentsPage.zig section_kit_status | 13 |
| `NumberInput` | kit/number_input.zig | ComponentsPage.zig:363, gallery_kit.zig:428 | 3 |
| `TextField` | kit/text_field.zig | ComponentsPage.zig:481 | 22 |
| `Editor` | kit/editor.zig | ComponentsPage.zig:496, Wave7Editing.zig:58 | 4 |
| `IconTile` | kit/icon_tile.zig | ComponentsPage.zig:210, 230 | 11 |
| `Gap` | kit/gap.zig | ComponentsPage.zig:212 | 63 |
| `Rule` | kit/rule.zig | ComponentsPage.zig:234 | 7 |
| `Chevron` | kit/chevron.zig | ComponentsPage.zig:223 | 11 |
| `Card` | kit/card.zig | gallery_kit.zig:1737 | 0 |
| `ScrollArea` | kit/ScrollArea.zig | ComponentsPage.zig:528, gallery_kit.zig:1853 | 6 |
| `List` | kit/List.zig | ComponentsPage.zig:493, 520 | 0 |
| `MeasuredList` | kit/MeasuredList.zig | none | 0 |
| `RaisedCard` | kit/raised_card.zig | ComponentsPage.zig:197 | 5 |
| `CenterRow` | kit/center_row.zig | ComponentsPage.zig:197 | 20 |
| `ButtonBar` | kit/button_bar.zig | ComponentsPage.zig:206 | 2 |
| `Collapsible` | kit/collapsible.zig | gallery_kit.zig:1860 | 0 |
| `Tabs` | kit/tabs.zig | ComponentsPage.zig:431 | 0 |
| `EmptyState` | kit/empty_state.zig | gallery_kit.zig:1575 | 12 |
| `SettingsRow` | kit/settings_row.zig | gallery_kit.zig:290 | 182 |
| `SettingsRow.child` | kit/settings_row.zig | gallery_kit.zig:306 | 2 |
| `SettingsPage` | kit/settings_page.zig | gallery_kit.zig:2427 | 1 |
| `PageColumn` | kit/page_column.zig | gallery_kit.zig:285 | 18 |
| `SectionHeader` | kit/section_header.zig | gallery_kit.zig:288 | 23 |
| `FoldSummary` | kit/fold_summary.zig | ComponentsPage.zig:199, 218 | 2 |
| `TextLink` | kit/text_link.zig | ComponentsPage.zig:220 | 3 |
| `DiffStat` | kit/diff_stat.zig | ComponentsPage.zig:266 | 20 |
| `ListRow` | kit/list_row.zig | ComponentsPage.zig:286 | 1 |
| `Markdown` | kit/markdown.zig | ComponentsPage.zig section_markdown | 4 |
| `OverlayBar` | kit/overlay_bar.zig | ComponentsPage.zig section_kit_status | 9 |
| `Picker` | kit/picker.zig | ComponentsPage.zig:283 | 2 |
| `ToastCard` | kit/toast_card.zig | none | 5 |
| `ToastHost` | kit/toast_host.zig | ComponentsPage.zig section_overlays_tabs, gallery_kit.zig:1202 | 1 |
| `Tooltip` | kit/tooltip.zig | ComponentsPage.zig section_icon_buttons, gallery_kit.zig:1248 | 51 |
| `Popover` | kit/popover.zig | ComponentsPage.zig:516, gallery_kit.zig:1224 | 0 |
| `Dialog` | kit/dialog.zig | ComponentsPage.zig section_overlays_tabs, gallery_kit.zig:1131 | 5 |
| `DialogHeader` | kit/dialog_header.zig | ComponentsPage.zig section_kit | 6 |
| `EditMenu` | kit/edit_menu.zig | ComponentsPage.zig section_kit_status | 3 |
| `Menu` | kit/menu.zig | ComponentsPage.zig section_overlays_tabs, gallery_kit.zig | 6 |
| `ContextMenu` | kit/context_menu.zig | ComponentsPage.zig section_kit_status, gallery_kit.zig | 2 |

`ToastCard` has no gallery entry yet.

## Controls

### Button

A text button with a leading and a trailing icon and a loading spinner. Sizes: compact 18,
default 22, medium 28, large 32 (`metrics.ControlSize`).

- Chain: `Button.new(name)` (or `primary`, `secondary`, `subtle`, `danger`, `link`), then
  `.label`, `.icon`, `.trailing_icon`, `.size`, `.variant` (`Button.Variant`), `.loading`,
  `.selected`, `.disabled`, `.w_full`, `.tooltip`, `.on_click`.
- Begin/end: `Button.draw(ctx, @src(), text, Button.Options)` returns true when it fired;
  `Button.wide` is the toolbar inset.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:120
.child(Button.new("b_xs").tag("comp_b_xs").label("Compact 18").size(.xs))
// ui/app/layouts/overlays/CleanupDialog.zig:699
return ymui.Button.draw(ctx, @src(), label, .{
```

### IconButton

A square button with one icon, an optional tooltip and a loading spinner. The shape
(`IconButton.Shape`) selects the box:

- `IconButton.new(name, icon)`: `.control`, as high as the control `size`.
- `IconButton.fixed(name, icon, side)`: `.fixed`, an exact side (a toolbar control).
- `IconButton.row(name, icon, side)`: `.row`, the action of a list row. No fill at rest, a faint
  icon that turns to text on hover and to the success color while selected.
- `IconButton.action(name, icon, side)`: `.action`, a round action shown on a row under the
  pointer. A muted icon at rest, a strong icon on the hover fill, no tab stop, the tooltip above.
- Chain: `.size`, `.variant`, `.icon_size`, `.accessible_label`, `.tooltip`, `.selected`,
  `.disabled`, `.loading`, `.spin`, `.no_tab_stop`, `.on_click`.
- Begin/end: `IconButton.button(ctx, @src(), icon, IconButton.Options)` with `.shape` and `.side`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:214
.child(IconButton.action("comp_kit_pin", .oct_pin, 24).tooltip("Pin"))
// ui/app/layouts/sidebar/sidebar.zig:2229-2235
const pin_look: kit.IconButton.Options = .{
    .shape = .action,
    .side = side,
    .tag = "project_pin",
    .tooltip_text = pin_tip,
};
if (try kit.IconButton.button(ctx, @src(), .oct_pin, pin_look)) {
```

### Spinner

The loader circle that turns. It takes no events and no tab stop. `Spinner.face` is the one
turning face: the loading state of `Button` and `IconButton` and a spinning `Icon` draw it too.

- Chain: `Spinner.new(name)`, `.size`, `.disabled`. Begin/end: `Spinner.draw(ctx, @src(), options)`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:271
.child(Spinner.new("comp_kit_spinner").size(.md).tag("comp_kit_spinner"))
```

### Toggle

A switch with a label. A click, Enter or Space flips it.

- Chain: `Toggle.new(name)`, `.label`, `.selected(on)`, `.disabled`, `.on_click` (the listener
  flips the state).
- Begin/end: `Toggle.draw(ctx, @src(), label, &on, Toggle.Options)` flips `on` and returns true
  when it flipped.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:272
.child(Toggle.new("comp_kit_toggle").label("Wrap").selected(true)
// ui/app/services/CodeChecks.zig:304
if (try ymui.Toggle.draw(ctx, @src(), "", &on, .{
```

### Markdown

Shared Markdown renderer for chat replies, thinking bodies, documents and dialogs. Parses
with `ymui.markdown` (single parser) and renders headings, paragraphs, inline spans (bold,
italic, strikethrough, inline code chips, file path chips, links), lists (bullets, ordered,
tasks), quotes, rules, code fences with kit `Clipboard`, and aligned tables.

- Element: `Markdown.new(source)` or `Markdown.with_options(source, options)`.
- Begin/end and virtualized blocks: `Markdown.draw`, `Markdown.begin_body`,
  `Markdown.draw_heading`, `Markdown.draw_inline`, `Markdown.draw_quote`,
  `Markdown.draw_list_item`, `Markdown.draw_rule`, `Markdown.draw_code_line`,
  `Markdown.begin_fence_card`, `Markdown.draw_fence_header`, `Markdown.begin_table_card`,
  `Markdown.draw_table_copy_bar`.
- Scrollable document: `Markdown.Document` (`set_source`, `draw`, `take_web_url`, `take_source`,
  `DocumentOptions`, `FencePlugin`, `PathCheck`) lays out blocks once per `(source, width, scale)`
  and draws only the visible window with selection and plain-text copy.
- Modes: `.chat` (reply/thinking) and `.document` (file preview).

```zig
.child(Markdown.new(MARKDOWN_SAMPLE).tag("comp_kit_markdown"))
```

### Clipboard

A copy button. A click, Enter or Space copies the value and shows the check or "Copied" for
`Clipboard.FEEDBACK_MS` (1500 ms). The UI owns the feedback, not the caller, and tags every
instance with `Clipboard.COMPONENT_TAG` (`"clipboard"`).

- Chain: `Clipboard.new(value)`, `Clipboard.action(value, label)`, `.tag`, `.tooltip`.
- Begin/end: `Clipboard.draw` (`Look`: `.control`, `.action_text`, `.inline_text`, `.plain_icon`;
  `Feedback`: `.replace`, `.beside_before`, `.beside_after`).

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:274
.child(Clipboard.new("ui/ymui/titan/components.zig").tag("comp_kit_copy")),
```

### Picker

A picker trigger: its text and a chevron on the subtle look. A click opens the caller's menu.
The small role takes the caption face.

- Chain: `Picker.new(name)`, `.label`, `.max_w`, `.text_role`, `.h`, `.no_tab_stop`, `.on_click`.

```zig
// ui/app/pages/diff/diff_view.zig:1949-1950
row = row.child(Picker.new("source").tag("source").label(pass.source).no_tab_stop()
    .h(.{ .fixed = sizes.label_button }).on_click(cx.listener(toggle_source_menu)));
```

### TextLink

A small text button (Show more, Show less): muted text, strong text on a raised fill under the
pointer.

- Chain: `TextLink.new(label_element)`, `.tag`, `.on_click`.

```zig
// ui/app/layouts/sidebar/sidebar.zig:2114
links = links.child(kit.TextLink.new(text).tag("show_more").on_click(more));
```

### Select

A dropdown that picks one item of a list, or many with `multiple`; `.filter` makes it a
combobox. Its popover card pads `.menu_hover_inset` and parts rows by `.menu_row_gap` with
rounded hover/selection fills. A pick calls `on_change` with the index (`cx.event()` `.picked`).

- Chain: `Select.new(&selected, items)`, `.multiple`, `.filter`, `.value_label`, `.value_color`,
  `.full_width`, `.tab_navigates`, `.show(ctx, src)`, or `.element()` with `.on_change`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:360
.child(Select.new(&page.kit_select, &SELECT_LABELS).element().tag("comp_kit_select")
```

### NumberInput

A numeric field between `−` and `+` step buttons. Enter or focus loss parses, clamps, and formats
the text; Up/Down and PageUp/PageDown step the value; Escape restores valid text; a codec formats
and parses units such as `"10 s"` or `"100%"`.

- Chain: `NumberInput.new(key).value(&v).min(...).max(...).step(...).codec(...).tag("name").show(ctx, src)`.
- Part tags: `TAG.less`, `TAG.field`, `TAG.more`.

```zig
// ui/app/pages/settings/SettingsPages.zig:650
ymui.NumberInput.new(.none).value(&seconds).min(1).max(FULL_DELAY_MAX_S).step(1)
    .codec(SECONDS_CODEC).label("Full access highlight duration").tag("full_delay").show(ctx, @src())
```

### Segmented

One choice of a few short options in a frame, all visible. The frame is one tab stop with a
focus ring after Tab; Left and Right move the choice to the next enabled option and stop at the
ends; a click on an enabled option chooses it. The frame is a `segmented` named by
`.accessible_label`; each option is a `choice` named by its label.

- Chain: `Segmented.new(&selected, items)`, `.key`, `.tag`, `.disabled`, `.tab_index`,
  `.accessible_label`, `.disabled_items`, `.show(ctx, src)` (true when the choice changed), or
  `.element()` with `.on_change` (`cx.event()` `.picked`).
- Part tags: `TAG.N` for option N.

```zig
// ui/app/pages/settings/SettingsPages.zig:496
ymui.Segmented.new(&send_idx, &send_labels)
    .tag("set_send")
    .accessible_label("Send with")
    .show(ctx, @src())
```

### TextField

One-line text field built on chained elements. Supports caret, selection (mouse drag,
Shift+arrows, double-click word, triple-click line), clipboard copy/cut/paste, undo/redo, IME
composition (underlined preedit and commit), placeholder, disabled, read-only, invalid border,
Tab-only focus ring, password masking with reveal, clear button, and max length.

- Chain: `TextField.new(key).value(&buffer)`, `.label`, `.tag`, `.placeholder`,
  `.placeholder_focused`, `.role`, `.type_style`, `.enter`, `.escape`, `.focus`, `.width`,
  `.height`, `.embedded`, `.embedded_padding`, `.fill`, `.disabled`, `.read_only`,
  `.presentation`, `.clear_button`, `.invalid`, `.max_length`, `.tab_index`, `.undo`,
  `.word_scope`, `.paste_hook`, `.drop_hook`, `.show(ctx, src)` (returns `TextField.Result`), or
  `.element()` with `.on_change` and `.on_submit`.

```zig
// ui/app/layouts/overlays/InstallSkills.zig:330
const input = try ymui.TextField.new(.none).value(&buffer)
    .tag("skill_install_path")
    .label("Skill folder path or git link")
    .placeholder("https://github.com/owner/repo, or /path/to/folder")
    .enter(.submit)
    .show(ctx, @src());
```

### Editor

Multi-line text and code editor built on chained elements. Shares the `TextField` editing engine
and adds soft wrapping, vertical scrolling, auto-grow, character counter, history keys, inline
chips, and code-editor mode (`Editor.draw_code`: line numbers, current-line highlight, syntax
spans, folds, decorations, and Find bar).

- Chain: `Editor.new(key).value(&buffer)`, `.lines`, `.wrap_width`, `.min_line_height`,
  `.auto_grow`, `.counter`, `.history_keys`, `.chips`, `.chip_hook`, `.paste_hook`, `.drop_hook`,
  `.word_scope`, `.undo`, `.max_length`, `.code`, `.enter`, `.escape`, `.placeholder`,
  `.placeholder_focused`, `.embedded`, `.embedded_padding`, `.fill`, `.width`, `.height`,
  `.role`, `.type_style`, `.label`, `.tag`, `.disabled`, `.read_only`, `.invalid`, `.focus`,
  `.tab_index`, `.show(ctx, src)`, or `.element()` with `.on_change` and `.on_submit`.

```zig
// ui/app/pages/diff/diff_body.zig:408
_ = try ymui.Editor.new(.none).value(&buffer)
    .tag("diff_comment")
    .placeholder("Add a comment…")
    .lines(2)
    .height(.grow)
    .show(ctx, @src());
```

## Status marks

### Badge

A pill with a short status text and a tone (`.neutral`, `.success`, `.danger`, ...).
`.neutral` has the chip look. No
events, no tab stop.

- Chain: `Badge.new(text, tone)`. Begin/end: `Badge.draw(ctx, @src(), text, Badge.Options)`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:321
.child(Badge.new("Online", .success).tag("comp_kit_badge"))
// ui/app/pages/chat/ask/ask_card.zig:1617
try ymui.Badge.draw(ctx, @src(), TEXT_RECOMMENDED, .{
```

### Tag

A chip with a short label, optional tone, optional close button and optional click action. It
replaces `badge.tag`.

- Chain: `Tag.new(text, tone)` (closable), `Tag.closable(text, Tag.ElementOptions)`,
  `Tag.chip(name, text)` (clickable chip without close button).
- Begin/end: `Tag.draw(ctx, @src(), text, Tag.Options)` returns `Tag.Result` (`id`, `clicked`,
  `removed`); `Tag.remove_id` gives the close button's focus target.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:323
.child(Tag.new("Zig", .accent).tag("comp_kit_tag"))
// ui/app/pages/chat/composer/mention_chips.zig:483
const res = try ymui.Tag.draw(ctx, src, label, .{
```

### KeyHint

A key name in a small cap (a digit, Enter, Cmd+K): the chip look with mono text. It replaces
`badge.kbd` and `Kbd`.

- Chain: `KeyHint.new(name)`, `.disabled` (faint). Begin/end: `KeyHint.put(ctx, @src(), name, look)`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:227
.child(KeyHint.new("Cmd+K"))
// ui/app/pages/chat/ask/ask_card.zig:1714
try titan.components.KeyHint.put(ctx, @src(), DIGITS[count..][0..1], .{});
```

### DiffStat

A change count: `+N` in the add color and `-M` in the remove color, in few letters (1.2k). A
zero total does not show. `DiffStat.signed` and `DiffStat.compact_count` give the same text
for a width.

- Chain: `DiffStat.new(add, del, gap)`.

```zig
// ui/app/pages/diff/diff_view.zig:1954
const stat = DiffStat.new(pass.totals.add, pass.totals.del, m.gap(.sm));
```

### FoldSummary

The tail of a folded group: a dot in the color of its most urgent row and the count of its rows.

- Chain: `FoldSummary.new(dot, count)`. Begin/end: `FoldSummary.put`.

```zig
// ui/app/layouts/sidebar/sidebar.zig:2250
try row.lower(ctx, kit.FoldSummary.new(dot, head.sessions));
```

### ShimmerLabel

A one-line caption with a light band that sweeps across it, the verb of a running step. A null
band gives a still caption. Muted and `.ui` unless `text_color` and `text_role` change them.

- Chain: `ShimmerLabel.new(text, sweep)`.

```zig
// ui/app/pages/chat/timeline/timeline_view.zig:4221
.child(kit.ShimmerLabel.new(caption, live_sweep(ctx, step))));
```

## Layout pieces

### Gap

An empty box of a fixed size that keeps two siblings apart. Gap 0 gives no box.

- Chain: `Gap.w(width)`, `Gap.h(height)`. Begin/end: `Gap.put_w`, `Gap.put_h`.

```zig
// ui/app/layouts/sidebar/sidebar.zig:2220
try row.lower(ctx, kit.Gap.w(@as(f32, @floatFromInt(head.depth)) * sizes.icon_tile));
// ui/app/pages/files/files_view.zig:341
try kit.Gap.put_w(ctx, @src(), indent);
```

### Rule

A line in the border color, across a column (`h`) or down a row (`v`). `Rule.hairline(ctx)` is
one pixel in pixels and none in cells.

- Chain: `Rule.h(thickness)`, `Rule.v(thickness)`. Begin/end: `Rule.put_h`, `Rule.put_v`.

```zig
// ui/app/layouts/shell/crumb_menu.zig:313
try titan.components.Rule.put_h(ctx, @src(), titan.components.Rule.hairline(ctx));
```

### CenterRow

A full-width row whose items sit on one center line, xs apart.

- Chain: `CenterRow.new()`, then `.child(...)`.

```zig
// ui/app/pages/source_control/git_panel.zig:1048
const row = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new().at(@src()));
```

### ButtonBar

A full-width row whose items sit sm apart in its middle, on both axes.

- Chain: `ButtonBar.new()`, then `.child(...)` or a `begin` with the buttons.

```zig
// ui/app/pages/start/start_view.zig:136
var starts = try inner.begin(ctx, kit.ButtonBar.new().at(@src()));
```

### TextLine

A line of a fixed height across its parent, with one text centered on its cross axis.

- Chain: `TextLine.new(text_element, height)`, `.overflow_x_hidden`, padding.

```zig
// ui/app/layouts/overlays/palette.zig:1569
.child(TextLine.new(name, line_height).overflow_x_hidden())
```

### IconTile

A fixed square with one icon in its middle: the leading or trailing mark of a list row. The
color comes from `text_color` (`.text` without one), the glyph size from `icon_size`
(`.medium` without one).

- Chain: `IconTile.new(icon, side)`, `IconTile.inked(icon, side, rgba)`, `IconTile.lane(icon)`
  (as tall as its row, the leading mark of a timeline row). Begin/end: `IconTile.put`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:210
.child(IconTile.new(.oct_folder, 20).text_color(.muted))
// ui/app/layouts/sidebar/sidebar.zig:1880
try kit.IconTile.put(ctx, @src(), .oct_search, sizes.icon_tile, color, null);
```

### Chevron

The mark of a fold: down while open, right while closed, muted unless given a color.
`Chevron.icon_in(.lucide or .octicon, open)` gives the icon only.

- Chain: `Chevron.new(open)` (an `Icon` element). Begin/end: `Chevron.put(ctx, @src(), open, look)`.

```zig
// ui/app/pages/diff/diff_view.zig:2413
.child(icon_cell(pixels, titan.components.Chevron.new(file.open), sizes.row_icon))
// ui/app/pages/chat/ask/ask_card.zig:1090
try titan.components.Chevron.put(ctx, @src(), !card.collapsed, .{ .tag = "ask_fold" });
```

## Rows

### SideRow

A row of a sidebar list (a project header, a session, a worker). It shows a pill under the
pointer and on the selected row. The caller reads the row's input first (`element.interact`),
so an action in the row takes its click before the row.

- Chain: `SideRow.new(id, hit, look)`, `SideRow.header(id, hit, look)`, children
  `SideRow.icon(icon, side, color)`, `SideRow.label(text, role, color)`,
  `SideRow.meta(text, color)`. `SideRow.right_press(ctx, hit)` is the hook of the row's menu.

```zig
// ui/app/layouts/sidebar/sidebar.zig:2269-2272
var row = kit.SideRow.header(id, hit, .{ .height = sizes.folder, .hot = hit.hovered })
    .tag("project_loose").border(drop_line_border(show_drop)).border_color(.accent)
    .child(kit.SideRow.icon(.archive, sizes.icon_tile, archive_color))
    .child(kit.SideRow.label("No Project", .ui, name_color));
```

### ListRow

A list row that holds other elements: the fill, size and insets of its layout methods, a bar on
its leading edge under the pointer (in pixels) and a click of its own. A press on a child
control is the control's.

- Chain: `ListRow.new()`, `.key`, `.h`, `.px`, `.bg`, `.child`, `.on_click`.

```zig
// ui/app/pages/diff/diff_view.zig:2398
var row = ListRow.new().key(index).tag(frame_tag(window, "file", index))
```

### OverlayBar

The sideways scrollbar of a box whose lines are wider than its view: a thin thumb over the
bottom of the box. It floats, so the box keeps its height with or without the bar. It shows
while the box is hovered (`shown`), the bar itself is hovered or its thumb held, and fades
out over 200 ms after the pointer leaves or a scroll. The caller owns the content and the
offset; the bar reads the sideways wheel (Shift + wheel too) and the thumb drag. A list ends
its rows `OverlayBar.band_height(ctx)` above the box's bottom, so the bar covers no row text.
Tool output, the Diff view and the file preview use it.

- Begin/end: `bar.wheel(ctx, target)`, `OverlayBar.drag(&grab, ctx, id, box, &bar)`,
  `OverlayBar.draw(ctx, id, tag, box, shown, bar)`.

```zig
// ui/app/pages/files/files_view.zig draw_lines
bar.wheel(ctx, target);
kit.OverlayBar.drag(&files.bar_grab, ctx, bar_id, visible, &bar);
try kit.OverlayBar.draw(ctx, bar_id, "file_hbar", visible, shown, bar);
```

### EditMenu

The right-click edit menu of a text surface: a card that opens at the press point. When the
card does not fit to the right or below, it ends at the point instead; when neither fits, it
moves inside the window. The caller gives the rows (Cut, Copy, Paste, Select All and its own
rows) and runs the picked row. The menu owns its place, its card (`.menu_hover_inset` padding, `.menu_row_gap` between rows)
and its dismissal: Escape, a press outside the card or a lost focus closes it. The prompt, the
settings fields and the terminal use it.

- Begin/end: `menu.open_at(point)` on the right press, `menu.take_input(ctx)` while open,
  `menu.draw(ctx, src, tag, rows)` returns the index of the picked row.

```zig
// ui/app/layouts/overlays/field_menu.zig draw_menu
const index = try menu.draw(ctx, @src(), tag, menu_rows(prompt, enabled, &rows)) orelse
    return null;
```

### Menu

An action menu anchored to a control: rows, separators, check and radio items, shortcut hints
and submenus (`Item.parent`), each pane a card in the popup layer. Each card pads
`.menu_hover_inset` and parts rows by `.menu_row_gap` (rule A11). The caller owns `open`.

- Keys: Up and Down move with wrap, Home and End go to the ends, typed letters move to the next
  row that starts with them, Enter or Space picks, Right opens a submenu, Left closes it, Escape
  closes the deepest pane, Tab closes the menu. Disabled rows and separators are skipped. A close
  returns the focus to the control that opened the menu.
- `Item`: `.label`, `.shortcut`, `.tag`, `.kind` (`.action`, `.separator`, `.checked`, `.radio`,
  `.submenu`), `.disabled`, `.parent`, `.tip` (a tooltip beside the row, also the reason of a
  disabled row), `.icon` (the mark column of an action row).
- Chain: `Menu.new()`, then `.key`, `.tag` (the root card), `.disabled`, `.tab_index`, `.side`,
  `.width`, `.origin`.
- Begin/end: `.show(ctx, src, anchor, &open, items)` every frame, also when closed; it returns
  `Menu.Result` (`opened`, `closed`, `picked`: the item index). `.dropdown(ctx, src, label,
  &open, items, options)` is a primary button with a caret that opens the menu.
- Element: `.element(name, &open, trigger, items)` with `.on_pick` and `.on_close`.

```zig
// ui/app/pages/files/files_view.zig draw_menu
const result = try ymui.Menu.new().tag("files_menu")
    .show(ctx, @src(), anchor, &shown, MENU_ITEMS);
```

### ContextMenu

A `Menu` that a right press or Shift+F10 on a target opens: at the press point with no row lit
(Down lights the first row), or at the target center with the first row lit for Shift+F10. A
caller that takes the right press itself opens it with `.at(point)` and its own `open`.

- Chain: `ContextMenu.new()`, then `.key`, `.tag`, `.disabled`, `.width`, `.at`.
- Begin/end: `.show(ctx, src, target, &open, items)` every frame, also when closed; `.none` as
  the target opens it only at the `.at` point.

```zig
// ui/app/layouts/overlays/ctx_menu.zig CtxMenu.show
const result = try ymui.ContextMenu.new().tag("ctx_menu").at(menu.at)
    .show(ctx, @src(), .none, &open, rows[0..items.len]);
```

### OptionRow

One answer choice of a question card: the key hint, the label and the description. A picked or
keyed row fills in `.selection` and a row under the pointer fills in `.hover`, both as rounded
boxes (`.round`) inside a container padded by `.menu_hover_inset` with `.menu_row_gap`. The row
is a div:
`Tree.begin` keeps it open for the caller's chips and badges.

- Chain: `OptionRow.new(OptionRow.Look)`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:205
.child(OptionRow.new(.{ .hint = "1", .label = "SQLite", .description = "a file" }))
// ui/app/pages/chat/ask/ask_card.zig:1598
var row = try tree.begin(ctx, titan.components.OptionRow.new(.{
```

### ChoiceRow

One choice of an anchored menu: a full-width row of a fixed height, its content centered on one
line and clipped at the right. The row under the pointer fills in `.hover` and the keyboard's
row fills in `.selection` as rounded boxes (`.round`); the pointer wins. Place rows in a card
padded by `.menu_hover_inset` with `.menu_row_gap`. The crumb menus use it for workers,
projects and New session.

- Chain: `ChoiceRow.new(ChoiceRow.Look)`, then `.with_id`, `.tag` and the children.

```zig
// ui/app/layouts/shell/crumb_menu.zig draw_project
var line = ChoiceRow.new(.{
    .height = sizes.chip,
    .hot = hit.hovered,
    .keyed = row == menu.cursor,
}).with_id(id).tag(tag);
```

### Tab

One tab of a tab strip. The box is as high as the strip row. Inside it, below `hover_top`, the
pill: pad, the role icon, the pin, the icon, the label, the × and half a pad. The hover fill is
the pill (`.hover`, `.inner` radius), so it holds the icon, the label and the ×. The active tab
fills its box (`.tab_active` in pixels, `.surface` in cells) with square bottom corners and
`join` into the pane below: `.flush_left` for the strip's first tab, `.curved` for the others.
An outline theme draws the notebook outline instead. `Tab.Sizes.of` gives the sizes (30 px high,
10 px pad, 7 px gap, 14 px ×, scaled with the line); `Tab.chrome` is the width of a tab with no
label. Neighbor tabs keep the strip's `.tab_gap`. Every strip uses it: the center strip, the dock
strips, the panel strip, the terminal tabs and the image tabs.

- Element: `Tab.new(label, Tab.Options)`, then `.with_id` / `.id` / `.key` / `.at`, `.tag`,
  `.selected`, `.icon`, `.on_click` (select), `.on_close` (×) and `.child` (lowered inside the
  tab box). Tree callers without a view read `Tab.action(ctx, id)` (`.none`, `.select` or
  `.close`). `drag` set: a drag source on that axis (a click selects); null: a click selects.
  `tab_stop`: the Tab key stops on it.

```zig
// ui/app/pages/diff/diff_view.zig panel_strip
view.dock_views = try ctx.make_id(@src(), .none);
{
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, Tab.new(title, .{
        .active = !terminal_on and !(beside_diff and view.file_shown),
        .icon = icon,
        .close_tag = "tab_close",
        .join = .flush_left,
        .drag = .both,
        .tab_stop = true,
    }).with_id(view.dock_views).tag("panel_tab"));
}
switch (Tab.action(ctx, view.dock_views)) { ... }
```

### TabBody

The body column of a panel tab: full width, `.sm` padding, `.sm` gap. The Git and jj tabs use it.

- Chain: `TabBody.new()`, then `.child`.

```zig
// ui/app/pages/source_control/git_panel.zig:1042
const status_tab = try elements.open(ctx).begin_and_close(ctx, kit.TabBody.new()
```

### FoldEntry

A list entry that opens in place: its row button and, while open, a row of actions under it
(`.sm` leading inset, `.xs` gap), `.xs` apart. The Git branch, commit and stash rows and the jj
bookmark and operation rows use it.

- Chain: `FoldEntry.new()`, children: the row, then `FoldEntry.actions()` with the actions.

```zig
// ui/app/pages/source_control/git_panel.zig:1559
const column = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.new()
```

## Containers

### RaisedCard

A full-width column on the raised fill with a thin round border: one record in a list of
records.

- Chain: `RaisedCard.new()`, then `.child(...)`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:205
const card = RaisedCard.new().tag("comp_kit_card").child(CenterRow.new()
```

### Card

Framed content: a card with an optional title, body and footer, or a passive titled group frame
(`variant(.group)`). Begin/end only.

- Chain: `Card.new()`, `.key`, `.tag`, `.title`, `.variant`, `.clickable`, `.disabled`,
  `.tab_index`, `.width`, then `begin(ctx, @src())` (true when a clickable card fired),
  `Card.footer_begin`/`footer_end`, `Card.end(ctx)`.

```zig
// ui/ymui/gallery_kit.zig:1737-1738
const fired = try Card.new().title("Clickable card").tag("structure_card")
    .clickable(true).variant(.elevated).begin(ctx, @src());
```

### Collapsible

A disclosure: a header that toggles the caller's open flag, and a body drawn only while it is
open. `Collapsible.accordion(flags)` groups headers; in single mode one open header closes the
others. Begin/end only.

- Chain: `Collapsible.new(title, &open)`, `.tag`, `.size`, `.icons`, `.motion`, then
  `begin(ctx, @src())` returns `Result{ open, changed }`; `Collapsible.end(ctx)` while open.

```zig
// ui/ymui/gallery_kit.zig:1860-1865
const details = try Collapsible.new("Details", &kit.structure_open)
    .tag("structure_disclosure").motion(.reveal).begin(ctx, @src());
if (details.open) {
    _ = try element.label(ctx, @src(), "Extra details go here.", .{});
    Collapsible.end(ctx);
}
```

### Tabs

A scrolling tab strip with one focus stop, and the panel of the selected tab.

- Chain: `Tabs.new(&selected, labels)`, `.variant(.underline / .pill)`, `.disabled_items`,
  `.closable_items`, `.content`, `.menus`, `.size`.
- Element: `.element()` and `Tabs.panel(selected, index)`; `on_change` and `on_close` listeners
  run.
- Begin/end: `.show(ctx, @src())`, `Tabs.panel_begin`, `Tabs.panel_end`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:431-438
Tabs.new(&page.tab_selected, &TAB_LABELS)
    .variant(.underline)
    .disabled_items(&TAB_DISABLED)
    .closable_items(&TAB_CLOSABLE)
    .element().id("comp_tabs").tag("comp_tabs").size(.md),
...
Tabs.panel(page.tab_selected, 0).id("tp0")
```

### EmptyState

What a view with no content shows: an icon, a title, a description and one action. Begin/end
only.

- Chain: `EmptyState.new(title)`, `.variant(.default | .compact)`, `.icon`, `.description`,
  `.action`, `.action_tag`, `.action_variant`, then `show(ctx, @src())` (true when the action
  fired). `.compact` left-aligns with tight padding and omits the default icon for menus and
  inline lists.

```zig
// ui/ymui/gallery_kit.zig:1592-1596
if (try EmptyState.new("No results")
    .description("No matching items. Try another search.")
    .action("Restore tag")
    .action_tag("content_restore")
    .show(ctx, @src()))
```

### ToastCard

The notice card: a one-line message, an action and a close button on one row. In pixels it has
the notice size and a popup shadow.

- Chain: `ToastCard.new(ctx, border)`, children `ToastCard.message(text)`,
  `ToastCard.action(ctx, name, label)`, `ToastCard.close(ctx, name)`. `ToastCard.width` and
  `ToastCard.height` give the notice size.

```zig
// ui/app/layouts/shell/toasts.zig:644, 649, 655
const box = ToastCard.new(ctx, border).key(card.at);
} else _ = box.child(ToastCard.message(toast.text()));
_ = box.child(ToastCard.action(ctx, "toast_button", label).on_click(listener));
```

### ToastHost

Edge stacks of notices on `Layer.toast`, built on `ymui.elements`. Use `show(ctx, @src(), &toasts)`
for the self-contained queue (8 placements, 24 px edge inset, hover pause, Escape dismiss), or
`begin(ctx, @src())` / `ToastHost.end(ctx)` for custom-card stacks such as app toasts.

- Chain: `ToastHost.new()`, `.key`, `.tag`, `.disabled`, `.placement`, `.padding`, then
  `show(ctx, @src(), &toasts)` or `begin(ctx, @src())` / `ToastHost.end(ctx)`.

```zig
// ui/app/layouts/shell/toasts.zig, ui/ymui/titan/gallery/ComponentsPage.zig
const stack = try ToastHost.new().tag("toasts").padding(.xl).begin(ctx, @src());
defer ToastHost.end(ctx);
```

### Tooltip

A hoverable window tooltip on `Layer.tooltip`, built on `ymui.elements`. Moving the pointer from
the trigger into the tooltip keeps it open; delay-in (`COLD_MS`) and delay-out (`CLOSE_MS`) arm
one wake on the renderer clock.

- Chain: `Tooltip.new(owner).text("Copy").side(.above).appearance(.standard).shortcut(chord)`
  then `.show(ctx)` (or `.tooltip(...)` / `.tooltip_with(...)` on any `Element`).

```zig
// ui/ymui/titan/tooltip.zig, ui/app/
try Tooltip.new(id).text("Dismiss notice").side(.above).show(ctx);
```

### Popover

An anchored card built on chained elements (`anchored`, `layer`, `popup_shadow`, `trap`,
`dismiss_outside`). Outside press and Escape close it, focus moves in on open and returns to the
trigger on close, and placement flips (`below` <-> `above`, `right` <-> `left`, `start` <-> `end`)
when the card overflows the frame. Hover cards open and close on hover delays.

- Chain: `Popover.new()`, `.side(.below | .above | .right | .left)`, `.align_to(.start | .end)`,
  `.width`, `.height`, `.tag`, `.disabled`, `.tab_index`, `.close_on_escape`,
  `.close_on_outside_press`, `.hover_card`, then `.element(name, &open, trigger)` with `.child`
  and `.on_close`.
- Begin/end: `const res = try Popover.new()...begin(ctx, @src(), anchor, &open);` and when
  `res.card != null`, `defer res.end(ctx);`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:516
Popover.new().width(200).height(72).element("comp_pop", &page.popover_open, trigger)
    .child(Label.new("Anchored popover content"))
```

### Dialog

A controlled modal (`begin` / `end`) built on `ymui.elements` with `Element.trap()` for Tab focus
trapping, focus return to the opener on close, and `Element.dismiss_outside()` for Escape where
allowed. Supports optional side sheets (`sheet`) and edge/corner resizing (`resizable(&size)`,
`min_size`, `max_size`, `inset`). The caller owns `open` and `size`; `begin` returns the clamped
`size` in `Result` so the body reads one computed size.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig, ui/app/app.zig
const modal = Dialog.new().inset(margin).min_size(min).resizable(&size);
if ((try modal.begin(ctx, @src(), &open)).card != null) { defer modal.end(ctx); ... }
```

### DialogHeader

The title row of a modal card: the bold title at the left, clipped to the space it has, and the
close button (Close (Esc)) at the right, md apart. `DialogHeader.body(width)` is the column under
it: its parts sm apart, toolbar_pad below the title. The save layout, End session and worker
cleanup dialogs use them.

- Chain: `DialogHeader.new(title, look)` (`Look`: `width`, `title_tag`), then
  `.child(DialogHeader.close(name))`.
- Begin/end: `DialogHeader.show(ctx, @src(), title, look)` returns true when the close button
  fired (`look.close_tag` tags it); `DialogHeader.body(width)` with `Tree.begin_and_close`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig section_kit
.child(DialogHeader.new("DialogHeader", .{
// ui/app/layouts/overlays/EndSession.zig
if (try DialogHeader.show(ctx, @src(), title, .{
```

### ScrollArea

A two-axis scroll viewport. The children lay out in a content plane of `content_size`; a track
shows only on an axis that overflows. The wheel and a bar drag clamp the offset at both ends.

- Element form: `ScrollArea.new(options)`, then the `Element` chain (`.tag`, `.child`).
- Begin/end form: `ScrollArea.begin(ctx, @src(), options)` returns a `Viewport`, the contents,
  `ScrollArea.end(ctx)`.
- Options: `key`, `tag`, `disabled`, `tab_index`, `accessible_label`, `width`, `height`,
  `content_size`, `horizontal_tag`, `vertical_tag`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:528-532
.child(ScrollArea.new(.{
    .height = .{ .fixed = 96 },
    .content_size = .{ .width = 360, .height = 240 },
    .vertical_tag = "comp_scroll_bar",
}).tag("comp_scroll").child(
```

### List

A virtual list with caller-owned selection (`List.Selection`) and caller-drawn rows. Only the
rows of the visible window are drawn; keyboard, type-ahead and range picks work on all rows.

- `List.new(name)`: a column of `ListItem`s.
- `List.virtual(RowCtx, name, rows, &selection, options, row_ctx, row_fn)`: a scrolled window of
  `options.rows` rows; `row_fn` builds the contents of each visible item row.
- Begin/end form: `List.begin(ctx, @src(), rows, &selection, options)` returns a `Window`;
  `List.row_begin`/`row_end` for each row in `[first, end)`, then `List.end(ctx)`.

```zig
// ui/ymui/titan/gallery/ComponentsPage.zig:520-522
List.virtual(Page, "vlist", &VIRTUAL_ROWS, &page.virtual_selection, .{
    .rows = 3,
}, page, render_virtual_row).tag("comp_vlist"),
```

### MeasuredList

A variable-height virtual list. It measures rows through a bounded cache and builds only the
visible window. The scroll position is a row index, so a row above the first drawn row can change
its height without moving the rows on screen.

- `MeasuredList.new(Ctx, name, &state, count, ctx, row_key, measure_row, build_row, options)`.

## Settings

### PageColumn

The column of a Settings page: at most `max_width` wide, centered, with the reference margins.
The wheel scrolls it; `reveal` scrolls a row into view; `scrolls(false)` leaves the scroll to a
parent. Begin/end only.

```zig
// ui/app/layouts/overlays/InstallSkills.zig:570-571
_ = try PageColumn.new().begin(c, @src());
defer PageColumn.end(c);
```

### SectionHeader

A section title over a rule, with the reference space above and under it. Begin/end only.

```zig
// ui/app/services/CodeChecks.zig:281
try SectionHeader.new("Checkers").tag("checks_head").show(ctx, @src());
```

### SettingsRow

A Settings row: the title (with a reset icon while the value is not the default) and the wrapped
description at the left, then the controls between `begin` and `end`. A hairline is under the
row. Begin/end only.

- Chain: `SettingsRow.new(title)`, `.description`, `.dirty`, `.control_width`, `.control_below`,
  `.child`, `.lit`, `.title_tag`, then `begin(ctx, @src())` returns `Row` (`row.reset` when the
  reset icon fired); `SettingsRow.end(ctx)`. `.child(true)` indents the text and hairline by
  `Space.xl` (2 cells) while keeping the control on the same right edge; opening a row inside
  another row fails a test frame with `error.NestedSettingsRow`.

```zig
// ui/ymui/gallery_kit.zig:290-296
const row = try SettingsRow.new("Wrap text")
    .tag("forms_wrap_row")
    .description("Wrap long lines so the whole message stays visible. " ++
        "This applies to messages and previews, but not to terminal output.")
    .dirty(kit.forms_wrap)
    .begin(ctx, @src());
defer SettingsRow.end(ctx);
```

### SettingsPage

Settings navigation and search: a rail of pages with a search field, and the groups of rows of
the page (`Card.variant(.group)`). The caller draws the controls and owns their values. A
window with its own catalog composes the same parts: `rail_begin`/`rail_end`,
`search_begin`/`search_input`/`search_end`, `list_begin`/`list_end`, `rail_heading`,
`rail_row`, `hit_row`, and `body_begin`/`body_end`.

```zig
// ui/ymui/titan/settings_page.zig:3
SettingsPage.new(&model, &selection, &query, &content).tag("prefs").show(ctx, @src())
```

## Other components in components.zig

`ui/ymui/titan/components.zig` also defines or re-exports these. They are not in `kit/` yet.

| Component | Entry point | Gallery | ui/app uses |
|---|---|---|---|
| `Label` | `Label.new`, `ui`, `small`, `mono`, `bold`, `h1`/`h2`/`h3`, `medium`, `muted`, `caption`, `styled` | ComponentsPage.zig:119 | 0 |
| `Icon` | `Icon.new(icon)`, `Icon.file(file_icon)` | ComponentsPage.zig:182 | 7 |
| `ListItem` | `ListItem.new(name)`, `ListItem.menu(name, title, hint)` | ComponentsPage.zig:361 | 0 |
| `Checkbox` | `Checkbox.new(key)` (`checkbox.zig`) | gallery_kit.zig:453 | 8 |
| `RadioGroup` | `RadioGroup.new(key)` (`radio.zig`) | gallery_kit.zig:467 | 0 |
| `Slider` | `Slider.new(key)` (`slider.zig`) | gallery_kit.zig:401 | 2 |
| `Field` | `Field.new(key)` (`field.zig`) | gallery_kit.zig:340 | 0 |
| `Form` | `Form.new(key)` (`form.zig`) | gallery_kit.zig:1607 | 0 |
| `InputGroup` | `InputGroup.new(key)` (`input_group.zig`) | gallery_kit.zig:1567 | 0 |

## Removed widgets

These are gone. Use the kit component in the right column.

| Removed | Use |
|---|---|
| `buttons.zig` (`buttons.button`, `buttons.icon_only`) | `Button`, `IconButton` |
| `IconAction` | `IconButton.action` (or `IconButton.Options{ .shape = .action }`) |
| `badge.kbd`, `Kbd` | `KeyHint` |
| `badge.tag` | `Tag` |
| `progress.spinner` | `Spinner` |
| `copy_button` | `Clipboard` |
| `component.toggle` | `Toggle` |
| `component.segmented`, `toggle.toggle_group` | `Segmented` |
| `shimmer_label` | `ShimmerLabel` |
| `settings_row.zig`, `card.zig`, `collapsible.zig`, `tabs.zig`, `empty_state.zig`, `popover.zig` (old files) | `SettingsRow`, `SectionHeader`, `PageColumn`, `Card`, `Collapsible`, `Tabs`, `EmptyState`, `Popover` |
| `settings_controls.{stepper,text_button,select,select_placement}`, `FontSettings.draw_menu`, `WorkerProfiles.draw_menu`, `SettingsPages.text_stepper` | `NumberInput`, `Button`, `Select` |
| `tooltip.zig`, `toast_host.zig` | `Tooltip`, `ToastHost` |
| `settings_window.{NavRow,search_box,look}` | `SettingsPage` |
| `text_input.zig`, `input.zig`, `editor.zig` (old files) | `TextField`, `Editor` |
| `menu.zig` | `Menu`, `ContextMenu` |

## Old widgets that stay for now

These old files still draw with the begin/end API. Each gets one kit implementation later, and
its callers move with it: `component.zig` (row, column, spacer, list_item, menu_item,
divider), `layer.zig`, `scroll.zig`, `canvas.zig`, `badge.zig`,
`image.zig`, `alert.zig`, `progress.zig`, `toggle.zig`, `measured_list.zig`,
and the gallery-only files.
