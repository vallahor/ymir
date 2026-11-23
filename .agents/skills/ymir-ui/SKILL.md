---
name: ymir-ui
description: Rules and self-review for any change that draws pixels or cells in ymir (ui/ymui, ui/gui, ui/app, ui/tui, gallery, headless captures). Load it before you write UI code or send a capture. It lists the mistakes the user rejected again and again.
---

# ymir UI

Read this whole file before a UI change. Every rule here comes from a capture the user
rejected. A capture that breaks one of these rules is wrong, even when the tests pass.

## 1. Which reference decides

- **App screens** (`ui/app`, `ui/gui` app scenes): the reference app at
  `a0301b53dc70712b2606e2fe7b269b9bcc62a378`. Read it only with
  `git -C /Users/vallahor/projects/odin/ymir show a0301b53d:<path>`. Its geometry, spacing,
  colours and behaviour win.
- **Kit parts** (`ui/ymui`, gallery): `longbridge/gpui-kit` at `59d2accb` for behaviour
  and states. Coverage map: `yw_88e22042139d1b59/kit-spec.md` §3b.
- **User decisions win over both.** Current ones:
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
  - Command palette (Cmd+K): the reference geometry from `src/gui/app_palette.odin`. It opens
    lower, below the tab bar, not on top of it. A search field with the reference placeholder
    and a close x; section headers (Recent, Actions); 28-pt rows; shortcuts right-aligned.
    Rejected: a palette pinned to the top edge with a "⌘K" prompt row and tight rows.
  - Skills is its own popover, anchored on the footer "Skills (N)" chip: loaded skills with
    Remove, "Available skills (N) >" submenu with Inject, "Manage skills...". Skills is not a
    level or a list inside the palette; a palette action only opens that popover.
- Cite the reference file and lines for each value you copy. If the reference has no value,
  say so and use the nearest kit token; do not invent a pixel number.

## 2. Spacing: the mistakes that come back

1. **Left margin.** Every text in a pane starts at least one character cell (GUI: one
   `.md` token or more) from the pane edge: titles, content, line-number gutters, empty
   hints, list rows, tab labels, toasts. Check the right edge too.
2. **Equal padding.** A button, chip, pill or tab has the same left and right padding, from
   one token. Its width is the measured label (or icon + gap + label) plus both paddings.
   Never centre a label inside a box that was sized from a different string or font.
   Do not stretch a button's hit target to the row width. Check a long and a short label,
   both insets, at rest and on hover (case: Workers profile pills, Storage "Refresh sizes").
3. **Vertical centre of the ink.** Centre the printed ink, not the font box. Use the ink
   anchor (`command.InkAnchor`, `ctx.options.form_ink_alignment`) for text and
   `ink_center` (`ui/gui/font.zig`) for icons. An icon next to text centres on the same
   line. Accept within half a physical pixel at 1x and 2x.
4. **Gap is not padding.** Use one gap token between siblings (`ui/ymui/metrics.zig`
   `Space`), never a spacer child and never outer padding as a gap. Siblings in a row use the
   same gap (tab content uses `.md`).
5. **Vertical rhythm.** App gaps come from `ui/app/spacing.zig` (message 8, footer 14,
   reply 4, run 8, tool row 2, notice 3, queue 12, worker row 24). Control heights come from
   `ControlSize` (18, 22, 28, 32). No ad hoc numbers.
6. **Hints under bars.** An empty-state hint or list below a tab bar or toolbar keeps a gap
   from the bar and the pane inset on both sides.
7. **Hit box = visible box.** A control's hit box matches its drawn box (or is larger,
   centred). Remove/Close glyphs align with the trailing inset.

## 3. Colour

- Take colours from the theme tokens of the reference theme; never hard-code a hex in a view.
  A user-decided exception gets its own token (example: the notice success token).
- **Contrast:** text at least 4.5:1 against what is under it, large text and icons at least
  3:1. Compute it and report it when you change a colour.
- **Filled semantic variants** (danger, success, warning): the reference uses the semantic
  colour as ink on a 20% / 30% / 40% tint for rest / hover / press. Never light ink on a
  light or saturated fill (the old danger button was 1.28:1).
- Disabled is faint but readable; loading keeps the rest colour.
- When the user dislikes a colour, do not guess: show two or three options from the theme
  palette in one capture, with hex values, and commit nothing until the user chooses.

## 4. Self-review before you send a capture

**ALWAYS, before any capture is sent (user rule):** measure, on the PNG, the four insets of
every card, chip, button and pane you changed: left, right, top and bottom, from the box edge
to the first and last ink (thumbnail, icon, glyph, text), not to the layout box. Left must
equal right and top must equal bottom within 1 physical px, at s1 and s2. Put the numbers in
the report. For a text label, the vertical ink is the cap top to the baseline: descenders
(g, p, y) do not count, so rows with and without descenders keep one baseline. Never
centre each string on its own painted ink. Case: image attachment card, thumbnail inset smaller than the space right of
the Remove x.

Do this on your own capture, zoomed, before you report it:

- [ ] Each text: left margin, equal side padding, ink centred vertically, no clipping.
- [ ] Each icon: centred on its text line, same size as its siblings, not tofu.
- [ ] Gaps between siblings are equal and come from one token.
- [ ] States: rest, hover, pressed, focus ring, disabled, loading, selected.
- [ ] Both densities (s1 1400 x 900, s2 2800 x 1800) and narrow 820 x 700.
- [ ] Long and short labels: ellipsis keeps the trailing accessory and its hit box.
- [ ] Contrast of every new or changed colour.
- [ ] The whole page and a crop of the region; the crop alone hides double insets.
- [ ] Compared with the reference scene (crop of the same state), not only with your last
      capture.

If one item fails, fix it before you report. Say which items you checked.

## 5. Tests

- A receiver test measures the rendered result (glyph quads, draw rectangles) at 1x and 2x:
  four insets, gaps, ink centre, hit box. Not the layout input, not a global percentage of
  changed pixels.
- One assertion per rule the change touches, including the negative case (a missing inset
  must fail).
- A failing test is a code bug until shown otherwise; fix the code, not the test.

## 6. Captures and goldens

- Targino, s1 and s2, absolute paths in the report, tolerance-0 diff against the previous
  pair (changed pixels and largest channel difference).
- New or changed captures stay pending until the user approves them in a batch. Do not wait
  for the approval to go on with other work.
- Never replace a golden or a baseline without the user's approval of that exact PNG. After
  approval, commit the approved bytes only (PNG-only commit, `cmp` equal).
- Never edit `docs/parity/visual`.

## 7. Add to this file

When the user rejects a capture, add the rule (with the case) to section 2, 3 or 1 in the
same lane, so the next lane does not repeat it.
