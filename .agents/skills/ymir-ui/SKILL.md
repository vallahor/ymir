---
name: ymir-ui
description: Load only for changes to drawn GUI pixels or TUI cells, including captures.
---
Before you write or move screen code, load the `titan` skill (`.agents/skills/titan/SKILL.md`):
it owns the layer rules (L0 platform, L1 core, L2 Levi in `ui/ymui/levi/`, L3 Titan in
`ui/ymui/titan/`, L4 app components, L5 pages and layouts in `ui/app/`), component use and the
frame budget. This skill only proves a drawn result. Sections 5 and 6 cover the old element and
kit path; new screens use Titan controls and `docs/titan/`.

# Verify a drawing change

Goal: a drawing change reaches the user with numbers that prove it, so that a capture is
approved once.

How to read the rules:

- Ids: each rule has one (E3, M4, A7). Cite the id in a report, a review or a brief.
- Levels are in the verb. A1 to A11 are user decisions: never change one, and never report a
  capture that breaks one, without a new user decision. "Never", "only" and each **Pass** value
  are fixed: a miss is a fault to fix, not a note. A plain imperative: follow it, or name the
  rule and the reason in the report. "Where applicable": you decide, and the report says what
  you left out.
- `[gui]` and `[tui]` mark a rule for one client. No tag: both.
- Order: sections 1 to 4 are the order of the work. Section 5 is for a change of screen code.
  Section 6 holds the default rules (D1 to D12): read it before you write or change a screen.
- Active: this skill is loaded only by a UI worker, or by main while it edits UI. Drop it when
  that edit ends (`skill{drop="ymir-ui"}`).
- Audit: for a UI audit, and only then, read `references/audit.md` (method and checklist).
- Examples for D1 to D12 (spacing, insets, rows, lists, forms, toggles, dialogs, markdown):
  `docs/ymui-style-guide.md`.

The form (rule ids, levels in the verb, a wrong and a right example, a named check) follows the
Google Rust style guide, <https://google.github.io/styleguide/rustguide.html>.

Terms:

- Reference: the pinned source in the project instructions, read by object ID; for kit states,
  the kit.
- Scale: `s1` is 1 physical pixel per logical pixel, `s2` is 2. A physical pixel is a pixel of
  the capture.
- Ink: the drawn pixels of a glyph or an icon, not its layout box.
- Content box: the frame of a field minus its padding.
- Cell: one character position of the TUI grid.
- Previous pair: the captures of the last approved state, at s1 and s2.

## 1. Establish the expected result

- E1. Read the latest user decision first. For other values, use the reference.
- E2. Read the reference by object ID without a checkout. Follow the caller to the widget in the
  same state; cite the lines for its layout, font, colors and tokens. Use the kit for kit states.
- E3. If a value is absent, name the missing value and the existing token you use for the same
  role. Never call a fallback a match.
  Why: a fallback that the report calls a match hides the open choice from the user.
- E4. If a color needs a user choice, show two or three labeled palette options in one capture
  with hex values. Keep the change pending until the user chooses.

## 2. Draw and test the states that can fail

- P1. Size each box from the content you draw. Use one token for equal side insets and one gap
  between siblings.
- P2. Compare a short and a long label; hit-test the visible edge and just beyond the specified
  hit box. Keep the trailing action visible and usable when the label clips.
- P3. For editable fields, derive one content box from frame and padding. Use the same origin,
  font metrics, scroll offset and clip for placeholder, text, selection and caret. Draw the
  focus ring at the reference frame edge.
- P4. Switch focus between two stacked fields: only the focused one has a caret; neither ring
  nor caret moves the text or crosses into its neighbor.
- P5. Keep status and selection glyphs fixed when only state changes. Change color, not shape.
  Compare glyph outlines across states.
- P6. Check ink against the composited fill. Check disabled; loading keeps the rest color.
  **Pass**: at least 4.5:1 for text, and 3:1 for large text and icons.
