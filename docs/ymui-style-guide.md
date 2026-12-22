# ymui style guide

How a ymir screen is laid out: spacing, insets, rows, lists, forms, toggles, dialogs and
markdown. Each section has the rule, the tokens, and an example from the gallery
(`ui/ymui/ComponentsPage.zig`, `ui/ymui/gallery_kit.zig`) or from a screen.

- The short rules are D1 to D12 in the `ymir-ui` skill (`.agents/skills/ymir-ui/SKILL.md`,
  section 6). This guide shows how to apply them. The ids here are the same.
- The components are in [ymui-kit.md](ymui-kit.md). The element chain is in
  [ymui-elements.md](ymui-elements.md).
- Values are logical pixels at scale 1 (GUI). In the TUI a token is a number of cells.
- A value that a user decision or an approved capture fixes (rules A1 to A11 of the skill) wins
  over this guide.

## 1. Tokens

Screen code uses tokens only (D1). The numbers below are for reading a capture, not for
writing in code.

**Space** (`ui/ymui/metrics.zig:12`, values at `:279`):

| Token | px | Use |
|---|---|---|
| `none` | 0 | |
| `xs` | 2 | Between an icon and its own mark; inside a tight group |
| `sm` | 4 | Between items of one group (icon and label, two buttons) |
| `md` | 8 | Inset of a card or a bar; between a label and its control |
| `lg` | 12 | Between two groups |
| `xl` | 16 | Between two sections; the indent of a dependent row |
| `xxl` | 24 | Page and dialog padding |
| `xxxl` | 32 | The margin of a modal to the window |

Named tokens have one job each: `tab_gap` 3, `toolbar_pad` 6, `row_gap` 10, `text_pad` 6,
`label_gap` 9, `field_side_pad` 6, `section_pad` 24, `compact_height` 18, `menu_row_gap` 2,
`menu_hover_inset` 4. When the scale has no value for a new case, add a named token with a
comment that gives its job. Do not write the number at the call site.

**Control height** (`ControlSize`): `compact` 18, `default` 22, `medium` 28, `large` 32. One
size in one bar or one row.

**Radius**: `checkbox` 3, `chip` 4, `field` 4, `inner` 5, `round` 6, `group` 7, `card` 8,
`bubble` 10, `pill` 16. A box inside a box takes the smaller radius (`inner` in `card`).

**Border**: `thin` 1, `focus` 2 (the focus ring), `hairline` 1.

**Text** (`TextRole`): `ui` (body), `small` (secondary), `medium`, `bold`, `mono`, `h1`, `h2`,
`h3`. At most 3 roles in one view (D5).

**Color** (`ColorToken`, `ui/ymui/command.zig:26`): a token has one job (D6). Text takes a text
token (`text`, `strong`, `muted`, `faint`, `accent`, `success`, `warning`, `danger`). A fill
token (`surface`, `raised`, `hover`, `selection`, `diff_add`) is never a text color.

## 2. Spacing

- The gap between two groups is larger than the gap inside a group (D2). The eye reads
  distance as "belongs together".
- Inside a group: `xs` to `md`. Between groups: `lg` or more.
- One container has one gap for its children and one inset. If two children need a different
  distance, they are two groups: make two containers.
- Group by distance or by a `SectionHeader`. Do not put a card in a card.
- Use `gap` on the parent, not a `Gap` box between each pair. `Gap.w` and `Gap.h` are for one
  exception in a row.

Right (`ui/ymui/ComponentsPage.zig:198-201`): the card has one inset (`md`) and one gap
(`xs`); the row of icons in it has its own gap (`md`).

```zig
div().flex_col().flex_1().gap(.xs).p(.md).bg(.surface).rounded(.card).border_1()
    .child(Label.h3("Icons"))
    .child(div().flex_row().gap(.md).items_center()
        .child(Icon.new(.search).size(.xs).text_color(.muted))
        .child(Icon.new(.folder).size(.sm).text_color(.text)))
```

Wrong: a number, and a different distance for each child.

```zig
div().w(.{ .fixed = 14 * scale })   // D1: use a token or a ControlSize
row.child(a).child(Gap.w(7)).child(b).child(Gap.w(11)).child(c)   // D2: one gap
```

## 3. Insets

