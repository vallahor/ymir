---
name: ymir-ui
description: Load only for changes to drawn GUI pixels or TUI cells, including captures.
---

# Verify a drawing change

## 1. Establish the expected result

- Read the latest user decision first. For other values, use the pinned source in the project
  instructions. Read it by object ID without a checkout. Follow the caller to the widget in the
  same state; cite the lines for its layout, font, colors and tokens. Use the kit for kit states.
- If a value is absent, name the missing value and the existing token you use for the same role.
  Do not call a fallback a match. If a color needs a user choice, show two or three labeled
  palette options in one capture with hex values. Keep the change pending until the user chooses.

## 2. Draw and test the states that can fail

- Size each box from the content you draw. Use one token for equal side insets and one gap
  between siblings. Compare a short and a long label; hit-test the visible edge and just beyond
  the specified hit box. Keep the trailing action visible and usable when the label clips.
- For editable fields, derive one content box from frame and padding. Use the same origin,
  font metrics, scroll offset and clip for placeholder, text, selection and caret. Draw the
  focus ring at the reference frame edge. Switch focus between two stacked fields: only the
  focused one has a caret; neither ring nor caret moves the text or crosses into its neighbor.
- Keep status and selection glyphs fixed when only state changes. Change color, not shape.
  Compare glyph outlines across states. Check ink against the composited fill: at least 4.5:1
  for text and 3:1 for large text and icons. Check disabled; loading keeps the rest color.
- Test the rendered cells, glyph quads or draw rectangles, not the layout inputs. Assert each
  changed rule, including a case that would fail with a missing inset or a caret on the frame.

## 3. Measure before asking for review

- Use Targino. Match scene, content, state, viewport and density to the reference. Capture GUI
  at s1 and s2. Use the viewport sizes of the approved goldens and the capture tool for the scene.
  Add a narrow viewport when the change affects wrapping or clipping. For TUI, use cell grids.
  Check rest, hover, press, keyboard focus, disabled, loading and selected where
  applicable. Put both whole views and matching crops side by side; zoom without smoothing.
- Measure left, right, top and bottom from the drawn edge to ink for every changed box. Report
  expected and actual in physical pixels at each scale, or cells. For label height use cap top
  to baseline, not descenders. For symmetric insets allow 1 physical px, or zero cells. Check
  icon and label centers to half a physical pixel. For aligned content compare matching edges;
  use overflow to reveal the trailing clip instead of counting empty text width as padding.
- Check pane insets and the gap below a bar in the whole view. Measure every sibling gap and
  the top and trailing insets of card actions. Reject a missing glyph, doubled inset or hit
  target stretched to the row. Check each measurement against its cited token or decision.
- At each affected field height, measure the placeholder and typed text separately. Show the
  caret at start and end, then select across a clip edge. Scroll horizontally for single-line
  overflow and vertically for multiline overflow. Report frame and content edges, caret x,
  top and bottom, selection bounds and ring offsets. Confirm hidden clip edges with overflow.
- Include absolute paths, state, scale, measurements and reference citations in the report.
  Compare with the previous pair at zero tolerance; give changed pixels and maximum channel
  difference. A previous pair is not the reference. If evidence is missing, report the missing
  check; if the result differs without a user decision, fix it before sending the capture.

## 4. Keep approval tied to the image

- Keep pending captures outside the baseline and continue independent work. List the exact
  PNGs and hashes for batch approval. Map the reply to its quoted items. Commit only approved
  PNGs, without other changes; use `cmp` against the reviewed copies and check the commit paths.
- After a rejection, add the measurement that would have caught it. Apply it to the rejected
  capture and the corrected capture; record the failing and passing values in the brief.

## 5. Write a screen with elements and the kit

- Build the screen as a tree: `div()` chains, `elements.text`, and kit components from
  `ymui.components` (`docs/ymui-kit.md`). A view with listeners goes through
  `elements.mount(ctx, V, view, render)` and `cx.listener(f)`. A part with no listener uses
  `elements.open(ctx)`, `tree.begin`, `tree.lower` and `end` (`docs/ymui-elements.md`).
- Read the input first when an action in a row must take its click before the row:
  `ctx.make_id`, `element.interact`, then `div().with_id(id).hit(hit)`.
- Do not draw a widget by hand when the kit has it. Do not call removed widgets
  (`buttons.zig`, `IconAction`, `badge.kbd`, `progress.spinner`, `copy_button`,
  `component.toggle`, `shimmer_label`).
- Add a kit component only for a piece that repeats in 2 or more places. Deliver all of it:
  `ui/ymui/kit/<name>.zig`; one re-export line in `ui/ymui/components.zig`; a kit test that you
  saw red first; a `ComponentsPage` gallery entry; a row in `docs/ymui-kit.md`. Keep one
  implementation per widget. Never wrap an old widget: move its callers and delete it.
- Before and after a conversion, record the frame of the old code and of the new code
  (`ymui.testing` `record`, `Testing.recorded`) at s1 and s2, rest and hover. The diff must be
  empty; a difference needs a cited reason.
- For a change on the element path, run `zig build bench_elements -Doptimize=ReleaseFast --
  100 200`. Report the ns per frame, and 0 allocations per frame for each row.

## Approved scene checks

- Targino is the default theme.
- App Chat: Copy at the top right, shown only on hover or focus-within; code fence with no
  border and no status row; the live label sweeps, appended text does not fade.
- Upload chip: three rows (icon + name + Remove; size and unit centred; full-width track),
  the same inset on all four sides.
- Image attachment card: [thumbnail] + a column (name, then "W × H px" in the muted UI
  font) with Remove [x] in the top-right corner; "Preview" centred below; nothing else.
- File attachment card: row 1 = [icon] gap [name] gap [x], sized from the content (no
  fill, no empty space between them); row 2 = the status badge (e.g. Failed) centred. Same
  inset on all four sides. A card never stretches to fill its cell.
- Success notice in Targino: mauve `#887589`. The global success token stays `#82af5f`.
- Notices: 24 logical px from the window edges, 16 px horizontal padding, at every anchor.
- Chat footer: 8 px between the time and the Copy icon; icon 14 pt. User message: time then
  Copy. Reply: Copy then time.
- Command palette (Cmd+K): the reference geometry of the app palette. It opens
  lower, below the tab bar, not on top of it. A search field with the reference placeholder
  and a close x; section headers (Recent, Actions); 28-pt rows; shortcuts right-aligned.
  Rejected: a palette pinned to the top edge with a "⌘K" prompt row and tight rows.
- Skills is its own popover, anchored on the footer "Skills (N)" chip: loaded skills with
  Remove, "Available skills (N) >" submenu with Inject, "Manage skills...". Skills is not a
  level or a list inside the palette; a palette action only opens that popover.