- P7. Test the rendered cells, glyph quads or draw rectangles, not the layout inputs. Assert each
  changed rule, including a case that would fail with a missing inset or a caret on the frame.
  Why: a test of the layout inputs passes when the draw code ignores them.

## 3. Measure before asking for review

- M1. Use Targino. Match scene, content, state, viewport and density to the reference.
- M2. Capture this set:

  | What | Value |
  |---|---|
  | `[gui]` scale | s1 and s2 |
  | `[gui]` viewport | the sizes of the approved goldens, with the capture tool for the scene |
  | `[gui]` narrow viewport | add it when the change affects wrapping or clipping |
  | `[tui]` | cell grids |
  | States, where applicable | rest, hover, press, keyboard focus, disabled, loading, selected |

- M3. Put both whole views and matching crops side by side; zoom without smoothing.
- M4. Measure left, right, top and bottom from the drawn edge to ink for every changed box.
  Report expected and actual in physical pixels at each scale, or cells. For label height use
  cap top to baseline, not descenders.
  **Pass**: symmetric insets within 1 physical px, or zero cells; icon and label centers within
  half a physical pixel.
- M5. For aligned content compare matching edges; use overflow to reveal the trailing clip
  instead of counting empty text width as padding.
- M6. Check pane insets and the gap below a bar in the whole view. Measure every sibling gap and
  the top and trailing insets of card actions. Reject a missing glyph, doubled inset or hit
  target stretched to the row. Check each measurement against its cited token or decision.
- M7. At each affected field height, measure the placeholder and typed text separately. Show the
  caret at start and end, then select across a clip edge. Scroll horizontally for single-line
  overflow and vertically for multiline overflow. Report frame and content edges, caret x, top
  and bottom, selection bounds and ring offsets. Confirm hidden clip edges with overflow.
- M8. Include absolute paths, state, scale, measurements and reference citations in the report.
- M9. Compare with the previous pair at zero tolerance; give changed pixels and maximum channel
  difference. A previous pair is not the reference.
  Why: the previous pair can hold the same fault, and then the difference is zero.
- M10. If evidence is missing, report the missing check; if the result differs without a user
  decision, fix it before sending the capture.
- M11. When auditing PNG captures with `img{}`: run a 2-pass check — (1) overview with `tile=false`, `img{compare={ref=..., actual=...}, mode="metrics"}` (for `changed_regions`), `sample`/`palette`, and `contrast` (to prove P6 ratios `>= 4.5:1` / `>= 3:1` numerically); (2) focused `crops` (`<= 600x300`, `tile=false`) or `img{compare={ref=..., actual=...}, crop=...}` on each divergent region for crisp 1:1 text and 1px-border inspection. Remember `sample`/`contrast`/`palette` coordinates are in original-image space.

Wrong (no state, no scale, no number, no citation; a reviewer must measure again):

```text
The upload chip now matches the reference. Padding looks even on all sides.
```

Right (the values show the form; they are not a decision):

```text
Upload chip, rest, Targino, 1280 x 800 (A3)
capture: /abs/path/upload-chip-rest-s1.png sha256 <hash>
capture: /abs/path/upload-chip-rest-s2.png sha256 <hash>
reference: <object id>:<path>:<first>-<last>, inset token <name>
s1 inset left/right/top/bottom: expected 8/8/8/8 px, actual 8/8/8/8 px. Pass (M4, 1 px)
s2 inset left/right/top/bottom: expected 16/16/16/16 px, actual 16/17/16/16 px. Pass (M4, 1 px)
s2 icon center to label center: 0.5 px. Pass (M4, 0.5 px)
ink on fill: 5.2:1. Pass (P6, 4.5:1)
previous pair: 212 changed pixels, maximum channel difference 9 (M9)
not checked: hover (the chip has no hover state)
```

## 4. Keep approval tied to the image

- V1. Keep pending captures outside the baseline and continue independent work.
- V2. List the exact PNGs and hashes for batch approval. Map the reply to its quoted items.
- V3. Commit only approved PNGs, without other changes; use `cmp` against the reviewed copies
  and check the commit paths.
  Why: the approval is for those bytes; a new render of the same scene is not approved.