| Container | Inset | Source |
|---|---|---|
| Window to modal | `xxxl` (32); `sm` (4) in a frame under 800 px wide | `ui/app/pages/settings/settings_window.zig:123` |
| Page and dialog body | `xxl` (24) | `metrics.zig:31` |
| Card, bar, header | `md` (8) | `ComponentsPage.zig:198` |
| Panel tab body | `sm` (4), gap `sm` | `kit/tab_body.zig` |
| Menu, popover with rows | `menu_hover_inset` (4), rows `menu_row_gap` (2) apart | rule A11 |
| Single-line field, side | `field_side_pad` (6) | `metrics.zig:35` |
| Notice to window edge | 24, horizontal padding 16 | rule A7 |

- All four sides of one box take the same inset, or the two axes take one token each
  (`px`, `py`). Measure from the drawn edge to the ink, not to the layout box (M4).
- A hover or selected fill is a rounded box inside the container inset. It never touches the
  container edge or the next row (A11).
- The content of a page goes in `PageColumn`. It owns the page width and the margins. A screen
  does not set its own page margin.

## 4. Rows

A row has fixed columns, from left to right:

```text
| lead icon | title              (grows, cut with …)      | meta | trailing control |
|           | description (small, muted, wraps)           |      |                  |
```

- All rows of one list share the columns (D3). The lead icon has one x. The title has one x.
  The trailing controls have one right edge. A row with no icon keeps the icon column empty
  if other rows of the list have one.
- The title column grows and takes the cut. The control column has the width of its control.
- A row has one height token for the list (`ControlSize`, or the row height of its kit
  component). The content is centered on the cross axis.
- Close a row before you open the next one (D4). Never open a row, a card or a section in the
  control slot of a row.
- A dependent row (it has a meaning only while its parent is on) is a sibling below the
  parent. Its text is indented by `xl`. Its control stays in the control column.

Kit rows: `SettingsRow` (Settings), `SideRow` (sidebar), `ListRow` (a list row that holds
controls), `ChoiceRow` (anchored menu), `OptionRow` (answer choice), `FoldEntry` (a row that
opens actions below it).

Right (`ui/ymui/gallery_kit.zig:290-303`): one row, one control, the row closes at the end of
its block.

```zig
{
    const row = try SettingsRow.new("Wrap text")
        .description("Wrap long lines so the whole message stays visible.")
        .dirty(kit.forms_wrap)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (try Toggle.draw(ctx, @src(), "Wrap", &kit.forms_wrap, .{ .tag = "forms_wrap" }))
        ctx.refresh(@src());
}
```

Wrong (`ui/app/services/CodeChecks.zig:296-334` on main `b5e6220d7`; audit finding S1): the first row
is still open when the second row begins, so the second row is drawn in the control slot of
the first. The two rows show side by side, and the switch moves with the width of the second
row.

```zig
_ = try SettingsRow.new(ch.id).description(desc).begin(ctx, @src());
defer SettingsRow.end(ctx);                       // closes at the end of the loop body
_ = try ymui.Toggle.draw(ctx, @src(), "", &on, .{ .tag = tag });
if (ch.format.len > 0 and ch.enabled) {
    _ = try SettingsRow.new(fmt_title).begin(ctx, @src());   // inside the open row
    defer SettingsRow.end(ctx);
    _ = try ymui.Toggle.draw(ctx, @src(), "", &fmt_on, .{ .tag = fmt_tag });
}
```

Right: two siblings.

```zig
_ = try SettingsRow.new(ch.id).description(desc).begin(ctx, @src());
_ = try ymui.Toggle.draw(ctx, @src(), "", &on, .{ .tag = tag });
SettingsRow.end(ctx);
if (ch.format.len > 0 and ch.enabled) {
    // The indent option for a dependent row is lane UA1; until then the row is a plain sibling.
    _ = try SettingsRow.new(fmt_title).description(fmt_desc).begin(ctx, @src());
    _ = try ymui.Toggle.draw(ctx, @src(), "", &fmt_on, .{ .tag = fmt_tag });
    SettingsRow.end(ctx);
}
```

The Settings row in numbers (`ui/ymui/kit/settings_row.zig:26-32,161-162`): page width 720
at most; row at least 36 high with 10 above and below; 24 between the text and the control;
the text keeps at least 160 beside the control, else the control goes below the text (8
apart); a hairline under the row.

## 5. Lists

- Rows are `menu_row_gap` (2) apart. The hover and the selected fill are rounded (`round`) and
  inset by `menu_hover_inset` (4) from the container (A11).
- Selected and hover differ by more than color where the theme allows it: the sidebar row
  shows a pill; a `ListRow` shows a bar on its leading edge (D6).
- A status or a selection glyph keeps its place and its shape when only the state changes
  (P5).
- A long title is cut with `…` in the title column and has a tooltip with the full text. The
  trailing action stays visible and usable (D9, P2).