- V4. After a rejection, add the measurement that would have caught it. Apply it to the rejected
  capture and the corrected capture; record the failing and passing values in the brief.

## 5. Write a screen with elements and the kit

- K1. Build the screen as a tree: `div()` chains, `elements.text`, and components from
  `titan.components` (`docs/titan/components.md`, `docs/ymui-kit.md`). A view with listeners goes
  through `elements.mount(ctx, V, view, render)` and `cx.listener(f)`. A part with no listener uses
  `elements.open(ctx)`, `tree.begin`, `tree.lower` and `end` (`docs/ymui-elements.md`).
- K2. Read the input first when an action in a row must take its click before the row:
  `ctx.make_id`, `element.interact`, then `div().with_id(id).hit(hit)`.
- K3. Do not draw a widget by hand when the kit has it. Do not call removed widgets
  (`buttons.zig`, `IconAction`, `badge.kbd`, `progress.spinner`, `copy_button`,
  `component.toggle`, `shimmer_label`).
- K4. Add a reusable component only for a piece that repeats in 2 or more places. Deliver all of
  it: `ui/ymui/titan/<folder>/<name>.zig` (`controls`, `overlays`, `containers`, `shell`, `content`
  or `layout`); a re-export in that folder's `root.zig` and `ui/ymui/titan/components.zig`; a test
  that you saw red first; a story or `ui/ymui/titan/gallery/ComponentsPage.zig` entry; and a
  `zig build titan_index` refresh (`docs/titan/components.md`). App-specific pieces go in
  `ui/app/components/`. Keep one implementation per widget. Never wrap an old widget: move its
  callers and delete it.
- K5. Before and after a conversion, record the frame of the old code and of the new code
  (`titan.testing` `record`, `Testing.recorded`) at s1 and s2, rest and hover.
  **Pass**: the diff is empty; a difference needs a cited reason.
- K6. For a change on the element path, run `zig build bench_elements --
  100 200`. Report the ns per frame, and 0 allocations per frame for each row.

## 6. Default rules for every screen

These stop the mistakes that the user had to report. Each one has a check on rendered rects.

- D1. Use tokens only: `metrics.Space` for insets and gaps, `Radius`, `ControlSize`, `TextRole`,
  `ColorToken`. Never write a raw number, `N * scale` or a hex color in screen code. A value that
  the scale does not have becomes a named token with its reason.
- D2. Scale: none 0, xs 2, sm 4, md 8, lg 12, xl 16, xxl 24, xxxl 32. Inside a group use `xs`
  to `md`. Between groups use `lg` or more. The gap between groups is larger than the gap in
  them. Group by distance or a `SectionHeader`; do not put a card in a card.
- D3. Rows of one list share their columns. The lead icon, the title and the trailing control
  each have one x in every row; trailing controls share one right edge.
  **Pass**: equal `x + width` of the control rects of all rows, within 1 physical px.
- D4. Close a row before you open the next one. Never open a row, a card or a section in the
  control slot of another row. A dependent row is a sibling below its parent, indented by one
  token (`xl`), with its control in the same column as the other controls.
  **Pass**: the child rect starts at or below the bottom of its parent rect.
- D5. Text takes a `TextRole`, at most 3 roles in a view. Title: `ui`. Secondary: `small` in
  `muted`. Section: `SectionHeader`. A page of rows or prose goes in `PageColumn`.
- D6. A token has one job: a fill token (`diff_add`, `selection`, `hover`) is never a text color.
  Color is never the only carrier of a state: add text, an icon or a shape.
- D7. Every control has rest, hover, press, keyboard focus and disabled, and an accessible
  label. A control with no visible text (a `Toggle` in a row, an `IconButton`) takes the name of
  its row or its tooltip. Hover and focus never move a layout box.
- D8. Every list and page draws four cases: loading, empty, error, full. Empty names the next
  action (`EmptyState`). Loading keeps the frame of the content. Absence is never shown as 0.
- D9. Draw each row with its shortest and its longest value, at the narrowest and the widest
  width of its container. A cut text has `…` and a tooltip with the full text.
- D10. Name an action by its outcome. One primary (filled) action in a view. A destructive
  action uses `danger`, and a confirm when it loses data.
- D11. One component for one widget. Change its look by its options, never at the call site.
  A second use of a hand-drawn piece makes a kit component (K4).
- D12. Add a frame test that reads the rects of the tags you changed (`Screen.rect(tag)` in the
  screen tests) and asserts D3 and D4, at a narrow and a wide width. See it red first.

Wrong (the row of the check stays open; the next row draws in its control slot, beside the
switch, and the switch moves with the width of that row):

```zig
_ = try SettingsRow.new(ch.id).begin(ctx, @src());
defer SettingsRow.end(ctx);
_ = try titan.Toggle.draw(ctx, @src(), "", &on, .{ .tag = tag });
if (ch.format.len > 0) {
    _ = try SettingsRow.new(fmt_title).begin(ctx, @src());
    defer SettingsRow.end(ctx);
    _ = try titan.Toggle.draw(ctx, @src(), "", &fmt_on, .{ .tag = fmt_tag });
}
```

Right (two sibling rows; each switch is the only thing in its control slot):

```zig
_ = try SettingsRow.new(ch.id).begin(ctx, @src());
_ = try titan.Toggle.draw(ctx, @src(), "", &on, .{ .tag = tag });
SettingsRow.end(ctx);
if (ch.format.len > 0) {
    _ = try SettingsRow.new(fmt_title).begin(ctx, @src());
    _ = try titan.Toggle.draw(ctx, @src(), "", &fmt_on, .{ .tag = fmt_tag });
    SettingsRow.end(ctx);
}
```

## Approved scene checks

These are user decisions. Check each one that the change can reach, and cite its id.

- A1. Targino is the default theme.
- A2. App Chat: Copy at the top right, shown only on hover or focus-within; code fence with no
  border and no status row; the live label sweeps, appended text does not fade.
- A3. Upload chip: three rows (icon + name + Remove; size and unit centred; full-width track),
  the same inset on all four sides.
- A4. Image attachment card: [thumbnail] + a column (name, then "W × H px" in the muted UI
  font) with Remove [x] in the top-right corner; "Preview" centred below; nothing else.
- A5. File attachment card: row 1 = [icon] gap [name] gap [x], sized from the content (no
  fill, no empty space between them); row 2 = the status badge (e.g. Failed) centred. Same
  inset on all four sides. A card never stretches to fill its cell.
- A6. Success notice in Targino: mauve `#887589`. The global success token stays `#82af5f`.
- A7. Notices: 24 logical px from the window edges, 16 px horizontal padding, at every anchor.
- A8. Chat footer: 8 px between the time and the Copy icon; icon 14 pt. User message: time then
  Copy. Reply: Copy then time.
- A9. Command palette (Cmd+K): the reference geometry of the app palette. It opens
  lower, below the tab bar, not on top of it. A search field with the reference placeholder
  and a close x; section headers (Recent, Actions); 28-pt rows; shortcuts right-aligned.
  Rejected: a palette pinned to the top edge with a "⌘K" prompt row and tight rows.
- A10. Skills is its own popover, anchored on the footer "Skills (N)" chip: loaded skills with
  Remove, "Available skills (N) >" submenu with Inject, "Manage skills...". Skills is not a
  level or a list inside the palette; a palette action only opens that popover.
- A11. Menu and list rows: adjacent rows keep a `Space.menu_row_gap` (2 logical px; 0 cells)
  vertical gap, and hover/selected fills are rounded boxes inset from every popover or card
  edge by `Space.menu_hover_inset` (4 logical px; 1 cell). A row fill never touches its
  neighbor row or the popover edge (lesson 209).