- An action that shows only on hover (`IconButton.action`) keeps its place in the layout when
  it is hidden: the row does not change its width under the pointer (D7).
- A section of a list has a header (`SectionHeader`, or a `SideRow.header`), not a larger gap
  alone, when the sections have names.
- Every list draws four cases (D8):

| Case | What it shows |
|---|---|
| Loading | The frame of the list with a `Spinner` or shimmer lines. Not the empty text. |
| Empty | `EmptyState`: a title, one sentence, one action that fills the list. |
| Error | What failed, in words, and an action (Retry). Not a toast only. |
| Full | The rows. |

Example of the empty case (`ui/ymui/gallery_kit.zig:1592-1596`):

```zig
if (try EmptyState.new("No results")
    .description("No matching items. Try another search.")
    .action("Restore tag")
    .action_tag("content_restore")
    .show(ctx, @src()))
```

Wrong: a bare label, with no action and no difference between "loading" and "none".

```zig
_ = try ymui.label(ctx, @src(), "No project files found", .{});
```

## 6. Forms

- One column. Each value is one `SettingsRow`: the title and the description at the left, the
  control at the right. Sections have a `SectionHeader`. The page is a `PageColumn`.
- The title is the name of the value ("Display name"), not a sentence. The description says
  what the value does, in one or two lines.
- Fields of one page have one width (`.control_width`; the Settings pages use 240,
  `ui/app/pages/settings/settings_window.zig:52`). The field height is one `ControlSize` (the gallery uses
  `medium`).
- Each field has an accessible label (`.label`) and a placeholder that is an example, not the
  label.
- A value that is not the default shows the reset icon of the row (`.dirty(true)`,
  `row.reset`).
- A change applies at once. If a page needs Save, it has one primary button at the end of the
  page, and the page says that it has changes.
- An error is under its field, in words, with what to do (`Field.error_text`). Do not show an
  error before the user has typed. Do not clear the field on an error.
- Tab order is top to bottom, left to right.

Example (`ui/ymui/gallery_kit.zig:307-321`):

```zig
_ = try SettingsRow.new("Display name")
    .description("Use this name in shared workspaces.")
    .control_width(width)
    .begin(ctx, @src());
defer SettingsRow.end(ctx);
_ = try TextField.new(.none).value(&buffer)
    .label("Display name")
    .placeholder("Your name")
    .width(.{ .fixed = width })
    .show(ctx, @src());
```

Validation (`ui/ymui/gallery_kit.zig:340-343`):

```zig
const form_field = try Field.new(.none).label("Email")
    .description("Use your work address for notifications.")
    .error_text(if (kit.forms_email_len == 0) "Enter a work email address." else "")
    .required(true).begin(ctx, @src());
defer Field.end(ctx);
```

## 7. Toggles and other choices

| The value is | Component |
|---|---|
| On or off, applies at once | `Toggle` |
| On or off, applies with a button (a dialog, a list to act on) | `Checkbox` |
| One of 2 to 4 short choices, all visible | segmented control |
| One of many, or long names | `Select` (`.filter` for a long list) |
| A number in a range | `NumberInput`, `Slider` |

- In a row, the switch is the trailing control. All switches of the page have one right edge
  (D3).
- The row title is the label. Write the title so that "on" has one meaning ("Wrap text", not
  "Disable wrapping").
- A switch with no visible text takes the row title as its accessible name (D7). Today
  `Toggle.draw` takes the label text for this (`ui/ymui/kit/toggle.zig:94`); an empty text
  gives no name (audit finding S4).
- A switch changes the value at once. It never opens a dialog and never needs Save.
- A switch that depends on another is a dependent row (section 4). When the parent is off,
  the dependent row is hidden or disabled; it does not move other rows sideways.
- While the value is not known (a file is loading), the switch is disabled. It does not show
  a default that can change by itself.
- Off and on differ by the knob position and the track fill, not by color alone (D6).

## 8. Dialogs

- Use `Dialog` (`ui/ymui/kit/dialog.zig`). The caller owns the open flag. For a yes/no
  question use `AlertDialog`.
- Width: 360 by default (`Dialog.width`); a larger dialog names its width from the content.
  A dialog is never wider than the frame minus its margin.
- Parts, top to bottom: the header (`DialogHeader`: bold title at the left, Close at the
  right, `md` apart), the body (parts `sm` apart, `toolbar_pad` under the title), the actions
  row.
- The title names the thing or the question ("2 workers running", "Delete session?"). The body
  says what happens, in one short paragraph (`small`, `muted`).
- Actions row: at the bottom, aligned right, `sm` apart. Left to right, as Tab goes: Cancel,
  the second choice, the primary action last. One primary (filled) button (D10).
- Name a button by its outcome: "Stop and save", "Keep running", "Delete". Not "OK", "Yes".
- A destructive action is `Button.danger`, is never the default, and its text says what is
  lost.
- Escape closes a dialog. A press outside closes it only when nothing is lost; turn it off
  (`close_on_outside_press(false)`) for a question that needs an answer.
- The focus goes into the dialog when it opens, stays in it, and returns to the opener when it
  closes (`opener`, `initial_focus`).
- A dialog that the user can resize saves its size and has an action that restores the
  default size.

Example (`ui/app/layouts/overlays/QuitDialog.zig:331-338,394-399`):

```zig
const modal = ymui.Dialog.new()
    .tag("quit_dialog")
    .close_on_outside_press(false)
    .width(width)
    .padding(.compact_height);
const result = try modal.begin(ctx, @src(), &q.open);
const card = result.card orelse return;
defer modal.end(ctx);
// ... header, body ...
var actions = try tree.begin(ctx, div().w(inner).items_center().gap(.sm).pt(.md));
// Left to right, as Tab goes: Cancel (0), Keep running (1), Stop and save (2, default).
```

## 9. Markdown

One renderer draws markdown everywhere: a chat reply, the file preview, a dialog body
(D11). Today the parser is `ui/app/markdown.zig` and the draw code is in
`ui/app/pages/chat/timeline/timeline_view.zig`; the file preview reuses it with `.document = true`
(`ui/app/pages/chat/timeline/MarkdownPreview.zig:117`). The move to one kit component is lane K1
(`kit-gaps.md`). Do not add a second renderer, and do not draw markdown blocks by hand in a
card.

Blocks (`markdown.Kind`): text, heading, list, quote, rule, fence, code, table head, table
body.

Spacing (`ChatSpacing`, `ui/ymui/metrics.zig:163`):

| Part | px |
|---|---|
| Body line | 21.5 |
| Heading line h1 / h2 / h3 | 31 / 27.5 / 24 |
| Between two blocks | 10 |
| Extra space above a heading | 6 |
| Between two list items | 4 |
| Between two messages | 8 |

- Headings use `h1`, `h2`, `h3`. Body uses `ui`. Code uses `mono`. No other size.
- A heading has more space above it (block 10 + heading lead 6) than below it (block 10), so
  it belongs to the text that follows.
- A code fence has no border and no status row; Copy is at the top right and shows on hover
  or focus (A2). A long code line scrolls sideways or wraps, by the wrap setting of the user.
  It never makes the column wider.
- Color comes from tree-sitter only; a language with no grammar is plain (decision
  `highlight-is-always-tree-sitter-no-grammar-means-no-colour.md`).
- A table keeps its columns aligned; a wide table scrolls sideways, the page does not.
- A link is visible as a link by more than its color, and the keyboard can reach it.
- Prose has a measure: the chat column and the document column cap the line length. A
  document (the file preview) has the page inset; a chat reply has the bubble inset.
- Text that streams in is appended; it does not fade or move the lines above it (A2).
- Selection and Copy work across blocks in the same way in the chat and in the file preview.

## 10. Check on rendered rects

A rule is checked on the frame, not on the layout inputs (D12, P7). Give each control a
`tag`, draw the frame, read the rects.

```zig
// ui/app/pages/settings/settings_window_test.zig: Screen.rect(tag) gives x, y, width, height.
const go = try s.rect("ck_on_go");
const rust = try s.rect("ck_on_rust");
const ts = try s.rect("ck_on_typescript");
try testing.expectEqual(go.x + go.width, rust.x + rust.width);   // D3: one right edge
try testing.expectEqual(go.x + go.width, ts.x + ts.width);
const row = try s.rect("ck_row_go");        // the fix lane adds a tag to each row
const child = try s.rect("ck_fmt_row_go");
try testing.expect(child.y >= row.y + row.height);                // D4: below, not beside
```

Draw each screen at the narrowest and the widest width of its container, with the shortest
and the longest value (D9).

## 11. Before handoff

1. No raw number, `N * scale` or hex color in the changed screen code (D1).
2. Each list: one x for each column, one right edge for the controls (D3). No row opened in a
   row (D4).
3. Each control: rest, hover, press, focus, disabled, and an accessible name (D7).
4. Each list and page: loading, empty, error, full (D8).
5. Shortest and longest value, narrow and wide (D9).
6. One primary action; buttons named by outcome (D10).
7. No second copy of a kit widget (D11).
8. A frame test on rects for each changed rule, red before the change (D12).
